# Driver capability map

The skills call browser tools **by capability**, never by a hard-coded server name. This file maps each capability to each driver and is the one place that describes how to work with agent-browser. A new driver is added as described in [extending-drivers.md](../../../docs/extending-drivers.md). When a driver lacks a capability, the step that needs it **falls back or records `blocked`**. It never fakes a pass.

## Which driver this run uses

`browser.driver` in `.qa/config.json` is `agent-browser`, `playwright` or `both` (the default). Pre-flight resolves it and prints the result; `browser.sh driver` prints it again. Use that driver for the whole run.

| Setting | What does the work |
|---|---|
| `both` | agent-browser for everything. Only `browser_drop` with external files or data goes to Playwright, on the same page, inside the same command |
| `agent-browser` | agent-browser only. A `browser_drop` row is `blocked`, naming the setting |
| `playwright` | the Playwright MCP tools, called directly. `browser.sh` refuses capability calls with exit 4 |

A project that edited its `drivers[]` and never set `browser.driver` stays on Playwright.

## Working with agent-browser

```bash
B="<driving-browser-qa base directory>/../../scripts/browser.sh"; RUN=<run-id>
bash "$B" browser_navigate '{"url":"https://app.example/list"}' --run "$RUN"
bash "$B" browser_snapshot '{"target":"[role=dialog]"}' --run "$RUN"
bash "$B" browser_click '{"target":"#save"}' --run "$RUN"
```

Capability and argument names are the same as the Playwright MCP tools; `browser_file_upload` also needs `target`, the file input. A single quote inside the JSON ends the shell argument: write `\"` in code and selectors. For text with an apostrophe send the JSON on stdin: `bash "$B" browser_type - <<'EOF'`. The command runs the live gates (`block-hook.sh`) and records each act (`capture-hook.sh`) itself, on every harness.

**Rules**

- **Give `--run <run-id>` on every call.** Another run can be under way in the same project, and without it a call can go to that run's browser.
- **Scope the snapshot.** `target` is a CSS selector of the region you are reading: the open dialog, the form, the table. Without it you get the whole page. Interactive-only, compact and observe snapshots are refused: they hide validation errors, details and totals.
- **Act on what the snapshot shows.** `target` of an act is a snapshot ref (`@e12`) or a unique CSS selector. `browser_drop` and `browser_evaluate` take a CSS selector only.
- **Never call `agent-browser` directly during a run.** Its acts would be missing from the record. The block-hook refuses it where the harness has hooks; the rule holds everywhere.
- **Never `close --all`.** Other people's sessions run on the same machine. End the run with `browser.sh close-run`, which closes only this run's sessions.
- **One session per run**, called `main`. `--lane <name>` on a call uses another session. Lanes are only for the ship profile's independent read-only rows and for race rows (see `fanning-out-criteria`). Exit 3 means no session slot is free: run those rows one at a time in the main session.
- **One command at a time per lane.** A second one waits for the first, up to 3 minutes, then exits 1.
- **Arguments over 100 KB are refused**: they could not be checked and recorded whole.
- **Dialogs.** An open `alert`, `confirm`, `prompt` or `beforeunload` blocks every other call until `browser_handle_dialog`. The act that was under way is recorded once you answer. Read that reply: when it says the act was not done, or that this is not known, look at the page and do the act again if it is missing.
- **First use can take minutes** (it may install the browser). Give the shell call a long timeout.

**Load window.** `browser_navigate` waits for the page, reads its requests, records both and prints the failed ones. A separate `browser_network_requests` afterwards is allowed but not needed. On Playwright it is still required after every navigation.

**Sign-in**

| Need | Command |
|---|---|
| Start as a persona | `browser.sh open-session --state <storageState file>` before the first navigate. Same file format as Playwright |
| Save a sign-in | `browser.sh save-state --out <file>` |
| Let the person see the window (attended sign-in) | `browser.sh open-session --headed` |
| Use the person's own open browser | `browser.sh open-session --attach`; it must be a CDP entry in `drivers[]` |

