#!/usr/bin/env bash
# Tests for scripts/provenance.sh (Plan H2 Task 3, spec §5.4) + the
# --source-ref addition to skills/checkpointing-qa-memory/scripts/record-evidence.sh.
#
# Covers: a bake whose readBack is CONTAINED in a captured toolstream
# responseBody -> bound; a bake whose value is in NO captured response ->
# unbound (the forgery signal); no toolstream file at all -> no-toolstream
# (a degrade, distinct from unbound); an action-trace whose sessionCalls
# correspond to a captured browser_* call -> bound, an EXPLICITLY EMPTY
# sessionCalls -> unbound (the AC-1 forged-trace pattern); an explicit
# provenance.sourceRef resolving to a real toolstream entry -> bound
# (bypassing containment even when the value itself is nowhere in the
# toolstream), a dangling sourceRef -> unbound. Every provenance.sh
# assertion runs under BOTH jq and the QA_ENGINE=python3 fallback (provenance.sh
# honors QA_ENGINE the same way toolstream.sh does); one additional sub-case
# exercises record-evidence.sh's --source-ref writer itself under the
# python3-fallback (jq masked from PATH), since record-evidence.sh does NOT
# honor QA_ENGINE (same idiom as tests/checkpoint/run.sh's fakebin cases).
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
PROV="$HERE/../../scripts/provenance.sh"
TOOLSTREAM="$HERE/../../scripts/toolstream.sh"
REC="$HERE/../../skills/checkpointing-qa-memory/scripts/record-evidence.sh"
PASS=0; FAIL=0
check() { if [[ "$2" == "$3" ]]; then echo "ok   - $1"; PASS=$((PASS+1)); else echo "FAIL - $1 (got '$2' want '$3')"; FAIL=$((FAIL+1)); fi; }
WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT

# ---------------------------------------------------------------------------
# Fixture setup (run r1): a toolstream with two captured events — a Bash
# call whose responseBody carries a real backend read-back value, and a
# captured browser_click — plus a bake artifact whose value is genuinely
# contained, one whose value is nowhere in the toolstream (forged), and two
# action-trace artifacts (matching session call / explicitly empty).
# ---------------------------------------------------------------------------
( cd "$WORK" && bash "$TOOLSTREAM" append r1 '{"tool":"Bash","args":{"command":"curl .../api/founders/1"},"resultDigest":{"len":0,"sha256":"x"},"responseBody":"{\"id\":1,\"name\":\"Alice Founder\",\"equity\":42}"}' >/dev/null )
SEQ1="$(jq -r '.seq' < "$WORK/.qa/runs/r1/toolstream.jsonl" | sed -n 1p)"
( cd "$WORK" && bash "$TOOLSTREAM" append r1 '{"tool":"mcp__plugin_playwright_playwright__browser_click","args":{"element":"Add founder","ref":"e12"},"resultDigest":{"len":0,"sha256":"y"},"responseBody":""}' >/dev/null )

BAKE_BOUND="$( cd "$WORK" && bash "$REC" r1 C1 bake --read-back '{"name":"Alice Founder","equity":42}' --multiplicity 1 )"
BAKE_UNBOUND="$( cd "$WORK" && bash "$REC" r1 C2 bake --read-back '{"name":"Ghost Value Not Captured 999"}' --multiplicity 1 )"
ACTION_BOUND="$( cd "$WORK" && bash "$REC" r1 C4 action-trace --steps '[{"tool":"browser_click","phase":"act"}]' --session-calls '[{"class":"human-path","mutating":true,"code":"await page.locator(\"#add\").click();"}]' )"
BAKE_SOURCEREF_BOUND="$( cd "$WORK" && bash "$REC" r1 C6 bake --read-back '{"anything":"NOT-IN-TOOLSTREAM-XYZ"}' --multiplicity 1 --source-ref "seq:${SEQ1}" )"
# 0.9.0: record-evidence.sh now REFUSES an explicit empty --session-calls and a
# dangling --source-ref at record time, so these two forgery-shaped artifacts
# are written directly (an older writer, or a hand-forged file) — provenance.sh
# must keep calling both unbound.
mkdir -p "$WORK/.qa/runs/r1/evidence/C5" "$WORK/.qa/runs/r1/evidence/C7"
printf '%s' '{"criterion_id":"C5","run_id":"r1","kind":"action-trace","actionUnderTest":"","steps":[{"tool":"browser_click","phase":"act"}],"sessionCalls":[]}' > "$WORK/.qa/runs/r1/evidence/C5/action-trace.json"
ACTION_UNBOUND="evidence/C5/action-trace.json"
printf '%s' '{"criterion_id":"C7","run_id":"r1","kind":"bake","readBack":{"anything":"NOT-IN-TOOLSTREAM-XYZ"},"multiplicity":"1","provenance":{"sourceRef":"seq:9999","boundAt":"2026-10-01T00:00:00Z"}}' > "$WORK/.qa/runs/r1/evidence/C7/bake-read-back.json"
BAKE_SOURCEREF_DANGLING="evidence/C7/bake-read-back.json"

