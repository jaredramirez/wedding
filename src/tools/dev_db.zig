//! `wedding dev-db [stop | reset]`: the development database, a Postgres cluster in
//! `.dev/postgres/`, which git ignores. It runs with TLS on and its own certificate authority,
//! and accepts no connection without TLS, as RDS is run in production.
//!
//! - `wedding dev-db` creates the cluster when there is none, starts it on the port in
//!   `DATABASE_URL`, creates the URL's database when it is missing, and applies pending
//!   migrations. A database it created is seeded: `sample/guests.csv` goes through the import
//!   plan and `db/apply.zig`, and its first round opens at the start of today.
//! - `wedding dev-db stop` stops the cluster.
//! - `wedding dev-db reset` stops it, deletes `.dev/postgres/` and starts again from nothing.
//!
//! Every path is relative to the directory it runs in, and the port comes from `DATABASE_URL`,
//! so a second checkout runs its own cluster beside this one. The authority's key never leaves
//! `.dev/postgres/`, and the server's certificate covers `localhost` and nothing else.

const std = @import("std");
const assert = std.debug.assert;
const pg = @import("pg");
const core = @import("core");
const db = @import("db");
const config_module = @import("config");

const limits = core.limits;
const Timestamp = core.time.Timestamp;

const usage =
    \\usage: wedding dev-db [stop | reset]
    \\
    \\  wedding dev-db         start the cluster, creating and seeding it if needed
    \\  wedding dev-db stop    stop it
    \\  wedding dev-db reset   stop it, delete .dev/postgres/ and start again from nothing
    \\
;

const cluster_path = ".dev/postgres";
const data_path = ".dev/postgres/data";
/// Written as the last step of creating the cluster, so a cluster without it is incomplete.
const complete_path = ".dev/postgres/complete";
const log_path = ".dev/postgres/postgres.log";
const ca_key_path = ".dev/postgres/ca.key";
const ca_cert_path = ".dev/postgres/ca.crt";
// Postgres reads these relative to its data directory.
const server_key_name = "server.key";
const server_cert_name = "server.crt";
const sample_path = "sample/guests.csv";
/// The one host name the server's certificate covers.
const host_name = "localhost";

const postgresql_conf =
    \\# Written by `wedding dev-db`. The port comes from DATABASE_URL each time it starts.
    \\listen_addresses = 'localhost'
    \\unix_socket_directories = ''
    \\ssl = on
    \\ssl_cert_file = 'server.crt'
    \\ssl_key_file = 'server.key'
    \\ssl_min_protocol_version = 'TLSv1.2'
    \\max_connections = 50
    \\timezone = 'UTC'
    \\log_timezone = 'UTC'
    \\# A crash may lose the last commits of a development database, and nothing more.
    \\synchronous_commit = off
    \\
;
// Every connection needs TLS: there is no `host` or `hostnossl` line.
const pg_hba_conf =
    \\# Written by `wedding dev-db`. Only TLS connections from this machine get in.
    \\# TYPE  DATABASE  USER  ADDRESS       METHOD
    \\hostssl all       all   127.0.0.1/32  trust
    \\hostssl all       all   ::1/128       trust
    \\
;

pub const Context = struct {
    io: std.Io,
    w: *std.Io.Writer,
    environ_map: *const std.process.Environ.Map,
};

