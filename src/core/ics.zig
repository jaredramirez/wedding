//! The calendar file: `core/event.zig` as an iCalendar file (RFC 5545) with one event.
//!
//! Lines end in CRLF and are folded so that none is longer than 75 octets: a longer line
//! continues on the next, which starts with a space. A fold never splits a UTF-8 character or
//! an escape. Text escapes backslashes, semicolons, commas and line breaks.

const std = @import("std");
const assert = std.debug.assert;
const event = @import("event.zig");
const limits = @import("limits.zig");
const time = @import("time.zig");

const Event = event.Event;

pub fn write(w: *std.Io.Writer, e: *const Event) std.Io.Writer.Error!void {
    assert(isText(e.title) and isText(e.location) and isText(e.description) and isText(e.uid));
    assert((e.start == null) == (e.end == null));
    var lines: Lines = .{ .w = w };
    try lines.plain("BEGIN:VCALENDAR");
    try lines.plain("VERSION:2.0");
    try lines.plain("PRODID:-//wedding.jaredramirez.omg.lol//Save the date//EN");
    try lines.plain("CALSCALE:GREGORIAN");
    try lines.plain("METHOD:PUBLISH");
    try lines.plain("BEGIN:VEVENT");
    try lines.text("UID", e.uid);
    try lines.dateTime("DTSTAMP", e.revised_at);
    try lines.start("SEQUENCE");
    try lines.w.print("{d}", .{e.sequence});
    try lines.end();
    if (e.start) |start| {
        try lines.dateTime("DTSTART", start);
        try lines.dateTime("DTEND", e.end.?);
    } else {
        // An all-day event ends on the following day, which the end excludes.
        const next_day = time.utcDateTime(time.startOfUtcDay(e.date).plus(std.time.us_per_day));
        try lines.date("DTSTART;VALUE=DATE", e.date);
        try lines.date("DTEND;VALUE=DATE", next_day.date);
    }
    try lines.text("SUMMARY", e.title);
    try lines.text("LOCATION", e.location);
    try lines.text("DESCRIPTION", e.description);
    try lines.plain("END:VEVENT");
    try lines.plain("END:VCALENDAR");
}

/// Text a calendar file can hold: no control character but a line break.
pub fn isText(text: []const u8) bool {
    for (text) |c| {
        if (c == '\n') continue;
        if (c < 0x20 or c == 0x7f) return false;
    }
    return true;
}

pub const google_calendar_prefix = "https://calendar.google.com/calendar/render?action=TEMPLATE";

/// The "Add to Google Calendar" link: Google's event template, filled in from the same event
/// as the calendar file. An all-day event's dates are its day and the next, which Google too
/// takes as excluded; a timed event's are its start and end in UTC, as in the file.
pub fn writeGoogleCalendarUrl(w: *std.Io.Writer, e: *const Event) std.Io.Writer.Error!void {
    assert((e.start == null) == (e.end == null));
    try w.writeAll(google_calendar_prefix ++ "&text=");
    try writeQueryValue(w, e.title);
    try w.writeAll("&dates=");
    if (e.start) |start| {
        try writeCompactUtc(w, start);
        try w.writeByte('/');
        try writeCompactUtc(w, e.end.?);
    } else {
        const next_day = time.utcDateTime(time.startOfUtcDay(e.date).plus(std.time.us_per_day));
        try w.print("{d:0>4}{d:0>2}{d:0>2}/", .{ e.date.year, e.date.month, e.date.day });
        const next = next_day.date;
        try w.print("{d:0>4}{d:0>2}{d:0>2}", .{ next.year, next.month, next.day });
    }
    try w.writeAll("&details=");
    try writeQueryValue(w, e.description);
    try w.writeAll("&location=");
    try writeQueryValue(w, e.location);
}

fn writeCompactUtc(w: *std.Io.Writer, at: time.Timestamp) std.Io.Writer.Error!void {
    const utc = time.utcDateTime(at);
    try w.print("{d:0>4}{d:0>2}{d:0>2}T{d:0>2}{d:0>2}{d:0>2}Z", .{
        utc.date.year, utc.date.month, utc.date.day, utc.hour, utc.minute, utc.second,
    });
}

/// `value` with every byte but the unreserved ones of RFC 3986 written as `%XX`.
fn writeQueryValue(w: *std.Io.Writer, value: []const u8) std.Io.Writer.Error!void {
    for (value) |c| {
        if (isUnreserved(c)) {
            try w.writeByte(c);
        } else {
            try w.print("%{X:0>2}", .{c});
        }
    }
}

fn isUnreserved(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '-' or c == '.' or c == '_' or c == '~';
}

