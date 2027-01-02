//! The domain types every decision shares: ids, the enums the schema defines, a round and
//! the state it is in, and a party with its members as `db/load.zig` reads them.

const std = @import("std");
const assert = std.debug.assert;
const limits = @import("limits.zig");
const time = @import("time.zig");
const email_address = @import("email_address.zig");
const EmailAddress = email_address.EmailAddress;

const Timestamp = time.Timestamp;

// Each table's identity column, as its own type so one cannot stand in for another. Postgres
// numbers them from 1.
pub const RoundId = enum(i64) { _ };
pub const PartyId = enum(i64) { _ };
pub const GuestId = enum(i64) { _ };
pub const SessionId = enum(i64) { _ };
pub const LoginCodeId = enum(i64) { _ };
pub const OutboxId = enum(i64) { _ };

/// `rsvp_status`.
pub const Rsvp = enum { pending, yes, no };
/// `dietary`.
pub const Dietary = enum { none, gluten_free, vegetarian };
/// `inviter`: whose guest this is, and so whose phone texts them.
pub const Inviter = enum { bride, groom };
/// `email_kind`.
pub const EmailKind = enum { claim_confirmation, login_code };

/// Who asks for a change. The operator answers for a party after its round has closed, so a
/// rule about the round binds guests only.
pub const Actor = enum { guest, operator };

/// An invite round's dates. Its parties share one RSVP window.
pub const Round = struct {
    /// Null until the round is opened. Its links do not work before this.
    opens_at: ?Timestamp,
    /// The end of the RSVP-by day, stored as UTC. Null while no deadline is set.
    rsvp_closes_at: ?Timestamp,

    pub const Phase = enum {
        /// Its guests see nothing, and their links do not work.
        not_opened,
        /// Its guests set up their invitations and edit their RSVPs.
        open,
        /// Its guests see their answers read-only.
        closed,
    };

    /// A round is open from `opens_at`, inclusive, through `rsvp_closes_at`, inclusive: that
    /// is the last second of the RSVP-by day.
    pub fn phase(round: Round, now: Timestamp) Phase {
        const opens_at = round.opens_at orelse return .not_opened;
        if (now.before(opens_at)) return .not_opened;
        const closes_at = round.rsvp_closes_at orelse return .open;
        if (closes_at.before(now)) return .closed;
        return .open;
    }
};

/// Why a change to a party is refused because of its round.
pub const RoundRefusal = enum { round_not_open, round_closed };

/// Guests edit their party only while its round is open. The operator answers for a party
/// whatever its round's state, such as for a guest who phones after the round closed.
pub fn roundRefusal(round: Round, actor: Actor, now: Timestamp) ?RoundRefusal {
    return switch (actor) {
        .operator => null,
        .guest => switch (round.phase(now)) {
            .not_opened => .round_not_open,
            .open => null,
            .closed => .round_closed,
        },
    };
}

/// Whether two names in one party are the same person's: equal ignoring ASCII case, so
/// "ana rivera" matches "Ana Rivera". It is the one rule for every name in a party: a guest
/// list may not list two matching names in a party, and a plus-one's name may not match
/// another member's. Both names come from `forms.parseText`, which owns trimming, so they
/// have no leading or trailing space, Unicode or ASCII, to compare.
pub fn namesMatch(name: []const u8, other: []const u8) bool {
    return std.ascii.eqlIgnoreCase(name, other);
}

test "names match ignoring ASCII case and nothing else" {
    try std.testing.expect(namesMatch("Ana Rivera", "ana RIVERA"));
    try std.testing.expect(!namesMatch("Ana Rivera", "Ana  Rivera"));
    try std.testing.expect(!namesMatch("Ana Rivera", "Ana Riviera"));
    try std.testing.expect(!namesMatch("Ána", "ána")); // Only ASCII letters fold.
    try std.testing.expect(namesMatch("Ána", "Ána"));
}

/// One guest of a party: a listed member from the import, or a plus-one the party added.
pub const Member = struct {
    id: GuestId,
    name: []const u8,
    is_plus_one: bool,
    rsvp: Rsvp,
    dietary: Dietary,
    email: ?EmailAddress,
    /// Set once a code was accepted for this email. The email is fixed from then on.
    email_verified: bool,

    pub fn assertValid(member: *const Member) void {
        assert(member.name.len > 0);
        assert(member.name.len <= limits.name_bytes_max);
        if (member.is_plus_one) assert(member.rsvp == .yes);
        if (member.is_plus_one) assert(member.email == null);
        if (member.email_verified) assert(member.email != null);
    }
};

