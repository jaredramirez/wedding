//! Environment variables into one `Config`, read once at start-up by each binary. The strings
//! in a `Config` point into the environment map it was parsed from.

const std = @import("std");
const assert = std.debug.assert;
const origin = @import("core").origin;

pub const Config = struct {
    database_url: []const u8,
    /// `db/connect.zig` requires it when `database_url` has `sslmode=verify-full`. It decides
    /// the mode from the decoded URL, so `verify%2Dfull` counts too.
    database_ca_file: ?[]const u8,
    /// The public origin, with no trailing slash.
    base_url: []const u8,
    secret_key_hex: []const u8,
    listen_port: u16,
    mailer: Mailer,
    /// Set when `mailer` is `.resend`.
    resend_api_key: ?[]const u8,
    /// Set when `mailer` is `.resend`.
    email_from: ?[]const u8,
    email_daily_cap: u32,
    cookie_secure: bool,

    pub const Mailer = enum { resend, log };
};

/// What was wrong, for the start-up message.
pub const Problem = struct {
    variable: []const u8,
    reason: []const u8,
};

const listen_port_default = 8080;
const email_daily_cap_default = 100;
const secret_key_bytes_min = 32;

/// Reads every variable. On `error.Invalid`, `problem` names the first variable that is
/// missing or wrong.
pub fn parse(env: *const std.process.Environ.Map, problem: *Problem) error{Invalid}!Config {
    const database_url = try required(env, "DATABASE_URL", problem);
    const base_url = try required(env, "BASE_URL", problem);
    try checkBaseUrl(base_url, problem);
    const secret_key_hex = try required(env, "SECRET_KEY", problem);
    try checkSecretKey(secret_key_hex, problem);

    const database_ca_file = env.get("DATABASE_CA_FILE");

    const mailer = try optionalEnum(Config.Mailer, env, "MAILER", .log, problem);
    const resend = mailer == .resend;
    const config: Config = .{
        .database_url = database_url,
        .database_ca_file = database_ca_file,
        .base_url = base_url,
        .secret_key_hex = secret_key_hex,
        .listen_port = try optionalInt(u16, env, "LISTEN_PORT", listen_port_default, problem),
        .mailer = mailer,
        .resend_api_key = if (resend) try required(env, "RESEND_API_KEY", problem) else null,
        .email_from = if (resend) try required(env, "EMAIL_FROM", problem) else null,
        .email_daily_cap = try optionalInt(
            u32,
            env,
            "EMAIL_DAILY_CAP",
            email_daily_cap_default,
            problem,
        ),
        .cookie_secure = try optionalBool(env, "COOKIE_SECURE", true, problem),
    };
    if (resend) assert(config.resend_api_key != null and config.email_from != null);
    return config;
}

/// Reads only what the operator commands use, `DATABASE_URL` and `DATABASE_CA_FILE`, so `wedding`
/// runs without the server's secret key or origin. Every other field holds its default, or
/// is empty where it has none; no operator command reads them, and nothing passes this
/// `Config` to the server.
pub fn parseForCommands(
    env: *const std.process.Environ.Map,
    problem: *Problem,
) error{Invalid}!Config {
    return .{
        .database_url = try required(env, "DATABASE_URL", problem),
        .database_ca_file = env.get("DATABASE_CA_FILE"),
        .base_url = "",
        .secret_key_hex = "",
        .listen_port = listen_port_default,
        .mailer = .log,
        .resend_api_key = null,
        .email_from = null,
        .email_daily_cap = email_daily_cap_default,
        .cookie_secure = true,
    };
}

fn required(
    env: *const std.process.Environ.Map,
    variable: []const u8,
    problem: *Problem,
) error{Invalid}![]const u8 {
    const value = env.get(variable) orelse "";
    if (value.len == 0) return fail(problem, .{
        .variable = variable,
        .reason = "is required and not set",
    });
    return value;
}

fn optionalInt(
    comptime T: type,
    env: *const std.process.Environ.Map,
    variable: []const u8,
    default: T,
    problem: *Problem,
) error{Invalid}!T {
    const value = env.get(variable) orelse return default;
    return std.fmt.parseInt(T, value, 10) catch fail(problem, .{
        .variable = variable,
        .reason = "is not a number in range",
    });
}

fn optionalBool(
    env: *const std.process.Environ.Map,
    variable: []const u8,
    default: bool,
    problem: *Problem,
) error{Invalid}!bool {
    const value = env.get(variable) orelse return default;
    if (std.mem.eql(u8, value, "true")) return true;
    if (std.mem.eql(u8, value, "false")) return false;
    return fail(problem, .{
        .variable = variable,
        .reason = "must be true or false",
    });
}

fn optionalEnum(
    comptime T: type,
    env: *const std.process.Environ.Map,
    variable: []const u8,
    default: T,
    problem: *Problem,
) error{Invalid}!T {
    const value = env.get(variable) orelse return default;
    return std.meta.stringToEnum(T, value) orelse fail(problem, .{
        .variable = variable,
        .reason = "is not a known value",
    });
}

/// `BASE_URL` is compared byte for byte with each POST's `Origin`, so it must be exactly the
/// origin a browser sends; otherwise every form would be refused with a 403.
fn checkBaseUrl(base_url: []const u8, problem: *Problem) error{Invalid}!void {
    const found = origin.baseUrlProblem(base_url) orelse return;
    return fail(problem, .{ .variable = "BASE_URL", .reason = found.message() });
}

