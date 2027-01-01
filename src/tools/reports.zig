//! The read commands: `wedding report`, `parties`, `unclaimed`, `link`, `outbox`, `query` and
//! `export`. Each runs inside a read-only transaction and uses only `.read` loaders and the
//! queries of `db/reports.zig`, so none takes a row lock or can write. They print guest names,
//! phone numbers and emails, because that is what they are for; nothing else does.

const std = @import("std");
const assert = std.debug.assert;
const pg = @import("pg");
const core = @import("core");
const db = @import("db");
const env = @import("env.zig");
const changes = @import("changes.zig");

const limits = core.limits;
const state = core.state;
const reports = db.reports;
const Timestamp = core.time.Timestamp;

/// Opens the environment, and runs `body(session, out, rest...)` twice in one read-only
/// transaction at repeatable read, so both see the same rows: first with what it prints
/// discarded, then with it on `context.out`. So a stored row core refuses stops the command
/// before it prints a line, and a refusal, on standard error, is printed by the first.
fn read(
    context: env.Context,
    name: env.Name,
    comptime body: anytype,
    rest: anytype,
) !bool {
    var session: env.Session = undefined;
    if (!try env.open(changes.openContext(context), name, &session)) return false;
    defer session.close();
    const Run = Twice(body, @TypeOf(rest));
    return db.connect.readTransaction(&session.conn, Run.run, .{ &session, context.out, rest });
}

/// Opens the environment, and runs `body(session, rest...)` once in a read-only transaction.
fn readOnce(
    context: env.Context,
    name: env.Name,
    comptime body: anytype,
    rest: anytype,
) !bool {
    var session: env.Session = undefined;
    if (!try env.open(changes.openContext(context), name, &session)) return false;
    defer session.close();
    return db.connect.readTransaction(&session.conn, body, .{&session} ++ rest);
}

fn Twice(comptime body: anytype, comptime Rest: type) type {
    return struct {
        fn run(session: *env.Session, out: *std.Io.Writer, rest: Rest) anyerror!bool {
            try repeatableRead(&session.conn);
            var discarding: std.Io.Writer.Discarding = .init(&.{});
            if (!try @call(.auto, body, .{ session, &discarding.writer } ++ rest)) return false;
            return @call(.auto, body, .{ session, out } ++ rest);
        }
    };
}

/// Makes every statement of the transaction read one snapshot. Run first in it.
fn repeatableRead(conn: *pg.Conn) !void {
    _ = try conn.exec("set transaction isolation level repeatable read", .{});
}

// `wedding report`.

pub const report_spec: env.Spec = .{ .command = "report", .usage = "<env>", .positional_count = 0 };

/// `wedding report <env>`.
pub fn report(context: env.Context, args: []const []const u8) !bool {
    const parsed = try env.parseArgs(report_spec, args, context.err) orelse return false;
    return read(context, parsed.environment, writeReport, .{context.now});
}

/// For each round, and for all of them together: its parties and listed guests, how many set
/// up their invitation, the listed guests' answers, plus-ones added against allowed, the
/// people attending, and their dietary needs.
pub fn writeReport(session: *env.Session, w: *std.Io.Writer, now: Timestamp) anyerror!bool {
    var rows = try reports.roundCounts(&session.conn);
    defer rows.deinit();
    var total: reports.RoundCounts = std.mem.zeroInit(reports.RoundCounts, .{
        .name = "All rounds",
        .round = .{ .opens_at = null, .rsvp_closes_at = null },
    });
    var rounds_count: usize = 0;
    while (try rows.next()) |counts| : (rounds_count += 1) {
        try w.print("{s}: {s}\n", .{ counts.name, phaseText(counts.round, now) });
        try writeCounts(w, &counts);
        inline for (@typeInfo(reports.RoundCounts).@"struct".field_names) |field| {
            if (@FieldType(reports.RoundCounts, field) == u32) {
                @field(total, field) += @field(counts, field);
            }
        }
    }
    if (rounds_count == 0) {
        try w.writeAll("No rounds yet: import a guest list first.\n");
        return true;
    }
    try w.writeAll("All rounds:\n");
    try writeCounts(w, &total);
    return true;
}

