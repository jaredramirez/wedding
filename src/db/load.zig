//! Reads the state each decision takes into core's structs. Each loader answers as the loader
//! of the same name in `model.zig` answers, which the agreement test checks.
//!
//! A loader runs in the transaction its decision's actions are applied in. Each loader whose
//! decision depends on state that decision changes takes an `Intent`, named at the call site.
//! With `.change` it locks the rows that hold that state until the transaction ends:
//!
//! - a party's row, for every decision about the party, so two members adding a plus-one at
//!   once cannot pass the limit: the second waits, and its next query sees the first's row;
//! - the party's guests' rows, since a claim, a code and `wedding unlink-email` change a
//!   member's email under a guest's row lock and not the party's;
//! - the guest's row, for a claim, a code request and a code, found by token or email;
//! - the guest's newest code, for a code, which is used once;
//! - the round's, party's or guest's row for the operator commands that change it;
//! - for the import, a transaction-level advisory lock, so two imports run one after the other,
//!   and then every party's row, so the import and a party decision cannot deadlock;
//! - for `wedding send-invites`, `trySendLock`, a transaction-level advisory lock per guest held
//!   while Messages takes the text, so two runs text a guest once, and the guest's row only
//!   to record it, so the guest's own requests never wait for Messages.
//!
//! With `.read` it takes no lock, so a page load, a report or a read-only transaction can call
//! it. Then nothing the caller applies may depend on what it read.
//!
//! Text is copied into the caller's `scratch`, so it outlives the query. A query that returns
//! a set of rows carries a limit one above the most it may hold, and more rows than that are
//! `error.TooManyRows`, never a shorter list. Every value is checked by the rule `apply.zig`
//! asserted before writing it, and one that breaks it, such as a name a database client set
//! with a leading space, is `error.StoredRowInvalid` with its row recorded by `check.invalid`.
//! Only a rule a constraint holds is asserted.

const std = @import("std");
const assert = std.debug.assert;
const pg = @import("pg");
const core = @import("core");
const check = @import("check.zig");
const finish = @import("connect.zig").finish;

const limits = core.limits;
const state = core.state;
const claim = core.claim;
const login = core.login;
const operator = core.operator;
const outbox = core.outbox;
const import_plan = core.import_plan;
const rate_limit = core.rate_limit;
const token = core.token;
const Timestamp = core.time.Timestamp;
const EmailAddress = core.email_address.EmailAddress;

/// An email request: the address, the client's IP and the instant, as the rate limits count it.
pub const Request = core.model.Model.Request;

/// Whether the caller will apply actions that depend on what it loads. No default: the call
/// site says which. With `.change`, the loader locks rows until the transaction ends, so it
/// asserts the connection is in one: outside one, each lock would end with its statement.
/// With `.read`, it locks nothing, and the caller begins its transaction read only, with
/// `set transaction read only`, so an apply on it fails the first time the route runs.
pub const Intent = enum { read, change };

/// Whether a lock taken on `conn` now lasts until a commit or rollback: it is inside a
/// transaction that has not failed.
pub fn holdsLocks(conn: *const pg.Conn) bool {
    return conn._state == .transaction;
}

/// A query of one table, and the same query locking the rows the decision depends on. When a
/// row it waited for changed, Postgres checks the row's new version against the `where`, so
/// what it returns is what the other transaction committed.
const Lockable = struct {
    read: []const u8,
    change: []const u8,

    fn init(comptime read: []const u8, comptime lock: []const u8) Lockable {
        return .{ .read = read, .change = read ++ "\n" ++ lock };
    }

    fn sql(lockable: Lockable, conn: *const pg.Conn, intent: Intent) []const u8 {
        return switch (intent) {
            .read => lockable.read,
            .change => {
                assert(holdsLocks(conn));
                return lockable.change;
            },
        };
    }
};

/// A query that joins the row a decision depends on to the rows it points at, such as a guest
/// to its party and round. Locked in the same statement, a row that changed while the
/// statement waited for it is checked anew, but the rows joined to it are the ones the
/// statement read before it waited: a party moved to another round, or a guest to another
/// party, matches nothing, and the loader finds no row. So `.change` locks the row in a
/// statement of its own, `lock`, and then runs `read`, which takes a new snapshot and sees what
/// the transaction it waited for committed. Both take the same arguments.
const LockedJoin = struct {
    lock: []const u8,
    read: []const u8,

    /// For `.change`, locks the row and returns whether one matched. When none did, the caller
    /// reads nothing: a row `read` found then would not be locked. For `.read`, locks nothing.
    fn lockRow(locked: LockedJoin, conn: *pg.Conn, intent: Intent, args: anytype) !bool {
        switch (intent) {
            .read => return true,
            .change => {
                assert(holdsLocks(conn));
                var found = (try conn.row(locked.lock, args)) orelse return false;
                try found.deinit();
                return true;
            },
        }
    }
};

// Signing in.

const claim_guest_sql: LockedJoin = .{
    .lock = "select 1 from guests where invite_token = $1 for no key update",
    .read =
    \\select g.id, g.name, g.email is not null, r.opens_at, r.rsvp_closes_at, r.id,
    \\  g.email_verified_at is not null
    \\from guests g
    \\join parties p on p.id = g.party_id
    \\join invite_rounds r on r.id = p.round_id
    \\where g.invite_token = $1
    ,
};

/// The guest an invite link names, their row locked for `.change`. Their name is copied into
/// `scratch`.
pub fn claimGuest(
    conn: *pg.Conn,
    scratch: std.mem.Allocator,
    invite_token: token.InviteToken,
    intent: Intent,
) !?claim.Guest {
    const args = .{invite_token.slice()};
    if (!try claim_guest_sql.lockRow(conn, intent, args)) return null;
    var found = (try conn.row(claim_guest_sql.read, args)) orelse return null;
    errdefer finish(found.result);
    const guest_id = try id(state.GuestId, found.row, 0, "guests");
    const at: At = .{ .table = "guests", .id = key(guest_id) };
    const guest: claim.Guest = .{
        .id = guest_id,
        .name = try name(scratch, found.row, 1, at),
        .has_email = try found.get(bool, 2),
        .round = try round(found.row, 3, 5),
    };
    // A claim sets the email only where none is confirmed, so this state, which only a hand
    // edit makes, would leave its `set_email` with no row to change.
    if (!guest.has_email and try found.get(bool, 6)) return brokenRule(at, verified_without_email);
    try found.deinit();
    return guest;
}

/// `POST /i/:token`.
pub fn claimState(
    conn: *pg.Conn,
    scratch: std.mem.Allocator,
    invite_token: token.InviteToken,
    request: Request,
    intent: Intent,
) !claim.State {
    return .{
        .guest = try claimGuest(conn, scratch, invite_token, intent),
        .email_owner = try emailOwner(conn, request.email),
        .counts = try counts(conn, request),
    };
}

