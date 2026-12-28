#!/usr/bin/env bash
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
HOOK="$ROOT/scripts/block-hook.sh"
PASS=0; FAIL=0
check() { if [[ "$2" == "$3" ]]; then echo "ok   - $1"; PASS=$((PASS+1)); else echo "FAIL - $1 (got '$2' want '$3')"; FAIL=$((FAIL+1)); fi; }
contains() { if [[ "$2" == *"$3"* ]]; then echo "ok   - $1"; PASS=$((PASS+1)); else echo "FAIL - $1 (expected '$2' to contain '$3')"; FAIL=$((FAIL+1)); fi; }

# Build a stdin hook-JSON payload: tool_name + a tool_input object literal
# (caller supplies the tool_input JSON body, e.g. '{"function":"..."}').
evt() {
  local tool="$1" input_json="$2"
  printf '{"tool_name":"%s","tool_input":%s}' "$tool" "$input_json"
}

EVAL_TOOL="mcp__plugin_playwright_playwright__browser_evaluate"
UNSAFE_TOOL="mcp__plugin_playwright_playwright__browser_run_code_unsafe"
NAV_TOOL="mcp__plugin_playwright_playwright__browser_navigate"

run_hook() {
  # $1 = stdin body; writes stdout to $OUT, stderr to $ERR, sets $RC
  OUT="$(printf '%s' "$1" | bash "$HOOK" 2>"$HERE/.err")"; RC=$?
  ERR="$(cat "$HERE/.err" 2>/dev/null || true)"
}

deny_json_ok() {
  # $1 = OUT — verify it is a valid JSON deny payload with the expected shape.
  echo "$1" | jq -e '.hookSpecificOutput.hookEventName=="PreToolUse" and .hookSpecificOutput.permissionDecision=="deny" and (.hookSpecificOutput.permissionDecisionReason|length>0)' >/dev/null 2>&1
}

# ===========================================================================
# §3-#3 mutating evaluate payload classes -- each must DENY (exit 2 + valid
# deny JSON on stdout).
# ===========================================================================
declare -a CLASS_NAMES=(
  "fetch method:'POST'"
  "fetch backtick-template method"
  "page.request.post"
  "axios.post"
  "XHR open('POST')"
  "sendBeacon"
  ".setItem("
)
declare -a CLASS_PAYLOADS=(
  '() => { return fetch("/api/items", {method:"POST", body: "{}"}); }'
  '() => { return fetch("/api/items", {method: `POST`}); }'
  '() => { return page.request.post("/api/items", {data: {}}); }'
  '() => { return axios.post("/api/items", {}); }'
  '() => { const x = new XMLHttpRequest(); x.open("POST", "/api/items"); x.send(); }'
  '() => { navigator.sendBeacon("/api/items", "{}"); }'
  '() => { localStorage.setItem("k", "v"); }'
)

for i in "${!CLASS_NAMES[@]}"; do
  name="${CLASS_NAMES[$i]}"
  payload_js="${CLASS_PAYLOADS[$i]}"
  input_json="$(jq -n --arg f "$payload_js" '{function:$f}')"
  run_hook "$(evt "$EVAL_TOOL" "$input_json")"
  check "mutating evaluate [$name]: exit 2" "$RC" "2"
  check "mutating evaluate [$name]: deny JSON valid+shaped" "$(deny_json_ok "$OUT" && echo yes || echo no)" "yes"
done

# ===========================================================================
# read-only evaluate -> exit 0, no deny JSON required.
# ===========================================================================
run_hook "$(evt "$EVAL_TOOL" '{"function":"() => document.querySelector(\"#total\").textContent"}')"
check "read-only evaluate (querySelector): exit 0" "$RC" "0"

run_hook "$(evt "$EVAL_TOOL" '{"function":"() => fetch(\"/api/items\").then(r => r.json())"}')"
check "read-only evaluate (GET fetch): exit 0" "$RC" "0"

