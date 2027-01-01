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
const config_module = @import("config");
const programs = @import("programs");
const aws = @import("aws");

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
    /// How `prod` is reached: the real defaults, which a tunnel test points at a stub.
    prod: env.Prod = .{},

    fn create() !*Harness {
        const harness = try gpa.create(Harness);
        errdefer gpa.destroy(harness);
        harness.test_db = try TestDb.create(.{ .migrated = true });
        errdefer harness.test_db.destroy();
        // The test's own, for setting rows up and breaking them as a hand edit would; the
        // commands connect as the app's role, through DATABASE_URL.
        harness.conn = try harness.test_db.openOwner();
        errdefer harness.conn.deinit();
        harness.environ = try std.testing.environ.createMap(gpa);
        errdefer harness.environ.deinit();
        try db.testing.pointAt(&harness.environ, harness.test_db.name());
        try harness.memory.init(gpa);
        errdefer harness.memory.deinit(gpa);
        harness.out = .init(gpa);
        harness.err = .init(gpa);
        harness.in = .fixed("");
        harness.prod = .{};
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
            .prod = harness.prod,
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
    // The sample list: planned against the database, then not applied, since nobody types prod.
    .{
        .name = "import",
        .command = import_list.run,
        .args = &.{ "prod", sample, "--apply" },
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
    .{ .name = "tunnel", .command = env.holdTunnel, .args = &.{"prod"} },
};

/// A temporary directory holding `wedding-stub` as `aws` and `systemctl`, and the stub's state.
const StubDir = struct {
    tmp: std.testing.TmpDir,
    path_buffer: [std.fs.max_path_bytes]u8 = undefined,
    path_len: usize = 0,
    aws_buffer: [std.fs.max_path_bytes]u8 = undefined,
    aws_len: usize = 0,
    /// The CLI as `aws.Cli` takes it.
    argv: [1][]const u8 = undefined,

    fn create() !*StubDir {
        const io = std.testing.io;
        const stub = try gpa.create(StubDir);
        errdefer gpa.destroy(stub);
        stub.* = .{ .tmp = std.testing.tmpDir(.{}) };
        errdefer stub.tmp.cleanup();
        stub.path_len = try stub.tmp.dir.realPath(io, &stub.path_buffer);
        var program_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const program_len = try std.Io.Dir.cwd().realPathFile(io, programs.stub, &program_buffer);
        const program = program_buffer[0..program_len];
        try stub.tmp.dir.symLink(io, program, "aws", .{});
        try stub.tmp.dir.symLink(io, program, "systemctl", .{});
        try stub.tmp.dir.symLink(io, program, "ignore-sigchld", .{});
        try stub.tmp.dir.symLink(io, program, "block-sigalrm", .{});
        const aws_path = try std.fmt.bufPrint(&stub.aws_buffer, "{s}/aws", .{stub.path()});
        stub.aws_len = aws_path.len;
        stub.argv = .{stub.aws()};
        return stub;
    }

    fn destroy(stub: *StubDir) void {
        stub.tmp.cleanup();
        gpa.destroy(stub);
    }

    fn path(stub: *const StubDir) []const u8 {
        return stub.path_buffer[0..stub.path_len];
    }

    fn aws(stub: *const StubDir) []const u8 {
        return stub.aws_buffer[0..stub.aws_len];
    }

    fn write(stub: *StubDir, name: []const u8, data: []const u8) !void {
        try stub.tmp.dir.writeFile(std.testing.io, .{ .sub_path = name, .data = data });
    }

    fn remove(stub: *StubDir, name: []const u8) void {
        stub.tmp.dir.deleteFile(std.testing.io, name) catch |err| switch (err) {
            error.FileNotFound => {},
            else => std.debug.print("stub: cannot delete {s}: {t}\n", .{ name, err }),
        };
    }

    /// The file's contents, or "" when there is none.
    fn read(stub: *StubDir, name: []const u8, buffer: []u8) []const u8 {
        return stub.tmp.dir.readFile(std.testing.io, name, buffer) catch "";
    }

    /// How many sessions started and how many ended, by `sessions.log`.
    fn sessions(stub: *StubDir) !struct { started: u32, ended: u32 } {
        var buffer: [16 * 1024]u8 = undefined;
        const text = stub.read("sessions.log", &buffer);
        return .{
            .started = @intCast(std.mem.count(u8, text, "start ")),
            .ended = @intCast(std.mem.count(u8, text, "end ")),
        };
    }
};

/// SIGKILL to `child`'s process group, or to it alone when it leads none, and the wait for it,
/// which SIGKILL bounds. Every test that starts a program ends it so, as `Child.kill` sends
/// SIGTERM and then waits with no bound, so a program that ignored SIGTERM would hang the test.
fn endProgram(child: *std.process.Child) void {
    const pid = child.id orelse return;
    if (std.c.kill(-pid, .KILL) != 0) _ = std.c.kill(pid, .KILL);
    _ = child.wait(std.testing.io) catch |err| std.debug.print("end: {t}\n", .{err});
}

/// How `child` ended, waited for at most `seconds`. Past them it is ended with `endProgram`
/// and this fails, so a program that does not exit fails its test instead of hanging it.
fn waitWithin(child: *std.process.Child, seconds: u32) !std.process.Child.Term {
    const io = std.testing.io;
    const deadline: std.Io.Clock.Timestamp = .fromNow(io, .{
        .raw = .fromSeconds(seconds),
        .clock = .awake,
    });
    const term = try aws.reapBy(io, child.id.?, deadline) orelse {
        endProgram(child);
        return error.ProgramDidNotExit;
    };
    // Reaped, so what `Child.wait` would do after.
    for ([_]*?std.Io.File{ &child.stdin, &child.stdout, &child.stderr }) |file| {
        if (file.*) |open| open.close(io);
        file.* = null;
    }
    child.id = null;
    return term;
}

/// The parameters production's settings come from, as `aws ssm get-parameters` prints them,
/// the database on this machine's cluster.
fn parametersJson(buffer: []u8, passwords: [3][]const u8) ![]const u8 {
    return std.fmt.bufPrint(buffer,
        \\{{"Parameters": [
        \\ {{"Name": "/wedding/prod/database-host", "Type": "String", "Value": "localhost"}},
        \\ {{"Name": "/wedding/prod/owner-password", "Type": "SecureString", "Value": "{s}"}},
        \\ {{"Name": "/wedding/prod/app-password", "Type": "SecureString", "Value": "{s}"}},
        \\ {{"Name": "/wedding/prod/query-password", "Type": "SecureString", "Value": "{s}"}},
        \\ {{"Name": "/wedding/prod/secret-key", "Type": "SecureString", "Value": "{s}"}},
        \\ {{"Name": "/wedding/prod/resend-api-key", "Type": "SecureString", "Value": "{s}"}},
        \\ {{"Name": "/wedding/prod/email-from", "Type": "String",
        \\   "Value": "Ana and Sam <hi@wedding.example>"}},
        \\ {{"Name": "/wedding/prod/email-daily-cap", "Type": "String", "Value": "100"}}
        \\], "InvalidParameters": []}}
    , .{ passwords[0], passwords[1], passwords[2], test_secret_key, test_resend_key });
}

/// The owner's, which no operator command reads.
const test_password = "owner-password-only-a-stub-sees";
const test_secret_key = "5ec7e75ec7e75ec7e75ec7e75ec7e75ec7e75ec7e75ec7e75ec7e75ec7e75ec7";
const test_resend_key = "re_key-only-a-stub-sees";

/// Points `harness`'s `prod` at the stub, whose tunnel forwards to the test's database.
fn stubProd(harness: *Harness, stub: *StubDir) !void {
    var problem: config_module.Problem = undefined;
    const app_password = config_module.appPassword(&harness.environ, &problem).?;
    const query_password = config_module.queryPassword(&harness.environ, &problem).?;
    var json_buffer: [2048]u8 = undefined;
    const passwords = .{ test_password, app_password, query_password };
    try stub.write("parameters.json", try parametersJson(&json_buffer, passwords));
    try stub.write("instances.json", "[\"i-0123456789abcdef0\"]\n");
    var port_buffer: [8]u8 = undefined;
    const port = harness.test_db.options.connect.port.?;
    try stub.write("forward-port", try std.fmt.bufPrint(&port_buffer, "{d}", .{port}));
    harness.prod = .{
        .cli = .{ .argv = &stub.argv, .seconds_max = 5 },
        .ca_file = harness.environ.get("DATABASE_CA_FILE").?,
        .database = harness.test_db.name(),
    };
}

test "every command given prod goes through one tunnel, and closes it" {
    comptime {
        assert(prod_runs.len == main.operator_names.len);
        for (prod_runs, main.operator_names) |prod_run, name| {
            assert(std.mem.eql(u8, prod_run.name, name));
        }
    }
    const harness = try Harness.create();
    defer harness.destroy();
    const stub = try StubDir.create();
    defer stub.destroy();
    try stubProd(harness, stub);
    var exports: ExportNames = .{};
    try exports.record();
    defer exports.deleteNew();
    // Nothing reaches the database through `DATABASE_URL`: prod never reads it.
    try std.testing.expect(harness.environ.swapRemove("DATABASE_URL"));
    const before = try harness.hash();
    for (prod_runs, 1..) |prod_run, count| {
        _ = try harness.run(prod_run.command, prod_run.args);
        const sessions = try stub.sessions();
        std.testing.expectEqual(count, sessions.started) catch |err| {
            std.debug.print("{s}: {s}\n", .{ prod_run.name, harness.err.written() });
            return err;
        };
        try std.testing.expectEqual(count, sessions.ended);
        // Each `--apply` waited for `prod`, read the end of the input, and applied nothing.
        if (std.mem.endsWith(u8, prod_run.args[prod_run.args.len - 1], "--apply")) {
            const refused = harness.err.written();
            const waited = std.mem.find(u8, refused, "not applied") != null or
                std.mem.find(u8, refused, "wedding ") != null;
            try std.testing.expect(waited);
        }
    }
    try std.testing.expectEqualSlices(u8, &before, &(try harness.hash()));
    // The passwords went to the database in the login, and into no argument of any call, and
    // the owner's was never asked for.
    var calls_buffer: [64 * 1024]u8 = undefined;
    const calls = stub.read("calls.log", &calls_buffer);
    try std.testing.expect(std.mem.find(u8, calls, "password-not-a-secret") == null);
    try std.testing.expect(std.mem.find(u8, calls, "owner-password") == null);
    try expectContains(calls, "ssm start-session --region us-east-1 --target i-0123456789abcdef0");
}

test "a prod change goes through the tunnel once prod is typed, with no transaction open" {
    const harness = try Harness.create();
    defer harness.destroy();
    try harness.seed();
    const stub = try StubDir.create();
    defer stub.destroy();
    try stubProd(harness, stub);
    const args = [_][]const u8{ "prod", "Rivera household", "Ana Rivera", "yes", "--apply" };
    // Typed only once no session on the database has a transaction open, so the dry run the
    // operator confirms holds no transaction, and no lock, across the wait.
    const no_open_transaction =
        \\do $$ begin if exists (select 1 from pg_stat_activity where datname =
        \\current_database() and state like 'idle in transaction%') then
        \\raise exception 'a transaction is open across the wait'; end if; end $$
    ;
    var typed_buffer: [16]u8 = undefined;
    var typing: TypedAfterChange = .init(&harness.conn, no_open_transaction, &typed_buffer);
    var context = harness.context();
    context.in = &typing.reader;
    try std.testing.expect(try changes.setRsvp(context, &args));
    try std.testing.expect(typing.typed);
    try expectContains(harness.out.written(), "Type prod to apply this to prod: ");
    try std.testing.expectEqual(1, try harness.count("select count(*) from guests where " ++
        "name = 'Ana Rivera' and rsvp = 'yes'"));
    const sessions = try stub.sessions();
    try std.testing.expectEqual(1, sessions.started);
    try std.testing.expectEqual(1, sessions.ended);
}

test "a tunnel that cannot open or connect closes, and says why in one line" {
    const harness = try Harness.create();
    defer harness.destroy();
    const stub = try StubDir.create();
    defer stub.destroy();
    try stubProd(harness, stub);
    const report = [_][]const u8{"prod"};
    const Case = struct { setup: []const u8, value: []const u8, said: []const u8, started: u32 };
    const cases = [_]Case{
        .{ .setup = "aws-mode", .value = "fail", .said = "exited 254: An error occurred " ++
            "(AccessDeniedException)", .started = 0 },
        .{
            .setup = "aws-mode",
            .value = "silent",
            .said = "exited 0 and printed nothing",
            .started = 0,
        },
        .{ .setup = "aws-mode", .value = "signal", .said = "ended by SIGKILL", .started = 0 },
        .{ .setup = "aws-mode", .value = "realtime", .said = "ended by signal 40", .started = 0 },
        .{
            .setup = "aws-mode",
            .value = "flood",
            .said = "printed more than 65536 bytes",
            .started = 0,
        },
        .{ .setup = "instances.json", .value = "[]", .said = "no running server is named " ++
            "wedding-server in us-east-1", .started = 0 },
        .{
            .setup = "instances.json",
            .value = "[\"i-0123456789abcdef0\", \"i-0123456789abcdef1\"]",
            .said = "2 running servers are named wedding-server",
            .started = 0,
        },
        .{ .setup = "session-mode", .value = "die", .said = "the tunnel's session ended " ++
            "before it opened, exit 1", .started = 1 },
        // A comma would add parameters to the session's.
        .{ .setup = "parameters.json", .value =
        \\{"Parameters": [
        \\ {"Name": "/wedding/prod/database-host", "Type": "String",
        \\  "Value": "localhost,portNumber=1"},
        \\ {"Name": "/wedding/prod/app-password", "Type": "SecureString", "Value": "x"}
        \\], "InvalidParameters": []}
        , .said = "parameter /wedding/prod/database-host: not a host name", .started = 0 },
    };
    for (cases) |case| {
        stub.remove("sessions.log");
        try stub.write(case.setup, case.value);
        try std.testing.expect(!try harness.run(reports.report, &report));
        try expectContains(harness.err.written(), case.said);
        try std.testing.expectEqual(1, std.mem.count(u8, harness.err.written(), "\n"));
        try std.testing.expectEqual(case.started, (try stub.sessions()).started);
        stub.remove(case.setup);
        try stubProd(harness, stub);
    }
    // A session that started and then could not reach the database is ended.
    stub.remove("sessions.log");
    harness.prod.database = "wedding_no_such_database";
    try std.testing.expect(!try harness.run(reports.report, &report));
    try expectContains(harness.err.written(), "cannot connect through the tunnel");
    const sessions = try stub.sessions();
    try std.testing.expectEqual(1, sessions.started);
    try std.testing.expectEqual(1, sessions.ended);
    // No bundle: refused before any call.
    stub.remove("calls.log");
    harness.prod.ca_file = "data/no-such-bundle.pem";
    try std.testing.expect(!try harness.run(reports.report, &report));
    try expectContains(harness.err.written(), "CaFileUnreadable");
    var calls_buffer: [64]u8 = undefined;
    try std.testing.expectEqualStrings("", stub.read("calls.log", &calls_buffer));
}

test "wedding query prod logs in as the read-only role through the tunnel" {
    const harness = try Harness.create();
    defer harness.destroy();
    const stub = try StubDir.create();
    defer stub.destroy();
    try stubProd(harness, stub);
    const who = [_][]const u8{ "prod", "select current_user as who" };
    try std.testing.expectEqualStrings(
        "{\"who\":\"wedding_query\"}\n",
        try harness.expectRun(reports.query, &who),
    );
    const reload = [_][]const u8{ "prod", "select pg_reload_conf() as r" };
    try std.testing.expect(!try harness.run(reports.query, &reload));
    try expectContains(harness.err.written(), "permission denied for function pg_reload_conf");
    // dev too.
    const dev_who = [_][]const u8{ "dev", "select current_user as who" };
    try std.testing.expectEqualStrings(
        "{\"who\":\"wedding_query\"}\n",
        try harness.expectRun(reports.query, &dev_who),
    );
    const sessions = try stub.sessions();
    try std.testing.expectEqual(2, sessions.started);
    try std.testing.expectEqual(2, sessions.ended);
}

test "a signal to wedding ends the tunnel's whole session, the CLI and its plugin, and says so" {
    const harness = try Harness.create();
    defer harness.destroy();
    for ([_]std.posix.SIG{ .INT, .TERM, .HUP, .QUIT }) |signal| {
        expectTunnelEndedBy(harness, signal) catch |err| {
            std.debug.print("SIG{t}\n", .{signal});
            return err;
        };
    }
}

/// Runs `wedding tunnel prod` as the operator does, the stub as `aws` on `PATH`, from a
/// directory that passes for the repository's root, and sends it `signal` once the session
/// listens.
fn expectTunnelEndedBy(harness: *Harness, signal: std.posix.SIG) !void {
    const stub = try StubDir.create();
    defer stub.destroy();
    try stubProd(harness, stub);
    var child = try startWedding(harness, stub, &.{ "tunnel", "prod" }, .direct);
    defer endProgram(&child);
    const pids = try waitForSession(stub);
    // The session leads a group of its own, which `endProgram` does not reach.
    defer _ = std.c.kill(-pids.cli, .KILL);
    _ = std.c.kill(child.id.?, signal);
    const term = try waitWithin(&child, 30);
    // Both ended and were reaped before `wedding` exited. One left open is ended here.
    for ([_]std.posix.pid_t{ pids.cli, pids.plugin }) |pid| {
        if (std.c.kill(pid, @fromBackingInt(@intCast(0))) != 0) continue;
        _ = std.c.kill(pid, .KILL);
        return error.SessionLeftOpen;
    }
    var log_buffer: [4096]u8 = undefined;
    const said = stub.read("wedding.log", &log_buffer);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 130 }, term);
    var line_buffer: [96]u8 = undefined;
    try expectContains(said, try std.fmt.bufPrint(&line_buffer, "wedding: SIG{t}: closed the " ++
        "tunnel to prod and stopped\n", .{signal}));
    // The plugin was sent SIGINT, which has the real one end the session in AWS, and the CLI,
    // which ignores it, ended when the plugin did.
    var sessions_buffer: [1024]u8 = undefined;
    const sessions = stub.read("sessions.log", &sessions_buffer);
    try expectContains(sessions, try std.fmt.bufPrint(&line_buffer, "end {d} SIGINT\n", .{
        pids.plugin,
    }));
}

