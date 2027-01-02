//! The database tests, against the cluster `wedding dev-db` runs, over the connection
//! `DATABASE_URL` and `DATABASE_CA_FILE` describe.
//!
//! Each test creates a database of its own on that cluster, named `wedding_test_`, the second it
//! was made and random hex, and drops it when it ends, unless an assertion stopped the run. The
//! first test of each run drops every test database made more than `stale_after_seconds` ago,
//! which only a stopped run leaves behind; one a run beside it is using is younger.
//!
//! The URL's own database, which `dev-db` seeded, is never opened, so the tests pass on a
//! cluster `dev-db reset` just made, pass again without a reset, and leave the seeded data as
//! they found it.

const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const pg = @import("pg");
const core = @import("core");
const config_module = @import("config");
const connect = @import("connect.zig");
const migrate = @import("migrate.zig");
const load = @import("load.zig");
const apply = @import("apply.zig");
const db_check = @import("check.zig");
const reports_module = @import("reports.zig");

const limits = core.limits;
const state = core.state;
const token = core.token;
const Action = core.actions.Action;
const Timestamp = core.time.Timestamp;
const EmailAddress = core.email_address.EmailAddress;

const name_prefix = "wedding_test_";
/// Hex digits of the second a test database was made, which fit any time before the year 10000.
const name_seconds_digits = 12;
/// A test database older than this was left by a run that stopped. A run takes about a minute.
const stale_after_seconds = 60 * 60;
/// The most test databases one cleanup drops.
const stale_databases_max = 256;
/// Whether this run dropped the stale test databases yet. Tests run one at a time.
var stale_dropped = false;
/// The cluster's maintenance database, which exists in every cluster.
const admin_database = "postgres";

/// A database of the test's own, on the cluster `DATABASE_URL` names.
pub const TestDb = struct {
    env: std.process.Environ.Map,
    /// The app role's, from `DATABASE_URL`, which `open` connects with, as the server does.
    config: config_module.Config,
    storage: connect.Storage,
    options: connect.Options,
    /// The schema owner's, from `DATABASE_OWNER_URL`, which makes, migrates and drops the
    /// database, and `openOwner` connects with.
    owner_config: config_module.Config,
    owner_storage: connect.Storage,
    owner_options: connect.Options,
    name_buffer: NameBuffer,

    /// Creates the database, with every migration applied when `migrated` is set.
    pub fn create(options: struct { migrated: bool }) !*TestDb {
        const gpa = std.testing.allocator;
        const test_db = try gpa.create(TestDb);
        errdefer gpa.destroy(test_db);
        test_db.env = try std.testing.environ.createMap(gpa);
        errdefer test_db.env.deinit();
        var problem: config_module.Problem = undefined;
        test_db.config = config_module.parse(&test_db.env, &problem) catch |err| {
            std.debug.print("test-db: {s} {s}\n", .{ problem.variable, problem.reason });
            return err;
        };
        var url_problem: connect.Problem = undefined;
        const target: connect.Target = .{ .config = &test_db.config, .program = .wedding };
        test_db.options = connect.options(target, &test_db.storage, &url_problem) catch |err| {
            std.debug.print("test-db: {s}\n", .{url_problem.message()});
            return err;
        };
        test_db.owner_config = config_module.parseForOwner(&test_db.env, &problem) catch |err| {
            std.debug.print("test-db: {s} {s}\n", .{ problem.variable, problem.reason });
            return err;
        };
        const owner: connect.Target = .{ .config = &test_db.owner_config, .program = .wedding };
        const storage = &test_db.owner_storage;
        test_db.owner_options = connect.options(owner, storage, &url_problem) catch |err| {
            std.debug.print("test-db: {s}\n", .{url_problem.message()});
            return err;
        };
        const now_seconds = secondsNow();
        _ = testDatabaseName(&test_db.name_buffer, now_seconds);

        var admin = try test_db.openDatabase(admin_database);
        defer admin.deinit();
        if (!stale_dropped) {
            try dropStale(&admin, now_seconds);
            stale_dropped = true;
        }
        try execName(&admin, "create database \"{s}\"", test_db.name());
        if (options.migrated) {
            var conn = try test_db.openOwner();
            defer conn.deinit();
            var output: [512]u8 = undefined;
            var w: std.Io.Writer = .fixed(&output);
            _ = try migrate.migrate(&conn, test_now, &w);
            // The roles are the cluster's, made by `wedding dev-db`; the grants are this
            // database's.
            migrate.grantRoles(&conn, &w) catch |err| {
                std.debug.print("test-db: {s}run wedding dev-db, which makes the roles\n", .{
                    w.buffered(),
                });
                return err;
            };
        }
        return test_db;
    }

    pub fn name(test_db: *const TestDb) []const u8 {
        return &test_db.name_buffer;
    }

    /// A new connection to the test's database as the app's role, with production's
    /// privileges, so a grant missing from `migrate.app_grants` fails here.
    pub fn open(test_db: *const TestDb) !pg.Conn {
        var auth = test_db.options.auth;
        auth.database = test_db.name();
        return pg.Conn.openAndAuth(
            std.testing.io,
            std.testing.allocator,
            test_db.options.connect,
            auth,
        );
    }

    /// A new connection as the schema's owner, for set-up and observation the app may not
    /// do: DDL, the migrations, reading other sessions, ending one.
    pub fn openOwner(test_db: *const TestDb) !pg.Conn {
        return test_db.openDatabase(test_db.name());
    }

    fn openDatabase(test_db: *const TestDb, database: []const u8) !pg.Conn {
        var auth = test_db.owner_options.auth;
        auth.database = database;
        return pg.Conn.openAndAuth(
            std.testing.io,
            std.testing.allocator,
            test_db.owner_options.connect,
            auth,
        );
    }

    /// Drops the database, closing any connection a failed test left open.
    pub fn destroy(test_db: *TestDb) void {
        drop: {
            var admin = test_db.openDatabase(admin_database) catch |err| {
                std.debug.print("test-db: cannot drop {s}: {t}\n", .{ test_db.name(), err });
                break :drop;
            };
            defer admin.deinit();
            execName(&admin, "drop database \"{s}\" with (force)", test_db.name()) catch |err| {
                std.debug.print("test-db: cannot drop {s}: {t}\n", .{ test_db.name(), err });
            };
        }
        test_db.env.deinit();
        std.testing.allocator.destroy(test_db);
    }
};

fn secondsNow() u64 {
    const seconds = std.Io.Timestamp.now(std.testing.io, .real).toSeconds();
    assert(seconds > 0 and seconds < 1 << (4 * name_seconds_digits));
    return @intCast(seconds);
}

const test_databases_sql = std.fmt.comptimePrint(
    \\select datname from pg_database where datname like 'wedding\_test\_%'
    \\order by datname limit {d}
, .{stale_databases_max + 1});

/// Drops each test database made more than `stale_after_seconds` before `now_seconds`. A
/// database of another name is not one of ours, and stays. Another run may drop the same one
/// first, so a database already gone is no error. It prints nothing, so a passing run prints
/// nothing that looks like a failure.
fn dropStale(admin: *pg.Conn, now_seconds: u64) !void {
    var names: [stale_databases_max][limits.database_name_bytes_max]u8 = undefined;
    var lens: [stale_databases_max]u8 = undefined;
    var count: usize = 0;
    {
        var result = try admin.query(test_databases_sql, .{});
        defer connect.finish(result);
        var rows_count: usize = 0;
        while (try result.next()) |row| : (rows_count += 1) {
            if (rows_count == stale_databases_max) return error.TooManyTestDatabases;
            const found = try row.get([]const u8, 0);
            assert(found.len <= limits.database_name_bytes_max);
            if (!isStale(found, now_seconds)) continue;
            @memcpy(names[count][0..found.len], found);
            lens[count] = @intCast(found.len);
            count += 1;
        }
    }
    for (names[0..count], lens[0..count]) |*buffer, len| {
        try execName(admin, "drop database if exists \"{s}\" with (force)", buffer[0..len]);
    }
}

fn isStale(name: []const u8, now_seconds: u64) bool {
    assert(std.mem.startsWith(u8, name, name_prefix));
    const rest = name[name_prefix.len..];
    if (rest.len != name_seconds_digits + 1 + 16 or rest[name_seconds_digits] != '_') return false;
    const made = std.fmt.parseInt(u64, rest[0..name_seconds_digits], 16) catch return false;
    return made + stale_after_seconds < now_seconds;
}

/// Runs `format` with the database's name, which holds only letters, digits and underscores,
/// so quoting it is enough. Postgres takes no parameter in `create database`.
fn execName(conn: *pg.Conn, comptime format: []const u8, database: []const u8) !void {
    var sql_buffer: [64 + limits.database_name_bytes_max]u8 = undefined;
    const sql = try std.fmt.bufPrint(&sql_buffer, format, .{database});
    _ = try conn.exec(sql, .{});
}

/// The instant the tests that do not move a clock run at.
const test_now = core.time.startOfUtcDay(.{ .year = 2027, .month = 1, .day = 1 });

fn minutesAfter(instant: Timestamp, minutes: i64) Timestamp {
    return .fromMicroseconds(instant.microseconds() + minutes * std.time.us_per_min);
}

/// Runs `sql`, which must fail with SQLSTATE `code` from the constraint named `constraint`.
/// Each attempt runs in a transaction of its own, rolled back, so the next one can run.
fn expectRefused(
    conn: *pg.Conn,
    sql: []const u8,
    expected: struct { code: []const u8, constraint: []const u8 },
) !void {
    try conn.begin();
    try std.testing.expectError(error.PG, conn.exec(sql, .{}));
    const err = conn.err.?;
    try std.testing.expectEqualStrings(expected.code, err.code);
    try std.testing.expectEqualStrings(expected.constraint, err.constraint.?);
    connect.rollback(conn, error.PG);
}

fn expectAccepted(conn: *pg.Conn, sql: []const u8) !void {
    try std.testing.expectEqual(1, (try conn.exec(sql, .{})).?);
}

/// The tests' `scratch`, memory given back all at once, as a request's fixed buffer is. Each
/// allocation comes from the testing allocator, so a loader that writes past what it was
/// given is still caught, and `reset` frees every one.
// Too large for the stack. Each test that uses it resets it when it ends.
var shared_scratch: TestScratch = .{};

const TestScratch = struct {
    allocations: [allocations_max]Allocation = undefined,
    allocations_count: usize = 0,
    /// The allocation, counting from 0, that fails, as a full request buffer would.
    fail_index: ?usize = null,

    // The most one loader makes: `importCurrent`, one for each round, party and guest.
    const allocations_max = limits.rounds_max + limits.parties_max + limits.guests_max;
    const Allocation = struct { memory: []u8, alignment: std.mem.Alignment };

    fn scratch(test_scratch: *TestScratch) std.mem.Allocator {
        return .{ .ptr = test_scratch, .vtable = &.{
            .alloc = alloc,
            .resize = std.mem.Allocator.noResize,
            .remap = std.mem.Allocator.noRemap,
            .free = std.mem.Allocator.noFree,
        } };
    }

    fn alloc(context: *anyopaque, len: usize, alignment: std.mem.Alignment, ret: usize) ?[*]u8 {
        const test_scratch: *TestScratch = @ptrCast(@alignCast(context));
        if (test_scratch.allocations_count == allocations_max) return null;
        if (test_scratch.fail_index == test_scratch.allocations_count) return null;
        const memory = std.testing.allocator.rawAlloc(len, alignment, ret) orelse return null;
        test_scratch.allocations[test_scratch.allocations_count] = .{
            .memory = memory[0..len],
            .alignment = alignment,
        };
        test_scratch.allocations_count += 1;
        return memory;
    }

    fn reset(test_scratch: *TestScratch) void {
        const allocations = test_scratch.allocations[0..test_scratch.allocations_count];
        for (allocations) |allocation| {
            const memory = allocation.memory;
            std.testing.allocator.rawFree(memory, allocation.alignment, @returnAddress());
        }
        test_scratch.allocations_count = 0;
        test_scratch.fail_index = null;
    }
};

// Migrations.

test "migrate applies 0001 once, a second run applies nothing, and status changes nothing" {
    const test_db = try TestDb.create(.{ .migrated = false });
    defer test_db.destroy();
    var conn = try test_db.openOwner();
    defer conn.deinit();
    var output: [512]u8 = undefined;

    var w: std.Io.Writer = .fixed(&output);
    const before = try migrate.status(&conn, &w);
    try std.testing.expectEqualStrings(
        "pending: 0001_init.sql\n1 pending, 0 applied, 1 in this binary\n",
        w.buffered(),
    );
    try std.testing.expect(!before.mayStart());
    try std.testing.expect(!try hasTable(&conn, "schema_migrations"));
    try std.testing.expect(!try hasTable(&conn, "guests"));

    w = .fixed(&output);
    try std.testing.expectEqual(1, try migrate.migrate(&conn, test_now, &w));
    try std.testing.expectEqualStrings("migrate: applied 0001_init.sql\n", w.buffered());
    try std.testing.expect(try hasTable(&conn, "guests"));

    w = .fixed(&output);
    try std.testing.expectEqual(0, try migrate.migrate(&conn, minutesAfter(test_now, 1), &w));
    try std.testing.expectEqualStrings(
        "migrate: nothing to apply; the database has every migration\n",
        w.buffered(),
    );
    const applied_sql = "select count(*), min(applied_at) from schema_migrations";
    var row = (try conn.row(applied_sql, .{})).?;
    defer row.deinit() catch |err| std.debug.print("row: {t}\n", .{err});
    try std.testing.expectEqual(1, try row.get(i64, 0));
    try std.testing.expectEqual(test_now.microseconds(), try row.get(i64, 1));
}

/// A test database's name, made `seconds` after the epoch, with a random suffix, so two runs
/// at once never name the same one.
const NameBuffer = [name_prefix.len + name_seconds_digits + 1 + 16]u8;

fn testDatabaseName(buffer: *NameBuffer, seconds: u64) []u8 {
    var random: [8]u8 = undefined;
    std.testing.io.random(&random);
    // The buffer holds the prefix, 12 digits, the underscore and 8 bytes as 16 digits, and
    // `seconds` has at most 12 digits until the year 10000.
    return std.fmt.bufPrint(buffer, name_prefix ++ "{x:0>12}_{x}", .{ seconds, &random }) catch
        unreachable;
}

test "a run drops the test databases a stopped run left, and none a running one uses" {
    const test_db = try TestDb.create(.{ .migrated = false });
    defer test_db.destroy();
    var admin = try test_db.openDatabase(admin_database);
    defer admin.deinit();
    const now_seconds = secondsNow();
    var old_buffer: NameBuffer = undefined;
    const old = testDatabaseName(&old_buffer, now_seconds - stale_after_seconds - 1);
    var young_buffer: NameBuffer = undefined;
    const young = testDatabaseName(&young_buffer, now_seconds - stale_after_seconds);
    // Of another shape, so not one this file made.
    var other_buffer: [name_prefix.len + 4 + 16]u8 = undefined;
    const suffix = young[young.len - 16 ..];
    const other = try std.fmt.bufPrint(&other_buffer, name_prefix ++ "kept{s}", .{suffix});
    const kept = [_][]const u8{ young, other };
    try execName(&admin, "create database \"{s}\"", old);
    for (kept) |name| try execName(&admin, "create database \"{s}\"", name);
    defer for (kept) |name| execName(&admin, "drop database if exists \"{s}\"", name) catch |err| {
        std.debug.print("test-db: cannot drop {s}: {t}\n", .{ name, err });
    };

    try dropStale(&admin, now_seconds);
    const exists_sql = "select count(*) from pg_database where datname = $1";
    const names = [_][]const u8{ old, young, other, test_db.name() };
    for (names, [_]i64{ 0, 1, 1, 1 }) |name, count| {
        var row = (try admin.row(exists_sql, .{name})).?;
        defer row.deinit() catch |err| std.debug.print("row: {t}\n", .{err});
        try std.testing.expectEqual(count, try row.get(i64, 0));
    }
}

test "migrate and status write each failure as one line and return it" {
    const test_db = try TestDb.create(.{ .migrated = false });
    defer test_db.destroy();
    var conn = try test_db.openOwner();
    defer conn.deinit();
    var output: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&output);
    // pg.zig refuses every query in a transaction that failed, so the first step of each fails.
    try conn.begin();
    try std.testing.expectError(error.PG, conn.exec("select 1 / 0", .{}));
    try std.testing.expectError(error.ConnectionBusy, migrate.migrate(&conn, test_now, &w));
    try std.testing.expectEqualStrings(
        "migrate: cannot take the migration lock: ConnectionBusy\n",
        w.buffered(),
    );
    w.end = 0;
    try std.testing.expectError(error.ConnectionBusy, migrate.status(&conn, &w));
    try std.testing.expectEqualStrings(
        "migrate --status: cannot read schema_migrations: ConnectionBusy\n",
        w.buffered(),
    );
    // The transaction failed on the division, a server error.
    connect.rollback(&conn, error.PG);

    // A relation of that name with no `version` column fails the read that follows the lock.
    _ = try conn.exec("create view schema_migrations as select 1 as other", .{});
    w.end = 0;
    try std.testing.expectError(error.PG, migrate.migrate(&conn, test_now, &w));
    try std.testing.expectEqualStrings(
        "migrate: cannot read schema_migrations: column \"version\" does not exist\n",
        w.buffered(),
    );
}

test "a migrate whose read outlasts its socket timeout sends no unlock and logs no error" {
    const test_db = try TestDb.create(.{ .migrated = true });
    defer test_db.destroy();
    var holder = try test_db.openOwner();
    defer holder.deinit();
    try holder.begin();
    _ = try holder.exec("lock table schema_migrations in access exclusive mode", .{});
    defer connect.rollback(&holder, null);
    var conn = try openAs(test_db, .@"wedding-release");
    defer conn.deinit();
    // One second instead of the command's two minutes.
    const timeout: std.posix.timeval = .{ .sec = 1, .usec = 0 };
    const handle = conn._stream.stream.socket.handle;
    for ([_]u32{ std.posix.SO.RCVTIMEO, std.posix.SO.SNDTIMEO }) |option| {
        try std.posix.setsockopt(handle, std.posix.SOL.SOCKET, option, std.mem.asBytes(&timeout));
    }
    var output: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&output);
    // The read of the applied versions waits for the table, after the advisory lock is taken.
    // The unlock must then skip: pg.zig refuses a failed connection's query with
    // `ConnectionBusy`, and the error the unlock logs for it fails this test.
    try std.testing.expectError(error.SSLReadFailed, migrate.migrate(&conn, test_now, &w));
    try std.testing.expectEqualStrings(
        "migrate: cannot read schema_migrations: SSLReadFailed\n",
        w.buffered(),
    );
    try std.testing.expect(!connect.usable(&conn));
}

test "the server may start with every migration or more, and not with one missing" {
    const test_db = try TestDb.create(.{ .migrated = true });
    defer test_db.destroy();
    var conn = try test_db.open();
    defer conn.deinit();
    // The server reads as the app's role; the migrations the owner's.
    var owner = try test_db.openOwner();
    defer owner.deinit();
    var applied: migrate.Applied = undefined;

    try std.testing.expect((try migrate.pending(&conn, &applied)).mayStart());
    // A release whose migration this binary has never seen has run against the database.
    const ahead_sql = "insert into schema_migrations values ('0002_later.sql', $1)";
    _ = try owner.exec(ahead_sql, .{test_now.microseconds()});
    try std.testing.expect((try migrate.pending(&conn, &applied)).mayStart());

    _ = try owner.exec("delete from schema_migrations where version = '0001_init.sql'", .{});
    const missing = try migrate.pending(&conn, &applied);
    try std.testing.expect(!missing.mayStart());
    try std.testing.expectEqual(1, missing.pending_count);
}

fn hasTable(conn: *pg.Conn, table: []const u8) !bool {
    var row = (try conn.row("select to_regclass($1) is not null", .{table})).?;
    defer row.deinit() catch |err| std.debug.print("row: {t}\n", .{err});
    return row.get(bool, 0);
}

// Constraints. Each statement is one core never produces, so it is written as SQL here and
// not through `apply.zig`, which would assert first. Beside each refusal, the nearest
// statement that is allowed shows the constraint refuses only what it should.

const constraint_rows_sql =
    \\insert into invite_rounds (name) values ('Round 1');
    \\insert into parties (label, round_id, max_plus_ones) values ('Rivera', 1, 1);
    \\insert into guests (party_id, name, invited_by, email)
    \\  values (1, 'Ana Rivera', 'bride', 'ana@example.com');
;

test "the database refuses a plus-one with an email" {
    const test_db = try TestDb.create(.{ .migrated = true });
    defer test_db.destroy();
    var conn = try test_db.open();
    defer conn.deinit();
    _ = try conn.exec(constraint_rows_sql, .{});

    try expectRefused(&conn,
        \\insert into guests (party_id, name, is_plus_one, rsvp, email)
        \\values (1, 'Sam', true, 'yes', 'sam@example.com')
    , .{ .code = "23514", .constraint = "guests_check1" });
    try expectAccepted(&conn,
        \\insert into guests (party_id, name, is_plus_one, rsvp)
        \\values (1, 'Sam', true, 'yes')
    );
}

