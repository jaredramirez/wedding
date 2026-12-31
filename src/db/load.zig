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
//! `error.TooManyRows`, never a shorter list. Every value is asserted as `apply.zig` asserted
//! it before writing it.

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
    \\select g.id, g.name, g.email is not null, r.opens_at, r.rsvp_closes_at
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
    const guest: claim.Guest = .{
        .id = try id(state.GuestId, found.row, 0),
        .name = try name(scratch, found.row, 1),
        .has_email = try found.get(bool, 2),
        .round = try round(found.row, 3),
    };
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
    const guest = try id(state.GuestId, found.row, 0);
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
    \\select g.id, r.opens_at, r.rsvp_closes_at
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
            .id = try id(state.GuestId, found.row, 0),
            .round = try round(found.row, 1),
        };
        try found.deinit();
        break :guest guest;
    };
    return .{ .guest = guest, .counts = try counts(conn, request) };
}

const code_guest_sql: LockedJoin = .{
    .lock = guest_by_email_lock_sql,
    .read =
    \\select g.id, g.email_verified_at is not null, r.opens_at, r.rsvp_closes_at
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
            .id = try id(state.GuestId, found.row, 0),
            .email_verified = try found.get(bool, 1),
            .round = try round(found.row, 2),
        };
        try found.deinit();
        break :guest guest;
    };
    const sql = newest_code_sql.sql(conn, intent);
    var found = (try conn.row(sql, .{key(guest.id)})) orelse
        return .{ .guest = guest, .newest_code = null };
    errdefer finish(found.result);
    const code: login.Code = .{
        .id = try id(state.LoginCodeId, found.row, 0),
        .hash = try hash(found.row, 1),
        .attempts = try nonNegative(u32, try found.get(i32, 2)),
        .expires_at = try timestamp(found.row, 3),
        .consumed = try found.get(bool, 4),
    };
    try found.deinit();
    return .{ .guest = guest, .newest_code = code };
}

const session_sql =
    \\select s.id, s.guest_id, s.verified, s.expires_at, s.revoked_at is not null,
    \\  s.last_seen_at, g.party_id, r.opens_at, r.rsvp_closes_at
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
    const result: login.Session = .{
        .id = try id(state.SessionId, found.row, 0),
        .guest = try id(state.GuestId, found.row, 1),
        .verified = try found.get(bool, 2),
        .expires_at = try timestamp(found.row, 3),
        .revoked = try found.get(bool, 4),
        .last_seen_at = try timestamp(found.row, 5),
        .party = try id(state.PartyId, found.row, 6),
        .round = try round(found.row, 7),
    };
    try found.deinit();
    return result;
}

// Parties.

const party_sql: LockedJoin = .{
    .lock = "select 1 from parties where id = $1 for no key update",
    .read =
    \\select p.max_plus_ones, r.opens_at, r.rsvp_closes_at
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
/// Members and
/// their names are copied into `scratch`. Null when no party has the id.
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
        check.assertMaxPlusOnes(max_plus_ones);
        const party_round = try round(found.row, 1);
        try found.deinit();
        break :row .{ @intCast(max_plus_ones), party_round };
    };

    const members = try scratch.alloc(state.Member, limits.party_guests_max);
    var result = try conn.query(party_guests_sql.sql(conn, intent), .{key(party_id)});
    defer finish(result);
    var members_count: usize = 0;
    while (try result.next()) |row| : (members_count += 1) {
        if (members_count == members.len) return error.TooManyRows;
        members[members_count] = try member(scratch, row);
    }
    const loaded: state.Party = .{
        .id = party_id,
        .round = party_round,
        .max_plus_ones = max_plus_ones,
        .members = members[0..members_count],
    };
    loaded.assertValid();
    return loaded;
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
    const message = try scratch.dupe(u8, try found.get([]const u8, 0));
    check.assertMessage(message);
    try found.deinit();
    return message;
}

fn member(scratch: std.mem.Allocator, row: pg.Row) !state.Member {
    const is_plus_one = try row.get(bool, 2);
    const loaded: state.Member = .{
        .id = try id(state.GuestId, row, 0),
        .name = try name(scratch, row, 1),
        .is_plus_one = is_plus_one,
        .rsvp = try row.get(state.Rsvp, 3),
        .dietary = try row.get(state.Dietary, 4),
        .email = try optionalEmail(row, 5),
        .email_verified = try row.get(bool, 6),
    };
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
        .id = try id(state.RoundId, found.row, 0),
        .round = try round(found.row, 1),
    };
    try found.deinit();
    return result;
}

