//! A party's RSVP: each listed member's attendance and dietary need and the party's message,
//! saved in one submit by any signed-in member while the round is open. A save answers for
//! every listed member, though an answer may be `pending`, so one person can answer for
//! themselves before the rest of the party knows. The operator sets one guest's answer for
//! someone who phones, whatever the round's state. Emails are the exception to "any member":
//! a session no code was accepted for sees and sets only its own guest's (`member_email.mayEdit`).

const std = @import("std");
const assert = std.debug.assert;
const actions = @import("actions.zig");
const forms = @import("forms.zig");
const member_email = @import("member_email.zig");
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
        if (party.listedMember(answer.guest) == null) return .refuse(.unknown_member);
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

/// Whether an RSVP form that did not parse is out of date: one of its errors has no place on
/// the page. That is an answer for someone who is not a listed member of the party, as a page
/// from before the guest list changed sends, a field the RSVP form does not have, or no message
/// field at all, which only a hand-made form leaves out. `decideSave`'s `unknown_member` is the
/// same refusal for a form that parsed.
pub fn isStaleForm(party: *const state.Party, errors: []const forms.FieldError) bool {
    for (errors) |found| {
        const shown = switch (found.field) {
            .attendance, .member_dietary => |guest| party.listedMember(guest) != null,
            .message => found.problem != .missing,
            .email, .code, .name, .dietary, .form => false,
        };
        if (!shown) return true;
    }
    return false;
}

/// The message a party left, or null when it left none, so the read-only page can say so.
pub fn leftMessage(message: []const u8) ?[]const u8 {
    return if (message.len == 0) null else message;
}

/// What the RSVP page shows a guest of `party` at `now`.
pub const Page = struct {
    /// The round is open, so the page holds the forms. Otherwise it shows the answers
    /// read-only, with how to reach the couple.
    editable: bool,
    /// Whether the plus-ones part is shown: the party may bring some, or has some already
    /// because the guest list lowered its limit after they were added.
    plus_ones_shown: bool,
    /// Whether the form to add a plus-one is shown.
    can_add_plus_one: bool,
    /// Whether the part where members add and correct emails is shown.
    emails_shown: bool,
    /// Whether that part says the viewer can add their party-mates' emails once a code is
    /// accepted for their own: their session has had none, so it shows only their own row.
    confirm_shown: bool,
    /// Plus-ones the party may still add.
    plus_ones_left: u8,
    /// Indexes into the party's members: the listed members, whom the RSVP form answers for
    /// and whose emails the page offers, and the plus-ones, each in the party's order.
    listed: [limits.party_guests_max]u8,
    listed_count: u8,
    plus_ones: [limits.party_guests_max]u8,
    plus_ones_count: u8,
    /// Indexes of the listed members whose email row the viewer sees: all of them for a
    /// session a code was accepted for, and otherwise the viewer's own. Neither the form nor
    /// the address of a row the viewer may not edit is shown.
    emails: [limits.party_guests_max]u8,
    emails_count: u8,

    pub fn listedSlice(shown: *const Page) []const u8 {
        return shown.listed[0..shown.listed_count];
    }

    pub fn emailsSlice(shown: *const Page) []const u8 {
        return shown.emails[0..shown.emails_count];
    }

    pub fn plusOnesSlice(shown: *const Page) []const u8 {
        return shown.plus_ones[0..shown.plus_ones_count];
    }
};

/// `GET /rsvp`, and the page or part of it each party route answers with, for `viewer`. A
/// guest whose round has not opened never sees the page, since their session signs nobody in;
/// the page is read-only for them too.
pub fn page(party: *const state.Party, viewer: member_email.Actor, now: Timestamp) Page {
    party.assertValid();
    const editable = state.roundRefusal(party.round, .guest, now) == null;
    const count = party.plusOnesCount();
    const left = party.max_plus_ones -| count;
    var result: Page = .{
        .editable = editable,
        .plus_ones_shown = party.max_plus_ones > 0 or count > 0,
        .can_add_plus_one = editable and left > 0,
        .emails_shown = editable,
        .confirm_shown = editable and !viewer.verified,
        .plus_ones_left = left,
        .listed = undefined,
        .listed_count = 0,
        .plus_ones = undefined,
        .plus_ones_count = 0,
        .emails = undefined,
        .emails_count = 0,
    };
    for (party.members, 0..) |member, index| {
        if (member.is_plus_one) {
            result.plus_ones[result.plus_ones_count] = @intCast(index);
            result.plus_ones_count += 1;
            continue;
        }
        result.listed[result.listed_count] = @intCast(index);
        result.listed_count += 1;
        if (!member_email.mayEdit(viewer, member.id)) continue;
        result.emails[result.emails_count] = @intCast(index);
        result.emails_count += 1;
    }
    assert(result.plus_ones_count == count);
    if (result.can_add_plus_one) assert(result.plus_ones_shown);
    return result;
}

