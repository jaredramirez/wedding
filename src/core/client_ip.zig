//! The key the per-IP rate limit counts a request under, from its `X-Forwarded-For` header.
//!
//! Caddy is the only client. With no `trusted_proxies` set it drops any `X-Forwarded-For` a
//! visitor sends and writes the address it accepted the connection from, so the header holds
//! one address and a guest cannot choose their own key. The rule below takes the last entry
//! all the same, because a proxy appends, so the last entry is the one written nearest the app:
//! text a visitor puts before it changes nothing.
//!
//! - An IPv4 address is its own key, as dotted decimal, such as `203.0.113.9`.
//! - An IPv6 address counts by its /64, the block one phone or home is handed, written as its
//!   first four groups, such as `2001:db8:0:1::/64`. An IPv4 address mapped into IPv6, such as
//!   `::ffff:203.0.113.9`, is the IPv4 address.
//! - A header that is missing, empty or whose last entry is not one address shares the one key
//!   `unknown`, as every request in development and the tests does.

const std = @import("std");
const assert = std.debug.assert;
const limits = @import("limits.zig");

pub const unknown = "unknown";

pub const ClientIp = struct {
    bytes: [limits.ip_bytes_max]u8,
    len: u8,

    pub fn slice(ip: *const ClientIp) []const u8 {
        return ip.bytes[0..ip.len];
    }

    pub fn isUnknown(ip: *const ClientIp) bool {
        return std.mem.eql(u8, ip.slice(), unknown);
    }
};

/// The rate-limit key for a request whose `X-Forwarded-For` is `forwarded_for`, or null when
/// it has none.
pub fn fromForwardedFor(forwarded_for: ?[]const u8) ClientIp {
    const header = forwarded_for orelse return text(unknown);
    const last_comma = std.mem.findScalarLast(u8, header, ',');
    const entry = std.mem.trim(u8, if (last_comma) |at| header[at + 1 ..] else header, " \t");
    const result = if (parseIp4(entry)) |octets|
        ip4Key(octets)
    else if (parseIp6(entry)) |groups|
        ip6Key(groups)
    else
        text(unknown);
    assert(result.len > 0);
    return result;
}

fn text(comptime value: []const u8) ClientIp {
    comptime assert(value.len <= limits.ip_bytes_max);
    var ip: ClientIp = .{ .bytes = undefined, .len = value.len };
    @memcpy(ip.bytes[0..value.len], value);
    return ip;
}

/// Four decimal octets of at most 255, with no leading zero, so each address has one spelling.
fn parseIp4(entry: []const u8) ?[4]u8 {
    var octets: [4]u8 = undefined;
    var parts = std.mem.splitScalar(u8, entry, '.');
    for (&octets) |*octet| {
        const part = parts.next() orelse return null;
        if (part.len == 0 or part.len > 3) return null;
        if (part.len > 1 and part[0] == '0') return null;
        var value: u16 = 0;
        for (part) |c| {
            if (!std.ascii.isDigit(c)) return null;
            value = value * 10 + (c - '0');
        }
        if (value > 255) return null;
        octet.* = @intCast(value);
    }
    if (parts.next() != null) return null;
    return octets;
}

/// Eight groups of one to four hex digits, any run of zero groups written `::` once, and the
/// last two groups optionally a dotted IPv4 address. No zone, brackets or port.
fn parseIp6(entry: []const u8) ?[8]u16 {
    if (entry.len < 2 or entry.len > limits.ip_bytes_max) return null;
    const gap = std.mem.find(u8, entry, "::");
    if (gap) |at| {
        if (std.mem.find(u8, entry[at + 1 ..], "::") != null) return null;
        var head: [8]u16 = undefined;
        var tail: [8]u16 = undefined;
        const head_count = parseGroups(entry[0..at], &head, false) orelse return null;
        const tail_count = parseGroups(entry[at + 2 ..], &tail, true) orelse return null;
        // `::` stands for at least one zero group.
        if (head_count + tail_count > 7) return null;
        var groups: [8]u16 = @splat(0);
        @memcpy(groups[0..head_count], head[0..head_count]);
        @memcpy(groups[8 - tail_count ..], tail[0..tail_count]);
        return groups;
    }
    var groups: [8]u16 = undefined;
    const count = parseGroups(entry, &groups, true) orelse return null;
    if (count != 8) return null;
    return groups;
}

