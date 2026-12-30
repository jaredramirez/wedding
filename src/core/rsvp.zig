//! A party's RSVP: each listed member's attendance and dietary need and the party's message,
//! saved in one submit by any signed-in member while the round is open. A save answers for
//! every listed member, though an answer may be `pending`, so one person can answer for
//! themselves before the rest of the party knows. The operator sets one guest's answer for
//! someone who phones, whatever the round's state.

const std = @import("std");
const assert = std.debug.assert;
const actions = @import("actions.zig");
const forms = @import("forms.zig");
const limits = @import("limits.zig");
const state = @import("state.zig");
const time = @import("time.zig");

const Timestamp = time.Timestamp;

pub const Outcome = union(enum) {
    saved,
    round_not_open,
    round_closed,
    /// The form names a guest who is not a listed member of the party.
    unknown_member,
    /// The form leaves out these listed members: an error on each one's attendance field.
    unanswered: forms.Errors,

    pub fn isRefusal(outcome: Outcome) bool {
        return outcome != .saved;
    }
};

pub const Decision = actions.Decision(Outcome);

/// `POST /rsvp`. The form names every listed member of the party and no one else.
pub fn decideSave(party: *const state.Party, form: *const forms.RsvpForm, now: Timestamp) Decision {
    party.assertValid();
    assert(form.answers_count <= limits.party_members_max);
    if (state.roundRefusal(party.round, .guest, now)) |refusal| return .refuse(switch (refusal) {
        .round_not_open => .round_not_open,
        .round_closed => .round_closed,
    });
    for (form.slice()) |answer| {
        const member = party.member(answer.guest) orelse return .refuse(.unknown_member);
        if (member.is_plus_one) return .refuse(.unknown_member);
    }
    var unanswered: forms.Errors = .{};
    for (party.members) |member| {
        if (member.is_plus_one or isAnswered(form, member.id)) continue;
        unanswered.add(.{ .field = .{ .attendance = member.id }, .problem = .missing });
    }
    if (unanswered.count > 0) return .refuse(.{ .unanswered = unanswered });
    var decision: Decision = .{ .outcome = .saved };
    for (form.slice()) |answer| {
        decision.add(.{ .set_answer = .{
            .guest = answer.guest,
            .rsvp = answer.rsvp,
            .dietary = answer.dietary,
        } });
    }
    decision.add(.{ .set_party_message = .{ .party = party.id, .message = form.message } });
    decision.add(.{ .mark_party_answered = .{ .party = party.id, .at = now } });
    return decision;
}

fn isAnswered(form: *const forms.RsvpForm, guest: state.GuestId) bool {
    for (form.slice()) |answer| {
        if (answer.guest == guest) return true;
    }
    return false;
}

pub const OperatorOutcome = enum {
    saved,
    unchanged,
    /// Not a listed member of the party. A plus-one is always attending.
    unknown_member,

    pub fn isRefusal(outcome: OperatorOutcome) bool {
        return outcome == .unknown_member;
    }
};

pub const OperatorDecision = actions.Decision(OperatorOutcome);

pub const OperatorInput = struct {
    guest: state.GuestId,
    rsvp: state.Rsvp,
};

/// `wedding set-rsvp`: one listed guest's answer, keeping their dietary need.
pub fn decideOperatorSet(
    party: *const state.Party,
    input: OperatorInput,
    now: Timestamp,
) OperatorDecision {
    party.assertValid();
    const member = party.member(input.guest) orelse return .refuse(.unknown_member);
    if (member.is_plus_one) return .refuse(.unknown_member);
    if (member.rsvp == input.rsvp) return .{ .outcome = .unchanged };
    var decision: OperatorDecision = .{ .outcome = .saved };
    decision.add(
        .{ .set_answer = .{ .guest = member.id, .rsvp = input.rsvp, .dietary = member.dietary } },
    );
    decision.add(.{ .mark_party_answered = .{ .party = party.id, .at = now } });
    return decision;
}

