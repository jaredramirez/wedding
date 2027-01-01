//! `wedding import`: what it takes to make the database match a guest list. Parties are matched
//! by label and guests by name within their party, by the rule in `state.namesMatch`. The plan
//! never deletes and never touches a plus-one, and it never changes a token: it only gives one
//! to a listed guest who has a phone number and no token yet. What the database has and the
//! file does not, it lists.
//!
//! The rows come from `csv.parseGuestList` with no errors, so the file alone is within every
//! limit. The database keeps what the file leaves out, so the plan counts rounds, parties and
//! listed guests as they would be after it, and refuses the file, naming the rows, when that
//! would pass a limit.

const std = @import("std");
const assert = std.debug.assert;
const actions = @import("actions.zig");
const csv = @import("csv.zig");
const limits = @import("limits.zig");
const state = @import("state.zig");
const time = @import("time.zig");
const token = @import("token.zig");
const Phone = @import("phone.zig").Phone;

const Action = actions.Action;

pub const Round = struct {
    id: state.RoundId,
    name: []const u8,
};

pub const Party = struct {
    id: state.PartyId,
    label: []const u8,
    round: state.RoundId,
    max_plus_ones: u8,
};

pub const Guest = struct {
    id: state.GuestId,
    party: state.PartyId,
    name: []const u8,
    is_plus_one: bool,
    phone: ?Phone,
    /// Null for a plus-one.
    invited_by: ?state.Inviter,
    has_token: bool,
    /// `invite_sent_at` is set: `send-invites` texted the guest.
    invite_sent: bool,
};

/// Every round, party and guest in the database, each within its limit, as `db/load.zig`
/// reads them.
pub const Current = struct {
    rounds: []const Round,
    parties: []const Party,
    guests: []const Guest,
};

pub const Warning = union(enum) {
    /// Nobody in the party has a phone number, so nobody in it can get a link.
    party_without_phone: []const u8,
    /// The list lowers the party's limit below the plus-ones it has added, which it keeps.
    limit_below_plus_ones: struct { party: []const u8, max_plus_ones: u8, plus_ones_count: u8 },
    /// In the database and not in the file. Removing it is a separate, deliberate step.
    party_not_in_file: []const u8,
    guest_not_in_file: struct {
        party: []const u8,
        name: []const u8,
        /// The first row of the file with this guest's phone number, which `send-invites`
        /// would text too, with another link.
        shares_phone_with: ?Holder,
    },
    /// A plus-one the party added has the name of a guest the list adds.
    plus_one_shares_name: struct { party: []const u8, name: []const u8 },
    /// The guest was texted at their old number. The new one is not texted until the operator
    /// runs `wedding reset-invite` for them.
    phone_changed_after_invite: struct { party: []const u8, name: []const u8 },
    /// Two rows of the file have one phone number, so `send-invites` texts it twice, with two
    /// links, as when a guest moved to another party in the file. `with` is the first row
    /// that has it.
    shared_phone: struct { party: []const u8, name: []const u8, with: Holder },
};

/// A listed guest, by party and name.
pub const Holder = struct { party: []const u8, name: []const u8 };

pub const Problem = enum {
    /// The row adds a round past `limits.rounds_max`.
    too_many_rounds,
    /// The row adds a party past `limits.parties_max`.
    too_many_parties,
    /// The row adds a listed guest past `limits.listed_guests_max`.
    too_many_guests,
    /// The row adds a listed member to a party that has `limits.party_members_max`.
    party_too_large,
};

pub const RowError = struct {
    /// The line in the file the row starts on.
    line: u32,
    problem: Problem,
};

/// Memory a plan writes into, sized by the caller from `limits`.
pub const Buffers = struct {
    /// At least `limits.import_actions_max`.
    actions: []Action,
    /// At least `limits.import_warnings_max`.
    warnings: []Warning,
    /// At least `limits.import_errors_max`.
    errors: []RowError,
};

/// When `errors` is not empty, the file is refused: there are no actions and no warnings.
pub const Plan = struct {
    actions: []const Action,
    warnings: []const Warning,
    errors: []const RowError,
};

/// Plans the import of `rows`. `random` seeds the new invite tokens. Text in the plan points
/// into `rows` and `current`.
pub fn plan(
    rows: []const csv.GuestRow,
    current: *const Current,
    random: *const [32]u8,
    buffers: Buffers,
) Plan {
    assert(rows.len <= limits.csv_rows_max);
    assert(current.rounds.len <= limits.rounds_max);
    assert(current.parties.len <= limits.parties_max);
    assert(current.guests.len <= limits.guests_max);
    assert(buffers.actions.len >= limits.import_actions_max);
    assert(buffers.warnings.len >= limits.import_warnings_max);
    assert(buffers.errors.len >= limits.import_errors_max);
    var planner: Planner = .{
        .rows = rows,
        .current = current,
        .tokens = .init(random.*),
        .actions = .initBuffer(buffers.actions),
        .warnings = .initBuffer(buffers.warnings),
        .errors = .initBuffer(buffers.errors),
    };
    planner.checkLimits();
    if (planner.errors.items.len > 0) {
        return .{ .actions = &.{}, .warnings = &.{}, .errors = planner.errors.items };
    }
    planner.planRounds();
    planner.planParties();
    planner.planGuests();
    planner.warnSharedPhones();
    planner.listMissing();
    return .{
        .actions = planner.actions.items,
        .warnings = planner.warnings.items,
        .errors = &.{},
    };
}

