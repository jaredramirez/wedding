//! Operator changes that no guest can make: a round's dates, a party's round, unlinking an
//! email and resetting an invite. `rsvp.zig` and `plus_ones.zig` hold the operator's changes
//! to a party's answers, and `import_plan.zig` the import.
//!
//! A date typed into a command is a day in the event's zone. `--open` means the start of that
//! day, and `--rsvp-by` the end of it.

const std = @import("std");
const assert = std.debug.assert;
const actions = @import("actions.zig");
const limits = @import("limits.zig");
const state = @import("state.zig");
const time = @import("time.zig");
const phone = @import("phone.zig");

const Timestamp = time.Timestamp;

/// When a round opened with `--open <date>` opens: the start of that day.
pub fn opensAt(date: time.Date) Timestamp {
    return time.startOfEventDay(date);
}

/// When a round with `--rsvp-by <date>` closes: the end of that day.
pub fn rsvpClosesAt(date: time.Date) Timestamp {
    return time.endOfEventDay(date);
}

pub const RoundState = struct {
    id: state.RoundId,
    round: state.Round,
};

/// The dates given; a null date keeps the round's.
pub const RoundInput = struct {
    opens_at: ?Timestamp,
    rsvp_closes_at: ?Timestamp,
};

pub const RoundOutcome = enum {
    saved,
    unchanged,
    not_found,
    /// The RSVP-by date would come before the round opens.
    closes_before_opening,

    pub fn isRefusal(outcome: RoundOutcome) bool {
        return outcome == .not_found or outcome == .closes_before_opening;
    }
};

pub const RoundDecision = actions.Decision(RoundOutcome);

/// `wedding round <name> [--open <date>] [--rsvp-by <date>]`.
pub fn decideRoundDates(round: ?RoundState, input: RoundInput) RoundDecision {
    const found = round orelse return .refuse(.not_found);
    const opens_at = input.opens_at orelse found.round.opens_at;
    const closes_at = input.rsvp_closes_at orelse found.round.rsvp_closes_at;
    if (opens_at != null and closes_at != null) {
        if (closes_at.?.before(opens_at.?)) return .refuse(.closes_before_opening);
    }
    if (opens_at == found.round.opens_at and closes_at == found.round.rsvp_closes_at) {
        return .{ .outcome = .unchanged };
    }
    var decision: RoundDecision = .{ .outcome = .saved };
    decision.add(.{ .set_round_dates = .{
        .round = found.id,
        .opens_at = opens_at,
        .rsvp_closes_at = closes_at,
    } });
    return decision;
}

pub const MovingParty = struct {
    id: state.PartyId,
    round_name: []const u8,
};

pub const MoveInput = struct {
    party: ?MovingParty,
    /// The round's name, when a round by that name exists.
    round_name: ?[]const u8,
};

pub const MoveOutcome = enum {
    moved,
    unchanged,
    party_not_found,
    round_not_found,

    pub fn isRefusal(outcome: MoveOutcome) bool {
        return outcome == .party_not_found or outcome == .round_not_found;
    }
};

pub const MoveDecision = actions.Decision(MoveOutcome);

/// `wedding move-party <party> <round>`.
pub fn decideMoveParty(input: MoveInput) MoveDecision {
    const party = input.party orelse return .refuse(.party_not_found);
    const round_name = input.round_name orelse return .refuse(.round_not_found);
    assert(round_name.len > 0 and round_name.len <= limits.label_bytes_max);
    if (std.mem.eql(u8, party.round_name, round_name)) return .{ .outcome = .unchanged };
    var decision: MoveDecision = .{ .outcome = .moved };
    decision.add(.{ .set_party_round = .{ .party = party.id, .round_name = round_name } });
    return decision;
}

pub const GuestState = struct {
    id: state.GuestId,
    has_email: bool,
    invite_sent: bool,
};

pub const UnlinkOutcome = enum {
    unlinked,
    /// No guest has the email.
    not_found,

    pub fn isRefusal(outcome: UnlinkOutcome) bool {
        return outcome == .not_found;
    }
};

pub const UnlinkDecision = actions.Decision(UnlinkOutcome);