const email_owner_sql = "select id from guests where email = $1";

/// The guest who has `email`, if anyone does.
pub fn emailOwner(conn: *pg.Conn, email: EmailAddress) !?state.GuestId {
    var found = (try conn.row(email_owner_sql, .{email.slice()})) orelse return null;
    errdefer finish(found.result);
    const guest = try id(state.GuestId, found.row, 0, "guests");
    try found.deinit();
    return guest;
}

// A row counts toward a window when it was created after the window's start, even after the
// request's `now`: a request that waited for the guest's row lock must count the row the request
// before it committed, which may carry a later clock reading. See `core/rate_limit.zig`.
const counts_sql =
    \\select
    \\  count(*) filter (where requested_ip = $1 and created_at > $3),
    \\  count(*) filter (where kind = 'login_code' and to_email = $2 and created_at > $4),
    \\  count(*) filter (where kind = 'login_code' and to_email = $2 and created_at > $5)
    \\from email_outbox
    \\where requested_ip = $1 or to_email = $2
;

/// Outbox rows in each rate limit's window.
pub fn counts(conn: *pg.Conn, request: Request) !rate_limit.Counts {
    check.assertIp(request.ip);
    var found = (try conn.row(counts_sql, .{
        request.ip,
        request.email.slice(),
        us(rate_limit.ip_emails.since(request.now)),
        us(rate_limit.login_codes_short.since(request.now)),
        us(rate_limit.login_codes_daily.since(request.now)),
    })).?;
    errdefer finish(found.result);
    const result: rate_limit.Counts = .{
        .ip_emails = try count(found.row, 0),
        .email_codes_short = try count(found.row, 1),
        .email_codes_daily = try count(found.row, 2),
    };
    try found.deinit();
    assert(result.email_codes_short <= result.email_codes_daily);
    return result;
}

const guest_by_email_lock_sql = "select 1 from guests where email = $1 for no key update";
const request_guest_sql: LockedJoin = .{
    .lock = guest_by_email_lock_sql,
    .read =
    \\select g.id, r.opens_at, r.rsvp_closes_at, r.id
    \\from guests g
    \\join parties p on p.id = g.party_id
    \\join invite_rounds r on r.id = p.round_id
    \\where g.email = $1
    ,
};

/// `POST /login`. With `.change`, the guest's row is locked, so `wedding unlink-email` cannot
/// remove the email between this load and the code it creates.
pub fn requestState(conn: *pg.Conn, request: Request, intent: Intent) !login.RequestState {
    const guest: ?login.Guest = guest: {
        const args = .{request.email.slice()};
        if (!try request_guest_sql.lockRow(conn, intent, args)) break :guest null;
        var found = (try conn.row(request_guest_sql.read, args)) orelse break :guest null;
        errdefer finish(found.result);
        const guest: login.Guest = .{
            .id = try id(state.GuestId, found.row, 0, "guests"),
            .round = try round(found.row, 1, 3),
        };
        try found.deinit();
        break :guest guest;
    };
    return .{ .guest = guest, .counts = try counts(conn, request) };
}

const code_guest_sql: LockedJoin = .{
    .lock = guest_by_email_lock_sql,
    .read =
    \\select g.id, g.email_verified_at is not null, r.opens_at, r.rsvp_closes_at, r.id
    \\from guests g
    \\join parties p on p.id = g.party_id
    \\join invite_rounds r on r.id = p.round_id
    \\where g.email = $1
    ,
};
// The newest code is the only one that counts, so one row is all this asks for. It is the
// last created, by id, as the model takes it; a clock that steps back cannot reorder them.
// `login_codes_guest_id_idx` finds the guest's codes and sorts the few it finds.
const newest_code_sql: Lockable = .init(
    \\select id, code_hash, attempts, expires_at, consumed_at is not null
    \\from login_codes
    \\where guest_id = $1
    \\order by id desc
    \\limit 1
, "for no key update");

/// `POST /login/code`: the guest with `email` and their newest code, both rows locked for
/// `.change`.
pub fn codeState(conn: *pg.Conn, email: EmailAddress, intent: Intent) !login.CodeState {
    const guest: login.CodeGuest = guest: {
        const args = .{email.slice()};
        const none: login.CodeState = .{ .guest = null, .newest_code = null };
        if (!try code_guest_sql.lockRow(conn, intent, args)) return none;
        var found = (try conn.row(code_guest_sql.read, args)) orelse return none;
        errdefer finish(found.result);
        const guest: login.CodeGuest = .{
            .id = try id(state.GuestId, found.row, 0, "guests"),
            .email_verified = try found.get(bool, 1),
            .round = try round(found.row, 2, 4),
        };
        try found.deinit();
        break :guest guest;
    };
    const sql = newest_code_sql.sql(conn, intent);
    var found = (try conn.row(sql, .{key(guest.id)})) orelse
        return .{ .guest = guest, .newest_code = null };
    errdefer finish(found.result);
    const code_id = try id(state.LoginCodeId, found.row, 0, "login_codes");
    const at: At = .{ .table = "login_codes", .id = key(code_id) };
    const code: login.Code = .{
        .id = code_id,
        .hash = try hash(found.row, 1, at),
        .attempts = try attempts(found.row, 2, at),
        .expires_at = try timestamp(found.row, 3, at, "expires_at"),
        .consumed = try found.get(bool, 4),
    };
    try found.deinit();
    return .{ .guest = guest, .newest_code = code };
}

const session_sql =
    \\select s.id, s.guest_id, s.verified, s.expires_at, s.revoked_at is not null,
    \\  s.last_seen_at, g.party_id, r.opens_at, r.rsvp_closes_at, r.id
    \\from sessions s
    \\join guests g on g.id = s.guest_id
    \\join parties p on p.id = g.party_id
    \\join invite_rounds r on r.id = p.round_id
    \\where s.token_hash = $1
;

/// The session a cookie names, or null when no session has its hash.
pub fn session(conn: *pg.Conn, session_token: token.SessionToken) !?login.Session {
    const token_hash = token.sessionTokenHash(session_token);
    var found = (try conn.row(session_sql, .{&token_hash.bytes})) orelse return null;
    errdefer finish(found.result);
    const session_id = try id(state.SessionId, found.row, 0, "sessions");
    const at: At = .{ .table = "sessions", .id = key(session_id) };
    const result: login.Session = .{
        .id = session_id,
        .guest = try id(state.GuestId, found.row, 1, "guests"),
        .verified = try found.get(bool, 2),
        .expires_at = try timestamp(found.row, 3, at, "expires_at"),
        .revoked = try found.get(bool, 4),
        .last_seen_at = try timestamp(found.row, 5, at, "last_seen_at"),
        .party = try id(state.PartyId, found.row, 6, "parties"),
        .round = try round(found.row, 7, 9),
    };
    try found.deinit();
    return result;
}

