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
//! A failure that is the provider's and not the row's uses up no attempt, by the owner's
//! decision of 2027-01-01: `record` gives back the one the claim counted, and the row is sent
//! once the provider answers again. `providerFailure` says which failures those are. While
//! the provider fails, the worker waits longer between ticks, as `Pace.waitMs` says, and the
//! rows the provider failed go after the other due rows of their kind and take turns, so rows
//! that fail for their own reasons cannot hold the rest: see `Pace`. A row a day old counts
//! every try: see `ownFailure`. A row that fails for its own reasons uses its attempts, and
//! after that it stays unsent until an operator queues it again with `wedding retry-email`,
//! whose rule is `decideRetry`.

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
    /// What failed the last send when it was the provider's, as `record` writes it.
    provider_failure: ?ProviderFailure = null,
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
    /// Rows a provider failure came from, as `Pace.listed` gives them: they go after every
    /// other due row, and take turns in this order.
    listed: []const state.OutboxId = &.{},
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
    /// It did not, and the failure is the row's though the provider gave no answer with a
    /// status: what an operator reads in `last_error`. Never the address, the body or a key.
    /// The Resend client gives one when its call is canceled, and the worker one for a sender
    /// that breaks its contract.
    failed: []const u8,
    /// No HTTP answer with a status came: a timeout, a refused or lost connection, a TLS
    /// handshake or a DNS lookup that failed, an answer that is not HTTP, or a failure on this
    /// machine, such as no memory. As for `failed`, such as `resend: timeout`, at most
    /// `provider_failure_text_bytes_max`. A send timeout or a lost connection may follow a
    /// request the provider took.
    unanswered: []const u8,
    /// The provider answered, and not with a 2xx. `record` decides from `status` and `name` whether
    /// the refusal is the row's or the provider's.
    rejected: Rejected,
};

