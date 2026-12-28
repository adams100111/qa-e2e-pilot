#!/usr/bin/env bash
# tests/browser-live/run.sh — the driver layer against a real browser and local pages.
# Opt-in, because it needs an installed driver: QA_BROWSER_LIVE=1 bash tests/browser-live/run.sh
# QA_BROWSER_LIVE_PLAYWRIGHT=1 also runs the Playwright fallback (npx may fetch the pinned server).
set -uo pipefail
if [[ "${QA_BROWSER_LIVE:-}" != 1 ]]; then echo "SKIP - browser-live needs a real browser (QA_BROWSER_LIVE=1)"; exit 0; fi
HERE="$(cd "$(dirname "$0")" && pwd)"; ROOT="$(cd "$HERE/../.." && pwd)"; B="$ROOT/scripts/browser.sh"; SK="$ROOT/skills"
PASS=0; FAIL=0
check() { if [[ "$2" == "$3" ]]; then echo "ok   - $1"; PASS=$((PASS+1)); else echo "FAIL - $1 (got '${2:0:300}' want '$3')"; FAIL=$((FAIL+1)); fi; }
contains() { if [[ "$2" == *"$3"* ]]; then echo "ok   - $1"; PASS=$((PASS+1)); else echo "FAIL - $1 (expected '${2:0:400}' to contain '$3')"; FAIL=$((FAIL+1)); fi; }
W="$(mktemp -d)"; cd "$W" || exit 1
node "$HERE/server.js" > port.txt & SRV=$!
CHROME=""
b() { timeout 60 bash "$B" "$@" 2>&1; }
cleanup() { b close-run >/dev/null; kill "$SRV" $CHROME 2>/dev/null; cd /; rm -rf "$W"; }
trap cleanup EXIT
for _ in 1 2 3 4 5 6 7 8 9 10; do [[ -s port.txt ]] && break; sleep 0.2; done
U="http://127.0.0.1:$(cat port.txt)"; RUN="live-$$"
mkdir -p ".qa/runs/$RUN"; echo "$RUN" > .qa/runs/latest; TS=".qa/runs/$RUN/toolstream.jsonl"
cfg() { printf '{"baseUrl":"%s","browser":{"driver":"both"},"humanInteraction":{"saveSession":%s}%s}' "$U" "$1" "${2:-}" > .qa/config.json; }
ev() { b browser_evaluate "$(jq -cn --arg f "$1" '{function:$f}')" | head -1; }
cfg false; echo hi > up.txt

b browser_navigate "{\"url\":\"$U/\"}" >/dev/null
b browser_select_option '{"target":"#kind","values":["Bee"]}' >/dev/null; check "select" "$(ev 'document.querySelector("#kind").value')" '"b"'
b browser_file_upload '{"target":"#up","paths":["'"$W"'/up.txt"]}' >/dev/null; check "file upload" "$(ev 'document.querySelector("#up").files[0].name')" '"up.txt"'
b browser_drag '{"startTarget":"#card","endTarget":"#zone"}' >/dev/null; check "drag" "$(ev 'document.querySelector("#out").textContent')" '"dropped card"'
b browser_type '{"target":"#name","text":"ab"}' >/dev/null; b browser_type '{"target":"#name","text":"cd","slowly":true}' >/dev/null; contains "key by key typing" "$(ev 'document.querySelector("#name").value')" "cd"
b browser_type '{"target":"#name","text":"--all"}' >/dev/null; check "text that looks like a flag" "$(ev 'document.querySelector("#name").value')" '"--all"'
b browser_click '{"target":"#later"}' >/dev/null; b browser_wait_for '{"textGone":"Loading"}' >/dev/null; check "wait for text to go" "$(ev 'document.querySelector("#load").textContent')" '"ready"'
b browser_wait_for '{"text":"ready"}' >/dev/null; check "wait for text" "$?" 0
b browser_click '{"target":"#ask"}' >/dev/null; b browser_handle_dialog '{"accept":true,"promptText":"Zed"}' >/dev/null; check "prompt answer" "$(ev 'document.querySelector("#out").textContent')" '"Zed"'
b browser_resize '{"width":390,"height":844}' >/dev/null; check "viewport" "$(ev 'innerWidth')" "390"
b browser_emulate_media '{"colorScheme":"dark"}' >/dev/null; check "dark scheme" "$(ev 'matchMedia("(prefers-color-scheme: dark)").matches')" "true"
b browser_take_screenshot '{"filename":"full.png","fullPage":true}' >/dev/null; b browser_take_screenshot '{"filename":"view.png"}' >/dev/null
check "full page is taller than the viewport" "$(python3 -c 'import struct;h=lambda p:struct.unpack(">I",open(p,"rb").read()[20:24])[0];print(h("full.png")>h("view.png"))')" "True"
b browser_tabs "{\"action\":\"new\",\"url\":\"$U/two\"}" >/dev/null; check "a new tab is current" "$(ev 'location.pathname')" '"/two"'
b browser_tabs '{"action":"select","index":0}' >/dev/null; check "back to the first tab" "$(ev 'location.pathname')" '"/"'
b browser_tabs '{"action":"close","index":1}' >/dev/null

