//! The guest list: CSV bytes into typed rows, or errors by row, and rows back into CSV.
//!
//! Records follow RFC 4180: fields are separated by commas, a field may be quoted with `"`,
//! a quote inside a quoted field is doubled, and lines end in LF or CRLF. Blank lines are
//! skipped, and so is the byte order mark spreadsheets write. An error names the line its
//! record starts on, counting from 1, so it points at what a text editor shows even after a
//! blank line or a quoted line break.

const std = @import("std");
const assert = std.debug.assert;
const limits = @import("limits.zig");
const state = @import("state.zig");
const forms = @import("forms.zig");
const phone = @import("phone.zig");

pub const header = "round,party,name,phone,invited_by,plus_ones";
pub const Column = enum { round, party, name, phone, invited_by, plus_ones };
const columns_count = @typeInfo(Column).@"enum".field_names.len;
const byte_order_mark = "\xef\xbb\xbf";

/// One listed guest. Text fields are trimmed and point into `Buffers.text`.
pub const GuestRow = struct {
    /// The line its record starts on, for errors the import finds later.
    line: u32,
    round: []const u8,
    party: []const u8,
    name: []const u8,
    phone: ?phone.Phone,
    invited_by: state.Inviter,
    plus_ones: u8,
};

pub const Problem = enum {
    /// The first row is not `header`.
    header,
    field_count,
    /// A quote that does not open or close a field. Nothing after it can be read.
    stray_quote,
    /// A quoted field with no closing quote. Nothing after it can be read.
    unclosed_quote,
    empty,
    too_long,
    /// Not valid UTF-8, or holds a control character.
    invalid_text,
    invalid_phone,
    invalid_inviter,
    invalid_plus_ones,
    /// The party already lists a matching name: see `state.namesMatch`.
    duplicate_name,
    /// An earlier row puts this party in another round.
    party_in_two_rounds,
    /// The party lists more than `party_members_max` people.
    party_too_large,
    /// The party's plus-ones add up to more than `plus_ones_max`.
    too_many_plus_ones,
    too_many_rounds,
    too_many_parties,
    too_many_rows,
    file_too_large,
};

pub const RowError = struct {
    /// The line the record starts on.
    line: u32,
    /// Null when the problem is the row as a whole.
    column: ?Column,
    problem: Problem,
};

/// Memory a parse writes into, sized by the caller from `limits`.
pub const Buffers = struct {
    /// Unquoted field text. At least as long as the file.
    text: []u8,
    /// At least `limits.csv_rows_max`.
    rows: []GuestRow,
};

pub const Parsed = struct {
    /// Every row when `errors_count` is 0. Points into `Buffers.rows`.
    rows: []const GuestRow,
    /// The first `csv_errors_max` errors.
    errors: [limits.csv_errors_max]RowError = undefined,
    errors_count: u32 = 0,

    pub fn listedErrors(parsed: *const Parsed) []const RowError {
        return parsed.errors[0..@min(parsed.errors_count, limits.csv_errors_max)];
    }

    fn addError(parsed: *Parsed, item: RowError) void {
        if (parsed.errors_count < limits.csv_errors_max) parsed.errors[parsed.errors_count] = item;
        parsed.errors_count += 1;
    }
};

/// Reads a guest list. Any error refuses the whole file, so the rows are only for a file
/// without errors.
pub fn parseGuestList(bytes: []const u8, buffers: Buffers) Parsed {
    assert(buffers.rows.len >= limits.csv_rows_max);
    var parsed: Parsed = .{ .rows = buffers.rows[0..0] };
    if (bytes.len > limits.csv_file_bytes_max) {
        parsed.addError(.{ .line = 1, .column = null, .problem = .file_too_large });
        return parsed;
    }
    assert(buffers.text.len >= bytes.len);
    const content = if (std.mem.startsWith(u8, bytes, byte_order_mark)) bytes[3..] else bytes;
    var reader: Reader = .{ .bytes = content, .text = buffers.text };
    var rows_count: usize = 0;
    var records_count: u32 = 0;
    var counts: Counts = .{};
    // Each record takes at least one byte, so there are at most as many as bytes, plus the end.
    for (0..content.len + 1) |_| {
        var fields: [limits.csv_fields_max][]const u8 = undefined;
        const record = reader.next(&fields) orelse break;
        records_count += 1;
        const line = reader.record_line;
        const stored = switch (record) {
            .fields => |count| fields[0..@min(count, fields.len)],
            .failed => |problem| {
                // A broken quote leaves no way to tell where the next field starts.
                parsed.addError(.{ .line = line, .column = null, .problem = problem });
                break;
            },
        };
        if (records_count == 1) {
            if (!isHeader(stored)) {
                parsed.addError(.{ .line = line, .column = null, .problem = .header });
            }
            continue;
        }
        if (records_count - 1 > limits.csv_rows_max) {
            parsed.addError(.{ .line = line, .column = null, .problem = .too_many_rows });
            break;
        }
        const valid = readRow(&parsed, .{ .line = line, .fields = stored }) orelse continue;
        if (checkAgainst(&parsed, buffers.rows[0..rows_count], valid, &counts)) {
            buffers.rows[rows_count] = valid;
            rows_count += 1;
        }
    } else unreachable; // `reader.next` returns null by the time it has read every byte.
    if (records_count == 0) parsed.addError(.{ .line = 1, .column = null, .problem = .header });
    parsed.rows = buffers.rows[0..rows_count];
    return parsed;
}