test "the database refuses a second guest with the same email" {
    const test_db = try TestDb.create(.{ .migrated = true });
    defer test_db.destroy();
    var conn = try test_db.open();
    defer conn.deinit();
    _ = try conn.exec(constraint_rows_sql, .{});

    try expectRefused(&conn,
        \\insert into guests (party_id, name, invited_by, email)
        \\values (1, 'Luis Rivera', 'bride', 'ana@example.com')
    , .{ .code = "23505", .constraint = "guests_email_key" });
    try expectAccepted(&conn,
        \\insert into guests (party_id, name, invited_by, email)
        \\values (1, 'Luis Rivera', 'bride', 'luis@example.com')
    );
}

test "the database accepts a phone number, a token or a plus-one limit only when core does" {
    const test_db = try TestDb.create(.{ .migrated = true });
    defer test_db.destroy();
    var conn = try test_db.open();
    defer conn.deinit();
    _ = try conn.exec(constraint_rows_sql, .{});

    // Every loader asserts a stored phone normalizes to itself, so the check may accept
    // nothing more. `+12121550111` and `+12120550111` have an exchange starting 1 and 0.
    const phones = [_][]const u8{
        "+12125550101",  "+12122550101", "+19995550101", "2125550101",   "+1212555010",
        "+121255501011", "+11125550101", "+10125550101", "+12121550111", "+12120550111",
    };
    for (phones) |phone| {
        const core_accepts = if (core.phone.normalize(phone)) |found|
            std.mem.eql(u8, found.slice(), phone)
        else
            false;
        var sql_buffer: [128]u8 = undefined;
        const sql = try std.fmt.bufPrint(&sql_buffer, "update guests set phone = '{s}'", .{phone});
        try expectAgreement(&conn, sql, .{
            .accepts = core_accepts,
            .constraint = "guests_phone_check",
        });
    }
    // A token is 16 random bytes in 22 characters, so the last holds 2 bits: A, Q, g or w.
    const tokens = [_][]const u8{
        "AAAAAAAAAAAAAAAAAAAAAA", "AAAAAAAAAAAAAAAAAAAAAQ", "_-_-_-_-_-_-_-_-_-_-_g",
        "zzzzzzzzzzzzzzzzzzzzzw", "AAAAAAAAAAAAAAAAAAAAAB", "AAAAAAAAAAAAAAAAAAAAA_",
        "AAAAAAAAAAAAAAAAAAAAA",  "AAAAAAAAAAAAAAAAAAAA+A",
    };
    for (tokens) |text| {
        const core_accepts = token.parseInviteToken(text) != null;
        var sql_buffer: [128]u8 = undefined;
        const sql = try std.fmt.bufPrint(
            &sql_buffer,
            "update guests set invite_token = '{s}'",
            .{text},
        );
        try expectAgreement(&conn, sql, .{
            .accepts = core_accepts,
            .constraint = "guests_invite_token_check",
        });
    }
    for ([_]i64{ -1, 0, 1, limits.plus_ones_max, limits.plus_ones_max + 1 }) |max_plus_ones| {
        const core_accepts = max_plus_ones >= 0 and max_plus_ones <= limits.plus_ones_max;
        var sql_buffer: [128]u8 = undefined;
        const sql = try std.fmt.bufPrint(
            &sql_buffer,
            "update parties set max_plus_ones = {d}",
            .{max_plus_ones},
        );
        try expectAgreement(&conn, sql, .{
            .accepts = core_accepts,
            .constraint = "parties_max_plus_ones_check",
        });
    }
}

/// Runs `sql`, which changes one row, and checks the database accepts it exactly when core
/// does, and refuses it otherwise with `constraint`.
fn expectAgreement(
    conn: *pg.Conn,
    sql: []const u8,
    expected: struct { accepts: bool, constraint: []const u8 },
) !void {
    if (!expected.accepts) {
        return expectRefused(conn, sql, .{ .code = "23514", .constraint = expected.constraint });
    }
    expectAccepted(conn, sql) catch |err| {
        std.debug.print("refused: {s}\n", .{sql});
        return err;
    };
}

// Agreement. The model test's generator takes the steps; each step's actions are applied to
// Postgres, in a transaction as the shell would apply them, and to the model by the generator.
// After every step every table, and every `agreement_loaders_every` steps every loader on
// every input the sequence made, must say what the model says.

/// Enough to reach every action from this seed; 300 stopped reaching `update_plus_one` when
/// the `send_email` step was added. The test takes about a minute and a half, most of
/// `test-db`; comparing the loaders less often lets a broken window boundary pass it.
const agreement_sequences_count = 400;
const agreement_steps_count = 40;
/// The loaders run after every this many steps, and after the last.
const agreement_loaders_every = 4;
const agreement_seed = 0x5745_4444_494e_4732; // "WEDDING2"

/// Three numbers for the import, then for each step its eos byte, its number and three more,
/// and the byte that ends the sequence.
const agreement_input_bytes = 3 * 8 + agreement_steps_count * (1 + 4 * 8) + 1;

// Too large for the stack. The test runner runs one test at a time.
var agreement_generator: core.model.Generator = undefined;
var agreement_import: load.ImportBuffers = undefined;
var agreement_model_import: core.model.Model.ImportBuffers = undefined;

test "agreement: after every step of every generated sequence, Postgres holds what the model does" {
    const test_db = try TestDb.create(.{ .migrated = true });
    defer test_db.destroy();
    var conn = try test_db.open();
    defer conn.deinit();
    // Emptying the tables between sequences is the test's, and `truncate` the owner's.
    var owner = try test_db.openOwner();
    defer owner.deinit();

    var prng: std.Random.DefaultPrng = .init(agreement_seed);
    const random = prng.random();
    var seen: std.EnumSet(std.meta.Tag(Action)) = .empty;
    var loader_runs: usize = 0;
    for (0..agreement_sequences_count) |_| {
        _ = try owner.exec(truncate_sql, .{});
        var input: [agreement_input_bytes]u8 = undefined;
        try writeSequence(random, &input);
        var smith: std.testing.Smith = .{ .in = &input };
        const generator = &agreement_generator;
        try generator.start(&smith);
        var steps_count: usize = 0;
        while (true) : (steps_count += 1) {
            try applyStep(&conn, generator.taken(), &seen);
            try expectTablesMatch(&conn, generator.model());
            if (steps_count % agreement_loaders_every == 0) {
                try expectLoadersMatchIn(&conn, generator, &loader_runs);
            }
            if (!try generator.next()) break;
        }
        try expectLoadersMatchIn(&conn, generator, &loader_runs);
    }
    // A variant no sequence produced would be a statement nothing checked.
    const missing = seen.complement();
    var iterator = missing.iterator();
    while (iterator.next()) |tag| std.debug.print("agreement: never applied {t}\n", .{tag});
    try std.testing.expectEqual(0, missing.count());
}

/// Runs the loaders in a transaction that is rolled back, taking turns: with `.change`, and with
/// `.read` in a read-only transaction, as a page load would.
fn expectLoadersMatchIn(
    conn: *pg.Conn,
    generator: *const core.model.Generator,
    runs: *usize,
) !void {
    defer runs.* += 1;
    const intent: load.Intent = if (runs.* % 2 == 0) .change else .read;
    try conn.begin();
    if (intent == .read) _ = try conn.exec("set transaction read only", .{});
    try expectLoadersMatch(conn, generator, intent);
    connect.rollback(conn, null);
}

const truncate_sql =
    \\truncate invite_rounds, parties, guests, sessions, login_codes, email_outbox
    \\restart identity cascade
;

/// Smith input for the generator, as `state.fuzzInput` lays it out: every step number in
/// range, and half of the other numbers small, which picks the likely case.
fn writeSequence(random: std.Random, input: *[agreement_input_bytes]u8) !void {
    var w: std.Io.Writer = .fixed(input);
    const steps_count = @typeInfo(core.model.Step).@"enum".field_names.len;
    for (0..3) |_| try writeNumber(&w, random);
    for (0..agreement_steps_count) |_| {
        try w.writeByte(0);
        try w.writeInt(u64, random.uintLessThan(u64, steps_count), .little);
        for (0..3) |_| try writeNumber(&w, random);
    }
    try w.writeByte(1);
    assert(w.end == input.len);
}

fn writeNumber(w: *std.Io.Writer, random: std.Random) !void {
    const number = if (random.boolean()) random.uintLessThan(u64, 4) else random.int(u64);
    try w.writeInt(u64, number, .little);
}

fn applyStep(
    conn: *pg.Conn,
    taken: []const Action,
    seen: *std.EnumSet(std.meta.Tag(Action)),
) !void {
    var texts: [core.model.step_actions_max]apply.EmailText = undefined;
    var texts_count: usize = 0;
    for (taken) |*action| {
        seen.insert(action.*);
        switch (action.*) {
            .queue_email => |*payload| {
                const code = if (payload.code) |*found| found else null;
                texts[texts_count] = emailText(payload.kind, code);
                texts_count += 1;
            },
            else => {},
        }
    }
    try connect.transaction(conn, apply.applyAll, .{ conn, taken, texts[0..texts_count] });
}

/// What the shell would render for a queued email, reduced to what tells two apart.
fn emailText(kind: state.EmailKind, code: ?*const token.LoginCode) apply.EmailText {
    const body = if (code) |found| found.slice() else "confirm";
    return .{ .subject = @tagName(kind), .text = body, .html = body };
}

fn expectTablesMatch(conn: *pg.Conn, model: *const core.model.Model) !void {
    try expectRoundsMatch(conn, model);
    try expectPartiesMatch(conn, model);
    try expectGuestsMatch(conn, model);
    try expectSessionsMatch(conn, model);
    try expectLoginCodesMatch(conn, model);
    try expectOutboxMatches(conn, model);
}

const rounds_sql = std.fmt.comptimePrint(
    "select id, name, opens_at, rsvp_closes_at from invite_rounds order by id limit {d}",
    .{limits.rounds_max + 1},
);

fn expectRoundsMatch(conn: *pg.Conn, model: *const core.model.Model) !void {
    var result = try conn.query(rounds_sql, .{});
    defer result.deinit();
    const rounds = model.rounds[0..model.rounds_count];
    var index: usize = 0;
    while (try result.next()) |row| : (index += 1) {
        try std.testing.expect(index < rounds.len);
        const expected = &rounds[index];
        try std.testing.expectEqual(@as(i64, @intCast(index + 1)), try row.get(i64, 0));
        try std.testing.expectEqualStrings(expected.name.slice(), try row.get([]const u8, 1));
        try expectInstant(expected.dates.opens_at, try row.get(?i64, 2));
        try expectInstant(expected.dates.rsvp_closes_at, try row.get(?i64, 3));
    }
    try std.testing.expectEqual(rounds.len, index);
}

const parties_sql = std.fmt.comptimePrint(
    \\select id, label, round_id, max_plus_ones, message, rsvp_updated_at, notes
    \\from parties order by id limit {d}
, .{limits.parties_max + 1});

fn expectPartiesMatch(conn: *pg.Conn, model: *const core.model.Model) !void {
    var result = try conn.query(parties_sql, .{});
    defer result.deinit();
    const parties = model.parties[0..model.parties_count];
    var index: usize = 0;
    while (try result.next()) |row| : (index += 1) {
        try std.testing.expect(index < parties.len);
        const expected = &parties[index];
        try std.testing.expectEqual(@as(i64, @intCast(index + 1)), try row.get(i64, 0));
        try std.testing.expectEqualStrings(expected.label.slice(), try row.get([]const u8, 1));
        try std.testing.expectEqual(@backingInt(expected.round), try row.get(i64, 2));
        try std.testing.expectEqual(@as(i32, expected.max_plus_ones), try row.get(i32, 3));
        try std.testing.expectEqualStrings(expected.message.slice(), try row.get([]const u8, 4));
        try expectInstant(expected.rsvp_updated_at, try row.get(?i64, 5));
        // Only the operator writes notes, and no action does.
        try std.testing.expectEqualStrings("", try row.get([]const u8, 6));
    }
    try std.testing.expectEqual(parties.len, index);
}

const guests_sql = std.fmt.comptimePrint(
    \\select id, party_id, name, is_plus_one, invited_by, phone, invite_token, invite_sent_at,
    \\  email, email_verified_at, rsvp, dietary
    \\from guests order by id limit {d}
, .{limits.guests_max + 1});

/// A removed plus-one has no row, and no other guest takes its id.
fn expectGuestsMatch(conn: *pg.Conn, model: *const core.model.Model) !void {
    var result = try conn.query(guests_sql, .{});
    defer result.deinit();
    const guests = model.guests[0..model.guests_count];
    var index: usize = 0;
    while (try result.next()) |row| : (index += 1) {
        while (index < guests.len and guests[index].removed) index += 1;
        try std.testing.expect(index < guests.len);
        try std.testing.expectEqual(@as(i64, @intCast(index + 1)), try row.get(i64, 0));
        try expectGuestRow(&guests[index], row);
    }
    for (guests[@min(index, guests.len)..]) |*left| try std.testing.expect(left.removed);
}

fn expectGuestRow(expected: *const core.model.Guest, row: pg.Row) !void {
    try std.testing.expectEqual(@backingInt(expected.party), try row.get(i64, 1));
    try std.testing.expectEqualStrings(expected.name.slice(), try row.get([]const u8, 2));
    try std.testing.expectEqual(expected.is_plus_one, try row.get(bool, 3));
    try std.testing.expectEqual(expected.invited_by, try row.get(?state.Inviter, 4));
    const phone = if (expected.phone) |*found| found.slice() else null;
    try expectText(phone, try row.get(?[]const u8, 5));
    const invite_token = if (expected.invite_token) |*found| found.slice() else null;
    try expectText(invite_token, try row.get(?[]const u8, 6));
    try expectInstant(expected.invite_sent_at, try row.get(?i64, 7));
    const email = if (expected.email) |*found| found.slice() else null;
    try expectText(email, try row.get(?[]const u8, 8));
    try expectInstant(expected.email_verified_at, try row.get(?i64, 9));
    try std.testing.expectEqual(expected.rsvp, try row.get(state.Rsvp, 10));
    try std.testing.expectEqual(expected.dietary, try row.get(state.Dietary, 11));
}

const sessions_sql = std.fmt.comptimePrint(
    \\select id, guest_id, token_hash, verified, created_at, last_seen_at, expires_at, revoked_at
    \\from sessions order by id limit {d}
, .{limits.model_sessions_max + 1});

fn expectSessionsMatch(conn: *pg.Conn, model: *const core.model.Model) !void {
    var result = try conn.query(sessions_sql, .{});
    defer result.deinit();
    const sessions = model.sessions[0..model.sessions_count];
    var index: usize = 0;
    while (try result.next()) |row| : (index += 1) {
        try std.testing.expect(index < sessions.len);
        const expected = &sessions[index];
        try std.testing.expectEqual(@as(i64, @intCast(index + 1)), try row.get(i64, 0));
        try std.testing.expectEqual(@backingInt(expected.guest), try row.get(i64, 1));
        const token_hash = try row.get([]const u8, 2);
        try std.testing.expectEqualSlices(u8, &expected.token_hash.bytes, token_hash);
        try std.testing.expectEqual(expected.verified, try row.get(bool, 3));
        try expectInstant(expected.created_at, try row.get(?i64, 4));
        try expectInstant(expected.last_seen_at, try row.get(?i64, 5));
        try expectInstant(expected.expires_at, try row.get(?i64, 6));
        try expectInstant(expected.revoked_at, try row.get(?i64, 7));
    }
    try std.testing.expectEqual(sessions.len, index);
}

const login_codes_sql = std.fmt.comptimePrint(
    \\select id, guest_id, code_hash, attempts, created_at, expires_at, consumed_at
    \\from login_codes order by id limit {d}
, .{limits.model_login_codes_max + 1});

fn expectLoginCodesMatch(conn: *pg.Conn, model: *const core.model.Model) !void {
    var result = try conn.query(login_codes_sql, .{});
    defer result.deinit();
    const codes = model.login_codes[0..model.login_codes_count];
    var index: usize = 0;
    while (try result.next()) |row| : (index += 1) {
        try std.testing.expect(index < codes.len);
        const expected = &codes[index];
        try std.testing.expectEqual(@as(i64, @intCast(index + 1)), try row.get(i64, 0));
        try std.testing.expectEqual(@backingInt(expected.guest), try row.get(i64, 1));
        const code_hash = try row.get([]const u8, 2);
        try std.testing.expectEqualSlices(u8, &expected.code_hash.bytes, code_hash);
        try std.testing.expectEqual(@as(i32, expected.attempts), try row.get(i32, 3));
        try expectInstant(expected.created_at, try row.get(?i64, 4));
        try expectInstant(expected.expires_at, try row.get(?i64, 5));
        try expectInstant(expected.consumed_at, try row.get(?i64, 6));
    }
    try std.testing.expectEqual(codes.len, index);
}

const outbox_sql = std.fmt.comptimePrint(
    \\select id, kind, to_email, subject, body_text, body_html, requested_ip, created_at,
    \\  attempts, last_error, provider_id, sent_at
    \\from email_outbox order by id limit {d}
, .{limits.model_outbox_rows_max + 1});

fn expectOutboxMatches(conn: *pg.Conn, model: *const core.model.Model) !void {
    var result = try conn.query(outbox_sql, .{});
    defer result.deinit();
    const emails = model.emails[0..model.emails_count];
    var index: usize = 0;
    while (try result.next()) |row| : (index += 1) {
        try std.testing.expect(index < emails.len);
        const expected = &emails[index];
        try std.testing.expectEqual(@as(i64, @intCast(index + 1)), try row.get(i64, 0));
        try std.testing.expectEqual(expected.kind, try row.get(state.EmailKind, 1));
        try std.testing.expectEqualStrings(expected.to.slice(), try row.get([]const u8, 2));
        const text = emailText(expected.kind, if (expected.code) |*code| code else null);
        try std.testing.expectEqualStrings(text.subject, try row.get([]const u8, 3));
        try std.testing.expectEqualStrings(text.text, try row.get([]const u8, 4));
        try std.testing.expectEqualStrings(text.html, try row.get([]const u8, 5));
        const requested_ip = try row.get([]const u8, 6);
        try std.testing.expectEqualStrings(expected.requested_ip.slice(), requested_ip);
        try expectInstant(expected.created_at, try row.get(?i64, 7));
        // What the worker's `send_email` steps wrote.
        try std.testing.expectEqual(@as(i32, @intCast(expected.attempts)), try row.get(i32, 8));
        try std.testing.expectEqualStrings(expected.last_error.slice(), try row.get([]const u8, 9));
        const provider_id = try row.get([]const u8, 10);
        try std.testing.expectEqualStrings(expected.provider_id.slice(), provider_id);
        try expectInstant(expected.sent_at, try row.get(?i64, 11));
    }
    try std.testing.expectEqual(emails.len, index);
}

fn expectInstant(expected: ?Timestamp, actual: ?i64) !void {
    try std.testing.expectEqual(if (expected) |found| found.microseconds() else null, actual);
}

fn expectText(expected: ?[]const u8, actual: ?[]const u8) !void {
    if (expected == null or actual == null) return std.testing.expectEqual(expected, actual);
    try std.testing.expectEqualStrings(expected.?, actual.?);
}

/// Calls each loader of `load.zig` and its namesake in `model.zig` on every input the sequence
/// made, and one that it did not, inside a transaction the caller rolls back.
fn expectLoadersMatch(
    conn: *pg.Conn,
    generator: *const core.model.Generator,
    intent: load.Intent,
) !void {
    defer shared_scratch.reset();
    const model = generator.model();
    var inputs: Inputs = .{};
    inputs.collect(model);
    try expectInviteLoadersMatch(conn, model, .{
        .inputs = &inputs,
        .now = generator.now(),
        .intent = intent,
    });
    for (inputs.emails[0..inputs.emails_count]) |email| {
        for (inputs.ips[0..inputs.ips_count]) |ip| {
            const request: load.Request = .{ .email = email, .ip = ip, .now = generator.now() };
            try std.testing.expectEqual(model.counts(request), try load.counts(conn, request));
            try std.testing.expectEqualDeep(
                model.requestState(request),
                try load.requestState(conn, request, intent),
            );
        }
        try std.testing.expectEqual(model.emailOwner(email), try load.emailOwner(conn, email));
        const email_guest = try load.emailGuest(conn, email, intent);
        try std.testing.expectEqualDeep(model.emailGuest(email), email_guest);
        const loaded = try load.codeState(conn, email, intent);
        try std.testing.expectEqualDeep(model.codeState(email), loaded);
    }
    try expectSessionLoadersMatch(conn, model, generator.sessionTokens());
    try expectPartyLoadersMatch(conn, model, intent);
    try expectOperatorLoadersMatch(conn, model, intent);
    try expectImportMatches(conn, model, intent);
    // Every row `wedding retry-email` may load, and an id on either side of them.
    for (0..model.emails_count + 2) |number| {
        const id: state.OutboxId = @fromBackingInt(@intCast(number));
        try std.testing.expectEqualDeep(model.retryRow(id), try load.retryRow(conn, id, intent));
    }
}

