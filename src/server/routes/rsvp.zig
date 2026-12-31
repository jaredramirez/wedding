//! The RSVP routes: the party's page, and the changes a signed-in member makes to it. Any
//! member changes the answers, the plus-ones and the message; a member's email is set by that
//! member, or by any member once a code was accepted for their session (`member_email.mayEdit`).
//! Each change is parse, load, decide, apply, render. Every rule is in core; what is left here is
//! which section, status and problem each outcome gets.
//!
//! A change loads its party with `.change` in a transaction of its own, so two members saving
//! at once queue on the party's row. What it shows afterwards is loaded again with `.read`,
//! after the change committed, so an htmx swap shows the party as it now is, new plus-ones'
//! ids included.
//!
//! A visitor who is not signed in gets `/`: a page load and a plain form by a 303, an htmx
//! request by `HX-Redirect`. A guest whose round has closed gets 403 on every change: a plain
//! form the read-only page, an htmx request `HX-Refresh` so the page reloads read-only. An id
//! in the path that is not one of the party's gets the 404 an unknown path gets.

const std = @import("std");
const core = @import("core");
const views = @import("views");
const db = @import("db");
const app_module = @import("../app.zig");
const htmx = @import("../htmx.zig");
const auth = @import("auth.zig");

const forms = core.forms;
const limits = core.limits;
const rsvp = core.rsvp;
const state = core.state;
const RequestContext = app_module.RequestContext;
const View = views.rsvp;

/// The party as the page shows it.
const Loaded = struct {
    party: state.Party,
    message: []const u8,
};

/// Which section an htmx request gets back.
const Section = enum { answers, plus_ones, emails };

/// What a response shows besides the party as loaded: a notice for a change just made, or
/// what a refused form sent and why it was refused.
const Shown = struct {
    section: Section,
    answers: AnswersShown = .{},
    plus_ones: PlusOnesShown = .{},
    emails: EmailsShown = .{},
};

const AnswersShown = struct {
    saved: bool = false,
    /// A refused form, whose choices and message come back as they were sent.
    typed: ?[]const forms.Field = null,
    errors: []const forms.FieldError = &.{},
    form_problem: ?View.FormProblem = null,
};

const PlusOnesShown = struct {
    notice: ?View.PlusOneNotice = null,
    /// A refused add, as it was sent.
    add: ?Typed = null,
    add_problem: ?View.PlusOneProblem = null,
    /// A refused change to one plus-one, as it was sent.
    row: ?Row = null,

    const Row = struct { id: state.GuestId, typed: Typed, problem: View.PlusOneProblem };
};

const Typed = struct {
    name: []const u8,
    dietary: state.Dietary,
};

const EmailsShown = struct {
    saved: bool = false,
    /// The session tried another member's email, which it may not set.
    needs_code: bool = false,
    /// A refused email for one member, as it was typed.
    row: ?struct { id: state.GuestId, email: []const u8, problem: View.EmailProblem } = null,
};

/// How a request ends, before anything is loaded to show it.
const Answer = union(enum) {
    /// A change was applied: a plain form goes back to the page, htmx gets the section.
    changed: Shown,
    /// The form was refused. `target` is set when the form did not parse, so no decision ran:
    /// the round's state and the path's id are asked about before its errors are shown.
    refused: struct { shown: Shown, target: ?rsvp.Target = null },
    round_closed,
    not_found,
    /// Another member's email, from a session no code was accepted for: 403 with the Emails
    /// section, which says how to confirm the guest's own, for htmx and in the whole page for a
    /// plain form.
    needs_code,
    signed_out,
};

/// `GET /rsvp`: the party's form, or its answers read-only once the round has closed. A GET
/// always gets the page, since htmx asks for a page with `HX-Request` when it restores history.
pub fn page(context: *RequestContext) !void {
    const party_id = signedInParty(context) orelse return htmx.seeOther(context.res, "/");
    const loaded = try db.connect.readTransaction(context.conn, loadPage, .{ context, party_id });
    try render(context, .{ .reply = .page, .status = 200, .loaded = &loaded }, .{
        .section = .answers,
    });
}

