# QA E2E Pilot

The ubiquitous language for a browser-driven end-to-end QA tool that verifies a feature's full stack — not just what the screen renders, but what the backend computed, stored, and constrained.

## Language

**Criterion**:
The unit of QA work: one end-to-end behavior verified *across layers*, yielding exactly **one verdict** — e.g. "creating a founder persists a 1-of-N shareholder with the right ownership %." Driving the UI, baking, computed-logic, and downstream tracing are its **steps**, not separate criteria; it passes only if every layer agrees, and a failure records the **suspected layer**. The pipeline verifies, evidences, and checkpoints one criterion at a time, sequentially by default; only criteria tagged independent/read-only, or deliberate concurrency tests, may run in parallel.
_Avoid_: test case, check, assertion. Use "acceptance criterion" only for an ingested spec input, which may expand into several criteria.

**Step**:
One layer of verification inside a criterion — drive UI, bake, recompute/reconcile, probe, trace downstream. Steps don't get their own verdict; they roll up into the criterion's single verdict and identify the suspected layer on failure.
_Avoid_: phase (a phase is a stage of the whole Run pipeline, not a within-criterion step).

**Run**:
One invocation of the pipeline against a target feature, producing one report directory and one resumable memory trail.
_Avoid_: pass, campaign, session (session means something else here).

**Backend**:
The application server and data layer under test — its endpoints, services, source-of-truth formulas, and database. The thing whose persisted and computed state a criterion is checked against.
_Avoid_: server, API (an API is one surface of the backend). Never use "backend" for a browser provider — that is a **Driver**.

**Driver**:
A browser provider that supplies sessions: **agent-browser** (through `scripts/browser.sh`) or the **Playwright MCP**. `browser.driver` chooses: `both` (default: agent-browser, with Playwright for what it cannot do), `agent-browser` or `playwright`. It is resolved once, at pre-flight, for the whole run (ADR-0038). By default the driver starts its own managed browser. **Attended CDP** — attaching to your own logged-in Chrome — is an opt-in driver chosen by a **platform preset** (`managed` | `windows+wsl` | `windows` | `wsl` | `linux` | `mac`) that resolves the CDP endpoint/host. Enumerated and pinged at pre-flight.
_Avoid_: backend, browser (one driver can host many sessions).

**Session**:
One isolated browser state (cookies, storage, pages) that criteria run in, supplied by a Driver. Sign-in is loaded and saved as storageState. On agent-browser a run has one session, `main`. A **lane** is an extra named session for an independent read-only row or a race row.
_Avoid_: tab, window, run.

**Baking**:
Reading persisted state back out of the backend after a UI write, to confirm it actually saved with the right shape and multiplicity. "A green toast is not a pass." Read-back is via a list/detail view or a direct API read.
_Avoid_: persistence check (acceptable as a gloss), save verification.

**Multiplicity**:
The count a persisted entity is checked at — 0 (empty state), 1 (single), N (many) — forced deliberately on repeatable entities. An ordered property: the 0-state criterion is only true before any create criterion runs. **With qa-kit's data-baseline, the "0" count is the measured, scoped `seeded` baseline, not literally zero** (empty-state expects the baseline; N-create expects baseline + N) — this corrects the naive empty-means-zero assumption in a seeded app.
_Avoid_: cardinality, count.

**Computed-logic verification**:
Independently recomputing a feature's calculations, reports/aggregations, and business-rule outcomes from the **spec/domain rule** (the oracle) and comparing to the UI/API within tolerance — then tracing downstream impact onto dependent entities. Backend code is read only to **localize** a divergence, never as the oracle. A value whose expectation can only be derived from backend code is flagged lower-confidence: it can catch precision/propagation bugs but not a wrong formula.
_Avoid_: recompute-against-backend (that is a mirror, not a verification).

**Reconciliation**:
Comparing the *same* quantity across layers — recomputed-expected vs FE display vs API response vs DB row/migration — to localize which layer a divergence lives in.
_Avoid_: comparison, diffing.

**Oracle**:
The **authority of last resort** a result is judged correct against — ground truth. Here the oracle is the spec/domain rule, carried in the checklist; on the UI/UX plane a **definite** oracle may also be a standard (WCAG), the i18n catalog, a design token, or the content rule that `undefined`/`NaN`/a raw key is never valid. Never the backend implementation, and never the app's own self-consistency (a uniformly-buggy app is self-consistent). Only a definite oracle can ground a **verdict**.
_Avoid_: source of truth (reserve "backend source of truth" for *what the backend computed/stored*, which reconciliation localizes against, not the correctness oracle); calling an **expectation heuristic** an oracle.