const Planner = struct {
    rows: []const csv.GuestRow,
    current: *const Current,
    tokens: std.Random.ChaCha,
    actions: std.ArrayList(Action),
    warnings: std.ArrayList(Warning),
    errors: std.ArrayList(RowError),

    fn act(planner: *Planner, action: Action) void {
        // `import_actions_max` covers every action: `checkLimits` keeps the rounds created
        // within `rounds_max`, the file has at most `parties_max` parties, each needing at
        // most three actions, and each row needs at most three.
        planner.actions.appendBounded(action) catch unreachable;
    }

    fn warn(planner: *Planner, warning: Warning) void {
        // `import_warnings_max` covers every warning: `current` is within its limits, and each
        // party and row of the file warns at most three times.
        planner.warnings.appendBounded(warning) catch unreachable;
    }

    fn fail(planner: *Planner, row: csv.GuestRow, problem: Problem) void {
        // Each row fails at most once, and the rows are within `import_errors_max`.
        planner.errors.appendBounded(.{ .line = row.line, .problem = problem }) catch unreachable;
    }

    /// Counts what the database would hold after the plan, row by row, and fails each row
    /// that adds a round, party or listed guest past its limit.
    fn checkLimits(planner: *Planner) void {
        var rounds_count = planner.current.rounds.len;
        var parties_count = planner.current.parties.len;
        var listed_count: usize = 0;
        for (planner.current.guests) |guest| listed_count += @intFromBool(!guest.is_plus_one);
        for (planner.rows, 0..) |row, index| {
            const new_round = planner.firstWith(index, .round) and planner.findRound(
                row.round,
            ) == null;
            const party = planner.findParty(row.party);
            const new_party = planner.firstWith(index, .party) and party == null;
            const new_guest = if (party) |found| planner.findListed(
                found.id,
                row.name,
            ) == null else true;
            rounds_count += @intFromBool(new_round);
            parties_count += @intFromBool(new_party);
            listed_count += @intFromBool(new_guest);
            if (new_round and rounds_count > limits.rounds_max) {
                planner.fail(row, .too_many_rounds);
            } else if (new_party and parties_count > limits.parties_max) {
                planner.fail(row, .too_many_parties);
            } else if (new_guest and listed_count > limits.listed_guests_max) {
                planner.fail(row, .too_many_guests);
            } else if (new_guest and planner.listedAfter(index) > limits.party_members_max) {
                planner.fail(row, .party_too_large);
            }
        }
    }

    /// The listed members of row `index`'s party once it and the rows before it are planned.
    fn listedAfter(planner: *const Planner, index: usize) usize {
        const row = planner.rows[index];
        var count: usize = 0;
        if (planner.findParty(row.party)) |party| {
            for (planner.current.guests) |guest| {
                count += @intFromBool(guest.party == party.id and !guest.is_plus_one);
            }
        }
        for (planner.rows[0 .. index + 1]) |earlier| {
            if (!std.mem.eql(u8, earlier.party, row.party)) continue;
            const party = planner.findParty(earlier.party);
            const existing = if (party) |found|
                planner.findListed(found.id, earlier.name)
            else
                null;
            count += @intFromBool(existing == null);
        }
        return count;
    }

    /// Whether `index` is the first row with its round, or with its party.
    fn firstWith(planner: *const Planner, index: usize, field: enum { round, party }) bool {
        const row = planner.rows[index];
        for (planner.rows[0..index]) |earlier| {
            const same = switch (field) {
                .round => std.mem.eql(u8, earlier.round, row.round),
                .party => std.mem.eql(u8, earlier.party, row.party),
            };
            if (same) return false;
        }
        return true;
    }

    fn planRounds(planner: *Planner) void {
        for (planner.rows, 0..) |row, index| {
            if (!planner.firstWith(index, .round)) continue;
            if (planner.findRound(
                row.round,
            ) == null) planner.act(.{ .create_round = .{ .name = row.round } });
        }
    }

    fn planParties(planner: *Planner) void {
        for (planner.rows, 0..) |row, index| {
            if (!planner.firstWith(index, .party)) continue;
            const listed = planner.partyRows(row.party);
            if (!listed.has_phone) planner.warn(.{ .party_without_phone = row.party });
            const party = planner.findParty(row.party) orelse {
                planner.act(.{ .create_party = .{
                    .label = row.party,
                    .round_name = row.round,
                    .max_plus_ones = listed.max_plus_ones,
                } });
                continue;
            };
            planner.planPartyChanges(party, row.round, listed.max_plus_ones);
        }
    }

    fn planPartyChanges(
        planner: *Planner,
        party: *const Party,
        round_name: []const u8,
        max_plus_ones: u8,
    ) void {
        const round = planner.roundName(party.round);
        if (!std.mem.eql(u8, round, round_name)) {
            planner.act(.{ .set_party_round = .{ .party = party.id, .round_name = round_name } });
        }
        if (party.max_plus_ones != max_plus_ones) {
            planner.act(
                .{
                    .set_party_max_plus_ones = .{
                        .party = party.id,
                        .max_plus_ones = max_plus_ones,
                    },
                },
            );
        }
        const added = planner.plusOnesCount(party.id);
        if (added > max_plus_ones) planner.warn(.{ .limit_below_plus_ones = .{
            .party = party.label,
            .max_plus_ones = max_plus_ones,
            .plus_ones_count = added,
        } });
    }

    const PartyRows = struct {
        has_phone: bool = false,
        max_plus_ones: u8 = 0,
    };

    fn partyRows(planner: *const Planner, label: []const u8) PartyRows {
        var result: PartyRows = .{};
        for (planner.rows) |row| {
            if (!std.mem.eql(u8, row.party, label)) continue;
            result.has_phone = result.has_phone or row.phone != null;
            result.max_plus_ones += row.plus_ones;
        }
        assert(result.max_plus_ones <= limits.plus_ones_max);
        return result;
    }

    fn planGuests(planner: *Planner) void {
        for (planner.rows) |row| {
            const party = planner.findParty(row.party);
            const guest = if (party) |found| planner.findListed(found.id, row.name) else null;
            if (guest) |existing| {
                planner.planGuestChanges(existing, row);
                continue;
            }
            if (party) |found| planner.warnSharedName(found, row.name);
            var invite_token: ?token.InviteToken = null;
            if (row.phone != null) invite_token = planner.newToken();
            planner.act(.{ .create_guest = .{
                .party_label = row.party,
                .name = row.name,
                .phone = row.phone,
                .invited_by = row.invited_by,
                .invite_token = invite_token,
            } });
        }
    }

    fn planGuestChanges(planner: *Planner, guest: *const Guest, row: csv.GuestRow) void {
        assert(!guest.is_plus_one);
        assert(state.namesMatch(guest.name, row.name));
        if (!std.mem.eql(u8, guest.name, row.name)) {
            planner.act(.{ .set_guest_name = .{ .guest = guest.id, .name = row.name } });
        }
        if (!std.meta.eql(guest.phone, row.phone)) {
            planner.act(.{ .set_guest_phone = .{ .guest = guest.id, .phone = row.phone } });
            if (guest.invite_sent and row.phone != null) planner.warn(
                .{ .phone_changed_after_invite = .{ .party = row.party, .name = guest.name } },
            );
        }
        if (guest.invited_by != row.invited_by) {
            planner.act(
                .{ .set_guest_inviter = .{ .guest = guest.id, .invited_by = row.invited_by } },
            );
        }
        if (row.phone != null and !guest.has_token) {
            planner.act(
                .{ .set_invite_token = .{ .guest = guest.id, .invite_token = planner.newToken() } },
            );
        }
    }

    fn warnSharedName(planner: *Planner, party: *const Party, name: []const u8) void {
        for (planner.current.guests) |guest| {
            if (guest.party != party.id or !guest.is_plus_one) continue;
            if (!state.namesMatch(guest.name, name)) continue;
            // A party's plus-ones have names that match no other member's, so one at most.
            planner.warn(.{ .plus_one_shares_name = .{ .party = party.label, .name = name } });
            return;
        }
    }

    fn newToken(planner: *Planner) token.InviteToken {
        var random: [token.invite_token_random_bytes]u8 = undefined;
        planner.tokens.fill(&random);
        return token.inviteToken(&random);
    }

    /// Lists each party and listed guest the file leaves out. A guest of a party the file leaves
    /// out is listed only when a row has their phone number.
    fn listMissing(planner: *Planner) void {
        for (planner.current.parties) |*party| {
            const party_in_file = planner.inFile(party.label, null);
            if (!party_in_file) planner.warn(.{ .party_not_in_file = party.label });
            for (planner.current.guests) |guest| {
                if (guest.party != party.id or guest.is_plus_one) continue;
                if (!party_in_file and planner.sharer(guest.phone) == null) continue;
                if (party_in_file and planner.inFile(party.label, guest.name)) continue;
                planner.warn(.{ .guest_not_in_file = .{
                    .party = party.label,
                    .name = guest.name,
                    .shares_phone_with = planner.sharer(guest.phone),
                } });
            }
        }
        planner.warnKeptSharedPhones();
    }

    /// Warns of each guest the database keeps and the file leaves out whose phone number no row
    /// has and an earlier such guest has, naming the first. A row's number is warned of with the
    /// guest who is not in the file.
    fn warnKeptSharedPhones(planner: *Planner) void {
        for (planner.current.guests) |guest| {
            if (!planner.kept(guest)) continue;
            const number = guest.phone orelse continue;
            if (planner.firstRowWith(&number) != null) continue;
            // The guest itself is kept and has it, so a first one is found.
            const first = planner.firstKeptWith(&number).?;
            if (first.id == guest.id) continue;
            planner.warn(.{ .shared_phone = .{
                .party = planner.partyLabel(guest.party),
                .name = guest.name,
                .with = .{ .party = planner.partyLabel(first.party), .name = first.name },
            } });
        }
    }

    /// Whether the database keeps `guest`, a listed guest no row of the file names.
    fn kept(planner: *const Planner, guest: Guest) bool {
        return !guest.is_plus_one and !planner.inFile(planner.partyLabel(guest.party), guest.name);
    }

    /// The first guest the database keeps with `phone`.
    fn firstKeptWith(planner: *const Planner, number: *const Phone) ?Guest {
        for (planner.current.guests) |guest| {
            if (!planner.kept(guest)) continue;
            const found = guest.phone orelse continue;
            if (std.mem.eql(u8, found.slice(), number.slice())) return guest;
        }
        return null;
    }

    fn partyLabel(planner: *const Planner, id: state.PartyId) []const u8 {
        for (planner.current.parties) |party| if (party.id == id) return party.label;
        // `Current` holds every guest's party: `load.importCurrent` refuses a guest whose
        // party it did not read, as one made between its reads.
        unreachable;
    }

    /// Warns of each row whose phone number an earlier row has, naming the first.
    fn warnSharedPhones(planner: *Planner) void {
        for (planner.rows, 0..) |row, index| {
            const number = row.phone orelse continue;
            // The row itself has it, so a first row is found.
            const first = planner.firstRowWith(&number).?;
            if (first == index) continue;
            planner.warn(.{ .shared_phone = .{
                .party = row.party,
                .name = row.name,
                .with = planner.holder(first),
            } });
        }
    }

    /// The index of the first row with `phone`.
    fn firstRowWith(planner: *const Planner, number: *const Phone) ?usize {
        for (planner.rows, 0..) |row, index| {
            const found = row.phone orelse continue;
            if (std.mem.eql(u8, found.slice(), number.slice())) return index;
        }
        return null;
    }

    /// The first row with `phone`, when there is one.
    fn sharer(planner: *const Planner, number: ?Phone) ?Holder {
        const found = number orelse return null;
        return planner.holder(planner.firstRowWith(&found) orelse return null);
    }

    fn holder(planner: *const Planner, index: usize) Holder {
        return .{ .party = planner.rows[index].party, .name = planner.rows[index].name };
    }

    /// Whether a row has the party, and the guest's name in it when `name` is given.
    fn inFile(planner: *const Planner, label: []const u8, name: ?[]const u8) bool {
        for (planner.rows) |row| {
            if (!std.mem.eql(u8, row.party, label)) continue;
            if (name == null or state.namesMatch(row.name, name.?)) return true;
        }
        return false;
    }

    fn findRound(planner: *const Planner, name: []const u8) ?*const Round {
        for (planner.current.rounds) |*round| {
            if (std.mem.eql(u8, round.name, name)) return round;
        }
        return null;
    }

    fn roundName(planner: *const Planner, id: state.RoundId) []const u8 {
        for (planner.current.rounds) |round| {
            if (round.id == id) return round.name;
        }
        // `load.importCurrent` refuses a party whose round it did not read, as one made
        // between its reads, and `parties.round_id` references a round that exists.
        unreachable;
    }

    fn findParty(planner: *const Planner, label: []const u8) ?*const Party {
        for (planner.current.parties) |*party| {
            if (std.mem.eql(u8, party.label, label)) return party;
        }
        return null;
    }

    fn findListed(planner: *const Planner, party: state.PartyId, name: []const u8) ?*const Guest {
        for (planner.current.guests) |*guest| {
            if (guest.party != party or guest.is_plus_one) continue;
            if (state.namesMatch(guest.name, name)) return guest;
        }
        return null;
    }

    fn plusOnesCount(planner: *const Planner, party: state.PartyId) u8 {
        var count: u8 = 0;
        for (planner.current.guests) |guest| count += @intFromBool(
            guest.party == party and guest.is_plus_one,
        );
        return count;
    }
};

