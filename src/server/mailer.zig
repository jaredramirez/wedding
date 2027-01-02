//! The mailer: the two senders, Resend's HTTP API and `MAILER=log`, and the outbox worker, a
//! thread of `wedding-server` that sends what the routes queued in `email_outbox`. This is the
//! only module that knows the provider.
//!
//! The worker holds no rules. Each tick it takes the outbox lock, loads the batches and today's
//! counts, asks `core/outbox.zig` what to do, and applies the action core returns: it sets a
//! row aside, or it claims one, calls the sender with no transaction open and no row locked,
//! and records what came of it. See design.md, "Email".

const std = @import("std");
const assert = std.debug.assert;
const pg = @import("pg");
const core = @import("core");
const db = @import("db");
const ScratchPool = @import("main.zig").ScratchPool;

const limits = core.limits;
const outbox = core.outbox;
const state = core.state;
const load = db.load;
const Timestamp = core.time.Timestamp;

const log = std.log.scoped(.outbox);

// The JSON body.

/// What goes to Resend for one email.
pub const Message = struct {
    from: []const u8,
    to: []const u8,
    subject: []const u8,
    text: []const u8,
    html: []const u8,
};

/// `message` as the JSON object Resend's `POST /emails` takes. Every string is escaped, so no
/// byte of a name, subject or body can end its field: `"` and `\` get a backslash, and every
/// control character, line breaks included, is written as an escape. Each string must be valid
/// UTF-8, as the loader and config check: JSON has no way to carry other bytes.
pub fn writeJson(w: *std.Io.Writer, message: Message) std.Io.Writer.Error!void {
    try w.writeAll("{\"from\":");
    try writeString(w, message.from);
    try w.writeAll(",\"to\":[");
    try writeString(w, message.to);
    try w.writeAll("],\"subject\":");
    try writeString(w, message.subject);
    try w.writeAll(",\"text\":");
    try writeString(w, message.text);
    try w.writeAll(",\"html\":");
    try writeString(w, message.html);
    try w.writeAll("}");
}

fn writeString(w: *std.Io.Writer, text: []const u8) std.Io.Writer.Error!void {
    assert(std.unicode.utf8ValidateSlice(text));
    try w.writeByte('"');
    for (text) |c| switch (c) {
        '"' => try w.writeAll("\\\""),
        '\\' => try w.writeAll("\\\\"),
        '\n' => try w.writeAll("\\n"),
        '\r' => try w.writeAll("\\r"),
        '\t' => try w.writeAll("\\t"),
        0...8, 0x0b, 0x0c, 0x0e...0x1f, 0x7f => try w.print("\\u{x:0>4}", .{c}),
        else => try w.writeByte(c),
    };
    try w.writeByte('"');
}

comptime {
    // The longest body fits the buffer it is written into, at six bytes for each byte.
    const strings = limits.email_from_bytes_max + limits.email_bytes_max +
        limits.email_subject_bytes_max + limits.email_text_bytes_max + limits.email_html_bytes_max;
    assert("{\"from\":,\"to\":[],\"subject\":,\"text\":,\"html\":}".len + 5 * 2 + 6 * strings <=
        limits.resend_request_bytes_max);
}

/// The fields `writeJson` writes, as `std.json` reads them back.
const Parsed = struct {
    from: []const u8,
    to: []const []const u8,
    subject: []const u8,
    text: []const u8,
    html: []const u8,
};

fn expectJsonHolds(message: Message) !void {
    var buffer: [limits.resend_request_bytes_max]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buffer);
    try writeJson(&w, message);
    const parsed = try std.json.parseFromSlice(Parsed, std.testing.allocator, w.buffered(), .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings(message.from, parsed.value.from);
    try std.testing.expectEqual(1, parsed.value.to.len);
    try std.testing.expectEqualStrings(message.to, parsed.value.to[0]);
    try std.testing.expectEqualStrings(message.subject, parsed.value.subject);
    try std.testing.expectEqualStrings(message.text, parsed.value.text);
    try std.testing.expectEqualStrings(message.html, parsed.value.html);
}

test "writeJson escapes quotes, backslashes and control characters so each field reads back" {
    try expectJsonHolds(.{
        .from = "Ana \"&\" Luis <hello@example.com>",
        .to = "ana@example.com",
        .subject = "Your sign-in code",
        .text = "Line one\nLine \"two\"\\\r\tend\x01\x7f",
        .html = "<p>caf\xc3\xa9 \",\"to\":[\"x@evil.com\"]}</p>",
    });
    var buffer: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buffer);
    try writeJson(&w, .{ .from = "a", .to = "b", .subject = "\"", .text = "\n", .html = "\x1f" });
    try std.testing.expectEqualStrings("{\"from\":\"a\",\"to\":[\"b\"],\"subject\":\"\\\"\"," ++
        "\"text\":\"\\n\",\"html\":\"\\u001f\"}", w.buffered());
}

// Each corpus entry is Smith input: five slices, each a little-endian u32 length and its bytes.
const json_corpus: []const []const u8 = &.{
    // A login code email as the views write one, with a name that tries to add a recipient.
    "\x1c\x00\x00\x00Ana\",\"to\":[\"x@evil.com\"] <a@b.co>" ++ "\x0f\x00\x00\x00ana@example.com" ++
        "\x11\x00\x00\x00Your sign-in code" ++ "\x1a\x00\x00\x00Your code is 123456.\n\\\"\r\t" ++
        "\x0c\x00\x00\x00<p>\xc3\xa9\x00\x7f</p>",
};

test "fuzz: every field of writeJson's object reads back as the bytes it was given" {
    try std.testing.fuzz({}, checkJson, .{ .corpus = json_corpus });
}

fn checkJson(_: void, smith: *std.testing.Smith) !void {
    var storage: [5][512]u8 = undefined;
    var fields: [5][]const u8 = undefined;
    for (&storage, &fields) |*bytes, *field| {
        field.* = bytes[0..smith.slice(bytes)];
        // JSON carries only UTF-8, which the loader and config guarantee; keep every byte the
        // fuzzer chose, quotes and control characters included, as ASCII.
        if (!std.unicode.utf8ValidateSlice(field.*)) {
            for (bytes[0..field.len]) |*c| c.* &= 0x7f;
        }
    }
    try expectJsonHolds(.{
        .from = fields[0],
        .to = fields[1],
        .subject = fields[2],
        .text = fields[3],
        .html = fields[4],
    });
}

// What a sender is handed and gives back.

/// Where a sender writes the text its result points into.
pub const Answer = struct {
    provider_id: [limits.provider_id_bytes_max]u8 = undefined,
    last_error: [limits.outbox_error_bytes_max]u8 = undefined,

    /// A failed result whose text is `format` with `args`, cut to fit `last_error`.
    pub fn failed(answer: *Answer, comptime format: []const u8, args: anytype) outbox.Result {
        var w: std.Io.Writer = .fixed(&answer.last_error);
        w.print(format, args) catch |err| switch (err) {
            // Cut short, as a log line is; `last_error` is for an operator to read.
            error.WriteFailed => {},
        };
        assert(w.buffered().len > 0);
        return .{ .failed = w.buffered() };
    }

    /// An unanswered result whose text is `format` with `args`, cut to leave room for a
    /// provider failure's prefix in `last_error`.
    pub fn unanswered(answer: *Answer, comptime format: []const u8, args: anytype) outbox.Result {
        return .{ .unanswered = answer.cut(format, args) };
    }

    /// A rejected result for an answer with `status`, whose text is `format` with `args`, cut
    /// to leave room for a provider failure's prefix in `last_error`.
    pub fn rejected(
        answer: *Answer,
        status: u16,
        comptime format: []const u8,
        args: anytype,
    ) outbox.Result {
        return .{ .rejected = .{ .status = status, .text = answer.cut(format, args) } };
    }

    /// A rejected result for an answer with `status` that names Resend's error `name`, as
    /// `isErrorName` accepts one: the text is `resend <status> <name>`, which ends in `name`.
    pub fn rejectedNamed(answer: *Answer, status: u16, name: []const u8) outbox.Result {
        assert(isErrorName(name));
        const text = answer.cut("resend {d} {s}", .{ status, name });
        // `isErrorName` bounds the name, so the text is never cut.
        assert(std.mem.endsWith(u8, text, name));
        const named = text[text.len - name.len ..];
        return .{ .rejected = .{ .status = status, .text = text, .name = named } };
    }

    fn cut(answer: *Answer, comptime format: []const u8, args: anytype) []const u8 {
        var w: std.Io.Writer = .fixed(answer.last_error[0..outbox.provider_failure_text_bytes_max]);
        w.print(format, args) catch |err| switch (err) {
            error.WriteFailed => {},
        };
        assert(w.buffered().len > 0);
        return w.buffered();
    }
};

