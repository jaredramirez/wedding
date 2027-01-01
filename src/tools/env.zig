//! The environments every operator command takes, `dev` and `prod`, and what each needs that
//! is not secret. `dev` connects to the development database `DATABASE_URL` names, once it is
//! checked to be this checkout's cluster. `prod` reaches the production database through a
//! Systems Manager tunnel that `open` starts and `Session.close` ends, and never reads
//! `DATABASE_URL`. A command opens its `Session` here and never asks which environment it has.

const std = @import("std");
const assert = std.debug.assert;
const pg = @import("pg");
const core = @import("core");
const db = @import("db");
const aws = @import("aws");
const config_module = @import("config");
const dev_db = @import("dev_db.zig");

const limits = core.limits;

/// The bundle of certificate authorities RDS's certificates chain to, on the operator's
/// machine: AWS's global bundle, which the owner downloads once into `data/`, from
/// https://truststore.pki.rds.amazonaws.com/global/global-bundle.pem.
pub const prod_ca_file = "data/rds-global-bundle.pem";

/// How `prod` is reached: the CLI, the bundle, and the database's name. The tests point each
/// at a stub, the development cluster's authority and a test database.
pub const Prod = struct {
    cli: aws.Cli = .{},
    ca_file: []const u8 = prod_ca_file,
    database: []const u8 = aws.production.database_name,
};

/// The role a command logs in as: the app's, or `wedding query`'s, which reads the app's tables
/// and writes none.
pub const Role = enum { app, query };

/// What `main` hands every operator command.
pub const Context = struct {
    io: std.Io,
    /// pg.zig's, for the connection's buffers.
    gpa: std.mem.Allocator,
    /// Backed by `Buffers.scratch`, for the text loaders copy.
    scratch: std.mem.Allocator,
    environ_map: *const std.process.Environ.Map,
    /// What the operator asked for.
    out: *std.Io.Writer,
    /// What went wrong, and refusals.
    err: *std.Io.Writer,
    /// What the operator types, for a production `--apply`.
    in: *std.Io.Reader,
    buffers: *Buffers,
    /// Read once when the command starts.
    now: core.time.Timestamp,
    prod: Prod = .{},
};

/// A fixed-buffer allocator `main` owns, handed out emptied, since only a `main.zig` makes one.
pub const Scratch = struct {
    context: *anyopaque,
    reset: *const fn (context: *anyopaque) std.mem.Allocator,

    pub fn fresh(scratch: Scratch) std.mem.Allocator {
        return scratch.reset(scratch.context);
    }
};

/// A name for an id, for printing actions, which name rows by id.
pub const Named = struct { id: i64, name: []const u8 };

/// Bytes of `Buffers.scratch`: what the import loads, twice, since a production `--apply`
/// loads once for the dry run it confirms and once to apply.
pub const scratch_bytes_max = 2 * db.load.import_scratch_bytes_max;
/// Bytes of the actions one command prints.
pub const action_text_bytes_max = limits.import_actions_max * limits.action_line_bytes_max;

/// The memory the operator commands use, all of it taken when `main` starts, from limits.
pub const Buffers = struct {
    /// The guest list, its rows and the import's plan.
    import: dev_db.Buffers,
    scratch: []u8,
    /// The actions as printed.
    action_text: []u8,
    /// The rows each applied action changed.
    changed: []u32,
    /// Names for the ids actions hold: every guest, party and round.
    names: []Named,
    guest_ids: *[limits.guests_max]core.state.GuestId,
    /// What the `aws` CLI prints, for `prod`'s tunnel, and a copy of its answer to parse.
    aws_memory: *aws.Memory,
    /// An allocator over `aws_memory`, emptied each time it is asked for, which `main` sets.
    aws_scratch: Scratch = undefined,
    aws_answer: *[limits.aws_output_bytes_max]u8,
    /// The server's last message, which a closed session keeps.
    failure: Failure = .{},

    pub fn init(gpa: std.mem.Allocator) !Buffers {
        var import = try dev_db.Buffers.init(gpa);
        errdefer import.deinit(gpa);
        const scratch = try gpa.alloc(u8, scratch_bytes_max);
        errdefer gpa.free(scratch);
        const action_text = try gpa.alloc(u8, action_text_bytes_max);
        errdefer gpa.free(action_text);
        const changed = try gpa.alloc(u32, limits.import_actions_max);
        errdefer gpa.free(changed);
        const names_count = limits.guests_max + limits.parties_max + limits.rounds_max;
        const names = try gpa.alloc(Named, names_count);
        errdefer gpa.free(names);
        const guest_ids = try gpa.create([limits.guests_max]core.state.GuestId);
        errdefer gpa.destroy(guest_ids);
        const aws_memory = try gpa.create(aws.Memory);
        errdefer gpa.destroy(aws_memory);
        const aws_answer = try gpa.create([limits.aws_output_bytes_max]u8);
        return .{
            .import = import,
            .scratch = scratch,
            .action_text = action_text,
            .changed = changed,
            .names = names,
            .guest_ids = guest_ids,
            .aws_memory = aws_memory,
            .aws_answer = aws_answer,
        };
    }

    pub fn deinit(buffers: *Buffers, gpa: std.mem.Allocator) void {
        gpa.destroy(buffers.aws_answer);
        gpa.destroy(buffers.aws_memory);
        gpa.destroy(buffers.guest_ids);
        gpa.free(buffers.names);
        gpa.free(buffers.changed);
        gpa.free(buffers.action_text);
        gpa.free(buffers.scratch);
        buffers.import.deinit(gpa);
    }
};

