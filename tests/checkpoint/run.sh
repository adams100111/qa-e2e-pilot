#!/usr/bin/env bash
# Characterization tests for checkpoint.sh — pin TODAY's behavior (before the
# Phase 1 evidence-gate migration) so the migration can't silently regress
# upsert/resume/list semantics. Must PASS against the unmodified script.
#
# Also covers record-evidence.sh (Task 1.2) — the structured evidence writer
# the Phase 1 gate will content-check against.
set -uo pipefail
# Engine 0.10.0 (ADR-0028): these fixtures predate mandatory screenshot
# evidence and assert behaviour that is orthogonal to it, so the screenshot
# requirement is switched off for this suite; tests/screenshots covers it.
export QA_REQUIRE_SCREENSHOTS=false
HERE="$(cd "$(dirname "$0")" && pwd)"
SCRIPT="$HERE/../../skills/checkpointing-qa-memory/scripts/checkpoint.sh"
RECORD_SCRIPT="$HERE/../../skills/checkpointing-qa-memory/scripts/record-evidence.sh"
PASS=0; FAIL=0
get() { jq -r "$2" "$1" 2>/dev/null; }
check() { if [[ "$2" == "$3" ]]; then echo "ok   - $1"; PASS=$((PASS+1)); else echo "FAIL - $1 (got '$2' want '$3')"; FAIL=$((FAIL+1)); fi; }

WORK="$(mktemp -d)"
cleanup() { rm -rf "$WORK"; }
trap cleanup EXIT

RUN_ID="test-run-1"
CKPT_FILE="$WORK/.qa/runs/${RUN_ID}/checkpoint.json"

# --- Case 1: upsert insert — creates valid JSON w/ criterion_id=C1 -----------
(cd "$WORK" && bash "$SCRIPT" "$RUN_ID" C1 pass >/dev/null)
check "checkpoint file created"        "$([[ -f "$CKPT_FILE" ]] && echo yes)"        "yes"
check "valid json after insert"        "$(jq -e . "$CKPT_FILE" >/dev/null 2>&1 && echo ok)" "ok"
check "criteria count == 1 after insert" "$(get "$CKPT_FILE" '.criteria | length')" "1"
check "C1 criterion_id present"        "$(get "$CKPT_FILE" '.criteria[0].criterion_id')" "C1"
check "C1 verdict pass"                "$(get "$CKPT_FILE" '.criteria[0].verdict')" "pass"
check "C1 confidence default high"     "$(get "$CKPT_FILE" '.criteria[0].confidence')" "high"
check "C1 phase default verify"        "$(get "$CKPT_FILE" '.criteria[0].phase')" "verify"
check "C1 evidence_refs default []"    "$(get "$CKPT_FILE" '.criteria[0].evidence_refs')" "[]"
check "C1 bug_ref default null"        "$(get "$CKPT_FILE" '.criteria[0].bug_ref')" "null"
check "root run_id"                    "$(get "$CKPT_FILE" '.run_id')" "$RUN_ID"

# --- Case 2: second upsert of C1 REPLACES (not append) -----------------------
(cd "$WORK" && bash "$SCRIPT" "$RUN_ID" C1 fail >/dev/null)
check "criteria count still 1 after replace" "$(get "$CKPT_FILE" '.criteria | length')" "1"
check "C1 verdict now fail"            "$(get "$CKPT_FILE" '.criteria[0].verdict')" "fail"

# add a second criterion so resume/list exercise real "last" + multi-row TSV
(cd "$WORK" && bash "$SCRIPT" "$RUN_ID" C2 blocked --confidence low >/dev/null)
check "criteria count 2 after adding C2" "$(get "$CKPT_FILE" '.criteria | length')" "2"

# --- Case 3: --resume prints last criterion (C2) with the fields the code emits
RESUME_OUT="$(cd "$WORK" && bash "$SCRIPT" --resume "$RUN_ID")"
check "resume: criterion_id C2"   "$(grep -qE 'criterion_id:[[:space:]]+C2' <<< "$RESUME_OUT" && echo yes)" "yes"
check "resume: verdict blocked"   "$(grep -qE 'verdict:[[:space:]]+blocked' <<< "$RESUME_OUT" && echo yes)" "yes"
check "resume: confidence low"    "$(grep -qE 'confidence:[[:space:]]+low' <<< "$RESUME_OUT" && echo yes)" "yes"
check "resume: phase verify"      "$(grep -qE 'phase:[[:space:]]+verify' <<< "$RESUME_OUT" && echo yes)" "yes"
check "resume: checkpointed_at present" "$(grep -qE 'checkpointed:[[:space:]]+[0-9]{4}-' <<< "$RESUME_OUT" && echo yes)" "yes"
check "resume: skip-to line"      "$(grep -qF 'Skip all criteria up to and including: C2' <<< "$RESUME_OUT" && echo yes)" "yes"

# --resume with no checkpoint file at all exits non-zero
(cd "$WORK" && bash "$SCRIPT" --resume "no-such-run" >/dev/null 2>&1)
RC_RESUME_MISSING=$?
check "resume: missing run exits nonzero" "$([[ "$RC_RESUME_MISSING" -ne 0 ]] && echo yes)" "yes"

# --- Case 4: --list TSV includes both criteria, with the header the code emits
# NOTE: header intentionally updated for Task 1.4 (append-only: kinds + evidence
# trailing columns added). This is a deliberate change to a prior assertion —
# see task-1.4-report.md.
# NOTE (Fix 30, @-collision): header updated AGAIN — `persona` is now its own
# trailing column instead of being folded into the criterion_id cell as
# "<criterion_id>@<persona>", which collided with a criterion_id containing a
# literal '@'. Another deliberate change to this pinned assertion.
LIST_OUT="$(cd "$WORK" && bash "$SCRIPT" --list "$RUN_ID")"
check "list: header row" "$(echo "$LIST_OUT" | head -1)" "$(printf 'criterion_id\tverdict\tconfidence\tcheckpointed_at\tkinds\tevidence\tpersona')"
check "list: row count == 2" "$(echo "$LIST_OUT" | tail -n +2 | grep -c .)" "2"
check "list: C1 row fields" "$(echo "$LIST_OUT" | awk -F'\t' '$1=="C1"{print $1","$2","$3}')" "C1,fail,high"
check "list: C2 row fields" "$(echo "$LIST_OUT" | awk -F'\t' '$1=="C2"{print $1","$2","$3}')" "C2,blocked,low"
check "list: C1 (fail, no kinds) kinds+evidence" "$(echo "$LIST_OUT" | awk -F'\t' '$1=="C1"{print $5","$6}')" "-,n/a"
check "list: C2 (blocked, no kinds) kinds+evidence" "$(echo "$LIST_OUT" | awk -F'\t' '$1=="C2"{print $5","$6}')" "-,n/a"

# --- Case 5: invalid verdict exits non-zero and does not mutate the file -----
(cd "$WORK" && bash "$SCRIPT" "$RUN_ID" C3 foo >/dev/null 2>&1)
RC_INVALID=$?
check "invalid verdict exits nonzero"  "$([[ "$RC_INVALID" -ne 0 ]] && echo yes)" "yes"
check "invalid verdict: no C3 added"   "$(get "$CKPT_FILE" '.criteria | length')" "2"

# --- Case 6: checkpoint file is valid JSON via python3 too (not just jq) -----
check "python3 parses checkpoint file" \
  "$(python3 -c "import json; json.load(open('$CKPT_FILE')); print('ok')" 2>/dev/null)" "ok"

# --- Case 7: python3 fallback path (jq masked from PATH) --------------------
# Only attempted when both jq and python3 exist on this host, so masking jq
# genuinely forces the fallback branch instead of faking it.
if command -v jq >/dev/null 2>&1 && command -v python3 >/dev/null 2>&1; then
  BASH_BIN="$(command -v bash)"
  FAKEBIN="$WORK/fakebin"
  mkdir -p "$FAKEBIN"
  # Only symlink the exact external tools checkpoint.sh needs, deliberately
  # excluding jq — this forces has_jq() to fail and has_py() to succeed.
  for tool in date mkdir cat python3; do
    TOOL_PATH="$(command -v "$tool")"
    ln -sf "$TOOL_PATH" "$FAKEBIN/$tool"
  done

  PY_RUN_ID="test-run-py-fallback"
  PY_CKPT_FILE="$WORK/.qa/runs/${PY_RUN_ID}/checkpoint.json"

  (cd "$WORK" && PATH="$FAKEBIN" "$BASH_BIN" "$SCRIPT" "$PY_RUN_ID" C1 pass >/dev/null 2>&1)
  check "py-fallback: file created" "$([[ -f "$PY_CKPT_FILE" ]] && echo yes)" "yes"
  check "py-fallback: valid json"   "$(python3 -c "import json; json.load(open('$PY_CKPT_FILE')); print('ok')" 2>/dev/null)" "ok"
  check "py-fallback: criterion_id C1" \
    "$(python3 -c "import json;d=json.load(open('$PY_CKPT_FILE'));print(d['criteria'][0]['criterion_id'])" 2>/dev/null)" "C1"

  # upsert-replace under the fallback too
  (cd "$WORK" && PATH="$FAKEBIN" "$BASH_BIN" "$SCRIPT" "$PY_RUN_ID" C1 fail >/dev/null 2>&1)
  check "py-fallback: replace keeps count 1" \
    "$(python3 -c "import json;d=json.load(open('$PY_CKPT_FILE'));print(len(d['criteria']))" 2>/dev/null)" "1"
  check "py-fallback: replace updates verdict" \
    "$(python3 -c "import json;d=json.load(open('$PY_CKPT_FILE'));print(d['criteria'][0]['verdict'])" 2>/dev/null)" "fail"

  PY_RESUME_OUT="$(cd "$WORK" && PATH="$FAKEBIN" "$BASH_BIN" "$SCRIPT" --resume "$PY_RUN_ID" 2>&1)"
  check "py-fallback: resume shows C1" \
    "$(grep -qE 'criterion_id:[[:space:]]*C1' <<< "$PY_RESUME_OUT" && echo yes)" "yes"

  PY_LIST_OUT="$(cd "$WORK" && PATH="$FAKEBIN" "$BASH_BIN" "$SCRIPT" --list "$PY_RUN_ID" 2>&1)"
  check "py-fallback: list shows C1" \
    "$(echo "$PY_LIST_OUT" | awk -F'\t' '$1=="C1"{print "yes"}')" "yes"

  echo "note - jq-fallback sub-case: RAN (jq masked from PATH via a restricted fakebin)"

  # --- record-evidence.sh python3-fallback sub-case (reuses the same fakebin,
  # which already excludes jq and provides date/mkdir/python3) --------------
  RE_RUN_ID="test-run-re-py-fallback"
  RE_EVID_DIR="$WORK/.qa/runs/${RE_RUN_ID}/evidence/C1"

  RE_PY_OUT="$(cd "$WORK" && PATH="$FAKEBIN" "$BASH_BIN" "$RECORD_SCRIPT" "$RE_RUN_ID" C1 bake --read-back '{"founders":3}' --multiplicity N 2>&1)"
  check "py-fallback record-evidence: bake file created" \
    "$([[ -f "$RE_EVID_DIR/bake-read-back.json" ]] && echo yes)" "yes"
  check "py-fallback record-evidence: valid json" \
    "$(python3 -c "import json; json.load(open('$RE_EVID_DIR/bake-read-back.json')); print('ok')" 2>/dev/null)" "ok"
  check "py-fallback record-evidence: readBack parsed as object" \
    "$(python3 -c "import json;d=json.load(open('$RE_EVID_DIR/bake-read-back.json'));print(d['readBack']['founders'])" 2>/dev/null)" "3"
  check "py-fallback record-evidence: multiplicity N" \
    "$(python3 -c "import json;d=json.load(open('$RE_EVID_DIR/bake-read-back.json'));print(d['multiplicity'])" 2>/dev/null)" "N"
  check "py-fallback record-evidence: stdout is the evidence-relative path" \
    "$RE_PY_OUT" "evidence/C1/bake-read-back.json"

  RE_PY_RECOMPUTE_FILE="$RE_EVID_DIR/recompute.json"
  RE_PY_COMPUTED_OUT="$(cd "$WORK" && PATH="$FAKEBIN" "$BASH_BIN" "$RECORD_SCRIPT" "$RE_RUN_ID" C1 computed --oracle 33.33 --observed 33.4 --match false 2>&1)"
  check "py-fallback record-evidence: computed file created" \
    "$([[ -f "$RE_PY_RECOMPUTE_FILE" ]] && echo yes)" "yes"
  check "py-fallback record-evidence: computed valid json" \
    "$(python3 -c "import json; json.load(open('$RE_PY_RECOMPUTE_FILE')); print('ok')" 2>/dev/null)" "ok"
  check "py-fallback record-evidence: computed oracle" \
    "$(python3 -c "import json;d=json.load(open('$RE_PY_RECOMPUTE_FILE'));print(d['oracle'])" 2>/dev/null)" "33.33"
  check "py-fallback record-evidence: computed observed" \
    "$(python3 -c "import json;d=json.load(open('$RE_PY_RECOMPUTE_FILE'));print(d['observed'])" 2>/dev/null)" "33.4"
  check "py-fallback record-evidence: computed match" \
    "$(python3 -c "import json;d=json.load(open('$RE_PY_RECOMPUTE_FILE'));print(d['match'])" 2>/dev/null)" "False"
  check "py-fallback record-evidence: computed stdout is the evidence-relative path" \
    "$RE_PY_COMPUTED_OUT" "evidence/C1/recompute.json"

  RE_PY_NETWORK_FILE="$RE_EVID_DIR/network-response.json"
  # NOTE: --ok is now REQUIRED for kind 'probe' (Fix 25: value-aware gate) —
  # this is a deliberate update to a pre-existing call site, mirroring the
  # header-row precedent above.
  RE_PY_PROBE_OUT="$(cd "$WORK" && PATH="$FAKEBIN" "$BASH_BIN" "$RECORD_SCRIPT" "$RE_RUN_ID" C1 probe --status 200 --shape '{"ok":true}' --ok true 2>&1)"
  check "py-fallback record-evidence: probe file created" \
    "$([[ -f "$RE_PY_NETWORK_FILE" ]] && echo yes)" "yes"
  check "py-fallback record-evidence: probe valid json" \
    "$(python3 -c "import json; json.load(open('$RE_PY_NETWORK_FILE')); print('ok')" 2>/dev/null)" "ok"
  check "py-fallback record-evidence: probe status" \
    "$(python3 -c "import json;d=json.load(open('$RE_PY_NETWORK_FILE'));print(d['status'])" 2>/dev/null)" "200"
  check "py-fallback record-evidence: probe shape.ok" \
    "$(python3 -c "import json;d=json.load(open('$RE_PY_NETWORK_FILE'));print(d['shape']['ok'])" 2>/dev/null)" "True"
  check "py-fallback record-evidence: probe stdout is the evidence-relative path" \
    "$RE_PY_PROBE_OUT" "evidence/C1/network-response.json"

  echo "note - record-evidence.sh jq-fallback sub-case: RAN (same restricted fakebin, bake+computed+probe)"
else
  echo "SKIP - jq-fallback sub-case: jq or python3 not present on this host, cannot exercise fallback"
fi

# --- Case 7b: poisoned-jq QA_ENGINE propagation ------------------------------
# Regression guard for the ext_path leak: checkpoint.sh's ext_path
# ("${PATH}:${BASH%/*}") appends the running bash binary's OWN directory so
# journal.sh/fold.sh subprocesses can find mv/rm/dirname/mktemp under the
# restricted fakebin above — but ${BASH%/*} is almost always /usr/bin, which
# ALSO holds a real, working jq, silently re-exposing it to those
# subprocesses even when checkpoint.sh's own PATH has jq masked. Because
# output is byte-identical either engine, that leak shipped invisibly.
#
# Simulate it precisely, but with a jq that PROVES the point instead of
# hiding it: invoke checkpoint.sh via a bash binary that lives in a
# directory ("poisoned dir") which also contains mv/rm/dirname/mktemp/grep
# (what ext_path is legitimately for) PLUS a `jq` that always exits 1 with
# no output. checkpoint.sh's OWN PATH (the restricted fakebin, no jq) is
# unaffected -- checkpoint.sh's own has_jq() still reads that and correctly
# sees no jq. But when checkpoint.sh appends "${BASH%/*}" to build ext_path
# for its journal.sh/fold.sh subprocess calls, it's the poisoned dir that
# gets appended -- so a subprocess auto-detecting jq (no override) would
# find and use the poisoned stub and FAIL. The upsert succeeding here is
# only possible because checkpoint.sh forwards QA_ENGINE=python3 to those
# subprocesses, bypassing the poisoned jq entirely.
if command -v jq >/dev/null 2>&1 && command -v python3 >/dev/null 2>&1; then
  QE_FAKEBIN="$WORK/qe-fakebin"
  mkdir -p "$QE_FAKEBIN"
  # Same restricted set as the py-fallback FAKEBIN above (Case 7): no jq, so
  # checkpoint.sh's OWN has_jq (reading THIS PATH) is false.
  for tool in date mkdir cat python3; do
    TOOL_PATH="$(command -v "$tool")"
    ln -sf "$TOOL_PATH" "$QE_FAKEBIN/$tool"
  done

  QE_POISONDIR="$WORK/qe-poisondir"
  mkdir -p "$QE_POISONDIR"
  # Real bash (so `"$QE_POISONBASH" "$SCRIPT" ...` works and $BASH inside
  # checkpoint.sh resolves to THIS directory) plus the coreutils
  # journal.sh/fold.sh need beyond checkpoint.sh's own restricted PATH.
  for tool in bash mv rm dirname mktemp grep sed wc; do
    TOOL_PATH="$(command -v "$tool" 2>/dev/null || true)"
    [[ -n "$TOOL_PATH" ]] && ln -sf "$TOOL_PATH" "$QE_POISONDIR/$tool"
  done
  printf '#!/bin/sh\nexit 1\n' > "$QE_POISONDIR/jq"
  chmod +x "$QE_POISONDIR/jq"
  QE_POISONBASH="$QE_POISONDIR/bash"

  QE_RUN_ID="test-run-qa-engine"
  QE_CKPT_FILE="$WORK/.qa/runs/${QE_RUN_ID}/checkpoint.json"

  (cd "$WORK" && PATH="$QE_FAKEBIN" "$QE_POISONBASH" "$SCRIPT" "$QE_RUN_ID" C1 pass >/dev/null 2>&1)
  QE_RC=$?
  check "QA_ENGINE propagation: upsert exits 0 despite poisoned jq on ext_path" "$QE_RC" "0"
  check "QA_ENGINE propagation: checkpoint file created" \
    "$([[ -f "$QE_CKPT_FILE" ]] && echo yes)" "yes"
  check "QA_ENGINE propagation: valid json" \
    "$(python3 -c "import json; json.load(open('$QE_CKPT_FILE')); print('ok')" 2>/dev/null)" "ok"
  check "QA_ENGINE propagation: criterion_id C1" \
    "$(python3 -c "import json;d=json.load(open('$QE_CKPT_FILE'));print(d['criteria'][0]['criterion_id'])" 2>/dev/null)" "C1"
  check "QA_ENGINE propagation: verdict pass" \
    "$(python3 -c "import json;d=json.load(open('$QE_CKPT_FILE'));print(d['criteria'][0]['verdict'])" 2>/dev/null)" "pass"

  echo "note - poisoned-jq QA_ENGINE sub-case: RAN (checkpoint.sh forwarded QA_ENGINE=python3 past a poisoned jq on the ext_path leak)"