/// The addresses and IPs a sequence used, each once, and one it did not use.
const Inputs = struct {
    emails: [limits.guests_max + limits.model_outbox_rows_max + 1]EmailAddress = undefined,
    emails_count: usize = 0,
    ips: [limits.model_outbox_rows_max + 1][]const u8 = undefined,
    ips_count: usize = 0,

    fn collect(inputs: *Inputs, model: *const core.model.Model) void {
        inputs.addEmail(core.email_address.normalize("nobody@example.com").address);
        inputs.addIp("198.51.100.7");
        for (model.guests[0..model.guests_count]) |*guest| {
            if (guest.removed) continue;
            if (guest.email) |email| inputs.addEmail(email);
        }
        for (model.emails[0..model.emails_count]) |*email| {
            inputs.addEmail(email.to);
            inputs.addIp(email.requested_ip.slice());
        }
    }

    fn addEmail(inputs: *Inputs, email: EmailAddress) void {
        for (inputs.emails[0..inputs.emails_count]) |*known| if (known.eql(&email)) return;
        inputs.emails[inputs.emails_count] = email;
        inputs.emails_count += 1;
    }

    fn addIp(inputs: *Inputs, ip: []const u8) void {
        for (inputs.ips[0..inputs.ips_count]) |known| if (std.mem.eql(u8, known, ip)) return;
        inputs.ips[inputs.ips_count] = ip;
        inputs.ips_count += 1;
    }
};

fn expectInviteLoadersMatch(
    conn: *pg.Conn,
    model: *const core.model.Model,
    at: struct { inputs: *const Inputs, now: Timestamp, intent: load.Intent },
) !void {
    const scratch = shared_scratch.scratch();
    const intent = at.intent;
    const request: load.Request = .{
        .email = at.inputs.emails[0],
        .ip = at.inputs.ips[0],
        .now = at.now,
    };
    const unknown = token.inviteToken(&@as([token.invite_token_random_bytes]u8, @splat(0xff)));
    try std.testing.expectEqual(null, model.claimGuest(unknown));
    try std.testing.expectEqual(null, try load.claimGuest(conn, scratch, unknown, intent));
    for (model.guests[0..model.guests_count]) |*guest| {
        if (guest.removed) continue;
        const invite_token = guest.invite_token orelse continue;
        const loaded = try load.claimState(conn, scratch, invite_token, request, intent);
        try std.testing.expectEqualDeep(model.claimState(invite_token, request), loaded);
    }
}

fn expectSessionLoadersMatch(
    conn: *pg.Conn,
    model: *const core.model.Model,
    session_tokens: []const token.SessionToken,
) !void {
    const unknown = token.sessionToken(&@as([token.session_token_random_bytes]u8, @splat(0xff)));
    try std.testing.expectEqual(null, model.loadSession(unknown));
    try std.testing.expectEqual(null, try load.session(conn, unknown));
    for (session_tokens) |session_token| {
        try std.testing.expectEqualDeep(
            model.loadSession(session_token),
            try load.session(conn, session_token),
        );
    }
}

fn expectPartyLoadersMatch(
    conn: *pg.Conn,
    model: *const core.model.Model,
    intent: load.Intent,
) !void {
    const scratch = shared_scratch.scratch();
    var members: [limits.party_guests_max]state.Member = undefined;
    for (model.parties[0..model.parties_count], 1..) |*party, number| {
        const id: state.PartyId = @fromBackingInt(@as(i64, @intCast(number)));
        const loaded = (try load.party(conn, scratch, id, intent)).?;
        try expectPartyEqual(model.partyState(id, &members), loaded);
        const message = (try load.partyMessage(conn, scratch, id)).?;
        try std.testing.expectEqualStrings(model.partyMessage(id), message);

        const moving = (try load.movingParty(conn, scratch, party.label.slice(), intent)).?;
        try std.testing.expectEqual(id, moving.id);
        const round_name = model.rounds[@intCast(@backingInt(party.round) - 1)].name.slice();
        try std.testing.expectEqualStrings(round_name, moving.round_name);
    }
    const missing: state.PartyId = @fromBackingInt(@as(i64, model.parties_count) + 1);
    try std.testing.expectEqual(null, try load.party(conn, scratch, missing, intent));
    try std.testing.expectEqual(null, try load.partyMessage(conn, scratch, missing));
    try std.testing.expectEqual(null, try load.movingParty(conn, scratch, "Nobody", intent));
}

fn expectPartyEqual(expected: state.Party, actual: state.Party) !void {
    try std.testing.expectEqual(expected.id, actual.id);
    try std.testing.expectEqualDeep(expected.round, actual.round);
    try std.testing.expectEqual(expected.max_plus_ones, actual.max_plus_ones);
    try std.testing.expectEqual(expected.members.len, actual.members.len);
    for (expected.members, actual.members) |want, got| {
        try std.testing.expectEqual(want.id, got.id);
        try std.testing.expectEqualStrings(want.name, got.name);
        try std.testing.expectEqual(want.is_plus_one, got.is_plus_one);
        try std.testing.expectEqual(want.rsvp, got.rsvp);
        try std.testing.expectEqual(want.dietary, got.dietary);
        const want_email = if (want.email) |*found| found.slice() else null;
        const got_email = if (got.email) |*found| found.slice() else null;
        try expectText(want_email, got_email);
        try std.testing.expectEqual(want.email_verified, got.email_verified);
    }
}

fn expectOperatorLoadersMatch(
    conn: *pg.Conn,
    model: *const core.model.Model,
    intent: load.Intent,
) !void {
    for (model.rounds[0..model.rounds_count]) |*round| {
        const name = round.name.slice();
        const loaded = try load.roundState(conn, name, intent);
        try std.testing.expectEqualDeep(model.roundState(name), loaded);
    }
    try std.testing.expectEqual(null, try load.roundState(conn, "Round 9", intent));
    for (model.guests[0..model.guests_count], 1..) |*guest, number| {
        const id: state.GuestId = @fromBackingInt(@as(i64, @intCast(number)));
        if (guest.removed) {
            try std.testing.expectEqual(null, try load.inviteGuest(conn, id, intent));
            continue;
        }
        const invite = (try load.inviteGuest(conn, id, intent)).?;
        try std.testing.expectEqualDeep(model.inviteGuest(id), invite);
        // A plus-one is no operator command's guest.
        const loaded = try load.operatorGuest(conn, id, intent);
        if (guest.is_plus_one) try std.testing.expectEqual(null, loaded);
        if (!guest.is_plus_one) try std.testing.expectEqualDeep(model.operatorGuest(id), loaded.?);
    }
}

fn expectImportMatches(conn: *pg.Conn, model: *const core.model.Model, intent: load.Intent) !void {
    const scratch = shared_scratch.scratch();
    const loaded = try load.importCurrent(conn, scratch, &agreement_import, intent);
    try std.testing.expectEqualDeep(model.importCurrent(&agreement_model_import), loaded);
}

// Locking. Each test holds a decision's lock on one connection while a second transaction,
// on a thread of its own, runs into it, as two requests on two handler threads would.

const open_round_sql = "insert into invite_rounds (name, opens_at) values ('Round 1', $1)";
// No parameters, so pg.zig sends it as one simple query, which may hold several statements.
const one_place_left_sql =
    \\insert into parties (label, round_id, max_plus_ones) values ('Rivera', 1, 1);
    \\insert into guests (party_id, name, invited_by, email, email_verified_at)
    \\  values (1, 'Ana Rivera', 'bride', 'ana@example.com', '2027-01-01');
    \\insert into guests (party_id, name, invited_by) values (1, 'Luis Rivera', 'bride');
;
const party_id_1: state.PartyId = @fromBackingInt(1);
const ana_id: state.GuestId = @fromBackingInt(1);

const sessions_setup_sql =
    \\insert into sessions (guest_id, token_hash, verified, created_at, last_seen_at, expires_at,
    \\  revoked_at)
    \\values
    \\  (1, '\x01', true, '2027-01-01', '2027-01-01', '2027-02-01', null),
    \\  (1, '\x02', false, '2027-01-01', '2027-01-01', '2027-02-01', null),
    \\  (1, '\x03', false, '2027-01-01', '2027-01-01', '2027-02-01', '2027-01-01 00:01'),
    \\  (2, '\x04', false, '2027-01-01', '2027-01-01', '2027-02-01', null);
;
const sessions_state_sql =
    "select revoked_at, last_seen_at from sessions order by id limit 5";

test "session actions change only the sessions their guards name" {
    const test_db = try TestDb.create(.{ .migrated = true });
    defer test_db.destroy();
    var conn = try test_db.open();
    defer conn.deinit();
    _ = try conn.exec(open_round_sql, .{test_now.microseconds()});
    _ = try conn.exec(one_place_left_sql, .{});
    _ = try conn.exec(sessions_setup_sql, .{});
    const revoked = minutesAfter(test_now, 1);
    const later = minutesAfter(test_now, 10);
    const between = minutesAfter(test_now, 5);
    const session_1: state.SessionId = @fromBackingInt(1);
    const session_3: state.SessionId = @fromBackingInt(3);
    try apply.applyAll(&conn, &.{
        // Only the live unverified session of this guest: not the verified, not the revoked,
        // not another guest's.
        .{ .revoke_unverified_sessions = .{ .guest = ana_id, .at = later } },
        // A second logout of a revoked session keeps the instant of the first.
        .{ .revoke_session = .{ .session = session_3, .at = later } },
        // `last_seen_at` moves forward, and an earlier instant after it changes nothing.
        .{ .mark_session_seen = .{ .session = session_1, .at = later } },
        .{ .mark_session_seen = .{ .session = session_1, .at = between } },
    }, &.{});

    const expected = [_]struct { revoked_at: ?Timestamp, last_seen_at: Timestamp }{
        .{ .revoked_at = null, .last_seen_at = later },
        .{ .revoked_at = later, .last_seen_at = test_now },
        .{ .revoked_at = revoked, .last_seen_at = test_now },
        .{ .revoked_at = null, .last_seen_at = test_now },
    };
    var result = try conn.query(sessions_state_sql, .{});
    defer connect.finish(result);
    for (expected) |session| {
        const row = (try result.next()).?;
        try expectInstant(session.revoked_at, try row.get(?i64, 0));
        try expectInstant(session.last_seen_at, try row.get(i64, 1));
    }
    try std.testing.expectEqual(null, try result.next());
}

test "a plus-one's row records the instant it was added" {
    const test_db = try TestDb.create(.{ .migrated = true });
    defer test_db.destroy();
    var conn = try test_db.open();
    defer conn.deinit();
    _ = try conn.exec(open_round_sql, .{test_now.microseconds()});
    _ = try conn.exec(one_place_left_sql, .{});
    const added = minutesAfter(test_now, 7);
    try apply.applyAll(&conn, &.{.{ .add_plus_one = .{
        .party = party_id_1,
        .name = "Sam Ortiz",
        .dietary = .none,
        .at = added,
    } }}, &.{});
    const sql = "select created_at from guests where is_plus_one";
    var row = (try conn.row(sql, .{})).?;
    defer row.deinit() catch |err| std.debug.print("row: {t}\n", .{err});
    try std.testing.expectEqual(added.microseconds(), try row.get(i64, 0));
}

const message_then_rename = [_]Action{
    .{ .set_party_message = .{ .party = party_id_1, .message = "Changed" } },
    .{ .set_guest_name = .{ .guest = luis_id, .name = "Luis R" } },
};

fn applyMessageThenRename(conn: *pg.Conn) !void {
    try apply.applyAll(conn, &message_then_rename, &.{});
}

test "a change whose row was deleted after its load rolls back, naming the action and the row" {
    const test_db = try TestDb.create(.{ .migrated = true });
    defer test_db.destroy();
    var conn = try test_db.open();
    defer conn.deinit();
    _ = try conn.exec(open_round_sql, .{test_now.microseconds()});
    _ = try conn.exec(one_place_left_sql, .{});
    // A database client deletes the guest the import read without a lock, before it applies.
    _ = try conn.exec("delete from guests where id = 2", .{});
    const found = connect.transaction(&conn, applyMessageThenRename, .{&conn});
    try std.testing.expectError(error.StoredRowInvalid, found);
    try expectInvalid(.{
        .table = "guests",
        .id = 2,
        .column = "set_guest_name",
        .kind = .missing,
    });
    // The message the first action set rolled back with it, on a connection still usable.
    try std.testing.expect(connect.usable(&conn));
    var row = (try conn.row("select message from parties where id = 1", .{})).?;
    defer row.deinit() catch |err| std.debug.print("row: {t}\n", .{err});
    try std.testing.expectEqualStrings("", try row.get([]const u8, 0));
}

const queued_email = [_]Action{.{ .queue_email = .{
    .kind = .claim_confirmation,
    .to = core.email_address.normalize("ana@example.com").address,
    .requested_ip = "203.0.113.1",
    .code = null,
    .at = test_now,
} }};

fn applyQueuedEmail(conn: *pg.Conn) !void {
    const text: apply.EmailText = .{ .subject = "s", .text = "t", .html = "h" };
    try apply.applyAll(conn, &queued_email, &.{text});
}

test "an insert a trigger drops is an error that rolls back, not a crash" {
    const test_db = try TestDb.create(.{ .migrated = true });
    defer test_db.destroy();
    var owner = try test_db.openOwner();
    defer owner.deinit();
    var conn = try test_db.open();
    defer conn.deinit();
    // Something outside the code: a trigger, in this test's own database, that drops the row.
    _ = try owner.exec(
        \\create function drop_row() returns trigger language plpgsql as $$
        \\begin return null; end $$;
        \\create trigger drop_outbox before insert on email_outbox
        \\  for each row execute function drop_row();
    , .{});
    const found = connect.transaction(&conn, applyQueuedEmail, .{&conn});
    try std.testing.expectError(error.NoRowChanged, found);
    try std.testing.expect(connect.usable(&conn));
    try expectAnswers(&conn);
}

test "importCurrent loads the most rounds, parties and guests, and one more of any is too many" {
    const test_db = try TestDb.create(.{ .migrated = true });
    defer test_db.destroy();
    defer shared_scratch.reset();
    var conn = try test_db.open();
    defer conn.deinit();
    // Filling and emptying the tables is the test's set-up, the owner's.
    var owner = try test_db.openOwner();
    defer owner.deinit();
    const fill_sql = std.fmt.comptimePrint(
        \\insert into invite_rounds (name) select 'Round ' || n from generate_series(1, {d}) n;
        \\insert into parties (label, round_id, max_plus_ones)
        \\  select 'Party ' || n, 1, {d} from generate_series(1, {d}) n;
        \\insert into guests (party_id, name, invited_by)
        \\  select 1 + n % {d}, 'Listed Guest ' || n, 'bride' from generate_series(1, {d}) n;
        \\insert into guests (party_id, name, is_plus_one, rsvp, dietary, created_at)
        \\  select 1 + n % {d}, 'Plus One', true, 'yes', 'none', '2027-01-01'
        \\  from generate_series(1, {d}) n;
    , .{
        limits.rounds_max,
        limits.plus_ones_max,
        limits.parties_max,
        limits.parties_max,
        limits.listed_guests_max,
        limits.parties_max,
        limits.guests_max - limits.listed_guests_max,
    });
    _ = try owner.exec(fill_sql, .{});

    var buffers: load.ImportBuffers = undefined;
    const current = try load.importCurrent(&conn, shared_scratch.scratch(), &buffers, .read);
    try std.testing.expectEqual(limits.rounds_max, current.rounds.len);
    try std.testing.expectEqual(limits.parties_max, current.parties.len);
    try std.testing.expectEqual(limits.guests_max, current.guests.len);

    const one_more = [_]struct { add: []const u8, remove: []const u8 }{
        .{
            .add = "insert into invite_rounds (name) values ('One More')",
            .remove = "delete from invite_rounds where name = 'One More'",
        },
        .{
            .add = "insert into parties (label, round_id) values ('One More', 1)",
            .remove = "delete from parties where label = 'One More'",
        },
        .{
            .add = "insert into guests (party_id, name, invited_by) " ++
                "values (1, 'One More', 'groom')",
            .remove = "delete from guests where name = 'One More'",
        },
    };
    for (one_more) |extra| {
        shared_scratch.reset();
        _ = try owner.exec(extra.add, .{});
        const scratch = shared_scratch.scratch();
        const loaded = load.importCurrent(&conn, scratch, &buffers, .read);
        try std.testing.expectError(error.TooManyRows, loaded);
        _ = try owner.exec(extra.remove, .{});
    }
}

test "migrate reads the most applied versions, and one more is too many" {
    const test_db = try TestDb.create(.{ .migrated = true });
    defer test_db.destroy();
    var conn = try test_db.openOwner();
    defer conn.deinit();
    // Versions a later binary applied, which this one does not know.
    const fill_sql = std.fmt.comptimePrint(
        \\insert into schema_migrations (version, applied_at)
        \\select '9' || lpad(n::text, 4, '0') || '_later', '2027-01-01'
        \\from generate_series(1, {d}) n
    , .{limits.migrations_max - migrate.embedded.len});
    _ = try conn.exec(fill_sql, .{});
    var output: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&output);
    const plan = try migrate.status(&conn, &w);
    try std.testing.expectEqual(0, plan.pending_count);

    const one_more_sql =
        "insert into schema_migrations (version, applied_at) values ('99999_later', '2027-01-01')";
    _ = try conn.exec(one_more_sql, .{});
    w.end = 0;
    try std.testing.expectError(error.TooManyMigrations, migrate.status(&conn, &w));
    try std.testing.expectEqualStrings(
        "migrate --status: cannot read schema_migrations: TooManyMigrations\n",
        w.buffered(),
    );
}

/// A transaction on its own connection and thread. `Body` has `fn run(*Body, *pg.Conn) !void`,
/// which begins and commits its own transaction.
pub fn Waiter(comptime Body: type) type {
    return struct {
        conn: pg.Conn,
        body: Body,
        thread: std.Thread = undefined,
        done: std.atomic.Value(bool) = .init(false),
        result: anyerror!void = {},

        const Self = @This();

        pub fn start(waiter: *Self) !void {
            waiter.thread = try std.Thread.spawn(.{}, runOnThread, .{waiter});
        }

        fn runOnThread(waiter: *Self) void {
            waiter.result = waiter.body.run(&waiter.conn);
            waiter.done.store(true, .release);
        }

        /// Waits for the thread, and returns what its transaction returned.
        pub fn join(waiter: *Self) !void {
            waiter.thread.join();
            return waiter.result;
        }
    };
}

const lock_waits_sql =
    \\select count(*) from pg_stat_activity
    \\where datname = current_database() and wait_event_type = 'Lock'
;
const lock_polls_max = 500;

/// Returns once a session of the test's database waits on a lock, or the waiter has ended.
/// `observer` runs no transaction of its own, since one would freeze what it sees of
/// `pg_stat_activity`.
pub fn waitUntilBlockedOrDone(observer: *pg.Conn, done: *const std.atomic.Value(bool)) !void {
    for (0..lock_polls_max) |_| {
        if (done.load(.acquire)) return;
        if (try countRows(observer, lock_waits_sql) > 0) return;
        try std.testing.io.sleep(.fromMilliseconds(10), .awake);
    }
    return error.WaiterNeitherBlockedNorDone;
}

const Migrate = struct {
    applied: u16 = 0,

    fn run(body: *Migrate, conn: *pg.Conn) !void {
        var output: [256]u8 = undefined;
        var w: std.Io.Writer = .fixed(&output);
        body.applied = try migrate.migrate(conn, test_now, &w);
    }
};

test "two migrations started at once on an empty database apply each file once" {
    const test_db = try TestDb.create(.{ .migrated = false });
    defer test_db.destroy();
    var holder = try test_db.openOwner();
    defer holder.deinit();
    var observer = try test_db.openOwner();
    defer observer.deinit();
    const lock_sql = "select pg_advisory_lock($1)";
    _ = try holder.exec(lock_sql, .{migrate.advisory_lock_key});

    var waiters: [2]Waiter(Migrate) = undefined;
    for (&waiters) |*waiter| waiter.* = .{ .conn = try test_db.openOwner(), .body = .{} };
    defer for (&waiters) |*waiter| waiter.conn.deinit();
    for (&waiters) |*waiter| try waiter.start();
    // Both wait for the lock `holder` has, so both start together once it lets go.
    for (0..lock_polls_max) |_| {
        if (waiters[0].done.load(.acquire) and waiters[1].done.load(.acquire)) break;
        if (try countRows(&observer, lock_waits_sql) == 2) break;
        try std.testing.io.sleep(.fromMilliseconds(10), .awake);
    } else return error.MigratorsNeitherBlockedNorDone;
    _ = try holder.exec("select pg_advisory_unlock($1)", .{migrate.advisory_lock_key});

    for (&waiters) |*waiter| try waiter.join();
    try std.testing.expectEqual(1, waiters[0].body.applied + waiters[1].body.applied);
    const applied_count = try countRows(&observer, "select count(*) from schema_migrations");
    try std.testing.expectEqual(migrate.embedded.len, @as(usize, @intCast(applied_count)));
}

