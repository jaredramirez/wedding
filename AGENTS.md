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
| `zig build lint` | Checks the rules in implementing.md that a program can check. |
| `wedding fuzz --runs 50K` | Fuzzes every fuzz test in ReleaseSafe and fails on any failing input. Run `zig build` first. |

While editing, keep `zig build test -fincremental --watch` running in the background with its output in a file, and read the file after each edit. Before handing in, stop it and run `zig build test`, `zig build lint` and `wedding fuzz --runs 50K` as plain commands. Run the lint by hand: it reads files the build does not track, so a watched build cannot tell which edits should rerun it.

When `wedding fuzz` finds a failure, it copies the input to `src/<module>/fuzz_corpus/<file>-<NNNN>`. Fix the code, add `@embedFile("fuzz_corpus/<file>-<NNNN>")` to that test's corpus, and commit the file with the fix. `zig build test` then replays it on every run.

Zig 0.17.1 is newer than most memory of it. Check each `std`, http.zig and pg.zig call against the source: the standard library is in the Nix store under `lib/zig/std`, and the dependencies are unpacked in `zig-pkg/`. design.md lists facts already checked.

## Rules

- The repository is public. Commit no secrets and no guest data. Real guest lists and exports live in `data/`, which git ignores. Guest names, phone numbers, emails and invite links never go into commits, pull requests or issue text.
- `.dev/` holds the local database and is ignored.
- `src/core/` and `src/views/` take no allocator and no `std.Io`. The lint enforces this.
- If the code has to differ from design.md or implementing.md, update the document in the same change.

## Operating the site

The operator commands arrive in package 5, and this section will list each one with the rules for running it.
