//! `wedding import <env> <file.csv> [--apply]`: makes the database match a guest list.
//! `core/csv.zig` reads the file and `core/import_plan.zig` decides; this prints what they
//! found and runs the plan as every change is run, by `changes.runChange`. A file either
//! refuses is refused whole, each error naming the line its row starts on.

const std = @import("std");
const assert = std.debug.assert;
const pg = @import("pg");
const core = @import("core");
const db = @import("db");
const env = @import("env.zig");
const changes = @import("changes.zig");

const limits = core.limits;
const csv = core.csv;
const import_plan = core.import_plan;
const Named = env.Named;

pub const spec: env.Spec = .{
    .command = "import",
    .usage = "<env> <file.csv> [--apply]",
    .positional_count = 1,
    .flags = &.{"--apply"},
};

/// `wedding import <env> <file.csv> [--apply]`.
pub fn run(context: env.Context, args: []const []const u8) !bool {
    const parsed = try env.parseArgs(spec, args, context.err) orelse return false;
    const path = parsed.positional[0];
    const buffers = &context.buffers.import;
    const bytes = std.Io.Dir.cwd().readFile(context.io, path, buffers.file) catch |err| {
        try context.err.print("wedding import: cannot read {s}: {t}\n", .{ path, err });
        return false;
    };
    // One byte past the largest file allowed, so `parseGuestList` sees it is too large.
    assert(bytes.len <= limits.csv_file_bytes_max + 1);
    const list = csv.parseGuestList(bytes, .{ .text = buffers.text, .rows = buffers.rows });
    if (list.errors_count > 0) {
        for (list.listedErrors()) |row_error| try writeRowError(context.err, path, row_error);
        if (list.errors_count > list.listedErrors().len) {
            try context.err.print("wedding import: and {d} more errors\n", .{
                list.errors_count - list.listedErrors().len,
            });
        }
        try context.err.writeAll("wedding import: the file is refused; nothing changed\n");
        return false;
    }
    var change: Change = .{ .path = path, .rows = list.rows };
    return changes.runOnSession(context, parsed, &change);
}

fn writeRowError(w: *std.Io.Writer, path: []const u8, row_error: csv.RowError) !void {
    try w.print("wedding import: {s}:{d}: ", .{ path, row_error.line });
    if (row_error.column) |column| try w.print("{t}: ", .{column});
    try w.print("{s}\n", .{switch (row_error.problem) {
        .header => "the first line must be " ++ csv.header,
        .field_count => "the row does not have one field for each column",
        .stray_quote => "a quote that does not open or close a field",
        .unclosed_quote => "a quoted field that never closes",
        .empty => "empty",
        .too_long => "too long",
        .invalid_text => "holds a character that is not text",
        .invalid_phone => "not a US phone number",
        .invalid_inviter => "must be bride or groom",
        .invalid_plus_ones => std.fmt.comptimePrint(
            "must be empty or a whole number from 0 to {d}",
            .{limits.plus_ones_max},
        ),
        .duplicate_name => "the party already lists a name that matches this one",
        .party_in_two_rounds => "an earlier row puts this party in another round",
        .party_too_large => std.fmt.comptimePrint(
            "the party lists more than {d} people",
            .{limits.party_members_max},
        ),
        .too_many_plus_ones => std.fmt.comptimePrint(
            "the party's plus-ones add up to more than {d}",
            .{limits.plus_ones_max},
        ),
        .too_many_rounds => std.fmt.comptimePrint(
            "more than {d} rounds",
            .{limits.rounds_max},
        ),
        .too_many_parties => std.fmt.comptimePrint(
            "more than {d} parties",
            .{limits.parties_max},
        ),
        .too_many_rows => std.fmt.comptimePrint(
            "more than {d} rows",
            .{limits.csv_rows_max},
        ),
        .file_too_large => std.fmt.comptimePrint(
            "the file is over {d} bytes",
            .{limits.csv_file_bytes_max},
        ),
    }});
}

