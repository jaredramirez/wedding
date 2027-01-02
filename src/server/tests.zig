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
const tools = @import("tools");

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

/// Round 1 opened a day ago; round 2 has not opened. Party 3 is another party in round 1, whose
/// listed guest is 4 and whose plus-one is 5. No parameters, so pg.zig sends it as one
/// simple query.
const seed_sql =
    \\insert into invite_rounds (name, opens_at) values
    \\  ('Round 1', (now() at time zone 'utc') - interval '1 day'), ('Round 2', null);
    \\insert into parties (label, round_id) values ('Rivera', 1), ('Later', 2);
    \\insert into guests (party_id, name, invited_by, invite_token) values
    \\  (1, 'Ana Rivera', 'bride', 'AAAAAAAAAAAAAAAAAAAAAA'),
    \\  (1, 'Luis Rivera', 'bride', 'BBBBBBBBBBBBBBBBBBBBBA'),
    \\  (2, 'Sol Later', 'groom', 'CCCCCCCCCCCCCCCCCCCCCA');
    \\insert into parties (label, round_id, max_plus_ones) values ('Other', 1, 1);
    \\insert into guests (party_id, name, invited_by) values (3, 'Oscar Other', 'groom');
    \\insert into guests (party_id, name, is_plus_one, rsvp) values (3, 'Olga Other', true, 'yes');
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
        harness.conn = try harness.test_db.openOwner();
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
        // As http.zig's server sets it.
        ht.res.head = request.method == .HEAD;
        if (request.url) |url| ht.url(url);
        if (request.token) |invite_token| ht.param("token", invite_token);
        if (request.id) |id| ht.param("id", id);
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
        if (request.route) |route| {
            try harness.app.dispatch(route, ht.req, ht.res);
        } else try harness.app.notFound(ht.req, ht.res);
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
    /// Null for a path no route has, which `App.notFound` answers.
    route: ?*const Route,
    method: httpz.Method = .GET,
    token: ?[]const u8 = null,
    /// The request's URL, for a route that reads its path.
    url: ?[]const u8 = null,
    /// A `/party` route's `:id`.
    id: ?[]const u8 = null,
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

    /// The header named `name` in any case, as HTTP compares names.
    fn header(response: *const Response, name: []const u8) ?[]const u8 {
        var headers = response.parsed.headers.iterator();
        while (headers.next()) |entry| {
            if (std.ascii.eqlIgnoreCase(entry.key_ptr.*, name)) return entry.value_ptr.*;
        }
        return null;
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
    try std.testing.expectEqualStrings("/", response.header("Location") orelse "");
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
    \\  coalesce((select string_agg(p::text, ';' order by id) from parties p), '') || '|' ||
    \\  coalesce((select string_agg(s::text, ';' order by id) from sessions s), '') || '|' ||
    \\  coalesce((select string_agg(c::text, ';' order by id) from login_codes c), '') || '|' ||
    \\  coalesce((select string_agg(o::text, ';' order by id) from email_outbox o), '')
;

fn snapshot(harness: *Harness) ![]u8 {
    var row = (try harness.conn.row(snapshot_sql, .{})) orelse return error.NoSnapshot;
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
    var observer = try harness.test_db.openOwner();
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
    try std.testing.expectEqualStrings(ordinary.body(), racing.body orelse "");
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
    try std.testing.expectEqualStrings("/rsvp", signed_in.header("Location") orelse "");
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
    const cleared = response.header("Set-Cookie") orelse "";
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
        const policy = response.header("Referrer-Policy") orelse "";
        try std.testing.expectEqualStrings("same-origin", policy);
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
    try std.testing.expectEqualStrings("same-origin", response.header("Referrer-Policy") orelse "");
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
    try std.testing.expectEqualStrings("same-origin", response.header("Referrer-Policy") orelse "");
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

/// The answer `dispatch` writes itself to an htmx request: text for the layout's alert, which
/// leaves the form and what was typed in it where they are.
fn expectAlert(response: *const Response, status: u16) !void {
    try std.testing.expectEqual(status, response.status());
    try std.testing.expectEqualStrings("#request-error", response.header("HX-Retarget") orelse "");
    try std.testing.expectEqualStrings("innerHTML", response.header("HX-Reswap") orelse "");
    const content_type = response.header("Content-Type") orelse "";
    try std.testing.expect(std.mem.startsWith(u8, content_type, "text/plain"));
    try std.testing.expect(response.contains("Reload the page"));
    try std.testing.expect(!response.contains("<"));
}

test "a 500 or a refused origin with htmx goes to the page's alert; without htmx it does not" {
    const harness = try Harness.create(.{});
    defer harness.destroy();
    const route: Route = .{ .pattern = "/test-fail", .needs = .nothing, .handle = failHalfway };
    var failed = try harness.send(.{ .route = &route, .htmx = true });
    defer failed.deinit();
    try expectAlert(&failed, 500);
    try std.testing.expect(failed.header("Set-Cookie") == null);
    var rivera: Rivera = .{};
    try rivera.claim(harness);
    const before = try snapshot(harness);
    defer gpa.free(before);
    var refused = try harness.send(.{
        .route = &routes.rsvp_save,
        .method = .POST,
        .form = both_answer,
        .origin = .{ .value = "https://evil.example" },
        .cookie = rivera.ana,
        .htmx = true,
    });
    defer refused.deinit();
    try expectAlert(&refused, 403);
    var plain = try harness.send(.{
        .route = &routes.rsvp_save,
        .method = .POST,
        .form = both_answer,
        .origin = .none,
        .cookie = rivera.ana,
    });
    defer plain.deinit();
    try std.testing.expectEqual(403, plain.status());
    try std.testing.expect(plain.header("HX-Retarget") == null);
    try std.testing.expectEqualStrings("Forbidden\n", plain.body());
    const after = try snapshot(harness);
    defer gpa.free(after);
    try std.testing.expectEqualStrings(before, after);
}

const request_error_cleared =
    "<p id=\"request-error\" class=\"error request-error\" role=\"alert\" " ++
    "hx-swap-oob=\"true\"></p>\n";

test "every htmx fragment ends by emptying the page's alert; a page has its one empty alert" {
    const harness = try Harness.create(.{});
    defer harness.destroy();
    var rivera: Rivera = .{};
    try rivera.claim(harness);
    // A change, a refused change, a refused plus-one, a refused email and a sign-in panel.
    const fragments = [_]Request{
        postFormHtmx(&routes.rsvp_save, rivera.ana, both_answer),
        postFormHtmx(&routes.rsvp_save, rivera.ana, "attendance-1=no&dietary-1=none&message="),
        postFormHtmx(&routes.plus_one_add, rivera.ana, "name=&dietary=none"),
        withId(postFormHtmx(&routes.member_email, rivera.ana, "email=nope"), "2"),
        .{ .route = &routes.logout, .method = .POST, .cookie = rivera.luis, .htmx = true },
    };
    for (fragments) |request| {
        var fragment = try harness.send(request);
        defer fragment.deinit();
        try std.testing.expect(std.mem.endsWith(u8, fragment.body(), request_error_cleared));
        const alerts = std.mem.count(u8, fragment.body(), "id=\"request-error\"");
        try std.testing.expectEqual(1, alerts);
    }
    // A whole page, plain or asked for by htmx history, has the layout's alert and no other.
    const pages = [_]Request{
        .{ .route = &routes.rsvp_page, .cookie = rivera.ana },
        .{ .route = &routes.rsvp_page, .cookie = rivera.ana, .htmx = true },
        postForm(&routes.rsvp_save, rivera.ana, "message="),
    };
    for (pages) |request| {
        var page = try harness.send(request);
        defer page.deinit();
        try std.testing.expectEqual(1, std.mem.count(u8, page.body(), "id=\"request-error\""));
        try std.testing.expect(!page.contains("hx-swap-oob"));
    }
    // An answer with no body loads a page, so it gets nothing added.
    var signed_out = try harness.send(postFormHtmx(&routes.rsvp_save, "", both_answer));
    defer signed_out.deinit();
    try std.testing.expectEqualStrings("/", signed_out.header("HX-Redirect") orelse "");
    try std.testing.expectEqualStrings("", signed_out.body());
}

test "no page or fragment is stored by the browser; static files and the calendar keep theirs" {
    const harness = try Harness.create(.{});
    defer harness.destroy();
    var rivera: Rivera = .{};
    try rivera.claim(harness);
    const html_requests = [_]Request{
        .{ .route = &routes.index },
        .{ .route = &routes.rsvp_page, .cookie = rivera.ana },
        .{ .route = &routes.rsvp_page, .cookie = rivera.ana, .htmx = true },
        withId(postFormHtmx(&routes.member_email, rivera.ana, "email=nope"), "2"),
        // A path no route has, answered by `App.notFound`.
        .{ .route = null, .url = "/nowhere" },
    };
    for (html_requests) |request| {
        var response = try harness.send(request);
        defer response.deinit();
        const content_type = response.header("Content-Type") orelse "";
        try std.testing.expect(std.mem.startsWith(u8, content_type, "text/html"));
        try std.testing.expectEqualStrings("no-store", response.header("Cache-Control") orelse "");
    }
    const Kept = struct { request: Request, cache_control: ?[]const u8 };
    const kept = [_]Kept{
        // A HEAD, since the harness cannot read a chunked body back. A dev build's.
        .{
            .request = .{
                .route = &routes.static_files,
                .method = .HEAD,
                .url = "/static/css/site.css",
            },
            .cache_control = "no-cache",
        },
        .{ .request = .{ .route = &routes.calendar }, .cache_control = null },
    };
    for (kept) |case| {
        var response = try harness.send(case.request);
        defer response.deinit();
        try std.testing.expectEqual(200, response.status());
        try std.testing.expectEqual(null, std.mem.find(u8, response.parsed.raw, "no-store"));
        if (case.cache_control) |expected| {
            const cache_control = response.header("Cache-Control") orelse "";
            try std.testing.expectEqualStrings(expected, cache_control);
        } else try std.testing.expect(response.header("Cache-Control") == null);
    }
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

// RSVP.

/// Party 3's listed guest and plus-one, whom no `/party` route of party 1's guests may touch.
const oscar_id = "4";
const olga_id = "5";

/// Ana's and Luis's cookies, each from claiming their own link: an unverified session, which
/// may RSVP at once.
const Rivera = struct {
    ana_buffer: CookieBuffer = undefined,
    luis_buffer: CookieBuffer = undefined,
    ana: []const u8 = "",
    luis: []const u8 = "",

    fn claim(rivera: *Rivera, harness: *Harness) !void {
        rivera.ana = try claimAs(harness, ana_token, claimForm(
            "ana@example.com",
        ), &rivera.ana_buffer);
        rivera.luis = try claimAs(
            harness,
            luis_token,
            claimForm("luis@example.com"),
            &rivera.luis_buffer,
        );
    }
};

const both_answer =
    "attendance-1=yes&dietary-1=vegetarian&attendance-2=no&dietary-2=gluten_free" ++
    "&message=See+you+%3Cthere%3E";
/// What a refused `both_answer` shows as it was sent, none of it what the seed holds.
const both_answer_kept = [_][]const u8{
    "name=\"attendance-2\" value=\"no\" checked",
    "<option value=\"vegetarian\" selected>",
    ">See you &lt;there&gt;</textarea>",
};

/// A plain form that changed something goes back to the page.
fn expectBackToPage(response: *const Response) !void {
    std.testing.expectEqual(303, response.status()) catch |err| {
        std.debug.print("body:\n{s}\n", .{response.body()});
        return err;
    };
    try std.testing.expectEqualStrings("/rsvp", response.header("Location") orelse "");
}

/// A page, with the layout, for a plain form that was refused.
fn expectPage(response: *const Response, status: u16, text: []const u8) !void {
    std.testing.expectEqual(status, response.status()) catch |err| {
        std.debug.print("body:\n{s}\n", .{response.body()});
        return err;
    };
    try std.testing.expect(std.mem.startsWith(u8, response.body(), "<!doctype html>"));
    try std.testing.expect(response.contains(text));
    try std.testing.expect(response.header("Location") == null);
}

fn postForm(route: *const Route, cookie: []const u8, form: []const u8) Request {
    return .{ .route = route, .method = .POST, .cookie = cookie, .form = form };
}

fn postFormHtmx(route: *const Route, cookie: []const u8, form: []const u8) Request {
    return .{ .route = route, .method = .POST, .cookie = cookie, .form = form, .htmx = true };
}

fn withId(request: Request, id: []const u8) Request {
    var with = request;
    with.id = id;
    return with;
}

test "GET /rsvp sends a visitor who is not signed in to /, and shows a guest their own party" {
    const harness = try Harness.create(.{});
    defer harness.destroy();
    var signed_out = try harness.send(.{ .route = &routes.rsvp_page });
    defer signed_out.deinit();
    try std.testing.expectEqual(303, signed_out.status());
    try std.testing.expectEqualStrings("/", signed_out.header("Location") orelse "");
    var rivera: Rivera = .{};
    try rivera.claim(harness);
    // Even with `HX-Request`, as htmx sends when it restores history, a GET gets the page.
    var page = try harness.send(.{
        .route = &routes.rsvp_page,
        .cookie = rivera.ana,
        .htmx = true,
    });
    defer page.deinit();
    try expectPage(&page, 200, "<legend>Ana Rivera</legend>");
    try std.testing.expect(page.contains("<legend>Luis Rivera</legend>"));
    try std.testing.expect(!page.contains("Oscar"));
    try std.testing.expect(!page.contains("Sol Later"));
    // Party 1 may bring no plus-ones, so the page has no plus-ones part.
    try std.testing.expect(!page.contains("plus-one"));
    // From her link alone, the Emails section offers Ana only her own row.
    try std.testing.expect(page.contains("action=\"/party/members/1/email\""));
    try std.testing.expect(!page.contains("action=\"/party/members/2/email\""));
}

test "two members signed in apart see each other's answers, plain and with htmx" {
    const harness = try Harness.create(.{});
    defer harness.destroy();
    var rivera: Rivera = .{};
    try rivera.claim(harness);
    var saved = try harness.send(postForm(&routes.rsvp_save, rivera.ana, both_answer));
    defer saved.deinit();
    try expectBackToPage(&saved);
    try harness.expectRows(1, "select count(*) from guests where id = 1 and rsvp = 'yes' " ++
        "and dietary = 'vegetarian'");
    try harness.expectRows(1, "select count(*) from parties where id = 1 " ++
        "and message = 'See you <there>' and rsvp_updated_at is not null");
    var seen = try harness.send(.{ .route = &routes.rsvp_page, .cookie = rivera.luis });
    defer seen.deinit();
    try expectPage(&seen, 200, "name=\"attendance-1\" value=\"yes\" checked>");
    try std.testing.expect(seen.contains("name=\"attendance-2\" value=\"no\" checked>"));
    try std.testing.expect(seen.contains("dir=\"auto\">See you &lt;there&gt;</textarea>"));

    // Luis answers with htmx, and gets the answers section alone.
    const luis_answer = "attendance-1=yes&dietary-1=vegetarian&attendance-2=yes" ++
        "&dietary-2=none&message=";
    var swapped = try harness.send(postFormHtmx(&routes.rsvp_save, rivera.luis, luis_answer));
    defer swapped.deinit();
    try expectFragment(&swapped, 200, "Your answers were saved.");
    try std.testing.expect(std.mem.startsWith(u8, swapped.body(), "<h2>Who's coming</h2>"));
    try std.testing.expect(swapped.contains("name=\"attendance-2\" value=\"yes\" checked>"));
    var seen_again = try harness.send(.{ .route = &routes.rsvp_page, .cookie = rivera.ana });
    defer seen_again.deinit();
    try expectPage(&seen_again, 200, "name=\"attendance-2\" value=\"yes\" checked>");
    try std.testing.expect(seen_again.contains("dir=\"auto\"></textarea>"));
    try harness.expectRows(1, "select count(*) from parties where id = 1 and message = ''");
}

test "a save that leaves out a member, names a plus-one or another party's guest changes nothing" {
    const harness = try Harness.create(.{});
    defer harness.destroy();
    var rivera: Rivera = .{};
    try rivera.claim(harness);
    const before = try snapshot(harness);
    defer gpa.free(before);
    // `kept`: what the refused page shows as it was typed, not as it was saved.
    const Refused = struct { form: []const u8, text: []const u8, kept: []const []const u8 = &.{} };
    const refused = [_]Refused{
        .{
            .form = "attendance-1=no&dietary-1=gluten_free&message=hi",
            .text = "Choose an answer",
            .kept = &.{
                "name=\"attendance-1\" value=\"no\" checked>",
                "<option value=\"gluten_free\" selected>",
                ">hi</textarea>",
            },
        },
        .{
            .form = both_answer ++ "&attendance-5=yes&dietary-5=none",
            .text = "out of date",
            .kept = &both_answer_kept,
        },
        .{
            .form = both_answer ++ "&attendance-4=yes&dietary-4=none",
            .text = "out of date",
            .kept = &both_answer_kept,
        },
        // A form that does not parse: a bad choice, and no message field.
        .{
            .form = "attendance-1=maybe&dietary-1=none&attendance-2=no&dietary-2=none&message=",
            .text = "Choose one of the answers shown.",
            .kept = &.{"name=\"attendance-2\" value=\"no\" checked>"},
        },
        .{
            .form = "attendance-1=no&dietary-1=none&attendance-2=no&dietary-2=none",
            .text = "out of date",
        },
        .{ .form = "message=%zz", .text = "out of date" },
    };
    for (refused) |case| {
        var page = try harness.send(postForm(&routes.rsvp_save, rivera.ana, case.form));
        defer page.deinit();
        try expectPage(&page, 422, case.text);
        var fragment = try harness.send(postFormHtmx(&routes.rsvp_save, rivera.ana, case.form));
        defer fragment.deinit();
        try expectFragment(&fragment, 422, case.text);
        for (case.kept) |kept| {
            try std.testing.expect(page.contains(kept));
            try std.testing.expect(fragment.contains(kept));
        }
    }
    const after = try snapshot(harness);
    defer gpa.free(after);
    try std.testing.expectEqualStrings(before, after);
}

test "a refused message comes back as it was typed, with the answers as they were chosen" {
    const harness = try Harness.create(.{});
    defer harness.destroy();
    var rivera: Rivera = .{};
    try rivera.claim(harness);
    const before = try snapshot(harness);
    defer gpa.free(before);
    // A control character pasted into the message.
    const form = "attendance-1=no&dietary-1=gluten_free&attendance-2=yes&dietary-2=none" ++
        "&message=Hi%01there";
    var fragment = try harness.send(postFormHtmx(&routes.rsvp_save, rivera.ana, form));
    defer fragment.deinit();
    try expectFragment(&fragment, 422, "The message has a character we can");
    try std.testing.expect(fragment.contains("dir=\"auto\" aria-invalid=\"true\" " ++
        "aria-describedby=\"message-error\">Hi\x01there</textarea>"));
    try std.testing.expect(fragment.contains("name=\"attendance-1\" value=\"no\" checked>"));
    try std.testing.expect(fragment.contains("<option value=\"gluten_free\" selected>"));
    var long_form: std.Io.Writer.Allocating = .init(gpa);
    defer long_form.deinit();
    try long_form.writer.writeAll("attendance-1=yes&dietary-1=none&attendance-2=yes" ++
        "&dietary-2=none&message=");
    try long_form.writer.splatByteAll('m', limits.message_bytes_max + 1);
    var page = try harness.send(postForm(&routes.rsvp_save, rivera.ana, long_form.written()));
    defer page.deinit();
    try expectPage(&page, 422, "That message is too long.");
    const after = try snapshot(harness);
    defer gpa.free(after);
    try std.testing.expectEqualStrings(before, after);
}

fn setPlusOnesLimit(harness: *Harness, max_plus_ones: u8) !void {
    _ = try harness.conn.exec("update parties set max_plus_ones = $1 where id = 1", .{
        @as(i32, max_plus_ones),
    });
}

/// The id of party 1's newest plus-one, as text for a path.
fn newestPlusOne(harness: *Harness, buffer: *[20]u8) ![]const u8 {
    var row = (try harness.conn.row(
        "select id from guests where party_id = 1 and is_plus_one order by id desc limit 1",
        .{},
    )) orelse return error.NoPlusOne;
    defer row.deinit() catch |err| std.debug.print("row: {t}\n", .{err});
    return std.fmt.bufPrint(buffer, "{d}", .{try row.get(i64, 0)});
}

test "a plus-one is added, changed and removed, by a plain form and with htmx" {
    const harness = try Harness.create(.{});
    defer harness.destroy();
    try setPlusOnesLimit(harness, 2);
    var rivera: Rivera = .{};
    try rivera.claim(harness);
    var added = try harness.send(postForm(
        &routes.plus_one_add,
        rivera.ana,
        "name=Sam+Lee&dietary=none",
    ));
    defer added.deinit();
    try expectBackToPage(&added);
    var swapped = try harness.send(postFormHtmx(
        &routes.plus_one_add,
        rivera.luis,
        "name=Jo&dietary=vegetarian",
    ));
    defer swapped.deinit();
    try expectFragment(&swapped, 200, "The plus-one was added.");
    try std.testing.expect(std.mem.startsWith(u8, swapped.body(), "<h2>Plus-ones</h2>"));
    var id_buffer: [20]u8 = undefined;
    const jo = try newestPlusOne(harness, &id_buffer);
    // The swapped-in section already holds the new plus-one's own forms.
    var action_buffer: [64]u8 = undefined;
    try std.testing.expect(swapped.contains(try std.fmt.bufPrint(
        &action_buffer,
        "action=\"/party/plus-ones/{s}/remove\"",
        .{jo},
    )));
    try std.testing.expect(swapped.contains("Your party has added every plus-one"));
    try harness.expectRows(1, "select count(*) from guests where is_plus_one and party_id = 1 " ++
        "and name = 'Jo' and dietary = 'vegetarian' and rsvp = 'yes' and email is null");

    var changed = try harness.send(withId(postForm(
        &routes.plus_one_update,
        rivera.ana,
        "name=Jo+Park&dietary=gluten_free",
    ), jo));
    defer changed.deinit();
    try expectBackToPage(&changed);
    var changed_htmx = try harness.send(withId(postFormHtmx(
        &routes.plus_one_update,
        rivera.luis,
        "name=Jo+P&dietary=none",
    ), jo));
    defer changed_htmx.deinit();
    try expectFragment(&changed_htmx, 200, "The plus-one was saved.");
    try std.testing.expect(changed_htmx.contains("value=\"Jo P\">"));
    try harness.expectRows(
        1,
        "select count(*) from guests where name = 'Jo P' and dietary = 'none'",
    );

    var removed = try harness.send(withId(postForm(&routes.plus_one_remove, rivera.ana, ""), jo));
    defer removed.deinit();
    try expectBackToPage(&removed);
    var sam_buffer: [20]u8 = undefined;
    const sam = try newestPlusOne(harness, &sam_buffer);
    var removed_htmx = try harness.send(withId(postFormHtmx(
        &routes.plus_one_remove,
        rivera.luis,
        "",
    ), sam));
    defer removed_htmx.deinit();
    try expectFragment(&removed_htmx, 200, "The plus-one was removed.");
    try std.testing.expect(removed_htmx.contains("Plus-ones your party can still add: 2."));
    try harness.expectRows(0, "select count(*) from guests where is_plus_one and party_id = 1");
}

test "a refused plus-one form changes nothing and comes back as it was typed" {
    const harness = try Harness.create(.{});
    defer harness.destroy();
    try setPlusOnesLimit(harness, 2);
    var rivera: Rivera = .{};
    try rivera.claim(harness);
    try expectStatus(harness, 303, postForm(
        &routes.plus_one_add,
        rivera.ana,
        "name=Sam&dietary=none",
    ));
    var id_buffer: [20]u8 = undefined;
    const sam = try newestPlusOne(harness, &id_buffer);
    const before = try snapshot(harness);
    defer gpa.free(before);
    const Refused = struct { form: []const u8, text: []const u8, typed: []const u8 };
    const refused = [_]Refused{
        .{ .form = "name=+&dietary=none", .text = "Enter their name.", .typed = "value=\" \"" },
        .{
            .form = "name=ana+RIVERA&dietary=vegetarian",
            .text = "already has that name",
            .typed = "value=\"ana RIVERA\"",
        },
        .{
            .form = "name=Jo%E2%80%8B&dietary=none",
            .text = "a character we can",
            .typed = "value=\"Jo\u{200b}\"",
        },
        .{
            .form = "name=Jo&dietary=vegan",
            .text = "Choose one of the dietary needs",
            .typed = "value=\"Jo\"",
        },
        .{ .form = "name=%zz", .text = "Enter their name.", .typed = "value=\"\"" },
    };
    for (refused) |case| {
        for ([_]Request{
            postForm(&routes.plus_one_add, rivera.ana, case.form),
            withId(postForm(&routes.plus_one_update, rivera.ana, case.form), sam),
        }) |plain| {
            var page = try harness.send(plain);
            defer page.deinit();
            try expectPage(&page, 422, case.text);
            try std.testing.expect(page.contains(case.typed));
            var htmx_request = plain;
            htmx_request.htmx = true;
            var fragment = try harness.send(htmx_request);
            defer fragment.deinit();
            try expectFragment(&fragment, 422, case.text);
            try std.testing.expect(fragment.contains(case.typed));
        }
    }
    const after = try snapshot(harness);
    defer gpa.free(after);
    try std.testing.expectEqualStrings(before, after);
}

test "a party at its limit adds no plus-one, and one allowed none sees no plus-ones part" {
    const harness = try Harness.create(.{});
    defer harness.destroy();
    var rivera: Rivera = .{};
    try rivera.claim(harness);
    try expectStatus(harness, 422, postForm(
        &routes.plus_one_add,
        rivera.ana,
        "name=Sam&dietary=none",
    ));
    try harness.expectRows(0, "select count(*) from guests where party_id = 1 and is_plus_one");
    try setPlusOnesLimit(harness, 1);
    try expectStatus(harness, 303, postForm(
        &routes.plus_one_add,
        rivera.ana,
        "name=Sam&dietary=none",
    ));
    const before = try snapshot(harness);
    defer gpa.free(before);
    var page = try harness.send(postForm(
        &routes.plus_one_add,
        rivera.luis,
        "name=Jo&dietary=none",
    ));
    defer page.deinit();
    try expectPage(&page, 422, "Your party has added every plus-one its invitation allows.");
    try std.testing.expect(!page.contains("Add a plus-one"));
    var fragment = try harness.send(postFormHtmx(
        &routes.plus_one_add,
        rivera.luis,
        "name=Jo&dietary=none",
    ));
    defer fragment.deinit();
    try expectFragment(&fragment, 422, "role=\"alert\">Your party has added every plus-one");
    const after = try snapshot(harness);
    defer gpa.free(after);
    try std.testing.expectEqualStrings(before, after);
    // A limit lowered below what the party added keeps its plus-ones on the page.
    try setPlusOnesLimit(harness, 0);
    var lowered = try harness.send(.{ .route = &routes.rsvp_page, .cookie = rivera.ana });
    defer lowered.deinit();
    try expectPage(&lowered, 200, "Remove Sam");
    try std.testing.expect(!lowered.contains("Add a plus-one"));
}

/// A request on a thread of its own, its status kept for the test.
const Racing = struct {
    harness: *Harness,
    request: Request,
    done: std.atomic.Value(bool) = .init(false),
    status: anyerror!u16 = error.NotRun,
    body: ?[]u8 = null,

    fn run(racing: *Racing) void {
        defer racing.done.store(true, .release);
        var response = racing.harness.send(racing.request) catch |err| {
            racing.status = err;
            return;
        };
        defer response.deinit();
        racing.status = response.status();
        racing.body = gpa.dupe(u8, response.body()) catch null;
    }
};

test "a plus-one added while another is being added waits for it, and is refused at the limit" {
    const harness = try Harness.create(.{});
    defer harness.destroy();
    try setPlusOnesLimit(harness, 1);
    var rivera: Rivera = .{};
    try rivera.claim(harness);
    // Another member's add, as its transaction holds it: the party's row locked, its plus-one
    // written and not yet committed.
    var holder = try harness.test_db.open();
    defer holder.deinit();
    try holder.begin();
    _ = try holder.exec("select id from parties where id = 1 for no key update", .{});
    _ = try holder.exec("insert into guests (party_id, name, is_plus_one, rsvp) " ++
        "values (1, 'Sam', true, 'yes')", .{});
    var racing: Racing = .{
        .harness = harness,
        .request = postForm(&routes.plus_one_add, rivera.luis, "name=Jo&dietary=none"),
    };
    const thread = try std.Thread.spawn(.{}, Racing.run, .{&racing});
    var observer = try harness.test_db.openOwner();
    defer observer.deinit();
    const waited = db.testing.waitUntilBlockedOrDone(&observer, &racing.done);
    try holder.commit();
    thread.join();
    try waited;
    defer if (racing.body) |body| gpa.free(body);
    try std.testing.expectEqual(422, try racing.status);
    try std.testing.expect(std.mem.indexOf(u8, racing.body orelse "", "every plus-one") != null);
    try harness.expectRows(1, "select count(*) from guests where party_id = 1 and is_plus_one");
}

/// How a request sent while another transaction held a change to the party ended.
const Raced = struct {
    /// It was waiting on a lock when the other transaction committed.
    waited: bool,
    status: u16,
    body: []u8,
};

/// Runs `holder_sql` in one transaction of its own, sends `request` while it is open, and
/// commits it once the request waits on a lock or has ended. The caller frees `body`.
fn raceAgainst(harness: *Harness, holder_sql: []const []const u8, request: Request) !Raced {
    var holder = try harness.test_db.open();
    defer holder.deinit();
    try holder.begin();
    for (holder_sql) |sql| _ = try holder.exec(sql, .{});
    var racing: Racing = .{ .harness = harness, .request = request };
    const thread = try std.Thread.spawn(.{}, Racing.run, .{&racing});
    var observer = try harness.test_db.openOwner();
    defer observer.deinit();
    const waited = db.testing.waitUntilBlockedOrDone(&observer, &racing.done);
    const still_running = !racing.done.load(.acquire);
    try holder.commit();
    thread.join();
    try waited;
    errdefer if (racing.body) |body| gpa.free(body);
    const body = racing.body orelse return error.NoBody;
    return .{ .waited = still_running, .status = try racing.status, .body = body };
}

/// Adds a plus-one named Sam to party 1 and returns its id, as text for a path.
fn addSam(harness: *Harness, cookie: []const u8, buffer: *[20]u8) ![]const u8 {
    try setPlusOnesLimit(harness, 1);
    var added = try harness.send(postForm(&routes.plus_one_add, cookie, "name=Sam&dietary=none"));
    defer added.deinit();
    try expectBackToPage(&added);
    return newestPlusOne(harness, buffer);
}

test "a save waits for a change to the party in flight, even one to a row it does not write" {
    const harness = try Harness.create(.{});
    defer harness.destroy();
    var rivera: Rivera = .{};
    try rivera.claim(harness);
    var id_buffer: [20]u8 = undefined;
    _ = try addSam(harness, rivera.ana, &id_buffer);
    // Another member renaming the plus-one: its row locked, the change not yet committed.
    const raced = try raceAgainst(
        harness,
        &.{"update guests set name = 'Jo' where party_id = 1 and is_plus_one"},
        postForm(&routes.rsvp_save, rivera.luis, both_answer),
    );
    defer gpa.free(raced.body);
    try std.testing.expect(raced.waited);
    try std.testing.expectEqual(303, raced.status);
    try harness.expectRows(1, "select count(*) from guests where id = 2 and rsvp = 'no'");
}

test "a plus-one changed or removed while another member removes it gets the 404" {
    const changes = [_]struct { route: *const Route, form: []const u8 }{
        .{ .route = &routes.plus_one_update, .form = "name=Jo&dietary=none" },
        .{ .route = &routes.plus_one_remove, .form = "" },
    };
    for (changes) |change| {
        const harness = try Harness.create(.{});
        defer harness.destroy();
        var rivera: Rivera = .{};
        try rivera.claim(harness);
        var id_buffer: [20]u8 = undefined;
        const sam = try addSam(harness, rivera.ana, &id_buffer);
        // The other member's removal as it holds it: the party's rows locked, Sam deleted.
        const raced = try raceAgainst(
            harness,
            &.{
                "select id from parties where id = 1 for no key update",
                "delete from guests where party_id = 1 and is_plus_one",
            },
            withId(postForm(change.route, rivera.luis, change.form), sam),
        );
        defer gpa.free(raced.body);
        try std.testing.expect(raced.waited);
        try std.testing.expectEqual(404, raced.status);
        try harness.expectRows(0, "select count(*) from guests where party_id = 1 and is_plus_one");
    }
}

test "an email set while its guest confirms it is refused as confirmed, and stays theirs" {
    const harness = try Harness.create(.{});
    defer harness.destroy();
    var rivera: Rivera = .{};
    try rivera.claim(harness);
    var cookie_buffer: CookieBuffer = undefined;
    const ana = try signInWithCode(harness, "ana@example.com", &cookie_buffer);
    // Luis's code accepted: his row locked, his email confirmed, not yet committed.
    const raced = try raceAgainst(
        harness,
        &.{"update guests set email_verified_at = now() where id = 2"},
        withId(postForm(&routes.member_email, ana, "email=new%40example.com"), "2"),
    );
    defer gpa.free(raced.body);
    try std.testing.expect(raced.waited);
    try std.testing.expectEqual(422, raced.status);
    try std.testing.expect(std.mem.indexOf(u8, raced.body, "This email is confirmed") != null);
    try harness.expectRows(1, "select count(*) from guests " ++
        "where id = 2 and email = 'luis@example.com' and email_verified_at is not null");
}

test "plus-ones added by many members at the same moment do not pass the limit" {
    const count = limits.handler_threads_count;
    const harness = try Harness.create(.{ .slots = count });
    defer harness.destroy();
    try setPlusOnesLimit(harness, 2);
    var rivera: Rivera = .{};
    try rivera.claim(harness);
    // The log buffer is not shared between threads; at the test's log level the lines drop.
    harness.app.log_sink = null;
    var forms_buffer: [count][32]u8 = undefined;
    var racing: [count]Racing = undefined;
    var threads: [count]std.Thread = undefined;
    for (&racing, &threads, &forms_buffer, 0..) |*one, *thread, *form, index| {
        const cookie = if (index % 2 == 0) rivera.ana else rivera.luis;
        const body = try std.fmt.bufPrint(form, "name=Guest+{d}&dietary=none", .{index});
        one.* = .{ .harness = harness, .request = postForm(&routes.plus_one_add, cookie, body) };
        thread.* = try std.Thread.spawn(.{}, Racing.run, .{one});
    }
    for (threads) |thread| thread.join();
    var added: usize = 0;
    for (&racing) |*one| {
        defer if (one.body) |body| gpa.free(body);
        const status = try one.status;
        try std.testing.expect(status == 303 or status == 422);
        if (status == 303) added += 1;
    }
    try std.testing.expectEqual(2, added);
    try harness.expectRows(2, "select count(*) from guests where party_id = 1 and is_plus_one");
}

/// The session Ana gets from claiming her link, with Luis left with no email.
fn claimAna(harness: *Harness, buffer: *CookieBuffer) ![]const u8 {
    return claimAs(harness, ana_token, claimForm("ana@example.com"), buffer);
}

/// Ana claims her link and then signs in with a code, as a member must before setting another
/// member's email. Returns the cookie of the session the code made.
fn verifiedAna(harness: *Harness, buffer: *CookieBuffer) ![]const u8 {
    var claim_buffer: CookieBuffer = undefined;
    _ = try claimAna(harness, &claim_buffer);
    return signInWithCode(harness, "ana@example.com", buffer);
}

test "a member's email is added and corrected until confirmed, and nothing is sent to it" {
    const harness = try Harness.create(.{});
    defer harness.destroy();
    var cookie_buffer: CookieBuffer = undefined;
    const ana = try verifiedAna(harness, &cookie_buffer);
    var none = try harness.send(.{ .route = &routes.rsvp_page, .cookie = ana });
    defer none.deinit();
    try expectPage(&none, 200, "<label for=\"email-2\">Luis Rivera</label>\n<input");
    try std.testing.expect(none.contains(">Add email</button>"));
    const outbox_before = try countRows(&harness.conn, "select count(*) from email_outbox");

    var added = try harness.send(withId(
        postForm(&routes.member_email, ana, "email=Luis%40Example.com"),
        "2",
    ));
    defer added.deinit();
    try expectBackToPage(&added);
    try harness.expectRows(1, "select count(*) from guests where id = 2 " ++
        "and email = 'luis@example.com' and email_verified_at is null");
    var unverified = try harness.send(.{ .route = &routes.rsvp_page, .cookie = ana });
    defer unverified.deinit();
    try expectPage(&unverified, 200, "Not confirmed yet.");
    try std.testing.expect(unverified.contains("value=\"luis@example.com\""));

    var corrected = try harness.send(withId(
        postFormHtmx(&routes.member_email, ana, "email=luis2%40example.com"),
        "2",
    ));
    defer corrected.deinit();
    try expectFragment(&corrected, 200, "The email was saved.");
    try std.testing.expect(std.mem.startsWith(u8, corrected.body(), "<h2>Emails</h2>"));
    try std.testing.expect(corrected.contains("value=\"luis2@example.com\""));
    try harness.expectRows(
        1,
        "select count(*) from guests where id = 2 and email = 'luis2@example.com'",
    );
    try harness.expectRows(outbox_before, "select count(*) from email_outbox");

    // Once Luis signs in with a code, the email is his and stays. Ana's own is set back to
    // unconfirmed, so her row still has a form for the refusals below.
    _ = try harness.conn.exec("update guests set email_verified_at = now() where id = 2", .{});
    _ = try harness.conn.exec("update guests set email_verified_at = null where id = 1", .{});
    const before = try snapshot(harness);
    defer gpa.free(before);
    var fixed = try harness.send(.{ .route = &routes.rsvp_page, .cookie = ana });
    defer fixed.deinit();
    try expectPage(&fixed, 200, "<strong>Luis Rivera</strong> has confirmed their email");
    try std.testing.expect(!fixed.contains("action=\"/party/members/2/email\""));
    const Refused = struct {
        id: []const u8,
        form: []const u8,
        text: []const u8,
        typed: []const u8,
    };
    const refused = [_]Refused{
        .{
            .id = "2",
            .form = "email=new%40example.com",
            .text = "This email is confirmed",
            .typed = "signs in with it.\n<p class=\"error\" role=\"alert\">This email",
        },
        .{
            .id = "1",
            .form = "email=luis2%40example.com",
            .text = "Another guest already uses",
            .typed = "value=\"luis2@example.com\"",
        },
        .{
            .id = "1",
            .form = "email=nope",
            .text = "does not look like an email",
            .typed = "value=\"nope\"",
        },
        .{ .id = "1", .form = "email=", .text = "Enter an email.", .typed = "value=\"\"" },
        .{ .id = "1", .form = "email=%zz", .text = "Enter an email.", .typed = "value=\"\"" },
    };
    for (refused) |case| {
        const plain = withId(postForm(&routes.member_email, ana, case.form), case.id);
        var page = try harness.send(plain);
        defer page.deinit();
        expectPage(&page, 422, case.text) catch |err| {
            std.debug.print("case: {s} {s}\n{s}\n", .{ case.id, case.form, page.body() });
            return err;
        };
        try std.testing.expect(page.contains(case.typed));
        var htmx_request = plain;
        htmx_request.htmx = true;
        var fragment = try harness.send(htmx_request);
        defer fragment.deinit();
        try expectFragment(&fragment, 422, case.text);
        try std.testing.expect(fragment.contains(case.typed));
    }
    const after = try snapshot(harness);
    defer gpa.free(after);
    try std.testing.expectEqualStrings(before, after);
}

test "a session from a link alone sets its own email, and another member's is refused with 403" {
    const harness = try Harness.create(.{});
    defer harness.destroy();
    var rivera: Rivera = .{};
    try rivera.claim(harness);
    const before = try snapshot(harness);
    defer gpa.free(before);
    // A form that parses and one that does not get the same refusal, since the session is
    // judged before the form, as the round and the id are.
    for ([_][]const u8{ "email=ana.takes.over%40example.com", "email=nope" }) |form| {
        const plain = withId(postForm(&routes.member_email, rivera.ana, form), "2");
        var page = try harness.send(plain);
        defer page.deinit();
        try expectPage(&page, 403, "Only someone who has signed in with a code can add");
        try std.testing.expect(page.contains("<html"));
        var htmx_request = plain;
        htmx_request.htmx = true;
        var fragment = try harness.send(htmx_request);
        defer fragment.deinit();
        try expectFragment(&fragment, 403, "Only someone who has signed in with a code can add");
        try std.testing.expect(std.mem.startsWith(u8, fragment.body(), "<h2>Emails</h2>"));
        try std.testing.expect(fragment.contains("action=\"/login\""));
    }
    const after = try snapshot(harness);
    defer gpa.free(after);
    try std.testing.expectEqualStrings(before, after);
    // Her own email is hers to correct, plain and with htmx.
    try expectStatus(harness, 303, withId(
        postForm(&routes.member_email, rivera.ana, "email=ana.r%40example.com"),
        "1",
    ));
    var own = try harness.send(withId(
        postFormHtmx(&routes.member_email, rivera.ana, "email=ana.s%40example.com"),
        "1",
    ));
    defer own.deinit();
    try expectFragment(&own, 200, "The email was saved.");
    try harness.expectRows(1, "select count(*) from guests where id = 1 " ++
        "and email = 'ana.s@example.com'");
    // Signed in with a code, she may set Luis's, plain and with htmx.
    var cookie_buffer: CookieBuffer = undefined;
    const ana = try signInWithCode(harness, "ana.s@example.com", &cookie_buffer);
    try expectStatus(harness, 303, withId(
        postForm(&routes.member_email, ana, "email=luis.r%40example.com"),
        "2",
    ));
    var verified = try harness.send(withId(
        postFormHtmx(&routes.member_email, ana, "email=luis.s%40example.com"),
        "2",
    ));
    defer verified.deinit();
    try expectFragment(&verified, 200, "The email was saved.");
    try harness.expectRows(1, "select count(*) from guests where id = 2 " ++
        "and email = 'luis.s@example.com' and email_verified_at is null");
}

test "a page for a session from a link alone holds no other member's address or form" {
    const harness = try Harness.create(.{});
    defer harness.destroy();
    var rivera: Rivera = .{};
    try rivera.claim(harness);
    var page = try harness.send(.{ .route = &routes.rsvp_page, .cookie = rivera.ana });
    defer page.deinit();
    try expectPage(&page, 200, "Your email lets you sign in on your own.");
    try std.testing.expect(page.contains("value=\"ana@example.com\""));
    try std.testing.expect(page.contains("action=\"/party/members/1/email\""));
    try std.testing.expect(!page.contains("luis@example.com"));
    try std.testing.expect(!page.contains("/party/members/2/email"));
    try std.testing.expect(!page.contains("<label for=\"email-2\">"));
    // How to confirm her own, which goes to the sign-in route with her address.
    try std.testing.expect(page.contains("<form method=\"post\" action=\"/login\">\n" ++
        "<input type=\"hidden\" name=\"email\" value=\"ana@example.com\">"));
    // The same session's section, swapped in after a save, holds no more.
    var fragment = try harness.send(withId(
        postFormHtmx(&routes.member_email, rivera.ana, "email=ana%40example.com"),
        "1",
    ));
    defer fragment.deinit();
    try expectFragment(&fragment, 200, "The email was saved.");
    try std.testing.expect(!fragment.contains("luis@example.com"));
    try std.testing.expect(!fragment.contains("/party/members/2/email"));
    // Signed in with a code, Ana sees Luis's row and its address, and no line about codes.
    var cookie_buffer: CookieBuffer = undefined;
    const ana = try signInWithCode(harness, "ana@example.com", &cookie_buffer);
    var verified = try harness.send(.{ .route = &routes.rsvp_page, .cookie = ana });
    defer verified.deinit();
    try expectPage(&verified, 200, "value=\"luis@example.com\"");
    try std.testing.expect(verified.contains("action=\"/party/members/2/email\""));
    try std.testing.expect(!verified.contains("action=\"/login\">"));
}

test "a link-alone page for the party's second member confirms their address, not the first's" {
    const harness = try Harness.create(.{});
    defer harness.destroy();
    var rivera: Rivera = .{};
    try rivera.claim(harness);
    // Ana, member 1, holds an unconfirmed address; Luis, member 2, views from his link alone.
    try harness.expectRows(1, "select count(*) from guests where id = 1 " ++
        "and email = 'ana@example.com' and email_verified_at is null");
    const luis_confirm = "<form method=\"post\" action=\"/login\">\n" ++
        "<input type=\"hidden\" name=\"email\" value=\"luis@example.com\">";
    for ([_]bool{ false, true }) |htmx| {
        var page = try harness.send(.{
            .route = &routes.rsvp_page,
            .cookie = rivera.luis,
            .htmx = htmx,
        });
        defer page.deinit();
        try expectPage(&page, 200, luis_confirm);
        try std.testing.expect(!page.contains("ana@example.com"));
        try std.testing.expect(!page.contains("/party/members/1/email"));
    }
    // His own section, swapped in after he saves his own address, plain and with htmx.
    try expectStatus(harness, 303, withId(
        postForm(&routes.member_email, rivera.luis, "email=luis%40example.com"),
        "2",
    ));
    var fragment = try harness.send(withId(
        postFormHtmx(&routes.member_email, rivera.luis, "email=luis%40example.com"),
        "2",
    ));
    defer fragment.deinit();
    try expectFragment(&fragment, 200, luis_confirm);
    try std.testing.expect(!fragment.contains("ana@example.com"));
    // Refused on Ana's row, the section he gets back holds his address only.
    var refused = try harness.send(withId(
        postFormHtmx(&routes.member_email, rivera.luis, "email=x%40example.com"),
        "1",
    ));
    defer refused.deinit();
    try expectFragment(&refused, 403, luis_confirm);
    try std.testing.expect(!refused.contains("ana@example.com"));
}

/// A member's email set on a thread of its own, which waits on the unique index while another
/// transaction holds the same address.
const RacingEmail = struct {
    harness: *Harness,
    cookie: []const u8,
    done: std.atomic.Value(bool) = .init(false),
    status: anyerror!u16 = error.NotRun,
    body: ?[]u8 = null,

    fn run(racing: *RacingEmail) void {
        defer racing.done.store(true, .release);
        var response = racing.harness.send(withId(
            postForm(&routes.member_email, racing.cookie, "email=same%40example.com"),
            "2",
        )) catch |err| {
            racing.status = err;
            return;
        };
        defer response.deinit();
        racing.status = response.status();
        racing.body = gpa.dupe(u8, response.body()) catch null;
    }
};

test "two members setting one address on two guests at once: the second sees it taken" {
    const harness = try Harness.create(.{});
    defer harness.destroy();
    var cookie_buffer: CookieBuffer = undefined;
    const ana = try verifiedAna(harness, &cookie_buffer);
    // Another party's member setting the same address, as its transaction holds it.
    var holder = try harness.test_db.open();
    defer holder.deinit();
    try holder.begin();
    _ = try holder.exec("update guests set email = 'same@example.com' where id = 4", .{});

    var racing: RacingEmail = .{ .harness = harness, .cookie = ana };
    const thread = try std.Thread.spawn(.{}, RacingEmail.run, .{&racing});
    var observer = try harness.test_db.openOwner();
    defer observer.deinit();
    const waited = db.testing.waitUntilBlockedOrDone(&observer, &racing.done);
    try holder.commit();
    thread.join();
    try waited;
    defer if (racing.body) |body| gpa.free(body);

    try std.testing.expectEqual(422, try racing.status);
    try harness.expectRows(0, "select count(*) from guests where id = 2 and email is not null");
    // The same page the ordinary refusal shows.
    var ordinary = try harness.send(withId(
        postForm(&routes.member_email, ana, "email=same%40example.com"),
        "2",
    ));
    defer ordinary.deinit();
    try std.testing.expectEqual(422, ordinary.status());
    try std.testing.expect(ordinary.contains("Another guest already uses that email."));
    try std.testing.expectEqualStrings(ordinary.body(), racing.body orelse "");
}

/// Every party-editing request, each with a form that would be applied, refused, or not
/// parsed. `plus_one` is a plus-one of party 1's.
fn partyRequests(cookie: []const u8, plus_one: []const u8) [12]Request {
    return .{
        postForm(&routes.rsvp_save, cookie, both_answer),
        postForm(&routes.rsvp_save, cookie, "attendance-1=no&dietary-1=none&message=hi"),
        postForm(&routes.rsvp_save, cookie, "message=%zz"),
        postForm(&routes.plus_one_add, cookie, "name=Jo&dietary=none"),
        postForm(&routes.plus_one_add, cookie, "name=&dietary=none"),
        withId(postForm(&routes.plus_one_update, cookie, "name=Jo&dietary=none"), plus_one),
        withId(postForm(&routes.plus_one_update, cookie, "name="), plus_one),
        withId(postForm(&routes.plus_one_remove, cookie, ""), plus_one),
        withId(postForm(&routes.member_email, cookie, "email=luis%40example.org"), "2"),
        withId(postForm(&routes.member_email, cookie, "email=nope"), "2"),
        // Another party's ids, which the closed round is refused for first.
        withId(postForm(&routes.plus_one_remove, cookie, ""), olga_id),
        withId(postForm(&routes.member_email, cookie, "email=nope"), oscar_id),
    };
}

test "a closed round's page is read-only, and every change to the party gets 403" {
    const harness = try Harness.create(.{});
    defer harness.destroy();
    try setPlusOnesLimit(harness, 2);
    var rivera: Rivera = .{};
    try rivera.claim(harness);
    try expectStatus(harness, 303, postForm(&routes.rsvp_save, rivera.ana, both_answer));
    try expectStatus(harness, 303, postForm(
        &routes.plus_one_add,
        rivera.ana,
        "name=Sam&dietary=none",
    ));
    var id_buffer: [20]u8 = undefined;
    const sam = try newestPlusOne(harness, &id_buffer);
    _ = try harness.conn.exec("update invite_rounds set rsvp_closes_at = " ++
        "(now() at time zone 'utc') - interval '1 hour' where id = 1", .{});
    const before = try snapshot(harness);
    defer gpa.free(before);

    var page = try harness.send(.{ .route = &routes.rsvp_page, .cookie = rivera.luis });
    defer page.deinit();
    try expectPage(&page, 200, "reply to the text message your invitation came in");
    try std.testing.expect(page.contains("Replies closed on <local-time datetime=\""));
    try std.testing.expect(page.contains(
        "<p class=\"message\" dir=\"auto\">See you &lt;there&gt;</p>",
    ));
    try std.testing.expect(page.contains("Sam"));
    try std.testing.expect(!page.contains("<form"));
    try std.testing.expect(!page.contains("<input"));
    try std.testing.expect(!page.contains("<h2>Emails</h2>"));

    for (partyRequests(rivera.ana, sam)) |plain| {
        var refused = try harness.send(plain);
        defer refused.deinit();
        try expectPage(&refused, 403, "reply to the text message your invitation came in");
        try std.testing.expect(!refused.contains("<form"));
        var htmx_request = plain;
        htmx_request.htmx = true;
        var fragment = try harness.send(htmx_request);
        defer fragment.deinit();
        try std.testing.expectEqual(403, fragment.status());
        try std.testing.expectEqualStrings("true", fragment.header("HX-Refresh") orelse "");
        try std.testing.expectEqualStrings("", fragment.body());
    }
    // An id that is not a number names no guest, so it is the 404 whatever the round.
    const remove = postForm(&routes.plus_one_remove, rivera.ana, "");
    var not_a_number = try harness.send(withId(remove, "abc"));
    defer not_a_number.deinit();
    try std.testing.expectEqual(404, not_a_number.status());
    const after = try snapshot(harness);
    defer gpa.free(after);
    try std.testing.expectEqualStrings(before, after);
}

test "a member signed in with a code changes the party as one who claimed a link does" {
    const harness = try Harness.create(.{});
    defer harness.destroy();
    try setPlusOnesLimit(harness, 1);
    var rivera: Rivera = .{};
    try rivera.claim(harness);
    var cookie_buffer: CookieBuffer = undefined;
    const ana = try signInWithCode(harness, "ana@example.com", &cookie_buffer);
    try harness.expectRows(1, "select count(*) from sessions where verified and guest_id = 1");
    try expectStatus(harness, 200, .{ .route = &routes.rsvp_page, .cookie = ana });
    try expectStatus(harness, 303, postForm(&routes.rsvp_save, ana, both_answer));
    try expectStatus(harness, 303, postForm(&routes.plus_one_add, ana, "name=Sam&dietary=none"));
    var id_buffer: [20]u8 = undefined;
    const sam = try newestPlusOne(harness, &id_buffer);
    try expectStatus(harness, 303, withId(postForm(
        &routes.plus_one_update,
        ana,
        "name=Jo&dietary=none",
    ), sam));
    try expectStatus(harness, 303, withId(postForm(
        &routes.member_email,
        ana,
        "email=luis%40example.org",
    ), "2"));
    try harness.expectRows(1, "select count(*) from guests where name = 'Jo' and is_plus_one");
    try expectStatus(harness, 303, withId(postForm(&routes.plus_one_remove, ana, ""), sam));
    try harness.expectRows(1, "select count(*) from guests where id = 2 and rsvp = 'no' " ++
        "and email = 'luis@example.org'");
    try harness.expectRows(0, "select count(*) from guests where party_id = 1 and is_plus_one");
}

test "an id in the path that is not the party's gets the 404 an unknown id gets" {
    const harness = try Harness.create(.{});
    defer harness.destroy();
    try setPlusOnesLimit(harness, 2);
    var rivera: Rivera = .{};
    try rivera.claim(harness);
    try expectStatus(harness, 303, postForm(
        &routes.plus_one_add,
        rivera.ana,
        "name=Sam&dietary=none",
    ));
    var id_buffer: [20]u8 = undefined;
    const sam = try newestPlusOne(harness, &id_buffer);
    const before = try snapshot(harness);
    defer gpa.free(before);
    var unknown = try harness.send(withId(
        postForm(&routes.plus_one_remove, rivera.ana, ""),
        "999",
    ));
    defer unknown.deinit();
    try std.testing.expectEqual(404, unknown.status());
    // Another party's plus-one and listed guest, one of this party's listed guests where a
    // plus-one belongs and the other way round, an id that does not exist, and ids that are
    // not as `std.fmt` prints one: not a number, zero, a leading zero, and more digits than
    // any id has. Each with a form that parses and one that does not.
    const Case = struct { route: *const Route, id: []const u8 };
    const cases = [_]Case{
        .{ .route = &routes.plus_one_update, .id = olga_id },
        .{ .route = &routes.plus_one_update, .id = "2" },
        .{ .route = &routes.plus_one_update, .id = "abc" },
        .{ .route = &routes.plus_one_update, .id = "0" },
        .{ .route = &routes.plus_one_update, .id = "01" },
        .{ .route = &routes.plus_one_update, .id = "1234567890123456789" },
        .{ .route = &routes.member_email, .id = sam },
        .{ .route = &routes.plus_one_remove, .id = olga_id },
        .{ .route = &routes.plus_one_remove, .id = oscar_id },
        .{ .route = &routes.plus_one_remove, .id = "1" },
        .{ .route = &routes.plus_one_remove, .id = "-1" },
        .{ .route = &routes.member_email, .id = oscar_id },
        .{ .route = &routes.member_email, .id = olga_id },
        .{ .route = &routes.member_email, .id = "999" },
        .{ .route = &routes.member_email, .id = "2x" },
    };
    for (cases) |case| {
        const bodies = [_][]const u8{
            "name=Jo&dietary=none&email=jo%40example.com",
            "name=&email=nope",
        };
        for (bodies) |form| {
            const plain = withId(postForm(case.route, rivera.ana, form), case.id);
            var page = try harness.send(plain);
            defer page.deinit();
            std.testing.expectEqual(404, page.status()) catch |err| {
                std.debug.print("{s} {s}\n", .{ case.route.pattern, case.id });
                return err;
            };
            try std.testing.expectEqualStrings(unknown.body(), page.body());
            var htmx_request = plain;
            htmx_request.htmx = true;
            var fragment = try harness.send(htmx_request);
            defer fragment.deinit();
            try std.testing.expectEqual(404, fragment.status());
            try std.testing.expectEqualStrings("true", fragment.header("HX-Refresh") orelse "");
            try std.testing.expectEqualStrings("", fragment.body());
        }
    }
    const after = try snapshot(harness);
    defer gpa.free(after);
    try std.testing.expectEqualStrings(before, after);
}

test "a change from somebody not signed in goes to /, as a plain form and with htmx" {
    const harness = try Harness.create(.{});
    defer harness.destroy();
    try setPlusOnesLimit(harness, 2);
    var cookie_buffer: CookieBuffer = undefined;
    const ana = try claimAna(harness, &cookie_buffer);
    try expectStatus(harness, 303, postForm(&routes.plus_one_add, ana, "name=Sam&dietary=none"));
    var id_buffer: [20]u8 = undefined;
    const sam = try newestPlusOne(harness, &id_buffer);
    // A revoked session, a cookie no session has, and a guest whose round has not opened.
    try expectStatus(harness, 303, .{ .route = &routes.logout, .method = .POST, .cookie = ana });
    var sol_buffer: CookieBuffer = undefined;
    _ = try harness.conn.exec("update invite_rounds set opens_at = now() where id = 2", .{});
    const sol = try claimAs(harness, sol_token, claimForm("sol@example.com"), &sol_buffer);
    _ = try harness.conn.exec("update invite_rounds set opens_at = null where id = 2", .{});
    const before = try snapshot(harness);
    defer gpa.free(before);
    const unknown_cookie = "wedding_session=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA";
    for ([_][]const u8{ ana, unknown_cookie, sol }) |cookie| {
        for (partyRequests(cookie, sam)) |plain| {
            var page = try harness.send(plain);
            defer page.deinit();
            try std.testing.expectEqual(303, page.status());
            try std.testing.expectEqualStrings("/", page.header("Location") orelse "");
            var htmx_request = plain;
            htmx_request.htmx = true;
            var fragment = try harness.send(htmx_request);
            defer fragment.deinit();
            try std.testing.expectEqual(200, fragment.status());
            try std.testing.expectEqualStrings("/", fragment.header("HX-Redirect") orelse "");
            try std.testing.expectEqualStrings("", fragment.body());
        }
    }
    const after = try snapshot(harness);
    defer gpa.free(after);
    try std.testing.expectEqualStrings(before, after);
}

test "the log of a whole RSVP holds no name, email, message, token or cookie" {
    const harness = try Harness.create(.{});
    defer harness.destroy();
    try setPlusOnesLimit(harness, 1);
    var cookie_buffer: CookieBuffer = undefined;
    const ana = try claimAna(harness, &cookie_buffer);
    try expectStatus(harness, 200, .{ .route = &routes.rsvp_page, .cookie = ana });
    try expectStatus(harness, 303, postForm(&routes.rsvp_save, ana, both_answer));
    try expectStatus(harness, 422, postForm(&routes.rsvp_save, ana, "message=Secret%01note"));
    try expectStatus(harness, 303, postForm(
        &routes.plus_one_add,
        ana,
        "name=Zed+Quill&dietary=none",
    ));
    var id_buffer: [20]u8 = undefined;
    const zed = try newestPlusOne(harness, &id_buffer);
    try expectStatus(harness, 200, withId(postFormHtmx(
        &routes.plus_one_update,
        ana,
        "name=Zed+Q&dietary=none",
    ), zed));
    try expectStatus(harness, 303, withId(postForm(&routes.plus_one_remove, ana, ""), zed));
    // Ana's own email, which her session from the link may change.
    try expectStatus(harness, 303, withId(
        postForm(&routes.member_email, ana, "email=luis%40example.com"),
        "1",
    ));
    try expectStatus(harness, 422, withId(
        postForm(&routes.member_email, ana, "email=nope%40"),
        "1",
    ));
    const logged = harness.log.written();
    try std.testing.expectEqual(9, std.mem.count(u8, logged, "\n"));
    const cookie_value = ana["wedding_session=".len..];
    const secrets = [_][]const u8{
        ana_token, "ana@example.com", "luis@example.com", "Ana",        "Luis", "Rivera",
        "Zed",     "See you",         "Secret",           cookie_value,
    };
    for (secrets) |secret| {
        std.testing.expect(std.mem.indexOf(u8, logged, secret) == null) catch |err| {
            std.debug.print("logged:\n{s}\n", .{logged});
            return err;
        };
    }
    try std.testing.expect(std.mem.indexOf(u8, logged, "POST /party/plus-ones/:id 200 ") != null);
    try std.testing.expect(std.mem.indexOf(
        u8,
        logged,
        "POST /party/members/:id/email 422 ",
    ) != null);
}

// `wedding send-invites` during a guest's requests.

/// A sender that, while it holds Ana's text, sends Luis's answers and Ana's own claim through
/// `dispatch`, as guests may while Messages sends.
const RequestsDuringHandOff = struct {
    harness: *Harness,
    luis: []const u8,
    statuses: [2]u16 = .{ 0, 0 },
    calls_count: u32 = 0,

    fn send(context: *anyopaque, _: std.Io, _: tools.send_invites.Message) !void {
        const during: *RequestsDuringHandOff = @ptrCast(@alignCast(context));
        during.calls_count += 1;
        const harness = during.harness;
        var saved = try harness.send(postForm(&routes.rsvp_save, during.luis, both_answer));
        defer saved.deinit();
        during.statuses[0] = saved.status();
        var claimed = try harness.send(.{
            .route = &routes.claim,
            .method = .POST,
            .token = ana_token,
            .form = claimForm("ana@example.com"),
        });
        defer claimed.deinit();
        during.statuses[1] = claimed.status();
    }
};

fn noPause(_: std.Io, _: tools.send_invites.Wait) !void {}

test "a guest's RSVP and claim go through while send-invites hands their text to Messages" {
    const harness = try Harness.create(.{});
    defer harness.destroy();
    _ = try harness.conn.exec("update guests set phone = '+12125550101' where id = 1", .{});
    var luis_buffer: CookieBuffer = undefined;
    const luis = try claimAs(harness, luis_token, claimForm("luis@example.com"), &luis_buffer);

    var environ = try std.testing.environ.createMap(gpa);
    defer environ.deinit();
    try db.testing.pointAt(&environ, harness.test_db.name());
    var memory: tools.Memory = undefined;
    try memory.init(gpa);
    defer memory.deinit(gpa);
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var err: std.Io.Writer.Allocating = .init(gpa);
    defer err.deinit();
    var in: std.Io.Reader = .fixed("");
    const context: tools.env.Context = .{
        .io = std.testing.io,
        .gpa = gpa,
        .scratch = memory.freshScratch(),
        .environ_map = &environ,
        .out = &out.writer,
        .err = &err.writer,
        .in = &in,
        .buffers = &memory.buffers,
        .now = .fromMicroseconds(std.Io.Timestamp.now(std.testing.io, .real).toMicroseconds()),
    };
    var during: RequestsDuringHandOff = .{ .harness = harness, .luis = luis };
    const sender: tools.send_invites.Sender = .{
        .context = &during,
        .send = RequestsDuringHandOff.send,
    };
    const args = &.{ "dev", "Round 1", "--send" };
    try std.testing.expect(try tools.send_invites.run(context, args, sender, noPause));
    try std.testing.expectEqualStrings("", err.written());
    try std.testing.expectEqual(1, during.calls_count);
    try std.testing.expectEqual([2]u16{ 303, 303 }, during.statuses);
    try harness.expectRows(1, "select count(*) from guests where id = 1 and rsvp = 'yes' " ++
        "and email = 'ana@example.com' and invite_sent_at is not null");
}

// Stored rows core refuses: a value a database client set that the constraints allow and core
// does not fails only the requests that load it.

const BadRow = struct {
    /// What a database client sets; `undo` puts it back.
    sql: []const u8,
    undo: []const u8,
    /// What the log line names.
    logged: []const u8,
    /// Text of the bad value the log must never hold.
    secret: []const u8,
    /// Whether a save loads the bad value. A save replaces the party's message without
    /// reading the one stored.
    save_fails: bool = true,
};

const bad_rows = [_]BadRow{
    .{
        .sql = "update guests set name = ' Luis Rivera' where id = 2",
        .undo = "update guests set name = 'Luis Rivera' where id = 2",
        .logged = "guests row 2, name",
        .secret = "Luis",
    },
    .{
        .sql = "update guests set name = 'Luis' || chr(1) where id = 2",
        .undo = "update guests set name = 'Luis Rivera' where id = 2",
        .logged = "guests row 2, name",
        .secret = "Luis",
    },
    .{
        .sql = "update parties set message = repeat('m', 5000) where id = 1",
        .undo = "update parties set message = '' where id = 1",
        .logged = "parties row 1, message",
        .secret = "mmmm",
        .save_fails = false,
    },
    .{
        .sql = "update guests set email = 'luis@example.com ' where id = 2",
        .undo = "update guests set email = 'luis@example.com' where id = 2",
        .logged = "guests row 2, email",
        .secret = "luis@",
    },
    .{
        .sql = "update invite_rounds set rsvp_closes_at = 'infinity' where id = 1",
        .undo = "update invite_rounds set rsvp_closes_at = null where id = 1",
        .logged = "invite_rounds row 1, rsvp_closes_at",
        .secret = "infinity",
    },
    // In range in UTC, and before `time.timestamp_min` in the event's zone.
    .{
        .sql = "update invite_rounds set opens_at = '2000-01-01 03:59:59.999999' where id = 1",
        .undo = "update invite_rounds set opens_at = (now() at time zone 'utc') - " ++
            "interval '1 day' where id = 1",
        .logged = "invite_rounds row 1, opens_at",
        .secret = "03:59",
    },
};

const oscar_token = "DDDDDDDDDDDDDDDDDDDDDA";

test "a stored row core refuses fails only the requests that load it, with a 500 and a log line" {
    const harness = try Harness.create(.{});
    defer harness.destroy();
    var rivera: Rivera = .{};
    try rivera.claim(harness);
    _ = try harness.conn.exec("update guests set invite_token = $1 where id = 4", .{oscar_token});
    var oscar_buffer: CookieBuffer = undefined;
    const oscar = try claimAs(harness, oscar_token, claimForm("oscar@example.com"), &oscar_buffer);
    for (bad_rows) |bad| {
        errdefer std.debug.print("case: {s}\n", .{bad.sql});
        // The round, which the session loads, is party 3's too, and every page's.
        const round_breaks = std.mem.indexOf(u8, bad.sql, "invite_rounds") != null;
        const failures = 1 + @as(usize, @intFromBool(round_breaks)) + @intFromBool(bad.save_fails);
        _ = try harness.conn.exec(bad.sql, .{});
        harness.log.clearRetainingCapacity();
        try expectStatus(harness, 500, .{ .route = &routes.rsvp_page, .cookie = rivera.ana });
        // Signed in, `/` loads only the session.
        const index_status: u16 = if (round_breaks) 500 else 200;
        try expectStatus(harness, index_status, .{ .route = &routes.index, .cookie = rivera.ana });
        var saved = try harness.send(postFormHtmx(&routes.rsvp_save, rivera.ana, both_answer));
        defer saved.deinit();
        if (bad.save_fails) {
            try expectAlert(&saved, 500);
        } else try std.testing.expectEqual(200, saved.status());
        const logged = harness.log.written();
        try std.testing.expectEqual(failures, std.mem.count(u8, logged, "error=StoredRowInvalid"));
        // In the request line itself, so no other request's line can come between them.
        var line_buffer: [128]u8 = undefined;
        const line_format = "error=StoredRowInvalid: a stored row breaks core's rules: {s}\n";
        const line = try std.fmt.bufPrint(&line_buffer, line_format, .{bad.logged});
        try std.testing.expectEqual(failures, std.mem.count(u8, logged, line));
        try std.testing.expect(std.mem.indexOf(u8, logged, bad.secret) == null);
        // The server and its pool go on answering everyone else.
        try expectStatus(harness, 200, .{ .route = &routes.index });
        try expectStatus(harness, 200, .{ .route = &routes.healthz });
        const other: u16 = if (round_breaks) 500 else 200;
        try expectStatus(harness, other, .{ .route = &routes.rsvp_page, .cookie = oscar });
        _ = try harness.conn.exec(bad.undo, .{});
        try expectStatus(harness, 200, .{ .route = &routes.rsvp_page, .cookie = rivera.ana });
    }
    // The ends of the range the event's zone can show render as any other date.
    _ = try harness.conn.exec("update invite_rounds set opens_at = '2000-01-01 04:00', " ++
        "rsvp_closes_at = '2099-12-31 23:59:59.999999' where id = 1", .{});
    var edges = try harness.send(.{ .route = &routes.rsvp_page, .cookie = rivera.ana });
    defer edges.deinit();
    try std.testing.expectEqual(200, edges.status());
    try std.testing.expect(std.mem.indexOf(u8, edges.body(), "December 31, 2099") != null);
}

test "a claim on a guest whose email was cleared by hand, its confirmation kept, gets a 500" {
    const harness = try Harness.create(.{});
    defer harness.destroy();
    // `update guests set email = null` with a database client, in place of
    // `wedding unlink-email`, which clears both.
    _ = try harness.conn.exec("update guests set email = null, " ++
        "email_verified_at = now() at time zone 'utc' where id = 1", .{});
    const before = try snapshot(harness);
    defer gpa.free(before);
    harness.log.clearRetainingCapacity();
    for (0..2) |_| try expectStatus(harness, 500, .{
        .route = &routes.claim,
        .method = .POST,
        .token = ana_token,
        .form = claimForm("ana@example.com"),
    });
    const after = try snapshot(harness);
    defer gpa.free(after);
    try std.testing.expectEqualStrings(before, after);
    const line = "error=StoredRowInvalid: a stored row breaks core's rules: " ++
        "guests row 1, email_verified_at without email\n";
    try std.testing.expectEqual(2, std.mem.count(u8, harness.log.written(), line));
    try std.testing.expect(std.mem.indexOf(u8, harness.log.written(), "ana@") == null);
    // The server goes on answering, Ana's party-mate included.
    try expectStatus(harness, 200, .{ .route = &routes.healthz });
    var cookie_buffer: CookieBuffer = undefined;
    _ = try claimAs(harness, luis_token, claimForm("luis@example.com"), &cookie_buffer);
}

test "a static file cut off mid-body ends that response and leaves the server answering" {
    const harness = try Harness.create(.{});
    defer harness.destroy();
    // An HTML file of a folder the test controls, larger than the test connection's send
    // buffer, so with nobody reading the other end a chunk fails partway, as a reset does.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var page: [limits.static_chunk_bytes_max]u8 = undefined;
    @memset(&page, 'x');
    const file = try tmp.dir.createFile(std.testing.io, "page.html", .{});
    for (0..64) |_| try file.writeStreamingAll(std.testing.io, &page);
    file.close(std.testing.io);
    const static_dir = harness.app.static_dir;
    harness.app.static_dir = tmp.dir;
    defer harness.app.static_dir = static_dir;

    var ht = httpz.testing.init(.{});
    defer ht.deinit();
    ht.url("/static/page.html");
    try harness.app.dispatch(&routes.static_files, ht.req, ht.res);
    try std.testing.expect(ht.res.written);
    try std.testing.expectEqual(.close, ht.conn.handover);
    const logged = harness.log.written();
    try std.testing.expect(std.mem.indexOf(u8, logged, "GET /static/* 200 ") != null);

    // A HEAD sends nothing in the handler, and keeps the file's own caching alone.
    var head = try harness.send(.{
        .route = &routes.static_files,
        .method = .HEAD,
        .url = "/static/page.html",
    });
    defer head.deinit();
    try std.testing.expectEqual(200, head.status());
    try std.testing.expectEqualStrings("no-cache", head.header("Cache-Control") orelse "");
    try std.testing.expectEqual(null, std.mem.find(u8, head.parsed.raw, "no-store"));

    harness.app.static_dir = static_dir;
    try expectStatus(harness, 200, .{ .route = &routes.healthz });
}

// The outbox worker, with a stub sender in place of Resend, on the test's database. Rows are
// queued by hand, placed relative to the database's `now()`, since the worker reads the real
// clock.

const mailer = @import("mailer.zig");

/// Stands in for Resend: it records each call, and delivers each outbox id once however often
/// it is sent, as Resend does for one `Idempotency-Key: outbox-<id>-<created_at>` within 24 hours.
const Stub = struct {
    mode: Mode = .accept,
    pause_ms: u32 = 0,
    /// Runs during the send, on the worker's thread.
    during: ?*const fn (stub: *Stub, email: *const db.load.OutboxEmail) anyerror!void = null,
    harness: ?*Harness = null,
    /// A second server's worker, which a `during` may tick.
    second: ?*mailer.Worker = null,
    /// Sends Resend refuses for the account, with 401, before it takes any.
    refusals_left: u32 = 0,
    /// Sends Resend answers 503 to, after the refusals, before it takes any.
    unavailable_left: u32 = 0,
    /// Sends Resend answers 409 `concurrent_idempotent_requests` to, after the 503s.
    busy_left: u32 = 0,
    /// Rows Resend answers 500 to every time, for reasons of their own.
    poison: []const i64 = &.{},
    /// Rows Resend answers 403 to every time, as its testing domain does to other addresses.
    sandboxed: []const i64 = &.{},
    /// A `wedding` command a `during` may start.
    command: ?*CommandRun = null,
    calls: [128]i64 = undefined,
    calls_count: std.atomic.Value(u32) = .init(0),
    delivered: [128]std.atomic.Value(u32) = @splat(.init(0)),
    answer_lost: [128]bool = @splat(false),
    during_status: u16 = 0,
    during_failure: ?anyerror = null,

    const Mode = enum {
        accept,
        /// Resend refuses the email itself with 422, and takes nothing.
        fail,
        /// Resend takes the email and its answer is lost the first time, as in a timeout.
        lose_first_answer,
    };

    fn sender(stub: *Stub) mailer.Sender {
        return .{ .context = stub, .send = send };
    }

    fn send(
        context: *anyopaque,
        email: *const db.load.OutboxEmail,
        answer: *mailer.Answer,
    ) core.outbox.Result {
        const stub: *Stub = @ptrCast(@alignCast(context));
        const id: usize = @intCast(@backingInt(email.id));
        stub.calls[stub.calls_count.fetchAdd(1, .monotonic)] = @intCast(id);
        if (stub.pause_ms > 0) {
            std.testing.io.sleep(.fromMilliseconds(stub.pause_ms), .awake) catch |err|
                return answer.failed("stub: {t}", .{err});
        }
        if (stub.during) |during| during(stub, email) catch |err| {
            stub.during_failure = err;
        };
        if (stub.refusals_left > 0) {
            stub.refusals_left -= 1;
            return answer.rejected(401, "resend 401 validation_error", .{});
        }
        if (stub.unavailable_left > 0) {
            stub.unavailable_left -= 1;
            return answer.rejected(503, "resend 503", .{});
        }
        if (stub.busy_left > 0) {
            stub.busy_left -= 1;
            return answer.rejectedNamed(409, core.outbox.concurrent_request_name);
        }
        if (std.mem.findScalar(i64, stub.poison, @intCast(id)) != null) {
            return answer.rejected(500, "resend 500 api_error", .{});
        }
        if (std.mem.findScalar(i64, stub.sandboxed, @intCast(id)) != null) {
            return answer.rejected(403, "resend 403 validation_error", .{});
        }
        if (stub.mode == .fail) return answer.rejected(422, "resend 422 validation_error", .{});
        _ = stub.delivered[id].cmpxchgStrong(0, 1, .monotonic, .monotonic);
        if (stub.mode == .lose_first_answer and !stub.answer_lost[id]) {
            stub.answer_lost[id] = true;
            return answer.unanswered("resend: timeout", .{});
        }
        const provider_id = std.fmt.bufPrint(&answer.provider_id, "stub-{d}", .{id}) catch
            return answer.failed("stub: id too long", .{});
        return .{ .accepted = provider_id };
    }

    fn called(stub: *const Stub) []const i64 {
        return stub.calls[0..stub.calls_count.load(.acquire)];
    }
};

const queue_sql =
    \\insert into email_outbox (kind, to_email, subject, body_text, body_html, created_at)
    \\values ($1, $2, 'Your sign-in code', 'Your code is 123456.', '<p>Your code is 123456.</p>',
    \\  (now() at time zone 'utc') - $3::integer * interval '1 second')
;

/// Queues a row for `to`, made `seconds_ago` before the database's `now()`.
fn queue(
    harness: *Harness,
    kind: core.state.EmailKind,
    to: []const u8,
    seconds_ago: i32,
) !void {
    const args = .{ kind, to, seconds_ago };
    try std.testing.expectEqual(1, (try harness.conn.exec(queue_sql, args)).?);
}

/// A worker on the harness's pool that sleeps briefly when idle, logging to `log`.
fn testWorker(
    harness: *Harness,
    stub: *Stub,
    daily_cap: u32,
    log: *std.Io.Writer.Allocating,
) !mailer.Worker {
    return .init(gpa, .{
        .pool = harness.pool,
        .io = std.testing.io,
        .sender = stub.sender(),
        .daily_cap = daily_cap,
        .idle_ms = 20,
        .log_sink = &log.writer,
    });
}

/// Ticks until the worker finds nothing more to do now, and returns how many ticks did work.
fn tickUntilIdle(worker: *mailer.Worker) !u32 {
    for (0..200) |ticks| {
        if (try worker.tick() != .again) return @intCast(ticks);
    }
    return error.WorkerNeverIdle;
}

/// `attempts = <n> and sent` and the rest, as one line the tests compare.
fn outboxState(harness: *Harness, id: i64, buffer: []u8) ![]const u8 {
    var row = (try harness.conn.row(
        "select attempts, sent_at is not null, provider_id, last_error from email_outbox " ++
            "where id = $1",
        .{id},
    )) orelse return "gone";
    defer row.deinit() catch |err| std.debug.print("row: {t}\n", .{err});
    return std.fmt.bufPrint(buffer, "attempts={d} sent={} provider_id={s} last_error={s}", .{
        try row.get(i32, 0),
        try row.get(bool, 1),
        try row.get([]const u8, 2),
        try row.get([]const u8, 3),
    });
}

fn expectOutbox(harness: *Harness, id: i64, expected: []const u8) !void {
    var buffer: [512]u8 = undefined;
    try std.testing.expectEqualStrings(expected, try outboxState(harness, id, &buffer));
}

/// The worker's log names rows by id and kind, and never an address, a code or a body.
fn expectLogClean(log: []const u8) !void {
    const secrets = [_][]const u8{ "@example.com", "123456", "Your code", "sign-in" };
    for (secrets) |secret| {
        if (std.mem.find(u8, log, secret) != null) {
            std.debug.print("log holds {s}:\n{s}\n", .{ secret, log });
            return error.LogHoldsSecret;
        }
    }
}

const advisory_locks_sql = "select count(*) from pg_locks where locktype = 'advisory' and " ++
    "database = (select oid from pg_database where datname = current_database())";

/// No session holds the outbox's lock once a tick returns, so another server's worker may tick.
/// A tick that failed leaves the lock to its connection's end, which Postgres sees shortly after
/// the pool closes it, so this waits up to a second for that.
fn expectNoOutboxLock(harness: *Harness) !void {
    for (0..50) |_| {
        if (try countRows(&harness.conn, advisory_locks_sql) == 0) return;
        try std.testing.io.sleep(.fromMilliseconds(20), .awake);
    }
    try harness.expectRows(0, advisory_locks_sql);
}

test "the worker sends login codes first, then confirmations, each once, and records it" {
    const harness = try Harness.create(.{});
    defer harness.destroy();
    _ = try harness.conn.exec("update guests set email = 'ana@example.com' where id = 1", .{});
    try queue(harness, .claim_confirmation, "ana@example.com", 60);
    try queue(harness, .login_code, "ana@example.com", 30);
    try queue(harness, .claim_confirmation, "ana@example.com", 20);
    var stub: Stub = .{};
    var log: std.Io.Writer.Allocating = .init(gpa);
    defer log.deinit();
    var worker = try testWorker(harness, &stub, 100, &log);
    defer worker.deinit(gpa);
    try std.testing.expectEqual(3, try tickUntilIdle(&worker));
    try std.testing.expectEqualSlices(i64, &.{ 2, 1, 3 }, stub.called());
    try expectNoOutboxLock(harness);
    for ([_]i64{ 1, 2, 3 }) |id| {
        var expected: [64]u8 = undefined;
        try expectOutbox(harness, id, try std.fmt.bufPrint(&expected, "attempts=1 sent=true " ++
            "provider_id=stub-{d} last_error=", .{id}));
    }
    // A sent row is never tried again.
    try std.testing.expectEqual(0, try tickUntilIdle(&worker));
    try std.testing.expectEqual(3, stub.called().len);
    try std.testing.expectEqualStrings(
        "outbox: id=2 kind=login_code attempt=1 result=sent\n" ++
            "outbox: id=1 kind=claim_confirmation attempt=1 result=sent\n" ++
            "outbox: id=3 kind=claim_confirmation attempt=1 result=sent\n",
        log.written(),
    );
    try expectLogClean(log.written());
}

test "a failing row uses its 5 attempts, one per tick, and the rows behind it still go" {
    const harness = try Harness.create(.{});
    defer harness.destroy();
    _ = try harness.conn.exec("update guests set email = 'ana@example.com' where id = 1", .{});
    try queue(harness, .claim_confirmation, "ana@example.com", 60);
    var stub: Stub = .{ .mode = .fail };
    var log: std.Io.Writer.Allocating = .init(gpa);
    defer log.deinit();
    var worker = try testWorker(harness, &stub, 100, &log);
    defer worker.deinit(gpa);
    for (0..limits.outbox_attempts_max) |_| try std.testing.expectEqual(.idle, try worker.tick());
    try expectOutbox(harness, 1, "attempts=5 sent=false provider_id= " ++
        "last_error=resend 422 validation_error");
    try expectNoOutboxLock(harness);
    try std.testing.expectEqual(.idle, try worker.tick());
    try std.testing.expectEqual(limits.outbox_attempts_max, stub.called().len);
    stub.mode = .accept;
    try queue(harness, .claim_confirmation, "ana@example.com", 0);
    try std.testing.expectEqual(1, try tickUntilIdle(&worker));
    try std.testing.expectEqualSlices(i64, &.{ 1, 1, 1, 1, 1, 2 }, stub.called());
    try std.testing.expect(std.mem.find(u8, log.written(), "id=1 kind=claim_confirmation " ++
        "attempt=5 result=failed error=resend 422 validation_error\n") != null);
    try expectLogClean(log.written());
}

test "a send Resend took whose answer was lost is sent again with its key, and delivered once" {
    const harness = try Harness.create(.{});
    defer harness.destroy();
    _ = try harness.conn.exec("update guests set email = 'ana@example.com' where id = 1", .{});
    try queue(harness, .login_code, "ana@example.com", 0);
    var stub: Stub = .{ .mode = .lose_first_answer };
    var log: std.Io.Writer.Allocating = .init(gpa);
    defer log.deinit();
    var worker = try testWorker(harness, &stub, 100, &log);
    defer worker.deinit(gpa);
    // A timeout is the provider's failure: it uses no attempt, and the worker waits longer.
    try std.testing.expectEqual(.backoff, try worker.tick());
    try expectOutbox(harness, 1, "attempts=0 sent=false provider_id= " ++
        "last_error=provider unavailable: resend: timeout");
    try std.testing.expectEqual(1, try tickUntilIdle(&worker));
    try expectOutbox(harness, 1, "attempts=1 sent=true provider_id=stub-1 last_error=");
    try std.testing.expectEqual(2, stub.called().len);
    try std.testing.expectEqual(1, stub.delivered[1].load(.acquire));
}

fn lockOutbox(stub: *Stub, _: *const db.load.OutboxEmail) !void {
    const conn = &stub.harness.?.conn;
    try conn.begin();
    _ = try conn.exec("lock table email_outbox in exclusive mode", .{});
}

test "a send whose record fails is recorded by the next tick, and not sent again" {
    const harness = try Harness.create(.{});
    defer harness.destroy();
    _ = try harness.conn.exec("update guests set email = 'ana@example.com' where id = 1", .{});
    try queue(harness, .login_code, "ana@example.com", 0);
    // The record waits for the table's lock, held by hand, past the server's lock timeout.
    var stub: Stub = .{ .during = lockOutbox, .harness = harness };
    var log: std.Io.Writer.Allocating = .init(gpa);
    defer log.deinit();
    var worker = try testWorker(harness, &stub, 100, &log);
    defer worker.deinit(gpa);
    try std.testing.expectError(error.PG, worker.tick());
    try std.testing.expectEqual(null, stub.during_failure);
    db.connect.rollback(&harness.conn, null);
    try expectNoOutboxLock(harness);
    stub.during = null;
    try expectOutbox(harness, 1, "attempts=1 sent=false provider_id= last_error=");
    try std.testing.expectEqual(0, try tickUntilIdle(&worker));
    try expectOutbox(harness, 1, "attempts=1 sent=true provider_id=stub-1 last_error=");
    try std.testing.expectEqual(1, stub.called().len);
}

test "a worker that dies in every send before the 503's give-back lands stops after 5" {
    const harness = try Harness.create(.{});
    defer harness.destroy();
    _ = try harness.conn.exec("update guests set email = 'ana@example.com' where id = 1", .{});
    try queue(harness, .login_code, "ana@example.com", 0);
    var stub: Stub = .{
        .during = lockOutbox,
        .harness = harness,
        .unavailable_left = limits.outbox_attempts_max + 1,
    };
    var log: std.Io.Writer.Allocating = .init(gpa);
    defer log.deinit();
    // Each worker's record waits past the lock timeout, and the worker is gone with its result.
    for (1..limits.outbox_attempts_max + 1) |attempts| {
        var worker = try testWorker(harness, &stub, 100, &log);
        defer worker.deinit(gpa);
        try std.testing.expectError(error.PG, worker.tick());
        db.connect.rollback(&harness.conn, null);
        var expected: [64]u8 = undefined;
        const state_text = "attempts={d} sent=false provider_id= last_error=";
        try expectOutbox(harness, 1, try std.fmt.bufPrint(&expected, state_text, .{attempts}));
    }
    stub.during = null;
    var worker = try testWorker(harness, &stub, 100, &log);
    defer worker.deinit(gpa);
    try std.testing.expectEqual(.idle, try worker.tick());
    try std.testing.expectEqual(limits.outbox_attempts_max, stub.called().len);
}

fn deleteRow(stub: *Stub, email: *const db.load.OutboxEmail) !void {
    const args = .{@backingInt(email.id)};
    _ = try stub.harness.?.conn.exec("delete from email_outbox where id = $1", args);
}

test "a row deleted by hand during its send is not recorded, and the worker goes on" {
    const harness = try Harness.create(.{});
    defer harness.destroy();
    _ = try harness.conn.exec("update guests set email = 'ana@example.com' where id = 1", .{});
    try queue(harness, .login_code, "ana@example.com", 10);
    try queue(harness, .login_code, "ana@example.com", 0);
    var stub: Stub = .{ .during = deleteRow, .harness = harness };
    var log: std.Io.Writer.Allocating = .init(gpa);
    defer log.deinit();
    var worker = try testWorker(harness, &stub, 100, &log);
    defer worker.deinit(gpa);
    try std.testing.expectEqual(.again, try worker.tick());
    stub.during = null;
    try std.testing.expectEqual(1, try tickUntilIdle(&worker));
    try expectOutbox(harness, 1, "gone");
    try expectOutbox(harness, 2, "attempts=1 sent=true provider_id=stub-2 last_error=");
    try std.testing.expect(std.mem.find(u8, log.written(), "outbox: id=1 result=not_recorded " ++
        "reason=the row was changed or deleted during the send\n") != null);
}

test "at the daily cap a code waits, and goes once the day turns; confirmations keep a reserve" {
    const harness = try Harness.create(.{});
    defer harness.destroy();
    _ = try harness.conn.exec("update guests set email = 'ana@example.com' where id = 1", .{});
    try queue(harness, .login_code, "ana@example.com", 0);
    _ = try harness.conn.exec("update email_outbox set sent_at = now() at time zone 'utc'", .{});
    try queue(harness, .login_code, "ana@example.com", 0);
    var stub: Stub = .{};
    var log: std.Io.Writer.Allocating = .init(gpa);
    defer log.deinit();
    var capped = try testWorker(harness, &stub, 1, &log);
    defer capped.deinit(gpa);
    try std.testing.expectEqual(0, try tickUntilIdle(&capped));
    try std.testing.expectEqual(0, stub.called().len);
    // The day turns: the sent row is now yesterday's, as `wedding outbox` counts it.
    _ = try harness.conn.exec("update email_outbox set sent_at = sent_at - interval '1 day' " ++
        "where id = 1", .{});
    try std.testing.expectEqual(1, try tickUntilIdle(&capped));
    try std.testing.expectEqualSlices(i64, &.{2}, stub.called());

    // A cap of 21 keeps 20 for codes and allows one confirmation, sent today already: the next
    // confirmation waits, and a code still goes.
    try queue(harness, .claim_confirmation, "ana@example.com", 20);
    _ = try harness.conn.exec("update email_outbox set sent_at = now() at time zone 'utc' " ++
        "where id = 3", .{});
    var reserved = try testWorker(harness, &stub, limits.outbox_login_code_reserve + 1, &log);
    defer reserved.deinit(gpa);
    try queue(harness, .claim_confirmation, "ana@example.com", 10);
    try queue(harness, .login_code, "ana@example.com", 0);
    try std.testing.expectEqual(1, try tickUntilIdle(&reserved));
    try std.testing.expectEqualSlices(i64, &.{ 2, 5 }, stub.called());
    try expectOutbox(harness, 4, "attempts=0 sent=false provider_id= last_error=");
}

test "a login code past its lifetime is never sent, and one just inside it is" {
    const harness = try Harness.create(.{});
    defer harness.destroy();
    _ = try harness.conn.exec("update guests set email = 'ana@example.com' where id = 1", .{});
    try queue(harness, .login_code, "ana@example.com", 10 * 60 + 5);
    try queue(harness, .login_code, "ana@example.com", 10 * 60 - 30);
    var stub: Stub = .{};
    var log: std.Io.Writer.Allocating = .init(gpa);
    defer log.deinit();
    var worker = try testWorker(harness, &stub, 100, &log);
    defer worker.deinit(gpa);
    try std.testing.expectEqual(1, try tickUntilIdle(&worker));
    try std.testing.expectEqualSlices(i64, &.{2}, stub.called());
    try expectOutbox(harness, 1, "attempts=0 sent=false provider_id= last_error=");
}

test "a row whose address no guest has now is set aside, and never sent" {
    const harness = try Harness.create(.{});
    defer harness.destroy();
    _ = try harness.conn.exec("update guests set email = 'ana@example.com' where id = 1", .{});
    try queue(harness, .claim_confirmation, "ana@example.com", 30);
    try queue(harness, .login_code, "ana@example.com", 20);
    try queue(harness, .claim_confirmation, "ana@example.com", 0);
    // `wedding unlink-email` clears the address, and leaves its queued rows.
    _ = try harness.conn.exec("update guests set email = null where id = 1", .{});
    _ = try harness.conn.exec("update guests set email = 'luis@example.com' where id = 2", .{});
    _ = try harness.conn.exec("update email_outbox set to_email = 'luis@example.com' " ++
        "where id = 3", .{});
    var stub: Stub = .{};
    var log: std.Io.Writer.Allocating = .init(gpa);
    defer log.deinit();
    var worker = try testWorker(harness, &stub, 100, &log);
    defer worker.deinit(gpa);
    try std.testing.expectEqual(3, try tickUntilIdle(&worker));
    try std.testing.expectEqualSlices(i64, &.{3}, stub.called());
    const aside = "attempts=5 sent=false provider_id= last_error=set aside: no guest has this " ++
        "address now";
    try expectOutbox(harness, 1, aside);
    try expectOutbox(harness, 2, aside);
    try std.testing.expect(std.mem.find(u8, log.written(), "outbox: id=2 result=set_aside " ++
        "reason=no guest has this address now\n") != null);
}

test "a stored row core refuses is set aside naming its column, and the rows behind it go" {
    const harness = try Harness.create(.{});
    defer harness.destroy();
    _ = try harness.conn.exec("update guests set email = 'ana@example.com' where id = 1", .{});
    for (0..4) |_| try queue(harness, .claim_confirmation, "ana@example.com", 10);
    _ = try harness.conn.exec("update email_outbox set attempts = -1 where id = 1", .{});
    _ = try harness.conn.exec("update email_outbox set body_text = 'x' || chr(1) " ++
        "where id = 2", .{});
    _ = try harness.conn.exec("update email_outbox set subject = 'a' || chr(10) || 'Bcc: x' " ++
        "where id = 3", .{});
    var stub: Stub = .{};
    var log: std.Io.Writer.Allocating = .init(gpa);
    defer log.deinit();
    var worker = try testWorker(harness, &stub, 100, &log);
    defer worker.deinit(gpa);
    try std.testing.expectEqual(4, try tickUntilIdle(&worker));
    try std.testing.expectEqualSlices(i64, &.{4}, stub.called());
    const columns = [_][]const u8{ "attempts", "body_text", "subject" };
    for (columns, 1..) |column, id| {
        var expected: [160]u8 = undefined;
        try expectOutbox(harness, @intCast(id), try std.fmt.bufPrint(&expected, "attempts=5 " ++
            "sent=false provider_id= last_error=set aside: a stored value breaks core's " ++
            "rules: {s}", .{column}));
    }
    try expectLogClean(log.written());
}

fn loginDuringSend(stub: *Stub, _: *const db.load.OutboxEmail) !void {
    var response = try stub.harness.?.send(.{
        .route = &routes.login,
        .method = .POST,
        .form = "email=ana@example.com",
    });
    defer response.deinit();
    stub.during_status = response.status();
}

test "a guest's POST /login goes through while the worker is sending that guest's email" {
    const harness = try Harness.create(.{});
    defer harness.destroy();
    _ = try harness.conn.exec("update guests set email = 'ana@example.com' where id = 1", .{});
    try queue(harness, .login_code, "ana@example.com", 0);
    var stub: Stub = .{ .during = loginDuringSend, .harness = harness };
    var log: std.Io.Writer.Allocating = .init(gpa);
    defer log.deinit();
    var worker = try testWorker(harness, &stub, 100, &log);
    defer worker.deinit(gpa);
    try std.testing.expectEqual(.again, try worker.tick());
    try std.testing.expectEqual(null, stub.during_failure);
    try std.testing.expectEqual(200, stub.during_status);
    try expectOutbox(harness, 1, "attempts=1 sent=true provider_id=stub-1 last_error=");
    // The request's own code was queued during the send, and goes next.
    stub.during = null;
    try std.testing.expectEqual(1, try tickUntilIdle(&worker));
    try std.testing.expectEqualSlices(i64, &.{ 1, 2 }, stub.called());
}

/// Waits up to `ms` for every queued row to be sent.
fn waitAllSent(harness: *Harness, ms: u32) !void {
    for (0..ms / 20) |_| {
        const unsent = try countRows(&harness.conn, "select count(*) from email_outbox " ++
            "where sent_at is null");
        if (unsent == 0) return;
        try std.testing.io.sleep(.fromMilliseconds(20), .awake);
    }
    return error.RowsNeverSent;
}

/// Ends the worker's session, as Postgres does on a failover, so its lock goes; a second
/// server's worker then sends and records the row. The first's send fails after that.
fn killThenSecondSends(stub: *Stub, _: *const db.load.OutboxEmail) !void {
    stub.during = null;
    // Only this test's database: test binaries run at once, and another's sessions, such
    // as one migrating under its advisory lock, are not this test's to end.
    _ = try stub.harness.?.conn.exec("select pg_terminate_backend(pid) from pg_locks " ++
        "where locktype = 'advisory' and granted and pid <> pg_backend_pid() " ++
        "and database = (select oid from pg_database where datname = current_database())", .{});
    try expectNoOutboxLock(stub.harness.?);
    stub.mode = .accept;
    try std.testing.expectEqual(.again, try stub.second.?.tick());
    stub.mode = .fail;
}

test "a failure the first worker records late changes nothing on a row a second one sent" {
    const harness = try Harness.create(.{});
    defer harness.destroy();
    _ = try harness.conn.exec("update guests set email = 'ana@example.com' where id = 1", .{});
    try queue(harness, .login_code, "ana@example.com", 0);
    var logs: [2]std.Io.Writer.Allocating = .{ .init(gpa), .init(gpa) };
    defer for (&logs) |*log| log.deinit();
    var stub: Stub = .{ .mode = .fail, .during = killThenSecondSends, .harness = harness };
    var first = try testWorker(harness, &stub, 100, &logs[0]);
    defer first.deinit(gpa);
    var second = try testWorker(harness, &stub, 100, &logs[1]);
    defer second.deinit(gpa);
    stub.second = &second;
    // The first's record of its failure goes on its dead connection, so it keeps it for its
    // next tick, which writes it on a new one after the second recorded the send.
    try std.testing.expectError(error.PG, first.tick());
    try std.testing.expectEqual(null, stub.during_failure);
    try std.testing.expectEqual(.idle, try first.tick());
    try expectOutbox(harness, 1, "attempts=2 sent=true provider_id=stub-1 last_error=");
    try std.testing.expectEqual(2, stub.called().len);
    try std.testing.expect(std.mem.find(u8, logs[0].written(), "outbox: id=1 " ++
        "result=not_recorded reason=the row was changed or deleted during the send\n") != null);
    try expectNoOutboxLock(harness);
}

test "a refused account uses no attempt: ten ticks of 401, then each confirmation goes once" {
    const harness = try Harness.create(.{});
    defer harness.destroy();
    _ = try harness.conn.exec("update guests set email = 'ana@example.com' where id = 1", .{});
    for (0..3) |_| try queue(harness, .claim_confirmation, "ana@example.com", 60);
    // A row that failed twice before: the refusal gives back the attempt it claimed, its third.
    _ = try harness.conn.exec("update email_outbox set attempts = 2 where id = 1", .{});
    var stub: Stub = .{ .refusals_left = 10 };
    var log: std.Io.Writer.Allocating = .init(gpa);
    defer log.deinit();
    var worker = try testWorker(harness, &stub, 100, &log);
    defer worker.deinit(gpa);
    // Each refusal ends its tick, so the worker waits longer, and the rows refused go after
    // the others, then take turns.
    for (0..10) |_| try std.testing.expectEqual(.backoff, try worker.tick());
    try std.testing.expectEqualSlices(i64, &.{ 1, 2, 3, 1, 2, 3, 1, 2, 3, 1 }, stub.called());
    try expectOutbox(harness, 1, "attempts=2 sent=false provider_id= " ++
        "last_error=account refused: resend 401 validation_error");
    for ([_]i64{ 2, 3 }) |id| try expectOutbox(harness, id, "attempts=0 sent=false " ++
        "provider_id= last_error=account refused: resend 401 validation_error");
    try expectNoOutboxLock(harness);
    try std.testing.expectEqual(3, try tickUntilIdle(&worker));
    for ([_]i64{ 1, 2, 3 }) |id| {
        var expected: [64]u8 = undefined;
        const attempts: u8 = if (id == 1) 3 else 1;
        try expectOutbox(harness, id, try std.fmt.bufPrint(&expected, "attempts={d} sent=true " ++
            "provider_id=stub-{d} last_error=", .{ attempts, id }));
        try std.testing.expectEqual(1, stub.delivered[@intCast(id)].load(.acquire));
    }
    try std.testing.expectEqualSlices(i64, &.{ 2, 3, 1 }, stub.called()[10..]);
    const line = " kind=claim_confirmation result=account_refused " ++
        "error=resend 401 validation_error next_try_ms=";
    try std.testing.expectEqual(10, std.mem.count(u8, log.written(), line));
    try std.testing.expectEqual(10, std.mem.count(u8, log.written(), "reason=the provider " ++
        "failed, not the email; no attempt used\n"));
    try expectLogClean(log.written());
}

test "twenty 503s use no attempt, the wait grows to its cap, and the first send brings it back" {
    const harness = try Harness.create(.{});
    defer harness.destroy();
    _ = try harness.conn.exec("update guests set email = 'ana@example.com' where id = 1", .{});
    for (0..3) |_| try queue(harness, .claim_confirmation, "ana@example.com", 60);
    var stub: Stub = .{ .unavailable_left = 20 };
    var log: std.Io.Writer.Allocating = .init(gpa);
    defer log.deinit();
    var worker = try testWorker(harness, &stub, 100, &log);
    defer worker.deinit(gpa);
    // The wait `run` sleeps after each tick: the test worker's idle interval, 20 ms, doubled
    // for each failure in a row, up to the cap.
    try std.testing.expectEqual(20, worker.backoffMs());
    for (0..20) |failures| {
        try std.testing.expectEqual(.backoff, try worker.tick());
        const doubled = @as(u64, 20) << @intCast(failures + 1);
        const expected = @min(doubled, limits.outbox_provider_wait_ms_max);
        try std.testing.expectEqual(expected, worker.backoffMs());
    }
    try std.testing.expectEqual(limits.outbox_provider_wait_ms_max, worker.backoffMs());
    // Each row is tried once, then the oldest; none used an attempt.
    for ([_]i64{ 1, 2, 3 }) |id| try expectOutbox(harness, id, "attempts=0 sent=false " ++
        "provider_id= last_error=provider unavailable: resend 503");
    try std.testing.expectEqual(3, try tickUntilIdle(&worker));
    try std.testing.expectEqual(20, worker.backoffMs());
    for ([_]i64{ 1, 2, 3 }) |id| {
        var expected: [64]u8 = undefined;
        try expectOutbox(harness, id, try std.fmt.bufPrint(&expected, "attempts=1 sent=true " ++
            "provider_id=stub-{d} last_error=", .{id}));
        try std.testing.expectEqual(1, stub.delivered[@intCast(id)].load(.acquire));
    }
    try std.testing.expectEqual(23, stub.called().len);
    const unavailable = "result=provider_unavailable error=resend 503 next_try_ms=";
    try std.testing.expectEqual(20, std.mem.count(u8, log.written(), unavailable));
    try std.testing.expect(std.mem.find(u8, log.written(), "next_try_ms=60000 ") != null);
    try expectLogClean(log.written());
}

test "a 409 for a request Resend still holds uses no attempt, and the row goes after" {
    const harness = try Harness.create(.{});
    defer harness.destroy();
    _ = try harness.conn.exec("update guests set email = 'ana@example.com' where id = 1", .{});
    try queue(harness, .claim_confirmation, "ana@example.com", 60);
    var stub: Stub = .{ .busy_left = limits.outbox_attempts_max + 1 };
    var log: std.Io.Writer.Allocating = .init(gpa);
    defer log.deinit();
    var worker = try testWorker(harness, &stub, 100, &log);
    defer worker.deinit(gpa);
    for (0..limits.outbox_attempts_max + 1) |_| {
        try std.testing.expectEqual(.backoff, try worker.tick());
    }
    try expectOutbox(harness, 1, "attempts=0 sent=false provider_id= " ++
        "last_error=provider unavailable: resend 409 concurrent_idempotent_requests");
    try std.testing.expectEqual(1, try tickUntilIdle(&worker));
    try expectOutbox(harness, 1, "attempts=1 sent=true provider_id=stub-1 last_error=");
}

test "rows the provider fails every time hold no row behind them, and keep their attempts" {
    const harness = try Harness.create(.{});
    defer harness.destroy();
    _ = try harness.conn.exec("update guests set email = 'ana@example.com' where id = 1", .{});
    for (0..12) |_| try queue(harness, .claim_confirmation, "ana@example.com", 60);
    var stub: Stub = .{ .poison = &.{1}, .sandboxed = &.{2} };
    var log: std.Io.Writer.Allocating = .init(gpa);
    defer log.deinit();
    var worker = try testWorker(harness, &stub, 100, &log);
    defer worker.deinit(gpa);
    for (0..40) |_| _ = try worker.tick();
    for (3..13) |id| {
        var expected: [64]u8 = undefined;
        try expectOutbox(harness, @intCast(id), try std.fmt.bufPrint(&expected, "attempts=1 " ++
            "sent=true provider_id=stub-{d} last_error=", .{id}));
        try std.testing.expectEqual(1, stub.delivered[id].load(.acquire));
    }
    // Each failed once, the rows not failed went, and then the two took turns, using no attempt
    // until they are a day old.
    const expected_calls = [_]i64{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 1, 2, 1, 2 };
    try std.testing.expectEqualSlices(i64, &expected_calls, stub.called()[0..16]);
    try expectOutbox(harness, 1, "attempts=0 sent=false provider_id= " ++
        "last_error=provider unavailable: resend 500 api_error");
    try expectOutbox(harness, 2, "attempts=0 sent=false provider_id= " ++
        "last_error=account refused: resend 403 validation_error");
    try std.testing.expectEqual(limits.outbox_provider_wait_ms_max, worker.backoffMs());
    try expectLogClean(log.written());
}

test "a batch of rows the provider fails every time hides no row behind it" {
    const harness = try Harness.create(.{});
    defer harness.destroy();
    _ = try harness.conn.exec("update guests set email = 'ana@example.com' where id = 1", .{});
    const good = 3;
    const all = limits.outbox_batch_max + good;
    for (0..all) |_| try queue(harness, .claim_confirmation, "ana@example.com", 60);
    var poison: [limits.outbox_batch_max]i64 = undefined;
    for (&poison, 1..) |*id, number| id.* = @intCast(number);
    var stub: Stub = .{ .poison = &poison };
    var log: std.Io.Writer.Allocating = .init(gpa);
    defer log.deinit();
    var worker = try testWorker(harness, &stub, 100, &log);
    defer worker.deinit(gpa);
    // Each failing row is tried once; the worker then loads the rows behind the batch they
    // filled, since it gives the loader its list, and they go.
    for (0..all) |_| _ = try worker.tick();
    for (limits.outbox_batch_max + 1..all + 1) |id| {
        try std.testing.expectEqual(1, stub.delivered[id].load(.acquire));
    }
    try std.testing.expectEqual(all, stub.called().len);
}

test "after an outage lists every row, one that keeps failing holds none of the rest" {
    const harness = try Harness.create(.{});
    defer harness.destroy();
    _ = try harness.conn.exec("update guests set email = 'ana@example.com' where id = 1", .{});
    for (0..6) |_| try queue(harness, .claim_confirmation, "ana@example.com", 60);
    var stub: Stub = .{ .unavailable_left = 6, .poison = &.{1} };
    var log: std.Io.Writer.Allocating = .init(gpa);
    defer log.deinit();
    var worker = try testWorker(harness, &stub, 100, &log);
    defer worker.deinit(gpa);
    for (0..7) |_| try std.testing.expectEqual(.backoff, try worker.tick());
    // Row 1 failed last, so the rest go before it.
    try std.testing.expectEqual(5, try tickUntilIdle(&worker));
    const expected_calls = [_]i64{ 1, 2, 3, 4, 5, 6, 1, 2, 3, 4, 5, 6 };
    try std.testing.expectEqualSlices(i64, &expected_calls, stub.called()[0..12]);
    for (2..7) |id| try std.testing.expectEqual(1, stub.delivered[id].load(.acquire));
    try expectOutbox(harness, 1, "attempts=0 sent=false provider_id= " ++
        "last_error=provider unavailable: resend 500 api_error");
}

test "a day-old row the provider fails uses its attempts, and retry-email gives it 5 more" {
    const harness = try Harness.create(.{});
    defer harness.destroy();
    _ = try harness.conn.exec("update guests set email = 'ana@example.com' where id = 1", .{});
    const day: i32 = limits.outbox_give_back_hours_max * 3600;
    try queue(harness, .claim_confirmation, "ana@example.com", day + 60);
    var stub: Stub = .{ .unavailable_left = 2 * limits.outbox_attempts_max };
    var log: std.Io.Writer.Allocating = .init(gpa);
    defer log.deinit();
    var worker = try testWorker(harness, &stub, 100, &log);
    defer worker.deinit(gpa);
    var command: CommandRun = undefined;
    try command.init(harness);
    defer command.deinit();
    for (0..2) |_| {
        // The worker still waits longer for each, since the provider may be down.
        for (0..limits.outbox_attempts_max) |_| {
            try std.testing.expectEqual(.backoff, try worker.tick());
        }
        try std.testing.expectEqual(.idle, try worker.tick());
        try expectOutbox(harness, 1, "attempts=5 sent=false provider_id= last_error=resend 503");
        try std.testing.expect(try command.retryEmail(&.{ "dev", "failed", "--apply" }));
    }
    try expectOutbox(harness, 1, "attempts=0 sent=false provider_id= last_error=");
    try std.testing.expectEqual(1, try tickUntilIdle(&worker));
    try expectOutbox(harness, 1, "attempts=1 sent=true provider_id=stub-1 last_error=");
    try std.testing.expectEqual(2 * limits.outbox_attempts_max + 1, stub.called().len);
    const reason = "reason=the email is a day old, so the provider's failure uses an attempt";
    const counted = std.mem.count(u8, log.written(), reason);
    try std.testing.expectEqual(2 * limits.outbox_attempts_max, counted);
}

test "the running worker waits as the pace says, and stop ends a long wait at once" {
    const harness = try Harness.create(.{});
    defer harness.destroy();
    _ = try harness.conn.exec("update guests set email = 'ana@example.com' where id = 1", .{});
    try queue(harness, .claim_confirmation, "ana@example.com", 60);
    var stub: Stub = .{ .unavailable_left = 60 };
    var log: std.Io.Writer.Allocating = .init(gpa);
    defer log.deinit();
    var worker = try testWorker(harness, &stub, 100, &log);
    defer worker.deinit(gpa);
    const io = std.testing.io;
    try worker.start();
    errdefer worker.stop();
    // With a 20 ms interval the tries go at about 0, 40, 120, 280, 600 and 1240 ms, and the
    // next at 2520; unpaced, they would be some 70.
    try io.sleep(.fromMilliseconds(1_500), .awake);
    const before = std.Io.Timestamp.now(io, .awake);
    worker.stop();
    const took = before.durationTo(std.Io.Timestamp.now(io, .awake)).toMilliseconds();
    const calls = stub.called().len;
    if (calls < 5 or calls > 8) std.debug.print("calls: {d}\n", .{calls});
    try std.testing.expect(calls >= 5 and calls <= 8);
    try std.testing.expect(took < 500);
    try expectOutbox(harness, 1, "attempts=0 sent=false provider_id= " ++
        "last_error=provider unavailable: resend 503");
}

/// A `wedding` command run as the operator runs it, against the harness's database, with its
/// output caught. `start` runs it on a thread of its own.
const CommandRun = struct {
    environ: std.process.Environ.Map,
    memory: tools.Memory,
    out: std.Io.Writer.Allocating,
    err: std.Io.Writer.Allocating,
    in: std.Io.Reader,
    args: []const []const u8 = &.{},
    succeeded: bool = false,
    failure: ?anyerror = null,
    thread: ?std.Thread = null,

    fn init(run: *CommandRun, harness: *Harness) !void {
        run.* = .{
            .environ = try std.testing.environ.createMap(gpa),
            .memory = undefined,
            .out = .init(gpa),
            .err = .init(gpa),
            .in = .fixed(""),
        };
        try db.testing.pointAt(&run.environ, harness.test_db.name());
        try run.memory.init(gpa);
    }

    fn deinit(run: *CommandRun) void {
        if (run.thread) |thread| thread.join();
        run.memory.deinit(gpa);
        run.err.deinit();
        run.out.deinit();
        run.environ.deinit();
    }

    fn retryEmail(run: *CommandRun, args: []const []const u8) !bool {
        run.out.clearRetainingCapacity();
        run.err.clearRetainingCapacity();
        const context: tools.env.Context = .{
            .io = std.testing.io,
            .gpa = gpa,
            .scratch = run.memory.freshScratch(),
            .environ_map = &run.environ,
            .out = &run.out.writer,
            .err = &run.err.writer,
            .in = &run.in,
            .buffers = &run.memory.buffers,
            .now = .fromMicroseconds(
                std.Io.Timestamp.now(std.testing.io, .real).toMicroseconds(),
            ),
        };
        return tools.changes.retryEmail(context, args);
    }

    fn start(run: *CommandRun, args: []const []const u8) !void {
        run.args = args;
        run.thread = try std.Thread.spawn(.{}, onThread, .{run});
    }

    fn onThread(run: *CommandRun) void {
        run.succeeded = run.retryEmail(run.args) catch |err| failed: {
            run.failure = err;
            break :failed false;
        };
    }

    fn join(run: *CommandRun) void {
        run.thread.?.join();
        run.thread = null;
    }
};

test "retry-email queues a row that failed five times, and the worker sends it once" {
    const harness = try Harness.create(.{});
    defer harness.destroy();
    _ = try harness.conn.exec("update guests set email = 'ana@example.com' where id = 1", .{});
    try queue(harness, .claim_confirmation, "ana@example.com", 60);
    var stub: Stub = .{ .mode = .fail };
    var log: std.Io.Writer.Allocating = .init(gpa);
    defer log.deinit();
    var worker = try testWorker(harness, &stub, 100, &log);
    defer worker.deinit(gpa);
    for (0..limits.outbox_attempts_max + 1) |_| {
        try std.testing.expectEqual(.idle, try worker.tick());
    }
    try expectOutbox(harness, 1, "attempts=5 sent=false provider_id= " ++
        "last_error=resend 422 validation_error");
    var command: CommandRun = undefined;
    try command.init(harness);
    defer command.deinit();
    try std.testing.expect(try command.retryEmail(&.{ "dev", "#1" }));
    try std.testing.expectEqualStrings("#1 claim_confirmation, failed after 5 attempts: " ++
        "queued again; the worker sends it within the daily caps.\nWould change:\n" ++
        "  - queue email 1 again: 0 attempts, its last error cleared\nDry run: nothing " ++
        "was written. Run again with --apply to apply.\n", command.out.written());
    try expectOutbox(harness, 1, "attempts=5 sent=false provider_id= " ++
        "last_error=resend 422 validation_error");
    try std.testing.expect(try command.retryEmail(&.{ "dev", "1", "--apply" }));
    try expectOutbox(harness, 1, "attempts=0 sent=false provider_id= last_error=");
    stub.mode = .accept;
    try std.testing.expectEqual(1, try tickUntilIdle(&worker));
    try expectOutbox(harness, 1, "attempts=1 sent=true provider_id=stub-1 last_error=");
    try std.testing.expectEqual(limits.outbox_attempts_max + 1, stub.called().len);
    try std.testing.expectEqual(1, stub.delivered[1].load(.acquire));
    // Sent now, so a retry refuses it, and `failed` finds nothing.
    try std.testing.expect(!try command.retryEmail(&.{ "dev", "1", "--apply" }));
    try std.testing.expectEqualStrings(
        "wedding retry-email: waiting for the outbox worker to record any send in " ++
            "progress\nwedding retry-email: #1 was sent already\n",
        command.err.written(),
    );
    try std.testing.expect(try command.retryEmail(&.{ "dev", "failed", "--apply" }));
    try std.testing.expectEqualStrings("Nothing to change.\n", command.out.written());
}

const waiting_advisory_sql = "select count(*) from pg_locks where locktype = 'advisory' " ++
    "and not granted";

/// Starts `retry-email dev failed --apply` while the worker sends, and waits until it waits
/// for the outbox's lock.
fn retryDuringSend(stub: *Stub, _: *const db.load.OutboxEmail) !void {
    stub.during = null;
    const harness = stub.harness.?;
    try stub.command.?.start(&.{ "dev", "failed", "--apply" });
    for (0..250) |_| {
        if (try countRows(&harness.conn, waiting_advisory_sql) == 1) return;
        try std.testing.io.sleep(.fromMilliseconds(20), .awake);
    }
    return error.CommandNeverWaited;
}

test "retry-email run while the worker sends a row waits for its record, then queues it" {
    const harness = try Harness.create(.{});
    defer harness.destroy();
    _ = try harness.conn.exec("update guests set email = 'ana@example.com' where id = 1", .{});
    try queue(harness, .claim_confirmation, "ana@example.com", 60);
    var command: CommandRun = undefined;
    try command.init(harness);
    defer command.deinit();
    var stub: Stub = .{ .mode = .fail, .harness = harness, .command = &command };
    var log: std.Io.Writer.Allocating = .init(gpa);
    defer log.deinit();
    var worker = try testWorker(harness, &stub, 100, &log);
    defer worker.deinit(gpa);
    for (0..limits.outbox_attempts_max - 1) |_| {
        try std.testing.expectEqual(.idle, try worker.tick());
    }
    // The fifth attempt's send starts the command, which waits while the worker holds the
    // outbox; the worker records the failure, and only then does the command load the row.
    stub.during = retryDuringSend;
    try std.testing.expectEqual(.idle, try worker.tick());
    try std.testing.expectEqual(null, stub.during_failure);
    command.join();
    try std.testing.expectEqual(null, command.failure);
    try std.testing.expect(command.succeeded);
    try std.testing.expect(std.mem.find(u8, command.out.written(), "#1 claim_confirmation, " ++
        "failed after 5 attempts: queued again") != null);
    try expectOutbox(harness, 1, "attempts=0 sent=false provider_id= last_error=");
    stub.mode = .accept;
    try std.testing.expectEqual(1, try tickUntilIdle(&worker));
    try expectOutbox(harness, 1, "attempts=1 sent=true provider_id=stub-1 last_error=");
    try std.testing.expectEqual(limits.outbox_attempts_max + 1, stub.called().len);
    try std.testing.expectEqual(1, stub.delivered[1].load(.acquire));
    try expectNoOutboxLock(harness);
}

test "two workers at once, as two servers during a deploy, send each row once" {
    const harness = try Harness.create(.{});
    defer harness.destroy();
    _ = try harness.conn.exec("update guests set email = 'ana@example.com' where id = 1", .{});
    const rows_count = 12;
    for (0..rows_count) |_| try queue(harness, .claim_confirmation, "ana@example.com", 10);
    var stub: Stub = .{ .pause_ms = 15 };
    var logs: [2]std.Io.Writer.Allocating = .{ .init(gpa), .init(gpa) };
    defer for (&logs) |*log| log.deinit();
    var workers: [2]mailer.Worker = undefined;
    for (&workers, &logs) |*worker, *log| worker.* = try testWorker(harness, &stub, 100, log);
    defer for (&workers) |*worker| worker.deinit(gpa);
    for (&workers) |*worker| try worker.start();
    const waited = waitAllSent(harness, 10_000);
    for (&workers) |*worker| worker.stop();
    try waited;
    var calls: [rows_count + 1]u32 = @splat(0);
    for (stub.called()) |id| calls[@intCast(id)] += 1;
    for (calls[1..]) |count| try std.testing.expectEqual(1, count);
    try harness.expectRows(rows_count, "select count(*) from email_outbox where attempts = 1");
}

test "the worker's loop survives its database connections being killed, and sends after" {
    const harness = try Harness.create(.{});
    defer harness.destroy();
    _ = try harness.conn.exec("update guests set email = 'ana@example.com' where id = 1", .{});
    var stub: Stub = .{};
    var log: std.Io.Writer.Allocating = .init(gpa);
    defer log.deinit();
    var worker = try testWorker(harness, &stub, 100, &log);
    defer worker.deinit(gpa);
    try worker.start();
    defer worker.stop();
    try std.testing.io.sleep(.fromMilliseconds(100), .awake);
    // As a database restart does to every session but the test's own.
    _ = try harness.conn.exec("select pg_terminate_backend(pid) from pg_stat_activity " ++
        "where datname = current_database() and pid <> pg_backend_pid()", .{});
    try queue(harness, .login_code, "ana@example.com", 0);
    try waitAllSent(harness, 5_000);
    try std.testing.expectEqualSlices(i64, &.{1}, stub.called());
}
