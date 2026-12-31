//! Routes anyone can reach. Until package 3, `/` is a placeholder page.

const std = @import("std");
const httpz = @import("httpz");
const views = @import("views");
const db = @import("db");
const App = @import("../app.zig").App;

const log = std.log.scoped(.server);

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

/// `GET /healthz`: 200 when the database answers a query, 503 when it does not.
pub fn healthz(app: *App, _: *httpz.Request, res: *httpz.Response) !void {
    res.content_type = .TEXT;
    db.connect.ping(app.pool) catch |err| {
        log.warn("healthz: the database does not answer: {t}", .{err});
        res.status = 503;
        res.body = "database unavailable\n";
        return;
    };
    res.body = "ok\n";
}