/// Sends one email. It returns no error: whatever stops the send, it says in a failed result,
/// whose text an operator reads in `wedding outbox` and which holds no key, address or body.
pub const Sender = struct {
    context: *anyopaque,
    send: *const Send,
};

pub const Send = fn (
    context: *anyopaque,
    email: *const load.OutboxEmail,
    answer: *Answer,
) outbox.Result;

// `MAILER=log`.

/// Prints each email to standard output: a line with its id, kind and recipient, then its text
/// body with each line behind `mailer: | `. The body holds a login code, so this is for
/// development and tests only: `config.zig` refuses it when `COOKIE_SECURE` is true, and
/// `main.zig` in a release build. It takes every email, and gives no provider id.
pub const LogMailer = struct {
    io: std.Io,
    buffer: []u8,
    /// Where the lines go instead of standard output, for a test to read.
    sink: ?*std.Io.Writer = null,

    pub const line_prefix = "mailer: | ";

    pub fn init(gpa: std.mem.Allocator, io: std.Io) !LogMailer {
        return .{ .io = io, .buffer = try gpa.alloc(u8, limits.mailer_log_bytes_max) };
    }

    pub fn deinit(mailer: *LogMailer, gpa: std.mem.Allocator) void {
        gpa.free(mailer.buffer);
    }

    pub fn sender(mailer: *LogMailer) Sender {
        return .{ .context = mailer, .send = send };
    }

    fn send(context: *anyopaque, email: *const load.OutboxEmail, answer: *Answer) outbox.Result {
        const mailer: *LogMailer = @ptrCast(@alignCast(context));
        var w: std.Io.Writer = .fixed(mailer.buffer);
        writeLog(&w, email) catch |err| switch (err) {
            error.WriteFailed => return answer.failed("log mailer: the email is too long", .{}),
        };
        if (mailer.sink) |sink| {
            sink.writeAll(w.buffered()) catch return answer.failed("log mailer: sink full", .{});
            return .{ .accepted = "" };
        }
        std.Io.File.stdout().writeStreamingAll(mailer.io, w.buffered()) catch |err|
            return answer.failed("log mailer: stdout: {t}", .{err});
        return .{ .accepted = "" };
    }

    fn writeLog(w: *std.Io.Writer, email: *const load.OutboxEmail) std.Io.Writer.Error!void {
        const id = @backingInt(email.id);
        try w.print("mailer: outbox {d} {t} to {s}\n", .{ id, email.kind, email.to });
        var lines = std.mem.splitScalar(u8, email.text, '\n');
        // Each pass writes one line of the body, which `isBody` bounded.
        while (lines.next()) |line| try w.print(line_prefix ++ "{s}\n", .{line});
    }
};

comptime {
    // A body all line breaks writes the prefix and a newline for each byte.
    assert(LogMailer.line_prefix.len <= 16);
}

comptime {
    // `rejectedNamed` never cuts a name: the longest text it writes fits a provider failure.
    assert("resend 599 ".len + limits.resend_error_name_bytes_max <=
        outbox.provider_failure_text_bytes_max);
}

test "MAILER=log writes the recipient and the text body, each line marked" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    var mailer: LogMailer = try .init(std.testing.allocator, std.testing.io);
    defer mailer.deinit(std.testing.allocator);
    mailer.sink = &out.writer;
    const email: load.OutboxEmail = .{
        .id = @fromBackingInt(7),
        .kind = .login_code,
        .created_at = .fromMicroseconds(1_798_761_600_000_000),
        .to = "ana@example.com",
        .subject = "Your sign-in code",
        .text = "Your code is 123456.\n\nIt works for 10 minutes.",
        .html = "<p>Your code is 123456.</p>",
    };
    var answer: Answer = .{};
    const result = mailer.sender().send(&mailer, &email, &answer);
    try std.testing.expectEqualStrings("", result.accepted);
    try std.testing.expectEqualStrings(
        "mailer: outbox 7 login_code to ana@example.com\n" ++
            "mailer: | Your code is 123456.\nmailer: | \nmailer: | It works for 10 minutes.\n",
        out.written(),
    );
}

// Resend.

/// Resend's endpoint for sending one email.
pub const resend_url = "https://api.resend.com/emails";
/// Resend answers 403 to a request without one.
const user_agent = "wedding-server";

