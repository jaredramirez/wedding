//! Environment variables into one `Config`, read once at start-up by each binary. The strings
//! in a `Config` point into the environment map it was parsed from.

const std = @import("std");
const assert = std.debug.assert;
const core = @import("core");
const email_address = core.email_address;
const limits = core.limits;
const origin = core.origin;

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
    // The outbox keeps `outbox_login_code_reserve` sends a day for login codes, so a cap at or
    // below it would never send a confirmation. 0 is refused with the rest: a cap that sends
    // nothing leaves a server that looks healthy and lets no guest sign in.
    if (config.email_daily_cap <= limits.outbox_login_code_reserve) return fail(problem, .{
        .variable = "EMAIL_DAILY_CAP",
        .reason = std.fmt.comptimePrint("must be more than {d}, the sends a day kept for " ++
            "login codes, or no confirmation is ever sent", .{limits.outbox_login_code_reserve}),
    });
    if (resend) {
        try checkApiKey(config.resend_api_key.?, problem);
        try checkEmailFrom(config.email_from.?, problem);
    }
    // `MAILER=log` prints each login code to standard output, so it is for development, which
    // is where cookies go without `Secure`. The server also refuses it in a release build.
    if (mailer == .log and config.cookie_secure) return fail(problem, .{
        .variable = "MAILER",
        .reason = "is log, which prints login codes, and COOKIE_SECURE is true; " ++
            "use MAILER=resend, or COOKIE_SECURE=false in development",
    });
    return config;
}

/// Sent in the `Authorization` header, so a byte that could end the header is refused.
fn checkApiKey(key: []const u8, problem: *Problem) error{Invalid}!void {
    if (!isApiKey(key)) return fail(problem, .{
        .variable = "RESEND_API_KEY",
        .reason = "must be at most 128 printable characters with no space",
    });
}

/// Printable ASCII, no space, at most `resend_api_key_bytes_max`, as Resend's keys are.
pub fn isApiKey(key: []const u8) bool {
    if (key.len == 0 or key.len > limits.resend_api_key_bytes_max) return false;
    for (key) |c| if (c <= ' ' or c > '~') return false;
    return true;
}

fn checkEmailFrom(from: []const u8, problem: *Problem) error{Invalid}!void {
    if (!isEmailFrom(from)) return fail(problem, .{
        .variable = "EMAIL_FROM",
        .reason = "must be an address, or a name and <address>, on one line",
    });
}

/// `hello@example.com` or `Ana & Luis <hello@example.com>`, at most `email_from_bytes_max`:
/// UTF-8 with no control character, so no header Resend builds from it can be split, an
/// address `email_address` accepts, and a name with no `<`, `>` or `"`.
pub fn isEmailFrom(from: []const u8) bool {
    if (from.len == 0 or from.len > limits.email_from_bytes_max) return false;
    if (!std.unicode.utf8ValidateSlice(from)) return false;
    for (from) |c| if (c < ' ' or c == 0x7f) return false;
    const open = std.mem.findScalar(u8, from, '<') orelse return isAddress(from);
    if (from[from.len - 1] != '>') return false;
    const name = std.mem.trimEnd(u8, from[0..open], " ");
    if (name.len == 0 or name.len != open - 1) return false;
    for (name) |c| if (c == '<' or c == '>' or c == '"') return false;
    return isAddress(from[open + 1 .. from.len - 1]);
}

