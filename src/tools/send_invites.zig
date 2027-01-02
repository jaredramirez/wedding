//! `wedding send-invites <env> <round> [--invited-by <bride|groom>] [--send]`: texts each
//! listed guest in a round their link, through Messages on a Mac.
//!
//! `operator.decideSendInvite` picks the guests, one at a time. Without `--send` it prints each
//! recipient, their text and its length as SMS, in one read-only transaction, and writes
//! nothing. With `--send` each guest is a transaction of its own: take the guest's send lock,
//! decide, hand the text to the sender, then lock the guest's row only to record
//! `invite_sent_at`, and commit. A run that finds the send lock taken skips the guest, so two
//! runs never text one guest at once, and no guest's own request waits on the hand-off. A run
//! stopped part-way has recorded everyone it texted, and the next run skips them. A sender
//! that fails leaves its guest unrecorded and stops the run. A record that fails after the
//! hand-off is tried again on a fresh connection; when it still fails, the run stops and names
//! the guest as texted and not recorded, whom a run again would text again.
//!
//! The sender and the pause between texts are passed in: `wedding` passes `messages`, which
//! runs `osascript` and is the only code that texts anyone, and tests pass stubs.

const std = @import("std");
const assert = std.debug.assert;
const pg = @import("pg");
const core = @import("core");
const db = @import("db");
const env = @import("env.zig");
const changes = @import("changes.zig");

const limits = core.limits;
const state = core.state;
const operator = core.operator;
const invite_text = core.invite_text;
const Timestamp = core.time.Timestamp;

/// The text every guest gets, with `{first_name}` and `{link}` filled in.
pub const template = std.mem.trimEnd(u8, @embedFile("invite_message.txt"), "\n");

comptime {
    @setEvalBranchQuota(10 * limits.invite_template_bytes_max);
    assert(invite_text.check(template) == null);
}

/// Hands one text to whatever sends it. It returns once the text is handed over.
pub const Sender = struct {
    context: *anyopaque,
    send: *const Send,
};

/// One text, and the phone number it goes to, in E.164.
pub const Message = struct { phone: []const u8, text: []const u8 };

pub const Send = fn (context: *anyopaque, io: std.Io, message: Message) anyerror!void;

/// Waits between two texts, so a run of similar texts does not look like spam, and before a
/// record is tried again, so a database that restarts has time to.
pub const Pause = *const fn (io: std.Io, wait: Wait) anyerror!void;

pub const Wait = enum { between_texts, before_record_retry };

pub const spec: env.Spec = .{
    .command = "send-invites",
    .usage = "<env> <round> [--invited-by <bride|groom>] [--send]",
    .positional_count = 1,
    .flags = &.{"--send"},
    .options = &.{"--invited-by"},
};

/// How one run goes, from its arguments.
pub const Run = struct {
    context: env.Context,
    session: *env.Session,
    round_name: []const u8,
    invited_by: ?state.Inviter,
};

/// `wedding send-invites <env> <round> [--invited-by <bride|groom>] [--send]`.
pub fn run(
    context: env.Context,
    args: []const []const u8,
    sender: Sender,
    pause: Pause,
) !bool {
    const parsed = try env.parseArgs(spec, args, context.err) orelse return false;
    const err = context.err;
    const round_name = try env.parseLabel(.{
        .command = "send-invites",
        .what = "round",
        .text = parsed.positional[0],
    }, err) orelse return false;
    const invited_by = try env.parseInviter(.{
        .command = "send-invites",
        .text = parsed.options[0],
    }, err) orelse
        return false;
    var session: env.Session = undefined;
    if (!try env.open(changes.openContext(context), parsed.environment, &session)) return false;
    defer session.close();
    const send_run: Run = .{
        .context = context,
        .session = &session,
        .round_name = round_name,
        .invited_by = invited_by.filter,
    };
    if (!parsed.flags[0]) return db.connect.readTransaction(&session.conn, dryRun, .{send_run});
    return send(send_run, sender, pause);
}

/// The guests a run would text now, in id order, in `Buffers.guest_ids`, and their round.
const Listed = struct { round_id: state.RoundId, guest_ids: []const state.GuestId };

/// One guest of the run's round.
const Which = struct { round_id: state.RoundId, guest_id: state.GuestId };