/// The memory seeding takes, all of it taken before the command starts.
pub const Buffers = struct {
    /// The sample list as read, one byte longer than the longest allowed, to tell it is.
    file: []u8,
    /// The list's fields, decoded. A field is never longer than its bytes in the file.
    text: []u8,
    rows: []core.csv.GuestRow,
    /// The names the import loads.
    scratch: []u8,
    seed: *SeedBuffers,

    pub fn init(gpa: std.mem.Allocator) !Buffers {
        const file = try gpa.alloc(u8, limits.csv_file_bytes_max + 1);
        errdefer gpa.free(file);
        const text = try gpa.alloc(u8, limits.csv_file_bytes_max);
        errdefer gpa.free(text);
        const rows = try gpa.alloc(core.csv.GuestRow, limits.csv_rows_max);
        errdefer gpa.free(rows);
        const scratch = try gpa.alloc(u8, db.load.import_scratch_bytes_max);
        errdefer gpa.free(scratch);
        const seed_buffers = try gpa.create(SeedBuffers);
        return .{
            .file = file,
            .text = text,
            .rows = rows,
            .scratch = scratch,
            .seed = seed_buffers,
        };
    }

    pub fn deinit(buffers: *Buffers, gpa: std.mem.Allocator) void {
        gpa.destroy(buffers.seed);
        gpa.free(buffers.scratch);
        gpa.free(buffers.rows);
        gpa.free(buffers.text);
        gpa.free(buffers.file);
    }
};

const Command = enum { start, stop, reset };

/// `gpa` is pg.zig's, for the buffers of each connection it opens. `scratch` holds
/// `buffers.scratch`, for the names the import loads.
pub fn run(
    gpa: std.mem.Allocator,
    scratch: std.mem.Allocator,
    context: Context,
    buffers: *Buffers,
    args: []const [:0]const u8,
) !bool {
    const command: Command = if (args.len == 0) .start else if (args.len == 1)
        std.meta.stringToEnum(Command, args[0]) orelse .start
    else
        .start;
    const known = args.len == 0 or (args.len == 1 and command != .start);
    if (!known) {
        try context.w.writeAll(usage);
        return false;
    }
    var problem: config_module.Problem = undefined;
    const config = config_module.parse(context.environ_map, &problem) catch {
        try context.w.print("dev-db: {s} {s}\n", .{ problem.variable, problem.reason });
        return false;
    };
    var storage: db.connect.Storage = undefined;
    const target = try checkTarget(context, &config, &storage) orelse return false;
    const session: Session = .{ .context = context, .target = target };
    return switch (command) {
        .start => start(gpa, scratch, session, buffers),
        .stop => stop(gpa, session),
        .reset => reset(gpa, scratch, session, buffers),
    };
}

/// What each step needs to reach the cluster, besides the allocators it is passed.
const Session = struct {
    context: Context,
    target: Target,
};

/// Where `DATABASE_URL` points, once it is checked to point at a cluster this can run.
const Target = struct {
    options: db.connect.Options,
    port: u16,
    database: []const u8,
};

fn checkTarget(
    context: Context,
    config: *const config_module.Config,
    storage: *db.connect.Storage,
) !?Target {
    var problem: db.connect.Problem = undefined;
    const target: db.connect.Target = .{ .config = config, .program = .wedding };
    const options = db.connect.options(target, storage, &problem) catch {
        try context.w.print("dev-db: {s}\n", .{problem.message()});
        return null;
    };
    if (!std.mem.eql(u8, options.connect.host.?, host_name)) {
        try context.w.writeAll("dev-db: DATABASE_URL must connect to localhost, the one host " ++
            "name the development certificate covers\n");
        return null;
    }
    if (options.connect.tls == .verify_full and !try isClusterCa(context, config)) {
        try context.w.print("dev-db: DATABASE_CA_FILE must be {s}, which dev-db writes, or " ++
            "its absolute path\n", .{ca_cert_path});
        return null;
    }
    const database = options.auth.database.?;
    for (database) |c| {
        if (std.ascii.isLower(c) or std.ascii.isDigit(c) or c == '_') continue;
        try context.w.writeAll("dev-db: the database's name in DATABASE_URL may hold only " ++
            "lowercase letters, digits and underscores\n");
        return null;
    }
    return .{ .options = options, .port = options.connect.port.?, .database = database };
}

