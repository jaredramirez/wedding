//! Every maximum in the program, each with its unit. Memory is sized from these at start-up,
//! and each limit is enforced where data enters.

const std = @import("std");
const assert = std.debug.assert;

// HTTP. http.zig sizes its per-connection and per-request memory from these.

/// Bytes of request line and headers http.zig reads into each connection's buffer.
pub const request_buffer_bytes_max = 8 * 1024;
/// Bytes of request body. A larger body is refused with 413.
pub const request_body_bytes_max = 64 * 1024;
/// Header lines in a request. A browser's htmx POST through Caddy carries about 26, so this
/// leaves room; a request that fills the table gets 431, because http.zig drops the rest
/// silently and one of them may be the `X-Forwarded-For` Caddy appended.
pub const request_headers_max = 64;
pub const request_route_params_max = 4;
pub const request_query_fields_max = 8;
/// Fields in a form body. http.zig reads no form fields unless this is set.
pub const form_fields_max = 64;
pub const response_headers_max = 16;

/// Open connections at once. Caddy is the only client, and keeps few open.
pub const connections_max = 256;
/// Connections whose memory http.zig allocates at start-up and keeps.
pub const connections_pooled_count = 16;
/// Buffers for bodies larger than `request_buffer_bytes_max`, shared by all connections.
pub const body_buffers_count = 16;
/// Bytes of memory a connection keeps between requests instead of releasing it.
pub const connection_retained_bytes_max = 8 * 1024;

/// Threads that run handlers.
pub const handler_threads_count = 8;
/// Requests waiting for a handler thread before new ones are refused.
pub const handler_backlog_max = 512;
/// Bytes of http.zig's per-thread buffer behind `req.arena` and `res.arena`.
pub const handler_buffer_bytes_max = 32 * 1024;

pub const request_timeout_seconds_max = 10;
pub const keepalive_timeout_seconds_max = 30;
pub const write_timeout_seconds_max = 10;
pub const requests_per_connection_max = 128;
/// Seconds the server gives the requests in flight and the outbox worker's send to finish once
/// SIGTERM or SIGINT arrives. After it the process exits anyway, saying so. It covers the
/// longest a send takes, Resend's whole call and the database write that records it, so a
/// worker cut short at the limit is one stuck where no timeout reaches, such as a DNS lookup.
/// systemd's `TimeoutStopSec` for the service must be longer than this.
pub const shutdown_seconds_max = 30;

/// Bytes of one log line. A longer line is cut short.
pub const log_line_bytes_max = 1024;

/// Bytes of the scratch buffer `dispatch` hands each request, one per handler thread, taken at
/// start-up and reset when the request ends. A request that needs more fails with a 500.
/// `server/app.zig` checks at compile time that it covers the largest state a request loads.
pub const request_scratch_bytes_max = 32 * 1024;
/// Scratch buffers of that size the server takes at start-up: one per handler thread, and one
/// the outbox worker reads Resend's answer into.
pub const scratch_slots_count = handler_threads_count + 1;

// Email bodies, rendered into the request scratch when a row is queued.

/// Bytes of an email's text body.
pub const email_text_bytes_max = 4 * 1024;
/// Bytes of an email's HTML body.
pub const email_html_bytes_max = 8 * 1024;
/// Emails one decision queues.
pub const emails_per_decision_max = 1;

// Static files, streamed from disk on each request.

/// Bytes of a path below `static/`, such as `vendor/htmx-4.0.2.min.js`. A longer path is a 404.
pub const static_path_bytes_max = 128;
/// Bytes of the buffer a request reads a static file through, one chunk at a time. It is on
/// the handler thread's stack, so it is the most memory serving any one file takes.
pub const static_chunk_bytes_max = 16 * 1024;

// Guests, parties and rounds.

