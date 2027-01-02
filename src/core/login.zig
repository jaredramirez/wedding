//! Signing in with an email and a code, and which sessions count as signed in.
//!
//! Only a guest's newest code is valid: requesting another ends the earlier ones, whether or
//! not they have expired. A code lasts 10 minutes and allows 5 wrong attempts. The first code
//! accepted for a guest verifies their email, which is fixed from then on, and revokes their
//! unverified sessions, so the device that used the link needs a code once too.
//!
//! A guest whose round has not opened is treated as unknown, at login and when their session
//! loads, so they see nothing until the round opens.

const std = @import("std");
const assert = std.debug.assert;
const actions = @import("actions.zig");
const forms = @import("forms.zig");
const limits = @import("limits.zig");
const rate_limit = @import("rate_limit.zig");
const state = @import("state.zig");
const time = @import("time.zig");
const token = @import("token.zig");
const EmailAddress = @import("email_address.zig").EmailAddress;

const Timestamp = time.Timestamp;

pub const session_lifetime_us: i64 = 180 * std.time.us_per_day;
pub const code_lifetime_us: i64 = 10 * std.time.us_per_min;
/// How stale `sessions.last_seen_at` may get before a request updates it, so a guest who
/// keeps using the site writes it at most once an hour.
pub const session_seen_interval_us: i64 = std.time.us_per_hour;

pub const SessionOptions = struct {
    guest: state.GuestId,
    token: token.SessionToken,
    verified: bool,
    now: Timestamp,
};

/// A new session for `options.token`, as the claim and a code create them.
pub fn createSession(options: SessionOptions) actions.Action {
    return .{ .create_session = .{
        .guest = options.guest,
        .token_hash = token.sessionTokenHash(options.token),
        .verified = options.verified,
        .created_at = options.now,
        .expires_at = options.now.plus(session_lifetime_us),
    } };
}

/// A session as the request's cookie names it.
pub const Session = struct {
    id: state.SessionId,
    guest: state.GuestId,
    verified: bool,
    expires_at: Timestamp,
    revoked: bool,
    last_seen_at: Timestamp,
    /// The guest's party, which every RSVP route edits.
    party: state.PartyId,
    /// The round of the guest's party.
    round: state.Round,
};

/// Whether `session` signs its guest in. A session in a round that has not opened is not,
/// and it is left alone, so it signs the guest in again once the round opens.
fn isSignedIn(session: *const Session, now: Timestamp) bool {
    if (session.revoked) return false;
    if (!now.before(session.expires_at)) return false;
    return session.round.phase(now) != .not_opened;
}

pub const SessionOutcome = enum {
    signed_in,
    /// No session has the cookie's hash, or it is revoked, expired or in an unopened round.
    signed_out,

    pub fn isRefusal(outcome: SessionOutcome) bool {
        return outcome == .signed_out;
    }
};

pub const SessionDecision = actions.Decision(SessionOutcome);

/// Every request with a cookie. A signed-in session last seen more than
/// `session_seen_interval_us` ago is marked seen now.
pub fn decideSession(session: ?*const Session, now: Timestamp) SessionDecision {
    const found = session orelse return .refuse(.signed_out);
    if (!isSignedIn(found, now)) return .refuse(.signed_out);
    var decision: SessionDecision = .{ .outcome = .signed_in };
    if (found.last_seen_at.plus(session_seen_interval_us).before(now)) {
        decision.add(.{ .mark_session_seen = .{ .session = found.id, .at = now } });
    }
    return decision;
}

pub const LogoutOutcome = enum {
    logged_out,
    /// No session has the cookie's hash, or it is revoked already.
    no_session,

    pub fn isRefusal(outcome: LogoutOutcome) bool {
        return outcome == .no_session;
    }
};

pub const LogoutDecision = actions.Decision(LogoutOutcome);

/// `POST /logout`: revokes the cookie's session and no other, whether or not it still signs
/// the guest in.
pub fn decideLogout(session: ?*const Session, now: Timestamp) LogoutDecision {
    const found = session orelse return .refuse(.no_session);
    if (found.revoked) return .refuse(.no_session);
    var decision: LogoutDecision = .{ .outcome = .logged_out };
    decision.add(.{ .revoke_session = .{ .session = found.id, .at = now } });
    return decision;
}

