//! What every handler can reach, and `dispatch`, which runs every request. It reads the clock
//! and the random bytes once, takes the thread's scratch, refuses a request that is not a GET
//! or a HEAD from another origin, loads the session for the routes that show one, calls the
//! handler, and writes the one log line: method, route pattern, status, duration and guest id.
//! It never logs a path, a query, a header value or a body, because an invite link carries its
//! token in the path.

const std = @import("std");
const assert = std.debug.assert;
const httpz = @import("httpz");
const pg = @import("pg");
const core = @import("core");
const views = @import("views");
const db = @import("db");
const Config = @import("config").Config;
const ScratchPool = @import("main.zig").ScratchPool;
const htmx = @import("htmx.zig");
const static = @import("static.zig");

const limits = core.limits;
const login = core.login;
const token = core.token;
const Timestamp = core.time.Timestamp;

const log = std.log.scoped(.request);

pub const session_cookie = "wedding_session";

pub const App = struct {
    config: *const Config,
    io: std.Io,
    /// `static/`, opened at start-up. Handlers open files below it.
    static_dir: std.Io.Dir,
    /// The commit the binary was built from, or `dev`.
    build_id: []const u8,
    /// A connection for each handler thread and the outbox worker, opened at start-up.
    pool: *pg.Pool,
    /// `SECRET_KEY`, decoded at start-up.
    secret_key: token.SecretKey,
    /// One scratch buffer per handler thread.
    scratches: *ScratchPool,
    /// Where each request's log line goes. Null sends it to `std.log`; a test points it at a
    /// buffer to read what was logged.
    log_sink: ?*std.Io.Writer = null,
    /// Set once the warning that `X-Forwarded-For` is missing behind HTTPS has been logged.
    proxy_warned: std.atomic.Value(bool) = .init(false),

    /// Every request with a route. It returns no error: a handler's error becomes a 500 here,
    /// so http.zig's own handler, which logs the raw URL, never sees one.
    pub fn dispatch(
        app: *App,
        route: *const Route,
        req: *httpz.Request,
        res: *httpz.Response,
    ) !void {
        const started = std.Io.Timestamp.now(app.io, .awake);
        res.header("Referrer-Policy", "same-origin");
        const lease = app.scratches.acquire();
        defer app.scratches.release(lease);
        var context: RequestContext = .{
            .app = app,
            .req = req,
            .res = res,
            .route = route,
            .now = undefined,
            .random = undefined,
            .scratch = lease.scratch,
            .client_ip = core.client_ip.fromForwardedFor(lastForwardedFor(req)),
        };
        const ran = run(&context);
        const failure = if (ran == null) clearRequestError(req, res) else ran;
        if (failure) |err| fail(&context, err);
        noStore(res);
        app.logRequest(.{
            .method = @tagName(req.method),
            .pattern = route.pattern,
            .status = res.status,
            .duration_us = elapsedUs(app.io, started),
            .guest = context.guest,
            .failure = failure,
        });
    }

    /// A path no route has. It gets the same 404 page as a link that works for nobody.
    pub fn notFound(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
        const started = std.Io.Timestamp.now(app.io, .awake);
        res.header("Referrer-Policy", "same-origin");
        renderNotFound(app, res) catch |err| failResponse(res, err);
        noStore(res);
        app.logRequest(.{
            .method = @tagName(req.method),
            .pattern = "(no route)",
            .status = res.status,
            .duration_us = elapsedUs(app.io, started),
            .guest = null,
            .failure = null,
        });
    }

    /// http.zig calls this for an error `dispatch` or `notFound` returned, which they never do.
    /// It is defined so that http.zig's default, which logs the raw URL, cannot run.
    pub fn uncaughtError(_: *App, req: *httpz.Request, res: *httpz.Response, err: anyerror) void {
        log.err("{t} failed outside a route: {t}", .{ req.method, err });
        failResponse(res, err);
    }

    const LogLine = struct {
        method: []const u8,
        pattern: []const u8,
        status: u16,
        duration_us: i64,
        guest: ?core.state.GuestId,
        failure: ?anyerror,
    };

    /// What the request line adds after an error's name, in the same line, so no other line
    /// can come between them. For a stored row core refuses, which row and by which rule, never
    /// its value: the row fails only the requests that load it, each with a 500.
    const Reason = struct {
        err: anyerror,

        pub fn format(reason: Reason, w: *std.Io.Writer) std.Io.Writer.Error!void {
            switch (reason.err) {
                error.OutOfMemory => try w.writeAll(": the request scratch is full"),
                // Read on the thread that caught the error, right after: see `last_invalid`.
                error.StoredRowInvalid => try w.print(
                    ": {s}: {f}",
                    .{ db.check.lastInvalid().lead(), db.check.lastInvalid() },
                ),
                else => {},
            }
        }
    };

    fn logRequest(app: *App, line: LogLine) void {
        var guest_buffer: [24]u8 = undefined;
        const guest = if (line.guest) |id|
            // An i64, at most 19 digits and a sign, so it fits; the comptime block checks the type.
            std.fmt.bufPrint(&guest_buffer, "{d}", .{@backingInt(id)}) catch unreachable
        else
            "-";
        const format = "{s} {s} {d} {d}us guest={s}";
        const args = .{ line.method, line.pattern, line.status, line.duration_us, guest };
        if (line.failure) |err| {
            const reason: Reason = .{ .err = err };
            if (app.log_sink) |sink| {
                sink.print(format ++ " error={t}{f}\n", args ++ .{ err, reason }) catch return;
            } else log.err(format ++ " error={t}{f}", args ++ .{ err, reason });
            return;
        }
        if (app.log_sink) |sink| {
            sink.print(format ++ "\n", args) catch return;
        } else log.info(format, args);
    }

    /// Logs once that a request arrived with no usable `X-Forwarded-For` while cookies are
    /// `Secure`, which in production means the proxy in front is not Caddy as configured. The
    /// header's value is never logged.
    fn warnProxy(app: *App) void {
        if (!app.config.cookie_secure) return;
        if (app.proxy_warned.swap(true, .monotonic)) return;
        log.warn("X-Forwarded-For is missing or not one address, and COOKIE_SECURE is true: " ++
            "rate limits count every such request under one key; check the proxy", .{});
    }
};

