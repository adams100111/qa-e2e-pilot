#!/usr/bin/env bash
# tests/preflight/run.sh — skills/driving-browser-qa/scripts/preflight.sh.
#
# 0.9.0 (ADR-0027): the up-front --save-session detection (section 7c). Two
# real runs set humanInteraction.saveSession:true, never got a session log,
# and degraded Check 0 silently. Preflight now says so before the run starts.
# A throwaway local HTTP server stands in for the app (preflight aborts on a
# dead app by design); HOME is a temp dir so no real MCP config is read.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
PF="$HERE/../../skills/driving-browser-qa/scripts/preflight.sh"
PASS=0; FAIL=0
check() { if [[ "$2" == "$3" ]]; then echo "ok   - $1"; PASS=$((PASS+1)); else echo "FAIL - $1 (got '$2' want '$3')"; FAIL=$((FAIL+1)); fi; }
contains() { if [[ "$2" == *"$3"* ]]; then echo "ok   - $1"; PASS=$((PASS+1)); else echo "FAIL - $1 (expected output to contain '$3')"; FAIL=$((FAIL+1)); fi; }
not_contains() { if [[ "$2" != *"$3"* ]]; then echo "ok   - $1"; PASS=$((PASS+1)); else echo "FAIL - $1 (expected output NOT to contain '$3')"; FAIL=$((FAIL+1)); fi; }
WORK="$(mktemp -d)"
SRV_PID=""
cleanup() { [[ -n "$SRV_PID" ]] && kill "$SRV_PID" 2>/dev/null; rm -rf "$WORK"; }
trap cleanup EXIT

PORT="$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()')"
( cd "$WORK" && exec python3 -m http.server "$PORT" --bind 127.0.0.1 >/dev/null 2>&1 ) &
SRV_PID=$!
for _ in $(seq 1 50); do curl -s -o /dev/null "http://127.0.0.1:$PORT/" && break; sleep 0.1; done

mkdir -p "$WORK/proj/.qa" "$WORK/home"
# A private PATH: the real npm, npx, claude and agent-browser must never run here. The tools
# preflight needs are linked one by one; the four fakes log their arguments.
TOOLS="$WORK/tools"; BIN="$WORK/bin"; NONODE="$WORK/nonode"; mkdir -p "$TOOLS" "$BIN" "$NONODE"
for t in bash sh env cat curl jq grep sed awk find head seq tr mkdir dirname basename readlink node rm; do
  p="$(command -v "$t")" && ln -s "$p" "$TOOLS/$t"