fn phaseText(round: state.Round, now: Timestamp) []const u8 {
    return switch (round.phase(now)) {
        .not_opened => "not opened",
        .open => "open",
        .closed => "closed",
    };
}

fn writeCounts(w: *std.Io.Writer, counts: *const reports.RoundCounts) !void {
    try w.print("  {d} parties, {d} listed guests, {d} set up their invitation\n", .{
        counts.parties,
        counts.listed,
        counts.set_up,
    });
    try w.print("  listed guests: {d} yes, {d} no, {d} pending\n", .{
        counts.yes,
        counts.no,
        counts.pending,
    });
    try w.print("  plus-ones: {d} added of {d} allowed\n", .{
        counts.plus_ones,
        counts.plus_ones_allowed,
    });
    try w.print("  attending: {d} ({d} listed yes, {d} plus-ones)\n", .{
        counts.attending,
        counts.yes,
        counts.plus_ones,
    });
    try w.print("  dietary needs of those attending: {d} none, {d} gluten-free, " ++
        "{d} vegetarian\n", .{ counts.no_dietary_need, counts.gluten_free, counts.vegetarian });
}

// `wedding parties`.

pub const parties_spec: env.Spec = .{
    .command = "parties",
    .usage = "<env> [--round <name>]",
    .positional_count = 0,
    .options = &.{"--round"},
};

/// `wedding parties <env> [--round <name>]`.
pub fn parties(context: env.Context, args: []const []const u8) !bool {
    const parsed = try env.parseArgs(parties_spec, args, context.err) orelse return false;
    var round_name: ?[]const u8 = null;
    if (parsed.options[0]) |text| {
        round_name = try env.parseLabel(.{
            .command = "parties",
            .what = "round",
            .text = text,
        }, context.err) orelse
            return false;
    }
    return read(context, parsed.environment, writeParties, .{ context.err, round_name });
}

pub const Outputs = struct { out: *std.Io.Writer, err: *std.Io.Writer };

/// Every party, or the round's, with its members, plus-ones, answers, dietary needs and
/// message.
pub fn writeParties(
    session: *env.Session,
    w: *std.Io.Writer,
    err: *std.Io.Writer,
    round_name: ?[]const u8,
) anyerror!bool {
    const conn = &session.conn;
    if (round_name) |name| if (!try reports.roundExists(conn, name)) {
        try changes.refuseUnknown(conn, err, .{
            .command = "parties",
            .kind = .round,
            .typed = name,
        });
        return false;
    };
    var rows = try reports.guestRows(conn, round_name);
    defer rows.deinit();
    var party: ?state.PartyId = null;
    while (try rows.next()) |row| {
        if (party != row.party_id) {
            party = row.party_id;
            try w.print("{s} ({s}), allowed {d} {s}\n", .{
                row.party_label,
                row.round_name,
                row.max_plus_ones,
                if (row.max_plus_ones == 1) "plus-one" else "plus-ones",
            });
            try writeMessage(w, row.message);
        }
        try writeMember(w, &row);
    }
    if (party == null) try w.writeAll("No parties.\n");
    return true;
}

fn writeMessage(w: *std.Io.Writer, message: []const u8) !void {
    if (message.len == 0) return w.writeAll("  no message\n");
    try w.writeAll("  message:\n");
    var lines = std.mem.splitScalar(u8, message, '\n');
    // Each line takes at least its line break.
    for (0..message.len + 1) |_| {
        const line = lines.next() orelse break;
        try w.print("    {s}\n", .{std.mem.trimEnd(u8, line, "\r")});
    }
}

