//! `wedding-stub`: stands in for `aws` and `systemctl` in the tests, by the name it is run as,
//! so no test reaches AWS or the machine's services. `zig build test-db` builds it and hands
//! its path to the tests, which link it into a temporary directory as `aws` and `systemctl`.
//! It is never installed and never in a release.
//!
//! Its state is the directory `WEDDING_STUB_DIR` names. Every call appends its arguments to
//! `calls.log` there, so a test reads what it was asked, and that no secret was in it.
//!
//! As `aws`:
//! - `ec2 describe-instances` prints `instances.json`; `ssm get-parameters` prints
//!   `parameters.json`.
//! - `aws-mode`, when present, changes that: `fail` prints an error and exits 254, `hang`
//!   never answers, `linger` closes its output and never exits, `ignore-term` does that and
//!   ignores SIGTERM, SIGINT and SIGHUP, so only SIGKILL ends it, `signal` ends on SIGKILL,
//!   `realtime` on signal 40, which has no name, `silent` prints nothing, `flood` prints 1 MiB.
//! - `ssm start-session` is the tunnel, two processes as the real CLI's is. The first, the
//!   CLI, ignores SIGINT, SIGQUIT and SIGTSTP, appends `cli <pid>` to `sessions.log`, runs the
//!   second and exits as it does; SIGTERM or SIGHUP ends it alone. The second, the plugin,
//!   appends `start <pid>`, listens on the `localPortNumber` it was given and forwards each
//!   connection to 127.0.0.1 on the port in `forward-port`, until SIGINT, SIGQUIT or SIGTSTP,
//!   when it appends `end <pid> SIG<name>` and exits 0; SIGTERM or SIGHUP ends it with no line.
//!   So a test sees a session ended only when its whole group was sent SIGINT. `session-mode`
//!   `die` has the plugin exit 1 at once; `deaf` has it never listen; `mute` has it accept
//!   each connection, hold it open and send nothing; `mute-stubborn` does that and ignores
//!   SIGINT, SIGQUIT and SIGTSTP too, so ending it takes SIGTERM. With a file
//!   `die-with-parent`, each half gets SIGKILL when its parent ends.
//! - Run as `ignore-sigchld <program> <args>...` or `block-sigalrm ...`, it runs the program
//!   in its place with SIGCHLD ignored or SIGALRM blocked, each of which `exec` hands down.
//!
//! As `systemctl restart <service>`: stops the server it started last, whose pid is in
//! `server.pid`, and starts `<root>/current/wedding-server` in `<root>/current`, with `root` read
//! from the file `root`, its output appended to `server.log`. It fails instead, exit 1, on the
//! restart whose number, counting from 1, is in `fail-restart`; `fail-mode` `realtime` makes
//! that failure signal 40, which has no name, and `escape` puts terminal escapes in its error.

const std = @import("std");

var state_dir: std.Io.Dir = undefined;
/// The path it was run by, which the CLI half runs the plugin half by.
var program: []const u8 = undefined;

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    program = args[0];
    const launcher = std.fs.path.basename(args[0]);
    if (std.mem.eql(u8, launcher, "ignore-sigchld") or std.mem.eql(u8, launcher, "block-sigalrm")) {
        return launch(init.io, launcher, args[1..]);
    }
    // Without the variable, the directory it was run from, as a test links it there.
    const dir_path = init.environ_map.get("WEDDING_STUB_DIR") orelse
        std.fs.path.dirname(args[0]) orelse ".";
    state_dir = try std.Io.Dir.cwd().openDir(io, dir_path, .{});
    if (args.len >= 2 and std.mem.eql(u8, args[1], plugin_flag)) return plugin(io, args[2..]);
    try logCall(io, args);
    const name = std.fs.path.basename(args[0]);
    const rest = args[1..];
    if (std.mem.eql(u8, name, "systemctl")) return systemctl(io, rest);
    if (std.mem.eql(u8, name, "aws")) return awsCli(io, rest);
    std.log.err("run as aws or systemctl, not {s}", .{name});
    std.process.exit(2);
}

