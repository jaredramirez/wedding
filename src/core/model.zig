//! The whole state in memory, and the second interpreter of actions after `db/apply.zig`.
//! It is plain enough to read, so running both on the same actions checks the SQL against
//! it, and the model test runs every decision against it.
//!
//! Ids are slot numbers from 1, as Postgres numbers a fresh table's identity column, and a
//! removed plus-one keeps its slot, as a deleted row keeps its id. The loaders below return
//! what `db/load.zig` returns for the same question. The model asserts every constraint the
//! schema enforces, since core must never produce an action the database would refuse.

const std = @import("std");
const assert = std.debug.assert;
const actions = @import("actions.zig");
const claim = @import("claim.zig");
const forms = @import("forms.zig");
const import_plan = @import("import_plan.zig");
const limits = @import("limits.zig");
const login = @import("login.zig");
const operator = @import("operator.zig");
const outbox = @import("outbox.zig");
const rate_limit = @import("rate_limit.zig");
const state = @import("state.zig");
const time = @import("time.zig");
const token = @import("token.zig");
const EmailAddress = @import("email_address.zig").EmailAddress;
const Phone = @import("phone.zig").Phone;

const Action = actions.Action;
const GuestId = state.GuestId;
const PartyId = state.PartyId;
const RoundId = state.RoundId;
const Timestamp = time.Timestamp;

/// Text the model keeps a copy of, since an action's text points into a request.
fn Text(comptime bytes_max: u16) type {
    return struct {
        bytes: [bytes_max]u8,
        len: u16,

        const Self = @This();

        fn from(text: []const u8) Self {
            assert(text.len <= bytes_max);
            var result: Self = .{ .bytes = undefined, .len = @intCast(text.len) };
            @memcpy(result.bytes[0..text.len], text);
            return result;
        }

        pub fn slice(text: *const Self) []const u8 {
            return text.bytes[0..text.len];
        }
    };
}

pub const Round = struct {
    name: Text(limits.label_bytes_max),
    dates: state.Round,
};

pub const Party = struct {
    label: Text(limits.label_bytes_max),
    round: RoundId,
    max_plus_ones: u8,
    message: Text(limits.message_bytes_max),
    rsvp_updated_at: ?Timestamp,
};

pub const Guest = struct {
    party: PartyId,
    name: Text(limits.name_bytes_max),
    is_plus_one: bool,
    invited_by: ?state.Inviter,
    phone: ?Phone,
    invite_token: ?token.InviteToken,
    invite_sent_at: ?Timestamp,
    email: ?EmailAddress,
    email_verified_at: ?Timestamp,
    rsvp: state.Rsvp,
    dietary: state.Dietary,
    /// A removed plus-one: the row is gone, and its id is not used again.
    removed: bool,
};

pub const Session = struct {
    guest: GuestId,
    token_hash: token.Hash,
    verified: bool,
    created_at: Timestamp,
    expires_at: Timestamp,
    revoked_at: ?Timestamp,
    last_seen_at: Timestamp,
};

pub const LoginCode = struct {
    guest: GuestId,
    code_hash: token.Hash,
    attempts: u8,
    created_at: Timestamp,
    expires_at: Timestamp,
    consumed_at: ?Timestamp,
};

pub const Email = struct {
    kind: state.EmailKind,
    to: EmailAddress,
    requested_ip: Text(limits.ip_bytes_max),
    /// The code a login code email holds, which the shell renders into its body.
    code: ?token.LoginCode,
    created_at: Timestamp,
    attempts: u32,
    last_error: Text(limits.outbox_error_bytes_max),
    provider_id: Text(limits.provider_id_bytes_max),
    sent_at: ?Timestamp,
};