/// Groups separated by `:` into `groups`, and how many. Empty text is no groups. With
/// `ip4_tail`, the last part may be a dotted IPv4 address, which fills two groups.
fn parseGroups(part: []const u8, groups: *[8]u16, ip4_tail: bool) ?usize {
    if (part.len == 0) return 0;
    var count: usize = 0;
    var pieces = std.mem.splitScalar(u8, part, ':');
    // One pass per group, and one more that finds the end or a ninth group.
    for (0..groups.len + 1) |_| {
        const piece = pieces.next() orelse break;
        if (ip4_tail and pieces.peek() == null and std.mem.findScalar(u8, piece, '.') != null) {
            const octets = parseIp4(piece) orelse return null;
            if (count + 2 > groups.len) return null;
            groups[count] = @as(u16, octets[0]) << 8 | octets[1];
            groups[count + 1] = @as(u16, octets[2]) << 8 | octets[3];
            return count + 2;
        }
        if (piece.len == 0 or piece.len > 4 or count == groups.len) return null;
        groups[count] = std.fmt.parseInt(u16, piece, 16) catch return null;
        // `parseInt` takes a sign and underscores, which an address never holds.
        for (piece) |c| if (!std.ascii.isHex(c)) return null;
        count += 1;
    } else unreachable; // The ninth pass breaks or returns.
    return count;
}

fn ip4Key(octets: [4]u8) ClientIp {
    var ip: ClientIp = .{ .bytes = undefined, .len = 0 };
    var w: std.Io.Writer = .fixed(&ip.bytes);
    // 15 bytes at most, `255.255.255.255`.
    w.print("{d}.{d}.{d}.{d}", .{ octets[0], octets[1], octets[2], octets[3] }) catch unreachable;
    ip.len = @intCast(w.buffered().len);
    return ip;
}

fn ip6Key(groups: [8]u16) ClientIp {
    const mapped = std.mem.allEqual(u16, groups[0..5], 0) and groups[5] == 0xffff;
    if (mapped) return ip4Key(.{
        @intCast(groups[6] >> 8), @truncate(groups[6]),
        @intCast(groups[7] >> 8), @truncate(groups[7]),
    });
    var ip: ClientIp = .{ .bytes = undefined, .len = 0 };
    var w: std.Io.Writer = .fixed(&ip.bytes);
    // 24 bytes at most, `ffff:ffff:ffff:ffff::/64`.
    w.print("{x}:{x}:{x}:{x}::/64", .{ groups[0], groups[1], groups[2], groups[3] }) catch
        unreachable;
    ip.len = @intCast(w.buffered().len);
    return ip;
}

fn expectKey(expected: []const u8, header: ?[]const u8) !void {
    try std.testing.expectEqualStrings(expected, fromForwardedFor(header).slice());
}

test "an IPv4 address is its own key, and a missing or empty header is unknown" {
    try expectKey("203.0.113.9", "203.0.113.9");
    try expectKey("0.0.0.0", "0.0.0.0");
    try expectKey("255.255.255.255", " 255.255.255.255\t");
    try expectKey("unknown", null);
    try expectKey("unknown", "");
    try expectKey("unknown", " ");
    try std.testing.expect(fromForwardedFor(null).isUnknown());
    try std.testing.expect(!fromForwardedFor("10.0.0.1").isUnknown());
}

test "the last entry decides, so text a visitor puts before it changes nothing" {
    try expectKey("198.51.100.7", "203.0.113.9, 198.51.100.7");
    try expectKey("198.51.100.7", "unknown,junk,198.51.100.7");
    try expectKey("unknown", "198.51.100.7, ");
    try expectKey("unknown", "198.51.100.7, not an address");
}

test "an IPv4 address with a leading zero, a fifth part or an octet over 255 is unknown" {
    const refused = [_][]const u8{
        "01.2.3.4", "1.2.3",     "1.2.3.4.5", "256.1.1.1",  "1.2.3.-4",
        "1..3.4",   "1.2.3.4 5", "a.b.c.d",   "1.2.3.4:80", "+1.2.3.4",
    };
    for (refused) |header| try expectKey("unknown", header);
}