const moving_party_sql: LockedJoin = .{
    .lock = "select 1 from parties where label = $1 for no key update",
    .read =
    \\select p.id, r.name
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
    const result: operator.MovingParty = .{
        .id = try id(state.PartyId, found.row, 0),
        .round_name = try labelText(scratch, found.row, 1),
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
        .id = try id(state.GuestId, found.row, 0),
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
        .round_id = try id(state.RoundId, found.row, 4),
        .round = try round(found.row, 5),
    };
    try found.deinit();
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
    "select id, name from invite_rounds order by id limit {d}",
    .{limits.rounds_max + 1},
);
// Locked in id order, as every path locks parties, so a party decision waits for the import
// instead of taking guests it is about to write.
const import_parties_sql: Lockable = .init(std.fmt.comptimePrint(
    "select id, label, round_id, max_plus_ones from parties order by id limit {d}",
    .{limits.parties_max + 1},
), "for no key update");
const import_guests_sql = std.fmt.comptimePrint(
    \\select id, party_id, name, is_plus_one, phone, invited_by,
    \\  invite_token is not null, invite_sent_at is not null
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
    return .{
        .rounds = buffers.rounds[0..rounds_count],
        .parties = buffers.parties[0..parties_count],
        .guests = buffers.guests[0..guests_count],
    };
}

fn importRounds(conn: *pg.Conn, scratch: std.mem.Allocator, rounds: []import_plan.Round) !usize {
    var result = try conn.query(import_rounds_sql, .{});
    defer finish(result);
    var rounds_count: usize = 0;
    while (try result.next()) |row| : (rounds_count += 1) {
        if (rounds_count == rounds.len) return error.TooManyRows;
        rounds[rounds_count] = .{
            .id = try id(state.RoundId, row, 0),
            .name = try labelText(scratch, row, 1),
        };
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
        check.assertMaxPlusOnes(max_plus_ones);
        parties[parties_count] = .{
            .id = try id(state.PartyId, row, 0),
            .label = try labelText(scratch, row, 1),
            .round = try id(state.RoundId, row, 2),
            .max_plus_ones = @intCast(max_plus_ones),
        };
    }
    return parties_count;
}

fn importGuests(conn: *pg.Conn, scratch: std.mem.Allocator, guests: []import_plan.Guest) !usize {
    var result = try conn.query(import_guests_sql, .{});
    defer finish(result);
    var guests_count: usize = 0;
    while (try result.next()) |row| : (guests_count += 1) {
        if (guests_count == guests.len) return error.TooManyRows;
        const guest: import_plan.Guest = .{
            .id = try id(state.GuestId, row, 0),
            .party = try id(state.PartyId, row, 1),
            .name = try name(scratch, row, 2),
            .is_plus_one = try row.get(bool, 3),
            .phone = try optionalPhone(row, 4),
            .invited_by = try row.get(?state.Inviter, 5),
            .has_token = try row.get(bool, 6),
            .invite_sent = try row.get(bool, 7),
        };
        // A plus-one has no inviter, phone or token; a listed guest has an inviter.
        assert(guest.is_plus_one == (guest.invited_by == null));
        if (guest.is_plus_one) assert(guest.phone == null and !guest.has_token);
        guests[guests_count] = guest;
    }
    return guests_count;
}

// The outbox worker.

// Each batch is the oldest due rows of its kind, so this limit chooses rows rather than
// guarding against too many.
const outbox_login_codes_sql = std.fmt.comptimePrint(
    \\select id, kind, attempts, sent_at is not null, created_at
    \\from email_outbox
    \\where kind = 'login_code' and sent_at is null and attempts < {d} and created_at > $1
    \\order by id
    \\limit {d}
, .{ limits.outbox_attempts_max, limits.outbox_batch_max });
const outbox_confirmations_sql = std.fmt.comptimePrint(
    \\select id, kind, attempts, sent_at is not null, created_at
    \\from email_outbox
    \\where kind = 'claim_confirmation' and sent_at is null and attempts < {d}
    \\order by id
    \\limit {d}
, .{ limits.outbox_attempts_max, limits.outbox_batch_max });