pub const Model = struct {
    rounds: [limits.rounds_max]Round,
    parties: [limits.parties_max]Party,
    guests: [limits.guests_max]Guest,
    sessions: [limits.model_sessions_max]Session,
    login_codes: [limits.model_login_codes_max]LoginCode,
    emails: [limits.model_outbox_rows_max]Email,
    rounds_count: u16,
    parties_count: u16,
    guests_count: u16,
    sessions_count: u16,
    login_codes_count: u16,
    emails_count: u16,

    /// Empties `model`, which is too large to return by value.
    pub fn reset(model: *Model) void {
        model.rounds_count = 0;
        model.parties_count = 0;
        model.guests_count = 0;
        model.sessions_count = 0;
        model.login_codes_count = 0;
        model.emails_count = 0;
    }

    pub fn round(model: *Model, id: RoundId) *Round {
        return &model.rounds[slot(id, model.rounds_count)];
    }

    pub fn party(model: *Model, id: PartyId) *Party {
        return &model.parties[slot(id, model.parties_count)];
    }

    pub fn guest(model: *Model, id: GuestId) *Guest {
        const found = &model.guests[slot(id, model.guests_count)];
        assert(!found.removed);
        return found;
    }

    pub fn loginCode(model: *Model, id: state.LoginCodeId) *LoginCode {
        return &model.login_codes[slot(id, model.login_codes_count)];
    }

    pub fn applyAll(model: *Model, taken: []const Action) void {
        for (taken) |*action| model.apply(action);
    }

    pub fn apply(model: *Model, action: *const Action) void {
        switch (action.*) {
            .set_email => |payload| model.setEmail(payload.guest, payload.email),
            .clear_email => |payload| model.clearEmail(payload.guest),
            .verify_email => |payload| model.verifyEmail(payload),
            .create_session => |payload| model.createSession(payload),
            .revoke_unverified_sessions => |payload| model.revokeSessions(.{
                .guest = payload.guest,
                .at = payload.at,
                .verified_too = false,
            }),
            .revoke_sessions => |payload| model.revokeSessions(.{
                .guest = payload.guest,
                .at = payload.at,
                .verified_too = true,
            }),
            .revoke_session => |payload| model.revokeSession(payload),
            .mark_session_seen => |payload| model.markSessionSeen(payload),
            .create_login_code => |payload| model.createLoginCode(payload),
            .record_code_attempt => |payload| model.recordCodeAttempt(payload.code),
            .consume_login_code => |payload| model.consumeLoginCode(payload),
            .end_login_codes => |payload| model.endLoginCodes(payload),
            .queue_email => |payload| model.queueEmail(payload),
            .claim_email => |payload| model.claimEmail(payload),
            .mark_email_sent => |payload| model.markEmailSent(payload),
            .record_email_failure => |payload| model.recordEmailFailure(payload),
            .set_aside_email => |payload| model.setAsideEmail(payload),
            .record_provider_failure => |payload| model.recordProviderFailure(payload),
            .retry_email => |payload| model.retryEmail(payload),
            .set_answer => |payload| model.setAnswer(payload),
            .set_party_message => |payload| model.party(
                payload.party,
            ).message = .from(payload.message),
            .mark_party_answered => |payload| model.party(
                payload.party,
            ).rsvp_updated_at = payload.at,
            .add_plus_one => |payload| model.addPlusOne(payload),
            .update_plus_one => |payload| model.updatePlusOne(payload),
            .remove_plus_one => |payload| model.plusOne(payload.guest).removed = true,
            .create_round => |payload| model.createRound(payload.name),
            .set_round_dates => |payload| model.round(payload.round).dates = .{
                .opens_at = payload.opens_at,
                .rsvp_closes_at = payload.rsvp_closes_at,
            },
            .create_party => |payload| model.createParty(payload),
            .set_party_round => |payload| model.party(
                payload.party,
            ).round = model.findRound(payload.round_name).?,
            .set_party_max_plus_ones => |payload| model.party(
                payload.party,
            ).max_plus_ones = payload.max_plus_ones,
            .create_guest => |payload| model.createGuest(payload),
            .set_guest_name => |payload| model.setGuestName(payload),
            .set_guest_phone => |payload| model.listed(payload.guest).phone = payload.phone,
            .set_guest_inviter => |payload| model.listed(
                payload.guest,
            ).invited_by = payload.invited_by,
            .set_invite_token => |payload| model.setInviteToken(payload),
            .mark_invite_sent => |payload| model.listed(payload.guest).invite_sent_at = payload.at,
            .clear_invite_sent => |payload| model.listed(payload.guest).invite_sent_at = null,
        }
    }

    fn listed(model: *Model, id: GuestId) *Guest {
        const found = model.guest(id);
        assert(!found.is_plus_one);
        return found;
    }

    fn plusOne(model: *Model, id: GuestId) *Guest {
        const found = model.guest(id);
        assert(found.is_plus_one);
        return found;
    }

    fn setEmail(model: *Model, id: GuestId, email: EmailAddress) void {
        const found = model.listed(id);
        // `guests.email` is unique, and a verified email is fixed.
        if (model.emailOwner(email)) |owner| assert(owner == id);
        assert(found.email_verified_at == null);
        found.email = email;
    }

    fn clearEmail(model: *Model, id: GuestId) void {
        const found = model.listed(id);
        found.email = null;
        found.email_verified_at = null;
    }

    fn verifyEmail(model: *Model, payload: @FieldType(Action, "verify_email")) void {
        const found = model.listed(payload.guest);
        assert(found.email != null);
        assert(found.email_verified_at == null);
        found.email_verified_at = payload.at;
    }

    fn createSession(model: *Model, payload: @FieldType(Action, "create_session")) void {
        assert(model.guest(payload.guest).email != null);
        assert(model.findSession(payload.token_hash) == null); // `sessions.token_hash` is unique.
        assert(model.sessions_count < model.sessions.len);
        model.sessions[model.sessions_count] = .{
            .guest = payload.guest,
            .token_hash = payload.token_hash,
            .verified = payload.verified,
            .created_at = payload.created_at,
            .expires_at = payload.expires_at,
            .revoked_at = null,
            .last_seen_at = payload.created_at,
        };
        model.sessions_count += 1;
    }

    const Revoke = struct { guest: GuestId, at: Timestamp, verified_too: bool };

    fn revokeSessions(model: *Model, revoke: Revoke) void {
        for (model.sessions[0..model.sessions_count]) |*session| {
            if (session.guest != revoke.guest or session.revoked_at != null) continue;
            if (session.verified and !revoke.verified_too) continue;
            session.revoked_at = revoke.at;
        }
    }

    fn revokeSession(model: *Model, payload: @FieldType(Action, "revoke_session")) void {
        const found = &model.sessions[slot(payload.session, model.sessions_count)];
        assert(found.revoked_at == null);
        found.revoked_at = payload.at;
    }

    fn markSessionSeen(model: *Model, payload: @FieldType(Action, "mark_session_seen")) void {
        const found = &model.sessions[slot(payload.session, model.sessions_count)];
        assert(found.last_seen_at.before(payload.at));
        found.last_seen_at = payload.at;
    }

    fn createLoginCode(model: *Model, payload: @FieldType(Action, "create_login_code")) void {
        assert(model.guest(payload.guest).email != null);
        assert(model.login_codes_count < model.login_codes.len);
        model.login_codes[model.login_codes_count] = .{
            .guest = payload.guest,
            .code_hash = payload.code_hash,
            .attempts = 0,
            .created_at = payload.created_at,
            .expires_at = payload.expires_at,
            .consumed_at = null,
        };
        model.login_codes_count += 1;
    }

    fn recordCodeAttempt(model: *Model, id: state.LoginCodeId) void {
        const code = model.loginCode(id);
        assert(code.attempts < limits.login_code_attempts_max);
        code.attempts += 1;
    }

    fn consumeLoginCode(model: *Model, payload: @FieldType(Action, "consume_login_code")) void {
        const code = model.loginCode(payload.code);
        assert(code.consumed_at == null);
        code.consumed_at = payload.at;
    }

    fn endLoginCodes(model: *Model, payload: @FieldType(Action, "end_login_codes")) void {
        for (model.login_codes[0..model.login_codes_count]) |*code| {
            if (code.guest != payload.guest or code.consumed_at != null) continue;
            if (payload.at.before(code.expires_at)) code.expires_at = payload.at;
        }
    }

    fn queueEmail(model: *Model, payload: @FieldType(Action, "queue_email")) void {
        assert((payload.kind == .login_code) == (payload.code != null));
        assert(model.emails_count < model.emails.len);
        model.emails[model.emails_count] = .{
            .kind = payload.kind,
            .to = payload.to,
            .requested_ip = .from(payload.requested_ip),
            .code = payload.code,
            .created_at = payload.at,
            .attempts = 0,
            .last_error = .from(""),
            .provider_id = .from(""),
            .sent_at = null,
        };
        model.emails_count += 1;
    }

    fn outboxRow(model: *Model, id: state.OutboxId) *Email {
        return &model.emails[slot(id, model.emails_count)];
    }

    // The worker's actions change only an unsent row, so a row is never marked sent twice.

    fn claimEmail(model: *Model, payload: @FieldType(Action, "claim_email")) void {
        const found = model.outboxRow(payload.email);
        assert(found.sent_at == null);
        assert(found.attempts == payload.attempts);
        found.attempts += 1;
    }

    fn markEmailSent(model: *Model, payload: @FieldType(Action, "mark_email_sent")) void {
        const found = model.outboxRow(payload.email);
        assert(found.sent_at == null);
        found.sent_at = payload.at;
        found.provider_id = .from(payload.provider_id);
        found.last_error = .from("");
    }

    fn recordEmailFailure(model: *Model, payload: @FieldType(Action, "record_email_failure")) void {
        const found = model.outboxRow(payload.email);
        assert(found.sent_at == null);
        found.last_error = .from(payload.last_error);
    }

    fn setAsideEmail(model: *Model, payload: @FieldType(Action, "set_aside_email")) void {
        const found = model.outboxRow(payload.email);
        assert(found.sent_at == null);
        var buffer: [limits.outbox_error_bytes_max]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buffer);
        // `outbox.writeSetAside`'s longest text fits, as a comptime block there checks.
        outbox.writeSetAside(&w, payload.reason) catch unreachable;
        found.attempts = limits.outbox_attempts_max;
        found.last_error = .from(w.buffered());
    }

    fn recordProviderFailure(
        model: *Model,
        payload: @FieldType(Action, "record_provider_failure"),
    ) void {
        const found = model.outboxRow(payload.email);
        assert(found.sent_at == null);
        assert(found.attempts == payload.attempts);
        var buffer: [limits.outbox_error_bytes_max]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buffer);
        // `provider_failure_text_bytes_max` leaves room for the prefix.
        outbox.writeProviderFailure(&w, payload.failure, payload.text) catch unreachable;
        found.attempts -= 1;
        found.last_error = .from(w.buffered());
    }

    fn retryEmail(model: *Model, payload: @FieldType(Action, "retry_email")) void {
        const found = model.outboxRow(payload.email);
        assert(found.sent_at == null);
        assert(found.attempts == payload.attempts);
        found.attempts = 0;
        found.last_error = .from("");
    }

    fn setAnswer(model: *Model, payload: @FieldType(Action, "set_answer")) void {
        const found = model.listed(payload.guest);
        found.rsvp = payload.rsvp;
        found.dietary = payload.dietary;
    }

    fn addPlusOne(model: *Model, payload: @FieldType(Action, "add_plus_one")) void {
        assert(forms.isParsedName(payload.name));
        _ = model.party(payload.party);
        model.appendGuest(.{
            .party = payload.party,
            .name = .from(payload.name),
            .is_plus_one = true,
            .invited_by = null,
            .phone = null,
            .invite_token = null,
            .invite_sent_at = null,
            .email = null,
            .email_verified_at = null,
            .rsvp = .yes,
            .dietary = payload.dietary,
            .removed = false,
        });
    }

    fn updatePlusOne(model: *Model, payload: @FieldType(Action, "update_plus_one")) void {
        assert(forms.isParsedName(payload.name));
        const found = model.plusOne(payload.guest);
        found.name = .from(payload.name);
        found.dietary = payload.dietary;
    }

    /// A listed guest's name, respelled: it is still a name, it matches the old one, and no
    /// other listed guest of the party has it.
    fn setGuestName(model: *Model, payload: @FieldType(Action, "set_guest_name")) void {
        assert(forms.isParsedName(payload.name));
        const found = model.listed(payload.guest);
        assert(state.namesMatch(found.name.slice(), payload.name));
        const owner = model.findListed(found.party, payload.name);
        assert(owner == null or owner.? == payload.guest);
        found.name = .from(payload.name);
    }

    fn createRound(model: *Model, name: []const u8) void {
        assert(model.findRound(name) == null); // `invite_rounds.name` is unique.
        assert(model.rounds_count < model.rounds.len);
        model.rounds[model.rounds_count] = .{
            .name = .from(name),
            .dates = .{ .opens_at = null, .rsvp_closes_at = null },
        };
        model.rounds_count += 1;
    }

    fn createParty(model: *Model, payload: @FieldType(Action, "create_party")) void {
        assert(model.findParty(payload.label) == null); // `parties.label` is unique.
        assert(model.parties_count < model.parties.len);
        model.parties[model.parties_count] = .{
            .label = .from(payload.label),
            .round = model.findRound(payload.round_name).?,
            .max_plus_ones = payload.max_plus_ones,
            .message = .from(""),
            .rsvp_updated_at = null,
        };
        model.parties_count += 1;
    }

    fn createGuest(model: *Model, payload: @FieldType(Action, "create_guest")) void {
        assert(forms.isParsedName(payload.name));
        const party_id = model.findParty(payload.party_label).?;
        // `guests_party_name_idx`: listed names are unique within a party.
        assert(model.findListed(party_id, payload.name) == null);
        if (payload.invite_token) |invite_token| assert(model.findToken(invite_token) == null);
        model.appendGuest(.{
            .party = party_id,
            .name = .from(payload.name),
            .is_plus_one = false,
            .invited_by = payload.invited_by,
            .phone = payload.phone,
            .invite_token = payload.invite_token,
            .invite_sent_at = null,
            .email = null,
            .email_verified_at = null,
            .rsvp = .pending,
            .dietary = .none,
            .removed = false,
        });
    }

    fn appendGuest(model: *Model, guest_row: Guest) void {
        assert(guest_row.name.len > 0);
        assert(model.guests_count < model.guests.len);
        model.guests[model.guests_count] = guest_row;
        model.guests_count += 1;
    }

    fn setInviteToken(model: *Model, payload: @FieldType(Action, "set_invite_token")) void {
        const found = model.listed(payload.guest);
        assert(found.invite_token == null); // A token, once set, never changes.
        assert(model.findToken(payload.invite_token) == null);
        found.invite_token = payload.invite_token;
    }

    // Lookups by the keys the schema makes unique.

    pub fn findRound(model: *const Model, name: []const u8) ?RoundId {
        for (model.rounds[0..model.rounds_count], 0..) |*each, index| {
            if (std.mem.eql(u8, each.name.slice(), name)) return idAt(RoundId, index);
        }
        return null;
    }

    pub fn findParty(model: *const Model, label: []const u8) ?PartyId {
        for (model.parties[0..model.parties_count], 0..) |*each, index| {
            if (std.mem.eql(u8, each.label.slice(), label)) return idAt(PartyId, index);
        }
        return null;
    }

    pub fn findListed(model: *const Model, party_id: PartyId, name: []const u8) ?GuestId {
        for (model.guests[0..model.guests_count], 0..) |*each, index| {
            if (each.removed or each.is_plus_one or each.party != party_id) continue;
            if (state.namesMatch(each.name.slice(), name)) return idAt(GuestId, index);
        }
        return null;
    }

    pub fn findToken(model: *const Model, invite_token: token.InviteToken) ?GuestId {
        for (model.guests[0..model.guests_count], 0..) |*each, index| {
            const found = each.invite_token orelse continue;
            if (!each.removed and std.mem.eql(
                u8,
                &found.text,
                &invite_token.text,
            )) return idAt(GuestId, index);
        }
        return null;
    }

    pub fn emailOwner(model: *const Model, email: EmailAddress) ?GuestId {
        for (model.guests[0..model.guests_count], 0..) |*each, index| {
            const found = each.email orelse continue;
            if (!each.removed and found.eql(&email)) return idAt(GuestId, index);
        }
        return null;
    }

    pub fn findSession(model: *const Model, token_hash: token.Hash) ?state.SessionId {
        for (model.sessions[0..model.sessions_count], 0..) |*each, index| {
            if (std.mem.eql(
                u8,
                &each.token_hash.bytes,
                &token_hash.bytes,
            )) return idAt(state.SessionId, index);
        }
        return null;
    }

    pub fn guestAt(model: *const Model, id: GuestId) *const Guest {
        const found = &model.guests[slot(id, model.guests_count)];
        assert(!found.removed);
        return found;
    }

    pub fn roundOf(model: *const Model, party_id: PartyId) state.Round {
        const found = &model.parties[slot(party_id, model.parties_count)];
        return model.rounds[slot(found.round, model.rounds_count)].dates;
    }

    // Loaders, which answer as `db/load.zig` answers.

    /// The guest an invite link names, for `GET` and `POST /i/:token`.
    pub fn claimGuest(model: *const Model, invite_token: token.InviteToken) ?claim.Guest {
        const id = model.findToken(invite_token) orelse return null;
        const found = model.guestAt(id);
        return .{
            .id = id,
            .name = found.name.slice(),
            .round = model.roundOf(found.party),
            .has_email = found.email != null,
        };
    }

    pub const Request = struct {
        email: EmailAddress,
        ip: []const u8,
        now: Timestamp,
    };

    /// Outbox rows in each rate limit's window.
    pub fn counts(model: *const Model, request: Request) rate_limit.Counts {
        var result: rate_limit.Counts = .{};
        for (model.emails[0..model.emails_count]) |*email| {
            const row: rate_limit.Window.Row = .{
                .created_at = email.created_at,
                .now = request.now,
            };
            if (std.mem.eql(u8, email.requested_ip.slice(), request.ip)) {
                result.ip_emails += @intFromBool(rate_limit.ip_emails.contains(row));
            }
            if (email.kind != .login_code or !email.to.eql(&request.email)) continue;
            result.email_codes_short += @intFromBool(rate_limit.login_codes_short.contains(row));
            result.email_codes_daily += @intFromBool(rate_limit.login_codes_daily.contains(row));
        }
        return result;
    }

    /// The two batches `outbox.Batch` describes, by id. The model holds no value core refuses,
    /// so none is refused.
    pub fn outboxBatch(
        model: *const Model,
        buffers: *outbox.Buffers,
        now: Timestamp,
        failed: []const state.OutboxId,
    ) outbox.Batch {
        var codes: std.ArrayList(outbox.Row) = .initBuffer(&buffers.login_codes);
        var confirmations: std.ArrayList(outbox.Row) = .initBuffer(&buffers.confirmations);
        // As the queries order them: the rows not listed by id, then the listed ones in the
        // list's order, each batch at most `outbox_batch_max`. The order matters only past a
        // batch of a kind; no test here checks it, and the loader test "outboxBatch takes the
        // rows not listed first" pins the order this copies.
        for (0..model.emails_count) |index| {
            const id = idAt(state.OutboxId, index);
            if (std.mem.findScalar(state.OutboxId, failed, id) != null) continue;
            model.batchRow(index, now, &codes, &confirmations);
        }
        for (failed) |id| {
            const number = @backingInt(id);
            if (number < 1 or number > model.emails_count) continue;
            model.batchRow(@intCast(number - 1), now, &codes, &confirmations);
        }
        return .{
            .login_codes = codes.items,
            .confirmations = confirmations.items,
            .refused = &.{},
        };
    }

    /// Adds the row at `index` to its batch, when the query would load it and the batch has room.
    fn batchRow(
        model: *const Model,
        index: usize,
        now: Timestamp,
        codes: *std.ArrayList(outbox.Row),
        confirmations: *std.ArrayList(outbox.Row),
    ) void {
        const each = &model.emails[index];
        if (each.sent_at != null or each.attempts >= limits.outbox_attempts_max) return;
        const into = switch (each.kind) {
            .login_code => if (outbox.loginCodesSince(now).before(each.created_at))
                codes
            else
                return,
            .claim_confirmation => confirmations,
        };
        if (into.items.len == into.capacity) return;
        into.appendAssumeCapacity(.{
            .id = idAt(state.OutboxId, index),
            .kind = each.kind,
            .attempts = each.attempts,
            .sent = false,
            .created_at = each.created_at,
            .address_held = model.emailOwner(each.to) != null,
            .set_aside = false,
            .provider_failure = outbox.providerFailureIn(each.last_error.slice()),
        });
    }

    /// The row with `id`, as `wedding retry-email` loads it, or null when there is none. The
    /// model holds no value core refuses.
    pub fn retryRow(model: *const Model, id: state.OutboxId) ?outbox.Row {
        const number = @backingInt(id);
        if (number < 1 or number > model.emails_count) return null;
        const each = &model.emails[@intCast(number - 1)];
        return .{
            .id = id,
            .kind = each.kind,
            .attempts = each.attempts,
            .sent = each.sent_at != null,
            .created_at = each.created_at,
            .address_held = model.emailOwner(each.to) != null,
            .set_aside = outbox.isSetAside(each.last_error.slice()),
            .provider_failure = outbox.providerFailureIn(each.last_error.slice()),
        };
    }

    /// Rows sent since the start of the UTC day.
    pub fn sentToday(model: *const Model, now: Timestamp) outbox.SentToday {
        var result: outbox.SentToday = .{ .all = 0, .confirmations = 0 };
        for (model.emails[0..model.emails_count]) |*each| {
            const sent_at = each.sent_at orelse continue;
            if (sent_at.before(outbox.dayStart(now))) continue;
            result.all += 1;
            result.confirmations += @intFromBool(each.kind == .claim_confirmation);
        }
        return result;
    }

    pub fn claimState(
        model: *const Model,
        invite_token: token.InviteToken,
        request: Request,
    ) claim.State {
        return .{
            .guest = model.claimGuest(invite_token),
            .email_owner = model.emailOwner(request.email),
            .counts = model.counts(request),
        };
    }

    pub fn requestState(model: *const Model, request: Request) login.RequestState {
        const id = model.emailOwner(request.email);
        return .{
            .guest = if (id) |found| .{
                .id = found,
                .round = model.roundOf(model.guestAt(found).party),
            } else null,
            .counts = model.counts(request),
        };
    }

    /// The guest with `email`, and their newest code.
    pub fn codeState(model: *const Model, email: EmailAddress) login.CodeState {
        const id = model.emailOwner(email) orelse return .{ .guest = null, .newest_code = null };
        const found = model.guestAt(id);
        var newest: ?login.Code = null;
        // Codes are created in order, so the last one for the guest is the newest.
        for (model.login_codes[0..model.login_codes_count], 0..) |*code, index| {
            if (code.guest != id) continue;
            newest = .{
                .id = idAt(state.LoginCodeId, index),
                .hash = code.code_hash,
                .attempts = code.attempts,
                .expires_at = code.expires_at,
                .consumed = code.consumed_at != null,
            };
        }
        return .{
            .guest = .{
                .id = id,
                .round = model.roundOf(found.party),
                .email_verified = found.email_verified_at != null,
            },
            .newest_code = newest,
        };
    }

    /// The session a cookie names, or null when no session has its hash.
    pub fn loadSession(model: *const Model, session_token: token.SessionToken) ?login.Session {
        const id = model.findSession(token.sessionTokenHash(session_token)) orelse return null;
        const found = &model.sessions[slot(id, model.sessions_count)];
        return .{
            .id = id,
            .guest = found.guest,
            .verified = found.verified,
            .expires_at = found.expires_at,
            .revoked = found.revoked_at != null,
            .last_seen_at = found.last_seen_at,
            .party = model.guestAt(found.guest).party,
            .round = model.roundOf(model.guestAt(found.guest).party),
        };
    }

    /// A party and its guests, for the decisions about it. Members point into `model` and
    /// `members`.
    pub fn partyState(
        model: *const Model,
        id: PartyId,
        members: *[limits.party_guests_max]state.Member,
    ) state.Party {
        const found = &model.parties[slot(id, model.parties_count)];
        var count: usize = 0;
        for (model.guests[0..model.guests_count], 0..) |*each, index| {
            if (each.removed or each.party != id) continue;
            members[count] = .{
                .id = idAt(GuestId, index),
                .name = each.name.slice(),
                .is_plus_one = each.is_plus_one,
                .rsvp = each.rsvp,
                .dietary = each.dietary,
                .email = each.email,
                .email_verified = each.email_verified_at != null,
            };
            count += 1;
        }
        const result: state.Party = .{
            .id = id,
            .round = model.roundOf(id),
            .max_plus_ones = found.max_plus_ones,
            .members = members[0..count],
        };
        result.assertValid();
        return result;
    }

    /// The party's message to the couple. It points into `model`.
    pub fn partyMessage(model: *const Model, id: PartyId) []const u8 {
        return model.parties[slot(id, model.parties_count)].message.slice();
    }

    /// Memory `importCurrent` writes into.
    pub const ImportBuffers = struct {
        rounds: [limits.rounds_max]import_plan.Round,
        parties: [limits.parties_max]import_plan.Party,
        guests: [limits.guests_max]import_plan.Guest,
    };

    pub fn importCurrent(model: *const Model, buffers: *ImportBuffers) import_plan.Current {
        const rounds = model.rounds[0..model.rounds_count];
        for (rounds, buffers.rounds[0..rounds.len], 0..) |*each, *out, index| {
            out.* = .{ .id = idAt(RoundId, index), .name = each.name.slice() };
        }
        const parties = model.parties[0..model.parties_count];
        for (parties, buffers.parties[0..parties.len], 0..) |*each, *out, index| {
            out.* = .{
                .id = idAt(PartyId, index),
                .label = each.label.slice(),
                .round = each.round,
                .max_plus_ones = each.max_plus_ones,
            };
        }
        var guests_count: usize = 0;
        for (model.guests[0..model.guests_count], 0..) |*each, index| {
            if (each.removed) continue;
            buffers.guests[guests_count] = .{
                .id = idAt(GuestId, index),
                .party = each.party,
                .name = each.name.slice(),
                .is_plus_one = each.is_plus_one,
                .phone = each.phone,
                .invited_by = each.invited_by,
                .has_token = each.invite_token != null,
                .invite_sent = each.invite_sent_at != null,
            };
            guests_count += 1;
        }
        return .{
            .rounds = buffers.rounds[0..model.rounds_count],
            .parties = buffers.parties[0..model.parties_count],
            .guests = buffers.guests[0..guests_count],
        };
    }

    pub fn roundState(model: *const Model, name: []const u8) ?operator.RoundState {
        const id = model.findRound(name) orelse return null;
        return .{ .id = id, .round = model.rounds[slot(id, model.rounds_count)].dates };
    }

    pub fn inviteGuest(model: *const Model, id: GuestId) operator.InviteGuest {
        const found = model.guestAt(id);
        return .{
            .id = id,
            .is_plus_one = found.is_plus_one,
            .phone = found.phone,
            .invite_sent = found.invite_sent_at != null,
            .invited_by = found.invited_by,
            .round_id = model.parties[slot(found.party, model.parties_count)].round,
            .round = model.roundOf(found.party),
        };
    }

    pub fn operatorGuest(model: *const Model, id: GuestId) operator.GuestState {
        const found = model.guestAt(id);
        return .{
            .id = id,
            .has_email = found.email != null,
            .invite_sent = found.invite_sent_at != null,
        };
    }

    /// The guest who has `email`, as `wedding unlink-email` finds them.
    pub fn emailGuest(model: *const Model, email: EmailAddress) ?operator.GuestState {
        const id = model.emailOwner(email) orelse return null;
        return model.operatorGuest(id);
    }
};

