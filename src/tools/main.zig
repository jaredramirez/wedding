//! `wedding`: the operator and development tool. This file picks the command.

const std = @import("std");
const lint = @import("lint.zig");
const fuzz = @import("fuzz.zig");
const dev_db = @import("dev_db.zig");
const smoke = @import("smoke.zig");
pub const env = @import("env.zig");
pub const changes = @import("changes.zig");
const reports = @import("reports.zig");
const import_list = @import("import.zig");
pub const send_invites = @import("send_invites.zig");
const core = @import("core");
const db = @import("db");
const config_module = @import("config");
const aws = @import("aws");
const limits = core.limits;

const usage =
    \\usage: wedding <command> [options]
    \\
    \\  lint               check the rules in implementing.md that a program can check
    \\  fuzz --runs <n>    run every fuzz test n times, such as 50K, and keep what fails
    \\  dev-db [stop|reset] run the development database in .dev/postgres/
    \\  smoke              drive the built server through the guest flow, JavaScript off
    \\
    \\Operator commands take an environment, dev or prod. AGENTS.md says when to run each.
    \\
    \\  report <env>                          counts per round: answers, plus-ones, dietary
    \\  parties <env> [--round <name>]        every party with its members and answers
    \\  unclaimed <env> [--invited-by <who>]  guests texted and not set up, for a nudge
    \\  link <env> <party> <name>             a guest's link
    \\  outbox <env>                          emails waiting or failing, and today's count
    \\  query <env> "<select ...>"            any read-only question, a JSON object per row;
    \\                                        name each column, as select 1, 2 repeats a key
    \\  export <env>                          every guest as CSV, under data/exports/
    \\  import <env> <file.csv> [--apply]     make the database match a guest list
    \\  send-invites <env> <round> [--invited-by <who>] [--send]
    \\  round <env> <name> [--open <date>] [--rsvp-by <date>] [--apply]
    \\  move-party <env> <party> <round> [--apply]
    \\  unlink-email <env> <email> [--apply]
    \\  reset-invite <env> <party> <name> [--apply]
    \\  set-rsvp <env> <party> <name> <yes|no|pending> [--apply]
    \\  plus-one <env> <party> <add|remove> <name> [--dietary <need>] [--apply]
    \\  retry-email <env> <id>|failed [--apply]   send a failed email again, or every one
    \\  tunnel prod                           hold a tunnel to the production database open
    \\
;

pub fn main(init: std.process.Init) !void {
    config_module.requireStandardDescriptors("wedding", 1);
    aws.defaultChildSignal();
    const gpa = init.gpa;
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());

    var stdout_buffer: [limits.tool_output_buffer_bytes_max]u8 = undefined;
    var stdout_writer = std.Io.File.stdout().writerStreaming(io, &stdout_buffer);
    const stdout = &stdout_writer.interface;
    var stderr_buffer: [limits.tool_output_buffer_bytes_max]u8 = undefined;
    var stderr_writer = std.Io.File.stderr().writerStreaming(io, &stderr_buffer);
    const stderr = &stderr_writer.interface;
    const output: Output = .{ .stdout = &stdout_writer, .stderr = &stderr_writer };

    const command = if (args.len >= 2) args[1] else "";
    const known = for (commands) |name| {
        if (std.mem.eql(u8, command, name)) break true;
    } else false;
    if (known and !isRepositoryRoot(io, std.Io.Dir.cwd())) {
        try stderr.print("wedding {s}: run it from the repository's root, the directory that " ++
            "holds build.zig.zon and whose .gitignore ignores /.dev/\n", .{command});
        try stderr.flush();
        std.process.exit(1);
    }
    // So the lines a command printed before failing with an error still reach the terminal.
    defer stdout.flush() catch |err| std.log.err("cannot write to standard output: {t}", .{err});
    const passed = if (std.mem.eql(u8, command, "lint"))
        try lint.run(gpa, io, std.Io.Dir.cwd(), stdout)
    else if (std.mem.eql(u8, command, "fuzz"))
        try fuzz.run(gpa, io, stdout, args[2..])
    else if (std.mem.eql(u8, command, "dev-db")) blk: {
        var buffers = try dev_db.Buffers.init(gpa);
        defer buffers.deinit(gpa);
        var scratch: std.heap.FixedBufferAllocator = .init(buffers.scratch);
        const context: dev_db.Context = .{ .io = io, .w = stdout, .environ_map = init.environ_map };
        break :blk try dev_db.run(gpa, scratch.allocator(), context, &buffers, args[2..]);
    } else if (std.mem.eql(u8, command, "smoke"))
        try smoke.run(gpa, .{ .io = io, .w = stdout, .environ_map = init.environ_map }, args[2..])
    else if (operatorCommand(command)) |run|
        runOperator(init, output, run, .{ .command = command, .args = args[2..] }) catch |err|
            stopped(output, .{ .command = command, .err = err })
    else blk: {
        try stdout.writeAll(usage);
        break :blk false;
    };
    // A write that fails, such as to a full disk, fails the command.
    const written = if (stdout.flush()) true else |err| failed: {
        output.endIfClosed();
        std.log.err("cannot write to standard output: {t}", .{err});
        break :failed false;
    };
    stderr.flush() catch |err| std.log.err("cannot write to standard error: {t}", .{err});
    if (!passed or !written) std.process.exit(1);
}

