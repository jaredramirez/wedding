//! A party's plus-ones. A party's limit is the total for its members, and any member can use
//! it. A plus-one attends from the moment they are added, and removing one deletes them.
//!
//! The operator adds and removes plus-ones on a party's behalf with the same rules, except
//! that the round's state does not bind them. To allow a party more plus-ones, raise their
//! limit in the guest list and import it again.

const std = @import("std");
const assert = std.debug.assert;
const actions = @import("actions.zig");
const forms = @import("forms.zig");
const limits = @import("limits.zig");
const rsvp = @import("rsvp.zig");
const state = @import("state.zig");
const time = @import("time.zig");

const Timestamp = time.Timestamp;

/// The plus-one in `party` whose name matches `name`, as `wedding plus-one remove` finds one.
/// The command parses `name` with `forms.parseText` first.
pub fn findByName(party: *const state.Party, name: []const u8) ?state.GuestId {
    assert(forms.isParsedName(name));
    for (party.members) |member| {
        if (member.is_plus_one and state.namesMatch(member.name, name)) return member.id;
    }
    return null;
}

/// Whether a member other than `except` has a name matching `name`.
fn nameTaken(party: *const state.Party, name: []const u8, except: ?state.GuestId) bool {
    for (party.members) |member| {
        if (except != null and member.id == except.?) continue;
        if (state.namesMatch(member.name, name)) return true;
    }
    return false;
}

pub const AddOutcome = enum {
    added,
    /// The party has as many plus-ones as its limit allows.
    at_limit,
    name_taken,
    round_not_open,
    round_closed,

    pub fn isRefusal(outcome: AddOutcome) bool {
        return outcome != .added;
    }
};

pub const AddDecision = actions.Decision(AddOutcome);

/// `POST /party/plus-ones`, and `wedding plus-one add`. The loader locks the party's row, so
/// the count it read is still the count when the row is added.
pub fn decideAdd(
    party: *const state.Party,
    form: *const forms.PlusOneForm,
    actor: state.Actor,
    now: Timestamp,
) AddDecision {
    party.assertValid();
    assert(forms.isParsedName(form.name));
    if (state.roundRefusal(party.round, actor, now)) |refusal| return .refuse(switch (refusal) {
        .round_not_open => .round_not_open,
        .round_closed => .round_closed,
    });
    if (party.plusOnesCount() >= party.max_plus_ones) return .refuse(.at_limit);
    if (nameTaken(party, form.name, null)) return .refuse(.name_taken);
    var decision: AddDecision = .{ .outcome = .added };
    decision.add(.{ .add_plus_one = .{
        .party = party.id,
        .name = form.name,
        .dietary = form.dietary,
        .at = now,
    } });
    return decision;
}

pub const ChangeOutcome = enum {
    updated,
    unchanged,
    name_taken,
    /// The id is not a plus-one of the party.
    not_found,
    round_not_open,
    round_closed,

    pub fn isRefusal(outcome: ChangeOutcome) bool {
        return outcome != .updated and outcome != .unchanged;
    }
};

pub const ChangeDecision = actions.Decision(ChangeOutcome);

/// `POST /party/plus-ones/:id`: a new name or dietary need.
pub fn decideUpdate(
    party: *const state.Party,
    guest: state.GuestId,
    form: *const forms.PlusOneForm,
    now: Timestamp,
) ChangeDecision {
    party.assertValid();
    assert(forms.isParsedName(form.name));
    if (state.roundRefusal(party.round, .guest, now)) |refusal| return .refuse(switch (refusal) {
        .round_not_open => .round_not_open,
        .round_closed => .round_closed,
    });
    const member = party.plusOne(guest) orelse return .refuse(.not_found);
    if (nameTaken(party, form.name, guest)) return .refuse(.name_taken);
    const same_name = std.mem.eql(u8, member.name, form.name);
    if (same_name and member.dietary == form.dietary) return .{ .outcome = .unchanged };
    var decision: ChangeDecision = .{ .outcome = .updated };
    decision.add(
        .{ .update_plus_one = .{ .guest = guest, .name = form.name, .dietary = form.dietary } },
    );
    return decision;
}

pub const RemoveOutcome = enum {
    removed,
    not_found,
    round_not_open,
    round_closed,

    pub fn isRefusal(outcome: RemoveOutcome) bool {
        return outcome != .removed;
    }
};

pub const RemoveDecision = actions.Decision(RemoveOutcome);

