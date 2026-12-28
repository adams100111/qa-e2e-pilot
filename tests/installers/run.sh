#!/usr/bin/env bash
# Tests for the harness/manual installers (audit-2 W2-1/W2-2):
#  - every installer ships EVERY rendered/repo command, not just qa-run/qa-roles
#    (today FAILS: qa-resume.md is missing everywhere)
#  - harnesses/pi/install-pi.sh merges an existing .pi/mcp.json instead of clobbering it
#    (today FAILS: it blind-cp's the snippet over any pre-existing file)
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"; REPO="$HERE/../.."
PASS=0; FAIL=0
check() { if [ "$2" = "$3" ]; then echo "ok   - $1"; PASS=$((PASS+1)); else echo "FAIL - $1 (got '$2' want '$3')"; FAIL=$((FAIL+1)); fi; }

WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT

sorted_basenames() { # <dir>
  if [ -d "$1" ]; then ls "$1" 2>/dev/null | sort | tr '\n' ' '; else echo ""; fi
}

# jbool/jcanon: jq-guarded JSON assertions with a python3 fallback -- mirrors
# the "command -v jq guard / python3-fallback" idiom sibling suites use (e.g.
# tests/critic-coverage/run.sh's `command -v jq >/dev/null 2>&1 && jq ... ||
# python3 -c ...`), so this suite doesn't hard-require jq on the test-runner.
jbool() { # <file> <jq-boolean-filter> <python3-bool-expr-on-d>
  local file="$1" jqf="$2" pyexpr="$3"
  if command -v jq >/dev/null 2>&1; then
    jq -e "$jqf" "$file" >/dev/null 2>&1 && echo true || echo false
  else
    python3 -c "
import json
d = json.load(open('$file'))
print('true' if ($pyexpr) else 'false')
" 2>/dev/null
  fi
}
jcanon() { # <file> <jq-path-filter> <python3-expr-on-d>
  local file="$1" jqf="$2" pyexpr="$3"
  if command -v jq >/dev/null 2>&1; then
    jq -S "$jqf" "$file" 2>/dev/null
  else
    python3 -c "
import json
d = json.load(open('$file'))
print(json.dumps($pyexpr, sort_keys=True))
" 2>/dev/null
  fi
}

# --- build all three non-Claude dist adapters once, so dist/<h>/commands/*.md reflects
# whatever core/commands/*.md currently contains (today: qa-run, qa-roles, qa-resume). ---
bash "$REPO/scripts/build-adapter.sh" codex    >/dev/null
bash "$REPO/scripts/build-adapter.sh" pi       >/dev/null
bash "$REPO/scripts/build-adapter.sh" opencode >/dev/null

# === command-set cases: installed set must equal the rendered/source set (glob compare) ===

BANNER="accuracy-unvalidated on this harness — see docs/harness-adapters.md (manual accuracy run required)"

T1="$(mktemp -d)"
T1OUT="$(bash "$REPO/harnesses/codex/install-codex.sh" "$T1" 2>&1)"
check "codex ships full command set" \
  "$(sorted_basenames "$T1/.codex/prompts")" \
  "$(sorted_basenames "$REPO/dist/codex/commands")"
check "codex install prints the accuracy-unvalidated banner" \
  "$(printf '%s\n' "$T1OUT" | grep -qF "$BANNER" && echo yes || echo no)" "yes"
rm -rf "$T1"

T2="$(mktemp -d)"
T2OUT="$(bash "$REPO/harnesses/pi/install-pi.sh" "$T2" 2>&1)"
check "pi ships full command set" \
  "$(sorted_basenames "$T2/.pi/prompts")" \
  "$(sorted_basenames "$REPO/dist/pi/commands")"
check "pi install prints the accuracy-unvalidated banner" \
  "$(printf '%s\n' "$T2OUT" | grep -qF "$BANNER" && echo yes || echo no)" "yes"
rm -rf "$T2"

T3="$(mktemp -d)"
T3OUT="$(bash "$REPO/harnesses/opencode/install-opencode.sh" "$T3" 2>&1)"
check "opencode ships full command set" \
  "$(sorted_basenames "$T3/.opencode/command")" \
  "$(sorted_basenames "$REPO/dist/opencode/commands")"
