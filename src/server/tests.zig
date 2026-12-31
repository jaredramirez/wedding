//! The handler tests: each request goes through `App.dispatch` with the route `main.zig`
//! registers, against a database of the test's own on the `wedding dev-db` cluster, made by
//! the `db` tests' `TestDb`. They run under `zig build test-db`, as the `server-db` binary.
//!
//! `dispatch` reads the real clock, so the rows a test writes by hand are placed relative to
//! the database's `now()`, and a code is expired by moving its `expires_at` into the past.

const std = @import("std");
const httpz = @import("httpz");
const pg = @import("pg");
const core = @import("core");
const db = @import("db");
const main = @import("main.zig");
const app_module = @import("app.zig");

const limits = core.limits;
const routes = main.routes;
const App = app_module.App;
const Route = app_module.Route;
const TestDb = db.testing.TestDb;
const countRows = db.testing.countRows;

const gpa = std.testing.allocator;

/// The links the seed gives out. Each is text `token.inviteToken` could write.
const ana_token = "AAAAAAAAAAAAAAAAAAAAAA";
const luis_token = "BBBBBBBBBBBBBBBBBBBBBA";
/// A guest in a round that has not opened.
const sol_token = "CCCCCCCCCCCCCCCCCCCCCA";
/// A link no guest has.
const missing_token = "ZZZZZZZZZZZZZZZZZZZZZA";

/// Round 1 opened a day ago; round 2 has not opened. No parameters, so pg.zig sends it as one
/// simple query.
const seed_sql =
    \\insert into invite_rounds (name, opens_at) values
    \\  ('Round 1', (now() at time zone 'utc') - interval '1 day'), ('Round 2', null);
    \\insert into parties (label, round_id) values ('Rivera', 1), ('Later', 2);
    \\insert into guests (party_id, name, invited_by, invite_token) values
    \\  (1, 'Ana Rivera', 'bride', 'AAAAAAAAAAAAAAAAAAAAAA'),
    \\  (1, 'Luis Rivera', 'bride', 'BBBBBBBBBBBBBBBBBBBBBA'),
    \\  (2, 'Sol Later', 'groom', 'CCCCCCCCCCCCCCCCCCCCCA');
;

/// A server on a test database: the app `dispatch` runs with, its pool, and a connection of
/// the test's own for setting rows up and reading them back.
const Harness = struct {
    test_db: *TestDb,
    pool: *pg.Pool,
    conn: pg.Conn,
    static_dir: std.Io.Dir,
    secret_key: [64]u8,
    scratches: main.ScratchPool,
    log: std.Io.Writer.Allocating,
    app: App,

    fn create(options: struct {
        scratch_bytes: usize = limits.request_scratch_bytes_max,
        /// One for each request that runs at once.
        slots: u8 = 2,
    }) !*Harness {
        const harness = try gpa.create(Harness);
        errdefer gpa.destroy(harness);
        harness.test_db = try TestDb.create(.{ .migrated = true });
        errdefer harness.test_db.destroy();
        harness.conn = try harness.test_db.open();
        errdefer harness.conn.deinit();
        _ = try harness.conn.exec(seed_sql, .{});
        harness.pool = try db.testing.openServerPool(harness.test_db);
        errdefer harness.pool.deinit();
        harness.static_dir = try std.Io.Dir.cwd().openDir(std.testing.io, "static", .{});
        errdefer harness.static_dir.close(std.testing.io);
        const config = &harness.test_db.config;
        const key = harness.secret_key[0 .. config.secret_key_hex.len / 2];
        _ = try std.fmt.hexToBytes(key, config.secret_key_hex);
        harness.scratches = try .init(gpa, .{
            .slots = options.slots,
            .bytes = options.scratch_bytes,
        });
        errdefer harness.scratches.deinit(gpa);
        harness.log = .init(gpa);
        harness.app = .{
            .config = config,
            .io = std.testing.io,
            .static_dir = harness.static_dir,
            .build_id = "dev",
            .pool = harness.pool,
            .secret_key = .{ .bytes = key },
            .scratches = &harness.scratches,
            .log_sink = &harness.log.writer,
        };
        return harness;
    }

    fn destroy(harness: *Harness) void {
        harness.log.deinit();
        harness.scratches.deinit(gpa);
        harness.static_dir.close(std.testing.io);
        harness.pool.deinit();
        harness.conn.deinit();
        harness.test_db.destroy();
        gpa.destroy(harness);
    }

    /// Our own origin, which every POST but the origin test's sends. `BASE_URL` is exactly it.
    fn origin(harness: *const Harness) []const u8 {
        return harness.app.config.base_url;
    }

    fn send(harness: *Harness, request: Request) !Response {
        // The table sizes `main.zig` gives the server.
        var ht = httpz.testing.init(.{
            .request = .{
                .max_form_count = limits.form_fields_max,
                .max_header_count = limits.request_headers_max,
            },
            .response = .{ .max_header_count = limits.response_headers_max },
        });
        defer ht.deinit();
        for (0..request.junk_headers) |_| ht.header("x-junk", "1");
        ht.req.method = request.method;
        if (request.token) |invite_token| ht.param("token", invite_token);
        if (request.form) |form| {
            ht.header("content-type", "application/x-www-form-urlencoded");
            ht.body(form);
        }
        switch (request.origin) {
            .ours => ht.header("origin", harness.origin()),
            .none => {},
            .value => |value| ht.header("origin", value),
        }
        if (request.cookie) |cookie| ht.header("cookie", cookie);
        if (request.htmx) ht.header("hx-request", "true");
        for (request.forwarded_for) |line| ht.header("x-forwarded-for", line);
        try harness.app.dispatch(request.route, ht.req, ht.res);
        const parsed = try ht.parseResponse();
        return .{ .parsed = try httpz.testing.parseWithAllocator(gpa, @constCast(parsed.raw)) };
    }

    fn expectRows(harness: *Harness, expected: i64, sql: []const u8) !void {
        try std.testing.expectEqual(expected, try countRows(&harness.conn, sql));
    }

    /// The code in the newest login email to `email`, as the guest reads it.
    fn code(harness: *Harness, email: []const u8, buffer: *[6]u8) ![]const u8 {
        var row = (try harness.conn.row(
            \\select body_text from email_outbox where kind = 'login_code' and to_email = $1
            \\order by id desc limit 1
        , .{email})) orelse return error.NoCodeSent;
        defer row.deinit() catch |err| std.debug.print("row: {t}\n", .{err});
        const text = try row.get([]const u8, 0);
        const marker = "Your sign-in code is ";
        const start = (std.mem.indexOf(u8, text, marker) orelse return error.NoCode) + marker.len;
        buffer.* = text[start..][0..6].*;
        return buffer;
    }
};

