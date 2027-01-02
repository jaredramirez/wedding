//! Serves the files under `static/`. Each request opens its file and streams it to the client
//! in chunks of `static_chunk_bytes_max`, so no request holds a whole file and an edited file
//! is served without a restart. URLs carry `?v=<build id>`, so a release build's files are
//! cached for a year. A `dev` build's files are not cached, because its URLs never change.

const std = @import("std");
const assert = std.debug.assert;
const httpz = @import("httpz");
const limits = @import("core").limits;
const App = @import("app.zig").App;

const log = std.log.scoped(.static);

pub const url_prefix = "/static/";
/// The header's name as this file sets it, which `App`'s `noStore` looks for: http.zig matches
/// header names case by case.
pub const cache_control_header = "cache-control";
const cache_control_release = "public, max-age=31536000, immutable";
const cache_control_dev = "no-cache";

/// The turns of a loop over the segments of a path `relativePath` accepts, for any
/// `static_path_bytes_max`. A path of n bytes holds at most (n + 1) / 2 segments that are not
/// empty, one byte and a slash each but the last; the loop's one more turn finds either the
/// end or an empty segment, which `relativePath` refuses.
const path_segments_max = (limits.static_path_bytes_max + 1) / 2 + 1;

/// `GET /static/*`. A visitor controls the path, so nothing here asserts on it, and every
/// path that does not name a regular file inside `static/` gets the same 404. No error is
/// returned, because http.zig's default handler would log the raw path.
pub fn serve(app: *App, req: *httpz.Request, res: *httpz.Response) !void {
    const path = relativePath(req.url.path) orelse return notFound(res);
    const content_type = httpz.ContentType.forExtension(std.Io.Dir.path.extension(path));
    if (content_type == .UNKNOWN) return notFound(res);

    const file = openInside(app.io, app.static_dir, path) catch |err| {
        log.err("open failed: {t}", .{err});
        return internalError(res);
    } orelse return notFound(res);
    defer file.close(app.io);

    res.content_type = content_type;
    stream(app.io, file, res, cacheControl(app.build_id));
}

/// A `dev` build's URLs stay `?v=dev` across edits, so a browser must check every file again.
/// Any other build id changes with each deploy, so its files can be cached for a year.
fn cacheControl(build_id: []const u8) []const u8 {
    return if (std.mem.eql(u8, build_id, "dev")) cache_control_dev else cache_control_release;
}

/// The path below `static/` that `url_path` names, or null when it names nothing that can be
/// served: an empty or overlong path, a byte outside `A-Z a-z 0-9 . _ - /`, or a segment that
/// is empty or starts with a dot. That refuses `..`, encoded characters, absolute paths,
/// trailing slashes and hidden files.
fn relativePath(url_path: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, url_path, url_prefix)) return null;
    const path = url_path[url_prefix.len..];
    if (path.len == 0 or path.len > limits.static_path_bytes_max) return null;
    for (path) |c| {
        const allowed = std.ascii.isAlphanumeric(c) or c == '.' or c == '_' or c == '-' or c == '/';
        if (!allowed) return null;
    }
    var segments = std.mem.splitScalar(u8, path, '/');
    for (0..path_segments_max) |_| {
        const segment = segments.next() orelse break;
        if (segment.len == 0 or segment[0] == '.') return null;
    } else unreachable; // A path of `static_path_bytes_max` bytes has at most this many.
    return path;
}

/// Opens the regular file at `path` below `root`, following no symbolic link on the way, or
/// returns null when there is none. Other errors, such as running out of file handles, are
/// returned.
fn openInside(io: std.Io, root: std.Io.Dir, path: []const u8) !?std.Io.File {
    var dir = root;
    var dir_owned = false;
    defer if (dir_owned) dir.close(io);
    var segments = std.mem.splitScalar(u8, path, '/');
    var name = segments.first();
    for (0..path_segments_max) |_| {
        const next = segments.next() orelse break;
        const child = dir.openDir(io, name, .{ .follow_symlinks = false }) catch |err| {
            return if (isMissing(err)) null else err;
        };
        if (dir_owned) dir.close(io);
        dir = child;
        dir_owned = true;
        name = next;
    } else unreachable; // `relativePath` allows at most this many segments.

    const stat = dir.statFile(io, name, .{ .follow_symlinks = false }) catch |err| {
        return if (isMissing(err)) null else err;
    };
    if (stat.kind != .file) return null;
    const options: std.Io.Dir.OpenFileOptions = .{
        .follow_symlinks = false,
        .allow_directory = false,
    };
    return dir.openFile(io, name, options) catch |err| {
        return if (isMissing(err)) null else err;
    };
}

