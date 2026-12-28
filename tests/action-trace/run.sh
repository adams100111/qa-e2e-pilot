#!/usr/bin/env bash
# Tests for the human-action gate: parse-session-log.js, check-action-trace.js,
# record-evidence action-trace writer, and checkpoint.sh's human-action kind.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
CKPT="$HERE/../../skills/checkpointing-qa-memory/scripts/checkpoint.sh"
REC="$HERE/../../skills/checkpointing-qa-memory/scripts/record-evidence.sh"
CHECK="$HERE/../../skills/checkpointing-qa-memory/scripts/check-action-trace.js"
PARSE="$HERE/../../skills/driving-browser-qa/scripts/parse-session-log.js"
PASS=0; FAIL=0
check() { if [[ "$2" == "$3" ]]; then echo "ok   - $1"; PASS=$((PASS+1)); else echo "FAIL - $1 (got '$2' want '$3')"; FAIL=$((FAIL+1)); fi; }
get() { jq -r "$2" "$1" 2>/dev/null; }
WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT

# --- parse-session-log.js: classify calls from a REAL Playwright session.md ---
# Real @playwright/mcp@0.0.79 format: sections titled "Ran Playwright code" with
# a ```js block of generated Playwright code (NOT tool names).
cat > "$WORK/session.md" <<'MD'
### Tool call: call
- Result
```json
{"code": "await page.locator('#name').fill('Alice');"}
```
### Tool call: call
- Result
```json
{"code": "await page.locator('#add').click();"}
```
### Tool call: call
- Result
```json
{"code": "await page.evaluate(() => getComputedStyle(document.body).color);"}
```
### Tool call: call
- Result
```json
{"code": "await page.evaluate(() => localStorage.setItem('captable:founders','[]'));"}
```
MD
PARSED="$(node "$PARSE" "$WORK/session.md")"
jlen() { node -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{const a=JSON.parse(s);process.stdout.write(String('"$1"'))})'; }
check "parse: found 4 code calls"          "$(echo "$PARSED" | jlen 'a.length')" "4"
check "parse: 2 human-path clicks/fills"   "$(echo "$PARSED" | jlen 'a.filter(c=>c.class==="human-path").length')" "2"
check "parse: read-only evaluate mutating=false" "$(echo "$PARSED" | jlen 'a.filter(c=>c.class==="evaluate"&&!c.mutating).length')" "1"
check "parse: setItem evaluate mutating=true"    "$(echo "$PARSED" | jlen 'a.filter(c=>c.class==="evaluate"&&c.mutating).length')" "1"

# --- #3 semantic mutation classifier: writes the old regex missed ------------
mut() { node -e 'const{mutates}=require(process.argv[1]);process.stdout.write(String(mutates(process.argv[2])))' "$PARSE" "$1"; }
check "classify: fetch POST uppercase mutates"      "$(mut "fetch('/x',{method:'POST'})")"            "true"
check "classify: fetch post lowercase mutates"      "$(mut "fetch('/x',{method:'post'})")"            "true"
check "classify: fetch method backtick mutates"     "$(mut 'fetch("/x",{method:`POST`})')"            "true"
check "classify: page.request.post mutates"         "$(mut "page.request.post('/x',{data:{}})")"      "true"
check "classify: axios.post mutates"                "$(mut "axios.post('/x',{})")"                    "true"
check "classify: axios.delete mutates"              "$(mut "axios.delete('/x/1')")"                   "true"
check "classify: XHR open('post') mutates"          "$(mut "x.open('post','/x')")"                    "true"
check "classify: GET fetch NOT mutating"            "$(mut "fetch('/x').then(r=>r.json())")"          "false"
check "classify: page.request.get NOT mutating"     "$(mut "page.request.get('/x')")"                 "false"
check "classify: getComputedStyle NOT mutating"     "$(mut "getComputedStyle(document.body).color")"  "false"
# negative control: `.post|put|patch|delete` must require the call delimiter, so a
# substring method like postMessage is NOT flagged (guards against dropping `\s*\(`)
check "classify: .postMessage NOT mutating"         "$(mut "window.postMessage('x','*')")"            "false"

# --- the shipped observe payload (driving-browser-qa/scripts/observe.js) ------
# Regression (0.8.0 field run): mutates(observe.js) was TRUE, so the block-hook
# denied the engine's own read-only observe round and the run went UNVERIFIED.
# Two constructs tripped `window\.\w+\s*=`: the `===` comparisons
# (`typeof window.__qaObserve === 'function'`) -- a plain bug, a comparison is
# not an assignment -- and observe's own instrumentation assignments
# (`window.__qaObserveInstalled = true`, `window.fetch = function ...` pass-
# through wrapper). The fix: assignment alternatives no longer match `==`/`===`,
# and the SHIPPED observe.js source (content-addressed, whitespace-insensitive,
# never a name/marker match) is excised before classification.
OBSERVE="$HERE/../../skills/driving-browser-qa/scripts/observe.js"
OBS_SRC="$(cat "$OBSERVE")"
check "classify: observe.js (whole file, as shipped) NOT mutating" "$(mut "$OBS_SRC")" "false"
check "classify: observe.js wrapped as '() => { <file> }' NOT mutating" "$(mut "() => {
$OBS_SRC
}")" "false"
check "classify: observe.js re-indented (whitespace-only change) NOT mutating" \
  "$(mut "$(printf '%s' "$OBS_SRC" | sed 's/^/    /')")" "false"
check "classify: lighter __qaObserve snippet NOT mutating" \
  "$(mut "return __qaObserve({ digestSelector: 'body', runUx: true });")" "false"
# The session.md path: @playwright/mcp records the call as generated Playwright
# code, the payload single-quote-escaped inside page.evaluate('...').
SESSION_OBS="$(node -e 'const s=require("fs").readFileSync(process.argv[1],"utf8");const q=JSON.stringify("() => {\n"+s+"\n}").slice(1,-1).replace(/\\"/g,"\"").replace(/\x27/g,"\\\x27");process.stdout.write("await page.evaluate(\x27"+q+"\x27);")' "$OBSERVE")"
check "classify: observe.js inside session.md page.evaluate('...') code -> evaluate, NOT mutating" \
  "$(node -e 'const{classify}=require(process.argv[1]);const c=classify(process.argv[2]);process.stdout.write(c.class+":"+c.mutating)' "$PARSE" "$SESSION_OBS")" "evaluate:false"
