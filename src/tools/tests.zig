//! The operator commands' database tests: each command runs as `wedding` runs it, from its
//! arguments, against a database of the test's own on the `wedding dev-db` cluster, made by
//! the `db` tests' `TestDb`, with what it prints caught in memory. They run under
//! `zig build test-db`, as the `tools-db` binary. `send-invites` gets a stub in place of
//! Messages and a pause that does not wait.
//!
//! A test of something that must change nothing compares a hash of every row of every table,
//! tokens included, before and after it.

const std = @import("std");
const assert = std.debug.assert;
const pg = @import("pg");
const core = @import("core");
const db = @import("db");
const main = @import("main.zig");
const env = @import("env.zig");
const changes = @import("changes.zig");
const reports = @import("reports.zig");
const import_list = @import("import.zig");
const send_invites = @import("send_invites.zig");

const limits = core.limits;
const Timestamp = core.time.Timestamp;
const TestDb = db.testing.TestDb;
const countRows = db.testing.countRows;

const gpa = std.testing.allocator;
const sample = "sample/guests.csv";

const Command = *const fn (context: env.Context, args: []const []const u8) anyerror!bool;

/// A test database with `wedding`'s memory, its environment pointing `DATABASE_URL` at that
/// database, and a connection of the test's own for setting rows up and reading them back.
const Harness = struct {
    test_db: *TestDb,
    conn: pg.Conn,
    environ: std.process.Environ.Map,
    memory: main.Memory,
    out: std.Io.Writer.Allocating,
    err: std.Io.Writer.Allocating,
    in: std.Io.Reader,
    now: Timestamp,

    fn create() !*Harness {
        const harness = try gpa.create(Harness);
        errdefer gpa.destroy(harness);
        harness.test_db = try TestDb.create(.{ .migrated = true });
        errdefer harness.test_db.destroy();
        harness.conn = try harness.test_db.open();
        errdefer harness.conn.deinit();
        harness.environ = try std.testing.environ.createMap(gpa);
        errdefer harness.environ.deinit();
        try db.testing.pointAt(&harness.environ, harness.test_db.name());
        try harness.memory.init(gpa);
        errdefer harness.memory.deinit(gpa);
        harness.out = .init(gpa);
        harness.err = .init(gpa);
        harness.in = .fixed("");
        harness.now = .fromMicroseconds(
            std.Io.Timestamp.now(std.testing.io, .real).toMicroseconds(),
        );
        return harness;
    }

    fn destroy(harness: *Harness) void {
        harness.err.deinit();
        harness.out.deinit();
        harness.memory.deinit(gpa);
        harness.environ.deinit();
        harness.conn.deinit();
        harness.test_db.destroy();
        gpa.destroy(harness);
    }

    /// What a command is handed, with its output emptied.
    fn context(harness: *Harness) env.Context {
        harness.out.clearRetainingCapacity();
        harness.err.clearRetainingCapacity();
        return .{
            .io = std.testing.io,
            .gpa = gpa,
            .scratch = harness.memory.freshScratch(),
            .environ_map = &harness.environ,
            .out = &harness.out.writer,
            .err = &harness.err.writer,
            .in = &harness.in,
            .buffers = &harness.memory.buffers,
            .now = harness.now,
        };
    }

    /// Runs `wedding <command> <args>`, and returns whether it succeeded.
    fn run(harness: *Harness, command: Command, args: []const []const u8) !bool {
        return command(harness.context(), args);
    }

    /// Runs a command that must succeed, and returns what it printed.
    fn expectRun(harness: *Harness, command: Command, args: []const []const u8) ![]const u8 {
        if (!try harness.run(command, args)) {
            const printed = .{ args[0], harness.out.written(), harness.err.written() };
            std.debug.print("{s} failed:\n{s}{s}", printed);
            return error.TestUnexpectedResult;
        }
        return harness.out.written();
    }

    fn exec(harness: *Harness, sql: []const u8, args: anytype) !void {
        _ = try harness.conn.exec(sql, args);
    }

    fn count(harness: *Harness, sql: []const u8) !i64 {
        return countRows(&harness.conn, sql);
    }

    /// A hash of every row of every table.
    fn hash(harness: *Harness) ![32]u8 {
        var tables = (try harness.conn.row(tables_sql, .{})).?;
        const names = try tables.get([]const u8, 0);
        try std.testing.expectEqualStrings(hashed_tables, names);
        try tables.deinit();
        var found = (try harness.conn.row(hash_sql, .{})).?;
        var result: [32]u8 = undefined;
        @memcpy(&result, try found.get([]const u8, 0));
        try found.deinit();
        return result;
    }

    /// The guest list imported, and round 1 opened at the start of today, as `wedding dev-db`
    /// seeds a database.
    fn seed(harness: *Harness) !void {
        _ = try harness.expectRun(import_list.run, &.{ "dev", sample, "--apply" });
        var buffer: [16]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buffer);
        try core.time.writeDate(&w, core.time.eventDate(harness.now));
        const args = .{ "dev", "Round 1", "--open", w.buffered(), "--apply" };
        _ = try harness.expectRun(changes.round, &args);
    }
};

/// Every table the migrations make. `hash` fails when the database has another, so a table
/// added later cannot be left out of the hash.
const hashed_tables = "email_outbox,guests,invite_rounds,login_codes,parties,schema_migrations," ++
    "sessions";
const tables_sql =
    \\select string_agg(tablename, ',' order by tablename) from pg_tables
    \\where schemaname = 'public'
;
const hash_sql =
    \\select md5(coalesce(string_agg(t, '|' order by t), '')) from (
    \\  select 'r' || r::text as t from invite_rounds r
    \\  union all select 'p' || p::text from parties p
    \\  union all select 'g' || g::text from guests g
    \\  union all select 's' || s::text from sessions s
    \\  union all select 'c' || c::text from login_codes c
    \\  union all select 'o' || o::text from email_outbox o
    \\  union all select 'm' || m::text from schema_migrations m
    \\) rows
;

fn expectContains(haystack: []const u8, needle: []const u8) !void {
    if (std.mem.find(u8, haystack, needle) != null) return;
    std.debug.print("expected to find:\n{s}\nin:\n{s}\n", .{ needle, haystack });
    return error.TestUnexpectedResult;
}

// The import.

test "importing sample/guests.csv twice changes nothing the second time, tokens included" {
    const harness = try Harness.create();
    defer harness.destroy();
    const empty = try harness.hash();
    const first = try harness.expectRun(import_list.run, &.{ "dev", sample, "--apply" });
    try expectContains(first, "Changed:\n  - create round Round 1, not opened (1 row)\n");
    try std.testing.expectEqual(9, try harness.count("select count(*) from guests"));
    // Every guest with a phone has a link, and only they do.
    try std.testing.expectEqual(6, try harness.count(
        "select count(*) from guests where invite_token is not null",
    ));
    try std.testing.expectEqual(0, try harness.count(
        "select count(*) from guests where (invite_token is null) <> (phone is null)",
    ));
    const imported = try harness.hash();
    try std.testing.expect(!std.mem.eql(u8, &empty, &imported));

    const second = try harness.expectRun(import_list.run, &.{ "dev", sample, "--apply" });
    try expectContains(second, "Nothing to change.\n");
    try std.testing.expectEqualStrings(&imported, &(try harness.hash()));
}

/// Writes `text` to a file of the test's own, and returns its path from the repository.
fn writeList(tmp: *std.testing.TmpDir, buffer: []u8, text: []const u8) ![]const u8 {
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "list.csv", .data = text });
    return std.fmt.bufPrint(buffer, ".zig-cache/tmp/{s}/list.csv", .{tmp.sub_path});
}

test "a re-import respells a name, warns of what changed or is gone, and keeps links" {
    const harness = try Harness.create();
    defer harness.destroy();
    try harness.seed();
    _ = try harness.expectRun(changes.plusOne, &.{
        "dev", "Rivera household", "add", "Alex Kim", "--apply",
    });
    try harness.exec("update guests set invite_sent_at = now() where name = 'Ana Rivera'", .{});
    const tokens_sql = "select string_agg(invite_token, ',' order by id) from guests";
    var before = (try harness.conn.row(tokens_sql, .{})).?;
    var tokens_buffer: [256]u8 = undefined;
    const tokens_before = try std.fmt.bufPrint(&tokens_buffer, "{s}", .{
        try before.get([]const u8, 0),
    });
    try before.deinit();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [128]u8 = undefined;
    // Ana is respelled and has a new number; Dana Brooks's party and Mia's row are gone.
    const path = try writeList(&tmp, &path_buffer,
        \\round,party,name,phone,invited_by,plus_ones
        \\Round 1,Rivera household,ANA RIVERA,(212) 555-0199,bride,1
        \\Round 1,Rivera household,Luis Rivera,212-555-0102,bride,
        \\Round 1,Patel and Chen,Priya Patel,212.555.0103,groom,
        \\Round 1,Patel and Chen,Wei Chen,+1 212 555 0104,groom,
        \\Round 1,Park grandparents,June Park,,groom,
        \\Round 1,Park grandparents,Henry Park,,groom,
        \\Round 2,Sam Okafor,Sam Okafor,212-555-0105,groom,1
        \\
    );
    const output = try harness.expectRun(import_list.run, &.{ "dev", path, "--apply" });
    try expectContains(output, "Warning: Ana Rivera in Rivera household was texted at their " ++
        "old number; run wedding reset-invite for them to text the new one\n");
    try expectContains(output, "Warning: Dana Brooks is in the database and not in the file");
    try expectContains(output, "Warning: Mia Rivera in Rivera household is in the database " ++
        "and not in the file");
    try expectContains(output, "  - spell Ana Rivera (guest 1) as ANA RIVERA (1 row)\n");
    try expectContains(output, "  - set Ana Rivera (guest 1)'s phone to +12125550199 (1 row)\n");
    try std.testing.expectEqual(10, try harness.count("select count(*) from guests"));
    try std.testing.expectEqual(1, try harness.count(
        "select count(*) from guests where is_plus_one and name = 'Alex Kim'",
    ));
    var after = (try harness.conn.row(tokens_sql, .{})).?;
    // The plus-one has no token, so the list of tokens is the listed guests'.
    try std.testing.expectEqualStrings(tokens_before, try after.get([]const u8, 0));
    try after.deinit();
}

test "an import that moves a guest to another party warns that their phone would be texted twice" {
    const harness = try Harness.create();
    defer harness.destroy();
    try harness.seed();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [128]u8 = undefined;
    // Wei Chen moves to a party of his own, and Dana Brooks's row is given Sam's number.
    const path = try writeList(&tmp, &path_buffer,
        \\round,party,name,phone,invited_by,plus_ones
        \\Round 1,Rivera household,Ana Rivera,(212) 555-0101,bride,1
        \\Round 1,Rivera household,Luis Rivera,212-555-0102,bride,
        \\Round 1,Rivera household,Mia Rivera,,bride,
        \\Round 1,Patel and Chen,Priya Patel,212.555.0103,groom,
        \\Round 1,Wei Chen,Wei Chen,+1 212 555 0104,groom,
        \\Round 1,Park grandparents,June Park,,groom,
        \\Round 1,Park grandparents,Henry Park,,groom,
        \\Round 2,Sam Okafor,Sam Okafor,212-555-0105,groom,1
        \\Round 2,Dana Brooks,Dana Brooks,212-555-0105,bride,
        \\
    );
    const output = try harness.expectRun(import_list.run, &.{ "dev", path });
    try expectContains(output, "Warning: Wei Chen in Patel and Chen is in the database and " ++
        "not in the file; nothing removes them, and Wei Chen in Wei Chen has their phone " ++
        "number, so wedding send-invites would text it twice, with two links\n");
    try expectContains(output, "Warning: Dana Brooks in Dana Brooks has the phone number of " ++
        "Sam Okafor in Sam Okafor, so wedding send-invites would text it twice, with two links\n");
}

test "a list with a bad row is refused whole, naming its line, and changes nothing" {
    const harness = try Harness.create();
    defer harness.destroy();
    try harness.seed();
    const before = try harness.hash();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [128]u8 = undefined;
    const path = try writeList(&tmp, &path_buffer,
        \\round,party,name,phone,invited_by,plus_ones
        \\Round 3,New party,Kai New,212-555-0107,bride,
        \\Round 3,New party,Lee New,12345,groom,
        \\Round 3,New party,Max New,212-555-0108,groom,9
        \\
    );
    try std.testing.expect(!try harness.run(import_list.run, &.{ "dev", path, "--apply" }));
    try expectContains(harness.err.written(), ":3: phone: not a US phone number\n");
    try expectContains(harness.err.written(), ":4: plus_ones: must be empty or a whole " ++
        "number from 0 to 8\n");
    try expectContains(harness.err.written(), "the file is refused; nothing changed\n");
    try std.testing.expectEqualStrings(&before, &(try harness.hash()));
}

// Every guest's state a report can show, set by hand on top of the seed: answers, dietary
// needs, emails confirmed and not, texts sent, a plus-one, a message, sessions and outbox rows.

/// When the seeded texts went out: 2027-01-10 at 11:00 in the event's zone.
const texted_at: Timestamp = .fromMicroseconds(1_799_593_200 * std.time.us_per_s);
/// Ana's first session, an hour before Mia confirmed her email, and two hours before Ana's
/// second session.
const first_session_at: Timestamp = .fromMicroseconds(1_799_600_400 * std.time.us_per_s);