/// `POST /rsvp`: every listed member's attendance and dietary need, and the message.
pub fn save(context: *RequestContext) !void {
    const reply = htmx.reply(context.req);
    const party_id = signedInParty(context) orelse
        return respond(context, reply, null, .signed_out);
    var fields_buffer: auth.FieldsBuffer = undefined;
    const fields = try auth.formFields(context.req, &fields_buffer);
    const form = switch (forms.parseRsvp(fields)) {
        .form => |form| form,
        .errors => |errors| return respond(context, reply, party_id, .{ .refused = .{
            .target = .party,
            .shown = .{ .section = .answers, .answers = .{
                .typed = fields,
                .errors = errors.slice(),
            } },
        } }),
    };
    var outcome: rsvp.Outcome = undefined;
    try db.connect.transaction(context.conn, saveBody, .{ context, party_id, &form, &outcome });
    const answer: Answer = switch (outcome) {
        .saved => .{ .changed = .{ .section = .answers, .answers = .{ .saved = true } } },
        .round_not_open => .signed_out,
        .round_closed => .round_closed,
        .unknown_member => refusedAnswers(.{ .typed = fields, .form_problem = .stale }),
        .unanswered => |*errors| refusedAnswers(.{ .typed = fields, .errors = errors.slice() }),
    };
    try respond(context, reply, party_id, answer);
}

fn refusedAnswers(answers: AnswersShown) Answer {
    return .{ .refused = .{ .shown = .{ .section = .answers, .answers = answers } } };
}

fn saveBody(
    context: *RequestContext,
    party_id: state.PartyId,
    form: *const forms.RsvpForm,
    outcome: *rsvp.Outcome,
) !void {
    const party = try loadParty(context, party_id, .change);
    const decision = rsvp.decideSave(&party, form, context.now);
    outcome.* = decision.outcome;
    try db.apply.applyAll(context.conn, decision.slice(), &.{});
}

/// `POST /party/plus-ones`: a name and a dietary need.
pub fn addPlusOne(context: *RequestContext) !void {
    const reply = htmx.reply(context.req);
    const party_id = signedInParty(context) orelse
        return respond(context, reply, null, .signed_out);
    var fields_buffer: auth.FieldsBuffer = undefined;
    const fields = try auth.formFields(context.req, &fields_buffer);
    const typed = typedPlusOne(fields);
    const form = switch (forms.parsePlusOne(fields)) {
        .form => |form| form,
        .errors => |errors| return respond(context, reply, party_id, .{ .refused = .{
            .target = .party,
            .shown = refusedAdd(typed, plusOneProblem(&errors)),
        } }),
    };
    var outcome: core.plus_ones.AddOutcome = undefined;
    try db.connect.transaction(context.conn, addBody, .{ context, party_id, &form, &outcome });
    const answer: Answer = switch (outcome) {
        .added => .{ .changed = .{ .section = .plus_ones, .plus_ones = .{ .notice = .added } } },
        .at_limit => .{ .refused = .{ .shown = refusedAdd(typed, .at_limit) } },
        .name_taken => .{ .refused = .{ .shown = refusedAdd(typed, .name_taken) } },
        .round_not_open => .signed_out,
        .round_closed => .round_closed,
    };
    try respond(context, reply, party_id, answer);
}

fn refusedAdd(typed: Typed, problem: View.PlusOneProblem) Shown {
    return .{ .section = .plus_ones, .plus_ones = .{ .add = typed, .add_problem = problem } };
}

/// The party's row is locked before its plus-ones are counted, so two members adding at once
/// cannot pass its limit: the second waits, and counts the first's.
fn addBody(
    context: *RequestContext,
    party_id: state.PartyId,
    form: *const forms.PlusOneForm,
    outcome: *core.plus_ones.AddOutcome,
) !void {
    const party = try loadParty(context, party_id, .change);
    const decision = core.plus_ones.decideAdd(&party, form, .guest, context.now);
    outcome.* = decision.outcome;
    try db.apply.applyAll(context.conn, decision.slice(), &.{});
}

