---
name: driving-browser-qa
description: Use when executing a QA criterion that requires driving the browser — navigating pages, filling forms, clicking elements, and reading the resulting DOM, network responses, and console output to produce a verdict with evidence. Covers driver selection (agent-browser or Playwright, managed or attended), the snapshot-act-wait loop, React input mechanics, RTL/Arabic text interaction, and the pre-flight gate. Pairs with verifying-backend-persistence for baking steps and probing-apis-through-browser for network probing.
---

# Driving Browser QA

## Overview

Drive the browser as a controlled instrument: observe before every act, wait after every mutation, and treat console exceptions and unexpected HTTP errors — both surfaced automatically in the observe payload — as findings, not noise. The browser surface is evidence, not the oracle.

## When to Use

- Executing any criterion step that requires navigating, clicking, typing, or reading the UI.
- Setting up a session before a baking or probing step hands off.
- Any time a UI action precedes a backend verification.

## Pre-Flight Gate (run once per Run)

Run `scripts/preflight.sh` before the first criterion. It reads `.qa/config.json` and:

1. Checks app liveness at `baseUrl` (aborts if unreachable or non-2xx/3xx).
2. Verifies `auth.storageState` file exists and warns if older than 30 minutes.
3. Resolves the browser driver (`browser.driver`), installs what is missing, prints which one this run uses, and **aborts** if it cannot be used. Then pings each `drivers[]` entry at its platform-preset CDP endpoint; an unreachable one only warns (the criterion that needs it will be blocked).
4. Detects a cross-origin `apiOrigin` and notes that CORS+credentials will be needed for probing.
5. Captures the running build/deploy ID (Vercel `x-vercel-deployment-id` header, Next.js `buildId`, or ETag) and compares to the previous run — warns if unchanged so you know whether a fix is actually live.

**Abort conditions:** app down, the browser driver not usable, `baseUrl` missing, `auth.storageState` path configured but file absent.  
**Never print secrets.** Sessions persist via `storageState`, not credentials in logs.

## Driver Selection

`browser.driver` in `.qa/config.json` is `both` (default), `agent-browser` or `playwright`. Pre-flight resolves it; use that driver for the whole run.

- **agent-browser / both:** `bash <this skill's base directory>/../../scripts/browser.sh <capability> '<json>' --run <run-id>`.
- **playwright:** the Playwright MCP tools of the same names.

**Read [`references/driver-capabilities.md`](./references/driver-capabilities.md) before the first browser call.** It owns the agent-browser rules (scoped snapshots, sign-in, payload files, secrets, lanes, exit codes) and the capability table.

The browser is a managed one (preset `managed`; zero-config, any OS). Attended CDP — attaching to your logged-in Chrome — is opt-in via a platform preset in `drivers`:

| Preset | CDP endpoint resolved |
|---|---|
| `managed` | A browser the driver starts itself (no CDP) |
| `windows+wsl` | nameserver IP from `/etc/resolv.conf`:9222 (WSL2 NAT networking); falls back to `http://localhost:9222` if no nameserver is found (mirrored networking — set an explicit `cdpEndpoint` to override) |
| `windows` | `http://localhost:9222` |
| `wsl` | `http://localhost:9222` (a CDP server running inside WSL itself) |
| `linux` | `http://localhost:9222` |
| `mac` | `http://localhost:9222` |

**Sequential by default.** Only criteria tagged `independent`/`read-only` in the checklist, or deliberate race tests, fan out. Never parallelize write criteria.

Reference browser tools by **capability**. Both supported drivers have the **diagnostic tier** (`evaluate`, console, network response body) that baking, API reconciliation and probing need; agentic drivers usually do not. If a configured driver lacks a needed capability, record that step `blocked` — never a faked pass.

## Interaction Discipline (ADR-0015)

The agent acts as a human tester and never works around the UI to pass a criterion — see
[`references/interaction-discipline.md`](./references/interaction-discipline.md) for the
full Arrange/Act/Assert tool matrix, the UI-impossible→`fail@FE` decision procedure, the
reconciliations of `react-set-input.js`/`click-by-text.js`/the F4 opt-out, and the driver
rules (locator fallback order, `browser_route` governance, origin lists, web-first
waiting). In one paragraph: on the **act** phase, only human-path tools
(`browser_click`/`type`/`fill_form`/`press_key`/`select_option`/`hover`/`drag`/
`file_upload` + real navigation) or a **read-only** `browser_evaluate` are allowed — a
`browser_evaluate` that mutates (`.value =`, `.click()`, `.dispatchEvent(`, a storage/API
write) on the act path is a workaround, gate-rejected by `checkpointing-qa-memory`'s
`human-action` evidence kind unless the criterion carries a `nonUiActionReason`.
Read-only `browser_evaluate` is always OBSERVE and always allowed, on any phase — baking,
the observe-round, and the UX detectors all depend on it and are never flagged.

