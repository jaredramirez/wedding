//! The `core` module: pure logic. It is its own module in `build.zig`, built without
//! http.zig or pg.zig, and this file sits in `src/core/` so nothing here can import a
//! file outside it.

pub const limits = @import("limits.zig");
pub const time = @import("time.zig");
pub const event = @import("event.zig");
pub const state = @import("state.zig");
pub const token = @import("token.zig");
pub const email_address = @import("email_address.zig");
pub const phone = @import("phone.zig");
pub const forms = @import("forms.zig");
pub const csv = @import("csv.zig");
pub const ics = @import("ics.zig");
pub const invite_text = @import("invite_text.zig");
pub const actions = @import("actions.zig");
pub const rate_limit = @import("rate_limit.zig");
pub const client_ip = @import("client_ip.zig");
pub const origin = @import("origin.zig");
pub const claim = @import("claim.zig");
pub const login = @import("login.zig");
pub const rsvp = @import("rsvp.zig");
pub const plus_ones = @import("plus_ones.zig");
pub const member_email = @import("member_email.zig");
pub const operator = @import("operator.zig");
pub const outbox = @import("outbox.zig");
pub const migrate_plan = @import("migrate_plan.zig");
pub const import_plan = @import("import_plan.zig");
pub const model = @import("model.zig");

test {
    _ = limits;
    _ = time;
    _ = event;
    _ = state;
    _ = token;
    _ = email_address;
    _ = phone;
    _ = forms;
    _ = csv;
    _ = ics;
    _ = invite_text;
    _ = actions;
    _ = rate_limit;
    _ = client_ip;
    _ = origin;
    _ = claim;
    _ = login;
    _ = rsvp;
    _ = plus_ones;
    _ = member_email;
    _ = operator;
    _ = outbox;
    _ = migrate_plan;
    _ = import_plan;
    _ = model;
}
