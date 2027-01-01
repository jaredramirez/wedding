//! `DATABASE_URL` and `DATABASE_CA_FILE` into pg.zig's options, with every option set here
//! from `limits`. pg.zig's `initUri` would verify the server against the system's certificate
//! authorities and drop `DATABASE_CA_FILE`, so the URL is read here and `Pool.init` and
//! `Conn.openAndAuth` are called with what it holds.

const std = @import("std");
const assert = std.debug.assert;
const pg = @import("pg");
const limits = @import("core").limits;
const Config = @import("config").Config;

comptime {
    assert(limits.database_ca_file_bytes_max <= std.fs.max_path_bytes);
}

pub const Options = struct {
    connect: pg.Conn.Opts,
    auth: pg.Conn.AuthOpts,
    program: Program,
};

/// The decoded parts of the URL, which `Options` points into.
pub const Storage = struct {
    bytes: [limits.database_url_bytes_max]u8,
};

pub const Problem = enum {
    too_long,
    /// Not a `postgresql://` or `postgres://` URL.
    not_postgres,
    no_host,
    no_user,
    no_database,
    /// `sslmode` is missing. Every environment names it: `verify-full`, `require` or `disable`.
    no_sslmode,
    unknown_sslmode,
    /// A query parameter other than `sslmode`.
    unknown_parameter,
    /// `sslmode=verify-full` and no `DATABASE_CA_FILE`.
    no_ca_file,
    ca_file_too_long,

    pub fn message(problem: Problem) []const u8 {
        return switch (problem) {
            .too_long => "DATABASE_URL is too long",
            .not_postgres => "DATABASE_URL must be a postgresql:// URL",
            .no_host => "DATABASE_URL has no host",
            .no_user => "DATABASE_URL has no user",
            .no_database => "DATABASE_URL has no database name",
            .no_sslmode => "DATABASE_URL must set sslmode to verify-full, require or disable",
            .unknown_sslmode => "DATABASE_URL's sslmode must be verify-full, require or disable",
            .unknown_parameter => "DATABASE_URL may set only sslmode",
            .no_ca_file => "DATABASE_CA_FILE must be set when DATABASE_URL has sslmode=verify-full",
            .ca_file_too_long => "DATABASE_CA_FILE is too long",
        };
    }
};

/// Which program connects, so `pg_stat_activity` names it.
pub const Program = enum {
    @"wedding-server",
    @"wedding-release",
    wedding,
};

pub const Target = struct {
    config: *const Config,
    program: Program,
    /// Connects to this database on the same server instead of the URL's, as the tests and
    /// `wedding dev-db` do.
    database: ?[]const u8 = null,
    /// Logs in as this role instead of the URL's user, as `wedding query` does.
    login: ?Credentials = null,
};

/// A role and its password, when the server asks for one.
pub const Credentials = struct {
    user: []const u8,
    password: ?[]const u8,
};

/// The options for `target`. On `error.InvalidDatabaseUrl`, `problem` says what is wrong.
pub fn options(
    target: Target,
    storage: *Storage,
    problem: *Problem,
) error{InvalidDatabaseUrl}!Options {
    const url = target.config.database_url;
    if (url.len > storage.bytes.len) return fail(problem, .too_long);
    const uri = std.Uri.parse(url) catch return fail(problem, .not_postgres);
    const postgres = std.mem.eql(u8, uri.scheme, "postgresql") or
        std.mem.eql(u8, uri.scheme, "postgres");
    if (!postgres) return fail(problem, .not_postgres);

    // Each decoded part is no longer than the URL, so they all fit in `storage`.
    var w: std.Io.Writer = .fixed(&storage.bytes);
    const host = try part(&w, uri.host, problem, .no_host);
    const url_user = try part(&w, uri.user, problem, .no_user);
    const url_password = if (uri.password) |found|
        try part(&w, found, problem, .no_user)
    else
        null;
    const user = if (target.login) |login| login.user else url_user;
    const password = if (target.login) |login| login.password else url_password;
    const path = try part(&w, uri.path, problem, .no_database);
    const database = target.database orelse std.mem.trimStart(u8, path, "/");
    if (database.len == 0 or database.len > limits.database_name_bytes_max) {
        return fail(problem, .no_database);
    }
    const query = if (uri.query) |query| try part(&w, query, problem, .no_sslmode) else "";
    const tls = try sslMode(query, target.config.database_ca_file, problem);

    const result: Options = .{
        .connect = connectOptions(host, uri.port, tls),
        .program = target.program,
        .auth = authOptions(.{
            .user = user,
            .password = password,
            .database = database,
            .program = target.program,
        }),
    };
    if (tls == .verify_full) assert(tls.verify_full != null);
    return result;
}

