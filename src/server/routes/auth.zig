//! The sign-in routes: an invite link shown and claimed, a code requested and entered, and
//! logging out. Each is parse, load, decide, apply, render. Every rule is in core; what is
//! left here is which panel and status each outcome gets.

const std = @import("std");
const httpz = @import("httpz");
const core = @import("core");
const views = @import("views");
const db = @import("db");
const app_module = @import("../app.zig");
const htmx = @import("../htmx.zig");
const public = @import("public.zig");

const forms = core.forms;
const limits = core.limits;
const login_rules = core.login;
const token = core.token;
const Action = core.actions.Action;
const EmailAddress = core.email_address.EmailAddress;
const RequestContext = app_module.RequestContext;
const Panel = views.auth.Panel;

/// `GET /i/:token`. It changes nothing and locks nothing, however often a message app fetches
/// it. A link that works for nobody and one whose round has not opened get the same 404.
pub fn invite(context: *RequestContext) !void {
    const invite_token = inviteToken(context) orelse return notFound(context, .page);
    const conn = context.conn;
    const guest = try db.connect.readTransaction(conn, db.load.claimGuest, .{
        conn,
        context.scratch,
        invite_token,
        db.load.Intent.read,
    });
    var action_buffer: ActionBuffer = undefined;
    switch (core.claim.decideView(guest, context.now)) {
        .not_found => return notFound(context, .page),
        .already_set_up => {
            context.guest = guest.?.id;
            try public.renderPage(context, .{ .reply = .page, .status = 200, .panel = signIn(.{
                .intro = .already_set_up,
                .email = "",
                .problem = null,
            }) });
        },
        .invitation => |invitation| {
            context.guest = guest.?.id;
            try public.renderPage(context, .{ .reply = .page, .status = 200, .panel = .{
                .invitation = .{
                    .name = .{ .text = invitation.name },
                    .action = .{ .text = actionPath(&action_buffer, invite_token) },
                    .email = .{ .text = "" },
                    .problem = null,
                },
            } });
        },
    }
}

/// What `claimBody` loaded and decided, kept when its transaction fails.
const Claim = struct {
    state: core.claim.State,
    decision: core.claim.Decision,
};

/// `POST /i/:token`: attaches the email, signs the guest in and queues the confirmation.
pub fn claim(context: *RequestContext) !void {
    const reply = htmx.reply(context.req);
    const invite_token = inviteToken(context) orelse return notFound(context, reply);
    var fields_buffer: FieldsBuffer = undefined;
    const fields = try formFields(context.req, &fields_buffer);
    const form = switch (forms.parseEmail(fields)) {
        .form => |form| form,
        .errors => |errors| return claimRefused(context, .{
            .reply = reply,
            .invite_token = invite_token,
            .typed = typedEmail(fields),
            .problem = invitationProblem(emailProblem(&errors)),
        }),
    };
    const conn = context.conn;
    var result: Claim = undefined;
    var outcome: core.claim.Outcome = undefined;
    if (db.connect.transaction(conn, claimBody, .{ context, invite_token, form.email, &result })) {
        outcome = result.decision.outcome;
    } else |err| {
        // Another guest claimed the address between this one's check and its write.
        if (err != error.PG or !db.apply.emailTaken(conn)) return err;
        outcome = .email_taken;
    }
    // A link that works for nobody logs no guest, as its GET does.
    if (outcome != .not_found) {
        if (result.state.guest) |guest| context.guest = guest.id;
    }
    var action_buffer: ActionBuffer = undefined;
    const invitation: InvitationText = .{
        .name = if (result.state.guest) |guest| guest.name else "",
        .action = actionPath(&action_buffer, invite_token),
        .email = form.email.slice(),
    };
    switch (outcome) {
        .claimed => |session_token| {
            try setSessionCookie(context, session_token);
            switch (reply) {
                .page => return htmx.seeOther(context.res, "/"),
                .fragment => htmx.replaceUrl(context.res, "/"),
            }
            try public.renderPage(context, .{ .reply = reply, .status = 200, .panel = .signed_in });
        },
        .not_found => try notFound(context, reply),
        .already_set_up => try renderClaimSignIn(context, reply),
        .email_taken => try renderInvitation(context, reply, 422, invitation, .email_taken),
        .rate_limited => try renderInvitation(context, reply, 429, invitation, .rate_limited),
    }
}