const Request = struct {
    route: *const Route,
    method: httpz.Method = .GET,
    token: ?[]const u8 = null,
    /// The body, already form-encoded.
    form: ?[]const u8 = null,
    origin: union(enum) { ours, none, value: []const u8 } = .ours,
    /// A `Cookie` header's value.
    cookie: ?[]const u8 = null,
    htmx: bool = false,
    /// Each an `X-Forwarded-For` line, in order.
    forwarded_for: []const []const u8 = &.{},
    /// Headers sent before all the others, to fill the header table.
    junk_headers: usize = 0,
};

const Response = struct {
    parsed: httpz.testing.Testing.Response,

    fn deinit(response: *Response) void {
        response.parsed.deinit();
    }

    fn status(response: *const Response) u16 {
        return response.parsed.status;
    }

    fn header(response: *const Response, name: []const u8) ?[]const u8 {
        return response.parsed.headers.get(name);
    }

    fn body(response: *const Response) []const u8 {
        return response.parsed.body;
    }

    fn contains(response: *const Response, text: []const u8) bool {
        return std.mem.indexOf(u8, response.parsed.body, text) != null;
    }

    /// The `Cookie` value that sends back the session cookie this response set.
    fn sessionCookie(response: *const Response, buffer: []u8) ![]const u8 {
        const set_cookie = response.header("Set-Cookie") orelse return error.NoCookieSet;
        const end = std.mem.indexOfScalar(u8, set_cookie, ';') orelse set_cookie.len;
        if (end > buffer.len) return error.CookieTooLong;
        @memcpy(buffer[0..end], set_cookie[0..end]);
        return buffer[0..end];
    }
};

const CookieBuffer = [64]u8;

fn claimForm(comptime email: []const u8) []const u8 {
    return "email=" ++ email;
}

/// Claims `invite_token` for `email` and returns the cookie it set.
fn claimAs(
    harness: *Harness,
    invite_token: []const u8,
    form: []const u8,
    buffer: *CookieBuffer,
) ![]const u8 {
    var response = try harness.send(.{
        .route = &routes.claim,
        .method = .POST,
        .token = invite_token,
        .form = form,
    });
    defer response.deinit();
    try std.testing.expectEqual(303, response.status());
    try std.testing.expectEqualStrings("/", response.header("Location").?);
    return response.sessionCookie(buffer);
}

fn expectStatus(harness: *Harness, expected: u16, request: Request) !void {
    var response = try harness.send(request);
    defer response.deinit();
    std.testing.expectEqual(expected, response.status()) catch |err| {
        std.debug.print("body:\n{s}\n", .{response.body()});
        return err;
    };
}

/// Every row a guest can change, as text, to tell whether a request changed any.
const snapshot_sql =
    \\select coalesce((select string_agg(g::text, ';' order by id) from guests g), '') || '|' ||
    \\  coalesce((select string_agg(s::text, ';' order by id) from sessions s), '') || '|' ||
    \\  coalesce((select string_agg(c::text, ';' order by id) from login_codes c), '') || '|' ||
    \\  coalesce((select string_agg(o::text, ';' order by id) from email_outbox o), '')
;

fn snapshot(harness: *Harness) ![]u8 {
    var row = (try harness.conn.row(snapshot_sql, .{})).?;
    defer row.deinit() catch |err| std.debug.print("row: {t}\n", .{err});
    return gpa.dupe(u8, try row.get([]const u8, 0));
}

// Invite links.

test "GET /i/:token changes nothing however often it is fetched, and waits on no row lock" {
    const harness = try Harness.create(.{});
    defer harness.destroy();
    var cookie_buffer: CookieBuffer = undefined;
    _ = try claimAs(harness, luis_token, claimForm("luis@example.com"), &cookie_buffer);
    const before = try snapshot(harness);
    defer gpa.free(before);

    // Another transaction holds every guest's row. A loader that locked one would wait out the
    // server's 1-second lock timeout and answer 500.
    var holder = try harness.test_db.open();
    defer holder.deinit();
    try holder.begin();
    _ = try holder.exec("select id from guests for update", .{});
    for (0..3) |_| {
        try expectStatus(harness, 200, .{ .route = &routes.invite, .token = ana_token });
        // A guest already set up gets the sign-in form, and nothing happens either.
        try expectStatus(harness, 200, .{ .route = &routes.invite, .token = luis_token });
    }
    try holder.commit();

    const after = try snapshot(harness);
    defer gpa.free(after);
    try std.testing.expectEqualStrings(before, after);
}

