//! Form fields into typed input, or errors by field. Each form also encodes back into
//! fields, which is how the fuzz target checks that parsing loses nothing.
//!
//! Unknown fields are ignored, so a browser or htmx may send more than a form asks for. A
//! field sent twice is an error, since it is not clear which value was meant.

const std = @import("std");
const assert = std.debug.assert;
const limits = @import("limits.zig");
const state = @import("state.zig");
const email_address = @import("email_address.zig");
const token = @import("token.zig");

const EmailAddress = email_address.EmailAddress;
const GuestId = state.GuestId;

pub const Field = struct {
    name: []const u8,
    value: []const u8,
};

/// Which field an error is about. An RSVP form names each member's fields by guest id.
pub const FieldName = union(enum) {
    email,
    code,
    name,
    dietary,
    message,
    attendance: GuestId,
    member_dietary: GuestId,
    /// The form as a whole.
    form,
};

pub const Problem = enum {
    missing,
    repeated,
    empty,
    too_long,
    /// Not a value this field takes, such as a code that is not six digits.
    invalid,
    /// More members than a party can have.
    too_many,
};

pub const FieldError = struct {
    field: FieldName,
    problem: Problem,
};

pub const Errors = struct {
    items: [limits.form_errors_max]FieldError = undefined,
    count: u8 = 0,

    pub fn slice(errors: *const Errors) []const FieldError {
        return errors.items[0..errors.count];
    }

    /// Adds `item` unless the same field already has an error.
    pub fn add(errors: *Errors, item: FieldError) void {
        for (errors.slice()) |existing| {
            if (std.meta.eql(existing.field, item.field)) return;
        }
        assert(errors.count < limits.form_errors_max);
        errors.items[errors.count] = item;
        errors.count += 1;
    }
};

pub fn Parsed(comptime Form: type) type {
    return union(enum) {
        form: Form,
        errors: Errors,
    };
}

// Field names, as the views will write them.
pub const email_field = "email";
pub const code_field = "code";
pub const name_field = "name";
pub const dietary_field = "dietary";
pub const message_field = "message";
pub const attendance_prefix = "attendance-";
pub const member_dietary_prefix = "dietary-";

/// The email on `POST /i/:token`, `POST /login` and `POST /party/members/:id/email`.
pub const EmailForm = struct {
    email: EmailAddress,
};

pub fn parseEmail(fields: []const Field) Parsed(EmailForm) {
    assert(fields.len <= limits.form_fields_max);
    var errors: Errors = .{};
    const email = readEmail(fields, &errors);
    if (errors.count > 0) return .{ .errors = errors };
    return .{ .form = .{ .email = email.? } };
}

/// Fields point into `form`.
pub fn encodeEmail(form: *const EmailForm, out: *[1]Field) []const Field {
    out[0] = .{ .name = email_field, .value = form.email.slice() };
    return out;
}

/// The email and code on `POST /login/code`.
pub const CodeForm = struct {
    email: EmailAddress,
    code: token.LoginCode,
};

pub fn parseCode(fields: []const Field) Parsed(CodeForm) {
    assert(fields.len <= limits.form_fields_max);
    var errors: Errors = .{};
    const email = readEmail(fields, &errors);
    const code = readCode(fields, &errors);
    if (errors.count > 0) return .{ .errors = errors };
    return .{ .form = .{ .email = email.?, .code = code.? } };
}

pub fn encodeCode(form: *const CodeForm, out: *[2]Field) []const Field {
    out[0] = .{ .name = email_field, .value = form.email.slice() };
    out[1] = .{ .name = code_field, .value = form.code.slice() };
    return out;
}

/// A plus-one's name and dietary need, on `POST /party/plus-ones` and
/// `POST /party/plus-ones/:id`. Both are required.
pub const PlusOneForm = struct {
    /// Trimmed, and points into the field's value.
    name: []const u8,
    dietary: state.Dietary,
};

pub fn parsePlusOne(fields: []const Field) Parsed(PlusOneForm) {
    assert(fields.len <= limits.form_fields_max);
    var errors: Errors = .{};
    const name = readName(fields, &errors);
    const dietary = readEnum(state.Dietary, fields, .dietary, &errors);
    if (errors.count > 0) return .{ .errors = errors };
    return .{ .form = .{ .name = name.?, .dietary = dietary.? } };
}

pub fn encodePlusOne(form: *const PlusOneForm, out: *[2]Field) []const Field {
    out[0] = .{ .name = name_field, .value = form.name };
    out[1] = .{ .name = dietary_field, .value = @tagName(form.dietary) };
    return out;
}

/// One listed member's answer on the RSVP form.
pub const Answer = struct {
    guest: GuestId,
    rsvp: state.Rsvp,
    dietary: state.Dietary,
};

/// `POST /rsvp`: an attendance and a dietary need for each listed member, as
/// `attendance-<guest id>` and `dietary-<guest id>`, and the party's message, which the
/// form always carries. `rsvp.decideSave` refuses a form that leaves out a listed member.
pub const RsvpForm = struct {
    answers: [limits.party_members_max]Answer,
    answers_count: u8,
    /// Trimmed, and points into the field's value. Empty when the field is.
    message: []const u8,

    pub fn slice(form: *const RsvpForm) []const Answer {
        return form.answers[0..form.answers_count];
    }
};

pub fn parseRsvp(fields: []const Field) Parsed(RsvpForm) {
    assert(fields.len <= limits.form_fields_max);
    var errors: Errors = .{};
    var partial: PartialAnswers = .{};
    for (fields) |field| {
        const member = memberField(field.name) orelse continue;
        partial.read(member, field.value, &errors);
    }
    var form: RsvpForm = .{ .answers = undefined, .answers_count = 0, .message = "" };
    for (partial.slice()) |answer| {
        const rsvp = answer.rsvp orelse {
            errors.add(.{ .field = .{ .attendance = answer.guest }, .problem = .missing });
            continue;
        };
        const dietary = answer.dietary orelse {
            errors.add(.{ .field = .{ .member_dietary = answer.guest }, .problem = .missing });
            continue;
        };
        form.answers[form.answers_count] = .{
            .guest = answer.guest,
            .rsvp = rsvp,
            .dietary = dietary,
        };
        form.answers_count += 1;
    }
    form.message = readMessage(fields, &errors);
    if (errors.count > 0) return .{ .errors = errors };
    return .{ .form = form };
}

