//! Every maximum in the program, each with its unit. Memory is sized from these at start-up,
//! and each limit is enforced where data enters.

const std = @import("std");
const assert = std.debug.assert;

// HTTP. http.zig sizes its per-connection and per-request memory from these.

/// Bytes of request line and headers http.zig reads into each connection's buffer.
pub const request_buffer_bytes_max = 8 * 1024;
/// Bytes of request body. A larger body is refused with 413.
pub const request_body_bytes_max = 64 * 1024;
pub const request_headers_max = 32;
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

/// Bytes of one log line. A longer line is cut short.
pub const log_line_bytes_max = 1024;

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
/// Bytes of a phone number as typed, such as `+1 (555) 010-1234`.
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
/// missing from the file; per row, a plus-one sharing its name and a phone changed after the
/// guest was texted.
pub const import_warnings_max = 3 * parties_max + guests_max + 2 * csv_rows_max;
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

// Time.

/// Years a typed date may name, and so the years every timestamp the site deals in falls in.
pub const year_min = 2000;
pub const year_max = 2099;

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
}