test "a link in an unopened round gets the same response as one no guest has, byte for byte" {
    const harness = try Harness.create(.{});
    defer harness.destroy();
    var unopened = try harness.send(.{ .route = &routes.invite, .token = sol_token });
    defer unopened.deinit();
    var missing = try harness.send(.{ .route = &routes.invite, .token = missing_token });
    defer missing.deinit();
    var malformed = try harness.send(.{ .route = &routes.invite, .token = "not-a-token" });
    defer malformed.deinit();
    try std.testing.expectEqual(404, unopened.status());
    try std.testing.expectEqualStrings(missing.parsed.raw, unopened.parsed.raw);
    try std.testing.expectEqualStrings(missing.parsed.raw, malformed.parsed.raw);
    // A claim of either is refused the same way, and claims nothing.
    var claim_unopened = try harness.send(.{
        .route = &routes.claim,
        .method = .POST,
        .token = sol_token,
        .form = claimForm("sol@example.com"),
    });
    defer claim_unopened.deinit();
    var claim_missing = try harness.send(.{
        .route = &routes.claim,
        .method = .POST,
        .token = missing_token,
        .form = claimForm("sol@example.com"),
    });
    defer claim_missing.deinit();
    try std.testing.expectEqualStrings(claim_missing.parsed.raw, claim_unopened.parsed.raw);
    try std.testing.expectEqualStrings(missing.parsed.raw, claim_missing.parsed.raw);
    try harness.expectRows(0, "select count(*) from guests where email is not null");
}

test "POST /i/:token refuses another guest's email and never replaces the guest's own" {
    const harness = try Harness.create(.{});
    defer harness.destroy();
    var cookie_buffer: CookieBuffer = undefined;
    _ = try claimAs(harness, ana_token, claimForm("ana@example.com"), &cookie_buffer);
    try harness.expectRows(
        1,
        "select count(*) from email_outbox where kind = 'claim_confirmation'",
    );

    // Luis tries Ana's address, in any case.
    var taken = try harness.send(.{
        .route = &routes.claim,
        .method = .POST,
        .token = luis_token,
        .form = claimForm("Ana%40Example.com"),
    });
    defer taken.deinit();
    try std.testing.expectEqual(422, taken.status());
    try std.testing.expect(taken.header("Set-Cookie") == null);
    try harness.expectRows(0, "select count(*) from guests where id = 2 and email is not null");

    // Ana, set up already, cannot put another address in place of hers.
    try expectStatus(harness, 409, .{
        .route = &routes.claim,
        .method = .POST,
        .token = ana_token,
        .form = claimForm("other@example.com"),
    });
    try harness.expectRows(
        1,
        "select count(*) from guests where id = 1 and email = 'ana@example.com'",
    );
    try harness.expectRows(1, "select count(*) from email_outbox");
    try harness.expectRows(1, "select count(*) from sessions");
}

/// A claim on a thread of its own, which waits on the unique index while another transaction
/// holds the same address.
const RacingClaim = struct {
    harness: *Harness,
    done: std.atomic.Value(bool) = .init(false),
    status: anyerror!u16 = error.NotRun,
    body: ?[]u8 = null,

    fn run(racing: *RacingClaim) void {
        defer racing.done.store(true, .release);
        var response = racing.harness.send(.{
            .route = &routes.claim,
            .method = .POST,
            .token = ana_token,
            .form = claimForm("same@example.com"),
        }) catch |err| {
            racing.status = err;
            return;
        };
        defer response.deinit();
        racing.status = response.status();
        racing.body = gpa.dupe(u8, response.body()) catch null;
    }
};

test "two guests claiming one address at once: the second sees email_taken, not a 500" {
    const harness = try Harness.create(.{});
    defer harness.destroy();
    var holder = try harness.test_db.open();
    defer holder.deinit();
    try holder.begin();
    _ = try holder.exec("update guests set email = 'same@example.com' where id = 2", .{});

    var racing: RacingClaim = .{ .harness = harness };
    const thread = try std.Thread.spawn(.{}, RacingClaim.run, .{&racing});
    var observer = try harness.test_db.open();
    defer observer.deinit();
    const waited = db.testing.waitUntilBlockedOrDone(&observer, &racing.done);
    try holder.commit();
    thread.join();
    try waited;
    defer if (racing.body) |body| gpa.free(body);

    try std.testing.expectEqual(422, try racing.status);
    try harness.expectRows(0, "select count(*) from guests where id = 1 and email is not null");
    try harness.expectRows(0, "select count(*) from sessions");
    try harness.expectRows(0, "select count(*) from email_outbox");
    // The same page the ordinary refusal shows.
    var ordinary = try harness.send(.{
        .route = &routes.claim,
        .method = .POST,
        .token = ana_token,
        .form = claimForm("same@example.com"),
    });
    defer ordinary.deinit();
    try std.testing.expectEqual(422, ordinary.status());
    try std.testing.expectEqualStrings(ordinary.body(), racing.body.?);
}

// Codes and sessions.

/// Requests a code for `email` and returns it.
fn requestCode(harness: *Harness, email: []const u8, buffer: *[6]u8) ![]const u8 {
    var form_buffer: [64]u8 = undefined;
    const form = try std.fmt.bufPrint(&form_buffer, "email={s}", .{email});
    try expectStatus(harness, 200, .{ .route = &routes.login, .method = .POST, .form = form });
    return harness.code(email, buffer);
}

fn codeForm(buffer: []u8, email: []const u8, code: []const u8) ![]const u8 {
    return std.fmt.bufPrint(buffer, "email={s}&code={s}", .{ email, code });
}

/// A code that is not `code`.
fn wrongCode(code: []const u8, buffer: *[6]u8) []const u8 {
    buffer.* = code[0..6].*;
    buffer[5] = if (code[5] == '9') '0' else code[5] + 1;
    return buffer;
}