else
  echo "SKIP - poisoned-jq QA_ENGINE sub-case: jq or python3 not present on this host"
fi

# --- Case 8: record-evidence.sh bake -> bake-read-back.json ------------------
RE_RUN_ID="test-run-evidence"
RE_C1_DIR="$WORK/.qa/runs/${RE_RUN_ID}/evidence/C1"
BAKE_FILE="$RE_C1_DIR/bake-read-back.json"

BAKE_STDOUT="$(cd "$WORK" && bash "$RECORD_SCRIPT" "$RE_RUN_ID" C1 bake --read-back '{"founders":3}' --multiplicity N)"
check "record-evidence bake: exits zero"        "$?" "0"
check "record-evidence bake: file exists"       "$([[ -f "$BAKE_FILE" ]] && echo yes)" "yes"
check "record-evidence bake: non-empty"         "$([[ -s "$BAKE_FILE" ]] && echo yes)" "yes"
check "record-evidence bake: valid json"        "$(jq -e . "$BAKE_FILE" >/dev/null 2>&1 && echo ok)" "ok"
check "record-evidence bake: readBack.founders" "$(get "$BAKE_FILE" '.readBack.founders')" "3"
check "record-evidence bake: multiplicity == N" "$(get "$BAKE_FILE" '.multiplicity')" "N"
check "record-evidence bake: stdout is evidence-relative path" "$BAKE_STDOUT" "evidence/C1/bake-read-back.json"

# --- Case 9: record-evidence.sh computed -> recompute.json -------------------
RECOMPUTE_FILE="$RE_C1_DIR/recompute.json"
COMPUTED_STDOUT="$(cd "$WORK" && bash "$RECORD_SCRIPT" "$RE_RUN_ID" C1 computed --oracle 33.33 --observed 33.4 --match false)"
check "record-evidence computed: file exists"   "$([[ -f "$RECOMPUTE_FILE" ]] && echo yes)" "yes"
check "record-evidence computed: valid json"    "$(jq -e . "$RECOMPUTE_FILE" >/dev/null 2>&1 && echo ok)" "ok"
check "record-evidence computed: oracle"        "$(get "$RECOMPUTE_FILE" '.oracle')" "33.33"
check "record-evidence computed: observed"      "$(get "$RECOMPUTE_FILE" '.observed')" "33.4"
check "record-evidence computed: match"         "$(get "$RECOMPUTE_FILE" '.match')" "false"
check "record-evidence computed: stdout is evidence-relative path" "$COMPUTED_STDOUT" "evidence/C1/recompute.json"

# --- Case 10: record-evidence.sh probe -> network-response.json --------------
# NOTE: --ok is now REQUIRED for kind 'probe' (Fix 25: value-aware gate) —
# deliberate update to a pre-existing call site.
NETWORK_FILE="$RE_C1_DIR/network-response.json"
PROBE_STDOUT="$(cd "$WORK" && bash "$RECORD_SCRIPT" "$RE_RUN_ID" C1 probe --status 200 --shape '{"ok":true}' --ok true)"
check "record-evidence probe: file exists"      "$([[ -f "$NETWORK_FILE" ]] && echo yes)" "yes"
check "record-evidence probe: valid json"       "$(jq -e . "$NETWORK_FILE" >/dev/null 2>&1 && echo ok)" "ok"
check "record-evidence probe: status"           "$(get "$NETWORK_FILE" '.status')" "200"
check "record-evidence probe: shape.ok"         "$(get "$NETWORK_FILE" '.shape.ok')" "true"
check "record-evidence probe: ok field true"    "$(get "$NETWORK_FILE" '.ok')" "true"
check "record-evidence probe: stdout is evidence-relative path" "$PROBE_STDOUT" "evidence/C1/network-response.json"

# --- Case 11: unknown kind exits non-zero and writes nothing -----------------
RE_UNKNOWN_DIR="$WORK/.qa/runs/${RE_RUN_ID}/evidence/C-unknown"
(cd "$WORK" && bash "$RECORD_SCRIPT" "$RE_RUN_ID" C-unknown bogus >/dev/null 2>&1)
RC_UNKNOWN_KIND=$?
check "record-evidence unknown kind exits nonzero" "$([[ "$RC_UNKNOWN_KIND" -ne 0 ]] && echo yes)" "yes"
check "record-evidence unknown kind writes nothing" "$([[ ! -d "$RE_UNKNOWN_DIR" ]] && echo yes)" "yes"

# --- Case 12: missing required flag for a known kind exits non-zero ----------
(cd "$WORK" && bash "$RECORD_SCRIPT" "$RE_RUN_ID" C-missing bake --multiplicity N >/dev/null 2>&1)
RC_MISSING_FLAG=$?
check "record-evidence missing --read-back exits nonzero" "$([[ "$RC_MISSING_FLAG" -ne 0 ]] && echo yes)" "yes"

# --- Case 13: secret values are never echoed to stdout or stderr -------------
SECRET_VALUE="sk_live_super_secret_token_zzz"
RE_SECRET_OUT="$(cd "$WORK" && bash "$RECORD_SCRIPT" "$RE_RUN_ID" C-secret computed --oracle "$SECRET_VALUE" --observed "$SECRET_VALUE" --match true 2>&1)"
check "record-evidence never echoes secret values" "$(grep -qF "$SECRET_VALUE" <<< "$RE_SECRET_OUT" && echo LEAKED || echo safe)" "safe"
check "record-evidence secret value still written to disk" \
  "$(get "$RE_C1_DIR/../C-secret/recompute.json" '.oracle')" "$SECRET_VALUE"

# --- Case 14: evidence gate — pass --kinds bake with NO bake artifact --------
GATE_RUN_ID="test-run-gate"
GATE_CKPT_FILE="$WORK/.qa/runs/${GATE_RUN_ID}/checkpoint.json"

GATE_NOEV_ERR="$(cd "$WORK" && bash "$SCRIPT" "$GATE_RUN_ID" G1 pass --kinds bake 2>&1 >/dev/null)"
RC_GATE_NOEV=$?
check "gate: no-evidence pass exits nonzero" "$([[ "$RC_GATE_NOEV" -ne 0 ]] && echo yes)" "yes"
check "gate: no-evidence stderr names bake-read-back.json" \
  "$(grep -qF 'bake-read-back.json' <<< "$GATE_NOEV_ERR" && echo yes)" "yes"
check "gate: no-evidence stderr has blocked reminder" \
  "$(grep -qF 'record `blocked`' <<< "$GATE_NOEV_ERR" && echo yes)" "yes"
check "gate: no-evidence record not written" \
  "$([[ ! -f "$GATE_CKPT_FILE" ]] && echo yes || echo "$(get "$GATE_CKPT_FILE" '.criteria | length')")" "yes"

# --- Case 15: evidence gate — pass --kinds bake with an EMPTY bake file ------
GATE_EVID_DIR="$WORK/.qa/runs/${GATE_RUN_ID}/evidence/G1"
mkdir -p "$GATE_EVID_DIR"
touch "$GATE_EVID_DIR/bake-read-back.json"

GATE_EMPTY_ERR="$(cd "$WORK" && bash "$SCRIPT" "$GATE_RUN_ID" G1 pass --kinds bake 2>&1 >/dev/null)"
RC_GATE_EMPTY=$?
check "gate: empty bake file exits nonzero" "$([[ "$RC_GATE_EMPTY" -ne 0 ]] && echo yes)" "yes"
check "gate: empty bake file stderr names bake-read-back.json" \
  "$(grep -qF 'bake-read-back.json' <<< "$GATE_EMPTY_ERR" && echo yes)" "yes"
check "gate: empty bake file record not written" \
  "$([[ ! -f "$GATE_CKPT_FILE" ]] && echo yes)" "yes"

# --- Case 16: evidence gate — bake file missing required key (multiplicity) -
echo '{"readBack": {"x": 1}}' > "$GATE_EVID_DIR/bake-read-back.json"

GATE_MISSKEY_ERR="$(cd "$WORK" && bash "$SCRIPT" "$GATE_RUN_ID" G1 pass --kinds bake 2>&1 >/dev/null)"
RC_GATE_MISSKEY=$?
check "gate: missing-key bake file exits nonzero" "$([[ "$RC_GATE_MISSKEY" -ne 0 ]] && echo yes)" "yes"
check "gate: missing-key stderr names bake-read-back.json" \
  "$(grep -qF 'bake-read-back.json' <<< "$GATE_MISSKEY_ERR" && echo yes)" "yes"
check "gate: missing-key record not written" \
  "$([[ ! -f "$GATE_CKPT_FILE" ]] && echo yes)" "yes"

# --- Case 17: valid bake evidence via record-evidence.sh -> pass ACCEPTED ---
(cd "$WORK" && bash "$RECORD_SCRIPT" "$GATE_RUN_ID" G1 bake --read-back '{"x":1}' --multiplicity N >/dev/null)

GATE_OK_OUT="$(cd "$WORK" && bash "$SCRIPT" "$GATE_RUN_ID" G1 pass --kinds bake 2>&1)"
RC_GATE_OK=$?
check "gate: valid bake evidence accepted (exit 0)" "$RC_GATE_OK" "0"
check "gate: valid bake evidence record written" \
  "$([[ -f "$GATE_CKPT_FILE" ]] && echo yes)" "yes"
check "gate: valid bake evidence criteria count 1" "$(get "$GATE_CKPT_FILE" '.criteria | length')" "1"
check "gate: valid bake evidence verdict pass" "$(get "$GATE_CKPT_FILE" '.criteria[0].verdict')" "pass"
check "gate: valid bake evidence stored kinds contains bake" \
  "$(get "$GATE_CKPT_FILE" '.criteria[0].kinds | index("bake") != null')" "true"

# --- Case 18: blocked --kinds bake with NO evidence -> ACCEPTED (non-pass exempt)
GATE2_RUN_ID="test-run-gate-2"
GATE2_CKPT_FILE="$WORK/.qa/runs/${GATE2_RUN_ID}/checkpoint.json"
GATE2_OUT="$(cd "$WORK" && bash "$SCRIPT" "$GATE2_RUN_ID" G2 blocked --kinds bake 2>&1)"
RC_GATE2=$?
check "gate: blocked with --kinds and no evidence accepted" "$RC_GATE2" "0"
check "gate: blocked record written" "$([[ -f "$GATE2_CKPT_FILE" ]] && echo yes)" "yes"
check "gate: blocked verdict stored" "$(get "$GATE2_CKPT_FILE" '.criteria[0].verdict')" "blocked"
check "gate: blocked stored kinds contains bake" \
  "$(get "$GATE2_CKPT_FILE" '.criteria[0].kinds | index("bake") != null')" "true"

# --- Case 19: pass with NO --kinds -> accepted + stderr un-gated note -------
GATE3_RUN_ID="test-run-gate-3"
GATE3_CKPT_FILE="$WORK/.qa/runs/${GATE3_RUN_ID}/checkpoint.json"
GATE3_ERR="$(cd "$WORK" && bash "$SCRIPT" "$GATE3_RUN_ID" G3 pass 2>&1 >/dev/null)"
RC_GATE3=$?
check "gate: pass with no --kinds accepted" "$RC_GATE3" "0"
check "gate: pass with no --kinds record written" "$([[ -f "$GATE3_CKPT_FILE" ]] && echo yes)" "yes"
check "gate: pass with no --kinds un-gated stderr note" \
  "$(grep -qi 'un-gated\|ungated\|no evidence required\|no --kinds' <<< "$GATE3_ERR" && echo yes)" "yes"
check "gate: pass with no --kinds stored kinds is empty" \
  "$(get "$GATE3_CKPT_FILE" '.criteria[0].kinds')" "[]"

# --- Case 20: multi-kind pass requires BOTH artifacts -----------------------
GATE4_RUN_ID="test-run-gate-4"
GATE4_CKPT_FILE="$WORK/.qa/runs/${GATE4_RUN_ID}/checkpoint.json"

# only bake evidence present -> still rejected (missing computed)
(cd "$WORK" && bash "$RECORD_SCRIPT" "$GATE4_RUN_ID" G4 bake --read-back '{"x":1}' --multiplicity N >/dev/null)
GATE4_PARTIAL_ERR="$(cd "$WORK" && bash "$SCRIPT" "$GATE4_RUN_ID" G4 pass --kinds bake,computed 2>&1 >/dev/null)"
RC_GATE4_PARTIAL=$?
check "gate: multi-kind partial evidence rejected" "$([[ "$RC_GATE4_PARTIAL" -ne 0 ]] && echo yes)" "yes"
check "gate: multi-kind partial stderr names recompute.json" \
  "$(grep -qF 'recompute.json' <<< "$GATE4_PARTIAL_ERR" && echo yes)" "yes"
check "gate: multi-kind partial record not written" \
  "$([[ ! -f "$GATE4_CKPT_FILE" ]] && echo yes)" "yes"

# add computed evidence too -> accepted
(cd "$WORK" && bash "$RECORD_SCRIPT" "$GATE4_RUN_ID" G4 computed --oracle 1 --observed 1 --match true >/dev/null)
GATE4_OK_OUT="$(cd "$WORK" && bash "$SCRIPT" "$GATE4_RUN_ID" G4 pass --kinds bake,computed 2>&1)"
RC_GATE4_OK=$?
check "gate: multi-kind full evidence accepted" "$RC_GATE4_OK" "0"
check "gate: multi-kind full evidence stored kinds has both" \
  "$(get "$GATE4_CKPT_FILE" '.criteria[0].kinds | (index("bake") != null) and (index("computed") != null)')" "true"

# --- Case 21: evidence gate exercised under the jq-masked python3 fallback --
if command -v jq >/dev/null 2>&1 && command -v python3 >/dev/null 2>&1; then
  BASH_BIN="${BASH_BIN:-$(command -v bash)}"
  FAKEBIN="${FAKEBIN:-$WORK/fakebin}"
  mkdir -p "$FAKEBIN"
  for tool in date mkdir cat python3; do
    TOOL_PATH="$(command -v "$tool")"
    ln -sf "$TOOL_PATH" "$FAKEBIN/$tool"
  done

  PYGATE_RUN_ID="test-run-py-gate"
  PYGATE_CKPT_FILE="$WORK/.qa/runs/${PYGATE_RUN_ID}/checkpoint.json"

  # reject case: no evidence
  PYGATE_REJ_ERR="$(cd "$WORK" && PATH="$FAKEBIN" "$BASH_BIN" "$SCRIPT" "$PYGATE_RUN_ID" PG1 pass --kinds bake 2>&1 >/dev/null)"
  RC_PYGATE_REJ=$?
  check "py-fallback gate: no-evidence pass exits nonzero" "$([[ "$RC_PYGATE_REJ" -ne 0 ]] && echo yes)" "yes"
  check "py-fallback gate: no-evidence stderr names bake-read-back.json" \
    "$(grep -qF 'bake-read-back.json' <<< "$PYGATE_REJ_ERR" && echo yes)" "yes"
  check "py-fallback gate: no-evidence record not written" \
    "$([[ ! -f "$PYGATE_CKPT_FILE" ]] && echo yes)" "yes"

  # accept case: write evidence via python3 fallback record-evidence.sh, then pass
  (cd "$WORK" && PATH="$FAKEBIN" "$BASH_BIN" "$RECORD_SCRIPT" "$PYGATE_RUN_ID" PG1 bake --read-back '{"x":1}' --multiplicity N >/dev/null)
  PYGATE_OK_OUT="$(cd "$WORK" && PATH="$FAKEBIN" "$BASH_BIN" "$SCRIPT" "$PYGATE_RUN_ID" PG1 pass --kinds bake 2>&1)"
  RC_PYGATE_OK=$?
  check "py-fallback gate: valid bake evidence accepted" "$RC_PYGATE_OK" "0"
  check "py-fallback gate: stored kinds contains bake" \
    "$(python3 -c "import json;d=json.load(open('$PYGATE_CKPT_FILE'));print('bake' in d['criteria'][0]['kinds'])" 2>/dev/null)" "True"

  # probe reject: no evidence
  PYGATE_PROBE_RUN_ID="test-run-py-gate-probe"
  PYGATE_PROBE_CKPT_FILE="$WORK/.qa/runs/${PYGATE_PROBE_RUN_ID}/checkpoint.json"
  PYGATE_PROBE_REJ_ERR="$(cd "$WORK" && PATH="$FAKEBIN" "$BASH_BIN" "$SCRIPT" "$PYGATE_PROBE_RUN_ID" PG2 pass --kinds probe 2>&1 >/dev/null)"
  RC_PYGATE_PROBE_REJ=$?
  check "py-fallback gate: probe no-evidence pass exits nonzero" "$([[ "$RC_PYGATE_PROBE_REJ" -ne 0 ]] && echo yes)" "yes"
  check "py-fallback gate: probe no-evidence stderr names network-response.json" \
    "$(grep -qF 'network-response.json' <<< "$PYGATE_PROBE_REJ_ERR" && echo yes)" "yes"
  check "py-fallback gate: probe no-evidence record not written" \
    "$([[ ! -f "$PYGATE_PROBE_CKPT_FILE" ]] && echo yes)" "yes"

  # probe accept: write evidence via python3 fallback record-evidence.sh, then pass
  # NOTE: --ok is now REQUIRED for kind 'probe' (Fix 25) — deliberate update.
  (cd "$WORK" && PATH="$FAKEBIN" "$BASH_BIN" "$RECORD_SCRIPT" "$PYGATE_PROBE_RUN_ID" PG2 probe --status 200 --shape '{"ok":true}' --ok true >/dev/null)
  PYGATE_PROBE_OK_OUT="$(cd "$WORK" && PATH="$FAKEBIN" "$BASH_BIN" "$SCRIPT" "$PYGATE_PROBE_RUN_ID" PG2 pass --kinds probe 2>&1)"
  RC_PYGATE_PROBE_OK=$?
  check "py-fallback gate: valid probe evidence accepted" "$RC_PYGATE_PROBE_OK" "0"
  check "py-fallback gate: probe stored kinds is probe" \
    "$(python3 -c "import json;d=json.load(open('$PYGATE_PROBE_CKPT_FILE'));print(d['criteria'][0]['kinds'])" 2>/dev/null)" "['probe']"

  echo "note - evidence-gate jq-fallback sub-case: RAN (jq masked from PATH via a restricted fakebin)"
else
  echo "SKIP - evidence-gate jq-fallback sub-case: jq or python3 not present on this host, cannot exercise fallback"
fi

# --- Case 22: evidence gate — pass --kinds probe with NO probe artifact -----
GATE5_RUN_ID="test-run-gate-5"
GATE5_CKPT_FILE="$WORK/.qa/runs/${GATE5_RUN_ID}/checkpoint.json"

GATE5_NOEV_ERR="$(cd "$WORK" && bash "$SCRIPT" "$GATE5_RUN_ID" G5 pass --kinds probe 2>&1 >/dev/null)"
RC_GATE5_NOEV=$?
check "gate: probe no-evidence pass exits nonzero" "$([[ "$RC_GATE5_NOEV" -ne 0 ]] && echo yes)" "yes"
check "gate: probe no-evidence stderr names network-response.json" \
  "$(grep -qF 'network-response.json' <<< "$GATE5_NOEV_ERR" && echo yes)" "yes"
check "gate: probe no-evidence record not written" \
  "$([[ ! -f "$GATE5_CKPT_FILE" ]] && echo yes)" "yes"