pub const Rejected = struct {
    /// The HTTP status, 100 to 599 and not 2xx.
    status: u16,
    /// As for `failed`, such as `resend 422 validation_error`, at most
    /// `provider_failure_text_bytes_max`, so a provider failure's prefix still fits.
    text: []const u8,
    /// Resend's error name, such as `validation_error`, or empty when the answer named none.
    name: []const u8 = "",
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

/// A refused row first, to set aside, since that sends nothing. Then a login code, or else a
/// confirmation, within the day's caps: sent when a guest has its address, and otherwise set
/// aside. Of a kind, the oldest live row not in `options.listed` goes first, and when only
/// listed rows of the kind are due, the first of them in `options.listed`, so listed rows take
/// turns.
pub fn next(batch: Batch, sent: SentToday, options: Options) Choice {
    assert(batch.login_codes.len <= limits.outbox_batch_max);
    assert(batch.confirmations.len <= limits.outbox_batch_max);
    assert(batch.refused.len <= 2 * limits.outbox_batch_max);
    assert(sent.confirmations <= sent.all);
    assert(options.listed.len <= limits.outbox_pace_rows_max);
    if (batch.refused.len > 0) {
        const refused = batch.refused[0];
        const reason: Reason = .{ .stored_value = refused.column };
        return .{ .set_aside = .{ .id = refused.id, .reason = reason } };
    }
    if (sent.all >= options.daily_cap) return .wait;
    const confirmations_open = sent.confirmations < confirmationsCap(options.daily_cap);
    const now = options.now;
    const listed = options.listed;
    if (ofKind(batch.login_codes, .login_code, now, listed)) |row| return chosen(row, now);
    if (!confirmations_open) return .wait;
    const confirmation = ofKind(batch.confirmations, .claim_confirmation, now, listed);
    return if (confirmation) |row| chosen(row, now) else .wait;
}

/// The row of `kind` to send next: the oldest live one not in `listed`, or else the first live
/// one in `listed`, whose last provider failure is oldest.
fn ofKind(
    rows: []const Row,
    kind: state.EmailKind,
    now: Timestamp,
    listed: []const state.OutboxId,
) ?Row {
    if (oldest(rows, kind, now, listed)) |row| return row;
    // Each pass looks for one listed row, in the list's order.
    for (listed) |id| if (live(rows, kind, now, id)) |row| return row;
    return null;
}

/// The live row of `kind` with the smallest id in `rows` and not in `listed`.
fn oldest(
    rows: []const Row,
    kind: state.EmailKind,
    now: Timestamp,
    listed: []const state.OutboxId,
) ?Row {
    var found: ?Row = null;
    for (rows) |row| {
        if (row.kind != kind or !isLive(row, now)) continue;
        if (std.mem.findScalar(state.OutboxId, listed, row.id) != null) continue;
        if (found == null or @backingInt(row.id) < @backingInt(found.?.id)) found = row;
    }
    return found;
}

/// The live row of `kind` in `rows` with `id`, if there is one.
fn live(rows: []const Row, kind: state.EmailKind, now: Timestamp, id: state.OutboxId) ?Row {
    for (rows) |row| {
        if (row.id == id and row.kind == kind and isLive(row, now)) return row;
    }
    return null;
}

/// `row`, live, sent when a guest has its address, and otherwise set aside.
fn chosen(row: Row, now: Timestamp) Choice {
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
/// claim left with `attempts`. A failure that `providerFailure` calls the provider's gives back
/// the attempt the claim counted, while the row's `attempts` is still `attempts`, unless
/// `own`, as `ownFailure` says: then it is the row's own and keeps it, as every other failure
/// does. A worker killed between the claim and the record gives nothing back, so a
/// send that may have reached the provider always counts.
pub fn record(
    id: state.OutboxId,
    attempts: u32,
    result: Result,
    now: Timestamp,
    own: bool,
) Action {
    assert(attempts >= 1 and attempts <= limits.outbox_attempts_max);
    const text = switch (result) {
        .accepted => |provider_id| {
            assert(isProviderId(provider_id));
            return .{ .mark_email_sent = .{ .email = id, .provider_id = provider_id, .at = now } };
        },
        .failed => |text| {
            assert(text.len > 0 and isRecordedText(text, limits.outbox_error_bytes_max));
            return .{ .record_email_failure = .{ .email = id, .last_error = text } };
        },
        .unanswered => |text| text,
        .rejected => |rejected| text: {
            assert(rejected.status >= 100 and rejected.status <= 599);
            assert(rejected.status < 200 or rejected.status >= 300);
            break :text rejected.text;
        },
    };
    assert(text.len > 0 and isRecordedText(text, provider_failure_text_bytes_max));
    const failure = providerFailure(result) orelse
        return .{ .record_email_failure = .{ .email = id, .last_error = text } };
    if (own) return .{ .record_email_failure = .{ .email = id, .last_error = text } };
    return .{ .record_provider_failure = .{
        .email = id,
        .attempts = attempts,
        .failure = failure,
        .text = text,
    } };
}

/// A failure that is the provider's and not the row's, so that every row would fail the same
/// way. Nothing the row holds caused it, so `record` gives back the attempt the claim counted.
pub const ProviderFailure = enum {
    /// 401, a key missing, wrong or revoked; 403, a key not active or suspended, a `from`
    /// domain not verified, or a sender in Resend's testing mode writing to anyone but the
    /// account's own address; 429, Resend's rate limit or its daily or monthly quota. The owner
    /// may have to fix the account.
    account_refused,
    /// A 5xx, a 408, a 409 for a request with the same key still in progress, or no HTTP answer
    /// with a status at all: a timeout, a refused or lost connection, a TLS handshake or a DNS
    /// lookup that failed, an answer that is not HTTP, or a failure on this machine before an
    /// answer. Nothing to fix here; the provider answers again in time.
    provider_unavailable,
};

/// Which provider failure `result` is, or null when it is a send or the row's own failure. A
/// 400 may be a malformed key too, but Resend names it as it names a bad field, so it stays the
/// row's, as do 422, a 409 that names the key reused with another body, every other 4xx and 3xx,
/// and a `failed` answer.
pub fn providerFailure(result: Result) ?ProviderFailure {
    return switch (result) {
        .accepted, .failed => null,
        .unanswered => .provider_unavailable,
        .rejected => |rejected| switch (rejected.status) {
            401, 403, 429 => .account_refused,
            408, 500...599 => .provider_unavailable,
            // Resend still holds a request with this key, as after a timeout: the next try gets
            // its answer.
            409 => if (std.mem.eql(u8, rejected.name, concurrent_request_name))
                .provider_unavailable
            else
                null,
            else => null,
        },
    };
}

/// Resend's error name for a 409 to a request whose `Idempotency-Key` another request still holds.
pub const concurrent_request_name = "concurrent_idempotent_requests";

/// What `last_error` of a row whose last send a provider failure ended starts with.
pub fn providerFailurePrefix(failure: ProviderFailure) []const u8 {
    return switch (failure) {
        .account_refused => "account refused: ",
        .provider_unavailable => "provider unavailable: ",
    };
}

/// Bytes of a provider failure's text, so the longest prefix and it fit `last_error`.
pub const provider_failure_text_bytes_max = limits.outbox_error_bytes_max -
    "provider unavailable: ".len;

/// The `last_error` of a row whose send `failure` ended with `text`.
pub fn writeProviderFailure(
    w: *std.Io.Writer,
    failure: ProviderFailure,
    text: []const u8,
) std.Io.Writer.Error!void {
    assert(text.len <= provider_failure_text_bytes_max);
    try w.print("{s}{s}", .{ providerFailurePrefix(failure), text });
}

/// Which provider failure `last_error` says ended the row's last send, if any.
pub fn providerFailureIn(last_error: []const u8) ?ProviderFailure {
    inline for (comptime std.enums.values(ProviderFailure)) |failure| {
        if (std.mem.startsWith(u8, last_error, providerFailurePrefix(failure))) return failure;
    }
    return null;
}

/// Text a send's result may hold: at most `bytes_max`, as `last_error` holds it, and never
/// read back as a set-aside reason or a provider failure.
pub fn isRecordedText(text: []const u8, bytes_max: usize) bool {
    return text.len <= bytes_max and isLastError(text) and !isSetAside(text) and
        providerFailureIn(text) == null;
}

/// What the worker remembers between ticks about the provider's failures, in memory only: a
/// restart starts again from `.{}`, at the idle interval, with no row listed, and costs each
/// row the provider is failing one more send whose attempt is given back. Core decides from
/// it; the worker only carries it.
///
/// It gives one guarantee: no row can hold another of its kind, because of a kind a row that
/// has not failed goes before every row that has, and rows that have failed take turns. Each
/// row a provider failure came from goes to the end of `failed`, and leaves it when the
/// provider takes it. Of each kind, `next` sends the due rows not on it first, and when only
/// listed rows of the kind are due, the one whose last failure is oldest. Login codes still go
/// before every confirmation, since a guest waits for one: a code that always fails holds the
/// confirmations until it expires, 10 minutes, and an address gets at most 10 codes a day.
/// The worker loads the rows not listed first, then the listed ones in the list's order, so a
/// batch full of listed rows still holds every row not listed, up to its size. A row
/// leaves the outbox by being sent, by an answer with a status that is its own, by expiring if
/// it is a login code, or by turning a day old and using its 5 attempts (`ownFailure`).
pub const Pace = struct {
    /// Provider failures in a row, since the provider last accepted a send or answered for a row.
    failures: u32 = 0,
    /// The rows provider failures came from that the provider has not taken since, the one whose
    /// last failure is oldest first. Only `failed[0..failed_len]` counts; the rest stays zero, so
    /// paces compare by value. A full list drops its oldest: that row is then not listed, and
    /// goes before the listed rows again.
    failed: [limits.outbox_pace_rows_max]state.OutboxId = @splat(@fromBackingInt(0)),
    failed_len: u32 = 0,

    /// The listed rows, the one whose last provider failure is oldest first, for `next` and the
    /// loader.
    pub fn listed(pace: *const Pace) []const state.OutboxId {
        return pace.failed[0..pace.failed_len];
    }

    /// The pace after sending the row with `id` came to `result`.
    pub fn after(pace: Pace, id: state.OutboxId, result: Result) Pace {
        var next_pace: Pace = pace;
        if (providerFailure(result) != null) {
            next_pace.failures = pace.failures +| 1;
            next_pace.moveToEnd(id);
            return next_pace;
        }
        // The provider answered: it is up.
        next_pace.failures = 0;
        switch (result) {
            .accepted => next_pace.remove(id),
            // The row's own failure: a listed row took its turn.
            .failed, .unanswered, .rejected => if (pace.has(id)) next_pace.moveToEnd(id),
        }
        return next_pace;
    }

    /// Milliseconds to wait before the next tick after one that ended on a provider failure:
    /// `idle_ms` doubled for each failure in a row, at most `limits.outbox_provider_wait_ms_max`.
    pub fn waitMs(pace: Pace, idle_ms: u32) u32 {
        assert(idle_ms > 0 and idle_ms <= limits.outbox_provider_wait_ms_max);
        const doublings: u6 = @intCast(@min(pace.failures, 32));
        const wait = @as(u64, idle_ms) << doublings;
        return @intCast(@min(wait, limits.outbox_provider_wait_ms_max));
    }

    fn has(pace: *const Pace, id: state.OutboxId) bool {
        return std.mem.findScalar(state.OutboxId, pace.listed(), id) != null;
    }

    /// Lists `id` last, moving it there when it is listed already, and dropping the oldest when
    /// the list is full.
    fn moveToEnd(pace: *Pace, id: state.OutboxId) void {
        pace.remove(id);
        if (pace.failed_len == pace.failed.len) pace.drop(0);
        pace.failed[pace.failed_len] = id;
        pace.failed_len += 1;
    }

    fn remove(pace: *Pace, id: state.OutboxId) void {
        const at = std.mem.findScalar(state.OutboxId, pace.listed(), id) orelse return;
        pace.drop(at);
    }

    fn drop(pace: *Pace, at: usize) void {
        assert(at < pace.failed_len);
        const len = pace.failed_len;
        const rest = pace.failed[at + 1 .. len];
        std.mem.copyForwards(state.OutboxId, pace.failed[at .. len - 1], rest);
        pace.failed[len - 1] = @fromBackingInt(0);
        pace.failed_len -= 1;
    }
};

/// Whether a provider failure of `row` at `now` is the row's own, so `record` keeps the
/// attempt: the row was made at least `limits.outbox_give_back_hours_max` hours before. So a
/// row the provider fails every time, which no answer tells from an outage, or an outage that
/// long, ends in `failed` after 5 tries, where `wedding retry-email` queues it again once the
/// owner has looked, and is not tried for ever.
pub fn ownFailure(row: Row, now: Timestamp) bool {
    return !giveBackSince(now).before(row.created_at);
}

/// The instant after which a row must have been made for a provider failure at `now` to give
/// its attempt back.
pub fn giveBackSince(now: Timestamp) Timestamp {
    return now.plus(-limits.outbox_give_back_hours_max * std.time.us_per_hour);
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
    /// is sent once the account is fixed, as `ProviderFailure.account_refused` says.
    account_refused,
    /// Due, and its last send failed on the provider's side, which no attempt was spent on: it
    /// is sent once the provider answers again, as `ProviderFailure.provider_unavailable` says.
    provider_unavailable,
    /// Out of attempts: the worker never tries it again.
    failed,
    /// A login code past its lifetime, which the worker never sends.
    expired,
    /// Set aside, or about to be: no guest has its address, or a stored value is refused.
    set_aside,
};

/// The status of `row`, which is unsent, at `now`. The worker sends a row exactly when it is
/// `waiting`, `failing`, `account_refused` or `provider_unavailable` and the day's caps allow.
pub fn status(row: Row, now: Timestamp) Status {
    assert(!row.sent);
    if (row.set_aside) return .set_aside;
    if (row.attempts >= limits.outbox_attempts_max) return .failed;
    if (!isLive(row, now)) return .expired;
    if (!row.address_held) return .set_aside;
    if (row.provider_failure) |failure| return switch (failure) {
        .account_refused => .account_refused,
        .provider_unavailable => .provider_unavailable,
    };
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
    /// The worker has attempts left for it: it is waiting, failing, or waiting on the provider.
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
    const sent = record(row.id, 3, .{ .accepted = uuid }, test_now, false);
    try std.testing.expectEqual(test_now, sent.mark_email_sent.at);
    const failed = record(row.id, 3, .{ .failed = "resend: HttpHeadersInvalid" }, test_now, false);
    try std.testing.expectEqualStrings(
        "resend: HttpHeadersInvalid",
        failed.record_email_failure.last_error,
    );
}

test "a provider's failure gives back the claimed attempt; the row's own keeps it" {
    const Case = struct { Result, ?ProviderFailure };
    const cases = [_]Case{
        .{ .{ .rejected = .{ .status = 401, .text = "resend 401 x" } }, .account_refused },
        .{ .{ .rejected = .{ .status = 403, .text = "resend 403 x" } }, .account_refused },
        .{ .{ .rejected = .{ .status = 429, .text = "resend 429 x" } }, .account_refused },
        .{ .{ .rejected = .{ .status = 500, .text = "resend 500 x" } }, .provider_unavailable },
        .{ .{ .rejected = .{ .status = 503, .text = "resend 503" } }, .provider_unavailable },
        .{ .{ .rejected = .{ .status = 599, .text = "resend 599" } }, .provider_unavailable },
        .{ .{ .unanswered = "resend: timeout" }, .provider_unavailable },
        .{ .{ .unanswered = "resend: connection refused" }, .provider_unavailable },
        .{ .{ .rejected = .{ .status = 400, .text = "resend 400 x" } }, null },
        .{ .{ .rejected = .{ .status = 404, .text = "resend 404" } }, null },
        .{ .{ .rejected = .{ .status = 408, .text = "resend 408" } }, .provider_unavailable },
        .{ .{ .rejected = .{
            .status = 409,
            .text = "resend 409 concurrent_idempotent_requests",
            .name = concurrent_request_name,
        } }, .provider_unavailable },
        // The key reused with another body is the row's, as is a 409 that names nothing.
        .{ .{ .rejected = .{
            .status = 409,
            .text = "resend 409 invalid_idempotent_request",
            .name = "invalid_idempotent_request",
        } }, null },
        .{ .{ .rejected = .{ .status = 409, .text = "resend 409 x" } }, null },
        .{ .{ .rejected = .{ .status = 422, .text = "resend 422 x" } }, null },
        .{ .{ .rejected = .{ .status = 499, .text = "resend 499" } }, null },
        .{ .{ .rejected = .{ .status = 302, .text = "resend 302" } }, null },
        .{ .{ .failed = "resend: HttpHeadersInvalid" }, null },
    };
    for (cases) |case| {
        try std.testing.expectEqual(case[1], providerFailure(case[0]));
        const action = record(@fromBackingInt(7), 3, case[0], test_now, false);
        if (case[1]) |failure| {
            try std.testing.expectEqual(3, action.record_provider_failure.attempts);
            try std.testing.expectEqual(failure, action.record_provider_failure.failure);
        } else try std.testing.expect(action.record_email_failure.last_error.len > 0);
        // A row a day old: the failure is its own.
        const own = record(@fromBackingInt(7), 3, case[0], test_now, true);
        try std.testing.expect(own.record_email_failure.last_error.len > 0);
    }
    var buffer: [limits.outbox_error_bytes_max]u8 = undefined;
    for (std.enums.values(ProviderFailure)) |failure| {
        var w: std.Io.Writer = .fixed(&buffer);
        try writeProviderFailure(&w, failure, long_x[0..provider_failure_text_bytes_max]);
        try std.testing.expect(isLastError(w.buffered()));
        try std.testing.expectEqual(failure, providerFailureIn(w.buffered()));
        try std.testing.expect(!isSetAside(w.buffered()));
        try std.testing.expect(!isRecordedText(w.buffered(), limits.outbox_error_bytes_max));
    }
    try std.testing.expectEqual(null, providerFailureIn("resend 401 validation_error"));
    var row = testRow(8, .claim_confirmation, 0);
    row.provider_failure = .provider_unavailable;
    try std.testing.expectEqual(.provider_unavailable, status(row, test_now));
    row.provider_failure = .account_refused;
    try std.testing.expectEqual(.account_refused, status(row, test_now));
}

test "the wait doubles from the idle interval to its cap, and a send brings it back" {
    const idle = limits.outbox_idle_ms;
    var pace: Pace = .{};
    try std.testing.expectEqual(idle, pace.waitMs(idle));
    const down: Result = .{ .rejected = .{ .status = 503, .text = "resend 503" } };
    const expected = [_]u32{ 6_000, 12_000, 24_000, 48_000, 60_000, 60_000 };
    for (expected) |wait| {
        pace = pace.after(@fromBackingInt(1), down);
        try std.testing.expectEqual(wait, pace.waitMs(idle));
    }
    for (0..100) |_| pace = pace.after(@fromBackingInt(1), down);
    try std.testing.expectEqual(limits.outbox_provider_wait_ms_max, pace.waitMs(idle));
    pace = pace.after(@fromBackingInt(1), .{ .accepted = "" });
    try std.testing.expectEqual(idle, pace.waitMs(idle));
    try std.testing.expectEqual(Pace{}, pace);
    // An answer that is the row's own also shows the provider is up.
    pace = pace.after(@fromBackingInt(1), down).after(@fromBackingInt(2), .{ .rejected = .{
        .status = 422,
        .text = "resend 422",
    } });
    try std.testing.expectEqual(idle, pace.waitMs(idle));
}

test "codes go first; of a kind, rows not listed go first, and listed rows take turns" {
    const codes = [_]Row{ testRow(3, .login_code, 0), testRow(4, .login_code, 0) };
    const confirmations = [_]Row{
        testRow(1, .claim_confirmation, 0),
        testRow(2, .claim_confirmation, 0),
    };
    const both = testBatch(&codes, &confirmations);
    var options = test_options;
    options.listed = &.{@fromBackingInt(3)};
    try expectSend(4, next(both, nothing_sent, options));
    // Both codes listed: the one listed first goes, before the confirmation not listed.
    options.listed = &.{ @fromBackingInt(3), @fromBackingInt(4), @fromBackingInt(1) };
    try expectSend(3, next(both, nothing_sent, options));
    try expectSend(2, next(testBatch(&.{}, &confirmations), nothing_sent, options));
    // With every row listed, the first code in the list goes, then the first confirmation.
    const all = [_]state.OutboxId{
        @fromBackingInt(2), @fromBackingInt(4), @fromBackingInt(1), @fromBackingInt(3),
    };
    options.listed = &all;
    try expectSend(4, next(both, nothing_sent, options));
    try expectSend(2, next(testBatch(&.{}, &confirmations), nothing_sent, options));
    // A code not listed still goes before a listed one, and a listed code before a confirmation
    // not listed.
    options.listed = all[1..2];
    try expectSend(3, next(both, nothing_sent, options));
    try expectSend(4, next(testBatch(codes[1..], &confirmations), nothing_sent, options));
    options.listed = &all;
    // The caps still hold listed confirmations back.
    const capped: SentToday = .{ .all = 80, .confirmations = 80 };
    try expectSend(4, next(both, capped, options));
    try std.testing.expectEqual(.wait, next(testBatch(&.{}, &confirmations), capped, options));
    // A provider failure lists its row last, moving it there if listed; an acceptance removes
    // it; the row's own failure moves a listed row last and lists no other.
    const timeout: Result = .{ .unanswered = "resend: timeout" };
    const own: Result = .{ .rejected = .{ .status = 422, .text = "resend 422" } };
    var pace: Pace = .{};
    pace = pace.after(@fromBackingInt(3), timeout).after(@fromBackingInt(1), timeout);
    try expectIds(&.{ 3, 1 }, pace.listed());
    pace = pace.after(@fromBackingInt(3), timeout);
    try expectIds(&.{ 1, 3 }, pace.listed());
    pace = pace.after(@fromBackingInt(4), .{ .accepted = "" });
    try expectIds(&.{ 1, 3 }, pace.listed());
    pace = pace.after(@fromBackingInt(1), own).after(@fromBackingInt(5), own);
    try expectIds(&.{ 3, 1 }, pace.listed());
    pace = pace.after(@fromBackingInt(3), .{ .accepted = "" });
    pace = pace.after(@fromBackingInt(1), .{ .accepted = "" });
    try std.testing.expectEqual(Pace{}, pace);
    // A full list drops its oldest row.
    for (0..limits.outbox_pace_rows_max + 1) |number| {
        pace = pace.after(@fromBackingInt(@intCast(number + 10)), timeout);
    }
    try std.testing.expectEqual(limits.outbox_pace_rows_max, pace.listed().len);
    try std.testing.expectEqual(@as(state.OutboxId, @fromBackingInt(11)), pace.listed()[0]);
}

fn expectIds(expected: []const i64, ids: []const state.OutboxId) !void {
    try std.testing.expectEqual(expected.len, ids.len);
    for (expected, ids) |want, id| try std.testing.expectEqual(want, @backingInt(id));
}

test "a provider failure is the row's own only once the row is a day old" {
    var row = testRow(3, .claim_confirmation, 0);
    try std.testing.expect(!ownFailure(row, test_now));
    row.created_at = test_now.plus(-limits.outbox_give_back_hours_max * std.time.us_per_hour + 1);
    try std.testing.expect(!ownFailure(row, test_now));
    row.created_at = giveBackSince(test_now);
    try std.testing.expect(ownFailure(row, test_now));
}

/// The worker's rules over `rows`, in memory, with time: each tick loads the batches as the
/// loader does, picks with `next`, claims, asks the provider, records and updates the pace.
/// A send takes a second, and a tick that ends on a failure waits as the worker does.
const Sim = struct {
    rows: []Row,
    pace: Pace = .{},
    now: Timestamp = test_now,
    /// The provider fails every send before this.
    down_until: Timestamp = test_now,
    /// Rows the provider answers 500 to every time.
    poison: []const i64 = &.{},
    /// Of every `period` sends, the first `failing` get a 503.
    period: u32 = 0,
    failing: u32 = 0,
    requests: u32 = 0,

    /// Runs until nothing is due, `until` passes, or `ticks` ticks.
    fn run(sim: *Sim, until: Timestamp, ticks: usize) void {
        for (0..ticks) |_| {
            if (!sim.now.before(until)) return;
            var codes: [limits.outbox_batch_max]Row = undefined;
            var confirmations: [limits.outbox_batch_max]Row = undefined;
            const batch = testBatch(
                sim.loaded(.login_code, &codes),
                sim.loaded(.claim_confirmation, &confirmations),
            );
            var options = test_options;
            options.now = sim.now;
            options.listed = sim.pace.listed();
            const row = switch (next(batch, nothing_sent, options)) {
                .send => |row| row,
                .wait, .set_aside => return,
            };
            const found = &sim.rows[@intCast(@backingInt(row.id) - 1)];
            found.attempts = claim(row, sim.now).claim_email.attempts + 1;
            const result = sim.answer(row);
            sim.now = sim.now.plus(std.time.us_per_s);
            switch (record(row.id, found.attempts, result, sim.now, ownFailure(row, sim.now))) {
                .mark_email_sent => found.sent = true,
                .record_email_failure => {},
                .record_provider_failure => found.attempts -= 1,
                else => unreachable,
            }
            sim.pace = sim.pace.after(row.id, result);
            if (result == .accepted) continue;
            const wait: i64 = sim.pace.waitMs(limits.outbox_idle_ms);
            sim.now = sim.now.plus(wait * std.time.us_per_ms);
        }
    }

    /// The live rows of `kind` as the loader takes them: those not listed by id, then the
    /// listed ones in the list's order, at most a batch.
    fn loaded(sim: *const Sim, kind: state.EmailKind, into: []Row) []Row {
        var count: usize = 0;
        const listed = sim.pace.listed();
        for (sim.rows) |row| {
            if (count == into.len) break;
            if (row.kind != kind or !isLive(row, sim.now) or isListed(listed, row.id)) continue;
            into[count] = row;
            count += 1;
        }
        for (listed) |id| {
            if (count == into.len) break;
            const row = sim.rows[@intCast(@backingInt(id) - 1)];
            if (row.kind != kind or !isLive(row, sim.now)) continue;
            into[count] = row;
            count += 1;
        }
        return into[0..count];
    }

    fn answer(sim: *Sim, row: Row) Result {
        sim.requests += 1;
        const unavailable: Result = .{ .rejected = .{ .status = 503, .text = "resend 503" } };
        if (sim.now.before(sim.down_until)) return unavailable;
        if (sim.period > 0 and (sim.requests - 1) % sim.period < sim.failing) return unavailable;
        if (std.mem.findScalar(i64, sim.poison, @backingInt(row.id)) != null) {
            return .{ .rejected = .{ .status = 500, .text = "resend 500" } };
        }
        return .{ .accepted = "" };
    }
};

fn simRows(rows: []Row, kind: state.EmailKind) void {
    for (rows, 1..) |*row, id| {
        row.* = testRow(@intCast(id), kind, 0);
        row.created_at = test_now;
    }
}

test "after an outage, rows that always fail hold none of the rest, and fail after a day" {
    const hour = std.time.us_per_hour;
    for ([_]usize{ 1, 2, 5 }) |count| {
        var rows: [40]Row = undefined;
        simRows(&rows, .claim_confirmation);
        const poison = [_]i64{ 1, 2, 3, 4, 5 };
        var sim: Sim = .{
            .rows = &rows,
            .down_until = test_now.plus(10 * std.time.us_per_min),
            .poison = poison[0..count],
        };
        sim.run(test_now.plus(23 * hour), 100_000);
        for (rows[count..]) |row| try std.testing.expect(row.sent);
        for (rows[0..count]) |row| try std.testing.expectEqual(0, row.attempts);
        sim.run(test_now.plus(48 * hour), 100_000);
        for (rows[0..count]) |row| {
            try std.testing.expect(!row.sent);
            try std.testing.expectEqual(limits.outbox_attempts_max, row.attempts);
        }
    }
}

test "a provider that fails every other send, or two in three, fails no row within a day" {
    for ([_][2]u32{ .{ 2, 1 }, .{ 3, 2 } }) |flap| {
        var rows: [240]Row = undefined;
        simRows(&rows, .claim_confirmation);
        var sim: Sim = .{ .rows = &rows, .period = flap[0], .failing = flap[1] };
        sim.run(test_now.plus(std.time.us_per_day), 1_000_000);
        for (rows) |row| try std.testing.expect(row.sent);
    }
}

test "a code that always fails holds none of the codes behind it, after 3 minutes of outage" {
    var rows: [4]Row = undefined;
    simRows(&rows, .login_code);
    var sim: Sim = .{
        .rows = &rows,
        .down_until = test_now.plus(3 * std.time.us_per_min),
        .poison = &.{1},
    };
    sim.run(test_now.plus(std.time.us_per_hour), 10_000);
    for (rows[1..]) |row| try std.testing.expect(row.sent);
    try std.testing.expectEqual(0, rows[0].attempts);
}

test "an outage uses no attempt" {
    var rows: [40]Row = undefined;
    simRows(&rows, .claim_confirmation);
    var sim: Sim = .{ .rows = &rows, .down_until = test_now.plus(std.time.us_per_day) };
    sim.run(test_now.plus(20 * std.time.us_per_hour), 100_000);
    for (rows) |row| {
        try std.testing.expect(!row.sent);
        try std.testing.expectEqual(0, row.attempts);
    }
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
    refused.provider_failure = .account_refused;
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
    // Now and then rows the provider failed, in an order of their own, which go after the rest.
    var listed_buffer: [limits.outbox_pace_rows_max]state.OutboxId = undefined;
    var listed_len: usize = 0;
    if (smith.value(bool)) for ([_][]const Row{ login_codes, confirmations }) |rows| {
        for (rows) |row| if (smith.value(bool)) {
            listed_buffer[listed_len] = row.id;
            listed_len += 1;
        };
    };
    const listed = listed_buffer[0..listed_len];
    // Each pass swaps one place with a later one.
    for (0..listed.len) |at| {
        std.mem.swap(state.OutboxId, &listed[at], &listed[at + smith.index(listed.len - at)]);
    }
    const choice = next(batch, sent, .{ .daily_cap = cap, .now = test_now, .listed = listed });
    // What may be done, worked out from the rules: a row is live when it is unsent, not set
    // aside, has attempts left, and, for a login code, was created less than 10 minutes ago.
    // The oldest live row of a kind is sent when a guest has its address, else set aside.
    // A listed row is picked only when no row not listed would be, the first in the list's
    // order that the caps allow.
    const lifetime_start = test_now.plus(-10 * std.time.us_per_min);
    const expected = fuzzExpected(batch, sent, cap, lifetime_start, listed);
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

/// The row `checkNext` expects: of codes, then of confirmations, the oldest live row not in
/// `listed`, or else the first live one in `listed`, within the caps.
fn fuzzExpected(
    batch: Batch,
    sent: SentToday,
    cap: u32,
    lifetime_start: Timestamp,
    listed: []const state.OutboxId,
) ?Row {
    if (sent.all >= cap) return null;
    if (fuzzOldest(batch.login_codes, .login_code, lifetime_start, listed)) |row| return row;
    if (fuzzFirstListed(batch.login_codes, .login_code, lifetime_start, listed)) |row| return row;
    // Confirmations stop 20 sends short of the cap.
    if (sent.confirmations + 20 >= cap) return null;
    const kind = .claim_confirmation;
    if (fuzzOldest(batch.confirmations, kind, lifetime_start, listed)) |row| return row;
    return fuzzFirstListed(batch.confirmations, kind, lifetime_start, listed);
}

/// The live row of `kind` in `rows` that comes first in `listed`.
fn fuzzFirstListed(
    rows: []const Row,
    kind: state.EmailKind,
    lifetime_start: Timestamp,
    listed: []const state.OutboxId,
) ?Row {
    for (listed) |id| for (rows) |row| {
        if (row.id != id) continue;
        if (fuzzOldest(&.{row}, kind, lifetime_start, &.{})) |found| return found;
    };
    return null;
}

/// The live row of `kind` with the smallest id in `rows` and not in `listed`, by the rule stated in
/// `checkNext`.
fn fuzzOldest(
    rows: []const Row,
    kind: state.EmailKind,
    lifetime_start: Timestamp,
    listed: []const state.OutboxId,
) ?Row {
    var found: ?Row = null;
    for (rows) |row| {
        if (isListed(listed, row.id)) continue;
        if (row.kind != kind or row.sent or row.set_aside or row.attempts >= 5) continue;
        if (kind == .login_code and !lifetime_start.before(row.created_at)) continue;
        if (found == null or @backingInt(row.id) < @backingInt(found.?.id)) found = row;
    }
    return found;
}

fn isListed(ids: []const state.OutboxId, id: state.OutboxId) bool {
    for (ids) |each| if (each == id) return true;
    return false;
}
