//! `wedding-server`: reads the configuration, checks that `static/` opens and serves the site.

const std = @import("std");
const httpz = @import("httpz");
const limits = @import("core").limits;
const config_module = @import("config");
const pg = @import("pg");
const db = @import("db");
const build_options = @import("build_options");
const App = @import("app.zig").App;
const static = @import("static.zig");
const public = @import("routes/public.zig");

const log = std.log.scoped(.server);

/// The design has the process log to standard output; `std.log` writes to standard error.
pub const std_options: std.Options = .{ .logFn = logToStdout };

/// The directory, relative to the working directory, whose files the server serves.
const static_directory = "static";

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;

    var problem: config_module.Problem = undefined;
    const config = config_module.parse(init.environ_map, &problem) catch {
        log.err("configuration: {s} {s}", .{ problem.variable, problem.reason });
        std.process.exit(1);
    };
    log.info("configuration read", .{});

    // Files are read per request; opening the directory here stops a server without one.
    const cwd = std.Io.Dir.cwd();
    var static_dir = cwd.openDir(io, static_directory, .{}) catch |err| {
        log.err("static files: cannot open the directory '{s}' in the working directory: {t}", .{
            static_directory,
            err,
        });
        std.process.exit(1);
    };
    defer static_dir.close(io);
    log.info("static files: serving the directory '{s}'", .{static_directory});

    const pool = openDatabase(io, gpa, &config);
    defer pool.deinit();

    var app: App = .{
        .config = &config,
        .io = io,
        .static_dir = static_dir,
        .build_id = build_options.build_id,
        .pool = pool,
    };
    var server = try httpz.Server(*App).init(io, gpa, serverConfig(config.listen_port), &app);
    defer server.deinit();
    defer server.stop();

    var router = try server.router(.{});
    router.get("/", public.index, .{});
    router.get("/healthz", public.healthz, .{});
    router.get(static.url_prefix ++ "*", static.serve, .{});

    log.info("listening on http://127.0.0.1:{d}", .{config.listen_port});
    try server.listen();
}

/// Opens the pool and checks the database has every migration this binary was built with, or
/// exits saying what is wrong. A database ahead of the binary is fine: every migration leaves
/// the schema usable by the release before it.
fn openDatabase(io: std.Io, gpa: std.mem.Allocator, config: *const config_module.Config) *pg.Pool {
    var storage: db.connect.Storage = undefined;
    var problem: db.connect.Problem = undefined;
    const target: db.connect.Target = .{ .config = config, .program = .@"wedding-server" };
    const options = db.connect.options(target, &storage, &problem) catch {
        log.err("database: {s}", .{problem.message()});
        std.process.exit(1);
    };
    // The pool copies what it keeps of `options`, so `storage` may go.
    const pool = db.connect.openPool(io, gpa, options) catch |err| {
        log.err("database: cannot connect: {t}", .{err});
        std.process.exit(1);
    };
    const conn = db.connect.acquire(pool) catch |err| {
        log.err("database: cannot connect: {t}", .{err});
        std.process.exit(1);
    };
    defer pool.release(conn);
    var applied: db.migrate.Applied = undefined;
    const plan = db.migrate.pending(conn, &applied) catch |err| {
        log.err("database: cannot read schema_migrations: {t}", .{err});
        std.process.exit(1);
    };
    if (!plan.mayStart()) {
        for (plan.slice()) |index| {
            log.err("database: missing migration {s}", .{db.migrate.embedded[index].version});
        }
        log.err("database: run wedding-release migrate first", .{});
        std.process.exit(1);
    }
    log.info("database: connected, with every migration this binary has", .{});
    return pool;
}

/// Every option is set here from limits, so no size comes from a library default.
fn serverConfig(listen_port: u16) httpz.Config {
    return .{
        // Only Caddy, on the same machine, talks to the app.
        .address = .localhost(listen_port),
        .workers = .{
            .count = 1,
            .max_conn = limits.connections_max,
            .min_conn = limits.connections_pooled_count,
            .large_buffer_count = limits.body_buffers_count,
            .large_buffer_size = limits.request_body_bytes_max,
            .retain_allocated_bytes = limits.connection_retained_bytes_max,
        },
        .request = .{
            // Null reads the whole body before the handler runs, up to `max_body_size`.
            .lazy_read_size = null,
            .max_body_size = limits.request_body_bytes_max,
            .buffer_size = limits.request_buffer_bytes_max,
            .max_header_count = limits.request_headers_max,
            .max_param_count = limits.request_route_params_max,
            .max_query_count = limits.request_query_fields_max,
            .max_form_count = limits.form_fields_max,
            .max_multiform_count = 0,
        },
        .response = .{ .max_header_count = limits.response_headers_max },
        .timeout = .{
            .request = limits.request_timeout_seconds_max,
            .keepalive = limits.keepalive_timeout_seconds_max,
            .request_count = limits.requests_per_connection_max,
            .write = limits.write_timeout_seconds_max,
        },
        .thread_pool = .{
            .count = limits.handler_threads_count,
            .backlog = limits.handler_backlog_max,
            .buffer_size = limits.handler_buffer_bytes_max,
        },
        // The app has no websocket handler, so http.zig gives websockets no buffers.
        .websocket = .{},
    };
}

fn logToStdout(
    comptime level: std.log.Level,
    comptime scope: @EnumLiteral(),
    comptime format: []const u8,
    args: anytype,
) void {
    var buffer: [limits.log_line_bytes_max]u8 = undefined;
    const line = formatLogLine(&buffer, level, scope, format, args);
    // A log line that cannot be written has nowhere else to go.
    std.Io.File.stdout().writeStreamingAll(std.Options.debug_io, line) catch return;
}

/// Formats one line, such as `info(server): listening`, cut short to fit `buffer`.
fn formatLogLine(
    buffer: *[limits.log_line_bytes_max]u8,
    comptime level: std.log.Level,
    comptime scope: @EnumLiteral(),
    comptime format: []const u8,
    args: anytype,
) []const u8 {
    const prefix = comptime level.asText() ++
        (if (scope == .default) "" else "(" ++ @tagName(scope) ++ ")") ++ ": ";
    var w: std.Io.Writer = .fixed(buffer);
    w.print(prefix ++ format ++ "\n", args) catch |err| switch (err) {
        // The buffer is full, so the line is cut; it still ends with a newline.
        error.WriteFailed => {
            buffer[buffer.len - 1] = '\n';
            return buffer;
        },
    };
    return w.buffered();
}

test "formatLogLine prefixes the level and scope, and cuts a long line to the buffer" {
    var buffer: [limits.log_line_bytes_max]u8 = undefined;
    try std.testing.expectEqualStrings(
        "info(server): listening on 8080\n",
        formatLogLine(&buffer, .info, .server, "listening on {d}", .{8080}),
    );
    try std.testing.expectEqualStrings(
        "error: x\n",
        formatLogLine(&buffer, .err, .default, "x", .{}),
    );
    var text: [limits.log_line_bytes_max]u8 = undefined;
    @memset(&text, 'y');
    const cut = formatLogLine(&buffer, .info, .server, "{s}", .{&text});
    try std.testing.expectEqual(limits.log_line_bytes_max, cut.len);
    try std.testing.expect(std.mem.endsWith(u8, cut, "yy\n"));
}

test {
    _ = static;
    _ = public;
}