/// Bytes of a guest's name, after trimming.
pub const name_bytes_max = 128;
/// Bytes of a party's label or a round's name, after trimming.
pub const label_bytes_max = 128;
/// Bytes of an email address, after trimming. RFC 5321 allows no longer address.
pub const email_bytes_max = 254;
/// Bytes of the part of an email address before `@`, as RFC 5321 limits it.
pub const email_local_bytes_max = 64;
/// Bytes of a phone number as typed, such as `+1 (555) 210-1234`.
pub const phone_bytes_max = 32;
/// Bytes of a party's message to the couple, after trimming.
pub const message_bytes_max = 4000;
/// Bytes of a client IP address as text. An IPv6 address with an IPv4 tail is 45.
pub const ip_bytes_max = 45;
/// Listed members of one party.
pub const party_members_max = 16;
/// The most plus-ones one party may be allowed, and so may add.
pub const plus_ones_max = 8;
/// Every guest of one party: listed members and plus-ones.
pub const party_guests_max = party_members_max + plus_ones_max;
pub const parties_max = 512;
pub const rounds_max = 8;
/// Listed guests across every party. The import refuses a list that would pass it.
pub const listed_guests_max = 1024;
/// Every guest: the listed guests, and every plus-one each party could add.
pub const guests_max = listed_guests_max + parties_max * plus_ones_max;

// Decisions.

/// Actions one guest or operator decision returns. Saving an RSVP sets each listed member's
/// answer and the party's message, and stamps the party.
pub const actions_per_decision_max = party_members_max + 4;
/// Errors one form returns: one per field sent, one per member whose pair of fields is
/// incomplete, and one for the form as a whole.
pub const form_errors_max = form_fields_max + party_members_max + 1;

// Signing in.

/// Wrong guesses a login code allows. After this many, even the right code fails.
pub const login_code_attempts_max = 5;
/// Bytes of `SECRET_KEY`, at the least.
pub const secret_key_bytes_min = 32;

// The guest list.

/// Bytes of a guest list CSV file.
pub const csv_file_bytes_max = 1024 * 1024;
/// Rows of a guest list, one per listed guest, besides the header.
pub const csv_rows_max = listed_guests_max;
/// Fields in one CSV record. The guest list has six.
pub const csv_fields_max = 16;
/// Row errors one parse reports one by one; it counts the rest.
pub const csv_errors_max = 64;
/// Actions one import plan returns: each round created, at most three per party in the file
/// (create it, or change its round and its limit), and at most four per row (create the
/// guest, or change their name, phone, inviter and token).
pub const import_actions_max = rounds_max + 3 * parties_max + 4 * csv_rows_max;
/// Warnings one import plan returns: per party in the file, no phone and a limit below what
/// it added; per party in the database, missing from the file; per guest in the database,
/// missing from the file, and a phone an earlier such guest has; per row, a plus-one sharing
/// its name, a phone changed after the guest was texted, and a phone an earlier row has.
pub const import_warnings_max = 3 * parties_max + 2 * guests_max + 3 * csv_rows_max;
/// Errors one import plan returns, at most one per row.
pub const import_errors_max = csv_rows_max;

// Email.

