//! The AWS account production runs in, as the deploy's commands and the operator's `prod` reach
//! it: what production is called there, none of it secret, and the `aws` CLI, run as a child
//! process. `wedding-release sync-env` reads Parameter Store with it on the server, and the
//! tunnel finds the server and reads its passwords with it on the operator's machine.
//!
//! Everything the child prints is outside the code, so it is read into a buffer of a fixed
//! size, parsed as untrusted JSON, and each value is checked before anything uses it. A child
//! that cannot start, hangs, ends on a signal, fails, prints nothing or prints too much gives one
//! line in `Failure`, naming the command and never a value: secret values come back on the
//! child's standard output, which is never printed, and never go in its arguments.

const std = @import("std");
const assert = std.debug.assert;
const limits = @import("core").limits;

/// What production is called in AWS. 7c checks each against what 7b created.
pub const production = struct {
    /// The owner's to confirm.
    pub const region = "us-east-1";
    /// The `Name` tag of the app server, which the tunnel opens its session through. Found by
    /// tag, not by instance id, so a rebuilt server needs no change here.
    pub const server_name = "wedding-server";
    /// The site's public origin, which `sync-env` writes as `BASE_URL`.
    pub const base_url = "https://wedding.jaredramirez.omg.lol";
    /// The database's name on RDS, and the RDS master user, which owns the schema, runs the
    /// migrations and makes the two login roles. The server and the operator commands log in as
    /// those, `wedding_app` and `wedding_query`, never as it.
    pub const database_name = "wedding";
    pub const owner_user = "wedding";
    pub const database_port = 5432;
    /// Parameter Store's names for production's settings. `secure` ones are `SecureString`s.
    pub const parameters = struct {
        pub const database_host: Wanted = .{ .name = "/wedding/prod/database-host" };
        /// The RDS master user's, which only `wedding-release migrate` reads.
        pub const owner_password: Wanted = .{
            .name = "/wedding/prod/owner-password",
            .secure = true,
        };
        /// `wedding_app`'s, which the server and the operator's changes log in with.
        pub const app_password: Wanted = .{
            .name = "/wedding/prod/app-password",
            .secure = true,
        };
        pub const query_password: Wanted = .{
            .name = "/wedding/prod/query-password",
            .secure = true,
        };
        pub const secret_key: Wanted = .{ .name = "/wedding/prod/secret-key", .secure = true };
        pub const resend_api_key: Wanted = .{
            .name = "/wedding/prod/resend-api-key",
            .secure = true,
        };
        pub const email_from: Wanted = .{ .name = "/wedding/prod/email-from" };
        pub const email_daily_cap: Wanted = .{ .name = "/wedding/prod/email-daily-cap" };
    };
};

/// An RDS endpoint's name, such as `wedding.abc123.us-east-1.rds.amazonaws.com`, as the
/// database host parameter must be: a comma in it would add parameters to the tunnel's session,
/// and a leading dot is, to OpenSSL's host check, any name under it. Each label is 1 to 63
/// lowercase letters, digits and hyphens, with no hyphen at either end.
pub fn isHostName(text: []const u8) bool {
    if (text.len == 0 or text.len > 253) return false;
    var labels = std.mem.splitScalar(u8, text, '.');
    while (labels.next()) |label| {
        if (label.len == 0 or label.len > 63) return false;
        if (label[0] == '-' or label[label.len - 1] == '-') return false;
        for (label) |c| {
            if (std.ascii.isLower(c) or std.ascii.isDigit(c) or c == '-') continue;
            return false;
        }
    }
    return true;
}

/// A parameter a command reads, and whether Parameter Store must hold it as a `SecureString`,
/// encrypted, which every secret is. A secret stored as a plain `String` is refused rather than
/// used, since anyone who may read the parameter's metadata could read it.
pub const Wanted = struct {
    name: []const u8,
    secure: bool = false,
};

/// How to start the CLI: `aws`, found on `PATH`, or a stub the tests name.
pub const Cli = struct {
    argv: []const []const u8 = &.{"aws"},
    /// How long one call may take. A test waits less for a child that never answers.
    seconds_max: u32 = limits.aws_call_seconds_max,
};

