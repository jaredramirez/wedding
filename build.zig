const std = @import("std");

const Target = struct {
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
};

pub fn build(b: *std.Build) void {
    const t: Target = .{
        .target = b.standardTargetOptions(.{}),
        .optimize = b.standardOptimizeOption(.{}),
    };
    const build_id = b.option(
        []const u8,
        "build-id",
        "Commit the binaries are built from, added to static URLs (default: dev)",
    ) orelse "dev";
    const build_options = b.addOptions();
    build_options.addOption([]const u8, "build_id", build_id);

    // Pure modules. Neither imports http.zig or pg.zig, so an import of either fails to compile.
    const core = addModule(b, t, "src/core/root.zig", &.{});
    const views = addModule(b, t, "src/views/root.zig", &.{.{ .name = "core", .module = core }});
    const config = addModule(b, t, "src/config.zig", &.{.{ .name = "core", .module = core }});

    const httpz = b.dependency("httpz", .{ .target = t.target, .optimize = t.optimize });
    const pg = b.dependency("pg", .{
        .target = t.target,
        .optimize = t.optimize,
        // RDS requires TLS. pg.zig links the system's OpenSSL, found through pkg-config.
        .openssl = true,
    });

    const db = addModule(b, t, "src/db/root.zig", &.{
        .{ .name = "core", .module = core },
        .{ .name = "config", .module = config },
        .{ .name = "pg", .module = pg.module("pg") },
        .{ .name = "migrations", .module = addMigrations(b) },
    });

    const server_imports: []const std.Build.Module.Import = &.{
        .{ .name = "core", .module = core },
        .{ .name = "views", .module = views },
        .{ .name = "config", .module = config },
        .{ .name = "db", .module = db },
        .{ .name = "httpz", .module = httpz.module("httpz") },
        .{ .name = "pg", .module = pg.module("pg") },
        .{ .name = "build_options", .module = build_options.createModule() },
    };
    const server = addModule(b, t, "src/server/main.zig", server_imports);
    // The two command-line binaries import the same modules.
    const commands: []const std.Build.Module.Import = &.{
        .{ .name = "core", .module = core },
        .{ .name = "config", .module = config },
        .{ .name = "db", .module = db },
        .{ .name = "pg", .module = pg.module("pg") },
    };
    const release = addModule(b, t, "src/release/main.zig", commands);
    const tools = addModule(b, t, "src/tools/main.zig", commands);

    const tools_exe = addExecutables(b, t, build_id, .{
        .server = server,
        .release = release,
        .tools = tools,
    });

    addTestStep(b, &.{
        .{ .name = "core", .module = core },
        .{ .name = "views", .module = views },
        .{ .name = "config", .module = config },
        .{ .name = "server", .module = server },
        .{ .name = "tools", .module = tools },
    });
    addTestDbStep(b, t, .{ .db = db, .server = server_imports, .tools = commands, .tool = tools });
    addLintStep(b, tools_exe);
}

/// The three binaries, installed, and `zig build run`. Returns the `wedding` tool, which the
/// lint step runs.
fn addExecutables(
    b: *std.Build,
    t: Target,
    build_id: []const u8,
    roots: struct {
        server: *std.Build.Module,
        release: *std.Build.Module,
        tools: *std.Build.Module,
    },
) *std.Build.Step.Compile {
    const server_exe = b.addExecutable(.{ .name = "wedding-server", .root_module = roots.server });
    const release_exe = b.addExecutable(.{
        .name = "wedding-release",
        .root_module = roots.release,
    });
    const tools_exe = b.addExecutable(.{ .name = "wedding", .root_module = roots.tools });
    if (t.optimize != .debug and !isCommitHash(build_id)) {
        refuseBuildId(b, &.{ server_exe, release_exe });
    }
    b.installArtifact(server_exe);
    b.installArtifact(release_exe);
    b.installArtifact(tools_exe);

    // The server reads static/ relative to its working directory.
    const run_server = b.addRunArtifact(server_exe);
    run_server.setCwd(b.path("."));
    run_server.addPassthruArgs();
    b.step("run", "Run wedding-server on LISTEN_PORT, default 8080").dependOn(&run_server.step);
    return tools_exe;
}

/// The database tests need the cluster `wedding dev-db` starts, so they are their own step:
/// the `db` module's, the server's handler tests, which drive `dispatch` against it, and the
/// operator commands' tests. They make their own databases on it and leave the seeded one
/// alone, so they run every time.
fn addTestDbStep(
    b: *std.Build,
    t: Target,
    roots: struct {
        db: *std.Build.Module,
        /// The imports of the server's main and of the tool's, which the tests are rooted beside.
        server: []const std.Build.Module.Import,
        tools: []const std.Build.Module.Import,
        /// The tool's main, which the handler tests run `send-invites` from, to show a
        /// guest's requests go through while it hands a text to Messages.
        tool: *std.Build.Module,
    },
) void {
    const server_tests = addModule(b, t, "src/server/tests.zig", roots.server);
    server_tests.addImport("tools", roots.tool);
    const modules = [_]std.Build.Module.Import{
        .{ .name = "db", .module = roots.db },
        // The handler tests are rooted beside the server's main, with the same imports.
        .{ .name = "server-db", .module = server_tests },
        // The operator commands' tests are rooted beside the tool's main, with its imports.
        .{
            .name = "tools-db",
            .module = addModule(b, t, "src/tools/tests.zig", roots.tools),
        },
    };
    // `-Dtest-filter=plus-one` runs only the tests whose names hold that text.
    const filters = b.option([]const []const u8, "test-filter", "Run only matching test-db tests");
    const step = b.step("test-db", "Run the database tests against the wedding dev-db cluster");
    for (modules) |module| {
        const tests = b.addTest(.{
            .name = module.name,
            .root_module = module.module,
            .filters = filters orelse &.{},
        });
        const run_tests = b.addRunArtifact(tests);
        run_tests.has_side_effects = true;
        // `DATABASE_CA_FILE` and `static/` are relative to the repository.
        run_tests.setCwd(b.path("."));
        step.dependOn(&run_tests.step);
    }
}

