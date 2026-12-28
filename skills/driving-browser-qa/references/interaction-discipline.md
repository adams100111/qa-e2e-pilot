# Interaction Discipline (ADR-0015)

The agent is a **human look-and-feel QA tester, never an AI that works around the UI to
pass**. If the action-under-test cannot be done through the real UI, that **is a bug** —
never something forced via `browser_evaluate`, the driver's own API, a raw `agent-browser` command, the terminal, or direct
state. This document is the human-readable discipline; the machine gate that enforces it
lives in `checkpointing-qa-memory`'s `checkpoint.sh` / `check-action-trace.js`.

## 1. Core invariant — "Act like a human, observe like a machine"

Every criterion runs **Arrange → Act → Assert**, each with distinct tool rights.

| Phase | What it is | Tool rights |
|---|---|---|
| **Arrange** | reach the precondition (login as persona, seed disposable env, navigate to the feature) — NOT the action under test | UI or seeded creds/storageState; API/DB writes ONLY in a disposable env (`allowApiWrites`+marker), never the action under test |
| **Act** | perform the **action-under-test** | **UI-ONLY**: `browser_click/type/fill_form/press_key/select_option/hover/drag/file_upload` on genuine affordances; real link/button navigation. **Forbidden:** `browser_evaluate` that sets `.value`/clicks/calls app fns/dispatches events; `browser_run_code_unsafe`; direct API/DB/localStorage write; URL-skip of a gated step |
| **Assert / Observe** | bake, recompute, detect | read-only anything: `browser_evaluate`-read (getComputedStyle, localStorage read, DOM query, UX detectors, observe-round), console/network reads, screenshot, read-only probe fetch |

**UI-impossible = `fail @ FE`** (confidence `high`), never `blocked`, never a workaround.
The **oracle** remains the arbiter: a control that *correctly* rejects an invalid input
(per the spec) is a `pass` reached through the human path; a missing/disabled/broken
affordance for a spec'd action is a `fail`.

A recorded `browser_evaluate` is read XOR mutate — never both. A read-only evaluate
(`getComputedStyle`, `*.getItem`, `querySelector*` reads, `return <expr>`) is OBSERVE and
always allowed, on any phase. A mutating evaluate (assignment to `.value`/`.checked`/
`.innerHTML`, a call to `.click()`/`.submit()`/`.dispatchEvent(`, a storage/network write)
found on the **act** path is a workaround and gate-rejected, regardless of intent.

## 1a. Durable act bracket (resumability)

A **mutating** criterion's Act phase is also bracketed in the Run journal, independent of
the UI-only discipline above — this is what makes a crash mid-act detectable on resume.
`checkpointing-qa-memory`'s `mutation-flag.sh derive <criterion-json>` (the same
agent-untrusted classifier §1's gate relies on) decides whether a criterion mutates;
`journal-emit.sh` brackets its act accordingly:

- **Before** the act (the human-path UI interaction itself): `journal-emit.sh act-intent
  <run-id> <scenarioId> <criterionId> <personaId> --criterion <criterion-json> --write-set
  <json>`. Derive-gated — a non-mutating criterion's call is a no-op (nothing journaled,
  prints `SKIP non-mutating`, exit 0). When mutating, it journals
  `act_intent{key:"<runId>:<scenarioId>:<criterionId>",writeSet}`.
- **Immediately after** the act completes: `journal-emit.sh act-commit <run-id>
  <scenarioId> <criterionId> <personaId> --outcome <landed|failed|unknown>`, journaling
  `act_committed{key,outcome}` for the SAME key.