const opens = time.startOfEventDay(.{ .year = 2027, .month = 1, .day = 10 });
const closes = time.endOfEventDay(.{ .year = 2027, .month = 4, .day = 14 });
const test_now = opens.plus(std.time.us_per_day);

fn testMembers() [3]state.Member {
    return .{
        .{
            .id = @fromBackingInt(1),
            .name = "Ana",
            .is_plus_one = false,
            .rsvp = .pending,
            .dietary = .none,
            .email = null,
            .email_verified = false,
        },
        .{
            .id = @fromBackingInt(2),
            .name = "Luis",
            .is_plus_one = false,
            .rsvp = .yes,
            .dietary = .vegetarian,
            .email = null,
            .email_verified = false,
        },
        .{
            .id = @fromBackingInt(3),
            .name = "Jo",
            .is_plus_one = true,
            .rsvp = .yes,
            .dietary = .none,
            .email = null,
            .email_verified = false,
        },
    };
}

fn testParty(members: []const state.Member) state.Party {
    return .{
        .id = @fromBackingInt(4),
        .round = .{ .opens_at = opens, .rsvp_closes_at = closes },
        .max_plus_ones = 1,
        .members = members,
    };
}

fn testForm(answers: []const forms.Answer) forms.RsvpForm {
    var form: forms.RsvpForm = .{
        .answers = undefined,
        .answers_count = @intCast(answers.len),
        .message = "See you",
    };
    @memcpy(form.answers[0..answers.len], answers);
    return form;
}

test "saving sets each listed member's answer and the message, and stamps the party" {
    const members = testMembers();
    const party = testParty(&members);
    const form = testForm(&.{
        .{ .guest = @fromBackingInt(1), .rsvp = .no, .dietary = .gluten_free },
        .{ .guest = @fromBackingInt(2), .rsvp = .pending, .dietary = .vegetarian },
    });
    const decision = decideSave(&party, &form, test_now);
    try std.testing.expectEqual(.saved, std.meta.activeTag(decision.outcome));
    const taken = decision.slice();
    try std.testing.expectEqual(4, taken.len);
    try std.testing.expectEqual(.no, taken[0].set_answer.rsvp);
    try std.testing.expectEqual(.gluten_free, taken[0].set_answer.dietary);
    // Luis said yes before; a save may set an answer back to pending.
    try std.testing.expectEqual(.pending, taken[1].set_answer.rsvp);
    try std.testing.expectEqualStrings("See you", taken[2].set_party_message.message);
    try std.testing.expectEqual(test_now, taken[3].mark_party_answered.at);
}

test "a save that leaves out a listed member is refused, naming each one left out" {
    const members = testMembers();
    const party = testParty(&members);
    const one = testForm(&.{.{ .guest = @fromBackingInt(2), .rsvp = .yes, .dietary = .none }});
    const decision = decideSave(&party, &one, test_now);
    try std.testing.expectEqual(0, decision.actions_count);
    const errors = decision.outcome.unanswered.slice();
    try std.testing.expectEqual(1, errors.len);
    try std.testing.expectEqual(@as(state.GuestId, @fromBackingInt(1)), errors[0].field.attendance);
    try std.testing.expectEqual(.missing, errors[0].problem);
    const none = testForm(&.{});
    try std.testing.expectEqual(2, decideSave(&party, &none, test_now).outcome.unanswered.count);
}

test "saving is refused outside the round's window and for a guest who is not a listed member" {
    const members = testMembers();
    const party = testParty(&members);
    const listed = testForm(&.{
        .{ .guest = @fromBackingInt(1), .rsvp = .yes, .dietary = .none },
        .{ .guest = @fromBackingInt(2), .rsvp = .yes, .dietary = .none },
    });
    try expectOutcome(.round_not_open, decideSave(&party, &listed, opens.plus(-1)));
    try expectOutcome(.saved, decideSave(&party, &listed, closes));
    try expectOutcome(.round_closed, decideSave(&party, &listed, closes.plus(1)));
    var plus_one = listed;
    plus_one.answers[1].guest = @fromBackingInt(3);
    try expectOutcome(.unknown_member, decideSave(&party, &plus_one, test_now));
    var stranger = listed;
    stranger.answers[1].guest = @fromBackingInt(9);
    try expectOutcome(.unknown_member, decideSave(&party, &stranger, test_now));
}

