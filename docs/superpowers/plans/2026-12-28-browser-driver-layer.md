# Browser driver layer: agent-browser or Playwright

> For agentic workers: implement with `sdd-lanes:sdd-lanes` (plan-lite format), tests first.

**Status:** approved 2026-12-28 (both recommendations below accepted). Merge waits for a separate OK.

**Goal:** the engine drives either agent-browser or Playwright, chosen in config. agent-browser is
used wherever it can do the job, and Playwright covers the rest. A configured driver that is missing
is installed automatically. Criteria, baking, UX detectors, probing, screenshots, journal,
checkpoints and verify gates keep working.

## Where Playwright is wired in today

| Area | Files | Coupling |
|---|---|---|
| Tool grants | `harness-profiles.json`, `core/persona-body.md`, `harnesses/*`, `build-adapter.sh` | 23 `browser_*` tools with a Playwright prefix; three harnesses launch `@playwright/mcp@0.0.79` |
| Hooks | `.claude-plugin/plugin.json`, `block-hook.sh`, `capture-hook.sh` | Matchers name the Playwright MCP. The deny hook does not see Bash at all |
| Evidence | `toolstream.sh`, `provenance.sh`, `record-evidence.sh`, `screenshot-evidence.sh`, `write-probe-gate.js` | Match on the `browser_*` suffix; findings are read from the Playwright response text |
| Verify | `qa-verify.sh`, `checkpoint.sh`, `session-preflight.sh`, `check-action-trace.js`, `parse-session-log.js`, `session-to-toolstream.js` | Same suffixes, plus the `.playwright-mcp/` session log and HAR |
| Setup | `preflight.sh`, `init-config.sh`, `check-prereqs.sh`, `.qa/config.json.example` | Default driver is `playwright`; checks for `--save-session` |
| Skills and docs | 13 skills that name browser tools, `driver-capabilities.md`, `extending-drivers.md`, `CONTEXT.md`, install docs | Tool names in prose |
| qa-kit | `harness-profiles.qakit.json`, `build-qakit-adapter.sh`, `/qa-tracker` | The `{{BROWSER_TOOLS}}` text only |

`.mcp.json` is empty and stays empty: tools from an MCP server bundled in this plugin did not resolve
for its agent (`docs/known-issues/bundled-mcp-tool-resolution.md`).

## Design

**One command, `scripts/browser.sh <capability> [json | -]`.** It keeps the existing `browser_*` names
as the capability vocabulary, so skills, traces and gates share one set of words. For each call it:

1. picks the driver from config and the matrix below;
2. runs the existing `block-hook.sh` checks (mutating evaluate, write probe, load window);
3. runs the driver;
4. returns the result in the shape the evidence code already reads;
5. passes the call to the existing `capture-hook.sh`, so redaction, findings, screenshot hashes and
   reminders are reused, not copied.

With `driver: "playwright"`, the Playwright MCP tools are called directly, as today. The command works
through Bash, so Codex, Pi and opencode also get the live checks for agent-browser calls.

**Why not `agent-browser mcp`:** its snapshots default to interactive-only, which the rules forbid; a
bundled server hits the known issue above; and its tool names would need a second set of gates.

**Rules enforced in the command, not only in prose**

- Refuses `-i`, `--observe`, `close --all`, `install`, `upgrade`, `doctor`, `batch` and
  `network route`. `browser_snapshot` takes a `selector`; form reads must pass one.
- During a live run, `block-hook.sh` also denies raw `agent-browser` calls made through Bash. That
  needs `Bash` in the PreToolUse matcher; it exits at once when the command has no `agent-browser`.
- Secrets arrive on stdin or as an environment variable name. The command looks up the field's type
  and name before recording, because `fill @e18 <value>` alone does not show that it is a password.
  Cookie and Authorization headers are removed from network output.

**Sessions**

- One session per run, named from the run id. A persona switch closes it and opens it again with that
  persona's `storageState`. Only sessions recorded in the run directory are ever closed.
- Sessions can disappear: this machine's launcher closes them after 10 idle minutes, which happened
  during testing. The command sets a longer timeout for its own session, detects a relaunch, restores
  the state and journals the gap. It never treats an empty network list after a relaunch as clean.