test "a code fails after it expires" {
    const harness = try Harness.create(.{});
    defer harness.destroy();
    var cookie_buffer: CookieBuffer = undefined;
    _ = try claimAs(harness, ana_token, claimForm("ana@example.com"), &cookie_buffer);
    var code_buffer: [6]u8 = undefined;
    const code = try requestCode(harness, "ana@example.com", &code_buffer);
    _ = try harness.conn.exec(
        "update login_codes set expires_at = (now() at time zone 'utc') - interval '1 second'",
        .{},
    );
    var form_buffer: [64]u8 = undefined;
    var response = try harness.send(.{
        .route = &routes.code,
        .method = .POST,
        .form = try codeForm(&form_buffer, "ana@example.com", code),
    });
    defer response.deinit();
    try std.testing.expectEqual(422, response.status());
    try std.testing.expect(response.header("Set-Cookie") == null);
    try harness.expectRows(0, "select count(*) from sessions where verified");
}

test "a code fails after 5 wrong attempts, the right one included, and after it is used" {
    const harness = try Harness.create(.{});
    defer harness.destroy();
    var cookie_buffer: CookieBuffer = undefined;
    _ = try claimAs(harness, ana_token, claimForm("ana@example.com"), &cookie_buffer);
    var code_buffer: [6]u8 = undefined;
    const code = try requestCode(harness, "ana@example.com", &code_buffer);
    var wrong_buffer: [6]u8 = undefined;
    const wrong = wrongCode(code, &wrong_buffer);
    var form_buffer: [64]u8 = undefined;
    for (0..limits.login_code_attempts_max) |_| {
        try expectStatus(harness, 422, .{
            .route = &routes.code,
            .method = .POST,
            .form = try codeForm(&form_buffer, "ana@example.com", wrong),
        });
    }
    try expectStatus(harness, 422, .{
        .route = &routes.code,
        .method = .POST,
        .form = try codeForm(&form_buffer, "ana@example.com", code),
    });
    try harness.expectRows(0, "select count(*) from sessions where verified");

    // A new code, wrong 4 times, still works; once used, it does not work again.
    var code_buffer_2: [6]u8 = undefined;
    _ = try harness.conn.exec("delete from email_outbox", .{});
    const code_2 = try requestCode(harness, "ana@example.com", &code_buffer_2);
    const wrong_2 = wrongCode(code_2, &wrong_buffer);
    for (0..limits.login_code_attempts_max - 1) |_| {
        try expectStatus(harness, 422, .{
            .route = &routes.code,
            .method = .POST,
            .form = try codeForm(&form_buffer, "ana@example.com", wrong_2),
        });
    }
    var signed_in = try harness.send(.{
        .route = &routes.code,
        .method = .POST,
        .form = try codeForm(&form_buffer, "ana@example.com", code_2),
    });
    defer signed_in.deinit();
    try std.testing.expectEqual(303, signed_in.status());
    try std.testing.expectEqualStrings("/rsvp", signed_in.header("Location").?);
    try expectStatus(harness, 422, .{
        .route = &routes.code,
        .method = .POST,
        .form = try codeForm(&form_buffer, "ana@example.com", code_2),
    });
    try harness.expectRows(1, "select count(*) from sessions where verified");
}

test "the first accepted code revokes that guest's unverified sessions and nobody else's" {
    const harness = try Harness.create(.{});
    defer harness.destroy();
    var ana_buffer: CookieBuffer = undefined;
    const ana_claimed = try claimAs(harness, ana_token, claimForm("ana@example.com"), &ana_buffer);
    var luis_buffer: CookieBuffer = undefined;
    const luis_claimed = try claimAs(
        harness,
        luis_token,
        claimForm("luis@example.com"),
        &luis_buffer,
    );

    var code_buffer: [6]u8 = undefined;
    const code = try requestCode(harness, "ana@example.com", &code_buffer);
    var form_buffer: [64]u8 = undefined;
    var signed_in = try harness.send(.{
        .route = &routes.code,
        .method = .POST,
        .form = try codeForm(&form_buffer, "ana@example.com", code),
    });
    defer signed_in.deinit();
    try std.testing.expectEqual(303, signed_in.status());
    var verified_buffer: CookieBuffer = undefined;
    const ana_verified = try signed_in.sessionCookie(&verified_buffer);

    // Ana's claim session is revoked; Luis's unverified one and Ana's new one sign in.
    try harness.expectRows(1,
        \\select count(*) from sessions
        \\where guest_id = 1 and not verified and revoked_at is not null
    );
    try harness.expectRows(
        0,
        "select count(*) from sessions where guest_id = 2 and revoked_at is not null",
    );
    try expectSignedIn(harness, ana_claimed, false);
    try expectSignedIn(harness, luis_claimed, true);
    try expectSignedIn(harness, ana_verified, true);

    // A second code accepted later leaves the first verified session alone.
    _ = try harness.conn.exec("delete from email_outbox", .{});
    const code_2 = try requestCode(harness, "ana@example.com", &code_buffer);
    try expectStatus(harness, 303, .{
        .route = &routes.code,
        .method = .POST,
        .form = try codeForm(&form_buffer, "ana@example.com", code_2),
    });
    try expectSignedIn(harness, ana_verified, true);
}

fn expectSignedIn(harness: *Harness, cookie: []const u8, expected: bool) !void {
    var response = try harness.send(.{ .route = &routes.index, .cookie = cookie });
    defer response.deinit();
    try std.testing.expectEqual(200, response.status());
    try std.testing.expectEqual(expected, response.contains("You're on the list"));
}

