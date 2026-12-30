//! `wedding`: the operator and development tool. This file picks the command.

const std = @import("std");
const lint = @import("lint.zig");
const fuzz = @import("fuzz.zig");
const limits = @import("core").limits;

const usage =
    \\usage: wedding <command> [options]
    \\
    \\  lint               check the rules in implementing.md that a program can check
    \\  fuzz --runs <n>    run every fuzz test n times, such as 50K, and keep what fails
    \\
;

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());

    var stdout_buffer: [limits.tool_output_buffer_bytes_max]u8 = undefined;
    var stdout_writer = std.Io.File.stdout().writerStreaming(io, &stdout_buffer);
    const stdout = &stdout_writer.interface;

    const command = if (args.len >= 2) args[1] else "";
    const passed = if (std.mem.eql(u8, command, "lint"))
        try lint.run(gpa, io, std.Io.Dir.cwd(), stdout)
    else if (std.mem.eql(u8, command, "fuzz"))
        try fuzz.run(gpa, io, stdout, args[2..])
    else blk: {
        try stdout.writeAll(usage);
        break :blk false;
    };
    try stdout.flush();
    if (!passed) std.process.exit(1);
}

test {
    _ = lint;
    _ = fuzz;
}