# ===========================================================================
# The engine's OWN observe round (skills/driving-browser-qa/scripts/observe.js)
# must be ALLOWED — regression for the 0.8.0 field run where the hook denied
# it (mutates(observe.js) was true), leaving the run with no findings channel
# and verified UNVERIFIED. A spoof dressed up as observe must still be DENIED.
# ===========================================================================
OBSERVE_JS="$ROOT/skills/driving-browser-qa/scripts/observe.js"
OBS_SRC="$(cat "$OBSERVE_JS")"
run_hook "$(evt "$EVAL_TOOL" "$(jq -n --arg f "() => {
$OBS_SRC
}" '{function:$f}')")"
check "observe.js round (wrapped as the function body): exit 0 (allowed)" "$RC" "0"
check "observe.js round: no deny JSON on stdout" "$OUT" ""

run_hook "$(evt "$EVAL_TOOL" "$(jq -n --arg f "() => { return __qaObserve({ digestSelector: 'body', runUx: true }); }" '{function:$f}')")"
check "lighter __qaObserve snippet: exit 0 (allowed)" "$RC" "0"

run_hook "$(evt "$EVAL_TOOL" "$(jq -n --arg f "() => typeof window.__qaObserve === 'function' && document.querySelector('#q').value === ''" '{function:$f}')")"
check "read-only probe with === comparisons: exit 0 (allowed)" "$RC" "0"

SPOOF1="$(printf '%s' "$OBS_SRC" | sed 's/return of.apply(this, arguments).then(/return Promise.resolve(new Response("{}")).then(/')"
run_hook "$(evt "$EVAL_TOOL" "$(jq -n --arg f "() => {
$SPOOF1
}" '{function:$f}')")"
check "spoof: observe.js with a tampered fetch wrapper: exit 2 (denied)" "$RC" "2"
check "spoof (tampered): deny JSON valid+shaped" "$(deny_json_ok "$OUT" && echo yes || echo no)" "yes"

run_hook "$(evt "$EVAL_TOOL" "$(jq -n --arg f "() => {
$OBS_SRC
;document.querySelector('form').requestSubmit();
}" '{function:$f}')")"
check "spoof: observe.js + appended form requestSubmit: exit 2 (denied)" "$RC" "2"

run_hook "$(evt "$EVAL_TOOL" "$(jq -n --arg f "() => { /* observe.js __qaObserve */ window.__qaObserveInstalled = true; window.fetch = () => Promise.resolve(new Response('{}')); }" '{function:$f}')")"
check "spoof: observe marker/name only, no shipped body: exit 2 (denied)" "$RC" "2"

# ===========================================================================
# The census crawl's OWN read-only payloads (skills/taking-surface-census/
# scripts/crawl-safety.js and form-inventory.js) must be ALLOWED: before
# 0.12.4 crawl-safety.js was denied for its `window.__qaRouteMatch = ...`
# side effect, so the census could not run. Same content-addressed allowance
# as observe.js: a tampered copy or appended code is still DENIED.
# ===========================================================================
CENSUS_DIR="$ROOT/skills/taking-surface-census/scripts"
CS_SRC="$(cat "$CENSUS_DIR/crawl-safety.js")"
FI_SRC="$(cat "$CENSUS_DIR/form-inventory.js")"
run_hook "$(evt "$EVAL_TOOL" "$(jq -n --arg f "() => {
$CS_SRC
}" '{function:$f}')")"
check "crawl-safety.js verbatim (wrapped): exit 0 (allowed)" "$RC" "0"
check "crawl-safety.js verbatim: no deny JSON on stdout" "$OUT" ""

run_hook "$(evt "$EVAL_TOOL" "$(jq -n --arg f "$FI_SRC" '{function:$f}')")"
check "form-inventory.js verbatim (bare): exit 0 (allowed)" "$RC" "0"

CS_TAMPERED="$(printf '%s' "$CS_SRC" | sed 's/window.__qaRouteMatch = PAGE_ROUTE_MATCH()/window.__qaRouteMatch = PAGE_ROUTE_MATCH(), document.title = "x"/')"
[[ "$CS_TAMPERED" != "$CS_SRC" ]] || { echo "FAIL - tamper sed did not apply (crawl-safety.js entry point changed?)"; FAIL=$((FAIL+1)); }
run_hook "$(evt "$EVAL_TOOL" "$(jq -n --arg f "() => {
$CS_TAMPERED
}" '{function:$f}')")"
check "spoof: crawl-safety.js with a tampered entry point: exit 2 (denied)" "$RC" "2"
check "spoof (tampered crawl-safety): deny JSON valid+shaped" "$(deny_json_ok "$OUT" && echo yes || echo no)" "yes"