/// Why a call to the CLI, or what it answered, was refused: one line, with no value in it.
pub const Failure = struct {
    buffer: [limits.aws_failure_bytes_max]u8 = undefined,
    len: u16 = 0,

    pub fn message(failure: *const Failure) []const u8 {
        return failure.buffer[0..failure.len];
    }

    fn set(failure: *Failure, comptime format: []const u8, args: anytype) error{AwsFailed} {
        var w: std.Io.Writer = .fixed(&failure.buffer);
        w.print(format, args) catch |err| switch (err) {
            // Cut short, the line still names the command and says it failed.
            error.WriteFailed => {},
        };
        failure.len = @intCast(w.end);
        return error.AwsFailed;
    }
};

/// The memory one call takes: its output and error streams, or what its JSON parses into. The
/// caller hands each call a `scratch` allocator over these bytes, emptied, as `main` owns
/// every fixed-buffer allocator.
pub const Memory = struct {
    bytes: [limits.aws_memory_bytes_max]u8 = undefined,
};

/// Runs the CLI with `args` after its program, with no input and within
/// `cli.seconds_max`, and returns what it printed on standard output, which points
/// into `scratch`. `what` names the call in a failure, such as `ssm get-parameters`.
pub fn run(
    io: std.Io,
    cli: Cli,
    call: Call,
    scratch: std.mem.Allocator,
    failure: *Failure,
) error{AwsFailed}![]const u8 {
    var argv_buffer: [limits.aws_args_max][]const u8 = undefined;
    assert(cli.argv.len + call.args.len <= argv_buffer.len);
    @memcpy(argv_buffer[0..cli.argv.len], cli.argv);
    @memcpy(argv_buffer[cli.argv.len..][0..call.args.len], call.args);
    const result = runBounded(io, argv_buffer[0 .. cli.argv.len + call.args.len], scratch, .{
        .stdout_bytes_max = limits.aws_output_bytes_max,
        .stderr_bytes_max = limits.aws_error_bytes_max,
        .seconds_max = cli.seconds_max,
    }) catch |err| return switch (err) {
        error.FileNotFound => failure.set("the aws CLI is not on PATH; the dev shell has it, " ++
            "and on the server cloud-init installs it", .{}),
        error.Timeout => failure.set("aws {s}: no answer after {d} seconds", .{
            call.what,
            cli.seconds_max,
        }),
        error.StreamTooLong, error.OutOfMemory => failure.set("aws {s}: printed more than " ++
            "{d} bytes", .{ call.what, limits.aws_output_bytes_max }),
        else => failure.set("aws {s}: cannot run it: {t}", .{ call.what, err }),
    };
    switch (result.term) {
        .exited => |code| if (code == 0) {
            if (std.mem.trim(u8, result.stdout, " \r\n\t").len == 0) {
                return failure.set("aws {s}: exited 0 and printed nothing", .{call.what});
            }
            return result.stdout;
        } else {
            return failure.set("aws {s}: exited {d}: {f}", .{
                call.what,
                code,
                FirstLine{ .text = result.stderr },
            });
        },
        else => return failure.set("aws {s}: {f}", .{ call.what, Ended{ .term = result.term } }),
    }
}

/// How a child that did not exit ended, as `ended by SIGKILL`, or `ended by signal 40` for one
/// `std.posix.SIG` has no name for, as a real-time signal.
pub const Ended = struct {
    term: std.process.Child.Term,

    pub fn format(ended: Ended, w: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (ended.term) {
            .exited => |code| try w.print("exited {d}", .{code}),
            .signal, .stopped => |signal| {
                const number = @backingInt(signal);
                if (std.enums.tagName(std.posix.SIG, signal)) |name| {
                    try w.print("ended by SIG{s}", .{name});
                } else {
                    try w.print("ended by signal {d}", .{number});
                }
            },
            .unknown => |status| try w.print("ended with status {d}", .{status}),
        }
    }
};

/// What a child printed and how it ended.
pub const Ran = struct {
    term: std.process.Child.Term,
    stdout: []const u8,
    stderr: []const u8,
};

pub const Bounds = struct {
    stdout_bytes_max: usize,
    stderr_bytes_max: usize,
    seconds_max: u32,
    /// The child's environment; null is this process's. A test sets it.
    environ_map: ?*const std.process.Environ.Map = null,
};

