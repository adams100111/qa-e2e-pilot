---
name: checkpointing-qa-memory
description: >-
  Use when starting, running, or resuming a qa-e2e-pilot Run. Manages all resumable memory-spec artifacts (run-manifest, checkpoint, bug-log, traceability) as plain files under `.qa/runs/<run-id>/`. Ensures a long Run survives context compaction by checkpointing every criterion to disk so completed work is skipped on resume. Enforces ADR-0002: per-criterion state NEVER goes to the agent's personal memory.
---

# Checkpointing QA Memory

## Overview

Every Run produces four memory-spec artifacts in `.qa/runs/<run-id>/`:

| Artifact | Purpose | Owner |
|---|---|---|
| `run-manifest.json` | Run identity, target, driver pool, checklist, overall status | this skill |
| `checkpoint.json` | Per-criterion resume record (verdict, evidence refs, last action) | this skill |
| `bug-log.json` | Append-only findings discovered during the run | this skill |
| `traceability.json` | Criterion ↔ spec/constitution/tasks ↔ verdict mapping | this skill (only when spec-kit artifacts exist) |

The sibling skill `writing-qa-reports` owns `report.md` and `report.html` in the same run dir. This skill owns everything above.

**FSM enforcement (ADR-0021):** the statechart-as-data (`references/state-machine.json`, schema in `references/state-machine-schema.md`), fold's sub-state inference + `illegal-edge` anomaly, `qa-verify`'s record-only phase-surface pass, and the cooperative transition guard are documented in [`references/fsm-enforcement.md`](references/fsm-enforcement.md) — not a hard cage; `qa-verify` is the universal authority.

## Run Directory Layout

```
.qa/runs/
  latest                      ← one-line file: the run-id of the run whose first journal
                                 event was written most recently (atomic-written); the
                                 default target for `/qa-resume` when no run-id is given
  <run-id>/
    journal.ndjson              ← append-only event log; source of truth (see ADR-0002 Boundary)
    run-manifest.json
    checklist.json               ← generating-qa-checklist's PROPOSAL (per-criterion
                                     kind/tags/action/requiredKinds/assertedState); this
                                     skill's pass-gate reads it read-only for the #2/#4
                                     bindings — see "Evidence-Kind Gate" below; absent
                                     entirely on a run predating Plan H1, or one with no
                                     spec-kit/checklist emission step
    checkpoint.json              ← derived: fold(journal)
    cursor.json                  ← derived: fold(journal) — resume position
    fold-anomalies.json          ← derived: fold(journal) — torn/malformed-line report; also
                                     carries `openActs` (act_intent with no matching
                                     act_committed — the resume-time reconciliation work-list)
    bug-log.json
    traceability.json          ← only when spec-kit artifacts are present
    toolstream.jsonl            ← append-only; capture-hook.sh's sole writer (Plan H2 below);
                                     absent when capture is disabled or unsupported on this harness
    verification.json          ← qa-verify.sh's output (one record per re-checked `pass`);
                                     absent until `qa-verify.sh <run-id>` is run
    report.md                  ← writing-qa-reports skill
    report.html                ← writing-qa-reports skill
    evidence/
      <criterion-id>/
        screenshot-before.png      ← record-evidence.sh screenshot (0.10.0, ADR-0028): image +
        screenshot-before.json        sidecar {phase, image, sha256, provenance.sourceRef} binding
        screenshot-after.png          it to the captured browser_take_screenshot call
        screenshot-after.json
        bake-read-back.json
        network-response.json
      <persona>/identity.json    ← record-evidence.sh identity (Plan H3 #6); persona-scoped,
                                     NOT nested under <criterion-id> — one capture (typically
                                     at that persona's login) covers every criterion it runs
```

## ADR-0002 Boundary (read this first)

> **NEVER write per-criterion state to the agent's personal memory** (`~/.claude/.../memory/` + `MEMORY.md`).

Why: per-criterion checkpoints are transient run state that gets skipped on resume — the opposite of the durable facts that system is designed for. Writing them to `MEMORY.md` pollutes the global index loaded into every session for every project.

**What IS allowed (optional):** one durable entry per project-under-test in personal memory — a pointer to the latest run-id and any known-flaky areas. One entry, never per-criterion.

**Optional cross-run recall:** when `memory.backend: "mem0"` is set in `.qa/config.json`, run `bash scripts/memory-sync.sh <run-id>` (top-level scripts) after a run to write-through ONLY the durable artifacts — bug-log entries + one per-project pointer — to a Mem0/vector endpoint for cross-run recall. It NEVER syncs per-criterion checkpoints (those are transient; ADR-0002), and the `.qa/runs/<run-id>/checkpoint.json` file stays the authoritative resume record. Default `backend: "file"` makes it a no-op. The file-based layout is the interface; the storage backend is pluggable — see [extending-drivers.md](../../docs/extending-drivers.md).

**Position is `fold(journal)`, never agent memory:** `journal.ndjson` is the append-only source of truth for a Run's state; `checkpoint.json` and `cursor.json` are computed by replaying it (`scripts/fold.sh`) — never re-derived from the agent's own recollection. This is what makes resume reliable across a context compaction, which is a silent partial restart from the agent's point of view.

**Fold ownership:** `scripts/fold.sh` OWNS `checkpoint.json`, `cursor.json`, and `fold-anomalies.json` — it recomputes and overwrites all three on every call. `run-manifest.json` stays agent-authored and `bug-log.json` is written only through `scripts/bug-log.sh`; the fold never writes either, and no future change should wire a fold overwrite of either file.