/// A party as a decision about it needs it, its row locked by the loader.
pub const Party = struct {
    id: PartyId,
    round: Round,
    max_plus_ones: u8,
    /// Listed members and plus-ones, in any order.
    members: []const Member,

    pub fn assertValid(party: *const Party) void {
        assert(party.members.len <= limits.party_guests_max);
        assert(party.max_plus_ones <= limits.plus_ones_max);
        for (party.members) |*each| each.assertValid();
    }

    pub fn member(party: *const Party, id: GuestId) ?*const Member {
        for (party.members) |*candidate| {
            if (candidate.id == id) return candidate;
        }
        return null;
    }

    /// The listed member with `id`, or null when the party has none: a plus-one, a guest of
    /// another party and an id nobody has are all not one.
    pub fn listedMember(party: *const Party, id: GuestId) ?*const Member {
        const found = party.member(id) orelse return null;
        return if (found.is_plus_one) null else found;
    }

    /// The listed member whose name matches `name` by `namesMatch`, as an operator command
    /// names a guest. The command parses `name` with `forms.parseText` first. A party lists
    /// no two matching names, so there is one at most.
    pub fn listedNamed(party: *const Party, name: []const u8) ?*const Member {
        assert(name.len > 0 and name.len <= limits.name_bytes_max);
        for (party.members) |*candidate| {
            if (!candidate.is_plus_one and namesMatch(candidate.name, name)) return candidate;
        }
        return null;
    }

    /// The plus-one with `id`, or null when the party has none.
    pub fn plusOne(party: *const Party, id: GuestId) ?*const Member {
        const found = party.member(id) orelse return null;
        return if (found.is_plus_one) found else null;
    }

    pub fn plusOnesCount(party: *const Party) u8 {
        var count: u8 = 0;
        for (party.members) |*candidate| count += @intFromBool(candidate.is_plus_one);
        assert(count <= limits.party_guests_max);
        return count;
    }

    pub fn listedCount(party: *const Party) u8 {
        return @intCast(party.members.len - party.plusOnesCount());
    }
};

test "an operator names a listed member in any ASCII case, and never a plus-one" {
    const members = [_]Member{
        .{
            .id = @fromBackingInt(1),
            .name = "Ana Rivera",
            .is_plus_one = false,
            .rsvp = .pending,
            .dietary = .none,
            .email = null,
            .email_verified = false,
        },
        .{
            .id = @fromBackingInt(2),
            .name = "Jo Park",
            .is_plus_one = true,
            .rsvp = .yes,
            .dietary = .none,
            .email = null,
            .email_verified = false,
        },
    };
    const party: Party = .{
        .id = @fromBackingInt(1),
        .round = .{ .opens_at = null, .rsvp_closes_at = null },
        .max_plus_ones = 1,
        .members = &members,
    };
    const ana: GuestId = @fromBackingInt(1);
    try std.testing.expectEqual(ana, party.listedNamed("ana RIVERA").?.id);
    try std.testing.expectEqual(null, party.listedNamed("Jo Park"));
    try std.testing.expectEqual(null, party.listedNamed("Ana Riviera"));
}

test "a round is not opened until opens_at, then open through rsvp_closes_at" {
    const opens = time.startOfEventDay(.{ .year = 2027, .month = 1, .day = 10 });
    const closes = time.endOfEventDay(.{ .year = 2027, .month = 4, .day = 14 });
    const round: Round = .{ .opens_at = opens, .rsvp_closes_at = closes };
    try std.testing.expectEqual(.not_opened, round.phase(opens.plus(-1)));
    try std.testing.expectEqual(.open, round.phase(opens));
    try std.testing.expectEqual(.open, round.phase(closes));
    try std.testing.expectEqual(.closed, round.phase(closes.plus(1)));
}

test "a round without opens_at is never open, and one without a deadline never closes" {
    const opens = time.startOfEventDay(.{ .year = 2027, .month = 1, .day = 10 });
    const late = time.timestamp_max;
    const unopened: Round = .{ .opens_at = null, .rsvp_closes_at = opens };
    try std.testing.expectEqual(.not_opened, unopened.phase(late));
    const endless: Round = .{ .opens_at = opens, .rsvp_closes_at = null };
    try std.testing.expectEqual(.open, endless.phase(late));
}

// Values for fuzz tests, shared by every decision's target.