/// A route's pattern, its handler and what it needs loaded before the handler runs.
pub const Route = struct {
    /// As registered, such as `/i/:token`. It is what the log line names.
    pattern: []const u8,
    needs: Needs,
    handle: *const fn (context: *RequestContext) anyerror!void,

    pub const Needs = enum {
        /// Static files and `/healthz`, which take no connection from the pool.
        nothing,
        /// A connection for the handler.
        database,
        /// A connection, and the session the cookie names, loaded and decided.
        session,
    };
};

/// One request as a handler sees it.
pub const RequestContext = struct {
    app: *App,
    req: *httpz.Request,
    res: *httpz.Response,
    route: *const Route,
    /// Read once per request.
    now: Timestamp,
    /// Read once per request. A decision that makes a token or code takes these.
    random: [32]u8,
    /// Our own memory for this request, reset when it ends. Nothing the response holds may
    /// point into it, since the response is written after `dispatch` returns.
    scratch: std.mem.Allocator,
    /// The rate-limit key, from `X-Forwarded-For`.
    client_ip: core.client_ip.ClientIp,
    /// Set for routes that need the database.
    conn: *pg.Conn = undefined,
    /// The session the cookie names, loaded for `.session` routes whether or not it signs in.
    session: ?login.Session = null,
    /// Whether `login.decideSession` signed the session in.
    signed_in: bool = false,
    /// The guest the request is about, for the log line.
    guest: ?core.state.GuestId = null,

    /// Secrets for a decision about codes.
    pub fn secrets(context: *const RequestContext) login.Secrets {
        return .{ .random = &context.random, .key = context.app.secret_key };
    }

    /// The key for `db.load` and the rate limits.
    pub fn emailRequest(
        context: *const RequestContext,
        email: core.email_address.EmailAddress,
    ) db.load.Request {
        return .{ .email = email, .ip = context.client_ip.slice(), .now = context.now };
    }
};

/// Runs the request, returning the error that stopped it, if any.
fn run(context: *RequestContext) ?anyerror {
    const app = context.app;
    app.io.randomSecure(&context.random) catch |err| return err;
    const read = std.Io.Timestamp.now(app.io, .real).toMicroseconds();
    context.now = core.time.clock(.fromMicroseconds(read)) catch |err| return err;
    // http.zig drops headers past the table's size without a word, so a request that filled it
    // may have lost the `X-Forwarded-For` Caddy appended, and would count under `unknown`.
    if (headersFull(context.req)) return tooManyHeaders(context.req, context.res);
    if (context.client_ip.isUnknown()) app.warnProxy();
    if (!isSafe(context.req.method)) {
        const allowed = core.origin.allows(.{
            .base_url = app.config.base_url,
            .origin = context.req.header("origin"),
        });
        if (!allowed) return forbidden(context.req, context.res);
    }
    switch (context.route.needs) {
        .nothing => {
            context.route.handle(context) catch |err| return err;
            return null;
        },
        .database, .session => {},
    }
    // Static files need none, so a connection is taken only for the routes that do.
    context.conn = db.connect.acquire(app.pool) catch |err| return err;
    defer app.pool.release(context.conn);
    if (context.route.needs == .session) loadSession(context) catch |err| return err;
    context.route.handle(context) catch |err| return err;
    return null;
}

