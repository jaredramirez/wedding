//! Read-only queries for the operator commands: what `wedding report`, `parties`, `unclaimed`,
//! `link`, `outbox`, `export`, `query` and `send-invites` print. None locks a row or writes,
//! so each runs inside `connect.readTransaction`, and no decision depends on what they read.
//!
//! A query that returns a set of rows is read one row at a time through `Rows`, whose text is
//! valid until the next row is read. Each carries a limit one above the most rows it may
//! return, and more rows than that are `error.TooManyRows`, never a shorter list.
//!
//! Each reader checks the values it reads with `load.zig`'s helpers and `check.zig`'s rules, so
//! a stored value core would refuse is `error.StoredRowInvalid`, as it is for any loader.

const std = @import("std");
const assert = std.debug.assert;
const pg = @import("pg");
const core = @import("core");
const check = @import("check.zig");
const load = @import("load.zig");
const finish = @import("connect.zig").finish;

const limits = core.limits;
const state = core.state;
const token = core.token;
const Timestamp = core.time.Timestamp;

/// The rows of a query, read one at a time. `read` turns a row into `Row`.
pub fn Rows(comptime Row: type, comptime read: fn (pg.Row) anyerror!Row) type {
    return struct {
        result: *pg.Result,
        rows_max: u32,
        rows_count: u32 = 0,

        const Self = @This();

        /// The next row, whose text is valid until the next call, or null after the last.
        pub fn next(rows: *Self) !?Row {
            const row = (try rows.result.next()) orelse return null;
            if (rows.rows_count == rows.rows_max) return error.TooManyRows;
            rows.rows_count += 1;
            return try read(row);
        }

        /// Ends the query, reading any rows left.
        pub fn deinit(rows: *Self) void {
            finish(rows.result);
        }
    };
}

// `wedding report`.

/// One round's counts. The answers count listed guests, so `yes`, `no` and `pending` add up to
/// `listed`. Plus-ones are counted apart, and `attending` is the listed guests who said yes
/// and every plus-one, whose dietary needs the last three count.
pub const RoundCounts = struct {
    name: []const u8,
    round: state.Round,
    parties: u32,
    listed: u32,
    /// Listed guests with an email: they set up their invitation, or a party-mate added it.
    set_up: u32,
    yes: u32,
    no: u32,
    pending: u32,
    plus_ones: u32,
    plus_ones_allowed: u32,
    attending: u32,
    no_dietary_need: u32,
    gluten_free: u32,
    vegetarian: u32,
};

// A plus-one is always a yes, so `rsvp = 'yes'` is every person attending.
const round_counts_sql = std.fmt.comptimePrint(
    \\select r.name, r.opens_at, r.rsvp_closes_at,
    \\  (select count(*) from parties where round_id = r.id),
    \\  count(g.id) filter (where not g.is_plus_one),
    \\  count(g.id) filter (where not g.is_plus_one and g.email is not null),
    \\  count(g.id) filter (where not g.is_plus_one and g.rsvp = 'yes'),
    \\  count(g.id) filter (where not g.is_plus_one and g.rsvp = 'no'),
    \\  count(g.id) filter (where not g.is_plus_one and g.rsvp = 'pending'),
    \\  count(g.id) filter (where g.is_plus_one),
    \\  (select coalesce(sum(max_plus_ones), 0) from parties where round_id = r.id),
    \\  count(g.id) filter (where g.rsvp = 'yes'),
    \\  count(g.id) filter (where g.rsvp = 'yes' and g.dietary = 'none'),
    \\  count(g.id) filter (where g.rsvp = 'yes' and g.dietary = 'gluten_free'),
    \\  count(g.id) filter (where g.rsvp = 'yes' and g.dietary = 'vegetarian'),
    \\  r.id
    \\from invite_rounds r
    \\left join parties p on p.round_id = r.id
    \\left join guests g on g.party_id = p.id
    \\group by r.id
    \\order by r.id
    \\limit {d}
, .{limits.rounds_max + 1});