/// The index of `id` in a table of `count` rows. Ids start at 1.
fn slot(id: anytype, count: u16) usize {
    const value = @backingInt(id);
    assert(value >= 1);
    assert(value <= count);
    return @intCast(value - 1);
}

fn idAt(comptime Id: type, index: usize) Id {
    return @fromBackingInt(@as(i64, @intCast(index + 1)));
}

// The model test. It generates a sequence of steps: guests open links, add emails, sign in,
// use the site, log out, RSVP, and add and remove plus-ones; the operator imports, opens and
// closes rounds, and fixes things; time moves forward. Each step goes through the decide
// function the site or the command uses, its actions go to the model, and the invariants are
// checked after it.
//
// Each step reads its kind and three numbers, `a`, `b` and `c`, whose meaning the step's
// function states. Every choice is a number read in a fixed order, so a sequence written
// by hand in `model_corpus` stays readable, and the fuzzer mutates a sequence one choice at a
// time. Small numbers pick the likely case: the last email used, the right code, everyone in
// the party, so a fuzzed sequence repeats wrong codes and presses a party to its limit often.

const csv = @import("csv.zig");
const member_email = @import("member_email.zig");
const phone = @import("phone.zig");
const plus_ones = @import("plus_ones.zig");
const rsvp = @import("rsvp.zig");
const email_address = @import("email_address.zig");

// The model the test runs, and what it remembers from before each step, are too large for a
// stack. Fuzz tests run on one thread, so they may live here.
var test_model: Model = undefined;
var test_before: Before = undefined;
var test_current: Model.ImportBuffers = undefined;
var test_import_actions: [limits.import_actions_max]Action = undefined;
var test_import_warnings: [limits.import_warnings_max]import_plan.Warning = undefined;
var test_import_errors: [limits.import_errors_max]import_plan.RowError = undefined;

const test_key: token.SecretKey = .{ .bytes = "kkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkk" };
const test_emails = [_][]const u8{
    "a@example.com",
    "b@example.com",
    "c@example.com",
    "d@example.com",
    "e@example.com",
};
const test_ips = [_][]const u8{ "203.0.113.1", "203.0.113.2" };
/// The import uses the first two. The third never exists.
const test_rounds = [_][]const u8{ "Round 1", "Round 2", "Round 3" };
/// The import uses the first three. The fourth never exists.
const test_parties = [_][]const u8{ "Rivera", "Okafor", "Park", "Lee" };
const test_names = [_][]const u8{ "Ana", "Bo", "Cy", "Di" };
/// `test_names` in lowercase, which match them.
const test_lower_names = [_][]const u8{ "ana", "bo", "cy", "di" };
/// "ana" matches the listed Ana of every party.
const test_plus_one_names = [_][]const u8{ "Sam", "Jo", "ana", "Lee" };
const test_messages = [_][]const u8{ "", "See you!", "Allergic to nuts" };
const dietary_choices = [_]state.Dietary{ .none, .gluten_free, .vegetarian };
const test_phones = [_][]const u8{ "555-210-0001", "555-210-0002", "555-210-0003" };