# --- Case 23: evidence gate — valid probe evidence -> pass ACCEPTED, stored
# kinds is ["probe"], and this specifically confirms the gate accepts
# `status` as a JSON NUMBER (200, not the string "200") -----------------------
# NOTE: --ok is now REQUIRED for kind 'probe' (Fix 25) — deliberate update.
(cd "$WORK" && bash "$RECORD_SCRIPT" "$GATE5_RUN_ID" G5 probe --status 200 --shape '{"ok":true}' --ok true >/dev/null)

GATE5_OK_OUT="$(cd "$WORK" && bash "$SCRIPT" "$GATE5_RUN_ID" G5 pass --kinds probe 2>&1)"
RC_GATE5_OK=$?
check "gate: valid probe evidence accepted (exit 0)" "$RC_GATE5_OK" "0"
check "gate: valid probe evidence record written" \
  "$([[ -f "$GATE5_CKPT_FILE" ]] && echo yes)" "yes"
check "gate: valid probe evidence stored kinds is [\"probe\"]" \
  "$(jq -c '.criteria[0].kinds' "$GATE5_CKPT_FILE" 2>/dev/null)" '["probe"]'
check "gate: valid probe evidence status stored as JSON number (not string)" \
  "$(python3 -c "import json;d=json.load(open('$WORK/.qa/runs/${GATE5_RUN_ID}/evidence/G5/network-response.json'));print(type(d['status']).__name__)" 2>/dev/null)" "int"

# --- Case 24: evidence gate — pass --kinds bogus (unknown kind) exits
# nonzero with a single correct message (Finding 1's fix) — no fabricated
# "missing artifact ''" second message, and nothing is written -------------
GATE6_RUN_ID="test-run-gate-6"
GATE6_CKPT_FILE="$WORK/.qa/runs/${GATE6_RUN_ID}/checkpoint.json"
GATE6_ERR="$(cd "$WORK" && bash "$SCRIPT" "$GATE6_RUN_ID" G6 pass --kinds bogus 2>&1 >/dev/null)"
RC_GATE6=$?
check "gate: invalid kind exits nonzero" "$([[ "$RC_GATE6" -ne 0 ]] && echo yes)" "yes"
check "gate: invalid kind stderr says unknown kind" \
  "$(grep -qF "unknown kind 'bogus'" <<< "$GATE6_ERR" && echo yes)" "yes"
check "gate: invalid kind record not written" \
  "$([[ ! -f "$GATE6_CKPT_FILE" ]] && echo yes)" "yes"
check "gate: invalid kind emits exactly one gate/diagnostic line" \
  "$(echo "$GATE6_ERR" | grep -cE 'EVIDENCE GATE|Invalid kind')" "1"

# --- Case 25: --resume surfaces kinds + evidence:complete for a gated pass ---
# GATE_RUN_ID/G1 (Case 17) is a `pass` with --kinds bake backed by valid evidence.
RESUME_GATED_OUT="$(cd "$WORK" && bash "$SCRIPT" --resume "$GATE_RUN_ID")"
check "resume: gated pass shows kinds bake" \
  "$(grep -qE 'kinds:[[:space:]]+bake' <<< "$RESUME_GATED_OUT" && echo yes)" "yes"
check "resume: gated pass shows evidence complete" \
  "$(grep -qE 'evidence:[[:space:]]+complete' <<< "$RESUME_GATED_OUT" && echo yes)" "yes"

# --- Case 26: --list surfaces kinds + evidence columns for a gated pass -----
LIST_GATED_OUT="$(cd "$WORK" && bash "$SCRIPT" --list "$GATE_RUN_ID")"
check "list: gated pass row kinds+evidence" \
  "$(echo "$LIST_GATED_OUT" | awk -F'\t' '$1=="G1"{print $5","$6}')" "bake,complete"

# --- Case 27: blocked criterion (with kinds) shows evidence n/a, resume+list -
# GATE2_RUN_ID/G2 (Case 18) is `blocked` with --kinds bake but no evidence on
# disk — non-pass verdicts are exempt from the gate, so the record exists, but
# evidence status must read n/a (the gate never ran/enforced it).
RESUME_BLOCKED_OUT="$(cd "$WORK" && bash "$SCRIPT" --resume "$GATE2_RUN_ID")"
check "resume: blocked shows evidence n/a" \
  "$(grep -qE 'evidence:[[:space:]]+n/a' <<< "$RESUME_BLOCKED_OUT" && echo yes)" "yes"
check "resume: blocked still shows its kinds" \
  "$(grep -qE 'kinds:[[:space:]]+bake' <<< "$RESUME_BLOCKED_OUT" && echo yes)" "yes"

LIST_BLOCKED_OUT="$(cd "$WORK" && bash "$SCRIPT" --list "$GATE2_RUN_ID")"
check "list: blocked row shows evidence n/a" \
  "$(echo "$LIST_BLOCKED_OUT" | awk -F'\t' '$1=="G2"{print $6}')" "n/a"

# --- Case 28: pass with no --kinds shows evidence:ungated, kinds: - --------
# GATE3_RUN_ID/G3 (Case 19) is a `pass` recorded with no --kinds at all.
RESUME_UNGATED_OUT="$(cd "$WORK" && bash "$SCRIPT" --resume "$GATE3_RUN_ID")"
check "resume: ungated pass shows kinds -" \
  "$(grep -qE 'kinds:[[:space:]]+-' <<< "$RESUME_UNGATED_OUT" && echo yes)" "yes"
check "resume: ungated pass shows evidence ungated" \
  "$(grep -qE 'evidence:[[:space:]]+ungated' <<< "$RESUME_UNGATED_OUT" && echo yes)" "yes"

LIST_UNGATED_OUT="$(cd "$WORK" && bash "$SCRIPT" --list "$GATE3_RUN_ID")"
check "list: ungated pass row kinds+evidence" \
  "$(echo "$LIST_UNGATED_OUT" | awk -F'\t' '$1=="G3"{print $5","$6}')" "-,ungated"

# --- Case 29: kinds/evidence parity under the jq-masked python3 fallback ---
if command -v jq >/dev/null 2>&1 && command -v python3 >/dev/null 2>&1; then
  BASH_BIN="${BASH_BIN:-$(command -v bash)}"
  FAKEBIN="${FAKEBIN:-$WORK/fakebin}"
  mkdir -p "$FAKEBIN"
  for tool in date mkdir cat python3; do
    TOOL_PATH="$(command -v "$tool")"
    ln -sf "$TOOL_PATH" "$FAKEBIN/$tool"
  done

  # complete: PYGATE_RUN_ID/PG1 (Case 21) is a gated pass w/ valid bake evidence
  PY_RESUME_COMPLETE="$(cd "$WORK" && PATH="$FAKEBIN" "$BASH_BIN" "$SCRIPT" --resume "$PYGATE_RUN_ID" 2>&1)"
  check "py-fallback resume: gated pass shows kinds bake" \
    "$(grep -qE 'kinds:[[:space:]]*bake' <<< "$PY_RESUME_COMPLETE" && echo yes)" "yes"
  check "py-fallback resume: gated pass shows evidence complete" \
    "$(grep -qE 'evidence:[[:space:]]*complete' <<< "$PY_RESUME_COMPLETE" && echo yes)" "yes"

  PY_LIST_COMPLETE="$(cd "$WORK" && PATH="$FAKEBIN" "$BASH_BIN" "$SCRIPT" --list "$PYGATE_RUN_ID" 2>&1)"
  check "py-fallback list: gated pass row kinds+evidence" \
    "$(echo "$PY_LIST_COMPLETE" | awk -F'\t' '$1=="PG1"{print $5","$6}')" "bake,complete"

  # ungated: a fresh `pass` with no --kinds, written entirely under the
  # fallback (PY_RUN_ID/C1 from Case 7 is unsuitable — it gets replaced to
  # `fail` later in that same case, so its final verdict is not `pass`).
  PYUNGATED_RUN_ID="test-run-py-ungated"
  (cd "$WORK" && PATH="$FAKEBIN" "$BASH_BIN" "$SCRIPT" "$PYUNGATED_RUN_ID" PU1 pass >/dev/null 2>&1)
  PY_RESUME_UNGATED="$(cd "$WORK" && PATH="$FAKEBIN" "$BASH_BIN" "$SCRIPT" --resume "$PYUNGATED_RUN_ID" 2>&1)"
  check "py-fallback resume: ungated pass shows kinds -" \
    "$(grep -qE 'kinds:[[:space:]]*-' <<< "$PY_RESUME_UNGATED" && echo yes)" "yes"
  check "py-fallback resume: ungated pass shows evidence ungated" \
    "$(grep -qE 'evidence:[[:space:]]*ungated' <<< "$PY_RESUME_UNGATED" && echo yes)" "yes"

  # n/a: a fresh blocked-with-kinds record written entirely under the fallback
  PYBLOCK_RUN_ID="test-run-py-blocked"
  PYBLOCK_CKPT_FILE="$WORK/.qa/runs/${PYBLOCK_RUN_ID}/checkpoint.json"
  (cd "$WORK" && PATH="$FAKEBIN" "$BASH_BIN" "$SCRIPT" "$PYBLOCK_RUN_ID" PB1 blocked --kinds bake >/dev/null 2>&1)
  PY_RESUME_NA="$(cd "$WORK" && PATH="$FAKEBIN" "$BASH_BIN" "$SCRIPT" --resume "$PYBLOCK_RUN_ID" 2>&1)"
  check "py-fallback resume: blocked shows evidence n/a" \
    "$(grep -qE 'evidence:[[:space:]]*n/a' <<< "$PY_RESUME_NA" && echo yes)" "yes"
  PY_LIST_NA="$(cd "$WORK" && PATH="$FAKEBIN" "$BASH_BIN" "$SCRIPT" --list "$PYBLOCK_RUN_ID" 2>&1)"
  check "py-fallback list: blocked row shows evidence n/a" \
    "$(echo "$PY_LIST_NA" | awk -F'\t' '$1=="PB1"{print $6}')" "n/a"

  echo "note - kinds/evidence jq-fallback sub-case: RAN (jq masked from PATH via a restricted fakebin)"
else
  echo "SKIP - kinds/evidence jq-fallback sub-case: jq or python3 not present on this host, cannot exercise fallback"
fi

# --- Case 30: persona-keying — pass C1 --persona admin, then pass C1
# --persona user -> TWO SEPARATE records (criteria length grows by 2, not
# replace); each carries its own persona. This is Task 15's core fix: a
# criterion recorded `pass` under one persona must never read as done for a
# different persona on resume. ------------------------------------------
PERSONA_RUN_ID="test-run-persona"
PERSONA_CKPT_FILE="$WORK/.qa/runs/${PERSONA_RUN_ID}/checkpoint.json"

(cd "$WORK" && bash "$SCRIPT" "$PERSONA_RUN_ID" C1 pass --persona admin >/dev/null)
check "persona: criteria count 1 after first persona upsert" \
  "$(get "$PERSONA_CKPT_FILE" '.criteria | length')" "1"
check "persona: admin record persona field" \
  "$(get "$PERSONA_CKPT_FILE" '.criteria[0].persona')" "admin"

(cd "$WORK" && bash "$SCRIPT" "$PERSONA_RUN_ID" C1 pass --persona user >/dev/null)
check "persona: criteria count grows to 2 (not replaced)" \
  "$(get "$PERSONA_CKPT_FILE" '.criteria | length')" "2"
check "persona: admin record still present after adding user" \
  "$(jq -r '[.criteria[] | select(.criterion_id=="C1" and .persona=="admin")] | length' "$PERSONA_CKPT_FILE")" "1"
check "persona: user record present" \
  "$(jq -r '[.criteria[] | select(.criterion_id=="C1" and .persona=="user")] | length' "$PERSONA_CKPT_FILE")" "1"
check "persona: both records have criterion_id C1" \
  "$(jq -r '[.criteria[].criterion_id] | unique | join(",")' "$PERSONA_CKPT_FILE")" "C1"

# --- Case 31: --resume/--list show both C1/admin and C1/user distinctly ----
# NOTE: assertions updated for the persona-as-own-column fix (Fix 30) — the
# criterion_id column ($1) is always the RAW criterion_id now (never
# "<criterion_id>@<persona>"), so admin/user rows are distinguished by
# filtering on the new trailing persona column ($7) instead.
PERSONA_LIST_OUT="$(cd "$WORK" && bash "$SCRIPT" --list "$PERSONA_RUN_ID")"
check "persona list: C1/admin row present" \
  "$(echo "$PERSONA_LIST_OUT" | awk -F'\t' '$1=="C1" && $7=="admin"{print "yes"}')" "yes"
check "persona list: C1/user row present" \
  "$(echo "$PERSONA_LIST_OUT" | awk -F'\t' '$1=="C1" && $7=="user"{print "yes"}')" "yes"
check "persona list: header row has persona as trailing column (deliberate change)" \
  "$(echo "$PERSONA_LIST_OUT" | head -1)" \
  "$(printf 'criterion_id\tverdict\tconfidence\tcheckpointed_at\tkinds\tevidence\tpersona')"

PERSONA_RESUME_OUT="$(cd "$WORK" && bash "$SCRIPT" --resume "$PERSONA_RUN_ID")"
check "persona resume: last record shows criterion_id C1" \
  "$(grep -qE 'criterion_id:[[:space:]]+C1' <<< "$PERSONA_RESUME_OUT" && echo yes)" "yes"
check "persona resume: last record shows persona user" \
  "$(grep -qE 'persona:[[:space:]]+user' <<< "$PERSONA_RESUME_OUT" && echo yes)" "yes"

# --- Case 32: no-persona upsert of C1 still replaces the no-persona C1
# (back-compat) and does NOT touch the persona-scoped records -------------
(cd "$WORK" && bash "$SCRIPT" "$PERSONA_RUN_ID" C1 fail >/dev/null)
check "persona: no-persona upsert grows count to 3 (new (none) record)" \
  "$(get "$PERSONA_CKPT_FILE" '.criteria | length')" "3"
check "persona: no-persona C1 record has persona empty" \
  "$(jq -r '[.criteria[] | select(.criterion_id=="C1" and (.persona // "")=="")] | length' "$PERSONA_CKPT_FILE")" "1"

(cd "$WORK" && bash "$SCRIPT" "$PERSONA_RUN_ID" C1 blocked >/dev/null)
check "persona: second no-persona upsert REPLACES (count stays 3)" \
  "$(get "$PERSONA_CKPT_FILE" '.criteria | length')" "3"
check "persona: no-persona C1 record now blocked" \
  "$(jq -r '.criteria[] | select(.criterion_id=="C1" and (.persona // "")=="") | .verdict' "$PERSONA_CKPT_FILE")" "blocked"
check "persona: admin record untouched by no-persona upserts" \
  "$(jq -r '.criteria[] | select(.criterion_id=="C1" and .persona=="admin") | .verdict' "$PERSONA_CKPT_FILE")" "pass"
check "persona: user record untouched by no-persona upserts" \
  "$(jq -r '.criteria[] | select(.criterion_id=="C1" and .persona=="user") | .verdict' "$PERSONA_CKPT_FILE")" "pass"

# --- Case 33: persona-scoped evidence gate -------------------------------
# record-evidence.sh writes under evidence/<persona>/<crit>/ when --persona
# is set; checkpoint.sh's gate, given --persona on a pass, must look there.
PGATE_RUN_ID="test-run-persona-gate"
PGATE_CKPT_FILE="$WORK/.qa/runs/${PGATE_RUN_ID}/checkpoint.json"
PGATE_EVID_PATH="$WORK/.qa/runs/${PGATE_RUN_ID}/evidence/admin/PC1/bake-read-back.json"

PGATE_EVID_OUT="$(cd "$WORK" && bash "$RECORD_SCRIPT" "$PGATE_RUN_ID" PC1 bake --persona admin --read-back '{"x":1}' --multiplicity N)"
check "persona evidence: written under evidence/admin/PC1/" \
  "$([[ -f "$PGATE_EVID_PATH" ]] && echo yes)" "yes"
check "persona evidence: stdout path is persona-scoped" \
  "$PGATE_EVID_OUT" "evidence/admin/PC1/bake-read-back.json"
check "persona evidence: NOT written under the non-persona path" \
  "$([[ ! -f "$WORK/.qa/runs/${PGATE_RUN_ID}/evidence/PC1/bake-read-back.json" ]] && echo yes)" "yes"

PGATE_OK_OUT="$(cd "$WORK" && bash "$SCRIPT" "$PGATE_RUN_ID" PC1 pass --persona admin --kinds bake 2>&1)"
RC_PGATE_OK=$?
check "persona gate: pass with persona-scoped evidence ACCEPTED" "$RC_PGATE_OK" "0"
check "persona gate: record written with persona admin" \
  "$(get "$PGATE_CKPT_FILE" '.criteria[0].persona')" "admin"

# same pass WITHOUT the persona-scoped evidence (a different persona, no
# evidence written for it yet) is REJECTED
PGATE_NOEV_ERR="$(cd "$WORK" && bash "$SCRIPT" "$PGATE_RUN_ID" PC1 pass --persona participant --kinds bake 2>&1 >/dev/null)"
RC_PGATE_NOEV=$?
check "persona gate: pass without persona-scoped evidence REJECTED" \
  "$([[ "$RC_PGATE_NOEV" -ne 0 ]] && echo yes)" "yes"
check "persona gate: rejection names the persona-scoped path" \
  "$(grep -qF 'evidence/participant/PC1/bake-read-back.json' <<< "$PGATE_NOEV_ERR" && echo yes)" "yes"
check "persona gate: rejected pass did not add a second record" \
  "$(get "$PGATE_CKPT_FILE" '.criteria | length')" "1"

# a plain (no --persona) pass for the same criterion also can't be satisfied
# by the admin persona's evidence — it looks at the non-persona-scoped path,
# which was never written, so it is also rejected.
PGATE_PLAIN_ERR="$(cd "$WORK" && bash "$SCRIPT" "$PGATE_RUN_ID" PC1 pass --kinds bake 2>&1 >/dev/null)"
RC_PGATE_PLAIN=$?
check "persona gate: no-persona pass can't reuse admin's evidence, REJECTED" \
  "$([[ "$RC_PGATE_PLAIN" -ne 0 ]] && echo yes)" "yes"
check "persona gate: no-persona rejection names the non-scoped path" \
  "$(grep -qF 'evidence/PC1/bake-read-back.json' <<< "$PGATE_PLAIN_ERR" && echo yes)" "yes"

