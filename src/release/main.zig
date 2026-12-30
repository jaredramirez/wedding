//! `wedding-release`: the deploy's commands, run on the server. `migrate` arrives in
//! package 2, and `sync-env` and `activate` in package 7.

const std = @import("std");

pub fn main(init: std.process.Init) !void {
    _ = init;
    std.log.err("wedding-release has no commands yet", .{});
    std.process.exit(2);
}
