# qa-e2e-pilot on Pi

Runs the same 19 skills, 6-phase orchestrator, and human-interaction gate as the Claude Code
plugin, adapted for Pi's agent markdown + `pi-mcp-adapter` proxy tool. v1 is **sequential-only**
(ADR-0003/Task 10) — nothing here requires or assumes subagent dispatch. The one exception is `re-adjudicating-verdicts` (ADR-0033): it needs fresh-subagent dispatch
(`subagentDispatch: false` here), so it prints `re-adjudication unavailable on <harness>; <n>
low-confidence passes unreviewed` and the recorded verdicts stand.

## Prerequisites

- A Pi CLI/runtime with `pi-mcp-adapter` installed and configured to read a project-local
  `.pi/mcp.json`.
- `node` 22 or newer and `npx` on PATH. They run agent-browser and `@playwright/mcp`.
- `python3` (3.11+ recommended — `checkpoint.sh`/`preflight.sh` fall back to it when `jq` is
  absent; the accuracy-harness scorer and CI gate use it too).

## Install

From this repo:

```bash
bash harnesses/pi/install-pi.sh <path-to-your-project>
```

This builds `dist/pi/` (via `scripts/build-adapter.sh pi`) and copies:

- skills → `<project>/.pi/agents/skills/`
- the runtime scripts the skills call → `<project>/.pi/agents/scripts/`, with
  `adapters/census/`, `harness-profiles.json` and `.qa/config.json.example` beside them. A file of
  yours with the same name is kept as `<name>.bak-qa-e2e-pilot`
- the plugin's grounding files, `CONTEXT.md` and `docs/adr/`, → `<project>/.pi/agents/`
  (alongside the skills, not the project's own root — the persona instructs the agent to read
  these, but the reference is unanchored, so see "Manual accuracy run" below)
- the agent manifest → `<project>/.pi/agents/qa-e2e-pilot.md`
- the `/qa-run`, `/qa-roles`, `/qa-resume` and `/qa-dashboard` prompts → `<project>/.pi/prompts/`
- the `mcpServers` fragment (from `harnesses/pi/mcp.snippet`) → `<project>/.pi/mcp.json`

The installer never writes to `~/.pi` or any other global Pi config; the `playwright-qa` server
is project-local, uniquely keyed, and pinned to `@playwright/mcp@0.0.88`.

## The browser

The agent uses agent-browser by default (`browser.driver: "both"`), through
`.pi/agents/scripts/browser.sh` in the shell. That command runs the live gates and writes the run's
record itself, so Pi needs no hooks for it. The `playwright-qa` server is used when
`browser.driver` is `playwright`. Its `--browser chromium` makes it use Playwright's own browser, so
Google Chrome is not needed; pre-flight installs that browser when it is missing. The shell needs
network access to the app under test, and to npm on first use. See
[ADR-0038](../../docs/adr/0038-browser-driver-layer.md).

## Proxy by default

The Pi agent manifest grants the `mcp` **proxy tool**, not per-capability browser tools — Pi's
`tools:` frontmatter lists `mcp` and the agent calls `playwright-qa`'s methods through that single
proxy (see `harness-profiles.json`'s `pi.grantStyle: "proxy"` and `pi.toolPrefix:
"mcp:playwright-qa/"`). This is the supported default and requires no extra configuration.

**Direct-tool mode is an opt-in.** If your Pi build exposes MCP server tools directly (bypassing
the `mcp` proxy), you may grant those tools instead of `mcp` in a locally-edited copy of the agent
manifest — this is not the shipped default, is not covered by the accuracy harness, and you take
on verifying it yourself.

## VERSION-PIN note

The `playwright-qa` server is pinned to `@playwright/mcp@0.0.88` — the version/session-log format
`parse-session-log.js` parses and the accuracy-harness scorer expects. The human-interaction gate
(Check 0) reads session logs **only from the pinned `playwright-qa` server** — it does not scan
other MCP servers. A coexisting user `playwright` server on `@latest` (or any other version) in
your own `.pi/mcp.json` is fine to keep for other work/driving, but its logs are **not** the
Check-0 evidence source; only `playwright-qa`'s session log is.

## R1 caveat: validate `--save-session` under the proxy

`mcp.snippet` launches `@playwright/mcp` with `--save-session --output-dir .playwright-mcp`,
which is expected to write `.playwright-mcp/session-*/session.md` per ADR-0015's driver-launch
contract. **Validate this on your Pi build before relying on Check 0**: some proxy layers may not
surface the underlying MCP server's `--save-session` output faithfully. If `session.md` is not
written (or not reconcilable) when driving through the `mcp` proxy, the human-interaction gate
degrades to **Check 1∧2∧3** (workaround lint + before/after state fingerprints) and flags
independent verification as unavailable, rather than failing the run — see
`skills/driving-browser-qa/references/interaction-discipline.md`.

## Manual accuracy run

**accuracy-unvalidated on this harness — see docs/harness-adapters.md (manual accuracy run
required).** A first, PARTIAL measured run exists
(`tools/accuracy-harness/findings/measured-pi-run.json`, 2026-09-07: 10 criteria before a headless
session hang, 23% overall recall at 100% precision — GATE FAIL); it proves the pipeline *executes*
on Pi, not that it meets the gate. Treat this adapter's output as unverified until a complete run
passes (see `docs/harness-adapters.md`'s manual-accuracy-run section for the field notes —
headless permission handling and the in-session-persona workaround).

Before trusting this adapter on your project, run it once against the bundled fixture and score
it — see `docs/harness-adapters.md` for the full procedure (serve
`tools/accuracy-harness/fixture/`, point `.qa/config.json` at it, run the agent end-to-end,
convert + score the bug-log against the acceptance gate). The enforced gate
(`tools/accuracy-harness/seeds.json`'s `gate` block) is **functional recall ≥ 70%, ux-objective
recall ≥ 75%, overall verdict recall ≥ 70%, precision ≥ 80%** — the "78% functional / 100%
ux-objective / 85% overall / 100% precision" figure quoted in `tools/accuracy-harness/README.md`
is the *measured* reference number from the Claude harness run, not the enforced threshold; a
harness only needs to clear the gate above, not match that number.

The installer places `CONTEXT.md` and `docs/adr/` alongside the installed skills (see "Install"
above) because the persona instructs the agent to read them — but that reference is unanchored,
so whether Pi's runtime (and the `pi-mcp-adapter` proxy layer) actually resolves those paths from
its cwd/plugin-root depends on the Pi build, similar to the `--save-session` caveat above. This
is **not validated by `validate-adapters.sh`**; confirming the agent can actually read
`CONTEXT.md`/`docs/adr/` is part of this manual accuracy-acceptance run, not a claim made in
advance.
