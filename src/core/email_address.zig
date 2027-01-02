//! Email addresses, trimmed and lowercased. This and `phone.zig` are the only places that
//! normalise. Only ASCII addresses are accepted: Postgres's `lower()` lowercases other letters
//! too, so the column's `email = lower(email)` check could refuse an address lowercased here.

const std = @import("std");
const assert = std.debug.assert;
const limits = @import("limits.zig");

pub const EmailAddress = struct {
    bytes: [limits.email_bytes_max]u8,
    len: u8,

    pub fn slice(address: *const EmailAddress) []const u8 {
        return address.bytes[0..address.len];
    }

    pub fn eql(address: *const EmailAddress, other: *const EmailAddress) bool {
        return std.mem.eql(u8, address.slice(), other.slice());
    }
};

pub const Problem = enum {
    empty,
    too_long,
    /// Not of the form `name@domain.tld` in the characters an address may use.
    invalid,
};

pub const Normalized = union(enum) {
    address: EmailAddress,
    refused: Problem,
};

/// `text` without surrounding white space and in lowercase, or what is wrong with it.
pub fn normalize(text: []const u8) Normalized {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    if (trimmed.len == 0) return .{ .refused = .empty };
    if (trimmed.len > limits.email_bytes_max) return .{ .refused = .too_long };
    if (!isValid(trimmed)) return .{ .refused = .invalid };
    var address: EmailAddress = .{ .bytes = undefined, .len = @intCast(trimmed.len) };
    _ = std.ascii.lowerString(address.bytes[0..trimmed.len], trimmed);
    assert(isValid(address.slice()));
    return .{ .address = address };
}

/// `local@domain`. The local part holds the characters RFC 5322 allows unquoted, with no dot
/// at its start or end and no two dots together. The domain is two or more labels separated
/// by dots, each of letters, digits and hyphens, none empty or starting or ending with a
/// hyphen. The last is all letters, or an internationalised top-level domain in its ASCII
/// form, which starts `xn--`, such as `xn--p1ai`.
fn isValid(text: []const u8) bool {
    const at = std.mem.findScalar(u8, text, '@') orelse return false;
    const local = text[0..at];
    const domain = text[at + 1 ..];
    if (local.len == 0 or local.len > limits.email_local_bytes_max) return false;
    for (local) |c| if (!isLocalByte(c)) return false;
    if (local[0] == '.' or local[local.len - 1] == '.') return false;
    if (std.mem.find(u8, local, "..") != null) return false;
    var labels = std.mem.splitScalar(u8, domain, '.');
    var labels_count: usize = 0;
    var last: []const u8 = "";
    // Each label but the last ends at a dot, so a domain has at most one more label than bytes.
    for (0..domain.len + 1) |_| {
        const label = labels.next() orelse break;
        if (!isLabel(label)) return false;
        labels_count += 1;
        last = label;
    }
    if (labels_count < 2) return false;
    if (std.ascii.startsWithIgnoreCase(last, "xn--")) return true;
    for (last) |c| if (!std.ascii.isAlphabetic(c)) return false;
    return true;
}

fn isLabel(label: []const u8) bool {
    if (label.len == 0) return false;
    if (label[0] == '-' or label[label.len - 1] == '-') return false;
    for (label) |c| if (!std.ascii.isAlphanumeric(c) and c != '-') return false;
    return true;
}

/// The characters RFC 5322 allows in an unquoted local part.
fn isLocalByte(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or std.mem.findScalar(u8, ".!#$%&'*+/=?^_`{|}~-", c) != null;
}

fn expectAddress(expected: []const u8, text: []const u8) !void {
    const normalized = normalize(text);
    try std.testing.expect(normalized == .address);
    try std.testing.expectEqualStrings(expected, normalized.address.slice());
}

fn expectRefused(expected: Problem, text: []const u8) !void {
    try std.testing.expectEqual(Normalized{ .refused = expected }, normalize(text));
}