/// Sends with Resend's `POST /emails`, through `std.http.Client`, over TLS with the system's
/// certificates, checked against the time of each send.
///
/// The call has two deadlines, each a limit, because the standard library's client has no
/// timeout of its own. The call runs as a task of its own, with `std.Io.concurrent`, beside
/// two sleeping tasks: when the connect deadline passes before the connection is open, TLS
/// handshake included, or the whole deadline passes before the answer is read, the call is
/// canceled, which `std.Io.Threaded` does by interrupting the syscall it is blocked in. One
/// step cannot be interrupted: the DNS lookup, which goes through glibc's `getaddrinfo`, runs
/// until the resolver gives up, as `resolv.conf` bounds it; the worker waits for it.
///
/// Every read is bounded: the response head by `resend_head_bytes_max` and the body by
/// `resend_body_bytes_max`. No redirect is followed, and the connection is closed after the
/// call. The client's own memory, its certificates and each connection's buffers, comes from
/// `gpa`, as pg.zig's and http.zig's does.
pub const Resend = struct {
    io: std.Io,
    client: std.http.Client,
    endpoint: std.Uri,
    from: []const u8,
    authorization: [bearer.len + limits.resend_api_key_bytes_max]u8,
    authorization_len: usize,
    connect_timeout_ms: u32,
    send_timeout_ms: u32,
    scratches: *ScratchPool,
    request: []u8,
    response: []u8,
    transfer: []u8,

    const bearer = "Bearer ";

    pub const Options = struct {
        api_key: []const u8,
        /// `EMAIL_FROM`, which `config.isEmailFrom` accepted.
        from: []const u8,
        url: []const u8 = resend_url,
        connect_timeout_ms: u32 = limits.resend_connect_timeout_ms_max,
        send_timeout_ms: u32 = limits.resend_send_timeout_ms_max,
        /// Where an answer's JSON is read; the server's pool has a slot for the worker.
        scratches: *ScratchPool,
    };

    /// Takes its memory and reads the system's certificates, which a call needs to verify
    /// Resend's. It fails when there are none to read, so the server stops at start-up.
    pub fn init(gpa: std.mem.Allocator, io: std.Io, options: Options) !Resend {
        assert(options.api_key.len > 0 and options.api_key.len <= limits.resend_api_key_bytes_max);
        assert(options.connect_timeout_ms < options.send_timeout_ms);
        var resend: Resend = .{
            .io = io,
            .client = .{
                .allocator = gpa,
                .io = io,
                .read_buffer_size = limits.resend_head_bytes_max,
                .write_buffer_size = limits.resend_write_buffer_bytes,
            },
            .endpoint = try std.Uri.parse(options.url),
            .from = options.from,
            .authorization = undefined,
            .authorization_len = bearer.len + options.api_key.len,
            .connect_timeout_ms = options.connect_timeout_ms,
            .send_timeout_ms = options.send_timeout_ms,
            .scratches = options.scratches,
            .request = try gpa.alloc(u8, limits.resend_request_bytes_max),
            .response = undefined,
            .transfer = undefined,
        };
        errdefer gpa.free(resend.request);
        resend.response = try gpa.alloc(u8, limits.resend_body_bytes_max + 1);
        errdefer gpa.free(resend.response);
        resend.transfer = try gpa.alloc(u8, limits.resend_body_bytes_max);
        errdefer gpa.free(resend.transfer);
        @memcpy(resend.authorization[0..bearer.len], bearer);
        @memcpy(resend.authorization[bearer.len..][0..options.api_key.len], options.api_key);
        // A pooled connection whose request failed before its answer's head, as when a write
        // fails, goes back to the pool marked open, and every later send would find it by host
        // and port and fail on it too. With no free slots, `release` closes every connection.
        resend.client.connection_pool.free_size = 0;
        const now = std.Io.Clock.real.now(io);
        errdefer resend.client.ca_bundle.deinit(gpa);
        try resend.client.ca_bundle.rescan(gpa, io, now);
        // On Linux `rescan` finds no file without an error, and every send would fail.
        if (resend.client.ca_bundle.map.count() == 0) return error.NoCaCertificates;
        resend.client.now = now;
        return resend;
    }

    pub fn deinit(resend: *Resend, gpa: std.mem.Allocator) void {
        resend.client.deinit();
        gpa.free(resend.transfer);
        gpa.free(resend.response);
        gpa.free(resend.request);
    }

    pub fn sender(resend: *Resend) Sender {
        return .{ .context = resend, .send = send };
    }

    fn send(context: *anyopaque, email: *const load.OutboxEmail, answer: *Answer) outbox.Result {
        const resend: *Resend = @ptrCast(@alignCast(context));
        var w: std.Io.Writer = .fixed(resend.request);
        // The comptime block above `Parsed` checks that the longest body fits.
        writeJson(&w, .{
            .from = resend.from,
            .to = email.to,
            .subject = email.subject,
            .text = email.text,
            .html = email.html,
        }) catch |err| switch (err) {
            error.WriteFailed => unreachable,
        };
        // Certificates are checked against this instant, so a server that runs for months
        // still accepts the certificate Resend renewed after it started.
        resend.client.now = std.Io.Clock.real.now(resend.io);
        var call: Call = .{
            .resend = resend,
            .id = @backingInt(email.id),
            .created_us = email.created_at.microseconds(),
            .json = w.buffered(),
            .answer = answer,
        };
        return call.race();
    }
};

/// One call to Resend, raced against its deadlines.
const Call = struct {
    resend: *Resend,
    id: i64,
    /// When the row was made, in microseconds, which the idempotency key holds too.
    created_us: i64,
    json: []u8,
    answer: *Answer,
    /// Set by the call's task once the connection is open, its TLS handshake done.
    connected: std.atomic.Value(bool) = .init(false),

    const Finished = union(enum) {
        sent: outbox.Result,
        connect_deadline: std.Io.Cancelable!void,
        deadline: std.Io.Cancelable!void,
    };

    fn race(call: *Call) outbox.Result {
        const resend = call.resend;
        const io = resend.io;
        var finished: [3]Finished = undefined;
        var select = std.Io.Select(Finished).init(io, &finished);
        select.concurrent(.sent, attempt, .{call}) catch
            return call.answer.unanswered("resend: no thread for the call", .{});
        select.concurrent(.connect_deadline, sleep, .{ io, resend.connect_timeout_ms }) catch
            return call.end(&select, .unanswered, "resend: no thread for the deadline");
        select.concurrent(.deadline, sleep, .{ io, resend.send_timeout_ms }) catch
            return call.end(&select, .unanswered, "resend: no thread for the deadline");
        // Each pass takes one task that finished; the call's ends the race.
        for (0..finished.len) |_| {
            const first = select.await() catch |err| switch (err) {
                error.Canceled => {
                    return call.end(&select, .failed, "resend: the worker was canceled");
                },
            };
            switch (first) {
                .sent => |result| {
                    _ = drain(&select);
                    return result;
                },
                .connect_deadline => if (!call.connected.load(.acquire)) {
                    return call.end(&select, .unanswered, "resend: connect timeout");
                },
                .deadline => return call.end(&select, .unanswered, "resend: timeout"),
            }
        }
        // The call's task finishes once, and its pass returns.
        unreachable;
    }

    /// Ends the race for `reason`, a result tagged `how`, after the tasks still running stop.
    /// When the call's task took the email meanwhile, that wins, since Resend has it.
    fn end(
        call: *Call,
        select: *std.Io.Select(Finished),
        how: enum { failed, unanswered },
        reason: []const u8,
    ) outbox.Result {
        if (drain(select)) |result| if (result == .accepted) return result;
        return switch (how) {
            .failed => call.answer.failed("{s}", .{reason}),
            .unanswered => call.answer.unanswered("{s}", .{reason}),
        };
    }

    /// Cancels the tasks still running, waits for them, and returns the call's result if it
    /// was among them.
    fn drain(select: *std.Io.Select(Finished)) ?outbox.Result {
        var sent: ?outbox.Result = null;
        // Each pass takes back one of the three tasks, until none is left.
        for (0..4) |_| {
            const done = select.cancel() orelse break;
            switch (done) {
                .sent => |result| sent = result,
                .connect_deadline, .deadline => {},
            }
        }
        return sent;
    }

    fn sleep(io: std.Io, ms: u32) std.Io.Cancelable!void {
        return io.sleep(.fromMilliseconds(ms), .awake);
    }

    fn attempt(call: *Call) outbox.Result {
        return call.post() catch |err| failedFor(call.answer, err);
    }

    fn post(call: *Call) !outbox.Result {
        const resend = call.resend;
        var key_buffer: [limits.idempotency_key_bytes_max]u8 = undefined;
        // With the row's creation time, a row that reuses an id Resend saw within 24 hours,
        // as after a point-in-time restore, is not taken for the other one.
        const key = try std.fmt.bufPrint(&key_buffer, "outbox-{d}-{d}", .{
            call.id,
            call.created_us,
        });
        const extra = [_]std.http.Header{.{ .name = "Idempotency-Key", .value = key }};
        // Zig 0.17.1 never writes `privileged_headers`; `sendHead` writes only `extra_headers`
        // and its own fields. The key goes in `authorization`, which a redirect would carry to
        // another host, and no redirect is followed.
        const authorization = resend.authorization[0..resend.authorization_len];
        var req = try resend.client.request(.POST, resend.endpoint, .{
            .keep_alive = false,
            .redirect_behavior = .unhandled,
            .headers = .{
                .user_agent = .{ .override = user_agent },
                .content_type = .{ .override = "application/json" },
                .accept_encoding = .{ .override = "identity" },
                .authorization = .{ .override = authorization },
            },
            .extra_headers = &extra,
        });
        defer req.deinit();
        // `receiveHead` refuses a content encoding it is not told to accept, after it read a
        // 2xx. Accepting them all here lets the identity check below read such an answer as
        // taken with no id; the `Accept-Encoding` sent is the header above.
        req.accept_encoding = @splat(true);
        call.connected.store(true, .release);
        try req.sendBodyComplete(call.json);
        var response = try req.receiveHead(&.{});
        const status: u16 = @backingInt(response.head.status);
        const identity = response.head.content_encoding == .identity;
        const body_reader = response.reader(resend.transfer);
        const read = body_reader.readSliceShort(resend.response) catch 0;
        const whole = read <= limits.resend_body_bytes_max and identity;
        const lease = resend.scratches.acquire();
        defer resend.scratches.release(lease);
        const body: ?[]const u8 = if (whole) resend.response[0..read] else null;
        return interpret(status, body, call.answer, lease.scratch);
    }
};

