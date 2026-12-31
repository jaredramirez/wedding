//! What every handler can reach. Package 3 adds the request context and `dispatch`.

const std = @import("std");
const pg = @import("pg");
const Config = @import("config").Config;

pub const App = struct {
    config: *const Config,
    io: std.Io,
    /// `static/`, opened at start-up. Handlers open files below it.
    static_dir: std.Io.Dir,
    /// The commit the binary was built from, or `dev`.
    build_id: []const u8,
    /// A connection for each handler thread and the outbox worker, opened at start-up.
    pool: *pg.Pool,
};
