//! Escaping by type. `Html` is text that is escaped when printed, and `Raw` is markup another
//! render function produced. `checkView` rejects a view struct that holds bare bytes, so guest
//! text cannot reach a page unescaped.

const std = @import("std");
const assert = std.debug.assert;
const limits = @import("core").limits;

/// Text, escaped when printed with `{f}`.
pub const Html = struct {
    text: []const u8,

    pub fn format(html: Html, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try escape(w, html.text);
    }
};

/// Markup produced by a render function or a template, printed as it is with `{f}`.
pub const Raw = struct {
    markup: []const u8,

    pub fn format(raw: Raw, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.writeAll(raw.markup);
    }
};

/// A form field's id: a fixed prefix from the source, such as `email-`, and for a field that
/// repeats per guest, the guest's id after it. Its error's id is the same with `-error`.
pub const FieldId = struct {
    prefix: []const u8,
    number: ?i64 = null,

    pub fn format(id: FieldId, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.writeAll(id.prefix);
        if (id.number) |number| try w.print("{d}", .{number});
    }
};

/// On a field with an error, `aria-invalid` and `aria-describedby` naming the error's id, so a
/// screen reader reads the error with the field. Nothing on a field without one.
pub const Invalid = struct {
    field: FieldId,
    on: bool,

    pub fn format(invalid: Invalid, w: *std.Io.Writer) std.Io.Writer.Error!void {
        if (!invalid.on) return;
        try w.print(" aria-invalid=\"true\" aria-describedby=\"{f}-error\"", .{invalid.field});
    }
};

/// The longest replacement `escape` writes for one input byte, `&quot;`.
pub const escape_expansion_max = 6;

/// For the views' example tests and fuzz targets: every form htmx takes over in `page` drops
/// a submit made while its request is in flight, so a double tap sends one request. Text a
/// guest typed is escaped, so it holds neither attribute.
pub fn expectEveryHtmxFormDropsRepeats(page: []const u8) !void {
    try std.testing.expectEqual(
        std.mem.count(u8, page, " hx-post=\""),
        std.mem.count(u8, page, " hx-sync=\"drop\">"),
    );
}

/// Writes `text` with `&`, `<`, `>`, `"` and `'` replaced by character references.
pub fn escape(w: *std.Io.Writer, text: []const u8) std.Io.Writer.Error!void {
    var run_start: usize = 0;
    for (text, 0..) |c, i| {
        const replacement = escapeReplacement(c) orelse continue;
        assert(replacement.len <= escape_expansion_max);
        try w.writeAll(text[run_start..i]);
        try w.writeAll(replacement);
        run_start = i + 1;
    }
    try w.writeAll(text[run_start..]);
}

fn escapeReplacement(c: u8) ?[]const u8 {
    return switch (c) {
        '&' => "&amp;",
        '<' => "&lt;",
        '>' => "&gt;",
        '"' => "&quot;",
        '\'' => "&#39;",
        else => null,
    };
}

/// Fails to compile when a field of `View` holds bytes anywhere inside it, such as
/// `[]const u8`, `?[16]u8`, or a struct, union or tuple with such a field. Text goes in `Html`
/// and markup in `Raw`. Call it at the top of every render function with its view struct.
pub fn checkView(comptime View: type) void {
    comptime {
        const info = @typeInfo(View);
        if (info != .@"struct") {
            @compileError(@typeName(View) ++ " is not a struct, so it cannot be a view");
        }
        const fields = info.@"struct";
        for (fields.field_names, fields.field_types) |name, Field| {
            if (bytesIn(Field)) |Bytes| {
                @compileError(@typeName(View) ++ "." ++ name ++ " holds " ++ @typeName(Bytes) ++
                    "; use html.Html for text or html.Raw for markup");
            }
        }
    }
}

/// The first pointer, array or vector of `u8` found inside `T`, or null. Walks optionals,
/// error unions, pointers, arrays, vectors and the fields of structs and unions, and stops at
/// `Html` and `Raw`. Each type is visited once, so recursive types end. More distinct
/// types than `view_types_checked_max` is a compile error, so no type passes unchecked.
fn bytesIn(comptime T: type) ?type {
    comptime {
        // Each visit searches `seen` once per inner type.
        @setEvalBranchQuota(limits.view_types_checked_max * limits.view_types_checked_max * 16);
        var pending: [limits.view_types_checked_max]type = undefined;
        var seen: [limits.view_types_checked_max]type = undefined;
        var pending_count: usize = 1;
        var seen_count: usize = 1;
        pending[0] = T;
        seen[0] = T;
        while (pending_count > 0) {
            pending_count -= 1;
            const Current = pending[pending_count];
            const inside = typesInside(Current);
            if (inside.bytes) return Current;
            for (inside.types) |Inner| {
                if (std.mem.findScalar(type, seen[0..seen_count], Inner) != null) continue;
                if (seen_count == seen.len) {
                    @compileError(@typeName(T) ++ " has more than view_types_checked_max types");
                }
                seen[seen_count] = Inner;
                seen_count += 1;
                pending[pending_count] = Inner;
                pending_count += 1;
            }
        }
        return null;
    }
}