/// A module whose `all` holds every file in `db/migrations/`, embedded, in file-name order.
/// `@embedFile` cannot reach outside the module it is in, so the files are copied next to a
/// generated root that embeds them.
fn addMigrations(b: *std.Build) *std.Build.Module {
    const io = b.graph.io;
    // The configure step is cached; a file added to or removed from the directory reruns it.
    b.dependOnDirectoryContents(b.path("db/migrations"));
    var dir = b.root.openDir(io, "db/migrations", .{ .iterate = true }) catch |err|
        std.debug.panic("cannot open db/migrations: {t}", .{err});
    defer dir.close(io);
    var names: std.ArrayList([]const u8) = .empty;
    var entries = dir.iterate();
    // Each pass reads one entry of the directory.
    while (entries.next(io) catch |err| std.debug.panic("cannot list db/migrations: {t}", .{
        err,
    })) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".sql")) continue;
        names.append(b.allocator, b.dupe(entry.name)) catch @panic("out of memory");
    }
    std.mem.sort([]const u8, names.items, {}, lessThan);

    const files = b.addWriteFiles();
    var source: std.Io.Writer.Allocating = .init(b.allocator);
    const w = &source.writer;
    w.writeAll(
        \\pub const Migration = struct { version: []const u8, sql: []const u8 };
        \\pub const all = [_]Migration{
        \\
    ) catch @panic("out of memory");
    for (names.items) |name| {
        _ = files.addCopyFile(b.path(b.fmt("db/migrations/{s}", .{name})), name);
        const line = "    .{{ .version = \"{s}\", .sql = @embedFile(\"{s}\") }},\n";
        w.print(line, .{ name, name }) catch
            @panic("out of memory");
    }
    w.writeAll("};\n") catch @panic("out of memory");
    const root = files.add("migrations.zig", source.written());
    return b.createModule(.{ .root_source_file = root });
}

fn lessThan(_: void, left: []const u8, right: []const u8) bool {
    return std.mem.order(u8, left, right) == .lt;
}

fn addModule(
    b: *std.Build,
    t: Target,
    root_source_file: []const u8,
    imports: []const std.Build.Module.Import,
) *std.Build.Module {
    return b.createModule(.{
        .root_source_file = b.path(root_source_file),
        .target = t.target,
        .optimize = t.optimize,
        .imports = imports,
    });
}

/// Each test binary is named for its module, and `wedding fuzz` reads that name to find
/// where a failing input belongs.
fn addTestStep(b: *std.Build, modules: []const std.Build.Module.Import) void {
    const test_step = b.step("test", "Run the example tests and replay every fuzz corpus");
    for (modules) |module| {
        const tests = b.addTest(.{ .name = module.name, .root_module = module.module });
        test_step.dependOn(&b.addRunArtifact(tests).step);
    }
}

/// The lint reads files the build graph does not track, so it runs every time.
fn addLintStep(b: *std.Build, tools_exe: *std.Build.Step.Compile) void {
    const run_lint = b.addRunArtifact(tools_exe);
    run_lint.addArg("lint");
    run_lint.setCwd(b.path("."));
    run_lint.has_side_effects = true;
    const lint_step = b.step("lint", "Check the rules in implementing.md that a program can check");
    lint_step.dependOn(&run_lint.step);
}

/// A deployed build's static URLs must change with each commit, so a release build of the
/// deployed binaries needs the commit. Tests, and so `wedding fuzz`, do not.
fn refuseBuildId(b: *std.Build, deployed: []const *std.Build.Step.Compile) void {
    const fail = b.addFail(
        "wedding-server and wedding-release need -Dbuild-id=<commit hash>, 7 to 64 " ++
            "lowercase hex digits, when -Doptimize is not Debug, so a deploy cannot serve " ++
            "?v=dev or an empty ?v= URL",
    );
    for (deployed) |exe| exe.step.dependOn(&fail.step);
}

/// A git commit hash, abbreviated or whole: 7 to 64 lowercase hex digits, so an unset
/// variable, `dev` or a word cannot pass for one.
fn isCommitHash(build_id: []const u8) bool {
    if (build_id.len < 7 or build_id.len > 64) return false;
    for (build_id) |c| {
        const hex = (c >= '0' and c <= '9') or (c >= 'a' and c <= 'f');
        if (!hex) return false;
    }
    return true;
}