fn seedAnswers(harness: *Harness) !void {
    try harness.seed();
    _ = try harness.expectRun(changes.plusOne, &.{
        "dev", "Rivera household", "add", "Alex Kim", "--dietary", "vegetarian", "--apply",
    });
    const at = texted_at.microseconds();
    try harness.exec(
        \\update guests set email = 'ana@example.com', email_verified_at = $1, rsvp = 'yes',
        \\  dietary = 'gluten_free', invite_sent_at = $1
        \\where name = 'Ana Rivera'
    , .{at});
    try harness.exec(
        \\update guests set email = 'luis@example.com', rsvp = 'no', invite_sent_at = $1
        \\where name = 'Luis Rivera'
    , .{at});
    try harness.exec(
        "update guests set rsvp = 'yes', invite_sent_at = $1 where name = 'Priya Patel'",
        .{at},
    );
    try harness.exec(
        "update guests set invite_sent_at = $1 where name in ('Wei Chen', 'Sam Okafor')",
        .{at},
    );
    try harness.exec(
        \\update parties set message = E'=SUM(A1), "all" of us\n=second line'
        \\where label = 'Patel and Chen'
    , .{});
}

test "each report prints what a hand-seeded database holds" {
    const harness = try Harness.create();
    defer harness.destroy();
    try seedAnswers(harness);

    // Round 1: 7 listed; Ana and Luis have an email; Ana and Priya said yes, Luis no; Alex is
    // Ana's party's one plus-one. Attending: Ana (gluten-free), Priya (none), Alex
    // (vegetarian). Round 2 has not opened.
    try std.testing.expectEqualStrings(
        \\Round 1: open
        \\  3 parties, 7 listed guests, 2 set up their invitation
        \\  listed guests: 2 yes, 1 no, 4 pending
        \\  plus-ones: 1 added of 1 allowed
        \\  attending: 3 (2 listed yes, 1 plus-ones)
        \\  dietary needs of those attending: 1 none, 1 gluten-free, 1 vegetarian
        \\Round 2: not opened
        \\  2 parties, 2 listed guests, 0 set up their invitation
        \\  listed guests: 0 yes, 0 no, 2 pending
        \\  plus-ones: 0 added of 1 allowed
        \\  attending: 0 (0 listed yes, 0 plus-ones)
        \\  dietary needs of those attending: 0 none, 0 gluten-free, 0 vegetarian
        \\All rounds:
        \\  5 parties, 9 listed guests, 2 set up their invitation
        \\  listed guests: 2 yes, 1 no, 6 pending
        \\  plus-ones: 1 added of 2 allowed
        \\  attending: 3 (2 listed yes, 1 plus-ones)
        \\  dietary needs of those attending: 1 none, 1 gluten-free, 1 vegetarian
        \\
    , try harness.expectRun(reports.report, &.{"dev"}));

    try std.testing.expectEqualStrings(
        \\Park grandparents (Round 1), allowed 0 plus-ones
        \\  no message
        \\  - June Park: pending, no dietary need, no email
        \\  - Henry Park: pending, no dietary need, no email
        \\Patel and Chen (Round 1), allowed 0 plus-ones
        \\  message:
        \\    =SUM(A1), "all" of us
        \\    =second line
        \\  - Priya Patel: yes, no dietary need, no email
        \\  - Wei Chen: pending, no dietary need, no email
        \\Rivera household (Round 1), allowed 1 plus-one
        \\  no message
        \\  - Ana Rivera: yes, gluten-free, ana@example.com (confirmed)
        \\  - Luis Rivera: no, no dietary need, luis@example.com (unconfirmed)
        \\  - Mia Rivera: pending, no dietary need, no email
        \\  - Alex Kim (plus-one): yes, vegetarian
        \\
    , try harness.expectRun(reports.parties, &.{ "dev", "--round", "Round 1" }));
    const all_parties = try harness.expectRun(reports.parties, &.{"dev"});
    try expectContains(all_parties, "Sam Okafor (Round 2), allowed 1 plus-one\n  no message\n" ++
        "  - Sam Okafor: pending, no dietary need, no email\n");

    // Texted, with a phone and no email, in an open round: Priya and Wei. Sam's round has
    // not opened, and Ana and Luis have an email.
    try std.testing.expectEqualStrings(
        \\Round 1, Patel and Chen: Priya Patel, +12125550103, the groom's guest
        \\Round 1, Patel and Chen: Wei Chen, +12125550104, the groom's guest
        \\2 texted and not set up.
        \\
    , try harness.expectRun(reports.unclaimed, &.{"dev"}));
    try std.testing.expectEqualStrings(
        "0 texted and not set up.\n",
        try harness.expectRun(reports.unclaimed, &.{ "dev", "--invited-by", "bride" }),
    );

    var token_row = (try harness.conn.row(
        "select invite_token from guests where name = 'Luis Rivera'",
        .{},
    )).?;
    var link_buffer: [64]u8 = undefined;
    const link = try std.fmt.bufPrint(&link_buffer, "http://localhost:8080/i/{s}\n", .{
        try token_row.get([]const u8, 0),
    });
    try token_row.deinit();
    try std.testing.expectEqualStrings(
        link,
        try harness.expectRun(reports.link, &.{ "dev", "Rivera household", "luis rivera" }),
    );
}

test "outbox counts today's sends and lists each unsent email with its status, set aside ones too" {
    const harness = try Harness.create();
    defer harness.destroy();
    // A row is sent only while a guest has its address; the rest show as set aside.
    try harness.exec("insert into invite_rounds (name) values ('Round 1')", .{});
    try harness.exec("insert into parties (label, round_id) values ('Party', 1)", .{});
    try harness.exec("insert into guests (party_id, name, invited_by, email) values " ++
        "(1, 'Fay', 'bride', 'failing@example.com'), " ++
        "(1, 'Wes', 'bride', 'waiting@example.com')", .{});
    const now = harness.now;
    const minute = std.time.us_per_min;
    const rows = [_]struct {
        kind: core.state.EmailKind,
        to: []const u8,
        created_at: Timestamp,
        sent: bool = false,
        attempts: i32 = 0,
        last_error: []const u8 = "",
    }{
        .{ .kind = .login_code, .to = "sent@example.com", .created_at = now, .sent = true },
        .{ .kind = .claim_confirmation, .to = "sent@example.com", .created_at = now, .sent = true },
        .{
            .kind = .claim_confirmation,
            .to = "failing@example.com",
            .created_at = now.plus(-120 * minute),
            .attempts = 2,
            .last_error = "Resend answered 500",
        },
        .{ .kind = .login_code, .to = "waiting@example.com", .created_at = now.plus(-minute) },
        // Past a code's 10-minute lifetime.
        .{ .kind = .login_code, .to = "stale@example.com", .created_at = now.plus(-30 * minute) },
        .{
            .kind = .claim_confirmation,
            .to = "failed@example.com",
            .created_at = now.plus(-180 * minute),
            .attempts = limits.outbox_attempts_max,
        },
        .{
            .kind = .claim_confirmation,
            .to = "failing@example.com",
            .created_at = now.plus(-240 * minute),
            .attempts = limits.outbox_attempts_max,
            .last_error = "set aside: a stored value breaks core's rules: body_text",
        },
        .{ .kind = .claim_confirmation, .to = "gone@example.com", .created_at = now.plus(-minute) },
        .{
            .kind = .claim_confirmation,
            .to = "waiting@example.com",
            .created_at = now.plus(-minute),
            .attempts = 1,
            .last_error = "account refused: resend 401 validation_error",
        },
        .{
            .kind = .claim_confirmation,
            .to = "failing@example.com",
            .created_at = now.plus(-minute),
            .last_error = "provider unavailable: resend 503",
        },
    };
    for (rows) |row| {
        const sent_at: ?i64 = if (row.sent) now.microseconds() else null;
        try harness.exec(
            \\insert into email_outbox (kind, to_email, subject, body_text, body_html,
            \\  created_at, sent_at, attempts, last_error)
            \\values ($1, $2, 's', 't', 'h', $3, $4, $5, $6)
        , .{
            row.kind,
            row.to,
            row.created_at.microseconds(),
            sent_at,
            row.attempts,
            row.last_error,
        });
    }
    var expected: std.Io.Writer.Allocating = .init(gpa);
    defer expected.deinit();
    const w = &expected.writer;
    try w.writeAll("Sent since 00:00 UTC, when the daily cap resets: 2, 1 of them " ++
        "confirmations.\nUnsent: 8.\n");
    const statuses = [_][]const u8{
        "failing after 2 attempts; last error: Resend answered 500",
        "waiting after 0 attempts",
        "expired after 0 attempts",
        "failed after 5 attempts",
        "set aside: a stored value breaks core's rules: body_text",
        "set aside: no guest has this address now",
        "account_refused after 1 attempts; last error: account refused: resend 401 " ++
            "validation_error",
        "provider_unavailable after 0 attempts; last error: provider unavailable: resend 503",
    };
    for (rows[2..], statuses, 3..) |row, status, id| {
        try w.print("  - #{d} {t} to {s}, queued ", .{ id, row.kind, row.to });
        try core.time.writeEventTime(w, row.created_at);
        try w.print(": {s}\n", .{status});
    }
    // What to do about a failed row, and that a refused account or a failing provider needs no
    // command.
    try w.writeAll("Failed rows are never tried again on their own. Once what failed is " ++
        "fixed, wedding retry-email dev <id> queues one again, and wedding retry-email dev " ++
        "failed queues every one.\nThe provider refuses the account, not the emails: a " ++
        "wrong or revoked RESEND_API_KEY (401), a sender or domain Resend has not verified " ++
        "(403), or its rate limit or quota (429). No attempt is used; each is sent once the " ++
        "account is fixed, with no command. One a day old uses its attempts, and then shows " ++
        "as failed.\nThe provider is failing, not the emails: a 5xx from Resend, a timeout, " ++
        "or no connection. No attempt is used, and the worker tries less often while it " ++
        "lasts, once a minute at most; each is sent once Resend answers again, with no " ++
        "command. One a day old uses its attempts, and then shows as failed.\n");
    try std.testing.expectEqualStrings(
        expected.written(),
        try harness.expectRun(reports.outbox, &.{"dev"}),
    );
}