/// The arguments a command takes after its environment.
pub const Spec = struct {
    /// The command's name, for messages.
    command: []const u8,
    /// One line, such as `<env> <name> [--apply]`.
    usage: []const u8,
    positional_count: u8,
    /// Options that take no value, such as `--apply`.
    flags: []const []const u8 = &.{},
    /// Options that take a value, such as `--round <name>`.
    options: []const []const u8 = &.{},
};

const positional_max = 4;
const flags_max = 2;
const options_max = 2;

pub const Args = struct {
    environment: Name,
    positional: [positional_max][]const u8 = undefined,
    /// By index in `Spec.flags`.
    flags: [flags_max]bool = @splat(false),
    /// By index in `Spec.options`.
    options: [options_max]?[]const u8 = @splat(null),
};

/// Reads `args`, the words after the command's name: the environment, then `positional_count`
/// words and the options `spec` names, in any order. Anything else is refused with the usage
/// line on `err`.
pub fn parseArgs(spec: Spec, args: []const []const u8, err: *std.Io.Writer) !?Args {
    assert(spec.positional_count < positional_max);
    assert(spec.flags.len <= flags_max and spec.options.len <= options_max);
    var parsed: Args = .{ .environment = .dev };
    var positional_count: usize = 0;
    var index: usize = 0;
    while (index < args.len) : (index += 1) {
        const arg = args[index];
        if (findOption(spec.flags, arg)) |flag| {
            parsed.flags[flag] = true;
        } else if (findOption(spec.options, arg)) |option| {
            index += 1;
            if (index == args.len or parsed.options[option] != null) break;
            parsed.options[option] = args[index];
        } else if (std.mem.startsWith(u8, arg, "--") or positional_count > spec.positional_count) {
            break;
        } else {
            parsed.positional[positional_count] = arg;
            positional_count += 1;
        }
    } else if (positional_count == spec.positional_count + 1) {
        parsed.environment = parseName(parsed.positional[0]) orelse {
            try err.print("wedding {s}: the environment must be dev or prod\n", .{spec.command});
            return null;
        };
        // The environment is not one of the command's own words.
        std.mem.copyForwards([]const u8, parsed.positional[0..], parsed.positional[1..]);
        return parsed;
    }
    try err.print("usage: wedding {s} {s}\n", .{ spec.command, spec.usage });
    return null;
}

fn findOption(names: []const []const u8, arg: []const u8) ?usize {
    for (names, 0..) |name, index| if (std.mem.eql(u8, name, arg)) return index;
    return null;
}

/// A name or label typed on the command line, and what it names, for the refusal.
pub const Label = struct {
    command: []const u8,
    /// Such as `party`.
    what: []const u8,
    text: []const u8,
};

/// `label`'s text as `forms.parseText` returns it, or null with a line on `err` saying what is
/// wrong with it.
pub fn parseLabel(label: Label, err: *std.Io.Writer) !?[]const u8 {
    const bytes_max = @max(limits.name_bytes_max, limits.label_bytes_max);
    comptime assert(limits.name_bytes_max == limits.label_bytes_max);
    return switch (core.forms.parseText(.{ .text = label.text, .bytes_max = bytes_max })) {
        .text => |parsed| parsed,
        .refused => |problem| {
            const why = switch (problem) {
                .empty, .missing => "empty",
                .too_long => "too long",
                .invalid, .repeated, .too_many => "not a name: it holds a character a name may not",
            };
            try err.print("wedding {s}: the {s} is {s}\n", .{ label.command, label.what, why });
            return null;
        },
    };
}

/// `--invited-by`'s value: an inviter, or null for everyone when it is not given.
pub const InviterFilter = struct { filter: ?core.state.Inviter };

/// `--invited-by`'s value, or no filter when it is not given; null with a line on `err` when it
/// is neither `bride` nor `groom`.
/// `--invited-by`, given to `command`.
pub const InvitedBy = struct { command: []const u8, text: ?[]const u8 };

pub fn parseInviter(invited_by: InvitedBy, err: *std.Io.Writer) !?InviterFilter {
    const given = invited_by.text orelse return .{ .filter = null };
    const inviter = std.meta.stringToEnum(core.state.Inviter, given) orelse {
        try err.print("wedding {s}: --invited-by takes bride or groom\n", .{invited_by.command});
        return null;
    };
    return .{ .filter = inviter };
}

pub const Name = enum { dev, prod };

pub const Environment = struct {
    name: Name,
    /// The site's public origin, for the links the commands print and text. No trailing slash.
    base_url: []const u8,
    /// Whether `--apply` waits for the operator to type the environment's name first.
    confirms_apply: bool,
};

const environments = std.EnumArray(Name, Environment).init(.{
    .dev = .{
        .name = .dev,
        .base_url = "http://localhost:8080",
        .confirms_apply = false,
    },
    .prod = .{
        .name = .prod,
        .base_url = aws.production.base_url,
        .confirms_apply = true,
    },
});

pub fn get(name: Name) Environment {
    return environments.get(name);
}

/// `dev` or `prod`, or null for anything else.
pub fn parseName(text: []const u8) ?Name {
    return std.meta.stringToEnum(Name, text);
}

/// A command's connection to an environment's database, and on `prod` the tunnel it goes
/// through and the certificate check it was opened with, which must outlive it.
pub const Session = struct {
    environment: Environment,
    conn: pg.Conn,
    /// Where `close` keeps the server's last message, for the line a command that stops with
    /// `error.PG` ends on.
    failure: ?*Failure = null,
    ca: ?db.connect.CaContext = null,
    tunnel: ?Tunnel = null,

    /// Closes the connection, then the tunnel it went through.
    pub fn close(session: *Session) void {
        if (session.failure) |failure| {
            if (session.conn.err) |server| failure.keep(server.message);
        }
        session.conn.deinit();
        if (session.ca) |*ca| ca.deinit();
        if (session.tunnel) |*tunnel| tunnel.close();
    }
};