/// Errors that mean the path names no regular file we may serve.
fn isMissing(err: anyerror) bool {
    return switch (err) {
        error.FileNotFound,
        error.NotDir,
        error.IsDir,
        error.SymLinkLoop,
        error.AccessDenied,
        error.PermissionDenied,
        error.NameTooLong,
        error.BadPathName,
        => true,
        else => false,
    };
}

/// Sends `file` in chunks. Before the first chunk a failure is still a 500. After it the
/// status is sent, so the connection is closed without the final chunk, and the client sees
/// a cut-off body instead of a complete one. `cache_control` is set only once the first read
/// succeeds, so no error response can be cached.
fn stream(io: std.Io, file: std.Io.File, res: *httpz.Response, cache_control: []const u8) void {
    const stat = file.stat(io) catch |err| {
        log.err("stat failed: {t}", .{err});
        return internalError(res);
    };
    // A HEAD sends no body, so it reads none: its length comes from the file's metadata.
    if (res.head) return headOnly(res, stat.size, cache_control);
    var chunk: [limits.static_chunk_bytes_max]u8 = undefined;
    var offset: u64 = 0;
    // A file that grows while it is sent is cut at the size it had when opened, plus a chunk.
    const reads_max = stat.size / chunk.len + 2;
    for (0..reads_max) |_| {
        const read_len = file.readPositionalAll(io, &chunk, offset) catch |err| {
            log.warn("read failed after {d} bytes: {t}", .{ offset, err });
            return if (offset == 0) internalError(res) else abort(res);
        };
        // The headers go out with the first chunk, or after the handler for an empty file.
        if (offset == 0) res.header(cache_control_header, cache_control);
        if (read_len == 0) return;
        res.chunk(chunk[0..read_len]) catch |err| {
            log.warn("send failed after {d} bytes: {t}", .{ offset, err });
            return abort(res);
        };
        offset += read_len;
        if (read_len < chunk.len) return;
    }
}

/// The text of a HEAD response's Content-Length: the one file-level `var` implementing.md allows
/// outside tests. `headOnly` writes it before every read. It must outlive the handler, since
/// `res.header` keeps the slice, and it does: `handleRequest` (httpz.zig:527) runs the handler
/// and then `res.write()` (httpz.zig:585) on the same thread, and `write` calls `prepareHeader`
/// (response.zig:213), which copies every header value, before the thread takes another request.
/// `headerOpts` with `dupe_value` would copy it into `res.arena` instead, which is not for our
/// data.
threadlocal var content_length_text: [20]u8 = undefined;

fn headOnly(res: *httpz.Response, size: u64, cache_control: []const u8) void {
    // A u64 has at most 20 digits.
    const length = std.fmt.bufPrint(&content_length_text, "{d}", .{size}) catch unreachable;
    // http.zig writes no Content-Length of its own when the headers hold one.
    res.header("Content-Length", length);
    res.header(cache_control_header, cache_control);
}

fn abort(res: *httpz.Response) void {
    // `written` stops http.zig sending the final chunk, and `close` drops the connection.
    res.written = true;
    res.conn.handover = .close;
}

fn notFound(res: *httpz.Response) void {
    res.status = 404;
    res.content_type = .TEXT;
    res.body = "Not found\n";
}

fn internalError(res: *httpz.Response) void {
    res.status = 500;
    res.content_type = .TEXT;
    res.body = "Internal server error\n";
}

test "relativePath accepts plain paths and refuses everything else" {
    try std.testing.expectEqualStrings("css/site.css", relativePath("/static/css/site.css").?);
    try std.testing.expectEqualStrings(
        "vendor/htmx-4.0.2.min.js",
        relativePath("/static/vendor/htmx-4.0.2.min.js").?,
    );
    const refused = [_][]const u8{
        "/static",              "/static/",              "/staticsite.css",
        "/static/../build.zig", "/static/css/../x.css",  "/static/%2e%2e/build.zig",
        "/static//etc/passwd",  "/static/css//site.css", "/static/css/",
        "/static/.hidden.css",  "/static/./site.css",    "/static/a\\b.css",
        "/static/a b.css",      "/static/a\x00.css",     "/other/site.css",
    };
    for (refused) |url_path| try std.testing.expectEqual(null, relativePath(url_path));
}

test "relativePath takes static_path_bytes_max bytes and refuses one more" {
    var url: [url_prefix.len + limits.static_path_bytes_max + 1]u8 = undefined;
    @memset(&url, 'x');
    @memcpy(url[0..url_prefix.len], url_prefix);
    const longest = url[0 .. url_prefix.len + limits.static_path_bytes_max];
    try std.testing.expectEqual(limits.static_path_bytes_max, relativePath(longest).?.len);
    try std.testing.expectEqual(null, relativePath(&url));
}