const model = @import("model.zig");
const phone = @import("phone.zig");

/// Memory for the tests' plans, too large for a test's stack.
var test_actions: [limits.import_actions_max]Action = undefined;
var test_warnings: [limits.import_warnings_max]Warning = undefined;
var test_errors: [limits.import_errors_max]RowError = undefined;
const test_buffers: Buffers = .{
    .actions = &test_actions,
    .warnings = &test_warnings,
    .errors = &test_errors,
};
const zeros: [32]u8 = @splat(0);

fn testRow(
    round: []const u8,
    party: []const u8,
    name: []const u8,
    number: ?[]const u8,
    plus: u8,
) csv.GuestRow {
    return .{
        .line = 2,
        .round = round,
        .party = party,
        .name = name,
        .phone = if (number) |text| phone.normalize(text).? else null,
        .invited_by = .bride,
        .plus_ones = plus,
    };
}

const example_rows = [_]csv.GuestRow{
    testRow("Round 1", "Rivera household", "Ana Rivera", "(555) 210-1234", 1),
    testRow("Round 1", "Rivera household", "Luis Rivera", "555-210-5678", 0),
    testRow("Round 1", "Rivera household", "Mia Rivera", null, 0),
    testRow("Round 2", "Sam Okafor", "Sam Okafor", "555-210-9876", 1),
};