// Parties.

const party_sql: LockedJoin = .{
    .lock = "select 1 from parties where id = $1 for no key update",
    .read =
    \\select p.max_plus_ones, r.opens_at, r.rsvp_closes_at, r.id
    \\from parties p
    \\join invite_rounds r on r.id = p.round_id
    \\where p.id = $1
    ,
};
const party_guests_sql: Lockable = .init(std.fmt.comptimePrint(
    \\select id, name, is_plus_one, rsvp, dietary, email, email_verified_at is not null
    \\from guests
    \\where party_id = $1
    \\order by id
    \\limit {d}
, .{limits.party_guests_max + 1}), "for no key update");

/// A party and its guests, for the decisions about it, its row and theirs locked for `.change`.
/// Members and their names are copied into `scratch`. Null when no party has the id.
pub fn party(
    conn: *pg.Conn,
    scratch: std.mem.Allocator,
    party_id: state.PartyId,
    intent: Intent,
) !?state.Party {
    // In a block of its own, so the row is not released twice when reading the guests fails.
    const max_plus_ones: u8, const party_round: state.Round = row: {
        const args = .{key(party_id)};
        if (!try party_sql.lockRow(conn, intent, args)) return null;
        var found = (try conn.row(party_sql.read, args)) orelse return null;
        errdefer finish(found.result);
        const max_plus_ones = try found.get(i32, 0);
        // `parties_max_plus_ones_check` holds it between 0 and `limits.plus_ones_max`.
        check.assertMaxPlusOnes(max_plus_ones);
        const party_round = try round(found.row, 1, 3);
        try found.deinit();
        break :row .{ @intCast(max_plus_ones), party_round };
    };

    const at: At = .{ .table = "parties", .id = key(party_id) };
    const members = try scratch.alloc(state.Member, limits.party_guests_max);
    var result = try conn.query(party_guests_sql.sql(conn, intent), .{key(party_id)});
    defer finish(result);
    var members_count: usize = 0;
    while (try result.next()) |row| : (members_count += 1) {
        if (members_count == members.len) return brokenRule(at, too_many_guests);
        members[members_count] = try member(scratch, row);
    }
    const loaded: state.Party = .{
        .id = party_id,
        .round = party_round,
        .max_plus_ones = max_plus_ones,
        .members = members[0..members_count],
    };
    try checkMembers(state.Member, loaded.members, at);
    loaded.assertValid();
    return loaded;
}

/// What core takes of a party's guests that no constraint holds: at most
/// `limits.party_guests_max` in all, `limits.party_members_max` listed and
/// `limits.plus_ones_max` plus-ones, and no two listed names that match by `state.namesMatch`,
/// which an operator command names a guest by. `Guest` has an `id`, a `name` and
/// `is_plus_one`, as `state.Member` and `import_plan.Guest` do.
fn checkMembers(comptime Guest: type, members: []const Guest, at: At) !void {
    if (members.len > limits.party_guests_max) return brokenRule(at, too_many_guests);
    var plus_ones: u32 = 0;
    for (members) |*each| plus_ones += @intFromBool(each.is_plus_one);
    if (plus_ones > limits.plus_ones_max) {
        return brokenRule(at, "more plus-ones than a party holds");
    }
    if (members.len - plus_ones > limits.party_members_max) {
        return brokenRule(at, "more listed guests than a party holds");
    }
    for (members, 0..) |*each, index| {
        if (each.is_plus_one) continue;
        for (members[index + 1 ..]) |*other| {
            if (other.is_plus_one or !state.namesMatch(each.name, other.name)) continue;
            const mate: At = .{ .table = "guests", .id = key(other.id) };
            return brokenRule(mate, "name matches a party-mate's");
        }
    }
}

const party_message_sql = "select message from parties where id = $1";

/// The party's message to the couple, copied into `scratch`, for the RSVP page. No decision
/// reads it, so it takes no `Intent` and locks nothing. Null when no party has the id.
pub fn partyMessage(
    conn: *pg.Conn,
    scratch: std.mem.Allocator,
    party_id: state.PartyId,
) !?[]const u8 {
    var found = (try conn.row(party_message_sql, .{key(party_id)})) orelse return null;
    errdefer finish(found.result);
    const text = try found.get([]const u8, 0);
    const at: At = .{ .table = "parties", .id = key(party_id) };
    if (!check.isMessage(text)) return broken(at, "message");
    const message = try scratch.dupe(u8, text);
    try found.deinit();
    return message;
}

fn member(scratch: std.mem.Allocator, row: pg.Row) !state.Member {
    const guest_id = try id(state.GuestId, row, 0, "guests");
    const at: At = .{ .table = "guests", .id = key(guest_id) };
    const loaded: state.Member = .{
        .id = guest_id,
        .name = try name(scratch, row, 1, at),
        .is_plus_one = try row.get(bool, 2),
        .rsvp = try row.get(state.Rsvp, 3),
        .dietary = try row.get(state.Dietary, 4),
        .email = try optionalEmail(row, 5, at),
        .email_verified = try row.get(bool, 6),
    };
    if (loaded.email_verified and loaded.email == null) {
        return brokenRule(at, verified_without_email);
    }
    // The check on `is_plus_one` and `rsvp` keeps a plus-one a yes without an email.
    loaded.assertValid();
    return loaded;
}

// The operator's commands.

const round_sql: Lockable = .init(
    "select id, opens_at, rsvp_closes_at from invite_rounds where name = $1",
    "for no key update",
);

/// The round named `round_name`, its row locked for `.change`, for `wedding round`.
pub fn roundState(conn: *pg.Conn, round_name: []const u8, intent: Intent) !?operator.RoundState {
    check.assertLabel(round_name);
    const sql = round_sql.sql(conn, intent);
    var found = (try conn.row(sql, .{round_name})) orelse return null;
    errdefer finish(found.result);
    const result: operator.RoundState = .{
        .id = try id(state.RoundId, found.row, 0, "invite_rounds"),
        .round = try round(found.row, 1, 0),
    };
    try found.deinit();
    return result;
}

const moving_party_sql: LockedJoin = .{
    .lock = "select 1 from parties where label = $1 for no key update",
    .read =
    \\select p.id, r.name, r.id
    \\from parties p
    \\join invite_rounds r on r.id = p.round_id
    \\where p.label = $1
    ,
};