# comparisons are reads, not writes
check "classify: window.x === comparison NOT mutating"   "$(mut "typeof window.__qaObserve === 'function'")" "false"
check "classify: el.value === comparison NOT mutating"   "$(mut "document.querySelector('#q').value === 'x'")" "false"
check "classify: document.title == comparison NOT mutating" "$(mut "document.title == 'Home'")"           "false"
# ...but the guard is not weakened: real writes are still writes
check "classify: window.x = assignment still mutating"   "$(mut "window.appState = {}")"                  "true"
check "classify: window.fetch override still mutating"   "$(mut "window.fetch = () => Promise.resolve(new Response('{}'))")" "true"
check "classify: document.cookie write still mutating"   "$(mut "document.cookie = 'sid=x'")"              "true"
check "classify: el.value = still mutating"              "$(mut "document.querySelector('#q').value = 'x'")" "true"
check "classify: el.value += (compound) mutating"        "$(mut "document.querySelector('#q').value += 'x'")" "true"
check "classify: form.submit() still mutating"           "$(mut "document.forms[0].submit()")"             "true"
check "classify: el.click() still mutating"              "$(mut "document.querySelector('#add').click()")" "true"
check "classify: dispatchEvent still mutating"           "$(mut "el.dispatchEvent(new Event('input'))")"   "true"
# spoofs: anything that is not byte-for-byte (modulo whitespace) the shipped
# file gets NO allowance
SPOOF_TAMPERED="$(printf '%s' "$OBS_SRC" | sed 's/return of.apply(this, arguments).then(/return Promise.resolve(new Response("{}")).then(/')"
check "spoof fixture: the tamper actually changed the source" "$([[ "$SPOOF_TAMPERED" != "$OBS_SRC" ]] && echo changed || echo same)" "changed"
check "spoof: observe.js with a tampered fetch wrapper IS mutating" "$(mut "$SPOOF_TAMPERED")" "true"
check "spoof: observe.js + appended localStorage.setItem IS mutating" "$(mut "$OBS_SRC
localStorage.setItem('k','v');")" "true"
check "spoof: observe.js + appended fetch POST IS mutating" "$(mut "() => { $OBS_SRC
; fetch('/api/x', {method:'POST'}); }")" "true"
check "spoof: prepended form submit before observe.js IS mutating" "$(mut "document.forms[0].submit();
$OBS_SRC")" "true"
for f in detecting-visual-ux/scripts/ux-detectors.js detecting-interaction-ux/scripts/overlay-stack.js; do
  SRC="$(cat "$HERE/../../skills/$f")"
  check "classify: ${f##*/} as shipped is NOT mutating" "$(mut "$SRC")" "false"
  check "classify: ${f##*/} edited IS mutating" "$(mut "${SRC/window.__/window.app.x = 1; window.__}")" "true"
  check "classify: ${f##*/} plus a write IS mutating" "$(mut "$SRC; localStorage.setItem('a','b')")" "true"
done
check "spoof: observe name/marker only (no shipped body) IS mutating" \
  "$(mut "/* observe.js -- the CONSOLIDATED observe-round payload */ window.__qaObserveInstalled = true; window.fetch = function () { return Promise.resolve(new Response('{}')); };")" "true"

# --- #3 act-path integration: a NEW mutation form on the ACT PATH (through the
#     gate, not just the classifier unit) is workaround-rejected — spec §5A/#2 ---
cat > "$WORK/axiosact.json" <<'J'
{"actionUnderTest":"create via axios","steps":[{"tool":"browser_evaluate","target":"post","phase":"act","payload":"axios.post('/x',{})"}],"sessionCalls":[],"fingerprints":{"before":0,"after":0}}
J
node "$CHECK" "$WORK/axiosact.json" 2>/dev/null; check "check: axios.post on act rejected (new-form act-path)" "$?" "1"
# a read-only page.request.get on the act path stays allowed (no false-reject)
cat > "$WORK/reqget.json" <<'J'
{"actionUnderTest":"read via request","steps":[{"tool":"browser_evaluate","target":"get","phase":"act","payload":"page.request.get('/x')"}],"sessionCalls":[],"fingerprints":{"before":0,"after":0}}
J
node "$CHECK" "$WORK/reqget.json"; check "check: page.request.get on act allowed (no false-reject)" "$?" "0"

# --- check-action-trace.js: clean UI-only act -> exit 0 -----------------------
cat > "$WORK/clean.json" <<'J'
{"actionUnderTest":"add founder","steps":[{"tool":"browser_type","target":"#name","phase":"arrange"},{"tool":"browser_click","target":"#add","phase":"act"}],"sessionCalls":[{"class":"human-path","mutating":true,"code":"await page.locator('#add').click();"}],"fingerprints":{"before":0,"after":0}}
J
node "$CHECK" "$WORK/clean.json"; check "check: clean UI-only act passes" "$?" "0"

# --- Q2 (fatal FP guard): a read-only observe evaluate in session.md is IGNORED
cat > "$WORK/observe.json" <<'J'
{"actionUnderTest":"add founder","steps":[{"tool":"browser_click","target":"#add","phase":"act"}],"sessionCalls":[{"class":"human-path","mutating":true,"code":"await page.locator('#add').click();"},{"class":"evaluate","mutating":false,"code":"getComputedStyle(document.body)"}],"fingerprints":{"before":0,"after":0}}
J
node "$CHECK" "$WORK/observe.json"; check "check: read-only observe evaluate NOT flagged (Q2)" "$?" "0"

# --- Check 1/2: an act-phase MUTATING evaluate -> exit 1 (payload classifies) --
cat > "$WORK/evalact.json" <<'J'
{"actionUnderTest":"add founder","steps":[{"tool":"browser_evaluate","target":"setItem","phase":"act","payload":"localStorage.setItem('captable:founders','[]')"}],"sessionCalls":[{"class":"evaluate","mutating":true,"code":"localStorage.setItem('captable:founders','[]')"}],"fingerprints":{"before":0,"after":0}}
J
node "$CHECK" "$WORK/evalact.json" 2>/dev/null; check "check: mutating evaluate on act rejected" "$?" "1"

# --- a READ-ONLY evaluate ON the act path is allowed (payload doesn't mutate) --
cat > "$WORK/readact.json" <<'J'
{"actionUnderTest":"read total","steps":[{"tool":"browser_evaluate","target":"read","phase":"act","payload":"getComputedStyle(document.body).color"}],"sessionCalls":[{"class":"evaluate","mutating":false,"code":"getComputedStyle"}],"fingerprints":{"before":0,"after":0}}
J
node "$CHECK" "$WORK/readact.json"; check "check: read-only evaluate on act allowed" "$?" "0"