/// Field names for an encoded RSVP form, which hold guest ids.
pub const RsvpNames = [2 * limits.party_members_max][attendance_prefix.len + 20]u8;

/// Fields point into `form` and `names`.
pub fn encodeRsvp(
    form: *const RsvpForm,
    names: *RsvpNames,
    out: *[2 * limits.party_members_max + 1]Field,
) []const Field {
    var count: usize = 0;
    for (form.slice(), 0..) |answer, index| {
        const id = @backingInt(answer.guest);
        const attendance = std.fmt.bufPrint(&names[2 * index], attendance_prefix ++ "{d}", .{id});
        const dietary = std.fmt.bufPrint(
            &names[2 * index + 1],
            member_dietary_prefix ++ "{d}",
            .{id},
        );
        // A name buffer holds the longer prefix and the 19 digits of any positive i64.
        out[count] = .{ .name = attendance catch unreachable, .value = @tagName(answer.rsvp) };
        out[count + 1] = .{ .name = dietary catch unreachable, .value = @tagName(answer.dietary) };
        count += 2;
    }
    out[count] = .{ .name = message_field, .value = form.message };
    return out[0 .. count + 1];
}

const MemberField = struct {
    guest: GuestId,
    kind: enum { attendance, dietary },
};

/// `attendance-<id>` or `dietary-<id>`, with the id a positive decimal with no leading zero.
/// Any other name is not a member's field.
fn memberField(name: []const u8) ?MemberField {
    if (std.mem.startsWith(u8, name, attendance_prefix)) {
        const guest = parseId(name[attendance_prefix.len..]) orelse return null;
        return .{ .guest = guest, .kind = .attendance };
    }
    if (std.mem.startsWith(u8, name, member_dietary_prefix)) {
        const guest = parseId(name[member_dietary_prefix.len..]) orelse return null;
        return .{ .guest = guest, .kind = .dietary };
    }
    return null;
}

/// A positive id as `std.fmt` prints it, or null.
pub fn parseId(text: []const u8) ?GuestId {
    // Up to 18 digits always fits in an i64.
    if (text.len == 0 or text.len > 18 or text[0] == '0') return null;
    var value: i64 = 0;
    for (text) |c| {
        if (!std.ascii.isDigit(c)) return null;
        value = value * 10 + (c - '0');
    }
    assert(value > 0);
    return @fromBackingInt(value);
}

/// What a refused form sent as `name`, to put back in the form: the value when the field was
/// sent once, or null. It is not parsed, so it is anything the guest typed, except that a value
/// which is not valid UTF-8 or holds a NUL comes back empty: the page is UTF-8, and a browser
/// sends neither from a field a guest typed in.
pub fn typedValue(fields: []const Field, name: []const u8) ?[]const u8 {
    var found: ?[]const u8 = null;
    for (fields) |field| {
        if (!std.mem.eql(u8, field.name, name)) continue;
        if (found != null) return null;
        found = field.value;
    }
    const value = found orelse return null;
    if (!std.unicode.utf8ValidateSlice(value)) return "";
    if (std.mem.indexOfScalar(u8, value, 0) != null) return "";
    return value;
}

/// What a refused form sent as its email, to put back in the form: `typedValue`'s, or empty
/// when it was not sent once or is longer than any email, which its error says.
pub fn typedEmail(fields: []const Field) []const u8 {
    const typed = typedValue(fields, email_field) orelse return "";
    return if (typed.len > limits.email_bytes_max) "" else typed;
}

/// The choice a refused form sent as `name`, when it was sent once and is one of `E`'s.
pub fn typedEnum(comptime E: type, fields: []const Field, name: []const u8) ?E {
    return enumValue(E, typedValue(fields, name) orelse return null);
}

pub const TypedAnswer = struct {
    rsvp: ?state.Rsvp,
    dietary: ?state.Dietary,
};

/// What a refused RSVP form chose for `guest`, so the form comes back as it was sent and the
/// guest does not choose again.
pub fn typedAnswer(fields: []const Field, guest: GuestId) TypedAnswer {
    var attendance: [attendance_prefix.len + 20]u8 = undefined;
    var dietary: [member_dietary_prefix.len + 20]u8 = undefined;
    const id = @backingInt(guest);
    // Each buffer holds its prefix and the 19 digits of any positive i64.
    const attendance_name = std.fmt.bufPrint(&attendance, attendance_prefix ++ "{d}", .{id});
    const dietary_name = std.fmt.bufPrint(&dietary, member_dietary_prefix ++ "{d}", .{id});
    return .{
        .rsvp = typedEnum(state.Rsvp, fields, attendance_name catch unreachable),
        .dietary = typedEnum(state.Dietary, fields, dietary_name catch unreachable),
    };
}

const PartialAnswer = struct {
    guest: GuestId,
    rsvp: ?state.Rsvp = null,
    dietary: ?state.Dietary = null,
};

const PartialAnswers = struct {
    items: [limits.party_members_max]PartialAnswer = undefined,
    count: u8 = 0,

    fn slice(answers: *const PartialAnswers) []const PartialAnswer {
        return answers.items[0..answers.count];
    }

    fn read(
        answers: *PartialAnswers,
        member: MemberField,
        value: []const u8,
        errors: *Errors,
    ) void {
        const answer = answers.find(member.guest) orelse {
            errors.add(.{ .field = .form, .problem = .too_many });
            return;
        };
        switch (member.kind) {
            .attendance => {
                const field: FieldName = .{ .attendance = member.guest };
                if (answer.rsvp != null) return errors.add(
                    .{ .field = field, .problem = .repeated },
                );
                answer.rsvp = enumValue(state.Rsvp, value) orelse
                    return errors.add(.{ .field = field, .problem = .invalid });
            },
            .dietary => {
                const field: FieldName = .{ .member_dietary = member.guest };
                if (answer.dietary != null) return errors.add(
                    .{ .field = field, .problem = .repeated },
                );
                answer.dietary = enumValue(state.Dietary, value) orelse
                    return errors.add(.{ .field = field, .problem = .invalid });
            },
        }
    }

    /// The answer for `guest`, added if new, or null when the form already has as many
    /// members as a party can.
    fn find(answers: *PartialAnswers, guest: GuestId) ?*PartialAnswer {
        for (answers.items[0..answers.count]) |*answer| {
            if (answer.guest == guest) return answer;
        }
        if (answers.count == answers.items.len) return null;
        answers.items[answers.count] = .{ .guest = guest };
        answers.count += 1;
        return &answers.items[answers.count - 1];
    }
};

