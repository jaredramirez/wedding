//! A guest's invite link: `GET /i/:token` shows it, and `POST /i/:token` attaches an email,
//! signs the guest in with an unverified session, and queues the confirmation.
//!
//! A link works once its round has opened, and keeps working after the round closes, so a
//! guest who never set up their invitation can still get in and see their answers. A link in
//! an unopened round gets the same response as a link nobody has.

const std = @import("std");
const assert = std.debug.assert;
const actions = @import("actions.zig");
const limits = @import("limits.zig");
const login = @import("login.zig");
const rate_limit = @import("rate_limit.zig");
const state = @import("state.zig");
const time = @import("time.zig");
const token = @import("token.zig");
const EmailAddress = @import("email_address.zig").EmailAddress;

const Timestamp = time.Timestamp;

/// The listed guest whose token is in the link.
pub const Guest = struct {
    id: state.GuestId,
    name: []const u8,
    round: state.Round,
    has_email: bool,
};

pub const ViewOutcome = union(enum) {
    /// No guest has the token, or their round has not opened.
    not_found,
    /// The guest has an email: the page says so, never shows it, and offers the sign-in form.
    already_set_up,
    /// The page asks for the guest's email.
    invitation: struct { name: []const u8 },
};

/// What `GET /i/:token` shows. It changes nothing, because message apps fetch a link to
/// build its preview.
pub fn decideView(guest: ?Guest, now: Timestamp) ViewOutcome {
    const found = guest orelse return .not_found;
    assert(found.name.len > 0);
    return switch (found.round.phase(now)) {
        .not_opened => .not_found,
        .open, .closed => if (found.has_email) .already_set_up else .{ .invitation = .{
            .name = found.name,
        } },
    };
}

pub const State = struct {
    guest: ?Guest,
    /// The guest who has the submitted email, if anyone does.
    email_owner: ?state.GuestId,
    counts: rate_limit.Counts,
};

pub const Input = struct {
    email: EmailAddress,
    /// The client's IP, from `X-Forwarded-For`.
    ip: []const u8,
};

pub const Outcome = union(enum) {
    /// The email is attached and the guest signed in; the cookie holds this token.
    claimed: token.SessionToken,
    not_found,
    /// The guest already has an email, which this does not replace.
    already_set_up,
    /// Another guest has the email.
    email_taken,
    rate_limited,

    pub fn isRefusal(outcome: Outcome) bool {
        return outcome != .claimed;
    }
};

pub const Decision = actions.Decision(Outcome);

/// `POST /i/:token`. `random` becomes the session token.
pub fn decide(
    claim: *const State,
    input: *const Input,
    now: Timestamp,
    random: *const [token.session_token_random_bytes]u8,
) Decision {
    assert(input.ip.len <= limits.ip_bytes_max);
    const guest = claim.guest orelse return .refuse(.not_found);
    switch (decideView(guest, now)) {
        .not_found => return .refuse(.not_found),
        .already_set_up => return .refuse(.already_set_up),
        .invitation => {},
    }
    if (claim.email_owner) |owner| {
        // The guest has no email, so the owner is someone else.
        assert(owner != guest.id);
        return .refuse(.email_taken);
    }
    if (!rate_limit.allowsConfirmation(claim.counts)) return .refuse(.rate_limited);
    const session = token.sessionToken(random);
    var decision: Decision = .{ .outcome = .{ .claimed = session } };
    decision.add(.{ .set_email = .{ .guest = guest.id, .email = input.email } });
    decision.add(
        login.createSession(
            .{ .guest = guest.id, .token = session, .verified = false, .now = now },
        ),
    );
    decision.add(.{ .queue_email = .{
        .kind = .claim_confirmation,
        .to = input.email,
        .requested_ip = input.ip,
        .code = null,
        .at = now,
    } });
    assert(decision.actions_count == 3);
    return decision;
}

const email_address = @import("email_address.zig");

const opens = time.startOfEventDay(.{ .year = 2027, .month = 1, .day = 10 });
const closes = time.endOfEventDay(.{ .year = 2027, .month = 4, .day = 14 });
const open_round: state.Round = .{ .opens_at = opens, .rsvp_closes_at = closes };
const test_now = opens.plus(std.time.us_per_day);
const ana: Guest = .{
    .id = @fromBackingInt(7),
    .name = "Ana Rivera",
    .round = open_round,
    .has_email = false,
};
const zeros: [32]u8 = @splat(0);

fn testInput() Input {
    return .{ .email = email_address.normalize("ana@example.com").address, .ip = "203.0.113.9" };
}

test "a link shows its guest's name until they have an email, from the round's opening on" {
    try std.testing.expectEqualStrings("Ana Rivera", decideView(ana, test_now).invitation.name);
    try std.testing.expectEqualStrings(
        "Ana Rivera",
        decideView(ana, closes.plus(1)).invitation.name,
    );
    try std.testing.expectEqual(.not_found, decideView(ana, opens.plus(-1)));
    try std.testing.expectEqual(.not_found, decideView(null, test_now));
    var claimed = ana;
    claimed.has_email = true;
    try std.testing.expectEqual(.already_set_up, decideView(claimed, test_now));
}

