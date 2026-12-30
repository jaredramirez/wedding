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
}