pub const Step = enum {
    advance_time,
    view_link,
    claim,
    request_code,
    enter_code,
    use_session,
    logout,
    save_rsvp,
    add_plus_one,
    update_plus_one,
    remove_plus_one,
    set_member_email,
    import_list,
    set_round_dates,
    move_party,
    unlink_email,
    reset_invite,
    send_invite,
    operator_set_rsvp,
    operator_plus_one,
    send_email,
    retry_email,
};

const Params = struct { a: u64 = 0, b: u64 = 0, c: u64 = 0 };

/// What the invariants compare a step's result with.
const Before = struct {
    verified_emails: [limits.guests_max]?EmailAddress,
    tokens: [limits.guests_max]?token.InviteToken,
    plus_ones: [limits.guests_max]?Guest,
    names: [limits.guests_max]@FieldType(Guest, "name"),
    removed: [limits.guests_max]bool,
    guests_count: u16,
    revoked: [limits.model_sessions_max]bool,
    sessions_count: u16,
};

/// One sequence's state besides the model: the clock, the session tokens it was handed, and
/// the email it used last.
const Run = struct {
    now: Timestamp,
    /// What the sequences run with this `Reached` have reached, for the coverage test.
    reached: *Reached,
    /// Counts the random values drawn, so no two are the same.
    draws: u64 = 0,
    sessions: [limits.model_steps_max]token.SessionToken = undefined,
    sessions_count: usize = 0,
    last_email: usize = 0,
    /// The outbox worker's memory of the provider's failures, as the worker keeps it.
    pace: outbox.Pace = .{},
    /// What the step being taken applied, for `Generator.taken`.
    step_actions: std.ArrayList(Action) = .empty,

    fn apply(run: *Run, taken: []const Action) void {
        test_model.applyAll(taken);
        // `step_actions_max` covers the most actions any step applies.
        run.step_actions.appendSliceBounded(taken) catch unreachable;
    }

    /// Random bytes for a token, a code or a session, unique to the draw. A login code is the
    /// number of the draw modulo a million.
    fn random(run: *Run) [32]u8 {
        run.draws += 1;
        var bytes: [32]u8 = @splat(0);
        std.mem.writeInt(u64, bytes[0..8], run.draws, .little);
        return bytes;
    }

    fn keepSession(run: *Run, session_token: token.SessionToken) void {
        assert(run.sessions_count < run.sessions.len);
        run.sessions[run.sessions_count] = session_token;
        run.sessions_count += 1;
    }

    /// `choice % 8`: 0 the email used last, 1 to 5 one of `test_emails`, 6 and 7 one that a
    /// guest has, the `choice / 8`th of them, or else the one used last.
    fn email(run: *Run, choice: u64) EmailAddress {
        const pick = choice % 8;
        run.last_email = switch (pick) {
            0 => run.last_email,
            1, 2, 3, 4, 5 => @intCast(pick - 1),
            else => heldEmail(choice / 8) orelse run.last_email,
        };
        return email_address.normalize(test_emails[run.last_email]).address;
    }

    fn request(run: *Run, choice: u64) Model.Request {
        const ip = test_ips[(choice >> 32) & 1];
        return .{ .email = run.email(choice), .ip = ip, .now = run.now };
    }
};

/// The index in `test_emails` of the `wanted`th one a guest has, counting round.
fn heldEmail(wanted: u64) ?usize {
    var held: [test_emails.len]usize = undefined;
    var count: usize = 0;
    for (test_emails, 0..) |text, index| {
        const email = email_address.normalize(text).address;
        if (test_model.emailOwner(email) == null) continue;
        held[count] = index;
        count += 1;
    }
    if (count == 0) return null;
    return held[wanted % count];
}

const fuzz_corpus = model_corpus;

test "fuzz: the model holds its invariants through any sequence of guest and operator steps" {
    var reached: Reached = .{};
    try std.testing.fuzz(&reached, checkSequence, .{ .corpus = fuzz_corpus });
}

fn checkSequence(reached: *Reached, smith: *std.testing.Smith) !void {
    var generator: Generator = undefined;
    try generator.start(smith);
    while (try generator.next()) {}
    for (&reached.outcomes, generator.reached.outcomes) |*into, from| into.* |= from;
    reached.states |= generator.reached.states;
}

/// The most actions one step applies: the import at the start of a sequence, which creates at
/// most both rounds of `test_rounds`, three actions for each of three parties and four for
/// each of their guests, or a session marked seen and one decision.
pub const step_actions_max = @max(
    2 + 3 * 3 + 4 * 3 * test_names.len,
    1 + limits.actions_per_decision_max,
);

/// The model test's sequences, one step at a time, with the actions each step applied to the
/// model, so the database's agreement test can apply the same actions to Postgres. It runs
/// `test_model`, which `model` returns, so one generator runs at a time.
///
/// Every sequence starts with a guest list, read from the first three numbers as
/// `import_list` reads them, and Round 1 open, so guests have something to do.
pub const Generator = struct {
    run: Run,
    smith: *std.testing.Smith,
    reached: Reached,
    actions: [step_actions_max]Action,
    steps_count: usize,

    /// Imports the list and opens Round 1. `generator` must stay where it is until the
    /// sequence ends.
    pub fn start(generator: *Generator, smith: *std.testing.Smith) !void {
        test_model.reset();
        generator.* = .{
            .run = .{
                .now = time.startOfUtcDay(.{ .year = 2027, .month = 1, .day = 1 }),
                .reached = &generator.reached,
            },
            .smith = smith,
            .reached = .{},
            .actions = undefined,
            .steps_count = 0,
        };
        const run = &generator.run;
        run.step_actions = .initBuffer(&generator.actions);
        try runStep(run, .import_list, readParams(smith));
        if (test_model.findRound(test_rounds[0])) |first| run.apply(&.{.{
            .set_round_dates = .{ .round = first, .opens_at = run.now, .rsvp_closes_at = null },
        }});
    }

    /// Takes the next step, or returns false when the sequence has ended.
    pub fn next(generator: *Generator) !bool {
        if (generator.steps_count == limits.model_steps_max) return false;
        if (generator.smith.eos()) return false;
        generator.steps_count += 1;
        generator.run.step_actions.clearRetainingCapacity();
        const step = generator.smith.value(Step);
        try runStep(&generator.run, step, readParams(generator.smith));
        return true;
    }

    /// The actions the last call to `start` or `next` applied, in order.
    pub fn taken(generator: *const Generator) []const Action {
        return generator.run.step_actions.items;
    }

    pub fn model(_: *const Generator) *const Model {
        return &test_model;
    }

    /// The sequence's clock, which only moves forward.
    pub fn now(generator: *const Generator) Timestamp {
        return generator.run.now;
    }

    /// Every session token the guests of the sequence were handed.
    pub fn sessionTokens(generator: *const Generator) []const token.SessionToken {
        return generator.run.sessions[0..generator.run.sessions_count];
    }
};

fn readParams(smith: *std.testing.Smith) Params {
    const a = smith.value(u64);
    const b = smith.value(u64);
    return .{ .a = a, .b = b, .c = smith.value(u64) };
}

fn runStep(run: *Run, step: Step, params: Params) !void {
    remember();
    switch (step) {
        .advance_time => advanceTime(run, params.a),
        .view_link => try viewLink(run, params.a),
        .claim => try stepClaim(run, params),
        .request_code => requestCode(run, params.a),
        .enter_code => try enterCode(run, params.a),
        .use_session => _ = try useSession(run, params.a),
        .logout => try logout(run, params.a),
        .save_rsvp => try partyStep(run, .save_rsvp, params),
        .add_plus_one => try partyStep(run, .add_plus_one, params),
        .update_plus_one => try partyStep(run, .update_plus_one, params),
        .remove_plus_one => try partyStep(run, .remove_plus_one, params),
        .set_member_email => try partyStep(run, .set_member_email, params),
        .import_list => try importList(run, params),
        .set_round_dates => setRoundDates(run, params.a),
        .move_party => moveParty(run, params.a),
        .unlink_email => try unlinkEmail(run, params.a),
        .reset_invite => try resetInvite(run, params.a),
        .send_invite => try sendInvite(run, params.a),
        .operator_set_rsvp => operatorSetRsvp(run, params),
        .operator_plus_one => try operatorPlusOne(run, params),
        .send_email => try sendEmail(run, params),
        .retry_email => try retryEmail(run, params.a),
    }
    try checkInvariants();
    reachStates(run);
}

/// The outbox worker's tick, with the send's result chosen. `a % 4 == 0` sets the day's cap to
/// what was sent today, so nothing more goes. `b % 6` is what came of a send: 0 accepted with
/// an id, 1 accepted with none, 2 failed for the row, 3 refused for the account, 4 a 503, 5 no
/// answer. `c % 8 == 7` has the loader refuse the first row of the batches, as it would one
/// holding a value core refuses.
fn sendEmail(run: *Run, params: Params) !void {
    var buffers: outbox.Buffers = undefined;
    const listed = run.pace.listed();
    var batch = test_model.outboxBatch(&buffers, run.now, listed);
    const loaded = if (batch.login_codes.len > 0) batch.login_codes else batch.confirmations;
    if (params.c % 8 == 7 and loaded.len > 0) {
        buffers.refused[0] = .{ .id = loaded[0].id, .column = "attempts" };
        batch.refused = buffers.refused[0..1];
    }
    const sent = test_model.sentToday(run.now);
    const cap: u32 = if (params.a % 4 == 0) sent.all else 100;
    const options: outbox.Options = .{ .daily_cap = cap, .now = run.now, .listed = listed };
    switch (outbox.next(batch, sent, options)) {
        // Below the caps, the worker waits only when no row of either batch is left.
        .wait => if (cap > sent.all) {
            try std.testing.expectEqual(0, batch.login_codes.len);
            if (sent.confirmations < outbox.confirmationsCap(cap)) {
                try std.testing.expectEqual(0, batch.confirmations.len);
            }
        },
        .set_aside => |aside| run.apply(&.{outbox.setAside(aside)}),
        .send => |row| {
            const result: outbox.Result = switch (params.b % 6) {
                0 => .{ .accepted = "4ef9a417-02e9-4d39-ad75-9611e0fcc33c" },
                1 => .{ .accepted = "" },
                2 => .{ .rejected = .{ .status = 422, .text = "resend 422 validation_error" } },
                3 => .{ .rejected = .{ .status = 401, .text = "resend 401 validation_error" } },
                4 => .{ .rejected = .{ .status = 503, .text = "resend 503" } },
                else => .{ .unanswered = "resend: timeout" },
            };
            const own = outbox.ownFailure(row, run.now);
            const recorded = outbox.record(row.id, row.attempts + 1, result, run.now, own);
            run.apply(&.{ outbox.claim(row, run.now), recorded });
            run.pace = run.pace.after(row.id, result);
        },
    }
}

/// `wedding retry-email` for the row with id `a % (rows + 2)`: 0 and one past the last are not
/// found. A row it queues has every attempt back.
fn retryEmail(run: *Run, a: u64) !void {
    const id: state.OutboxId = @fromBackingInt(@intCast(a % (test_model.emails_count + 2)));
    const decision = outbox.decideRetry(test_model.retryRow(id), run.now);
    run.apply(decision.slice());
    reach(run, decision.outcome);
    if (decision.outcome == .queued) {
        try std.testing.expectEqual(0, test_model.retryRow(id).?.attempts);
    }
}