test "a claim attaches the email, signs in unverified and queues the confirmation" {
    const input = testInput();
    const decision = decide(
        &.{ .guest = ana, .email_owner = null, .counts = .{} },
        &input,
        test_now,
        &zeros,
    );
    // 32 zero bytes are 43 `A`s in base64url, and their SHA-256 is from `sha256sum`.
    try std.testing.expectEqualStrings(
        "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA",
        decision.outcome.claimed.slice(),
    );
    var hash: token.Hash = undefined;
    _ = try std.fmt.hexToBytes(
        &hash.bytes,
        "0f007385b6f9d4b7eeb2748605afe1a984a0a3bfa3f014d09e2a784ce9e5cd1a",
    );
    const taken = decision.slice();
    try std.testing.expectEqual(3, taken.len);
    try std.testing.expectEqual(ana.id, taken[0].set_email.guest);
    try std.testing.expectEqualStrings("ana@example.com", taken[0].set_email.email.slice());
    const session = taken[1].create_session;
    try std.testing.expectEqual(ana.id, session.guest);
    try std.testing.expect(session.token_hash.eql(hash));
    try std.testing.expect(!session.verified);
    try std.testing.expectEqual(test_now, session.created_at);
    try std.testing.expectEqual(test_now.plus(180 * std.time.us_per_day), session.expires_at);
    const email = taken[2].queue_email;
    try std.testing.expectEqual(.claim_confirmation, email.kind);
    try std.testing.expectEqualStrings("ana@example.com", email.to.slice());
    try std.testing.expectEqualStrings("203.0.113.9", email.requested_ip);
    try std.testing.expectEqual(null, email.code);
}

test "a claim still works after the round closes" {
    const input = testInput();
    const decision = decide(
        &.{ .guest = ana, .email_owner = null, .counts = .{} },
        &input,
        closes.plus(1),
        &zeros,
    );
    try std.testing.expect(decision.outcome == .claimed);
}

test "a claim is refused for an unopened round, a set-up guest, a taken email and too many emails" {
    const input = testInput();
    var claim: State = .{ .guest = ana, .email_owner = null, .counts = .{} };
    try std.testing.expectEqual(.not_found, decide(&claim, &input, opens.plus(-1), &zeros).outcome);
    claim.guest = null;
    try std.testing.expectEqual(.not_found, decide(&claim, &input, test_now, &zeros).outcome);
    claim.guest = ana;
    claim.guest.?.has_email = true;
    try std.testing.expectEqual(.already_set_up, decide(&claim, &input, test_now, &zeros).outcome);
    claim.guest = ana;
    claim.email_owner = @fromBackingInt(8);
    try std.testing.expectEqual(.email_taken, decide(&claim, &input, test_now, &zeros).outcome);
    claim.email_owner = null;
    claim.counts.ip_emails = 10;
    try std.testing.expectEqual(.rate_limited, decide(&claim, &input, test_now, &zeros).outcome);
    claim.counts.ip_emails = 9;
    try std.testing.expect(decide(&claim, &input, test_now, &zeros).outcome == .claimed);
}

/// The random bytes every hand-written input uses.
const fuzz_random: [32]u8 = @splat(7);

const fuzz_corpus: []const []const u8 = &.{
    // An unclaimed guest in an open round claims, with no limit reached.
    fuzzClaimInput(.{}),
    // Another guest has the email.
    fuzzClaimInput(.{ .email_taken = true }),
    // The IP has sent `ip_emails.count_max` emails in the hour.
    fuzzClaimInput(.{ .ip_emails = rate_limit.ip_emails.count_max }),
    // The guest already has an email.
    fuzzClaimInput(.{ .has_email = true }),
};

/// Guest 1, "Ana", in an open round on day 30. Guest 2 owns the email when `email_taken`.
fn fuzzClaimInput(comptime options: struct {
    has_email: bool = false,
    email_taken: bool = false,
    ip_emails: u32 = 0,
}) []const u8 {
    const owner: []const state.FuzzChoice = if (options.email_taken)
        &.{ .{ .int = 1 }, .{ .signed = 2 } }
    else
        &.{.{ .int = 0 }};
    return state.fuzzInput(&[_]state.FuzzChoice{
        state.fuzzDay(30), .{ .int = 0 }, .{ .signed = 1 }, .{ .slice = "Ana" },
    } ++ state.fuzz_open_round ++ &[_]state.FuzzChoice{
        .{ .int = @intFromBool(options.has_email) },
    } ++ owner ++ &[_]state.FuzzChoice{
        .{ .int = 0 }, .{ .int = 0 }, .{ .int = options.ip_emails }, .{ .bytes = &fuzz_random },
    });
}

test "fuzz: any claim state and input returns an outcome, and a refusal carries no actions" {
    try std.testing.fuzz({}, checkClaim, .{ .corpus = fuzz_corpus });
}

fn checkClaim(_: void, smith: *std.testing.Smith) !void {
    const fuzz_now = state.fuzzTimestamp(smith);
    var name_buffer: [limits.name_bytes_max]u8 = undefined;
    const guest: ?Guest = if (smith.value(bool)) null else .{
        .id = state.fuzzId(state.GuestId, smith),
        .name = state.fuzzName(smith, &name_buffer),
        .round = state.fuzzRound(smith),
        .has_email = smith.value(bool),
    };
    var owner: ?state.GuestId = if (smith.value(bool)) state.fuzzId(state.GuestId, smith) else null;
    if (guest != null and owner == guest.?.id) owner = null;
    const claim: State = .{
        .guest = guest,
        .email_owner = owner,
        .counts = rate_limit.fuzzCounts(smith),
    };
    var random: [32]u8 = undefined;
    smith.bytes(&random);
    const input: Input = .{
        .email = email_address.normalize("a@b.co").address,
        .ip = "198.51.100.1",
    };
    _ = decideView(guest, fuzz_now);
    const decision = decide(&claim, &input, fuzz_now, &random);
    if (decision.outcome.isRefusal()) try std.testing.expectEqual(0, decision.actions_count);
    if (!decision.outcome.isRefusal()) try std.testing.expectEqual(3, decision.actions_count);
}