/// The party labelled `label` and its round's name, its row locked for `.change`, for
/// `wedding move-party`.
/// The name is copied into `scratch`.
pub fn movingParty(
    conn: *pg.Conn,
    scratch: std.mem.Allocator,
    label: []const u8,
    intent: Intent,
) !?operator.MovingParty {
    check.assertLabel(label);
    if (!try moving_party_sql.lockRow(conn, intent, .{label})) return null;
    var found = (try conn.row(moving_party_sql.read, .{label})) orelse return null;
    errdefer finish(found.result);
    const round_id = try id(state.RoundId, found.row, 2, "invite_rounds");
    const result: operator.MovingParty = .{
        .id = try id(state.PartyId, found.row, 0, "parties"),
        .round_name = try labelText(scratch, found.row, 1, .{
            .table = "invite_rounds",
            .id = key(round_id),
        }, "name"),
    };
    try found.deinit();
    return result;
}

const operator_guest_sql: Lockable = .init(
    \\select email is not null, invite_sent_at is not null from guests
    \\where id = $1 and not is_plus_one
, "for no key update");

/// A listed guest, their row locked for `.change`, for `wedding unlink-email` and
/// `wedding reset-invite`.
pub fn operatorGuest(
    conn: *pg.Conn,
    guest_id: state.GuestId,
    intent: Intent,
) !?operator.GuestState {
    const sql = operator_guest_sql.sql(conn, intent);
    var found = (try conn.row(sql, .{key(guest_id)})) orelse return null;
    errdefer finish(found.result);
    const result: operator.GuestState = .{
        .id = guest_id,
        .has_email = try found.get(bool, 0),
        .invite_sent = try found.get(bool, 1),
    };
    try found.deinit();
    return result;
}

const email_guest_sql: Lockable = .init(
    \\select id, invite_sent_at is not null from guests where email = $1
, "for no key update");

/// The guest who has `email`, their row locked for `.change`, for `wedding unlink-email`. One
/// table, so when another transaction changed the guest's email while this waited, its `where`
/// is checked against the new one, and a guest whose email is gone is not found.
pub fn emailGuest(conn: *pg.Conn, email: EmailAddress, intent: Intent) !?operator.GuestState {
    const sql = email_guest_sql.sql(conn, intent);
    var found = (try conn.row(sql, .{email.slice()})) orelse return null;
    errdefer finish(found.result);
    const result: operator.GuestState = .{
        .id = try id(state.GuestId, found.row, 0, "guests"),
        .has_email = true,
        .invite_sent = try found.get(bool, 1),
    };
    try found.deinit();
    return result;
}

const invite_guest_sql: LockedJoin = .{
    .lock = "select 1 from guests where id = $1 for no key update",
    .read =
    \\select g.is_plus_one, g.phone, g.invite_sent_at is not null, g.invited_by,
    \\  r.id, r.opens_at, r.rsvp_closes_at
    \\from guests g
    \\join parties p on p.id = g.party_id
    \\join invite_rounds r on r.id = p.round_id
    \\where g.id = $1
    ,
};

/// A guest `wedding send-invites` texts, with their party's round read in the same statement,
/// their row locked for `.change`.
pub fn inviteGuest(conn: *pg.Conn, guest_id: state.GuestId, intent: Intent) !?operator.InviteGuest {
    const args = .{key(guest_id)};
    if (!try invite_guest_sql.lockRow(conn, intent, args)) return null;
    var found = (try conn.row(invite_guest_sql.read, args)) orelse return null;
    errdefer finish(found.result);
    const result: operator.InviteGuest = .{
        .id = guest_id,
        .is_plus_one = try found.get(bool, 0),
        .phone = try optionalPhone(found.row, 1),
        .invite_sent = try found.get(bool, 2),
        .invited_by = try found.get(?state.Inviter, 3),
        .round_id = try id(state.RoundId, found.row, 4, "invite_rounds"),
        .round = try round(found.row, 5, 4),
    };
    try found.deinit();
    // The checks on `is_plus_one` keep a plus-one without an inviter or a phone, and a listed
    // guest with an inviter.
    if (result.is_plus_one) assert(result.phone == null and result.invited_by == null);
    if (!result.is_plus_one) assert(result.invited_by != null);
    return result;
}

/// Any number, the same in every binary, unlike the import's and `migrate.zig`'s keys. With a
/// guest's id it is the key of the advisory lock `trySendLock` takes.
pub const send_lock_class: i32 = 0x7765_6433; // "wed3"

/// Tries to take the transaction-level advisory lock that keeps other `wedding send-invites`
/// runs from the guest while a text to them is handed over, and returns whether it did. It
/// never waits: a lock lost with its run's connection would be handed to a waiter that then
/// texts the guest again. Nothing else takes it, and it is taken before the guest's row.
pub fn trySendLock(conn: *pg.Conn, guest_id: state.GuestId) !bool {
    assert(holdsLocks(conn));
    const object = std.math.cast(i32, key(guest_id)) orelse return error.GuestIdTooLarge;
    const sql = "select pg_try_advisory_xact_lock($1, $2)";
    var found = (try conn.row(sql, .{ send_lock_class, object })).?;
    errdefer finish(found.result);
    const taken = try found.get(bool, 0);
    try found.deinit();
    return taken;
}

/// Memory `importCurrent` writes into, sized for every row the limits allow.
pub const ImportBuffers = struct {
    rounds: [limits.rounds_max]import_plan.Round,
    parties: [limits.parties_max]import_plan.Party,
    guests: [limits.guests_max]import_plan.Guest,
};

/// Bytes of `scratch` the names in `importCurrent` take at the most.
pub const import_scratch_bytes_max = limits.rounds_max * limits.label_bytes_max +
    limits.parties_max * limits.label_bytes_max + limits.guests_max * limits.name_bytes_max;

/// Any number, the same in every binary, unlike `migrate.zig`'s key.
pub const import_lock_key: i64 = 0x7765_6464_696e_6732; // "wedding2"

const import_rounds_sql = std.fmt.comptimePrint(
    "select id, name, opens_at, rsvp_closes_at from invite_rounds order by id limit {d}",
    .{limits.rounds_max + 1},
);
// Locked in id order, as every path locks parties, so a party decision waits for the import
// instead of taking guests it is about to write.
const import_parties_sql: Lockable = .init(std.fmt.comptimePrint(
    "select id, label, round_id, max_plus_ones, message from parties order by id limit {d}",
    .{limits.parties_max + 1},
), "for no key update");
const import_guests_sql = std.fmt.comptimePrint(
    \\select id, party_id, name, is_plus_one, phone, invited_by,
    \\  invite_token is not null, invite_sent_at, email, email_verified_at
    \\from guests order by id limit {d}
, .{limits.guests_max + 1});

