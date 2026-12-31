//! Which queued email the worker sends next, and what it writes back. Login codes go first,
//! because a guest is waiting for one. Each row gets `limits.outbox_attempts_max` attempts,
//! each counted by `claim` before the request goes out, so a worker that dies mid-send uses
//! one up too. The day's caps count rows sent since 00:00 UTC, when Resend's quota resets,
//! and keep `limits.outbox_login_code_reserve` sends of the cap for login codes.
//!
//! A login code row older than a code's lifetime is never sent: the code in it no longer
//! works, so the guest asks for another.
//!
//! A row is sent only while a guest has its address. One whose address no guest has now, as
//! after `wedding unlink-email`, and one holding a stored value core refuses, are set aside:
//! `setAside` gives the row its last attempt and a `last_error` saying why, so the worker
//! never looks at it again and `wedding outbox` shows it as `set_aside`.
//!
//! Retries are not spaced, by the owner's decision: a failing row may use its attempts within
//! seconds, on consecutive ticks, and after that it stays unsent until an operator queues it
//! again with `wedding retry-email`, whose rule is `decideRetry`.
//!
//! A refusal that is the account's and not the row's, a wrong or revoked key, an unverified
//! domain, or Resend's rate limit or quota, uses up no attempt: `record` gives back the one the
//! claim counted, and the row is sent once the account is fixed. See `isAccountRefusal`.

const std = @import("std");
const assert = std.debug.assert;
const actions = @import("actions.zig");
const limits = @import("limits.zig");
const login = @import("login.zig");
const state = @import("state.zig");
const time = @import("time.zig");

const Action = actions.Action;
const Timestamp = time.Timestamp;

/// An outbox row as the worker loads it.
pub const Row = struct {
    id: state.OutboxId,
    kind: state.EmailKind,
    attempts: u32,
    sent: bool,
    created_at: Timestamp,
    /// Whether a guest has the row's address now.
    address_held: bool,
    /// Whether `setAside` wrote the row's `last_error`.
    set_aside: bool,
    /// Whether the last send was refused for the account, as `record` writes it.
    account_refused: bool = false,
};

