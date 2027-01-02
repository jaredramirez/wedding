//! The landing page, at `/` and at each invite link: the save-the-date with its calendar links,
//! then the account section holding one panel from `auth.zig`. Also the one 404 page every
//! unknown path and every link that does not work gets.

const std = @import("std");
const core = @import("core");
const html = @import("html.zig");
const layout = @import("layout.zig");
const auth = @import("auth.zig");

const save_the_date_start = @embedFile("templates/save_the_date_start.html");
const when_day = @embedFile("templates/when_day.html");
const when_start = @embedFile("templates/when_start.html");
const save_the_date_end = @embedFile("templates/save_the_date_end.html");
const account_end = @embedFile("templates/account_end.html");
const not_found = @embedFile("templates/not_found.html");

pub const View = struct {
    layout: layout.View,
    save_the_date: SaveTheDate,
    panel: auth.Panel,
};

pub const SaveTheDate = struct {
    title: html.Html,
    when: When,
    location: html.Html,
    google_calendar_url: html.Html,
};

/// What `core.event.shown` chose.
pub const When = union(enum) {
    /// An all-day event's date in words, which no script changes.
    day: html.Html,
    /// A timed event's start, which `local-time.js` shows in the viewer's zone. Without the
    /// script the date in the event's zone shows.
    start: struct { datetime: html.Html, date: html.Html },
};

/// Bytes of the longest text `saveTheDate` writes: the Google Calendar link, whose values each
/// grow to three bytes a byte, and the dates.
pub const save_the_date_bytes_max = 2048;

/// The save-the-date for `e`, its text written into `buffer`.
pub fn saveTheDate(
    e: *const core.event.Event,
    buffer: *[save_the_date_bytes_max]u8,
) std.Io.Writer.Error!SaveTheDate {
    var w: std.Io.Writer = .fixed(buffer);
    const when: When = switch (core.event.shown(e)) {
        .day => |date| .{ .day = .{ .text = try written(&w, longDate, date) } },
        .start => |start| .{ .start = .{
            .datetime = .{ .text = try written(&w, core.time.writeIsoUtc, start) },
            .date = .{ .text = try written(&w, longDate, core.time.eventDate(start)) },
        } },
    };
    const google_calendar_url = try written(&w, core.ics.writeGoogleCalendarUrl, e);
    return .{
        .title = .{ .text = e.title },
        .when = when,
        .location = .{ .text = e.location },
        .google_calendar_url = .{ .text = google_calendar_url },
    };
}

fn longDate(w: *std.Io.Writer, date: core.time.Date) std.Io.Writer.Error!void {
    try core.time.writeLongDate(w, date);
}

/// What `write` adds to `w`, which holds the earlier texts too.
fn written(w: *std.Io.Writer, comptime write: anytype, value: anytype) ![]const u8 {
    const start = w.end;
    try write(w, value);
    return w.buffered()[start..];
}

pub fn render(w: *std.Io.Writer, view: View) std.Io.Writer.Error!void {
    comptime html.checkView(View);
    try layout.renderStart(w, view.layout);
    try renderSaveTheDate(w, view.save_the_date);
    try auth.renderPanel(w, view.panel);
    try w.writeAll(account_end);
    try layout.renderEnd(w);
}

fn renderSaveTheDate(w: *std.Io.Writer, view: SaveTheDate) std.Io.Writer.Error!void {
    try w.print(save_the_date_start, .{ .title = view.title });
    switch (view.when) {
        .day => |date| try w.print(when_day, .{ .date = date }),
        .start => |start| try w.print(when_start, .{
            .datetime = start.datetime,
            .date = start.date,
        }),
    }
    try w.print(save_the_date_end, .{
        .location = view.location,
        .google_calendar_url = view.google_calendar_url,
    });
}

pub const NotFound = struct {
    layout: layout.View,
};

/// The 404 page. It names no path and no guest, so a link that works for nobody and one whose
/// round has not opened get the same bytes.
pub fn renderNotFound(w: *std.Io.Writer, view: NotFound) std.Io.Writer.Error!void {
    comptime html.checkView(NotFound);
    try layout.renderStart(w, view.layout);
    try w.writeAll(not_found);
    try layout.renderEnd(w);
}