# run r2big: an event larger than a pipe holds must still be found (it was refused as "names no event").
mkdir -p "$WORK/.qa/runs/r2big"; jq -cn '{seq:1,tool:"mcp__x__browser_evaluate",args:{function:("line\n"*60000)}}' > "$WORK/.qa/runs/r2big/toolstream.jsonl"
check "a --source-ref to a large event is accepted" "$( cd "$WORK" && bash "$REC" r2big C1 probe --status 403 --shape '{}' --ok true --source-ref seq:1 2>/dev/null )" "evidence/C1/network-response.json"

# run r3: evidence recorded, but NO toolstream.jsonl ever written for it.
BAKE_NOTOOLSTREAM="$( cd "$WORK" && bash "$REC" r3 C1 bake --read-back '{"x":1}' --multiplicity 1 )"

run_check() { # <engine: "" | python3> <run-id> <artifact-rel-path (relative to the run dir)>
  local engine="$1" run="$2" artifact="$3"
  if [[ -n "$engine" ]]; then
    ( cd "$WORK" && QA_ENGINE="$engine" bash "$PROV" check "$run" ".qa/runs/$run/$artifact" )
  else
    ( cd "$WORK" && bash "$PROV" check "$run" ".qa/runs/$run/$artifact" )
  fi
}

for ENGINE in "" python3; do
  LABEL="${ENGINE:-jq(default)}"

  check "[$LABEL] bake containment -> bound" \
    "$(run_check "$ENGINE" "r1" "$BAKE_BOUND")" "bound"

  check "[$LABEL] bake no matching capture -> unbound (forgery signal)" \
    "$(run_check "$ENGINE" "r1" "$BAKE_UNBOUND")" "unbound"

  check "[$LABEL] no toolstream file at all -> no-toolstream (degrade, not unbound)" \
    "$(run_check "$ENGINE" "r3" "$BAKE_NOTOOLSTREAM")" "no-toolstream"

  check "[$LABEL] action-trace sessionCalls matching a captured browser_* call -> bound" \
    "$(run_check "$ENGINE" "r1" "$ACTION_BOUND")" "bound"

  check "[$LABEL] action-trace with explicitly empty sessionCalls -> unbound (AC-1 pattern)" \
    "$(run_check "$ENGINE" "r1" "$ACTION_UNBOUND")" "unbound"

  check "[$LABEL] explicit sourceRef resolving to a real toolstream entry -> bound (bypasses containment)" \
    "$(run_check "$ENGINE" "r1" "$BAKE_SOURCEREF_BOUND")" "bound"

  check "[$LABEL] dangling sourceRef (no such captured seq) -> unbound" \
    "$(run_check "$ENGINE" "r1" "$BAKE_SOURCEREF_DANGLING")" "unbound"
done

# ---------------------------------------------------------------------------
# Watch (a): containment handles readBack as a SCALAR, an OBJECT (key or
# leaf), and an ARRAY (element) — three separate artifacts, one per shape,
# each genuinely contained in a captured responseBody.
# ---------------------------------------------------------------------------
( cd "$WORK" && bash "$TOOLSTREAM" append shapes '{"tool":"Bash","args":{},"resultDigest":{"len":0,"sha256":"z"},"responseBody":"{\"founders\":[{\"id\":7,\"equityPct\":33.5}],\"scalarField\":\"exact-scalar-marker\"}"}' >/dev/null )