/// The round's guests `decideSendInvite` would text now, each printed with their text and its
/// length when `print` is set. Null, with a refusal, when there is no such round or it is not
/// open.
fn textable(send_run: Run, print: bool) anyerror!?Listed {
    const conn = &send_run.session.conn;
    const now = send_run.context.now;
    const found = try db.load.roundState(conn, send_run.round_name, .read) orelse {
        const err = send_run.context.err;
        try changes.refuseUnknown(conn, err, .{
            .command = "send-invites",
            .kind = .round,
            .typed = send_run.round_name,
        });
        return null;
    };
    if (operator.refuseSendRound(found.round, now)) |refusal| {
        try writeRefusal(send_run, refusal);
        return null;
    }
    const ids = send_run.context.buffers.guest_ids;
    const guest_ids = try db.reports.roundGuestIds(conn, send_run.round_name, ids);
    var decided: Decided = .{};
    var texts_count: usize = 0;
    var long_count: u32 = 0;
    for (guest_ids) |guest_id| {
        const which: Which = .{ .round_id = found.id, .guest_id = guest_id };
        switch (try decide(send_run, which, now, &decided)) {
            .skip => {},
            .refused => |outcome| {
                try writeRefusal(send_run, outcome);
                return null;
            },
            .send => |found_text| {
                if (print and try writeMeasuredText(send_run.context.out, &found_text)) {
                    long_count += 1;
                }
                // `texts_count` never passes the index of the guest being read.
                ids[texts_count] = guest_id;
                texts_count += 1;
            },
        }
    }
    if (long_count > 0) try send_run.context.out.print("Warning: {d} {s} longer than one " ++
        "SMS; a phone without iMessage gets each in parts\n", .{
        long_count,
        if (long_count == 1) "text is" else "texts are",
    });
    return .{ .round_id = found.id, .guest_ids = ids[0..texts_count] };
}

/// What one guest's decision came to.
const Step = union(enum) {
    skip,
    refused: operator.SendOutcome,
    send: Text,
};

/// A text to send, in `Decided`.
const Text = struct {
    name: []const u8,
    phone: core.phone.Phone,
    text: []const u8,
};

/// Room for one guest's text and name.
const Decided = struct {
    name_buffer: [limits.name_bytes_max]u8 = undefined,
    text_buffer: [text_bytes_max]u8 = undefined,
};

const text_bytes_max = limits.invite_template_bytes_max * 2 + limits.base_url_bytes_max;

fn writeText(w: *std.Io.Writer, text: *const Text) !void {
    try w.print("{s}, {s}:\n  {s}\n", .{ text.name, text.phone.slice(), text.text });
}

/// Writes the text with its length as SMS, and returns whether it takes more than one.
fn writeMeasuredText(w: *std.Io.Writer, text: *const Text) !bool {
    const measured = invite_text.segments(text.text);
    try w.print("{s}, {s}: {d} {s} characters, {d} SMS\n  {s}\n", .{
        text.name,
        text.phone.slice(),
        measured.units,
        switch (measured.encoding) {
            .gsm7 => "GSM-7",
            .ucs2 => "UCS-2",
        },
        measured.segments,
        text.text,
    });
    if (measured.segments == 1) return false;
    try w.print("  Warning: {s}'s text takes {d} SMS\n", .{ text.name, measured.segments });
    return true;
}

fn writeRefusal(send_run: Run, outcome: operator.SendOutcome) !void {
    const err = send_run.context.err;
    const round_name = send_run.round_name;
    switch (outcome) {
        .round_not_open => try err.print("wedding send-invites: {s} has not opened; open it " ++
            "first with wedding round {t} {s} --open <date>\n", .{
            round_name,
            send_run.session.environment.name,
            round_name,
        }),
        .round_closed => try err.print("wedding send-invites: {s} is closed: its guests can " ++
            "no longer answer, so nobody is texted\n", .{round_name}),
        // `send` calls this only for `.refused`, which `decide` returns for these two alone.
        .send, .skip => unreachable,
    }
}