/// The last `X-Forwarded-For` line: a proxy that adds its own line puts it after the visitor's.
fn lastForwardedFor(req: *const httpz.Request) ?[]const u8 {
    var last: ?[]const u8 = null;
    var lines = req.headers.getAll("x-forwarded-for");
    // Each pass takes one of the request's headers, of which there are at most the table's size.
    for (0..req.headers.keys.len) |_| last = lines.next() orelse break;
    return last;
}

/// Whether http.zig's header table is full, so headers after it may have been dropped.
fn headersFull(req: *const httpz.Request) bool {
    return req.headers.len == req.headers.keys.len;
}

fn tooManyHeaders(req: *const httpz.Request, res: *httpz.Response) ?anyerror {
    answerItself(req, res, .{
        .status = 431,
        .plain = "Too many request headers\n",
        .alert = refused_alert,
    });
    return null;
}

/// What an htmx request is told when `dispatch` answers it itself. Each holds for a change
/// that was never made and, after a 500, for one that committed before what followed failed.
const refused_alert = "We couldn't take that request. Reload the page to see what was saved, " ++
    "then try again.";
const failed_alert = "Something went wrong on our side. Reload the page to see what was saved.";

/// The layout's element for `alert`, which every page has.
pub const alert_target = "#request-error";

const ItselfAnswer = struct {
    status: u16,
    /// The body a plain request gets.
    plain: []const u8,
    /// The sentence an htmx request gets, as text.
    alert: []const u8,
};

/// An answer `dispatch` writes itself, without a handler's view. htmx 4.0.2 swaps every status
/// but 204 and 304 into the form's target, which would replace the form and what was typed, so
/// an htmx request's answer goes into the layout's alert element instead. htmx reads
/// `HX-Retarget` and `HX-Reswap` on an error status too.
fn answerItself(req: *const httpz.Request, res: *httpz.Response, answer: ItselfAnswer) void {
    res.status = answer.status;
    res.content_type = .TEXT;
    switch (htmx.reply(req)) {
        .page => res.body = answer.plain,
        .fragment => {
            res.header("HX-Retarget", alert_target);
            res.header("HX-Reswap", "innerHTML");
            res.body = answer.alert;
        },
    }
}

/// Ends a fragment with the page's alert emptied out of band, so the text of an earlier 500 or
/// 403 does not stay beside the section's new answer. Done here, after the handler, so no
/// handler can leave it out. A fragment is an htmx POST's HTML body: a GET always answers a
/// whole page, which has its own empty alert, and an answer with no body, such as
/// `HX-Redirect` or `HX-Refresh`, loads a page.
fn clearRequestError(req: *const httpz.Request, res: *httpz.Response) ?anyerror {
    if (sent(res)) return null;
    if (isSafe(req.method) or htmx.reply(req) == .page) return null;
    if (res.content_type != .HTML or res.writer().end == 0) return null;
    views.layout.renderRequestErrorCleared(res.writer()) catch |err| return err;
    return null;
}

/// A page or fragment holds the guest's party once signed in, so the browser keeps none of
/// them: back after signing out must not show one. Static files and the calendar file keep
/// their own caching: the calendar is not HTML, and a static file, an HTML one too, sets its
/// own header, even where nothing is sent yet, such as for a HEAD or an empty file.
fn noStore(res: *httpz.Response) void {
    if (sent(res) or res.headers.has(static.cache_control_header)) return;
    if (res.content_type == .HTML) res.header("Cache-Control", "no-store");
}

/// Whether the response has started going out, so no header or body can be added: a handler
/// that streams, such as `static.zig`, sent its headers with its first chunk, or ended the
/// response itself when the client went away. http.zig's `header` asserts it is not
/// `written`, and a header added after the first chunk would never be sent. Only `noStore`'s
/// use has a test, a static file cut off mid-body; no handler streams and then fails, so the
/// guards in `clearRequestError` and `fail` are hardening no test reaches.
fn sent(res: *const httpz.Response) bool {
    return res.written or res.chunked;
}

fn isSafe(method: httpz.Method) bool {
    return method == .GET or method == .HEAD;
}