/// The message of the last statement the server refused, cut to a limit. It names no password:
/// the password goes only into the connection's start-up, and Postgres's messages quote the
/// statement and its values, never the connection's credentials.
pub const Failure = struct {
    buffer: [limits.server_message_bytes_max]u8 = undefined,
    len: u32 = 0,

    fn keep(failure: *Failure, text: []const u8) void {
        const kept = text[0..@min(text.len, failure.buffer.len)];
        @memcpy(failure.buffer[0..kept.len], kept);
        failure.len = @intCast(kept.len);
    }

    pub fn message(failure: *const Failure) []const u8 {
        return failure.buffer[0..failure.len];
    }
};

pub const OpenContext = struct {
    io: std.Io,
    /// pg.zig's, for the connection's buffers.
    gpa: std.mem.Allocator,
    environ_map: *const std.process.Environ.Map,
    /// Where a refusal goes.
    err: *std.Io.Writer,
    /// Where the session keeps the server's last message.
    failure: *Failure,
    /// For `prod`'s calls to the CLI.
    buffers: *Buffers,
    prod: Prod = .{},
    role: Role = .app,
};

/// Connects to the database of the environment `name`. When it cannot, it says why in one
/// line on `context.err` and returns false, with nothing left open.
pub fn open(context: OpenContext, name: Name, session: *Session) !bool {
    return switch (name) {
        .dev => openDev(context, session),
        .prod => openProd(context, session),
    };
}

fn openDev(context: OpenContext, session: *Session) !bool {
    const environment = get(.dev);
    var problem: config_module.Problem = undefined;
    const config = config_module.parseForCommands(context.environ_map, &problem) catch {
        try context.err.print("wedding: {s} {s}\n", .{ problem.variable, problem.reason });
        return false;
    };
    const login: ?db.connect.Credentials = switch (context.role) {
        .app => null,
        .query => .{
            .user = db.migrate.query_role,
            .password = config_module.queryPassword(context.environ_map, &problem) orelse {
                try context.err.print("wedding: {s} {s}\n", .{ problem.variable, problem.reason });
                return false;
            },
        },
    };
    // Which cluster answers is a setting only a superuser may read, so the owner asks it.
    const owner = config_module.parseForOwner(context.environ_map, &problem) catch {
        try context.err.print("wedding: {s} {s}\n", .{ problem.variable, problem.reason });
        return false;
    };
    if (!try isThisCluster(context, &owner)) return false;
    var storage: db.connect.Storage = undefined;
    var url_problem: db.connect.Problem = undefined;
    const target: db.connect.Target = .{ .config = &config, .program = .wedding, .login = login };
    const options = db.connect.options(target, &storage, &url_problem) catch {
        try context.err.print("wedding: {s}\n", .{url_problem.message()});
        return false;
    };
    if (!dev_db.sameDatabase(&owner, options)) {
        try context.err.writeAll("wedding: dev reaches only this checkout's development " ++
            "cluster; DATABASE_URL must name the host, port and database DATABASE_OWNER_URL " ++
            "does\n");
        return false;
    }
    var refusal: db.connect.Refusal = undefined;
    const conn = db.connect.open(context.io, context.gpa, options, &refusal) catch {
        try context.err.print("wedding: cannot reach the dev database; is wedding dev-db " ++
            "running? {f}\n", .{&refusal});
        return false;
    };
    session.* = .{ .environment = environment, .conn = conn, .failure = context.failure };
    return true;
}

/// Whether `config`'s `DATABASE_URL` reaches this checkout's development cluster, running, so
/// a command given `dev` cannot reach a database with real guests. Says why not on `err`.
fn isThisCluster(context: OpenContext, config: *const config_module.Config) !bool {
    // dev-db's reason, folded into this one line.
    var reason_buffer: [limits.cluster_reason_bytes_max]u8 = undefined;
    var reason: std.Io.Writer = .fixed(&reason_buffer);
    const check: dev_db.Context = .{
        .io = context.io,
        .w = &reason,
        .environ_map = context.environ_map,
    };
    const ours = dev_db.isThisCluster(context.gpa, check, config) catch |err| switch (err) {
        // A reason too long for the buffer still refuses, with what fits.
        error.WriteFailed => false,
        else => return err,
    };
    if (ours) return true;
    // Each of its reasons is one line.
    var said = std.mem.trimEnd(u8, reason.buffered(), "\n");
    if (std.mem.startsWith(u8, said, "dev-db: ")) said = said["dev-db: ".len..];
    try context.err.writeAll("wedding: dev reaches only this checkout's development " ++
        "cluster, running; ");
    if (said.len == 0) {
        try context.err.writeAll("start it with wedding dev-db\n");
    } else {
        try context.err.print("{s}\n", .{said});
    }
    return false;
}

/// What the tunnel needs from Parameter Store: where the database is and the role's password.
const TunnelSecrets = struct {
    instance_buffer: [32]u8 = undefined,
    instance: []const u8 = "",
    host_buffer: [limits.aws_parameter_bytes_max]u8 = undefined,
    host: []const u8 = "",
    password_buffer: [limits.password_bytes_max]u8 = undefined,
    password: []const u8 = "",

    fn wipe(secrets: *TunnelSecrets) void {
        std.crypto.secureZero(u8, &secrets.password_buffer);
    }
};

