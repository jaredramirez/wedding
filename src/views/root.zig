//! The `views` module: pure rendering. It is its own module in `build.zig`, built without
//! http.zig or pg.zig, and this file sits in `src/views/` so nothing here can import a file
//! outside it.

pub const html = @import("html.zig");
pub const layout = @import("layout.zig");
pub const landing = @import("landing.zig");

test {
    _ = html;
    _ = layout;
    _ = landing;
}