/// Why a connection failed: the error, and for `error.PG` Postgres's message, such as a refused
/// `pg_hba.conf` entry, which `pg.Conn.openAndAuth` drops when it closes the connection.
pub const Refusal = struct {
    err: anyerror,
    message: [limits.database_refusal_bytes_max]u8,
    message_len: u16,

    pub fn format(refusal: *const Refusal, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("{t}", .{refusal.err});
        const message = refusal.message[0..refusal.message_len];
        if (message.len > 0) try w.print(": {s}", .{message});
    }
};

/// One connection, opened, given its socket timeouts and authenticated. On failure `refusal`
/// says why.
pub fn open(
    io: std.Io,
    gpa: std.mem.Allocator,
    connection: Options,
    refusal: *Refusal,
) !pg.Conn {
    return openIn(io, gpa, connection, null, refusal);
}

/// `open`, over TLS that `ca` checks: the server's certificate must chain to `ca`'s bundle,
/// and name the host `ca.requireHost` was given, whatever address the connection goes to. The
/// tunnel to production connects this way. `connection` asks for `.require`, which makes
/// pg.zig set no host check of its own and leave `ca`'s verify mode, store and parameters as
/// they are (`Stream.connect` in `src/stream.zig` at e3e9bed61e), so the check is `ca`'s
/// alone. A certificate the bundle did not sign, or that names another host, fails the TLS
/// handshake, before the login's first byte is sent, with
/// `error.SSLCertificationVerificationError`. `ca` must
/// outlive the connection: pg.zig does not free a context it was handed.
pub fn openVerifiedByCa(
    io: std.Io,
    gpa: std.mem.Allocator,
    connection: Options,
    ca: *const CaContext,
    refusal: *Refusal,
) !pg.Conn {
    assert(connection.connect.tls == .require);
    return openIn(io, gpa, connection, ca.ctx, refusal);
}

fn openIn(
    io: std.Io,
    gpa: std.mem.Allocator,
    connection: Options,
    ssl_ctx: SslCtxPointer,
    refusal: *Refusal,
) !pg.Conn {
    refusal.message_len = 0;
    var parameters = try sessionParameters(gpa, connection.program);
    defer parameters.deinit();
    const opened = if (ssl_ctx) |ctx|
        pg.Conn.openWithContext(io, gpa, connection.connect, ctx)
    else
        pg.Conn.open(io, gpa, connection.connect);
    var conn = opened catch |err| {
        refusal.err = err;
        return err;
    };
    errdefer conn.deinit();
    // Before the login, so a server that stops answering during it cannot hold it. No test
    // holds this order: one would need a server that completes TLS and never answers the
    // login, and a stopped Postgres stops before TLS, where no timeout reaches.
    _ = setSocketTimeouts(&conn, connection.program) catch |err| {
        refusal.err = err;
        return err;
    };
    var auth = connection.auth;
    auth.startup_parameters = parameters;
    conn.auth(auth) catch |err| {
        refusal.err = err;
        if (conn.err) |pg_err| {
            const len = @min(pg_err.message.len, refusal.message.len);
            @memcpy(refusal.message[0..len], pg_err.message[0..len]);
            refusal.message_len = @intCast(len);
        }
        return err;
    };
    assert(conn._state == .idle);
    return conn;
}

/// The server's pool: a connection for each handler thread and the outbox worker, each
/// session with the server's timeouts. Take its connections with `acquire`.
pub fn openPool(io: std.Io, gpa: std.mem.Allocator, connection: Options) !*pg.Pool {
    assert(connection.program == .@"wedding-server");
    var parameters = try sessionParameters(gpa, connection.program);
    // `Pool.init` copies the parameters, as it copies every string it keeps.
    defer parameters.deinit();
    var pool_options = poolOptions(connection);
    pool_options.auth.startup_parameters = parameters;
    return pg.Pool.init(io, gpa, pool_options);
}