/// Whether `DATABASE_CA_FILE` names the authority this cluster's certificate comes from.
fn isClusterCa(context: Context, config: *const config_module.Config) !bool {
    const ca_file = config.database_ca_file.?;
    if (std.mem.eql(u8, ca_file, ca_cert_path)) return true;
    var cwd_buffer: [limits.database_ca_file_bytes_max]u8 = undefined;
    const cwd_len = try std.process.currentPath(context.io, &cwd_buffer);
    const cwd = cwd_buffer[0..cwd_len];
    if (!std.mem.startsWith(u8, ca_file, cwd)) return false;
    const rest = ca_file[cwd.len..];
    return rest.len == ca_cert_path.len + 1 and rest[0] == '/' and
        std.mem.eql(u8, rest[1..], ca_cert_path);
}

fn start(
    gpa: std.mem.Allocator,
    scratch: std.mem.Allocator,
    session: Session,
    buffers: *Buffers,
) !bool {
    const context = session.context;
    const target = session.target;
    if (!exists(context.io, complete_path)) {
        if (!try removeIncomplete(context)) return false;
        try createCluster(context, target.options.auth.username);
    }
    switch (try running(gpa, session)) {
        .this_cluster => try context.w.print(
            "dev-db: the cluster in {s} is already running\n",
            .{cluster_path},
        ),
        .another_server => return false,
        .nothing => {
            var port_buffer: [16]u8 = undefined;
            const port_option = try std.fmt.bufPrint(&port_buffer, "-p {d}", .{target.port});
            runProgram(context, &.{
                "pg_ctl", "start",     "--pgdata", data_path,   "--log",     log_path,
                "--wait", "--timeout", "60",       "--options", port_option,
            }) catch |err| {
                try context.w.print("dev-db: see {s}. If it says postmaster.pid exists and no " ++
                    "Postgres runs from {s}, delete {s}/postmaster.pid\n", .{
                    log_path,
                    data_path,
                    data_path,
                });
                return err;
            };
        },
    }
    const created = try ensureDatabase(gpa, session);
    var conn = try openConnection(gpa, session, target.database);
    defer conn.deinit();
    const now = currentTime(context.io);
    _ = try db.migrate.migrate(&conn, now, context.w);
    if (created) try seed(context, &conn, scratch, buffers, now);
    try context.w.print("dev-db: running on {s}:{d} with TLS; database {s}\n", .{
        host_name,
        target.port,
        target.database,
    });
    return true;
}

/// Deletes what an interrupted `createCluster` left, which has no completion mark. Postgres has
/// never run from it, since `start` runs it only once the mark is written, unless an older
/// `dev-db` made it: then its `postmaster.pid` says it may run, and this leaves it alone.
fn removeIncomplete(context: Context) !bool {
    if (!exists(context.io, cluster_path)) return true;
    if (exists(context.io, data_path ++ "/postmaster.pid")) {
        try context.w.print("dev-db: {s} holds a cluster with no completion mark that may be " ++
            "running. Stop it with pg_ctl stop --pgdata {s}, then run wedding dev-db reset\n", .{
            cluster_path,
            data_path,
        });
        return false;
    }
    try std.Io.Dir.cwd().deleteTree(context.io, cluster_path);
    try context.w.print("dev-db: deleted the incomplete cluster in {s}\n", .{cluster_path});
    return true;
}

fn stop(gpa: std.mem.Allocator, session: Session) !bool {
    const context = session.context;
    if (!exists(context.io, complete_path)) {
        try context.w.writeAll("dev-db: there is no cluster to stop\n");
        return true;
    }
    switch (try running(gpa, session)) {
        .nothing => {
            try context.w.print("dev-db: the cluster is not running on {s}:{d}\n", .{
                host_name,
                session.target.port,
            });
            return true;
        },
        .another_server => return false,
        // The cluster answered, so its `postmaster.pid` is the one it wrote when it started, and
        // the process pg_ctl signals is its postmaster.
        .this_cluster => {},
    }
    const stop_argv = [_][]const u8{ "pg_ctl", "stop", "--pgdata", data_path, "--mode", "fast" };
    try runProgram(context, &stop_argv);
    try context.w.writeAll("dev-db: stopped\n");
    return true;
}

