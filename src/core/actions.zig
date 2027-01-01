//! Every change to the data, as a value. A decision returns actions instead of performing
//! them, and two interpreters perform them: `db/apply.zig` against Postgres and `model.zig`
//! in memory. A dry run of an operator command prints them.
//!
//! Text in an action points into the decision's input or state, so an action lives only as
//! long as they do. Rows that exist are named by id. Rounds and parties that an import may
//! be creating in the same plan are named by their unique name or label, and the
//! interpreters look them up.

const std = @import("std");
const assert = std.debug.assert;
const limits = @import("limits.zig");
const outbox = @import("outbox.zig");
const state = @import("state.zig");
const time = @import("time.zig");
const token = @import("token.zig");
const EmailAddress = @import("email_address.zig").EmailAddress;
const Phone = @import("phone.zig").Phone;

const GuestId = state.GuestId;
const PartyId = state.PartyId;
const Timestamp = time.Timestamp;

pub const Action = union(enum) {
    // Signing in.

    /// Sets a listed guest's email, unverified.
    set_email: struct { guest: GuestId, email: EmailAddress },
    /// Removes a guest's email and clears `email_verified_at`.
    clear_email: struct { guest: GuestId },
    /// Sets `email_verified_at`: a code was accepted for the guest's email.
    verify_email: struct { guest: GuestId, at: Timestamp },
    create_session: struct {
        guest: GuestId,
        token_hash: token.Hash,
        verified: bool,
        created_at: Timestamp,
        expires_at: Timestamp,
    },
    /// Revokes the guest's unverified sessions that are not revoked yet.
    revoke_unverified_sessions: struct { guest: GuestId, at: Timestamp },
    /// Revokes every session of the guest that is not revoked yet.
    revoke_sessions: struct { guest: GuestId, at: Timestamp },
    /// Revokes one session, which is not revoked yet: the one a guest logs out of.
    revoke_session: struct { session: state.SessionId, at: Timestamp },
    /// Sets `last_seen_at`, which only moves forward.
    mark_session_seen: struct { session: state.SessionId, at: Timestamp },
    create_login_code: struct {
        guest: GuestId,
        code_hash: token.Hash,
        created_at: Timestamp,
        expires_at: Timestamp,
    },
    /// Counts one wrong guess against a code.
    record_code_attempt: struct { code: state.LoginCodeId },
    consume_login_code: struct { code: state.LoginCodeId, at: Timestamp },
    /// Ends the guest's unconsumed codes, expired or not: each one's `expires_at` becomes
    /// `at` unless it is earlier already.
    end_login_codes: struct { guest: GuestId, at: Timestamp },
    /// Adds a row to `email_outbox`. The shell renders the subject and bodies from the kind
    /// and, for a login code, the code.
    queue_email: struct {
        kind: state.EmailKind,
        to: EmailAddress,
        requested_ip: []const u8,
        code: ?token.LoginCode,
        at: Timestamp,
    },

    // The outbox worker. Each changes a row that is still unsent.

    /// Counts one attempt, before the send: the row's `attempts` becomes one more than
    /// `attempts`, the count the worker loaded, and changes only while it is still that.
    claim_email: struct { email: state.OutboxId, attempts: u32 },
    /// Sets `sent_at` and `provider_id`, and clears `last_error`.
    mark_email_sent: struct { email: state.OutboxId, provider_id: []const u8, at: Timestamp },
    /// Sets `last_error` after a send that failed; the claim counted the attempt.
    record_email_failure: struct { email: state.OutboxId, last_error: []const u8 },
    /// Gives the row its last attempt, so the worker never tries it again, and a `last_error`
    /// saying why, as `outbox.writeSetAside` writes it.
    set_aside_email: struct { email: state.OutboxId, reason: outbox.Reason },
    /// Gives back the attempt the claim counted, after a send a failure of the provider's
    /// ended, and sets `last_error` as `outbox.writeProviderFailure` writes it from `failure`
    /// and `text`. It changes the row only while its `attempts` is still `attempts`, the
    /// claim's count.
    record_provider_failure: struct {
        email: state.OutboxId,
        attempts: u32,
        failure: outbox.ProviderFailure,
        text: []const u8,
    },

    // `wedding retry-email`.

    /// Sets `attempts` back to 0 and clears `last_error`, so the worker sends the row again. It
    /// changes the row only while its `attempts` is still `attempts`, the count loaded.
    retry_email: struct { email: state.OutboxId, attempts: u32 },

    // RSVPs.

    set_answer: struct { guest: GuestId, rsvp: state.Rsvp, dietary: state.Dietary },
    set_party_message: struct { party: PartyId, message: []const u8 },
    /// Sets `rsvp_updated_at`.
    mark_party_answered: struct { party: PartyId, at: Timestamp },
    /// Adds a plus-one, attending, with no email, phone or token.
    add_plus_one: struct {
        party: PartyId,
        name: []const u8,
        dietary: state.Dietary,
        at: Timestamp,
    },
    update_plus_one: struct { guest: GuestId, name: []const u8, dietary: state.Dietary },
    /// Deletes a plus-one's row.
    remove_plus_one: struct { guest: GuestId },

    // The guest list and rounds.

    /// A round that starts unopened, with no dates.
    create_round: struct { name: []const u8 },
    set_round_dates: struct {
        round: state.RoundId,
        opens_at: ?Timestamp,
        rsvp_closes_at: ?Timestamp,
    },
    create_party: struct { label: []const u8, round_name: []const u8, max_plus_ones: u8 },
    set_party_round: struct { party: PartyId, round_name: []const u8 },
    set_party_max_plus_ones: struct { party: PartyId, max_plus_ones: u8 },
    /// A listed guest, pending, with no email.
    create_guest: struct {
        party_label: []const u8,
        name: []const u8,
        phone: ?Phone,
        invited_by: state.Inviter,
        invite_token: ?token.InviteToken,
    },
    /// A listed guest's name, spelled anew: the list names them by a name that matches theirs
    /// under `state.namesMatch` and differs in its bytes. Never a plus-one.
    set_guest_name: struct { guest: GuestId, name: []const u8 },
    set_guest_phone: struct { guest: GuestId, phone: ?Phone },
    set_guest_inviter: struct { guest: GuestId, invited_by: state.Inviter },
    /// Gives a guest with no token one. A token, once set, never changes.
    set_invite_token: struct { guest: GuestId, invite_token: token.InviteToken },

    // Invitations.

    mark_invite_sent: struct { guest: GuestId, at: Timestamp },
    clear_invite_sent: struct { guest: GuestId },
};