- The request list accumulates across pages, so each read returns rows since the last one.

**Independent action log (Check 0).** Playwright has `--save-session`. The agent-browser equivalent is
its daemon's own step log (`--capture flow`, `flow steps --json`). It lists each action in order but
not evaluate payloads or typed values. The check compares it with the recorded calls, so an action
made outside the command shows up. The feature is marked experimental: if the log is missing, Check 0
is reported unavailable, as it is today.

## Capability matrix (default setting)

"Measured" means I ran it on agent-browser 0.45.1 against a local page.

| Capability | Driver | Evidence |
|---|---|---|
| navigate, back | agent-browser | Measured |
| snapshot, scoped to a selector | agent-browser | Measured; shows error text and field values, masks passwords |
| click, type, fill form, press key, select, hover | agent-browser | Click, fill, press, select and hover measured, including a React-style tracked input. Append typing: from its help |
| drag an element | agent-browser | Measured; real (trusted) drop event |
| **drop external files or data** | **Playwright** | agent-browser has no command for it; `upload` refuses anything but a file input |
| file upload | agent-browser | Measured on a file input |
| dialogs | agent-browser | Alert, confirm and prompt measured. Opened with `--no-auto-dialog`, since alerts are otherwise accepted |
| evaluate | agent-browser | Measured, including async and `observe.js` unedited |
| wait | agent-browser | Condition wait measured; text wait from its help |
| console messages and uncaught errors | agent-browser | Measured. Two commands (`console`, `errors`) merged into one result |
| network list | agent-browser | Measured: 503 during load, and both the 302 and the 500 of a redirect |
| request and response bodies | agent-browser | Measured on a rejected POST |
| resize, colour scheme | agent-browser | Measured |
| screenshot | agent-browser | Viewport measured; full page from its help |
| tabs, close | agent-browser | Measured |
| load `storageState` | agent-browser | Measured with a Playwright-format file (cookies and localStorage) |
| save `storageState` | agent-browser | On this machine it writes an encrypted `.enc` file, so sharing it with Playwright needs handling |
| UX detectors, census crawl, form inventory | agent-browser | They run through evaluate; not yet run themselves, lane D does |
| attended CDP browser | agent-browser | From its help (`--cdp`, `--pin-tab`); not yet run |
| visible window (`/qa-tracker --clicks`) | agent-browser | Needs full Chromium, not the headless shell; not yet run |

**The Playwright fallback uses the same page.** I attached Playwright MCP 0.0.88 to a live
agent-browser session, dropped a file, and the page kept its form state. So the fallback is one
short-lived attach per call, not a second browser with its own sign-in. Playwright's drop event is
synthetic (`isTrusted: false`), which is also true of the drop the kit uses today.

## Config

```jsonc
"browser": {
  "driver": "both",          // "agent-browser" | "playwright" | "both" (default)
  "autoInstall": true,       // false: print the install commands and stop
  "agentBrowserPath": ""     // empty: PATH first, then the kit's own copy
}
```

- `both`: agent-browser first, Playwright for the rows marked Playwright.
- `agent-browser`: never uses Playwright. A criterion that needs an external drop is recorded
  `blocked`, and the reason names the setting that would cover it.
- `playwright`: today's behaviour.
- `drivers[]` keeps its job (pool entries, presets, CDP endpoints).
- The choice is written to `effective-config.json` and the report.

## Automatic install

Runs in QA pre-flight, never at session start. It installs only what the config selects and only when
it is missing. It never upgrades or replaces an existing copy.

| Missing | Action |
|---|---|
| agent-browser | `npm install` of pinned `agent-browser@0.45.1` into a kit-owned directory (needs Node 22 or later) |
| A browser for it | `npx playwright install --only-shell chromium`, or full `chromium` for a visible window |
| Playwright as fallback | Pinned `@playwright/mcp`, fetched the first time a fallback is needed |
| Playwright as main driver, Claude | `claude plugin install playwright@claude-plugins-official`, then stop and ask for a restart, because the new tools only load in a new session |
| Playwright as main driver, others | The existing `npx` entry, plus its browser |