fn isHeader(fields: []const []const u8) bool {
    if (fields.len != columns_count) return false;
    for (fields, @typeInfo(Column).@"enum".field_names) |field, name| {
        if (!std.mem.eql(u8, std.mem.trim(u8, field, " \t"), name)) return false;
    }
    return true;
}

const Record = struct {
    line: u32,
    fields: []const []const u8,
};

fn readRow(parsed: *Parsed, record: Record) ?GuestRow {
    if (record.fields.len != columns_count) {
        parsed.addError(.{ .line = record.line, .column = null, .problem = .field_count });
        return null;
    }
    const errors_before = parsed.errors_count;
    const at: RowAt = .{ .parsed = parsed, .line = record.line };
    const row: GuestRow = .{
        .line = record.line,
        .round = at.text(.round, record.fields[0], limits.label_bytes_max),
        .party = at.text(.party, record.fields[1], limits.label_bytes_max),
        .name = at.text(.name, record.fields[2], limits.name_bytes_max),
        .phone = at.phoneNumber(record.fields[3]),
        .invited_by = at.inviter(record.fields[4]),
        .plus_ones = at.plusOnes(record.fields[5]),
    };
    if (parsed.errors_count > errors_before) return null;
    return row;
}

/// Reads one row's fields, adding an error for each that is wrong. A wrong field reads as a
/// placeholder, and `readRow` drops the row.
const RowAt = struct {
    parsed: *Parsed,
    line: u32,

    fn fail(at: RowAt, column: Column, problem: Problem) void {
        at.parsed.addError(.{ .line = at.line, .column = column, .problem = problem });
    }

    fn text(at: RowAt, column: Column, field: []const u8, bytes_max: u32) []const u8 {
        return switch (forms.parseText(.{ .text = field, .bytes_max = bytes_max })) {
            .text => |trimmed| trimmed,
            .refused => |problem| {
                at.fail(column, switch (problem) {
                    .empty => .empty,
                    .too_long => .too_long,
                    .invalid, .missing, .repeated, .too_many => .invalid_text,
                });
                return "";
            },
        };
    }

    fn phoneNumber(at: RowAt, field: []const u8) ?phone.Phone {
        if (std.mem.trim(u8, field, " \t").len == 0) return null;
        return phone.normalize(field) orelse {
            at.fail(.phone, .invalid_phone);
            return null;
        };
    }

    fn inviter(at: RowAt, field: []const u8) state.Inviter {
        const trimmed = std.mem.trim(u8, field, " \t");
        if (std.ascii.eqlIgnoreCase(trimmed, "bride")) return .bride;
        if (std.ascii.eqlIgnoreCase(trimmed, "groom")) return .groom;
        at.fail(.invited_by, .invalid_inviter);
        return .bride;
    }

    fn plusOnes(at: RowAt, field: []const u8) u8 {
        const trimmed = std.mem.trim(u8, field, " \t");
        if (trimmed.len == 0) return 0;
        // One digit covers every count up to `plus_ones_max`.
        if (trimmed.len == 1 and std.ascii.isDigit(trimmed[0])) {
            const count = trimmed[0] - '0';
            if (count <= limits.plus_ones_max) return count;
        }
        at.fail(.plus_ones, .invalid_plus_ones);
        return 0;
    }
};

comptime {
    assert(limits.plus_ones_max <= 9); // `plusOnes` reads one digit.
}

const Counts = struct {
    rounds: u32 = 0,
    parties: u32 = 0,
};

/// What earlier rows say about this row's party and round.
const Seen = struct {
    round_seen: bool = false,
    party_seen: bool = false,
    /// The round an earlier row put the party in.
    party_round: []const u8 = "",
    name_seen: bool = false,
    members_count: u32 = 0,
    plus_ones_count: u32 = 0,
};

fn see(previous: []const GuestRow, row: GuestRow) Seen {
    var seen: Seen = .{};
    for (previous) |other| {
        seen.round_seen = seen.round_seen or std.mem.eql(u8, other.round, row.round);
        if (!std.mem.eql(u8, other.party, row.party)) continue;
        seen.party_seen = true;
        seen.party_round = other.round;
        seen.name_seen = seen.name_seen or state.namesMatch(other.name, row.name);
        seen.members_count += 1;
        seen.plus_ones_count += other.plus_ones;
    }
    return seen;
}