fn remember() void {
    const model = &test_model;
    test_before.guests_count = model.guests_count;
    for (model.guests[0..model.guests_count], 0..) |*each, index| {
        const verified = each.email_verified_at != null and !each.removed;
        test_before.verified_emails[index] = if (verified) each.email.? else null;
        test_before.tokens[index] = each.invite_token;
        test_before.plus_ones[index] = if (each.is_plus_one and !each.removed) each.* else null;
        test_before.names[index] = each.name;
        test_before.removed[index] = each.removed;
    }
    test_before.sessions_count = model.sessions_count;
    for (model.sessions[0..model.sessions_count], 0..) |*each, index| {
        test_before.revoked[index] = each.revoked_at != null;
    }
}

/// Moves time forward by `a % 16`: 0 one microsecond, 1 one second, 2 one minute, 3 ten
/// minutes, 4 fifteen minutes, 5 an hour, 6 a day, 7 twenty days; 8 to 15 to just before
/// (8, 11, 14), at (9, 12, 15) or just after (10, 13) the `a / 16`th instant still ahead at
/// which something changes: a round opens or closes, or a code or session expires, or a
/// session's last use is an hour old.
fn advanceTime(run: *Run, a: u64) void {
    const durations = [_]i64{
        1,                        std.time.us_per_s,        std.time.us_per_min,
        10 * std.time.us_per_min, 15 * std.time.us_per_min, std.time.us_per_hour,
        std.time.us_per_day,      20 * std.time.us_per_day,
    };
    const pick = a % 16;
    if (pick < durations.len) {
        run.now = run.now.plus(durations[pick]);
        return;
    }
    const shift: i64 = @as(i64, @intCast((pick - durations.len) % 3)) - 1;
    run.now = nextBoundary(run.now, shift, a / 16) orelse run.now.plus(1);
}

const boundaries_max = 2 * limits.rounds_max + limits.model_login_codes_max +
    2 * limits.model_sessions_max;

/// The `wanted`th soonest instant, counting round, that is a boundary plus `shift` and after
/// `now`. The soonest is the 0th.
fn nextBoundary(now: Timestamp, shift: i64, wanted: u64) ?Timestamp {
    const model = &test_model;
    var found: [boundaries_max]Timestamp = undefined;
    var count: usize = 0;
    for (model.rounds[0..model.rounds_count]) |*round| {
        for ([_]?Timestamp{ round.dates.opens_at, round.dates.rsvp_closes_at }) |instant| {
            const at = (instant orelse continue).plus(shift);
            if (!now.before(at)) continue;
            found[count] = at;
            count += 1;
        }
    }
    for (model.login_codes[0..model.login_codes_count]) |*code| {
        const at = code.expires_at.plus(shift);
        if (!now.before(at)) continue;
        found[count] = at;
        count += 1;
    }
    for (model.sessions[0..model.sessions_count]) |*session| {
        const seen = session.last_seen_at.plus(login.session_seen_interval_us);
        for ([_]Timestamp{ session.expires_at, seen }) |instant| {
            const at = instant.plus(shift);
            if (!now.before(at)) continue;
            found[count] = at;
            count += 1;
        }
    }
    if (count == 0) return null;
    std.mem.sort(Timestamp, found[0..count], {}, earlier);
    return found[@intCast(wanted % count)];
}

fn earlier(_: void, left: Timestamp, right: Timestamp) bool {
    return left.before(right);
}

/// The `choice`th listed guest with a token, counting round, when `choice % 4` is not 3,
/// and otherwise a token nobody has.
fn pickToken(choice: u64) token.InviteToken {
    const model = &test_model;
    var count: usize = 0;
    for (model.guests[0..model.guests_count]) |*each| {
        count += @intFromBool(!each.removed and each.invite_token != null);
    }
    // The import draws tokens from a ChaCha stream, which will not produce this one.
    if (choice % 4 == 3 or count == 0) return token.parseInviteToken("AAAAAAAAAAAAAAAAAAAA_w").?;
    var wanted = (choice / 4) % count;
    for (model.guests[0..model.guests_count]) |*each| {
        if (each.removed or each.invite_token == null) continue;
        if (wanted == 0) return each.invite_token.?;
        wanted -= 1;
    }
    unreachable;
}

/// `GET /i/:token`, for the token `a` picks.
fn viewLink(run: *Run, a: u64) !void {
    const guest = test_model.claimGuest(pickToken(a));
    const outcome = claim.decideView(guest, run.now);
    reach(run, outcome);
    switch (outcome) {
        .not_found => if (guest) |found| {
            try std.testing.expect(found.round.phase(run.now) == .not_opened);
            reachState(run, .unopened_link);
        },
        .already_set_up => try std.testing.expect(guest.?.has_email),
        .invitation => try std.testing.expect(!guest.?.has_email),
    }
}

/// `POST /i/:token`, for the token `a` picks, with the email and IP `b` picks.
fn stepClaim(run: *Run, params: Params) !void {
    const request = run.request(params.b);
    const claim_state = test_model.claimState(pickToken(params.a), request);
    const sessions_before = test_model.sessions_count;
    var digest: u64 = 0;
    if (claim_state.guest) |guest| digest = partyDigest(
        test_model.guestAt(guest.id).party,
        guest.id,
    );
    const random = run.random();
    const decision = claim.decide(
        &claim_state,
        &.{ .email = request.email, .ip = request.ip },
        run.now,
        &random,
    );
    run.apply(decision.slice());
    reach(run, decision.outcome);
    switch (decision.outcome) {
        .claimed => |session_token| run.keepSession(session_token),
        .not_found, .already_set_up, .email_taken, .rate_limited => {},
    }
    const guest = claim_state.guest orelse return;
    switch (guest.round.phase(run.now)) {
        // A link in an unopened round creates no session.
        .not_opened => try std.testing.expectEqual(sessions_before, test_model.sessions_count),
        .open => {},
        .closed => if (decision.outcome == .claimed) reachState(run, .claim_in_closed_round),
    }
    // A claim sets the guest's email and changes nothing else in the party.
    try std.testing.expectEqual(digest, partyDigest(test_model.guestAt(guest.id).party, guest.id));
}

/// `POST /login`, with the email and IP `a` picks.
fn requestCode(run: *Run, a: u64) void {
    const request = run.request(a);
    const decision = login.decideRequest(
        &test_model.requestState(request),
        &.{ .email = request.email, .ip = request.ip },
        run.now,
        .{ .random = &run.random(), .key = test_key },
    );
    run.apply(decision.slice());
    reach(run, decision.outcome);
}

/// `POST /login/code` with the email `a` picks, and the code in the newest email to it,
/// as the guest reads it, unless bit 32 of `a` is set: then a wrong code.
fn enterCode(run: *Run, a: u64) !void {
    const email = run.email(a);
    var code = token.parseLoginCode("000000").?;
    for (test_model.emails[0..test_model.emails_count]) |*sent| {
        if (sent.kind == .login_code and sent.to.eql(&email)) code = sent.code.?;
    }
    // A wrong code differs from the right one in its last digit.
    if ((a >> 32) & 1 == 1) code.digits[5] = '0' + (code.digits[5] - '0' + 1) % 10;
    const code_state = test_model.codeState(email);
    const random = run.random();
    const revoked_before = liveUnverifiedSessions();
    const decision = login.decideCode(
        &code_state,
        &.{ .email = email, .code = code },
        run.now,
        .{ .random = &random, .key = test_key },
    );
    run.apply(decision.slice());
    reach(run, decision.outcome);
    switch (decision.outcome) {
        .signed_in => |session_token| {
            // A code is accepted only before it expires, with fewer than five wrong guesses,
            // and once.
            const newest = code_state.newest_code.?;
            try std.testing.expect(run.now.before(newest.expires_at));
            try std.testing.expect(newest.attempts < 5);
            try std.testing.expect(!newest.consumed);
            run.keepSession(session_token);
            if (liveUnverifiedSessions() < revoked_before) {
                reachState(run, .unverified_session_revoked);
            }
        },
        .wrong_code, .too_many_attempts, .expired, .no_code, .unknown_email => {},
    }
}

fn liveUnverifiedSessions() usize {
    var count: usize = 0;
    for (test_model.sessions[0..test_model.sessions_count]) |*session| {
        count += @intFromBool(session.revoked_at == null and !session.verified);
    }
    return count;
}

/// The session `choice` picks among those the run was handed, or null when it has none.
fn pickSession(run: *Run, choice: u64) ?login.Session {
    if (run.sessions_count == 0) return null;
    return test_model.loadSession(run.sessions[choice % run.sessions_count]).?;
}

/// A request with the cookie of the session `choice` picks. Returns the session when it signs
/// them in.
fn useSession(run: *Run, choice: u64) !?login.Session {
    const session = pickSession(run, choice);
    const decision = login.decideSession(if (session) |*found| found else null, run.now);
    run.apply(decision.slice());
    reach(run, decision.outcome);
    if (decision.actions_count > 0) reachState(run, .session_marked_seen);
    if (session) |found| {
        // A session in a round that has not opened signs nobody in and is left alone, so it
        // signs its guest in again once the round opens.
        if (found.round.phase(run.now) == .not_opened and !found.revoked) {
            try std.testing.expectEqual(.signed_out, decision.outcome);
            try std.testing.expectEqual(0, decision.actions_count);
            reachState(run, .session_in_unopened_round);
        }
    }
    return if (decision.outcome == .signed_in) session.? else null;
}

/// `POST /logout` with the cookie of the session `a` picks. It revokes that session and no
/// other.
fn logout(run: *Run, a: u64) !void {
    const session = pickSession(run, a);
    const decision = login.decideLogout(if (session) |*found| found else null, run.now);
    run.apply(decision.slice());
    reach(run, decision.outcome);
    for (test_model.sessions[0..test_model.sessions_count], 0..) |*each, index| {
        const revoked_now = each.revoked_at != null and !test_before.revoked[index];
        const id = idAt(state.SessionId, index);
        const target = decision.outcome == .logged_out and session.?.id == id;
        try std.testing.expectEqual(target, revoked_now);
        if (decision.outcome != .logged_out or target or each.revoked_at != null) continue;
        if (each.guest == session.?.guest) reachState(run, .logout_left_other_session);
    }
}

/// A hash of everything about a party that its guests can change, besides the email of
/// `except`, which a claim in a closed round sets.
fn partyDigest(party_id: PartyId, except: ?GuestId) u64 {
    const model = &test_model;
    var hasher: std.hash.Wyhash = .init(0);
    const found = &model.parties[slot(party_id, model.parties_count)];
    hasher.update(found.message.slice());
    std.hash.autoHash(&hasher, found.rsvp_updated_at);
    for (model.guests[0..model.guests_count], 0..) |*each, index| {
        if (each.party != party_id) continue;
        std.hash.autoHash(&hasher, index);
        std.hash.autoHash(&hasher, each.removed);
        hasher.update(each.name.slice());
        std.hash.autoHash(&hasher, each.rsvp);
        std.hash.autoHash(&hasher, each.dietary);
        if (except != null and except.? == idAt(GuestId, index)) continue;
        if (each.email) |email| hasher.update(email.slice());
        std.hash.autoHash(&hasher, each.email_verified_at);
    }
    return hasher.final();
}

/// A step a signed-in guest takes on their party, with the session `a` picks. For
/// `save_rsvp`, `b` and `c` make the form, as `rsvpForm` says. For the plus-one steps, `b`
/// picks the name, `b % 4` of `test_plus_one_names`, and the dietary need, `(b >> 8) % 3`.
/// For the steps about one member, `c` picks them, the `c`th member of the party counting
/// round. For `set_member_email`, `b` picks the email.
const PartyStep = enum {
    save_rsvp,
    add_plus_one,
    update_plus_one,
    remove_plus_one,
    set_member_email,
};

