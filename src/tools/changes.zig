//! The commands that change data: `wedding round`, `move-party`, `unlink-email`,
//! `reset-invite`, `set-rsvp` and `plus-one`, and how every change, the import's included, is
//! run.
//!
//! Each change works out its actions, prints them and stops. Its loaders take `.read` inside a
//! read-only transaction, so a dry run writes nothing and waits for no lock. With `--apply` it
//! loads with `.change` inside one transaction, in the lock order design.md gives, prints the
//! actions it decided, applies those same actions, and prints the rows each changed. For an
//! environment that `confirms_apply`, it first prints the dry run and waits for the operator
//! to type the environment's name; when the actions it then decides are not the ones they
//! confirmed, because the data changed meanwhile, it applies nothing.
//!
//! A command holds no rule. A name that matches nothing is a refusal printed in one line.

const std = @import("std");
const assert = std.debug.assert;
const pg = @import("pg");
const core = @import("core");
const db = @import("db");
const env = @import("env.zig");

const limits = core.limits;
const state = core.state;
const operator = core.operator;
const Action = core.actions.Action;
const Timestamp = core.time.Timestamp;
const Named = env.Named;

/// Names for the ids a change's actions hold, so a person can read them.
pub const Names = struct {
    guests: []const Named = &.{},
    parties: []const Named = &.{},
    rounds: []const Named = &.{},

    fn find(named: []const Named, id: i64) ?[]const u8 {
        for (named) |each| if (each.id == id) return each.name;
        return null;
    }

    fn guest(names: *const Names, id: state.GuestId) Ref {
        return .of("guest", @backingInt(id), names.guests);
    }

    fn party(names: *const Names, id: state.PartyId) Ref {
        return .of("party", @backingInt(id), names.parties);
    }

    fn round(names: *const Names, id: state.RoundId) Ref {
        return .of("round", @backingInt(id), names.rounds);
    }
};

/// A row named by id, and by name when the change knows it: `Ana Rivera (guest 3)`.
const Ref = struct {
    kind: []const u8,
    id: i64,
    name: ?[]const u8,

    fn of(kind: []const u8, id: i64, named: []const Named) Ref {
        return .{ .kind = kind, .id = id, .name = Names.find(named, id) };
    }

    pub fn format(ref: Ref, w: *std.Io.Writer) std.Io.Writer.Error!void {
        if (ref.name) |name| return w.print("{s} ({s} {d})", .{ name, ref.kind, ref.id });
        try w.print("{s} {d}", .{ ref.kind, ref.id });
    }
};

/// An instant in the event's zone, or what its absence means.
const When = struct {
    at: ?Timestamp,
    absent: []const u8,

    pub fn format(when: When, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const at = when.at orelse return w.writeAll(when.absent);
        try core.time.writeEventTime(w, at);
    }
};

/// Writes one action as a line a person reads, without its line break.
pub fn writeAction(w: *std.Io.Writer, action: *const Action, names: *const Names) !void {
    switch (action.*) {
        .create_round => |p| try w.print("create round {s}, not opened", .{p.name}),
        .set_round_dates => |p| try w.print("set {f} to open {f} and close {f}", .{
            names.round(p.round),
            When{ .at = p.opens_at, .absent = "never" },
            When{ .at = p.rsvp_closes_at, .absent = "never (no RSVP-by date)" },
        }),
        .create_party => |p| try w.print("create party {s} in {s}, {d} plus-ones allowed", .{
            p.label,
            p.round_name,
            p.max_plus_ones,
        }),
        .set_party_round => |p| try w.print("move {f} to {s}", .{
            names.party(p.party),
            p.round_name,
        }),
        .set_party_max_plus_ones => |p| try w.print("allow {f} {d} plus-ones", .{
            names.party(p.party),
            p.max_plus_ones,
        }),
        .create_guest => |p| try w.print("create guest {s} in {s}, invited by the {t}, {s}{s}", .{
            p.name,
            p.party_label,
            p.invited_by,
            if (p.phone) |*phone| phone.slice() else "no phone",
            if (p.invite_token != null) ", with a new invite link" else ", no invite link",
        }),
        .set_guest_name => |p| try w.print("spell {f} as {s}", .{ names.guest(p.guest), p.name }),
        .set_guest_phone => |p| try w.print("set {f}'s phone to {s}", .{
            names.guest(p.guest),
            if (p.phone) |*phone| phone.slice() else "none",
        }),
        .set_guest_inviter => |p| try w.print("make {f} the {t}'s guest", .{
            names.guest(p.guest),
            p.invited_by,
        }),
        .set_invite_token => |p| try w.print("give {f} a new invite link", .{names.guest(p.guest)}),
        .set_email,
        .clear_email,
        .verify_email,
        .create_session,
        .revoke_unverified_sessions,
        .revoke_sessions,
        .revoke_session,
        .mark_session_seen,
        .create_login_code,
        .record_code_attempt,
        .consume_login_code,
        .end_login_codes,
        .queue_email,
        .set_answer,
        .set_party_message,
        .mark_party_answered,
        .add_plus_one,
        .update_plus_one,
        .remove_plus_one,
        .mark_invite_sent,
        .clear_invite_sent,
        => try writeGuestAction(w, action, names),
        .claim_email,
        .mark_email_sent,
        .record_email_failure,
        .set_aside_email,
        .record_provider_failure,
        .retry_email,
        => try writeOutboxAction(w, action),
    }
}