/// The guest whose email was submitted.
pub const Guest = struct {
    id: state.GuestId,
    round: state.Round,
};

pub const RequestState = struct {
    guest: ?Guest,
    counts: rate_limit.Counts,
};

pub const RequestInput = struct {
    email: EmailAddress,
    ip: []const u8,
};

pub const RequestOutcome = enum {
    code_sent,
    /// Nobody has added this email, or their round has not opened: use the texted link.
    unknown_email,
    rate_limited,

    pub fn isRefusal(outcome: RequestOutcome) bool {
        return outcome != .code_sent;
    }
};

pub const RequestDecision = actions.Decision(RequestOutcome);

/// `POST /login`. The first `login_code_random_bytes` of `random` become the code.
pub fn decideRequest(
    request: *const RequestState,
    input: *const RequestInput,
    now: Timestamp,
    secrets: Secrets,
) RequestDecision {
    assert(input.ip.len <= limits.ip_bytes_max);
    const guest = request.guest orelse return .refuse(.unknown_email);
    if (guest.round.phase(now) == .not_opened) return .refuse(.unknown_email);
    if (!rate_limit.allowsLoginCode(request.counts)) return .refuse(.rate_limited);
    const code = token.loginCode(secrets.random[0..token.login_code_random_bytes]);
    var decision: RequestDecision = .{ .outcome = .code_sent };
    // The new code replaces any earlier one.
    decision.add(.{ .end_login_codes = .{ .guest = guest.id, .at = now } });
    decision.add(.{ .create_login_code = .{
        .guest = guest.id,
        .code_hash = token.loginCodeHash(secrets.key, guest.id, code),
        .created_at = now,
        .expires_at = now.plus(code_lifetime_us),
    } });
    decision.add(.{ .queue_email = .{
        .kind = .login_code,
        .to = input.email,
        .requested_ip = input.ip,
        .code = code,
        .at = now,
    } });
    return decision;
}

/// What a decision about codes needs besides the clock.
pub const Secrets = struct {
    random: *const [32]u8,
    key: token.SecretKey,
};

/// The guest's newest code, the only one that can be accepted.
pub const Code = struct {
    id: state.LoginCodeId,
    hash: token.Hash,
    /// Wrong guesses so far. Two at once can each count, so this may pass the maximum.
    attempts: u32,
    expires_at: Timestamp,
    consumed: bool,
};

pub const CodeGuest = struct {
    id: state.GuestId,
    round: state.Round,
    email_verified: bool,
};

pub const CodeState = struct {
    guest: ?CodeGuest,
    newest_code: ?Code,
};

pub const CodeOutcome = union(enum) {
    /// The cookie holds this token, for a verified session.
    signed_in: token.SessionToken,
    /// The guess was wrong and counts against the code. Not a refusal: it records the attempt.
    wrong_code,
    too_many_attempts,
    expired,
    /// The guest has no code that could be accepted: none, or the newest was used.
    no_code,
    unknown_email,

    pub fn isRefusal(outcome: CodeOutcome) bool {
        return switch (outcome) {
            .signed_in, .wrong_code => false,
            .too_many_attempts, .expired, .no_code, .unknown_email => true,
        };
    }
};

pub const CodeDecision = actions.Decision(CodeOutcome);

/// `POST /login/code`. `random` becomes the session token.
pub fn decideCode(
    code_state: *const CodeState,
    input: *const forms.CodeForm,
    now: Timestamp,
    secrets: Secrets,
) CodeDecision {
    const guest = code_state.guest orelse return .refuse(.unknown_email);
    if (guest.round.phase(now) == .not_opened) return .refuse(.unknown_email);
    const code = code_state.newest_code orelse return .refuse(.no_code);
    if (code.consumed) return .refuse(.no_code);
    if (!now.before(code.expires_at)) return .refuse(.expired);
    // Two wrong guesses at once can each count, so `attempts` may pass the maximum.
    if (code.attempts >= limits.login_code_attempts_max) return .refuse(.too_many_attempts);
    if (!token.loginCodeHash(secrets.key, guest.id, input.code).eql(code.hash)) {
        var wrong: CodeDecision = .{ .outcome = .wrong_code };
        wrong.add(.{ .record_code_attempt = .{ .code = code.id } });
        return wrong;
    }
    const session = token.sessionToken(secrets.random);
    var decision: CodeDecision = .{ .outcome = .{ .signed_in = session } };
    decision.add(.{ .consume_login_code = .{ .code = code.id, .at = now } });
    if (!guest.email_verified) {
        decision.add(.{ .verify_email = .{ .guest = guest.id, .at = now } });
        decision.add(.{ .revoke_unverified_sessions = .{ .guest = guest.id, .at = now } });
    }
    decision.add(
        createSession(.{ .guest = guest.id, .token = session, .verified = true, .now = now }),
    );
    return decision;
}

