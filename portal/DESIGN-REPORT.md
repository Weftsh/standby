# Portal design report — unslop pre-delivery checklist

Built per the unslop method: inventory first (INVENTORY.md, commit
7ba51c1, written and pushed before any styling), then styling in
Standby's own dark/violet system copied from index.html. All account
data is sample data, marked in each page footer and with a SAMPLE tag
on the dashboard status ticket.

## Checklist

- **Inventory complete, same values** — PASS. Every label, number, and
  action in INVENTORY.md appears in the pages (verified by script
  against the HTML), and nothing was added: no extra sections, links,
  or copy. Budget arithmetic is internally consistent
  ($186.40 + $166.60 = $353.00; $352.90 + $0.10 = $353.00) and matches
  the PRD's solvent budget B = $353 at the $250 price.
- **No off-scale gaps** — PASS. Every padding/margin/gap value in
  portal.css is on the 4/6/8/12/16/20/24/32 scale (audited by grep:
  only 4, 8, 12, 16, 20, 24, 32 appear). Component sizes inherited
  from the landing page are not spacing and are unchanged: 14px card
  radius, 44–48px touch targets, 128px settings label column.
- **One primary action per view** — PASS. Login: the two provider
  buttons are the page's only actions. Dashboard sections carry at
  most one action each (New queue is the single accent-styled one).
  Settings: Edit profile only; everything else is row-level.
- **Squint test — numbers first** — PASS by construction: the
  dashboard's largest figures are the ticket stats (23px mono,
  tabular), then queue served/budget figures (16px, tabular); labels
  are 11px mono caps in the faint ink. Text never outranks numbers.
- **Body contrast ≥ 4.5:1** — PASS, computed for every text/background
  pair used: ink on paper 18.58:1, ink on panel 15.94:1, ink-soft on
  panel 7.36:1, ink-faint on panel 6.22:1 (worst pair, small labels),
  signal-ink on panel 8.59:1, signal-ink on signal-wash 7.59:1.
  Deliberate choice: no violet-filled buttons with white text — the
  landing page's known ~3.3:1 case (already flagged there as Lundin's
  brand call) is not repeated here; accents are signal-ink text or
  borders on the dark panel instead.
- **Color never the only signal** — PASS. Queue status is a text pill
  (Serving / At floor), not just a color; the current nav page is
  underlined as well as brighter; the current session is tagged
  "This device" in words.
- **Keyboard focus visible** — PASS. `:focus-visible` uses the landing
  page's own rule (2px signal-ink outline, 3px offset) on every
  interactive element; all actions are real links/buttons.
- **Works at 360px** — PASS by construction: single-column flow,
  header nav wraps, ticket stats stack vertically at ≤560px (same
  breakpoint behavior as the landing page), queue stat grids drop to
  one column of pairs, rows wrap with meta right-aligned only when
  space allows. Verified statically; no browser pass was available in
  this worktree session, so pixel-level confirmation at 360px is
  still owed when the portal is first served.
- **No clipped/overlapping text** — long mono values (queue names,
  model id, masked keys, emails) use `overflow-wrap: anywhere` inside
  flexible rows; stat values never share a line with their labels.

## Flagged, not fixed (source questions for Lundin / track A)

1. **Median wait: ~15 sec vs ~15 min.** The landing page's status
   ticket currently publishes "~15 sec"; an earlier draft said
   ~15 min, and the discrepancy was already flagged in the landing
   page's unslop pass as Lundin's call. The portal reuses the landing
   page's current published value for consistency — if the number
   changes there, it must change here too.
2. **API key format is invented sample formatting.** The masked keys
   (`sk-sb-••••••••4f2a`) are plausible-looking samples, not the format
   the milestone-2 gateway actually issues. When track A wires the
   portal, the mask format should be reconciled with the real key
   shape rather than the other way around.
3. **Provider buttons are text-only.** The GitHub/Google login buttons
   carry no brand glyphs; the landing page rule is real brand assets
   over invented ones, so no hand-drawn marks were added. Add the
   official provider marks at wiring time.

## Files

- `portal/INVENTORY.md` — the content contract (written first)
- `portal/portal.css` — shared styles, brand variables from index.html
- `portal/portal.js` — one script: placeholder-click toast, nothing else
- `portal/login.html`, `portal/dashboard.html`, `portal/settings.html`

---

## Wiring addendum (2027-01-01) — the portal is live

The skeleton above is now wired to the gateway's `/portal/api/`
(see BUILDING.md "Portal API"). What changed, in unslop terms:

- **Values preserved, sources changed.** Every label from the
  inventory still exists with the same meaning; each value now
  comes from the API at load time. The layout system, spacing
  scale (new CSS uses only 8/12/16/24 from the scale), tabular
  numbers, and contrast rules are unchanged. Two new components
  were added in the same system: the inline new-queue form and the
  dashed one-time key-reveal panel (the ticket's dashed border,
  reused).
- **Sample values replaced by real derivations.** The ticket's
  floor is the gateway's real guaranteed floor for the hero model
  (≈91 tok/s at list price), NOT the sample's 180 tok/s — the
  sample number assumed cache-hit economics the gateway does not
  meter, and showing it would have been inventing a number. Burst
  and median wait show a dash until real telemetry/completions
  exist. The plan strip's pricing line became a live queue count
  (no per-user plan state exists in the API).
- **Dropped, flagged in INVENTORY.md:** identity Unlink, Invite
  member, Edit profile, standalone Create key, the settings Plan
  row, the keys' Last used column, and session device/location
  strings — none has data behind it, so none is rendered.
- **Flagged earlier, now resolved by wiring:** the masked-key
  format (flag 2 above) is reconciled to the real key shape —
  `sk-standby-••••••••{last 4}`, suffix recorded at provisioning.
  The median-wait question (flag 1) is moot in the portal: the
  ticket shows the measured median or a dash, never a published
  constant. Provider brand glyphs (flag 3) remain text-only.
- **Not verified visually:** this pass was verified over real HTTP
  (smoke phases 30–36 assert the served pages and every API field
  the pages render) and by `node --check` on portal.js, but no
  browser screenshot pass was run in the wiring worktree — pixel
  review at desktop + 360px is still owed, same caveat as the
  original skeleton.