/// A connection from the server's pool, with its socket timeouts set. Every caller takes its
/// connections here, never from `pool.acquire`, and gives them back with `pool.release`.
/// Waiting for a free connection ends after `database_acquire_timeout_ms_max`.
pub fn acquire(pool: *pg.Pool) !*pg.Conn {
    const conn = try pool.acquire();
    errdefer pool.release(conn);
    // `Pool.release` keeps only an idle connection, and a new one is idle after its login.
    assert(conn._state == .idle);
    _ = try setSocketTimeouts(conn, .@"wedding-server");
    return conn;
}

/// Whether the database answers a query, for `/healthz`. A connection it finds broken is closed
/// when released, and the next one is opened anew.
pub fn ping(pool: *pg.Pool) !void {
    const conn = try acquire(pool);
    defer pool.release(conn);
    _ = conn.exec("select 1", .{}) catch |err| {
        rollback(conn, err);
        return err;
    };
}

fn poolOptions(connection: Options) pg.Pool.Opts {
    return .{
        .size = limits.database_connections_max,
        .auth = connection.auth,
        .connect = connection.connect,
        .timeout = limits.database_acquire_timeout_ms_max,
        .connect_on_init_count = limits.database_connections_opened_at_start,
    };
}

/// Settings Postgres applies to each session, sent when it starts. Every program's session
/// ends once its client has vanished without a close, as behind a network that drops every
/// packet, within `database_vanished_client_ms_max`, or that and one
/// `database_connection_check_ms` while a statement runs, so no lock it held, an advisory
/// lock included, outlasts it. That bounds each session, not a chain of them: two
/// `wedding-release migrate` runs from one dead host, the second waiting on the first's lock,
/// let it go after about two minutes, since the second is granted the lock when the first
/// ends and its answer starts a fresh `tcp_user_timeout`. The worker only tries its lock, so
/// it is never such a waiter. Any role may set these at a session's start (their context is
/// `user`), and a value Postgres refuses fails the login with its message. Over a Unix socket
/// Postgres ignores them, and on macOS it takes `tcp_user_timeout` without an error and
/// cannot apply it, so the bound is Linux's, where production's Postgres runs.
///
/// The server's sessions also end a slow statement, a lock wait or a forgotten transaction
/// with an error, so no handler waits on one. `wedding-release` and `wedding` set none of
/// those, so a migration waits for the server's short transactions rather than failing half a
/// deploy, and the operator commands run attended. Their socket timeout still ends a
/// statement, or a wait for another migrator's lock, on which the server sends nothing for
/// `database_command_socket_timeout_ms_max`.
fn sessionParameters(gpa: std.mem.Allocator, program: Program) !std.StringHashMap([]const u8) {
    var parameters: std.StringHashMap([]const u8) = .init(gpa);
    errdefer parameters.deinit();
    try parameters.ensureTotalCapacity(8);
    const ms = "{d}ms";
    const print = std.fmt.comptimePrint;
    const s = "{d}s";
    parameters.putAssumeCapacity(
        "tcp_keepalives_idle",
        print(s, .{limits.database_keepalive_idle_seconds}),
    );
    parameters.putAssumeCapacity(
        "tcp_keepalives_interval",
        print(s, .{limits.database_keepalive_interval_seconds}),
    );
    parameters.putAssumeCapacity(
        "tcp_keepalives_count",
        print("{d}", .{limits.database_keepalive_probes_max}),
    );
    parameters.putAssumeCapacity(
        "tcp_user_timeout",
        print(ms, .{limits.database_vanished_client_ms_max}),
    );
    parameters.putAssumeCapacity(
        "client_connection_check_interval",
        print(ms, .{limits.database_connection_check_ms}),
    );
    switch (program) {
        .@"wedding-release", .wedding => return parameters,
        .@"wedding-server" => {},
    }
    const statement_ms = limits.database_statement_timeout_ms_max;
    parameters.putAssumeCapacity("statement_timeout", print(ms, .{statement_ms}));
    parameters.putAssumeCapacity("lock_timeout", print(ms, .{limits.database_lock_timeout_ms_max}));
    parameters.putAssumeCapacity(
        "idle_in_transaction_session_timeout",
        print(ms, .{limits.database_idle_in_transaction_ms_max}),
    );
    return parameters;
}

pub const SocketTimeout = enum { set, none };