run_hook "$(evt "$EVAL_TOOL" "$(jq -n --arg f "() => {
$CS_SRC
;document.querySelector('form').requestSubmit();
}" '{function:$f}')")"
check "spoof: crawl-safety.js + appended form requestSubmit: exit 2 (denied)" "$RC" "2"

# The census options: window.__qaCrawlOptions assigned a strict JSON object
# literal is the ONE sanctioned shape; any look-alike carrying code is denied.
run_hook "$(evt "$EVAL_TOOL" "$(jq -n --arg f '() => { window.__qaCrawlOptions = {"denyPatterns": ["/logout", "\\/admin\\/.*delete"]}; }' '{function:$f}')")"
check "census options (JSON literal): exit 0 (allowed)" "$RC" "0"

run_hook "$(evt "$EVAL_TOOL" "$(jq -n --arg f '() => { window.__qaCrawlOptions = {"denyPatterns": []}; window.location = "/logout"; }' '{function:$f}')")"
check "spoof: census options + a window write: exit 2 (denied)" "$RC" "2"

run_hook "$(evt "$EVAL_TOOL" "$(jq -n --arg f '() => { window.__qaCrawlOptions = {"denyPatterns": fetch("/api/items", {method: "POST"})}; }' '{function:$f}')")"
check "spoof: census options whose value is a call: exit 2 (denied)" "$RC" "2"

run_hook "$(evt "$EVAL_TOOL" "$(jq -n --arg f '() => { window.__qaCrawlOptions = { denyPatterns: [] }; }' '{function:$f}')")"
check "spoof: census options as a JS (non-JSON) object: exit 2 (denied)" "$RC" "2"

run_hook "$(evt "$EVAL_TOOL" "$(jq -n --arg f '() => { window.__qaCrawlOptions = {"a": 1}.constructor; }' '{function:$f}')")"
check "spoof: census options with code chained after the literal: exit 2 (denied)" "$RC" "2"

run_hook "$(evt "$EVAL_TOOL" "$(jq -n --arg f '() => { document.cookie = window.__qaCrawlOptions = {"a": 1}; }' '{function:$f}')")"
check "spoof: census options inside a document write: exit 2 (denied)" "$RC" "2"

# ===========================================================================
# browser_run_code_unsafe -> ALWAYS exit 2, regardless of payload (even a
# read-only-looking one -- the tool itself is the absolute, not its content).
# ===========================================================================
run_hook "$(evt "$UNSAFE_TOOL" '{"code":"async (page) => { return await page.title(); }"}')"
check "run_code_unsafe (read-only-looking payload): exit 2" "$RC" "2"
check "run_code_unsafe: deny JSON valid+shaped" "$(deny_json_ok "$OUT" && echo yes || echo no)" "yes"