/// Opens a tunnel to the production database and connects through it, the certificate checked
/// against `context.prod.ca_file` and for the database host Parameter Store names. Everything
/// it opened is closed again when it fails.
fn openProd(context: OpenContext, session: *Session) !bool {
    const prod = context.prod;
    var ca = db.connect.CaContext.init(prod.ca_file) catch |err| {
        try context.err.print(
            "wedding: prod: the certificate bundle {s} cannot be used: {t}; " ++
                "download AWS's global bundle there from {s}\n",
            .{ prod.ca_file, err, rds_bundle_url },
        );
        return false;
    };
    errdefer ca.deinit();
    var secrets: TunnelSecrets = .{};
    defer secrets.wipe();
    if (!try readTunnelSecrets(context, &secrets)) {
        ca.deinit();
        return false;
    }
    ca.requireHost(secrets.host) catch |err| {
        try context.err.print("wedding: prod: cannot check the database's name: {t}\n", .{err});
        ca.deinit();
        return false;
    };
    var tunnel = try Tunnel.open(context, &secrets) orelse {
        ca.deinit();
        return false;
    };
    errdefer tunnel.close();
    const conn = try connectThrough(context, &tunnel, &secrets, &ca) orelse {
        tunnel.close();
        ca.deinit();
        return false;
    };
    session.* = .{
        .environment = get(.prod),
        .conn = conn,
        .failure = context.failure,
        .ca = ca,
        .tunnel = tunnel,
    };
    return true;
}

pub const rds_bundle_url = "https://truststore.pki.rds.amazonaws.com/global/global-bundle.pem";

/// `wedding tunnel prod`: holds a tunnel open for a database client until the operator presses
/// Enter, closes the input or presses Ctrl-C. It prints no password: the client reads it from
/// Parameter Store itself.
pub fn holdTunnel(context: Context, args: []const []const u8) !bool {
    const spec: Spec = .{ .command = "tunnel", .usage = "prod", .positional_count = 0 };
    const parsed = try parseArgs(spec, args, context.err) orelse return false;
    if (parsed.environment != .prod) {
        try context.err.writeAll("wedding tunnel: takes prod only; dev's database is on this " ++
            "machine already, at DATABASE_URL\n");
        return false;
    }
    const open_context: OpenContext = .{
        .io = context.io,
        .gpa = context.gpa,
        .environ_map = context.environ_map,
        .err = context.err,
        .failure = &context.buffers.failure,
        .buffers = context.buffers,
        .prod = context.prod,
    };
    var secrets: TunnelSecrets = .{};
    defer secrets.wipe();
    if (!try readTunnelSecrets(open_context, &secrets)) return false;
    var open_tunnel = try Tunnel.open(open_context, &secrets) orelse return false;
    defer open_tunnel.close();
    const out = context.out;
    try out.print("tunnel: 127.0.0.1:{d} reaches the production database {s}.\n", .{
        open_tunnel.port,
        context.prod.database,
    });
    try out.print("Connect to hostaddr=127.0.0.1 with host={s}, sslmode=verify-full and " ++
        "sslrootcert={s}, as {s} with the password in {s}, or as {s} with the one in {s}. " ++
        "For example:\n", .{
        secrets.host,
        context.prod.ca_file,
        db.migrate.app_role,
        aws.production.parameters.app_password.name,
        db.migrate.query_role,
        aws.production.parameters.query_password.name,
    });
    try out.print("  psql \"host={s} hostaddr=127.0.0.1 port={d} dbname={s} user={s} " ++
        "sslmode=verify-full sslrootcert={s}\"\n", .{
        secrets.host,
        open_tunnel.port,
        context.prod.database,
        db.migrate.app_role,
        context.prod.ca_file,
    });
    try out.writeAll("Press Enter or Ctrl-C to close it.\n");
    try out.flush();
    // Any line, a line too long, or the end of the input closes it.
    _ = context.in.takeDelimiter('\n') catch |err| switch (err) {
        error.StreamTooLong => null,
        error.ReadFailed => return err,
    };
    try out.writeAll("tunnel: closed\n");
    return true;
}

fn connectThrough(
    context: OpenContext,
    tunnel: *const Tunnel,
    secrets: *const TunnelSecrets,
    ca: *const db.connect.CaContext,
) !?pg.Conn {
    const user = switch (context.role) {
        .app => db.migrate.app_role,
        .query => db.migrate.query_role,
    };
    const options = db.connect.directOptions(.{
        .host = "127.0.0.1",
        .port = tunnel.port,
        .database = context.prod.database,
        .login = .{ .user = user, .password = secrets.password },
        .program = .wedding,
    });
    var refusal: db.connect.Refusal = undefined;
    const mask_before = armLoginTimeout(tunnel.pid);
    const opened = db.connect.openVerifiedByCa(context.io, context.gpa, options, ca, &refusal);
    disarmLoginTimeout(mask_before);
    // A timeout that fired as the login finished ended its session all the same.
    if (login_timed_out.load(.seq_cst)) {
        if (opened) |conn| {
            var dropped = conn;
            dropped.deinit();
        } else |_| {}
        // No advice to run it again: `send-invites` reconnects after a text went, and there
        // `reconnect` drops this line and the run says what it could not record.
        try context.err.print("wedding: prod: no login through the tunnel in {d} seconds, so " ++
            "it closed the tunnel; check the server and the database in AWS\n", .{
            limits.tunnel_login_seconds_max,
        });
        // Out now: a signal before the buffer's own flush would end the command without it.
        try context.err.flush();
        return null;
    }
    return opened catch {
        try context.err.print("wedding: prod: cannot connect through the tunnel: {f}\n", .{
            &refusal,
        });
        return null;
    };
}