test "a signal to a prod command before its session starts ends it, exit 130, with no line" {
    const harness = try Harness.create();
    defer harness.destroy();
    for ([_]std.posix.SIG{ .INT, .TERM, .HUP, .QUIT }) |signal| {
        const stub = try StubDir.create();
        defer stub.destroy();
        try stubProd(harness, stub);
        try stub.write("aws-mode", "hang");
        var child = try startWedding(harness, stub, &.{ "report", "prod" }, .direct);
        defer endProgram(&child);
        // `wedding` waits on `aws ec2 describe-instances`, with no session yet.
        var pid_buffer: [16]u8 = undefined;
        const hung = for (0..200) |_| {
            const text = stub.read("hang.pid", &pid_buffer);
            if (text.len > 0) break try std.fmt.parseInt(std.posix.pid_t, text, 10);
            try std.testing.io.sleep(.fromMilliseconds(50), .awake);
        } else return error.StubNeverCalled;
        defer _ = std.c.kill(hung, .KILL);
        _ = std.c.kill(child.id.?, signal);
        const term = try waitWithin(&child, 10);
        try std.testing.expectEqual(std.process.Child.Term{ .exited = 130 }, term);
        var log_buffer: [4096]u8 = undefined;
        try std.testing.expectEqualStrings("", stub.read("wedding.log", &log_buffer));
        try std.testing.expectEqual(0, (try stub.sessions()).started);
    }
}

