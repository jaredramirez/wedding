//! The two emails, each with a text and an HTML body. A route renders them when it queues the
//! row, in the same transaction as the change that caused it, and the outbox worker sends what
//! was stored. The text body prints each `html.Html` of the view as it is, through `Plain`, and the
//! HTML body escapes it.

const std = @import("std");
const html = @import("html.zig");
const landing = @import("landing.zig");

const claim_confirmation_text = @embedFile("templates/claim_confirmation.txt");
const claim_confirmation_html = @embedFile("templates/claim_confirmation.html");
const login_code_text = @embedFile("templates/login_code.txt");
const login_code_html = @embedFile("templates/login_code.html");

pub const claim_confirmation_subject = "You're on the list";
pub const login_code_subject = "Your sign-in code";

/// Where one email's bodies go.
pub const Bodies = struct {
    text: *std.Io.Writer,
    html: *std.Io.Writer,
};

pub const ClaimConfirmation = struct {
    save_the_date: landing.SaveTheDate,
    /// The calendar file's absolute URL.
    calendar_url: html.Html,
    /// `BASE_URL`, followed by `/`.
    site_url: html.Html,
};

pub fn renderClaimConfirmation(
    bodies: Bodies,
    view: ClaimConfirmation,
) std.Io.Writer.Error!void {
    comptime html.checkView(ClaimConfirmation);
    const save_the_date = view.save_the_date;
    // An email runs no script, so a timed event shows its date in the event's zone.
    const date = switch (save_the_date.when) {
        .day => |day| day,
        .start => |start| start.date,
    };
    try bodies.text.print(claim_confirmation_text, .{
        .title = text(save_the_date.title),
        .date = text(date),
        .location = text(save_the_date.location),
        .calendar_url = text(view.calendar_url),
        .google_calendar_url = text(save_the_date.google_calendar_url),
        .site_url = text(view.site_url),
    });
    try bodies.html.print(claim_confirmation_html, .{
        .title = save_the_date.title,
        .date = date,
        .location = save_the_date.location,
        .calendar_url = view.calendar_url,
        .google_calendar_url = save_the_date.google_calendar_url,
        .site_url = view.site_url,
    });
}

pub const LoginCode = struct {
    /// Six digits.
    code: html.Html,
    /// How long the code works, from `core.login.code_lifetime_us`.
    minutes: u32,
};

pub fn renderLoginCode(bodies: Bodies, view: LoginCode) std.Io.Writer.Error!void {
    comptime html.checkView(LoginCode);
    try bodies.text.print(login_code_text, .{ .code = text(view.code), .minutes = view.minutes });
    try bodies.html.print(login_code_html, .{ .code = view.code, .minutes = view.minutes });
}

/// Text for a plain-text body, printed as it is with `{f}`: nothing reads such a body as markup,
/// so it needs no escaping. Private, so no page view can hold one; `html.checkView` knows only
/// `Html` and `Raw`.
const Plain = struct {
    text: []const u8,

    pub fn format(plain: Plain, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.writeAll(plain.text);
    }
};

fn text(value: html.Html) Plain {
    return .{ .text = value.text };
}

const core = @import("core");

fn testConfirmation(buffer: *[landing.save_the_date_bytes_max]u8) !ClaimConfirmation {
    var e = core.event.wedding;
    e.title = "Ana & Luis";
    return .{
        .save_the_date = try landing.saveTheDate(&e, buffer),
        .calendar_url = .{ .text = "http://localhost:8080/save-the-date.ics" },
        .site_url = .{ .text = "http://localhost:8080/" },
    };
}

