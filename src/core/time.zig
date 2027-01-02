//! Time. Every stored time is a UTC timestamp in microseconds since the Unix epoch, with no
//! zone. A date in the event's zone exists only where a person reads or types one, and this
//! file converts between the two.

const std = @import("std");
const assert = std.debug.assert;
const event = @import("event.zig");
const limits = @import("limits.zig");

/// Microseconds since 1970-01-01T00:00:00Z. pg.zig reads and binds a `timestamp` column the
/// same way.
pub const Timestamp = enum(i64) {
    _,

    pub fn fromMicroseconds(us: i64) Timestamp {
        return @fromBackingInt(us);
    }

    pub fn microseconds(timestamp: Timestamp) i64 {
        return @backingInt(timestamp);
    }

    /// `duration_us` later, or earlier when negative.
    pub fn plus(timestamp: Timestamp, duration_us: i64) Timestamp {
        return @fromBackingInt(@intCast(@backingInt(timestamp) + duration_us));
    }

    /// Whether `timestamp` comes strictly before `other`.
    pub fn before(timestamp: Timestamp, other: Timestamp) bool {
        return @backingInt(timestamp) < @backingInt(other);
    }
};

/// A calendar day, with no zone of its own. Which zone it is in is the caller's to say.
pub const Date = struct {
    year: u16,
    month: u8,
    day: u8,

    pub fn isValid(date: Date) bool {
        if (date.month < 1 or date.month > 12) return false;
        return date.day >= 1 and date.day <= daysInMonth(date.year, date.month);
    }
};

/// The earliest and latest timestamps the site deals in: the first and last instants of the
/// years `limits.year_min` through `limits.year_max`, in UTC. The clock and the database stay
/// within them.
pub const timestamp_min = startOfUtcDay(.{ .year = limits.year_min, .month = 1, .day = 1 });
pub const timestamp_max = startOfUtcDay(
    .{ .year = limits.year_max + 1, .month = 1, .day = 1 },
).plus(-1);

pub fn isInRange(timestamp: Timestamp) bool {
    return !timestamp.before(timestamp_min) and !timestamp_max.before(timestamp);
}

const offset_us: i64 = @as(i64, event.utc_offset_minutes) * std.time.us_per_min;

/// Whether `timestamp` is in range both as it is and moved to the event's zone, so every
/// function here takes it, `writeEventTime` included. The first hours of `timestamp_min` are
/// in range in UTC and not in the event's zone. The clock and every stored time must hold it.
pub fn isUsable(timestamp: Timestamp) bool {
    return isInRange(timestamp) and isInRange(timestamp.plus(offset_us));
}

/// The clock's reading, as the server takes it for each request and a command once, or
/// `error.ClockOutOfRange` when it is not usable: a machine whose clock is that far off is
/// broken, and every time it would store would be refused when read back.
pub fn clock(now: Timestamp) error{ClockOutOfRange}!Timestamp {
    if (!isUsable(now)) return error.ClockOutOfRange;
    return now;
}

/// The day `timestamp` falls on in the event's zone.
pub fn eventDate(timestamp: Timestamp) Date {
    assert(isInRange(timestamp));
    const local_us = timestamp.microseconds() + offset_us;
    return dateFromDays(@divFloor(local_us, std.time.us_per_day));
}

/// Midnight at the start of `date` in the event's zone.
pub fn startOfEventDay(date: Date) Timestamp {
    return startOfUtcDay(date).plus(-offset_us);
}

/// The last second of `date` in the event's zone, as an RSVP-by date is stored: April 14,
/// 2027 at UTC-4 is 2027-04-15T03:59:59Z.
pub fn endOfEventDay(date: Date) Timestamp {
    return startOfEventDay(date).plus(std.time.us_per_day - std.time.us_per_s);
}

/// Midnight at the start of `date` in UTC.
pub fn startOfUtcDay(date: Date) Timestamp {
    assert(date.isValid());
    return Timestamp.fromMicroseconds(daysFromDate(date) * std.time.us_per_day);
}

