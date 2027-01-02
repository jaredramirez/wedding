//! `wedding lint`: checks the rules in implementing.md that a program can check, in
//! `build.zig` and every `.zig` file under `src/`. Each finding prints as `path:line: rule`.

const std = @import("std");
const assert = std.debug.assert;
const limits = @import("core").limits;

/// Parts of `std`, and ways to reach them, that do I/O, read the clock or randomness, start
/// threads or processes, or end the process. Pure code must not name them.
const pure_world = [_][]const u8{
    "std.process", "std.posix",    "std.os",          "std.Thread",      "std.c",
    "std.DynLib",  "@cImport",     "std.http.Client", "std.http.Server", "std.log",
    "debug_io",    "randomSecure",
};
/// Pure code takes no allocator, by any name.
const pure_allocators = [_][]const u8{ "Allocator", "allocator" };
/// Keywords that reach the C library or the root file, matched as whole words.
const pure_keywords = [_][]const u8{ "extern", "@import(\"root\")" };

/// A namespace that reaches the world except for the members listed.
const PrefixRule = struct {
    prefix: []const u8,
    allowed: []const []const u8,
    /// Added to the finding, to say what to write instead.
    hint: []const u8 = "",
};
/// Writing into a caller's buffer is pure, and so are assertions, panics and the parts of
/// `std.testing` an example or fuzz test uses.
const pure_prefix_rules = [_]PrefixRule{
    .{ .prefix = "std.Io", .allowed = &.{ "std.Io.Writer", "std.Io.Reader" } },
    .{ .prefix = "std.debug", .allowed = &.{ "std.debug.assert", "std.debug.panic" } },
    .{
        .prefix = "std.testing",
        .allowed = &.{
            "std.testing.expect",
            "std.testing.fuzz",
            "std.testing.Smith",
            "std.testing.refAllDecls",
        },
        .hint = "; write std.testing.expect... and the rest in full",
    },
};
const pure_directories = [_][]const u8{ "src/core/", "src/views/" };
/// Directories of fuzz inputs, which hold no source and may hold thousands of files.
const skipped_directory = "fuzz_corpus";

comptime {
    // `Frame.path_len` is u16 and the walk's depth is u8.
    assert(limits.repository_path_bytes_max <= std.math.maxInt(u16));
    assert(limits.lint_directory_depth_max <= std.math.maxInt(u8));
}

const Frame = struct {
    dir: std.Io.Dir,
    iterator: std.Io.Dir.Iterator,
    path_len: u16,
};

/// Returns whether every file under `root` passed. Prints each finding to `w`.
pub fn run(gpa: std.mem.Allocator, io: std.Io, root: std.Io.Dir, w: *std.Io.Writer) !bool {
    const source = try gpa.alloc(u8, limits.source_file_bytes_max);
    defer gpa.free(source);

    const build_file: SourceFile = .{ .dir = root, .name = "build.zig", .path = "build.zig" };
    var findings_count: u32 = try lintFile(io, w, build_file, source);
    var files_count: u32 = 1;
    var entries_read: u32 = 0;

    var stack: [limits.lint_directory_depth_max]Frame = undefined;
    const src = try root.openDir(io, "src", .{ .iterate = true });
    stack[0] = .{ .dir = src, .iterator = src.iterate(), .path_len = "src/".len };
    var depth: u8 = 1;
    defer for (stack[0..depth]) |frame| frame.dir.close(io);
    var path_buffer: [limits.repository_path_bytes_max]u8 = undefined;
    @memcpy(path_buffer[0.."src/".len], "src/");

    // A step reads an entry, which happens at most `lint_directory_entries_max` times before
    // the limit stops the walk, or leaves a directory, which happens once for `src/` and once
    // for each directory entry read. One more step sees the walk end.
    const steps_max = 2 * limits.lint_directory_entries_max + 2;
    for (0..steps_max) |_| {
        if (depth == 0) break;
        const frame = &stack[depth - 1];
        const entry = try frame.iterator.next(io) orelse {
            frame.dir.close(io);
            depth -= 1;
            continue;
        };
        if (entries_read == limits.lint_directory_entries_max) return error.LintTooManyEntries;
        entries_read += 1;
        const path = try appendPath(&path_buffer, frame.path_len, entry.name);
        switch (entry.kind) {
            .directory => {
                if (std.mem.eql(u8, entry.name, skipped_directory)) continue;
                if (depth == stack.len) return error.LintTooDeep;
                const dir = try frame.dir.openDir(io, entry.name, .{ .iterate = true });
                stack[depth] = .{
                    .dir = dir,
                    .iterator = dir.iterate(),
                    .path_len = @intCast(path.len + 1),
                };
                depth += 1;
                path_buffer[path.len] = '/';
            },
            .file => {
                if (!std.mem.endsWith(u8, entry.name, ".zig")) continue;
                if (files_count == limits.lint_files_max) return error.LintTooManyFiles;
                files_count += 1;
                const file: SourceFile = .{ .dir = frame.dir, .name = entry.name, .path = path };
                findings_count += try lintFile(io, w, file, source);
            },
            .block_device,
            .character_device,
            .named_pipe,
            .sym_link,
            .unix_domain_socket,
            .whiteout,
            .door,
            .event_port,
            .unknown,
            => {},
        }
    } else unreachable; // The walk ends within `steps_max` steps, as counted above.

    try w.print("lint: {d} files, {d} findings\n", .{ files_count, findings_count });
    return findings_count == 0;
}