/// `POST /party/plus-ones/:id`: a plus-one's new name or dietary need.
pub fn updatePlusOne(context: *RequestContext) !void {
    const reply = htmx.reply(context.req);
    const party_id = signedInParty(context) orelse
        return respond(context, reply, null, .signed_out);
    const guest = pathId(context) orelse return respond(context, reply, party_id, .not_found);
    var fields_buffer: auth.FieldsBuffer = undefined;
    const fields = try auth.formFields(context.req, &fields_buffer);
    const typed = typedPlusOne(fields);
    const form = switch (forms.parsePlusOne(fields)) {
        .form => |form| form,
        .errors => |errors| return respond(context, reply, party_id, .{ .refused = .{
            .target = .{ .plus_one = guest },
            .shown = refusedRow(guest, typed, plusOneProblem(&errors)),
        } }),
    };
    var outcome: core.plus_ones.ChangeOutcome = undefined;
    const args = .{ context, party_id, guest, &form, &outcome };
    try db.connect.transaction(context.conn, updateBody, args);
    const answer: Answer = switch (outcome) {
        .updated, .unchanged => .{ .changed = .{
            .section = .plus_ones,
            .plus_ones = .{ .notice = .saved },
        } },
        .name_taken => .{ .refused = .{ .shown = refusedRow(guest, typed, .name_taken) } },
        .not_found => .not_found,
        .round_not_open => .signed_out,
        .round_closed => .round_closed,
    };
    try respond(context, reply, party_id, answer);
}

fn refusedRow(guest: state.GuestId, typed: Typed, problem: View.PlusOneProblem) Shown {
    return .{ .section = .plus_ones, .plus_ones = .{ .row = .{
        .id = guest,
        .typed = typed,
        .problem = problem,
    } } };
}

fn updateBody(
    context: *RequestContext,
    party_id: state.PartyId,
    guest: state.GuestId,
    form: *const forms.PlusOneForm,
    outcome: *core.plus_ones.ChangeOutcome,
) !void {
    const party = try loadParty(context, party_id, .change);
    const decision = core.plus_ones.decideUpdate(&party, guest, form, context.now);
    outcome.* = decision.outcome;
    try db.apply.applyAll(context.conn, decision.slice(), &.{});
}

/// `POST /party/plus-ones/:id/remove`. Its form holds nothing but the button.
pub fn removePlusOne(context: *RequestContext) !void {
    const reply = htmx.reply(context.req);
    const party_id = signedInParty(context) orelse
        return respond(context, reply, null, .signed_out);
    const guest = pathId(context) orelse return respond(context, reply, party_id, .not_found);
    var outcome: core.plus_ones.RemoveOutcome = undefined;
    try db.connect.transaction(context.conn, removeBody, .{ context, party_id, guest, &outcome });
    const answer: Answer = switch (outcome) {
        .removed => .{ .changed = .{
            .section = .plus_ones,
            .plus_ones = .{ .notice = .removed },
        } },
        .not_found => .not_found,
        .round_not_open => .signed_out,
        .round_closed => .round_closed,
    };
    try respond(context, reply, party_id, answer);
}

fn removeBody(
    context: *RequestContext,
    party_id: state.PartyId,
    guest: state.GuestId,
    outcome: *core.plus_ones.RemoveOutcome,
) !void {
    const party = try loadParty(context, party_id, .change);
    const decision = core.plus_ones.decideRemove(&party, guest, .guest, context.now);
    outcome.* = decision.outcome;
    try db.apply.applyAll(context.conn, decision.slice(), &.{});
}

/// `POST /party/members/:id/email`: an email for a listed member, or a correction to one no
/// code has been accepted for. It sends nothing to the address.
pub fn memberEmail(context: *RequestContext) !void {
    const reply = htmx.reply(context.req);
    const party_id = signedInParty(context) orelse
        return respond(context, reply, null, .signed_out);
    const guest = pathId(context) orelse return respond(context, reply, party_id, .not_found);
    var fields_buffer: auth.FieldsBuffer = undefined;
    const fields = try auth.formFields(context.req, &fields_buffer);
    const typed = forms.typedEmail(fields);
    const form = switch (forms.parseEmail(fields)) {
        .form => |form| form,
        .errors => |errors| return respond(context, reply, party_id, .{ .refused = .{
            .target = .{ .listed = .{ .guest = guest, .by = actor(context) } },
            .shown = refusedEmail(guest, typed, emailProblem(&errors)),
        } }),
    };
    var outcome: core.member_email.Outcome = undefined;
    const args = .{ context, party_id, guest, form.email, &outcome };
    if (db.connect.transaction(context.conn, emailBody, args)) {} else |err| {
        // Another guest took the address between this one's check and its write. Its
        // transaction rolled back, so it changed nothing.
        if (err != error.PG or !db.apply.emailTaken(context.conn)) return err;
        outcome = .email_taken;
    }
    const answer: Answer = switch (outcome) {
        .saved, .unchanged => .{ .changed = .{ .section = .emails, .emails = .{ .saved = true } } },
        .email_taken => .{ .refused = .{ .shown = refusedEmail(guest, typed, .email_taken) } },
        .email_verified => .{ .refused = .{ .shown = refusedEmail(guest, typed, .email_fixed) } },
        .needs_code => .needs_code,
        .not_found => .not_found,
        .round_not_open => .signed_out,
        .round_closed => .round_closed,
    };
    try respond(context, reply, party_id, answer);
}