const AddPlusOne = struct {
    outcome: ?core.plus_ones.AddOutcome = null,
    scratch: TestScratch = .{},

    fn run(body: *AddPlusOne, conn: *pg.Conn) !void {
        defer body.scratch.reset();
        try connect.transaction(conn, work, .{ body, conn });
    }

    fn work(body: *AddPlusOne, conn: *pg.Conn) !void {
        const party = (try load.party(conn, body.scratch.scratch(), party_id_1, .change)).?;
        const jo: core.forms.PlusOneForm = .{ .name = "Jo", .dietary = .none };
        const decision = core.plus_ones.decideAdd(&party, &jo, .guest, test_now);
        body.outcome = decision.outcome;
        try apply.applyAll(conn, decision.slice(), &.{});
    }
};

test "a plus-one added while another is added waits, sees it, and is refused at the limit" {
    const test_db = try TestDb.create(.{ .migrated = true });
    defer test_db.destroy();
    defer shared_scratch.reset();
    var first = try test_db.open();
    defer first.deinit();
    var observer = try test_db.open();
    defer observer.deinit();
    _ = try first.exec(open_round_sql, .{minutesAfter(test_now, -60).microseconds()});
    _ = try first.exec(one_place_left_sql, .{});

    try first.begin();
    const party = (try load.party(&first, shared_scratch.scratch(), party_id_1, .change)).?;
    const sam: core.forms.PlusOneForm = .{ .name = "Sam", .dietary = .none };
    const added = core.plus_ones.decideAdd(&party, &sam, .guest, test_now);
    try std.testing.expectEqual(.added, added.outcome);
    try apply.applyAll(&first, added.slice(), &.{});

    var waiter: Waiter(AddPlusOne) = .{ .conn = try test_db.open(), .body = .{} };
    defer waiter.conn.deinit();
    try waiter.start();
    try waitUntilBlockedOrDone(&observer, &waiter.done);
    try first.commit();
    try waiter.join();
    try std.testing.expectEqual(.at_limit, waiter.body.outcome.?);
    const plus_ones_sql = "select count(*) from guests where is_plus_one";
    try std.testing.expectEqual(1, try countRows(&first, plus_ones_sql));
}

const SetMemberEmail = struct {
    outcome: ?core.member_email.Outcome = null,
    scratch: TestScratch = .{},

    fn run(body: *SetMemberEmail, conn: *pg.Conn) !void {
        defer body.scratch.reset();
        try connect.transaction(conn, work, .{ body, conn });
    }

    fn work(body: *SetMemberEmail, conn: *pg.Conn) !void {
        const party = (try load.party(conn, body.scratch.scratch(), party_id_1, .change)).?;
        const email = core.email_address.normalize("ana.r@example.com").address;
        const input: core.member_email.Input = .{
            // Ana, from her link: her own email.
            .by = .{ .guest = ana_id, .verified = false },
            .guest = ana_id,
            .email = email,
            .email_owner = try load.emailOwner(conn, email),
        };
        const decision = core.member_email.decide(&party, &input, test_now);
        body.outcome = decision.outcome;
        try apply.applyAll(conn, decision.slice(), &.{});
    }
};

test "a member's email set while the operator unlinks it waits, and sees it unverified" {
    const test_db = try TestDb.create(.{ .migrated = true });
    defer test_db.destroy();
    var first = try test_db.open();
    defer first.deinit();
    var observer = try test_db.open();
    defer observer.deinit();
    _ = try first.exec(open_round_sql, .{minutesAfter(test_now, -60).microseconds()});
    _ = try first.exec(one_place_left_sql, .{});

    // Unlinking holds Ana's row, not the party's; the party's loader must wait for it.
    try first.begin();
    const guest = try load.operatorGuest(&first, ana_id, .change);
    const unlink = core.operator.decideUnlinkEmail(guest, test_now);
    try apply.applyAll(&first, unlink.slice(), &.{});

    var waiter: Waiter(SetMemberEmail) = .{ .conn = try test_db.open(), .body = .{} };
    defer waiter.conn.deinit();
    try waiter.start();
    try waitUntilBlockedOrDone(&observer, &waiter.done);
    try first.commit();
    try waiter.join();
    try std.testing.expectEqual(.saved, waiter.body.outcome.?);
    const new_email_sql = "select count(*) from guests where email = 'ana.r@example.com'";
    try std.testing.expectEqual(1, try countRows(&first, new_email_sql));
}

const LoadParty = struct {
    members_count: usize = 0,
    scratch: TestScratch = .{},

    fn run(body: *LoadParty, conn: *pg.Conn) !void {
        defer body.scratch.reset();
        try connect.transaction(conn, work, .{ body, conn });
    }

    fn work(body: *LoadParty, conn: *pg.Conn) !void {
        const party = (try load.party(conn, body.scratch.scratch(), party_id_1, .change)).?;
        body.members_count = party.members.len;
    }
};

test "an import that renames a party's guests out of id order and a party decision both end" {
    const test_db = try TestDb.create(.{ .migrated = true });
    defer test_db.destroy();
    defer shared_scratch.reset();
    var importer = try test_db.open();
    defer importer.deinit();
    var observer = try test_db.open();
    defer observer.deinit();
    _ = try importer.exec(open_round_sql, .{minutesAfter(test_now, -60).microseconds()});
    _ = try importer.exec(one_place_left_sql, .{});

    // The import writes guests in the file's order, here Luis before Ana.
    try importer.begin();
    var buffers: load.ImportBuffers = undefined;
    _ = try load.importCurrent(&importer, shared_scratch.scratch(), &buffers, .change);
    const luis: Action = .{ .set_guest_name = .{ .guest = luis_id, .name = "Luis R. Rivera" } };
    try apply.applyAll(&importer, &.{luis}, &.{});

    // The party's loader locks the party, then Ana, then Luis, in id order.
    var waiter: Waiter(LoadParty) = .{ .conn = try test_db.open(), .body = .{} };
    defer waiter.conn.deinit();
    try waiter.start();
    try waitUntilBlockedOrDone(&observer, &waiter.done);
    const ana: Action = .{ .set_guest_name = .{ .guest = ana_id, .name = "Ana R. Rivera" } };
    try apply.applyAll(&importer, &.{ana}, &.{});
    try importer.commit();

    try waiter.join();
    try std.testing.expectEqual(2, waiter.body.members_count);
}

const Unlink = struct {
    fn run(_: *Unlink, conn: *pg.Conn) !void {
        try connect.transaction(conn, work, .{conn});
    }

    fn work(conn: *pg.Conn) !void {
        const guest = try load.operatorGuest(conn, ana_id, .change);
        const decision = core.operator.decideUnlinkEmail(guest, test_now);
        try std.testing.expectEqual(.unlinked, decision.outcome);
        try apply.applyAll(conn, decision.slice(), &.{});
    }
};

test "an unlink while a code is requested for the guest waits, and ends the new code" {
    const test_db = try TestDb.create(.{ .migrated = true });
    defer test_db.destroy();
    var first = try test_db.open();
    defer first.deinit();
    var observer = try test_db.open();
    defer observer.deinit();
    _ = try first.exec(open_round_sql, .{minutesAfter(test_now, -60).microseconds()});
    _ = try first.exec(one_place_left_sql, .{});

    try first.begin();
    const email = core.email_address.normalize("ana@example.com").address;
    const request: load.Request = .{ .email = email, .ip = "203.0.113.1", .now = test_now };
    const request_state = try load.requestState(&first, request, .change);
    const random: [32]u8 = @splat(7);
    const secrets: core.login.Secrets = .{ .random = &random, .key = test_key };
    const input: core.login.RequestInput = .{ .email = email, .ip = request.ip };
    const decision = core.login.decideRequest(&request_state, &input, test_now, secrets);
    try std.testing.expectEqual(.code_sent, decision.outcome);

    // Without the guest's row locked, the unlink commits here and the code below finds no
    // email to attach to.
    var waiter: Waiter(Unlink) = .{ .conn = try test_db.open(), .body = .{} };
    defer waiter.conn.deinit();
    try waiter.start();
    try waitUntilBlockedOrDone(&observer, &waiter.done);
    const text = emailText(.login_code, &decision.slice()[2].queue_email.code.?);
    try apply.applyAll(&first, decision.slice(), &.{text});
    try first.commit();
    try waiter.join();
    // The unlink ended the code at the instant it ran.
    var row = (try first.row("select expires_at from login_codes", .{})).?;
    defer row.deinit() catch |err| std.debug.print("row: {t}\n", .{err});
    try std.testing.expectEqual(test_now.microseconds(), try row.get(i64, 0));
}

// A loader that waits on a row another transaction moves: the party to another round, or the
// guest to another party. Once the mover commits, the loader answers with the row as moved, as
// if its request had come after the move.

const moved_rows_sql =
    \\insert into invite_rounds (name, opens_at, rsvp_closes_at)
    \\  values ('Round 2', '2026-12-01', '2026-12-15 03:59:59');
    \\insert into parties (label, round_id) values ('Okafor', 2);
    \\update guests set invite_token = 'AAAAAAAAAAAAAAAAAAAAAA' where id = 1;
;
/// Round 2's dates, as `moved_rows_sql` writes them: it closed before `test_now`.
const round_2: state.Round = .{
    .opens_at = core.time.startOfUtcDay(.{ .year = 2026, .month = 12, .day = 1 }),
    .rsvp_closes_at = core.time.startOfUtcDay(.{ .year = 2026, .month = 12, .day = 15 })
        .plus(3 * std.time.us_per_hour + 59 * std.time.us_per_min + 59 * std.time.us_per_s),
};
const move_party_sql = "update parties set round_id = 2 where id = 1";
const move_guest_sql = "update guests set party_id = 2 where id = 1";

const MovedLoader = enum { claim, request, code, party, moving_party };

const LoadMoved = struct {
    loader: MovedLoader,
    round: ?state.Round = null,
    round_name: ?[]const u8 = null,
    scratch: TestScratch = .{},

    fn run(body: *LoadMoved, conn: *pg.Conn) !void {
        try connect.transaction(conn, work, .{ body, conn });
    }

    fn work(body: *LoadMoved, conn: *pg.Conn) !void {
        const scratch = body.scratch.scratch();
        const email = core.email_address.normalize("ana@example.com").address;
        const request: load.Request = .{ .email = email, .ip = "203.0.113.1", .now = test_now };
        const invite_token = token.parseInviteToken("AAAAAAAAAAAAAAAAAAAAAA").?;
        switch (body.loader) {
            .claim => {
                const guest = try load.claimGuest(conn, scratch, invite_token, .change);
                body.round = if (guest) |found| found.round else null;
            },
            .request => {
                const guest = (try load.requestState(conn, request, .change)).guest;
                body.round = if (guest) |found| found.round else null;
            },
            .code => {
                const guest = (try load.codeState(conn, email, .change)).guest;
                body.round = if (guest) |found| found.round else null;
            },
            .party => {
                const party = try load.party(conn, scratch, party_id_1, .change);
                body.round = if (party) |found| found.round else null;
            },
            .moving_party => {
                const party = try load.movingParty(conn, scratch, "Rivera", .change);
                body.round_name = if (party) |found| found.round_name else null;
            },
        }
    }
};

const MoveCase = struct { loader: MovedLoader, mover_sql: []const u8 };

const move_cases = [_]MoveCase{
    .{ .loader = .claim, .mover_sql = move_guest_sql },
    .{ .loader = .request, .mover_sql = move_guest_sql },
    .{ .loader = .code, .mover_sql = move_guest_sql },
    .{ .loader = .party, .mover_sql = move_party_sql },
    .{ .loader = .moving_party, .mover_sql = move_party_sql },
};

test "a loader waiting on a row that is moved meanwhile answers with the row as moved" {
    const test_db = try TestDb.create(.{ .migrated = true });
    defer test_db.destroy();
    var mover = try test_db.open();
    defer mover.deinit();
    var observer = try test_db.open();
    defer observer.deinit();
    _ = try mover.exec(open_round_sql, .{minutesAfter(test_now, -60).microseconds()});
    _ = try mover.exec(one_place_left_sql, .{});
    _ = try mover.exec(moved_rows_sql, .{});

    for (move_cases) |case| {
        errdefer std.debug.print("loader: {t}\n", .{case.loader});
        try mover.begin();
        _ = try mover.exec(case.mover_sql, .{});
        var waiter: Waiter(LoadMoved) = .{
            .conn = try test_db.open(),
            .body = .{ .loader = case.loader },
        };
        defer waiter.conn.deinit();
        defer waiter.body.scratch.reset();
        try waiter.start();
        try waitUntilBlockedOrDone(&observer, &waiter.done);
        try std.testing.expect(!waiter.done.load(.acquire));
        try mover.commit();
        try waiter.join();
        // Before the fix, each found nothing: the moved row joined to the round or party it
        // had before the move.
        if (case.loader == .moving_party) {
            try expectText("Round 2", waiter.body.round_name);
        } else {
            try std.testing.expectEqualDeep(@as(?state.Round, round_2), waiter.body.round);
        }
        // Back where the next case starts.
        _ = try mover.exec("update guests set party_id = 1 where id = 1", .{});
        _ = try mover.exec("update parties set round_id = 1 where id = 1", .{});
    }
}

const test_key: token.SecretKey = .{ .bytes = "kkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkk" };

/// Sets the database `DATABASE_URL` and `DATABASE_OWNER_URL` in `environ` name to `database`, as
/// a command run against a test's database is given: the URL is `postgresql://.../<database>?...`.
pub fn pointAt(environ: *std.process.Environ.Map, database: []const u8) !void {
    // Both, so `dev`'s check that they name one database holds, as it does in the dev shell.
    for ([_][]const u8{ "DATABASE_URL", "DATABASE_OWNER_URL" }) |variable| {
        const url = environ.get(variable) orelse continue;
        const query_start = std.mem.findScalar(u8, url, '?') orelse url.len;
        const path_start = std.mem.findScalarLast(u8, url[0..query_start], '/').? + 1;
        var buffer: [limits.database_url_bytes_max]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buffer);
        try w.print("{s}{s}{s}", .{ url[0..path_start], database, url[query_start..] });
        try environ.put(variable, w.buffered());
    }
}

pub fn countRows(conn: *pg.Conn, sql: []const u8) !i64 {
    var row = (try conn.row(sql, .{})).?;
    defer row.deinit() catch |err| std.debug.print("row: {t}\n", .{err});
    return row.get(i64, 0);
}

// The loaders with no namesake in the model.

const outbox_row_sql =
    \\insert into email_outbox (kind, to_email, subject, body_text, body_html, created_at,
    \\  sent_at, attempts)
    \\values ($1, 'ana@example.com', 's', 't', 'h', $2, $3, $4)
;

const OutboxRow = struct {
    kind: state.EmailKind,
    created_at: Timestamp,
    sent_at: ?Timestamp = null,
    attempts: i32 = 0,
};

fn insertOutboxRow(conn: *pg.Conn, row: OutboxRow) !void {
    const sent_at: ?i64 = if (row.sent_at) |found| found.microseconds() else null;
    const args = .{ row.kind, row.created_at.microseconds(), sent_at, row.attempts };
    try std.testing.expectEqual(1, (try conn.exec(outbox_row_sql, args)).?);
}

test "outboxBatch holds the oldest due rows of each kind, and none sent, spent or stale" {
    const test_db = try TestDb.create(.{ .migrated = true });
    defer test_db.destroy();
    var conn = try test_db.open();
    defer conn.deinit();
    const since = core.outbox.loginCodesSince(test_now);
    const just_after: Timestamp = .fromMicroseconds(since.microseconds() + 1);
    const spent = limits.outbox_attempts_max;
    const rows = [_]OutboxRow{
        .{ .kind = .login_code, .created_at = just_after }, // 1: due
        .{ .kind = .login_code, .created_at = since }, // 2: stale, as old as the window
        .{ .kind = .login_code, .created_at = just_after, .sent_at = test_now }, // 3: sent
        .{ .kind = .login_code, .created_at = just_after, .attempts = spent }, // 4: spent
        .{ .kind = .login_code, .created_at = just_after, .attempts = spent - 1 }, // 5: due
        .{ .kind = .claim_confirmation, .created_at = minutesAfter(test_now, -7 * 24 * 60) }, // 6
        .{ .kind = .claim_confirmation, .created_at = since, .sent_at = test_now }, // 7: sent
        .{ .kind = .claim_confirmation, .created_at = since, .attempts = spent }, // 8: spent
        .{ .kind = .claim_confirmation, .created_at = since, .attempts = spent - 1 }, // 9: due
    };
    for (rows) |row| try insertOutboxRow(&conn, row);
    var buffers: load.OutboxBuffers = undefined;
    const batch = try load.outboxBatch(&conn, &buffers, test_now, &.{});
    try expectOutboxIds(&.{ 1, 5 }, batch.login_codes);
    try expectOutboxIds(&.{ 6, 9 }, batch.confirmations);
    try std.testing.expectEqual(spent - 1, batch.login_codes[1].attempts);
    try std.testing.expectEqual(just_after, batch.login_codes[0].created_at);
}

test "outboxBatch holds outbox_batch_max rows of a kind at most, the oldest" {
    const test_db = try TestDb.create(.{ .migrated = true });
    defer test_db.destroy();
    var conn = try test_db.open();
    defer conn.deinit();
    for (0..limits.outbox_batch_max + 1) |_| {
        try insertOutboxRow(&conn, .{ .kind = .claim_confirmation, .created_at = test_now });
    }
    var buffers: load.OutboxBuffers = undefined;
    var expected: [limits.outbox_batch_max]i64 = undefined;
    for (&expected, 1..) |*id, number| id.* = @intCast(number);
    const batch = try load.outboxBatch(&conn, &buffers, test_now, &.{});
    try expectOutboxIds(&expected, batch.confirmations);
    try std.testing.expectEqual(0, batch.login_codes.len);
}

test "outboxBatch takes the rows not listed first, then the listed ones in the list's order" {
    const test_db = try TestDb.create(.{ .migrated = true });
    defer test_db.destroy();
    var conn = try test_db.open();
    defer conn.deinit();
    for (0..limits.outbox_batch_max + 2) |_| {
        try insertOutboxRow(&conn, .{ .kind = .claim_confirmation, .created_at = test_now });
    }
    try insertOutboxRow(&conn, .{ .kind = .login_code, .created_at = test_now }); // 67
    try insertOutboxRow(&conn, .{ .kind = .login_code, .created_at = test_now }); // 68
    try insertOutboxRow(&conn, .{ .kind = .login_code, .created_at = test_now }); // 69
    // 66 confirmations, 3 of them listed: 63 not listed fill the batch but one place, which
    // the listed row that failed longest ago takes.
    // Codes 69 and 67 listed, in that order, after code 68 not listed.
    const listed = [_]core.state.OutboxId{
        @fromBackingInt(69), @fromBackingInt(67), @fromBackingInt(66), @fromBackingInt(3),
        @fromBackingInt(1),
    };
    var buffers: load.OutboxBuffers = undefined;
    const batch = try load.outboxBatch(&conn, &buffers, test_now, &listed);
    var expected: [limits.outbox_batch_max]i64 = undefined;
    expected[0] = 2;
    for (expected[1 .. expected.len - 1], 4..) |*id, number| id.* = @intCast(number);
    expected[expected.len - 1] = 66;
    try expectOutboxIds(&expected, batch.confirmations);
    try expectOutboxIds(&.{ 68, 69, 67 }, batch.login_codes);
}

test "the worker's actions change no row that changed since its worker loaded it" {
    const test_db = try TestDb.create(.{ .migrated = true });
    defer test_db.destroy();
    var conn = try test_db.open();
    defer conn.deinit();
    // 1 was claimed once more than its worker saw; 2 was sent, as by a second server whose
    // worker took the lock while the first's connection was dead.
    try insertOutboxRow(&conn, .{ .kind = .login_code, .created_at = test_now, .attempts = 1 });
    var sent: OutboxRow = .{ .kind = .login_code, .created_at = test_now, .sent_at = test_now };
    sent.attempts = 1;
    try insertOutboxRow(&conn, sent);
    const one: state.OutboxId = @fromBackingInt(@intCast(1));
    const two: state.OutboxId = @fromBackingInt(@intCast(2));
    const stale = [_]core.actions.Action{
        .{ .claim_email = .{ .email = one, .attempts = 0 } },
        .{ .mark_email_sent = .{
            .email = two,
            .provider_id = "4ef9a417-02e9-4d39-ad75-9611e0fcc33c",
            .at = minutesAfter(test_now, 1),
        } },
        .{ .record_email_failure = .{ .email = two, .last_error = "resend 500 api_error" } },
        .{ .set_aside_email = .{ .email = two, .reason = .address_not_held } },
        // Given back or queued again only at the attempts loaded, and only while unsent.
        .{ .record_provider_failure = .{
            .email = one,
            .attempts = 2,
            .failure = .account_refused,
            .text = "resend 401",
        } },
        .{ .record_provider_failure = .{
            .email = two,
            .attempts = 1,
            .failure = .provider_unavailable,
            .text = "resend 503",
        } },
        .{ .retry_email = .{ .email = one, .attempts = 0 } },
        .{ .retry_email = .{ .email = two, .attempts = 1 } },
    };
    for (&stale) |action| {
        const applied = apply.applyAll(&conn, &.{action}, &.{});
        try std.testing.expectError(error.StoredRowInvalid, applied);
    }
    var row = (try conn.row("select (select attempts from email_outbox where id = 1), " ++
        "provider_id, last_error, sent_at = $1 from email_outbox where id = 2", .{
        test_now.microseconds(),
    })).?;
    defer row.deinit() catch |err| std.debug.print("row: {t}\n", .{err});
    try std.testing.expectEqual(1, try row.get(i32, 0));
    try std.testing.expectEqualStrings("", try row.get([]const u8, 1));
    try std.testing.expectEqualStrings("", try row.get([]const u8, 2));
    try std.testing.expect(try row.get(bool, 3));
}