/// Writes content lines, folding each before it passes `limits.ics_line_octets_max` octets.
const Lines = struct {
    w: *std.Io.Writer,
    octets: usize = 0,

    fn plain(lines: *Lines, line: []const u8) std.Io.Writer.Error!void {
        assert(line.len <= limits.ics_line_octets_max);
        try lines.w.writeAll(line);
        try lines.w.writeAll("\r\n");
    }

    fn start(lines: *Lines, name: []const u8) std.Io.Writer.Error!void {
        assert(lines.octets == 0);
        assert(name.len < limits.ics_line_octets_max);
        try lines.w.writeAll(name);
        try lines.w.writeByte(':');
        lines.octets = name.len + 1;
    }

    fn end(lines: *Lines) std.Io.Writer.Error!void {
        assert(lines.octets <= limits.ics_line_octets_max);
        try lines.w.writeAll("\r\n");
        lines.octets = 0;
    }

    /// Writes `unit`, which must not be split, on this line or the next.
    fn unit(lines: *Lines, bytes: []const u8) std.Io.Writer.Error!void {
        assert(bytes.len > 0 and bytes.len <= 4);
        if (lines.octets + bytes.len > limits.ics_line_octets_max) {
            try lines.w.writeAll("\r\n ");
            lines.octets = 1;
        }
        try lines.w.writeAll(bytes);
        lines.octets += bytes.len;
    }

    fn text(lines: *Lines, name: []const u8, value: []const u8) std.Io.Writer.Error!void {
        try lines.start(name);
        var index: usize = 0;
        // Each pass writes at least one byte of `value`.
        while (index < value.len) {
            const c = value[index];
            const escaped: ?[]const u8 = switch (c) {
                '\\' => "\\\\",
                ';' => "\\;",
                ',' => "\\,",
                '\n' => "\\n",
                else => null,
            };
            if (escaped) |pair| {
                try lines.unit(pair);
                index += 1;
                continue;
            }
            const length = characterLength(value[index..]);
            try lines.unit(value[index..][0..length]);
            index += length;
        }
        try lines.end();
    }

    fn dateTime(lines: *Lines, name: []const u8, at: time.Timestamp) std.Io.Writer.Error!void {
        try lines.start(name);
        try writeCompactUtc(lines.w, at);
        lines.octets += "YYYYMMDDTHHMMSSZ".len;
        try lines.end();
    }

    fn date(lines: *Lines, name: []const u8, day: time.Date) std.Io.Writer.Error!void {
        try lines.start(name);
        try lines.w.print("{d:0>4}{d:0>2}{d:0>2}", .{ day.year, day.month, day.day });
        lines.octets += "YYYYMMDD".len;
        try lines.end();
    }
};

/// Bytes in the UTF-8 character `bytes` starts with, or 1 when it is not a whole one.
fn characterLength(bytes: []const u8) usize {
    assert(bytes.len > 0);
    const length = std.unicode.utf8ByteSequenceLength(bytes[0]) catch return 1;
    if (length > bytes.len) return 1;
    if (!std.unicode.utf8ValidateSlice(bytes[0..length])) return 1;
    return length;
}

test "the placeholder event is an all-day event on October 14, 2027, with CRLF lines" {
    var buffer: [1024]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buffer);
    try write(&w, &event.wedding);
    try std.testing.expectEqualStrings("BEGIN:VCALENDAR\r\n" ++
        "VERSION:2.0\r\n" ++
        "PRODID:-//wedding.jaredramirez.omg.lol//Save the date//EN\r\n" ++
        "CALSCALE:GREGORIAN\r\n" ++
        "METHOD:PUBLISH\r\n" ++
        "BEGIN:VEVENT\r\n" ++
        "UID:save-the-date-20271014@wedding.jaredramirez.omg.lol\r\n" ++
        "DTSTAMP:20261230T000000Z\r\n" ++
        "SEQUENCE:0\r\n" ++
        "DTSTART;VALUE=DATE:20271014\r\n" ++
        "DTEND;VALUE=DATE:20271015\r\n" ++
        "SUMMARY:Wedding of Partner One and Partner Two\r\n" ++
        "LOCATION:Venue to be announced\r\n" ++
        "DESCRIPTION:Save the date. A formal invitation will follow.\r\n" ++
        "END:VEVENT\r\n" ++
        "END:VCALENDAR\r\n", w.buffered());
}

