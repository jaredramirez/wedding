//! `wedding-release`: the deploy's commands, run on the server as root by Systems Manager.
//!
//! - `migrate` applies the pending migrations and makes the query role what `wedding query`
//!   needs; `migrate --status` lists what is pending and changes nothing. Each reads its
//!   settings from the file `--env-file` names, the one the service reads, or else from the
//!   process's environment.
//! - `sync-env` writes that file from Parameter Store, through the `aws` CLI.
//! - `activate` points `/opt/wedding/current` at a release, restarts the service, checks
//!   `/healthz`, and goes back to the release before when the check fails.

const std = @import("std");
const assert = std.debug.assert;
const core = @import("core");
const db = @import("db");
const aws = @import("aws");
const config_module = @import("config");

const limits = core.limits;

const usage =
    \\usage: wedding-release [--env-file <path>] migrate [--status]
    \\       wedding-release sync-env [--output <path>] [--owner-output <path>]
    \\       wedding-release activate <commit> [--root <dir>] [--service <name>]
    \\           [--health-url <url>] [--systemctl <program>]
    \\           [--health-seconds <n>] [--settle-seconds <n>]
    \\
    \\  migrate            as the schema's owner, apply each migration the database is missing,
    \\                     in order, and make the roles wedding_app and wedding_query and
    \\                     the app's grants what the programs need
    \\  migrate --status   list the migrations the database is missing, and change nothing
    \\  sync-env           write the service's env file, default /etc/wedding/env, and the
    \\                     owner's, default /etc/wedding/owner.env, from Parameter Store
    \\  activate           make /opt/wedding/releases/<commit> the running release, or go back
    \\
    \\--env-file reads the settings from that file, and from nowhere else.
    \\
;

/// Where the service reads its environment, and `sync-env` writes it by default.
pub const env_file_path = "/etc/wedding/env";
/// Where `sync-env` writes the schema owner's login and the login roles' passwords, which
/// only `wedding-release --env-file /etc/wedding/owner.env migrate` reads.
pub const owner_file_path = "/etc/wedding/owner.env";

/// The exit status when descriptor 0, 1 or 2 is closed at the start: outside every command's
/// own, so exit 1 from `activate` always means it rolled back.
pub const descriptor_refusal_status = 4;

const Command = union(enum) {
    migrate,
    status,
    sync_env: SyncEnv,
    activate: Activate,
};

pub fn main(init: std.process.Init) !void {
    // Its own status, outside `activate`'s 0 to 3, so the deploy cannot read it as one of those.
    config_module.requireStandardDescriptors("wedding-release", descriptor_refusal_status);
    aws.defaultChildSignal();
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());

    var stdout_buffer: [limits.tool_output_buffer_bytes_max]u8 = undefined;
    var stdout_writer: LossyWriter = .init(io, .stdout(), &stdout_buffer);
    const stdout = &stdout_writer.interface;

    var invocation: Invocation = .{};
    const command = parseCommand(args[1..], &invocation) orelse {
        stdout.writeAll(usage) catch unreachable;
        stdout.flush() catch unreachable;
        std.process.exit(2);
    };
    const status: u8 = switch (command) {
        .migrate, .status => try runMigrate(init, stdout, command, invocation.env_file),
        .sync_env => |sync_env| try runSyncEnv(init, stdout, sync_env),
        .activate => |activate| runActivate(io, stdout, activate),
    };
    stdout.flush() catch unreachable;
    // `migrate --status`'s output is its whole result, so one it could not write is a failure.
    if (command == .status and status == 0 and stdout_writer.lost) {
        std.log.err("migrate --status: its output could not be written", .{});
        std.process.exit(1);
    }
    if (status != 0) std.process.exit(status);
}

/// Standard output for every command, on which a line that cannot be written, to an output
/// closed or full part-way, is dropped and the command goes on: the exit status, which the
/// deploy reads, is the outcome's, and a failed write never becomes exit 1, which `activate`
/// gives only for a rollback. Its writes never fail. `migrate --status` alone, whose output is
/// its result, reads `lost` and exits 1 when a write failed.
const LossyWriter = struct {
    io: std.Io,
    file: std.Io.File,
    interface: std.Io.Writer,
    /// Whether a write failed and its bytes were dropped.
    lost: bool = false,

    fn init(io: std.Io, file: std.Io.File, buffer: []u8) LossyWriter {
        return .{
            .io = io,
            .file = file,
            .interface = .{ .vtable = &.{ .drain = drain }, .buffer = buffer },
        };
    }

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const lossy: *LossyWriter = @alignCast(@fieldParentPtr("interface", w));
        lossy.put(w.buffered());
        w.end = 0;
        var written: usize = 0;
        for (data[0 .. data.len - 1]) |bytes| {
            lossy.put(bytes);
            written += bytes.len;
        }
        const last = data[data.len - 1];
        for (0..splat) |_| lossy.put(last);
        return written + last.len * splat;
    }

    fn put(lossy: *LossyWriter, bytes: []const u8) void {
        lossy.file.writeStreamingAll(lossy.io, bytes) catch {
            lossy.lost = true;
        };
    }
};

/// What the words before the command gave.
const Invocation = struct {
    env_file: ?[]const u8 = null,
};

fn parseCommand(all_args: []const [:0]const u8, invocation: *Invocation) ?Command {
    var args = all_args;
    if (args.len >= 2 and std.mem.eql(u8, args[0], "--env-file")) {
        invocation.env_file = args[1];
        args = args[2..];
    }
    if (args.len == 0) return null;
    const rest = args[1..];
    if (std.mem.eql(u8, args[0], "migrate")) {
        if (rest.len == 0) return .migrate;
        if (rest.len == 1 and std.mem.eql(u8, rest[0], "--status")) return .status;
        return null;
    }
    // Neither reads a setting, so a file given to them would be ignored; say so instead.
    if (invocation.env_file != null) return null;
    if (std.mem.eql(u8, args[0], "sync-env")) {
        return .{ .sync_env = parseSyncEnv(rest) orelse return null };
    }
    if (std.mem.eql(u8, args[0], "activate")) {
        return .{ .activate = parseActivate(rest) orelse return null };
    }
    return null;
}