const test_layout: layout.View = .{
    .title = .{ .text = "Save the date" },
    .description = .{ .text = "October 14, 2027" },
    .base_url = .{ .text = "http://localhost:8080" },
    .path = .{ .text = "/" },
    .build_id = .{ .text = "dev" },
};

fn expectHas(text: []const u8, part: []const u8) !void {
    try std.testing.expect(std.mem.find(u8, text, part) != null);
}

test "the landing page shows the all-day date as plain text and both calendar links" {
    var text_buffer: [save_the_date_bytes_max]u8 = undefined;
    var buffer: [8192]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buffer);
    try render(&w, .{
        .layout = test_layout,
        .save_the_date = try saveTheDate(&core.event.wedding, &text_buffer),
        .panel = .signed_in,
    });
    const page = w.buffered();
    try std.testing.expect(std.mem.startsWith(u8, page, "<!doctype html>"));
    try expectHas(page, "<p class=\"when\">\nOctober 14, 2027\n</p>");
    try std.testing.expectEqual(null, std.mem.find(u8, page, "<local-time"));
    try expectHas(page, "<a href=\"/save-the-date.ics\">");
    try expectHas(page, "<a href=\"" ++ core.ics.google_calendar_prefix ++ "&amp;text=");
    try expectHas(page, "<section id=\"account\" aria-live=\"polite\">\n<h2>You're on the list");
    try std.testing.expect(std.mem.endsWith(u8, page, "</section>\n</main>\n" ++
        "<p id=\"request-error\" class=\"error request-error\" role=\"alert\"></p>\n" ++
        "</body>\n</html>\n"));
}

test "a timed event's start goes through local-time, with the event-zone date inside" {
    var e = core.event.wedding;
    // 23:30 UTC on October 14 is 19:30 in New York, still October 14 there.
    const at_us = 23 * std.time.us_per_hour + 30 * std.time.us_per_min;
    e.start = core.time.startOfUtcDay(e.date).plus(at_us);
    e.end = e.start.?.plus(std.time.us_per_hour);
    var text_buffer: [save_the_date_bytes_max]u8 = undefined;
    var buffer: [8192]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buffer);
    try renderSaveTheDate(&w, try saveTheDate(&e, &text_buffer));
    try expectHas(
        w.buffered(),
        "<local-time datetime=\"2027-10-14T23:30:00Z\">October 14, 2027</local-time>",
    );
}

test "the 404 page names no path" {
    var buffer: [4096]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buffer);
    try renderNotFound(&w, .{ .layout = test_layout });
    try expectHas(w.buffered(), "<h1>We can't find that page</h1>");
}

// Each corpus entry is Smith input for the layout's fields, then a panel as in `auth.zig`.
const fuzz_corpus: []const []const u8 = &.{
    "\x0d\x00\x00\x00Save the date\x10\x00\x00\x00October 14, 2027",
};

test "fuzz: the landing and 404 pages render any text, and the same bytes every time" {
    try std.testing.fuzz({}, checkLanding, .{ .corpus = fuzz_corpus });
}

fn checkLanding(_: void, smith: *std.testing.Smith) !void {
    const page_bytes_max = layout.fuzz_page_bytes_max + auth.fuzz_panel_bytes_max + 4096;
    var layout_texts: layout.FuzzTexts = undefined;
    const page_layout = layout.fuzzView(smith, &layout_texts);
    var panel_texts: auth.FuzzTexts = undefined;
    var text_buffer: [save_the_date_bytes_max]u8 = undefined;
    const view: View = .{
        .layout = page_layout,
        .save_the_date = try saveTheDate(&core.event.wedding, &text_buffer),
        .panel = auth.fuzzPanel(smith, &panel_texts),
    };
    var first_buffer: [page_bytes_max]u8 = undefined;
    var second_buffer: [page_bytes_max]u8 = undefined;
    var first: std.Io.Writer = .fixed(&first_buffer);
    var second: std.Io.Writer = .fixed(&second_buffer);
    try render(&first, view);
    try render(&second, view);
    try std.testing.expectEqualStrings(first.buffered(), second.buffered());
    first = .fixed(&first_buffer);
    second = .fixed(&second_buffer);
    try renderNotFound(&first, .{ .layout = page_layout });
    try renderNotFound(&second, .{ .layout = page_layout });
    try std.testing.expectEqualStrings(first.buffered(), second.buffered());
}
