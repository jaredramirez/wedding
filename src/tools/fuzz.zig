//! `wedding fuzz --runs <n>`: runs `zig build test --fuzz=<n> -Doptimize=ReleaseSafe` and fails
//! when the fuzzer reports a failing input, because the build exits 0 after one. A Debug build
//! of the fuzzer cannot write its report, hence ReleaseSafe. The saved input is copied into
//! the failing module's `fuzz_corpus/`, ready to commit and add to the test.

const std = @import("std");
const assert = std.debug.assert;
const limits = @import("core").limits;

const usage = "usage: wedding fuzz --runs <n>, where n is a count such as 50000, 50K or 5M\n";
const fuzz_flag_prefix = "--fuzz=";

comptime {
    // `Failure` stores these lengths in u16 and u8 fields.
    assert(limits.fuzz_test_name_bytes_max <= std.math.maxInt(u16));
    assert(limits.repository_path_bytes_max <= std.math.maxInt(u16));
    assert(limits.fuzz_module_name_bytes_max <= std.math.maxInt(u8));
    assert(limits.fuzz_corpus_files_max <= 9999); // Corpus files are numbered with four digits.
}

pub fn run(
    gpa: std.mem.Allocator,
    io: std.Io,
    w: *std.Io.Writer,
    args: []const [:0]const u8,
) !bool {
    const runs = parseRuns(args) orelse {
        try w.writeAll(usage);
        return false;
    };
    const line_buffer = try gpa.alloc(u8, limits.fuzz_output_line_bytes_max);
    defer gpa.free(line_buffer);
    const input_buffer = try gpa.alloc(u8, limits.fuzz_input_bytes_max + 1);
    defer gpa.free(input_buffer);
    const corpus_buffer = try gpa.alloc(u8, limits.fuzz_input_bytes_max + 1);
    defer gpa.free(corpus_buffer);

    var fuzz_flag_buffer: [fuzz_flag_prefix.len + limits.fuzz_runs_bytes_max]u8 = undefined;
    const fuzz_flag = try std.fmt.bufPrint(&fuzz_flag_buffer, fuzz_flag_prefix ++ "{s}", .{runs});
    const argv = [_][]const u8{ "zig", "build", "test", fuzz_flag, "-Doptimize=ReleaseSafe" };
    try w.print("wedding fuzz: zig build test {s} -Doptimize=ReleaseSafe\n", .{fuzz_flag});
    try w.flush();

    var child = try std.process.spawn(io, .{
        .argv = &argv,
        .stdin = .ignore,
        .stdout = .inherit,
        .stderr = .pipe,
    });
    const failure = try readOutput(io, child.stderr.?, line_buffer);
    const term = try child.wait(io);

    if (failure.inputs_count > 0) {
        try reportFailedTests(w, &failure);
        try reportKept(io, w, &failure, .{ .input = input_buffer, .corpus = corpus_buffer });
        return false;
    }
    if (failure.errors_count > 0) {
        try w.print("wedding fuzz: the build printed {d} error lines, shown above\n", .{
            failure.errors_count,
        });
        return false;
    }
    if (!term.success()) {
        try w.writeAll("wedding fuzz: the build failed\n");
        return false;
    }
    try w.writeAll("wedding fuzz: no failures\n");
    return true;
}

/// Copies each line of the build's stderr to our stderr, and remembers what failed.
fn readOutput(io: std.Io, stderr: std.Io.File, line_buffer: []u8) !Failure {
    var echo_buffer: [limits.tool_output_buffer_bytes_max]u8 = undefined;
    var echo_writer = std.Io.File.stderr().writerStreaming(io, &echo_buffer);
    const echo = &echo_writer.interface;
    var reader = stderr.readerStreaming(io, line_buffer);
    var failure: Failure = .{};
    for (0..limits.fuzz_output_lines_max) |_| {
        const line = try reader.interface.takeDelimiter('\n') orelse break;
        try echo.print("{s}\n", .{line});
        failure.observe(line);
    } else return error.FuzzOutputTooLong;
    try echo.flush();
    return failure;
}