fn writeMember(w: *std.Io.Writer, row: *const reports.GuestRow) !void {
    try w.print("  - {s}{s}: {t}, {s}", .{
        row.name,
        if (row.is_plus_one) " (plus-one)" else "",
        row.rsvp,
        dietaryText(row.dietary),
    });
    if (!row.is_plus_one) {
        if (row.email) |email| {
            const confirmed = if (row.email_verified_at != null) "confirmed" else "unconfirmed";
            try w.print(", {s} ({s})", .{ email, confirmed });
        } else {
            try w.writeAll(", no email");
        }
    }
    try w.writeByte('\n');
}

fn dietaryText(dietary: state.Dietary) []const u8 {
    return switch (dietary) {
        .none => "no dietary need",
        .gluten_free => "gluten-free",
        .vegetarian => "vegetarian",
    };
}

// `wedding unclaimed`.

pub const unclaimed_spec: env.Spec = .{
    .command = "unclaimed",
    .usage = "<env> [--invited-by <bride|groom>]",
    .positional_count = 0,
    .options = &.{"--invited-by"},
};

/// `wedding unclaimed <env> [--invited-by <bride|groom>]`.
pub fn unclaimed(context: env.Context, args: []const []const u8) !bool {
    const parsed = try env.parseArgs(unclaimed_spec, args, context.err) orelse return false;
    const invited_by = try env.parseInviter(.{
        .command = "unclaimed",
        .text = parsed.options[0],
    }, context.err) orelse
        return false;
    return read(context, parsed.environment, writeUnclaimed, .{
        invited_by.filter,
        context.now,
    });
}

/// The guests `operator.awaitsNudge` picks, with their phone numbers.
pub fn writeUnclaimed(
    session: *env.Session,
    w: *std.Io.Writer,
    invited_by: ?state.Inviter,
    now: Timestamp,
) anyerror!bool {
    var rows = try reports.unclaimedRows(&session.conn);
    defer rows.deinit();
    var listed_count: usize = 0;
    while (try rows.next()) |row| {
        if (!core.operator.awaitsNudge(row.guest, invited_by, now)) continue;
        listed_count += 1;
        try w.print("{s}, {s}: {s}, {s}, the {t}'s guest\n", .{
            row.round_name,
            row.party_label,
            row.name,
            // `awaitsNudge` picks only a guest with a phone, from this same row.
            row.phone.?,
            row.guest.invited_by,
        });
    }
    try w.print("{d} texted and not set up.\n", .{listed_count});
    return true;
}

// `wedding link`.

pub const link_spec: env.Spec = .{
    .command = "link",
    .usage = "<env> <party> <name>",
    .positional_count = 2,
};

/// `wedding link <env> <party> <name>`.
pub fn link(context: env.Context, args: []const []const u8) !bool {
    const parsed = try env.parseArgs(link_spec, args, context.err) orelse return false;
    const err = context.err;
    const label = try env.parseLabel(.{
        .command = "link",
        .what = "party",
        .text = parsed.positional[0],
    }, err) orelse
        return false;
    const name = try env.parseLabel(.{
        .command = "link",
        .what = "name",
        .text = parsed.positional[1],
    }, err) orelse
        return false;
    return read(context, parsed.environment, writeLink, .{ &context, label, name });
}