# --- Case 34: persona record identity + persona-scoped gate under the
# jq-masked python3 fallback ----------------------------------------------
if command -v jq >/dev/null 2>&1 && command -v python3 >/dev/null 2>&1; then
  BASH_BIN="${BASH_BIN:-$(command -v bash)}"
  FAKEBIN="${FAKEBIN:-$WORK/fakebin}"
  mkdir -p "$FAKEBIN"
  for tool in date mkdir cat python3; do
    TOOL_PATH="$(command -v "$tool")"
    ln -sf "$TOOL_PATH" "$FAKEBIN/$tool"
  done

  PYP_RUN_ID="test-run-py-persona"
  PYP_CKPT_FILE="$WORK/.qa/runs/${PYP_RUN_ID}/checkpoint.json"

  # two-persona record identity under the python3 fallback
  (cd "$WORK" && PATH="$FAKEBIN" "$BASH_BIN" "$SCRIPT" "$PYP_RUN_ID" C1 pass --persona admin >/dev/null 2>&1)
  (cd "$WORK" && PATH="$FAKEBIN" "$BASH_BIN" "$SCRIPT" "$PYP_RUN_ID" C1 pass --persona user >/dev/null 2>&1)
  check "py-fallback persona: two records for C1 (admin, user)" \
    "$(python3 -c "import json;d=json.load(open('$PYP_CKPT_FILE'));print(len(d['criteria']))" 2>/dev/null)" "2"
  check "py-fallback persona: personas are admin and user" \
    "$(python3 -c "import json;d=json.load(open('$PYP_CKPT_FILE'));print(sorted(c['persona'] for c in d['criteria']))" 2>/dev/null)" "['admin', 'user']"

  # no-persona upsert of C1 still replaces only the no-persona C1
  (cd "$WORK" && PATH="$FAKEBIN" "$BASH_BIN" "$SCRIPT" "$PYP_RUN_ID" C1 fail >/dev/null 2>&1)
  (cd "$WORK" && PATH="$FAKEBIN" "$BASH_BIN" "$SCRIPT" "$PYP_RUN_ID" C1 blocked >/dev/null 2>&1)
  check "py-fallback persona: no-persona replace keeps count at 3" \
    "$(python3 -c "import json;d=json.load(open('$PYP_CKPT_FILE'));print(len(d['criteria']))" 2>/dev/null)" "3"
  check "py-fallback persona: admin/user records untouched (still pass)" \
    "$(python3 -c "import json;d=json.load(open('$PYP_CKPT_FILE'));print(sorted(c['verdict'] for c in d['criteria'] if c['persona']))" 2>/dev/null)" "['pass', 'pass']"

  # persona-scoped evidence gate under the python3 fallback
  PYPGATE_RUN_ID="test-run-py-persona-gate"
  PYPGATE_CKPT_FILE="$WORK/.qa/runs/${PYPGATE_RUN_ID}/checkpoint.json"
  PYPGATE_EVID_PATH="$WORK/.qa/runs/${PYPGATE_RUN_ID}/evidence/admin/PC1/bake-read-back.json"

  (cd "$WORK" && PATH="$FAKEBIN" "$BASH_BIN" "$RECORD_SCRIPT" "$PYPGATE_RUN_ID" PC1 bake --persona admin --read-back '{"x":1}' --multiplicity N >/dev/null 2>&1)
  check "py-fallback persona evidence: written under evidence/admin/PC1/" \
    "$([[ -f "$PYPGATE_EVID_PATH" ]] && echo yes)" "yes"

  PYPGATE_OK_OUT="$(cd "$WORK" && PATH="$FAKEBIN" "$BASH_BIN" "$SCRIPT" "$PYPGATE_RUN_ID" PC1 pass --persona admin --kinds bake 2>&1)"
  RC_PYPGATE_OK=$?
  check "py-fallback persona gate: pass with persona-scoped evidence ACCEPTED" "$RC_PYPGATE_OK" "0"

  PYPGATE_NOEV_ERR="$(cd "$WORK" && PATH="$FAKEBIN" "$BASH_BIN" "$SCRIPT" "$PYPGATE_RUN_ID" PC1 pass --persona participant --kinds bake 2>&1 >/dev/null)"
  RC_PYPGATE_NOEV=$?
  check "py-fallback persona gate: pass without persona-scoped evidence REJECTED" \
    "$([[ "$RC_PYPGATE_NOEV" -ne 0 ]] && echo yes)" "yes"
  check "py-fallback persona gate: rejected pass did not add a second record" \
    "$(python3 -c "import json;d=json.load(open('$PYPGATE_CKPT_FILE'));print(len(d['criteria']))" 2>/dev/null)" "1"

  echo "note - persona-keying jq-fallback sub-case: RAN (jq masked from PATH via a restricted fakebin)"
else
  echo "SKIP - persona-keying jq-fallback sub-case: jq or python3 not present on this host, cannot exercise fallback"
fi

# ===========================================================================
# Fix 25 — value-aware evidence gate: key PRESENCE alone let a `pass` be
# backed by evidence that itself proves a FAIL (match:false, status:500,
# readBack:null). These cases pin the VALUE checks added on top of the
# existing presence/non-empty/valid-JSON checks (which remain, unchanged,
# above).
# ===========================================================================

# --- Case 35: value-aware gate — computed match:false is REJECTED -----------
VGATE_RUN_ID="test-run-value-gate"
VGATE_CKPT_FILE="$WORK/.qa/runs/${VGATE_RUN_ID}/checkpoint.json"

(cd "$WORK" && bash "$RECORD_SCRIPT" "$VGATE_RUN_ID" VC1 computed --oracle 100 --observed 50 --match false >/dev/null)
VGATE_COMPUTED_ERR="$(cd "$WORK" && bash "$SCRIPT" "$VGATE_RUN_ID" VC1 pass --kinds computed 2>&1 >/dev/null)"
RC_VGATE_COMPUTED=$?
check "value gate: computed match:false rejected" "$([[ "$RC_VGATE_COMPUTED" -ne 0 ]] && echo yes)" "yes"
check "value gate: computed match:false stderr names match:false" \
  "$(grep -qF 'match:false' <<< "$VGATE_COMPUTED_ERR" && echo yes)" "yes"
check "value gate: computed match:false record not written" \
  "$([[ ! -f "$VGATE_CKPT_FILE" ]] && echo yes)" "yes"

# --- Case 36: value-aware gate — computed match:true is ACCEPTED ------------
(cd "$WORK" && bash "$RECORD_SCRIPT" "$VGATE_RUN_ID" VC1 computed --oracle 100 --observed 100 --match true >/dev/null)
VGATE_COMPUTED_OK_OUT="$(cd "$WORK" && bash "$SCRIPT" "$VGATE_RUN_ID" VC1 pass --kinds computed 2>&1)"
RC_VGATE_COMPUTED_OK=$?
check "value gate: computed match:true accepted" "$RC_VGATE_COMPUTED_OK" "0"
check "value gate: computed match:true record written" \
  "$([[ -f "$VGATE_CKPT_FILE" ]] && echo yes)" "yes"

# --- Case 37: value-aware gate — bake readBack:null w/ multiplicity N is
# REJECTED; a non-null readBack is ACCEPTED; readBack:null w/ multiplicity 0
# (legitimate empty state) is ACCEPTED --------------------------------------
VGATE_BAKE_RUN_ID="test-run-value-gate-bake"
VGATE_BAKE_CKPT_FILE="$WORK/.qa/runs/${VGATE_BAKE_RUN_ID}/checkpoint.json"

(cd "$WORK" && bash "$RECORD_SCRIPT" "$VGATE_BAKE_RUN_ID" VB1 bake --read-back null --multiplicity N >/dev/null)
VGATE_BAKE_ERR="$(cd "$WORK" && bash "$SCRIPT" "$VGATE_BAKE_RUN_ID" VB1 pass --kinds bake 2>&1 >/dev/null)"
RC_VGATE_BAKE=$?
check "value gate: bake readBack:null multiplicity N rejected" "$([[ "$RC_VGATE_BAKE" -ne 0 ]] && echo yes)" "yes"
check "value gate: bake readBack:null record not written" \
  "$([[ ! -f "$VGATE_BAKE_CKPT_FILE" ]] && echo yes)" "yes"

(cd "$WORK" && bash "$RECORD_SCRIPT" "$VGATE_BAKE_RUN_ID" VB1 bake --read-back '{"x":1}' --multiplicity N >/dev/null)
VGATE_BAKE_OK_OUT="$(cd "$WORK" && bash "$SCRIPT" "$VGATE_BAKE_RUN_ID" VB1 pass --kinds bake 2>&1)"
RC_VGATE_BAKE_OK=$?
check "value gate: bake readBack non-null multiplicity N accepted" "$RC_VGATE_BAKE_OK" "0"

VGATE_BAKE0_RUN_ID="test-run-value-gate-bake0"
VGATE_BAKE0_CKPT_FILE="$WORK/.qa/runs/${VGATE_BAKE0_RUN_ID}/checkpoint.json"
(cd "$WORK" && bash "$RECORD_SCRIPT" "$VGATE_BAKE0_RUN_ID" VB2 bake --read-back null --multiplicity 0 >/dev/null)
VGATE_BAKE0_OK_OUT="$(cd "$WORK" && bash "$SCRIPT" "$VGATE_BAKE0_RUN_ID" VB2 pass --kinds bake 2>&1)"
RC_VGATE_BAKE0_OK=$?
check "value gate: bake readBack:null multiplicity 0 accepted (empty state)" "$RC_VGATE_BAKE0_OK" "0"

# --- Case 38: value-aware gate — probe ok:false is REJECTED; the gate NEVER
# inspects the raw status code/range itself — an absence probe legitimately
# expecting 403/404 with ok:true is ACCEPTED --------------------------------
VGATE_PROBE_RUN_ID="test-run-value-gate-probe"
VGATE_PROBE_CKPT_FILE="$WORK/.qa/runs/${VGATE_PROBE_RUN_ID}/checkpoint.json"

(cd "$WORK" && bash "$RECORD_SCRIPT" "$VGATE_PROBE_RUN_ID" VP1 probe --status 500 --shape '{}' --ok false >/dev/null)
VGATE_PROBE_ERR="$(cd "$WORK" && bash "$SCRIPT" "$VGATE_PROBE_RUN_ID" VP1 pass --kinds probe 2>&1 >/dev/null)"
RC_VGATE_PROBE=$?
check "value gate: probe ok:false rejected" "$([[ "$RC_VGATE_PROBE" -ne 0 ]] && echo yes)" "yes"
check "value gate: probe ok:false record not written" \
  "$([[ ! -f "$VGATE_PROBE_CKPT_FILE" ]] && echo yes)" "yes"

(cd "$WORK" && bash "$RECORD_SCRIPT" "$VGATE_PROBE_RUN_ID" VP1 probe --status 403 --shape '{}' --ok true >/dev/null)
VGATE_PROBE_ABSENCE_OUT="$(cd "$WORK" && bash "$SCRIPT" "$VGATE_PROBE_RUN_ID" VP1 pass --kinds probe 2>&1)"
RC_VGATE_PROBE_ABSENCE=$?
check "value gate: probe status 403 with ok:true accepted (absence probe, no status-range trap)" "$RC_VGATE_PROBE_ABSENCE" "0"

VGATE_PROBE2_RUN_ID="test-run-value-gate-probe2"
VGATE_PROBE2_CKPT_FILE="$WORK/.qa/runs/${VGATE_PROBE2_RUN_ID}/checkpoint.json"
(cd "$WORK" && bash "$RECORD_SCRIPT" "$VGATE_PROBE2_RUN_ID" VP2 probe --status 200 --shape '{"ok":true}' --ok true >/dev/null)
VGATE_PROBE2_OK_OUT="$(cd "$WORK" && bash "$SCRIPT" "$VGATE_PROBE2_RUN_ID" VP2 pass --kinds probe 2>&1)"
RC_VGATE_PROBE2_OK=$?
check "value gate: probe status 200 ok:true accepted" "$RC_VGATE_PROBE2_OK" "0"

# --- Case 39: record-evidence.sh probe now REQUIRES --ok --------------------
(cd "$WORK" && bash "$RECORD_SCRIPT" "$VGATE_PROBE2_RUN_ID" VP3 probe --status 200 --shape '{}' >/dev/null 2>&1)
RC_PROBE_MISSING_OK=$?
check "record-evidence probe missing --ok exits nonzero" "$([[ "$RC_PROBE_MISSING_OK" -ne 0 ]] && echo yes)" "yes"

# --- Case 40: value-aware gate exercised under the jq-masked python3
# fallback (computed + probe; both jq and python3 paths must implement the
# value checks identically) --------------------------------------------------
if command -v jq >/dev/null 2>&1 && command -v python3 >/dev/null 2>&1; then
  BASH_BIN="${BASH_BIN:-$(command -v bash)}"
  FAKEBIN="${FAKEBIN:-$WORK/fakebin}"
  mkdir -p "$FAKEBIN"
  for tool in date mkdir cat python3; do
    TOOL_PATH="$(command -v "$tool")"
    ln -sf "$TOOL_PATH" "$FAKEBIN/$tool"
  done

  PYVGATE_RUN_ID="test-run-py-value-gate"
  PYVGATE_CKPT_FILE="$WORK/.qa/runs/${PYVGATE_RUN_ID}/checkpoint.json"

  (cd "$WORK" && PATH="$FAKEBIN" "$BASH_BIN" "$RECORD_SCRIPT" "$PYVGATE_RUN_ID" PVC1 computed --oracle 100 --observed 50 --match false >/dev/null 2>&1)
  PYVGATE_COMPUTED_ERR="$(cd "$WORK" && PATH="$FAKEBIN" "$BASH_BIN" "$SCRIPT" "$PYVGATE_RUN_ID" PVC1 pass --kinds computed 2>&1 >/dev/null)"
  RC_PYVGATE_COMPUTED=$?
  check "py-fallback value gate: computed match:false rejected" "$([[ "$RC_PYVGATE_COMPUTED" -ne 0 ]] && echo yes)" "yes"
  check "py-fallback value gate: computed match:false record not written" \
    "$([[ ! -f "$PYVGATE_CKPT_FILE" ]] && echo yes)" "yes"

  (cd "$WORK" && PATH="$FAKEBIN" "$BASH_BIN" "$RECORD_SCRIPT" "$PYVGATE_RUN_ID" PVC1 computed --oracle 100 --observed 100 --match true >/dev/null 2>&1)
  PYVGATE_COMPUTED_OK_OUT="$(cd "$WORK" && PATH="$FAKEBIN" "$BASH_BIN" "$SCRIPT" "$PYVGATE_RUN_ID" PVC1 pass --kinds computed 2>&1)"
  RC_PYVGATE_COMPUTED_OK=$?
  check "py-fallback value gate: computed match:true accepted" "$RC_PYVGATE_COMPUTED_OK" "0"

  PYVGATE_PROBE_RUN_ID="test-run-py-value-gate-probe"
  PYVGATE_PROBE_CKPT_FILE="$WORK/.qa/runs/${PYVGATE_PROBE_RUN_ID}/checkpoint.json"
  (cd "$WORK" && PATH="$FAKEBIN" "$BASH_BIN" "$RECORD_SCRIPT" "$PYVGATE_PROBE_RUN_ID" PVP1 probe --status 500 --shape '{}' --ok false >/dev/null 2>&1)
  PYVGATE_PROBE_ERR="$(cd "$WORK" && PATH="$FAKEBIN" "$BASH_BIN" "$SCRIPT" "$PYVGATE_PROBE_RUN_ID" PVP1 pass --kinds probe 2>&1 >/dev/null)"
  RC_PYVGATE_PROBE=$?
  check "py-fallback value gate: probe ok:false rejected" "$([[ "$RC_PYVGATE_PROBE" -ne 0 ]] && echo yes)" "yes"
  check "py-fallback value gate: probe ok:false record not written" \
    "$([[ ! -f "$PYVGATE_PROBE_CKPT_FILE" ]] && echo yes)" "yes"

  (cd "$WORK" && PATH="$FAKEBIN" "$BASH_BIN" "$RECORD_SCRIPT" "$PYVGATE_PROBE_RUN_ID" PVP1 probe --status 403 --shape '{}' --ok true >/dev/null 2>&1)
  PYVGATE_PROBE_OK_OUT="$(cd "$WORK" && PATH="$FAKEBIN" "$BASH_BIN" "$SCRIPT" "$PYVGATE_PROBE_RUN_ID" PVP1 pass --kinds probe 2>&1)"
  RC_PYVGATE_PROBE_OK=$?
  check "py-fallback value gate: probe status 403 ok:true accepted (absence probe)" "$RC_PYVGATE_PROBE_OK" "0"

  echo "note - value-aware gate jq-fallback sub-case: RAN (jq masked from PATH via a restricted fakebin)"
else
  echo "SKIP - value-aware gate jq-fallback sub-case: jq or python3 not present on this host, cannot exercise fallback"
fi

# ===========================================================================
# Fix 27 — proper JSON encoding for --kinds/--evidence-refs (no jq/python3
# divergence on quote/metachar values). The old hand-rolled CSV->JSON
# builders (csv_to_json_array's string concat, the awk --evidence-refs
# builder) produced INVALID JSON for any value containing a `"`/`\`: jq's
# --argjson then hard-failed (leaving a stray checkpoint.json.tmp.<pid>),
# while the python3 fallback silently substituted `[]` and reported success
# — a `pass` on a python3-only host silently lost its evidence trail. These
# cases pin the fix: a proper encoder round-trips the value as DATA,
# identically under jq and jq-masked-python3.
# ===========================================================================

# --- Case 41: --kinds with an embedded double-quote round-trips as DATA
# (not corrupted, not silently dropped) under jq ----------------------------
ENC_RUN_ID="test-run-encoding"
ENC_CKPT_FILE="$WORK/.qa/runs/${ENC_RUN_ID}/checkpoint.json"
KINDS_QUOTE_VAL='bake"evil'

ENC_KINDS_OUT="$(cd "$WORK" && bash "$SCRIPT" "$ENC_RUN_ID" EK1 blocked --kinds "$KINDS_QUOTE_VAL" 2>&1)"
RC_ENC_KINDS=$?
check "encoding: --kinds with embedded quote exits zero (jq)" "$RC_ENC_KINDS" "0"
check "encoding: --kinds with embedded quote round-trips as data (jq)" \
  "$(jq -r '.criteria[0].kinds[0]' "$ENC_CKPT_FILE")" "$KINDS_QUOTE_VAL"

# --- Case 42: --evidence-refs with an embedded quote round-trips as DATA,
# and a comma-separated second item is preserved too (jq) -------------------
EVREF_VAL='foo"bar,baz'
ENC_EVREF_OUT="$(cd "$WORK" && bash "$SCRIPT" "$ENC_RUN_ID" EK2 blocked --evidence-refs "$EVREF_VAL" 2>&1)"
RC_ENC_EVREF=$?
check "encoding: --evidence-refs with embedded quote exits zero (jq)" "$RC_ENC_EVREF" "0"
check "encoding: --evidence-refs item 1 round-trips as data (jq)" \
  "$(jq -r '.criteria[] | select(.criterion_id=="EK2") | .evidence_refs[0]' "$ENC_CKPT_FILE")" 'foo"bar'
check "encoding: --evidence-refs item 2 round-trips as data (jq)" \
  "$(jq -r '.criteria[] | select(.criterion_id=="EK2") | .evidence_refs[1]' "$ENC_CKPT_FILE")" "baz"

# --- Case 43: no stray checkpoint.json.tmp.* remains after a jq processing
# failure (corrupt an existing checkpoint.json so jq's read/filter fails) --
TMPLEAK_RUN_ID="test-run-tmp-leak"
TMPLEAK_DIR="$WORK/.qa/runs/${TMPLEAK_RUN_ID}"
(cd "$WORK" && bash "$SCRIPT" "$TMPLEAK_RUN_ID" TL1 blocked >/dev/null 2>&1)
echo 'not valid json at all' > "$TMPLEAK_DIR/checkpoint.json"
TMPLEAK_ERR="$(cd "$WORK" && bash "$SCRIPT" "$TMPLEAK_RUN_ID" TL2 blocked 2>&1)"
RC_TMPLEAK=$?
check "tmp-leak: jq processing failure exits nonzero" "$([[ "$RC_TMPLEAK" -ne 0 ]] && echo yes)" "yes"
check "tmp-leak: no stray checkpoint.json.tmp.* remains" \
  "$(find "$TMPLEAK_DIR" -maxdepth 1 -name 'checkpoint.json.tmp.*' | wc -l | tr -d '[:space:]')" "0"