/// A request that is not a GET or a HEAD, from an origin that is not ours, changes nothing.
fn forbidden(req: *const httpz.Request, res: *httpz.Response) ?anyerror {
    answerItself(req, res, .{ .status = 403, .plain = "Forbidden\n", .alert = refused_alert });
    return null;
}

/// Loads the cookie's session and decides whether it signs in. Marking it seen is applied in
/// a short transaction of its own, before the handler's: it writes the session's row without
/// holding the guest's, so it may take no other lock.
fn loadSession(context: *RequestContext) !void {
    const cookie = context.req.cookies().get(session_cookie) orelse return;
    const session_token = token.parseSessionToken(cookie) orelse return;
    const conn = context.conn;
    context.session = try db.connect.readTransaction(conn, db.load.session, .{
        conn,
        session_token,
    });
    const found: ?*const login.Session = if (context.session) |*session| session else null;
    const decision = login.decideSession(found, context.now);
    context.signed_in = decision.outcome == .signed_in;
    if (context.signed_in) context.guest = context.session.?.guest;
    if (decision.actions_count == 0) return;
    try db.connect.transaction(conn, db.apply.applyAll, .{ conn, decision.slice(), &.{} });
}

/// The response to a request that failed, which says nothing about why.
fn fail(context: *RequestContext, _: anyerror) void {
    // A response already going out cannot become a 500; the request line records the error.
    // As `static.zig`'s `abort` does, `written` keeps http.zig from sending the final chunk,
    // which would pass the cut-off body as whole, and the connection is closed.
    if (sent(context.res)) {
        context.res.written = true;
        context.res.conn.handover = .close;
        return;
    }
    // Anything the handler set is dropped, a cookie included, since its change rolled back.
    context.res.headers.reset();
    context.res.clearWriter();
    context.res.header("Referrer-Policy", "same-origin");
    answerItself(context.req, context.res, .{
        .status = 500,
        .plain = failed_body,
        .alert = failed_alert,
    });
}

const failed_body = "Internal server error\n";

fn failResponse(res: *httpz.Response, _: anyerror) void {
    res.status = 500;
    res.content_type = .TEXT;
    res.body = failed_body;
}

fn elapsedUs(io: std.Io, started: std.Io.Timestamp) i64 {
    return started.durationTo(std.Io.Timestamp.now(io, .awake)).toMicroseconds();
}

/// The 404 page.
pub fn renderNotFound(app: *const App, res: *httpz.Response) !void {
    res.status = 404;
    res.content_type = .HTML;
    try views.landing.renderNotFound(res.writer(), .{ .layout = layout(app, "Not found") });
}

/// The layout every page shares. The Open Graph URL is always `/`, never the page's own path.
pub fn layout(app: *const App, title: []const u8) views.layout.View {
    return .{
        .title = .{ .text = title },
        .description = .{ .text = "October 14, 2027" },
        .base_url = .{ .text = app.config.base_url },
        .path = .{ .text = "/" },
        .build_id = .{ .text = app.build_id },
    };
}

/// The bytes a request may take from its scratch, which must hold the largest state any
/// route loads with room to render the emails it queues: a party, as `db.load.party` reads it,
/// its message, and one email's text and HTML bodies.
const party_load_bytes = limits.party_guests_max *
    (@sizeOf(core.state.Member) + limits.name_bytes_max) + @alignOf(core.state.Member);
/// Each email's bodies, and what a confirmation also takes: the save-the-date it renders and
/// its two absolute URLs, `BASE_URL` with `/save-the-date.ics` and with `/`.
const emails_bytes = limits.emails_per_decision_max * (limits.email_text_bytes_max +
    limits.email_html_bytes_max + views.landing.save_the_date_bytes_max +
    2 * limits.base_url_bytes_max + "/save-the-date.ics".len + "/".len);

/// An RSVP request loads its party twice at most: with `.change` to decide, and with `.read`
/// after the change committed, with its message, to show the party as it now is. Each load
/// holds every guest a party may have, plus-ones included, and the message.
const rsvp_bytes = 2 * (party_load_bytes + limits.message_bytes_max);

comptime {
    // `logRequest` prints a guest id into 24 bytes: an i64 has at most 19 digits and a sign.
    assert(@typeInfo(core.state.GuestId).@"enum".tag_type == i64);
    assert(limits.request_scratch_bytes_max >= party_load_bytes + limits.message_bytes_max +
        emails_bytes);
    assert(limits.request_scratch_bytes_max >= rsvp_bytes);
    assert(limits.handler_threads_count <= ScratchPool.slots_max);
}
