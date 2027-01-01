//! Performs core's actions against Postgres, the first of their two interpreters; `model.zig`
//! is the second, and the agreement test runs both on the same actions. The caller holds the
//! transaction the decision's state was loaded in, and commits it.
//!
//! Each statement changes what its action says and nothing else. A statement that should change
//! exactly one row, where the decision's loader locked that row or nothing in the code can
//! remove it, checks that it did: no row changed is `error.StoredRowInvalid` naming the action
//! and the row, since only something outside the code, such as a hand edit, can cause it.
//! `one`'s doc comment lists, for each such action, the lock that keeps its row. Where two
//! requests may race on a row no loader locks, such as two logouts of one session, the
//! statement is written so the second changes nothing, and no count is checked.
//! Every value is asserted before it is written, as `load.zig` asserts it after reading it.

const std = @import("std");
const assert = std.debug.assert;
const pg = @import("pg");
const core = @import("core");
const check = @import("check.zig");

const Action = core.actions.Action;
const limits = core.limits;
const outbox = core.outbox;
const state = core.state;
const Timestamp = core.time.Timestamp;

/// One queued email's subject and bodies, which the shell renders from the action's kind and,
/// for a login code, its code.
pub const EmailText = struct {
    subject: []const u8,
    text: []const u8,
    html: []const u8,
};

/// Performs `taken` in order. `emails` holds the rendered text of each `queue_email` among
/// them, in the same order.
pub fn applyAll(conn: *pg.Conn, taken: []const Action, emails: []const EmailText) !void {
    var queue: EmailQueue = .{ .texts = emails };
    for (taken) |*action| _ = try apply(conn, action, &queue);
    assert(queue.used == emails.len);
}

/// `applyAll`, and the rows each action changed in `changed`, as an operator command prints
/// them. `changed` has a count for each action.
pub fn applyCounting(
    conn: *pg.Conn,
    taken: []const Action,
    emails: []const EmailText,
    changed: []u32,
) !void {
    assert(changed.len >= taken.len);
    var queue: EmailQueue = .{ .texts = emails };
    for (taken, changed[0..taken.len]) |*action, *rows| rows.* = try apply(conn, action, &queue);
    assert(queue.used == emails.len);
}

const EmailQueue = struct {
    texts: []const EmailText,
    used: usize = 0,

    fn take(queue: *EmailQueue) *const EmailText {
        assert(queue.used < queue.texts.len);
        defer queue.used += 1;
        return &queue.texts[queue.used];
    }
};

fn apply(conn: *pg.Conn, action: *const Action, queue: *EmailQueue) !u32 {
    return applyStatement(conn, action, queue) catch |err| {
        if (err != error.NoRowChanged) return err;
        // An action that names no row inserts from `values`, which writes one row or fails,
        // unless something outside the code, such as a `before insert` trigger that returns
        // null, drops the row. Then there is no row to name, and the error alone rolls it back.
        const at = rowOf(action) orelse return err;
        return check.invalid(.{
            .table = at.table,
            .id = at.id,
            .column = @tagName(action.*),
            .kind = .missing,
        });
    };
}

/// The table and id of the row an action changes, or null for an action that inserts a row
/// it names by no id.
fn rowOf(action: *const Action) ?struct { table: []const u8, id: i64 } {
    return switch (action.*) {
        inline .set_email,
        .clear_email,
        .verify_email,
        .create_session,
        .revoke_unverified_sessions,
        .revoke_sessions,
        .create_login_code,
        .end_login_codes,
        .set_answer,
        .update_plus_one,
        .remove_plus_one,
        .set_guest_name,
        .set_guest_phone,
        .set_guest_inviter,
        .set_invite_token,
        .mark_invite_sent,
        .clear_invite_sent,
        => |payload| .{ .table = "guests", .id = key(payload.guest) },
        inline .revoke_session,
        .mark_session_seen,
        => |payload| .{ .table = "sessions", .id = key(payload.session) },
        inline .record_code_attempt,
        .consume_login_code,
        => |payload| .{ .table = "login_codes", .id = key(payload.code) },
        inline .set_party_message,
        .mark_party_answered,
        .add_plus_one,
        .set_party_round,
        .set_party_max_plus_ones,
        => |payload| .{ .table = "parties", .id = key(payload.party) },
        .set_round_dates => |payload| .{ .table = "invite_rounds", .id = key(payload.round) },
        inline .claim_email,
        .mark_email_sent,
        .record_email_failure,
        .set_aside_email,
        .record_provider_failure,
        .retry_email,
        => |payload| .{ .table = "email_outbox", .id = key(payload.email) },
        .queue_email, .create_round, .create_party, .create_guest => null,
    };
}