/// Loads the guest, and decides. A guest who no longer qualifies by the time their name, link
/// and number are read is skipped: an import may change them between the two reads.
fn decide(send_run: Run, which: Which, now: Timestamp, decided: *Decided) !Step {
    const conn = &send_run.session.conn;
    const guest = (try db.load.inviteGuest(conn, which.guest_id, .read)) orelse return .skip;
    const decision = operator.decideSendInvite(.{
        .round_id = which.round_id,
        .guest = guest,
        .invited_by = send_run.invited_by,
    }, now);
    switch (decision.outcome) {
        .skip => return .skip,
        .round_not_open, .round_closed => return .{ .refused = decision.outcome },
        .send => {},
    }
    const found = try db.reports.recipient(conn, which.guest_id, &decided.name_buffer) orelse
        return .skip;
    const number = found.phone orelse return .skip;
    const invite_token = found.invite_token orelse return .skip;
    var w: std.Io.Writer = .fixed(&decided.text_buffer);
    try invite_text.write(&w, &.{
        .template = template,
        .guest_name = found.name,
        .base_url = send_run.session.environment.base_url,
        .invite_token = invite_token,
    });
    return .{ .send = .{ .name = found.name, .phone = number, .text = w.buffered() } };
}

fn dryRun(send_run: Run) anyerror!bool {
    // Every guest is decided once without printing, in the one snapshot the printing pass
    // reads, so a stored row core refuses stops the run before it prints a text.
    _ = try send_run.session.conn.exec("set transaction isolation level repeatable read", .{});
    _ = try textable(send_run, false) orelse return false;
    const listed = try textable(send_run, true) orelse return false;
    const count = listed.guest_ids.len;
    try send_run.context.out.print("The lengths are for links to {s}.\n", .{
        send_run.session.environment.base_url,
    });
    try send_run.context.out.print("Would text {d} {s}. Dry run: nothing was sent or " ++
        "written. Run again with --send to send.\n", .{ count, guests(count) });
    return true;
}

/// What a run came to, guest by guest.
const Counts = struct {
    texted: u32 = 0,
    /// Another run held their send lock.
    busy: u32 = 0,
    /// Another run recorded a text to them while Messages had this run's.
    twice: u32 = 0,
};

/// Texts the guests a read finds, each decided again under their send lock, and pauses
/// between texts.
fn send(send_run: Run, sender: Sender, pause: Pause) !bool {
    const conn = &send_run.session.conn;
    const listed = try db.connect.readTransaction(conn, textable, .{ send_run, false }) orelse
        return false;
    var counts: Counts = .{};
    for (listed.guest_ids, 0..) |guest_id, index| {
        if (index > 0) try pause(send_run.context.io, .between_texts);
        const which: Which = .{ .round_id = listed.round_id, .guest_id = guest_id };
        switch (try sendOne(send_run, .{ .sender = sender, .pause = pause }, which)) {
            .skip => {},
            .busy => counts.busy += 1,
            .sent => counts.texted += 1,
            .maybe_twice => counts.twice += 1,
            .refused => |outcome| {
                try writeRefusal(send_run, outcome);
                return writeStopped(send_run, counts.texted);
            },
            .not_handed_over => return writeStopped(send_run, counts.texted),
            // Its line names the guest.
            .not_recorded => return false,
        }
    }
    return writeCounts(send_run, counts);
}

fn writeCounts(send_run: Run, counts: Counts) !bool {
    const out = send_run.context.out;
    try out.print("Texted {d} {s}.\n", .{ counts.texted, guests(counts.texted) });
    if (counts.busy == 0 and counts.twice == 0) return true;
    // A run that skipped a guest fails, so the round is not read as sent.
    try out.flush();
    const err = send_run.context.err;
    if (counts.busy > 0) try err.print("wedding send-invites: skipped {d} {s} another run " ++
        "was texting; a run again texts any of them it did not\n", .{
        counts.busy,
        guests(counts.busy),
    });
    if (counts.twice > 0) try err.print("wedding send-invites: {d} {s} may have been texted " ++
        "twice, as each line above says\n", .{ counts.twice, guests(counts.twice) });
    return false;
}

fn writeStopped(send_run: Run, texts_count: u32) !bool {
    try send_run.context.err.print("wedding send-invites: stopped; the {d} texted before are " ++
        "recorded, and a run again texts the rest\n", .{texts_count});
    return false;
}

