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

/// The role `wedding-server` and the operator commands that change data log in as, in every
/// environment. It reads and writes the rows of the app's tables, by `app_grants`, and nothing
/// else: it owns no table, runs no DDL, makes no role, and is a member of no role. The schema's
/// owner, the RDS master user in production and the cluster's superuser in development, runs
/// the migrations and makes this role and `query_role`.
pub const app_role = "wedding_app";

/// The role `wedding query` logs in as, in every environment. It may `select` from each of the
/// app's tables, by `query_grants`, and nothing else: it is a member of no role, so it cannot
/// read `pg_authid`'s password verifiers as `pg_read_all_data` could, writes no table, and is
/// refused a function that needs more, such as `pg_read_file`, `pg_reload_conf` or
/// `pg_terminate_backend` of another role's session. Every transaction it begins is read only
/// unless it says otherwise.
pub const query_role = "wedding_query";

/// Bytes of the random salt of the query role's verifier, as Postgres makes its own.
pub const scram_salt_bytes = 16;
/// PBKDF2 rounds of the verifier: Postgres's default `scram_iterations`, which pg.zig's
/// `limits.database_scram_iterations_max` allows.
pub const scram_iterations = 4096;
comptime {
    assert(scram_iterations <= limits.database_scram_iterations_max);
}
const sha256_bytes = std.crypto.hash.sha2.Sha256.digest_length;
const base64 = std.base64.standard.Encoder;
/// `SCRAM-SHA-256$4096:`, the salt, `$`, the stored key, `:` and the server key.
pub const scram_verifier_bytes = std.fmt.comptimePrint("SCRAM-SHA-256${d}:", .{
    scram_iterations,
}).len + base64.calcSize(scram_salt_bytes) + 1 + 2 * base64.calcSize(sha256_bytes) + 1;

/// `password`'s SCRAM-SHA-256 verifier with `salt`, in the form Postgres stores one in
/// `pg_authid` and takes in `alter role ... password` (RFC 5803). Postgres normalizes a
/// password with SASLprep before hashing it, which leaves printable ASCII as it is, and
/// `config.isPassword` allows nothing else.
pub fn scramVerifier(
    password: []const u8,
    salt: *const [scram_salt_bytes]u8,
    out: *[scram_verifier_bytes]u8,
) []const u8 {
    const Hmac = std.crypto.auth.hmac.sha2.HmacSha256;
    var salted: [sha256_bytes]u8 = undefined;
    // PBKDF2 fails only for a key longer than its hash allows, and this one is its hash's size.
    std.crypto.pwhash.pbkdf2(&salted, password, salt, scram_iterations, Hmac) catch unreachable;
    var client_key: [sha256_bytes]u8 = undefined;
    Hmac.create(&client_key, "Client Key", &salted);
    var stored_key: [sha256_bytes]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(&client_key, &stored_key, .{});
    var server_key: [sha256_bytes]u8 = undefined;
    Hmac.create(&server_key, "Server Key", &salted);
    var w: std.Io.Writer = .fixed(out);
    var salt_text: [base64.calcSize(scram_salt_bytes)]u8 = undefined;
    var stored_text: [base64.calcSize(sha256_bytes)]u8 = undefined;
    var server_text: [base64.calcSize(sha256_bytes)]u8 = undefined;
    // `out` is sized for exactly these parts.
    w.print("SCRAM-SHA-256${d}:{s}${s}:{s}", .{
        scram_iterations,
        base64.encode(&salt_text, salt),
        base64.encode(&stored_text, &stored_key),
        base64.encode(&server_text, &server_key),
    }) catch unreachable;
    assert(w.end == out.len);
    return w.buffered();
}