/// A row of a batch that the loader refused: one of its stored values breaks core's rules.
pub const Refused = struct {
    id: state.OutboxId,
    /// The column, as `db/check.zig` names it.
    column: []const u8,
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
/// Each row says whether a guest has its address. A row whose values the loader refuses is in
/// `refused` instead of its batch.
///
/// With those filters every row loaded is live, except a confirmation over the day's cap, and
/// the cap holds back every confirmation at once. `next` still skips a row that is sent, out
/// of attempts, stale, set aside or of the other kind, in case it is handed one.
pub const Batch = struct {
    login_codes: []const Row,
    confirmations: []const Row,
    refused: []const Refused,
};

/// Memory a `Batch` is loaded into.
pub const Buffers = struct {
    login_codes: [limits.outbox_batch_max]Row,
    confirmations: [limits.outbox_batch_max]Row,
    refused: [2 * limits.outbox_batch_max]Refused,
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
    /// Claim this row with `claim`, then send it.
    send: Row,
    /// Write `setAside` for it instead of sending it.
    set_aside: SetAside,
    /// Nothing may be sent now: no row is due, or a cap is reached.
    wait,
};

pub const SetAside = struct {
    id: state.OutboxId,
    reason: Reason,
};

/// Why a row is set aside, as `writeSetAside` says it in `last_error`.
pub const Reason = union(enum) {
    /// No guest has the row's address now, as after `wedding unlink-email`.
    address_not_held,
    /// The row's value in this column breaks core's rules.
    stored_value: []const u8,
};

/// What came of one send.
pub const Result = union(enum) {
    /// The provider took the email. Its id, or empty when its answer held none.
    accepted: []const u8,
    /// It did not, or the worker cannot tell, with no answer from the provider, as after a
    /// timeout: what an operator reads in `last_error`, such as `resend: timeout`. Never the
    /// address, the body or a key.
    failed: []const u8,
    /// The provider answered, and not with a 2xx. `record` decides from `status` whether the
    /// refusal is the row's or the account's.
    rejected: Rejected,
};

pub const Rejected = struct {
    /// The HTTP status, 100 to 599 and not 2xx.
    status: u16,
    /// As for `failed`, such as `resend 422 validation_error`, at most
    /// `account_refused_text_bytes_max`, so the account's prefix still fits.
    text: []const u8,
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

/// A refused row first, to set aside, since that sends nothing. Then the oldest live login
/// code, or else the oldest live confirmation, within the day's caps: sent when a guest has its
/// address, and otherwise set aside.
pub fn next(batch: Batch, sent: SentToday, options: Options) Choice {
    assert(batch.login_codes.len <= limits.outbox_batch_max);
    assert(batch.confirmations.len <= limits.outbox_batch_max);
    assert(batch.refused.len <= 2 * limits.outbox_batch_max);
    assert(sent.confirmations <= sent.all);
    if (batch.refused.len > 0) {
        const refused = batch.refused[0];
        const reason: Reason = .{ .stored_value = refused.column };
        return .{ .set_aside = .{ .id = refused.id, .reason = reason } };
    }
    if (sent.all >= options.daily_cap) return .wait;
    if (pick(batch.login_codes, .login_code, options.now)) |choice| return choice;
    if (sent.confirmations >= confirmationsCap(options.daily_cap)) return .wait;
    if (pick(batch.confirmations, .claim_confirmation, options.now)) |choice| return choice;
    return .wait;
}

fn pick(rows: []const Row, kind: state.EmailKind, now: Timestamp) ?Choice {
    var found: ?Row = null;
    for (rows) |row| {
        if (row.kind != kind or !isLive(row, now)) continue;
        if (found == null or @backingInt(row.id) < @backingInt(found.?.id)) found = row;
    }
    const row = found orelse return null;
    if (!row.address_held) return .{ .set_aside = .{ .id = row.id, .reason = .address_not_held } };
    assert(isDue(row, now));
    return .{ .send = row };
}

/// Whether the worker may still do something with `row`: send it, or set it aside.
fn isLive(row: Row, now: Timestamp) bool {
    if (row.sent or row.set_aside or row.attempts >= limits.outbox_attempts_max) return false;
    return switch (row.kind) {
        .claim_confirmation => true,
        .login_code => loginCodesSince(now).before(row.created_at),
    };
}

/// Whether `row` may be sent at `now`.
fn isDue(row: Row, now: Timestamp) bool {
    return isLive(row, now) and row.address_held;
}

/// The action that counts an attempt for `row`, which `next` chose to send, before the request
/// goes out. It changes the row only while its attempts are still those loaded, so a second
/// worker that loaded the same row changes nothing and sends nothing.
pub fn claim(row: Row, now: Timestamp) Action {
    assert(isDue(row, now));
    return .{ .claim_email = .{ .email = row.id, .attempts = row.attempts } };
}

/// The action that records what came of sending the row with `id`, claimed before, which the
/// claim left with `attempts`. A refusal of the account gives back the attempt the claim
/// counted, while the row's `attempts` is still `attempts`; every other failure keeps it. A
/// worker killed between the claim and the record gives nothing back, so a send that may have
/// reached the provider always counts.
pub fn record(id: state.OutboxId, attempts: u32, result: Result, now: Timestamp) Action {
    assert(attempts >= 1 and attempts <= limits.outbox_attempts_max);
    return switch (result) {
        .accepted => |provider_id| accepted: {
            assert(isProviderId(provider_id));
            break :accepted .{ .mark_email_sent = .{
                .email = id,
                .provider_id = provider_id,
                .at = now,
            } };
        },
        .failed => |last_error| failed: {
            assert(last_error.len > 0);
            assert(isLastError(last_error));
            assert(!isSetAside(last_error));
            assert(!isAccountRefused(last_error));
            break :failed .{ .record_email_failure = .{ .email = id, .last_error = last_error } };
        },
        .rejected => |rejected| rejected: {
            assert(rejected.status >= 100 and rejected.status <= 599);
            assert(rejected.status < 200 or rejected.status >= 300);
            assert(rejected.text.len > 0 and rejected.text.len <= account_refused_text_bytes_max);
            assert(isLastError(rejected.text));
            assert(!isSetAside(rejected.text) and !isAccountRefused(rejected.text));
            if (!isAccountRefusal(rejected.status)) break :rejected .{ .record_email_failure = .{
                .email = id,
                .last_error = rejected.text,
            } };
            break :rejected .{ .record_account_refusal = .{
                .email = id,
                .attempts = attempts,
                .text = rejected.text,
            } };
        },
    };
}

/// Whether a provider's answer with `status` refuses the account rather than the row, so every
/// row would fail the same way: 401, a key missing, wrong or revoked; 403, a key not active or
/// suspended, a `from` domain not verified, or a sender in Resend's testing mode writing to
/// anyone but the account's own address; 429, Resend's rate limit or its daily or monthly
/// quota. Nothing was sent, so the attempt is given back and the tick ends. A 400 may be a
/// malformed key too, and Resend names it as it names a bad field, so it stays the row's.
pub fn isAccountRefusal(http_status: u16) bool {
    return http_status == 401 or http_status == 403 or http_status == 429;
}

/// What `last_error` of a row whose last send was refused for the account starts with.
pub const account_refused_prefix = "account refused: ";

/// Bytes of a `Rejected.text`, so the prefix and it fit `last_error`.
pub const account_refused_text_bytes_max = limits.outbox_error_bytes_max -
    account_refused_prefix.len;

/// The `last_error` of a row whose send was refused for the account with `text`.
pub fn writeAccountRefusal(w: *std.Io.Writer, text: []const u8) std.Io.Writer.Error!void {
    assert(text.len <= account_refused_text_bytes_max);
    try w.print("{s}{s}", .{ account_refused_prefix, text });
}

/// Whether `last_error` says the row's last send was refused for the account.
pub fn isAccountRefused(last_error: []const u8) bool {
    return std.mem.startsWith(u8, last_error, account_refused_prefix);
}

/// The action that sets a row aside, as `next` chose.
pub fn setAside(aside: SetAside) Action {
    switch (aside.reason) {
        .address_not_held => {},
        .stored_value => |column| assert(column.len > 0),
    }
    return .{ .set_aside_email = .{ .email = aside.id, .reason = aside.reason } };
}

/// What `last_error` of a row set aside starts with.
pub const set_aside_prefix = "set aside: ";

/// The `last_error` of a row set aside for `reason`.
pub fn writeSetAside(w: *std.Io.Writer, reason: Reason) std.Io.Writer.Error!void {
    try w.writeAll(set_aside_prefix);
    switch (reason) {
        .address_not_held => try w.writeAll("no guest has this address now"),
        .stored_value => |column| {
            assert(column.len <= limits.outbox_set_aside_column_bytes_max);
            try w.print("a stored value breaks core's rules: {s}", .{column});
        },
    }
}

/// Whether `last_error` says the row was set aside.
pub fn isSetAside(last_error: []const u8) bool {
    return std.mem.startsWith(u8, last_error, set_aside_prefix);
}

/// A provider's id for a sent email: empty, or letters, digits, `-` and `_`, as a UUID is.
pub fn isProviderId(text: []const u8) bool {
    if (text.len > limits.provider_id_bytes_max) return false;
    for (text) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_') return false;
    }
    return true;
}

/// What `last_error` may hold: printable ASCII, one line, at most `outbox_error_bytes_max`
/// bytes, so `wedding outbox` prints nothing a terminal would act on.
pub fn isLastError(text: []const u8) bool {
    if (text.len > limits.outbox_error_bytes_max) return false;
    for (text) |c| if (c < ' ' or c > '~') return false;
    return true;
}

/// A subject as the views write one: valid UTF-8, one line with no control characters, so no
/// header the provider builds from it can be split, and at most `email_subject_bytes_max`.
pub fn isSubject(text: []const u8) bool {
    if (text.len == 0 or text.len > limits.email_subject_bytes_max) return false;
    return isText(text, .line);
}

/// A body as the views write one: valid UTF-8 of at most `bytes_max` bytes, whose only control
/// characters are line breaks.
pub fn isBody(text: []const u8, bytes_max: usize) bool {
    if (text.len == 0 or text.len > bytes_max) return false;
    return isText(text, .lines);
}

/// The same, for a line and for text of several lines.
fn isText(text: []const u8, shape: enum { line, lines }) bool {
    if (!std.unicode.utf8ValidateSlice(text)) return false;
    for (text) |c| {
        if (c == '\n' and shape == .lines) continue;
        if (c < ' ' or c == 0x7f) return false;
    }
    return true;
}

comptime {
    // The longest reason `writeSetAside` writes fits `last_error`.
    const longest = set_aside_prefix.len + "a stored value breaks core's rules: ".len +
        limits.outbox_set_aside_column_bytes_max;
    assert(longest <= limits.outbox_error_bytes_max);
}

/// Where an unsent row stands, as `wedding outbox` reports it.
pub const Status = enum {
    /// Due, and never tried.
    waiting,
    /// Due, and tried at least once without success.
    failing,
    /// Due, and its last send was refused for the account, which no attempt was spent on: it
    /// is sent once the account is fixed, as `isAccountRefusal` says.
    account_refused,
    /// Out of attempts: the worker never tries it again.
    failed,
    /// A login code past its lifetime, which the worker never sends.
    expired,
    /// Set aside, or about to be: no guest has its address, or a stored value is refused.
    set_aside,
};

/// The status of `row`, which is unsent, at `now`. The worker sends a row exactly when it is
/// `waiting`, `failing` or `account_refused` and the day's caps allow.
pub fn status(row: Row, now: Timestamp) Status {
    assert(!row.sent);
    if (row.set_aside) return .set_aside;
    if (row.attempts >= limits.outbox_attempts_max) return .failed;
    if (!isLive(row, now)) return .expired;
    if (!row.address_held) return .set_aside;
    if (row.account_refused) return .account_refused;
    return if (row.attempts == 0) .waiting else .failing;
}

pub const RetryOutcome = enum {
    /// Its attempts are spent, on the provider's failures or by a set-aside whose reason no
    /// longer holds: `attempts` goes back to 0 and `last_error` is cleared.
    queued,
    not_found,
    sent,
    /// A login code past its lifetime, which the worker never sends.
    expired,
    /// No guest has its address now, so the worker would set it aside again.
    address_not_held,
    /// The worker has attempts left for it: it is waiting, failing or refused for the account.
    still_queued,

    pub fn isRefusal(outcome: RetryOutcome) bool {
        return outcome != .queued;
    }
};

pub const RetryDecision = actions.Decision(RetryOutcome);

/// `wedding retry-email`: queues `row` again when the worker would send it now but for its
/// spent attempts. `row` is as its loader read it, every value checked as the worker's loaders
/// check them, so a row set aside for a stored value that was since repaired is queued, and
/// one still holding it never reaches here. A row set aside because no guest had its address
/// is queued once a guest has it again. The daily caps still decide when the worker sends it.
pub fn decideRetry(row: ?Row, now: Timestamp) RetryDecision {
    const found = row orelse return .refuse(.not_found);
    if (found.sent) return .refuse(.sent);
    if (found.kind == .login_code and !loginCodesSince(now).before(found.created_at)) {
        return .refuse(.expired);
    }
    if (!found.address_held) return .refuse(.address_not_held);
    if (!found.set_aside and found.attempts < limits.outbox_attempts_max) {
        return .refuse(.still_queued);
    }
    var decision: RetryDecision = .{ .outcome = .queued };
    decision.add(.{ .retry_email = .{ .email = found.id, .attempts = found.attempts } });
    return decision;
}

test "an unsent row waits, fails, runs out of attempts, expires as a login code, or is set aside" {
    const stale = test_now.plus(-login.code_lifetime_us);
    var code = testRow(1, .login_code, 0);
    try std.testing.expectEqual(.waiting, status(code, test_now));
    code.attempts = limits.outbox_attempts_max - 1;
    try std.testing.expectEqual(.failing, status(code, test_now));
    code.attempts = limits.outbox_attempts_max;
    try std.testing.expectEqual(.failed, status(code, test_now));
    code.set_aside = true;
    try std.testing.expectEqual(.set_aside, status(code, test_now));
    code.set_aside = false;
    code.attempts = 0;
    code.created_at = stale;
    try std.testing.expectEqual(.expired, status(code, test_now));
    // A confirmation has no lifetime.
    var confirmation = testRow(2, .claim_confirmation, 1);
    confirmation.created_at = stale;
    try std.testing.expectEqual(.failing, status(confirmation, test_now));
    // No guest has its address: the worker sets it aside when it reaches it.
    confirmation.address_held = false;
    try std.testing.expectEqual(.set_aside, status(confirmation, test_now));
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
        .address_held = true,
        .set_aside = false,
    };
}