/// What Resend's answer means. A 2xx took the email: its `id` is kept when it is one
/// `outbox.isProviderId` accepts, and otherwise the row is sent with none. Anything else
/// failed, and `last_error` holds the status and Resend's error `name`, such as
/// `resend 422 validation_error`, but never its `message`, which may quote the address. A
/// body that is not the JSON expected, too long or unreadable, is read as holding neither.
pub fn interpret(
    status: u16,
    body: ?[]const u8,
    answer: *Answer,
    scratch: std.mem.Allocator,
) outbox.Result {
    const Fields = struct { id: ?[]const u8 = null, name: ?[]const u8 = null };
    const fields: Fields = if (body) |text| std.json.parseFromSliceLeaky(Fields, scratch, text, .{
        .ignore_unknown_fields = true,
        .max_value_len = limits.resend_body_bytes_max,
    }) catch .{} else .{};
    if (status >= 200 and status < 300) {
        const id = fields.id orelse "";
        if (id.len == 0 or !outbox.isProviderId(id)) return .{ .accepted = "" };
        @memcpy(answer.provider_id[0..id.len], id);
        return .{ .accepted = answer.provider_id[0..id.len] };
    }
    const name = fields.name orelse "";
    if (isErrorName(name)) return answer.rejectedNamed(status, name);
    return answer.rejected(status, "resend {d}", .{status});
}

/// An error name as Resend's are, such as `rate_limit_exceeded`: lowercase letters, digits
/// and `_`, at most `resend_error_name_bytes_max` bytes.
fn isErrorName(text: []const u8) bool {
    if (text.len == 0 or text.len > limits.resend_error_name_bytes_max) return false;
    for (text) |c| {
        if (!std.ascii.isLower(c) and !std.ascii.isDigit(c) and c != '_') return false;
    }
    return true;
}

/// What stopped a call before Resend answered with a status, named by its error, which holds no
/// key, address or body. Every such error is unanswered, which `outbox.providerFailure` calls
/// the provider's: nothing the row holds reaches the connection, the lookup, the handshake or
/// the head Resend sends back, so only an answer with a status can be the row's own. That takes
/// in an answer that is not HTTP, or a head over its limit: a proxy or Resend's edge in
/// trouble would send those to every row alike, and a row that does get one every time is
/// counted by the pace's list or after a day, as any other.
fn failedFor(answer: *Answer, err: anyerror) outbox.Result {
    return switch (err) {
        error.ConnectionRefused => answer.unanswered("resend: connection refused", .{}),
        error.UnknownHostName,
        error.NameServerFailure,
        => answer.unanswered("resend: DNS lookup failed: {t}", .{err}),
        error.TlsInitializationFailed => answer.unanswered("resend: TLS failed", .{}),
        // The connection ended before an answer: reset, closed, or a read or write on it failed.
        error.ConnectionResetByPeer,
        error.BrokenPipe,
        error.HttpConnectionClosing,
        error.ReadFailed,
        error.WriteFailed,
        => answer.unanswered("resend: connection lost: {t}", .{err}),
        error.HttpHeadersOversize => answer.unanswered("resend: response head too long", .{}),
        else => answer.unanswered("resend: {t}", .{err}),
    };
}

// The outbox worker.

/// What a tick found, and so whether the worker looks again at once or sleeps first.
pub const Tick = enum {
    /// It sent a row, or set one aside: there may be more.
    again,
    /// Nothing could be sent now: no row is due, a cap is reached, or the send failed for the
    /// row's own reasons.
    idle,
    /// The provider failed the send: the worker waits `outbox.Pace.waitMs` before the next.
    backoff,
    /// Another worker, in this process or another, holds the outbox.
    busy,
};

/// A send whose result is not recorded yet, because the record failed. The next tick records it
/// before it loads anything, so a database that was away for a moment does not make the row be
/// sent again.
const Pending = struct {
    id: state.OutboxId,
    /// The row's attempts as its claim left them.
    attempts: u32,
    at: Timestamp,
    tag: std.meta.Tag(outbox.Result),
    /// A rejected result's status.
    status: u16,
    /// Whether a provider failure is the row's own, as `outbox.ownFailure` said at the send.
    own: bool,
    answer: Answer,
    text_len: usize,
    /// Bytes at the end of a rejected result's text that are Resend's error name.
    name_len: usize,

    fn result(pending: *const Pending) outbox.Result {
        const len = pending.text_len;
        return switch (pending.tag) {
            .accepted => .{ .accepted = pending.answer.provider_id[0..len] },
            .failed => .{ .failed = pending.answer.last_error[0..len] },
            .unanswered => .{ .unanswered = pending.answer.last_error[0..len] },
            .rejected => .{ .rejected = .{
                .status = pending.status,
                .text = pending.answer.last_error[0..len],
                .name = pending.answer.last_error[len - pending.name_len .. len],
            } },
        };
    }
};

