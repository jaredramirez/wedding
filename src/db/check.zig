//! The properties of a stored value that `apply.zig` asserts before it writes a row and the
//! loaders check after they read one, so the two sides of the boundary hold the same rule.
//! Each holds for what core produces from a clock `time.clock` accepts, with one exception at
//! the top of the time range: an expiry core adds to the clock can pass `time.timestamp_max`,
//! such as a login code made at 2099-12-31 23:55 UTC or a session made in the last 180 days
//! of 2099, and the next load refuses that row. Any other
//! row that fails one was written by something else, such as a hand edit with a database
//! client. For every such row a loader returns `error.StoredRowInvalid`
//! through `invalid`, never asserts, so one bad row fails the request or command that loaded
//! it and nothing else. A loader asserts only what a constraint in `0001_init.sql` makes
//! impossible to store otherwise, and its comment names the constraint.

const std = @import("std");
const assert = std.debug.assert;
const core = @import("core");
const limits = core.limits;
const forms = core.forms;

/// Where a stored value broke core's rule: its table, its row's id, and the column or rule.
/// Never the value, which may name a guest; an id below 1 is shown, since it names no one.
pub const Invalid = struct {
    table: []const u8,
    id: i64,
    /// The column whose value core refuses, or the rule the row breaks with others.
    column: []const u8,
    kind: Kind = .value,

    pub const Kind = enum {
        /// One column holds a value core refuses; setting that column right repairs it.
        value,
        /// The values are each fine, and together break a rule, such as two party-mates whose
        /// names match. Which row to change is the owner's to decide.
        rule,
        /// A change's statement found no row to change, or a loader's later read did not
        /// agree with its earlier one: something outside the code, such as a hand edit,
        /// changed or deleted the row between the two. `column` names the action, or what
        /// did not agree.
        missing,
    };

    /// What the line says before the row: what went wrong, by kind.
    pub fn lead(found: Invalid) []const u8 {
        return switch (found.kind) {
            .value, .rule => "a stored row breaks core's rules",
            .missing => "a change found its row changed since it was loaded",
        };
    }

    pub fn format(found: Invalid, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("{s} row {d}, {s}", .{ found.table, found.id, found.column });
    }
};

/// The last stored value a loader on this thread found invalid. It is the second file-level
/// `var` outside tests that implementing.md allows, and this is its proof. Only `invalid`
/// returns `error.StoredRowInvalid`, and it writes this right before it returns the error, so
/// a caught one always has its value written. `lastInvalid` is read only by whoever
/// caught that error on the same thread, before that thread loads anything else: the server's
/// `dispatch` for the request that failed, and the `wedding` tool for the command. So each
/// read sees what the failing load wrote. Each server request and each command runs on one
/// thread, and the outbox worker on its own.
threadlocal var last_invalid: Invalid = undefined;

pub const Error = error{StoredRowInvalid};

/// Records where a stored value broke core's rule, and returns the error that says so.
pub fn invalid(found: Invalid) Error {
    last_invalid = found;
    return error.StoredRowInvalid;
}

/// Where the last `error.StoredRowInvalid` on this thread came from.
pub fn lastInvalid() Invalid {
    return last_invalid;
}

/// A guest's name, exactly as `forms.parseText` returns one.
pub fn isName(name: []const u8) bool {
    return forms.isParsedName(name);
}

/// A party's label or a round's name, as `forms.parseText` returns one.
pub fn isLabel(label: []const u8) bool {
    const parsed = forms.parseText(.{ .text = label, .bytes_max = limits.label_bytes_max });
    return parsed == .text and parsed.text.len == label.len;
}

/// A party's message: empty, or what `forms.parseText` returns for a message.
pub fn isMessage(message: []const u8) bool {
    if (message.len == 0) return true;
    const parsed = forms.parseText(.{
        .text = message,
        .bytes_max = limits.message_bytes_max,
        .kind = .message,
    });
    return parsed == .text and parsed.text.len == message.len;
}

/// An email address as `email_address.normalize` returns one: trimmed, lowercase and valid.
pub fn isEmail(email: []const u8) bool {
    const normalized = core.email_address.normalize(email);
    return normalized == .address and std.mem.eql(u8, normalized.address.slice(), email);
}

/// `+1` and ten digits, as `phone.normalize` returns a number. The `guests_phone_check`
/// constraint accepts exactly these, as the db tests' agreement test checks.
pub fn isPhone(phone: []const u8) bool {
    const normalized = core.phone.normalize(phone) orelse return false;
    return std.mem.eql(u8, normalized.slice(), phone);
}

/// An invite token as `token.inviteToken` writes one. The `guests_invite_token_check`
/// constraint accepts exactly these.
pub fn isInviteToken(text: []const u8) bool {
    return core.token.parseInviteToken(text) != null;
}

pub fn assertName(name: []const u8) void {
    assert(isName(name));
}

pub fn assertLabel(label: []const u8) void {
    assert(isLabel(label));
}

pub fn assertMessage(message: []const u8) void {
    assert(isMessage(message));
}

pub fn assertEmail(email: []const u8) void {
    assert(isEmail(email));
}

pub fn assertPhone(phone: []const u8) void {
    assert(isPhone(phone));
}

pub fn assertInviteToken(text: []const u8) void {
    assert(isInviteToken(text));
}

pub fn assertIp(ip: []const u8) void {
    assert(ip.len <= limits.ip_bytes_max);
}

/// The `parties_max_plus_ones_check` constraint holds a stored limit to this.
pub fn assertMaxPlusOnes(max_plus_ones: i64) void {
    assert(max_plus_ones >= 0);
    assert(max_plus_ones <= limits.plus_ones_max);
}
