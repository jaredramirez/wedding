//! Routes anyone can reach. Until package 3, `/` is a placeholder page.

const std = @import("std");
const httpz = @import("httpz");
const views = @import("views");
const App = @import("../app.zig").App;

/// `GET /`.
pub fn index(app: *App, _: *httpz.Request, res: *httpz.Response) !void {
    res.content_type = .HTML;
    try views.landing.render(res.writer(), .{ .layout = .{
        .title = .{ .text = "Save the date" },
        .description = .{ .text = "October 14, 2027" },
        .base_url = .{ .text = app.config.base_url },
        .path = .{ .text = "/" },
        .build_id = .{ .text = app.build_id },
    } });
}

/// `GET /healthz`. There is no database yet, so a response means the process is serving.
/// Package 2 makes it 503 when the database does not answer.
pub fn healthz(_: *App, _: *httpz.Request, res: *httpz.Response) !void {
    res.content_type = .TEXT;
    res.body = "ok\n";
}