/// Memory `outboxBatch` writes into.
pub const OutboxBuffers = struct {
    login_codes: [limits.outbox_batch_max]outbox.Row,
    confirmations: [limits.outbox_batch_max]outbox.Row,
};

/// The two batches `outbox.Batch` describes.
pub fn outboxBatch(conn: *pg.Conn, buffers: *OutboxBuffers, now: Timestamp) !outbox.Batch {
    const since = us(outbox.loginCodesSince(now));
    const login_codes_sql = outbox_login_codes_sql;
    const login_codes = try outboxRows(conn, login_codes_sql, .{since}, &buffers.login_codes);
    const confirmations_sql = outbox_confirmations_sql;
    const confirmations = try outboxRows(conn, confirmations_sql, .{}, &buffers.confirmations);
    return .{ .login_codes = login_codes, .confirmations = confirmations };
}

fn outboxRows(conn: *pg.Conn, sql: []const u8, args: anytype, rows: []outbox.Row) ![]outbox.Row {
    var result = try conn.query(sql, args);
    defer finish(result);
    var rows_count: usize = 0;
    while (try result.next()) |row| : (rows_count += 1) {
        // The query's limit is the batch's size.
        assert(rows_count < rows.len);
        rows[rows_count] = .{
            .id = try id(state.OutboxId, row, 0),
            .kind = try row.get(state.EmailKind, 1),
            .attempts = try nonNegative(u32, try row.get(i32, 2)),
            .sent = try row.get(bool, 3),
            .created_at = try timestamp(row, 4),
        };
    }
    return rows[0..rows_count];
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

// Values, read by column. Each asserts what `apply.zig` asserted before writing it.

fn id(comptime Id: type, row: pg.Row, column: usize) !Id {
    const value = try row.get(i64, column);
    // Identity columns count from 1.
    assert(value >= 1);
    return @fromBackingInt(value);
}

fn timestamp(row: pg.Row, column: usize) !Timestamp {
    return .fromMicroseconds(try row.get(i64, column));
}

fn optionalTimestamp(row: pg.Row, column: usize) !?Timestamp {
    const value = try row.get(?i64, column);
    return if (value) |found| .fromMicroseconds(found) else null;
}

/// A round's dates, in two columns.
fn round(row: pg.Row, column: usize) !state.Round {
    const result: state.Round = .{
        .opens_at = try optionalTimestamp(row, column),
        .rsvp_closes_at = try optionalTimestamp(row, column + 1),
    };
    if (result.opens_at) |opens_at| if (result.rsvp_closes_at) |closes_at| {
        assert(!closes_at.before(opens_at));
    };
    return result;
}

fn name(scratch: std.mem.Allocator, row: pg.Row, column: usize) ![]const u8 {
    const text = try scratch.dupe(u8, try row.get([]const u8, column));
    check.assertName(text);
    return text;
}

fn labelText(scratch: std.mem.Allocator, row: pg.Row, column: usize) ![]const u8 {
    const text = try scratch.dupe(u8, try row.get([]const u8, column));
    check.assertLabel(text);
    return text;
}

fn optionalEmail(row: pg.Row, column: usize) !?EmailAddress {
    const text = (try row.get(?[]const u8, column)) orelse return null;
    check.assertEmail(text);
    return core.email_address.normalize(text).address;
}

fn optionalPhone(row: pg.Row, column: usize) !?core.phone.Phone {
    const text = (try row.get(?[]const u8, column)) orelse return null;
    check.assertPhone(text);
    return core.phone.normalize(text).?;
}

fn hash(row: pg.Row, column: usize) !token.Hash {
    const bytes = try row.get([]const u8, column);
    assert(bytes.len == 32);
    return .{ .bytes = bytes[0..32].* };
}

fn count(row: pg.Row, column: usize) !u32 {
    return nonNegative(u32, try row.get(i64, column));
}

/// A count or an attempt total, which no column lets go below zero. One past `T` is more rows
/// than any limit allows.
fn nonNegative(comptime T: type, value: anytype) !T {
    assert(value >= 0);
    return std.math.cast(T, value) orelse error.TooManyRows;
}

fn key(row_id: anytype) i64 {
    return @backingInt(row_id);
}

fn us(instant: Timestamp) i64 {
    return instant.microseconds();
}