fn testBatch(login_codes: []const Row, confirmations: []const Row) Batch {
    return .{ .login_codes = login_codes, .confirmations = confirmations, .refused = &.{} };
}

fn expectSend(expected: i64, choice: Choice) !void {
    try std.testing.expectEqual(@as(state.OutboxId, @fromBackingInt(expected)), choice.send.id);
}

test "login codes go before older confirmations, and the oldest of a kind goes first" {
    const codes = [_]Row{ testRow(5, .login_code, 0), testRow(3, .login_code, 0) };
    const confirmations = [_]Row{
        testRow(2, .claim_confirmation, 0),
        testRow(1, .claim_confirmation, 0),
    };
    try expectSend(3, next(testBatch(&codes, &confirmations), nothing_sent, test_options));
    try expectSend(1, next(testBatch(&.{}, &confirmations), nothing_sent, test_options));
}

test "a row with five attempts, already sent, or set aside is not picked" {
    var sent = testRow(1, .login_code, 0);
    sent.sent = true;
    var aside = testRow(2, .login_code, 0);
    aside.set_aside = true;
    const rows = [_]Row{ sent, aside, testRow(3, .login_code, 5), testRow(4, .login_code, 4) };
    try expectSend(4, next(testBatch(&rows, &.{}), nothing_sent, test_options));
    const stuck = testBatch(rows[0..3], &.{});
    try std.testing.expectEqual(.wait, next(stuck, nothing_sent, test_options));
}