/// The failure is already reported; this says where its input went, or why it went nowhere.
fn reportKept(io: std.Io, w: *std.Io.Writer, failure: *const Failure, buffers: Buffers) !void {
    const saved = failure.saved() orelse {
        try w.print("wedding fuzz: could not tell which test and module failed; the input is " ++
            "at {s}\n", .{failure.path.get() orelse "the path the build printed above"});
        return;
    };
    const kept = keepInput(io, std.Io.Dir.cwd(), saved, buffers) catch |err| {
        try w.print("wedding fuzz: did not copy the input ({t}); it is at {s}\n", .{
            err,
            saved.path,
        });
        if (err == error.FuzzTestNotInModuleDirectory) {
            try w.writeAll("  wedding fuzz saves inputs only for fuzz tests in a file directly " ++
                "under src/<module>/, such as src/views/html.zig.\n");
        }
        return;
    };
    switch (kept.how) {
        .saved => try w.print(
            \\wedding fuzz: saved the input to {s}
            \\  Fix the code, then add @embedFile("fuzz_corpus/{s}") to the test's corpus,
            \\  so `zig build test` replays it on every run.
            \\
        , .{ kept.path(), kept.name() }),
        .already_saved => try w.print(
            "wedding fuzz: the input is already saved as {s}\n",
            .{kept.path()},
        ),
    }
}

/// One failing input, as the build reported it.
const Saved = struct {
    /// Such as `html.test.fuzz: escaped text contains no markup characters`.
    test_name: []const u8,
    /// Such as `.zig-cache/f/crash`.
    path: []const u8,
    /// The test binary, named for its module in `build.zig`, such as `views`.
    module: []const u8,
};

/// Holds copies, because each line is gone once the next one is read. The build writes every
/// failing input to the same path, so the input of the last failure is the one that survives.
const Failure = struct {
    /// Lines that report a saved input, even those whose name or path is too long to keep.
    inputs_count: u32 = 0,
    /// Other lines that start with `error:`. In fuzz mode the build prints a failed rerun or a
    /// failed file operation this way, and still exits 0. A clean run prints none.
    errors_count: u32 = 0,
    /// The first `fuzz_failures_listed_max` failing tests, in the order they failed.
    names: [limits.fuzz_failures_listed_max]Copy(limits.fuzz_test_name_bytes_max) = @splat(.{}),
    /// The last failing test, its saved input and the module that follows it.
    test_name: Copy(limits.fuzz_test_name_bytes_max) = .{},
    path: Copy(limits.repository_path_bytes_max) = .{},
    module: Copy(limits.fuzz_module_name_bytes_max) = .{},

    fn observe(failure: *Failure, line: []const u8) void {
        if (parseSavedInput(line)) |found| {
            if (failure.inputs_count < failure.names.len) {
                failure.names[failure.inputs_count].set(found.test_name);
            }
            failure.inputs_count += 1;
            failure.test_name.set(found.test_name);
            failure.path.set(found.path);
            failure.module.set(null);
        } else if (std.mem.startsWith(u8, std.mem.trimStart(u8, line, " "), "error:")) {
            failure.errors_count += 1;
        } else if (failure.inputs_count > 0 and failure.module.get() == null) {
            failure.module.set(parseFailedCommandModule(line));
        }
    }

    /// Everything needed to copy the last input, or null when a part is missing.
    fn saved(failure: *const Failure) ?Saved {
        return .{
            .test_name = failure.test_name.get() orelse return null,
            .path = failure.path.get() orelse return null,
            .module = failure.module.get() orelse return null,
        };
    }
};

/// A copy of up to `capacity` bytes of text, kept only when all of it fits.
fn Copy(comptime capacity: usize) type {
    comptime assert(capacity <= std.math.maxInt(u16));
    return struct {
        const Self = @This();
        buffer: [capacity]u8 = undefined,
        len: u16 = 0,

        fn set(copy: *Self, text: ?[]const u8) void {
            const kept = text orelse "";
            copy.len = if (kept.len <= capacity) @intCast(kept.len) else 0;
            @memcpy(copy.buffer[0..copy.len], kept[0..copy.len]);
        }

        fn get(copy: *const Self) ?[]const u8 {
            return if (copy.len == 0) null else copy.buffer[0..copy.len];
        }
    };
}