const SourceFile = struct {
    dir: std.Io.Dir,
    /// The file's name in `dir`.
    name: []const u8,
    /// From the repository root.
    path: []const u8,
};

fn lintFile(io: std.Io, w: *std.Io.Writer, file: SourceFile, source: []u8) !u32 {
    const text = try file.dir.readFile(io, file.name, source);
    // A file that fills the buffer may have been cut short.
    if (text.len == source.len) return error.LintFileTooLarge;
    return checkSource(w, .{ .path = file.path, .text = text });
}

fn appendPath(
    buffer: *[limits.repository_path_bytes_max]u8,
    prefix_len: u16,
    name: []const u8,
) ![]u8 {
    if (prefix_len + name.len >= buffer.len) return error.LintPathTooLong;
    @memcpy(buffer[prefix_len..][0..name.len], name);
    return buffer[0 .. prefix_len + name.len];
}

pub const Source = struct {
    /// From the repository root, such as `src/core/limits.zig`.
    path: []const u8,
    text: []const u8,
};

/// Checks one file's text and prints each finding. Returns how many there were.
pub fn checkSource(w: *std.Io.Writer, source: Source) !u32 {
    var pure = false;
    for (pure_directories) |directory| {
        pure = pure or std.mem.startsWith(u8, source.path, directory);
    }
    const is_main = std.mem.eql(u8, std.Io.Dir.path.basename(source.path), "main.zig");

    var findings_count: u32 = 0;
    var lines = std.mem.splitScalar(u8, source.text, '\n');
    var line_number: u32 = 0;
    while (lines.next()) |line| {
        line_number += 1;
        const at: Location = .{ .path = source.path, .line = line_number };
        // Comments count toward a line's length, since they take up the same width.
        if (columns(line) > limits.line_columns_max) {
            try report(w, at, "line is longer than 100 columns");
            findings_count += 1;
        }
        var code_buffer: [limits.lint_line_bytes_max]u8 = undefined;
        const code = codeOf(line, &code_buffer);
        const scope: Scope = .{
            .pure = pure,
            .is_main = is_main,
            .is_connect = std.mem.eql(u8, source.path, connect_path),
        };
        findings_count += try checkCode(w, at, code, scope);
        const rest = source.text[lines.index orelse source.text.len ..];
        const start: FunctionStart = .{ .line = line, .rest = rest };
        if (functionLines(start)) |lines_count| {
            if (lines_count > limits.function_lines_max) {
                try report(w, at, "function is longer than 70 lines");
                findings_count += 1;
            }
        }
    }
    return findings_count;
}

const Location = struct {
    path: []const u8,
    line: u32,
};

const Scope = struct {
    pure: bool,
    is_main: bool,
    /// `db/connect.zig`, the one file that may call pg.zig's rollback.
    is_connect: bool = false,
};

