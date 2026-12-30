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
    const config = addModule(b, t, "src/config.zig", &.{});

    const httpz = b.dependency("httpz", .{ .target = t.target, .optimize = t.optimize });
    const pg = b.dependency("pg", .{
        .target = t.target,
        .optimize = t.optimize,
        // RDS requires TLS. pg.zig links the system's OpenSSL, found through pkg-config.
        .openssl = true,
    });

    const server = addModule(b, t, "src/server/main.zig", &.{
        .{ .name = "core", .module = core },
        .{ .name = "views", .module = views },
        .{ .name = "config", .module = config },
        .{ .name = "httpz", .module = httpz.module("httpz") },
        .{ .name = "pg", .module = pg.module("pg") },
        .{ .name = "build_options", .module = build_options.createModule() },
    });
    const release = addModule(b, t, "src/release/main.zig", &.{
        .{ .name = "core", .module = core },
        .{ .name = "config", .module = config },
        .{ .name = "pg", .module = pg.module("pg") },
    });
    const tools = addModule(b, t, "src/tools/main.zig", &.{
        .{ .name = "core", .module = core },
        .{ .name = "config", .module = config },
        .{ .name = "pg", .module = pg.module("pg") },
    });

    const server_exe = b.addExecutable(.{ .name = "wedding-server", .root_module = server });
    const release_exe = b.addExecutable(.{ .name = "wedding-release", .root_module = release });
    const tools_exe = b.addExecutable(.{ .name = "wedding", .root_module = tools });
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

    addTestStep(b, &.{
        .{ .name = "core", .module = core },
        .{ .name = "views", .module = views },
        .{ .name = "config", .module = config },
        .{ .name = "server", .module = server },
        .{ .name = "tools", .module = tools },
    });
    addLintStep(b, tools_exe);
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