# --- Case 44: a genuinely malformed raw-JSON-array --evidence-refs value
# dies non-zero, with NOTHING written (no run dir even created) — under jq -
BADJSON_RUN_ID="test-run-badjson"
BADJSON_DIR="$WORK/.qa/runs/${BADJSON_RUN_ID}"
BADJSON_ERR="$(cd "$WORK" && bash "$SCRIPT" "$BADJSON_RUN_ID" BJ1 blocked --evidence-refs '[not valid json' 2>&1)"
RC_BADJSON=$?
check "malformed evidence-refs JSON: exits nonzero (jq)" "$([[ "$RC_BADJSON" -ne 0 ]] && echo yes)" "yes"
check "malformed evidence-refs JSON: nothing written (jq)" \
  "$([[ ! -d "$BADJSON_DIR" ]] && echo yes)" "yes"

# --- Case 45: the SAME encoding cases (41, 42, 44) under the jq-masked
# python3 fallback — outcome must be IDENTICAL (round-trip preserved, or the
# SAME die-non-zero-nothing-written for malformed input), never "python3
# silently substitutes []" while jq dies -------------------------------------
if command -v jq >/dev/null 2>&1 && command -v python3 >/dev/null 2>&1; then
  BASH_BIN="${BASH_BIN:-$(command -v bash)}"
  FAKEBIN="${FAKEBIN:-$WORK/fakebin}"
  mkdir -p "$FAKEBIN"
  for tool in date mkdir cat python3; do
    TOOL_PATH="$(command -v "$tool")"
    ln -sf "$TOOL_PATH" "$FAKEBIN/$tool"
  done

  PYENC_RUN_ID="test-run-py-encoding"
  PYENC_CKPT_FILE="$WORK/.qa/runs/${PYENC_RUN_ID}/checkpoint.json"

  PYENC_KINDS_OUT="$(cd "$WORK" && PATH="$FAKEBIN" "$BASH_BIN" "$SCRIPT" "$PYENC_RUN_ID" PEK1 blocked --kinds "$KINDS_QUOTE_VAL" 2>&1)"
  RC_PYENC_KINDS=$?
  check "py-fallback encoding: --kinds with embedded quote exits zero" "$RC_PYENC_KINDS" "0"
  check "py-fallback encoding: --kinds with embedded quote round-trips as data" \
    "$(python3 -c "import json;d=json.load(open('$PYENC_CKPT_FILE'));print(d['criteria'][0]['kinds'][0])" 2>/dev/null)" "$KINDS_QUOTE_VAL"

  PYENC_EVREF_OUT="$(cd "$WORK" && PATH="$FAKEBIN" "$BASH_BIN" "$SCRIPT" "$PYENC_RUN_ID" PEK2 blocked --evidence-refs "$EVREF_VAL" 2>&1)"
  RC_PYENC_EVREF=$?
  check "py-fallback encoding: --evidence-refs with embedded quote exits zero" "$RC_PYENC_EVREF" "0"
  check "py-fallback encoding: --evidence-refs item 1 round-trips as data" \
    "$(python3 -c "import json;d=json.load(open('$PYENC_CKPT_FILE'));print([c['evidence_refs'] for c in d['criteria'] if c['criterion_id']=='PEK2'][0][0])" 2>/dev/null)" 'foo"bar'
  check "py-fallback encoding: --evidence-refs item 2 round-trips as data" \
    "$(python3 -c "import json;d=json.load(open('$PYENC_CKPT_FILE'));print([c['evidence_refs'] for c in d['criteria'] if c['criterion_id']=='PEK2'][0][1])" 2>/dev/null)" "baz"

  # malformed raw-JSON --evidence-refs under python3-fallback: SAME failure
  # as jq (Case 44) — non-zero, nothing written. This is the audit's key
  # symptom: python3 must NOT succeed-with-[] while jq dies.
  PYBADJSON_RUN_ID="test-run-py-badjson"
  PYBADJSON_DIR="$WORK/.qa/runs/${PYBADJSON_RUN_ID}"
  PYBADJSON_ERR="$(cd "$WORK" && PATH="$FAKEBIN" "$BASH_BIN" "$SCRIPT" "$PYBADJSON_RUN_ID" PBJ1 blocked --evidence-refs '[not valid json' 2>&1)"
  RC_PYBADJSON=$?
  check "py-fallback malformed evidence-refs JSON: exits nonzero (SAME as jq)" "$([[ "$RC_PYBADJSON" -ne 0 ]] && echo yes)" "yes"
  check "py-fallback malformed evidence-refs JSON: nothing written (SAME as jq)" \
    "$([[ ! -d "$PYBADJSON_DIR" ]] && echo yes)" "yes"

  echo "note - encoding jq-fallback sub-case: RAN (jq masked from PATH via a restricted fakebin)"
else
  echo "SKIP - encoding jq-fallback sub-case: jq or python3 not present on this host, cannot exercise fallback"
fi

# ===========================================================================
# Fix 28 — path-traversal rejection for --persona / criterion-id / run-id.
# A value containing '/', '..', or a leading '-' must be rejected BEFORE it
# is ever used to build a path — in BOTH checkpoint.sh and
# record-evidence.sh. (Verified pre-fix: --persona '../../../evil' wrote to
# .qa/evil/...; the gate could be pointed at an arbitrary pre-existing file
# outside the run dir to satisfy it.)
# ===========================================================================

# --- Case 46: record-evidence.sh --persona '../../evil' is REJECTED; nothing
# written anywhere under .qa/ (not even the run dir) -------------------------
TRAV_RUN_ID="test-run-traversal"
TRAV_QA_ROOT="$WORK/.qa"
TRAV_ERR="$(cd "$WORK" && bash "$RECORD_SCRIPT" "$TRAV_RUN_ID" C1 bake --persona '../../evil' --read-back '{"x":1}' --multiplicity N 2>&1)"
RC_TRAV=$?
check "traversal: record-evidence --persona '../../evil' rejected" "$([[ "$RC_TRAV" -ne 0 ]] && echo yes)" "yes"
check "traversal: nothing written under .qa/ (no 'evil' path anywhere)" \
  "$(find "$TRAV_QA_ROOT" -iname '*evil*' 2>/dev/null | wc -l | tr -d '[:space:]')" "0"
check "traversal: the run dir itself was not created either" \
  "$([[ ! -d "$WORK/.qa/runs/${TRAV_RUN_ID}" ]] && echo yes)" "yes"

# --- Case 47: record-evidence.sh criterion-id containing '/' is REJECTED --
TRAV2_ERR="$(cd "$WORK" && bash "$RECORD_SCRIPT" "$TRAV_RUN_ID" 'a/b' bake --read-back '{"x":1}' --multiplicity N 2>&1)"
RC_TRAV2=$?
check "traversal: record-evidence criterion-id with '/' rejected" "$([[ "$RC_TRAV2" -ne 0 ]] && echo yes)" "yes"

# --- Case 48: checkpoint.sh --persona '../x' is REJECTED; nothing written -
TRAV3_CKPT_FILE="$WORK/.qa/runs/${TRAV_RUN_ID}/checkpoint.json"
TRAV3_ERR="$(cd "$WORK" && bash "$SCRIPT" "$TRAV_RUN_ID" C1 pass --persona '../x' --kinds bake 2>&1)"
RC_TRAV3=$?
check "traversal: checkpoint.sh --persona '../x' rejected" "$([[ "$RC_TRAV3" -ne 0 ]] && echo yes)" "yes"
check "traversal: checkpoint.sh --persona '../x' wrote no checkpoint file" \
  "$([[ ! -f "$TRAV3_CKPT_FILE" ]] && echo yes)" "yes"

# --- Case 49: checkpoint.sh run-id with '/'+'..' and criterion-id with '..'
# are both REJECTED -----------------------------------------------------------
TRAV4_ERR="$(cd "$WORK" && bash "$SCRIPT" 'run/../evil' C1 pass --kinds bake 2>&1)"
RC_TRAV4=$?
check "traversal: checkpoint.sh run-id with '/' + '..' rejected" "$([[ "$RC_TRAV4" -ne 0 ]] && echo yes)" "yes"

TRAV5_ERR="$(cd "$WORK" && bash "$SCRIPT" "$TRAV_RUN_ID" '../evil-crit' pass --kinds bake 2>&1)"
RC_TRAV5=$?
check "traversal: checkpoint.sh criterion-id with '..' rejected" "$([[ "$RC_TRAV5" -ne 0 ]] && echo yes)" "yes"

# --- Case 50: the evidence gate can't be pointed at a pre-existing,
# well-formed artifact OUTSIDE the run dir via a traversal persona — the
# audit's exact "gate bypass" scenario. Rejected before gate_pass ever runs,
# so no bypass is even attempted. --------------------------------------------
mkdir -p "$WORK/.qa/outside-evil"
echo '{"readBack":{"x":1},"multiplicity":"N"}' > "$WORK/.qa/outside-evil/bake-read-back.json"
TRAV6_ERR="$(cd "$WORK" && bash "$SCRIPT" "$TRAV_RUN_ID" GATEBYPASS pass --persona '../outside-evil' --kinds bake 2>&1)"
RC_TRAV6=$?
check "traversal: gate-bypass attempt via --persona '../outside-evil' rejected" "$([[ "$RC_TRAV6" -ne 0 ]] && echo yes)" "yes"

# ===========================================================================
# Fix 2728 — validate_token must reject a bare '.' and an all-dots value
# (e.g. '...'), not just a '..' substring. A lone '.' or all-dots token
# normalizes away when interpolated into a path (evidence/./<crit>/... ->
# evidence/<crit>/..., .qa/runs/. -> .qa/runs/), silently colliding with the
# NO-persona identity / escaping the per-run directory. This breaks the
# exact isolation Fix 28 closed. Both checkpoint.sh and record-evidence.sh
# must reject these BEFORE any write.
# ===========================================================================

# --- Case 51: record-evidence.sh --persona '.' is REJECTED; the bake
# artifact for a DIFFERENT (no-persona) identity is never written/overwritten
DOT_RUN_ID="test-run-dot"
DOT_QA_ROOT="$WORK/.qa/runs/${DOT_RUN_ID}"
DOT_NOPERSONA_BAKE="$DOT_QA_ROOT/evidence/DC1/bake-read-back.json"

DOT_ERR="$(cd "$WORK" && bash "$RECORD_SCRIPT" "$DOT_RUN_ID" DC1 bake --persona '.' --read-back '{"x":1}' --multiplicity N 2>&1)"
RC_DOT=$?
check "bare-dot: record-evidence --persona '.' rejected" "$([[ "$RC_DOT" -ne 0 ]] && echo yes)" "yes"
check "bare-dot: no-persona bake artifact NOT written/overwritten" \
  "$([[ ! -f "$DOT_NOPERSONA_BAKE" ]] && echo yes)" "yes"

# --- Case 52: checkpoint.sh with run-id '.' is REJECTED; no checkpoint.json
# written directly into .qa/runs/ (the '.' collapse target) -----------------
DOT2_ERR="$(cd "$WORK" && bash "$SCRIPT" '.' C1 blocked 2>&1)"
RC_DOT2=$?
check "bare-dot: checkpoint.sh run-id '.' rejected" "$([[ "$RC_DOT2" -ne 0 ]] && echo yes)" "yes"
check "bare-dot: no checkpoint.json written into .qa/runs/ directly" \
  "$([[ ! -f "$WORK/.qa/runs/checkpoint.json" ]] && echo yes)" "yes"

# --- Case 53: all-dots persona ('...') is REJECTED too, not just a lone '.' -
DOT3_ERR="$(cd "$WORK" && bash "$SCRIPT" "$DOT_RUN_ID" C1 pass --persona '...' --kinds bake 2>&1 >/dev/null)"
RC_DOT3=$?
check "bare-dot: checkpoint.sh --persona '...' (all-dots) rejected" "$([[ "$RC_DOT3" -ne 0 ]] && echo yes)" "yes"

DOT4_ERR="$(cd "$WORK" && bash "$RECORD_SCRIPT" "$DOT_RUN_ID" C1 bake --persona '...' --read-back '{"x":1}' --multiplicity N 2>&1)"
RC_DOT4=$?
check "bare-dot: record-evidence --persona '...' (all-dots) rejected" "$([[ "$RC_DOT4" -ne 0 ]] && echo yes)" "yes"

# --- Case 54: regression — a normal --persona admin still works ------------
DOT5_OUT="$(cd "$WORK" && bash "$RECORD_SCRIPT" "$DOT_RUN_ID" C1 bake --persona admin --read-back '{"x":1}' --multiplicity N)"
check "bare-dot regression: --persona admin still accepted" \
  "$DOT5_OUT" "evidence/admin/C1/bake-read-back.json"
DOT6_OUT="$(cd "$WORK" && bash "$SCRIPT" "$DOT_RUN_ID" C1 pass --persona admin --kinds bake 2>&1)"
RC_DOT6=$?
check "bare-dot regression: checkpoint.sh --persona admin still accepted" "$RC_DOT6" "0"

# ===========================================================================
# Fix 2728 — upsert_jq's mv "$tmp" "$file" must be guarded: if mv fails
# (disk full/permission), the temp file must still be cleaned up, not leaked
# under errexit. Simulated by making the destination directory read-only so
# `mv` into it fails.
# ===========================================================================

# --- Case 55: mv failure during upsert_jq does not leak the .tmp.$$ file ---
# A fake `mv` that always fails is placed first on PATH so jq succeeds
# (writes $tmp) but the subsequent `mv "$tmp" "$file"` fails — exercising
# the exact post-jq-success failure path Finding 2 targets, portably (no
# root/chmod dependency).
if command -v jq >/dev/null 2>&1; then
  MVFAKEBIN="$WORK/mvfakebin"
  mkdir -p "$MVFAKEBIN"
  printf '#!/usr/bin/env bash\nexit 1\n' > "$MVFAKEBIN/mv"
  chmod +x "$MVFAKEBIN/mv"

  MVFAIL_RUN_ID="test-run-mvfail"
  MVFAIL_DIR="$WORK/.qa/runs/${MVFAIL_RUN_ID}"
  (cd "$WORK" && bash "$SCRIPT" "$MVFAIL_RUN_ID" M1 blocked >/dev/null 2>&1)
  MVFAIL_ERR="$(cd "$WORK" && PATH="$MVFAKEBIN:$PATH" bash "$SCRIPT" "$MVFAIL_RUN_ID" M2 blocked 2>&1)"
  RC_MVFAIL=$?
  check "mv-guard: mv failure exits nonzero" "$([[ "$RC_MVFAIL" -ne 0 ]] && echo yes)" "yes"
  check "mv-guard: no stray checkpoint.json.tmp.* remains after mv failure" \
    "$(find "$MVFAIL_DIR" -maxdepth 1 -name 'checkpoint.json.tmp.*' | wc -l | tr -d '[:space:]')" "0"
  check "mv-guard: original checkpoint.json unchanged (M2 not merged in)" \
    "$(jq -r '.criteria | length' "$MVFAIL_DIR/checkpoint.json" 2>/dev/null)" "1"
else
  echo "SKIP - mv-guard sub-case: jq not present on this host"
fi

# ===========================================================================
# Task 3 (durable substrate) — checkpoint.sh's upsert now appends a
# criterion_verdict event to the journal, then folds it into checkpoint.json,
# instead of mutating checkpoint.json in place (journal.ndjson is now the
# source of truth; checkpoint.json is a derived projection). These cases pin
# that wiring, additively — no assertion above is touched.
# ===========================================================================

FOLD_SCRIPT="$HERE/../../skills/checkpointing-qa-memory/scripts/fold.sh"

# --- Case 56: journal-backing — an upsert appends journal.ndjson, whose LAST
# line is a criterion_verdict event carrying the right criterionId/verdict/
# personaId -------------------------------------------------------------
JBACK_RUN_ID="test-run-journal-backing"
JBACK_JOURNAL="$WORK/.qa/runs/${JBACK_RUN_ID}/journal.ndjson"

(cd "$WORK" && bash "$SCRIPT" "$JBACK_RUN_ID" JB1 pass >/dev/null)
check "journal-backing: journal.ndjson exists after upsert" \
  "$([[ -f "$JBACK_JOURNAL" ]] && echo yes)" "yes"

JBACK_LAST_LINE="$(tail -n 1 "$JBACK_JOURNAL")"
check "journal-backing: last line is a criterion_verdict" \
  "$(echo "$JBACK_LAST_LINE" | jq -r '.event')" "criterion_verdict"
check "journal-backing: last line criterionId is JB1" \
  "$(echo "$JBACK_LAST_LINE" | jq -r '.criterionId')" "JB1"
check "journal-backing: last line verdict is pass" \
  "$(echo "$JBACK_LAST_LINE" | jq -r '.verdict')" "pass"
check "journal-backing: last line personaId is empty (no --persona)" \
  "$(echo "$JBACK_LAST_LINE" | jq -r '.personaId')" ""

# --- Case 57: re-fold reproduces the same record — deleting checkpoint.json
# and re-running fold.sh against the SAME journal must regenerate a
# canonically identical .criteria[0] record (the journal, not
# checkpoint.json, is the source of truth) ------------------------------
JBACK_CKPT="$WORK/.qa/runs/${JBACK_RUN_ID}/checkpoint.json"
JBACK_BEFORE="$(jq -Sc '.criteria[0]' "$JBACK_CKPT")"
rm -f "$JBACK_CKPT"
(cd "$WORK" && bash "$FOLD_SCRIPT" "$JBACK_RUN_ID" >/dev/null)
JBACK_AFTER="$(jq -Sc '.criteria[0]' "$JBACK_CKPT")"
check "journal-backing: re-fold recreates checkpoint.json" \
  "$([[ -f "$JBACK_CKPT" ]] && echo yes)" "yes"
check "journal-backing: re-fold reproduces the identical .criteria[0] record" \
  "$JBACK_AFTER" "$JBACK_BEFORE"

# --- Case 58: resume-order parity (grill Q7) — C1 keeps its FIRST-SEEN slot
# (not moved to the end) when re-upserted with a new verdict; --resume still
# reports the LAST-in-first-seen-order criterion (C2), matching legacy
# in-place-upsert behaviour -----------------------------------------------
RORDER_RUN_ID="test-run-resume-order"
RORDER_CKPT="$WORK/.qa/runs/${RORDER_RUN_ID}/checkpoint.json"

(cd "$WORK" && bash "$SCRIPT" "$RORDER_RUN_ID" C1 pass >/dev/null)
(cd "$WORK" && bash "$SCRIPT" "$RORDER_RUN_ID" C2 pass >/dev/null)
(cd "$WORK" && bash "$SCRIPT" "$RORDER_RUN_ID" C1 fail >/dev/null)

check "resume-order parity: C1 keeps its first-seen slot (order == C1,C2)" \
  "$(jq -c '[.criteria[].criterion_id]' "$RORDER_CKPT")" '["C1","C2"]'
check "resume-order parity: C1's verdict updated in place (fail)" \
  "$(jq -r '.criteria[0].verdict' "$RORDER_CKPT")" "fail"

RORDER_RESUME_OUT="$(cd "$WORK" && bash "$SCRIPT" --resume "$RORDER_RUN_ID")"
check "resume-order parity: --resume returns C2 as last (not C1)" \
  "$(grep -qE 'criterion_id:[[:space:]]+C2' <<< "$RORDER_RESUME_OUT" && echo yes)" "yes"
check "resume-order parity: --resume skip-to line names C2" \
  "$(grep -qF 'Skip all criteria up to and including: C2' <<< "$RORDER_RESUME_OUT" && echo yes)" "yes"