An attached browser keeps its own sign-in, so `--state` is refused there. When the first `drivers[]` entry is a CDP one, every session attaches, also without `--attach`: runs as a saved persona need the managed entry first.

`open-session` ends the lane's earlier session, so call `browser_network_requests` first and journal what it shows. The window size and color scheme belong to a session: set them again after its first navigate.

**Payload files.** Do not retype a shipped script. Pass its path, and add `then` for code that runs after it:

| Script | Call |
|---|---|
| `observe.js` | `{"filename":"<path>"}`, later rounds `{"function":"() => __qaObserve({ digestSelector: \"body\", runUx: true })"}` |
| `ux-detectors.js`, `crawl-safety.js`, `form-inventory.js` | `{"filename":"<path>"}` |
| `overlay-stack.js` | `{"filename":"<path>","then":"window.__overlayStack.extractOverlayStack()"}` |
| `click-by-text.js` | `{"filename":"<path>","then":"(\"Manage\")"}` |
| `react-set-input.js` | `{"filename":"<path>","then":"(\"#area\")"}` |
| `backend-probe.js` | `{"filename":"<path>","then":"return await probe({\"url\":\"/api/x\"});"}` |

A payload that changes the page is refused, as on Playwright. The sanctioned write probe is admitted in the `backend-probe.js` form above, under its usual conditions (see `probing-apis-through-browser` Step 4). `filename` with `then` is for `browser.sh` only: on Playwright pass the script text and the call together in `function`.

**Secrets.** Name an environment variable instead of the value: `{"target":"#password","textEnv":"QA_PASSWORD"}`, or `valueEnv` in a `browser_fill_form` field. A file that holds only the value works too: `textFile` / `valueFile`. Load the variable from the project's secret file or the harness environment; never write the value in the command. Password-like fields are also found by asking the page, and their values are masked in the record and the output. So are values of password-, token- and key-like names in addresses, request and response bodies and `browser.sh` shell commands; ordinary fields stay readable. A secret that was typed is remembered as a keyed fingerprint outside the project, and is masked in every command, output, journal line, evidence file and bug of the run, earlier ones included. Its mask is a row of signs such as `*#~^=+`, always the same for the same value, so a read-back of it can still be compared. Text passed through `-` is masked in the act and in shell commands, because nobody can tell where it came from; give ordinary text in the call itself when the record should show it.

**Independent action log (Check 0).** It follows `humanInteraction.saveSession` (default `true`) on both drivers. On agent-browser, `browser.sh session-log` prints `{"path","count"}`. Note `count` before a criterion's act and pass it as `--session-from`; pass `path` as `--session-log`. Every act adds itself to the log. A lost session leaves a gap in the log, and a criterion that spans the gap does not pass Check 0. A page dialog is reported by the act that opened it; answer it with `browser_handle_dialog` before anything else. If the page opens another one, the answer reports that.

**Exit codes**

| Code | Meaning | Do |
|---|---|---|
| 0 | done | go on |
| 1 | not confirmed | read the message before repeating anything. "Session was lost": the act was **not** done and the page is open again; set the window size and color scheme again, take a **new** `session-log` count as `N`, and repeat the criterion's steps. Timed out, or done but not recorded: the act may have happened, so read the page first |
| 2 | refused by a rule or gate | do what the message says; never work around it |
| 3 | no free session slot | run the row in the main session |
| 4 | driver unavailable | relay the message; the criterion is `blocked` |

## Capability → tool, per driver

