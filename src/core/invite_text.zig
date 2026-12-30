//! The text that invites a guest: the message template with the guest's first name and their
//! link filled in. The template is `src/tools/invite_message.txt`, and holds `{first_name}`
//! and `{link}`; any other brace is a mistake in it.

const std = @import("std");
const assert = std.debug.assert;
const limits = @import("limits.zig");
const token = @import("token.zig");
const state = @import("state.zig");

const first_name_placeholder = "{first_name}";
const link_placeholder = "{link}";

pub const Problem = enum {
    too_long,
    /// A brace that does not start `{first_name}` or `{link}`.
    unknown_placeholder,
    /// The template never writes the link, so the text would be useless.
    missing_link,
};

/// What is wrong with `template`, or null when `write` can use it.
pub fn check(template: []const u8) ?Problem {
    if (template.len > limits.invite_template_bytes_max) return .too_long;
    var has_link = false;
    var index: usize = 0;
    while (index < template.len) {
        const rest = template[index..];
        if (rest[0] == '}') return .unknown_placeholder;
        if (rest[0] != '{') {
            index += 1;
        } else if (std.mem.startsWith(u8, rest, first_name_placeholder)) {
            index += first_name_placeholder.len;
        } else if (std.mem.startsWith(u8, rest, link_placeholder)) {
            has_link = true;
            index += link_placeholder.len;
        } else {
            return .unknown_placeholder;
        }
    }
    if (!has_link) return .missing_link;
    return null;
}

/// The first word of a guest's name, as a text greets them.
pub fn firstName(name: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, name, " ");
    assert(trimmed.len > 0);
    const end = std.mem.findScalar(u8, trimmed, ' ') orelse trimmed.len;
    return trimmed[0..end];
}

pub const Invite = struct {
    /// Passed `check`.
    template: []const u8,
    guest_name: []const u8,
    /// `BASE_URL`, with no trailing slash.
    base_url: []const u8,
    invite_token: token.InviteToken,
};

/// Writes the text to send: the template with `{first_name}` and `{link}` filled in.
pub fn write(w: *std.Io.Writer, invite: *const Invite) std.Io.Writer.Error!void {
    assert(check(invite.template) == null);
    assert(invite.base_url.len > 0 and invite.base_url.len <= limits.base_url_bytes_max);
    assert(invite.base_url[invite.base_url.len - 1] != '/');
    const template = invite.template;
    var index: usize = 0;
    while (index < template.len) {
        const rest = template[index..];
        if (std.mem.startsWith(u8, rest, first_name_placeholder)) {
            try w.writeAll(firstName(invite.guest_name));
            index += first_name_placeholder.len;
        } else if (std.mem.startsWith(u8, rest, link_placeholder)) {
            try w.print("{s}/i/{s}", .{ invite.base_url, invite.invite_token.slice() });
            index += link_placeholder.len;
        } else {
            const next = std.mem.findScalarPos(u8, template, index, '{') orelse template.len;
            assert(next > index);
            try w.writeAll(template[index..next]);
            index = next;
        }
    }
}

const test_token = token.parseInviteToken("AAAAAAAAAAAAAAAAAAAAAQ").?;

test "a text greets the guest by first name and holds their link" {
    var buffer: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buffer);
    try write(&w, &.{
        .template = "Hi {first_name}! Save the date: {link}\nLove, {first_name}'s hosts",
        .guest_name = "Ana Maria Rivera",
        .base_url = "https://wedding.jaredramirez.omg.lol",
        .invite_token = test_token,
    });
    try std.testing.expectEqualStrings(
        "Hi Ana! Save the date: " ++
            "https://wedding.jaredramirez.omg.lol/i/AAAAAAAAAAAAAAAAAAAAAQ\nLove, Ana's hosts",
        w.buffered(),
    );
}