test "a login code row is sent until the code's lifetime has passed, and never after" {
    var row = testRow(1, .login_code, 0);
    const batch = testBatch((&row)[0..1], &.{});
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
    const both = testBatch(&codes, &confirmations);
    const only = testBatch(&.{}, &confirmations);
    const full: SentToday = .{ .all = 100, .confirmations = 0 };
    try std.testing.expectEqual(.wait, next(both, full, test_options));
    const one_left: SentToday = .{ .all = 99, .confirmations = 79 };
    try expectSend(2, next(both, one_left, test_options));
    try expectSend(1, next(only, one_left, test_options));
    const reserve_left: SentToday = .{ .all = 80, .confirmations = 80 };
    try std.testing.expectEqual(.wait, next(only, reserve_left, test_options));
    try std.testing.expectEqual(0, confirmationsCap(15));
}

test "a row whose address no guest has, or that the loader refused, is set aside, not sent" {
    var unheld = testRow(1, .login_code, 0);
    unheld.address_held = false;
    const codes = [_]Row{ unheld, testRow(2, .login_code, 0) };
    const first = next(testBatch(&codes, &.{}), nothing_sent, test_options);
    try std.testing.expectEqual(@as(state.OutboxId, @fromBackingInt(1)), first.set_aside.id);
    try std.testing.expectEqual(.address_not_held, first.set_aside.reason);
    // A refused row goes first, even at the cap, since setting it aside sends nothing.
    const refused = [_]Refused{.{ .id = @fromBackingInt(9), .column = "created_at" }};
    const batch: Batch = .{ .login_codes = codes[1..], .confirmations = &.{}, .refused = &refused };
    const full: SentToday = .{ .all = 100, .confirmations = 0 };
    const aside = next(batch, full, test_options).set_aside;
    try std.testing.expectEqual(@as(state.OutboxId, @fromBackingInt(9)), aside.id);
    try std.testing.expectEqualStrings("created_at", aside.reason.stored_value);
}

