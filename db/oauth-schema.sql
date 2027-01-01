-- Standby OAuth portal login — Postgres schema (milestone 3, track A).
--
-- Spec: docs/OAUTH-DESIGN.md (OAuth portal login, Jan 1, 2027).
-- These tables are ADDITIVE to the gateway's events/snapshots tables.
-- On this branch the same model is stored behind the persist.blood
-- event interface (event kinds: user / identity / session /
-- session_touch / session_end / member); the Postgres migration on
-- main folds this file in and swaps the storage layer — the gateway's
-- oauth.blood swap points are marked POSTGRES-SWAP.
--
-- Identity is keyed by (provider, provider_subject) — the provider's
-- stable user id, never the email. Sessions store only the token hash.

create table if not exists users (
    id           bigserial primary key,
    email        text unique,            -- nullable; unique when present
    display_name text not null default '',
    created_at   timestamptz not null default now()
);

create table if not exists oauth_identities (
    id                bigserial primary key,
    user_id           bigint not null references users(id),
    provider          text not null,     -- 'github' | 'google' | ...
    provider_subject  text not null,     -- provider's stable user id (sub)
    email_at_provider text not null default '',
    created_at        timestamptz not null default now(),
    unique (provider, provider_subject)
);

create table if not exists sessions (
    id          bigserial primary key,
    user_id     bigint not null references users(id),
    token_hash  text not null unique,    -- hex BLAKE2b-512; the token itself is never stored
    created_at  timestamptz not null default now(),
    expires_at  timestamptz not null,    -- sliding: +30 days on refresh
    last_seen_at timestamptz not null default now(),
    user_agent  text not null default '',
    ip          text not null default ''
);
create index if not exists sessions_user_idx on sessions(user_id);

create table if not exists queue_members (
    queue_id text not null,
    user_id  bigint not null references users(id),
    role     text not null check (role in ('owner', 'admin', 'viewer')),
    primary key (queue_id, user_id)
);
create index if not exists queue_members_user_idx on queue_members(user_id);
