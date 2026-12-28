# Running qa-e2e-pilot in CI (unattended) + JUnit-XML export

> Status: **later-phase** capability. The interactive `/qa-run` flow is the primary path; this doc covers driving a run non-interactively and surfacing results in a CI dashboard.

## JUnit-XML export

Every run writes its resumable state to `.qa/runs/<run-id>/checkpoint.json`. Convert it to JUnit XML — the format GitHub Actions, GitLab CI, Jenkins, CircleCI, etc. render natively:

```bash
bash scripts/report-to-junit.sh <run-id> qa-results.xml
# or pipe to stdout:
bash scripts/report-to-junit.sh <run-id> > qa-results.xml
# or point at any checkpoint file:
bash scripts/report-to-junit.sh --file path/to/checkpoint.json qa-results.xml
```

Verdict → JUnit mapping:

| qa-e2e-pilot verdict | JUnit | Notes |
|---|---|---|
| `pass` | `<testcase/>` | — |
| `fail` | `<failure>` | message carries the action + bug-ref |
| `error` | `<error>` | our tooling broke mid-criterion |
| `blocked` | `<skipped>` | environment stopped us (re-runnable) |
| `deferred` | `<skipped>` | we chose not to verify (reason carried) |
| `confidence: low` | annotated in the testcase name **+** a `<system-out>` carrying the reason | does **not** change pass/fail by itself |

**`confidence: low` is surfaced prominently, not buried.** Every low-confidence `pass` gets both the `(confidence: low)` name suffix *and* a `<system-out>` element with the reason — most commonly "the expected value could only come from backend code" (a checkpoint-recorded low confidence) or, when a `.qa/runs/<run-id>/verification.json` exists (see "qa-verify" below), the no-toolstream degrade reason from the verifier itself. Don't rely on eyeballing the name column in a wide CI dashboard — grep the XML for `confidence: low` if you need every occurrence.