ev 'async () => { for (let i = 0; i < 13; i++) await Promise.all([...Array(100)].map((_, j) => fetch("/n" + i + "-" + j))); }' >/dev/null
b browser_navigate "{\"url\":\"$U/\"}" >/dev/null; ev 'async () => { await fetch("/fail"); }' >/dev/null
contains "a failure after 1,300 requests is still seen" "$(b browser_network_requests '{}')" "/fail => [503]"
UX="$(b browser_evaluate "{\"filename\":\"$SK/detecting-visual-ux/scripts/ux-detectors.js\"}" | head -1)"
check "visual detectors return findings" "$(jq -r 'type' <<< "$UX" 2>/dev/null)" "array"
contains "the low contrast text is found" "$UX" '"contrast"'
OBS="$(b browser_evaluate "{\"filename\":\"$SK/driving-browser-qa/scripts/observe.js\"}" | head -1)"; check "the observe round carries them too" "$(jq -r '.ux|length>0' <<< "$OBS")" "true"
b browser_click '{"target":"#open"}' >/dev/null
OV="$(b browser_evaluate "{\"filename\":\"$SK/detecting-interaction-ux/scripts/overlay-stack.js\",\"then\":\"window.__overlayStack.extractOverlayStack()\"}" | head -1)"
contains "overlay stack sees the dialog" "$OV" "dialog:Edit"
ev '() => { window.__qaCrawlOptions = {"denyPatterns": ["archive"]}; }' >/dev/null
CS="$(b browser_evaluate "{\"filename\":\"$SK/taking-surface-census/scripts/crawl-safety.js\"}" | head -1)"
check "census: delete is unsafe" "$(jq -r '[.[]|select(.label=="Delete")][0].safe' <<< "$CS")" "false"
FI="$(b browser_evaluate "{\"filename\":\"$SK/taking-surface-census/scripts/form-inventory.js\"}" | head -1)"; check "census: forms are listed" "$(jq -r 'length>0' <<< "$FI")" "true"

# signed-in state goes both ways with Playwright's format
printf '{"cookies":[{"name":"who","value":"ann","domain":"127.0.0.1","path":"/","expires":-1,"httpOnly":false,"secure":false,"sameSite":"Lax"}],"origins":[{"origin":"%s","localStorage":[{"name":"k","value":"v1"}]}]}' "$U" > st.json
b open-session --state st.json >/dev/null; b browser_navigate "{\"url\":\"$U/\"}" >/dev/null; contains "saved sign-in is loaded" "$(ev 'document.cookie + localStorage.k')" "who=annv1"