/// The file whose `rollback` decides whether pg.zig's may run.
const connect_path = "src/db/connect.zig";

fn checkCode(w: *std.Io.Writer, at: Location, code: []const u8, scope: Scope) !u32 {
    var findings_count: u32 = 0;
    if (!scope.is_main and std.mem.indexOf(u8, code, "std.heap") != null) {
        try report(w, at, "std.heap appears only in a main.zig");
        findings_count += 1;
    }
    if (!scope.is_connect and callsPgRollback(code)) {
        try report(w, at, "end a transaction with connect.rollback or connect.transaction");
        findings_count += 1;
    }
    if (containsName(.{ .code = code, .name = "allocPrint" })) {
        try report(w, at, "build text with std.Io.Writer.fixed; there is no allocPrint");
        findings_count += 1;
    }
    if (usesHttpArena(code)) {
        try report(w, at, "req.arena and res.arena are http.zig's; use scratch for our data");
        findings_count += 1;
    }
    if (std.mem.indexOf(u8, code, "catch {}") != null) {
        try report(w, at, "an error is dropped with catch {}");
        findings_count += 1;
    }
    if (declaresAllocatorName(code)) {
        try report(w, at, "name an allocator gpa or scratch, never allocator");
        findings_count += 1;
    }
    if (bindsStdToOtherName(code)) {
        try report(w, at, "std is bound only to the name std");
        findings_count += 1;
    }
    if (scope.pure) {
        if (forbiddenInPure(code)) |found| {
            try w.print("{s}:{d}: pure code uses {s}{s}\n", .{
                at.path,
                at.line,
                found.name,
                found.hint,
            });
            findings_count += 1;
        }
    }
    return findings_count;
}

/// http.zig's arenas fall back to the heap when their buffer is full, so our data never goes in
/// them.
fn usesHttpArena(code: []const u8) bool {
    for ([_][]const u8{ "res.arena", "req.arena" }) |name| {
        if (containsName(.{ .code = code, .name = name })) return true;
    }
    return false;
}

const PureFinding = struct {
    name: []const u8,
    hint: []const u8 = "",
};

fn forbiddenInPure(code: []const u8) ?PureFinding {
    for (pure_world ++ pure_allocators) |text| {
        if (containsName(.{ .code = code, .name = text })) return .{ .name = text };
    }
    for (pure_keywords) |text| {
        const search: NameSearch = .{ .code = code, .name = text, .whole_word = true };
        if (containsName(search)) return .{ .name = text };
    }
    for (pure_prefix_rules) |rule| {
        if (findPrefix(code, rule)) return .{ .name = rule.prefix, .hint = rule.hint };
    }
    return null;
}

/// Whether `code` holds `name` where it is not the start of a longer name, so `std.c` matches
/// `std.c.time` and not `std.crypto`.
const NameSearch = struct {
    code: []const u8,
    name: []const u8,
    /// Also require that `name` does not end a longer name, as for a keyword.
    whole_word: bool = false,
};

fn containsName(search: NameSearch) bool {
    const code = search.code;
    const name = search.name;
    var start: usize = 0;
    // Each pass moves `start` forward by at least one byte.
    for (0..code.len + 1) |_| {
        const index = std.mem.indexOfPos(u8, code, start, name) orelse return false;
        const end = index + name.len;
        start = index + 1;
        const starts = !search.whole_word or index == 0 or !isNameByte(code[index - 1]);
        if (starts and (end == code.len or !isNameByte(code[end]))) return true;
    }
    unreachable;
}

/// Whether `code` binds `std` to a name other than `std`, such as `const S = @import("std");`
/// after `codeOf`, which would hide every other rule.
fn bindsStdToOtherName(code: []const u8) bool {
    const binding = "= std";
    var start: usize = 0;
    // Each pass moves `start` forward by at least one byte.
    for (0..code.len + 1) |_| {
        const index = std.mem.indexOfPos(u8, code, start, binding) orelse return false;
        start = index + 1;
        const end = index + binding.len;
        if (end < code.len and (isNameByte(code[end]) or code[end] == '.')) continue;
        const before = std.mem.trimEnd(u8, code[0..index], " ");
        const name_start = if (std.mem.lastIndexOfScalar(u8, before, ' ')) |space| space + 1 else 0;
        if (!std.mem.eql(u8, before[name_start..], "std")) return true;
    }
    unreachable;
}

