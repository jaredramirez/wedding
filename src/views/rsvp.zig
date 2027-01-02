//! The RSVP page: who in the party is coming and what they eat, the party's message, its
//! plus-ones and its members' emails. While the round is open each part is a form; once it
//! has closed the page shows the answers read-only, with how to reach the couple.
//!
//! The page has three sections, `#answers`, `#plus-ones` and `#emails`, and each is one
//! fragment: a form inside it swaps that section's contents with what the server sends, so
//! saving one part never throws away what was typed in another. The page calls the same
//! three functions, so a page load and an htmx swap cannot drift apart. Which problem or
//! notice a section shows is chosen by the shell from core's outcome; this file only words it.

const std = @import("std");
const core = @import("core");
const html = @import("html.zig");
const layout = @import("layout.zig");

const limits = core.limits;
const GuestId = core.state.GuestId;
const Rsvp = core.state.Rsvp;
const Dietary = core.state.Dietary;

const header_start = @embedFile("templates/rsvp_header_start.html");
const rsvp_by = @embedFile("templates/rsvp_by.html");
const rsvp_closed = @embedFile("templates/rsvp_closed.html");
const rsvp_closed_undated = @embedFile("templates/rsvp_closed_undated.html");
const header_end = @embedFile("templates/rsvp_header_end.html");
const answers_start = @embedFile("templates/rsvp_answers_start.html");
const plus_ones_start = @embedFile("templates/rsvp_plus_ones_start.html");
const emails_start = @embedFile("templates/rsvp_emails_start.html");
const section_end = @embedFile("templates/rsvp_section_end.html");
const form_error = @embedFile("templates/form_error.html");
const field_error = @embedFile("templates/field_error.html");
const notice = @embedFile("templates/notice.html");
const answers_heading = @embedFile("templates/answers_heading.html");
const answers_form_start = @embedFile("templates/answers_form_start.html");
const member_start = @embedFile("templates/member_start.html");
const member_attendance = @embedFile("templates/member_attendance.html");
const member_dietary_start = @embedFile("templates/member_dietary_start.html");
const dietary_options = @embedFile("templates/dietary_options.html");
const member_end = @embedFile("templates/member_end.html");
const answers_message_start = @embedFile("templates/answers_message_start.html");
const answers_form_end = @embedFile("templates/answers_form_end.html");
const answers_list_start = @embedFile("templates/answers_list_start.html");
const answer_row = @embedFile("templates/answer_row.html");
const answers_message = @embedFile("templates/answers_message.html");
const answers_no_message = @embedFile("templates/answers_no_message.html");
const plus_ones_heading = @embedFile("templates/plus_ones_heading.html");
const plus_ones_left = @embedFile("templates/plus_ones_left.html");
const plus_ones_full = @embedFile("templates/plus_ones_full.html");
const plus_ones_none = @embedFile("templates/plus_ones_none.html");
const list_start = @embedFile("templates/list_start.html");
const list_end = @embedFile("templates/list_end.html");
const plus_one_form_start = @embedFile("templates/plus_one_form_start.html");
const plus_one_form_fields = @embedFile("templates/plus_one_form_fields.html");
const plus_one_form_end = @embedFile("templates/plus_one_form_end.html");
const plus_one_row = @embedFile("templates/plus_one_row.html");
const plus_one_add_start = @embedFile("templates/plus_one_add_start.html");
const plus_one_add_fields = @embedFile("templates/plus_one_add_fields.html");
const plus_one_add_end = @embedFile("templates/plus_one_add_end.html");
const emails_heading = @embedFile("templates/emails_heading.html");
const emails_intro = @embedFile("templates/emails_intro.html");
const emails_intro_own = @embedFile("templates/emails_intro_own.html");
const email_confirm = @embedFile("templates/email_confirm.html");
const email_confirm_first = @embedFile("templates/email_confirm_first.html");
const email_fixed = @embedFile("templates/email_fixed.html");
const email_fixed_end = @embedFile("templates/email_fixed_end.html");
const email_form_start = @embedFile("templates/email_form_start.html");
const email_unverified = @embedFile("templates/email_unverified.html");
const email_form_end = @embedFile("templates/email_form_end.html");

pub const Page = struct {
    layout: layout.View,
    header: Header,
    answers: Answers,
    /// Null when the party may bring no plus-ones and has none.
    plus_ones: ?PlusOnes,
    /// Null once the round has closed, since emails are only set while it is open.
    emails: ?Emails,
};

pub const Header = struct {
    /// The couple, from the event.
    title: html.Html,
    editable: bool,
    /// The end of the RSVP-by day, when the round has one.
    rsvp_by: ?When,
};

/// An instant that `local-time.js` shows in the viewer's zone. Without the script the date in
/// the event's zone shows.
pub const When = struct {
    datetime: html.Html,
    date: html.Html,
};

pub const Answers = struct {
    editable: bool,
    /// The listed members, in the party's order.
    members: []const Member,
    /// The party's message, or what a refused form typed. Null when the party left none and
    /// nothing was typed, which the read-only page says.
    message: ?html.Html,
    message_problem: ?MessageProblem,
    form_problem: ?FormProblem,
    /// The answers were just saved, as an htmx swap shows it.
    saved: bool,
};