test "an IPv6 address counts by its /64" {
    try expectKey("2001:db8:0:1::/64", "2001:db8:0:1:aaaa:bbbb:cccc:dddd");
    try expectKey("2001:db8:0:1::/64", "2001:DB8::1:aaaa:bbbb:cccc:dddd");
    try expectKey("2001:db8:0:1::/64", "2001:0db8:0000:0001::1");
    try expectKey("0:0:0:0::/64", "::1");
    try expectKey("0:0:0:0::/64", "::");
    try expectKey("fe80:0:0:0::/64", "fe80::");
    try expectKey("1:2:3:4::/64", "1:2:3:4:5:6:7::");
    try expectKey("64:ff9b:0:0::/64", "64:ff9b::192.0.2.33");
}

test "an IPv4 address mapped into IPv6 is the IPv4 address" {
    try expectKey("203.0.113.9", "::ffff:203.0.113.9");
    try expectKey("203.0.113.9", "::ffff:cb00:7109");
    try expectKey("203.0.113.9", "0:0:0:0:0:ffff:203.0.113.9");
}

test "malformed IPv6 text is unknown" {
    const refused = [_][]const u8{
        ":",                ":::",              "1::2::3", "1:2:3:4:5:6:7:8:9",
        "1:2:3:4:5:6:7",    "12345::",          "g::1",    "[::1]",
        "::1%eth0",         "1:2:3:4:5:6:7::8", "::1.2.3", "1.2.3.4::",
        "::ffff:1.2.3.4:5", ":1:2:3:4:5:6:7",   "+1::",    "1_0::",
    };
    for (refused) |header| try expectKey("unknown", header);
}

test "the longest keys fit" {
    try expectKey("ffff:ffff:ffff:ffff::/64", "ffff:ffff:ffff:ffff:ffff:ffff:255.255.255.255");
    try std.testing.expectEqual(
        limits.ip_bytes_max,
        "ffff:ffff:ffff:ffff:ffff:ffff:255.255.255.255".len,
    );
}

const state = @import("state.zig");

const fuzz_corpus: []const []const u8 = &.{
    // A spoofed entry before the address Caddy wrote.
    state.fuzzInput(&.{
        .{ .slice = "1.1.1.1, 203.0.113.9" }, .{ .bytes = &[_]u8{ 203, 0, 113, 9 } },
    }),
    // An IPv6 address with an IPv4 tail.
    state.fuzzInput(&.{.{ .slice = "64:ff9b::192.0.2.33" }}),
};

test "fuzz: any header gives one key that fits, and an address written last is its key" {
    try std.testing.fuzz({}, checkClientIp, .{ .corpus = fuzz_corpus });
}

fn checkClientIp(_: void, smith: *std.testing.Smith) !void {
    var header_buffer: [256]u8 = undefined;
    const header = header_buffer[0..smith.slice(&header_buffer)];
    const key = fromForwardedFor(header);
    try std.testing.expect(key.len > 0 and key.len <= limits.ip_bytes_max);
    // The key is the same when anything is put before the last entry.
    var prefixed_buffer: [header_buffer.len + 16]u8 = undefined;
    const prefixed = try std.fmt.bufPrint(&prefixed_buffer, "6.6.6.6,{s}", .{header});
    try std.testing.expectEqualStrings(key.slice(), fromForwardedFor(prefixed).slice());
    // An address written after any header is its own key, or its /64.
    var octets: [4]u8 = undefined;
    smith.bytes(&octets);
    // Broken on purpose: this branch exists only to show that CI fails when the fuzzer finds
    // an input that breaks a property. No corpus entry has 77 here.
    try std.testing.expect(octets[0] != 77);
    var groups: [8]u16 = undefined;
    for (&groups) |*group| group.* = smith.value(u16);
    var written_buffer: [header_buffer.len + 64]u8 = undefined;
    const ip4 = try std.fmt.bufPrint(&written_buffer, "{s},{d}.{d}.{d}.{d}", .{
        header, octets[0], octets[1], octets[2], octets[3],
    });
    try std.testing.expectEqualStrings(ip4Key(octets).slice(), fromForwardedFor(ip4).slice());
    const ip6 = try std.fmt.bufPrint(&written_buffer, "{s},{x}:{x}:{x}:{x}:{x}:{x}:{x}:{x}", .{
        header,    groups[0], groups[1], groups[2],
        groups[3], groups[4], groups[5], groups[6],
        groups[7],
    });
    try std.testing.expectEqualStrings(ip6Key(groups).slice(), fromForwardedFor(ip6).slice());
}