/// What one request or command decides: its actions and its outcome. Every `Outcome` has
/// `isRefusal`, and a refusal carries no actions.
pub fn Decision(comptime Outcome: type) type {
    return struct {
        actions: [limits.actions_per_decision_max]Action = undefined,
        actions_count: u8 = 0,
        outcome: Outcome,

        const Self = @This();

        pub fn refuse(outcome: Outcome) Self {
            assert(outcome.isRefusal());
            return .{ .outcome = outcome };
        }

        pub fn slice(decision: *const Self) []const Action {
            return decision.actions[0..decision.actions_count];
        }

        pub fn add(decision: *Self, action: Action) void {
            assert(!decision.outcome.isRefusal());
            assert(decision.actions_count < limits.actions_per_decision_max);
            decision.actions[decision.actions_count] = action;
            decision.actions_count += 1;
        }
    };
}

test "a decision collects actions for an outcome that is not a refusal" {
    const Outcome = union(enum) {
        done,
        refused,
        pub fn isRefusal(outcome: @This()) bool {
            return outcome == .refused;
        }
    };
    var decision: Decision(Outcome) = .{ .outcome = .done };
    decision.add(.{ .clear_invite_sent = .{ .guest = @fromBackingInt(1) } });
    try std.testing.expectEqual(1, decision.slice().len);
    const refused = Decision(Outcome).refuse(.refused);
    try std.testing.expectEqual(0, refused.slice().len);
}