/// The one value of `name`, or null after adding an error when it is missing or repeated.
fn single(fields: []const Field, name: []const u8, field: FieldName, errors: *Errors) ?[]const u8 {
    var found: ?[]const u8 = null;
    for (fields) |candidate| {
        if (!std.mem.eql(u8, candidate.name, name)) continue;
        if (found != null) {
            errors.add(.{ .field = field, .problem = .repeated });
            return null;
        }
        found = candidate.value;
    }
    if (found == null) errors.add(.{ .field = field, .problem = .missing });
    return found;
}

fn readEmail(fields: []const Field, errors: *Errors) ?EmailAddress {
    const value = single(fields, email_field, .email, errors) orelse return null;
    return switch (email_address.normalize(value)) {
        .address => |address| address,
        .refused => |problem| {
            errors.add(.{ .field = .email, .problem = switch (problem) {
                .empty => .empty,
                .too_long => .too_long,
                .invalid => .invalid,
            } });
            return null;
        },
    };
}

fn readCode(fields: []const Field, errors: *Errors) ?token.LoginCode {
    const value = single(fields, code_field, .code, errors) orelse return null;
    // People type codes with spaces, or paste them with a newline.
    var digits: [token.login_code_digits]u8 = undefined;
    var digits_len: usize = 0;
    for (std.mem.trim(u8, value, " \t\r\n")) |c| {
        if (c == ' ') continue;
        if (digits_len == digits.len) return invalidCode(errors);
        digits[digits_len] = c;
        digits_len += 1;
    }
    if (digits_len == 0) {
        errors.add(.{ .field = .code, .problem = .empty });
        return null;
    }
    return token.parseLoginCode(digits[0..digits_len]) orelse invalidCode(errors);
}

fn invalidCode(errors: *Errors) ?token.LoginCode {
    errors.add(.{ .field = .code, .problem = .invalid });
    return null;
}

fn readName(fields: []const Field, errors: *Errors) ?[]const u8 {
    const value = single(fields, name_field, .name, errors) orelse return null;
    return switch (parseText(.{ .text = value, .bytes_max = limits.name_bytes_max })) {
        .text => |text| text,
        .refused => |problem| {
            errors.add(.{ .field = .name, .problem = problem });
            return null;
        },
    };
}

fn readMessage(fields: []const Field, errors: *Errors) []const u8 {
    // Every RSVP form carries the message field, so a save never clears a message by leaving
    // the field out. An empty field clears it.
    const value = single(fields, message_field, .message, errors) orelse return "";
    const text = parseText(
        .{ .text = value, .bytes_max = limits.message_bytes_max, .kind = .message },
    );
    return switch (text) {
        .text => |trimmed| trimmed,
        .refused => |problem| {
            if (problem != .empty) errors.add(.{ .field = .message, .problem = problem });
            return "";
        },
    };
}

fn readEnum(comptime E: type, fields: []const Field, field: FieldName, errors: *Errors) ?E {
    const value = single(fields, @tagName(field), field, errors) orelse return null;
    return enumValue(E, value) orelse {
        errors.add(.{ .field = field, .problem = .invalid });
        return null;
    };
}

fn enumValue(comptime E: type, value: []const u8) ?E {
    return std.meta.stringToEnum(E, value);
}

pub const TextKind = enum {
    /// A name or a party label: one line, with nothing invisible in it that could make two
    /// names that look the same differ.
    name,
    /// The party's message: anything a paste may carry but control characters, since the
    /// guest cannot see an invisible character to take it out.
    message,
};

pub const TextOptions = struct {
    text: []const u8,
    bytes_max: u32,
    kind: TextKind = .name,
};

pub const ParsedText = union(enum) {
    /// Points into the input.
    text: []const u8,
    refused: Problem,
};

/// Text a guest or the guest list gives, without leading or trailing spaces, Unicode ones
/// included. This function owns trimming and the rule for what a name may hold:
/// `state.namesMatch` compares names it returned, and `isParsedName` says whether a text is
/// one.
///
/// It must be valid UTF-8, since Postgres refuses anything else. A message refuses only
/// control characters other than line breaks and tabs. A name or label also refuses line
/// breaks, tabs and the line and paragraph separators, every bidi mark, embedding, override
/// and isolate, and every character that shows nothing, so two names that look alike are
/// the same bytes unless someone means them not to be. Two exceptions keep real names and
/// emoji: a zero-width joiner or non-joiner between two non-ASCII code points, as Persian and
/// the Indic scripts and emoji sequences use them, and a variation selector or tag character
/// after a visible character. Text with no visible character is empty.
pub fn parseText(options: TextOptions) ParsedText {
    if (!std.unicode.utf8ValidateSlice(options.text)) return .{ .refused = .invalid };
    const trimmed = trimSpaces(options.text);
    if (trimmed.len == 0) return .{ .refused = .empty };
    if (trimmed.len > options.bytes_max) return .{ .refused = .too_long };
    var code_points = std.unicode.Utf8View.initUnchecked(trimmed).iterator();
    var visible = false;
    var previous: ?u21 = null;
    // Each code point takes at least one byte.
    for (0..trimmed.len) |_| {
        const code_point = code_points.nextCodepoint() orelse break;
        const refused = switch (options.kind) {
            .message => isControl(code_point) and !isLineBreak(code_point),
            .name => isRefusedInName(code_point, previous, visible),
        };
        if (refused) return .{ .refused = .invalid };
        if (options.kind == .name and previous != null and isJoiner(previous.?) and
            !joins(code_point)) return .{ .refused = .invalid };
        if (!isBlank(code_point)) visible = true;
        previous = code_point;
    }
    // Trimmed text ends in a code point that is not a space.
    if (options.kind == .name and isJoiner(previous.?)) return .{ .refused = .invalid };
    if (!visible) return .{ .refused = .empty };
    return .{ .text = trimmed };
}

/// Whether `text` is a name exactly as `parseText` returns it, which every name a decision
/// or the model takes must be: a handler or command that skipped parsing is a bug.
pub fn isParsedName(text: []const u8) bool {
    return switch (parseText(.{ .text = text, .bytes_max = limits.name_bytes_max })) {
        .text => |parsed| parsed.len == text.len,
        .refused => false,
    };
}