/// `wedding unlink-email <email>`: removes the guest's email, clears its verification, revokes
/// their sessions and ends their codes, so the right person can use the link. `guest` is the
/// guest who has the email, found by it.
pub fn decideUnlinkEmail(guest: ?GuestState, now: Timestamp) UnlinkDecision {
    const found = guest orelse return .refuse(.not_found);
    assert(found.has_email);
    var decision: UnlinkDecision = .{ .outcome = .unlinked };
    decision.add(.{ .clear_email = .{ .guest = found.id } });
    decision.add(.{ .revoke_sessions = .{ .guest = found.id, .at = now } });
    decision.add(.{ .end_login_codes = .{ .guest = found.id, .at = now } });
    return decision;
}

/// Another listed member of the unlinked guest's party, for the list `wedding unlink-email`
/// prints after it.
pub const PartyMate = struct {
    has_email: bool,
    /// Set once a code was accepted for the member's email.
    email_verified_at: ?Timestamp,
};

/// Why `wedding unlink-email` lists a party-mate.
pub const MateStatus = enum {
    /// Any member signed in with a code may still change it, and its own guest from their link.
    unconfirmed,
    /// Confirmed since the unlinked guest's first session, so that session may have set it.
    confirmed_since_session,
};

/// Whether `wedding unlink-email` lists `mate` for the operator to check, and why. A session a
/// code was accepted for may set a party-mate's unconfirmed email, so a guest being unlinked
/// who confirmed a mailbox of theirs with a code may have put an address of theirs on a member
/// and confirmed that with a code sent there too. The list does not narrow itself to guests
/// who had such a session: it errs toward listing an email the owner then checks.
/// Every unconfirmed email is listed, and every one confirmed at or after
/// `first_session_at`, the unlinked guest's first session, or none when they had none. An
/// email confirmed before that session could not have been set by it.
pub fn unlinkFollowUp(mate: PartyMate, first_session_at: ?Timestamp) ?MateStatus {
    if (mate.email_verified_at != null) assert(mate.has_email);
    if (!mate.has_email) return null;
    const verified_at = mate.email_verified_at orelse return .unconfirmed;
    const since = first_session_at orelse return null;
    if (verified_at.before(since)) return null;
    return .confirmed_since_session;
}

test "an unlink lists unconfirmed emails and those confirmed since the guest's first session" {
    const session_at = opens.plus(std.time.us_per_hour);
    const unconfirmed: PartyMate = .{ .has_email = true, .email_verified_at = null };
    try std.testing.expectEqual(.unconfirmed, unlinkFollowUp(unconfirmed, session_at).?);
    try std.testing.expectEqual(.unconfirmed, unlinkFollowUp(unconfirmed, null).?);
    const no_email: PartyMate = .{ .has_email = false, .email_verified_at = null };
    try std.testing.expectEqual(null, unlinkFollowUp(no_email, session_at));
    // Confirmed at the session's instant is listed; a microsecond before it is not.
    const at_session: PartyMate = .{ .has_email = true, .email_verified_at = session_at };
    const listed = unlinkFollowUp(at_session, session_at).?;
    try std.testing.expectEqual(.confirmed_since_session, listed);
    const before: PartyMate = .{ .has_email = true, .email_verified_at = session_at.plus(-1) };
    try std.testing.expectEqual(null, unlinkFollowUp(before, session_at));
    // A guest who never had a session set nobody's email.
    try std.testing.expectEqual(null, unlinkFollowUp(at_session, null));
}

/// Whether a refusal lists `label`, a party's label or a round's name, for `typed`, which
/// matched none exactly. Labels and names are matched exactly, as the import matches them,
/// since two parties may differ only in case. A refusal names those that match ignoring
/// ASCII case, so the operator sees the exact spelling to type.
pub fn spellsAlike(typed: []const u8, label: []const u8) bool {
    return !std.mem.eql(u8, typed, label) and state.namesMatch(typed, label);
}

