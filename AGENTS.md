# Wedding site

A server-rendered wedding site in Zig 0.17.1. [design.md](design.md) says what to build and [implementing.md](implementing.md) says how every line is written. Read both before changing code.

## The dev shell

Run everything inside the dev shell. It provides Zig, PostgreSQL, OpenSSL and pkg-config, sets the development environment variables, and puts `zig-out/bin` on `PATH` so the `wedding` tool runs by name after `zig build`.

```
nix develop path:./nix
nix develop path:./nix -c <command>
```

Plain `nix develop` fails: this repository uses git's SHA-256 object format, which Nix 2.34 cannot open, so the flake in `nix/` is addressed by path. direnv does the same through `.envrc`.

`nix develop path:./nix#infra` is the same shell with OpenTofu, Caddy 2.11.9 and the validators `infra/` is checked with (`tflint`, `trivy`, `actionlint`, `shellcheck`, `cloud-init`). CI does not use it. `infra/README.md` is the runbook for production and lists each check; no agent applies it, or runs any `tofu` command that reads the AWS account, without the owner asking for that step.

## Building and testing

| Command | Does |
| --- | --- |
| `zig build` | Builds `wedding-server`, `wedding-release` and `wedding` into `zig-out/bin/`. |
| `zig build -Doptimize=ReleaseSafe -Dbuild-id=<commit hash>` | Builds the binaries as a release is built. With any optimize mode other than Debug, the build fails unless `-Dbuild-id` is 7 to 64 lowercase hex digits, so a deploy cannot serve `?v=dev` or an empty `?v=`. |
| `zig build run` | Starts `wedding-server` on `http://localhost:8080`. Static files are served with `no-cache`, because the build id is `dev`. |
| `zig build test` | Runs the example tests and replays every fuzz corpus. |
| `wedding dev-db` | Starts the development Postgres in `.dev/postgres/` with TLS on, applies pending migrations, and seeds a new database from `sample/guests.csv`. `wedding dev-db stop` stops it; `wedding dev-db reset` deletes it and starts from nothing. A database made before a migration file changed keeps the old schema, since a migration that ran is never run again; reset it. |
| `zig build test-db` | Runs the database tests, the handler tests (`src/server/tests.zig`) and the operator commands' tests (`src/tools/tests.zig`) against that cluster. Each test makes a database of its own and drops it, so the seeded `wedding` database is left as it was. |
| `wedding smoke` | Starts the built `wedding-server` on a free port against the development database and drives the guest flow over HTTP with JavaScript off: it claims a link, signs in with the code read from `email_outbox`, saves an RSVP, and adds and removes a plus-one. It sets up and puts back its own rows as the schema's owner, through `DATABASE_OWNER_URL`, and the server it starts logs in as `wedding_app`. It puts the guest and party it used back as it found them, passing or failing, but a run killed part-way leaves its changes until `wedding dev-db reset`. It stops the server with SIGTERM and fails unless it exits 0. It leaves the server's log in `.dev/smoke-server.log`. Run `zig build` and `wedding dev-db` first. |
| `wedding-release [--env-file <path>] migrate [--status]` | As the owner, through `DATABASE_OWNER_URL`, applies the pending migrations and makes `wedding_app` and `wedding_query` and their grants what the code needs, or with `--status` lists the pending migrations and changes nothing. `--env-file` reads the settings from that file alone. `sync-env` and `activate` are the deploy's, run on the server; design.md's Releases and deploys says what they do. |
| `zig build lint` | Checks the rules in implementing.md that a program can check. |
| `wedding fuzz --runs 50K` | Fuzzes every fuzz test in ReleaseSafe and fails on any failing input. Run `zig build` first. |

`wedding lint`, `wedding fuzz`, `wedding dev-db` and `wedding smoke` read and write paths from the repository root, and refuse to run from anywhere else.

While editing, keep `zig build test -fincremental --watch` running in the background with its output in a file, and read the file after each edit. Before handing in, stop it and run `zig build test`, `zig build lint` and `wedding fuzz --runs 50K` as plain commands, and `zig build test-db` and `wedding smoke` when the change touches them. Run the lint by hand: it reads files the build does not track, so a watched build cannot tell which edits should rerun it.