pub const Member = struct {
    id: GuestId,
    name: html.Html,
    rsvp: Rsvp,
    dietary: Dietary,
    attendance_problem: ?ChoiceProblem,
    dietary_problem: ?ChoiceProblem,
};

pub const ChoiceProblem = enum {
    /// The form had no answer for this member.
    unanswered,
    /// The form sent a value that is not one of the choices.
    invalid,
};

pub const MessageProblem = enum { too_long, invalid };

pub const FormProblem = enum {
    /// The form names a guest the party does not list, or more than a party can have.
    stale,
};

pub const PlusOnes = struct {
    editable: bool,
    plus_ones: []const PlusOne,
    /// The form to add one, when the party may add more.
    add: ?AddPlusOne,
    /// Plus-ones the party may still add.
    left: u8,
    /// A refused add, shown with the add form, or above the list when the party is at its limit.
    add_problem: ?PlusOneProblem,
    notice: ?PlusOneNotice,
};

pub const PlusOne = struct {
    id: GuestId,
    name: html.Html,
    /// What the name field holds: the name, or what a refused change typed.
    typed_name: html.Html,
    dietary: Dietary,
    problem: ?PlusOneProblem,
};

pub const AddPlusOne = struct {
    name: html.Html,
    dietary: Dietary,
};

pub const PlusOneProblem = enum {
    name_empty,
    name_too_long,
    name_invalid,
    dietary_invalid,
    name_taken,
    at_limit,
};

pub const PlusOneNotice = enum { added, saved, removed };

pub const Emails = struct {
    /// The rows the viewer may edit: every listed member's, or only their own.
    members: []const MemberEmail,
    saved: bool,
    /// For a session no code was accepted for: how to add the rest of the party's emails.
    confirm: ?Confirm,
    /// The session tried another member's email, which it may not set yet.
    needs_code: bool,
};

pub const Confirm = struct {
    /// The viewer's own email, which a code is sent to. Null when they have none yet.
    email: ?html.Html,
};

pub const MemberEmail = struct {
    id: GuestId,
    name: html.Html,
    status: core.member_email.Status,
    /// What the email field holds: the member's email, or what a refused form typed.
    email: html.Html,
    problem: ?EmailProblem,
};

pub const EmailProblem = enum {
    email_empty,
    email_too_long,
    email_invalid,
    email_taken,
    email_fixed,
};

pub fn render(w: *std.Io.Writer, view: Page) std.Io.Writer.Error!void {
    comptime html.checkView(Page);
    try layout.renderStart(w, view.layout);
    try renderHeader(w, view.header);
    try w.writeAll(answers_start);
    try renderAnswers(w, view.answers);
    try w.writeAll(section_end);
    if (view.plus_ones) |plus_ones| {
        try w.writeAll(plus_ones_start);
        try renderPlusOnes(w, plus_ones);
        try w.writeAll(section_end);
    }
    if (view.emails) |emails| {
        try w.writeAll(emails_start);
        try renderEmails(w, emails);
        try w.writeAll(section_end);
    }
    try layout.renderEnd(w);
}

fn renderHeader(w: *std.Io.Writer, view: Header) std.Io.Writer.Error!void {
    try w.print(header_start, .{ .title = view.title });
    if (view.rsvp_by) |when| {
        const args = .{ .datetime = when.datetime, .date = when.date };
        if (view.editable) try w.print(rsvp_by, args) else try w.print(rsvp_closed, args);
    } else if (!view.editable) try w.writeAll(rsvp_closed_undated);
    try w.writeAll(header_end);
}

/// The contents of `#answers`.
pub fn renderAnswers(w: *std.Io.Writer, view: Answers) std.Io.Writer.Error!void {
    comptime html.checkView(Answers);
    try w.writeAll(answers_heading);
    if (!view.editable) return renderAnswersRead(w, view);
    // In the past tense, so it stays true after the guest changes a choice without saving.
    if (view.saved) try renderNotice(w, "Your answers were saved.");
    if (view.form_problem) |problem| try renderError(w, formMessage(problem));
    try w.writeAll(answers_form_start);
    for (view.members) |member| try renderMemberForm(w, member);
    try w.writeAll(answers_message_start);
    const message_field: html.FieldId = .{ .prefix = "message" };
    if (view.message_problem) |problem| {
        try renderFieldError(w, message_field, messageMessage(problem));
    }
    try w.print(answers_form_end, .{
        .message_max = limits.message_bytes_max,
        .message = view.message orelse html.Html{ .text = "" },
        .invalid = html.Invalid{ .field = message_field, .on = view.message_problem != null },
    });
}