test "a login through a tunnel whose far end says nothing is cut at its bound, tunnel closed" {
    const harness = try Harness.create();
    defer harness.destroy();
    // Started with SIGALRM blocked too, as a parent can hand it down.
    for ([_]Start{ .direct, .sigalrm_blocked }) |start| {
        expectLoginCut(harness, start) catch |err| {
            std.debug.print("started {t}\n", .{start});
            return err;
        };
    }
}

fn expectLoginCut(harness: *Harness, start: Start) !void {
    const stub = try StubDir.create();
    defer stub.destroy();
    try stubProd(harness, stub);
    try stub.write("session-mode", "mute");
    var child = try startWedding(harness, stub, &.{ "report", "prod" }, start);
    defer endProgram(&child);
    const pids = try waitForSession(stub);
    defer _ = std.c.kill(-pids.cli, .KILL);
    const term = try waitWithin(&child, limits.tunnel_login_seconds_max + 15);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 1 }, term);
    var log_buffer: [4096]u8 = undefined;
    const said = stub.read("wedding.log", &log_buffer);
    try expectContains(said, "wedding: prod: no login through the tunnel in 20 seconds");
    try std.testing.expectEqual(1, std.mem.count(u8, said, "\n"));
    for ([_]std.posix.pid_t{ pids.cli, pids.plugin }) |pid| {
        if (std.c.kill(pid, @fromBackingInt(@intCast(0))) != 0) continue;
        _ = std.c.kill(pid, .KILL);
        return error.SessionLeftOpen;
    }
    var sessions_buffer: [1024]u8 = undefined;
    var line_buffer: [64]u8 = undefined;
    try expectContains(stub.read("sessions.log", &sessions_buffer), try std.fmt.bufPrint(
        &line_buffer,
        "end {d} SIGINT\n",
        .{pids.plugin},
    ));
}

test "a signal while the login's timeout closes the session ends the command, 130, its line alone" {
    const harness = try Harness.create();
    defer harness.destroy();
    const stub = try StubDir.create();
    defer stub.destroy();
    try stubProd(harness, stub);
    // Its plugin ignores SIGINT, so the timeout's close waits
    // `limits.tunnel_interrupt_seconds_max` before SIGTERM ends it.
    try stub.write("session-mode", "mute-stubborn");
    var child = try startWedding(harness, stub, &.{ "report", "prod" }, .direct);
    defer endProgram(&child);
    const pids = try waitForSession(stub);
    defer _ = std.c.kill(-pids.cli, .KILL);
    comptime assert(limits.tunnel_interrupt_seconds_max >= 4);
    // The timeout fires about `tunnel_login_seconds_max` after the session listens; this
    // comes in the middle of its close.
    try std.testing.io.sleep(.fromSeconds(limits.tunnel_login_seconds_max + 2), .awake);
    _ = std.c.kill(child.id.?, .TERM);
    const term = try waitWithin(&child, 30);
    var log_buffer: [4096]u8 = undefined;
    const said = stub.read("wedding.log", &log_buffer);
    std.testing.expectEqual(std.process.Child.Term{ .exited = 130 }, term) catch |err| {
        std.debug.print("said: {s}\n", .{said});
        return err;
    };
    try expectContains(said, "wedding: SIGTERM: closed the tunnel to prod and stopped\n");
    try std.testing.expect(std.mem.find(u8, said, "no login") == null);
    for ([_]std.posix.pid_t{ pids.cli, pids.plugin }) |pid| {
        try std.testing.expect(std.c.kill(pid, @fromBackingInt(@intCast(0))) != 0);
    }
}

test "an aws call that does not end is cut at its bound, in wedding as built" {
    // Run as the built program, so a bound that fails hangs only it, which `waitWithin` ends
    // and fails. It is `limits.aws_call_seconds_max`, so the three run at once.
    const harness = try Harness.create();
    defer harness.destroy();
    // `hang` answers nothing, `linger` closes its output and never exits, `ignore-term` does
    // that and ignores SIGTERM too, so only SIGKILL ends it.
    const modes = [_][]const u8{ "hang", "linger", "ignore-term" };
    var stubs: [modes.len]*StubDir = undefined;
    var children: [modes.len]std.process.Child = undefined;
    var started: usize = 0;
    defer for (stubs[0..started], children[0..started]) |stub, *child| {
        endProgram(child);
        var pid_buffer: [16]u8 = undefined;
        const text = stub.read("hang.pid", &pid_buffer);
        if (std.fmt.parseInt(std.posix.pid_t, text, 10)) |pid| {
            _ = std.c.kill(pid, .KILL);
        } else |_| {}
        stub.destroy();
    };
    for (modes, &stubs, &children) |mode, *stub, *child| {
        stub.* = try StubDir.create();
        errdefer stub.*.destroy();
        try stubProd(harness, stub.*);
        try stub.*.write("aws-mode", mode);
        child.* = try startWedding(harness, stub.*, &.{ "report", "prod" }, .direct);
        started += 1;
    }
    for (modes, stubs, &children) |mode, stub, *child| {
        const term = waitWithin(child, limits.aws_call_seconds_max + 20) catch |err| {
            std.debug.print("aws-mode {s}\n", .{mode});
            return err;
        };
        try std.testing.expectEqual(std.process.Child.Term{ .exited = 1 }, term);
        var log_buffer: [4096]u8 = undefined;
        const said = stub.read("wedding.log", &log_buffer);
        try expectContains(said, "aws ec2 describe-instances: no answer after 60 seconds");
        try std.testing.expectEqual(1, std.mem.count(u8, said, "\n"));
        // Ended and reaped before `wedding` exited.
        var pid_buffer: [16]u8 = undefined;
        const text = stub.read("hang.pid", &pid_buffer);
        if (text.len > 0) {
            const pid = try std.fmt.parseInt(std.posix.pid_t, text, 10);
            try std.testing.expect(std.c.kill(pid, @fromBackingInt(@intCast(0))) != 0);
        }
    }
}

test "a reconnect after a text whose login gets no answer is one failed try, and the run says so" {
    const harness = try Harness.create();
    defer harness.destroy();
    try harness.seed();
    const stub = try StubDir.create();
    defer stub.destroy();
    try stubProd(harness, stub);
    // The command runs in this process: should its fault come back and end the process, its
    // sessions go too, so the test fails instead of leaving them holding the runner's output.
    try stub.write("die-with-parent", "");
    harness.in = .fixed("prod\n");
    // A fake Messages, which texts nobody. As it takes the first text, the command's
    // connection drops and every session after answers nothing.
    var muter: Muter = .{ .harness = harness, .stub = stub };
    var sender: Stub = .{ .during = .{ .context = &muter, .run = Muter.run } };
    retry_waits_count = 0;
    try std.testing.expect(!try sendInvites(harness, &sender, &.{ "prod", "Round 1", "--send" }));
    const err = harness.err.written();
    std.testing.expect(std.mem.startsWith(u8, err, "wedding send-invites: texted Ana " ++
        "Rivera at +12125550101 and could not record it (")) catch |e| {
        std.debug.print("said: {s}\n", .{err});
        return e;
    };
    try expectContains(err, ", 3 tries); stopped. A run again would text them again");
    // The reconnects' own lines go nowhere: no advice to run it again.
    try std.testing.expectEqual(1, std.mem.countScalar(u8, err, '\n'));
    try std.testing.expectEqual(1, sender.sent_count);
    try std.testing.expectEqual(0, try texted(harness));
    // The first session and the two the reconnects opened, each ended.
    const sessions = try stub.sessions();
    try std.testing.expectEqual(3, sessions.started);
    try std.testing.expectEqual(3, sessions.ended);
}

