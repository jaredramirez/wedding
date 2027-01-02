//! Secrets made from random bytes the shell reads: invite tokens, session tokens and login
//! codes, and the hashes the database keeps of the last two.

const std = @import("std");
const assert = std.debug.assert;
const limits = @import("limits.zig");
const state = @import("state.zig");

const base64 = std.base64.url_safe_no_pad;
const Sha256 = std.crypto.hash.sha2.Sha256;
const HmacSha256 = std.crypto.auth.hmac.sha2.HmacSha256;

pub const invite_token_random_bytes = 16;
pub const invite_token_text_bytes = 22;
pub const session_token_random_bytes = 32;
pub const session_token_text_bytes = 43;
pub const login_code_digits = 6;
/// Bytes a login code is made from. Taking a 64-bit number modulo a million leaves a bias
/// below one in 10^13, which no guesser can use.
pub const login_code_random_bytes = 8;

comptime {
    assert(base64.Encoder.calcSize(invite_token_random_bytes) == invite_token_text_bytes);
    assert(base64.Encoder.calcSize(session_token_random_bytes) == session_token_text_bytes);
}

/// A guest's invite link token: 16 random bytes, base64url without padding. It is stored as
/// it is, because `send-invites` has to rebuild the link.
pub const InviteToken = struct {
    text: [invite_token_text_bytes]u8,

    pub fn slice(token: *const InviteToken) []const u8 {
        return &token.text;
    }
};

pub fn inviteToken(random: *const [invite_token_random_bytes]u8) InviteToken {
    var token: InviteToken = undefined;
    const written = base64.Encoder.encode(&token.text, random);
    assert(written.len == invite_token_text_bytes);
    return token;
}

/// The token in an invite link, or null unless `text` is exactly what `inviteToken` writes
/// for some bytes. A link that fails this gets the same 404 as one with no guest.
pub fn parseInviteToken(text: []const u8) ?InviteToken {
    if (text.len != invite_token_text_bytes) return null;
    var bytes: [invite_token_random_bytes]u8 = undefined;
    base64.Decoder.decode(&bytes, text) catch return null;
    const token = inviteToken(&bytes);
    // Only the text `inviteToken` writes is a token, whatever the decoder accepts.
    if (!std.mem.eql(u8, token.slice(), text)) return null;
    return token;
}

pub fn decodeInviteToken(token: InviteToken) [invite_token_random_bytes]u8 {
    var bytes: [invite_token_random_bytes]u8 = undefined;
    base64.Decoder.decode(&bytes, &token.text) catch unreachable; // Made by `inviteToken`.
    return bytes;
}

/// The value of the `wedding_session` cookie: 32 random bytes, base64url without padding.
pub const SessionToken = struct {
    text: [session_token_text_bytes]u8,

    pub fn slice(token: *const SessionToken) []const u8 {
        return &token.text;
    }
};

pub fn sessionToken(random: *const [session_token_random_bytes]u8) SessionToken {
    var token: SessionToken = undefined;
    const written = base64.Encoder.encode(&token.text, random);
    assert(written.len == session_token_text_bytes);
    return token;
}

/// A cookie's session token, or null unless `text` is exactly what `sessionToken` writes.
pub fn parseSessionToken(text: []const u8) ?SessionToken {
    if (text.len != session_token_text_bytes) return null;
    var bytes: [session_token_random_bytes]u8 = undefined;
    base64.Decoder.decode(&bytes, text) catch return null;
    const token = sessionToken(&bytes);
    if (!std.mem.eql(u8, token.slice(), text)) return null;
    return token;
}

pub fn decodeSessionToken(token: SessionToken) [session_token_random_bytes]u8 {
    var bytes: [session_token_random_bytes]u8 = undefined;
    base64.Decoder.decode(&bytes, &token.text) catch unreachable; // Made by `sessionToken`.
    return bytes;
}

/// What the database keeps of a secret: SHA-256 of a session token's text, or
/// HMAC-SHA256 of a login code.
pub const Hash = struct {
    bytes: [32]u8,

    /// Compares in constant time, so a guesser learns nothing from how long it takes.
    pub fn eql(hash: Hash, other: Hash) bool {
        return std.crypto.timing_safe.eql([32]u8, hash.bytes, other.bytes);
    }
};

