# qa-e2e-pilot on opencode

Runs the same 19 skills, 6-phase orchestrator, and human-interaction gate as the Claude Code
plugin, adapted for opencode's agent markdown + `mcp` server config + skill-as-tool plugin. v1 is
**sequential-only** (ADR-0003/Task 10) — nothing here requires or assumes multi-agent dispatch. The one exception is `re-adjudicating-verdicts` (ADR-0033): it needs fresh-subagent dispatch
(`subagentDispatch: false` here), so it prints `re-adjudication unavailable on <harness>; <n>
low-confidence passes unreviewed` and the recorded verdicts stand.

## Prerequisites

- The community **`opencode-skills`** plugin installed and enabled (`"plugin": ["opencode-skills"]`
  in `opencode.json`) — it is what turns each bundled `SKILL.md` into a callable `skills_*` tool.
  Without it, the skills copied into `.opencode/skills/` are inert documents opencode never loads.
- `node` 22 or newer and `npx` on PATH. They run agent-browser and `@playwright/mcp`.
- `python3` (3.11+ recommended — `checkpoint.sh`/`preflight.sh` fall back to it when `jq` is
  absent; the accuracy-harness scorer and CI gate use `python3`/`jq` similarly).
- An opencode CLI that supports project-local `.opencode/agent/*.md`, `.opencode/command/*.md`,
  `.opencode/skills/`, and a project-local `opencode.json` `mcp` block.

## Install

From this repo:

```bash
bash harnesses/opencode/install-opencode.sh <path-to-your-project>
```

This builds `dist/opencode/` (via `scripts/build-adapter.sh opencode`) and copies:

- skills → `<project>/.opencode/skills/`
- the runtime scripts the skills call → `<project>/.opencode/scripts/`, with
  `adapters/census/`, `harness-profiles.json` and `.qa/config.json.example` beside them. A file of
  yours with the same name is kept as `<name>.bak-qa-e2e-pilot`
- the plugin's grounding files, `CONTEXT.md` and `docs/adr/`, → `<project>/.opencode/` (alongside
  the skills, not the QA'd project's own root, to avoid colliding with that project's own
  `CONTEXT.md`/`docs` — the persona instructs the agent to read these, but the reference is
  unanchored, so see "Manual accuracy run" in `docs/harness-adapters.md`)
- the agent manifest → `<project>/.opencode/agent/qa-e2e-pilot.md`
- the `/qa-run`, `/qa-roles`, `/qa-resume` and `/qa-dashboard` commands → `<project>/.opencode/command/`

It then prints the `mcp` + `plugin` fragment (from `harnesses/opencode/mcp.snippet`) —
**merge that into `<project>/opencode.json` yourself**. The installer never writes to any global
opencode config; the `playwright-qa` server is project-local, uniquely keyed, and pinned to
`@playwright/mcp@0.0.88` (the version `parse-session-log.js` and the accuracy-harness scorer
expect). A pre-existing global or `@latest`-pinned `playwright` server in your own config is fine
to keep for other work — it is simply not the server this gate reads session logs from.

## The browser

The agent uses agent-browser by default (`browser.driver: "both"`), through
`.opencode/scripts/browser.sh` in the shell. That command runs the live gates and writes the run's
record itself, so opencode needs no hooks for it. The `playwright-qa` server is used when
`browser.driver` is `playwright`. Its `--browser chromium` makes it use Playwright's own browser, so
Google Chrome is not needed; pre-flight installs that browser when it is missing. The shell needs
network access to the app under test, and to npm on first use. See
[ADR-0038](../../docs/adr/0038-browser-driver-layer.md).

## Skills become `skills_*` tools — `allowed-tools` is not enforced (Q5)

With `opencode-skills` enabled, each bundled `SKILL.md` is exposed to the agent as a callable
`skills_<name>` tool rather than an inline instruction block the agent merely reads. opencode does
**not** enforce a skill's own `allowed-tools` frontmatter the way Claude Code does — a skill
invoked this way can, in principle, reach any tool the *agent* (not the skill) is granted.

This is acceptable for qa-e2e-pilot because skill-level tool enforcement was never the thing this
plugin relies on for safety. The binding control is the **uniform post-hoc act-path gate**
(`checkpoint.sh` + `check-action-trace.js`, and — with `--save-session` — `parse-session-log.js`)
described in ADR-0015: it inspects *what was actually done* (before/after state fingerprints, the
recorded action trace, and, when available, the independent MCP session log) after the fact,
regardless of which skill or tool path produced it. That gate is harness-agnostic and does not
depend on any per-skill tool allowlist being honored.

The agent-level `permission`/`tools` deny map in `harnesses/opencode/manifest.tmpl` (the
`"playwright-qa*": true` glob plus `read`/`write`/`bash`/`grep`/`glob`) is **defense-in-depth** on
top of that — it bounds what the agent process itself can reach — not the primary safety
mechanism. Do not rely on a skill's `allowed-tools` line to constrain behavior under opencode.

**accuracy-unvalidated on this harness — see docs/harness-adapters.md (manual accuracy run
required).** No `measured-opencode` findings file exists yet under
`tools/accuracy-harness/findings/`; treat this adapter's output as unverified until that run
lands.

See `docs/harness-adapters.md` for the full cross-harness comparison and the manual accuracy-run
procedure (serve `tools/accuracy-harness/fixture/`, point `.qa/config.json` at it, run the agent
end-to-end, convert + score the bug-log against the acceptance gate). The enforced gate
(`tools/accuracy-harness/seeds.json`'s `gate` block) is **functional recall ≥ 70%, ux-objective
recall ≥ 75%, overall verdict recall ≥ 70%, precision ≥ 80%** — the "78% functional / 100%
ux-objective / 85% overall / 100% precision" figure quoted in `tools/accuracy-harness/README.md`
is the *measured* reference number from the Claude harness run, not the enforced threshold; a
harness only needs to clear the gate above, not match that number.

## Grounding files are unanchored — confirm resolution during the manual accuracy run

The installer places `CONTEXT.md` and `docs/adr/` alongside the installed skills (see "Install"
above) because the persona instructs the agent to read them — but that reference is unanchored,
so whether opencode's runtime actually resolves those paths from its cwd/plugin-root depends on
the opencode build and how `opencode-skills` exposes the plugin's material. This is **not
validated by `validate-adapters.sh`**; confirming the agent can actually read
`CONTEXT.md`/`docs/adr/` is part of the manual accuracy-acceptance run above, not a claim made in
advance.