fn applyStatement(conn: *pg.Conn, action: *const Action, queue: *EmailQueue) !u32 {
    return switch (action.*) {
        .set_email => |payload| try setEmail(conn, payload),
        .clear_email => |payload| try one(conn, clear_email_sql, .{key(payload.guest)}),
        .verify_email => |payload| try one(conn, verify_email_sql, idAt(payload.guest, payload.at)),
        .create_session => |payload| try createSession(conn, payload),
        .revoke_unverified_sessions => |payload| try any(
            conn,
            revoke_unverified_sql,
            idAt(payload.guest, payload.at),
        ),
        .revoke_sessions => |payload| try any(conn, revoke_sql, idAt(payload.guest, payload.at)),
        .revoke_session => |payload| try any(conn, logout_sql, idAt(payload.session, payload.at)),
        .mark_session_seen => |payload| try any(conn, seen_sql, idAt(payload.session, payload.at)),
        .create_login_code => |payload| try createLoginCode(conn, payload),
        .record_code_attempt => |payload| try one(conn, attempt_sql, .{key(payload.code)}),
        .consume_login_code => |payload| try one(conn, consume_sql, idAt(payload.code, payload.at)),
        .end_login_codes => |payload| try any(conn, end_codes_sql, idAt(payload.guest, payload.at)),
        .queue_email => |payload| try queueEmail(conn, payload, queue.take()),
        .claim_email => |payload| try claimEmail(conn, payload),
        .mark_email_sent => |payload| try markEmailSent(conn, payload),
        .record_email_failure => |payload| try recordEmailFailure(conn, payload),
        .set_aside_email => |payload| try setAsideEmail(conn, payload),
        .record_provider_failure => |payload| try recordProviderFailure(conn, payload),
        .retry_email => |payload| try retryEmail(conn, payload),
        .set_answer => |payload| try one(conn, set_answer_sql, .{
            key(payload.guest),
            payload.rsvp,
            payload.dietary,
        }),
        .set_party_message => |payload| try setPartyMessage(conn, payload),
        .mark_party_answered => |payload| try one(
            conn,
            answered_sql,
            idAt(payload.party, payload.at),
        ),
        .add_plus_one => |payload| try addPlusOne(conn, payload),
        .update_plus_one => |payload| try updatePlusOne(conn, payload),
        .remove_plus_one => |payload| try one(conn, remove_plus_one_sql, .{key(payload.guest)}),
        .create_round => |payload| try createRound(conn, payload.name),
        .set_round_dates => |payload| try setRoundDates(conn, payload),
        .create_party => |payload| try createParty(conn, payload),
        .set_party_round => |payload| try setPartyRound(conn, payload),
        .set_party_max_plus_ones => |payload| try setPartyMaxPlusOnes(conn, payload),
        .create_guest => |payload| try createGuest(conn, payload),
        .set_guest_name => |payload| try setGuestName(conn, payload),
        .set_guest_phone => |payload| try setGuestPhone(conn, payload),
        .set_guest_inviter => |payload| try one(conn, set_inviter_sql, .{
            key(payload.guest),
            payload.invited_by,
        }),
        .set_invite_token => |payload| try setInviteToken(conn, payload),
        .mark_invite_sent => |payload| try one(conn, sent_sql, idAt(payload.guest, payload.at)),
        .clear_invite_sent => |payload| try one(conn, clear_sent_sql, .{key(payload.guest)}),
    };
}

// Signing in.

const set_email_sql =
    \\update guests set email = $2
    \\where id = $1 and not is_plus_one and email_verified_at is null
;
const clear_email_sql =
    \\update guests set email = null, email_verified_at = null
    \\where id = $1 and not is_plus_one
;
const verify_email_sql =
    \\update guests set email_verified_at = $2
    \\where id = $1 and not is_plus_one and email is not null and email_verified_at is null
;
const create_session_sql =
    \\insert into sessions (guest_id, token_hash, verified, created_at, last_seen_at, expires_at)
    \\select id, $2::bytea, $3::boolean, $4::timestamp, $4::timestamp, $5::timestamp
    \\from guests where id = $1 and email is not null
;
const revoke_unverified_sql =
    \\update sessions set revoked_at = $2
    \\where guest_id = $1 and revoked_at is null and not verified