/// Rows of each kind the worker considers at once: the oldest due login codes, and the
/// oldest due confirmations, each loaded on its own.
pub const outbox_batch_max = 64;
/// Attempts to send one row. A row that failed this many times is never tried again.
pub const outbox_attempts_max = 5;
/// Sends of `EMAIL_DAILY_CAP` that only login codes may use.
pub const outbox_login_code_reserve = 20;
/// Milliseconds the outbox worker sleeps when nothing could be sent: no row was due, a cap was
/// reached, another worker held the outbox, the send failed for the row's own reasons, or the
/// tick failed. After a provider's failure it waits longer, up to
/// `outbox_provider_wait_ms_max`. After a send or a row set aside, it looks again at once.
pub const outbox_idle_ms = 3_000;
/// Milliseconds the worker waits at most between ticks while the provider fails: the idle
/// interval doubles with each provider failure in a row up to this. A login code lives 10
/// minutes, so a longer wait would let codes queued as the provider came back expire unsent.
pub const outbox_provider_wait_ms_max = 60_000;
/// Rows a provider failure came from that the worker remembers, to send them after the others
/// of their kind and in turns: what two batches hold. The turn order holds while no more than
/// this many rows are each failing for themselves: each such row ahead costs a row behind it
/// about a minute, once. Past it, a full list drops its oldest, which then goes as a row not
/// listed, so the rows behind are never tried until the day-old rule fails the rest. An
/// outage is not this case: an acceptance takes a row off the list.
pub const outbox_pace_rows_max = 2 * outbox_batch_max;
/// Hours after a row is made during which a provider failure gives its attempt back. After
/// them each try counts, so a row the provider fails alone, or through an outage that long,
/// shows as failed after 5 for `wedding retry-email`, and is not tried once a minute for ever.
/// It is the 24 hours Resend keeps an `Idempotency-Key`, so no try past them gets an attempt
/// back while a copy may go.
pub const outbox_give_back_hours_max = 24;
/// Ticks the worker runs one after another, each sending or setting aside a row, before it
/// sleeps once anyway, in case something outside the code keeps putting a row back.
pub const outbox_ticks_without_rest_max = 2 * outbox_batch_max;
/// Bytes of an email's subject. The two the views write are far shorter.
pub const email_subject_bytes_max = 128;
/// Bytes of `last_error`, which the worker writes and `wedding outbox` prints.
pub const outbox_error_bytes_max = 160;
/// Bytes of the id Resend gives a sent email, a UUID; kept in `provider_id`.
pub const provider_id_bytes_max = 64;
/// Bytes of `EMAIL_FROM`, such as `Ana & Luis <hello@example.com>`.
pub const email_from_bytes_max = 320;
/// Bytes of `RESEND_API_KEY`.
pub const resend_api_key_bytes_max = 128;
/// Milliseconds the worker gives the DNS lookup, TCP connect and TLS handshake to Resend.
pub const resend_connect_timeout_ms_max = 5_000;
/// Milliseconds one call to Resend may take in all, connect included.
pub const resend_send_timeout_ms_max = 15_000;
/// Bytes of Resend's response head, status line and headers. A longer one fails the send.
pub const resend_head_bytes_max = 8 * 1024;
/// Bytes of Resend's response body the worker reads. A longer one fails the send unread.
pub const resend_body_bytes_max = 4 * 1024;
/// Bytes the HTTP client buffers before it writes to the socket.
pub const resend_write_buffer_bytes = 4 * 1024;
/// Bytes of an error name from Resend kept in `last_error`, such as `rate_limit_exceeded`.
pub const resend_error_name_bytes_max = 64;
/// Bytes of `Idempotency-Key: outbox-<id>-<created_at>`: two 19-digit numbers, a prefix and a
/// dash. Resend takes 1 to 256.
pub const idempotency_key_bytes_max = 64;
/// Failed rows `wedding retry-email <env> failed` queues again in one run, the oldest.
pub const outbox_retry_rows_max = 64;
/// Bytes of the column name `last_error` holds for a row set aside for a stored value.
pub const outbox_set_aside_column_bytes_max = 64;
/// Bytes of the JSON body sent to Resend: each string escaped at its worst, six bytes for each
/// byte as `\u00XX`, inside the object's keys and punctuation.
pub const resend_request_bytes_max = 128 +
    6 * (email_from_bytes_max + email_bytes_max + email_subject_bytes_max +
        email_text_bytes_max + email_html_bytes_max);
/// Bytes of the block `MAILER=log` prints for one email: its first line, then the text body
/// with each line behind a prefix of at most 16 bytes, a body all line breaks at worst.
pub const mailer_log_bytes_max = 512 + email_text_bytes_max * (16 + 1);
/// Bytes of the outbox worker thread's stack. Its buffers are on the heap, from `init`.
pub const outbox_worker_stack_bytes = 8 * 1024 * 1024;
/// Bytes of the stack of the server's thread that waits for SIGTERM, SIGINT and SIGHUP, which
/// holds a log line and little else. glibc carves each thread's static TLS, about 256 KiB in the
/// server (`readelf -l`, the TLS segment), out of its stack, and refuses a stack that cannot
/// hold it.
pub const signal_thread_stack_bytes = 1024 * 1024;

// Time.

/// Years a typed date may name, and so the years every timestamp the site deals in falls in.
pub const year_min = 2000;
pub const year_max = 2099;
/// Bytes of a timestamp as `time.writeIsoUtc` writes it, with a four-digit year.
pub const iso_utc_bytes = "2027-04-15T03:59:59Z".len;
/// Bytes of the longest date `time.writeLongDate` writes: the longest month name, a two-digit
/// day and a four-digit year.
pub const long_date_bytes_max = "September 30, 2027".len;