test "retry-email queues a failed row by id or every one, and names why it queues no other" {
    const harness = try Harness.create();
    defer harness.destroy();
    try harness.exec("insert into invite_rounds (name) values ('Round 1')", .{});
    try harness.exec("insert into parties (label, round_id) values ('Party', 1)", .{});
    try harness.exec("insert into guests (party_id, name, invited_by, email) values " ++
        "(1, 'Fay', 'bride', 'fay@example.com')", .{});
    const now = harness.now.microseconds();
    const minute = std.time.us_per_min;
    const spent = limits.outbox_attempts_max;
    const Row = struct {
        kind: core.state.EmailKind = .claim_confirmation,
        to: []const u8 = "fay@example.com",
        minutes_ago: i64 = 60,
        attempts: i32 = spent,
        last_error: []const u8 = "resend 503",
    };
    const rows = [_]Row{
        // 1: failed, its address a guest's: queued.
        .{},
        // 2: a failed login code past its lifetime.
        .{ .kind = .login_code, .minutes_ago = 30, .last_error = "resend: timeout" },
        // 3: failed, to an address no guest has now.
        .{ .to = "gone@example.com" },
        // 4: set aside while no guest had its address, which Fay has now: `failed` leaves it.
        .{ .last_error = "set aside: no guest has this address now" },
        // 5: refused for the account: the worker still sends it.
        .{ .attempts = 0, .last_error = "account refused: resend 401 validation_error" },
    };
    for (rows) |row| try harness.exec(
        \\insert into email_outbox (kind, to_email, subject, body_text, body_html,
        \\  created_at, attempts, last_error)
        \\values ($1, $2, 's', 't', 'h', $3, $4, $5)
    , .{ row.kind, row.to, now - row.minutes_ago * minute, row.attempts, row.last_error });
    const retry = changes.retryEmail;
    // The dry run waits for no lock: another session holds the outbox, as a worker's tick does,
    // and every row.
    {
        var holder = try harness.test_db.open();
        defer holder.deinit();
        _ = try holder.exec("select pg_advisory_lock($1)", .{db.load.outbox_lock_key});
        try holder.begin();
        _ = try holder.exec("select 1 from email_outbox for update", .{});
        const dry = try harness.expectRun(retry, &.{ "dev", "failed" });
        try expectContains(dry, "Would change:\n  - queue email 1 again");
        db.connect.rollback(&holder, null);
    }
    try std.testing.expectEqualStrings("#1 claim_confirmation, failed after 5 attempts: queued " ++
        "again; the worker sends it within the daily caps.\n" ++
        "Changed:\n  - queue email 1 again: 0 attempts, its last error cleared (1 row)\n" ++
        "1 row changed.\n", try harness.expectRun(retry, &.{ "dev", "failed", "--apply" }));
    try std.testing.expectEqual(1, try harness.count("select count(*) from email_outbox " ++
        "where attempts = 0 and last_error = '' and id = 1"));
    try std.testing.expect(try harness.run(retry, &.{ "dev", "4", "--apply" }));
    try std.testing.expectEqual(1, try harness.count("select count(*) from email_outbox " ++
        "where attempts = 0 and last_error = '' and id = 4"));
    // `failed` leaves out the rows core would refuse, 2 and 3; by id, each is named.
    const waiting = "wedding retry-email: waiting for the outbox worker to record any send " ++
        "in progress\n";
    const refusals = [_]struct { []const u8, []const u8 }{
        .{ "5", waiting ++ "wedding retry-email: #5 has attempts left, and the worker sends " ++
            "it; wedding outbox shows how it stands\n" },
        .{ "#2", waiting ++ "wedding retry-email: #2 is a login code past its 10 minutes, " ++
            "which the worker never sends; the guest asks for a new code\n" },
        .{ "#3", waiting ++ "wedding retry-email: #3 goes to an address no guest has now, so " ++
            "the worker would set it aside again\n" },
        .{ "99", waiting ++ "wedding retry-email: #99 is no email; wedding outbox lists each " ++
            "unsent one with its id\n" },
        .{ "0", "wedding retry-email: 0 is not an email's id, such as 12 or #12 as wedding " ++
            "outbox prints it, or failed\n" },
        .{ "+3", "wedding retry-email: +3 is not an email's id, such as 12 or #12 as wedding " ++
            "outbox prints it, or failed\n" },
        .{ "1_2", "wedding retry-email: 1_2 is not an email's id, such as 12 or #12 as " ++
            "wedding outbox prints it, or failed\n" },
        .{ "#", "wedding retry-email: # is not an email's id, such as 12 or #12 as wedding " ++
            "outbox prints it, or failed\n" },
    };
    const before = try harness.hash();
    for (refusals) |refusal| {
        try std.testing.expect(!try harness.run(retry, &.{ "dev", refusal[0], "--apply" }));
        try std.testing.expectEqualStrings(refusal[1], harness.err.written());
    }
    try std.testing.expectEqual(before, try harness.hash());
}
test "retry-email failed passes over rows it cannot queue, and queues the rest 64 a run" {
    const harness = try Harness.create();
    defer harness.destroy();
    try harness.exec("insert into invite_rounds (name) values ('Round 1')", .{});
    try harness.exec("insert into parties (label, round_id) values ('Party', 1)", .{});
    try harness.exec("insert into guests (party_id, name, invited_by, email) values " ++
        "(1, 'Fay', 'bride', 'fay@example.com')", .{});
    const now = harness.now.microseconds();
    const minute = std.time.us_per_min;
    const spent: i32 = limits.outbox_attempts_max;
    // Oldest first, as after an outage during a round: 70 login codes past their lifetime, 70
    // confirmations to an address no guest has now, then 70 failed confirmations and one code
    // that still works, which are what `failed` queues.
    const batches = [_]struct { []const u8, []const u8 }{
        .{ "login_code", "fay@example.com" },
        .{ "claim_confirmation", "gone@example.com" },
        .{ "claim_confirmation", "fay@example.com" },
    };
    for (batches) |batch| try harness.exec(
        \\insert into email_outbox (kind, to_email, subject, body_text, body_html,
        \\  created_at, attempts, last_error)
        \\select $1::text::email_kind, $2, 's', 't', 'h', $3, $4, 'resend 503'
        \\from generate_series(1, 70)
    , .{ batch[0], batch[1], now - 60 * minute, spent });
    try harness.exec(
        \\insert into email_outbox (kind, to_email, subject, body_text, body_html,
        \\  created_at, attempts, last_error)
        \\values ('login_code', 'fay@example.com', 's', 't', 'h', $1, $2, 'resend 503')
    , .{ now - minute, spent });
    const queued_sql = "select count(*) from email_outbox where attempts = 0";
    const first = try harness.expectRun(changes.retryEmail, &.{ "dev", "failed", "--apply" });
    try std.testing.expectEqual(64, std.mem.count(u8, first, ": queued again;"));
    try std.testing.expectEqual(0, std.mem.count(u8, first, "not queued"));
    try expectContains(first, "More than 64 rows failed: this queues the oldest 64. Run it " ++
        "again after --apply for the rest.\n");
    try expectContains(first, "64 rows changed.\n");
    try std.testing.expectEqual(64, try harness.count(queued_sql));
    const second = try harness.expectRun(changes.retryEmail, &.{ "dev", "failed", "--apply" });
    try std.testing.expectEqual(7, std.mem.count(u8, second, ": queued again;"));
    try expectContains(second, "#211 login_code, failed after 5 attempts: queued again");
    try std.testing.expect(std.mem.indexOf(u8, second, "More than") == null);
    try std.testing.expectEqual(71, try harness.count(queued_sql));
    try std.testing.expectEqualStrings("Nothing to change.\n", try harness.expectRun(
        changes.retryEmail,
        &.{ "dev", "failed", "--apply" },
    ));
    try std.testing.expectEqual(71, try harness.count(queued_sql));
    try std.testing.expectEqual(0, try harness.count("select count(*) from email_outbox " ++
        "where attempts = 0 and (id <= 140 or id > 211)"));
}

test "export writes every guest as a spreadsheet reads them, and never over a file" {
    const harness = try Harness.create();
    defer harness.destroy();
    try seedAnswers(harness);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const conn = try harness.test_db.open();
    var session: env.Session = .{ .environment = env.get(.dev), .conn = conn };
    defer session.close();
    const at: reports.ExportAt = .{ .io = std.testing.io, .dir = tmp.dir, .file_name = "g.csv" };
    const context = harness.context();
    const outputs: reports.Outputs = .{ .out = context.out, .err = context.err };
    const export_args = .{ &session, at, outputs };
    try std.testing.expect(
        try db.connect.readTransaction(&session.conn, reports.writeExport, export_args),
    );
    // The message starts with `=`, so it is written after a `'`; its second line's `=` starts
    // no cell. The phone's `+` is the tool's own and stays.
    const message = "\"'=SUM(A1), \"\"all\"\" of us\n=second line\"";
    const expected = "round,party,name,plus_one,invited_by,phone,email,email_confirmed," ++
        "invited,rsvp,dietary,party_message\r\n" ++
        "Round 1,Park grandparents,June Park,no,groom,,,no,,pending,none,\r\n" ++
        "Round 1,Park grandparents,Henry Park,no,groom,,,no,,pending,none,\r\n" ++
        "Round 1,Patel and Chen,Priya Patel,no,groom,+12125550103,,no,2027-01-10,yes,none," ++
        message ++ "\r\n" ++
        "Round 1,Patel and Chen,Wei Chen,no,groom,+12125550104,,no,2027-01-10,pending,none," ++
        message ++ "\r\n" ++
        "Round 1,Rivera household,Ana Rivera,no,bride,+12125550101,ana@example.com,yes," ++
        "2027-01-10,yes,gluten_free,\r\n" ++
        "Round 1,Rivera household,Luis Rivera,no,bride,+12125550102,luis@example.com,no," ++
        "2027-01-10,no,none,\r\n" ++
        "Round 1,Rivera household,Mia Rivera,no,bride,,,no,,pending,none,\r\n" ++
        "Round 1,Rivera household,Alex Kim,yes,,,,no,,yes,vegetarian,\r\n" ++
        "Round 2,Dana Brooks,Dana Brooks,no,bride,+12125550106,,no,,pending,none,\r\n" ++
        "Round 2,Sam Okafor,Sam Okafor,no,groom,+12125550105,,no,2027-01-10,pending,none,\r\n";
    var buffer: [4096]u8 = undefined;
    try std.testing.expectEqualStrings(
        expected,
        try tmp.dir.readFile(std.testing.io, "g.csv", &buffer),
    );

    try std.testing.expect(
        !try db.connect.readTransaction(&session.conn, reports.writeExport, export_args),
    );
    try expectContains(harness.err.written(), "g.csv exists already; nothing written\n");
    try std.testing.expectEqualStrings(
        expected,
        try tmp.dir.readFile(std.testing.io, "g.csv", &buffer),
    );
}

/// A sender that fails the test if it is called.
const no_sender: send_invites.Sender = .{ .context = undefined, .send = refuseToSend };

fn refuseToSend(_: *anyopaque, _: std.Io, _: send_invites.Message) !void {
    return error.TestUnexpectedResult;
}

fn noPause(_: std.Io, _: send_invites.Wait) !void {}

fn sendInvitesWithoutSender(context: env.Context, args: []const []const u8) !bool {
    return send_invites.run(context, args, no_sender, noPause);
}

/// Each change, as a dry run, with what it would do: each has something to change.
const dry_runs = [_]struct { command: Command, args: []const []const u8, would: []const u8 }{
    .{
        .command = import_list.run,
        .args = &.{ "dev", "sample/guests.csv" },
        .would = "Nothing to change.",
    },
    .{
        .command = changes.round,
        .args = &.{ "dev", "Round 2", "--open", "2027-01-10", "--rsvp-by", "2027-04-14" },
        .would = "  - set Round 2 (round 2) to open 2027-01-10 00:00:00 -04:00 and close " ++
            "2027-04-14 23:59:59 -04:00\n",
    },
    .{
        .command = changes.moveParty,
        .args = &.{ "dev", "Sam Okafor", "Round 1" },
        .would = "  - move Sam Okafor (party 4) to Round 1\n",
    },
    .{
        .command = changes.unlinkEmail,
        .args = &.{ "dev", "Ana@Example.com" },
        .would = "  - remove Ana Rivera (guest 1)'s email and its confirmation\n",
    },
    .{
        .command = changes.resetInvite,
        .args = &.{ "dev", "Rivera household", "luis rivera" },
        .would = "  - clear Luis Rivera (guest 2)'s texted time, so the next send texts " ++
            "them again\n",
    },
    .{
        .command = changes.setRsvp,
        .args = &.{ "dev", "Rivera household", "Mia Rivera", "yes" },
        .would = "  - set Mia Rivera (guest 3)'s answer to yes, dietary need none\n",
    },
    .{
        .command = changes.plusOne,
        .args = &.{ "dev", "Sam Okafor", "add", "Jo Kim" },
        .would = "  - add plus-one Jo Kim to Sam Okafor (party 4), dietary need none\n",
    },
    .{
        .command = changes.plusOne,
        .args = &.{ "dev", "Rivera household", "remove", "alex kim" },
        .would = "  - remove plus-one Alex Kim (guest 10)\n",
    },
    .{
        .command = sendInvitesWithoutSender,
        .args = &.{ "dev", "Round 1" },
        .would = "Wei Chen, +12125550104: 142 GSM-7 characters, 1 SMS\n" ++
            "  Hi Wei! You're invited to our wedding.",
    },
};

/// The read commands, each of which succeeds on the seeded database.
const read_runs = [_]struct { command: Command, args: []const []const u8 }{
    .{ .command = reports.report, .args = &.{"dev"} },
    .{ .command = reports.parties, .args = &.{"dev"} },
    .{ .command = reports.unclaimed, .args = &.{"dev"} },
    .{ .command = reports.link, .args = &.{ "dev", "Rivera household", "Ana Rivera" } },
    .{ .command = reports.outbox, .args = &.{"dev"} },
    .{ .command = reports.query, .args = &.{ "dev", "select count(*) from guests" } },
};

test "every dry run and read writes nothing and waits for no lock" {
    const harness = try Harness.create();
    defer harness.destroy();
    try seedAnswers(harness);
    // So send-invites has someone to text.
    try harness.exec("update guests set invite_sent_at = null where name = 'Wei Chen'", .{});
    const before = try harness.hash();

    // Another transaction holds every round, party and guest, as a guest's request or an
    // operator's change would. A command that took a lock would wait for it.
    var holder = try harness.test_db.open();
    defer holder.deinit();
    try holder.begin();
    for ([_][]const u8{ "invite_rounds", "parties", "guests" }) |table| {
        var buffer: [96]u8 = undefined;
        const sql = try std.fmt.bufPrint(&buffer, "select count(*) from (select 1 from {s} " ++
            "for update) locked", .{table});
        var locked = (try holder.row(sql, .{})).?;
        try std.testing.expect(try locked.get(i64, 0) > 0);
        try locked.deinit();
    }
    for (dry_runs) |dry_run| {
        const output = try harness.expectRun(dry_run.command, dry_run.args);
        try expectContains(output, dry_run.would);
    }
    for (read_runs) |read_run| _ = try harness.expectRun(read_run.command, read_run.args);
    db.connect.rollback(&holder, null);
    try std.testing.expectEqualStrings(&before, &(try harness.hash()));
}

test "each change does nothing without --apply, and what it printed with it" {
    const harness = try Harness.create();
    defer harness.destroy();
    try seedAnswers(harness);
    // The import and send-invites have nothing to apply here, and their own tests.
    for (dry_runs[1 .. dry_runs.len - 1]) |dry_run| {
        const before = try harness.hash();
        try expectContains(try harness.expectRun(dry_run.command, dry_run.args), dry_run.would);
        try std.testing.expectEqualStrings(&before, &(try harness.hash()));

        var args_buffer: [8][]const u8 = undefined;
        @memcpy(args_buffer[0..dry_run.args.len], dry_run.args);
        args_buffer[dry_run.args.len] = "--apply";
        const apply_args = args_buffer[0 .. dry_run.args.len + 1];
        const applied = try harness.expectRun(dry_run.command, apply_args);
        // The line it applied is the line it showed, with the rows it changed.
        const line = dry_run.would[0 .. dry_run.would.len - 1];
        try expectContains(applied, line);
        try expectContains(applied, " row");
        try std.testing.expect(!std.mem.eql(u8, &before, &(try harness.hash())));
    }
    try std.testing.expectEqual(1, try harness.count(
        "select count(*) from parties p join invite_rounds r on r.id = p.round_id " ++
            "where p.label = 'Sam Okafor' and r.name = 'Round 1'",
    ));
    try std.testing.expectEqual(0, try harness.count(
        "select count(*) from guests where email = 'ana@example.com'",
    ));
    try std.testing.expectEqual(0, try harness.count(
        "select count(*) from guests where name = 'Alex Kim'",
    ));
}