fn claimBody(
    context: *RequestContext,
    invite_token: token.InviteToken,
    email: EmailAddress,
    result: *Claim,
) !void {
    const conn = context.conn;
    const request = context.emailRequest(email);
    result.state = try db.load.claimState(conn, context.scratch, invite_token, request, .change);
    const input: core.claim.Input = .{ .email = email, .ip = request.ip };
    result.decision = core.claim.decide(&result.state, &input, context.now, &context.random);
    var emails: Emails = .{};
    const taken = result.decision.slice();
    try db.apply.applyAll(conn, taken, try emails.render(context, taken));
}

const ClaimRefusal = struct {
    reply: htmx.Reply,
    invite_token: token.InviteToken,
    typed: []const u8,
    problem: views.auth.InvitationProblem,
};

/// A claim whose form was refused: the link's page again, as `GET` would show it, with the
/// problem. The guest is loaded only to show their name, so it locks nothing.
fn claimRefused(context: *RequestContext, refusal: ClaimRefusal) !void {
    const conn = context.conn;
    const guest = try db.connect.readTransaction(conn, db.load.claimGuest, .{
        conn,
        context.scratch,
        refusal.invite_token,
        db.load.Intent.read,
    });
    var action_buffer: ActionBuffer = undefined;
    switch (core.claim.decideView(guest, context.now)) {
        .not_found => return notFound(context, refusal.reply),
        .already_set_up => {
            context.guest = guest.?.id;
            return renderClaimSignIn(context, refusal.reply);
        },
        .invitation => |invitation| {
            context.guest = guest.?.id;
            return renderInvitation(context, refusal.reply, 422, .{
                .name = invitation.name,
                .action = actionPath(&action_buffer, refusal.invite_token),
                .email = refusal.typed,
            }, refusal.problem);
        },
    }
}

const InvitationText = struct {
    name: []const u8,
    action: []const u8,
    email: []const u8,
};

fn renderInvitation(
    context: *RequestContext,
    reply: htmx.Reply,
    status: u16,
    text: InvitationText,
    problem: views.auth.InvitationProblem,
) !void {
    try public.renderPage(context, .{ .reply = reply, .status = status, .panel = .{
        .invitation = .{
            .name = .{ .text = text.name },
            .action = .{ .text = text.action },
            .email = .{ .text = text.email },
            .problem = problem,
        },
    } });
}

/// The invitation is set up already. The page never shows its email.
fn renderClaimSignIn(context: *RequestContext, reply: htmx.Reply) !void {
    try public.renderPage(context, .{ .reply = reply, .status = 409, .panel = signIn(.{
        .intro = .already_set_up,
        .email = "",
        .problem = null,
    }) });
}

/// What `loginBody` loaded and decided.
const CodeRequest = struct {
    state: login_rules.RequestState,
    decision: login_rules.RequestDecision,
};

/// `POST /login`: a code for a known email, sent by the outbox. A plain form gets the page with
/// the code form, not a 303, because no `GET` route shows that form. Reloading it posts again,
/// and the per-email limit counts that request like any other.
pub fn login(context: *RequestContext) !void {
    const reply = htmx.reply(context.req);
    var fields_buffer: FieldsBuffer = undefined;
    const fields = try formFields(context.req, &fields_buffer);
    const form = switch (forms.parseEmail(fields)) {
        .form => |form| form,
        .errors => |errors| return renderSignIn(context, reply, .{
            .intro = .returning,
            .email = typedEmail(fields),
            .problem = signInProblem(emailProblem(&errors)),
        }),
    };
    const conn = context.conn;
    var result: CodeRequest = undefined;
    try db.connect.transaction(conn, loginBody, .{ context, form.email, &result });
    if (result.state.guest) |guest| context.guest = guest.id;
    const email = form.email.slice();
    switch (result.decision.outcome) {
        .code_sent => try public.renderPage(context, .{
            .reply = reply,
            .status = 200,
            .panel = codePanel(email, null),
        }),
        .unknown_email => try renderSignIn(context, reply, .{
            .intro = .returning,
            .email = email,
            .problem = .unknown_email,
        }),
        .rate_limited => try renderSignIn(context, reply, .{
            .intro = .returning,
            .email = email,
            .problem = .rate_limited,
        }),
    }
}