fn isAddress(text: []const u8) bool {
    return email_address.normalize(text) == .address;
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

test "parse fills defaults when only the required variables and COOKIE_SECURE=false are set" {
    var env = try testEnv(&.{
        .{ "DATABASE_URL", "postgresql://localhost/wedding?sslmode=disable" },
        .{ "BASE_URL", "https://wedding.example.com" },
        .{ "SECRET_KEY", secret_key_test },
        .{ "COOKIE_SECURE", "false" },
    });
    defer env.deinit();
    var problem: Problem = undefined;
    const config = try parse(&env, &problem);
    try std.testing.expectEqual(8080, config.listen_port);
    try std.testing.expectEqual(Config.Mailer.log, config.mailer);
    try std.testing.expectEqual(100, config.email_daily_cap);
    try std.testing.expect(!config.cookie_secure);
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
    try env.put("COOKIE_SECURE", "false");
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

test "MAILER=log, the default, is refused while COOKIE_SECURE is true, its default" {
    var env = try testEnv(&.{
        .{ "DATABASE_URL", "postgresql://localhost/wedding" },
        .{ "BASE_URL", "https://wedding.example.com" },
        .{ "SECRET_KEY", secret_key_test },
    });
    defer env.deinit();
    var problem: Problem = undefined;
    try std.testing.expectError(error.Invalid, parse(&env, &problem));
    try std.testing.expectEqualStrings("MAILER", problem.variable);
    try env.put("MAILER", "log");
    try env.put("COOKIE_SECURE", "true");
    try std.testing.expectError(error.Invalid, parse(&env, &problem));
    try std.testing.expectEqualStrings("MAILER", problem.variable);
    // Resend with Secure cookies is production, and starts.
    try env.put("MAILER", "resend");
    try env.put("RESEND_API_KEY", "re_123abc");
    try env.put("EMAIL_FROM", "Ana & Luis <hello@example.com>");
    const config = try parse(&env, &problem);
    try std.testing.expectEqualStrings("re_123abc", config.resend_api_key.?);
}

test "RESEND_API_KEY and EMAIL_FROM refuse what could split a header, and lengths past limits" {
    var env = try testEnv(&.{
        .{ "DATABASE_URL", "postgresql://localhost/wedding" },
        .{ "BASE_URL", "https://wedding.example.com" },
        .{ "SECRET_KEY", secret_key_test },
        .{ "MAILER", "resend" },
        .{ "EMAIL_FROM", "hello@example.com" },
    });
    defer env.deinit();
    var problem: Problem = undefined;
    const bad_keys = [_][]const u8{ "re_1\r\nX-Evil: 1", "re 1", "re_1\x7f" };
    for (bad_keys) |key| {
        try env.put("RESEND_API_KEY", key);
        try std.testing.expectError(error.Invalid, parse(&env, &problem));
        try std.testing.expectEqualStrings("RESEND_API_KEY", problem.variable);
    }
    const longest: [limits.resend_api_key_bytes_max + 1]u8 = @splat('k');
    try std.testing.expect(isApiKey(longest[0 .. longest.len - 1]));
    try std.testing.expect(!isApiKey(&longest));
    try env.put("RESEND_API_KEY", "re_1");

    const bad_froms = [_][]const u8{
        "hello@example.com\r\nBcc: x@example.com",
        "Ana <hello@example.com",
        "<hello@example.com>",
        "Ana  <hello@example.com>",
        "A\"na <hello@example.com>",
        "Ana <a..b@example.com>",
        "Ana <hello@example.com> x",
        "hello",
    };
    for (bad_froms) |from| {
        try env.put("EMAIL_FROM", from);
        try std.testing.expectError(error.Invalid, parse(&env, &problem));
        try std.testing.expectEqualStrings("EMAIL_FROM", problem.variable);
    }
    try std.testing.expect(isEmailFrom("Ana & Luis <hello@example.com>"));
    try std.testing.expect(isEmailFrom("Ána y Luis <hello@example.com>"));
    const address = "hello@example.com";
    const fits: [limits.email_from_bytes_max - address.len - 3]u8 = @splat('n');
    try std.testing.expect(isEmailFrom(fits ++ " <" ++ address ++ ">"));
    try std.testing.expect(!isEmailFrom(fits ++ "n <" ++ address ++ ">"));
}

test "EMAIL_DAILY_CAP at or below the sends kept for login codes is refused, 0 included" {
    var env = try testEnv(&.{
        .{ "DATABASE_URL", "postgresql://localhost/wedding" },
        .{ "BASE_URL", "http://localhost:8080" },
        .{ "SECRET_KEY", secret_key_test },
        .{ "COOKIE_SECURE", "false" },
    });
    defer env.deinit();
    var problem: Problem = undefined;
    var text: [16]u8 = undefined;
    const reserve = limits.outbox_login_code_reserve;
    for ([_]u32{ 0, 1, reserve }) |cap| {
        try env.put("EMAIL_DAILY_CAP", try std.fmt.bufPrint(&text, "{d}", .{cap}));
        try std.testing.expectError(error.Invalid, parse(&env, &problem));
        try std.testing.expectEqualStrings("EMAIL_DAILY_CAP", problem.variable);
    }
    try env.put("EMAIL_DAILY_CAP", try std.fmt.bufPrint(&text, "{d}", .{reserve + 1}));
    try std.testing.expectEqual(reserve + 1, (try parse(&env, &problem)).email_daily_cap);
}