test "an empty database gets the rounds, parties and guests, with a token for each phone" {
    const empty: Current = .{ .rounds = &.{}, .parties = &.{}, .guests = &.{} };
    const result = plan(&example_rows, &empty, &zeros, test_buffers);
    try std.testing.expectEqual(0, result.warnings.len);
    const taken = result.actions;
    try std.testing.expectEqual(8, taken.len);
    try std.testing.expectEqualStrings("Round 1", taken[0].create_round.name);
    try std.testing.expectEqualStrings("Round 2", taken[1].create_round.name);
    try std.testing.expectEqualStrings("Rivera household", taken[2].create_party.label);
    try std.testing.expectEqualStrings("Round 1", taken[2].create_party.round_name);
    try std.testing.expectEqual(1, taken[2].create_party.max_plus_ones);
    try std.testing.expectEqual(1, taken[3].create_party.max_plus_ones);
    try std.testing.expectEqualStrings("Ana Rivera", taken[4].create_guest.name);
    try std.testing.expect(taken[4].create_guest.invite_token != null);
    try std.testing.expect(taken[5].create_guest.invite_token != null);
    try std.testing.expectEqual(null, taken[6].create_guest.invite_token);
    try std.testing.expect(!std.mem.eql(
        u8,
        taken[4].create_guest.invite_token.?.slice(),
        taken[5].create_guest.invite_token.?.slice(),
    ));
}

const rounds = [_]Round{
    .{ .id = @fromBackingInt(1), .name = "Round 1" },
    .{ .id = @fromBackingInt(2), .name = "Round 2" },
};
const parties = [_]Party{
    .{
        .id = @fromBackingInt(1),
        .label = "Rivera household",
        .round = @fromBackingInt(1),
        .max_plus_ones = 2,
    },
    .{
        .id = @fromBackingInt(2),
        .label = "Gone household",
        .round = @fromBackingInt(1),
        .max_plus_ones = 0,
    },
};