fn renderMemberForm(w: *std.Io.Writer, member: Member) std.Io.Writer.Error!void {
    const id = @backingInt(member.id);
    const attendance: html.FieldId = .{ .prefix = "attendance-", .number = id };
    const dietary: html.FieldId = .{ .prefix = "dietary-", .number = id };
    try w.print(member_start, .{ .name = member.name });
    if (member.attendance_problem) |problem| {
        try renderFieldError(w, attendance, choiceMessage(problem));
    }
    try w.print(member_attendance, .{
        .id = id,
        .yes = checked(member.rsvp == .yes),
        .no = checked(member.rsvp == .no),
        .pending = checked(member.rsvp == .pending),
        .invalid = html.Invalid{ .field = attendance, .on = member.attendance_problem != null },
    });
    if (member.dietary_problem) |problem| {
        try renderFieldError(w, dietary, choiceMessage(problem));
    }
    try w.print(member_dietary_start, .{
        .id = id,
        .invalid = html.Invalid{ .field = dietary, .on = member.dietary_problem != null },
    });
    try renderDietaryOptions(w, member.dietary);
    try w.writeAll(member_end);
}

fn renderAnswersRead(w: *std.Io.Writer, view: Answers) std.Io.Writer.Error!void {
    try w.writeAll(answers_list_start);
    for (view.members) |member| try w.print(answer_row, .{
        .name = member.name,
        .attendance = html.Html{ .text = attendanceLabel(member.rsvp) },
        .dietary = html.Html{ .text = dietaryLabel(member.dietary) },
    });
    const message = view.message orelse return w.writeAll(answers_no_message);
    try w.print(answers_message, .{ .message = message });
}

/// The contents of `#plus-ones`.
pub fn renderPlusOnes(w: *std.Io.Writer, view: PlusOnes) std.Io.Writer.Error!void {
    comptime html.checkView(PlusOnes);
    try w.writeAll(plus_ones_heading);
    if (!view.editable) return renderPlusOnesRead(w, view);
    if (view.notice) |shown| try renderNotice(w, plusOneNotice(shown));
    if (view.add != null) {
        try w.print(plus_ones_left, .{ .left = view.left });
    } else if (view.add_problem) |problem| {
        try renderError(w, plusOneMessage(problem));
    } else try w.writeAll(plus_ones_full);
    if (view.plus_ones.len > 0) {
        try w.print(list_start, .{ .class = html.Html{ .text = "plus-ones" } });
        for (view.plus_ones) |plus_one| try renderPlusOneForm(w, plus_one);
        try w.writeAll(list_end);
    }
    const add = view.add orelse return;
    try w.writeAll(plus_one_add_start);
    const fields: PlusOneFields = .{
        .name = .{ .prefix = "plus-one-name" },
        .dietary = .{ .prefix = "plus-one-dietary" },
    };
    try renderPlusOneError(w, fields, view.add_problem);
    try w.print(plus_one_add_fields, .{
        .name_max = limits.name_bytes_max,
        .name = add.name,
        .name_invalid = fields.invalid(view.add_problem, .name),
        .dietary_invalid = fields.invalid(view.add_problem, .dietary),
    });
    try renderDietaryOptions(w, add.dietary);
    try w.writeAll(plus_one_add_end);
}

/// The two fields of a plus-one form, which its problem names one of.
const PlusOneFields = struct {
    name: html.FieldId,
    dietary: html.FieldId,

    const Which = enum { name, dietary };

    fn which(problem: PlusOneProblem) ?Which {
        return switch (problem) {
            .name_empty, .name_too_long, .name_invalid, .name_taken => .name,
            .dietary_invalid => .dietary,
            .at_limit => null,
        };
    }

    fn field(fields: PlusOneFields, of: Which) html.FieldId {
        return switch (of) {
            .name => fields.name,
            .dietary => fields.dietary,
        };
    }

    fn invalid(fields: PlusOneFields, problem: ?PlusOneProblem, of: Which) html.Invalid {
        const named = if (problem) |found| which(found) else null;
        return .{ .field = fields.field(of), .on = named == of };
    }
};

fn renderPlusOneError(
    w: *std.Io.Writer,
    fields: PlusOneFields,
    problem: ?PlusOneProblem,
) std.Io.Writer.Error!void {
    const found = problem orelse return;
    const of = PlusOneFields.which(found) orelse return renderError(w, plusOneMessage(found));
    try renderFieldError(w, fields.field(of), plusOneMessage(found));
}

fn renderPlusOneForm(w: *std.Io.Writer, plus_one: PlusOne) std.Io.Writer.Error!void {
    const id = @backingInt(plus_one.id);
    try w.print(plus_one_form_start, .{ .id = id });
    const fields: PlusOneFields = .{
        .name = .{ .prefix = "plus-one-name-", .number = id },
        .dietary = .{ .prefix = "plus-one-dietary-", .number = id },
    };
    try renderPlusOneError(w, fields, plus_one.problem);
    try w.print(plus_one_form_fields, .{
        .id = id,
        .name_max = limits.name_bytes_max,
        .name = plus_one.typed_name,
        .name_invalid = fields.invalid(plus_one.problem, .name),
        .dietary_invalid = fields.invalid(plus_one.problem, .dietary),
    });
    try renderDietaryOptions(w, plus_one.dietary);
    try w.print(plus_one_form_end, .{ .id = id, .name = plus_one.name });
}

