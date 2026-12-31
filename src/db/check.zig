//! The properties of a stored value that `apply.zig` asserts before it writes a row and
//! `load.zig` asserts after it reads one, so the two sides of the boundary check the same
//! thing. Each holds for anything core produces; a row that fails one was written by
//! something else.

const std = @import("std");
const assert = std.debug.assert;
const core = @import("core");
const limits = core.limits;
const forms = core.forms;

/// A guest's name, exactly as `forms.parseText` returns one.
pub fn assertName(name: []const u8) void {
    assert(forms.isParsedName(name));
}

/// A party's label or a round's name, as `forms.parseText` returns one.
pub fn assertLabel(label: []const u8) void {
    const parsed = forms.parseText(.{ .text = label, .bytes_max = limits.label_bytes_max });
    assert(parsed == .text);
    assert(parsed.text.len == label.len);
}

/// A party's message: empty, or what `forms.parseText` returns for a message.
pub fn assertMessage(message: []const u8) void {
    if (message.len == 0) return;
    const parsed = forms.parseText(.{
        .text = message,
        .bytes_max = limits.message_bytes_max,
        .kind = .message,
    });
    assert(parsed == .text);
    assert(parsed.text.len == message.len);
}

/// An email address as `email_address.normalize` returns one: trimmed, lowercase and valid.
pub fn assertEmail(email: []const u8) void {
    const normalized = core.email_address.normalize(email);
    assert(normalized == .address);
    assert(std.mem.eql(u8, normalized.address.slice(), email));
}

/// `+1` and ten digits, as `phone.normalize` returns a number.
pub fn assertPhone(phone: []const u8) void {
    const normalized = core.phone.normalize(phone).?;
    assert(std.mem.eql(u8, normalized.slice(), phone));
}

/// An invite token as `token.inviteToken` writes one.
pub fn assertInviteToken(text: []const u8) void {
    assert(core.token.parseInviteToken(text) != null);
}

pub fn assertIp(ip: []const u8) void {
    assert(ip.len <= limits.ip_bytes_max);
}

pub fn assertMaxPlusOnes(max_plus_ones: i64) void {
    assert(max_plus_ones >= 0);
    assert(max_plus_ones <= limits.plus_ones_max);
}