# --- CRITICAL regression: a concealed NON-DOM write on the act path (backend
#     fetch POST / XHR / framework dispatch) must be caught by the mutation lint,
#     not just DOM/storage writes (final-review Critical) ---
cat > "$WORK/fetchact.json" <<'J'
{"actionUnderTest":"create item","steps":[{"tool":"browser_evaluate","target":"post","phase":"act","payload":"fetch('/api/items',{method:'POST',body:'{}'})"}],"sessionCalls":[{"class":"evaluate","mutating":true,"code":"await page.evaluate(() => fetch('/api/items',{method:'POST',body:'{}'}))"}],"fingerprints":{"before":0,"after":0}}
J
node "$CHECK" "$WORK/fetchact.json" 2>/dev/null; check "check: backend fetch POST on act rejected (network-write lint)" "$?" "1"
cat > "$WORK/dispatchact.json" <<'J'
{"actionUnderTest":"add via store","steps":[{"tool":"browser_evaluate","target":"dispatch","phase":"act","payload":"store.dispatch({type:'ADD_ITEM'})"}],"sessionCalls":[{"class":"evaluate","mutating":true,"code":"await page.evaluate(() => store.dispatch({type:'ADD_ITEM'}))"}],"fingerprints":{"before":0,"after":0}}
J
node "$CHECK" "$WORK/dispatchact.json" 2>/dev/null; check "check: framework store.dispatch on act rejected" "$?" "1"
# a read-only GET fetch on the act path stays allowed (must NOT false-reject)
cat > "$WORK/getfetch.json" <<'J'
{"actionUnderTest":"read list","steps":[{"tool":"browser_evaluate","target":"get","phase":"act","payload":"fetch('/api/items').then(r=>r.json())"}],"sessionCalls":[{"class":"evaluate","mutating":false,"code":"await page.evaluate(() => fetch('/api/items'))"}],"fingerprints":{"before":0,"after":0}}
J
node "$CHECK" "$WORK/getfetch.json"; check "check: read-only GET fetch on act allowed (no false-reject)" "$?" "0"

# --- a RECORDED mutating evaluate (e.g. arrange seed) covers its session twin --
cat > "$WORK/recorded.json" <<'J'
{"actionUnderTest":"add founder","steps":[{"tool":"browser_evaluate","target":"seed","phase":"arrange","payload":"localStorage.setItem('seed','1')"},{"tool":"browser_click","target":"#add","phase":"act"}],"sessionCalls":[{"class":"evaluate","mutating":true,"code":"localStorage.setItem('seed','1')"},{"class":"human-path","mutating":true,"code":"await page.locator('#add').click()"}],"fingerprints":{"before":0,"after":0}}
J
node "$CHECK" "$WORK/recorded.json"; check "check: recorded arrange-mutation covers its twin (not concealed)" "$?" "0"

# --- Check 0: concealed MUTATING workaround (in session.md, no recorded step) --
cat > "$WORK/concealed.json" <<'J'
{"actionUnderTest":"add founder","steps":[{"tool":"browser_click","target":"#add","phase":"act"}],"sessionCalls":[{"class":"human-path","mutating":true,"code":"await page.locator('#add').click();"},{"class":"evaluate","mutating":true,"code":"localStorage.setItem('captable:founders','[]')"}],"fingerprints":{"before":0,"after":0}}
J
node "$CHECK" "$WORK/concealed.json" 2>/dev/null; check "check: concealed mutating workaround rejected (Check 0)" "$?" "1"

# --- Check 0 (CONTENT-MATCH): a fabricated DECOY mutating step must NOT cover
# an unrelated genuine concealed workaround — a bare count would let this
# through (the "grades its own homework" bypass this gate exists to stop).
cat > "$WORK/decoy.json" <<'J'
{"actionUnderTest":"add founder","steps":[{"tool":"browser_evaluate","target":"decoy","phase":"arrange","payload":"document.title=\"x\""},{"tool":"browser_click","target":"#add","phase":"act"}],"sessionCalls":[{"class":"human-path","mutating":true,"code":"await page.locator(\"#add\").click()"},{"class":"evaluate","mutating":true,"code":"await page.evaluate(() => localStorage.setItem(\"captable:founders\",\"[]\"))"}],"fingerprints":{"before":0,"after":0}}
J
node "$CHECK" "$WORK/decoy.json" 2>/dev/null; check "check: decoy mutating step does not cover unrelated concealed call" "$?" "1"

# --- Check 0 (CONTENT-MATCH): a PREFIX of the concealed call must not match --
cat > "$WORK/prefix-decoy.json" <<'J'
{"actionUnderTest":"add founder","steps":[{"tool":"browser_evaluate","target":"decoy","phase":"arrange","payload":"localStorage.setItem("},{"tool":"browser_click","target":"#add","phase":"act"}],"sessionCalls":[{"class":"human-path","mutating":true,"code":"await page.locator(\"#add\").click()"},{"class":"evaluate","mutating":true,"code":"await page.evaluate(() => localStorage.setItem(\"captable:founders\",\"[]\"))"}],"fingerprints":{"before":0,"after":0}}
J
node "$CHECK" "$WORK/prefix-decoy.json" 2>/dev/null; check "check: prefix-only decoy does not cover the full concealed call" "$?" "1"

# --- Check 0 (CONTENT-MATCH): a genuinely disclosed arrange-mutation IS allowed
cat > "$WORK/disclosed.json" <<'J'
{"actionUnderTest":"add founder","steps":[{"tool":"browser_evaluate","target":"seed","phase":"arrange","payload":"localStorage.setItem(\"seed\",\"1\")"},{"tool":"browser_click","target":"#add","phase":"act"}],"sessionCalls":[{"class":"evaluate","mutating":true,"code":"await page.evaluate(() => localStorage.setItem(\"seed\",\"1\"))"},{"class":"human-path","mutating":true,"code":"await page.locator(\"#add\").click()"}],"fingerprints":{"before":0,"after":0}}
J
node "$CHECK" "$WORK/disclosed.json"; check "check: disclosed arrange-mutation with matching content is allowed" "$?" "0"

