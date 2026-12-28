#!/usr/bin/env bash
# tests/browser-live/run.sh — the driver layer against a real browser and local pages.
# Opt-in, because it needs an installed driver: QA_BROWSER_LIVE=1 bash tests/browser-live/run.sh
# QA_BROWSER_LIVE_PLAYWRIGHT=1 also runs the Playwright fallback (npx may fetch the pinned server).
set -uo pipefail
if [[ "${QA_BROWSER_LIVE:-}" != 1 ]]; then echo "SKIP - browser-live needs a real browser (QA_BROWSER_LIVE=1)"; exit 0; fi
HERE="$(cd "$(dirname "$0")" && pwd)"
PART="${1:-}"
if [[ -z "$PART" ]]; then # two independent parts, each with its own project, pages and browser
  OUTS="$(mktemp -d)"; rc=0
  bash "$HERE/run.sh" main > "$OUTS/main" 2>&1 & P1=$!; bash "$HERE/run.sh" dialogs > "$OUTS/dialogs" 2>&1 & P2=$!
  wait "$P1" || rc=1; wait "$P2" || rc=1; cat "$OUTS/main" "$OUTS/dialogs"; rm -rf "$OUTS"; exit "$rc"
fi
ROOT="$(cd "$HERE/../.." && pwd)"; B="$ROOT/scripts/browser.sh"; SK="$ROOT/skills"
PASS=0; FAIL=0
check() { if [[ "$2" == "$3" ]]; then echo "ok   - $1"; PASS=$((PASS+1)); else echo "FAIL - $1 (got '${2:0:300}' want '$3')"; FAIL=$((FAIL+1)); fi; }
not_contains() { if [[ "$2" != *"$3"* ]]; then echo "ok   - $1"; PASS=$((PASS+1)); else echo "FAIL - $1 (expected '${2:0:400}' NOT to contain '$3')"; FAIL=$((FAIL+1)); fi; }
contains() { if [[ "$2" == *"$3"* ]]; then echo "ok   - $1"; PASS=$((PASS+1)); else echo "FAIL - $1 (expected '${2:0:400}' to contain '$3')"; FAIL=$((FAIL+1)); fi; }
W="$(mktemp -d)"; export TMPDIR="$W"; cd "$W" || exit 1
node "$HERE/server.js" > port.txt & SRV=$!
CHROME=""
b() { timeout 60 bash "$B" "$@" 2>&1; }
cleanup() { b close-run >/dev/null; kill "$SRV" $CHROME ${SRV2:-} 2>/dev/null; cd /; rm -rf "$W"; }
trap cleanup EXIT
for _ in 1 2 3 4 5 6 7 8 9 10; do [[ -s port.txt ]] && break; sleep 0.2; done
U="http://127.0.0.1:$(cat port.txt)"; RUN="live-$$"
mkdir -p ".qa/runs/$RUN"; echo "$RUN" > .qa/runs/latest; TS=".qa/runs/$RUN/toolstream.jsonl"
cfg() { printf '{"baseUrl":"%s","browser":{"driver":"both"},"humanInteraction":{"saveSession":%s}%s}' "$U" "$1" "${2:-}" > .qa/config.json; }
ev() { b browser_evaluate "$(jq -cn --arg f "$1" '{function:$f}')" | head -1; }
cfg true; echo hi > up.txt   # the default: with the step log, and so with the dialog keeper

cat > d.html <<'H'
<title>D</title><script>if (location.hash === '#load') alert('on load')</script><p id=o>-</p>
<button id=c onclick="o.textContent=confirm('sure?')">c</button><button id=two onclick="o.textContent=confirm('one?')+'/'+prompt('two?','d')">2</button>
<button id=late onclick="setTimeout(()=>{o.textContent='late '+confirm('later?')},700)">l</button><button id=cnt onclick="this.textContent=+this.textContent+1">0</button><input id=f1><input id=f2><script>if (location.hash === "#two") f1.oninput = () => setTimeout(() => alert("after input"), +location.search.slice(1)); if (location.hash === "#soon") addEventListener("load", () => setTimeout(() => alert("soon"), +location.search.slice(1)))</script><input id=i onchange="alert('changed')"><button id=leave onclick="onbeforeunload=(e)=>{e.preventDefault();return 1}">x</button>
H
python3 -u -m http.server 0 --bind 127.0.0.1 > srv.txt 2>&1 & SRV2=$!; for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do grep -q port srv.txt && break; sleep 0.2; done
D="http://127.0.0.1:$(grep -o 'port [0-9]*' srv.txt | cut -d' ' -f2)/d.html"

