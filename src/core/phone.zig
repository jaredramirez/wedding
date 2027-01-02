//! US phone numbers, stored as `+1` and ten digits, which is E.164. This and
//! `email_address.zig` are the only places that normalise.

const std = @import("std");
const assert = std.debug.assert;
const limits = @import("limits.zig");

const digits_count = 10;

/// `+1` and ten digits, the first and fourth of them 2 to 9: no North American area code or
/// exchange starts with 0 or 1. The `guests.phone` check requires the same, so every stored
/// number normalizes.
pub const Phone = struct {
    text: [2 + digits_count]u8,

    pub fn slice(phone: *const Phone) []const u8 {
        return &phone.text;
    }
};

/// The number in `text`, or null when it is not a US number. Spaces, dashes, dots and
/// parentheses are dropped; a leading `+1` or `1` is the country code.
pub fn normalize(text: []const u8) ?Phone {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    if (trimmed.len == 0 or trimmed.len > limits.phone_bytes_max) return null;
    const plus = trimmed[0] == '+';
    var digits: [limits.phone_bytes_max]u8 = undefined;
    var digits_len: usize = 0;
    for (trimmed[@intFromBool(plus)..]) |c| {
        if (std.ascii.isDigit(c)) {
            digits[digits_len] = c;
            digits_len += 1;
        } else if (std.mem.findScalar(u8, " -.()", c) == null) {
            return null;
        }
    }
    var number = digits[0..digits_len];
    if (number.len == digits_count + 1 and number[0] == '1') {
        number = number[1..];
    } else if (plus) {
        // `+` starts a country code, and only the US's is accepted.
        return null;
    }
    if (number.len != digits_count) return null;
    // A North American area code and exchange each start with 2 to 9.
    if (number[0] < '2' or number[3] < '2') return null;
    var phone: Phone = .{ .text = undefined };
    phone.text[0..2].* = "+1".*;
    @memcpy(phone.text[2..], number);
    assert(isNormalized(phone.slice()));
    return phone;
}

fn isNormalized(text: []const u8) bool {
    if (text.len != 2 + digits_count) return false;
    if (!std.mem.startsWith(u8, text, "+1")) return false;
    for (text[2..]) |c| if (!std.ascii.isDigit(c)) return false;
    return text[2] >= '2' and text[5] >= '2';
}

test "the design's examples normalise to +1 and ten digits" {
    try std.testing.expectEqualStrings("+15552101234", normalize("(555) 210-1234").?.slice());
    try std.testing.expectEqualStrings("+15552105678", normalize("555-210-5678").?.slice());
    try std.testing.expectEqualStrings("+15552109876", normalize("555.210.9876").?.slice());
}

test "a country code of 1 is accepted with or without a plus" {
    try std.testing.expectEqualStrings("+15552101234", normalize("+1 555 210 1234").?.slice());
    try std.testing.expectEqualStrings("+15552101234", normalize("1-555-210-1234").?.slice());
    try std.testing.expectEqualStrings("+15552101234", normalize("+15552101234").?.slice());
}

test "anything but a ten-digit US number is refused" {
    const refused = [_][]const u8{
        "",                "555-0101",     "555-210-12345",  "+44 20 7946 0958",
        "+5552101234",     "155521012345", "055-010-1234",   "155-010-1234",
        "555-210-1234 x2", "555/010/1234", "1-055-010-1234", "++15552101234",
        "555-010-123a",    "212-155-0111", "212-055-0111",
    };
    for (refused) |text| try std.testing.expectEqual(null, normalize(text));
}

test "a number of phone_bytes_max bytes is read and one byte more is refused" {
    // Ten digits padded with spaces after the first one, to the length wanted.
    var buffer: [limits.phone_bytes_max + 1]u8 = undefined;
    @memset(&buffer, ' ');
    buffer[0] = '5';
    buffer[limits.phone_bytes_max - 9 ..][0..9].* = "552101234".*;
    const at_limit = normalize(buffer[0..limits.phone_bytes_max]).?;
    try std.testing.expectEqualStrings("+15552101234", at_limit.slice());
    buffer[limits.phone_bytes_max - 9] = ' ';
    buffer[limits.phone_bytes_max - 8 ..][0..9].* = "552101234".*;
    try std.testing.expectEqual(null, normalize(&buffer));
}

const fuzz_corpus: []const []const u8 = &.{
    "\x0e\x00\x00\x00(555) 210-1234",
    "\x0c\x00\x00\x00+15552101234",
};

test "fuzz: normalising a phone number twice equals once, and gives +1 and ten digits" {
    try std.testing.fuzz({}, checkPhone, .{ .corpus = fuzz_corpus });
}

fn checkPhone(_: void, smith: *std.testing.Smith) !void {
    var text_buffer: [limits.phone_bytes_max + 8]u8 = undefined;
    const text = text_buffer[0..smith.slice(&text_buffer)];
    const phone = normalize(text) orelse return;
    // `+1` and ten digits, the first of them 2 to 9, which are the input's last ten digits.
    var typed: [text_buffer.len]u8 = undefined;
    var typed_len: usize = 0;
    for (text) |c| {
        if (c < '0' or c > '9') continue;
        typed[typed_len] = c;
        typed_len += 1;
    }
    const stored = phone.slice();
    try std.testing.expectEqual(12, stored.len);
    try std.testing.expectEqualStrings("+1", stored[0..2]);
    try std.testing.expect(typed_len == 10 or (typed_len == 11 and typed[0] == '1'));
    try std.testing.expectEqualStrings(typed[typed_len - 10 .. typed_len], stored[2..]);
    try std.testing.expect(stored[2] >= '2' and stored[2] <= '9');
    try std.testing.expectEqualStrings(stored, normalize(stored).?.slice());
}