;
const revoke_sql =
    \\update sessions set revoked_at = $2 where guest_id = $1 and revoked_at is null
;
// A second logout of the same session changes nothing.
const logout_sql =
    \\update sessions set revoked_at = $2 where id = $1 and revoked_at is null
;
// `last_seen_at` only moves forward, so a slower request seen at an earlier instant does nothing.
const seen_sql =
    \\update sessions set last_seen_at = $2 where id = $1 and last_seen_at < $2
;
const create_login_code_sql =
    \\insert into login_codes (guest_id, code_hash, created_at, expires_at)
    \\select id, $2::bytea, $3::timestamp, $4::timestamp
    \\from guests where id = $1 and email is not null
;
// Guesses that arrive together may each count, so this may pass the maximum.
const attempt_sql =
    \\update login_codes set attempts = attempts + 1 where id = $1
;
const consume_sql =
    \\update login_codes set consumed_at = $2 where id = $1 and consumed_at is null
;
const end_codes_sql =
    \\update login_codes set expires_at = $2
    \\where guest_id = $1 and consumed_at is null and expires_at > $2
;
const queue_email_sql =
    \\insert into email_outbox
    \\  (kind, to_email, subject, body_text, body_html, requested_ip, created_at)
    \\values ($1, $2, $3, $4, $5, $6, $7)
;

/// Whether the statement that just failed on `conn` with `error.PG` was a `set_email` whose
/// address another guest took first. A claim checks that nobody has the address, but locks only
/// its own guest, so two guests claiming one address at once both pass the check; the second
/// `set_email` then waits for the first to commit and fails on `guests_email_key`. The caller
/// answers it as core's `email_taken`. pg.zig keeps `conn.err` through the rollback.
pub fn emailTaken(conn: *const pg.Conn) bool {
    const found = conn.err orelse return false;
    const constraint = found.constraint orelse return false;
    const unique_violation = std.mem.eql(u8, found.code, "23505");
    return unique_violation and std.mem.eql(u8, constraint, "guests_email_key");
}

fn setEmail(conn: *pg.Conn, payload: @FieldType(Action, "set_email")) !u32 {
    check.assertEmail(payload.email.slice());
    return one(conn, set_email_sql, .{ key(payload.guest), payload.email.slice() });
}

fn createSession(conn: *pg.Conn, payload: @FieldType(Action, "create_session")) !u32 {
    assert(payload.created_at.before(payload.expires_at));
    return one(conn, create_session_sql, .{
        key(payload.guest),
        &payload.token_hash.bytes,
        payload.verified,
        us(payload.created_at),
        us(payload.expires_at),
    });
}

fn createLoginCode(conn: *pg.Conn, payload: @FieldType(Action, "create_login_code")) !u32 {
    assert(payload.created_at.before(payload.expires_at));
    return one(conn, create_login_code_sql, .{
        key(payload.guest),
        &payload.code_hash.bytes,
        us(payload.created_at),
        us(payload.expires_at),
    });
}

fn queueEmail(
    conn: *pg.Conn,
    payload: @FieldType(Action, "queue_email"),
    text: *const EmailText,
) !u32 {
    assert((payload.kind == .login_code) == (payload.code != null));
    check.assertEmail(payload.to.slice());
    check.assertIp(payload.requested_ip);
    // The worker's loader checks the same of each row it sends.
    assert(outbox.isSubject(text.subject));
    assert(outbox.isBody(text.text, limits.email_text_bytes_max));
    assert(outbox.isBody(text.html, limits.email_html_bytes_max));
    return one(conn, queue_email_sql, .{
        payload.kind,
        payload.to.slice(),
        text.subject,
        text.text,
        text.html,
        payload.requested_ip,
        us(payload.at),
    });
}

// The outbox worker. The worker holds no lock on the row: it holds the outbox's advisory lock
// (`load.tryOutboxLock`), so no other worker changes it, and no request changes a queued row.
// Only a hand edit or a delete leaves one of these with no row to change, which `one` makes an
// error. Each changes only an unsent row.

const claim_email_sql =
    \\update email_outbox set attempts = attempts + 1
    \\where id = $1 and attempts = $2 and sent_at is null
;
const mark_email_sent_sql =
    \\update email_outbox set sent_at = $2, provider_id = $3, last_error = ''
    \\where id = $1 and sent_at is null
;
const record_email_failure_sql =
    \\update email_outbox set last_error = $2 where id = $1 and sent_at is null