fn partyStep(run: *Run, step: PartyStep, params: Params) !void {
    const session = (try useSession(run, params.a)) orelse return;
    const guest = session.guest;
    const party_id = test_model.guestAt(guest).party;
    var members: [limits.party_guests_max]state.Member = undefined;
    const party = test_model.partyState(party_id, &members);
    const digest = partyDigest(party_id, null);
    const member = party.members[params.c % party.members.len].id;
    const plus_one_form: forms.PlusOneForm = .{
        .name = test_plus_one_names[params.b % test_plus_one_names.len],
        .dietary = dietary_choices[(params.b >> 8) % dietary_choices.len],
    };
    const taken = switch (step) {
        .save_rsvp => taken: {
            const form = rsvpForm(&party, params);
            const decision = rsvp.decideSave(&party, &form, run.now);
            reach(run, decision.outcome);
            break :taken decision.slice();
        },
        .add_plus_one => taken: {
            const decision = plus_ones.decideAdd(&party, &plus_one_form, .guest, run.now);
            reach(run, decision.outcome);
            break :taken decision.slice();
        },
        .update_plus_one => taken: {
            const decision = plus_ones.decideUpdate(&party, member, &plus_one_form, run.now);
            reach(run, decision.outcome);
            break :taken decision.slice();
        },
        .remove_plus_one => taken: {
            const decision = plus_ones.decideRemove(&party, member, .guest, run.now);
            reach(run, decision.outcome);
            break :taken decision.slice();
        },
        .set_member_email => taken: {
            const email = run.email(params.b);
            const input: member_email.Input = .{
                .by = .{ .guest = guest, .verified = session.verified },
                .guest = member,
                .email = email,
                .email_owner = test_model.emailOwner(email),
            };
            const decision = member_email.decide(&party, &input, run.now);
            reach(run, decision.outcome);
            // A session from a link alone changes no other member's email.
            if (!session.verified and member != guest) {
                try std.testing.expectEqual(0, decision.actions_count);
            }
            break :taken decision.slice();
        },
    };
    run.apply(taken);
    // Nothing a guest does changes a party whose round is not open.
    if (party.round.phase(run.now) != .open) {
        try std.testing.expectEqual(digest, partyDigest(party_id, null));
    }
    try expectWithinLimit(party_id, party.plusOnesCount());
}

/// A party has no more plus-ones than its limit allowed when they were added: a step that
/// added one leaves it at its limit or under.
fn expectWithinLimit(party_id: PartyId, plus_ones_before: u8) !void {
    var members: [limits.party_guests_max]state.Member = undefined;
    const party = test_model.partyState(party_id, &members);
    if (party.plusOnesCount() > plus_ones_before) {
        try std.testing.expect(party.plusOnesCount() <= party.max_plus_ones);
    }
}

/// The RSVP form for `party`: every listed member, the `j`th left out when bit `j` of `b` is
/// set, answering `(c >> 2j) % 4` of pending, yes, no and pending, with the dietary need
/// `(c >> (32 + 2j)) % 4` of none, gluten-free, vegetarian and none. Bit 16 of `b` adds a
/// guest of no party, and bit 17 the party's first plus-one. The message is
/// `(b >> 20) % 3` of `test_messages`.
fn rsvpForm(party: *const state.Party, params: Params) forms.RsvpForm {
    const rsvps = [_]state.Rsvp{ .pending, .yes, .no, .pending };
    const dietaries = [_]state.Dietary{ .none, .gluten_free, .vegetarian, .none };
    var form: forms.RsvpForm = .{
        .answers = undefined,
        .answers_count = 0,
        .message = test_messages[(params.b >> 20) % test_messages.len],
    };
    var listed: u6 = 0;
    var first_plus_one: ?GuestId = null;
    for (party.members) |member| {
        if (member.is_plus_one) {
            if (first_plus_one == null) first_plus_one = member.id;
            continue;
        }
        defer listed += 1;
        if ((params.b >> listed) & 1 == 1) continue;
        form.answers[form.answers_count] = .{
            .guest = member.id,
            .rsvp = rsvps[(params.c >> (2 * listed)) & 3],
            .dietary = dietaries[(params.c >> (32 + 2 * listed)) & 3],
        };
        form.answers_count += 1;
    }
    const extra = [_]?GuestId{
        if ((params.b >> 16) & 1 == 1) @fromBackingInt(limits.guests_max + 1) else null,
        if ((params.b >> 17) & 1 == 1) first_plus_one else null,
    };
    for (extra) |maybe| {
        const id = maybe orelse continue;
        if (form.answers_count == limits.party_members_max) break;
        form.answers[form.answers_count] = .{ .guest = id, .rsvp = .yes, .dietary = .none };
        form.answers_count += 1;
    }
    return form;
}

/// The guest list: for name `n` of party `p`, cell `k = 4p + n`, present unless bit `k` of
/// `a` is set. Party `p` is in Round 2 when bit `12 + p` of `a` is set, else Round 1. Cell
/// `k`'s phone is `(a >> (16 + 2k)) & 3`: 0, 1 and 3 one of `test_phones`, 2 none. Its
/// inviter is the groom when bit `k` of `b` is set. Its plus-ones are `v = (b >> (12 + 2k))
/// & 3`: for the first name 2, 0, 1 or 0, for the others 0, 1, 2 or 0. Its name is in lowercase
/// when bit `k` of `c` is set. So by default every guest is listed in Round 1 with a phone, by
/// the name they were first listed by, and each party may bring two.
fn importList(run: *Run, params: Params) !void {
    var rows: [test_parties.len * test_names.len]csv.GuestRow = undefined;
    var count: usize = 0;
    for (test_parties[0..3], 0..) |party, p| {
        const round_name = test_rounds[(params.a >> @intCast(12 + p)) & 1];
        for (test_names, 0..) |name, n| {
            const k: u6 = @intCast(4 * p + n);
            if ((params.a >> k) & 1 == 1) continue;
            const phone_mode = (params.a >> (16 + 2 * k)) & 3;
            const plus = (params.b >> (12 + 2 * k)) & 3;
            const plus_table = if (n == 0) [4]u8{ 2, 0, 1, 0 } else [4]u8{ 0, 1, 2, 0 };
            rows[count] = .{
                .line = @intCast(count + 2),
                .round = round_name,
                .party = party,
                .name = if ((params.c >> k) & 1 == 1) test_lower_names[n] else name,
                .phone = if (phone_mode == 2) null else phone.normalize(
                    test_phones[(k + phone_mode) % test_phones.len],
                ).?,
                .invited_by = if ((params.b >> k) & 1 == 1) .groom else .bride,
                .plus_ones = plus_table[plus],
            };
            count += 1;
        }
    }
    const current = test_model.importCurrent(&test_current);
    for (current.guests) |guest| {
        if (guest.is_plus_one) reachState(run, .import_kept_plus_ones);
        if (guest.has_token) reachState(run, .import_kept_tokens);
    }
    const random = run.random();
    const buffers: import_plan.Buffers = .{
        .actions = &test_import_actions,
        .warnings = &test_import_warnings,
        .errors = &test_import_errors,
    };
    const planned = import_plan.plan(rows[0..count], &current, &random, buffers);
    // Three parties of four and two rounds are far within every limit.
    try std.testing.expectEqual(0, planned.errors.len);
    for (planned.warnings) |warning| switch (warning) {
        .limit_below_plus_ones => reachState(run, .limit_below_plus_ones),
        .phone_changed_after_invite => reachState(run, .phone_changed_after_invite),
        .party_without_phone,
        .party_not_in_file,
        .guest_not_in_file,
        .plus_one_shares_name,
        .shared_phone,
        => {},
    };
    run.apply(planned.actions);
    try expectImportKept(run);
}

/// An import never removes a guest, changes a token, or touches a plus-one. It may respell
/// a listed guest's name, only to one that matches it.
fn expectImportKept(run: *Run) !void {
    for (0..test_before.guests_count) |index| {
        const guest = &test_model.guests[index];
        const name_before = test_before.names[index].slice();
        try std.testing.expect(state.namesMatch(name_before, guest.name.slice()));
        if (!std.mem.eql(u8, name_before, guest.name.slice())) {
            try std.testing.expect(!guest.is_plus_one);
            reachState(run, .import_respelled_name);
        }
        if (!test_before.removed[index]) try std.testing.expect(!guest.removed);
        if (test_before.tokens[index]) |kept| try std.testing.expectEqualSlices(
            u8,
            kept.slice(),
            guest.invite_token.?.slice(),
        );
        const plus_one = test_before.plus_ones[index] orelse continue;
        try std.testing.expect(!guest.removed);
        try std.testing.expectEqualStrings(plus_one.name.slice(), guest.name.slice());
        try std.testing.expectEqual(plus_one.dietary, guest.dietary);
        try std.testing.expectEqual(plus_one.party, guest.party);
        try std.testing.expectEqual(plus_one.rsvp, guest.rsvp);
    }
}

/// `wedding round`: the round `byte(a, 0) % 3` of `test_rounds`; `--open` by `byte(a, 1) % 5`,
/// of none given, now, a day ago, a microsecond from now and three days from now; `--rsvp-by`
/// by `byte(a, 2) % 5`, of none given, now, an hour from now, five days from now and an hour
/// ago.
fn setRoundDates(run: *Run, a: u64) void {
    const opens = [_]?Timestamp{
        null,
        run.now,
        run.now.plus(-std.time.us_per_day),
        run.now.plus(1),
        run.now.plus(3 * std.time.us_per_day),
    };
    const closes = [_]?Timestamp{
        null,
        run.now,
        run.now.plus(std.time.us_per_hour),
        run.now.plus(5 * std.time.us_per_day),
        run.now.plus(-std.time.us_per_hour),
    };
    const round_state = test_model.roundState(test_rounds[byte(a, 0) % test_rounds.len]);
    const input: operator.RoundInput = .{
        .opens_at = opens[byte(a, 1) % opens.len],
        .rsvp_closes_at = closes[byte(a, 2) % closes.len],
    };
    const decision = operator.decideRoundDates(round_state, input);
    run.apply(decision.slice());
    reach(run, decision.outcome);
}

/// `wedding move-party`: the party `byte(a, 0) % 4` of `test_parties` to the round
/// `byte(a, 1) % 3` of `test_rounds`.
fn moveParty(run: *Run, a: u64) void {
    const party_id = test_model.findParty(test_parties[byte(a, 0) % test_parties.len]);
    const round_name = test_rounds[byte(a, 1) % test_rounds.len];
    var input: operator.MoveInput = .{ .party = null, .round_name = null };
    if (party_id) |id| input.party = .{
        .id = id,
        .round_name = test_model.round(test_model.party(id).round).name.slice(),
    };
    if (test_model.findRound(round_name) != null) input.round_name = round_name;
    const decision = operator.decideMoveParty(input);
    run.apply(decision.slice());
    reach(run, decision.outcome);
}

/// Byte `index` of `value`, counting from the least significant, for a step that reads several
/// small choices from one number.
fn byte(value: u64, index: u3) u8 {
    return @truncate(value >> (@as(u6, index) * 8));
}

/// `wedding unlink-email` for the email `a` picks.
fn unlinkEmail(run: *Run, a: u64) !void {
    const owner = test_model.emailOwner(run.email(a));
    const guest = test_model.emailGuest(run.email(a));
    const decision = operator.decideUnlinkEmail(guest, run.now);
    run.apply(decision.slice());
    reach(run, decision.outcome);
    const id = owner orelse return;
    // Unlinking is the one change that removes a verified email.
    test_before.verified_emails[slot(id, test_model.guests_count)] = null;
    for (test_model.sessions[0..test_model.sessions_count], 0..) |*session, index| {
        if (session.guest != id) continue;
        try std.testing.expect(session.revoked_at != null);
        if (!test_before.revoked[index]) reachState(run, .unlinked_with_sessions);
    }
}