/// Checks `row` against the rows before it and counts its round and party if they are new.
/// Returns whether the row is kept.
fn checkAgainst(
    parsed: *Parsed,
    previous: []const GuestRow,
    row: GuestRow,
    counts: *Counts,
) bool {
    const seen = see(previous, row);
    const at: RowAt = .{ .parsed = parsed, .line = row.line };
    const errors_before = parsed.errors_count;
    if (seen.party_seen and !std.mem.eql(u8, seen.party_round, row.round)) {
        at.fail(.round, .party_in_two_rounds);
    }
    if (seen.name_seen) at.fail(.name, .duplicate_name);
    if (seen.members_count == limits.party_members_max) at.fail(.party, .party_too_large);
    if (seen.plus_ones_count + row.plus_ones > limits.plus_ones_max) {
        at.fail(.plus_ones, .too_many_plus_ones);
    }
    if (!seen.round_seen and counts.rounds == limits.rounds_max) at.fail(.round, .too_many_rounds);
    if (!seen.party_seen and counts.parties == limits.parties_max) {
        at.fail(.party, .too_many_parties);
    }
    if (parsed.errors_count > errors_before) return false;
    counts.rounds += @intFromBool(!seen.round_seen);
    counts.parties += @intFromBool(!seen.party_seen);
    return true;
}

const Read = union(enum) {
    /// How many fields the record has. Only the first `csv_fields_max` are stored.
    fields: usize,
    failed: Problem,
};

/// Reads records one at a time, copying each field's text into `text` without its quotes.
const Reader = struct {
    bytes: []const u8,
    text: []u8,
    position: usize = 0,
    text_len: usize = 0,
    /// The line the last record read starts on, counting from 1.
    record_line: u32 = 1,
    /// How far `record_line` has counted line breaks.
    counted: usize = 0,

    /// The next record that is not a blank line, or null at the end of the file.
    fn next(reader: *Reader, fields: *[limits.csv_fields_max][]const u8) ?Read {
        reader.skipBlankLines();
        if (reader.position == reader.bytes.len) return null;
        const skipped = reader.bytes[reader.counted..reader.position];
        reader.record_line += @intCast(std.mem.countScalar(u8, skipped, '\n'));
        reader.counted = reader.position;
        var count: usize = 0;
        // Each field takes at least its separator, so a record has at most one more field than
        // the file has bytes.
        for (0..reader.bytes.len + 1) |_| {
            const text = reader.readField() catch |err| return .{ .failed = switch (err) {
                error.stray_quote => .stray_quote,
                error.unclosed_quote => .unclosed_quote,
            } };
            if (count < fields.len) fields[count] = text;
            count += 1;
            if (reader.position == reader.bytes.len) return .{ .fields = count };
            const c = reader.bytes[reader.position];
            reader.position += 1;
            if (c == ',') continue;
            if (c == '\r') reader.position += 1; // `readField` stops at `\r` only before `\n`.
            assert(reader.bytes[reader.position - 1] == '\n');
            return .{ .fields = count };
        }
        unreachable;
    }

    fn skipBlankLines(reader: *Reader) void {
        const bytes = reader.bytes;
        while (reader.position < bytes.len) {
            if (bytes[reader.position] == '\n') {
                reader.position += 1;
            } else if (std.mem.startsWith(u8, bytes[reader.position..], "\r\n")) {
                reader.position += 2;
            } else {
                return;
            }
        }
    }

    /// One field, stopping before the comma or line end after it.
    fn readField(reader: *Reader) error{ stray_quote, unclosed_quote }![]const u8 {
        const start = reader.text_len;
        const bytes = reader.bytes;
        if (reader.position < bytes.len and bytes[reader.position] == '"') {
            reader.position += 1;
            try reader.quoted();
            if (!reader.atFieldEnd()) return error.stray_quote;
        } else {
            while (!reader.atFieldEnd()) {
                const c = bytes[reader.position];
                if (c == '"') return error.stray_quote;
                reader.append(c);
                reader.position += 1;
            }
        }
        return reader.text[start..reader.text_len];
    }

    /// The rest of a quoted field, through its closing quote.
    fn quoted(reader: *Reader) error{unclosed_quote}!void {
        const bytes = reader.bytes;
        while (reader.position < bytes.len) {
            const c = bytes[reader.position];
            reader.position += 1;
            if (c != '"') {
                reader.append(c);
            } else if (reader.position < bytes.len and bytes[reader.position] == '"') {
                reader.append('"');
                reader.position += 1;
            } else {
                return;
            }
        }
        return error.unclosed_quote;
    }

    fn atFieldEnd(reader: *const Reader) bool {
        const rest = reader.bytes[reader.position..];
        if (rest.len == 0) return true;
        return rest[0] == ',' or rest[0] == '\n' or std.mem.startsWith(u8, rest, "\r\n");
    }

    fn append(reader: *Reader, c: u8) void {
        // Each byte appended consumed at least one byte of input.
        assert(reader.text_len < reader.position + 1);
        reader.text[reader.text_len] = c;
        reader.text_len += 1;
    }
};