fn testGuest(id: i64, party: i64, name: []const u8, number: ?[]const u8, has_token: bool) Guest {
    return .{
        .id = @fromBackingInt(id),
        .party = @fromBackingInt(party),
        .name = name,
        .is_plus_one = false,
        .phone = if (number) |text| phone.normalize(text).? else null,
        .invited_by = .bride,
        .has_token = has_token,
        .invite_sent = false,
    };
}

fn testCurrent(guests: []const Guest) Current {
    return .{ .rounds = &rounds, .parties = &parties, .guests = guests };
}

test "a list that matches the database plans nothing" {
    const guests = [_]Guest{
        testGuest(1, 1, "Ana Rivera", "(555) 210-1234", true),
        testGuest(2, 1, "Luis Rivera", "555-210-5678", true),
        testGuest(3, 1, "Mia Rivera", null, false),
    };
    var current = testCurrent(&guests);
    current.parties = parties[0..1];
    var rows = example_rows[0..3].*;
    rows[1].plus_ones = 1;
    const result = plan(&rows, &current, &zeros, test_buffers);
    try std.testing.expectEqual(0, result.actions.len);
    try std.testing.expectEqual(0, result.warnings.len);
}

test "changed phones, inviters and limits are set, and a token is added but never changed" {
    var plus_one = testGuest(4, 1, "Jo Park", null, false);
    plus_one.is_plus_one = true;
    plus_one.invited_by = null;
    const guests = [_]Guest{
        testGuest(1, 1, "Ana Rivera", "555-210-0000", true),
        testGuest(2, 1, "Luis Rivera", null, false),
        testGuest(3, 1, "Mia Rivera", null, false),
        plus_one,
        testGuest(5, 1, "Old Name", null, false),
    };
    var rows = example_rows[0..3].*;
    rows[0].invited_by = .groom;
    rows[0].round = "Round 2";
    rows[1].round = "Round 2";
    rows[2].round = "Round 2";
    rows[0].plus_ones = 0;
    const result = plan(&rows, &testCurrent(&guests), &zeros, test_buffers);
    const taken = result.actions;
    try std.testing.expectEqual(6, taken.len);
    try std.testing.expectEqualStrings("Round 2", taken[0].set_party_round.round_name);
    try std.testing.expectEqual(0, taken[1].set_party_max_plus_ones.max_plus_ones);
    try std.testing.expectEqualStrings("+15552101234", taken[2].set_guest_phone.phone.?.slice());
    try std.testing.expectEqual(.groom, taken[3].set_guest_inviter.invited_by);
    // Luis gains a phone, and so a token. Ana keeps hers.
    try std.testing.expectEqualStrings("+15552105678", taken[4].set_guest_phone.phone.?.slice());
    try std.testing.expectEqual(
        @as(state.GuestId, @fromBackingInt(2)),
        taken[5].set_invite_token.guest,
    );
    try std.testing.expectEqual(3, result.warnings.len);
    try std.testing.expectEqual(1, result.warnings[0].limit_below_plus_ones.plus_ones_count);
    try std.testing.expectEqualStrings("Old Name", result.warnings[1].guest_not_in_file.name);
    try std.testing.expectEqualStrings("Gone household", result.warnings[2].party_not_in_file);
}

test "a party with no phone, and a new guest named like a plus-one, are warned about" {
    var plus_one = testGuest(4, 1, "jo park", null, false);
    plus_one.is_plus_one = true;
    plus_one.invited_by = null;
    const guests = [_]Guest{ testGuest(3, 1, "Mia Rivera", null, false), plus_one };
    var current = testCurrent(&guests);
    current.parties = parties[0..1];
    const rows = [_]csv.GuestRow{
        testRow("Round 1", "Rivera household", "Mia Rivera", null, 2),
        testRow("Round 1", "Rivera household", "Jo Park", null, 0),
    };
    const result = plan(&rows, &current, &zeros, test_buffers);
    try std.testing.expectEqual(1, result.actions.len);
    try std.testing.expectEqualStrings("Jo Park", result.actions[0].create_guest.name);
    try std.testing.expectEqual(2, result.warnings.len);
    try std.testing.expectEqualStrings("Rivera household", result.warnings[0].party_without_phone);
    try std.testing.expectEqualStrings("Jo Park", result.warnings[1].plus_one_shares_name.name);
}

test "a row naming a listed guest in another case matches them, and respells their name" {
    const guests = [_]Guest{testGuest(3, 1, "Mia rivera", null, false)};
    var current = testCurrent(&guests);
    current.parties = parties[0..1];
    var rows = [_]csv.GuestRow{testRow("Round 1", "Rivera household", "Mia Rivera", null, 2)};
    var result = plan(&rows, &current, &zeros, test_buffers);
    // One change, and no new guest: the row is Mia.
    try std.testing.expectEqual(1, result.actions.len);
    const respelled = result.actions[0].set_guest_name;
    try std.testing.expectEqual(@as(state.GuestId, @fromBackingInt(3)), respelled.guest);
    try std.testing.expectEqualStrings("Mia Rivera", respelled.name);
    // The file names Mia, so she is not missing from it, and the party's only row has no phone.
    try std.testing.expectEqual(1, result.warnings.len);
    try std.testing.expect(result.warnings[0] == .party_without_phone);
    // The same spelling plans nothing.
    rows[0].name = "Mia rivera";
    result = plan(&rows, &current, &zeros, test_buffers);
    try std.testing.expectEqual(0, result.actions.len);
}