/// `writeAction` for the outbox's actions.
fn writeOutboxAction(w: *std.Io.Writer, action: *const Action) !void {
    switch (action.*) {
        .retry_email => |p| try w.print("queue email {d} again: 0 attempts, its last error " ++
            "cleared", .{@backingInt(p.email)}),
        // The outbox worker's, which no command takes.
        inline .claim_email,
        .mark_email_sent,
        .record_email_failure,
        .set_aside_email,
        .record_provider_failure,
        => |p| try w.print("{t} for email {d}", .{ action.*, @backingInt(p.email) }),
        // `writeAction` and `writeGuestAction` write the rest.
        .set_email,
        .clear_email,
        .verify_email,
        .create_session,
        .revoke_unverified_sessions,
        .revoke_sessions,
        .revoke_session,
        .mark_session_seen,
        .create_login_code,
        .record_code_attempt,
        .consume_login_code,
        .end_login_codes,
        .queue_email,
        .set_answer,
        .set_party_message,
        .mark_party_answered,
        .add_plus_one,
        .update_plus_one,
        .remove_plus_one,
        .create_round,
        .set_round_dates,
        .create_party,
        .set_party_round,
        .set_party_max_plus_ones,
        .create_guest,
        .set_guest_name,
        .set_guest_phone,
        .set_guest_inviter,
        .set_invite_token,
        .mark_invite_sent,
        .clear_invite_sent,
        => unreachable,
    }
}

/// `writeAction` for the actions a guest's own requests and the party commands take.
fn writeGuestAction(w: *std.Io.Writer, action: *const Action, names: *const Names) !void {
    switch (action.*) {
        .set_email => |p| try w.print("set {f}'s email to {s}", .{
            names.guest(p.guest),
            p.email.slice(),
        }),
        .clear_email => |p| try w.print("remove {f}'s email and its " ++
            "confirmation", .{names.guest(p.guest)}),
        .verify_email => |p| try w.print("confirm {f}'s email", .{names.guest(p.guest)}),
        .create_session => |p| try w.print("sign {f} in", .{names.guest(p.guest)}),
        .revoke_unverified_sessions => |p| try w.print("sign {f} out where no code was entered", .{
            names.guest(p.guest),
        }),
        .revoke_sessions => |p| try w.print("sign {f} out everywhere", .{names.guest(p.guest)}),
        .revoke_session => |p| try w.print("end session {d}", .{@backingInt(p.session)}),
        .mark_session_seen => |p| try w.print("mark session {d} seen", .{@backingInt(p.session)}),
        .create_login_code => |p| try w.print("send {f} a code", .{names.guest(p.guest)}),
        .record_code_attempt => |p| try w.print("count a wrong guess at code {d}", .{
            @backingInt(p.code),
        }),
        .consume_login_code => |p| try w.print("use code {d}", .{@backingInt(p.code)}),
        .end_login_codes => |p| try w.print("end {f}'s codes", .{names.guest(p.guest)}),
        .queue_email => |p| try w.print("queue a {t} email to {s}", .{ p.kind, p.to.slice() }),
        .set_answer => |p| try w.print("set {f}'s answer to {t}, dietary need {t}", .{
            names.guest(p.guest),
            p.rsvp,
            p.dietary,
        }),
        .set_party_message => |p| try w.print("set {f}'s message", .{names.party(p.party)}),
        .mark_party_answered => |p| try w.print("stamp {f} as answered at {f}", .{
            names.party(p.party),
            When{ .at = p.at, .absent = "" },
        }),
        .add_plus_one => |p| try w.print("add plus-one {s} to {f}, dietary need {t}", .{
            p.name,
            names.party(p.party),
            p.dietary,
        }),
        .update_plus_one => |p| try w.print("change {f} to {s}, dietary need {t}", .{
            names.guest(p.guest),
            p.name,
            p.dietary,
        }),
        .remove_plus_one => |p| try w.print("remove plus-one {f}", .{names.guest(p.guest)}),
        .mark_invite_sent => |p| try w.print("record {f} as texted at {f}", .{
            names.guest(p.guest),
            When{ .at = p.at, .absent = "" },
        }),
        .clear_invite_sent => |p| try w.print("clear {f}'s texted time, so the next send " ++
            "texts them again", .{names.guest(p.guest)}),
        // `writeAction` writes the guest list's and the rounds' actions.
        .create_round,
        .set_round_dates,
        .create_party,
        .set_party_round,
        .set_party_max_plus_ones,
        .create_guest,
        .set_guest_name,
        .set_guest_phone,
        .set_guest_inviter,
        .set_invite_token,
        .claim_email,
        .mark_email_sent,
        .record_email_failure,
        .set_aside_email,
        .record_provider_failure,
        .retry_email,
        => unreachable,
    }
}

/// What a change decided: its actions, which point into the change, and names for their ids.
pub const Planned = struct {
    actions: []const Action,
    names: Names,
};

/// How one run of a change command goes.
pub const Run = struct {
    context: env.Context,
    session: *env.Session,
    apply: bool,
};

/// Runs `change`, which has `fn plan(*Change, *pg.Conn, db.load.Intent, *const env.Context)
/// anyerror!?Planned`: it loads with the intent, decides, writes what it found to `out` and
/// returns the actions, or writes a refusal to `err` and returns null. Returns whether the
/// command succeeded.
pub fn runChange(run: Run, change: anytype) !bool {
    const Runner = ChangeRunner(@TypeOf(change.*));
    const conn = &run.session.conn;
    if (!run.apply) {
        return (try db.connect.readTransaction(conn, Runner.dryRun, .{ run, change })) != null;
    }
    var confirmed: ?Digest = null;
    if (run.session.environment.confirms_apply) {
        const shown = try db.connect.readTransaction(conn, Runner.dryRun, .{ run, change }) orelse
            return false;
        if (!try env.confirmApply(run.session.environment, run.context.in, run.context.out)) {
            try run.context.err.writeAll("wedding: not applied; nothing changed\n");
            return false;
        }
        confirmed = shown;
    }
    const applied = try db.connect.transaction(conn, Runner.applyChange, .{
        run,
        change,
        confirmed,
    }) orelse return false;
    // Only now, after the commit, has anything changed.
    const out = run.context.out;
    if (applied.text.len == 0) {
        try out.writeAll("Nothing to change.\n");
        return true;
    }
    try out.print("Changed:\n{s}{d} {s} changed.\n", .{
        applied.text,
        applied.rows_count,
        if (applied.rows_count == 1) "row" else "rows",
    });
    return true;
}

