//! `wedding-server`: reads the configuration, checks that `static/` opens and serves the site.

const std = @import("std");
const assert = std.debug.assert;
const httpz = @import("httpz");
const limits = @import("core").limits;
const config_module = @import("config");
const pg = @import("pg");
const db = @import("db");
const build_options = @import("build_options");
const app_module = @import("app.zig");
const static = @import("static.zig");
const public = @import("routes/public.zig");
const auth = @import("routes/auth.zig");
const rsvp = @import("routes/rsvp.zig");
const mailer = @import("mailer.zig");
const builtin = @import("builtin");

const App = app_module.App;
const Route = app_module.Route;
const RequestContext = app_module.RequestContext;

const log = std.log.scoped(.server);

/// The design has the process log to standard output; `std.log` writes to standard error.
pub const std_options: std.Options = .{ .logFn = logToStdout };

/// The directory, relative to the working directory, whose files the server serves.
const static_directory = "static";

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;

    const config = readConfig(init.environ_map);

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

    // `config.zig` checked that it is whole bytes of hex.
    const secret_key = try gpa.alloc(u8, config.secret_key_hex.len / 2);
    defer gpa.free(secret_key);
    _ = std.fmt.hexToBytes(secret_key, config.secret_key_hex) catch unreachable;

    var scratches: ScratchPool = try .init(gpa, .{
        .slots = limits.scratch_slots_count,
        .bytes = limits.request_scratch_bytes_max,
    });
    defer scratches.deinit(gpa);

    var senders: Senders = undefined;
    const sender = try senders.init(gpa, io, &config, &scratches);
    defer senders.deinit(gpa, config.mailer);
    var worker: mailer.Worker = try .init(gpa, .{
        .pool = pool,
        .io = io,
        .sender = sender,
        .daily_cap = config.email_daily_cap,
    });
    defer worker.deinit(gpa);
    try worker.start();
    defer worker.stop();
    log.info("outbox: worker started, MAILER={t}, EMAIL_DAILY_CAP={d}", .{
        config.mailer,
        config.email_daily_cap,
    });

    var app: App = .{
        .config = &config,
        .io = io,
        .static_dir = static_dir,
        .build_id = build_options.build_id,
        .pool = pool,
        .secret_key = .{ .bytes = secret_key },
        .scratches = &scratches,
    };
    var server = try httpz.Server(*App).init(io, gpa, serverConfig(config.listen_port), &app);
    defer server.deinit();
    defer server.stop();

    try routes.register(try server.router(.{}));

    // The address forms work at: `BASE_URL`, which the origin check compares with `Origin`.
    log.info("listening on 127.0.0.1:{d} for {s}", .{ config.listen_port, config.base_url });
    try server.listen();
}

/// The configuration, or an exit saying what is wrong with it.
fn readConfig(env: *const std.process.Environ.Map) config_module.Config {
    var problem: config_module.Problem = undefined;
    const config = config_module.parse(env, &problem) catch {
        log.err("configuration: {s} {s}", .{ problem.variable, problem.reason });
        std.process.exit(1);
    };
    // `config.zig` refuses it with `COOKIE_SECURE` true; a release build refuses it whatever
    // the cookies, since its lines hold login codes.
    if (config.mailer == .log and builtin.mode != .debug) {
        log.err("configuration: MAILER is log, which prints login codes, in a release build", .{});
        std.process.exit(1);
    }
    log.info("configuration read", .{});
    return config;
}

/// Every route, each as `dispatch` takes it. The handler tests take them from here too.
pub const routes = struct {
    pub const index: Route = .{ .pattern = "/", .needs = .session, .handle = public.index };
    pub const healthz: Route = .{
        .pattern = "/healthz",
        .needs = .nothing,
        .handle = public.healthz,
    };
    pub const calendar: Route = .{
        .pattern = "/save-the-date.ics",
        .needs = .nothing,
        .handle = public.calendar,
    };
    pub const invite: Route = .{
        .pattern = "/i/:token",
        .needs = .database,
        .handle = auth.invite,
    };
    pub const claim: Route = .{ .pattern = "/i/:token", .needs = .database, .handle = auth.claim };
    pub const login: Route = .{ .pattern = "/login", .needs = .database, .handle = auth.login };
    pub const code: Route = .{ .pattern = "/login/code", .needs = .database, .handle = auth.code };
    pub const logout: Route = .{ .pattern = "/logout", .needs = .session, .handle = auth.logout };
    pub const rsvp_page: Route = .{ .pattern = "/rsvp", .needs = .session, .handle = rsvp.page };
    pub const rsvp_save: Route = .{ .pattern = "/rsvp", .needs = .session, .handle = rsvp.save };
    pub const plus_one_add: Route = .{
        .pattern = "/party/plus-ones",
        .needs = .session,
        .handle = rsvp.addPlusOne,
    };
    pub const plus_one_update: Route = .{
        .pattern = "/party/plus-ones/:id",
        .needs = .session,
        .handle = rsvp.updatePlusOne,
    };
    pub const plus_one_remove: Route = .{
        .pattern = "/party/plus-ones/:id/remove",
        .needs = .session,
        .handle = rsvp.removePlusOne,
    };
    pub const member_email: Route = .{
        .pattern = "/party/members/:id/email",
        .needs = .session,
        .handle = rsvp.memberEmail,
    };
    pub const static_files: Route = .{
        .pattern = static.url_prefix ++ "*",
        .needs = .nothing,
        .handle = serveStatic,
    };

    fn register(router: anytype) !void {
        // http.zig's `get` registers GET alone. A HEAD gets what a GET does, without the body.
        const pages = [_]*const Route{ &index, &healthz, &calendar, &invite, &rsvp_page };
        for (pages ++ [_]*const Route{&static_files}) |route| {
            try router.tryGet(route.pattern, route, .{});
            try router.tryHead(route.pattern, route, .{});
        }
        const forms = [_]*const Route{
            &claim,        &login,        &code,            &logout,
            &rsvp_save,    &plus_one_add, &plus_one_update, &plus_one_remove,
            &member_email,
        };
        for (forms) |route| try router.tryPost(route.pattern, route, .{});
    }

    fn serveStatic(context: *RequestContext) !void {
        return static.serve(context.app, context.req, context.res);
    }
};