fn renderPlusOnesRead(w: *std.Io.Writer, view: PlusOnes) std.Io.Writer.Error!void {
    if (view.plus_ones.len == 0) return w.writeAll(plus_ones_none);
    try w.print(list_start, .{ .class = html.Html{ .text = "plus-ones" } });
    for (view.plus_ones) |plus_one| try w.print(plus_one_row, .{
        .name = plus_one.name,
        .dietary = html.Html{ .text = dietaryLabel(plus_one.dietary) },
    });
    try w.writeAll(list_end);
}

/// The contents of `#emails`.
pub fn renderEmails(w: *std.Io.Writer, view: Emails) std.Io.Writer.Error!void {
    comptime html.checkView(Emails);
    try w.writeAll(emails_heading);
    try w.writeAll(if (view.confirm == null) emails_intro else emails_intro_own);
    if (view.saved) try renderNotice(w, "The email was saved.");
    if (view.needs_code) try renderError(w, "Only someone who has signed in with a code can " ++
        "add or change another member's email. Confirm your own first, below.");
    try w.print(list_start, .{ .class = html.Html{ .text = "emails" } });
    for (view.members) |member| {
        const id = @backingInt(member.id);
        const button: []const u8 = switch (member.status) {
            .fixed => {
                // A form sent before the member confirmed comes back refused on their row.
                try w.print(email_fixed, .{ .name = member.name });
                if (member.problem) |problem| try renderError(w, emailMessage(problem));
                try w.writeAll(email_fixed_end);
                continue;
            },
            .none => "Add email",
            .unverified => "Save email",
        };
        try w.print(email_form_start, .{ .id = id, .name = member.name });
        if (member.status == .unverified) try w.writeAll(email_unverified);
        const field: html.FieldId = .{ .prefix = "email-", .number = id };
        if (member.problem) |problem| try renderFieldError(w, field, emailMessage(problem));
        try w.print(email_form_end, .{
            .id = id,
            .email = member.email,
            .button = html.Html{ .text = button },
            .invalid = html.Invalid{ .field = field, .on = member.problem != null },
        });
    }
    try w.writeAll(list_end);
    const confirm = view.confirm orelse return;
    // A plain form: `POST /login` answers with the page holding the code form, whose code
    // then signs the guest in and brings them back to `/rsvp`.
    const email = confirm.email orelse return w.writeAll(email_confirm_first);
    try w.print(email_confirm, .{ .email = email });
}

fn renderDietaryOptions(w: *std.Io.Writer, dietary: Dietary) std.Io.Writer.Error!void {
    try w.print(dietary_options, .{
        .none = selected(dietary == .none),
        .gluten_free = selected(dietary == .gluten_free),
        .vegetarian = selected(dietary == .vegetarian),
    });
}

fn checked(on: bool) html.Raw {
    return .{ .markup = if (on) " checked" else "" };
}

fn selected(on: bool) html.Raw {
    return .{ .markup = if (on) " selected" else "" };
}

fn renderError(w: *std.Io.Writer, message: []const u8) std.Io.Writer.Error!void {
    try w.print(form_error, .{ .message = html.Html{ .text = message } });
}

/// An error that belongs to one field, with the id the field's `aria-describedby` names.
fn renderFieldError(
    w: *std.Io.Writer,
    field: html.FieldId,
    message: []const u8,
) std.Io.Writer.Error!void {
    try w.print(field_error, .{ .field = field, .message = html.Html{ .text = message } });
}

fn renderNotice(w: *std.Io.Writer, message: []const u8) std.Io.Writer.Error!void {
    try w.print(notice, .{ .message = html.Html{ .text = message } });
}

fn attendanceLabel(rsvp: Rsvp) []const u8 {
    return switch (rsvp) {
        .yes => "Coming",
        .no => "Can't come",
        .pending => "Not sure yet",
    };
}

fn dietaryLabel(dietary: Dietary) []const u8 {
    return switch (dietary) {
        .none => "None",
        .gluten_free => "Gluten-free",
        .vegetarian => "Vegetarian",
    };
}

fn choiceMessage(problem: ChoiceProblem) []const u8 {
    return switch (problem) {
        .unanswered => "Choose an answer for them.",
        .invalid => "Choose one of the answers shown.",
    };
}

fn messageMessage(problem: MessageProblem) []const u8 {
    return switch (problem) {
        .too_long => "That message is too long. Shorten it and save again.",
        .invalid => "The message has a character we can't keep, such as one pasted from " ++
            "another program. Type that part again and save.",
    };
}

fn formMessage(problem: FormProblem) []const u8 {
    return switch (problem) {
        .stale => "This form is out of date. Reload the page and try again.",
    };
}

fn plusOneMessage(problem: PlusOneProblem) []const u8 {
    return switch (problem) {
        .name_empty => "Enter their name.",
        .name_too_long => "That name is too long.",
        .name_invalid => "That name has a character we can't keep, such as an invisible " ++
            "one. Type it again.",
        .dietary_invalid => "Choose one of the dietary needs shown.",
        .name_taken => "Someone in your party already has that name. Add a last name or " ++
            "an initial to tell them apart.",
        .at_limit => "Your party has added every plus-one its invitation allows.",
    };
}

