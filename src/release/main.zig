//! `wedding-release`: the deploy's commands, run on the server. `migrate` arrives in
//! package 2, and `sync-env`, `activate` and `--env-file` in package 7.

const std = @import("std");
const core = @import("core");
const db = @import("db");
const config_module = @import("config");

const limits = core.limits;

const usage =
    \\usage: wedding-release <command>
    \\
    \\  migrate            apply each migration the database is missing, in order
    \\  migrate --status   list the migrations the database is missing, and change nothing
    \\
;

const Command = enum { migrate, status };

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());

    var stdout_buffer: [limits.tool_output_buffer_bytes_max]u8 = undefined;
    var stdout_writer = std.Io.File.stdout().writerStreaming(io, &stdout_buffer);
    const stdout = &stdout_writer.interface;
    defer stdout.flush() catch |err| std.log.err("cannot write the output: {t}", .{err});

    const command = parseCommand(args[1..]) orelse {
        try stdout.writeAll(usage);
        try stdout.flush();
        std.process.exit(2);
    };
    var problem: config_module.Problem = undefined;
    const config = config_module.parse(init.environ_map, &problem) catch {
        try fail(stdout, "configuration: {s} {s}\n", .{ problem.variable, problem.reason });
    };
    var storage: db.connect.Storage = undefined;
    var url_problem: db.connect.Problem = undefined;
    const target: db.connect.Target = .{ .config = &config, .program = .@"wedding-release" };
    const options = db.connect.options(target, &storage, &url_problem) catch {
        try fail(stdout, "{s}\n", .{url_problem.message()});
    };
    var refusal: db.connect.Refusal = undefined;
    var conn = db.connect.open(io, gpa, options, &refusal) catch {
        try fail(stdout, "cannot connect to the database: {f}\n", .{&refusal});
    };
    defer conn.deinit();

    const now_us = std.Io.Timestamp.now(io, .real).toMicroseconds();
    const now = core.time.Timestamp.fromMicroseconds(now_us);
    // Each has written what failed and why as one line. Exiting skips the deferred flush.
    const ran = switch (command) {
        .status => if (db.migrate.status(&conn, stdout)) |_| {} else |err| err,
        .migrate => if (db.migrate.migrate(&conn, now, stdout)) |_| {} else |err| err,
    };
    ran catch {
        try stdout.flush();
        std.process.exit(1);
    };
}

fn parseCommand(args: []const [:0]const u8) ?Command {
    if (args.len == 0 or !std.mem.eql(u8, args[0], "migrate")) return null;
    if (args.len == 1) return .migrate;
    if (args.len == 2 and std.mem.eql(u8, args[1], "--status")) return .status;
    return null;
}

fn fail(w: *std.Io.Writer, comptime format: []const u8, args: anytype) !noreturn {
    try w.print("wedding-release: " ++ format, args);
    try w.flush();
    std.process.exit(1);
}