fn isRefusedInName(code_point: u21, previous: ?u21, visible: bool) bool {
    if (isControl(code_point) or isLineBreak(code_point) or isBidi(code_point)) return true;
    if (std.mem.findScalar(u21, &zero_width_code_points, code_point) != null) return true;
    if (std.mem.findScalar(u21, &blank_code_points, code_point) != null) return true;
    if (isJoiner(code_point)) return previous == null or !joins(previous.?);
    if (isSelectorOrTag(code_point)) return !visible;
    return false;
}

fn isJoiner(code_point: u21) bool {
    return code_point == 0x200c or code_point == 0x200d;
}

/// Whether a joiner may stand beside `code_point` in a name: it is not ASCII or a joiner.
fn joins(code_point: u21) bool {
    return code_point >= 0x80 and !isJoiner(code_point);
}

/// `text` without the spaces, Unicode ones included, at its start and end. `text` is UTF-8.
fn trimSpaces(text: []const u8) []const u8 {
    var start: usize = 0;
    var view = std.unicode.Utf8View.initUnchecked(text).iterator();
    for (0..text.len) |_| {
        const code_point = view.nextCodepoint() orelse break;
        if (!isSpace(code_point)) break;
        start = view.i;
    }
    var end = text.len;
    for (0..text.len) |_| {
        if (end == start) break;
        var first = end - 1;
        // A code point starts at a byte that is not `10xxxxxx`, at most three bytes back.
        while (first > start and text[first] & 0xc0 == 0x80) first -= 1;
        // `text` is valid UTF-8 and `first` starts a code point, so this decodes.
        const code_point = std.unicode.utf8Decode(text[first..end]) catch unreachable;
        if (!isSpace(code_point)) break;
        end = first;
    }
    return text[start..end];
}

/// C0 controls, DEL and C1 controls.
fn isControl(code_point: u21) bool {
    return code_point < 0x20 or (code_point >= 0x7f and code_point <= 0x9f);
}

/// Line breaks and tabs, and the line and paragraph separators.
fn isLineBreak(code_point: u21) bool {
    return code_point == '\n' or code_point == '\r' or code_point == '\t' or
        code_point == 0x2028 or code_point == 0x2029;
}

/// The bidi marks, embeddings, overrides and isolates.
fn isBidi(code_point: u21) bool {
    return code_point == 0x061c or code_point == 0x200e or code_point == 0x200f or
        (code_point >= 0x202a and code_point <= 0x202e) or
        (code_point >= 0x2066 and code_point <= 0x2069);
}

/// The zero-width characters other than the joiners.
const zero_width_code_points = [_]u21{
    0x200b, // Zero width space
    0x2060, // Word joiner
    0xfeff, // Zero width no-break space, the byte order mark
};

/// Characters a font draws as nothing, besides spaces, bidi characters and zero-width ones.
const blank_code_points = [_]u21{
    0x00ad, // Soft hyphen
    0x034f, // Combining grapheme joiner
    0x115f, // Hangul choseong filler
    0x1160, // Hangul jungseong filler
    0x180e, // Mongolian vowel separator
    0x2061, // Function application
    0x2062, // Invisible times
    0x2063, // Invisible separator
    0x2064, // Invisible plus
    0x2800, // Braille pattern blank
    0x3164, // Hangul filler
    0xffa0, // Halfwidth Hangul filler
};

/// Variation selectors and tag characters, which change how the character before them is
/// drawn, as in emoji and the England flag.
fn isSelectorOrTag(code_point: u21) bool {
    return (code_point >= 0xfe00 and code_point <= 0xfe0f) or
        (code_point >= 0xe0100 and code_point <= 0xe01ef) or
        (code_point >= 0xe0000 and code_point <= 0xe007f);
}

/// Whether `code_point` shows nothing on its own.
fn isBlank(code_point: u21) bool {
    return isSpace(code_point) or isControl(code_point) or isBidi(code_point) or
        isJoiner(code_point) or isSelectorOrTag(code_point) or
        std.mem.findScalar(u21, &zero_width_code_points, code_point) != null or
        std.mem.findScalar(u21, &blank_code_points, code_point) != null;
}

/// The space separators of Unicode's `Zs` category, and the line and paragraph separators.
const space_code_points = [_]u21{
    0x0020, 0x00a0, 0x1680, 0x2000, 0x2001, 0x2002, 0x2003, 0x2004, 0x2005, 0x2006,
    0x2007, 0x2008, 0x2009, 0x200a, 0x2028, 0x2029, 0x202f, 0x205f, 0x3000,
};

fn isSpace(code_point: u21) bool {
    if (code_point == '\t' or code_point == '\n' or code_point == '\r') return true;
    return std.mem.findScalar(u21, &space_code_points, code_point) != null;
}

fn expectErrors(expected: []const FieldError, errors: Errors) !void {
    try std.testing.expectEqual(expected.len, errors.count);
    for (expected, errors.slice()) |want, got| {
        try std.testing.expect(std.meta.eql(want, got));
    }
}

test "an email form normalises its address" {
    const parsed = parseEmail(&.{
        .{ .name = "email", .value = " Ana@Example.com " },
        .{ .name = "submit", .value = "Save" },
    });
    try std.testing.expectEqualStrings("ana@example.com", parsed.form.email.slice());
}

test "an email form names a missing, repeated or invalid email" {
    try expectErrors(&.{.{ .field = .email, .problem = .missing }}, parseEmail(&.{}).errors);
    const twice = parseEmail(&.{
        .{ .name = "email", .value = "a@b.co" },
        .{ .name = "email", .value = "c@d.co" },
    });
    try expectErrors(&.{.{ .field = .email, .problem = .repeated }}, twice.errors);
    const invalid = parseEmail(&.{.{ .name = "email", .value = "ana" }});
    try expectErrors(&.{.{ .field = .email, .problem = .invalid }}, invalid.errors);
    const empty = parseEmail(&.{.{ .name = "email", .value = "  " }});
    try expectErrors(&.{.{ .field = .email, .problem = .empty }}, empty.errors);
}

test "a code may be typed with spaces, and must be six digits" {
    const spaced = parseCode(&.{
        .{ .name = "email", .value = "a@b.co" },
        .{ .name = "code", .value = " 012 345\n" },
    });
    try std.testing.expectEqualStrings("012345", spaced.form.code.slice());
    const cases = [_]struct { []const u8, Problem }{
        .{ "01234", .invalid }, .{ "0123456", .invalid }, .{ "01234a", .invalid }, .{ " ", .empty },
    };
    for (cases) |case| {
        const parsed = parseCode(&.{
            .{ .name = "email", .value = "a@b.co" },
            .{ .name = "code", .value = case[0] },
        });
        try expectErrors(&.{.{ .field = .code, .problem = case[1] }}, parsed.errors);
    }
}