// The database. pg.zig sizes each connection's memory from these, and the pool's from the
// connection count.

/// Connections the server's pool holds: one per handler thread, and one for the outbox worker.
pub const database_connections_max = handler_threads_count + 1;
/// Connections the server opens before it serves, so it stops at start-up when the database
/// cannot be reached.
pub const database_connections_opened_at_start = 1;
/// Milliseconds a request waits for a free connection before it fails.
pub const database_acquire_timeout_ms_max = 2_000;
/// What pg.zig's `AuthOpts.timeout` is set to. At e3e9bed61e it bounds nothing: pg.zig sets no
/// socket timeout. `database_socket_timeout_ms_max` bounds a login `db/connect.zig` runs
/// itself, and nothing bounds the handshake and login of a connection pg.zig's pool opens.
pub const database_login_timeout_ms_max = 5_000;
/// Milliseconds a statement of the server's runs before Postgres cancels it.
pub const database_statement_timeout_ms_max = 3_000;
/// Milliseconds a statement of the server's waits for a lock before it fails.
pub const database_lock_timeout_ms_max = 1_000;
/// Milliseconds a server transaction may sit idle before Postgres ends the session.
pub const database_idle_in_transaction_ms_max = 10_000;
/// Milliseconds one read or write on the server's TLS connection may block before it fails.
/// Longer than a statement may run, so a slow statement ends with Postgres's error first.
pub const database_socket_timeout_ms_max = 5_000;
/// The same for `wedding-release` and `wedding`, whose statements have no timeout: a frozen
/// database ends a command after this long, and a migration statement must finish within it.
pub const database_command_socket_timeout_ms_max = 120_000;
/// Bytes of each connection's buffer for messages to the server. A larger message grows it
/// for as long as it takes to send.
pub const database_write_buffer_bytes = 8 * 1024;
/// Bytes of each connection's buffer for messages from the server. A larger row grows it.
pub const database_read_buffer_bytes = 16 * 1024;
/// Columns of a result, and parameters of a query, that a connection keeps room for. A
/// query with more allocates.
pub const database_query_columns_max = 32;
/// Seconds a connection is idle before the first TCP keepalive probe, the seconds between
/// probes, and the probes left unanswered before the connection counts as dead. Both ends use
/// them: the client's socket, and Postgres's for the session (`tcp_keepalives_idle`,
/// `tcp_keepalives_interval`, `tcp_keepalives_count`), so Postgres ends a session whose client
/// vanished without a close and frees its locks.
pub const database_keepalive_idle_seconds = 30;
pub const database_keepalive_interval_seconds = 10;
pub const database_keepalive_probes_max = 3;
/// How long Postgres keeps a session whose client vanished: the first probe after 30 seconds
/// idle, one every 10 seconds after it, and the third unanswered 10 seconds later, when the
/// connection counts as dead: 30 + 3 × 10 = 60 seconds. It is also the session's
/// `tcp_user_timeout`, which ends it after as long with sent data unacknowledged, when Linux
/// retransmits instead of probing; on Linux that timeout also ends a keepalive-probed
/// connection once this long has passed since the client last answered.
/// A session is bounded alone, not a chain: a vanished session waiting on a lock another
/// vanished session holds is granted it when that one ends, and its answer's unacknowledged
/// bytes start a fresh `tcp_user_timeout`, so each session of a chain adds up to this again.
/// This is Linux's bound; macOS has no `TCP_USER_TIMEOUT`.
pub const database_vanished_client_ms_max = 1000 * (database_keepalive_idle_seconds +
    database_keepalive_probes_max * database_keepalive_interval_seconds);
