# qa-e2e-pilot

**Browser-driven end-to-end QA that verifies a feature's full stack — not just what the screen renders, but what the backend computed, stored, and constrained.**

> A green toast is not a pass.

`qa-e2e-pilot` is a Claude Code plugin. It drives a real browser through a feature, then does the three things UI-only QA tools skip: it **bakes** (reads persisted state back out of the backend at multiplicity 0/1/N), it **recomputes the feature's logic independently** from the spec (vesting, ownership %, `amount = shares × price`, …) and reconciles it across FE / API / DB, and it **checkpoints a resumable memory trail** so a long campaign survives context compaction. When the UI lies, it **probes** the backend for the real error.

It was distilled from a manual, browser-driven QA session of a cap-table governance module that caught **14 real bugs** pure API/unit tests missed — including a sub-cent precision bug (`4,000,000 × $0.001` truncated to the wrong total by a `decimal(_,2)` column) that only an *independent recompute reconciled against the migration* would catch.

---

## Why this exists (the gap)

The 2026 toolbox already covers a lot, so this plugin deliberately does **not** rebuild it:

| Prior art | What it does | The gap it leaves |
|---|---|---|
| [`opslane/verify`](https://github.com/opslane/verify) (MIT) | acceptance-criteria → Playwright-MCP browser per-AC → single-file HTML report | UI/visual **only — no backend/DB persistence checks**; one-shot (no resumable memory); managed Playwright only |
| Playwright Test Agents (planner/generator/healer) | author & maintain `.spec.ts` | authoring, not exploratory verify-and-report |
| spec-kit | constitution → specify → plan → tasks → implement | **no runtime verification agent** (acknowledged gap) |

The un-filled gap is exactly this plugin's core:

1. **Backend baking** — after a UI write, read the data back and confirm it persisted + at the right multiplicity (0/1/N).
2. **Computed-logic verification** — independently recompute the feature's calculations, reports, and business-rule outcomes *from the spec/domain oracle* (never the backend's own formula), reconcile across layers, and trace downstream impact (action → dependent entities).
3. **Persistent, resumable QA memory** — typed run artifacts on disk so a long run survives compaction.
4. **Direct backend probing** for masked errors (read the network body / call the API with the page's cookies).
5. **Attended CDP** to your own logged-in Chrome (incl. Windows-Chrome-from-WSL) — *opt-in*; the default is a zero-config managed browser.

Browser **mechanics** are delegated to agent-browser and Playwright — not rebuilt. One command, `scripts/browser.sh`, puts the engine's gates and record in front of them (ADR-0038).

---

## What's in the box

> **Two plugins in this repo.** `qa-e2e-pilot` (below) is the **verification engine**. `qa-kit/` is an
> optional, step-gated **process shell** built on it (constitution → spec → scenarios → analyze → run) —
> a second, separately-installable plugin that depends on the engine and leaves it unchanged. See
> [`qa-kit/README.md`](./qa-kit/README.md) and [ADR-0022](./docs/adr/0022-qa-kit-process-shell.md).

```
.claude-plugin/   plugin.json + marketplace.json (2 plugins: qa-e2e-pilot engine + qa-kit shell)
agents/           qa-e2e-pilot.md      — the 6-phase orchestrator (generated-and-committed, see below)
commands/         qa-run.md    — /qa-run <target> [checklist|spec]
                  qa-roles.md  — /qa-roles [--refresh] [--global] [--from-global] (define/refresh roles standalone)
                  qa-resume.md — /qa-resume [run-id] (resume an interrupted Run at its frozen cursor)
                  qa-dashboard.md — /qa-dashboard [html|tui|json] (project-level QA state, read-only)
skills/           19 skills (see below)
scripts/          install.sh · skills.json · qa-verify.sh · report-to-junit.sh · qa-ci.sh · memory-sync.sh ·
                  build-adapter.sh · validate-adapters.sh · run-engine-ci.sh · check-suite-coverage.sh ·
                  render-report.sh · bug-export.sh · census.sh · profile.sh · journeys.sh · data-policy.sh
                  browser.sh + browser/ (the browser driver) · copy-runtime.sh
                  (+ the hook scripts wired via .claude-plugin/plugin.json; multi-harness, see below)
.qa/              config.json.example + per-run output
qa-kit/           the optional step-gated process shell — 2nd plugin (own manifest, commands,
                  scripts, agent, README); depends on the engine, reuses its skills by qualified slug
docs/adr/         0001–0038 architecture decisions (0022 = qa-kit, 0023 = TDQA data layer, 0024 = qa-kit multi-harness,
                  0030 = surface census + ship profile, 0031 = journeys in the checklist schema,
                  0032 = trusted-verdict gates + ship verdict, 0033 = independent re-adjudication, 0038 = browser driver layer)
adapters/census/  per-stack census adapters (laravel, nextjs, rails, django, express, generic) + README contract
docs/             running-in-ci.md · extending-drivers.md · harness-adapters.md · superpowers/{specs,plans}/
tools/            accuracy-harness/ — the recall/precision measurement harness backing the numbers
                  in "What a green run actually means" below (fixtures, scorer, measured findings)
CONTEXT.md        the ubiquitous language (read this first)
harness-profiles.json, core/, harnesses/<codex|pi|opencode>/   multi-harness sources + per-harness glue
                  (see "Running on other harnesses" below; dist/ is generated, git-ignored)
```

**The 6-phase pipeline** (the agent orchestrates these skills in order):

| Phase | Skill | Does |
|---|---|---|
| 0 Pre-flight | `driving-browser-qa` (`preflight.sh`), `bootstrapping-qa-config`, `discovering-user-roles`, `confirming-discovered-roles` | app live? auth present? enumerate+ping drivers; record build/deploy id. **No `.qa/config.json`? interactively bootstrap one.** Discover the project's roles and confirm each persona + its authz scope (3-round HITL → `personas[]` + `authz-matrix.json`); each run selects which personas/scenarios run |
| 1 Analyze *(v1.1)* | `detecting-stack-profile`, `analyzing-feature-ui`, `taking-surface-census` | **detect the stack first** (language/framework/ORM/auth/routing — local source *and/or* the running app, any stack, prod-safe) → pick a playbook → build `surface-map.json` (server-bridge frontends derive surfaces from backend routes, not href-grep). Under the `ship`/`smoke` profile, also build the coverage census `.qa/census.json` (stack adapter + read-only per-role crawl) |
| 2 Generate *(v1.1)* | `generating-qa-checklist`, `ingesting-spec-kit` | derive a human-editable checklist (or ingest one / import spec-kit artifacts), each criterion carrying its oracle; state-mutating criteria are tagged `human-action` |
| 3 Verify | `driving-browser-qa`, `verifying-backend-persistence`, `verifying-computed-logic`, `walking-multistep-flows`, `probing-apis-through-browser`, `detecting-visual-ux`, `detecting-interaction-ux`, `fanning-out-criteria` | drive **through real UI affordances only** → bake → recompute/reconcile → probe → detect visual/a11y defects (incl. overlay/modal interaction sequences that dead-end or destroy their parent) → one verdict + confidence (sequential by default; `fanning-out-criteria` for the narrow parallel path) |
| 4 Report | `re-adjudicating-verdicts`, `writing-qa-reports` | a fresh-context verifier re-judges low-confidence passes and UX-promoted fails (downgrade only) → `qa-verify.sh` → `bug-export.sh` writes tracker-neutral bugs → `report.md` + single-file `report.html` (opening with **Ship readiness** on ship runs) + per-criterion evidence; honest DEFERRED |
| 5 Remember | `checkpointing-qa-memory` | typed, resumable run artifacts in `.qa/runs/<run-id>/`; the evidence gate rejects an unevidenced/contradicted `pass` |

Every skill carries ≥3 mini-evals drawn from the real session bugs.

**Human-interaction discipline (ADR-0015).** The agent QAs like a human tester: it performs each action-under-test **only through genuine UI affordances** (click/type/…), never via `browser_evaluate`-set / API / terminal / direct state. If a spec'd action can't be done through the real UI, that **is a bug** (`fail@FE`, confidence high) — not something to force. This is machine-enforced: a `human-action` criterion's `pass` is gated (`checkpoint.sh`) by an **act-phase workaround lint** (DOM/storage/network/framework writes on the act path → reject) plus a **state-fingerprint check** (state changed with no human-path act → reject an opaque mutator). When an independent action log exists (agent-browser writes one by default; the Playwright MCP needs **`--save-session`**), a fourth check additionally reconciles the recorded act against that **independent log**, closing the self-report hole entirely; without it, the report prints a banner that this independent verification was unavailable. A genuine tool limitation is a logged, low-confidence opt-out. See `docs/adr/0015-human-interaction-discipline.md` for the checks and the honest residual-trust boundary.

---

## Install

Pick one. (Details and platform-specific CDP setup in [INSTALL.md](./INSTALL.md).)

**A — Plugin marketplace (recommended):**
```
/plugin marketplace add adams100111/qa-e2e-pilot
/plugin install qa-e2e-pilot
```

**B — npx skills installer** (skill folders only: no agent, commands or `scripts/`):
```
npx skills@latest add adams100111/qa-e2e-pilot
```

**C — Manual (symlink into ~/.claude):**
```
git clone -b main https://github.com/adams100111/qa-e2e-pilot
bash qa-e2e-pilot/scripts/install.sh
```

Methods A and B install from the repo's default branch (`main`). Then restart Claude Code (or run `/agents`) to pick up the agent, the `/qa-run` command, and the skills.

---

## Quickstart

A full pass against one feature, end to end. (Example: the cap-table "add founders" flow.)

**1. Point it at your app — no manual config needed.** On the first run in a
repo with no `.qa/config.json`, the agent (`bootstrapping-qa-config`) **infers**
sensible defaults (DDEV/localhost base URL, single-repo, the detected stack),
**asks you only the gaps** (base URL, environment, how to authenticate, whether
writes are allowed), and **writes a valid `.qa/config.json` for you** — then
git-ignores `.qa/`. Just run `/qa-run` and answer the prompts.

Prefer to hand-write it? Copy `.qa/config.json.example` to `.qa/config.json`; a
minimal config is:

```jsonc
{
  "baseUrl": "https://myapp.ddev.site",
  "auth": { "storageState": ".qa/auth/storageState.json" },
  "browser": { "driver": "both" },
  "repos": [ { "role": "backend", "path": "." } ],
  "environment": "auto",
  "allowApiWrites": false
}
```

**2. Write a tiny checklist** — each criterion carries its **oracle** (the expected value/rule), plus a **baking** assertion (what to read back). `.qa/checklist.md`:

```markdown
## C-1 — Add a founder persists a 1-of-N shareholder
- steps: open Founders → Add → name "Ada", 250,000 shares → Save
- expected (oracle): a shareholder "Ada" exists with 250,000 shares
- bake: re-open the Founders list → exactly 1 founder row (multiplicity 1)
- tags: []

## C-2 — Three founders, ownership % sums to 100
- steps: add 3 founders with 250k / 250k / 500k shares
- expected (oracle): FD% = shares / 1,000,000 → 25% / 25% / 50%, sum = 100%
- bake: read the cap-table back; multiplicity = 3; recompute each % independently
- tags: []

## C-3 — Empty state shows zero founders
- steps: open Founders on a fresh project
- expected (oracle): empty-state, 0 rows (run this BEFORE C-1/C-2 — multiplicity is ordered)
- bake: list read-back returns 0
- tags: [independent, read-only]
```

**3. Run it:**

```
/qa-run "founders flow" .qa/checklist.md
```

The agent pre-flights (app live? auth? build id?), then verifies each criterion **sequentially**: drives the UI → **bakes** (reads the founder back, forces multiplicity 0/1/N) → **recomputes** the ownership % independently and reconciles FE vs API vs DB → emits one verdict + confidence → checkpoints.

**4. Read the result:** `.qa/runs/<run-id>/report.html` (+ `report.md` and per-criterion `evidence/`). You'll get a per-verdict tally, a card per criterion with its **before/after screenshots** (click one for a full-screen viewer; arrow keys step through them), and, for any `fail`, a bug-report with the **suspected layer** (`FE | route | service | migration | DB`). The report is rendered from the run's record, never hand-written — re-render any run, old or new, with `bash <plugin>/scripts/render-report.sh .qa/runs/<run-id>` (`--embed` for one portable file). If the app dies mid-run, just re-run the same target — it reads the last checkpoint and **skips completed criteria**.

> No checklist yet? `/qa-run "founders flow"` will analyze the UI and **auto-generate** one (v1.1) for you to review first. Have a spec-kit `spec.md`? Point at it and it's ingested with a traceability matrix.

---

## Use

1. In the project you want to QA, just run `/qa-run` — if there's no
   `.qa/config.json`, the agent **bootstraps one interactively** (infers the
   defaults, asks only the gaps, writes it, git-ignores `.qa/`). To pre-seed it
   by hand instead: `mkdir -p .qa && cp <plugin>/.qa/config.json.example
   .qa/config.json` and set `baseUrl`, `auth.storageState`, and (optionally)
   `repos` by role.
2. Run a pass:
   ```
   /qa-run governance wizard                          # auto-plan (v1.1) or prompt for a checklist
   /qa-run "governance wizard" .qa/checklist.md       # ingest a hand-authored checklist (v1)
   ```
3. Read the result: `.qa/runs/<run-id>/report.html` (+ `report.md` + per-criterion `evidence/`). The run is resumable — re-run the same target and it skips completed criteria.
4. **Interrupted mid-run?** Two ways to continue, both safe: re-run `/qa-run "<target>"` — it detects the in-progress run, reconciles any open (attempted-but-unconfirmed) writes, and skips completed criteria; or run `/qa-resume [run-id]` directly — it resolves the run (defaulting to the most recent), reconciles open acts the same way, then dispatches the agent straight into Verify at the frozen cursor, skipping Pre-flight/Analyze/Generate entirely. Omit `run-id` to resume the latest run.

### Dashboard

`/qa-dashboard` (or `bash scripts/qa-dashboard.sh html|tui|json`) shows the whole project's QA state
from `.qa/`, read-only: the constitution and profile, each spec's criteria, journeys, oracle sources
and `/qa-analyze` verdict, every run with its status, progress, rate and ETA, verdict counts, bugs by
severity, ship readiness and a link to its report, the active run's current criterion and last journal
events, trends across runs of a target, and the known-defect registry.

The page is a QA console: a sidebar of test targets and project views; per target a run dial (one
tick per check, grouped by journey), the readiness facts and where it fails, the live run, journey
cards with a ring per journey, and bugs with what happened versus what should happen, opening in a
side panel.

```
bash scripts/qa-dashboard.sh html --watch 60 --open  # keep .qa/dashboard.html live and open it
bash scripts/qa-dashboard.sh html --refresh 30     # .qa/dashboard.html, self-contained, reloads every 30s
bash scripts/qa-dashboard.sh tui --watch 10        # terminal view, redraws every 10s, Ctrl-C to quit
bash scripts/qa-dashboard.sh json                  # the model, for other tools or agents
```

A run is `running` while criteria are left and its journal moved in the last 30 minutes
(`--stall-minutes` to change), `stalled` after that, `paused` when its manifest says so, and
`complete` when every criterion is done or the manifest says complete. Verdicts and ship readiness come
from the report renderer itself, so the dashboard and `report.html` always agree. It never reads
`.qa/auth` and redacts strings with the same rules as the bug export. The page needs no network and
opens from `file://`; the terminal view drops colour under `NO_COLOR` or when piped.

### Cost telemetry

Every run tracks its own cost as it goes: `cost-summary.sh` derives `{toolCalls, criteria, criteriaBudget, criteriaDone, budgetWarn, tokens}` from the run's own toolstream (never trusted from the agent's self-report), folded into `run-manifest.json`'s `cost` field. **"Tool-calls"** is the portable proxy metric across harnesses (wall-clock/token counts aren't uniformly available); `tokens` is filled in only when the harness exposes usage. You'll see it in three places: the `report.md`/`report.html` cost block (per-run tool-call + budget summary), the agent's own status update once `criteriaDone` crosses **80% of `criteriaBudget`** (a soft, advisory warning — never a hard stop, see `criteriaBudget` below), and JUnit exports via a `qa.cost` `<property>` on the `<testsuite>` element (e.g. `tool-calls=210 criteria=48 criteriaBudget=48/60 budgetWarn=true`) — see [running-in-ci.md](./docs/running-in-ci.md).