/// The `choice`th listed guest, counting round, or null when the model has none.
fn pickListed(choice: u64) ?GuestId {
    return pickGuest(choice, .listed);
}

/// The `choice`th guest, listed or plus-one when `kind` is `any`, counting round, or null
/// when there is none. With `listed_or_none`, one more choice than there are listed guests
/// picks none.
fn pickGuest(choice: u64, kind: enum { listed, any, listed_or_none }) ?GuestId {
    const model = &test_model;
    var count: usize = 0;
    for (model.guests[0..model.guests_count]) |*each| {
        count += @intFromBool(!each.removed and (kind == .any or !each.is_plus_one));
    }
    const choices = count + @intFromBool(kind == .listed_or_none);
    if (choices == 0) return null;
    var wanted = choice % choices;
    for (model.guests[0..model.guests_count], 0..) |*each, index| {
        if (each.removed or (kind != .any and each.is_plus_one)) continue;
        if (wanted == 0) return idAt(GuestId, index);
        wanted -= 1;
    }
    return null;
}

/// `wedding reset-invite` for the listed guest `a` picks, or for nobody.
fn resetInvite(run: *Run, a: u64) !void {
    const id = pickGuest(a, .listed_or_none);
    const guest = if (id) |found| test_model.operatorGuest(found) else null;
    const sent = if (id) |found| test_model.guestAt(found).invite_sent_at != null else false;
    const decision = operator.decideResetInvite(guest);
    run.apply(decision.slice());
    reach(run, decision.outcome);
    try std.testing.expectEqual(sent, decision.outcome == .reset);
    if (id) |found| try std.testing.expectEqual(null, test_model.guestAt(found).invite_sent_at);
}

/// `wedding send-invites` reaching the listed guest `a` picks, with `--invited-by` by
/// `(a >> 32) % 3`, of none, the bride and the groom, run for the guest's own round, or when
/// bit 40 of `a` is set for the round after it, as when the guest moved since the run began.
/// A text it decides to send is recorded as the command records it, after the hand-off.
fn sendInvite(run: *Run, a: u64) !void {
    const id = pickListed(a) orelse return;
    const filters = [_]?state.Inviter{ null, .bride, .groom };
    const guest = test_model.inviteGuest(id);
    const other = (a >> 40) & 1;
    const input: operator.SendInput = .{
        .round_id = @fromBackingInt(@backingInt(guest.round_id) + @as(i64, @intCast(other))),
        .guest = guest,
        .invited_by = filters[(a >> 32) % filters.len],
    };
    const decision = operator.decideSendInvite(input, run.now);
    reach(run, decision.outcome);
    if (decision.outcome == .send) {
        const record = operator.decideRecordSent(.{
            .guest = test_model.inviteGuest(id),
            .texted = guest.phone.?,
        }, run.now);
        try std.testing.expectEqual(.recorded, record.outcome);
        run.apply(record.slice());
    }
    // A second run texts nobody the first one texted.
    var again = input;
    again.guest = test_model.inviteGuest(id);
    if (decision.outcome == .send) {
        try std.testing.expect(operator.decideSendInvite(again, run.now).outcome != .send);
    }
}

/// `wedding set-rsvp` for the guest `a` picks, listed or plus-one, to `b % 3` of pending, yes
/// and no, in that guest's party, or when bit 8 of `b` is set in the party of the guest `c`
/// picks.
fn operatorSetRsvp(run: *Run, params: Params) void {
    const guest = pickGuest(params.a, .any) orelse return;
    const in_party = if ((params.b >> 8) & 1 == 1) pickGuest(params.c, .any).? else guest;
    var members: [limits.party_guests_max]state.Member = undefined;
    const party = test_model.partyState(test_model.guestAt(in_party).party, &members);
    const rsvps = [_]state.Rsvp{ .pending, .yes, .no };
    const input: rsvp.OperatorInput = .{ .guest = guest, .rsvp = rsvps[params.b % rsvps.len] };
    const decision = rsvp.decideOperatorSet(&party, input, run.now);
    run.apply(decision.slice());
    reach(run, decision.outcome);
}

/// `wedding plus-one` for the party of the listed guest `a` picks: `add` when bit 0 of `b` is
/// clear and `remove` when it is set, with the name `(b >> 8) % 4` of `test_plus_one_names`
/// and the dietary need `(b >> 16) % 3`.
fn operatorPlusOne(run: *Run, params: Params) !void {
    const guest = pickListed(params.a) orelse return;
    const party_id = test_model.guestAt(guest).party;
    var members: [limits.party_guests_max]state.Member = undefined;
    const party = test_model.partyState(party_id, &members);
    const name = test_plus_one_names[(params.b >> 8) % test_plus_one_names.len];
    if (params.b & 1 == 0) {
        const form: forms.PlusOneForm = .{
            .name = name,
            .dietary = dietary_choices[(params.b >> 16) % dietary_choices.len],
        };
        const decision = plus_ones.decideAdd(&party, &form, .operator, run.now);
        run.apply(decision.slice());
        reach(run, decision.outcome);
        try expectWithinLimit(party_id, party.plusOnesCount());
    } else if (plus_ones.findByName(&party, name)) |plus_one| {
        const decision = plus_ones.decideRemove(&party, plus_one, .operator, run.now);
        run.apply(decision.slice());
        reach(run, decision.outcome);
    }
}

fn checkInvariants() !void {
    const model = &test_model;
    for (model.guests[0..model.guests_count], 0..) |*guest, index| {
        if (guest.removed) continue;
        // No two guests share an email.
        if (guest.email) |email| try std.testing.expectEqual(
            idAt(GuestId, index),
            model.emailOwner(email).?,
        );
        if (guest.email_verified_at != null) try std.testing.expect(guest.email != null);
        // A verified email never changes.
        if (index < test_before.guests_count) if (test_before.verified_emails[index]) |verified| {
            try std.testing.expect(guest.email_verified_at != null);
            try std.testing.expectEqualStrings(verified.slice(), guest.email.?.slice());
        };
        // Every plus-one is a yes with no email, phone or token.
        if (!guest.is_plus_one) continue;
        try std.testing.expectEqual(.yes, guest.rsvp);
        try std.testing.expect(
            guest.email == null and guest.phone == null and guest.invite_token == null,
        );
        try std.testing.expect(guest.invited_by == null);
    }
    for (model.sessions[0..model.sessions_count]) |*session| {
        if (session.revoked_at != null) continue;
        const guest = model.guestAt(session.guest);
        // A session belongs to a guest with an email.
        try std.testing.expect(guest.email != null);
        // Once a code is accepted for a guest, that guest has no unverified session.
        if (guest.email_verified_at != null) try std.testing.expect(session.verified);
    }
    for (model.emails[0..model.emails_count]) |*email| {
        // Every send was claimed first, and no row is tried more than its attempts allow.
        try std.testing.expect(email.attempts <= limits.outbox_attempts_max);
        if (email.sent_at != null) try std.testing.expect(email.attempts >= 1);
    }
}

/// The outcomes of every decision a step calls. The coverage test expects the model corpus to
/// reach each of their tags.
const outcome_types = [_]type{
    claim.ViewOutcome,
    claim.Outcome,
    login.RequestOutcome,
    login.CodeOutcome,
    login.SessionOutcome,
    login.LogoutOutcome,
    rsvp.Outcome,
    rsvp.OperatorOutcome,
    plus_ones.AddOutcome,
    plus_ones.ChangeOutcome,
    plus_ones.RemoveOutcome,
    member_email.Outcome,
    operator.RoundOutcome,
    operator.MoveOutcome,
    operator.UnlinkOutcome,
    operator.ResetOutcome,
    operator.SendOutcome,
    outbox.RetryOutcome,
};

/// The outcomes of decisions a guest reaches only through a session. A session in a round
/// that has not opened signs nobody in, so no step reaches their `round_not_open`; each
/// decision's example tests do. This holds because a guest step loads the session and the
/// party at one instant, so a handler must use one `now` for the whole request.
const signed_in_outcomes = [_]type{
    rsvp.Outcome,
    plus_ones.AddOutcome,
    plus_ones.ChangeOutcome,
    plus_ones.RemoveOutcome,
    member_email.Outcome,
};

/// The cases an invariant is about, which a corpus that reached every outcome could miss.
const ReachedState = enum {
    unopened_link,
    claim_in_closed_round,
    unverified_session_revoked,
    session_in_unopened_round,
    session_marked_seen,
    logout_left_other_session,
    import_kept_plus_ones,
    import_kept_tokens,
    import_respelled_name,
    limit_below_plus_ones,
    phone_changed_after_invite,
    unlinked_with_sessions,
    party_at_limit,
};

/// One bit per tag of each of `outcome_types`, and one per `ReachedState`.
const Reached = struct {
    outcomes: [outcome_types.len]u64 = @splat(0),
    states: u64 = 0,
};

comptime {
    assert(@typeInfo(ReachedState).@"enum".field_names.len <= 64);
    for (outcome_types) |Outcome| {
        assert(@typeInfo(OutcomeTag(Outcome)).@"enum".field_names.len <= 64);
    }
}

fn OutcomeTag(comptime Outcome: type) type {
    return if (@typeInfo(Outcome) == .@"union") std.meta.Tag(Outcome) else Outcome;
}

fn outcomeIndex(comptime Outcome: type) usize {
    inline for (outcome_types, 0..) |listed, index| {
        if (listed == Outcome) return index;
    }
    @compileError("add " ++ @typeName(Outcome) ++ " to outcome_types");
}

fn reach(run: *Run, outcome: anytype) void {
    const Outcome = @TypeOf(outcome);
    const tag = if (@typeInfo(Outcome) == .@"union") std.meta.activeTag(outcome) else outcome;
    const bit: u6 = @intCast(@backingInt(tag));
    run.reached.outcomes[comptime outcomeIndex(Outcome)] |= @as(u64, 1) << bit;
}

fn reachState(run: *Run, reached: ReachedState) void {
    run.reached.states |= @as(u64, 1) << @backingInt(reached);
}

/// The states visible in the model after a step.
fn reachStates(run: *Run) void {
    const model = &test_model;
    for (0..model.parties_count) |index| {
        var members: [limits.party_guests_max]state.Member = undefined;
        const party = model.partyState(idAt(PartyId, index), &members);
        const count = party.plusOnesCount();
        if (count > 0 and count == party.max_plus_ones) reachState(run, .party_at_limit);
    }
}

/// One step of a hand-written sequence.
const Planned = struct { Step, Params };

/// The Smith input that makes `checkSequence` import with `import` and then take `steps`.
fn sequence(comptime import: Params, comptime steps: []const Planned) []const u8 {
    comptime {
        var choices: [3 + 5 * steps.len + 1]state.FuzzChoice = undefined;
        choices[0..3].* = .{ .{ .int = import.a }, .{ .int = import.b }, .{ .int = import.c } };
        for (steps, 0..) |planned, index| {
            const step, const params = planned;
            choices[3 + 5 * index ..][0..5].* = .{
                .{ .eos = false },
                .{ .int = @backingInt(step) },
                .{ .int = params.a },
                .{ .int = params.b },
                .{ .int = params.c },
            };
        }
        choices[choices.len - 1] = .{ .eos = true };
        const final = choices;
        return state.fuzzInput(&final);
    }
}