/// `POST /party/plus-ones/:id/remove`, and `wedding plus-one remove`.
pub fn decideRemove(
    party: *const state.Party,
    guest: state.GuestId,
    actor: state.Actor,
    now: Timestamp,
) RemoveDecision {
    party.assertValid();
    if (state.roundRefusal(party.round, actor, now)) |refusal| return .refuse(switch (refusal) {
        .round_not_open => .round_not_open,
        .round_closed => .round_closed,
    });
    if (party.plusOne(guest) == null) return .refuse(.not_found);
    var decision: RemoveDecision = .{ .outcome = .removed };
    decision.add(.{ .remove_plus_one = .{ .guest = guest } });
    return decision;
}

const opens = time.startOfEventDay(.{ .year = 2027, .month = 1, .day = 10 });
const closes = time.endOfEventDay(.{ .year = 2027, .month = 4, .day = 14 });
const test_now = opens.plus(std.time.us_per_day);
const after_close = closes.plus(1);

fn testMember(id: i64, name: []const u8, is_plus_one: bool) state.Member {
    return .{
        .id = @fromBackingInt(id),
        .name = name,
        .is_plus_one = is_plus_one,
        .rsvp = if (is_plus_one) .yes else .pending,
        .dietary = .none,
        .email = null,
        .email_verified = false,
    };
}

const members = [_]state.Member{
    testMember(1, "Ana Rivera", false),
    testMember(2, "Jo Park", true),
};

fn testParty(max_plus_ones: u8) state.Party {
    return .{
        .id = @fromBackingInt(4),
        .round = .{ .opens_at = opens, .rsvp_closes_at = closes },
        .max_plus_ones = max_plus_ones,
        .members = &members,
    };
}

fn addOutcome(max_plus_ones: u8, name: []const u8, actor: state.Actor, now: Timestamp) AddOutcome {
    const form: forms.PlusOneForm = .{ .name = name, .dietary = .vegetarian };
    return decideAdd(&testParty(max_plus_ones), &form, actor, now).outcome;
}

test "a plus-one is added while the party is under its limit" {
    const form: forms.PlusOneForm = .{ .name = "Sam Lee", .dietary = .vegetarian };
    const decision = decideAdd(&testParty(2), &form, .guest, test_now);
    try std.testing.expectEqual(.added, decision.outcome);
    const added = decision.slice()[0].add_plus_one;
    try std.testing.expectEqualStrings("Sam Lee", added.name);
    try std.testing.expectEqual(.vegetarian, added.dietary);
    try std.testing.expectEqual(@as(state.PartyId, @fromBackingInt(4)), added.party);
}

test "a party at or over its limit adds no plus-one, and the operator is bound by it too" {
    // The party has one plus-one already: at a limit of 1, and over a lowered limit of 0.
    try std.testing.expectEqual(.added, addOutcome(2, "Sam Lee", .guest, test_now));
    try std.testing.expectEqual(.at_limit, addOutcome(1, "Sam Lee", .guest, test_now));
    try std.testing.expectEqual(.at_limit, addOutcome(0, "Sam Lee", .guest, test_now));
    try std.testing.expectEqual(.at_limit, addOutcome(1, "Sam Lee", .operator, test_now));
}

test "a plus-one's name must not match another member's, whatever its case" {
    try std.testing.expectEqual(.name_taken, addOutcome(2, "ana RIVERA", .guest, test_now));
    try std.testing.expectEqual(.name_taken, addOutcome(2, "jo park", .guest, test_now));
    try std.testing.expectEqual(.added, addOutcome(2, "Ana Riviera", .guest, test_now));
}

test "guests add plus-ones only while the round is open, and the operator at any time" {
    try std.testing.expectEqual(.round_not_open, addOutcome(2, "Sam", .guest, opens.plus(-1)));
    try std.testing.expectEqual(.added, addOutcome(2, "Sam", .guest, closes));
    try std.testing.expectEqual(.round_closed, addOutcome(2, "Sam", .guest, after_close));
    try std.testing.expectEqual(.added, addOutcome(2, "Sam", .operator, after_close));
    try std.testing.expectEqual(.added, addOutcome(2, "Sam", .operator, opens.plus(-1)));
}

test "a plus-one changes name or dietary need, but not to another member's name" {
    const party = testParty(2);
    const renamed: forms.PlusOneForm = .{ .name = "jo park", .dietary = .none };
    const decision = decideUpdate(&party, @fromBackingInt(2), &renamed, test_now);
    try std.testing.expectEqual(.updated, decision.outcome);
    try std.testing.expectEqualStrings("jo park", decision.slice()[0].update_plus_one.name);
    const same: forms.PlusOneForm = .{ .name = "Jo Park", .dietary = .none };
    try std.testing.expectEqual(
        .unchanged,
        decideUpdate(&party, @fromBackingInt(2), &same, test_now).outcome,
    );
    const taken: forms.PlusOneForm = .{ .name = "Ana Rivera", .dietary = .none };
    try std.testing.expectEqual(
        .name_taken,
        decideUpdate(&party, @fromBackingInt(2), &taken, test_now).outcome,
    );
    try std.testing.expectEqual(
        .not_found,
        decideUpdate(&party, @fromBackingInt(1), &same, test_now).outcome,
    );
    try std.testing.expectEqual(
        .not_found,
        decideUpdate(&party, @fromBackingInt(9), &same, test_now).outcome,
    );
    try std.testing.expectEqual(
        .round_closed,
        decideUpdate(&party, @fromBackingInt(2), &renamed, after_close).outcome,
    );
}