fn expectOutcome(expected: std.meta.Tag(Outcome), decision: Decision) !void {
    try std.testing.expectEqual(expected, std.meta.activeTag(decision.outcome));
}

test "the operator sets one answer after the round closes, keeping the dietary need" {
    const members = testMembers();
    const party = testParty(&members);
    const decision = decideOperatorSet(
        &party,
        .{ .guest = @fromBackingInt(2), .rsvp = .no },
        closes.plus(1),
    );
    try std.testing.expectEqual(.saved, decision.outcome);
    try std.testing.expectEqual(.vegetarian, decision.slice()[0].set_answer.dietary);
    const same = decideOperatorSet(
        &party,
        .{ .guest = @fromBackingInt(2), .rsvp = .yes },
        test_now,
    );
    try std.testing.expectEqual(.unchanged, same.outcome);
    try std.testing.expectEqual(0, same.actions_count);
    const plus_one = decideOperatorSet(
        &party,
        .{ .guest = @fromBackingInt(3), .rsvp = .no },
        test_now,
    );
    try std.testing.expectEqual(.unknown_member, plus_one.outcome);
}

const fuzz_corpus: []const []const u8 = &.{
    // Both members answer, and the operator sets Ana to no.
    state.fuzzInput(fuzz_ana_and_bo ++ &[_]state.FuzzChoice{
        state.fuzzDay(30), .{ .int = 2 },
        .{ .signed = 1 },  .{ .int = 1 },
        .{ .int = 0 },     .{ .signed = 2 },
        .{ .int = 2 },     .{ .int = 2 },
        .{ .signed = 1 },  .{ .int = 2 },
    }),
    // Bo is left out, and the operator names a guest the party does not have.
    state.fuzzInput(fuzz_ana_and_bo ++ &[_]state.FuzzChoice{
        state.fuzzDay(30), .{ .int = 1 }, .{ .signed = 1 }, .{ .int = 1 }, .{ .int = 0 },
        .{ .signed = 3 },  .{ .int = 1 },
    }),
};

const fuzz_ana_and_bo = state.fuzzPartyInput(.{ .listed = &.{ "Ana", "Bo" }, .max_plus_ones = 0 });

test "fuzz: any party and RSVP returns an outcome, and a refusal carries no actions" {
    try std.testing.fuzz({}, checkRsvp, .{ .corpus = fuzz_corpus });
}

fn checkRsvp(_: void, smith: *std.testing.Smith) !void {
    var storage: state.FuzzParty = undefined;
    const party = state.fuzzParty(smith, &storage);
    const fuzz_now = state.fuzzTimestamp(smith);
    var form: forms.RsvpForm = .{ .answers = undefined, .answers_count = 0, .message = "" };
    form.answers_count = smith.valueRangeAtMost(u8, 0, limits.party_members_max);
    for (form.answers[0..form.answers_count]) |*answer| {
        answer.* = .{
            .guest = @fromBackingInt(smith.valueRangeAtMost(i64, 1, limits.party_guests_max + 1)),
            .rsvp = smith.value(state.Rsvp),
            .dietary = smith.value(state.Dietary),
        };
    }
    const decision = decideSave(&party, &form, fuzz_now);
    if (decision.outcome.isRefusal()) try std.testing.expectEqual(0, decision.actions_count);
    const input: OperatorInput = .{
        .guest = state.fuzzId(state.GuestId, smith),
        .rsvp = smith.value(state.Rsvp),
    };
    const set = decideOperatorSet(&party, input, fuzz_now);
    if (set.outcome.isRefusal()) try std.testing.expectEqual(0, set.actions_count);
}
