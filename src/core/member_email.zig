//! A listed member's email, set by any member of their party so that person can sign in.
//! Adding one sends nothing. Any member can correct it until a code has been accepted for it;
//! after that it is fixed. Correcting it ends the guest's outstanding codes, so a code sent
//! to the old address cannot verify the new one.

const std = @import("std");
const assert = std.debug.assert;
const actions = @import("actions.zig");
const state = @import("state.zig");
const time = @import("time.zig");
const EmailAddress = @import("email_address.zig").EmailAddress;

const Timestamp = time.Timestamp;

pub const Input = struct {
    guest: state.GuestId,
    email: EmailAddress,
    /// The guest who has the email, if anyone does.
    email_owner: ?state.GuestId,
};

pub const Outcome = enum {
    saved,
    /// The member already has this email.
    unchanged,
    /// The id is not a listed member of the party.
    not_found,
    /// A code was accepted for the member's email, which is fixed now.
    email_verified,
    /// Another guest has the email.
    email_taken,
    round_not_open,
    round_closed,

    pub fn isRefusal(outcome: Outcome) bool {
        return outcome != .saved and outcome != .unchanged;
    }
};

pub const Decision = actions.Decision(Outcome);

/// What the RSVP page offers for a listed member's email.
pub const Status = enum {
    /// No email yet: a form to add one.
    none,
    /// An email no code has been accepted for: a form to correct it.
    unverified,
    /// A code was accepted for it, so it is fixed and no form is shown.
    fixed,
};

pub fn status(member: *const state.Member) Status {
    assert(!member.is_plus_one);
    if (member.email_verified) return .fixed;
    return if (member.email == null) .none else .unverified;
}

/// `POST /party/members/:id/email`.
pub fn decide(party: *const state.Party, input: *const Input, now: Timestamp) Decision {
    party.assertValid();
    if (state.roundRefusal(party.round, .guest, now)) |refusal| return .refuse(switch (refusal) {
        .round_not_open => .round_not_open,
        .round_closed => .round_closed,
    });
    const member = party.listedMember(input.guest) orelse return .refuse(.not_found);
    // Before the address is compared: the page hides a fixed email, so every attempt on one
    // gets the same answer, and none confirms a guess.
    if (member.email_verified) return .refuse(.email_verified);
    if (input.email_owner) |owner| {
        if (owner == member.id) return .{ .outcome = .unchanged };
    }
    if (input.email_owner != null) return .refuse(.email_taken);
    var decision: Decision = .{ .outcome = .saved };
    decision.add(.{ .set_email = .{ .guest = member.id, .email = input.email } });
    decision.add(.{ .end_login_codes = .{ .guest = member.id, .at = now } });
    return decision;
}

const email_address = @import("email_address.zig");
const limits = @import("limits.zig");
const rsvp = @import("rsvp.zig");

const opens = time.startOfEventDay(.{ .year = 2027, .month = 1, .day = 10 });
const closes = time.endOfEventDay(.{ .year = 2027, .month = 4, .day = 14 });
const test_now = opens.plus(std.time.us_per_day);

fn testMember(id: i64, email: ?[]const u8, verified: bool, is_plus_one: bool) state.Member {
    return .{
        .id = @fromBackingInt(id),
        .name = "Guest",
        .is_plus_one = is_plus_one,
        .rsvp = if (is_plus_one) .yes else .pending,
        .dietary = .none,
        .email = if (email) |text| email_address.normalize(text).address else null,
        .email_verified = verified,
    };
}

const members = [_]state.Member{
    testMember(1, null, false, false),
    testMember(2, "luis@example.com", false, false),
    testMember(3, "mia@example.com", true, false),
    testMember(4, null, false, true),
};

const test_party: state.Party = .{
    .id = @fromBackingInt(9),
    .round = .{ .opens_at = opens, .rsvp_closes_at = closes },
    .max_plus_ones = 1,
    .members = &members,
};

fn outcomeFor(guest: i64, owner: ?i64, now: Timestamp) Outcome {
    const input: Input = .{
        .guest = @fromBackingInt(guest),
        .email = email_address.normalize("new@example.com").address,
        .email_owner = if (owner) |id| @fromBackingInt(id) else null,
    };
    return decide(&test_party, &input, now).outcome;
}