test "a claim counts the attempt loaded, and a record writes what came of the send" {
    const row = testRow(7, .login_code, 2);
    const claimed = claim(row, test_now).claim_email;
    try std.testing.expectEqual(row.id, claimed.email);
    try std.testing.expectEqual(2, claimed.attempts);
    const uuid = "4ef9a417-02e9-4d39-ad75-9611e0fcc33c";
    const sent = record(row.id, 3, .{ .accepted = uuid }, test_now);
    try std.testing.expectEqual(test_now, sent.mark_email_sent.at);
    const failed = record(row.id, 3, .{ .failed = "resend: timeout" }, test_now);
    try std.testing.expectEqualStrings("resend: timeout", failed.record_email_failure.last_error);
}

test "a 401, 403 or 429 gives back the claimed attempt; a 400, 409, 422 or 5xx keeps it" {
    for ([_]u16{ 401, 403, 429 }) |http_status| {
        const text = "resend 401 validation_error";
        const refused = record(@fromBackingInt(7), 3, .{ .rejected = .{
            .status = http_status,
            .text = text,
        } }, test_now).record_account_refusal;
        try std.testing.expectEqual(3, refused.attempts);
        try std.testing.expectEqualStrings(text, refused.text);
    }
    for ([_]u16{ 400, 404, 409, 422, 500, 503, 302 }) |http_status| {
        const failed = record(@fromBackingInt(7), 3, .{ .rejected = .{
            .status = http_status,
            .text = "resend 422 validation_error",
        } }, test_now).record_email_failure;
        try std.testing.expectEqualStrings("resend 422 validation_error", failed.last_error);
    }
    var buffer: [limits.outbox_error_bytes_max]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buffer);
    try writeAccountRefusal(&w, long_x[0..account_refused_text_bytes_max]);
    try std.testing.expect(isLastError(w.buffered()));
    try std.testing.expect(isAccountRefused(w.buffered()));
    try std.testing.expect(!isSetAside(w.buffered()));
    try std.testing.expect(!isAccountRefused("resend 401 validation_error"));
}

