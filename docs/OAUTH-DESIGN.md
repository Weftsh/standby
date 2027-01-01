# Standby — OAuth portal login (design, Jan 1, 2027)

Lundin's direction: portal login is OAuth, with multiple core providers.
This is the human-auth layer. It does not replace API keys (machine auth
for queues) or the admin token (provisioning). Build target: milestone 3,
on top of the Postgres store (milestone 2.5).

## Providers

Core v1: **GitHub** and **Google** — decided by Lundin Jan 1, 2027.
The provider layer is a small interface (authorize URL, token
exchange, userinfo) so **Apple** and **Microsoft** plug in later
without schema or flow changes. X is not an identity provider for v1.

## Flow

Authorization Code flow with PKCE, per provider:

1. `GET /auth/{provider}/start` — sets a short-lived `state` cookie
   (random, 10 min), redirects to the provider with `state` + PKCE
   challenge.
2. `GET /auth/{provider}/callback` — verifies `state` against the
   cookie, exchanges the code (with PKCE verifier), fetches userinfo.
3. Resolve identity (below), create a session, set the session cookie,
   redirect to the portal home.
4. `POST /auth/logout` — deletes the session row, clears the cookie.

Rules: a `state` mismatch or a replayed code is a hard failure (403,
logged). No silent account creation from an unverified email — the
provider must assert a verified email, or the login completes without
an email on file and queue billing stays blocked until one is added.

## Identity resolution & linking

- `oauth_identities` is keyed by (provider, provider_subject) — the
  provider's stable user id (`sub`), never the email.
- First login with a new identity: create a `users` row + identity row.
- If the provider asserts a **verified** email that matches an existing
  user, link the identity to that user (this is how GitHub and Google
  logins land on one Standby account).
- A signed-in user can link another provider explicitly from settings;
  that path never merges by email, it uses the live session.
- One user can hold several identities; an identity belongs to exactly
  one user. Unlinking the last identity is refused (lockout guard).

## Data model (Postgres, additive to events/snapshots)

- `users` — id, email (nullable, unique when present), display_name,
  created_at.
- `oauth_identities` — id, user_id FK, provider, provider_subject,
  email_at_provider, created_at; unique (provider, provider_subject).
- `sessions` — id, user_id FK, token_hash (only the hash is stored),
  created_at, expires_at, last_seen_at, user_agent, ip. Sliding 30-day
  expiry, refreshed at most once per hour.
- `queue_members` — queue_id, user_id, role (`owner` | `admin` |
  `viewer`); a queue's creator is its first owner. This realizes the
  PRD's free, unlimited portal logins with Owner/Admin/Viewer roles.

## Sessions & cookies

- Cookie: `standby_session`, opaque random token (256-bit), HttpOnly,
  Secure (in production), SameSite=Lax, Path=/.
- Only the token's hash is stored; a database leak does not leak live
  sessions. Logout and revocation delete the row — effect is immediate.
- Portal pages and any browser-facing API authenticate by session;
  `/v1/*` API traffic keeps using queue API keys. The two never mix:
  a session cookie does not authorize API calls, an API key does not
  open the portal.

## Configuration

Per provider, from env (secrets never in the repo, never in chat):

- `STANDBY_OAUTH_GITHUB_CLIENT_ID` / `_SECRET`
- `STANDBY_OAUTH_GOOGLE_CLIENT_ID` / `_SECRET`
- `STANDBY_PUBLIC_URL` — base for callbacks, e.g.
  `https://onstandby.dev`; local dev uses
  `http://127.0.0.1:8795` with callbacks
  `/auth/github/callback`, `/auth/google/callback`.

App registrations: GitHub OAuth App under the Weftsh org (Juno can
create this with existing access); Google OAuth client needs Lundin's
Google Cloud project (his action, or a connector when available).

## Deterministic checks (fix-it-twice applies)

In `blood test` + smoke, against a local mock OAuth provider plus the
real flow shape:

- `state` mismatch on callback -> 403, no session created.
- Code replay (same code twice) -> second exchange fails, no session.
- Session token stored hashed (known-answer check on the stored row).
- Expired session -> 401 on portal routes; revoked session -> 401.
- Email linking: second provider with the same verified email lands
  on the same user; unverified email never auto-links.
- API-key routes reject session cookies and vice versa.

## Dashboard / portal UI — design rule

Lundin (Jan 1, 2027): the dashboard stays clean under the unslop
design method — his standing design rule. For the portal that means:
inventory every label/number/action before styling and preserve values
exactly; spacing snapped to the 4/6/8/12/16/20/24/32 scale; one idea
per block; aligned edges; tabular numbers wherever figures line up;
body contrast ≥ 4.5:1; visible keyboard focus; one primary action per
view; and a short before/after report with the delivery, flagging
anything that looks like a source mistake rather than silently fixing
it. Standby's own dark/violet brand system carries over from the
landing page.

## Build order (milestone 3)

1. Tables + identity/session core in Blood, mock provider, checks.
2. GitHub provider live (real OAuth App), local end-to-end login.
3. Google provider (once the OAuth client exists).
4. Portal skeleton: login page, account page (identities, queues,
   roles) — the deposit-to-queue provisioning hook plugs in here.