test "a refusal suggests the labels that differ from the one typed only in ASCII case" {
    try std.testing.expect(spellsAlike("rivera household", "Rivera household"));
    try std.testing.expect(spellsAlike("ROUND 2", "Round 2"));
    // The label typed is not suggested back, and nor is a different word or spacing.
    try std.testing.expect(!spellsAlike("Round 2", "Round 2"));
    try std.testing.expect(!spellsAlike("Round 2", "Round 3"));
    try std.testing.expect(!spellsAlike("Round  2", "Round 2"));
    try std.testing.expect(!spellsAlike("Rivera", "Rivera household"));
}

/// A listed guest, for `wedding unclaimed`.
pub const UnclaimedGuest = struct {
    round: state.Round,
    invited_by: state.Inviter,
    has_phone: bool,
    invite_sent: bool,
    has_email: bool,
};

/// Whether `wedding unclaimed` lists `guest` for a nudge: in a round that is open now, texted,
/// with a phone to nudge, and with no invitation set up, which is no email; with
/// `--invited-by`, only that inviter's guests.
pub fn awaitsNudge(guest: UnclaimedGuest, invited_by: ?state.Inviter, now: Timestamp) bool {
    if (guest.round.phase(now) != .open) return false;
    if (!guest.invite_sent or !guest.has_phone or guest.has_email) return false;
    const wanted = invited_by orelse return true;
    return guest.invited_by == wanted;
}

test "a texted guest in an open round with no email awaits a nudge, from their own inviter" {
    const round: state.Round = .{ .opens_at = opens, .rsvp_closes_at = closes };
    const texted: UnclaimedGuest = .{
        .round = round,
        .invited_by = .groom,
        .has_phone = true,
        .invite_sent = true,
        .has_email = false,
    };
    try std.testing.expect(awaitsNudge(texted, null, opens));
    try std.testing.expect(awaitsNudge(texted, .groom, closes));
    try std.testing.expect(!awaitsNudge(texted, .bride, opens));
    try std.testing.expect(!awaitsNudge(texted, null, opens.plus(-1)));
    try std.testing.expect(!awaitsNudge(texted, null, closes.plus(1)));
    var claimed = texted;
    claimed.has_email = true;
    try std.testing.expect(!awaitsNudge(claimed, null, opens));
    var unsent = texted;
    unsent.invite_sent = false;
    try std.testing.expect(!awaitsNudge(unsent, null, opens));
    var no_phone = texted;
    no_phone.has_phone = false;
    try std.testing.expect(!awaitsNudge(no_phone, null, opens));
}

pub const ResetOutcome = enum {
    reset,
    /// The guest was never texted.
    unchanged,
    not_found,

    pub fn isRefusal(outcome: ResetOutcome) bool {
        return outcome == .not_found;
    }
};

pub const ResetDecision = actions.Decision(ResetOutcome);

/// `wedding reset-invite <party> <name>`: the next send texts the guest again.
pub fn decideResetInvite(guest: ?GuestState) ResetDecision {
    const found = guest orelse return .refuse(.not_found);
    if (!found.invite_sent) return .{ .outcome = .unchanged };
    var decision: ResetDecision = .{ .outcome = .reset };
    decision.add(.{ .clear_invite_sent = .{ .guest = found.id } });
    return decision;
}

/// A guest of the round `wedding send-invites` is run for, with their party's round as read
/// in the same statement, so the decision sees the guest and their round at one instant.
pub const InviteGuest = struct {
    id: state.GuestId,
    is_plus_one: bool,
    /// Null for a plus-one, and for a listed guest without one.
    phone: ?phone.Phone,
    invite_sent: bool,
    /// Null for a plus-one.
    invited_by: ?state.Inviter,
    round_id: state.RoundId,
    round: state.Round,
};

pub const SendInput = struct {
    /// The round the command is run for.
    round_id: state.RoundId,
    guest: InviteGuest,
    /// `--invited-by`: only this inviter's guests. Null texts everyone in the round.
    invited_by: ?state.Inviter,
};

pub const SendOutcome = enum {
    /// Text the guest now. Its action records it.
    send,
    /// Not the guest to text: in another round, a plus-one, no phone, already texted, or
    /// another inviter's.
    skip,
    round_not_open,
    /// Its guests can no longer answer, so a text would invite them to nothing.
    round_closed,

    pub fn isRefusal(outcome: SendOutcome) bool {
        return outcome != .send;
    }
};