/// What the app's role may do to each table, and to no other. Every table a migration makes
/// needs an entry: `ensureRoles` refuses a table with none, naming it, so a migration that adds
/// one fails `wedding dev-db`, `zig build test-db` and the deploy's migrate until it is listed.
/// Each lists only what the code does: `for update` needs `update`, and a cascade runs as the
/// table's owner, so it needs no `delete` on the table it reaches.
pub const app_grants = [_]Grant{
    .{ .table = "invite_rounds", .privileges = "select, insert, update" },
    .{ .table = "parties", .privileges = "select, insert, update" },
    .{ .table = "guests", .privileges = "select, insert, update, delete" },
    .{ .table = "sessions", .privileges = "select, insert, update" },
    .{ .table = "login_codes", .privileges = "select, insert, update" },
    .{ .table = "email_outbox", .privileges = "select, insert, update" },
    // The server checks at start-up that every migration is applied, and applies none.
    .{ .table = "schema_migrations", .privileges = "select" },
};

pub const Grant = struct { table: []const u8, privileges: []const u8 };

/// What the query role may do: read each table `app_grants` names.
pub const query_grants = grants: {
    var grants: [app_grants.len]Grant = undefined;
    for (&grants, app_grants) |*grant, app| {
        grant.* = .{ .table = app.table, .privileges = "select" };
    }
    break :grants grants;
};

/// The two login roles' passwords, and the random bytes each verifier is salted with.
pub const RolePasswords = struct {
    app: []const u8,
    query: []const u8,
    app_salt: *const [scram_salt_bytes]u8,
    query_salt: *const [scram_salt_bytes]u8,
};

/// Makes `app_role` and `query_role` what the programs need, whatever they were, and their
/// privileges on this database's tables exactly `app_grants` and `query_grants`. A role belongs
/// to the cluster and a grant to one database, so this is not a migration: `wedding-release
/// migrate` and `wedding dev-db` run it after migrating, as the schema's owner. Run again, it
/// changes nothing but the salts. Every error it returns it has written to `w` as one line.
pub fn ensureRoles(conn: *pg.Conn, passwords: RolePasswords, w: *std.Io.Writer) !void {
    try ensureRole(conn, .{
        .role = app_role,
        .kind = .app,
        .password = passwords.app,
        .salt = passwords.app_salt,
    }, w);
    try ensureRole(conn, .{
        .role = query_role,
        .kind = .query,
        .password = passwords.query,
        .salt = passwords.query_salt,
    }, w);
    try grantRoles(conn, w);
}

/// Sets both login roles' privileges on this database's tables, which a new database needs
/// though the roles are the cluster's.
pub fn grantRoles(conn: *pg.Conn, w: *std.Io.Writer) !void {
    try grantTables(conn, app_role, &app_grants, w);
    try grantTables(conn, query_role, &query_grants, w);
}

/// Sets `role`'s privileges on this database's tables to `grants`: every privilege taken
/// away, then the list's given, in one transaction, so the role is never left without them
/// after a commit. Refuses a table the list does not name. `role` is a test's own role in a
/// test that breaks it.
pub fn grantTables(
    conn: *pg.Conn,
    role: []const u8,
    grants: *const [app_grants.len]Grant,
    w: *std.Io.Writer,
) !void {
    checkRoleName(role);
    var sql_buffer: [grants_sql_bytes_max]u8 = undefined;
    var sql: std.Io.Writer = .fixed(&sql_buffer);
    // Fits: the buffer is sized for the longest role name in every statement.
    sql.print("revoke all on all tables in schema public from {s};\n", .{role}) catch unreachable;
    sql.print("revoke all on all sequences in schema public from {s};\n", .{role}) catch
        unreachable;
    for (grants) |grant| {
        sql.print("grant {s} on {s} to {s};\n", .{ grant.privileges, grant.table, role }) catch
            unreachable;
    }
    connect.transaction(conn, runRoleSql, .{ conn, sql.buffered() }) catch |err| {
        try w.print("roles: cannot grant {s} its privileges: {s}\n", .{
            role,
            errorMessage(conn, err),
        });
        return err;
    };
    var unlisted_buffer: [256]u8 = undefined;
    const unlisted = try readText(conn, unlisted_tables_sql, .{app_tables}, &unlisted_buffer, w);
    if (unlisted.len > 0) {
        try w.print("roles: no grants are listed for the table {s}; add it to " ++
            "db.migrate.app_grants with what the code does to it\n", .{unlisted});
        return error.TableWithoutGrants;
    }
}