/// The outbox worker. `start` runs it on a thread of its own, with its own connection from the
/// server's pool, which has one for it; `stop` ends it between sends, or after the send in
/// flight is recorded, and ends a wait at once. The server calls it at shutdown, once the
/// requests in flight have finished. Being killed at any instant, mid-send included, stays
/// safe, since each row's attempt is claimed before the request goes out and every retry sends
/// the same `Idempotency-Key`.
pub const Worker = struct {
    pool: *pg.Pool,
    io: std.Io,
    sender: Sender,
    daily_cap: u32,
    idle_ms: u32,
    /// Where each line goes instead of `std.log`, for a test to read.
    log_sink: ?*std.Io.Writer,
    memory: *Memory,
    pending: ?Pending = null,
    /// What the worker remembers of the provider's failures, which core decides from.
    pace: outbox.Pace = .{},
    stopping: std.atomic.Value(bool) = .init(false),
    wake: std.Io.Event = .unset,
    thread: ?std.Thread = null,

    const Memory = struct {
        batch: load.OutboxBuffers,
        email: load.EmailBuffers,
        answer: Answer,
    };

    pub const Options = struct {
        pool: *pg.Pool,
        io: std.Io,
        sender: Sender,
        /// `EMAIL_DAILY_CAP`.
        daily_cap: u32,
        idle_ms: u32 = limits.outbox_idle_ms,
        log_sink: ?*std.Io.Writer = null,
    };

    pub fn init(gpa: std.mem.Allocator, options: Options) !Worker {
        return .{
            .pool = options.pool,
            .io = options.io,
            .sender = options.sender,
            .daily_cap = options.daily_cap,
            .idle_ms = options.idle_ms,
            .log_sink = options.log_sink,
            .memory = try gpa.create(Memory),
        };
    }

    pub fn deinit(worker: *Worker, gpa: std.mem.Allocator) void {
        assert(worker.thread == null);
        gpa.destroy(worker.memory);
    }

    pub fn start(worker: *Worker) !void {
        assert(worker.thread == null);
        worker.thread = try std.Thread.spawn(.{
            .stack_size = limits.outbox_worker_stack_bytes,
        }, run, .{worker});
    }

    /// Ends the loop once the tick under way finishes, a send included, and waits for it.
    pub fn stop(worker: *Worker) void {
        const thread = worker.thread orelse return;
        worker.stopping.store(true, .release);
        worker.wake.set(worker.io);
        thread.join();
        worker.thread = null;
    }

    /// The worker's loop. It is the one loop that runs forever, as implementing.md allows: in
    /// the server nothing ends it, and a worker that returned would leave a server that looks
    /// healthy and sends no email. So no error ends it. A tick that fails, because the database
    /// is away, a stored row breaks core's rules, the clock is out of range or memory is
    /// refused, is logged, and the worker sleeps and tries again.
    fn run(worker: *Worker) void {
        var without_rest: u32 = 0;
        while (!worker.stopping.load(.acquire)) {
            const next = worker.tick() catch |err| next: {
                worker.logFailure(err);
                break :next .idle;
            };
            without_rest += 1;
            // A tick that sends or sets aside a row takes it out of the batches, so `.again`
            // ends; a bound keeps the worker from spinning if something outside the code, such
            // as a hand edit, put a row back each time.
            if (next == .again and without_rest < limits.outbox_ticks_without_rest_max) continue;
            without_rest = 0;
            worker.sleep(if (next == .backoff) worker.backoffMs() else worker.idle_ms);
        }
    }

    /// Milliseconds the worker waits after a tick that ended on a provider failure, which
    /// grows with each one in a row, as `outbox.Pace.waitMs` says. The tests read it.
    pub fn backoffMs(worker: *const Worker) u32 {
        return worker.pace.waitMs(worker.idle_ms);
    }

    fn sleep(worker: *Worker, ms: u32) void {
        const timeout: std.Io.Timeout = .{ .duration = .{
            .raw = .fromMilliseconds(ms),
            .clock = .awake,
        } };
        worker.wake.waitTimeout(worker.io, timeout) catch |err| switch (err) {
            // It slept its interval, or was woken to stop.
            error.Timeout, error.Canceled => {},
        };
    }

    /// One tick: at most one row sent or set aside. The tests call it directly.
    pub fn tick(worker: *Worker) !Tick {
        const conn = try db.connect.acquire(worker.pool);
        defer worker.pool.release(conn);
        if (!try tryLock(conn)) return .busy;
        defer load.releaseOutboxLock(conn);
        return worker.tickLocked(conn) catch |err| {
            // A transaction ended itself; this marks a connection left out of step failed,
            // so `releaseOutboxLock` leaves the lock to the session's end.
            db.connect.rollback(conn, err);
            return err;
        };
    }

    fn tryLock(conn: *pg.Conn) !bool {
        return load.tryOutboxLock(conn) catch |err| {
            db.connect.rollback(conn, err);
            return err;
        };
    }

    fn tickLocked(worker: *Worker, conn: *pg.Conn) !Tick {
        if (worker.pending != null) try worker.recordPending(conn);
        const now = try worker.clock();
        const memory = worker.memory;
        const options: outbox.Options = .{
            .daily_cap = worker.daily_cap,
            .now = now,
            .listed = worker.pace.listed(),
        };
        const choice = try db.connect.readTransaction(conn, decide, .{
            conn,
            &memory.batch,
            options,
        });
        switch (choice) {
            .wait => return .idle,
            .set_aside => |aside| {
                try worker.setAside(conn, aside);
                return .again;
            },
            .send => |row| return worker.sendRow(conn, row, now),
        }
    }

    fn decide(
        conn: *pg.Conn,
        buffers: *load.OutboxBuffers,
        options: outbox.Options,
    ) !outbox.Choice {
        const batch = try load.outboxBatch(conn, buffers, options.now, options.listed);
        const sent = try load.sentToday(conn, options.now);
        return outbox.next(batch, sent, options);
    }

    /// Loads the row's text, claims its attempt, sends it and records what came of it. Only the
    /// claim and the record hold a transaction, each short and each of the row alone, so no
    /// request waits on the send.
    fn sendRow(worker: *Worker, conn: *pg.Conn, row: outbox.Row, now: Timestamp) !Tick {
        const memory = worker.memory;
        const email = load.outboxEmail(conn, row.id, &memory.email) catch |err| switch (err) {
            error.StoredRowInvalid => {
                // Read on this thread right after the loader set it: see `last_invalid`.
                const column = db.check.lastInvalid().column;
                try worker.setAside(conn, .{ .id = row.id, .reason = .{ .stored_value = column } });
                return .again;
            },
            else => return err,
        } orelse return .again;
        applyOne(conn, outbox.claim(row, now)) catch |err| switch (err) {
            error.StoredRowInvalid => {
                worker.logLine(.warn, "id={d} kind={t} result=not_sent reason=the row changed " ++
                    "before its claim", .{ @backingInt(row.id), row.kind });
                return .again;
            },
            else => return err,
        };
        const result = checked(worker.sender.send(worker.sender.context, &email, &memory.answer));
        const attempt = row.attempts + 1;
        const own = outbox.ownFailure(row, now);
        worker.pace = worker.pace.after(row.id, result);
        worker.logSend(row, attempt, result, own);
        const at = worker.clock() catch now;
        worker.pending = pendingFor(row.id, attempt, at, result, own);
        try worker.recordPending(conn);
        // A failure ends the tick, so the worker waits before the next send: the idle interval
        // after the row's own, and longer for each provider failure in a row.
        if (result == .accepted) return .again;
        return if (worker.pace.failures > 0) .backoff else .idle;
    }

    /// The send's line. A provider failure names its class and the wait before the next tick,
    /// and never the key or the address; the worker's pace is already the one after this send.
    fn logSend(
        worker: *Worker,
        row: outbox.Row,
        attempt: u32,
        result: outbox.Result,
        own: bool,
    ) void {
        const id = @backingInt(row.id);
        const text = switch (result) {
            .accepted => return worker.logLine(.info, "id={d} kind={t} attempt={d} result=sent", .{
                id,
                row.kind,
                attempt,
            }),
            .failed, .unanswered => |text| text,
            .rejected => |rejected| rejected.text,
        };
        const failure = outbox.providerFailure(result) orelse return worker.logLine(
            .err,
            "id={d} kind={t} attempt={d} result=failed error={s}",
            .{ id, row.kind, attempt, text },
        );
        if (own) {
            const line = "id={d} kind={t} attempt={d} result=failed error={s} next_try_ms={d} " ++
                "reason=the email is a day old, so the provider's failure uses an attempt";
            const wait = worker.backoffMs();
            return worker.logLine(.err, line, .{ id, row.kind, attempt, text, wait });
        }
        worker.logLine(.err, "id={d} kind={t} result={t} error={s} next_try_ms={d} " ++
            "reason=the provider failed, not the email; no attempt used", .{
            id,
            row.kind,
            failure,
            text,
            worker.backoffMs(),
        });
    }

    /// Records the send the last tick could not, or the one just made.
    fn recordPending(worker: *Worker, conn: *pg.Conn) !void {
        const pending = if (worker.pending) |*found| found else return;
        const recorded = outbox.record(
            pending.id,
            pending.attempts,
            pending.result(),
            pending.at,
            pending.own,
        );
        applyOne(conn, recorded) catch |err|
            switch (err) {
                error.StoredRowInvalid => worker.logLine(.warn, "id={d} result=not_recorded " ++
                    "reason=the row was changed or deleted during the send", .{
                    @backingInt(pending.id),
                }),
                else => return err,
            };
        worker.pending = null;
    }

    fn setAside(worker: *Worker, conn: *pg.Conn, aside: outbox.SetAside) !void {
        applyOne(conn, outbox.setAside(aside)) catch |err| switch (err) {
            error.StoredRowInvalid => {
                worker.logLine(.warn, "id={d} result=not_set_aside reason=the row changed " ++
                    "since it was loaded", .{@backingInt(aside.id)});
                return;
            },
            else => return err,
        };
        var buffer: [limits.outbox_error_bytes_max]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buffer);
        // `outbox.writeSetAside`'s longest text fits, as a comptime block there checks.
        outbox.writeSetAside(&w, aside.reason) catch unreachable;
        worker.logLine(.warn, "id={d} result=set_aside reason={s}", .{
            @backingInt(aside.id),
            w.buffered()[outbox.set_aside_prefix.len..],
        });
    }

    fn clock(worker: *const Worker) !Timestamp {
        const read = std.Io.Timestamp.now(worker.io, .real).toMicroseconds();
        return core.time.clock(.fromMicroseconds(read));
    }

    fn logFailure(worker: *Worker, err: anyerror) void {
        if (err == error.StoredRowInvalid) {
            const found = db.check.lastInvalid();
            worker.logLine(.err, "tick failed: {s}: {f}", .{ found.lead(), found });
            return;
        }
        worker.logLine(.err, "tick failed: error={t}", .{err});
    }

    /// A line at `level`: `err` for a send or a tick that failed, which an operator must see,
    /// `warn` for a row set aside or changed by hand, and `info` for a send. A test's sink gets
    /// the line without its level.
    fn logLine(
        worker: *Worker,
        comptime level: std.log.Level,
        comptime format: []const u8,
        args: anytype,
    ) void {
        if (worker.log_sink) |sink| {
            sink.print("outbox: " ++ format ++ "\n", args) catch return;
            return;
        }
        switch (level) {
            .err => log.err(format, args),
            .warn => log.warn(format, args),
            .info => log.info(format, args),
            .debug => log.debug(format, args),
        }
    }
};

