//! `wedding smoke`: drives the built `wedding-server` over HTTP as a guest does with JavaScript
//! off. It starts the server on a free port against the development database, opens the
//! first guest's link that has no email yet, adds an email, follows the redirect home, gets the
//! calendar file, then signs in again without the first cookie, reading the code from
//! `email_outbox` as the guest would read the email. It sends `Origin` as a browser does, and
//! checks that a POST without it is refused.
//!
//! When it ends, passing or not, it stops the server and puts the guest back as it found it:
//! no email, and none of the sessions, codes or outbox rows the run made. The server's log is
//! left in `.dev/smoke-server.log`, which it checks holds no token, email, code or cookie.

const std = @import("std");
const assert = std.debug.assert;
const pg = @import("pg");
const core = @import("core");
const db = @import("db");
const config_module = @import("config");
const dev_db = @import("dev_db.zig");

const server_path = "zig-out/bin/wedding-server";
const log_path = ".dev/smoke-server.log";
/// The address the requests say they come from, as Caddy would add it: TEST-NET-1, which no
/// guest has, so the run's rate-limit rows are its own.
const forwarded_for = "192.0.2.10";
/// How long the server may take to answer `/healthz`.
const start_polls_max = 200;
const start_poll_ms = 50;
const response_bytes_max = 64 * 1024;
const request_bytes_max = 4 * 1024;
const log_bytes_max = 64 * 1024;

/// The same as `wedding dev-db` takes, so smoke can ask it whether the cluster is this one.
pub const Context = dev_db.Context;

pub fn run(gpa: std.mem.Allocator, caller: Context, args: []const []const u8) !bool {
    const w = caller.w;
    if (args.len != 0) {
        try w.writeAll("usage: wedding smoke\n");
        return false;
    }
    // Whatever the shell says, smoke and the server it starts send no email, so neither reads the
    // caller's `MAILER` or `RESEND_API_KEY`. The server's environment is cloned from this one.
    var env = try caller.environ_map.clone(gpa);
    defer env.deinit();
    try env.put("MAILER", "log");
    const context: Context = .{ .io = caller.io, .w = w, .environ_map = &env };
    var problem: config_module.Problem = undefined;
    const config = config_module.parse(context.environ_map, &problem) catch {
        try w.print("smoke: {s} {s}\n", .{ problem.variable, problem.reason });
        return false;
    };
    std.Io.Dir.cwd().access(context.io, server_path, .{}) catch {
        try w.print("smoke: {s} is missing; run zig build first\n", .{server_path});
        return false;
    };
    // It claims a guest and deletes that guest's sessions and codes when it ends, so it runs only
    // on the development cluster of this checkout, never on a database with real guests.
    if (!try dev_db.isThisCluster(gpa, context, &config)) {
        try w.writeAll("smoke: DATABASE_URL must reach this checkout's development cluster, " ++
            "running; start it with wedding dev-db\n");
        return false;
    }
    var storage: db.connect.Storage = undefined;
    var url_problem: db.connect.Problem = undefined;
    const target: db.connect.Target = .{ .config = &config, .program = .wedding };
    const options = db.connect.options(target, &storage, &url_problem) catch {
        try w.print("smoke: {s}\n", .{url_problem.message()});
        return false;
    };
    var refusal: db.connect.Refusal = undefined;
    var conn = db.connect.open(context.io, gpa, options, &refusal) catch |err| {
        try w.print("smoke: cannot reach the database; run wedding dev-db: {f}\n", .{&refusal});
        return err;
    };
    defer conn.deinit();

    var guest: Guest = undefined;
    if (!try findGuest(&conn, &guest)) {
        try w.writeAll("smoke: no guest in an open round has a link and no email; " ++
            "run wedding dev-db reset\n");
        return false;
    }
    var random: [4]u8 = undefined;
    context.io.random(&random);
    var email_buffer: [64]u8 = undefined;
    const suffix = std.mem.readInt(u32, &random, .little);
    guest.email = try std.fmt.bufPrint(&email_buffer, "smoke-{x:0>8}@example.com", .{suffix});
    defer restoreGuest(&conn, &guest, w) catch |err| std.log.err("smoke: {t}", .{err});

    const port = try freePort(context.io);
    var smoke: Smoke = .{ .io = context.io, .w = w, .port = port, .conn = &conn, .guest = &guest };
    const passed = try withServer(gpa, context, &smoke);
    if (!passed) {
        try w.print("smoke: failed at {s}; the server's log is in {s}\n", .{
            smoke.step,
            log_path,
        });
        return false;
    }
    return checkLog(context, &smoke);
}