/// One scratch buffer per handler thread, all of them taken here at start-up. `dispatch` takes
/// one for each request and gives it back reset. http.zig runs at most `handler_threads_count`
/// handlers at once, each holding one, so a free one is always there to take.
pub const ScratchPool = struct {
    memory: []u8,
    buffers: []std.heap.FixedBufferAllocator,
    /// Bit `i` is set while a request holds buffer `i`.
    taken: std.atomic.Value(u32) = .init(0),

    pub const slots_max = 32;

    pub const Lease = struct {
        index: u8,
        scratch: std.mem.Allocator,
    };

    pub fn init(gpa: std.mem.Allocator, options: struct { slots: u8, bytes: usize }) !ScratchPool {
        assert(options.slots > 0 and options.slots <= slots_max);
        const memory = try gpa.alloc(u8, @as(usize, options.slots) * options.bytes);
        errdefer gpa.free(memory);
        const buffers = try gpa.alloc(std.heap.FixedBufferAllocator, options.slots);
        for (buffers, 0..) |*buffer, index| {
            buffer.* = .init(memory[index * options.bytes ..][0..options.bytes]);
        }
        return .{ .memory = memory, .buffers = buffers };
    }

    pub fn deinit(pool: *ScratchPool, gpa: std.mem.Allocator) void {
        assert(pool.taken.load(.acquire) == 0);
        gpa.free(pool.buffers);
        gpa.free(pool.memory);
    }

    pub fn acquire(pool: *ScratchPool) Lease {
        // Another thread may take the buffer this pass found free, and give back another one
        // behind it, so a pass can miss. One pass almost always finds one.
        const passes_max = 1024;
        for (0..passes_max) |_| {
            for (pool.buffers, 0..) |*buffer, index| {
                const bit = @as(u32, 1) << @intCast(index);
                if (pool.taken.fetchOr(bit, .acquire) & bit != 0) continue;
                assert(buffer.end_index == 0);
                return .{ .index = @intCast(index), .scratch = buffer.allocator() };
            }
        }
        std.debug.panic("no request scratch free after {d} passes", .{passes_max});
    }

    pub fn release(pool: *ScratchPool, lease: Lease) void {
        pool.buffers[lease.index].reset();
        const bit = @as(u32, 1) << @intCast(lease.index);
        const before = pool.taken.fetchAnd(~bit, .release);
        assert(before & bit != 0);
    }
};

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
    _ = mailer;
    _ = public;
    _ = rsvp;
}

/// The sender `MAILER` names, which the worker calls.
const Senders = union {
    resend: mailer.Resend,
    log: mailer.LogMailer,

    /// Exits, saying why, when Resend's client cannot read the system's certificates.
    fn init(
        senders: *Senders,
        gpa: std.mem.Allocator,
        io: std.Io,
        config: *const config_module.Config,
        scratches: *ScratchPool,
    ) !mailer.Sender {
        switch (config.mailer) {
            .log => {
                senders.* = .{ .log = try .init(gpa, io) };
                return senders.log.sender();
            },
            .resend => {
                const resend = mailer.Resend.init(gpa, io, .{
                    .api_key = config.resend_api_key.?,
                    .from = config.email_from.?,
                    .scratches = scratches,
                }) catch |err| {
                    switch (err) {
                        error.NoCaCertificates => log.err("outbox: no CA certificates found on " ++
                            "this machine, such as /etc/ssl/certs/ca-certificates.crt, so " ++
                            "Resend's certificate cannot be verified", .{}),
                        else => log.err("outbox: cannot set up the Resend client: {t}", .{err}),
                    }
                    std.process.exit(1);
                };
                senders.* = .{ .resend = resend };
                return senders.resend.sender();
            },
        }
    }

    fn deinit(senders: *Senders, gpa: std.mem.Allocator, kind: config_module.Config.Mailer) void {
        switch (kind) {
            .log => senders.log.deinit(gpa),
            .resend => senders.resend.deinit(gpa),
        }
    }
};