/// Applies one action in a transaction of its own.
fn applyOne(conn: *pg.Conn, action: core.actions.Action) !void {
    return db.connect.transaction(conn, db.apply.applyAll, .{ conn, &.{action}, &.{} });
}

/// `result`, or what the worker records instead when the sender broke its contract: a text
/// `last_error` cannot hold, or an id `provider_id` cannot. A sender is code of ours, but a
/// mistake in one must not stop the worker on an assert in `outbox.record`.
fn checked(result: outbox.Result) outbox.Result {
    return switch (result) {
        .accepted => |id| if (outbox.isProviderId(id)) result else .{ .accepted = "" },
        .failed => |text| if (isRecordable(text, limits.outbox_error_bytes_max))
            result
        else
            unrecordable,
        .unanswered => |text| if (isRecordable(text, outbox.provider_failure_text_bytes_max))
            result
        else
            unrecordable,
        .rejected => |rejected| {
            const status = rejected.status;
            const fine = status >= 100 and status <= 599 and (status < 200 or status >= 300) and
                isRecordable(rejected.text, outbox.provider_failure_text_bytes_max) and
                std.mem.endsWith(u8, rejected.text, rejected.name);
            return if (fine) result else unrecordable;
        },
    };
}

const unrecordable: outbox.Result = .{ .failed = "the sender gave an error it cannot record" };

fn isRecordable(text: []const u8, bytes_max: usize) bool {
    return text.len > 0 and outbox.isRecordedText(text, bytes_max);
}

fn pendingFor(
    id: state.OutboxId,
    attempts: u32,
    at: Timestamp,
    result: outbox.Result,
    own: bool,
) Pending {
    var pending: Pending = .{
        .id = id,
        .attempts = attempts,
        .at = at,
        .tag = result,
        .status = 0,
        .own = own,
        .answer = .{},
        .text_len = 0,
        .name_len = 0,
    };
    switch (result) {
        .accepted => |provider_id| {
            @memcpy(pending.answer.provider_id[0..provider_id.len], provider_id);
            pending.text_len = provider_id.len;
        },
        .failed, .unanswered => |text| {
            @memcpy(pending.answer.last_error[0..text.len], text);
            pending.text_len = text.len;
        },
        .rejected => |rejected| {
            @memcpy(pending.answer.last_error[0..rejected.text.len], rejected.text);
            pending.text_len = rejected.text.len;
            pending.name_len = rejected.name.len;
            pending.status = rejected.status;
        },
    }
    return pending;
}

// The Resend client against a server started in the test, on this machine.

/// A server that takes one connection and answers it as `Reply` says, recording the request.
const TestServer = struct {
    listener: std.Io.net.Server,
    thread: std.Thread,
    /// One for each connection it takes, in order.
    replies: [4]Reply,
    replies_count: usize,
    accepted: usize,
    request: [limits.resend_request_bytes_max + limits.resend_head_bytes_max]u8,
    request_len: usize,
    failure: ?anyerror,
    joined: bool,

    const Reply = union(enum) {
        /// Reads the request, then writes these bytes and closes.
        respond: []const u8,
        /// Reads the request, then waits this long before closing, answering nothing.
        read_then_hang: u32,
        /// Reads nothing, as a server that never finishes a TLS handshake, and waits.
        hang: u32,
        /// Closes the connection with a reset at once, reading nothing.
        reset,
    };

    fn start(reply: Reply) !*TestServer {
        return startMany(&.{reply});
    }

    fn startMany(replies: []const Reply) !*TestServer {
        assert(replies.len > 0 and replies.len <= 4);
        const server = try std.testing.allocator.create(TestServer);
        errdefer std.testing.allocator.destroy(server);
        server.* = .{
            .listener = undefined,
            .thread = undefined,
            .replies = undefined,
            .replies_count = replies.len,
            .accepted = 0,
            .request = undefined,
            .request_len = 0,
            .failure = null,
            .joined = false,
        };
        @memcpy(server.replies[0..replies.len], replies);
        const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        server.listener = try address.listen(std.testing.io, .{});
        errdefer server.listener.deinit(std.testing.io);
        server.thread = try std.Thread.spawn(.{}, serve, .{server});
        return server;
    }

    fn port(server: *const TestServer) u16 {
        return server.listener.socket.address.getPort();
    }

    /// Waits for the server to finish with its connection.
    fn join(server: *TestServer) void {
        if (server.joined) return;
        server.thread.join();
        server.joined = true;
    }

    fn finish(server: *TestServer) void {
        server.join();
        server.listener.deinit(std.testing.io);
        std.testing.allocator.destroy(server);
    }

    fn head(server: *const TestServer) []const u8 {
        const request = server.request[0..server.request_len];
        const end = std.mem.find(u8, request, "\r\n\r\n") orelse return request;
        return request[0 .. end + 4];
    }

    fn body(server: *const TestServer) []const u8 {
        return server.request[server.head().len..server.request_len];
    }

    fn serve(server: *TestServer) void {
        for (server.replies[0..server.replies_count]) |reply| {
            const stream = server.listener.accept(std.testing.io) catch |err| {
                server.failure = err;
                return;
            };
            server.accepted += 1;
            server.request_len = 0;
            server.serveOne(stream, reply);
        }
    }

    fn serveOne(server: *TestServer, stream: std.Io.net.Stream, reply: Reply) void {
        const io = std.testing.io;
        defer stream.close(io);
        switch (reply) {
            .reset => {
                // A zero linger makes the close send a reset.
                const linger: std.posix.linger = .{ .onoff = 1, .linger = 0 };
                const option = std.mem.asBytes(&linger);
                const posix = std.posix;
                const handle = stream.socket.handle;
                posix.setsockopt(handle, posix.SOL.SOCKET, posix.SO.LINGER, option) catch |err| {
                    server.failure = err;
                };
            },
            .hang => |ms| io.sleep(.fromMilliseconds(ms), .awake) catch return,
            .read_then_hang => |ms| {
                server.readRequest(stream) catch |err| {
                    server.failure = err;
                };
                io.sleep(.fromMilliseconds(ms), .awake) catch return;
            },
            .respond => |bytes| {
                server.readRequest(stream) catch |err| {
                    server.failure = err;
                    return;
                };
                var buffer: [1024]u8 = undefined;
                var writer = stream.writer(io, &buffer);
                writer.interface.writeAll(bytes) catch |err| {
                    server.failure = err;
                    return;
                };
                writer.interface.flush() catch |err| {
                    server.failure = err;
                };
            },
        }
    }

    fn readRequest(server: *TestServer, stream: std.Io.net.Stream) !void {
        var buffer: [limits.resend_head_bytes_max]u8 = undefined;
        var reader = stream.reader(std.testing.io, &buffer);
        const r = &reader.interface;
        var content_length: usize = 0;
        // Each pass reads one line of the head; a head of more lines is not one we sent.
        for (0..64) |_| {
            const line = try r.takeDelimiterInclusive('\n');
            @memcpy(server.request[server.request_len..][0..line.len], line);
            server.request_len += line.len;
            if (std.mem.eql(u8, line, "\r\n")) break;
            const name = "content-length: ";
            if (std.ascii.startsWithIgnoreCase(line, name)) {
                const value = std.mem.trimEnd(u8, line[name.len..], "\r\n");
                content_length = try std.fmt.parseInt(usize, value, 10);
            }
        } else return error.HeadTooLong;
        try r.readSliceAll(server.request[server.request_len..][0..content_length]);
        server.request_len += content_length;
    }
};

