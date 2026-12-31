//! The `db` module: all SQL. It loads the state core's decisions take, applies the actions
//! they return, and applies migrations. Its tests run against a real Postgres, so they are
//! their own step, `zig build test-db`, and need `wedding dev-db`.

pub const connect = @import("connect.zig");
pub const migrate = @import("migrate.zig");
pub const load = @import("load.zig");
pub const apply = @import("apply.zig");
pub const check = @import("check.zig");
pub const reports = @import("reports.zig");
/// The database tests' helpers, for the server's handler tests. Only a test build reaches them.
pub const testing = @import("tests.zig");

test {
    _ = connect;
    _ = migrate;
    _ = load;
    _ = apply;
    _ = reports;
    _ = @import("check.zig");
    _ = @import("tests.zig");
}