pub const SendDecision = actions.Decision(SendOutcome);

/// Why `wedding send-invites` refuses a round as a whole, or null when it may text its guests
/// at `now`: only an open round's guests can answer.
pub fn refuseSendRound(round: state.Round, now: Timestamp) ?SendOutcome {
    return switch (round.phase(now)) {
        .not_opened => .round_not_open,
        .closed => .round_closed,
        .open => null,
    };
}

/// `wedding send-invites <round> [--invited-by <who>]`, for one guest. It refuses a round that
/// is not open, and texts each listed guest with a phone in the round once.
pub fn decideSendInvite(input: SendInput, now: Timestamp) SendDecision {
    const guest = input.guest;
    if (guest.is_plus_one) assert(guest.invited_by == null and guest.phone == null);
    if (guest.round_id != input.round_id) return .refuse(.skip);
    if (refuseSendRound(guest.round, now)) |refusal| return .refuse(refusal);
    if (guest.is_plus_one or guest.phone == null or guest.invite_sent) return .refuse(.skip);
    if (input.invited_by) |wanted| {
        if (guest.invited_by.? != wanted) return .refuse(.skip);
    }
    var decision: SendDecision = .{ .outcome = .send };
    decision.add(.{ .mark_invite_sent = .{ .guest = guest.id, .at = now } });
    return decision;
}

pub const RecordOutcome = enum {
    recorded,
    /// Recorded, and the guest's number changed during the hand-off, so the new one was not
    /// texted: `wedding reset-invite` texts it.
    recorded_phone_changed,
    /// Another run recorded a text to the guest first, so they may have been texted twice.
    already_recorded,
    /// The guest is gone.
    not_found,

    pub fn isRefusal(outcome: RecordOutcome) bool {
        return outcome == .already_recorded or outcome == .not_found;
    }
};

pub const RecordDecision = actions.Decision(RecordOutcome);

/// The guest as loaded at the record, with their row locked, and the number the text went to.
pub const RecordInput = struct { guest: ?InviteGuest, texted: phone.Phone };

/// After a text was handed to Messages, what records it, for the guest as loaded then, with
/// their row locked. The text went out, so it is recorded whatever changed during the
/// hand-off, such as the round closing or the phone being removed.
pub fn decideRecordSent(sent: RecordInput, now: Timestamp) RecordDecision {
    const found = sent.guest orelse return .refuse(.not_found);
    assert(!found.is_plus_one);
    if (found.invite_sent) return .refuse(.already_recorded);
    const changed = if (found.phone) |now_phone|
        !std.mem.eql(u8, now_phone.slice(), sent.texted.slice())
    else
        false;
    const outcome: RecordOutcome = if (changed) .recorded_phone_changed else .recorded;
    var decision: RecordDecision = .{ .outcome = outcome };
    decision.add(.{ .mark_invite_sent = .{ .guest = found.id, .at = now } });
    return decision;
}

/// What new dates do to a round's guests at `now`, for the warning `wedding round` prints.
pub const RoundEffect = struct {
    /// Open or closed, as it is now, when it would not be opened: its links stop working until
    /// it opens again. Null when the dates leave it opened, or it is not opened now.
    links_stop: ?state.Round.Phase,
    /// It would be closed and is not: its guests can no longer answer.
    closes_now: bool,

    pub fn any(effect: RoundEffect) bool {
        return effect.links_stop != null or effect.closes_now;
    }
};

pub fn roundDatesEffect(
    dates: struct { before: state.Round, after: state.Round },
    now: Timestamp,
) RoundEffect {
    const was = dates.before.phase(now);
    const will = dates.after.phase(now);
    return .{
        .links_stop = if (was != .not_opened and will == .not_opened) was else null,
        .closes_now = was != .closed and will == .closed,
    };
}

const april_14: time.Date = .{ .year = 2027, .month = 4, .day = 14 };
const opens = opensAt(.{ .year = 2027, .month = 1, .day = 10 });
const closes = rsvpClosesAt(april_14);