fn plusOneNotice(shown: PlusOneNotice) []const u8 {
    return switch (shown) {
        .added => "The plus-one was added.",
        .saved => "The plus-one was saved.",
        .removed => "The plus-one was removed.",
    };
}

fn emailMessage(problem: EmailProblem) []const u8 {
    return switch (problem) {
        .email_empty => "Enter an email.",
        .email_too_long => "That email is too long.",
        .email_invalid => "That does not look like an email address. Check it and try again.",
        .email_taken => "Another guest already uses that email. Use a different one, or " ++
            "ask the couple for help.",
        .email_fixed => "This email is confirmed and can't be changed here. Ask the couple " ++
            "for help.",
    };
}

const test_layout: layout.View = .{
    .title = .{ .text = "RSVP" },
    .description = .{ .text = "October 14, 2027" },
    .base_url = .{ .text = "http://localhost:8080" },
    .path = .{ .text = "/" },
    .build_id = .{ .text = "dev" },
};

const test_members = [_]Member{
    .{
        .id = @fromBackingInt(1),
        .name = .{ .text = "Ana <Rivera>" },
        .rsvp = .yes,
        .dietary = .gluten_free,
        .attendance_problem = null,
        .dietary_problem = null,
    },
    .{
        .id = @fromBackingInt(2),
        .name = .{ .text = "Luis Rivera" },
        .rsvp = .pending,
        .dietary = .none,
        .attendance_problem = .unanswered,
        .dietary_problem = null,
    },
};

const test_plus_ones = [_]PlusOne{.{
    .id = @fromBackingInt(7),
    .name = .{ .text = "Sam & Co" },
    .typed_name = .{ .text = "Sam & Co" },
    .dietary = .vegetarian,
    .problem = null,
}};

const test_emails = [_]MemberEmail{
    .{
        .id = @fromBackingInt(1),
        .name = .{ .text = "Ana <Rivera>" },
        .status = .fixed,
        .email = .{ .text = "ana@example.com" },
        .problem = null,
    },
    .{
        .id = @fromBackingInt(2),
        .name = .{ .text = "Luis Rivera" },
        .status = .unverified,
        .email = .{ .text = "luis@\"example.com" },
        .problem = .email_taken,
    },
    .{
        .id = @fromBackingInt(3),
        .name = .{ .text = "Mia Rivera" },
        .status = .none,
        .email = .{ .text = "" },
        .problem = null,
    },
};

const test_rsvp_by: When = .{
    .datetime = .{ .text = "2027-04-15T03:59:59Z" },
    .date = .{ .text = "April 14, 2027" },
};

fn testPage(editable: bool) Page {
    return .{
        .layout = test_layout,
        .header = .{
            .title = .{ .text = "Partner One & Two" },
            .editable = editable,
            .rsvp_by = test_rsvp_by,
        },
        .answers = .{
            .editable = editable,
            .members = &test_members,
            .message = .{ .text = "See you <soon>\r\n\u{202b}x" },
            .message_problem = null,
            .form_problem = null,
            .saved = false,
        },
        .plus_ones = .{
            .editable = editable,
            .plus_ones = &test_plus_ones,
            .add = .{ .name = .{ .text = "" }, .dietary = .none },
            .left = 1,
            .add_problem = null,
            .notice = null,
        },
        .emails = if (editable) .{
            .members = &test_emails,
            .saved = false,
            .confirm = null,
            .needs_code = false,
        } else null,
    };
}

/// Renders `view` and checks every htmx form in it drops a second submit, so each example
/// test guards the forms it renders.
fn renderTest(buffer: []u8, view: Page) ![]const u8 {
    var w: std.Io.Writer = .fixed(buffer);
    try render(&w, view);
    try html.expectEveryHtmxFormDropsRepeats(w.buffered());
    return w.buffered();
}

fn expectHas(text: []const u8, part: []const u8) !void {
    try std.testing.expect(std.mem.find(u8, text, part) != null);
}

fn expectLacks(text: []const u8, part: []const u8) !void {
    try std.testing.expectEqual(null, std.mem.find(u8, text, part));
}

test "an open party's page holds a form for every listed member, with their answers chosen" {
    var buffer: [32 * 1024]u8 = undefined;
    const page = try renderTest(&buffer, testPage(true));
    try expectHas(page, "<legend>Ana &lt;Rivera&gt;</legend>");
    try expectHas(page, "name=\"attendance-1\" value=\"yes\" checked> Coming");
    try expectHas(page, "name=\"attendance-1\" value=\"no\"> Can't come");
    try expectHas(page, "name=\"attendance-2\" value=\"pending\" checked aria-invalid=\"true\" " ++
        "aria-describedby=\"attendance-2-error\">");
    try expectHas(page, "name=\"attendance-1\" value=\"pending\"> Not sure yet");
    try expectHas(page, "<option value=\"gluten_free\" selected>Gluten-free</option>");
    try expectHas(page, "<p class=\"error\" id=\"attendance-2-error\" role=\"alert\">" ++
        "Choose an answer for them.</p>");
    try expectHas(page, "action=\"/rsvp\" hx-post=\"/rsvp\" hx-target=\"#answers\"");
    // The message sits in its own block, which ends any embedding left open in it.
    try expectHas(
        page,
        "maxlength=\"4000\" dir=\"auto\">See you &lt;soon&gt;\r\n\u{202b}x</textarea>",
    );
    try expectHas(page, "Please reply by <local-time datetime=\"2027-04-15T03:59:59Z\">" ++
        "April 14, 2027</local-time>.");
    try expectHas(page, "<section id=\"answers\" aria-live=\"polite\">");
    try expectLacks(page, "<script>");
}

