#!/usr/bin/env bash
# tests/browser-config/run.sh — scripts/browser/config.js resolveDriver():
# which browser driver a project uses, and why (source / notice).
# Pure file reads in temp dirs: no browser, no network, no real HOME.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
MOD="$ROOT/scripts/browser/config.js"
PASS=0; FAIL=0
check() { if [[ "$2" == "$3" ]]; then echo "ok   - $1"; PASS=$((PASS+1)); else echo "FAIL - $1 (got '$2' want '$3')"; FAIL=$((FAIL+1)); fi; }
contains() { if [[ "$2" == *"$3"* ]]; then echo "ok   - $1"; PASS=$((PASS+1)); else echo "FAIL - $1 (got '$2', expected it to contain '$3')"; FAIL=$((FAIL+1)); fi; }
command -v node >/dev/null 2>&1 || { echo "ERROR: browser-config: node is required" >&2; exit 1; }
WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT
P="$WORK/proj"; mkdir -p "$P/.qa/runs" "$WORK/home"
cfg() { printf '%s' "$1" > "$P/.qa/config.json"; }
eff() { mkdir -p "$P/.qa/runs/$1"; printf '%s' "$2" > "$P/.qa/runs/$1/effective-config.json"; }
latest() { printf '%s\n' "$1" > "$P/.qa/runs/latest"; }
# r <js expression over d> [NAME=value ...] — resolve the project and print the expression,
# or "THROWS: <message>".
r() {
  local expr="$1"; shift
  env -i PATH="$PATH" HOME="$WORK/home" "$@" node -e '
    const { resolveDriver } = require(process.argv[1]);
    let d;
    try { d = resolveDriver(process.argv[2], process.env); }
    catch (e) { console.log("THROWS: " + e.message); process.exit(0); }
    const v = eval(process.argv[3]);
    console.log(typeof v === "string" ? v : JSON.stringify(v));' "$MOD" "$P" "$expr" 2>&1
}
DS='d.driver+"|"+d.source'
BOOT='{"id":"managed","server":"playwright","preset":"managed"}'

# --- no config / default ---------------------------------------------------
check "no config file -> both, default" "$(r "$DS")" "both|default"
check "no config file -> nothing to migrate, no notice" "$(r 'd.notice')" "null"
check "result has exactly the agreed keys" "$(r 'Object.keys(d).sort().join(",")')" \
  "agentBrowserPath,attach,autoInstall,cdpEndpoint,driver,notice,playwrightServer,source"
check "autoInstall defaults to true" "$(r 'd.autoInstall')" "true"
check "agentBrowserPath defaults to empty" "$(r 'd.agentBrowserPath')" ""
check "cdpEndpoint defaults to null" "$(r 'd.cdpEndpoint')" "null"

# --- decision 1: configs with no browser key -------------------------------
cfg '{"baseUrl":"http://localhost"}'
check "no browser key, no drivers -> both, default" "$(r "$DS")" "both|default"
contains "and a notice says how to go back" "$(r 'd.notice')" '"driver": "playwright"'
cfg '{"drivers":[]}'
check "empty drivers -> both, default" "$(r "$DS")" "both|default"
cfg "{\"drivers\":[$BOOT]}"
check "bootstrap entry -> both, bootstrap-default" "$(r "$DS")" "both|bootstrap-default"
contains "bootstrap entry -> notice" "$(r 'd.notice')" "agent-browser"
cfg '{"drivers":[{"id":"managed","server":"playwright-qa","preset":"managed"}]}'
check "bootstrap entry (playwright-qa) -> both" "$(r "$DS")" "both|bootstrap-default"
for e in '{"id":"pw","server":"playwright","preset":"managed"}' \
         '{"id":"managed","server":"mine","preset":"managed"}' \
         '{"id":"managed","server":"playwright","preset":"mac"}' \
         '{"id":"managed","server":"playwright"}' \
         '{"id":"managed","server":"playwright","preset":"managed","note":"x"}' \
         "$BOOT,$BOOT"; do
  cfg "{\"drivers\":[$e]}"
  check "edited drivers -> playwright: $e" "$(r "$DS")" "playwright|edited-drivers"
done
check "edited drivers -> notice is null (today's behaviour)" "$(r 'd.notice')" "null"

# --- explicit setting always wins ------------------------------------------
for v in agent-browser playwright both; do
  cfg "{\"browser\":{\"driver\":\"$v\"},\"drivers\":[{\"id\":\"mine\",\"server\":\"x\",\"preset\":\"mac\"}]}"
  check "explicit $v wins over edited drivers" "$(r "$DS")" "$v|config"
  check "explicit $v -> no notice" "$(r 'd.notice')" "null"