When `wedding fuzz` finds a failure, it copies the input to `src/<module>/fuzz_corpus/<file>-<NNNN>`. Fix the code, add `@embedFile("fuzz_corpus/<file>-<NNNN>")` to that test's corpus, and commit the file with the fix. `zig build test` then replays it on every run.

Zig 0.17.1 is newer than most memory of it. Check each `std`, http.zig and pg.zig call against the source: the standard library is in the Nix store under `lib/zig/std`, and the dependencies are unpacked in `zig-pkg/`. design.md lists facts already checked.

## A second checkout

`wedding dev-db` keeps its cluster under `.dev/postgres/` in the directory it runs from, and takes its port from `DATABASE_OWNER_URL`; `DATABASE_URL` must name the same host, port and database. A second checkout, such as a reviewer's copy under `/tmp`, runs its own cluster beside the first by choosing another port for both and pointing at its own certificate authority:

```
cd /tmp/wedding-review
nix develop path:./nix -c bash -c '
  export DATABASE_OWNER_URL="postgresql://wedding@localhost:54330/wedding?sslmode=verify-full"
  export DATABASE_URL="postgresql://wedding_app:$DATABASE_APP_PASSWORD@localhost:54330/wedding?sslmode=verify-full"
  export DATABASE_CA_FILE="$PWD/.dev/postgres/ca.crt"
  zig build && wedding dev-db && zig build test-db
'
```

Set them inside the shell, as here: the dev shell sets all three, over any value exported before it starts. `wedding dev-db stop` in that copy, with the same variables, stops its cluster and leaves the first alone.

## Rules

- The repository is public. Commit no secrets and no guest data. Real guest lists and exports live in `data/`, which git ignores. Guest names, phone numbers, emails and invite links never go into commits, pull requests or issue text.
- `.dev/` holds the local database and is ignored.
- A migration that removes or changes what an earlier migration replaced is pushed only once the earlier one's release is live in production, and any two migrations that can reach one deploy must each leave the schema usable by the release running now (design.md, Migrations).
- Database names that begin `wedding_test_` belong to `zig build test-db`, which drops any of its own over an hour old. Give no other database such a name.
- The development cluster lets in every TLS connection from this machine as its owner, `wedding`, without a password, so any user on the machine can read its databases. Import a real guest list into it only on a machine nobody else uses.
- `src/core/` and `src/views/` take no allocator and no `std.Io`. The lint enforces this.
- If the code has to differ from design.md or implementing.md, update the document in the same change.

## Operating the site

The couple reads and changes the guest data with `wedding`, usually by asking an agent. Run every command from the repository's root, inside the dev shell, after `zig build`. Each takes an environment first: `dev` or `prod`. `dev` reaches only this checkout's cluster, the one `wedding dev-db` runs, and refuses in one line when `DATABASE_OWNER_URL` points anywhere else, when `DATABASE_URL` names another database than it, or when the cluster is stopped. `prod` reaches the production database through a tunnel each command opens and closes itself.

`prod` needs, before the first command:

- The owner's AWS login in this shell: `aws sts get-caller-identity` answers with their account. A command whose `aws` call fails prints one line naming the call and AWS's error; when the login is missing or expired, the owner logs in, never the agent with a key of its own.
- AWS's certificate bundle at `data/rds-global-bundle.pem`. When a command says it is missing, download it with `curl -fsSo data/rds-global-bundle.pem https://truststore.pki.rds.amazonaws.com/global/global-bundle.pem`; `data/` is ignored by git.