test "a phone changed after the guest was texted is changed, with a warning" {
    var texted = testGuest(1, 1, "Ana Rivera", "555-210-1234", true);
    texted.invite_sent = true;
    const guests = [_]Guest{texted};
    var current = testCurrent(&guests);
    current.parties = parties[0..1];
    var rows = [_]csv.GuestRow{
        testRow("Round 1", "Rivera household", "Ana Rivera", "555-210-9999", 2),
    };
    var result = plan(&rows, &current, &zeros, test_buffers);
    const changed = result.actions[0].set_guest_phone.phone.?;
    try std.testing.expectEqualStrings("+15552109999", changed.slice());
    try std.testing.expectEqual(1, result.warnings.len);
    const warned = result.warnings[0].phone_changed_after_invite;
    try std.testing.expectEqualStrings("Ana Rivera", warned.name);
    // Removing the number leaves nothing to text, so it needs no warning.
    rows[0].phone = null;
    result = plan(&rows, &current, &zeros, test_buffers);
    try std.testing.expectEqual(null, result.actions[0].set_guest_phone.phone);
    try std.testing.expectEqual(1, result.warnings.len);
    try std.testing.expect(result.warnings[0] == .party_without_phone);
}

test "a phone on two listed guests is warned of, naming both, from the file or the database" {
    // Ana moved from Gone household to the Riveras in the file, so she would get a second
    // guest with her phone and a second link. Luis and Sam share a number in the file.
    const guests = [_]Guest{
        testGuest(1, 2, "Ana Rivera", "555-210-1234", true),
        testGuest(2, 2, "Bo Gone", "555-210-4444", true),
        // Cy and Di, both left out of the file, share a number no row has.
        testGuest(3, 2, "Cy Gone", "555-210-7777", true),
        testGuest(4, 2, "Di Gone", "555-210-7777", true),
    };
    var rows = [_]csv.GuestRow{
        testRow("Round 1", "Rivera household", "Ana Rivera", "555-210-1234", 0),
        testRow("Round 1", "Rivera household", "Luis Rivera", "555-210-5678", 0),
        testRow("Round 2", "Sam Okafor", "Sam Okafor", "(555) 210-5678", 0),
    };
    const result = plan(&rows, &testCurrent(&guests), &zeros, test_buffers);
    try std.testing.expectEqual(4, result.warnings.len);
    const shared = result.warnings[0].shared_phone;
    try std.testing.expectEqualStrings("Sam Okafor", shared.name);
    try std.testing.expectEqualStrings("Luis Rivera", shared.with.name);
    try std.testing.expectEqualStrings("Rivera household", shared.with.party);
    try std.testing.expectEqualStrings("Gone household", result.warnings[1].party_not_in_file);
    // Of Gone household's guests only Ana, whose number a row has, is listed by name.
    const moved = result.warnings[2].guest_not_in_file;
    try std.testing.expectEqualStrings("Ana Rivera", moved.name);
    try std.testing.expectEqualStrings("Gone household", moved.party);
    try std.testing.expectEqualStrings("Rivera household", moved.shares_phone_with.?.party);
    const kept = result.warnings[3].shared_phone;
    try std.testing.expectEqualStrings("Di Gone", kept.name);
    try std.testing.expectEqualStrings("Gone household", kept.party);
    try std.testing.expectEqualStrings("Cy Gone", kept.with.name);
}

/// A database for the limit tests, too large for a test's stack.
var limit_rounds: [limits.rounds_max]Round = undefined;
var limit_parties: [limits.parties_max]Party = undefined;
var limit_guests: [limits.guests_max]Guest = undefined;
var limit_names: [limits.guests_max][8]u8 = undefined;
var limit_labels: [limits.parties_max][8]u8 = undefined;

/// `rounds` rounds named `R0`, `R1`, and so on, `parties` parties `P0`, `P1` and so on in
/// round `R0`, and `guests` listed guests `G0`, `G1` and so on in party `P0`, followed by
/// `plus_ones` plus-ones in it, which count toward no limit an import checks.
fn limitCurrent(counts: struct {
    rounds: usize,
    parties: usize,
    guests: usize,
    plus_ones: usize = 0,
}) Current {
    for (limit_rounds[0..counts.rounds], 0..) |*round, index| {
        round.* = .{ .id = @fromBackingInt(@intCast(index + 1)), .name = round_names[index] };
    }
    const labels = limit_labels[0..counts.parties];
    for (limit_parties[0..counts.parties], labels, 0..) |*party, *label, index| {
        party.* = .{
            .id = @fromBackingInt(@intCast(index + 1)),
            .label = std.fmt.bufPrint(label, "P{d}", .{index}) catch unreachable,
            .round = @fromBackingInt(1),
            .max_plus_ones = 0,
        };
    }
    const guests_count = counts.guests + counts.plus_ones;
    const names = limit_names[0..guests_count];
    for (limit_guests[0..guests_count], names, 0..) |*guest, *name, index| {
        guest.* = testGuest(@intCast(index + 1), 1, "", null, false);
        guest.is_plus_one = index >= counts.guests;
        const prefix = if (guest.is_plus_one) "S" else "G";
        guest.name = std.fmt.bufPrint(name, "{s}{d}", .{ prefix, index }) catch unreachable;
    }
    return .{
        .rounds = limit_rounds[0..counts.rounds],
        .parties = limit_parties[0..counts.parties],
        .guests = limit_guests[0 .. counts.guests + counts.plus_ones],
    };
}