/// Writes the header and a line for each row, ending lines in CRLF as RFC 4180 does.
pub fn writeGuestList(w: *std.Io.Writer, rows: []const GuestRow) std.Io.Writer.Error!void {
    try w.writeAll(header ++ "\r\n");
    for (rows) |row| {
        try writeField(w, row.round);
        try w.writeByte(',');
        try writeField(w, row.party);
        try w.writeByte(',');
        try writeField(w, row.name);
        try w.writeByte(',');
        if (row.phone) |number| try writeField(w, number.slice());
        try w.print(",{t},", .{row.invited_by});
        if (row.plus_ones > 0) try w.print("{d}", .{row.plus_ones});
        try w.writeAll("\r\n");
    }
}

/// Writes `text` as one field, quoted when it holds a comma, a quote or a line break, or
/// starts or ends with white space a reader might trim.
pub fn writeField(w: *std.Io.Writer, text: []const u8) std.Io.Writer.Error!void {
    const special = std.mem.findAny(u8, text, ",\"\r\n") != null;
    const padded = text.len > 0 and (isSpace(text[0]) or isSpace(text[text.len - 1]));
    if (!special and !padded) return w.writeAll(text);
    try w.writeByte('"');
    for (text) |c| {
        if (c == '"') try w.writeByte('"');
        try w.writeByte(c);
    }
    try w.writeByte('"');
}

/// The first characters that make a spreadsheet read a cell as a formula, or, for tab and
/// carriage return, that some spreadsheets skip before reading one.
const formula_starts = "=+-@\t\r";

/// Writes `text`, which a guest or the guest list gave, as one field of a file a spreadsheet
/// opens, such as `wedding export`'s. A cell whose text starts with one of `formula_starts` is
/// run as a formula, which could reach the network or other files, so such text is written
/// with a `'` before it, which a spreadsheet shows as plain text. Only a cell's first character
/// counts: a line break inside a quoted cell, followed by `=`, starts no formula, so a message
/// whose second line starts with `=` is written as it is. Text the tool writes itself, such as
/// a phone number's leading `+`, goes through `writeField` instead.
pub fn writeSpreadsheetText(w: *std.Io.Writer, text: []const u8) std.Io.Writer.Error!void {
    const formula = text.len > 0 and std.mem.findScalar(u8, formula_starts, text[0]) != null;
    if (!formula) return writeField(w, text);
    // Quoted, so the quote and what follows read as one field whatever `text` holds.
    try w.writeAll("\"'");
    for (text) |c| {
        if (c == '"') try w.writeByte('"');
        try w.writeByte(c);
    }
    try w.writeByte('"');
}

test "a spreadsheet cell that would start a formula starts with a quote mark instead" {
    var buffer: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buffer);
    for ([_][]const u8{ "=1+1", "+1", "-1", "@SUM(A1)", "\tx", "\rx", "=\"a\"" }) |text| {
        try writeSpreadsheetText(&w, text);
        try w.writeByte('|');
    }
    try std.testing.expectEqualStrings(
        "\"'=1+1\"|\"'+1\"|\"'-1\"|\"'@SUM(A1)\"|\"'\tx\"|\"'\rx\"|\"'=\"\"a\"\"\"|",
        w.buffered(),
    );
}

test "spreadsheet text that starts no formula is written as writeField writes it" {
    var buffer: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buffer);
    // A message whose second line starts with `=`, a comma, a quote, and a plain name.
    for ([_][]const u8{ "See you\n=soon", "Okafor, Sam", "Jo \"JJ\" Park", "Ana", "" }) |text| {
        try writeSpreadsheetText(&w, text);
        try w.writeByte('|');
    }
    try std.testing.expectEqualStrings(
        "\"See you\n=soon\"|\"Okafor, Sam\"|\"Jo \"\"JJ\"\" Park\"|Ana||",
        w.buffered(),
    );
}

fn isSpace(c: u8) bool {
    return c == ' ' or c == '\t';
}

/// Buffers for parsing in tests, too large for a test's stack.
var test_text: [limits.csv_file_bytes_max]u8 = undefined;
var test_rows: [limits.csv_rows_max]GuestRow = undefined;
var test_file: [limits.csv_file_bytes_max + 1]u8 = undefined;

fn testParse(bytes: []const u8) Parsed {
    return parseGuestList(bytes, .{ .text = &test_text, .rows = &test_rows });
}