/// Midnight UTC at the start of the day `timestamp` falls on, when Resend's quota resets.
pub fn utcDayStart(timestamp: Timestamp) Timestamp {
    assert(isInRange(timestamp));
    const days = @divFloor(timestamp.microseconds(), std.time.us_per_day);
    return Timestamp.fromMicroseconds(days * std.time.us_per_day);
}

/// A UTC timestamp split into its calendar fields, whole seconds only.
pub const DateTime = struct {
    date: Date,
    hour: u8,
    minute: u8,
    second: u8,
};

pub fn utcDateTime(timestamp: Timestamp) DateTime {
    assert(isInRange(timestamp));
    const us = timestamp.microseconds();
    const us_into_day = @mod(us, std.time.us_per_day);
    const seconds_into_day: u32 = @intCast(@divFloor(us_into_day, std.time.us_per_s));
    const result: DateTime = .{
        .date = dateFromDays(@divFloor(us, std.time.us_per_day)),
        .hour = @intCast(seconds_into_day / std.time.s_per_hour),
        .minute = @intCast(seconds_into_day / std.time.s_per_min % 60),
        .second = @intCast(seconds_into_day % 60),
    };
    assert(result.hour < 24);
    return result;
}

/// Reads `YYYY-MM-DD`, as an operator types a date, or returns null. The whole day, from its
/// start to its end in the event's zone, must fall within `timestamp_min` and
/// `timestamp_max`, since `--open` stores the start of the day and `--rsvp-by` its end.
pub fn parseDate(text: []const u8) ?Date {
    if (text.len != "YYYY-MM-DD".len) return null;
    if (text[4] != '-' or text[7] != '-') return null;
    const year = parseDigits(text[0..4]) orelse return null;
    const month = parseDigits(text[5..7]) orelse return null;
    const day = parseDigits(text[8..10]) orelse return null;
    if (year < limits.year_min or year > limits.year_max) return null;
    if (month > 12 or day > 31) return null;
    const date: Date = .{ .year = @intCast(year), .month = @intCast(month), .day = @intCast(day) };
    if (!date.isValid()) return null;
    if (!isInRange(startOfEventDay(date)) or !isInRange(endOfEventDay(date))) return null;
    return date;
}

fn parseDigits(text: []const u8) ?u16 {
    assert(text.len <= 4);
    var value: u16 = 0;
    for (text) |c| {
        if (!std.ascii.isDigit(c)) return null;
        value = value * 10 + (c - '0');
    }
    return value;
}

/// Writes `YYYY-MM-DD`.
pub fn writeDate(w: *std.Io.Writer, date: Date) std.Io.Writer.Error!void {
    assert(date.isValid());
    try w.print("{d:0>4}-{d:0>2}-{d:0>2}", .{ date.year, date.month, date.day });
}

/// Writes a date as a guest reads it, such as `April 14, 2027`.
pub fn writeLongDate(w: *std.Io.Writer, date: Date) std.Io.Writer.Error!void {
    assert(date.isValid());
    try w.print("{s} {d}, {d}", .{ month_names[date.month - 1], date.day, date.year });
}

/// Writes `2027-04-15T03:59:59Z`, the form a `<local-time>` element's `datetime` takes.
pub fn writeIsoUtc(w: *std.Io.Writer, timestamp: Timestamp) std.Io.Writer.Error!void {
    const at = utcDateTime(timestamp);
    try writeDate(w, at.date);
    try w.print("T{d:0>2}:{d:0>2}:{d:0>2}Z", .{ at.hour, at.minute, at.second });
}