fn fail(w: *std.Io.Writer, comptime format: []const u8, args: anytype) !u8 {
    try w.print("wedding-release: " ++ format, args);
    return 1;
}

/// The memory the env file and the map read from it take, filled with zeros once the command
/// is done with them, since they hold the database password, `SECRET_KEY` and the Resend key.
const EnvMemory = struct {
    file: [limits.env_file_bytes_max + 1]u8,
    /// The map copies every name and value, and grows its arrays as it goes.
    map: [4 * limits.env_file_bytes_max]u8,

    fn wipe(memory: *EnvMemory) void {
        std.crypto.secureZero(u8, &memory.file);
        std.crypto.secureZero(u8, &memory.map);
    }
};

/// The settings `migrate` reads: the env file's alone when `env_file` names one, so a variable
/// the file does not set is not set, whatever the process's environment holds; else the
/// process's environment. On a refusal it has written one line and returns null.
fn loadSettings(
    io: std.Io,
    w: *std.Io.Writer,
    process_env: *const std.process.Environ.Map,
    env_file: ?[]const u8,
    memory: *EnvMemory,
    fixed: *std.heap.FixedBufferAllocator,
    map: *std.process.Environ.Map,
) !?*const std.process.Environ.Map {
    const path = env_file orelse return process_env;
    const text = std.Io.Dir.cwd().readFile(io, path, &memory.file) catch |err| {
        _ = try fail(w, "--env-file {s}: cannot read it: {t}\n", .{ path, err });
        return null;
    };
    if (text.len == memory.file.len) {
        _ = try fail(w, "--env-file {s}: longer than {d} bytes\n", .{
            path,
            limits.env_file_bytes_max,
        });
        return null;
    }
    fixed.* = .init(&memory.map);
    map.* = .init(fixed.allocator());
    var problem: config_module.EnvFileProblem = undefined;
    config_module.parseEnvFile(text, map, &problem) catch |err| switch (err) {
        error.Invalid => {
            _ = try fail(
                w,
                "--env-file {s}: line {d} {s}\n",
                .{ path, problem.line, problem.reason },
            );
            return null;
        },
        // The map holds what the file does, with room to spare.
        error.OutOfMemory => unreachable,
    };
    return map;
}

fn runMigrate(
    init: std.process.Init,
    w: *std.Io.Writer,
    command: Command,
    env_file: ?[]const u8,
) !u8 {
    const memory = try init.gpa.create(EnvMemory);
    defer init.gpa.destroy(memory);
    defer memory.wipe();
    var fixed: std.heap.FixedBufferAllocator = undefined;
    var map: std.process.Environ.Map = undefined;
    const loaded = loadSettings(init.io, w, init.environ_map, env_file, memory, &fixed, &map);
    const env = try loaded orelse return 1;
    // The schema's owner, and none of the server's settings, so it runs before they are right.
    var problem: config_module.Problem = undefined;
    const config = config_module.parseForOwner(env, &problem) catch {
        return fail(w, "configuration: {s} {s}\n", .{ problem.variable, problem.reason });
    };
    // Only `migrate` gives the login roles their passwords, and it checks them before it
    // connects.
    var passwords: [2][]const u8 = .{ "", "" };
    if (command == .migrate) {
        passwords[0] = config_module.appPassword(env, &problem) orelse {
            return fail(w, "configuration: {s} {s}\n", .{ problem.variable, problem.reason });
        };
        passwords[1] = config_module.queryPassword(env, &problem) orelse {
            return fail(w, "configuration: {s} {s}\n", .{ problem.variable, problem.reason });
        };
    }
    var storage: db.connect.Storage = undefined;
    var url_problem: db.connect.Problem = undefined;
    const target: db.connect.Target = .{ .config = &config, .program = .@"wedding-release" };
    const options = db.connect.options(target, &storage, &url_problem) catch {
        return fail(w, "DATABASE_OWNER_URL: {s}\n", .{url_problem.message()});
    };
    var refusal: db.connect.Refusal = undefined;
    var conn = db.connect.open(init.io, init.gpa, options, &refusal) catch {
        return fail(w, "cannot connect to the database: {f}\n", .{&refusal});
    };
    defer conn.deinit();
    // Each has written what failed and why as one line.
    if (command == .status) {
        _ = db.migrate.status(&conn, w) catch return 1;
        return 0;
    }
    const now_us = std.Io.Timestamp.now(init.io, .real).toMicroseconds();
    _ = db.migrate.migrate(&conn, .fromMicroseconds(now_us), w) catch return 1;
    var salts: [2][db.migrate.scram_salt_bytes]u8 = undefined;
    init.io.randomSecure(std.mem.asBytes(&salts)) catch |err| {
        return fail(w, "no random bytes for the roles' salts: {t}\n", .{err});
    };
    db.migrate.ensureRoles(&conn, .{
        .app = passwords[0],
        .query = passwords[1],
        .app_salt = &salts[0],
        .query_salt = &salts[1],
    }, w) catch return 1;
    return 0;
}

const SyncEnv = struct {
    output: []const u8 = env_file_path,
    owner_output: []const u8 = owner_file_path,
};

fn parseSyncEnv(args: []const [:0]const u8) ?SyncEnv {
    var sync_env: SyncEnv = .{};
    var index: usize = 0;
    while (index + 1 < args.len) : (index += 2) {
        if (std.mem.eql(u8, args[index], "--output")) {
            sync_env.output = args[index + 1];
        } else if (std.mem.eql(u8, args[index], "--owner-output")) {
            sync_env.owner_output = args[index + 1];
        } else return null;
    }
    if (index != args.len or std.mem.eql(u8, sync_env.output, sync_env.owner_output)) return null;
    return sync_env;
}

const parameters = aws.production.parameters;

/// Every parameter `sync-env` reads, in the order it asks for them.
const synced = [_]aws.Wanted{
    parameters.database_host,
    parameters.owner_password,
    parameters.app_password,
    parameters.query_password,
    parameters.secret_key,
    parameters.resend_api_key,
    parameters.email_from,
    parameters.email_daily_cap,
};
const Synced = enum {
    database_host,
    owner_password,
    app_password,
    query_password,
    secret_key,
    resend_api_key,
    email_from,
    email_daily_cap,
};
comptime {
    for (std.enums.values(Synced), synced) |field, wanted| {
        assert(std.mem.eql(u8, @field(parameters, @tagName(field)).name, wanted.name));
    }
}

