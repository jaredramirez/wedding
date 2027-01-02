//! The limits on requests that send email. Each is a count of `email_outbox` rows created
//! after a window's start, with no end: a row stamped after the request's own `now` counts
//! too. A request reads its clock before it waits for the guest's row lock, so the request it
//! waited for may have stamped its row later than this one's `now`; leaving that row out would
//! let both pass the limit. The loader counts them, and this file says whether one more is
//! allowed.

const std = @import("std");
const assert = std.debug.assert;
const time = @import("time.zig");

const Timestamp = time.Timestamp;

pub const Window = struct {
    /// How far back the window reaches. A row counts when it was created after `now` minus this.
    duration_us: i64,
    /// Rows the window allows. One more is refused.
    count_max: u32,

    pub const Row = struct {
        created_at: Timestamp,
        now: Timestamp,
    };

    /// Whether a row created at `row.created_at` counts toward the window at `row.now`: any
    /// row after the window's start, including one stamped after `now`.
    pub fn contains(window: Window, row: Row) bool {
        assert(window.duration_us > 0);
        const start = row.now.plus(-window.duration_us);
        return start.before(row.created_at);
    }

    /// The instant after which rows count, for a query's `created_at > $1`.
    pub fn since(window: Window, now: Timestamp) Timestamp {
        return now.plus(-window.duration_us);
    }
};

/// Login codes to one email: 3 per 15 minutes.
pub const login_codes_short: Window = .{ .duration_us = 15 * std.time.us_per_min, .count_max = 3 };
/// Login codes to one email: 10 per day, a rolling 24 hours. Only the outbox worker's caps
/// use the UTC day.
pub const login_codes_daily: Window = .{ .duration_us = std.time.us_per_day, .count_max = 10 };
/// Emails of any kind requested from one IP: 10 per hour.
pub const ip_emails: Window = .{ .duration_us = std.time.us_per_hour, .count_max = 10 };

/// Rows already in each window when an email to one address is requested from one IP.
pub const Counts = struct {
    /// Login codes to the address in `login_codes_short`.
    email_codes_short: u32 = 0,
    /// Login codes to the address in `login_codes_daily`.
    email_codes_daily: u32 = 0,
    /// Emails of any kind requested from the IP in `ip_emails`.
    ip_emails: u32 = 0,
};

/// Whether one more login code may be sent.
pub fn allowsLoginCode(counts: Counts) bool {
    return counts.email_codes_short < login_codes_short.count_max and
        counts.email_codes_daily < login_codes_daily.count_max and
        counts.ip_emails < ip_emails.count_max;
}

/// Whether one more claim confirmation may be sent. Only the IP's limit applies: a guest
/// claims once.
pub fn allowsConfirmation(counts: Counts) bool {
    return counts.ip_emails < ip_emails.count_max;
}

test "each limit allows up to its count and refuses the next" {
    try std.testing.expect(
        allowsLoginCode(.{ .email_codes_short = 2, .email_codes_daily = 9, .ip_emails = 9 }),
    );
    try std.testing.expect(!allowsLoginCode(.{ .email_codes_short = 3 }));
    try std.testing.expect(!allowsLoginCode(.{ .email_codes_daily = 10 }));
    try std.testing.expect(!allowsLoginCode(.{ .ip_emails = 10 }));
    try std.testing.expect(allowsConfirmation(.{ .email_codes_short = 99, .ip_emails = 9 }));
    try std.testing.expect(!allowsConfirmation(.{ .ip_emails = 10 }));
}

test "a window holds rows created after its start, and rows stamped after now" {
    const now = time.startOfUtcDay(.{ .year = 2027, .month = 4, .day = 1 });
    const start = now.plus(-15 * std.time.us_per_min);
    try std.testing.expect(!login_codes_short.contains(.{ .created_at = start, .now = now }));
    try std.testing.expect(
        login_codes_short.contains(.{ .created_at = start.plus(1), .now = now }),
    );
    try std.testing.expect(login_codes_short.contains(.{ .created_at = now, .now = now }));
    try std.testing.expect(login_codes_short.contains(.{ .created_at = now.plus(1), .now = now }));
    try std.testing.expectEqual(start, login_codes_short.since(now));
}

const state = @import("state.zig");

const fuzz_corpus: []const []const u8 = &.{
    // Two codes already sent to the address, nine emails from the IP, and then a code, a
    // confirmation and a code asked for: only the first is granted.
    state.fuzzInput(&.{
        .{ .int = 2 }, .{ .int = 2 }, .{ .int = 9 }, .{ .int = 0 }, .{ .int = 1 }, .{ .int = 0 },
    }),
};

test "fuzz: granting every allowed request never takes a window past its limit" {
    try std.testing.fuzz({}, checkLimits, .{ .corpus = fuzz_corpus });
}

fn checkLimits(_: void, smith: *std.testing.Smith) !void {
    // Requests for codes to one address from one IP, granting each that is allowed. Starting
    // at or below every limit, no window ends above its maximum, and with no earlier rows exactly
    // 3 are granted: the 15-minute limit binds first.
    var counts: Counts = .{
        .email_codes_short = smith.valueRangeAtMost(u32, 0, 3),
        .email_codes_daily = smith.valueRangeAtMost(u32, 0, 10),
        .ip_emails = smith.valueRangeAtMost(u32, 0, 10),
    };
    for (0..32) |_| {
        const confirmation = smith.value(bool);
        if (confirmation and allowsConfirmation(counts)) {
            counts.ip_emails += 1;
        } else if (!confirmation and allowsLoginCode(counts)) {
            counts.email_codes_short += 1;
            counts.email_codes_daily += 1;
            counts.ip_emails += 1;
        }
    }
    try std.testing.expect(counts.email_codes_short <= 3);
    try std.testing.expect(counts.email_codes_daily <= 10);
    try std.testing.expect(counts.ip_emails <= 10);
    var fresh: Counts = .{};
    var fresh_granted: u32 = 0;
    for (0..32) |_| {
        if (!allowsLoginCode(fresh)) continue;
        fresh.email_codes_short += 1;
        fresh.email_codes_daily += 1;
        fresh.ip_emails += 1;
        fresh_granted += 1;
    }
    try std.testing.expectEqual(3, fresh_granted);
}

/// Counts around each limit, for the decisions' fuzz targets.
pub fn fuzzCounts(smith: *std.testing.Smith) Counts {
    return .{
        .email_codes_short = smith.valueRangeAtMost(u32, 0, login_codes_short.count_max + 1),
        .email_codes_daily = smith.valueRangeAtMost(u32, 0, login_codes_daily.count_max + 1),
        .ip_emails = smith.valueRangeAtMost(u32, 0, ip_emails.count_max + 1),
    };
}