test "an apply the database refuses stops in one line with the server's message, changing nothing" {
    const harness = try Harness.create();
    defer harness.destroy();
    try harness.seed();
    // A rule only the database holds, so the change passes every check before it.
    const sql = "alter table guests add constraint no_yes check (rsvp <> 'yes') not valid";
    try harness.exec(sql, .{});
    const before = try harness.hash();
    const args = [_][]const u8{ "dev", "Rivera household", "Ana Rivera", "yes", "--apply" };
    try std.testing.expectError(error.PG, harness.run(changes.setRsvp, &args));
    try std.testing.expectEqualStrings(&before, &(try harness.hash()));
    var line: std.Io.Writer.Allocating = .init(gpa);
    defer line.deinit();
    try main.writeStopped(&line.writer, .{
        .command = "set-rsvp",
        .err = error.PG,
        .server = harness.memory.buffers.failure.message(),
        .applying = true,
    });
    try std.testing.expectEqualStrings("wedding set-rsvp: stopped: the database refused it: " ++
        "new row for relation \"guests\" violates check constraint \"no_yes\"; " ++
        "nothing was changed\n", line.written());
}

test "an apply whose commit fails prints nothing as changed" {
    const harness = try Harness.create();
    defer harness.destroy();
    try harness.seed();
    // A deferred trigger runs at the commit, after every statement of the apply succeeded.
    try harness.exec(
        \\create function refuse_at_commit() returns trigger language plpgsql as $$
        \\begin raise exception 'refused at commit'; end $$
    , .{});
    try harness.exec(
        \\create constraint trigger refuse_at_commit after update on guests
        \\deferrable initially deferred for each row execute function refuse_at_commit()
    , .{});
    const before = try harness.hash();
    const args = [_][]const u8{ "dev", "Rivera household", "Ana Rivera", "no", "--apply" };
    try std.testing.expectError(error.PG, harness.run(changes.setRsvp, &args));
    try std.testing.expectEqualStrings(&before, &(try harness.hash()));
    const failure = harness.memory.buffers.failure.message();
    try std.testing.expectEqualStrings("refused at commit", failure);
    const printed = harness.out.written();
    try std.testing.expect(std.mem.find(u8, printed, "Changed:") == null);
    try std.testing.expect(std.mem.find(u8, printed, " changed.") == null);
    try std.testing.expect(std.mem.find(u8, printed, " row") == null);
}

test "a change against an environment that confirms applies only when its name is typed" {
    const harness = try Harness.create();
    defer harness.destroy();
    try seedAnswers(harness);
    const prod_like: env.Environment = .{
        .name = .prod,
        .base_url = "http://localhost:8080",
        .confirms_apply = true,
        .this_cluster_only = false,
    };
    var session: env.Session = .{ .environment = prod_like, .conn = try harness.test_db.open() };
    defer session.close();
    const before = try harness.hash();
    for ([_][]const u8{ "yes\n", "", "Prod\n" }) |typed| {
        harness.in = .fixed(typed);
        var change: changes.MovePartyChange = .{ .label = "Sam Okafor", .round_name = "Round 1" };
        const run: changes.Run = .{
            .context = harness.context(),
            .session = &session,
            .apply = true,
        };
        try std.testing.expect(!try changes.runChange(run, &change));
        try expectContains(harness.out.written(), "Would change:\n  - move Sam Okafor");
        try expectContains(harness.out.written(), "Type prod to apply this to prod: ");
        try expectContains(harness.err.written(), "not applied; nothing changed\n");
        try std.testing.expectEqualStrings(&before, &(try harness.hash()));
    }
    harness.in = .fixed("prod\n");
    var change: changes.MovePartyChange = .{ .label = "Sam Okafor", .round_name = "Round 1" };
    const run: changes.Run = .{
        .context = harness.context(),
        .session = &session,
        .apply = true,
    };
    try std.testing.expect(try changes.runChange(run, &change));
    try expectContains(harness.out.written(), "Changed:\n  - move Sam Okafor (party 4) to " ++
        "Round 1 (1 row)\n");
}

/// What the operator types, `prod`, read only once the test's connection has run `sql`: data
/// that changes between the dry run they confirm and the apply.
const TypedAfterChange = struct {
    reader: std.Io.Reader,
    conn: *pg.Conn,
    sql: []const u8,
    typed: bool = false,

    fn init(conn: *pg.Conn, sql: []const u8, buffer: []u8) TypedAfterChange {
        return .{
            .reader = .{ .vtable = &.{ .stream = stream }, .buffer = buffer, .seek = 0, .end = 0 },
            .conn = conn,
            .sql = sql,
        };
    }

    fn stream(
        r: *std.Io.Reader,
        w: *std.Io.Writer,
        limit: std.Io.Limit,
    ) std.Io.Reader.StreamError!usize {
        const typing: *TypedAfterChange = @alignCast(@fieldParentPtr("reader", r));
        if (typing.typed) return error.EndOfStream;
        typing.typed = true;
        _ = typing.conn.exec(typing.sql, .{}) catch return error.ReadFailed;
        const line = "prod\n";
        return w.write(line[0..@min(line.len, @backingInt(limit))]);
    }
};

test "a confirmed change refuses when the data changed after the dry run that was confirmed" {
    const harness = try Harness.create();
    defer harness.destroy();
    try seedAnswers(harness);
    const prod_like: env.Environment = .{
        .name = .prod,
        .base_url = "http://localhost:8080",
        .confirms_apply = true,
        .this_cluster_only = false,
    };
    var session: env.Session = .{ .environment = prod_like, .conn = try harness.test_db.open() };
    defer session.close();
    const round_of_sam = "(select round_id from parties where label = 'Sam Okafor')";
    var round_buffer: [32]u8 = undefined;
    var round_row = (try harness.conn.row("select " ++ round_of_sam ++ "::text", .{})).?;
    const sams_round = try std.fmt.bufPrint(&round_buffer, "{s}", .{
        try round_row.get([]const u8, 0),
    });
    try round_row.deinit();
    const before = try harness.hash();
    var buffer: [64]u8 = undefined;
    const move_sam = "update parties set round_id = " ++
        "(select id from invite_rounds where name = 'Round 1') where label = 'Sam Okafor'";
    var typing: TypedAfterChange = .init(&harness.conn, move_sam, &buffer);
    var change: changes.MovePartyChange = .{ .label = "Sam Okafor", .round_name = "Round 1" };
    var context = harness.context();
    context.in = &typing.reader;
    const run: changes.Run = .{ .context = context, .session = &session, .apply = true };
    try std.testing.expect(!try changes.runChange(run, &change));
    try std.testing.expect(typing.typed);
    try expectContains(harness.out.written(), "Would change:\n  - move Sam Okafor");
    try std.testing.expectEqualStrings(
        "wedding: the data changed after the dry run you " ++
            "confirmed; nothing applied. Run it again to see what it would do now.\n",
        harness.err.written(),
    );
    // Undoing what the test changed leaves the database as it was: the command wrote nothing.
    try harness.exec("update parties set round_id = $1::bigint where label = 'Sam Okafor'", .{
        sams_round,
    });
    try std.testing.expectEqualStrings(&before, &(try harness.hash()));

    // The same actions, and a warning that appears only once Round 2 has opened: the plan
    // the operator was shown is not the one that would apply.
    const opened = harness.now.plus(-std.time.us_per_day).microseconds();
    var open_round_2: [256]u8 = undefined;
    const open_sql = try std.fmt.bufPrint(&open_round_2, "update invite_rounds set " ++
        "opens_at = to_timestamp({d}::double precision / 1e6) at time zone 'utc' " ++
        "where name = 'Round 2'", .{opened});
    var typing_open: TypedAfterChange = .init(&harness.conn, open_sql, &buffer);
    const later = core.operator.opensAt(.{ .year = 2099, .month = 1, .day = 1 });
    var round_change: changes.RoundChange = .{
        .name = "Round 2",
        .input = .{ .opens_at = later, .rsvp_closes_at = null },
    };
    var round_context = harness.context();
    round_context.in = &typing_open.reader;
    const round_run: changes.Run = .{
        .context = round_context,
        .session = &session,
        .apply = true,
    };
    try std.testing.expect(!try changes.runChange(round_run, &round_change));
    try expectContains(harness.out.written(), "Warning: these dates make Round 2, open now");
    try expectContains(harness.err.written(), "the data changed after the dry run you confirmed");
    try std.testing.expectEqual(1, try harness.count(
        "select count(*) from invite_rounds where name = 'Round 2' and opens_at < now()",
    ));
}

/// Every operator command, in `main`'s order, given `prod` and arguments it would otherwise take.
const prod_runs = [_]struct { name: []const u8, command: Command, args: []const []const u8 }{
    .{ .name = "report", .command = reports.report, .args = &.{"prod"} },
    .{ .name = "parties", .command = reports.parties, .args = &.{"prod"} },
    .{ .name = "unclaimed", .command = reports.unclaimed, .args = &.{"prod"} },
    .{
        .name = "link",
        .command = reports.link,
        .args = &.{ "prod", "Rivera household", "Ana Rivera" },
    },
    .{ .name = "outbox", .command = reports.outbox, .args = &.{"prod"} },
    .{ .name = "query", .command = reports.query, .args = &.{ "prod", "select 1 as one" } },
    .{ .name = "export", .command = reports.exportGuests, .args = &.{"prod"} },
    // A file that does not exist, so a command that read it before refusing would say so.
    .{
        .name = "import",
        .command = import_list.run,
        .args = &.{ "prod", "data/no-such-list.csv", "--apply" },
    },
    .{
        .name = "send-invites",
        .command = sendInvitesWithoutSender,
        .args = &.{ "prod", "Round 1", "--send" },
    },
    .{
        .name = "round",
        .command = changes.round,
        .args = &.{ "prod", "Round 2", "--open", "2027-01-10", "--apply" },
    },
    .{
        .name = "move-party",
        .command = changes.moveParty,
        .args = &.{ "prod", "Sam Okafor", "Round 1", "--apply" },
    },
    .{
        .name = "unlink-email",
        .command = changes.unlinkEmail,
        .args = &.{ "prod", "ana@example.com", "--apply" },
    },
    .{
        .name = "reset-invite",
        .command = changes.resetInvite,
        .args = &.{ "prod", "Rivera household", "Ana Rivera", "--apply" },
    },
    .{
        .name = "set-rsvp",
        .command = changes.setRsvp,
        .args = &.{ "prod", "Rivera household", "Ana Rivera", "yes", "--apply" },
    },
    .{
        .name = "plus-one",
        .command = changes.plusOne,
        .args = &.{ "prod", "Rivera household", "add", "Alex Kim", "--apply" },
    },
    .{
        .name = "retry-email",
        .command = changes.retryEmail,
        .args = &.{ "prod", "failed", "--apply" },
    },
};

test "every command given prod refuses before it reads, writes, creates or connects" {
    comptime {
        assert(prod_runs.len == main.operator_names.len);
        for (prod_runs, main.operator_names) |prod_run, name| {
            assert(std.mem.eql(u8, prod_run.name, name));
        }
    }
    const harness = try Harness.create();
    defer harness.destroy();
    // A command that reads it or connects says so, not that prod is not set up.
    const watched = [_][]const u8{ ".", "data", "data/exports" };
    var before: [watched.len]?u32 = undefined;
    for (watched, &before) |path, *count| count.* = try entriesCount(path);
    try std.testing.expect(harness.environ.swapRemove("DATABASE_URL"));
    for (prod_runs) |prod_run| {
        std.testing.expect(!try harness.run(prod_run.command, prod_run.args)) catch |err| {
            std.debug.print("{s} did not refuse\n", .{prod_run.name});
            return err;
        };
        try std.testing.expectEqualStrings("", harness.out.written());
        try std.testing.expectEqualStrings(
            "wedding: prod is not set up yet; it reaches the " ++
                "production database through the AWS tunnel, which the deploy adds\n",
            harness.err.written(),
        );
        for (watched, before) |path, count| {
            std.testing.expectEqual(count, try entriesCount(path)) catch |err| {
                std.debug.print("{s} changed {s}\n", .{ prod_run.name, path });
                return err;
            };
        }
    }
}

/// The entries in the directory at `path`, from the repository's root, or null when there is
/// none.
fn entriesCount(path: []const u8) !?u32 {
    var dir = std.Io.Dir.cwd().openDir(std.testing.io, path, .{ .iterate = true }) catch |err|
        switch (err) {
            error.FileNotFound => return null,
            else => return err,
        };
    defer dir.close(std.testing.io);
    var entries = dir.iterate();
    var count: u32 = 0;
    while (try entries.next(std.testing.io)) |_| count += 1;
    return count;
}

