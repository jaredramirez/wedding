//! What `wedding-release migrate` applies, and whether `wedding-server` may start. Versions
//! are migration file names, applied in file-name order. A database ahead of the binary, as
//! between the migrate and deploy jobs or after a rollback, lets the server start.

const std = @import("std");
const assert = std.debug.assert;
const limits = @import("limits.zig");

pub const Plan = struct {
    /// Indexes into the embedded versions, in the order to apply them.
    pending: [limits.migrations_max]u16 = undefined,
    pending_count: u16 = 0,

    pub fn slice(plan_: *const Plan) []const u16 {
        return plan_.pending[0..plan_.pending_count];
    }

    /// The server starts only when the database has every migration the binary has.
    pub fn mayStart(plan_: *const Plan) bool {
        return plan_.pending_count == 0;
    }
};

pub const Versions = struct {
    /// The binary's migrations, in strictly ascending order.
    embedded: []const []const u8,
    /// The versions `schema_migrations` records, in any order.
    applied: []const []const u8,
};

pub fn plan(versions: Versions) Plan {
    assert(versions.embedded.len <= limits.migrations_max);
    assert(versions.applied.len <= limits.migrations_max);
    for (versions.embedded, 0..) |version, index| {
        assert(version.len > 0 and version.len <= limits.migration_version_bytes_max);
        if (index > 0) assert(std.mem.order(u8, versions.embedded[index - 1], version) == .lt);
    }
    var result: Plan = .{};
    for (versions.embedded, 0..) |version, index| {
        if (isApplied(versions.applied, version)) continue;
        result.pending[result.pending_count] = @intCast(index);
        result.pending_count += 1;
    }
    return result;
}

fn isApplied(applied: []const []const u8, version: []const u8) bool {
    for (applied) |candidate| {
        if (std.mem.eql(u8, candidate, version)) return true;
    }
    return false;
}

const embedded = [_][]const u8{ "0001_init.sql", "0002_notes.sql", "0003_registry.sql" };

test "a new database applies every migration in order, and may not start before" {
    const fresh = plan(.{ .embedded = &embedded, .applied = &.{} });
    try std.testing.expectEqualSlices(u16, &.{ 0, 1, 2 }, fresh.slice());
    try std.testing.expect(!fresh.mayStart());
}

test "only the missing migrations are applied, even one before a later applied one" {
    const gap = plan(
        .{ .embedded = &embedded, .applied = &.{ "0003_registry.sql", "0001_init.sql" } },
    );
    try std.testing.expectEqualSlices(u16, &.{1}, gap.slice());
    try std.testing.expect(!gap.mayStart());
}

test "a database with every migration, or ahead of the binary, may start" {
    const current = plan(.{ .embedded = &embedded, .applied = &embedded });
    try std.testing.expect(current.mayStart());
    const ahead = plan(.{ .embedded = embedded[0..2], .applied = &embedded });
    try std.testing.expect(ahead.mayStart());
}

const state = @import("state.zig");

const fuzz_corpus: []const []const u8 = &.{
    // The first two versions are applied, the third and fourth are embedded and not, and the
    // database lists them newest first.
    state.fuzzInput(&.{
        .{ .int = 1 }, .{ .int = 1 }, .{ .int = 1 }, .{ .int = 1 }, .{ .int = 1 }, .{ .int = 0 },
        .{ .int = 1 }, .{ .int = 0 }, .{ .int = 0 }, .{ .int = 0 }, .{ .int = 0 }, .{ .int = 0 },
        .{ .int = 0 }, .{ .int = 1 },
    }),
    // Every version is applied, and the database has one this build does not know.
    state.fuzzInput(&.{
        .{ .int = 1 }, .{ .int = 1 }, .{ .int = 1 }, .{ .int = 1 }, .{ .int = 1 }, .{ .int = 1 },
        .{ .int = 1 }, .{ .int = 1 }, .{ .int = 1 }, .{ .int = 1 }, .{ .int = 1 }, .{ .int = 1 },
        .{ .int = 1 }, .{ .int = 0 },
    }),
};

test "fuzz: each missing version is applied once, in order, and the server starts when none is" {
    try std.testing.fuzz({}, checkPlan, .{ .corpus = fuzz_corpus });
}

const fuzz_versions = [_][]const u8{ "0001_a", "0002_b", "0003_c", "0004_d", "0005_e", "0006_f" };

fn checkPlan(_: void, smith: *std.testing.Smith) !void {
    var embedded_buffer: [fuzz_versions.len][]const u8 = undefined;
    var embedded_count: usize = 0;
    var applied_buffer: [fuzz_versions.len + 1][]const u8 = undefined;
    var applied_count: usize = 0;
    // The plan should hold the embedded index of each version embedded and not applied.
    var expected: [fuzz_versions.len]u16 = undefined;
    var expected_count: usize = 0;
    for (fuzz_versions) |version| {
        const is_embedded = smith.value(bool);
        const is_applied = smith.value(bool);
        if (is_applied) {
            applied_buffer[applied_count] = version;
            applied_count += 1;
        }
        if (!is_embedded) continue;
        if (!is_applied) {
            expected[expected_count] = @intCast(embedded_count);
            expected_count += 1;
        }
        embedded_buffer[embedded_count] = version;
        embedded_count += 1;
    }
    if (smith.value(bool)) {
        applied_buffer[applied_count] = "9999_later";
        applied_count += 1;
    }
    // `schema_migrations` may list versions in any order.
    if (smith.value(bool)) std.mem.reverse([]const u8, applied_buffer[0..applied_count]);
    const result = plan(.{
        .embedded = embedded_buffer[0..embedded_count],
        .applied = applied_buffer[0..applied_count],
    });
    try std.testing.expectEqualSlices(u16, expected[0..expected_count], result.slice());
    try std.testing.expectEqual(expected_count == 0, result.mayStart());
}