const Outcome = union(enum) {
    skip,
    /// Another run holds the guest's send lock.
    busy,
    refused: operator.SendOutcome,
    sent,
    /// Handed over, and another run had recorded a text to the guest first.
    maybe_twice,
    /// The sender failed, and the guest is left unrecorded.
    not_handed_over,
    /// The text was handed over and could not be recorded, which a line says.
    not_recorded,
};

/// What hands a text over, and what waits before a record is tried again.
const Hands = struct { sender: Sender, pause: Pause };

/// One guest's hand-off: the text, once the sender took it.
const HandOff = struct {
    decided: Decided = .{},
    texted: ?Text = null,
};

/// Texts one guest when `decideSendInvite` still says to, and records it.
fn sendOne(send_run: Run, hands: Hands, which: Which) !Outcome {
    var hand_off: HandOff = .{};
    const conn = &send_run.session.conn;
    const args = .{ send_run, hands.sender, which, &hand_off };
    return db.connect.transaction(conn, handOver, args) catch |err| {
        const texted = hand_off.texted orelse return err;
        const failed: Failed = .{ .guest_id = which.guest_id, .texted = &texted };
        return recordAgain(send_run, hands.pause, failed, err);
    };
}

/// In one transaction: the guest's send lock, held until it ends; the decision; the
/// hand-off; and the record, with the guest's row locked only for it.
fn handOver(send_run: Run, sender: Sender, which: Which, hand_off: *HandOff) anyerror!Outcome {
    const conn = &send_run.session.conn;
    const io = send_run.context.io;
    if (!try db.load.trySendLock(conn, which.guest_id)) {
        const name_buffer = &hand_off.decided.name_buffer;
        const found = try db.reports.recipient(conn, which.guest_id, name_buffer) orelse
            return .skip;
        try send_run.context.out.print("Another run is texting {s}; skipped.\n", .{found.name});
        return .busy;
    }
    switch (try decide(send_run, which, try clock(io), &hand_off.decided)) {
        .skip => return .skip,
        .refused => |outcome| return .{ .refused = outcome },
        .send => |found| {
            try writeText(send_run.context.out, &found);
            try send_run.context.out.flush();
            const message: Message = .{ .phone = found.phone.slice(), .text = found.text };
            sender.send(sender.context, io, message) catch |err| {
                try send_run.context.err.print("wedding send-invites: the text to {s} was not " ++
                    "handed over: {t}\n", .{ found.name, err });
                return .not_handed_over;
            };
            hand_off.texted = found;
            const sent: Failed = .{ .guest_id = which.guest_id, .texted = &found };
            const recorded = try record(conn, sent, try clock(io));
            return writeRecorded(send_run, &found, recorded);
        },
    }
}

/// A guest texted, by id, and the text that went to them.
const Failed = struct { guest_id: state.GuestId, texted: *const Text };

/// Records that the guest was texted, with their row locked, as `decideRecordSent` says.
fn record(conn: *pg.Conn, sent: Failed, now: Timestamp) anyerror!operator.RecordOutcome {
    const guest = try db.load.inviteGuest(conn, sent.guest_id, .change);
    const decision = operator.decideRecordSent(.{
        .guest = guest,
        .texted = sent.texted.phone,
    }, now);
    try db.apply.applyAll(conn, decision.slice(), &.{});
    return decision.outcome;
}

/// Says what the record came to, when it is more than the text being recorded.
fn writeRecorded(
    send_run: Run,
    texted: *const Text,
    recorded: operator.RecordOutcome,
) !Outcome {
    switch (recorded) {
        .recorded => return .sent,
        .recorded_phone_changed => {
            try send_run.context.out.print("Warning: {s}'s number changed while Messages had " ++
                "the text, which went to {s}; wedding reset-invite texts the new number.\n", .{
                texted.name,
                texted.phone.slice(),
            });
            return .sent;
        },
        .already_recorded => {
            try send_run.context.err.print("wedding send-invites: {s} may have been texted " ++
                "twice: another run recorded a text to them while Messages had this one\n", .{
                texted.name,
            });
            return .maybe_twice;
        },
        // A database client deleted the guest while Messages had the text: `decide` read them
        // without a lock, which the record takes. No run can text them again, so the run
        // stops as for a record that failed, and a run again texts only the rest.
        .not_found => {
            try send_run.context.err.print("wedding send-invites: texted {s} at {s} and could " ++
                "not record it: their row was deleted while Messages had the text; stopped. " ++
                "A run again texts the rest\n", .{ texted.name, texted.phone.slice() });
            return .not_recorded;
        },
    }
}