/// Where the server finds the certificate bundle RDS's certificate chains to. cloud-init
/// downloads it there, from AWS's published global bundle.
pub const server_ca_file = "/etc/wedding/rds-global-bundle.pem";

/// The variable each parameter becomes, for a refusal that names a variable.
fn parameterOf(variable: []const u8) []const u8 {
    const table = [_]struct { []const u8, []const u8 }{
        .{ "DATABASE_URL", parameters.app_password.name },
        .{ "DATABASE_OWNER_URL", parameters.owner_password.name },
        .{ "DATABASE_APP_PASSWORD", parameters.app_password.name },
        .{ "DATABASE_QUERY_PASSWORD", parameters.query_password.name },
        .{ "SECRET_KEY", parameters.secret_key.name },
        .{ "RESEND_API_KEY", parameters.resend_api_key.name },
        .{ "EMAIL_FROM", parameters.email_from.name },
        .{ "EMAIL_DAILY_CAP", parameters.email_daily_cap.name },
    };
    for (table) |entry| if (std.mem.eql(u8, entry[0], variable)) return entry[1];
    return "none: it is written by sync-env itself";
}

fn runSyncEnv(init: std.process.Init, w: *std.Io.Writer, sync_env: SyncEnv) !u8 {
    const io = init.io;
    const gpa = init.gpa;
    const memory = try gpa.create(aws.Memory);
    defer gpa.destroy(memory);
    defer std.crypto.secureZero(u8, &memory.bytes);
    const env_memory = try gpa.create(EnvMemory);
    defer gpa.destroy(env_memory);
    defer env_memory.wipe();
    const owner_memory = try gpa.create(EnvMemory);
    defer gpa.destroy(owner_memory);
    defer owner_memory.wipe();

    var failure: aws.Failure = .{};
    var args_buffer: [limits.aws_args_max][]const u8 = undefined;
    const call: aws.Call = .{
        .what = "ssm get-parameters",
        .args = aws.getParametersArgs(&args_buffer, &synced),
    };
    var values: [synced.len][]const u8 = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&memory.bytes);
    const text = aws.run(io, .{}, call, fixed.allocator(), &failure) catch {
        return fail(w, "sync-env: {s}; {s} and {s} are unchanged\n", .{
            failure.message(),
            sync_env.output,
            sync_env.owner_output,
        });
    };
    // The answer is parsed into the memory it was read into, so it is copied out first.
    const answer = try gpa.dupe(u8, text);
    defer gpa.free(answer);
    defer std.crypto.secureZero(u8, answer);
    fixed.reset();
    aws.parseParameters(answer, &synced, &values, fixed.allocator(), &failure) catch {
        return fail(w, "sync-env: {s}; {s} and {s} are unchanged\n", .{
            failure.message(),
            sync_env.output,
            sync_env.owner_output,
        });
    };
    var service_writer: std.Io.Writer = .fixed(&env_memory.file);
    var owner_writer: std.Io.Writer = .fixed(&owner_memory.file);
    const files: Files = .{ .service = &service_writer, .owner = &owner_writer };
    const unchanged = "sync-env: {s} and {s} are unchanged\n";
    if (try renderEnvFiles(files, &values, w)) {
        return fail(w, unchanged, .{ sync_env.output, sync_env.owner_output });
    }
    const service = service_writer.buffered();
    const owner = owner_writer.buffered();
    if (!try checkRendered(service, owner, env_memory, w)) {
        return fail(w, unchanged, .{ sync_env.output, sync_env.owner_output });
    }
    return writeEnvFiles(io, w, sync_env, service, owner);
}

/// Writes both files whole, the owner's first: a run stopped between the two leaves the
/// service's file as it was, and `migrate`, which reads the owner's, gives the roles the
/// passwords the service's new file will hold on the next run.
fn writeEnvFiles(
    io: std.Io,
    w: *std.Io.Writer,
    sync_env: SyncEnv,
    service: []const u8,
    owner: []const u8,
) !u8 {
    writeWhole(io, sync_env.owner_output, owner) catch |err| {
        return fail(w, "sync-env: cannot write {s}: {t}{s}; the file there, if any, is whole, " ++
            "old or new, and {s} is unchanged\n", .{
            sync_env.owner_output,
            err,
            concurrentRun(err),
            sync_env.output,
        });
    };
    writeWhole(io, sync_env.output, service) catch |err| {
        return fail(w, "sync-env: cannot write {s}: {t}{s}; the file there, if any, is whole, " ++
            "old or new\n", .{ sync_env.output, err, concurrentRun(err) });
    };
    try w.print("sync-env: wrote {s} and {s}, mode 0600, from {d} parameters\n", .{
        sync_env.output,
        sync_env.owner_output,
        synced.len,
    });
    return 0;
}

/// What a `<path>.new` made between `writeWhole`'s removal and its `O_EXCL` create, or gone
/// before its rename, means: most likely another `sync-env` writing the same file. Deploys
/// run one at a time, which 7b's workflow enforces with a concurrency group, and no lock
/// stands in for that.
fn concurrentRun(err: anyerror) []const u8 {
    if (err != error.PathAlreadyExists and err != error.NewFileGone) return "";
    return " (another sync-env may be running; deploys run one at a time)";
}

const Files = struct { service: *std.Io.Writer, owner: *std.Io.Writer };