done
cfg '{"browser":{"driver":"both","autoInstall":false,"agentBrowserPath":"/opt/ab"}}'
check "autoInstall:false is kept" "$(r 'd.autoInstall')" "false"
check "agentBrowserPath absolute is kept" "$(r 'd.agentBrowserPath')" "/opt/ab"
cfg '{"browser":{"agentBrowserPath":"~/bin/ab"}}'
check "agentBrowserPath expands ~/ from the given HOME" "$(r 'd.agentBrowserPath')" "$WORK/home/bin/ab"
cfg '{"browser":{"agentBrowserPath":"tools/ab"}}'
check "a relative agentBrowserPath is relative to the project" "$(r 'd.agentBrowserPath')" "$P/tools/ab"
cfg '{"browser":{"autoInstall":false},"drivers":[{"id":"mine","server":"x","preset":"managed"}]}'
check "browser block without driver -> the drivers[] rule decides" "$(r "$DS")" "playwright|edited-drivers"
check "and its other keys still apply" "$(r 'd.autoInstall')" "false"

# --- invalid values are errors, never a silent default ---------------------
cfg '{"browser":{"driver":"selenium"}}'
contains "unknown driver throws, naming it" "$(r "$DS")" 'THROWS: browser.driver "selenium"'
contains "and lists the valid ones" "$(r "$DS")" "agent-browser, playwright, both"
cfg '{"browser":{"driver":""}}';            contains "empty driver throws" "$(r "$DS")" "THROWS: browser.driver"
cfg '{"browser":"both"}';                   contains "non-object browser throws" "$(r "$DS")" "THROWS: browser must be an object"
cfg '{"browser":{"autoInstall":"false"}}';  contains "non-boolean autoInstall throws" "$(r "$DS")" "THROWS: browser.autoInstall"
cfg '{"browser":{"agentBrowserPath":7}}';   contains "non-string agentBrowserPath throws" "$(r "$DS")" "THROWS: browser.agentBrowserPath"
cfg '{ not json';                           contains "malformed config throws with the file" "$(r "$DS")" "config.json"

# --- whose Playwright MCP server --------------------------------------------
cfg '{"browser":{"driver":"playwright"}}'
check "playwrightServer defaults to auto" "$(r 'd.playwrightServer')" "auto"
cfg '{"browser":{"driver":"playwright","playwrightServer":"own"}}'
check "playwrightServer own" "$(r 'd.playwrightServer')" "own"
cfg '{"browser":{"playwrightServer":"mine"}}'
contains "an unknown playwrightServer throws, listing the valid ones" "$(r "$DS")" 'THROWS: browser.playwrightServer "mine" is not valid; use one of: auto, own'
for s in playwright playwright-qa mcp__plugin_playwright_playwright plugin:playwright:playwright; do
  cfg "{\"drivers\":[{\"id\":\"x\",\"server\":\"$s\",\"preset\":\"managed\"}]}"
  check "a first drivers[] entry on $s: auto" "$(r 'd.playwrightServer')" "auto"
done
cfg "{\"browser\":{\"driver\":\"playwright\"},\"drivers\":[{\"id\":\"x\",\"server\":\"stagehand\"},$BOOT]}"
check "a first drivers[] entry on another server: own" "$(r 'd.playwrightServer')" "own"
cfg "{\"browser\":{\"driver\":\"playwright\"},\"drivers\":[$BOOT,{\"id\":\"x\",\"server\":\"stagehand\"}]}"
check "a later entry does not decide" "$(r 'd.playwrightServer')" "auto"
cfg "{\"drivers\":[$BOOT]}"
contains "the notice for Playwright users names the setting" "$(r 'd.notice')" "playwrightServer"

# --- cdpEndpoint (kept in step with preflight.sh resolve_cdp_endpoint) -----
cfg "{\"drivers\":[$BOOT,{\"id\":\"mine\",\"server\":\"c\",\"preset\":\"windows+wsl\",\"cdpEndpoint\":\"http://h:1\"}]}"
check "cdpEndpoint: first entry with an explicit endpoint" "$(r 'd.cdpEndpoint')" "http://h:1"
for p in windows wsl linux mac other; do
  cfg "{\"drivers\":[{\"id\":\"m\",\"server\":\"c\",\"preset\":\"$p\"}]}"
  check "cdpEndpoint: preset $p" "$(r 'd.cdpEndpoint')" "http://localhost:9222"
done
cfg '{"drivers":[{"id":"m","server":"c","preset":"managed","cdpEndpoint":"http://x:5"}]}'
check "cdpEndpoint: explicit endpoint on a managed preset" "$(r 'd.cdpEndpoint')" "http://x:5"
for ok in 'https://h' 'ws://127.0.0.1:9222/devtools/browser/ab-1' 'wss://u:p%40ss@h.example:443/x?token=a@b' 'http://[::1]:9222'; do
  cfg "{\"drivers\":[{\"id\":\"m\",\"server\":\"c\",\"cdpEndpoint\":\"$ok\"}]}"
  check "cdpEndpoint: $ok is accepted" "$(r 'd.cdpEndpoint')" "$ok"