test "a session in a round that is not open signs nobody in and is not revoked" {
    const harness = try Harness.create(.{});
    defer harness.destroy();
    var cookie_buffer: CookieBuffer = undefined;
    const cookie = try claimAs(harness, ana_token, claimForm("ana@example.com"), &cookie_buffer);
    try expectSignedIn(harness, cookie, true);
    _ = try harness.conn.exec("update invite_rounds set opens_at = null where id = 1", .{});
    try expectSignedIn(harness, cookie, false);
    try harness.expectRows(0, "select count(*) from sessions where revoked_at is not null");
    _ = try harness.conn.exec(
        "update invite_rounds set opens_at = (now() at time zone 'utc') - interval '1 day'",
        .{},
    );
    try expectSignedIn(harness, cookie, true);
}

/// Signs `email` in with a code and returns the cookie it set.
fn signInWithCode(harness: *Harness, email: []const u8, buffer: *CookieBuffer) ![]const u8 {
    _ = try harness.conn.exec("delete from email_outbox", .{});
    var code_buffer: [6]u8 = undefined;
    const code = try requestCode(harness, email, &code_buffer);
    var form_buffer: [64]u8 = undefined;
    var response = try harness.send(.{
        .route = &routes.code,
        .method = .POST,
        .form = try codeForm(&form_buffer, email, code),
    });
    defer response.deinit();
    try std.testing.expectEqual(303, response.status());
    return response.sessionCookie(buffer);
}

test "logout revokes the cookie's session, clears the cookie, and leaves the guest's others" {
    const harness = try Harness.create(.{});
    defer harness.destroy();
    var claim_buffer: CookieBuffer = undefined;
    _ = try claimAs(harness, ana_token, claimForm("ana@example.com"), &claim_buffer);
    var cookie_buffer: CookieBuffer = undefined;
    const cookie = try signInWithCode(harness, "ana@example.com", &cookie_buffer);
    // The same guest on another device.
    var other_buffer: CookieBuffer = undefined;
    const other = try signInWithCode(harness, "ana@example.com", &other_buffer);
    var response = try harness.send(.{
        .route = &routes.logout,
        .method = .POST,
        .cookie = cookie,
    });
    defer response.deinit();
    try std.testing.expectEqual(303, response.status());
    const cleared = response.header("Set-Cookie").?;
    try std.testing.expect(std.mem.startsWith(u8, cleared, "wedding_session=;"));
    try expectSignedIn(harness, cookie, false);
    try expectSignedIn(harness, other, true);
}

test "a POST without our Origin is refused and changes nothing; with it, it goes through" {
    const harness = try Harness.create(.{});
    defer harness.destroy();
    var cookie_buffer: CookieBuffer = undefined;
    _ = try claimAs(harness, ana_token, claimForm("ana@example.com"), &cookie_buffer);
    _ = try harness.conn.exec("delete from email_outbox", .{});
    const origins = [_]@FieldType(Request, "origin"){
        .none,
        .{ .value = "null" },
        .{ .value = "https://evil.example" },
        // Our host on another scheme or port is another origin.
        .{ .value = "http://localhost:8081" },
    };
    for (origins) |origin| {
        var response = try harness.send(.{
            .route = &routes.login,
            .method = .POST,
            .form = "email=ana@example.com",
            .origin = origin,
        });
        defer response.deinit();
        try std.testing.expectEqual(403, response.status());
        try std.testing.expectEqualStrings("same-origin", response.header("Referrer-Policy").?);
    }
    try harness.expectRows(0, "select count(*) from email_outbox");
    try expectStatus(harness, 200, .{
        .route = &routes.login,
        .method = .POST,
        .form = "email=ana@example.com",
    });
    try harness.expectRows(1, "select count(*) from email_outbox");
}

// Rate limits.

test "login codes to one email: the third in 15 minutes goes, the fourth is refused, reloads too" {
    const harness = try Harness.create(.{});
    defer harness.destroy();
    var cookie_buffer: CookieBuffer = undefined;
    _ = try claimAs(harness, ana_token, claimForm("ana@example.com"), &cookie_buffer);
    // A plain form that is reloaded posts the same request again, from the same address.
    for (0..3) |_| {
        try expectStatus(harness, 200, .{
            .route = &routes.login,
            .method = .POST,
            .form = "email=ana@example.com",
        });
    }
    try expectStatus(harness, 429, .{
        .route = &routes.login,
        .method = .POST,
        .form = "email=ana@example.com",
    });
    try harness.expectRows(3, "select count(*) from email_outbox where kind = 'login_code'");
    try harness.expectRows(3, "select count(*) from login_codes");
}

test "login codes to one email: the tenth in a day goes, the eleventh is refused" {
    const harness = try Harness.create(.{});
    defer harness.destroy();
    var cookie_buffer: CookieBuffer = undefined;
    _ = try claimAs(harness, ana_token, claimForm("ana@example.com"), &cookie_buffer);
    // Nine codes sent an hour ago, from other addresses, outside the 15-minute window.
    _ = try harness.conn.exec(
        \\insert into email_outbox (kind, to_email, subject, body_text, body_html, requested_ip,
        \\  created_at)
        \\select 'login_code', 'ana@example.com', 's', 't', 'h', '198.51.100.' || n,
        \\  (now() at time zone 'utc') - interval '1 hour'
        \\from generate_series(1, 9) n
    , .{});
    try expectStatus(harness, 200, .{
        .route = &routes.login,
        .method = .POST,
        .form = "email=ana@example.com",
    });
    try expectStatus(harness, 429, .{
        .route = &routes.login,
        .method = .POST,
        .form = "email=ana@example.com",
    });
}