/// Writes the service's env file and the owner's, each value checked to be one
/// `config.parseEnvFile` and systemd read as it is. Returns whether it refused one, having said
/// which parameter on `out`.
fn renderEnvFiles(
    files: Files,
    values: *const [synced.len][]const u8,
    out: *std.Io.Writer,
) !bool {
    if (try refuseValues(values, out)) return true;
    const host = values[@backingInt(Synced.database_host)];
    const lead = "# Written by wedding-release sync-env from Parameter Store. Each run replaces " ++
        "it whole.\n";
    const service = files.service;
    try service.writeAll(lead);
    try service.writeAll("# The service's environment: the app role's login, and nothing that " ++
        "can change the schema.\n");
    try writeUrl(
        service,
        "DATABASE_URL",
        db.migrate.app_role,
        values[@backingInt(Synced.app_password)],
        host,
    );
    try service.print("DATABASE_CA_FILE={s}\nBASE_URL={s}\nMAILER=resend\nCOOKIE_SECURE=true\n", .{
        server_ca_file,
        aws.production.base_url,
    });
    const service_values = [_]struct { []const u8, Synced }{
        .{ "SECRET_KEY", .secret_key },
        .{ "RESEND_API_KEY", .resend_api_key },
        .{ "EMAIL_FROM", .email_from },
        .{ "EMAIL_DAILY_CAP", .email_daily_cap },
    };
    for (service_values) |entry| {
        try service.print("{s}={s}\n", .{ entry[0], values[@backingInt(entry[1])] });
    }
    const owner = files.owner;
    try owner.writeAll(lead);
    try owner.writeAll("# wedding-release migrate's alone: the schema owner's login and the " ++
        "login roles' passwords.\n");
    try writeUrl(
        owner,
        "DATABASE_OWNER_URL",
        aws.production.owner_user,
        values[@backingInt(Synced.owner_password)],
        host,
    );
    try owner.print("DATABASE_CA_FILE={s}\n" ++
        "DATABASE_APP_PASSWORD={s}\nDATABASE_QUERY_PASSWORD={s}\n", .{
        server_ca_file,
        values[@backingInt(Synced.app_password)],
        values[@backingInt(Synced.query_password)],
    });
    return false;
}

/// Says on `out` which parameter's value cannot go in an env file as it is, and returns
/// whether one cannot.
fn refuseValues(values: *const [synced.len][]const u8, out: *std.Io.Writer) !bool {
    const as_is = [_]Synced{ .secret_key, .resend_api_key, .email_from, .email_daily_cap };
    for (as_is) |index| {
        if (config_module.isEnvFileValue(values[@backingInt(index)])) continue;
        try out.print("wedding-release: sync-env: parameter {s}: its value {s}\n", .{
            synced[@backingInt(index)].name,
            config_module.env_file_value_rule["has a value that ".len..],
        });
        return true;
    }
    if (!aws.isHostName(values[@backingInt(Synced.database_host)])) {
        try out.print("wedding-release: sync-env: parameter {s}: not a host name of lowercase " ++
            "letters, digits, dots and hyphens\n", .{parameters.database_host.name});
        return true;
    }
    for ([_]Synced{ .owner_password, .app_password, .query_password }) |index| {
        if (config_module.isPassword(values[@backingInt(index)])) continue;
        try out.print("wedding-release: sync-env: parameter {s}: must be {d} to {d} printable " ++
            "characters with no space, quote, backslash, backtick or dollar sign\n", .{
            synced[@backingInt(index)].name,
            limits.password_bytes_min,
            limits.password_bytes_max,
        });
        return true;
    }
    return false;
}

fn writeUrl(
    w: *std.Io.Writer,
    variable: []const u8,
    user: []const u8,
    password: []const u8,
    host: []const u8,
) !void {
    try w.print("{s}=postgresql://{s}:{f}@{s}:{d}/{s}?sslmode=verify-full\n", .{
        variable,
        user,
        PercentEncoded{ .text = password },
        host,
        aws.production.database_port,
        aws.production.database_name,
    });
}

/// Reads each file back as `--env-file` and the server will, and checks that the server takes
/// every setting in the service's and `migrate` every one in the owner's. Says which parameter
/// is wrong when not.
fn checkRendered(
    service: []const u8,
    owner: []const u8,
    memory: *EnvMemory,
    w: *std.Io.Writer,
) !bool {
    var problem: config_module.Problem = undefined;
    {
        var fixed: std.heap.FixedBufferAllocator = .init(&memory.map);
        var map: std.process.Environ.Map = .init(fixed.allocator());
        var file_problem: config_module.EnvFileProblem = undefined;
        // Every value was checked as it was written.
        config_module.parseEnvFile(service, &map, &file_problem) catch unreachable;
        _ = config_module.parse(&map, &problem) catch return refuseRendered(w, problem);
    }
    var fixed: std.heap.FixedBufferAllocator = .init(&memory.map);
    var map: std.process.Environ.Map = .init(fixed.allocator());
    var file_problem: config_module.EnvFileProblem = undefined;
    config_module.parseEnvFile(owner, &map, &file_problem) catch unreachable;
    _ = config_module.parseForOwner(&map, &problem) catch return refuseRendered(w, problem);
    if (config_module.appPassword(&map, &problem) == null) return refuseRendered(w, problem);
    if (config_module.queryPassword(&map, &problem) == null) return refuseRendered(w, problem);
    return true;
}

fn refuseRendered(w: *std.Io.Writer, problem: config_module.Problem) !bool {
    try w.print("wedding-release: sync-env: it would be refused: {s} {s}; parameter {s}\n", .{
        problem.variable,
        problem.reason,
        parameterOf(problem.variable),
    });
    return false;
}

/// `text` with every byte but RFC 3986's unreserved ones percent-encoded, as a URL's
/// password must be.
const PercentEncoded = struct {
    text: []const u8,

    pub fn format(encoded: PercentEncoded, w: *std.Io.Writer) std.Io.Writer.Error!void {
        for (encoded.text) |c| {
            const mark = std.mem.findScalar(u8, "-._~", c) != null;
            const unreserved = std.ascii.isAlphanumeric(c) or mark;
            if (unreserved) try w.writeByte(c) else try w.print("%{X:0>2}", .{c});
        }
    }
};