const round_names = [_][]const u8{ "R0", "R1", "R2", "R3", "R4", "R5", "R6", "R7", "R8" };

fn expectRefused(result: Plan, problem: Problem) !void {
    try std.testing.expectEqual(0, result.actions.len);
    try std.testing.expectEqual(0, result.warnings.len);
    try std.testing.expectEqual(1, result.errors.len);
    try std.testing.expectEqual(RowError{ .line = 2, .problem = problem }, result.errors[0]);
}

test "a list may bring the rounds to rounds_max, counting the database's, and not past it" {
    const rows = [_]csv.GuestRow{testRow("R8", "P0", "G0", null, 0)};
    const seven = limitCurrent(.{ .rounds = limits.rounds_max - 1, .parties = 1, .guests = 1 });
    try std.testing.expectEqual(0, plan(&rows, &seven, &zeros, test_buffers).errors.len);
    const eight = limitCurrent(.{ .rounds = limits.rounds_max, .parties = 1, .guests = 1 });
    try expectRefused(plan(&rows, &eight, &zeros, test_buffers), .too_many_rounds);
}

test "a list may bring the parties to parties_max, counting the database's, and not past it" {
    const rows = [_]csv.GuestRow{testRow("R0", "New party", "Ana", null, 0)};
    const fewer = limitCurrent(.{ .rounds = 1, .parties = limits.parties_max - 1, .guests = 0 });
    try std.testing.expectEqual(0, plan(&rows, &fewer, &zeros, test_buffers).errors.len);
    const full = limitCurrent(.{ .rounds = 1, .parties = limits.parties_max, .guests = 0 });
    try expectRefused(plan(&rows, &full, &zeros, test_buffers), .too_many_parties);
}

test "a party may reach party_members_max listed, counting those the file leaves out" {
    // The database's party P0 lists G0 to G14 and has eight plus-ones, which are not listed
    // members. A row renaming one of the listed adds a member.
    const rows = [_]csv.GuestRow{testRow("R0", "P0", "Renamed", null, 0)};
    const fewer = limitCurrent(.{
        .rounds = 1,
        .parties = 1,
        .guests = limits.party_members_max - 1,
        .plus_ones = limits.plus_ones_max,
    });
    try std.testing.expectEqual(0, plan(&rows, &fewer, &zeros, test_buffers).errors.len);
    const full = limitCurrent(.{ .rounds = 1, .parties = 1, .guests = limits.party_members_max });
    try expectRefused(plan(&rows, &full, &zeros, test_buffers), .party_too_large);
    // A row naming a guest the party has adds nobody.
    const same = [_]csv.GuestRow{testRow("R0", "P0", "g3", null, 0)};
    try std.testing.expectEqual(0, plan(&same, &full, &zeros, test_buffers).errors.len);
}

test "a list may bring the listed guests to listed_guests_max, and not past it" {
    // Every listed guest is in P0 here, past its own limit, which only new rows are held to.
    // Its eight plus-ones are not listed guests.
    const rows = [_]csv.GuestRow{testRow("R0", "P1", "Ana", null, 0)};
    var fewer = limitCurrent(.{
        .rounds = 1,
        .parties = 2,
        .guests = limits.listed_guests_max - 1,
        .plus_ones = limits.plus_ones_max,
    });
    try std.testing.expectEqual(0, plan(&rows, &fewer, &zeros, test_buffers).errors.len);
    fewer = limitCurrent(.{ .rounds = 1, .parties = 2, .guests = limits.listed_guests_max });
    try expectRefused(plan(&rows, &fewer, &zeros, test_buffers), .too_many_guests);
}

test "renaming a round and a guest of a full database is refused, naming the rows" {
    // The reviewer's case: 8 rounds and a party of 16, and a file of one row that renames the
    // round and the guest, which keeps the old ones.
    const full = limitCurrent(.{
        .rounds = limits.rounds_max,
        .parties = 1,
        .guests = limits.party_members_max,
    });
    var rows = [_]csv.GuestRow{
        testRow("R8", "P0", "G0", null, 0),
        testRow("R8", "P1", "Bo", null, 0),
        testRow("R8", "P0", "Renamed", null, 0),
    };
    rows[1].line = 3;
    rows[2].line = 4;
    const result = plan(&rows, &full, &zeros, test_buffers);
    try std.testing.expectEqual(0, result.actions.len);
    try std.testing.expectEqualSlices(RowError, &.{
        .{ .line = 2, .problem = .too_many_rounds },
        .{ .line = 4, .problem = .party_too_large },
    }, result.errors);
}

/// The model the import fuzz target applies plans to, too large for a stack.
var fuzz_model: model.Model = undefined;
var fuzz_current: model.Model.ImportBuffers = undefined;

const fuzz_rounds = [_][]const u8{ "Round 1", "Round 2", "Round 3" };
const fuzz_parties = [_][]const u8{ "P0", "P1", "P2", "P3", "P4" };
const fuzz_names = [_][]const u8{ "Ana", "Bo", "Cy", "Di", "Ed" };
const fuzz_phones = [_][]const u8{ "555-210-0001", "555-210-0002", "555-210-0003" };