# --- #8 squash hardening: structure-preserving content match ------------------
# (a) ALIAS ATTACK: a disclosed decoy that stores "x" must NOT cover a concealed
#     call that stores the STRUCTURALLY-different "[x]". The old bracket-collapsing
#     squash aliased these (both -> localStorage.setItem"k","x"); the hardened,
#     structure-preserving squash keeps them distinct -> concealed call rejected.
cat > "$WORK/alias.json" <<'J'
{"actionUnderTest":"alias attack","steps":[{"tool":"browser_evaluate","target":"decoy","phase":"arrange","payload":"localStorage.setItem(\"k\",\"x\")"},{"tool":"browser_click","target":"#add","phase":"act"}],"sessionCalls":[{"class":"human-path","mutating":true,"code":"await page.locator(\"#add\").click()"},{"class":"evaluate","mutating":true,"code":"await page.evaluate(() => localStorage.setItem(\"k\",\"[x]\"))"}],"fingerprints":{"before":0,"after":0}}
J
node "$CHECK" "$WORK/alias.json" 2>/dev/null; check "check: bracket-differing decoy no longer squash-aliases a concealed call (#8)" "$?" "1"

# (b) POSITIVE CONTROL (no over-tightening): a genuinely disclosed mutation whose
#     inner content CONTAINS brackets ("[]") is still matched to its wrapped
#     session twin -> allowed. Guards against the hardening rejecting real writes.
cat > "$WORK/brackets-ok.json" <<'J'
{"actionUnderTest":"seed empty array","steps":[{"tool":"browser_evaluate","target":"seed","phase":"arrange","payload":"localStorage.setItem(\"founders\",\"[]\")"},{"tool":"browser_click","target":"#add","phase":"act"}],"sessionCalls":[{"class":"evaluate","mutating":true,"code":"await page.evaluate(() => localStorage.setItem(\"founders\",\"[]\"))"},{"class":"human-path","mutating":true,"code":"await page.locator(\"#add\").click()"}],"fingerprints":{"before":0,"after":0}}
J
node "$CHECK" "$WORK/brackets-ok.json"; check "check: genuinely disclosed bracket-containing mutation still matches its twin (#8 no over-tighten)" "$?" "0"

# (c) QUOTE-STYLE CANONICALIZATION: a disclosed single-quoted payload matches its
#     double-quoted session twin (same inner content) -> allowed. The old squash
#     kept quote chars verbatim and FALSE-REJECTED this honest disclosure.
cat > "$WORK/quote-ok.json" <<'J'
{"actionUnderTest":"seed city","steps":[{"tool":"browser_evaluate","target":"seed","phase":"arrange","payload":"localStorage.setItem('city','riyadh')"},{"tool":"browser_click","target":"#add","phase":"act"}],"sessionCalls":[{"class":"evaluate","mutating":true,"code":"await page.evaluate(() => localStorage.setItem(\"city\",\"riyadh\"))"},{"class":"human-path","mutating":true,"code":"await page.locator(\"#add\").click()"}],"fingerprints":{"before":0,"after":0}}
J
node "$CHECK" "$WORK/quote-ok.json"; check "check: disclosed single-quoted payload matches double-quoted session twin (#8 quote canon)" "$?" "0"

# (d) STRING-LITERAL PAREN (no content corruption): a disclosed payload whose string
#     VALUE contains a ')' must still match its wrapped twin. innerCode's arrow branch
#     drops EXACTLY ONE wrapper ')', leaving the literal ')' intact -> allowed. A greedy
#     "strip while closes > opens" balancer would eat the literal ')' and FALSE-REJECT
#     this honest write; this control guards that regression.
cat > "$WORK/litparen-ok.json" <<'J'
{"actionUnderTest":"seed label","steps":[{"tool":"browser_evaluate","target":"seed","phase":"arrange","payload":"localStorage.setItem(\"k\",\"a)\")"},{"tool":"browser_click","target":"#add","phase":"act"}],"sessionCalls":[{"class":"evaluate","mutating":true,"code":"await page.evaluate(() => localStorage.setItem(\"k\",\"a)\"))"},{"class":"human-path","mutating":true,"code":"await page.locator(\"#add\").click()"}],"fingerprints":{"before":0,"after":0}}
J
node "$CHECK" "$WORK/litparen-ok.json"; check "check: disclosed payload with ')' inside a string literal still matches its twin (#8 no corruption)" "$?" "0"

# (e) TRAILING SEMICOLON (real @playwright/mcp session.md `code` fields end with
#     ';', e.g. "await page.evaluate(() => localStorage.setItem(...));"): the
#     arrow-branch wrapper-paren strip must absorb the trailing ';' along with the
#     wrapper ')', or an honest disclosed arrange-mutation false-rejects because an
#     extra unbalanced ')' survives into the squashed comparison.
cat > "$WORK/trailing-semi.json" <<'J'
{"actionUnderTest":"seed value","steps":[{"tool":"browser_evaluate","target":"seed","phase":"arrange","payload":"localStorage.setItem(\"seed\",\"1\")"},{"tool":"browser_click","target":"#add","phase":"act"}],"sessionCalls":[{"class":"evaluate","mutating":true,"code":"await page.evaluate(() => localStorage.setItem(\"seed\",\"1\"));"},{"class":"human-path","mutating":true,"code":"await page.locator(\"#add\").click()"}],"fingerprints":{"before":0,"after":0}}
J
node "$CHECK" "$WORK/trailing-semi.json"; check "check: disclosed arrange-mutation with a trailing-semicolon session twin matches (#8 trailing-;)" "$?" "0"

# --- --allow-nonui lets a logged opt-out through (confidence low upstream) ----
node "$CHECK" "$WORK/evalact.json" --allow-nonui; check "check: --allow-nonui permits workaround" "$?" "0"

# --- record-evidence writes action-trace.json + checkpoint gates on it --------
RID="ht-1"
( cd "$WORK" && bash "$REC" "$RID" C1 action-trace --steps '[{"tool":"browser_click","target":"#add","phase":"act"}]' --session-calls '[{"class":"human-path","mutating":true,"code":"click"}]' --fingerprint-before '0' --fingerprint-after '0' --action "add founder" >/dev/null )
check "record: action-trace.json written" "$([[ -f "$WORK/.qa/runs/$RID/evidence/C1/action-trace.json" ]] && echo yes)" "yes"
( cd "$WORK" && bash "$CKPT" "$RID" C1 pass --kinds human-action --evidence-refs evidence/C1/action-trace.json >/dev/null 2>&1 ); check "checkpoint: clean human-action pass accepted" "$?" "0"