/// Tries the record again on a fresh connection, up to `limits.invite_record_attempts_max`
/// tries in all, the first being the one that failed with `first`. The first retry goes at
/// once, since until the text is recorded another run could text the guest again; only the
/// later ones wait.
fn recordAgain(send_run: Run, pause: Pause, failed: Failed, first: anyerror) !Outcome {
    var last = first;
    for (1..limits.invite_record_attempts_max) |attempt| {
        if (attempt > 1) try pause(send_run.context.io, .before_record_retry);
        if (reconnect(send_run)) {
            const conn = &send_run.session.conn;
            // A clock refused here is a failed try, so the run still says the guest was
            // texted and not recorded.
            const now = clock(send_run.context.io) catch |err| {
                last = err;
                continue;
            };
            if (db.connect.transaction(conn, record, .{ conn, failed, now })) |recorded| {
                return writeRecorded(send_run, failed.texted, recorded);
            } else |err| last = err;
        } else |err| last = err;
    }
    // Standard output may be closed, so this line is written without flushing it first.
    try send_run.context.err.print("wedding send-invites: texted {s} at {s} and could not " ++
        "record it ({t}, {d} tries); stopped. A run again would text them again: see " ++
        "Sending the invitations in design.md\n", .{
        failed.texted.name,
        failed.texted.phone.slice(),
        last,
        limits.invite_record_attempts_max,
    });
    return .not_recorded;
}

/// Replaces the run's connection with a fresh one, saying nothing when it cannot.
fn reconnect(send_run: Run) !void {
    var discarded: std.Io.Writer.Discarding = .init(&.{});
    var open_context = changes.openContext(send_run.context);
    open_context.err = &discarded.writer;
    var fresh: env.Session = undefined;
    const name = send_run.session.environment.name;
    if (!try env.open(open_context, name, &fresh)) return error.CannotReconnect;
    send_run.session.close();
    send_run.session.* = fresh;
}

/// The clock, read again for each guest, refused as the first reading is when it is not usable.
fn clock(io: std.Io) !Timestamp {
    return core.time.clock(.fromMicroseconds(std.Io.Timestamp.now(io, .real).toMicroseconds()));
}

/// The sender `wedding` passes: Messages on this Mac, through `osascript`.
pub const messages: Sender = .{ .context = undefined, .send = sendWithMessages };

/// Unverified: nobody has run this script. It sends through the iMessage service, so it may
/// reach only phones with iMessage. Apple developer forum threads 666623 and 667705 report
/// that such a send to a number without iMessage is not delivered and raises no error, so the
/// guest would be recorded as texted. Before any real send, a test round must include a phone
/// without iMessage, as design.md's "Sending the invitations" says; if that phone gets
/// nothing, the fix is here, in the service the script picks (`service type = SMS`).
///
/// The phone number and the text are arguments to the script, never part of it, so nothing in
/// them runs.
fn sendWithMessages(_: *anyopaque, io: std.Io, message: Message) !void {
    const script =
        \\on run argv
        \\  tell application "Messages"
        \\    set target to first service whose service type = iMessage
        \\    send (item 2 of argv) to participant (item 1 of argv) of target
        \\  end tell
        \\end run
    ;
    var child = try std.process.spawn(io, .{
        .argv = &.{ "osascript", "-e", script, message.phone, message.text },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .inherit,
    });
    const term = try child.wait(io);
    if (!term.success()) return error.MessagesFailed;
}

/// The pause `wedding` passes.
pub fn sleep(io: std.Io, wait: Wait) !void {
    const seconds: i64 = switch (wait) {
        .between_texts => limits.invite_pause_seconds,
        .before_record_retry => limits.invite_record_retry_seconds,
    };
    try io.sleep(.fromSeconds(seconds), .awake);
}

fn guests(count: usize) []const u8 {
    return if (count == 1) "guest" else "guests";
}