fn expectOutboxIds(expected: []const i64, rows: []const core.outbox.Row) !void {
    try std.testing.expectEqual(expected.len, rows.len);
    for (expected, rows) |id, row| {
        try std.testing.expectEqual(id, @backingInt(row.id));
        try std.testing.expect(!row.sent);
    }
}

const request_row_sql =
    \\insert into email_outbox (kind, to_email, subject, body_text, body_html, requested_ip,
    \\  created_at)
    \\values ($1, $2, 's', 't', 'h', $3, $4)
;

const RequestRow = struct { kind: state.EmailKind, email: []const u8, ip: []const u8, at: i64 };

test "counts takes a row created after each window's start, and one stamped after now" {
    const test_db = try TestDb.create(.{ .migrated = true });
    defer test_db.destroy();
    var conn = try test_db.open();
    defer conn.deinit();
    const now = minutesAfter(test_now, 2 * 24 * 60);
    const request: load.Request = .{
        .email = core.email_address.normalize("ana@example.com").address,
        .ip = "203.0.113.7",
        .now = now,
    };
    const short = core.rate_limit.login_codes_short.since(now).microseconds();
    const daily = core.rate_limit.login_codes_daily.since(now).microseconds();
    const hour = core.rate_limit.ip_emails.since(now).microseconds();
    const at = now.microseconds();
    const ana = "ana@example.com";
    const other_ip = "198.51.100.1";
    // Each window's start, one microsecond inside it, now, and one microsecond after now, which
    // counts: a request that waited for a lock counts the row of the one that held it.
    const rows = [_]RequestRow{
        .{ .kind = .login_code, .email = ana, .ip = other_ip, .at = short },
        .{ .kind = .login_code, .email = ana, .ip = other_ip, .at = short + 1 },
        .{ .kind = .login_code, .email = ana, .ip = other_ip, .at = daily },
        .{ .kind = .login_code, .email = ana, .ip = other_ip, .at = daily + 1 },
        .{ .kind = .login_code, .email = ana, .ip = other_ip, .at = at },
        .{ .kind = .login_code, .email = ana, .ip = other_ip, .at = at + 1 },
        // A confirmation is no login code, and another address's code is not this one's.
        .{ .kind = .claim_confirmation, .email = ana, .ip = other_ip, .at = at },
        .{ .kind = .login_code, .email = "bo@example.com", .ip = other_ip, .at = at },
        // From the request's IP, of any kind, to any address.
        .{ .kind = .claim_confirmation, .email = "bo@example.com", .ip = request.ip, .at = hour },
        .{ .kind = .login_code, .email = "bo@example.com", .ip = request.ip, .at = hour + 1 },
        .{ .kind = .login_code, .email = "cy@example.com", .ip = request.ip, .at = at },
        .{ .kind = .login_code, .email = "cy@example.com", .ip = request.ip, .at = at + 1 },
    };
    for (rows) |row| {
        const args = .{ row.kind, row.email, row.ip, row.at };
        try std.testing.expectEqual(1, (try conn.exec(request_row_sql, args)).?);
    }
    const expected: core.rate_limit.Counts = .{
        .email_codes_short = 3,
        .email_codes_daily = 5,
        .ip_emails = 3,
    };
    try std.testing.expectEqual(expected, try load.counts(&conn, request));
}

test "sentToday counts rows sent since the start of the UTC day, and confirmations apart" {
    const test_db = try TestDb.create(.{ .migrated = true });
    defer test_db.destroy();
    var conn = try test_db.open();
    defer conn.deinit();
    const now = minutesAfter(test_now, 15 * 60);
    const midnight = core.outbox.dayStart(now);
    try std.testing.expectEqual(test_now, midnight);
    const rows = [_]OutboxRow{
        .{ .kind = .login_code, .created_at = test_now, .sent_at = minutesAfter(midnight, -1) },
        .{ .kind = .login_code, .created_at = test_now, .sent_at = midnight },
        .{ .kind = .claim_confirmation, .created_at = test_now, .sent_at = now },
        .{ .kind = .claim_confirmation, .created_at = test_now },
    };
    for (rows) |row| try insertOutboxRow(&conn, row);
    const sent = try load.sentToday(&conn, now);
    try std.testing.expectEqual(core.outbox.SentToday{ .all = 2, .confirmations = 1 }, sent);
}

test "party loads the most listed guests and plus-ones a party holds, and one more is refused" {
    const test_db = try TestDb.create(.{ .migrated = true });
    defer test_db.destroy();
    defer shared_scratch.reset();
    var conn = try test_db.open();
    defer conn.deinit();
    _ = try conn.exec(open_round_sql, .{test_now.microseconds()});
    _ = try conn.exec("insert into parties (label, round_id) values ('Rivera', 1)", .{});
    const listed_sql =
        \\insert into guests (party_id, name, invited_by)
        \\select 1, 'Guest ' || n, 'bride' from generate_series($1::integer, $2::integer) n
    ;
    const plus_ones_sql =
        \\insert into guests (party_id, name, is_plus_one, rsvp)
        \\select 1, 'Plus ' || n, true, 'yes' from generate_series($1::integer, $2::integer) n
    ;
    _ = try conn.exec(listed_sql, .{ 1, limits.party_members_max });
    _ = try conn.exec(plus_ones_sql, .{ 1, limits.plus_ones_max });
    const party_id: state.PartyId = @fromBackingInt(1);
    const full = (try load.party(&conn, shared_scratch.scratch(), party_id, .read)).?;
    try std.testing.expectEqual(limits.party_guests_max, full.members.len);
    try std.testing.expectEqualStrings("Guest 1", full.members[0].name);

    const Case = struct { listed: i32, plus_ones: i32, column: []const u8 };
    const cases = [_]Case{
        .{ .listed = 17, .plus_ones = 0, .column = "more listed guests than a party holds" },
        .{ .listed = 1, .plus_ones = 9, .column = "more plus-ones than a party holds" },
        .{ .listed = 17, .plus_ones = 8, .column = "more guests than a party holds" },
    };
    comptime assert(limits.party_members_max == 16 and limits.plus_ones_max == 8);
    for (cases) |case| {
        _ = try conn.exec("delete from guests", .{});
        _ = try conn.exec(listed_sql, .{ 1, case.listed });
        _ = try conn.exec(plus_ones_sql, .{ 1, case.plus_ones });
        const scratch = shared_scratch.scratch();
        const loaded = load.party(&conn, scratch, party_id, .read);
        try std.testing.expectError(error.StoredRowInvalid, loaded);
        try expectInvalid(.{ .table = "parties", .id = 1, .column = case.column, .kind = .rule });
    }
    try expectAnswers(&conn);
}

fn expectInvalid(expected: db_check.Invalid) !void {
    const found = db_check.lastInvalid();
    try std.testing.expectEqualStrings(expected.table, found.table);
    try std.testing.expectEqual(expected.id, found.id);
    try std.testing.expectEqualStrings(expected.column, found.column);
    try std.testing.expectEqual(expected.kind, found.kind);
}

// Allocation failures. A loader that runs out of scratch fails with `error.OutOfMemory`, as a
// request does when its buffer is full, and leaves the connection usable.

const allocation_rows_sql =
    \\insert into parties (label, round_id, max_plus_ones, message)
    \\  values ('Rivera', 1, 1, 'See you there');
    \\insert into guests (party_id, name, invited_by, invite_token, email)
    \\  values (1, 'Ana Rivera', 'bride', 'AAAAAAAAAAAAAAAAAAAAAA', 'ana@example.com');
    \\insert into guests (party_id, name, invited_by) values (1, 'Luis Rivera', 'bride');
    \\insert into guests (party_id, name, is_plus_one, rsvp) values (1, 'Sam', true, 'yes');
;

test "every loader that takes scratch fails cleanly at each allocation in turn" {
    const test_db = try TestDb.create(.{ .migrated = true });
    defer test_db.destroy();
    defer shared_scratch.reset();
    var conn = try test_db.open();
    defer conn.deinit();
    _ = try conn.exec(open_round_sql, .{test_now.microseconds()});
    _ = try conn.exec(allocation_rows_sql, .{});

    const invite_token = token.parseInviteToken("AAAAAAAAAAAAAAAAAAAAAA").?;
    const email = core.email_address.normalize("ana@example.com").address;
    const request: load.Request = .{ .email = email, .ip = "203.0.113.1", .now = test_now };
    const party_id: state.PartyId = @fromBackingInt(1);
    try expectAllocationFailuresHandled(&conn, load.claimGuest, .{ invite_token, .change });
    try expectAllocationFailuresHandled(
        &conn,
        load.claimState,
        .{ invite_token, request, .change },
    );
    try expectAllocationFailuresHandled(&conn, load.party, .{ party_id, .change });
    try expectAllocationFailuresHandled(&conn, load.partyMessage, .{party_id});
    try expectAllocationFailuresHandled(&conn, load.movingParty, .{ "Rivera", .change });
    try expectAllocationFailuresHandled(&conn, load.importCurrent, .{ &agreement_import, .change });
}

/// Calls `loader(conn, scratch, rest...)` with its first allocation failing, then its second,
/// and so on, until every allocation it makes is granted and it succeeds.
fn expectAllocationFailuresHandled(conn: *pg.Conn, comptime loader: anytype, rest: anytype) !void {
    var fail_index: usize = 0;
    while (fail_index < TestScratch.allocations_max) : (fail_index += 1) {
        shared_scratch.reset();
        shared_scratch.fail_index = fail_index;
        const args = .{ conn, shared_scratch.scratch() } ++ rest;
        // In a transaction, as a `.change` load runs. A request's error path would close the
        // connection after `error.OutOfMemory`; a rollback with no cause keeps it, unless the
        // loader left rows unread, which leaves it failed and the count below refused.
        try conn.begin();
        const loaded = @call(.auto, loader, args);
        connect.rollback(conn, null);
        if (loaded) |_| {
            try std.testing.expect(fail_index > 0);
            try std.testing.expectEqual(fail_index, shared_scratch.allocations_count);
            return;
        } else |err| try std.testing.expectEqual(error.OutOfMemory, err);
        // The failure left nothing half-read on the connection.
        try std.testing.expectEqual(1, try countRows(conn, "select count(*) from parties"));
    }
    return error.TestUnexpectedResult;
}

// Which loaders lock what. Each loader runs once with `.change`, and a second connection's
// `for share nowait` on each row it should hold fails; then once with `.read`, in a read-only
// transaction as a page load or report runs, and the same probes succeed.

const probe_rows_sql =
    \\insert into parties (label, round_id) values ('Rivera', 1);
    \\insert into guests (party_id, name, invited_by, invite_token, email)
    \\  values (1, 'Ana Rivera', 'bride', 'AAAAAAAAAAAAAAAAAAAAAA', 'ana@example.com');
    \\insert into guests (party_id, name, invited_by) values (1, 'Luis Rivera', 'bride');
    \\insert into login_codes (guest_id, code_hash, created_at, expires_at)
    \\  values (1, decode(repeat('00', 32), 'hex'), '2027-01-01', '2027-01-02'),
    \\    (1, decode(repeat('01', 32), 'hex'), '2027-01-01', '2027-01-02');
;

const Probe = union(enum) {
    /// A `for share nowait` query, refused while another transaction locks the row.
    row: []const u8,
    /// A transaction-level advisory lock's key.
    advisory: i64,
};

const ana_row: Probe = .{ .row = "select 1 from guests where id = 1 for share nowait" };
const luis_row: Probe = .{ .row = "select 1 from guests where id = 2 for share nowait" };
const party_row: Probe = .{ .row = "select 1 from parties where id = 1 for share nowait" };
const round_row: Probe = .{ .row = "select 1 from invite_rounds where id = 1 for share nowait" };
const newest_code_row: Probe = .{
    .row = "select 1 from login_codes where id = 2 for share nowait",
};

const Loader = struct {
    name: []const u8,
    run: *const fn (*pg.Conn, load.Intent) anyerror!void,
    probes: []const Probe,
};

const probe_email = "ana@example.com";

const probed_loaders = [_]Loader{
    .{ .name = "claimState", .run = probeClaim, .probes = &.{ana_row} },
    .{ .name = "requestState", .run = probeRequest, .probes = &.{ana_row} },
    .{ .name = "codeState", .run = probeCode, .probes = &.{ ana_row, newest_code_row } },
    .{ .name = "party", .run = probeParty, .probes = &.{ party_row, ana_row, luis_row } },
    .{ .name = "roundState", .run = probeRound, .probes = &.{round_row} },
    .{ .name = "movingParty", .run = probeMovingParty, .probes = &.{party_row} },
    .{ .name = "operatorGuest", .run = probeOperatorGuest, .probes = &.{luis_row} },
    .{ .name = "emailGuest", .run = probeEmailGuest, .probes = &.{ana_row} },
    .{ .name = "inviteGuest", .run = probeInviteGuest, .probes = &.{luis_row} },
    .{
        .name = "importCurrent",
        .run = probeImport,
        .probes = &.{ .{ .advisory = load.import_lock_key }, party_row },
    },
};

fn probeRequestValue() load.Request {
    const email = core.email_address.normalize(probe_email).address;
    return .{ .email = email, .ip = "203.0.113.1", .now = test_now };
}

fn probeClaim(conn: *pg.Conn, intent: load.Intent) !void {
    const invite_token = token.parseInviteToken("AAAAAAAAAAAAAAAAAAAAAA").?;
    const scratch = shared_scratch.scratch();
    const loaded = try load.claimState(conn, scratch, invite_token, probeRequestValue(), intent);
    try std.testing.expect(loaded.guest != null);
}

fn probeRequest(conn: *pg.Conn, intent: load.Intent) !void {
    const loaded = try load.requestState(conn, probeRequestValue(), intent);
    try std.testing.expect(loaded.guest != null);
}

fn probeCode(conn: *pg.Conn, intent: load.Intent) !void {
    const loaded = try load.codeState(conn, probeRequestValue().email, intent);
    try std.testing.expectEqual(2, @backingInt(loaded.newest_code.?.id));
}

fn probeParty(conn: *pg.Conn, intent: load.Intent) !void {
    const loaded = (try load.party(conn, shared_scratch.scratch(), party_id_1, intent)).?;
    try std.testing.expectEqual(2, loaded.members.len);
}

fn probeRound(conn: *pg.Conn, intent: load.Intent) !void {
    try std.testing.expect(try load.roundState(conn, "Round 1", intent) != null);
}

fn probeMovingParty(conn: *pg.Conn, intent: load.Intent) !void {
    const scratch = shared_scratch.scratch();
    try std.testing.expect(try load.movingParty(conn, scratch, "Rivera", intent) != null);
}

const luis_id: state.GuestId = @fromBackingInt(2);

fn probeOperatorGuest(conn: *pg.Conn, intent: load.Intent) !void {
    try std.testing.expect(try load.operatorGuest(conn, luis_id, intent) != null);
}

fn probeEmailGuest(conn: *pg.Conn, intent: load.Intent) !void {
    const email = probeRequestValue().email;
    try std.testing.expect(try load.emailGuest(conn, email, intent) != null);
}

fn probeInviteGuest(conn: *pg.Conn, intent: load.Intent) !void {
    try std.testing.expect(try load.inviteGuest(conn, luis_id, intent) != null);
}

fn probeImport(conn: *pg.Conn, intent: load.Intent) !void {
    const scratch = shared_scratch.scratch();
    const loaded = try load.importCurrent(conn, scratch, &agreement_import, intent);
    try std.testing.expectEqual(2, loaded.guests.len);
}

test "codeState takes the guest's last code created, even when the clock stepped back" {
    const test_db = try TestDb.create(.{ .migrated = true });
    defer test_db.destroy();
    var conn = try test_db.open();
    defer conn.deinit();
    _ = try conn.exec(open_round_sql, .{test_now.microseconds()});
    _ = try conn.exec(probe_rows_sql, .{});
    // A third code, created last and stamped before the other two.
    const stepped_back_sql =
        \\insert into login_codes (guest_id, code_hash, created_at, expires_at)
        \\values (1, decode(repeat('02', 32), 'hex'), '2026-12-31 23:59', '2027-01-02')
    ;
    _ = try conn.exec(stepped_back_sql, .{});
    const email = core.email_address.normalize(probe_email).address;
    const loaded = try load.codeState(&conn, email, .read);
    try std.testing.expectEqual(3, @backingInt(loaded.newest_code.?.id));
}

test "each loader locks what its decision depends on for .change, and nothing for .read" {
    const test_db = try TestDb.create(.{ .migrated = true });
    defer test_db.destroy();
    defer shared_scratch.reset();
    var conn = try test_db.open();
    defer conn.deinit();
    var prober = try test_db.open();
    defer prober.deinit();
    _ = try conn.exec(open_round_sql, .{test_now.microseconds()});
    _ = try conn.exec(probe_rows_sql, .{});

    for (probed_loaders) |loader| {
        errdefer std.debug.print("loader: {s}\n", .{loader.name});
        try conn.begin();
        try loader.run(&conn, .change);
        for (loader.probes) |probe| try expectProbe(&prober, probe, .held);
        connect.rollback(&conn, null);

        try conn.begin();
        _ = try conn.exec("set transaction read only", .{});
        try loader.run(&conn, .read);
        for (loader.probes) |probe| try expectProbe(&prober, probe, .free);
        connect.rollback(&conn, null);
    }
    // The older code is not the one a code decision uses, so it stays free.
    try conn.begin();
    try probeCode(&conn, .change);
    const sql = "select 1 from login_codes where id = 1 for share nowait";
    try expectProbe(&prober, .{ .row = sql }, .free);
    connect.rollback(&conn, null);
}

fn expectProbe(prober: *pg.Conn, probe: Probe, expected: enum { held, free }) !void {
    try prober.begin();
    // A held probe ends its transaction with the server error `nowait` raises.
    defer connect.rollback(prober, error.PG);
    switch (probe) {
        .row => |sql| switch (expected) {
            .free => try std.testing.expectEqual(1, (try prober.exec(sql, .{})).?),
            .held => {
                try std.testing.expectError(error.PG, prober.exec(sql, .{}));
                try std.testing.expectEqualStrings("55P03", prober.err.?.code);
            },
        },
        .advisory => |advisory_key| {
            const try_sql = "select pg_try_advisory_xact_lock($1)";
            var row = (try prober.row(try_sql, .{advisory_key})).?;
            defer row.deinit() catch |err| std.debug.print("row: {t}\n", .{err});
            try std.testing.expectEqual(expected == .free, try row.get(bool, 0));
        },
    }
}

// Socket timeouts.

/// `SO_RCVTIMEO` and `SO_SNDTIMEO` on `conn`'s socket, in milliseconds.
fn socketTimeoutsMs(conn: *pg.Conn) ![2]u64 {
    var result: [2]u64 = undefined;
    const names = [2]u32{ std.posix.SO.RCVTIMEO, std.posix.SO.SNDTIMEO };
    for (names, &result) |option, *ms| {
        var timeout: std.posix.timeval = undefined;
        var len: std.posix.socklen_t = @sizeOf(std.posix.timeval);
        const handle = conn._stream.stream.socket.handle;
        const level = std.posix.SOL.SOCKET;
        if (std.c.getsockopt(handle, level, option, &timeout, &len) != 0) return error.Getsockopt;
        try std.testing.expectEqual(@sizeOf(std.posix.timeval), len);
        const seconds: u64 = @intCast(timeout.sec);
        const microseconds: u64 = @intCast(timeout.usec);
        ms.* = seconds * std.time.ms_per_s + microseconds / std.time.us_per_ms;
    }
    return result;
}

fn openAs(test_db: *const TestDb, program: connect.Program) !pg.Conn {
    // Each program as the role it logs in as in production: `wedding-release` as the schema's
    // owner, the others as the app's.
    var options = if (program == .@"wedding-release") test_db.owner_options else test_db.options;
    options.program = program;
    options.auth.application_name = @tagName(program);
    options.auth.database = test_db.name();
    var refusal: connect.Refusal = undefined;
    return connect.open(std.testing.io, std.testing.allocator, options, &refusal) catch |err| {
        std.debug.print("open: {f}\n", .{&refusal});
        return err;
    };
}

/// The server's pool, on the test's database.
pub fn openServerPool(test_db: *const TestDb) !*pg.Pool {
    var server_options = test_db.options;
    server_options.program = .@"wedding-server";
    server_options.auth.database = test_db.name();
    return connect.openPool(std.testing.io, std.testing.allocator, server_options);
}