/// Names the failing tests. With more than one, only the last one's input is on disk.
fn reportFailedTests(w: *std.Io.Writer, failure: *const Failure) !void {
    const unnamed = "a fuzz test whose name is too long to show";
    if (failure.inputs_count == 1) {
        const name = failure.test_name.get() orelse unnamed;
        try w.print("wedding fuzz: {s} failed on an input\n", .{name});
        return;
    }
    try w.print("wedding fuzz: {d} fuzz tests failed on an input:\n", .{failure.inputs_count});
    const listed = @min(failure.inputs_count, failure.names.len);
    for (failure.names[0..listed]) |*name| try w.print("  {s}\n", .{name.get() orelse unnamed});
    if (failure.inputs_count > listed) {
        try w.print("  and {d} more\n", .{failure.inputs_count - listed});
    }
    try w.print("  The build saves every input to one path, so only the input of the last, " ++
        "{s}, survived. Fix it, then run wedding fuzz again for the others.\n", .{
        failure.test_name.get() orelse unnamed,
    });
}

const Buffers = struct {
    /// Holds the saved input, one byte larger than an input may be.
    input: []u8,
    /// Holds each corpus file in turn, to compare with the input.
    corpus: []u8,
};

const Kept = struct {
    path_buffer: [limits.repository_path_bytes_max]u8,
    path_len: u16,
    /// Where the file name starts in the path.
    name_start: u16,
    how: enum { saved, already_saved },

    fn path(kept: *const Kept) []const u8 {
        return kept.path_buffer[0..kept.path_len];
    }

    fn name(kept: *const Kept) []const u8 {
        return kept.path_buffer[kept.name_start..kept.path_len];
    }
};

/// Writes the input to `src/<module>/fuzz_corpus/<file>-<NNNN>` below `root`, numbered one
/// past the highest file of that test, unless a file there already holds the same bytes.
fn keepInput(io: std.Io, root: std.Io.Dir, saved: Saved, buffers: Buffers) !Kept {
    assert(buffers.input.len == limits.fuzz_input_bytes_max + 1);
    const place = try corpusPlace(saved);
    const input = try root.readFile(io, saved.path, buffers.input);
    if (input.len == buffers.input.len) return error.FuzzInputTooLarge;

    var path_buffer: [limits.repository_path_bytes_max]u8 = undefined;
    const source = try std.fmt.bufPrint(&path_buffer, "src/{s}/{s}.zig", .{
        saved.module,
        place.stem,
    });
    _ = root.statFile(io, source, .{}) catch |err| switch (err) {
        error.FileNotFound => return error.FuzzTestNotInModuleDirectory,
        else => return err,
    };
    const directory = try std.fmt.bufPrint(&path_buffer, "src/{s}/fuzz_corpus", .{saved.module});
    const open_options: std.Io.Dir.OpenOptions = .{ .iterate = true };
    var corpus_dir = try root.createDirPathOpen(io, directory, .{ .open_options = open_options });
    defer corpus_dir.close(io);

    var kept: Kept = undefined;
    const wanted: CorpusSearch = .{ .stem = place.stem, .input = input };
    const found = try findInCorpus(io, corpus_dir, wanted, buffers.corpus);
    const number = found.same orelse found.highest + 1;
    if (number > limits.fuzz_corpus_files_max) return error.FuzzCorpusFull;
    const kept_path = try std.fmt.bufPrint(&kept.path_buffer, "{s}/{s}-{d:0>4}", .{
        directory,
        place.stem,
        number,
    });
    kept.path_len = @intCast(kept_path.len);
    kept.name_start = @intCast(directory.len + 1);
    if (found.same != null) {
        kept.how = .already_saved;
        return kept;
    }
    try corpus_dir.writeFile(io, .{
        .sub_path = kept.name(),
        .data = input,
        .flags = .{ .exclusive = true },
    });
    kept.how = .saved;
    return kept;
}

const Place = struct {
    /// The test's file, without `.zig`: `html` for `html.test.fuzz: ...`.
    stem: []const u8,
};

/// Where a failing test's corpus lives. Only a test in a file directly under the module's
/// directory has a name of the form `<file>.test.<name>`; one in a nested file, such as
/// `routes.public.test.x`, cannot reach that directory's `fuzz_corpus/` with `@embedFile`.
fn corpusPlace(saved: Saved) error{FuzzTestNotInModuleDirectory}!Place {
    const dot = std.mem.indexOfScalar(u8, saved.test_name, '.') orelse
        return error.FuzzTestNotInModuleDirectory;
    const stem = saved.test_name[0..dot];
    if (!std.mem.startsWith(u8, saved.test_name[dot..], ".test.")) {
        return error.FuzzTestNotInModuleDirectory;
    }
    if (stem.len == 0 or !isPlainName(stem)) return error.FuzzTestNotInModuleDirectory;
    if (!isPlainName(saved.module)) return error.FuzzTestNotInModuleDirectory;
    return .{ .stem = stem };
}