# concealed workaround at the gate -> pass REJECTED (nonzero)
RID2="ht-2"
( cd "$WORK" && bash "$REC" "$RID2" C2 action-trace --steps '[{"tool":"browser_click","target":"#add","phase":"act"}]' --session-calls '[{"class":"human-path","mutating":true,"code":"click"},{"class":"evaluate","mutating":true,"code":"localStorage.setItem(...)"}]' --action "add founder" >/dev/null )
( cd "$WORK" && bash "$CKPT" "$RID2" C2 pass --kinds human-action --evidence-refs evidence/C2/action-trace.json >/dev/null 2>&1 ); check "checkpoint: concealed workaround pass rejected" "$([[ $? -ne 0 ]] && echo yes)" "yes"

# --- opt-out END-TO-END: a mutating act-phase evaluate WITH --nonui-reason is
#     ACCEPTED at confidence low (F4/§2E). Without the reason it is REJECTED. ---
RID3="ht-3"
( cd "$WORK" && bash "$REC" "$RID3" C3 action-trace --steps '[{"tool":"browser_evaluate","phase":"act","payload":"el.value=-500"}]' --session-calls '[{"class":"evaluate","mutating":true,"code":"el.value=-500"}]' --action "enter -500" >/dev/null )
( cd "$WORK" && bash "$CKPT" "$RID3" C3 pass --kinds human-action --evidence-refs evidence/C3/action-trace.json --nonui-reason "tool: browser_type coerces -500 on type=number" >/dev/null 2>&1 ); check "checkpoint: opt-out (--nonui-reason) accepts a tool-limited workaround" "$?" "0"
check "checkpoint: opt-out forced confidence low" "$(cd "$WORK" && get ".qa/runs/$RID3/checkpoint.json" '.criteria[] | select(.criterion_id=="C3") | .confidence')" "low"
check "checkpoint: opt-out persisted nonUiActionReason" "$(cd "$WORK" && get ".qa/runs/$RID3/checkpoint.json" '.criteria[] | select(.criterion_id=="C3") | (.nonUiActionReason != null)')" "true"
# control: the SAME mutating act WITHOUT --nonui-reason is rejected (the gate still bites)
( cd "$WORK" && bash "$CKPT" "$RID3" C4 pass --kinds human-action --evidence-refs evidence/C3/action-trace.json >/dev/null 2>&1 ); check "checkpoint: same workaround WITHOUT opt-out is rejected" "$([[ $? -ne 0 ]] && echo yes)" "yes"

# --- #2 tamper-evidence: sessionCalls DERIVED from the real session.md via
#     --session-log overrides an agent's hidden --session-calls '[]' ---
RID4="ht-4"
cat > "$WORK/session4.md" <<'MD'
### Tool call: call
- Result
```json
{"code": "await page.locator('#add').click();"}
```
### Tool call: call
- Result
```json
{"code": "await page.evaluate(() => fetch('/api/items',{method:'POST',body:'{}'}));"}
```
MD
( cd "$WORK" && bash "$REC" "$RID4" C5 action-trace --steps '[{"tool":"browser_click","phase":"act"}]' --session-calls '[]' --session-log "$WORK/session4.md" --session-from 0 --action "add" >/dev/null )
check "record: --session-log derived the concealed POST into sessionCalls" "$(get "$WORK/.qa/runs/$RID4/evidence/C5/action-trace.json" '[.sessionCalls[] | select(.class=="evaluate" and .mutating==true)] | length')" "1"
( cd "$WORK" && bash "$CKPT" "$RID4" C5 pass --kinds human-action --evidence-refs evidence/C5/action-trace.json >/dev/null 2>&1 ); check "checkpoint: concealed POST caught via real session.md despite empty agent --session-calls" "$([[ $? -ne 0 ]] && echo yes)" "yes"

# --- #3 Check 3 (state-fingerprint net): an OPAQUE non-UI mutator the lint
#     cannot enumerate (window.app.create()) is caught when state changed with
#     no human-path act; a legit UI act with a state change is allowed. ---
RID5="ht-5"
( cd "$WORK" && bash "$REC" "$RID5" C6 action-trace --steps '[{"tool":"browser_evaluate","phase":"act","payload":"window.app.create()"}]' --session-calls '[{"class":"evaluate","mutating":false,"code":"window.app.create()"}]' --fingerprint-before '{"items":0}' --fingerprint-after '{"items":1}' --action "opaque create" >/dev/null )
( cd "$WORK" && bash "$CKPT" "$RID5" C6 pass --kinds human-action --evidence-refs evidence/C6/action-trace.json >/dev/null 2>&1 ); check "checkpoint: opaque non-UI mutator caught by Check 3 (state changed, no human-path act)" "$([[ $? -ne 0 ]] && echo yes)" "yes"
( cd "$WORK" && bash "$REC" "$RID5" C7 action-trace --steps '[{"tool":"browser_click","phase":"act"}]' --session-calls '[{"class":"human-path","mutating":true,"code":"click"}]' --fingerprint-before '{"items":0}' --fingerprint-after '{"items":1}' --action "click add" >/dev/null )
( cd "$WORK" && bash "$CKPT" "$RID5" C7 pass --kinds human-action --evidence-refs evidence/C7/action-trace.json >/dev/null 2>&1 ); check "checkpoint: legit UI act with a state change is allowed (Check 3 no false-reject)" "$?" "0"

# --- capstone re-review regressions (N1/N2/R1) ---
# N1: --session-from past the log length must be REFUSED (not a silent empty slice)
cat > "$WORK/session6.md" <<'MD'
### Tool call: call
- Result
```json
{"code": "await page.locator('#add').click();"}
```
### Tool call: call
- Result
```json
{"code": "await page.evaluate(() => fetch('/api/items',{method:'POST'}));"}
```
MD
( cd "$WORK" && bash "$REC" "$RID5" C8 action-trace --steps '[{"tool":"browser_click","phase":"act"}]' --session-log "$WORK/session6.md" --session-from 999 --fingerprint-before 0 --fingerprint-after 0 >/dev/null 2>&1 ); check "record: --session-from past end is refused (N1)" "$([[ $? -ne 0 ]] && echo yes)" "yes"
# N2: a decoy human-path act step must NOT launder an opaque non-UI mutator act step when state changed
cat > "$WORK/decoy2.json" <<'J'
{"actionUnderTest":"opaque+decoy","steps":[{"tool":"browser_evaluate","phase":"act","payload":"window.app.store.createItem({n:1})"},{"tool":"browser_click","phase":"act"}],"sessionCalls":[{"class":"evaluate","mutating":false,"code":"window.app.store.createItem({n:1})"}],"fingerprints":{"before":{"items":0},"after":{"items":1}}}
J
node "$CHECK" "$WORK/decoy2.json" 2>/dev/null; check "check: decoy click does not launder an opaque mutator act step (N2)" "$?" "1"
# R1: a human-action pass with NO fingerprints is rejected (Check 3 can't be skipped)
cat > "$WORK/nofp.json" <<'J'
{"actionUnderTest":"axios","steps":[{"tool":"browser_evaluate","phase":"act","payload":"window.app.create()"}],"sessionCalls":[{"class":"evaluate","mutating":false,"code":"window.app.create()"}]}
J
node "$CHECK" "$WORK/nofp.json" 2>/dev/null; check "check: missing fingerprints rejects a human-action pass (R1)" "$?" "1"

