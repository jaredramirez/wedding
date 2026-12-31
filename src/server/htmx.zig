//! What an htmx request gets that a plain form does not. Each form is a real form that htmx
//! takes over when its script runs. A request with `HX-Request: true` gets only the fragment
//! that changed; without it, the same request gets a 303 after a change that succeeded, or the
//! full page with the errors when it was refused. The header names were checked against the
//! vendored htmx 4.0.2, which reads every `hx-*` response header.

const std = @import("std");
const httpz = @import("httpz");

pub const Reply = enum {
    /// The fragment the form's `hx-target` swaps in.
    fragment,
    /// The whole page, or a redirect to it.
    page,
};

pub fn reply(req: *const httpz.Request) Reply {
    const header = req.header("hx-request") orelse return .page;
    return if (std.mem.eql(u8, header, "true")) .fragment else .page;
}

/// After a change that succeeded, a plain form loads `location` with a GET.
pub fn seeOther(res: *httpz.Response, comptime location: []const u8) void {
    res.status = 303;
    res.header("Location", location);
}

/// htmx swaps the fragment in and puts `url` in the address bar in place of the page's own,
/// so an invite link's token leaves it.
pub fn replaceUrl(res: *httpz.Response, comptime url: []const u8) void {
    res.header("HX-Replace-Url", url);
}

/// htmx loads `location` as a full page instead of swapping anything in.
pub fn redirect(res: *httpz.Response, comptime location: []const u8) void {
    res.header("HX-Redirect", location);
}