/// Bounds every read and write on `conn`'s socket from now on: a read or write that blocks
/// longer fails. The error path calls `rollback`, which sends nothing on it and marks it
/// failed, and a pool closes it when it is released instead of handing it out again. pg.zig
/// sets no socket timeout itself; `AuthOpts.timeout` and `QueryOpts.timeout` do nothing at
/// e3e9bed61e, where `Reader.startFlow` has the `setsockopt` commented out.
///
/// It reaches into pg.zig's `Conn._stream`, a `TLSStream` when pg.zig is built with OpenSSL:
/// `_stream.ssl` and `_stream.stream.socket.handle`, as they are at e3e9bed61e. It covers what
/// happens on the connection after it is set. It cannot cover the TCP connect, the SSLRequest
/// or the TLS handshake, which `Conn.open` runs before returning, nor the login of a
/// connection the pool opens inside `acquire`.
///
/// Only a TLS connection gets one. On TLS, reads and writes are OpenSSL's own syscalls, and a
/// timeout fails them with `SSLReadFailed` or `SSLWriteFailed`. Without TLS they go through
/// `std.Io`, which takes the EAGAIN a timeout returns for a programmer's bug: it panics in a
/// Debug build and returns `error.Unexpected` in ReleaseSafe. So `sslmode=disable` gets none.
pub fn setSocketTimeouts(conn: *pg.Conn, program: Program) !SocketTimeout {
    comptime assert(@hasField(@TypeOf(conn._stream), "ssl"));
    if (conn._stream.ssl == null) return .none;
    const ms: u32 = switch (program) {
        .@"wedding-server" => limits.database_socket_timeout_ms_max,
        .@"wedding-release", .wedding => limits.database_command_socket_timeout_ms_max,
    };
    const timeout: std.posix.timeval = .{
        .sec = @intCast(ms / std.time.ms_per_s),
        .usec = @intCast((ms % std.time.ms_per_s) * std.time.us_per_ms),
    };
    const handle = conn._stream.stream.socket.handle;
    const bytes = std.mem.asBytes(&timeout);
    try std.posix.setsockopt(handle, std.posix.SOL.SOCKET, std.posix.SO.RCVTIMEO, bytes);
    try std.posix.setsockopt(handle, std.posix.SOL.SOCKET, std.posix.SO.SNDTIMEO, bytes);
    return .set;
}

/// Runs `body` with `args` in a transaction on `conn`, and commits it. When `body` or the
/// commit fails, it ends the transaction with `rollback`, given that error, and returns it.
///
/// It begins only on an idle connection, and returns `error.ConnectionNotIdle` on any other.
/// pg.zig's `Conn.begin` sets the state to `.transaction` before it sends `begin`, whatever
/// the state was, so it would erase the mark of a connection that failed and run on it.
pub fn transaction(
    conn: *pg.Conn,
    comptime body: anytype,
    args: anytype,
) anyerror!@typeInfo(@typeInfo(@TypeOf(body)).@"fn".return_type.?).error_union.payload {
    if (conn._state != .idle) return error.ConnectionNotIdle;
    try conn.begin();
    const result = @call(.auto, body, args) catch |err| {
        rollback(conn, err);
        return err;
    };
    conn.commit() catch |err| {
        rollback(conn, err);
        return err;
    };
    return result;
}

/// `transaction`, begun read only: a page load runs its `.read` loaders in one, so an apply on
/// it fails with Postgres's `25006` the first time the route runs.
pub fn readTransaction(
    conn: *pg.Conn,
    comptime body: anytype,
    args: anytype,
) anyerror!@typeInfo(@typeInfo(@TypeOf(body)).@"fn".return_type.?).error_union.payload {
    const Payload = @typeInfo(@typeInfo(@TypeOf(body)).@"fn".return_type.?).error_union.payload;
    const ReadOnly = struct {
        fn run(read_conn: *pg.Conn, body_args: @TypeOf(args)) anyerror!Payload {
            _ = try read_conn.exec("set transaction read only", .{});
            return @call(.auto, body, body_args);
        }
    };
    return transaction(conn, ReadOnly.run, .{ conn, args });
}