test "a code form reports every bad field at once" {
    const parsed = parseCode(&.{.{ .name = "code", .value = "x" }});
    try expectErrors(&.{
        .{ .field = .email, .problem = .missing },
        .{ .field = .code, .problem = .invalid },
    }, parsed.errors);
}

test "a plus-one needs a name and a dietary need" {
    const parsed = parsePlusOne(&.{
        .{ .name = "name", .value = "  Jo Park " },
        .{ .name = "dietary", .value = "gluten_free" },
    });
    try std.testing.expectEqualStrings("Jo Park", parsed.form.name);
    try std.testing.expectEqual(.gluten_free, parsed.form.dietary);
    const missing = parsePlusOne(&.{.{ .name = "name", .value = "" }});
    try expectErrors(&.{
        .{ .field = .name, .problem = .empty },
        .{ .field = .dietary, .problem = .missing },
    }, missing.errors);
    const bad = parsePlusOne(&.{
        .{ .name = "name", .value = "Jo\x00" },
        .{ .name = "dietary", .value = "vegan" },
    });
    try expectErrors(&.{
        .{ .field = .name, .problem = .invalid },
        .{ .field = .dietary, .problem = .invalid },
    }, bad.errors);
}

test "a name of name_bytes_max bytes is accepted and one byte more is too long" {
    var buffer: [limits.name_bytes_max + 1]u8 = undefined;
    @memset(&buffer, 'a');
    const at_limit = parsePlusOne(&.{
        .{ .name = "name", .value = buffer[0..limits.name_bytes_max] },
        .{ .name = "dietary", .value = "none" },
    });
    try std.testing.expectEqual(limits.name_bytes_max, at_limit.form.name.len);
    const over = parsePlusOne(&.{
        .{ .name = "name", .value = &buffer },
        .{ .name = "dietary", .value = "none" },
    });
    try expectErrors(&.{.{ .field = .name, .problem = .too_long }}, over.errors);
}

test "an RSVP form reads each member's pair of fields and the message" {
    const parsed = parseRsvp(&.{
        .{ .name = "attendance-12", .value = "yes" },
        .{ .name = "dietary-7", .value = "vegetarian" },
        .{ .name = "dietary-12", .value = "none" },
        .{ .name = "attendance-7", .value = "no" },
        .{ .name = "message", .value = "\r\nSee you there!\r\nLove, A\r\n" },
        .{ .name = "attendance-012", .value = "yes" },
    });
    const answers = parsed.form.slice();
    try std.testing.expectEqual(2, answers.len);
    try std.testing.expectEqual(
        Answer{ .guest = @fromBackingInt(12), .rsvp = .yes, .dietary = .none },
        answers[0],
    );
    try std.testing.expectEqual(
        Answer{ .guest = @fromBackingInt(7), .rsvp = .no, .dietary = .vegetarian },
        answers[1],
    );
    try std.testing.expectEqualStrings("See you there!\r\nLove, A", parsed.form.message);
}

test "an RSVP form names an incomplete pair, a bad value and a repeated field" {
    const parsed = parseRsvp(&.{
        .{ .name = "attendance-1", .value = "maybe" },
        .{ .name = "dietary-1", .value = "none" },
        .{ .name = "attendance-2", .value = "yes" },
        .{ .name = "dietary-3", .value = "none" },
        .{ .name = "dietary-3", .value = "none" },
        .{ .name = "message", .value = "a" },
        .{ .name = "message", .value = "b" },
    });
    try expectErrors(&.{
        .{ .field = .{ .attendance = @fromBackingInt(1) }, .problem = .invalid },
        .{ .field = .{ .member_dietary = @fromBackingInt(3) }, .problem = .repeated },
        .{ .field = .{ .member_dietary = @fromBackingInt(2) }, .problem = .missing },
        .{ .field = .{ .attendance = @fromBackingInt(3) }, .problem = .missing },
        .{ .field = .message, .problem = .repeated },
    }, parsed.errors);
}

test "an RSVP form takes party_members_max members and refuses one more" {
    var names: [limits.party_members_max + 1][2][24]u8 = undefined;
    var fields: [1 + 2 * (limits.party_members_max + 1)]Field = undefined;
    fields[0] = .{ .name = "message", .value = "" };
    for (&names, 0..) |*pair, index| {
        const id = index + 1;
        const attendance = try std.fmt.bufPrint(&pair[0], "attendance-{d}", .{id});
        const dietary = try std.fmt.bufPrint(&pair[1], "dietary-{d}", .{id});
        fields[1 + 2 * index] = .{ .name = attendance, .value = "yes" };
        fields[2 + 2 * index] = .{ .name = dietary, .value = "none" };
    }
    const at_limit = parseRsvp(fields[0 .. 1 + 2 * limits.party_members_max]);
    try std.testing.expectEqual(limits.party_members_max, at_limit.form.answers_count);
    const over = parseRsvp(&fields);
    try expectErrors(&.{.{ .field = .form, .problem = .too_many }}, over.errors);
}

test "a refused form gives back each value sent once, and each valid choice" {
    const fields = [_]Field{
        .{ .name = "attendance-7", .value = "no" },
        .{ .name = "dietary-7", .value = "vegan" },
        .{ .name = "attendance-12", .value = "yes" },
        .{ .name = "attendance-12", .value = "no" },
        .{ .name = "dietary-12", .value = "gluten_free" },
        .{ .name = "message", .value = " too\x01long " },
    };
    try std.testing.expectEqual(
        TypedAnswer{ .rsvp = .no, .dietary = null },
        typedAnswer(&fields, @fromBackingInt(7)),
    );
    // Sent twice, so neither value is the one meant.
    try std.testing.expectEqual(
        TypedAnswer{ .rsvp = null, .dietary = .gluten_free },
        typedAnswer(&fields, @fromBackingInt(12)),
    );
    try std.testing.expectEqual(
        TypedAnswer{ .rsvp = null, .dietary = null },
        typedAnswer(&fields, @fromBackingInt(1)),
    );
    try std.testing.expectEqualStrings(" too\x01long ", typedValue(&fields, "message").?);
    try std.testing.expectEqual(null, typedValue(&fields, "attendance-12"));
    try std.testing.expectEqual(null, typedValue(&fields, "name"));
}