test "an address is trimmed and lowercased" {
    try expectAddress("ana.rivera@example.com", "  Ana.Rivera@Example.COM\r\n");
    try expectAddress("a+b@x.y", "a+b@x.y");
    try expectAddress("o'neil@mail.example.org", "O'Neil@mail.example.org");
}

test "an address needs one @, a local part and a dotted domain" {
    try expectRefused(.empty, "");
    try expectRefused(.empty, " \t ");
    const invalid = [_][]const u8{
        "ana",          "@example.com", "ana@",             "ana@example",      "ana@@example.com",
        "a@b@c.com",    "ana@.com",     "ana@example.",     "ana@ex..com",      ".ana@example.com",
        "ana.@x.co",    "an a@x.co",    "ana@exa mple.com", "ana@exa_mple.com", "\"a\"@x.co",
        "ána@x.co",
        "ana@x.co\x00", "<ana@x.co>",
    };
    for (invalid) |text| try expectRefused(.invalid, text);
}

test "a local part has no doubled dot, and a domain no bad label or numeric last label" {
    const invalid = [_][]const u8{
        "a..b@x.co", "a@-b.com", "a@b-.com", "a@b.-com", "a@b.com-", "a@1.2", "a@b.c0m",
        "a@b.c-m",
    };
    for (invalid) |text| try expectRefused(.invalid, text);
    try expectAddress("a.b@x-1.example.co", "a.b@x-1.example.co");
    try expectAddress("a@1.2.b", "a@1.2.B");
    try expectAddress("a@b.c", "a@b.c");
    // A last label in its ASCII form, `xn--`, and one that only looks like it.
    try expectAddress("user@example.xn--p1ai", "user@Example.XN--p1ai");
    try expectRefused(.invalid, "user@example.xn-p1ai");
    try expectRefused(.invalid, "user@example.xn--");
}

const local_64 = "abcdefghabcdefghabcdefghabcdefghabcdefghabcdefghabcdefghabcdefgh";

test "an address of email_bytes_max bytes is accepted and one more byte is too long" {
    // A 64-byte local part, `@`, then `d`s ending in `.com`, to the length wanted.
    var buffer: [limits.email_bytes_max + 1]u8 = undefined;
    @memcpy(buffer[0..local_64.len], local_64);
    buffer[local_64.len] = '@';
    @memset(buffer[local_64.len + 1 ..], 'd');
    buffer[limits.email_bytes_max - 4 ..][0..4].* = ".com".*;
    const at_limit = buffer[0..limits.email_bytes_max];
    try expectAddress(at_limit, at_limit);
    buffer[limits.email_bytes_max - 4 ..][0..5].* = "d.com".*;
    try expectRefused(.too_long, &buffer);
}

test "a local part of 64 bytes is accepted and 65 is not" {
    try expectAddress(local_64 ++ "@x.co", local_64 ++ "@x.co");
    try expectRefused(.invalid, local_64 ++ "a@x.co");
}

const fuzz_corpus: []const []const u8 = &.{
    "\x0f\x00\x00\x00 Ana@Example.COM",
    "\x05\x00\x00\x00a@b.c",
};

test "fuzz: normalising an address twice equals normalising it once" {
    try std.testing.fuzz({}, checkIdempotent, .{ .corpus = fuzz_corpus });
}

fn checkIdempotent(_: void, smith: *std.testing.Smith) !void {
    var text_buffer: [limits.email_bytes_max + 8]u8 = undefined;
    const text = text_buffer[0..smith.slice(&text_buffer)];
    switch (normalize(text)) {
        .address => |address| {
            const again = normalize(address.slice());
            try std.testing.expect(again == .address);
            try std.testing.expectEqualStrings(address.slice(), again.address.slice());
            for (address.slice()) |c| try std.testing.expect(!std.ascii.isUpper(c));
        },
        .refused => {},
    }
}