test "an open party's plus-ones and emails have their own forms, swapping their own section" {
    var buffer: [32 * 1024]u8 = undefined;
    const page = try renderTest(&buffer, testPage(true));
    try expectHas(page, "action=\"/party/plus-ones/7\" hx-post=\"/party/plus-ones/7\" " ++
        "hx-target=\"#plus-ones\" hx-swap=\"innerHTML\"");
    try expectHas(page, "value=\"Sam &amp; Co\">");
    try expectHas(page, "<button id=\"plus-one-remove-7\" type=\"submit\">" ++
        "Remove Sam &amp; Co</button>");
    try expectHas(page, "action=\"/party/plus-ones/7/remove\"");
    try expectHas(page, "Plus-ones your party can still add: 1.");
    try expectHas(page, "action=\"/party/plus-ones\" hx-post=\"/party/plus-ones\"");
    // A confirmed email has no form; an unconfirmed one can be corrected; a missing one added.
    try expectHas(page, "<li><strong>Ana &lt;Rivera&gt;</strong> has confirmed their email");
    try expectLacks(page, "/party/members/1/email");
    try expectLacks(page, "ana@example.com");
    try expectHas(page, "action=\"/party/members/2/email\" hx-post=\"/party/members/2/email\" " ++
        "hx-target=\"#emails\"");
    try expectHas(page, "Not confirmed yet.");
    try expectHas(page, "value=\"luis@&quot;example.com\" aria-invalid=\"true\" " ++
        "aria-describedby=\"email-2-error\">\n" ++
        "<button id=\"email-save-2\" type=\"submit\">Save email");
    try expectHas(page, "Another guest already uses that email.");
    try expectHas(page, "name=\"email\" type=\"email\" autocomplete=\"off\" required value=\"\">" ++
        "\n<button id=\"email-save-3\" type=\"submit\">Add email");
}

test "a guest from their link alone sees their own email row and how to confirm it, not others'" {
    var buffer: [8 * 1024]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buffer);
    const own = [_]MemberEmail{.{
        .id = @fromBackingInt(2),
        .name = .{ .text = "Luis Rivera" },
        .status = .unverified,
        .email = .{ .text = "luis@\"example.com" },
        .problem = null,
    }};
    try renderEmails(&w, .{
        .members = &own,
        .saved = false,
        .confirm = .{ .email = .{ .text = "luis@\"example.com" } },
        .needs_code = true,
    });
    const part = w.buffered();
    try expectHas(part, "Your email lets you sign in on your own.");
    try expectLacks(part, "Add an email for someone in your party");
    try expectHas(part, "<p class=\"error\" role=\"alert\">Only someone who has signed in");
    try expectHas(part, "action=\"/party/members/2/email\"");
    // A plain form to the sign-in route, with the guest's own address, after their row.
    try expectHas(part, "</ul>\n<p>Once you have confirmed your own email");
    try expectHas(part, "<form method=\"post\" action=\"/login\">\n" ++
        "<input type=\"hidden\" name=\"email\" value=\"luis@&quot;example.com\">");
    try std.testing.expectEqual(1, std.mem.count(u8, part, "<li>"));
    var none: [4 * 1024]u8 = undefined;
    var v: std.Io.Writer = .fixed(&none);
    try renderEmails(&v, .{
        .members = &.{},
        .saved = false,
        .confirm = .{ .email = null },
        .needs_code = false,
    });
    try expectHas(v.buffered(), "Once you have added your own email above and confirmed it");
    try expectLacks(v.buffered(), "action=\"/login\"");
}

test "a party at its limit gets no add form, and a refused add says why" {
    var view = testPage(true).plus_ones.?;
    view.add = null;
    view.left = 0;
    view.add_problem = .at_limit;
    var buffer: [8 * 1024]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buffer);
    try renderPlusOnes(&w, view);
    const part = w.buffered();
    try expectHas(part, "<h2>Plus-ones</h2>\n<p class=\"error\" role=\"alert\">Your party has " ++
        "added every plus-one its invitation allows.</p>");
    try expectLacks(part, "Add a plus-one");
    try expectLacks(part, "<html");
    try expectHas(part, "action=\"/party/plus-ones/7\"");
    view.add_problem = null;
    w = .fixed(&buffer);
    try renderPlusOnes(&w, view);
    try expectHas(w.buffered(), "<h2>Plus-ones</h2>\n<p>Your party has added every plus-one");
    try expectLacks(w.buffered(), "role=\"alert\"");
}

