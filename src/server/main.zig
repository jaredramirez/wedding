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

const Server = httpz.Server(*App);

pub fn main(init: std.process.Init) !void {
    config_module.requireStandardDescriptors("wedding-server", 1);
    const signals = blockShutdownSignals();
    // Started first, so a signal stops the start-up too, which can wait on the database for
    // as long as it lets it. It ends the process itself at need, so nothing joins it.
    const watcher = try std.Thread.spawn(.{
        .stack_size = limits.signal_thread_stack_bytes,
    }, awaitSignals, .{signals});
    watcher.detach();
    try serve(init);
    log.info("shutdown: done", .{});
}

/// Serves until SIGTERM, SIGINT or SIGHUP, then returns once the requests in flight have
/// finished and the outbox worker has stopped, every resource it took given back.
fn serve(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;

    const config = readConfig(init.environ_map);

    var static_dir = openStatic(io);
    defer static_dir.close(io);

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
    var server = try Server.init(io, gpa, serverConfig(config.listen_port), &app);
    defer server.deinit();

    try routes.register(try server.router(.{}));

    try serveUntilSignal(&server, io, &config);
    log.info("shutdown: the requests in flight finished; stopping the outbox worker", .{});
    worker.stop();
}

/// Files are read per request; opening the directory here stops a server without one.
fn openStatic(io: std.Io) std.Io.Dir {
    const cwd = std.Io.Dir.cwd();
    const static_dir = cwd.openDir(io, static_directory, .{}) catch |err| {
        log.err("static files: cannot open the directory '{s}' in the working directory: {t}", .{
            static_directory,
            err,
        });
        std.process.exit(1);
    };
    log.info("static files: serving the directory '{s}'", .{static_directory});
    return static_dir;
}

/// Serves until the first shutdown signal, and returns once the server has stopped and every
/// request its handlers took has finished.
fn serveUntilSignal(server: *Server, io: std.Io, config: *const config_module.Config) !void {
    const listening = try startListening(server, io, config.listen_port);
    // The address forms work at: `BASE_URL`, which the origin check compares with `Origin`.
    log.info("listening on 127.0.0.1:{d} for {s}", .{ config.listen_port, config.base_url });
    // `stop` needs a server that has set `_listener`, as this one now has.
    serving.store(server, .release);
    listening.join();
}

/// The server once it listens, for `awaitSignals`, which stops it; null while it starts.
var serving: std.atomic.Value(?*Server) = .init(null);

/// SIGTERM, which systemd's stop and restart send; SIGINT, Ctrl-C's; and SIGHUP, a closed
/// terminal's, which stops the server as the other two do rather than killing it.
const shutdown_signals = [_]std.posix.SIG{ .TERM, .INT, .HUP };

/// Blocks the shutdown signals in the calling thread, and returns them. `main` calls it before
/// any thread starts, so every thread the server starts has them blocked too, and they wait
/// for `awaitSignals` to take them with `sigwait`: no signal handler runs, so nothing runs
/// that is unsafe in one. It leaves SIGIO and SIGPIPE alone, which `std.Io.Threaded` handles.
/// SIGALRM is blocked too and never waited for: nothing here uses it, and a stray one, whose
/// default ends the process, stays pending and does nothing.
fn blockShutdownSignals() std.posix.sigset_t {
    var set = std.posix.sigemptyset();
    for (shutdown_signals) |signal| std.posix.sigaddset(&set, signal);
    var blocked = set;
    std.posix.sigaddset(&blocked, .ALRM);
    std.posix.sigprocmask(std.posix.SIG.BLOCK, &blocked, null);
    return set;
}