**Expectation heuristic**:
A *non-authoritative* source of what "should" happen — the app's own conventions (self-consistency), cross-state comparison (en/ar, viewport, before/after), convention priors (Nielsen/HIG), or the multimodal generative critic. Yields a **suspicion**, never a standalone verdict; it becomes a verdict only when a definite **Oracle** corroborates it or a human confirms it in a HITL round — otherwise it stays advisory. Keeps detection from circular reasoning.
_Avoid_: oracle (a heuristic is not ground truth), rule.

**Suspicion**:
A candidate finding emitted by a detector before adjudication — `{family, selector, evidence}`, no verdict. Promoted to a verdict only by **adjudication** against a definite **Oracle** (or HITL); otherwise reported as advisory.
_Avoid_: finding (reserve for an adjudicated result), bug (not yet confirmed).

**Adjudication**:
The deliberate-vs-bug determination: localize a **suspicion** to its source (component, style rule, i18n key, data field) and judge it against the **Oracle**. Confirms a real defect *or* clears an intentional design (e.g. an Arabic-catalog value intentionally in Latin script). Reading the code only *localizes and adjudicates* — it is never itself the oracle.
_Avoid_: verification (reserve for the layer-agreement of a criterion), review.

**Oracle grade**:
The strength of the expectation source backing a **suspicion**, one of `definite-dom | definite-catalog | standards | behavioral-observed | heuristic` (strongest to weakest). `definite-dom`/`definite-catalog` findings are backed by a definite **Oracle** and may become a `fail` verdict at **Confidence** `high`; `standards` may become a `fail` at `low`; `behavioral-observed` (an observed interaction-invariant violation, e.g. an overlay destroying its parent) is always a `fail` — `low` on observation alone, `high` once the shared-state cause is code-localized; `heuristic` never grounds a verdict on its own — it stays advisory unless a definite-grade finding corroborates it. An internal classification input the adjudicator computes per finding — never itself a **Verdict**, and never the same field as **Confidence** (grade decides verdict-vs-advisory and feeds the high/low split; it is not the attribute reported on the finding).
_Avoid_: confidence (a verdict attribute the grade merely informs), verdict (grade is an input to one, never a value of one).

**Overlay stack**:
The ordered set of on-screen overlays (dialog / sheet / drawer / modal) with parentage, tracked across an action sequence — a child overlay must **stack on** its parent, not replace it. The interaction/behavioral detector family drives a multistep flow and holds this expectation across the sequence; opening a child that destroys the parent (rather than stacking on it) is the canonical sheet-stack bug ADR-0019 was written to catch.
_Avoid_: conflating it with a single modal (the stack is the *set*, tracked with parentage, not one dialog in isolation); z-index alone (parentage across the sequence is the point, not paint order).

