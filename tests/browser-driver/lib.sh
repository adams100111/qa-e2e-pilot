# shellcheck shell=bash
# Shared by browser-driver and browser-secrets: a project with the fake agent-browser. Needs ROOT and B.
PASS=0; FAIL=0
check() { if [[ "$2" == "$3" ]]; then echo "ok   - $1"; PASS=$((PASS+1)); else echo "FAIL - $1 (got '$2' want '$3')"; FAIL=$((FAIL+1)); fi; }
contains() { if [[ "$2" == *"$3"* ]]; then echo "ok   - $1"; PASS=$((PASS+1)); else echo "FAIL - $1 (expected '${2:0:600}' to contain '$3')"; FAIL=$((FAIL+1)); fi; }
not_contains() { if [[ "$2" != *"$3"* ]]; then echo "ok   - $1"; PASS=$((PASS+1)); else echo "FAIL - $1 (expected '${2:0:600}' NOT to contain '$3')"; FAIL=$((FAIL+1)); fi; }
WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT
export HOME="$WORK/home" FAKE_AB_DIR="$WORK/fake" QA_BROWSER_SETTLE_MS=0
unset CLAUDE_CODE_SESSION_ID AGENT_BROWSER_SESSION QA_RUN_ID QA_BROWSER_LANE 2>/dev/null || true
mkdir -p "$HOME" "$WORK/bin"; ln -s "$ROOT/tests/browser-driver/fake-agent-browser.js" "$WORK/bin/agent-browser"
export QA_BROWSER_TEST=1 QA_BROWSER_BIN="$WORK/bin/agent-browser"

fresh() { # a new project with an active run r1
  rm -rf "$WORK/p" "$FAKE_AB_DIR"; mkdir -p "$WORK/p/.qa/runs/r1" "$FAKE_AB_DIR"
  echo r1 > "$WORK/p/.qa/runs/latest"
  local cfg='{"baseUrl":"http://app.test","browser":{"driver":"both"}}'
  [[ $# -gt 0 ]] && cfg="$1"
  printf '%s' "$cfg" > "$WORK/p/.qa/config.json"
}
b() { ( cd "$WORK/p" && bash "$B" "$@" 2>&1 ); }
bin() { local in="$1"; shift; ( cd "$WORK/p" && printf '%s' "$in" | bash "$B" "$@" 2>&1 ); }
calls() { jq -r "$1" "$FAKE_AB_DIR/calls.ndjson" 2>/dev/null; }
TS() { cat "$WORK/p/.qa/runs/r1/toolstream.jsonl" 2>/dev/null; }
last() { TS | tail -n1 | jq -r "$1"; }
tools() { TS | jq -r '.tool|sub("agent-browser__browser_";"")' | tr '\n' ' '; }
reqs() { jq -cn --argjson a "$1" --argjson b "$2" '[range($a;$b)|{method:"GET",url:"http://app.test/\(.)",status:200,resourceType:"Fetch",requestId:"Q\(.)"}]'; }