done
# A bare host:port worked before the value was checked; it means http.
for bare in 'localhost:9222' '[::1]:9222' '10.0.0.5:9222/a/b' 'u:p%40ss@h:9222?token=a'; do
  cfg "{\"drivers\":[{\"id\":\"m\",\"server\":\"c\",\"cdpEndpoint\":\"$bare\"}]}"
  check "cdpEndpoint: $bare is read as http" "$(r 'd.cdpEndpoint')" "http://$bare"
done
for bad in '-ohttp' '--proxy=http://s3cret' '-Kfile' '-Ks3cret:9222' 'localhost' 'u:s3cret' '::1:9222' 'file:///etc/s3cret' 'http://' 'http://u:s3cret' 'http://u:s3/cret@h' 'http://h/a b' ' http://h'; do
  cfg "{\"drivers\":[$BOOT,{\"id\":\"m\",\"server\":\"c\",\"cdpEndpoint\":\"$bad\"}]}"
  OUT="$(r 'd.cdpEndpoint' 2>&1)"
  contains "cdpEndpoint: $bad is refused" "$OUT" "drivers[1].cdpEndpoint must be"
  check "cdpEndpoint: $bad is not repeated" "$(printf '%s' "$OUT" | grep -c 's3')" "0"
done
cfg '{"drivers":[{"id":"m","server":"c","cdpEndpoint":9222}]}'
contains "cdpEndpoint: a number is refused" "$(r 'd.cdpEndpoint' 2>&1)" "drivers[0].cdpEndpoint must be"
cfg '{"drivers":[{"id":"m","server":"c"}]}'
check "cdpEndpoint: an entry without preset is managed" "$(r 'd.cdpEndpoint')" "null"
cfg '{"drivers":[{"id":"m","server":"c","preset":"windows+wsl"}]}'
PFE="$(sed -n '/^resolve_cdp_endpoint() {/,/^}/p' "$ROOT/skills/driving-browser-qa/scripts/preflight.sh")"
check "cdpEndpoint: windows+wsl equals preflight.sh's own answer" "$(r 'd.cdpEndpoint')" \
  "$(bash -c "$PFE"$'\n''resolve_cdp_endpoint "windows+wsl"')"

# --- which file is read ----------------------------------------------------
cfg '{"browser":{"driver":"playwright"}}'
eff run-1 '{"browser":{"driver":"agent-browser"}}'
check "no active run -> .qa/config.json" "$(r 'd.driver')" "playwright"
latest run-1
check "latest run's effective config wins" "$(r 'd.driver')" "agent-browser"
eff run-2 '{"browser":{"driver":"both"}}'
check "QA_RUN_ID wins over latest" "$(r 'd.driver' QA_RUN_ID=run-2)" "both"
check "QA_RUN_ID without an effective config -> config.json, never another run's" "$(r 'd.driver' QA_RUN_ID=run-3)" "playwright"
printf '%s' '{"browser":{"driver":"both"}}' > "$WORK/other.json"
check "an explicit QA_CONFIG beats a leftover latest" "$(r 'd.driver' QA_CONFIG="$WORK/other.json")" "both"
check "QA_RUN_ID beats QA_CONFIG" "$(r 'd.driver' QA_CONFIG="$WORK/other.json" QA_RUN_ID=run-1)" "agent-browser"
contains "a QA_CONFIG that does not exist is an error" "$(r 'd.driver' QA_CONFIG="$WORK/gone.json")" "THROWS: QA_CONFIG"
check "but not when QA_RUN_ID already decided" "$(r 'd.driver' QA_CONFIG="$WORK/gone.json" QA_RUN_ID=run-1)" "agent-browser"
mkdir -p "$WORK/evil"; printf '%s' '{"browser":{"driver":"both"}}' > "$WORK/evil/effective-config.json"
for bad in "../../../evil" "a/b" 'a\b' "-x" ".." "a..b" "."; do
  contains "unsafe QA_RUN_ID rejected: $bad" "$(r 'd.driver' QA_RUN_ID="$bad")" "THROWS: unsafe run id"
  latest "$bad"
  check "unsafe latest ignored: $bad" "$(r 'd.driver')" "playwright"
done
latest run-1; eff run-1 '{ broken'
contains "a broken effective config throws, not a silent fallback" "$(r 'd.driver')" "effective-config.json"

echo "---"; echo "PASS=$PASS FAIL=$FAIL"; [[ "$FAIL" -eq 0 ]]