;
const set_aside_email_sql =
    \\update email_outbox set attempts = $2, last_error = $3 where id = $1 and sent_at is null
;
const record_provider_failure_sql =
    \\update email_outbox set attempts = attempts - 1, last_error = $3
    \\where id = $1 and attempts = $2 and sent_at is null
;
const retry_email_sql =
    \\update email_outbox set attempts = 0, last_error = ''
    \\where id = $1 and attempts = $2 and sent_at is null
;

fn claimEmail(conn: *pg.Conn, payload: @FieldType(Action, "claim_email")) !u32 {
    assert(payload.attempts < limits.outbox_attempts_max);
    const attempts: i32 = @intCast(payload.attempts);
    return one(conn, claim_email_sql, .{ key(payload.email), attempts });
}

fn markEmailSent(conn: *pg.Conn, payload: @FieldType(Action, "mark_email_sent")) !u32 {
    assert(outbox.isProviderId(payload.provider_id));
    return one(conn, mark_email_sent_sql, .{
        key(payload.email),
        us(payload.at),
        payload.provider_id,
    });
}

fn recordEmailFailure(conn: *pg.Conn, payload: @FieldType(Action, "record_email_failure")) !u32 {
    assert(payload.last_error.len > 0);
    assert(outbox.isLastError(payload.last_error));
    return one(conn, record_email_failure_sql, .{ key(payload.email), payload.last_error });
}

fn setAsideEmail(conn: *pg.Conn, payload: @FieldType(Action, "set_aside_email")) !u32 {
    var buffer: [limits.outbox_error_bytes_max]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buffer);
    // `outbox.writeSetAside`'s longest text fits, as a comptime block there checks.
    outbox.writeSetAside(&w, payload.reason) catch unreachable;
    assert(outbox.isLastError(w.buffered()));
    const attempts: i32 = limits.outbox_attempts_max;
    return one(conn, set_aside_email_sql, .{ key(payload.email), attempts, w.buffered() });
}

fn recordProviderFailure(
    conn: *pg.Conn,
    payload: @FieldType(Action, "record_provider_failure"),
) !u32 {
    assert(payload.attempts >= 1 and payload.attempts <= limits.outbox_attempts_max);
    var buffer: [limits.outbox_error_bytes_max]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buffer);
    // `provider_failure_text_bytes_max` leaves room for the prefix.
    outbox.writeProviderFailure(&w, payload.failure, payload.text) catch unreachable;
    assert(outbox.isLastError(w.buffered()));
    const attempts: i32 = @intCast(payload.attempts);
    return one(conn, record_provider_failure_sql, .{ key(payload.email), attempts, w.buffered() });
}

fn retryEmail(conn: *pg.Conn, payload: @FieldType(Action, "retry_email")) !u32 {
    assert(payload.attempts <= limits.outbox_attempts_max);
    const attempts: i32 = @intCast(payload.attempts);
    return one(conn, retry_email_sql, .{ key(payload.email), attempts });
}

// RSVPs.

const set_answer_sql =
    \\update guests set rsvp = $2, dietary = $3 where id = $1 and not is_plus_one
;
const set_message_sql =
    \\update parties set message = $2 where id = $1
;
const answered_sql =
    \\update parties set rsvp_updated_at = $2 where id = $1
;
const add_plus_one_sql =
    \\insert into guests (party_id, name, is_plus_one, rsvp, dietary, created_at)
    \\values ($1, $2, true, 'yes', $3, $4)
;
const update_plus_one_sql =
    \\update guests set name = $2, dietary = $3 where id = $1 and is_plus_one
;
const remove_plus_one_sql =
    \\delete from guests where id = $1 and is_plus_one
;

fn setPartyMessage(conn: *pg.Conn, payload: @FieldType(Action, "set_party_message")) !u32 {
    check.assertMessage(payload.message);
    return one(conn, set_message_sql, .{ key(payload.party), payload.message });
}

fn addPlusOne(conn: *pg.Conn, payload: @FieldType(Action, "add_plus_one")) !u32 {
    check.assertName(payload.name);
    return one(conn, add_plus_one_sql, .{
        key(payload.party),
        payload.name,
        payload.dietary,
        us(payload.at),
    });
}

fn updatePlusOne(conn: *pg.Conn, payload: @FieldType(Action, "update_plus_one")) !u32 {
    check.assertName(payload.name);
    return one(conn, update_plus_one_sql, .{ key(payload.guest), payload.name, payload.dietary });
}