/// What an apply did, for printing once it has committed: its actions with the rows each
/// changed, in `Buffers.action_text` and empty when it had none, and the rows in all.
const Applied = struct { text: []const u8, rows_count: u64 };

const Sha256 = std.crypto.hash.sha2.Sha256;
const Digest = [Sha256.digest_length]u8;

/// A plan as shown, and the digest of its lines and actions.
const Showing = struct { planned: Planned, text: []const u8, digest: Digest };

/// Writes through to `out` and hashes what it writes, so an apply the operator confirmed can
/// check it is the plan they were shown, warnings included. Flushing it flushes `out`, so a
/// refusal on standard error still follows the lines before it.
const Shown = struct {
    out: *std.Io.Writer,
    hasher: Sha256 = .init(.{}),
    writer: std.Io.Writer = .{ .buffer = &.{}, .vtable = &.{ .drain = drain, .flush = flush } },

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const shown: *Shown = @alignCast(@fieldParentPtr("writer", w));
        var written: usize = 0;
        for (data[0 .. data.len - 1]) |slice| {
            try shown.out.writeAll(slice);
            shown.hasher.update(slice);
            written += slice.len;
        }
        const pattern = data[data.len - 1];
        for (0..splat) |_| {
            try shown.out.writeAll(pattern);
            shown.hasher.update(pattern);
            written += pattern.len;
        }
        return written;
    }

    fn flush(w: *std.Io.Writer) std.Io.Writer.Error!void {
        const shown: *Shown = @alignCast(@fieldParentPtr("writer", w));
        try shown.out.flush();
    }
};

fn ChangeRunner(comptime Change: type) type {
    return struct {
        /// Returns the digest of the plan as shown, or null for a refusal.
        fn dryRun(run: Run, change: *Change) anyerror!?Digest {
            // A plan reads some rows twice, such as a party by its label and then by its id,
            // and a dry run locks none of them, so it reads them all in one snapshot: a row a
            // database client changes or deletes meanwhile is read as it was, as a lock holds
            // it for `--apply`.
            _ = try run.session.conn.exec("set transaction isolation level repeatable read", .{});
            const shown = try show(run, change, .read) orelse return null;
            const out = run.context.out;
            if (shown.planned.actions.len == 0) {
                try out.writeAll("Nothing to change.\n");
                return shown.digest;
            }
            try out.print("Would change:\n{s}", .{shown.text});
            try out.writeAll("Dry run: nothing was written. Run again with --apply to apply.\n");
            return shown.digest;
        }

        /// Plans the change, its lines written to `out` and hashed with its actions' text.
        fn show(run: Run, change: *Change, intent: db.load.Intent) !?Showing {
            var shown: Shown = .{ .out = run.context.out };
            var context = run.context;
            context.out = &shown.writer;
            const planned = try change.plan(&run.session.conn, intent, &context) orelse
                return null;
            const text = try writeActions(context.buffers.action_text, planned, null);
            shown.hasher.update(text);
            return .{ .planned = planned, .text = text, .digest = shown.hasher.finalResult() };
        }

        /// Applies the change and returns what it applied, for `runChange` to print after the
        /// commit, or null for a refusal.
        fn applyChange(run: Run, change: *Change, confirmed: ?Digest) anyerror!?Applied {
            const context = &run.context;
            const conn = &run.session.conn;
            const shown = try show(run, change, .change) orelse return null;
            const planned = shown.planned;
            const buffers = context.buffers;
            if (confirmed) |expected| if (!std.mem.eql(u8, &expected, &shown.digest)) {
                try context.err.writeAll("wedding: the data changed after the dry run you " ++
                    "confirmed; nothing applied. Run it again to see what it would do now.\n");
                return null;
            };
            if (planned.actions.len == 0) return .{ .text = "", .rows_count = 0 };
            const changed = buffers.changed[0..planned.actions.len];
            try db.apply.applyCounting(conn, planned.actions, &.{}, changed);
            const applied = try writeActions(buffers.action_text, planned, changed);
            var rows_count: u64 = 0;
            for (changed) |rows| rows_count += rows;
            return .{ .text = applied, .rows_count = rows_count };
        }
    };
}

/// Writes each action on a line of its own into `buffer`, with the rows it changed when
/// `changed` is given.
fn writeActions(buffer: []u8, planned: Planned, changed: ?[]const u32) ![]const u8 {
    assert(planned.actions.len <= limits.import_actions_max);
    var w: std.Io.Writer = .fixed(buffer);
    for (planned.actions, 0..) |*action, index| {
        const start = w.end;
        try w.writeAll("  - ");
        try writeAction(&w, action, &planned.names);
        if (changed) |counts| try w.print(" ({d} {s})", .{
            counts[index],
            if (counts[index] == 1) "row" else "rows",
        });
        try w.writeByte('\n');
        assert(w.end - start <= limits.action_line_bytes_max);
    }
    return w.buffered();
}

// `wedding round`.

pub const round_spec: env.Spec = .{
    .command = "round",
    .usage = "<env> <name> [--open <YYYY-MM-DD>] [--rsvp-by <YYYY-MM-DD>] [--apply]",
    .positional_count = 1,
    .flags = &.{"--apply"},
    .options = &.{ "--open", "--rsvp-by" },
};