check "opencode install prints the accuracy-unvalidated banner" \
  "$(printf '%s\n' "$T3OUT" | grep -qF "$BANNER" && echo yes || echo no)" "yes"
rm -rf "$T3"

# manual install.sh: HOME/CLAUDE_CONFIG_DIR override kept hermetic (install.sh already reads
# CLAUDE_CONFIG_DIR, falling back to $HOME/.claude — see scripts/install.sh:13)
T4="$(mktemp -d)"
CLAUDE_CONFIG_DIR="$T4" bash "$REPO/scripts/install.sh" --copy >/dev/null 2>&1
check "install.sh ships every repo commands/*.md" \
  "$(sorted_basenames "$T4/commands")" \
  "$(sorted_basenames "$REPO/commands")"
rm -rf "$T4"

# === pi mcp.json merge cases ===

# case 1: pre-existing .pi/mcp.json with a foreign server "foo" -> BOTH "foo" and
# "playwright-qa" present afterwards; a .bak backup of the pre-existing file exists.
T5="$(mktemp -d)"
mkdir -p "$T5/.pi"
cat > "$T5/.pi/mcp.json" <<'JSON'
{
  "mcpServers": {
    "foo": { "command": "foo-cmd", "args": [] }
  }
}
JSON
bash "$REPO/harnesses/pi/install-pi.sh" "$T5" >/dev/null 2>&1
check "pi-merge case1: foreign key 'foo' preserved" \
  "$(jbool "$T5/.pi/mcp.json" '.mcpServers|has("foo")' '"foo" in d["mcpServers"]')" "true"
check "pi-merge case1: 'playwright-qa' added" \
  "$(jbool "$T5/.pi/mcp.json" '.mcpServers|has("playwright-qa")' '"playwright-qa" in d["mcpServers"]')" "true"
check "pi-merge case1: backup written" \
  "$([ -f "$T5/.pi/mcp.json.bak-qa-e2e-pilot" ] && echo yes || echo no)" "yes"
check "pi-merge case1: backup has the original foreign-only content" \
  "$(jbool "$T5/.pi/mcp.json.bak-qa-e2e-pilot" '.mcpServers|has("foo") and (has("playwright-qa")|not)' '"foo" in d["mcpServers"] and "playwright-qa" not in d["mcpServers"]')" "true"
rm -rf "$T5"

# case 2: no pre-existing mcp.json -> file equals the snippet content
T6="$(mktemp -d)"
bash "$REPO/harnesses/pi/install-pi.sh" "$T6" >/dev/null 2>&1
check "pi-merge case2: matches snippet (no pre-existing file)" \
  "$(cat "$T6/.pi/mcp.json" 2>/dev/null)" \
  "$(cat "$REPO/harnesses/pi/mcp.snippet")"
rm -rf "$T6"