/// The tables `app_grants` names, as a Postgres array.
const app_tables = tables: {
    var text: []const u8 = "{";
    for (app_grants, 0..) |grant, index| {
        text = text ++ (if (index == 0) "" else ",") ++ grant.table;
    }
    break :tables text ++ "}";
};

const unlisted_tables_sql =
    \\select coalesce(string_agg(tablename, ', ' order by tablename), '')
    \\from pg_tables where schemaname = 'public' and not (tablename = any($1::text[]))
;

const grants_sql_bytes_max = 256 + app_grants.len * (96 + role_name_bytes_max);

const RoleKind = enum { app, query };

/// One login role to make, and its password.
pub const RoleSpec = struct {
    role: []const u8,
    kind: RoleKind,
    password: []const u8,
    salt: *const [scram_salt_bytes]u8,
};

/// Makes `spec.role` a login role with no expiry and `spec.password`, which it stores as the
/// verifier `scramVerifier` makes from it and the salt, so no statement's text, and so no log
/// line of Postgres's, holds the password. The query role also begins every transaction read
/// only. Neither is a member of any role; `grantTables` gives each its privileges.
///
/// It sets only what a role with `CREATEROLE` may set on a role it made, which is what the RDS
/// master user is, and then refuses a role that holds more than it gives: superuser, creating
/// roles or databases, replication, bypassing row security, or another role. Those are a hand
/// edit's, and taking them away needs a superuser, so the owner decides.
pub fn ensureRole(conn: *pg.Conn, spec: RoleSpec, w: *std.Io.Writer) !void {
    checkRoleName(spec.role);
    var verifier_buffer: [scram_verifier_bytes]u8 = undefined;
    const verifier = scramVerifier(spec.password, spec.salt, &verifier_buffer);
    // The statements take no parameters, so the verifier is written into them: base64, `$`
    // and `:`, none of which can end the literal.
    for (verifier) |c| {
        assert(std.ascii.isAlphanumeric(c) or std.mem.findScalar(u8, "+/=$:-", c) != null);
    }
    var sql_buffer: [
        role_sql.len + query_role_sql.len + scram_verifier_bytes +
            8 * role_name_bytes_max
    ]u8 = undefined;
    var sql: std.Io.Writer = .fixed(&sql_buffer);
    const values = .{ .role = spec.role, .verifier = verifier };
    // The buffer holds the statements with the role's name and the verifier in them.
    sql.print(role_sql, values) catch unreachable;
    if (spec.kind == .query) sql.print(query_role_sql, .{ .role = spec.role }) catch unreachable;
    connect.transaction(conn, runRoleSql, .{ conn, sql.buffered() }) catch |err| {
        try w.print("roles: cannot make {s}: {s}\n", .{ spec.role, errorMessage(conn, err) });
        return err;
    };
    var extra_buffer: [256]u8 = undefined;
    const extra = try readText(conn, role_check_sql, .{spec.role}, &extra_buffer, w);
    if (extra.len > 0) {
        try w.print("roles: {s} holds more than it should: {s}. Someone changed it by hand, " ++
            "and taking that away needs a superuser; the owner decides how to repair it\n", .{
            spec.role,
            extra,
        });
        return error.RoleHoldsMore;
    }
    try w.print("roles: {s} is {s}\n", .{ spec.role, switch (spec.kind) {
        .query => "made: it reads the app's tables and writes none",
        .app => "made: it reads and writes the app's rows alone",
    } });
}

/// Bytes of a role's name Postgres keeps: `NAMEDATALEN` less one.
const role_name_bytes_max = 63;

/// Written into statements as it is, so it may hold nothing a name must be quoted for.
fn checkRoleName(role: []const u8) void {
    assert(role.len > 0 and role.len <= role_name_bytes_max);
    for (role) |c| assert(std.ascii.isLower(c) or c == '_');
}