/// Runs `argv` with no input, what it prints read into `scratch`, and returns once it has
/// exited. One deadline, `bounds.seconds_max` from the start, bounds the reads and the wait for
/// its exit together: at it, the child gets SIGKILL, which it cannot ignore, is reaped, and
/// this fails with `error.Timeout`. `std.process.run` bounds each read alone and then waits for
/// the exit with no bound, and `Child.kill` sends SIGTERM and then waits with no bound, so a
/// child that closes its output and ignores SIGTERM would hang the caller under either. It
/// waits with `waitpid`, which every POSIX system has, as `wedding` runs on a Mac too.
pub fn runBounded(
    io: std.Io,
    argv: []const []const u8,
    scratch: std.mem.Allocator,
    bounds: Bounds,
) !Ran {
    const deadline: std.Io.Clock.Timestamp = .fromNow(io, .{
        .raw = .fromSeconds(bounds.seconds_max),
        .clock = .awake,
    });
    var child = try std.process.spawn(io, .{
        .argv = argv,
        .environ_map = bounds.environ_map,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
    });
    const pid = child.id.?;
    var reaped = false;
    // Runs after the reader below has let go of the pipes.
    defer {
        if (!reaped) endChild(pid);
        child.stdout.?.close(io);
        child.stderr.?.close(io);
    }
    var streams_buffer: std.Io.File.MultiReader.Buffer(2) = undefined;
    var streams: std.Io.File.MultiReader = undefined;
    streams.init(scratch, io, streams_buffer.toStreams(), &.{ child.stdout.?, child.stderr.? });
    defer streams.deinit();
    const maxima = [_]usize{ bounds.stdout_bytes_max, bounds.stderr_bytes_max };
    while (streams.fill(64, .{ .deadline = deadline })) |_| {
        for (maxima, 0..) |max, index| {
            if (streams.reader(index).buffered().len > max) return error.StreamTooLong;
        }
    } else |err| switch (err) {
        error.EndOfStream => {},
        else => |e| return e,
    }
    try streams.checkAnyError();
    const term = try reapBy(io, pid, deadline) orelse return error.Timeout;
    reaped = true;
    const stdout = try streams.toOwnedSlice(0);
    const stderr = try streams.toOwnedSlice(1);
    return .{ .term = term, .stdout = stdout, .stderr = stderr };
}

/// How the child `pid` ended, reaped, once it ends before `deadline`, or null, with it still
/// running and not reaped, at the deadline.
pub fn reapBy(
    io: std.Io,
    pid: std.posix.pid_t,
    deadline: std.Io.Clock.Timestamp,
) std.Io.Cancelable!?std.process.Child.Term {
    while (true) {
        if (reap(pid, std.c.W.NOHANG)) |term| return term;
        const left = std.Io.Clock.Timestamp.now(io, .awake).durationTo(deadline);
        if (left.raw.toNanoseconds() <= 0) return null;
        try io.sleep(.fromMilliseconds(20), .awake);
    }
}

/// SIGKILL to `pid`, then the wait for it, which SIGKILL bounds: it ends even a child that is
/// stopped or ignores every other signal.
pub fn endChild(pid: std.posix.pid_t) void {
    _ = std.c.kill(pid, .KILL);
    _ = reap(pid, 0);
}

/// How the child `pid` ended, reaped, or null while it runs (with `W.NOHANG` in `flags`). A
/// child the kernel reaped itself, as it does when SIGCHLD is ignored, which `main` undoes but
/// a parent could hand down, is `.unknown`: it ended, and how is lost.
fn reap(pid: std.posix.pid_t, flags: u32) ?std.process.Child.Term {
    while (true) {
        var status: c_int = 0;
        const rc = std.c.waitpid(pid, &status, @intCast(flags));
        if (rc == pid) return termOf(@bitCast(status));
        if (rc == 0) return null;
        switch (std.posix.errno(rc)) {
            .INTR => continue,
            else => return .{ .unknown = 0 },
        }
    }
}

fn termOf(status: u32) std.process.Child.Term {
    const W = std.posix.W;
    if (W.IFEXITED(status)) return .{ .exited = W.EXITSTATUS(status) };
    if (W.IFSIGNALED(status)) return .{ .signal = W.TERMSIG(status) };
    if (W.IFSTOPPED(status)) return .{ .stopped = W.STOPSIG(status) };
    return .{ .unknown = status };
}

