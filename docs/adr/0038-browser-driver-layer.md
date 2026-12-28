# ADR-0038 — One browser command in front of agent-browser and Playwright

## Status

Accepted (2026-12-28). Engine 0.13.0, qa-kit 0.8.0. Extends
[ADR-0015](./0015-human-interaction-discipline.md) (the action log),
[ADR-0017](./0017-multi-harness-portability.md) (the adapters) and
[ADR-0027](./0027-fail-fast-record-time-and-real-driver-shapes.md) (the live gates). Verdicts,
confidence, evidence kinds and `qa-verify` are unchanged.

## Context

The engine drove the browser only through the Playwright MCP tools. That tied three things to it:

- **Setup.** Each harness needed the right MCP server, and Google Chrome or a browser download.
- **Live gates.** The hooks watch MCP calls on Claude Code. Codex, Pi and opencode had none.
- **The action log.** Check 0 needs `--save-session`, which the official Claude plugin does not set.

agent-browser is a command-line browser driver. It works from any shell. Used directly it would skip
the gates and the record, and its short snapshots hide validation errors, details and totals.

## Decision

**A. One command, `scripts/browser.sh <capability> '<json>'`.** It keeps the `browser_*` names and
argument names the skills already use. For each call it picks the driver, runs `block-hook.sh`, does
the act, prints a short result and hands the full call to `capture-hook.sh`. The hooks are the same
files the Playwright path uses, so redaction, findings, screenshot hashes and denials exist once.

**B. `browser.driver` chooses: `both` (default), `agent-browser` or `playwright`.** `both` uses
agent-browser for everything it can do and Playwright for the rest, in the same command and on the
same page. With `playwright` the MCP tools are called directly, as before. A project that edited its
`drivers[]` and never set `browser.driver` stays on Playwright.

**C. Pre-flight installs what is missing.** agent-browser is pinned to 0.45.1 and `@playwright/mcp` to
0.0.88, in a folder of the kit. Copies the kit did not install are never upgraded or replaced; its own
copy is replaced only by a new one that works. Browsers of other projects in Playwright's shared cache
are kept (`PLAYWRIGHT_SKIP_BROWSER_GC=1`).
`browser.autoInstall: false` prints the commands instead.

**D. The rules are enforced in the command.** Interactive-only, compact and observe snapshots are
refused. So are `install`, `upgrade`, `doctor`, `batch`, faked responses and closing sessions of
others. During a run on Claude Code the block-hook also refuses a raw `agent-browser` shell command.

**E. Sessions belong to the run.** One session per run, plus named lanes for independent read-only
rows and race rows. `close-run` closes only the sessions the run opened. When a session is lost, the
command opens the page again, says the act was not done and exits 1. It also marks a gap in the step log, so no criterion that spans
it passes Check 0.

**F. The runtime scripts ship with every install.** `scripts/copy-runtime.sh` puts them beside the
skills for Codex, Pi, opencode and `install.sh --copy`. Before, only the skills were copied.

## Capability matrix (short form)

| Capability | `both` |
|---|---|
| navigate, back, click, type, fill form, press key, select, hover, drag, file upload, dialogs | agent-browser |
| snapshot, evaluate, wait, console, network list and bodies, resize, color scheme, screenshot | agent-browser |
| tabs, close, load and save sign-in, visible window, attach to an open browser | agent-browser |
| drop external files or data (`browser_drop`) | Playwright, attached to the agent-browser session |

The full table is in `skills/driving-browser-qa/references/driver-capabilities.md`.

## Consequences

- Codex, Pi and opencode get live gates and a live toolstream on agent-browser, with no hook set up.
- Check 0 works without extra setup on agent-browser: `browser.sh session-log`.
- A navigation and the read of its load window are recorded together, so that read cannot be forgotten.
- **A page dialog no longer costs 30 seconds a command.** With the action log on, agent-browser reads the
  page around every command, and a page that shows a dialog does not answer until a fixed 30 second limit.
  So `browser.sh` keeps a second connection to the same browser (`scripts/browser/dialogs.js`), which sees
  the dialog, answers it and lets the waiting command finish. Two facts of Chrome shape it: only a
  connection that was there when the dialog opened can answer it, and Chrome dismisses the dialog when that
  connection ends. So one small process stays connected for as long as the session is open. It needs Node
  22, which agent-browser needs too; without it, or when it cannot connect, commands wait as before. In an
  attached browser it watches only the session's own tab and the pages that tab opens. Each answer is
  written to the action log as an act made by the kit (`via: "dialogs"`).