### Driver launch + per-criterion delta-slice

**On agent-browser** the independent action log is on when `humanInteraction.saveSession`
is `true` (the default). Run `browser.sh session-log` before the act, note its `count` as `N`, and after the
act (the log is written as part of each act) pass its `path` as `--session-log` and `N` as `--session-from` (step 3 below). No copy is needed.

**On Playwright it is opt-in — only when the MCP is run with `--save-session`.** The default managed
instance does NOT set it; if the driver's Playwright MCP is configured with `--save-session`
(add it to that server's args, or start the harness with `PLAYWRIGHT_MCP_SAVE_SESSION=true` and
`PLAYWRIGHT_MCP_OUTPUT_DIR=.playwright-mcp` in its environment — the only route for the plugin's
own `playwright` server), Check 0 becomes available. `scripts/preflight.sh` reports
`save-session: detected` or warns `save-session: absent` before the run, and the capture hook
re-checks for a real log at the run's third browser call — relay an `absent` warning to the
operator instead of degrading silently. When active, it writes a SINGLE
per-run `session.md` into a per-session subdir of the MCP output dir — the newest
**`.playwright-mcp/session-*/session.md`** (find it with
`ls -dt .playwright-mcp/session-*/ | head -1`); every criterion's calls append to that one file
(the directory is `humanInteraction.sessionLogDir` in `.qa/config.json`, default `.playwright-mcp`;
forward-looking — v1 discovery uses the default).
The saved format is **`### Tool call: <name>` sections, each carrying the executed Playwright
code in its `- Result` JSON `code` field** (e.g. `{"code":"await page.locator('#add').click();"}`) —
NOT the interactive `Ran Playwright code` ```js shape. `scripts/parse-session-log.js` extracts each
Result's `code` and classifies it into `{class, mutating, code}` — the classifier that bridges the
two representations (agent-reported tool calls vs. the independent code log).

Because the file is per-run, not per-criterion, each criterion must be **sliced out of it** — and the slice must be derived from the REAL file by the evidence writer, not hand-transcribed (tamper-evidence, ADR-0015 / final-review #2):

1. **Before** a `human-action` criterion's act phase (Playwright), snapshot the baseline count:
   `N = parse-session-log.js(session.md).length`. Record `N`.
2. **After** the act, copy the current `session.md` into the run dir (e.g. `evidence/<crit>/session.md`) for audit.
3. Pass the phase-tagged `steps` (including each evaluate step's `payload`) AND the real log to
   `record-evidence.sh action-trace --steps <json> --session-log <path to the copied session.md> --session-from <N>`.
   The writer runs `parse-session-log.js` on that file and slices from `N` itself, so `sessionCalls`
   is the **independent** ground truth — never an agent-hand-written array (do NOT use `--session-calls`
   for a real run; it exists only for tests). Under ADR-0003 sequential execution exactly one criterion
   acts at a time, so the delta is exactly this criterion's calls.

For a **tagged-parallel fan-out criterion** (the rare non-sequential case, see
`fanning-out-criteria`), its log is its own: on agent-browser pass the same `--lane <name>` to
`session-log`; on Playwright launch it with its OWN `--output-dir`.

### Mandatory before/after state fingerprints (Check 3)

Independent of `--save-session`, **every `human-action` criterion also requires a before/after
persisted-state fingerprint** — `checkpointing-qa-memory`'s `check-action-trace.js` Check 3 hard-dies
on a `human-action` pass whose `action-trace.json` lacks a `{before, after}` `fingerprints` object
(see `references/interaction-discipline.md` for the gate's role in the wider act-phase discipline).
Capture it with the SAME read-only observe path the rest of this skill already teaches — never a
one-off ad hoc read:

1. **Before the act**, read the persisted state the criterion's `assertedState` names (its
   `readBackPath`, e.g. the same entity/count the criterion's Baking assertion reads back) via a
   read-only `browser_evaluate`/`__qaObserve` call or a read-only bake read-back (`verifying-backend-persistence`).
   Capture the resulting value or shape as the before-fingerprint.
2. **Perform the act** via the human-path tools per the Interaction Discipline above — unchanged.
3. **After the act (and its wait)**, read the SAME `readBackPath` again the same way, for the
   after-fingerprint.
4. Pass both to the SAME `record-evidence.sh action-trace` call from the delta-slice recipe above,
   as `--fingerprint-before <json-or-text> --fingerprint-after <json-or-text>`. When the criterion
   declares `assertedState` (Step 8 of `generating-qa-checklist`), also pass
   `--fingerprint-target <json>` (`{entity, readBackPath, expectChange}`) so Check 3's coverage
   check (Check 3b) can confirm the fingerprint actually covers the asserted state, not an
   irrelevant field. The writer stores both under `action-trace.json`'s `fingerprints`/
   `fingerprintTarget` keys — this is what makes `record-evidence.sh action-trace` complete for a
   `human-action` criterion; omitting `--fingerprint-before`/`--fingerprint-after` leaves Check 3
   with nothing to reconcile and the checkpoint gate rejects the pass.

## Session Lifecycle

1. Load `auth.storageState` into the session before the first navigation (agent-browser: `browser.sh open-session --state <file>`; refused when the session attaches to a person's own browser, which keeps its own sign-in).
2. Run all steps for one criterion inside a single isolated session.
3. Persist the final `storageState` back to disk after the last criterion that modifies auth (agent-browser: `browser.sh save-state --out <file>`).
4. On Playwright close the context (`browser_close`) after the criterion resolves. On agent-browser keep the run's one session and end the run with `browser.sh close-run`.

## The Observe-Round

Per ADR-0006, the old six-call-per-step sequence (`browser_snapshot` → act → `browser_wait_for` →
`browser_console_messages` → `browser_network_requests` → `browser_snapshot`) is replaced by **one
structured observe call per round**. Acts stay separate calls; waits stay separate calls. Target
**~2 calls per step** (observe + act, plus a wait when the act mutates state) instead of ~6.

**Install once per session.** Right after loading `auth.storageState` and the first navigation,
inject `scripts/observe.js` via `browser_evaluate`. It is idempotent (`window.__qaObserveInstalled`
guard) — re-injecting it at the top of every criterion is a safe no-op. On install it patches
`console.error`/`warn`, `window.onerror`, `unhandledrejection`, `fetch`, and `XMLHttpRequest` to
buffer entries; it is read-only and never issues a request of its own. **Pass the file VERBATIM**
(on agent-browser `{"filename":"<path>"}` does it; wrapping it as `() => { <file> }` and re-indenting are fine): the block-hook recognizes the shipped
source byte-for-byte (whitespace aside) and allows it; an edited, trimmed, or comment-stripped copy
is classified like any other payload and its `window.fetch` wrapper gets it denied as mutating.

**REQUIRED — after ANY navigation, re-inject before re-observing (binding).** The interceptors
`observe.js` installs live on the current document's `window`. A full-page `browser_navigate`, a
click that triggers a full page load (not a same-document SPA `pushState`), a reload, or a
server-side redirect all give the new document a **fresh `window`** — the previous interceptors,
`window.__qaObserveInstalled`, and `window.__qaObserve` are gone. A round called against the new
document without re-injecting throws `__qaObserve is not defined`, and — worse — every console
error and every network request that fired **during the load itself** (before any interceptor
could re-attach) is captured by nothing: a 4xx/5xx on the navigating request or a load-time crash
is silently lost. SPA in-page routing (`pushState`/`replaceState`, no full load) does not reset
`window` and is unaffected. After any qualifying navigation, in this order:
1. **Re-inject `scripts/observe.js` as the FIRST action on the new document**, before any other
   observe/act. It is self-healing — the tail of the script checks
   `typeof window.__qaObserve !== 'function'` and re-runs the (idempotent) installer before
   invoking the round, so this call both re-installs and returns the first post-nav round payload
   in one `browser_evaluate` call. It never throws on a document it has never run on.
2. **Immediately also call the driver-backed `browser_console_messages` and
   `browser_network_requests`** — these are backed by the driver itself, not
   in-page JS, so they **survive navigation** and are the **source of truth for the load window**:
   every console error and every request (including the navigating document request and anything
   fired by inline `<script>`/early page code) that happened before step 1's interceptor could
   possibly attach. The in-page `observe.js` buffer is per-document and can only ever see what
   happened *after* it (re-)installs; it is not a substitute for these two calls immediately after
   a navigation. Treat findings from either source identically (finding, suspected layer, etc.) —
   do not discount a 4xx/5xx or console error just because it came from the driver-backed call
   instead of `console[]`/`network[]`.
   **This holds for EVERY navigation**, auxiliary ones included — login, persona switch, locale
   switch, logout recovery. qa-verify fails the run (`__run-checks__`) on each navigate not
   followed by `browser_network_requests` before the next one, and since 0.9.0 the block-hook
   **denies the next `browser_navigate`** until you have made that call (`enforcement.loadWindowGate:
   false` turns the live deny off; the verify-time check stays). On agent-browser `browser_navigate`
   makes and records the network read itself and prints the failures; read them. If a navigate is denied, call
   `browser_network_requests` and retry it.

**Per round, for every step inside a criterion:**

1. **Observe.** Call `browser_evaluate` with `return __qaObserve({ digestSelector: 'body', runUx: true })` — **return the whole object**; a projection such as `__qaObserve(...).domDigest.liveText` drops `console[]`/`network[]` and starves the findings channel. This ONE call returns:
   ```
   { round, console[], network[], domDigest: { liveText, interactive[] }, ux[], axe }
   ```
   `ux[]` is empty until `ux-detectors.js` has been injected on the current document (the always-on UX sweep below does that on every new document).
   **How the findings are captured (0.9.0).** Both drivers' results arrive wrapped: the Playwright MCP puts every result in a content array with markdown (`### Result` ...), so the raw `responseBody` the capture hook keeps (capped at 4000 bytes) is never the observe JSON itself — the wrapper is usually cut mid-string. The capture hook therefore extracts `console[]`/`network[]` from the FULL response into a compact `observed` field on the toolstream event (and `browser_network_requests`' `[GET] url => [200]` list likewise), and qa-verify's findings channel reads that. If the hook reports **"findings-channel check FAILED"** after your first observe round, the run is not being captured — fix the call (full object, verbatim `observe.js`) before continuing; otherwise the run verifies `UNVERIFIED`.
   - **A truncated `domDigest` is now the EXPECTED loss — re-observe, do not treat it as evidence loss.** The DOM inventory is reconstructible by calling `__qaObserve` again; the console/network arrays of a round that already happened are not. So a round whose captured response is cut off mid-`domDigest` is the cap working as designed: re-observe to get a fresh digest, and keep the `console[]`/`network[]` you already have. Never record a criterion `blocked`/`error`, and never discount a finding, because a digest came back truncated.
   - `domDigest.interactive` lists visible buttons/links/inputs with `data-testid`/label/href — this is the snapshot substitute for finding what to act on next. It does not carry a snapshot ref, so build a selector from it (prefer `[data-testid="…"]`) and pass that as the act call's `target` — `browser_click`/`browser_evaluate` accept a unique CSS selector, not only a snapshot ref. Fall back to `scripts/click-by-text.js` for RTL/label-only targeting, or a one-off `browser_snapshot` only when no stable selector exists.
   - `console[]` and `network[]` are DRAINED since the previous round — every console error/warning, `window.onerror`, unhandled rejection, and fetch/XHR that happened between rounds is already in this payload.