/// The link of the listed guest `name` in the party labelled `label`.
pub fn writeLink(
    session: *env.Session,
    out: *std.Io.Writer,
    context: *const env.Context,
    label: []const u8,
    name: []const u8,
) anyerror!bool {
    const conn = &session.conn;
    const moving = try db.load.movingParty(conn, context.scratch, label, .read) orelse {
        try changes.refuseUnknown(conn, context.err, .{
            .command = "link",
            .kind = .party,
            .typed = label,
        });
        return false;
    };
    const party = (try db.load.party(conn, context.scratch, moving.id, .read)) orelse {
        try changes.refuseUnknown(conn, context.err, .{
            .command = "link",
            .kind = .party,
            .typed = label,
        });
        return false;
    };
    const member = party.listedNamed(name) orelse {
        try context.err.print("wedding link: {s} lists nobody named {s}\n", .{ label, name });
        return false;
    };
    var name_buffer: [limits.name_bytes_max]u8 = undefined;
    const found = try reports.recipient(conn, member.id, &name_buffer) orelse {
        try context.err.print("wedding link: {s} lists nobody named {s}\n", .{ label, name });
        return false;
    };
    const invite_token = found.invite_token orelse {
        try context.err.print("wedding link: {s} has no link, since the guest list gives " ++
            "them no phone number\n", .{found.name});
        return false;
    };
    try core.invite_text.writeLink(out, session.environment.base_url, invite_token);
    try out.writeByte('\n');
    return true;
}

// `wedding outbox`.

pub const outbox_spec: env.Spec = .{ .command = "outbox", .usage = "<env>", .positional_count = 0 };

/// `wedding outbox <env>`.
pub fn outbox(context: env.Context, args: []const []const u8) !bool {
    const parsed = try env.parseArgs(outbox_spec, args, context.err) orelse return false;
    return read(context, parsed.environment, writeOutbox, .{context.now});
}

/// How many emails were sent today, and every unsent one, oldest first, with its status by
/// `outbox.status`.
pub fn writeOutbox(session: *env.Session, w: *std.Io.Writer, now: Timestamp) anyerror!bool {
    const conn = &session.conn;
    const sent = try db.load.sentToday(conn, now);
    try w.print("Sent since 00:00 UTC, when the daily cap resets: {d}, {d} of them " ++
        "confirmations.\n", .{ sent.all, sent.confirmations });
    const unsent_count = try reports.unsentCount(conn);
    try w.print("Unsent: {d}.\n", .{unsent_count});
    var rows = try reports.unsentRows(conn);
    defer rows.deinit();
    var shown_count: u32 = 0;
    var failed_count: u32 = 0;
    var refused_count: u32 = 0;
    var unavailable_count: u32 = 0;
    while (try rows.next()) |row| : (shown_count += 1) {
        try w.print("  - #{d} {t} to {s}, queued {f}: ", .{
            @backingInt(row.row.id),
            row.row.kind,
            row.to_email,
            EventTime{ .at = row.row.created_at },
        });
        const shown = core.outbox.status(row.row, now);
        failed_count += @intFromBool(shown == .failed);
        refused_count += @intFromBool(shown == .account_refused);
        unavailable_count += @intFromBool(shown == .provider_unavailable);
        // A row set aside used no attempts on the provider, so it shows why, not a count.
        if (shown == .set_aside) {
            // The worker writes the reason when it reaches the row; until then, it is this.
            const unwritten = core.outbox.set_aside_prefix ++ "no guest has this address now";
            try w.writeAll(if (row.row.set_aside) row.last_error else unwritten);
        } else {
            try w.print("{t} after {d} attempts", .{ shown, row.row.attempts });
            if (row.last_error.len > 0) try w.print("; last error: {s}", .{row.last_error});
        }
        try w.writeByte('\n');
    }
    if (shown_count < unsent_count) {
        try w.print("  and {d} more, newer.\n", .{unsent_count - shown_count});
    }
    const name = session.environment.name;
    if (failed_count > 0) try w.print("Failed rows are never tried again on their own. Once " ++
        "what failed is fixed, wedding retry-email {t} <id> queues one again, and " ++
        "wedding retry-email {t} failed queues every one.\n", .{ name, name });
    if (refused_count > 0) try w.print("The provider refuses the account, not the emails: a " ++
        "wrong or revoked RESEND_API_KEY (401), a sender or domain Resend has not verified " ++
        "(403), or its rate limit or quota (429). No attempt is used; each is sent once the " ++
        "account is fixed, with no command. One a day old uses its attempts, and then shows " ++
        "as failed.\n", .{});
    if (unavailable_count > 0) try w.writeAll("The provider is failing, not the emails: a 5xx " ++
        "from Resend, a timeout, or no connection. No attempt is used, and the worker tries " ++
        "less often while it lasts, once a minute at most; each is sent once Resend answers " ++
        "again, with no command. One a day old uses its attempts, and then shows as failed.\n");
    return true;
}