/// Runs the flow against a server it starts, and stops the server however the flow ends, so
/// the log is complete when `checkLog` reads it.
fn withServer(gpa: std.mem.Allocator, context: Context, smoke: *Smoke) !bool {
    var server: Server = try .start(gpa, context, smoke.port);
    defer server.stop(context.io);
    return smoke.flow() catch |err| {
        try context.w.print("smoke: {s}: {t}\n", .{ smoke.step, err });
        return false;
    };
}

const Guest = struct {
    id: i64,
    token: [core.token.invite_token_text_bytes]u8,
    email: []const u8,
};

const guest_sql =
    \\select g.id, g.invite_token from guests g
    \\join parties p on p.id = g.party_id
    \\join invite_rounds r on r.id = p.round_id
    \\where g.invite_token is not null and g.email is null
    \\  and r.opens_at <= (now() at time zone 'utc')
    \\order by g.id limit 1
;

fn findGuest(conn: *pg.Conn, guest: *Guest) !bool {
    var row = (try conn.row(guest_sql, .{})) orelse return false;
    defer row.deinit() catch |err| std.log.err("smoke: row: {t}", .{err});
    guest.id = try row.get(i64, 0);
    const text = try row.get([]const u8, 1);
    assert(text.len == guest.token.len);
    @memcpy(&guest.token, text);
    return true;
}

/// Puts the guest back: no email, and nothing the run made. No parameters but literals the
/// run wrote itself, so it is one simple query.
fn restoreGuest(conn: *pg.Conn, guest: *const Guest, w: *std.Io.Writer) !void {
    db.connect.transaction(conn, restoreBody, .{ conn, guest }) catch |err| {
        return w.print("smoke: could not put guest {d} back: {t}; run wedding dev-db reset\n", .{
            guest.id,
            err,
        });
    };
    try w.print("smoke: guest {d} put back as it was\n", .{guest.id});
}

fn restoreBody(conn: *pg.Conn, guest: *const Guest) !void {
    _ = try conn.exec("delete from email_outbox where to_email = $1", .{guest.email});
    _ = try conn.exec("delete from login_codes where guest_id = $1", .{guest.id});
    _ = try conn.exec("delete from sessions where guest_id = $1", .{guest.id});
    _ = try conn.exec(
        "update guests set email = null, email_verified_at = null where id = $1",
        .{guest.id},
    );
}

/// A port nothing listens on now. The server binds it a moment later; another program taking
/// it between is possible and fails the run at `/healthz`.
fn freePort(io: std.Io) !u16 {
    const any = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var listener = try any.listen(io, .{});
    defer listener.deinit(io);
    return listener.socket.address.getPort();
}

