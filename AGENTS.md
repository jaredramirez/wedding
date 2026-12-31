# Wedding site

A server-rendered wedding site in Zig 0.17.1. [design.md](design.md) says what to build and [implementing.md](implementing.md) says how every line is written. Read both before changing code.

## The dev shell

Run everything inside the dev shell. It provides Zig, PostgreSQL, OpenSSL and pkg-config, sets the development environment variables, and puts `zig-out/bin` on `PATH` so the `wedding` tool runs by name after `zig build`.

```
nix develop path:./nix
nix develop path:./nix -c <command>
```

Plain `nix develop` fails: this repository uses git's SHA-256 object format, which Nix 2.34 cannot open, so the flake in `nix/` is addressed by path. direnv does the same through `.envrc`.

## Building and testing

| Command | Does |
| --- | --- |
| `zig build` | Builds `wedding-server`, `wedding-release` and `wedding` into `zig-out/bin/`. |
| `zig build -Doptimize=ReleaseSafe -Dbuild-id=<commit hash>` | Builds the binaries as a release is built. With any optimize mode other than Debug, the build fails unless `-Dbuild-id` is 7 to 64 lowercase hex digits, so a deploy cannot serve `?v=dev` or an empty `?v=`. |
| `zig build run` | Starts `wedding-server` on `http://localhost:8080`. Static files are served with `no-cache`, because the build id is `dev`. |
| `zig build test` | Runs the example tests and replays every fuzz corpus. |
| `wedding dev-db` | Starts the development Postgres in `.dev/postgres/` with TLS on, applies pending migrations, and seeds a new database from `sample/guests.csv`. `wedding dev-db stop` stops it; `wedding dev-db reset` deletes it and starts from nothing. |
| `zig build test-db` | Runs the database tests and the handler tests (`src/server/tests.zig`) against that cluster. Each test makes a database of its own and drops it, so the seeded `wedding` database is left as it was. |
| `wedding smoke` | Starts the built `wedding-server` on a free port against the development database and drives the guest flow over HTTP with JavaScript off: it claims a link, signs in with the code read from `email_outbox`, saves an RSVP, and adds and removes a plus-one. It puts the guest and party it used back as it found them, passing or failing, but a run killed part-way leaves its changes until `wedding dev-db reset`. It leaves the server's log in `.dev/smoke-server.log`. Run `zig build` and `wedding dev-db` first. |
| `wedding-release migrate [--status]` | Applies the pending migrations to `DATABASE_URL`, or lists them and changes nothing. |
| `zig build lint` | Checks the rules in implementing.md that a program can check. |
| `wedding fuzz --runs 50K` | Fuzzes every fuzz test in ReleaseSafe and fails on any failing input. Run `zig build` first. |

`wedding lint`, `wedding fuzz`, `wedding dev-db` and `wedding smoke` read and write paths from the repository root, and refuse to run from anywhere else.

While editing, keep `zig build test -fincremental --watch` running in the background with its output in a file, and read the file after each edit. Before handing in, stop it and run `zig build test`, `zig build lint` and `wedding fuzz --runs 50K` as plain commands, and `zig build test-db` and `wedding smoke` when the change touches them. Run the lint by hand: it reads files the build does not track, so a watched build cannot tell which edits should rerun it.

When `wedding fuzz` finds a failure, it copies the input to `src/<module>/fuzz_corpus/<file>-<NNNN>`. Fix the code, add `@embedFile("fuzz_corpus/<file>-<NNNN>")` to that test's corpus, and commit the file with the fix. `zig build test` then replays it on every run.

Zig 0.17.1 is newer than most memory of it. Check each `std`, http.zig and pg.zig call against the source: the standard library is in the Nix store under `lib/zig/std`, and the dependencies are unpacked in `zig-pkg/`. design.md lists facts already checked.

## A second checkout

`wedding dev-db` keeps its cluster under `.dev/postgres/` in the directory it runs from, and takes its port from `DATABASE_URL`. A second checkout, such as a reviewer's copy under `/tmp`, runs its own cluster beside the first by choosing another port and pointing at its own certificate authority:

```
cd /tmp/wedding-review
nix develop path:./nix -c bash -c '
  export DATABASE_URL="postgresql://wedding@localhost:54330/wedding?sslmode=verify-full"
  export DATABASE_CA_FILE="$PWD/.dev/postgres/ca.crt"
  zig build && wedding dev-db && zig build test-db
'
```

Set them inside the shell, as here: the dev shell sets both, over any value exported before it starts. `wedding dev-db stop` in that copy, with the same variables, stops its cluster and leaves the first alone.

## Rules

- The repository is public. Commit no secrets and no guest data. Real guest lists and exports live in `data/`, which git ignores. Guest names, phone numbers, emails and invite links never go into commits, pull requests or issue text.
- `.dev/` holds the local database and is ignored.
- Database names that begin `wedding_test_` belong to `zig build test-db`, which drops any of its own over an hour old. Give no other database such a name.
- The development cluster lets in every TLS connection from this machine without a password, so any user on the machine can read its databases. Import a real guest list into it only on a machine nobody else uses.
- `src/core/` and `src/views/` take no allocator and no `std.Io`. The lint enforces this.
- If the code has to differ from design.md or implementing.md, update the document in the same change.

## Operating the site

The operator commands arrive in package 5, and this section will list each one with the rules for running it.