if [[ "$PART" == dialogs ]]; then
# --- dialogs with the step log on: no 30 second waits ----------------------
OUT="$(b browser_navigate "{\"url\":\"$D#load\"}")"; contains "a dialog while the page loads is reported" "$OUT" 'on load'; b browser_handle_dialog '{"accept":true}' >/dev/null; check "and answered" "$?" 0
check "its load window is recorded" "$(tail -1 "$TS" | jq -r .tool)" "agent-browser__browser_network_requests"
T0=$SECONDS; OUT="$(b browser_click '{"target":"#c"}')"; contains "a click that opens a dialog says so" "$OUT" 'confirm dialog is open: "sure?"'; OUT="$(b browser_snapshot '{}')"; check "nothing else runs meanwhile" "$?" 1; contains "and it says what is open" "$OUT" "sure?"
b browser_handle_dialog '{"accept":false}' >/dev/null; check "one dialog takes less than the 30 second wait of one command (it took 120)" "$(( SECONDS - T0 < 25 ))" "1"; check "dismissed" "$(ev 'document.querySelector("#o").textContent')" '"false"'
b browser_click '{"target":"#two"}' >/dev/null; OUT="$(b browser_handle_dialog '{"accept":true}')"; contains "the next dialog of the same act is reported" "$OUT" 'two?'; b browser_handle_dialog '{"accept":true,"promptText":"Zed"}' >/dev/null; check "both answers arrive" "$(ev 'document.querySelector("#o").textContent')" '"true/Zed"'
b browser_click '{"target":"#late"}' >/dev/null; sleep 1; OUT="$(b browser_snapshot '{}')"; contains "a dialog that opens later is noticed" "$OUT" "later?"; b browser_handle_dialog '{"accept":true}' >/dev/null; check "and answered too" "$(ev 'document.querySelector("#o").textContent')" '"late true"'
OUT="$(b browser_type '{"target":"#i","text":"x","submit":true}')"; contains "typing that opens a dialog" "$OUT" "changed"; b browser_handle_dialog '{"accept":true}' >/dev/null
OUT="$(b browser_evaluate '{"function":"() => { confirm(\"from script\"); return 5; }"}')"; contains "a script that opens a dialog" "$OUT" "from script"; b browser_handle_dialog '{"accept":true}' >/dev/null
b browser_click '{"target":"#leave"}' >/dev/null; OUT="$(b browser_navigate "{\"url\":\"$D\"}")"; contains "leaving a page that asks first" "$OUT" "beforeunload"; b browser_handle_dialog '{"accept":true}' >/dev/null; check "goes on" "$(ev 'document.querySelector("#o").textContent')" '"-"'
b browser_click '{"target":"#leave"}' >/dev/null; OUT="$(b browser_navigate '{"url":"http://127.0.0.1:1/gone"}')"; not_contains "a page that was not left is not reported as left" "$(head -1 <<< "$OUT")" "gone"
OUT="$(b browser_handle_dialog '{"accept":false}')"; contains "staying is reported" "$OUT" "Dismissed"; check "and the page is the old one" "$(ev 'location.pathname')" '"/d.html"'
b browser_navigate '{"url":"http://127.0.0.1:1/gone"}' >/dev/null; OUT="$(b browser_handle_dialog '{"accept":true}')"; contains "a page that fails to load after its dialog says so" "$OUT" "ERR_"
b browser_navigate "{\"url\":\"$D\"}" >/dev/null
answerall() { for _ in 1 2 3 4; do b browser_handle_dialog '{"accept":true}' >/dev/null || break; done; }   # fill makes two input events
for MS in 5 40 80 120 180 220 260 300 340; do # the alert comes during another step of the call each time
  b browser_navigate "{\"url\":\"$D?$MS#two\"}" >/dev/null; N="$(wc -l < "$TS")"
  b browser_fill_form '{"fields":[{"name":"one","target":"#f1","value":"AAA"},{"name":"two","target":"#f2","value":"BBB"}]}' >/dev/null; sleep 0.4; answerall
  REC="$(tail -n "+$((N+1))" "$TS" | jq -sc '[.[]|select(.tool|endswith("fill_form")).args.fields[].name]')"
  check "a dialog $MS ms after typing: only the fields that are filled are recorded" "$REC" "$(ev '["f1","f2"].map((x,i)=>document.getElementById(x).value?["one","two"][i]:"").filter(Boolean)')"
done
for MS in 40 50 60 70 80 90; do # a timer's alert takes the place of the click
  b browser_navigate "{\"url\":\"$D#plain\"}" >/dev/null; b browser_evaluate "{\"function\":\"() => { setTimeout(() => alert('timer'), $MS); }\"}" >/dev/null; answered=0
  N="$(wc -l < "$TS")"; b browser_click '{"target":"#cnt"}' >/dev/null; sleep 0.3; answerall
  check "a timer's dialog $MS ms before a click: recorded only when it was clicked" "$(tail -n "+$((N+1))" "$TS" | grep -c '__browser_click"')" "$(ev '+document.querySelector("#cnt").textContent')"
done
b browser_navigate "{\"url\":\"$D\"}" >/dev/null; N="$(wc -l < "$TS")"; b browser_click '{"target":"#c"}' >/dev/null; b browser_handle_dialog '{"accept":true}' >/dev/null
check "a click that opened the dialog is recorded, before the answer" "$(tail -n "+$((N+1))" "$TS" | jq -r '.tool|sub(".*browser_";"")' | head -2 | paste -sd' ' -)" "click handle_dialog"
b browser_click '{"target":"#c"}' >/dev/null; sleep 40; N="$(wc -l < "$TS")"; b browser_handle_dialog '{"accept":true}' >/dev/null; check "also when the answer takes 40 seconds" "$(tail -n "+$((N+1))" "$TS" | grep -c '__browser_click"')" "1"
for MS in 60 250; do N="$(grep -c browser_navigate "$TS")"; T0=$SECONDS; OUT="$(b browser_navigate "{\"url\":\"$D?$MS#soon\"}")"; sleep 0.5
  check "a page that opens a dialog $MS ms after loading is recorded" "$(( $(grep -c browser_navigate "$TS") - N ))" "1"; b browser_handle_dialog '{"accept":true}' >/dev/null; b browser_snapshot '{}' >/dev/null; check "and work goes on" "$?" 0; check "without a wait" "$(( SECONDS - T0 < 25 ))" "1"; done
kill_keeper() { kill -9 "$(jq -r .keeper.pid ".qa/runs/$RUN/browser-session-main.json")"; }
U0="$(node "$SK/driving-browser-qa/scripts/parse-session-log.js" "$(b session-log | jq -r .path)" | jq '[.[]|select(.code|startswith("unrecorded"))]|length')"
b browser_evaluate '{"function":"() => { confirm(\"left\"); }"}' >/dev/null; kill_keeper; b browser_snapshot '{}' >/dev/null; check "work goes on when the watcher is killed" "$?" 0; check "its folder is removed" "$(ls -d "$TMPDIR"/qa-dialogs-* | wc -l | tr -d ' ')" "1"
L="$(b session-log | jq -r .path)"; check "and the act it held is still ours" "$(node "$SK/driving-browser-qa/scripts/parse-session-log.js" "$L" | jq '[.[]|select(.code|startswith("unrecorded"))]|length')" "$U0"
L="$(b session-log | jq -r .path)"; check "every act is in the step log" "$(jq '[.steps[]|select(.command|startswith("click"))]|length' "$L")" "$(grep -c '__browser_click"' "$TS")"
check "and every answer, once" "$(jq '[.steps[]|select(.via=="dialogs")]|length' "$L")" "$(grep -c '__browser_handle_dialog"' "$TS")"
check "none of them is unrecorded" "$(node "$SK/driving-browser-qa/scripts/parse-session-log.js" "$L" | jq '[.[]|select(.code|startswith("unrecorded"))]|length')" "0"
cp "$L" steps.before; b browser_click '{"target":"#c"}' >/dev/null; b browser_handle_dialog '{"accept":true}' >/dev/null; b browser_handle_dialog '{"accept":true}' >/dev/null; b session-log >/dev/null; check "an answer to no dialog is not logged as an act" "$(jq '[.steps[]|select(.via=="dialogs")]|length' "$L")" "$(( $(jq '[.steps[]|select(.via=="dialogs")]|length' steps.before) + 1 ))"
b browser_click '{"target":"#c"}' >/dev/null; T0=$SECONDS; b browser_close '{}' >/dev/null; check "closing with a dialog open works at once" "$(( SECONDS - T0 < 20 ))" "1"; sleep 1
b browser_navigate "{\"url\":\"$D#plain\"}" >/dev/null; b browser_click '{"target":"#c"}' >/dev/null
kill_keeper; OUT="$(b browser_close '{}')"; contains "closing says what became of an act that waited" "$OUT" "not known whether browser_click"
check "no watcher is left behind" "$(ls -d "${TMPDIR:-/tmp}"/qa-dialogs-* 2>/dev/null | wc -l | tr -d ' ')" "0"
else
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
MUT0=0; mut() { node "$SK/driving-browser-qa/scripts/parse-session-log.js" "$(b session-log | jq -r .path)" | jq -r '[.[]|select(.mutating and .class!="human-path")]|length - '"$MUT0"; }
MUT0=1 # the browser lost above leaves one gap
check "own acts are all accounted for" "$(mut)" "0"
"$AB" --session "$S" click '#later' >/dev/null 2>&1; check "an act made around the command is caught" "$(mut)" "1"
b browser_navigate "{\"url\":\"$U/\"}" >/dev/null; REF="$(b browser_snapshot '{}' | grep -i password | grep -o 'ref=e[0-9]*' | head -1 | cut -d= -f2)"
cp .qa/runs/latest latest.keep; printf 'Live-F1le s3cret\n' > pw.txt; b browser_type "{\"target\":\"$REF\",\"textFile\":\"pw.txt\"}" >/dev/null; check "a password typed from a file" "$?" 0; b session-log >/dev/null
jq -cn '{tool_name:"Bash",tool_input:{command:"cat pw.txt"},tool_response:{stdout:"Live-F1le s3cret"}}' | bash "$ROOT/scripts/capture-hook.sh" >/dev/null 2>&1
check "a password from a file is in no run file" "$(cat .qa/runs/"$RUN"/*.json* | grep -c 'Live-F1le')" "0"
b browser_evaluate '{"function":"() => { alert(\"Live-F1le s3cret\"); }"}' >/dev/null; check "nor while a script that holds it waits for a dialog" "$(cat .qa/runs/"$RUN"/*.json* | grep -c 'Live-F1le')" "0"; b browser_handle_dialog '{"accept":true}' >/dev/null
check "typed password is in no run file" "$(cat .qa/runs/"$RUN"/*.json* | grep -c s3cr3t-typed)" "0"
b close-run >/dev/null

# someone's own browser: attach, work, leave it running
EXE="$(node -e 'console.log(require(process.argv[1]+"/scripts/browser/install.js").findChromium(process.env).path)' "$ROOT")"
"$EXE" --headless --no-sandbox --remote-debugging-port=0 --user-data-dir="$W/prof" "$U/two" >/dev/null 2>&1 & CHROME=$!
for _ in $(seq 25); do [[ -s "$W/prof/DevToolsActivePort" ]] && break; sleep 0.2; done
P="$(head -1 "$W/prof/DevToolsActivePort")"; cfg true ",\"drivers\":[{\"id\":\"mine\",\"cdpEndpoint\":\"http://127.0.0.1:$P\"}]"
b browser_navigate "{\"url\":\"$U/\"}" >/dev/null; check "works in the attached browser" "$(ev 'location.pathname')" '"/"'
b browser_navigate "{\"url\":\"$D\"}" >/dev/null; T0=$SECONDS; OUT="$(b browser_click '{"target":"#c"}')"; contains "a dialog in the attached browser is reported" "$OUT" "sure?"; b browser_handle_dialog '{"accept":true}' >/dev/null; check "and answered without the wait" "$(( SECONDS - T0 < 25 ))" "1"; check "with its answer" "$(ev 'document.querySelector("#o").textContent')" '"true"'
# with the step log off nothing waits, and the daemon itself answers
OUT="$(b close-run)"; not_contains "the attached session closes" "$OUT" "failed"; check "closing leaves that browser running" "$(curl -s "http://127.0.0.1:$P/json/version" | jq -r 'has("Browser")')" "true"

cfg false; b browser_navigate "{\"url\":\"$U/\"}" >/dev/null; b browser_click '{"target":"#ask"}' >/dev/null; b browser_handle_dialog '{"accept":true,"promptText":"Off"}' >/dev/null; check "a prompt with the step log off" "$(ev 'document.querySelector("#out").textContent')" '"Off"'
fi
echo; echo "browser-live [$PART]: $PASS passed, $FAIL failed"; [[ "$FAIL" -eq 0 ]]