test "retry queues a row whose attempts are spent and which the worker would send now" {
    var failed = testRow(3, .claim_confirmation, limits.outbox_attempts_max);
    const queued = decideRetry(failed, test_now);
    try std.testing.expectEqual(.queued, queued.outcome);
    const action = queued.slice()[0].retry_email;
    try std.testing.expectEqual(failed.id, action.email);
    try std.testing.expectEqual(limits.outbox_attempts_max, action.attempts);
    // Set aside, for an address a guest has again or a value since repaired: queued.
    var aside = testRow(4, .login_code, limits.outbox_attempts_max);
    aside.set_aside = true;
    try std.testing.expectEqual(.queued, decideRetry(aside, test_now).outcome);
    try std.testing.expectEqual(.not_found, decideRetry(null, test_now).outcome);
    aside.address_held = false;
    try std.testing.expectEqual(.address_not_held, decideRetry(aside, test_now).outcome);
    // A login code exactly as old as a code's lifetime is expired; a confirmation never is.
    var code = testRow(5, .login_code, limits.outbox_attempts_max);
    code.created_at = test_now.plus(-login.code_lifetime_us + 1);
    try std.testing.expectEqual(.queued, decideRetry(code, test_now).outcome);
    code.created_at = test_now.plus(-login.code_lifetime_us);
    try std.testing.expectEqual(.expired, decideRetry(code, test_now).outcome);
    failed.created_at = code.created_at;
    try std.testing.expectEqual(.queued, decideRetry(failed, test_now).outcome);
    // The worker still has it: waiting, failing, or refused for the account.
    var refused = testRow(6, .claim_confirmation, limits.outbox_attempts_max - 1);
    refused.account_refused = true;
    try std.testing.expectEqual(.still_queued, decideRetry(refused, test_now).outcome);
    try std.testing.expectEqual(.account_refused, status(refused, test_now));
    failed.sent = true;
    try std.testing.expectEqual(.sent, decideRetry(failed, test_now).outcome);
}