/// Drops every connection to the test's database but the harness's own, and has each session
/// opened after accept and say nothing.
const Muter = struct {
    harness: *Harness,
    stub: *StubDir,

    fn run(context: *anyopaque) !void {
        const muter: *Muter = @ptrCast(@alignCast(context));
        try muter.stub.write("session-mode", "mute");
        try muter.harness.exec("select pg_terminate_backend(pid, 5000) from pg_stat_activity " ++
            "where datname = current_database() and pid <> pg_backend_pid()", .{});
    }
};

test "wedding started with SIGCHLD ignored reads each aws call's exit as it does without" {
    const harness = try Harness.create();
    defer harness.destroy();
    for ([_][]const u8{ "", "realtime" }) |mode| {
        const stub = try StubDir.create();
        defer stub.destroy();
        try stubProd(harness, stub);
        if (mode.len > 0) try stub.write("aws-mode", mode);
        // `tunnel` makes both calls and opens the session, and logs in to no database.
        var child = try startWedding(harness, stub, &.{ "tunnel", "prod" }, .sigchld_ignored);
        defer endProgram(&child);
        var session_group: std.posix.pid_t = 0;
        defer if (session_group != 0) {
            _ = std.c.kill(-session_group, .KILL);
        };
        if (mode.len == 0) {
            session_group = (try waitForSession(stub)).cli;
            // The end of its input closes the tunnel.
            child.stdin.?.close(std.testing.io);
            child.stdin = null;
        }
        const term = try waitWithin(&child, 30);
        var log_buffer: [16 * 1024]u8 = undefined;
        const said = stub.read("wedding.log", &log_buffer);
        if (mode.len == 0) {
            std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, term) catch |err| {
                std.debug.print("{s}\n", .{said});
                return err;
            };
            try expectContains(said, "tunnel: closed\n");
            try std.testing.expectEqual(1, (try stub.sessions()).ended);
        } else {
            try std.testing.expectEqual(std.process.Child.Term{ .exited = 1 }, term);
            try expectContains(said, "ended by signal 40");
        }
    }
}

/// How a test starts a program: itself, or through one of the stub's launchers.
const Start = enum {
    direct,
    sigchld_ignored,
    sigalrm_blocked,

    fn launcher(start: Start) ?[]const u8 {
        return switch (start) {
            .direct => null,
            .sigchld_ignored => "ignore-sigchld",
            .sigalrm_blocked => "block-sigalrm",
        };
    }
};

/// Starts the built `wedding` with `args` as the operator does, the stub as `aws` on `PATH`,
/// from the stub's directory, which passes for the repository's root, its output in
/// `wedding.log` there and its input held open, as `start` says. The caller ends it with
/// `endProgram`.
fn startWedding(
    harness: *Harness,
    stub: *StubDir,
    args: []const []const u8,
    start: Start,
) !std.process.Child {
    const io = std.testing.io;
    try stub.write("build.zig.zon", "");
    try stub.write(".gitignore", "/.dev/\n");
    try stub.tmp.dir.createDirPath(io, "data");
    var ca_buffer: [64 * 1024]u8 = undefined;
    const ca_file = harness.environ.get("DATABASE_CA_FILE").?;
    try stub.write(env.prod_ca_file, try std.Io.Dir.cwd().readFile(io, ca_file, &ca_buffer));
    var environ = try harness.environ.clone(gpa);
    defer environ.deinit();
    var path_buffer: [8192]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buffer, "{s}:{s}", .{
        stub.path(),
        environ.get("PATH") orelse "",
    });
    try environ.put("PATH", path);
    try environ.put("WEDDING_STUB_DIR", stub.path());
    const log = try stub.tmp.dir.createFile(io, "wedding.log", .{});
    defer log.close(io);
    // It runs in the stub's directory, where the build's relative path would not reach it.
    var program_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const program_len = try std.Io.Dir.cwd().realPathFile(io, programs.wedding, &program_buffer);
    var argv_buffer: [8][]const u8 = undefined;
    var argv: std.ArrayList([]const u8) = .initBuffer(&argv_buffer);
    var via_buffer: [std.fs.max_path_bytes]u8 = undefined;
    if (start.launcher()) |name| argv.appendAssumeCapacity(
        try std.fmt.bufPrint(&via_buffer, "{s}/{s}", .{ stub.path(), name }),
    );
    argv.appendAssumeCapacity(program_buffer[0..program_len]);
    argv.appendSliceAssumeCapacity(args);
    return std.process.spawn(io, .{
        .argv = argv.items,
        .cwd = .{ .path = stub.path() },
        .environ_map = &environ,
        // Held open, so a tunnel waits for a signal or the end of its input.
        .stdin = .pipe,
        .stdout = .{ .file = log },
        .stderr = .{ .file = log },
        // A group of its own, with the `aws` calls it makes, which `endProgram` ends whole.
        .pgid = 0,
    });
}

/// The session's two pids, once its plugin listens.
fn waitForSession(stub: *StubDir) !struct { cli: std.posix.pid_t, plugin: std.posix.pid_t } {
    for (0..200) |_| {
        var buffer: [1024]u8 = undefined;
        const text = stub.read("sessions.log", &buffer);
        const cli = pidAfter(text, "cli ");
        const plugin = pidAfter(text, "start ");
        if (cli != null and plugin != null) {
            // The plugin writes its line before it listens; a connection says it listens.
            const port = stubListenPort(stub) orelse return error.NoPort;
            const address = try std.Io.net.IpAddress.parse("127.0.0.1", port);
            if (address.connect(std.testing.io, .{ .mode = .stream })) |stream| {
                stream.close(std.testing.io);
                return .{ .cli = cli.?, .plugin = plugin.? };
            } else |_| {}
        }
        try std.testing.io.sleep(.fromMilliseconds(50), .awake);
    }
    return error.SessionNeverListened;
}

fn pidAfter(text: []const u8, prefix: []const u8) ?std.posix.pid_t {
    const start = std.mem.find(u8, text, prefix) orelse return null;
    const rest = text[start + prefix.len ..];
    const end = std.mem.findScalar(u8, rest, '\n') orelse return null;
    return std.fmt.parseInt(std.posix.pid_t, rest[0..end], 10) catch null;
}

/// The `localPortNumber` the stub's session was started with, from `calls.log`.
fn stubListenPort(stub: *StubDir) ?u16 {
    var buffer: [8192]u8 = undefined;
    const calls = stub.read("calls.log", &buffer);
    const prefix = "localPortNumber=";
    const start = std.mem.find(u8, calls, prefix) orelse return null;
    const rest = calls[start + prefix.len ..];
    const end = std.mem.findAny(u8, rest, " \n") orelse return null;
    return std.fmt.parseInt(u16, rest[0..end], 10) catch null;
}

test "dev refuses a DATABASE_URL naming another database than the owner's URL it checked" {
    const harness = try Harness.create();
    defer harness.destroy();
    // The owner's URL names this test's database on this checkout's cluster; DATABASE_URL
    // names the seeded one beside it, and then a port nothing of ours runs on.
    const url = try gpa.dupe(u8, harness.environ.get("DATABASE_URL").?);
    defer gpa.free(url);
    var other: [limits.database_url_bytes_max]u8 = undefined;
    const name = harness.test_db.name();
    const at = std.mem.find(u8, url, name).?;
    const port = harness.test_db.options.connect.port.?;
    var port_buffer: [2][16]u8 = undefined;
    const wrong = [_][]const u8{
        try std.fmt.bufPrint(&other, "{s}wedding{s}", .{ url[0..at], url[at + name.len ..] }),
        try std.mem.replaceOwned(
            u8,
            gpa,
            url,
            try std.fmt.bufPrint(&port_buffer[0], ":{d}/", .{port}),
            try std.fmt.bufPrint(&port_buffer[1], ":{d}/", .{port - 1}),
        ),
    };
    defer gpa.free(wrong[1]);
    try std.testing.expect(!std.mem.eql(u8, wrong[1], url));
    for (wrong) |database_url| {
        try harness.environ.put("DATABASE_URL", database_url);
        for ([_]Command{ reports.report, reports.query }, [_][]const []const u8{
            &.{"dev"},
            &.{ "dev", "select 1 as one" },
        }) |command, args| {
            try std.testing.expect(!try harness.run(command, args));
            try std.testing.expectEqualStrings("wedding: dev reaches only this checkout's " ++
                "development cluster; DATABASE_URL must name the host, port and database " ++
                "DATABASE_OWNER_URL does\n", harness.err.written());
            try std.testing.expectEqualStrings("", harness.out.written());
            harness.err.clearRetainingCapacity();
        }
    }
}