pub const RoundChange = struct {
    name: []const u8,
    input: operator.RoundInput,
    decision: operator.RoundDecision = undefined,
    named: [1]Named = undefined,

    pub fn plan(
        change: *RoundChange,
        conn: *pg.Conn,
        intent: db.load.Intent,
        context: *const env.Context,
    ) !?Planned {
        const found = try db.load.roundState(conn, change.name, intent);
        change.decision = operator.decideRoundDates(found, change.input);
        switch (change.decision.outcome) {
            .not_found => {
                try refuseUnknown(conn, context.err, .{
                    .command = "round",
                    .kind = .round,
                    .typed = change.name,
                });
                return null;
            },
            .closes_before_opening => return refuse(
                context,
                "wedding round: the RSVP-by date would come before {s} opens",
                .{change.name},
            ),
            .saved, .unchanged => {},
        }
        const found_round = found.?;
        try context.out.print("{s} now: opens {f}, RSVP by {f}.\n", .{
            change.name,
            When{ .at = found_round.round.opens_at, .absent = "not set" },
            When{ .at = found_round.round.rsvp_closes_at, .absent = "not set" },
        });
        try writeRoundEffect(conn, context, .{ .change = change, .before = found_round });
        change.named = .{.{ .id = @backingInt(found_round.id), .name = change.name }};
        return .{ .actions = change.decision.slice(), .names = .{ .rounds = &change.named } };
    }
};

/// Warns of what the new dates do to the round's guests now, as `roundDatesEffect` says. It
/// does not refuse.
fn writeRoundEffect(
    conn: *pg.Conn,
    context: *const env.Context,
    round_change: struct { change: *const RoundChange, before: operator.RoundState },
) !void {
    const before = round_change.before.round;
    const after: state.Round = switch (round_change.change.decision.outcome) {
        .saved => after: {
            const dates = round_change.change.decision.slice()[0].set_round_dates;
            break :after .{ .opens_at = dates.opens_at, .rsvp_closes_at = dates.rsvp_closes_at };
        },
        .unchanged => before,
        .not_found, .closes_before_opening => unreachable,
    };
    const effect = operator.roundDatesEffect(.{ .before = before, .after = after }, context.now);
    if (!effect.any()) return;
    const parties_count = try db.reports.roundPartiesCount(conn, round_change.before.id);
    const name = round_change.change.name;
    const parties = if (parties_count == 1) "party" else "parties";
    if (effect.links_stop) |was| try context.out.print("Warning: these dates make {s}, {t} " ++
        "now, not open until {f}: the links of its {d} {s} stop working until then.\n", .{
        name,
        was,
        When{ .at = after.opens_at, .absent = "it is opened again" },
        parties_count,
        parties,
    });
    if (effect.closes_now) try context.out.print("Warning: these dates close {s} now: its {d} " ++
        "{s} can no longer answer.\n", .{ name, parties_count, parties });
}

/// `wedding round <env> <name> [--open <date>] [--rsvp-by <date>] [--apply]`.
pub fn round(context: env.Context, args: []const []const u8) !bool {
    const parsed = try env.parseArgs(round_spec, args, context.err) orelse return false;
    const err = context.err;
    const name = try env.parseLabel(.{
        .command = "round",
        .what = "round's name",
        .text = parsed.positional[0],
    }, err) orelse
        return false;
    var input: operator.RoundInput = .{ .opens_at = null, .rsvp_closes_at = null };
    if (parsed.options[0]) |text| {
        const date = try parseDate(context, text) orelse return false;
        input.opens_at = operator.opensAt(date);
    }
    if (parsed.options[1]) |text| {
        const date = try parseDate(context, text) orelse return false;
        input.rsvp_closes_at = operator.rsvpClosesAt(date);
    }
    var change: RoundChange = .{ .name = name, .input = input };
    return runOnSession(context, parsed, &change);
}

fn parseDate(context: env.Context, text: []const u8) !?core.time.Date {
    return core.time.parseDate(text) orelse {
        try context.err.print("wedding round: {s} is not a date as YYYY-MM-DD, " ++
            "from {d} to {d}\n", .{
            text,
            limits.year_min,
            limits.year_max,
        });
        return null;
    };
}

/// Opens the environment the arguments name, and runs `change` on it.
pub fn runOnSession(context: env.Context, parsed: env.Args, change: anytype) !bool {
    var session: env.Session = undefined;
    if (!try env.open(openContext(context), parsed.environment, &session)) return false;
    defer session.close();
    const run: Run = .{ .context = context, .session = &session, .apply = parsed.flags[0] };
    return runChange(run, change);
}

pub fn openContext(context: env.Context) env.OpenContext {
    return .{
        .io = context.io,
        .gpa = context.gpa,
        .environ_map = context.environ_map,
        .err = context.err,
        .failure = &context.buffers.failure,
        .buffers = context.buffers,
        .prod = context.prod,
    };
}

/// Writes `message`, which starts `wedding <command>: `, to `err`, and returns null, the plan
/// of a refusal.
pub fn refuse(context: *const env.Context, comptime message: []const u8, args: anytype) !?Planned {
    // So the lines the change printed before it refused come first.
    try context.out.flush();
    try context.err.print(message ++ "\n", args);
    return null;
}

/// A party label or round name that matched nothing, and the command it was typed for.
pub const Unknown = struct {
    command: []const u8,
    kind: db.reports.LabelKind,
    typed: []const u8,
};