/// Text longer than every bound the tests try.
const long_x: [256]u8 = @splat('x');

test "a set-aside reason fits last_error and reads back as set aside, and others do not" {
    var buffer: [limits.outbox_error_bytes_max]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buffer);
    try writeSetAside(&w, .{ .stored_value = long_x[0..limits.outbox_set_aside_column_bytes_max] });
    try std.testing.expect(isSetAside(w.buffered()));
    try std.testing.expect(isLastError(w.buffered()));
    w.end = 0;
    try writeSetAside(&w, .address_not_held);
    try std.testing.expectEqualStrings("set aside: no guest has this address now", w.buffered());
    try std.testing.expect(!isSetAside("resend 500 api_error"));
    // `last_error` is one printable line, never a terminal escape.
    try std.testing.expect(!isLastError("resend\x1b[2J"));
    try std.testing.expect(!isLastError("a\nb"));
    try std.testing.expect(!isLastError(long_x[0 .. limits.outbox_error_bytes_max + 1]));
    try std.testing.expect(isLastError(long_x[0..limits.outbox_error_bytes_max]));
}

test "a subject is one line and a body holds only line breaks, each in its bound" {
    try std.testing.expect(isSubject("You're on the list"));
    try std.testing.expect(!isSubject("Hi\r\nBcc: x@example.com"));
    try std.testing.expect(!isSubject(""));
    try std.testing.expect(!isSubject(long_x[0 .. limits.email_subject_bytes_max + 1]));
    try std.testing.expect(isSubject(long_x[0..limits.email_subject_bytes_max]));
    try std.testing.expect(isBody("Line one.\nLine two, café.", 64));
    try std.testing.expect(!isBody("tab\there", 64));
    try std.testing.expect(!isBody("\xff", 64));
    try std.testing.expect(!isBody("abc", 2));
    try std.testing.expect(isProviderId("4ef9a417-02e9-4d39-ad75-9611e0fcc33c"));
    try std.testing.expect(isProviderId(""));
    try std.testing.expect(!isProviderId("a b"));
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
    const behind_capped = testBatch(&code, &test_confirmations);
    try expectSend(limits.outbox_batch_max + 1, next(behind_capped, capped, test_options));
    // A full batch of login codes out of attempts, which the loader should have left out,
    // and a due confirmation.
    for (&test_codes, 0..) |*row, index| {
        row.* = testRow(@intCast(index + 1), .login_code, limits.outbox_attempts_max);
    }
    const confirmation = [_]Row{testRow(limits.outbox_batch_max + 1, .claim_confirmation, 0)};
    const behind_stuck = testBatch(&test_codes, &confirmation);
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
    // The oldest login code's address belongs to no guest now: it is set aside.
    fuzzNextInput(.{ .login_codes = &.{ .{ .held = false }, .{} } }),
    // A refused row is set aside before the due login code is sent.
    fuzzNextInput(.{ .login_codes = &.{.{}}, .refused_count = 1 }),
};

/// A row of a hand-written input for `checkNext`, one id after the row before it.
const FuzzRow = struct {
    kind: state.EmailKind = .login_code,
    attempts: u32 = 0,
    /// How long before `test_now` it was created.
    age_us: i64 = std.time.us_per_min,
    held: bool = true,
};

/// Smith input that makes `checkNext` read these batches, refused rows, a cap of 100 and these
/// counts. Login codes have ids from 1 and confirmations from 1001.
fn fuzzNextInput(comptime input: struct {
    login_codes: []const FuzzRow = &.{},
    confirmations: []const FuzzRow = &.{},
    refused_count: u8 = 0,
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
                .{ .int = @intFromBool(row.held) },
                .{ .int = 0 },
            };
            // `fuzzRows` swaps the first row with the one this picks: itself.
            if (rows.len > 1) choices = choices ++ &[_]state.FuzzChoice{.{ .int = 0 }};
        }
        return state.fuzzInput(choices ++ &[_]state.FuzzChoice{
            .{ .int = input.refused_count },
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
            .address_held = smith.value(bool),
            .set_aside = smith.value(bool),
        };
    }
    if (count > 1) std.mem.swap(Row, &rows[0], &rows[smith.index(count)]);
    return rows[0..count];
}

