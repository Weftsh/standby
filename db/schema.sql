-- Standby database schema (Postgres).
--
-- This file is the canonical schema for every Standby database
-- (local dev `standby`, test `standby_test`, smoke `standby_smoke`).
-- It is applied by db/setup-local.sh and by gateway/check.sh, and the
-- gateway itself applies the gateway-store section at boot
-- (CREATE TABLE IF NOT EXISTS), so a fresh empty database just works.
--
-- ORGANIZATION — READ BEFORE EDITING: the schema is ADDITIVE.
-- Sections are appended, never rewritten, and existing tables are
-- never renamed or re-columned in place; a change to an existing table
-- is a new migration section at the bottom, not an edit of history.
-- The next planned section is the customer portal identity model
-- (users, OAuth identities, sessions, queue memberships/roles), which
-- will be appended as its own section of new tables alongside the
-- gateway store below — nothing in the gateway-store section may
-- assume it owns the whole database.

-- =====================================================================
-- Section 1: gateway store (milestones 2.5)
--
-- Postgres is the database of record for the gateway's proven event
-- model: every durable mutation is one row in standby_events, and
-- periodic full-state snapshots live in standby_snapshots. Boot =
-- newest snapshot + replay of the events after it. The event body is
-- the exact tab-separated, backslash-escaped line format the gateway
-- has always used (see gateway/persist.blood); the seq column carries
-- the sequence number that used to prefix the line in the file log.
-- =====================================================================

CREATE TABLE IF NOT EXISTS standby_events (
    seq  bigint PRIMARY KEY,
    body text NOT NULL
);

CREATE TABLE IF NOT EXISTS standby_snapshots (
    seq   bigint PRIMARY KEY,
    state text NOT NULL
);

-- =====================================================================
-- Section 2: customer portal identity (milestone 3, track A)
--
-- OAuth portal login (spec: docs/OAUTH-DESIGN.md). These are real
-- relational tables, NOT part of the gateway's event model: the
-- gateway loads them into its runtime cache at boot
-- (oauth_pg_load in gateway/oauth.blood) and writes every mutation
-- through (oauth_pg_apply). Identity is keyed by
-- (provider, provider_subject) — the provider's stable user id,
-- never the email. Sessions store only the token hash.
--
-- users.id and sessions.id are assigned by the gateway (counters
-- seeded from MAX(id) at boot, the same pattern as gateway job ids),
-- so they are plain bigint primary keys, not bigserial.
-- =====================================================================

CREATE TABLE IF NOT EXISTS users (
    id           bigint PRIMARY KEY,
    email        text UNIQUE,            -- nullable; unique when present
    display_name text NOT NULL DEFAULT '',
    created_at   timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS oauth_identities (
    id                bigserial PRIMARY KEY,
    user_id           bigint NOT NULL REFERENCES users(id),
    provider          text NOT NULL,     -- 'github' | 'google' | ...
    provider_subject  text NOT NULL,     -- provider's stable user id (sub)
    email_at_provider text NOT NULL DEFAULT '',
    created_at        timestamptz NOT NULL DEFAULT now(),
    UNIQUE (provider, provider_subject)
);

CREATE TABLE IF NOT EXISTS sessions (
    id           bigint PRIMARY KEY,
    user_id      bigint NOT NULL REFERENCES users(id),
    token_hash   text NOT NULL UNIQUE,   -- hex BLAKE2b-512; the token itself is never stored
    created_at   timestamptz NOT NULL DEFAULT now(),
    expires_at   timestamptz NOT NULL,   -- sliding: +30 days on refresh
    last_seen_at timestamptz NOT NULL DEFAULT now(),
    user_agent   text NOT NULL DEFAULT '',
    ip           text NOT NULL DEFAULT ''
);
CREATE INDEX IF NOT EXISTS sessions_user_idx ON sessions(user_id);

CREATE TABLE IF NOT EXISTS queue_members (
    queue_id text NOT NULL,
    user_id  bigint NOT NULL REFERENCES users(id),
    role     text NOT NULL CHECK (role IN ('owner', 'admin', 'viewer')),
    PRIMARY KEY (queue_id, user_id)
);
CREATE INDEX IF NOT EXISTS queue_members_user_idx ON queue_members(user_id);

-- Future sections are appended below this line.