/// Ends what is open on `conn` after `cause`, the error that stopped it, or after nothing when
/// `cause` is null. Every caller ends a transaction this way, never with `conn.rollback()`,
/// and every caller that keeps a connection after a statement failed outside a transaction
/// calls it too.
///
/// A cause of null or `error.PG` leaves the connection in step with the server: pg.zig read a
/// server error to the ReadyForQuery after it. Then it rolls back a transaction that is open
/// or failed, and does nothing on an idle connection.
///
/// After any other cause it sends nothing and marks the connection failed, whatever its state,
/// and a pool closes it when it is released. After a socket timeout or a failed write the
/// server's answer may still come, and `Conn.rollback`, which runs in any state, would read it
/// as its own, wait a full socket timeout for it, and leave the connection out of step. pg.zig
/// does not always mark the connection failed itself: a read that fails in `peekForError`,
/// partway into the first message of a result, leaves it idle or in its transaction. An error
/// of our own, such as `error.TooManyRows`, closes a connection that was still in step, which
/// costs a reconnect. `error.StoredRowInvalid` is the exception: see below.
///
/// A server error of severity FATAL or PANIC, such as an administrator ending the session,
/// comes with the server closing the connection, so after one it too sends nothing and marks
/// the connection failed.
pub fn rollback(conn: *pg.Conn, cause: ?anyerror) void {
    const in_step = if (cause) |found| switch (found) {
        error.PG => !sessionEnded(conn),
        // A loader returns it after `finish` read its query to the end, which leaves the
        // connection in step unless the read failed. `finish` only logs that, so the state
        // tells: in step, it is rolled back and stays usable; otherwise it is out of step.
        // `apply` returns either after a statement that completed and changed no row, which
        // leaves the connection in step too.
        error.StoredRowInvalid, error.NoRowChanged => usable(conn),
        else => false,
    } else true;
    if (!in_step) {
        conn._state = .fail;
        return;
    }
    switch (conn._state) {
        .idle => return,
        .transaction, .fail => {},
        // A server error partway through the rows leaves the rest of them unread.
        .query => {
            conn._state = .fail;
            return;
        },
    }
    conn.rollback() catch |err| {
        // pg.zig marks the connection failed, so a pool closes it.
        std.log.err("database: rollback failed: {t}", .{err});
    };
}

/// Whether the server error `conn` holds ended the session, closing the connection. The `V`
/// field, pg.zig's `severity2`, is never translated; the `S` field, `severity`, is in the
/// server's language, and only a server before 9.6, which sends no `V`, needs it.
fn sessionEnded(conn: *const pg.Conn) bool {
    const server_error = conn.err orelse return false;
    const severity = server_error.severity2 orelse server_error.severity;
    return std.mem.eql(u8, severity, "FATAL") or std.mem.eql(u8, severity, "PANIC");
}

/// Whether `conn` can run another statement: it is in step with the server and not inside
/// a failed transaction. A caller that finds it cannot says what failed and closes it.
pub fn usable(conn: *const pg.Conn) bool {
    return conn._state == .idle or conn._state == .transaction;
}

/// Ends a query, reading any rows left, so the connection can run the next one. `Result.deinit`
/// alone leaves them unread when a loader stops part-way, on an error such as
/// `error.OutOfMemory`, and the connection then refuses every query with `ConnectionBusy`.
pub fn finish(result: *pg.Result) void {
    result.drain() catch |err| {
        // The connection cannot run another query. A pool closes it when it comes back.
        std.log.warn("database: cannot read the rest of a query: {t}", .{err});
    };
    result.deinit();
}

fn connectOptions(host: []const u8, port: ?u16, tls: pg.Conn.Opts.TLS) pg.Conn.Opts {
    return .{
        .host = host,
        .port = port orelse 5432,
        .write_buffer = limits.database_write_buffer_bytes,
        .read_buffer = limits.database_read_buffer_bytes,
        .result_state_size = limits.database_query_columns_max,
        .tls = tls,
        // pg.zig's pool fills this in from `host`.
        ._hostz = null,
        .keepalive = true,
        .keepalive_idle = limits.database_keepalive_idle_seconds,
        .keepalive_interval = limits.database_keepalive_interval_seconds,
        .keepalive_count = limits.database_keepalive_probes_max,
    };
}

const Login = struct {
    user: []const u8,
    password: ?[]const u8,
    database: []const u8,
    program: Program,
    /// Whether a server that asks for no password is refused.
    password_required: bool = false,
};

fn authOptions(login: Login) pg.Conn.AuthOpts {
    return .{
        .username = login.user,
        .password = login.password,
        .database = login.database,
        .timeout = limits.database_login_timeout_ms_max,
        .application_name = @tagName(login.program),
        .startup_parameters = null,
        // RDS asks for SCRAM, and the development cluster trusts local TLS connections. A
        // server that asks for the password in the clear, or as MD5, is refused.
        .auth_methods = .{
            .none = !login.password_required,
            .password = false,
            .md5 = false,
            .scram_sha_256 = true,
        },
        .max_scram_iterations = limits.database_scram_iterations_max,
    };
}