test "round warns when its new dates end an open round or close it now, dry run and apply" {
    const harness = try Harness.create();
    defer harness.destroy();
    try harness.seed();
    const harmless_args = .{ "dev", "Round 1", "--rsvp-by", "2098-01-01" };
    const harmless = try harness.expectRun(changes.round, &harmless_args);
    try std.testing.expect(std.mem.indexOf(u8, harmless, "Warning") == null);
    const stops = "Warning: these dates make Round 1, open now, not open until 2099-01-01 " ++
        "00:00:00 -04:00: the links of its 3 parties stop working until then.\n";
    const later = .{ "dev", "Round 1", "--open", "2099-01-01" };
    try expectContains(try harness.expectRun(changes.round, &later), stops);
    const later_applied = try harness.expectRun(changes.round, &(later ++ .{"--apply"}));
    try expectContains(later_applied, stops);
    try expectContains(later_applied, "Changed:\n");
    const closes = "Warning: these dates close Round 1 now: its 3 parties can no longer answer.\n";
    const past = .{
        "dev",
        "Round 1",
        "--open",
        "2000-01-01",
        "--rsvp-by",
        "2000-01-02",
        "--apply",
    };
    const past_applied = try harness.expectRun(changes.round, &past);
    try expectContains(past_applied, closes);
    try std.testing.expect(std.mem.indexOf(u8, past_applied, "open now") == null);
}

test "a label that matches nothing is refused, naming the labels that differ only in case" {
    const harness = try Harness.create();
    defer harness.destroy();
    try harness.seed();
    const refusals = [_]struct { command: Command, args: []const []const u8, refusal: []const u8 }{
        .{
            .command = changes.moveParty,
            .args = &.{ "dev", "sam okafor", "Round 1" },
            .refusal = "wedding move-party: no party is labelled sam okafor; labels are exact: " ++
                "did you mean Sam Okafor?\n",
        },
        .{
            .command = changes.round,
            .args = &.{ "dev", "round 3", "--open", "2027-01-10" },
            .refusal = "wedding round: no round is named round 3\n",
        },
        .{
            .command = reports.parties,
            .args = &.{ "dev", "--round", "ROUND 2" },
            .refusal = "wedding parties: no round is named ROUND 2; labels are exact: " ++
                "did you mean Round 2?\n",
        },
        .{
            .command = reports.link,
            .args = &.{ "dev", "Rivera household", "Ana Riviera" },
            .refusal = "wedding link: Rivera household lists nobody named Ana Riviera\n",
        },
    };
    for (refusals) |refusal| {
        try std.testing.expect(!try harness.run(refusal.command, refusal.args));
        try std.testing.expectEqualStrings(refusal.refusal, harness.err.written());
    }
}

// `wedding query`.

/// What a clever operator or a careless agent might try, and the line Postgres stops each with.
const query_refusals = [_]struct { sql: []const u8, refusal: []const u8 }{
    .{ .sql = "insert into invite_rounds (name) values ('X')", .refusal = "syntax error" },
    .{ .sql = "update guests set rsvp = 'yes'", .refusal = "syntax error" },
    .{ .sql = "delete from guests", .refusal = "syntax error" },
    .{ .sql = "drop table guests", .refusal = "syntax error" },
    .{ .sql = "alter table guests drop column email", .refusal = "syntax error" },
    .{ .sql = "truncate guests", .refusal = "syntax error" },
    .{ .sql = "select bump()", .refusal = "cannot execute UPDATE in a read-only transaction" },
    .{
        .sql = "with d as (delete from guests returning *) select * from d",
        .refusal = "WITH clause containing a data-modifying statement must be at the top level",
    },
    .{ .sql = "select 1; commit; delete from guests", .refusal = "syntax error" },
    .{ .sql = "set transaction read write", .refusal = "syntax error" },
    .{
        .sql = "select set_config('transaction_read_only', 'off', true)",
        .refusal = "transaction read-write mode must be set before any query",
    },
    .{ .sql = "select 1; select 2", .refusal = "syntax error" },
    .{ .sql = "copy guests to stdout", .refusal = "syntax error" },
    .{
        .sql = "select nextval(pg_get_serial_sequence('guests', 'id'))",
        .refusal = "cannot execute nextval() in a read-only transaction",
    },
    // Escaping the parenthesis the SQL is wrapped in.
    .{ .sql = "select 1) q; delete from guests; --", .refusal = "syntax error" },
    .{
        .sql = "select 1) q; delete from guests; select (1",
        .refusal = "cannot insert multiple commands into a prepared statement",
    },
    .{ .sql = "select (1", .refusal = "syntax error at end of input" },
    .{ .sql = "select 1 /*", .refusal = "unterminated /* comment" },
};

test "query prints a JSON object per row and cannot change anything" {
    const harness = try Harness.create();
    defer harness.destroy();
    try seedAnswers(harness);
    try harness.exec(
        \\create function bump() returns bigint language sql
        \\as $$ update parties set notes = notes || 'x' returning id $$
    , .{});
    const before = try harness.hash();
    for (query_refusals) |attempt| {
        if (try harness.run(reports.query, &.{ "dev", attempt.sql })) {
            std.debug.print("query ran: {s}\n{s}", .{ attempt.sql, harness.out.written() });
            return error.TestUnexpectedResult;
        }
        try expectContains(harness.err.written(), "wedding query: ");
        try expectContains(harness.err.written(), attempt.refusal);
    }
    try std.testing.expectEqualStrings(&before, &(try harness.hash()));

    // A trailing comment ends at its line, and a trailing semicolon is dropped.
    for ([_][]const u8{ "select 1 as one --", "select 1 as one;\n" }) |sql| {
        try std.testing.expectEqualStrings(
            "{\"one\":1}\n",
            try harness.expectRun(reports.query, &.{ "dev", sql }),
        );
    }
    try std.testing.expectEqualStrings(
        "{\"timeout\":\"30s\",\"read_only\":\"on\"}\n",
        try harness.expectRun(reports.query, &.{
            "dev",
            "select current_setting('statement_timeout') as timeout, " ++
                "current_setting('transaction_read_only') as read_only",
        }),
    );
    // Quotes, backslashes, control characters and text beyond ASCII, escaped as JSON.
    try std.testing.expectEqualStrings(
        "{\"s\":\"a\\\"b\\\\c\\u0001\\né\"}\n" ++
            "{\"s\":\"=SUM(A1), \\\"all\\\" of us\\n=second line\"}\n",
        try harness.expectRun(reports.query, &.{
            "dev",
            "select E'a\"b\\\\c' || chr(1) || chr(10) || 'é' as s " ++
                "union all select message from parties where label = 'Patel and Chen'",
        }),
    );
    try std.testing.expect(!try harness.run(reports.query, &.{ "dev", " ;\n" }));
    const empty = "wedding query: the query is empty\n";
    try std.testing.expectEqualStrings(empty, harness.err.written());
    try std.testing.expectEqualStrings(&before, &(try harness.hash()));
}

test "query prints up to its row limit and refuses a query that returns more" {
    const harness = try Harness.create();
    defer harness.destroy();
    var sql_buffer: [64]u8 = undefined;
    const at_limit = try std.fmt.bufPrint(&sql_buffer, "select generate_series(1, {d}) as n", .{
        limits.query_rows_max,
    });
    const output = try harness.expectRun(reports.query, &.{ "dev", at_limit });
    try std.testing.expectEqual(limits.query_rows_max, std.mem.count(u8, output, "\n"));
    try expectContains(output, "{\"n\":10000}\n");

    const over = try std.fmt.bufPrint(&sql_buffer, "select generate_series(1, {d}) as n", .{
        limits.query_rows_max + 1,
    });
    try std.testing.expect(!try harness.run(reports.query, &.{ "dev", over }));
    try std.testing.expectEqualStrings("wedding query: stopped after 10000 rows; narrow the " ++
        "query, such as with a where or a limit\n", harness.err.written());
}

// `wedding send-invites`, with a stub for Messages.

/// Records each text handed to it. With `fail_at`, that hand-off fails, as if the run were
/// stopped there. With `during`, the first hand-off runs it first, as what happens while
/// Messages has the text.
const Stub = struct {
    phones: [8][12]u8 = undefined,
    texts: [8][256]u8 = undefined,
    text_lens: [8]usize = undefined,
    sent_count: usize = 0,
    attempts_count: usize = 0,
    fail_at: ?usize = null,
    during: ?During = null,

    const During = struct {
        context: *anyopaque,
        run: *const fn (context: *anyopaque) anyerror!void,
    };

    fn sender(stub: *Stub) send_invites.Sender {
        return .{ .context = stub, .send = send };
    }

    fn send(context: *anyopaque, _: std.Io, message: send_invites.Message) !void {
        const stub: *Stub = @ptrCast(@alignCast(context));
        defer stub.attempts_count += 1;
        if (stub.attempts_count == 0) if (stub.during) |during| try during.run(during.context);
        if (stub.fail_at == stub.attempts_count) return error.Interrupted;
        @memcpy(&stub.phones[stub.sent_count], message.phone);
        @memcpy(stub.texts[stub.sent_count][0..message.text.len], message.text);
        stub.text_lens[stub.sent_count] = message.text.len;
        stub.sent_count += 1;
    }

    fn sentPhones(stub: *const Stub, buffer: *[8 * 13]u8) []const u8 {
        var w: std.Io.Writer = .fixed(buffer);
        for (stub.phones[0..stub.sent_count]) |*phone| {
            // `buffer` holds 8 phones of 12 bytes and a space each, and `phones` holds 8.
            w.print("{s} ", .{phone}) catch unreachable;
        }
        return w.buffered();
    }
};

var pauses_count: usize = 0;
var retry_waits_count: usize = 0;

fn countPause(_: std.Io, wait: send_invites.Wait) !void {
    switch (wait) {
        .between_texts => pauses_count += 1,
        .before_record_retry => retry_waits_count += 1,
    }
}

fn sendInvites(harness: *Harness, stub: *Stub, args: []const []const u8) !bool {
    return send_invites.run(harness.context(), args, stub.sender(), countPause);
}

fn texted(harness: *Harness) !i64 {
    return harness.count("select count(*) from guests where invite_sent_at is not null");
}

test "send-invites texts each guest once across runs, and only with --send" {
    const harness = try Harness.create();
    defer harness.destroy();
    try harness.seed();
    var stub: Stub = .{};
    var phones: [8 * 13]u8 = undefined;
    const before = try harness.hash();

    try std.testing.expect(try sendInvites(harness, &stub, &.{ "dev", "Round 1" }));
    try std.testing.expectEqual(0, stub.attempts_count);
    try expectContains(harness.out.written(), "Would text 4 guests.");
    try std.testing.expectEqualStrings(&before, &(try harness.hash()));

    // Round 2 has not opened.
    try std.testing.expect(!try sendInvites(harness, &stub, &.{ "dev", "Round 2", "--send" }));
    try expectContains(harness.err.written(), "Round 2 has not opened");
    try std.testing.expectEqual(0, stub.attempts_count);
    try std.testing.expectEqualStrings(&before, &(try harness.hash()));

    pauses_count = 0;
    const groom = .{ "dev", "Round 1", "--invited-by", "groom", "--send" };
    try std.testing.expect(try sendInvites(harness, &stub, &groom));
    try std.testing.expectEqualStrings("+12125550103 +12125550104 ", stub.sentPhones(&phones));
    try std.testing.expectEqual(1, pauses_count);
    try std.testing.expectEqual(2, try texted(harness));

    try std.testing.expect(try sendInvites(harness, &stub, &.{ "dev", "Round 1", "--send" }));
    try std.testing.expect(try sendInvites(harness, &stub, &.{ "dev", "Round 1", "--send" }));
    try expectContains(harness.out.written(), "Texted 0 guests.\n");
    try std.testing.expectEqualStrings(
        "+12125550103 +12125550104 +12125550101 +12125550102 ",
        stub.sentPhones(&phones),
    );
    try std.testing.expectEqual(4, try texted(harness));

    var token_row = (try harness.conn.row(
        "select invite_token from guests where name = 'Ana Rivera'",
        .{},
    )).?;
    var expected_buffer: [256]u8 = undefined;
    const expected = try std.fmt.bufPrint(&expected_buffer, "Hi Ana! You're invited to our " ++
        "wedding. Your invitation, with the details and the RSVP, is here: " ++
        "http://localhost:8080/i/{s}", .{try token_row.get([]const u8, 0)});
    try token_row.deinit();
    try std.testing.expectEqualStrings(expected, stub.texts[2][0..stub.text_lens[2]]);
}

test "send-invites' dry run measures each text as SMS; a closed round is refused" {
    const harness = try Harness.create();
    defer harness.destroy();
    try harness.seed();
    try harness.exec("update guests set name = 'Maximiliananalexandrino Rivera' " ++
        "where name = 'Ana Rivera'", .{});
    try harness.exec("update guests set name = 'Zoë Rivera' where name = 'Luis Rivera'", .{});
    var stub: Stub = .{};
    try std.testing.expect(try sendInvites(harness, &stub, &.{ "dev", "Round 1" }));
    const out = harness.out.written();
    try expectContains(out, "Maximiliananalexandrino Rivera, +12125550101: 162 GSM-7 " ++
        "characters, 2 SMS\n");
    try expectContains(out, "  Warning: Maximiliananalexandrino Rivera's text takes 2 SMS\n");
    try expectContains(out, "Zoë Rivera, +12125550102: 142 UCS-2 characters, 3 SMS\n");
    try expectContains(out, "Priya Patel, +12125550103: 144 GSM-7 characters, 1 SMS\n");
    try expectContains(out, "Warning: 2 texts are longer than one SMS; a phone without " ++
        "iMessage gets each in parts\nThe lengths are for links to http://localhost:8080.\n" ++
        "Would text 4 guests.");

    try harness.exec("update invite_rounds set rsvp_closes_at = opens_at " ++
        "where name = 'Round 1'", .{});
    for ([_][]const []const u8{ &.{ "dev", "Round 1" }, &.{ "dev", "Round 1", "--send" } }) |args| {
        try std.testing.expect(!try sendInvites(harness, &stub, args));
        try std.testing.expectEqualStrings("wedding send-invites: Round 1 is closed: its guests " ++
            "can no longer answer, so nobody is texted\n", harness.err.written());
    }
    try std.testing.expectEqual(0, stub.attempts_count);
}