// Picks the sequences use. Guest `i` of the import is token `4 * i`: Rivera's Ana, Bo, Cy
// and Di are guests 0 to 3, Okafor's 4 to 7 and Park's 8 to 11. Email `n` is
// `test_emails[n - 1]`, and bit 32 of the email's number sends from the second IP.
const wrong_code = 1 << 32;
const park_in_round_2: Params = .{ .a = 1 << 14 };
const lee_party = 3;
const round_3 = 2;
const to_round = 1 << 8;

/// A guest claims, signs in, and does everything a party page does, right and wrong.
const corpus_party_page = sequence(park_in_round_2, &.{
    .{ .logout, .{} },
    .{ .use_session, .{} },
    .{ .view_link, .{ .a = 3 } },
    .{ .view_link, .{ .a = 4 * 8 } },
    .{ .view_link, .{ .a = 0 } },
    .{ .claim, .{ .a = 4 * 8, .b = 1 } },
    .{ .claim, .{ .a = 0, .b = 1 } },
    .{ .view_link, .{ .a = 0 } },
    .{ .claim, .{ .a = 0, .b = 2 } },
    .{ .claim, .{ .a = 4 * 1, .b = 1 } },
    // Ana, from her link alone: Bo's email is refused, her own is hers to set.
    .{ .set_member_email, .{ .a = 0, .b = 5, .c = 1 } },
    .{ .set_member_email, .{ .a = 0, .b = 1, .c = 0 } },
    .{ .request_code, .{ .a = 1 } },
    .{ .enter_code, .{ .a = 1 | wrong_code } },
    .{ .enter_code, .{ .a = 1 } },
    .{ .enter_code, .{ .a = 5 } },
    .{ .use_session, .{ .a = 0 } },
    .{ .use_session, .{ .a = 1 } },
    .{ .save_rsvp, .{ .a = 1 } },
    .{ .save_rsvp, .{ .a = 1, .b = 1 } },
    .{ .save_rsvp, .{ .a = 1, .b = 1 << 16 } },
    .{ .add_plus_one, .{ .a = 1, .b = 0 } },
    .{ .add_plus_one, .{ .a = 1, .b = 0 } },
    .{ .add_plus_one, .{ .a = 1, .b = 1 } },
    .{ .add_plus_one, .{ .a = 1, .b = 3 } },
    .{ .update_plus_one, .{ .a = 1, .b = 1 << 8, .c = 4 } },
    .{ .update_plus_one, .{ .a = 1, .b = 1 << 8, .c = 4 } },
    .{ .update_plus_one, .{ .a = 1, .b = 2, .c = 4 } },
    .{ .update_plus_one, .{ .a = 1, .b = 0, .c = 0 } },
    .{ .remove_plus_one, .{ .a = 1, .c = 5 } },
    .{ .remove_plus_one, .{ .a = 1, .c = 0 } },
    .{ .set_member_email, .{ .a = 1, .b = 5, .c = 1 } },
    .{ .set_member_email, .{ .a = 1, .b = 5, .c = 1 } },
    .{ .set_member_email, .{ .a = 1, .b = 5, .c = 2 } },
    .{ .set_member_email, .{ .a = 1, .b = 3, .c = 0 } },
    .{ .set_member_email, .{ .a = 1, .b = 3, .c = 4 } },
    .{ .request_code, .{ .a = 2 } },
    .{ .request_code, .{ .a = 5 } },
    .{ .request_code, .{ .a = 5 } },
    .{ .request_code, .{ .a = 5 } },
    .{ .request_code, .{ .a = 5 } },
    .{ .enter_code, .{ .a = 5 | wrong_code } },
    .{ .enter_code, .{ .a = 5 | wrong_code } },
    .{ .enter_code, .{ .a = 5 | wrong_code } },
    .{ .enter_code, .{ .a = 5 | wrong_code } },
    .{ .enter_code, .{ .a = 5 | wrong_code } },
    .{ .enter_code, .{ .a = 5 } },
    .{ .logout, .{ .a = 1 } },
    .{ .use_session, .{ .a = 1 } },
});

/// Time passes and the operator works: rounds open, close and move, invites go out and are
/// reset, the list is imported again, and an email is unlinked.
const corpus_operator = sequence(park_in_round_2, &.{
    .{ .claim, .{ .a = 0, .b = 1 } },
    .{ .request_code, .{ .a = 1 } },
    .{ .enter_code, .{ .a = 1 } },
    .{ .request_code, .{ .a = 1 } },
    .{ .enter_code, .{ .a = 1 } },
    .{ .logout, .{ .a = 2 } },
    .{ .advance_time, .{ .a = 5 } },
    .{ .advance_time, .{ .a = 0 } },
    .{ .use_session, .{ .a = 1 } },
    .{ .request_code, .{ .a = 1 } },
    // To the soonest boundary ahead, the code's expiry.
    .{ .advance_time, .{ .a = 9 } },
    .{ .enter_code, .{ .a = 1 } },
    .{ .claim, .{ .a = 4 * 4, .b = 3 } },
    .{ .enter_code, .{ .a = 3 } },
    .{ .set_round_dates, .{ .a = round_3 } },
    .{ .set_round_dates, .{ .a = (4 << 8) | (1 << 16) } },
    .{ .set_round_dates, .{ .a = (2 << 8) | (3 << 16) } },
    .{ .set_round_dates, .{ .a = (2 << 8) | (3 << 16) } },
    .{ .move_party, .{ .a = lee_party } },
    .{ .move_party, .{ .a = round_3 * to_round } },
    .{ .move_party, .{ .a = 0 } },
    .{ .move_party, .{ .a = to_round } },
    .{ .use_session, .{ .a = 1 } },
    .{ .send_invite, .{ .a = 0 } },
    .{ .move_party, .{ .a = 0 } },
    .{ .send_invite, .{ .a = 0 } },
    .{ .send_invite, .{ .a = 0 } },
    .{ .send_invite, .{ .a = 1 | (2 << 32) } },
    .{ .reset_invite, .{ .a = 12 } },
    .{ .reset_invite, .{ .a = 0 } },
    .{ .reset_invite, .{ .a = 0 } },
    .{ .send_invite, .{ .a = 0 } },
    .{ .add_plus_one, .{ .a = 1, .b = 0 } },
    .{ .operator_set_rsvp, .{ .a = 0, .b = 1 } },
    .{ .operator_set_rsvp, .{ .a = 0, .b = 1 } },
    .{ .operator_set_rsvp, .{ .a = 12, .b = 1 } },
    .{ .operator_set_rsvp, .{ .a = 4, .b = 1 | (1 << 8), .c = 0 } },
    .{ .operator_plus_one, .{ .a = 0, .b = 1 } },
    .{ .operator_plus_one, .{ .a = 0, .b = 0 } },
    .{ .import_list, .{ .a = 1 << 16, .b = 1 << 12, .c = 1 } },
    .{ .set_round_dates, .{ .a = (2 << 8) | (4 << 16) } },
    .{ .save_rsvp, .{ .a = 1 } },
    .{ .add_plus_one, .{ .a = 1, .b = 1 } },
    .{ .update_plus_one, .{ .a = 1, .c = 4 } },
    .{ .remove_plus_one, .{ .a = 1, .c = 4 } },
    .{ .set_member_email, .{ .a = 1, .b = 4, .c = 1 } },
    .{ .claim, .{ .a = 4 * 1, .b = 4 } },
    .{ .unlink_email, .{ .a = 1 } },
    .{ .unlink_email, .{ .a = 2 } },
    // Every round closed an hour ago: a send is refused.
    .{ .set_round_dates, .{ .a = 0 | (2 << 8) | (4 << 16) } },
    .{ .set_round_dates, .{ .a = 1 | (2 << 8) | (4 << 16) } },
    .{ .set_round_dates, .{ .a = 2 | (2 << 8) | (4 << 16) } },
    .{ .send_invite, .{ .a = 0 } },
});

/// One IP sends ten emails in an hour, and its next claim is refused.
const corpus_rate_limit = sequence(.{}, &.{
    .{ .claim, .{ .a = 4 * 0, .b = 1 } },
    .{ .claim, .{ .a = 4 * 1, .b = 2 } },
    .{ .claim, .{ .a = 4 * 2, .b = 3 } },
    .{ .claim, .{ .a = 4 * 3, .b = 4 } },
    .{ .request_code, .{ .a = 1 } },
    .{ .request_code, .{ .a = 1 } },
    .{ .request_code, .{ .a = 1 } },
    .{ .request_code, .{ .a = 2 } },
    .{ .request_code, .{ .a = 2 } },
    .{ .request_code, .{ .a = 2 } },
    .{ .claim, .{ .a = 4 * 4, .b = 5 } },
    // The worker sends a code, fails one, waits at the cap, and sets a refused row aside.
    .{ .send_email, .{ .a = 1 } },
    .{ .send_email, .{ .a = 1, .b = 2 } },
    .{ .send_email, .{ .a = 0 } },
    .{ .send_email, .{ .a = 1, .c = 7 } },
    // Rows 1 to 4 are confirmations and 5 to 10 login codes: 5 was sent and 6 set aside. A
    // retry refuses the sent row, one the worker still has, and an id with no row.
    .{ .retry_email, .{ .a = 5 } },
    .{ .retry_email, .{ .a = 7 } },
    .{ .retry_email, .{ .a = 0 } },
    // The account is refused for 7, which keeps its attempts and goes after 8, which gets a
    // 503, then 7 no answer, each keeping its attempts. 8 is sent, so the provider is up, and 7
    // fails five times for its own reasons.
    .{ .send_email, .{ .a = 1, .b = 3 } },
    .{ .send_email, .{ .a = 1, .b = 4 } },
    .{ .send_email, .{ .a = 1, .b = 5 } },
    .{ .send_email, .{ .a = 1, .b = 0 } },
    .{ .send_email, .{ .a = 1, .b = 2 } },
    .{ .send_email, .{ .a = 1, .b = 2 } },
    .{ .send_email, .{ .a = 1, .b = 2 } },
    .{ .send_email, .{ .a = 1, .b = 2 } },
    .{ .send_email, .{ .a = 1, .b = 2 } },
    // 7, failed, and 6, set aside, are queued again, until 6's address is unlinked.
    .{ .retry_email, .{ .a = 7 } },
    .{ .retry_email, .{ .a = 6 } },
    .{ .unlink_email, .{ .a = 1 } },
    .{ .retry_email, .{ .a = 6 } },
    // Ten minutes on, code 9 has expired.
    .{ .advance_time, .{ .a = 3 } },
    .{ .retry_email, .{ .a = 9 } },
});

const model_corpus: []const []const u8 = &.{
    corpus_party_page,
    corpus_operator,
    corpus_rate_limit,
};

test "the model corpus reaches every outcome and state" {
    var reached: Reached = .{};
    for (model_corpus) |entry| {
        var smith: std.testing.Smith = .{ .in = entry };
        try checkSequence(&reached, &smith);
    }
    var missing: [4096]u8 = undefined;
    var w: std.Io.Writer = .fixed(&missing);
    inline for (outcome_types, 0..) |Outcome, index| {
        const info = @typeInfo(OutcomeTag(Outcome)).@"enum";
        inline for (info.field_names, info.field_values) |name, value| {
            const exempt = comptime std.mem.eql(u8, name, "round_not_open") and
                std.mem.indexOfScalar(type, &signed_in_outcomes, Outcome) != null;
            const hit = reached.outcomes[index] & (@as(u64, 1) << value) != 0;
            if (!exempt and !hit) try w.print("{s}.{s}\n", .{ @typeName(Outcome), name });
        }
    }
    inline for (@typeInfo(ReachedState).@"enum".field_names, 0..) |name, bit| {
        if (reached.states & (@as(u64, 1) << bit) == 0) try w.print("state {s}\n", .{name});
    }
    try std.testing.expectEqualStrings("", w.buffered());
}
