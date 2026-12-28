#!/usr/bin/env bash
# tests/browser-secrets/run.sh — a value typed as a secret stays out of everything a run records, also
# when it came from a file or a script (scripts/browser/secrets.js). The JSON engines run side by side.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"; ROOT="$(cd "$HERE/../.." && pwd)"
B="$ROOT/scripts/browser.sh"
if [[ $# -eq 0 ]]; then
  OUTS="$(mktemp -d)"; trap 'rm -rf "$OUTS"' EXIT; rc=0; pids=""
  for part in jq python3 rest; do bash "$HERE/run.sh" "$part" > "$OUTS/$part" 2>&1 & pids="$pids $!"; done
  for pid in $pids; do wait "$pid" || rc=1; done
  cat "$OUTS/jq" "$OUTS/python3" "$OUTS/rest"; exit "$rc"
fi
E="$1"
. "$ROOT/tests/browser-driver/lib.sh"

R="$WORK/p/.qa/runs/r1"; JE="$ROOT/skills/checkpointing-qa-memory/scripts"
shell_call() { ( cd "$WORK/p" && jq -cn --arg c "$1" --arg o "${2:-ok}" '{tool_name:"Bash",tool_input:{command:$c},tool_response:{stdout:$o}}' | CLAUDE_PLUGIN_ROOT="$ROOT" bash "$ROOT/scripts/capture-hook.sh" >/dev/null 2>&1 ); }
all() { cat "$R"/*.json* "$R"/evidence/*/* 2>/dev/null; }
valid() { jq -es 'length>0' "$1" >/dev/null 2>&1 && echo yes; }
if [[ "$E" != rest ]]; then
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