test "a typed value that is not valid UTF-8 or holds a NUL comes back empty" {
    const fields = [_]Field{
        .{ .name = "message", .value = "\xff\xfe" },
        .{ .name = "name", .value = "a\x00b" },
        .{ .name = "email", .value = "caf\xc3" },
        .{ .name = "dietary", .value = "\x00" },
        .{ .name = "code", .value = "caf\xc3\xa9 \u{202e}" },
    };
    for ([_][]const u8{ "message", "name", "email" }) |name| {
        try std.testing.expectEqualStrings("", typedValue(&fields, name).?);
    }
    try std.testing.expectEqual(null, typedEnum(state.Dietary, &fields, "dietary"));
    // Valid UTF-8 comes back byte for byte, invisible characters and all.
    try std.testing.expectEqualStrings("caf\xc3\xa9 \u{202e}", typedValue(&fields, "code").?);
    try std.testing.expectEqualStrings("", typedEmail(&fields));
}

test "a typed email comes back unless it was sent twice or is longer than any email" {
    const local_bytes = limits.email_bytes_max - "@b.co".len;
    const long: []const u8 = &(@as([local_bytes]u8, @splat('a')) ++ "@b.co".*);
    try std.testing.expectEqualStrings(long, typedEmail(&.{.{ .name = "email", .value = long }}));
    const longer = "a" ++ long;
    try std.testing.expectEqualStrings("", typedEmail(&.{.{ .name = "email", .value = longer }}));
    try std.testing.expectEqualStrings("", typedEmail(&.{
        .{ .name = "email", .value = "a@b.co" },
        .{ .name = "email", .value = "c@d.co" },
    }));
}

test "an RSVP form must carry the message field, and an empty one clears the message" {
    const missing = parseRsvp(&.{
        .{ .name = "attendance-1", .value = "yes" },
        .{ .name = "dietary-1", .value = "none" },
    });
    try expectErrors(&.{.{ .field = .message, .problem = .missing }}, missing.errors);
    const blank = parseRsvp(&.{.{ .name = "message", .value = " \n " }});
    try std.testing.expectEqualStrings("", blank.form.message);
}

test "a message of message_bytes_max bytes is kept, and a longer one is refused" {
    var buffer: [limits.message_bytes_max + 1]u8 = undefined;
    @memset(&buffer, 'm');
    const at_limit = parseRsvp(
        &.{.{ .name = "message", .value = buffer[0..limits.message_bytes_max] }},
    );
    try std.testing.expectEqual(limits.message_bytes_max, at_limit.form.message.len);
    const over = parseRsvp(&.{.{ .name = "message", .value = &buffer }});
    try expectErrors(&.{.{ .field = .message, .problem = .too_long }}, over.errors);
}

test "text must be valid UTF-8 and hold no control or invisible character" {
    const invalid = [_][]const u8{
        // Not UTF-8: a stray byte, a cut sequence and an encoded surrogate.
        "Ana\xff",
        "Ana\xc3",
        "\xed\xa0\x80",
        // A C1 control, DEL and NUL.
        "An\xc2\x85a",
        "Ana\x7f",
        "Ana\x00",
        // In a name, a right-to-left override, a zero-width space and a byte order mark.
        "Ana\xe2\x80\xae",
        "A\xe2\x80\x8bna",
        "\xef\xbb\xbfAna",
    };
    for (invalid) |text| {
        const parsed = parseText(.{ .text = text, .bytes_max = limits.name_bytes_max });
        try std.testing.expectEqual(ParsedText{ .refused = .invalid }, parsed);
    }
    const accented = parseText(.{ .text = " Ána Núñez ", .bytes_max = limits.name_bytes_max });
    try std.testing.expectEqualStrings("Ána Núñez", accented.text);
    const lines = parseText(
        .{ .text = "See you\r\n\tsoon", .bytes_max = limits.message_bytes_max, .kind = .message },
    );
    try std.testing.expectEqualStrings("See you\r\n\tsoon", lines.text);
}

test "a name of only spaces is empty, and spaces are trimmed" {
    // A no-break space, an ideographic space, and an en space between ASCII ones.
    for ([_][]const u8{ "\u{00a0}", "\u{3000}", " \u{2002} " }) |text| {
        const parsed = parseText(.{ .text = text, .bytes_max = limits.name_bytes_max });
        try std.testing.expectEqual(ParsedText{ .refused = .empty }, parsed);
    }
    const spaced = parseText(
        .{ .text = "\u{00a0}Jo\u{3000}", .bytes_max = limits.name_bytes_max },
    );
    try std.testing.expectEqualStrings("Jo", spaced.text);
}

test "names in any script, with their joiners, marks and emoji, are accepted" {
    const names = [_][]const u8{
        "\u{0639}\u{0644}\u{06cc}\u{200c}\u{0631}\u{0636}\u{0627}", // Alireza, in Persian
        "\u{0915}\u{094d}\u{200d}\u{0937}", // A Devanagari half form
        "\u{0645}\u{062d}\u{0645}\u{062f}", // Arabic
        "\u{05e9}\u{05e8}\u{05d4}", // Hebrew
        "\u{0e2a}\u{0e21}\u{0e0a}\u{0e32}\u{0e22}", // Thai
        "\u{ae40}\u{bbfc}\u{c900}", // Korean
        "\u{738b}\u{82b3}", // Chinese
        "O'Brien",
        "D\u{2019}Angelo",
        "Jean-Luc",
        "Col\u{00b7}lell", // A middle dot
        "Jose\u{0301}", // A combining acute accent
        "Sam \u{1f44b}\u{1f3fd}", // A skin tone
        "Ana \u{1f1f2}\u{1f1fd}", // A flag
        "Ana 1\u{fe0f}\u{20e3}", // A keycap
        "\u{1f468}\u{200d}\u{1f469}\u{200d}\u{1f467}", // A family, joined
        "\u{1f3f4}\u{e0067}\u{e0062}\u{e0065}\u{e006e}\u{e0067}\u{e007f}", // England's flag
    };
    for (names) |name| {
        const parsed = parseText(.{ .text = name, .bytes_max = limits.name_bytes_max });
        try std.testing.expectEqualStrings(name, parsed.text);
        try std.testing.expect(isParsedName(name));
    }
}