const Server = struct {
    child: std.process.Child,
    env: std.process.Environ.Map,
    log: std.Io.File,

    fn start(gpa: std.mem.Allocator, context: Context, port: u16) !Server {
        var env = try context.environ_map.clone(gpa);
        errdefer env.deinit();
        var port_buffer: [8]u8 = undefined;
        try env.put("LISTEN_PORT", try std.fmt.bufPrint(&port_buffer, "{d}", .{port}));
        var url_buffer: [64]u8 = undefined;
        try env.put("BASE_URL", try std.fmt.bufPrint(&url_buffer, "http://localhost:{d}", .{port}));
        const log = try std.Io.Dir.cwd().createFile(context.io, log_path, .{});
        errdefer log.close(context.io);
        const child = try std.process.spawn(context.io, .{
            .argv = &.{server_path},
            .environ_map = &env,
            .stdin = .ignore,
            .stdout = .{ .file = log },
            .stderr = .{ .file = log },
        });
        return .{ .child = child, .env = env, .log = log };
    }

    fn stop(server: *Server, io: std.Io) void {
        server.child.kill(io);
        server.log.close(io);
        server.env.deinit();
    }
};

const Smoke = struct {
    io: std.Io,
    w: *std.Io.Writer,
    port: u16,
    conn: *pg.Conn,
    guest: *const Guest,
    /// The step running, for the failure message.
    step: []const u8 = "starting the server",
    response_buffer: [response_bytes_max]u8 = undefined,
    first_cookie: [core.token.session_token_text_bytes]u8 = undefined,
    second_cookie: [core.token.session_token_text_bytes]u8 = undefined,
    code: [core.token.login_code_digits]u8 = undefined,

    /// The first browser: the link, the email, home and the calendar file.
    fn flow(smoke: *Smoke) !bool {
        try smoke.waitForServer();
        var path_buffer: [32]u8 = undefined;
        const link = try std.fmt.bufPrint(&path_buffer, "/i/{s}", .{&smoke.guest.token});
        var form_buffer: [128]u8 = undefined;
        const email_form = try std.fmt.bufPrint(&form_buffer, "email={s}", .{smoke.guest.email});

        smoke.step = "opening the invite link";
        var response = try smoke.send(.{
            .method = "GET",
            .path = link,
        });
        try expect(response.status == 200 and response.has("name=\"email\""));

        smoke.step = "refusing a POST without Origin";
        response = try smoke.send(.{
            .method = "POST",
            .path = link,
            .body = email_form,
            .origin = false,
        });
        try expect(response.status == 403);

        smoke.step = "adding an email";
        response = try smoke.send(.{
            .method = "POST",
            .path = link,
            .body = email_form,
        });
        try expect(response.status == 303);
        try expect(std.mem.eql(u8, response.header("location") orelse "", "/"));
        try response.cookie(&smoke.first_cookie);

        smoke.step = "following the redirect home, signed in, with no token in the URL";
        response = try smoke.send(.{
            .method = "GET",
            .path = "/",
            .cookie = &smoke.first_cookie,
        });
        try expect(response.status == 200 and response.has("You're on the list"));
        try expect(!response.has(&smoke.guest.token));

        smoke.step = "downloading the calendar file";
        response = try smoke.send(.{
            .method = "GET",
            .path = "/save-the-date.ics",
        });
        try expect(response.status == 200 and response.has("BEGIN:VCALENDAR"));
        const content_type = response.header("content-type") orelse "";
        try expect(std.mem.startsWith(u8, content_type, "text/calendar"));
        return smoke.signInAgain(email_form);
    }

    /// The second browser: the same guest signs in with a code, and then out.
    fn signInAgain(smoke: *Smoke, email_form: []const u8) !bool {
        smoke.step = "asking for a code without a cookie";
        var response = try smoke.send(.{
            .method = "POST",
            .path = "/login",
            .body = email_form,
        });
        try expect(response.status == 200 and response.has("name=\"code\""));

        smoke.step = "reading the code from email_outbox";
        try smoke.readCode();

        smoke.step = "entering the code";
        var code_form_buffer: [160]u8 = undefined;
        const code_form = try std.fmt.bufPrint(&code_form_buffer, "{s}&code={s}", .{
            email_form,
            &smoke.code,
        });
        response = try smoke.send(.{
            .method = "POST",
            .path = "/login/code",
            .body = code_form,
        });
        try expect(response.status == 303);
        // `/rsvp` arrives with package 4; until then the redirect is checked, not followed.
        try expect(std.mem.eql(u8, response.header("location") orelse "", "/rsvp"));
        try response.cookie(&smoke.second_cookie);

        smoke.step = "the code's session signing in, and the first cookie's not";
        response = try smoke.send(.{
            .method = "GET",
            .path = "/",
            .cookie = &smoke.second_cookie,
        });
        try expect(response.status == 200 and response.has("You're on the list"));
        response = try smoke.send(.{
            .method = "GET",
            .path = "/",
            .cookie = &smoke.first_cookie,
        });
        try expect(response.status == 200 and !response.has("You're on the list"));

        smoke.step = "signing out";
        response = try smoke.send(.{
            .method = "POST",
            .path = "/logout",
            .body = "",
            .cookie = &smoke.second_cookie,
        });
        try expect(response.status == 303);
        response = try smoke.send(.{
            .method = "GET",
            .path = "/",
            .cookie = &smoke.second_cookie,
        });
        try expect(response.status == 200 and !response.has("You're on the list"));

        smoke.step = "the flow";
        try smoke.w.writeAll("smoke: link, email, home, calendar, code, sign-in and sign-out " ++
            "pass\n");
        return true;
    }

    fn waitForServer(smoke: *Smoke) !void {
        for (0..start_polls_max) |_| {
            if (smoke.send(.{ .method = "GET", .path = "/healthz" })) |response| {
                if (response.status == 200) return;
            } else |err| switch (err) {
                error.ConnectionRefused => {},
                else => return err,
            }
            try smoke.io.sleep(.fromMilliseconds(start_poll_ms), .awake);
        }
        return error.ServerDidNotStart;
    }

    fn readCode(smoke: *Smoke) !void {
        var row = (try smoke.conn.row(
            \\select body_text from email_outbox
            \\where kind = 'login_code' and to_email = $1 order by id desc limit 1
        , .{smoke.guest.email})) orelse return error.NoCodeQueued;
        defer row.deinit() catch |err| std.log.err("smoke: row: {t}", .{err});
        const text = try row.get([]const u8, 0);
        const marker = "Your sign-in code is ";
        const start = (std.mem.indexOf(u8, text, marker) orelse return error.NoCodeInEmail) +
            marker.len;
        if (text.len < start + smoke.code.len) return error.NoCodeInEmail;
        smoke.code = text[start..][0..smoke.code.len].*;
    }

    const Request = struct {
        method: []const u8,
        path: []const u8,
        /// Form-encoded; a POST always has one.
        body: ?[]const u8 = null,
        origin: bool = true,
        /// The session cookie's value.
        cookie: ?*const [core.token.session_token_text_bytes]u8 = null,
    };

    /// One request on a connection of its own, which the server closes after answering.
    fn send(smoke: *Smoke, request: Request) !Response {
        const address = try std.Io.net.IpAddress.parse("127.0.0.1", smoke.port);
        const stream = try address.connect(smoke.io, .{ .mode = .stream });
        defer stream.close(smoke.io);
        var write_buffer: [request_bytes_max]u8 = undefined;
        var writer = stream.writer(smoke.io, &write_buffer);
        const out = &writer.interface;
        try out.print("{s} {s} HTTP/1.1\r\nHost: localhost:{d}\r\nConnection: close\r\n", .{
            request.method,
            request.path,
            smoke.port,
        });
        try out.print("X-Forwarded-For: {s}\r\n", .{forwarded_for});
        if (request.origin) try out.print("Origin: http://localhost:{d}\r\n", .{smoke.port});
        if (request.cookie) |value| try out.print("Cookie: wedding_session={s}\r\n", .{value});
        if (request.body) |body| {
            try out.print("Content-Type: application/x-www-form-urlencoded\r\n" ++
                "Content-Length: {d}\r\n\r\n{s}", .{ body.len, body });
        } else try out.writeAll("\r\n");
        try out.flush();
        var reader = stream.reader(smoke.io, &.{});
        const len = try reader.interface.readSliceShort(&smoke.response_buffer);
        if (len == smoke.response_buffer.len) return error.ResponseTooLong;
        const response = try Response.parse(smoke.response_buffer[0..len]);
        // Every response says it, whatever its status.
        try expect(std.mem.eql(u8, response.header("referrer-policy") orelse "", "same-origin"));
        return response;
    }
};

