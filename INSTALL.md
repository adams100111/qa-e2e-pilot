# Installing qa-e2e-pilot

Three install methods. Methods A and C make the **agent** (`qa-e2e-pilot`), the four commands (**`/qa-run`**, **`/qa-roles`**, **`/qa-resume`**, **`/qa-dashboard`**), and the nineteen **skills** discoverable by Claude Code; Method B installs the skills only. After any of them, restart Claude Code or run `/agents` to load them.

**Hooks note (Method A only):** the plugin also declares three hooks in `.claude-plugin/plugin.json`
— a `SessionStart` prerequisite check (`check-prereqs.sh`), a `PostToolUse` capture hook
(`capture-hook.sh`, records the toolstream `qa-verify` re-checks against), and a `PreToolUse` block
hook (`block-hook.sh`, blocks `browser_evaluate`/`browser_run_code_unsafe` on the act path). Claude
Code wires hooks from a plugin's manifest only when it loads the plugin through the marketplace
mechanism (**Method A**). **Methods B (npx) and C (manual) do NOT wire these hooks.** `install.sh` (Method C) installs files,
not hooks. With the default driver, `scripts/browser.sh` runs
the capture and block scripts itself, so browser acts are still recorded and gated. What you lose on a
Method C install is the session-start check, the record of shell commands, the refusal of a raw
`agent-browser` command and, with `browser.driver: "playwright"`, the browser record and gates too — `qa-verify.sh`'s deterministic checks still run (they don't depend on the hooks),
but runs will degrade to `confidence: low` more often on the no-toolstream path. Use Method A if you
want the hooks.

---

## Method A — Plugin marketplace (recommended)

```
/plugin marketplace add adams100111/qa-e2e-pilot
/plugin install qa-e2e-pilot
```

`marketplace add` also accepts a local path, which is handy for development:

```
/plugin marketplace add <path-to-your-clone>
/plugin install qa-e2e-pilot
```

Verify: the agent appears in `/agents`, `/qa-run` appears in the command list, and the skills load on demand.

---

## Method B — npx skills installer

```
npx skills@latest add adams100111/qa-e2e-pilot
```

This installs the **skill folders only**: the `skills` tool looks for `SKILL.md` files and does not read
[`scripts/skills.json`](./scripts/skills.json). You do not get the agent, the commands or the plugin's
`scripts/` folder, which holds the default browser driver, `qa-verify` and the report renderer. Use it
to read or reuse single skills. To run QA use Method A or C.

---

## Method C — Manual symlink (fallback)

Clone the repo and run the installer; it symlinks the agent, command, and each skill into `~/.claude` (override with `CLAUDE_CONFIG_DIR`):

```
git clone -b main https://github.com/adams100111/qa-e2e-pilot
bash qa-e2e-pilot/scripts/install.sh
```

Options:

- `bash scripts/install.sh --copy` — copy instead of symlink (for filesystems without symlink support). The runtime scripts are copied to `~/.claude/scripts/`; a file of yours with the same name is kept as `<name>.bak-qa-e2e-pilot` and put back on uninstall.
- `bash scripts/install.sh --uninstall` — remove what the installer created.

---

## Per-project configuration

`qa-e2e-pilot` is configured **per project under test** (so one machine can QA several apps). In the project you want to QA:

```
mkdir -p .qa
cp <path-to-plugin>/.qa/config.json.example .qa/config.json
```

Edit `.qa/config.json`:

| Field | Meaning |
|---|---|
| `baseUrl` | where the app is served, e.g. `http://localhost:3000` |
| `apiOrigin` | optional — set only if the backend API is a different origin than `baseUrl` (enables cross-origin probing); leave `""` for same-origin |
| `auth.storageState` | path to a Playwright `storageState` JSON so auth survives between sessions |
| `browser.driver` | `both` (default), `agent-browser` or `playwright` (below) |
| `browser.autoInstall` | default `true`: pre-flight installs a missing driver; `false` prints the commands |
| `drivers[]` | the browser pool; each entry has a platform `preset` (below) |
| `maxParallel` | cap on the narrow parallel path (most runs are sequential) |
| `repos[]` | `{ "role": "frontend"\|"backend"\|"reference", "path": "..." }` — all optional |
| `allowApiWrites` | default `false`; must be `true` **and** `seedableEnvMarker` present to allow any API write/seed |
| `seedableEnvMarker` | name of an env var that marks a disposable/seedable environment |

`.qa/config.json`, `.qa/runs/`, and `.qa/auth/` are git-ignored by default — only `config.json.example` is tracked.

### The browser driver

