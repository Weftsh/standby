# Portal inventory — written before any styling

Every label, number, and action on every portal page. This is the
contract: the build preserves these values exactly, adds none, and
drops none without flagging it in DESIGN-REPORT.md.

**All account data below is SAMPLE data.** It exists to show layout
and alignment, not a real account. Every page carries the footer note
"Sample data — not a live account." Sample values are chosen to be
consistent with the PRD: $250/queue standard price, $200 founding
price locked 12 months, $50 refundable deposit, ~180 tok/s guaranteed
floor on DeepSeek V4.1 Flash (1214), 4 concurrent streams per queue,
solvent budget B = $353.00 per queue-month at the $250 price.

## Global (all pages)

- Wordmark: `STANDBY` with the violet lamp dot.
- Footer note: `Standby portal skeleton · Sample data — not a live account.`
- App pages (dashboard, settings) header nav: `Dashboard`, `Settings`,
  `Log out` (placeholder).

## login.html

One idea: sign in with an identity provider.

| # | Element | Value / label | Action |
|---|---------|---------------|--------|
| 1 | Heading | `Log in to Standby` | — |
| 2 | Context line | `Unlimited background inference for your coding agents — flat rate per work queue.` | — |
| 3 | Button | `Continue with GitHub` | real path `/auth/github/start` |
| 4 | Button | `Continue with Google` | real path `/auth/google/start` |
| 5 | Deposit note | `New to Standby? A $50 refundable deposit holds a founding queue at $200/mo, locked for 12 months.` | — |
| 6 | Link | `Reserve a queue` | `../index.html#pricing` |

No other text, links, or actions on this page.

## dashboard.html

Page heading: `Dashboard`. Plan strip: `Founding cohort — $200/mo per
queue, locked for 12 months · Standard price $250/mo · 2 queues`.

### Block 1 — Now serving (status ticket, landing-page ticket style)

| Label | Sample value |
|-------|--------------|
| Ticket head | `NOW SERVING — QUEUE agents-main` + tag `SAMPLE` |
| Burst speed | `~812 tok/s` |
| Floor · Guaranteed | `180 tok/s` |
| Median wait | `~15 sec` |
| Ticket foot | `Live network status for your queues. Floor is guaranteed — it never drops to zero.` |

### Block 2 — Your queues (one card per queue)

Queue A:

| Label | Sample value |
|-------|--------------|
| Name | `agents-main` |
| Status | `Serving` |
| Model | `deepseek-v4.1-flash` |
| Served this month | `$186.40` |
| Budget remaining | `$166.60 of $353.00` |
| Priority score | `87` |
| Concurrent streams | `4` |

Queue B:

| Label | Sample value |
|-------|--------------|
| Name | `night-batch` |
| Status | `At floor` |
| Model | `deepseek-v4.1-flash` |
| Served this month | `$352.90` |
| Budget remaining | `$0.10 of $353.00` |
| Priority score | `6` |
| Concurrent streams | `4` |

Consistency check: 186.40 + 166.60 = 353.00; 352.90 + 0.10 = 353.00.
Queue B's score of 6 (below 10) matches its `At floor` status.

Action: `New queue` (placeholder) — the section's one primary action.

### Block 3 — API keys

| Key label | Masked key | Created | Last used | Action |
|-----------|-----------|---------|-----------|--------|
| `agents-main key` | `sk-sb-••••••••4f2a` | `Dec 30, 2026` | `Jan 1, 2027` | `Revoke` (placeholder) |
| `night-batch key` | `sk-sb-••••••••9c1d` | `Jan 1, 2027` | `Jan 1, 2027` | `Revoke` (placeholder) |

Action: `Create key` (placeholder).

### Block 4 — Members

| Name | Email | Role |
|------|-------|------|
| Sam Ellis | sam@example.com | Owner |
| Priya Nair | priya@example.com | Admin |
| Tom Becker | tom@example.com | Viewer |

Note: `Portal logins are free and unlimited. You only pay per queue.`
Action: `Invite member` (placeholder).

## settings.html

Page heading: `Settings`.

### Block 1 — Profile

| Label | Sample value |
|-------|--------------|
| Name | `Sam Ellis` |
| Email | `sam@example.com` |
| Plan | `Founding cohort` |
| Member since | `Dec 30, 2026` |

Action: `Edit profile` (placeholder).

### Block 2 — Connected identities

| Provider | Identity | Status | Action |
|----------|----------|--------|--------|
| GitHub | `@samellis` | Connected | `Unlink` (placeholder) |
| Google | `sam@example.com` | Connected | `Unlink` (placeholder) |

Guard note: `At least one connected identity is required — unlinking the last one is refused.`

### Block 3 — Sessions

| Session | Detail | Status / action |
|---------|--------|-----------------|
| Chrome on macOS | `Charlotte, NC · Active now` | tag `This device` |
| Safari on iPhone | `Charlotte, NC · Last active 2 hours ago` | `Revoke` (placeholder) |

## Placeholder convention

Anything that needs the milestone-3 backend is an honest placeholder:
`href="#"` + `data-placeholder` (or a `<button data-placeholder>`),
except the two login buttons, which carry their real `/auth/...`
paths. A one-line script (portal.js) intercepts placeholder clicks
and shows the note `Not wired up yet — portal skeleton.`