test "a timed event is written in UTC, and its UID does not change" {
    var e = event.wedding;
    const day = time.startOfUtcDay(.{ .year = 2027, .month = 10, .day = 14 });
    e.start = day.plus(23 * std.time.us_per_hour);
    e.end = day.plus(29 * std.time.us_per_hour);
    var buffer: [1024]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buffer);
    try write(&w, &e);
    const file = w.buffered();
    try std.testing.expect(std.mem.find(u8, file, "\r\nDTSTART:20271014T230000Z\r\n") != null);
    try std.testing.expect(std.mem.find(u8, file, "\r\nDTEND:20271015T050000Z\r\n") != null);
    try std.testing.expect(
        std.mem.find(u8, file, "\r\nUID:" ++ event.wedding.uid ++ "\r\n") != null,
    );
}

test "the Google Calendar link for the placeholder is an all-day event, every value encoded" {
    var buffer: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buffer);
    try writeGoogleCalendarUrl(&w, &event.wedding);
    try std.testing.expectEqualStrings(google_calendar_prefix ++
        "&text=Wedding%20of%20Partner%20One%20and%20Partner%20Two" ++
        "&dates=20271014/20271015" ++
        "&details=Save%20the%20date.%20A%20formal%20invitation%20will%20follow." ++
        "&location=Venue%20to%20be%20announced", w.buffered());
}

test "the Google Calendar link for a timed event gives its start and end in UTC" {
    var e = event.wedding;
    const day = time.startOfUtcDay(.{ .year = 2027, .month = 10, .day = 14 });
    e.start = day.plus(23 * std.time.us_per_hour);
    e.end = day.plus(29 * std.time.us_per_hour);
    e.title = "A&B=c?";
    var buffer: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buffer);
    try writeGoogleCalendarUrl(&w, &e);
    const url = w.buffered();
    try std.testing.expect(std.mem.find(u8, url, "&dates=20271014T230000Z/20271015T050000Z&") !=
        null);
    try std.testing.expect(std.mem.find(u8, url, "&text=A%26B%3Dc%3F&") != null);
}

fn expectSummary(title: []const u8, expected: []const u8) !void {
    var e = event.wedding;
    e.title = title;
    var buffer: [1024]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buffer);
    try write(&w, &e);
    const file = w.buffered();
    const start = std.mem.find(u8, file, "\r\nSUMMARY:").? + 2;
    const end = std.mem.find(u8, file, "\r\nLOCATION:").? + 2;
    try std.testing.expectEqualStrings(expected, file[start..end]);
}

test "commas, semicolons, backslashes and line breaks are escaped" {
    try expectSummary("a,b;c\\d\ne", "SUMMARY:a\\,b\\;c\\\\d\\ne\r\n");
}

const a_66 = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
const a_67 = a_66 ++ "a";

test "a line of 75 octets stays whole and a longer one folds" {
    // `SUMMARY:` is 8 octets, so 67 more make 75.
    try expectSummary(a_67, "SUMMARY:" ++ a_67 ++ "\r\n");
    try expectSummary(a_67 ++ "bc", "SUMMARY:" ++ a_67 ++ "\r\n bc\r\n");
}

test "a fold never splits a character or an escape" {
    // 8 + 66 is 74 octets, and the next unit takes two.
    try expectSummary(a_66 ++ "é", "SUMMARY:" ++ a_66 ++ "\r\n é\r\n");
    try expectSummary(a_66 ++ ",", "SUMMARY:" ++ a_66 ++ "\r\n \\,\r\n");
    try expectSummary(a_66 ++ "b", "SUMMARY:" ++ a_66 ++ "b\r\n");
}

const state = @import("state.zig");

const fuzz_corpus: []const []const u8 = &.{
    // Text that needs escaping, and a description long enough to fold, at 4 p.m. UTC.
    state.fuzzInput(&.{
        .{ .slice = "Jared & Ana's wedding; vows, then dinner" },
        .{ .slice = "Ojai, CA" },
        .{ .slice = "Ceremony at four.\nDinner after, on the lawn, until the band stops playing" },
        .{ .int = 1 },
        .{ .signed = 16 * std.time.us_per_hour },
    }),
    // An all-day event with an empty location.
    state.fuzzInput(&.{
        .{ .slice = "Wedding" }, .{ .slice = "" }, .{ .slice = "See you there" }, .{ .int = 0 },
    }),
};

test "fuzz: every line is at most 75 octets and ends in CRLF, and unfolds to the event's text" {
    try std.testing.fuzz({}, checkCalendar, .{ .corpus = fuzz_corpus });
}

const fuzz_text_bytes_max = 200;

