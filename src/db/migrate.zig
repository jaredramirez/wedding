//! Applies the migrations in `db/migrations/`, embedded at build time, and tells the server
//! whether the database has every one it was built with. `core/migrate_plan.zig` decides; this
//! file reads `schema_migrations` and runs the files.
//!
//! `migrate` takes a session-level advisory lock, so two runs at once apply each file once, and
//! applies each pending file in its own transaction, recording it in the same transaction.

const std = @import("std");
const assert = std.debug.assert;
const pg = @import("pg");
const core = @import("core");
const migrations = @import("migrations");
const connect = @import("connect.zig");
const finish = connect.finish;

const limits = core.limits;
const migrate_plan = core.migrate_plan;
const Timestamp = core.time.Timestamp;

/// The binary's migrations, in file-name order.
pub const embedded: []const migrations.Migration = &migrations.all;

/// Their versions, for `migrate_plan.plan`.
pub const versions: [embedded.len][]const u8 = versions: {
    var result: [embedded.len][]const u8 = undefined;
    for (embedded, &result) |migration, *version| version.* = migration.version;
    break :versions result;
};

comptime {
    assert(embedded.len <= limits.migrations_max);
    for (embedded, 0..) |migration, index| {
        assert(migration.version.len <= limits.migration_version_bytes_max);
        assert(migration.sql.len > 0);
        const previous = if (index > 0) embedded[index - 1].version else "";
        assert(std.mem.order(u8, previous, migration.version) == .lt);
    }
}

/// Any number, the same in every binary, so every `migrate` waits for the one before it.
pub const advisory_lock_key: i64 = 0x7765_6464_696e_6731; // "wedding1"

const table_exists_sql = "select to_regclass('schema_migrations') is not null";
const create_table_sql =
    "create table if not exists schema_migrations (version text primary key, applied_at timestamp)";
const applied_sql = std.fmt.comptimePrint(
    "select version from schema_migrations order by version limit {d}",
    .{limits.migrations_max + 1},
);
const record_sql = "insert into schema_migrations (version, applied_at) values ($1, $2)";

/// The versions `schema_migrations` records, copied out of the rows.
pub const Applied = struct {
    text: [limits.migrations_max][limits.migration_version_bytes_max]u8,
    versions: [limits.migrations_max][]const u8,
    count: u16,

    pub fn slice(applied: *const Applied) []const []const u8 {
        return applied.versions[0..applied.count];
    }
};

/// What is pending. Without `schema_migrations`, which `migrate` creates, everything is. This
/// changes nothing.
pub fn pending(conn: *pg.Conn, applied: *Applied) !migrate_plan.Plan {
    applied.count = 0;
    if (try tableExists(conn)) try readApplied(conn, applied);
    return migrate_plan.plan(.{ .embedded = &versions, .applied = applied.slice() });
}

fn tableExists(conn: *pg.Conn) !bool {
    var found = (try conn.row(table_exists_sql, .{})).?;
    errdefer finish(found.result);
    const exists = try found.get(bool, 0);
    try found.deinit();
    return exists;
}

fn readApplied(conn: *pg.Conn, applied: *Applied) !void {
    var result = try conn.query(applied_sql, .{});
    defer finish(result);
    while (try result.next()) |row| {
        if (applied.count == limits.migrations_max) return error.TooManyMigrations;
        const version = try row.get([]const u8, 0);
        if (version.len > limits.migration_version_bytes_max) return error.MigrationVersionTooLong;
        const text = &applied.text[applied.count];
        @memcpy(text[0..version.len], version);
        applied.versions[applied.count] = text[0..version.len];
        applied.count += 1;
    }
}