/// SHA-256 of the cookie value, as `sessions.token_hash` stores it.
pub fn sessionTokenHash(token: SessionToken) Hash {
    var hash: Hash = undefined;
    Sha256.hash(token.slice(), &hash.bytes, .{});
    return hash;
}

/// Six decimal digits, as a guest types them.
pub const LoginCode = struct {
    digits: [login_code_digits]u8,

    pub fn slice(code: *const LoginCode) []const u8 {
        return &code.digits;
    }
};

pub fn loginCode(random: *const [login_code_random_bytes]u8) LoginCode {
    var number = std.mem.readInt(u64, random, .little) % 1_000_000;
    var code: LoginCode = undefined;
    var index: usize = login_code_digits;
    while (index > 0) {
        index -= 1;
        code.digits[index] = '0' + @as(u8, @intCast(number % 10));
        number /= 10;
    }
    assert(number == 0);
    return code;
}

/// Six ASCII digits, or null.
pub fn parseLoginCode(text: []const u8) ?LoginCode {
    if (text.len != login_code_digits) return null;
    var code: LoginCode = undefined;
    for (text, &code.digits) |c, *digit| {
        if (!std.ascii.isDigit(c)) return null;
        digit.* = c;
    }
    return code;
}

/// The key behind login code hashes, `SECRET_KEY` decoded from hex.
pub const SecretKey = struct {
    bytes: []const u8,
};

/// HMAC-SHA256(SECRET_KEY, guest_id || ':' || code), with the guest id in decimal, as
/// `login_codes.code_hash` stores it.
pub fn loginCodeHash(key: SecretKey, guest: state.GuestId, code: LoginCode) Hash {
    assert(key.bytes.len >= limits.secret_key_bytes_min);
    assert(@backingInt(guest) > 0);
    var message_buffer: [24 + 1 + login_code_digits]u8 = undefined;
    const message = std.fmt.bufPrint(&message_buffer, "{d}:{s}", .{
        @backingInt(guest),
        code.slice(),
    }) catch unreachable; // An i64 has at most 20 digits.
    var hash: Hash = undefined;
    HmacSha256.create(&hash.bytes, message, key.bytes);
    return hash;
}

const forty_three_as = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA";

test "an invite token is 22 base64url characters and decodes to its bytes" {
    var random: [invite_token_random_bytes]u8 = @splat(0);
    random[0..3].* = .{ 0xfb, 0xff, 0xbf };
    const token = inviteToken(&random);
    // 0xfb 0xff 0xbf is 111110 111111 111110 111111: the characters at 62 and 63, `-` and `_`.
    try std.testing.expectEqualStrings("-_-_AAAAAAAAAAAAAAAAAA", token.slice());
    try std.testing.expectEqualSlices(u8, &random, &decodeInviteToken(token));
}

test "parseInviteToken refuses a wrong length, a foreign character and unused bits" {
    try std.testing.expect(parseInviteToken("AAAAAAAAAAAAAAAAAAAAAA") != null);
    try std.testing.expect(parseInviteToken("AAAAAAAAAAAAAAAAAAAAA") == null);
    try std.testing.expect(parseInviteToken("AAAAAAAAAAAAAAAAAAAAAAA") == null);
    try std.testing.expect(parseInviteToken("AAAAAAAAAAAAAAAAAAAAA+") == null);
    try std.testing.expect(parseInviteToken("AAAAAAAAAAAAAAAAAAAAA=") == null);
    // The last character carries 2 bits of data and 4 unused bits; `B` sets an unused one.
    try std.testing.expect(parseInviteToken("AAAAAAAAAAAAAAAAAAAAAB") == null);
    try std.testing.expect(parseInviteToken("AAAAAAAAAAAAAAAAAAAAAQ") != null);
}

test "a session token is 43 characters and its hash is SHA-256 of that text" {
    const zeros: [session_token_random_bytes]u8 = @splat(0);
    const token = sessionToken(&zeros);
    try std.testing.expectEqualStrings(forty_three_as, token.slice());
    // SHA-256 of 43 ASCII `A`s, from `sha256sum`.
    var expected: Hash = undefined;
    _ = try std.fmt.hexToBytes(
        &expected.bytes,
        "0f007385b6f9d4b7eeb2748605afe1a984a0a3bfa3f014d09e2a784ce9e5cd1a",
    );
    try std.testing.expect(sessionTokenHash(token).eql(expected));
    try std.testing.expect(parseSessionToken(token.slice()) != null);
    try std.testing.expect(parseSessionToken(forty_three_as[1..]) == null);
}