/// Writes the refusal for a party label or round name that matched nothing, with the ones that
/// match it ignoring case, by `operator.spellsAlike`, so the operator sees how to spell it.
pub fn refuseUnknown(conn: *pg.Conn, err: *std.Io.Writer, unknown: Unknown) !void {
    const typed = unknown.typed;
    // Read once before printing, so a stored label core refuses stops it before half a line.
    {
        var checked = try db.reports.labels(conn, unknown.kind);
        defer checked.deinit();
        while (try checked.next()) |_| {}
    }
    try err.print("wedding {s}: no {s} {s}", .{ unknown.command, switch (unknown.kind) {
        .party => "party is labelled",
        .round => "round is named",
    }, typed });
    var rows = try db.reports.labels(conn, unknown.kind);
    defer rows.deinit();
    var alike_count: usize = 0;
    while (try rows.next()) |label| {
        if (!operator.spellsAlike(typed, label)) continue;
        const lead = if (alike_count == 0) "; labels are exact: did you mean " else " or ";
        try err.print("{s}{s}", .{ lead, label });
        alike_count += 1;
    }
    try err.writeAll(if (alike_count > 0) "?\n" else "\n");
}

// `wedding move-party`.

pub const move_party_spec: env.Spec = .{
    .command = "move-party",
    .usage = "<env> <party> <round> [--apply]",
    .positional_count = 2,
    .flags = &.{"--apply"},
};

pub const MovePartyChange = struct {
    label: []const u8,
    round_name: []const u8,
    decision: operator.MoveDecision = undefined,
    named: [1]Named = undefined,

    pub fn plan(
        change: *MovePartyChange,
        conn: *pg.Conn,
        intent: db.load.Intent,
        context: *const env.Context,
    ) !?Planned {
        const party = try db.load.movingParty(conn, context.scratch, change.label, intent);
        // The round is not locked, and a database client may rename it meanwhile. The update
        // finds it by name again: when no round has the name by then, `parties.round_id`'s
        // `not null` refuses the statement, and the command stops with the database's line
        // and changes nothing. When the rename comes after the update found it, the party
        // is in that round, and the line says the name the operator gave.
        const exists = try db.reports.roundExists(conn, change.round_name);
        change.decision = operator.decideMoveParty(.{
            .party = party,
            .round_name = if (exists) change.round_name else null,
        });
        const command = "move-party";
        switch (change.decision.outcome) {
            .party_not_found => {
                try refuseUnknown(conn, context.err, .{
                    .command = command,
                    .kind = .party,
                    .typed = change.label,
                });
                return null;
            },
            .round_not_found => {
                try refuseUnknown(conn, context.err, .{
                    .command = command,
                    .kind = .round,
                    .typed = change.round_name,
                });
                return null;
            },
            .moved, .unchanged => {},
        }
        const found = party.?;
        try context.out.print("{s} is in {s}.\n", .{ change.label, found.round_name });
        change.named = .{.{ .id = @backingInt(found.id), .name = change.label }};
        return .{ .actions = change.decision.slice(), .names = .{ .parties = &change.named } };
    }
};

/// `wedding move-party <env> <party> <round> [--apply]`.
pub fn moveParty(context: env.Context, args: []const []const u8) !bool {
    const parsed = try env.parseArgs(move_party_spec, args, context.err) orelse return false;
    const err = context.err;
    const label = try env.parseLabel(.{
        .command = "move-party",
        .what = "party",
        .text = parsed.positional[0],
    }, err) orelse
        return false;
    const round_name = try env.parseLabel(.{
        .command = "move-party",
        .what = "round",
        .text = parsed.positional[1],
    }, err) orelse
        return false;
    var change: MovePartyChange = .{ .label = label, .round_name = round_name };
    return runOnSession(context, parsed, &change);
}

// `wedding unlink-email`.

pub const unlink_email_spec: env.Spec = .{
    .command = "unlink-email",
    .usage = "<env> <email> [--apply]",
    .positional_count = 1,
    .flags = &.{"--apply"},
};

pub const UnlinkEmailChange = struct {
    email: core.email_address.EmailAddress,
    decision: operator.UnlinkDecision = undefined,
    name_buffer: [limits.name_bytes_max]u8 = undefined,
    named: [1]Named = undefined,

    pub fn plan(
        change: *UnlinkEmailChange,
        conn: *pg.Conn,
        intent: db.load.Intent,
        context: *const env.Context,
    ) !?Planned {
        const guest = try db.load.emailGuest(conn, change.email, intent);
        change.decision = operator.decideUnlinkEmail(guest, context.now);
        switch (change.decision.outcome) {
            .not_found => return refuse(
                context,
                "wedding unlink-email: no guest has the email {s}",
                .{change.email.slice()},
            ),
            .unlinked => {},
        }
        const id = guest.?.id;
        // The guest is still there: `emailGuest` locked their row for `--apply`, and a dry
        // run reads one snapshot (`dryRun`).
        const found = (try db.reports.recipient(conn, id, &change.name_buffer)).?;
        try checkMates(conn, id);
        try context.out.print("{s} has {s}.\n", .{ found.name, change.email.slice() });
        try writeMates(conn, id, found.name, context.out);
        change.named = .{.{ .id = @backingInt(id), .name = found.name }};
        return .{ .actions = change.decision.slice(), .names = .{ .guests = &change.named } };
    }
};

/// Reads what `writeMates` prints, so a stored row core refuses stops the command before it
/// prints any line of the plan.
fn checkMates(conn: *pg.Conn, guest_id: state.GuestId) !void {
    _ = try db.reports.firstSession(conn, guest_id);
    var rows = try db.reports.mateRows(conn, guest_id);
    defer rows.deinit();
    while (try rows.next()) |_| {}
}