fn writePlanError(w: *std.Io.Writer, path: []const u8, row_error: import_plan.RowError) !void {
    const line = row_error.line;
    try w.print("wedding import: {s}:{d}: {s}\n", .{ path, line, switch (row_error.problem) {
        .too_many_rounds => std.fmt.comptimePrint(
            "with the database's rounds, more than {d}",
            .{limits.rounds_max},
        ),
        .too_many_parties => std.fmt.comptimePrint(
            "with the database's parties, more than {d}",
            .{limits.parties_max},
        ),
        .too_many_guests => std.fmt.comptimePrint(
            "with the database's listed guests, more than {d}",
            .{limits.listed_guests_max},
        ),
        .party_too_large => std.fmt.comptimePrint(
            "with the members the database keeps, the party lists more than {d}",
            .{limits.party_members_max},
        ),
    } });
}

/// The import, as `changes.runChange` runs it.
pub const Change = struct {
    path: []const u8,
    rows: []const csv.GuestRow,

    pub fn plan(
        change: *Change,
        conn: *pg.Conn,
        intent: db.load.Intent,
        context: *const env.Context,
    ) !?changes.Planned {
        const buffers = &context.buffers.import;
        const seed = buffers.seed;
        const current = try db.load.importCurrent(conn, context.scratch, &seed.current, intent);
        var random: [32]u8 = undefined;
        try context.io.randomSecure(&random);
        const found = import_plan.plan(change.rows, &current, &random, .{
            .actions = &seed.actions,
            .warnings = &seed.warnings,
            .errors = &seed.errors,
        });
        if (found.errors.len > 0) {
            for (found.errors) |row_error| try writePlanError(context.err, change.path, row_error);
            try context.err.writeAll("wedding import: the file is refused; nothing changed\n");
            return null;
        }
        try context.out.print("{s} lists {d} guests; the database has {d} rounds, {d} parties " ++
            "and {d} guests.\n", .{
            change.path,
            change.rows.len,
            current.rounds.len,
            current.parties.len,
            current.guests.len,
        });
        for (found.warnings) |warning| try writeWarning(context.out, warning);
        return .{ .actions = found.actions, .names = names(&current, context.buffers.names) };
    }
};

/// Names for every round, party and guest in `current`, in `buffer`.
fn names(current: *const import_plan.Current, buffer: []Named) changes.Names {
    const guests = buffer[0..current.guests.len];
    for (current.guests, guests) |guest, *named| {
        named.* = .{ .id = @backingInt(guest.id), .name = guest.name };
    }
    const parties = buffer[guests.len..][0..current.parties.len];
    for (current.parties, parties) |party, *named| {
        named.* = .{ .id = @backingInt(party.id), .name = party.label };
    }
    const rounds = buffer[guests.len + parties.len ..][0..current.rounds.len];
    for (current.rounds, rounds) |round, *named| {
        named.* = .{ .id = @backingInt(round.id), .name = round.name };
    }
    return .{ .guests = guests, .parties = parties, .rounds = rounds };
}

fn writeWarning(w: *std.Io.Writer, warning: import_plan.Warning) !void {
    try w.writeAll("Warning: ");
    switch (warning) {
        .party_without_phone => |party| try w.print("nobody in {s} has a phone number, so " ++
            "nobody in it can get a link\n", .{party}),
        .limit_below_plus_ones => |p| try w.print("{s} is allowed {d} plus-ones and has added " ++
            "{d}; it keeps them\n", .{ p.party, p.max_plus_ones, p.plus_ones_count }),
        .party_not_in_file => |party| try w.print("{s} is in the database and not in the " ++
            "file; nothing removes it\n", .{party}),
        .guest_not_in_file => |p| {
            try w.print("{s} in {s} is in the database and not in the file; nothing removes " ++
                "them", .{ p.name, p.party });
            if (p.shares_phone_with) |holder| try w.print(", and {s} in {s} has their phone " ++
                "number, so wedding send-invites would text it twice, with two links", .{
                holder.name,
                holder.party,
            });
            try w.writeByte('\n');
        },
        .shared_phone => |p| try w.print("{s} in {s} has the phone number of {s} in {s}, so " ++
            "wedding send-invites would text it twice, with two links\n", .{
            p.name,
            p.party,
            p.with.name,
            p.with.party,
        }),
        .plus_one_shares_name => |p| try w.print("{s} added a plus-one named {s}, as the list " ++
            "names a guest it adds\n", .{ p.party, p.name }),
        .phone_changed_after_invite => |p| try w.print("{s} in {s} was texted at their old " ++
            "number; run wedding reset-invite for them to text the new one\n", .{
            p.name,
            p.party,
        }),
    }
}