fn part(
    w: *std.Io.Writer,
    component: ?std.Uri.Component,
    problem: *Problem,
    missing: Problem,
) error{InvalidDatabaseUrl}![]const u8 {
    const found = component orelse return fail(problem, missing);
    const start = w.end;
    // Decoding never lengthens a part, and the parts together are shorter than the URL.
    found.formatRaw(w) catch return fail(problem, .too_long);
    const decoded = w.buffered()[start..];
    if (decoded.len == 0) return fail(problem, missing);
    return decoded;
}

fn sslMode(
    query: []const u8,
    ca_file: ?[]const u8,
    problem: *Problem,
) error{InvalidDatabaseUrl}!pg.Conn.Opts.TLS {
    var mode: ?[]const u8 = null;
    var parameters = std.mem.splitScalar(u8, query, '&');
    // Each parameter takes at least one byte of the query.
    for (0..query.len + 1) |_| {
        const parameter = parameters.next() orelse break;
        if (parameter.len == 0) continue;
        const prefix = "sslmode=";
        if (!std.mem.startsWith(u8, parameter, prefix)) return fail(problem, .unknown_parameter);
        mode = parameter[prefix.len..];
    }
    // The query is decoded, so `verify%2Dfull` is `verify-full` here, the one place that decides.
    const found = mode orelse return fail(problem, .no_sslmode);
    if (std.mem.eql(u8, found, "verify-full")) {
        const path = ca_file orelse return fail(problem, .no_ca_file);
        // pg.zig copies the path into a buffer of `max_path_bytes` without checking.
        if (path.len == 0) return fail(problem, .no_ca_file);
        if (path.len > limits.database_ca_file_bytes_max) return fail(problem, .ca_file_too_long);
        return .{ .verify_full = path };
    }
    if (std.mem.eql(u8, found, "require")) return .require;
    if (std.mem.eql(u8, found, "disable")) return .off;
    return fail(problem, .unknown_sslmode);
}

fn fail(problem: *Problem, found: Problem) error{InvalidDatabaseUrl} {
    problem.* = found;
    return error.InvalidDatabaseUrl;
}

/// Where a connection goes that no `DATABASE_URL` names, as the tunnel's does: a TLS
/// connection that `openVerifiedByCa` checks.
pub const Direct = struct {
    host: []const u8,
    port: u16,
    database: []const u8,
    login: Credentials,
    program: Program,
};

/// The options for `direct`. Its strings must outlive them.
pub fn directOptions(direct: Direct) Options {
    assert(direct.database.len > 0 and direct.database.len <= limits.database_name_bytes_max);
    return .{
        .connect = connectOptions(direct.host, direct.port, .require),
        .program = direct.program,
        .auth = authOptions(.{
            .user = direct.login.user,
            .password = direct.login.password,
            .database = direct.database,
            .program = direct.program,
            // RDS always asks for SCRAM; a server on the far end that asks for nothing is not it.
            .password_required = true,
        }),
    };
}

/// pg.zig's pointer to an OpenSSL `SSL_CTX`, the type `Conn.openWithContext` takes, so the
/// declarations below hand it the same type its own translation of `openssl/ssl.h` has.
const SslCtxPointer = @typeInfo(@TypeOf(pg.Conn.openWithContext)).@"fn".param_types[3].?;
const SslMethod = opaque {};

// The OpenSSL calls `CaContext` makes, in the `libssl` pg.zig links.
// `SSL_CTX_set_min_proto_version` and `SSL_CTX_set_mode` are macros over `SSL_CTX_ctrl`, with
// these values from OpenSSL 3's `ssl.h` and `prov_ssl.h`.
extern "ssl" fn TLS_client_method() ?*const SslMethod;
extern "ssl" fn SSL_CTX_new(method: ?*const SslMethod) SslCtxPointer;
extern "ssl" fn SSL_CTX_free(ctx: SslCtxPointer) void;
extern "ssl" fn SSL_CTX_ctrl(
    ctx: SslCtxPointer,
    cmd: c_int,
    larg: c_long,
    parg: ?*anyopaque,
) c_long;
extern "ssl" fn SSL_CTX_load_verify_locations(
    ctx: SslCtxPointer,
    ca_file: ?[*:0]const u8,
    ca_path: ?[*:0]const u8,
) c_int;
extern "ssl" fn SSL_CTX_set_verify(
    ctx: SslCtxPointer,
    mode: c_int,
    callback: ?*const anyopaque,
) void;
const ssl_ctrl_mode = 33;
const ssl_ctrl_set_min_proto_version = 123;
const ssl_mode_auto_retry = 0x4;
const tls1_2_version = 0x0303;
const ssl_verify_peer = 0x1;

