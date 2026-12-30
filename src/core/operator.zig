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

/// A guest of the round `wedding send-invites` is run for.
pub const InviteGuest = struct {
    id: state.GuestId,
    is_plus_one: bool,
    has_phone: bool,
    invite_sent: bool,
    /// Null for a plus-one.
    invited_by: ?state.Inviter,
};

pub const SendInput = struct {
    round: state.Round,
    guest: InviteGuest,
    /// `--invited-by`: only this inviter's guests. Null texts everyone in the round.
    invited_by: ?state.Inviter,
};

pub const SendOutcome = enum {
    /// Text the guest now. The action records it straight away.
    send,
    /// Not the guest to text: a plus-one, no phone, already texted, or another inviter's.
    skip,
    round_not_open,

    pub fn isRefusal(outcome: SendOutcome) bool {
        return outcome != .send;
    }
};

pub const SendDecision = actions.Decision(SendOutcome);

/// `wedding send-invites <round> [--invited-by <who>]`, for one guest. It refuses a round that
/// has not opened, and texts each listed guest with a phone once.
pub fn decideSendInvite(input: SendInput, now: Timestamp) SendDecision {
    const guest = input.guest;
    if (guest.is_plus_one) assert(guest.invited_by == null and !guest.has_phone);
    if (input.round.phase(now) == .not_opened) return .refuse(.round_not_open);
    if (guest.is_plus_one or !guest.has_phone or guest.invite_sent) return .refuse(.skip);
    if (input.invited_by) |wanted| {
        if (guest.invited_by.? != wanted) return .refuse(.skip);
    }
    var decision: SendDecision = .{ .outcome = .send };
    decision.add(.{ .mark_invite_sent = .{ .guest = guest.id, .at = now } });
    return decision;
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

test "send-invites texts each listed guest with a phone once, and honours --invited-by" {
    const round: state.Round = .{ .opens_at = opens, .rsvp_closes_at = closes };
    const ana: InviteGuest = .{
        .id = @fromBackingInt(5),
        .is_plus_one = false,
        .has_phone = true,
        .invite_sent = false,
        .invited_by = .bride,
    };
    const sent = decideSendInvite(.{ .round = round, .guest = ana, .invited_by = null }, opens);
    try std.testing.expectEqual(.send, sent.outcome);
    try std.testing.expectEqual(opens, sent.slice()[0].mark_invite_sent.at);
    const bride = decideSendInvite(.{ .round = round, .guest = ana, .invited_by = .bride }, opens);
    try std.testing.expectEqual(.send, bride.outcome);
    const groom = decideSendInvite(.{ .round = round, .guest = ana, .invited_by = .groom }, opens);
    try std.testing.expectEqual(.skip, groom.outcome);
    var texted = ana;
    texted.invite_sent = true;
    try std.testing.expectEqual(
        .skip,
        decideSendInvite(.{ .round = round, .guest = texted, .invited_by = null }, opens).outcome,
    );
    var no_phone = ana;
    no_phone.has_phone = false;
    try std.testing.expectEqual(
        .skip,
        decideSendInvite(.{ .round = round, .guest = no_phone, .invited_by = null }, opens).outcome,
    );
    const early = decideSendInvite(
        .{ .round = round, .guest = ana, .invited_by = null },
        opens.plus(-1),
    );
    try std.testing.expectEqual(.round_not_open, early.outcome);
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
    const guest: InviteGuest = .{
        .id = state.fuzzId(state.GuestId, smith),
        .is_plus_one = is_plus_one,
        .has_phone = !is_plus_one and smith.value(bool),
        .invite_sent = smith.value(bool),
        .invited_by = if (is_plus_one) null else smith.value(state.Inviter),
    };
    const filter: ?state.Inviter = if (smith.value(bool)) null else smith.value(state.Inviter);
    const input: SendInput = .{
        .round = state.fuzzRound(smith),
        .guest = guest,
        .invited_by = filter,
    };
    const fuzz_now = state.fuzzTimestamp(smith);
    const decision = decideSendInvite(input, fuzz_now);
    if (decision.outcome.isRefusal()) try std.testing.expectEqual(0, decision.actions_count);
    if (decision.outcome != .send) return;
    try std.testing.expect(input.round.phase(fuzz_now) != .not_opened);
    try std.testing.expect(guest.has_phone and !guest.invite_sent);
    if (filter) |wanted| try std.testing.expectEqual(wanted, guest.invited_by.?);
}
