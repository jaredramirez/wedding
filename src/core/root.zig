//! The `core` module: pure logic. It is its own module in `build.zig`, built without
//! http.zig or pg.zig, and this file sits in `src/core/` so nothing here can import a
//! file outside it.

pub const limits = @import("limits.zig");

test {
    _ = limits;
}