test "a member's email is set or corrected, ending their codes, and sends nothing" {
    const input: Input = .{
        .guest = @fromBackingInt(2),
        .email = email_address.normalize("luis.r@example.com").address,
        .email_owner = null,
    };
    const decision = decide(&test_party, &input, test_now);
    try std.testing.expectEqual(.saved, decision.outcome);
    const taken = decision.slice();
    try std.testing.expectEqual(2, taken.len);
    try std.testing.expectEqualStrings("luis.r@example.com", taken[0].set_email.email.slice());
    try std.testing.expectEqual(
        @as(state.GuestId, @fromBackingInt(2)),
        taken[1].end_login_codes.guest,
    );
    try std.testing.expectEqual(.saved, outcomeFor(1, null, test_now));
}

test "a verified email is fixed whatever is sent, a taken one is refused, the same one unchanged" {
    try std.testing.expectEqual(.email_verified, outcomeFor(3, null, test_now));
    // Sending the fixed address itself gets the same refusal, so it confirms no guess.
    try std.testing.expectEqual(.email_verified, outcomeFor(3, 3, test_now));
    try std.testing.expectEqual(.email_verified, outcomeFor(3, 1, test_now));
    try std.testing.expectEqual(.email_taken, outcomeFor(1, 3, test_now));
    try std.testing.expectEqual(.email_taken, outcomeFor(1, 77, test_now));
    try std.testing.expectEqual(.unchanged, outcomeFor(2, 2, test_now));
}

test "the page offers a form for a missing or unverified email, and none for a fixed one" {
    try std.testing.expectEqual(.none, status(&members[0]));
    try std.testing.expectEqual(.unverified, status(&members[1]));
    try std.testing.expectEqual(.fixed, status(&members[2]));
}

test "only a listed member of the party gets an email, and only while the round is open" {
    try std.testing.expectEqual(.not_found, outcomeFor(4, null, test_now));
    try std.testing.expectEqual(.not_found, outcomeFor(5, null, test_now));
    try std.testing.expectEqual(.round_not_open, outcomeFor(1, null, opens.plus(-1)));
    try std.testing.expectEqual(.round_closed, outcomeFor(1, null, closes.plus(1)));
}

const fuzz_corpus: []const []const u8 = &.{
    // Bo gets an email nobody has.
    state.fuzzInput(fuzz_ana_and_bo ++ &[_]state.FuzzChoice{
        .{ .signed = 2 }, .{ .int = 1 }, .{ .int = 0 }, state.fuzzDay(30),
    }),
    // Bo gets the email Ana has.
    state.fuzzInput(fuzz_ana_and_bo ++ &[_]state.FuzzChoice{
        .{ .signed = 2 }, .{ .int = 1 }, .{ .int = 1 }, .{ .signed = 1 }, state.fuzzDay(30),
    }),
};

const fuzz_ana_and_bo = state.fuzzPartyInput(.{ .listed = &.{ "Ana", "Bo" }, .max_plus_ones = 0 });

test "fuzz: any party and member email returns an outcome, and a refusal carries no actions" {
    try std.testing.fuzz({}, checkMemberEmail, .{ .corpus = fuzz_corpus });
}

fn checkMemberEmail(_: void, smith: *std.testing.Smith) !void {
    var storage: state.FuzzParty = undefined;
    const fuzz_party = state.fuzzParty(smith, &storage);
    const input: Input = .{
        .guest = @fromBackingInt(smith.valueRangeAtMost(i64, 1, limits.party_guests_max + 1)),
        .email = state.fuzzEmail(smith),
        .email_owner = if (smith.value(bool)) state.fuzzId(state.GuestId, smith) else null,
    };
    const fuzz_now = state.fuzzTimestamp(smith);
    const decision = decide(&fuzz_party, &input, fuzz_now);
    if (decision.outcome.isRefusal()) try std.testing.expectEqual(0, decision.actions_count);
    // A form that did not parse is refused as the decision refuses one that did.
    const target: rsvp.Target = .{ .listed = input.guest };
    if (rsvp.targetRefusal(&fuzz_party, target, fuzz_now)) |refusal| {
        try std.testing.expectEqualStrings(@tagName(refusal), @tagName(decision.outcome));
    }
    for (fuzz_party.members) |*member| {
        if (member.is_plus_one) continue;
        try std.testing.expectEqual(member.email_verified, status(member) == .fixed);
    }
    if (decision.outcome == .saved) {
        try std.testing.expect(!fuzz_party.member(input.guest).?.email_verified);
    }
}