BAKE_SCALAR="$( cd "$WORK" && bash "$REC" shapes S1 bake --read-back '"exact-scalar-marker"' --multiplicity 1 )"
check "[scalar] readBack scalar contained -> bound" \
  "$(run_check "" "shapes" "$BAKE_SCALAR")" "bound"

BAKE_OBJ_KEY="$( cd "$WORK" && bash "$REC" shapes S2 bake --read-back '{"equityPct":33.5,"unrelatedKey":"nowhere"}' --multiplicity 1 )"
check "[object] readBack leaf value contained -> bound" \
  "$(run_check "" "shapes" "$BAKE_OBJ_KEY")" "bound"

BAKE_ARRAY="$( cd "$WORK" && bash "$REC" shapes S3 bake --read-back '[{"id":7}]' --multiplicity N )"
check "[array] readBack element leaf contained -> bound" \
  "$(run_check "" "shapes" "$BAKE_ARRAY")" "bound"

# ---------------------------------------------------------------------------
# Back-compat: record-evidence.sh WITHOUT --source-ref never writes a
# `provenance` key at all (today's exact shape) — bake, probe, action-trace.
# ---------------------------------------------------------------------------
check "back-compat: bake without --source-ref has no provenance key" \
  "$(jq -e 'has("provenance")' "$WORK/.qa/runs/r1/$BAKE_BOUND" 2>&1)" "false"
PROBE_NOREF="$( cd "$WORK" && bash "$REC" r1 CP1 probe --status 200 --shape '{"ok":true}' --ok true )"
check "back-compat: probe without --source-ref has no provenance key" \
  "$(jq -e 'has("provenance")' "$WORK/.qa/runs/r1/$PROBE_NOREF" 2>&1)" "false"
check "back-compat: action-trace without --source-ref has no provenance key" \
  "$(jq -e 'has("provenance")' "$WORK/.qa/runs/r1/$ACTION_BOUND" 2>&1)" "false"

# provenance shape when --source-ref IS given: {sourceRef, boundAt}
check "provenance shape: sourceRef recorded verbatim" \
  "$(jq -r '.provenance.sourceRef' "$WORK/.qa/runs/r1/$BAKE_SOURCEREF_BOUND")" "seq:${SEQ1}"
check "provenance shape: boundAt is an ISO-8601 UTC timestamp" \
  "$(jq -r '.provenance.boundAt | test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T")' "$WORK/.qa/runs/r1/$BAKE_SOURCEREF_BOUND")" "true"

# ---------------------------------------------------------------------------
# probe kind: shape/status containment -> bound; unrelated -> unbound.
# ---------------------------------------------------------------------------
( cd "$WORK" && bash "$TOOLSTREAM" append r1 '{"tool":"Bash","args":{},"resultDigest":{"len":0,"sha256":"p"},"responseBody":"{\"error\":\"Forbidden\",\"code\":403}"}' >/dev/null )
PROBE_BOUND="$( cd "$WORK" && bash "$REC" r1 CP2 probe --status 403 --shape '{"error":"Forbidden"}' --ok true )"
check "probe: status/shape contained in a captured response -> bound" \
  "$(run_check "" "r1" "$PROBE_BOUND")" "bound"
PROBE_UNBOUND="$( cd "$WORK" && bash "$REC" r1 CP3 probe --status 999 --shape '{"nonexistent":"nope-never-captured-anywhere"}' --ok false )"
check "probe: value in no captured response -> unbound" \
  "$(run_check "" "r1" "$PROBE_UNBOUND")" "unbound"

