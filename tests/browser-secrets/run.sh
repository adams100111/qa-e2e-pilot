#!/usr/bin/env bash
# tests/browser-secrets/run.sh — a value typed as a secret stays out of everything a run records, also
# when it came from a file or a script (scripts/browser/secrets.js). The JSON engines run side by side.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"; ROOT="$(cd "$HERE/../.." && pwd)"
B="$ROOT/scripts/browser.sh"
if [[ $# -eq 0 ]]; then
  OUTS="$(mktemp -d)"; trap 'rm -rf "$OUTS"' EXIT; rc=0; pids=""
  for part in jq python3 rest proof-jq proof-python3; do bash "$HERE/run.sh" "$part" > "$OUTS/$part" 2>&1 & pids="$pids $!"; done
  for pid in $pids; do wait "$pid" || rc=1; done
  cat "$OUTS"/*; exit "$rc"
fi
E="$1"
. "$ROOT/tests/browser-driver/lib.sh"

R="$WORK/p/.qa/runs/r1"; JE="$ROOT/skills/checkpointing-qa-memory/scripts"
shell_call() { ( cd "$WORK/p" && jq -cn --arg c "$1" --arg o "${2:-ok}" '{tool_name:"Bash",tool_input:{command:$c},tool_response:{stdout:$o}}' | CLAUDE_PLUGIN_ROOT="$ROOT" bash "$ROOT/scripts/capture-hook.sh" >/dev/null 2>&1 ); }
all() { cat "$R"/*.json* "$R"/evidence/*/* 2>/dev/null; }
valid() { jq -es 'length>0' "$1" >/dev/null 2>&1 && echo yes; }
if [[ "$E" == proof-* ]]; then
export QA_ENGINE="${E#proof-}"; SEC="$ROOT/scripts/browser/secrets.js"
learn() { ( cd "$WORK/p" && jq -cn '$ARGS.positional' --args "$@" | node "$SEC" learn .qa/runs/r1 ); }
ev() { ( cd "$WORK/p" && bash "$JE/record-evidence.sh" r1 "$@" 2>&1 ); }
prov() { ( cd "$WORK/p" && bash "$ROOT/scripts/provenance.sh" check r1 ".qa/runs/r1/evidence/$1/$2-read-back.json" 2>&1 ); }
row() { printf '%s' "$1" > "$R/checklist.json"; }

# identifiers stay what they are, also when a password is the same word
fresh '{"browser":{"driver":"both"},"personas":[{"id":"admin","expectedSubject":"mona@shop.test"}]}'
b browser_navigate '{"url":"http://app.test/x"}' >/dev/null; ADMIN_PW=admin b browser_type '{"target":"@e18","textEnv":"ADMIN_PW"}' >/dev/null; learn 2026 fail mona@shop.test
ev C1 bake --persona admin --read-back '{"id":7,"by":"admin"}' --multiplicity 1 >/dev/null
check "[$E] evidence stays under its persona" "$(ls "$R/evidence")" "admin"; check "[$E] and names it" "$(jq -r '.persona // "admin"' "$R/evidence/admin/C1/bake-read-back.json")" "admin"
check "[$E] its content is masked" "$(jq -r .readBack.by "$R/evidence/admin/C1/bake-read-back.json" | grep -c admin)" "0"
( cd "$WORK/p" && bash "$JE/journal.sh" append r1 '{"event":"criterion_verdict","criterionId":"C1","personaId":"admin","verdict":"fail","lastAction":"typed admin"}' )
check "[$E] ids, verdict and time in the journal are kept" "$(jq -r '"\(.personaId) \(.verdict) \(.t|length)"' "$R/journal.ndjson" | tail -1)" "admin fail 20"; check "[$E] the time is still a time" "$(tail -1 "$R/journal.ndjson" | jq -r '.t|test("^[0-9]{4}-")')" "true"
not_contains "[$E] the free text is masked" "$(jq -r .lastAction "$R/journal.ndjson" | tail -1)" "admin"
ev C1 identity --persona admin --method whoami --subject mona@shop.test >/dev/null; contains "[$E] the expected identity stays readable" "$(cat "$R"/evidence/admin/*identity.json "$R"/evidence/admin/*/identity.json 2>/dev/null)" "mona@shop.test"

# proof made before and after the value became a secret holds
fresh; shell_call "get" '{"no":"INV-2025-7781"}'; ev C1 bake --read-back '{"no":"INV-2025-7781"}' --multiplicity 1 >/dev/null; check "[$E] bound before" "$(prov C1 bake)" "bound"
L0="$(wc -c < "$R/toolstream.jsonl")"; learn INV-2025-7781; not_contains "[$E] the value is gone from log and evidence" "$(all)" "7781"; check "[$E] with the same length" "$(wc -c < "$R/toolstream.jsonl")" "$L0"
check "[$E] the old proof still binds" "$(prov C1 bake)" "bound"; ev C2 bake --read-back '{"no":"INV-2025-7781"}' --multiplicity 1 >/dev/null; check "[$E] so does a new one" "$(prov C2 bake)" "bound"
# proof that was never captured does not
learn other@shop.test; shell_call "echo x" "INV-2025-7781"; ev C3 bake --read-back '{"email":"other@shop.test"}' --multiplicity 1 >/dev/null; contains "[$E] a masked value that was never read back does not bind" "$(prov C3 bake)" "unbound"
# two different secrets stay different
ev C4 action-trace --steps '[{"tool":"browser_click"}]' --fingerprint-before '{"m":"INV-2025-7781"}' --fingerprint-after '{"m":"other@shop.test"}' >/dev/null
check "[$E] a change from one to the other is still a change" "$(jq -r '[.. | strings | select(test("^[*#~^=+!:]+$"))] | unique | length' "$R/evidence/C4/action-trace.json")" "2"

# whole chain to qa-verify, without and with the value learned: the result must be the same
cp_() { ( cd "$WORK/p" && bash "$JE/checkpoint.sh" r1 "$@" 2>&1 ); }
verify() { ( cd "$WORK/p" && bash "$ROOT/scripts/qa-verify.sh" r1 2>&1 ); }
overrides() { verify >/dev/null; jq -r '[.. | objects | select(has("overrides")) | .overrides[]?] | map(tostring) | join(" ")' "$R/verification.json" 2>/dev/null; }
for when in never before after; do
  fresh; row '[{"id":"C1","surface":"/x","kind":"happy-path","tags":[],"action":"Read the account","requiredKinds":["bake"],"assertedState":null,"mutates":false}]'; [[ $when != before ]] || learn 48291377
  shell_call "get" '{"acct":48291377,"text":"no 48291377"}'; ev C1 bake --read-back '{"acct":48291377}' --multiplicity 1 >/dev/null
  cp_ C1 pass --confidence high --kinds bake --evidence-refs evidence/C1/bake-read-back.json >/dev/null; check "[$E] number, learned $when: the pass is recorded" "$(jq -r '[.. | objects | select(.verdict?) | .verdict][0]' "$R/checkpoint.json")" "pass"
  [[ $when != after ]] || learn 48291377
  check "[$E] number, learned $when: still bound" "$(prov C1 bake)" "bound"; not_contains "[$E] number, learned $when: no forgery" "$(overrides)" "UNBOUND"
done; not_contains "[$E] the number is gone" "$(all)" "48291377"
# a number with a sign or decimals around the value
for n in -4829 4829.50; do for when in before after; do fresh; [[ $when != before ]] || learn 4829; shell_call get "{\"a\":$n,\"b\":\"x $n y\"}"; ev C1 bake --read-back "{\"a\":$n}" --multiplicity 1 >/dev/null; [[ $when != after ]] || learn 4829
  check "[$E] $n, learned $when: still bound" "$(prov C1 bake)" "bound"; not_contains "[$E] $n, learned $when: masked" "$(jq -c .readBack "$R/evidence/C1/bake-read-back.json")" "4829"; done; done
# sign-in names by pattern and in another case
for name in ali@glob.test sara@shop.test; do fresh '{"browser":{"driver":"both"},"personas":[{"id":"u","expectedSubjects":["*@glob.test","Sara@Shop.test"]}]}'
  learn "$name"; ev C1 identity --persona u --method whoami --subject "$name" >/dev/null; learn again-1; contains "[$E] $name stays the identity" "$(jq -r .capturedSubject "$R/evidence/u/identity.json")" "$name"
  ev C1 bake --persona u --read-back "{\"who\":\"$name\"}" --multiplicity 1 >/dev/null; not_contains "[$E] and is masked elsewhere" "$(cat "$R/evidence/u/C1/bake-read-back.json")" "$name"; done
# a screenshot under a persona that is also a password
fresh; learn admin; mkdir -p "$WORK/p/.qa/shots/admin"; printf '\211PNG\r\n\032\n0000' > "$WORK/p/.qa/shots/admin/a.png"
( cd "$WORK/p" && jq -cn --arg d "$PWD" '{cwd:$d,tool_name:"mcp__plugin_playwright_playwright__browser_take_screenshot",tool_input:{filename:".qa/shots/admin/a.png"},tool_response:"saved"}' | bash "$ROOT/scripts/capture-hook.sh" >/dev/null 2>&1 )
check "[$E] the picture is found under its real name" "$(last '.args.filename + " " + (.screenshot.sha256|length|tostring)')" ".qa/shots/admin/a.png 64"
OUT="$(ev C1 screenshot --persona admin --phase after --label admin-view)"; check "[$E] and recorded with its label" "$?" 0
printf 'changed' >> "$WORK/p/.qa/shots/admin/a.png"; OUT="$(ev C2 screenshot --persona admin --phase after --file .qa/shots/admin/a.png)"; check "[$E] a changed picture is refused" "$?" 1
# the data policy sees what was typed, not its mask
for when in never before after; do
  fresh; row '[{"id":"C1","surface":"/x","kind":"happy-path","tags":[],"action":"Create a person","requiredKinds":["bake","human-action"],"assertedState":null,"humanAction":true}]'; echo '{"gates":{"dataPolicy":"enforce"},"dataPolicy":{"emailDomain":"shop.test"}}' > "$R/effective-config.json"
  [[ $when != before ]] || learn 'Qa Person mona@evil.com'
  ev C1 action-trace --steps '[{"tool":"browser_type","target":"#n","text":"Qa Person mona@evil.com"}]' --session-calls '[{"class":"human-path","mutating":true,"code":"type"}]' --fingerprint-before 0 --fingerprint-after 1 >/dev/null; ev C1 bake --read-back '{"id":7}' --multiplicity 1 >/dev/null; [[ $when != after ]] || learn 'Qa Person mona@evil.com'
  OUT="$(cp_ C1 pass --confidence high --kinds bake,human-action --evidence-refs evidence/C1/bake-read-back.json)"; check "[$E] data policy, learned $when: refused" "$?" 1
  contains "[$E] data policy, learned $when: says which rule" "$OUT" "email-domain="; contains "[$E] data policy, learned $when: and the other" "$OUT" "forbidden-marker="
done
TR='--session-calls [{"class":"human-path","mutating":true,"code":"type"}] --fingerprint-before 0 --fingerprint-after 1'
ev C1 action-trace --steps "$(jq -c .steps "$R/evidence/C1/action-trace.json")" $TR >/dev/null; OUT="$(cp_ C1 pass --confidence high --kinds bake,human-action --evidence-refs evidence/C1/bake-read-back.json)"; check "[$E] recording the masked trace again does not make it clean" "$?" 1; contains "[$E] and it says what is needed" "$OUT" "real value"
learn 48291377; ev C1 action-trace --steps '[{"tool":"browser_type","target":"#n","text":"48291377"}]' $TR >/dev/null; check "[$E] a real number is checked" "$(jq -c .dataPolicy "$R/evidence/C1/action-trace.json")" "[]"
ev C1 action-trace --steps "$(jq -c .steps "$R/evidence/C1/action-trace.json")" $TR >/dev/null; check "[$E] its mask is not" "$(jq -c .dataPolicy "$R/evidence/C1/action-trace.json")" '["unchecked"]'
ev C1 action-trace --steps '[{"tool":"browser_type","target":"#n","text":"Qa Person mona@evil.com"}]' $TR >/dev/null
jq -c 'del(.dataPolicy)' "$R/evidence/C1/action-trace.json" > "$WORK/t" && mv "$WORK/t" "$R/evidence/C1/action-trace.json"; OUT="$(cp_ C1 pass --confidence high --kinds bake,human-action --evidence-refs evidence/C1/bake-read-back.json)"; contains "[$E] a masked value that was never checked is not clean" "$OUT" "could not be checked"
( cd "$WORK/p" && bash "$JE/journal.sh" append r1 '{"event":"criterion_verdict","criterionId":"C1","scenarioId":"C1","verdict":"pass","confidence":"high","kinds":["bake","human-action"],"evidenceRefs":["evidence/C1/bake-read-back.json"]}' && bash "$JE/fold.sh" r1 >/dev/null )
contains "[$E] qa-verify says the same" "$(overrides)$(cat "$R/verification.json")" "data-policy-violation"
# other lists of a run
( cd "$WORK/p" && bash "$ROOT/skills/detecting-visual-ux/scripts/ux-sweep.sh" add .qa/runs/r1 '{"surfaceId":"s1","detector":"d","selector":"#a","message":"shows Qa Person mona@evil.com"}' >/dev/null; bash "$ROOT/scripts/data-policy.sh" record .qa/runs/r1 user mona-77 >/dev/null )
not_contains "[$E] a sweep finding is masked" "$(cat "$R/ux-sweep.json")" "mona@evil.com"; contains "[$E] and kept" "$(cat "$R/ux-sweep.json")" '"surfaceId":"s1"'
learn mona-77; contains "[$E] an id for the clean-up stays usable" "$(cat "$R/created-records.json")" "mona-77"
# short values do not share a mask
fresh; learn $(seq 1000 1149); for i in $(seq 1000 1149); do echo "{\"a\":$i}"; done > "$WORK/nums"; check "[$E] 150 short numbers, 150 masks" "$( ( cd "$WORK/p" && jq -Rs . "$WORK/nums" | node "$SEC" scrub .qa/runs/r1 other ) | jq -r . | sort -u | grep -c .)" "150"
# Playwright: the act stays in the log when its value cannot be remembered
fresh; rm -rf "$HOME/.local/share/qa-e2e-pilot/secrets"; : > "$HOME/.local/share/qa-e2e-pilot/secrets"
( cd "$WORK/p" && jq -cn '{tool_name:"mcp__plugin_playwright_playwright__browser_type",tool_input:{element:"Password",target:"e4",text:"Pw-act-1"},tool_response:"ok"}' | bash "$ROOT/scripts/capture-hook.sh" >/dev/null 2>&1 ); contains "[$E] the act is recorded" "$(TS)" '"target":"e4"'; not_contains "[$E] without its value" "$(TS)" "Pw-act-1"
rm -f "$HOME/.local/share/qa-e2e-pilot/secrets"

# failures and races
fresh; shell_call "echo Retry-Secret-1"; if [[ "$(id -u)" != 0 ]]; then chmod 400 "$R/toolstream.jsonl"; learn Retry-Secret-1 2>/dev/null; check "[$E] a log that cannot be cleaned is an error" "$?" 1; chmod 600 "$R/toolstream.jsonl"; fi
learn Retry-Secret-1; not_contains "[$E] and the next try cleans it" "$(TS)" "Retry-Secret-1"
learn first-one; for i in 1 2 3 4; do for d in 1 2 3; do shell_call "echo n$i-$d" "Race-Val-$i" & done; sleep "0.$i"; learn "Race-Val-$i"; done; wait
check "[$E] a call in flight while a secret is learned is cleaned as well" "$(TS | grep -c 'Race-Val-')" "0"; check "[$E] and no call is lost" "$(TS | grep -c '"command":"echo n')" "12"
( cd "$WORK/p" && bash "$ROOT/scripts/toolstream.sh" append r1 '{"tool":"browser_x","args":{"a":"first-one"}}' ); not_contains "[$E] a derived event is checked too" "$(TS)" "first-one"
learn 482913; shell_call "get" '{"log":"code:\n482913"}'; not_contains "[$E] a short one after a line break is found" "$(TS)" "482913"
# the address of the page
fresh; b browser_navigate '{"url":"http://app.test/x"}' >/dev/null; printf Reset-tok-77aa > "$WORK/p/t"; b browser_type '{"target":"@e18","textFile":"t"}' >/dev/null; b browser_navigate '{"url":"http://app.test/reset/Reset-tok-77aa"}' >/dev/null
not_contains "[$E] the session file does not keep it in an address" "$(cat "$R"/*.json*)" "Reset-tok-77aa"
elif [[ "$E" != rest ]]; then
export QA_ENGINE=$E
fresh; b browser_navigate '{"url":"http://app.test/x"}' >/dev/null
shell_call "printf '%s' 'Zq9 it'\\''s-F1LE' > /tmp/pw"; shell_call "curl http://h/kept"
( cd "$WORK/p" && bash "$JE/journal-emit.sh" phase r1 verify >/dev/null; bash "$JE/journal.sh" append r1 '{"event":"note","text":"pw is Zq9 it'"'"'s-F1LE"}' )
contains "[$E] the command before the act is recorded" "$(TS)" "F1LE"
printf "Zq9 it's-F1LE\n" > "$WORK/p/pw.txt"
b browser_type '{"target":"@e18","textFile":"pw.txt"}' >/dev/null; check "[$E] textFile is typed" "$?" 0
contains "[$E] without its last line break" "$(calls 'select(.cmd=="batch").stdin')" "s-F1LE\"]"
check "[$E] the act shows it as redacted" "$(last .args.text)" "<redacted>"; check "[$E] and names the file" "$(last .args.textFile)" "pw.txt"
not_contains "[$E] earlier commands and journal lines no longer hold it" "$(all)" "F1LE"
check "[$E] the record is still valid" "$(valid "$R/toolstream.jsonl")$(valid "$R/journal.ndjson")" "yesyes"; contains "[$E] other commands stay" "$(TS)" "curl http://h/kept"
shell_call "cat pw.txt" "Zq9 it's-F1LE"; shell_call "echo $(printf "Zq9 it's-F1LE" | base64)"; shell_call 'curl "http://h/?p=Zq9%20it%27s-F1LE&x=Zq9%20it'"'"'s-F1LE"'
( cd "$WORK/p" && bash "$JE/journal.sh" append r1 '{"event":"note","text":"used Zq9 it'"'"'s-F1LE"}'
  bash "$JE/record-evidence.sh" r1 C1 bake --read-back "{\"pw\":\"Zq9 it's-F1LE\",\"name\":\"Kept\"}" --multiplicity 1 >/dev/null 2>&1
  echo '{"id":"B1","title":"login fails with Zq9 it'"'"'s-F1LE","severity":"low","criterion_id":"C1","suspected_layer":"FE","expected":"in","actual":"out"}' | bash "$JE/bug-log.sh" "$R" add - >/dev/null 2>&1 )
not_contains "[$E] later output, journal, evidence and bugs do not hold it" "$(all)" "F1LE"; not_contains "[$E] nor its base64 form" "$(all)" "$(printf "Zq9 it's-F1LE" | base64)"
contains "[$E] evidence beside it stays" "$(all)" "Kept"
not_contains "[$E] what is remembered is not the value" "$(cat "$HOME"/.local/share/qa-e2e-pilot/secrets/* 2>/dev/null)" "F1LE"
check "[$E] and only this user can read it" "$(find "$HOME/.local/share/qa-e2e-pilot/secrets" -type f ! -perm 600 | wc -l | tr -d ' ')" "0"
# a password field found by asking the page, filled from standard input that a script made
shell_call "python3 make.py 'P4ge-secret'"; bin '{"target":"#password","text":"P4ge-secret"}' browser_type - >/dev/null; not_contains "[$E] so is one found by its field" "$(all)" "P4ge-secret"
# text that came through standard input into an ordinary field
shell_call "echo Ordinary-7 > n.txt"; bin '{"target":"#nick","text":"Ordinary-7"}' browser_type - >/dev/null
check "[$E] text from standard input is masked in the act" "$(last .args.text)" "<redacted>"; not_contains "[$E] and in the commands" "$(TS | jq -c 'select(.tool=="Bash").args')" "Ordinary-7"
shell_call "psql -c 'select nick'" "Ordinary-7"; contains "[$E] but a read-back still shows it" "$(last .responseBody)" "Ordinary-7"
b browser_type '{"target":"#nick","text":"Inline-8"}' >/dev/null; check "[$E] text given in the call stays readable" "$(last .args.text)" "Inline-8"
# short values are matched as whole words, and never break the record
printf 493 > "$WORK/p/cvv"; shell_call "pay --cvv 493 --id 14930"; b browser_fill_form '{"fields":[{"target":"#c","valueFile":"cvv"}]}' >/dev/null
not_contains "[$E] a short one is gone from the command" "$(TS)" "--cvv 493"; contains "[$E] a longer number with it inside is not touched" "$(TS)" "14930"; check "[$E] valid" "$(valid "$R/toolstream.jsonl")" "yes"
b browser_type '{"target":"#c","textFile":"none.txt"}' >/dev/null; check "[$E] a missing file is refused" "$?" 2
# the memory of it is gone: withhold instead of guessing
rm -rf "$HOME/.local/share/qa-e2e-pilot/secrets"; shell_call "echo Later-9"; not_contains "[$E] without the fingerprints a command is withheld" "$(TS)" "Later-9"; contains "[$E] and it says why" "$(TS)" "withheld"
else
fresh; b browser_navigate '{"url":"http://app.test/x"}' >/dev/null; mkdir -p "$HOME/.local/share/qa-e2e-pilot"; rm -rf "$HOME/.local/share/qa-e2e-pilot/secrets"; : > "$HOME/.local/share/qa-e2e-pilot/secrets"
OUT="$(PWX=abc12345 b browser_type '{"target":"@e18","textEnv":"PWX"}')"; check "a secret that cannot be remembered is not typed" "$?" 1; not_contains "nor shown" "$OUT" "abc12345"; rm -f "$HOME/.local/share/qa-e2e-pilot/secrets"
SL="$(printf '\n### Tool call: browser_type\n- Result\n```json\n{\n  "code": "await page.getByLabel(%s).fill(%s);"\n}\n```\n' "'Password'" "'Pw-In-Log'" > "$WORK/s.md"; node "$ROOT/skills/driving-browser-qa/scripts/session-to-toolstream.js" "$WORK/s.md")"
not_contains "a password in a Playwright session log is not converted" "$SL" "Pw-In-Log"; contains "the act is" "$SL" "browser_fill_form"
fi

echo; echo "browser-secrets [$E]: $PASS passed, $FAIL failed"; [[ "$FAIL" -eq 0 ]]