/// What a party-editing request names in its path, besides the party itself.
pub const Target = union(enum) {
    /// `POST /rsvp` and `POST /party/plus-ones`.
    party,
    /// `POST /party/plus-ones/:id`.
    plus_one: state.GuestId,
    /// `POST /party/members/:id/email`, by the session's guest.
    listed: struct { guest: state.GuestId, by: member_email.Actor },
};

pub const TargetRefusal = enum { round_not_open, round_closed, not_found, needs_code };

/// The refusal a party-editing request gets whatever its form holds, in the order its
/// decision would give it: the round's state first, then an id the party does not have, then
/// another member's email from a session no code was accepted for. A
/// request whose form did not parse asks this before its field errors are shown, so a closed
/// round's routes answer 403, and another party's ids 404, however the form is filled in. An id
/// in the path that is not a number names no guest and never gets here: it is the 404 whatever
/// the round's state.
pub fn targetRefusal(party: *const state.Party, target: Target, now: Timestamp) ?TargetRefusal {
    party.assertValid();
    if (state.roundRefusal(party.round, .guest, now)) |refusal| return switch (refusal) {
        .round_not_open => .round_not_open,
        .round_closed => .round_closed,
    };
    return switch (target) {
        .party => null,
        .plus_one => |id| if (party.plusOne(id) == null) .not_found else null,
        .listed => |listed| if (party.listedMember(listed.guest) == null)
            .not_found
        else if (!member_email.mayEdit(listed.by, listed.guest))
            .needs_code
        else
            null,
    };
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
    const member = party.listedMember(input.guest) orelse return .refuse(.unknown_member);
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

/// Ana, signed in with a code, and from her link alone.
const test_viewer: member_email.Actor = .{ .guest = @fromBackingInt(1), .verified = true };
const unverified_ana: member_email.Actor = .{ .guest = @fromBackingInt(1), .verified = false };

fn listedBy(guest: state.GuestId, by: member_email.Actor) Target {
    return .{ .listed = .{ .guest = guest, .by = by } };
}

test "a session no code was accepted for sees only its own email row, and how to add others" {
    const members = testMembers();
    const party = testParty(&members);
    const verified = page(&party, test_viewer, test_now);
    try std.testing.expectEqualSlices(u8, &.{ 0, 1 }, verified.emailsSlice());
    try std.testing.expect(!verified.confirm_shown);
    const own = page(&party, unverified_ana, test_now);
    try std.testing.expectEqualSlices(u8, &.{0}, own.emailsSlice());
    try std.testing.expect(own.emails_shown and own.confirm_shown);
    // Luis, from his link: his own row, the second member's.
    const luis: member_email.Actor = .{ .guest = @fromBackingInt(2), .verified = false };
    try std.testing.expectEqualSlices(u8, &.{1}, page(&party, luis, test_now).emailsSlice());
    // Closed, the emails part is not shown, so neither is the line.
    try std.testing.expect(!page(&party, unverified_ana, closes.plus(1)).confirm_shown);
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

test "the page holds forms while the round is open, and offers a plus-one only under the limit" {
    const members = testMembers();
    // One plus-one already, and a limit of one.
    const full = page(&testParty(&members), test_viewer, test_now);
    try std.testing.expect(full.editable and full.plus_ones_shown);
    try std.testing.expect(!full.can_add_plus_one);
    try std.testing.expectEqual(0, full.plus_ones_left);
    try std.testing.expectEqualSlices(u8, &.{ 0, 1 }, full.listedSlice());
    try std.testing.expectEqualSlices(u8, &.{2}, full.plusOnesSlice());
    var roomy = testParty(&members);
    roomy.max_plus_ones = 3;
    const two_left = page(&roomy, test_viewer, test_now);
    try std.testing.expect(two_left.can_add_plus_one);
    try std.testing.expectEqual(2, two_left.plus_ones_left);
    try std.testing.expect(two_left.emails_shown);
    const closed = page(&roomy, test_viewer, closes.plus(1));
    try std.testing.expect(!closed.editable and !closed.can_add_plus_one);
    try std.testing.expect(closed.plus_ones_shown and !closed.emails_shown);
    try std.testing.expect(page(&roomy, test_viewer, closes).editable);
}

test "the page is read-only before the round opens, as after it closes" {
    const members = testMembers();
    var roomy = testParty(&members);
    roomy.max_plus_ones = 3;
    for ([_]Timestamp{ opens.plus(-1), test_now }, [_]bool{ false, true }) |at, open| {
        const shown = page(&roomy, test_viewer, at);
        try std.testing.expectEqual(open, shown.editable);
        try std.testing.expectEqual(open, shown.can_add_plus_one);
        try std.testing.expectEqual(open, shown.emails_shown);
    }
    var unopened = roomy;
    unopened.round.opens_at = null;
    try std.testing.expect(!page(&unopened, test_viewer, test_now).editable);
}

test "a refused RSVP form is out of date when an error has no place on the page" {
    const members = testMembers();
    const party = testParty(&members);
    const ana: state.GuestId = @fromBackingInt(1);
    const jo: state.GuestId = @fromBackingInt(3);
    const stranger: state.GuestId = @fromBackingInt(9);
    const shown = [_]forms.FieldError{
        .{ .field = .{ .attendance = ana }, .problem = .invalid },
        .{ .field = .{ .member_dietary = ana }, .problem = .missing },
        .{ .field = .message, .problem = .too_long },
    };
    try std.testing.expect(!isStaleForm(&party, &shown));
    try std.testing.expect(!isStaleForm(&party, &.{}));
    const stale = [_]forms.FieldError{
        // A plus-one, another party's guest, no message field, and a field the form lacks.
        .{ .field = .{ .attendance = jo }, .problem = .invalid },
        .{ .field = .{ .member_dietary = stranger }, .problem = .invalid },
        .{ .field = .message, .problem = .missing },
        .{ .field = .name, .problem = .empty },
    };
    for (stale) |found| {
        try std.testing.expect(isStaleForm(&party, &(shown ++ [_]forms.FieldError{found})));
    }
}

test "a party that left an empty message left none" {
    try std.testing.expectEqual(null, leftMessage(""));
    try std.testing.expectEqualStrings(" ", leftMessage(" ").?);
}

test "a party allowed no plus-ones sees no plus-ones part, unless it has some already" {
    const members = testMembers();
    var lowered = testParty(&members);
    lowered.max_plus_ones = 0;
    const kept = page(&lowered, test_viewer, test_now);
    try std.testing.expect(kept.plus_ones_shown and !kept.can_add_plus_one);
    try std.testing.expectEqual(0, kept.plus_ones_left);
    var none = testParty(members[0..2]);
    none.max_plus_ones = 0;
    try std.testing.expect(!page(&none, test_viewer, test_now).plus_ones_shown);
}

test "a request is refused for its round first, then for an id the party does not have" {
    const members = testMembers();
    const party = testParty(&members);
    const ana: state.GuestId = @fromBackingInt(1);
    const jo: state.GuestId = @fromBackingInt(3);
    const stranger: state.GuestId = @fromBackingInt(9);
    try std.testing.expectEqual(null, targetRefusal(&party, .party, test_now));
    try std.testing.expectEqual(null, targetRefusal(&party, .{ .plus_one = jo }, test_now));
    try std.testing.expectEqual(null, targetRefusal(&party, listedBy(ana, test_viewer), test_now));
    const refused = [_]struct { Target, Timestamp, TargetRefusal }{
        .{ .{ .plus_one = ana }, test_now, .not_found },
        .{ .{ .plus_one = stranger }, test_now, .not_found },
        .{ listedBy(jo, test_viewer), test_now, .not_found },
        .{ listedBy(stranger, test_viewer), test_now, .not_found },
        .{ listedBy(stranger, unverified_ana), test_now, .not_found },
        .{ listedBy(@fromBackingInt(2), unverified_ana), test_now, .needs_code },
        .{ listedBy(@fromBackingInt(2), unverified_ana), closes.plus(1), .round_closed },
        .{ listedBy(stranger, test_viewer), closes.plus(1), .round_closed },
        .{ .party, closes.plus(1), .round_closed },
        .{ .{ .plus_one = stranger }, opens.plus(-1), .round_not_open },
    };
    for (refused) |case| {
        const got = targetRefusal(&party, case[0], case[1]);
        try std.testing.expectEqual(@as(?TargetRefusal, case[2]), got);
    }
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
    // A form that did not parse is refused as the decision refuses a form that did.
    if (targetRefusal(&party, .party, fuzz_now)) |refusal| {
        try std.testing.expectEqualStrings(@tagName(refusal), @tagName(decision.outcome));
    }
    const input: OperatorInput = .{
        .guest = state.fuzzId(state.GuestId, smith),
        .rsvp = smith.value(state.Rsvp),
    };
    const set = decideOperatorSet(&party, input, fuzz_now);
    if (set.outcome.isRefusal()) try std.testing.expectEqual(0, set.actions_count);
    const viewer: member_email.Actor = .{
        .guest = state.fuzzId(state.GuestId, smith),
        .verified = smith.value(bool),
    };
    const shown = page(&party, viewer, fuzz_now);
    if (shown.can_add_plus_one) try std.testing.expect(shown.editable);
    // A row the viewer sees is one they may edit, and a verified viewer sees every member's.
    for (shown.emailsSlice()) |index| {
        try std.testing.expect(member_email.mayEdit(viewer, party.members[index].id));
    }
    if (viewer.verified) try std.testing.expectEqual(shown.listed_count, shown.emails_count);
}