pub const RoundCountRows = Rows(RoundCounts, readRoundCounts);

/// Every round's counts, in the order the rounds were created.
pub fn roundCounts(conn: *pg.Conn) !RoundCountRows {
    return .{ .result = try conn.query(round_counts_sql, .{}), .rows_max = limits.rounds_max };
}

fn readRoundCounts(row: pg.Row) !RoundCounts {
    var counts: [12]u32 = undefined;
    for (&counts, 3..) |*value, column| value.* = try count(row, column);
    const at = try load.rowAt(row, 15, "invite_rounds");
    const result: RoundCounts = .{
        .name = try text(row, 0, check.isLabel, at, "name"),
        .round = try round(row, 1, 15),
        .parties = counts[0],
        .listed = counts[1],
        .set_up = counts[2],
        .yes = counts[3],
        .no = counts[4],
        .pending = counts[5],
        .plus_ones = counts[6],
        .plus_ones_allowed = counts[7],
        .attending = counts[8],
        .no_dietary_need = counts[9],
        .gluten_free = counts[10],
        .vegetarian = counts[11],
    };
    // `rsvp` and `dietary` are never null, and the check on `is_plus_one` keeps every
    // plus-one a yes, so the counts add up.
    assert(result.yes + result.no + result.pending == result.listed);
    assert(result.attending == result.yes + result.plus_ones);
    assert(result.no_dietary_need + result.gluten_free + result.vegetarian == result.attending);
    return result;
}

// `wedding parties`, and `wedding export`, which writes the same rows.

/// One guest, with their party and round. A party's rows come together, its listed members
/// first and then its plus-ones, each in the order they were added.
pub const GuestRow = struct {
    round_name: []const u8,
    party_id: state.PartyId,
    party_label: []const u8,
    max_plus_ones: u8,
    message: []const u8,
    name: []const u8,
    is_plus_one: bool,
    /// Null for a plus-one.
    invited_by: ?state.Inviter,
    phone: ?[]const u8,
    email: ?[]const u8,
    email_verified_at: ?Timestamp,
    invite_sent_at: ?Timestamp,
    rsvp: state.Rsvp,
    dietary: state.Dietary,
};

const guest_rows_sql = std.fmt.comptimePrint(
    \\select r.name, p.id, p.label, p.max_plus_ones, p.message, g.name, g.is_plus_one,
    \\  g.invited_by, g.phone, g.email, g.email_verified_at, g.invite_sent_at, g.rsvp, g.dietary,
    \\  r.id, g.id
    \\from guests g
    \\join parties p on p.id = g.party_id
    \\join invite_rounds r on r.id = p.round_id
    \\where $1::text is null or r.name = $1
    \\order by r.id, p.label, p.id, g.is_plus_one, g.id
    \\limit {d}
, .{limits.guests_max + 1});

pub const GuestRows = Rows(GuestRow, readGuestRow);

/// Every guest, by round and then party label, or only the guests of the round named
/// `round_name` when it is given.
pub fn guestRows(conn: *pg.Conn, round_name: ?[]const u8) !GuestRows {
    if (round_name) |found| check.assertLabel(found);
    const result = try conn.query(guest_rows_sql, .{round_name});
    return .{ .result = result, .rows_max = limits.guests_max };
}