2. **Act.** Click (`browser_click`), type (`browser_type`), fill form (`browser_fill_form`), select (`browser_select_option`), or drag (`browser_drag` from one element to another — e.g. a kanban/dnd-kit card onto a column; `browser_drop` for dropping external data onto a target) using the selector from step 1 — a SEPARATE call from the observe. Per the interaction discipline (ADR-0015, [`references/interaction-discipline.md`](./references/interaction-discipline.md)), the act itself is UI-only; `browser_evaluate` on this path is reserved for the logged `nonUiActionReason` opt-out (§ below), never a routine substitute for typing/clicking.
3. **Wait.** After every mutation, wait for the expected next state before asserting (`browser_wait_for`) — still a separate call. Never assert immediately after an act — React renders are async.
4. **Re-observe.** Call `__qaObserve` again. Its `console[]`/`network[]` now cover everything since step 1's round, so a JavaScript exception (catches bug class: page crash on load, e.g. `p.map` on a bad envelope) or an unexpected 4xx/5xx on a mutation request (catches bug class: endpoint 400/422/500 on wizard steps, wrong route names) surfaces here exactly as it did under the old separate calls — carried in one payload instead of two extra round-trips. Treat any such entry as a **finding**, not noise, regardless of whether the DOM digest looks clean.
5. **Assert.** Compare the fresh `domDigest`/`console`/`network` to the oracle (the checklist's expected value/rule), not to what the backend code says.

**Pixel fallback stays separate.** `browser_take_screenshot` remains the tool for visual/layout/math checks needing pixel evidence — `domDigest` is a text/structure digest, not a screenshot, and does not replace it. Screenshot calls are not counted against the ~2-calls-per-step budget.

## Screenshot Evidence (mandatory, 0.10.0 — ADR-0028)

Every `pass` and `fail` is shown to the report's reader, not only asserted. Capture it through the
driver so the capture hook hashes the saved file, then record it so it is bound to that call.

1. **After — at the assertion moment** (step 5 above, once the asserted state is on screen): take
   `browser_take_screenshot` with `filename: ".qa/runs/<run-id>/evidence/<criterion-id>/screenshot-after.png"`
   (`evidence/<persona>/<criterion-id>/…` for a persona-scoped run). Viewport by default; pass
   `fullPage: true` when the asserted content is below the fold. Every pass, fail **and** blocked row
   gets one when a page is up — a fail's screenshot is the bug's first piece of evidence.
2. **Before — criteria with a UI act** (anything that clicks/types/drags in its act phase): the same
   call with `screenshot-before.png` immediately before the act.
3. **Record each one** right after taking it:
   `record-evidence.sh <run-id> <criterion-id> screenshot --phase <before|after> [--persona <id>] [--label <token>]`.
   With no other flag it binds the newest captured, unclaimed `browser_take_screenshot` and copies its
   file into the evidence dir (a no-op when the driver already saved it there). Pass `--file <path>`
   when the driver wrote somewhere else — agent-browser saves exactly where `filename` says; the Playwright MCP resolves a relative `filename` against
   its **workspace root**, which is not always the project root, and refuses absolute paths outside
   it; the capture hook records where the file actually landed. Extra shots of one criterion take
   `--label` (`screenshot-after-table.png`).
4. **What is refused at record time** (exit 1, nothing written): a file that is not what the captured
   call saved (its sha256 differs from the hook's), a pointer at any other tool, a capture another
   criterion already claimed (take a fresh one), a non-image. Take the screenshot again; never edit
   or reuse one.

`checkpoint.sh` refuses a `pass`/`fail` with no recorded screenshot on a run whose toolstream shows
a browser (fix: take and record one); `qa-verify` overrides a screenshot that was altered after
recording, reused or unbound, and degrades a pass that has none to `confidence: low`. Opt-out, only
for a driver that cannot take screenshots: `.qa/config.json` `report.requireScreenshots: false`.

**No-evidence-regression guard (binding).** The observe-round is a CONSOLIDATION of calls, never a reduction of evidence:
- Console and network status/method/URL are carried directly in every observe payload — read them every round, even when the DOM digest looks unchanged.
- A deeper read the old loop could also reach — a network **response body**, a cross-origin request the in-page buffer can't see, or a backend read-back — is still made as a separate, targeted call: `browser_network_request` for a body, or hand off to `verifying-backend-persistence` / `probing-apis-through-browser`. The observe-round removes the *redundant* per-step console/network/snapshot calls the old loop paid for even when nothing changed; it does not remove a diagnostic a step genuinely needs.
- If the configured driver's `evaluate` capability is absent (see `references/driver-capabilities.md`), the observe-round cannot run at all on that driver — record the affected step `blocked`, never silently fall back to a reduced-diagnostic loop.
- **When a finding from this payload is journaled** (`finding_observed`, see `skills/checkpointing-qa-memory/SKILL.md`), its `url` is **capped at 1024 characters** with the full length carried in a separate `urlLen` field and the untruncated url in the `detailRef` detail file under `evidence/<criterion>/findings/`. The cap exists because an event serialized above 4096 bytes is not guaranteed to append torn-free (`journal.sh`'s PIPE_BUF boundary), and a torn line is dropped by the fold, manufactures a `seq-gap`, and marks the whole run `UNVERIFIED`. **The contract requires the browser-reported, PERCENT-ENCODED url** — a 1024-**codepoint** decoded IRI breaches the byte bound even though it fits the character cap. Pass through what the driver reported; never decode a url before recording it.

## React Controlled Inputs

Typing directly into a React-managed `<input>` often does not update component state — the value appears in the DOM but React discards it on the next render. Value entry on the act path uses `browser_type`/`browser_fill_form` (per ADR-0015, act is UI-only). If a prior entry is suspected of not landing, use `scripts/react-set-input.js` to **read the field's current `.value` back for assertion** — the script is read-only (it no longer sets a value or dispatches events; see its header comment). A readback that does not match the intended value means the entry did not land and must be redone via `browser_type`/`browser_fill_form`, not patched in by the script.

### Out-of-Range / Negative Numeric Inputs (`type="number"`)

`browser_type`/fill on an `<input type="number">` sends the value keystroke-by-keystroke through the browser's native number parser. A value the input rejects mid-entry — `-500` (many browsers accept the leading `-` only once a digit follows, some reject it entirely), a bare `-`, a leading `.`, or a value colliding with `min`/`max`/`step` — can silently coerce to an **empty string**, not to `-500`. The app then reads `Number('')` → `NaN` or falls through to `0`, and a criterion asserting "negative share count is rejected" wrongly passes: the agent never actually entered a negative value, it entered nothing, and the missing validation bug is masked as a pass (see bug F4: negative share count accepted as 0-share ownership).

This is a genuine **tool limitation**, not a routine act-path substitution — per the interaction discipline (§3 reconciliations in `references/interaction-discipline.md`), it is handled through the **logged `nonUiActionReason` opt-out**, not `react-set-input.js` (which is read-only and cannot set the value):

1. Record the criterion's `nonUiActionReason: "tool: browser_type coerces -500 on type=number"` — this permits a mutating `browser_evaluate` for this one act step and forces confidence `low`.
2. Set `.value` through the native prototype setter and dispatch `input`+`change` events, then read `el.value` back — **assert it equals the value you intended** before doing anything else. If it comes back empty or truncated, the input rejected the value at the DOM level and you have not yet tested the scenario.
3. Only once the readback confirms the field holds `-500` (not `''`, not `0`) should you submit and assert the app's behavior (reject vs. accept) against the oracle, noting confidence `low` and the reason in the report.

**Rule:** for any criterion testing an out-of-range numeric (negative, zero, decimal-where-integer-expected, huge value), the verdict is unverified until you have read the field's value back and confirmed it holds the intended input — a "rejected" or "zero" outcome observed without that readback is not evidence of validation, it may just be evidence of a swallowed keystroke. And it is only reachable via the logged opt-out, not a silent workaround.

## Finding Clickable Elements by Text (RTL/Arabic)

`scripts/click-by-text.js` finds a `button`, `a`, or `[role=button/link/menuitem/option]` by trimmed visible text, stripping Unicode bidi control characters (U+200B–U+200F, U+202A–U+202E, U+2066–U+2069) so Arabic/RTL labels match correctly. It uses real geometry (`getBoundingClientRect` + computed style), so it also finds `position:fixed`/sticky controls. Inject via `browser_evaluate` to **resolve** the target — the script is resolve-only (it no longer calls `.click()` in-evaluate; see its header comment) and returns the matched element's selector/metadata for the caller to act on via `browser_click`. **When MULTIPLE visible elements share the text it returns `{ambiguous:true, count, candidates:[…]}` instead of resolving** — do NOT act on a guess: disambiguate with a more specific `[data-testid]`/container selector (or the active/topmost candidate) and re-target before clicking.

**Critical: verify where a click lands, not just that it succeeded.** The script returns `{ href, role, textContent }` for the resolved element before you click it. Check `href` against the expected URL path, then click via `browser_click` and re-observe (`domDigest`/URL) to confirm where it landed — a button that looks correct but links to a legacy route is a finding (bug class: quick-action links to `/cap-table` instead of `/governance`).

## Checking for Client-Side Exceptions

The re-observe call after every act+wait cycle already drains buffered console errors/warnings into the payload's `console[]` array. Scan it for entries containing `Uncaught`, `TypeError`, `cannot read`, or `undefined is not`. Treat any such entry as a criterion **finding** with suspected layer `FE`, record the message verbatim, and include it in the bug log. Do not dismiss an exception because the UI "looks fine" — `console[]` is diagnostic evidence, not visual evidence, and reading it is not optional just because the round otherwise looked clean.

`browser_console_messages` remains available as a direct, separate read — use it if you need console history from before `observe.js` was installed, or on a driver that lacks `evaluate` (see `references/driver-capabilities.md`).

## UX Criteria and the Always-On UX Sweep

**Which rows run the UX skills.** Decide from the row's tags and surface, never from its kind:

- A row tagged **`visual-ux` or `ux-revisit`** runs **detecting-visual-ux** in full: objective
  detectors, the click-probe, axe (when `detection.ux.axe`), the critic (per `detection.ux.critic` and
  its cost ceiling) and Step 5 adjudication. analyzing-feature-ui emits one `visual-ux` row per
  surface; qa-kit's generated `ux-revisit` rows carry both tags.
- A row tagged **`interaction-ux`**, or whose `surfaceId` is a `#dialog:`/`#sheet:` surface, also runs
  **detecting-interaction-ux** once the overlay is open.
- **Apply the row's `variant` before any detector runs**, in this order: `browser_resize` to
  `variant.viewport`, `browser_emulate_media` with `colorScheme` dark/light, then `variant.locale`
  through the app's own locale switch (a navigation: re-inject `observe.js` and call
  `browser_network_requests`). Only then inject `detecting-visual-ux/scripts/ux-detectors.js` via
  its own `browser_evaluate` (outside the per-step budget), click-probe icon-only controls and
  re-observe for `console[]`. A driver without emulate-media makes a dark row `blocked`. Reset to the
  primary variant afterwards. Detail: detecting-visual-ux Step 0 and `references/variants.md`.

**The always-on UX sweep.** On under the `ship` profile and whenever `effective-config.json` has
`detection.ux.objective: true`, in any profile. It records UX findings; it never sets a verdict.

1. **On every new document** (first visit, and after each navigation), inject `ux-detectors.js`
   once right after `observe.js`. Its return value is this page's findings, and it registers
   `window.__qaUxDetect`, so every later observe round on that document carries `ux[]`. `axe`
   holds results only when axe-core is on the page and you ran `window.axe.run()` in its own
   evaluate; axe-core is not bundled, so a page without it contributes no axe entries.
2. **Journal each `ux[]` and axe entry** as a finding (checkpointing-qa-memory `journal.sh append`):
   `{"event":"finding_observed","criterionId":"ux-sweep:<surfaceId>","source":"ux","channel":"ux-detector"|"axe","method":"<detector id, or axe:<rule-id>>","url":"<selector, capped at 1024>","status":"","originClass":"","statusClass":"","message":"<message + variant, ~200 chars>","detailRef":"evidence/ux-sweep/<file>.json"}`.
   The fold keys it on surface + detector + selector, so a re-observed entry collapses. qa-verify's
   console/network ledger checks skip `source: "ux"`.
3. **Promotion only through a planned row.** A sweep finding becomes `fail@FE` only when a
   `visual-ux` criterion for that surface runs and detecting-visual-ux adjudicates it. Never
   checkpoint a verdict from the sweep.
4. **Objective defect on a surface with no `visual-ux` row**: the plan is frozen, so do not add a
   row (that would be an out-of-plan act). Record it with
   `bash skills/detecting-visual-ux/scripts/ux-sweep.sh add .qa/runs/<run-id> '{"surfaceId":…,"detector":…,"selector":…,"message":…,"axis":…,"variant":{…},"observedIn":"<criterion-id>"}'`
   (or `@<file>`). It deduplicates on surface + detector + selector and rewrites `ux-sweep.json`
   atomically; never write that file by hand. `ux-sweep.sh list .qa/runs/<run-id>` prints the
   entries. The report lists them under "UX defects outside the plan", outside the verdict tally. Objective means `axis: "ux-objective"` or a definite-oracle
   suspicion (`content-*`, `i18n-raw-key`, `i18n-script-mismatch`, `broken-image`, `invisible-text`,
   `modal-behind-backdrop`); a heuristic suspicion (`overlap`, `critic-*`) stays in the ledger only.

## Checking Network Responses

The same re-observe call after every mutation (form submit, wizard step, save) drains matching fetch/XHR entries into the payload's `network[]` array (`{method, url, status, ok}`). Check:

- Status code: 4xx = likely a client/validation bug; 5xx = likely a server bug. Both are findings.
- Response body: if the status is unexpected, `network[]` does not carry the body — read it with the separate `browser_network_request` call. The body often names the exact field or constraint that failed. This targeted follow-up is the no-evidence-regression guard in practice: consolidation removes the redundant per-step call, not the diagnostic a failing status demands.
- Route path: confirm the request went to the expected endpoint. A 404 or a request to the wrong path (e.g. `/init` vs `/initialize`) is itself the finding.

## Iteration Cap

If a criterion does not resolve after **three UI iterations** (observe → act → wait cycle), stop. Record verdict `blocked` if the environment is preventing progress, or `error` if the tooling broke. Write what you observed (last `domDigest`, last `console[]`, last `network[]`) as evidence. Do not loop forever — a stuck criterion costs more tokens than it saves.

## Multiplicity Discipline

When a criterion requires a 0/1/N multiplicity check:
- **0-state:** assert before any create criterion runs (ordering matters — once records exist, 0-state is gone).
- **1:** create exactly one entity, bake it (read back from backend), assert count = 1.
- **N:** create additional entities, bake the list, assert count = N and correct ordering/shape.

Do not rely on a "success toast" as evidence of persistence. That is not a pass.

## Build Freshness Check

When a fix is expected to be deployed, compare the build ID captured in pre-flight to the previous run's recorded ID (`.qa/runs/.last-build-id`). If unchanged, warn the team before spending tokens on a retest — the fix may not be live. The preflight script does this automatically; surface the warning in the run report.

---

## Bundled Scripts

| Script | Purpose |
|---|---|
| `scripts/observe.js` | Install-once observe-round: drains console + network since last round, returns compact `domDigest` (ADR-0006). Payload key order is `{round, console, network, domDigest, ux, axe}` — errors before the bulky digest, so the capture hook's 4000-byte cap sacrifices the re-observable digest |
| `scripts/react-set-input.js` | Read-only (ADR-0015): reads a React-controlled input's current value/validity back for assertion |
| `scripts/click-by-text.js` | Resolve-only (ADR-0015): finds an element by visible text (LTR/RTL-safe), returns its selector/href; act via `browser_click` |
| `scripts/parse-session-log.js` | Classifies the independent action log (Playwright `session.md` or agent-browser steps) into `{class, mutating, code}` — bridges tool calls to code |
| `../../scripts/browser.sh` | The agent-browser driver: capability calls, sessions, sign-in, action log (`browser.sh help`) |
| `scripts/preflight.sh` | Browser driver + app liveness + driver ping + auth check + build-ID capture |
| `../checkpointing-qa-memory/scripts/record-evidence.sh … screenshot` | Bind a `browser_take_screenshot` file to its captured call and file it under the criterion's evidence dir (0.10.0) |

---

## Mini-Evals

### Eval 1 — Page crash on list load (bug #1: `p.map` on bad envelope)

**Situation:** The agent navigates to the templates list page and the page appears to load but the list is empty.  
**The skill should:** After the navigation + wait, re-observe (`__qaObserve`) and find `TypeError: p.map is not a function` (or similar) in the payload's `console[]`. Record it as a finding with suspected layer `FE`, verdict `fail`, and note that the envelope shape from the API did not match the component's expected array. Do not mark the criterion pass because the list is visually empty — that absence is not a confirmed 0-state until `console[]` is clean.

### Eval 2 — Wrong route name causes 500 (bug #5: `/init` vs `/initialize`)

**Situation:** The agent submits the wizard's first step and the UI shows a generic error or spinner that never resolves.  
**The skill should:** Re-observe after the submit wait. Find the matching entry in `network[]`. Read its status (500) and url (`/init`). Record a finding: suspected layer `route`, the request landed on a non-existent or wrong route. Include the path and status in the bug log. Do not retry the step — record `fail` and move on.

### Eval 3 — Legacy URL quick-action (bug #14: overview links to wrong page)

**Situation:** The agent is verifying that the overview's "Manage" quick-action navigates to the governance module.  
**The skill should:** Inject `scripts/click-by-text.js` via `browser_evaluate` with label "Manage" to RESOLVE the element (the script never clicks in-evaluate). Before clicking, inspect the returned `href`. If it resolves to `/cap-table` instead of `/governance`, record a finding immediately — the link is wrong regardless of where it navigates. Then click via `browser_click` on the resolved selector and re-observe to confirm where it landed as secondary evidence. Verdict: `fail`, suspected layer `FE`.

### Eval 4 — React input value not retained (bug class: wizard saveStep 422)

**Situation:** The agent fills a business-area field in the wizard via `browser_type`/`browser_fill_form`, proceeds to the next step, and the backend returns 422 (validation error: field required).  
**The skill should:** On the previous step, inject `scripts/react-set-input.js` (read-only) for the business-area input to read its current value back and check it matches what was typed. If the returned value is empty or stale, the `browser_type`/`browser_fill_form` entry did not land — redo entry via `browser_type`/`browser_fill_form` (never patch the value in via the script, which no longer sets) and re-check the readback. If the 422 persists after confirming the value was set, record the network response body as evidence and mark the finding at suspected layer `service` (the backend validation rule).

### Eval 5 — Stale build, fix not deployed (build-freshness check)

**Situation:** A sub-cent precision bug (bug #9: `decimal(…,2)` truncation) was patched and deployed. The agent is re-running the precision criterion.  
**The skill should:** In pre-flight, compare the build ID from the `x-vercel-deployment-id` header to `.qa/runs/.last-build-id`. If they match, warn in the run report that the build ID is unchanged and the fix may not be live before running the criterion. If the criterion then passes, note the build ID in the evidence; if it fails despite the same build ID, that is expected (fix not deployed).

### Eval 6 — Negative numeric input silently emptied (bug F4: negative share count accepted)

**Situation:** The criterion asserts that entering a negative share count (`-500`) into a `type="number"` field is rejected. The agent types `-500` via `browser_type`, submits, and the app accepts it with a 0-share ownership record — the agent is about to conclude "verdict: pass, negative rejected (coerced to 0)."  
**The skill should:** Before trusting that outcome, inject `scripts/react-set-input.js` (read-only) for the field and check the returned value. If it shows `''`/`0` instead of `-500`, the `browser_type` attempt was coerced — this is the genuine tool-limitation case in `references/interaction-discipline.md` §3: record `nonUiActionReason: "tool: browser_type coerces -500 on type=number"`, redo entry via a mutating `browser_evaluate` (native setter + `input`/`change` events, confidence forced to `low`), and read back `el.value` to confirm it now holds `-500`. Only after that readback confirms the value should the agent submit and assert against the oracle (negative share count must be rejected). If the app still accepts it as a valid write with a confirmed `-500` in the field, record a `fail` with suspected layer `service` (missing server-side validation) — not a `pass`.