test "emails requested from one IP: the tenth in an hour goes, the eleventh is refused" {
    const harness = try Harness.create(.{});
    defer harness.destroy();
    // Eleven guests with an address each, so only the IP's limit is reached.
    _ = try harness.conn.exec(
        \\insert into guests (party_id, name, invited_by, email, email_verified_at)
        \\select 1, 'Guest ' || n, 'groom', 'guest' || n || '@example.com',
        \\  now() at time zone 'utc'
        \\from generate_series(1, 11) n
    , .{});
    const ip = "203.0.113.7";
    var form_buffer: [64]u8 = undefined;
    for (1..11) |n| {
        try expectStatus(harness, 200, .{
            .route = &routes.login,
            .method = .POST,
            .form = try std.fmt.bufPrint(&form_buffer, "email=guest{d}@example.com", .{n}),
            .forwarded_for = &.{ip},
        });
    }
    try expectStatus(harness, 429, .{
        .route = &routes.login,
        .method = .POST,
        .form = "email=guest11@example.com",
        .forwarded_for = &.{ip},
    });
    // A claim's confirmation counts toward the same limit.
    try expectStatus(harness, 429, .{
        .route = &routes.claim,
        .method = .POST,
        .token = ana_token,
        .form = claimForm("ana@example.com"),
        .forwarded_for = &.{ip},
    });
    // Caddy appends the address it saw, so a guest's own header in front changes nothing.
    try expectStatus(harness, 429, .{
        .route = &routes.login,
        .method = .POST,
        .form = "email=guest11@example.com",
        .forwarded_for = &.{"192.0.2.1, " ++ ip},
    });
    // Another address is not limited.
    try expectStatus(harness, 200, .{
        .route = &routes.login,
        .method = .POST,
        .form = "email=guest11@example.com",
        .forwarded_for = &.{"203.0.113.8"},
    });
    try harness.expectRows(11, "select count(*) from email_outbox");
}

test "codes committed by requests that read the clock after this one still count" {
    const harness = try Harness.create(.{});
    defer harness.destroy();
    var cookie_buffer: CookieBuffer = undefined;
    _ = try claimAs(harness, ana_token, claimForm("ana@example.com"), &cookie_buffer);
    // As if three requests read the clock after this one and took the guest's row first.
    _ = try harness.conn.exec(
        \\insert into email_outbox (kind, to_email, subject, body_text, body_html, requested_ip,
        \\  created_at)
        \\select 'login_code', 'ana@example.com', 's', 't', 'h', '198.51.100.' || n,
        \\  (now() at time zone 'utc') + interval '5 seconds'
        \\from generate_series(1, 3) n
    , .{});
    try expectStatus(harness, 429, .{
        .route = &routes.login,
        .method = .POST,
        .form = "email=ana@example.com",
    });
    try harness.expectRows(3, "select count(*) from email_outbox where kind = 'login_code'");
}

/// A `POST /login` for Ana on a thread of its own, from an address of its own.
const RacingLogin = struct {
    harness: *Harness,
    index: usize,
    status: anyerror!u16 = error.NotRun,

    fn run(racing: *RacingLogin) void {
        var ip_buffer: [16]u8 = undefined;
        const ip = std.fmt.bufPrint(&ip_buffer, "198.51.100.{d}", .{racing.index}) catch |err| {
            racing.status = err;
            return;
        };
        var response = racing.harness.send(.{
            .route = &routes.login,
            .method = .POST,
            .form = "email=ana@example.com",
            .forwarded_for = &.{ip},
        }) catch |err| {
            racing.status = err;
            return;
        };
        defer response.deinit();
        racing.status = response.status();
    }
};

test "codes asked for one email at once: three go and the rest are refused" {
    const count = limits.handler_threads_count;
    const harness = try Harness.create(.{ .slots = count });
    defer harness.destroy();
    var cookie_buffer: CookieBuffer = undefined;
    _ = try claimAs(harness, ana_token, claimForm("ana@example.com"), &cookie_buffer);
    // The log buffer is not shared between threads; at the test's log level the lines drop.
    harness.app.log_sink = null;
    var racing: [count]RacingLogin = undefined;
    var threads: [count]std.Thread = undefined;
    for (&racing, &threads, 0..) |*one, *thread, index| {
        one.* = .{ .harness = harness, .index = index };
        thread.* = try std.Thread.spawn(.{}, RacingLogin.run, .{one});
    }
    for (threads) |thread| thread.join();
    var sent: usize = 0;
    for (racing) |one| {
        const status = try one.status;
        try std.testing.expect(status == 200 or status == 429);
        if (status == 200) sent += 1;
    }
    try std.testing.expectEqual(core.rate_limit.login_codes_short.count_max, sent);
    try harness.expectRows(3, "select count(*) from email_outbox where kind = 'login_code'");
}

test "the last X-Forwarded-For line is the address that counts" {
    const harness = try Harness.create(.{});
    defer harness.destroy();
    var cookie_buffer: CookieBuffer = undefined;
    _ = try claimAs(harness, ana_token, claimForm("ana@example.com"), &cookie_buffer);
    try expectStatus(harness, 200, .{
        .route = &routes.login,
        .method = .POST,
        .form = "email=ana@example.com",
        .forwarded_for = &.{ "192.0.2.1", "203.0.113.7" },
    });
    try harness.expectRows(
        1,
        "select count(*) from email_outbox where requested_ip = '203.0.113.7'",
    );
}

test "a request whose headers fill the table gets a 431 and changes nothing" {
    const harness = try Harness.create(.{});
    defer harness.destroy();
    var cookie_buffer: CookieBuffer = undefined;
    _ = try claimAs(harness, ana_token, claimForm("ana@example.com"), &cookie_buffer);
    const before = try snapshot(harness);
    defer gpa.free(before);
    var response = try harness.send(.{
        .route = &routes.login,
        .method = .POST,
        .form = "email=ana@example.com",
        .forwarded_for = &.{"203.0.113.7"},
        .junk_headers = limits.request_headers_max,
    });
    defer response.deinit();
    try std.testing.expectEqual(431, response.status());
    try std.testing.expectEqualStrings("same-origin", response.header("Referrer-Policy").?);
    const after = try snapshot(harness);
    defer gpa.free(after);
    try std.testing.expectEqualStrings(before, after);
    try std.testing.expect(std.mem.indexOf(u8, harness.log.written(), "POST /login 431 ") != null);
}