test "TLS connections get their program's socket timeouts, and a plain one gets none" {
    const test_db = try TestDb.create(.{ .migrated = false });
    defer test_db.destroy();
    try std.testing.expect(test_db.options.connect.tls != .off);

    const expected = [_]struct { program: connect.Program, ms: u64 }{
        .{ .program = .@"wedding-server", .ms = limits.database_socket_timeout_ms_max },
        .{ .program = .@"wedding-release", .ms = limits.database_command_socket_timeout_ms_max },
        .{ .program = .wedding, .ms = limits.database_command_socket_timeout_ms_max },
    };
    for (expected) |case| {
        var conn = try openAs(test_db, case.program);
        defer conn.deinit();
        try std.testing.expectEqual([2]u64{ case.ms, case.ms }, try socketTimeoutsMs(&conn));
    }

    const pool = try openServerPool(test_db);
    defer pool.deinit();
    const pooled = try connect.acquire(pool);
    defer pool.release(pooled);
    const server_ms = limits.database_socket_timeout_ms_max;
    try std.testing.expectEqual([2]u64{ server_ms, server_ms }, try socketTimeoutsMs(pooled));

    // A plain TCP connection to the same server, before any login.
    var plain_options = test_db.options.connect;
    plain_options.tls = .off;
    var plain = try pg.Conn.open(std.testing.io, std.testing.allocator, plain_options);
    defer plain.deinit();
    try std.testing.expectEqual(.none, try connect.setSocketTimeouts(&plain, .@"wedding-server"));
    try std.testing.expectEqual([2]u64{ 0, 0 }, try socketTimeoutsMs(&plain));
}

test "a server connection whose read outlasts its socket timeout fails, and is not reused" {
    const test_db = try TestDb.create(.{ .migrated = false });
    defer test_db.destroy();
    var conn = try openAs(test_db, .@"wedding-server");
    defer conn.deinit();
    // Without the statement timeout, only the socket's ends the wait, as when the server stops.
    _ = try conn.exec("set statement_timeout = 0", .{});
    const timeout_ms = limits.database_socket_timeout_ms_max;
    const sleep_sql = std.fmt.comptimePrint("select pg_sleep({d})", .{timeout_ms / 1000 + 3});

    const started = std.Io.Clock.awake.now(std.testing.io);
    try std.testing.expectError(error.SSLReadFailed, conn.exec(sleep_sql, .{}));
    const waited = started.durationTo(std.Io.Clock.awake.now(std.testing.io));
    const waited_ms = waited.toMilliseconds();
    try std.testing.expect(waited_ms >= timeout_ms);
    try std.testing.expect(waited_ms < timeout_ms + 2 * std.time.ms_per_s);
    // `Pool.release` closes a connection in any state but idle.
    try std.testing.expect(conn._state != .idle);
}

fn expectSetting(conn: *pg.Conn, comptime name: []const u8, expected: []const u8) !void {
    var row = (try conn.row("show " ++ name, .{})).?;
    defer row.deinit() catch |err| std.debug.print("row: {t}\n", .{err});
    try std.testing.expectEqualStrings(expected, try row.get([]const u8, 0));
}

test "a server session ends slow statements, lock waits and idle transactions, a command's none" {
    const test_db = try TestDb.create(.{ .migrated = false });
    defer test_db.destroy();
    const print = std.fmt.comptimePrint;
    var server = try openAs(test_db, .@"wedding-server");
    defer server.deinit();
    const statement = print("{d}s", .{limits.database_statement_timeout_ms_max / 1000});
    const lock = print("{d}s", .{limits.database_lock_timeout_ms_max / 1000});
    const idle = print("{d}s", .{limits.database_idle_in_transaction_ms_max / 1000});
    try expectSetting(&server, "statement_timeout", statement);
    try expectSetting(&server, "lock_timeout", lock);
    try expectSetting(&server, "idle_in_transaction_session_timeout", idle);
    for ([_]connect.Program{ .@"wedding-release", .wedding }) |program| {
        var command = try openAs(test_db, program);
        defer command.deinit();
        try expectSetting(&command, "statement_timeout", "0");
        try expectSetting(&command, "lock_timeout", "0");
        try expectSetting(&command, "idle_in_transaction_session_timeout", "0");
    }
}

/// What Postgres shows for the settings that end a session whose client vanished.
fn expectVanishedClientBound(conn: *pg.Conn) !void {
    const print = std.fmt.comptimePrint;
    try expectSetting(conn, "tcp_keepalives_idle", print("{d}", .{
        limits.database_keepalive_idle_seconds,
    }));
    try expectSetting(conn, "tcp_keepalives_interval", print("{d}", .{
        limits.database_keepalive_interval_seconds,
    }));
    try expectSetting(conn, "tcp_keepalives_count", print("{d}", .{
        limits.database_keepalive_probes_max,
    }));
    // macOS has no `TCP_USER_TIMEOUT`: Postgres there accepts the setting, logs that the socket
    // option is not supported, and shows 0, so a Mac's development cluster lacks that part of
    // the bound. The cluster these tests reach runs on the machine running them.
    const user_timeout_ms = switch (builtin.os.tag) {
        .macos => 0,
        else => limits.database_vanished_client_ms_max,
    };
    try expectSetting(conn, "tcp_user_timeout", print("{d}", .{user_timeout_ms}));
    try expectSetting(conn, "client_connection_check_interval", print("{d}s", .{
        limits.database_connection_check_ms / std.time.ms_per_s,
    }));
}

test "every program's session over TCP ends within a minute once its client has vanished" {
    comptime assert(limits.database_connection_check_ms % std.time.ms_per_s == 0);
    const test_db = try TestDb.create(.{ .migrated = false });
    defer test_db.destroy();
    for ([_]connect.Program{ .@"wedding-server", .@"wedding-release", .wedding }) |program| {
        var conn = try openAs(test_db, program);
        defer conn.deinit();
        try expectVanishedClientBound(&conn);
    }
    // Every connection of the pool, the first one opened at start and those opened later.
    const pool = try openServerPool(test_db);
    defer pool.deinit();
    var pooled: [2]*pg.Conn = undefined;
    for (&pooled, 0..) |*conn, taken| {
        errdefer for (pooled[0..taken]) |earlier| pool.release(earlier);
        conn.* = try connect.acquire(pool);
    }
    defer for (pooled) |conn| pool.release(conn);
    for (pooled) |conn| try expectVanishedClientBound(conn);
}

test "the server's pool refuses an acquire after the acquire timeout when every connection is out" {
    const test_db = try TestDb.create(.{ .migrated = false });
    defer test_db.destroy();
    const pool = try openServerPool(test_db);
    defer pool.deinit();
    var taken: [limits.database_connections_max]*pg.Conn = undefined;
    var taken_count: usize = 0;
    defer for (taken[0..taken_count]) |conn| pool.release(conn);
    for (&taken) |*conn| {
        conn.* = try connect.acquire(pool);
        taken_count += 1;
    }
    const started = std.Io.Clock.awake.now(std.testing.io);
    try std.testing.expectError(error.Timeout, connect.acquire(pool));
    const waited = started.durationTo(std.Io.Clock.awake.now(std.testing.io)).toMilliseconds();
    try std.testing.expect(waited >= limits.database_acquire_timeout_ms_max);
    try std.testing.expect(waited < limits.database_acquire_timeout_ms_max + std.time.ms_per_s);
}

/// A handler's transaction whose one statement outlasts the socket timeout, on a pooled
/// connection, and its error path.
fn timeOutInTransaction(conn: *pg.Conn) !void {
    try connect.transaction(conn, sleepPastSocketTimeout, .{conn});
}

fn sleepPastSocketTimeout(conn: *pg.Conn) !void {
    // Without the statement timeout, only the socket's ends the wait, as when the server stops.
    _ = try conn.exec("set statement_timeout = 0", .{});
    const sleep_seconds = limits.database_socket_timeout_ms_max / 1000 + 2;
    _ = try conn.exec(std.fmt.comptimePrint("select pg_sleep({d})", .{sleep_seconds}), .{});
}

fn backendPid(conn: *pg.Conn) !i32 {
    var row = (try conn.row("select pg_backend_pid()", .{})).?;
    defer row.deinit() catch |err| std.debug.print("row: {t}\n", .{err});
    return row.get(i32, 0);
}

/// A statement that outlasts the socket timeout outside a transaction, and its error path.
fn timeOutAlone(conn: *pg.Conn) !void {
    sleepPastSocketTimeout(conn) catch |err| {
        connect.rollback(conn, err);
        return err;
    };
}

/// A first row larger than Postgres's 8 kB send buffer, then a second that outlasts the socket
/// timeout. Postgres sends the first 8 kB and holds the rest until the second row is ready,
/// so pg.zig's read stops partway into the first message, in `Conn.peekForError`, which leaves
/// the connection idle or in its transaction instead of failed. Outbox rows hold email bodies
/// this large.
const stalled_first_row_sql = std.fmt.comptimePrint(
    \\select case when n = 1 then repeat('x', 12000) else pg_sleep({d})::text end
    \\from generate_series(1, 2) n
, .{limits.database_socket_timeout_ms_max / 1000 + 2});

fn stallFirstRow(conn: *pg.Conn) !void {
    // Without the statement timeout, only the socket's ends the wait, as when the server stops.
    _ = try conn.exec("set statement_timeout = 0", .{});
    var result = try conn.query(stalled_first_row_sql, .{});
    defer connect.finish(result);
    while (try result.next()) |_| {}
}

fn stallInTransaction(conn: *pg.Conn) !void {
    try connect.transaction(conn, stallFirstRow, .{conn});
}

fn stallAlone(conn: *pg.Conn) !void {
    stallFirstRow(conn) catch |err| {
        connect.rollback(conn, err);
        return err;
    };
}

fn selectOne(conn: *pg.Conn) !void {
    _ = try conn.exec("select 1", .{});
}

/// `conn` answers a query for five rows with those five rows.
fn expectAnswers(conn: *pg.Conn) !void {
    var result = try conn.query("select n from generate_series(1, 5) n", .{});
    defer connect.finish(result);
    for (1..6) |n| {
        const row = (try result.next()).?;
        try std.testing.expectEqual(@as(i32, @intCast(n)), try row.get(i32, 0));
    }
    try std.testing.expectEqual(null, try result.next());
}

test "a pooled connection that timed out is closed after its error path, and the next is another" {
    const test_db = try TestDb.create(.{ .migrated = false });
    defer test_db.destroy();
    const pool = try openServerPool(test_db);
    defer pool.deinit();

    // A rollback sent after a timeout reads the late answer as its own: in a transaction it
    // waits a second socket timeout for it; outside one it leaves the connection idle and out
    // of step, and the pool hands it out again. A transaction begun on it erases its mark.
    const paths = [_]*const fn (*pg.Conn) anyerror!void{
        timeOutInTransaction,
        timeOutAlone,
        stallInTransaction,
        stallAlone,
    };
    for (paths) |path| {
        const first = try connect.acquire(pool);
        const first_pid = try backendPid(first);
        const started = std.Io.Clock.awake.now(std.testing.io);
        try std.testing.expectError(error.SSLReadFailed, path(first));
        const now = std.Io.Clock.awake.now(std.testing.io);
        const waited = started.durationTo(now).toMilliseconds();
        const again = connect.transaction(first, selectOne, .{first});
        try std.testing.expectError(error.ConnectionNotIdle, again);
        pool.release(first);

        const next = try connect.acquire(pool);
        defer pool.release(next);
        try std.testing.expect(try backendPid(next) != first_pid);
        try expectAnswers(next);
        // One wait for the statement, and none for a rollback.
        try std.testing.expect(waited < limits.database_socket_timeout_ms_max + std.time.ms_per_s);
    }
}

test "a lock lasts only inside a transaction, so a .change load asserts it is in one" {
    const test_db = try TestDb.create(.{ .migrated = true });
    defer test_db.destroy();
    var conn = try test_db.open();
    defer conn.deinit();
    var prober = try test_db.open();
    defer prober.deinit();
    _ = try conn.exec(open_round_sql, .{test_now.microseconds()});
    _ = try conn.exec(one_place_left_sql, .{});
    // Outside a transaction a lock ends with its statement, so it would protect nothing.
    try std.testing.expect(!load.holdsLocks(&conn));
    _ = try conn.exec("select 1 from parties where id = 1 for no key update", .{});
    try expectProbe(&prober, party_row, .free);

    try conn.begin();
    try std.testing.expect(load.holdsLocks(&conn));
    _ = try load.operatorGuest(&conn, ana_id, .change);
    try expectProbe(&prober, ana_row, .held);
    // A failed transaction holds its locks and can take no more.
    try std.testing.expectError(error.PG, conn.exec("select 1 / 0", .{}));
    try std.testing.expect(!load.holdsLocks(&conn));
    connect.rollback(&conn, error.PG);
    try std.testing.expect(!load.holdsLocks(&conn));
}

// How a transaction ends when its body or its commit fails.

const inserted_party_sql = "insert into parties (label, round_id) values ('Inserted', 1)";
const party_id_2: state.PartyId = @fromBackingInt(2);

const failing_setup_sql = std.fmt.comptimePrint(
    \\insert into parties (label, round_id) values ('Many', 1);
    \\insert into guests (party_id, name, invited_by)
    \\  select 2, 'Guest ' || n, 'groom' from generate_series(1, {d}) n;
    \\create table deferred_ids (id integer unique deferrable initially deferred);
    \\grant select, insert on deferred_ids to {s};
, .{ limits.party_guests_max + 1, migrate.app_role });

fn failOwn(conn: *pg.Conn) !void {
    _ = try conn.exec(inserted_party_sql, .{});
    return error.TestBodyFailed;
}

fn failServer(conn: *pg.Conn) !void {
    _ = try conn.exec(inserted_party_sql, .{});
    _ = try conn.exec("select 1 / 0", .{});
}

fn failCommit(conn: *pg.Conn) !void {
    _ = try conn.exec(inserted_party_sql, .{});
    // Checked when the transaction commits.
    _ = try conn.exec("insert into deferred_ids values (1), (1)", .{});
}

fn failLockWait(conn: *pg.Conn) !void {
    _ = try conn.exec(inserted_party_sql, .{});
    _ = try load.party(conn, shared_scratch.scratch(), party_id_1, .change);
}

fn failPartway(conn: *pg.Conn) !void {
    _ = try conn.exec(inserted_party_sql, .{});
    _ = try load.party(conn, shared_scratch.scratch(), party_id_2, .change);
}

const FailingCase = struct {
    name: []const u8,
    body: fn (*pg.Conn) anyerror!void,
    err: anyerror,
    /// Whether another connection holds party 1's row while the body runs.
    held: bool = false,
    /// Whether the pool keeps the connection: it does after a server error or a stored row core
    /// refuses, which leave the connection in step, and closes it after any other.
    kept: bool,
};

const failing_cases = [_]FailingCase{
    .{ .name = "own error", .body = failOwn, .err = error.TestBodyFailed, .kept = false },
    .{ .name = "server error", .body = failServer, .err = error.PG, .kept = true },
    .{ .name = "refused commit", .body = failCommit, .err = error.PG, .kept = true },
    .{ .name = "lock timeout", .body = failLockWait, .err = error.PG, .held = true, .kept = true },
    .{ .name = "stored row", .body = failPartway, .err = error.StoredRowInvalid, .kept = true },
};

/// Locks every party and guest, waiting up to two seconds: the backend of a connection the
/// pool closed may take a moment to end and free its locks.
fn lockEverything(conn: *pg.Conn) !void {
    _ = try conn.exec("set local lock_timeout = '2s'", .{});
    _ = try conn.exec("select 1 from parties for update", .{});
    _ = try conn.exec("select 1 from guests for update", .{});
}

test "a transaction whose body or commit fails ends, frees its locks, and the pool still answers" {
    const test_db = try TestDb.create(.{ .migrated = true });
    defer test_db.destroy();
    defer shared_scratch.reset();
    var setup = try test_db.openOwner();
    defer setup.deinit();
    _ = try setup.exec(open_round_sql, .{test_now.microseconds()});
    _ = try setup.exec(one_place_left_sql, .{});
    _ = try setup.exec(failing_setup_sql, .{});
    var holder = try test_db.open();
    defer holder.deinit();
    const pool = try openServerPool(test_db);
    defer pool.deinit();

    inline for (failing_cases) |case| {
        errdefer std.debug.print("case: {s}\n", .{case.name});
        shared_scratch.reset();
        if (case.held) {
            try holder.begin();
            _ = try holder.exec("select 1 from parties where id = 1 for update", .{});
        }
        const conn = try connect.acquire(pool);
        const pid = try backendPid(conn);
        try std.testing.expectError(case.err, connect.transaction(conn, case.body, .{conn}));
        pool.release(conn);
        if (case.held) connect.rollback(&holder, null);

        try connect.transaction(&setup, lockEverything, .{&setup});
        const inserted_sql = "select count(*) from parties where label = 'Inserted'";
        try std.testing.expectEqual(0, try countRows(&setup, inserted_sql));
        const next = try connect.acquire(pool);
        defer pool.release(next);
        try std.testing.expectEqual(case.kept, try backendPid(next) == pid);
        try expectAnswers(next);
    }
}

test "a session the server ends mid-transaction is marked failed, and rollback sends nothing" {
    const test_db = try TestDb.create(.{ .migrated = true });
    defer test_db.destroy();
    var conn = try test_db.open();
    defer conn.deinit();
    var admin = try test_db.open();
    defer admin.deinit();
    try conn.begin();
    var pid_row = (try conn.row("select pg_backend_pid()", .{})).?;
    const pid = try pid_row.get(i32, 0);
    try pid_row.deinit();
    _ = try admin.exec("select pg_terminate_backend($1, 5000)", .{pid});
    const failed = conn.exec("select 1", .{});
    try std.testing.expectError(error.PG, failed);
    try std.testing.expectEqualStrings("FATAL", conn.err.?.severity2.?);
    // A rollback written to the closed socket would fail, and log a line that fails the test.
    connect.rollback(&conn, error.PG);
    try std.testing.expect(!connect.usable(&conn));
}

// Stored rows core refuses. A database client can store what the constraints allow and core
// does not; the loader that meets it returns `error.StoredRowInvalid`, records the row, and
// leaves the connection usable.

const stored_rows_sql =
    \\insert into parties (label, round_id, message) values ('Okafor', 1, 'See you');
    \\insert into guests (party_id, name, invited_by, invite_sent_at)
    \\  values (2, 'Sam Okafor', 'groom', '2027-01-01');
    \\insert into login_codes (guest_id, code_hash, created_at, expires_at)
    \\  values (1, decode(repeat('ab', 32), 'hex'), '2027-01-01', '2027-01-01 00:10');
    \\insert into email_outbox (kind, to_email, subject, body_text, body_html, created_at)
    \\  values ('login_code', 'ana@example.com', 's', 't', 'h', '2027-01-01');
    \\update guests set invite_token = 'AAAAAAAAAAAAAAAAAAAAAA' where id = 1;
;
const stored_session_sql =
    \\insert into sessions (guest_id, token_hash, verified, created_at, last_seen_at, expires_at)
    \\values (1, $1, true, '2027-01-01', '2027-01-01', '2027-02-01')
;
const stored_session_random: [token.session_token_random_bytes]u8 = @splat(7);
const stored_session_token = token.sessionToken(&stored_session_random);

/// A loader of each kind the cases reach: every loader that checks a value.
const StoredLoader = enum {
    claim_guest,
    request_state,
    code,
    session,
    party,
    party_message,
    round_state,
    moving_party,
    invite_guest,
    import,
    outbox_batch,
    outbox_email,
    retry_row,
    round_counts,
    guest_rows,
    unclaimed,
    recipient,
    outbox_rows,
    mates,
    party_labels,
    round_names,
    first_session,
};

const stored_invite_token = "AAAAAAAAAAAAAAAAAAAAAA";
const sam_id: state.GuestId = @fromBackingInt(3);

fn loadStored(conn: *pg.Conn, loader: StoredLoader) !void {
    const scratch = shared_scratch.scratch();
    const ana_email = core.email_address.normalize("ana@example.com").address;
    switch (loader) {
        .claim_guest => {
            const invite_token = token.parseInviteToken(stored_invite_token).?;
            _ = try load.claimGuest(conn, scratch, invite_token, .change);
        },
        .request_state => {
            const ip = "203.0.113.1";
            const request: load.Request = .{ .email = ana_email, .ip = ip, .now = test_now };
            _ = try load.requestState(conn, request, .change);
        },
        .code => _ = try load.codeState(conn, ana_email, .change),
        .session => _ = try load.session(conn, stored_session_token),
        .party => _ = try load.party(conn, scratch, party_id_1, .change),
        .party_message => _ = try load.partyMessage(conn, scratch, @fromBackingInt(2)),
        .round_state => _ = try load.roundState(conn, "Round 1", .change),
        .moving_party => _ = try load.movingParty(conn, scratch, "Okafor", .change),
        .invite_guest => _ = try load.inviteGuest(conn, sam_id, .change),
        .import => {
            const buffers = try std.testing.allocator.create(load.ImportBuffers);
            defer std.testing.allocator.destroy(buffers);
            _ = try load.importCurrent(conn, scratch, buffers, .change);
        },
        .outbox_batch => {
            const buffers = try std.testing.allocator.create(load.OutboxBuffers);
            defer std.testing.allocator.destroy(buffers);
            const batch = try load.outboxBatch(conn, buffers, test_now, &.{});
            // The batch sets a refused row aside instead of failing; the case checks the row and
            // column it names as any other loader's.
            if (batch.refused.len > 0) return db_check.invalid(.{
                .table = "email_outbox",
                .id = @backingInt(batch.refused[0].id),
                .column = batch.refused[0].column,
            });
        },
        .outbox_email => {
            const buffers = try std.testing.allocator.create(load.EmailBuffers);
            defer std.testing.allocator.destroy(buffers);
            _ = try load.outboxEmail(conn, @fromBackingInt(1), buffers);
        },
        .retry_row => _ = try load.retryRow(conn, @fromBackingInt(1), .change),
        else => try loadStoredReport(conn, loader),
    }
}