test "a party that may bring no plus-ones has no plus-ones section" {
    var view = testPage(true);
    view.plus_ones = null;
    var buffer: [32 * 1024]u8 = undefined;
    const page = try renderTest(&buffer, view);
    try expectLacks(page, "plus-one");
    try expectLacks(page, "Plus-one");
}

test "a closed round's page shows the answers, the message and how to reach the couple, read-only" {
    var buffer: [32 * 1024]u8 = undefined;
    const page = try renderTest(&buffer, testPage(false));
    try expectLacks(page, "<form");
    try expectLacks(page, "<input");
    try expectLacks(page, "id=\"emails\"");
    try expectHas(page, "<li><strong>Ana &lt;Rivera&gt;</strong>: Coming. Dietary needs: " ++
        "Gluten-free.</li>");
    try expectHas(page, "<li><strong>Luis Rivera</strong>: Not sure yet.");
    try expectHas(page, "<p class=\"message\" dir=\"auto\">See you &lt;soon&gt;\r\n\u{202b}x</p>");
    try expectHas(page, "Replies closed on <local-time datetime=\"2027-04-15T03:59:59Z\">" ++
        "April 14, 2027</local-time>.");
    try expectHas(page, "reply to the text message your invitation came in");
    try expectHas(page, "<li><strong>Sam &amp; Co</strong>. Dietary needs: Vegetarian.</li>");
}

test "a closed round's page with no message or plus-ones says so" {
    var view = testPage(false);
    view.answers.message = null;
    view.plus_ones.?.plus_ones = &.{};
    view.header.rsvp_by = null;
    var buffer: [32 * 1024]u8 = undefined;
    const page = try renderTest(&buffer, view);
    try expectHas(page, "Your party left no message.");
    try expectHas(page, "Your party has no plus-ones.");
    try expectHas(page, "<p>Replies have closed.");
}

test "a saved section says so, and a refused message keeps what was typed" {
    var answers = testPage(true).answers;
    answers.saved = true;
    answers.message_problem = .too_long;
    answers.message = .{ .text = "typed" };
    var buffer: [16 * 1024]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buffer);
    try renderAnswers(&w, answers);
    const part = w.buffered();
    try expectHas(part, "<p class=\"notice\" role=\"status\">Your answers were saved.</p>");
    try expectHas(part, "That message is too long.");
    try expectHas(part, "dir=\"auto\" aria-invalid=\"true\" aria-describedby=\"message-error\">" ++
        "typed</textarea>");
    try expectHas(part, "<p class=\"error\" id=\"message-error\" role=\"alert\">That message");
    try std.testing.expect(std.mem.startsWith(u8, part, "<h2>Who's coming</h2>"));
}

// Fuzzing. Each corpus entry is Smith input: the texts, then the page's choices.

const fuzz_text_bytes_max = 128;
const fuzz_members_max = 3;
const fuzz_plus_ones_max = 2;
/// Texts: a name for each member and plus-one, a typed name for each plus-one, an email for
/// each member, the message, the add form's name and the title.
const fuzz_texts_count = 2 * fuzz_members_max + 2 * fuzz_plus_ones_max + 3;
const FuzzTexts = [fuzz_texts_count][fuzz_text_bytes_max]u8;
/// Every template the page can print, each text printed escaped as much as it can be at most
/// twice, the layout's texts and the ids.
const fuzz_page_bytes_max = 32 * 1024 +
    2 * fuzz_texts_count * fuzz_text_bytes_max * html.escape_expansion_max;

const FuzzStorage = struct {
    texts: FuzzTexts,
    members: [fuzz_members_max]Member,
    plus_ones: [fuzz_plus_ones_max]PlusOne,
    emails: [fuzz_members_max]MemberEmail,
};

fn fuzzText(smith: *std.testing.Smith, text: *[fuzz_text_bytes_max]u8) html.Html {
    return .{ .text = text[0..smith.slice(text)] };
}