# --- Case 59-63: Plan H1 Task 3 (#2 binding) — the pass-gate independently
# RE-DERIVES a criterion's required evidence kinds from its checklist.json
# row (via required-kinds.sh) and rejects a `pass` unless the recorded
# --kinds is a SUPERSET, closing the "drop human-action from --kinds" hole
# (AC-3). Each row below deliberately understates its OWN `requiredKinds`
# field (e.g. C_MUT claims only `["bake"]`) to prove the gate never trusts
# it — only the row's kind/tags/action (fed to required-kinds.sh) govern
# enforcement. Back-compat: no checklist.json, no matching row, or an empty
# derivation must all keep TODAY's un-gated behavior (Case 19) unchanged. ---
KGATE2_RUN_ID="test-run-kinds-gate"
KGATE2_DIR="$WORK/.qa/runs/${KGATE2_RUN_ID}"
mkdir -p "$KGATE2_DIR"
cat > "$KGATE2_DIR/checklist.json" <<'EOF'
[
  {"id":"C_MUT","surface":"/founders","kind":"happy-path","tags":[],"action":"Create a founder","requiredKinds":["bake"],"assertedState":null,"humanAction":true},
  {"id":"C_RO","surface":"/founders","kind":"loading-state","tags":["read-only"],"action":"See the spinner","requiredKinds":[],"assertedState":null,"humanAction":false}
]
EOF

# --- Case 59: mutating criterion, --kinds bake (drops the re-derived
# human-action) -> REJECTED naming human-action, nothing written (AC-3) ----
KGATE2_REJ_ERR="$(cd "$WORK" && bash "$SCRIPT" "$KGATE2_RUN_ID" C_MUT pass --kinds bake 2>&1 >/dev/null)"
RC_KGATE2_REJ=$?
check "kinds-gate: mutating criterion pass --kinds bake (drops human-action) rejected" \
  "$([[ "$RC_KGATE2_REJ" -ne 0 ]] && echo yes)" "yes"
check "kinds-gate: reject message names the missing kind human-action" \
  "$(grep -qF 'human-action' <<< "$KGATE2_REJ_ERR" && echo yes)" "yes"
check "kinds-gate: reject writes no checkpoint file" \
  "$([[ ! -f "$KGATE2_DIR/checkpoint.json" ]] && echo yes)" "yes"

# --- Case 60: same criterion, --kinds bake,human-action (a true superset)
# with BOTH artifacts recorded -> ACCEPTED ----------------------------------
(cd "$WORK" && bash "$RECORD_SCRIPT" "$KGATE2_RUN_ID" C_MUT bake --read-back '{"founders":1}' --multiplicity N >/dev/null)
(cd "$WORK" && bash "$RECORD_SCRIPT" "$KGATE2_RUN_ID" C_MUT action-trace \
  --steps '[{"tool":"browser_click","target":"#add","phase":"act"}]' \
  --session-calls '[{"class":"human-path","mutating":true,"code":"click"}]' \
  --fingerprint-before '0' --fingerprint-after '1' \
  --action "add founder" >/dev/null)

RC_KGATE2_OK="$(cd "$WORK" && bash "$SCRIPT" "$KGATE2_RUN_ID" C_MUT pass --kinds bake,human-action >/dev/null 2>&1; echo $?)"
check "kinds-gate: --kinds bake,human-action (superset) accepted" "$RC_KGATE2_OK" "0"
check "kinds-gate: accepted record written" "$([[ -f "$KGATE2_DIR/checkpoint.json" ]] && echo yes)" "yes"
check "kinds-gate: accepted verdict is pass" \
  "$(get "$KGATE2_DIR/checkpoint.json" '.criteria[0].verdict')" "pass"
check "kinds-gate: accepted stored kinds has both bake and human-action" \
  "$(get "$KGATE2_DIR/checkpoint.json" '.criteria[0].kinds | (index("bake") != null) and (index("human-action") != null)')" "true"

# --- Case 61: a criterion with NO row in checklist.json (file present, id
# absent) -> today's un-gated note preserved, exactly Case 19's semantics --
KGATE2_NOROW_ERR="$(cd "$WORK" && bash "$SCRIPT" "$KGATE2_RUN_ID" C_NOROW pass 2>&1 >/dev/null)"
RC_KGATE2_NOROW=$?
check "kinds-gate: criterion absent from checklist.json -> pass with no --kinds still accepted" \
  "$RC_KGATE2_NOROW" "0"
check "kinds-gate: absent-row pass keeps the un-gated stderr note" \
  "$(grep -qi 'un-gated\|ungated' <<< "$KGATE2_NOROW_ERR" && echo yes)" "yes"

# --- Case 62: a read-only criterion (row derives the EMPTY set) -> any/no
# kinds accepted; an empty derivation must NOT force gating ----------------
KGATE2_RO_ERR="$(cd "$WORK" && bash "$SCRIPT" "$KGATE2_RUN_ID" C_RO pass 2>&1 >/dev/null)"
RC_KGATE2_RO=$?
check "kinds-gate: read-only criterion (empty derivation) pass with no --kinds accepted" \
  "$RC_KGATE2_RO" "0"
check "kinds-gate: read-only pass with no --kinds still gets the un-gated note" \
  "$(grep -qi 'un-gated\|ungated' <<< "$KGATE2_RO_ERR" && echo yes)" "yes"

(cd "$WORK" && bash "$RECORD_SCRIPT" "$KGATE2_RUN_ID" C_RO bake --read-back '{"x":1}' --multiplicity N >/dev/null)
RC_KGATE2_RO_EXTRA="$(cd "$WORK" && bash "$SCRIPT" "$KGATE2_RUN_ID" C_RO pass --kinds bake >/dev/null 2>&1; echo $?)"
check "kinds-gate: read-only criterion pass --kinds bake (extra, not required) still accepted" \
  "$RC_KGATE2_RO_EXTRA" "0"

# --- Case 63: kinds-gate re-derivation exercised under the jq-masked
# python3 fallback (required-kinds.sh's OWN dual-engine discipline, shelled
# out from checkpoint.sh under a restricted PATH). The "accepted" sub-case
# deliberately uses a `probe`-only criterion (not human-action) so it never
# reaches check-action-trace.js's `node` dependency, which the restricted
# fakebin below does not provide (matching the existing fakebin cases'
# convention of never exercising the human-action/node path under a
# restricted PATH) -----------------------------------------------------
if command -v jq >/dev/null 2>&1 && command -v python3 >/dev/null 2>&1; then
  BASH_BIN="${BASH_BIN:-$(command -v bash)}"
  FAKEBIN="${FAKEBIN:-$WORK/fakebin}"
  mkdir -p "$FAKEBIN"
  for tool in date mkdir cat python3; do
    TOOL_PATH="$(command -v "$tool")"
    ln -sf "$TOOL_PATH" "$FAKEBIN/$tool"
  done

  PYKGATE_RUN_ID="test-run-py-kinds-gate"
  PYKGATE_DIR="$WORK/.qa/runs/${PYKGATE_RUN_ID}"
  mkdir -p "$PYKGATE_DIR"
  cat > "$PYKGATE_DIR/checklist.json" <<'EOF'
[
  {"id":"C_MUT","surface":"/founders","kind":"happy-path","tags":[],"action":"Create a founder","requiredKinds":["bake"],"assertedState":null,"humanAction":true},
  {"id":"C_PROBE","surface":"/founders","kind":"cross-tenant","tags":["cross-tenant","probe-needed"],"action":"Confirm no leak","requiredKinds":[],"assertedState":null,"humanAction":false}
]
EOF

  PYKGATE_REJ_ERR="$(cd "$WORK" && PATH="$FAKEBIN" "$BASH_BIN" "$SCRIPT" "$PYKGATE_RUN_ID" C_MUT pass --kinds bake 2>&1 >/dev/null)"
  RC_PYKGATE_REJ=$?
  check "py-fallback kinds-gate: drop human-action rejected" \
    "$([[ "$RC_PYKGATE_REJ" -ne 0 ]] && echo yes)" "yes"
  check "py-fallback kinds-gate: reject names human-action" \
    "$(grep -qF 'human-action' <<< "$PYKGATE_REJ_ERR" && echo yes)" "yes"
  check "py-fallback kinds-gate: reject writes no checkpoint file" \
    "$([[ ! -f "$PYKGATE_DIR/checkpoint.json" ]] && echo yes)" "yes"

  (cd "$WORK" && PATH="$FAKEBIN" "$BASH_BIN" "$RECORD_SCRIPT" "$PYKGATE_RUN_ID" C_PROBE probe --status 403 --shape '{}' --ok true >/dev/null 2>&1)
  RC_PYKGATE_OK="$(cd "$WORK" && PATH="$FAKEBIN" "$BASH_BIN" "$SCRIPT" "$PYKGATE_RUN_ID" C_PROBE pass --kinds probe >/dev/null 2>&1; echo $?)"
  check "py-fallback kinds-gate: probe-only criterion --kinds probe (superset) accepted" \
    "$RC_PYKGATE_OK" "0"
  check "py-fallback kinds-gate: accepted record written" \
    "$([[ -f "$PYKGATE_DIR/checkpoint.json" ]] && echo yes)" "yes"

  echo "note - kinds-gate jq-fallback sub-case: RAN (jq masked from PATH via a restricted fakebin)"
else
  echo "SKIP - kinds-gate jq-fallback sub-case: jq or python3 not present on this host"
fi

# --- C1: human-action gating without node -> clear guard message, not raw not-found ---
# Build a PATH that has jq/python3/coreutils but NOT node, present a well-formed
# action-trace.json (so the gate reaches the node value-check), and assert the
# reject names node explicitly and exits non-zero (never a bare "command not found").
NODE_RUN_ID="test-run-no-node"
NODE_EVID="$WORK/.qa/runs/${NODE_RUN_ID}/evidence/HA1"
mkdir -p "$NODE_EVID"
printf '%s' '{"steps":[{"tool":"browser_click","target":"#go","phase":"act"}],"fingerprints":{"before":0,"after":1}}' > "$NODE_EVID/action-trace.json"
NNBIN="$WORK/nonodebin"; mkdir -p "$NNBIN"
for tool in bash date mkdir cat mv rm dirname mktemp grep sort jq python3; do
  tp="$(command -v "$tool" 2>/dev/null)"; [ -n "$tp" ] && ln -sf "$tp" "$NNBIN/$tool"
done
NODE_ERR="$(cd "$WORK" && PATH="$NNBIN" "$(command -v bash)" "$SCRIPT" "$NODE_RUN_ID" HA1 pass --kinds human-action 2>&1 >/dev/null)"
NODE_RC=$?
check "no-node: human-action pass exits non-zero" "$([ "$NODE_RC" -ne 0 ] && echo yes)" "yes"
check "no-node: error names node"        "$(printf '%s' "$NODE_ERR" | grep -ic 'node')" "1"
check "no-node: not a raw command-not-found" "$(printf '%s' "$NODE_ERR" | grep -c 'command not found')" "0"

# --- C4: fail/error without --bug-ref -> stderr NOTE (record still writes) ---
BR_RUN_ID="test-run-bugref"
BR_ERR="$(cd "$WORK" && bash "$SCRIPT" "$BR_RUN_ID" F1 fail 2>&1 >/dev/null)"; BR_RC=$?
check "C4: fail without bug-ref still records (exit 0)" "$BR_RC" "0"
check "C4: fail without bug-ref emits NOTE" "$(printf '%s' "$BR_ERR" | grep -ic 'bug-ref')" "1"
check "C4: the record was written" \
  "$([[ -f "$WORK/.qa/runs/${BR_RUN_ID}/checkpoint.json" ]] && echo yes)" "yes"
# with --bug-ref -> no such note
BR2_ERR="$(cd "$WORK" && bash "$SCRIPT" "$BR_RUN_ID" F2 fail --bug-ref BUG-9 2>&1 >/dev/null)"
check "C4: fail WITH bug-ref emits no note" "$(printf '%s' "$BR2_ERR" | grep -ic 'bug-ref')" "0"

# --- C5a: --resume on a checkpoint.json with no .criteria -> clean exit 1, no crash ---
RES_RUN_ID="test-run-nocriteria"
mkdir -p "$WORK/.qa/runs/${RES_RUN_ID}"
printf '%s' '{}' > "$WORK/.qa/runs/${RES_RUN_ID}/checkpoint.json"
RES_OUT="$(cd "$WORK" && bash "$SCRIPT" --resume "$RES_RUN_ID" 2>&1)"; RES_RC=$?
check "C5a: resume on no-criteria exits 1" "$RES_RC" "1"
check "C5a: resume on no-criteria says 'no criteria'" "$(printf '%s' "$RES_OUT" | grep -ic 'no criteria')" "1"

# --- C5b: duplicate checklist id -> stderr note (pass still records) ---
DUP_RUN_ID="test-run-dupid"
mkdir -p "$WORK/.qa/runs/${DUP_RUN_ID}"
printf '%s' '[{"id":"DUP"},{"id":"DUP"}]' > "$WORK/.qa/runs/${DUP_RUN_ID}/checklist.json"
DUP_ERR="$(cd "$WORK" && bash "$SCRIPT" "$DUP_RUN_ID" DUP pass 2>&1 >/dev/null)"
check "C5b: duplicate checklist id emits a note" "$(printf '%s' "$DUP_ERR" | grep -ic 'duplicate\|rows with id')" "1"
check "C5b: pass still recorded" \
  "$([[ -f "$WORK/.qa/runs/${DUP_RUN_ID}/checkpoint.json" ]] && echo yes)" "yes"


# ===========================================================================
# Task 7 (Lane I) — the `capture_probed` once-guard.
#
# checkpoint.sh emits exactly ONE `capture_probed` event per run, recording
# WHICH capture channel this run's evidence can come from:
#   toolstream  — a toolstream line for this run already exists
#   driver-log  — scripts/session-preflight.sh could resolve a session log
#   none        — neither. An honest degrade, NOT an error: it is the input
#                 to the run-level UNVERIFIED status.
# The guard lives in cmd_upsert beside the journal-emptiness `run_started`
# guard — deliberately NOT in the agent's Phase 0 pre-flight, because
# commands/qa-resume.md dispatches a resumed run into its recorded phase,
# "not from Pre-flight", so a Phase-0 assertion is silently skipped on every
# resumed run.
#
# Each case runs in its OWN cwd (checkpoint.sh's QA_BASE is relative to the
# cwd, and the .playwright-mcp/ discovery probe is too), so one case's
# channel fixtures can never leak into another's.
# ===========================================================================

# cp_count <cwd> <run-id> -> how many capture_probed events that journal holds
cp_count() {
  local j="$1/.qa/runs/$2/journal.ndjson"
  [[ -f "$j" ]] || { echo "NOJOURNAL"; return 0; }
  jq -R -s '[ split("\n")[] | select(length > 0) | (try fromjson catch null)
              | select(type == "object") | select(.event == "capture_probed") ] | length' \
    < "$j" 2>/dev/null
}

# cp_field <cwd> <run-id> <jq-field> -> that field of the FIRST capture_probed
cp_field() {
  local j="$1/.qa/runs/$2/journal.ndjson"
  [[ -f "$j" ]] || { echo "NOJOURNAL"; return 0; }
  jq -r -R -s --arg f "$3" '[ split("\n")[] | select(length > 0) | (try fromjson catch null)
              | select(type == "object") | select(.event == "capture_probed") ]
              | if length == 0 then "NOEVENT" else (.[0][$f] // "NOFIELD") end' \
    < "$j" 2>/dev/null
}

# cp_keys <cwd> <run-id> -> sorted key list of the FIRST capture_probed event
cp_keys() {
  local j="$1/.qa/runs/$2/journal.ndjson"
  [[ -f "$j" ]] || { echo "NOJOURNAL"; return 0; }
  jq -r -R -s '[ split("\n")[] | select(length > 0) | (try fromjson catch null)
              | select(type == "object") | select(.event == "capture_probed") ]
              | if length == 0 then "NOEVENT" else (.[0] | keys | join(",")) end' \
    < "$j" 2>/dev/null
}

# --- CP1: fresh run, no capture channel at all -> ONE event, channel none ---
CP1_DIR="$WORK/cp-none"; mkdir -p "$CP1_DIR"
( cd "$CP1_DIR" || exit 1; unset QA_SESSION_LOG QA_NETWORK_LOG; bash "$SCRIPT" cp1 C1 pass >/dev/null 2>&1 )
CP1_RC=$?
check "CP1: channel none is NOT an error (exit 0)" "$CP1_RC" "0"
check "CP1: exactly one capture_probed on a fresh run" "$(cp_count "$CP1_DIR" cp1)" "1"
check "CP1: channel is none when neither channel exists" "$(cp_field "$CP1_DIR" cp1 channel)" "none"
check "CP1: event name is capture_probed" "$(cp_field "$CP1_DIR" cp1 event)" "capture_probed"
check "CP1: event carries exactly {channel,event} + journal seq/t" \
  "$(cp_keys "$CP1_DIR" cp1)" "channel,event,seq,t"
# the canary must not displace run_started as the run's first event, and the
# ordinary upsert record must be untouched by it
check "CP1: run_started is still seq 1" \
  "$(jq -r -R -s '[ split("\n")[] | select(length>0) | fromjson ] | .[0] | "\(.event):\(.seq)"' \
     < "$CP1_DIR/.qa/runs/cp1/journal.ndjson" 2>/dev/null)" "run_started:1"
check "CP1: criterion record still written" \
  "$(get "$CP1_DIR/.qa/runs/cp1/checkpoint.json" '.criteria[0].criterion_id')" "C1"
check "CP1: criterion verdict still pass" \
  "$(get "$CP1_DIR/.qa/runs/cp1/checkpoint.json" '.criteria[0].verdict')" "pass"

# --- CP2: never re-emitted by later upserts in the same run ----------------
( cd "$CP1_DIR" || exit 1; unset QA_SESSION_LOG QA_NETWORK_LOG; bash "$SCRIPT" cp1 C1 fail >/dev/null 2>&1 )
( cd "$CP1_DIR" || exit 1; unset QA_SESSION_LOG QA_NETWORK_LOG; bash "$SCRIPT" cp1 C2 blocked >/dev/null 2>&1 )
check "CP2: still exactly one capture_probed after 3 upserts" "$(cp_count "$CP1_DIR" cp1)" "1"
check "CP2: the later upserts still recorded (2 criteria)" \
  "$(get "$CP1_DIR/.qa/runs/cp1/checkpoint.json" '.criteria | length')" "2"

# --- CP3: RESUME — a resumed session appends to a NON-EMPTY journal that
# already carries the canary; it must NOT re-fire. This is the central claim
# of the task, so it is asserted against a journal that has been appended to
# out-of-band (exactly what a resumed run's journal looks like).
printf '%s\n' '{"event":"phase_exited","phase":"verify","seq":98,"t":"2026-09-23T00:00:00Z"}' \
  >> "$CP1_DIR/.qa/runs/cp1/journal.ndjson"
( cd "$CP1_DIR" || exit 1; unset QA_SESSION_LOG QA_NETWORK_LOG; bash "$SCRIPT" cp1 C3 pass >/dev/null 2>&1 )
CP3_RC=$?
check "CP3: resumed upsert exits 0" "$CP3_RC" "0"
check "CP3: resume does NOT re-emit capture_probed (still exactly one)" \
  "$(cp_count "$CP1_DIR" cp1)" "1"