fn loadStoredReport(conn: *pg.Conn, loader: StoredLoader) !void {
    switch (loader) {
        .round_counts => try readAll(try reports_module.roundCounts(conn)),
        .guest_rows => try readAll(try reports_module.guestRows(conn, null)),
        .unclaimed => try readAll(try reports_module.unclaimedRows(conn)),
        .recipient => {
            var name_buffer: [limits.name_bytes_max]u8 = undefined;
            _ = try reports_module.recipient(conn, sam_id, &name_buffer);
        },
        .outbox_rows => try readAll(try reports_module.unsentRows(conn)),
        .mates => try readAll(try reports_module.mateRows(conn, ana_id)),
        .party_labels => try readAll(try reports_module.labels(conn, .party)),
        .round_names => try readAll(try reports_module.labels(conn, .round)),
        .first_session => _ = try reports_module.firstSession(conn, ana_id),
        else => unreachable, // `loadStored` handles every other loader.
    }
}

/// Reads every row of `rows`, and ends its query.
fn readAll(rows: anytype) !void {
    var all = rows;
    defer all.deinit();
    while (try all.next()) |_| {}
}

const StoredCase = struct {
    /// The check the case reaches: its file, its loader, and the column or rule. Cases that
    /// reach one check through two loaders share it.
    site: []const u8,
    /// What a database client set, which the case's transaction rolls back.
    sql: []const u8,
    loader: StoredLoader,
    invalid: db_check.Invalid,
};

fn stored(
    site: []const u8,
    sql: []const u8,
    loader: StoredLoader,
    invalid: db_check.Invalid,
) StoredCase {
    return .{ .site = site, .sql = sql, .loader = loader, .invalid = invalid };
}

fn guestRow(id: i64, column: []const u8) db_check.Invalid {
    return .{ .table = "guests", .id = id, .column = column };
}

fn partyRow(id: i64, column: []const u8) db_check.Invalid {
    return .{ .table = "parties", .id = id, .column = column };
}

fn round1(column: []const u8) db_check.Invalid {
    return .{ .table = "invite_rounds", .id = 1, .column = column };
}

fn rule(table: []const u8, id: i64, column: []const u8) db_check.Invalid {
    return .{ .table = table, .id = id, .column = column, .kind = .rule };
}

const bad_name = "update guests set name = ' Ana Rivera' where id = 1";
const bad_sam = "update guests set name = ' Sam Okafor' where id = 3";
const bad_luis = "update guests set name = ' Luis Rivera' where id = 2";
const bad_email = "update guests set email = 'ana@example.com ' where id = 1";
const bad_opens = "update invite_rounds set opens_at = 'infinity'";
const bad_round_name = "update invite_rounds set name = 'Round 1 '";
const bad_label = "update parties set label = 'Rivera ' where id = 1";
const bad_okafor = "update parties set label = 'Okafor ' where id = 2";
const bad_message = "update parties set message = 'Hi' || chr(7) where id = 2";
const luis_verified = "update guests set email_verified_at = '2027-01-01' where id = 2";
// `update guests set email = null` by hand, in place of `wedding unlink-email`.
const ana_cleared_by_hand =
    "update guests set email = null, email_verified_at = '2027-01-01' where id = 1";
const listed_17 = "insert into guests (party_id, name, invited_by) " ++
    "select 1, 'Guest ' || n, 'bride' from generate_series(1, 15) n";
const guests_25 = "insert into guests (party_id, name, invited_by) " ++
    "select 1, 'Guest ' || n, 'bride' from generate_series(1, 23) n";
const plus_ones_9 = "insert into guests (party_id, name, is_plus_one, rsvp) " ++
    "select 1, 'Plus ' || n, true, 'yes' from generate_series(1, 9) n";
const names_match = "update guests set name = 'ana rivera' where id = 2";
const matching_names = rule("guests", 2, "name matches a party-mate's");
const before_opening = "update invite_rounds set rsvp_closes_at = '2026-12-01'";
// The first instant whose time in the event's zone is before `time.timestamp_min`.
const before_event_range = "'2000-01-01 03:59:59.999999'";

/// One case for every check in `load.zig`, in the order the file makes them.
const load_cases = [_]StoredCase{
    stored("load claimGuest name", bad_name, .claim_guest, guestRow(1, "name")),
    stored("load claimGuest round", bad_opens, .claim_guest, round1("opens_at")),
    .{
        .site = "load claimGuest verified without email",
        .sql = ana_cleared_by_hand,
        .loader = .claim_guest,
        .invalid = rule("guests", 1, "email_verified_at without email"),
    },
    .{
        .site = "load requestState round",
        .sql = "update invite_rounds set rsvp_closes_at = 'infinity'",
        .loader = .request_state,
        .invalid = round1("rsvp_closes_at"),
    },
    .{
        .site = "load codeState round",
        .sql = "update invite_rounds set opens_at = '-infinity'",
        .loader = .code,
        .invalid = round1("opens_at"),
    },
    .{
        .site = "load codeState code_hash",
        .sql = "update login_codes set code_hash = '\\x01'",
        .loader = .code,
        .invalid = .{ .table = "login_codes", .id = 1, .column = "code_hash" },
    },
    .{
        .site = "load codeState attempts",
        .sql = "update login_codes set attempts = -1",
        .loader = .code,
        .invalid = .{ .table = "login_codes", .id = 1, .column = "attempts" },
    },
    .{
        .site = "load codeState expires_at",
        .sql = "update login_codes set expires_at = '-infinity'",
        .loader = .code,
        .invalid = .{ .table = "login_codes", .id = 1, .column = "expires_at" },
    },
    .{
        .site = "load session expires_at",
        .sql = "update sessions set expires_at = 'infinity'",
        .loader = .session,
        .invalid = .{ .table = "sessions", .id = 1, .column = "expires_at" },
    },
    .{
        .site = "load session last_seen_at",
        .sql = "update sessions set last_seen_at = " ++ before_event_range,
        .loader = .session,
        .invalid = .{ .table = "sessions", .id = 1, .column = "last_seen_at" },
    },
    .{
        .site = "load session round",
        .sql = before_opening,
        .loader = .session,
        .invalid = rule("invite_rounds", 1, "rsvp_closes_at before opens_at"),
    },
    stored("load party round", bad_opens, .party, round1("opens_at")),
    .{
        .site = "load party more guests",
        .sql = guests_25,
        .loader = .party,
        .invalid = rule("parties", 1, "more guests than a party holds"),
    },
    .{
        .site = "load checkMembers more guests",
        .sql = guests_25,
        .loader = .import,
        .invalid = rule("parties", 1, "more guests than a party holds"),
    },
    .{
        .site = "load checkMembers more plus-ones",
        .sql = plus_ones_9,
        .loader = .party,
        .invalid = rule("parties", 1, "more plus-ones than a party holds"),
    },
    .{
        .site = "load checkMembers more listed",
        .sql = listed_17,
        .loader = .party,
        .invalid = rule("parties", 1, "more listed guests than a party holds"),
    },
    .{
        .site = "load checkMembers names",
        .sql = names_match,
        .loader = .party,
        .invalid = rule("guests", 2, "name matches a party-mate's"),
    },
    .{
        .site = "load partyMessage message",
        .sql = "update parties set message = repeat('a', 5000) where id = 2",
        .loader = .party_message,
        .invalid = partyRow(2, "message"),
    },
    stored("load member name", bad_name, .party, guestRow(1, "name")),
    stored("load member email", bad_email, .party, guestRow(1, "email")),
    .{
        .site = "load member verified without email",
        .sql = luis_verified,
        .loader = .party,
        .invalid = rule("guests", 2, "email_verified_at without email"),
    },
    stored("load roundState round", bad_opens, .round_state, round1("opens_at")),
    .{
        .site = "load movingParty round name",
        .sql = "update invite_rounds set name = repeat('r', 300)",
        .loader = .moving_party,
        .invalid = round1("name"),
    },
    stored("load inviteGuest round", bad_opens, .invite_guest, round1("opens_at")),
    stored("load importRounds name", bad_round_name, .import, round1("name")),
    stored("load importRounds round", bad_opens, .import, round1("opens_at")),
    stored("load importParties label", bad_label, .import, partyRow(1, "label")),
    stored("load importParties message", bad_message, .import, partyRow(2, "message")),
    stored("load importGuests name", bad_name, .import, guestRow(1, "name")),
    .{
        .site = "load importGuests invite_sent_at",
        .sql = "update guests set invite_sent_at = 'infinity' where id = 3",
        .loader = .import,
        .invalid = guestRow(3, "invite_sent_at"),
    },
    stored("load importGuests email", bad_email, .import, guestRow(1, "email")),
    .{
        .site = "load importGuests email_verified_at",
        .sql = "update guests set email_verified_at = " ++ before_event_range ++ " where id = 1",
        .loader = .import,
        .invalid = guestRow(1, "email_verified_at"),
    },
    .{
        .site = "load importGuests verified without email",
        .sql = luis_verified,
        .loader = .import,
        .invalid = rule("guests", 2, "email_verified_at without email"),
    },
    .{
        .site = "load outboxRows attempts",
        .sql = "update email_outbox set attempts = -1",
        .loader = .outbox_batch,
        .invalid = .{ .table = "email_outbox", .id = 1, .column = "attempts" },
    },
    .{
        .site = "load outboxRows created_at",
        .sql = "update email_outbox set created_at = 'infinity'",
        .loader = .outbox_batch,
        .invalid = .{ .table = "email_outbox", .id = 1, .column = "created_at" },
    },
    outboxText("to_email", "update email_outbox set to_email = ' ana@example.com'"),
    // A line break in a subject would start a header in the email Resend builds.
    outboxText("subject", "update email_outbox set subject = 's' || chr(10) || 'Bcc: x@y.co'"),
    outboxText("body_text", "update email_outbox set body_text = 't' || chr(1)"),
    outboxText("body_html", "update email_outbox set body_html = repeat('h', 8193)"),
    outboxText("created_at", "update email_outbox set created_at = 'infinity'"),
    retryText("attempts", "update email_outbox set attempts = 6"),
    retryText("last_error", "update email_outbox set last_error = 'x' || chr(27) || '[2J'"),
    retryText("to_email", "update email_outbox set to_email = ' ana@example.com'"),
    retryText("subject", "update email_outbox set subject = 's' || chr(10) || 'Bcc: x@y.co'"),
    retryText("body_text", "update email_outbox set body_text = 't' || chr(1)"),
    retryText("body_html", "update email_outbox set body_html = repeat('h', 8193)"),
};

/// One case for every check in `reports.zig`, in the order the file makes them.
const reports_cases = [_]StoredCase{
    stored("reports roundCounts name", bad_round_name, .round_counts, round1("name")),
    stored("reports roundCounts round", bad_opens, .round_counts, round1("opens_at")),
    stored("reports guestRows round name", bad_round_name, .guest_rows, round1("name")),
    stored("reports guestRows label", bad_label, .guest_rows, partyRow(1, "label")),
    stored("reports guestRows message", bad_message, .guest_rows, partyRow(2, "message")),
    stored("reports guestRows name", bad_name, .guest_rows, guestRow(1, "name")),
    stored("reports guestRows email", bad_email, .guest_rows, guestRow(1, "email")),
    .{
        .site = "reports guestRows email_verified_at",
        .sql = "update guests set email_verified_at = '-infinity' where id = 1",
        .loader = .guest_rows,
        .invalid = guestRow(1, "email_verified_at"),
    },
    .{
        .site = "reports guestRows invite_sent_at",
        .sql = "update guests set invite_sent_at = 'infinity' where id = 3",
        .loader = .guest_rows,
        .invalid = guestRow(3, "invite_sent_at"),
    },
    .{
        .site = "reports guestRows verified without email",
        .sql = luis_verified,
        .loader = .guest_rows,
        .invalid = rule("guests", 2, "email_verified_at without email"),
    },
    stored("reports unclaimed round name", bad_round_name, .unclaimed, round1("name")),
    stored("reports unclaimed label", bad_okafor, .unclaimed, partyRow(2, "label")),
    stored("reports unclaimed name", bad_sam, .unclaimed, guestRow(3, "name")),
    stored("reports unclaimed round", bad_opens, .unclaimed, round1("opens_at")),
    stored("reports labels label", bad_okafor, .party_labels, partyRow(2, "label")),
    stored("reports recipient name", bad_sam, .recipient, guestRow(3, "name")),
    .{
        .site = "reports outbox attempts",
        .sql = "update email_outbox set attempts = -1",
        .loader = .outbox_rows,
        .invalid = .{ .table = "email_outbox", .id = 1, .column = "attempts" },
    },
    .{
        .site = "reports outbox created_at",
        .sql = "update email_outbox set created_at = " ++ before_event_range,
        .loader = .outbox_rows,
        .invalid = .{ .table = "email_outbox", .id = 1, .column = "created_at" },
    },
    .{
        .site = "reports outbox to_email",
        .sql = "update email_outbox set to_email = 'ana'",
        .loader = .outbox_rows,
        .invalid = .{ .table = "email_outbox", .id = 1, .column = "to_email" },
    },
    .{
        .site = "reports outbox last_error",
        .sql = "update email_outbox set last_error = 'e' || chr(27) || '[2J'",
        .loader = .outbox_rows,
        .invalid = .{ .table = "email_outbox", .id = 1, .column = "last_error" },
    },
    .{
        .site = "reports mates more listed",
        .sql = listed_17,
        .loader = .mates,
        .invalid = rule("parties", 1, "more listed guests than a party holds"),
    },
    .{
        .site = "reports mates email",
        .sql = "update guests set email = 'luis@example.com ' where id = 2",
        .loader = .mates,
        .invalid = guestRow(2, "email"),
    },
    .{
        .site = "reports mates email_verified_at",
        .sql = "update guests set email_verified_at = 'infinity' where id = 2",
        .loader = .mates,
        .invalid = guestRow(2, "email_verified_at"),
    },
    .{
        .site = "reports mates verified without email",
        .sql = luis_verified,
        .loader = .mates,
        .invalid = rule("guests", 2, "email_verified_at without email"),
    },
    stored("reports mates name", bad_luis, .mates, guestRow(2, "name")),
    .{
        .site = "reports firstSession created_at",
        .sql = "update sessions set created_at = 'infinity'",
        .loader = .first_session,
        .invalid = .{ .table = "sessions", .id = 1, .column = "created_at" },
    },
};

/// More values for checks a case above reaches, and checks every loader shares.
const more_cases = [_]StoredCase{
    .{
        .site = "load member name",
        .sql = "update guests set name = 'Ana' || chr(1) where id = 1",
        .loader = .party,
        .invalid = guestRow(1, "name"),
    },
    .{
        .site = "load member name",
        .sql = "update guests set name = repeat('a', 300) where id = 1",
        .loader = .party,
        .invalid = guestRow(1, "name"),
    },
    .{
        .site = "load member email",
        .sql = "update guests set email = 'not-an-address' where id = 1",
        .loader = .party,
        .invalid = guestRow(1, "email"),
    },
    .{
        .site = "load partyMessage message",
        .sql = bad_message,
        .loader = .party_message,
        .invalid = partyRow(2, "message"),
    },
    // The import refuses party-mates whose names match as `party` does, before it plans.
    stored("load checkMembers names", names_match, .import, matching_names),
    .{
        .site = "load checkMembers more listed",
        .sql = listed_17,
        .loader = .import,
        .invalid = rule("parties", 1, "more listed guests than a party holds"),
    },
    .{
        .site = "load checkMembers more plus-ones",
        .sql = plus_ones_9,
        .loader = .import,
        .invalid = rule("parties", 1, "more plus-ones than a party holds"),
    },
    stored("load claimGuest name", bad_name, .claim_guest, guestRow(1, "name")),
    stored("reports labels label", bad_round_name, .round_names, round1("name")),
    // The ids every loader reads, through one helper.
    .{
        .site = "load id",
        .sql = "insert into guests (id, party_id, name, invited_by) overriding system value " ++
            "values (0, 1, 'Zero', 'bride')",
        .loader = .party,
        .invalid = rule("guests", 0, "id"),
    },
};

const stored_cases = load_cases ++ reports_cases ++ more_cases;

/// Stored values at each end of the range every loader takes, which load as any other.
const stored_edges = [_][]const u8{
    "update invite_rounds set opens_at = '2000-01-01 04:00', " ++
        "rsvp_closes_at = '2099-12-31 23:59:59.999999'",
    "update sessions set last_seen_at = '2000-01-01 04:00'",
    "update email_outbox set created_at = '2000-01-01 04:00'",
    "update guests set email_verified_at = '2000-01-01 04:00' where id = 1",
    "update guests set invite_sent_at = '2099-12-31 23:59:59.999999' where id = 3",
};

const after_range = "update invite_rounds set rsvp_closes_at = '2100-01-01'";
const before_range = "update invite_rounds set opens_at = " ++ before_event_range;

/// Stored values just past each end of that range.
const stored_beyond = [_]StoredCase{
    stored("load party round", after_range, .party, round1("rsvp_closes_at")),
    stored("load party round", before_range, .party, round1("opens_at")),
};

/// How many checks a source file makes before its value helpers, the ones every case above
/// reaches through a loader. Ids are read through one helper, `load.id`, at every loader, and
/// are left out: one case covers it. The list names every helper that checks a value, and a
/// direct `check.invalid(` too. A new checking helper must be added to it, or its calls are
/// not counted and need no case.
fn countChecks(source: []const u8, helpers_marker: []const u8) usize {
    const end = std.mem.find(u8, source, helpers_marker).?;
    const checks = [_][]const u8{
        "try name(",              "try labelText(",      "try text(",     "try optionalEmail(",
        "try timestamp(",         "try load.timestamp(", "try attempts(", "try load.attempts(",
        "try optionalTimestamp(", "try hash(",           "try round(",    "return broken(",
        "return brokenRule(",     "check.invalid(",
    };
    var count: usize = 0;
    for (checks) |needle| count += std.mem.count(u8, source[0..end], needle);
    return count;
}

fn distinctSites(cases: []const StoredCase, prefix: []const u8) usize {
    var count: usize = 0;
    for (cases, 0..) |case, index| {
        if (!std.mem.startsWith(u8, case.site, prefix)) continue;
        const seen = for (cases[0..index]) |earlier| {
            if (std.mem.eql(u8, earlier.site, case.site)) break true;
        } else false;
        count += @intFromBool(!seen);
    }
    return count;
}

test "every check a loader makes has a stored case" {
    const marker = "// Values, read by column";
    const load_checks = countChecks(@embedFile("load.zig"), marker);
    try std.testing.expectEqual(load_checks, distinctSites(&load_cases, "load "));
    try std.testing.expectEqual(load_cases.len, load_checks);
    const reports_checks = countChecks(@embedFile("reports.zig"), marker);
    try std.testing.expectEqual(reports_checks, reports_cases.len);
    try std.testing.expectEqual(reports_checks, distinctSites(&reports_cases, "reports "));
    // Outside `check.zig`, only `broken`, `brokenRule` and `readChanged` call `check.invalid`,
    // below the marker; a call anywhere else is a check the count above has to see.
    // `readChanged`'s calls need no stored case: foreign keys keep every stored row from
    // them, and the import's race tests in `src/tools/tests.zig` reach each.
    try std.testing.expectEqual(3, std.mem.count(u8, @embedFile("load.zig"), "check.invalid("));
    try std.testing.expectEqual(0, std.mem.count(u8, @embedFile("reports.zig"), "check.invalid("));
}

fn storedDb(test_db: *TestDb) !pg.Conn {
    var conn = try test_db.open();
    errdefer conn.deinit();
    _ = try conn.exec(open_round_sql, .{test_now.microseconds()});
    _ = try conn.exec(one_place_left_sql, .{});
    _ = try conn.exec(stored_rows_sql, .{});
    const session_hash = token.sessionTokenHash(stored_session_token);
    _ = try conn.exec(stored_session_sql, .{&session_hash.bytes});
    return conn;
}