/// Finds the one running server and reads the database's host and the role's password. Every
/// `prod` command starts here, so the handled signals end it from here on: with no session
/// open yet, exit 130 and no line.
fn readTunnelSecrets(context: OpenContext, secrets: *TunnelSecrets) !bool {
    installHandler();
    const read = readSecrets(context, secrets) catch |err| {
        defaultSignalsIfNoTunnel();
        return err;
    };
    if (!read) defaultSignalsIfNoTunnel();
    return read;
}

fn readSecrets(context: OpenContext, secrets: *TunnelSecrets) !bool {
    const memory = context.buffers.aws_memory;
    defer std.crypto.secureZero(u8, &memory.bytes);
    defer std.crypto.secureZero(u8, context.buffers.aws_answer);
    var failure: aws.Failure = .{};
    const server_call: aws.Call = .{
        .what = "ec2 describe-instances",
        .args = aws.describeServerArgs(),
    };
    const listed = try callAws(context, server_call, &failure) orelse return false;
    const id = aws.parseServerId(listed, context.buffers.aws_scratch.fresh(), &failure) catch {
        try context.err.print("wedding: prod: {s}\n", .{failure.message()});
        return false;
    };
    secrets.instance = copy(&secrets.instance_buffer, id);
    const password_parameter = switch (context.role) {
        .app => aws.production.parameters.app_password,
        .query => aws.production.parameters.query_password,
    };
    const wanted = [_]aws.Wanted{ aws.production.parameters.database_host, password_parameter };
    var args_buffer: [limits.aws_args_max][]const u8 = undefined;
    const call: aws.Call = .{
        .what = "ssm get-parameters",
        .args = aws.getParametersArgs(&args_buffer, &wanted),
    };
    const answer = try callAws(context, call, &failure) orelse return false;
    var values: [wanted.len][]const u8 = undefined;
    const scratch = context.buffers.aws_scratch.fresh();
    aws.parseParameters(answer, &wanted, &values, scratch, &failure) catch {
        try context.err.print("wedding: prod: {s}\n", .{failure.message()});
        return false;
    };
    if (!aws.isHostName(values[0])) {
        try context.err.print("wedding: prod: parameter {s}: not a host name of lowercase " ++
            "letters, digits, dots and hyphens\n", .{wanted[0].name});
        return false;
    }
    if (values[1].len > secrets.password_buffer.len or !config_module.isPassword(values[1])) {
        try context.err.print("wedding: prod: parameter {s}: not a password the tunnel takes\n", .{
            password_parameter.name,
        });
        return false;
    }
    secrets.host = copy(&secrets.host_buffer, values[0]);
    secrets.password = copy(&secrets.password_buffer, values[1]);
    return true;
}

/// Runs one call and returns a copy of what it printed, which the parse may then overwrite
/// the call's memory with; null, having said why, when it failed.
fn callAws(context: OpenContext, call: aws.Call, failure: *aws.Failure) !?[]const u8 {
    const scratch = context.buffers.aws_scratch.fresh();
    const text = aws.run(context.io, context.prod.cli, call, scratch, failure) catch {
        try context.err.print("wedding: prod: {s}\n", .{failure.message()});
        return null;
    };
    // `run` reads at most that much.
    assert(text.len <= context.buffers.aws_answer.len);
    return copy(context.buffers.aws_answer, text);
}

fn copy(buffer: []u8, text: []const u8) []const u8 {
    // Each buffer is sized for the longest value it takes, which the caller checked.
    assert(text.len <= buffer.len);
    @memcpy(buffer[0..text.len], text);
    return buffer[0..text.len];
}