/// Lists the party-mates of `guest_id`, `name`, whose email the operator should check after
/// the unlink, by `operator.unlinkFollowUp`.
fn writeMates(conn: *pg.Conn, guest_id: state.GuestId, name: []const u8, w: *std.Io.Writer) !void {
    const first_session_at = try db.reports.firstSession(conn, guest_id);
    var rows = try db.reports.mateRows(conn, guest_id);
    defer rows.deinit();
    var listed = false;
    while (try rows.next()) |row| {
        const status = operator.unlinkFollowUp(row.mate, first_session_at) orelse continue;
        if (!listed) try w.print("Check these emails in {s}'s party; {s} may have set them:\n", .{
            name,
            name,
        });
        listed = true;
        // `unlinkFollowUp` lists only a mate with an email, from this same row.
        try w.print("  - {s} <{s}>: ", .{ row.name, row.email.? });
        switch (status) {
            .unconfirmed => try w.writeAll("unconfirmed\n"),
            .confirmed_since_session => try w.print("confirmed {f}\n", .{
                When{ .at = row.mate.email_verified_at, .absent = "" },
            }),
        }
    }
    if (!listed) try w.print("No other email in {s}'s party needs checking.\n", .{name});
    try w.writeAll("Check the party's answers, plus-ones and message too, with wedding " ++
        "parties: a session this ends could have changed them.\n");
}

/// `wedding unlink-email <env> <email> [--apply]`.
pub fn unlinkEmail(context: env.Context, args: []const []const u8) !bool {
    const parsed = try env.parseArgs(unlink_email_spec, args, context.err) orelse return false;
    const email = switch (core.email_address.normalize(parsed.positional[0])) {
        .address => |address| address,
        .refused => {
            try context.err.print("wedding unlink-email: {s} is not an email address\n", .{
                parsed.positional[0],
            });
            return false;
        },
    };
    var change: UnlinkEmailChange = .{ .email = email };
    return runOnSession(context, parsed, &change);
}

// The commands about one listed guest or one party: `reset-invite`, `set-rsvp`, `plus-one`.

/// A party found by its label, its row and its guests' rows locked for `.change`, with names
/// for its id and its guests' ids.
const FoundParty = struct {
    party: state.Party,
    label: [1]Named,
    guests: [limits.party_guests_max]Named,

    fn names(found: *const FoundParty) Names {
        return .{ .parties = &found.label, .guests = found.guests[0..found.party.members.len] };
    }
};

/// The command, for its refusal, and the party's label.
const PartyAt = struct { command: []const u8, label: []const u8 };

/// Loads the party labelled `label`, or writes a refusal and returns false.
fn findParty(
    conn: *pg.Conn,
    intent: db.load.Intent,
    context: *const env.Context,
    found: *FoundParty,
    at: PartyAt,
) !bool {
    // Locks the party's row first, then `party` its guests', in the order every path takes.
    const moving = try db.load.movingParty(conn, context.scratch, at.label, intent) orelse {
        try refuseUnknown(conn, context.err, .{
            .command = at.command,
            .kind = .party,
            .typed = at.label,
        });
        return false;
    };
    // The party is still there: `movingParty` locked its row for `--apply`, and a dry run
    // reads one snapshot (`dryRun`).
    found.party = (try db.load.party(conn, context.scratch, moving.id, intent)).?;
    found.label = .{.{ .id = @backingInt(moving.id), .name = at.label }};
    for (found.party.members, found.guests[0..found.party.members.len]) |member, *named| {
        named.* = .{ .id = @backingInt(member.id), .name = member.name };
    }
    return true;
}

pub const reset_invite_spec: env.Spec = .{
    .command = "reset-invite",
    .usage = "<env> <party> <name> [--apply]",
    .positional_count = 2,
    .flags = &.{"--apply"},
};

pub const ResetInviteChange = struct {
    label: []const u8,
    name: []const u8,
    found: FoundParty = undefined,
    decision: operator.ResetDecision = undefined,

    pub fn plan(
        change: *ResetInviteChange,
        conn: *pg.Conn,
        intent: db.load.Intent,
        context: *const env.Context,
    ) !?Planned {
        const command = "reset-invite";
        const at: PartyAt = .{ .command = command, .label = change.label };
        if (!try findParty(conn, intent, context, &change.found, at)) return null;
        const member = change.found.party.listedNamed(change.name) orelse
            return refuse(context, "wedding " ++ command ++ ": " ++ "{s} lists nobody named {s}", .{
                change.label,
                change.name,
            });
        const guest = try db.load.operatorGuest(conn, member.id, intent);
        change.decision = operator.decideResetInvite(guest);
        switch (change.decision.outcome) {
            // The listed member `party` read is still there: it locked their row for
            // `--apply`, and a dry run reads one snapshot (`dryRun`).
            .not_found => unreachable,
            .unchanged => try context.out.print("{s} was never texted.\n", .{member.name}),
            .reset => try context.out.print("{s} was texted.\n", .{member.name}),
        }
        return .{ .actions = change.decision.slice(), .names = change.found.names() };
    }
};

/// `wedding reset-invite <env> <party> <name> [--apply]`.
pub fn resetInvite(context: env.Context, args: []const []const u8) !bool {
    const parsed = try env.parseArgs(reset_invite_spec, args, context.err) orelse return false;
    const label, const name = try partyAndName("reset-invite", parsed, context.err) orelse
        return false;
    var change: ResetInviteChange = .{ .label = label, .name = name };
    return runOnSession(context, parsed, &change);
}

fn partyAndName(
    command: []const u8,
    parsed: env.Args,
    err: *std.Io.Writer,
) !?struct { []const u8, []const u8 } {
    const label = try env.parseLabel(.{
        .command = command,
        .what = "party",
        .text = parsed.positional[0],
    }, err) orelse
        return null;
    const name = try env.parseLabel(.{
        .command = command,
        .what = "name",
        .text = parsed.positional[1],
    }, err) orelse
        return null;
    return .{ label, name };
}

pub const set_rsvp_spec: env.Spec = .{
    .command = "set-rsvp",
    .usage = "<env> <party> <name> <yes|no|pending> [--apply]",
    .positional_count = 3,
    .flags = &.{"--apply"},
};