// Forms that do not decode, and htmx.

test "a form body that does not decode is a form with no fields, on every form" {
    const harness = try Harness.create(.{});
    defer harness.destroy();
    for ([_]*const Route{ &routes.login, &routes.code }) |route| {
        try expectStatus(harness, 422, .{ .route = route, .method = .POST, .form = "email=%zz" });
    }
    // A link no guest has gives the GET's 404, byte for byte; a guest's link asks for the email.
    var get = try harness.send(.{ .route = &routes.invite, .token = missing_token });
    defer get.deinit();
    var post = try harness.send(.{
        .route = &routes.claim,
        .method = .POST,
        .token = missing_token,
        .form = "email=%zz",
    });
    defer post.deinit();
    try std.testing.expectEqualStrings(get.parsed.raw, post.parsed.raw);
    var known = try harness.send(.{
        .route = &routes.claim,
        .method = .POST,
        .token = ana_token,
        .form = "email=%zz",
    });
    defer known.deinit();
    try std.testing.expectEqual(422, known.status());
    try std.testing.expect(known.contains("Enter your email."));
    try std.testing.expect(std.mem.indexOf(u8, harness.log.written(), "error=") == null);
}

/// An htmx answer: the panel alone, never a page, and no redirect for the browser to follow.
fn expectFragment(response: *const Response, status: u16, text: []const u8) !void {
    std.testing.expectEqual(status, response.status()) catch |err| {
        std.debug.print("body:\n{s}\n", .{response.body()});
        return err;
    };
    try std.testing.expect(!response.contains("<html"));
    try std.testing.expect(response.contains(text));
    try std.testing.expect(response.header("Location") == null);
}

test "an htmx claim gets the panel alone and HX-Replace-Url: /; a refusal gets its panel" {
    const harness = try Harness.create(.{});
    defer harness.destroy();
    var claimed = try harness.send(.{
        .route = &routes.claim,
        .method = .POST,
        .token = ana_token,
        .form = claimForm("ana@example.com"),
        .htmx = true,
    });
    defer claimed.deinit();
    try expectFragment(&claimed, 200, "You're on the list");
    try std.testing.expectEqualStrings("/", claimed.header("HX-Replace-Url") orelse "");
    var cookie_buffer: CookieBuffer = undefined;
    try expectSignedIn(harness, try claimed.sessionCookie(&cookie_buffer), true);

    const Refusal = struct { token: []const u8, form: []const u8, status: u16, text: []const u8 };
    const refusals = [_]Refusal{
        .{ .token = ana_token, .form = "email=b@x.com", .status = 409, .text = "already set" },
        .{ .token = luis_token, .form = "email=ana@example.com", .status = 422, .text = "Another" },
        .{ .token = luis_token, .form = "email=", .status = 422, .text = "Enter your email." },
    };
    for (refusals) |refusal| {
        var response = try harness.send(.{
            .route = &routes.claim,
            .method = .POST,
            .token = refusal.token,
            .form = refusal.form,
            .htmx = true,
        });
        defer response.deinit();
        try expectFragment(&response, refusal.status, refusal.text);
        try std.testing.expect(response.header("HX-Replace-Url") == null);
        try std.testing.expect(response.header("Set-Cookie") == null);
    }

    // A link that works for nobody tells htmx to reload, which lands on the GET's 404.
    var missing = try harness.send(.{
        .route = &routes.claim,
        .method = .POST,
        .token = missing_token,
        .form = claimForm("sol@example.com"),
        .htmx = true,
    });
    defer missing.deinit();
    try std.testing.expectEqual(404, missing.status());
    try std.testing.expectEqualStrings("true", missing.header("HX-Refresh") orelse "");
    try std.testing.expectEqualStrings("", missing.body());
}

test "an htmx claim from an address at its limit gets the 429 panel" {
    const harness = try Harness.create(.{});
    defer harness.destroy();
    _ = try harness.conn.exec(
        \\insert into email_outbox (kind, to_email, subject, body_text, body_html, requested_ip,
        \\  created_at)
        \\select 'login_code', 'x' || n || '@example.com', 's', 't', 'h', '203.0.113.7',
        \\  now() at time zone 'utc'
        \\from generate_series(1, 10) n
    , .{});
    var response = try harness.send(.{
        .route = &routes.claim,
        .method = .POST,
        .token = ana_token,
        .form = claimForm("ana@example.com"),
        .htmx = true,
        .forwarded_for = &.{"203.0.113.7"},
    });
    defer response.deinit();
    try expectFragment(&response, 429, "Too many emails were sent from here");
}

