//! Which queued email the worker sends next. Login codes go first, because a guest is waiting
//! for one. Each row gets `limits.outbox_attempts_max` attempts. The day's caps count rows
//! sent since 00:00 UTC, when Resend's quota resets, and keep
//! `limits.outbox_login_code_reserve` sends of the cap for login codes.
//!
//! A login code row older than a code's lifetime is never sent: the code in it no longer
//! works, so the guest asks for another.
//!
//! Retries are not spaced, by the owner's decision: a failing row may use its attempts within
//! seconds, on consecutive ticks, and after that it stays unsent until an operator looks at
//! `wedding outbox`.

const std = @import("std");
const assert = std.debug.assert;
const limits = @import("limits.zig");
const login = @import("login.zig");
const state = @import("state.zig");
const time = @import("time.zig");

const Timestamp = time.Timestamp;

/// An outbox row as the worker loads it.
pub const Row = struct {
    id: state.OutboxId,
    kind: state.EmailKind,
    attempts: u32,
    sent: bool,
    created_at: Timestamp,
};

/// What the worker loads each tick, as two queries, so that rows which wait for good or for
/// tomorrow cannot hide the rows behind them:
///
/// - `login_codes`: `kind = 'login_code'`, `sent_at is null`, `attempts <
///   limits.outbox_attempts_max` and `created_at > loginCodesSince(now)`, by `id`, at most
///   `limits.outbox_batch_max`.
/// - `confirmations`: `kind = 'claim_confirmation'`, `sent_at is null` and `attempts <
///   limits.outbox_attempts_max`, by `id`, at most `limits.outbox_batch_max`.
///
/// With those filters every row loaded is due, except a confirmation over the day's cap, and
/// the cap holds back every confirmation at once. `next` still skips a row that is sent, out
/// of attempts, stale or of the other kind, in case it is handed one.
pub const Batch = struct {
    login_codes: []const Row,
    confirmations: []const Row,
};

/// Rows sent since the start of the UTC day.
pub const SentToday = struct {
    all: u32,
    confirmations: u32,
};

pub const Options = struct {
    /// `EMAIL_DAILY_CAP`.
    daily_cap: u32,
    now: Timestamp,
};

pub const Choice = union(enum) {
    send: state.OutboxId,
    /// Nothing may be sent now: no row is due, or a cap is reached.
    wait,
};

/// The instant from which the worker counts today's sends.
pub fn dayStart(now: Timestamp) Timestamp {
    return time.utcDayStart(now);
}

/// The instant after which a login code row is still worth sending, for the query's
/// `created_at > $1`.
pub fn loginCodesSince(now: Timestamp) Timestamp {
    return now.plus(-login.code_lifetime_us);
}

/// How many confirmations a day may send under `daily_cap`.
pub fn confirmationsCap(daily_cap: u32) u32 {
    return daily_cap -| limits.outbox_login_code_reserve;
}

/// The oldest due login code, or else the oldest due confirmation, within the day's caps.
pub fn next(batch: Batch, sent: SentToday, options: Options) Choice {
    assert(batch.login_codes.len <= limits.outbox_batch_max);
    assert(batch.confirmations.len <= limits.outbox_batch_max);
    assert(sent.confirmations <= sent.all);
    if (sent.all >= options.daily_cap) return .wait;
    if (oldest(batch.login_codes, .login_code, options.now)) |id| return .{ .send = id };
    if (sent.confirmations >= confirmationsCap(options.daily_cap)) return .wait;
    const confirmation = oldest(batch.confirmations, .claim_confirmation, options.now);
    if (confirmation) |id| return .{ .send = id };
    return .wait;
}

/// Whether `row` may be sent at `now`.
fn isDue(row: Row, now: Timestamp) bool {
    if (row.sent or row.attempts >= limits.outbox_attempts_max) return false;
    return switch (row.kind) {
        .claim_confirmation => true,
        .login_code => loginCodesSince(now).before(row.created_at),
    };
}

/// Where an unsent row stands, as `wedding outbox` reports it.
pub const Status = enum {
    /// Due, and never tried.
    waiting,
    /// Due, and tried at least once without success.
    failing,
    /// Out of attempts: the worker never tries it again.
    failed,
    /// A login code past its lifetime, which the worker never sends.
    expired,
};

