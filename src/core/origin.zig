//! The origin check. `dispatch` refuses any request that is not a GET or a HEAD unless its
//! `Origin` header is `BASE_URL`, byte for byte. A request with no `Origin`, or with
//! `Origin: null`, which a browser sends when it will not say, is refused too. There are no
//! CSRF tokens: browsers send `Origin` on every form post and fetch that is not a GET.
//!
//! So that comparison works, `config.zig` refuses at start-up a `BASE_URL` that is not exactly
//! what a browser sends as `Origin`: `baseUrlProblem` holds that rule.

const std = @import("std");
const assert = std.debug.assert;
const limits = @import("limits.zig");

/// Why a `BASE_URL` is not an origin as a browser writes it.
pub const Problem = enum {
    too_long,
    scheme,
    host,
    port,
    not_origin,

    pub fn message(problem: Problem) []const u8 {
        return switch (problem) {
            .too_long => std.fmt.comptimePrint(
                "must be at most {d} bytes",
                .{limits.base_url_bytes_max},
            ),
            .scheme => "must start with https:// or http://",
            .host => "must have a host of lower-case letters, digits, dots and hyphens, " ++
                "as a browser writes it",
            .port => "must have no port, or one from 1 to 65535 with no leading zero, " ++
                "and not :443 with https or :80 with http, which a browser leaves out",
            .not_origin => "must be an origin only: scheme, host and port, with no path, " ++
                "query, trailing slash or user name",
        };
    }
};

/// Null when `base_url` is an origin exactly as a browser serializes it in `Origin`: `http` or
/// `https`, a lower-case host name, and a port only when it is not the scheme's default.
pub fn baseUrlProblem(base_url: []const u8) ?Problem {
    if (base_url.len > limits.base_url_bytes_max) return .too_long;
    const default_port: []const u8, const rest = if (std.mem.startsWith(u8, base_url, "https://"))
        .{ "443", base_url["https://".len..] }
    else if (std.mem.startsWith(u8, base_url, "http://"))
        .{ "80", base_url["http://".len..] }
    else
        return .scheme;
    const host_end = std.mem.findAny(u8, rest, ":/?#@") orelse rest.len;
    const host = rest[0..host_end];
    if (!isHostName(host)) return .host;
    const after_host = rest[host_end..];
    if (after_host.len == 0) return null;
    if (after_host[0] != ':') return .not_origin;
    const port_end = std.mem.findAny(u8, after_host[1..], "/?#@") orelse after_host.len - 1;
    const port = after_host[1..][0..port_end];
    if (!isPort(port) or std.mem.eql(u8, port, default_port)) return .port;
    if (after_host.len != 1 + port.len) return .not_origin;
    return null;
}

/// Lower-case letters, digits, dots and hyphens, starting and ending with a letter or digit.
fn isHostName(host: []const u8) bool {
    if (host.len == 0) return false;
    for (host) |c| {
        const ok = (c >= 'a' and c <= 'z') or (c >= '0' and c <= '9') or c == '.' or c == '-';
        if (!ok) return false;
    }
    const edges = [_]u8{ host[0], host[host.len - 1] };
    for (edges) |c| if (c == '.' or c == '-') return false;
    return true;
}

/// 1 to 65535, in decimal with no leading zero.
fn isPort(port: []const u8) bool {
    if (port.len == 0 or port.len > 5 or port[0] == '0') return false;
    const value = std.fmt.parseInt(u32, port, 10) catch return false;
    return value <= std.math.maxInt(u16);
}

pub const Check = struct {
    /// `BASE_URL`, which `baseUrlProblem` accepted.
    base_url: []const u8,
    /// The request's `Origin` header, or null when it has none.
    origin: ?[]const u8,
};

/// Whether a request that is not a GET or a HEAD may run.
pub fn allows(check: Check) bool {
    assert(baseUrlProblem(check.base_url) == null);
    const origin = check.origin orelse return false;
    return std.mem.eql(u8, origin, check.base_url);
}

test "a base URL is accepted only as the origin a browser sends" {
    const accepted = [_][]const u8{
        "http://localhost:8080",
        "https://wedding.jaredramirez.omg.lol",
        "http://127.0.0.1:1",
        "https://example.com:8443",
    };
    for (accepted) |base_url| try std.testing.expectEqual(null, baseUrlProblem(base_url));
    const refused = [_]struct { []const u8, Problem }{
        .{ "ftp://example.com", .scheme },
        .{ "HTTPS://example.com", .scheme },
        .{ "https://", .host },
        .{ "http:///x", .host },
        .{ "https://Wedding.example.com", .host },
        .{ "https://-example.com", .host },
        .{ "https://example.com.", .host },
        .{ "https://[::1]:8080", .host },
        .{ "https://example.com:443", .port },
        .{ "http://localhost:80", .port },
        .{ "http://localhost:", .port },
        .{ "http://localhost:08080", .port },
        .{ "http://localhost:65536", .port },
        .{ "http://localhost:8080/", .not_origin },
        .{ "https://example.com/site", .not_origin },
        .{ "https://example.com?x", .not_origin },
        .{ "https://user@example.com", .not_origin },
        .{ "http://localhost:8080/x", .not_origin },
    };
    for (refused) |case| try std.testing.expectEqual(case[1], baseUrlProblem(case[0]).?);
    var long: [limits.base_url_bytes_max + 1]u8 = undefined;
    @memset(&long, 'a');
    @memcpy(long[0.."https://".len], "https://");
    try std.testing.expectEqual(.too_long, baseUrlProblem(&long).?);
}

