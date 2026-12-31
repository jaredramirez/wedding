//! The page shell: title, Open Graph tags, the stylesheet and the scripts. A page writes
//! `renderStart`, then its own content, then `renderEnd`, so its content needs no buffer.

const std = @import("std");
const html = @import("html.zig");

const layout_start = @embedFile("templates/layout_start.html");
const layout_end = @embedFile("templates/layout_end.html");
const request_error_cleared = @embedFile("templates/request_error_cleared.html");

pub const View = struct {
    title: html.Html,
    description: html.Html,
    /// The site's origin, such as `https://wedding.jaredramirez.omg.lol`.
    base_url: html.Html,
    /// The page's path, such as `/`, for the Open Graph URL.
    path: html.Html,
    /// The commit the binary was built from, added to static URLs so a deploy busts caches.
    build_id: html.Html,
};

pub fn renderStart(w: *std.Io.Writer, view: View) std.Io.Writer.Error!void {
    comptime html.checkView(View);
    try w.print(layout_start, .{
        .title = view.title,
        .description = view.description,
        .base_url = view.base_url,
        .path = view.path,
        .build_id = view.build_id,
    });
}

pub fn renderEnd(w: *std.Io.Writer) std.Io.Writer.Error!void {
    try w.writeAll(layout_end);
}

/// The page's alert, empty, marked for htmx to swap over the page's own out of band: a
/// fragment ends with it, so an error from an earlier request is not left showing.
pub fn renderRequestErrorCleared(w: *std.Io.Writer) std.Io.Writer.Error!void {
    try w.writeAll(request_error_cleared);
}

test "the cleared alert is the layout's own alert, with hx-swap-oob and nothing in it" {
    const own = "<p id=\"request-error\" class=\"error request-error\" role=\"alert\">";
    try std.testing.expect(std.mem.find(u8, layout_end, own ++ "</p>") != null);
    try std.testing.expectEqualStrings(
        own[0 .. own.len - 1] ++ " hx-swap-oob=\"true\"></p>\n",
        request_error_cleared,
    );
}

test "layout escapes its text and links the stylesheet and both scripts with the build id" {
    var buffer: [2048]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buffer);
    try renderStart(&w, .{
        .title = .{ .text = "Ana & Luis" },
        .description = .{ .text = "Save the date" },
        .base_url = .{ .text = "https://example.com" },
        .path = .{ .text = "/" },
        .build_id = .{ .text = "abc123" },
    });
    try renderEnd(&w);
    const page = w.buffered();
    try std.testing.expect(std.mem.indexOf(u8, page, "<title>Ana &amp; Luis</title>") != null);
    try std.testing.expect(std.mem.indexOf(u8, page, "Ana & Luis") == null);
    try std.testing.expect(std.mem.indexOf(
        u8,
        page,
        "<meta property=\"og:url\" content=\"https://example.com/\">",
    ) != null);
    try std.testing.expect(std.mem.indexOf(u8, page, "/static/css/site.css?v=abc123") != null);
    try std.testing.expect(std.mem.indexOf(
        u8,
        page,
        "/static/vendor/htmx-4.0.2.min.js?v=abc123",
    ) != null);
    try std.testing.expect(std.mem.indexOf(u8, page, "/static/js/local-time.js?v=abc123") != null);
    try std.testing.expect(std.mem.endsWith(u8, page, "</html>\n"));
}

// Each corpus entry is Smith input: for each field in order, a little-endian u32 length,
// then the bytes. A short entry leaves the later fields empty.
const fuzz_corpus: []const []const u8 = &.{
    "\x0a\x00\x00\x00Ana & Luis\x0d\x00\x00\x00Save the date",
    "\x08\x00\x00\x00<script>\x00\x00\x00\x00\x07\x00\x00\x00'\"><a b",
};

test "fuzz: the layout renders any text, and the same bytes every time" {
    try std.testing.fuzz({}, checkLayout, .{ .corpus = fuzz_corpus });
}

/// The longest text `fuzzView` puts in one field.
pub const fuzz_text_bytes_max = 256;
/// The most times the layout prints one field.
const field_prints_max = 2;
const fields_count = @typeInfo(View).@"struct".field_names.len;
/// The longest page `checkLayout` can render.
pub const fuzz_page_bytes_max = layout_start.len + layout_end.len +
    fields_count * field_prints_max * fuzz_text_bytes_max * html.escape_expansion_max;

/// A view whose every field is text the fuzzer chose. Each field points into `texts`.
pub fn fuzzView(smith: *std.testing.Smith, texts: *FuzzTexts) View {
    var view: View = undefined;
    inline for (@typeInfo(View).@"struct".field_names, texts) |name, *text| {
        @field(view, name) = .{ .text = text[0..smith.slice(text)] };
    }
    return view;
}

/// The texts behind one `fuzzView`.
pub const FuzzTexts = [fields_count][fuzz_text_bytes_max]u8;

fn checkLayout(_: void, smith: *std.testing.Smith) !void {
    var texts: FuzzTexts = undefined;
    const view = fuzzView(smith, &texts);
    var first_buffer: [fuzz_page_bytes_max]u8 = undefined;
    var second_buffer: [fuzz_page_bytes_max]u8 = undefined;
    var first: std.Io.Writer = .fixed(&first_buffer);
    var second: std.Io.Writer = .fixed(&second_buffer);
    try renderStart(&first, view);
    try renderEnd(&first);
    try renderStart(&second, view);
    try renderEnd(&second);
    try std.testing.expectEqualStrings(first.buffered(), second.buffered());
}