fn checkSecretKey(secret_key_hex: []const u8, problem: *Problem) error{Invalid}!void {
    if (secret_key_hex.len < secret_key_bytes_min * 2) {
        return fail(problem, .{
            .variable = "SECRET_KEY",
            .reason = "must be at least 32 bytes, written as hex",
        });
    }
    if (secret_key_hex.len % 2 != 0) {
        return fail(problem, .{
            .variable = "SECRET_KEY",
            .reason = "must be whole bytes of hex",
        });
    }
    for (secret_key_hex) |c| {
        if (!std.ascii.isHex(c)) return fail(problem, .{
            .variable = "SECRET_KEY",
            .reason = "must be hex",
        });
    }
}

fn fail(problem: *Problem, found: Problem) error{Invalid} {
    problem.* = found;
    return error.Invalid;
}

const secret_key_test = "00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff";

fn testEnv(pairs: []const [2][]const u8) !std.process.Environ.Map {
    var env: std.process.Environ.Map = .init(std.testing.allocator);
    errdefer env.deinit();
    for (pairs) |pair| try env.put(pair[0], pair[1]);
    return env;
}

test "parse fills defaults when only the required variables are set" {
    var env = try testEnv(&.{
        .{ "DATABASE_URL", "postgresql://localhost/wedding?sslmode=disable" },
        .{ "BASE_URL", "https://wedding.example.com" },
        .{ "SECRET_KEY", secret_key_test },
    });
    defer env.deinit();
    var problem: Problem = undefined;
    const config = try parse(&env, &problem);
    try std.testing.expectEqual(8080, config.listen_port);
    try std.testing.expectEqual(Config.Mailer.log, config.mailer);
    try std.testing.expectEqual(100, config.email_daily_cap);
    try std.testing.expect(config.cookie_secure);
    try std.testing.expectEqual(null, config.database_ca_file);
    try std.testing.expectEqual(null, config.resend_api_key);
}

test "parse names the first missing required variable" {
    var env = try testEnv(&.{
        .{ "DATABASE_URL", "postgresql://localhost/wedding" },
        .{ "SECRET_KEY", secret_key_test },
    });
    defer env.deinit();
    var problem: Problem = undefined;
    try std.testing.expectError(error.Invalid, parse(&env, &problem));
    try std.testing.expectEqualStrings("BASE_URL", problem.variable);
}

test "parse requires the Resend settings with resend" {
    var env = try testEnv(&.{
        .{ "DATABASE_URL", "postgresql://localhost/wedding?sslmode=verify-full" },
        .{ "BASE_URL", "http://localhost:8080" },
        .{ "SECRET_KEY", secret_key_test },
        .{ "MAILER", "resend" },
    });
    defer env.deinit();
    var problem: Problem = undefined;
    try std.testing.expectError(error.Invalid, parse(&env, &problem));
    try std.testing.expectEqualStrings("RESEND_API_KEY", problem.variable);
}

test "parse rejects a short secret key, a bad port and a bad boolean" {
    var env = try testEnv(&.{
        .{ "DATABASE_URL", "postgresql://localhost/wedding" },
        .{ "BASE_URL", "http://localhost:8080" },
        .{ "SECRET_KEY", secret_key_test[0 .. secret_key_test.len - 2] },
    });
    defer env.deinit();
    var problem: Problem = undefined;
    try std.testing.expectError(error.Invalid, parse(&env, &problem));
    try std.testing.expectEqualStrings("SECRET_KEY", problem.variable);

    try env.put("SECRET_KEY", secret_key_test);
    try env.put("LISTEN_PORT", "65536");
    try std.testing.expectError(error.Invalid, parse(&env, &problem));
    try std.testing.expectEqualStrings("LISTEN_PORT", problem.variable);

    try env.put("LISTEN_PORT", "65535");
    try env.put("COOKIE_SECURE", "no");
    try std.testing.expectError(error.Invalid, parse(&env, &problem));
    try std.testing.expectEqualStrings("COOKIE_SECURE", problem.variable);
}

test "parse refuses a BASE_URL a browser would not send as its Origin" {
    var env = try testEnv(&.{
        .{ "DATABASE_URL", "postgresql://localhost/wedding" },
        .{ "SECRET_KEY", secret_key_test },
    });
    defer env.deinit();
    var problem: Problem = undefined;
    const refused = [_][]const u8{
        "https://Wedding.example.com",
        "https://wedding.example.com:443",
        "http:///x",
        "http://localhost:8080/",
    };
    for (refused) |base_url| {
        try env.put("BASE_URL", base_url);
        try std.testing.expectError(error.Invalid, parse(&env, &problem));
        try std.testing.expectEqualStrings("BASE_URL", problem.variable);
    }
    try env.put("BASE_URL", "http://localhost:8080");
    _ = try parse(&env, &problem);
}

test "the operator commands need only DATABASE_URL" {
    var env = try testEnv(&.{
        .{ "DATABASE_URL", "postgresql://localhost/wedding?sslmode=disable" },
        .{ "DATABASE_CA_FILE", "ca.crt" },
    });
    defer env.deinit();
    var problem: Problem = undefined;
    const config = try parseForCommands(&env, &problem);
    try std.testing.expectEqualStrings(
        "postgresql://localhost/wedding?sslmode=disable",
        config.database_url,
    );
    try std.testing.expectEqualStrings("ca.crt", config.database_ca_file.?);
    // The server's parse refuses the same environment.
    try std.testing.expectError(error.Invalid, parse(&env, &problem));
    var empty = try testEnv(&.{});
    defer empty.deinit();
    try std.testing.expectError(error.Invalid, parseForCommands(&empty, &problem));
    try std.testing.expectEqualStrings("DATABASE_URL", problem.variable);
}