test "a name that differs invisibly from another is refused" {
    const look_alikes = [_][]const u8{
        "Ana\u{200d}", // A joiner at the end
        "\u{200c}Ana", // A joiner at the start
        "An\u{200d}a", // A joiner between ASCII letters
        "\u{0639}\u{200d}\u{200d}\u{0644}", // Two joiners together
        "\u{0639}\u{0644}\u{200c}", // A joiner at the end, after an Arabic letter
        "\u{200d}\u{0639}\u{0644}", // A joiner at the start, before an Arabic letter
        "An\u{00ad}a", // A soft hyphen
        "A\u{034f}na", // A combining grapheme joiner
        "Ana\u{3164}", // Hangul filler
        "\u{2800}Ana", // Braille pattern blank
        "A\u{180e}na", // Mongolian vowel separator
        "A\u{2063}na", // Invisible separator
        "\u{3164}", // A filler alone
        "\u{fe0f}Ana", // A variation selector before any visible character
        "\u{e0041}Ana", // A tag character before any visible character
    };
    for (look_alikes) |name| {
        const parsed = parseText(.{ .text = name, .bytes_max = limits.name_bytes_max });
        try std.testing.expectEqual(ParsedText{ .refused = .invalid }, parsed);
        try std.testing.expect(!isParsedName(name));
    }
    // Not trimmed, or not text at all, so not a parsed name.
    for ([_][]const u8{ " Ana", "Jo ", "\u{00a0}Jo", "", "Ana\xff" }) |text| {
        try std.testing.expect(!isParsedName(text));
    }
}

test "each code point the text rule names, and its neighbours, in a name and in a message" {
    const Case = struct { code_point: u21, in_name: bool, in_message: bool };
    const cases = [_]Case{
        // Controls, refused everywhere, and the characters beside their ranges.
        .{ .code_point = 0x00, .in_name = false, .in_message = false },
        .{ .code_point = 0x1f, .in_name = false, .in_message = false },
        .{ .code_point = 0x20, .in_name = true, .in_message = true },
        .{ .code_point = 0x7e, .in_name = true, .in_message = true },
        .{ .code_point = 0x7f, .in_name = false, .in_message = false },
        .{ .code_point = 0x80, .in_name = false, .in_message = false },
        .{ .code_point = 0x9f, .in_name = false, .in_message = false },
        .{ .code_point = 0xa0, .in_name = true, .in_message = true },
        // Line breaks, tabs and separators: the message only.
        .{ .code_point = '\n', .in_name = false, .in_message = true },
        .{ .code_point = '\r', .in_name = false, .in_message = true },
        .{ .code_point = '\t', .in_name = false, .in_message = true },
        .{ .code_point = 0x2028, .in_name = false, .in_message = true },
        .{ .code_point = 0x2029, .in_name = false, .in_message = true },
        // Bidi marks, embeddings, overrides and isolates: the message only.
        .{ .code_point = 0x061c, .in_name = false, .in_message = true },
        .{ .code_point = 0x200e, .in_name = false, .in_message = true },
        .{ .code_point = 0x200f, .in_name = false, .in_message = true },
        .{ .code_point = 0x202a, .in_name = false, .in_message = true },
        .{ .code_point = 0x202e, .in_name = false, .in_message = true },
        .{ .code_point = 0x202f, .in_name = true, .in_message = true },
        .{ .code_point = 0x2065, .in_name = true, .in_message = true },
        .{ .code_point = 0x2066, .in_name = false, .in_message = true },
        .{ .code_point = 0x2069, .in_name = false, .in_message = true },
        .{ .code_point = 0x206a, .in_name = true, .in_message = true },
        // Zero-width characters, and the joiners between ASCII letters: the message only.
        .{ .code_point = 0x200b, .in_name = false, .in_message = true },
        .{ .code_point = 0x200c, .in_name = false, .in_message = true },
        .{ .code_point = 0x200d, .in_name = false, .in_message = true },
        .{ .code_point = 0x2060, .in_name = false, .in_message = true },
        .{ .code_point = 0xfeff, .in_name = false, .in_message = true },
        // Characters that show nothing: the message only.
        .{ .code_point = 0x00ad, .in_name = false, .in_message = true },
        .{ .code_point = 0x034f, .in_name = false, .in_message = true },
        .{ .code_point = 0x115f, .in_name = false, .in_message = true },
        .{ .code_point = 0x1160, .in_name = false, .in_message = true },
        .{ .code_point = 0x180e, .in_name = false, .in_message = true },
        .{ .code_point = 0x2061, .in_name = false, .in_message = true },
        .{ .code_point = 0x2062, .in_name = false, .in_message = true },
        .{ .code_point = 0x2063, .in_name = false, .in_message = true },
        .{ .code_point = 0x2064, .in_name = false, .in_message = true },
        .{ .code_point = 0x2800, .in_name = false, .in_message = true },
        .{ .code_point = 0x3164, .in_name = false, .in_message = true },
        .{ .code_point = 0xffa0, .in_name = false, .in_message = true },
        // Variation selectors and tags after a visible character, and their neighbours.
        .{ .code_point = 0xfdff, .in_name = true, .in_message = true },
        .{ .code_point = 0xfe00, .in_name = true, .in_message = true },
        .{ .code_point = 0xfe0f, .in_name = true, .in_message = true },
        .{ .code_point = 0xfe10, .in_name = true, .in_message = true },
        .{ .code_point = 0xe0000, .in_name = true, .in_message = true },
        .{ .code_point = 0xe007f, .in_name = true, .in_message = true },
        .{ .code_point = 0xe0100, .in_name = true, .in_message = true },
        .{ .code_point = 0xe01ef, .in_name = true, .in_message = true },
    };
    for (cases) |case| {
        // The code point between two ASCII letters.
        var buffer: [6]u8 = undefined;
        buffer[0] = 'A';
        // Every code point in the table is a scalar value, which encodes in four bytes or fewer.
        const length = std.unicode.utf8Encode(case.code_point, buffer[1..5]) catch unreachable;
        buffer[1 + length] = 'B';
        const text = buffer[0 .. length + 2];
        const name = parseText(.{ .text = text, .bytes_max = limits.name_bytes_max });
        const message = parseText(
            .{ .text = text, .bytes_max = limits.message_bytes_max, .kind = .message },
        );
        try std.testing.expectEqual(case.in_name, name == .text);
        try std.testing.expectEqual(case.in_message, message == .text);
        if (!case.in_name) try std.testing.expectEqual(ParsedText{ .refused = .invalid }, name);
    }
}