fn reset(
    gpa: std.mem.Allocator,
    scratch: std.mem.Allocator,
    session: Session,
    buffers: *Buffers,
) !bool {
    if (!try stop(gpa, session)) return false;
    const context = session.context;
    // A cluster with no completion mark, which `stop` leaves alone, may still run, and so may
    // one started on a port the URL no longer names, where nothing answers.
    if (exists(context.io, data_path ++ "/postmaster.pid")) switch (try running(gpa, session)) {
        .nothing => {
            try context.w.print("dev-db: {s}/postmaster.pid exists and nothing answers on " ++
                "{s}:{d}, so the cluster may run on another port. Stop it with pg_ctl stop " ++
                "--pgdata {s}, or delete the file if no Postgres runs from there, then run " ++
                "wedding dev-db reset again\n", .{
                data_path,
                host_name,
                session.target.port,
                data_path,
            });
            return false;
        },
        .another_server => return false,
        .this_cluster => {
            try context.w.print("dev-db: the cluster in {s} runs. Stop it with pg_ctl stop " ++
                "--pgdata {s}, then run wedding dev-db reset again\n", .{
                cluster_path,
                data_path,
            });
            return false;
        },
    };
    try std.Io.Dir.cwd().deleteTree(context.io, cluster_path);
    try context.w.print("dev-db: deleted {s}\n", .{cluster_path});
    return start(gpa, scratch, session, buffers);
}

/// Whether `DATABASE_URL` reaches this checkout's development cluster, and it is running, which
/// `wedding smoke` requires before it claims a guest. Says why not to `context.w`, except when
/// nothing answers.
pub fn isThisCluster(
    gpa: std.mem.Allocator,
    context: Context,
    config: *const config_module.Config,
) !bool {
    var storage: db.connect.Storage = undefined;
    const target = try checkTarget(context, config, &storage) orelse return false;
    return try running(gpa, .{ .context = context, .target = target }) == .this_cluster;
}

const Running = enum { nothing, this_cluster, another_server };

/// Whether this cluster runs on the URL's port, decided by connecting to it and asking for its
/// data directory, never by `postmaster.pid`, which outlives a crash or a reboot and may then
/// name a process that is not Postgres. `another_server` is reported here.
fn running(gpa: std.mem.Allocator, session: Session) !Running {
    const context = session.context;
    var options = session.target.options;
    options.auth.database = "postgres";
    var refusal: db.connect.Refusal = undefined;
    var conn = db.connect.open(context.io, gpa, options, &refusal) catch |err| switch (err) {
        error.ConnectionRefused => return .nothing,
        // Postgres answered and refused the login, as for a session parameter it will not
        // take, so whose cluster it is stays unknown; its message is the reason.
        error.PG => {
            try context.w.print("dev-db: the server on {s}:{d} refused the login: {s}\n", .{
                host_name,
                session.target.port,
                refusal.message[0..refusal.message_len],
            });
            return .another_server;
        },
        else => {
            try context.w.print("dev-db: something answers on {s}:{d}, and not as the " ++
                "cluster in {s}: {f}\n", .{
                host_name,
                session.target.port,
                cluster_path,
                &refusal,
            });
            return .another_server;
        },
    };
    defer conn.deinit();
    const sql = "select setting from pg_settings where name = 'data_directory'";
    var row = (try conn.row(sql, .{})) orelse return error.NoDataDirectory;
    defer row.deinit() catch |err| std.log.err("dev-db: cannot end the query: {t}", .{err});
    const found = try row.get([]const u8, 0);
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const cwd_len = try std.process.currentPath(context.io, &path_buffer);
    const ours = try std.fmt.bufPrint(path_buffer[cwd_len..], "/{s}", .{data_path});
    const expected = path_buffer[0 .. cwd_len + ours.len];
    if (std.mem.eql(u8, found, expected)) return .this_cluster;
    try context.w.print("dev-db: the server on {s}:{d} runs from {s}, not {s}\n", .{
        host_name,
        session.target.port,
        found,
        expected,
    });
    return .another_server;
}

