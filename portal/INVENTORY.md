# Portal inventory — the wired portal

Every label, value, and action on every portal page, with the live
source behind each value. The pages are shells: `portal.js` fetches
the session-authenticated `/portal/api/` endpoints on load and
renders what comes back. There is no sample data anywhere — when a
value does not exist yet, the API returns `null` and the page shows
a dash. An unauthenticated response (401) sends the browser to the
login page.

**Customer-language rule (Lundin, 2027-01-01):** no budget dollars
anywhere in the UI. The throttle is expressed only as priority
score and speed (burst / floor); served volume as tokens.

## Global (all pages)

- Wordmark: `STANDBY` with the violet lamp dot.
- App pages header nav: `Dashboard`, `Settings`, `Log out`
  (real: `POST /auth/logout`, then the login page).
- Footer note (app pages): `Standby portal · Live account data, served by your gateway.`

## login.html

One idea: sign in with an identity provider. If the visitor already
has a live session (`GET /portal/api/me` succeeds), the page
forwards straight to the dashboard.

| # | Element | Value / label | Action |
|---|---------|---------------|--------|
| 1 | Heading | `Log in to Standby` | — |
| 2 | Context line | `Unlimited background inference for your coding agents — flat rate per work queue.` | — |
| 3 | Button | `Continue with GitHub` | real path `/auth/github/start` |
| 4 | Button | `Continue with Google` | real path `/auth/google/start` |
| 5 | Deposit note | `New to Standby? A $50 refundable deposit holds a founding queue at $200/mo, locked for 12 months.` | — |
| 6 | Link | `Reserve a queue` | `../index.html#pricing` |

## dashboard.html

Page heading: `Dashboard`. Plan strip (live count):
`{n} queue(s) · Flat rate per queue — portal logins are free and unlimited.`
Source: `GET /portal/api/queues` (its length).

### Block 1 — Now serving (status ticket)

Source: `GET /portal/api/status`.

| Label | Live value |
|-------|------------|
| Ticket head | `NOW SERVING — QUEUE {name}` for one queue, `{n} QUEUES` for several, `NO QUEUES YET` for none |
| Burst speed | `burst_tok_per_sec` (fleet delivered tok/s from provider heartbeat telemetry), `—` when null (no live provider reports a rate) |
| Floor · Guaranteed | `floor_tok_per_sec` — the hero model's guaranteed floor (≈91 tok/s at the default ratio; a value rate at list price, not the ~180 marketing figure) |
| Median wait | `median_wait_secs` over the caller's queues' jobs completed in the last hour, `—` when null (nothing completed) |
| Ticket foot | `Live network status for your queues. Floor is guaranteed — it never drops to zero. A dash means there is no live data yet, not a zero.` |

### Block 2 — Your queues (one card per queue)

Source: `GET /portal/api/queues`. Empty state: a card reading
`No queues yet` with the create guidance below.

| Label | Live value |
|-------|------------|
| Name | queue id (ids are the display names) |
| Status | `Serving` / `At floor` / `Maintenance` — derived from controller state (budget exhausted → maintenance; score < 10 → at floor; else serving) |
| Model | the queue's most recent job's model; the hero model before any job |
| Priority score | controller score, 0–100 |
| Tokens served this month | gateway-counted ledger sum for the current controller month (compact format: `7`, `12.3K`, `128.4M`) |
| Speed now | burst mode: `~{fleet burst} tok/s · burst` (`—` when no telemetry); floor mode: `{floor} tok/s · at floor` (or `· maintenance rate`) |
| Concurrent streams | the per-queue cap, plus `· {n} in flight` when jobs are running |
| Plan | `plan.tier` + the tier's price (`Founding · $200/mo`, `Standard · $250/mo`) — the product price from the gateway's `plan` object, never a budget figure |
| Subscription | `plan.subscription.status` verbatim from Stripe (`Active`, `Past_due`, …) plus `· renews {date}` from `plan.subscription.next_renewal` when known; `Not started` while the queue's deposit is unconverted (`plan.subscription` null) |

Action: `New queue` — opens an inline form (name; slug rules:
letters, digits, dash, underscore, 1–64 chars). Submitting calls
`POST /portal/api/queues`; on success the new API key is revealed
once in a dashed panel (`YOUR NEW API KEY — SHOWN ONCE`) with the
note that it is never stored or shown again. Errors surface as a
toast with the server's message.

### Block 3 — API keys

One row per queue's key (the store's key model is one key per
queue). Source: the `keys` array of `GET /portal/api/queues`.

| Column | Live value |
|--------|------------|
| Label | `{queue} key` |
| Masked key | `sk-standby-••••••••{last 4}` — the suffix recorded at provisioning; the full key and its hash are never returned |
| Created | key creation date (provisioning stamp), `—` when a queue predates the stamp |
| Action / state | `Revoke` button for owner/admin callers → `POST /portal/api/queues/{id}/keys/1/revoke` (confirm dialog first); a `Revoked` pill once revoked; viewers see no button |

Block note: `One key per queue. Keys are created with their queue — creating a queue above mints its key.`

### Block 4 — Members

One row per membership across the caller's queues. Source: the
`members` array of `GET /portal/api/queues`.

| Column | Live value |
|--------|------------|
| Name | member's display name (falls back to email) |
| Email | member's email, plus `· {queue}` when the caller has several queues |
| Role | `Owner` / `Admin` / `Viewer` pill |

Block note: `Portal logins are free and unlimited. You only pay per queue.`

## settings.html

Page heading: `Settings`. Source: `GET /portal/api/me`.

### Block 1 — Profile

| Label | Live value |
|-------|------------|
| Name | `user.display_name` (email when no name) |
| Email | `user.email` |
| Member since | `user.created_at` date |

### Block 2 — Connected identities

One row per provider (GitHub, Google — both always listed).

| Column | Live value |
|--------|------------|
| Provider | `GitHub` / `Google` |
| Identity | the email recorded at that provider, or `Not connected` |
| Status | `Connected` pill when linked |

Block note: `You sign in with these providers. Signing in with a new provider whose verified email matches this account links it automatically.`

### Block 3 — Sessions

One row per live session of the caller.

| Column | Live value |
|--------|------------|
| Label | `Current session` for the caller's own, `Session` otherwise |
| Detail | `Started {date, time} · Last active {date, time}` |
| Status / action | `This device` pill for the current session; `Revoke` button otherwise → `POST /portal/api/sessions/{id}/revoke` |

Block note: `Revoking a session signs that device out everywhere. To sign out this device, use Log out.`

## Removed at wiring time (no API backs them — flagged, not faked)

- **Identity `Unlink` buttons** — there is no unlink endpoint;
  identity linking happens automatically at sign-in. Rows show
  link state only.
- **`Invite member`** — no invitation flow exists in the gateway.
  Memberships are created by provisioning (`owner_user_id`) or by
  portal queue creation.
- **`Edit profile`** — display name and email come from the OAuth
  providers; the gateway has no profile-write endpoint.
- **Standalone `Create key`** — the store's key model is one key
  per queue, minted at queue creation. A separate create-key
  action would imply a second key that cannot exist.
- **Settings `Plan` row** — the API exposes no plan/billing state
  for a user (billing gating for portal-created queues is an open
  launch decision; see BUILDING.md "Portal API").
- **Keys `Last used` column** — key use is not timestamped in the
  store; the column showed sample data only.
- **Session device/location strings** (`Chrome on macOS`,
  `Charlotte, NC`) — sessions record times only; no user-agent or
  geo data is stored, so rows show started/last-active times.