done
cp -P "$TOOLS"/* "$NONODE/"; rm "$NONODE/node"
# agent-browser needs Node 22. The suite uses fakes, so it also runs where Node is older, as in CI.
export QA_BROWSER_TEST=1 QA_BROWSER_NODE_VERSION=22.0.0
export LOG="$WORK/log"; : > "$LOG"
fake() { printf '#!/usr/bin/env bash\necho "%s :: $*" >> "$LOG"\n%s\n' "$1" "$2" > "$BIN/$1"; chmod +x "$BIN/$1"; }
fake npm 'echo "npm error E404 registry says no" >&2; exit 1'
fake npx 'exit 1'
fake claude 'echo "[]"'
fake agent-browser '[ "$1" != --version ] || echo "agent-browser 0.45.1"'
cfg() { printf '%s' "$1" > "$WORK/proj/.qa/config.json"; }
pf() { ( cd "$WORK/proj" && env -u PLAYWRIGHT_MCP_SAVE_SESSION -u QA_RUN_ID -u QA_CONFIG -u QA_HARNESS -u CLAUDE_PLUGIN_ROOT -u CLAUDE_PID -u AGENT_BROWSER_EXECUTABLE_PATH -u PLAYWRIGHT_BROWSERS_PATH \
  CLAUDECODE=1 PATH="$BIN:$TOOLS" HOME="$WORK/home" QA_BROWSER_HOME="$WORK/kit" "$@" bash "${PF_AT:-$PF}" 2>&1 ); }

BASE="\"baseUrl\":\"http://127.0.0.1:$PORT/\",\"drivers\":[{\"id\":\"pw\",\"preset\":\"managed\"}]"

cfg "{$BASE,\"humanInteraction\":{\"saveSession\":true}}"
OUT="$(pf)"; RC=$?
check "app live -> preflight exits 0" "$RC" "0"
contains "saveSession on + no --save-session anywhere -> warns 'save-session: absent'" "$OUT" "save-session: absent"
contains "the warning says how to enable it" "$OUT" "PLAYWRIGHT_MCP_SAVE_SESSION=true"
contains "the warning names the opt-out" "$OUT" "humanInteraction.saveSession:false"

OUT="$(pf PLAYWRIGHT_MCP_SAVE_SESSION=true)"
contains "PLAYWRIGHT_MCP_SAVE_SESSION=true -> detected" "$OUT" "save-session: detected (PLAYWRIGHT_MCP_SAVE_SESSION)"
not_contains "PLAYWRIGHT_MCP_SAVE_SESSION=true -> no absent warning" "$OUT" "save-session: absent"

printf '%s' '{"mcpServers":{"pw":{"command":"npx","args":["@playwright/mcp@latest","--save-session","--output-dir",".playwright-mcp"]}}}' > "$WORK/proj/.mcp.json"
OUT="$(pf)"
contains "a project .mcp.json Playwright server with --save-session -> detected" "$OUT" "save-session: detected (.mcp.json)"
rm -f "$WORK/proj/.mcp.json"

mkdir -p "$WORK/home/.claude/plugins/cache/x/playwright/1"
printf '%s' '{"playwright":{"command":"npx","args":["@playwright/mcp@latest"]}}' > "$WORK/home/.claude/plugins/cache/x/playwright/1/.mcp.json"
OUT="$(pf)"
contains "the stock plugin .mcp.json (no flag) -> still absent" "$OUT" "save-session: absent"

cfg "{$BASE,\"humanInteraction\":{\"saveSession\":false}}"
OUT="$(pf)"
not_contains "saveSession:false (degrade accepted) -> no save-session line at all" "$OUT" "save-session:"

cfg "{$BASE}"
OUT="$(pf)"
contains "saveSession unset defaults to on -> absent warning" "$OUT" "save-session: absent"

# --- browser driver: resolve, report, make available ------------------------
URL="\"baseUrl\":\"http://127.0.0.1:$PORT/\""
cfg "{$BASE}"; : > "$LOG"
OUT="$(pf)"; RC=$?
check "edited drivers: exits 0" "$RC" "0"
contains "edited drivers: driver and source are printed" "$OUT" "Browser driver: playwright (edited-drivers)"
contains "edited drivers: today's ping line is unchanged" "$OUT" "Driver [pw]: managed Playwright (zero-config) — OK"
contains "edited drivers: a missing plugin is a warning" "$OUT" "claude plugin install playwright@claude-plugins-official"
check "edited drivers: nothing installed, agent-browser not started" "$(grep -cE 'plugin install|^npm|^npx|^agent-browser' "$LOG")" "0"
mv "$BIN/claude" "$WORK/claude.off"
OUT="$(pf)"; RC=$?
check "claude not on PATH never fails the run" "$RC" "0"
mv "$WORK/claude.off" "$BIN/claude"

cfg "{$URL,\"drivers\":[{\"id\":\"managed\",\"server\":\"playwright\",\"preset\":\"managed\"}]}"; : > "$LOG"
OUT="$(pf)"; RC=$?
check "bootstrap config: exits 0" "$RC" "0"
contains "bootstrap config: driver" "$OUT" "Browser driver: both (bootstrap-default)"
contains "bootstrap config: migration notice" "$OUT" "This project has no browser.driver setting"
contains "bootstrap config: agent-browser named" "$OUT" "agent-browser 0.45.1"
not_contains "bootstrap config: no Playwright ping line" "$OUT" "managed Playwright (zero-config)"
not_contains "bootstrap config: the save-session warning is Playwright's only" "$OUT" "save-session:"
contains "bootstrap config: the browser was really started" "$(cat "$LOG")" "open about:blank"

cfg "{$URL,\"browser\":{\"driver\":\"agent-browser\"}}"
OUT="$(pf)"
contains "explicit agent-browser" "$OUT" "Browser driver: agent-browser (config)"
not_contains "explicit: no notice" "$OUT" "This project has no browser.driver"

mkdir -p "$WORK/proj/.qa/runs/old"; echo old > "$WORK/proj/.qa/runs/latest"
printf '{"browser":{"driver":"playwright"}}' > "$WORK/proj/.qa/runs/old/effective-config.json"
OUT="$(pf)"
contains "a previous run's leftover pointer does not decide this run's driver" "$OUT" "Browser driver: agent-browser (config)"
OUT="$(pf QA_RUN_ID=old)"
contains "QA_RUN_ID names the run whose effective config is used" "$OUT" "Browser driver: playwright (config)"
rm -rf "$WORK/proj/.qa/runs"

# node stops halfway through the check (killed, out of memory): never "complete".
mkdir -p "$WORK/halfnode"; printf '#!/usr/bin/env bash\nprintf "driver\\tboth\\ninfo\\tBrowser driver: both\\n"; kill -9 $$\n' > "$WORK/halfnode/node"; chmod +x "$WORK/halfnode/node"
OUT="$(pf PATH="$WORK/halfnode:$BIN:$TOOLS")"; RC=$?
check "node killed during the driver check: aborts" "$RC" "1"
contains "node killed during the driver check: says so" "$OUT" "did not finish"
not_contains "node killed during the driver check: no final verdict" "$OUT" "Pre-flight complete"

cfg "{$URL,\"browser\":{\"driver\":\"selenium\"}}"
OUT="$(pf)"; RC=$?
check "invalid browser.driver aborts" "$RC" "1"
contains "invalid browser.driver: says why" "$OUT" 'browser.driver "selenium" is not valid'

cfg "{$URL}"; mv "$BIN/agent-browser" "$WORK/ab.off"
OUT="$(pf)"; RC=$?
check "a failed install aborts" "$RC" "1"
contains "a failed install shows the command" "$OUT" "npm install --ignore-scripts"
contains "a failed install shows the error" "$OUT" "registry says no"
not_contains "a failed install never reaches the final verdict" "$OUT" "Pre-flight complete"
cfg "{$URL,\"browser\":{\"autoInstall\":false}}"; : > "$LOG"
OUT="$(pf)"; RC=$?
check "autoInstall:false with a missing driver aborts" "$RC$(grep -c '^npm' "$LOG")" "10"
contains "autoInstall:false prints the command" "$OUT" "agent-browser@0.45.1"
mv "$WORK/ab.off" "$BIN/agent-browser"

printf '[{"id":"playwright@claude-plugins-official","enabled":true}]' > "$WORK/plugins-after.json"
export WORK
fake claude 'case "$*" in *install*) : > "$WORK/installed" ;; *list*) if [ -f "$WORK/installed" ]; then cat "$WORK/plugins-after.json"; else echo "[]"; fi ;; esac'
cfg "{$URL,\"browser\":{\"driver\":\"playwright\"}}"
OUT="$(pf)"; RC=$?
check "Playwright chosen, plugin just installed: stops" "$RC" "1"
contains "and asks for a restart" "$OUT" "Restart the session"
OUT="$(pf)"; RC=$?
check "after the restart: runs" "$RC" "0"
not_contains "after the restart: no plugin remark" "$OUT" "plugin"
contains "driver playwright keeps the save-session check" "$OUT" "save-session: absent"

cfg "{$BASE}"
OUT="$(pf PATH="$NONODE")"; RC=$?
check "without node: still exits 0" "$RC" "0"
contains "without node: warns that the driver was not checked" "$OUT" "node not found"
contains "without node: the save-session check still runs" "$OUT" "save-session: absent"

# --- cdpEndpoint: a URL, never an option, and never printed with its credentials
# NOJQ and NONODE: the same checks must hold in every reader. Only curl's arguments are looked at.
NOJQ="$WORK/nojq"; mkdir -p "$NOJQ" "$WORK/curl"; cp -P "$TOOLS"/* "$NOJQ/"; rm "$NOJQ/jq"
printf '#!/usr/bin/env bash\nfor a in "$@"; do printf "[%%s]" "$a"; done >> "$CURL_LOG"; echo >> "$CURL_LOG"\nexec "%s" "$@"\n' "$TOOLS/curl" > "$WORK/curl/curl"; chmod +x "$WORK/curl/curl"
export CURL_LOG="$WORK/curl.log"
ep() { cfg "{$URL,\"browser\":{\"driver\":\"agent-browser\"},\"drivers\":[{\"id\":\"mine\",\"cdpEndpoint\":\"$1\"}]}"; }
for reader in "node and jq:$TOOLS" "no jq:$NOJQ" "no node:$NONODE"; do
  name="${reader%%:*}"; P="$WORK/curl:$BIN:${reader#*:}"
  ep "http://kim:s3cret@127.0.0.1:$PORT/s3cret?token=s3cret"; : > "$CURL_LOG"
  OUT="$(pf PATH="$P")"; RC=$?
  check "$name: an endpoint with credentials: runs" "$RC" "0"
  contains "$name: the endpoint is named" "$OUT" "CDP at http://127.0.0.1:$PORT"
  not_contains "$name: the password and token are not printed" "$OUT" "s3cret"
  not_contains "$name: the user name is not printed" "$OUT" "kim"
  contains "$name: curl gets the whole endpoint, after --" "$(cat "$CURL_LOG")" "[--][http://kim:s3cret@127.0.0.1:$PORT/s3cret/json/version?token=s3cret]"
  ep "ws://127.0.0.1:$PORT/devtools/browser/s3cret"; : > "$CURL_LOG"
  OUT="$(pf PATH="$P")"
  contains "$name: a ws endpoint is asked over http, at the root" "$(cat "$CURL_LOG")" "[--][http://127.0.0.1:$PORT/json/version]"
  not_contains "$name: a ws endpoint's browser id is not printed" "$OUT" "s3cret"
  ep "127.0.0.1:$PORT"; : > "$CURL_LOG"
  OUT="$(pf PATH="$P")"; RC=$?
  check "$name: a bare host:port runs" "$RC" "0"
  contains "$name: a bare host:port is asked over http" "$(cat "$CURL_LOG")" "[--][http://127.0.0.1:$PORT/json/version]"
  ep "kim:s3cret@[::1]:1/s3cret"; : > "$CURL_LOG"
  OUT="$(pf PATH="$P")"
  contains "$name: a bare IPv6 one with a path" "$(cat "$CURL_LOG")" "[--][http://kim:s3cret@[::1]:1/s3cret/json/version]"
  contains "$name: a bare one is named" "$OUT" "CDP at http://[::1]:1 "
  not_contains "$name: a bare one's login and path are not printed" "$OUT" "s3cret"
  for bad in "-Ks3cret" "-Ks3cret:9222" "-o$WORK/written" "--proxy=s3cret" "http://u:s3cret" "file:///s3cret"; do
    ep "$bad"; : > "$CURL_LOG"; OUT="$(pf PATH="$P")"; RC=$?
    check "$name: $bad aborts" "$RC" "1"
    contains "$name: $bad: says what is wanted" "$OUT" "cdpEndpoint must be"
    check "$name: $bad never reaches curl or the output" "$(cat "$CURL_LOG" - <<<"$OUT" | grep -cE 's3cret|written')" "0"
  done
done

# An own MCP server that only the command line names: autoInstall false must not stop the run.
rm -f "$WORK/installed"
cfg "{$URL,\"browser\":{\"driver\":\"playwright\",\"autoInstall\":false}}"
OUT="$(pf)"; RC=$?
check "Playwright without the plugin, autoInstall false: aborts" "$RC" "1"
contains "and names the setting for an own server" "$OUT" '"playwrightServer": "own"'
cfg "{$URL,\"browser\":{\"driver\":\"playwright\",\"autoInstall\":false,\"playwrightServer\":\"own\"}}"
OUT="$(pf)"; RC=$?
check "playwrightServer own: runs" "$RC" "0"
contains "playwrightServer own: says what is not recorded" "$OUT" "official plugin"

cfg "{$BASE}"
mkdir -p "$WORK/alone/.agents/skills/driving-browser-qa/scripts"; cp "$PF" "$WORK/alone/.agents/skills/driving-browser-qa/scripts/"
OUT="$(PF_AT="$WORK/alone/.agents/skills/driving-browser-qa/scripts/preflight.sh" pf)"; RC=$?
check "skills copied without the engine's scripts/: exits 0" "$RC" "0"
contains "skills copied without the engine's scripts/: warns" "$OUT" "scripts/browser not found"
OUT="$(PF_AT="$WORK/alone/.agents/skills/driving-browser-qa/scripts/preflight.sh" pf CLAUDE_PLUGIN_ROOT="$HERE/../..")"
contains "CLAUDE_PLUGIN_ROOT is the fallback" "$OUT" "Browser driver: playwright (edited-drivers)"
ln -s "$(cd "$HERE/../.." && pwd)/skills" "$WORK/linked"
OUT="$(PF_AT="$WORK/linked/driving-browser-qa/scripts/preflight.sh" pf)"
contains "a linked skills directory finds the engine" "$OUT" "Browser driver: playwright (edited-drivers)"

kill "$SRV_PID" 2>/dev/null; wait "$SRV_PID" 2>/dev/null; SRV_PID=""
cfg "{$URL}"; mv "$BIN/agent-browser" "$WORK/ab.off"; : > "$LOG"
OUT="$(pf)"; RC=$?
check "a dead app never triggers an install" "$(wc -l < "$LOG" | tr -d ' ')" "0"
check "dead app -> preflight aborts non-zero" "$([[ $RC -ne 0 ]] && echo nonzero)" "nonzero"

echo "---"; echo "PASS=$PASS FAIL=$FAIL"; [[ "$FAIL" -eq 0 ]]