const email_address = @import("email_address.zig");

const opens = time.startOfEventDay(.{ .year = 2027, .month = 1, .day = 10 });
const open_round: state.Round = .{ .opens_at = opens, .rsvp_closes_at = null };
const test_now = opens.plus(std.time.us_per_day);
const guest_id: state.GuestId = @fromBackingInt(7);
const key: token.SecretKey = .{ .bytes = "kkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkk" };
/// Its first eight bytes are 1_000_042 little-endian, so the code is `000042`.
const code_random: [32]u8 = .{ 0x6a, 0x42, 0x0f } ++ @as([29]u8, @splat(0));
const test_secrets: Secrets = .{ .random = &code_random, .key = key };

fn hexHash(hex: []const u8) !token.Hash {
    var hash: token.Hash = undefined;
    _ = try std.fmt.hexToBytes(&hash.bytes, hex);
    return hash;
}

fn testRequest() RequestInput {
    return .{ .email = email_address.normalize("ana@example.com").address, .ip = "203.0.113.9" };
}

test "a known email gets a new code, which ends the earlier ones" {
    const input = testRequest();
    const request: RequestState = .{
        .guest = .{ .id = guest_id, .round = open_round },
        .counts = .{},
    };
    const decision = decideRequest(&request, &input, test_now, test_secrets);
    try std.testing.expectEqual(.code_sent, decision.outcome);
    const taken = decision.slice();
    try std.testing.expectEqual(3, taken.len);
    try std.testing.expectEqual(guest_id, taken[0].end_login_codes.guest);
    try std.testing.expectEqual(test_now, taken[0].end_login_codes.at);
    // HMAC-SHA256 of `7:000042`, from `openssl dgst -sha256 -hmac`.
    const hash = try hexHash("a8e4010dde5bc58bdac259f696a4612044d5baf083b40efb1ae463d016eb4e8b");
    try std.testing.expect(taken[1].create_login_code.code_hash.eql(hash));
    try std.testing.expectEqual(
        test_now.plus(10 * std.time.us_per_min),
        taken[1].create_login_code.expires_at,
    );
    const email = taken[2].queue_email;
    try std.testing.expectEqual(.login_code, email.kind);
    try std.testing.expectEqualStrings("000042", email.code.?.slice());
    try std.testing.expectEqualStrings("ana@example.com", email.to.slice());
}

test "an unknown email, or one in an unopened round, gets no code" {
    const input = testRequest();
    var request: RequestState = .{ .guest = null, .counts = .{} };
    try std.testing.expectEqual(
        .unknown_email,
        decideRequest(&request, &input, test_now, test_secrets).outcome,
    );
    request.guest = .{ .id = guest_id, .round = .{ .opens_at = null, .rsvp_closes_at = null } };
    try std.testing.expectEqual(
        .unknown_email,
        decideRequest(&request, &input, test_now, test_secrets).outcome,
    );
    request.guest.?.round = open_round;
    try std.testing.expectEqual(
        .unknown_email,
        decideRequest(&request, &input, opens.plus(-1), test_secrets).outcome,
    );
}

test "each limit on codes refuses at its threshold and not one request before" {
    const input = testRequest();
    const cases = [_]struct { rate_limit.Counts, RequestOutcome }{
        .{ .{ .email_codes_short = 2, .email_codes_daily = 9, .ip_emails = 9 }, .code_sent },
        .{ .{ .email_codes_short = 3 }, .rate_limited },
        .{ .{ .email_codes_daily = 10 }, .rate_limited },
        .{ .{ .ip_emails = 10 }, .rate_limited },
    };
    for (cases) |case| {
        const request: RequestState = .{
            .guest = .{ .id = guest_id, .round = open_round },
            .counts = case[0],
        };
        try std.testing.expectEqual(
            case[1],
            decideRequest(&request, &input, test_now, test_secrets).outcome,
        );
    }
}

