#!/usr/bin/env bash
# tests/run-owner/run.sh — two runs at the same time: every call belongs to the run that made it.
# The payloads have the fields real Claude Code hooks send: subagents share session_id, agent_id differs.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"; ROOT="$(cd "$HERE/../.." && pwd)"
PASS=0; FAIL=0
check() { if [[ "$2" == "$3" ]]; then echo "ok   - $1"; PASS=$((PASS+1)); else echo "FAIL - $1 (got '${2:0:400}' want '$3')"; FAIL=$((FAIL+1)); fi; }
contains() { if [[ "$2" == *"$3"* ]]; then echo "ok   - $1"; PASS=$((PASS+1)); else echo "FAIL - $1 (expected '${2:0:400}' to contain '$3')"; FAIL=$((FAIL+1)); fi; }
CK="$ROOT/skills/checkpointing-qa-memory/scripts"; WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT
unset CLAUDE_CODE_SESSION_ID QA_RUN_ID QA_SESSION_LOG QA_NETWORK_LOG QA_HOOK_RUN CLAUDE_PLUGIN_ROOT 2>/dev/null || true
PW=mcp__plugin_playwright_playwright__
fresh() { rm -rf "$WORK/p"; mkdir -p "$WORK/p/.qa"; echo '{}' > "$WORK/p/.qa/config.json"; cd "$WORK/p" || exit 1; }
as() { local s="$1"; shift; CLAUDE_CODE_SESSION_ID="$s" "$@"; }                       # a shell command in session $1
start() { as "$1" bash "$CK/journal-emit.sh" phase "$2" verify >/dev/null; }
pay() { python3 -c 'import json,sys
s,a,t,i=sys.argv[1:5]; d={"tool_name":t,"tool_input":json.loads(i),"tool_response":[{"type":"text","text":"### Result\nDone"}]}
if s: d["session_id"]=s
if a: d["agent_id"]=a; d["agent_type"]="general-purpose"
print(json.dumps(d))' "$@"; }
post() { pay "$@" | bash "$ROOT/scripts/capture-hook.sh" 2>/dev/null; }
pre() { pay "$@" | bash "$ROOT/scripts/block-hook.sh" 2>/dev/null; }
jr() { # <session> <agent> <run> <phase> [text of the command]: an engine command, with both hooks around it
  local c="${5:-bash /x/journal-emit.sh phase \"\$RUN_ID\" $4}"; c="$(python3 -c 'import json,sys; print(json.dumps({"command":sys.argv[1]}))' "$c")"
  pre "$1" "$2" Bash "$c" >/dev/null; as "$1" bash "$CK/journal-emit.sh" phase "$3" "$4" >/dev/null; post "$1" "$2" Bash "$c" >/dev/null; }
act() { post "$1" "$2" "${PW}browser_click" "{\"target\":\"#$3\"}"; }
got() { python3 -c 'import json,sys
print(",".join(json.loads(l)["args"]["target"][1:] for l in open(sys.argv[1]) if "browser_click" in l))' ".qa/runs/$1/toolstream.jsonl" 2>/dev/null; }

suite() {
# --- two sessions ---
fresh; start S1 r1; start S2 r2
act S1 "" a1; act S2 "" b1; act S1 "" a2
check "two sessions: the first run keeps its calls after a second run started" "$(got r1)" "a1,a2"
check "two sessions: the second has only its own" "$(got r2)" "b1"
OUT="$(act S3 "" x)"; check "a session with no run is not recorded into another session's" "$(got r1)/$(got r2)" "a1,a2/b1"; contains "and is told how to go on with one" "$OUT" "qa-resume"
check "it is told once" "$(act S3 "" x)" ""
as S3 bash "$CK/qa-resume.sh" r1 >/dev/null 2>&1; act S3 "" a3; check "after a resume in a new session the calls go to that run" "$(got r1)" "a1,a2,a3"
pre S2 "" "${PW}browser_navigate" '{"url":"http://a/"}' >/dev/null; check "separate sessions have separate servers: nothing is refused" "$?" 0
fresh; start "" r1; act "" "" a1; act S9 "" a2; check "a run without a known session works as before" "$(got r1)" "a1,a2"

# --- two subagents of one session: one Playwright server, one page ---
fresh; jr S1 A1 r1 verify; act S1 A1 a1
jr S1 A2 r2 verify
OUT="$(pre S1 A2 "${PW}browser_click" '{"target":"#b1"}')"; check "a run that starts on the server is let in" "$?" 0; act S1 A2 b1
OUT="$(pre S1 A1 "${PW}browser_click" '{"target":"#a2"}')"; check "the first run cannot go on in a page the second has taken" "$?" 2
contains "and is told why" "$OUT" "r2"; contains "and what works at the same time" "$OUT" "agent-browser"
act S1 A1 a2; check "calls follow the subagent, not the last run that journaled" "$(got r1)/$(got r2)" "a1,a2/b1"
fresh; jr S1 A1 r1 verify; act S1 A1 a1
jr S1 A2 r2 verify; act S1 A2 b1
as S1 bash "$CK/qa-resume.sh" r1 >/dev/null 2>&1; pre S1 A1 "${PW}browser_click" '{"target":"#a2"}' >/dev/null; check "after a resume it can" "$?" 0
OUT="$(pre S1 A1 Bash '{"command":"bash /x/scripts/browser.sh browser_click x"}')"; as S1 bash "$CK/journal-emit.sh" phase r2 report >/dev/null
OUT="$(pre S1 A1 Bash '{"command":"bash /x/scripts/browser.sh browser_click x"}')"; check "browser.sh without --run would act in the other run's browser: refused" "$?" 2; contains "and the fix is named" "$OUT" "--run r1"
pre S1 A1 Bash '{"command":"bash /x/scripts/browser.sh browser_click x --run r1"}' >/dev/null; check "with --run it goes on" "$?" 0
fresh; jr S1 "" r1 verify; act S1 L1 a1; act S1 L2 a2; check "read-only lanes of one run stay in it" "$(got r1)" "a1,a2"
fresh; start S1 r1; act S1 "" a1; start S1 r2; act S1 "" b1; pre S1 "" "${PW}browser_click" '{"target":"#b2"}' >/dev/null; check "one run after the other in a session is normal" "$?" 0; check "and each has its own" "$(got r1)/$(got r2)" "a1/b1"

jr S1 "" r3 verify; act S1 "" c1; check "also when the command names the run in a variable" "$(got r3)" "c1"
post S1 "" Bash '{"command":"bash /x/checkpoint.sh --list r1"}' >/dev/null; act S1 "" c2; check "looking at an old run does not move the caller to it" "$(got r3)/$(got r1)" "c1,c2/a1"
fresh; jr S1 "" r1 verify; act S1 "" a1; jr S1 A2 r2 verify; act S1 A2 b1; check "a subagent's run beside the main conversation's" "$(got r1)/$(got r2)" "a1/b1"
fresh; jr S1 A1 r1 verify; act S1 A1 a1; jr S1 A2 r2 verify; act S1 A2 b1; act S1 "" b2; check "subagents one after another: the main conversation finishes the last run" "$(got r1)/$(got r2)" "a1/b1,b2"
fresh; jr S1 A1 r1 verify; jr S1 A2 r2 verify
pre S1 A1 Bash '{"command":"bash /x/journal-emit.sh phase r1 report"}' >/dev/null; pre S1 A2 Bash '{"command":"bash /x/journal-emit.sh phase r2 report"}' >/dev/null
as S1 bash "$CK/journal-emit.sh" phase r1 report >/dev/null; as S1 bash "$CK/journal-emit.sh" phase r2 report >/dev/null
post S1 A1 Bash '{"command":"bash /x/journal-emit.sh phase r1 report"}' >/dev/null; post S1 A2 Bash '{"command":"bash /x/journal-emit.sh phase r2 report"}' >/dev/null
act S1 A1 a1; act S1 A2 b1; check "two engine commands at the same moment leave both subagents where they were" "$(got r1)/$(got r2)" "a1/b1"
# --- a session that ends, and one that is only gone ---
fresh; start S1 r1; act S1 "" a1; printf '{"session_id":"S1","hook_event_name":"SessionEnd","reason":"clear"}' | bash "$ROOT/scripts/session-end-hook.sh"; check "the end of a session is taken in" "$?" 0
act S2 "" a2; check "after /clear the run goes on in the new session" "$(got r1)" "a1,a2"
fresh; start S1 r1; act S1 "" a1; touch -t 202001010000 .qa/runs/.callers/s-S1; act S2 "" a2; check "a session that has been gone for long does not keep a run" "$(got r1)" "a1,a2"
fresh; start S1 r1; touch -t 202001010000 .qa/runs/.callers/s-S1; act S1 "" a1; act S2 "" x; check "but one that is working does" "$(got r1)" "a1"
fresh; start S1 r1; act S1 "" a1; mv .qa/runs/r1 gone; act S1 "" a2 >/dev/null; check "a run folder that was moved away does not come back" "$(ls .qa/runs | grep -c '^r1$')" "0"
# --- a harness without hooks: one shared Playwright log, which names no caller and no time ---
fresh; L=.playwright-mcp/session-1/session.md; mkdir -p "${L%/*}"
call() { printf '\n### Tool call: browser_click\n- Result\n```json\n{\n  "code": "await page.locator(\x27#%s\x27).click();"\n}\n```\n' "$1" >> "$L"; }
em() { bash "$CK/journal-emit.sh" phase "$1" "${2:-verify}" >/dev/null; }   # the same phase twice is one event
codes() { bash "$ROOT/scripts/session-preflight.sh" "$1" 2>&1 >/dev/null | tee err."$1" >/dev/null; python3 -c 'import json,sys; print(",".join(json.loads(l)["args"]["code"].split("#")[1].split("\x27")[0] for l in open(sys.argv[1])))' ".qa/runs/$1/toolstream.jsonl" 2>/dev/null; }
em r1; call a1; em r2; call mixed1; em r1 report; call mixed2; em r2 report; call b9
check "runs that take turns without a resume: what was mixed is nobody's" "$(codes r1)/$(codes r2)" "a1/b9"
contains "and the reason is said" "$(cat err.r1)" "same time"
fresh; mkdir -p "${L%/*}"; em r1; call a1; em r1 report; em r2; call b1; bash "$CK/journal.sh" append r1 '{"event":"note"}' >/dev/null; call b2; em r2 report
check "a late note in a finished run takes nothing from the one that works" "$(codes r1)/$(codes r2)" "a1/b1,b2"
fresh; mkdir -p "${L%/*}"; em r1; call a1; em r2; call b1; bash "$CK/qa-resume.sh" r1 >/dev/null 2>&1; call a2; bash "$CK/qa-resume.sh" r2 >/dev/null 2>&1; call b2
check "a paused run that is resumed keeps everything" "$(codes r1)/$(codes r2)" "a1,a2/b1,b2"
}
for ENGINE in jq python3; do
  if [[ "$ENGINE" == jq ]] && ! command -v jq >/dev/null 2>&1; then echo "SKIP - jq"; continue; fi
  echo "# engine: $ENGINE"; export QA_ENGINE="$ENGINE"; suite
done
cd /; echo; echo "run-owner: $PASS passed, $FAIL failed"; [[ "$FAIL" -eq 0 ]]