// The guest list and rounds.

const create_round_sql =
    \\insert into invite_rounds (name) values ($1)
;
const set_round_dates_sql =
    \\update invite_rounds set opens_at = $2, rsvp_closes_at = $3 where id = $1
;
// A round the plan names but nobody created leaves `round_id` null, which the table refuses.
const create_party_sql =
    \\insert into parties (label, round_id, max_plus_ones)
    \\values ($1, (select id from invite_rounds where name = $2), $3)
;
const set_party_round_sql =
    \\update parties set round_id = (select id from invite_rounds where name = $2)
    \\where id = $1
;
const set_max_plus_ones_sql =
    \\update parties set max_plus_ones = $2 where id = $1
;
const create_guest_sql =
    \\insert into guests (party_id, name, invited_by, phone, invite_token)
    \\values ((select id from parties where label = $1), $2, $3, $4, $5)
;
const set_name_sql =
    \\update guests set name = $2 where id = $1 and not is_plus_one
;
const set_phone_sql =
    \\update guests set phone = $2 where id = $1 and not is_plus_one
;
const set_inviter_sql =
    \\update guests set invited_by = $2 where id = $1 and not is_plus_one
;
// A token, once set, never changes.
const set_token_sql =
    \\update guests set invite_token = $2
    \\where id = $1 and not is_plus_one and invite_token is null
;

fn createRound(conn: *pg.Conn, name: []const u8) !u32 {
    check.assertLabel(name);
    return one(conn, create_round_sql, .{name});
}

fn setRoundDates(conn: *pg.Conn, payload: @FieldType(Action, "set_round_dates")) !u32 {
    if (payload.opens_at) |opens_at| if (payload.rsvp_closes_at) |closes_at| {
        assert(!closes_at.before(opens_at));
    };
    return one(conn, set_round_dates_sql, .{
        key(payload.round),
        optionalUs(payload.opens_at),
        optionalUs(payload.rsvp_closes_at),
    });
}

fn createParty(conn: *pg.Conn, payload: @FieldType(Action, "create_party")) !u32 {
    check.assertLabel(payload.label);
    check.assertLabel(payload.round_name);
    check.assertMaxPlusOnes(payload.max_plus_ones);
    return one(conn, create_party_sql, .{
        payload.label,
        payload.round_name,
        payload.max_plus_ones,
    });
}

fn setPartyRound(conn: *pg.Conn, payload: @FieldType(Action, "set_party_round")) !u32 {
    check.assertLabel(payload.round_name);
    return one(conn, set_party_round_sql, .{ key(payload.party), payload.round_name });
}

fn setPartyMaxPlusOnes(
    conn: *pg.Conn,
    payload: @FieldType(Action, "set_party_max_plus_ones"),
) !u32 {
    check.assertMaxPlusOnes(payload.max_plus_ones);
    return one(conn, set_max_plus_ones_sql, .{ key(payload.party), payload.max_plus_ones });
}

fn createGuest(conn: *pg.Conn, payload: @FieldType(Action, "create_guest")) !u32 {
    check.assertLabel(payload.party_label);
    check.assertName(payload.name);
    const phone: ?[]const u8 = if (payload.phone) |*found| found.slice() else null;
    if (phone) |text| check.assertPhone(text);
    const invite_token: ?[]const u8 = if (payload.invite_token) |*found| found.slice() else null;
    if (invite_token) |text| check.assertInviteToken(text);
    return one(conn, create_guest_sql, .{
        payload.party_label,
        payload.name,
        payload.invited_by,
        phone,
        invite_token,
    });
}

fn setGuestName(conn: *pg.Conn, payload: @FieldType(Action, "set_guest_name")) !u32 {
    check.assertName(payload.name);
    return one(conn, set_name_sql, .{ key(payload.guest), payload.name });
}

fn setGuestPhone(conn: *pg.Conn, payload: @FieldType(Action, "set_guest_phone")) !u32 {
    const phone: ?[]const u8 = if (payload.phone) |*found| found.slice() else null;
    if (phone) |text| check.assertPhone(text);
    return one(conn, set_phone_sql, .{ key(payload.guest), phone });
}

fn setInviteToken(conn: *pg.Conn, payload: @FieldType(Action, "set_invite_token")) !u32 {
    check.assertInviteToken(payload.invite_token.slice());
    return one(conn, set_token_sql, .{ key(payload.guest), payload.invite_token.slice() });
}