test "send-invites stopped part-way texts the rest once when run again" {
    const harness = try Harness.create();
    defer harness.destroy();
    try harness.seed();
    var stub: Stub = .{ .fail_at = 2 };
    var phones: [8 * 13]u8 = undefined;
    try std.testing.expect(!try sendInvites(harness, &stub, &.{ "dev", "Round 1", "--send" }));
    try expectContains(harness.err.written(), "the text to Priya Patel was not handed over: " ++
        "Interrupted\nwedding send-invites: stopped; the 2 texted before are recorded");
    // The two texts handed over are recorded; the one that failed is not.
    try std.testing.expectEqual(2, try texted(harness));
    try std.testing.expectEqual(0, try harness.count(
        "select count(*) from guests where invite_sent_at is not null and name = 'Priya Patel'",
    ));
    stub.fail_at = null;
    try std.testing.expect(try sendInvites(harness, &stub, &.{ "dev", "Round 1", "--send" }));
    try expectContains(harness.out.written(), "Texted 2 guests.\n");
    try std.testing.expectEqualStrings(
        "+12125550101 +12125550102 +12125550103 +12125550104 ",
        stub.sentPhones(&phones),
    );
    try std.testing.expectEqual(4, try texted(harness));
}

/// Ends the command's own connection during the hand-off, as a database that restarts then.
/// With `away`, it also points `DATABASE_URL` at a database that does not exist, so no fresh
/// connection opens.
const Breaker = struct {
    harness: *Harness,
    away: bool,

    fn run(context: *anyopaque) !void {
        const breaker: *Breaker = @ptrCast(@alignCast(context));
        const harness = breaker.harness;
        if (breaker.away) try db.testing.pointAt(&harness.environ, "wedding_absent");
        try harness.exec("select pg_terminate_backend(pid, 5000) from pg_stat_activity " ++
            "where datname = current_database() and pid <> pg_backend_pid()", .{});
    }
};

test "send-invites records a text on a fresh connection when its own breaks in the hand-off" {
    const harness = try Harness.create();
    defer harness.destroy();
    try harness.seed();
    var breaker: Breaker = .{ .harness = harness, .away = false };
    var stub: Stub = .{ .during = .{ .context = &breaker, .run = Breaker.run } };
    retry_waits_count = 0;
    try std.testing.expect(try sendInvites(harness, &stub, &.{ "dev", "Round 1", "--send" }));
    try expectContains(harness.out.written(), "Texted 4 guests.\n");
    // The first retry goes at once.
    try std.testing.expectEqual(0, retry_waits_count);
    try std.testing.expectEqualStrings("", harness.err.written());
    try std.testing.expectEqual(4, stub.sent_count);
    try std.testing.expectEqual(4, try texted(harness));
}

test "a text that cannot be recorded stops the run in one line, and a run again sends it again" {
    const harness = try Harness.create();
    defer harness.destroy();
    try harness.seed();
    var breaker: Breaker = .{ .harness = harness, .away = true };
    var stub: Stub = .{ .during = .{ .context = &breaker, .run = Breaker.run } };
    retry_waits_count = 0;
    try std.testing.expect(!try sendInvites(harness, &stub, &.{ "dev", "Round 1", "--send" }));
    const err = harness.err.written();
    try std.testing.expect(std.mem.startsWith(u8, err, "wedding send-invites: texted Ana " ++
        "Rivera at +12125550101 and could not record it ("));
    try expectContains(err, ", 3 tries); stopped. A run again would text them again");
    try std.testing.expectEqual(1, std.mem.countScalar(u8, err, '\n'));
    // Of the 2 tries after the first, it waits only before the second.
    try std.testing.expectEqual(1, retry_waits_count);
    try std.testing.expectEqual(1, stub.sent_count);
    try std.testing.expectEqual(0, try texted(harness));

    try db.testing.pointAt(&harness.environ, harness.test_db.name());
    stub.during = null;
    try std.testing.expect(try sendInvites(harness, &stub, &.{ "dev", "Round 1", "--send" }));
    var phones: [8 * 13]u8 = undefined;
    try std.testing.expectEqualStrings(
        "+12125550101 +12125550101 +12125550102 +12125550103 +12125550104 ",
        stub.sentPhones(&phones),
    );
    try std.testing.expectEqual(4, try texted(harness));
}

/// Deletes Ana with a database client while Messages has her text.
const Deleter = struct {
    harness: *Harness,

    fn run(context: *anyopaque) !void {
        const deleter: *Deleter = @ptrCast(@alignCast(context));
        try deleter.harness.exec("delete from guests where name = 'Ana Rivera'", .{});
    }
};

test "a guest deleted while Messages has their text stops the run in one line naming them" {
    const harness = try Harness.create();
    defer harness.destroy();
    try harness.seed();
    var deleter: Deleter = .{ .harness = harness };
    var stub: Stub = .{ .during = .{ .context = &deleter, .run = Deleter.run } };
    try std.testing.expect(!try sendInvites(harness, &stub, &.{ "dev", "Round 1", "--send" }));
    try std.testing.expectEqualStrings("wedding send-invites: texted Ana Rivera at " ++
        "+12125550101 and could not record it: their row was deleted while Messages had the " ++
        "text; stopped. A run again texts the rest\n", harness.err.written());
    try std.testing.expectEqual(1, stub.sent_count);
    try std.testing.expectEqual(0, try texted(harness));

    // The run stopped at Ana, and a run again texts the rest, each once.
    stub.during = null;
    try std.testing.expect(try sendInvites(harness, &stub, &.{ "dev", "Round 1", "--send" }));
    var phones: [8 * 13]u8 = undefined;
    try std.testing.expectEqualStrings(
        "+12125550101 +12125550102 +12125550103 +12125550104 ",
        stub.sentPhones(&phones),
    );
    try std.testing.expectEqual(3, try texted(harness));
}

/// A second `send-invites --send`, on a thread of its own, started during the first run's
/// first hand-off.
const Second = struct {
    harness: *Harness,
    memory: main.Memory,
    out: std.Io.Writer.Allocating,
    err: std.Io.Writer.Allocating,
    stub: Stub = .{},
    thread: ?std.Thread = null,
    result: anyerror!bool = false,
    /// Set when the run has ended, for a wait that gives up.
    done: std.atomic.Value(bool) = .init(false),

    fn start(context: *anyopaque) !void {
        const second: *Second = @ptrCast(@alignCast(context));
        second.thread = try std.Thread.spawn(.{}, runSecond, .{second});
        // Long enough, as a rule, for the second run to reach the guest the first is texting
        // and skip them.
        try std.testing.io.sleep(.fromMilliseconds(500), .awake);
    }

    /// Waits for the second run to end, once.
    fn join(second: *Second) void {
        const thread = second.thread orelse return;
        thread.join();
        second.thread = null;
    }

    fn runSecond(second: *Second) void {
        const context: env.Context = .{
            .io = std.testing.io,
            .gpa = gpa,
            .scratch = second.memory.freshScratch(),
            .environ_map = &second.harness.environ,
            .out = &second.out.writer,
            .err = &second.err.writer,
            .in = &second.harness.in,
            .buffers = &second.memory.buffers,
            .now = second.harness.now,
        };
        const args = &.{ "dev", "Round 1", "--send" };
        second.result = send_invites.run(context, args, second.stub.sender(), noPause);
        second.done.store(true, .release);
    }

    fn create(harness: *Harness) !*Second {
        const second = try gpa.create(Second);
        errdefer gpa.destroy(second);
        second.* = .{
            .harness = harness,
            .memory = undefined,
            .out = .init(gpa),
            .err = .init(gpa),
        };
        try second.memory.init(gpa);
        return second;
    }

    fn destroy(second: *Second) void {
        second.memory.deinit(gpa);
        second.err.deinit();
        second.out.deinit();
        gpa.destroy(second);
    }
};

/// Checks the two stubs between them texted each of the seed's four phones once.
fn expectEachTextedOnce(first: *const Stub, second: *const Stub) !void {
    var phones: [8 * 13]u8 = undefined;
    var all: [2 * 8 * 13]u8 = undefined;
    const first_phones = first.sentPhones(&phones);
    @memcpy(all[0..first_phones.len], first_phones);
    const both = all[0 .. first_phones.len + second.sentPhones(&phones).len];
    @memcpy(both[first_phones.len..], phones[0 .. both.len - first_phones.len]);
    for ([_][]const u8{ "+12125550101", "+12125550102", "+12125550103", "+12125550104" }) |phone| {
        std.testing.expectEqual(1, std.mem.count(u8, both, phone)) catch |err| {
            std.debug.print("texted: {s}\n", .{both});
            return err;
        };
    }
}

test "two send-invites runs at once text each guest once" {
    const harness = try Harness.create();
    defer harness.destroy();
    try harness.seed();
    const second = try Second.create(harness);
    defer second.destroy();
    var first: Stub = .{ .during = .{ .context = second, .run = Second.start } };
    const first_result = sendInvites(harness, &first, &.{ "dev", "Round 1", "--send" });
    second.join();
    try std.testing.expect(try first_result);
    // The second run fails exactly when it skipped Ana, whom the first was texting.
    const skipped = second.err.written();
    try std.testing.expectEqual(skipped.len == 0, try second.result);
    if (skipped.len > 0) try std.testing.expectEqualStrings("wedding send-invites: skipped 1 " ++
        "guest another run was texting; a run again texts any of them it did not\n", skipped);
    try expectEachTextedOnce(&first, &second.stub);
    try std.testing.expectEqual(4, try texted(harness));
}

/// Runs a second run to its end during the first run's hand-off to Ana, then ends the first
/// run's connection, the one holding Ana's send lock.
const TakeOver = struct {
    second: *Second,

    fn run(context: *anyopaque) !void {
        const take_over: *TakeOver = @ptrCast(@alignCast(context));
        const second = take_over.second;
        second.thread = try std.Thread.spawn(.{}, Second.runSecond, .{second});
        // At most 10 seconds, so a second run that waits on Ana's lock fails the test rather
        // than hanging it; the test joins it once the first run lets the lock go.
        for (0..1000) |_| {
            if (second.done.load(.acquire)) break;
            try std.testing.io.sleep(.fromMilliseconds(10), .awake);
        } else return error.SecondRunDidNotFinish;
        try second.harness.exec(
            \\select pg_terminate_backend(pid, 5000) from pg_locks
            \\where locktype = 'advisory' and classid::bigint = $1 and objid::bigint = 1
            \\  and database = (select oid from pg_database where datname = current_database())
        , .{@as(i64, db.load.send_lock_class)});
    }
};

test "a run skips a guest another run's send lock holds, and fails saying to run it again" {
    const harness = try Harness.create();
    defer harness.destroy();
    try harness.seed();
    const second = try Second.create(harness);
    defer second.destroy();
    var take_over: TakeOver = .{ .second = second };
    var first: Stub = .{ .during = .{ .context = &take_over, .run = TakeOver.run } };
    const args = &.{ "dev", "Round 1", "--send" };
    const first_result = send_invites.run(harness.context(), args, first.sender(), noPause);
    second.join();
    try expectEachTextedOnce(&first, &second.stub);
    try std.testing.expect(!try second.result);
    try expectContains(second.out.written(), "Another run is texting Ana Rivera; skipped.\n");
    try expectContains(second.out.written(), "Texted 3 guests.\n");
    try std.testing.expectEqualStrings("wedding send-invites: skipped 1 guest another run was " ++
        "texting; a run again texts any of them it did not\n", second.err.written());
    // The first run, its connection ended with Ana's text in Messages, records it on a fresh
    // one.
    try std.testing.expect(try first_result);
    try expectContains(harness.out.written(), "Texted 1 guest.\n");
    try std.testing.expectEqual(4, try texted(harness));
}

/// Changes Ana's row during her hand-off, as another run or an import could.
const ChangeAna = struct {
    harness: *Harness,
    sql: []const u8,

    fn run(context: *anyopaque) !void {
        const change: *ChangeAna = @ptrCast(@alignCast(context));
        try change.harness.exec(change.sql, .{});
    }
};

test "a record that finds the guest already texted says they may have been texted twice" {
    const harness = try Harness.create();
    defer harness.destroy();
    try harness.seed();
    var change: ChangeAna = .{ .harness = harness, .sql = "update guests set " ++
        "invite_sent_at = now() at time zone 'utc' where name = 'Ana Rivera'" };
    var stub: Stub = .{ .during = .{ .context = &change, .run = ChangeAna.run } };
    try std.testing.expect(!try sendInvites(harness, &stub, &.{ "dev", "Round 1", "--send" }));
    try std.testing.expectEqualStrings(
        "wedding send-invites: Ana Rivera may have been texted " ++
            "twice: another run recorded a text to them while Messages had this one\n" ++
            "wedding send-invites: 1 guest may have been texted twice, as each line above says\n",
        harness.err.written(),
    );
    try expectContains(harness.out.written(), "Texted 3 guests.\n");
    try std.testing.expectEqual(4, stub.sent_count);
}