fn loginBody(context: *RequestContext, email: EmailAddress, result: *CodeRequest) !void {
    const conn = context.conn;
    const request = context.emailRequest(email);
    result.state = try db.load.requestState(conn, request, .change);
    const input: login_rules.RequestInput = .{ .email = email, .ip = request.ip };
    result.decision = login_rules.decideRequest(
        &result.state,
        &input,
        context.now,
        context.secrets(),
    );
    var emails: Emails = .{};
    const taken = result.decision.slice();
    try db.apply.applyAll(conn, taken, try emails.render(context, taken));
}

/// What `codeBody` loaded and decided.
const CodeEntry = struct {
    state: login_rules.CodeState,
    decision: login_rules.CodeDecision,
};

/// `POST /login/code`: a verified session for the right code, and on to the RSVP.
pub fn code(context: *RequestContext) !void {
    const reply = htmx.reply(context.req);
    var fields_buffer: FieldsBuffer = undefined;
    const fields = try formFields(context.req, &fields_buffer);
    const form = switch (forms.parseCode(fields)) {
        .form => |form| form,
        .errors => |errors| return codeRefused(context, reply, fields, &errors),
    };
    const conn = context.conn;
    var result: CodeEntry = undefined;
    try db.connect.transaction(conn, codeBody, .{ context, &form, &result });
    if (result.state.guest) |guest| context.guest = guest.id;
    const email = form.email.slice();
    const problem: views.auth.SignInProblem = switch (result.decision.outcome) {
        .signed_in => |session_token| {
            try setSessionCookie(context, session_token);
            switch (reply) {
                .page => htmx.seeOther(context.res, "/rsvp"),
                .fragment => htmx.redirect(context.res, "/rsvp"),
            }
            return;
        },
        .wrong_code => return public.renderPage(context, .{
            .reply = reply,
            .status = 422,
            .panel = codePanel(email, .wrong_code),
        }),
        .too_many_attempts => .too_many_attempts,
        .expired => .code_expired,
        .no_code => .no_code,
        .unknown_email => .unknown_email,
    };
    try renderSignIn(context, reply, .{ .intro = .returning, .email = email, .problem = problem });
}

fn codeBody(context: *RequestContext, form: *const forms.CodeForm, result: *CodeEntry) !void {
    const conn = context.conn;
    result.state = try db.load.codeState(conn, form.email, .change);
    result.decision = login_rules.decideCode(
        &result.state,
        form,
        context.now,
        context.secrets(),
    );
    // Entering a code queues no email.
    try db.apply.applyAll(conn, result.decision.slice(), &.{});
}

/// A code form that did not parse: the sign-in form for a bad email, which only a hand-made
/// request sends, or the code form again for a code that is not six digits.
fn codeRefused(
    context: *RequestContext,
    reply: htmx.Reply,
    fields: []const forms.Field,
    errors: *const forms.Errors,
) !void {
    if (emailProblemOrNull(errors)) |problem| return renderSignIn(context, reply, .{
        .intro = .returning,
        .email = typedEmail(fields),
        .problem = signInProblem(problem),
    });
    try public.renderPage(context, .{
        .reply = reply,
        .status = 422,
        .panel = codePanel(typedEmail(fields), .code_invalid),
    });
}