/// The names in `data/exports/` before a test, so it deletes only the exports it wrote.
const ExportNames = struct {
    buffer: [64][128]u8 = undefined,
    lens: [64]usize = undefined,
    count: usize = 0,

    fn record(names: *ExportNames) !void {
        const cwd = std.Io.Dir.cwd();
        var dir = cwd.openDir(std.testing.io, "data/exports", .{ .iterate = true }) catch return;
        defer dir.close(std.testing.io);
        var entries = dir.iterate();
        while (try entries.next(std.testing.io)) |entry| {
            const full = names.count == names.buffer.len;
            if (full or entry.name.len > 128) return error.TooManyExports;
            @memcpy(names.buffer[names.count][0..entry.name.len], entry.name);
            names.lens[names.count] = entry.name.len;
            names.count += 1;
        }
    }

    fn had(names: *const ExportNames, name: []const u8) bool {
        for (0..names.count) |index| {
            if (std.mem.eql(u8, names.buffer[index][0..names.lens[index]], name)) return true;
        }
        return false;
    }

    fn deleteNew(names: *const ExportNames) void {
        const io = std.testing.io;
        var dir = std.Io.Dir.cwd().openDir(io, "data/exports", .{ .iterate = true }) catch return;
        defer dir.close(io);
        var entries = dir.iterate();
        var doomed: [8][128]u8 = undefined;
        var doomed_lens: [8]usize = undefined;
        var doomed_count: usize = 0;
        while (entries.next(io) catch null) |entry| {
            const new_export = std.mem.startsWith(u8, entry.name, "prod-guests-");
            if (names.had(entry.name) or !new_export) continue;
            if (doomed_count == doomed.len) break;
            @memcpy(doomed[doomed_count][0..entry.name.len], entry.name);
            doomed_lens[doomed_count] = entry.name.len;
            doomed_count += 1;
        }
        for (doomed[0..doomed_count], doomed_lens[0..doomed_count]) |*name, len| {
            dir.deleteFile(io, name[0..len]) catch |err|
                std.debug.print("cannot delete data/exports/{s}: {t}\n", .{ name[0..len], err });
        }
    }
};

test "the stub stands in for aws and systemctl in tests alone: it is never installed" {
    const io = std.testing.io;
    try std.testing.expectError(
        error.FileNotFound,
        std.Io.Dir.cwd().access(io, "zig-out/bin/wedding-stub", .{}),
    );
    try std.testing.expect(std.mem.find(u8, programs.stub, "zig-out") == null);
}

/// `wedding-release` run as the deploy runs it, with `aws` and `systemctl` the stub's.
const Release = struct {
    stub: *StubDir,
    environ: std.process.Environ.Map,

    /// The server's environment, as production's service has it, plus the stub's directory
    /// first on `PATH`.
    fn create(harness: *Harness, port: u16) !Release {
        const stub = try StubDir.create();
        errdefer stub.destroy();
        var environ = try harness.environ.clone(gpa);
        errdefer environ.deinit();
        var path_buffer: [8192]u8 = undefined;
        const path = try std.fmt.bufPrint(&path_buffer, "{s}:{s}", .{
            stub.path(),
            environ.get("PATH") orelse "",
        });
        try environ.put("PATH", path);
        try environ.put("WEDDING_STUB_DIR", stub.path());
        var port_buffer: [8]u8 = undefined;
        try environ.put("LISTEN_PORT", try std.fmt.bufPrint(&port_buffer, "{d}", .{port}));
        var url_buffer: [64]u8 = undefined;
        const base_url = try std.fmt.bufPrint(&url_buffer, "http://localhost:{d}", .{port});
        try environ.put("BASE_URL", base_url);
        // The server runs in its release's directory, as the service does.
        var ca_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const ca_len = try std.Io.Dir.cwd().realPathFile(
            std.testing.io,
            environ.get("DATABASE_CA_FILE").?,
            &ca_buffer,
        );
        try environ.put("DATABASE_CA_FILE", ca_buffer[0..ca_len]);
        for ([_][]const u8{
            "DATABASE_OWNER_URL",
            "DATABASE_APP_PASSWORD",
            "DATABASE_QUERY_PASSWORD",
        }) |variable| _ = environ.swapRemove(variable);
        return .{ .stub = stub, .environ = environ };
    }

    /// Stops the server the stub's last restart started, as systemd would.
    fn destroy(release: *Release) void {
        var pid_buffer: [16]u8 = undefined;
        const text = std.mem.trim(u8, release.stub.read("server.pid", &pid_buffer), " \n");
        if (std.fmt.parseInt(std.posix.pid_t, text, 10)) |pid| {
            _ = std.c.kill(pid, .KILL);
        } else |_| {}
        release.environ.deinit();
        release.stub.destroy();
    }

    const Ran = struct {
        code: u8,
        stdout: []const u8,
        stderr: []const u8,

        fn deinit(ran: Ran) void {
            gpa.free(ran.stdout);
            gpa.free(ran.stderr);
        }
    };

    fn run(release: *Release, args: []const []const u8) !Ran {
        return release.runStarted(.direct, args);
    }

    fn runStarted(release: *Release, start: Start, args: []const []const u8) !Ran {
        var argv_buffer: [24][]const u8 = undefined;
        var argv: std.ArrayList([]const u8) = .initBuffer(&argv_buffer);
        var via_buffer: [std.fs.max_path_bytes]u8 = undefined;
        if (start.launcher()) |name| {
            argv.appendAssumeCapacity(try release.at(&via_buffer, name));
        }
        argv.appendAssumeCapacity(programs.release);
        argv.appendSliceAssumeCapacity(args);
        // Bounded as `aws.runBounded` bounds it, SIGKILL at the end: `std.process.run` sends
        // SIGTERM at its timeout and then waits with no bound.
        const result = try aws.runBounded(std.testing.io, argv.items, gpa, .{
            .stdout_bytes_max = 1024 * 1024,
            .stderr_bytes_max = 1024 * 1024,
            .seconds_max = 120,
            .environ_map = &release.environ,
        });
        const code = switch (result.term) {
            .exited => |code| code,
            else => 255,
        };
        return .{ .code = code, .stdout = result.stdout, .stderr = result.stderr };
    }

    /// The path in the stub's directory named `name`, for an argument.
    fn at(release: *const Release, buffer: []u8, name: []const u8) ![]const u8 {
        return std.fmt.bufPrint(buffer, "{s}/{s}", .{ release.stub.path(), name });
    }
};

/// No secret the stub's Parameter Store holds appears in `text`.
fn expectNoSecret(text: []const u8, harness: *Harness) !void {
    var problem: config_module.Problem = undefined;
    const secrets = [_][]const u8{
        test_password,
        test_secret_key,
        test_resend_key,
        config_module.appPassword(&harness.environ, &problem).?,
        config_module.queryPassword(&harness.environ, &problem).?,
    };
    for (secrets) |secret| {
        if (std.mem.find(u8, text, secret) != null) {
            std.debug.print("a secret was printed: {s}\n", .{text});
            return error.SecretPrinted;
        }
    }
}

