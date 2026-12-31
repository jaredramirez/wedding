//! `wedding`: the operator and development tool. This file picks the command.

const std = @import("std");
const lint = @import("lint.zig");
const fuzz = @import("fuzz.zig");
const dev_db = @import("dev_db.zig");
const smoke = @import("smoke.zig");
const limits = @import("core").limits;

const usage =
    \\usage: wedding <command> [options]
    \\
    \\  lint               check the rules in implementing.md that a program can check
    \\  fuzz --runs <n>    run every fuzz test n times, such as 50K, and keep what fails
    \\  dev-db [stop|reset] run the development database in .dev/postgres/
    \\  smoke              drive the built server through the guest flow, JavaScript off
    \\
;

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());

    var stdout_buffer: [limits.tool_output_buffer_bytes_max]u8 = undefined;
    var stdout_writer = std.Io.File.stdout().writerStreaming(io, &stdout_buffer);
    const stdout = &stdout_writer.interface;
    // So the lines a command printed before failing with an error still reach the terminal.
    defer stdout.flush() catch |err| std.log.err("cannot write to standard output: {t}", .{err});

    const command = if (args.len >= 2) args[1] else "";
    const known = for (commands) |name| {
        if (std.mem.eql(u8, command, name)) break true;
    } else false;
    if (known and !isRepositoryRoot(io, std.Io.Dir.cwd())) {
        try stdout.print("wedding {s}: run it from the repository's root, the directory that " ++
            "holds build.zig.zon and whose .gitignore ignores /.dev/\n", .{command});
        try stdout.flush();
        std.process.exit(1);
    }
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
    else blk: {
        try stdout.writeAll(usage);
        break :blk false;
    };
    try stdout.flush();
    if (!passed) std.process.exit(1);
}

/// Every command reads or writes paths from the repository's root, such as `src/` and `.dev/`.
const commands = [_][]const u8{ "lint", "fuzz", "dev-db", "smoke" };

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
}