/// `POST /logout`: revokes the cookie's session and no other, and clears the cookie.
pub fn logout(context: *RequestContext) !void {
    const found: ?*const login_rules.Session = if (context.session) |*session| session else null;
    const decision = login_rules.decideLogout(found, context.now);
    const conn = context.conn;
    // A transaction of its own: it writes the session's row without the guest's, so it may take
    // no other lock.
    if (decision.actions_count > 0) {
        try db.connect.transaction(conn, db.apply.applyAll, .{ conn, decision.slice(), &.{} });
    }
    try clearSessionCookie(context);
    switch (htmx.reply(context.req)) {
        .page => htmx.seeOther(context.res, "/"),
        .fragment => try public.renderPage(context, .{
            .reply = .fragment,
            .status = 200,
            .panel = signIn(.{ .intro = .returning, .email = "", .problem = null }),
        }),
    }
}

// Rendering.

const SignInText = struct {
    intro: views.auth.SignIn.Intro,
    email: []const u8,
    problem: ?views.auth.SignInProblem,
};

fn signIn(text: SignInText) Panel {
    return .{ .sign_in = .{
        .intro = text.intro,
        .email = .{ .text = text.email },
        .problem = text.problem,
    } };
}

fn renderSignIn(context: *RequestContext, reply: htmx.Reply, text: SignInText) !void {
    const problem = text.problem.?;
    const status: u16 = switch (problem) {
        .rate_limited => 429,
        .email_empty,
        .email_too_long,
        .email_invalid,
        .unknown_email,
        .code_expired,
        .no_code,
        .too_many_attempts,
        => 422,
    };
    try public.renderPage(context, .{ .reply = reply, .status = status, .panel = signIn(text) });
}

fn codePanel(email: []const u8, problem: ?views.auth.CodeProblem) Panel {
    return .{ .code = .{
        .email = .{ .text = email },
        .minutes = @intCast(@divExact(login_rules.code_lifetime_us, std.time.us_per_min)),
        .problem = problem,
    } };
}

/// The 404 page. An htmx request is told to reload, so the page it lands on is the same 404 a
/// `GET` gets, instead of a page inside the form's section.
fn notFound(context: *RequestContext, reply: htmx.Reply) !void {
    switch (reply) {
        .page => try app_module.renderNotFound(context.app, context.res),
        .fragment => {
            context.res.status = 404;
            context.res.header("HX-Refresh", "true");
        },
    }
}

/// `/i/` and a token, the invitation form's action.
const ActionBuffer = [3 + token.invite_token_text_bytes]u8;

fn actionPath(buffer: *ActionBuffer, invite_token: token.InviteToken) []const u8 {
    buffer[0..3].* = "/i/".*;
    buffer[3..].* = invite_token.text;
    return buffer;
}

// Parsing.

fn inviteToken(context: *const RequestContext) ?token.InviteToken {
    return token.parseInviteToken(context.req.param("token") orelse return null);
}

const FieldsBuffer = [limits.form_fields_max]forms.Field;

/// The form's fields, as http.zig read them, which stops at `max_form_count`. A body that does
/// not decode, such as one with `%zz` in it, is a form with no fields: the guest gets the same
/// refusal as for an empty form. Running out of memory is the server's failure, a 500.
fn formFields(req: *httpz.Request, buffer: *FieldsBuffer) ![]const forms.Field {
    const data = req.formData() catch |err| switch (err) {
        error.InvalidEscapeSequence => return buffer[0..0],
        error.OutOfMemory => return err,
    };
    const count = @min(data.len, buffer.len);
    for (buffer[0..count], data.keys[0..count], data.values[0..count]) |*field, name, value| {
        field.* = .{ .name = name, .value = value };
    }
    return buffer[0..count];
}

/// What was typed in the email field, to put back in the form. Empty when it was not sent
/// once.
fn typedEmail(fields: []const forms.Field) []const u8 {
    var found: ?[]const u8 = null;
    for (fields) |field| {
        if (!std.mem.eql(u8, field.name, forms.email_field)) continue;
        if (found != null) return "";
        found = field.value;
    }
    const typed = found orelse return "";
    return typed[0..@min(typed.len, limits.email_bytes_max)];
}

const EmailProblem = enum { empty, too_long, invalid };