| Capability (what a skill needs) | `agent-browser` (through `browser.sh`) and `playwright` / `playwright-cdp` | `stagehand` | `browser-use` |
|---|---|---|---|
| navigate to URL | `browser_navigate` | `stagehand_navigate` | `navigate` / `go_to_url` |
| navigate back | `browser_navigate_back` | act: "go back" | `go_back` |
| accessibility snapshot (refs) | `browser_snapshot` | `stagehand_observe` | `get_state` / `extract_content` |
| click | `browser_click` | `stagehand_act` ("click …") | `click_element` |
| type into field | `browser_type` | `stagehand_act` ("type …") | `input_text` |
| fill a whole form | `browser_fill_form` | `stagehand_act` (per field) | per-field `input_text` |
| press key | `browser_press_key` | `stagehand_act` ("press …") | `send_keys` |
| select option | `browser_select_option` | `stagehand_act` | `select_dropdown_option` |
| hover | `browser_hover` | `stagehand_act` ("hover …") | — |
| drag one element onto another | `browser_drag` | `stagehand_act` ("drag …") | — |
| drop external data onto an element | `browser_drop` (agent-browser cannot; `both` sends it to Playwright) | — | — |
| **run JS in page (`evaluate`)** | `browser_evaluate` | ⚠️ usually none | ⚠️ usually none |
| upload file | `browser_file_upload` | `stagehand_act` | `upload_file` |
| handle dialog | `browser_handle_dialog` | (auto) | (auto) |
| wait for condition | `browser_wait_for` | (built into act) | `wait` |
| **read console messages** | `browser_console_messages` | ⚠️ usually none | ⚠️ usually none |
| **list network requests** | `browser_network_requests` | ⚠️ usually none | ⚠️ limited |
| **read a network response body** | `browser_network_request` | ⚠️ usually none | ⚠️ usually none |
| emulate color scheme (`prefers-color-scheme`, ship dark revisits) | `browser_emulate_media` | — | — |
| screenshot | `browser_take_screenshot` | `screenshot` | `take_screenshot` |
| separate sessions / tabs | agent-browser: `--lane <name>`; Playwright: `browser_tabs` (+ contexts) | per-instance | per-instance |
| close | `browser_close` | `close` | `close` |

(Exact tool names vary by MCP version — confirm with the server's tool list; the point is to match by *capability*.)

## The capability tiers

- **Drive-UI tier** (navigate, snapshot/observe, click, type, screenshot, wait): every driver above supports it. Any driver can run `driving-browser-qa`'s basic act→wait→assert loop.
- **Diagnostic tier** (⚠️ rows: `evaluate`, console messages, network list + **response body**): this is what the *differentiators* depend on —
  - `probing-apis-through-browser` reads the network **response body** and runs an in-page authenticated fetch (`evaluate`).
  - `verifying-backend-persistence` / `verifying-computed-logic` read the **API response** to reconcile FE vs API, and inject `react-set-input.js` / `backend-probe.js` via `evaluate`.
  - `driving-browser-qa` reads **console messages** after each step to catch client exceptions (bug #1) and network status (bugs #2, #4–6, #10).

**Agentic drivers (Stagehand, browser-use) typically lack the diagnostic tier.** They're great at *driving* a UI but usually can't hand you the raw network body or run arbitrary in-page JS.

## Rule of thumb for driver selection

- Use **agent-browser or Playwright** (managed or attended) for any criterion whose verdict depends on **baking, computed-logic reconciliation against the API, or probing** — i.e. most differentiated criteria. These need the diagnostic tier.
- An **agentic driver** is fine for **drive-and-visually-verify** criteria, or as an extra driver on the narrow parallel `fanning-out-criteria` path for **read-only** checks.
- If a configured driver lacks a capability a criterion needs: prefer the network tab fallback (if any), else record the affected step's criterion as **`blocked`** with the reason ("driver `<id>` lacks network-response-body capability"), not a pass.
- Pre-flight (`scripts/preflight.sh`) resolves the browser driver, detects cross-origin capability and pings each configured driver; it does **not** introspect per-tool capabilities — use this table to decide which driver a criterion belongs on.