This never runs `agent-browser install`, `upgrade` or `doctor --fix`. A lock stops two runs installing
at once. A failed install stops pre-flight with the command and its error.

## Work, tests first

| Lane | Content | Main suites |
|---|---|---|
| A | `browser.sh`: driver choice, translation, refusals, sessions, relaunch handling. Tested with a fake `agent-browser` and saved real responses | new `browser-driver`, `browser-session` |
| B | Evidence: findings shapes, secrets, hooks for Bash, Check 0 from the step log, `.playwright-mcp` lookups | `capture-hook`, `block-hook`, `toolstream`, `provenance`, `action-trace`, `qa-verify`, `checkpoint` |
| C | Config, bootstrap, pre-flight, automatic install (fake `npm`, `npx`, `claude`) | `preflight`, `init-config`, `profile`, new `browser-install` |
| D | Playwright fallback, then an end-to-end run on the accuracy-harness pages with each setting | new opt-in live suite, skipped with a message when no browser exists |
| E | Persona, skills, four harness adapters, qa-kit text, ADR-0038, CONTEXT, docs, versions | `validate-adapters`, `installers`, `skill-gate-consistency`, `qakit-adapters` |

A comes first; B and C follow in parallel; then D and E. Final gate: both CI scripts, both adapter
validators and suite coverage. Then push, open the PR, and wait for the OK to merge.

No gate is loosened, and no new verdict or evidence kind is added. Existing Playwright fixtures must
pass unchanged.

## Decisions (approved)

1. A config with no `browser` key whose `drivers[]` is absent, empty or exactly the bootstrap entry
   (`{id:"managed", server:"playwright"|"playwright-qa", preset:"managed"}`, no other key) resolves to
   `both`, with a pre-flight notice. Any edited entry resolves to `playwright`. The file is not rewritten.
2. Parallel read-only lanes get their own sessions, named from the run id, limited by the free session
   slots, all closed by the run. `close --all` is never used.
3. The agent gets the short output; the full evidence goes to the recorder. Playwright's MCP tools are
   used only when Playwright is the chosen driver.

## Interfaces (fixed before the lanes start)

`scripts/browser.sh` runs `scripts/browser/cli.js` (node, no dependencies).

- `browser.sh <capability> [json|-] [--lane <name>]`: exit 0 ok, 1 the act failed, 2 refused by a rule or gate,
  3 no free session slot, 4 driver unavailable.
- `browser.sh open-session [--state <storageState.json>] [--lane <name>]`, `close-run`, `save-state --out <file>`,
  `session-log`, `driver`, `ensure`.
- `scripts/browser/config.js` exports `resolveDriver(projectDir, env)` returning
  `{driver, source: "config"|"bootstrap-default"|"default"|"edited-drivers", notice, autoInstall,
  agentBrowserPath, cdpEndpoint}`; an unknown `browser.driver` throws. Reads the run's
  `effective-config.json` first when a run is active, then `.qa/config.json`.
- `scripts/browser/install.js` exports `findAgentBrowser(cfg, env)` (config path, then PATH, then the kit copy;
  returns `{path, version, source, env}` or `null`), `findChromium(env, {headed})`, `playwrightMcp(env)`
  (returns the argv that starts the pinned MCP) and `ensure(cfg, env, {need})`. Pins: `agent-browser@0.45.1`,
  `@playwright/mcp@0.0.88`. Kit directory: `${QA_BROWSER_HOME:-$HOME/.local/share/qa-e2e-pilot/browser}`.
- Tool name on recorded events: `agent-browser__browser_<verb>`; a Playwright fallback act records
  `playwright__browser_<verb>`.
- Session registry: `.qa/runs/<run-id>/browser-sessions.json`. Session name:
  `qa-<run-id, trimmed>-<hash of project path and run id>[-<lane>]`.
- Independent log: each agent-browser reply carries `recorded.seq`, the step number in the daemon's own log.
  The command keeps the numbers it caused. A daemon step with any other number is an act made outside it.