test "--open is the start of its day and --rsvp-by the end, in the event's zone" {
    var buffer: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buffer);
    try time.writeIsoUtc(&w, opensAt(april_14));
    try w.writeByte('|');
    try time.writeIsoUtc(&w, rsvpClosesAt(april_14));
    // The offset is daylight time's, so a January date opens at 23:00 Eastern the day before.
    try w.writeByte('|');
    try time.writeIsoUtc(&w, opensAt(.{ .year = 2027, .month = 1, .day = 10 }));
    try std.testing.expectEqualStrings(
        "2027-04-14T04:00:00Z|2027-04-15T03:59:59Z|2027-01-10T04:00:00Z",
        w.buffered(),
    );
}

test "a round's dates are set, kept when not given, and must not close before opening" {
    const id: state.RoundId = @fromBackingInt(1);
    const unopened: RoundState = .{
        .id = id,
        .round = .{ .opens_at = null, .rsvp_closes_at = null },
    };
    const opened = decideRoundDates(unopened, .{ .opens_at = opens, .rsvp_closes_at = null });
    try std.testing.expectEqual(.saved, opened.outcome);
    try std.testing.expectEqual(opens, opened.slice()[0].set_round_dates.opens_at.?);
    const open: RoundState = .{ .id = id, .round = .{ .opens_at = opens, .rsvp_closes_at = null } };
    const dated = decideRoundDates(open, .{ .opens_at = null, .rsvp_closes_at = closes });
    try std.testing.expectEqual(opens, dated.slice()[0].set_round_dates.opens_at.?);
    try std.testing.expectEqual(closes, dated.slice()[0].set_round_dates.rsvp_closes_at.?);
    const early = decideRoundDates(open, .{ .opens_at = null, .rsvp_closes_at = opens.plus(-1) });
    try std.testing.expectEqual(.closes_before_opening, early.outcome);
    const same = decideRoundDates(open, .{ .opens_at = opens, .rsvp_closes_at = null });
    try std.testing.expectEqual(.unchanged, same.outcome);
    try std.testing.expectEqual(
        .not_found,
        decideRoundDates(null, .{ .opens_at = opens, .rsvp_closes_at = null }).outcome,
    );
}

test "a party moves to a round that exists" {
    const party: MovingParty = .{ .id = @fromBackingInt(2), .round_name = "Round 1" };
    const moved = decideMoveParty(.{ .party = party, .round_name = "Round 2" });
    try std.testing.expectEqualStrings("Round 2", moved.slice()[0].set_party_round.round_name);
    try std.testing.expectEqual(
        .unchanged,
        decideMoveParty(.{ .party = party, .round_name = "Round 1" }).outcome,
    );
    try std.testing.expectEqual(
        .round_not_found,
        decideMoveParty(.{ .party = party, .round_name = null }).outcome,
    );
    try std.testing.expectEqual(
        .party_not_found,
        decideMoveParty(.{ .party = null, .round_name = "Round 1" }).outcome,
    );
}

test "unlinking clears the email and ends its sessions and codes" {
    const guest: GuestState = .{ .id = @fromBackingInt(5), .has_email = true, .invite_sent = true };
    const decision = decideUnlinkEmail(guest, opens);
    const taken = decision.slice();
    try std.testing.expectEqual(3, taken.len);
    try std.testing.expect(taken[0] == .clear_email);
    try std.testing.expectEqual(opens, taken[1].revoke_sessions.at);
    try std.testing.expectEqual(opens, taken[2].end_login_codes.at);
    try std.testing.expectEqual(.not_found, decideUnlinkEmail(null, opens).outcome);
}

test "resetting an invite clears its sent time" {
    const guest: GuestState = .{
        .id = @fromBackingInt(5),
        .has_email = false,
        .invite_sent = true,
    };
    try std.testing.expect(decideResetInvite(guest).slice()[0] == .clear_invite_sent);
    var unsent = guest;
    unsent.invite_sent = false;
    try std.testing.expectEqual(.unchanged, decideResetInvite(unsent).outcome);
    try std.testing.expectEqual(.not_found, decideResetInvite(null).outcome);
}