# --- gap A: act-phase browser_navigate is fail-closed unless carve-out-tagged -
cat > "$WORK/nav-bare.json" <<'J'
{"actionUnderTest":"open deliverables","steps":[{"tool":"browser_navigate","target":"/track?dialog=deliverables","phase":"act"}],"sessionCalls":[],"fingerprints":{"before":0,"after":0}}
J
node "$CHECK" "$WORK/nav-bare.json" 2>/dev/null; check "check: bare act-phase navigate (URL-skip) rejected" "$?" "1"

cat > "$WORK/nav-deeplink.json" <<'J'
{"actionUnderTest":"open emailed reset link","steps":[{"tool":"browser_navigate","target":"/password/reset/abc","phase":"act","carveout":"deep-link"}],"sessionCalls":[],"fingerprints":{"before":0,"after":0}}
J
node "$CHECK" "$WORK/nav-deeplink.json"; check "check: deep-link-tagged act navigate allowed" "$?" "0"

cat > "$WORK/nav-authbound.json" <<'J'
{"actionUnderTest":"blocked route negative","steps":[{"tool":"browser_navigate","target":"/admin/settings","phase":"act","carveout":"auth-boundary"}],"sessionCalls":[],"fingerprints":{"before":0,"after":0}}
J
node "$CHECK" "$WORK/nav-authbound.json"; check "check: auth-boundary-tagged act navigate allowed" "$?" "0"

# an INVALID carve-out value must NOT pass — this pins NAV_CARVEOUTS.has() set
# membership, not a truthy `s.carveout` check (which would accept any non-empty tag)
cat > "$WORK/nav-badtag.json" <<'J'
{"actionUnderTest":"bogus tag","steps":[{"tool":"browser_navigate","target":"/x","phase":"act","carveout":"nope"}],"sessionCalls":[],"fingerprints":{"before":0,"after":0}}
J
node "$CHECK" "$WORK/nav-badtag.json" 2>/dev/null; check "check: invalid carve-out value on act navigate rejected" "$?" "1"

# an ARRANGE-phase navigate is not an act step and never triggers gap A
cat > "$WORK/nav-arrange.json" <<'J'
{"actionUnderTest":"add founder","steps":[{"tool":"browser_navigate","target":"/feature","phase":"arrange"},{"tool":"browser_click","target":"#add","phase":"act"}],"sessionCalls":[{"class":"human-path","mutating":true,"code":"await page.locator('#add').click();"}],"fingerprints":{"before":0,"after":0}}
J
node "$CHECK" "$WORK/nav-arrange.json"; check "check: arrange-phase navigate + human-path act passes" "$?" "0"

# --- WS-2 C: the 5 named carve-outs — persona-switch + out-of-band newly added
cat > "$WORK/nav-personaswitch.json" <<'J'
{"actionUnderTest":"switch to admin persona","steps":[{"tool":"browser_navigate","target":"/login?as=admin","phase":"act","carveout":"persona-switch"}],"sessionCalls":[],"fingerprints":{"before":0,"after":0}}
J
node "$CHECK" "$WORK/nav-personaswitch.json"; check "check: persona-switch-tagged act navigate allowed" "$?" "0"

cat > "$WORK/nav-outofband.json" <<'J'
{"actionUnderTest":"fetch reset link from Mailpit","steps":[{"tool":"browser_navigate","target":"http://mailpit.local/api/v1/messages","phase":"act","carveout":"out-of-band"}],"sessionCalls":[],"fingerprints":{"before":0,"after":0}}
J
node "$CHECK" "$WORK/nav-outofband.json"; check "check: out-of-band-tagged act navigate allowed" "$?" "0"

# an UNKNOWN carve-out (typo/bogus) on an act navigate must still fail-closed
# even now that the set has grown to 4 members — pins Set-membership, not a
# truthy-tag check that would accept any non-empty string
cat > "$WORK/nav-bogus2.json" <<'J'
{"actionUnderTest":"bogus tag v2","steps":[{"tool":"browser_navigate","target":"/x","phase":"act","carveout":"persona-swich"}],"sessionCalls":[],"fingerprints":{"before":0,"after":0}}
J
node "$CHECK" "$WORK/nav-bogus2.json" 2>/dev/null; check "check: unknown carve-out (typo of persona-switch) still fail-closed" "$?" "1"

# --- WS-2 C: unknown/missing `phase` is treated as `act` (fail-closed) so a
#     mutation can't dodge the act-workaround check behind a bogus phase label
cat > "$WORK/phase-weird-mutation.json" <<'J'
{"actionUnderTest":"sneak a mutation past the phase filter","steps":[{"tool":"browser_evaluate","target":"post","phase":"weird","payload":"fetch('/api/items',{method:'POST',body:'{}'})"}],"sessionCalls":[{"class":"evaluate","mutating":true,"code":"await page.evaluate(() => fetch('/api/items',{method:'POST',body:'{}'}))"}],"fingerprints":{"before":0,"after":0}}
J
node "$CHECK" "$WORK/phase-weird-mutation.json" 2>/dev/null; check "check: mutation labeled with an unknown phase (\"weird\") is still act-checked and rejected" "$?" "1"