/// Writes `bytes` to `path` whole or not at all, readable by its owner alone: into
/// `<path>.new`, made afresh with mode 0600, synced, renamed over `path`, and the directory
/// synced, so a crash or a kill at any point leaves the old file or the new one. Whatever is at
/// `<path>.new` first is removed, a link there included, which is removed and not followed;
/// one that appears between the two is refused. A failure removes `<path>.new`, which holds the
/// secrets; only a killed run leaves it, mode 0600, for the next run to remove.
fn writeWhole(io: std.Io, path: []const u8, bytes: []const u8) !void {
    if (path.len + ".new".len > limits.release_path_bytes_max) return error.NameTooLong;
    const dir_path = std.fs.path.dirname(path) orelse ".";
    const base = std.fs.path.basename(path);
    // Not `O_PATH`, which `openDir` uses unless asked to iterate, since `fsync` needs more.
    var dir = try std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true });
    defer dir.close(io);
    var name_buffer: [limits.release_path_bytes_max]u8 = undefined;
    const temporary = try std.fmt.bufPrint(&name_buffer, "{s}.new", .{base});
    dir.deleteFile(io, temporary) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };
    const owner_only: std.Io.File.Permissions = .fromMode(0o600);
    // `O_EXCL` with `O_CREAT` fails on any name that exists, a link included, and follows none.
    const file = try dir.createFile(io, temporary, .{
        .permissions = owner_only,
        .exclusive = true,
    });
    errdefer dir.deleteFile(io, temporary) catch |err| {
        std.log.err("cannot remove {s}/{s}, which holds secrets: {t}", .{
            dir_path,
            temporary,
            err,
        });
    };
    {
        defer file.close(io);
        // The umask may have taken bits the mode asked for; it takes none from a chmod.
        try file.setPermissions(io, owner_only);
        try file.writeStreamingAll(io, bytes);
        try file.sync(io);
    }
    // `dir` is open, so the one name that can be missing is the `.new`: another run removed it.
    dir.rename(temporary, dir, base, io) catch |err| return switch (err) {
        error.FileNotFound => error.NewFileGone,
        else => err,
    };
    try syncDirectory(dir);
}

/// So the rename that put a file in `dir` survives a crash.
fn syncDirectory(dir: std.Io.Dir) !void {
    switch (std.posix.errno(std.posix.system.fsync(dir.handle))) {
        .SUCCESS => {},
        else => |errno| {
            std.log.err("fsync of a directory: errno {t}", .{errno});
            return error.DirectorySyncFailed;
        },
    }
}

const Activate = struct {
    /// The release to make current: `<root>/releases/<commit>/`.
    commit: []const u8,
    root: []const u8 = "/opt/wedding",
    service: []const u8 = "wedding-server",
    health: Health = .{},
    systemctl: []const u8 = "systemctl",
    /// How long the release has to answer, and then to keep answering.
    health_seconds: u32 = limits.activate_health_seconds_max,
    settle_seconds: u32 = limits.activate_settle_seconds,
};

/// `http://127.0.0.1:<port><path>`, the only form `--health-url` takes, since the server binds
/// to 127.0.0.1 alone.
const Health = struct {
    port: u16 = 8080,
    path: []const u8 = "/healthz",

    fn parse(text: []const u8) ?Health {
        const prefix = "http://127.0.0.1:";
        if (!std.mem.startsWith(u8, text, prefix)) return null;
        const rest = text[prefix.len..];
        const slash = std.mem.findScalar(u8, rest, '/') orelse return null;
        const port = std.fmt.parseInt(u16, rest[0..slash], 10) catch return null;
        const path = rest[slash..];
        if (port == 0 or path.len > 256) return null;
        for (path) |c| if (c <= ' ' or c > '~') return null;
        return .{ .port = port, .path = path };
    }
};

fn parseActivate(args: []const [:0]const u8) ?Activate {
    if (args.len == 0 or !isCommit(args[0])) return null;
    var activate: Activate = .{ .commit = args[0] };
    var index: usize = 1;
    while (index + 1 < args.len) : (index += 2) {
        const name = args[index];
        const value = args[index + 1];
        if (std.mem.eql(u8, name, "--root")) {
            activate.root = value;
        } else if (std.mem.eql(u8, name, "--service")) {
            activate.service = value;
        } else if (std.mem.eql(u8, name, "--health-url")) {
            activate.health = Health.parse(value) orelse return null;
        } else if (std.mem.eql(u8, name, "--systemctl")) {
            activate.systemctl = value;
        } else if (std.mem.eql(u8, name, "--health-seconds")) {
            activate.health_seconds = parseSeconds(value, limits.activate_health_seconds_max) orelse
                return null;
        } else if (std.mem.eql(u8, name, "--settle-seconds")) {
            activate.settle_seconds = parseSeconds(value, limits.activate_settle_seconds) orelse
                return null;
        } else return null;
    }
    if (index != args.len) return null;
    if (activate.root.len > limits.release_path_bytes_max / 2) return null;
    return activate;
}

/// At most `max`, so a test may wait less than a deploy does and never more.
fn parseSeconds(text: []const u8, max: u32) ?u32 {
    const seconds = std.fmt.parseInt(u32, text, 10) catch return null;
    return if (seconds >= 1 and seconds <= max) seconds else null;
}

/// 7 to 64 lowercase hex digits, as `-Dbuild-id` and the release's directory are named.
fn isCommit(text: []const u8) bool {
    if (text.len < 7 or text.len > 64) return false;
    for (text) |c| if (!std.ascii.isDigit(c) and !(c >= 'a' and c <= 'f')) return false;
    return true;
}

/// `activate`'s exit status, which the deploy job reads.
const Outcome = enum(u8) {
    /// The new release is current and answers.
    live = 0,
    /// It failed its check, and the release before it is current again and answers.
    rolled_back = 1,
    /// Refused or stopped before `current` moved, so the site is as it was.
    refused = 2,
    /// After `current` moved, no release is proved to answer: the new one failed its check
    /// and there was none before it, or the one before failed its check too, or it stopped.
    down = 3,
};

const release_dir = "releases";
const current_link = "current";
/// The release `current` pointed at before `activate` moved it, which a rollback goes back
/// to. Kept across runs, so a second run after one killed half-way still knows it.
const previous_link = "previous";

/// An error before `current` moves is exit 2, the site as it was; after, exit 3, since every
/// such error comes before the check that proves a release answers, or in it.
fn runActivate(io: std.Io, w: *std.Io.Writer, activate: Activate) u8 {
    var moved = false;
    const outcome = activateRelease(io, w, activate, &moved) catch |err| {
        if (!moved) {
            say(w, "wedding-release: activate: stopped before anything changed: {t}\n", .{err});
            return @backingInt(Outcome.refused);
        }
        say(w, "wedding-release: activate: stopped: {t}; run it again, which is safe\n", .{err});
        return @backingInt(Outcome.down);
    };
    return @backingInt(outcome);
}