/// Any page, its texts and choices from the fuzzer, pointing into `storage`.
fn fuzzPage(smith: *std.testing.Smith, storage: *FuzzStorage) Page {
    var texts: [fuzz_texts_count]html.Html = undefined;
    for (&texts, &storage.texts) |*text, *bytes| text.* = fuzzText(smith, bytes);
    const editable = smith.value(bool);
    const members_count = smith.valueRangeAtMost(u8, 1, fuzz_members_max);
    const members = storage.members[0..members_count];
    for (members, storage.emails[0..members_count], 0..) |*member, *email, i| {
        const id: GuestId = @fromBackingInt(@as(i64, @intCast(i + 1)));
        member.* = .{
            .id = id,
            .name = texts[i],
            .rsvp = smith.value(Rsvp),
            .dietary = smith.value(Dietary),
            .attendance_problem = smith.value(?ChoiceProblem),
            .dietary_problem = smith.value(?ChoiceProblem),
        };
        email.* = .{
            .id = id,
            .name = texts[i],
            .status = smith.value(core.member_email.Status),
            .email = texts[fuzz_members_max + i],
            .problem = smith.value(?EmailProblem),
        };
    }
    const plus_ones_count = smith.valueRangeAtMost(u8, 0, fuzz_plus_ones_max);
    for (storage.plus_ones[0..plus_ones_count], 0..) |*plus_one, i| plus_one.* = .{
        .id = @fromBackingInt(@as(i64, @intCast(fuzz_members_max + i + 1))),
        .name = texts[2 * fuzz_members_max + i],
        .typed_name = texts[2 * fuzz_members_max + fuzz_plus_ones_max + i],
        .dietary = smith.value(Dietary),
        .problem = smith.value(?PlusOneProblem),
    };
    const rest = 2 * fuzz_members_max + 2 * fuzz_plus_ones_max;
    return .{
        .layout = test_layout,
        .header = .{
            .title = texts[rest + 2],
            .editable = editable,
            .rsvp_by = if (smith.value(bool)) test_rsvp_by else null,
        },
        .answers = .{
            .editable = editable,
            .members = storage.members[0..members_count],
            .message = if (texts[rest].text.len == 0) null else texts[rest],
            .message_problem = smith.value(?MessageProblem),
            .form_problem = smith.value(?FormProblem),
            .saved = smith.value(bool),
        },
        .plus_ones = if (smith.value(bool)) null else .{
            .editable = editable,
            .plus_ones = storage.plus_ones[0..plus_ones_count],
            .add = if (smith.value(bool)) null else .{
                .name = texts[rest + 1],
                .dietary = smith.value(Dietary),
            },
            .left = smith.value(u8),
            .add_problem = smith.value(?PlusOneProblem),
            .notice = smith.value(?PlusOneNotice),
        },
        .emails = if (editable) .{
            .members = storage.emails[0..members_count],
            .saved = smith.value(bool),
            // Last, so the corpus entries written before them decode as they did.
            .confirm = if (smith.value(bool)) .{
                .email = if (smith.value(bool)) texts[0] else null,
            } else null,
            .needs_code = smith.value(bool),
        } else null,
    };
}

const fuzz_input = core.state.fuzzInput;

const fuzz_corpus: []const []const u8 = &.{
    // An open party of one, its name and message needing escaping, with a plus-one to add.
    // The closed one's message needs escaping too, so a message printed raw fails the replay.
    fuzz_input(&.{
        .{ .slice = "Ana & <Luis>" },
        .{ .slice = "" },
        .{ .slice = "" },
        .{ .slice = "a@b.co" },
        .{ .slice = "" },
        .{ .slice = "" },
        .{ .slice = "Jo" },
        .{ .slice = "" },
        .{ .slice = "Jo" },
        .{ .slice = "" },
        .{ .slice = "Hi <b> & \u{202e}there" },
        .{ .slice = "" },
        .{ .slice = "Us" },
        .{ .int = 1 },
        .{ .int = 1 },
    }),
    // A closed party: the first choice after the texts is `editable`, false.
    fuzz_input(&.{
        .{ .slice = "Ana" }, .{ .slice = "" }, .{ .slice = "" },         .{ .slice = "" },
        .{ .slice = "" },    .{ .slice = "" }, .{ .slice = "" },         .{ .slice = "" },
        .{ .slice = "" },    .{ .slice = "" }, .{ .slice = "Bye & <3" }, .{ .slice = "" },
        .{ .slice = "" },    .{ .int = 0 },
    }),
};

test "fuzz: any RSVP page renders the same bytes every time, and a closed one holds no form" {
    try std.testing.fuzz({}, checkPage, .{ .corpus = fuzz_corpus });
}

fn checkPage(_: void, smith: *std.testing.Smith) !void {
    var storage: FuzzStorage = undefined;
    const view = fuzzPage(smith, &storage);
    var first: [fuzz_page_bytes_max]u8 = undefined;
    var second: [fuzz_page_bytes_max]u8 = undefined;
    const page = try renderTest(&first, view);
    try std.testing.expectEqualStrings(page, try renderTest(&second, view));
    if (!view.header.editable) try std.testing.expectEqual(null, std.mem.find(u8, page, "<form"));
    try html.expectEveryHtmxFormDropsRepeats(page);
    // The message, escaped, is the whole of a block that sets its own direction.
    var escaped: [fuzz_text_bytes_max * html.escape_expansion_max]u8 = undefined;
    var w: std.Io.Writer = .fixed(&escaped);
    // A read-only page with no message says so instead; a form shows an empty one.
    const message = view.answers.message orelse html.Html{ .text = "" };
    if (view.answers.message == null and !view.header.editable) return;
    try html.escape(&w, message.text);
    // A refused message's field also names its error.
    const invalid: html.Invalid = .{
        .field = .{ .prefix = "message" },
        .on = view.answers.editable and view.answers.message_problem != null,
    };
    // `dir="auto"`, the aria attributes with the field's id, `>` and `<`.
    const markup_bytes_max = 96;
    var block: [fuzz_text_bytes_max * html.escape_expansion_max + markup_bytes_max]u8 = undefined;
    const opened = try std.fmt.bufPrint(&block, "dir=\"auto\"{f}>{s}<", .{ invalid, w.buffered() });
    try std.testing.expect(std.mem.find(u8, page, opened) != null);
}