**Exit code:** `report-to-junit.sh` exits `1` if the suite has any `fail` or `error` testcase, `0` otherwise — so a CI step can fail the build directly on its exit code. (`blocked`/`deferred` do **not** fail the build; they're skips.) A [`qa-verify`](#qa-verify-the-out-of-agent-authority) override also counts as a failure here (see below) — `report-to-junit.sh` reads `verification.json` itself, so this is true whether or not you're going through `qa-ci.sh`. A run that **could not be verified at all** also fails the build: see [run-level `UNVERIFIED`](#run-level-unverified--a-run-that-cannot-be-verified-fails-the-build).

## `qa-verify`: the out-of-agent authority

`scripts/qa-verify.sh <run-id>` is the deterministic, out-of-agent re-check (Plan H2 / spec §5.3). It reads a completed run's `checkpoint.json`, and for every criterion the run's own agent recorded as `pass`, independently:

1. re-derives the required evidence kinds from `checklist.json` (never trusting the agent's own `kinds` field),
2. re-validates every evidence artifact's structure and values,
3. binds provenance — the evidence's read-back value/key must appear in some call the capture-hook actually recorded in `.qa/runs/<run-id>/toolstream.jsonl` — and
4. writes `.qa/runs/<run-id>/verification.json`: one `{criterionId, persona, inRunVerdict, verifierVerdict, confidence, reasons}` record per checked criterion.

**The verifier's verdict wins.** A `pass` that fails any of the checks above is overridden to `verifierVerdict: fail` (confidence `high`) — `report-to-junit.sh` then renders that testcase as a JUnit `<failure>` carrying the verifier's reason, *even though the run's own `checkpoint.json` still says `pass`*. Exit code: `0` iff every checked `pass` survived; non-zero iff at least one was overridden.

**Why this matters for CI:** a run's own agent self-reports its verdicts. `qa-verify` is the check that a run isn't merely *reported* clean but is *actually* clean, run outside the trust domain the agent controls. A run is "verified" in the honest sense only once `qa-verify` has passed — see the assurance-tier note below.

**`QA_VERIFY_STRICT`** (opt-in, unset by default): without it, a `human-action`/cross-tenant `pass` with no captured toolstream degrades to `confidence: low` rather than failing outright (capture-hook is opt-in, so most runs today have no toolstream at all — hard-failing all of them would break normal usage). That default has a known residual: an adversary can fabricate evidence *and* delete `toolstream.jsonl` to land on that same degrade path. Setting `QA_VERIFY_STRICT=1` closes that hole for the high-stakes subset (`human-action`, or a checklist row tagged `cross-tenant`/`cross-role-fk-chain`) by overriding those to `fail` instead of degrading — at the cost of also failing legitimate no-capture-hook runs in that mode. Turn it on in CI once your project has the capture-hook enabled; leave it off for a project that hasn't adopted the hooks yet. See `scripts/qa-verify.sh`'s header comment for the full residual writeup.

### `qa-ci.sh` — the turnkey chain, and its env vars

`qa-ci.sh <target> [checklist-path]` chains: pre-flight → drive the agent headless → `qa-verify` (out-of-agent re-check) → export JUnit XML → exit code. It's designed for the managed (zero-config) driver and a checklist already committed to the repo. Every step is overridable via env, so this works across different Claude Code CI setups and non-Claude harnesses alike:

| env | default | purpose |
|---|---|---|
| `QA_HARNESS` | `claude` | harness key into [`harness-profiles.json`](../harness-profiles.json)'s `agentCmd` map — selects the default agent-dispatch command for Codex/Pi/opencode instead of Claude, and tells the browser setup which harness's MCP config to read |
| `QA_PREFLIGHT_CMD` | the bundled `skills/driving-browser-qa/scripts/preflight.sh` | command to run pre-flight |
| `QA_AGENT_CMD` | the `$QA_HARNESS` profile's `agentCmd` | command to drive the agent headless; `QA_TARGET` and `QA_CHECKLIST` are exported for a custom command to read |
| `QA_PRINT_AGENT_CMD` | unset | set `1` to print the resolved `AGENT_CMD` and exit — no target required, useful for debugging harness wiring |
| `QA_VERIFY_CMD` | `scripts/qa-verify.sh` | script to run for the out-of-agent re-check, invoked as `bash "$QA_VERIFY_CMD" "$RUN_ID"` |
| `QA_SKIP_VERIFY` | `0` | set `1` to skip `qa-verify` entirely — **always logged**, never silent, and the run is then marked `UNVERIFIED` and **fails the build**. This is *not* a non-failing opt-out: skipping verification is allowed, reporting the result as verified is not. Only the literal `1` skips. See [run-level `UNVERIFIED`](#run-level-unverified--a-run-that-cannot-be-verified-fails-the-build) |
| `QA_VERIFY_STRICT` | unset | forwarded to `qa-verify.sh` via ordinary env inheritance (see above) |
| `QA_SKIP_SESSION_PREFLIGHT` | `0` | set `1` to skip `scripts/session-preflight.sh` — the step that derives a toolstream from a `--save-session` log on harnesses with no live capture-hook, run just before `qa-verify`; non-fatal either way, this only controls whether it runs |
| `QA_JUNIT_OUT` | `qa-results.xml` | JUnit XML output path |
| `QA_SKIP_PREFLIGHT` | `0` | set `1` to skip pre-flight (when CI already handles app/auth liveness itself) |

A `qa-verify` override makes `qa-ci.sh`'s **final exit code non-zero** — independently of whatever `report-to-junit.sh`'s own exit code would have been. **`QA_SKIP_VERIFY=1` no longer buys a green build:** it is still always visible in the job log (`qa-verify SKIPPED (QA_SKIP_VERIFY=1) ... UNVERIFIED`), and `qa-ci.sh` now *also* exits `1` on it directly (`qa-ci: run <id> is UNVERIFIED -- verification skipped (QA_SKIP_VERIFY); a skipped verification never yields a green build`). That gate is stated in **both** places on purpose: `report-to-junit.sh` reads the env var itself, which covers a hand-rolled CI calling the exporter directly, and `qa-ci.sh`'s own explicit check covers a `QA_JUNIT_OUT` export that was replaced or never reached. An env var must not be able to switch the guarantee off through either hole. `qa-ci.sh` exits non-zero if pre-flight fails, the agent command fails, no run is produced, `qa-verify` overrides at least one recorded pass, `QA_SKIP_VERIFY=1` made the run `UNVERIFIED`, or the run has any `fail`/`error` criterion — including the synthetic `__run-verified__` failure the exporter writes for an `UNVERIFIED` run. `0` only on a clean, verified pass.

### Run-level `UNVERIFIED` — a run that cannot be verified fails the build

A run that could not be verified used to exit `0` and read as a clean build: the word `UNVERIFIED` appeared only in the assurance-tier `<properties>` block, and a `<properties>` block is unreachable from the exporter's exit code. It no longer is.

`report-to-junit.sh` marks a run `UNVERIFIED` when **any** of these holds:

| Trigger | What it means |
|---|---|
| `capture_probed.channel` is not `toolstream` or `driver-log` | The run's once-per-run capture canary (written by `checkpoint.sh`) recorded no independent capture channel. `channel: "none"` is the honest degrade — it is never an error at the canary itself. |
| the `capture_probed` event is **absent entirely** | No journal, an unreadable journal, or a journal that never carried the canary. Treated **identically to `none`**: that is exactly what a run aborted before any verdict looks like, and such a run must not read as clean. An unrecognised `channel` value fails closed the same way — a value the exporter does not understand is not evidence that a capture exists. |
| the sibling `fold-anomalies.json` reports `unparseable-line` or `seq-gap` | The run's own **record** is damaged, so the verdicts derived from it cannot be trusted. |
| `QA_SKIP_VERIFY=1` is set | `qa-verify` never re-checked the run. The exporter reads the env var itself (the same literal-`1` test `qa-ci.sh` uses), so a hand-rolled CI calling the exporter directly cannot lose the status either. |

**Only those two fold anomalies mark a run unverified.** Every other rule — `illegal-edge`, `cross-child-duplicate`, `duplicate-plan-frozen`, `verdict-without-started`, `finding-url-oversize`, `finding-detail-missing` — is a **count only** on the `qa.foldAnomalies` property and never reddens the run: a data-quality problem in one finding is not damage to the record. The narrowness is a deliberate ruling, not an oversight; widening it would let one bad finding invalidate an otherwise clean run.

**How it reaches the exit code.** `UNVERIFIED` synthesizes a `<testcase name="__run-verified__">` carrying a `<failure message="UNVERIFIED — &lt;reason&gt;">` whose body explains the specific trigger. That testcase is **counted in `tests` and `failures`**, so it flows into `sys.exit(1 if (failures or errors) else 0)`. A synthesized failure is the only route that works here: when `qa-verify` did not run at all — which is exactly the `UNVERIFIED` case — routing the status through `qa-verify.sh`'s own failure path would be unreachable precisely when it is needed. Reasons are appended in a fixed order (capture, skip, damage) so the headline is deterministic for a run with more than one.

It is also echoed in two read-only places — the echo, never the signal:

- `<property name="qa.unverifiedReason" value="UNVERIFIED — …"/>` on the `<testsuite>`.
- `<property name="qa.foldAnomalies" value="rule=N rule=N …"/>` — space-separated `rule=count` pairs in sorted rule order, emitted only when the fold reported at least one anomaly, and including the two record-damage rules (which are *also* named in `qa.unverifiedReason`). An absent or malformed `fold-anomalies.json` yields no property rather than invented damage. What this property changes is **visibility only** — the fold has always written these anomalies; nothing new is being detected and nothing new fails. In particular `verdict-without-started` is **not** expected on a normal run: `criterion_started` is emitted by `journal-emit.sh started`, which the orchestrator calls at each criterion's start, and `checkpoint.sh` derives the verdict's `scenarioId` with the same convention (the persona id, or `__shared__`), so the tuples match and the count stays zero. It appears when `checkpoint.sh` is driven **directly** — a script, a fixture, or a harness that skips the orchestrator's Verify-phase emission — or when a `criterion_started` arrives only *after* the verdict it belongs to.

The headline `UNVERIFIED — <reason>` is written to **stderr** in both output modes (same channel as the assurance tier, so the XML stream stays pure XML), with the tally beneath it. `qa.verified`/`qa.assuranceTier` and the per-criterion `confidence: low` semantics are unchanged — low confidence simply stops being the headline.

### The assurance tier — what "verified" actually means today

`report-to-junit.sh` writes a `<properties>` block on the `<testsuite>` element (and mirrors it to stderr) stating, honestly, whether the report you're looking at was independently verified:

- **No `verification.json` at all** (`qa-verify` never ran against this run) → `qa.verified="false"`, and the property text says so explicitly: these are the in-run agent's own self-reported verdicts, unverified.
- **`verification.json` present, 0 overrides** → `qa.verified="true"`, every recorded pass survived independent re-checking.
- **`verification.json` present, N overrides** → `qa.verified="true"` but the property names the override count; check each overridden testcase's `<failure>` for the specific reason.

**Cost telemetry (`qa.cost`).** When the run's `run-manifest.json` carries a non-null `cost` object (written by `checkpointing-qa-memory` from `scripts/cost-summary.sh`'s output — a read-only derivation from the toolstream, never the agent's self-report), `report-to-junit.sh` emits one additional `<property name="qa.cost" value="..."/>` on the `<testsuite>`, e.g. `tool-calls=210 criteria=48 criteriaBudget=48/60 budgetWarn=true tokens=189234` (the `tokens` segment appears only when `cost.tokens` is non-null — most harnesses never fill it). Absence of `run-manifest.json` or a still-`null` `cost` field is a normal no-op: no `qa.cost` property is emitted, never a fabricated one.

On Claude Code today this sits at what the project calls **assurance Tier A**: the `PostToolUse`/`PreToolUse` capture and block hooks are **best-effort and tamper-evident**, not tamper-*proof* — an agent with `Bash` access could, in principle, edit the hook scripts or the toolstream on an unhardened install. `qa-verify` is the piece that's actually authoritative: it runs out-of-agent (by the operator or CI, not by the run's own agent process) and its verdict wins on any disagreement. See [`docs/harness-adapters.md`](./harness-adapters.md#the-claude-assurance-tier) for the full tier writeup, including why the other three harness adapters (Codex/Pi/opencode) don't have live hooks yet on the Playwright driver. On agent-browser the command runs the same gates and recorder itself, on every harness.

## The browser in CI

The default driver is agent-browser. Pre-flight installs what is missing, which needs Node 22 or newer
and access to npm, and takes some minutes on a clean machine. To do it as its own step:

```bash
bash <plugin>/scripts/browser.sh ensure     # exit 0 ready, 4 not available (the message says why)
bash <plugin>/scripts/browser.sh driver     # prints the resolved driver
```

- The kit's copy lives in `$QA_BROWSER_HOME` (default `~/.local/share/qa-e2e-pilot/browser`). Cache it
  between jobs. A folder you choose must be new, empty or already the kit's own. Chromium itself is in Playwright's browser cache; cache that too.
- To forbid downloads during a run, set `browser.autoInstall: false`. Pre-flight then prints the
  commands and stops.
- Set `QA_HARNESS` to `codex`, `pi` or `opencode` when the job runs one of them.
- `browser.driver: "playwright"` uses the Playwright MCP server the harness is configured with.
  When the job names that server only on the command line (`claude --mcp-config`), pre-flight cannot see
  it. Say so, or pre-flight installs the official plugin, or stops when `autoInstall` is `false`:

  ```json
  "browser": { "driver": "playwright", "playwrightServer": "own" }
  ```

  On Claude Code the hooks gate and record only the official plugin's tools (`mcp__plugin_playwright_playwright__*`).
  Calls through your own server are not recorded, so `qa-verify` has no independent evidence for them.
- agent-browser runs write the toolstream and the action log themselves on every harness, so
  `qa-verify` has its evidence without `--save-session`.

## Unattended runs

For CI, use the **managed** driver (zero-config, headless-capable) — attended CDP needs a real logged-in Chrome and is for local use. Capture a `storageState` once (an authenticated session) and commit it as a CI secret, then point `auth.storageState` at it.

Keep verification **sequential** (the default) in CI — most criteria are order-dependent against a shared backend. Drive a run by invoking the agent non-interactively with a checklist that already exists in the repo (no human-in-the-loop checklist review).

## Honest status: what actually runs in CI today

Be precise about this, because it's easy to overclaim: **this repository's own CI does not run a full QA pass against anything.** [`.github/workflows/adapters.yml`](../.github/workflows/adapters.yml) runs five jobs: `validate` (`scripts/validate-adapters.sh` — the four generated harness adapters build correctly and stay byte-identical where required), `qa-kit` (`qa-kit/scripts/run-qakit-ci.sh` — the qa-kit byte-oracle + its dual-engine suites), `engine` (`scripts/run-engine-ci.sh` — the engine's self-contained `tests/<suite>/run.sh` suites), `suite-coverage` (`scripts/check-suite-coverage.sh` — every `tests/` dir is enrolled in exactly one of the two suite lists), and `accuracy` (the accuracy-harness gates, see below). The `engine` job's suites **do** invoke `qa-ci.sh` and `qa-verify.sh` (see `tests/qa-ci-verify/` and `tests/qa-verify/`) — but only against synthetic fixture checkpoints the suites construct themselves, never a live browser or a real target application. So the precise claim is: **no workflow in this repo drives a browser, checks out a target application under test, or runs `qa-ci.sh`/`qa-verify.sh` against a real Run** — it only runs their own unit/functional test suites plus the adapter/byte-oracle/coverage/accuracy gates.

### Accuracy-harness gates (`accuracy` job)

[`tools/accuracy-harness/`](../tools/accuracy-harness/README.md) proves the QA pipeline actually
catches planted bugs, not just that it runs. Two gates from that harness run on every PR, both
headless and deterministic — no browser, no live agent dispatch:

- **UX measured gate** (`bash tools/accuracy-harness/run-ux-measure.sh`) — dispatches the real
  shipped UX detector cores (`skills/detecting-visual-ux/scripts/ux-detectors.js`,
  `skills/detecting-interaction-ux/scripts/overlay-stack.js`) and the real
  `skills/detecting-visual-ux/scripts/adjudicate.js` over the committed DOM snapshot
  (`tools/accuracy-harness/fixture-ux/snapshot.json`), then scores the result against
  `seeds-ux.json`'s gate (≥95% ux-objective/overall recall, ≥90% precision, 100% held-out recall).
- **Scorer-regression gate** (`node tools/accuracy-harness/scorer/score.js
  tools/accuracy-harness/findings/measured-blind-v2.json --gate`) — re-scores the committed,
  already-measured blind-reference findings file (the harness README's "Truly-blind, AFTER coverage
  fixes (v0.6.x)" row: 78% functional / 100% ux-objective / 85% overall recall, 100% precision, GATE
  PASS) against the current `seeds.json` + `score.js`. It proves the scorer and seed thresholds
  themselves haven't regressed — it does **not** re-run the QA agent, so it can't catch a regression
  in the agent's actual recall against a live target. Re-measuring that (a fresh black-box run against
  the fixture, converted with `scorer/convert-buglog.js`) stays a manual/local step — see the harness
  README's "MEASURED vs ESTIMATED" section for the full procedure.

Either gate failing turns the `accuracy` job red. If you touch `seeds.json`, `seeds-ux.json`, or
`scorer/score.js`, mutation-check locally first — temporarily corrupt a seed's match/expected value,
re-run the affected gate command above and confirm it goes red, then revert — to prove the gate is
still load-bearing, not vacuous.

`qa-ci.sh` (and, within it, `qa-verify.sh`) is a **turnkey chain you or your project's own CI invokes** against *your* target application — it is documented and tested (see `tests/qa-ci-verify/`), but nothing in this repo calls it against a real app automatically today. If you want `qa-verify` enforced on every PR, wire the "Example — GitHub Actions" step below into your own project's workflow; don't assume it already runs anywhere by default.

## Example — GitHub Actions

```yaml
name: e2e-qa
on: [pull_request]
jobs:
  qa:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
      - name: Start the app under test
        run: |          # bring up the app at the baseUrl your .qa/config.json points to
          npm ci && npm run build && npm run start &
          npx wait-on http://localhost:3000
      - name: Restore auth storageState
        run: |
          mkdir -p .qa/auth
          echo "$QA_STORAGE_STATE" > .qa/auth/storageState.json
        env:
          QA_STORAGE_STATE: ${{ secrets.QA_STORAGE_STATE }}
      - name: Run qa-e2e-pilot (pre-flight -> agent -> qa-verify -> JUnit)
        run: bash scripts/qa-ci.sh "founders flow" .qa/checklist.md
        env:
          QA_VERIFY_STRICT: "1"   # once the capture-hook is enabled on this project; omit otherwise
      - name: Publish results
        if: always()
        uses: mikepenz/action-junit-report@v4
        with:
          report_paths: qa-results.xml
```

`qa-ci.sh` runs pre-flight, drives the agent, independently re-checks the result with `qa-verify`, and exports `qa-results.xml`, failing the job on any `fail`/`error` **or** on a `qa-verify` override. The publish step uses `if: always()` so results show up even when the QA step fails the build — and the assurance-tier `<properties>` in the XML (see above) tell you whether that pass/fail was independently verified or is only the agent's self-report.

## Caveats

- This is documented, not yet a turnkey product: the non-interactive `claude -p` invocation depends on your Claude Code CI setup, and `wait-on`/app-start are app-specific.
- No workflow in *this* repository runs the above — see "Honest status" above. Copy it into your own project's CI.
- `qa-verify`'s live-hook corroboration (the capture/block hooks) is Claude-only and best-effort/tamper-evident today (assurance Tier A); on the Playwright driver the other three harness adapters have no live hooks yet (Plan H3) — `qa-verify`'s deterministic checks still run everywhere, but without toolstream corroboration there, more passes will land on the `confidence: low` degrade path (or, under `QA_VERIFY_STRICT`, the hard-fail path for high-stakes criteria).
- **A run with no capture channel at all now fails the build**, not merely degrades. `checkpoint.sh`'s canary resolves `toolstream` from a non-empty `.qa/runs/<run-id>/toolstream.jsonl`, `driver-log` from `QA_SESSION_LOG` (when it names an existing file) or any `.playwright-mcp/*.md` or `.playwright-mcp/session-*/session.md`, and `none` otherwise — and `none` is an `UNVERIFIED` trigger. On a project that has adopted neither the capture-hook nor `--save-session`, enable one of them (`QA_SKIP_SESSION_PREFLIGHT=0` plus a `--save-session` log is the cheapest path on a non-Claude harness) rather than reaching for `QA_SKIP_VERIFY=1`, which is itself an `UNVERIFIED` trigger.
- CLI/artisan verification stays out of browser scope; cover those backend bugs via the API-probing path.
- See also [extending-drivers.md](./extending-drivers.md) for the browser drivers and the memory backend.