const fuzz_corpus: []const []const u8 = &.{
    // Round 1 gets dates, party 1 moves to Round 2, and guest 1's email is unlinked and
    // invite reset.
    state.fuzzInput(&[_]state.FuzzChoice{ .{ .int = 0 }, .{ .signed = 1 } } ++
        state.fuzz_open_round ++ &[_]state.FuzzChoice{
        .{ .int = 1 }, state.fuzzDay(10), .{ .int = 1 },    state.fuzzDay(100),
        .{ .int = 0 }, .{ .signed = 1 },  .{ .int = 0 },    .{ .int = 0 },
        .{ .int = 1 }, .{ .int = 0 },     .{ .signed = 1 }, .{ .int = 1 },
        .{ .int = 1 }, state.fuzzDay(30),
    }),
    // Round 1's RSVP-by date comes before its opening, the party and round are missing, and
    // the guest's email is unlinked but they have no invite to reset.
    state.fuzzInput(&[_]state.FuzzChoice{ .{ .int = 0 }, .{ .signed = 1 } } ++
        state.fuzz_open_round ++ &[_]state.FuzzChoice{
        .{ .int = 1 }, state.fuzzDay(100), .{ .int = 1 },     state.fuzzDay(10),
        .{ .int = 1 }, .{ .int = 1 },      .{ .int = 0 },     .{ .signed = 1 },
        .{ .int = 0 }, .{ .int = 0 },      state.fuzzDay(30),
    }),
};

test "fuzz: any operator change returns an outcome, and a refusal carries no actions" {
    try std.testing.fuzz({}, checkOperator, .{ .corpus = fuzz_corpus });
}

fn checkOperator(_: void, smith: *std.testing.Smith) !void {
    const round: ?RoundState = if (smith.value(bool)) null else .{
        .id = state.fuzzId(state.RoundId, smith),
        .round = state.fuzzRound(smith),
    };
    const dates = state.fuzzRound(smith);
    const dated = decideRoundDates(
        round,
        .{ .opens_at = dates.opens_at, .rsvp_closes_at = dates.rsvp_closes_at },
    );
    if (dated.outcome.isRefusal()) try std.testing.expectEqual(0, dated.actions_count);
    const names = [_][]const u8{ "Round 1", "Round 2" };
    const moved = decideMoveParty(.{
        .party = if (smith.value(
            bool,
        )) null else .{
            .id = state.fuzzId(state.PartyId, smith),
            .round_name = names[smith.index(2)],
        },
        .round_name = if (smith.value(bool)) null else names[smith.index(2)],
    });
    if (moved.outcome.isRefusal()) try std.testing.expectEqual(0, moved.actions_count);
    const guest: ?GuestState = if (smith.value(bool)) null else .{
        .id = state.fuzzId(state.GuestId, smith),
        .has_email = smith.value(bool),
        .invite_sent = smith.value(bool),
    };
    var owner = guest;
    if (owner) |*found| found.has_email = true; // The guest found by an email has it.
    const unlinked = decideUnlinkEmail(owner, state.fuzzTimestamp(smith));
    if (unlinked.outcome.isRefusal()) try std.testing.expectEqual(0, unlinked.actions_count);
    const reset = decideResetInvite(guest);
    if (reset.outcome.isRefusal()) try std.testing.expectEqual(0, reset.actions_count);
}