/// A guest list the fuzzer chose, valid as `csv.parseGuestList` would return it.
fn fuzzRows(
    smith: *std.testing.Smith,
    rows: *[fuzz_parties.len * fuzz_names.len]csv.GuestRow,
) []const csv.GuestRow {
    var count: usize = 0;
    for (fuzz_parties) |party| {
        if (!smith.value(bool)) continue;
        const round = fuzz_rounds[smith.index(fuzz_rounds.len)];
        for (fuzz_names) |name| {
            if (!smith.value(bool)) continue;
            rows[count] = .{
                .line = @intCast(count + 2),
                .round = round,
                .party = party,
                .name = name,
                .phone = if (smith.value(
                    bool,
                )) phone.normalize(fuzz_phones[smith.index(fuzz_phones.len)]).? else null,
                .invited_by = smith.value(state.Inviter),
                // Five names allowed one each stay within `plus_ones_max`.
                .plus_ones = smith.valueRangeAtMost(u8, 0, 1),
            };
            count += 1;
        }
    }
    return rows[0..count];
}

fn planFuzz(rows: []const csv.GuestRow, random: *const [32]u8) Plan {
    const current = fuzz_model.importCurrent(&fuzz_current);
    return plan(rows, &current, random, test_buffers);
}

const fuzz_corpus: []const []const u8 = &.{
    // P0 in Round 1 with Ana, who may bring one, and Bo, with no phone, and P1 in Round 2 with
    // Cy. The second list moves P0 to Round 2, gives Bo a phone and Ana no plus-one, so the
    // one the test added is over the limit, and leaves P1 out.
    state.fuzzInput(&[_]state.FuzzChoice{.{ .bytes = &@as([32]u8, @splat(7)) }} ++
        fuzzListInput(&.{
            .{ .round = 0, .names = &.{
                .{ .phone = 0, .plus_ones = 1 },
                .{ .invited_by = .groom },
                null,
                null,
                null,
            } },
            .{ .round = 1, .names = &.{ null, null, .{ .phone = 1 }, null, null } },
            null,
            null,
            null,
        }) ++ fuzzListInput(&.{
        .{ .round = 1, .names = &.{
            .{ .phone = 0 },
            .{ .phone = 2, .invited_by = .groom },
            null,
            null,
            null,
        } },
        null,
        null,
        null,
        null,
    })),
};

/// One party of a hand-written list for `fuzzRows`: its round in `fuzz_rounds`, and for each
/// of `fuzz_names` its row, or null to leave the name out.
const FuzzListParty = struct { round: u64, names: []const ?FuzzListRow };
const FuzzListRow = struct {
    /// An index in `fuzz_phones`, or null for no phone.
    phone: ?u64 = null,
    invited_by: state.Inviter = .bride,
    plus_ones: u64 = 0,
};

/// the choices that make `fuzzRows` read `list`, one for each of `fuzz_parties`, null to
/// leave it out.
fn fuzzListInput(comptime list: []const ?FuzzListParty) []const state.FuzzChoice {
    comptime {
        assert(list.len == fuzz_parties.len);
        var choices: []const state.FuzzChoice = &.{};
        for (list) |maybe| {
            const party = maybe orelse {
                choices = choices ++ &[_]state.FuzzChoice{.{ .int = 0 }};
                continue;
            };
            assert(party.names.len == fuzz_names.len);
            choices = choices ++ &[_]state.FuzzChoice{ .{ .int = 1 }, .{ .int = party.round } };
            for (party.names) |maybe_row| {
                const row = maybe_row orelse {
                    choices = choices ++ &[_]state.FuzzChoice{.{ .int = 0 }};
                    continue;
                };
                const phone_choices: []const state.FuzzChoice = if (row.phone) |index|
                    &.{ .{ .int = 1 }, .{ .int = index } }
                else
                    &.{.{ .int = 0 }};
                choices = choices ++ &[_]state.FuzzChoice{.{ .int = 1 }} ++ phone_choices ++
                    &[_]state.FuzzChoice{
                        .{ .int = @backingInt(row.invited_by) },
                        .{ .int = row.plus_ones },
                    };
            }
        }
        return choices;
    }
}

test "fuzz: applying a plan and planning again yields no actions, and no plan deletes" {
    try std.testing.fuzz({}, checkIdempotent, .{ .corpus = fuzz_corpus });
}

fn checkIdempotent(_: void, smith: *std.testing.Smith) !void {
    fuzz_model.reset();
    var random: [32]u8 = undefined;
    smith.bytes(&random);
    var rows_buffer: [fuzz_parties.len * fuzz_names.len]csv.GuestRow = undefined;
    // A first list, a plus-one added to each party, then a second list.
    const first = planFuzz(fuzzRows(smith, &rows_buffer), &random);
    try expectNoDeletes(first.actions);
    fuzz_model.applyAll(first.actions);
    for (fuzz_parties) |label| {
        const party = fuzz_model.findParty(label) orelse continue;
        fuzz_model.apply(
            &.{
                .add_plus_one = .{
                    .party = party,
                    .name = "Plus One",
                    .dietary = .none,
                    .at = time.timestamp_min,
                },
            },
        );
    }
    random[0] +%= 1;
    const rows = fuzzRows(smith, &rows_buffer);
    const second = planFuzz(rows, &random);
    try expectNoDeletes(second.actions);
    fuzz_model.applyAll(second.actions);
    try std.testing.expectEqual(0, planFuzz(rows, &random).actions.len);
}

fn expectNoDeletes(taken: []const Action) !void {
    for (taken) |action| switch (action) {
        .create_round,
        .create_party,
        .set_party_round,
        .set_party_max_plus_ones,
        .create_guest,
        .set_guest_name,
        .set_guest_phone,
        .set_guest_inviter,
        .set_invite_token,
        => {},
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
        .set_round_dates,
        .mark_invite_sent,
        .clear_invite_sent,
        .claim_email,
        .mark_email_sent,
        .record_email_failure,
        .set_aside_email,
        .record_provider_failure,
        .retry_email,
        => return error.TestUnexpectedAction,
    };
}