/// Writes an instant in the event's zone, as an operator command prints one, with its offset:
/// `2027-04-14 23:59:59 -04:00` for `2027-04-15T03:59:59Z`.
pub fn writeEventTime(w: *std.Io.Writer, timestamp: Timestamp) std.Io.Writer.Error!void {
    assert(isUsable(timestamp));
    const at = utcDateTime(timestamp.plus(offset_us));
    assert(event.utc_offset_minutes < 0 and @mod(event.utc_offset_minutes, 60) == 0);
    try writeDate(w, at.date);
    try w.print(" {d:0>2}:{d:0>2}:{d:0>2} -{d:0>2}:00", .{
        at.hour,
        at.minute,
        at.second,
        @as(u8, @intCast(@divExact(-event.utc_offset_minutes, 60))),
    });
}

test "an instant is written in the event's zone with its offset" {
    var buffer: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buffer);
    // The RSVP-by date's last second, and a UTC midnight, which is the evening before.
    try writeEventTime(&w, endOfEventDay(.{ .year = 2027, .month = 4, .day = 14 }));
    try w.writeByte('|');
    try writeEventTime(&w, startOfUtcDay(.{ .year = 2027, .month = 1, .day = 1 }));
    try std.testing.expectEqualStrings(
        "2027-04-14 23:59:59 -04:00|2026-12-31 20:00:00 -04:00",
        w.buffered(),
    );
}

test "an instant is usable only when it is in range in UTC and in the event's zone" {
    // West of UTC, the range's first hours are before it in the event's zone.
    assert(offset_us < 0);
    try std.testing.expect(!isUsable(timestamp_min));
    try std.testing.expect(!isUsable(timestamp_min.plus(-offset_us - 1)));
    try std.testing.expect(isUsable(timestamp_min.plus(-offset_us)));
    try std.testing.expect(isUsable(timestamp_max));
    try std.testing.expect(!isUsable(timestamp_max.plus(1)));
}

test "a clock is refused one microsecond outside the usable range at either end" {
    const first = timestamp_min.plus(-offset_us);
    try std.testing.expectError(error.ClockOutOfRange, clock(first.plus(-1)));
    try std.testing.expectEqual(first, try clock(first));
    try std.testing.expectEqual(first.plus(1), try clock(first.plus(1)));
    try std.testing.expectEqual(timestamp_max.plus(-1), try clock(timestamp_max.plus(-1)));
    try std.testing.expectEqual(timestamp_max, try clock(timestamp_max));
    try std.testing.expectError(error.ClockOutOfRange, clock(timestamp_max.plus(1)));
}

const month_names = [12][]const u8{
    "January", "February", "March",     "April",   "May",      "June",
    "July",    "August",   "September", "October", "November", "December",
};

fn isLeapYear(year: u16) bool {
    return (year % 4 == 0 and year % 100 != 0) or year % 400 == 0;
}

fn daysInMonth(year: u16, month: u8) u8 {
    assert(month >= 1 and month <= 12);
    const days = [12]u8{ 31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 };
    if (month == 2 and isLeapYear(year)) return 29;
    return days[month - 1];
}

// The two conversions below are Howard Hinnant's `days_from_civil` and `civil_from_days`,
// for the proleptic Gregorian calendar. Every year here is positive, so plain division works.

/// Days from 1970-01-01 to `date`.
fn daysFromDate(date: Date) i64 {
    assert(date.isValid());
    const year: i64 = @as(i64, date.year) - @intFromBool(date.month <= 2);
    const era = @divFloor(year, 400);
    const year_of_era = year - era * 400;
    const month: i64 = date.month;
    const month_from_march = if (month > 2) month - 3 else month + 9;
    const day_of_year = @divFloor(153 * month_from_march + 2, 5) + date.day - 1;
    const day_of_era = year_of_era * 365 + @divFloor(year_of_era, 4) -
        @divFloor(year_of_era, 100) + day_of_year;
    return era * 146097 + day_of_era - 719468;
}