# case 3 (no-engine fallback): PATH masked of jq AND python3 -> installer does NOT overwrite
# the existing file; prints the snippet + a merge-it-yourself message (mirrors the codex/
# opencode print-and-ask wording). Build a scratch PATH containing every real executable
# EXCEPT jq/python(3) so the rest of the installer (bash, cp, mkdir, git, ...) still works.
shopt -s nullglob
MASKDIR="$(mktemp -d)"
IFS=':' read -ra PDIRS <<< "$PATH"
for d in "${PDIRS[@]}"; do
  [ -d "$d" ] || continue
  for f in "$d"/*; do
    [ -x "$f" ] && [ -f "$f" ] || continue
    b="$(basename "$f")"
    case "$b" in jq|python|python2*|python3*) continue ;; esac
    [ -e "$MASKDIR/$b" ] || ln -s "$f" "$MASKDIR/$b" 2>/dev/null
  done
done
shopt -u nullglob

T7="$(mktemp -d)"
mkdir -p "$T7/.pi"
printf '{\n  "mcpServers": {\n    "foo": { "command": "foo-cmd" }\n  }\n}\n' > "$T7/.pi/mcp.json"
ORIG="$(cat "$T7/.pi/mcp.json")"
OUT="$(PATH="$MASKDIR" bash "$REPO/harnesses/pi/install-pi.sh" "$T7" 2>&1 || true)"
check "pi-merge case3: existing file left untouched" "$(cat "$T7/.pi/mcp.json")" "$ORIG"
check "pi-merge case3: prints a merge-it-yourself message" \
  "$(printf '%s\n' "$OUT" | grep -qi 'merge this into' && echo yes || echo no)" "yes"
check "pi-merge case3: prints the snippet content" \
  "$(printf '%s\n' "$OUT" | grep -q 'playwright-qa' && echo yes || echo no)" "yes"
rm -rf "$T7" "$MASKDIR"

# === pi-merge dual-engine parity: a STALE pre-existing playwright-qa entry (extra sub-key,
# e.g. "cwd") must be fully REPLACED by the snippet's entry, not deep-merged with it — under
# BOTH engines. jq's `.[0] * .[1]` is a recursive merge, so it was preserving the stale
# sub-key while the python3 leg (dict.update) was already replacing the whole entry —
# reviewer-reported divergence. ===
pi_merge_parity_case() { # <label> <PATH-override-or-empty>
  local label="$1" pathoverride="$2" T
  T="$(mktemp -d)"; mkdir -p "$T/.pi"
  cat > "$T/.pi/mcp.json" <<'JSON'
{
  "mcpServers": {
    "foo": { "command": "foo-cmd", "args": [] },
    "playwright-qa": { "command": "npx", "args": ["-y", "@playwright/mcp@0.0.1"], "cwd": "/stale" }
  }
}
JSON
  if [ -n "$pathoverride" ]; then
    PATH="$pathoverride" bash "$REPO/harnesses/pi/install-pi.sh" "$T" >/dev/null 2>&1
  else
    bash "$REPO/harnesses/pi/install-pi.sh" "$T" >/dev/null 2>&1
  fi
  check "$label: foreign key 'foo' intact" \
    "$(jbool "$T/.pi/mcp.json" '.mcpServers|has("foo")' '"foo" in d["mcpServers"]')" "true"
  check "$label: playwright-qa equals snippet entry exactly (stale sub-key gone)" \
    "$(jcanon "$T/.pi/mcp.json" '.mcpServers."playwright-qa"' 'd["mcpServers"]["playwright-qa"]')" \
    "$(jcanon "$REPO/harnesses/pi/mcp.snippet" '.mcpServers."playwright-qa"' 'd["mcpServers"]["playwright-qa"]')"
  rm -rf "$T"
}

# jq leg (PATH untouched — this box has jq)
pi_merge_parity_case "pi-merge parity (jq)" ""

# python3 leg: mask ONLY jq off PATH (keep python3), same scratch-PATH technique as case 3.
shopt -s nullglob
MASKDIR_NOJQ="$(mktemp -d)"
IFS=':' read -ra PDIRS2 <<< "$PATH"
for d in "${PDIRS2[@]}"; do
  [ -d "$d" ] || continue
  for f in "$d"/*; do
    [ -x "$f" ] && [ -f "$f" ] || continue
    b="$(basename "$f")"
    [ "$b" = "jq" ] && continue
    [ -e "$MASKDIR_NOJQ/$b" ] || ln -s "$f" "$MASKDIR_NOJQ/$b" 2>/dev/null
  done
done
shopt -u nullglob
pi_merge_parity_case "pi-merge parity (python3, jq masked)" "$MASKDIR_NOJQ"
rm -rf "$MASKDIR_NOJQ"

# === the runtime scripts ship beside the skills, and the browser driver works from there ===
# Hooks fail open, so a green navigate proves little by itself: the record, a refused write and the
# action log are checked too. No real browser: tests/browser-driver's fake stands in.
runtime_case() { # <label> <installed root: skills/ and scripts/ live here> <project>
  local label="$1" eng="$2" proj="$3" out rc b
  b="$eng/skills/driving-browser-qa/../../scripts/browser.sh"
  mkdir -p "$proj/.qa/runs/r1" "$proj/fake/bin" "$proj/fake/state"
  echo r1 > "$proj/.qa/runs/latest"
  echo '{"baseUrl":"http://app.test","browser":{"driver":"both"}}' > "$proj/.qa/config.json"
  ln -s "$REPO/tests/browser-driver/fake-agent-browser.js" "$proj/fake/bin/agent-browser"
  run_b() { (cd "$proj" && env -u CLAUDE_PLUGIN_ROOT HOME="$proj/fake" QA_BROWSER_TEST=1 QA_BROWSER_BIN="$proj/fake/bin/agent-browser" FAKE_AB_DIR="$proj/fake/state" QA_BROWSER_SETTLE_MS=0 bash "$b" "$@" 2>&1); }
  out="$(run_b driver)"; check "$label: browser.sh driver runs" "$?" "0"
  check "$label: it prints the choice" "$(printf '%s' "$out" | grep -c '"driver":"both"')" "1"
  run_b browser_navigate '{"url":"http://app.test/1"}' >/dev/null; check "$label: browser_navigate works" "$?" "0"
  check "$label: the navigation and its load window are recorded" \
    "$(grep -o 'agent-browser__browser_[a-z_]*' "$proj/.qa/runs/r1/toolstream.jsonl" 2>/dev/null | tr '\n' ' ')" \
    "agent-browser__browser_navigate agent-browser__browser_network_requests "
  run_b browser_evaluate '{"function":"() => localStorage.setItem(\"a\",\"b\")"}' >/dev/null; check "$label: the live gate refuses a write" "$?" "2"
  run_b browser_evaluate "{\"filename\":\"$eng/skills/detecting-interaction-ux/scripts/overlay-stack.js\",\"then\":\"window.__overlayStack.extractOverlayStack()\"}" >/dev/null
  check "$label: a shipped page script is accepted" "$?" "0"
  check "$label: session-log prints a path" "$(run_b session-log | grep -c '"path":".qa/runs/r1/')" "1"
  run_b close-run >/dev/null; check "$label: close-run works" "$?" "0"
  local f miss=""
  for f in scripts/{qa-verify,provenance,toolstream,session-preflight,profile,census,journeys,data-policy,known-defects,bug-export,render-report,qa-dashboard,classify-finding}.sh \
           scripts/render-report.js adapters/census/generic.sh harness-profiles.json; do [ -f "$eng/$f" ] || miss="$miss $f"; done
  check "$label: every runtime file is there" "$miss" ""
  check "$label: build, test and CI files stay out" "$(cd "$eng/scripts" 2>/dev/null && ls -d tests build-adapter.sh run-engine-ci.sh install.sh 2>/dev/null | tr '\n' ' ')" ""
}
for spec in codex:.agents pi:.pi/agents opencode:.opencode; do
  h="${spec%%:*}"; T="$(mktemp -d)"
  bash "$REPO/harnesses/$h/install-$h.sh" "$T" >/dev/null 2>&1
  runtime_case "$h" "$T/${spec#*:}" "$T"; rm -rf "$T"
done
for mode in "" --copy; do
  T="$(mktemp -d)"; mkdir -p "$T/claude" "$T/proj"
  CLAUDE_CONFIG_DIR="$T/claude" bash "$REPO/scripts/install.sh" $mode >/dev/null 2>&1
  if [ -n "$mode" ]; then runtime_case "install.sh --copy" "$T/claude" "$T/proj"
  else check "install.sh (links): the driver is found from the skill" "$(cd "$T/proj" && env -u CLAUDE_PLUGIN_ROOT bash "$T/claude/skills/driving-browser-qa/../../scripts/browser.sh" driver | grep -c '"driver"')" "1"; fi
  rm -rf "$T"
done

PIN="$(sed -n "s/^const PLAYWRIGHT_MCP_VERSION = '\(.*\)';$/\1/p" "$REPO/scripts/browser/install.js")"
check "every snippet pins the driver's Playwright version ($PIN)" "$(grep -lF "@playwright/mcp@$PIN\"" "$REPO"/harnesses/*/mcp.snippet | wc -l | tr -d ' ')" "3"
check "every snippet uses Playwright's own browser" "$(grep -lE '"--browser", "chromium"' "$REPO"/harnesses/*/mcp.snippet | wc -l | tr -d ' ')" "3"