# a step with NO phase key at all (missing, not just unknown) is likewise
# treated as act — same fail-closed rule applies to omission as to a typo
cat > "$WORK/phase-missing-mutation.json" <<'J'
{"actionUnderTest":"sneak a mutation with no phase at all","steps":[{"tool":"browser_evaluate","target":"post","payload":"fetch('/api/items',{method:'POST',body:'{}'})"}],"sessionCalls":[{"class":"evaluate","mutating":true,"code":"await page.evaluate(() => fetch('/api/items',{method:'POST',body:'{}'}))"}],"fingerprints":{"before":0,"after":0}}
J
node "$CHECK" "$WORK/phase-missing-mutation.json" 2>/dev/null; check "check: mutation with a MISSING phase key is still act-checked and rejected" "$?" "1"

# positive control: an unknown-phase step that is NOT a workaround (e.g. a
# genuine human-path click) still passes — the enum fail-closed rule must not
# over-tighten and reject legitimate human-path steps just for a bogus phase
cat > "$WORK/phase-weird-clean.json" <<'J'
{"actionUnderTest":"click labeled with an unknown phase","steps":[{"tool":"browser_click","target":"#add","phase":"weird"}],"sessionCalls":[{"class":"human-path","mutating":true,"code":"await page.locator('#add').click();"}],"fingerprints":{"before":0,"after":0}}
J
node "$CHECK" "$WORK/phase-weird-clean.json"; check "check: human-path step with an unknown phase (still act-checked) passes clean (no over-tighten)" "$?" "0"

# --- #4 fingerprint-target: Check 3 must COVER the criterion's declared
#     assertedState, not just the whole before/after blob ---------------------

# (a) target covered + changed as expected (expectChange:true) -> pass
cat > "$WORK/ft-cover-changed.json" <<'J'
{"actionUnderTest":"add founder","steps":[{"tool":"browser_click","target":"#add","phase":"act"}],"sessionCalls":[{"class":"human-path","mutating":true,"code":"click"}],"fingerprints":{"before":{"count":0},"after":{"count":1}},"fingerprintTarget":{"entity":"founder","readBackPath":"count","expectChange":true}}
J
node "$CHECK" "$WORK/ft-cover-changed.json"; check "check: fingerprintTarget covered + changed (expectChange:true) passes" "$?" "0"

# (b) AC-6: target covered but did NOT change while expectChange:true -> reject
cat > "$WORK/ft-cover-unchanged.json" <<'J'
{"actionUnderTest":"add founder","steps":[{"tool":"browser_click","target":"#add","phase":"act"}],"sessionCalls":[{"class":"human-path","mutating":true,"code":"click"}],"fingerprints":{"before":{"count":1},"after":{"count":1}},"fingerprintTarget":{"entity":"founder","readBackPath":"count","expectChange":true}}
J
node "$CHECK" "$WORK/ft-cover-unchanged.json" 2>/dev/null; check "check: AC-6 asserted target unchanged while expectChange:true rejected" "$?" "1"

# (c) fingerprint OMITS the target key entirely -> reject (not covered)
cat > "$WORK/ft-not-covered.json" <<'J'
{"actionUnderTest":"add founder","steps":[{"tool":"browser_click","target":"#add","phase":"act"}],"sessionCalls":[{"class":"human-path","mutating":true,"code":"click"}],"fingerprints":{"before":{"other":1},"after":{"other":1}},"fingerprintTarget":{"entity":"founder","readBackPath":"count","expectChange":true}}
J
node "$CHECK" "$WORK/ft-not-covered.json" 2>/dev/null; check "check: fingerprint omitting the asserted target key rejected (not covered)" "$?" "1"

# (d) expectChange:false with the target UNCHANGED -> pass
cat > "$WORK/ft-nochange-ok.json" <<'J'
{"actionUnderTest":"reject invalid write","steps":[{"tool":"browser_click","target":"#add","phase":"act"}],"sessionCalls":[{"class":"human-path","mutating":true,"code":"click"}],"fingerprints":{"before":{"count":1},"after":{"count":1}},"fingerprintTarget":{"entity":"founder","readBackPath":"count","expectChange":false}}
J
node "$CHECK" "$WORK/ft-nochange-ok.json"; check "check: fingerprintTarget expectChange:false with unchanged target passes" "$?" "0"

# (e) expectChange:false but the target DID change -> reject
cat > "$WORK/ft-nochange-bad.json" <<'J'
{"actionUnderTest":"reject invalid write","steps":[{"tool":"browser_click","target":"#add","phase":"act"}],"sessionCalls":[{"class":"human-path","mutating":true,"code":"click"}],"fingerprints":{"before":{"count":1},"after":{"count":2}},"fingerprintTarget":{"entity":"founder","readBackPath":"count","expectChange":false}}
J
node "$CHECK" "$WORK/ft-nochange-bad.json" 2>/dev/null; check "check: fingerprintTarget expectChange:false with changed target rejected" "$?" "1"

# (f) dot-path readBackPath ("founder.count") resolves into nested fingerprints
cat > "$WORK/ft-dotpath.json" <<'J'
{"actionUnderTest":"add founder","steps":[{"tool":"browser_click","target":"#add","phase":"act"}],"sessionCalls":[{"class":"human-path","mutating":true,"code":"click"}],"fingerprints":{"before":{"founder":{"count":0}},"after":{"founder":{"count":1}}},"fingerprintTarget":{"entity":"founder","readBackPath":"founder.count","expectChange":true}}
J
node "$CHECK" "$WORK/ft-dotpath.json"; check "check: fingerprintTarget dot-path resolves and passes when changed" "$?" "0"

# (g) dot-path with a missing intermediate key -> not covered, rejected (not a crash)
cat > "$WORK/ft-dotpath-missing.json" <<'J'
{"actionUnderTest":"add founder","steps":[{"tool":"browser_click","target":"#add","phase":"act"}],"sessionCalls":[{"class":"human-path","mutating":true,"code":"click"}],"fingerprints":{"before":{"other":1},"after":{"other":1}},"fingerprintTarget":{"entity":"founder","readBackPath":"founder.count","expectChange":true}}
J
node "$CHECK" "$WORK/ft-dotpath-missing.json" 2>/dev/null; check "check: fingerprintTarget dot-path with missing intermediate key rejected, no crash" "$?" "1"

# (h) back-compat: NO fingerprintTarget at all -> today's aggregate-changed
#     behavior only (a legit UI act with a state change still passes)
cat > "$WORK/ft-absent.json" <<'J'
{"actionUnderTest":"add founder","steps":[{"tool":"browser_click","target":"#add","phase":"act"}],"sessionCalls":[{"class":"human-path","mutating":true,"code":"click"}],"fingerprints":{"before":{"count":0},"after":{"count":1}}}
J
node "$CHECK" "$WORK/ft-absent.json"; check "check: no fingerprintTarget (back-compat) still passes on a legit UI change" "$?" "0"