fn isNameByte(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

/// Whether `code` names `rule.prefix` other than through one of its allowed members.
fn findPrefix(code: []const u8, rule: PrefixRule) bool {
    var start: usize = 0;
    // Each pass moves `start` forward by at least one byte.
    for (0..code.len + 1) |_| {
        const index = std.mem.indexOfPos(u8, code, start, rule.prefix) orelse return false;
        var allowed = false;
        for (rule.allowed) |member| {
            allowed = allowed or std.mem.startsWith(u8, code[index..], member);
        }
        if (!allowed) return true;
        start = index + 1;
    }
    unreachable;
}

/// A parameter, variable or constant named `allocator`, but not a field access such as
/// `std.testing.allocator`.
fn declaresAllocatorName(code: []const u8) bool {
    const name = "allocator";
    var start: usize = 0;
    // Each pass moves `start` forward by at least one byte.
    for (0..code.len + 1) |_| {
        const index = std.mem.indexOfPos(u8, code, start, name) orelse return false;
        start = index + 1;
        const before_ok = index == 0 or !isIdentifierByte(code[index - 1]);
        const after = std.mem.trimStart(u8, code[index + name.len ..], " ");
        const declares = std.mem.startsWith(u8, after, ":") or
            (std.mem.startsWith(u8, after, "=") and !std.mem.startsWith(u8, after, "=="));
        if (before_ok and declares) return true;
    }
    unreachable;
}

fn isIdentifierByte(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '.' or c == '@';
}

/// Copies `line` into `buffer` without its comment and without the contents of its string and
/// character literals, so the rules see only code. `@import("std")` is copied as `std`, since
/// it names the same thing and its string would otherwise be dropped, and `@import("root")`
/// is copied whole for the same reason. A line longer than `buffer` is cut short, and is
/// already a finding for its length.
fn codeOf(line: []const u8, buffer: *[limits.lint_line_bytes_max]u8) []const u8 {
    const std_import = "@import(\"std\")";
    const root_import = "@import(\"root\")";
    if (std.mem.startsWith(u8, std.mem.trimStart(u8, line, " "), "\\\\")) return "";
    const input = line[0..@min(line.len, buffer.len)];
    var len: usize = 0;
    var quote: ?u8 = null;
    var escaped = false;
    var i: usize = 0;
    // Each pass consumes at least one byte of `input`.
    for (0..input.len) |_| {
        if (i == input.len) break;
        const c = input[i];
        if (quote) |q| {
            if (escaped) {
                escaped = false;
            } else if (c == '\\') {
                escaped = true;
            } else if (c == q) {
                quote = null;
                buffer[len] = c;
                len += 1;
            }
            i += 1;
            continue;
        }
        if (std.mem.startsWith(u8, input[i..], root_import)) {
            @memcpy(buffer[len..][0..root_import.len], root_import);
            len += root_import.len;
            i += root_import.len;
            continue;
        }
        if (std.mem.startsWith(u8, input[i..], std_import)) {
            @memcpy(buffer[len..][0.."std".len], "std");
            len += "std".len;
            i += std_import.len;
            continue;
        }
        if (std.mem.startsWith(u8, input[i..], "//")) break;
        if (c == '"' or c == '\'') quote = c;
        buffer[len] = c;
        len += 1;
        i += 1;
    }
    return buffer[0..len];
}

/// Counts code points, so a line with non-ASCII text is measured as it looks.
fn columns(line: []const u8) usize {
    return std.unicode.utf8CountCodepoints(line) catch line.len;
}

const FunctionStart = struct {
    line: []const u8,
    /// The text after `line`.
    rest: []const u8,
};

/// When `start.line` starts a function with a body, returns how many lines it spans. `zig
/// fmt` puts the closing brace alone on a line, at the indentation of `fn`, unless the whole
/// function fits on its first line.
fn functionLines(start: FunctionStart) ?u32 {
    const line = start.line;
    const indent = line.len - std.mem.trimStart(u8, line, " ").len;
    if (!startsFunction(line[indent..])) return null;
    const line_end = std.mem.trimEnd(u8, line, " \r");
    if (std.mem.endsWith(u8, line_end, ";")) return null;
    if (std.mem.endsWith(u8, line_end, "}")) return 1;

    var rest = std.mem.splitScalar(u8, start.rest, '\n');
    var lines_count: u32 = 1;
    while (rest.next()) |next| {
        lines_count += 1;
        const trimmed = std.mem.trimEnd(u8, next, " \r");
        if (trimmed.len == indent + 1 and trimmed[indent] == '}') {
            if (std.mem.trimStart(u8, trimmed[0..indent], " ").len == 0) return lines_count;
        }
    }
    return null;
}

fn startsFunction(code: []const u8) bool {
    var rest = code;
    if (std.mem.startsWith(u8, rest, "pub ")) rest = rest["pub ".len..];
    for ([_][]const u8{ "inline ", "noinline ", "export " }) |qualifier| {
        if (std.mem.startsWith(u8, rest, qualifier)) rest = rest[qualifier.len..];
    }
    return std.mem.startsWith(u8, rest, "fn ");
}

fn report(w: *std.Io.Writer, at: Location, rule: []const u8) !void {
    try w.print("{s}:{d}: {s}\n", .{ at.path, at.line, rule });
}

const Case = struct {
    path: []const u8,
    text: []const u8,
    /// Every finding the text gives, one per line.
    expected: []const u8,
};

fn expectFindings(case: Case) !void {
    var buffer: [1024]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buffer);
    const findings_count = try checkSource(&w, .{ .path = case.path, .text = case.text });
    try std.testing.expectEqualStrings(case.expected, w.buffered());
    try std.testing.expectEqual(std.mem.count(u8, case.expected, "\n"), findings_count);
}