fn readGuestRow(row: pg.Row) !GuestRow {
    const max_plus_ones = try row.get(i32, 3);
    // `parties_max_plus_ones_check` holds it between 0 and `limits.plus_ones_max`.
    check.assertMaxPlusOnes(max_plus_ones);
    const party_id = try id(state.PartyId, row, 1, "parties");
    const round_at = try load.rowAt(row, 14, "invite_rounds");
    const party_at: At = .{ .table = "parties", .id = key(party_id) };
    const guest_at = try load.rowAt(row, 15, "guests");
    const result: GuestRow = .{
        .round_name = try text(row, 0, check.isLabel, round_at, "name"),
        .party_id = party_id,
        .party_label = try text(row, 2, check.isLabel, party_at, "label"),
        .max_plus_ones = @intCast(max_plus_ones),
        .message = try text(row, 4, check.isMessage, party_at, "message"),
        .name = try text(row, 5, check.isName, guest_at, "name"),
        .is_plus_one = try row.get(bool, 6),
        .invited_by = try row.get(?state.Inviter, 7),
        .phone = try optionalPhone(row, 8),
        .email = try optionalEmail(row, 9, guest_at),
        .email_verified_at = try optionalTimestamp(row, 10, guest_at, "email_verified_at"),
        .invite_sent_at = try optionalTimestamp(row, 11, guest_at, "invite_sent_at"),
        .rsvp = try row.get(state.Rsvp, 12),
        .dietary = try row.get(state.Dietary, 13),
    };
    if (result.email_verified_at != null and result.email == null) {
        return brokenRule(guest_at, verified_without_email);
    }
    // The check on `is_plus_one` keeps a listed guest with an inviter and a plus-one without.
    assert(result.is_plus_one == (result.invited_by == null));
    return result;
}

const round_parties_sql = "select count(*) from parties where round_id = $1";

/// How many parties are in the round with `round_id`.
pub fn roundPartiesCount(conn: *pg.Conn, round_id: state.RoundId) !u32 {
    var found = (try conn.row(round_parties_sql, .{@backingInt(round_id)})).?;
    errdefer finish(found.result);
    const result = try count(found.row, 0);
    try found.deinit();
    return result;
}

const round_exists_sql = "select 1 from invite_rounds where name = $1";

/// Whether a round is named `round_name`.
pub fn roundExists(conn: *pg.Conn, round_name: []const u8) !bool {
    check.assertLabel(round_name);
    var found = (try conn.row(round_exists_sql, .{round_name})) orelse return false;
    try found.deinit();
    return true;
}

/// Party labels or round names, for a refusal's suggestions.
pub const LabelKind = enum { party, round };

// Each row names its table, for `readLabel`.
const party_labels_sql = std.fmt.comptimePrint(
    "select label, id, 'parties' from parties order by label limit {d}",
    .{limits.parties_max + 1},
);
const round_names_sql = std.fmt.comptimePrint(
    "select name, id, 'invite_rounds' from invite_rounds order by id limit {d}",
    .{limits.rounds_max + 1},
);

pub const LabelRows = Rows([]const u8, readLabel);

/// Every party's label, by label, or every round's name, in the order they were created.
pub fn labels(conn: *pg.Conn, kind: LabelKind) !LabelRows {
    return switch (kind) {
        .party => .{
            .result = try conn.query(party_labels_sql, .{}),
            .rows_max = limits.parties_max,
        },
        .round => .{
            .result = try conn.query(round_names_sql, .{}),
            .rows_max = limits.rounds_max,
        },
    };
}

fn readLabel(row: pg.Row) ![]const u8 {
    const is_party = std.mem.eql(u8, try row.get([]const u8, 2), "parties");
    const table = if (is_party) "parties" else "invite_rounds";
    const at = try load.rowAt(row, 1, table);
    return try text(row, 0, check.isLabel, at, if (is_party) "label" else "name");
}

// `wedding unclaimed`.

/// A listed guest, for `operator.awaitsNudge`, with what the operator nudges them by.
pub const UnclaimedRow = struct {
    round_name: []const u8,
    party_label: []const u8,
    name: []const u8,
    phone: ?[]const u8,
    guest: core.operator.UnclaimedGuest,
};

const unclaimed_rows_sql = std.fmt.comptimePrint(
    \\select r.name, p.label, g.name, g.phone, r.opens_at, r.rsvp_closes_at, g.invited_by,
    \\  g.invite_sent_at is not null, g.email is not null, r.id, p.id, g.id
    \\from guests g
    \\join parties p on p.id = g.party_id
    \\join invite_rounds r on r.id = p.round_id
    \\where not g.is_plus_one
    \\order by r.id, p.label, g.id
    \\limit {d}
, .{limits.listed_guests_max + 1});

