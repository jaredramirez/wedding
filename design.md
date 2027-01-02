# Wedding site design

A small server-rendered site for a wedding on October 14, 2027. Invited guests open a link texted to them, save the date with their email, download a calendar event, and RSVP for their party. The couple imports the guest list, texts the links and reads the answers with a command-line tool.

This document is the contract for implementation. Each [work package](#work-packages) can be built and verified on its own by a separate agent. When the code and this document disagree after a package lands, update the document in the same change.

[implementing.md](implementing.md) holds the rules every implementer follows: purity, memory, limits, assertions and tests. Read it before starting a package.

## At a glance

| Area | Decision |
| --- | --- |
| Language | Zig 0.17.1 for everything, tooling included. No shell scripts |
| Binaries | `wedding-server` and `wedding-release` are deployed. `wedding`, the operator and development tool, never is |
| Pages | Server-rendered HTML with htmx 4.0.2. No client framework, no JSON API |
| JavaScript | Minimal: htmx, and one small script that shows times in the viewer's zone |
| Code shape | A pure core that decides, thin shells that load and apply. Changes are data |
| Memory | Sized from fixed limits and acquired at start-up, plus one bounded scratch buffer per request |
| Testing | Example tests, fuzzing and a model for the pure core. Real Postgres for the rest |
| Time | Every stored time is UTC without a zone. Zones belong to whoever is reading |
| Database | PostgreSQL 18 on RDS, in private subnets, over TLS |
| Hosting | One EC2 server running Caddy for HTTPS and the app. Roughly $27 a month |
| Domain | `wedding.jaredramirez.omg.lol`, with DNS at omg.lol |
| Email | Resend, through a database outbox |
| Guest list | Imported from the couple's CSV. Nobody signs up |
| Access | A personal link by text for the first visit, then email and a six-digit code |
| Deploys | From CI, with migrations as their own step before the new version starts |

What a guest does:

1. Gets a text from the bride or the groom with a personal link.
2. Opens it, sees their name and the date, and enters their email. That signs them in, sends a confirmation, and offers the calendar event.
3. RSVPs for their whole party: attendance and dietary need for each listed person, plus-ones up to the party's limit, and a message to the couple.
4. Comes back on any device by entering their email and the code sent to it.
5. After their round's RSVP-by date, sees their answers read-only.

What the couple does:

1. Keeps the guest list as a CSV and imports it.
2. Opens round 1, and each sends the texts to their own guests from their own Mac.
3. Reads reports, and fixes mistakes with commands.
4. After round 1 closes on April 14, 2027, trims round 2 to the seats left, then opens and sends it.

The work comes in two milestones. Milestone 1 is working bones: every flow above, deployed, on plain pages. Milestone 2 is the look and feel, and starts only when milestone 1 is done.

Not planned: a gift registry, and email sent in bulk.

## Architecture

```diagram
┌────────────────────────────┐
│ Browser                    │
│  HTML, CSS, htmx 4         │
└─────────────┬──────────────┘
              │ HTTPS
┌─────────────▼──────────────────────────────┐
│ EC2 server                                 │
│                                            │
│  Caddy            certificate, proxy       │
│    │ HTTP, 127.0.0.1:8080                  │
│    ▼                                       │
│  wedding-server   http.zig server          │
│                   outbox worker thread     │
└───────┬──────────────────────────┬─────────┘
        │ pg.zig pool, TLS         │ HTTPS, queued email
        ▼                          ▼
┌───────────────┐          ┌───────────────┐
│ RDS Postgres  │          │ Resend API    │
└───────────────┘          └───────────────┘
```

Caddy is the only process on the public ports. It holds the certificate and forwards requests to the app over localhost.

`wedding-server` is one process with two jobs that share a connection pool. The HTTP server handles each request: `dispatch` loads the session and guest, checks the origin of anything that is not a GET or a HEAD, and calls the route handler. The outbox worker is one background thread that sends queued email.

The server keeps no state. Everything worth keeping is in RDS, so restarting the app or replacing the server loses nothing.

Three binaries come out of one `build.zig`:

| Binary | Runs | Does |
| --- | --- | --- |
| `wedding-server` | On the server, always | Serves the site and runs the outbox worker. It has no subcommands. |
| `wedding-release` | On the server, during a deploy | `migrate`, `sync-env` and `activate`. |
| `wedding` | On the couple's machines and in CI | Operator commands, the local database, lint, fuzzing and the smoke test. |

## Stack

| Piece | Choice | Notes |
| --- | --- | --- |
| Language | Zig 0.17.1 | The nixpkgs revision in `nix/flake.lock` provides it. |
| HTTP server | [http.zig](https://github.com/karlseguin/http.zig) at `a62b4fcc57` | HTTP/1.1 only and no TLS, so it sits behind Caddy. |
| Postgres client | [pg.zig](https://github.com/karlseguin/pg.zig) at `e3e9bed61e` | Pooled, with the SCRAM-SHA-256 login RDS uses. Its TLS needs OpenSSL and is marked experimental; see [Database](#database). |
| Database | PostgreSQL 18 | RDS in production, nixpkgs 18.7 locally. |
| Templates | None. `@embedFile` and `std.fmt` | See [Rendering HTML](#rendering-html). |
| Browser library | [htmx](https://htmx.org) 4.0.2 | Vendored at `static/vendor/htmx-4.0.2.min.js`, never loaded from a CDN. |
| Email | [Resend](https://resend.com) HTTP API | Called with `std.http.Client`. |
| HTTPS | Caddy 2 | Gets and renews Let's Encrypt certificates on its own. |

Both Zig dependencies are pinned in `build.zig.zon` to the commits above. Their READMEs say Zig 0.17.0, and both were built together on 0.17.1 at those commits.

Agents tend to write older Zig and older htmx from memory. Check every `std` call against the [0.17.1 standard library docs](https://ziglang.org/documentation/0.17.1/std/) and the two READMEs. For htmx, see [htmx conventions](#htmx-conventions).

Facts that shape the code, checked against the 0.17.1 source and the library READMEs:

- `main` receives `std.process.Init`. Servers and pools take its `io`: `httpz.Server(void).init(init.io, allocator, ...)` and `pg.Pool.init(io, allocator, opts)`. The TLS example in pg.zig's README still shows the older call without `io`.
- The clock and randomness are part of `std.Io`. The current time is `std.Io.Timestamp.now(io, .real)`, in nanoseconds, and secure random bytes come from `io.randomSecure(&buf)`. `std.time.timestamp` and `std.time.microTimestamp` no longer exist.
- A type prints through its own `format(self, w: *std.Io.Writer)` method only with the `{f}` specifier.
- http.zig passes a per-request context to handlers when the app type defines `dispatch`. Use it for the session.
- `req.formData()` returns nothing unless `request.max_form_count` is set in the server config. Set it to 64.
- Request header names are lowercase: `req.header("hx-request")`.
- `req.cookies().get(name)` reads a cookie and `res.setCookie(name, value, opts)` writes one.
- `httpz.testing` builds a request and captures the response for handler tests.
- pg.zig reads strictly by type: `integer` as `i32`, `bigint` as `i64`, and `timestamp` as `i64` microseconds since the Unix epoch, which is also how it is bound.
- `row.to(T, .{ .map = .name })` fills a struct by column name and needs the `column_names` query option.
- When a query fails with `error.PG`, the details are on `conn.err`.
- `pg.Conn.openAndAuth` closes the connection when authentication fails, and Postgres's message, such as a refused `pg_hba.conf` entry, goes with it. `db/connect.zig` calls `open` and `auth` itself to keep it.
- `Pool.initUri` and `Conn.openAndAuthUri` verify against the system's certificate authorities and have no way to name `DATABASE_CA_FILE`, so `db/connect.zig` reads the URL itself. `Pool.init` copies every string it keeps from its options.
- `Result.deinit` does not read the rows left in a result. A loader that stops part-way, on `error.OutOfMemory` or `error.TooManyRows`, must call `result.drain()` first, or the connection refuses every later query with `error.ConnectionBusy`. `db/connect.zig`'s `finish` does both.
- pg.zig binds an enum by its tag name, so an id, an `enum(i64)`, is bound through `@backingInt`.
- `exec` with no arguments sends a simple query, which may hold several statements; with arguments it sends one prepared statement.
- In `build.zig`, the build root is `b.root`, a `Cache.Path`; `b.build_root` is gone. `b.dependOnDirectoryContents` reruns the configure step when a directory's entries change.
- pg.zig's TLS modes are `off`, `require` and `verify_full`. There is no mode that checks the certificate but not the host name.
- pg.zig sets no socket timeout: `AuthOpts.timeout` and `QueryOpts.timeout` do nothing at `e3e9bed61e`. On a TLS connection its reads and writes are OpenSSL's own system calls, and a socket timeout set with `setsockopt` fails them with `error.SSLReadFailed` or `error.SSLWriteFailed`. Without TLS they go through `std.Io`, which treats the `EAGAIN` a timeout returns as a programmer's bug: it panics in a Debug build and returns `error.Unexpected` in ReleaseSafe.
- pg.zig's `Conn.rollback` runs in any state and returns at the first ReadyForQuery it reads. After a read that failed, that is the late answer of the statement that failed, and the connection is left out of step with the server, so no code calls it except `db/connect.zig`'s `rollback`, and `zig build lint` holds that.
- pg.zig does not mark every failed read. `Conn.peekForError`, which reads the first message of a result, leaves the connection idle or in its transaction when its read fails, as one does when the first row is over Postgres's 8 kB send buffer and the rest of it is late. `Conn.begin` sets the state to `.transaction` before it sends `begin`, whatever the state was. The reader keeps its own copy of the stream, so a failed read never clears `Conn._stream.valid`. So `db/connect.zig` marks a connection failed itself after any error but a server error, and begins only on an idle one.
- pg.zig can end the process on a database error. `Conn.peekForError` (`src/conn.zig`) calls `readyForQuery()` before `setErr(data)`, and `data` points into the read buffer that the next read reuses. So when Postgres sends another message between a failed statement's ErrorResponse and its ReadyForQuery, the error is parsed from overwritten bytes and reaches `else => unreachable` in `src/proto/Error.zig`. Reproduced on ReleaseSafe with lock timeouts while `alter system set timezone` and `pg_reload_conf()` ran every 0.5 seconds: 5 panics, against 281 lock timeouts and no panic without the reloads. Only a reload that changes a reported setting was run; a NOTICE in the same place should do the same and was not tried. The owner decided on 2027-01-01 not to fork or patch pg.zig, so it is a known limit under [Database](#database).
- `errdefer |err|` no longer exists. An error path that needs the error catches it: `body() catch |err| { ...; return err; }`.
- `std.Io.net`'s connect takes a `timeout` option, but on Linux and macOS any value other than `.none` panics with a TODO in 0.17.1.
- `std.http.Client` has no connect or read timeout, and never writes `RequestOptions.privileged_headers`: `sendHead` writes only `extra_headers` and the `headers` fields, so a key goes in `headers.authorization`. It checks certificates against `client.now`, set once, at its first HTTPS request, unless the caller sets it. It allocates from its own allocator, which must be thread-safe. A connection whose request failed before the answer's head, as when a write fails, goes back to its pool marked open (`Request.deinit` marks one closing only once a head was read), and the next request to that host and port takes it and fails; `ConnectionPool.release` closes every connection when `free_size` is 0. `receiveHead` refuses, after reading a 2xx head, a `Content-Encoding` the request's `accept_encoding` array does not hold, whatever `Accept-Encoding` header was sent; the array is read only for that check when the header is overridden. On Linux `Certificate.Bundle.rescan` returns without an error when it finds no certificate file, leaving the bundle empty.
- `std.Io.Select` runs tasks with `concurrent` and cancels the rest; `std.Io.Threaded` cancels a task blocked in a syscall by interrupting it. glibc's `getaddrinfo`, which the lookup uses when libc is linked, as pg.zig's OpenSSL makes it, cannot be interrupted.
- http.zig's `req.arena` and `res.arena` are a thread-local buffer of `thread_pool.buffer_size` bytes that falls back to the heap when full.
- A fixed-capacity list is `std.ArrayList(T).initBuffer(buffer)` filled with `appendBounded`. `std.BoundedArray` no longer exists.
- `std.process.Init` carries `gpa`, `arena`, `io`, `environ_map` and `minimal.args`. `main` takes its allocator from `init.gpa`, so no binary needs `std.heap` to start.
- `@typeInfo(T).@"struct"` has `field_names` and `field_types`, not `fields`. The `**` operator that repeated arrays is gone. A `comptime { ... }` block cannot `return` from a function called at run time; use `comptime var` and `inline for` instead.
- In `build.zig`, `std.builtin.OptimizeMode` has the lowercase tags `.debug`, `.safe`, `.fast` and `.small`, while the command line still takes `-Doptimize=ReleaseSafe`. `b.addFail(message)` makes a step that fails with that message; a compile step that depends on it fails only when something builds that executable.
- `std.log` goes to standard error unless the root file declares `pub const std_options: std.Options = .{ .logFn = ... }`. The server sets one that writes each line to standard output through `std.Options.debug_io`.
- `std.time` holds only constants and epoch conversion, and `std.fs` only path functions and constants: all I/O is under `std.Io`. `std.net` no longer exists.
- `std.Io.File.writer` writes at file offsets. Use `writerStreaming` for standard output and standard error, which may be a pipe or a shared file.
- Zig unpacks dependencies into `zig-pkg/` in the project, which git ignores, as well as caching them under `~/.cache/zig/p`.
- `Smith.slice` reads a little-endian `u32` length and then that many bytes, so a fuzz corpus entry is encoded the same way, such as `"\x08\x00\x00\x00<script>"`.
- `@intFromEnum` and `@enumFromInt` are now `@backingInt` and `@fromBackingInt`, and `zig fmt` rewrites the old names to the new ones. The fuzzer runs each test on one thread (`lib/fuzzer.zig` uses `Io.Threaded.global_single_threaded`).

## Code structure

Everything that decides something is pure, and everything that touches the world is thin. This is what makes the [testing](#testing) plan possible.

| Layer | Directory | Does | May touch |
| --- | --- | --- | --- |
| Core | `src/core/` | Parses, validates and decides | Nothing: no I/O, no clock, no randomness, no database types |
| Views | `src/views/` | Turns view structs into HTML and email bodies | Nothing |
| Database | `src/db/` | Loads state and applies actions. All SQL is here | Postgres |
| Shells | `src/server/`, `src/release/`, `src/tools/` | Connect requests and commands to the layers above | Everything |

The database layer is the boundary that guarantees core's inputs. Postgres accepts values core refuses, such as a name with a leading space, a message over its limit, an email with a trailing space or a timestamp of `infinity`, and anyone with a database client can store one. So every loader checks each value it reads with core's own rule for it, and a value that fails is `error.StoredRowInvalid`, never an assert. A stored time must be one core can show in the event's zone too (`time.isUsable`), so the first hours of 2000-01-01 UTC, which are 1999 there, are refused. Rows that break a rule together are refused the same way, but only by the loaders that read what the rule is about: party-mates whose names match, and more guests, listed guests or plus-ones than a party holds, stop the commands that load the whole party, `link`, `import`, `reset-invite`, `set-rsvp` and `plus-one`, and `unlink-email` too for more listed guests. An RSVP-by date before the opening stops those that load the round's dates: `report`, `unclaimed`, `round`, `send-invites`, `link`, `import`, `reset-invite`, `set-rsvp` and `plus-one`. `parties`, `export` and `query` read no rule across rows and still print such a party, so the owner can look at what to repair. A confirmed email time with no email, a rule within one row, stops every command that reads the guest's email, `parties` and `export` included, and a claim of that guest's link. A change meets the same boundary: a statement that should change one row, the row its loader read or locked, changes none only when something outside the code, such as a hand edit, changed or deleted that row between the load and the statement. `db/apply.zig`'s `one` returns an error for it, which is `error.StoredRowInvalid` of kind `missing`, naming the row and the action, and the whole transaction rolls back. An insert names no row; one that changes none, which only something such as a `before insert` trigger can cause, is `error.NoRowChanged` and rolls back the same way. The loader records the table, the row's id and the column or rule that failed in `db/check.zig`, but never the value. A value that a constraint in `0001_init.sql` makes impossible to store wrong, such as a phone, an invite token or a party's plus-one limit, stays an assert naming that constraint. The import checks every column and rule the other loaders of its tables check, though it reads fewer of them, so it never plans from a row another loader refuses. The error fails only the request or command that loaded the row:

- The server answers 500 through `dispatch`'s path for any error, with its one request log line, which for this error ends `error=StoredRowInvalid: a stored row breaks core's rules: <table> row <id>, <column>`, or, for a change that found no row, `error=StoredRowInvalid: a change found its row changed since it was loaded: <table> row <id>, <action>`, in the same line so no other request's line comes between. An htmx request gets the alert as for any 500. The process stays up, and the party's own pages answer again once the row is set back. A bad guest or party row fails that party's pages and the posts to them. A bad date of a round fails every page of every guest in that round, `/`, their links, `POST /login` and `POST /login/code` included, since the session, the claim and the code each load the round. Other rounds' guests, a signed-out `/`, `/healthz`, the static files and the calendar file answer as before.
- An operator command prints one line, `wedding <command>: stopped: a stored row breaks core's rules: <table> row <id>, <column>; <repair>`, with `; nothing was changed` after it under `--apply`, and exits non-zero with no trace. For one bad value the repair is `that column needs a value core accepts, set with a database client, then run it again`, or, for a guest's `invite_sent_at`, that `wedding reset-invite --apply` clears it with no database client. For a rule the rows break together, and for an id below 1, which is `generated always` so no update sets it, it is `this is not one value to correct; the owner decides how to repair it`, and tells no one to change anything. A change that found no row prints `wedding <command>: stopped: a change found its row changed since it was loaded: <table> row <id>, <action>; the row changed while the command ran; run it again, dry run first; nothing was changed`, since only `--apply` applies a change. A report reads everything it prints before it prints any of it, so it never stops halfway. `wedding import` stops too, even when the list holds the right spelling: it loads the party before it can compare, and a stored row it cannot read is not one it can safely rewrite.
- A change's transaction rolls back through `connect.transaction`, as for any other error, and the connection stays usable. `connect.rollback` sends the rollback only when the connection is in step; when the loader's query could not be read to its end, it is marked failed instead, as after any other error.

### One shape for every change

Every handler and every operator command that changes data has the same five steps:

1. **Parse.** `core/forms.zig` turns form fields, or `core/csv.zig` turns a file, into typed input or a list of errors.
2. **Load.** `db/` reads the state the decision needs into plain structs, in a transaction. Each loader whose decision depends on state that decision changes takes an `Intent`, which the call site names. With `.change` it locks the rows that hold that state until the transaction ends, such as the party's row for the plus-one count, and asserts that the connection is in a transaction. With `.read` it locks nothing, and the caller begins the transaction read only, so an apply on it fails the first time the route runs.
3. **Decide.** A core function takes the state, the input and the current time, and returns actions and an outcome.
4. **Apply.** `db/apply.zig` performs the actions in the same transaction.
5. **Render.** `views/` turns the outcome into HTML, or the tool prints it.

Adding a plus-one, for example:

```zig
// core/plus_ones.zig
pub fn decideAdd(
    party: *const state.Party,
    form: *const forms.PlusOneForm,
    actor: state.Actor,        // .guest, or .operator, whom no round's dates refuse
    now: Timestamp,
) AddDecision

pub const AddDecision = actions.Decision(AddOutcome);

// core/actions.zig
pub fn Decision(comptime Outcome: type) type {
    return struct {
        actions: [limits.actions_per_decision_max]Action = undefined,
        actions_count: u8 = 0, // one .add_plus_one, or none
        outcome: Outcome,      // .added, .at_limit, .name_taken, .round_not_open, .round_closed
    };
}
```

A handler holds no rules of its own. If it has an `if` about guests, rounds or limits, that `if` belongs in core.

Every path takes its locks in one order, so no two transactions wait on each other: an advisory lock, the import's or a guest's send lock, then parties in id order, then guests in id order, then a guest's codes and sessions. The outbox worker takes the outbox lock first (`load.tryOutboxLock`), a session-level advisory lock it only tries, holds across its whole tick and gives back before its connection returns to the pool; a connection that cannot give it back is closed, so the session's end does. Under it the worker locks one outbox row at a time, each in a transaction of its own that locks nothing else: the claim before the send and the record after it. No request locks an outbox row, so nothing waits on the worker, and the worker waits on nothing but a hand edit. A path may skip a step: a code request locks one guest and no party. `send-invites` tries a guest's send lock, a transaction-level advisory lock keyed by the guest's id (`load.trySendLock`), first in that guest's transaction, and holds it while Messages has the text; it locks the guest's row only after the hand-off, to record `invite_sent_at`, so no request of the guest's party waits on the hand-off. It never waits for a send lock: a run that finds one taken skips that guest. Only `send-invites` takes a send lock, always before any row and one guest's at a time, and nothing waits on one, so the send locks cannot deadlock with anything. The import alone writes guests in its file's order, which is safe because it holds every party's row first, and every path that locks more than one guest locks their party before them. A transaction that writes a session row without holding its guest's row, as a logout and `mark_session_seen` do, takes no other row lock, which is why `mark_session_seen` is applied in a short transaction of its own and never in one that loads a party. A transaction that holds the guest's row may write sessions and then codes: `unlink-email` revokes sessions and then ends codes, and a code entry revokes sessions and then inserts one. Rounds come last: the seed in `wedding dev-db` locks its first round after it has written every party and guest, which is safe because the round command, the only other path that locks a round, locks only its round. A foreign key check on a round takes a key-share lock, which a round's `for no key update` does not block. `db/load.zig` lists each loader's locks, and `db/apply.zig` shows, for each statement that must change one row, which lock keeps it there.

A loader that locked a row and joined another table in the same statement would read the joined row as it was before it waited: a party whose `round_id` changed while a request waited on its row would not be found, and a guest moved to another party while a request waited on the guest's row would get the 404 once. `move-party` and `import` change those columns while the server runs, so every `.change` loader that joins, `LockedJoin` in `db/load.zig`, locks its row in a statement of its own and then reads the party and its round in the next, which takes a new snapshot and sees what the transaction it waited for committed. A loader of one table, such as `emailGuest`, locks and reads in one statement, since Postgres checks a waiting row's `where` against its new version. `zig build test-db` holds the row, moves the party or guest, and commits while each loader waits, and each answers as if it had arrived after the move.

### Actions as data

Zig has no effect system. The nearest thing is `std.Io`, an interface that a test could replace, but the standard library ships only the real implementation and one that fails every call, and pg.zig has no fake connection. So this design gets the useful part of an effect system another way: every change is a value. `core/actions.zig` defines them as one tagged union: set an email, create a session, revoke unverified sessions, queue an email, set an RSVP, add or remove a plus-one, create a party or guest, set a round's dates, and so on.

Actions have two interpreters:

- `db/apply.zig` runs them against Postgres.
- `core/model.zig` runs them against plain structs in memory.

That gives three things. Decisions are tested with no database. A dry run of any command is the list of actions, printed. And the two interpreters can be run side by side on the same actions and compared, which checks the SQL against a model that is simple enough to read.

### Rules

[implementing.md](implementing.md) has the full rules. These are the ones the structure depends on:

- Core and views take no allocator. Memory is sized from `core/limits.zig` and acquired at start-up, and each request gets one fixed scratch buffer.
- Core functions take the current time and any random bytes as arguments. In Zig 0.17 the clock, randomness and all I/O go through an `std.Io` value, so a function that is not handed one cannot reach any of them. Nothing in `core/` or `views/` takes an `Io`.
- `core` and `views` are their own modules in `build.zig`, built without http.zig or pg.zig, so importing either from them fails to compile.
- A view struct already says what to show, such as `can_add_plus_one: bool`. Core computes it, and the template only reads it.
- All tooling is Zig. A command may start another program, such as `aws`, `postgres` or `osascript`, but anything with a branch or a loop is written in Zig. The only commands outside Zig are single lines in the workflow files and in cloud-init.

### The pure subsystems

| Module in `core/` | A pure function from | To |
| --- | --- | --- |
| `forms.zig` | Form fields | Typed input, or errors by field |
| `email_address.zig`, `phone.zig` | Text | A normalised value, or an error |
| `token.zig` | Random bytes | Invite tokens, session tokens and login codes, and their hashes |
| `claim.zig`, `login.zig`, `rsvp.zig`, `plus_ones.zig`, `member_email.zig` | State, input, time | Actions and an outcome |
| `rate_limit.zig` | Counts in a window, time | Allow or deny |
| `client_ip.zig` | An `X-Forwarded-For` value | The key the per-IP limit counts under: the last address, an IPv6 one by its /64, or `unknown` |
| `origin.zig` | `BASE_URL`, an `Origin` header | Whether `BASE_URL` is an origin as a browser writes it, and whether a request that is not a GET or a HEAD may run |
| `outbox.zig` | The oldest unsent login codes and confirmations, today's sent counts, time | The next row to send, or wait |
| `ics.zig` | The event | The calendar file |
| `csv.zig` | File bytes | Guest list rows, or errors by row |
| `import_plan.zig` | Guest list rows, current state | Actions and warnings |
| `migrate_plan.zig` | Embedded versions, applied versions | What to apply, or whether the server may start |
| `invite_text.zig` | Message template, guest, link | The text to send |
| `time.zig` | A timestamp | A calendar date in the event's zone, and back |
| `model.zig` | State, actions | State |
| `state.zig` | | The ids, enums, rounds and parties the decisions share, a round's state at a time, and the rule that guests edit a party only while its round is open |
| `operator.zig` | State, input, time | Actions and an outcome, for the operator's changes no guest makes: a round's dates, moving a party, unlinking an email, resetting an invite, and whom `send-invites` texts |
| `actions.zig`, `event.zig` | | The `Action` union and the `Decision` that carries actions and an outcome; the event's content and zone, and whether a page shows its date as plain text or its start through `<local-time>` |

`views/` is pure in the same way: a view struct in, bytes out. It may import `core`, for its limits and later its types; `core` imports nothing of ours.

## Repository layout

```
build.zig, build.zig.zon   three executables, the core and views modules, the test steps
nix/flake.nix, flake.lock  dev shell: zig, postgresql, openssl, pkg-config, the AWS CLI and its
                           Session Manager plugin, and the dev variables; the `infra` shell adds
                           OpenTofu, Caddy and the validators infra/ is checked with
.envrc                     `use flake path:./nix`, for direnv
design.md                  this file
implementing.md            the rules every implementer follows
AGENTS.md                  build and test commands, how to operate the site, pointers to both documents
upstream-bugs.md           bugs found in pg.zig, http.zig and Zig's standard library, none reported yet

src/
  config.zig               environment variables into one Config struct, for all three binaries,
                           the env file's format, and the check that descriptors 0, 1 and 2 are open
  aws.zig                  production's names in AWS, and the aws CLI run as a child process
  core/                    pure logic and limits.zig; see Code structure for the modules
    root.zig               the module's root, so nothing in core can import a file outside it
    state.zig              the ids, enums, rounds and parties every decision shares
  views/                   pure rendering
    root.zig               the module's root, as in core
    html.zig               Html and Raw types, the escaper, the view struct check
    layout.zig, landing.zig, auth.zig, rsvp.zig, email.zig
    templates/             .html and .txt files, embedded at build time
    fuzz_corpus/           inputs a fuzz run saved, replayed by zig build test; core/ has its own
  db/                      all SQL
    connect.zig            DATABASE_URL into pg.zig options, connections and the pool
    check.zig              what apply.zig asserts before a write and the loaders check after a read
    migrate.zig            applies db/migrations, and makes the two login roles and their grants
    load.zig               reads state into core structs, and refuses what core would
    apply.zig              performs core actions in a transaction
    reports.zig            read-only queries for the operator commands
    tests.zig              the database tests, each in a database of its own, and the TestDb
                           the handler tests share
  server/                  wedding-server
    main.zig, app.zig      start-up, RequestContext, dispatch, error pages
    htmx.zig               request and response header helpers
    static.zig             streams files under static/, one request at a time
    mailer.zig             Resend client and outbox worker
    routes/                public.zig, auth.zig, rsvp.zig
    tests.zig              the handler tests: requests through dispatch against a test database
  release/                 wedding-release
    main.zig               --env-file, migrate, sync-env, activate
  tools/                   wedding
    main.zig               picks the command
    env.zig                dev and prod, prod's tunnel to the production database, wedding tunnel prod
    import.zig, reports.zig, changes.zig, send_invites.zig
    invite_message.txt     the text guests receive
    dev_db.zig             local Postgres with TLS
    lint.zig               checks the rules in implementing.md that a program can check
    fuzz.zig               runs the fuzzer and fails on what it finds
    smoke.zig              drives a running server end to end
    tests.zig              the operator commands' and wedding-release's tests, with a stub for Messages
    stub.zig               wedding-stub, built only for the tests: it stands in for aws and systemctl

db/migrations/             0001_init.sql, then one file per change
static/                    css/, js/, img/, fonts/, vendor/
sample/guests.csv          made-up guests for development and tests
data/                      real guest lists and exports; ignored by git, never committed
infra/                     OpenTofu for every AWS resource, and README.md, the runbook that applies it
  server/                  cloud-init, the Caddyfile, the systemd units and the sysctl file it installs
.github/workflows/         ci.yml, nightly.yml, deploy.yml
```

## Data model

`db/migrations/0001_init.sql` creates exactly this. Later changes go in new files; never edit a migration that has shipped.

```sql
create type rsvp_status as enum ('pending', 'yes', 'no');
create type dietary     as enum ('none', 'gluten_free', 'vegetarian');
create type inviter     as enum ('bride', 'groom');
create type email_kind  as enum ('claim_confirmation', 'login_code');

-- A wave of invitations. Its parties share one RSVP window.
create table invite_rounds (
  id             bigint generated always as identity primary key,
  name           text not null unique,            -- 'Round 1'
  opens_at       timestamp,                       -- null: not opened; its links do not work
  rsvp_closes_at timestamp                        -- null: no deadline set yet
);

-- Created by the import, never by guests.
create table parties (
  id              bigint generated always as identity primary key,
  label           text not null unique,           -- from the guest list; never shown to guests
  round_id        bigint not null references invite_rounds (id),
  max_plus_ones   integer not null default 0 check (max_plus_ones between 0 and 8),
  message         text not null default '',       -- note from the party to the couple
  notes           text not null default '',       -- operator notes
  rsvp_updated_at timestamp,                      -- null: never submitted
  created_at      timestamp not null default (now() at time zone 'utc')
);

-- Listed guests come from the import. Plus-ones are added by their party.
create table guests (
  id                bigint generated always as identity primary key,
  party_id          bigint not null references parties (id) on delete cascade,
  name              text not null check (name <> ''),
  is_plus_one       boolean not null default false,
  invited_by        inviter,                      -- whose guest this is, and who texts them
  phone             text check (phone ~ '^\+1[2-9][0-9]{2}[2-9][0-9]{6}$'),    -- US, E.164; read by send-invites and the operator reports, never by the site
  invite_token      text unique check (invite_token ~ '^[A-Za-z0-9_-]{21}[AQgw]$'),  -- null: no phone, no link
  invite_sent_at    timestamp,                    -- null: not texted yet
  email             text unique check (email = lower(email)),     -- added by the guest
  email_verified_at timestamp,
  rsvp              rsvp_status not null default 'pending',
  dietary           dietary not null default 'none',
  created_at        timestamp not null default (now() at time zone 'utc'),
  -- Every listed guest has an inviter; a plus-one has none.
  check (is_plus_one = (invited_by is null)),
  -- A plus-one exists only while attending, and never signs in.
  check (not is_plus_one or (rsvp = 'yes' and phone is null and invite_token is null and email is null))
);
create index guests_party_id_idx on guests (party_id);
create unique index guests_party_name_idx on guests (party_id, name) where not is_plus_one;

create table sessions (
  id           bigint generated always as identity primary key,
  guest_id     bigint not null references guests (id) on delete cascade,
  token_hash   bytea not null unique,             -- SHA-256 of the cookie value
  verified     boolean not null,                  -- true only after a code was entered
  created_at   timestamp not null,
  last_seen_at timestamp not null,
  expires_at   timestamp not null,
  revoked_at   timestamp
);
create index sessions_guest_id_idx on sessions (guest_id);

create table login_codes (
  id          bigint generated always as identity primary key,
  guest_id    bigint not null references guests (id) on delete cascade,
  code_hash   bytea not null,                     -- HMAC-SHA256(SECRET_KEY, guest_id || ':' || code)
  attempts    integer not null default 0,
  created_at  timestamp not null,
  expires_at  timestamp not null,
  consumed_at timestamp
);
create index login_codes_guest_id_idx on login_codes (guest_id, created_at desc);

create table email_outbox (
  id           bigint generated always as identity primary key,
  kind         email_kind not null,
  to_email     text not null,
  subject      text not null,
  body_text    text not null,
  body_html    text not null,
  requested_ip text not null default '',          -- for rate limits
  attempts     integer not null default 0,
  last_error   text not null default '',
  provider_id  text not null default '',          -- Resend's id once sent
  created_at   timestamp not null,
  sent_at      timestamp
);
create index email_outbox_unsent_idx on email_outbox (kind, id) where sent_at is null;
create index email_outbox_to_idx on email_outbox (to_email, created_at desc);
```

Time:

- Every time is a `timestamp` without time zone, holding UTC. In Zig it is `core.time.Timestamp`, microseconds since the Unix epoch. No column, struct or function argument carries a zone.
- The app passes the current time into every query as a parameter. SQL calls `now()` only in the two `created_at` defaults above, written as `now() at time zone 'utc'`.
- Zones exist only where a person reads or types a time: the browser, the calendar app, and the operator's terminal. See [Showing times](#showing-times).

Other notes:

- A listed guest needs no phone number and no email. A child is a row with a name, an inviter and nothing else.
- The site never reads `phone`. It exists so `wedding send-invites` knows where to text each link, and so the couple can nudge people. All guests are in the US, so a number is ten digits, stored as `+1` and those digits.
- `invite_token` is 16 random bytes, base64url-encoded. The import creates one for each listed guest with a phone number and never changes it. It is stored unhashed because `send-invites` has to rebuild the link, so treat a database dump like the guest list itself.
- Emails are stored trimmed and lowercased. `core/email_address.zig` and `core/phone.zig` are the only places that normalise.
- A new dietary choice is a migration that adds an enum value, and a label in the view.
- The registry would add `registry_items` and `registry_claims (item_id, guest_id)` without changing anything above.

### Migrations

Migrations are an explicit step, never a side effect of starting the server.

- `wedding-release migrate` takes a Postgres advisory lock, creates `schema_migrations (version text primary key, applied_at timestamp)` if missing, and applies each unrecorded file in `db/migrations/` in file-name order, each in its own transaction. The files are embedded in the binary at build time. It prints what it applied and exits non-zero on the first failure.
- `wedding-release migrate --status` lists what is pending and changes nothing.
- `wedding-server` only checks. If the database is missing a migration the binary was built with, it exits with a message that says to migrate. If the database is ahead of the binary, it starts.
- Locally, `wedding dev-db` applies pending migrations with the same code.

A statement on which Postgres sends nothing for 120 seconds, the command socket timeout in `core/limits.zig`, fails the migration, and its transaction is not committed, unless the statement that goes silent is the commit itself: then the server may commit the migration and its row in `schema_migrations` although `migrate` reported a failure, and the next run finds nothing to apply. So after a timeout the operator runs `wedding-release migrate --status` before anything else. A migration that needs longer, such as an index build on a large table, is split into steps that each answer sooner, or is run by hand in `psql` from the server and then recorded in `schema_migrations` with the same version, so `migrate` skips it.

The database is ahead of the binary between the migrate and deploy jobs, and after a rollback. So every migration must leave the schema usable by the release before it: add columns and tables in one release, and remove what they replace in a later one.

"A later release" means one pushed after the earlier migration's release is live. A migration that removes or changes what an earlier migration replaced is pushed only once the earlier one's deploy has activated its release: its deploy run's job 4 ends with that release live, and on the server `wedding-release --env-file /etc/wedding/owner.env migrate --status` no longer lists it as pending and `readlink /opt/wedding/current` names a release that has it. Two migrations that reach one deploy are both applied before any release that knows either of them runs, so both must be usable by the release running now. Two reach one deploy when they are pushed together, or when the second is pushed before the first one's run has passed its migrate job: while that run is still in its test or build job, where the newer push stops it, or while it waits in the concurrency group, where the newer run replaces it. The migrate job then prints a warning naming every pending migration, and refuses nothing.

## Signing in

A guest gets in with the link texted to them, once, and with their email from then on.

### The invite link

Each listed guest with a phone number has a personal link, `BASE_URL/i/<token>`.

- `GET /i/:token` shows the landing page with the guest's name and a form asking for their email. It changes nothing, however often it is fetched, because message apps fetch a link to build its preview.
- `POST /i/:token` with an email attaches it to the guest, creates an unverified session, and queues a confirmation email. The guest sees the calendar link and can RSVP at once. The response sets `HX-Replace-Url: /`, or redirects to `/` without htmx, so the token leaves the address bar.
- If the guest already has an email, the page says the invitation is already set up and shows the sign-in form. It never shows the email.
- A link whose round has not opened and a link that does not exist get the same 404 page, byte for byte.
- A link keeps working after its round closes. A guest who never set up their invitation can still attach an email and sign in, and then sees their answers read-only. That claim sets their email and creates a session, and changes nothing else in the party. `core/claim.zig` holds the rule.

A listed guest without a phone number gets no link. Someone in their party adds their email on the RSVP page, and they then sign in with it. Guests who never sign in, such as children, need nothing.

### Email and code

The landing page has a sign-in form for returning guests.

- `POST /login` with a guest's email creates a login code, queues it, and swaps in a code-entry form. For an email nobody has added, it says we do not know that address and to use the link from the text. An email whose guest is in a round that has not opened, such as after `wedding move-party`, gets the same answer.
- `POST /login/code` with the right code creates a verified session.
- The first time a code is accepted for a guest, set `email_verified_at` and revoke every unverified session for that guest. The guest's own first device then needs a code once.
- Only a guest's newest code is valid. Creating a code ends every earlier one, expired or not, and wrong attempts count against the newest. A wrong code is not a refusal: it records the attempt.
- A session whose guest is in a round that has not opened is treated as signed out and left unrevoked, so the guest sees nothing until the round opens and is signed in again when it does. `core/login.zig` holds this and the rules above.

### Sessions, codes and headers

- The session cookie is `wedding_session`: 32 bytes from `io.randomSecure`, base64url-encoded, `HttpOnly`, `Secure` in production, `SameSite=Lax`, `Path=/`, 180-day lifetime. The database stores only its SHA-256.
- A request whose session signs its guest in sets the session's `last_seen_at` to now when it was last seen more than an hour ago, so a guest's visits write at most once an hour.
- `POST /logout` revokes the session its cookie names and no other, so a guest signed in on two devices stays signed in on the other.
- Codes are six digits derived from `io.randomSecure` bytes. A code lasts 10 minutes and allows 5 wrong attempts: once 5 are recorded, even by guesses that arrived together, the code is refused. Compare hashes in constant time.
- `dispatch` rejects any request that is not GET or HEAD unless its `Origin` header equals `BASE_URL`, which is an origin, including requests with no `Origin`. There are no CSRF tokens. Tests and the smoke test must send `Origin`.
- Every response the app writes carries `Referrer-Policy: same-origin`, so a link that leaves the site never carries an invite link with it. The exception is a request http.zig cannot parse, such as one with a body over `request_body_bytes_max` (413) or a header block over its buffer (431): http.zig answers it from the socket before any route runs, with no way for the app to add a header or a log line. Those responses are a line of plain text with no links, so the policy has nothing to protect in them. Do not use `no-referrer`: browsers then send `Origin: null` on form posts, which the origin check rejects.
- Every HTML response, page or fragment, success or error, carries `Cache-Control: no-store`, so pressing back after signing out does not show the party from the browser's cache. Static files and the calendar file are not HTML and keep their own caching.

### Rate limits

Every limit guards an email send, so they are all counts over `email_outbox`. Invite tokens are 128 random bits and need no limit. The request limits count rows created after a window's start, so "10 per day" is a rolling 24 hours. A window has no end: a row stamped after the request's own clock reading counts too, because a request reads the clock before it waits for the guest's row lock, and the request it waited for may have stamped its row later. Only the outbox worker's caps use the UTC day. A claim confirmation is checked against the IP limit only, since a guest claims once. `core/rate_limit.zig` holds the windows.

| Limit | Value | Checked |
| --- | --- | --- |
| Login codes per email | 3 per 15 minutes, 10 in any 24 hours | In the request |
| Emails of any kind requested per IP | 10 per hour | In the request |
| Confirmation emails per day | `EMAIL_DAILY_CAP` minus a reserve of 20 for login codes | By the outbox worker |
| All emails per day | `EMAIL_DAILY_CAP` | By the outbox worker |

A request over its limit gets status 429 and a message to try again later, and changes nothing. The per-email limits are exact: a code request locks the guest's row, so two requests for one address run one after the other and the second counts the first's row. Nothing makes requests from one IP wait for each other, so requests that arrive together can pass the IP limit by up to `handler_threads_count` less one, 17 in an hour instead of 10. We accept that: the worker's daily caps bound what it costs. The worker counts rows sent since 00:00 UTC, when Resend's quota resets. A confirmation delayed by a cap goes out the next day; the guest is signed in regardless.

The client IP comes from the `X-Forwarded-For` header set by Caddy, which can be trusted because the app listens only on localhost and Caddy writes the header itself; see [HTTPS](#https). `core/client_ip.zig` turns it into the key the IP limit counts under:

- The last entry of the last `X-Forwarded-For` line is the address. Caddy as configured sends one entry, but a proxy appends, to the last line or as a line of its own, so that entry is the one written nearest the app, and anything a visitor puts before it changes nothing.
- http.zig keeps at most `request_headers_max` header lines, 64, and drops the rest without a word, so a visitor could push `X-Forwarded-For` out by sending many headers first; Go, and so Caddy, writes proxied headers sorted by name. A request that fills the table therefore gets 431 before its route runs, with the usual log line, and changes nothing. A browser's htmx POST through Caddy carries about 26 headers.
- An IPv4 address is its own key. An IPv6 address counts by its /64, the block one phone or home is handed, so a visitor cannot pass the limit by cycling the addresses of their own block. An IPv4 address mapped into IPv6 counts as the IPv4 address.
- A header that is missing, empty, or whose last entry is not one address gives the key `unknown`, which all such requests share. That is every request in local development and the tests. In production it means the proxy is not the Caddy described here, so the server logs one warning, without the header's value, the first time it happens while `COOKIE_SECURE` is true.

### Accepted risks

- A link works for whoever holds it. Someone who is forwarded a guest's text can attach their own email first. The guest then finds the invitation already set up and contacts the couple, who run `wedding unlink-email`.
- The holder of a link who confirms a mailbox of theirs on that guest, by signing in with a code sent to it, then has a verified session and can set the email of every party-mate whose email is still unconfirmed, and so sign in as them too. A link alone no longer can: it sets only its own guest's email. `wedding unlink-email` lists the party's other emails that guest may have set, for the owner to check.
- `POST /login` reveals whether an email is in use.

## Parties and RSVPs

A party is the group one RSVP covers. Parties and their listed members come from the import, and guests cannot add, remove or rename listed members.

Any signed-in member can edit the whole party, except other members' emails as the list below says, so one parent can answer for the other parent, the children and a plus-one in a single form:

- Each listed member's attendance and dietary need: none, gluten-free or vegetarian.
- The party's plus-ones, up to its limit.
- The party's message to the couple. Anything the three dietary choices do not cover, such as an allergy, goes here.
- An email for a listed member who has none, so that person can sign in themselves. Adding an email sends nothing to it. An email can be corrected until a code has been accepted for it; after that it is fixed, and every address sent for that member gets the same refusal, the fixed one included, so the page, which hides a fixed address, never confirms a guess at it. Correcting it ends that guest's outstanding codes. Email addresses are ASCII only: `core/email_address.zig` refuses others with a field error, because Postgres's `lower()` lowercases non-ASCII letters and the column's check could then refuse an address core accepted. An address is `local@domain`, at most 254 bytes. The local part is at most 64 bytes of the characters RFC 5322 allows unquoted, with no dot at its start or end and no two dots together. The domain is two or more labels separated by dots, each of letters, digits and hyphens, none empty or starting or ending with a hyphen, and the last all letters or, for an internationalised top-level domain in its ASCII form, starting `xn--`, as in `user@example.xn--p1ai`. So `a..b@x.co`, `a@-b.com` and `a@1.2` are refused.
- Whose email a member may set depends on how they signed in. A session from a claimed link, before any code was accepted for it, sets and corrects only its own guest's email; another member's needs a session a code was accepted for. Otherwise whoever holds one link could put an address of theirs on a party-mate, sign in as that member with a code sent there, and lock the member out until `wedding unlink-email`. `core/member_email.zig` decides it: the round and the path's id are judged first, so a closed round is still 403 and another party's id 404, and then another member's email from such a session is refused as `needs_code`, before the address is looked at. The Emails section of that session's page shows only the guest's own row, with no party-mate's form or address, and a line saying they can add the rest of the party's emails once they have confirmed their own. Under it is a plain form, with no htmx, that posts their own address to `POST /login`: it answers with the page holding the code form, and the code signs them in with a verified session and brings them back to `/rsvp`, revoking the session from the link. A guest with no email yet is told to add their own first.

A save holds the whole form: an answer for every listed member, and the message field, which may be empty to clear the message. A form that leaves out a listed member is refused with an error on that member's attendance and changes nothing. A member may stay at, or go back to, pending, so one person can answer for themselves before the rest of the party knows.

Every text a guest or the guest list gives, such as a name, a party label or the message, is valid UTF-8, and leading and trailing spaces, Unicode spaces such as the no-break space included, are trimmed from it before it is stored or compared. `forms.parseText` owns this rule and the trimming.

- The message refuses only control characters other than line breaks and tabs. It accepts every invisible character a paste may carry, bidi marks, embeddings, overrides and isolates included, so a message is never refused for a character the guest cannot see, such as a phone number a contact card wraps in a left-to-right embedding. That is safe because the RSVP page shows the message in its own block with `dir="auto"`, so an embedding left open ends with that block.
- A name or a party label refuses control characters, line breaks, tabs and the line and paragraph separators, every bidi character, the zero-width characters and every character that draws as nothing, such as the soft hyphen or the Hangul filler. Two exceptions keep real names and emoji: a zero-width joiner or non-joiner is accepted between two non-ASCII code points, as Persian names such as Alireza, the Indic scripts and emoji such as a couple, a family or the pride flag use them, and a variation selector or tag character is accepted after a visible character, as in a keycap or the England flag. A joiner at either end or beside an ASCII letter is refused. A name must hold a visible character.
- The name rule stops accidental duplicates: two names that look the same are the same bytes, so the matching rule in [Plus-ones](#plus-ones) sees them. It does not stop a look-alike made on purpose, such as one with a Cyrillic letter, and nothing depends on it doing so, because a plus-one has no email, token or session and the party's limit bounds how many there are.
- Every name a decision or the model takes is exactly what `forms.parseText` returns for it, and `forms.isParsedName` asserts that. So the loader returns each name byte for byte as stored, and every name or label an operator command takes from its arguments goes through `forms.parseText` before a lookup or a decision.

These rules live in `core/`, one decide function for each kind of change; see [Code structure](#code-structure).

### Plus-ones

The guest list says how many plus-ones each person may bring. A party's limit, `parties.max_plus_ones`, is the total for its members, and any member can use it. A party with a limit of zero never sees the plus-one part of the form.

- Adding a plus-one takes a name and a dietary need. Both are required, and the name must not match another member of the party: two names match when they are equal, ignoring ASCII case, once the text rule above has trimmed them, so "ana rivera" matches "Ana Rivera". This is the one rule for every name in a party: the guest list may not list two matching names in one party either, and the import matches a row to a guest by it. `state.namesMatch` holds it.
- A plus-one counts as attending from the moment they are added, and removing one deletes the row. The reports therefore count real people.
- A plus-one does not sign in. Whoever brings them answers for them.
- The limit is checked inside the transaction that adds the row, with the party's row locked, so two members adding at the same moment cannot exceed it.
- If the list later lowers a limit below what a party has added, the import reports it and keeps their plus-ones.
- `wedding plus-one add` keeps to the party's limit and the name rule as guests do, and ignores only the round's state. To allow a party another plus-one, raise `plus_ones` in the guest list and import it again. `core/plus_ones.zig` holds these rules.

### Invite rounds

Each party belongs to exactly one round, set by the list it was imported from. A round is in one of three states:

| State | When | What its guests see |
| --- | --- | --- |
| Not opened | `opens_at` is null or in the future | Nothing. Their links have not been sent and would not work. |
| Open | After `opens_at`, and before `rsvp_closes_at` if it is set | They can set up their invitation, download the calendar file and edit their RSVP. |
| Closed | After `rsvp_closes_at` | They can sign in and see their answers, read-only, with a line on how to reach the couple. Every party-editing route returns 403. |

An RSVP-by date means the end of that day in the event's zone, stored as UTC; see [Showing times](#showing-times).

## Pages and routes

Every state-changing route is a POST, so each form also works as a plain HTML form with JavaScript off.

| Route | Who | What it does |
| --- | --- | --- |
| `GET /` | Anyone | Landing page: the save-the-date and the calendar link, with the sign-in form or the signed-in state. |
| `GET /i/:token` | Anyone | The landing page for one guest, by name, with the form to add their email. |
| `POST /i/:token` | Anyone | An email. Attaches it to the guest, signs in, queues the confirmation, and shows the calendar link and an RSVP button. |
| `POST /login` | Anyone | An email. Known: queues a code and shows the code form. Unknown: says to use the texted link. |
| `POST /login/code` | Anyone | An email and a code. On success, a verified session and a redirect to `/rsvp`. |
| `POST /logout` | Signed in | Revokes the session, clears the cookie. |
| `GET /save-the-date.ics` | Anyone | The calendar file. |
| `GET /rsvp` | Signed in | The party's RSVP form while its round is open, or its answers read-only once the round has closed. The party's message is shown in its own block element with `dir="auto"`, so a bidi embedding in it ends with that block. Signed-out visitors are redirected to `/`. |
| `POST /rsvp` | Signed in | Saves every listed member's attendance and dietary need, and the party's message, in one submit. |
| `POST /party/plus-ones` | Signed in | A name and a dietary need. Adds a plus-one if the party is under its limit. |
| `POST /party/plus-ones/:id` | Signed in | Changes a plus-one's name or dietary need. |
| `POST /party/plus-ones/:id/remove` | Signed in | Removes a plus-one. |
| `POST /party/members/:id/email` | Signed in | Sets or corrects a listed member's email while it is unverified: the guest's own from any session, another member's only from a session a code was accepted for. |
| `GET /healthz` | Anyone | 200 when the database answers, 503 otherwise. |
| `GET /static/*` | Anyone | Files under `static/`. |

Every `/party` route checks that the guest in the path belongs to the session's party. A guest id from another party gets a 404.

### htmx conventions

- Write each form as a real form (`method="post"` and `action`) and add `hx-post`, `hx-target` and `hx-swap` on top.
- A request with the `hx-request` header gets only the fragment that changed. Without it, the same request gets a 303 redirect on success, or the full page with errors on failure. `htmx.zig` holds the helper that decides.
- One exception: a plain-form `POST /login` that sends a code answers 200 with the whole page holding the code form, not a 303, because no GET route shows the code form. A guest who reloads that page posts again, and the per-email limit counts the request like any other: the fourth in 15 minutes gets the 429 page, never a 500 or a code beyond the limit.
- Status codes: 422 for a form the server refused (an invalid, unknown or taken email, a wrong, expired or used code, an RSVP without an answer for every listed member, a plus-one over the limit or with a name the party has), 409 for an invitation already set up, 429 over a rate limit, 404 for a link that works for nobody and for a `/party` id that is not one of the session's party, a number or not, 403 for a request from another origin, for a change to a party whose round has closed and for another member's email from a session no code was accepted for, and 431 for a request whose header lines fill `request_headers_max`, which might have dropped `X-Forwarded-For`. An id that is not a positive number as `std.fmt` prints it, such as `abc`, `0`, `01` or one of 19 digits, names no guest, so it is the 404 whatever the round's state. A 404 to an htmx request carries `HX-Refresh: true`, so the browser reloads the page it is on: for a `/party` route that is `/rsvp`, which shows the party as it is now.
- When `dispatch` answers a request itself, with no handler's view (a 500, a 403 from another origin, or a 431), an htmx request gets one sentence of plain text with `HX-Retarget: #request-error` and `HX-Reswap: innerHTML`. htmx 4.0.2 swaps every status but 204 and 304 into the form's target, so without them the error text would replace the form and what the guest typed. `#request-error` is an empty `role="alert"` paragraph at the end of every page, after `<main>`. The stylesheet hides it while it is empty and makes it `position: sticky; bottom: 0`, so it shows at the foot of the screen and, scrolled to the end, sits below the page's last button instead of over it. The sentence tells the guest to reload to see what was saved. Every fragment then ends with the alert emptied, an empty `#request-error` with `hx-swap-oob="true"`, which htmx 4.0.2 lifts out of the response before the main swap and swaps over the page's own by its id, whatever the main swap is. `dispatch` appends it after the handler, to every htmx POST that answered with an HTML body, so no handler can leave it out. A GET always answers with the whole page, whose own alert is empty, and an answer with no body (`HX-Redirect`, `HX-Refresh`) loads a page. A 431 reaches it only when http.zig kept the `HX-Request` header, which a full header table may have dropped; otherwise it gets the plain text.
- An invite link's claim, done with htmx, answers with `HX-Replace-Url: /`, so the token leaves the address bar as it does after the plain form's 303.
- Each fragment has one view function, and full pages call the same functions.
- A failed validation returns status 422 with the form and its error messages. htmx 4 swaps 4xx responses by default; add no configuration for it.
- After a code is accepted, respond with `HX-Redirect: /rsvp`.
- `GET /rsvp` always answers with the whole page, `HX-Request` or not, because htmx asks for a page with that header when it restores history.
- The RSVP page has three sections, `#answers`, `#plus-ones` and `#emails`, and each form swaps the inner HTML of its own section. A change done with htmx answers 200 with that section, loaded again after the change committed, so it holds a new plus-one's own forms. A refused one answers 422 with the section holding the form as it was sent and its errors. Without htmx a change answers with a 303 to `/rsvp`, and a refusal with the whole page at 422.
- A change from somebody not signed in, or whose round has not opened, goes to `/`: a plain form by a 303, an htmx request by a 200 with `HX-Redirect: /` and no body. A change to a party whose round has closed answers 403: a plain form with the read-only page, an htmx request with `HX-Refresh: true` and no body, so the browser loads the read-only page. Both are decided before a form that does not parse is refused, and so is a `/party` id outside the party, so such a form gets the same status a parsed one would.
- Another member's email from a session no code was accepted for answers 403 with the Emails section, which says what is wrong and how to confirm the guest's own email: an htmx request gets the section, swapped in like a 422's since htmx 4.0.2 swaps a 403, and a plain form the whole page at 403. It is decided after the round and the id and before a form that does not parse is refused, so such a form gets the same 403.
- Every form htmx takes over carries `hx-sync="drop"`, so htmx 4.0.2 drops a submit, by tap or by Enter, made while that form's request is in flight, and a double tap sends one request. htmx has already prevented the native submit, so a dropped one sends nothing. Without it, htmx's default `hx-sync` of "queue first" would queue the second tap and send it after the first. htmx puts the `htmx-request` class on the form meanwhile, and site.css greys its button; htmx sets no `aria-busy` or other attribute assistive technology reads. The button is not disabled: `hx-disable` would disable the focused button, the browser would move focus to `<body>`, and htmx's swap, which restores focus by id to the element that had it, would restore nothing. Turning off the button's pointer events would do the same, since a second tap would land on the page behind it. A view test (`html.expectEveryHtmxFormDropsRepeats`, in the views' example tests and fuzz targets) fails when a form with `hx-post` lacks it. With JavaScript off nothing changes: a double tap sends two requests, each answered as one would be. The confirm-your-email form in the Emails section is a plain form and is not covered either way: a double tap on it can send two `POST /login`, each making a code and ending the one before, and two such double taps use up the three codes an email may have in 15 minutes.
- A request that never answers shows the guest nothing but the greyed button until htmx's own timeout (`defaultTimeout`, 60 seconds in 4.0.2) aborts it and frees the form, and a network failure is silent too: htmx fires `htmx:error`, swaps nothing and takes `htmx-request` off. Saying so to the guest would take a script listening for that event, and the site loads no third script, so it stays as it is.
- htmx 4 differs from the version 2 most examples show: attribute inheritance is explicit (`hx-target:inherited`), events are named like `htmx:after:swap`, and extensions load by script tag with no `hx-ext`.

### Rendering HTML

Rendering is its own layer. A handler never writes HTML, and a view never decides anything.

- Templates are `.html` files in `src/views/templates/`, embedded with `@embedFile` and printed with `std.fmt`. There is no template library. The compiler checks each template against its arguments, so a placeholder without a value, or a value without a placeholder, does not build.
- Each page and each fragment has one view struct and one function, `render(w: *std.Io.Writer, view: View) !void`. Full pages call the fragment functions, so htmx responses and page loads cannot drift apart.
- Loops and conditions are Zig in the render function, each iteration printing a smaller template. Templates hold markup and placeholders only.
- Escaping is by type. `Html` wraps text and escapes it when printed. `Raw` wraps markup that another render function produced. A view struct may not hold bare bytes anywhere inside it: `views/html.zig` has a compile-time check that walks each field through optionals, error unions, pointers, arrays and the fields of structs, unions and tuples, stops at `Html` and `Raw`, and rejects any pointer, array or vector of `u8`. An email's plain-text body prints the same `Html` values unescaped, through a type private to `views/email.zig`, so no page can. A type with more than `limits.view_types_checked_max` distinct types inside it does not compile, so no type passes unchecked. Every view struct goes through it. Guest text therefore cannot reach a page unescaped.
- Templates contain no inline CSS or script. Literal braces would have to be doubled, and neither belongs there.
- Emails are views too (`views/email.zig`), with a text and an HTML version of each.
- `views/layout.zig` writes the page shell: title, Open Graph tags so a shared link previews well, the stylesheet, and the two scripts.
- Static URLs carry `?v=<build id>`, the commit hash passed to the build as `-Dbuild-id=<hash>`, or `dev` without it. Building or installing `wedding-server` or `wedding-release` with any `-Doptimize` other than Debug fails unless `-Dbuild-id` is 7 to 64 lowercase hex digits, a git commit hash in short or full form, and the message names the flag. So a deploy cannot ship `?v=dev`, or an empty `?v=` from an unset variable such as `-Dbuild-id=$SHA`. A Debug build takes any build id. The test step needs no build id, so `wedding fuzz` is unaffected.
- `static.zig` opens the requested file under `static/` on each request and streams it in chunks of `limits.static_chunk_bytes_max`. Files of a real build id are sent with `cache-control: public, max-age=31536000, immutable`. Files of the `dev` build id are sent with `cache-control: no-cache`, because their URLs do not change when a file is edited. The header is set only once the first read succeeds, so a 500 is never cacheable. A client that goes away mid-body ends that response and closes its connection: once a response has started going out, `dispatch`'s steps after the handler add no header and no 500 to it, and the request line still logs it. The server checks at start-up that `static/` opens, and exits naming it when it does not.
- A static file is served only when its path is letters, digits, `.`, `_`, `-` and `/`, with no empty or dot-leading segment and no symlink on the way, and when http.zig knows a content type for its extension. Anything else gets the same 404. So a file named `logo@2x.png` must be renamed, such as to `logo-2x.png`, and a file type http.zig does not know, which `httpz.ContentType.forExtension` returns as `UNKNOWN`, needs a mapping added to `static.zig` before it can be served.
- A page writes `layout.renderStart`, then its own content, then `layout.renderEnd`, so no page has to render its body into a buffer first.

```zig
// views/html.zig
pub const Html = struct {
    text: []const u8,
    pub fn format(self: Html, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try escape(w, self.text); // & < > " '
    }
};

// views/rsvp.zig
// <li><strong>{[name]f}</strong>: {[attendance]f}. Dietary needs: {[dietary]f}.</li>
const answer_row = @embedFile("templates/answer_row.html");

fn renderAnswersRead(w: *std.Io.Writer, view: Answers) std.Io.Writer.Error!void {
    try w.writeAll(answers_list_start);
    for (view.members) |member| try w.print(answer_row, .{
        .name = member.name,
        .attendance = html.Html{ .text = attendanceLabel(member.rsvp) },
        .dietary = html.Html{ .text = dietaryLabel(member.dietary) },
    });
    // ...
}
```

## Email

Nothing sends email inside a request. A route inserts a row into `email_outbox` in the same transaction as the change that caused it. Two emails exist:

- **Claim confirmation:** "you're on the list", the date, a link to the calendar file, and a link back to the site. It also lets a guest notice a mistyped address.
- **Login code:** the six digits and how long they last.

The outbox worker is a thread in `wedding-server`, started after the migration check, with its own connection from the server's pool. Each tick it takes the outbox lock, loads two batches and today's counts in one read-only transaction, and asks `core/outbox.zig` what to do: send the oldest due login code, or else the oldest due confirmation, within the daily caps, or set a row aside. The batches are the oldest unsent login codes and the oldest unsent confirmations, each leaving out rows with 5 attempts, so no number of rows that failed for good or wait for tomorrow can keep a guest's code behind them. A login code older than the code's 10-minute lifetime is never sent, since the code in it no longer works; the login code query leaves those out too. `outbox.Batch` states the queries. After a send or a row set aside it looks again at once. After a send the provider failed it waits longer, as below. Otherwise it sleeps `limits.outbox_idle_ms`, 3 seconds: when nothing is due, a cap is reached, another worker holds the outbox, the send failed for the row's own reasons, or the tick failed.

A row is sent only while a guest has its address. `wedding unlink-email` removes an address and leaves its queued rows, so a row whose address no guest has now, and a row holding a value core refuses, are set aside: core gives the row its fifth attempt and a `last_error` starting `set aside: `, such as `set aside: no guest has this address now` or `set aside: a stored value breaks core's rules: body_text`, and the worker never looks at it again. One bad row therefore stops nothing behind it. A row whose `attempts` was the bad value is left with 5 and a `last_error` naming `attempts`. Nothing reads 5 attempts as five failures: the caps count `sent_at`, `wedding outbox` shows such a row as `set_aside` with its reason, and `wedding report` reads no attempts. One gap remains, because a row names an address and not a guest: an address unlinked from one guest and added to another before the row is sent goes out to the second. A login code in it works for nobody: the code's hash is keyed by the first guest's id, and the unlink ended it. A confirmation holds nothing private. A row set aside while no guest had its address stays set aside when a guest adds that address again, so that confirmation is not sent unless the operator queues it again with `wedding retry-email`, below. A login code whose `created_at` is `-infinity` is older than every batch's window, so it is never loaded and never set aside, and `wedding outbox`, which reads every unsent row, stops on it until the owner sets the column by hand.

Each send is claimed before the request goes out, in a short transaction of its own: `attempts = attempts + 1` where `attempts` is still what was loaded. The request then runs with no transaction open and no row locked, and the result is recorded in a second short transaction: `sent_at` and Resend's id, or `last_error` alone, since the claim already counted the attempt, or, for a failure that is the provider's, `last_error` and the attempt given back, as below. A guest's request never waits on a send. The call to Resend:

- `POST https://api.resend.com/emails` with `Authorization: Bearer <RESEND_API_KEY>` and a JSON body of `from`, `to`, `subject`, `html` and `text`, each string escaped by `mailer.writeJson`, so no byte of a name, subject or body can end its field.
- A `User-Agent` of `wedding-server`. Resend answers 403 without one.
- `Idempotency-Key: outbox-<id>-<created_at>`, the row's `created_at` in microseconds since 1970, such as `outbox-7-1798761600000000`. An id alone repeats: a development database reset, or a second environment sending with the same Resend account, numbers its rows from 1 again, and Resend would answer a new row's send with an old row's result and send nothing. The time makes such keys differ unless two rows with the same id were made in the same microsecond. Resend accepts keys of 1 to 256 characters, and answers 400 `invalid_idempotency_key` to any other; this one is at most `limits.idempotency_key_bytes_max`, 64. Two environments on one account still share its daily quota, and each caps only its own rows. Resend keeps a key for 24 hours: a second request with the same key and body in that time returns the first one's answer and sends nothing, with the same key and another body it is refused with 409 `invalid_idempotent_request`, and while the first is still being processed with 409 `concurrent_idempotent_requests` ([Resend's documentation](https://resend.com/docs/dashboard/emails/idempotency-keys)). The documentation describes the first answer returned for a key whose email was sent, and does not say what a key returns when its first request failed. That is unverified: the design assumes a failed request stores nothing Resend would replay, so the same key sends on the next attempt, as a failed row queued again by `wedding retry-email` needs.
- `Accept-Encoding: identity`, no redirect followed, and the connection closed after the call. The client keeps no connection at all (its pool's `free_size` is 0), since one whose write failed would otherwise go back to the pool and fail every later send.
- A 2xx took the email, whatever its `Content-Encoding`: a body in an encoding other than identity is not read, so the row is sent with no id. Its `id` is stored in `provider_id` when it is one `outbox.isProviderId` accepts, and otherwise the row is sent with none. Anything else fails, and `last_error` holds the status and Resend's error `name`, such as `resend 422 validation_error` or `resend 503`, but never Resend's `message`, which may quote the address, and never the key or the body.
- **A failure that is the provider's uses up no attempt**, by the owner's decision of 2027-01-01, which replaced his earlier one that retries are not spaced. `outbox.providerFailure` names two classes. `account_refused` is a 401, 403 or 429: a key that is missing, wrong or revoked; a key not active, or a sender or domain Resend has not verified; or the rate limit or daily or monthly quota, which the owner may have to fix. `provider_unavailable`, which needs only waiting, is a 5xx; a 408; a 409 `concurrent_idempotent_requests`, Resend still holding an earlier request with the same key, as after a timeout; or no answer with a status at all: a send or connect timeout, a refused or lost connection, no route to the host, a failed TLS handshake or DNS lookup, an answer that is not HTTP, cut off or whose head is too long, or a failure on this machine before an answer, such as no memory or no free descriptor. The mailer gives every one of those last as `outbox.Result.unanswered`: nothing the row holds reaches the connection, the lookup or the head Resend sends back, so only an answer with a status can be the row's. Either way every row would fail alike, so `outbox.record` gives the claimed attempt back (`attempts = attempts - 1` where it is still the claimed count) and stores `last_error` as the class's prefix, `account refused: ` or `provider unavailable: `, and the status and name, such as `provider unavailable: resend 503`. Once the provider answers, the row goes with no command. An outage loses no email, with two exceptions: a login code still expires after its 10 minutes and is never sent late, and a row a day old counts each try; each is below. The attempt is claimed before the call and given back only after it, so a worker killed during such a send keeps the claim: every send whose failure was not recorded counts against the 5, and a process that dies in each send still stops after 5. 400 stays the row's: Resend names a malformed key `validation_error` as it names a bad field, so a 400 cannot be told from a row's fault. So do 422, a 409 `invalid_idempotent_request` (the key reused with another body) or one that names no error, and every other 4xx and 3xx; each uses an attempt.
- **The worker slows down while the provider fails.** A provider failure ends the tick, and the worker waits `outbox.Pace.waitMs`: the idle interval doubled for each provider failure in a row, 6, 12, 24 and 48 seconds, then `limits.outbox_provider_wait_ms_max`, 60 seconds, until the provider accepts a send or answers for a row, when it is back at 3 seconds. An outage costs one request and one error line a minute at most, where it cost 28,800 a day. The cap is a minute because a login code lives 10: a longer wait would let codes queued as the provider came back expire unsent. Resend's `retry-after` header is not read; the doubling reaches a minute within 5 failures, and a 429 for the daily quota lasts until 00:00 UTC whatever it says. The count lives in the worker's memory (`outbox.Pace`), so a restart starts again at 3 seconds, which costs one or two more requests to a provider still failing and nothing else. A row that fails alone keeps the worker at this pace too: while it is the only row due, nothing shows the provider is up, so each of its failures is one more in a row, and a login code queued meanwhile waits for the next tick, up to about 75 seconds, the minute's wait and a try's 15-second timeout.
- **No row can hold another of its kind.** Without an attempt spent, a row that Resend answers 500 to every time, for reasons of its own, would be tried first on every tick and hold every confirmation behind it for good. So the worker remembers, in memory, each row a provider failure came from that the provider has not taken since, in the order of their last failures (`Pace.failed`, up to `limits.outbox_pace_rows_max`, 128, what two batches hold; a provider failure moves its row to the end, an acceptance takes it off, and a full list drops its oldest, which then goes as a row not listed). Of each kind, a due row not on the list goes before every row on it, oldest first, and when only listed rows of the kind are due, the one whose last failure is oldest goes, so they take turns. The guarantee: **no row can hold another of its kind, because a row that has not failed goes before every row that has, and rows that have failed take turns.** A row leaves by being sent, by an answer with a status that is its own, by expiring if it is a login code, or by turning a day old and using its 5 attempts. The worker cannot tell a row's own fault from the provider's when no status says so, and does not try: a failing row is tried in its turn, at the provider's pace, using no attempt until it is a day old. Alone at the one-minute cap that is 1,419 tries in its first day, in a simulation of the worker's rules, then 5 counted ones and `failed`; with other rows being sent, the pace comes back to 3 seconds with each send, so it is tried more often. Login codes still go before every confirmation, since a guest waits for one, so a code that always fails holds the confirmations until it expires, 10 minutes, and an address gets at most 10 codes a day; in the simulation a failing code ahead of 5 confirmations held them 644 seconds. Failing codes that keep arriving hold the confirmations for as long as they come: in the simulation, a failing code every 9 minutes 50 seconds for 100 minutes held 5 confirmations 99 minutes, up to about 100 minutes a day for one address that asks again each time. Codes stay first all the same, since a guest is waiting on each code and on no confirmation, and the other order lets a code expire behind confirmations during an outage, as above. Codes first is why a code is not held by confirmations: with the list alone deciding, a code that failed once during a 9-minute outage waited behind the 63 confirmations not yet tried and expired unsent; with codes first it was sent at 583 seconds, as behind one. The worker loads each batch as `load.outboxBatch` orders it, the rows not listed by id, then the listed ones in the list's order, so listed rows cannot keep a row not listed out of the batch: 64 listed confirmations no longer hide the rows behind them, and the listed rows the batch leaves out come into it as the ones in it fail and move to the end. The guarantee holds while no more than 128 rows are each failing for themselves: each failing row ahead costs a good row about a minute, once, since the wait grows while no row is sent. In the real worker, 70 failing rows ahead held 5 good ones 68 minutes and 128 held them 126 minutes, sent after 133 ticks. Past 128, a full list drops its oldest, which then goes as a row not listed, so with 130 failing rows the good ones behind are never tried, and the day-old rule is what ends it, once the 130 fail as day-old rows. An outage is not this case: each send the provider takes removes its row from the list. The caps count as before. A row the testing domain refuses, Resend's 403 `validation_error` to any address but the account's own, which no code can tell from an unverified domain, is such a row: it takes its turns and holds no other row. A test with a real key still sends from a verified domain, or with an outbox holding only the account owner's own address.
- **A row a day old counts every try.** A provider failure of a row made `limits.outbox_give_back_hours_max` (24) hours or more before the send is the row's own (`outbox.ownFailure`): `record` keeps the attempt, the log line ends `reason=the email is a day old, so the provider's failure uses an attempt`, and the worker still waits at the provider's pace. Without it, a row that fails alone, which cannot be told from an outage, is tried once a minute for ever, about 1,440 requests and error lines a day, and `wedding retry-email` refuses it for its attempts left. With it, such a row fails after 5 more tries and shows as `failed`, its last error without a prefix, such as `resend 503`, where the owner sees it. An outage longer than a day fails the rows older than a day, one every five minutes or so at the cap, and `wedding retry-email <env> failed` queues them again once Resend answers; after a day-long outage the owner is involved anyway. A row queued again keeps its `created_at`, so each of its tries counts: 5 of them, and if the provider still fails it shows as `failed` again, since it has been looked at and the owner queues it once more when Resend is back. It keeps its `Idempotency-Key` too: Resend's 24 hours for the key have passed, so the key no longer stops a copy, and a new one would not either. In a simulation of the worker's rules, an outage from hour 20 to hour 30 of rows made at hour 0 and at hour 3 failed all 20, each as it turned a day old during the outage, one every five minutes or so at the cap, while 10 rows made at hour 10 used no attempt and were sent with one each after it. A confirmation that has waited a day behind the daily cap has no give-back left: a short outage costs it an attempt, and one of 5 tries the row. Each shows as `failed`, and `wedding retry-email <env> failed` sends it.
- **A provider that fails some sends and takes others fails no row before it is a day old.** No acceptance makes another row's failure count, so a row counts only its day-old tries. In a simulation of the worker's rules that counts its waits, 240 confirmations were all sent within a day with 503s to every other send, two sends in three, one in three, two in four and three in five. With failures at random, 2,000 confirmations over 5 seeds: at 10%, 30% and 50% all were sent, within an hour, 3 hours and 10 hours; at 70%, 90% and 99% none failed in the first day, but up to 730, 1,841 and 1,992 were still waiting after it, and by the third day 105 to 141, 526 to 539 and 506 to 512 had failed as they turned a day old. Each is logged at error, shows as `failed`, and `wedding retry-email <env> failed` queues them once Resend is steady.
- `wedding retry-email <env> <id>|failed [--apply]` queues a row again: one by its id, failed or set aside, or with `failed` the rows out of attempts and not set aside, the oldest `limits.outbox_retry_rows_max` (64) of them a run, saying when there are more. A set-aside row goes only by id. An id is digits alone, with the `#` `wedding outbox` prints or without it. `failed` passes over, silently, the rows `decideRetry` would refuse, login codes past their lifetime and rows to an address no guest has, so they never fill a run and keep the rows behind them from being queued; `load.failedRows` leaves out only those, and `wedding outbox` still lists them. With `--apply` the command first says on standard error that it is waiting for the worker to record any send in progress, since that wait can last a send's 15 seconds. Each queued row gets `attempts = 0` and `last_error = ''`, where `attempts` is still what it loaded and `sent_at` is null. `outbox.decideRetry` queues a row the worker would send now but for its spent attempts: one out of attempts, or set aside, whose stored values now pass core's checks, whose address a guest has, and, for a login code, still within the code's 10 minutes. It refuses a sent row, a login code past its lifetime (the guest asks for a new code), a row whose address no guest has (the worker would set it aside again), and a row with attempts left, naming which. A row that still holds a value core refuses stops the command, as every loader does. The daily caps still decide when the worker sends a queued row. A failed row queued again keeps its `Idempotency-Key` and body. Resend sent nothing for a request that failed, so the retry sends; when an attempt Resend in fact took was recorded as failed, such as a timeout after Resend received it, a retry within 24 hours of that attempt gets the first answer and sends nothing, and a retry later than that delivers a second copy.

The standard library's client has no timeout of its own, so the call runs as an `std.Io` task beside two sleeping ones. When `limits.resend_connect_timeout_ms_max` (5 seconds) passes before the connection is open, TLS handshake included, or `limits.resend_send_timeout_ms_max` (15 seconds) passes before the answer is read, the call is canceled, which `std.Io.Threaded` does by interrupting the syscall it is blocked in, and the row fails with `resend: connect timeout` or `resend: timeout`, a provider failure. So a peer that takes the connection and never answers holds each try 15 seconds and then the wait, at most 75 seconds a try, using no attempt. A login code queued during such an outage goes on the next tick, before every confirmation, and after it has failed it still goes before every confirmation, as the first listed code, so while it is the only code it is tried every tick: 8 to 10 times within its 10 minutes at the waits above and 15 seconds a try, 10 when it is queued as the outage starts and fewer when the wait has grown before it, whatever the confirmations due, and it goes once the provider answers. With other codes due, the codes not yet tried go first, each once, and then the codes take turns. The DNS lookup cannot be interrupted: it goes through glibc's `getaddrinfo`, which runs until the resolver gives up, as `resolv.conf` bounds it, and the worker waits for it. Every read is bounded: a response head over `limits.resend_head_bytes_max` fails with `resend: response head too long`, and a body over `limits.resend_body_bytes_max` is not read, which for a 2xx means no id. A refused connection fails at once with `resend: connection refused`, a connection that ends before the answer with `resend: connection lost: ` and the error's name, such as `HttpConnectionClosing`, and an answer that is not HTTP or cut off, or any other error before an answer, with the client's error name, such as `resend: HttpHeadersInvalid`, `resend: HttpRequestTruncated` or `resend: NetworkUnreachable`: all provider failures. Certificates are verified against the system's, loaded at start-up. When none are found, the server logs `outbox: no CA certificates found on this machine, such as /etc/ssl/certs/ca-certificates.crt, ...` and exits 1, since every send would fail. Certificates are verified against the time of each send, so a server that runs for months accepts a certificate Resend renewed after it started.

Never sending a row twice:

- **Two server processes during a deploy, each with a worker.** Only the worker holding the outbox lock ticks, a session-level advisory lock it tries and never waits for, and holds across the send. A worker that finds it taken sleeps. The lock is what keeps a row mid-send from a second worker: that row is claimed and still unsent, so a second worker without the lock would load it, claim it at its new count and send it again. The claim's condition on `attempts` settles only two claims made from the same load.
- **The worker killed, or its connection lost, after Resend took the email and before `sent_at` is recorded.** The row keeps its claimed attempt and no `sent_at`, and the lock goes with the session. The next tick, in this process or another, sends it again with the same `Idempotency-Key`, and within 24 hours Resend returns the first answer and sends nothing.
- **A timeout or a lost connection after Resend received the request.** The row records it as the provider's failure, with its attempt given back, and a later tick sends it again with the same key. Every try before the row is 24 hours old is covered, since the first request Resend saw came after the row was made; see what remains possible below for one after that.
- **The record failing after a successful send**, such as a database that is away for a moment. The worker keeps the result in memory and records it at the start of its next tick, before it loads anything, so it sends nothing again while the process lives. If the process dies first, the case above covers it.
- **The row deleted by hand between the claim and the record.** The record finds no row, the worker logs `result=not_recorded` and drops the result, and goes on.
- **A result recorded late, after another worker sent the row.** When Postgres ends the worker's session during a send, as on a failover, the lock goes with it, and a second server's worker may send the row and record it. The first keeps its result and records it on its next tick, on a new connection. Both records change only a row with no `sent_at`, so the late one changes nothing and logs `result=not_recorded`.
- **`wedding retry-email` run while the worker sends the row.** With `--apply` the command takes the outbox lock as a transaction-level advisory lock, waiting for it, before it loads the rows `for update`, so it waits for a send in progress to be recorded, and a worker that tries the lock before the command commits finds it taken and sleeps. The command then sees the row as the record left it: sent, it refuses; failed, it queues it. Its update and the worker's claim and records each change a row only where `attempts` is what they loaded, so any order that slips past the lock changes nothing twice. The dry run takes no lock and may show a change the apply then refuses. The wait lasts one tick, whose send the timeouts above bound but for the DNS lookup, or, when the worker's host vanishes, until Postgres ends that session within about 60 seconds, as below. The command's socket timeout, `limits.database_command_socket_timeout_ms_max` (2 minutes), ends a longer wait with a stop line.

The lock can outlast its worker by about a minute. A session-level lock ends only with its session, and the statement, lock and idle-in-transaction timeouts do not end a session idle outside a transaction; the worker's own socket timeout and keepalives act only on its end, so it closes that connection and opens another, whose try finds the lock still held, and sleeps. Postgres ends the old session once its keepalives find the client gone, within 60 seconds, as [Database](#database) describes, and the next tick after that sends. A code queued meanwhile goes out that much late.

What remains possible: a row Resend took whose `sent_at` was never recorded, and which is sent again more than 24 hours later, is delivered twice. That takes the record to fail and the process to die before its next tick, and then no worker to reach the row for a day, as when the database or every server stays down that long. Within 24 hours, every second send of a row is Resend's to refuse. The same holds for a row queued again by `wedding retry-email` more than 24 hours after an attempt Resend took and the worker recorded as failed, such as a timeout: that copy is delivered twice. The command cannot tell such a row from one Resend never took, since both record only an error.

Since provider failures use no attempt for a day, one more case reaches past the 24 hours: a send Resend took whose answer timed out or whose connection was lost, after which the provider keeps failing, with 5xx, timeouts or no connection, until the row is a day old, and a later try is accepted. If Resend's window runs from the first request it saw, that try can deliver a second copy. The day-old rule narrows it: from the row's 24th hour each try counts, so at most 5 tries go after it, fewer by the attempts the row used before, and the copy needs the provider to take one of them; after that the row is `failed`, and only `wedding retry-email` sends it again, the case above. It takes an outage of about a day with an answer lost inside it, and reaches only confirmations, since a login code is never sent after its 10 minutes; a second "you're on the list" holds nothing a guest could misuse. Nothing cheap closes it: telling such a row from one Resend never took needs a record that survives the later failures' `last_error`, a column the design does not add, and counting attempts for timeouts again would bring back the loss of rows to an outage that this rule removes. Before this rule the same case needed a worker that could reach no row for a day, as above.

The day's caps count rows whose `sent_at` is at or after 00:00 UTC, when Resend's daily quota resets, with the query `wedding outbox` uses for "sent today" (`load.sentToday`). At `EMAIL_DAILY_CAP` every row waits until the day turns; confirmations also wait once they reach the cap less the 20 sends kept for login codes. The server refuses an `EMAIL_DAILY_CAP` of 20 or below, 0 included: such a cap never sends a confirmation, and 0 sends nothing, leaving a server that looks healthy where no guest can sign in. `wedding-release migrate`, `wedding dev-db` and `wedding smoke` read the server's configuration and refuse it too. A code that waits past its lifetime is never sent.

`MAILER=log` replaces the Resend call with a block on standard output: a line `mailer: outbox <id> <kind> to <address>`, then the text body, each line behind `mailer: | `. It holds the login code, so it is for development and tests only: the server refuses to start with it when `COOKIE_SECURE` is true, and in a release build. Tests read codes straight from `email_outbox`.

The worker logs one line for each send attempt, such as `id=12 kind=login_code attempt=1 result=sent` or `result=failed error=resend 503`, one for each row set aside with its reason, and one for each tick that fails, naming the error and, for a stored row core refuses, its table, id and column. A send is logged at level info, a row set aside or left unsent, unrecorded or not set aside because it changed at warning, and a failed send or tick at error. A send the provider failed is an error too, one line per tick for as long as the failure lasts, a minute apart at most, such as `id=12 kind=claim_confirmation result=provider_unavailable error=resend 503 next_try_ms=24000 reason=the provider failed, not the email; no attempt used`, with the class, the status or error name and the wait before the next try. A provider failure of a row a day old says it counted: `attempt=2 result=failed error=resend 503 next_try_ms=60000 reason=the email is a day old, so the provider's failure uses an attempt`. None holds an address, a code or a body. Its loop never ends on an error: a tick that fails because the database is away, the clock is out of range or memory is refused is logged, and the worker sleeps and tries again. A worker that returned would leave a server that looks healthy and sends no email. After `limits.outbox_ticks_without_rest_max` ticks that each sent or set aside a row, it sleeps once anyway, so a row something outside the code keeps putting back cannot make it spin. The server has no signal handling yet, so the tests stop the worker with `Worker.stop`; SIGTERM ends it at any instant, which the cases above make safe.

Sending from the couple's domain needs the SPF and DKIM records Resend provides. Its free plan allows 100 emails a day and 3,000 a month. If more than about 80 guests set up their invitations in one day, the remaining confirmations go out the next day; a paid month removes the daily limit.

`server/mailer.zig` is the only module that knows the provider, so changing provider means replacing its send function.

## The calendar file

`core/ics.zig` turns `core/event.zig` into an iCalendar file with one event. It is a pure function with tests for:

- CRLF line endings and folding of lines longer than 75 octets.
- Escaping of commas, semicolons, backslashes and newlines in text.
- An all-day event (`DTSTART;VALUE=DATE`, with `DTEND` the following day) when no time is set, which is the case until the couple fills it in, and a timed event in UTC (`DTSTART:20271014T230000Z`) otherwise.
- A stable `UID`, so downloading it twice updates the event instead of duplicating it.

The route serves it as `text/calendar; charset=utf-8` with `Content-Disposition: attachment; filename="save-the-date.ics"`. The landing page also offers an "Add to Google Calendar" link built from the same event data.

## Look and feel

Milestone 1 ships plain pages: semantic HTML and one small stylesheet that makes them legible on a phone. Milestone 2 designs them. These rules hold in both:

- Pages are designed at phone width first.
- The front end has no build step: plain CSS files served from `static/`.
- `static/css/tokens.css` defines colours, type, spacing and motion durations as custom properties, and other stylesheets take those values only from the tokens.
- Every flow works with JavaScript off, as plain forms and page loads.
- Fonts are self-hosted. Images declare their width and height.

### JavaScript

The site loads two scripts and no others:

- htmx, vendored.
- `static/js/local-time.js`, a few lines that show times in the viewer's zone.

Adding a third needs a reason that CSS and the server cannot cover, written down here first. There are no inline scripts.

### Showing times

Stored times are UTC and carry no zone. A zone is applied only where someone reads or types a time:

- **Pages.** The server writes `<local-time datetime="2027-04-15T03:59:59Z">April 14, 2027</local-time>`. The text inside is the date in the event's zone, which is what a browser without JavaScript shows. `local-time.js` defines that element and replaces its text with the viewer's own date and time, using `Intl.DateTimeFormat`. Because it is a custom element, it also works on content htmx swaps in, with no event wiring.
- **All-day dates.** A date with no time, such as the wedding's while the event has no start time, is plain text and never goes through `<local-time>`: shifting it into the viewer's zone would move the day for a viewer far from New York. `event.shown` decides which form the save-the-date gets.
- **The calendar file.** Times are written in UTC, and each guest's calendar app shows them in its own zone.
- **Operator commands.** They print and accept dates in the event's zone and convert at the edge.

Every time the site deals in lies in the years `limits.year_min` to `limits.year_max`, 2000 to 2099, both in UTC and in the event's zone (`time.isUsable`), so the first hours of 2000-01-01 UTC are outside it. The clock is read through `time.clock`, which refuses a reading outside that range with `error.ClockOutOfRange`: each request on the server, a command once when it starts, and `send-invites` before each guest. A machine whose clock is outside it gets `stopped: ClockOutOfRange` from every command, and a 500 from every route, `/healthz` included. That is intended: such a server is broken, since every time it stored would be refused when read back, and should be seen as down.

The event is in New York City, so the event's zone is Eastern time, as one fixed UTC offset in `core/event.zig`: UTC-4, `event.utc_offset_minutes`. Every date the site shows falls in daylight time, so one offset is correct for all of them, and an RSVP-by date of April 14, 2027 is stored as `2027-04-15T03:59:59Z`.

### Animation

Animation is milestone 2 work, and it is CSS. htmx needs no script for any of it:

1. **Plain CSS animations** for entrances and scrolling on the landing page.
2. **Swap classes.** htmx adds `htmx-swapping` to the target before a swap, `htmx-added` to new nodes after it, and `htmx-settling` while they settle. `hx-swap="outerHTML swap:300ms"` holds the old content long enough to fade out. An element that keeps its `id` across an `innerHTML` or `outerHTML` swap transitions from its old attributes to its new ones.
3. **View Transitions.** `hx-swap="outerHTML transition:true"` turns one on for a swap, and `<meta name="htmx-config" content='{"transitions":true}'>` for all of them. A swap that uses a view transition skips the swap classes, so each swap uses one technique or the other.

A celebration, such as confetti after a yes, is markup in the swapped-in fragment with a CSS animation on it. Everything beyond a simple fade is disabled under `prefers-reduced-motion: reduce`.

## Configuration

All configuration is environment variables, read once in `config.zig`. A missing required variable stops start-up with a message naming it.

| Variable | Required | Meaning |
| --- | --- | --- |
| `DATABASE_URL` | Yes | Postgres URL, including `sslmode`, with the login of `wedding_app`, the role the server and the operator commands that change data log in as. In production it points at the RDS endpoint with `sslmode=verify-full`. |
| `DATABASE_OWNER_URL` | For `migrate` and `dev-db` | The schema owner's URL: the RDS master user in production, the cluster's superuser `wedding` in development. Only `wedding-release migrate`, `wedding dev-db`, `dev`'s check that it reaches this checkout's cluster, `wedding smoke`'s own rows and the tests' set-up read it. Production keeps it in `/etc/wedding/owner.env`, which the service never reads. |
| `DATABASE_APP_PASSWORD`, `DATABASE_QUERY_PASSWORD` | For `migrate` and `dev-db` | The passwords `migrate` and `dev-db` give `wedding_app` and `wedding_query`, 16 to 128 printable characters with no space, quote, backslash, backtick or dollar sign. `wedding query dev` logs in with the second. In production both are in `/etc/wedding/owner.env` alone. |
| `DATABASE_CA_FILE` | With `sslmode=verify-full` | Path to the certificate bundle that signs the database's certificate. |
| `BASE_URL` | Yes | Public origin, such as `https://wedding.jaredramirez.omg.lol`, written exactly as a browser sends it in `Origin`: `http` or `https`, a lower-case host, a port only when it is not the scheme's default, and nothing after. Used in links and the origin check, which compares it byte for byte, so the server refuses to start with any other form. |
| `SECRET_KEY` | Yes | At least 32 random bytes, hex. Keys the login code hashes. |
| `LISTEN_PORT` | No | Default 8080. The server binds to 127.0.0.1 only. |
| `MAILER` | No | `resend` or `log`. Default `log`. The server refuses `log`, whose lines hold login codes, when `COOKIE_SECURE` is true and in a release build. Both defaults together are refused, by `wedding dev-db` and `wedding smoke` too. `wedding-release migrate` reads only the owner's settings, so it runs before the server's are right. |
| `RESEND_API_KEY` | With `MAILER=resend` | At most 128 printable characters with no space, since it goes in a header. Read once at start-up and never logged. |
| `EMAIL_FROM` | With `MAILER=resend` | Such as `Names <hello@example.com>`: an address, or a name and the address in `<>`, on one line, with no `<`, `>` or `"` in the name, at most 320 bytes. |
| `EMAIL_DAILY_CAP` | No | Default 100, Resend's free daily quota. More than 20, the sends kept for login codes; the server refuses 20 or below, 0 included. |
| `COOKIE_SECURE` | No | Default true. Set false for local HTTP. |

`wedding-release` takes `--env-file <path>`, which reads the settings from that file and from nowhere else: the process's own environment is not consulted. `config.parseEnvFile` reads the one format `sync-env` writes and systemd's `EnvironmentFile=` reads the same way: blank lines, comments starting `#`, and `NAME=value` lines with a name of capital letters, digits and underscores, a name at most once, and a value of printable ASCII with no space at either end and no quote, apostrophe, backslash, backtick or dollar sign, at most 64 lines and 8 KiB. A line outside it is refused by its number alone, never its text. `sync-env` writes two such files: `/etc/wedding/env`, which systemd gives the service, with the app role's URL and no credential that can change the schema, and `/etc/wedding/owner.env`, which only `wedding-release --env-file /etc/wedding/owner.env migrate` reads, with the owner's URL and the two login roles' passwords.

Every binary refuses to start unless descriptors 0, 1 and 2 are open, exiting 1, or 4 for `wedding-release`, whose 1 means a rollback, with one line on the first of 2 and 1 still open, such as `wedding-server: refusing to start: standard output (1) is closed; start it with descriptors 0, 1 and 2 open, such as on /dev/null`. Started with one closed, the process's first socket would reuse it, and log lines would go to a client.

Event content is not configuration. It lives in `core/event.zig` and changes with a deploy.

The process logs one line per request to standard output: method, route pattern, status, duration and guest id. It logs the pattern, such as `/i/:token`, and never the raw path, because an invite link carries its token in the path. It also logs each outbox send and every start-up step. It never logs names, email addresses, phone numbers, invite tokens, codes, cookie values or form bodies, except that `MAILER=log`, in development, prints each email, address and code included, on lines starting `mailer: `.

## Local development

The whole site runs on a laptop with no network and no AWS account.

1. `nix develop path:./nix`, or direnv, enters the dev shell: Zig, Postgres, OpenSSL, and the environment variables below. The flake lives in `nix/` and is addressed by path because this repository uses git's SHA-256 object format, which Nix 2.34 cannot open, so a plain `nix develop` fails. A path flake is copied whole into the world-readable Nix store, and keeping it in its own directory keeps `data/` and `.dev/` out of that copy.
2. `zig build` produces the three binaries in `zig-out/bin/`.
3. `wedding dev-db` starts a Postgres cluster in `.dev/postgres/`, which git ignores, with TLS on and its own certificate authority. It lets in only TLS connections from this machine: `wedding_app` and `wedding_query` with their passwords, by SCRAM, and the owner, the superuser `wedding`, with none. It applies pending migrations and then makes the two login roles and their grants, as `wedding-release migrate` does in production. On first run it imports `sample/guests.csv`, a committed list of made-up guests, and opens its first round. `wedding dev-db stop` stops it and `wedding dev-db reset` starts again from nothing. It decides whether the cluster runs by connecting to it and asking for its data directory, never by `postmaster.pid`, and deletes and makes again a cluster whose creation was interrupted.
4. `zig build run` starts `wedding-server` on `http://localhost:8080`.
5. `wedding link dev "Rivera household" "Ana Rivera"` prints an invite link to open. Emails and login codes appear in the server's output, because `MAILER=log`.

The dev shell sets:

| Variable | Value |
| --- | --- |
| `DATABASE_URL` | `postgresql://wedding_app:dev-only-app-password-not-a-secret@localhost:54329/wedding?sslmode=verify-full`, the local cluster as the app's role |
| `DATABASE_OWNER_URL` | `postgresql://wedding@localhost:54329/wedding?sslmode=verify-full`, the same database as its owner |
| `DATABASE_APP_PASSWORD`, `DATABASE_QUERY_PASSWORD` | `dev-only-app-password-not-a-secret` and `dev-only-query-password-not-a-secret` |
| `DATABASE_CA_FILE` | `.dev/postgres/ca.crt` |
| `BASE_URL` | `http://localhost:8080` |
| `COOKIE_SECURE` | `false` |
| `MAILER` | `log` |
| `SECRET_KEY` | A fixed development value |
| `PATH` | Adds `zig-out/bin`, so `wedding` runs by name after `zig build`, and the AWS CLI and its Session Manager plugin, which the `prod` commands run |

None of these is a secret: the cluster lets in only this machine, and its owner with no password at all. The AWS tools add 26.9 MiB to download, 225 MiB unpacked, to a cold `nix develop`, about 3.5 seconds on this machine.

CI uses the same shell and the same `wedding dev-db`, so a test that passes locally runs the same way there.

## Operating the site

The couple reads and changes data with the `wedding` tool on their own machines, usually by asking an agent. `AGENTS.md` lists every command, what it is for, and the rules below, so an agent can answer "how many people have said yes?" or "open round 2" without reading this document.

### Environments

Every operator command takes `dev` or `prod`. `src/aws.zig` holds what `prod` needs that is not secret: the site's base URL, the AWS region, the server's `Name` tag, the database's name and port, and the Parameter Store names. `src/tools/env.zig` holds where the operator keeps the certificate bundle.

- `dev` connects only to this checkout's development cluster, the one `wedding dev-db` runs from `.dev/postgres/`. Before any read or write it checks, as `wedding smoke` does, that `DATABASE_OWNER_URL` reaches that cluster and that it is running, since only a superuser may ask which cluster answers, and that `DATABASE_URL` names the same host, port and database. It refuses otherwise, so a command given `dev` cannot reach a database with real guests. The operator commands read only `DATABASE_URL`, `DATABASE_OWNER_URL`, `DATABASE_CA_FILE` and, for `query`, `DATABASE_QUERY_PASSWORD`, never `SECRET_KEY` or `BASE_URL`.
- `prod` has no public address, and the tool is never installed on the server. A command given `prod` reads no database variable. It first loads the certificate bundle from `data/rds-global-bundle.pem`, which the operator downloads once from AWS's global bundle at `https://truststore.pki.rds.amazonaws.com/global/global-bundle.pem`; a missing one is refused in one line that gives that address. Then it finds the one running instance tagged `Name=wedding-server` with `aws ec2 describe-instances`, reads the database's host and the password of the role it logs in as with `aws ssm get-parameters --with-decryption`, and starts `aws ssm start-session` with the `AWS-StartPortForwardingSessionToRemoteHost` document from a free local port through that server to RDS. It connects, runs, and ends the session. Who may do this is decided by AWS: it needs the AWS CLI, its Session Manager plugin, both in the dev shell, and the operator's own AWS login. There is no SSH and no shared password.
- The password goes from `aws`'s standard output into the connection and nowhere else: not into an argument, a log line, an error or a file. Each `aws` call is bounded as a whole by `limits.aws_call_seconds_max`, from its start to its exit, its reads and the wait for it to exit under one deadline, at which it gets SIGKILL, which it cannot ignore, and is reaped, with `waitpid`, which a Mac has too; its output is bounded by a fixed buffer. `wedding` and `wedding-release` set SIGCHLD back to its default first, since a parent that ignored it hands that down and the kernel would then reap each child itself, losing its exit status. A call that fails, hangs, ends on a signal (named by number when it has no name, as a real-time one) or prints nothing is one line naming the call. More than one server tagged `wedding-server`, as while a rebuilt one and the old one both run, is refused. So is a database host that is not lowercase letters, digits, dots and hyphens, before it goes into the session's `--parameters`, where a comma would add another.
- The connection uses pg.zig's `tls = .require` with an OpenSSL context of the program's own that verifies the certificate's chain against the bundle and that the certificate names the database host Parameter Store holds, whatever address the connection goes to: libpq's `verify-full` with `hostaddr=127.0.0.1`. pg.zig's `verify_full` checks the name it connects to, which through the tunnel is `127.0.0.1`, and its `require` checks nothing. So a certificate AWS's bundle signed for another RDS instance is refused too. The login refuses a server that asks for no password: RDS always asks for SCRAM.
- The session is the AWS CLI, which runs the Session Manager plugin as its child; the plugin holds the port. Both run in a process group of their own, so a Ctrl-C at the terminal reaches `wedding` and not them. On every path, the command's end, a refusal, an error, and SIGINT, SIGTERM, SIGHUP or SIGQUIT from the moment the session starts, the wait for the owner to type `prod` included, `wedding` ends the whole group: SIGINT first, as Ctrl-C at a terminal would send it, which the CLI ignores and on which the plugin tells AWS the session is over; then SIGTERM after up to `limits.tunnel_interrupt_seconds_max`, and SIGKILL after up to `limits.tunnel_close_seconds_max` more, until no process of the group is left. After a signal it says `SIGINT: closed the tunnel to prod and stopped`, naming the signal, and exits 130. A signal between starting the session and recording its pid is held until the pid is recorded, then acted on the same way, so none starts a session it does not end: the held signal's stop first blocks the four signals and SIGALRM in its thread, as the handler has them blocked, so a second signal during that stop waits, or goes to another thread, and the command still ends with 130. Each of the four from the start of a `prod` command, before the session starts, while `wedding` reads Parameter Store, ends it with exit 130 and no line, with nothing to close. The TLS handshake and login through the open tunnel are bounded together by `limits.tunnel_login_seconds_max` (20 seconds), with `alarm`, since pg.zig's connect has no bound of its own and a far end that accepts and says nothing would hold it forever: past it, the alarm's handler ends that session as above and returns, the login fails on the closed tunnel, and the command says in one line that no login came through the tunnel and exits 1. The handler ends no other session and exits nothing, so in `send-invites` a reconnect to record a text already sent is one failed try: its line goes nowhere, and the run says it texted the guest and could not record it. It and the four signals' handler take one flag in turn, so only one of them ends a session at a time, and a signal during the timeout's close waits for it and then ends the command with 130 and its line. A parent can hand SIGALRM down blocked, so the thread that logs in unblocks it. Once logged in, nothing bounds a query but the database, so a `prod` command silent for a minute is stuck in its connection, and Ctrl-C closes it safely. No transaction is open during the wait for `prod`. A session that dies before its port opens, or does not open it within `limits.tunnel_open_seconds_max`, is refused in one line. That the plugin ends the session in AWS on SIGINT, and not on SIGTERM, is from its source and not yet seen; 7c checks it.
- A session outlives a `wedding` that ends without running its own code: SIGKILL, a panic or an abort. Its port on 127.0.0.1 stays open to the database until the owner ends it, or until Session Manager's idle timeout, which 7b sets, ends it. `pgrep -af session-manager-plugin` lists it with its pid, and `kill -INT <pid>` ends it as Ctrl-C would; `aws ssm describe-sessions --state Active` lists it in AWS, and `aws ssm terminate-session --session-id <id>` ends it there.
- Changes log in as `wedding_app` with `/wedding/prod/app-password`, and `query` as `wedding_query` with `/wedding/prod/query-password`, as on `dev`. No operator command can log in as the schema's owner on `prod`.

### Commands

| Command | What it does |
| --- | --- |
| `wedding report <env>` | Per round: parties, listed guests, how many have set up their invitation, yes, no and pending counts, plus-ones added against plus-ones allowed, and a count for each dietary need. |
| `wedding parties <env> [--round <name>]` | Every party with its members, plus-ones, answers, dietary needs and message. |
| `wedding unclaimed <env> [--invited-by <bride\|groom>]` | Guests in open rounds who were texted and have not set up their invitation, with phone numbers, for a nudge. |
| `wedding link <env> <party> <name>` | A guest's link, for someone who lost the text. |
| `wedding outbox <env>` | How many emails were sent today, and each unsent one with its status: `waiting`, `failing`, `account_refused`, `failed`, `expired` or `set_aside`, with its last error. When any is `failed` or `account_refused`, a line after the list says what to do about it. |
| `wedding retry-email <env> <id>\|failed [--apply]` | Queues a failed or set-aside email again by its id, or with `failed` every failed one, 64 a run, once what failed is fixed, and names each it does not queue and why. See [Email](#email). |
| `wedding query <env> "<select ...>"` | Any read-only question of the owner's own that the reports do not answer. Prints one JSON object per row, keyed by column name, so name each column. |
| `wedding export <env>` | One CSV row per guest, plus-ones included, written under `data/exports/`. |
| `wedding import <env> <file.csv> [--apply]` | Reconciles a guest list with the database. |
| `wedding send-invites <env> <round> [--invited-by <bride\|groom>] [--send]` | Texts guests in a round their links, from a Mac. |
| `wedding round <env> <name> [--open <date>] [--rsvp-by <date>] [--apply]` | Opens a round or sets its RSVP-by date. When the new dates make a round that is open or closed now not open, by an `--open` date in the future, its links stop working until then; when they close a round that is not closed now, by an `--rsvp-by` date already past, its guests can no longer answer. The dry run and the apply each warn of either, saying what it does to its guests and how many parties the round holds. `operator.roundDatesEffect` decides it, and it does not refuse. |
| `wedding move-party <env> <party> <round> [--apply]` | Moves a party to another round. |
| `wedding unlink-email <env> <email> [--apply]` | Removes a guest's email and its verification, revokes their sessions and ends their codes, so the right person can use the link. It lists the party's other emails that guest may have set, and tells the operator to check the party's answers, plus-ones and message with `wedding parties`, since a session it ends could have changed them. An email already queued to the address stays queued, since no action ends an outbox row: a login code in it no longer works, and a confirmation still goes out. |
| `wedding reset-invite <env> <party> <name> [--apply]` | Clears a guest's sent time, so the next send texts them again. |
| `wedding set-rsvp <env> <party> <name> <yes\|no\|pending> [--apply]` | Changes a listed guest's answer, for someone who phones after their round closed. |
| `wedding plus-one <env> <party> <add\|remove> <name> [--dietary <need>] [--apply]` | Adds or removes a plus-one on a party's behalf. |
| `wedding tunnel prod` | Holds the tunnel open and prints the local port, for a database client. |

Rules, enforced by the commands and repeated in `AGENTS.md`:

- Read commands run inside a read-only transaction. That includes `query`, which also logs in as `wedding_query`, so no SQL passed to it can change a table's rows or the schema. A function any role may call still runs, whatever it does outside the tables, so `query` is for the owner's own questions and never for SQL from anywhere else. See [Querying](#querying).
- A command that changes data works out its actions, prints them and stops. With `--apply` it performs them in one transaction and prints the rows it changed. The actions are the same data either way; see [Code structure](#code-structure).
- `--apply` against `prod` also waits for the operator to type `prod`. An agent runs a production change only when the owner asked for that change in the same conversation.
- `send-invites --send` texts real people. An agent runs it only when the owner asked for that round to be sent in the same conversation, and after showing them the dry run.
- `retry-email --apply` sends email to guests, some of it perhaps a second time (see [Email](#email)). An agent runs it only when the owner asked for it in the same conversation, after showing them the dry run.
- Guest data stays out of git. `data/` is ignored, and guest names, phone numbers, emails and invite links never go into commits, pull requests or issue text.
- Dates typed into a command are days in the event's zone. `--open 2027-01-10` means the start of that day, and `--rsvp-by 2027-04-14` the end of it. The zone's one offset is Eastern daylight time's, so a date for a day in standard time, roughly November to mid-March, is an hour off: `--open 2027-01-10` opens the round at 23:00 Eastern on January 9, and an `--rsvp-by` date in those months closes at 22:59:59 Eastern that day. The command converts them to UTC before anything is stored. `core/operator.zig` holds both conversions.
- A guest's name in an argument matches by `state.namesMatch`, ignoring ASCII case, as it does everywhere in a party. A party's label and a round's name match exactly, as the import matches them, because two parties may be labelled alike but for case. A label or name that matches nothing is refused in one line, which lists those that differ from it only in ASCII case, so the operator sees the exact spelling.
- A command stopped by an error no refusal names prints one line, `wedding <command>: stopped: ...`, with no trace, and exits non-zero. When the database refused a statement, the line carries Postgres's message. With `--apply` it also says what happened to the change: every apply is one transaction, so a statement the database refused changed nothing, and a connection that failed may have failed during the commit, so whether the change was applied is not known until a dry run shows it. A write to standard output that fails, such as to a full disk, exits non-zero too.
- A change command plans from rows that agree with each other, even while a database client edits them, in one of three ways. A dry run locks nothing, so it reads at repeatable read, in one snapshot, as the reports and the send-invites dry run do: it plans from the rows as they were when it began. `--apply` locks each row the plan rests on at its first read, so a hand edit of one waits for its commit, or the command waits for the hand edit and then reads the row as it now is, refusing in one line when it is gone. The import, which locks only the parties, reads the rounds, the parties and the guests in three statements, so `load.importCurrent` stops it when a party's round or a guest's party is not among what it read, with the `a change found its row changed since it was loaded` line given under [Code structure](#code-structure), naming the row and what did not agree. A statement that still finds no row to change stops the command with that line too. In each case nothing changes, and the operator runs it again, dry run first. The tests in `src/tools/tests.zig` make each hand edit at the moment it matters.
- A command prints what the operator asked for on standard output, and refusals and errors on standard error, and exits non-zero on a refusal.

### What the reports count

`wedding report` prints each round, whether it is open, and a row for all rounds together:

- **Set up** counts listed guests with an email: they claimed their link, or a party-mate added it.
- **Yes, no and pending** count listed guests only, so they add up to the listed guests.
- **Plus-ones** are shown as added of allowed, where allowed is the sum of the round's parties' limits.
- **Attending** is the listed guests who said yes and every plus-one, since a plus-one exists only while attending. The dietary counts cover the people attending.

`wedding unclaimed` lists, by `operator.awaitsNudge`, listed guests in a round open now who were texted, have a phone and have no email. `wedding outbox` counts the emails sent since 00:00 UTC, when the daily cap resets, and lists the oldest 200 unsent, each `waiting`, `failing`, `failed` (out of attempts), `expired` (a login code past its lifetime) or `set aside` (no guest has its address, or it holds a value core refuses, with the reason), by `outbox.status`, with its last error. `last_error` is printable ASCII on one line, as core checks when it is written and read, so it cannot move the terminal. It never prints a body, which may hold a code.

### Exporting

`wedding export <env>` writes `data/exports/<env>-guests-<UTC instant>.csv`, such as `dev-guests-20270110T150405Z.csv`, and refuses to write over a file of that name. Its columns are `round,party,name,plus_one,invited_by,phone,email,email_confirmed,invited,rsvp,dietary,party_message`: one row per guest, plus-ones included, with `invited` the day the guest was texted, in the event's zone. It holds no token and no link. Rows end in CRLF and fields are quoted as RFC 4180 says.

A spreadsheet runs a cell that starts with `=`, `+`, `-`, `@`, a tab or a carriage return as a formula, which can reach the network. Text a guest or the guest list gave, names, labels, emails, messages and round names, is written with a `'` before it when it starts with one of those, which a spreadsheet shows as plain text. Only a cell's first character counts: a message whose second line starts with `=` is written as it is. What the tool writes itself, such as a phone number's leading `+`, is left alone. `csv.writeSpreadsheetText` holds the rule.

### Querying

`wedding query <env> "<sql>"` runs one query expression, wrapped as `select row_to_json(q)::text from (<sql>) q limit 10001`, inside a transaction begun read only, under `set local statement_timeout = 30000`. pg.zig sends it by the extended protocol, which takes one statement. So a statement that is not a query, such as `insert`, `delete`, DDL, `copy` or `set transaction read write`, is a syntax error inside the parentheses; a second statement, or one that closes the parenthesis early, is a syntax error or "cannot insert multiple commands into a prepared statement"; a `with` that modifies must be at the top level; and a function that writes, or `nextval`, fails in the read-only transaction. A trailing `;` is dropped. It prints each row as one JSON object, at most 10,000 of them; a query that returns more prints the first 10,000 and then refuses with "stopped after 10000 rows; narrow the query, such as with a where or a limit". Each column becomes a key named as the column is, so two columns of one name, as in `select 1, 2`, repeat a key: name each column, as in `select 1 as a, 2 as b`. A query Postgres refuses prints Postgres's message, and any other failure, such as a `$1` parameter, one line naming it.

It logs in as `wedding_query`, on `dev` and on `prod`. That role may `select` from each of the app's tables and `schema_migrations`, by `db.migrate.query_grants`, and nothing more: it is a member of no role, owns nothing, writes no table even in a transaction that asks to write, and begins every transaction read only, though it may turn that off for itself, as Postgres lets a role change its own settings and password; the grants still refuse it every write to an app table, and the next `migrate` sets it back. It does not hold `pg_read_all_data`, which would also let it read `pg_authid`, where Postgres keeps the login roles' password verifiers; reading that is refused. A function only a superuser or the owner of something may call, such as `pg_read_file`, `pg_reload_conf`, `pg_stat_reset`, `pg_replication_origin_create` or `pg_terminate_backend` of another role's session, is refused.

What holds: no statement can change a table's rows or the schema, and no query can read a password verifier or a file on the database's host. What does not: a function any role may call still runs, whatever it does outside the tables, such as `pg_advisory_lock`, which can hold up the outbox worker while the query runs, `pg_notify` or `pg_sleep`. So `query` is for the owner's own questions, and never for SQL from anywhere else, such as a pasted message.

### Importing the guest list

The list is a CSV kept under `data/`, with one row per listed guest:

```
round,party,name,phone,invited_by,plus_ones
Round 1,Rivera household,Ana Rivera,(555) 210-1234,bride,1
Round 1,Rivera household,Luis Rivera,555-210-5678,bride,
Round 1,Rivera household,Mia Rivera,,bride,
Round 2,Sam Okafor,Sam Okafor,555-210-9876,groom,1
```

- `party` groups rows into a party and becomes its label.
- `phone` is optional: a US number, of ten digits or eleven starting with 1, whose area code and exchange each start with 2 to 9. A guest with one gets a link. A party with no phone number at all can never get in, and the import warns about each one.
- `invited_by` is `bride` or `groom`: whose guest this is, and so whose phone texts them.
- `plus_ones` is how many plus-ones that person may bring; empty means none. The party's limit is the total over its rows. Here the Riveras may bring one plus-one between them, Mia is a child with no phone, and Sam may bring one.

`wedding import` reconciles the file with the database:

- Without `--apply` it prints what it would do: rounds, parties and guests to create, and names, phone numbers, inviters, rounds and plus-one limits to change.
- It is safe to run again after editing the list. Parties are matched by label and guests by name within their party, by the one rule for matching names in [Plus-ones](#plus-ones). When a row names a guest by a spelling that matches theirs and differs from it, such as "Ana Rivera" for "Ana rivera", the import updates the stored spelling. It never renames a plus-one.
- It creates an invite token for each listed guest who has a phone number and no token yet, and never changes a token, so links already sent keep working.
- It never deletes, and never touches plus-ones that guests have added. It lists parties and guests that are in the database but no longer in the file; removing them is a separate, deliberate step.
- It refuses the whole file, and changes nothing, if a phone number or inviter is invalid, if a party lists two names that match, or if the file and what the database already holds would together pass a limit: 8 rounds, 512 parties, 1,024 listed guests, or 16 listed members in one party. Renaming a guest counts, because the old row is kept. Each error names the file's line its row starts on, as a text editor numbers it. Only a quoted line break makes that differ from the row a spreadsheet shows, since a spreadsheet counts a blank line as a row too.
- When a guest who has already been texted gets a new phone number, it makes the change and warns that the new number will not be texted until `wedding reset-invite`. Removing a number needs no warning.
- It warns, naming both guests, when two listed guests would share a phone number, two rows of the file or a row and a guest the database keeps, because `send-invites` would text that phone twice, with two links. Moving a guest to another party in the file does this: it makes a new guest with the same phone and a new link, and the old row stays, so the line for a guest in the database and no longer in the file says so too. `import_plan` decides both.
- `plus_ones` must be empty or a whole number from 0 to 8, and a party's rows may add up to 8 at most.
- A round it creates starts unopened, with no dates.

### Sending the invitations

`wedding send-invites` texts each guest their link through the Messages app on a Mac, so the texts come from a number the guests know. With `--invited-by`, each of the couple runs it on their own Mac for their own guests. Without it, one Mac texts everyone in the round.

- It picks the listed guests in the round who have a phone number and no `invite_sent_at`. It refuses a round that has not opened, and a closed round, whose guests can no longer answer. `core/operator.zig` decides it, one guest at a time, from the guest and their party's round as read together, including whether the guest is in the round the command names.
- It builds each text from `src/tools/invite_message.txt`, filling in the guest's first name and their link.
- Without `--send` it prints every recipient and message, sends nothing and writes nothing. With each message it prints its length and how many SMS it takes: 160 GSM-7 characters for one, 153 each when split, or 70 and 67 when any character is outside GSM-7. It warns for each guest whose text takes more than one, since a phone without iMessage gets it in parts. `invite_text.segments` counts them. The lengths are for the links of the environment's `BASE_URL`, which the dry run names, so only a dry run against `prod` shows the lengths of the texts guests get.
- With `--send` it first reads who it would text, then takes each guest in a transaction of its own: it takes the guest's send lock, decides again, hands the text to Messages by running `osascript`, then locks the guest's row, records `invite_sent_at` as `operator.decideRecordSent` says, and commits. The send lock keeps a second run from the guest during the hand-off, and the guest's row is free during it, so the guest's own requests and their party's never wait on Messages; see [One shape for every change](#one-shape-for-every-change). It waits 5 seconds between texts, so a run of similar texts does not look like spam.
- The send lock never waits. A run that finds a guest's lock taken prints that another run is texting them, skips them, and at the end says on standard error how many it skipped and that a run again texts any of them the other run did not, and exits non-zero, so the round is not read as sent. A run exits 0 only when every guest it picked was texted and recorded. A waiting lock would be wrong: when the first run's connection dies during the hand-off, Postgres frees its lock, and a run waiting on it would find the guest still unrecorded and text them again. One gap remains. A second run that reaches the guest after the first run's connection died, and before that run's retry recorded the text, finds the lock free and the guest unrecorded, and texts them. The run whose record then finds the guest already texted prints that the guest may have been texted twice, and exits non-zero. Closing the gap would mean recording before the hand-off, which turns a repeat text into a text that was recorded and never sent, and the design keeps the repeat.
- When the guest's number changes during the hand-off, as an import may do, the text went to the old number. It records the guest as texted, since that number has the link, and warns that `wedding reset-invite` texts the new one. An interrupted run can be started again and skips everyone already texted. When Messages refuses a text, that guest is left unrecorded and the run stops, saying how many it texted.
- When recording fails after Messages took the text, such as when the database closes the connection, it tries again on a fresh connection, 3 tries in all (`limits.invite_record_attempts_max`). On `prod` a fresh connection is a new tunnel, and a login through it that gets no answer in 20 seconds is one failed try, with nothing printed for it. The first retry goes at once, since until the text is recorded another run could text the guest again; each later one waits 2 seconds (`limits.invite_record_retry_seconds`). When they all fail, it prints one line naming the guest as texted and not recorded, stops, and exits non-zero. A run again would text that guest again, and so would a run killed after Messages took a text and before the commit. No command marks a guest as texted by hand. The remedy is to fix what failed, then either accept one repeat text to that guest, or before the next run set their `invite_sent_at` with a database client through `wedding tunnel prod`, by this statement and no other: `update guests set invite_sent_at = now() at time zone 'utc' where id = <id> and invite_sent_at is null`, with the guest's id from `wedding query`. The column is a `timestamp` holding UTC, as the code writes it. No other column is edited by hand, except to set back a value core refuses, as below. The loaders check every value they read against core's rules (see [Code structure](#code-structure)), so a value core would refuse, such as a name with a leading space or a message over its limit, no longer stops the server. Instead, every page that loads it answers 500, and every command that reads it stops naming its table, id and column, for as long as it is stored (see [Code structure](#code-structure) for which pages). When the stop line names one bad value, the remedy is to set that one column back to a value core accepts with a database client, with the row's id from the line or `wedding query`; that and the statement above are the only statements anyone runs by hand, and an agent runs either only when the owner asked for that statement in the same conversation. When the line names a rule that rows break together, the owner decides the repair.
- When the guest's row is deleted with a database client during the hand-off, the record finds no row. The run prints one line on standard error, `wedding send-invites: texted <name> at <phone> and could not record it: their row was deleted while Messages had the text; stopped. A run again texts the rest`, and stops there, exiting non-zero, as for a record that failed. The guests after them in the round are not texted by this run. Nobody can text the deleted guest again, so a run again texts only the rest of the round.
- Messages does not report delivery back, so "sent" means handed to Messages. After a run, look through the Messages app for texts marked as not delivered, reset those guests with `wedding reset-invite`, and run it again.
- The function that calls `osascript` is passed in, and tests pass a stub, so the rest of the command is tested on Linux and in CI.
- **The script is unverified.** Nobody has run it on a Mac. It sends through the service whose type is iMessage, so it may reach only phones with iMessage: Apple developer forum threads 666623 and 667705 report that such a send to a number without iMessage is not delivered and raises no error, so the guest would be recorded as texted and get nothing. Before any real send, run a test round that includes a phone without iMessage. If that phone gets nothing, change the service the script picks, in `sendWithMessages` in `src/tools/send_invites.zig`, to the one whose type is SMS, and test again.

Set-up on each Mac that sends, to be confirmed with a test round that holds the couple and one phone without iMessage before any real send:

- A checkout of this repository, the dev shell, and an AWS login that can open the tunnel.
- Messages is signed in to the Apple ID that should send the texts.
- The iPhone has Text Message Forwarding turned on for that Mac. Without it the Mac sends iMessages only, and guests on other phones get nothing.
- macOS asks once for permission for the terminal to control Messages.

## Testing

The pure layers get exhaustive treatment, because they hold every rule and need nothing to run. The thin layers get fewer tests, against a real Postgres.

| Level | Command | Covers | Needs |
| --- | --- | --- | --- |
| Lint | `zig build lint` | The rules in implementing.md that a program can check: purity of `core/` and `views/`, where allocators appear, function and line length | Nothing |
| Example tests | `zig build test` | `core/` and `views/` on hand-picked cases, plus every input a fuzz run ever failed on | Nothing |
| Fuzz tests | `wedding fuzz` | `core/` and `views/` on generated input, each target checking a property | Nothing |
| Model test | `wedding fuzz` | Generated sequences of guest and operator actions, with invariants checked after every step | Nothing |
| Allocation-failure tests | `zig build test-db` | Every function that takes the request scratch, failing each allocation in turn | `wedding dev-db` |
| Database tests | `zig build test-db` | `db/`, handlers through `httpz.testing`, the operator commands, migrations | `wedding dev-db` |
| Smoke test | `wedding smoke` | The built server, end to end over HTTP | `wedding dev-db` |

### Fuzzing

A fuzz test is an ordinary test that hands a property to `std.testing.fuzz`. The fuzzer drives it through a `*std.testing.Smith`, which turns its input into typed values.

```zig
// Each corpus entry is Smith input: a little-endian u32 length, then the bytes.
const fuzz_corpus: []const []const u8 = &.{
    "\x08\x00\x00\x00<script>",
    "\x03\x00\x00\x00a&b",
    @embedFile("fuzz_corpus/html-0001"),
};

test "fuzz: escaped text contains no markup characters" {
    try std.testing.fuzz({}, checkEscape, .{ .corpus = fuzz_corpus });
}

fn checkEscape(_: void, smith: *std.testing.Smith) !void {
    const input_bytes_max = 1024;
    var input_buffer: [input_bytes_max]u8 = undefined;
    const input = input_buffer[0..smith.slice(&input_buffer)];
    var output_buffer: [input_bytes_max * escape_expansion_max]u8 = undefined;
    var w: std.Io.Writer = .fixed(&output_buffer);
    try escape(&w, input);
    for (w.buffered()) |c| {
        try std.testing.expect(c != '<' and c != '>' and c != '"' and c != '\'');
    }
}
```

How it runs:

- `zig build test` runs each fuzz test once per corpus entry and once on empty input. So every saved failure is replayed on every test run, with no fuzzer involved.
- `zig build test --fuzz=<runs> -Doptimize=ReleaseSafe` searches for new failures. The limit counts runs, not seconds. A failing input is saved to `.zig-cache/f/crash`, and the output names it in a line `error: test '<name>' <how it ended>; input saved to '<path>'`. The build runner writes the ending as `exited with code <n>`, `terminated with signal <signal>` (a failed assertion ends with `ABRT`), `stopped with signal <signal>` or `terminated for unknown reason with code <n>`.
- `wedding fuzz --runs <n>` wraps that command, for two reasons. The build exits 0 after the fuzzer finds a failure, so the wrapper fails when the output reports one, whatever the ending, and even when the name or path is too long to keep. In fuzz mode the build also prints and swallows a failed rerun (`failed to rerun in fuzz mode`), a test process that ends unexpectedly and a failed file operation. A clean run prints no line starting with `error:`, so the wrapper fails on any such line. Every failing input goes to the one path, so when several tests fail in one run only the last one's input survives: the wrapper keeps the last failure line and its module, names every failing test, and says so. And a Debug build of the fuzzer runs, but then fails writing its report with `corrupted coverage file ...: pcs_len was zero` and exits 1 whether or not anything failed, so the wrapper always passes `ReleaseSafe`. It copies the saved input to `src/<module>/fuzz_corpus/<file>-<NNNN>`, where the module is the test binary's name from `build.zig` and the file is the first part of the test's name. That file must be `src/<module>/<file>.zig`; for a test anywhere else, such as `server/routes/public.zig`, it saves nothing and says so, and the input stays in `.zig-cache/f/crash`, which CI uploads. An input whose bytes are already in the corpus is not saved again, and a new one takes the highest number plus one. Adding it to the test's corpus is a step done by hand, with the fix.
- Package 0 confirmed both observations with Zig 0.17.1 on x86-64 Linux. Nobody has yet run them on the CI runner or on a Mac, where Zig lists the fuzzer as supported.

Fuzz targets, each with the property it checks:

| Target | Property |
| --- | --- |
| `forms.zig` | Any set of fields parses or returns errors by field. A parsed value encodes back to fields that parse to the same value. |
| `email_address.zig`, `phone.zig` | Normalising twice equals normalising once. An accepted phone number is `+1` and ten digits. |
| `token.zig` | Decoding an encoded token returns the bytes. Any text decodes or is rejected. |
| `csv.zig` | Rows written out and parsed again are the same rows. |
| `ics.zig` | Every line is at most 75 octets and ends in CRLF. Unfolding and unescaping returns the event's text. The Google Calendar link holds only URL-safe characters and decodes to the same text. |
| `time.zig` | A timestamp converted to an event-zone date and back lands on the same day. |
| `client_ip.zig` | Any header gives one key that fits its buffer, and an address written last, after anything, is its own key: an IPv4 address itself, an IPv6 one its /64. |
| `origin.zig` | For origins built from a scheme, a host and a port, an `Origin` is allowed exactly when its parts equal the base URL's, and a host differing only in case is refused. Every such base URL is accepted, and one with a path or its default port written out is refused. |
| `views/html.zig` | Escaped text contains none of `<`, `>`, `"`, `'`. |
| Each view | Rendering any view struct succeeds, and the output is the same on every call. |
| `views/rsvp.zig` | Any party's page, open or closed, renders the same bytes on every call. A closed one holds no `<form>`. The message, escaped, is the whole content of an element with `dir="auto"`, after the `aria-invalid` and `aria-describedby` a refused message's field also carries. |
| Each decision, and `operator.zig` | Any state and input returns an outcome. A refusal carries no actions. Each outcome type says which of its values are refusals: every value that changes nothing, except an `unchanged`, which also carries none. A wrong login code is not a refusal, because it records the attempt. |
| `invite_text.zig` | Any template built from placeholders, braces and text, and any name, renders or is refused, and a text holds at least one link for each `{link}`. |
| `rate_limit.zig` | Granting every allowed request, from counts at or below each limit, never takes a window past its limit, and from no earlier rows exactly 3 codes are granted. |
| `outbox.zig` | Never picks a sent row, one out of attempts or a login code past its lifetime, and never exceeds a cap. It picks the oldest due login code when there is one, and otherwise the oldest due confirmation when the confirmations' cap allows, however many rows in the batches cannot be sent. |
| `server/mailer.zig` | Every field of the JSON body `writeJson` writes reads back, through `std.json`, as the bytes it was given, whatever quotes, backslashes and control characters they hold. |
| `import_plan.zig` | Applying a plan to the model and planning again yields no actions. No plan deletes. |
| `migrate_plan.zig` | Each missing version is applied once, in order, and the server may start only when none is missing. |

### The model test

`core/model.zig` holds the whole state in memory and applies actions to it. The model test generates a sequence of steps: guests open links, add emails, sign in, RSVP, add and remove plus-ones; the operator imports, opens and closes rounds; time moves forward. Each step goes through the same decide function the site uses, and the actions go to the model. After every step these must hold:

- No two guests share an email, and a verified email never changes.
- A party never has more plus-ones than its limit allowed when they were added. Every plus-one is a yes with no email, phone or token.
- A session belongs to a guest with an email. Once a code is accepted for a guest, that guest has no unverified session.
- Nothing a guest does changes a party whose round is not open, except that a claim in a closed round sets that guest's email and creates a session. It changes no attendance, dietary need, plus-one, message or other member's email. No link whose round has not opened creates a session.
- An import never removes a guest, changes a token, or touches a plus-one. It changes a listed guest's name only to one that matches it.
- Logging out revokes that session and no other.

Its committed corpus is a few sequences written by hand, and a test replays them under `zig build test` and fails unless they reach every outcome of every decision and each case above: a link and a session in a round not yet open, a claim in a closed round, a code that revokes an unverified session, a party at its limit, an import that keeps plus-ones and tokens, respells a name, or warns of a lowered limit or a changed phone, an unlink that revokes sessions, and a logout that leaves another session signed in. A guest step never reaches its decision's `round_not_open`, because a session in a round not yet open signs nobody in; the decisions' example tests cover it. The generator favours the likely case, such as the right code or the email used last, and can move time to just before, at or just after the next instant at which something changes.

### Database tests

These run against the local Postgres, over verified TLS as production does. They read codes straight from `email_outbox`.

- **Each `db/` function** on its own.
- **Agreement.** A few hundred action sequences from a fixed seed are applied by `db/apply.zig` to Postgres and by `core/model.zig` in memory. The state loaded back from Postgres must equal the model's. This is what lets the model stand in for the database everywhere else.
- **Constraints.** The database itself refuses what core should never produce: a plus-one with an email, a second guest with the same email, an invalid phone number.
- **Handlers**, through `httpz.testing`: sessions, the origin check, status codes, the htmx and plain-form paths. They are `src/server/tests.zig`, a second test binary of `zig build test-db` that calls `App.dispatch` with the routes `main.zig` registers, on a database of its own made by the `db` tests' `TestDb`. `dispatch` reads the real clock, so a test places the rows it writes by hand relative to the database's `now()`.
- **Operator commands**, through the commands' own entry points with their output caught, with a stub in place of Messages and a pause that does not wait. They are `src/tools/tests.zig`, a third test binary of `zig build test-db`, `tools-db`, on a database of its own made by `TestDb`. A test of something that must change nothing compares a hash of every row of every table before and after.
- **Migrations and the outbox worker.**
- **The roles**, logged in as each on the test's database: `wedding_query` reads every app table and is refused every write, DDL, `pg_authid` and the superuser-only functions, and `wedding_app` does what its list says and is refused the rest, table and role changes, `pg_authid`, `copy ... to program` and the superuser-only functions included. The grants set twice change nothing and put back what a hand edit took, and a table with no grants is refused; `ensureRole`, on a probe role of the test's own, resets a setting the role gave itself and refuses a role holding more. No test changes `wedding_app` or `wedding_query` themselves, which are the cluster's and which the other test binaries log in as at the same time.
- **The deploy's commands and the tunnel**, with `wedding-stub` in place of `aws` and `systemctl`: `zig build test-db` builds it and hands the tests its path, and it is never installed. `wedding-release sync-env` and `activate` run as the built binary, `activate` against the built `wedding-server` in a temporary directory. The stub's session is two processes, a CLI that ignores SIGINT and a plugin that ends only on it, so a tunnel test passes only when `wedding` signals the whole group. Kept tests send `wedding tunnel prod` SIGINT, SIGTERM, SIGHUP and SIGQUIT, and a `prod` command the same four before its session starts; cut an `aws` that ignores SIGTERM at its bound; start `wedding`, `sync-env` and `activate` with SIGCHLD ignored and check each reads its children's exits; cut a login through a session that accepts and says nothing at its bound, with SIGALRM blocked by the parent too; end with 130 and the signal's line alone a command signalled while that timeout closes its session; have a `send-invites` whose reconnects after a hand-off get no login say in its one line that it texted the guest and could not record it, with one text sent and nobody recorded; cut, in `wedding` as built, the `aws` calls that never end; and run the built server through a shutdown: a request stalled on the database finishes with 200 and exit 0, a second signal exits 1 at once, and a signal during a start-up stuck on the database exits 1. Every test that starts a program ends it with SIGKILL to its process group and waits for it within a bound, so a program that ignores SIGTERM fails its test instead of hanging `zig build test-db`. Two proofs are scripts and not kept tests, since each takes minutes: the 30-second limit, and the signal that lands between starting the session and recording its pid, which package 7a's proof sent at a swept delay of 20 to 35 ms, 1,000 runs each of SIGTERM and SIGINT with no session left.

Behaviour these tests must pin down, beyond what the pure tests cover:

| Area | Must hold |
| --- | --- |
| Invite links | `GET /i/:token` changes nothing, however many times it is fetched. A link in an unopened round gets the same response as a link that does not exist, byte for byte. `POST /i/:token` refuses an email that belongs to another guest, and does not replace an email the guest already has. |
| Codes and sessions | A code fails after expiry, after 5 wrong attempts, and after use. The first accepted code revokes that guest's unverified sessions and nobody else's. A POST without a matching `Origin` is rejected. |
| Rate limits | Each limit blocks at its threshold and not one request before, for requests made one after another. |
| RSVP | Two requests adding a plus-one at the same moment cannot exceed the limit. A `/party` route refuses a guest from another party. After a round closes, every party-editing route returns 403. |
| Operator commands | A read command, `query` included, cannot change a table. A command that changes data does nothing without `--apply`, and a confirmed change refuses when the data changed after the dry run that was confirmed. Every command given `prod` goes through one tunnel and ends its session on every path, a Ctrl-C at the `prod` prompt included, with no transaction open across that wait; it reads no database variable, and `query` logs in as `wedding_query` there as on `dev`. `dev` refuses a `DATABASE_URL` naming another database than `DATABASE_OWNER_URL`. `send-invites` sends nothing without `--send`, texts each guest once across two runs and across two runs at once, honours `--invited-by`, and refuses an unopened or a closed round. While it hands a text over, the guest's RSVP and claim go through `dispatch`. A record that fails on a broken connection is made on a fresh one, and when no fresh one opens, the run stops in one line naming the guest. |
| Deploy | `sync-env` writes both files at mode 0600 with the values where they belong, and a missing parameter, a failed, empty or killed `aws` call leaves both as they were; no value reaches its output or `aws`'s arguments. `activate` makes a first release live, runs again with no change, rolls back a release that never answers and one that answers and then dies, and exits 3 when the rollback's restart fails or there is nothing to go back to. |
| Migrations | `migrate` applies each pending file once, and running it twice changes nothing. The server refuses to start when the database is missing a migration, and starts when the database is ahead. |
| Outbox | It never sends a row twice, with two workers at once, with a send Resend took whose answer was lost, and with a record that fails after the send. It stops at the daily cap, keeps the reserve for codes, and sends a waiting row once the day turns. A login code past its lifetime is never sent. A row whose address no guest has, or that holds a value core refuses, is set aside naming why, and the rows behind it still go. A row failing for its own reasons, such as a 422, uses its 5 attempts and no more. A 401, 403, 429, 5xx or timeout uses no attempt and ends the tick, the wait doubles to its cap and comes back with the first send, and the row goes once the provider answers. A worker that dies in every send, before the give-back of its 503 is recorded, keeps each claimed attempt and stops after 5. Two rows the provider answers 500 and 403 to every time hold none of the rows behind them and keep their attempts, and after an outage lists every row, one that keeps failing goes after the rest. In core's simulation, rows that always fail among 40 after an outage use no attempt for 23 hours and each fails at 5 after its day; a provider failing every other send, or two in three, fails none of 240 rows in a day; and a code that always fails holds none of the codes behind it. The loader takes the rows not listed first. A row a day old uses an attempt on each provider failure, fails after 5, and `wedding retry-email` gives it 5 more. The running worker waits between tries as the pace says, and `stop` ends a long wait at once. A row `wedding retry-email` queues again after 5 failures is sent once, and the command run while the worker sends the row waits for its record. A guest's `POST /login` goes through while that guest's email is being sent. The worker's loop survives its connections being killed. These are the last tests of `src/server/tests.zig`, with a stub in place of Resend. The real client is tested in `server/mailer.zig`, under `zig build test`, against a server the test starts on this machine: the request it sends, and a 2xx, 4xx, 429, 5xx, redirect, timeout, refused connection, unfinished TLS handshake, answer that is not HTTP or cut off, head over its limit, 408, 409 for a key in use or reused, and body that is not the JSON expected. |
| Stored rows core refuses | A value or a rule core refuses, stored by hand, fails only the request or the command that loads it, with a 500 or one stop line and a non-zero exit, and the server stays up and answers everyone else. The log line and the stop line name the table, the id and the column or rule, and never the value. A command prints nothing on standard output and changes nothing, and an export leaves no file. Every check a loader makes has a case that the test counts against the checks in the source, at both ends of the time range. |

### In CI

| When | Runs |
| --- | --- |
| Every pull request and push to main | `zig build lint`, `zig build test`, `wedding fuzz --runs 50K`, `zig build test-db`, `wedding smoke` |
| Every night | `wedding fuzz --runs 5M`, uploading any saved input |

The run counts are starting points. Tune the first so the pull-request job stays under about five minutes. `zig build test-db` takes about 100 seconds of that: about a minute for the agreement test and about 25 for the socket-timeout tests, which each wait out a real timeout. The agreement test's comparisons after every step are what catch a broken window boundary, so its time is not cut by comparing less.

For any change to how a page looks, capture and inspect screenshots at phone and desktop widths, including the error and closed states.

## Hosting

One EC2 server runs Caddy and the app, and RDS runs Postgres. At on-demand prices that is roughly $27 a month, about half of it the database. All AWS resources are declared with OpenTofu in `infra/`.

### Domain

The site lives at `wedding.jaredramirez.omg.lol`, under the omg.lol address Jared already uses for other projects.

- omg.lol hosts the DNS. It allows A, CNAME, MX and TXT records at any depth under `jaredramirez.omg.lol`, through its dashboard or its API.
- The site needs one A record pointing at the server's Elastic IP. Resend needs the MX and TXT records it lists for the sending domain.
- These records are added by hand, once, and `infra/README.md` lists them. The Elastic IP does not change when the server is rebuilt.
- omg.lol is on the Public Suffix List, so browsers and Let's Encrypt treat `jaredramirez.omg.lol` as a domain of its own.

### The server

- A `t3.micro` instance (x86-64, 1 GB of memory) running Ubuntu 24.04, with an 8 GB disk and an Elastic IP, in a public subnet.
- The security group allows ports 80 and 443 from anywhere and nothing else. There is no SSH; shell access goes through AWS Systems Manager.
- Two systemd services: `caddy` and `wedding-server`. The app runs as its own unprivileged user, reads its environment from `/etc/wedding/env`, and is restarted whenever it exits, `Restart=always` (see [What 7b and 7c provide](#what-7b-and-7c-provide)). systemd reads that file as root before it starts the service, so the file is root's, mode 0600, and the app's user cannot read `/etc/wedding/owner.env` at all.
- On SIGTERM, SIGINT or SIGHUP, the first of which every `systemctl restart` and deploy sends, the server logs one line and stops accepting: the listening socket closes, so a new connection is refused. It lets every request a handler has taken finish and send its whole response. Once the last of those has finished, it closes the idle keep-alive connections and, with them, by a reset, the connections whose request has not fully arrived, which get no answer; then it stops the outbox worker, whose send in flight finishes and is recorded, closes its pool and exits 0. A second signal, or `limits.shutdown_seconds_max` (30 seconds) passing, ends it at once with one line and exit 1; being ended at any instant stays safe, as under [Email](#email). A signal while it starts, before it listens, ends it at once with one line and exit 1: nothing has been served, and its start-up may be waiting on a database that does not answer, which nothing else bounds. The signals are blocked in every thread from the start and taken by one thread, started first, with `sigwait` and then `sigtimedwait` for the limit, so no signal handler runs. SIGALRM is blocked too and never taken, so a stray one neither ends the server nor cuts a shutdown short. A known limit, from http.zig's source: a request whose bytes arrive in the same instant as the signal may be closed unanswered, as a dropped connection is. The unit's `TimeoutStopSec` must be longer than the limit: 35 seconds.
- A cloud-init file in `infra/` installs and configures all of this when the instance first boots. The server keeps no data, so replacing it is one command.

### Database

- RDS for PostgreSQL 18 on a `db.t4g.micro` with 20 GB of storage, in one availability zone.
- It sits in two private subnets in different availability zones, which RDS requires, with no route to the internet and no public address. Its security group accepts port 5432 from the server's security group only.
- The app connects with `sslmode=verify-full` against the RDS certificate bundle, which cloud-init downloads to the server. RDS keeps its default of refusing unencrypted connections.
- OpenTofu generates the passwords and stores them in Systems Manager Parameter Store, under [What 7b and 7c provide](#what-7b-and-7c-provide). None is ever committed, and none is in OpenTofu's state or a plan: each is an ephemeral value written through a write-only attribute, the master password to RDS and each to its parameter, and sent again only when its version in `infra/parameters.tf` is raised. Resend's key is not generated, and the owner stores it in its parameter by hand.
- Three roles, the same names on `dev` and `prod`. The schema's owner, the RDS master user `wedding`, owns every table, runs the migrations, and makes the other two; its password reaches only `/etc/wedding/owner.env` on the server, never the service's environment. `wedding_app`, which the server and the operator's changes log in as, may do to each table what `db.migrate.app_grants` lists and no more: no DDL, no role, no membership. `wedding_query`, which `wedding query` logs in as, may `select` from the same tables and write none (see [Querying](#querying)). Neither may `delete` from `email_outbox`; only `wedding smoke`, as the owner, does. One thing no grant takes away: Postgres lets a role change its own password and its own settings. So `wedding_app` can lock itself out by changing its password, and `wedding_query` can turn its `default_transaction_read_only` off and then write temporary tables or take advisory locks; the grants still refuse either role every write to an app table, and the next `migrate` or `wedding dev-db` sets both back. Both roles may also still make temporary tables, since Postgres grants `TEMPORARY` on a database to every role, and large objects, which any role may create; neither reaches an app table. A temporary table ends with its session, but a large object stays until someone removes it, so either role could grow the database with them; only the owner, or whoever made one, removes it.
- A migration cannot hold a password, and a role belongs to the cluster while a grant belongs to one database, so the roles are not a migration. After it migrates, `wedding-release migrate` runs `db.migrate.ensureRoles` as the owner: it makes each role if it is missing, sets its password from `DATABASE_APP_PASSWORD` or `DATABASE_QUERY_PASSWORD` as a SCRAM verifier it computes, so no statement's text holds the password, sets what each must be (login, no expiry, every setting of its own reset, and `default_transaction_read_only` on for the query role), and then sets each role's privileges on every table to its list, taking away any other. It sets only what a role with `CREATEROLE` may set on a role it made, which the RDS master user is. A role found holding more, such as superuser, `createrole`, `createdb`, `replication`, `bypassrls` or membership of any role, stops it with one line naming what, since taking that away needs a superuser and the owner decides. A table in the database with no entry in the list stops it too, naming the table, so a migration that adds a table must add its grants. `wedding dev-db` runs the same on the development cluster, so `zig build test-db` covers it.
- Automated backups are on with 7 days of retention, which allows a restore to any moment in that window. Deletion protection is on. Take a manual snapshot before the invitations go out and again before the wedding.
- Package 7 is not done until someone has restored a snapshot into a scratch instance, compared guest counts, and deleted it. `infra/README.md` documents the steps.

pg.zig marks its TLS support experimental, so there are two checkpoints. Package 2 runs the development database with TLS on, and the first task of package 7 is a verified connection from the deployed build to RDS. If either fails and a day of work does not fix it, back out with these changes and nothing else:

1. Set `rds.force_ssl=0` in the database's parameter group and `sslmode=disable` in `DATABASE_URL`. Traffic then travels unencrypted between the server and the private subnets, inside our own VPC.
2. Remove the OpenSSL options from `build.zig` and the TLS set-up from `dev_db.zig`.
3. Record the change in this section.

Each server session ends a statement after 3 seconds, a lock wait after 1 and a transaction left idle after 10, and `db/connect.zig` gives the socket of every TLS connection the server takes from its pool a 5-second read and write timeout. So a database that stops answering on an open connection fails the request after one 5-second wait, a 503 for `/healthz` and a 500 for a request in a transaction. That holds when it stops between messages and when it stops partway through one, as Postgres does when a row over its 8 kB send buffer is followed by one that is slow to come: `zig build test-db` measures 5.08 seconds for both, in a transaction and out of one. The error path calls `db/connect.zig`'s `rollback`, which after any error but a server error sends nothing, since a rollback would read the late answer as its own, and marks the connection failed, and the pool closes it when it is released. `connect.transaction` begins only on an idle connection, so nothing runs on a connection marked failed. `wedding-release` and `wedding` set no session timeouts and a 120-second socket timeout, so a migration statement, or a wait for another migrator's lock, that is silent for 120 seconds fails with `SSLReadFailed`; a connection with `sslmode=disable` gets no socket timeout, for the reason under [Stack](#stack). pg.zig cannot bound a connection it is opening, and the owner decided not to patch it, so the connect and TLS handshake of a new connection are unbounded: a connection the pool opens while the database does not answer waits as long as the kernel lets it: about 15 to 20 seconds for the TCP connect to a host that is gone, with the server's `net.ipv4.tcp_syn_retries = 3` from cloud-init (about 127 seconds at Linux's default of 6, 136 measured with newer kernels' linear retries), indefinitely for a server that accepts the connection and never answers, and about 15 minutes if the host goes away after accepting it. Each such wait holds a handler thread, so with eight of them held the site answers nothing, `/healthz` included, until the database answers or the opens fail; once it answers, every waiting request completes. After the database restarts, the first request on each connection the pool held fails with a 500, and the pool replaces that connection: pg.zig's pool does not test a connection before handing it out, a known limit. Another known limit: a database error followed by another message before its ReadyForQuery, such as a parameter change reloaded while a statement fails, can end the server process in pg.zig (see [Stack](#stack)). The owner decided not to patch it. The process restarts: measured at 61 ms and 215 ms until `/healthz` answered 200, with the open transaction rolled back. Package 7's restart rule is what covers it, and no database parameter is changed while guests are using the site.

Every session, the server's, `wedding-release`'s and the operator commands', asks Postgres at its start to end it once its client has vanished without a close, as when the server's host dies or a network drops every packet, so on Linux no lock it held outlasts it by more than a minute, or a minute for each vanished session in a chain of waiters, as below. The client's socket has keepalives of its own, but they act only on the client's end; these act on Postgres's. `db/connect.zig` sends, from `core/limits.zig`:

- `tcp_keepalives_idle=30s`, `tcp_keepalives_interval=10s`, `tcp_keepalives_count=3`, the same values as the client's socket: an idle session is probed after 30 seconds and counts as dead after 3 unanswered probes, 30 + 3 × 10 = 60 seconds. Without them Postgres uses the operating system's values, which on Linux are 2 hours and then 9 probes 75 seconds apart, about 2 hours 11 minutes.
- `tcp_user_timeout=60000ms`: while data Postgres sent is unacknowledged, Linux retransmits instead of probing, for about 15 minutes by default; this ends the connection after 60 seconds. It also covers a client whose receive window stays shut. So a client that stops reading a result for a minute is cut, which no program here does.
- `client_connection_check_interval=5000ms`: a backend running a statement, such as one waiting on a lock, reads its socket only when it has an answer to send. This has it check every 5 seconds whether the kernel has found the connection gone, so a lock waiter ends too, within 65 seconds. An idle backend needs no check: it is waiting to read, and the failed keepalives end that read.

Measured on the development shell's Postgres 18.7, in a throwaway cluster in a private network namespace, with `tc netem` dropping every packet on its loopback. Sampled each second over the Unix socket, which netem does not touch, in two runs: an idle session holding an advisory lock ended 58 seconds after the cut, and its lock left `pg_locks` with it; a session blocked writing a result to a client stopped before reading ended at 61 seconds; and a session waiting on another's lock at 62 seconds. The same three sessions without the settings were all still there, lock and wait included, 202 seconds after the cut. The bound is per session, not per chain: a vanished session waiting on a lock another vanished session holds is granted it when that one ends, at about 58 seconds, and then holds it until about 119, because its answer's unacknowledged bytes start a fresh `tcp_user_timeout`. Two `wedding-release migrate` runs from one dead host, the second waiting on the first's lock, reach that; the outbox lock does not, since a worker only tries it and never waits.

The bound is Linux's, which is what production's Postgres runs on. macOS has no `TCP_USER_TIMEOUT`: there Postgres takes the setting without an error, logs `setsockopt(TCP_USER_TIMEOUT) not supported` and shows 0, so a Mac's development cluster starts its sessions without that part of the bound, and a session with unacknowledged data in flight lasts as long as macOS retransmits. The keepalives and the connection check still apply there, and `zig build test-db` expects 0 for that one setting on macOS. This comes from Postgres's source and was not run on a Mac.

Every setting's context is `user`, so any role may set it at a session's start, a role without superuser included, and Postgres ignores them on a Unix socket. A value Postgres refuses fails the login with Postgres's message: the server logs `error(pg): connect error: <message>` and `database: cannot connect: PG` and exits 1, and `wedding-release` and `wedding` print the message and exit non-zero, so on Linux no program runs without the bound. RDS's behaviour, such as whether its parameter group or proxy changes any of these, is unverified until package 7. A connection through the operator's Systems Manager tunnel reaches Postgres from the tunnel's end on the app server, so the bound covers that end's death, and not the operator's laptop going away while the tunnel stays up.

### HTTPS

- Caddy's configuration, `infra/server/Caddyfile`, is the domain name and `reverse_proxy 127.0.0.1:8080`, plus response compression and the limits the server cannot enforce itself (`upstream-bugs.md`, http.zig), each measured in `infra/README.md`: a header limit that keeps every request it forwards under http.zig's 8 KB, header and body read timeouts of 10 seconds, the whole body read before the server is asked, at most 64 requests with the server at once, a fresh connection for each, and 15 seconds of retries for a request it could not deliver, so a restart or a crash shows a guest a slow answer and no error. Its admin API is off, so no local user can change it.
- On first start it asks Let's Encrypt for a certificate and proves control of the domain by answering a challenge on port 80. The A record must point at the Elastic IP before that. It renews the certificate on its own.
- The certificate lives on the server's disk and deploys do not touch it. A rebuilt server requests a new one. Let's Encrypt issues at most five certificates a week for the same name, so use its staging service while the server set-up is still changing.
- Caddy sets `X-Forwarded-For`, which the rate limits read. Since Caddy 2.5.0 `reverse_proxy` ignores the header a visitor sends and writes the address it accepted the connection from, unless `trusted_proxies` names the visitor's address. The Caddyfile must not set `trusted_proxies`, in `reverse_proxy` or in the global `servers` options: with it, a guest could choose their own rate-limit key. Ubuntu 24.04 ships Caddy 2.6.2; cloud-init installs Caddy's own 2.11.9 build, checked against its release's SHA-512, the version the `infra` dev shell has and the limits were measured on.
- No line Caddy writes holds a request's path or headers, because an invite link carries its token in the path, and a `Referer` or the cookie can too. Its access log stays off, which is its default. Its own log records the request with a failed proxy, such as a 502 or a 504, so the Caddyfile's global `log` filter deletes `request>uri` and `request>headers` from every line and keeps the message and status (measured in `infra/README.md`).

### Releases and deploys

A release is a tarball named by commit hash that holds `wedding-server`, `wedding-release` and the `static/` directory. The `wedding` tool is not in it. The binaries link the system C library and OpenSSL dynamically, so CI builds them on an `ubuntu-24.04` runner, the same OS release and CPU architecture the server runs. They are built with `-Doptimize=ReleaseSafe -Dbuild-id=<commit hash>`, so assertions stay on in production and static URLs change with each release; the build refuses to make them unless the build id is 7 to 64 lowercase hex digits. They are built with `-Dcpu=x86_64_v3` too, since a native build on a runner whose CPU is newer than the t3's Xeon could use instructions the server lacks. CI builds them outside the Nix shell, with Zig 0.17.1 from `mlugg/setup-zig` and Ubuntu's `libssl-dev`, because a build inside it links the Nix store's C library and would not run on Ubuntu.

`deploy.yml` runs on every push to the main branch once the repository variable `DEPLOY_ENABLED` is `true`, which the owner sets at go-live; until then every job is skipped. Each job needs the one before it:

1. **test:** everything in [Testing](#testing) that runs on a pull request.
2. **build:** builds the release and uploads it to an S3 bucket.
3. **migrate:** on the server, downloads and unpacks the release into `/opt/wedding/releases/<hash>/`, then runs that release's `wedding-release sync-env`, which writes `/etc/wedding/env` and `/etc/wedding/owner.env` from Parameter Store, and its `wedding-release --env-file /etc/wedding/owner.env migrate`. If either fails, the pipeline stops and the running version is untouched.
4. **deploy:** on the server, runs the new release's `wedding-release activate <hash>`. It points `/opt/wedding/current` at the new release, restarts the service and polls `/healthz`. If the check fails, it points back at the previous release and restarts again. Once it exits 0, and only then, the same command list removes every release directory but `current`, `previous` and the five newest, so the server's disk never fills; a failure there prints one line and leaves the deploy passing. The bucket's tarballs expire after 90 days.

Only the head of the main branch deploys, by the coordinator's decision for package 7. Jobs 2 and 3 each first check that the run's commit is the branch's newest and otherwise stop with one line before they change anything; job 4 checks too, but only on a rerun, since its first attempt follows this run's own migrate and refusing it would leave a migration without its release. So rerunning an old run never deploys an older commit; going back is a revert on main. Migrations never go back, and each leaves the schema usable only by the release before it ([Migrations](#migrations)), so an older release must not meet a newer schema. `activate`'s own rollback goes back one release, which that rule covers. A deploy that fails its check, or a run cancelled while its migrate runs on the server, still leaves a commit migrated and not current. So the migrate job records in `/opt/wedding/migrated` a commit that applied a migration, the deploy job records the commit `activate` made current, and the migrate job refuses to apply a pending migration while that file names another commit than the running release: the running release would be two behind. The way out is a commit whose tree holds no migration the database lacks, or activating the migrated release by hand. `infra/README.md`, "A migration without its release", says how to go on. The build job uses no Actions cache and downloads the compiler afresh, checked against its published SHA-256: every workflow on main can write the cache, and the setup action restores its compiler tarball from it without checking it again.

`sync-env` reads every parameter in one `aws ssm get-parameters --with-decryption` call, with the instance's own credentials. A parameter that is missing, empty, a plain `String` where it must be a `SecureString`, or not a value the env file can hold as it is stops it, naming the parameter and never its value, and leaves both files as they were. It writes each file to a `.new` beside it, made afresh with mode 0600 after removing whatever was there, a link included, which it does not follow, syncs it, renames it over the old one and syncs the directory, the owner's first, so a file is whole, old or new, whenever it stops. A failure removes the `.new`, which holds secrets; only a killed run leaves one, for the next to remove. It then reads each back as the server and `migrate` will. It reads none of the server's settings itself, so on an empty server the first deploy runs `sync-env`, then `migrate`, then `activate`, with nothing in place before.

Deploys run one at a time, and nothing in the commands locks against two at once. Two `sync-env` runs on the same files can fail one with `NewFileGone`, its `.new` removed by the other before its rename, or `PathAlreadyExists`, each line saying another `sync-env` may be running, or, in the other order, rename one's half-written file into place for an instant. Two `activate` runs can move `current` and `previous` under each other. So `deploy.yml` puts each whole run, all four jobs, in one GitHub Actions concurrency group, with `cancel-in-progress: false`, so a push waits for the deploy before it and none is cut off part-way. A push made while another run waits replaces the waiting one, so the newest commit is the one deployed. The group is the whole run, not the migrate and deploy jobs alone, because GitHub keeps one waiting job per group: a later run's migrate would cancel an earlier run's waiting deploy, leaving that commit migrated and never activated, or the other way round.

A password rotation is not atomic across a deploy. `sync-env` puts the new `wedding_app` password in `/etc/wedding/env` before `migrate` sets it on the role, so between the two, and for good if `migrate` fails, the service's file holds a password the role does not have. The running server keeps its open connections, but a restart, a crash's included, cannot log in until a `migrate` succeeds. The rest of the deploy stops, so "the running version is untouched" holds for the binary and not for that file. 7b's runbook rotates in this order: change the parameter; run the deploy's steps 3 and 4 by hand, `sync-env`, then `migrate`, then `activate` of the release already current, without waiting for a push; if `migrate` fails, put the old value back in Parameter Store and run `sync-env` again before anything restarts the service. The owner's and the query role's passwords have no such gap: nothing running logs in with them.

`activate` checks that `releases/<hash>/wedding-server` exists, records where `current` pointed in the link `previous`, and points `current` at the new release, each link replaced by renaming a new one over it, so a run killed at any point leaves each pointing at a whole release. It runs `systemctl restart wedding-server`, then asks `http://127.0.0.1:8080/healthz` every half second until it answers 200, for up to 30 seconds, and then for 10 more, in which every answer must be 200, so a release that answers and then dies is caught. Each request to `/healthz` is bounded as a whole, connect to status line, by `limits.activate_request_seconds_max`, and `systemctl` by `limits.activate_restart_seconds_max`, its exit included. A status is read only as `HTTP/1.1 `, three digits and a space. `activate` prints each step's line as it happens, so a deploy log shows how far a run killed part-way got, and a `systemctl` error's first line, with each byte that is not printable ASCII as `?`. Any other answer fails the check: 503, the database not answering, and 500, the clock outside 2000 to 2099, alike. Its exit status is the deploy job's:

| Exit | When | Left on disk and running |
| --- | --- | --- |
| 0 | The new release answered and kept answering. | `current` is the new release, `previous` the one before, and the new one runs. |
| 1 | The new release failed, and the one before answered again after a restart. | `current` is the one before again, `previous` unchanged, and the one before runs. |
| 2 | Refused or stopped before `current` moved: no such release, a link in `/opt/wedding` that is not one `activate` makes, which it names, or an error such as a root it cannot write or a stale `current.new` in the way. It says which. | `current` unchanged, and the release it names still runs; `previous` may now name that release. |
| 3 | After `current` moved, no release is proved to answer: the new release failed and there was none before it, or the one before is gone from disk, failed too, or its restart failed, or an error stopped `activate` itself, such as a full disk. It says which, and the last says to run it again. | `current` is the last release it tried; whatever systemd runs, if anything. |
| 4 | Descriptor 0, 1 or 2 was closed when `wedding-release` started, so no command ran (the check under [Configuration](#configuration)). It says so on whichever of 2 and 1 is open. | Nothing changed. |

Only the start can make a closed descriptor an exit status of its own. Once a command runs, a line it cannot write, to a standard output closed or full part-way, is dropped, and the exit status is still the outcome's: `activate` exits 0 to 3 as above, `sync-env` 0 when it wrote both files and 1 when it did not, `migrate` 0 when it migrated and set the roles and 1 when it did not, and a usage it cannot print is still 2. So exit 1 from `activate` always means rolled back, and the deploy tells a closed descriptor at the start, exit 4, apart from it. `migrate --status` is the one exception: its output is its whole result, so when any of it could not be written it says so on standard error and exits 1.

Each run is safe to repeat: run again with the same hash, it restarts and checks again and changes no link. During a database outage every release answers 503, so a good release is rolled back and the one before fails too: exit 3, with the site as down as it was. The deploy job fails either way, and the fix is to deploy again once the database answers.

Jobs 3 and 4 run on the server through Systems Manager Run Command, each as a short, fixed list of single commands. Neither the server nor the database accepts connections from CI, so the server pulls the release from S3 and is the only place a migration can run from.

CI authenticates to AWS with GitHub's OIDC provider. Its role can upload releases and send commands to this one instance, and nothing else. No access keys or SSH keys are stored anywhere. But `AWS-RunShellScript` runs any script as root on the server, and root reads every parameter through the instance's role: whoever can get a workflow run on main holds every secret, and only who may push to main guards it.

If a migration damages data, the fix is a point-in-time restore of the database to just before the migrate job.

### What 7b and 7c provide

Package 7 is built in three parts. 7a, the programs, is done and proved on a laptop against stubs, with nothing created in AWS. 7b writes `infra/`, `deploy.yml` and the runbook, validated and never applied. 7c is the owner's: applying it and checking, in order, what no stub could show.

Parameter Store, in `us-east-1`, holds these, which 7b's OpenTofu creates and `sync-env` reads. The names are in `aws.production.parameters`.

| Parameter | Type | Value |
| --- | --- | --- |
| `/wedding/prod/database-host` | `String` | The RDS endpoint's host name, lowercase. |
| `/wedding/prod/owner-password` | `SecureString` | The RDS master user's password, 16 to 128 printable characters with no space, quote, apostrophe, backslash, backtick or dollar sign. |
| `/wedding/prod/app-password` | `SecureString` | `wedding_app`'s, the same rule. |
| `/wedding/prod/query-password` | `SecureString` | `wedding_query`'s, the same rule. |
| `/wedding/prod/secret-key` | `SecureString` | 64 hex digits or more. |
| `/wedding/prod/resend-api-key` | `SecureString` | Resend's key. |
| `/wedding/prod/email-from` | `String` | Such as `Names <hello@example.com>`, as `EMAIL_FROM` under [Configuration](#configuration). |
| `/wedding/prod/email-daily-cap` | `String` | Such as `100`. |

What the code assumes, in `src/aws.zig` unless named:

- The region `us-east-1`, the server's `Name` tag `wedding-server` with exactly one such instance running, the database `wedding` on port 5432 and the master user `wedding`, and the base URL `https://wedding.jaredramirez.omg.lol`. No instance id, account id or endpoint is in the code.
- On the server: the AWS CLI v2 on `PATH` for root, the Systems Manager agent, an instance role that may `ssm:GetParameters` on `/wedding/prod/*` and `kms:Decrypt` with their key, and AWS's global bundle at `/etc/wedding/rds-global-bundle.pem` (`release/main.zig`'s `server_ca_file`), which cloud-init downloads. `/etc/wedding/` is root's; the unit is `wedding-server.service`, runs as its own user with `WorkingDirectory=/opt/wedding/current`, `ExecStart=/opt/wedding/current/wedding-server`, `EnvironmentFile=/etc/wedding/env`, `Restart=always`, `RestartSec=5`, `TimeoutStopSec=35`, and descriptors 0, 1 and 2 open, which systemd gives it. The deploy's commands run as root.
- `Restart=always`, not `on-failure`, by the coordinator's decision for package 7: the server exits 0 on a SIGTERM, SIGINT or SIGHUP sent by hand, and `on-failure` would leave the site down after one. `systemctl stop` and `activate`'s `systemctl restart` are unaffected, since systemd restarts nothing it stopped itself. `activate`'s check assumes `RestartSec` of at least 1 second, longer than its half-second poll: a new release that crashes while it is checked is then refused a connection for longer than one poll, so every crash in the 10 seconds of settling fails the check and it rolls back, however fast systemd starts it again. With systemd's default of 100 ms, a release crashing every few seconds could answer each poll between crashes and pass. The unit also sets `StartLimitIntervalSec=0`, so no start limit applies at all: however many times a release crashes, and however many restarts `activate` adds, the unit never stops trying and the rollback's restart is never refused. 5 seconds would keep a crashing release under systemd's default limit of 5 starts in 10 seconds on its own; with the limit off, it stays for `activate`'s check, and Caddy's 15 seconds of retries cover the wait. Run against Ubuntu 24.04's systemd 255 in a container (`infra/README.md`, "What the unit does under systemd"): a release that crashed at once rolled back, `activate` exiting 1 after 40.6 seconds and 14 restarts with no start limit hit, and one that answered for 3 seconds and then died rolled back after 13.6. 7c checks it on the server.
- For the operator: their own AWS login, allowed `ec2:DescribeInstances`, `ssm:StartSession` on that instance with `AWS-StartPortForwardingSessionToRemoteHost`, `ssm:TerminateSession`, `ssm:ResumeSession` and `ssmmessages:OpenDataChannel` on their own sessions, picked as AWS's sample policies do by the session's tag `aws:ssmmessages:session-id` equal to `aws:userid`, since a session's id starts with the login's name and not its user id, `ssm:DescribeSessions`, and `ssm:GetParameters` with `kms:Decrypt` on `database-host`, `app-password` and `query-password` alone. That last limit is a convention: the port-forwarding document reaches any host the server can, its metadata service included, whose credentials read every parameter. And the bundle downloaded to `data/rds-global-bundle.pem` (`env.zig`'s `prod_ca_file`).
- Session Manager's idle session timeout set, such as 20 minutes, so a session a killed `wedding` leaves open ends by itself.

What only AWS can show, in the order 7c checks it:

1. RDS's certificate chains to the global bundle and `verify-full` from the server connects, the first task the design names; then the tunnel's check from a laptop, which needs the certificate to name the endpoint `/wedding/prod/database-host` holds.
2. RDS accepts the five session settings `db/connect.zig` sends at every login, and its `tcp_user_timeout` shows 60000.
3. The master user may run `ensureRoles`: create both roles, set their SCRAM verifiers, `alter role ... set default_transaction_read_only`, and grant and revoke their table privileges. Then as `wedding_query`, `select rolpassword from pg_authid` is refused.
4. The instance role reads the eight parameters with `--with-decryption`, and `sync-env` writes both files.
5. `activate` against the real unit: a restart within 120 seconds, `/healthz` at `127.0.0.1:8080`, and a rollback.
6. The tunnel: `describe-instances` by tag finds the one server, the session opens within 60 seconds, and `wedding report prod` runs. The session shows as ended in Session Manager's history after the command ends and after a Ctrl-C, which proves the plugin ends it on the SIGINT `wedding` sends its group; if it shows as still active or timed out, the plugin takes another signal, and `endSession` in `env.zig` must send that one. Session Manager's idle timeout, which 7b sets, bounds a session a killed `wedding` leaves.
7. The real AWS CLI's JSON matches what the stub prints: `Parameters`, `InvalidParameters`, `Name`, `Type` and `Value` for `get-parameters`, and the `--query` the code passes to `describe-instances`.
8. A send through Resend from the server, once the domain is verified.

## Work packages

Each package ends in a state that can be checked on its own. "Needs" lists what must have landed first. Every package follows [implementing.md](implementing.md) and is not done until `zig build lint` passes.

Milestone 1, working bones. Pages are plain and unstyled beyond being legible on a phone.

| # | Package | Needs | Done when |
| --- | --- | --- | --- |
| 0 | **Skeleton.** Move the flake into `nix/`, point `.envrc` at it, and replace Roc in it with `zig`, `postgresql`, `openssl` and `pkg-config`, keeping `aarch64-darwin`, and set the dev variables. `build.zig` with the three executables, the `core` and `views` modules, and both dependencies pinned. `wedding-server` with `config.zig`, `static.zig`, the layout view and `/healthz`. `core/limits.zig`, `wedding lint`, `wedding fuzz` and one real fuzz test. `AGENTS.md`, `ci.yml`, `nightly.yml`, and `data/` and `.dev/` in `.gitignore`. | Nothing | `zig build run` serves a placeholder page. CI runs lint, the example tests and the fuzz step. Lint rejects an allocator in `core/`. A deliberately broken property makes `wedding fuzz` fail on the CI runner and on a Mac, and its saved input then fails `zig build test`. |
| 1 | **Core.** Every module in `core/`, with its example tests and fuzz targets, and the model test. | 0 | Every row of the fuzz target table exists and passes 5M runs, and the model test holds its invariants. Nothing in `core/` takes an `Io` or an allocator. |
| 2 | **Database.** `0001_init.sql`, `db/migrate.zig`, `wedding-release migrate`, the server's start-up check, `db/load.zig` and `db/apply.zig`, `wedding dev-db` with TLS on, `sample/guests.csv`. | 1 | `zig build test-db` passes from an empty database over a verified TLS connection, the agreement test passes, migrating twice changes nothing, and the server refuses to start before migrating. |
| 3 | **Signing in and save the date.** `app.zig` with dispatch, session loading and the origin check; `routes/auth.zig` and `routes/public.zig`; their views; rate limits; outbox inserts, which package 6's worker sends; the calendar route; `local-time.js`; `wedding smoke`. | 2 | Locally, a guest opens a link, adds an email, downloads a calendar file that imports into Apple and Google Calendar, and signs in from a second browser with the code read from `email_outbox`, since the worker and its `MAILER=log` line arrive in package 6. No token is left in the address bar. The smoke test passes, with JavaScript playing no part. |
| 4 | **RSVP.** `routes/rsvp.zig` and its views: attendance, dietary needs, plus-ones, member emails, and the open and closed states of a round. | 3 | Two members of one party, signed in separately, see each other's edits; a party cannot exceed its plus-one limit; a closed round's page is read-only and its routes return 403. |
| 5 | **Operator commands.** `src/tools/`: `env.zig` for `dev`, the import, the reports, the changes, `send-invites`, and the operating section of `AGENTS.md`. | 2 | Importing the sample list twice changes nothing the second time and keeps every token, dry runs write nothing, each report matches a seeded database, `query` cannot write, and with a stub sender two runs of `send-invites` text each guest once. On a Mac, a test round holding only the couple receives its texts. |
| 6 | **Mailer.** Resend client, outbox worker, daily cap, retries. | 2 | With a real API key, a queued row arrives in an inbox once; with `EMAIL_DAILY_CAP=21`, a second claim confirmation in a day waits for the next, since 20 of the 21 sends are kept for login codes. |
| 7 | **Deploy.** OpenTofu for the server and RDS, cloud-init, Caddy, the DNS records, `deploy.yml`, `wedding-release sync-env` and `activate`, the `prod` environment and its tunnel in `env.zig` with the AWS tools added to the dev shell, the restore drill. | 0 | The deployed app reaches RDS over verified TLS, a push to the main branch reaches the public URL over HTTPS through the four jobs, a failing migration stops the pipeline, a failing health check rolls back, `wedding report prod` runs through the tunnel, and a snapshot has been restored into a scratch instance. |

The packages are built one at a time, in number order, and each is reviewed before the next starts. Package 1 comes first after the skeleton, because everything else calls it. Packages 3, 5 and 6 depend only on package 2, and package 7 only on package 0, so they could run at the same time. They do not, because everything that runs locally is finished before any infrastructure is created, which puts package 7 last.

Milestone 2, look and feel. It starts when milestone 1 is deployed and the couple has been through every flow on their own phones.

| # | Package | Needs | Done when |
| --- | --- | --- | --- |
| 8 | **Look and feel.** Tokens, page styles, animation. | Milestone 1, and visual direction from the couple | Screenshots at phone and desktop widths are approved, and the site works with JavaScript off and with reduced motion. |

## Open items

All owned by Jared. None blocks milestone 1.

| Open item | Blocks |
| --- | --- |
| Event content: names, time, venue | Nothing. `core/event.zig` holds placeholders and an all-day event until it is known |
| The wording of the invitation text | The first real send; `invite_message.txt` holds a placeholder until then |
| Visual direction and which animations to build | Package 8 |
| Whether a section's "was saved" notice should clear when another section changes. Today it stays until its own section is swapped or the page reloads; clearing it would take an out-of-band swap (`hx-swap-oob`) in every change's answer, which htmx 4.0.2 is known to do, since every fragment already empties `#request-error` that way | Nothing |
| Where focus goes when the button that was pressed is gone after its swap: after adding the last plus-one the party may have, and after any remove, focus falls to `<body>` | Nothing |
| A screen reader is not told a button is busy while its form's request runs: the button is greyed by the `htmx-request` class, and htmx 4.0.2 sets no `aria-busy` | Nothing |
| Whether htmx should take over the confirm-your-email form so a double tap sends one request; it needs the code panel to work outside `#account` | Nothing |

## Ruled out

Do not reopen these without new information.

| Option | Why not |
| --- | --- |
| Roc with Joy, roc-pg and basic-webserver | roc-pg cannot use TLS or pool connections, Joy's full-stack templates are unreleased, and platform support for Roc 0.1.0 was unverified. |
| Jetzig | Its main branch tracks Zig nightly builds. |
| A template library | zmpl is the best of them: it escapes by default, has layouts and partials, and builds on 0.17.1. But it brings Jetzig's dependencies and passes data as untyped values. ztl and zts do not escape by default. Typed escaping with `std.fmt` gives the same safety with no dependency. |
| A fake database, or a fake `std.Io`, for tests | Zig ships no deterministic `Io`, and pg.zig has no fake connection, so either would mean writing a stand-in for Postgres. Actions as data give the same isolation for far less. |
| Build-time SQL checking | Zig has nothing that checks raw SQL at compile time. Every query gets a test against a real database instead. |
| One binary for server and tools | The server should ship only what it runs. The tools reach production through a tunnel and never need to be on the server. |
| A separate process for sending email | It adds a service, a unit and a deploy step. The queue is a table, so the worker can move to its own process later by changing only where its loop is started. |
| Patching pg.zig to bound a new connection's connect and TLS handshake, or to read a database error before the next message overwrites it | The owner decided against carrying a patch to a dependency, or a fork. The wait and the restart they leave are stated limits under [Database](#database). |
| Migrating at server start-up | A schema change should be a visible step that can fail on its own, before any new code runs. |
| `timestamptz` columns | Every time is UTC by rule, so a zone in the database is one more thing that could disagree. |
| JWT, or a session token in localStorage | Every request reaches Postgres anyway, database sessions can be revoked, and an `HttpOnly` cookie travels with page loads and cannot be read by scripts. |
| An SMS provider | Needs an account and sender registration with carriers. Messages on the couple's Macs sends from numbers guests know. |
| AWS SES | Needs a production-access request before it can mail guests. |
| Admin pages | Commands are less to build and test, and the operator is an engineer working with an agent. |
| Shell scripts | One language and one build. The tools share the app's core and database code, and are tested the same way. |
| Postgres on the app server | Saves about $14 a month, but backups and restores would be ours to build and test, and the server could no longer be thrown away. |
| App server in a private subnet behind a load balancer | It would also need a NAT gateway to reach Resend, S3 and updates. Together they add roughly $50 a month, and the guest data is already in a private database. |