test "an allocator in core or views is a finding, and elsewhere is not" {
    const text = "fn decide(gpa: std.mem.Allocator) void {\n    _ = gpa;\n}\n";
    try expectFindings(.{
        .path = "src/core/a.zig",
        .text = text,
        .expected = "src/core/a.zig:1: pure code uses Allocator\n",
    });
    try expectFindings(.{
        .path = "src/views/a.zig",
        .text = text,
        .expected = "src/views/a.zig:1: pure code uses Allocator\n",
    });
    try expectFindings(.{
        .path = "src/db/load.zig",
        .text = text,
        .expected = "",
    });
}

test "pure code may use std.Io.Writer but no other part of std.Io" {
    try expectFindings(.{
        .path = "src/views/a.zig",
        .text = "fn render(w: *std.Io.Writer) void {}\n",
        .expected = "",
    });
    try expectFindings(.{
        .path = "src/core/a.zig",
        .text = "fn now(io: std.Io) void {}\n",
        .expected = "src/core/a.zig:1: pure code uses std.Io\n",
    });
    try expectFindings(.{
        .path = "src/core/a.zig",
        .text = "const t = std.Io.Timestamp.now(io, .real);\n",
        .expected = "src/core/a.zig:1: pure code uses std.Io\n",
    });
}

test "pure code may use std.time, std.fs.path and std.debug.assert, which reach nothing" {
    const text =
        \\const us_per_s = std.time.us_per_s;
        \\const epoch = std.time.epoch;
        \\const base = std.fs.path.basename("a/b");
        \\const assert = std.debug.assert;
        \\const ok = std.http.Status.ok;
        \\
    ;
    try expectFindings(.{
        .path = "src/core/a.zig",
        .text = text,
        .expected = "",
    });
}

test "pure code may not log, print, spawn or reach an Io another way" {
    const text =
        \\    std.log.info("x", .{});
        \\    std.debug.print("x", .{});
        \\    std.process.exit(1);
        \\    const t = try std.Thread.spawn(.{}, f, .{});
        \\    const io = std.Options.debug_io;
        \\
    ;
    try expectFindings(.{
        .path = "src/core/a.zig",
        .text = text,
        .expected = "src/core/a.zig:1: pure code uses std.log\n" ++
            "src/core/a.zig:2: pure code uses std.debug\n" ++
            "src/core/a.zig:3: pure code uses std.process\n" ++
            "src/core/a.zig:4: pure code uses std.Thread\n" ++
            "src/core/a.zig:5: pure code uses debug_io\n",
    });
}