const Response = struct {
    status: u16,
    head: []const u8,
    body: []const u8,

    fn parse(raw: []const u8) !Response {
        const head_end = std.mem.indexOf(u8, raw, "\r\n\r\n") orelse return error.BadResponse;
        if (head_end < 12 or !std.mem.startsWith(u8, raw, "HTTP/1.1 ")) return error.BadResponse;
        return .{
            .status = try std.fmt.parseInt(u16, raw[9..12], 10),
            .head = raw[0..head_end],
            .body = raw[head_end + 4 ..],
        };
    }

    fn has(response: *const Response, text: []const u8) bool {
        return std.mem.indexOf(u8, response.body, text) != null;
    }

    /// The first header named `name`, in any case.
    fn header(response: *const Response, name: []const u8) ?[]const u8 {
        var lines = std.mem.splitSequence(u8, response.head, "\r\n");
        _ = lines.next();
        // Each pass reads one line of the head.
        for (0..response.head.len) |_| {
            const line = lines.next() orelse return null;
            const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
            if (!std.ascii.eqlIgnoreCase(line[0..colon], name)) continue;
            return std.mem.trim(u8, line[colon + 1 ..], " ");
        }
        return null;
    }

    /// Copies the session cookie the response set, which must carry the design's attributes.
    fn cookie(response: *const Response, out: *[core.token.session_token_text_bytes]u8) !void {
        const set_cookie = response.header("set-cookie") orelse return error.NoCookieSet;
        const prefix = "wedding_session=";
        if (!std.mem.startsWith(u8, set_cookie, prefix)) return error.WrongCookie;
        const value_end = std.mem.indexOfScalar(u8, set_cookie, ';') orelse
            return error.WrongCookie;
        const value = set_cookie[prefix.len..value_end];
        if (value.len != out.len) return error.WrongCookie;
        const attributes = [_][]const u8{
            "Path=/",
            "Max-Age=15552000",
            "HttpOnly",
            "SameSite=Lax",
        };
        for (attributes) |attribute| {
            if (std.mem.indexOf(u8, set_cookie, attribute) == null) {
                return error.CookieAttributeMissing;
            }
        }
        out.* = value[0..out.len].*;
    }
};

fn expect(ok: bool) !void {
    if (!ok) return error.UnexpectedResponse;
}

/// The server's log holds the method, the route, the status, the time and the guest of each
/// request, and none of the run's secrets.
fn checkLog(context: Context, smoke: *const Smoke) !bool {
    var buffer: [log_bytes_max]u8 = undefined;
    const log = try std.Io.Dir.cwd().readFile(context.io, log_path, &buffer);
    const secrets = [_][]const u8{
        &smoke.guest.token,
        smoke.guest.email,
        &smoke.code,
        &smoke.first_cookie,
        &smoke.second_cookie,
    };
    for (secrets) |secret| {
        if (std.mem.indexOf(u8, log, secret) == null) continue;
        try context.w.print("smoke: {s} holds a secret the run used\n", .{log_path});
        return false;
    }
    if (std.mem.indexOf(u8, log, "POST /login/code 303 ") == null) {
        try context.w.print("smoke: {s} has no line for the code's request\n", .{log_path});
        return false;
    }
    try context.w.print("smoke: {s} holds no token, email, code or cookie\n", .{log_path});
    return true;
}