const CorpusSearch = struct {
    stem: []const u8,
    input: []const u8,
};

const CorpusFound = struct {
    /// The number of a file holding the same bytes as the input.
    same: ?u16,
    /// The highest number of the test's files, or 0 when it has none.
    highest: u16,
};

fn findInCorpus(io: std.Io, dir: std.Io.Dir, search: CorpusSearch, buffer: []u8) !CorpusFound {
    var found: CorpusFound = .{ .same = null, .highest = 0 };
    var iterator = dir.iterate();
    for (0..limits.fuzz_corpus_directory_entries_max) |_| {
        const entry = try iterator.next(io) orelse return found;
        const number = corpusNumber(search, entry.name) orelse continue;
        found.highest = @max(found.highest, number);
        const contents = try dir.readFile(io, entry.name, buffer);
        if (std.mem.eql(u8, contents, search.input)) found.same = number;
    } else return error.FuzzCorpusDirectoryTooLarge;
}

/// The number in `<stem>-<NNNN>`, or null when `name` is not one of the test's files.
fn corpusNumber(search: CorpusSearch, name: []const u8) ?u16 {
    const stem = search.stem;
    if (name.len != stem.len + "-0000".len) return null;
    if (!std.mem.startsWith(u8, name, stem) or name[stem.len] != '-') return null;
    return std.fmt.parseInt(u16, name[stem.len + 1 ..], 10) catch null;
}

fn isPlainName(text: []const u8) bool {
    for (text) |c| if (!std.ascii.isAlphanumeric(c) and c != '_') return false;
    return true;
}

/// Accepts exactly `--runs <n>`, where n is digits with an optional K, M or G after them.
fn parseRuns(args: []const []const u8) ?[]const u8 {
    if (args.len != 2 or !std.mem.eql(u8, args[0], "--runs")) return null;
    const runs = args[1];
    if (runs.len == 0 or runs.len > limits.fuzz_runs_bytes_max) return null;
    const last = runs[runs.len - 1];
    const digits = if (last == 'K' or last == 'M' or last == 'G') runs[0 .. runs.len - 1] else runs;
    if (digits.len == 0) return null;
    for (digits) |c| if (!std.ascii.isDigit(c)) return null;
    return runs;
}

const SavedLine = struct {
    test_name: ?[]const u8,
    path: ?[]const u8,
};

/// Reads `error: test '<name>' <how it ended>; input saved to '<path>'`. The build runner
/// ends a test as `exited with code <n>`, `terminated with signal <signal>`, `stopped with
/// signal <signal>` or `terminated for unknown reason with code <n>`, so only the two ends
/// of the line are matched. A name or path that cannot be found is null; the line still
/// reports a failure.
fn parseSavedInput(line: []const u8) ?SavedLine {
    const name_marker = "error: test '";
    const path_marker = "; input saved to '";
    if (!std.mem.startsWith(u8, line, name_marker)) return null;
    const path_marker_index = std.mem.indexOf(u8, line, path_marker) orelse return null;
    const name_start = name_marker.len;
    const name_end = std.mem.lastIndexOf(u8, line[0..path_marker_index], "' ");
    const path_start = path_marker_index + path_marker.len;
    const path_end = std.mem.lastIndexOfScalar(u8, line, '\'');
    return .{
        .test_name = between(line, name_start, name_end),
        .path = between(line, path_start, path_end),
    };
}

/// The non-empty text of `line` from `start` up to `end`, or null.
fn between(line: []const u8, start: usize, end: ?usize) ?[]const u8 {
    const stop = end orelse return null;
    return if (stop > start) line[start..stop] else null;
}

/// Reads the test binary's name from `failed command: ./.zig-cache/o/<hash>/<module> ...`.
fn parseFailedCommandModule(line: []const u8) ?[]const u8 {
    const marker = "failed command: ";
    if (!std.mem.startsWith(u8, line, marker)) return null;
    const command = line[marker.len..];
    const program = command[0 .. std.mem.indexOfScalar(u8, command, ' ') orelse command.len];
    const module = std.Io.Dir.path.basename(program);
    if (module.len == 0 or !isPlainName(module)) return null;
    return module;
}