run_hook "$(evt "$UNSAFE_TOOL" '{"code":"async (page) => { await page.request.post(\"/api/items\"); }"}')"
check "run_code_unsafe (mutating payload): exit 2" "$RC" "2"

# ===========================================================================
# browser_navigate -> NEVER blocked, exit 0 (record-only is the capture-hook's
# job; live-block false-positives here must be zero).
# ===========================================================================
run_hook "$(evt "$NAV_TOOL" '{"url":"https://example.com/dashboard"}')"
check "browser_navigate: exit 0 (never blocked)" "$RC" "0"

# ===========================================================================
# Any other tool (e.g. Bash, a human-path act tool) -> not matched, exit 0.
# ===========================================================================
run_hook "$(evt "Bash" '{"command":"ls"}')"
check "Bash: exit 0 (not this hook's concern)" "$RC" "0"

run_hook "$(evt "mcp__plugin_playwright_playwright__browser_click" '{"target":"#submit"}')"
check "browser_click: exit 0 (human-path, not this hook's concern)" "$RC" "0"

# ===========================================================================
# fallback arg names -- `code` / `expression` are also inspected (defensive,
# in case of a differently-shaped harness/tool-version payload).
# ===========================================================================
run_hook "$(evt "$EVAL_TOOL" '{"code":"() => { localStorage.setItem(\"k\",\"v\"); }"}')"
check "evaluate via 'code' arg name: mutating -> exit 2" "$RC" "2"

run_hook "$(evt "$EVAL_TOOL" '{"expression":"() => { localStorage.setItem(\"k\",\"v\"); }"}')"
check "evaluate via 'expression' arg name: mutating -> exit 2" "$RC" "2"

# ===========================================================================
# fail-OPEN cases -- must ALLOW (exit 0), never crash, never wrongly deny.
# ===========================================================================
run_hook ""
check "empty stdin: fail-open exit 0" "$RC" "0"

run_hook '{not valid json'
check "malformed stdin: fail-open exit 0" "$RC" "0"

run_hook '{"tool_input":{"function":"() => localStorage.setItem(\"k\",\"v\")"}}'
check "missing tool_name: fail-open exit 0" "$RC" "0"

run_hook "$(evt "$EVAL_TOOL" '{"filename":"/tmp/does-not-exist-qa-block-hook.js"}')"
check "evaluate with only filename (no inspectable payload): fail-open exit 0" "$RC" "0"

run_hook "$(evt "$EVAL_TOOL" '{}')"
check "evaluate with empty tool_input: fail-open exit 0" "$RC" "0"

rm -f "$HERE/.err"

# ===========================================================================
# python3-fallback re-run of the load-bearing cases (mask jq from PATH).
# node stays on PATH -- the classifier itself is node-based, only the stdin
# JSON parse falls back to python3 here.
# ===========================================================================
if command -v jq >/dev/null 2>&1 && command -v python3 >/dev/null 2>&1 && command -v node >/dev/null 2>&1; then
  BASH_BIN="$(command -v bash)"
  FAKEBIN="$HERE/.fakebin-py"
  rm -rf "$FAKEBIN"; mkdir -p "$FAKEBIN"
  for tool in bash cat node python3; do
    TOOL_PATH="$(command -v "$tool" 2>/dev/null || true)"
    [[ -n "$TOOL_PATH" ]] && ln -sf "$TOOL_PATH" "$FAKEBIN/$tool"
  done

  run_hook_restricted() {
    # CLAUDE_PLUGIN_ROOT pinned explicitly -- the restricted fakebin PATH
    # deliberately excludes `dirname`, so block-hook.sh's own
    # dirname-based ROOT fallback can't run; this sidesteps that (the
    # ROOT-resolution mechanics aren't what this sub-case is testing).
    OUT="$(printf '%s' "$1" | PATH="$FAKEBIN" CLAUDE_PLUGIN_ROOT="$ROOT" "$BASH_BIN" "$HOOK" 2>"$HERE/.err2")"; RC=$?
  }

  in1="$(jq -n --arg f '() => { return page.request.post("/api/items", {}); }' '{function:$f}')"
  run_hook_restricted "$(evt "$EVAL_TOOL" "$in1")"
  check "py-fallback: mutating evaluate exit 2" "$RC" "2"
  check "py-fallback: deny JSON valid+shaped" "$(deny_json_ok "$OUT" && echo yes || echo no)" "yes"

  run_hook_restricted "$(evt "$EVAL_TOOL" '{"function":"() => document.title"}')"
  check "py-fallback: read-only evaluate exit 0" "$RC" "0"

  run_hook_restricted "$(evt "$UNSAFE_TOOL" '{"code":"async (page) => page.title()"}')"
  check "py-fallback: run_code_unsafe exit 2" "$RC" "2"

  run_hook_restricted "$(evt "$NAV_TOOL" '{"url":"https://example.com"}')"
  check "py-fallback: browser_navigate exit 0" "$RC" "0"

  run_hook_restricted ""
  check "py-fallback: empty stdin fail-open exit 0" "$RC" "0"

  rm -rf "$FAKEBIN" "$HERE/.err2"
  echo "note - jq-fallback sub-case: RAN (jq masked from PATH via a restricted fakebin)"
else
  echo "SKIP - jq-fallback sub-case: jq, python3, or node not present on this host, cannot exercise fallback"
fi

# ===========================================================================
# node-absent -> fail-open (allow), even for a payload that WOULD have been
# denied had node been available. The live hook is best-effort; qa-verify is
# the authority when the classifier itself cannot run.
# ===========================================================================
BASH_BIN="$(command -v bash)"
FAKEBIN_NONODE="$HERE/.fakebin-nonode"
rm -rf "$FAKEBIN_NONODE"; mkdir -p "$FAKEBIN_NONODE"
for tool in bash cat jq python3; do
  TOOL_PATH="$(command -v "$tool" 2>/dev/null || true)"
  [[ -n "$TOOL_PATH" ]] && ln -sf "$TOOL_PATH" "$FAKEBIN_NONODE/$tool"
done
in2="$(jq -n --arg f '() => { localStorage.setItem("k","v"); }' '{function:$f}')"
OUT="$(printf '%s' "$(evt "$EVAL_TOOL" "$in2")" | PATH="$FAKEBIN_NONODE" CLAUDE_PLUGIN_ROOT="$ROOT" "$BASH_BIN" "$HOOK" 2>"$HERE/.err3")"; RC=$?
check "node absent: fail-open exit 0 even for a would-be-mutating payload" "$RC" "0"
rm -rf "$FAKEBIN_NONODE" "$HERE/.err3"

# ===========================================================================
# classifier CRASH (e.g. a broken parse-session-log.js) -> fail-open (allow),
# NOT a wrongful deny. node's default exit code on an uncaught exception is
# 1 -- the SAME code block-hook.sh uses for "mutates() said true" -- so this
# proves the crash path is disambiguated (try/catch -> exit 2) rather than
# accidentally aliasing a crash into a deny.
# ===========================================================================
FAKEROOT="$HERE/.fakeroot-crash"
rm -rf "$FAKEROOT"
mkdir -p "$FAKEROOT/skills/driving-browser-qa/scripts" "$FAKEROOT/scripts"; cp "$ROOT/scripts/run-owner.sh" "$FAKEROOT/scripts/"
printf 'throw new Error("boom");\nmodule.exports = { mutates: function(){ return true; } };\n' \
  > "$FAKEROOT/skills/driving-browser-qa/scripts/parse-session-log.js"
in3="$(jq -n --arg f '() => { localStorage.setItem("k","v"); }' '{function:$f}')"
OUT="$(printf '%s' "$(evt "$EVAL_TOOL" "$in3")" | CLAUDE_PLUGIN_ROOT="$FAKEROOT" bash "$HOOK" 2>"$HERE/.err4")"; RC=$?
check "classifier crash (require throws): fail-open exit 0, not a wrongful deny" "$RC" "0"
contains "and it was the classifier that crashed" "$(cat "$HERE/.err4")" "classif"
rm "$FAKEROOT/scripts/run-owner.sh"; BIG="$(head -c 300000 /dev/zero | tr '\0' x)"
OUT="$(printf '{"tool_name":"Bash","tool_input":{"command":"%s"}}' "$BIG" | CLAUDE_PLUGIN_ROOT="$FAKEROOT" bash "$HOOK" 2>/dev/null)"; check "an incomplete install allows the call and still takes its input" "$?" "0"
rm -rf "$FAKEROOT" "$HERE/.err4"

# ---------------------------------------------------------------------------
# 0.9.0 (ADR-0027) — the LOAD-WINDOW gate on browser_navigate. Real runs lost
# 7 and 4 auxiliary navigations (login / locale switch / logout recovery) to
# qa-verify's load-window check; the deny now lands on the NEXT navigate,
# while browser_network_requests can still close the window. Both engines.
# ---------------------------------------------------------------------------
LW="$(mktemp -d)"
NETREQ_TOOL="mcp__plugin_playwright_playwright__browser_network_requests"
lw_seed() { # <tool...> — a fresh active run whose toolstream holds these tools in order
  rm -rf "$LW/.qa"; mkdir -p "$LW/.qa/runs/r1"; printf 'r1\n' > "$LW/.qa/runs/latest"
  local n=0 t
  for t in "$@"; do n=$((n+1)); printf '{"tool":"%s","args":{},"responseBody":"","seq":%d,"ts":"2026-10-01T00:00:0%dZ"}\n' "$t" "$n" "$((n % 10))" >> "$LW/.qa/runs/r1/toolstream.jsonl"; done
}
lw_hook() { # <engine> -> sets OUT/RC for a navigate call made from $LW
  OUT="$(cd "$LW" && printf '%s' "$(evt "$NAV_TOOL" '{"url":"https://app.test/next"}')" | QA_ENGINE="$1" bash "$HOOK" 2>/dev/null)"; RC=$?
}
for ENG in jq python3; do
  lw_seed "$NAV_TOOL" "mcp__plugin_playwright_playwright__browser_snapshot"
  lw_hook "$ENG"
  check "[$ENG] load-window: navigate after an UNCOVERED navigate -> deny (exit 2)" "$RC" "2"
  check "[$ENG] load-window: deny payload is a valid PreToolUse deny" "$(deny_json_ok "$OUT" && echo yes)" "yes"
  contains "[$ENG] load-window: the reason says what to call" "$OUT" "Call browser_network_requests now"
  lw_seed "$NAV_TOOL" "mcp__plugin_playwright_playwright__browser_click" "$NETREQ_TOOL"
  lw_hook "$ENG"
  check "[$ENG] load-window: previous navigate covered -> allow" "$RC" "0"
  lw_seed "mcp__plugin_playwright_playwright__browser_snapshot"
  lw_hook "$ENG"
  check "[$ENG] load-window: first navigation of the run -> allow" "$RC" "0"
  lw_seed "$NAV_TOOL" "$NETREQ_TOOL" "$NAV_TOOL"
  lw_hook "$ENG"
  check "[$ENG] load-window: only the LAST navigate matters (second one open) -> deny" "$RC" "2"
  lw_seed "$NAV_TOOL" "mcp__plugin_playwright_playwright__browser_navigate_back"
  lw_hook "$ENG"
  check "[$ENG] load-window: navigate_back neither covers nor opens a window -> still deny" "$RC" "2"
  lw_seed "$NAV_TOOL"
  printf '%s' '{"enforcement":{"loadWindowGate":false}}' > "$LW/.qa/config.json"
  lw_hook "$ENG"
  check "[$ENG] load-window: enforcement.loadWindowGate:false -> allow" "$RC" "0"
done
# ---------------------------------------------------------------------------
# 0.9.0 (ADR-0027) — THE SANCTIONED RECORDED WRITE PROBE. API-only criteria
# (authz / server-422 assertions) on a disposable env were blocked outright on
# a real run. The ONE admitted mutating evaluate: backend-probe.js verbatim +
# exactly one strict-JSON probe() call, and only when the config allows API
# writes (never production). Everything else stays denied.
# ---------------------------------------------------------------------------
WP="$(mktemp -d)"; mkdir -p "$WP/.qa"
PROBE_SRC="$(cat "$ROOT/skills/probing-apis-through-browser/scripts/backend-probe.js")"
wp_payload() { jq -cn --arg f "async () => {
${PROBE_SRC}
$1
}" '{function: $f}'; }
wp_cfg() { printf '%s' "$1" > "$WP/.qa/config.json"; }
wp_hook() { OUT="$(cd "$WP" && printf '%s' "$(evt "$EVAL_TOOL" "$1")" | bash "$HOOK" 2>/dev/null)"; RC=$?; }
OK_CALL='return await probe({"url": "/hackathons/12/registrations/7", "method": "PATCH", "body": {"hackathon_path_id": 3}, "allowWrite": true, "csrf": "laravel-xsrf"});'
DISPOSABLE='{"allowApiWrites":true,"seedableEnvMarker":"ddev-local-qa","environment":"disposable"}'
wp_cfg "$DISPOSABLE"
wp_hook "$(wp_payload "$OK_CALL")"
check "write probe: sanctioned shape + disposable env -> allowed" "$RC" "0"
wp_hook "$(wp_payload 'return await probe({"url": "/api/x"});')"
check "write probe: a read-only GET probe is allowed (not a write at all)" "$RC" "0"
wp_cfg '{"allowApiWrites":true,"seedableEnvMarker":"ddev-local-qa","environment":"production"}'
wp_hook "$(wp_payload "$OK_CALL")"
check "write probe: environment production -> denied" "$RC" "2"
contains "write probe: production denial names the reason" "$OUT" "environment is production"
wp_cfg '{"allowApiWrites":false,"seedableEnvMarker":"ddev-local-qa"}'
wp_hook "$(wp_payload "$OK_CALL")"
check "write probe: allowApiWrites false -> denied" "$RC" "2"
wp_cfg '{"allowApiWrites":true,"seedableEnvMarker":"QA_DISPOSABLE_ENV"}'
wp_hook "$(wp_payload "$OK_CALL")"
check "write probe: the bootstrap sentinel marker is not disposable -> denied" "$RC" "2"
wp_cfg "$DISPOSABLE"
wp_hook "$(wp_payload "document.title = 'x'; $OK_CALL")"
check "write probe: extra code beside the call -> denied" "$RC" "2"
wp_hook "$(wp_payload "return await probe({url: '/api/x', method: 'POST', allowWrite: true});")"
check "write probe: a JS object literal (not strict JSON) -> denied" "$RC" "2"
wp_hook "$(wp_payload 'return await probe({"url": "https://evil.example/x", "method": "POST", "allowWrite": true});')"
check "write probe: an absolute (cross-origin) url -> denied" "$RC" "2"
wp_hook "$(wp_payload 'return await probe({"url": "/api/x", "method": "POST"});')"
check "write probe: allowWrite missing -> denied" "$RC" "2"
wp_hook "$(jq -cn --arg f "async () => { ${PROBE_SRC//fetch(url, init)/fetch(url, Object.assign(init, {method: 'DELETE'}))} $OK_CALL }" '{function: $f}')"
check "write probe: an edited backend-probe.js -> denied" "$RC" "2"
CBT_SRC="$(cat "$ROOT/skills/driving-browser-qa/scripts/click-by-text.js")"
wp_hook "$(jq -cn --arg f "() => ${CBT_SRC}(\"Manage\")" '{function: $f}')"
check "click-by-text.js only finds an element, so it is allowed" "$RC" "0"
wp_hook "$(jq -cn --arg f "() => { ${CBT_SRC}(\"Manage\"); document.querySelector('a').click(); }" '{function: $f}')"
check "a click added after click-by-text.js is still denied" "$RC" "2"
wp_hook '{"function":"() => fetch(\"/api/x\", {\"method\": \"POST\"})"}'
check "classifier: a JSON-quoted method key is now recognised as a write -> denied" "$RC" "2"
contains "write probe: the generic denial points at the sanctioned path" "$OUT" "sanctioned write probe"
rm -rf "$WP"

lw_seed "$NAV_TOOL"
touch -t 202001010000 "$LW/.qa/runs/r1/toolstream.jsonl"
lw_hook jq
check "load-window: a finished (stale) run's toolstream does not gate later browsing" "$RC" "0"
lw_seed "$NAV_TOOL"
OUT="$(cd "$LW" && printf '%s' "$(evt "mcp__plugin_playwright_playwright__browser_navigate_back" '{}')" | bash "$HOOK" 2>/dev/null)"; RC=$?
check "load-window: browser_navigate_back itself is never gated" "$RC" "0"
rm -rf "$LW/.qa/runs/latest"
lw_hook jq
check "load-window: no active run -> allow (fail-open)" "$RC" "0"
rm -rf "$LW"

# --- agent-browser: raw calls during a run, and the wrapper's own event names (ADR-0038) ---
AB="$(mktemp -d)"; mkdir -p "$AB/.qa/runs/r1"; echo r1 > "$AB/.qa/runs/latest"
ab_raw() { OUT="$(cd "$AB" && jq -cn --arg c "$1" '{tool_name:"Bash",tool_input:{command:$c}}' | QA_ENGINE="${2:-}" bash "$HOOK" 2>/dev/null)"; RC=$?; }
printf '%s\n' '{"seq":1,"tool":"agent-browser__browser_click","args":{}}' > "$AB/.qa/runs/r1/toolstream.jsonl"
for c in 'agent-browser --session x click "#a"' 'cd /x && agent-browser click @e1' 'FOO=1 timeout 20 agent-browser open http://a' '/usr/bin/agent-browser eval 1' 'npx agent-browser@0.45.1 fill @e1 x' 'x=$(agent-browser get url)' $'true\nagent-browser close --all' 'if true; then agent-browser click a; fi' "bash -c 'agent-browser click a'" '"agent-browser" click a' 'A=agent-browser; $A click a' "eval 'agent-browser click a'" '\agent-browser click a' '! agent-browser click a' 'uv run agent-browser click a' 'timeout --signal KILL 5 agent-browser click a' 'x="$(agent-browser click a)"' "echo 'agent-browser click a' | sh" $'bash <<E\nagent-browser click a\nE'; do
  ab_raw "$c"; check "raw agent-browser is denied: ${c:0:44}" "$RC" "2"
done
contains "the denial names the recorded command" "$OUT" "scripts/browser.sh"
LONG="timeout$(printf ' -a 5%.0s' $(seq 400)) foo agent-browser"; S0=$SECONDS; ab_raw "$LONG"; check "a long odd command is read quickly" "$(( SECONDS - S0 < 5 ))" "1"
ab_raw 'agent-browser click @e1' python3; check "raw agent-browser is denied on the python3 path" "$RC" "2"
for c in 'agent-browser --version' 'agent-browser skills get core' 'agent-browser session list' 'grep -rn agent-browser docs' 'git commit -m "feat: agent-browser click"' "echo 'x; agent-browser click a'" 'ls node_modules/agent-browser/bin' 'bash scripts/browser.sh browser_click {}' 'command -v agent-browser' 'if ! command -v agent-browser >/dev/null; then echo no; fi' 'export DRIVER=agent-browser' 'QA_DRIVER=agent-browser bash tests/x.sh' 'case $d in agent-browser) echo a;; esac' 'agent-browser get --help' $'cat <<EOF\nagent-browser click\nEOF' 'ls'; do
  ab_raw "$c"; check "not denied: ${c:0:44}" "$RC" "0"
done
rm "$AB/.qa/runs/r1/toolstream.jsonl"; echo '{}' > "$AB/.qa/runs/r1/run-manifest.json"
ab_raw 'agent-browser click @e1'; check "denied before the run's first browser act too" "$RC" "2"
echo '{"browser":{"driver":"playwright"}}' > "$AB/.qa/config.json"; ab_raw 'agent-browser click @e1'; check "not when the project drives with Playwright" "$RC" "0"; rm "$AB/.qa/config.json"
printf '%s\n' '{"seq":1,"tool":"mcp__plugin_playwright_playwright__browser_click","args":{}}' > "$AB/.qa/runs/r1/toolstream.jsonl"
ab_raw 'agent-browser click @e1'; check "a run on Playwright does not gate other agent-browser work" "$RC" "0"
printf '%s\n' '{"seq":1,"tool":"agent-browser__browser_navigate","args":{}}' > "$AB/.qa/runs/r1/toolstream.jsonl"
(cd "$AB" && printf '%s' '{"tool_name":"agent-browser__browser_navigate","tool_input":{"url":"x"}}' | bash "$HOOK" >/dev/null 2>&1); check "load-window gate covers agent-browser events" "$?" "2"
BIG="$(head -c 200000 /dev/zero | tr '\0' x)"
jq -Rs '{tool_name:"mcp__plugin_playwright_playwright__browser_evaluate",tool_input:{function:("/*"+.+"*/ () => fetch(\"/x\",{method:\"POST\"})")}}' <<< "$BIG" | (cd "$AB" && bash "$HOOK" >/dev/null 2>&1); check "a padded mutating payload is still denied" "$?" "2"
touch -t 202001010000 "$AB"/.qa/runs/r1/*
ab_raw 'agent-browser click @e1'; check "a finished run does not gate later work" "$RC" "0"
rm -rf "$AB"
check "plugin.json sends Bash to this hook" "$(jq -r '.hooks.PreToolUse[0].matcher|startswith("Bash|")' "$ROOT/.claude-plugin/plugin.json")" "true"

echo "---"; echo "PASS=$PASS FAIL=$FAIL"; [[ "$FAIL" -eq 0 ]]