test "a one-word name is the first name" {
    try std.testing.expectEqualStrings("Mia", firstName("Mia"));
    try std.testing.expectEqualStrings("Mia", firstName(" Mia Rivera "));
}

test "a template needs the link and no brace but its placeholders" {
    try std.testing.expectEqual(null, check("{link}"));
    try std.testing.expectEqual(.missing_link, check("Hi {first_name}"));
    try std.testing.expectEqual(.unknown_placeholder, check("Hi {name} {link}"));
    try std.testing.expectEqual(.unknown_placeholder, check("{link} :}"));
    try std.testing.expectEqual(.unknown_placeholder, check("{link} {"));
}

test "a template of invite_template_bytes_max bytes passes and one more is too long" {
    var buffer: [limits.invite_template_bytes_max + 1]u8 = undefined;
    @memset(&buffer, 'x');
    buffer[0..link_placeholder.len].* = link_placeholder.*;
    try std.testing.expectEqual(null, check(buffer[0..limits.invite_template_bytes_max]));
    try std.testing.expectEqual(.too_long, check(&buffer));
}

const fuzz_corpus: []const []const u8 = &.{
    state.fuzzInput(&.{
        .{ .eos = false }, .{ .int = 1 },              .{ .int = 2 },
        .{ .eos = false }, .{ .int = 1 },              .{ .int = 1 },
        .{ .eos = false }, .{ .int = 1 },              .{ .int = 3 },
        .{ .eos = false }, .{ .int = 1 },              .{ .int = 0 },
        .{ .eos = true },  .{ .slice = "Ana Rivera" },
    }),
    state.fuzzInput(&.{
        .{ .eos = false }, .{ .int = 0 },      .{ .slice = "See {link} soon" },
        .{ .eos = true },  .{ .slice = "Bo" },
    }),
};

test "fuzz: any name and template render or are refused, and a text holds the link" {
    try std.testing.fuzz({}, checkInvite, .{ .corpus = fuzz_corpus });
}

/// Pieces a fuzzed template is built from, so most templates pass `check` and render.
const fuzz_pieces = [_][]const u8{ "{link}", "{first_name}", "Hi ", "!\n", "{", "}", "{name}" };
const fuzz_pieces_max = 8;
const fuzz_piece_bytes_max = 16;

fn checkInvite(_: void, smith: *std.testing.Smith) !void {
    var template_buffer: [fuzz_pieces_max * fuzz_piece_bytes_max]u8 = undefined;
    var template_len: usize = 0;
    var count: usize = 0;
    while (count < fuzz_pieces_max and !smith.eos()) : (count += 1) {
        const rest = template_buffer[template_len..][0..fuzz_piece_bytes_max];
        if (smith.value(bool)) {
            const piece = fuzz_pieces[smith.index(fuzz_pieces.len)];
            @memcpy(rest[0..piece.len], piece);
            template_len += piece.len;
        } else {
            template_len += smith.slice(rest);
        }
    }
    const template = template_buffer[0..template_len];
    var name_buffer: [limits.name_bytes_max]u8 = undefined;
    var name: []const u8 = name_buffer[0..smith.slice(&name_buffer)];
    if (std.mem.trim(u8, name, " ").len == 0) name = "Ana";
    const problem = check(template) orelse {
        const text_bytes_max = limits.name_bytes_max + limits.base_url_bytes_max + 32;
        var buffer: [template_buffer.len * text_bytes_max]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buffer);
        try write(&w, &.{
            .template = template,
            .guest_name = name,
            .base_url = "https://example.com",
            .invite_token = test_token,
        });
        // Each `{link}` in the template becomes one link in the text.
        const link = "https://example.com/i/AAAAAAAAAAAAAAAAAAAAAQ";
        const links = std.mem.count(u8, template, link_placeholder);
        try std.testing.expect(links > 0);
        try std.testing.expect(std.mem.count(u8, w.buffered(), link) >= links);
        return;
    };
    try std.testing.expect(problem != .too_long);
}