/// A Systems Manager port-forwarding session through the app server to the database, as a
/// child process listening on a local port. `close` ends it; so does the signal handler when
/// SIGINT, SIGTERM, SIGHUP or SIGQUIT arrives from the moment it starts, and then ends the
/// command. It runs in a process group of its own, the CLI and the plugin it runs, so Ctrl-C
/// at the terminal reaches only `wedding`, which ends the whole group. A panic, an abort or
/// SIGKILL of `wedding` leaves it running: see design.md's Environments.
pub const Tunnel = struct {
    pid: std.posix.pid_t,
    port: u16,

    /// Starts the session and waits for its port to accept a connection. Null, having said
    /// why and ended the session, when it cannot.
    fn open(context: OpenContext, secrets: *const TunnelSecrets) !?Tunnel {
        const port = try freePort(context.io);
        var parameters_buffer: [limits.aws_parameter_bytes_max + 64]u8 = undefined;
        const parameters = try std.fmt.bufPrint(&parameters_buffer, "host={s},portNumber={d}," ++
            "localPortNumber={d}", .{ secrets.host, aws.production.database_port, port });
        var argv_buffer: [limits.aws_args_max][]const u8 = undefined;
        const cli = context.prod.cli.argv;
        const call = [_][]const u8{
            "ssm",             "start-session",
            "--region",        aws.production.region,
            "--target",        secrets.instance,
            "--document-name", "AWS-StartPortForwardingSessionToRemoteHost",
            "--parameters",    parameters,
        };
        @memcpy(argv_buffer[0..cli.len], cli);
        @memcpy(argv_buffer[cli.len..][0..call.len], &call);
        // `readTunnelSecrets` installed the handler. Until the session's pid is registered, the
        // handler would find nothing to end, so it only records the signal, and this acts on
        // it once the pid is registered.
        spawning.store(true, .seq_cst);
        const spawned = spawnSession(context, argv_buffer[0 .. cli.len + call.len], port);
        spawning.store(false, .seq_cst);
        if (pendingSignal()) |signal| stopOnSignal(signal);
        const tunnel = try spawned orelse return null;
        if (try tunnel.waitForPort(context)) return tunnel;
        var ended = tunnel;
        ended.close();
        return null;
    }

    fn spawnSession(context: OpenContext, argv: []const []const u8, port: u16) !?Tunnel {
        const child = std.process.spawn(context.io, .{
            .argv = argv,
            .stdin = .ignore,
            // What the plugin prints would mix with the command's own output.
            .stdout = .ignore,
            .stderr = .inherit,
            .pgid = 0,
        }) catch |err| {
            try context.err.print(
                "wedding: prod: cannot start aws ssm start-session: {t}\n",
                .{err},
            );
            return null;
        };
        const tunnel: Tunnel = .{ .pid = child.id.?, .port = port };
        tunnel.register();
        return tunnel;
    }

    fn waitForPort(tunnel: Tunnel, context: OpenContext) !bool {
        const polls = limits.tunnel_open_seconds_max * std.time.ms_per_s / limits.tunnel_poll_ms;
        const address = try std.Io.net.IpAddress.parse("127.0.0.1", tunnel.port);
        for (0..polls) |_| {
            if (address.connect(context.io, .{ .mode = .stream })) |stream| {
                stream.close(context.io);
                return true;
            } else |_| {}
            if (exited(tunnel.pid)) |status| {
                try context.err.print(
                    "wedding: prod: the tunnel's session ended before it " ++
                        "opened, {f}; check the AWS login with aws sts get-caller-identity\n",
                    .{status},
                );
                return false;
            }
            try context.io.sleep(.fromMilliseconds(limits.tunnel_poll_ms), .awake);
        }
        try context.err.print("wedding: prod: the tunnel did not open in {d} seconds\n", .{
            limits.tunnel_open_seconds_max,
        });
        return false;
    }

    /// Ends the session, and stops the signal handler ending it too.
    pub fn close(tunnel: *Tunnel) void {
        endSession(tunnel.pid);
        tunnel.unregister();
        tunnel.* = undefined;
    }

    fn register(tunnel: Tunnel) void {
        for (&open_tunnels) |*slot| {
            if (slot.cmpxchgStrong(0, tunnel.pid, .acq_rel, .acquire) == null) return;
        }
        // `send-invites` holds at most two, the old and the new, while it reconnects.
        unreachable;
    }

    fn unregister(tunnel: Tunnel) void {
        for (&open_tunnels) |*slot| _ = slot.cmpxchgStrong(tunnel.pid, 0, .acq_rel, .acquire);
        defaultSignalsIfNoTunnel();
    }
};