fn testCodeState(code: ?Code, verified: bool) CodeState {
    return .{
        .guest = .{ .id = guest_id, .round = open_round, .email_verified = verified },
        .newest_code = code,
    };
}

fn testCode(attempts: u32) Code {
    return .{
        .id = @fromBackingInt(3),
        .hash = token.loginCodeHash(key, guest_id, token.parseLoginCode("123456").?),
        .attempts = attempts,
        .expires_at = test_now.plus(code_lifetime_us),
        .consumed = false,
    };
}

fn testCodeForm(code: []const u8) forms.CodeForm {
    return .{
        .email = email_address.normalize("ana@example.com").address,
        .code = token.parseLoginCode(code).?,
    };
}

test "the first accepted code verifies the email, revokes unverified sessions and signs in" {
    const form = testCodeForm("123456");
    const decision = decideCode(&testCodeState(testCode(4), false), &form, test_now, test_secrets);
    const taken = decision.slice();
    try std.testing.expectEqual(4, taken.len);
    try std.testing.expectEqual(
        @as(state.LoginCodeId, @fromBackingInt(3)),
        taken[0].consume_login_code.code,
    );
    try std.testing.expectEqual(guest_id, taken[1].verify_email.guest);
    try std.testing.expectEqual(guest_id, taken[2].revoke_unverified_sessions.guest);
    try std.testing.expect(taken[3].create_session.verified);
    const session = decision.outcome.signed_in;
    try std.testing.expect(taken[3].create_session.token_hash.eql(token.sessionTokenHash(session)));
}

test "a later accepted code signs in without verifying again" {
    const form = testCodeForm("123456");
    const decision = decideCode(&testCodeState(testCode(0), true), &form, test_now, test_secrets);
    const taken = decision.slice();
    try std.testing.expectEqual(2, taken.len);
    try std.testing.expect(taken[0] == .consume_login_code);
    try std.testing.expect(taken[1].create_session.verified);
}

test "a wrong code counts an attempt, and after five even the right code fails" {
    const wrong = testCodeForm("123457");
    const right = testCodeForm("123456");
    const decision = decideCode(&testCodeState(testCode(4), false), &wrong, test_now, test_secrets);
    try std.testing.expectEqual(.wrong_code, decision.outcome);
    try std.testing.expectEqual(1, decision.actions_count);
    try std.testing.expectEqual(
        @as(state.LoginCodeId, @fromBackingInt(3)),
        decision.slice()[0].record_code_attempt.code,
    );
    const spent = decideCode(&testCodeState(testCode(5), false), &right, test_now, test_secrets);
    try std.testing.expectEqual(.too_many_attempts, spent.outcome);
}

test "a code fails at its expiry, after use, and when there is none" {
    const right = testCodeForm("123456");
    const code = testCode(0);
    const last = decideCode(
        &testCodeState(code, false),
        &right,
        code.expires_at.plus(-1),
        test_secrets,
    );
    try std.testing.expect(last.outcome == .signed_in);
    const expired = decideCode(&testCodeState(code, false), &right, code.expires_at, test_secrets);
    try std.testing.expectEqual(.expired, expired.outcome);
    var used = code;
    used.consumed = true;
    try std.testing.expectEqual(
        .no_code,
        decideCode(&testCodeState(used, true), &right, test_now, test_secrets).outcome,
    );
    try std.testing.expectEqual(
        .no_code,
        decideCode(&testCodeState(null, false), &right, test_now, test_secrets).outcome,
    );
    const nobody: CodeState = .{ .guest = null, .newest_code = code };
    try std.testing.expectEqual(
        .unknown_email,
        decideCode(&nobody, &right, test_now, test_secrets).outcome,
    );
}

fn testSession() Session {
    return .{
        .id = @fromBackingInt(11),
        .guest = guest_id,
        .verified = false,
        .expires_at = test_now.plus(session_lifetime_us),
        .revoked = false,
        .last_seen_at = test_now,
        .party = @fromBackingInt(4),
        .round = open_round,
    };
}