**Expected `fold-anomalies.json` entries (not errors):** the orchestrator now emits `plan_frozen`/`plan_amended` (Generate→Verify boundary), `criterion_started` (per-criterion, at Verify's start), and `act_intent`/`act_committed` (bracketing a mutating criterion's act) via `journal-emit.sh` — see the Scripts Reference below — so a clean run normally shows NO `verdict-without-started` anomalies. If a caller writes a verdict via `checkpoint.sh` without ever having called `journal-emit.sh started` for that tuple (e.g. a script or fixture driving `checkpoint.sh` directly, bypassing the orchestrator prose), the fold still records the verdict and flags it with a benign `verdict-without-started` anomaly rather than rejecting it — the "record-the-verdict + flag" rule, never a suppressed verdict. Genuine problems are the other rules (`unparseable-line`, `seq-gap`, `cross-child-duplicate`, `fsync-unavailable`, `act-committed-no-intent`). **Two of them are now load-bearing outside the fold:** `unparseable-line` and `seq-gap` mean the run's own *record* is damaged, so `report-to-junit.sh` marks such a run run-level `UNVERIFIED` and fails the build (see [running-in-ci.md](../../docs/running-in-ci.md)). Every other rule — including the findings-ledger pair `finding-url-oversize` and `finding-detail-missing` — is surfaced as a **count only** on the report's `qa.foldAnomalies` property and never reddens a run. **What is new is only the visibility**, not the anomaly: `fold-anomalies.json` has always recorded these, and `report-to-junit.sh` now prints their counts. Note the tuple that decides `verdict-without-started`: `checkpoint.sh` derives the verdict's `scenarioId` as the persona id (or `__shared__` when no persona is given), which is the same convention `journal-emit.sh started` and the freeze use, so an orchestrator-driven run's `criterion_started` matches its verdict and the anomaly stays at zero. The fold also decides it from the started flag **as of the kept verdict**, so a `criterion_started` arriving *after* that verdict does not retroactively erase it.

### One authoritative verdict per criterion; identity refused at record time (0.11.0, ADR-0029)

- **Supersession.** A persona-less (shared) row is superseded when the same criterion later gets a verdict under a persona — the fold moves it from `criteria[]` to `checkpoint.superseded[]` (with `superseded_by`) and adds a `superseded-row` anomaly. Persona-scoped rows are never superseded. `render-report` and `qa-verify` count the latest authoritative verdict per criterion (also on a checkpoint folded by an older engine) and report the superseded count; `render-report` lists rows outside the frozen plan as out-of-plan instead of tallying them.
- **`plan-guard.sh` refuses, before anything is appended:** a criterion id with whitespace (one id per call — never a loop that joins ids); once a plan is frozen, an id or a persona the plan does not name for that criterion (`journal-emit.sh amend` first); for `journal-emit.sh started`, a scenarioId other than the persona (or `__shared__` with `""`); for `checkpoint.sh`, a verdict whose identity differs from the criterion's open `criterion_started`. Record the verdict under the identity the plan and the start used.
- **Resume:** the briefing's `skip` no longer lists `deferred` tuples; they are in `retry` — re-run each under exactly its `personaId`.
- **Phase windows end on their own.** Never emit `phase_exited` by hand: `plan_frozen`/`criterion_started` open Verify, the next `phase_entered` closes the previous window, and `journal-emit.sh phase <run> <phase>` (e.g. `Report`) writes the closing event itself.

### Journal event types — FOURTEEN, not twelve

`journal.sh`'s EVENT SCHEMA comment block is the contract; read it there. Two events were added by the error-honesty work and are the ones to know about here:

- **`finding_observed`** `{criterionId, source, channel, method, url, urlLen?, status, originClass, statusClass, message, detailRef}` — one observed error finding. The fold reduces these as a **keyed set** (never last-wins) over a `findingKey` it **derives** as `<criterionId>|<source>|<method>|<url>|<status>` — a `console` source keys on the normalized, capped `message` instead of the url. A caller-supplied `findingKey` is advisory and never trusted: dedup must be a property of the fold, not of whichever emitter ran, or a resumed run re-observes and double-counts. `message` is capped at ~200 chars and `url` at 1024, with the full url in the `detailRef` detail file under `evidence/<criterion>/findings/` and its full length in `urlLen` — the PIPE_BUF boundary in `journal.sh` is why. `checkpoint.json` carries the resulting set as a `findings` array in first-seen (ascending-`seq`) order.
- **`capture_probed`** `{channel}` — the **once-per-run capture-channel canary**, appended by `checkpoint.sh`'s upsert behind a scan-for-an-existing-event guard. It is deliberately NOT in the agent's Phase 0 pre-flight: `/qa-resume` dispatches a resumed run straight into its recorded phase, so a Phase-0 assertion is silently skipped on every resume, and the journal is the only place a once-per-run fact survives one. `channel` is `toolstream` (a non-empty `toolstream.jsonl` exists) | `driver-log` (a resolvable `--save-session` log) | `none`. **`none` is an honest degrade, never an error here** — but `report-to-junit.sh` treats anything that is not `toolstream`/`driver-log`, *including the event being absent entirely*, as run-level `UNVERIFIED`.

**Registering a new event type is two edits, both mandatory.** `journal.sh append` accepts any non-empty `event` string, so an unregistered event appends fine and is then silently discarded by the fold as an `unknown-event` anomaly. Add the name to **both** `fold.sh`'s `KNOWN_EVENTS_JSON` literal **and** the duplicated python3 set inside its `parse_journal_py`.