/// A TLS client context that trusts the certificate authorities in one bundle, and, once
/// `requireHost` names one, checks the certificate's host name against that name rather than
/// the address the connection goes to. pg.zig has no such mode, since its `verify_full` checks
/// the host it connects to, and a tunnel's local address is never the name on the database's
/// certificate. So through the tunnel the check is libpq's `verify-full` with `hostaddr`: a
/// server that is not the database, such as another program on the tunnel's port, a
/// development cluster or another RDS instance, fails the handshake. It takes TLS 1.2 or later
/// and retries reads as pg.zig's own contexts do.
pub const CaContext = struct {
    ctx: SslCtxPointer,

    pub const Error = error{ TlsContextFailed, CaFileUnreadable, CaFileTooLong };

    /// Loads the bundle at `ca_file`. A file that is missing, unreadable or holds no
    /// certificate is refused with `error.CaFileUnreadable`.
    pub fn init(ca_file: []const u8) Error!CaContext {
        var path: [limits.database_ca_file_bytes_max + 1]u8 = undefined;
        if (ca_file.len == 0 or ca_file.len > limits.database_ca_file_bytes_max) {
            return error.CaFileTooLong;
        }
        @memcpy(path[0..ca_file.len], ca_file);
        path[ca_file.len] = 0;
        const ctx = SSL_CTX_new(TLS_client_method() orelse return error.TlsContextFailed) orelse
            return error.TlsContextFailed;
        errdefer SSL_CTX_free(ctx);
        if (SSL_CTX_ctrl(ctx, ssl_ctrl_set_min_proto_version, tls1_2_version, null) != 1) {
            return error.TlsContextFailed;
        }
        // Returns the new mode, which holds the bit just set.
        _ = SSL_CTX_ctrl(ctx, ssl_ctrl_mode, ssl_mode_auto_retry, null);
        const ca_path: [*:0]const u8 = path[0..ca_file.len :0];
        if (SSL_CTX_load_verify_locations(ctx, ca_path, null) != 1) {
            return error.CaFileUnreadable;
        }
        SSL_CTX_set_verify(ctx, ssl_verify_peer, null);
        return .{ .ctx = ctx };
    }

    /// Has every handshake on this context also require that the certificate name `host`, a
    /// name or a wildcard matching a whole label of it, as libpq's `verify-full` does, whatever
    /// address the connection goes to: through the tunnel, the RDS endpoint's name that
    /// Parameter Store holds. So a certificate the bundle signed for another RDS instance is
    /// refused too.
    pub fn requireHost(ca: *CaContext, host: []const u8) error{TlsContextFailed}!void {
        assert(host.len > 0);
        const param = SSL_CTX_get0_param(ca.ctx) orelse return error.TlsContextFailed;
        X509_VERIFY_PARAM_set_hostflags(param, x509_check_flag_no_partial_wildcards);
        if (X509_VERIFY_PARAM_set1_host(param, host.ptr, host.len) != 1) {
            return error.TlsContextFailed;
        }
    }

    pub fn deinit(ca: *CaContext) void {
        SSL_CTX_free(ca.ctx);
        ca.* = undefined;
    }
};

const X509VerifyParam = opaque {};
extern "ssl" fn SSL_CTX_get0_param(ctx: SslCtxPointer) ?*X509VerifyParam;
extern "crypto" fn X509_VERIFY_PARAM_set1_host(
    param: *X509VerifyParam,
    name: [*]const u8,
    name_len: usize,
) c_int;
extern "crypto" fn X509_VERIFY_PARAM_set_hostflags(param: *X509VerifyParam, flags: c_uint) void;
const x509_check_flag_no_partial_wildcards = 0x4;

fn testConfig(database_url: []const u8, ca_file: ?[]const u8) Config {
    return .{
        .database_url = database_url,
        .database_ca_file = ca_file,
        .base_url = "http://localhost:8080",
        .secret_key_hex = "",
        .listen_port = 8080,
        .mailer = .log,
        .resend_api_key = null,
        .email_from = null,
        .email_daily_cap = 100,
        .cookie_secure = false,
    };
}