fn emailProblemOrNull(errors: *const forms.Errors) ?EmailProblem {
    for (errors.slice()) |found| {
        if (found.field != .email) continue;
        return switch (found.problem) {
            .missing, .empty => .empty,
            .too_long => .too_long,
            .repeated, .invalid, .too_many => .invalid,
        };
    }
    return null;
}

/// The problem with the email of a form that has only an email.
fn emailProblem(errors: *const forms.Errors) EmailProblem {
    return emailProblemOrNull(errors).?;
}

fn invitationProblem(problem: EmailProblem) views.auth.InvitationProblem {
    return switch (problem) {
        .empty => .email_empty,
        .too_long => .email_too_long,
        .invalid => .email_invalid,
    };
}

fn signInProblem(problem: EmailProblem) views.auth.SignInProblem {
    return switch (problem) {
        .empty => .email_empty,
        .too_long => .email_too_long,
        .invalid => .email_invalid,
    };
}

// The session cookie.

const session_lifetime_s: i32 = @intCast(@divExact(
    login_rules.session_lifetime_us,
    std.time.us_per_s,
));

fn setSessionCookie(context: *RequestContext, session_token: token.SessionToken) !void {
    try context.res.setCookie(app_module.session_cookie, session_token.slice(), .{
        .path = "/",
        .max_age = session_lifetime_s,
        .http_only = true,
        .secure = context.app.config.cookie_secure,
        .same_site = .lax,
    });
}

fn clearSessionCookie(context: *RequestContext) !void {
    try context.res.setCookie(app_module.session_cookie, "", .{
        .path = "/",
        .max_age = 0,
        .http_only = true,
        .secure = context.app.config.cookie_secure,
        .same_site = .lax,
    });
}

// Emails.

/// The subject and bodies of each email a decision queues, rendered into the request scratch.
const Emails = struct {
    texts: [limits.emails_per_decision_max]db.apply.EmailText = undefined,
    count: usize = 0,

    fn render(
        emails: *Emails,
        context: *RequestContext,
        taken: []const Action,
    ) ![]const db.apply.EmailText {
        for (taken) |*action| {
            if (action.* != .queue_email) continue;
            emails.texts[emails.count] = try renderEmail(context, &action.queue_email);
            emails.count += 1;
        }
        return emails.texts[0..emails.count];
    }
};

fn renderEmail(
    context: *RequestContext,
    queued: *const @FieldType(Action, "queue_email"),
) !db.apply.EmailText {
    const scratch = context.scratch;
    var text_w: std.Io.Writer = .fixed(try scratch.alloc(u8, limits.email_text_bytes_max));
    var html_w: std.Io.Writer = .fixed(try scratch.alloc(u8, limits.email_html_bytes_max));
    const bodies: views.email.Bodies = .{ .text = &text_w, .html = &html_w };
    const subject = switch (queued.kind) {
        .claim_confirmation => subject: {
            try renderConfirmation(context, bodies);
            break :subject views.email.claim_confirmation_subject;
        },
        .login_code => subject: {
            views.email.renderLoginCode(bodies, .{
                .code = .{ .text = queued.code.?.slice() },
                .minutes = @intCast(@divExact(login_rules.code_lifetime_us, std.time.us_per_min)),
            }) catch return error.EmailTooLong;
            break :subject views.email.login_code_subject;
        },
    };
    return .{ .subject = subject, .text = text_w.buffered(), .html = html_w.buffered() };
}

fn renderConfirmation(context: *RequestContext, bodies: views.email.Bodies) !void {
    const scratch = context.scratch;
    const base_url = context.app.config.base_url;
    const buffer = try scratch.create([views.landing.save_the_date_bytes_max]u8);
    const save_the_date = views.landing.saveTheDate(&core.event.wedding, buffer) catch
        return error.EmailTooLong;
    views.email.renderClaimConfirmation(bodies, .{
        .save_the_date = save_the_date,
        .calendar_url = .{ .text = try std.mem.concat(scratch, u8, &.{
            base_url,
            "/save-the-date.ics",
        }) },
        .site_url = .{ .text = try std.mem.concat(scratch, u8, &.{ base_url, "/" }) },
    }) catch return error.EmailTooLong;
}