check "CP3: the resumed verdict was still recorded" \
  "$(get "$CP1_DIR/.qa/runs/cp1/checkpoint.json" '[.criteria[] | select(.criterion_id=="C3")] | length')" "1"

# --- CP4: the journal was created by journal-emit.sh (freeze/started) BEFORE
# the first checkpoint.sh upsert — the real orchestrator order (the plan is
# frozen at the Generate→Verify boundary, before any verdict). The canary
# must still fire exactly once: a bare journal-emptiness test would be dead
# code in every real run.
CP4_DIR="$WORK/cp-emit-first"; mkdir -p "$CP4_DIR/.qa/runs/cp4"
printf '%s\n' '{"event":"run_started","runId":"cp4","seq":1,"t":"2026-09-23T00:00:00Z"}' \
  > "$CP4_DIR/.qa/runs/cp4/journal.ndjson"
printf '%s\n' '{"event":"criterion_started","scenarioId":"__shared__","criterionId":"C1","personaId":"","seq":2,"t":"2026-09-23T00:00:00Z"}' \
  >> "$CP4_DIR/.qa/runs/cp4/journal.ndjson"
( cd "$CP4_DIR" || exit 1; unset QA_SESSION_LOG QA_NETWORK_LOG; bash "$SCRIPT" cp4 C1 pass >/dev/null 2>&1 )
CP4_RC=$?
check "CP4: upsert onto a journal-emit-created journal exits 0" "$CP4_RC" "0"
check "CP4: canary fires once even though the journal was already non-empty" \
  "$(cp_count "$CP4_DIR" cp4)" "1"
( cd "$CP4_DIR" || exit 1; unset QA_SESSION_LOG QA_NETWORK_LOG; bash "$SCRIPT" cp4 C2 pass >/dev/null 2>&1 )
check "CP4: and still exactly one after a second upsert" "$(cp_count "$CP4_DIR" cp4)" "1"

# --- CP5: channel toolstream when a toolstream line for this run exists ----
CP5_DIR="$WORK/cp-toolstream"; mkdir -p "$CP5_DIR/.qa/runs/cp5"
printf '%s\n' '{"seq":1,"tool":"browser_navigate","args":{}}' > "$CP5_DIR/.qa/runs/cp5/toolstream.jsonl"
( cd "$CP5_DIR" || exit 1; unset QA_SESSION_LOG QA_NETWORK_LOG; bash "$SCRIPT" cp5 C1 pass >/dev/null 2>&1 )
check "CP5: exactly one capture_probed" "$(cp_count "$CP5_DIR" cp5)" "1"
check "CP5: channel is toolstream when a toolstream line exists" \
  "$(cp_field "$CP5_DIR" cp5 channel)" "toolstream"

# A "real" --save-session fixture: session-to-toolstream.js converts this to
# ONE browser_click event (same fixture idiom as tests/session-preflight and
# tests/session-to-toolstream). A `# session` stub converts to ZERO.
# write_real_session_log <path>
write_real_session_log() {
  cat > "$1" <<'SESSIONEOF'
# Session log

### Tool call: browser_click
- Params: {"element":"Add founder button","ref":"e12"}
- Result
```json
{"code":"await page.locator('#add').click();"}
```
SESSIONEOF
}

# --- CP6: FIX ROUND 1 — a QA_SESSION_LOG .md that converts to ZERO events is
# NOT capture. File presence is not capture: session-preflight.sh derives 0
# events from it, qa-verify.sh resolves no driver log from it, so the canary
# must not claim one either. (Wave-2 Critical: the canary said driver-log,
# report-to-junit accepted it as independent capture, and a run with no
# capture at all presented as fully verified.)
CP6_DIR="$WORK/cp-sesslog-stub"; mkdir -p "$CP6_DIR"
printf '%s\n' '# session' > "$CP6_DIR/session.md"
( cd "$CP6_DIR" || exit 1; unset QA_NETWORK_LOG; QA_SESSION_LOG="session.md" bash "$SCRIPT" cp6 C1 pass >/dev/null 2>&1 )
CP6_RC=$?
check "CP6: a zero-event QA_SESSION_LOG is not an error (exit 0)" "$CP6_RC" "0"
check "CP6: exactly one capture_probed" "$(cp_count "$CP6_DIR" cp6)" "1"
check "CP6: a QA_SESSION_LOG .md that converts to 0 events is channel none" \
  "$(cp_field "$CP6_DIR" cp6 channel)" "none"

# --- CP7: FIX ROUND 1 — THE REVIEWER'S REPRODUCTION, INVERTED. A stub
# .playwright-mcp/session.md, no toolstream, no HAR: the exact run that used
# to present as "independently verified" end-to-end. It must be `none`.
CP7_DIR="$WORK/cp-pwmcp-stub"; mkdir -p "$CP7_DIR/.playwright-mcp"
printf '%s\n' '# session' > "$CP7_DIR/.playwright-mcp/session-2026.md"
( cd "$CP7_DIR" || exit 1; unset QA_SESSION_LOG QA_NETWORK_LOG; bash "$SCRIPT" cp7 C1 pass >/dev/null 2>&1 )
CP7_RC=$?
check "CP7: stub .md + no toolstream + no HAR is not an error (exit 0)" "$CP7_RC" "0"
check "CP7: exactly one capture_probed" "$(cp_count "$CP7_DIR" cp7)" "1"
check "CP7: mere presence of a .playwright-mcp/*.md is NOT driver-log" \
  "$(cp_field "$CP7_DIR" cp7 channel)" "none"

# --- CP7b: the current Playwright server writes session-<time>/session.md
CP7B_DIR="$WORK/cp-pwmcp-nested"; mkdir -p "$CP7B_DIR/.playwright-mcp/session-17" "$CP7B_DIR/.qa/runs/cp7b"
echo '{}' > "$CP7B_DIR/.qa/runs/cp7b/run-manifest.json"
write_real_session_log "$CP7B_DIR/.playwright-mcp/session-17/session.md"
( cd "$CP7B_DIR" || exit 1; unset QA_SESSION_LOG QA_NETWORK_LOG; bash "$SCRIPT" cp7b C1 pass >/dev/null 2>&1 )
check "CP7b: a session log in its own folder is a driver log" "$(cp_field "$CP7B_DIR" cp7b channel)" "driver-log"
mkdir "$CP7B_DIR/.playwright-mcp/session-18"; echo '# session' > "$CP7B_DIR/.playwright-mcp/session-18/session.md"; touch -t 203001010000 "$CP7B_DIR/.playwright-mcp/session-18/session.md"
rm -rf "$CP7B_DIR/.qa"; mkdir -p "$CP7B_DIR/.qa/runs/cp7c"; echo '{}' > "$CP7B_DIR/.qa/runs/cp7c/run-manifest.json"; touch "$CP7B_DIR/.playwright-mcp/session-17/session.md"   # another run beside the same log would make its owner unknown
( cd "$CP7B_DIR" || exit 1; unset QA_SESSION_LOG QA_NETWORK_LOG; bash "$SCRIPT" cp7c C1 pass >/dev/null 2>&1; rm -f .qa/runs/cp7c/toolstream.jsonl; bash "${SCRIPT%/skills/*}/scripts/session-preflight.sh" cp7c > sp.out 2>&1 )
check "CP7c: a newer log without calls does not hide the good one" "$(cp_field "$CP7B_DIR" cp7c channel)" "driver-log"
check "CP7c: and session-preflight reads the same log" "$(grep -c "session-17/session.md" "$CP7B_DIR/sp.out")" "1"

# --- CP7e: one Playwright server, two runs, one log. Each run gets its own calls only.
CP7E_DIR="$WORK/cp-pwmcp-shared"; E_LOG="$CP7E_DIR/.playwright-mcp/session-1/session.md"; mkdir -p "${E_LOG%/*}"
EMIT="${SCRIPT%/*}/journal-emit.sh"; SPF="${SCRIPT%/skills/*}/scripts/session-preflight.sh"
e_call() { printf '\n### Tool call: browser_click\n- Result\n```json\n{\n  "code": "await page.locator(\x27#%s\x27).click();"\n}\n```\n' "$1" >> "$E_LOG"; }
e_codes() { python3 -c 'import json,sys; print(",".join(json.loads(l)["args"]["code"].split("#")[1].split("\x27")[0] for l in open(sys.argv[1])))' "$CP7E_DIR/.qa/runs/$1/toolstream.jsonl" 2>/dev/null; }
( cd "$CP7E_DIR" || exit 1; unset QA_SESSION_LOG QA_NETWORK_LOG; e_call before; bash "$EMIT" phase e1 verify >/dev/null; e_call one
  sleep 0.05; bash "$EMIT" phase e2 verify >/dev/null; bash "$SCRIPT" e2 C1 pass >/dev/null 2>&1; e_call two
  bash "$EMIT" phase e3 verify >/dev/null; e_call three; for R in e1 e2 e3; do bash "$SPF" $R >/dev/null 2>&1; done
  bash "$SCRIPT" late C1 pass >/dev/null 2>&1 )
check "CP7e: the first run gets its own call" "$(e_codes e1)" "one"
check "CP7e: the second gets its own" "$(e_codes e2)" "two"
check "CP7e: the third gets its own" "$(e_codes e3)" "three"
check "CP7e: before its own first call a run has no capture" "$(cp_field "$CP7E_DIR" e2 channel)" "none"
check "CP7e: a run with no journal from its start is not given a shared log" "$(cp_field "$CP7E_DIR" late channel)" "none"

# --- CP7f: runs that are paused and resumed in turn (without a resume: tests/run-owner), and one whose journal is opened late, on the same log
CP7F_DIR="$WORK/cp-pwmcp-mixed"; E_LOG="$CP7F_DIR/.playwright-mcp/session-1/session.md"; mkdir -p "${E_LOG%/*}"; E_DIR="$CP7E_DIR"; CP7E_DIR="$CP7F_DIR"
( cd "$CP7F_DIR" || exit 1; unset QA_SESSION_LOG QA_NETWORK_LOG; bash "$EMIT" phase f1 verify >/dev/null; e_call a1
  bash "$EMIT" phase f2 verify >/dev/null; bash "${SCRIPT%/*}/qa-resume.sh" f1 >/dev/null 2>&1; e_call a2; bash "$EMIT" phase f1 report >/dev/null
  bash "${SCRIPT%/*}/qa-resume.sh" f2 >/dev/null 2>&1; bash "$SCRIPT" f2 C1 pass >/dev/null 2>&1; e_call b1; bash "${SCRIPT%/*}/qa-resume.sh" f1 >/dev/null 2>&1; e_call a3
  mkdir -p .qa/runs/f3; e_call c1; bash "$SCRIPT" f3 C1 pass >/dev/null 2>&1; e_call c2
  for R in f1 f2 f3; do bash "$SPF" $R >/dev/null 2>&1; done )
check "CP7f: a resumed run gets every stretch of its own, and none that another run shared" "$(e_codes f1)" "a1,a2"
check "CP7f: the run between has only its own" "$(e_codes f2)" "b1"
check "CP7f: with no call of its own yet it had no capture" "$(cp_field "$CP7F_DIR" f2 channel)" "none"
check "CP7f: the late one has what came after its journal" "$(e_codes f3)" "c2"
( cd "$CP7F_DIR" || exit 1; cp "$E_LOG" old.md; sleep 0.05; bash "$EMIT" phase f4 verify >/dev/null; QA_SESSION_LOG=old.md bash "$SPF" f4 >/dev/null 2>&1 )
check "CP7f: a named log from before the run is not its own" "$(e_codes f4)" ""
( cd "$CP7F_DIR" || exit 1; unset QA_SESSION_LOG; bash "$EMIT" phase f5 verify >/dev/null; e_call try1; mv .qa/runs/f5 old-f5; bash "$EMIT" phase f5 verify >/dev/null; e_call try2; bash "$SPF" f5 >/dev/null 2>&1 )
check "CP7f: a run started again under the same id does not get the first try's calls" "$(e_codes f5)" "try2"
CP7E_DIR="$E_DIR"

# --- CP7d: a log from before the run belongs to another run and is no capture of this one
CP7D_DIR="$WORK/cp-pwmcp-old"; mkdir -p "$CP7D_DIR/.playwright-mcp/session-1" "$CP7D_DIR/.qa/runs/cp7d"
write_real_session_log "$CP7D_DIR/.playwright-mcp/session-1/session.md"; cp "$CP7D_DIR/.playwright-mcp/session-1/session.md" "$CP7D_DIR/.playwright-mcp/flat.md"
touch -t 202001010000 "$CP7D_DIR/.playwright-mcp/session-1/session.md" "$CP7D_DIR/.playwright-mcp/flat.md"; echo '{}' > "$CP7D_DIR/.qa/runs/cp7d/run-manifest.json"
( cd "$CP7D_DIR" || exit 1; unset QA_SESSION_LOG QA_NETWORK_LOG; bash "$SCRIPT" cp7d C1 pass >/dev/null 2>&1; bash "${SCRIPT%/skills/*}/scripts/session-preflight.sh" cp7d >/dev/null 2>&1 )
check "CP7d: an old session log is not this run's capture" "$(cp_field "$CP7D_DIR" cp7d channel)" "none"
check "CP7d: and no toolstream is made from it" "$([[ -s "$CP7D_DIR/.qa/runs/cp7d/toolstream.jsonl" ]] && echo made)" ""

# --- CP8: toolstream WINS over a resolvable driver log (a live-hook
# toolstream is the channel session-preflight.sh itself refuses to overwrite)
CP8_DIR="$WORK/cp-both"; mkdir -p "$CP8_DIR/.qa/runs/cp8" "$CP8_DIR/.playwright-mcp"
printf '%s\n' '{"seq":1,"tool":"browser_click","args":{}}' > "$CP8_DIR/.qa/runs/cp8/toolstream.jsonl"
printf '%s' '{"log":{"entries":[]}}' > "$CP8_DIR/.playwright-mcp/net.har"
( cd "$CP8_DIR" || exit 1; unset QA_SESSION_LOG QA_NETWORK_LOG; bash "$SCRIPT" cp8 C1 pass >/dev/null 2>&1 )
check "CP8: channel is toolstream when BOTH channels are present" \
  "$(cp_field "$CP8_DIR" cp8 channel)" "toolstream"

# --- CP9: QA_SESSION_LOG set but pointing at nothing -> no fallback to the
# .playwright-mcp discovery, even when a CONVERTIBLE log sits there. Mirrors
# session-preflight.sh's resolve_session_log ("an explicit setting never
# falls back"), and stays exit 0.
CP9_DIR="$WORK/cp-badsess"; mkdir -p "$CP9_DIR/.playwright-mcp"
write_real_session_log "$CP9_DIR/.playwright-mcp/session.md"
( cd "$CP9_DIR" || exit 1; unset QA_NETWORK_LOG; QA_SESSION_LOG="no-such-session.md" bash "$SCRIPT" cp9 C1 pass >/dev/null 2>&1 )
CP9_RC=$?
check "CP9: a missing QA_SESSION_LOG target is not an error (exit 0)" "$CP9_RC" "0"
check "CP9: channel is none (explicit QA_SESSION_LOG never falls back)" \
  "$(cp_field "$CP9_DIR" cp9 channel)" "none"

# --- CP10: an EMPTY toolstream.jsonl holds no toolstream LINE -> not the
# toolstream channel ---------------------------------------------------------
CP10_DIR="$WORK/cp-empty-ts"; mkdir -p "$CP10_DIR/.qa/runs/cp10"
: > "$CP10_DIR/.qa/runs/cp10/toolstream.jsonl"
( cd "$CP10_DIR" || exit 1; unset QA_SESSION_LOG QA_NETWORK_LOG; bash "$SCRIPT" cp10 C1 pass >/dev/null 2>&1 )
check "CP10: an empty toolstream.jsonl is not the toolstream channel" \
  "$(cp_field "$CP10_DIR" cp10 channel)" "none"

# --- CP11: the python3 branch of the canary (jq masked from PATH) ----------
# Uses a COMPLETE jq-less fakebin (every external tool checkpoint.sh's
# journal.sh/fold.sh subprocesses need, minus jq), so has_jq() genuinely
# fails and the python3 builder + python3 journal scan really run.
if command -v jq >/dev/null 2>&1 && command -v python3 >/dev/null 2>&1; then
  NOJQBIN="$WORK/nojqbin"; mkdir -p "$NOJQBIN"
  for tool in bash date mkdir cat mv rm dirname mktemp grep sort python3 node; do
    tp="$(command -v "$tool" 2>/dev/null)"; [ -n "$tp" ] && ln -sf "$tp" "$NOJQBIN/$tool"
  done
  CP11_DIR="$WORK/cp-pyengine"; mkdir -p "$CP11_DIR"
  ( cd "$CP11_DIR" || exit 1; unset QA_SESSION_LOG QA_NETWORK_LOG
    PATH="$NOJQBIN" "$(command -v bash)" "$SCRIPT" cp11 C1 pass >/dev/null 2>&1 )
  CP11_RC=$?
  check "CP11: py-engine upsert exits 0" "$CP11_RC" "0"
  check "CP11: py-engine emits exactly one capture_probed" "$(cp_count "$CP11_DIR" cp11)" "1"
  check "CP11: py-engine channel none" "$(cp_field "$CP11_DIR" cp11 channel)" "none"
  ( cd "$CP11_DIR" || exit 1; unset QA_SESSION_LOG QA_NETWORK_LOG
    PATH="$NOJQBIN" "$(command -v bash)" "$SCRIPT" cp11 C2 pass >/dev/null 2>&1 )
  check "CP11: py-engine does NOT re-emit on the second upsert" "$(cp_count "$CP11_DIR" cp11)" "1"

  # FIX ROUND 1 — the Critical on BOTH engines: a stub .md is `none`, a real
  # (convertible) one is `driver-log`, a .har is `driver-log`.
  CP11B_DIR="$WORK/cp-pyengine-stub"; mkdir -p "$CP11B_DIR/.playwright-mcp"
  printf '%s\n' '# session' > "$CP11B_DIR/.playwright-mcp/session.md"
  ( cd "$CP11B_DIR" || exit 1; unset QA_SESSION_LOG QA_NETWORK_LOG
    PATH="$NOJQBIN" "$(command -v bash)" "$SCRIPT" cp11b C1 pass >/dev/null 2>&1 )
  check "CP11: py-engine — stub .md, no toolstream, no HAR -> none" \
    "$(cp_field "$CP11B_DIR" cp11b channel)" "none"

  if command -v node >/dev/null 2>&1; then
  CP11C_DIR="$WORK/cp-pyengine-real"; mkdir -p "$CP11C_DIR/.playwright-mcp"
  write_real_session_log "$CP11C_DIR/.playwright-mcp/session.md"
  ( cd "$CP11C_DIR" || exit 1; unset QA_SESSION_LOG QA_NETWORK_LOG
    PATH="$NOJQBIN" "$(command -v bash)" "$SCRIPT" cp11c C1 pass >/dev/null 2>&1 )
  check "CP11: py-engine — a .md converting to >=1 event -> driver-log" \
    "$(cp_field "$CP11C_DIR" cp11c channel)" "driver-log"
  else
    echo "SKIP - CP11 py-engine conversion assertion: node not present on this host (1 assertion skipped)"
  fi

  CP11D_DIR="$WORK/cp-pyengine-har"; mkdir -p "$CP11D_DIR/.playwright-mcp"
  printf '%s' '{"log":{"entries":[]}}' > "$CP11D_DIR/.playwright-mcp/net.har"
  ( cd "$CP11D_DIR" || exit 1; unset QA_SESSION_LOG QA_NETWORK_LOG
    PATH="$NOJQBIN" "$(command -v bash)" "$SCRIPT" cp11d C1 pass >/dev/null 2>&1 )
  check "CP11: py-engine — a .har -> driver-log" \
    "$(cp_field "$CP11D_DIR" cp11d channel)" "driver-log"
  echo "note - capture_probed python3-engine sub-case: RAN (jq masked from PATH via a jq-less fakebin)"