/// Puts SIGCHLD back to its default, so a child's exit status waits for `waitpid`. A parent
/// that ignored SIGCHLD hands that down across `exec`, and then the kernel reaps each child
/// itself and its status is lost. `wedding` and `wedding-release` call it first.
pub fn defaultChildSignal() void {
    const default: std.posix.Sigaction = .{
        .handler = .{ .handler = std.posix.SIG.DFL },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    std.posix.sigaction(.CHLD, &default, null);
}

/// One call: its arguments after the program, and its name for a failure.
pub const Call = struct {
    what: []const u8,
    args: []const []const u8,
};

/// The first line of what a child printed on standard error, cut to fit, with every byte that
/// is not printable ASCII written as `?`, so it cannot move a terminal or split a log line. The
/// CLI's errors name the call and the caller's ARN, and never a parameter's value.
pub const FirstLine = struct {
    text: []const u8,

    pub fn format(line: FirstLine, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const trimmed = std.mem.trim(u8, line.text, " \r\n\t");
        if (trimmed.len == 0) return w.writeAll("(it printed no error)");
        const end = std.mem.findScalar(u8, trimmed, '\n') orelse trimmed.len;
        const first = std.mem.trimEnd(u8, trimmed[0..end], "\r");
        for (first[0..@min(first.len, limits.aws_error_line_bytes_max)]) |c| {
            try w.writeByte(if (c >= ' ' and c <= '~') c else '?');
        }
    }
};

/// The arguments that read `names` from Parameter Store, decrypted, as JSON.
pub fn getParametersArgs(
    buffer: *[limits.aws_args_max][]const u8,
    names: []const Wanted,
) []const []const u8 {
    const lead = [_][]const u8{ "ssm", "get-parameters", "--region", production.region };
    const tail = [_][]const u8{ "--with-decryption", "--output", "json" };
    assert(lead.len + 1 + names.len + tail.len <= buffer.len);
    @memcpy(buffer[0..lead.len], &lead);
    buffer[lead.len] = "--names";
    for (names, buffer[lead.len + 1 ..][0..names.len]) |wanted, *arg| arg.* = wanted.name;
    const tail_start = lead.len + 1 + names.len;
    @memcpy(buffer[tail_start..][0..tail.len], &tail);
    return buffer[0 .. tail_start + tail.len];
}

/// Fills `values` with the value of each of `wanted`, in order, from what
/// `aws ssm get-parameters --output json` printed. Each value points into `scratch`'s memory. On
/// `error.AwsFailed`, `failure` names the parameter, or says the answer is not one.
pub fn parseParameters(
    text: []const u8,
    wanted: []const Wanted,
    values: [][]const u8,
    scratch: std.mem.Allocator,
    failure: *Failure,
) error{AwsFailed}!void {
    assert(wanted.len == values.len);
    const Answer = struct {
        Parameters: []const struct {
            Name: []const u8,
            Type: []const u8,
            Value: []const u8,
        },
        InvalidParameters: []const []const u8 = &.{},
    };
    const answer = std.json.parseFromSliceLeaky(Answer, scratch, text, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
        .max_value_len = limits.aws_output_bytes_max,
    }) catch |err| return failure.set("aws ssm get-parameters: the answer is not the JSON " ++
        "expected: {t}", .{err});
    for (wanted, values) |want, *value| {
        value.* = try findParameter(answer.Parameters, want, failure);
    }
}

fn findParameter(found: anytype, want: Wanted, failure: *Failure) error{AwsFailed}![]const u8 {
    var value: ?[]const u8 = null;
    for (found) |parameter| {
        if (!std.mem.eql(u8, parameter.Name, want.name)) continue;
        if (value != null) return failure.set("parameter {s}: answered twice", .{want.name});
        const secure = std.mem.eql(u8, parameter.Type, "SecureString");
        if (want.secure and !secure) {
            return failure.set("parameter {s}: must be a SecureString", .{want.name});
        }
        value = parameter.Value;
    }
    const text = value orelse return failure.set("parameter {s}: missing from Parameter " ++
        "Store, or this caller may not read it", .{want.name});
    if (text.len == 0) return failure.set("parameter {s}: empty", .{want.name});
    if (text.len > limits.aws_parameter_bytes_max) {
        return failure.set("parameter {s}: longer than {d} bytes", .{
            want.name,
            limits.aws_parameter_bytes_max,
        });
    }
    return text;
}

/// The arguments that list the ids of the running instances named `production.server_name`.
pub fn describeServerArgs() []const []const u8 {
    return &.{
        "ec2",
        "describe-instances",
        "--region",
        production.region,
        "--filters",
        "Name=tag:Name,Values=" ++ production.server_name,
        "Name=instance-state-name,Values=running",
        "--query",
        "Reservations[].Instances[].InstanceId",
        "--output",
        "json",
    };
}