pub const SetRsvpChange = struct {
    label: []const u8,
    name: []const u8,
    rsvp: state.Rsvp,
    found: FoundParty = undefined,
    decision: core.rsvp.OperatorDecision = undefined,

    pub fn plan(
        change: *SetRsvpChange,
        conn: *pg.Conn,
        intent: db.load.Intent,
        context: *const env.Context,
    ) !?Planned {
        const command = "set-rsvp";
        const at: PartyAt = .{ .command = command, .label = change.label };
        if (!try findParty(conn, intent, context, &change.found, at)) return null;
        const party = &change.found.party;
        const member = party.listedNamed(change.name) orelse
            return refuse(context, "wedding " ++ command ++ ": " ++ "{s} lists nobody named {s}", .{
                change.label,
                change.name,
            });
        const input: core.rsvp.OperatorInput = .{ .guest = member.id, .rsvp = change.rsvp };
        change.decision = core.rsvp.decideOperatorSet(party, input, context.now);
        switch (change.decision.outcome) {
            // `listedNamed` found a listed member.
            .unknown_member => unreachable,
            .saved, .unchanged => {},
        }
        try context.out.print("{s}'s answer is {t}.\n", .{ member.name, member.rsvp });
        return .{ .actions = change.decision.slice(), .names = change.found.names() };
    }
};

/// `wedding set-rsvp <env> <party> <name> <yes|no|pending> [--apply]`.
pub fn setRsvp(context: env.Context, args: []const []const u8) !bool {
    const parsed = try env.parseArgs(set_rsvp_spec, args, context.err) orelse return false;
    const label, const name = try partyAndName("set-rsvp", parsed, context.err) orelse
        return false;
    const rsvp = std.meta.stringToEnum(state.Rsvp, parsed.positional[2]) orelse {
        try context.err.writeAll("wedding set-rsvp: the answer must be yes, no or pending\n");
        return false;
    };
    var change: SetRsvpChange = .{ .label = label, .name = name, .rsvp = rsvp };
    return runOnSession(context, parsed, &change);
}

pub const plus_one_spec: env.Spec = .{
    .command = "plus-one",
    .usage = "<env> <party> <add|remove> <name> [--dietary <none|gluten_free|vegetarian>] " ++
        "[--apply]",
    .positional_count = 3,
    .flags = &.{"--apply"},
    .options = &.{"--dietary"},
};

pub const PlusOneChange = struct {
    label: []const u8,
    verb: enum { add, remove },
    name: []const u8,
    dietary: state.Dietary,
    found: FoundParty = undefined,
    decision: union { add: core.plus_ones.AddDecision, remove: core.plus_ones.RemoveDecision } =
        undefined,

    pub fn plan(
        change: *PlusOneChange,
        conn: *pg.Conn,
        intent: db.load.Intent,
        context: *const env.Context,
    ) !?Planned {
        const at: PartyAt = .{ .command = "plus-one", .label = change.label };
        if (!try findParty(conn, intent, context, &change.found, at)) return null;
        const party = &change.found.party;
        try context.out.print("{s} has {d} of {d} plus-ones allowed.\n", .{
            change.label,
            party.plusOnesCount(),
            party.max_plus_ones,
        });
        const actions = switch (change.verb) {
            .add => try change.planAdd(context) orelse return null,
            .remove => try change.planRemove(context) orelse return null,
        };
        return .{ .actions = actions, .names = change.found.names() };
    }

    fn planAdd(change: *PlusOneChange, context: *const env.Context) !?[]const Action {
        const form: core.forms.PlusOneForm = .{ .name = change.name, .dietary = change.dietary };
        const party = &change.found.party;
        const decision = core.plus_ones.decideAdd(party, &form, .operator, context.now);
        change.decision = .{ .add = decision };
        const command = "plus-one";
        switch (change.decision.add.outcome) {
            .added => return change.decision.add.slice(),
            .at_limit => _ = try refuse(context, "wedding " ++ command ++ ": {s} has every " ++
                "plus-one it is allowed; to allow another, raise plus_ones in the guest list " ++
                "and import it", .{change.label}),
            .name_taken => _ = try refuse(context, "wedding " ++ command ++ ": {s} already has " ++
                "someone named {s}", .{ change.label, change.name }),
            // The operator's changes ignore the round.
            .round_not_open, .round_closed => unreachable,
        }
        return null;
    }

    fn planRemove(change: *PlusOneChange, context: *const env.Context) !?[]const Action {
        const party = &change.found.party;
        const plus_one = core.plus_ones.findByName(party, change.name) orelse {
            _ = try refuse(context, "wedding plus-one: {s} has no plus-one named {s}", .{
                change.label,
                change.name,
            });
            return null;
        };
        const decision = core.plus_ones.decideRemove(party, plus_one, .operator, context.now);
        change.decision = .{ .remove = decision };
        switch (change.decision.remove.outcome) {
            .removed => return change.decision.remove.slice(),
            // `findByName` found the plus-one, and the operator's changes ignore the round.
            .not_found, .round_not_open, .round_closed => unreachable,
        }
    }
};

/// `wedding plus-one <env> <party> <add|remove> <name> [--dietary <need>] [--apply]`.
pub fn plusOne(context: env.Context, args: []const []const u8) !bool {
    const parsed = try env.parseArgs(plus_one_spec, args, context.err) orelse return false;
    const err = context.err;
    const label = try env.parseLabel(.{
        .command = "plus-one",
        .what = "party",
        .text = parsed.positional[0],
    }, err) orelse
        return false;
    const Verb = @FieldType(PlusOneChange, "verb");
    const verb = std.meta.stringToEnum(Verb, parsed.positional[1]) orelse {
        try err.writeAll("wedding plus-one: say add or remove\n");
        return false;
    };
    const name = try env.parseLabel(.{
        .command = "plus-one",
        .what = "name",
        .text = parsed.positional[2],
    }, err) orelse
        return false;
    var dietary: state.Dietary = .none;
    if (parsed.options[0]) |text| dietary = std.meta.stringToEnum(state.Dietary, text) orelse {
        try err.writeAll("wedding plus-one: the dietary need must be none, gluten_free or " ++
            "vegetarian\n");
        return false;
    };
    var change: PlusOneChange = .{ .label = label, .verb = verb, .name = name, .dietary = dietary };
    return runOnSession(context, parsed, &change);
}