test "the confirmation has the date and both calendar links, escaped only in its HTML body" {
    var buffer: [landing.save_the_date_bytes_max]u8 = undefined;
    var text_buffer: [2048]u8 = undefined;
    var html_buffer: [4096]u8 = undefined;
    var text_w: std.Io.Writer = .fixed(&text_buffer);
    var html_w: std.Io.Writer = .fixed(&html_buffer);
    const bodies: Bodies = .{ .text = &text_w, .html = &html_w };
    try renderClaimConfirmation(bodies, try testConfirmation(&buffer));
    const plain = text_w.buffered();
    try std.testing.expect(std.mem.find(u8, plain, "Ana & Luis\nOctober 14, 2027\n") != null);
    try std.testing.expect(std.mem.find(
        u8,
        plain,
        "calendar: http://localhost:8080/save-the-date.ics\n",
    ) != null);
    const google = core.ics.google_calendar_prefix ++ "&text=";
    try std.testing.expect(std.mem.find(u8, plain, google) != null);
    const markup = html_w.buffered();
    try std.testing.expect(std.mem.find(u8, markup, "<strong>Ana &amp; Luis</strong>") != null);
    try std.testing.expect(std.mem.find(u8, markup, "Ana & Luis") == null);
}

test "the code email holds the code and its lifetime in both bodies" {
    var text_buffer: [512]u8 = undefined;
    var html_buffer: [512]u8 = undefined;
    var text_w: std.Io.Writer = .fixed(&text_buffer);
    var html_w: std.Io.Writer = .fixed(&html_buffer);
    try renderLoginCode(.{ .text = &text_w, .html = &html_w }, .{
        .code = .{ .text = "004217" },
        .minutes = 10,
    });
    const plain = text_w.buffered();
    try std.testing.expect(std.mem.startsWith(u8, plain, "Your sign-in code is 004217."));
    try std.testing.expect(std.mem.find(u8, text_w.buffered(), "works for 10 minutes") != null);
    try std.testing.expect(std.mem.find(u8, html_w.buffered(), "<strong>004217</strong>") != null);
}

const fuzz_input = core.state.fuzzInput;

// Each corpus entry is Smith input: the title, the two URLs and the code, then the minutes.
const fuzz_corpus: []const []const u8 = &.{
    fuzz_input(&.{
        .{ .slice = "Ana & Luis" },
        .{ .slice = "http://localhost:8080/save-the-date.ics" },
        .{ .slice = "http://localhost:8080/" },
        .{ .slice = "004217" },
        .{ .int = 10 },
    }),
};

test "fuzz: both emails render any text, and the same bytes every time" {
    try std.testing.fuzz({}, checkEmails, .{ .corpus = fuzz_corpus });
}

const fuzz_text_bytes_max = 256;

fn checkEmails(_: void, smith: *std.testing.Smith) !void {
    var texts: [4][fuzz_text_bytes_max]u8 = undefined;
    var fields: [4]html.Html = undefined;
    for (&fields, &texts) |*field, *buffer| field.* = .{ .text = buffer[0..smith.slice(buffer)] };
    var e = core.event.wedding;
    e.title = fields[0].text;
    var save_the_date_buffer: [landing.save_the_date_bytes_max]u8 = undefined;
    const confirmation: ClaimConfirmation = .{
        .save_the_date = try landing.saveTheDate(&e, &save_the_date_buffer),
        .calendar_url = fields[1],
        .site_url = fields[2],
    };
    const code: LoginCode = .{ .code = fields[3], .minutes = smith.value(u32) };
    const bytes_max = 4096 + 8 * fuzz_text_bytes_max * html.escape_expansion_max +
        landing.save_the_date_bytes_max * html.escape_expansion_max;
    var first: [2][bytes_max]u8 = undefined;
    var second: [2][bytes_max]u8 = undefined;
    var first_w: [2]std.Io.Writer = .{ .fixed(&first[0]), .fixed(&first[1]) };
    var second_w: [2]std.Io.Writer = .{ .fixed(&second[0]), .fixed(&second[1]) };
    try renderClaimConfirmation(.{ .text = &first_w[0], .html = &first_w[1] }, confirmation);
    try renderLoginCode(.{ .text = &first_w[0], .html = &first_w[1] }, code);
    try renderClaimConfirmation(.{ .text = &second_w[0], .html = &second_w[1] }, confirmation);
    try renderLoginCode(.{ .text = &second_w[0], .html = &second_w[1] }, code);
    for (first_w, second_w) |a, b| try std.testing.expectEqualStrings(a.buffered(), b.buffered());
}