test "sync-env writes the service's file and the owner's, each 0600, and prints no value" {
    const harness = try Harness.create();
    defer harness.destroy();
    var release = try Release.create(harness, 1);
    defer release.destroy();
    var prod_stub = release.stub;
    try stubProd(harness, prod_stub);
    var service_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const service_path = try release.at(&service_buffer, "env");
    var owner_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const owner_path = try release.at(&owner_buffer, "owner.env");
    const args = [_][]const u8{
        "sync-env",
        "--output",
        service_path,
        "--owner-output",
        owner_path,
    };
    // Started with SIGCHLD ignored, it reads each `aws` call's exit as it does without.
    const ignored = try release.runStarted(.sigchld_ignored, &args);
    defer ignored.deinit();
    try std.testing.expectEqualStrings("", ignored.stderr);
    try std.testing.expectEqual(0, ignored.code);
    const ran = try release.run(&args);
    defer ran.deinit();
    try std.testing.expectEqual(0, ran.code);
    try expectNoSecret(ran.stdout, harness);
    try expectNoSecret(ran.stderr, harness);
    var calls_buffer: [16 * 1024]u8 = undefined;
    try expectNoSecret(prod_stub.read("calls.log", &calls_buffer), harness);

    const io = std.testing.io;
    var service_text: [8192]u8 = undefined;
    const service = try prod_stub.tmp.dir.readFile(io, "env", &service_text);
    var owner_text: [8192]u8 = undefined;
    const owner = try prod_stub.tmp.dir.readFile(io, "owner.env", &owner_text);
    for ([_][]const u8{ "env", "owner.env" }) |name| {
        const stat = try prod_stub.tmp.dir.statFile(io, name, .{});
        try std.testing.expectEqual(0o600, stat.permissions.toMode() & 0o777);
    }
    // The service logs in as the app's role and holds nothing that can change the schema.
    try std.testing.expect(std.mem.find(u8, service, "DATABASE_URL=postgresql://wedding_app:") !=
        null);
    try std.testing.expect(std.mem.find(u8, service, test_password) == null);
    try std.testing.expect(std.mem.find(u8, service, "DATABASE_OWNER_URL") == null);
    try std.testing.expect(std.mem.find(u8, service, "DATABASE_QUERY_PASSWORD") == null);
    try std.testing.expect(std.mem.find(u8, service, test_secret_key) != null);
    // The owner's holds the owner's login and the login roles' passwords, and no app secret.
    try std.testing.expect(std.mem.find(u8, owner, "DATABASE_OWNER_URL=postgresql://wedding:" ++
        test_password ++ "@localhost:") != null);
    try std.testing.expect(std.mem.find(u8, owner, "DATABASE_QUERY_PASSWORD=") != null);
    try std.testing.expect(std.mem.find(u8, owner, test_secret_key) == null);
    try std.testing.expect(std.mem.find(u8, owner, test_resend_key) == null);

    // Each file reads back as the server and `migrate` read it.
    for ([_][]const u8{ service, owner }) |text| {
        var map: std.process.Environ.Map = .init(gpa);
        defer map.deinit();
        var line: config_module.EnvFileProblem = undefined;
        try config_module.parseEnvFile(text, &map, &line);
    }

    // A link planted at `env.new` is removed, not followed: the file it names is unchanged.
    try prod_stub.write("elsewhere", "untouched\n");
    try prod_stub.tmp.dir.symLink(io, "elsewhere", "env.new", .{});
    const again = try release.run(&args);
    defer again.deinit();
    try std.testing.expectEqual(0, again.code);
    var elsewhere_buffer: [64]u8 = undefined;
    const elsewhere = prod_stub.read("elsewhere", &elsewhere_buffer);
    try std.testing.expectEqualStrings("untouched\n", elsewhere);
    const stat = try prod_stub.tmp.dir.statFile(io, "env", .{ .follow_symlinks = false });
    try std.testing.expectEqual(.file, stat.kind);
    // A line it cannot print is dropped: with its output on a full device it writes both
    // files and exits 0.
    try prod_stub.tmp.dir.deleteFile(io, "env");
    const full = try std.Io.Dir.cwd().openFile(io, "/dev/full", .{ .mode = .write_only });
    defer full.close(io);
    var full_argv = [_][]const u8{programs.release} ++ args;
    var to_full = try std.process.spawn(io, .{
        .argv = &full_argv,
        .environ_map = &release.environ,
        .stdin = .ignore,
        .stdout = .{ .file = full },
        .stderr = .{ .file = full },
    });
    defer endProgram(&to_full);
    const full_term = try waitWithin(&to_full, 60);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, full_term);
    var rewritten_buffer: [8192]u8 = undefined;
    const rewritten = try prod_stub.tmp.dir.readFile(io, "env", &rewritten_buffer);
    try std.testing.expectEqualStrings(service, rewritten);
    // A usage it cannot print is still the refusal, exit 2, and not 1, a rollback's.
    var usage_child = try std.process.spawn(io, .{
        .argv = &.{ programs.release, "activate" },
        .environ_map = &release.environ,
        .stdin = .ignore,
        .stdout = .{ .file = full },
        .stderr = .{ .file = full },
    });
    defer endProgram(&usage_child);
    const usage_term = try waitWithin(&usage_child, 10);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 2 }, usage_term);
    // `migrate --status`'s output is its whole result: unwritten, it is exit 1, and 0 when it
    // could be written.
    const null_file = try std.Io.Dir.cwd().openFile(io, "/dev/null", .{ .mode = .write_only });
    defer null_file.close(io);
    for ([_]struct { out: std.Io.File, code: u8 }{
        .{ .out = full, .code = 1 },
        .{ .out = null_file, .code = 0 },
    }) |case| {
        var status_child = try std.process.spawn(io, .{
            .argv = &.{ programs.release, "migrate", "--status" },
            .environ_map = &harness.environ,
            .stdin = .ignore,
            .stdout = .{ .file = case.out },
            .stderr = .{ .file = null_file },
        });
        defer endProgram(&status_child);
        const status_term = try waitWithin(&status_child, 30);
        try std.testing.expectEqual(std.process.Child.Term{ .exited = case.code }, status_term);
    }
    // A rename that fails leaves no `.new` with the secrets in it.
    try prod_stub.tmp.dir.deleteFile(io, "env");
    try prod_stub.tmp.dir.createDirPath(io, "env/full");
    const refused = try release.run(&args);
    defer refused.deinit();
    try std.testing.expect(refused.code != 0);
    try std.testing.expectError(
        error.FileNotFound,
        prod_stub.tmp.dir.access(io, "env.new", .{}),
    );
}