/// An operator command that stopped on an error no refusal names, such as the database
/// closing the connection or refusing a statement.
pub const Stop = struct {
    command: []const u8,
    err: anyerror,
    /// The server's message, when it refused a statement.
    server: []const u8 = "",
    /// Whether the command was run with `--apply`.
    applying: bool = false,
    /// The stored row core refused, when that stopped it.
    invalid: ?db.check.Invalid = null,
};

/// Writes one line, with no trace, for a command that stopped, and returns false, its result.
fn stopped(output: Output, stop: Stop) bool {
    output.endIfClosed();
    output.stdout.interface.flush() catch output.endIfClosed();
    writeStopped(&output.stderr.interface, stop) catch |err|
        std.log.err("cannot write to standard error: {t}", .{err});
    return false;
}

pub fn writeStopped(w: *std.Io.Writer, stop: Stop) !void {
    if (stop.invalid) |found| {
        try w.print("wedding {s}: stopped: {s}: {f}; ", .{
            stop.command,
            found.lead(),
            found,
        });
        try w.writeAll(repair(found));
    } else if (stop.err == error.PG and stop.server.len > 0) {
        try w.print("wedding {s}: stopped: the database refused it: {s}", .{
            stop.command,
            stop.server,
        });
    } else {
        try w.print("wedding {s}: stopped: {t}", .{ stop.command, stop.err });
    }
    // Every `--apply` runs in one transaction. A refused statement, a stored row core refuses,
    // or a statement that changed no row rolls it back before the commit; a connection that
    // fails during the commit may or may not have committed it.
    const rolled_back = stop.err == error.PG or stop.err == error.NoRowChanged or
        stop.invalid != null;
    if (stop.applying) try w.writeAll(if (rolled_back)
        "; nothing was changed"
    else
        "; whether it was applied is not known, so run it again without --apply to see");
    try w.writeByte('\n');
}

/// What repairs a stored row core refuses, as the stop line says it. A rule that rows break
/// together has no one value to set right, so the line tells no one to change anything: which
/// row to change, if any, is the owner's to decide.
fn repair(found: db.check.Invalid) []const u8 {
    switch (found.kind) {
        .rule => return "this is not one value to correct; the owner decides how to repair it",
        // Its statement changed nothing, and the transaction rolled back.
        .missing => return "the row changed while the command ran; run it again, dry run first",
        .value => {},
    }
    const is_guests = std.mem.eql(u8, found.table, "guests");
    if (is_guests and std.mem.eql(u8, found.column, "invite_sent_at")) {
        return "wedding reset-invite --apply clears that column, with no database client; " ++
            "then run it again";
    }
    return "that column needs a value core accepts, set with a database client, " ++
        "then run it again";
}

/// Standard output and error, as files, to tell a reader that closed its end.
const Output = struct {
    stdout: *std.Io.File.Writer,
    stderr: *std.Io.File.Writer,

    /// Ends the command at once, quietly and failed, when whatever read its output has closed
    /// it, as `| head -1` does: nothing else it prints can reach anyone.
    fn endIfClosed(output: Output) void {
        const failed = output.stdout.err orelse return;
        if (failed == error.BrokenPipe) std.process.exit(1);
    }
};

/// Every command reads or writes paths from the repository's root, such as `src/` and `.dev/`.
const commands = [_][]const u8{ "lint", "fuzz", "dev-db", "smoke" } ++ operator_names;

const Operator = *const fn (context: env.Context, args: []const []const u8) anyerror!bool;

const operators = [_]struct { []const u8, Operator }{
    .{ "report", reports.report },
    .{ "parties", reports.parties },
    .{ "unclaimed", reports.unclaimed },
    .{ "link", reports.link },
    .{ "outbox", reports.outbox },
    .{ "query", reports.query },
    .{ "export", reports.exportGuests },
    .{ "import", import_list.run },
    .{ "send-invites", sendInvites },
    .{ "round", changes.round },
    .{ "move-party", changes.moveParty },
    .{ "unlink-email", changes.unlinkEmail },
    .{ "reset-invite", changes.resetInvite },
    .{ "set-rsvp", changes.setRsvp },
    .{ "plus-one", changes.plusOne },
    .{ "retry-email", changes.retryEmail },
    .{ "tunnel", env.holdTunnel },
};

pub const operator_names = names: {
    var found: [operators.len][]const u8 = undefined;
    for (operators, &found) |entry, *name| name.* = entry[0];
    break :names found;
};

fn operatorCommand(command: []const u8) ?Operator {
    for (operators) |entry| if (std.mem.eql(u8, entry[0], command)) return entry[1];
    return null;
}

/// The real sender, Messages through `osascript`, and the real pause.
fn sendInvites(context: env.Context, args: []const []const u8) !bool {
    return send_invites.run(context, args, send_invites.messages, send_invites.sleep);
}