test "@import(\"std\") counts as std, so it cannot hide a forbidden name" {
    try expectFindings(.{
        .path = "src/server/a.zig",
        .text = "const p = @import(\"std\").heap.page_allocator;\n",
        .expected = "src/server/a.zig:1: std.heap appears only in a main.zig\n",
    });
    try expectFindings(.{
        .path = "src/core/a.zig",
        .text = "const Io = @import(\"std\").Io;\n",
        .expected = "src/core/a.zig:1: pure code uses std.Io\n",
    });
    try expectFindings(.{
        .path = "src/core/a.zig",
        .text = "const std = @import(\"std\");\n",
        .expected = "",
    });
}

test "pure code cannot reach the world through std.c, std.DynLib, std.testing or a renamed std" {
    const text =
        \\const c = std.c;
        \\const t = c.time(null);
        \\const S = @import("std");
        \\const std2 = std;
        \\const lib = std.DynLib;
        \\var tmp = std.testing.tmpDir(.{});
        \\
    ;
    try expectFindings(.{
        .path = "src/core/a.zig",
        .text = text,
        .expected = "src/core/a.zig:1: pure code uses std.c\n" ++
            "src/core/a.zig:3: std is bound only to the name std\n" ++
            "src/core/a.zig:4: std is bound only to the name std\n" ++
            "src/core/a.zig:5: pure code uses std.DynLib\n" ++
            "src/core/a.zig:6: pure code uses std.testing; " ++
            "write std.testing.expect... and the rest in full\n",
    });
}

test "names that only start like a forbidden one, and std bound to std, pass" {
    const text =
        \\const std = @import("std");
        \\const hash = std.crypto.hash.sha2.Sha256;
        \\const smith = std.testing.Smith;
        \\const x = std.compress;
        \\fn check(a: u8) !void { try std.testing.expectEqual(1, a); }
        \\
    ;
    try expectFindings(.{ .path = "src/core/a.zig", .text = text, .expected = "" });
}

test "pure code may call std.testing.refAllDecls, and an alias of std.testing says what to write" {
    try expectFindings(.{
        .path = "src/core/a.zig",
        .text = "test {\n    std.testing.refAllDecls(@This());\n}\n",
        .expected = "",
    });
    try expectFindings(.{
        .path = "src/core/a.zig",
        .text = "const testing = std.testing;\n",
        .expected = "src/core/a.zig:1: pure code uses std.testing; " ++
            "write std.testing.expect... and the rest in full\n",
    });
}

test "pure code may not import root or declare anything extern" {
    const text =
        \\const root = @import("root");
        \\extern "c" fn time(t: ?*i64) i64;
        \\pub extern fn getpid() i32;
        \\
    ;
    try expectFindings(.{
        .path = "src/views/a.zig",
        .text = text,
        .expected = "src/views/a.zig:1: pure code uses @import(\"root\")\n" ++
            "src/views/a.zig:2: pure code uses extern\n" ++
            "src/views/a.zig:3: pure code uses extern\n",
    });
}

test "words that only look like extern or a root import pass" {
    const text =
        \\const external = 1;
        \\const my_extern = external;
        \\const root_name = "@import(\"root\") extern";
        \\// extern fn f() void; @import("root")
        \\const r = @import("rooted.zig");
        \\
    ;
    try expectFindings(.{ .path = "src/core/a.zig", .text = text, .expected = "" });
}