fn fuzzText(smith: *std.testing.Smith, buffer: *[fuzz_text_bytes_max]u8) []const u8 {
    const text = buffer[0..smith.slice(buffer)];
    for (text) |*c| {
        if (c.* != '\n' and (c.* < 0x20 or c.* == 0x7f)) c.* = 'x';
    }
    return text;
}

fn checkCalendar(_: void, smith: *std.testing.Smith) !void {
    var texts: [3][fuzz_text_bytes_max]u8 = undefined;
    var e = event.wedding;
    e.title = fuzzText(smith, &texts[0]);
    e.location = fuzzText(smith, &texts[1]);
    e.description = fuzzText(smith, &texts[2]);
    if (smith.value(bool)) {
        e.start = time.startOfUtcDay(
            e.date,
        ).plus(smith.valueRangeAtMost(i64, 0, std.time.us_per_day));
        e.end = e.start.?.plus(std.time.us_per_hour);
    }
    // Each byte of text escapes to at most two, plus three for each fold.
    var buffer: [1024 + 3 * 3 * fuzz_text_bytes_max * 2]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buffer);
    try write(&w, &e);
    const file = w.buffered();
    try std.testing.expect(std.mem.endsWith(u8, file, "\r\n"));
    var lines = std.mem.splitSequence(u8, file[0 .. file.len - 2], "\r\n");
    while (lines.next()) |line| {
        try std.testing.expect(line.len <= limits.ics_line_octets_max);
        try std.testing.expect(std.mem.findAny(u8, line, "\r\n") == null);
    }
    var unfolded_buffer: [buffer.len]u8 = undefined;
    const unfolded = unfold(file, &unfolded_buffer);
    try expectProperty(unfolded, "SUMMARY:", e.title);
    try expectProperty(unfolded, "LOCATION:", e.location);
    try expectProperty(unfolded, "DESCRIPTION:", e.description);
    try checkGoogleCalendarUrl(&e);
}

/// The link holds only unreserved bytes, `%XX` and its own separators, and each value decodes
/// back to the event's text.
fn checkGoogleCalendarUrl(e: *const Event) !void {
    // Each byte of text encodes to at most three.
    var buffer: [256 + 3 * 3 * fuzz_text_bytes_max]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buffer);
    try writeGoogleCalendarUrl(&w, e);
    const url = w.buffered();
    try std.testing.expect(std.mem.startsWith(u8, url, google_calendar_prefix ++ "&text="));
    const query = url[google_calendar_prefix.len + 1 ..];
    for (query) |c| {
        const separator = std.mem.findScalar(u8, "%&=/", c) != null;
        try std.testing.expect(isUnreserved(c) or separator);
    }
    var parameters = std.mem.splitScalar(u8, query, '&');
    const expected = [_][]const u8{ e.title, "", e.description, e.location };
    for (expected, 0..) |text, index| {
        const parameter = parameters.next().?;
        if (index == 1) continue; // The dates.
        const value = parameter[std.mem.findScalar(u8, parameter, '=').? + 1 ..];
        var decoded: [fuzz_text_bytes_max]u8 = undefined;
        var len: usize = 0;
        var at: usize = 0;
        while (at < value.len) : (len += 1) {
            if (value[at] == '%') {
                decoded[len] = try std.fmt.parseInt(u8, value[at + 1 .. at + 3], 16);
                at += 3;
            } else {
                decoded[len] = value[at];
                at += 1;
            }
        }
        try std.testing.expectEqualStrings(text, decoded[0..len]);
    }
    try std.testing.expectEqual(null, parameters.next());
}

/// `file` with every fold removed.
fn unfold(file: []const u8, buffer: []u8) []const u8 {
    var len: usize = 0;
    var index: usize = 0;
    while (index < file.len) {
        if (std.mem.startsWith(u8, file[index..], "\r\n ")) {
            index += 3;
            continue;
        }
        buffer[len] = file[index];
        len += 1;
        index += 1;
    }
    return buffer[0..len];
}

/// Finds the line `name` starts and checks that its value unescapes to `expected`.
fn expectProperty(unfolded: []const u8, name: []const u8, expected: []const u8) !void {
    var lines = std.mem.splitSequence(u8, unfolded, "\r\n");
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, name)) continue;
        var buffer: [fuzz_text_bytes_max]u8 = undefined;
        var len: usize = 0;
        var index: usize = name.len;
        while (index < line.len) : (len += 1) {
            if (line[index] != '\\') {
                buffer[len] = line[index];
                index += 1;
                continue;
            }
            buffer[len] = if (line[index + 1] == 'n') '\n' else line[index + 1];
            index += 2;
        }
        return std.testing.expectEqualStrings(expected, buffer[0..len]);
    }
    return error.TestExpectedProperty;
}