test "a number changed during the hand-off is recorded as texted, with a warning to reset it" {
    const harness = try Harness.create();
    defer harness.destroy();
    try harness.seed();
    var change: ChangeAna = .{ .harness = harness, .sql = "update guests set " ++
        "phone = '+12125550199' where name = 'Ana Rivera'" };
    var stub: Stub = .{ .during = .{ .context = &change, .run = ChangeAna.run } };
    try std.testing.expect(try sendInvites(harness, &stub, &.{ "dev", "Round 1", "--send" }));
    try expectContains(harness.out.written(), "Warning: Ana Rivera's number changed while " ++
        "Messages had the text, which went to +12125550101; wedding reset-invite texts the " ++
        "new number.\n");
    try std.testing.expectEqual(4, try texted(harness));
}

// `wedding unlink-email`.

test "unlink-email lists the party's emails set since the guest's first session" {
    const harness = try Harness.create();
    defer harness.destroy();
    try seedAnswers(harness);
    const hour = std.time.us_per_hour;
    // Ana signed in at `first_session_at` and again two hours later. Luis's email is
    // unconfirmed; Mia's was confirmed an hour after Ana's first session.
    for ([_]i64{ 0, 2 * hour }, [_][]const u8{ "\\x01", "\\x02" }) |offset, token_hash| {
        const at = first_session_at.plus(offset).microseconds();
        try harness.exec(
            \\insert into sessions (guest_id, token_hash, verified, created_at, last_seen_at,
            \\  expires_at)
            \\values (1, $1::text::bytea, true, $2, $2, $2)
        , .{ token_hash, at });
    }
    try harness.exec(
        \\update guests set email = 'mia@example.com', email_verified_at = $1
        \\where name = 'Mia Rivera'
    , .{first_session_at.plus(hour).microseconds()});

    var expected: std.Io.Writer.Allocating = .init(gpa);
    defer expected.deinit();
    try expected.writer.writeAll(
        \\Ana Rivera has ana@example.com.
        \\Check these emails in Ana Rivera's party; Ana Rivera may have set them:
        \\  - Luis Rivera <luis@example.com>: unconfirmed
        \\  - Mia Rivera <mia@example.com>: confirmed 
    );
    try core.time.writeEventTime(&expected.writer, first_session_at.plus(hour));
    try expected.writer.writeAll("\nCheck the party's answers, plus-ones and message too, " ++
        "with wedding parties: a session this ends could have changed them.\n");
    const output = try harness.expectRun(changes.unlinkEmail, &.{
        "dev", "ana@example.com", "--apply",
    });
    try std.testing.expect(std.mem.startsWith(u8, output, expected.written()));
    try expectContains(output, "  - remove Ana Rivera (guest 1)'s email and its confirmation " ++
        "(1 row)\n");
    try expectContains(output, "  - sign Ana Rivera (guest 1) out everywhere (2 rows)\n");
    try std.testing.expectEqual(0, try harness.count(
        "select count(*) from sessions where revoked_at is null",
    ));
}

// Stored rows core refuses.

/// The commands of `prod_runs` that read the name of the Rivera household's Luis, given `dev`,
/// and so stop on one a database client set. `send-invites` reads only the guests it would
/// text, and the seed has texted Luis. `export` is run on its own, into a scratch directory.
const stops_on_rivera = [_][]const u8{
    "parties",      "unclaimed",    "link",     "import",
    "unlink-email", "reset-invite", "set-rsvp", "plus-one",
};

test "a command that meets a stored row core refuses stops before it prints, and changes nothing" {
    const harness = try Harness.create();
    defer harness.destroy();
    try seedAnswers(harness);
    try harness.exec("update guests set name = ' Luis Rivera' where name = 'Luis Rivera'", .{});
    const luis_id = try harness.count("select id from guests where name = ' Luis Rivera'");
    for (prod_runs) |prod_run| {
        if (std.mem.eql(u8, prod_run.name, "export")) continue;
        errdefer std.debug.print("command: {s}\n", .{prod_run.name});
        var args_buffer: [8][]const u8 = undefined;
        @memcpy(args_buffer[0..prod_run.args.len], prod_run.args);
        args_buffer[0] = "dev";
        // A list that spells the name right, which the import still does not take as a fix.
        if (std.mem.eql(u8, prod_run.name, "import")) args_buffer[1] = sample;
        const args = args_buffer[0..prod_run.args.len];
        const stops = for (stops_on_rivera) |name| {
            if (std.mem.eql(u8, name, prod_run.name)) break true;
        } else false;
        const before = try harness.hash();
        const ran = harness.run(prod_run.command, args);
        if (!stops) {
            // It reads no member of the party, so it goes on as it would.
            _ = try ran;
            continue;
        }
        try std.testing.expectError(error.StoredRowInvalid, ran);
        try std.testing.expectEqualStrings("", harness.out.written());
        try std.testing.expectEqualStrings("", harness.err.written());
        try std.testing.expectEqualStrings(&before, &(try harness.hash()));
        const found = db.check.lastInvalid();
        try std.testing.expectEqualStrings("guests", found.table);
        try std.testing.expectEqual(luis_id, found.id);
        try std.testing.expectEqualStrings("name", found.column);
        // The line `wedding` ends on, which never holds the value.
        var line: std.Io.Writer.Allocating = .init(gpa);
        defer line.deinit();
        const applying = std.mem.eql(u8, args[args.len - 1], "--apply");
        try main.writeStopped(&line.writer, .{
            .command = prod_run.name,
            .err = error.StoredRowInvalid,
            .invalid = found,
            .applying = applying,
        });
        try std.testing.expectEqual(1, std.mem.count(u8, line.written(), "\n"));
        try expectContains(line.written(), ": stopped: a stored row breaks core's rules: " ++
            "guests row ");
        try expectContains(line.written(), ", name; that column needs a value core accepts");
        try std.testing.expect(std.mem.find(u8, line.written(), "Luis") == null);
        if (applying) try expectContains(line.written(), "; nothing was changed\n");
    }

    // send-invites stops on a guest it would text before it prints or texts anyone. Ana, whose
    // lower id it reaches first, is untexted too, so a run that printed as it went would print
    // her text before it met Wei.
    try harness.exec("update guests set name = ' Wei Chen', invite_sent_at = null " ++
        "where name = 'Wei Chen'", .{});
    try harness.exec("update guests set invite_sent_at = null where name = 'Ana Rivera'", .{});
    try std.testing.expect(try harness.count("select id from guests where name = 'Ana Rivera'") <
        try harness.count("select id from guests where name = ' Wei Chen'"));
    for ([_][]const []const u8{
        &.{ "dev", "Round 1" },
        &.{ "dev", "Round 1", "--send" },
    }) |args| {
        const before = try harness.hash();
        const sent = harness.run(sendInvitesWithoutSender, args);
        try std.testing.expectError(error.StoredRowInvalid, sent);
        try std.testing.expectEqualStrings("", harness.out.written());
        try std.testing.expectEqualStrings("", harness.err.written());
        try std.testing.expectEqualStrings(&before, &(try harness.hash()));
        try std.testing.expectEqualStrings("name", db.check.lastInvalid().column);
    }

    // An export stops before it makes its file.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const export_conn = try harness.test_db.open();
    var session: env.Session = .{ .environment = env.get(.dev), .conn = export_conn };
    defer session.close();
    const at: reports.ExportAt = .{ .io = std.testing.io, .dir = tmp.dir, .file_name = "g.csv" };
    const context = harness.context();
    const outputs: reports.Outputs = .{ .out = context.out, .err = context.err };
    const export_args = .{ &session, at, outputs };
    const exported = db.connect.readTransaction(&session.conn, reports.writeExport, export_args);
    try std.testing.expectError(error.StoredRowInvalid, exported);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(std.testing.io, "g.csv", .{}));
    // The connection the export stopped on goes on answering.
    try std.testing.expect(db.connect.usable(&session.conn));
}

/// A command that prints a stored time, and the statement that stores it, with `{s}` for the
/// time.
const TimeRun = struct {
    command: Command,
    args: []const []const u8,
    sql: []const u8,
    column: []const u8,
    /// What the command prints of the earliest time the event's zone can show, when it shows it.
    shown: []const u8 = "",
};

const time_runs = [_]TimeRun{
    .{
        .command = changes.round,
        .args = &.{ "dev", "Round 1", "--open", "2027-01-10", "--apply" },
        .sql = "update invite_rounds set opens_at = {s} where name = 'Round 1'",
        .column = "opens_at",
    },
    .{
        .command = reports.outbox,
        .args = &.{"dev"},
        .sql = "update email_outbox set created_at = {s}",
        .column = "created_at",
        .shown = "2000-01-01 00:00:00 -04:00",
    },
    .{
        .command = changes.unlinkEmail,
        .args = &.{ "dev", "ana@example.com" },
        .sql = "update guests set email_verified_at = {s} where name = 'Luis Rivera'",
        .column = "email_verified_at",
    },
    .{
        .command = reports.parties,
        .args = &.{"dev"},
        .sql = "update guests set invite_sent_at = {s} where name = 'Priya Patel'",
        .column = "invite_sent_at",
    },
};

test "a stored time the event's zone cannot show stops each command that prints times" {
    const harness = try Harness.create();
    defer harness.destroy();
    try seedAnswers(harness);
    try harness.exec("insert into email_outbox (kind, to_email, subject, body_text, " ++
        "body_html, created_at) values ('login_code', 'ana@example.com', 's', 't', 'h', " ++
        "'2027-01-01')", .{});
    inline for (time_runs) |time_run| {
        errdefer std.debug.print("command: {s}\n", .{time_run.sql});
        var sql_buffer: [160]u8 = undefined;
        // In range in UTC, and before `time.timestamp_min` in the event's zone.
        const early = "'2000-01-01 03:59:59.999999'";
        try harness.exec(try std.fmt.bufPrint(&sql_buffer, time_run.sql, .{early}), .{});
        const before = try harness.hash();
        const ran = harness.run(time_run.command, time_run.args);
        try std.testing.expectError(error.StoredRowInvalid, ran);
        try std.testing.expectEqualStrings("", harness.out.written());
        try std.testing.expectEqualStrings(time_run.column, db.check.lastInvalid().column);
        try std.testing.expectEqualStrings(&before, &(try harness.hash()));
        // The first instant it can show is a time like any other.
        const first = "'2000-01-01 04:00'";
        try harness.exec(try std.fmt.bufPrint(&sql_buffer, time_run.sql, .{first}), .{});
        const printed = try harness.expectRun(time_run.command, time_run.args);
        try expectContains(printed, time_run.shown);
    }
}

test "a party past its listed limit stops unlink-email with the line the party loader gives" {
    const harness = try Harness.create();
    defer harness.destroy();
    try seedAnswers(harness);
    try harness.exec("insert into guests (party_id, name, invited_by) select party_id, " ++
        "'Guest ' || n, 'bride' from guests, generate_series(1, 14) n " ++
        "where name = 'Ana Rivera'", .{});
    const ran = harness.run(changes.unlinkEmail, &.{ "dev", "ana@example.com" });
    try std.testing.expectError(error.StoredRowInvalid, ran);
    const found = db.check.lastInvalid();
    try std.testing.expectEqualStrings("parties", found.table);
    try std.testing.expectEqualStrings("more listed guests than a party holds", found.column);
    try std.testing.expectEqual(.rule, found.kind);
    var line: std.Io.Writer.Allocating = .init(gpa);
    defer line.deinit();
    try main.writeStopped(&line.writer, .{
        .command = "unlink-email",
        .err = error.StoredRowInvalid,
        .invalid = found,
    });
    try expectContains(line.written(), "; the owner decides how to repair it\n");
    try std.testing.expect(std.mem.find(u8, line.written(), "database client") == null);
}

test "reset-invite repairs a stored invite_sent_at core refuses, as its stop line says" {
    const harness = try Harness.create();
    defer harness.destroy();
    try seedAnswers(harness);
    try harness.exec("update guests set invite_sent_at = 'infinity' where name = 'Wei Chen'", .{});
    try std.testing.expectError(error.StoredRowInvalid, harness.run(reports.parties, &.{"dev"}));
    var line: std.Io.Writer.Allocating = .init(gpa);
    defer line.deinit();
    try main.writeStopped(&line.writer, .{
        .command = "parties",
        .err = error.StoredRowInvalid,
        .invalid = db.check.lastInvalid(),
    });
    try expectContains(line.written(), ", invite_sent_at; wedding reset-invite --apply clears");
    const reset_args = [_][]const u8{ "dev", "Patel and Chen", "Wei Chen", "--apply" };
    _ = try harness.expectRun(changes.resetInvite, &reset_args);
    _ = try harness.expectRun(reports.parties, &.{"dev"});
}

test "a label that matches nothing stops on a stored label core refuses before it prints" {
    const harness = try Harness.create();
    defer harness.destroy();
    try seedAnswers(harness);
    // A refusal that printed as it read the labels would have printed the start of its line
    // before it met this one.
    try harness.exec("update parties set label = 'Patel and Chen ' " ++
        "where label = 'Patel and Chen'", .{});
    const ran = harness.run(reports.link, &.{ "dev", "rivera household", "Ana Rivera" });
    try std.testing.expectError(error.StoredRowInvalid, ran);
    try std.testing.expectEqualStrings("", harness.err.written());
    try std.testing.expectEqualStrings("label", db.check.lastInvalid().column);
}

