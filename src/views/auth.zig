//! The panels of the account section under the save-the-date: the invitation's email form,
//! the sign-in form, the code form and the signed-in state. A page prints one inside
//! `<section id="account">`, and an htmx request gets the panel alone, which its form swaps
//! into that section. Each panel's problem is chosen by the shell from core's outcome; this
//! file only words it.

const std = @import("std");
const html = @import("html.zig");

const invitation_start = @embedFile("templates/invitation_start.html");
const invitation_end = @embedFile("templates/invitation_end.html");
const form_error = @embedFile("templates/form_error.html");
const field_error = @embedFile("templates/field_error.html");
const sign_in_intro = @embedFile("templates/sign_in_intro.html");
const already_set_up_intro = @embedFile("templates/already_set_up_intro.html");
const sign_in_form_start = @embedFile("templates/sign_in_form_start.html");
const sign_in_form_end = @embedFile("templates/sign_in_form_end.html");
const code_start = @embedFile("templates/code_start.html");
const code_end = @embedFile("templates/code_end.html");
const signed_in = @embedFile("templates/signed_in.html");

pub const Panel = union(enum) {
    /// `GET /i/:token` for a guest with no email, and its refusals.
    invitation: Invitation,
    /// The sign-in form, after the intro that suits the page.
    sign_in: SignIn,
    /// The form for the code just sent.
    code: Code,
    signed_in,
};

pub const Invitation = struct {
    name: html.Html,
    /// The form's action, the link's own path.
    action: html.Html,
    /// What the guest typed, kept when the form comes back with a problem.
    email: html.Html,
    problem: ?InvitationProblem,
};

pub const InvitationProblem = enum {
    email_empty,
    email_too_long,
    email_invalid,
    email_taken,
    rate_limited,
};

pub const SignIn = struct {
    intro: Intro,
    email: html.Html,
    problem: ?SignInProblem,

    pub const Intro = enum {
        /// For a guest coming back.
        returning,
        /// On an invite link whose guest has an email, which the page never shows.
        already_set_up,
    };
};

pub const SignInProblem = enum {
    email_empty,
    email_too_long,
    email_invalid,
    unknown_email,
    rate_limited,
    code_expired,
    /// The guest's newest code was used, or they have none. The words fit both, so they say
    /// nothing about which.
    no_code,
    too_many_attempts,
};

pub const Code = struct {
    email: html.Html,
    /// How long a code works, from `core.login.code_lifetime_us`.
    minutes: u32,
    problem: ?CodeProblem,
};

pub const CodeProblem = enum {
    /// Not six digits.
    code_invalid,
    wrong_code,
};

pub fn renderPanel(w: *std.Io.Writer, panel: Panel) std.Io.Writer.Error!void {
    comptime html.checkView(struct { panel: Panel });
    switch (panel) {
        .invitation => |invitation| try renderInvitation(w, invitation),
        .sign_in => |sign_in| try renderSignIn(w, sign_in),
        .code => |code| try renderCode(w, code),
        .signed_in => try w.writeAll(signed_in),
    }
}

fn renderInvitation(w: *std.Io.Writer, view: Invitation) std.Io.Writer.Error!void {
    try w.print(invitation_start, .{ .name = view.name, .action = view.action });
    const field: html.FieldId = .{ .prefix = "email" };
    // A rate limit is about the request, not what was typed in the field.
    const on_field = if (view.problem) |problem| problem != .rate_limited else false;
    if (view.problem) |problem| try renderError(w, field, on_field, invitationMessage(problem));
    try w.print(invitation_end, .{
        .email = view.email,
        .invalid = html.Invalid{ .field = field, .on = on_field },
    });
}

fn renderSignIn(w: *std.Io.Writer, view: SignIn) std.Io.Writer.Error!void {
    try w.writeAll(switch (view.intro) {
        .returning => sign_in_intro,
        .already_set_up => already_set_up_intro,
    });
    try w.writeAll(sign_in_form_start);
    const field: html.FieldId = .{ .prefix = "login-email" };
    const on_field = if (view.problem) |problem| switch (problem) {
        .email_empty, .email_too_long, .email_invalid, .unknown_email => true,
        .rate_limited, .code_expired, .no_code, .too_many_attempts => false,
    } else false;
    if (view.problem) |problem| try renderError(w, field, on_field, signInMessage(problem));
    try w.print(sign_in_form_end, .{
        .email = view.email,
        .invalid = html.Invalid{ .field = field, .on = on_field },
    });
}