// `wedding retry-email`.

pub const retry_email_spec: env.Spec = .{
    .command = "retry-email",
    .usage = "<env> <id>|failed [--apply]",
    .positional_count = 1,
    .flags = &.{"--apply"},
};

/// Queues outbox rows again by `outbox.decideRetry`: one by the id `wedding outbox` prints,
/// or, with `failed`, the oldest failed rows, those that `wedding outbox` calls `failed`.
pub const RetryEmailChange = struct {
    /// Null for every failed row.
    id: ?state.OutboxId,
    rows: [limits.outbox_retry_rows_max + 1]core.outbox.Row = undefined,
    actions: [limits.outbox_retry_rows_max]Action = undefined,

    pub fn plan(
        change: *RetryEmailChange,
        conn: *pg.Conn,
        intent: db.load.Intent,
        context: *const env.Context,
    ) !?Planned {
        // The apply waits for a worker's tick that is sending to record what came of it, as
        // long as the send's timeout, so it says why it is quiet.
        if (intent == .change) {
            try context.out.flush();
            try context.err.writeAll("wedding retry-email: waiting for the outbox worker to " ++
                "record any send in progress\n");
            try context.err.flush();
        }
        const id = change.id orelse return change.planFailed(conn, intent, context);
        const row = try db.load.retryRow(conn, id, intent);
        const decision = core.outbox.decideRetry(row, context.now);
        if (decision.outcome != .queued) {
            try context.out.flush();
            try context.err.print("wedding retry-email: #{d} ", .{@backingInt(id)});
            try writeNotQueued(context.err, decision.outcome);
            try context.err.writeByte('\n');
            return null;
        }
        try writeQueued(context, row.?);
        change.actions[0] = decision.slice()[0];
        return .{ .actions = change.actions[0..1], .names = .{} };
    }

    fn planFailed(
        change: *RetryEmailChange,
        conn: *pg.Conn,
        intent: db.load.Intent,
        context: *const env.Context,
    ) !?Planned {
        const rows = try db.load.failedRows(conn, &change.rows, context.now, intent);
        const taken = rows[0..@min(rows.len, limits.outbox_retry_rows_max)];
        var actions_count: usize = 0;
        for (taken) |row| {
            const decision = core.outbox.decideRetry(row, context.now);
            if (decision.outcome != .queued) {
                try context.out.print("#{d} {t}: not queued: ", .{ @backingInt(row.id), row.kind });
                try writeNotQueued(context.out, decision.outcome);
                try context.out.writeByte('\n');
                continue;
            }
            try writeQueued(context, row);
            change.actions[actions_count] = decision.slice()[0];
            actions_count += 1;
        }
        if (rows.len > taken.len) try context.out.print("More than {d} rows failed: this " ++
            "queues the oldest {d}. Run it again after --apply for the rest.\n", .{
            limits.outbox_retry_rows_max,
            limits.outbox_retry_rows_max,
        });
        return .{ .actions = change.actions[0..actions_count], .names = .{} };
    }
};

fn writeQueued(context: *const env.Context, row: core.outbox.Row) !void {
    try context.out.print("#{d} {t}, {t} after {d} attempts: queued again; the worker " ++
        "sends it within the daily caps.\n", .{
        @backingInt(row.id),
        row.kind,
        core.outbox.status(row, context.now),
        row.attempts,
    });
}

/// Why `decideRetry` did not queue a row, after the row's id.
fn writeNotQueued(w: *std.Io.Writer, outcome: core.outbox.RetryOutcome) !void {
    try w.writeAll(switch (outcome) {
        .queued => unreachable,
        .not_found => "is no email; wedding outbox lists each unsent one with its id",
        .sent => "was sent already",
        .expired => "is a login code past its 10 minutes, which the worker never sends; " ++
            "the guest asks for a new code",
        .address_not_held => "goes to an address no guest has now, so the worker would set " ++
            "it aside again",
        .still_queued => "has attempts left, and the worker sends it; wedding outbox shows " ++
            "how it stands",
    });
}

/// Whether `text` is one or more ASCII digits and nothing else.
fn isDigits(text: []const u8) bool {
    for (text) |byte| if (!std.ascii.isDigit(byte)) return false;
    return text.len > 0;
}

/// `wedding retry-email <env> <id>|failed [--apply]`.
pub fn retryEmail(context: env.Context, args: []const []const u8) !bool {
    const parsed = try env.parseArgs(retry_email_spec, args, context.err) orelse return false;
    const word = parsed.positional[0];
    var change: RetryEmailChange = .{ .id = null };
    if (!std.mem.eql(u8, word, "failed")) {
        const digits = if (std.mem.startsWith(u8, word, "#")) word[1..] else word;
        // Digits alone: `parseInt` also takes a sign and underscores, as in `+3` or `1_2`.
        const number = if (isDigits(digits)) std.fmt.parseInt(i64, digits, 10) catch 0 else 0;
        if (number < 1) {
            try context.err.print("wedding retry-email: {s} is not an email's id, such as 12 " ++
                "or #12 as wedding outbox prints it, or failed\n", .{word});
            return false;
        }
        change.id = @fromBackingInt(number);
    }
    return runOnSession(context, parsed, &change);
}
