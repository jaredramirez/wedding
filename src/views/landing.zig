//! The landing page. Until package 3 it is a placeholder with the date.

const std = @import("std");
const html = @import("html.zig");
const layout = @import("layout.zig");

const landing = @embedFile("templates/landing.html");

pub const View = struct {
    layout: layout.View,
};

pub fn render(w: *std.Io.Writer, view: View) std.Io.Writer.Error!void {
    comptime html.checkView(View);
    try layout.renderStart(w, view.layout);
    try w.writeAll(landing);
    try layout.renderEnd(w);
}

test "landing page shows the date inside the layout" {
    var buffer: [2048]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buffer);
    try render(&w, .{ .layout = .{
        .title = .{ .text = "Save the date" },
        .description = .{ .text = "October 14, 2027" },
        .base_url = .{ .text = "http://localhost:8080" },
        .path = .{ .text = "/" },
        .build_id = .{ .text = "dev" },
    } });
    const page = w.buffered();
    try std.testing.expect(std.mem.startsWith(u8, page, "<!doctype html>"));
    try std.testing.expect(std.mem.indexOf(u8, page, "<p>October 14, 2027</p>") != null);
}

// Each corpus entry is Smith input for the layout's fields, as in `layout.zig`.
const fuzz_corpus: []const []const u8 = &.{
    "\x0d\x00\x00\x00Save the date\x10\x00\x00\x00October 14, 2027",
};

test "fuzz: the landing page renders any text, and the same bytes every time" {
    try std.testing.fuzz({}, checkLanding, .{ .corpus = fuzz_corpus });
}

fn checkLanding(_: void, smith: *std.testing.Smith) !void {
    const page_bytes_max = layout.fuzz_page_bytes_max + landing.len;
    var texts: layout.FuzzTexts = undefined;
    const view: View = .{ .layout = layout.fuzzView(smith, &texts) };
    var first_buffer: [page_bytes_max]u8 = undefined;
    var second_buffer: [page_bytes_max]u8 = undefined;
    var first: std.Io.Writer = .fixed(&first_buffer);
    var second: std.Io.Writer = .fixed(&second_buffer);
    try render(&first, view);
    try render(&second, view);
    try std.testing.expectEqualStrings(first.buffered(), second.buffered());
}