/// Runs `argv` in its place with SIGCHLD ignored, or SIGALRM blocked, each of which `exec`
/// hands down, as a parent that did so would start `wedding` or `wedding-release`.
fn launch(io: std.Io, launcher: []const u8, argv: []const [:0]const u8) !void {
    if (std.mem.eql(u8, launcher, "ignore-sigchld")) {
        const ignore: std.posix.Sigaction = .{
            .handler = .{ .handler = std.posix.SIG.IGN },
            .mask = std.posix.sigemptyset(),
            .flags = 0,
        };
        std.posix.sigaction(.CHLD, &ignore, null);
    } else {
        var alarm_only = std.posix.sigemptyset();
        std.posix.sigaddset(&alarm_only, .ALRM);
        std.posix.sigprocmask(std.posix.SIG.BLOCK, &alarm_only, null);
    }
    var argv_buffer: [32][]const u8 = undefined;
    for (argv, argv_buffer[0..argv.len]) |arg, *slot| slot.* = arg;
    return std.process.replace(io, .{ .argv = argv_buffer[0..argv.len] });
}

fn logCall(io: std.Io, args: []const [:0]const u8) !void {
    var line_buffer: [4096]u8 = undefined;
    var w: std.Io.Writer = .fixed(&line_buffer);
    try w.writeAll(std.fs.path.basename(args[0]));
    for (args[1..]) |arg| try w.print(" {s}", .{arg});
    try w.writeByte('\n');
    try append(io, "calls.log", w.buffered());
}

fn append(io: std.Io, name: []const u8, bytes: []const u8) !void {
    const file = try state_dir.createFile(io, name, .{ .truncate = false });
    defer file.close(io);
    const end = (try file.stat(io)).size;
    try file.writePositionalAll(io, bytes, end);
}

/// The file's contents, trimmed, or null when there is none.
fn read(io: std.Io, name: []const u8, buffer: []u8) ?[]const u8 {
    const text = state_dir.readFile(io, name, buffer) catch return null;
    return std.mem.trim(u8, text, " \r\n");
}

fn awsCli(io: std.Io, args: []const [:0]const u8) !void {
    if (args.len >= 2 and std.mem.eql(u8, args[1], "start-session")) return cli(io, args);
    var mode_buffer: [64]u8 = undefined;
    const mode = read(io, "aws-mode", &mode_buffer) orelse "";
    if (std.mem.eql(u8, mode, "fail")) {
        try writeAll(2, "\nAn error occurred (AccessDeniedException) when calling the " ++
            "GetParameters operation: User is not authorized\nsecond line\n");
        std.process.exit(254);
    }
    if (std.mem.eql(u8, mode, "hang")) {
        // So a test that kills its caller can end it too.
        var pid_buffer: [16]u8 = undefined;
        const pid = try std.fmt.bufPrint(&pid_buffer, "{d}", .{std.c.getpid()});
        try state_dir.writeFile(io, .{ .sub_path = "hang.pid", .data = pid });
        while (true) try io.sleep(.fromSeconds(60), .awake);
    }
    if (std.mem.eql(u8, mode, "linger") or std.mem.eql(u8, mode, "ignore-term")) {
        if (std.mem.eql(u8, mode, "ignore-term")) {
            const ignore: std.posix.Sigaction = .{
                .handler = .{ .handler = std.posix.SIG.IGN },
                .mask = std.posix.sigemptyset(),
                .flags = 0,
            };
            for ([_]std.posix.SIG{ .TERM, .INT, .HUP }) |s| std.posix.sigaction(s, &ignore, null);
            var pid_buffer: [16]u8 = undefined;
            const pid = try std.fmt.bufPrint(&pid_buffer, "{d}", .{std.c.getpid()});
            try state_dir.writeFile(io, .{ .sub_path = "hang.pid", .data = pid });
        }
        _ = std.c.close(1);
        _ = std.c.close(2);
        while (true) try io.sleep(.fromSeconds(60), .awake);
    }
    if (std.mem.eql(u8, mode, "signal")) _ = std.c.raise(.KILL);
    if (std.mem.eql(u8, mode, "realtime")) _ = std.c.raise(@fromBackingInt(40));
    if (std.mem.eql(u8, mode, "silent")) return;
    if (std.mem.eql(u8, mode, "flood")) {
        const block: [4096]u8 = @splat('[');
        for (0..256) |_| try writeAll(1, &block);
        return;
    }
    const answer = if (args.len >= 1 and std.mem.eql(u8, args[0], "ec2"))
        "instances.json"
    else
        "parameters.json";
    var buffer: [256 * 1024]u8 = undefined;
    const text = state_dir.readFile(io, answer, &buffer) catch |err| {
        std.log.err("no {s} in WEDDING_STUB_DIR: {t}", .{ answer, err });
        std.process.exit(2);
    };
    try writeAll(1, text);
}

