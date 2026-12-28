#!/usr/bin/env bash
# tests/browser-driver/run.sh — scripts/browser.sh against a fake agent-browser whose replies copy
# the real 0.45.1 shapes: argument translation, refusals, gates, evidence, secrets, sessions, the
# independent step log. No browser and no network.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"; ROOT="$(cd "$HERE/../.." && pwd)"
B="$ROOT/scripts/browser.sh"
# The parts do not depend on each other, so they run side by side.
if [[ $# -eq 0 ]]; then
  OUTS="$(mktemp -d)"; trap 'rm -rf "$OUTS"' EXIT; rc=0; pids=""
  for part in 1 2 3 4; do bash "$HERE/run.sh" "$part" > "$OUTS/$part" 2>&1 & pids="$pids $!"; done
  for pid in $pids; do wait "$pid" || rc=1; done
  cat "$OUTS"/[1-4]; exit "$rc"
fi
PART="$1"
. "$HERE/lib.sh"

if [[ "$PART" == 1 ]]; then
# --- navigate: launch flags, session name, event ---------------------------
fresh
OUT="$(b browser_navigate '{"url":"http://app.test/x"}')"; check "navigate exits 0" "$?" 0
contains "navigate prints the page url" "$OUT" "http://app.test/x"
NAME="$(calls 'select(.cmd=="open").glob["--session"]' | tail -1)"
contains "session is named from the run id" "$NAME" "qa-r1-"
check "every command names a session" "$(calls 'select(.glob["--session"]==null)|.cmd')" ""
check "launch turns the step log on" "$(calls 'select(.cmd=="open").glob["--capture"]')" "flow"
check "launch keeps dialogs for the agent" "$(calls 'select(.cmd=="open").glob["--no-auto-dialog"]')" "true"
check "event has a canonical name" "$(TS | head -1 | jq -r .tool)" "agent-browser__browser_navigate"
check "event keeps the url" "$(TS | head -1 | jq -r .args.url)" "http://app.test/x"
check "own idle timeout, not the launcher's" "$(calls 'select(.cmd=="open").idle' | head -1)" "7200000"
AGENT_BROWSER_OBSERVE=1 b browser_snapshot '{"target":"#f"}' >/dev/null
AGENT_BROWSER_CDP=9222 AGENT_BROWSER_CONFIG=/x/mine.json b browser_snapshot '{"target":"#f"}' >/dev/null
check "a personal connection setting is not passed on" "$(calls 'select(.cdp!=null).cmd')" ""
check "a personal config file is replaced by an empty one" "$(calls .config | sort -u)" "{}"
check "AGENT_BROWSER_OBSERVE is not passed on" "$(calls 'select(.observe!=null).cmd')" ""

# --- load window: every navigation records its own read ------------------------
fresh; b browser_navigate '{"url":"http://app.test/1"}' >/dev/null
check "a navigation and its load window are one pair" "$(tools)" "navigate network_requests "
b browser_navigate '{"url":"http://app.test/2"}' >/dev/null; check "so the next navigation is allowed" "$?" 0
( cd "$WORK/p" && printf '%s' '{"tool_name":"mcp__pw__browser_navigate","tool_input":{"url":"x"},"tool_response":"ok"}' | bash "$ROOT/scripts/capture-hook.sh" >/dev/null 2>&1 )
OUT="$(b browser_navigate '{"url":"http://app.test/3"}')"; check "the live gate still refuses an unread navigation (2)" "$?" 2
contains "the refusal says why" "$OUT" "load-window gate"
fresh; b browser_navigate '{"url":"http://app.test/1"}' >/dev/null
echo '[{"method":"GET","url":"http://app.test/1","status":500,"resourceType":"Document","requestId":"A"},{"method":"GET","url":"http://app.test/a.png","status":200,"resourceType":"Image","requestId":"B"},{"method":"POST","url":"http://app.test/api","status":422,"resourceType":"Fetch","requestId":"C"},{"method":"GET","url":"http://app.test/gone","error":"net::ERR_FAILED","resourceType":"Fetch","requestId":"D"}]' > "$FAKE_AB_DIR/requests.json"
OUT="$(b browser_network_requests '{}')"
contains "network list line format" "$OUT" "[GET] http://app.test/1 => [500]"
not_contains "successful static files are left out" "$OUT" "a.png"
contains "a failed request is shown" "$OUT" "[FAILED] net::ERR_FAILED"
check "findings are extracted into observed" "$(last '.observed.network|map(.status)|sort|join(",")')" "422,500"
N="$(TS | wc -l)"; b browser_navigate '{"url":"http://app.test/2"}' >/dev/null; check "nothing late to record, so just the pair" "$(TS | wc -l)" "$((N+2))"
jq '. + [{"method":"GET","url":"http://app.test/late","status":503,"resourceType":"Fetch","requestId":"E"}]' "$FAKE_AB_DIR/requests.json" > "$WORK/t" && mv "$WORK/t" "$FAKE_AB_DIR/requests.json"
b browser_navigate '{"url":"http://app.test/2b"}' >/dev/null
check "a failure after loading is recorded before the page is left" "$(TS | jq -r 'select(.observed.network[0].url=="http://app.test/late").observed.network[0].status')" "503"
OUT="$(b browser_network_requests '{}')"; not_contains "rows from before the last navigate are not repeated" "$OUT" "[500]"
contains "static:true lists all" "$(echo '[]' > /dev/null; b browser_network_requests '{"static":true,"all":true}')" "a.png"

# --- request detail, secrets in headers --------------------------------------
echo '{"method":"POST","url":"http://app.test/api","status":422,"headers":{"Authorization":"Bearer abc123","Cookie":"sid=zzz","X-Ok":"1"},"responseHeaders":{"Set-Cookie":"sid=yyy","content-type":"application/json"},"postData":"{\"n\":1}","responseBody":"{\"error\":\"bad\"}"}' > "$FAKE_AB_DIR/request-detail.json"
OUT="$(b browser_network_requests '{"all":true}' >/dev/null; b browser_network_request '{"index":3}')"
contains "request detail has the response body" "$OUT" 'bad'
not_contains "Authorization is removed" "$OUT$(TS)" "abc123"
not_contains "Cookie is removed" "$OUT$(TS)" "sid=zzz"
not_contains "Set-Cookie is removed" "$OUT$(TS)" "sid=yyy"
contains "other headers stay" "$OUT" "X-Ok"
check "the request id comes from the list index" "$(calls 'select(.cmd=="network" and .rest[0]=="request").rest[1]' | tail -1)" "C"

# --- acts --------------------------------------------------------------------
fresh; b browser_navigate '{"url":"http://app.test/1"}' >/dev/null
b browser_click '{"target":"e5","element":"Save button"}' >/dev/null
check "bare ref becomes @ref" "$(calls 'select(.cmd=="click").rest|join(" ")')" "@e5"
check "click event keeps the element name" "$(last .args.element)" "Save button"
b browser_click '{"ref":"@e6","doubleClick":true}' >/dev/null; check "double click" "$(calls 'select(.cmd=="dblclick").rest|join(" ")')" "@e6"
b browser_type '{"target":"#n","text":"--json"}' >/dev/null
check "typed text that looks like a flag stays literal" "$(calls 'select(.cmd=="fill").rest|join("|")')" "#n|--|--json"
b browser_type '{"target":"#n","text":"a","slowly":true,"submit":true}' >/dev/null
check "slowly uses key typing" "$(calls 'select(.cmd=="type").rest|join("|")')" "#n|--|a"
check "submit presses Enter" "$(calls 'select(.cmd=="press").rest|join("|")')" "Enter"
b browser_fill_form '{"fields":[{"name":"Name","type":"textbox","target":"#n","value":"Z"},{"name":"Agree","type":"checkbox","target":"#c","value":"true"},{"name":"No","type":"checkbox","target":"#d","value":"false"},{"name":"Kind","type":"combobox","target":"#s","value":"Bee"}]}' >/dev/null
check "fill_form checks" "$(calls 'select(.cmd=="check").rest[0]')" "#c"
check "fill_form unchecks" "$(calls 'select(.cmd=="uncheck").rest[0]')" "#d"
check "fill_form selects" "$(calls 'select(.cmd=="select").rest|join("|")')" "--|#s|Bee"
b browser_drag '{"startTarget":"#a","endTarget":"#b"}' >/dev/null; check "drag" "$(calls 'select(.cmd=="drag").rest|join(" ")')" "#a #b"
b browser_file_upload '{"target":"#up","paths":["/x/y.txt"]}' >/dev/null; check "upload" "$(calls 'select(.cmd=="upload").rest|join("|")')" "--|#up|/x/y.txt"
b browser_resize '{"width":390,"height":844}' >/dev/null; check "resize" "$(calls 'select(.cmd=="set").rest|join(" ")')" "viewport 390 844"
b browser_emulate_media '{"colorScheme":"dark"}' >/dev/null; check "media" "$(calls 'select(.cmd=="set").rest|join(" ")' | tail -1)" "media dark"
b browser_wait_for '{"textGone":"Loading \"x\""}' >/dev/null; contains "textGone waits on a condition" "$(calls 'select(.cmd=="wait").rest|join(" ")')" '!document.body.innerText.includes("Loading \"x\"")'
b browser_wait_for '{"time":2}' >/dev/null; check "time is in seconds" "$(calls 'select(.cmd=="wait").rest|join(" ")' | tail -1)" "2000"
touch "$FAKE_AB_DIR/dialog"; OUT="$(b browser_click '{"target":"#del"}')"; contains "an open dialog is reported with its text" "$OUT" "Delete it?"
b browser_snapshot '{}' >/dev/null; check "nothing else runs while a dialog is open" "$?" 1
b browser_handle_dialog '{"accept":false}' >/dev/null; b browser_snapshot '{}' >/dev/null; check "and work goes on once it is answered" "$?" 0
check "dialog accept:false dismisses" "$(calls 'select(.cmd=="dialog" and .rest[0]!="status").rest[0]')" "dismiss"
OUT="$(b browser_tabs '{"action":"list"}')"; contains "tabs are listed by index" "$OUT" "1: (current)"
b browser_tabs '{"action":"select","index":0}' >/dev/null; check "tab index maps to the tab id" "$(calls 'select(.cmd=="tab" and .rest[0]!="list").rest[0]' | tail -1)" "t1"
echo '{"click":"Element is disabled"}' > "$FAKE_AB_DIR/fail.json"; N="$(TS | wc -l)"
OUT="$(b browser_click '{"target":"#x"}')"; check "a failed act exits 1" "$?" 1; contains "the driver's error is shown" "$OUT" "Element is disabled"
check "a failed act is not recorded as done" "$(TS | wc -l)" "$N"

elif [[ "$PART" == 2 ]]; then
# --- refusals ----------------------------------------------------------------
fresh; b browser_navigate '{"url":"http://app.test/1"}' >/dev/null; rm -f "$FAKE_AB_DIR/calls.ndjson"
for x in 'browser_run_code_unsafe {}' 'browser_route {}' 'close {"all":true}' 'install' 'upgrade' 'doctor --fix' 'batch []' 'snapshot -i'; do
  # shellcheck disable=SC2086
  OUT="$(b $x)"; check "refused: $x" "$?" 2
done
OUT="$(b browser_snapshot '{"interactive":true}')"; check "interactive snapshots are refused" "$?" 2; contains "and say what they hide" "$OUT" "validation errors"
OUT="$(b browser_snapshot '{"observe":true}')"; check "observe is refused" "$?" 2
OUT="$(b browser_click '{"target":"--all"}')"; check "a target that is a flag is refused" "$?" 2
OUT="$(b browser_click 'nope')"; check "bad JSON is refused" "$?" 2
check "nothing refused reached the driver" "$([[ -e "$FAKE_AB_DIR/calls.ndjson" ]] && calls 'select(.cmd!="session").cmd')" ""

# --- evaluate ----------------------------------------------------------------
fresh; b browser_navigate '{"url":"http://app.test/1"}' >/dev/null
OUT="$(b browser_evaluate '{"function":"() => localStorage.setItem(\"a\",\"b\")"}')"; check "a mutating evaluate is refused" "$?" 2
check "and never reached the browser" "$(calls 'select(.cmd=="eval").cmd')" ""
OBS="$(jq -Rs '{function: ("() => {\n" + . + "\n}")}' "$ROOT/skills/driving-browser-qa/scripts/observe.js")"
echo '{"result":{"round":1,"console":[{"level":"error","text":"boom"}],"network":[{"method":"GET","url":"http://app.test/api","status":503}],"domDigest":{}}}' > "$FAKE_AB_DIR/eval.json"
OUT="$(bin "$OBS" browser_evaluate -)"; check "observe.js on stdin is allowed" "$?" 0
check "observe findings are captured: network" "$(last '.observed.network[0].status')" "503"
check "observe findings are captured: console" "$(last '.observed.console[0].text')" "boom"
contains "the payload is recorded for the gates" "$(last .args.function)" "installObserve"
bin "$(jq -Rs '{function: .}' "$ROOT/skills/driving-browser-qa/scripts/observe.js")" browser_evaluate - >/dev/null; check "the bare file (a function body) also runs" "$?" 0
b browser_evaluate '{"function":"document.title"}' >/dev/null; check "a bare expression runs" "$?" 0
b browser_evaluate '{"function":"(el) => el.textContent","target":"#dst"}' >/dev/null; contains "an element argument resolves by selector" "$(calls 'select(.cmd=="eval").stdin' )" 'document.querySelector("#dst")'
SYN=0; while IFS= read -r l; do jq -r .stdin <<< "$l" | node -e 'new (require("vm").Script)(require("fs").readFileSync(0,"utf8"))' || SYN=1; done < <(jq -c 'select(.cmd=="eval")' "$FAKE_AB_DIR/calls.ndjson"); check "every generated script parses" "$SYN" 0

fresh; b browser_navigate '{"url":"http://app.test/1"}' >/dev/null
b browser_evaluate "{\"filename\":\"$ROOT/skills/detecting-visual-ux/scripts/ux-detectors.js\"}" >/dev/null; check "a shipped detector is read from its file and allowed" "$?" 0
contains "its last statement is the result" "$(calls 'select(.cmd=="eval").stdin')" '"use strict";'
b browser_evaluate "{\"filename\":\"$ROOT/skills/detecting-interaction-ux/scripts/overlay-stack.js\",\"then\":\"window.__overlayStack.extractOverlayStack()\"}" >/dev/null; check "a call after the file is allowed" "$?" 0
b browser_evaluate "{\"filename\":\"$ROOT/skills/detecting-interaction-ux/scripts/overlay-stack.js\",\"then\":\"localStorage.setItem('a','b')\"}" >/dev/null; check "a write after the file is refused" "$?" 2
b browser_evaluate '{"filename":"/nope.js"}' >/dev/null; check "a missing file is an error" "$?" 2

WP="$(jq -cn --arg f "$ROOT/skills/probing-apis-through-browser/scripts/backend-probe.js" '{filename:$f,then:"return await probe({\"url\":\"/api/x\",\"method\":\"POST\",\"allowWrite\":true});"}')"
b browser_evaluate "$WP" >/dev/null; check "a write probe is refused where writes are not allowed" "$?" 2
fresh '{"baseUrl":"http://app.test","environment":"local","allowApiWrites":true,"seedableEnvMarker":"E2E_DB","browser":{"driver":"both"}}'; b browser_navigate '{"url":"http://app.test/1"}' >/dev/null
b browser_evaluate "$WP" >/dev/null; check "the sanctioned write probe is admitted on a disposable environment" "$?" 0
b browser_evaluate '{"function":"() => fetch(\"/x\",{method:\"POST\"})"}' >/dev/null; check "any other write is still refused there" "$?" 2

# --- typed secrets -----------------------------------------------------------
fresh; b browser_navigate '{"url":"http://app.test/1"}' >/dev/null
echo '{"@e18":{"type":"password"},"#otp":{"autocomplete":"one-time-code"}}' > "$FAKE_AB_DIR/attrs.json"
OUT="$(b browser_type '{"target":"@e18","element":"second box","text":"hunter2pw"}')"
not_contains "a password typed by ref is not recorded" "$(TS)$OUT" "hunter2pw"
check "the act is still recorded" "$(last .tool)" "agent-browser__browser_type"
QA_PW=envs3cret b browser_type '{"target":"@e18","textEnv":"QA_PW"}' >/dev/null
contains "a value can come from an environment variable" "$(calls 'select(.cmd=="batch").stdin')" "envs3cret"
not_contains "and is not recorded" "$(TS)" "envs3cret"
not_contains "a secret never sits in the driver's argument list" "$(calls '.argv|join(" ")')" "envs3cret"
b browser_fill_form '{"fields":[{"name":"code","type":"textbox","target":"#otp","value":"998877"},{"name":"Name","type":"textbox","target":"#n","value":"Acme"}]}' >/dev/null
not_contains "a one-time code in a form is not recorded" "$(TS)" "998877"
contains "ordinary values are recorded" "$(TS)" "Acme"
b browser_type '{"target":"@e18","textEnv":"QA_NOT_SET"}' >/dev/null; check "an unset variable is an error, not an empty password" "$?" 2

# --- screenshot --------------------------------------------------------------
OUT="$(b browser_take_screenshot '{"filename":".qa/runs/r1/evidence/C1/after.png","fullPage":true}')"; check "screenshot exits 0" "$?" 0
contains "full page flag" "$(calls 'select(.cmd=="screenshot").rest|join(" ")')" "--full"
check "the hook hashes the file" "$(last '.screenshot.sha256|length')" "64"
check "the hash is the file's" "$(last .screenshot.sha256)" "$(sha256sum "$WORK/p/.qa/runs/r1/evidence/C1/after.png" | cut -d' ' -f1)"

elif [[ "$PART" == 3 ]]; then
# --- sessions ----------------------------------------------------------------
fresh; echo '{}' > "$WORK/p/admin.json"
b open-session --state admin.json >/dev/null; b browser_navigate '{"url":"http://app.test/1"}' >/dev/null
contains "storageState is loaded at launch" "$(calls 'select(.cmd=="open").glob["--state"]')" "admin.json"
A="$(calls '.glob["--session"]' | tail -1)"
b open-session --state missing.json >/dev/null; check "a missing storageState is an error" "$?" 2
echo '{}' > "$WORK/p/user.json"; b open-session --state user.json >/dev/null
check "a persona switch closes only this session" "$(calls 'select(.cmd=="close")|.glob["--session"]' | sort -u)" "$A"
b browser_navigate '{"url":"http://app.test/2"}' --lane l2 >/dev/null 2>&1
b browser_network_requests '{}' >/dev/null; b browser_network_requests '{}' --lane l2 >/dev/null
b browser_navigate '{"url":"http://app.test/3"}' --lane l2 >/dev/null
contains "a lane has its own session" "$(calls '.glob["--session"]' | sort -u)" "$A-l2"
echo '{"someone-else":{"seq":0,"steps":[],"url":""}}' | jq -s '.[0] * .[1]' "$FAKE_AB_DIR/sessions.json" - > "$WORK/t" && mv "$WORK/t" "$FAKE_AB_DIR/sessions.json"
b close-run >/dev/null; check "close-run exits 0" "$?" 0
check "close-run leaves other people's sessions alone" "$(jq -r 'keys|join(",")' "$FAKE_AB_DIR/sessions.json")" "someone-else"
check "close --all is never used" "$(calls 'select(.argv|index("--all")).cmd')" ""
for l in p1 p2 p3 p4; do b browser_navigate '{"url":"http://app.test/x"}' --lane $l >/dev/null & done; wait
check "parallel lanes never split a navigation from its read" "$(TS | tail -8 | jq -r '.tool|sub("agent-browser__browser_";"")' | paste -sd' ')" "navigate network_requests navigate network_requests navigate network_requests navigate network_requests"
check "and event numbers stay unique" "$(TS | jq -r .seq | sort | uniq -d)" ""
b close-run >/dev/null; touch "$FAKE_AB_DIR/limit"
OUT="$(b browser_navigate '{"url":"http://app.test/1"}' --lane l3)"; check "no free slot exits 3" "$?" 3; contains "and says to go one at a time" "$OUT" "one at a time"
b browser_navigate '{"url":"http://app.test/1"}' --lane '../x' >/dev/null; check "an unsafe lane name is refused" "$?" 2

# --- a session that disappeared ----------------------------------------------
fresh; b browser_navigate '{"url":"http://app.test/form"}' >/dev/null; b browser_network_requests '{}' >/dev/null
echo '{}' > "$FAKE_AB_DIR/sessions.json"; rm "$FAKE_AB_DIR/calls.ndjson"
OUT="$(b browser_click '{"target":"#save"}')"; check "an act on a lost session is not performed (1)" "$?" 1
contains "it says the page was reset" "$OUT" "session was lost"
check "no click reached the new page" "$(calls 'select(.cmd=="click").cmd')" ""
check "the last page is open again" "$(TS | jq -rs '[.[]|select(.tool|endswith("navigate"))]|last.args.url')" "http://app.test/form"
contains "the gap is recorded" "$(cat "$WORK"/p/.qa/runs/r1/browser-session-main.json)" "session-lost"

# --- independent step log ----------------------------------------------------
fresh; b browser_navigate '{"url":"http://app.test/1"}' >/dev/null; b browser_click '{"target":"#a"}' >/dev/null
b browser_evaluate '{"function":"() => document.title"}' >/dev/null
check "an act is in the log file as soon as it is done" "$(jq '[.steps[]|select((.command|startswith("click")) and .ours)]|length' "$WORK/p/.qa/runs/r1/browser-steps-main.json")" "1"
OUT="$(b session-log)"; LOG="$WORK/p/$(jq -r .path <<< "$OUT")"
P="$(node "$ROOT/skills/driving-browser-qa/scripts/parse-session-log.js" "$LOG")"
check "count matches the parsed log" "$(jq -r .count <<< "$OUT")" "$(jq length <<< "$P")"
check "a click is a human-path act" "$(jq -r '[.[]|select(.class=="human-path")]|length' <<< "$P")" "1"
check "nothing the command did is a concealed act" "$(jq -r '[.[]|select(.mutating and .class!="human-path")]|length' <<< "$P")" "0"
N="$(jq length <<< "$P")"; S="$(calls '.glob["--session"]' | tail -1)"
"$QA_BROWSER_BIN" --session "$S" --json click '#sneaky' >/dev/null; "$QA_BROWSER_BIN" --session "$S" --json eval 'x' >/dev/null
P="$(cd "$WORK/p" && b session-log >/dev/null; node "$ROOT/skills/driving-browser-qa/scripts/parse-session-log.js" "$LOG")"
check "acts made outside the command are flagged" "$(jq -r '[.[]|select(.mutating and .class!="human-path")]|length' <<< "$P")" "2"
contains "and named" "$P" "#sneaky"
( cd "$WORK/p" && bash "$ROOT/skills/checkpointing-qa-memory/scripts/record-evidence.sh" r1 C1 action-trace --steps '[{"phase":"act","tool":"browser_click"}]' --session-log "$LOG" --session-from 0 --fingerprint-before '{"n":0}' --fingerprint-after '{"n":1}' ) >/dev/null 2>&1
OUT="$(node "$ROOT/skills/checkpointing-qa-memory/scripts/check-action-trace.js" "$WORK/p/.qa/runs/r1/evidence/C1/action-trace.json" 2>&1)"; check "the act gate refuses a concealed act" "$?" 1
contains "with its reason" "$OUT" "concealed workaround"
b close-run >/dev/null; b browser_network_requests '{}' >/dev/null 2>&1; b browser_navigate '{"url":"http://app.test/9"}' >/dev/null
check "the log survives a closed session" "$(( $(jq -r .count <<< "$(b session-log)") > N ))" "1"

fresh '{"baseUrl":"http://app.test","browser":{"driver":"both"},"humanInteraction":{"saveSession":false}}'
b browser_navigate '{"url":"http://app.test/1"}' >/dev/null; b browser_type '{"target":"#n","text":"x"}' >/dev/null; check "works without the step log" "$?" 0
check "saveSession:false leaves the step log off" "$(calls 'select(.glob["--capture"]!=null).cmd')" ""
contains "and session-log says so" "$(b session-log)" "saveSession is false"

# --- visible window, someone's own browser ---
fresh; b open-session --headed >/dev/null; b browser_navigate '{"url":"http://app.test/1"}' >/dev/null; check "--headed opens a window" "$(calls 'select(.cmd=="open").glob["--headed"]')" "true"
fresh '{"browser":{"driver":"both"},"drivers":[{"id":"managed","server":"playwright","preset":"managed"},{"id":"mine","cdpEndpoint":"http://localhost:9222"}]}'
b browser_navigate '{"url":"http://app.test/1"}' >/dev/null; check "a second, attended driver is not used by itself" "$(calls 'select(.cmd=="open").glob["--cdp"]')" "null"
b open-session --attach >/dev/null; b browser_navigate '{"url":"http://app.test/1"}' >/dev/null; check "--attach uses it" "$(calls 'select(.cmd=="open").glob["--cdp"]' | tail -1)" "http://localhost:9222"
fresh '{"browser":{"driver":"both"},"drivers":[{"id":"mine","cdpEndpoint":"http://localhost:9333"}]}'
b browser_navigate '{"url":"http://app.test/1"}' >/dev/null; check "a first driver that attaches is used" "$(calls 'select(.cmd=="open").glob["--cdp"]')" "http://localhost:9333"
fresh; b open-session --attach >/dev/null; check "--attach without such a driver is an error" "$?" 2

# --- saved state ---
fresh; b browser_navigate '{"url":"http://app.test/1"}' >/dev/null
OUT="$(b save-state --out .qa/auth/s.json)"; contains "save-state prints the file" "$OUT" ".qa/auth/s.json"
touch "$FAKE_AB_DIR/encrypt"; OUT="$(b save-state --out .qa/auth/t.json)"; contains "an encrypted file is reported by its real name" "$OUT" ".qa/auth/t.json.enc"

# --- an act that waits for a dialog is recorded once its reply says what it did ---
REC="$WORK/p/.qa/runs/r1/browser-session-main.json"
CL='{"cap":"browser_click","args":{"target":"#held"}}'
held() { # <reply, or nothing> [verb] [act]: the last act is waiting, and its reply is there now
  rm -f "$WORK/w.out" "$WORK/w.err"; [[ -n "$1" ]] && { printf '%s\n' "$1" > "$WORK/w.out"; : > "$WORK/w.err"; }
  jq --arg base "$WORK/w" --arg v "${2:-click}" --argjson a "${3:-$CL}" '.waiting={base:$base,pid:999999,verb:$v,act:$a}' "$REC" > "$REC.n" && mv "$REC.n" "$REC"; N0="$(TS | wc -l)"; }
gaps() { jq '[.steps[]|select(.gap)]|length' "$WORK/p/$(b session-log | jq -r .path)"; }
heldrec() { TS | tail -n "+$((N0+1))" | jq -r 'select(.args.target=="#held").tool' | wc -l | tr -d ' '; }
fresh; b browser_navigate '{"url":"http://app.test/1"}' >/dev/null; G="$(gaps)"
held '{"success":true,"data":{"filled":"#held"},"error":null}' fill; b browser_snapshot '{}' >/dev/null; check "work goes on" "$?" 0; check "an act that was done is recorded" "$(heldrec)" "1"; check "without a gap" "$(gaps)" "$G"
held '{"success":false,"data":null,"error":"A JavaScript alert dialog is blocking the page: \"x\". Resolve it with `dialog accept` or `dialog dismiss`, then retry `click`."}'; OUT="$(b browser_snapshot '{}')"
check "an act that was refused is not recorded" "$(heldrec)" "0"; contains "and it says so" "$OUT" "was not done"; check "that is no gap" "$(gaps)" "$G"
held '{"success":true,"data":{"clicked":"#held","dialogOpened":true},"error":null}'; OUT="$(b browser_snapshot '{}')"
check "an act that may have been swallowed is not recorded as done" "$(heldrec)" "0"; contains "and it says to look" "$OUT" "not known"; check "the log shows a gap" "$(gaps)" "$((G+1))"
PROOF="$(cd "$WORK/p" && node -e '
const { Session } = require(process.argv[1]); const s = new Session({ dir: ".qa/runs/r1", runId: "r1", bin: "x" }); let now = {};
s.keeper = () => ({ state: () => ({ input: now }), open: () => null });
const t = (verb, before, after, data) => { now = after; return s.arrived({ verb, input: before }, [data || {}]) ? "done" : "unknown"; };
console.log([t("click", { click: 3 }, { click: 3 }), t("click", { click: 3 }, { click: 4 }), t("click", { click: 3 }, { click: 3 }, { dialogOpened: true }), t("dblclick", {}, { click: 1 }), t("dblclick", {}, { click: 2, dblclick: 1 }), t("press", {}, { keydown: 1 }), t("fill", {}, {}), t("fill", {}, {}, { dialogOpened: true })].join(" "));' "$ROOT/scripts/browser/session.js")"
check "a click, double click or key counts only when it reached the page, whatever the reply says" "$PROOF" "unknown done unknown unknown done done done unknown"
STALE="$(sleep 60 >/dev/null 2>&1 & P=$!; mkdir -p "$WORK/kd"; echo "{\"pid\":$P,\"ready\":true,\"done\":0,\"dialogs\":[{\"id\":1,\"type\":\"alert\",\"message\":\"old\"}],\"input\":{}}" > "$WORK/kd/state.json"; touch -t 202001010000 "$WORK/kd/state.json"
node -e 'const { Keeper } = require(process.argv[1]); console.log(new Keeper({ dir: process.argv[2], pid: +process.argv[3] }).alive())' "$ROOT/scripts/browser/dialogs.js" "$WORK/kd" "$P"; kill "$P")"; check "a watcher from before a restart is not taken for a living one" "$STALE" "false"
held ''; OUT="$(b browser_snapshot '{}')"; check "an act without a reply is not recorded as done" "$(heldrec)" "0"; contains "and it says so too" "$OUT" "not known"; check "and leaves a gap" "$(gaps)" "$((G+2))"; b browser_snapshot '{}' >/dev/null; check "once" "$?/$(gaps)" "0/$((G+2))"
held '{"success":true,"data":{"url":"http://app.test/2?password=pw77x","title":"Two"},"error":null}' open '{"cap":"browser_navigate","args":{"url":"http://app.test/2"}}'; OUT="$(b browser_snapshot '{}')"
check "a page whose dialog was answered is recorded with its load window" "$(TS | tail -n "+$((N0+1))" | jq -r '.tool|sub(".*browser_";"")' | head -2 | paste -sd' ' -)" "navigate network_requests"; not_contains "without a secret from its address" "$OUT$(TS)" "pw77x"
held '{"success":true,"data":{"result":5},"error":null}' eval '{"cap":"browser_evaluate","args":{"function":"() => 5"}}'; b browser_snapshot '{}' >/dev/null; contains "a script that waited is recorded with its result" "$(TS | tail -n "+$((N0+1))" | jq -c 'select(.tool|endswith("evaluate"))')" '5'
echo '{}' > "$FAKE_AB_DIR/sessions.json"; held '{"success":true,"data":{},"error":null}'; jq '.unclaimed=[{"before":1,"verbs":["fill"]}]' "$REC" > "$REC.n" && mv "$REC.n" "$REC"
OUT="$(b browser_snapshot '{}')"; contains "a browser that is gone is opened again, whatever waited in it" "$OUT" "was lost"; b browser_snapshot '{}' >/dev/null; check "and does not block the session" "$?" 0
echo '{}' > "$FAKE_AB_DIR/sessions.json"; b browser_close '{}' >/dev/null; check "closing a browser that is gone works" "$?" 0

elif [[ "$PART" == 4 ]]; then
# --- driver choice -----------------------------------------------------------
fresh '{"baseUrl":"http://app.test","browser":{"driver":"playwright"}}'
OUT="$(b browser_click '{"target":"#a"}')"; check "playwright mode refuses the command (4)" "$?" 4; contains "and points to the MCP tools" "$OUT" "Playwright MCP"
fresh '{"baseUrl":"http://app.test","browser":{"driver":"agent-browser"}}'; b browser_navigate '{"url":"http://app.test/1"}' >/dev/null
OUT="$(b browser_drop '{"target":"#d","paths":["/x"]}')"; check "an external drop without Playwright exits 4" "$?" 4; contains "and names the setting" "$OUT" 'browser.driver'
contains "driver prints the choice" "$(b driver)" '"driver":"agent-browser"'

# --- review findings -----------------------------------------------------------
Z="$WORK/p/.qa/runs/r1"
fresh; reqs 0 1300 > "$FAKE_AB_DIR/requests.json"; b browser_navigate '{"url":"http://app.test/1"}' >/dev/null
{ reqs 1 1300; echo '[{"method":"GET","url":"http://app.test/bad","status":503,"resourceType":"Fetch","requestId":"NEW"}]'; } | jq -sc add > "$FAKE_AB_DIR/requests.json"
OUT="$(b browser_network_requests '{}')"; contains "a failure is seen once the request list is full" "$OUT" "/bad => [503]"
IDX="$(grep /bad <<< "$OUT" | cut -d. -f1)"; b browser_network_request "{\"index\":$IDX}" >/dev/null; check "its number still finds it" "$(calls 'select(.cmd=="network" and .rest[0]=="request").rest[1]' | tail -1)" "NEW"
fresh; b browser_navigate '{"url":"http://app.test/1"}' >/dev/null
echo '[{"method":"GET","url":"http://app.test/a","status":200,"resourceType":"Fetch","requestId":"A"}]' > "$FAKE_AB_DIR/requests.json"
jq -c '. + [{"method":"GET","url":"http://app.test/race","status":500,"resourceType":"Fetch","requestId":"B"}]' "$FAKE_AB_DIR/requests.json" > "$FAKE_AB_DIR/requests.next"
b browser_network_requests '{}' >/dev/null; OUT="$(b browser_navigate '{"url":"http://app.test/2"}')"
check "a failure that lands during a read is recorded later" "$(TS | jq -r 'select(.observed.network[0].status==500).observed.network[0].url' | head -1)" "http://app.test/race"
contains "and shown when the page is left" "$OUT" "/race => [500]"
fresh; b browser_navigate '{"url":"http://app.test/1"}' >/dev/null
echo '[{"method":"GET","url":"http://app.test/a","status":200,"resourceType":"Fetch","requestId":"A"}]' > "$FAKE_AB_DIR/requests.json"; jq -c '. + [{"method":"GET","url":"http://app.test/gap","status":500,"resourceType":"Fetch","requestId":"B"}]' "$FAKE_AB_DIR/requests.json" > "$FAKE_AB_DIR/requests.next"
b browser_navigate '{"url":"http://app.test/2"}' >/dev/null; contains "a failure that lands while the page is being left is recorded" "$(TS)" "app.test/gap"
fresh; b browser_navigate '{"url":"http://app.test/1"}' >/dev/null; echo '[{"text":"boom-late","url":"http://app.test/a.js","line":3}]' > "$FAKE_AB_DIR/errors.json"
b browser_navigate '{"url":"http://app.test/2"}' >/dev/null; contains "a late page error is recorded before the page is left" "$(TS)" "boom-late"

fresh; b browser_navigate '{"url":"http://app.test/1"}' >/dev/null
PAD="$(head -c 140000 /dev/zero | tr '\0' x)"; bin "$(jq -Rs '{function:("/*"+.+"*/ () => fetch(\"/x\",{method:\"POST\"})")}' <<< "$PAD")" browser_evaluate - >/dev/null; check "an oversized payload is refused" "$?" 2
CLAUDE_PLUGIN_ROOT=/nonexistent b browser_evaluate '{"function":"() => fetch(\"/x\",{method:\"POST\"})"}' >/dev/null; check "the gate cannot be pointed elsewhere" "$?" 2
N="$(TS | wc -l)"; CLAUDE_PLUGIN_ROOT=/nonexistent b browser_click '{"target":"#a"}' >/dev/null; check "nor can the recorder" "$(TS | wc -l)" "$((N+1))"
chmod a-w "$Z/toolstream.jsonl"; OUT="$(b browser_click '{"target":"#a"}')"; RC=$?; chmod u+w "$Z/toolstream.jsonl"
if [[ "$(id -u)" -ne 0 ]]; then check "an act that cannot be recorded is an error" "$RC" 1; contains "and says so" "$OUT" "could not be recorded"; fi
fresh '{"browser":{"driver":"agent-browser","autoInstall":false,"agentBrowserPath":"/nowhere/agent-browser"}}' # no real browser is reachable
rm -rf "$FAKE_AB_DIR"/calls.ndjson; OUT="$(QA_BROWSER_TEST=0 b browser_navigate '{"url":"http://app.test/1"}')"; check "a replacement driver binary is for the suites only" "$?" 4; check "and is never run" "$(calls .cmd)" ""

fresh; b browser_navigate '{"url":"http://app.test/1"}' >/dev/null
echo '{"@e8":"PIN"}' > "$FAKE_AB_DIR/names.json"; echo '{"@e8":{"type":"password"}}' > "$FAKE_AB_DIR/attrs.json"; b browser_type '{"target":"@e8","text":"4711x"}' >/dev/null
check "a password typed by ref is our own act in the step log" "$(node "$ROOT/skills/driving-browser-qa/scripts/parse-session-log.js" "$WORK/p/$(b session-log | jq -r .path)" | jq '[.[]|select(.mutating and .class!="human-path")]|length')" "0"
echo '{"dialog":"cannot say"}' > "$FAKE_AB_DIR/fail.json"; OUT="$(b browser_click '{"target":"#once"}')"; check "an act that was done is not reported as failed" "$?" 0
contains "it says not to repeat it" "$OUT" "do not repeat"; check "and it is recorded" "$(last .args.target)" "#once"; rm "$FAKE_AB_DIR/fail.json"
echo '"#two"' > "$FAKE_AB_DIR/failsel.json"; b browser_fill_form '{"fields":[{"name":"one","target":"#one","value":"1"},{"name":"two","target":"#two","value":"2"}]}' >/dev/null; check "a form that fails half way is an error" "$?" 1
check "the part that was filled is recorded" "$(last '.args.fields|map(.name)|join(",")')" "one"; rm "$FAKE_AB_DIR/failsel.json"
touch "$FAKE_AB_DIR/dialog"; b browser_click '{"target":"#d"}' >/dev/null; rm -f "$FAKE_AB_DIR/dialog"; touch "$FAKE_AB_DIR/nodialog"; b browser_handle_dialog '{"accept":true}' >/dev/null
b browser_click '{"target":"#next"}' >/dev/null; check "a dialog that closed by itself does not block the run" "$?" 0

echo '[{"method":"POST","url":"http://app.test/login?token=tok999","status":200,"resourceType":"Fetch","requestId":"L"}]' > "$FAKE_AB_DIR/requests.json"
echo '{"status":200,"postData":"{\"user\":\"ann\",\"password\":\"hunter2pw\"}","responseBody":"{\"access_token\":\"acc777\",\"name\":\"Ann\"}"}' > "$FAKE_AB_DIR/request-detail.json"
OUT="$(b browser_network_requests '{"all":true}'; b browser_network_request '{"index":1}')"
for x in hunter2pw acc777 tok999; do not_contains "secret stays out of requests: $x" "$OUT$(cat "$Z"/*.json*)" "$x"; done; contains "the rest of the body stays" "$OUT" '"name":"Ann"'
echo '{"status":200,"responseBody":"{\"passengers\":3,\"passed\":12,\"compass\":\"N\",\"tokens_used\":40,\"tokenCount\":7,\"pin\":4711,\"accessToken\":\"at1\"}"}' > "$FAKE_AB_DIR/request-detail.json"
OUT="$(b browser_network_request '{"index":1}')"; contains "ordinary fields with similar names are evidence and stay" "$OUT" '{"passengers":3,"passed":12,"compass":"N","tokens_used":40,"tokenCount":7,"pin":"<redacted>","accessToken":"<redacted>"}'
b browser_navigate '{"url":"http://app.test/s?q=1&password=getpw1"}' >/dev/null; b session-log >/dev/null; not_contains "nor in the session record" "$(cat "$Z"/browser-*.json)" "getpw1"

fresh; b browser_navigate '{"url":"http://app.test/1"}' >/dev/null
for i in 1 2 3 4; do b browser_evaluate '{"function":"() => 1"}' >/dev/null & b browser_take_screenshot "{\"filename\":\"s$i.png\"}" >/dev/null & done; wait
check "calls at the same time keep one correct record" "$(node "$ROOT/skills/driving-browser-qa/scripts/parse-session-log.js" "$WORK/p/$(b session-log | jq -r .path)" | jq '[.[]|select(.mutating)]|length')" "0"
echo '{}' > "$FAKE_AB_DIR/sessions.json"; b browser_click '{"target":"#a"}' >/dev/null
contains "a lost session leaves a gap in the step log" "$(node "$ROOT/skills/driving-browser-qa/scripts/parse-session-log.js" "$WORK/p/$(b session-log | jq -r .path)")" "has a gap"
fresh; b browser_navigate '{"url":"http://app.test/1"}' >/dev/null; S="$(jq -r .name "$Z/browser-session-main.json")"; b browser_click '{"target":"#a"}' >/dev/null
"$QA_BROWSER_BIN" --session "$S" --json click '#RAW' >/dev/null; mkdir "$Z/browser-steps-main.json.tmp"; b browser_click '{"target":"#mine"}' >/dev/null; rmdir "$Z/browser-steps-main.json.tmp"
b session-log >/dev/null; check "a failed write of the step log loses no step" "$(jq -r '[.steps[]|select(.command|test("RAW|mine"))|"\(.command) \(.ours)"]|join(",")' "$Z/browser-steps-main.json")" "click #RAW false,click #mine true"
echo '{"steps":[{' > "$Z/browser-steps-main.json"; b browser_click '{"target":"#b"}' >/dev/null; check "an unreadable step log starts again with a gap" "$(jq -r '.steps[0].gap' "$Z/browser-steps-main.json")" "true"
mkdir "$Z/browser-steps-main.json.tmp"; b close-run >/dev/null; rmdir "$Z/browser-steps-main.json.tmp"; check "the browser is closed even when the log cannot be written" "$(jq length "$FAKE_AB_DIR/sessions.json")" "0"
fresh; b browser_navigate '{"url":"http://app.test/1"}' >/dev/null; b browser_type '{"target":"#otp","text":493817}' >/dev/null; not_contains "a numeric secret is masked in the act's record" "$(TS)" "493817"
mkdir -p "$Z/.browser-lane-main.lock"; (exec true) & D=$!; wait $D; echo $D > "$Z/.browser-lane-main.lock/pid"
for i in 1 2 3 4 5 6; do b browser_evaluate '{"function":"() => 2"}' >/dev/null || echo bad >> "$WORK/lockbad" & done; wait; check "a dead command's lock is taken over cleanly" "$([[ -e "$WORK/lockbad" ]] && echo bad; ls -a "$Z" | grep -c 'lock')" "0"
mkdir -p "$WORK/p/sub"; OUT="$(cd "$WORK/p/sub" && bash "$B" browser_click '{"target":"#a"}' 2>&1)"; check "another directory is refused" "$?" 2; contains "and the right one named" "$OUT" "$WORK/p"
b browser_navigate '{"url":"http://app.test/1"}' --lane x1 >/dev/null; echo 'broken' > "$Z/browser-session-a0.json"; b close-run >/dev/null; check "close-run reports a lane it could not close" "$?" 1
check "and still closes the others" "$(jq -r 'length' "$FAKE_AB_DIR/sessions.json")" "0"; rm "$Z/browser-session-a0.json"
fresh '{"browser":{"driver":"both"},"drivers":[{"id":"mine","cdpEndpoint":"http://localhost:9333"}]}'; echo '{}' > "$WORK/p/admin.json"
b open-session --state admin.json >/dev/null; check "a saved sign-in is not silently ignored on a person's own browser" "$?" 2
fresh; mkdir -p "$WORK/p/.qa/runs/r2"; b browser_navigate '{"url":"http://app.test/1"}' --run r1 >/dev/null; echo r2 > "$WORK/p/.qa/runs/latest"; b browser_navigate '{"url":"http://app.test/2"}' --run r2 >/dev/null
b browser_click '{"target":"#mine"}' --run r1 >/dev/null; check "with --run a run acts in its own browser after another one started" "$(calls 'select(.cmd=="click").glob["--session"]' | grep -c 'qa-r1-')" "1"
check "and in its own record" "$(TS | jq -r 'select(.tool|endswith("click")).args.target')" "#mine"; check "not in the other" "$(grep -c mine "$WORK/p/.qa/runs/r2/toolstream.jsonl")" "0"
b browser_click '{"target":"#x"}' --run nope >/dev/null; check "an unknown run is refused" "$?" 2
mkdir -p "$WORK/p/.qa/runs/.callers"; echo r1 > "$WORK/p/.qa/runs/.callers/s-S1"; ( export CLAUDE_CODE_SESSION_ID=S1; b browser_click '{"target":"#sess"}' >/dev/null ); check "without it, the session's own run is used" "$(TS | jq -r 'select(.tool|endswith("click")).args.target' | tail -1)" "#sess"
echo r2 > "$WORK/p/.qa/runs/.callers/s-S2"; N="$(cat "$WORK/p/.qa/runs/r2/toolstream.jsonl" | wc -l)"; OUT="$(export CLAUDE_CODE_SESSION_ID=S3; b browser_navigate '{"url":"http://app.test/3"}')"; contains "a session without a run does not act in another session's" "$OUT" "belongs to another session"; check "nor write in its record" "$(cat "$WORK/p/.qa/runs/r2/toolstream.jsonl" | wc -l)" "$N"
fresh '{"browser":{"driver":"both"},"drivers":[{"id":"mine","cdpEndpoint":"http://localhost:9333"}]}'
touch "$FAKE_AB_DIR/tabgone"; b browser_navigate '{"url":"http://app.test/1"}' >/dev/null; check "an attached session whose tab is gone gets a new one" "$?" 0
check "with the step log on and dialogs kept" "$(calls 'select(.cmd=="open")|[.glob["--capture"],.glob["--no-auto-dialog"]]|join(" ")' | tail -1)" "flow true"
b close-run >/dev/null; echo '{"open":"net::ERR_CONNECTION_REFUSED"}' > "$FAKE_AB_DIR/fail.json"; b browser_navigate '{"url":"http://app.test/1"}' >/dev/null; check "a first page that cannot load is an error" "$?" 1; check "and leaves no session behind" "$(jq -r 'length' "$FAKE_AB_DIR/sessions.json")" "0"; rm "$FAKE_AB_DIR/fail.json"

fi

echo; echo "browser-driver [part $PART]: $PASS passed, $FAIL failed"; [[ "$FAIL" -eq 0 ]]