test "parseRuns accepts counts with an optional suffix and nothing else" {
    try std.testing.expectEqualStrings("50K", parseRuns(&.{ "--runs", "50K" }).?);
    try std.testing.expectEqualStrings("5000000", parseRuns(&.{ "--runs", "5000000" }).?);
    try std.testing.expectEqual(null, parseRuns(&.{"--runs"}));
    try std.testing.expectEqual(null, parseRuns(&.{ "--runs", "K" }));
    try std.testing.expectEqual(null, parseRuns(&.{ "--runs", "5k" }));
    try std.testing.expectEqual(null, parseRuns(&.{ "--runs", "5K", "extra" }));
    try std.testing.expectEqual(null, parseRuns(&.{ "--count", "5K" }));
    try std.testing.expectEqual(null, parseRuns(&.{ "--runs", "1234567890123" }));
}

test "parseSavedInput reads a failure however the test ended" {
    const name = "html.test.fuzz: escaped text contains no markup characters";
    const endings = [_][]const u8{
        "exited with code 1",
        "terminated with signal ABRT",
        "stopped with signal STOP",
        "terminated for unknown reason with code 7",
    };
    inline for (endings) |ending| {
        const line = "error: test '" ++ name ++ "' " ++ ending ++
            "; input saved to '.zig-cache/f/crash'";
        const found = parseSavedInput(line).?;
        try std.testing.expectEqualStrings(name, found.test_name.?);
        try std.testing.expectEqualStrings(".zig-cache/f/crash", found.path.?);
    }
    try std.testing.expectEqual(null, parseSavedInput("error: 'html.test.x' failed:"));
    try std.testing.expectEqual(null, parseSavedInput("error: test 'x' exited with code 1"));
}

test "parseFailedCommandModule reads the test binary's name" {
    const line = "failed command: ./.zig-cache/o/a07cec6f231c71dff7454aeea45a35fe/views " ++
        "--cache-dir=./.zig-cache --seed=0x8ab9e699 --listen=-";
    try std.testing.expectEqualStrings("views", parseFailedCommandModule(line).?);
    try std.testing.expectEqual(null, parseFailedCommandModule("Step: run test views"));
    try std.testing.expectEqual(null, parseFailedCommandModule("failed command: ./a/b.c y"));
}

test "Failure keeps a crash with the module that follows it" {
    var failure: Failure = .{};
    failure.observe("failed command: ./.zig-cache/o/1/core --listen=-");
    try std.testing.expectEqual(0, failure.inputs_count);
    failure.observe("error: test 'csv.test.fuzz: rows' terminated with signal ABRT; " ++
        "input saved to 'f/crash'");
    try std.testing.expectEqual(1, failure.inputs_count);
    try std.testing.expectEqual(null, failure.saved());
    failure.observe("failed command: ./.zig-cache/o/2/views --listen=-");
    const saved = failure.saved().?;
    try std.testing.expectEqualStrings("csv.test.fuzz: rows", saved.test_name);
    try std.testing.expectEqualStrings("f/crash", saved.path);
    try std.testing.expectEqualStrings("views", saved.module);
}

test "with two failures, Failure keeps the last, whose input is the one on disk, and names both" {
    var failure: Failure = .{};
    failure.observe("error: test 'limits.test.fuzz: a' exited with code 1; " ++
        "input saved to '.zig-cache/f/crash'");
    failure.observe("failed command: ./.zig-cache/o/1/core --listen=-");
    failure.observe("error: test 'html.test.fuzz: b' terminated with signal ABRT; " ++
        "input saved to '.zig-cache/f/crash'");
    failure.observe("failed command: ./.zig-cache/o/2/views --listen=-");
    const saved = failure.saved().?;
    try std.testing.expectEqualStrings("html.test.fuzz: b", saved.test_name);
    try std.testing.expectEqualStrings("views", saved.module);

    var buffer: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buffer);
    try reportFailedTests(&w, &failure);
    try std.testing.expectEqualStrings(
        "wedding fuzz: 2 fuzz tests failed on an input:\n" ++
            "  limits.test.fuzz: a\n" ++
            "  html.test.fuzz: b\n" ++
            "  The build saves every input to one path, so only the input of the last, " ++
            "html.test.fuzz: b, survived. Fix it, then run wedding fuzz again for the others.\n",
        w.buffered(),
    );
}