/// The year the fuzz targets' timestamps fall in, so rounds open and close around them.
const fuzz_year_start = time.startOfUtcDay(.{ .year = 2027, .month = 1, .day = 1 });

pub fn fuzzTimestamp(smith: *std.testing.Smith) Timestamp {
    return fuzz_year_start.plus(smith.valueRangeAtMost(i64, 0, 365 * std.time.us_per_day));
}

pub fn fuzzRound(smith: *std.testing.Smith) Round {
    return .{
        .opens_at = if (smith.value(bool)) fuzzTimestamp(smith) else null,
        .rsvp_closes_at = if (smith.value(bool)) fuzzTimestamp(smith) else null,
    };
}

/// An id from a small range, so ids in one state collide often.
pub fn fuzzId(comptime Id: type, smith: *std.testing.Smith) Id {
    return @fromBackingInt(smith.valueRangeAtMost(i64, 1, 8));
}

/// A name as `forms.parseText` returns one: one to `name_bytes_max` bytes of printable
/// ASCII, with no space at either end.
pub fn fuzzName(smith: *std.testing.Smith, buffer: *[limits.name_bytes_max]u8) []const u8 {
    const bytes = buffer[0..smith.slice(buffer)];
    for (bytes) |*c| {
        if (c.* < 0x20 or c.* >= 0x7f) c.* = 'a';
    }
    const name = std.mem.trim(u8, bytes, " ");
    if (name.len == 0) return "A";
    return name;
}

pub const FuzzParty = struct {
    members: [limits.party_guests_max]Member,
    names: [limits.party_guests_max][limits.name_bytes_max]u8,
};

/// A party with members the fuzzer chose. Its members point into `storage`.
pub fn fuzzParty(smith: *std.testing.Smith, storage: *FuzzParty) Party {
    const count = smith.valueRangeAtMost(u8, 0, limits.party_guests_max);
    var plus_ones: u8 = 0;
    for (storage.members[0..count], storage.names[0..count], 0..) |*member, *name, index| {
        const is_plus_one = plus_ones < limits.plus_ones_max and smith.value(bool);
        plus_ones += @intFromBool(is_plus_one);
        const verified = !is_plus_one and smith.value(bool);
        member.* = .{
            .id = @fromBackingInt(@as(i64, @intCast(index + 1))),
            .name = fuzzName(smith, name),
            .is_plus_one = is_plus_one,
            .rsvp = if (is_plus_one) .yes else smith.value(Rsvp),
            .dietary = smith.value(Dietary),
            .email = if (verified or (!is_plus_one and smith.value(
                bool,
            ))) fuzzEmail(smith) else null,
            .email_verified = verified,
        };
    }
    const party: Party = .{
        .id = fuzzId(PartyId, smith),
        .round = fuzzRound(smith),
        .max_plus_ones = smith.valueRangeAtMost(u8, 0, limits.plus_ones_max),
        .members = storage.members[0..count],
    };
    party.assertValid();
    return party;
}

/// One of a few addresses, so they collide often.
pub fn fuzzEmail(smith: *std.testing.Smith) EmailAddress {
    const addresses = [_][]const u8{ "a@example.com", "b@example.com", "c@example.com" };
    return email_address.normalize(addresses[smith.index(addresses.len)]).address;
}

/// One choice a fuzz test reads, for writing corpus entries by hand.
pub const FuzzChoice = union(enum) {
    /// `Smith.eos`: true ends the input.
    eos: bool,
    /// `Smith.value` of a bool, an unsigned integer or an enum, and `Smith.index`.
    int: u64,
    /// `Smith.valueRangeAtMost` of a signed integer, which reads the value plus 2^63.
    signed: i64,
    /// `Smith.bytes`, which reads exactly as many bytes as it fills.
    bytes: []const u8,
    /// `Smith.slice`: a little-endian u32 length, then the bytes.
    slice: []const u8,
};

/// Smith input that makes a fuzz test read `choices` in order. A choice that is out of range
/// for its read becomes the read's smallest value, and so does every read after the end.
pub fn fuzzInput(comptime choices: []const FuzzChoice) []const u8 {
    comptime var len: usize = 0;
    inline for (choices) |choice| len += switch (choice) {
        .eos => 1,
        .int, .signed => 8,
        .bytes => |bytes| bytes.len,
        .slice => |bytes| 4 + bytes.len,
    };
    const result = comptime result: {
        @setEvalBranchQuota(100_000);
        var buffer: [len]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buffer);
        for (choices) |choice| switch (choice) {
            .eos => |end| w.writeByte(@intFromBool(end)) catch unreachable,
            .int => |int| w.writeInt(u64, int, .little) catch unreachable,
            .signed => |int| {
                const offset: u64 = @bitCast(int -% std.math.minInt(i64));
                w.writeInt(u64, offset, .little) catch unreachable;
            },
            .bytes => |bytes| w.writeAll(bytes) catch unreachable,
            .slice => |bytes| {
                w.writeInt(u32, @intCast(bytes.len), .little) catch unreachable;
                w.writeAll(bytes) catch unreachable;
            },
        };
        break :result buffer;
    };
    return &result;
}