- **An act that a dialog leaves waiting is recorded when its reply says it was done**, not before. For a click,
  the reply is the same when a timer's dialog swallowed the click (measured with 0.45.1), so the same second
  connection counts the clicks and keys that reached the page, from a script world the page cannot see. An act
  whose outcome cannot be told is not recorded, and the action log gets a gap.
- **Two runs at the same time stay apart.** A call belongs to the run of its caller, not to the run that was
  started last (`scripts/run-owner.sh`). Claude Code's hooks get a session id, and an `agent_id` for a
  subagent (measured); the shell knows the session id only. So the journal ties a session to its run, the
  two hooks around a shell command tie a subagent to the run that command journaled, and `browser.sh --run <run-id>` says it
  outright on every harness. The end of a session, also by `/clear`, gives its run back. A session without a
  run is not recorded into a run that another session is working on.
- `browser.driver` is one more setting, and the pinned versions need care on each release.
- The person needs Node 22 or newer for agent-browser. Without it, `playwright` still works.

## Known limits, with evidence

- **Two runs cannot share one Playwright server.** They would share one page, and its session log names
  neither the caller nor a time of a call (measured on 0.0.88). On Claude Code a run that comes back to a
  page which another run has taken is refused until `/qa-resume`. Elsewhere the calls made while two runs
  took turns count for neither, and `session-preflight.sh` says so. On agent-browser each run has its own browser.
- **agent-browser cannot drop external data.** It has no command for it, and its `upload` accepts only
  a file input. Playwright does it. Its drop event is synthetic (`isTrusted: false`), as before.
- **A raw `agent-browser` command is refused only where the harness runs a shell hook.** Today that is
  Claude Code. Elsewhere the rule is in the skill, and the act is missing from the record.
- **The records are written by the agent's own process.** They show tampering, they do not prevent it.
  `qa-verify` stays the authority.
- **Proven on Claude Code only**, by one full run with each driver on the same eight criteria: same
  verdicts, and no pass overridden afterwards. A visible window (`--headed`) is tested with a stand-in only.
- **Typed secrets** (`scripts/browser/secrets.js`): recognising a secret by the text of a command cannot
  cover files and scripts, so the value itself is used. `browser.sh` remembers it as a keyed fingerprint
  before typing it, and refuses to type it when it cannot. Every writer of a run checks its text against
  the fingerprints, and what was recorded earlier is cleaned in place. When the fingerprints are missing,
  shell and tool calls are recorded without their content and the other writers refuse. Each secret has
  its own mask of the same length instead of one shared `<redacted>`: with a shared one, evidence for a
  value that was never captured would match any other masked value and pass the provenance check, and a
  change from one secret to another would look like no change. Identifiers and file names are never masked,
  nor is the `capturedSubject` of `identity.json` when `personas[].expectedSubject(s)` expects it, because
  qa-verify compares the two. A value that is a number gets a mask of digits. Under
  `gates.dataPolicy: enforce` the typed values are checked when the action trace is recorded and the
  broken rules are stored in it as `dataPolicy`; both gates read them, and a masked value without that
  result is refused. `created-records.json` keeps real ids, which the clean-up needs. The
  fingerprints live outside the project, readable by this user only: someone who has them could still
  guess a short secret such as a PIN. Limits: a value that a command holds in pieces is not recognised;
  values under 4 characters are masked in shell commands and their output only; the mask shows how long
  the value is, and that of a number looks like a number; a sign-in name that the config does not expect
  is masked in `identity.json` too, so that identity counts as unverified; screenshots are not changed.
- **Not proven yet:** a full agent run on Codex, Pi or opencode. The installs are tested with a
  stand-in for agent-browser. The accuracy run in `docs/harness-adapters.md` is still manual.

## Alternatives rejected

- **agent-browser's own MCP server.** Its snapshots are interactive-only by default, which hides what a
  tester must see. Its tool names would need a second set of gates.
- **An MCP server bundled in this plugin.** Its tools did not resolve for the plugin's agent. See
  `docs/known-issues/bundled-mcp-tool-resolution.md`.
- **Replacing Playwright.** Some rows need it, and projects set up for it must keep working.
- **Letting the agent call `agent-browser` directly.** No gate would run and nothing would be recorded.