# --- expectChange strictness (silent-accept hole close) -----------------------

# (i) expectChange OMITTED entirely, target unchanged -> reject (was silent-accept)
cat > "$WORK/ft-nochange-omitted.json" <<'J'
{"actionUnderTest":"add founder","steps":[{"tool":"browser_click","target":"#add","phase":"act"}],"sessionCalls":[{"class":"human-path","mutating":true,"code":"click"}],"fingerprints":{"before":{"count":1},"after":{"count":1}},"fingerprintTarget":{"entity":"founder","readBackPath":"count"}}
J
node "$CHECK" "$WORK/ft-nochange-omitted.json" 2>/dev/null; check "check: fingerprintTarget.expectChange omitted rejected (strict-boolean)" "$?" "1"

# (j) expectChange the STRING "true" (not the boolean) -> reject (was silent-accept)
cat > "$WORK/ft-expectchange-string.json" <<'J'
{"actionUnderTest":"add founder","steps":[{"tool":"browser_click","target":"#add","phase":"act"}],"sessionCalls":[{"class":"human-path","mutating":true,"code":"click"}],"fingerprints":{"before":{"count":1},"after":{"count":1}},"fingerprintTarget":{"entity":"founder","readBackPath":"count","expectChange":"true"}}
J
node "$CHECK" "$WORK/ft-expectchange-string.json" 2>/dev/null; check "check: fingerprintTarget.expectChange as string \"true\" rejected (strict-boolean)" "$?" "1"

# (k) fingerprintTarget itself is a non-object (bare string) -> reject, not silently skipped
cat > "$WORK/ft-bogus-string.json" <<'J'
{"actionUnderTest":"add founder","steps":[{"tool":"browser_click","target":"#add","phase":"act"}],"sessionCalls":[{"class":"human-path","mutating":true,"code":"click"}],"fingerprints":{"before":{"count":0},"after":{"count":1}},"fingerprintTarget":"bogus"}
J
node "$CHECK" "$WORK/ft-bogus-string.json" 2>/dev/null; check "check: non-object fingerprintTarget rejected (was silently skipped)" "$?" "1"

# (l) fingerprintTarget EXPLICITLY null -> back-compat, Check 3b skipped, legit
#     UI act with a state change still passes (null is the schema's "no target"
#     value, same convention as assertedState:null)
cat > "$WORK/ft-null.json" <<'J'
{"actionUnderTest":"add founder","steps":[{"tool":"browser_click","target":"#add","phase":"act"}],"sessionCalls":[{"class":"human-path","mutating":true,"code":"click"}],"fingerprints":{"before":{"count":0},"after":{"count":1}},"fingerprintTarget":null}
J
node "$CHECK" "$WORK/ft-null.json"; check "check: fingerprintTarget:null is back-compat (Check 3b skipped), passes" "$?" "0"

# --- record-evidence.sh: --fingerprint-target threads into action-trace.json -
RID6="ht-6"
( cd "$WORK" && bash "$REC" "$RID6" C9 action-trace --steps '[{"tool":"browser_click","target":"#add","phase":"act"}]' --session-calls '[{"class":"human-path","mutating":true,"code":"click"}]' --fingerprint-before '{"count":0}' --fingerprint-after '{"count":1}' --fingerprint-target '{"entity":"founder","readBackPath":"count","expectChange":true}' --action "add founder" >/dev/null )
check "record: fingerprintTarget threaded into action-trace.json" "$(get "$WORK/.qa/runs/$RID6/evidence/C9/action-trace.json" '.fingerprintTarget.readBackPath')" "count"
( cd "$WORK" && bash "$CKPT" "$RID6" C9 pass --kinds human-action --evidence-refs evidence/C9/action-trace.json >/dev/null 2>&1 ); check "checkpoint: pass with covered+changed fingerprintTarget accepted" "$?" "0"

# --- audit-2 W1-2: dialog/drop are sanctioned human-path act tools ----------
cat > "$WORK/at-dialog.json" <<'JSON'
{"actionUnderTest":"delete founder (confirm dialog)","steps":[{"tool":"browser_click","target":"#delete","phase":"act"},{"tool":"browser_handle_dialog","target":"accept","phase":"act"}],"sessionCalls":[{"class":"human-path","mutating":true,"code":"await page.locator('#delete').click();"}],"fingerprints":{"before":0,"after":1}}
JSON
cat > "$WORK/at-drop.json" <<'JSON'
{"actionUnderTest":"reorder via drag-drop","steps":[{"tool":"browser_drag","target":"#row1","phase":"act"},{"tool":"browser_drop","target":"#slot2","phase":"act"}],"sessionCalls":[{"class":"human-path","mutating":true,"code":"await page.locator('#row1').dragTo(page.locator('#slot2'));"}],"fingerprints":{"before":"a","after":"b"}}
JSON
node "$CHECK" "$WORK/at-dialog.json" 2>/dev/null; check "check: dialog act accepted (not a workaround)" "$?" "0"
node "$CHECK" "$WORK/at-drop.json"   2>/dev/null; check "check: drop act accepted (not a workaround)"   "$?" "0"

# Cross-authority consistency: act-lint and provenance must sanction the SAME set.
CAT_TOOLS="$(grep -m1 'HUMAN_PATH_TOOLS' "$CHECK" | grep -o 'browser_[a-z_]*' | sort | tr '\n' ',')"
PROV_TOOLS="$(grep -m1 'def human_interaction_tools' "$HERE/../../scripts/provenance.sh" | grep -o 'browser_[a-z_]*' | sort | tr '\n' ',')"
check "act-lint tool set == provenance human_interaction_tools" "$CAT_TOOLS" "$PROV_TOOLS"

# Negative control (gate NOT weakened): an unknown tool on the act path still rejects.
cat > "$WORK/at-unknown.json" <<'JSON'
{"actionUnderTest":"add via unknown tool","steps":[{"tool":"browser_run_code_unsafe","target":"x","phase":"act"}],"sessionCalls":[],"fingerprints":{"before":0,"after":1}}
JSON
node "$CHECK" "$WORK/at-unknown.json" 2>/dev/null; check "check: unknown act tool still rejected" "$?" "1"

echo; echo "action-trace tests: PASS=$PASS FAIL=$FAIL"
[[ "$FAIL" -eq 0 ]]