/// Every round, party and guest, for `wedding import`, in `buffers`, with their names copied
/// into `scratch`. With `.change`, it first waits for any other import to end: two imports
/// at once would both see a guest without a token and both set one. Then it locks every
/// party, in id order, so a party decision waits for the import to end and never holds a
/// guest the import writes next. A request for a party waits, and with the server's lock
/// timeout fails, while an import is applied.
pub fn importCurrent(
    conn: *pg.Conn,
    scratch: std.mem.Allocator,
    buffers: *ImportBuffers,
    intent: Intent,
) !import_plan.Current {
    if (intent == .change) {
        assert(holdsLocks(conn));
        _ = try conn.exec("select pg_advisory_xact_lock($1)", .{import_lock_key});
    }
    const rounds_count = try importRounds(conn, scratch, &buffers.rounds);
    const parties_count = try importParties(conn, scratch, &buffers.parties, intent);
    const guests_count = try importGuests(conn, scratch, &buffers.guests);
    const result: import_plan.Current = .{
        .rounds = buffers.rounds[0..rounds_count],
        .parties = buffers.parties[0..parties_count],
        .guests = buffers.guests[0..guests_count],
    };
    // The three reads are three statements, each with its own snapshot, and only the parties
    // are locked. A database client that commits between them can leave a party in a round
    // made after the rounds were read, or a guest in a party made after the parties were
    // read. `import_plan` looks each up among what was read, so such a row stops the import
    // here, and nothing is changed.
    for (result.parties) |*each| {
        if (!hasRound(result.rounds, each.round)) return readChanged(.{
            .table = "parties",
            .id = key(each.id),
        }, "round_id names a round made since the rounds were read");
    }
    for (result.guests) |*each| {
        if (!hasParty(result.parties, each.party)) return readChanged(.{
            .table = "guests",
            .id = key(each.id),
        }, "party_id names a party made since the parties were read");
    }
    for (result.parties) |*each| try checkImportParty(each.id, result.guests);
    return result;
}

fn hasRound(rounds: []const import_plan.Round, round_id: state.RoundId) bool {
    for (rounds) |each| if (each.id == round_id) return true;
    return false;
}

fn hasParty(parties: []const import_plan.Party, party_id: state.PartyId) bool {
    for (parties) |each| if (each.id == party_id) return true;
    return false;
}

/// Refuses a party whose guests `party` would refuse, as `checkMembers` does, so the import
/// never plans from guests that two names, or a count past a limit, make ambiguous.
fn checkImportParty(party_id: state.PartyId, guests: []const import_plan.Guest) !void {
    var members: [limits.party_guests_max + 1]import_plan.Guest = undefined;
    var members_count: usize = 0;
    for (guests) |*guest| {
        if (guest.party != party_id) continue;
        members[members_count] = guest.*;
        members_count += 1;
        if (members_count == members.len) break;
    }
    try checkMembers(import_plan.Guest, members[0..members_count], .{
        .table = "parties",
        .id = key(party_id),
    });
}

fn importRounds(conn: *pg.Conn, scratch: std.mem.Allocator, rounds: []import_plan.Round) !usize {
    var result = try conn.query(import_rounds_sql, .{});
    defer finish(result);
    var rounds_count: usize = 0;
    while (try result.next()) |row| : (rounds_count += 1) {
        if (rounds_count == rounds.len) return error.TooManyRows;
        const round_id = try id(state.RoundId, row, 0, "invite_rounds");
        const at: At = .{ .table = "invite_rounds", .id = key(round_id) };
        rounds[rounds_count] = .{
            .id = round_id,
            .name = try labelText(scratch, row, 1, at, "name"),
        };
        // The import reads no date, but every other loader of the round refuses a bad one.
        _ = try round(row, 2, 0);
    }
    return rounds_count;
}

fn importParties(
    conn: *pg.Conn,
    scratch: std.mem.Allocator,
    parties: []import_plan.Party,
    intent: Intent,
) !usize {
    var result = try conn.query(import_parties_sql.sql(conn, intent), .{});
    defer finish(result);
    var parties_count: usize = 0;
    while (try result.next()) |row| : (parties_count += 1) {
        if (parties_count == parties.len) return error.TooManyRows;
        const max_plus_ones = try row.get(i32, 3);
        // `parties_max_plus_ones_check` holds it between 0 and `limits.plus_ones_max`.
        check.assertMaxPlusOnes(max_plus_ones);
        const party_id = try id(state.PartyId, row, 0, "parties");
        const at: At = .{ .table = "parties", .id = key(party_id) };
        parties[parties_count] = .{
            .id = party_id,
            .label = try labelText(scratch, row, 1, at, "label"),
            .round = try id(state.RoundId, row, 2, "invite_rounds"),
            .max_plus_ones = @intCast(max_plus_ones),
        };
        // The import reads no message, but the RSVP page and the reports refuse a bad one.
        if (!check.isMessage(try row.get([]const u8, 4))) return broken(at, "message");
    }
    return parties_count;
}

fn importGuests(conn: *pg.Conn, scratch: std.mem.Allocator, guests: []import_plan.Guest) !usize {
    var result = try conn.query(import_guests_sql, .{});
    defer finish(result);
    var guests_count: usize = 0;
    while (try result.next()) |row| : (guests_count += 1) {
        if (guests_count == guests.len) return error.TooManyRows;
        const guest_id = try id(state.GuestId, row, 0, "guests");
        const at: At = .{ .table = "guests", .id = key(guest_id) };
        const guest: import_plan.Guest = .{
            .id = guest_id,
            .party = try id(state.PartyId, row, 1, "parties"),
            .name = try name(scratch, row, 2, at),
            .is_plus_one = try row.get(bool, 3),
            .phone = try optionalPhone(row, 4),
            .invited_by = try row.get(?state.Inviter, 5),
            .has_token = try row.get(bool, 6),
            .invite_sent = try optionalTimestamp(row, 7, at, "invite_sent_at") != null,
        };
        // The import reads no email, but every loader of the party refuses a bad one.
        const email = try optionalEmail(row, 8, at);
        const verified_at = try optionalTimestamp(row, 9, at, "email_verified_at");
        if (verified_at != null and email == null) {
            return brokenRule(at, verified_without_email);
        }
        // The checks on `is_plus_one` keep a plus-one without an inviter, phone or token, and
        // a listed guest with an inviter.
        assert(guest.is_plus_one == (guest.invited_by == null));
        if (guest.is_plus_one) assert(guest.phone == null and !guest.has_token);
        guests[guests_count] = guest;
    }
    return guests_count;
}

// The outbox worker.