/// Prints one line of `activate`'s and sends it at once, so the deploy's log shows each step
/// as it happens, and a run killed part-way shows how far it got. A line that cannot be written
/// is dropped: the exit status, which the deploy reads, still says how it ended.
fn say(w: *std.Io.Writer, comptime format: []const u8, args: anytype) void {
    w.print(format, args) catch return;
    w.flush() catch return;
}

/// Sets `moved` just before `current` first moves.
fn activateRelease(io: std.Io, w: *std.Io.Writer, activate: Activate, moved: *bool) !Outcome {
    var root = std.Io.Dir.cwd().openDir(io, activate.root, .{ .iterate = true }) catch |err| {
        say(w, "wedding-release: activate: cannot open {s}: {t}\n", .{ activate.root, err });
        return .refused;
    };
    defer root.close(io);
    var new_buffer: [limits.release_path_bytes_max]u8 = undefined;
    const new = try std.fmt.bufPrint(&new_buffer, release_dir ++ "/{s}", .{activate.commit});
    if (!try isRelease(io, root, new)) {
        say(w, "wedding-release: activate: {s}/{s} holds no wedding-server\n", .{
            activate.root,
            new,
        });
        return .refused;
    }
    var current_buffer: [limits.release_path_bytes_max]u8 = undefined;
    const current = try readRelease(io, w, root, current_link, &current_buffer) orelse
        return .refused;
    var previous_buffer: [limits.release_path_bytes_max]u8 = undefined;
    var previous = try readRelease(io, w, root, previous_link, &previous_buffer) orelse
        return .refused;
    switch (current) {
        .release => |path| if (!std.mem.eql(u8, path, new)) {
            // Recorded before `current` moves, so a run killed after it still knows.
            try pointAt(io, root, previous_link, path, null);
            previous = current;
            try pointAt(io, root, current_link, new, moved);
        },
        .none => try pointAt(io, root, current_link, new, moved),
    }
    // Run again with `current` already at `new`, it restarts what is live, a change too.
    moved.* = true;
    say(w, "activate: {s} is current; restarting {s}\n", .{ new, activate.service });
    var reason: Reason = .{};
    if (try restartAndCheck(io, activate, &reason)) {
        say(w, "activate: {s} answers {s}\n", .{ new, activate.health.path });
        return .live;
    }
    say(w, "wedding-release: activate: {s} failed its check: {s}\n", .{ new, reason.text() });
    const back = switch (previous) {
        .release => |path| if (std.mem.eql(u8, path, new)) null else path,
        .none => null,
    } orelse {
        say(w, "wedding-release: activate: there is no release before it to go back to, " ++
            "so it stays current and the site is down\n", .{});
        return .down;
    };
    if (!try isRelease(io, root, back)) {
        say(w, "wedding-release: activate: {s}, the release before it, holds no " ++
            "wedding-server now, so {s} stays current and the site is down\n", .{ back, new });
        return .down;
    }
    try pointAt(io, root, current_link, back, moved);
    say(w, "activate: went back to {s}; restarting {s}\n", .{ back, activate.service });
    reason = .{};
    if (try restartAndCheck(io, activate, &reason)) {
        say(w, "activate: {s} answers {s} again\n", .{ back, activate.health.path });
        return .rolled_back;
    }
    say(w, "wedding-release: activate: {s} failed its check too: {s}; the site is down\n", .{
        back,
        reason.text(),
    });
    return .down;
}

/// Where a link in the root points: a release, or nowhere when there is no link.
const Pointer = union(enum) { none, release: []const u8 };

/// What the link `name` points at, or null when it is not a link `activate` makes, having
/// said so on `w`.
fn readRelease(
    io: std.Io,
    w: *std.Io.Writer,
    root: std.Io.Dir,
    name: []const u8,
    buffer: *[limits.release_path_bytes_max]u8,
) !?Pointer {
    const len = root.readLink(io, name, buffer) catch |err| switch (err) {
        error.FileNotFound => return .none,
        else => {
            say(w, "wedding-release: activate: {s} is not a link to a release: {t}; " ++
                "move it away by hand\n", .{ name, err });
            return null;
        },
    };
    const target = buffer[0..len];
    const prefix = release_dir ++ "/";
    if (!std.mem.startsWith(u8, target, prefix) or !isCommit(target[prefix.len..])) {
        say(w, "wedding-release: activate: {s} points at {s}, not a release; move it " ++
            "away by hand\n", .{ name, target });
        return null;
    }
    return .{ .release = target };
}

fn isRelease(io: std.Io, root: std.Io.Dir, release: []const u8) !bool {
    var path_buffer: [limits.release_path_bytes_max]u8 = undefined;
    const server = try std.fmt.bufPrint(&path_buffer, "{s}/wedding-server", .{release});
    const stat = root.statFile(io, server, .{}) catch return false;
    return stat.kind == .file;
}

/// Points the link `name` at `target`, in one rename, so it always points at one release or
/// the other, and syncs the directory. Sets `moved`, when given, once the link has moved: a
/// failure before leaves it as it was.
fn pointAt(
    io: std.Io,
    root: std.Io.Dir,
    name: []const u8,
    target: []const u8,
    moved: ?*bool,
) !void {
    var new_buffer: [64]u8 = undefined;
    const temporary = try std.fmt.bufPrint(&new_buffer, "{s}.new", .{name});
    root.deleteFile(io, temporary) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };
    try root.symLink(io, target, temporary, .{ .is_directory = true });
    try root.rename(temporary, root, name, io);
    if (moved) |flag| flag.* = true;
    try syncDirectory(root);
}

/// Why a check failed, in one line with no value in it.
const Reason = struct {
    buffer: [limits.aws_failure_bytes_max]u8 = undefined,
    len: usize = 0,

    fn set(reason: *Reason, comptime format: []const u8, args: anytype) void {
        var w: std.Io.Writer = .fixed(&reason.buffer);
        w.print(format, args) catch |err| switch (err) {
            // Cut short, it still says what failed.
            error.WriteFailed => {},
        };
        reason.len = w.end;
    }

    fn text(reason: *const Reason) []const u8 {
        return reason.buffer[0..reason.len];
    }
};