test "send-invites texts each listed guest with a phone in its open round once" {
    const round: state.Round = .{ .opens_at = opens, .rsvp_closes_at = closes };
    const ana: InviteGuest = .{
        .id = @fromBackingInt(5),
        .is_plus_one = false,
        .phone = phone.normalize("212-555-0101"),
        .invite_sent = false,
        .invited_by = .bride,
        .round_id = @fromBackingInt(1),
        .round = round,
    };
    const round_1: state.RoundId = @fromBackingInt(1);
    const all: SendInput = .{ .round_id = round_1, .guest = ana, .invited_by = null };
    const sent = decideSendInvite(all, opens);
    try std.testing.expectEqual(.send, sent.outcome);
    try std.testing.expectEqual(opens, sent.slice()[0].mark_invite_sent.at);
    var bride = all;
    bride.invited_by = .bride;
    try std.testing.expectEqual(.send, decideSendInvite(bride, opens).outcome);
    var groom = all;
    groom.invited_by = .groom;
    try std.testing.expectEqual(.skip, decideSendInvite(groom, opens).outcome);
    // Moved to round 2 since the command listed the round's guests.
    var elsewhere = all;
    elsewhere.round_id = @fromBackingInt(2);
    try std.testing.expectEqual(.skip, decideSendInvite(elsewhere, opens).outcome);
    var texted = all;
    texted.guest.invite_sent = true;
    try std.testing.expectEqual(.skip, decideSendInvite(texted, opens).outcome);
    var no_phone = all;
    no_phone.guest.phone = null;
    try std.testing.expectEqual(.skip, decideSendInvite(no_phone, opens).outcome);
    try std.testing.expectEqual(.round_not_open, decideSendInvite(all, opens.plus(-1)).outcome);
    // Open through the last microsecond of its RSVP-by day, and closed after it.
    try std.testing.expectEqual(.send, decideSendInvite(all, closes).outcome);
    try std.testing.expectEqual(.round_closed, decideSendInvite(all, closes.plus(1)).outcome);
    try std.testing.expectEqual(null, refuseSendRound(round, closes));
    try std.testing.expectEqual(.round_closed, refuseSendRound(round, closes.plus(1)).?);
    try std.testing.expectEqual(.round_not_open, refuseSendRound(.{
        .opens_at = null,
        .rsvp_closes_at = null,
    }, opens).?);
}

test "a text handed over is recorded, even when the guest changed during the hand-off" {
    const texted = phone.normalize("212-555-0101").?;
    var ana: InviteGuest = .{
        .id = @fromBackingInt(5),
        .is_plus_one = false,
        .phone = texted,
        .invite_sent = false,
        .invited_by = .bride,
        .round_id = @fromBackingInt(2),
        .round = .{ .opens_at = null, .rsvp_closes_at = null },
    };
    const recorded = decideRecordSent(.{ .guest = ana, .texted = texted }, closes);
    try std.testing.expectEqual(.recorded, recorded.outcome);
    try std.testing.expectEqual(closes, recorded.slice()[0].mark_invite_sent.at);
    // A number removed during the hand-off has nothing new to text.
    ana.phone = null;
    try std.testing.expectEqual(.recorded, decideRecordSent(.{
        .guest = ana,
        .texted = texted,
    }, closes).outcome);
    ana.phone = phone.normalize("212-555-0199");
    const changed = decideRecordSent(.{ .guest = ana, .texted = texted }, closes);
    try std.testing.expectEqual(.recorded_phone_changed, changed.outcome);
    try std.testing.expectEqual(closes, changed.slice()[0].mark_invite_sent.at);
    ana.invite_sent = true;
    const again = decideRecordSent(.{ .guest = ana, .texted = texted }, closes);
    try std.testing.expectEqual(.already_recorded, again.outcome);
    try std.testing.expectEqual(0, again.actions_count);
    try std.testing.expectEqual(.not_found, decideRecordSent(.{
        .guest = null,
        .texted = texted,
    }, closes).outcome);
}