/// Milliseconds between the checks a running statement makes that its client is still there
/// (`client_connection_check_interval`). Without them a backend waiting on a lock, or running a
/// long statement, reads its socket only when it has an answer, so it finds the keepalives'
/// verdict only then.
pub const database_connection_check_ms = 5_000;
/// PBKDF2 iterations SCRAM may ask for. RDS asks for 4096; more would let a server keep a
/// client busy.
pub const database_scram_iterations_max = 100_000;
/// Bytes of `DATABASE_URL`, and so of each part of it.
pub const database_url_bytes_max = 512;
/// Bytes of `DATABASE_CA_FILE`.
pub const database_ca_file_bytes_max = 256;
/// Bytes of a database's name, as Postgres limits an identifier.
pub const database_name_bytes_max = 63;
/// Of Postgres's reason for refusing a connection, kept for the message that reports it.
pub const database_refusal_bytes_max = 256;

// Migrations.

/// Migration files embedded in a binary, and versions recorded in the database.
pub const migrations_max = 256;
/// Bytes of a migration's version, its file name such as `0001_init.sql`.
pub const migration_version_bytes_max = 64;

// Invitation texts.

/// Bytes of the invite message template.
pub const invite_template_bytes_max = 1024;
/// Bytes of `BASE_URL`, such as `https://wedding.jaredramirez.omg.lol`.
pub const base_url_bytes_max = 128;

// The deploy and the tunnel to production, which call the `aws` CLI.

/// Arguments of one call to the CLI, its program's words included.
pub const aws_args_max = 24;
/// Seconds one call to the CLI may take. It starts Python and may refresh credentials, so a
/// few seconds are usual; past this it is stopped and the command fails.
pub const aws_call_seconds_max = 60;
/// Bytes of the CLI's standard output that a command reads: a handful of parameters as JSON.
pub const aws_output_bytes_max = 64 * 1024;
/// Bytes of its standard error that a command reads, of which the first line is printed.
pub const aws_error_bytes_max = 16 * 1024;
/// Bytes of that first line a failure quotes.
pub const aws_error_line_bytes_max = 240;
/// Bytes of one call's memory: both streams as they grow, or what the JSON parses into.
pub const aws_memory_bytes_max = 4 * (aws_output_bytes_max + aws_error_bytes_max);
/// Bytes of the line that says why a call failed.
pub const aws_failure_bytes_max = 512;
/// Bytes of one parameter's value. The longest is `EMAIL_FROM`, at most `email_from_bytes_max`.
pub const aws_parameter_bytes_max = 1024;
/// Bytes of a database password the deploy or the tunnel takes.
pub const password_bytes_min = 16;
pub const password_bytes_max = 128;
/// Bytes of the env file `wedding-release --env-file` reads and `sync-env` writes: eleven
/// variables, the longest `DATABASE_URL` and `EMAIL_FROM`.
pub const env_file_bytes_max = 8 * 1024;
/// Lines of it, blank lines and comments included.
pub const env_file_lines_max = 64;
/// Bytes of a path `wedding-release` takes as an argument, such as the env file's.
pub const release_path_bytes_max = 1024;
/// Seconds `activate` waits for the restarted service's `/healthz` to answer 200.
pub const activate_health_seconds_max = 30;
/// Seconds it keeps asking once `/healthz` answered 200, so a release that answers and then
/// dies, or that systemd restarts in a loop, fails the check. Every answer in them must be 200.
pub const activate_settle_seconds = 10;
/// Milliseconds between two of its requests to `/healthz`.
pub const activate_poll_ms = 500;
/// Seconds one request to `/healthz` may take, connect to last byte, before it counts as no
/// answer.
pub const activate_request_seconds_max = 5;
/// Seconds one `systemctl restart` may take. systemd's own stop timeout for the service,
/// `TimeoutStopSec`, is within it, so a restart that does not return in it is a failure.
pub const activate_restart_seconds_max = 120;
/// Bytes of the health check's answer that `activate` reads: the status line and a little.
pub const activate_response_bytes_max = 1024;
/// Seconds the tunnel's port may take to accept a connection once its session starts, which
/// is the CLI and the Session Manager plugin starting and AWS opening the session.
pub const tunnel_open_seconds_max = 60;
/// Milliseconds between two tries at the tunnel's port while it opens.
pub const tunnel_poll_ms = 200;
/// Seconds the tunnel's session gets to end after SIGINT, which has the Session Manager plugin
/// tell AWS the session is over, a request to AWS; then it gets SIGTERM.
pub const tunnel_interrupt_seconds_max = 5;
/// Seconds the tunnel's session gets to end after SIGTERM, after which it gets SIGKILL.
pub const tunnel_close_seconds_max = 2;
/// Seconds the TLS handshake and the login through an open tunnel may take, a few round trips
/// through AWS, before the command closes the tunnel and stops. pg.zig's connect has no bound
/// of its own, so a far end that accepts and says nothing would hold it forever.
pub const tunnel_login_seconds_max = 20;