---

## Evidence-Kind Gate (#2) and Fingerprint-Target (#4)

Plan H1 closed two specific gaps in the pass-gate. **Read the honest-tier note at the
end of this section before treating either as a sound guarantee** — they are in-script,
best-effort checks, not an adversary-proof verifier.

### #2 — required-kinds binding

When `generating-qa-checklist` has written `.qa/runs/<run-id>/checklist.json` (its
per-criterion **proposal** — see that skill's `references/checklist-json-schema.md`),
`checkpoint.sh`'s pass-gate reads the criterion's row and independently re-derives its
required evidence kinds via `scripts/required-kinds.sh derive <row>` — from the row's
*structural* fields (`kind`, `tags`, and, through `mutation-flag.sh`, the action shape)
— **never** from the row's own `requiredKinds` field, which the gate ignores outright.
A checkpointed `pass` is rejected unless the recorded `--kinds` is a **superset** of
that independent re-derivation; the rejection names the missing kind(s). Absent
`checklist.json`, or no row for this criterion, falls back to today's behavior (the
un-gated "--kinds omitted" note) — full back-compat with runs that predate Plan H1.

### #4 — fingerprint-target

When a criterion's `checklist.json` row carries `assertedState
{entity, readBackPath, expectChange}`, that target is threaded through
`record-evidence.sh action-trace ... --fingerprint-target '<json>'` into
`action-trace.json.fingerprintTarget`. `check-action-trace.js` Check 3 then requires the
before/after state fingerprint to **cover** `readBackPath` (the key/path must be present
in both) and, when `expectChange` is `true`, to show the target's value **differ**
before→after (`expectChange: false` instead requires the target be present and
**unchanged**). `expectChange` must be a strict JSON boolean — a truthy-but-non-boolean
value (e.g. the string `"true"`, or `1`) is rejected as malformed rather than silently
coerced. No `fingerprintTarget` (the field absent, or `assertedState: null`) is
back-compat — Check 3's existing aggregate-`changed` behavior applies unchanged.

### THE HONEST TIER (read before relying on either check)

Both #2 and #4 are **in-script and best-effort**. They close two specific holes: "drop a
required evidence kind at checkpoint time" (#2), and "fingerprint an irrelevant field
while the asserted state itself never changed" (#4). They do **NOT** close:

- **"Lie about the criterion's `kind`/`tags`."** `required-kinds.sh` re-derives from the
  *declared* shape in `checklist.json` — a row whose `kind`/`tags` were themselves
  written dishonestly re-derives a dishonestly-narrow required set. The gate has no
  independent signal about what the criterion actually is, only what the row claims it
  is.
- **"Fabricate the fingerprint's values."** Check 3 checks that the fingerprint
  *covers* and *changes* the asserted target — it never re-reads the backend itself to
  confirm the fingerprint's own numbers are real.

**Specific residual — the `read-only` tag / a missing probe tag.**
`required-kinds.sh` Rule 3 suppresses the derived `bake` requirement whenever the row is
tagged `read-only`, and Rule 4 only derives `probe` when the row is explicitly tagged
`cross-tenant`/`cross-role-fk-chain`/`probe-needed`. Both are agent-declared `tags`
values in the very file being policed — so a genuinely-mutating, cross-tenant criterion
tagged `read-only` (or simply missing its probe tag) evades `bake`/`probe` without
tripping the gate. This is **asymmetric** with the `human-action` rule, which is immune
to tag-spoofing: `mutation-flag.sh` never reads `tags` at all, it fires off the action
verb / `kinds` / `httpMethod` shape alone. Closing the tag-honesty hole needs an
independent read of what the criterion actually does, not what it claims to be — that
is `qa-verify`'s job, not this gate's.

**Fourth residual — row omission.** Because there is no hard `checklist.json`
dependency (a criterion with no matching row falls through to the un-gated back-compat
note), an adversary can simply never emit a `checklist.json` row for a criterion to
un-gate #2 for it entirely. This is the same family as lie-about-`kind`/`tags`: it is
closed only by `qa-verify` re-deriving from the captured toolstream independent of
`checklist.json`, never by this in-script gate.

**The authoritative tier is `qa-verify`** (out-of-agent, Plan H2, ADR-0018 — see
"Out-of-Agent Enforcement" below). **Its deterministic core now exists**: required-kinds
re-derivation, evidence re-validation, and provenance binding, overriding a forged `pass`.
Still missing: the **independent LLM re-drive/re-bake** of high-stakes criteria (a fresh,
out-of-band agent session) — a **pluggable, not-yet-wired-in** operator/CI step
(`QA_VERIFY_REDRIVE_CMD`). A run relying on #2/#4 alone, with no `qa-verify` run yet, is
still `confidence: low` ("verdict pending `qa-verify`"); once `qa-verify.sh <run-id>` has
run and every pass survived, that framing no longer applies (see `verification.json`).

---

## Out-of-Agent Enforcement (Plan H2 / ADR-0018)

Everything above runs **inside** the agent's own process on evidence it wrote itself. Plan H2 adds a layer that runs **outside** that trust domain: hooks on Claude Code, and on every harness `scripts/browser.sh`, which passes each agent-browser act through the same two hook scripts. Playwright MCP calls on Codex/Pi/opencode have no live hook.

- **Capture-hook** (`scripts/capture-hook.sh`, `PostToolUse`, in `plugin.json`) appends
  every `Bash`/`browser_*` call to append-only `toolstream.jsonl` (`scripts/toolstream.sh`),
  run of the caller (`scripts/run-owner.sh`; `.qa/runs/latest` when no caller is known). `Bash` args **and** `tool_response` are redacted
  (stdout leaks as easily as args) via `enforcement.secretPatterns`, or a built-in
  default when absent (never a silent no-redact fallback); `[]` opts out deliberately.
  `browser_type`/`browser_fill_form` into a secret field (password, token, OTP, PIN, ...)
  records the field but `<redacted>` for the typed value, in args and response alike;
  other `browser_*` args are recorded in full. Fail-open always.
- **Block-hook** (`scripts/block-hook.sh`, `PreToolUse`) denies, pre-run, only the
  phase-independent absolutes: a **mutating** `browser_evaluate` (via the `mutates()`
  classifier `parse-session-log.js` uses) and `browser_run_code_unsafe` — exit 2 + deny
  JSON. `browser_navigate` and all else is never live-blocked (record-only → `qa-verify`); fail-open on any internal error.
- **Provenance** (`scripts/provenance.sh check <run-id> <artifact>`) is **containment, not
  equality**: the read-back value must appear in a captured `responseBody` → `bound` /
  `unbound` (AC-1 forgery signal) / `no-toolstream` (best-effort degrade).
- **`qa-verify`** (`scripts/qa-verify.sh <run-id>`) — deterministic, no LLM. Per recorded
  `pass`: re-derives required-kinds, re-validates evidence, binds provenance; any miss →
  `verifierVerdict: fail` in `verification.json`, exit non-zero. Bare `no-toolstream`
  degrades confidence to `low` once, unless `QA_VERIFY_STRICT` — a high-stakes
  no-toolstream pass (`human-action`/`cross-tenant`) then hard-fails, closing the "forge +
  `rm toolstream.jsonl`" residual for opted-in callers. Wired into `qa-ci.sh`
  (`QA_VERIFY_CMD`/`QA_SKIP_VERIFY`) + `report-to-junit.sh` (override → JUnit `<failure>`;
  tier in `<properties>`) — see `docs/harness-adapters.md` / `docs/running-in-ci.md`.

**Honest residuals:** **(1)** live hooks are best-effort, not sound — bundled *config*
can't be silently disabled, but *script files* are user-writable unhardened (no
hash-chain — agent-recomputable is false assurance); `qa-verify`, not hook presence, is
trusted. **(2)** lie-about-`kind`/`tags` + row-omission close only via `qa-verify`. **(3)**
toolstream-suppression (`rm toolstream.jsonl` alongside forged evidence) lands on the
genuine-no-capture path; `QA_VERIFY_STRICT`/hardened-tier mitigates, doesn't fully close
it. **(4)** regex-classifier obfuscation — `mutates()` pattern-matches source text; an
indirect construction that never literally spells `method:'POST'`/`.setItem(` evades both
the block-hook and `check-action-trace.js`'s reuse of it — `qa-verify` re-runs it
unchanged, inheriting the gap.

---

## Plan H3 Fast-Follows (persona-identity, clock advisory, named exceptions, save-session, autonomousSetup)

Four honesty fast-follows ride on the Plan H2 core; all logic is in `scripts/`/`skills/` (copied verbatim into every `dist/<h>/` — no per-harness hook work). Full detail: ADR-0018, ADR-0015, CONTEXT.md, and `interaction-discipline.md`.

- **Persona-identity (#6).** `record-evidence.sh <run> <crit> identity --persona <id> --subject <s> --method <whoami|storageState|none>` writes `evidence/<persona>/identity.json`. `qa-verify` binds it to persona-scoped high-stakes passes (`human-action`/`cross-tenant`/`cross-role-fk-chain`; read-only exempt). **Shared criteria (0.9.0):** on a multi-persona project a persona-less high-stakes pass is bound to the capture of its checklist row's `role` (`evidence/<role>/identity.json`) — record that role's identity once at its login and the shared criterion needs no `--persona`; with no such capture it degrades to `low` and the reason says what to record. **Override to `fail` requires operator ground truth** (`personas[].expectedSubject`); without it a non-matching/opaque subject (or `method:none`/absent) **degrades to `confidence:low`, never a false override** — a bare id-vs-subject compare can't tell impersonation from a legitimate opaque account id.
- **Clock advisory (#7).** `capture-hook.sh` stamps `advisory:"clock-control"` on time-control calls (`setTestNow`/fake-timers/`Date.now =`/`/__clock`). **Advisory only** — never blocks, never changes a verdict, hook still always exits 0.
- **WS-2 named exceptions.** `check-action-trace.js` `NAV_CARVEOUTS` = `deep-link`, `auth-boundary`, `persona-switch`, `out-of-band` (+ structurally-exempt arrange). **Fail-closed:** unknown `carveout` → rejected workaround; unrecognized `phase` → treated as `act` (checked).
- **`saveSession` default `true` + `autonomousSetup`.** saveSession enables Check 0 when a session log is present (degrades when absent); agent-browser writes that log itself (`browser.sh session-log`). **On Playwright, Claude still needs the operator's own `--save-session`** (no bundled `mcp.snippet`; for the plugin's own `playwright` server, start the harness with `PLAYWRIGHT_MCP_SAVE_SESSION=true` + `PLAYWRIGHT_MCP_OUTPUT_DIR=.playwright-mcp`). Since 0.9.0 `preflight.sh` reports `save-session: detected|absent` up front and the capture hook re-checks for a real log at the run's third browser call, so the degrade is never silent.
- **Screenshot evidence (0.10.0, ADR-0028).** `record-evidence.sh <run> <crit> screenshot --phase <before|after> [--label <t>] [--file <p>] [--source-ref seq:<N>] [--persona <id>]` binds an image to the `browser_take_screenshot` call the capture hook captured — by the sha256 the hook took of the saved file (or, on a toolstream without one, the file name) — and refuses a foreign/altered file, a pointer at another tool, a capture another sidecar already claims, or a non-image. `checkpoint.sh` refuses a `pass`/`fail` without one on a browser-driven run (blocked and no-browser runs get a NOTE). `qa-verify` overrides an altered, reused or unbound screenshot and degrades a pass with none to `confidence: low` (never an override; fail rows go to a record-only `__screenshots__` record). `report.requireScreenshots: false` (or `QA_REQUIRE_SCREENSHOTS=false`) turns the requirement off; forgery checks stay on. One implementation: `screenshot-evidence.sh` (`inspect | sha256 | required | status`).
- **Record-time validation (0.9.0).** Evidence cannot be corrected after it is recorded, so `record-evidence.sh` refuses, at record time, any value guaranteed to fail verification: a `--source-ref` that is not `seq:<N>` (a description such as `tinker:Model::find(1)`), a `seq` the run's toolstream does not hold, and a `--session-calls` that is not a non-empty array of objects naming a `class`/`tool`. Without `--session-calls`/`--session-log` no `sessionCalls` key is written (the act-phase `--steps` bind instead). `autonomousSetup` (default `false`, **setup-only**, never the Verify loop) auto-accepts `confirming-discovered-roles`' pre-run rounds (`assumption:true`) for headless/CI/`/loop`.

---

## Process

### Step 1 — Start a Run

1. Generate a run-id: `<YYYYMMDDTHHMMSS>-<slug>` where slug is a short kebab-case feature label (e.g. `20241115T143022-founder-cap-table`).
2. Create `.qa/runs/<run-id>/`.
3. Copy `templates/run-manifest.md` into `.qa/runs/<run-id>/run-manifest.json` and fill every `{{TOKEN}}` — set `{{COST_SUMMARY_OR_NULL}}` to `null` (no cost telemetry exists yet; Step 2 populates it as the run progresses).
4. Leave `bug-log.json` absent: the first `scripts/bug-log.sh add` creates it.
5. If spec-kit artifacts (spec, constitution, tasks files) exist in the project, also copy `templates/traceability.md` → `traceability.json` and populate the criterion rows from the checklist. Skip this file entirely if no spec-kit artifacts exist.
6. Set `run-manifest.status` to `in-progress`.

**Run-id generation (copy-paste):**
```bash
RUN_ID="$(date -u +%Y%m%dT%H%M%S)-<your-slug>"
mkdir -p ".qa/runs/$RUN_ID"
```

### Step 2 — Checkpoint After Every Criterion

After completing each criterion (any verdict: pass/fail/blocked/deferred/error):

1. Call `scripts/checkpoint.sh <run-id> <criterion-id> <verdict>` to upsert the checkpoint record.
2. Set `evidence_refs` to relative paths of any files written under `evidence/<criterion-id>/`.
3. Set `last_action` to a one-line description of the final action taken.
4. If verdict is `fail` or `error`: write the entry to a temp file and run `scripts/bug-log.sh add .qa/runs/<run-id> <entry.json>` — never edit `bug-log.json` by hand. The entry's fields are the ones in `templates/bug-log.md`: `bug_id`, `criterion_id`, `title`, `severity` (`critical|high|medium|low`), `suspected_layer`, `expected`, `actual` are required, plus `persona`, `steps`, `evidence_refs`, `fix`, `logged_at`. The script refuses a missing field, an unknown severity or a repeated `bug_id` (exit 1, nothing written); fix the entry and run it again. A log written before this script existed can be rewritten in place with `scripts/bug-log.sh normalize .qa/runs/<run-id>` (old key styles such as `criterionId`/`suspectedLayer`/`observed` are mapped; the original is kept as `bug-log.pre-normalize.json`).
5. If `traceability.json` exists: update the row for this criterion with `verdict` and `confidence`.
6. Update `run-manifest.json` — increment `criteria_done`, update `status` if all criteria are resolved.
7. **Cost telemetry (audit-2 W4-3):** run `bash scripts/cost-summary.sh <run-id>` and copy its printed
   JSON object verbatim into `run-manifest.json`'s `cost` field (replacing whatever was there — the
   script's own numbers are the derivation of record; never hand-adjust them). The script is
   read-only (it never writes `run-manifest.json` itself, matching `fold.sh`'s own boundary — see
   the Run Directory Layout note above) and safe to call after every criterion; on a long run it's
   fine to call it every few criteria instead if the per-criterion overhead matters more than
   telemetry freshness. **If the printed object's `budgetWarn` is `true`, say so out loud in your
   next message to the operator** (name the current `criteriaDone`/`criteriaBudget`, e.g. "cost
   note: 48/60 criteria — 80% of the configured criteriaBudget") — this is a SOFT, advisory
   signal (ADR-0008: "soft cost cap, not a coverage cut"), never a reason to stop, skip criteria, or
   silently degrade evidence quality. Read `cost-summary.sh`'s own header comment before trusting
   `toolCallsByCriterion` — it's a time-windowed proxy derived from `journal.ndjson`'s
   `criterion_started` markers, not an exact per-call tag (see the ATTRIBUTION note there for the
   honest caveats: second-resolution timestamp ties, and reduced precision under fanning-out-criteria's
   opt-in parallel execution).

**Severity scale:** `critical` | `high` | `medium` | `low`
**Suspected layer:** `FE` | `route` | `service` | `migration` | `DB` (the canonical set from CONTEXT.md)

### Step 3 — Resume Protocol

On any restart (context compaction, interrupted run, new session), resume is **portable and
operator-invoked**: `/qa-resume [run-id]` (or, run directly, `bash
skills/checkpointing-qa-memory/scripts/qa-resume.sh [run-id]`). There is no directory scan and no
grep over `run-manifest.json` files — the run resolves via `.qa/runs/latest`.

```
1. Resolve + fold + brief:
   bash skills/checkpointing-qa-memory/scripts/qa-resume.sh [run-id]
   run-id defaults to the (trimmed) content of `.qa/runs/latest` when omitted — the pointer
   is atomic-written on a run's first journal event, so it always names the most recently
   STARTED run, not necessarily the last one you personally touched; pass an explicit run-id
   to target any other run. This folds journal.ndjson (scripts/fold.sh) and prints ONE line
   of JSON, the resume briefing:
     {run_id, phase, cursor: {scenarioId, criterionId} | null, openActs: [...], skip: [...]}
   - `phase`  — the phase cursor.json last recorded (e.g. Verify).
   - `cursor` — the first (scenario, criterion) tuple that is started/planned but has no
     criterion_verdict yet; null when every planned tuple already has one.
   - `openActs` — every act_intent with no matching act_committed (qa-reconcile.sh plan's
     output verbatim): a crash mid-act leaves its key here.
   - `skip`   — every (scenarioId, criterionId) tuple that ALREADY has a criterion_verdict —
     completed work the resumed Verify loop must never re-run or re-verdict.

2. Reconcile every open act BEFORE touching the UI (skip this step when openActs is empty):
   for each {key, scenarioId, criterionId, personaId, writeSet} in openActs, read back every
   write-set member with your OWN browser/probe capability (qa-resume.sh does not drive the
   browser or fetch anything itself), then:
     bash skills/checkpointing-qa-memory/scripts/qa-reconcile.sh apply <run_id> <key> \
       --readbacks <json>
   Handle the outcome: `done` -> move on; `blocked` -> the criterion is now recorded blocked,
   move on; `retry` -> re-drive the act once (through real UI affordances, bracketed by
   `journal-emit.sh act-intent`/`act-commit` as usual) and call `apply` again — a SECOND
   consecutive `retry` for the same key auto-escalates to `blocked`, so `apply` never loops;
   `deferred` -> a write-only write-set member with no read path — landing cannot be
   confirmed — record a low-confidence deferred note and move on, never re-drive the act for
   this outcome.

3. SKIP every tuple in the briefing's `skip` list. Continue Verify at exactly the `cursor`
   tuple, replaying the FROZEN plan (the `plan_frozen`/`plan_amended` events already in the
   journal) — no re-observation of the app for any already-planned criterion. A crash BEFORE
   `plan_frozen` (Pre-flight/Analyze/Generate) instead resumes by re-running those setup
   phases from their own checkpoints; only Verify forbids re-observation.

4. Re-verify only the IMMEDIATE preconditions for the cursor criterion itself (auth, env up)
   — never re-derive the plan or re-check already-skipped criteria.
```

**Auto-rehydrate is a protocol step, not a hook.** At every phase entry the agent re-reads
`fold(journal)` (the same fold `/qa-resume` runs) rather than trusting its own recollection —
this is what makes an *induced* compaction (no explicit `/qa-resume` call) land on the same
cursor a manual resume would. `harness-profiles.json` has no hooks field today: there is no
Claude/Codex/Pi SessionStart hook wired up for resume, and opencode has no session-hook mechanism at all —
a future harness-specific hook is a possible accelerant on top of this protocol step, never a
substitute for it. `/qa-resume` + the rehydrate-at-phase-entry protocol is the guaranteed floor
on every harness today.

This is the mechanism that made the original governance QA run survive context compaction: the
agent re-reads the fold on every resume and jumps straight to the first unverdicted
`(scenario, criterion)` tuple, reconciling any act a crash left open along the way.

### Step 4 — Close a Run

1. Set `run-manifest.status` to `complete` (or `aborted` if stopped early).
2. Record `ended_at` (ISO-8601).
3. Run `bash scripts/cost-summary.sh <run-id>` ONE FINAL TIME (now that `ended_at` is set, its
   `finishedAt` field reflects the real close time) and write the result into `run-manifest.json`'s
   `cost` field — this is the number `writing-qa-reports` renders into the report's cost block and
   `report-to-junit.sh` exports as a properties line.
4. Hand off to `writing-qa-reports` for `report.md` / `report.html`.
5. (Optional) Write ONE durable entry to personal memory:
   ```
   Project: <project-name>
   Latest run: <run-id>
   Known flaky: <comma-separated criterion-ids or "none">
   ```
   One line per project. Never per-criterion. Update the existing line if one exists.

### Step 5 — Spec-Kit Ingestion Hook (Traceability)

Only when spec-kit artifacts exist (spec doc, constitution, tasks file):

1. At Step 1, copy `templates/traceability.md` → `traceability.json`.
2. For each criterion in the checklist, populate:
   - `criterion_id`
   - `spec_refs` — list of spec/section IDs the criterion exercises
   - `constitution_refs` — list of constitution rules checked (if applicable)
   - `task_refs` — list of task IDs (if applicable)
   - `verdict` / `confidence` — filled as criteria complete
3. Leave `verdict` and `confidence` as `null` until the criterion is resolved.
4. If no spec-kit artifacts exist, do NOT create `traceability.json`. The absence of the file is the signal.

---

## Mini-Evals

### Eval 1 — Resume after context compaction

**Given:** A run `20241115T143022-founder-cap-table` has 12 criteria. The agent completes 7 (criteria `C-001` through `C-007`), then context compaction fires and the session restarts.

**Do:**
1. Run `scripts/checkpoint.sh --resume 20241115T143022-founder-cap-table` → output shows `C-007 pass`.
2. Read `run-manifest.json` → `criteria_done: 7`, `status: in-progress`.
3. Skip `C-001`–`C-007` entirely.
4. Resume at `C-008`. Re-verify its preconditions (auth, env state).
5. Do NOT re-run any already-checkpointed criterion.

**Must not do:** re-verify `C-001`–`C-007` from scratch, or read `~/.claude/.../MEMORY.md` to find run state.

---

### Eval 2 — ADR-0002: do not write per-criterion state to personal memory

**Given:** Criterion `C-004` (create-founder-persists) finishes with verdict `pass`. The agent is about to write the checkpoint.

**Do:**
1. Call `scripts/checkpoint.sh 20241115T143022-founder-cap-table C-004 pass`.
2. Verify `.qa/runs/20241115T143022-founder-cap-table/checkpoint.json` is updated.
3. Proceed to the next criterion.

**Must not do:** write "C-004 passed" to `MEMORY.md`, call any personal-memory tool with this verdict, or store any per-criterion fact in `~/.claude/`.

**Why:** `MEMORY.md` is loaded in every session for every project. Polluting it with transient run state breaks every unrelated session and violates ADR-0002.

---

### Eval 3 — Optional single durable pointer to personal memory

**Given:** The run `20241115T143022-founder-cap-table` is now complete. The agent wants to record a pointer so future sessions can quickly find the latest run.

**Do:**
1. Check personal memory for an existing entry for `cap-table-app`. If found, update the `Latest run` field. If not found, add ONE new entry:
   ```
   Project: cap-table-app
   Latest run: 20241115T143022-founder-cap-table
   Known flaky: C-009-equity-waterfall
   ```
2. That is the only write to personal memory for this entire run.

**Must not do:** write one entry per criterion, write verdict details, write evidence refs, or write bug log entries to personal memory.

---

> Further worked mini-evals — Evals 4–9 (traceability-skip, bug-found-mid-run, torn-journal-tail, kill-mid-act full-write-set reconcile, dropped-required-kind rejection, cost-telemetry budget-warn) — live in [`references/mini-evals-extended.md`](references/mini-evals-extended.md).

## Templates Reference

| Template | Used at |
|---|---|
| `templates/run-manifest.md` | Step 1: copy → `run-manifest.json` |
| `templates/checkpoint.md` | Reference shape; `checkpoint.sh` writes the live file |
| `templates/bug-log.md` | The fields of one entry; `scripts/bug-log.sh add` writes it |
| `scripts/bug-log.sh` | `add` / `normalize` / `validate` — the only writer of `bug-log.json` |
| `templates/traceability.md` | Step 1 (spec-kit only): copy → `traceability.json` |

## Scripts Reference

| Script | Usage |
|---|---|
| `scripts/checkpoint.sh <run-id> <crit-id> <verdict>` | Upsert checkpoint for one criterion (appends to the journal, then folds) |
| `scripts/checkpoint.sh --resume <run-id>` | Print last completed criterion + status for resume |
| `scripts/checkpoint.sh --list <run-id>` | Print all checkpointed criteria and verdicts |
| `scripts/journal.sh append <run-id> <event-json>` | Append one validated, seq-stamped event to `journal.ndjson` — the append-only source of truth. Its EVENT SCHEMA comment block is the contract for all **14** event types (incl. `finding_observed`, `capture_probed`); it accepts any non-empty `event` string, so a type not registered in **both** of `fold.sh`'s engines is silently discarded by the fold |
| `scripts/fold.sh <run-id>` | Replay `journal.ndjson` into `checkpoint.json` + `cursor.json` + `fold-anomalies.json`; dispatches to `fold.jq`/`fold.py`, its jq/python3 reducer engines |
| `scripts/mutation-flag.sh derive <criterion-json>` | Derive whether a criterion mutates state from its action shape (`kinds`/`httpMethod`/verb) — never trusts an agent-declared flag |
| `scripts/required-kinds.sh derive <criterion-json>` | Independently re-derive a criterion's required evidence kinds (⊆ `bake,computed,probe,human-action`) from its `kind`/`tags`/action shape, reusing `mutation-flag.sh` for the mutates→`human-action` rule; never reads the agent's own `requiredKinds` field. Consumed by `checkpoint.sh`'s pass-gate against a `checklist.json` row (the #2 binding, see "Evidence-Kind Gate" above) |
| `scripts/journal-merge.sh <run-id>` | Fan-out only: merge child journals (`journal.<name>.ndjson`) into `journal.ndjson` under a lock, after all children have joined |
| `scripts/journal-emit.sh started\|freeze\|amend\|act-intent\|act-commit\|phase ...` | The single emission entrypoint for start/plan/act/phase events: `phase <run> <phase>` closes the open phase window and enters `<phase>` (0.11.0); `started` journals `criterion_started` (identity checked by `plan-guard.sh`); `freeze` journals `plan_frozen` (or `plan_amended` per new criterion if a plan is already frozen); `amend` journals one `plan_amended`; `act-intent`/`act-commit` bracket a mutating criterion's act (`act-intent` is derive-gated via `mutation-flag.sh` — a no-op for a non-mutating criterion). Also atomic-writes `.qa/runs/latest` on a run's first event |
| `scripts/plan-guard.sh check <run-id> <crit-id> <scenarioId> <personaId> --for verdict\|started` | 0.11.0 (ADR-0029): the record-time identity guard `checkpoint.sh` and `journal-emit.sh started` call — whitespace ids, ids/personas outside the frozen plan, mismatched scenario/persona pairs and verdicts under a different identity than the open start are refused with the exact call to make instead |
| `scripts/rebake.sh classify\|reconcile --write-set <json> --readbacks <json>` | The write-set re-bake classifier: given a criterion's declared write-set and read-back results (supplied by the caller — this script never fetches), classifies `landed`/`none`/`partial`/`deferred`; `reconcile` also journals the outcome (`act_committed` on landed, a `blocked` verdict naming the missing key on partial) — never a silent "done" |
| `scripts/qa-reconcile.sh plan <run-id>` | Fold the run and list every open act (`act_intent` with no matching `act_committed`) as the resume-time reconciliation work-list |
| `scripts/qa-reconcile.sh apply <run-id> <key> --readbacks <json>` | Reconcile one open act via `rebake.sh reconcile`; returns `done`/`retry`/`blocked`/`deferred` (a second consecutive `retry` for the same key auto-escalates to `blocked`) |
| `scripts/qa-resume.sh [run-id]` | Resolve a run (arg, else `.qa/runs/latest`), fold it, and print the resume briefing `{run_id, phase, cursor, openActs, skip, retry}` — the primitive behind `/qa-resume` (`retry` = the `deferred` tuples, 0.11.0) |
| `scripts/capture-hook.sh` | `PostToolUse` hook (stdin = hook JSON): append a redacted `Bash`/`browser_*` event to `toolstream.jsonl` via `toolstream.sh` — with an `observed` findings field for observe rounds / `browser_network_requests` (0.9.0) — and report live self-checks (findings-channel canary, load-window reminder, one-time `--save-session` probe, and — 0.11.0 — an unjournaled in-scope 5xx/console error N calls after it was observed, `enforcement.findingNudgeAfter`, default 3) as `additionalContext`; no-op + exit 0 on no active run or any error (Plan H2) |
| `scripts/block-hook.sh` | `PreToolUse` hook (stdin = hook JSON): exit 2 + deny JSON for a mutating `browser_evaluate` (except the sanctioned recorded write probe on a disposable env), `browser_run_code_unsafe`, or a `browser_navigate` while the previous navigation's load window is still unread (0.9.0); fail-open (exit 0) otherwise (Plan H2) |
| `scripts/toolstream.sh append\|read\|redact\|redact-browser\|extract-observed\|observed-rows ...` | Append-only `toolstream.jsonl` writer/reader + the secret-redaction pass `capture-hook.sh` calls + the shared findings extractor/reader (real MCP response shapes) |
| `scripts/provenance.sh check <run-id> <artifact>` | Containment check: does an evidence artifact correspond to a captured `toolstream.jsonl` call? → `bound`\|`unbound`\|`no-toolstream` |
| `scripts/qa-verify.sh <run-id>` | The out-of-agent authority: re-derives required-kinds, re-validates evidence, binds provenance for every recorded `pass`; writes `verification.json`, exits non-zero on any override |
| `scripts/record-evidence.sh <run-id> <crit-id> identity --persona <id> --subject <captured-subject> --method <whoami\|storageState\|none>` | Plan H3 #6: record a persona's observed identity → `evidence/<persona>/identity.json`; consumed by `qa-verify`'s persona-identity binding (override needs `personas[].expectedSubject` or `expectedSubjects` — a list/glob for a persona that maps to several accounts, 0.11.0 — else best-effort degrade) |
| `scripts/record-evidence.sh <run-id> <crit-id> screenshot --phase <before\|after> [--label <t>] [--file <p>] [--source-ref seq:<N>]` | 0.10.0: bind a screenshot to its captured `browser_take_screenshot` call → `evidence/<crit>/screenshot-<phase>.{png,json}`; refuses anything that could never bind |
| `scripts/screenshot-evidence.sh inspect\|sha256\|required\|status ...` | 0.10.0: the one screenshot-integrity implementation shared by record-evidence, the checkpoint gate, qa-verify and the capture hook |
| `scripts/validate-state-machine.sh <path-to-state-machine.json>` | ADR-0021: structural validator for the FSM statechart — every legal edge/guard/phaseToolSurface entry cross-references a declared phase/sub-state/tool class; see `references/fsm-enforcement.md` |
| `scripts/cost-summary.sh <run-id> [--tokens <n>]` | Audit-2 W4-3: READ-ONLY per-run cost telemetry — `{runId, startedAt, finishedAt, criteria, toolCalls, toolCallsByCriterion, unattributedToolCalls, attribution, tokens, criteriaBudget, criteriaDone, budgetWarn, asOf}` derived from `toolstream.jsonl` (total calls) time-windowed against `journal.ndjson`'s `criterion_started` markers (per-criterion attribution — `attribution:"unavailable"` when no journal exists yet, an honest degrade rather than a fabricated number); `budgetWarn` fires at ≥80% of `.qa/config.json`'s `criteriaBudget` (default 60). Never writes any file — the caller copies its output into `run-manifest.json`'s `cost` field (Step 2/Step 4) |