pub const UnclaimedRows = Rows(UnclaimedRow, readUnclaimedRow);

/// Every listed guest, by round, party label and id.
pub fn unclaimedRows(conn: *pg.Conn) !UnclaimedRows {
    const result = try conn.query(unclaimed_rows_sql, .{});
    return .{ .result = result, .rows_max = limits.listed_guests_max };
}

fn readUnclaimedRow(row: pg.Row) !UnclaimedRow {
    const round_at = try load.rowAt(row, 9, "invite_rounds");
    const party_at = try load.rowAt(row, 10, "parties");
    const guest_at = try load.rowAt(row, 11, "guests");
    const phone = try optionalPhone(row, 3);
    return .{
        .round_name = try text(row, 0, check.isLabel, round_at, "name"),
        .party_label = try text(row, 1, check.isLabel, party_at, "label"),
        .name = try text(row, 2, check.isName, guest_at, "name"),
        .phone = phone,
        .guest = .{
            .round = try round(row, 4, 9),
            // The query reads listed guests only, whom the check on `is_plus_one` gives an
            // inviter.
            .invited_by = try row.get(state.Inviter, 6),
            .has_phone = phone != null,
            .invite_sent = try row.get(bool, 7),
            .has_email = try row.get(bool, 8),
        },
    };
}

// `wedding link` and `wedding send-invites`.

/// What a text to a guest needs: their name, number and link.
pub const Recipient = struct {
    name: []const u8,
    phone: ?core.phone.Phone,
    invite_token: ?token.InviteToken,
};

const recipient_sql =
    \\select name, phone, invite_token from guests where id = $1 and not is_plus_one
;

/// The listed guest with `guest_id`. Their name is copied into `name_buffer`.
pub fn recipient(
    conn: *pg.Conn,
    guest_id: state.GuestId,
    name_buffer: *[limits.name_bytes_max]u8,
) !?Recipient {
    var found = (try conn.row(recipient_sql, .{@backingInt(guest_id)})) orelse return null;
    errdefer finish(found.result);
    const at: At = .{ .table = "guests", .id = key(guest_id) };
    const name = try text(found.row, 0, check.isName, at, "name");
    @memcpy(name_buffer[0..name.len], name);
    const phone = try optionalPhone(found.row, 1);
    const invite_token = try found.get(?[]const u8, 2);
    // `guests_invite_token_check` stores only what `token.inviteToken` writes.
    if (invite_token) |stored| check.assertInviteToken(stored);
    const result: Recipient = .{
        .name = name_buffer[0..name.len],
        .phone = if (phone) |stored| core.phone.normalize(stored).? else null,
        .invite_token = if (invite_token) |stored| token.parseInviteToken(stored).? else null,
    };
    try found.deinit();
    return result;
}

const round_guest_ids_sql = std.fmt.comptimePrint(
    \\select g.id
    \\from guests g
    \\join parties p on p.id = g.party_id
    \\join invite_rounds r on r.id = p.round_id
    \\where r.name = $1
    \\order by g.id
    \\limit {d}
, .{limits.guests_max + 1});

/// The ids of every guest in the round named `round_name`, plus-ones included, in id order,
/// in `ids`.
pub fn roundGuestIds(
    conn: *pg.Conn,
    round_name: []const u8,
    ids: *[limits.guests_max]state.GuestId,
) ![]const state.GuestId {
    check.assertLabel(round_name);
    var result = try conn.query(round_guest_ids_sql, .{round_name});
    defer finish(result);
    var ids_count: usize = 0;
    while (try result.next()) |row| : (ids_count += 1) {
        if (ids_count == ids.len) return error.TooManyRows;
        ids[ids_count] = try id(state.GuestId, row, 0, "guests");
    }
    return ids[0..ids_count];
}

// `wedding outbox`.

/// An unsent row, for `outbox.status`, with what the operator reads to look into it. Its
/// bodies, which may hold a code, are left out.
pub const OutboxRow = struct {
    row: core.outbox.Row,
    to_email: []const u8,
    last_error: []const u8,
};