/// The date `days` after 1970-01-01.
fn dateFromDays(days: i64) Date {
    const shifted = days + 719468;
    assert(shifted >= 0);
    const era = @divFloor(shifted, 146097);
    const day_of_era = shifted - era * 146097;
    const year_of_era = @divFloor(day_of_era - @divFloor(day_of_era, 1460) +
        @divFloor(day_of_era, 36524) - @divFloor(day_of_era, 146096), 365);
    const day_of_year = day_of_era -
        (365 * year_of_era + @divFloor(year_of_era, 4) - @divFloor(year_of_era, 100));
    const month_from_march = @divFloor(5 * day_of_year + 2, 153);
    const day = day_of_year - @divFloor(153 * month_from_march + 2, 5) + 1;
    const month = if (month_from_march < 10) month_from_march + 3 else month_from_march - 9;
    const year = year_of_era + era * 400 + @intFromBool(month <= 2);
    const date: Date = .{ .year = @intCast(year), .month = @intCast(month), .day = @intCast(day) };
    assert(date.isValid());
    return date;
}

test "known dates convert to the right number of days" {
    // 2000-03-01 is 11017 days after 1970-01-01: 30 years of 365 days, 7 leap days
    // (1972 to 1996), and the 60 days of January and February 2000.
    const march_first: Date = .{ .year = 2000, .month = 3, .day = 1 };
    try std.testing.expectEqual(30 * 365 + 7 + 60, daysFromDate(march_first));
    try std.testing.expectEqual(0, daysFromDate(.{ .year = 1970, .month = 1, .day = 1 }));
    const leap_day = dateFromDays(30 * 365 + 7 + 59);
    try std.testing.expectEqual(Date{ .year = 2000, .month = 2, .day = 29 }, leap_day);
}

test "an RSVP-by date is the last second of that day in the event's zone" {
    var buffer: [32]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buffer);
    try writeIsoUtc(&w, endOfEventDay(.{ .year = 2027, .month = 4, .day = 14 }));
    try std.testing.expectEqualStrings("2027-04-15T03:59:59Z", w.buffered());
}

test "a time after 20:00 local falls on the next day in UTC but not in the event's zone" {
    // 2027-10-15T03:59:59Z is 23:59:59 on October 14 at UTC-4, and 04:00:00Z is October 15.
    const last = startOfUtcDay(.{ .year = 2027, .month = 10, .day = 15 })
        .plus(((3 * 60 + 59) * 60 + 59) * std.time.us_per_s);
    try std.testing.expectEqual(Date{ .year = 2027, .month = 10, .day = 14 }, eventDate(last));
    const next = last.plus(std.time.us_per_s);
    try std.testing.expectEqual(Date{ .year = 2027, .month = 10, .day = 15 }, eventDate(next));
    try std.testing.expectEqual(next, startOfEventDay(.{ .year = 2027, .month = 10, .day = 15 }));
}

test "parseDate reads valid dates and refuses everything else" {
    const read = [_]struct { []const u8, Date }{
        .{ "2027-04-14", .{ .year = 2027, .month = 4, .day = 14 } },
        .{ "2028-02-29", .{ .year = 2028, .month = 2, .day = 29 } },
        .{ "2000-01-01", .{ .year = 2000, .month = 1, .day = 1 } },
        .{ "2099-12-30", .{ .year = 2099, .month = 12, .day = 30 } },
    };
    for (read) |case| try std.testing.expectEqual(case[1], parseDate(case[0]));
    const refused = [_][]const u8{
        "1999-12-31", "2100-01-01", "2027-02-29", "2027-13-01",  "2027-00-10", "2027-04-00",
        "2027-04-31", "2027-4-14",  "2027/04/14", "2027-04-14 ", "",           "abcd-ef-gh",
    };
    for (refused) |text| try std.testing.expectEqual(null, parseDate(text));
}

test "a date whose start or end in the event's zone leaves the range is refused" {
    // At UTC-4, December 31, 2099 ends at 2100-01-01T03:59:59Z, after `timestamp_max`, and
    // December 30 ends at 2099-12-31T03:59:59Z. January 1, 2000 starts at 04:00:00Z.
    try std.testing.expectEqual(-4 * 60, event.utc_offset_minutes);
    try std.testing.expectEqual(null, parseDate("2099-12-31"));
    try std.testing.expect(parseDate("2099-12-30") != null);
    try std.testing.expect(parseDate("2000-01-01") != null);
}