// Each line is an option and its value. The authority's key never leaves `.dev/postgres/`.
const ca_argv = [_][]const u8{
    "openssl",  "req",
    "-x509",    "-noenc",
    "-days",    "3650",
    "-newkey",  "ec",
    "-pkeyopt", "ec_paramgen_curve:prime256v1",
    "-keyout",  ca_key_path,
    "-out",     ca_cert_path,
    "-subj",    "/CN=wedding development certificate authority",
    "-addext",  "basicConstraints=critical,CA:TRUE",
    "-addext",  "keyUsage=critical,keyCertSign,cRLSign",
};
// The server's certificate, signed by the authority, for `localhost` and nothing else.
const server_cert_argv = [_][]const u8{
    "openssl",  "req",
    "-x509",    "-noenc",
    "-days",    "825",
    "-newkey",  "ec",
    "-pkeyopt", "ec_paramgen_curve:prime256v1",
    "-CA",      ca_cert_path,
    "-CAkey",   ca_key_path,
    "-keyout",  data_path ++ "/" ++ server_key_name,
    "-out",     data_path ++ "/" ++ server_cert_name,
    "-subj",    "/CN=" ++ host_name,
    "-addext",  "subjectAltName=DNS:" ++ host_name,
    "-addext",  "basicConstraints=critical,CA:FALSE",
    "-addext",  "extendedKeyUsage=serverAuth",
};

/// A certificate authority, a cluster whose superuser is the URL's user, and a server
/// certificate the authority signed for `localhost`.
fn createCluster(context: Context, user: []const u8) !void {
    const io = context.io;
    try std.Io.Dir.cwd().createDirPath(io, cluster_path);
    try runProgram(context, &ca_argv);
    var user_buffer: [limits.database_url_bytes_max]u8 = undefined;
    const user_option = try std.fmt.bufPrint(&user_buffer, "--username={s}", .{user});
    try runProgram(context, &.{
        "initdb",
        "--pgdata",
        data_path,
        user_option,
        "--auth=trust",
        "--encoding=UTF8",
        "--locale=C",
        "--no-instructions",
    });
    try runProgram(context, &server_cert_argv);
    const cwd = std.Io.Dir.cwd();
    const conf_path = data_path ++ "/postgresql.conf";
    try cwd.writeFile(io, .{ .sub_path = conf_path, .data = postgresql_conf });
    try cwd.writeFile(io, .{ .sub_path = data_path ++ "/pg_hba.conf", .data = pg_hba_conf });
    try cwd.writeFile(io, .{ .sub_path = complete_path, .data = "" });
    try context.w.print("dev-db: created a cluster in {s}, its certificate authority in {s}\n", .{
        data_path,
        ca_cert_path,
    });
}

/// Creates the URL's database unless it exists. Returns whether it did.
fn ensureDatabase(gpa: std.mem.Allocator, session: Session) !bool {
    const context = session.context;
    const target = session.target;
    var conn = try openConnection(gpa, session, "postgres");
    defer conn.deinit();
    const exists_sql = "select 1 from pg_database where datname = $1";
    if (try conn.row(exists_sql, .{target.database})) |found| {
        var row = found;
        try row.deinit();
        return false;
    }
    var sql_buffer: [64 + limits.database_name_bytes_max]u8 = undefined;
    // The name holds only lowercase letters, digits and underscores, so quoting it is enough.
    const sql = try std.fmt.bufPrint(&sql_buffer, "create database \"{s}\"", .{target.database});
    _ = try conn.exec(sql, .{});
    try context.w.print("dev-db: created the database {s}\n", .{target.database});
    return true;
}

fn openConnection(gpa: std.mem.Allocator, session: Session, database: []const u8) !pg.Conn {
    const context = session.context;
    const target = session.target;
    var options = target.options;
    options.auth.database = database;
    var refusal: db.connect.Refusal = undefined;
    return db.connect.open(context.io, gpa, options, &refusal) catch |err| {
        try context.w.print("dev-db: cannot connect to {s}:{d}/{s}: {f}\n", .{
            host_name,
            target.port,
            database,
            &refusal,
        });
        return err;
    };
}