const unsent_rows_sql = std.fmt.comptimePrint(
    \\select id, kind, attempts, created_at, to_email, last_error,
    \\  exists (select 1 from guests g where g.email = o.to_email)
    \\from email_outbox o
    \\where sent_at is null
    \\order by id
    \\limit {d}
, .{limits.outbox_report_rows_max});

pub const OutboxRows = Rows(OutboxRow, readOutboxRow);

/// The oldest `limits.outbox_report_rows_max` unsent rows. `unsentCount` says how many there
/// are in all, so this list is the first part of them, not every one.
pub fn unsentRows(conn: *pg.Conn) !OutboxRows {
    const result = try conn.query(unsent_rows_sql, .{});
    return .{ .result = result, .rows_max = limits.outbox_report_rows_max };
}

fn readOutboxRow(row: pg.Row) !OutboxRow {
    const outbox_id = try id(state.OutboxId, row, 0, "email_outbox");
    const at: At = .{ .table = "email_outbox", .id = key(outbox_id) };
    // The command prints it, so a hand edit may not put a terminal's escape in it.
    const last_error = try text(row, 5, core.outbox.isLastError, at, "last_error");
    return .{
        .row = .{
            .id = outbox_id,
            .kind = try row.get(state.EmailKind, 1),
            .attempts = try load.attempts(row, 2, at),
            .sent = false,
            .created_at = try load.timestamp(row, 3, at, "created_at"),
            .address_held = try row.get(bool, 6),
            .set_aside = core.outbox.isSetAside(last_error),
            .provider_failure = core.outbox.providerFailureIn(last_error),
        },
        .to_email = try text(row, 4, check.isEmail, at, "to_email"),
        .last_error = last_error,
    };
}

/// How many rows are unsent.
pub fn unsentCount(conn: *pg.Conn) !u32 {
    const sql = "select count(*) from email_outbox where sent_at is null";
    var found = (try conn.row(sql, .{})).?;
    errdefer finish(found.result);
    const result = try count(found.row, 0);
    try found.deinit();
    return result;
}

// `wedding unlink-email`.

/// A listed member of a party, for `operator.unlinkFollowUp`.
pub const MateRow = struct {
    name: []const u8,
    email: ?[]const u8,
    mate: core.operator.PartyMate,
};

const mate_rows_sql = std.fmt.comptimePrint(
    \\select name, email, email_verified_at, id, party_id, count(*) over ()
    \\from guests
    \\where party_id = (select party_id from guests where id = $1)
    \\  and id <> $1 and not is_plus_one
    \\order by id
    \\limit {d}
, .{limits.party_members_max});

pub const MateRows = Rows(MateRow, readMateRow);

/// The other listed members of the party of the guest with `guest_id`.
pub fn mateRows(conn: *pg.Conn, guest_id: state.GuestId) !MateRows {
    const result = try conn.query(mate_rows_sql, .{@backingInt(guest_id)});
    return .{ .result = result, .rows_max = limits.party_members_max - 1 };
}

fn readMateRow(row: pg.Row) !MateRow {
    // Counted before the limit, so a party past it is named as `load.party` names it, on the
    // first row, before `Rows` could stop at the limit.
    const party_at = try load.rowAt(row, 4, "parties");
    if (try load.count(row, 5) > limits.party_members_max - 1) {
        return brokenRule(party_at, "more listed guests than a party holds");
    }
    const at = try load.rowAt(row, 3, "guests");
    const email = try optionalEmail(row, 1, at);
    const verified_at = try optionalTimestamp(row, 2, at, "email_verified_at");
    if (verified_at != null and email == null) return brokenRule(at, verified_without_email);
    return .{
        .name = try text(row, 0, check.isName, at, "name"),
        .email = email,
        .mate = .{ .has_email = email != null, .email_verified_at = verified_at },
    };
}

const first_session_sql =
    "select id, created_at from sessions where guest_id = $1 order by created_at, id limit 1";