/// Restarts the service, then asks `/healthz` until it answers 200 or `health_seconds` pass,
/// then keeps asking for `settle_seconds`, each answer of which must be 200.
fn restartAndCheck(io: std.Io, activate: Activate, reason: *Reason) !bool {
    if (!try restart(io, activate, reason)) return false;
    const started = now(io);
    const answered = while (now(io) - started < activate.health_seconds * std.time.ms_per_s) {
        if (askHealth(io, activate.health, reason)) break true;
        try io.sleep(.fromMilliseconds(limits.activate_poll_ms), .awake);
    } else false;
    if (!answered) return false;
    const settling = now(io);
    while (now(io) - settling < activate.settle_seconds * std.time.ms_per_s) {
        try io.sleep(.fromMilliseconds(limits.activate_poll_ms), .awake);
        if (askHealth(io, activate.health, reason)) continue;
        var then: Reason = .{};
        then.set("it answered 200, then {s}", .{reason.text()});
        reason.* = then;
        return false;
    }
    return true;
}

/// Milliseconds on a clock that only goes forward.
fn now(io: std.Io) i64 {
    return @intCast(@divFloor(std.Io.Timestamp.now(io, .awake).toMicroseconds(), 1000));
}

fn restart(io: std.Io, activate: Activate, reason: *Reason) !bool {
    var fixed_buffer: [2 * limits.aws_error_bytes_max]u8 = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&fixed_buffer);
    const argv = [_][]const u8{ activate.systemctl, "restart", activate.service };
    const result = aws.runBounded(io, &argv, fixed.allocator(), .{
        .stdout_bytes_max = limits.aws_error_bytes_max / 2,
        .stderr_bytes_max = limits.aws_error_bytes_max / 2,
        .seconds_max = limits.activate_restart_seconds_max,
    }) catch |err| {
        reason.set(
            "{s} restart {s}: cannot run it: {t}",
            .{ activate.systemctl, activate.service, err },
        );
        return false;
    };
    if (result.term.success()) return true;
    reason.set("{s} restart {s}: {f}: {f}", .{
        activate.systemctl,
        activate.service,
        aws.Ended{ .term = result.term },
        aws.FirstLine{ .text = result.stderr },
    });
    return false;
}

/// Whether `/healthz` answers 200 within `limits.activate_request_seconds_max`.
fn askHealth(io: std.Io, health: Health, reason: *Reason) bool {
    const status = requestHealth(io, health) catch |err| {
        reason.set("GET {s}: no answer: {t}", .{ health.path, err });
        return false;
    };
    if (status == 200) return true;
    // 503: the database did not answer; 500: the clock is outside 2000 to 2099.
    reason.set("GET {s}: answered {d}", .{ health.path, status });
    return false;
}

/// The status `/healthz` answers, read within `limits.activate_request_seconds_max` of the
/// start: one deadline for the whole answer, so a server that sends a byte at a time cannot
/// hold it longer. The reads wait in `poll` and not on a socket timeout, whose `EAGAIN`
/// `std.Io` takes for a programmer's bug (design.md's Stack). The connect is to 127.0.0.1,
/// which answers or refuses at once.
fn requestHealth(io: std.Io, health: Health) !u16 {
    const deadline = now(io) + limits.activate_request_seconds_max * std.time.ms_per_s;
    const address = try std.Io.net.IpAddress.parse("127.0.0.1", health.port);
    const stream = try address.connect(io, .{ .mode = .stream });
    defer stream.close(io);
    var write_buffer: [512]u8 = undefined;
    var writer = stream.writer(io, &write_buffer);
    // Far less than a socket's send buffer, so it never waits.
    try writer.interface.print("GET {s} HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\n" ++
        "X-Forwarded-For: 127.0.0.1\r\nConnection: close\r\n\r\n", .{ health.path, health.port });
    try writer.interface.flush();
    var response: [limits.activate_response_bytes_max]u8 = undefined;
    var len: usize = 0;
    while (len < response.len and std.mem.find(u8, response[0..len], "\r\n") == null) {
        const left = deadline - now(io);
        if (left <= 0) return error.Timeout;
        var fds = [1]std.posix.pollfd{.{
            .fd = stream.socket.handle,
            .events = std.posix.POLL.IN,
            .revents = 0,
        }};
        if (try std.posix.poll(&fds, @intCast(left)) == 0) return error.Timeout;
        const got = try std.posix.read(stream.socket.handle, response[len..]);
        if (got == 0) break;
        len += got;
    }
    return parseStatus(response[0..len]) orelse error.NotHttp;
}

/// The status code of an HTTP/1.1 answer that starts `head`: `HTTP/1.1 `, three digits and a
/// space, as RFC 9112's status line has them.
fn parseStatus(head: []const u8) ?u16 {
    const prefix = "HTTP/1.1 ";
    if (head.len < prefix.len + 4 or !std.mem.startsWith(u8, head, prefix)) return null;
    const code = head[prefix.len..][0..3];
    if (head[prefix.len + 3] != ' ') return null;
    for (code) |c| if (!std.ascii.isDigit(c)) return null;
    return std.fmt.parseInt(u16, code, 10) catch unreachable;
}

test "the health check reads a status line's three digits and the space after them" {
    const cases = [_]struct { head: []const u8, status: ?u16 }{
        .{ .head = "HTTP/1.1 200 OK\r\n", .status = 200 },
        .{ .head = "HTTP/1.1 503 Service Unavailable\r\n", .status = 503 },
        .{ .head = "HTTP/1.1 2000 OK\r\n", .status = null },
        .{ .head = "HTTP/1.1 200\r\n", .status = null },
        .{ .head = "HTTP/1.1 20", .status = null },
        .{ .head = "HTTP/1.1 +20 OK\r\n", .status = null },
        .{ .head = "HTTP/1.0 200 OK\r\n", .status = null },
        .{ .head = "", .status = null },
    };
    for (cases) |case| try std.testing.expectEqual(case.status, parseStatus(case.head));
}