const test_key = "re_test_KEY_never_logged";

const test_email: load.OutboxEmail = .{
    .id = @fromBackingInt(7),
    .kind = .login_code,
    .created_at = .fromMicroseconds(1_798_761_600_000_000),
    .to = "ana@example.com",
    .subject = "Your sign-in code",
    .text = "Your code is 123456.",
    .html = "<p>Your code is 123456.</p>",
};

const TestCall = struct {
    scheme: []const u8 = "http",
    port: u16,
    connect_timeout_ms: u32 = 2_000,
    send_timeout_ms: u32 = 4_000,
};

/// Sends `test_email` with a real client to `call.port` on this machine, and returns the
/// result with its text copied into `answer`.
fn sendForTest(call: TestCall, answer: *Answer) !outbox.Result {
    const gpa = std.testing.allocator;
    var scratches: ScratchPool = try .init(gpa, .{
        .slots = 1,
        .bytes = limits.request_scratch_bytes_max,
    });
    defer scratches.deinit(gpa);
    var url_buffer: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buffer, "{s}://127.0.0.1:{d}/emails", .{
        call.scheme,
        call.port,
    });
    var resend: Resend = try .init(gpa, std.testing.io, .{
        .api_key = test_key,
        .from = "Ana & Luis <hello@example.com>",
        .url = url,
        .connect_timeout_ms = call.connect_timeout_ms,
        .send_timeout_ms = call.send_timeout_ms,
        .scratches = &scratches,
    });
    defer resend.deinit(gpa);
    const result = resend.sender().send(&resend, &test_email, answer);
    // Nothing a call writes for an operator holds the key, the address or the body.
    const text = switch (result) {
        .accepted => |id| id,
        .failed, .unanswered => |text| text,
        .rejected => |rejected| rejected.text,
    };
    try std.testing.expect(outbox.isLastError(text));
    for ([_][]const u8{ test_key, "ana@", "123456" }) |secret| {
        try std.testing.expect(std.mem.find(u8, text, secret) == null);
    }
    return result;
}

/// A failed or rejected result with `expected` as its text.
fn expectFailed(expected: []const u8, result: outbox.Result) !void {
    const text = switch (result) {
        .accepted, .unanswered => return error.TestExpectedFailure,
        .failed => |text| text,
        .rejected => |rejected| rejected.text,
    };
    try std.testing.expectEqualStrings(expected, text);
}

/// `result` is Resend giving no answer, with `expected` as its text.
fn expectUnanswered(expected: []const u8, result: outbox.Result) !void {
    if (result != .unanswered) return error.TestExpectedUnanswered;
    try std.testing.expectEqualStrings(expected, result.unanswered);
}

/// An HTTP response with `status` and `body`, its length counted.
fn httpResponse(comptime status: []const u8, comptime body: []const u8) []const u8 {
    const format = "HTTP/1.1 {s}\r\nContent-Type: application/json\r\n" ++
        "Content-Length: {d}\r\n\r\n{s}";
    return std.fmt.comptimePrint(format, .{ status, body.len, body });
}