/// The status of `row`, which is unsent, at `now`. The worker sends a row exactly when it is
/// `waiting` or `failing` and the day's caps allow.
pub fn status(row: Row, now: Timestamp) Status {
    assert(!row.sent);
    if (row.attempts >= limits.outbox_attempts_max) return .failed;
    if (!isDue(row, now)) return .expired;
    return if (row.attempts == 0) .waiting else .failing;
}

test "an unsent row waits, fails, runs out of attempts, or expires as a login code" {
    const stale = test_now.plus(-login.code_lifetime_us);
    var code = testRow(1, .login_code, 0);
    try std.testing.expectEqual(.waiting, status(code, test_now));
    code.attempts = limits.outbox_attempts_max - 1;
    try std.testing.expectEqual(.failing, status(code, test_now));
    code.attempts = limits.outbox_attempts_max;
    try std.testing.expectEqual(.failed, status(code, test_now));
    code.attempts = 0;
    code.created_at = stale;
    try std.testing.expectEqual(.expired, status(code, test_now));
    // A confirmation has no lifetime.
    var confirmation = testRow(2, .claim_confirmation, 1);
    confirmation.created_at = stale;
    try std.testing.expectEqual(.failing, status(confirmation, test_now));
}

fn oldest(rows: []const Row, kind: state.EmailKind, now: Timestamp) ?state.OutboxId {
    var found: ?state.OutboxId = null;
    for (rows) |row| {
        if (row.kind != kind or !isDue(row, now)) continue;
        if (found == null or @backingInt(row.id) < @backingInt(found.?)) found = row.id;
    }
    return found;
}

const test_now = time.startOfUtcDay(.{ .year = 2027, .month = 4, .day = 1 }).plus(
    12 * std.time.us_per_hour,
);
const test_options: Options = .{ .daily_cap = 100, .now = test_now };
const nothing_sent: SentToday = .{ .all = 0, .confirmations = 0 };

fn testRow(id: i64, kind: state.EmailKind, attempts: u32) Row {
    return .{
        .id = @fromBackingInt(id),
        .kind = kind,
        .attempts = attempts,
        .sent = false,
        .created_at = test_now.plus(-std.time.us_per_min),
    };
}

fn expectSend(expected: i64, choice: Choice) !void {
    try std.testing.expectEqual(Choice{ .send = @fromBackingInt(expected) }, choice);
}

test "login codes go before older confirmations, and the oldest of a kind goes first" {
    const codes = [_]Row{ testRow(5, .login_code, 0), testRow(3, .login_code, 0) };
    const confirmations = [_]Row{
        testRow(2, .claim_confirmation, 0),
        testRow(1, .claim_confirmation, 0),
    };
    const both: Batch = .{ .login_codes = &codes, .confirmations = &confirmations };
    try expectSend(3, next(both, nothing_sent, test_options));
    const only: Batch = .{ .login_codes = &.{}, .confirmations = &confirmations };
    try expectSend(1, next(only, nothing_sent, test_options));
}

test "a row with five attempts, or already sent, is not picked" {
    var sent = testRow(1, .login_code, 0);
    sent.sent = true;
    const rows = [_]Row{ sent, testRow(2, .login_code, 5), testRow(3, .login_code, 4) };
    const batch: Batch = .{ .login_codes = &rows, .confirmations = &.{} };
    try expectSend(3, next(batch, nothing_sent, test_options));
    const stuck: Batch = .{ .login_codes = rows[0..2], .confirmations = &.{} };
    try std.testing.expectEqual(.wait, next(stuck, nothing_sent, test_options));
}

test "a login code row is sent until the code's lifetime has passed, and never after" {
    var row = testRow(1, .login_code, 0);
    const batch: Batch = .{ .login_codes = (&row)[0..1], .confirmations = &.{} };
    // A row created exactly 10 minutes ago holds a code that expired just now.
    row.created_at = test_now.plus(-10 * std.time.us_per_min + 1);
    try expectSend(1, next(batch, nothing_sent, test_options));
    row.created_at = test_now.plus(-10 * std.time.us_per_min);
    try std.testing.expectEqual(.wait, next(batch, nothing_sent, test_options));
    try std.testing.expectEqual(row.created_at, loginCodesSince(test_now));
}

