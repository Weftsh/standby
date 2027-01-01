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

-- Future sections are appended below this line.