# someone else's file of the same name is kept as a backup; ours is replaced without one, and
# --uninstall removes only what was installed
T="$(mktemp -d)"; mkdir -p "$T/scripts"; echo mine > "$T/scripts/census.sh"; echo other > "$T/scripts/other.sh"
CLAUDE_CONFIG_DIR="$T" bash "$REPO/scripts/install.sh" --copy >/dev/null 2>&1
check "a foreign script is backed up" "$(cat "$T/scripts/census.sh.bak-qa-e2e-pilot" 2>/dev/null)" "mine"
CLAUDE_CONFIG_DIR="$T" bash "$REPO/scripts/install.sh" --copy >/dev/null 2>&1
check "a second install keeps that backup" "$(cat "$T/scripts/census.sh.bak-qa-e2e-pilot" 2>/dev/null)" "mine"
CLAUDE_CONFIG_DIR="$T" bash "$REPO/scripts/install.sh" --uninstall >/dev/null 2>&1
check "uninstall gives the foreign script back" "$(cat "$T/scripts/census.sh" 2>/dev/null)" "mine"
check "uninstall leaves other scripts and removes ours" "$(ls "$T/scripts" | tr '\n' ' ')" "census.sh other.sh "
rm -rf "$T"

# --- copy-runtime.sh never loses a file of the person's own ---------------------------------------
# A small engine, so a version change and a stop half way can be made.
W="$(mktemp -d)"; E="$W/engine"; D="$W/dest"; F="$D/scripts/a.sh"
mkdir -p "$E/scripts/browser" "$E/adapters/census" "$E/.qa"; cp "$REPO"/scripts/copy-runtime.* "$E/scripts/"
echo a1 > "$E/scripts/a.sh"; echo b1 > "$E/scripts/b.sh"; echo c1 > "$E/scripts/browser/c.js"; echo g > "$E/adapters/census/generic.sh"; echo '{}' > "$E/harness-profiles.json"; echo '{}' > "$E/.qa/config.json.example"
cr() { ( bash "$E/scripts/copy-runtime.sh" "$D" "$@" > "$W/out" 2>&1; exit $? ) 2>/dev/null; }
new() { chmod -R u+w "$W/dest" 2>/dev/null; rm -rf "$W/dest"; mkdir -p "$D/scripts"; echo a1 > "$E/scripts/a.sh"; echo b1 > "$E/scripts/b.sh"; }
new; echo mine > "$F"; cr; mv "$D/scripts/b.sh" "$W/b"; mkdir "$D/scripts/b.sh"; touch "$D/scripts/b.sh/x"
cr --remove; cr --remove; check "a repeated removal keeps the file it gave back" "$(cat "$F")" "mine"
new; echo mine > "$F"; cr; node -e 'const p=process.argv[1],fs=require("fs"),d=JSON.parse(fs.readFileSync(p));d.files["scripts/a.sh"].removing=true;fs.writeFileSync(p,JSON.stringify(d))' "$D/scripts/.qa-e2e-pilot-files"; mv "$F.bak-qa-e2e-pilot" "$F"
cr --remove; check "a removal stopped after giving a file back does not delete it" "$(cat "$F")" "mine"
new; echo mine > "$F"; cat > "$W/die.js" <<'JS'
const fs = require('fs'), n = Number(process.env.DIE_AT); let i = 0;
for (const f of ['renameSync', 'unlinkSync', 'copyFileSync', 'linkSync']) { const o = fs[f]; fs[f] = (...a) => { if (++i === n) process.kill(process.pid, 'SIGKILL'); return o.apply(fs, a); }; }
JS
LOST=""; for n in $(seq 1 24); do for then in "" --remove; do
  new; echo mine > "$F"; DIE_AT=$n NODE_OPTIONS="--require $W/die.js" cr; echo a2 > "$E/scripts/a.sh"; cr $then; [ -n "$then" ] || { [ "$(cat "$F")" = a2 ] || LOST="$LOST install:$n"; cr --remove; }
  [ "$(cat "$F" 2>/dev/null)" = mine ] || LOST="$LOST stop:$n$then"
  new; echo mine > "$F"; cr; DIE_AT=$n NODE_OPTIONS="--require $W/die.js" cr --remove; cr --remove; [ "$(cat "$F" 2>/dev/null)" = mine ] || LOST="$LOST remove:$n"