/// `wedding-release migrate`: applies each pending migration, in order, each in its own
/// transaction, and says what it applied. Stops at the first that fails. Every error it returns
/// it has written to `w` as one line.
pub fn migrate(conn: *pg.Conn, now: Timestamp, w: *std.Io.Writer) !u16 {
    _ = conn.exec("select pg_advisory_lock($1)", .{advisory_lock_key}) catch |err| {
        return report(conn, w, "migrate: cannot take the migration lock", err);
    };
    defer unlock(conn);
    _ = conn.exec(create_table_sql, .{}) catch |err| {
        return report(conn, w, "migrate: cannot create schema_migrations", err);
    };

    // Read after taking the lock, so a run that waited sees what the one before it applied.
    var applied: Applied = undefined;
    const plan = pending(conn, &applied) catch |err| {
        return report(conn, w, "migrate: cannot read schema_migrations", err);
    };
    for (plan.slice()) |index| {
        const migration = embedded[index];
        applyOne(conn, migration, now) catch |err| {
            const message = errorMessage(conn, err);
            try w.print("migrate: {s} failed: {s}\n", .{ migration.version, message });
            return err;
        };
        try w.print("migrate: applied {s}\n", .{migration.version});
    }
    if (plan.pending_count == 0) {
        try w.writeAll("migrate: nothing to apply; the database has every migration\n");
    }
    return plan.pending_count;
}

fn applyOne(conn: *pg.Conn, migration: migrations.Migration, now: Timestamp) !void {
    try connect.transaction(conn, runOne, .{ conn, migration, now });
}

fn runOne(conn: *pg.Conn, migration: migrations.Migration, now: Timestamp) !void {
    // No arguments, so pg.zig sends the file as one simple query, which may hold many
    // statements.
    _ = try conn.exec(migration.sql, .{});
    _ = try conn.exec(record_sql, .{ migration.version, now.microseconds() });
}

fn unlock(conn: *pg.Conn) void {
    // Closing the connection releases the lock too, and every caller closes it next. After a
    // failed read the connection cannot run the unlock, so this says so and leaves it to that,
    // and logs no error: pg.zig would refuse the unlock with `ConnectionBusy`.
    if (!connect.usable(conn)) {
        std.log.warn("migrate: the connection failed; closing it releases the advisory lock", .{});
        return;
    }
    _ = conn.exec("select pg_advisory_unlock($1)", .{advisory_lock_key}) catch |err| {
        std.log.err("migrate: releasing the advisory lock failed: {t}", .{err});
    };
}

/// `wedding-release migrate --status`: lists what is pending, and changes nothing. Every error
/// it returns it has written to `w` as one line.
pub fn status(conn: *pg.Conn, w: *std.Io.Writer) !migrate_plan.Plan {
    var applied: Applied = undefined;
    const plan = pending(conn, &applied) catch |err| {
        return report(conn, w, "migrate --status: cannot read schema_migrations", err);
    };
    for (plan.slice()) |index| try w.print("pending: {s}\n", .{embedded[index].version});
    try w.print("{d} pending, {d} applied, {d} in this binary\n", .{
        plan.pending_count,
        applied.count,
        embedded.len,
    });
    return plan;
}

/// Writes `what` failed and why as one line, and returns `err`. The statement failed outside a
/// transaction, so `connect.rollback` marks the connection failed unless the server refused
/// it, and the unlock after it then sends nothing. pg.zig marks it failed itself when one of
/// these reads times out, since none of their answers is over Postgres's 8 kB send buffer, so
/// no test reaches this call; it holds the rule every caller outside a transaction follows.
fn report(
    conn: *pg.Conn,
    w: *std.Io.Writer,
    comptime what: []const u8,
    err: anyerror,
) anyerror {
    connect.rollback(conn, err);
    try w.print(what ++ ": {s}\n", .{errorMessage(conn, err)});
    return err;
}

/// Postgres's message for an `error.PG`, or the error's name.
pub fn errorMessage(conn: *const pg.Conn, err: anyerror) []const u8 {
    if (err == error.PG) if (conn.err) |pg_err| return pg_err.message;
    return @errorName(err);
}