fn refusedEmail(guest: state.GuestId, typed: []const u8, problem: View.EmailProblem) Shown {
    return .{ .section = .emails, .emails = .{ .row = .{
        .id = guest,
        .email = typed,
        .problem = problem,
    } } };
}

fn emailBody(
    context: *RequestContext,
    party_id: state.PartyId,
    guest: state.GuestId,
    email: core.email_address.EmailAddress,
    outcome: *core.member_email.Outcome,
) !void {
    const party = try loadParty(context, party_id, .change);
    const input: core.member_email.Input = .{
        .by = actor(context),
        .guest = guest,
        .email = email,
        .email_owner = try db.load.emailOwner(context.conn, email),
    };
    const decision = core.member_email.decide(&party, &input, context.now);
    outcome.* = decision.outcome;
    try db.apply.applyAll(context.conn, decision.slice(), &.{});
}

// Answering.

/// Sends what `answer` says. Anything it shows is loaded afresh, after the change committed.
fn respond(
    context: *RequestContext,
    reply: htmx.Reply,
    party_id: ?state.PartyId,
    answer: Answer,
) !void {
    switch (answer) {
        .signed_out => return signedOut(context, reply),
        .not_found => return auth.notFound(context, reply),
        .round_closed => if (reply == .fragment) return refresh(context, 403),
        .needs_code => {},
        .changed => if (reply == .page) return htmx.seeOther(context.res, "/rsvp"),
        .refused => {},
    }
    const loaded = try db.connect.readTransaction(context.conn, loadPage, .{
        context,
        party_id.?,
    });
    const settled = settle(answer, &loaded.party, context.now);
    const shown: Shown, const status: u16 = switch (settled) {
        .signed_out => return signedOut(context, reply),
        .not_found => return auth.notFound(context, reply),
        .round_closed => if (reply == .fragment) return refresh(context, 403) else .{
            .{ .section = .answers },
            403,
        },
        .needs_code => .{ .{ .section = .emails, .emails = .{ .needs_code = true } }, 403 },
        .changed => |shown| .{ shown, 200 },
        .refused => |refused| .{ refused.shown, 422 },
    };
    try render(context, .{ .reply = reply, .status = status, .loaded = &loaded }, shown);
}

/// A form that did not parse is refused for its round, or for an id the party does not have,
/// before its errors are shown, as its decision would have refused it.
fn settle(answer: Answer, party: *const state.Party, now: core.time.Timestamp) Answer {
    if (answer != .refused) return answer;
    const target = answer.refused.target orelse return answer;
    const refusal = rsvp.targetRefusal(party, target, now) orelse return answer;
    return switch (refusal) {
        .round_not_open => .signed_out,
        .round_closed => .round_closed,
        .not_found => .not_found,
        .needs_code => .needs_code,
    };
}

/// Somebody who is not signed in, or whose round has not opened, goes to the landing page.
fn signedOut(context: *RequestContext, reply: htmx.Reply) void {
    switch (reply) {
        .page => htmx.seeOther(context.res, "/"),
        .fragment => htmx.redirect(context.res, "/"),
    }
}

/// htmx reloads the page, which a closed round shows read-only, instead of swapping a section.
fn refresh(context: *RequestContext, status: u16) void {
    context.res.status = status;
    context.res.header("HX-Refresh", "true");
}

// Loading.

/// The party of the session, when it signs its guest in.
fn signedInParty(context: *const RequestContext) ?state.PartyId {
    if (!context.signed_in) return null;
    return context.session.?.party;
}

/// The signed-in guest, and whether a code was accepted for their session.
fn actor(context: *const RequestContext) core.member_email.Actor {
    const session = &context.session.?;
    return .{ .guest = session.guest, .verified = session.verified };
}

fn loadParty(
    context: *RequestContext,
    party_id: state.PartyId,
    intent: db.load.Intent,
) !state.Party {
    const conn = context.conn;
    // A session's guest has a party, and listed guests are never deleted.
    return (try db.load.party(conn, context.scratch, party_id, intent)) orelse
        error.PartyMissing;
}