/// An operator command's name and arguments, after the command.
const Invocation = struct { command: []const u8, args: []const []const u8 };

/// Runs an operator command with its memory taken up front, the clock read once, and
/// refusals on standard error. An error from the command itself ends in its stop line here,
/// while the session's memory still holds what the server said.
fn runOperator(
    init: std.process.Init,
    output: Output,
    run: Operator,
    invocation: Invocation,
) !bool {
    const io = init.io;
    var memory: Memory = undefined;
    try memory.init(init.gpa);
    defer memory.deinit(init.gpa);
    var stdin_buffer: [limits.confirm_line_bytes_max]u8 = undefined;
    var stdin_reader = std.Io.File.stdin().readerStreaming(io, &stdin_buffer);
    const now = try core.time.clock(.fromMicroseconds(
        std.Io.Timestamp.now(io, .real).toMicroseconds(),
    ));
    return run(.{
        .io = io,
        .gpa = init.gpa,
        .scratch = memory.scratch.allocator(),
        .environ_map = init.environ_map,
        .out = &output.stdout.interface,
        .err = &output.stderr.interface,
        .in = &stdin_reader.interface,
        .buffers = &memory.buffers,
        .now = now,
    }, invocation.args) catch |err| stopped(output, .{
        .command = invocation.command,
        .err = err,
        .server = memory.buffers.failure.message(),
        .invalid = if (err == error.StoredRowInvalid) db.check.lastInvalid() else null,
        .applying = for (invocation.args) |arg| {
            if (std.mem.eql(u8, arg, "--apply")) break true;
        } else false,
    });
}

/// The memory an operator command runs in, and the allocator over its scratch, which the
/// database tests take too.
pub const Memory = struct {
    buffers: env.Buffers,
    scratch: std.heap.FixedBufferAllocator,
    /// Over `buffers.aws_memory`, for each call to the `aws` CLI.
    aws: std.heap.FixedBufferAllocator,

    /// `memory` must stay where it is until `deinit`: the buffers point back into it.
    pub fn init(memory: *Memory, gpa: std.mem.Allocator) !void {
        memory.buffers = try .init(gpa);
        memory.scratch = .init(memory.buffers.scratch);
        memory.aws = .init(&memory.buffers.aws_memory.bytes);
        memory.buffers.aws_scratch = .{ .context = memory, .reset = freshAws };
    }

    fn freshAws(context: *anyopaque) std.mem.Allocator {
        const memory: *Memory = @ptrCast(@alignCast(context));
        memory.aws.reset();
        return memory.aws.allocator();
    }

    /// The scratch allocator, emptied, for the next command.
    pub fn freshScratch(memory: *Memory) std.mem.Allocator {
        memory.scratch.reset();
        return memory.scratch.allocator();
    }

    pub fn deinit(memory: *Memory, gpa: std.mem.Allocator) void {
        memory.buffers.deinit(gpa);
    }
};

/// Whether `dir` is the repository's root: it holds `build.zig.zon`, and its `.gitignore` ignores
/// `/.dev/`, where `wedding dev-db` writes the cluster's private keys. Run from `src/`, dev-db
/// would write them where git does not ignore them, and lint would find no file to check.
fn isRepositoryRoot(io: std.Io, dir: std.Io.Dir) bool {
    dir.access(io, "build.zig.zon", .{}) catch return false;
    var buffer: [limits.gitignore_bytes_max]u8 = undefined;
    const text = dir.readFile(io, ".gitignore", &buffer) catch return false;
    // A file that fills the buffer may go on past it.
    if (text.len == buffer.len) return false;
    var lines = std.mem.splitScalar(u8, text, '\n');
    // Each line takes at least one byte of the file, its newline.
    for (0..text.len + 1) |_| {
        const line = lines.next() orelse return false;
        if (std.mem.eql(u8, std.mem.trim(u8, line, " \r"), "/.dev/")) return true;
    }
    return false;
}

test "the repository's root holds build.zig.zon and a .gitignore that ignores /.dev/" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try std.testing.expect(!isRepositoryRoot(io, tmp.dir));
    try tmp.dir.writeFile(io, .{ .sub_path = "build.zig.zon", .data = ".{}\n" });
    try std.testing.expect(!isRepositoryRoot(io, tmp.dir));
    try tmp.dir.writeFile(io, .{ .sub_path = ".gitignore", .data = "/zig-out/\n.dev/x\n" });
    try std.testing.expect(!isRepositoryRoot(io, tmp.dir));
    try tmp.dir.writeFile(io, .{ .sub_path = ".gitignore", .data = "/zig-out/\n/.dev/\n" });
    try std.testing.expect(isRepositoryRoot(io, tmp.dir));
    try tmp.dir.deleteFile(io, "build.zig.zon");
    try std.testing.expect(!isRepositoryRoot(io, tmp.dir));
}

test {
    _ = lint;
    _ = fuzz;
    _ = dev_db;
    _ = smoke;
    _ = env;
    _ = changes;
    _ = reports;
    _ = import_list;
    _ = send_invites;
}
