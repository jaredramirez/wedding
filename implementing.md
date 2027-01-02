# Implementing the wedding site

[design.md](design.md) says what to build. This file says how the code is written. Read both before starting a work package, and follow this file in every line you add.

The style borrows from [TigerStyle](https://github.com/tigerbeetle/tigerbeetle/blob/main/docs/TIGER_STYLE.md): bounded memory, limits on everything, assertions, simple control flow. It is applied to a small web app with two libraries we do not control, so where this file and TigerStyle differ, this file wins.

## The rules in one screen

1. **Decide in pure code, touch the world in shells.** `core/` and `views/` never do I/O, read the clock, get random bytes, or allocate.
2. **Allocate at start-up, in one place per binary.** After start-up our code uses one fixed scratch buffer per request and nothing else.
3. **Put a limit on everything.** Every count, length and loop has a named maximum in `core/limits.zig`.
4. **Assert what must be true, return what can go wrong.** A broken invariant crashes. Bad input and refused requests are ordinary values.
5. **Every rule has a test, and every pure module has a fuzz target.** A change is not done until both exist and pass.

`zig build lint` checks the parts of these rules that a program can check. It runs in CI, and a package is not done while it fails.

## Purity

A function is pure when its result depends only on its arguments and it changes nothing except memory its caller handed it. Writing into a caller's buffer or `*std.Io.Writer` is allowed. Everything in `src/core/` and `src/views/` is pure.

- Pure code takes no `std.Io`, no `std.mem.Allocator`, no pool and no connection. In Zig 0.17 the clock, randomness and all I/O need an `Io`, so a function without one cannot reach them.
- The current time and random bytes are arguments: `now: Timestamp`, `random: *const [32]u8`. The shell reads them once per request and passes them down.
- Pure code imports nothing from `db/`, `server/`, `release/`, `tools/`, http.zig or pg.zig. The build enforces the last two.
- A decision never performs a change. It returns `Action` values and an `Outcome`, and the shell applies the actions. See [Code structure](design.md#code-structure).
- A refusal is an `Outcome`, such as `.at_limit` or `.round_closed`. It is not an error and carries no actions.
- A view decides nothing. If a template needs to know whether to show something, core computes a `bool` on the view struct.

Where new code goes:

- It applies a rule about guests, parties, rounds, limits, tokens or time: `core/`.
- It turns a struct into text for a person: `views/`.
- It contains SQL: `db/`.
- It reads a request, a file, an environment variable or the clock, or calls another program: a shell, kept to parse, load, decide, apply, render.

A handler with an `if` about a guest or a round has a rule in the wrong place. Move the rule into core and test it there.

## Memory

All memory is sized from `core/limits.zig` and acquired when the process starts. Nothing in a request, a worker tick or a command decides how much memory to use.

Memory comes from exactly three places:

1. **Start-up.** `main` in each binary takes the general allocator from `std.process.Init` as `const gpa = init.gpa;` and passes it to `init` functions. A `main.zig` is the only place `std.heap` may appear: the server's request scratch pool and `wedding-release`'s buffers are fixed-buffer allocators made there, and the tool's `main` makes the one `env.zig` hands each `aws` call.
2. **`init`.** A struct that owns memory acquires all of it in `init(gpa, ...)` and releases it in `deinit`. No other method takes an allocator, and no struct keeps one in a field.
3. **Request scratch.** `dispatch` hands each request a `scratch: std.mem.Allocator` backed by a fixed buffer of `limits.request_scratch_bytes_max`, and resets it when the request ends. Only handlers and `db/load.zig` use it. When it runs out, the request fails with a 500 and a log line. It never falls back to the heap.

Everything else works in memory it was given:

- Core and views use fixed-size arrays sized by a limit, slices into their inputs, and buffers or writers the caller passes in.
- A list of bounded size is an array with a count, or `std.ArrayList(T).initBuffer(buffer)` filled with `appendBounded`. Zig 0.17 has no `BoundedArray`.
- Text is built with `std.Io.Writer.fixed(&buffer)` or written straight to the response writer. There is no `allocPrint` and no string concatenation on the heap.
- A returned slice points into an argument or into a buffer the caller passed. Say which in the doc comment. Nothing in core or views outlives the call's inputs.
- When you want "a list of unknown size", the size is known: find the limit, or add one.

```zig
// core/actions.zig: no allocator, bounded output. Each decision's result is one of these.
pub fn Decision(comptime Outcome: type) type {
    return struct {
        actions: [limits.actions_per_decision_max]Action = undefined,
        actions_count: u8 = 0,
        outcome: Outcome,
    };
}

// server/mailer.zig: all memory acquired in init.
pub const Outbox = struct {
    rows: []OutboxRow,
    body_buffer: []u8,

    pub fn init(gpa: std.mem.Allocator) !Outbox {
        const rows = try gpa.alloc(OutboxRow, limits.outbox_batch_max);
        errdefer gpa.free(rows);
        const body_buffer = try gpa.alloc(u8, limits.email_body_bytes_max);
        return .{ .rows = rows, .body_buffer = body_buffer };
    }

    pub fn deinit(outbox: *Outbox, gpa: std.mem.Allocator) void {
        gpa.free(outbox.body_buffer);
        gpa.free(outbox.rows);
    }
};
```

In practice:

- `zig build lint` rejects, in `core/` and `views/`, the word `Allocator` or `allocator` and these names, each of which reaches the world: `std.process`, `std.posix`, `std.os`, `std.Thread`, `std.c`, `std.DynLib`, `@cImport`, `@import("root")`, an `extern` declaration, `std.http.Client`, `std.http.Server`, `std.log`, `debug_io`, `randomSecure`, any `std.Io` other than `std.Io.Writer` and `std.Io.Reader`, any `std.debug` other than `std.debug.assert` and `std.debug.panic`, and any `std.testing` other than `std.testing.expect…`, `std.testing.fuzz`, `std.testing.Smith` and `std.testing.refAllDecls`, so an alias such as `const testing = std.testing;` is a finding that says to write the names in full. `extern` matches only as a whole word, so `external` passes. A name matches only where it ends, so `std.c` does not match `std.crypto`. `@import("std")` counts as `std`, and everywhere it rejects binding `std` to any other name, so an alias cannot hide a name. In 0.17.1 `std.time` and `std.fs` reach nothing, so they are allowed. The list is not every part of `std` that could reach the world: a name it misses, or one reached through an alias of a sub-namespace, is review's to catch. Everywhere it rejects `std.heap` outside a `main.zig`, outside `db/connect.zig` the names `rollback` and `tryRollback` wherever `connect.` does not come directly before them and `execIgnoringState` anywhere, which reach pg.zig's rollback however it is called, an allocator named `allocator`, `catch {}`, a function over 70 lines and a line over 100 columns. A line's length counts its comments. Every other rule reads code only, skipping comments and the contents of string literals. The rest of this section is kept by review.
- http.zig, pg.zig and `std.http.Client`, which the mailer uses for Resend, allocate on their own after start-up, which we do not control. Size them from limits wherever their options allow: `request.max_body_size`, `request.max_form_count`, `thread_pool.count`, `thread_pool.buffer_size`, the pool size. Set every option explicitly at the call site; do not rely on a library default.
- http.zig's `req.arena` and `res.arena` fall back to the heap when their buffer is full. Use `scratch` for our own data. Use `res.writer()` only to write the response.
- The `wedding` tool follows the same rules. Each command acquires its buffers at the top of `main` from limits such as `limits.guests_max`.

## Limits

- `core/limits.zig` holds every maximum as a named constant with its unit: `party_members_max`, `name_bytes_max`, `message_bytes_max`, `form_fields_max`, `guests_max`, `outbox_batch_max`, `request_scratch_bytes_max`.
- A limit is enforced where data enters: form parsing, CSV parsing, and each query, which carries a `limit` one above the maximum so that an overflow is detected instead of truncated.
- Every loop has a bound a reader can see: a slice length, a limit, or an attempt count. The outbox worker's loop is the only one that runs forever, and it says so in a comment.
- No function is recursive.
- Limits that depend on each other are checked at compile time, for example that `request_scratch_bytes_max` covers the largest party the limits allow.

```zig
comptime {
    assert(party_members_max + plus_ones_max <= party_guests_max);
    assert(request_scratch_bytes_max >= party_guests_max * guest_bytes_max + message_bytes_max);
}
```

## Assertions and errors

Three kinds of failure get three different treatments:

- **A programmer error** is a broken invariant, such as a count above its limit or a plus-one with an email. Assert it with `std.debug.assert`. Releases are built `ReleaseSafe`, so assertions stay on in production and a failed one stops the process.
- **An operating error** is the world failing, such as a dropped connection or a full scratch buffer. Return it as a Zig error and handle it at the shell: a 500 for a request, a retry on the next tick for the outbox, a non-zero exit for a command.
- **A refusal or bad input** is expected, such as a wrong code or a name that is too long. Return it as an `Outcome` or as field errors. Never assert on anything a guest or a file can control.

Rules:

- Assert arguments at the top of a function and the result before returning it. Aim for two assertions per function in core.
- Assert the same property on both sides of a boundary: before `db/apply.zig` writes a row and after `db/load.zig` reads it.
- A stored row is not the code's own: anyone with a database client can write a value Postgres accepts and core refuses. So a loader, in `db/load.zig`, `db/reports.zig` or anywhere else that reads a row, checks every value it hands to core with core's own rule for it, and a value that fails returns `error.StoredRowInvalid` through `db/check.zig`'s `invalid`, which records the table, the row's id and the column. A loader asserts a value only when a constraint in `db/migrations/` makes a bad one impossible, and the assert's comment names that constraint, such as `guests_phone_check`. Core keeps its asserts on its inputs: the loaders are what guarantee them. How many rows a statement changed is a fact about the database too: a hand edit between a loader and its statement can leave it no row. So `db/apply.zig`'s `one` returns an error when its statement changes no row, which becomes `error.StoredRowInvalid` of kind `missing` naming the action and its row, and the transaction rolls back. A count is asserted only where the statement itself bounds it, such as at most one row for a primary key.
- Write one condition per assertion, and write an implication as `if (a) assert(b);`.
- Handle every error. No `catch {}`. `catch unreachable` needs a comment that proves the error cannot happen.
- A `switch` on a tagged union or enum lists every case and has no `else`, so adding a variant fails to compile until each switch handles it.

## Zig style here

Follow the Zig style guide and `zig fmt`. On top of that:

- Types are `TitleCase`, functions are `camelCase`, and variables, fields and files are `snake_case`.
- Put units and qualifiers last, most significant word first: `timeout_ms_max`, `plus_ones_count`, `name_bytes_max`. Do not abbreviate.
- Name an allocator for what it is: `gpa` or `scratch`, never `allocator`.
- Stored counts and sizes use the smallest explicit integer that holds their limit, such as `u8` or `u32`. Use `usize` only to index a slice.
- Ids, tokens and timestamps are distinct types, such as `const GuestId = enum(i64) { _ };`, so one cannot be passed where another is expected.
- A function taking two arguments of the same type takes an options struct instead, so the call site names them.
- A function is at most 70 lines, and a line at most 100 columns.
- Keep branching in the parent function and straight-line work in helpers.
- Declare a variable where it is first used, and `const` unless it changes.
- In a struct, fields come first, then nested types, then `init` and `deinit`, then other methods.
- Use `comptime` to check, as the view struct check does. Do not build generic machinery before two callers need it.
- Comments say why. Each test starts with a line saying what it shows.

## Coming from functional programming

The design is a functional core with an imperative shell, written in plain Zig. These are the translations to use:

- A sum type is a `union(enum)`, and pattern matching is an exhaustive `switch`.
- `Maybe` is an optional, `?T`.
- `Either` splits in two. A failure of the machine is an error union, `!T`. A domain result with several shapes is a tagged-union `Outcome`.
- An effect is an `Action` value returned to the shell. The absence of an `Io` argument is the proof that a function has none.
- `map`, `filter` and `fold` are `for` loops over a slice, writing into a caller's buffer. Do not pass closures or function pointers to imitate them.
- Recursion is a loop with a bound.
- Immutable data is `const`, values passed by value, and `*const` for anything over 16 bytes. Filling a buffer the caller owns is still pure.
- A persistent data structure is a plain struct or array. To "update" one, write the new value.
- A newtype is a distinct struct or a non-exhaustive enum.
- A type class is a `comptime` parameter, used only when two real callers need it.

## Tests

[Testing](design.md#testing) lists the levels and what each must cover. When writing tests:

- A pure function gets example tests next to it, in the same file.
- A pure module that parses, renders or decides gets a fuzz target with a stated property. Add its row to the fuzz target table in the design.
- An input the fuzzer fails on goes into that module's `fuzz_corpus/` and into the test's corpus, in the same change as the fix. `wedding fuzz` does the first and prints the `@embedFile` line for the second. A corpus entry written by hand is Smith input: a little-endian `u32` length, then the bytes. Write one with `state.fuzzInput`, which takes the choices the test reads, in order.
- Every fuzz target's corpus holds at least one real input written by hand, with a comment saying what it is, so `zig build test` replays real cases and not only the empty input. The model test's corpus reaches every outcome of every decision, and a test fails when it stops doing so.
- Only test code has a file-level `var`, and only for a test's state that is too large for the stack, such as the model test's `Model`. The test runner runs one test at a time and the fuzzer runs each test on one thread, so no two tests share it at once. Each test sets it before reading it. Two `threadlocal` variables outside tests are the exceptions, each with its proof in its comment. One is a buffer that a handler writes before every read and that http.zig copies before the thread takes another request: `static.zig`'s `content_length_text`. The other is `db/check.zig`'s `last_invalid`. Only `check.invalid` returns `error.StoredRowInvalid`, and it sets the variable immediately before, and each reader, the server's `dispatch` or the `wedding` tool, reads it on the same thread right after catching that error and before it loads anything else.
- Work out expected values by hand or from the rule in the design, never by running the code under test.
- Test through the public function, and assert on outcomes and actions. Do not assert on private helpers or call order.
- Test both sides of every limit: at the maximum it succeeds, one above it is refused.
- Database code is tested against the real local Postgres. Do not write a fake database.
- A program the code runs as a child, such as `aws` or `systemctl`, is tested against `wedding-stub` (`src/tools/stub.zig`), put first on `PATH` or passed in, and the test reads what it was asked from the stub's `calls.log`. No test reaches AWS, Resend or the machine's services.
- A bug fix comes with one test that fails without the fix.

## The edit loop

Keep a build running while you work, with incremental compilation and watch mode on:

```
zig build test -fincremental --watch
```

- `--watch` rebuilds and reruns the step each time a source file changes. `-fincremental` recompiles only what the edit touched, so a rebuild takes milliseconds instead of a full compile. Both work with `test`, `test-db` and the default build.
- Use them wherever the machine supports them. Both were checked with Zig 0.17.1 on x86-64 Linux. Incremental compilation needs Zig's own code generator, so it applies to Debug builds and not to the `ReleaseSafe` builds that fuzzing and releases use.
- An agent starts the watch in the background with its output sent to a file, reads that file after each edit, and stops the watch before handing in.
- Run `zig build lint` by hand rather than watching it. The lint reads source files the build graph does not track, so a watched build cannot tell which edits should rerun it.
- If the build says incremental compilation is not supported for the target, or a rebuild gives a result a clean build does not, drop `-fincremental` and keep `--watch`. If watching fails too, run the step by hand. Say which you used when you hand in.
- The loop is for speed while editing. The checks in the next section are run once more as plain commands, with neither flag, so stale incremental state cannot hide a failure.

## Before handing in a package

- `zig build test`, `zig build lint`, `wedding fuzz --runs 50K`, and, if the package touches them, `zig build test-db` and `wedding smoke` all pass.
- Nothing under `core/` or `views/` takes an `Io` or an allocator.
- Every new count, length and loop has a limit in `core/limits.zig`.
- The package's "Done when" in the design holds, and you ran what it describes.
- If the code had to differ from the design or from this file, the document is updated in the same change and says why.

## How a package is run

Three kinds of agent thread build the site: one coordinator for the whole project, and one implementer and one reviewer for each package.

- **The coordinator** dispatches the other two, owns version control, and talks to the owner. It runs packages one at a time in number order, and starts the next only when the current one is committed.
- **The implementer** runs on Opus and gets specific instructions for one package. It builds only that package and leaves its work as uncommitted files in the working copy. The same thread fixes whatever the review finds, so a package never has a second implementer.
- **The reviewer** runs on Fable. It reads the package's diff against both documents, looking for bugs and for breaks of the rules in this file. It is not told what the implementer concluded, and it changes no files. The same thread reviews each round of fixes, so a package never has a second reviewer.

One package goes through these steps:

1. The coordinator starts an empty jj change for the package and dispatches the implementer.
2. The implementer reports what it built, the command and output for each "Done when" check, every difference from the documents, and what it could not verify.
3. The reviewer reviews. Its findings go back to the implementer, and the fixes go back to the reviewer, until a review comes back clean.
4. The coordinator runs the hand-in checks itself, as plain commands.
5. The coordinator commits the package as one jj change, pushes the `impl` bookmark, and checks CI on its pull request.

Rules that hold throughout:

- Only the coordinator runs a `jj` or `git` command that changes state. `main` moves only when the owner says so.
- A wrong detail about a Zig or library API is corrected in the documents in the same change and reported. Anything that changes behaviour, the schema, a route, a dependency or the repository layout stops the package until the owner decides.
- Everything that runs locally is finished before any infrastructure is created. No agent creates an AWS resource, sends a text or an email to a real person, or uses a real API key without the owner asking for that step.

Some "Done when" checks need the owner, because they need a Mac, a real account or a real person. A package is committed without them, and they stay on this list until the owner has run them:

| Package | Check |
| --- | --- |
| 0 | A deliberately broken property makes `wedding fuzz` fail on a Mac. |
| 3 | The calendar file imports into Apple Calendar and Google Calendar, and the "Add to Google Calendar" link opens the event with the right date. |
| 5 | On a Mac, a test round holding only the couple and one phone without iMessage receives its texts on every phone. The script that hands a text to Messages has never run, and may reach iMessage users only; see "Sending the invitations" in the design. |
| 6 | With a real Resend API key, a queued row arrives in an inbox once. Send from a verified domain, or with an outbox that holds only the account owner's own address: Resend answers 403 `validation_error` to a send from its testing domain to any other address, which the worker takes as a refused account: such a row takes its turns with no attempt used and holds no other row, and an outbox of only such rows sends nothing until they are a day old (see "Email" in the design). Then cause a 401 or 403, such as with a wrong key, fix it, and see the same row go once, since whether Resend replays a refusal for a repeated `Idempotency-Key` is unverified. |
| 7 | Everything in its "Done when": it all needs the AWS account, the DNS records and a deployed server. |