test "only the base URL's own origin is allowed" {
    const base_url = "https://wedding.jaredramirez.omg.lol";
    try std.testing.expect(allows(.{ .base_url = base_url, .origin = base_url }));
    const refused = [_]?[]const u8{
        null,
        "null",
        "",
        "https://wedding.jaredramirez.omg.lol/",
        "http://wedding.jaredramirez.omg.lol",
        "https://wedding.jaredramirez.omg.lol:443",
        "https://evil.example",
        "https://wedding.jaredramirez.omg.lol.evil.example",
        "HTTPS://WEDDING.JAREDRAMIREZ.OMG.LOL",
    };
    for (refused) |origin| {
        try std.testing.expect(!allows(.{ .base_url = base_url, .origin = origin }));
    }
}

const state = @import("state.zig");

/// The bytes `Parts.fuzz` reads for a host. It maps each to a letter: `a` and `b` become `tu`.
const corpus_host: [Parts.host_bytes_max]u8 =
    "ab".* ++ @as([Parts.host_bytes_max - 2]u8, @splat(0));

const fuzz_corpus: []const []const u8 = &.{
    // `http://tu:8080` against itself: allowed.
    state.fuzzInput(&.{
        .{ .int = 0 },
        .{ .bytes = &corpus_host },
        .{ .int = 2 },
        .{ .int = 1 },
        .{ .int = 8080 },
        .{ .int = 0 },
    }),
    // `http://tu:8080` against the same with its first host letter in upper case: refused.
    // The values are, in the order `checkOrigin` reads them: https, host bytes, host length,
    // has a port, port, another origin, upper case, and the index of the letter.
    state.fuzzInput(&.{
        .{ .int = 0 },
        .{ .bytes = &corpus_host },
        .{ .int = 2 },
        .{ .int = 1 },
        .{ .int = 8080 },
        .{ .int = 0 },
        .{ .int = 1 },
        .{ .int = 0 },
    }),
};

test "fuzz: an Origin is allowed exactly when its scheme, host and port are the base URL's" {
    try std.testing.fuzz({}, checkOrigin, .{ .corpus = fuzz_corpus });
}

/// An origin built from parts, as a browser would write it.
const Parts = struct {
    https: bool,
    host: [host_bytes_max]u8,
    host_len: u8,
    /// Null for none.
    port: ?u16,

    const host_bytes_max = 12;

    fn fuzz(smith: *std.testing.Smith) Parts {
        var parts: Parts = undefined;
        parts.https = smith.value(bool);
        smith.bytes(&parts.host);
        // Each byte becomes a letter, so every host is a valid lower-case name.
        for (&parts.host) |*c| c.* = 'a' + c.* % 26;
        parts.host_len = smith.valueRangeAtMost(u8, 1, host_bytes_max);
        parts.port = if (smith.value(bool)) smith.valueRangeAtMost(u16, 1, 65535) else null;
        // A browser leaves out the scheme's default port.
        if (parts.port == @as(u16, if (parts.https) 443 else 80)) parts.port = null;
        return parts;
    }

    fn write(parts: *const Parts, buffer: []u8) []const u8 {
        var w: std.Io.Writer = .fixed(buffer);
        w.writeAll(if (parts.https) "https://" else "http://") catch unreachable;
        w.writeAll(parts.host[0..parts.host_len]) catch unreachable;
        if (parts.port) |port| w.print(":{d}", .{port}) catch unreachable;
        return w.buffered();
    }

    fn eql(parts: *const Parts, other: *const Parts) bool {
        return parts.https == other.https and parts.port == other.port and
            std.mem.eql(u8, parts.host[0..parts.host_len], other.host[0..other.host_len]);
    }
};

fn checkOrigin(_: void, smith: *std.testing.Smith) !void {
    const base = Parts.fuzz(smith);
    var base_buffer: [64]u8 = undefined;
    const base_url = base.write(&base_buffer);
    try std.testing.expectEqual(null, baseUrlProblem(base_url));
    // The same origin, or another one, possibly with one host letter in upper case.
    const other = if (smith.value(bool)) Parts.fuzz(smith) else base;
    var other_buffer: [64]u8 = undefined;
    const written = other.write(&other_buffer);
    const upper = smith.value(bool);
    if (upper) {
        const at = (if (other.https) "https://".len else "http://".len) +
            smith.index(other.host_len);
        other_buffer[at] = std.ascii.toUpper(other_buffer[at]);
    }
    const expected = !upper and base.eql(&other);
    try std.testing.expectEqual(expected, allows(.{ .base_url = base_url, .origin = written }));
    // A base URL with anything after the origin, or the default port written out, is refused.
    var longer_buffer: [80]u8 = undefined;
    const default_port = if (base.https) ":443" else ":80";
    const suffix = if (base.port == null and smith.value(bool)) default_port else "/";
    const longer = try std.fmt.bufPrint(&longer_buffer, "{s}{s}", .{ base_url, suffix });
    try std.testing.expect(baseUrlProblem(longer) != null);
}