test "std.heap is allowed only in a main.zig, and comments and strings are ignored" {
    const text = "const arena = std.heap.ArenaAllocator;\n";
    try expectFindings(.{
        .path = "src/server/main.zig",
        .text = text,
        .expected = "",
    });
    try expectFindings(.{
        .path = "src/server/app.zig",
        .text = text,
        .expected = "src/server/app.zig:1: std.heap appears only in a main.zig\n",
    });
    try expectFindings(.{
        .path = "src/server/app.zig",
        .text = "// std.heap is not used here\n",
        .expected = "",
    });
    try expectFindings(.{
        .path = "src/core/a.zig",
        .text = "const s = \"an \\\"Allocator\\\"\"; // std.heap\n",
        .expected = "",
    });
    try expectFindings(.{
        .path = "src/core/a.zig",
        .text = "const q = '\"'; const t = \"std.heap\";\n",
        .expected = "",
    });
}

/// pg.zig's `Conn.rollback`, `Conn.tryRollback` and `Conn.execIgnoringState` run in any state,
/// however they are named: called as a method, through `pg.Conn`, by an alias or with `@call`.
/// So the names `rollback` and `tryRollback` are findings unless `connect.` comes directly
/// before them, and `execIgnoringState` is a finding anywhere.
fn callsPgRollback(code: []const u8) bool {
    return namesIdentifier(code, "rollback", "connect.") or
        namesIdentifier(code, "tryRollback", "connect.") or
        namesIdentifier(code, "execIgnoringState", null);
}

/// Whether `code` holds the whole identifier `name` anywhere but directly after `allowed`,
/// which itself starts an identifier or follows a `.`.
fn namesIdentifier(code: []const u8, name: []const u8, allowed: ?[]const u8) bool {
    var start: usize = 0;
    // Each pass moves `start` forward by at least one byte.
    for (0..code.len + 1) |_| {
        const index = std.mem.indexOfPos(u8, code, start, name) orelse return false;
        start = index + 1;
        const end = index + name.len;
        const starts = index == 0 or !isWordByte(code[index - 1]);
        const ends = end == code.len or !isWordByte(code[end]);
        if (!starts or !ends) continue;
        if (allowed) |prefix| {
            const before = code[0..index];
            if (std.mem.endsWith(u8, before, prefix)) {
                const prefix_start = index - prefix.len;
                if (prefix_start == 0 or !isWordByte(code[prefix_start - 1])) continue;
            }
        }
        return true;
    }
    unreachable;
}