test "dates print in the forms people and elements read" {
    var buffer: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buffer);
    const date: Date = .{ .year = 2027, .month = 4, .day = 4 };
    try writeDate(&w, date);
    try w.writeAll("|");
    try writeLongDate(&w, date);
    try std.testing.expectEqualStrings("2027-04-04|April 4, 2027", w.buffered());
}

test "the longest long date and every ISO timestamp fit the buffers named for them" {
    var date_buffer: [limits.long_date_bytes_max]u8 = undefined;
    var date: std.Io.Writer = .fixed(&date_buffer);
    try writeLongDate(&date, .{ .year = limits.year_max, .month = 9, .day = 30 });
    try std.testing.expectEqual(date_buffer.len, date.buffered().len);
    var iso_buffer: [limits.iso_utc_bytes]u8 = undefined;
    for ([_]Timestamp{ timestamp_min, timestamp_max }) |at| {
        var iso: std.Io.Writer = .fixed(&iso_buffer);
        try writeIsoUtc(&iso, at);
        try std.testing.expectEqual(iso_buffer.len, iso.buffered().len);
    }
}

test "the UTC day starts at midnight UTC" {
    const day = startOfUtcDay(.{ .year = 2027, .month = 4, .day = 14 });
    try std.testing.expectEqual(day, utcDayStart(day));
    try std.testing.expectEqual(day, utcDayStart(day.plus(std.time.us_per_day - 1)));
    const next = day.plus(std.time.us_per_day);
    try std.testing.expectEqual(next, utcDayStart(next));
}

test "the range of timestamps starts in 2000 and ends with 2099" {
    try std.testing.expect(isInRange(timestamp_min));
    try std.testing.expect(!isInRange(timestamp_min.plus(-1)));
    try std.testing.expect(isInRange(timestamp_max));
    try std.testing.expect(!isInRange(timestamp_max.plus(1)));
    const last_day: Date = .{ .year = 2099, .month = 12, .day = 31 };
    try std.testing.expectEqual(last_day, utcDateTime(timestamp_max).date);
}

const fuzz_corpus: []const []const u8 = &.{
    // A u64 picks the timestamp's offset into the range.
    "\x00\x00\x00\x00\x00\x00\x00\x00",
    "\xff\xff\xff\xff\xff\xff\xff\xff",
};

test "fuzz: a timestamp converted to an event-zone date and back lands on the same day" {
    try std.testing.fuzz({}, checkRoundTrip, .{ .corpus = fuzz_corpus });
}

fn checkRoundTrip(_: void, smith: *std.testing.Smith) !void {
    const span: u64 = @intCast(timestamp_max.microseconds() - timestamp_min.microseconds());
    const offset = smith.valueRangeAtMost(u64, 0, span);
    const timestamp = timestamp_min.plus(@intCast(offset));
    const date = eventDate(timestamp);
    const start = startOfEventDay(date);
    const end = endOfEventDay(date);
    try std.testing.expect(!timestamp.before(start));
    try std.testing.expect(timestamp.before(start.plus(std.time.us_per_day)));
    // The first and last days of the range reach outside it in the event's zone.
    if (isInRange(start)) try std.testing.expectEqual(date, eventDate(start));
    if (isInRange(end)) try std.testing.expectEqual(date, eventDate(end));
    var buffer: [16]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buffer);
    try writeDate(&w, date);
    // A date reads back when its whole day in the event's zone is in range.
    if (isInRange(start) and isInRange(end)) {
        try std.testing.expectEqual(date, parseDate(w.buffered()).?);
    } else {
        try std.testing.expectEqual(null, parseDate(w.buffered()));
    }
}