done; done; check "a stop at any step loses nothing" "$LOST" ""
check "and leaves no half-written files" "$(find "$D" -name '*qa-e2e-pilot-tmp-*' -o -name '*pilot-lock' | wc -l | tr -d ' ')" "0"
cat > "$W/slow.js" <<'JS'
const fs = require('fs'); for (const f of ['renameSync', 'linkSync']) { const o = fs[f]; fs[f] = (...a) => { Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, Math.random() * 12); return o.apply(fs, a); }; }
JS
LOST=""; for n in 1 2 3 4 5 6 7 8; do new; echo mine > "$F"
  for i in 1 2 3 4; do NODE_OPTIONS="--require $W/slow.js" bash "$E/scripts/copy-runtime.sh" "$D" >/dev/null 2>&1 & done; wait
  [ "$(cat "$F")" = a1 ] || LOST="$LOST install:$n"; cr --remove; [ "$(cat "$F" 2>/dev/null)" = mine ] || LOST="$LOST lost:$n"
done; check "installs at the same time lose nothing" "$LOST" ""
new; echo x > "$D/scripts/deploy.sh"; H="$(node -e 'console.log(require("crypto").createHash("sha256").update("x\n").digest("hex"))')"
echo "{\"files\":{\"scripts/deploy.sh\":{\"sha\":[\"$H\"],\"backup\":null}}}" > "$D/scripts/.qa-e2e-pilot-files"; cr; check "a listed file that we do not ship is moved aside, not deleted" "$(cat "$D/scripts/deploy.sh.removed-qa-e2e-pilot")" "x"
new; echo mine > "$F"; echo older > "$F.bak-qa-e2e-pilot"; cr; cr --remove; check "a backup that was already there stays" "$(cat "$F.bak-qa-e2e-pilot"; cat "$F")" "older
mine"
new; cr; echo edited > "$F"; echo a2 > "$E/scripts/a.sh"; cr; check "an edited file is kept at a reinstall" "$(cat "$F.edited-qa-e2e-pilot"; cat "$F")" "edited
a2"
echo edited2 > "$F"; cr --remove; check "and at a removal" "$(cat "$F")" "edited2"
new; echo a1 > "$F"; cr; cr --remove; check "a person's own identical file stays" "$(cat "$F" 2>/dev/null)" "a1"
new; cr; echo keep > "$W/secret"; cp "$W/secret" "$D/x"; H="$(node -e 'console.log(require("crypto").createHash("sha256").update("keep\n").digest("hex"))')"
node -e 'const [p,h]=process.argv.slice(1),fs=require("fs"),d=JSON.parse(fs.readFileSync(p));for(const k of ["scripts/../../secret","../secret","/etc/x","x"])d.files[k]={sha:[h],backup:null};fs.writeFileSync(p,JSON.stringify(d))' "$D/scripts/.qa-e2e-pilot-files" "$H"
cr; cr --remove; check "list entries outside our own files are ignored" "$(cat "$W/secret" "$D/x" 2>/dev/null | tr '\n' ' ')" "keep keep "
new; rmdir "$D/scripts"; ln -s "$E/scripts" "$D/scripts"; cr --own-folder; check "a link into the engine is refused" "$?" "1"; check "and the engine is unchanged" "$(cat "$E/scripts/a.sh"; ls "$E/scripts" | tr '\n' ' ')" "a1
a.sh b.sh browser copy-runtime.js copy-runtime.sh "
new; rmdir "$D/scripts"; mkdir -p "$W/away"; ln -s "$W/away" "$D/scripts"; cr; check "a link out of the project is refused" "$? $(ls "$W/away" | wc -l | tr -d ' ')" "1 0"
cr --own-folder; check "a person's own linked folder works" "$? $(cat "$W/away/a.sh")" "0 a1"; cr --remove --own-folder; check "and is cleaned up" "$(ls -A "$W/away" | wc -l | tr -d ' ')" "0"
new; ln -s /nowhere "$F"; cr; cr --remove; check "a link to nothing is given back" "$(readlink "$F")" "/nowhere"
new; echo mine > "$D/scripts/b.sh"; cr; rm "$E/scripts/b.sh"; cr; check "a file we no longer ship gives the original back" "$(cat "$D/scripts/b.sh")" "mine"
new; echo not-json > "$D/scripts/.qa-e2e-pilot-files"; echo mine > "$F"; cr; check "an unreadable list changes nothing" "$? $(cat "$F")" "1 mine"
rm -rf "$W"

echo "---"; echo "PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