fn isWordByte(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

test "pg.zig's rollback is named only in db/connect.zig" {
    const text =
        \\    conn.rollback() catch |err| log(err);
        \\    try conn.tryRollback();
        \\    try pg.Conn.rollback(conn);
        \\    const undo = pg.Conn.rollback;
        \\    try @call(.auto, pg.Conn.tryRollback, .{conn});
        \\    try conn.execIgnoringState("rollback");
        \\    try myconnect.rollback(conn);
        \\
    ;
    const finding = ": end a transaction with connect.rollback or connect.transaction\n";
    const path = "src/db/migrate.zig";
    try expectFindings(.{
        .path = path,
        .text = text,
        .expected = path ++ ":1" ++ finding ++ path ++ ":2" ++ finding ++ path ++ ":3" ++
            finding ++ path ++ ":4" ++ finding ++ path ++ ":5" ++ finding ++ path ++ ":6" ++
            finding ++ path ++ ":7" ++ finding,
    });
    try expectFindings(.{ .path = "src/db/connect.zig", .text = text, .expected = "" });
    const accepted =
        \\    connect.rollback(conn, cause); // not conn.rollback()
        \\    db.connect.rollback(conn, err);
        \\    const s = "conn.execIgnoringState(rollback)";
        \\    const rollback_count = rollbacks + 1;
        \\
    ;
    try expectFindings(.{ .path = "src/db/tests.zig", .text = accepted, .expected = "" });
}

test "an allocator named allocator, and catch {}, are findings" {
    try expectFindings(.{
        .path = "src/db/a.zig",
        .text = "fn f(allocator: Allocator) void {\n    g() catch {};\n}\n",
        .expected = "src/db/a.zig:1: name an allocator gpa or scratch, never allocator\n" ++
            "src/db/a.zig:2: an error is dropped with catch {}\n",
    });
    try expectFindings(.{
        .path = "src/db/a.zig",
        .text = "const a = std.testing.allocator;\n",
        .expected = "",
    });
}

test "allocPrint and http.zig's arenas are findings everywhere" {
    try expectFindings(.{
        .path = "src/server/a.zig",
        .text = "const t = try std.fmt.allocPrint(gpa, \"x\", .{});\n" ++
            "const v = context.res.arena;\nconst q = req.arena;\nconst r = req.arenas;\n",
        .expected = "src/server/a.zig:1: build text with std.Io.Writer.fixed; there is no " ++
            "allocPrint\n" ++
            "src/server/a.zig:2: req.arena and res.arena are http.zig's; use scratch for " ++
            "our data\n" ++
            "src/server/a.zig:3: req.arena and res.arena are http.zig's; use scratch for " ++
            "our data\n",
    });
}

fn repeat(comptime text: []const u8, comptime count: usize) []const u8 {
    comptime var result: []const u8 = "";
    inline for (0..count) |_| result = result ++ text;
    return result;
}

test "a function of 70 lines passes and one of 71 lines is a finding" {
    const body_70 = "fn f() void {\n" ++ comptime repeat("    x();\n", 68) ++ "}\n";
    const body_71 = "    fn g() void {\n" ++ comptime repeat("        x();\n", 69) ++ "    }\n";
    try expectFindings(.{
        .path = "src/db/a.zig",
        .text = body_70,
        .expected = "",
    });
    try expectFindings(.{
        .path = "src/db/a.zig",
        .text = body_71,
        .expected = "src/db/a.zig:1: function is longer than 70 lines\n",
    });
}

test "a one-line function is one line long, whatever follows it" {
    const body_70 = "pub fn f() void {\n" ++ comptime repeat("    x();\n", 68) ++ "}\n";
    try expectFindings(.{
        .path = "src/db/a.zig",
        .text = "pub fn deinit(_: *u8) void {}\n" ++ body_70,
        .expected = "",
    });
}

test "a line of 100 columns passes and one of 101 is a finding, comments included" {
    try expectFindings(.{
        .path = "src/db/a.zig",
        .text = "//" ++ comptime repeat("é", 98) ++ "\n",
        .expected = "",
    });
    try expectFindings(.{
        .path = "src/db/a.zig",
        .text = "//" ++ comptime repeat("x", 99) ++ "\n",
        .expected = "src/db/a.zig:1: line is longer than 100 columns\n",
    });
}

test "run skips fuzz_corpus directories, however many files they hold" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    try tmp.dir.writeFile(io, .{ .sub_path = "build.zig", .data = "" });
    try tmp.dir.createDirPath(io, "src/views/fuzz_corpus");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/views/html.zig", .data = "" });
    var name_buffer: [32]u8 = undefined;
    for (0..limits.lint_directory_entries_max + 1) |i| {
        const name = try std.fmt.bufPrint(&name_buffer, "src/views/fuzz_corpus/html-{d}", .{i});
        try tmp.dir.writeFile(io, .{ .sub_path = name, .data = "" });
    }
    var buffer: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buffer);
    try std.testing.expect(try run(std.testing.allocator, io, tmp.dir, &w));
    try std.testing.expectEqualStrings("lint: 2 files, 0 findings\n", w.buffered());
}

test "run reads lint_directory_entries_max entries and refuses one more" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    try tmp.dir.writeFile(io, .{ .sub_path = "build.zig", .data = "" });
    try tmp.dir.createDirPath(io, "src");
    var name_buffer: [32]u8 = undefined;
    for (0..limits.lint_directory_entries_max) |i| {
        const name = try std.fmt.bufPrint(&name_buffer, "src/notes-{d}.txt", .{i});
        try tmp.dir.writeFile(io, .{ .sub_path = name, .data = "" });
    }
    var buffer: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buffer);
    try std.testing.expect(try run(std.testing.allocator, io, tmp.dir, &w));
    try tmp.dir.writeFile(io, .{ .sub_path = "src/one-more.txt", .data = "" });
    try std.testing.expectError(
        error.LintTooManyEntries,
        run(std.testing.allocator, io, tmp.dir, &w),
    );
}

comptime {
    assert(limits.function_lines_max == 70);
    assert(limits.line_columns_max == 100);
}