# the browser disappears in the middle of a form
S="$(jq -r .name ".qa/runs/$RUN/browser-session-main.json")"; AB="$(node -e 'const c=require(process.argv[1]+"/scripts/browser/config.js").resolveDriver(".",process.env);console.log(require(process.argv[1]+"/scripts/browser/install.js").findAgentBrowser(c,process.env).path)' "$ROOT")"
"$AB" --session "$S" close >/dev/null 2>&1
OUT="$(b browser_click '{"target":"#later"}')"; check "an act on a lost session is not done" "$?" 1; contains "and says so" "$OUT" "session was lost"
contains "the sign-in is back after it" "$(ev 'document.cookie')" "who=ann"

# drop files from outside: Playwright on the same page
if [[ "${QA_BROWSER_LIVE_PLAYWRIGHT:-}" == 1 ]]; then
  b browser_type '{"target":"#name","text":"keep me"}' >/dev/null
  OUT="$(b browser_drop '{"target":"#zone","element":"drop zone","paths":["up.txt"]}')"; check "external file drop exits 0 ($OUT)" "$?" 0
  check "the page got the file" "$(ev 'document.querySelector("#out").textContent')" '"file up.txt"'
  check "the form is as it was" "$(ev 'document.querySelector("#name").value')" '"keep me"'
  check "recorded as Playwright's act" "$(jq -rs '[.[]|select(.tool|endswith("browser_drop"))]|last.tool' "$TS")" "playwright__browser_drop"
fi

# the independent step log
b close-run >/dev/null; cfg true; b browser_navigate "{\"url\":\"$U/\"}" >/dev/null; b browser_click '{"target":"#later"}' >/dev/null; REF="$(b browser_snapshot '{"target":"form"}' | sed -n 's/.*"Password".*ref=\(e[0-9]*\).*/\1/p')"; b browser_type "{\"target\":\"$REF\",\"text\":\"s3cr3t-typed\"}" >/dev/null
mut() { node "$SK/driving-browser-qa/scripts/parse-session-log.js" "$(b session-log | jq -r .path)" | jq -r '[.[]|select(.mutating and .class!="human-path")]|length'; }
check "own acts are all accounted for" "$(mut)" "0"
"$AB" --session "$S" click '#later' >/dev/null 2>&1; check "an act made around the command is caught" "$(mut)" "1"
cp .qa/runs/latest latest.keep; printf 'Live-F1le s3cret\n' > pw.txt; b browser_type "{\"target\":\"$REF\",\"textFile\":\"pw.txt\"}" >/dev/null; b session-log >/dev/null
jq -cn '{tool_name:"Bash",tool_input:{command:"cat pw.txt"},tool_response:{stdout:"Live-F1le s3cret"}}' | bash "$ROOT/scripts/capture-hook.sh" >/dev/null 2>&1
check "a password from a file is in no run file" "$(cat .qa/runs/"$RUN"/*.json* | grep -c 'Live-F1le')" "0"
check "typed password is in no run file" "$(cat .qa/runs/"$RUN"/*.json* | grep -c s3cr3t-typed)" "0"
b close-run >/dev/null

# someone's own browser: attach, work, leave it running
EXE="$(node -e 'console.log(require(process.argv[1]+"/scripts/browser/install.js").findChromium(process.env).path)' "$ROOT")"
"$EXE" --headless --no-sandbox --remote-debugging-port=0 --user-data-dir="$W/prof" "$U/two" >/dev/null 2>&1 & CHROME=$!
for _ in $(seq 25); do [[ -s "$W/prof/DevToolsActivePort" ]] && break; sleep 0.2; done
P="$(head -1 "$W/prof/DevToolsActivePort")"; cfg false ",\"drivers\":[{\"id\":\"mine\",\"cdpEndpoint\":\"http://127.0.0.1:$P\"}]"
b browser_navigate "{\"url\":\"$U/\"}" >/dev/null; check "works in the attached browser" "$(ev 'location.pathname')" '"/"'
b close-run >/dev/null; check "closing leaves that browser running" "$(curl -s "http://127.0.0.1:$P/json/version" | jq -r 'has("Browser")')" "true"

echo; echo "browser-live: $PASS passed, $FAIL failed"; [[ "$FAIL" -eq 0 ]]