fn checkNext(_: void, smith: *std.testing.Smith) !void {
    var codes_buffer: [limits.outbox_batch_max]Row = undefined;
    var confirmations_buffer: [limits.outbox_batch_max]Row = undefined;
    const login_codes = fuzzRows(smith, &codes_buffer, 0);
    const confirmations = fuzzRows(smith, &confirmations_buffer, 1000);
    const refused_rows = [_]Refused{
        .{ .id = @fromBackingInt(5000), .column = "attempts" },
        .{ .id = @fromBackingInt(5001), .column = "created_at" },
    };
    const refused_count = smith.valueRangeAtMost(u8, 0, refused_rows.len);
    const batch: Batch = .{
        .login_codes = login_codes,
        .confirmations = confirmations,
        .refused = refused_rows[0..refused_count],
    };
    const cap = smith.valueRangeAtMost(u32, 0, 120);
    const all = smith.valueRangeAtMost(u32, 0, 130);
    const sent: SentToday = .{ .all = all, .confirmations = smith.valueRangeAtMost(u32, 0, all) };
    const choice = next(batch, sent, .{ .daily_cap = cap, .now = test_now });
    // What may be done, worked out from the rules: a row is live when it is unsent, not set
    // aside, has attempts left, and, for a login code, was created less than 10 minutes ago.
    // The oldest live row of a kind is sent when a guest has its address, else set aside.
    const lifetime_start = test_now.plus(-10 * std.time.us_per_min);
    const oldest_code = fuzzOldest(batch.login_codes, .login_code, lifetime_start);
    const oldest_confirmation = fuzzOldest(
        batch.confirmations,
        .claim_confirmation,
        lifetime_start,
    );
    // Confirmations stop 20 sends short of the cap.
    const confirmations_allowed = sent.confirmations + 20 < cap;
    var expected: ?Row = null;
    if (sent.all < cap) expected = oldest_code;
    if (expected == null and sent.all < cap and confirmations_allowed) {
        expected = oldest_confirmation;
    }
    switch (choice) {
        .wait => {
            try std.testing.expectEqual(0, refused_count);
            try std.testing.expectEqual(null, expected);
        },
        .set_aside => |aside| if (refused_count > 0) {
            try std.testing.expectEqual(refused_rows[0].id, aside.id);
        } else {
            try std.testing.expect(!expected.?.address_held);
            try std.testing.expectEqual(expected.?.id, aside.id);
        },
        .send => |row| {
            try std.testing.expectEqual(0, refused_count);
            try std.testing.expect(expected.?.address_held);
            try std.testing.expectEqual(expected.?.id, row.id);
        },
    }
    try expectStatuses(batch, lifetime_start);
}

/// `wedding outbox` calls a row of its own kind waiting or failing exactly when it is due.
fn expectStatuses(batch: Batch, lifetime_start: Timestamp) !void {
    for ([_][]const Row{ batch.login_codes, batch.confirmations }) |rows| for (rows) |row| {
        if (row.sent) continue;
        const shown = status(row, test_now);
        const due = row.attempts < 5 and !row.set_aside and row.address_held and
            (row.kind == .claim_confirmation or lifetime_start.before(row.created_at));
        try std.testing.expectEqual(due, shown == .waiting or shown == .failing);
        if (due) try std.testing.expectEqual(row.attempts == 0, shown == .waiting);
        if (row.set_aside) try std.testing.expectEqual(.set_aside, shown);
    };
}

/// The live row of `kind` with the smallest id in `rows`, by the rule stated in `checkNext`.
fn fuzzOldest(rows: []const Row, kind: state.EmailKind, lifetime_start: Timestamp) ?Row {
    var found: ?Row = null;
    for (rows) |row| {
        if (row.kind != kind or row.sent or row.set_aside or row.attempts >= 5) continue;
        if (kind == .login_code and !lifetime_start.before(row.created_at)) continue;
        if (found == null or @backingInt(row.id) < @backingInt(found.?.id)) found = row;
    }
    return found;
}