test "a verify-full URL verifies against the CA file and logs in as its user" {
    const config = testConfig(
        "postgresql://wedding@localhost:54329/wedding?sslmode=verify-full",
        ".dev/postgres/ca.crt",
    );
    var storage: Storage = undefined;
    var problem: Problem = undefined;
    const found = try options(.{ .config = &config, .program = .wedding }, &storage, &problem);
    try std.testing.expectEqualStrings("localhost", found.connect.host.?);
    try std.testing.expectEqual(54329, found.connect.port.?);
    try std.testing.expectEqualStrings(".dev/postgres/ca.crt", found.connect.tls.verify_full.?);
    try std.testing.expectEqualStrings("wedding", found.auth.username);
    try std.testing.expectEqual(null, found.auth.password);
    try std.testing.expectEqualStrings("wedding", found.auth.database.?);
    try std.testing.expectEqualStrings("wedding", found.auth.application_name.?);
}

test "a password is decoded, the port defaults to 5432, and the database can be replaced" {
    const config = testConfig("postgres://app:p%40ss@db.example.com/prod?sslmode=require", null);
    var storage: Storage = undefined;
    var problem: Problem = undefined;
    const found = try options(.{
        .config = &config,
        .program = .@"wedding-server",
        .database = "wedding_test",
    }, &storage, &problem);
    try std.testing.expectEqualStrings("p@ss", found.auth.password.?);
    try std.testing.expectEqual(5432, found.connect.port.?);
    try std.testing.expectEqual(.require, found.connect.tls);
    try std.testing.expectEqualStrings("wedding_test", found.auth.database.?);
}

test "verify-full needs a CA file whose path fits, however sslmode is spelled" {
    const too_long: [limits.database_ca_file_bytes_max + 1]u8 = @splat('a');
    const cases = [_]struct { url: []const u8, ca_file: ?[]const u8, problem: ?Problem }{
        .{ .url = "?sslmode=verify-full", .ca_file = null, .problem = .no_ca_file },
        // Percent-encoded, the mode is the same one once decoded.
        .{ .url = "?sslmode=verify%2Dfull", .ca_file = null, .problem = .no_ca_file },
        .{ .url = "?sslmode=verify-full", .ca_file = "", .problem = .no_ca_file },
        .{ .url = "?sslmode=verify-full", .ca_file = &too_long, .problem = .ca_file_too_long },
        .{ .url = "?sslmode=verify-full", .ca_file = too_long[1..], .problem = null },
    };
    for (cases) |case| {
        var url_buffer: [128]u8 = undefined;
        const base = "postgresql://wedding@localhost/wedding";
        const url = try std.fmt.bufPrint(&url_buffer, base ++ "{s}", .{case.url});
        const config = testConfig(url, case.ca_file);
        var storage: Storage = undefined;
        var problem: Problem = undefined;
        const target: Target = .{ .config = &config, .program = .wedding };
        const found = options(target, &storage, &problem);
        if (case.problem) |expected| {
            try std.testing.expectError(error.InvalidDatabaseUrl, found);
            try std.testing.expectEqual(expected, problem);
        } else {
            const path = (try found).connect.tls.verify_full.?;
            try std.testing.expectEqual(limits.database_ca_file_bytes_max, path.len);
        }
    }
}

test "a URL without sslmode, with another parameter or of another scheme is refused" {
    const cases = [_]struct { url: []const u8, problem: Problem }{
        .{ .url = "postgresql://wedding@localhost/wedding", .problem = .no_sslmode },
        .{
            .url = "postgresql://wedding@localhost/wedding?sslmode=prefer",
            .problem = .unknown_sslmode,
        },
        .{
            .url = "postgresql://wedding@localhost/wedding?sslmode=disable&timeout=1",
            .problem = .unknown_parameter,
        },
        .{ .url = "mysql://wedding@localhost/wedding?sslmode=disable", .problem = .not_postgres },
        .{ .url = "postgresql://wedding@localhost/?sslmode=disable", .problem = .no_database },
        .{ .url = "postgresql://localhost/wedding?sslmode=disable", .problem = .no_user },
    };
    for (cases) |case| {
        const config = testConfig(case.url, null);
        var storage: Storage = undefined;
        var problem: Problem = undefined;
        const target: Target = .{ .config = &config, .program = .wedding };
        try std.testing.expectError(error.InvalidDatabaseUrl, options(target, &storage, &problem));
        try std.testing.expectEqual(case.problem, problem);
    }
}