fn expectErrors(expected: []const RowError, parsed: *const Parsed) !void {
    try std.testing.expectEqual(expected.len, parsed.errors_count);
    for (expected, parsed.listedErrors()) |want, got| {
        try std.testing.expectEqual(want, got);
    }
}

test "the design's example list reads as four rows" {
    const parsed = testParse(
        \\round,party,name,phone,invited_by,plus_ones
        \\Round 1,Rivera household,Ana Rivera,(555) 210-1234,bride,1
        \\Round 1,Rivera household,Luis Rivera,555-210-5678,bride,
        \\Round 1,Rivera household,Mia Rivera,,bride,
        \\Round 2,Sam Okafor,Sam Okafor,555-210-9876,groom,1
        \\
    );
    try expectErrors(&.{}, &parsed);
    try std.testing.expectEqual(4, parsed.rows.len);
    const ana = parsed.rows[0];
    try std.testing.expectEqualStrings("Round 1", ana.round);
    try std.testing.expectEqualStrings("Rivera household", ana.party);
    try std.testing.expectEqualStrings("Ana Rivera", ana.name);
    try std.testing.expectEqualStrings("+15552101234", ana.phone.?.slice());
    try std.testing.expectEqual(.bride, ana.invited_by);
    try std.testing.expectEqual(1, ana.plus_ones);
    try std.testing.expectEqual(null, parsed.rows[2].phone);
    try std.testing.expectEqual(0, parsed.rows[2].plus_ones);
    try std.testing.expectEqual(.groom, parsed.rows[3].invited_by);
}

test "quoted fields, CRLF, a byte order mark and blank lines read as a spreadsheet writes them" {
    const parsed = testParse("\xef\xbb\xbfround,party,name,phone,invited_by,plus_ones\r\n" ++
        "\r\n" ++
        "\"Round 1\",\"Okafor, Sam and \"\"Jo\"\"\",Sam Okafor,,Groom,2\r\n" ++
        "\n" ++
        "Round 1,\"Okafor, Sam and \"\"Jo\"\"\",\" Jo \",,groom,\r\n");
    try expectErrors(&.{}, &parsed);
    try std.testing.expectEqual(2, parsed.rows.len);
    try std.testing.expectEqualStrings("Okafor, Sam and \"Jo\"", parsed.rows[0].party);
    try std.testing.expectEqualStrings("Jo", parsed.rows[1].name);
    try std.testing.expectEqual(.groom, parsed.rows[0].invited_by);
}

test "a bad phone, inviter or count is named by row and column, and refuses the file" {
    const parsed = testParse(
        \\round,party,name,phone,invited_by,plus_ones
        \\Round 1,A,Ana,555-0101,bride,
        \\Round 1,A,Bo,,mother,
        \\Round 1,A,Cy,,groom,x
        \\Round 1,A,Di,,groom,9
        \\Round 1,A,,,groom,
        \\Round 1,A,Ed,,groom
    );
    try expectErrors(&.{
        .{ .line = 2, .column = .phone, .problem = .invalid_phone },
        .{ .line = 3, .column = .invited_by, .problem = .invalid_inviter },
        .{ .line = 4, .column = .plus_ones, .problem = .invalid_plus_ones },
        .{ .line = 5, .column = .plus_ones, .problem = .invalid_plus_ones },
        .{ .line = 6, .column = .name, .problem = .empty },
        .{ .line = 7, .column = null, .problem = .field_count },
    }, &parsed);
}

test "a party may not list a name twice or sit in two rounds" {
    const parsed = testParse(
        \\round,party,name,phone,invited_by,plus_ones
        \\Round 1,A,Ana,,bride,
        \\Round 1,A,Ana,,bride,
        \\Round 2,A,Bo,,bride,
        \\Round 1,B,Ana,,bride,
    );
    try expectErrors(&.{
        .{ .line = 3, .column = .name, .problem = .duplicate_name },
        .{ .line = 4, .column = .round, .problem = .party_in_two_rounds },
    }, &parsed);
}

test "the header must be the six columns in order" {
    var parsed = testParse("round,party,name,phone,plus_ones,invited_by\n");
    try expectErrors(&.{.{ .line = 1, .column = null, .problem = .header }}, &parsed);
    parsed = testParse("");
    try expectErrors(&.{.{ .line = 1, .column = null, .problem = .header }}, &parsed);
    parsed = testParse(header);
    try expectErrors(&.{}, &parsed);
    try std.testing.expectEqual(0, parsed.rows.len);
}