test "a session signs in until it expires or is revoked, and not before its round opens" {
    var session = testSession();
    try std.testing.expectEqual(.signed_in, decideSession(&session, test_now).outcome);
    const last = session.expires_at.plus(-1);
    try std.testing.expectEqual(.signed_in, decideSession(&session, last).outcome);
    try std.testing.expectEqual(.signed_out, decideSession(&session, session.expires_at).outcome);
    try std.testing.expectEqual(.signed_out, decideSession(null, test_now).outcome);
    session.round = .{ .opens_at = test_now.plus(1), .rsvp_closes_at = null };
    try std.testing.expectEqual(.signed_out, decideSession(&session, test_now).outcome);
    try std.testing.expectEqual(.signed_in, decideSession(&session, test_now.plus(1)).outcome);
    session.revoked = true;
    try std.testing.expectEqual(.signed_out, decideSession(&session, test_now.plus(1)).outcome);
}

test "a session is marked seen once it was last seen more than an hour ago" {
    const session = testSession();
    const hour_later = test_now.plus(std.time.us_per_hour);
    try std.testing.expectEqual(0, decideSession(&session, hour_later).actions_count);
    const seen = decideSession(&session, hour_later.plus(1));
    try std.testing.expectEqual(1, seen.actions_count);
    const marked = seen.slice()[0].mark_session_seen;
    try std.testing.expectEqual(session.id, marked.session);
    try std.testing.expectEqual(hour_later.plus(1), marked.at);
}

test "logging out revokes the cookie's session, even one that no longer signs in" {
    var session = testSession();
    session.round = .{ .opens_at = null, .rsvp_closes_at = null };
    const decision = decideLogout(&session, test_now);
    try std.testing.expectEqual(.logged_out, decision.outcome);
    try std.testing.expectEqual(1, decision.actions_count);
    try std.testing.expectEqual(session.id, decision.slice()[0].revoke_session.session);
    try std.testing.expectEqual(test_now, decision.slice()[0].revoke_session.at);
    session.revoked = true;
    try std.testing.expectEqual(.no_session, decideLogout(&session, test_now).outcome);
    try std.testing.expectEqual(.no_session, decideLogout(null, test_now).outcome);
}

test "a code entered for a guest whose round has not opened is an unknown email" {
    const right = testCodeForm("123456");
    var code_state = testCodeState(testCode(0), false);
    code_state.guest.?.round = .{ .opens_at = test_now.plus(1), .rsvp_closes_at = null };
    try std.testing.expectEqual(
        .unknown_email,
        decideCode(&code_state, &right, test_now, test_secrets).outcome,
    );
    try std.testing.expect(
        decideCode(&code_state, &right, test_now.plus(1), test_secrets).outcome == .signed_in,
    );
}

test "a code counted past five wrong guesses still refuses the right code" {
    const right = testCodeForm("123456");
    const decision = decideCode(&testCodeState(testCode(6), false), &right, test_now, test_secrets);
    try std.testing.expectEqual(.too_many_attempts, decision.outcome);
}

/// The random bytes every hand-written input uses.
const fuzz_random: [32]u8 = @splat(7);

const fuzz_corpus: []const []const u8 = &.{
    // A code requested on day 30 and entered right before it expires, then a session last
    // seen the day before.
    fuzzLoginInput(.{}),
    // The fifth wrong guess is spent.
    fuzzLoginInput(.{ .attempts = limits.login_code_attempts_max }),
    // The code is entered as it expires, and the session is revoked.
    fuzzLoginInput(.{ .expires_day = 30, .revoked = true }),
    // A wrong code, with no email sent: the address has its daily codes.
    fuzzLoginInput(.{
        .right_code = false,
        .codes_daily = rate_limit.login_codes_daily.count_max,
    }),
};