// Invitations.

const sent_sql =
    \\update guests set invite_sent_at = $2 where id = $1 and not is_plus_one
;
const clear_sent_sql =
    \\update guests set invite_sent_at = null where id = $1 and not is_plus_one
;

// Statements and the values they bind.

/// Runs a statement that should change exactly one row: the loader of every decision that
/// emits its action locked that row, or the statement inserts one. The code alone never
/// leaves it with no row to change. Listed guests, parties, rounds and codes are never
/// deleted, `is_plus_one` never changes, and inserts write one row. Something outside the
/// code can, though: a hand edit of a row no lock holds, such as a guest the import read
/// without locking and a client deleted before the import applied. So a statement that
/// changes no row returns `error.NoRowChanged`, which `apply` turns into
/// `error.StoredRowInvalid` naming the action and its row, and the transaction rolls back.
/// For each action applied here, its decisions and the lock their loader holds:
///
/// - `set_email`: claim (`claimGuest`, the guest); member email (`party`, the party and its
///   guests). Only `verify_email` sets `email_verified_at`, and only `clear_email` clears
///   it, each under the guest's lock.
/// - `clear_email`: unlink-email (`operatorGuest`, the guest).
/// - `verify_email`, `record_code_attempt`, `consume_login_code`: code verify (`codeState`,
///   the guest and its newest code).
/// - `create_session`: claim, after its `set_email` in the same transaction; code verify.
///   Both hold the guest, and the email is cleared only under that lock.
/// - `create_login_code`: code request (`requestState`, the guest).
/// - `queue_email`, `add_plus_one`, `create_round`, `create_party`, `create_guest`: inserts.
///   A round or party named and not created fails a NOT NULL constraint with an error.
/// - `set_answer`, `set_party_message`, `mark_party_answered`: rsvp (`party`).
/// - `update_plus_one`, `remove_plus_one`: plus-ones (`party`, every guest row too), and only
///   `remove_plus_one` deletes a plus-one.
/// - `set_round_dates`: the round command (`roundState`, the round).
/// - `set_party_round`: move-party (`movingParty`, the party); the import.
/// - `set_party_max_plus_ones`, `set_guest_name`, `set_guest_phone`, `set_guest_inviter`,
///   `set_invite_token`: the import only (`importCurrent`, its advisory lock and every party),
///   for listed guests it loaded; nothing else sets a token.
/// - `mark_invite_sent`, `clear_invite_sent`: send-invites and reset-invite (`inviteGuest` or
///   `operatorGuest`, the guest).
/// - `claim_email`, `mark_email_sent`, `record_email_failure`, `set_aside_email`: the outbox
///   worker (`load.tryOutboxLock`, held across its whole tick, so no other worker changes the
///   row). No request changes a queued row, and only these four set `sent_at` or `attempts`.
///   `claim_email` finds no row also when its attempts are no longer those it loaded.
///   `record_provider_failure` the same, the worker too.
/// - `retry_email`: `wedding retry-email` (`load.lockOutbox`, the outbox's lock as a
///   transaction lock, so no worker ticks meanwhile, and the row `for update`). It changes
///   only a row whose attempts are still those loaded.
fn one(conn: *pg.Conn, sql: []const u8, args: anytype) !u32 {
    // Postgres sends a row count with every insert, update and delete it completes.
    const changed = (try conn.exec(sql, args)).?;
    // An insert from `values` writes one row; every other statement here names its row by
    // primary key, so it changes one row or none.
    assert(changed <= 1);
    if (changed == 0) return error.NoRowChanged;
    return 1;
}

/// Runs a statement that may change any number of rows, none included.
fn any(conn: *pg.Conn, sql: []const u8, args: anytype) !u32 {
    // Postgres sends a row count with every update it completes, never below zero.
    const changed = (try conn.exec(sql, args)).?;
    assert(changed >= 0);
    return @intCast(changed);
}

/// An id as its `bigint` column binds it.
fn key(id: anytype) i64 {
    return @backingInt(id);
}

/// A timestamp as its `timestamp` column binds it: microseconds since the epoch.
fn us(timestamp: Timestamp) i64 {
    return timestamp.microseconds();
}

/// The id and the instant most actions bind, in that order.
fn idAt(id: anytype, at: Timestamp) struct { i64, i64 } {
    return .{ key(id), us(at) };
}

fn optionalUs(timestamp: ?Timestamp) ?i64 {
    return if (timestamp) |found| found.microseconds() else null;
}