test "Failure counts every other error line, and nothing a clean run prints" {
    var failure: Failure = .{};
    const clean = [_][]const u8{
        "wedding fuzz: zig build test --fuzz=50K -Doptimize=ReleaseSafe",
        "Coverage: 0/9731 -> 50/9731 (0.51%)",
        "Values are accumulated across multiple runs when preserving the cache.",
        "failed command: ./.zig-cache/o/2/views --listen=-",
    };
    for (clean) |line| failure.observe(line);
    try std.testing.expectEqual(0, failure.errors_count);
    const swallowed = [_][]const u8{
        "error: step run test views: failed to rerun in fuzz mode: OutOfMemory",
        "error: test process unexpectedly terminated",
        "error: failed to open file '.zig-cache/f/crash': AccessDenied",
        "  error: failed to write file: NoSpaceLeft",
    };
    for (swallowed) |line| failure.observe(line);
    try std.testing.expectEqual(swallowed.len, failure.errors_count);
    try std.testing.expectEqual(0, failure.inputs_count);
}

test "Failure counts a failure even when the name is too long to keep" {
    var failure: Failure = .{};
    var line_buffer: [limits.fuzz_test_name_bytes_max + 64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&line_buffer);
    try w.writeAll("error: test '");
    try w.splatByteAll('n', limits.fuzz_test_name_bytes_max + 1);
    try w.writeAll("' exited with code 1; input saved to 'f/crash'");
    failure.observe(w.buffered());
    try std.testing.expectEqual(1, failure.inputs_count);
    try std.testing.expectEqual(null, failure.test_name.get());
    try std.testing.expectEqualStrings("f/crash", failure.path.get().?);
    try std.testing.expectEqual(null, failure.saved());
}

test "corpusPlace takes a test in a file directly under the module and refuses others" {
    const flat: Saved = .{ .test_name = "html.test.fuzz: x", .path = "f", .module = "views" };
    try std.testing.expectEqualStrings("html", (try corpusPlace(flat)).stem);
    const nested: Saved = .{
        .test_name = "routes.public.test.fuzz: x",
        .path = "f",
        .module = "server",
    };
    try std.testing.expectError(error.FuzzTestNotInModuleDirectory, corpusPlace(nested));
    const odd: Saved = .{ .test_name = "html.test.x", .path = "f", .module = "../views" };
    try std.testing.expectError(error.FuzzTestNotInModuleDirectory, corpusPlace(odd));
}

test "keepInput saves a new input once, numbers the next, and refuses a file outside the module" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    try tmp.dir.createDirPath(io, "src/views");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/views/html.zig", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "crash", .data = "first" });
    var input: [limits.fuzz_input_bytes_max + 1]u8 = undefined;
    var corpus: [limits.fuzz_input_bytes_max + 1]u8 = undefined;
    const buffers: Buffers = .{ .input = &input, .corpus = &corpus };
    const saved: Saved = .{ .test_name = "html.test.fuzz: x", .path = "crash", .module = "views" };

    const first = try keepInput(io, tmp.dir, saved, buffers);
    try std.testing.expectEqual(.saved, first.how);
    try std.testing.expectEqualStrings("src/views/fuzz_corpus/html-0001", first.path());
    const again = try keepInput(io, tmp.dir, saved, buffers);
    try std.testing.expectEqual(.already_saved, again.how);
    try std.testing.expectEqualStrings("src/views/fuzz_corpus/html-0001", again.path());

    try tmp.dir.writeFile(io, .{ .sub_path = "crash", .data = "second" });
    const second = try keepInput(io, tmp.dir, saved, buffers);
    try std.testing.expectEqualStrings("src/views/fuzz_corpus/html-0002", second.path());
    var check: [16]u8 = undefined;
    const contents = try tmp.dir.readFile(io, "src/views/fuzz_corpus/html-0002", &check);
    try std.testing.expectEqualStrings("second", contents);

    const config: Saved = .{
        .test_name = "config.test.fuzz: x",
        .path = "crash",
        .module = "config",
    };
    const outside = keepInput(io, tmp.dir, config, buffers);
    try std.testing.expectError(error.FuzzTestNotInModuleDirectory, outside);
}