const Inside = struct {
    /// `T` is a pointer, array or vector whose element is `u8`.
    bytes: bool = false,
    types: []const type = &.{},
};

/// The types one step inside `T`.
fn typesInside(comptime T: type) Inside {
    if (T == Html or T == Raw) return .{};
    return switch (@typeInfo(T)) {
        .pointer => |pointer| element(pointer.child),
        .array => |array| element(array.child),
        .vector => |vector| element(vector.child),
        .optional => |optional| .{ .types = &.{optional.child} },
        .error_union => |error_union| .{ .types = &.{error_union.payload} },
        .@"struct" => |info| .{ .types = info.field_types },
        .@"union" => |info| .{ .types = info.field_types },
        .type,
        .void,
        .bool,
        .noreturn,
        .int,
        .float,
        .comptime_float,
        .comptime_int,
        .undefined,
        .null,
        .error_set,
        .@"enum",
        .@"fn",
        .@"opaque",
        .frame,
        .@"anyframe",
        .enum_literal,
        .spirv,
        => .{},
    };
}

fn element(comptime Child: type) Inside {
    return .{ .bytes = Child == u8, .types = &.{Child} };
}

test "escape replaces each markup character and keeps the rest" {
    var buffer: [128]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buffer);
    try escape(&w, "Tom & Jerry's <b>\"party\"</b>");
    try std.testing.expectEqualStrings(
        "Tom &amp; Jerry&#39;s &lt;b&gt;&quot;party&quot;&lt;/b&gt;",
        w.buffered(),
    );
}

test "escape writes plain text and empty text unchanged" {
    var buffer: [16]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buffer);
    try escape(&w, "");
    try escape(&w, "Ana Rivera");
    try std.testing.expectEqualStrings("Ana Rivera", w.buffered());
}

test "Html escapes when printed and Raw does not" {
    var buffer: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buffer);
    try w.print("{f}|{f}", .{ Html{ .text = "<i>" }, Raw{ .markup = "<i>" } });
    try std.testing.expectEqualStrings("&lt;i&gt;|<i>", w.buffered());
}

test "bytesIn finds bytes however deeply a type nests them" {
    const Member = struct { name: []const u8 };
    const holding = [_]type{
        []const u8,
        [16]u8,
        *const [4:0]u8,
        @Vector(4, u8),
        struct { members: []const Member },
        struct { member: Member },
        union(enum) { text: []const u8, none },
        struct { []const u8, bool },
        anyerror![]const u8,
        ?[]const ?[]const ?[]const u8,
        [4]?Member,
    };
    inline for (holding) |T| try std.testing.expect(comptime bytesIn(T) != null);
}

test "bytesIn passes Html, Raw, plain values and types that only hold them" {
    const Guest = struct { name: Html, age: u8, plus_one: ?*const @This() };
    const passing = [_]type{
        Html,
        Raw,
        u8,
        bool,
        []const Html,
        ?Raw,
        Guest,
        union(enum) { guest: Guest, none },
        struct { Html, u32 },
        anyerror!Html,
        [4]?Guest,
    };
    inline for (passing) |T| try std.testing.expectEqual(null, comptime bytesIn(T));
}

// Each corpus entry is Smith input: a little-endian u32 length, then the bytes.
const fuzz_corpus: []const []const u8 = &.{
    "\x08\x00\x00\x00<script>",
    "\x03\x00\x00\x00a&b",
    "\x06\x00\x00\x00'\"<>&x",
    @embedFile("fuzz_corpus/html-0001"),
};

test "fuzz: escaped text contains no markup characters" {
    try std.testing.fuzz({}, checkEscape, .{ .corpus = fuzz_corpus });
}

fn checkEscape(_: void, smith: *std.testing.Smith) !void {
    const input_bytes_max = 1024;
    var input_buffer: [input_bytes_max]u8 = undefined;
    const input = input_buffer[0..smith.slice(&input_buffer)];
    var output_buffer: [input_bytes_max * escape_expansion_max]u8 = undefined;
    var w: std.Io.Writer = .fixed(&output_buffer);
    try escape(&w, input);
    for (w.buffered()) |c| {
        try std.testing.expect(c != '<' and c != '>' and c != '"' and c != '\'');
    }
}