test "new dates warn when an opened round would not be opened, or a round would close now" {
    const now = opens.plus(std.time.us_per_day);
    const later = opensAt(.{ .year = 2027, .month = 2, .day = 1 });
    const past = rsvpClosesAt(.{ .year = 2027, .month = 1, .day = 10 });
    const Phase = state.Round.Phase;
    // A round in each state at `now`, which `phase` confirms.
    const in_phase = std.EnumArray(Phase, state.Round).init(.{
        .not_opened = .{ .opens_at = later, .rsvp_closes_at = null },
        .open = .{ .opens_at = opens, .rsvp_closes_at = closes },
        .closed = .{ .opens_at = opens, .rsvp_closes_at = past },
    });
    // Every pair, before and after, with the warnings it gives, worked out by hand.
    const pairs = [_]struct {
        before: Phase,
        after: Phase,
        links_stop: ?Phase,
        closes_now: bool,
    }{
        .{ .before = .not_opened, .after = .not_opened, .links_stop = null, .closes_now = false },
        .{ .before = .not_opened, .after = .open, .links_stop = null, .closes_now = false },
        .{ .before = .not_opened, .after = .closed, .links_stop = null, .closes_now = true },
        .{ .before = .open, .after = .not_opened, .links_stop = .open, .closes_now = false },
        .{ .before = .open, .after = .open, .links_stop = null, .closes_now = false },
        .{ .before = .open, .after = .closed, .links_stop = null, .closes_now = true },
        .{ .before = .closed, .after = .not_opened, .links_stop = .closed, .closes_now = false },
        .{ .before = .closed, .after = .open, .links_stop = null, .closes_now = false },
        .{ .before = .closed, .after = .closed, .links_stop = null, .closes_now = false },
    };
    for (pairs) |pair| {
        const before = in_phase.get(pair.before);
        const after = in_phase.get(pair.after);
        try std.testing.expectEqual(pair.before, before.phase(now));
        try std.testing.expectEqual(pair.after, after.phase(now));
        const effect = roundDatesEffect(.{ .before = before, .after = after }, now);
        const expected: RoundEffect = .{
            .links_stop = pair.links_stop,
            .closes_now = pair.closes_now,
        };
        try std.testing.expectEqual(expected, effect);
        try std.testing.expectEqual(pair.links_stop != null or pair.closes_now, effect.any());
    }
}

const send_fuzz_corpus: []const []const u8 = &.{
    // The bride's guest, with a phone and no invite yet, in an open round.
    fuzzSendInput(.bride),
    // The same guest, when only the groom's guests are texted.
    fuzzSendInput(.groom),
};

/// Guest 1, invited by the bride, with a phone and no invite yet, in an open round on day 30,
/// with `--invited-by` set to `filter`.
fn fuzzSendInput(comptime filter: state.Inviter) []const u8 {
    return state.fuzzInput(&[_]state.FuzzChoice{
        .{ .int = 0 }, .{ .signed = 1 },                .{ .int = 1 }, .{ .int = 0 }, .{ .int = 0 },
        .{ .int = 0 }, .{ .int = @backingInt(filter) },
    } ++ state.fuzz_open_round ++ &[_]state.FuzzChoice{state.fuzzDay(30)});
}

test "fuzz: any guest and round for send-invites returns an outcome, and a refusal carries none" {
    try std.testing.fuzz({}, checkSendInvite, .{ .corpus = send_fuzz_corpus });
}

fn checkSendInvite(_: void, smith: *std.testing.Smith) !void {
    const is_plus_one = smith.value(bool);
    var guest: InviteGuest = .{
        .id = state.fuzzId(state.GuestId, smith),
        .is_plus_one = is_plus_one,
        .phone = if (!is_plus_one and smith.value(bool)) phone.normalize("212-555-0101") else null,
        .invite_sent = smith.value(bool),
        .invited_by = if (is_plus_one) null else smith.value(state.Inviter),
        .round_id = @fromBackingInt(1),
        .round = undefined,
    };
    const filter: ?state.Inviter = if (smith.value(bool)) null else smith.value(state.Inviter);
    guest.round = state.fuzzRound(smith);
    const fuzz_now = state.fuzzTimestamp(smith);
    // Read last, so a corpus input written before it texts its own round.
    const other_round = smith.value(bool);
    const input: SendInput = .{
        .round_id = @fromBackingInt(@as(i64, if (other_round) 2 else 1)),
        .guest = guest,
        .invited_by = filter,
    };
    const decision = decideSendInvite(input, fuzz_now);
    if (decision.outcome.isRefusal()) try std.testing.expectEqual(0, decision.actions_count);
    if (decision.outcome != .send) return;
    try std.testing.expectEqual(.open, guest.round.phase(fuzz_now));
    try std.testing.expect(!other_round);
    try std.testing.expect(guest.phone != null and !guest.invite_sent);
    if (filter) |wanted| try std.testing.expectEqual(wanted, guest.invited_by.?);
}