fn loadPage(context: *RequestContext, party_id: state.PartyId) !Loaded {
    const party = try loadParty(context, party_id, .read);
    const message = (try db.load.partyMessage(context.conn, context.scratch, party_id)) orelse
        return error.PartyMissing;
    return .{ .party = party, .message = message };
}

/// The guest id in the path. One that is not a number gets the same 404 as one the party
/// does not have.
fn pathId(context: *const RequestContext) ?state.GuestId {
    return forms.parseId(context.req.param("id") orelse return null);
}

// Rendering.

const Response = struct {
    reply: htmx.Reply,
    status: u16,
    loaded: *const Loaded,
};

/// The view structs' arrays, on the handler's stack.
const ViewBuffers = struct {
    members: [limits.party_guests_max]View.Member,
    plus_ones: [limits.party_guests_max]View.PlusOne,
    emails: [limits.party_guests_max]View.MemberEmail,
    datetime: [limits.iso_utc_bytes]u8,
    date: [limits.long_date_bytes_max]u8,
};

fn render(context: *RequestContext, response: Response, shown: Shown) !void {
    const res = context.res;
    res.status = response.status;
    res.content_type = .HTML;
    const party = &response.loaded.party;
    const page_state = rsvp.page(party, actor(context), context.now);
    var buffers: ViewBuffers = undefined;
    const answers = answersView(response.loaded, &page_state, shown.answers, &buffers.members);
    const plus_ones = plusOnesView(party, &page_state, shown.plus_ones, &buffers.plus_ones);
    const emails = emailsView(party, &page_state, actor(context), shown.emails, &buffers.emails);
    const w = res.writer();
    switch (response.reply) {
        .fragment => switch (shown.section) {
            .answers => try View.renderAnswers(w, answers),
            .plus_ones => try View.renderPlusOnes(w, plus_ones),
            .emails => try View.renderEmails(w, emails),
        },
        .page => try View.render(w, .{
            .layout = app_module.layout(context.app, "RSVP"),
            .header = .{
                .title = .{ .text = core.event.wedding.title },
                .editable = page_state.editable,
                .rsvp_by = try rsvpBy(party.round, &buffers),
            },
            .answers = answers,
            .plus_ones = if (page_state.plus_ones_shown) plus_ones else null,
            .emails = if (page_state.emails_shown) emails else null,
        }),
    }
}

/// The end of the RSVP-by day, as `<local-time>` shows it, and the date in the event's zone
/// for a browser without the script.
fn rsvpBy(round: state.Round, buffers: *ViewBuffers) !?View.When {
    const closes_at = round.rsvp_closes_at orelse return null;
    var datetime: std.Io.Writer = .fixed(&buffers.datetime);
    try core.time.writeIsoUtc(&datetime, closes_at);
    var date: std.Io.Writer = .fixed(&buffers.date);
    try core.time.writeLongDate(&date, core.time.eventDate(closes_at));
    return .{ .datetime = .{ .text = datetime.buffered() }, .date = .{ .text = date.buffered() } };
}

fn answersView(
    loaded: *const Loaded,
    page_state: *const rsvp.Page,
    shown: AnswersShown,
    buffer: *[limits.party_guests_max]View.Member,
) View.Answers {
    const party = &loaded.party;
    const stale = rsvp.isStaleForm(party, shown.errors);
    const form_problem: ?View.FormProblem = if (stale) .stale else shown.form_problem;
    for (page_state.listedSlice(), buffer[0..page_state.listed_count]) |index, *view| {
        const member = &party.members[index];
        const typed: forms.TypedAnswer = if (shown.typed) |fields|
            forms.typedAnswer(fields, member.id)
        else
            .{ .rsvp = null, .dietary = null };
        view.* = .{
            .id = member.id,
            .name = .{ .text = member.name },
            .rsvp = typed.rsvp orelse member.rsvp,
            .dietary = typed.dietary orelse member.dietary,
            .attendance_problem = choiceProblem(shown.errors, .{ .attendance = member.id }),
            .dietary_problem = choiceProblem(shown.errors, .{ .member_dietary = member.id }),
        };
    }
    const typed_message = if (shown.typed) |fields|
        forms.typedValue(fields, forms.message_field)
    else
        null;
    return .{
        .editable = page_state.editable,
        .members = buffer[0..page_state.listed_count],
        .message = if (typed_message orelse rsvp.leftMessage(loaded.message)) |text|
            .{ .text = text }
        else
            null,
        .message_problem = messageProblem(shown.errors),
        .form_problem = form_problem,
        .saved = shown.saved,
    };
}