const EventTime = struct {
    at: Timestamp,

    pub fn format(time: EventTime, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try core.time.writeEventTime(w, time.at);
    }
};

// `wedding query`.

pub const query_spec: env.Spec = .{
    .command = "query",
    .usage = "<env> \"<select ...>\"",
    .positional_count = 1,
};

/// `wedding query <env> "<select ...>"`.
pub fn query(context: env.Context, args: []const []const u8) !bool {
    const parsed = try env.parseArgs(query_spec, args, context.err) orelse return false;
    var statement_buffer: [reports.query_statement_bytes_max]u8 = undefined;
    const statement = switch (reports.wrapQuery(parsed.positional[0], &statement_buffer)) {
        .statement => |found| found,
        .refused => |problem| {
            try context.err.print("wedding query: the query is {s}\n", .{switch (problem) {
                .empty => "empty",
                .too_long => std.fmt.comptimePrint(
                    "over {d} bytes",
                    .{limits.query_sql_bytes_max},
                ),
            }});
            return false;
        },
    };
    var session: env.Session = undefined;
    // As the role that reads the app's tables and writes none, and may call no function only a
    // superuser may.
    var open_context = changes.openContext(context);
    open_context.role = .query;
    if (!try env.open(open_context, parsed.environment, &session)) return false;
    defer session.close();
    const outputs: Outputs = .{ .out = context.out, .err = context.err };
    return runQuery(&session, outputs, statement);
}

/// Runs `statement` in a read-only transaction and prints each row as one JSON object. A
/// statement Postgres refuses, such as one that writes, prints Postgres's message, and any
/// other failure one line naming it.
pub fn runQuery(session: *env.Session, outputs: Outputs, statement: []const u8) !bool {
    const conn = &session.conn;
    return db.connect.readTransaction(conn, writeRows, .{ conn, outputs, statement }) catch |err| {
        if (err == error.WriteFailed) return err;
        try outputs.out.flush();
        switch (err) {
            error.PG => {
                const message = if (conn.err) |found| found.message else "the database refused it";
                try outputs.err.print("wedding query: {s}\n", .{message});
            },
            error.WrongNumberOfParameters => try outputs.err.writeAll("wedding query: the " ++
                "query has a parameter, such as $1; write the value into the query instead\n"),
            else => try outputs.err.print("wedding query: the query failed: {t}\n", .{err}),
        }
        return false;
    };
}

fn writeRows(conn: *pg.Conn, outputs: Outputs, statement: []const u8) anyerror!bool {
    var rows = try reports.query(conn, statement);
    defer rows.deinit();
    while (true) {
        const row = rows.next() catch |err| {
            if (err != error.TooManyRows) return err;
            try outputs.err.print("wedding query: stopped after {d} rows; narrow the query, " ++
                "such as with a where or a limit\n", .{limits.query_rows_max});
            return false;
        } orelse break;
        try outputs.out.print("{s}\n", .{row});
    }
    return true;
}

// `wedding export`.

pub const export_spec: env.Spec = .{ .command = "export", .usage = "<env>", .positional_count = 0 };

/// Where `wedding export` writes, from the repository's root, which git ignores.
pub const exports_path = "data/exports";

/// `wedding export <env>`.
pub fn exportGuests(context: env.Context, args: []const []const u8) !bool {
    const parsed = try env.parseArgs(export_spec, args, context.err) orelse return false;
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(context.io, exports_path);
    var dir = try cwd.openDir(context.io, exports_path, .{});
    defer dir.close(context.io);
    var name_buffer: [64]u8 = undefined;
    const file_name = try exportName(&name_buffer, parsed.environment, context.now);
    const outputs: Outputs = .{ .out = context.out, .err = context.err };
    const at: ExportAt = .{ .io = context.io, .dir = dir, .file_name = file_name };
    if (!try readOnce(context, parsed.environment, writeExport, .{ at, outputs })) return false;
    try context.out.print("Wrote {s}/{s}\n", .{ exports_path, file_name });
    return true;
}