/// The one text column of the one row `sql` returns, copied into `buffer`, cut to fit. A row
/// that is missing, as when a hand edit dropped the role this reads, is an error.
fn readText(
    conn: *pg.Conn,
    sql: []const u8,
    args: anytype,
    buffer: []u8,
    w: *std.Io.Writer,
) ![]const u8 {
    const row = conn.row(sql, args) catch |err| {
        connect.rollback(conn, err);
        try w.print("roles: cannot read the roles back: {s}\n", .{errorMessage(conn, err)});
        return err;
    };
    var found = row orelse {
        try w.print("roles: a role was dropped while this ran; run it again\n", .{});
        return error.RoleMissing;
    };
    // Copied out, so the row ends once, before anything is decided.
    const text = text: {
        errdefer finish(found.result);
        const text = try found.get([]const u8, 0);
        const kept = text[0..@min(text.len, buffer.len)];
        @memcpy(buffer[0..kept.len], kept);
        break :text buffer[0..kept.len];
    };
    try found.deinit();
    return text;
}

fn runRoleSql(conn: *pg.Conn, sql: []const u8) !void {
    // No arguments, so one simple query, which may hold several statements.
    _ = try conn.exec(sql, .{});
}

/// A `create role` that finds the role made, by an earlier run or by another database's
/// `migrate` at the same moment, raises `duplicate_object` or, in the race, `unique_violation`.
/// `reset all` takes away each setting the role has in every database, such as one it set on
/// itself, which Postgres lets a role do; one set `in database` stays.
const role_sql =
    \\do $$ begin create role {[role]s} login;
    \\exception when duplicate_object or unique_violation then null; end $$;
    \\alter role {[role]s} with login inherit valid until 'infinity' password '{[verifier]s}';
    \\alter role {[role]s} reset all;
    \\
;
const query_role_sql =
    \\alter role {[role]s} set default_transaction_read_only = on;
    \\
;

/// What the role holds beyond a login, as a comma-separated list, or nothing.
/// `pg_auth_members` may hold one grant of a role per grantor, hence `distinct`.
const role_check_sql =
    \\select concat_ws(', ',
    \\  case when r.rolsuper then 'superuser' end,
    \\  case when r.rolcreaterole then 'createrole' end,
    \\  case when r.rolcreatedb then 'createdb' end,
    \\  case when r.rolreplication then 'replication' end,
    \\  case when r.rolbypassrls then 'bypassrls' end,
    \\  (select string_agg(distinct g.rolname, ', ' order by g.rolname)
    \\   from pg_auth_members m join pg_roles g on g.oid = m.roleid
    \\   where m.member = r.oid))
    \\from pg_roles r where r.rolname = $1
;

test "the query role's verifier is the one RFC 5803 defines" {
    // RFC 7677's password and salt. The expected verifier came from the `openssl` command, not
    // from this code: `openssl kdf ... PBKDF2` with 4096 rounds for the salted password, then
    // `openssl dgst -sha256 -mac HMAC` for the keys and a plain SHA-256 of the client key.
    const salt_text = "W22ZaJ0SNY7soEsUEjb6gQ==";
    var salt: [scram_salt_bytes]u8 = undefined;
    try std.base64.standard.Decoder.decode(&salt, salt_text);
    var out: [scram_verifier_bytes]u8 = undefined;
    try std.testing.expectEqualStrings("SCRAM-SHA-256$4096:W22ZaJ0SNY7soEsUEjb6gQ==$" ++
        "WG5d8oPm3OtcPnkdi4Uo7BkeZkBFzpcXkuLmtbsT4qY=:" ++
        "wfPLwcE6nTWhTAmQ7tl2KeoiWGPlZqQxSrmfPwDl2dU=", scramVerifier("pencil", &salt, &out));
}

/// Postgres's message for an `error.PG`, or the error's name.
pub fn errorMessage(conn: *const pg.Conn, err: anyerror) []const u8 {
    if (err == error.PG) if (conn.err) |pg_err| return pg_err.message;
    return @errorName(err);
}