/// With no session open, the signals end the command as they did before it opened any.
fn defaultSignalsIfNoTunnel() void {
    for (&open_tunnels) |*slot| if (slot.load(.acquire) != 0) return;
    const default: std.posix.Sigaction = .{
        .handler = .{ .handler = std.posix.SIG.DFL },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    for (handled_signals) |signal| std.posix.sigaction(signal, &default, null);
}

/// The sessions open now, for the signal handler. A slot is 0 when it holds none.
var open_tunnels: [2]std.atomic.Value(std.posix.pid_t) = @splat(.init(0));

/// How a session that ended by itself ended, for the refusal.
const Exit = struct {
    /// Null when the kernel reaped it, and how it ended is lost.
    status: ?u32,

    pub fn format(exit: Exit, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const status = exit.status orelse return w.writeAll("its status lost");
        if (std.posix.W.IFEXITED(status)) return w.print(
            "exit {d}",
            .{std.posix.W.EXITSTATUS(status)},
        );
        if (std.posix.W.IFSIGNALED(status)) return w.print(
            "signal {d}",
            .{std.posix.W.TERMSIG(status)},
        );
        return w.print("status {d}", .{status});
    }
};

/// How `pid` ended, reaped, or null while it runs.
fn exited(pid: std.posix.pid_t) ?Exit {
    var status: c_int = 0;
    const rc = std.c.waitpid(pid, &status, std.c.W.NOHANG);
    if (rc == 0) return null;
    if (rc == pid) return .{ .status = @bitCast(status) };
    return switch (std.posix.errno(rc)) {
        // Asked again on the next poll.
        .INTR => null,
        // Reaped by the kernel, as with SIGCHLD ignored, which `main` undoes: it ended, and
        // how is lost.
        else => .{ .status = null },
    };
}

/// Ends the session's process group: the CLI, which leads it, and the Session Manager plugin
/// the CLI runs, which holds the port. First SIGINT, as Ctrl-C at a terminal sends the group:
/// the CLI ignores it and the plugin ends the session in AWS. Then, after up to
/// `limits.tunnel_interrupt_seconds_max` for the group to be gone, SIGTERM, and after up to
/// `limits.tunnel_close_seconds_max` more, SIGKILL. The leader is reaped on the way. Only
/// `kill`, `waitpid` and `nanosleep`, so the signal handler may call it.
fn endSession(pid: std.posix.pid_t) void {
    const Step = struct { signal: std.posix.SIG, seconds: u32 };
    const steps = [_]Step{
        .{ .signal = .INT, .seconds = limits.tunnel_interrupt_seconds_max },
        .{ .signal = .TERM, .seconds = limits.tunnel_close_seconds_max },
        .{ .signal = .KILL, .seconds = limits.tunnel_close_seconds_max },
    };
    for (steps) |step| {
        _ = std.c.kill(-pid, step.signal);
        if (groupEnds(pid, step.seconds)) return;
    }
}

/// Whether the process group `pid` leads is gone within `seconds`.
fn groupEnds(pid: std.posix.pid_t, seconds: u32) bool {
    const poll_ms = 50;
    for (0..seconds * std.time.ms_per_s / poll_ms) |_| {
        var status: c_int = 0;
        // Reaps the leader once it ends. Its pid stays the group's while any member is left,
        // so no other process takes it meanwhile.
        _ = std.c.waitpid(pid, &status, std.c.W.NOHANG);
        if (std.c.kill(-pid, @fromBackingInt(@intCast(0))) != 0) return true;
        const pause: std.c.timespec = .{ .sec = 0, .nsec = poll_ms * std.time.ns_per_ms };
        _ = std.c.nanosleep(&pause, null);
    }
    return false;
}

/// Has the handled signals end every open session and then the command, exit 130. The
/// command's connection goes with the process, and Postgres rolls back its open transaction.
fn installHandler() void {
    // Each blocked while it runs, so a second in the same thread waits instead of nesting in
    // a handler that would then wait for the first forever.
    var mask = std.posix.sigemptyset();
    for (handled_signals ++ [_]std.posix.SIG{.ALRM}) |signal| std.posix.sigaddset(&mask, signal);
    const action: std.posix.Sigaction = .{
        .handler = .{ .handler = onSignal },
        .mask = mask,
        .flags = 0,
    };
    for (handled_signals) |signal| std.posix.sigaction(signal, &action, null);
}

/// True while a session starts and its pid is not yet registered, when the handler would find
/// nothing to end: it records the signal in `pending_signal` instead, for `Tunnel.open`.
var spawning: std.atomic.Value(bool) = .init(false);
/// The number of a signal that came while `spawning`, or 0.
var pending_signal: std.atomic.Value(u32) = .init(0);

fn pendingSignal() ?std.posix.SIG {
    const number = pending_signal.load(.seq_cst);
    if (number == 0) return null;
    return @fromBackingInt(number);
}

fn onSignal(signal: std.posix.SIG) callconv(.c) void {
    if (spawning.load(.seq_cst)) {
        pending_signal.store(@backingInt(signal), .seq_cst);
        return;
    }
    stopOnSignal(signal);
}

/// Ends every open session, says so, and exits 130; with none open, exits 130 with no line.
/// Only what a signal handler may do.
fn stopOnSignal(signal: std.posix.SIG) noreturn {
    // As the handler runs it, so when `Tunnel.open` calls it for a held signal a second one
    // waits, or goes to another thread, instead of running the handler on this thread, where
    // it would wait for this call forever.
    var mask = std.posix.sigemptyset();
    for (handled_signals ++ [_]std.posix.SIG{.ALRM}) |each| std.posix.sigaddset(&mask, each);
    var before: std.c.sigset_t = undefined;
    _ = std.c.pthread_sigmask(std.c.SIG.BLOCK, &mask, &before);
    _ = std.c.alarm(0);
    // Before it waits for the timeout's close, so the login's thread, which that close lets
    // go, waits for this instead of ending the command first.
    stop_requested.store(true, .seq_cst);
    while (closing.cmpxchgStrong(.none, .stopping, .seq_cst, .seq_cst)) |was| {
        const pause: std.c.timespec = .{ .sec = 0, .nsec = 20 * std.time.ns_per_ms };
        switch (was) {
            // The login's timeout is ending its session; this takes over once it has.
            .login_timeout => _ = std.c.nanosleep(&pause, null),
            // Another thread's signal ends the command; its `_exit` ends this thread too.
            .stopping => while (true) {
                _ = std.c.nanosleep(&pause, null);
            },
            .none => {},
        }
    }
    if (!endOpenSessions()) std.c._exit(130);
    var line_buffer: [96]u8 = undefined;
    // A stack buffer and `write`, which a signal handler may use.
    const line = std.fmt.bufPrint(&line_buffer, "\nwedding: SIG{t}: closed the tunnel to prod " ++
        "and stopped\n", .{signal}) catch "\n";
    _ = std.c.write(2, line.ptr, line.len);
    std.c._exit(130);
}

/// Ends every open session, and whether there was one.
fn endOpenSessions() bool {
    var ended = false;
    for (&open_tunnels) |*slot| {
        const pid = slot.load(.acquire);
        if (pid == 0) continue;
        endSession(pid);
        ended = true;
    }
    return ended;
}

/// Who is ending sessions from a handler: nobody, the login's timeout, or a signal that ends
/// the command. Taken with a compare-and-swap, so the two never end a session at once.
const Closing = enum(u8) { none, login_timeout, stopping };
var closing: std.atomic.Value(Closing) = .init(.none);
/// The session the login in progress goes through, for `onLoginTimeout`, or 0.
var login_tunnel: std.atomic.Value(std.posix.pid_t) = .init(0);
/// Set by `onLoginTimeout` once it has ended the login's session, so the login's failure,
/// which the end causes, is reported as the timeout.
var login_timed_out: std.atomic.Value(bool) = .init(false);
/// Set by a signal that ends the command, as it starts.
var stop_requested: std.atomic.Value(bool) = .init(false);

/// SIGALRM, `limits.tunnel_login_seconds_max` after the TLS handshake and login through the
/// tunnel began, with them not done: ends that session and returns. The login then fails on
/// the closed tunnel, and `connectThrough` says why. It ends nothing else and exits nothing,
/// so `send-invites`' reconnect after a text has gone is one failed try, and the run still
/// says the guest was texted and not recorded. A signal that ends the command waits for it.
fn onLoginTimeout(_: std.posix.SIG) callconv(.c) void {
    if (closing.cmpxchgStrong(.none, .login_timeout, .seq_cst, .seq_cst) != null) return;
    defer closing.store(.none, .seq_cst);
    const pid = login_tunnel.load(.seq_cst);
    if (pid == 0) return;
    login_timed_out.store(true, .seq_cst);
    endSession(pid);
}

/// Bounds the login through `tunnel`'s session by `limits.tunnel_login_seconds_max`, with
/// `alarm`, which every POSIX system has. A parent can hand down SIGALRM blocked, so it is
/// unblocked in this thread, which logs in. `alarm`'s signal goes to one thread that does not
/// block it, and which one takes it does not matter: the handler only signals the session's
/// process group. Returns the mask to put back.
fn armLoginTimeout(tunnel_pid: std.posix.pid_t) std.c.sigset_t {
    login_timed_out.store(false, .seq_cst);
    login_tunnel.store(tunnel_pid, .seq_cst);
    const action: std.posix.Sigaction = .{
        .handler = .{ .handler = onLoginTimeout },
        .mask = std.posix.sigfillset(),
        .flags = 0,
    };
    std.posix.sigaction(.ALRM, &action, null);
    var alarm_only = std.posix.sigemptyset();
    std.posix.sigaddset(&alarm_only, .ALRM);
    var before: std.c.sigset_t = undefined;
    _ = std.c.pthread_sigmask(std.c.SIG.UNBLOCK, &alarm_only, &before);
    _ = std.c.alarm(limits.tunnel_login_seconds_max);
    return before;
}

/// Ends the bound, and waits for a timeout that fired to finish ending the session, so the
/// caller's own close of it comes after, and for a signal that is ending the command to end
/// it, so no line of the login's comes out under the signal's. Whether the timeout fired is
/// `login_timed_out`.
fn disarmLoginTimeout(mask_before: std.c.sigset_t) void {
    _ = std.c.alarm(0);
    login_tunnel.store(0, .seq_cst);
    while (closing.load(.seq_cst) != .none or stop_requested.load(.seq_cst)) {
        const pause: std.c.timespec = .{ .sec = 0, .nsec = 20 * std.time.ns_per_ms };
        _ = std.c.nanosleep(&pause, null);
    }
    const default: std.posix.Sigaction = .{
        .handler = .{ .handler = std.posix.SIG.DFL },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    std.posix.sigaction(.ALRM, &default, null);
    var restored = mask_before;
    _ = std.c.pthread_sigmask(std.c.SIG.SETMASK, &restored, &restored);
}

/// A port nothing listens on now, for the session to listen on. Another program taking it
/// first makes the session fail to open, which the command reports.
fn freePort(io: std.Io) !u16 {
    const any = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var listener = try any.listen(io, .{});
    defer listener.deinit(io);
    return listener.socket.address.getPort();
}

/// Ctrl-C, a stop, a closed terminal, and Ctrl-\, whose default would leave the session open.
const handled_signals = [_]std.posix.SIG{ .INT, .TERM, .HUP, .QUIT };

/// Whether the operator agrees to apply the change just printed. An environment that
/// `confirms_apply` asks them on `out` to type its name, and reads one line from `in`;
/// anything else, or the end of the input, is a no. Any other environment agrees.
pub fn confirmApply(environment: Environment, in: *std.Io.Reader, out: *std.Io.Writer) !bool {
    if (!environment.confirms_apply) return true;
    try out.print("Type {t} to apply this to {t}: ", .{ environment.name, environment.name });
    try out.flush();
    const line = in.takeDelimiter('\n') catch |err| switch (err) {
        // A line longer than any answer is not the answer.
        error.StreamTooLong => return false,
        error.ReadFailed => return err,
    } orelse return false;
    const answer = std.mem.trimEnd(u8, line, "\r");
    return std.mem.eql(u8, answer, @tagName(environment.name));
}

test "prod's --apply goes ahead only when the operator types prod" {
    const prod = get(.prod);
    const cases = [_]struct { typed: []const u8, agreed: bool }{
        .{ .typed = "prod\n", .agreed = true },
        .{ .typed = "prod\r\n", .agreed = true },
        .{ .typed = "prod", .agreed = true },
        .{ .typed = "yes\n", .agreed = false },
        .{ .typed = "PROD\n", .agreed = false },
        .{ .typed = " prod\n", .agreed = false },
        .{ .typed = "\n", .agreed = false },
        .{ .typed = "", .agreed = false },
    };
    for (cases) |case| {
        var source: std.Io.Reader = .fixed(case.typed);
        var out_buffer: [128]u8 = undefined;
        var out: std.Io.Writer = .fixed(&out_buffer);
        try std.testing.expectEqual(case.agreed, try confirmApply(prod, &source, &out));
        try std.testing.expectEqualStrings("Type prod to apply this to prod: ", out.buffered());
    }
}

test "dev's --apply asks nothing" {
    var source: std.Io.Reader = .fixed("");
    var out_buffer: [16]u8 = undefined;
    var out: std.Io.Writer = .fixed(&out_buffer);
    try std.testing.expect(try confirmApply(get(.dev), &source, &out));
    try std.testing.expectEqual(0, out.buffered().len);
}

test "an environment is dev or prod, spelled exactly" {
    try std.testing.expectEqual(.dev, parseName("dev").?);
    try std.testing.expectEqual(.prod, parseName("prod").?);
    try std.testing.expectEqual(null, parseName("Dev"));
    try std.testing.expectEqual(null, parseName("production"));
    for (std.enums.values(Name)) |name| {
        const base_url = get(name).base_url;
        assert(base_url[base_url.len - 1] != '/');
    }
}