/// Which `outbox.ProviderFailure` the row's `last_error` names: 0 for none, and otherwise 1 more
/// than its place in the enum, as `providerFailureAt` reads it.
const provider_failure_column = std.fmt.comptimePrint(
    "case when starts_with(last_error, '{s}') then 1 " ++
        "when starts_with(last_error, '{s}') then 2 else 0 end",
    .{
        outbox.providerFailurePrefix(.account_refused),
        outbox.providerFailurePrefix(.provider_unavailable),
    },
);

// Each batch is the due rows of its kind that no provider failure listed, the oldest first,
// then the listed ones in the list's order, so this limit chooses rows rather than guarding
// against too many, and listed rows cannot keep a row not listed out of the batch. The unsent
// rows are few, and the partial index holds only them, so the sort is cheap. `exists` reads a
// guest's row without locking it, so a request that holds the guest waits for nothing the
// worker does.
const outbox_login_codes_sql = std.fmt.comptimePrint(
    \\select id, kind, attempts, sent_at is not null, created_at,
    \\  exists (select 1 from guests g where g.email = o.to_email),
    \\  {s}
    \\from email_outbox o
    \\where kind = 'login_code' and sent_at is null and attempts < {d} and created_at > $1
    \\order by array_position($2::bigint[], id) nulls first, id
    \\limit {d}
, .{ provider_failure_column, limits.outbox_attempts_max, limits.outbox_batch_max });
const outbox_confirmations_sql = std.fmt.comptimePrint(
    \\select id, kind, attempts, sent_at is not null, created_at,
    \\  exists (select 1 from guests g where g.email = o.to_email),
    \\  {s}
    \\from email_outbox o
    \\where kind = 'claim_confirmation' and sent_at is null and attempts < {d}
    \\order by array_position($1::bigint[], id) nulls first, id
    \\limit {d}
, .{ provider_failure_column, limits.outbox_attempts_max, limits.outbox_batch_max });

/// Memory `outboxBatch` writes into.
pub const OutboxBuffers = outbox.Buffers;

/// The two batches `outbox.Batch` describes, each taking the rows not in `listed` first and
/// then those in it in its order, as `outbox.Pace.listed` gives them. A row whose stored values
/// core refuses, such as a negative `attempts`, goes to `refused` with its column, and the rest
/// load: one bad row must not stop every email. It locks nothing.
pub fn outboxBatch(
    conn: *pg.Conn,
    buffers: *OutboxBuffers,
    now: Timestamp,
    listed: []const state.OutboxId,
) !outbox.Batch {
    assert(listed.len <= limits.outbox_pace_rows_max);
    var ids_buffer: [limits.outbox_pace_rows_max]i64 = undefined;
    for (ids_buffer[0..listed.len], listed) |*number, each| number.* = key(each);
    const ids: []const i64 = ids_buffer[0..listed.len];
    var refused: std.ArrayList(outbox.Refused) = .initBuffer(&buffers.refused);
    const since = us(outbox.loginCodesSince(now));
    const login_codes = try outboxRows(conn, .{
        .sql = outbox_login_codes_sql,
        .args = .{ since, ids },
        .rows = &buffers.login_codes,
        .refused = &refused,
    });
    const confirmations = try outboxRows(conn, .{
        .sql = outbox_confirmations_sql,
        .args = .{ids},
        .rows = &buffers.confirmations,
        .refused = &refused,
    });
    return .{
        .login_codes = login_codes,
        .confirmations = confirmations,
        .refused = refused.items,
    };
}

fn outboxRows(conn: *pg.Conn, batch: anytype) ![]outbox.Row {
    var result = try conn.query(batch.sql, batch.args);
    defer finish(result);
    var rows_count: usize = 0;
    // Each pass reads one row, and the query's limit is the batch's size: each row is loaded
    // or refused, and `refused` holds both batches.
    while (try result.next()) |row| {
        assert(rows_count < batch.rows.len);
        const loaded = outboxRow(row) catch |err| switch (err) {
            error.StoredRowInvalid => {
                // Read on this thread right after the loader set it: see `last_invalid`.
                const found = check.lastInvalid();
                batch.refused.appendAssumeCapacity(.{
                    .id = @fromBackingInt(found.id),
                    .column = found.column,
                });
                continue;
            },
            else => return err,
        };
        batch.rows[rows_count] = loaded;
        rows_count += 1;
    }
    return batch.rows[0..rows_count];
}

fn outboxRow(row: pg.Row) !outbox.Row {
    const outbox_id = try id(state.OutboxId, row, 0, "email_outbox");
    const at: At = .{ .table = "email_outbox", .id = key(outbox_id) };
    return .{
        .id = outbox_id,
        .kind = try row.get(state.EmailKind, 1),
        .attempts = try attempts(row, 2, at),
        .sent = try row.get(bool, 3),
        .created_at = try timestamp(row, 4, at, "created_at"),
        .address_held = try row.get(bool, 5),
        // The queries take rows with attempts left, and setting a row aside spends them.
        .set_aside = false,
        .provider_failure = try providerFailureAt(row, 6),
    };
}

fn providerFailureAt(row: pg.Row, column: usize) !?outbox.ProviderFailure {
    const found = try row.get(i32, column);
    const failures = comptime std.enums.values(outbox.ProviderFailure);
    // The query's `case` gives 0 to the count of failures whatever is stored.
    assert(found >= 0 and found <= failures.len);
    return if (found == 0) null else failures[@intCast(found - 1)];
}

/// Memory `outboxEmail` copies one row's text into.
pub const EmailBuffers = struct {
    to: [limits.email_bytes_max]u8,
    subject: [limits.email_subject_bytes_max]u8,
    text: [limits.email_text_bytes_max]u8,
    html: [limits.email_html_bytes_max]u8,
};

/// One queued email, ready to send, its text in an `EmailBuffers`.
pub const OutboxEmail = struct {
    id: state.OutboxId,
    kind: state.EmailKind,
    /// Part of the idempotency key, with the id.
    created_at: Timestamp,
    to: []const u8,
    subject: []const u8,
    text: []const u8,
    html: []const u8,
};

const outbox_email_sql =
    \\select kind, to_email, subject, body_text, body_html, created_at
    \\from email_outbox where id = $1 and sent_at is null
;