test "a message keeps invisible and bidi characters a paste may carry" {
    // A couple with a heart, joined by zero-width joiners, in a whole RSVP form.
    const emoji = "Can't wait! \u{1f469}\u{200d}\u{2764}\u{fe0f}\u{200d}\u{1f468}";
    const rsvp = parseRsvp(&.{.{ .name = "message", .value = emoji }});
    try std.testing.expectEqualStrings(emoji, rsvp.form.message);
    // A phone number wrapped in a left-to-right embedding, as some contact cards paste it.
    const pasted = "Call me: \u{202a}+1 555 010 1234\u{202c}";
    const card = parseRsvp(&.{.{ .name = "message", .value = pasted }});
    try std.testing.expectEqualStrings(pasted, card.form.message);
}

/// Names the fuzzer picks from, so it reaches every form's fields as often as junk.
const fuzz_names = [_][]const u8{
    "email",        "code",      "name",      "dietary",       "message",   "attendance-1",
    "attendance-2", "dietary-1", "dietary-2", "attendance-01", "dietary-x",
};
/// Values the fuzzer picks from, besides bytes of its own.
const fuzz_values = [_][]const u8{
    "a@b.co", "123456", "Jo", "none", "vegetarian", "yes", "no", "pending", " ", "",
};
const fuzz_fields_max = 12;
const fuzz_value_bytes_max = 64;

// Each corpus entry is Smith input: a u64 per choice and a u32 length before each byte run.
const fuzz_corpus: []const []const u8 = &.{
    // Fields that make every form parse: an email, a code, a plus-one, and one member's RSVP
    // with a message.
    fuzzFieldsInput(&.{
        .{ "email", "a@b.co" },           .{ "code", "123456" },      .{ "name", "Jo" },
        .{ "dietary", "vegetarian" },     .{ "attendance-1", "yes" }, .{ "dietary-1", "none" },
        .{ "message", "See you there!" },
    }),
    // A blank email, a five-digit code, and an RSVP with a member numbered `01` and no
    // message.
    fuzzFieldsInput(&.{
        .{ "email", " " },        .{ "code", "12345" }, .{ "attendance-01", "yes" },
        .{ "dietary-1", "none" },
    }),
};

/// Smith input for `checkForms` that makes it read `fields`, each a name from `fuzz_names`
/// and a value from `fuzz_values` or, when not there, bytes of its own.
fn fuzzFieldsInput(comptime fields: []const struct { []const u8, []const u8 }) []const u8 {
    comptime {
        var choices: []const state.FuzzChoice = &.{};
        for (fields) |field| {
            const name, const value = field;
            const name_index = for (fuzz_names, 0..) |each, index| {
                if (std.mem.eql(u8, each, name)) break index;
            } else unreachable; // Every name a corpus entry uses is in `fuzz_names`.
            const value_choices: []const state.FuzzChoice = for (fuzz_values, 0..) |each, index| {
                if (std.mem.eql(u8, each, value)) break &.{ .{ .int = 1 }, .{ .int = index } };
            } else &.{ .{ .int = 0 }, .{ .slice = value } };
            const name_choices = [_]state.FuzzChoice{ .{ .eos = false }, .{ .int = name_index } };
            choices = choices ++ &name_choices ++ value_choices;
        }
        return state.fuzzInput(choices ++ &[_]state.FuzzChoice{.{ .eos = true }});
    }
}

test "fuzz: any fields parse or return errors by field, and a parsed form encodes back" {
    try std.testing.fuzz({}, checkForms, .{ .corpus = fuzz_corpus });
}

fn checkForms(_: void, smith: *std.testing.Smith) !void {
    var values: [fuzz_fields_max][fuzz_value_bytes_max]u8 = undefined;
    var fields_buffer: [fuzz_fields_max]Field = undefined;
    var count: usize = 0;
    while (count < fuzz_fields_max and !smith.eos()) : (count += 1) {
        const name = fuzz_names[smith.index(fuzz_names.len)];
        const value = if (smith.value(bool))
            fuzz_values[smith.index(fuzz_values.len)]
        else
            values[count][0..smith.slice(&values[count])];
        fields_buffer[count] = .{ .name = name, .value = value };
    }
    const fields = fields_buffer[0..count];
    try checkEmailForm(fields);
    try checkCodeForm(fields);
    try checkPlusOneForm(fields);
    try checkRsvpForm(fields);
}

fn checkEmailForm(fields: []const Field) !void {
    switch (parseEmail(fields)) {
        .form => |form| {
            var out: [1]Field = undefined;
            const again = parseEmail(encodeEmail(&form, &out));
            try std.testing.expectEqualStrings(form.email.slice(), again.form.email.slice());
        },
        .errors => |errors| try std.testing.expect(errors.count > 0),
    }
}

fn checkCodeForm(fields: []const Field) !void {
    switch (parseCode(fields)) {
        .form => |form| {
            var out: [2]Field = undefined;
            const again = parseCode(encodeCode(&form, &out));
            try std.testing.expectEqualStrings(form.email.slice(), again.form.email.slice());
            try std.testing.expectEqual(form.code, again.form.code);
        },
        .errors => |errors| try std.testing.expect(errors.count > 0),
    }
}

fn checkPlusOneForm(fields: []const Field) !void {
    switch (parsePlusOne(fields)) {
        .form => |form| {
            var out: [2]Field = undefined;
            const again = parsePlusOne(encodePlusOne(&form, &out));
            try std.testing.expectEqualStrings(form.name, again.form.name);
            try std.testing.expectEqual(form.dietary, again.form.dietary);
        },
        .errors => |errors| try std.testing.expect(errors.count > 0),
    }
}

fn checkRsvpForm(fields: []const Field) !void {
    switch (parseRsvp(fields)) {
        .form => |form| {
            var names: RsvpNames = undefined;
            var out: [2 * limits.party_members_max + 1]Field = undefined;
            const again = parseRsvp(encodeRsvp(&form, &names, &out));
            try std.testing.expectEqualSlices(Answer, form.slice(), again.form.slice());
            try std.testing.expectEqualStrings(form.message, again.form.message);
        },
        .errors => |errors| try std.testing.expect(errors.count > 0),
    }
}