# ---------------------------------------------------------------------------
# record-evidence.sh python3-fallback: --source-ref writer produces the SAME
# provenance shape when jq is masked from PATH (mirrors tests/checkpoint's
# fakebin idiom — record-evidence.sh does not honor QA_ENGINE, only PATH).
# ---------------------------------------------------------------------------
if command -v jq >/dev/null 2>&1 && command -v python3 >/dev/null 2>&1; then
  BASH_BIN="$(command -v bash)"
  FAKEBIN="$WORK/fakebin"
  mkdir -p "$FAKEBIN"
  for tool in date mkdir mv rm cat dirname sed wc python3 tr head awk node; do
    TOOL_PATH="$(command -v "$tool" 2>/dev/null || true)"
    [[ -n "$TOOL_PATH" ]] && ln -sf "$TOOL_PATH" "$FAKEBIN/$tool"
  done

  PY_BAKE_REF="$( cd "$WORK" && PATH="$FAKEBIN" "$BASH_BIN" "$REC" r1 CPY1 bake --read-back '{"a":1}' --multiplicity 1 --source-ref "seq:${SEQ1}" )"
  check "py-fallback: --source-ref writer produces a provenance key" \
    "$(jq -e 'has("provenance")' "$WORK/.qa/runs/r1/$PY_BAKE_REF")" "true"
  check "py-fallback: --source-ref value recorded verbatim" \
    "$(jq -r '.provenance.sourceRef' "$WORK/.qa/runs/r1/$PY_BAKE_REF")" "seq:${SEQ1}"
  check "py-fallback: sourceRef resolves bound (provenance.sh QA_ENGINE=python3)" \
    "$(run_check "python3" "r1" "$PY_BAKE_REF")" "bound"

  PY_BAKE_NOREF="$( cd "$WORK" && PATH="$FAKEBIN" "$BASH_BIN" "$REC" r1 CPY2 bake --read-back '{"a":1}' --multiplicity 1 )"
  check "py-fallback: bake WITHOUT --source-ref still has no provenance key" \
    "$(jq -e 'has("provenance")' "$WORK/.qa/runs/r1/$PY_BAKE_NOREF" 2>&1)" "false"

  echo "note - py-fallback sub-case: RAN (jq masked from PATH via a restricted fakebin)"
else
  echo "SKIP - py-fallback sub-case: jq or python3 not present on this host"
fi

# ---------------------------------------------------------------------------
# Fix: action-trace forgery paths.
#   Fix 1 (Critical) — jq's call_matches human-path branch used to rebind
#     `.` before contains(), making "$t contains $t" -- vacuously always
#     true on ANY captured browser_* call, even a bare navigate.
#   Fix 2 (Important) — the `class` catch-all used to bind on ANY captured
#     browser_* call regardless of class, letting a forged
#     `class:"other"` sessionCall (the real value parse-session-log.js
#     emits for navigate/wait) bind on a navigate-only run.
# run r2: toolstream has ONLY navigation/observation captures -- browser_navigate
# and browser_snapshot -- deliberately NO interaction tool (click/type/...).
# ---------------------------------------------------------------------------
( cd "$WORK" && bash "$TOOLSTREAM" append r2 '{"tool":"mcp__plugin_playwright_playwright__browser_navigate","args":{"url":"https://example.test/"},"resultDigest":{"len":0,"sha256":"n"},"responseBody":""}' >/dev/null )
( cd "$WORK" && bash "$TOOLSTREAM" append r2 '{"tool":"mcp__plugin_playwright_playwright__browser_snapshot","args":{},"resultDigest":{"len":0,"sha256":"s"},"responseBody":""}' >/dev/null )

ACTION_FORGED_HUMANPATH="$( cd "$WORK" && bash "$REC" r2 F1 action-trace --steps '[{"tool":"browser_click","phase":"act"}]' --session-calls '[{"class":"human-path","mutating":true,"code":"fabricated -- never actually run"}]' )"
ACTION_FORGED_OTHER="$( cd "$WORK" && bash "$REC" r2 F2 action-trace --steps '[{"tool":"browser_click","phase":"act"}]' --session-calls '[{"class":"other","mutating":false,"code":"fabricated -- never actually run"}]' )"

# run r4: a genuine captured interaction (browser_click) and a genuine
# captured browser_evaluate, to prove the tightened check does NOT produce
# false-unbound on real activity.
( cd "$WORK" && bash "$TOOLSTREAM" append r4 '{"tool":"mcp__plugin_playwright_playwright__browser_click","args":{"element":"Submit","ref":"e1"},"resultDigest":{"len":0,"sha256":"c"},"responseBody":""}' >/dev/null )
( cd "$WORK" && bash "$TOOLSTREAM" append r4 '{"tool":"mcp__plugin_playwright_playwright__browser_evaluate","args":{"function":"() => document.title"},"resultDigest":{"len":0,"sha256":"e"},"responseBody":""}' >/dev/null )