// The model. Unlike the database, the model holds every session, code and email in memory,
// so its tests bound how many steps a sequence takes.

/// Steps in one model test sequence.
pub const model_steps_max = 128;
pub const model_sessions_max = 512;
pub const model_login_codes_max = 512;
pub const model_outbox_rows_max = 512;

// The calendar file.

/// Octets in a line before its CRLF, as RFC 5545 section 3.1 allows.
pub const ics_line_octets_max = 75;

// Views.

/// Distinct types `html.checkView` inspects inside one view struct.
pub const view_types_checked_max = 64;

// The `wedding` tool.

/// Bytes of a path from the repository root, such as `src/views/fuzz_corpus/html-0001`.
pub const repository_path_bytes_max = 256;
/// Bytes of the buffer behind the tool's standard output and standard error.
pub const tool_output_buffer_bytes_max = 4096;
/// Bytes of the repository's `.gitignore`, which the tool reads to know it runs at the root.
pub const gitignore_bytes_max = 4096;
/// Bytes of the reason `dev_db.isThisCluster` gives, which an operator command folds into its
/// one refusal line: two absolute paths and the server's refusal.
pub const cluster_reason_bytes_max = 3 * 4096;
/// Bytes of Postgres's message an operator command prints when the server refused a statement.
pub const server_message_bytes_max = 1024;

// The operator commands.

/// Bytes of one action as a dry run prints it: two labels or names and the rest of the line.
pub const action_line_bytes_max = 512;
/// Bytes of the SQL `wedding query` takes.
pub const query_sql_bytes_max = 16 * 1024;
/// Rows `wedding query` prints. A query that returns more prints these, says it was cut off,
/// and fails.
pub const query_rows_max = 10_000;
/// Milliseconds a `wedding query` statement runs before Postgres cancels it.
pub const query_statement_timeout_ms_max = 30_000;
/// Unsent outbox rows `wedding outbox` lists, the oldest; it counts the rest.
pub const outbox_report_rows_max = 200;
/// Seconds `wedding send-invites --send` waits after each text, so a run of similar texts does
/// not look like spam.
pub const invite_pause_seconds = 5;
/// Times `wedding send-invites` tries to record a text Messages took, each on a fresh
/// connection after the first, before it stops and names the guest as texted and not recorded.
pub const invite_record_attempts_max = 3;
/// Seconds `wedding send-invites` waits before each record try after the first, so a database
/// that restarts has time to come back.
pub const invite_record_retry_seconds = 2;
/// Bytes of the line an operator types to confirm a production change.
pub const confirm_line_bytes_max = 64;

pub const lint_files_max = 512;
/// Entries of every kind read while walking `src/`, outside `fuzz_corpus/` directories.
pub const lint_directory_entries_max = 2048;
pub const lint_directory_depth_max = 8;
pub const source_file_bytes_max = 256 * 1024;
/// Bytes of one source line the lint reads for code. A longer line is a finding anyway.
pub const lint_line_bytes_max = 4096;
pub const function_lines_max = 70;
pub const line_columns_max = 100;

/// Bytes of one line of `zig build` output that `wedding fuzz` reads.
pub const fuzz_output_line_bytes_max = 64 * 1024;
/// Lines of `zig build` output that `wedding fuzz` reads.
pub const fuzz_output_lines_max = 1_000_000;
/// Bytes of one input the fuzzer saves.
pub const fuzz_input_bytes_max = 64 * 1024;
/// Saved inputs per fuzz target in its `fuzz_corpus/`.
pub const fuzz_corpus_files_max = 9999;
/// Entries in one `fuzz_corpus/`, which holds every target of its module.
pub const fuzz_corpus_directory_entries_max = 8 * fuzz_corpus_files_max;
/// Bytes of the `--runs` count, such as `5000000` or `5M`.
pub const fuzz_runs_bytes_max = 12;
/// Bytes of a fuzz test's name that `wedding fuzz` keeps to name the saved input.
pub const fuzz_test_name_bytes_max = 256;
/// Bytes of a test binary's name, which is its module's name in `build.zig`.
pub const fuzz_module_name_bytes_max = 64;
/// Failing fuzz tests that `wedding fuzz` names one by one; it counts the rest.
pub const fuzz_failures_listed_max = 16;