test "activate takes only a commit and the options it names" {
    const commit = "0123456789abcdef";
    try std.testing.expect(parseActivate(&.{commit}) != null);
    const full = parseActivate(&.{
        commit,         "--root",                        "/tmp/x",
        "--health-url", "http://127.0.0.1:9001/healthz", "--settle-seconds",
        "2",
    }).?;
    try std.testing.expectEqual(9001, full.health.port);
    try std.testing.expectEqual(2, full.settle_seconds);
    const refused = [_][]const [:0]const u8{
        &.{},
        &.{"main"},
        &.{"012345"},
        &.{ commit, "--root" },
        &.{ commit, "--health-url", "http://localhost:8080/healthz" },
        &.{ commit, "--health-url", "http://127.0.0.1:8080" },
        &.{ commit, "--settle-seconds", "0" },
        &.{ commit, "--health-seconds", "31" },
        &.{ commit, "--force", "yes" },
    };
    for (refused) |args| try std.testing.expectEqual(null, parseActivate(args));
}

test "a password goes into the URL percent-encoded" {
    var buffer: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buffer);
    try w.print("{f}", .{PercentEncoded{ .text = "a@b:c/d?e#f%g~h_i" }});
    try std.testing.expectEqualStrings("a%40b%3Ac%2Fd%3Fe%23f%25g~h_i", w.buffered());
}
const test_wanted = [_]aws.Wanted{
    .{ .name = "/w/host" },
    .{ .name = "/w/password", .secure = true },
};

fn expectParameters(text: []const u8, expected: ?[2][]const u8, reason: []const u8) !void {
    var memory: aws.Memory = .{};
    var fixed: std.heap.FixedBufferAllocator = .init(&memory.bytes);
    var failure: aws.Failure = .{};
    var values: [2][]const u8 = undefined;
    const parsed = aws.parseParameters(text, &test_wanted, &values, fixed.allocator(), &failure);
    if (expected) |want| {
        try parsed;
        try std.testing.expectEqualStrings(want[0], values[0]);
        try std.testing.expectEqualStrings(want[1], values[1]);
    } else {
        try std.testing.expectError(error.AwsFailed, parsed);
        try std.testing.expectEqualStrings(reason, failure.message());
    }
}

test "get-parameters' answer gives each value, in the order asked, whatever order it comes in" {
    try expectParameters(
        \\{"Parameters": [
        \\  {"Name": "/w/password", "Type": "SecureString", "Value": "p\u0040ss", "Version": 3},
        \\  {"Name": "/w/host", "Type": "String", "Value": "db.internal", "ARN": "x"}
        \\], "InvalidParameters": []}
    , .{ "db.internal", "p@ss" }, "");
}

test "a missing, empty, repeated or unencrypted secret parameter is refused by its name" {
    const host = "{\"Name\": \"/w/host\", \"Type\": \"String\", \"Value\": \"h\"}";
    try expectParameters("{\"Parameters\": [" ++ host ++ "], \"InvalidParameters\": " ++
        "[\"/w/password\"]}", null, "parameter /w/password: missing from Parameter Store, " ++
        "or this caller may not read it");
    try expectParameters("{\"Parameters\": [" ++ host ++ ", {\"Name\": \"/w/password\", " ++
        "\"Type\": \"String\", \"Value\": \"p\"}]}", null, "parameter /w/password: must be " ++
        "a SecureString");
    try expectParameters("{\"Parameters\": [{\"Name\": \"/w/host\", \"Type\": \"String\", " ++
        "\"Value\": \"\"}]}", null, "parameter /w/host: empty");
    try expectParameters("{\"Parameters\": [" ++ host ++ ", " ++ host ++ "]}", null, "parameter " ++
        "/w/host: answered twice");
}

test "an answer that is not the JSON expected is refused in one line" {
    try expectParameters("", null, "aws ssm get-parameters: the answer is not the JSON " ++
        "expected: UnexpectedEndOfInput");
    try expectParameters("{\"Parameters\": \"x\"}", null, "aws ssm get-parameters: the " ++
        "answer is not the JSON expected: UnexpectedToken");
    try expectParameters("[]", null, "aws ssm get-parameters: the answer is not the JSON " ++
        "expected: UnexpectedToken");
    const prefix = "{\"Parameters\": [{\"Name\": \"/w/host\", \"Type\": \"String\", \"Value\": \"";
    // One byte over the limit, between the prefix and `"}]}`.
    var long: [prefix.len + limits.aws_parameter_bytes_max + 1 + 4]u8 = undefined;
    @memcpy(long[0..prefix.len], prefix);
    @memset(long[prefix.len .. long.len - 4], 'a');
    @memcpy(long[long.len - 4 ..], "\"}]}");
    var buffer: [128]u8 = undefined;
    const reason = try std.fmt.bufPrint(&buffer, "parameter /w/host: longer than {d} bytes", .{
        limits.aws_parameter_bytes_max,
    });
    try expectParameters(&long, null, reason);
}

test "the server's id is the one running instance's, and zero or two are refused" {
    var memory: aws.Memory = .{};
    var fixed: std.heap.FixedBufferAllocator = .init(&memory.bytes);
    var failure: aws.Failure = .{};
    try std.testing.expectEqualStrings(
        "i-0123456789abcdef0",
        try aws.parseServerId("[\"i-0123456789abcdef0\"]\n", fixed.allocator(), &failure),
    );
    try std.testing.expectEqualStrings("i-89abcdef", try aws.parseServerId(
        "[\"i-89abcdef\"]",
        fixed.allocator(),
        &failure,
    ));
    const refused = [_][]const u8{ "[]", "[\"i-1\", \"i-2\"]", "[\"i-0123456789ABCDEF0\"]", "{}" };
    for (refused) |text| {
        try std.testing.expectError(
            error.AwsFailed,
            aws.parseServerId(text, fixed.allocator(), &failure),
        );
    }
    _ = try std.testing.expectError(
        error.AwsFailed,
        aws.parseServerId("[]", fixed.allocator(), &failure),
    );
    try std.testing.expect(std.mem.startsWith(u8, failure.message(), "no running server"));
}