### Ship profile and coverage census

A run can carry a **profile** (`profile` in `.qa/config.json` or a qa-kit spec's `run-config.json`):
`full` (the default, today's behaviour), `ship` or `smoke`. At pre-flight `scripts/profile.sh resolve`
writes the run's `effective-config.json`; every later phase reads that file. `ship` turns on, for
keys you did not set yourself: desktop 1440×900 + mobile 390×844, light + dark (via the driver's
emulate-media capability), every locale the app ships (none detected = `[]`, one pass in the app's
default locale), all UX detectors + axe + the critic, a blocking coverage gate, and 3 parallel
read-only lanes (capped by `isolation.maxOpenContexts`). `smoke` is desktop, light, first locale, and
an advisory coverage gate. Any key you set wins, including an explicit `[]`.

The **coverage census** (`.qa/census.json`, skill `taking-surface-census`) lists every route, page,
job, mail and notification the app declares (a stack adapter under `adapters/census/`, picked by the
stack profile's `framework` id or `generic`, written to `.qa/census/adapter.json`, run through
`exec.prefix` when the toolchain lives in a container) and what each role actually reaches (a
read-only crawl that only follows links, tabs and menu/dialog openers classified safe, on any
environment; a Next/Previous button is never clicked). Each surface records a concrete
`sampleUrls` entry per role, and tabs, dialogs and sheets the crawl opened become their own
surfaces (`<page>#tab:<name>`). qa-kit turns the census into generated criteria — a load-clean sweep, a deny matrix,
ownership isolation, form input edge cases, UX revisits per viewport × locale × color scheme — and
`/qa-analyze` blocks a ship run while any role × surface pair is neither covered nor excluded with a
reason. The gate is qa-kit's: an engine-only ship run reports the census diffs but has no coverage
gate. **Journeys** (`journeys.json`) chain criteria end to end; under `ship` the P1 journeys run
sequentially at the primary variant and exactly one is repeated at mobile in the first RTL locale
(`journeys.sh expand-variant --viewport-id mobile`, ids suffixed `@mobile-ar`). Generated data is
checked with `scripts/data-policy.sh` from an `@file` of the record's own fields only, never
credentials.
See [ADR-0030](./docs/adr/0030-surface-census-and-ship-profile.md) and
[ADR-0031](./docs/adr/0031-journeys-in-checklist-schema.md).

### Trusted verdicts

A `pass` has to rest on more than what the screen said. `checkpoint.sh` refuses it at record time
when:

- **ORACLE GATE** — a `computed-logic`/`business-rule` row under `ship`, or any row carrying
  `fixture.expect.oracleSource`, claims `confidence: high` with an oracle that is not `human` (confirmed
  on qa-kit's oracle confirmation page) or `spec` (quoted from the spec with a `file:line` citation).
  A low-confidence pass is always allowed.
- **STATE GATE** — a mutating row passes without `bake` or `probe` evidence. This applies in every
  profile, which is a change from 0.11.0: a rejected write needs a read-back showing nothing was
  persisted, not just the error message on screen.
- **DATA POLICY GATE** — under `gates.dataPolicy: enforce` (the ship default), the values typed into
  the record break the project's `dataPolicy` (forbidden markers such as "test", the email domain, the
  date window).

`qa-verify.sh` re-checks the same three conditions and overrides any pass that slipped through, and
fails the run when a ship or enforce config has no `effective-config.json`. After the run, the
`re-adjudicating-verdicts` skill hands every low-confidence pass and every UX-promoted fail to a
fresh-context verifier that sees only the persisted evidence (never the journal or the agent's
notes); a disagreement turns a pass into `blocked` with `verifier-disagrees: <reason>`, and nothing is
ever upgraded. It needs fresh-subagent dispatch (Claude Code today); other harnesses print a banner
saying the passes were not re-judged. The report then opens with **Ship readiness** — `SHIP-READY`
only with no uncovered census pair, every P1 journey passing, no coding-layer fail on a P1 criterion,
no verifier override or re-adjudication dispute on one and no P1 low-confidence pass left unreviewed, else
`NOT SHIP-READY` with each reason; a **Re-adjudication** line says what the second judge did, and a **Needs re-check**
row counts evidence gaps (informational). The end-of-run order is `qa-verify` → re-adjudication → `qa-verify` →
bug export → report (so the **Needs re-check** row counts this run's export), and `/qa-resume` follows it too. `scripts/bug-export.sh` writes `bugs.json` plus one
plain-language markdown file per new bug for real contradictions only (evidence gaps go to `needs-recheck.json`),
deduplicated against `.qa/known-defects.json`; qa-kit's `/qa-verify` also fails on trust-field drift between the run
and frozen checklists (`verify-plan.sh --drift`). `gates.oracle` is informational. See [ADR-0032](./docs/adr/0032-trusted-verdict-gates.md) and
[ADR-0033](./docs/adr/0033-independent-re-adjudication.md).

### Configuration (`.qa/config.json`)

- `baseUrl`, optional `apiOrigin` (set only for a cross-origin backend), `auth.storageState`.
- `drivers[]` — each carries a **platform preset** (`managed` | `windows+wsl` | `windows` | `wsl` | `linux` | `mac`) that resolves its endpoint. Default = a managed browser; attended CDP is opt-in.
- `browser.driver` — `both` (default: agent-browser, with Playwright for what it cannot do), `agent-browser` or `playwright`. `browser.autoInstall` (default `true`) lets pre-flight install what is missing.
- `repos[]` — `{role: frontend|backend|reference, path}`, all optional (single-repo works); skills read them by role.
- `maxParallel` — cap on the narrow parallel path (most verification is **sequential by default** — see [ADR-0003](./docs/adr/0003-sequential-verification-narrow-pool.md)).
- `allowApiWrites` (default **off**) + `seedableEnvMarker` — gate any direct API write/seed behind both.
- `environment` (`auto`|`disposable`|`production`) + `allowBlackboxCrawl` — production targets force writes off, keep fingerprinting to a tiny serialized allowlist, and require opt-in before any black-box crawl. `fingerprintPaths` / `noProbePaths` / `crawlDenyPatterns` / `maxRequestsPerSecond` tune the prod-safety behavior.
- Ship-QA keys ([ADR-0030](./docs/adr/0030-surface-census-and-ship-profile.md)): `profile`, `exec.prefix` (e.g. `ddev exec`, `docker compose exec -T app`), `census.maxVisits` (crawl budget per role, default 300), `ship.denyStatuses` (default `[401, 403, 404, 302]`), `colorSchemes`, `locales`, and `dataPolicy` (forbidden markers, email domain, date window, cleanup mode — checked by `scripts/data-policy.sh`). `responsiveMatrix`, `colorSchemes` and `locales` are left out of the example on purpose: a set value pins it for every profile, and `"responsiveMatrix": []` opts a ship run out of its mobile pass.
- `criteriaBudget` (default **60**) — soft cap on criteria generated/run in one pass; a cost lever, not a coverage cut. Exceeding it during generation stops the checklist for a prioritized confirm/trim prompt rather than silently emitting everything; during a run it triggers an advisory warning at 80% consumption (see "Cost telemetry" above).

---

## Scope

- **v1 — done:** the verify/report/memory skills, pre-flight, hand-authored-checklist ingest, single managed driver (attended CDP opt-in), sequential.
- **v1.1 — done:** `analyzing-feature-ui` + `generating-qa-checklist` (auto-plan incl. cross-tenant + concurrency cases); narrow parallel multi-driver fan-out (`fanning-out-criteria`).
- **Spec-kit & CI — done:** `ingesting-spec-kit` imports `constitution.md`/`spec.md`/`tasks.md` as the oracle and builds a traceability matrix; [`scripts/report-to-junit.sh`](./scripts/report-to-junit.sh) exports JUnit-XML and [`scripts/qa-ci.sh`](./scripts/qa-ci.sh) is a turnkey unattended wrapper (pre-flight → agent → JUnit → exit code) — see [running-in-ci.md](./docs/running-in-ci.md).
- **Pluggable extension points — wired:** any browser MCP drops in via a [capability map](./skills/driving-browser-qa/references/driver-capabilities.md) (Stagehand/browser-use included), and [`scripts/memory-sync.sh`](./scripts/memory-sync.sh) write-throughs durable memory to a Mem0/vector backend (config-gated, off by default) — see [extending-drivers.md](./docs/extending-drivers.md). External services (a real Mem0 endpoint, a Stagehand/browser-use MCP) are yours to supply.
- **Stack auto-detection — done:** `detecting-stack-profile` dual-source detects the target (local manifests + runtime fingerprint, Wappalyzer-style) and adapts every phase to it. Tier-1 playbooks for **Laravel** (incl. Inertia/Livewire server-bridge routing) and any **OpenAPI/Swagger** backend; recognition + graceful `signal:weak` fallback for .NET, Django, FastAPI, Hono, Rails, Spring, Express, Next, and more. Works against local dev *or* a bare production URL with no repo (black-box, prod-safe). Add a stack by editing `stack-signatures.json` — no engine code (see [ADR-0005](./docs/adr/0005-stack-profile-cache.md)).
- **Auto-bootstrap config — done:** no `.qa/config.json`? `bootstrapping-qa-config` infers defaults, asks only the gaps, and writes a valid config — zero manual setup.
- **Cross-platform:** runs on **Windows, macOS, and Linux** (scripts fall back to `perl` where macOS/BSD grep lacks `-P`; see [INSTALL.md](./INSTALL.md) for deps).
- **Still future:** CLI/artisan verification stays out of browser scope (covered indirectly via API-probing); dedicated .NET/Django/FastAPI/Hono playbooks (they work via the OpenAPI playbook today).

---

## When NOT to use this

Every capability above has a shape it doesn't fit. Read this before wiring `qa-e2e-pilot` into a
workflow it isn't built for.

| Use case | Fit | Why |
|---|---|---|
| First-pass exploratory QA on a new feature | **Yes** | this is the core loop — analyze → checklist → drive/bake/recompute → report |
| Periodic deep passes (pre-release, after a big refactor) | **Yes** | resumable memory + checkpointing ([ADR-0002](./docs/adr/0002-run-state-in-dot-qa-not-agent-memory.md)) are built for a long, thorough campaign, not a quick smoke test |
| Per-commit / per-PR regression gating | **No** | an LLM agent driving a real browser costs tool-call round-trips and wall-clock minutes per criterion; a compiled Playwright/Cypress/unit suite runs the same assertion in milliseconds for near-zero marginal cost once written. This repo's own CI makes the same call: `.github/workflows/adapters.yml` runs deterministic self-tests on every PR and does **not** drive a browser against a real target ([running-in-ci.md](./docs/running-in-ci.md#honest-status-what-actually-runs-in-ci-today) is explicit about this) — deterministic suites are the right per-commit gate; qa-e2e-pilot is how you *find* the regressions worth writing those suites for, not a replacement for them |
| Shared staging (multiple people/jobs against the same backend) | **Degraded, not off** | `allowApiWrites` + `seedableEnvMarker` + `environment` gate every direct write/seed behind an explicit disposable-env opt-in (see [Configuration](#configuration-qaconfigjson) above) — on shared staging leave that gate closed and you get read-only bake/verify, not the full write-gated feature set |
| Intermittent / timing-dependent bugs | **Structurally out of scope** | verification is **sequential by default** ([ADR-0003](./docs/adr/0003-sequential-verification-narrow-pool.md)) — one deterministic pass, not a fuzzer or a race hunter. The narrow opt-in parallel path (`fanning-out-criteria`) is for tagged independent/read-only criteria and deliberate race *tests* you write yourself, not general flakiness hunting |

**What a green run actually means.** A `pass` verdict means *this run, against this checklist, found
no divergence between what the UI showed, what the backend persisted, and the independently
recomputed oracle* — measured truly-blind (browser-only, no source read) at **78% functional / 85%
overall recall, 100% precision** on the fixture its checklist heuristics were tuned against, and at
**70% functional / 64% overall recall, 90% precision** on a second, generator-untuned fixture (the
honest cold-surface expectation — see
[`tools/accuracy-harness/README.md`](./tools/accuracy-harness/README.md) for both numbers and the
gap analysis). That is **not** "verified correct," and it is not a promise about bugs the checklist never thought to ask about. Treat a green
run the way you'd treat any test suite with known, measured recall below 100%: strong evidence, not
proof.

---

## Running on other harnesses

`qa-e2e-pilot` also runs on **Codex**, **Pi**, and **opencode**, generated from the same shared core
(skills, scripts, ADRs, `.qa/` state model — unchanged) via [`harness-profiles.json`](./harness-profiles.json)
and `scripts/build-adapter.sh` into thin adapters under [`harnesses/`](./harnesses). v1 is
sequential-only on every harness (no subagent fan-out is wired). Each adapter installs project-local —
never mutating a harness's global config — with a uniquely-keyed `playwright-qa` Playwright MCP server
pinned to `@playwright/mcp@0.0.88`, alongside Claude's official `playwright` server.

```bash
bash harnesses/codex/install-codex.sh <project>       # or harnesses/pi/, harnesses/opencode/
```

See [`docs/harness-adapters.md`](./docs/harness-adapters.md) for prerequisites, the per-harness config
to add, and the manual accuracy-run procedure each adapter must clear (Pi first) — and
[ADR-0017](./docs/adr/0017-multi-harness-portability.md) for the design decision (shared core + generated
adapters + a Claude byte-oracle enforced in CI).

**accuracy-unvalidated on these harnesses — see docs/harness-adapters.md (manual accuracy run
required).** Only the Claude Code path has a committed `measured-*` findings file under
`tools/accuracy-harness/findings/`; each installer above prints this same caveat at the end of a
successful install, and it comes down for a given harness only once that harness has its own
measured run committed.

---

## qa-kit — the optional step-gated process shell

`qa-e2e-pilot` runs a QA pass in one shot (`/qa-run`). **qa-kit** ([`qa-kit/`](./qa-kit)) adds a
spec-kit-style **process** on top: a sequence of gated steps, each producing one human-reviewable
artifact, before the (expensive) run.

```
/qa-constitution   →  /qa-spec <target>  →  /qa-scenarios <target>  →  /qa-analyze <target>  →  /qa-run
project roles +       immutable role         scenarios + the frozen      advisory coverage        (the engine's
policy + version      snapshot (stamped +    checklist.json (the         gate (read-only)         existing run,
                      drift advisory)        enforcement contract)                                ingests the checklist)
```

It's a **second, separately-installable plugin** that declares a dependency on `qa-e2e-pilot` (pinned `~0.13.0` since qa-kit 0.8.0), reuses
the engine's skills by qualified slug, and bundles only its own new scripts — **the engine stays
byte-for-byte unchanged** (installable standalone as before). One enforcement seam ships:
`qa-kit/scripts/verify-plan.sh` flags an act on a criterion that isn't in the frozen plan, running
*beside* an unmodified `qa-verify`. qa-kit adds a **TDQA data layer** (declared baseline + pinned fixtures +
opt-in disposable-env auto-seed — ADR-0023) and, since increment 7, runs on **all four harnesses**
(Codex/Pi/opencode generated from `qa-kit/core/`, the engine still byte-for-byte unchanged — ADR-0024).

The quick path is unaffected — `/qa-run "<target>"` with no `.qa/specs/` still self-discovers and runs
in one shot, exactly as below. See [`qa-kit/README.md`](./qa-kit/README.md) and
[ADR-0022](./docs/adr/0022-qa-kit-process-shell.md).

---

## Prior art & inspiration

This plugin **reimplements** (does not fork or vendor) the genuinely reusable patterns from **[`opslane/verify`](https://github.com/opslane/verify)** (MIT) — the pure-bash pre-flight, the route/selector indexer, and the single-file HTML report — as our own code, because our differentiators (backend baking, independent recompute, persistent run memory, attended-CDP) cut across its per-AC loop. Credit and thanks to opslane/verify. See [ADR-0001](./docs/adr/0001-reimplement-opslane-patterns-not-fork-or-vendor.md).

### Research basis

Anthropic *Skill authoring best practices* (gerund names ≤64 chars, third-person `description` ≤1024 chars, bodies <500 lines, references one level deep, bundled scripts/templates, plan→validate→execute checklists, fully-qualified `Server:tool`); local Claude Code plugin conventions (`.claude-plugin/plugin.json` + `marketplace.json`, `skills/<name>/SKILL.md`, `agents/<name>.md`); the `npx skills` installer convention; 2026 Playwright-MCP guidance (accessibility refs over screenshots, session persistence, iteration caps, secrets out of the tool loop); and the prior art above.

## Attribution

Beyond `opslane/verify` (above), this plugin **reimplements** — as our own code, never forked or vendored, per [ADR-0001](./docs/adr/0001-reimplement-opslane-patterns-not-fork-or-vendor.md) — the genuinely reusable *patterns* pioneered by:

- **`grilling`** — the frontier-rounds stress-testing loop, adapted for grilling a QA plan/checklist before it runs.
- **`superpowers`** — the verification Iron Law ("a green toast is not a pass") and the systematic-debugging reproduce→minimize→hypothesize→instrument loop, adapted to backend-baking and computed-logic reconciliation.
- **`hallmark`** — the `audit` posture for catching AI-slop UI, adapted for objective visual/UX detection.
- **`ui-ux-pro-max`** — the accessibility/UX rubric shape, adapted as the oracle for visual-UX criteria.

Credit and thanks to the authors of each. None of these are plugin-to-plugin dependencies — nothing here is fetched, forked, or vendored from them at install or run time.

**Dependency-free by design:** `qa-e2e-pilot` ships with **no npm dependencies** — the visual-UX detection is implemented as dependency-free browser-context JavaScript (no axe-core, no vendored a11y engine). The prerequisites are things already expected in a Claude Code environment: **Node** (22 or newer for agent-browser), **`jq` or `python3`**, **`bash`** and **`curl`**. The browser driver is installed on first use.

**The browser driver.** By default the agent uses **agent-browser** through `scripts/browser.sh`. Pre-flight finds it, or installs a pinned copy in the kit's own folder. With `browser.driver: "playwright"` it uses the official **`playwright`** Claude Code plugin's MCP server instead (tool prefix `mcp__plugin_playwright_playwright__*`), which is the one whose calls are gated and recorded on Claude Code. A `playwright` MCP server of your own is detected too, but its tools must be added to the agent's `tools:` list, and its calls are neither gated nor recorded. This plugin does **not** bundle a Playwright server (a plugin-bundled MCP server's tools don't resolve for a bundled agent — a Claude Code limitation; see ADR-0015). **The independent action log (Check 0)** follows `humanInteraction.saveSession` (default `true`): agent-browser writes it itself; the Playwright MCP must be run with `--save-session`. Without a log the gate runs the act-lint + state-fingerprint checks and flags that independent verification was unavailable.

A [`SessionStart` preflight](./scripts/check-prereqs.sh) checks Node / `jq`-or-`python3` / `bash` / `curl` each session and blocks with a fix message if any are missing.

## License

MIT — see [LICENSE](./LICENSE).