comptime {
    // The server has 1 GB of memory; large bodies may take at most 2 MiB of it.
    assert(body_buffers_count * request_body_bytes_max <= 2 * 1024 * 1024);
    assert(connections_pooled_count <= connections_max);
    assert(request_buffer_bytes_max <= request_body_bytes_max);
    assert(static_path_bytes_max <= repository_path_bytes_max);
    assert(fuzz_input_bytes_max <= fuzz_output_line_bytes_max);
    assert(fuzz_test_name_bytes_max <= fuzz_output_line_bytes_max);
    assert(party_members_max + plus_ones_max <= party_guests_max);
    assert(party_guests_max <= std.math.maxInt(u8));
    assert(form_fields_max >= 2 * party_members_max + 1); // An RSVP form's fields.
    assert(email_bytes_max <= std.math.maxInt(u8));
    assert(email_local_bytes_max < email_bytes_max);
    // A full guest list leaves room for every plus-one every party could add.
    assert(csv_rows_max <= listed_guests_max);
    assert(guests_max >= listed_guests_max + parties_max * plus_ones_max);
    assert(guests_max <= std.math.maxInt(u16)); // The model counts guests in a `u16`.
    // The model test keeps a session, a code and two emails at most per step.
    assert(model_steps_max <= model_sessions_max);
    assert(model_steps_max <= model_login_codes_max);
    assert(2 * model_steps_max <= model_outbox_rows_max);
    assert(year_min <= year_max);
    // Every handler thread and the outbox worker can hold a connection at once.
    assert(database_connections_max >= handler_threads_count + 1);
    assert(database_connections_opened_at_start <= database_connections_max);
    assert(database_connections_max <= std.math.maxInt(u16));
    // The worker's whole call to Resend includes its connect.
    assert(resend_connect_timeout_ms_max < resend_send_timeout_ms_max);
    // A send in flight and the claim and record around it finish before the shutdown's limit.
    assert(resend_send_timeout_ms_max + 2 * database_socket_timeout_ms_max <
        shutdown_seconds_max * 1000);
    // So does a handler's response held up by a client that reads slowly.
    assert(write_timeout_seconds_max < shutdown_seconds_max);
    assert(outbox_attempts_max <= std.math.maxInt(u8));
    assert(outbox_idle_ms <= outbox_provider_wait_ms_max);
    assert(outbox_pace_rows_max >= outbox_batch_max);
    // A confirmation gets tries given back for a day, and a login code for all its 10 minutes.
    assert(outbox_give_back_hours_max * 60 > 10);
    // Several tries of a login code fit its 10 minutes while the provider fails.
    assert(10 * outbox_provider_wait_ms_max <= 10 * 60 * 1000);
    // The longest key: `outbox-`, two signed 64-bit numbers and a dash between.
    assert(idempotency_key_bytes_max >= "outbox-".len + 2 * "-9223372036854775808".len + 1);
    assert(idempotency_key_bytes_max <= 256);
    assert(database_refusal_bytes_max <= std.math.maxInt(u16));
    assert(database_socket_timeout_ms_max > database_statement_timeout_ms_max);
    assert(database_statement_timeout_ms_max > database_lock_timeout_ms_max);
    assert(database_idle_in_transaction_ms_max > database_statement_timeout_ms_max);
    assert(database_command_socket_timeout_ms_max > database_socket_timeout_ms_max);
    // pg.zig takes buffer sizes in u16 and refuses a write buffer under 128 bytes.
    assert(database_write_buffer_bytes >= 128);
    assert(database_write_buffer_bytes <= std.math.maxInt(u16));
    assert(database_read_buffer_bytes <= std.math.maxInt(u16));
}