test "a sync-env that fails or is killed leaves both files as they were" {
    const harness = try Harness.create();
    defer harness.destroy();
    var release = try Release.create(harness, 1);
    defer release.destroy();
    const stub = release.stub;
    try stubProd(harness, stub);
    var service_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const service_path = try release.at(&service_buffer, "env");
    var owner_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const owner_path = try release.at(&owner_buffer, "owner.env");
    const args = [_][]const u8{
        "sync-env",
        "--output",
        service_path,
        "--owner-output",
        owner_path,
    };
    const old = "# the file before\n";
    try stub.write("env", old);
    try stub.write("owner.env", old);

    var json_buffer: [2048]u8 = undefined;
    const json = stub.read("parameters.json", &json_buffer);
    const secret_line = std.mem.find(u8, json, " {\"Name\": \"/wedding/prod/secret-key\"").?;
    const line_end = std.mem.findScalarPos(u8, json, secret_line, '\n').? + 1;
    var missing_buffer: [2048]u8 = undefined;
    const missing = try std.fmt.bufPrint(&missing_buffer, "{s}{s}", .{
        json[0..secret_line],
        json[line_end..],
    });
    const Case = struct { file: []const u8, value: []const u8, said: []const u8 };
    const cases = [_]Case{
        .{ .file = "parameters.json", .value = missing, .said = "parameter " ++
            "/wedding/prod/secret-key: missing from Parameter Store" },
        .{ .file = "aws-mode", .value = "fail", .said = "AccessDeniedException" },
        .{ .file = "aws-mode", .value = "silent", .said = "printed nothing" },
        .{ .file = "aws-mode", .value = "signal", .said = "sync-env" },
    };
    for (cases) |case| {
        const saved = try gpa.dupe(u8, stub.read(case.file, &json_buffer));
        defer gpa.free(saved);
        try stub.write(case.file, case.value);
        const ran = try release.run(&args);
        defer ran.deinit();
        try std.testing.expect(ran.code != 0);
        try std.testing.expect(std.mem.find(u8, ran.stdout, case.said) != null or
            std.mem.find(u8, ran.stderr, case.said) != null);
        try expectNoSecret(ran.stdout, harness);
        try expectNoSecret(ran.stderr, harness);
        var text_buffer: [256]u8 = undefined;
        try std.testing.expectEqualStrings(old, stub.read("env", &text_buffer));
        try std.testing.expectEqualStrings(old, stub.read("owner.env", &text_buffer));
        if (std.mem.eql(u8, case.file, "aws-mode")) stub.remove("aws-mode") else {
            try stub.write(case.file, saved);
        }
    }

    // Killed while `aws` has not answered.
    try stub.write("aws-mode", "hang");
    var argv_buffer: [8][]const u8 = undefined;
    argv_buffer[0] = programs.release;
    @memcpy(argv_buffer[1..][0..args.len], &args);
    var child = try std.process.spawn(std.testing.io, .{
        .argv = argv_buffer[0 .. args.len + 1],
        .environ_map = &release.environ,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    var pid_buffer: [16]u8 = undefined;
    const hung_pid = for (0..100) |_| {
        const text = stub.read("hang.pid", &pid_buffer);
        if (text.len > 0) break try std.fmt.parseInt(std.posix.pid_t, text, 10);
        try std.testing.io.sleep(.fromMilliseconds(50), .awake);
    } else return error.StubNeverCalled;
    endProgram(&child);
    _ = std.c.kill(hung_pid, .KILL);
    var text_buffer: [256]u8 = undefined;
    try std.testing.expectEqualStrings(old, stub.read("env", &text_buffer));
    try std.testing.expectEqualStrings(old, stub.read("owner.env", &text_buffer));
}

/// A root with releases for `activate`: `good` runs the server, `deaf` never listens, and
/// `dies` answers and then ends.
const Releases = struct {
    const good = "aaaaaaa";
    const deaf = "bbbbbbb";
    const dies = "ccccccc";
    const other_good = "ddddddd";

    fn make(release: *Release) !void {
        const io = std.testing.io;
        const dir = release.stub.tmp.dir;
        var server_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const server_len = try std.Io.Dir.cwd().realPathFile(io, programs.server, &server_buffer);
        const server = server_buffer[0..server_len];
        var static_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const static_len = try std.Io.Dir.cwd().realPathFile(io, "static", &static_buffer);
        const static = static_buffer[0..static_len];
        for ([_][]const u8{ good, deaf, dies, other_good }) |commit| {
            var path_buffer: [64]u8 = undefined;
            const path = try std.fmt.bufPrint(&path_buffer, "site/releases/{s}", .{commit});
            try dir.createDirPath(io, path);
            var sub_buffer: [64]u8 = undefined;
            const static_link = try std.fmt.bufPrint(&sub_buffer, "{s}/static", .{path});
            try dir.symLink(io, static, static_link, .{ .is_directory = true });
        }
        try dir.symLink(io, server, "site/releases/" ++ good ++ "/wedding-server", .{});
        try dir.symLink(io, server, "site/releases/" ++ other_good ++ "/wedding-server", .{});
        var script_buffer: [std.fs.max_path_bytes + 128]u8 = undefined;
        const scripts = [_]struct { []const u8, []const u8 }{
            .{ deaf, "#!/bin/sh\nexec sleep 600\n" },
            .{ dies, try std.fmt.bufPrint(&script_buffer, "#!/bin/sh\n\"{s}\" &\nsleep 2\n" ++
                "kill -KILL $!\nexec sleep 600\n", .{server}) },
        };
        for (scripts) |script| {
            var path_buffer: [64]u8 = undefined;
            const path = try std.fmt.bufPrint(&path_buffer, "site/releases/{s}/wedding-server", .{
                script[0],
            });
            try dir.writeFile(io, .{
                .sub_path = path,
                .data = script[1],
                .flags = .{ .permissions = .fromMode(0o755) },
            });
        }
        var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
        try release.stub.write("root", try release.at(&root_buffer, "site"));
    }

    /// Where the link `name` in the root points, or "" when there is none.
    fn link(release: *Release, name: []const u8, buffer: []u8) []const u8 {
        var path_buffer: [32]u8 = undefined;
        const path = std.fmt.bufPrint(&path_buffer, "site/{s}", .{name}) catch unreachable;
        const len = release.stub.tmp.dir.readLink(std.testing.io, path, buffer) catch return "";
        return buffer[0..len];
    }
};

/// Runs `activate <commit>` against the stub, with short waits, and returns its exit code,
/// having checked that it printed only what it should.
fn activateRun(release: *Release, port: u16, commit: []const u8, said: []const u8) !u8 {
    return activateRunStarted(release, .direct, port, commit, said);
}

fn activateRunStarted(
    release: *Release,
    start: Start,
    port: u16,
    commit: []const u8,
    said: []const u8,
) !u8 {
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    var systemctl_buffer: [std.fs.max_path_bytes]u8 = undefined;
    var url_buffer: [64]u8 = undefined;
    const ran = try release.runStarted(start, &.{
        "activate",
        commit,
        "--root",
        try release.at(&root_buffer, "site"),
        "--systemctl",
        try release.at(&systemctl_buffer, "systemctl"),
        "--health-url",
        try std.fmt.bufPrint(&url_buffer, "http://127.0.0.1:{d}/healthz", .{port}),
        "--health-seconds",
        "5",
        "--settle-seconds",
        "4",
    });
    defer ran.deinit();
    if (std.mem.find(u8, ran.stdout, said) == null) {
        var log_buffer: [16 * 1024]u8 = undefined;
        std.debug.print("activate {s} did not say \"{s}\":\n{s}{s}\nthe server's log:\n{s}\n", .{
            commit,
            said,
            ran.stdout,
            ran.stderr,
            release.stub.read("server.log", &log_buffer),
        });
        return error.ActivateSaidOtherwise;
    }
    // What a child printed cannot move the deploy log's terminal.
    for (ran.stdout) |c| if (c < ' ' and c != '\n') return error.ActivatePrintedControlByte;
    return ran.code;
}

/// Has the stub's next `systemctl restart` fail, as `mode` says.
fn failNextRestart(release: *Release, mode: []const u8) !void {
    var count_buffer: [16]u8 = undefined;
    const restarts = try std.fmt.parseInt(u32, std.mem.trim(
        u8,
        release.stub.read("restarts", &count_buffer),
        " \n",
    ), 10);
    var fail_buffer: [16]u8 = undefined;
    try release.stub.write("fail-restart", try std.fmt.bufPrint(&fail_buffer, "{d}", .{
        restarts + 1,
    }));
    try release.stub.write("fail-mode", mode);
}

fn freePort() !u16 {
    const any = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var listener = try any.listen(std.testing.io, .{});
    defer listener.deinit(std.testing.io);
    return listener.socket.address.getPort();
}

test "activate makes a release live, or goes back to the one before when it fails" {
    const harness = try Harness.create();
    defer harness.destroy();
    const port = try freePort();
    var release = try Release.create(harness, port);
    defer release.destroy();
    try Releases.make(&release);
    var buffer: [64]u8 = undefined;
    var other: [64]u8 = undefined;

    // The first release: nothing before it.
    try std.testing.expectEqual(0, try activateRun(&release, port, Releases.good, "answers"));
    try std.testing.expectEqualStrings("releases/" ++ Releases.good, Releases.link(
        &release,
        "current",
        &buffer,
    ));
    try std.testing.expectEqualStrings("", Releases.link(&release, "previous", &other));
    // Run again, it changes no link.
    try std.testing.expectEqual(0, try activateRun(&release, port, Releases.good, "answers"));
    try std.testing.expectEqualStrings("", Releases.link(&release, "previous", &other));

    // One that never answers goes back.
    try std.testing.expectEqual(1, try activateRun(&release, port, Releases.deaf, "again"));
    try std.testing.expectEqualStrings("releases/" ++ Releases.good, Releases.link(
        &release,
        "current",
        &buffer,
    ));
    // One that answers and then dies while settling goes back too.
    try std.testing.expectEqual(1, try activateRun(
        &release,
        port,
        Releases.dies,
        "it answered 200, then",
    ));
    try std.testing.expectEqualStrings("releases/" ++ Releases.good, Releases.link(
        &release,
        "current",
        &buffer,
    ));

    // A new good one is live, and the one before it recorded.
    try std.testing.expectEqual(0, try activateRun(&release, port, Releases.other_good, "answers"));
    try std.testing.expectEqualStrings("releases/" ++ Releases.good, Releases.link(
        &release,
        "previous",
        &other,
    ));

    // When the rollback's restart fails too, the site is down, and it says so.
    var count_buffer: [16]u8 = undefined;
    const restarts = try std.fmt.parseInt(u32, std.mem.trim(
        u8,
        release.stub.read("restarts", &count_buffer),
        " \n",
    ), 10);
    var fail_buffer: [16]u8 = undefined;
    try release.stub.write("fail-restart", try std.fmt.bufPrint(&fail_buffer, "{d}", .{
        restarts + 2,
    }));
    try std.testing.expectEqual(3, try activateRun(&release, port, Releases.deaf, "site is down"));
    release.stub.remove("fail-restart");

    // A systemctl ended by a signal std has no name for is named by its number, and one whose
    // error holds terminal escapes has them printed as `?`; each is rolled back.
    const failures = [_]struct { mode: []const u8, said: []const u8 }{
        .{ .mode = "realtime", .said = "ended by signal 40" },
        .{ .mode = "escape", .said = "Job failed ?[2J?]0;owned? ?? tail" },
    };
    for (failures) |failure| {
        try failNextRestart(&release, failure.mode);
        const code = try activateRun(&release, port, Releases.deaf, failure.said);
        try std.testing.expectEqual(1, code);
    }
    release.stub.remove("fail-restart");
    release.stub.remove("fail-mode");

    // Started with SIGCHLD ignored, it reads systemctl's exit as it does without.
    try failNextRestart(&release, "realtime");
    try std.testing.expectEqual(1, try activateRunStarted(
        &release,
        .sigchld_ignored,
        port,
        Releases.deaf,
        "ended by signal 40",
    ));
    release.stub.remove("fail-restart");
    release.stub.remove("fail-mode");
    try std.testing.expectEqual(0, try activateRunStarted(
        &release,
        .sigchld_ignored,
        port,
        Releases.good,
        "answers",
    ));

    // A failure before `current` moves is exit 2, with the live release untouched.
    const live = try gpa.dupe(u8, Releases.link(&release, "current", &buffer));
    defer gpa.free(live);
    const site = release.stub.tmp.dir;
    try site.createDirPath(std.testing.io, "site/current.new/stale");
    const stale = try activateRun(&release, port, Releases.other_good, "stopped before " ++
        "anything changed");
    try std.testing.expectEqual(2, stale);
    try std.testing.expectEqualStrings(live, Releases.link(&release, "current", &buffer));
    try site.deleteTree(std.testing.io, "site/current.new");
    // Not `O_PATH`, which `fchmod` refuses.
    var site_dir = try site.openDir(std.testing.io, "site", .{ .iterate = true });
    defer site_dir.close(std.testing.io);
    try site_dir.setPermissions(std.testing.io, .fromMode(0o555));
    const unwritable = activateRun(&release, port, Releases.other_good, "stopped before " ++
        "anything changed");
    try site_dir.setPermissions(std.testing.io, .fromMode(0o755));
    try std.testing.expectEqual(2, try unwritable);
    try std.testing.expectEqualStrings(live, Releases.link(&release, "current", &buffer));

    // A release before it that is gone by now is not restarted into: the site is down.
    const back = Releases.link(&release, "current", &buffer);
    var server_path: [64]u8 = undefined;
    const server = try std.fmt.bufPrint(&server_path, "site/{s}/wedding-server", .{back});
    var moved_path: [64]u8 = undefined;
    const moved = try std.fmt.bufPrint(&moved_path, "site/{s}/moved", .{back});
    const dir = release.stub.tmp.dir;
    try dir.rename(server, dir, moved, std.testing.io);
    try std.testing.expectEqual(3, try activateRun(&release, port, Releases.deaf, "holds no " ++
        "wedding-server now"));
    try dir.rename(moved, dir, server, std.testing.io);

    // A first release that fails has nothing to go back to.
    var fresh = try Release.create(harness, port);
    defer fresh.destroy();
    try Releases.make(&fresh);
    try std.testing.expectEqual(3, try activateRun(
        &fresh,
        port,
        Releases.deaf,
        "no release before it",
    ));
}

test "a shutdown lets a request in flight finish and exits 0, and a second signal ends it at once" {
    const harness = try Harness.create();
    defer harness.destroy();
    const port = try freePort();
    var release = try Release.create(harness, port);
    defer release.destroy();
    var proxy = try Proxy.start(harness, release.stub);
    defer proxy.stop();
    // The server reaches its database through the proxy, which the test stops and starts.
    var url_buffer: [limits.database_url_bytes_max]u8 = undefined;
    const url = release.environ.get("DATABASE_URL").?;
    var cluster_buffer: [32]u8 = undefined;
    const cluster = try std.fmt.bufPrint(&cluster_buffer, "localhost:{d}/", .{
        harness.test_db.options.connect.port.?,
    });
    const at = std.mem.find(u8, url, cluster).?;
    const through = try std.fmt.bufPrint(&url_buffer, "{s}localhost:{d}/{s}", .{
        url[0..at],
        proxy.port,
        url[at + cluster.len ..],
    });
    try release.environ.put("DATABASE_URL", through);

    for ([_]bool{ false, true }) |second_signal| {
        var server = try Server.start(&release, port);
        defer server.kill();
        // A request whose query waits on the stopped database when the signal comes.
        _ = std.c.kill(proxy.plugin, .STOP);
        var answer: Answer = .{};
        const request = try std.Thread.spawn(.{}, Answer.get, .{ &answer, port });
        try std.testing.io.sleep(.fromMilliseconds(1000), .awake);
        _ = std.c.kill(server.child.id.?, .TERM);
        try std.testing.io.sleep(.fromMilliseconds(300), .awake);
        // Refused: the server listens no more.
        try std.testing.expectError(error.ConnectionRefused, getStatus(port));
        if (second_signal) {
            _ = std.c.kill(server.child.id.?, .TERM);
            const term = try waitWithin(&server.child, 10);
            try std.testing.expectEqual(std.process.Child.Term{ .exited = 1 }, term);
            _ = std.c.kill(proxy.plugin, .CONT);
            request.join();
            try server.expectLogged("shutdown: a second signal, SIGTERM; exiting at once");
            continue;
        }
        _ = std.c.kill(proxy.plugin, .CONT);
        request.join();
        try std.testing.expectEqual(200, try answer.status);
        const term = try waitWithin(&server.child, limits.shutdown_seconds_max + 10);
        try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, term);
        try server.expectLogged("shutdown: done");
    }

    // A start-up waiting on the database is stopped too.
    _ = std.c.kill(proxy.plugin, .STOP);
    defer _ = std.c.kill(proxy.plugin, .CONT);
    const log = try release.stub.tmp.dir.createFile(std.testing.io, "server.log", .{});
    defer log.close(std.testing.io);
    var starting = try std.process.spawn(std.testing.io, .{
        .argv = &.{programs.server},
        .environ_map = &release.environ,
        .stdin = .ignore,
        .stdout = .{ .file = log },
        .stderr = .{ .file = log },
    });
    defer endProgram(&starting);
    try std.testing.io.sleep(.fromMilliseconds(1000), .awake);
    _ = std.c.kill(starting.id.?, .TERM);
    for (0..100) |_| {
        var info = std.mem.zeroes(std.os.linux.siginfo_t);
        const flags = std.os.linux.W.EXITED | std.os.linux.W.NOHANG | std.os.linux.W.NOWAIT;
        _ = std.os.linux.waitid(.PID, starting.id.?, &info, flags, null);
        if (@backingInt(info.signo) != 0) break;
        try std.testing.io.sleep(.fromMilliseconds(50), .awake);
    } else return error.StartUpNotStopped;
    try std.testing.expectEqual(
        std.process.Child.Term{ .exited = 1 },
        try waitWithin(&starting, 10),
    );
    var log_buffer: [16 * 1024]u8 = undefined;
    const said = release.stub.read("server.log", &log_buffer);
    try expectContains(said, "shutdown: SIGTERM while starting; exiting");
}

/// The stub's tunnel session standing in for a proxy to the test's database, whose plugin
/// half a test stops with SIGSTOP to stall the database.
const Proxy = struct {
    child: std.process.Child,
    port: u16,
    plugin: std.posix.pid_t,

    fn start(harness: *Harness, stub: *StubDir) !Proxy {
        try stubProd(harness, stub);
        const port = try freePort();
        var parameters_buffer: [64]u8 = undefined;
        const parameters = try std.fmt.bufPrint(&parameters_buffer, "localPortNumber={d}", .{port});
        var environ = try harness.environ.clone(gpa);
        defer environ.deinit();
        try environ.put("WEDDING_STUB_DIR", stub.path());
        const child = try std.process.spawn(std.testing.io, .{
            .argv = &.{ stub.aws(), "ssm", "start-session", "--parameters", parameters },
            .environ_map = &environ,
            .stdin = .ignore,
            .pgid = 0,
        });
        errdefer _ = std.c.kill(-child.id.?, .KILL);
        const pids = try waitForSession(stub);
        return .{ .child = child, .port = port, .plugin = pids.plugin };
    }

    fn stop(proxy: *Proxy) void {
        const group = proxy.child.id.?;
        _ = std.c.kill(-group, .CONT);
        _ = std.c.kill(-group, .INT);
        _ = waitWithin(&proxy.child, 10) catch |err| std.debug.print("proxy: {t}\n", .{err});
        // The plugin, had the CLI ended without it.
        _ = std.c.kill(-group, .KILL);
    }
};

/// `wedding-server` run from the repository's root, as a release's directory holds `static/`,
/// with its log in the stub's directory.
const Server = struct {
    child: std.process.Child,
    release: *Release,

    fn start(release: *Release, port: u16) !Server {
        const io = std.testing.io;
        const log = try release.stub.tmp.dir.createFile(io, "server.log", .{});
        defer log.close(io);
        var child = try std.process.spawn(io, .{
            .argv = &.{programs.server},
            .environ_map = &release.environ,
            .stdin = .ignore,
            .stdout = .{ .file = log },
            .stderr = .{ .file = log },
        });
        errdefer endProgram(&child);
        for (0..100) |_| {
            if (getStatus(port)) |status| {
                if (status == 200) return .{ .child = child, .release = release };
            } else |_| {}
            try io.sleep(.fromMilliseconds(50), .awake);
        }
        return error.ServerNeverAnswered;
    }

    fn kill(server: *Server) void {
        endProgram(&server.child);
    }

    fn expectLogged(server: *Server, line: []const u8) !void {
        var buffer: [16 * 1024]u8 = undefined;
        try expectContains(server.release.stub.read("server.log", &buffer), line);
    }
};

/// What a request on a thread of its own got.
const Answer = struct {
    status: anyerror!u16 = error.NoAnswer,

    fn get(answer: *Answer, port: u16) void {
        answer.status = getStatus(port);
    }
};

/// The status `GET /healthz` answers on `port`.
fn getStatus(port: u16) !u16 {
    const io = std.testing.io;
    const address = try std.Io.net.IpAddress.parse("127.0.0.1", port);
    const stream = try address.connect(io, .{ .mode = .stream });
    defer stream.close(io);
    var write_buffer: [256]u8 = undefined;
    var writer = stream.writer(io, &write_buffer);
    try writer.interface.print("GET /healthz HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\n" ++
        "X-Forwarded-For: 127.0.0.1\r\nConnection: close\r\n\r\n", .{port});
    try writer.interface.flush();
    var read_buffer: [256]u8 = undefined;
    var reader = stream.reader(io, &read_buffer);
    const head = try reader.interface.peek("HTTP/1.1 200".len);
    if (!std.mem.startsWith(u8, head, "HTTP/1.1 ")) return error.NotHttp;
    return std.fmt.parseInt(u16, head["HTTP/1.1 ".len..], 10);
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
        // The query role may not use a sequence at all, read-only or not.
        .refusal = "permission denied for sequence guests_id_seq",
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
    // The commands reach the view as the app's role, with the table's privileges.
    const privileges = for (db.migrate.app_grants) |grant| {
        if (std.mem.eql(u8, grant.table, at.table)) break grant.privileges;
    } else unreachable;
    try harness.exec(try std.fmt.bufPrint(&buffer, "grant {s} on {s} to {s}", .{
        privileges,
        at.table,
        db.migrate.app_role,
    }), .{});
    var editor = try harness.test_db.openOwner();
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
    var holder = try harness.test_db.openOwner();
    defer holder.deinit();
    // Outside any transaction, so each look at `pg_stat_activity` is fresh: a transaction
    // keeps the first one it took.
    var watcher = try harness.test_db.openOwner();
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