/// `<env>-guests-<UTC instant>.csv`, such as `dev-guests-20270110T150405Z.csv`.
pub fn exportName(buffer: *[64]u8, name: env.Name, now: Timestamp) ![]const u8 {
    const at = core.time.utcDateTime(now);
    const format = "{t}-guests-{d:0>4}{d:0>2}{d:0>2}T{d:0>2}{d:0>2}{d:0>2}Z.csv";
    return std.fmt.bufPrint(buffer, format, .{
        name,
        at.date.year,
        at.date.month,
        at.date.day,
        at.hour,
        at.minute,
        at.second,
    });
}

pub const ExportAt = struct {
    io: std.Io,
    /// Where the file is created. It must not exist yet.
    dir: std.Io.Dir,
    file_name: []const u8,
};

pub const export_header = "round,party,name,plus_one,invited_by,phone,email," ++
    "email_confirmed,invited,rsvp,dietary,party_message";

/// Writes one CSV row per guest, plus-ones included, to a new file. A file of that name already
/// there is refused, and left as it is.
pub fn writeExport(session: *env.Session, at: ExportAt, outputs: Outputs) anyerror!bool {
    // Every row is read once before the file is made, in the snapshot the rows are then
    // written from, so a stored row core refuses leaves no file behind.
    try repeatableRead(&session.conn);
    {
        var checked = try reports.guestRows(&session.conn, null);
        defer checked.deinit();
        while (try checked.next()) |_| {}
    }
    const file = at.dir.createFile(at.io, at.file_name, .{ .exclusive = true }) catch |err| {
        if (err != error.PathAlreadyExists) return err;
        try outputs.err.print("wedding export: {s} exists already; nothing written\n", .{
            at.file_name,
        });
        return false;
    };
    defer file.close(at.io);
    var buffer: [limits.tool_output_buffer_bytes_max]u8 = undefined;
    var file_writer = file.writer(at.io, &buffer);
    const w = &file_writer.interface;
    try w.writeAll(export_header ++ "\r\n");
    var rows = try reports.guestRows(&session.conn, null);
    defer rows.deinit();
    while (try rows.next()) |row| try writeExportRow(w, &row);
    try w.flush();
    return true;
}

/// One guest's row. Text a guest or the guest list gave goes through
/// `csv.writeSpreadsheetText`, so a spreadsheet does not run it; what the tool writes itself
/// goes through `csv.writeField`.
fn writeExportRow(w: *std.Io.Writer, row: *const reports.GuestRow) !void {
    const csv = core.csv;
    try csv.writeSpreadsheetText(w, row.round_name);
    try w.writeByte(',');
    try csv.writeSpreadsheetText(w, row.party_label);
    try w.writeByte(',');
    try csv.writeSpreadsheetText(w, row.name);
    try w.print(",{s},", .{if (row.is_plus_one) "yes" else "no"});
    if (row.invited_by) |inviter| try w.print("{t}", .{inviter});
    try w.writeByte(',');
    if (row.phone) |phone| try csv.writeField(w, phone);
    try w.writeByte(',');
    if (row.email) |email| try csv.writeSpreadsheetText(w, email);
    try w.print(",{s},", .{if (row.email_verified_at != null) "yes" else "no"});
    if (row.invite_sent_at) |sent_at| try core.time.writeDate(w, core.time.eventDate(sent_at));
    try w.print(",{t},{t},", .{ row.rsvp, row.dietary });
    try csv.writeSpreadsheetText(w, row.message);
    try w.writeAll("\r\n");
}