Nothing to install by hand. On the first run pre-flight finds agent-browser, or installs a pinned copy
in the kit's own folder (`~/.local/share/qa-e2e-pilot/browser`), and a Chromium if there is none. It
never changes a copy you installed. Playwright is used only for dropping external files or data.

Set `"browser": { "driver": "playwright" }` to use the Playwright MCP tools for everything. On Claude
Code that needs the official `playwright` plugin. A project with its own `drivers[]` and no
`browser.driver` already works that way.

### Driver platform presets

The default entry needs no setup:

```json
{ "id": "managed", "server": "playwright", "preset": "managed" }
```

To **attend your own logged-in Chrome** (opt-in), add a CDP driver with the preset for your platform. The preset resolves the CDP endpoint; `cdpEndpoint` overrides it.

| Preset | Resolves to | Use when |
|---|---|---|
| `managed` | a browser the driver starts itself | default, any OS, zero-config |
| `windows+wsl` | the Windows host (`/etc/resolv.conf` nameserver) `:9222` | Claude Code in WSL, Chrome on Windows |
| `windows` | `http://localhost:9222` | native Windows |
| `wsl` | `http://localhost:9222` | a CDP server running inside WSL itself |
| `linux` / `mac` | `http://localhost:9222` | native Linux/macOS |

For `windows+wsl` on **mirrored** WSL2 networking (where `localhost` already bridges to Windows), set `cdpEndpoint` to `http://localhost:9222` — an explicit `cdpEndpoint` always overrides the preset.

Start Chrome with remote debugging first, e.g.:

```
# Windows (PowerShell)
& "C:\Program Files\Google\Chrome\Application\chrome.exe" --remote-debugging-port=9222

# Linux / macOS
google-chrome --remote-debugging-port=9222
```

Pre-flight (`preflight.sh`) enumerates and pings each configured driver and tells you which are reachable before a run starts.

---

## Platform support & runtime dependencies

The plugin runs on **Windows, macOS, and Linux**. Browser driving is via
agent-browser or the Playwright MCP (the managed browser is zero-config, and attended
CDP ships `windows` / `windows+wsl` / `wsl` / `linux` / `mac` presets). The
bundled helper scripts need a small, portable toolset:

| Dependency | Why | Per-OS |
|---|---|---|
| `bash` **≥ 4** | runs the helper scripts; spec-kit ingestion (`find-spec-kit.sh`) uses associative arrays, a bash-4+ feature | Linux native (bash ≥4 by default); **Windows** via Git Bash (bundled with Git for Windows, ≥4) or WSL; **macOS ships bash 3.2** (Apple stopped updating it) — `brew install bash` and ensure the Homebrew bash is first on `PATH` (or invoke scripts explicitly with the Homebrew bash) if you hit an associative-array error |
| `node` (22 or newer for agent-browser) | runs the browser driver and bundled helper scripts; checked by the `SessionStart` prereq hook (`check-prereqs.sh`) | `brew install node` (macOS) · `apt install nodejs` (Linux) · [nodejs.org](https://nodejs.org) or `winget install OpenJS.NodeJS` (Windows) |
| `jq` **or** `python3` | JSON read/write (detector, config writer, `checkpoint.sh`/`preflight.sh`/`report-to-junit.sh`) | `brew install jq` (macOS) · `apt install jq` (Linux) · `winget install jqlang.jq` or `choco install jq` (Windows) — either `jq` or `python3` satisfies this, `jq` is preferred |
| `curl` | runtime fingerprint / liveness / `memory-sync.sh` | preinstalled on macOS, Git Bash, most Linux |
| `perl` **or** GNU `grep -P` | route/selector extraction | Linux & Git Bash ship GNU grep (`-P` works); **macOS** uses BSD grep (no `-P`) so the scripts fall back to `perl`, which ships with macOS — no action needed |

The scripts auto-detect `grep -P` and fall back to `perl` on macOS, and every
script that reads/writes JSON prefers `jq` with a fallback (`checkpoint.sh`/
`report-to-junit.sh`/`memory-sync.sh` fall back to `python3`; `preflight.sh`
falls back to `node`, then degrades gracefully to `grep` rather than
`python3`) — so a stock macOS or Git-Bash-on-Windows works once `jq` is
installed. The portability of the PCRE patterns is regression-tested in
`tests/portability/run.sh`.

## Verifying the install

1. `/agents` lists **qa-e2e-pilot**.
2. The command list includes **/qa-run**.
3. From a configured project: `/qa-run <a feature> .qa/checklist.md` runs the pipeline and writes `.qa/runs/<run-id>/report.html`.

If pre-flight aborts, read its message — it checks app liveness, the `storageState` file, driver reachability, and build-id freshness, and tells you exactly what's missing.