The key is always `runId:scenarioId:criterionId` — never per-attempt, so a retried act
after resume reconciles against the same tuple rather than opening a new one. An
`act_intent` with no matching `act_committed` is an **open act**
(`fold.sh`'s `fold-anomalies.json.openActs`) — the exact signal a crash mid-act leaves
behind, and what resume reconciliation (write-set re-bake) consumes. This bracket is
purely an emission concern: it records that a mutating act happened and its outcome, it
does not weaken or replace the UI-only act-phase gate above — the act itself is still
performed exclusively via `browser_click`/`type`/`fill_form`/etc. on genuine affordances.

## 1a-i. Mandatory before/after state fingerprints (Check 3)

Distinct from the journal bracket above, a `human-action` criterion's `pass` also requires a
before/after **persisted-state fingerprint** — `check-action-trace.js` Check 3 hard-dies on any
`human-action` pass whose recorded evidence lacks a `{before, after}` `fingerprints` object. The
fingerprint is captured via the SAME read-only observe path this document's Assert/Observe phase
already allows (§1's table) — never a mutating read — bracketing the act exactly like §1a's
journal calls: read the asserted state before the act, perform the act via the human-path tools,
read the same state again after. Both values are then passed to
`record-evidence.sh action-trace --fingerprint-before <…> --fingerprint-after <…>` (optionally
`--fingerprint-target <…>` for Check 3b's coverage check). The full recipe — including which
read-back path to use and how it composes with the `--save-session` delta-slice — lives in
`../SKILL.md`'s "Mandatory before/after state fingerprints (Check 3)" section; this is a doctrine
cross-reference, not a duplicate.

## 1b. Named act-phase navigate carve-outs (WS-2 C)

`browser_navigate` is **not** a human-path act tool (§1's table lists only
click/type/fill_form/press_key/select_option/hover/drag/file_upload) — following
a real link is a `browser_click` side effect, so an **act-phase `browser_navigate`
is an address-bar URL-skip** and is fail-closed by default (`check-action-trace.js`
Check 1/3). Four named exceptions (`check-action-trace.js`'s `NAV_CARVEOUTS` Set)
**LOOSEN** that gate. Each is **tag-required**:
the step must carry `carveout:"<name>"` naming one of these exact values, checked
by Set membership — an untagged act-phase navigate, or one tagged with anything
NOT in this list (a typo, `"bogus"`, an old/retired name), stays fail-closed and
is rejected as a workaround. There is no blanket allow.

| `carveout` value | Legitimate when | Example |
|---|---|---|
| `deep-link` | The action-under-test is opening a URL that arrived through a real out-of-band channel the human would have clicked (an emailed link, a shared link), not a shortcut around a gated UI flow | Following a password-reset link received by email |
| `auth-boundary` | The criterion is a negative-access/authorization probe: typing a URL directly to check whether a route correctly allows or blocks the current persona | Typing `/admin/settings` as a non-admin persona to confirm it 403s/redirects |
| `persona-switch` | The action-under-test is re-authenticating as a **different** role mid-criterion via a typed URL (a login/impersonation entrypoint), not skipping a step within the current persona's flow | Typing a login URL to switch from `member` to `admin` partway through a criterion |
| `out-of-band` | Retrieving evidence from a side channel with no UI affordance in the app itself — a test mailbox, a webhook receiver, an email/SMS provider's own inbox | Fetching a verification email from Mailpit's own web UI/API to read a code |

`deep-link` and `auth-boundary` are original; `persona-switch` and `out-of-band`
were added by Plan H3 (WS-2 C). A sixth situation — **arrange-phase entry
navigate** (reaching the feature/precondition before the act begins, e.g.
navigating to `/feature` in Arrange) — is not a carve-out at all: it is exempt
because it is not an act-phase step in the first place (§1's phase table; see
§1c below for how an unrecognized phase is handled).

## 1c. Phase enum is fail-closed on the unrecognized side

A step's `phase` must be one of `arrange` / `act` / `assert`. The gate's
fail-closed rule is **asymmetric by design**: the two recognized **non-act**
phases are exactly `arrange` and `assert`; any step whose `phase` is `act`, is
missing entirely, or is anything else unrecognized (a typo like `"weird"` or
`"observe"`) is **act-checked** — subject to the same human-path/workaround
lint as a step correctly labeled `act`. This closes the dodge where a mutation
could otherwise hide behind a bogus or omitted phase label to skip the act
filter (`steps.filter(s => s.phase === 'act')` would have silently excluded
it). Symmetrically, `carveout` is fail-closed the other direction: an unknown
value on an otherwise-act-checked `browser_navigate` is treated as **NOT**
carved out — the step remains a workaround — never silently allowed through.
Both rules mean "when in doubt, enforce," not "when in doubt, permit."

## 2. UI-impossible decision procedure

To perform action `A` needing affordance-spec `⟨role, label|testid, expected-effect⟩`:

```
E = visible interactive elements (from observe-round domDigest.interactive)
a = match(E, affordance-spec)
if a == ∅                              → UI-IMPOSSIBLE(missing)        → fail @ FE (high)
if a.disabled and no human unlock here → UI-IMPOSSIBLE(disabled)       → fail @ FE (high)
perform A via ACT_UI on a
if interaction throws / no-ops AND spec expects an effect
                                       → BROKEN-HANDLER (console err)  → fail @ FE (high)
if state changed (A completed):
       oracle_satisfied(observed) ?   → pass  :  fail @ localized-layer
if control REJECTED the input:
       spec_expects_rejection ?        → pass (correct-rejection) : fail @ FE (should-accept)
```

Every leaf is a verdict. The **oracle** distinguishes *UI-impossible* (bug) from
*correct-rejection* (pass) — the agent never decides that itself. Evidence for a
missing/disabled/broken affordance: screenshot + the enumerated affordances from
`domDigest.interactive` + any console error.

## 3. Reconciliations of shipped workarounds

- **`react-set-input.js`** → demoted to **read-only**. It reads a field's current
  `.value`/validity back for assertion; it never sets the value the action depends on.
  Act-path value entry uses `browser_type`/`browser_fill_form`.
- **`click-by-text.js`** → demoted to **resolve-only**. It finds an element by
  RTL/label text and returns its selector/metadata (or the existing
  `{ambiguous, count, candidates}` shape when several elements match); it never calls
  `.click()` in-evaluate. The act itself uses `browser_click` on the resolved selector.
- **F4 / out-of-range numeric** (e.g. `-500` on `type="number"`) → treated as a genuine
  **tool limitation**, not an app bug: `browser_type` can transiently coerce the value
  mid-entry (a human typing it does not hit this). Use the **logged opt-out**: enter via
  evaluate-set WITH `nonUiActionReason: "tool: browser_type coerces -500 on type=number"`,
  which forces confidence `low` and prints the reason in the report. F4 stays catchable
  and honest — it is not silently swept under a workaround.

## 4. Driver-optimization rules (§9)

- **Locator fallback order (accuracy).** Resolve elements in this priority, matching
  Playwright's own guidance: **`data-testid` → ARIA role → user-facing label/text →
  CSS (last resort)**. Reduces "matched the wrong element" false results.
- **`browser_route` is governed, not banned, on Playwright** (`browser.sh` always refuses it). Network interception may stub only
  **non-under-test third-party/CDN dependencies** to reduce flakiness. **Stubbing/mocking
  the backend-under-test is a forbidden workaround** — it manufactures a pass and
  violates oracle-independence. A `browser_route` that intercepts the tested backend is
  treated exactly like an evaluate-write and is gate-rejected on the act path; it is not
  in the allowlist by default and requires a `nonUiActionReason` to opt in.
- **Origin lists are NOT a write gate.** `--allowed-origins`/`--blocked-origins` are
  routing convenience only — they do not gate writes or redirects. `allowApiWrites` +
  the disposable-env marker remain the ONLY write gate; never treat an origin list as
  write-prevention.
- **Web-first waiting.** `browser_wait_for` + re-observe is the correct equivalent of
  Playwright's auto-retrying `expect()`. Never do a manual one-shot `isVisible()`-style
  read on the act path — wait, then re-observe.
- **Session-scoped isolation.** The isolation boundary is the **(identity, session)**,
  not the criterion and not the data: one context per session, reused across that
  session's criteria (never torn down per criterion). Isolation is required only where
  the test is about cross-session visibility (cross-role/authz negatives, same-identity
  concurrency/race) — elsewhere it's a default, overridable when a scenario models one
  continuous session. Under sequential-by-default (ADR-0003) ≈1 context is open at a
  time; parallel fan-out holds ≤ `maxParallel`, guarded by `maxOpenContexts`.

## 5. Clock / time-travel discipline (#7)

The act must run against **real wall-clock time**. A QA run must **never** mock, freeze, or
fast-forward the clock (`setTestNow`, `sinon.useFakeTimers`/`jest.useFakeTimers`, a
`Date.now =` override, `__defineGetter__` on `Date`, `mockdate`/`timekeeper`, or navigating
a clock-control route like `/__clock`/`/test/clock`/`?now=`) to force a time-dependent
assertion to pass. Forcing the clock manufactures a pass the same way stubbing the
backend-under-test does (§4) — it proves nothing about the real system, so it is banned by
doctrine exactly like an evaluate-write on the act path. This is a **doctrine ban, not a
hard gate**: generic time-travel detection is infeasible, so `capture-hook.sh` runs a
deterministic, best-effort pattern scan over every captured call and stamps
`advisory:"clock-control"` on a toolstream event that matches a known signal —
**advisory only**, it never blocks the call and never changes the hook's exit code. Treat
an `advisory:"clock-control"` line in the toolstream as a suspect signal worth a second
look during review, not proof of a violation on its own (a legitimate in-app feature under
test, e.g. an admin "set server time" tool, can trip the same pattern).

## 6. See also

- `../SKILL.md` — driver selection, the observe-round, the driver launch + delta-slice
  rule, the mandatory before/after fingerprint recipe (§1a-i above), and the React/RTL
  mechanics these helpers now support in a read-only/resolve-only role.
- `docs/adr/0015-human-interaction-discipline.md` — the accepted decision record.