test "the path of the most segments that fits is accepted and opened, segment by segment" {
    // `x/x/.../x`, one byte and a slash each but the last, at the longest odd length that fits.
    const len = limits.static_path_bytes_max - 1 + limits.static_path_bytes_max % 2;
    var url: [url_prefix.len + len]u8 = undefined;
    @memcpy(url[0..url_prefix.len], url_prefix);
    for (url[url_prefix.len..], 0..) |*c, index| c.* = if (index % 2 == 0) 'x' else '/';
    const path = relativePath(&url).?;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing_io, std.Io.Dir.path.dirname(path).?);
    try tmp.dir.writeFile(testing_io, .{ .sub_path = path, .data = "deep" });
    const file = (try openInside(testing_io, tmp.dir, path)).?;
    file.close(testing_io);
}

const testing_io = std.testing.io;

/// A temporary directory holding `static/`, so tests can place files outside it too.
const TestSite = struct {
    tmp: std.testing.TmpDir,
    static_dir: std.Io.Dir,
    config: @import("config").Config,
    app: App,

    fn init(site: *TestSite) !void {
        site.tmp = std.testing.tmpDir(.{});
        try site.tmp.dir.createDirPath(testing_io, "static");
        site.static_dir = try site.tmp.dir.openDir(testing_io, "static", .{});
        site.config = .{
            .database_url = "postgresql://localhost/wedding",
            .database_ca_file = null,
            .base_url = "http://localhost:8080",
            .secret_key_hex = "00",
            .listen_port = 8080,
            .mailer = .log,
            .resend_api_key = null,
            .email_from = null,
            .email_daily_cap = 100,
            .cookie_secure = false,
        };
        site.app = .{
            .config = &site.config,
            .io = testing_io,
            .static_dir = site.static_dir,
            .build_id = "dev",
            // Static files never reach the database, a key or the scratch.
            .pool = undefined,
            .secret_key = undefined,
            .scratches = undefined,
        };
    }

    fn deinit(site: *TestSite) void {
        site.static_dir.close(testing_io);
        site.tmp.cleanup();
    }

    const File = struct {
        /// From the temporary directory, such as `static/site.css`.
        path: []const u8,
        data: []const u8,
    };

    fn write(site: *TestSite, file: File) !void {
        const path = file.path;
        if (std.Io.Dir.path.dirname(path)) |parent| {
            try site.tmp.dir.createDirPath(testing_io, parent);
        }
        try site.tmp.dir.writeFile(testing_io, .{ .sub_path = path, .data = file.data });
    }

    /// Requests `url` through `httpz.testing` and checks that nothing was buffered.
    fn get(site: *TestSite, ht: *httpz.testing.Testing, url: []const u8) !void {
        ht.url(url);
        try serve(&site.app, ht.req, ht.res);
        try std.testing.expectEqual(0, ht.res.buffer.writer.end);
    }
};

/// Fills `buffer` with bytes that differ from chunk to chunk, so a dropped or repeated
/// chunk changes the body.
fn fillPattern(buffer: []u8) void {
    for (buffer, 0..) |*byte, i| byte.* = @truncate(i *% 31 +% i / limits.static_chunk_bytes_max);
}

test "a file of several chunks arrives byte for byte in chunks, with the cache header" {
    var site: TestSite = undefined;
    try site.init();
    defer site.deinit();
    const chunk_len = limits.static_chunk_bytes_max;
    var body: [4 * chunk_len + 3]u8 = undefined;
    fillPattern(&body);
    try site.write(.{ .path = "static/vendor/lib.min.js", .data = &body });

    var ht = httpz.testing.init(.{});
    defer ht.deinit();
    try site.get(&ht, "/static/vendor/lib.min.js");
    try ht.expectStatus(200);
    try ht.expectBody(&body);
    try ht.expectHeader("Transfer-Encoding", "chunked");
    try ht.expectHeader("Content-Type", "text/javascript; charset=UTF-8");
    try ht.expectHeader("cache-control", cache_control_dev);
}

test "files of one chunk, one chunk and a byte, and nothing arrive whole" {
    var site: TestSite = undefined;
    try site.init();
    defer site.deinit();
    var body: [limits.static_chunk_bytes_max + 1]u8 = undefined;
    fillPattern(&body);
    const cases = [_][]const u8{ body[0..limits.static_chunk_bytes_max], &body, "" };
    for (cases) |case| {
        try site.write(.{ .path = "static/a.css", .data = case });
        var ht = httpz.testing.init(.{});
        defer ht.deinit();
        try site.get(&ht, "/static/a.css");
        try ht.expectStatus(200);
        try ht.expectBody(case);
    }
}

test "a file changed on disk is served with its new contents" {
    var site: TestSite = undefined;
    try site.init();
    defer site.deinit();
    for ([_][]const u8{ "body{color:red}", "body{color:blue}" }) |contents| {
        try site.write(.{ .path = "static/site.css", .data = contents });
        var ht = httpz.testing.init(.{});
        defer ht.deinit();
        try site.get(&ht, "/static/site.css");
        try ht.expectBody(contents);
    }
}