/// Guest 1 in an open round on day 30 asks for a code, enters the newest one, code 1, and
/// then makes a request with session 1, which is verified.
fn fuzzLoginInput(comptime options: struct {
    attempts: u32 = 0,
    expires_day: i64 = 31,
    right_code: bool = true,
    codes_daily: u32 = 0,
    revoked: bool = false,
}) []const u8 {
    const C = state.FuzzChoice;
    // The request: now, the random bytes, guest 1 and its round, the counts, and the email.
    const request = [_]C{
        state.fuzzDay(30), .{ .bytes = &fuzz_random }, .{ .int = 0 }, .{ .signed = 1 },
    } ++ state.fuzz_open_round ++ &[_]C{
        .{ .int = 0 }, .{ .int = options.codes_daily }, .{ .int = 0 }, .{ .int = 0 },
    };
    // The code: its digits, code 1, its guest and their round, and which code is entered.
    const code = [_]C{
        .{ .int = 1 },                      .{ .int = 2 },    .{ .int = 3 },
        .{ .int = 4 },                      .{ .int = 5 },    .{ .int = 6 },
        .{ .int = 0 },                      .{ .signed = 1 }, .{ .int = options.attempts },
        state.fuzzDay(options.expires_day), .{ .int = 0 },    .{ .int = 0 },
    } ++ state.fuzz_open_round ++ &[_]C{
        .{ .int = 0 }, .{ .int = @intFromBool(options.right_code) },
    };
    // The session: session 1, verified, expiring on day 200, last seen on day 29.
    const session = [_]C{
        .{ .signed = 1 },                          .{ .int = 1 },     state.fuzzDay(200),
        .{ .int = @intFromBool(options.revoked) }, state.fuzzDay(29),
    } ++ state.fuzz_open_round ++ &[_]C{.{ .int = 0 }};
    return state.fuzzInput(request ++ code ++ session);
}

test "fuzz: any login state and input returns an outcome, and a refusal carries no actions" {
    try std.testing.fuzz({}, checkLogin, .{ .corpus = fuzz_corpus });
}

fn checkLogin(_: void, smith: *std.testing.Smith) !void {
    const fuzz_now = state.fuzzTimestamp(smith);
    var random: [32]u8 = undefined;
    smith.bytes(&random);
    const fuzz_secrets: Secrets = .{ .random = &random, .key = key };
    const guest: ?Guest = if (smith.value(bool)) null else .{
        .id = state.fuzzId(state.GuestId, smith),
        .round = state.fuzzRound(smith),
    };
    const request: RequestState = .{ .guest = guest, .counts = rate_limit.fuzzCounts(smith) };
    const input: RequestInput = .{ .email = state.fuzzEmail(smith), .ip = "198.51.100.1" };
    try expectRefusalEmpty(decideRequest(&request, &input, fuzz_now, fuzz_secrets));
    var digits: [6]u8 = undefined;
    for (&digits) |*digit| digit.* = '0' + smith.valueRangeAtMost(u8, 0, 9);
    const code: ?Code = if (smith.value(bool)) null else .{
        .id = state.fuzzId(state.LoginCodeId, smith),
        .hash = token.loginCodeHash(key, guest_id, token.parseLoginCode(&digits).?),
        .attempts = smith.valueRangeAtMost(u32, 0, limits.login_code_attempts_max + 1),
        .expires_at = state.fuzzTimestamp(smith),
        .consumed = smith.value(bool),
    };
    const code_guest: ?CodeGuest = if (smith.value(bool)) null else .{
        .id = guest_id,
        .round = state.fuzzRound(smith),
        .email_verified = smith.value(bool),
    };
    const form = testCodeForm(if (smith.value(bool)) &digits else "000000");
    const entered = decideCode(
        &.{ .guest = code_guest, .newest_code = code },
        &form,
        fuzz_now,
        fuzz_secrets,
    );
    try expectRefusalEmpty(entered);
    if (entered.outcome == .signed_in) {
        try std.testing.expect(code.?.attempts < 5 and fuzz_now.before(code.?.expires_at));
    }
    const session: Session = .{
        .id = state.fuzzId(state.SessionId, smith),
        .guest = guest_id,
        .verified = smith.value(bool),
        .expires_at = state.fuzzTimestamp(smith),
        .revoked = smith.value(bool),
        .last_seen_at = state.fuzzTimestamp(smith),
        .party = @fromBackingInt(1),
        .round = state.fuzzRound(smith),
    };
    const loaded: ?*const Session = if (smith.value(bool)) null else &session;
    try expectRefusalEmpty(decideSession(loaded, fuzz_now));
    try expectRefusalEmpty(decideLogout(loaded, fuzz_now));
}

fn expectRefusalEmpty(decision: anytype) !void {
    if (decision.outcome.isRefusal()) try std.testing.expectEqual(0, decision.actions_count);
}