**Interaction invariant**:
One of the five behavioral rules the interaction/behavioral detector family checks against an **Overlay stack**: overlay-stack integrity, return-to-context, no-dead-end, focus-trap, no-destructive-on-open. An observed violation is a `fail @ FE` — **Confidence** `low` on observation alone, `high` once the shared `open`/route state the violation stems from is localized in code.
_Avoid_: treating it as a **Verdict** itself (it is the rule being checked; the violation it produces is the fail); treating it as a value-correctness check (that is **baking** / `verifying-computed-logic`'s domain, not presentation behavior).

**Generative critic**:
Layer 3 of the human-eye-UX engine: the multimodal model reading a screenshot + interaction trace + persona/locale together and asking what looks broken, wrong, confusing, or off. An **expectation heuristic**, not an **Oracle** — it emits `critic-<slug>` **suspicions** only, never a verdict directly; a suspicion becomes a `fail` only when a definite **Oracle** corroborates it via **adjudication**. Its coverage of the long tail is **estimated, never measured** — it is excluded from the C1 accuracy-harness's measured recall gate, since recall on unseeded, unknown bugs can't be measured.
_Avoid_: treating a critic suspicion as a **Verdict** on its own; conflating it with the definite-oracle detectors (layers 1–2, `detecting-visual-ux` Steps 1–3) that can ground a verdict unassisted.

**Capture-hook / Toolstream**:
The **capture-hook** is a plugin-bundled `PostToolUse` hook that records every browser/Bash call (+ bounded read bodies; `Bash` args/response secret-redacted, typed values of secret fields in `browser_type`/`browser_fill_form` redacted, other `browser_*` recorded in full) to an **append-only** `toolstream.jsonl` — the **agent-unauthored**, tamper-*evident* record (+ the `--save-session` log) that **qa-verify** reconciles evidence against. No hash-chain (an agent could recompute it — false assurance); its trust comes from qa-verify's independent re-check, not the file. Since 0.9.0 an observe round or `browser_network_requests` event also carries **observed findings** (`observed`: the console/network rows unwrapped from the driver's full MCP response at capture time) — the findings channel qa-verify reads — and the hook reports live self-checks to the agent as advisory context (ADR-0027).
_Avoid_: log (unqualified), trace (reserve "action-trace" for the agent's self-report), hash-chain (cut).

**Screenshot evidence**:
A screenshot of a criterion's asserted state (`after`) and, for a criterion with a UI act, of the state the act starts from (`before`), recorded with `record-evidence.sh screenshot` as an image plus a sidecar that binds it — by the sha256 the **Capture-hook** took of the saved file — to the `browser_take_screenshot` call that produced it (ADR-0028). Mandatory on every `pass`/`fail` of a browser-driven run unless `report.requireScreenshots` is off. An altered, reused or unbound screenshot is a forgery signal; a missing one only lowers **Confidence**. It shows a verdict to its reader; it never decides one (the **Oracle** does).
_Avoid_: snapshot (that is `browser_snapshot`'s accessibility tree), image slot, attachment.

**Block-hook**:
A plugin-bundled `PreToolUse` hook that **denies before running** the *phase-independent absolutes* it can classify from the call alone — a mutating `browser_evaluate` (except the **sanctioned write probe**), `browser_run_code_unsafe` (shipped, Plan H2), and, since 0.9.0, a `browser_navigate` while the live run's previous navigation has not been followed by `browser_network_requests` (the load-window gate). It sees tool calls, not the agent-supplied phase, so it never gates phase-dependent cases (a `browser_navigate` URL-skip is record-only → **qa-verify**); it also does not block `browser_route` — an originally-scoped absolute (ADR-0018) not carried into the shipped hook, left to **qa-verify**/the in-run gate. Fail-open on any internal error. Distinct from the in-run **checkpoint** gate and from **qa-verify**.
_Avoid_: gate (reserve for the checkpoint enforcement), block (unqualified).

**Provenance binding**:
The rule that every evidence artifact must correspond to a **Capture**-hook call that produced it — a bake read-back to a captured backend read (a **containment** check: the value/key found inside some captured response body, or an explicit `--source-ref seq:<N>` pointer — a description is no pointer and is refused at record time (0.9.0)); an act step to a captured tool call of the matching class. Evidence with no corresponding captured call is `unbound` — the AC-1 forgery signal — never silently accepted.
_Avoid_: signature, checksum.

**qa-verify**:
The **out-of-agent** authoritative verifier — a standalone process (local or CI), `scripts/qa-verify.sh`, whose core is deterministic code (no LLM): it re-derives required-kinds, re-validates evidence, and binds provenance against a Run's **Toolstream**, overriding a forged `pass`. Its verdict overrides the in-run report; a Run is "verified" only when every pass survives it. The **independent LLM re-drive/re-bake** of high-stakes criteria (a fresh operator-invoked agent re-driving a read-only probe, or re-baking a mutating human-action pass) is a **pluggable, documented stub** (`QA_VERIFY_REDRIVE_CMD`) — invoked but its result is logged only, not yet wired into the verdict (Plan H3).
_Avoid_: gate (the in-run `checkpoint.sh` is the gate; `qa-verify` is the out-of-agent re-verification), CI.

**Assurance tier**:
The enforcement strength actually achieved on a harness — how tamper-resistant the live gate is (Codex managed-config = agent-proof; Claude plugin-bundled / opencode root-managed; Pi cooperative). Printed in the report; the universal floor is **qa-verify**. A best-effort tier prints an honest banner rather than claiming a guarantee.
_Avoid_: level, mode.

**Persona identity**:
The session's actually-observed identity for a **persona**, captured via `record-evidence.sh identity` (`evidence/<persona>/identity.json {persona, capturedSubject, method}`) and bound by **qa-verify** to every persona-scoped, high-stakes pass (recorded kinds include `human-action`, or the criterion is tagged `cross-tenant`/`cross-role-fk-chain`). A mismatch overrides the verdict to `fail` only when `.qa/config.json`'s `personas[].expectedSubject` (or `expectedSubjects`, a list of subjects/globs for a persona that maps to several accounts) supplies operator-configured ground truth for that persona; without it, an unverifiable or non-matching captured identity degrades **Confidence** to `low` instead of a false override — a persona id is a scoping label the agent supplies, never by itself proof of who acted.
_Avoid_: whoami (the probe technique, not the artifact/check), persona (the confirmed role being played — identity is what the session actually turned out to be, checked against it).

**Clock advisory**:
A best-effort, non-gating flag (`advisory:"clock-control"`) the **Capture-hook** stamps on a toolstream event whose args match a known time-control signal (`setTestNow`, fake-timers, a `Date.now` override, a clock-control route like `/__clock`). Paired with a doctrine ban on mocking the clock to force a time-dependent assertion to pass. Never blocks, never changes a verdict, and never affects the hook's exit code — a suspect signal worth a second look during review, not proof of a violation on its own.
_Avoid_: gate (it never gates anything), block (see **Block-hook**, a distinct, actually-blocking mechanism).

**Named exception**:
One of the five tag-required carve-outs that loosen the act-phase `browser_navigate` fail-closed default: `deep-link`, `auth-boundary`, `persona-switch`, `out-of-band` (each requires an explicit `carveout:"<name>"` tag on the step, checked by Set membership) plus the structurally-exempt arrange-phase entry navigate. An unrecognized `carveout` value is never treated as a named exception — the step stays a rejected workaround (fail-closed).
_Avoid_: carve-out (acceptable as a gloss for one member; this term is the canonical name for the full five-member set), workaround (the opposite outcome: an untagged or unrecognized-tag navigate).

**autonomousSetup**:
A `.qa/config.json` `humanInteraction.autonomousSetup` flag (default `false`) letting an operator declare a headless/CI/`/loop` run: when `true`, `confirming-discovered-roles` proactively auto-accepts its pre-run setup rounds (tagging each accepted item `assumption:true`) instead of prompting a human. Setup-only, by design — it never touches the Verify loop, which already never interrupts a criterion once verification starts.
_Avoid_: autonomous (unqualified — this flag scopes only the pre-run setup rounds, never Verify).

**Required-kinds**:
The gate's own independently re-derived required evidence-kind set for a criterion — computed by `required-kinds.sh derive` from the criterion's declared `kind`/`tags`/action shape (a subset of `bake | computed | probe | human-action`), reusing the mutation classifier for the mutates→human-action rule. Read off a **Checklist**'s `checklist.json` row but never trusted from that row's own `requiredKinds` field; `checkpoint.sh`'s pass-gate rejects a `pass` unless the recorded `--kinds` is a superset. In-script, best-effort: catches a *dropped* kind, not a dishonestly-declared `kind`/`tags` shape — the sound form of this check is **qa-verify**.
_Avoid_: requiredKinds (the agent's advisory field on a `checklist.json` row — not the gate's own derivation, which this term names).

**Asserted state / fingerprint-target**:
The persisted-state key a mutating criterion's act is expected to touch, declared per-criterion as `assertedState {entity, readBackPath, expectChange}` on a `checklist.json` row and threaded into `action-trace.json` as `fingerprintTarget`. Check 3 (`check-action-trace.js`) requires the act phase's before/after state fingerprint to *cover* `readBackPath` and, per `expectChange`, show it changed or unchanged — a coverage check, not equality, and not proof the fingerprint's own values are real.
_Avoid_: fingerprint (unqualified — reserve for the general before/after state capture; fingerprint-target is the one asserted key within it that Check 3 enforces).

**Journal**:
The append-only `journal.ndjson` in `.qa/runs/<run-id>/` — one event per line (`criterion_started`, `act_intent`, `criterion_verdict`, …) — and the **single source of truth** for a Run's resume state. The **Checkpoint** and **Cursor** are *derived projections* of it (see **Fold**); the journal wins on any disagreement. `run-manifest`, `bug-log`, and `traceability` stay separate, agent-authored artifacts — the journal records their triggering events but is never folded into them. Written append-then-flush; the derived files are written atomically (temp→rename→dir-fsync).
_Avoid_: log (unqualified — the **Toolstream** is a different append-only file), checkpoint (that is one derived projection, not the journal itself).

**Fold**:
The pure function that replays the **Journal** to compute current Run state — "where am I" = `fold(journal)`, never the agent's memory (context compaction is a silent partial restart, so folded state is the only reliable position). Fold is also the crash-recovery pass: a torn last journal line is discarded on fold, and out-of-order or malformed lines are recorded as **fold-anomalies** rather than aborting the replay.
_Avoid_: reduce, replay (acceptable as a gloss), restore.

**Fold-anomalies**:
The Run-level record of lines the **Fold** could not apply cleanly while replaying the **Journal** — a torn last line, or an event that breaks the expected sequence. An anomaly is recorded, never a fold abort; replay continues from the last valid line.
_Avoid_: error log (a structured per-line record, not free-text).

**Scenario**:
One role's ordered storyline of criteria in a Run — the unit a single persona plays. A Run has one scenario per confirmed role; the **current scenario** always has exactly one current role. Cross-tenant isolation and two-actor races are individual **criteria** inside a role's scenario, not multi-actor scenarios. The atomic resumable unit is the `(scenario, criterion)` tuple.
_Avoid_: journey (a criterion may be a multi-step flow), test suite, multi-actor scenario (not modeled).

**Idempotency probe**:
A read-only check a **mutating** criterion declares — entity + natural key — used on resume to decide whether its act already landed, so a crash mid-act never double-creates. Paired with a deterministic key `runId:scenarioId:criterionId` and the `act_intent`/`act_committed` journal events; an unresolved probe on resume yields `blocked`, never a blind retry. Reuses the bake read-back.
_Avoid_: idempotency key (that is the identifier; the probe is the check), dedup.

**Statechart**:
The Run's phase and per-criterion sub-state machine, declared as **data** in `state-machine.json` (`skills/checkpointing-qa-memory/references/`) — phases, **sub-states**, legal edges, guards, and the per-phase tool surface (**phase surface**). **Fold**, **qa-verify**, and the **transition guard** all read this one file and hold only the generic edge-check procedure; editing it changes behavior in all three with no code change (ADR-0021).
_Avoid_: state machine (acceptable as a gloss), enforcement engine (the statechart is the contract; fold/qa-verify/the guard are the engines that read it).

**Sub-state**:
One of a criterion's six internal machine states — `pending, arranging, acting, baking, reconciling, verdict` — inferred by **Fold** from journal events already emitted (`plan_frozen`/`criterion_started`/`act_intent`/`act_committed`/`criterion_verdict`), never agent-emitted through any CLI. Exposed as `cursor.json`'s `subState` field. Internal machine state, never a **Verdict**.
_Avoid_: verdict (a sub-state is machine-internal, not an outcome), phase (a **phase** is a stage of the whole Run; a sub-state is per-criterion, inside Verify).

**Transition guard**:
A cooperative, best-effort precondition on a sub-state edge that `journal-emit.sh` checks before appending an `act_intent`/`act_committed` event — e.g. `acting → baking` requires an observed `act_committed`; `arranging → acting` requires `mutates`. An illegal edge is **declined** (nothing appended, non-zero exit; `--force` bypasses it, logged). This guards what gets *recorded*, not what the agent can do with other tools — it is not itself the authority (that's **qa-verify**, via **phase surface**); absent `state-machine.json`, the guard skips rather than blocking.
_Avoid_: gate (reserve for the pass/honesty enforcement), cage (this is explicitly not one).

**Phase surface**:
The set of tool classes sanctioned during a given Run phase (`state-machine.json`'s `phaseToolSurface`), enforced **record-only** by **qa-verify**: it temporally correlates **Toolstream** calls against the journal's phase timeline and criteria's acting windows, flagging a call outside its sanctioned surface as a `confidence:low` finding — never a hard override of a verdict, never a live block. A phase window ends implicitly at the next `phase_entered`; `plan_frozen`/`criterion_started` open Verify, during which a human-path click/type is sanctioned (ADR-0029).
_Avoid_: sandbox, block (see **Block-hook**, a distinct, actually-blocking but phase-independent mechanism).

**Illegal-edge**:
A **fold-anomaly** (`{rule:"illegal-edge", tuple, from, to, guard}`) recorded when a criterion's observed **sub-state** transition is not a member of `state-machine.json`'s `legalSubStateEdges` — e.g. an `act_committed` with no prior `act_intent`. Recorded in `fold-anomalies.json`; never a fold abort.
_Avoid_: error (a structured per-tuple record, not free text).

**Frozen plan**:
The criterion set + order (+ personas/scenarios) recorded once at Run start (`plan_frozen`) and replayed on resume — never re-derived from the running app, which may have drifted. A criterion added mid-Run is an explicit `plan_amended` event, never a silent re-derivation.
_Avoid_: checklist (the frozen plan is the checklist *pinned at a moment*), replan.

**Memory-spec**:
The typed schema for a Run's resumable artifacts — run-manifest, checkpoint, bug-log, traceability. These are *run artifacts* belonging to the run, not durable facts in the agent's personal memory system.
_Avoid_: notes, memory (unqualified — it is not the global agent memory).

**Checkpoint**:
The per-criterion resume record — phase, verdict, evidence refs, last action — written after every criterion so a Run survives context compaction and can skip completed criteria on resume.
_Avoid_: snapshot, save.

**Superseded row**:
A persona-less (shared) **Checkpoint** row whose criterion later received a verdict under a persona — typically a `deferred` placeholder a resume replaced. The **Fold** moves it from `criteria[]` to `superseded[]`; reports and **qa-verify** count the latest authoritative verdict per criterion and say how many rows were superseded (ADR-0029). A persona-scoped row is never superseded.
_Avoid_: duplicate (it is a recorded, explained replacement, not an accident), overwritten (the journal is append-only — nothing is overwritten).

**Cursor**:
The `cursor.json` artifact folded from the **Journal** — the Run-level resume position (current phase, criteria done/total, personas, scenarios, and the current `(scenario, criterion)` tuple). Distinct from **Checkpoint** (the per-criterion record) and from the agent-authored `run-manifest` (identity/status) — Cursor is *where* the Run currently stands, computed by **Fold**, never hand-maintained.
_Avoid_: checkpoint (that is the per-criterion record; cursor is the run-level position), resume point (acceptable as a gloss).

**Checklist**:
The set of criteria for a Run, each carrying its expected values/rules (the oracle). Hand-authored in v1; auto-generated from a surface map in v1.1; may also ingest a supplied spec.
_Avoid_: test plan, spec (a spec may be an *input* to a checklist, not the checklist itself).

**Verdict**:
A criterion's outcome — exactly one of: **pass** (matched the oracle), **fail** (diverged → bug-log entry), **blocked** (a precondition outside the criterion was unmet — env down, auth missing, prerequisite criterion failed; re-runnable), **deferred** (deliberately not verified this run, with a stated reason), **error** (the tool/harness itself broke mid-criterion).
_Avoid_: skipped, n/a, partial. "blocked" = the environment stopped us; "error" = our tooling broke; "deferred" = we chose not to.

**Confidence**:
An orthogonal attribute on a pass/fail verdict — **low** when the expectation is **not grounded in a spec/domain oracle**, **high** when it is. One definition, two instances: a value derivable only from backend code (computed-logic), *and* a bare standards threshold with no spec reconciliation (WCAG contrast/target-size, and other UX). Not a verdict value.
_Avoid_: certainty, weight; two separate definitions (the backend-code case and the standards-threshold case are the same "no spec/domain oracle" rule).

**Suspected layer**:
The layer a **fail** is localized to — exactly one of: **FE** (frontend render/format/wiring), **route** (wrong/missing endpoint or path), **service** (the computed formula or business-rule predicate), **migration** (schema/column precision/constraints definition), **DB** (the stored row or runtime constraint violation). The deliverable of a fail: it tells the fixer where to look and is the value the report's suspected-layer field and the bug-log carry. Reconciliation produces it.
_Avoid_: backend (too coarse — pick service / migration / DB), backend-routing / backend-validation / state-machine (use the five canonical values).

**Probing**:
Going underneath a lying UI to get the truth — reading the network response body, or doing an API read-back with the session's cookies. **Read-only by default.** Direct API *writes* (seeding) are an opt-in gated behind a config flag and a disposable/seedable env marker; cross-origin capability is detected at preflight, never assumed.
_Avoid_: seeding (that is the gated write path, not probing itself).

**Sanctioned write probe**:
The ONE mutating `browser_evaluate` the **block-hook** admits (0.9.0, ADR-0027): `backend-probe.js` verbatim plus one `probe(<strict JSON>)` call to a same-origin relative url, only when `allowApiWrites` + a disposable `seedableEnvMarker` + `environment != production`. It is how an **`api-write`** criterion (a server-side authorization/validation assertion with no UI affordance by design) performs its act; its `probe` evidence must be bound by `--source-ref seq:<N>` to that captured call. Never production; never a substitute for a UI act a human could perform (ADR-0015).
_Avoid_: backdoor, API shortcut.

**Stack-profile**:
The detected, reviewable description of the target's stack for a Run — per component: language, framework, packages, ORM model/migration paths, auth scheme, and frontend routing model. Produced by `detecting-stack-profile` (dual-source) as the first action of Analyze and written to `.qa/runs/<run-id>/stack-profile.json`. Every later phase adapts to it.
_Avoid_: stack, config (the profile is detected facts, not the user's `.qa/config.json`).

**Playbook**:
A per-stack executable recipe (`references/playbooks/<id>.md`) the agent walks to enumerate routes, bake, and probe for that framework. Selected by the profile's `playbook` field. Data lives in `stack-signatures.json`; procedure lives in the playbook; the profile is the resolved instance joining them.
_Avoid_: driver (a Driver is a browser provider), strategy.

**Signal**:
How sure *detection* is about the stack — `strong | weak`. **Distinct from Confidence** (a verdict attribute). One-way mapping only: a `weak` signal, or a missing shape-oracle, *causes* a dependent criterion's verdict **Confidence** to be `low`; never the reverse, never the same field.
_Avoid_: confidence (that is the verdict attribute), certainty.

**Runtime fingerprint / code-based detection**:
The two detection sources. *Runtime fingerprint* = read-only GETs to `baseUrl` (headers, cookies, HTML markers, OpenAPI probe) describing the running app — the only source against a bare production target. *Code-based* = reading local manifests from `repos[]`, authoritative for the shape oracle. Merged: runtime wins on live identity, code wins on the shape oracle; disagreement is recorded as drift.
_Avoid_: scan (the fingerprint is a tiny allowlist, never a path scan).

### qa-kit process vocabulary (the optional step-gated shell — ADR-0022)

These terms belong to **qa-kit**, the process shell built on the engine. They describe *process
artifacts*, not verification concepts; a plain `/qa-run` never touches them.

**Constitution**:
The project-level QA **policy**: the confirmed roles (regenerated **wholesale**, ADR-0011) + a
deterministic **version/hash** + project policy (enabled optional gates, oracle notes). Machine state is
`.qa/constitution.state.json` (authoritative); `.qa/constitution.md` is the human doc. Re-running
regenerates roles from scratch and prints an **informational diff** — it never merge-preserves a per-role
edit.
_Avoid_: config (that is `.qa/config.json`), spec (a spec is per-target).

**Spec (qa-kit)**:
A per-target QA spec (`.qa/specs/<target>/qa-spec.md`) that pins an immutable **spec-roles snapshot** +
**run-config** deltas + oracle/out-of-scope notes. One spec → N runs.
_Avoid_: constitution (that is project-wide), and the *ingested* spec-kit `spec.md` (that is an input the
engine may consume, not this artifact).

**Spec-roles snapshot**:
The immutable point-in-time **copy** of the constitution's roles in `.qa/specs/<target>/spec-roles.json`,
stamped with the `constitutionVersion` it was built from. A run replays it; it never re-reads the live
constitution mid-run.
_Avoid_: reference (it is a copy, deliberately not a live link).

**Drift (qa-kit)**:
The advisory that a spec's stamped `constitutionVersion` ≠ the current constitution's — its frozen roles
may be stale. Advisory only; never auto-migrates. (A specific, compatible case of the general "diverged"
sense of drift used elsewhere here.)

**Run-config (qa-kit)**:
The per-spec **deltas** over `.qa/config.json` defaults (drivers/`maxParallel`/`criteriaBudget`/viewport) —
only what the spec changes, applied per-run without mutating `.qa/config.json`.
_Avoid_: plan (there is no `/qa-plan` step — it folded into the spec).

**Out-of-plan act**:
An act recorded on a criterion **not** in the frozen `checklist.json` (the enforcement contract compiled
by `/qa-scenarios`). Flagged by qa-kit's `verify-plan.sh` running *beside* an unmodified `qa-verify`.

**Data-baseline**:
The qa-kit spec's declaration of the entities scenarios touch (`.qa/specs/<target>/data-baseline.json`),
each carrying an **origin**. Read back (not written) at run start to set the multiplicity baseline.
_Avoid_: fixtures (a data-baseline is the *entity* declaration; a **fixture** is the per-criterion input+expected).

**Origin**:
Whether a data-baseline row is `seeded` (pre-existing base data) or `created` (the run makes it through the
UI during scenarios). The distinction the multiplicity oracle needs.
_Avoid_: **provenance** — that word is the engine's evidence-to-trust-domain binding (`provenance.sh`), a
different concept. Never use "provenance" for data origin.

**Fixture** (qa-kit):
A per-criterion pin of the concrete `actionInput` + expected result, written into `checklist.json` and the
criterion's prose oracle. `expect` is **absolute** `{path,value,tolerance,oracleSource}` (computed criteria)
or a **relative count** `{path,baselineOf,delta}` (multiplicity).
_Avoid_: the **fixture project** — the accuracy harness (`tools/accuracy-harness/`) is a "fixture project";
always use the compound for it, never bare "fixture", to keep them distinct.

**Pinned expectation / oracleSource**:
A **pinned expectation** is a human-authored expected value carried in a fixture. `oracleSource` records who
authored it: `human` (both input and expected confirmed at `/qa-scenarios`'s HITL gate → eligible for
`confidence: high`) or `llm-suggested` (unconfirmed → `confidence: low`, since an LLM-computed expectation the
same model later verifies buys determinism, not independence).

**Auto-seed (qa-kit)**:
The **opt-in** establishment path (increment 6b): qa-kit *applies* the declared `seeded` rows via the stack's
seed command, instead of only reading them back. Runs ONLY when `auto-seed.sh decide` returns `seed:true`
(`allowApiWrites` + non-empty `seedableEnvMarker` + `environment != production` — the engine's own write gate)
AND a human confirms. Any gate unmet → the default **declare-and-verify** path (writes nothing).
_Avoid_: conflating with declare-and-verify (the default, which never writes) — auto-seed is the *write* variant.

**Seed command (qa-kit)**:
The database-seed command `detect-seed.sh` **proposes** by reading the engine's `stack-profile.json`
(laravel `php artisan db:seed`, rails `bin/rails db:seed`, prisma `npx prisma db seed`; else `null`). Always a
**proposal**, never auto-run — the operator confirms/edits it into `.qa/specs/<target>/seed.json`.

**Co-install (qa-kit, non-Claude)**:
The increment-7 contract: on Codex/Pi/opencode the engine adapter must be installed **first** so its skills
populate the harness's shared skills dir; qa-kit's generated step commands reference those skills by name and
each installer aborts if they're absent. On Claude this is the `dependencies:["qa-e2e-pilot"]` plugin model.

**Unattended journey (qa-kit)**:
One agent driving the whole qa-kit process for a target (constitution → spec → scenarios → analyze → run → verify) with nobody present, started by `/qa-auto`. Its state lives on disk in `.qa/specs/<target>/auto/`, owned by `auto.sh`; every question it answers in place of a person is recorded as a **decision**, a fixed list of things it never decides is checked by `auto.sh audit` (all but a crawl-only census and a seed command run without `seed.json`, which leave no file to compare), and it ends with a **handoff**. A journey that is not finished (open, or stopped for any reason) is replaced only with `--restart`. While it is open, each qa-kit step treats the setup questions as `autonomousSetup` on.
_Avoid_: autonomous mode, auto mode (the word "autonomous" belongs to the `autonomousSetup` flag).

**Decision (qa-kit, unattended journey)**:
One recorded answer an unattended journey gave in place of a person: question, answer, evidence (or none), confidence, and the criteria it decides. Always an assumption, never a confirmation. It **needs a person** when it has no evidence, is marked by the second look, or is low confidence with no second look that let it stand.
_Avoid_: confirmation, approval.

**Second look (qa-kit)**:
A fresh agent that reads an unattended journey's decisions after the spec and scenarios steps and can only hand one to a person (`ask`) or leave it (`stands`). It never changes or approves an answer. Claude only; elsewhere every low-confidence decision goes to a person.
_Avoid_: review, verification (it judges no verdict).

**Handoff (qa-kit)**:
`.qa/specs/<target>/auto/handoff.md`: the list a person reads when an unattended journey ends. It holds the result (`ready`, `not confirmed`, `not ready`, `verified`, `not verified` or `stopped`, never better than what the engine recorded), the scope chosen, what was decided without a person, what still needs one, the records the run created and how to confirm.
_Avoid_: report (the run's report is the engine's).

**Card (qa-kit tracker)**:
One scenario in a spec's `tracker-cards.json`: a role, a title, a storyline and its checks (what to do, what should happen), written for the people who follow the QA in ClickUp. Each card becomes a ticket in a run list and each check a subtask. Every check names a criterion of the plan.
_Avoid_: test case (that is a catalog case), scenario ticket.

**Ref (qa-kit tracker)**:
The short-text ClickUp field the tool uses to recognise its own tickets: `qk1-<key>-<status letter>`, with a run hash on a Run summary. The key comes from the spec, the list number, the kind and the local id, so a renamed ticket is still found. A second status letter marks a move in progress. A ticket whose status does not match its Ref was changed by a person and is left alone. See ADR-0034.
_Avoid_: ticket id, ext_key.

## Flagged ambiguities

- **"backend"** previously named two things: the app under test, and a browser provider in the pool. Resolved: **Backend** = app under test only; a pool entry is a **Driver**, and the isolated browser state it supplies is a **Session**.
- **"step"** names two things across the two plugins. In the engine, **Step** = one within-criterion verification layer (drive/bake/recompute/probe). In **qa-kit**, a "step" is a whole gated **process stage** of the spine (constitution → spec → scenarios → analyze → run). They are different scales; write **"qa-kit step"** / "process step" vs the within-criterion **Step** whenever context could confuse them. (Neither is a **phase** — a phase is a stage of the engine's Run pipeline.)

## Example dialogue

> **Dev:** The list-shows-zero criterion keeps failing.
> **QA expert:** Because it isn't independent — it asserts the empty state, so it's only true before any create criterion runs. Keep it sequential; don't fan it out to a second driver.
> **Dev:** So when *do* we use a second driver?
> **QA expert:** For criteria you've tagged read-only, or a deliberate race — two sessions hitting the same backend entity at once. Everything that writes shared backend state stays on one driver, in order.