/// The one running server's instance id, from what `describeServerArgs` printed. It points into
/// `scratch`'s memory. Refused when none runs, when more than one does, as while a rebuilt server
/// and the old one both run, and when an id is not one.
pub fn parseServerId(
    text: []const u8,
    scratch: std.mem.Allocator,
    failure: *Failure,
) error{AwsFailed}![]const u8 {
    const ids = std.json.parseFromSliceLeaky([]const []const u8, scratch, text, .{
        .allocate = .alloc_always,
        .max_value_len = limits.aws_output_bytes_max,
    }) catch |err| return failure.set("aws ec2 describe-instances: the answer is not the " ++
        "JSON expected: {t}", .{err});
    if (ids.len == 0) return failure.set("no running server is named {s} in {s}; is it " ++
        "stopped, or being rebuilt?", .{ production.server_name, production.region });
    if (ids.len > 1) return failure.set("{d} running servers are named {s}; the tunnel needs " ++
        "exactly one, so wait until a rebuild ends", .{ ids.len, production.server_name });
    if (!isInstanceId(ids[0])) {
        return failure.set("aws ec2 describe-instances: answered an id that is not one", .{});
    }
    return ids[0];
}

/// `i-` and 8 or 17 lowercase hex digits, as EC2 writes instance ids.
pub fn isInstanceId(text: []const u8) bool {
    if (!std.mem.startsWith(u8, text, "i-")) return false;
    const digits = text[2..];
    if (digits.len != 8 and digits.len != 17) return false;
    for (digits) |c| if (!std.ascii.isDigit(c) and !(c >= 'a' and c <= 'f')) return false;
    return true;
}

test "the CLI's error line is its first, printable and cut to fit" {
    var buffer: [limits.aws_error_line_bytes_max + 8]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buffer);
    try w.print("{f}", .{FirstLine{ .text = "\n\nAn error occurred (X)\x1b[2J\r\nsecond line" }});
    try std.testing.expectEqualStrings("An error occurred (X)?[2J", w.buffered());
    w = .fixed(&buffer);
    try w.print("{f}", .{FirstLine{ .text = " \n" }});
    try std.testing.expectEqualStrings("(it printed no error)", w.buffered());
}

test "a child ended by a signal std has no name for is named by its number" {
    var buffer: [64]u8 = undefined;
    const cases = [_]struct { term: std.process.Child.Term, said: []const u8 }{
        .{ .term = .{ .signal = .KILL }, .said = "ended by SIGKILL" },
        // A real-time signal, as SIGRTMIN + 6.
        .{ .term = .{ .signal = @fromBackingInt(40) }, .said = "ended by signal 40" },
        .{ .term = .{ .stopped = @fromBackingInt(64) }, .said = "ended by signal 64" },
        .{ .term = .{ .exited = 3 }, .said = "exited 3" },
    };
    for (cases) |case| {
        var w: std.Io.Writer = .fixed(&buffer);
        try w.print("{f}", .{Ended{ .term = case.term }});
        try std.testing.expectEqualStrings(case.said, w.buffered());
    }
}

test "a database host is a name of labels, with no dot or hyphen at a label's end" {
    const names = [_][]const u8{ "wedding.abc123.us-east-1.rds.amazonaws.com", "localhost", "a" };
    for (names) |name| try std.testing.expect(isHostName(name));
    const long_label: [64]u8 = @splat('a');
    const refused = [_][]const u8{
        "",
        ".rds.amazonaws.com",
        "wedding.rds.amazonaws.com.",
        "wedding..amazonaws.com",
        "-wedding.amazonaws.com",
        "wedding-.amazonaws.com",
        "wedding.amazonaws.com,x",
        "Wedding.amazonaws.com",
        &long_label,
    };
    for (refused) |name| try std.testing.expect(!isHostName(name));
}

test "get-parameters' arguments name every parameter and no value" {
    var buffer: [limits.aws_args_max][]const u8 = undefined;
    const wanted = [_]Wanted{ .{ .name = "/w/host" }, .{ .name = "/w/password", .secure = true } };
    const args = getParametersArgs(&buffer, &wanted);
    const expected = [_][]const u8{
        "ssm",
        "get-parameters",
        "--region",
        production.region,
        "--names",
        "/w/host",
        "/w/password",
        "--with-decryption",
        "--output",
        "json",
    };
    try std.testing.expectEqual(expected.len, args.len);
    for (expected, args) |want, arg| try std.testing.expectEqualStrings(want, arg);
}