/// Imports `sample/guests.csv` as `wedding import --apply` will, and opens its first round at
/// the start of today in the event's zone, as `wedding round --open` would.
fn seed(
    context: Context,
    conn: *pg.Conn,
    scratch: std.mem.Allocator,
    buffers: *Buffers,
    now: Timestamp,
) !void {
    const bytes = try std.Io.Dir.cwd().readFile(context.io, sample_path, buffers.file);
    if (bytes.len == buffers.file.len) return error.SampleListTooLong;
    const into: core.csv.Buffers = .{ .text = buffers.text, .rows = buffers.rows };
    const parsed = core.csv.parseGuestList(bytes, into);
    for (parsed.listedErrors()) |row_error| {
        const line = row_error.line;
        try context.w.print("dev-db: {s}:{d}: {t}\n", .{ sample_path, line, row_error.problem });
    }
    if (parsed.errors_count > 0) return error.SampleListInvalid;

    const args = .{ context, conn, scratch, buffers.seed, parsed.rows, now };
    try db.connect.transaction(conn, importSample, args);
    try context.w.print("dev-db: seeded {d} guests from {s} and opened {s}\n", .{
        parsed.rows.len,
        sample_path,
        parsed.rows[0].round,
    });
}

fn importSample(
    context: Context,
    conn: *pg.Conn,
    scratch: std.mem.Allocator,
    seed_buffers: *SeedBuffers,
    rows: []const core.csv.GuestRow,
    now: Timestamp,
) !void {
    const current = try db.load.importCurrent(conn, scratch, &seed_buffers.current, .change);
    var random: [32]u8 = undefined;
    try context.io.randomSecure(&random);
    const plan = core.import_plan.plan(rows, &current, &random, .{
        .actions = &seed_buffers.actions,
        .warnings = &seed_buffers.warnings,
        .errors = &seed_buffers.errors,
    });
    // The sample list is within every limit.
    assert(plan.errors.len == 0);
    for (plan.warnings) |warning| try context.w.print("dev-db: import warns: {t}\n", .{warning});
    try db.apply.applyAll(conn, plan.actions, &.{});
    try openFirstRound(conn, rows[0].round, now);
}

pub const SeedBuffers = struct {
    current: db.load.ImportBuffers,
    actions: [limits.import_actions_max]core.actions.Action,
    warnings: [limits.import_warnings_max]core.import_plan.Warning,
    errors: [limits.import_errors_max]core.import_plan.RowError,
};

fn openFirstRound(conn: *pg.Conn, round_name: []const u8, now: Timestamp) !void {
    const round = try db.load.roundState(conn, round_name, .change);
    const today = core.operator.opensAt(core.time.eventDate(now));
    const decision = core.operator.decideRoundDates(round, .{
        .opens_at = today,
        .rsvp_closes_at = null,
    });
    // The import in this transaction made the round, with no dates, and nobody else sees it
    // before the commit, so today's opening is saved.
    assert(decision.outcome == .saved);
    try db.apply.applyAll(conn, decision.slice(), &.{});
}

/// Runs a program to its end, its output going where ours goes.
fn runProgram(context: Context, argv: []const []const u8) !void {
    try context.w.flush();
    var child = try std.process.spawn(context.io, .{
        .argv = argv,
        .stdin = .ignore,
        .stdout = .inherit,
        .stderr = .inherit,
    });
    const term = try child.wait(context.io);
    if (term.success()) return;
    try context.w.print("dev-db: {s} {s} failed: {f}\n", .{ argv[0], argv[1], term });
    return error.ProgramFailed;
}

fn exists(io: std.Io, path: []const u8) bool {
    std.Io.Dir.cwd().access(io, path, .{}) catch return false;
    return true;
}

fn currentTime(io: std.Io) Timestamp {
    return .fromMicroseconds(std.Io.Timestamp.now(io, .real).toMicroseconds());
}