ACTION_LEGIT_HUMANPATH="$( cd "$WORK" && bash "$REC" r4 F3 action-trace --steps '[{"tool":"browser_click","phase":"act"}]' --session-calls '[{"class":"human-path","mutating":true,"code":"await page.locator(\"#submit\").click();"}]' )"
ACTION_LEGIT_EVALUATE="$( cd "$WORK" && bash "$REC" r4 F4 action-trace --steps '[{"tool":"browser_evaluate","phase":"act"}]' --session-calls '[{"class":"evaluate","mutating":false,"code":"await page.evaluate(() => document.title);"}]' )"

for ENGINE in "" python3; do
  LABEL="${ENGINE:-jq(default)}"

  check "[$LABEL] Fix 1: forged class:human-path sessionCall + navigate-only toolstream (no interaction) -> unbound" \
    "$(run_check "$ENGINE" "r2" "$ACTION_FORGED_HUMANPATH")" "unbound"

  check "[$LABEL] Fix 2: forged class:other sessionCall + navigate-only toolstream -> unbound (no catch-all)" \
    "$(run_check "$ENGINE" "r2" "$ACTION_FORGED_OTHER")" "unbound"

  check "[$LABEL] legit class:human-path sessionCall + captured browser_click -> bound (no false-unbound)" \
    "$(run_check "$ENGINE" "r4" "$ACTION_LEGIT_HUMANPATH")" "bound"

  check "[$LABEL] legit class:evaluate sessionCall + captured browser_evaluate -> bound" \
    "$(run_check "$ENGINE" "r4" "$ACTION_LEGIT_EVALUATE")" "bound"
done

# --- audit-2 W1-3: one torn line must not blank the whole toolstream --------
# The suite's existing `run_check <engine> <run> <artifact>` helper returns the
# binding string and its engine loop is `for ENGINE in "" python3` ("" = jq
# default) — reuse both, plus a full-JSON byte-parity capture:
printf '%s' '{"tool":"Bash","args"' >> "$WORK/.qa/runs/r1/toolstream.jsonl"   # torn, no newline term
for ENGINE in "" python3; do
  LABEL="${ENGINE:-jq(default)}"
  check "[$LABEL] torn line: genuine bake still binds" \
    "$(run_check "$ENGINE" "r1" "$BAKE_BOUND")" "bound"
done
TORN_J="$( cd "$WORK" && QA_ENGINE=""      bash "$PROV" check r1 ".qa/runs/r1/$BAKE_BOUND" 2>"$WORK/torn-j.err" )"
TORN_P="$( cd "$WORK" && QA_ENGINE=python3 bash "$PROV" check r1 ".qa/runs/r1/$BAKE_BOUND" 2>"$WORK/torn-p.err" )"
check "torn line: engines byte-identical" "$TORN_J" "$TORN_P"
check "torn line: jq leg warns with skipped count" \
  "$(grep -c 'skipped 1 unparseable' "$WORK/torn-j.err" || true)" "1"
check "torn line: python leg warns with skipped count" \
  "$(grep -c 'skipped 1 unparseable' "$WORK/torn-p.err" || true)" "1"

# ---------------------------------------------------------------------------
# 0.9.0 (ADR-0027) — record-time validation + the descriptive-ref fallback.
# Regression fixture: a sanitized excerpt of a real run (register-choose-
# later, 2026-10-01) where every bake was recorded with a DESCRIPTIVE
# --source-ref ("tinker:...") and qa-verify overrode 27 genuine passes as
# AC-1 forgery. The captured Bash read-back really contains the values.
# ---------------------------------------------------------------------------
RR="$HERE/fixtures/real-run-2026-10-01"
mkdir -p "$WORK/.qa/runs/rr/evidence/RCL-B2-register-decide-later"
cp "$RR/toolstream.jsonl" "$WORK/.qa/runs/rr/toolstream.jsonl"
cp "$RR/bake-read-back.descriptive-ref.json" "$WORK/.qa/runs/rr/evidence/RCL-B2-register-decide-later/bake-read-back.json"
for ENGINE in "" python3; do
  LABEL="${ENGINE:-jq(default)}"
  check "[$LABEL] real-run: descriptive sourceRef falls back to containment -> bound" \
    "$(run_check "$ENGINE" "rr" "evidence/RCL-B2-register-decide-later/bake-read-back.json")" "bound"