test "a stored id below 1 names the id, and tells no one to change the column" {
    const harness = try Harness.create();
    defer harness.destroy();
    try seedAnswers(harness);
    try harness.exec("insert into guests (id, party_id, name, invited_by) " ++
        "overriding system value select 0, party_id, 'Zero', 'bride' from guests " ++
        "where name = 'Ana Rivera'", .{});
    const ran = harness.run(reports.link, &.{ "dev", "Rivera household", "Ana Rivera" });
    try std.testing.expectError(error.StoredRowInvalid, ran);
    var line: std.Io.Writer.Allocating = .init(gpa);
    defer line.deinit();
    try main.writeStopped(&line.writer, .{
        .command = "link",
        .err = error.StoredRowInvalid,
        .invalid = db.check.lastInvalid(),
    });
    try expectContains(line.written(), "guests row 0, id; this is not one value to correct; " ++
        "the owner decides how to repair it\n");
}

test "a change whose row changed while it ran stops with a line that says to run it again" {
    var line: std.Io.Writer.Allocating = .init(gpa);
    defer line.deinit();
    try main.writeStopped(&line.writer, .{
        .command = "import",
        .err = error.StoredRowInvalid,
        // Only `--apply` applies a change, so only it meets a row that changed.
        .applying = true,
        .invalid = .{ .table = "guests", .id = 7, .column = "set_guest_name", .kind = .missing },
    });
    try std.testing.expectEqualStrings("wedding import: stopped: a change found its row " ++
        "changed since it was loaded: guests row 7, set_guest_name; the row changed while " ++
        "the command ran; run it again, dry run first; nothing was changed\n", line.written());
    // A statement that changed no row and names none, such as an insert a trigger dropped,
    // rolled back too.
    line.clearRetainingCapacity();
    try main.writeStopped(&line.writer, .{
        .command = "import",
        .err = error.NoRowChanged,
        .applying = true,
    });
    try std.testing.expectEqualStrings("wedding import: stopped: NoRowChanged; " ++
        "nothing was changed\n", line.written());
}

// A row changed between two reads of one command.

const between_key: i64 = 0x7465_7374; // "test"

/// A view's rows wait, at the first read of them in a session, for the advisory lock
/// `runBetween` holds, then go on: the read's snapshot is taken by then.
const between_gate_sql = std.fmt.comptimePrint(
    \\create or replace function between_gate() returns boolean language plpgsql volatile as $$
    \\begin
    \\  if current_setting('wedding_test.gated', true) is null then
    \\    perform set_config('wedding_test.gated', 'yes', false);
    \\    perform pg_advisory_lock_shared({d});
    \\    perform pg_advisory_unlock_shared({d});
    \\  end if;
    \\  return true;
    \\end $$
, .{ between_key, between_key });

const between_waiting_sql = std.fmt.comptimePrint(
    \\select count(*) from pg_locks
    \\where locktype = 'advisory' and not granted and objid = {d}
    \\  and database = (select oid from pg_database where datname = current_database())
, .{between_key});

/// Where a database client's edit lands: while the command's first read of `table` waits
/// part-way. The edit names `<table>_rows` for that table's rows.
const Between = struct { table: []const u8, edit: []const u8 };

/// Runs a command with a database client's edit made and committed between its first read of
/// `at.table` and its next statement. In the test's own database, `at.table` becomes a view of
/// its rows, `<table>_rows`, whose first read in a session waits for a lock this holds.
fn runBetween(harness: *Harness, at: Between, command: Command, args: []const []const u8) !bool {
    try harness.exec(between_gate_sql, .{});
    var buffer: [256]u8 = undefined;
    try harness.exec(try std.fmt.bufPrint(&buffer,
        \\alter table {0s} rename to {0s}_rows;
        \\create view {0s} as select * from {0s}_rows where between_gate()
    , .{at.table}), .{});
    var editor = try harness.test_db.open();
    defer editor.deinit();
    _ = try editor.exec("select pg_advisory_lock($1)", .{between_key});
    var edited: anyerror!void = {};
    const thread = try std.Thread.spawn(.{}, editBetween, .{ &editor, at.edit, &edited });
    const ran = harness.run(command, args);
    thread.join();
    try edited;
    return ran;
}

fn editBetween(editor: *pg.Conn, edit: []const u8, edited: *anyerror!void) void {
    edited.* = editWhenWaiting(editor, edit);
    _ = editor.exec("select pg_advisory_unlock($1)", .{between_key}) catch |err| {
        edited.* = err;
    };
}

/// Makes the edit once the command waits on the gate, or fails after 10 seconds, so a test
/// whose command never reached it fails instead of passing untested.
fn editWhenWaiting(editor: *pg.Conn, edit: []const u8) !void {
    for (0..1000) |_| {
        if (try countRows(editor, between_waiting_sql) > 0) {
            _ = try editor.exec(edit, .{});
            return;
        }
        try std.testing.io.sleep(.fromMilliseconds(10), .awake);
    }
    return error.CommandNeverWaited;
}

test "a dry run plans from one snapshot when its party is deleted between two reads of it" {
    const harness = try Harness.create();
    defer harness.destroy();
    try seedAnswers(harness);
    // Deleted after `movingParty` read it by its label, before `party` reads it by its id.
    const at: Between = .{
        .table = "invite_rounds",
        .edit = "delete from parties where label = 'Patel and Chen'",
    };
    const args = &.{ "dev", "Patel and Chen", "Wei Chen", "no" };
    try std.testing.expect(try runBetween(harness, at, changes.setRsvp, args));
    try expectContains(harness.out.written(), "Wei Chen's answer is pending.\n" ++
        "Would change:\n  - set Wei Chen (guest 5)'s answer to no");
    try std.testing.expectEqual(0, try harness.count("select count(*) from parties " ++
        "where label = 'Patel and Chen'"));
}

test "a dry run plans from one snapshot when its guest is deleted between two reads of them" {
    const harness = try Harness.create();
    defer harness.destroy();
    try seedAnswers(harness);
    // Deleted after `party` read the party's guests, before `operatorGuest` reads Luis.
    const at: Between = .{
        .table = "guests",
        .edit = "delete from guests_rows where name = 'Luis Rivera'",
    };
    const args = &.{ "dev", "Rivera household", "Luis Rivera" };
    try std.testing.expect(try runBetween(harness, at, changes.resetInvite, args));
    try expectContains(harness.out.written(), "Luis Rivera was texted.\nWould change:\n");
}

test "a dry run plans from one snapshot when the email's guest is deleted between two reads" {
    const harness = try Harness.create();
    defer harness.destroy();
    try seedAnswers(harness);
    // Deleted after `emailGuest` found Luis by his email, before `recipient` reads his name.
    const at: Between = .{
        .table = "guests",
        .edit = "delete from guests_rows where name = 'Luis Rivera'",
    };
    const args = &.{ "dev", "luis@example.com" };
    try std.testing.expect(try runBetween(harness, at, changes.unlinkEmail, args));
    try expectContains(harness.out.written(), "Luis Rivera has luis@example.com.\n");
}

/// Runs `wedding import dev <sample> --apply` with `edit` committed while its read of the
/// parties waits, and checks it stops naming `expected`, in the line `main` prints for it.
fn expectImportStops(harness: *Harness, edit: []const u8, expected: db.check.Invalid) !void {
    const at: Between = .{ .table = "parties", .edit = edit };
    const args = &.{ "dev", sample, "--apply" };
    const ran = runBetween(harness, at, import_list.run, args);
    try std.testing.expectError(error.StoredRowInvalid, ran);
    const found = db.check.lastInvalid();
    try std.testing.expectEqualStrings(expected.table, found.table);
    try std.testing.expectEqualStrings(expected.column, found.column);
    try std.testing.expectEqual(expected.kind, found.kind);
    var line: std.Io.Writer.Allocating = .init(gpa);
    defer line.deinit();
    try main.writeStopped(&line.writer, .{
        .command = "import",
        .err = error.StoredRowInvalid,
        .applying = true,
        .invalid = found,
    });
    try expectContains(line.written(), "wedding import: stopped: a change found its row " ++
        "changed since it was loaded: ");
    try expectContains(line.written(), "; run it again, dry run first; nothing was changed\n");
}

test "an import whose party moves to a new round between its reads stops in one line" {
    const harness = try Harness.create();
    defer harness.destroy();
    try harness.seed();
    try expectImportStops(harness,
        \\insert into invite_rounds (name) values ('Round 9');
        \\update parties_rows set round_id = (select id from invite_rounds where name = 'Round 9')
        \\where label = 'Dana Brooks'
    , .{
        .table = "parties",
        .id = 0,
        .column = "round_id names a round made since the rounds were read",
        .kind = .missing,
    });
    // The list puts Dana Brooks in Round 2, and the import moved nothing back.
    try std.testing.expectEqual(1, try harness.count("select count(*) from parties p " ++
        "join invite_rounds r on r.id = p.round_id " ++
        "where p.label = 'Dana Brooks' and r.name = 'Round 9'"));
}

test "an import that meets a guest of a party made between its reads stops in one line" {
    const harness = try Harness.create();
    defer harness.destroy();
    try harness.seed();
    try expectImportStops(harness,
        \\insert into parties_rows (label, round_id) values ('Late party', 1);
        \\insert into guests (party_id, name, invited_by)
        \\values ((select id from parties_rows where label = 'Late party'), 'Late Guest', 'bride')
    , .{
        .table = "guests",
        .id = 0,
        .column = "party_id names a party made since the parties were read",
        .kind = .missing,
    });
}

// A row a database client holds, edits and commits while an `--apply` waits for it.

// A row lock's waiter waits on the holder's transaction id, a lock with no database, so the
// waiter is found by its session's database.
const lock_waiting_sql =
    \\select count(*) from pg_locks l join pg_stat_activity a on a.pid = l.pid
    \\where not l.granted and a.datname = current_database()
;

/// Runs a command with `--apply` while a database client's transaction has made `edit`,
/// committing it once the command waits for a row it holds.
fn runAgainstHeld(
    harness: *Harness,
    edit: []const u8,
    command: Command,
    args: []const []const u8,
) !bool {
    var holder = try harness.test_db.open();
    defer holder.deinit();
    // Outside any transaction, so each look at `pg_stat_activity` is fresh: a transaction
    // keeps the first one it took.
    var watcher = try harness.test_db.open();
    defer watcher.deinit();
    try holder.begin();
    _ = try holder.exec(edit, .{});
    var committed: anyerror!void = {};
    const held: Held = .{ .holder = &holder, .watcher = &watcher };
    const thread = try std.Thread.spawn(.{}, commitWhenWaiting, .{ held, &committed });
    const ran = harness.run(command, args);
    thread.join();
    try committed;
    return ran;
}

const Held = struct { holder: *pg.Conn, watcher: *pg.Conn };

/// Commits once another session waits on a lock, or rolls back after 10 seconds, so a test
/// whose command never waited fails instead of passing untested.
fn commitWhenWaiting(held: Held, committed: *anyerror!void) void {
    committed.* = waitThenCommit(held);
    if (committed.*) |_| {} else |_| db.connect.rollback(held.holder, null);
}

fn waitThenCommit(held: Held) !void {
    for (0..1000) |_| {
        if (try countRows(held.watcher, lock_waiting_sql) > 0) return held.holder.commit();
        try std.testing.io.sleep(.fromMilliseconds(10), .awake);
    }
    return error.CommandNeverWaited;
}

test "set-rsvp --apply waits for its party's lock, and a party deleted meanwhile is refused" {
    const harness = try Harness.create();
    defer harness.destroy();
    try seedAnswers(harness);
    const edit = "delete from parties where label = 'Patel and Chen'";
    const args = &.{ "dev", "Patel and Chen", "Wei Chen", "no", "--apply" };
    try std.testing.expect(!try runAgainstHeld(harness, edit, changes.setRsvp, args));
    try std.testing.expectEqualStrings("wedding set-rsvp: no party is labelled Patel and " ++
        "Chen\n", harness.err.written());
}

test "reset-invite --apply waits for its guest's lock, and a guest deleted meanwhile is refused" {
    const harness = try Harness.create();
    defer harness.destroy();
    try seedAnswers(harness);
    const edit = "delete from guests where name = 'Luis Rivera'";
    const args = &.{ "dev", "Rivera household", "Luis Rivera", "--apply" };
    try std.testing.expect(!try runAgainstHeld(harness, edit, changes.resetInvite, args));
    try std.testing.expectEqualStrings("wedding reset-invite: Rivera household lists nobody " ++
        "named Luis Rivera\n", harness.err.written());
}

test "unlink-email --apply waits for its guest's lock, and a guest deleted meanwhile is refused" {
    const harness = try Harness.create();
    defer harness.destroy();
    try seedAnswers(harness);
    const edit = "delete from guests where name = 'Luis Rivera'";
    const args = &.{ "dev", "luis@example.com", "--apply" };
    try std.testing.expect(!try runAgainstHeld(harness, edit, changes.unlinkEmail, args));
    try std.testing.expectEqualStrings("wedding unlink-email: no guest has the email " ++
        "luis@example.com\n", harness.err.written());
}