test "the client POSTs the email to /emails with the key, the outbox id's key and its agent" {
    const ok = httpResponse("200 OK", "{\"id\":\"49a3999c-0ce1-4ea6-ab68-afcd6dc2e794\"}");
    const server = try TestServer.start(.{ .respond = ok });
    defer server.finish();
    var answer: Answer = .{};
    const result = try sendForTest(.{ .port = server.port() }, &answer);
    try std.testing.expectEqualStrings("49a3999c-0ce1-4ea6-ab68-afcd6dc2e794", result.accepted);
    server.join();
    try std.testing.expectEqual(null, server.failure);
    const head = server.head();
    try std.testing.expect(std.mem.startsWith(u8, head, "POST /emails HTTP/1.1\r\n"));
    const lines = [_][]const u8{
        "\r\nauthorization: Bearer " ++ test_key ++ "\r\n",
        "\r\nidempotency-key: outbox-7-1798761600000000\r\n",
        "\r\nuser-agent: wedding-server\r\n",
        "\r\ncontent-type: application/json\r\n",
        "\r\naccept-encoding: identity\r\n",
    };
    for (lines) |line| {
        if (std.ascii.findIgnoreCase(head, line) == null) {
            std.debug.print("missing {s} in\n{s}\n", .{ line, head });
            return error.TestExpectedHeader;
        }
    }
    const parsed = try std.json.parseFromSlice(Parsed, std.testing.allocator, server.body(), .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("Ana & Luis <hello@example.com>", parsed.value.from);
    try std.testing.expectEqualStrings("ana@example.com", parsed.value.to[0]);
    try std.testing.expectEqualStrings(test_email.subject, parsed.value.subject);
    try std.testing.expectEqualStrings(test_email.text, parsed.value.text);
    try std.testing.expectEqualStrings(test_email.html, parsed.value.html);
}

/// Sends to a server that answers `response`, and returns what the client made of it.
fn answerFor(response: []const u8, answer: *Answer) !outbox.Result {
    const server = try TestServer.start(.{ .respond = response });
    defer server.finish();
    return sendForTest(.{ .port = server.port() }, answer);
}

test "a 4xx, 429 or 5xx fails with the status and Resend's error name, never its message" {
    var answer: Answer = .{};
    const invalid = "{\"statusCode\":422,\"name\":\"validation_error\"," ++
        "\"message\":\"ana@example.com is bad\"}";
    const unprocessable = httpResponse("422 Unprocessable", invalid);
    try expectFailed("resend 422 validation_error", try answerFor(unprocessable, &answer));
    try expectFailed("resend 429 rate_limit_exceeded", try answerFor(
        httpResponse("429 Too Many Requests", "{\"name\":\"rate_limit_exceeded\"}"),
        &answer,
    ));
    try expectFailed("resend 401 missing_api_key", try answerFor(
        httpResponse("401 Unauthorized", "{\"name\":\"missing_api_key\"}"),
        &answer,
    ));
    // A name Resend would not send is left out, whatever it holds.
    try expectFailed("resend 400", try answerFor(
        httpResponse("400 Bad Request", "{\"name\":\"Ana <ana@x.co>\\r\\n\"}"),
        &answer,
    ));
    const down = httpResponse("503 Down", "<html>down</html>");
    try expectFailed("resend 503", try answerFor(down, &answer));
    // A redirect is not followed, so the key goes nowhere else.
    try expectFailed("resend 302", try answerFor("HTTP/1.1 302 Found\r\n" ++
        "Location: http://127.0.0.1:1/emails\r\nContent-Length: 0\r\n\r\n", &answer));
}

test "a 2xx with a body that is not the JSON expected, or too long to read, is sent with no id" {
    var answer: Answer = .{};
    const long_id: [limits.resend_body_bytes_max]u8 = @splat('a');
    const bodies = [_][]const u8{
        httpResponse("200 OK", "not json"),
        httpResponse("200 OK", "{\"id\":42}"),
        httpResponse("200 OK", "{\"id\":\"a b\\r\\nc;d\"}"),
        httpResponse("200 OK", ""),
        httpResponse("200 OK", "{\"id\":\"" ++ long_id ++ "\"}"),
    };
    for (bodies) |response| {
        try std.testing.expectEqualStrings("", (try answerFor(response, &answer)).accepted);
    }
    // A body at the limit is read whole; one byte longer is not read.
    const frame = "{\"id\":\"abc\",\"pad\":\"\"}";
    const pad: [limits.resend_body_bytes_max - frame.len]u8 = @splat('p');
    const at_limit = "{\"id\":\"abc\",\"pad\":\"" ++ pad ++ "\"}";
    comptime assert(at_limit.len == limits.resend_body_bytes_max);
    const whole = httpResponse("201 Created", at_limit);
    try std.testing.expectEqualStrings("abc", (try answerFor(whole, &answer)).accepted);
    const over = httpResponse("201 Created", at_limit ++ " ");
    try std.testing.expectEqualStrings("", (try answerFor(over, &answer)).accepted);
}

test "an answer with no status, cut off, not HTTP or with a head too long, is unanswered" {
    var answer: Answer = .{};
    try expectUnanswered("resend: HttpHeadersInvalid", try answerFor("HELLO\r\n\r\n", &answer));
    const closed = try answerFor("", &answer);
    try expectUnanswered("resend: connection lost: HttpConnectionClosing", closed);
    const cut = try answerFor("HTTP/1.1 200 OK\r\nContent-Le", &answer);
    try expectUnanswered("resend: HttpRequestTruncated", cut);
    const filler: [limits.resend_head_bytes_max]u8 = @splat('x');
    const long_head = "HTTP/1.1 200 OK\r\nX-Filler: " ++ filler ++ "\r\n\r\n";
    try expectUnanswered("resend: response head too long", try answerFor(long_head, &answer));
    // Errors that need a network this machine may not have, such as no route to the host.
    const no_route = failedFor(&answer, error.NetworkUnreachable);
    try expectUnanswered("resend: NetworkUnreachable", no_route);
    try expectUnanswered("resend: OutOfMemory", failedFor(&answer, error.OutOfMemory));
}

test "a 408 and a 409 for a key still in use are the provider's; a 409 for a key reused is not" {
    var answer: Answer = .{};
    const timeout = try answerFor(httpResponse("408 Request Timeout", ""), &answer);
    try std.testing.expectEqual(.provider_unavailable, outbox.providerFailure(timeout));
    const busy_body = "{\"name\":\"concurrent_idempotent_requests\"}";
    const busy = try answerFor(httpResponse("409 Conflict", busy_body), &answer);
    const busy_text = "resend 409 concurrent_idempotent_requests";
    try std.testing.expectEqualStrings(busy_text, busy.rejected.text);
    try std.testing.expectEqual(.provider_unavailable, outbox.providerFailure(busy));
    const reused_body = "{\"name\":\"invalid_idempotent_request\"}";
    const reused = try answerFor(httpResponse("409 Conflict", reused_body), &answer);
    try std.testing.expectEqual(null, outbox.providerFailure(reused));
    const unnamed = try answerFor(httpResponse("409 Conflict", ""), &answer);
    try std.testing.expectEqual(null, outbox.providerFailure(unnamed));
}

test "a server that never answers ends the call at its deadline, and one never connecting earlier" {
    var answer: Answer = .{};
    const io = std.testing.io;
    {
        const server = try TestServer.start(.{ .read_then_hang = 2_000 });
        defer server.finish();
        const started = std.Io.Timestamp.now(io, .awake);
        const result = try sendForTest(.{
            .port = server.port(),
            .connect_timeout_ms = 100,
            .send_timeout_ms = 300,
        }, &answer);
        try expectUnanswered("resend: timeout", result);
        const took = started.durationTo(std.Io.Timestamp.now(io, .awake)).toMilliseconds();
        try std.testing.expect(took >= 300 and took < 1_500);
    }
    {
        // The TLS handshake never finishes, since the server reads and writes nothing.
        const server = try TestServer.start(.{ .hang = 2_000 });
        defer server.finish();
        const started = std.Io.Timestamp.now(io, .awake);
        const result = try sendForTest(.{
            .scheme = "https",
            .port = server.port(),
            .connect_timeout_ms = 100,
            .send_timeout_ms = 1_000,
        }, &answer);
        try expectUnanswered("resend: connect timeout", result);
        const took = started.durationTo(std.Io.Timestamp.now(io, .awake)).toMilliseconds();
        try std.testing.expect(took >= 100 and took < 900);
    }
}

test "a refused connection fails at once, saying so" {
    const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try address.listen(std.testing.io, .{});
    const port = listener.socket.address.getPort();
    listener.deinit(std.testing.io);
    var answer: Answer = .{};
    try expectUnanswered("resend: connection refused", try sendForTest(.{ .port = port }, &answer));
}

test "a connection whose write failed is closed, and the next send opens another and goes" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var scratches: ScratchPool = try .init(gpa, .{
        .slots = 1,
        .bytes = limits.request_scratch_bytes_max,
    });
    defer scratches.deinit(gpa);
    const ok = httpResponse("200 OK", "{\"id\":\"ok-2\"}");
    const server = try TestServer.startMany(&.{ .reset, .{ .respond = ok } });
    defer server.finish();
    // When the send reuses the dead connection, the server's second connection never comes;
    // one opened here ends it, so the test fails instead of waiting forever.
    errdefer if (std.Io.net.IpAddress.parseIp4("127.0.0.1", server.port())) |address| {
        if (address.connect(io, .{ .mode = .stream })) |stream| stream.close(io) else |_| {}
    } else |_| {};
    var url_buffer: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buffer, "http://127.0.0.1:{d}/emails", .{server.port()});
    var resend: Resend = try .init(gpa, io, .{
        .api_key = test_key,
        .from = "hello@example.com",
        .url = url,
        .scratches = &scratches,
    });
    defer resend.deinit(gpa);
    {
        // What `post` does, with a pause before the write so the server's reset lands first.
        var req = try resend.client.request(.POST, resend.endpoint, .{ .keep_alive = false });
        defer req.deinit();
        try io.sleep(.fromMilliseconds(100), .awake);
        var json = "{}".*;
        try std.testing.expectError(error.WriteFailed, req.sendBodyComplete(&json));
    }
    try std.testing.expectEqual(0, resend.client.connection_pool.free_len);
    var answer: Answer = .{};
    const result = resend.sender().send(&resend, &test_email, &answer);
    try std.testing.expectEqualStrings("ok-2", result.accepted);
    server.join();
    try std.testing.expectEqual(2, server.accepted);
    try std.testing.expectEqual(0, resend.client.connection_pool.free_len);
}

test "a 2xx in an encoding the client does not read is sent with no id; a 4xx still fails" {
    var answer: Answer = .{};
    const zstd = "HTTP/1.1 200 OK\r\nContent-Encoding: zstd\r\nContent-Length: 14\r\n\r\n" ++
        "{\"id\":\"ok-1\"}";
    const taken = try answerFor(zstd, &answer);
    try std.testing.expect(taken == .accepted);
    try std.testing.expectEqualStrings("", taken.accepted);
    const gzip = "HTTP/1.1 422 No\r\nContent-Encoding: gzip\r\nContent-Length: 27\r\n\r\n" ++
        "{\"name\":\"validation_error\"}";
    try expectFailed("resend 422", try answerFor(gzip, &answer));
}