Each command given `prod` finds the one running server tagged `wedding-server`, reads the database's host and its role's password from Parameter Store, opens a Systems Manager session to the database on a free local port, runs, and ends the session. Changes log in as `wedding_app`, `query` as `wedding_query`. A command interrupted by Ctrl-C (or Ctrl-\, a closed terminal or SIGTERM) once its session has started, the `prod` prompt included, ends the session, prints `wedding: SIGINT: closed the tunnel to prod and stopped`, naming the signal, and exits 130. Interrupted before that, while it reads AWS, it exits 130 and prints nothing, with no session to close. A command that gets no login through the tunnel within 20 seconds closes it, says so in one line and exits 1; run it again, and tell the owner if it happens again. `send-invites` never prints that line once it has texted someone: a reconnect that gets no login is one failed try to record the text, and the run ends with its `could not record it` line. Once logged in, a `prod` command silent for a minute is stuck in its connection, and Ctrl-C closes it safely. Interrupted before the owner typed `prod`, it changed nothing; after, whether it was applied is known only from a dry run, so run the dry run again and show it to the owner. No command prints a password; never print one into the conversation.

A `wedding` killed with SIGKILL, or one that panics, leaves its session open, a port on 127.0.0.1 to the production database, until Session Manager's idle timeout ends it. After such a run, `pgrep -af session-manager-plugin` lists any left; end each with `kill -INT <pid>`, and tell the owner. `aws ssm describe-sessions --region us-east-1 --state Active` shows them in AWS.

`wedding tunnel prod` holds a tunnel open for a database client, for the hand edits below, until Enter or Ctrl-C. It prints the local port and a `psql` line with `sslmode=verify-full` and `hostaddr=127.0.0.1`, and no password. Give `psql` the app role's password without printing it: `PGPASSWORD="$(aws ssm get-parameters --region us-east-1 --names /wedding/prod/app-password --with-decryption --query 'Parameters[0].Value' --output text)" <the psql line it printed>`.

Rules:

- Read commands are safe to run whenever asked. Each runs in a read-only transaction and takes no lock, so it cannot change a table or hold up a guest. `query` is the exception to "safe whenever": see its row.
- A command that changes data prints what it would do and stops. Run it again with `--apply` to do it; it prints the rows each action changed. Show the owner the dry run first.
- Run a change against `prod`, or `send-invites --send` or `retry-email --apply` anywhere, only when the owner asked for that change, that round or those emails in this conversation. `--apply` against `prod` also waits for the owner to type `prod`. Show the dry run of `send-invites` before `--send`: it texts real people.
- Guest names match ignoring case: `"ana rivera"` finds Ana Rivera. Party labels and round names are exact. When one matches nothing, the refusal names the spelling that differs only in case, such as `did you mean Round 2?`; use that spelling.
- Dates are days in the event's zone, `YYYY-MM-DD`. `--open` is the start of the day and `--rsvp-by` the end of it.
- Output names guests, phones and emails. Never paste it, or an invite link, into a commit, a pull request or an issue. Exports go to `data/exports/`, which git ignores.
- A command exits non-zero on a refusal, with the reason on standard error.
- Rows are edited by hand, with a database client on `dev` or through `wedding tunnel prod`, by two statements only: the one the send-invites row gives, and setting back one column that a `stopped:` line names. Run either only when the owner asked for that statement in this conversation. `wedding query` turns a stop line's table and id into names: for `guests row <id>`, `wedding query dev "select p.label as party, g.name as guest from guests g join parties p on p.id = g.party_id where g.id = <id>"`, and for `parties row <id>`, `wedding query dev "select p.label as party, g.name as guest from parties p left join guests g on g.party_id = p.id where p.id = <id>"`, which lists every guest of the party. It also finds a guest's id from their name.
- A stored value core would refuse, such as a name with a leading space, a message over its limit or an email with a trailing space, breaks its party: that party's pages answer 500 for its guests while the rest of the site works. A bad date of a round breaks every page of every guest in that round, `/`, their links and signing in included; other rounds, a signed-out `/`, `/healthz`, static files and the calendar still answer. Any command that reads the bad value stops with `stopped: a stored row breaks core's rules: <table> row <id>, <column>; ...` and changes nothing. `wedding import` stops too, even with the right spelling in the file. Rows that break a rule only together, such as party-mates whose names match or a party over its limits, stop only the commands that load that whole party: `link`, `import`, `reset-invite`, `set-rsvp` and `plus-one`, and `unlink-email` too for more than 16 listed guests. An RSVP-by date before a round's opening stops `report`, `unclaimed`, `round`, `send-invites` and those five. `parties`, `export` and `query` still print such a party, so use them to show the owner what needs repair. Tell the owner which row and column the line names, and what the line says after it:
  - `that column needs a value core accepts`: once the owner asks, set that one column to the value they choose, such as the name as the guest list spells it, then run the command again.
  - `wedding reset-invite --apply clears that column`: a bad `invite_sent_at`; run that command, after its dry run, when the owner asks.
  - `run it again, dry run first`: the line starts `stopped: a change found its row changed since it was loaded`. A database client changed or deleted the row the command was changing while it ran, and nothing was changed. Run the dry run again and show it to the owner before `--apply`.
  - `the owner decides how to repair it`: rows that break a rule together, such as party-mates whose names match or a party over its limits, or an id below 1, which Postgres lets no update change. Change nothing; the owner decides what to do.

Read commands:

| Command | Answers |
| --- | --- |
| `wedding report dev` | Per round and for all rounds: parties, listed guests, how many set up their invitation (have an email), yes, no and pending among listed guests, plus-ones added of allowed, people attending (listed yes plus plus-ones), and their dietary needs. "How many people have said yes?" is the `listed guests: N yes` line; "how many are coming?" is `attending`. |
| `wedding parties dev [--round "Round 1"]` | Every party with its members, plus-ones, answers, dietary needs, emails and message. |
| `wedding unclaimed dev [--invited-by bride]` | Guests in open rounds who were texted and have not set up their invitation, with phone numbers, for a nudge. |
| `wedding link dev "Rivera household" "Ana Rivera"` | A guest's link, for someone who lost the text. |
| `wedding outbox dev` | Emails sent today, and each unsent one: waiting, failing, account_refused, provider_unavailable, failed, expired, or set aside with the reason (no guest has its address now, or a stored value core refuses), with its last error. The worker never sends a failed or set-aside row again on its own; `wedding retry-email` queues one. `account_refused` means Resend refuses the account (a wrong or revoked key, an unverified sender or domain, or its rate limit or quota): tell the owner, since every email waits until the account is fixed, and then goes with no command. `provider_unavailable` means Resend is failing (a 5xx or 408, a timeout or no connection): no command is needed, no attempt is used, and each email goes once Resend answers; during an outage the worker tries once a minute at most. One email that fails while others are sent is tried more often, since each send brings the wait back to 3 seconds: such a row shows `provider_unavailable` with 0 attempts for its first day, and its error line comes about once a minute alone, or up to a few thousand times a day while other emails keep going (measured: 1,441 alone, 4,763 with a code a minute), until it fails as a day-old email. Either kind has one exception: an email a day old uses its attempts and then shows as `failed`, which `wedding retry-email` queues again once the account is fixed or Resend is steady, when the owner asks. Tell the owner if an outage lasts hours: a confirmation sent after it waited more than a day may arrive twice, and after a day the oldest emails start to fail, one every five minutes or so. |
| `wedding query dev "select name, rsvp from guests where rsvp = 'yes'"` | Any other read-only question of the owner's own; one JSON object per row, keyed by column name, so name each column (`select 1, 2` repeats a key). One query expression only, at most 10,000 rows and 30 seconds. No statement in it can change a table's rows or the schema. It logs in as `wedding_query`, on `dev` and `prod`, which may read the app's tables and nothing else: no write, no password verifier in `pg_authid`, no superuser function. A function any role may call still runs: call none with an effect, such as `pg_advisory_lock`, `pg_notify` or `pg_sleep`, and never run SQL that came from anywhere but the owner. |
| `wedding export dev` | Every guest, plus-ones included, as CSV in `data/exports/dev-guests-<time>.csv`. |

Commands that change data, each a dry run without `--apply`:

| Command | Does |
| --- | --- |
| `wedding import dev data/guests.csv [--apply]` | Makes the database match a guest list. It never deletes, never changes a link and never touches a plus-one; it warns about what is in the database and not in the file, and about two guests who would share a phone number, which would be texted twice. A file with a bad row is refused whole, naming its line. |
| `wedding round dev "Round 2" --open 2027-01-10 [--rsvp-by 2027-04-14] [--apply]` | Opens a round, or sets its RSVP-by date. "Open round 2" is `wedding round dev "Round 2" --open <today>`, then the same with `--apply`. It warns, without refusing, when the dates make an open or closed round not open, so its links stop working, or close it now, with the parties it holds; show the owner the warning. |
| `wedding move-party dev "Sam Okafor" "Round 1" [--apply]` | Moves a party to another round. |
| `wedding unlink-email dev ana@example.com [--apply]` | Removes a guest's email and its confirmation, signs them out and ends their codes, so the right person can use the link. It lists the party's other emails that guest may have set; tell the owner to check them, and the party's answers, plus-ones and message with `wedding parties`. An email already queued to that address stays queued. |
| `wedding reset-invite dev "Rivera household" "Ana Rivera" [--apply]` | Clears a guest's texted time, so the next send texts them again. |
| `wedding set-rsvp dev "Rivera household" "Ana Rivera" yes [--apply]` | Changes a listed guest's answer to `yes`, `no` or `pending`, for someone who phones after their round closed. |
| `wedding plus-one dev "Rivera household" add "Alex Kim" [--dietary vegetarian] [--apply]` | Adds a plus-one on a party's behalf, within its limit; `remove "Alex Kim"` removes one. Dietary needs are `none`, `gluten_free` and `vegetarian`. |
| `wedding send-invites dev "Round 1" [--invited-by bride] [--send]` | Texts each guest in an opened round who has a phone and was not texted yet their link, through Messages on a Mac, 5 seconds apart. Without `--send` it prints each text, its length and how many SMS it takes, and sends nothing; warn the owner of any text over one SMS. On `dev` the lengths are for links to the development URL, so only a `prod` dry run shows the real ones. A stopped run, started again, texts only the rest, with one gap: when it prints `texted <name> at <phone> and could not record it`, a run again texts that guest again. Then tell the owner, and fix what failed before running it again; the owner may instead mark that guest texted with `update guests set invite_sent_at = now() at time zone 'utc' where id = <id> and invite_sent_at is null`, the guest's id from `wedding query`, one of the two hand edits the rules above allow. When that line goes on `: their row was deleted while Messages had the text`, someone deleted the guest with a database client: they got the text, and no run can text them again. Tell the owner, then run it again to text the rest. It skips a guest another run is texting, saying so, and then exits non-zero: the round is not all sent, so run it again once the other run ends. It exits 0 only when every guest it picked was texted and recorded. When it says a guest may have been texted twice, or that a number changed while Messages had the text, tell the owner: the second needs `wedding reset-invite` to text the new number. It refuses a round that has not opened and a closed one. Its Messages script is unverified: the first real send is a test round with a phone that has no iMessage (design.md, Sending the invitations). |
| `wedding retry-email dev 12 [--apply]`, or `wedding retry-email dev failed [--apply]` | Queues email 12 again (`12` or `#12`, as `wedding outbox` prints it), failed or set aside, or every failed one, the oldest 64 a run, passing over without a word the expired login codes and rows to an address no guest has, which `wedding outbox` still lists: 0 attempts, its last error cleared, sent by the worker within the daily caps. Run it only after what failed is fixed, such as the value a set-aside row names. It names each email it does not queue and why: sent, a login code past its 10 minutes (the guest asks for a new code), an address no guest has now, or attempts left. An email a timeout failed may have been delivered already: queued more than 24 hours after it was made, it may arrive twice. It never queues an email that is waiting on Resend, whose attempts are left (`account_refused` or `provider_unavailable`): those go on their own, or use their attempts and show as `failed` once they are a day old. An email queued again a day after it was made counts every try, so while Resend still fails it shows as `failed` again after 5. With `--apply` it first prints that it waits for the worker to record any send in progress, up to about 15 seconds. Show the owner the dry run first. |
