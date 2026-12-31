//! The environments every operator command takes, `dev` and `prod`, and what each needs that
//! is not secret. `dev` connects to the development database `DATABASE_URL` names. `prod`
//! reaches the production database through a Systems Manager tunnel, which comes with the
//! deploy, so until then a command given `prod` refuses. A command opens its `Session` here
//! and never asks which environment it has, so adding `prod`'s tunnel changes only this file.

const std = @import("std");
const assert = std.debug.assert;
const pg = @import("pg");
const core = @import("core");
const db = @import("db");
const config_module = @import("config");
const dev_db = @import("dev_db.zig");

const limits = core.limits;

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
        return .{
            .import = import,
            .scratch = scratch,
            .action_text = action_text,
            .changed = changed,
            .names = names,
            .guest_ids = guest_ids,
        };
    }

    pub fn deinit(buffers: *Buffers, gpa: std.mem.Allocator) void {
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
        // Before the command reads, writes or creates anything.
        if (!try isReady(parsed.environment, err)) return null;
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
    /// Whether `DATABASE_URL` must reach this checkout's development cluster, so a command
    /// given `dev` cannot reach a database with real guests.
    this_cluster_only: bool,
};

const environments = std.EnumArray(Name, Environment).init(.{
    .dev = .{
        .name = .dev,
        .base_url = "http://localhost:8080",
        .confirms_apply = false,
        .this_cluster_only = true,
    },
    .prod = .{
        .name = .prod,
        .base_url = "https://wedding.jaredramirez.omg.lol",
        .confirms_apply = true,
        .this_cluster_only = false,
    },
});

pub fn get(name: Name) Environment {
    return environments.get(name);
}

/// `dev` or `prod`, or null for anything else.
pub fn parseName(text: []const u8) ?Name {
    return std.meta.stringToEnum(Name, text);
}

/// A command's connection to an environment's database.
pub const Session = struct {
    environment: Environment,
    conn: pg.Conn,
    /// Where `close` keeps the server's last message, for the line a command that stops with
    /// `error.PG` ends on.
    failure: ?*Failure = null,

    pub fn close(session: *Session) void {
        const failure = session.failure orelse return session.conn.deinit();
        if (session.conn.err) |server| failure.keep(server.message);
        session.conn.deinit();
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
};

/// Whether a command can reach the environment `name`; when it cannot, a line on `err` says
/// why. `parseArgs` asks first, so a command given `prod` reads, writes and creates nothing.
fn isReady(name: Name, err: *std.Io.Writer) !bool {
    switch (name) {
        .dev => return true,
        .prod => {
            try err.writeAll("wedding: prod is not set up yet; it reaches the production " ++
                "database through the AWS tunnel, which the deploy adds\n");
            return false;
        },
    }
}

/// Connects to the database of the environment `name`. When it cannot, it says why in one
/// line on `context.err` and returns false.
pub fn open(context: OpenContext, name: Name, session: *Session) !bool {
    const environment = get(name);
    if (!try isReady(name, context.err)) return false;
    var problem: config_module.Problem = undefined;
    const config = config_module.parseForCommands(context.environ_map, &problem) catch {
        try context.err.print("wedding: {s} {s}\n", .{ problem.variable, problem.reason });
        return false;
    };
    if (environment.this_cluster_only) {
        // dev-db's reason, folded into this one line.
        var reason_buffer: [limits.cluster_reason_bytes_max]u8 = undefined;
        var reason: std.Io.Writer = .fixed(&reason_buffer);
        const check: dev_db.Context = .{
            .io = context.io,
            .w = &reason,
            .environ_map = context.environ_map,
        };
        const ours = dev_db.isThisCluster(context.gpa, check, &config) catch |err| switch (err) {
            // A reason too long for the buffer still refuses, with what fits.
            error.WriteFailed => false,
            else => return err,
        };
        if (!ours) {
            // Each of its reasons is one line.
            var said = std.mem.trimEnd(u8, reason.buffered(), "\n");
            if (std.mem.startsWith(u8, said, "dev-db: ")) said = said["dev-db: ".len..];
            try context.err.print("wedding: {t} reaches only this checkout's development " ++
                "cluster, running; ", .{name});
            if (said.len == 0) {
                try context.err.writeAll("start it with wedding dev-db\n");
            } else {
                try context.err.print("{s}\n", .{said});
            }
            return false;
        }
    }
    var storage: db.connect.Storage = undefined;
    var url_problem: db.connect.Problem = undefined;
    const target: db.connect.Target = .{ .config = &config, .program = .wedding };
    const options = db.connect.options(target, &storage, &url_problem) catch {
        try context.err.print("wedding: {s}\n", .{url_problem.message()});
        return false;
    };
    var refusal: db.connect.Refusal = undefined;
    const conn = db.connect.open(context.io, context.gpa, options, &refusal) catch {
        try context.err.print("wedding: cannot reach the {t} database; is wedding dev-db " ++
            "running? {f}\n", .{ name, &refusal });
        return false;
    };
    session.* = .{ .environment = environment, .conn = conn, .failure = context.failure };
    return true;
}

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
