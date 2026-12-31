//! Routes anyone can reach: the landing page, the calendar file and the health check. The
//! landing page's render is here too, since every sign-in route answers with it.

const std = @import("std");
const httpz = @import("httpz");
const core = @import("core");
const views = @import("views");
const db = @import("db");
const app_module = @import("../app.zig");
const htmx = @import("../htmx.zig");

const RequestContext = app_module.RequestContext;

const log = std.log.scoped(.server);

/// `GET /`: the save-the-date, with the signed-in panel or the sign-in form.
pub fn index(context: *RequestContext) !void {
    const panel: views.auth.Panel = if (context.signed_in) .signed_in else .{ .sign_in = .{
        .intro = .returning,
        .email = .{ .text = "" },
        .problem = null,
    } };
    try renderPage(context, .{ .reply = .page, .status = 200, .panel = panel });
}

pub const Page = struct {
    /// A GET always gets the page, since htmx asks for a page with `HX-Request` when it
    /// restores history. A POST asks `htmx.reply`.
    reply: htmx.Reply,
    status: u16,
    panel: views.auth.Panel,
};

/// The landing page holding `page.panel`, or the panel alone for an htmx request.
pub fn renderPage(context: *RequestContext, page: Page) !void {
    const res = context.res;
    res.status = page.status;
    res.content_type = .HTML;
    switch (page.reply) {
        .fragment => try views.auth.renderPanel(res.writer(), page.panel),
        .page => {
            var buffer: [views.landing.save_the_date_bytes_max]u8 = undefined;
            try views.landing.render(res.writer(), .{
                .layout = app_module.layout(context.app, "Save the date"),
                .save_the_date = try views.landing.saveTheDate(&core.event.wedding, &buffer),
                .panel = page.panel,
            });
        },
    }
}

/// `GET /save-the-date.ics`: the event as a calendar file. Downloading it again updates the
/// event, because its UID never changes.
pub fn calendar(context: *RequestContext) !void {
    const res = context.res;
    res.header("Content-Type", "text/calendar; charset=utf-8");
    res.header("Content-Disposition", "attachment; filename=\"save-the-date.ics\"");
    try core.ics.write(res.writer(), &core.event.wedding);
}

/// `GET /healthz`: 200 when the database answers a query, 503 when it does not.
pub fn healthz(context: *RequestContext) !void {
    const res = context.res;
    res.content_type = .TEXT;
    db.connect.ping(context.app.pool) catch |err| {
        log.warn("healthz: the database does not answer: {t}", .{err});
        res.status = 503;
        res.body = "database unavailable\n";
        return;
    };
    res.body = "ok\n";
}

test {
    _ = httpz;
}