test "the daily cap stops every email, and confirmations stop 20 short of it" {
    const codes = [_]Row{testRow(2, .login_code, 0)};
    const confirmations = [_]Row{testRow(1, .claim_confirmation, 0)};
    const both: Batch = .{ .login_codes = &codes, .confirmations = &confirmations };
    const only: Batch = .{ .login_codes = &.{}, .confirmations = &confirmations };
    const full: SentToday = .{ .all = 100, .confirmations = 0 };
    try std.testing.expectEqual(.wait, next(both, full, test_options));
    const one_left: SentToday = .{ .all = 99, .confirmations = 79 };
    try expectSend(2, next(both, one_left, test_options));
    try expectSend(1, next(only, one_left, test_options));
    const reserve_left: SentToday = .{ .all = 80, .confirmations = 80 };
    try std.testing.expectEqual(.wait, next(only, reserve_left, test_options));
    try std.testing.expectEqual(0, confirmationsCap(15));
}

/// A full batch of each kind, too large for a test's stack.
var test_codes: [limits.outbox_batch_max]Row = undefined;
var test_confirmations: [limits.outbox_batch_max]Row = undefined;

test "rows that wait for good or for tomorrow never hide a due login code or confirmation" {
    // A full batch of confirmations held back by the cap, and a login code behind them.
    for (&test_confirmations, 0..) |*row, index| {
        row.* = testRow(@intCast(index + 1), .claim_confirmation, 0);
    }
    const code = [_]Row{testRow(limits.outbox_batch_max + 1, .login_code, 0)};
    const capped: SentToday = .{ .all = 80, .confirmations = 80 };
    const behind_capped: Batch = .{ .login_codes = &code, .confirmations = &test_confirmations };
    try expectSend(limits.outbox_batch_max + 1, next(behind_capped, capped, test_options));
    // A full batch of login codes out of attempts, which the loader should have left out,
    // and a due confirmation.
    for (&test_codes, 0..) |*row, index| {
        row.* = testRow(@intCast(index + 1), .login_code, limits.outbox_attempts_max);
    }
    const confirmation = [_]Row{testRow(limits.outbox_batch_max + 1, .claim_confirmation, 0)};
    const behind_stuck: Batch = .{ .login_codes = &test_codes, .confirmations = &confirmation };
    try expectSend(limits.outbox_batch_max + 1, next(behind_stuck, nothing_sent, test_options));
}

const fuzz_corpus: []const []const u8 = &.{
    // Login codes 1, out of attempts, and 2, past the code's lifetime, then 3 and 4, due:
    // 3, the older, is sent, before the due confirmation 1001.
    fuzzNextInput(.{
        .login_codes = &.{
            .{ .attempts = limits.outbox_attempts_max },
            .{ .age_us = 10 * std.time.us_per_min },
            .{},
            .{},
        },
        .confirmations = &.{.{ .kind = .claim_confirmation }},
    }),
    // A due confirmation with one send of the confirmations' cap left: it is sent.
    fuzzNextInput(.{
        .confirmations = &.{.{ .kind = .claim_confirmation }},
        .sent_all = 79,
        .sent_confirmations = 79,
    }),
    // The same confirmation once the confirmations reach the reserve: nothing is sent.
    fuzzNextInput(.{
        .confirmations = &.{.{ .kind = .claim_confirmation }},
        .sent_all = 80,
        .sent_confirmations = 80,
    }),
    // A confirmation in the login code batch and a login code in the confirmation batch,
    // both skipped: the confirmation 1002 is sent.
    fuzzNextInput(.{
        .login_codes = &.{.{ .kind = .claim_confirmation }},
        .confirmations = &.{ .{}, .{ .kind = .claim_confirmation } },
    }),
};

/// A row of a hand-written input for `checkNext`, one id after the row before it.
const FuzzRow = struct {
    kind: state.EmailKind = .login_code,
    attempts: u32 = 0,
    /// How long before `test_now` it was created.
    age_us: i64 = std.time.us_per_min,
};

/// Smith input that makes `checkNext` read these batches, a cap of 100 and these counts.
/// Login codes have ids from 1 and confirmations from 1001.
fn fuzzNextInput(comptime input: struct {
    login_codes: []const FuzzRow = &.{},
    confirmations: []const FuzzRow = &.{},
    sent_all: u32 = 0,
    sent_confirmations: u32 = 0,
}) []const u8 {
    comptime {
        var choices: []const state.FuzzChoice = &.{};
        for ([_][]const FuzzRow{ input.login_codes, input.confirmations }) |rows| {
            choices = choices ++ &[_]state.FuzzChoice{.{ .int = rows.len }};
            for (rows) |row| choices = choices ++ &[_]state.FuzzChoice{
                .{ .signed = 1 },
                .{ .int = @backingInt(row.kind) },
                .{ .int = row.attempts },
                .{ .int = 0 },
                .{ .signed = row.age_us },
            };
            // `fuzzRows` swaps the first row with the one this picks: itself.
            if (rows.len > 1) choices = choices ++ &[_]state.FuzzChoice{.{ .int = 0 }};
        }
        return state.fuzzInput(choices ++ &[_]state.FuzzChoice{
            .{ .int = 100 },
            .{ .int = input.sent_all },
            .{ .int = input.sent_confirmations },
        });
    }
}