fn plusOnesView(
    party: *const state.Party,
    page_state: *const rsvp.Page,
    shown: PlusOnesShown,
    buffer: *[limits.party_guests_max]View.PlusOne,
) View.PlusOnes {
    for (page_state.plusOnesSlice(), buffer[0..page_state.plus_ones_count]) |index, *view| {
        const member = &party.members[index];
        view.* = .{
            .id = member.id,
            .name = .{ .text = member.name },
            .typed_name = .{ .text = member.name },
            .dietary = member.dietary,
            .problem = null,
        };
        const row = shown.row orelse continue;
        if (row.id != member.id) continue;
        view.typed_name = .{ .text = row.typed.name };
        view.dietary = row.typed.dietary;
        view.problem = row.problem;
    }
    const add: ?View.AddPlusOne = if (page_state.can_add_plus_one) .{
        .name = .{ .text = if (shown.add) |typed| typed.name else "" },
        .dietary = if (shown.add) |typed| typed.dietary else .none,
    } else null;
    return .{
        .editable = page_state.editable,
        .plus_ones = buffer[0..page_state.plus_ones_count],
        .add = add,
        .left = page_state.plus_ones_left,
        .add_problem = shown.add_problem,
        .notice = shown.notice,
    };
}

fn emailsView(
    party: *const state.Party,
    page_state: *const rsvp.Page,
    viewer: core.member_email.Actor,
    shown: EmailsShown,
    buffer: *[limits.party_guests_max]View.MemberEmail,
) View.Emails {
    for (page_state.emailsSlice(), buffer[0..page_state.emails_count]) |index, *view| {
        const member = &party.members[index];
        view.* = .{
            .id = member.id,
            .name = .{ .text = member.name },
            .status = core.member_email.status(member),
            .email = .{ .text = if (member.email) |*email| email.slice() else "" },
            .problem = null,
        };
        const row = shown.row orelse continue;
        if (row.id != member.id) continue;
        view.email = .{ .text = row.email };
        view.problem = row.problem;
    }
    // The address the viewer's code goes to: their own, which they already see in their row.
    var confirm: ?View.Confirm = null;
    if (page_state.confirm_shown) {
        confirm = .{ .email = null };
        if (party.member(viewer.guest)) |own| {
            if (own.email) |*email| confirm.?.email = .{ .text = email.slice() };
        }
    }
    return .{
        .members = buffer[0..page_state.emails_count],
        .saved = shown.saved,
        .confirm = confirm,
        .needs_code = shown.needs_code,
    };
}

// Parse errors, as the page words them.

fn typedPlusOne(fields: []const forms.Field) Typed {
    return .{
        .name = forms.typedValue(fields, forms.name_field) orelse "",
        .dietary = forms.typedEnum(state.Dietary, fields, forms.dietary_field) orelse .none,
    };
}

fn choiceProblem(
    errors: []const forms.FieldError,
    field: forms.FieldName,
) ?View.ChoiceProblem {
    for (errors) |found| {
        if (!std.meta.eql(found.field, field)) continue;
        return switch (found.problem) {
            .missing => .unanswered,
            .repeated, .empty, .too_long, .invalid, .too_many => .invalid,
        };
    }
    return null;
}

fn messageProblem(errors: []const forms.FieldError) ?View.MessageProblem {
    for (errors) |found| {
        if (found.field != .message) continue;
        return switch (found.problem) {
            .too_long => .too_long,
            .repeated, .empty, .invalid, .too_many => .invalid,
            // Only a hand-made form leaves the field out, and the form problem says so.
            .missing => null,
        };
    }
    return null;
}

/// The first problem of a plus-one form, its name's before its dietary need's.
fn plusOneProblem(errors: *const forms.Errors) View.PlusOneProblem {
    for (errors.slice()) |found| {
        if (found.field != .name) continue;
        return switch (found.problem) {
            .missing, .empty => .name_empty,
            .too_long => .name_too_long,
            .repeated, .invalid, .too_many => .name_invalid,
        };
    }
    return .dietary_invalid;
}

fn emailProblem(errors: *const forms.Errors) View.EmailProblem {
    for (errors.slice()) |found| {
        if (found.field != .email) continue;
        return switch (found.problem) {
            .missing, .empty => .email_empty,
            .too_long => .email_too_long,
            .repeated, .invalid, .too_many => .email_invalid,
        };
    }
    // An email form's only field is the email.
    unreachable;
}