/// The choices that make `fuzzTimestamp` read the start of day `day` of 2027, counting
/// January 1 as day 0.
pub fn fuzzDay(comptime day: i64) FuzzChoice {
    return .{ .signed = day * std.time.us_per_day };
}

/// The choices that make `fuzzRound` read a round that opened on January 1, 2027 and has no
/// RSVP-by date, so every later `fuzzTimestamp` falls in it.
pub const fuzz_open_round: []const FuzzChoice = &.{ .{ .int = 1 }, fuzzDay(0), .{ .int = 0 } };

/// The choices that make `fuzzParty` read party 1 in `fuzz_open_round`: pending listed
/// members named `listed`, with no email and no dietary need, then plus-ones named
/// `plus_ones`, and a limit of `max_plus_ones`. Member `n`, counting from 1, has id `n`.
pub fn fuzzPartyInput(comptime party: struct {
    listed: []const []const u8,
    plus_ones: []const []const u8 = &.{},
    max_plus_ones: u8,
}) []const FuzzChoice {
    comptime {
        assert(party.plus_ones.len <= limits.plus_ones_max);
        var choices: []const FuzzChoice = &.{.{ .int = party.listed.len + party.plus_ones.len }};
        for (party.listed) |name| choices = choices ++ &[_]FuzzChoice{
            .{ .int = 0 }, .{ .int = 0 }, .{ .slice = name }, .{ .int = 0 }, .{ .int = 0 },
            .{ .int = 0 },
        };
        for (party.plus_ones) |name| choices = choices ++ &[_]FuzzChoice{
            .{ .int = 1 }, .{ .slice = name }, .{ .int = 0 },
        };
        return choices ++ &[_]FuzzChoice{.{ .signed = 1 }} ++ fuzz_open_round ++
            &[_]FuzzChoice{.{ .int = party.max_plus_ones }};
    }
}

test "fuzzPartyInput writes the party fuzzParty reads" {
    const input = comptime fuzzInput(fuzzPartyInput(.{
        .listed = &.{ "Ana", "Bo" },
        .plus_ones = &.{"Sam"},
        .max_plus_ones = 2,
    }) ++ &[_]FuzzChoice{fuzzDay(30)});
    var smith: std.testing.Smith = .{ .in = input };
    var storage: FuzzParty = undefined;
    const party = fuzzParty(&smith, &storage);
    try std.testing.expectEqual(3, party.members.len);
    try std.testing.expectEqualStrings("Bo", party.members[1].name);
    try std.testing.expect(!party.members[1].is_plus_one and party.members[1].email == null);
    try std.testing.expectEqualStrings("Sam", party.members[2].name);
    try std.testing.expect(party.members[2].is_plus_one);
    try std.testing.expectEqual(2, party.max_plus_ones);
    const now = fuzzTimestamp(&smith);
    try std.testing.expectEqual(.open, party.round.phase(now));
    try std.testing.expectEqual(
        time.startOfUtcDay(.{ .year = 2027, .month = 1, .day = 31 }),
        now,
    );
}

test "fuzzInput writes what Smith reads" {
    const input = comptime fuzzInput(&.{
        .{ .int = 3 },
        .{ .signed = 5 },
        .{ .slice = "ab" },
        .{ .eos = false },
        .{ .bytes = "xyz" },
    });
    var smith: std.testing.Smith = .{ .in = input };
    try std.testing.expectEqual(3, smith.value(u8));
    try std.testing.expectEqual(5, smith.valueRangeAtMost(i64, 0, 9));
    var buffer: [4]u8 = undefined;
    try std.testing.expectEqualStrings("ab", buffer[0..smith.slice(&buffer)]);
    try std.testing.expect(!smith.eos());
    var three: [3]u8 = undefined;
    smith.bytes(&three);
    try std.testing.expectEqualStrings("xyz", &three);
    try std.testing.expect(smith.eos());
}