test "a loader that meets a stored value core refuses returns an error naming its row" {
    const test_db = try TestDb.create(.{ .migrated = true });
    defer test_db.destroy();
    defer shared_scratch.reset();
    var conn = try storedDb(test_db);
    defer conn.deinit();
    // Each loader reads the rows as stored without a complaint, and at each end of the range.
    for (std.enums.values(StoredLoader)) |loader| {
        shared_scratch.reset();
        try connect.transaction(&conn, loadStored, .{ &conn, loader });
    }
    for (stored_edges) |sql| {
        errdefer std.debug.print("edge: {s}\n", .{sql});
        try conn.begin();
        _ = try conn.exec(sql, .{});
        for (std.enums.values(StoredLoader)) |loader| {
            shared_scratch.reset();
            try loadStored(&conn, loader);
        }
        connect.rollback(&conn, null);
    }
    // Every case runs, and each one whose loader accepts the row is named, so a run shows
    // every check that is missing, not only the first.
    var missed: u32 = 0;
    for (stored_cases ++ stored_beyond) |case| {
        errdefer std.debug.print("case: {s}: {s}\n", .{ case.site, case.sql });
        shared_scratch.reset();
        try conn.begin();
        _ = try conn.exec(case.sql, .{});
        if (loadStored(&conn, case.loader)) |_| {
            std.debug.print("missed: {s}: {s}\n", .{ case.site, case.sql });
            missed += 1;
            connect.rollback(&conn, null);
            continue;
        } else |err| try std.testing.expectEqual(error.StoredRowInvalid, err);
        try expectInvalid(case.invalid);
        // The connection is in step: the transaction runs another statement, and ends as
        // `connect.transaction` ends it, leaving the connection usable.
        try expectAnswers(&conn);
        connect.rollback(&conn, error.StoredRowInvalid);
        try std.testing.expect(connect.usable(&conn));
        try expectAnswers(&conn);
    }
    try std.testing.expectEqual(0, missed);
}

test "a stored row met after its query failed to finish leaves the connection out of step" {
    const test_db = try TestDb.create(.{ .migrated = true });
    defer test_db.destroy();
    var conn = try test_db.open();
    defer conn.deinit();
    // When `finish` could not read the rest of the query, pg.zig marks the connection failed
    // (`Conn.read`), and `finish` only logs it. The same error then leaves it out of step: it
    // sends no rollback, which would read whatever late answer comes as its own, and the
    // connection stays failed for the pool to close. A rollback sent on this healthy socket
    // would succeed and leave it usable.
    try conn.begin();
    conn._state = .fail;
    connect.rollback(&conn, error.StoredRowInvalid);
    try std.testing.expect(!connect.usable(&conn));
}

/// A case for the check `load.outboxEmail` makes of one of its columns.
fn retryText(comptime column: []const u8, sql: []const u8) StoredCase {
    return stored("load retryRowAt " ++ column, sql, .retry_row, .{
        .table = "email_outbox",
        .id = 1,
        .column = column,
    });
}

fn outboxText(comptime column: []const u8, sql: []const u8) StoredCase {
    return stored("load outboxEmail " ++ column, sql, .outbox_email, .{
        .table = "email_outbox",
        .id = 1,
        .column = column,
    });
}

// The query role `wedding query` logs in as, and the TLS check the tunnel connects with.

/// A connection to `test_db`'s database as `user`, with `password`.
fn openAsRole(test_db: *const TestDb, user: []const u8, password: ?[]const u8) !pg.Conn {
    var auth = test_db.options.auth;
    auth.database = test_db.name();
    auth.username = user;
    auth.password = password;
    return pg.Conn.openAndAuth(
        std.testing.io,
        std.testing.allocator,
        test_db.options.connect,
        auth,
    );
}

/// Runs `sql`, which Postgres must refuse with a message that holds `message`.
fn expectDenied(conn: *pg.Conn, sql: []const u8, message: []const u8) !void {
    std.testing.expectError(error.PG, conn.exec(sql, .{})) catch |err| {
        std.debug.print("{s} was not refused\n", .{sql});
        return err;
    };
    const found = conn.err.?.message;
    if (std.mem.find(u8, found, message) == null) {
        std.debug.print("{s}: expected \"{s}\", got \"{s}\"\n", .{ sql, message, found });
        return error.TestUnexpectedResult;
    }
}

fn ensureRole(conn: *pg.Conn, role: []const u8, password: []const u8, w: *std.Io.Writer) !void {
    var salt: [migrate.scram_salt_bytes]u8 = undefined;
    std.testing.io.random(&salt);
    return migrate.ensureRole(conn, .{
        .role = role,
        .kind = .query,
        .password = password,
        .salt = &salt,
    }, w);
}

test "the query role reads every app table, writes none, and may call no superuser function" {
    const test_db = try TestDb.create(.{ .migrated = true });
    defer test_db.destroy();
    var admin = try test_db.openOwner();
    defer admin.deinit();
    var problem: config_module.Problem = undefined;
    const password = config_module.queryPassword(&test_db.env, &problem).?;
    // As `wedding dev-db` left it, which other tests log in as at the same time, so this test
    // changes nothing of the role's.
    try std.testing.expectError(
        error.PG,
        openAsRole(test_db, migrate.query_role, "not-the-password-at-all"),
    );
    var conn = try openAsRole(test_db, migrate.query_role, password);
    defer conn.deinit();
    {
        var row = (try conn.row("show default_transaction_read_only", .{})).?;
        defer row.deinit() catch |err| std.debug.print("row: {t}\n", .{err});
        try std.testing.expectEqualStrings("on", try row.get([]const u8, 0));
    }

    // Every table the migrations made, each read in full.
    var tables_buffer: [64][64]u8 = undefined;
    var tables_count: usize = 0;
    {
        var result = try conn.query(
            "select tablename from pg_tables where schemaname = 'public' order by tablename",
            .{},
        );
        defer result.deinit();
        while (try result.next()) |row| {
            const table = try row.get([]const u8, 0);
            @memcpy(tables_buffer[tables_count][0..table.len], table);
            tables_buffer[tables_count][table.len] = 0;
            tables_count += 1;
        }
    }
    try std.testing.expect(tables_count >= 6);
    for (tables_buffer[0..tables_count]) |*table_bytes| {
        const table = std.mem.sliceTo(table_bytes, 0);
        var sql_buffer: [128]u8 = undefined;
        const sql = try std.fmt.bufPrint(&sql_buffer, "select count(*) from \"{s}\"", .{table});
        _ = try countRows(&conn, sql);
    }

    // Not the password verifiers, as `pg_read_all_data` would let it.
    try expectDenied(
        &conn,
        "select rolpassword from pg_authid",
        "permission denied for table pg_authid",
    );
    try std.testing.expectEqual(0, try countRows(
        &conn,
        "select count(*) from pg_auth_members m join pg_roles r on r.oid = m.member " ++
            "where r.rolname = current_user",
    ));
    try expectDenied(&conn, "delete from guests", "read-only transaction");
    // A session that asks to write is still refused, by the role's privileges.
    _ = try conn.exec("set session characteristics as transaction read write", .{});
    try expectDenied(&conn, "delete from guests", "permission denied for table guests");
    try expectDenied(
        &conn,
        "insert into schema_migrations (version, applied_at) values ('x', now())",
        "permission denied",
    );
    try expectDenied(&conn, "create table probe (a int)", "permission denied for schema public");
    try expectDenied(
        &conn,
        "select pg_reload_conf()",
        "permission denied for function pg_reload_conf",
    );
    try expectDenied(
        &conn,
        "select pg_read_file('postgresql.conf')",
        "permission denied for function pg_read_file",
    );
    try expectDenied(
        &conn,
        "select pg_stat_reset()",
        "permission denied for function pg_stat_reset",
    );
    try expectDenied(
        &conn,
        "select pg_replication_origin_create('probe')",
        "permission denied for function pg_replication_origin_create",
    );
    var pid_row = (try admin.row("select pg_backend_pid()", .{})).?;
    const admin_pid = try pid_row.get(i32, 0);
    try pid_row.deinit();
    var sql_buffer: [64]u8 = undefined;
    const terminate = try std.fmt.bufPrint(
        &sql_buffer,
        "select pg_terminate_backend({d})",
        .{admin_pid},
    );
    try expectDenied(&conn, terminate, "permission denied to terminate process");
    // The superuser's session lives on.
    try std.testing.expectEqual(1, try countRows(&admin, "select 1::bigint"));
}

test "ensureRole makes the query role twice over, repairs what it sets, and refuses more" {
    const test_db = try TestDb.create(.{ .migrated = false });
    defer test_db.destroy();
    var admin = try test_db.openOwner();
    defer admin.deinit();
    const probe = "wedding_query_probe";
    _ = try admin.exec("drop role if exists " ++ probe, .{});
    defer _ = admin.exec("drop role if exists " ++ probe, .{}) catch |err|
        std.debug.print("cannot drop {s}: {t}\n", .{ probe, err });
    var output: [1024]u8 = undefined;
    var w: std.Io.Writer = .fixed(&output);
    const verifier_sql = "select rolpassword from pg_authid where rolname = '" ++ probe ++ "'";
    try ensureRole(&admin, probe, "first-password-of-probe", &w);
    var first: [migrate.scram_verifier_bytes]u8 = undefined;
    {
        var row = (try admin.row(verifier_sql, .{})).?;
        defer row.deinit() catch |err| std.debug.print("row: {t}\n", .{err});
        @memcpy(&first, (try row.get([]const u8, 0))[0..first.len]);
    }
    try std.testing.expect(std.mem.startsWith(u8, &first, "SCRAM-SHA-256$4096:"));
    // Again with another password: a new verifier, and nothing else changes.
    try ensureRole(&admin, probe, "second-password-of-probe", &w);
    {
        var row = (try admin.row(verifier_sql, .{})).?;
        defer row.deinit() catch |err| std.debug.print("row: {t}\n", .{err});
        try std.testing.expect(!std.mem.eql(u8, &first, (try row.get([]const u8, 0))));
    }
    const settings_sql = "select count(*) from pg_db_role_setting s join pg_roles r on " ++
        "r.oid = s.setrole where r.rolname = '" ++ probe ++ "' and " ++
        "'default_transaction_read_only=on' = any(s.setconfig)";
    try std.testing.expectEqual(1, try countRows(&admin, settings_sql));

    // What it sets, broken by hand, it sets back, and a setting it does not make, such as one
    // the role set on itself, it takes away.
    _ = try admin.exec("alter role " ++ probe ++ " nologin valid until '2000-01-01'", .{});
    _ = try admin.exec("alter role " ++ probe ++ " reset default_transaction_read_only", .{});
    _ = try admin.exec("alter role " ++ probe ++ " set statement_timeout = 1", .{});
    try ensureRole(&admin, probe, "second-password-of-probe", &w);
    const sound_sql = "select count(*) from pg_roles where rolname = '" ++ probe ++ "' and " ++
        "rolcanlogin and rolvaliduntil = 'infinity'";
    try std.testing.expectEqual(1, try countRows(&admin, sound_sql));
    const only_sql = "select count(*) from pg_db_role_setting s join pg_roles r on " ++
        "r.oid = s.setrole where r.rolname = '" ++ probe ++ "' and " ++
        "s.setconfig = '{default_transaction_read_only=on}'";
    try std.testing.expectEqual(1, try countRows(&admin, only_sql));

    // What it does not give, it refuses to leave in place, naming it.
    const extras = [_]struct { grant: []const u8, revoke: []const u8, named: []const u8 }{
        .{
            .grant = "alter role " ++ probe ++ " createdb",
            .revoke = "alter role " ++ probe ++ " nocreatedb",
            .named = "createdb",
        },
        .{
            .grant = "alter role " ++ probe ++ " bypassrls",
            .revoke = "alter role " ++ probe ++ " nobypassrls",
            .named = "bypassrls",
        },
        .{
            .grant = "grant pg_read_all_data to " ++ probe,
            .revoke = "revoke pg_read_all_data from " ++ probe,
            .named = "pg_read_all_data",
        },
        .{
            .grant = "grant pg_write_all_data to " ++ probe,
            .revoke = "revoke pg_write_all_data from " ++ probe,
            .named = "pg_write_all_data",
        },
    };
    for (extras) |extra| {
        _ = try admin.exec(extra.grant, .{});
        w = .fixed(&output);
        try std.testing.expectError(
            error.RoleHoldsMore,
            ensureRole(&admin, probe, "second-password-of-probe", &w),
        );
        try std.testing.expect(std.mem.find(u8, w.buffered(), extra.named) != null);
        _ = try admin.exec(extra.revoke, .{});
    }
    w = .fixed(&output);
    try ensureRole(&admin, probe, "second-password-of-probe", &w);
    try std.testing.expectEqualStrings(
        "roles: " ++ probe ++ " is made: it reads the app's tables and writes none\n",
        w.buffered(),
    );
}

test "the tunnel's TLS check wants the authority and the name, at an address the name is not" {
    const test_db = try TestDb.create(.{ .migrated = false });
    defer test_db.destroy();
    const options = connect.directOptions(.{
        // The certificate names localhost alone.
        .host = "127.0.0.1",
        .port = test_db.options.connect.port.?,
        .database = test_db.name(),
        .login = .{
            .user = test_db.options.auth.username,
            .password = test_db.options.auth.password,
        },
        .program = .wedding,
    });
    var refusal: connect.Refusal = undefined;
    {
        var ca = try connect.CaContext.init(test_db.config.database_ca_file.?);
        defer ca.deinit();
        try ca.requireHost("localhost");
        var conn = try connect.openVerifiedByCa(
            std.testing.io,
            std.testing.allocator,
            options,
            &ca,
            &refusal,
        );
        defer conn.deinit();
        try std.testing.expectEqual(1, try countRows(&conn, "select 1::bigint"));
        // A second connection on the same context, as `send-invites` makes when it reconnects.
        var again = try connect.openVerifiedByCa(
            std.testing.io,
            std.testing.allocator,
            options,
            &ca,
            &refusal,
        );
        again.deinit();
    }
    {
        // The right authority's certificate for another name, as another RDS instance has.
        var ca = try connect.CaContext.init(test_db.config.database_ca_file.?);
        defer ca.deinit();
        try ca.requireHost("wedding.abc123example.us-east-1.rds.amazonaws.com");
        try std.testing.expectError(
            error.SSLCertificationVerificationError,
            connect.openVerifiedByCa(std.testing.io, std.testing.allocator, options, &ca, &refusal),
        );
    }
    {
        // A far end that asks for no password, as the cluster does of its owner, is not RDS.
        var ca = try connect.CaContext.init(test_db.config.database_ca_file.?);
        defer ca.deinit();
        try ca.requireHost("localhost");
        var trusted = options;
        trusted.auth.username = test_db.owner_options.auth.username;
        trusted.auth.password = null;
        try std.testing.expectError(
            error.AuthMethodNotAllowed,
            connect.openVerifiedByCa(std.testing.io, std.testing.allocator, trusted, &ca, &refusal),
        );
    }
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const tmp_len = try tmp.dir.realPath(std.testing.io, &path_buffer);
    const tmp_path = path_buffer[0..tmp_len];
    var other_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const other = try std.fmt.bufPrint(&other_buffer, "{s}/other.pem", .{tmp_path});
    var key_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const key = try std.fmt.bufPrint(&key_buffer, "{s}/other.key", .{tmp_path});
    const made = try std.process.run(std.testing.allocator, std.testing.io, .{ .argv = &.{
        "openssl",
        "req",
        "-x509",
        "-noenc",
        "-days",
        "1",
        "-newkey",
        "ec",
        "-pkeyopt",
        "ec_paramgen_curve:prime256v1",
        "-keyout",
        key,
        "-out",
        other,
        "-subj",
        "/CN=another authority",
    } });
    std.testing.allocator.free(made.stdout);
    std.testing.allocator.free(made.stderr);
    try std.testing.expect(made.term.success());
    {
        // Another authority's bundle: the handshake fails, so no login is sent.
        var ca = try connect.CaContext.init(other);
        defer ca.deinit();
        try std.testing.expectError(
            error.SSLCertificationVerificationError,
            connect.openVerifiedByCa(std.testing.io, std.testing.allocator, options, &ca, &refusal),
        );
    }
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "empty.pem", .data = "" });
    var empty_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const empty = try std.fmt.bufPrint(&empty_buffer, "{s}/empty.pem", .{tmp_path});
    try std.testing.expectError(error.CaFileUnreadable, connect.CaContext.init(empty));
    var missing_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const missing = try std.fmt.bufPrint(&missing_buffer, "{s}/missing.pem", .{tmp_path});
    try std.testing.expectError(error.CaFileUnreadable, connect.CaContext.init(missing));
}

test "the app's role reads and writes the app's rows, and nothing else" {
    const test_db = try TestDb.create(.{ .migrated = true });
    defer test_db.destroy();
    var conn = try test_db.open();
    defer conn.deinit();
    {
        var row = (try conn.row("select current_user", .{})).?;
        defer row.deinit() catch |err| std.debug.print("row: {t}\n", .{err});
        try std.testing.expectEqualStrings(migrate.app_role, try row.get([]const u8, 0));
    }
    // What the code does.
    _ = try conn.exec("insert into invite_rounds (name) values ('Probe round')", .{});
    _ = try conn.exec("update invite_rounds set name = 'Probe round 2'", .{});
    try std.testing.expectEqual(1, try countRows(&conn, "select count(*) from invite_rounds"));
    _ = try conn.exec("select pg_advisory_lock(1), pg_advisory_unlock(1)", .{});
    // What it never does.
    const refused = [_]struct { sql: []const u8, message: []const u8 }{
        .{ .sql = "create table probe (a int)", .message = "permission denied for schema public" },
        .{
            .sql = "alter table guests add column probe int",
            .message = "must be owner of table guests",
        },
        .{ .sql = "drop table email_outbox", .message = "must be owner of table email_outbox" },
        .{ .sql = "truncate guests", .message = "permission denied for table guests" },
        .{
            .sql = "delete from invite_rounds",
            .message = "permission denied for table invite_rounds",
        },
        .{
            .sql = "delete from schema_migrations",
            .message = "permission denied for table schema_migrations",
        },
        .{
            .sql = "insert into schema_migrations (version, applied_at) values ('x', now())",
            .message = "permission denied for table schema_migrations",
        },
        .{ .sql = "create role probe_role", .message = "permission denied to create role" },
        .{
            .sql = "alter role " ++ migrate.app_role ++ " createdb",
            .message = "permission denied to alter role",
        },
        .{
            .sql = "select rolpassword from pg_authid",
            .message = "permission denied for table pg_authid",
        },
        .{
            .sql = "copy (select 1) to program 'true'",
            .message = "permission denied to COPY to or from an external program",
        },
        .{
            .sql = "select pg_read_file('postgresql.conf')",
            .message = "permission denied for function pg_read_file",
        },
        .{
            .sql = "select pg_reload_conf()",
            .message = "permission denied for function pg_reload_conf",
        },
        .{ .sql = "create database probe", .message = "permission denied to create database" },
    };
    for (refused) |case| try expectDenied(&conn, case.sql, case.message);
    // It is a member of no role, so it reaches no other role's privileges.
    try std.testing.expectEqual(0, try countRows(&conn, "select count(*) from pg_auth_members m " ++
        "join pg_roles r on r.oid = m.member where r.rolname = current_user"));
}

test "grantRoles twice changes nothing the second time, and puts back what a hand edit took" {
    // Grants belong to this test's database, so this changes nothing another test's sessions
    // see; the roles themselves, which are the cluster's, it leaves alone.
    const test_db = try TestDb.create(.{ .migrated = true });
    defer test_db.destroy();
    var owner = try test_db.openOwner();
    defer owner.deinit();
    var output: [1024]u8 = undefined;
    var w: std.Io.Writer = .fixed(&output);
    try std.testing.expectEqual(0, try migrate.migrate(&owner, test_now, &w));
    const grants_sql = "select string_agg(grantee || ':' || table_name || ':' || " ++
        "privilege_type, ',' order by grantee, table_name, privilege_type) from " ++
        "information_schema.role_table_grants where grantee in ('" ++ migrate.app_role ++
        "', '" ++ migrate.query_role ++ "')";
    var before_buffer: [4096]u8 = undefined;
    const before = try readOne(&owner, grants_sql, &before_buffer);
    try migrate.grantRoles(&owner, &w);
    var after_buffer: [4096]u8 = undefined;
    try std.testing.expectEqualStrings(before, try readOne(&owner, grants_sql, &after_buffer));
    // No code run as the app deletes an email; only `smoke`, as the owner, does.
    try std.testing.expect(std.mem.find(u8, before, "email_outbox:DELETE") == null);
    // Taken by hand, and extra given by hand: both put back to the list.
    _ = try owner.exec("revoke update on guests from " ++ migrate.app_role, .{});
    _ = try owner.exec("grant delete, truncate on parties to " ++ migrate.app_role, .{});
    _ = try owner.exec("revoke select on login_codes from " ++ migrate.query_role, .{});
    _ = try owner.exec("grant insert on guests to " ++ migrate.query_role, .{});
    w = .fixed(&output);
    try migrate.grantRoles(&owner, &w);
    try std.testing.expectEqualStrings(before, try readOne(&owner, grants_sql, &after_buffer));
    // A table a migration made and the list does not name stops it, naming the table.
    _ = try owner.exec("create table probe_table (a int)", .{});
    w = .fixed(&output);
    try std.testing.expectError(error.TableWithoutGrants, migrate.grantRoles(&owner, &w));
    try std.testing.expect(std.mem.find(u8, w.buffered(), "probe_table") != null);
}

/// The one text column of the one row `sql` returns, copied into `buffer`.
fn readOne(conn: *pg.Conn, sql: []const u8, buffer: []u8) ![]const u8 {
    var row = (try conn.row(sql, .{})).?;
    defer row.deinit() catch |err| std.debug.print("row: {t}\n", .{err});
    const text = try row.get([]const u8, 0);
    @memcpy(buffer[0..text.len], text);
    return buffer[0..text.len];
}