test "a stray or unclosed quote stops the read at its row" {
    var parsed = testParse(header ++ "\nRound 1,A\"x,Ana,,bride,\nRound 1,B,Bo,,bride,\n");
    try expectErrors(&.{.{ .line = 2, .column = null, .problem = .stray_quote }}, &parsed);
    parsed = testParse(header ++ "\nRound 1,\"A\"x,Ana,,bride,\n");
    try expectErrors(&.{.{ .line = 2, .column = null, .problem = .stray_quote }}, &parsed);
    parsed = testParse(header ++ "\nRound 1,\"A,Ana,,bride,\n");
    try expectErrors(&.{.{ .line = 2, .column = null, .problem = .unclosed_quote }}, &parsed);
}

/// A guest list of `count` rows in one round, `members` to a party, each allowed `plus_ones`.
fn writeTestList(
    buffer: []u8,
    list: struct { count: usize, members: usize, plus_ones: u8 },
) []const u8 {
    var w: std.Io.Writer = .fixed(buffer);
    w.writeAll(header ++ "\n") catch unreachable; // Each test sizes its buffer for its list.
    for (0..list.count) |index| {
        w.print("Round 1,Party {d},Guest {d},,bride,{d}\n", .{
            index / list.members,
            index,
            list.plus_ones,
        }) catch unreachable;
    }
    return w.buffered();
}

test "a party lists party_members_max people and refuses one more" {
    var buffer: [4096]u8 = undefined;
    var parsed = testParse(
        writeTestList(
            &buffer,
            .{ .count = limits.party_members_max, .members = 100, .plus_ones = 0 },
        ),
    );
    try expectErrors(&.{}, &parsed);
    parsed = testParse(
        writeTestList(
            &buffer,
            .{ .count = limits.party_members_max + 1, .members = 100, .plus_ones = 0 },
        ),
    );
    const row: u32 = limits.party_members_max + 2;
    try expectErrors(&.{.{ .line = row, .column = .party, .problem = .party_too_large }}, &parsed);
}

test "a party's plus-ones add up to plus_ones_max and no more" {
    var buffer: [4096]u8 = undefined;
    // Two members allowed four each make eight, and a third allowed four goes over.
    var parsed = testParse(writeTestList(&buffer, .{ .count = 2, .members = 3, .plus_ones = 4 }));
    try expectErrors(&.{}, &parsed);
    parsed = testParse(writeTestList(&buffer, .{ .count = 3, .members = 3, .plus_ones = 4 }));
    try expectErrors(
        &.{.{ .line = 4, .column = .plus_ones, .problem = .too_many_plus_ones }},
        &parsed,
    );
}

test "a list has csv_rows_max rows and refuses one more" {
    var buffer: [64 * (limits.csv_rows_max + 2)]u8 = undefined;
    var parsed = testParse(
        writeTestList(&buffer, .{ .count = limits.csv_rows_max, .members = 8, .plus_ones = 0 }),
    );
    try expectErrors(&.{}, &parsed);
    try std.testing.expectEqual(limits.csv_rows_max, parsed.rows.len);
    parsed = testParse(
        writeTestList(&buffer, .{ .count = limits.csv_rows_max + 1, .members = 8, .plus_ones = 0 }),
    );
    const row: u32 = limits.csv_rows_max + 2;
    try expectErrors(&.{.{ .line = row, .column = null, .problem = .too_many_rows }}, &parsed);
}

test "a list has parties_max parties and refuses one more" {
    var buffer: [64 * (limits.parties_max + 2)]u8 = undefined;
    var parsed = testParse(
        writeTestList(&buffer, .{ .count = limits.parties_max, .members = 1, .plus_ones = 0 }),
    );
    try expectErrors(&.{}, &parsed);
    parsed = testParse(
        writeTestList(&buffer, .{ .count = limits.parties_max + 1, .members = 1, .plus_ones = 0 }),
    );
    const row: u32 = limits.parties_max + 2;
    try expectErrors(&.{.{ .line = row, .column = .party, .problem = .too_many_parties }}, &parsed);
}

test "a list has rounds_max rounds and refuses one more" {
    var buffer: [4096]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buffer);
    try w.writeAll(header ++ "\n");
    for (0..limits.rounds_max + 1) |index| try w.print(
        "Round {d},P{d},G,,bride,\n",
        .{ index, index },
    );
    const parsed = testParse(w.buffered());
    const row: u32 = limits.rounds_max + 2;
    try expectErrors(&.{.{ .line = row, .column = .round, .problem = .too_many_rounds }}, &parsed);
}

test "an error names the line its record starts on, after blank lines and quoted breaks" {
    const parsed = testParse(header ++ "\n" ++
        "\n" ++
        "Round 1,A,\"Ana\nMaria\",,bride,\n" ++
        "Round 1,A,Bo,,mother,\n" ++
        "\r\n" ++
        "Round 1,A,Cy,,bride,x\n");
    try expectErrors(&.{
        .{ .line = 3, .column = .name, .problem = .invalid_text },
        .{ .line = 5, .column = .invited_by, .problem = .invalid_inviter },
        .{ .line = 7, .column = .plus_ones, .problem = .invalid_plus_ones },
    }, &parsed);
}