/// Waits for the first shutdown signal. One that comes while the server starts ends the
/// process at once, with one line and exit status 1: nothing has been served, and the start-up
/// may be waiting on a database that does not answer. Once it serves, the first stops the
/// server: it accepts no new connection and finishes every request its handlers have taken,
/// whose responses go out whole; once the last has finished it closes the idle keep-alive
/// connections and, by a reset, those whose request has not fully arrived; then `serve` stops
/// the outbox worker, which finishes and records a send in flight. A second signal, or
/// `limits.shutdown_seconds_max` passing, ends the process at once, with one line and exit
/// status 1. Being ended at any instant is safe:
/// each send is claimed before it goes out, and the database rolls back what a request left
/// open.
fn awaitSignals(signals: std.posix.sigset_t) void {
    const first = waitSignal(&signals, null) orelse unreachable;
    const server = serving.load(.acquire) orelse {
        log.err("shutdown: SIG{t} while starting; exiting", .{first});
        std.c._exit(1);
    };
    log.info("shutdown: SIG{t}: refusing new connections and finishing the requests in " ++
        "flight and the outbox worker's send, for at most {d} seconds", .{
        first,
        limits.shutdown_seconds_max,
    });
    server.stop();
    if (waitSignal(&signals, limits.shutdown_seconds_max)) |second| {
        log.err("shutdown: a second signal, SIG{t}; exiting at once", .{second});
    } else {
        log.err("shutdown: still not finished after {d} seconds; exiting anyway", .{
            limits.shutdown_seconds_max,
        });
    }
    // Not `exit`, whose handlers, OpenSSL's among them, would run while other threads use it.
    std.c._exit(1);
}

extern "c" fn sigtimedwait(
    set: *const std.posix.sigset_t,
    info: ?*std.c.siginfo_t,
    timeout: *const std.c.timespec,
) c_int;

/// The next of `set`'s signals, taken off the process's pending ones, or null when `seconds`
/// pass first. Null `seconds` waits for as long as it takes.
fn waitSignal(set: *const std.posix.sigset_t, seconds: ?u32) ?std.posix.SIG {
    const limit = seconds orelse {
        var number: c_int = 0;
        const rc = std.c.sigwait(@constCast(set), &number);
        // POSIX names only EINVAL, for a set holding a signal that cannot be waited for.
        if (rc != 0) cannotWait(rc);
        return @fromBackingInt(@as(u32, @intCast(number)));
    };
    const deadline = monotonicNs() + @as(i128, limit) * std.time.ns_per_s;
    while (true) {
        const left = deadline - monotonicNs();
        if (left <= 0) return null;
        const timeout: std.c.timespec = .{
            .sec = @intCast(@divFloor(left, std.time.ns_per_s)),
            .nsec = @intCast(@mod(left, std.time.ns_per_s)),
        };
        const rc = sigtimedwait(set, null, &timeout);
        if (rc > 0) return @fromBackingInt(@as(u32, @intCast(rc)));
        switch (std.posix.errno(rc)) {
            .AGAIN => return null,
            // A handler of `std.Io.Threaded`'s ran on this thread; the time left is less.
            .INTR => continue,
            else => |err| cannotWait(@backingInt(err)),
        }
    }
}

/// A server that cannot take its signals could not be stopped.
fn cannotWait(errno: c_int) noreturn {
    log.err("shutdown: cannot wait for signals: errno {d}; exiting", .{errno});
    std.c._exit(1);
}

fn monotonicNs() i128 {
    var now: std.c.timespec = undefined;
    const rc = std.c.clock_gettime(.MONOTONIC, &now);
    // Linux always has CLOCK_MONOTONIC, and `now` is writable.
    assert(rc == 0);
    return @as(i128, now.sec) * std.time.ns_per_s + now.nsec;
}

/// Starts `server` listening on a thread of its own, and returns that thread once it listens.
/// http.zig's `listenInNewThread` does the same, but a `listen` that fails there, as on a port
/// already taken, goes to the thread's default handler, which prints a trace and lets `main`
/// wait for a server that never listens. This waits on the same `_mut` and `_cond` it does,
/// as at a62b4fcc57, and `listenOrExit` exits with one line instead. `stop` needs a server that
/// has set `_listener`, so `awaitSignals` is handed the server only after this returns.
fn startListening(server: *Server, io: std.Io, port: u16) !std.Thread {
    server._mut.lockUncancelable(io);
    defer server._mut.unlock(io);
    const thread = try std.Thread.spawn(.{}, listenOrExit, .{ server, port });
    // `listen` sets `_listener` and then signals; a wake-up before it waits again. Each pass
    // is one wake-up, and a failed `listen` ends the process.
    while (server._listener == null) server._cond.waitUncancelable(io, &server._mut);
    return thread;
}

fn listenOrExit(server: *Server, port: u16) void {
    server.listen() catch |err| {
        log.err("cannot listen on 127.0.0.1:{d}: {t}", .{ port, err });
        std.process.exit(1);
    };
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