/// When the guest's first session was created, revoked or not, or null when they had none.
pub fn firstSession(conn: *pg.Conn, guest_id: state.GuestId) !?Timestamp {
    var found = (try conn.row(first_session_sql, .{@backingInt(guest_id)})) orelse return null;
    errdefer finish(found.result);
    const at = try load.rowAt(found.row, 0, "sessions");
    const result = try load.timestamp(found.row, 1, at, "created_at");
    try found.deinit();
    return result;
}

// `wedding query`.

/// Bytes of the statement `query` runs: the operator's SQL and the wrapper around it.
pub const query_statement_bytes_max = limits.query_sql_bytes_max + 128;

/// Why `query` refused the operator's SQL before running it.
pub const QueryProblem = enum { empty, too_long };

/// The operator's SQL inside a query that turns each row into one JSON object:
/// `select row_to_json(q)::text from (<sql>) q limit <rows_max + 1>`, with each part on its
/// own line, so a `--` comment in the SQL ends at its line. Only a query expression parses
/// there: a statement that is not a `select`, `values`, `table` or a `with` of selects, more
/// than one statement, and anything that closes the parenthesis early to add another clause
/// is a syntax error or stays one query. A trailing `;` and white space are dropped, since a
/// statement typed by hand often ends with one.
pub fn wrapQuery(
    sql: []const u8,
    buffer: *[query_statement_bytes_max]u8,
) union(enum) { statement: []const u8, refused: QueryProblem } {
    const trimmed = std.mem.trimEnd(u8, std.mem.trimEnd(u8, sql, " \t\r\n"), ";");
    if (std.mem.trim(u8, trimmed, " \t\r\n").len == 0) return .{ .refused = .empty };
    if (trimmed.len > limits.query_sql_bytes_max) return .{ .refused = .too_long };
    var w: std.Io.Writer = .fixed(buffer);
    // The SQL is within `query_sql_bytes_max`, and the wrapper within the rest.
    w.print("select row_to_json(q)::text from (\n{s}\n) q\nlimit {d}", .{
        trimmed,
        limits.query_rows_max + 1,
    }) catch unreachable;
    return .{ .statement = w.buffered() };
}

/// Runs `statement`, from `wrapQuery`, after bounding how long it may run. The caller runs it
/// in a read-only transaction. The rows are each a JSON object as text.
pub fn query(conn: *pg.Conn, statement: []const u8) !Rows([]const u8, readJson) {
    const timeout = std.fmt.comptimePrint(
        "set local statement_timeout = {d}",
        .{limits.query_statement_timeout_ms_max},
    );
    _ = try conn.exec(timeout, .{});
    const result = try conn.query(statement, .{});
    return .{ .result = result, .rows_max = limits.query_rows_max };
}

fn readJson(row: pg.Row) ![]const u8 {
    return row.get([]const u8, 0);
}

// Values, read by column, as `load.zig` reads them.

const At = load.At;
const broken = load.broken;
const brokenRule = load.brokenRule;
const verified_without_email = load.verified_without_email;
const id = load.id;
const optionalTimestamp = load.optionalTimestamp;
const round = load.round;
const count = load.count;
const key = load.key;

/// Text of `column` that `isValid` accepts, or `error.StoredRowInvalid` naming it.
fn text(
    row: pg.Row,
    column: usize,
    comptime isValid: fn ([]const u8) bool,
    at: At,
    column_name: []const u8,
) ![]const u8 {
    const found = try row.get([]const u8, column);
    if (!isValid(found)) return broken(at, column_name);
    return found;
}

fn optionalEmail(row: pg.Row, column: usize, at: At) !?[]const u8 {
    const found = (try row.get(?[]const u8, column)) orelse return null;
    if (!check.isEmail(found)) return broken(at, "email");
    return found;
}

fn optionalPhone(row: pg.Row, column: usize) !?[]const u8 {
    const found = (try row.get(?[]const u8, column)) orelse return null;
    // `guests_phone_check` stores only what `phone.normalize` returns.
    check.assertPhone(found);
    return found;
}