else
  echo "SKIP - capture_probed python3-engine sub-case: jq or python3 not present on this host (7 assertions skipped)"
fi

# ===========================================================================
# FIX ROUND 1 (Wave-2 integration Critical) — `driver-log` must mean the SAME
# thing the verifier can actually resolve.
#
# Three lanes disagreed: the canary claimed `driver-log` on the mere presence
# of a .playwright-mcp/*.md, report-to-junit.sh:223 accepted that as
# independent capture, but qa-verify.sh resolves a driver log ONLY from
# QA_NETWORK_LOG / .qa/runs/<run-id>/network-log.json / .playwright-mcp/*.har.
# A run with a stub session.md, no toolstream and no HAR therefore presented
# as "every recorded pass independently verified" with exit 0 — invariant I1b
# defeated, and the false claim started here.
#
# `driver-log` now requires ONE of:
#   - a driver log qa-verify.sh would resolve (its network_log_file order), OR
#   - a --save-session log that converts to >= 1 toolstream event.
# CP12..CP20 pin both directions so the fix cannot drift back and cannot
# become over-strict.
# ===========================================================================

# --- CP12: a .playwright-mcp/*.har -> driver-log (qa-verify's third rule) ---
CP12_DIR="$WORK/cp-har"; mkdir -p "$CP12_DIR/.playwright-mcp"
printf '%s' '{"log":{"entries":[{"request":{"method":"GET","url":"https://x.test/"},"response":{"status":200}}]}}' \
  > "$CP12_DIR/.playwright-mcp/net.har"
( cd "$CP12_DIR" || exit 1; unset QA_SESSION_LOG QA_NETWORK_LOG; bash "$SCRIPT" cp12 C1 pass >/dev/null 2>&1 )
check "CP12: exactly one capture_probed" "$(cp_count "$CP12_DIR" cp12)" "1"
check "CP12: a .playwright-mcp/*.har is driver-log" \
  "$(cp_field "$CP12_DIR" cp12 channel)" "driver-log"

# --- CP13: .qa/runs/<run-id>/network-log.json -> driver-log (second rule) ---
CP13_DIR="$WORK/cp-netlog"; mkdir -p "$CP13_DIR/.qa/runs/cp13"
printf '%s' '[{"method":"GET","url":"https://x.test/","status":200}]' \
  > "$CP13_DIR/.qa/runs/cp13/network-log.json"
( cd "$CP13_DIR" || exit 1; unset QA_SESSION_LOG QA_NETWORK_LOG; bash "$SCRIPT" cp13 C1 pass >/dev/null 2>&1 )
check "CP13: the run's own network-log.json is driver-log" \
  "$(cp_field "$CP13_DIR" cp13 channel)" "driver-log"

# --- CP14: QA_NETWORK_LOG naming an existing file -> driver-log (first rule)
CP14_DIR="$WORK/cp-qanetlog"; mkdir -p "$CP14_DIR"
printf '%s' '[]' > "$CP14_DIR/custom-net.json"
( cd "$CP14_DIR" || exit 1; unset QA_SESSION_LOG QA_NETWORK_LOG
  QA_NETWORK_LOG="custom-net.json" bash "$SCRIPT" cp14 C1 pass >/dev/null 2>&1 )
check "CP14: QA_NETWORK_LOG naming an existing file is driver-log" \
  "$(cp_field "$CP14_DIR" cp14 channel)" "driver-log"

# --- CP15: QA_NETWORK_LOG naming a MISSING file never falls back — not even
# to a .har sitting right there (qa-verify.sh's network_log_file: an explicit
# setting wins and never falls back). No session log either -> none.
CP15_DIR="$WORK/cp-badnetlog"; mkdir -p "$CP15_DIR/.playwright-mcp"
printf '%s' '{"log":{"entries":[]}}' > "$CP15_DIR/.playwright-mcp/net.har"
( cd "$CP15_DIR" || exit 1; unset QA_SESSION_LOG QA_NETWORK_LOG
  QA_NETWORK_LOG="no-such-net.json" bash "$SCRIPT" cp15 C1 pass >/dev/null 2>&1 )
CP15_RC=$?
check "CP15: a missing QA_NETWORK_LOG target is not an error (exit 0)" "$CP15_RC" "0"
check "CP15: QA_NETWORK_LOG never falls back to a .har -> none" \
  "$(cp_field "$CP15_DIR" cp15 channel)" "none"

# --- CP16/CP17: a .md that CONVERTS to >= 1 event -> driver-log. The
# conversion needs node, so these two cases (and CP11's py-engine twin) are
# guarded and VISIBLY skipped on a node-less host — never silently absent,
# and never a bare failure that reads as a regression. The NEGATIVE cases
# (CP6/CP7/CP21/CP22) carry no such guard: they must hold everywhere, and
# CP23/CP24 are the explicit node-absent coverage.
if command -v node >/dev/null 2>&1; then
CP16_DIR="$WORK/cp-md-real"; mkdir -p "$CP16_DIR/.playwright-mcp"
write_real_session_log "$CP16_DIR/.playwright-mcp/session.md"
( cd "$CP16_DIR" || exit 1; unset QA_SESSION_LOG QA_NETWORK_LOG; bash "$SCRIPT" cp16 C1 pass >/dev/null 2>&1 )
check "CP16: exactly one capture_probed" "$(cp_count "$CP16_DIR" cp16)" "1"
check "CP16: a session .md converting to >=1 event is driver-log" \
  "$(cp_field "$CP16_DIR" cp16 channel)" "driver-log"
# and the probe is READ-ONLY: counting the convertible events must never
# leave a derived toolstream behind (that is session-preflight.sh's job, and
# a toolstream written here would silently flip the channel on the next run).
check "CP16: the conversion probe wrote no toolstream.jsonl" \
  "$([[ -e "$CP16_DIR/.qa/runs/cp16/toolstream.jsonl" ]] && echo present || echo absent)" "absent"

# --- CP17: the same via an explicit QA_SESSION_LOG ------------------------
CP17_DIR="$WORK/cp-qasess-real"; mkdir -p "$CP17_DIR"
write_real_session_log "$CP17_DIR/session.md"
( cd "$CP17_DIR" || exit 1; unset QA_NETWORK_LOG; QA_SESSION_LOG="session.md" bash "$SCRIPT" cp17 C1 pass >/dev/null 2>&1 )
check "CP17: a QA_SESSION_LOG converting to >=1 event is driver-log" \
  "$(cp_field "$CP17_DIR" cp17 channel)" "driver-log"
  echo "note - capture_probed conversion sub-case (CP16/CP17): RAN (node present)"
else
  echo "SKIP - capture_probed conversion sub-case (CP16/CP17): node not present on this host (4 assertions skipped)"
fi

# --- CP18: a ZERO-BYTE .har still resolves -> driver-log. qa-verify.sh's
# network_log_file tests for EXISTENCE, not non-emptiness ("a resolved
# channel that happens to carry nothing is a different fact from no channel
# at all"), and the canary must assert the same thing the verifier resolves —
# not something stricter.
CP18_DIR="$WORK/cp-empty-har"; mkdir -p "$CP18_DIR/.playwright-mcp"
: > "$CP18_DIR/.playwright-mcp/empty.har"
( cd "$CP18_DIR" || exit 1; unset QA_SESSION_LOG QA_NETWORK_LOG; bash "$SCRIPT" cp18 C1 pass >/dev/null 2>&1 )
check "CP18: a zero-byte .har is still the resolved driver-log channel" \
  "$(cp_field "$CP18_DIR" cp18 channel)" "driver-log"

# --- CP19: a .har WINS over a stub .md (the driver log is resolvable even
# though the session log converts to nothing) -------------------------------
CP19_DIR="$WORK/cp-har-and-stub"; mkdir -p "$CP19_DIR/.playwright-mcp"
printf '%s' '{"log":{"entries":[]}}' > "$CP19_DIR/.playwright-mcp/net.har"
printf '%s\n' '# session' > "$CP19_DIR/.playwright-mcp/session.md"
( cd "$CP19_DIR" || exit 1; unset QA_SESSION_LOG QA_NETWORK_LOG; bash "$SCRIPT" cp19 C1 pass >/dev/null 2>&1 )
check "CP19: a resolvable .har beside a zero-event .md is driver-log" \
  "$(cp_field "$CP19_DIR" cp19 channel)" "driver-log"

# --- CP20: nothing anywhere -> none, and the once-guard still holds --------
CP20_DIR="$WORK/cp-nothing"; mkdir -p "$CP20_DIR"
( cd "$CP20_DIR" || exit 1; unset QA_SESSION_LOG QA_NETWORK_LOG; bash "$SCRIPT" cp20 C1 pass >/dev/null 2>&1 )
( cd "$CP20_DIR" || exit 1; unset QA_SESSION_LOG QA_NETWORK_LOG; bash "$SCRIPT" cp20 C2 pass >/dev/null 2>&1 )
check "CP20: no channel at all -> none" "$(cp_field "$CP20_DIR" cp20 channel)" "none"
check "CP20: still exactly one capture_probed" "$(cp_count "$CP20_DIR" cp20)" "1"

# ===========================================================================
# FIX ROUND 1 (claims audit) — THE OPERATOR ITSELF. The Critical reduces to
# one test operator: `-s` (a written line) for the toolstream, but `-f` (mere
# existence) for the session log. An EMPTY .playwright-mcp/session.md
# therefore satisfied the canary and reported `channel: driver-log`, the
# report did not mark UNVERIFIED, qa-verify returned early, and the build was
# green with tests="1" failures="0" — a run with no capture at all.
#
# Spec §3 I1a: "Capture is proven live, not merely configured … a written
# line is evidence". Spec §5.6: "the probe asserts that the capture path is
# actually PRODUCING lines". CP21-CP24 make those two sentences true.
# ===========================================================================

# --- CP21: the cheapest possible reproduction — a ZERO-BYTE session.md ------
CP21_DIR="$WORK/cp-empty-md"; mkdir -p "$CP21_DIR/.playwright-mcp"
: > "$CP21_DIR/.playwright-mcp/session.md"
( cd "$CP21_DIR" || exit 1; unset QA_SESSION_LOG QA_NETWORK_LOG; bash "$SCRIPT" cp21 C1 pass >/dev/null 2>&1 )
CP21_RC=$?
check "CP21: an empty session.md is not an error (exit 0)" "$CP21_RC" "0"
check "CP21: exactly one capture_probed" "$(cp_count "$CP21_DIR" cp21)" "1"
check "CP21: a ZERO-BYTE .playwright-mcp/session.md is channel none (-s, not -f)" \
  "$(cp_field "$CP21_DIR" cp21 channel)" "none"

# --- CP22: the same through an explicit, EMPTY QA_SESSION_LOG --------------
CP22_DIR="$WORK/cp-empty-qasess"; mkdir -p "$CP22_DIR"
: > "$CP22_DIR/session.md"
( cd "$CP22_DIR" || exit 1; unset QA_NETWORK_LOG; QA_SESSION_LOG="session.md" bash "$SCRIPT" cp22 C1 pass >/dev/null 2>&1 )
check "CP22: a ZERO-BYTE QA_SESSION_LOG is channel none (-s, not -f)" \
  "$(cp_field "$CP22_DIR" cp22 channel)" "none"

# --- CP23/CP24: NO NODE on the host — session-preflight.sh:131's "honest
# degrade" exit 0. A perfectly convertible session log cannot be converted,
# so no toolstream can ever be derived from it: that is `none`, not
# `driver-log`. This is the Critical's realistic trigger, not a synthetic one.
#
# Builds its OWN complete no-node fakebin rather than reusing the suite's
# $NNBIN: that one is deliberately minimal for the human-action gate case
# (which dies before any journal append) and lacks `wc`, which journal.sh:306
# needs on the jq path — an upsert under it cannot complete at all, so it
# could not tell us anything about the channel.
if command -v jq >/dev/null 2>&1 && command -v python3 >/dev/null 2>&1; then
  NONODEFULL="$WORK/nonodebin-full"; mkdir -p "$NONODEFULL"
  for tool in bash date mkdir cat mv rm dirname mktemp grep sort wc jq python3; do
    tp="$(command -v "$tool" 2>/dev/null)"; [ -n "$tp" ] && ln -sf "$tp" "$NONODEFULL/$tool"
  done
  check "CP23: fixture sanity — the no-node fakebin really has no node" \
    "$([[ -e "$NONODEFULL/node" ]] && echo present || echo absent)" "absent"

  CP23_DIR="$WORK/cp-nonode-md"; mkdir -p "$CP23_DIR/.playwright-mcp"
  write_real_session_log "$CP23_DIR/.playwright-mcp/session.md"
  ( cd "$CP23_DIR" || exit 1; unset QA_SESSION_LOG QA_NETWORK_LOG
    PATH="$NONODEFULL" "$(command -v bash)" "$SCRIPT" cp23 C1 pass >/dev/null 2>&1 )
  CP23_RC=$?
  check "CP23: no-node host — a convertible .md is not an error (exit 0)" "$CP23_RC" "0"
  check "CP23: no-node host — a convertible .md yields no toolstream -> none" \
    "$(cp_field "$CP23_DIR" cp23 channel)" "none"

  # ... but a .har needs no converter at all, so no-node must NOT suppress it
  # (the fix must not become over-strict).
  CP24_DIR="$WORK/cp-nonode-har"; mkdir -p "$CP24_DIR/.playwright-mcp"
  printf '%s' '{"log":{"entries":[]}}' > "$CP24_DIR/.playwright-mcp/net.har"
  ( cd "$CP24_DIR" || exit 1; unset QA_SESSION_LOG QA_NETWORK_LOG
    PATH="$NONODEFULL" "$(command -v bash)" "$SCRIPT" cp24 C1 pass >/dev/null 2>&1 )
  check "CP24: no-node host — a .har still resolves -> driver-log" \
    "$(cp_field "$CP24_DIR" cp24 channel)" "driver-log"
  echo "note - capture_probed no-node sub-case: RAN (node masked from PATH via a complete no-node fakebin)"
else
  echo "SKIP - capture_probed no-node sub-case: jq or python3 not present on this host (4 assertions skipped)"
fi

# ===========================================================================
# FIX ROUND 2 — the canary must not disturb ANYTHING the resume path reads.
#
# The round-1 integration review reported that `resume: ungated pass shows
# kinds -` (the jq variant) regressed from ok to FAIL, on the hypothesis that
# the canary event displaces the `kinds` an ungated pass projects. These
# assertions TEST that hypothesis instead of arguing it: they pin the
# projection with and without the canary line, and they pin the ungated-pass
# resume pair TOGETHER (kinds AND evidence, both engines), under names that
# cannot be confused with the `py-fallback` twin of a near-identical
# assertion — the confusion the reviewer themselves flagged.
# ===========================================================================

CP25_DIR="$WORK/cp-projection"; mkdir -p "$CP25_DIR"
( cd "$CP25_DIR" || exit 1; unset QA_SESSION_LOG QA_NETWORK_LOG
  bash "$SCRIPT" cp25 U1 pass >/dev/null 2>&1 )
CP25_J="$CP25_DIR/.qa/runs/cp25/journal.ndjson"
CP25_CKPT="$CP25_DIR/.qa/runs/cp25/checkpoint.json"
check "CP25: fixture sanity — the canary really is in this journal" \
  "$(cp_count "$CP25_DIR" cp25)" "1"

# (a) the canary is NOT projected into checkpoint.json in any form
check "CP25: capture_probed never reaches checkpoint.json" \
  "$(grep -c 'capture_probed' "$CP25_CKPT" 2>/dev/null)" "0"
check "CP25: an ungated pass still projects kinds == []" \
  "$(get "$CP25_CKPT" '.criteria[0].kinds | length')" "0"

# (b) re-fold the SAME journal with the capture_probed line removed: the
# projected criteria must be byte-identical, so the canary cannot be what
# empties (or fills) `kinds`.
CP25_FOLD="$HERE/../../skills/checkpointing-qa-memory/scripts/fold.sh"
mkdir -p "$CP25_DIR/.qa/runs/cp25nc"
grep -v '"event":"capture_probed"' "$CP25_J" > "$CP25_DIR/.qa/runs/cp25nc/journal.ndjson"
( cd "$CP25_DIR" || exit 1; bash "$CP25_FOLD" cp25nc >/dev/null 2>&1 )
check "CP25: criteria projection is identical with and without the canary" \
  "$(jq -S -c '.criteria' "$CP25_CKPT" 2>/dev/null)" \
  "$(jq -S -c '.criteria' "$CP25_DIR/.qa/runs/cp25nc/checkpoint.json" 2>/dev/null)"

# (c) the ungated-pass resume pair, asserted TOGETHER on the jq path
CP25_RESUME="$( cd "$CP25_DIR" && bash "$SCRIPT" --resume cp25 )"
check "CP25: jq resume of an ungated pass shows kinds '-' (canary present)" \
  "$(grep -qE 'kinds:[[:space:]]+-' <<< "$CP25_RESUME" && echo yes)" "yes"
check "CP25: jq resume of an ungated pass shows evidence ungated (canary present)" \
  "$(grep -qE 'evidence:[[:space:]]+ungated' <<< "$CP25_RESUME" && echo yes)" "yes"
check "CP25: jq --list of an ungated pass shows kinds '-' + evidence ungated" \
  "$( cd "$CP25_DIR" && bash "$SCRIPT" --list cp25 | awk -F'\t' '$1=="U1"{print $5","$6}')" "-,ungated"

# (d) the same pair on the python3 engine, written AND read entirely under a
# jq-less PATH, so the canary's python3 branch is the one under test
if [[ -n "${NOJQBIN:-}" && -d "${NOJQBIN:-/nonexistent}" ]]; then
  CP25P_DIR="$WORK/cp-projection-py"; mkdir -p "$CP25P_DIR"
  ( cd "$CP25P_DIR" || exit 1; unset QA_SESSION_LOG QA_NETWORK_LOG
    PATH="$NOJQBIN" "$(command -v bash)" "$SCRIPT" cp25p U1 pass >/dev/null 2>&1 )
  CP25P_RESUME="$( cd "$CP25P_DIR" && PATH="$NOJQBIN" "$(command -v bash)" "$SCRIPT" --resume cp25p 2>&1 )"
  check "CP25: py-engine resume of an ungated pass shows kinds '-' (canary present)" \
    "$(grep -qE 'kinds:[[:space:]]*-' <<< "$CP25P_RESUME" && echo yes)" "yes"
  check "CP25: py-engine resume of an ungated pass shows evidence ungated (canary present)" \
    "$(grep -qE 'evidence:[[:space:]]*ungated' <<< "$CP25P_RESUME" && echo yes)" "yes"
  check "CP25: py-engine — capture_probed never reaches checkpoint.json" \
    "$(grep -c 'capture_probed' "$CP25P_DIR/.qa/runs/cp25p/checkpoint.json" 2>/dev/null)" "0"
else
  echo "SKIP - CP25 python3-engine projection assertions: jq-less fakebin unavailable (3 assertions skipped)"
fi

echo "---"; echo "PASS=$PASS FAIL=$FAIL"
[[ "$FAIL" -eq 0 ]]