test "a login code is the random number modulo a million, with leading zeros" {
    // 1_000_042 is 0x0f_42_6a little-endian: 0x6a 0x42 0x0f.
    const random = [_]u8{ 0x6a, 0x42, 0x0f, 0, 0, 0, 0, 0 };
    try std.testing.expectEqualStrings("000042", loginCode(&random).slice());
    const max: [login_code_random_bytes]u8 = @splat(0xff);
    // 2^64 - 1 = 18446744073709551615, whose last six digits are 551615.
    try std.testing.expectEqualStrings("551615", loginCode(&max).slice());
}

test "parseLoginCode takes six digits and nothing else" {
    try std.testing.expectEqualStrings("012345", parseLoginCode("012345").?.slice());
    for ([_][]const u8{ "01234", "0123456", "01234a", "", "12 345" }) |text| {
        try std.testing.expectEqual(null, parseLoginCode(text));
    }
}

test "a login code hash depends on the key, the guest and the code" {
    const key: SecretKey = .{ .bytes = "kkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkk" };
    const code = parseLoginCode("123456").?;
    const guest: state.GuestId = @fromBackingInt(@intCast(7));
    const hash = loginCodeHash(key, guest, code);
    // From `printf '7:123456' | openssl dgst -sha256 -hmac kkkk...` with 32 `k`s.
    var expected: Hash = undefined;
    _ = try std.fmt.hexToBytes(
        &expected.bytes,
        "6c5100291cf62e743fc8c74fa06f2197a151e7de555b0f82ce89362f8c1d71db",
    );
    try std.testing.expect(hash.eql(expected));
    try std.testing.expect(!hash.eql(loginCodeHash(key, @fromBackingInt(@intCast(8)), code)));
    try std.testing.expect(!hash.eql(loginCodeHash(key, guest, parseLoginCode("123457").?)));
    const other_key: SecretKey = .{ .bytes = "jjjjjjjjjjjjjjjjjjjjjjjjjjjjjjjj" };
    try std.testing.expect(!hash.eql(loginCodeHash(other_key, guest, code)));
}

const fuzz_corpus: []const []const u8 = &.{
    "\x16\x00\x00\x00AAAAAAAAAAAAAAAAAAAAAB",
    "\x2b\x00\x00\x00" ++ forty_three_as,
};

test "fuzz: tokens decode to the bytes they encode, and any text decodes or is rejected" {
    try std.testing.fuzz({}, checkTokens, .{ .corpus = fuzz_corpus });
}

fn checkTokens(_: void, smith: *std.testing.Smith) !void {
    var text_buffer: [64]u8 = undefined;
    const text = text_buffer[0..smith.slice(&text_buffer)];
    if (parseInviteToken(text)) |token| {
        try std.testing.expectEqualStrings(text, inviteToken(&decodeInviteToken(token)).slice());
    }
    if (parseSessionToken(text)) |token| {
        try std.testing.expectEqualStrings(text, sessionToken(&decodeSessionToken(token)).slice());
    }
    if (parseLoginCode(text)) |code| try std.testing.expectEqualStrings(text, code.slice());

    var invite_random: [invite_token_random_bytes]u8 = undefined;
    smith.bytes(&invite_random);
    const invite = parseInviteToken(inviteToken(&invite_random).slice()).?;
    try std.testing.expectEqualSlices(u8, &invite_random, &decodeInviteToken(invite));
    var session_random: [session_token_random_bytes]u8 = undefined;
    smith.bytes(&session_random);
    const session = parseSessionToken(sessionToken(&session_random).slice()).?;
    try std.testing.expectEqualSlices(u8, &session_random, &decodeSessionToken(session));
    var code_random: [login_code_random_bytes]u8 = undefined;
    smith.bytes(&code_random);
    const code = loginCode(&code_random);
    try std.testing.expectEqual(code, parseLoginCode(code.slice()).?);
}