test "every path that is not a regular file inside static/ gets the same 404" {
    var site: TestSite = undefined;
    try site.init();
    defer site.deinit();
    try site.write(.{ .path = "secret.css", .data = "outside" });
    try site.write(.{ .path = "static/css/site.css", .data = "inside" });
    try site.write(.{ .path = "static/notes.md", .data = "no content type" });
    try site.write(.{ .path = "static/.hidden.css", .data = "hidden" });
    try site.static_dir.symLink(testing_io, "../secret.css", "link.css", .{});
    try site.static_dir.symLink(testing_io, "..", "up", .{ .is_directory = true });

    const refused = [_][]const u8{
        "/static",              "/static/",              "/static/../secret.css",
        "/static/%2e%2e/x.css", "/static//secret.css",   "/static/css",
        "/static/missing.css",  "/static/notes.md",      "/static/.hidden.css",
        "/static/link.css",     "/static/up/secret.css", "/static/up/static/css/site.css",
    };
    for (refused) |url| {
        var ht = httpz.testing.init(.{});
        defer ht.deinit();
        try site.get(&ht, url);
        try ht.expectStatus(404);
        try ht.expectBody("Not found\n");
    }
}

test "a dev build's files are not cached, and any other build's are cached for a year" {
    var site: TestSite = undefined;
    try site.init();
    defer site.deinit();
    try site.write(.{ .path = "static/site.css", .data = "body{}" });
    const cases = [_]struct { build_id: []const u8, cache_control: []const u8 }{
        .{ .build_id = "dev", .cache_control = "no-cache" },
        .{ .build_id = "abc123", .cache_control = "public, max-age=31536000, immutable" },
        .{ .build_id = "devx", .cache_control = "public, max-age=31536000, immutable" },
    };
    for (cases) |case| {
        site.app.build_id = case.build_id;
        var ht = httpz.testing.init(.{});
        defer ht.deinit();
        try site.get(&ht, "/static/site.css");
        try ht.expectStatus(200);
        try ht.expectHeader("cache-control", case.cache_control);
    }
}

test "a file that fails its first read answers 500 with no cache header" {
    var site: TestSite = undefined;
    try site.init();
    defer site.deinit();
    try site.write(.{ .path = "static/site.css", .data = "body{}" });
    // A file opened only for writing is a real file whose reads fail.
    const file = try site.static_dir.openFile(testing_io, "site.css", .{ .mode = .write_only });
    defer file.close(testing_io);

    var ht = httpz.testing.init(.{});
    defer ht.deinit();
    quietWarnings();
    defer std.testing.log_level = .warn;
    stream(testing_io, file, ht.res, cache_control_release);
    try ht.expectStatus(500);
    try ht.expectHeader("cache-control", null);
}

test "a HEAD gets the file's length and cache header from its metadata, and no body" {
    var site: TestSite = undefined;
    try site.init();
    defer site.deinit();
    try site.write(.{ .path = "static/site.css", .data = "body{color:red}" });
    // A file opened only for writing fails every read, so a HEAD that read it would be a 500.
    const file = try site.static_dir.openFile(testing_io, "site.css", .{ .mode = .write_only });
    defer file.close(testing_io);

    var ht = httpz.testing.init(.{});
    defer ht.deinit();
    ht.res.head = true;
    stream(testing_io, file, ht.res, cache_control_dev);
    try ht.expectStatus(200);
    try ht.expectHeader("Content-Length", "15");
    try ht.expectHeader("cache-control", cache_control_dev);
    try ht.expectBody("");
}

test "a client that stops reading mid-stream gets a cut-off body and a closed connection" {
    var site: TestSite = undefined;
    try site.init();
    defer site.deinit();
    // Far more than the socket buffers hold. The test client never reads, so a send times out
    // after http.zig's test socket timeout, once some chunks have gone out.
    const body = try std.testing.allocator.alloc(u8, 4 * 1024 * 1024);
    defer std.testing.allocator.free(body);
    fillPattern(body);
    try site.write(.{ .path = "static/big.js", .data = body });

    var ht = httpz.testing.init(.{});
    defer ht.deinit();
    ht.conn.handover = .keepalive;
    quietWarnings();
    defer std.testing.log_level = .warn;
    try site.get(&ht, "/static/big.js");
    try std.testing.expect(ht.res.written);
    try std.testing.expectEqual(.close, ht.conn.handover);
}

/// Hides the warning a test provokes on purpose. The caller restores `.warn` with `defer`.
fn quietWarnings() void {
    assert(std.testing.log_level == .warn);
    std.testing.log_level = .err;
}