/// The address, subject and bodies of the unsent row with `outbox_id`, each checked as the
/// views write them, or null when the row is gone or was sent. It locks nothing.
pub fn outboxEmail(
    conn: *pg.Conn,
    outbox_id: state.OutboxId,
    buffers: *EmailBuffers,
) !?OutboxEmail {
    var found = (try conn.row(outbox_email_sql, .{key(outbox_id)})) orelse return null;
    errdefer finish(found.result);
    const at: At = .{ .table = "email_outbox", .id = key(outbox_id) };
    const to = try found.get([]const u8, 1);
    if (!check.isEmail(to)) return broken(at, "to_email");
    const subject = try found.get([]const u8, 2);
    if (!outbox.isSubject(subject)) return broken(at, "subject");
    const text = try found.get([]const u8, 3);
    if (!outbox.isBody(text, limits.email_text_bytes_max)) return broken(at, "body_text");
    const html = try found.get([]const u8, 4);
    if (!outbox.isBody(html, limits.email_html_bytes_max)) return broken(at, "body_html");
    const created_at = try timestamp(found.row, 5, at, "created_at");
    const email: OutboxEmail = .{
        .id = outbox_id,
        .kind = try found.get(state.EmailKind, 0),
        .created_at = created_at,
        .to = copy(&buffers.to, to),
        .subject = copy(&buffers.subject, subject),
        .text = copy(&buffers.text, text),
        .html = copy(&buffers.html, html),
    };
    try found.deinit();
    return email;
}

/// `text`, which its check bounded to `buffer`'s length, copied into it.
fn copy(buffer: []u8, text: []const u8) []const u8 {
    assert(text.len <= buffer.len);
    @memcpy(buffer[0..text.len], text);
    return buffer[0..text.len];
}

/// Any number, the same in every binary, unlike `migrate.zig`'s and the import's keys. The
/// send locks take the two-key form, whose keys never meet a one-key lock's.
pub const outbox_lock_key: i64 = 0x7765_6464_696e_6733; // "wedding3"

/// Tries to take the session-level advisory lock that lets one outbox worker tick at a time,
/// across every server process, and returns whether it did. It never waits, and only the
/// worker takes it, before anything else, so it cannot deadlock. It outlives transactions,
/// so the worker holds it across a send without holding one: give it back with
/// `releaseOutboxLock` before the connection goes back to the pool.
pub fn tryOutboxLock(conn: *pg.Conn) !bool {
    assert(conn._state == .idle);
    var found = (try conn.row("select pg_try_advisory_lock($1)", .{outbox_lock_key})).?;
    errdefer finish(found.result);
    const taken = try found.get(bool, 0);
    try found.deinit();
    return taken;
}

/// Releases `tryOutboxLock`'s lock. When the connection cannot run the unlock, or the unlock
/// does not report the lock released, the connection is marked failed, so the pool closes it
/// instead of keeping it, and the session's end releases the lock. A lock kept on a pooled
/// connection would keep every worker out while the server looked healthy.
pub fn releaseOutboxLock(conn: *pg.Conn) void {
    if (conn._state != .idle) {
        conn._state = .fail;
        return;
    }
    const released = unlockOutbox(conn) catch |err| released: {
        std.log.warn("outbox: releasing the worker's lock failed: {t}", .{err});
        break :released false;
    };
    if (!released) conn._state = .fail;
}

fn unlockOutbox(conn: *pg.Conn) !bool {
    var found = (try conn.row("select pg_advisory_unlock($1)", .{outbox_lock_key})).?;
    errdefer finish(found.result);
    const released = try found.get(bool, 0);
    try found.deinit();
    return released;
}

const sent_today_sql =
    \\select count(*), count(*) filter (where kind = 'claim_confirmation')
    \\from email_outbox where sent_at >= $1
;

/// Rows sent since the start of the UTC day.
pub fn sentToday(conn: *pg.Conn, now: Timestamp) !outbox.SentToday {
    var found = (try conn.row(sent_today_sql, .{us(outbox.dayStart(now))})).?;
    errdefer finish(found.result);
    const result: outbox.SentToday = .{
        .all = try count(found.row, 0),
        .confirmations = try count(found.row, 1),
    };
    try found.deinit();
    assert(result.confirmations <= result.all);
    return result;
}

// `wedding retry-email`.

/// Takes the outbox's lock as a transaction-level lock, waiting for it. A worker holds the
/// same key as a session-level lock across its whole tick, the send included, so this waits
/// for a tick that is sending to record what came of it, and no worker ticks until the
/// transaction ends. It is taken first, before any row, as the worker takes it.
pub fn lockOutbox(conn: *pg.Conn) !void {
    assert(holdsLocks(conn));
    var found = (try conn.row("select pg_advisory_xact_lock($1)", .{outbox_lock_key})).?;
    try found.deinit();
}

// The first seven columns are the batches', so `outboxRow` reads them.
const retry_columns = std.fmt.comptimePrint(
    \\select id, kind, attempts, sent_at is not null, created_at,
    \\  exists (select 1 from guests g where g.email = o.to_email),
    \\  {s}, last_error, to_email, subject, body_text, body_html
    \\from email_outbox o
, .{provider_failure_column});
const retry_row_sql: Lockable = .init(retry_columns ++ "\nwhere id = $1", "for update of o");
const failed_rows_sql: Lockable = .init(std.fmt.comptimePrint(retry_columns ++
    \\
    \\where sent_at is null and attempts >= {d} and not starts_with(last_error, '{s}')
    \\  and (kind <> 'login_code' or created_at > $1)
    \\  and exists (select 1 from guests g where g.email = o.to_email)
    \\order by id
    \\limit {d}
, .{
    limits.outbox_attempts_max,
    outbox.set_aside_prefix,
    limits.outbox_retry_rows_max + 1,
}), "for update of o");

/// The row with `outbox_id`, sent or not, for `outbox.decideRetry`, or null when there is none.
/// Every value the worker's loaders check is checked, the text it would send included, so a
/// row that loads is one the worker can send. With `.change` it takes `lockOutbox` first and
/// locks the row.
pub fn retryRow(conn: *pg.Conn, outbox_id: state.OutboxId, intent: Intent) !?outbox.Row {
    if (intent == .change) try lockOutbox(conn);
    var found = (try conn.row(retry_row_sql.sql(conn, intent), .{key(outbox_id)})) orelse
        return null;
    errdefer finish(found.result);
    const loaded = try retryRowAt(found.row);
    try found.deinit();
    return loaded;
}

/// The oldest failed rows `outbox.decideRetry` would queue at `now`: unsent, their attempts
/// spent, not set aside, with an address a guest has, and, for a login code, within its
/// lifetime. At most `limits.outbox_retry_rows_max` of them and one more, so the caller can
/// tell there are more. The query leaves out only rows core refuses, so a run is never filled
/// with rows it cannot queue, and core still decides each row it returns. With `.change` it
/// takes `lockOutbox` first and locks the rows.
pub fn failedRows(
    conn: *pg.Conn,
    rows: *[limits.outbox_retry_rows_max + 1]outbox.Row,
    now: Timestamp,
    intent: Intent,
) ![]outbox.Row {
    if (intent == .change) try lockOutbox(conn);
    const since = us(outbox.loginCodesSince(now));
    var result = try conn.query(failed_rows_sql.sql(conn, intent), .{since});
    defer finish(result);
    var rows_count: usize = 0;
    // The query's limit is the buffer's length.
    while (try result.next()) |row| : (rows_count += 1) {
        assert(rows_count < rows.len);
        rows[rows_count] = try retryRowAt(row);
    }
    return rows[0..rows_count];
}