fn renderCode(w: *std.Io.Writer, view: Code) std.Io.Writer.Error!void {
    try w.print(code_start, .{ .email = view.email, .minutes = view.minutes });
    const field: html.FieldId = .{ .prefix = "code" };
    if (view.problem) |problem| try renderError(w, field, true, codeMessage(problem));
    try w.print(code_end, .{
        .invalid = html.Invalid{ .field = field, .on = view.problem != null },
    });
}

/// An error, tied to `field` by an id its `aria-describedby` names when it is about the field.
fn renderError(
    w: *std.Io.Writer,
    field: html.FieldId,
    on_field: bool,
    message: []const u8,
) std.Io.Writer.Error!void {
    const text = html.Html{ .text = message };
    if (!on_field) return w.print(form_error, .{ .message = text });
    try w.print(field_error, .{ .field = field, .message = text });
}

const email_empty = "Enter your email.";
const email_too_long = "That email is too long.";
const email_invalid = "That does not look like an email address. Check it and try again.";

fn invitationMessage(problem: InvitationProblem) []const u8 {
    return switch (problem) {
        .email_empty => email_empty,
        .email_too_long => email_too_long,
        .email_invalid => email_invalid,
        .email_taken => "Another guest already uses that email. Use a different one, " ++
            "or ask the couple for help.",
        .rate_limited => "Too many emails were sent from here recently. Try again in an hour.",
    };
}

fn signInMessage(problem: SignInProblem) []const u8 {
    return switch (problem) {
        .email_empty => email_empty,
        .email_too_long => email_too_long,
        .email_invalid => email_invalid,
        .unknown_email => "We don't know that email. Use the link in your text message to " ++
            "set up your invitation.",
        .rate_limited => "Too many codes were sent recently. Try again later.",
        .code_expired => "That code has expired. Ask for a new one.",
        .no_code => "No code is waiting for this email. Ask for a new one.",
        .too_many_attempts => "That code was tried too many times. Ask for a new one.",
    };
}

fn codeMessage(problem: CodeProblem) []const u8 {
    return switch (problem) {
        .code_invalid => "Enter the six digits from the email.",
        .wrong_code => "That code is not right. Check the email and try again.",
    };
}

/// Renders `panel` and checks every htmx form in it drops a second submit, so each example
/// test guards the forms it renders.
fn renderTest(buffer: []u8, panel: Panel) ![]const u8 {
    var w: std.Io.Writer = .fixed(buffer);
    try renderPanel(&w, panel);
    try html.expectEveryHtmxFormDropsRepeats(w.buffered());
    return w.buffered();
}

fn expectHas(text: []const u8, part: []const u8) !void {
    try std.testing.expect(std.mem.find(u8, text, part) != null);
}

test "the invitation greets the guest, posts to its own link and keeps what was typed" {
    var buffer: [2048]u8 = undefined;
    const panel = try renderTest(&buffer, .{ .invitation = .{
        .name = .{ .text = "Ana <Rivera>" },
        .action = .{ .text = "/i/abc" },
        .email = .{ .text = "ana@\"x" },
        .problem = .email_taken,
    } });
    try expectHas(panel, "<h2>Welcome, Ana &lt;Rivera&gt;</h2>");
    try expectHas(panel, "<form method=\"post\" action=\"/i/abc\" hx-post=\"/i/abc\"");
    try expectHas(panel, "hx-target=\"#account\" hx-swap=\"innerHTML\"");
    try expectHas(panel, "value=\"ana@&quot;x\"");
    try expectHas(panel, "aria-invalid=\"true\" aria-describedby=\"email-error\"");
    try expectHas(panel, "<p class=\"error\" id=\"email-error\" role=\"alert\">Another guest");
}

test "a panel with no problem shows no error" {
    var buffer: [2048]u8 = undefined;
    const panel = try renderTest(&buffer, .{ .sign_in = .{
        .intro = .returning,
        .email = .{ .text = "" },
        .problem = null,
    } });
    try std.testing.expectEqual(null, std.mem.find(u8, panel, "class=\"error\""));
    try expectHas(panel, "action=\"/login\"");
}