test "a party may not list two names that match, whatever their case" {
    const parsed = testParse(
        \\round,party,name,phone,invited_by,plus_ones
        \\Round 1,A,Ana Rivera,,bride,
        \\Round 1,A, ana RIVERA,,bride,
        \\Round 1,B,ana rivera,,bride,
    );
    try expectErrors(&.{.{ .line = 3, .column = .name, .problem = .duplicate_name }}, &parsed);
}

test "a name after a no-break space matches the same name, and the space is not kept" {
    const parsed = testParse(header ++ "\nRound 1,A,Ana,,bride,\nRound 1,A,\u{00a0}Ana,,bride,\n");
    try expectErrors(&.{.{ .line = 3, .column = .name, .problem = .duplicate_name }}, &parsed);
    const alone = testParse(header ++ "\nRound 1,A,\u{00a0}Ana,,bride,\n");
    try std.testing.expectEqualStrings("Ana", alone.rows[0].name);
}

test "a party label or round name of label_bytes_max bytes is read and one more is too long" {
    var buffer: [512]u8 = undefined;
    const label: [limits.label_bytes_max + 1]u8 = @splat('p');
    for ([_]usize{ limits.label_bytes_max, limits.label_bytes_max + 1 }) |len| {
        var w: std.Io.Writer = .fixed(&buffer);
        try w.print(header ++ "\n{s},{s},Ana,,bride,\n", .{ label[0..len], label[0..len] });
        const parsed = testParse(w.buffered());
        if (len == limits.label_bytes_max) {
            try expectErrors(&.{}, &parsed);
            try std.testing.expectEqual(limits.label_bytes_max, parsed.rows[0].party.len);
        } else {
            try expectErrors(&.{
                .{ .line = 2, .column = .round, .problem = .too_long },
                .{ .line = 2, .column = .party, .problem = .too_long },
            }, &parsed);
        }
    }
}

test "a file of csv_file_bytes_max bytes is read and one byte more is refused" {
    // The header, then blank lines to the length wanted.
    @memset(&test_file, '\n');
    test_file[0..header.len].* = header.*;
    var parsed = testParse(test_file[0..limits.csv_file_bytes_max]);
    try expectErrors(&.{}, &parsed);
    parsed = testParse(&test_file);
    try expectErrors(&.{.{ .line = 1, .column = null, .problem = .file_too_large }}, &parsed);
}

test "a record of csv_fields_max fields or more is the wrong count, and nothing is lost" {
    const fields_16 = "a,b,c,d,e,f,g,h,i,j,k,l,m,n,o,p";
    var parsed = testParse(
        header ++ "\n" ++ fields_16 ++ "\n" ++ fields_16 ++ ",q\nR,P,Ana,,bride,\n",
    );
    try expectErrors(&.{
        .{ .line = 2, .column = null, .problem = .field_count },
        .{ .line = 3, .column = null, .problem = .field_count },
    }, &parsed);
    parsed = testParse(fields_16 ++ ",q\n");
    try expectErrors(&.{.{ .line = 1, .column = null, .problem = .header }}, &parsed);
}

test "the first csv_errors_max errors are listed, and the rest are counted" {
    var buffer: [8192]u8 = undefined;
    for ([_]u32{ limits.csv_errors_max, limits.csv_errors_max + 1 }) |count| {
        var w: std.Io.Writer = .fixed(&buffer);
        try w.writeAll(header ++ "\n");
        for (0..count) |_| try w.writeAll("R,P,,,bride,\n");
        const parsed = testParse(w.buffered());
        try std.testing.expectEqual(count, parsed.errors_count);
        try std.testing.expectEqual(limits.csv_errors_max, parsed.listedErrors().len);
        const last = parsed.listedErrors()[limits.csv_errors_max - 1];
        try std.testing.expectEqual(limits.csv_errors_max + 1, last.line);
    }
}

test "a field is quoted only when it has to be" {
    var buffer: [128]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buffer);
    for ([_][]const u8{ "plain", "a,b", "say \"hi\"", " padded", "two\nlines", "" }) |text| {
        try writeField(&w, text);
        try w.writeByte('|');
    }
    try std.testing.expectEqualStrings(
        "plain|\"a,b\"|\"say \"\"hi\"\"\"|\" padded\"|\"two\nlines\"||",
        w.buffered(),
    );
}

const fuzz_corpus: []const []const u8 = &.{
    // A party label that needs quotes, a name with a space, and a phone with punctuation.
    state.fuzzInput(&.{
        .{ .eos = false },         .{ .int = 1 },              .{ .slice = "Okafor, \"Jr\"" },
        .{ .slice = "Bo Okafor" }, .{ .slice = "" },           .{ .int = 1 },
        .{ .int = 0 },             .{ .eos = false },          .{ .int = 0 },
        .{ .slice = "x" },         .{ .slice = "Ana Rivera" }, .{ .slice = "(555) 210-1234" },
        .{ .int = 0 },             .{ .int = 1 },              .{ .eos = true },
    }),
};

