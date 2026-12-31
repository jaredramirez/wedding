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
            try writeLink(w, invite.base_url, invite.invite_token);
            index += link_placeholder.len;
        } else {
            const next = std.mem.findScalarPos(u8, template, index, '{') orelse template.len;
            assert(next > index);
            try w.writeAll(template[index..next]);
            index = next;
        }
    }
}

/// Writes a guest's link, `BASE_URL/i/<token>`, as the text holds it and `wedding link`
/// prints it. `base_url` has no trailing slash.
pub fn writeLink(
    w: *std.Io.Writer,
    base_url: []const u8,
    invite_token: token.InviteToken,
) std.Io.Writer.Error!void {
    assert(base_url.len > 0 and base_url[base_url.len - 1] != '/');
    try w.print("{s}/i/{s}", .{ base_url, invite_token.slice() });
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

/// How a text travels as SMS: in GSM-7, the 7-bit alphabet every phone reads, when every
/// character is in it, and otherwise in UCS-2, two bytes a character.
pub const Encoding = enum { gsm7, ucs2 };

/// What sending `text` as SMS takes. A carrier splits a text longer than one message into
/// segments that each carry a header, so they hold less. An iMessage is not split.
pub const Segments = struct {
    encoding: Encoding,
    /// GSM-7 septets, where `^{}\[~]|€` and form feed take two, or UTF-16 code units.
    units: u32,
    segments: u32,
};

/// The units one message holds alone, and each holds when a text is split.
const Sizes = struct { one: u32, split: u32 };

const gsm7_sizes: Sizes = .{ .one = 160, .split = 153 };
const ucs2_sizes: Sizes = .{ .one = 70, .split = 67 };

/// GSM 03.38's basic table, beyond printable ASCII less `` ` ``, which is all in it.
const gsm7_basic = "£¥èéùìòÇØøÅåΔΦΓΛΩΠΨΣΘΞÆæßÉ¤¡ÄÖÑÜ§¿äöñüà\n\r";
/// Characters of the extension table, each sent as an escape and itself.
const gsm7_extension = "^{}\\[~]|€\x0c";

/// The segments `text`, valid UTF-8, takes as SMS. A segment boundary that would split an
/// escaped character moves it whole into the next segment, which this does not count; a text
/// near a boundary may take one segment more.
pub fn segments(text: []const u8) Segments {
    assert(std.unicode.utf8ValidateSlice(text));
    var septets: u32 = 0;
    var utf16_units: u32 = 0;
    var gsm7 = true;
    var view: std.unicode.Utf8Iterator = .{ .bytes = text, .i = 0 };
    // Each pass reads one character, which takes at least one byte.
    for (0..text.len) |_| {
        const c = view.nextCodepoint() orelse break;
        utf16_units += if (c > 0xffff) 2 else 1;
        if (!gsm7) continue;
        if (containsCodepoint(gsm7_extension, c)) {
            septets += 2;
        } else if ((c >= ' ' and c <= '~' and c != '`') or containsCodepoint(gsm7_basic, c)) {
            septets += 1;
        } else {
            gsm7 = false;
        }
    }
    const units = if (gsm7) septets else utf16_units;
    return .{
        .encoding = if (gsm7) .gsm7 else .ucs2,
        .units = units,
        .segments = segmentsOf(units, if (gsm7) gsm7_sizes else ucs2_sizes),
    };
}

fn containsCodepoint(set: []const u8, c: u21) bool {
    var view: std.unicode.Utf8Iterator = .{ .bytes = set, .i = 0 };
    for (0..set.len) |_| {
        const each = view.nextCodepoint() orelse return false;
        if (each == c) return true;
    }
    return false;
}

fn segmentsOf(units: u32, sizes: Sizes) u32 {
    if (units <= sizes.one) return 1;
    // `split` is never 0.
    return std.math.divCeil(u32, units, sizes.split) catch unreachable;
}

test "a text of up to 160 GSM-7 characters is one SMS, and longer ones take 153 each" {
    try std.testing.expectEqual(
        Segments{ .encoding = .gsm7, .units = 160, .segments = 1 },
        segments(as(160, "")),
    );
    try std.testing.expectEqual(
        Segments{ .encoding = .gsm7, .units = 161, .segments = 2 },
        segments(as(161, "")),
    );
    try std.testing.expectEqual(2, segments(as(306, "")).segments);
    try std.testing.expectEqual(3, segments(as(307, "")).segments);
    // `é`, `£` and a line break are in the alphabet; `€` and `{` take two septets each.
    try std.testing.expectEqual(
        Segments{ .encoding = .gsm7, .units = 3, .segments = 1 },
        segments("é£\n"),
    );
    try std.testing.expectEqual(
        Segments{ .encoding = .gsm7, .units = 4, .segments = 1 },
        segments("€{"),
    );
    try std.testing.expectEqual(2, segments(as(159, "€")).segments);
}

test "one character outside GSM-7 sends the text as UCS-2, 70 a message and 67 when split" {
    try std.testing.expectEqual(
        Segments{ .encoding = .ucs2, .units = 70, .segments = 1 },
        segments(as(69, "ó")),
    );
    try std.testing.expectEqual(
        Segments{ .encoding = .ucs2, .units = 71, .segments = 2 },
        segments(as(70, "ó")),
    );
    try std.testing.expectEqual(2, segments(as(133, "ó")).segments);
    try std.testing.expectEqual(3, segments(as(134, "ó")).segments);
    // A backtick is not in the alphabet, and an emoji takes two UTF-16 units.
    try std.testing.expectEqual(.ucs2, segments("`").encoding);
    try std.testing.expectEqual(
        Segments{ .encoding = .ucs2, .units = 2, .segments = 1 },
        segments("😀"),
    );
}

/// `count` letters `a`, then `tail`.
fn as(comptime letters_count: usize, comptime tail: []const u8) []const u8 {
    const letters: [letters_count]u8 = @splat('a');
    return &letters ++ tail;
}
