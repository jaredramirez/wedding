create type rsvp_status as enum ('pending', 'yes', 'no');
create type dietary     as enum ('none', 'gluten_free', 'vegetarian');
create type inviter     as enum ('bride', 'groom');
create type email_kind  as enum ('claim_confirmation', 'login_code');

-- A wave of invitations. Its parties share one RSVP window.
create table invite_rounds (
  id             bigint generated always as identity primary key,
  name           text not null unique,            -- 'Round 1'
  opens_at       timestamp,                       -- null: not opened; its links do not work
  rsvp_closes_at timestamp                        -- null: no deadline set yet
);

-- Created by the import, never by guests.
create table parties (
  id              bigint generated always as identity primary key,
  label           text not null unique,           -- from the guest list; never shown to guests
  round_id        bigint not null references invite_rounds (id),
  max_plus_ones   integer not null default 0 check (max_plus_ones between 0 and 8),
  message         text not null default '',       -- note from the party to the couple
  notes           text not null default '',       -- operator notes
  rsvp_updated_at timestamp,                      -- null: never submitted
  created_at      timestamp not null default (now() at time zone 'utc')
);

-- Listed guests come from the import. Plus-ones are added by their party.
create table guests (
  id                bigint generated always as identity primary key,
  party_id          bigint not null references parties (id) on delete cascade,
  name              text not null check (name <> ''),
  is_plus_one       boolean not null default false,
  invited_by        inviter,                      -- whose guest this is, and who texts them
  phone             text check (phone ~ '^\+1[2-9][0-9]{2}[2-9][0-9]{6}$'),    -- US, E.164; read by send-invites and the operator reports, never by the site
  invite_token      text unique check (invite_token ~ '^[A-Za-z0-9_-]{21}[AQgw]$'),  -- null: no phone, no link
  invite_sent_at    timestamp,                    -- null: not texted yet
  email             text unique check (email = lower(email)),     -- added by the guest
  email_verified_at timestamp,
  rsvp              rsvp_status not null default 'pending',
  dietary           dietary not null default 'none',
  created_at        timestamp not null default (now() at time zone 'utc'),
  -- Every listed guest has an inviter; a plus-one has none.
  check (is_plus_one = (invited_by is null)),
  -- A plus-one exists only while attending, and never signs in.
  check (not is_plus_one or (rsvp = 'yes' and phone is null and invite_token is null and email is null))
);
create index guests_party_id_idx on guests (party_id);
create unique index guests_party_name_idx on guests (party_id, name) where not is_plus_one;

create table sessions (
  id           bigint generated always as identity primary key,
  guest_id     bigint not null references guests (id) on delete cascade,
  token_hash   bytea not null unique,             -- SHA-256 of the cookie value
  verified     boolean not null,                  -- true only after a code was entered
  created_at   timestamp not null,
  last_seen_at timestamp not null,
  expires_at   timestamp not null,
  revoked_at   timestamp
);
create index sessions_guest_id_idx on sessions (guest_id);

create table login_codes (
  id          bigint generated always as identity primary key,
  guest_id    bigint not null references guests (id) on delete cascade,
  code_hash   bytea not null,                     -- HMAC-SHA256(SECRET_KEY, guest_id || ':' || code)
  attempts    integer not null default 0,
  created_at  timestamp not null,
  expires_at  timestamp not null,
  consumed_at timestamp
);
create index login_codes_guest_id_idx on login_codes (guest_id, created_at desc);

create table email_outbox (
  id           bigint generated always as identity primary key,
  kind         email_kind not null,
  to_email     text not null,
  subject      text not null,
  body_text    text not null,
  body_html    text not null,
  requested_ip text not null default '',          -- for rate limits
  attempts     integer not null default 0,
  last_error   text not null default '',
  provider_id  text not null default '',          -- Resend's id once sent
  created_at   timestamp not null,
  sent_at      timestamp
);
create index email_outbox_unsent_idx on email_outbox (kind, id) where sent_at is null;
create index email_outbox_to_idx on email_outbox (to_email, created_at desc);