test "an htmx sign-in gets the code panel, then HX-Redirect: /rsvp and an empty body" {
    const harness = try Harness.create(.{});
    defer harness.destroy();
    var cookie_buffer: CookieBuffer = undefined;
    _ = try claimAs(harness, ana_token, claimForm("ana@example.com"), &cookie_buffer);
    const login_request: Request = .{
        .route = &routes.login,
        .method = .POST,
        .form = "email=ana@example.com",
        .htmx = true,
    };
    var sent = try harness.send(login_request);
    defer sent.deinit();
    try expectFragment(&sent, 200, "We sent a six-digit code");
    var invalid = try harness.send(.{
        .route = &routes.login,
        .method = .POST,
        .form = "email=not-an-address",
        .htmx = true,
    });
    defer invalid.deinit();
    try expectFragment(&invalid, 422, "does not look like an email");

    var code_buffer: [6]u8 = undefined;
    const code = try harness.code("ana@example.com", &code_buffer);
    var wrong_buffer: [6]u8 = undefined;
    var form_buffer: [64]u8 = undefined;
    var wrong = try harness.send(.{
        .route = &routes.code,
        .method = .POST,
        .form = try codeForm(&form_buffer, "ana@example.com", wrongCode(code, &wrong_buffer)),
        .htmx = true,
    });
    defer wrong.deinit();
    try expectFragment(&wrong, 422, "That code is not right");
    var right = try harness.send(.{
        .route = &routes.code,
        .method = .POST,
        .form = try codeForm(&form_buffer, "ana@example.com", code),
        .htmx = true,
    });
    defer right.deinit();
    try std.testing.expectEqual(200, right.status());
    try std.testing.expectEqualStrings("/rsvp", right.header("HX-Redirect") orelse "");
    try std.testing.expectEqualStrings("", right.body());
    try std.testing.expect(right.header("Location") == null);
    try expectSignedIn(harness, try right.sessionCookie(&cookie_buffer), true);

    // Two more codes reach the limit of three; the next is the 429 panel.
    for (0..2) |_| try expectStatus(harness, 200, login_request);
    var limited = try harness.send(login_request);
    defer limited.deinit();
    try expectFragment(&limited, 429, "Too many codes were sent recently");
}

// Failures and logging.

test "a request that fills the scratch gets a 500 and one log line naming the pattern" {
    const harness = try Harness.create(.{ .scratch_bytes = 1 });
    defer harness.destroy();
    var response = try harness.send(.{ .route = &routes.invite, .token = ana_token });
    defer response.deinit();
    try std.testing.expectEqual(500, response.status());
    try std.testing.expectEqualStrings("same-origin", response.header("Referrer-Policy").?);
    const logged = harness.log.written();
    try std.testing.expectEqual(1, std.mem.count(u8, logged, "\n"));
    try std.testing.expect(std.mem.startsWith(u8, logged, "GET /i/:token 500 "));
    try std.testing.expect(std.mem.endsWith(u8, logged, "the request scratch is full\n"));
    try std.testing.expect(std.mem.indexOf(u8, logged, ana_token) == null);
}

/// A handler that sets a cookie and writes part of a page before it fails.
fn failHalfway(context: *app_module.RequestContext) !void {
    context.res.header("Set-Cookie", "wedding_session=half; Path=/");
    try context.res.writer().writeAll("<p>half a page");
    return error.Boom;
}

test "a handler that fails after setting a cookie and writing gets only the 500" {
    const harness = try Harness.create(.{});
    defer harness.destroy();
    const route: Route = .{ .pattern = "/test-fail", .needs = .nothing, .handle = failHalfway };
    var response = try harness.send(.{ .route = &route });
    defer response.deinit();
    try std.testing.expectEqual(500, response.status());
    try std.testing.expect(response.header("Set-Cookie") == null);
    try std.testing.expectEqual(1, std.mem.count(u8, response.parsed.raw, "Referrer-Policy:"));
    try std.testing.expectEqualStrings("Internal server error\n", response.body());
    try std.testing.expect(std.mem.startsWith(u8, harness.log.written(), "GET /test-fail 500 "));
}

test "a handler that fails on /i/:token logs the pattern and never the token" {
    const harness = try Harness.create(.{});
    defer harness.destroy();
    _ = try harness.conn.exec("alter table guests rename to guests_gone", .{});
    for ([_]*const Route{ &routes.invite, &routes.claim }) |route| {
        var response = try harness.send(.{
            .route = route,
            .method = if (route == &routes.invite) .GET else .POST,
            .token = ana_token,
            .form = claimForm("ana@example.com"),
        });
        defer response.deinit();
        try std.testing.expectEqual(500, response.status());
        // Nothing the handler set survives, a cookie included.
        try std.testing.expect(response.header("Set-Cookie") == null);
    }
    const logged = harness.log.written();
    try std.testing.expectEqual(2, std.mem.count(u8, logged, "\n"));
    try std.testing.expect(std.mem.startsWith(u8, logged, "GET /i/:token 500 "));
    try std.testing.expect(std.mem.indexOf(u8, logged, "\nPOST /i/:token 500 ") != null);
    try std.testing.expect(std.mem.indexOf(u8, logged, ana_token) == null);
    try std.testing.expect(std.mem.indexOf(u8, logged, "ana@example.com") == null);
}

test "the log line of a whole sign-in holds no token, email, code or cookie" {
    const harness = try Harness.create(.{});
    defer harness.destroy();
    var cookie_buffer: CookieBuffer = undefined;
    try expectStatus(harness, 200, .{ .route = &routes.invite, .token = ana_token });
    const cookie = try claimAs(harness, ana_token, claimForm("ana@example.com"), &cookie_buffer);
    var code_buffer: [6]u8 = undefined;
    const code = try requestCode(harness, "ana@example.com", &code_buffer);
    var form_buffer: [64]u8 = undefined;
    try expectStatus(harness, 303, .{
        .route = &routes.code,
        .method = .POST,
        .form = try codeForm(&form_buffer, "ana@example.com", code),
    });
    const logged = harness.log.written();
    try std.testing.expectEqual(4, std.mem.count(u8, logged, "\n"));
    const cookie_value = cookie["wedding_session=".len..];
    const secrets = [_][]const u8{ ana_token, "ana@example.com", code, cookie_value };
    for (secrets) |secret| {
        try std.testing.expect(std.mem.indexOf(u8, logged, secret) == null);
    }
    try std.testing.expect(std.mem.indexOf(u8, logged, "POST /login/code 303 ") != null);
    try std.testing.expect(std.mem.indexOf(u8, logged, " guest=1\n") != null);
}