test "an invitation already set up says so and never shows the email" {
    var buffer: [2048]u8 = undefined;
    const panel = try renderTest(&buffer, .{ .sign_in = .{
        .intro = .already_set_up,
        .email = .{ .text = "" },
        .problem = null,
    } });
    try expectHas(panel, "already set up");
    try expectHas(panel, "value=\"\"");
}

test "the code form carries the email and the code's lifetime" {
    var buffer: [2048]u8 = undefined;
    const panel = try renderTest(&buffer, .{ .code = .{
        .email = .{ .text = "ana@example.com" },
        .minutes = 10,
        .problem = .wrong_code,
    } });
    try expectHas(panel, "<input type=\"hidden\" name=\"email\" value=\"ana@example.com\">");
    try expectHas(panel, "It works for 10 minutes.");
    try expectHas(panel, "action=\"/login/code\"");
    try expectHas(panel, "That code is not right.");
}

test "the signed-in panel links the RSVP and posts the logout" {
    var buffer: [2048]u8 = undefined;
    const panel = try renderTest(&buffer, .signed_in);
    try expectHas(panel, "href=\"/rsvp\"");
    try expectHas(panel, "action=\"/logout\"");
}

/// The longest text `fuzzPanel` puts in one field.
pub const fuzz_text_bytes_max = 256;
/// The most bytes of fields one panel prints, each escaped as much as it can be, twice.
pub const fuzz_panel_bytes_max = 4096 + 3 * 2 * fuzz_text_bytes_max * html.escape_expansion_max;

/// The texts behind one `fuzzPanel`.
pub const FuzzTexts = [3][fuzz_text_bytes_max]u8;

/// Any panel, its text chosen by the fuzzer and pointing into `texts`.
pub fn fuzzPanel(smith: *std.testing.Smith, texts: *FuzzTexts) Panel {
    var fields: [3]html.Html = undefined;
    for (&fields, texts) |*field, *text| field.* = .{ .text = text[0..smith.slice(text)] };
    return switch (smith.valueRangeAtMost(u8, 0, 3)) {
        0 => .{ .invitation = .{
            .name = fields[0],
            .action = fields[1],
            .email = fields[2],
            .problem = smith.value(?InvitationProblem),
        } },
        1 => .{ .sign_in = .{
            .intro = smith.value(SignIn.Intro),
            .email = fields[0],
            .problem = smith.value(?SignInProblem),
        } },
        2 => .{ .code = .{
            .email = fields[0],
            .minutes = smith.value(u32),
            .problem = smith.value(?CodeProblem),
        } },
        else => .signed_in,
    };
}

const fuzz_input = @import("core").state.fuzzInput;

// Each corpus entry is Smith input: three texts, then the panel's kind and its choices.
const fuzz_corpus: []const []const u8 = &.{
    // An invitation for a name that needs escaping, with an email that is taken.
    fuzz_input(&.{
        .{ .slice = "Ana & <Luis>" }, .{ .slice = "/i/abc" }, .{ .slice = "a@b.co" },
        .{ .int = 0 },                .{ .int = 0 },          .{ .int = 3 },
    }),
    // The code form with a wrong code. An optional reads false for a value and true for null.
    fuzz_input(&.{
        .{ .slice = "a@b.co" }, .{ .slice = "" }, .{ .slice = "" },
        .{ .int = 2 },          .{ .int = 10 },   .{ .int = 0 },
        .{ .int = 1 },
    }),
};

test "fuzz: every panel renders any text, and the same bytes every time" {
    try std.testing.fuzz({}, checkPanel, .{ .corpus = fuzz_corpus });
}

fn checkPanel(_: void, smith: *std.testing.Smith) !void {
    var texts: FuzzTexts = undefined;
    const panel = fuzzPanel(smith, &texts);
    var first: [fuzz_panel_bytes_max]u8 = undefined;
    var second: [fuzz_panel_bytes_max]u8 = undefined;
    const rendered = try renderTest(&first, panel);
    try std.testing.expectEqualStrings(rendered, try renderTest(&second, panel));
    try html.expectEveryHtmxFormDropsRepeats(rendered);
}