fn writeAll(fd: std.posix.fd_t, bytes: []const u8) !void {
    var rest = bytes;
    while (rest.len > 0) {
        const rc = std.c.write(fd, rest.ptr, rest.len);
        if (rc <= 0) return error.WriteFailed;
        rest = rest[@intCast(rc)..];
    }
}

/// The argument that runs the stub as the plugin, which the CLI half passes its own copy.
const plugin_flag = "--stub-plugin";

/// The CLI half of `ssm start-session`, as awscli's `sessionmanager.py` is: it ignores the
/// signals a terminal sends, runs the plugin as its child, and exits as it did.
fn cli(io: std.Io, args: []const [:0]const u8) !void {
    dieWithParent(io);
    const ignore: std.posix.Sigaction = .{
        .handler = .{ .handler = std.posix.SIG.IGN },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    const terminal = [_]std.posix.SIG{ .INT, .QUIT, .TSTP };
    for (terminal) |signal| std.posix.sigaction(signal, &ignore, null);
    var argv_buffer: [32][]const u8 = undefined;
    argv_buffer[0] = program;
    argv_buffer[1] = plugin_flag;
    @memcpy(argv_buffer[2..][0..args.len], args);
    var child = try std.process.spawn(io, .{ .argv = argv_buffer[0 .. args.len + 2] });
    var line_buffer: [64]u8 = undefined;
    try append(io, "sessions.log", try std.fmt.bufPrint(&line_buffer, "cli {d}\n", .{
        std.c.getpid(),
    }));
    switch (try child.wait(io)) {
        .exited => |code| std.process.exit(code),
        else => std.process.exit(1),
    }
}

/// With the file `die-with-parent` in the state directory, has the kernel end this half of
/// the session with SIGKILL when its parent does, so a test that runs a command in its own
/// process, and dies with it, leaves no session holding the test runner's output.
fn dieWithParent(io: std.Io) void {
    state_dir.access(io, "die-with-parent", .{}) catch return;
    const signal: usize = @intCast(@backingInt(std.posix.SIG.KILL));
    _ = std.os.linux.prctl(@backingInt(std.os.linux.PR.SET_PDEATHSIG), signal, 0, 0, 0);
    // The parent died before the request above took hold.
    if (std.c.getppid() == 1) std.process.exit(1);
}

/// The file `sessions.log`, kept open for the signal handler, which may only write to it.
var sessions_fd: std.posix.fd_t = -1;

/// The plugin half, which holds the port.
fn plugin(io: std.Io, args: []const [:0]const u8) !void {
    dieWithParent(io);
    const local_port = localPort(args) orelse {
        std.log.err("start-session needs --parameters with localPortNumber", .{});
        std.process.exit(2);
    };
    const sessions = try state_dir.createFile(io, "sessions.log", .{ .truncate = false });
    sessions_fd = sessions.handle;
    var line_buffer: [64]u8 = undefined;
    const pid = std.c.getpid();
    try appendFd(sessions_fd, try std.fmt.bufPrint(&line_buffer, "start {d}\n", .{pid}));
    const action: std.posix.Sigaction = .{
        .handler = .{ .handler = onSignal },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    // As the plugin takes its control signals; SIGTERM and SIGHUP end it with no line.
    const terminal = [_]std.posix.SIG{ .INT, .QUIT, .TSTP };
    for (terminal) |signal| std.posix.sigaction(signal, &action, null);
    var mode_buffer: [64]u8 = undefined;
    const mode = read(io, "session-mode", &mode_buffer) orelse "";
    if (std.mem.eql(u8, mode, "die")) std.process.exit(1);
    if (std.mem.eql(u8, mode, "deaf")) while (true) try io.sleep(.fromSeconds(60), .awake);
    const stubborn = std.mem.eql(u8, mode, "mute-stubborn");
    if (stubborn) {
        // Only SIGTERM or SIGHUP ends it, after `wedding`'s SIGINT has waited its while.
        const ignore: std.posix.Sigaction = .{
            .handler = .{ .handler = std.posix.SIG.IGN },
            .mask = std.posix.sigemptyset(),
            .flags = 0,
        };
        for (terminal) |signal| std.posix.sigaction(signal, &ignore, null);
    }
    var port_buffer: [16]u8 = undefined;
    const forward_text = read(io, "forward-port", &port_buffer) orelse return error.NoForwardPort;
    const forward_port = try std.fmt.parseInt(u16, forward_text, 10);
    const address = try std.Io.net.IpAddress.parse("127.0.0.1", local_port);
    var listener = try address.listen(io, .{ .reuse_address = true });
    const mute = stubborn or std.mem.eql(u8, mode, "mute");
    while (true) {
        const client = try listener.accept(io);
        // Held open and never answered, as a far end that accepts and says nothing.
        if (mute) continue;
        const thread = try std.Thread.spawn(.{}, forward, .{ io, client, forward_port });
        thread.detach();
    }
}

fn appendFd(fd: std.posix.fd_t, bytes: []const u8) !void {
    _ = std.c.lseek(fd, 0, std.c.SEEK.END);
    try writeAll(fd, bytes);
}

fn onSignal(signal: std.posix.SIG) callconv(.c) void {
    var line_buffer: [64]u8 = undefined;
    // Formatting into a stack buffer and `write` are all a signal handler may do here.
    const fields = .{ std.c.getpid(), signal };
    const line = std.fmt.bufPrint(&line_buffer, "end {d} SIG{t}\n", fields) catch "end\n";
    // The test sees no end line for this session, and fails.
    appendFd(sessions_fd, line) catch std.c._exit(1);
    std.c._exit(0);
}

/// The `localPortNumber` in `--parameters host=...,portNumber=...,localPortNumber=<port>`.
fn localPort(args: []const [:0]const u8) ?u16 {
    for (args, 0..) |arg, index| {
        if (!std.mem.eql(u8, arg, "--parameters") or index + 1 == args.len) continue;
        var fields = std.mem.splitScalar(u8, args[index + 1], ',');
        while (fields.next()) |field| {
            const prefix = "localPortNumber=";
            if (!std.mem.startsWith(u8, field, prefix)) continue;
            return std.fmt.parseInt(u16, field[prefix.len..], 10) catch null;
        }
    }
    return null;
}

/// Copies bytes both ways between `client` and 127.0.0.1:`port` until either end closes.
fn forward(io: std.Io, client: std.Io.net.Stream, port: u16) void {
    defer client.close(io);
    const address = std.Io.net.IpAddress.parse("127.0.0.1", port) catch return;
    const upstream = address.connect(io, .{ .mode = .stream }) catch return;
    defer upstream.close(io);
    var fds = [2]std.c.pollfd{
        .{ .fd = client.socket.handle, .events = std.c.POLL.IN, .revents = 0 },
        .{ .fd = upstream.socket.handle, .events = std.c.POLL.IN, .revents = 0 },
    };
    var buffer: [16 * 1024]u8 = undefined;
    while (true) {
        if (std.c.poll(&fds, fds.len, -1) < 0) return;
        for (fds, 0..) |fd, index| {
            if (fd.revents == 0) continue;
            const got = std.c.read(fd.fd, &buffer, buffer.len);
            if (got <= 0) return;
            writeAll(fds[1 - index].fd, buffer[0..@intCast(got)]) catch return;
        }
    }
}

fn systemctl(io: std.Io, args: []const [:0]const u8) !void {
    if (args.len != 2 or !std.mem.eql(u8, args[0], "restart")) {
        std.log.err("only restart <service>", .{});
        std.process.exit(2);
    }
    var count_buffer: [16]u8 = undefined;
    const count = if (read(io, "restarts", &count_buffer)) |text|
        try std.fmt.parseInt(u32, text, 10) + 1
    else
        1;
    try state_dir.writeFile(io, .{
        .sub_path = "restarts",
        .data = try std.fmt.bufPrint(&count_buffer, "{d}", .{count}),
    });
    stopServer(io);
    var fail_buffer: [16]u8 = undefined;
    if (read(io, "fail-restart", &fail_buffer)) |text| {
        if (try std.fmt.parseInt(u32, text, 10) == count) {
            var mode_buffer: [16]u8 = undefined;
            const mode = read(io, "fail-mode", &mode_buffer) orelse "";
            if (std.mem.eql(u8, mode, "realtime")) _ = std.c.raise(@fromBackingInt(40));
            if (std.mem.eql(u8, mode, "escape")) {
                try writeAll(2, "Job failed \x1b[2J\x1b]0;owned\x07 \x01\x02 tail\n");
                std.process.exit(1);
            }
            try writeAll(2, "Job for " ++ "wedding-server.service failed.\n");
            std.process.exit(1);
        }
    }
    var root_buffer: [1024]u8 = undefined;
    const root = read(io, "root", &root_buffer) orelse return error.NoRoot;
    var cwd_buffer: [1100]u8 = undefined;
    const cwd = try std.fmt.bufPrint(&cwd_buffer, "{s}/current", .{root});
    const log = try state_dir.createFile(io, "server.log", .{ .truncate = false });
    defer log.close(io);
    _ = std.c.lseek(log.handle, 0, std.c.SEEK.END);
    const child = try std.process.spawn(io, .{
        .argv = &.{"./wedding-server"},
        .cwd = .{ .path = cwd },
        .stdin = .ignore,
        .stdout = .{ .file = log },
        .stderr = .{ .file = log },
        .pgid = 0,
    });
    var pid_buffer: [16]u8 = undefined;
    try state_dir.writeFile(io, .{
        .sub_path = "server.pid",
        .data = try std.fmt.bufPrint(&pid_buffer, "{d}", .{child.id.?}),
    });
}

/// Sends SIGTERM to the server the last restart started and waits, up to 35 seconds, for it
/// to be gone, as systemd does before its `TimeoutStopSec`.
fn stopServer(io: std.Io) void {
    var pid_buffer: [16]u8 = undefined;
    const text = read(io, "server.pid", &pid_buffer) orelse return;
    const pid = std.fmt.parseInt(std.posix.pid_t, text, 10) catch return;
    _ = std.c.kill(pid, .TERM);
    for (0..350) |_| {
        if (!isRunning(pid)) return;
        io.sleep(.fromMilliseconds(100), .awake) catch return;
    }
    _ = std.c.kill(pid, .KILL);
}

/// Whether `pid` runs and is not a zombie, which an orphan is until something reaps it.
fn isRunning(pid: std.posix.pid_t) bool {
    if (std.c.kill(pid, @fromBackingInt(@intCast(0))) != 0) return false;
    var path_buffer: [64]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buffer, "/proc/{d}/stat\x00", .{pid}) catch return true;
    const fd = std.c.open(@ptrCast(path.ptr), .{}, @as(std.c.mode_t, 0));
    if (fd < 0) return true;
    var stat_buffer: [512]u8 = undefined;
    defer _ = std.c.close(fd);
    const got = std.c.read(fd, &stat_buffer, stat_buffer.len);
    if (got <= 0) return true;
    const stat = stat_buffer[0..@intCast(got)];
    const close_paren = std.mem.findScalarLast(u8, stat, ')') orelse return true;
    return !(close_paren + 2 < stat.len and stat[close_paren + 2] == 'Z');
}