done
# ...and a descriptive ref on a value captured NOWHERE is still unbound (the
# fallback is containment, never a free pass).
mkdir -p "$WORK/.qa/runs/rr/evidence/FORGED"
printf '%s' '{"criterion_id":"FORGED","kind":"bake","readBack":{"bio":"never-captured-zzz-123"},"multiplicity":"1","provenance":{"sourceRef":"tinker:Model::find(1)","boundAt":"2026-10-01T00:00:00Z"}}' \
  > "$WORK/.qa/runs/rr/evidence/FORGED/bake-read-back.json"
for ENGINE in "" python3; do
  LABEL="${ENGINE:-jq(default)}"
  check "[$LABEL] descriptive sourceRef on an uncaptured value -> unbound" \
    "$(run_check "$ENGINE" "rr" "evidence/FORGED/bake-read-back.json")" "unbound"
done

# record-evidence.sh refuses, at record time, every value that can never verify.
rec_rc() { ( cd "$WORK" && bash "$REC" "$@" >/dev/null 2>"$WORK/rec.err" ); echo $?; }
check "record: descriptive --source-ref refused (non-zero)" \
  "$([[ "$(rec_rc rr X1 bake --read-back '{"a":1}' --multiplicity 1 --source-ref 'tinker:HackathonRegistration::find(454)')" -ne 0 ]] && echo refused)" "refused"
check "record: refusal message says to pass seq:<N> or omit" \
  "$(grep -c 'pass --source-ref seq:<N>' "$WORK/rec.err")" "1"
check "record: refused artifact was never written" \
  "$([[ -e "$WORK/.qa/runs/rr/evidence/X1/bake-read-back.json" ]] && echo written || echo absent)" "absent"
check "record: 'browser_network_requests' as --source-ref refused" \
  "$([[ "$(rec_rc rr X2 probe --status 201 --shape '{}' --ok true --source-ref 'browser_network_requests')" -ne 0 ]] && echo refused)" "refused"
check "record: dangling seq refused when a toolstream exists" \
  "$([[ "$(rec_rc rr X3 bake --read-back '{"a":1}' --multiplicity 1 --source-ref 'seq:99999')" -ne 0 ]] && echo refused)" "refused"
check "record: dangling-seq message names the toolstream" \
  "$(grep -c 'names no event in' "$WORK/rec.err")" "1"
RR_SEQ="$(jq -r 'select(.tool=="Bash") | .seq' "$WORK/.qa/runs/rr/toolstream.jsonl" | head -1)"
check "record: a real seq:<N> is accepted" "$(rec_rc rr X4 bake --read-back '{"a":1}' --multiplicity 1 --source-ref "seq:${RR_SEQ}")" "0"
check "record: bare-integer shorthand is accepted and normalized to seq:<N>" \
  "$( rec_rc rr X5 bake --read-back '{"a":1}' --multiplicity 1 --source-ref "${RR_SEQ}" >/dev/null; jq -r '.provenance.sourceRef' "$WORK/.qa/runs/rr/evidence/X5/bake-read-back.json")" "seq:${RR_SEQ}"
check "record: seq:<N> with no toolstream yet is accepted (shape-checked only)" \
  "$(rec_rc nots X6 bake --read-back '{"a":1}' --multiplicity 1 --source-ref 'seq:3')" "0"
check "record: ...but a descriptive ref is refused even with no toolstream" \
  "$([[ "$(rec_rc nots X7 bake --read-back '{"a":1}' --multiplicity 1 --source-ref 'see bash output')" -ne 0 ]] && echo refused)" "refused"

# --session-calls shapes that can never bind are refused (real run 1 recorded
# plain strings; real run 2 recorded a {tool: count} map and an empty list).
check "record: plain-string --session-calls refused" \
  "$([[ "$(rec_rc rr X8 action-trace --steps '[{"tool":"browser_click","phase":"act"}]' --session-calls '["click combobox","click option P"]')" -ne 0 ]] && echo refused)" "refused"
check "record: plain-string refusal names the expected object shape" \
  "$(grep -c 'class' "$WORK/rec.err")" "1"