test "only a plus-one is removed, and guests remove them only while the round is open" {
    const party = testParty(2);
    try std.testing.expectEqual(
        .not_found,
        decideRemove(&party, @fromBackingInt(1), .guest, test_now).outcome,
    );
    try std.testing.expectEqual(
        .round_closed,
        decideRemove(&party, @fromBackingInt(2), .guest, after_close).outcome,
    );
    try std.testing.expectEqual(
        .removed,
        decideRemove(&party, @fromBackingInt(2), .operator, after_close).outcome,
    );
    try std.testing.expectEqual(
        @as(?state.GuestId, @fromBackingInt(2)),
        findByName(&party, "JO PARK"),
    );
    try std.testing.expectEqual(null, findByName(&party, "Ana Rivera"));
}

const fuzz_corpus: []const []const u8 = &.{
    // A guest adds Sam to a party allowed one, and names Ana, who is listed, to update and
    // remove.
    state.fuzzInput(state.fuzzPartyInput(.{ .listed = &.{"Ana"}, .max_plus_ones = 1 }) ++
        &[_]state.FuzzChoice{
            state.fuzzDay(30), .{ .slice = "Sam" }, .{ .int = 0 }, .{ .int = 0 }, .{ .signed = 1 },
        }),
    // The operator adds Jo to a party at its limit, renames Sam to Jo, and removes Sam.
    state.fuzzInput(state.fuzzPartyInput(.{
        .listed = &.{"Ana"},
        .plus_ones = &.{"Sam"},
        .max_plus_ones = 1,
    }) ++ &[_]state.FuzzChoice{
        state.fuzzDay(30), .{ .slice = "Jo" }, .{ .int = 2 }, .{ .int = 1 }, .{ .signed = 2 },
    }),
};

test "fuzz: any party and plus-one change returns an outcome, and a refusal carries no actions" {
    try std.testing.fuzz({}, checkPlusOnes, .{ .corpus = fuzz_corpus });
}

fn checkPlusOnes(_: void, smith: *std.testing.Smith) !void {
    var storage: state.FuzzParty = undefined;
    const party = state.fuzzParty(smith, &storage);
    const fuzz_now = state.fuzzTimestamp(smith);
    var name_buffer: [limits.name_bytes_max]u8 = undefined;
    const form: forms.PlusOneForm = .{
        .name = state.fuzzName(smith, &name_buffer),
        .dietary = smith.value(state.Dietary),
    };
    const actor = smith.value(state.Actor);
    const guest = @as(
        state.GuestId,
        @fromBackingInt(smith.valueRangeAtMost(i64, 1, limits.party_guests_max + 1)),
    );
    const added = decideAdd(&party, &form, actor, fuzz_now);
    if (added.outcome.isRefusal()) try std.testing.expectEqual(0, added.actions_count);
    if (added.outcome == .added) try std.testing.expect(
        party.plusOnesCount() < party.max_plus_ones,
    );
    const updated = decideUpdate(&party, guest, &form, fuzz_now);
    if (updated.outcome.isRefusal()) try std.testing.expectEqual(0, updated.actions_count);
    const removed = decideRemove(&party, guest, actor, fuzz_now);
    if (removed.outcome.isRefusal()) try std.testing.expectEqual(0, removed.actions_count);
    // A guest's form that did not parse is refused as the decisions refuse one that did.
    const target: rsvp.Target = .{ .plus_one = guest };
    if (rsvp.targetRefusal(&party, target, fuzz_now)) |refusal| {
        try std.testing.expectEqualStrings(@tagName(refusal), @tagName(updated.outcome));
        const as_guest = decideRemove(&party, guest, .guest, fuzz_now);
        try std.testing.expectEqualStrings(@tagName(refusal), @tagName(as_guest.outcome));
    }
    if (rsvp.targetRefusal(&party, .party, fuzz_now)) |refusal| {
        const as_guest = decideAdd(&party, &form, .guest, fuzz_now);
        try std.testing.expectEqualStrings(@tagName(refusal), @tagName(as_guest.outcome));
    }
}