test "fuzz: never picks a sent row, never exceeds the cap, and picks login codes first" {
    try std.testing.fuzz({}, checkNext, .{ .corpus = fuzz_corpus });
}

/// Rows the fuzzer chose, with unique ids in any order, as an identity column makes them.
fn fuzzRows(
    smith: *std.testing.Smith,
    rows: *[limits.outbox_batch_max]Row,
    first_id: i64,
) []Row {
    const count = smith.valueRangeAtMost(u8, 0, limits.outbox_batch_max);
    var next_id = first_id;
    for (rows[0..count]) |*each| {
        next_id += smith.valueRangeAtMost(i64, 1, 3);
        each.* = .{
            .id = @fromBackingInt(next_id),
            // Now and then the loader hands over a row of the other kind.
            .kind = smith.value(state.EmailKind),
            .attempts = smith.valueRangeAtMost(u32, 0, limits.outbox_attempts_max + 1),
            .sent = smith.value(bool),
            .created_at = test_now.plus(
                -smith.valueRangeAtMost(i64, 0, 20 * std.time.us_per_min),
            ),
        };
    }
    if (count > 1) std.mem.swap(Row, &rows[0], &rows[smith.index(count)]);
    return rows[0..count];
}

fn checkNext(_: void, smith: *std.testing.Smith) !void {
    var codes_buffer: [limits.outbox_batch_max]Row = undefined;
    var confirmations_buffer: [limits.outbox_batch_max]Row = undefined;
    const batch: Batch = .{
        .login_codes = fuzzRows(smith, &codes_buffer, 0),
        .confirmations = fuzzRows(smith, &confirmations_buffer, 1000),
    };
    const cap = smith.valueRangeAtMost(u32, 0, 120);
    const all = smith.valueRangeAtMost(u32, 0, 130);
    const sent: SentToday = .{ .all = all, .confirmations = smith.valueRangeAtMost(u32, 0, all) };
    const choice = next(batch, sent, .{ .daily_cap = cap, .now = test_now });
    // What may be sent, worked out from the rules: a row is due when it is unsent, has
    // attempts left, and, for a login code, was created less than 10 minutes ago.
    const lifetime_start = test_now.plus(-10 * std.time.us_per_min);
    const oldest_code = fuzzOldest(batch.login_codes, .login_code, lifetime_start);
    const oldest_confirmation = fuzzOldest(
        batch.confirmations,
        .claim_confirmation,
        lifetime_start,
    );
    // Confirmations stop 20 sends short of the cap.
    const confirmations_allowed = sent.confirmations + 20 < cap;
    var expected: ?i64 = null;
    if (sent.all < cap) expected = oldest_code;
    if (expected == null and sent.all < cap and confirmations_allowed) {
        expected = oldest_confirmation;
    }
    switch (choice) {
        .wait => try std.testing.expectEqual(null, expected),
        .send => |id| try std.testing.expectEqual(expected, @backingInt(id)),
    }
    // `wedding outbox` calls a row of its own kind waiting or failing exactly when it is due.
    for ([_][]const Row{ batch.login_codes, batch.confirmations }) |rows| for (rows) |row| {
        if (row.sent) continue;
        const shown = status(row, test_now);
        const due = row.attempts < 5 and
            (row.kind == .claim_confirmation or lifetime_start.before(row.created_at));
        try std.testing.expectEqual(due, shown == .waiting or shown == .failing);
        if (due) try std.testing.expectEqual(row.attempts == 0, shown == .waiting);
    };
}

/// The smallest id of a due row of `kind` in `rows`, by the rule stated in `checkNext`.
fn fuzzOldest(rows: []const Row, kind: state.EmailKind, lifetime_start: Timestamp) ?i64 {
    var found: ?i64 = null;
    for (rows) |row| {
        if (row.kind != kind or row.sent or row.attempts >= 5) continue;
        if (kind == .login_code and !lifetime_start.before(row.created_at)) continue;
        const id = @backingInt(row.id);
        if (found == null or id < found.?) found = id;
    }
    return found;
}