check "record: {tool: count} map --session-calls refused" \
  "$([[ "$(rec_rc rr X9 action-trace --steps '[{"tool":"browser_click","phase":"act"}]' --session-calls '{"browser_click":2}')" -ne 0 ]] && echo refused)" "refused"
check "record: empty-list --session-calls refused" \
  "$([[ "$(rec_rc rr X10 action-trace --steps '[{"tool":"browser_click","phase":"act"}]' --session-calls '[]')" -ne 0 ]] && echo refused)" "refused"
check "record: non-JSON --session-calls refused" \
  "$([[ "$(rec_rc rr X11 action-trace --steps '[{"tool":"browser_click","phase":"act"}]' --session-calls 'click Save')" -ne 0 ]] && echo refused)" "refused"
check "record: object --session-calls naming a tool is accepted" \
  "$(rec_rc rr X12 action-trace --steps '[{"tool":"browser_click","phase":"act"}]' --session-calls '[{"tool":"browser_click"}]')" "0"
# With NEITHER --session-calls nor --session-log, no sessionCalls key is
# written (0.8.1 wrote an explicit [] — guaranteed unbound), so provenance
# binds the act-phase steps against the captured interaction tools instead.
check "record: no --session-calls/--session-log -> recorded" \
  "$(rec_rc rr X13 action-trace --steps '[{"tool":"browser_click","phase":"act"}]')" "0"
check "record: no --session-calls/--session-log -> no sessionCalls key" \
  "$(jq -r 'has("sessionCalls")' "$WORK/.qa/runs/rr/evidence/X13/action-trace.json")" "false"
for ENGINE in "" python3; do
  LABEL="${ENGINE:-jq(default)}"
  check "[$LABEL] steps-only action-trace + captured browser_click -> bound" \
    "$(run_check "$ENGINE" "rr" "evidence/X13/action-trace.json")" "bound"
done
# the python3 writer agrees (jq masked from PATH)
if command -v jq >/dev/null 2>&1 && command -v python3 >/dev/null 2>&1; then
  RFB="$WORK/fakebin-rec-py"; mkdir -p "$RFB"
  for tool in date mkdir cat python3 grep; do ln -sf "$(command -v "$tool")" "$RFB/$tool"; done
  ( cd "$WORK" && PATH="$RFB" "$(command -v bash)" "$REC" rr P1 bake --read-back '{"a":1}' --multiplicity 1 --source-ref 'tinker:x' >/dev/null 2>&1 ); rc=$?
  check "py-fallback record: descriptive --source-ref refused" "$([[ $rc -ne 0 ]] && echo refused)" "refused"
  ( cd "$WORK" && PATH="$RFB" "$(command -v bash)" "$REC" rr P2 bake --read-back '{"a":1}' --multiplicity 1 --source-ref 'seq:99999' >/dev/null 2>&1 ); rc=$?
  check "py-fallback record: dangling seq refused" "$([[ $rc -ne 0 ]] && echo refused)" "refused"
  ( cd "$WORK" && PATH="$RFB" "$(command -v bash)" "$REC" rr P3 bake --read-back '{"a":1}' --multiplicity 1 --source-ref "seq:${RR_SEQ}" >/dev/null 2>&1 ); rc=$?
  check "py-fallback record: real seq accepted" "$rc" "0"
  ( cd "$WORK" && PATH="$RFB" "$(command -v bash)" "$REC" rr P4 action-trace --steps '[]' --session-calls '["click"]' >/dev/null 2>&1 ); rc=$?
  check "py-fallback record: plain-string --session-calls refused" "$([[ $rc -ne 0 ]] && echo refused)" "refused"
  ( cd "$WORK" && PATH="$RFB" "$(command -v bash)" "$REC" rr P5 action-trace --steps '[{"tool":"browser_click","phase":"act"}]' >/dev/null 2>&1 ); rc=$?
  check "py-fallback record: steps-only action-trace recorded" "$rc" "0"
  check "py-fallback record: steps-only action-trace has no sessionCalls key" \
    "$(jq -r 'has("sessionCalls")' "$WORK/.qa/runs/rr/evidence/P5/action-trace.json")" "false"
fi

echo "---"; echo "PASS=$PASS FAIL=$FAIL"; [[ "$FAIL" -eq 0 ]]