test "fuzz: rows written out and parsed again are the same rows" {
    try std.testing.fuzz({}, checkRoundTrip, .{ .corpus = fuzz_corpus });
}

const fuzz_rows_max = 8;
const fuzz_text_bytes_max = 24;

/// Text the fuzzer chose, with anything a field may not hold replaced, and `suffix` added so
/// that rows meant to differ do.
fn fuzzText(
    smith: *std.testing.Smith,
    buffer: *[fuzz_text_bytes_max + 2]u8,
    suffix: u8,
) []const u8 {
    const length = smith.slice(buffer[0..fuzz_text_bytes_max]);
    var text = buffer[0..length];
    for (text) |*c| {
        if (c.* < 0x20 or c.* >= 0x7f) c.* = 'x';
    }
    text = buffer[0..std.mem.trimEnd(u8, text, " ").len];
    buffer[text.len] = '#';
    buffer[text.len + 1] = suffix;
    const result = std.mem.trimStart(u8, buffer[0 .. text.len + 2], " ");
    assert(forms.parseText(.{ .text = result, .bytes_max = limits.name_bytes_max }) == .text);
    return result;
}

fn checkRoundTrip(_: void, smith: *std.testing.Smith) !void {
    var texts: [fuzz_rows_max][3][fuzz_text_bytes_max + 2]u8 = undefined;
    var rows: [fuzz_rows_max]GuestRow = undefined;
    var count: usize = 0;
    while (count < fuzz_rows_max and !smith.eos()) : (count += 1) {
        // Two parties, each in its own round, so no party sits in two rounds.
        const party = smith.index(2);
        var phone_buffer: [limits.phone_bytes_max]u8 = undefined;
        rows[count] = .{
            // The header is line 1 and no field holds a line break.
            .line = @intCast(count + 2),
            .round = if (party == 0) "Round 1" else "Round 2",
            .party = fuzzText(smith, &texts[count][0], '0' + @as(u8, @intCast(party))),
            .name = fuzzText(smith, &texts[count][1], '0' + @as(u8, @intCast(count))),
            .phone = phone.normalize(phone_buffer[0..smith.slice(&phone_buffer)]),
            .invited_by = smith.value(state.Inviter),
            .plus_ones = smith.valueRangeAtMost(u8, 0, 1),
        };
        // Each party's rows share one label.
        rows[count].party = if (party == 0) "Party 0" else rows[count].party;
    }
    var file: [fuzz_rows_max * 256 + header.len + 2]u8 = undefined;
    var w: std.Io.Writer = .fixed(&file);
    try writeGuestList(&w, rows[0..count]);
    var text: [file.len]u8 = undefined;
    var parsed_rows: [limits.csv_rows_max]GuestRow = undefined;
    const parsed = parseGuestList(w.buffered(), .{ .text = &text, .rows = &parsed_rows });
    try std.testing.expectEqual(0, parsed.errors_count);
    try std.testing.expectEqual(count, parsed.rows.len);
    for (rows[0..count], parsed.rows) |want, got| try expectSameRow(want, got);
}

fn expectSameRow(want: GuestRow, got: GuestRow) !void {
    try std.testing.expectEqual(want.line, got.line);
    try std.testing.expectEqualStrings(want.round, got.round);
    try std.testing.expectEqualStrings(want.party, got.party);
    try std.testing.expectEqualStrings(want.name, got.name);
    try std.testing.expectEqual(want.phone, got.phone);
    try std.testing.expectEqual(want.invited_by, got.invited_by);
    try std.testing.expectEqual(want.plus_ones, got.plus_ones);
}

test "fuzz: any bytes parse into rows or errors by row" {
    try std.testing.fuzz({}, checkAnyBytes, .{ .corpus = &.{
        "\x2c\x00\x00\x00" ++ header,
        "\x0b\x00\x00\x00\"a\"\"b\",c\r\nd",
    } });
}

fn checkAnyBytes(_: void, smith: *std.testing.Smith) !void {
    var bytes: [1024]u8 = undefined;
    const input = bytes[0..smith.slice(&bytes)];
    var text: [bytes.len]u8 = undefined;
    var rows: [limits.csv_rows_max]GuestRow = undefined;
    const parsed = parseGuestList(input, .{ .text = &text, .rows = &rows });
    for (parsed.listedErrors()) |row_error| try std.testing.expect(row_error.line >= 1);
    if (parsed.errors_count == 0) {
        for (parsed.rows) |row| try std.testing.expect(row.name.len > 0);
    }
}