fn retryRowAt(row: pg.Row) !outbox.Row {
    var loaded = try outboxRow(row);
    const at: At = .{ .table = "email_outbox", .id = key(loaded.id) };
    // Core never writes more; a retry's action asserts it.
    if (loaded.attempts > limits.outbox_attempts_max) return broken(at, "attempts");
    const last_error = try row.get([]const u8, 7);
    if (!outbox.isLastError(last_error)) return broken(at, "last_error");
    if (!check.isEmail(try row.get([]const u8, 8))) return broken(at, "to_email");
    if (!outbox.isSubject(try row.get([]const u8, 9))) return broken(at, "subject");
    const text = try row.get([]const u8, 10);
    if (!outbox.isBody(text, limits.email_text_bytes_max)) return broken(at, "body_text");
    const html = try row.get([]const u8, 11);
    if (!outbox.isBody(html, limits.email_html_bytes_max)) return broken(at, "body_html");
    loaded.set_aside = outbox.isSetAside(last_error);
    return loaded;
}

// Values, read by column. Each checks what `apply.zig` asserted before writing it, and returns
// `error.StoredRowInvalid` through `check.invalid` when the stored value breaks the rule,
// naming the row as `At` gives it. A value a constraint guarantees is asserted, naming it.

/// The table and id of the row a value is read from.
pub const At = struct { table: []const u8, id: i64 };

/// The row's `column` holds a value core refuses.
pub fn broken(at: At, column: []const u8) check.Error {
    return check.invalid(.{ .table = at.table, .id = at.id, .column = column });
}

pub const too_many_guests = "more guests than a party holds";
pub const verified_without_email = "email_verified_at without email";

/// The row, read by one statement of a loader, does not agree with what an earlier statement
/// of it read, because a database client committed between them. No stored row alone makes
/// it: foreign keys hold each one.
fn readChanged(at: At, what: []const u8) check.Error {
    return check.invalid(.{ .table = at.table, .id = at.id, .column = what, .kind = .missing });
}

/// The row, with others, breaks `rule`, though each value in it is one core accepts.
pub fn brokenRule(at: At, rule: []const u8) check.Error {
    return check.invalid(.{ .table = at.table, .id = at.id, .column = rule, .kind = .rule });
}

/// The id in `column`, of a row of `table`: the row's own, or the row a foreign key names.
pub fn id(comptime Id: type, row: pg.Row, column: usize, table: []const u8) !Id {
    const value = try row.get(i64, column);
    // Identity columns count from 1, but an insert `overriding system value` stores any id.
    // A rule, not a value to correct: the column is `generated always`, so no update sets it.
    if (value < 1) return brokenRule(.{ .table = table, .id = value }, "id");
    return @fromBackingInt(value);
}

/// The row of `table` whose id is in `column`, its id checked as `id` checks it.
pub fn rowAt(row: pg.Row, column: usize, table: []const u8) !At {
    const found = try id(state.GuestId, row, column, table);
    return .{ .table = table, .id = key(found) };
}

/// An instant core can work with, in UTC and in the event's zone. A `timestamp` column holds
/// any, `infinity` included.
pub fn timestamp(row: pg.Row, column: usize, at: At, column_name: []const u8) !Timestamp {
    const found: Timestamp = .fromMicroseconds(try row.get(i64, column));
    if (!core.time.isUsable(found)) return broken(at, column_name);
    return found;
}

pub fn optionalTimestamp(row: pg.Row, column: usize, at: At, column_name: []const u8) !?Timestamp {
    if (try row.get(?i64, column) == null) return null;
    return try timestamp(row, column, at, column_name);
}

/// A round's dates, in the two columns from `column`, and its id in `id_column`.
pub fn round(row: pg.Row, column: usize, id_column: usize) !state.Round {
    const round_id = try id(state.RoundId, row, id_column, "invite_rounds");
    const at: At = .{ .table = "invite_rounds", .id = key(round_id) };
    const result: state.Round = .{
        .opens_at = try optionalTimestamp(row, column, at, "opens_at"),
        .rsvp_closes_at = try optionalTimestamp(row, column + 1, at, "rsvp_closes_at"),
    };
    if (result.opens_at) |opens_at| if (result.rsvp_closes_at) |closes_at| {
        if (closes_at.before(opens_at)) return brokenRule(at, "rsvp_closes_at before opens_at");
    };
    return result;
}

fn name(scratch: std.mem.Allocator, row: pg.Row, column: usize, at: At) ![]const u8 {
    const text = try row.get([]const u8, column);
    if (!check.isName(text)) return broken(at, "name");
    return scratch.dupe(u8, text);
}

fn labelText(
    scratch: std.mem.Allocator,
    row: pg.Row,
    column: usize,
    at: At,
    column_name: []const u8,
) ![]const u8 {
    const text = try row.get([]const u8, column);
    if (!check.isLabel(text)) return broken(at, column_name);
    return scratch.dupe(u8, text);
}

fn optionalEmail(row: pg.Row, column: usize, at: At) !?EmailAddress {
    const text = (try row.get(?[]const u8, column)) orelse return null;
    if (!check.isEmail(text)) return broken(at, "email");
    return core.email_address.normalize(text).address;
}

fn optionalPhone(row: pg.Row, column: usize) !?core.phone.Phone {
    const text = (try row.get(?[]const u8, column)) orelse return null;
    // `guests_phone_check` stores only what `phone.normalize` returns.
    check.assertPhone(text);
    return core.phone.normalize(text).?;
}

fn hash(row: pg.Row, column: usize, at: At) !token.Hash {
    const bytes = try row.get([]const u8, column);
    if (bytes.len != 32) return broken(at, "code_hash");
    return .{ .bytes = bytes[0..32].* };
}

/// An attempt total, which no constraint keeps from going below zero.
pub fn attempts(row: pg.Row, column: usize, at: At) !u32 {
    const value = try row.get(i32, column);
    if (value < 0) return broken(at, "attempts");
    return @intCast(value);
}

/// A `count(*)`, never below zero. One past a `u32` is more rows than any limit allows.
pub fn count(row: pg.Row, column: usize) !u32 {
    const value = try row.get(i64, column);
    assert(value >= 0);
    return std.math.cast(u32, value) orelse error.TooManyRows;
}

pub fn key(row_id: anytype) i64 {
    return @backingInt(row_id);
}

fn us(instant: Timestamp) i64 {
    return instant.microseconds();
}
