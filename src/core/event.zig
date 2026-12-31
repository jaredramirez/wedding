//! The event. Its content is not configuration: it changes with a deploy. The zone is
//! confirmed; the names, time and venue are placeholders until the couple fills them in; see
//! Open items in design.md.

const std = @import("std");
const assert = std.debug.assert;
const time = @import("time.zig");

/// The event's zone, as one fixed offset from UTC: Eastern daylight time, UTC-4, since the
/// wedding is in New York City. Every date the site shows falls in daylight time, so one
/// offset is right for all of them. A date typed for a day in standard time is an hour off.
pub const utc_offset_minutes: i32 = -4 * 60;

pub const Event = struct {
    /// Stays the same for good, so a second download updates the event instead of adding one.
    uid: []const u8,
    /// Raised each time the content changes, so calendar apps take the new version.
    sequence: u32,
    /// When the content last changed. A calendar file needs it, and it must not be the clock.
    revised_at: time.Timestamp,
    title: []const u8,
    location: []const u8,
    description: []const u8,
    /// The day, in the event's zone. An all-day event when `start` is null.
    date: time.Date,
    /// When a time is set, the event runs from `start` to `end`.
    start: ?time.Timestamp,
    end: ?time.Timestamp,
};

pub const wedding: Event = .{
    .uid = "save-the-date-20271014@wedding.jaredramirez.omg.lol",
    .sequence = 0,
    .revised_at = time.startOfUtcDay(.{ .year = 2026, .month = 12, .day = 30 }),
    .title = "Wedding of Partner One and Partner Two",
    .location = "Venue to be announced",
    .description = "Save the date. A formal invitation will follow.",
    .date = .{ .year = 2027, .month = 10, .day = 14 },
    .start = null,
    .end = null,
};

/// How a page shows when the event is.
pub const Shown = union(enum) {
    /// An all-day event's date, as plain text. It never goes through `<local-time>`: shifting
    /// it into the viewer's zone would move the day for a viewer far from New York.
    day: time.Date,
    /// A timed event's start, which `<local-time>` shows in the viewer's zone.
    start: time.Timestamp,
};

pub fn shown(e: *const Event) Shown {
    const start = e.start orelse return .{ .day = e.date };
    assert(std.meta.eql(time.eventDate(start), e.date));
    return .{ .start = start };
}

test "an all-day event shows its date, and a timed one its start" {
    try std.testing.expectEqual(wedding.date, shown(&wedding).day);
    var timed = wedding;
    timed.start = time.startOfEventDay(wedding.date).plus(16 * std.time.us_per_hour);
    timed.end = timed.start.?.plus(std.time.us_per_hour);
    try std.testing.expectEqual(timed.start.?, shown(&timed).start);
}

comptime {
    // A timed event has both ends, in order, on its day.
    assert((wedding.start == null) == (wedding.end == null));
    if (wedding.start) |start| {
        assert(@backingInt(start) < @backingInt(wedding.end.?));
        assert(std.meta.eql(time.eventDate(start), wedding.date));
    }
}

test "the RSVP-by example in the design holds with this offset" {
    const closes = time.endOfEventDay(.{ .year = 2027, .month = 4, .day = 14 });
    const expected = time.startOfUtcDay(.{ .year = 2027, .month = 4, .day = 15 });
    // 2027-04-15T03:59:59Z is 3 hours, 59 minutes and 59 seconds into April 15 in UTC.
    const offset_us = ((3 * 60 + 59) * 60 + 59) * std.time.us_per_s;
    try std.testing.expectEqual(@backingInt(expected) + offset_us, @backingInt(closes));
}
