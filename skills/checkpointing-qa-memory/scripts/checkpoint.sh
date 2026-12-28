#!/usr/bin/env bash
# checkpoint.sh — manage per-criterion checkpoint records for a qa-e2e-pilot Run.
#
# USAGE:
#   checkpoint.sh <run-id> <criterion-id> <verdict>
#       Upsert a checkpoint entry for one criterion.
#       verdict: pass | fail | blocked | deferred | error
#
#   checkpoint.sh --resume <run-id>
#       Print the last completed criterion + verdict for resume.
#       Exit 0 if at least one checkpoint exists; exit 1 if none (fresh run).
#
#   checkpoint.sh --list <run-id>
#       Print all checkpointed criteria and their verdicts (tsv: id verdict confidence).
#
# OPTIONS (upsert mode only):
#   --confidence <high|low>     Default: high
#   --phase <phase-label>       Default: verify
#   --last-action <text>        One-line description of the final action taken
#   --evidence-refs <a,b,c>     Comma-separated relative paths under .qa/runs/<run-id>/
#   --bug-ref <bug-id>          Bug log entry id if verdict is fail|error
#   --persona <id>              OPTIONAL. When role-sensitive criteria are run
#                               per persona (e.g. super-admin vs participant),
#                               the record's IDENTITY becomes the PAIR
#                               (criterion-id, persona) — a pass for C1 under
#                               persona A and any verdict for C1 under persona
#                               B are TWO SEPARATE records; upserting one never
#                               replaces the other. Omitting --persona keeps
#                               today's behavior exactly: identity is
#                               criterion-id alone (persona stored as "").
#                               --resume/--list surface the persona so a
#                               resumed run never reads one persona's pass as
#                               covering another persona's untested case.
#   --kinds <bake,computed,probe>
#                               CSV subset of evidence kinds this criterion is
#                               backed by. Stored on the record. On a `pass`
#                               verdict, EACH kind's canonical artifact under
#                               .qa/runs/<run-id>/evidence/<criterion-id>/ (or,
#                               when --persona is set, under
#                               evidence/<persona>/<criterion-id>/) is
#                               required to exist, be non-empty, parse as
#                               JSON, and contain that kind's required keys
#                               (see record-evidence.sh) — "a green toast is
#                               not a pass". Any miss REJECTS the upsert
#                               (non-zero exit, nothing written) before the
#                               record is touched. Non-`pass` verdicts skip
#                               this gate entirely. Omitting --kinds on a
#                               `pass` is back-compat for untagged criteria —
#                               no evidence is required, but a stderr note
#                               flags the pass as un-gated.
#
# TRUSTED-VERDICT GATES (0.12.0) — on a `pass` with a checklist.json row:
#   ORACLE GATE   a high-confidence pass needs fixture.expect.oracleSource
#                 human|spec when the row carries an oracleSource, or when the
#                 effective profile is `ship` and kind is
#                 computed-logic|business-rule. `--confidence low` is allowed.
#   STATE GATE    a pass on a mutating row (mutation-flag.sh) needs `bake` or
#                 `probe` in --kinds; --nonui-reason does not bypass it.
#   DATA POLICY GATE  with gates.dataPolicy "enforce", a mutating row's typed
#                 values (action-trace.json) must pass scripts/data-policy.sh
#                 check; input-validation rows skip date-window/email-domain.
#
# DEPENDENCIES: bash, coreutils (date, mkdir, mv, cat), and EITHER jq OR python3
#               for safe JSON updates (jq preferred; python3 used as fallback).
#               NODE is required ONLY when gating a `human-action` kind (the value-check
#               shells out to check-action-trace.js); no node is needed otherwise.
#
# NOTE: All paths are relative to the current working directory (project root).

set -euo pipefail

QA_BASE=".qa/runs"

# ---------------------------------------------------------------------------
# helpers
# ---------------------------------------------------------------------------

ts() { date -u +"%Y-%m-%dT%H:%M:%SZ"; }

die() { echo "ERROR: $*" >&2; exit 1; }

has_jq() { command -v jq >/dev/null 2>&1; }

has_py() { command -v python3 >/dev/null 2>&1; }

# ---------------------------------------------------------------------------
# Fix 28 — reject any run-id / criterion-id / persona value that could
# escape .qa/runs/<run-id>/ when interpolated into a path (e.g.
# --persona '../../../evil'). A persona/criterion/run id must be a simple
# token: no '/' or '\', no '..' anywhere in the value, and no leading '-'
# (which could be misread as another flag). Dies with a clear message
# BEFORE the value is ever used to build a path — this must run before
# run_dir()/evidence_dir() see the value.
# ---------------------------------------------------------------------------
validate_token() {
  local value="$1" label="$2"
  [[ -z "$value" ]] && die "${label} must not be empty."
  case "$value" in
    */*|*\\*) die "${label} '${value}' contains a path separator ('/' or '\\') — must be a simple token." ;;
  esac
  case "$value" in
    *..*) die "${label} '${value}' contains '..' — must be a simple token." ;;
  esac
  # Fix 2728: a bare '.' (or an all-dots value not already caught by the
  # '..'-substring check above, e.g. a hypothetical future single-dot
  # variant) normalizes away when interpolated into a path — 'evidence/./
  # <crit>/...' collapses to 'evidence/<crit>/...' (the NO-persona path),
  # and '.qa/runs/.' collapses to '.qa/runs/' — silently escaping the
  # per-identity/per-run directory this token is supposed to scope. Reject
  # it here, before any path is built from it.
  if [[ "$value" =~ ^\.+$ ]]; then
    die "${label} '${value}' is '.' or consists only of dots — must be a simple token."
  fi
  case "$value" in
    -*) die "${label} '${value}' starts with '-' — must be a simple token." ;;
  esac
  return 0
}

run_dir() {
  local run_id="$1"
  echo "${QA_BASE}/${run_id}"
}

checkpoint_file() {
  local run_id="$1"
  echo "$(run_dir "$run_id")/checkpoint.json"
}

# ---------------------------------------------------------------------------
# write_latest <run-id> — atomic-write .qa/runs/latest (a ONE-LINE plain
# text file, NOT JSON) holding the run-id, so any run's first event (whether
# emitted here or by journal-emit.sh started/freeze) makes the run
# discoverable independent of harness session / branch / cwd. temp-in-
# same-dir + rename is POSIX-atomic w.r.t. concurrent readers; fsync the
# temp file when python3 is available (same durability posture as
# journal.sh's atomic_write, minus JSON canonicalization — this file is
# deliberately plain text). Byte-for-byte the same helper journal-emit.sh
# carries under its own name — duplicated rather than sourced, matching
# this codebase's existing convention of small self-contained helpers
# (die/has_jq/has_py) repeated per script rather than shared via `source`.
#
# PATH note: mv/rm need to be reachable even under a deliberately
# restricted PATH (this script's OWN python3-fallback characterization
# sub-cases hide everything but date/mkdir/cat/python3 to force the
# fallback branch in journal.sh/fold.sh subprocess calls — checkpoint.sh
# was never meant to need mv/rm directly on its own bare PATH before this
# helper existed). Append (never prepend, so a deliberately-placed fake
# tool in a test's PATH is never shadowed) the real bash binary's own
# directory as a fallback for just this function's duration — same
# technique this script already uses for its journal.sh/fold.sh calls
# (see cmd_upsert's ext_path).
# ---------------------------------------------------------------------------
write_latest() {
  local run_id="$1"
  local saved_path="$PATH"
  PATH="${PATH}:${BASH%/*}:/usr/bin:/bin"
  mkdir -p "$QA_BASE"
  local dest="${QA_BASE}/latest"
  local tmp="${dest}.tmp.$$"
  if ! printf '%s\n' "$run_id" > "$tmp"; then
    rm -f "$tmp"
    PATH="$saved_path"
    die "write_latest: failed to write temp file ${tmp}."
  fi
  if has_py; then
    python3 -c '
import os, sys
fd = os.open(sys.argv[1], os.O_RDONLY)
try:
    os.fsync(fd)
finally:
    os.close(fd)
' "$tmp" 2>/dev/null || true
  fi
  if ! mv "$tmp" "$dest"; then
    rm -f "$tmp"
    PATH="$saved_path"
    die "write_latest: failed to move ${tmp} -> ${dest} (disk full or permission error?)."
  fi
  PATH="$saved_path"
}

# ---------------------------------------------------------------------------
# Durable substrate (Task 3): checkpoint.json is no longer mutated in place.
# cmd_upsert instead APPENDS a `criterion_verdict` event (preceded, as
# needed, by `run_started`/`phase_entered` events so the fold's run_id/phase
# fields come out identical to the old in-place record) to journal.ndjson via
# journal.sh, then FOLDS the journal via fold.sh — fold.sh's own atomic_write
# is what actually (re)writes checkpoint.json. The three builders below
# construct those event JSON blobs safely (jq/python3, never string concat —
# same discipline as csv_to_json_array/validate_json_string above, Fix 27's
# exact lesson).
# ---------------------------------------------------------------------------

build_run_started_event() {
  local run_id="$1"
  if has_jq; then
    jq -cn --arg runId "$run_id" '{event: "run_started", runId: $runId}' \
      || die "Failed to build the run_started journal event via jq."
  elif has_py; then
    python3 -c '
import json, sys
print(json.dumps({"event": "run_started", "runId": sys.argv[1]}))
' "$run_id" || die "Failed to build the run_started journal event via python3."
  else
    die "checkpoint.sh needs either 'jq' or 'python3' to build journal events."
  fi
}

build_phase_entered_event() {
  local phase="$1"
  if has_jq; then
    jq -cn --arg phase "$phase" '{event: "phase_entered", phase: $phase}' \
      || die "Failed to build the phase_entered journal event via jq."
  elif has_py; then
    python3 -c '
import json, sys
print(json.dumps({"event": "phase_entered", "phase": sys.argv[1]}))
' "$phase" || die "Failed to build the phase_entered journal event via python3."
  else
    die "checkpoint.sh needs either 'jq' or 'python3' to build journal events."
  fi
}

# ---------------------------------------------------------------------------
# capture_probed (Task 7) — the once-per-run CAPTURE-CHANNEL canary.
#
# Records, exactly once per run, which independent capture channel this run's
# evidence can be reconciled against:
#   toolstream  — a toolstream line for this run already exists (a live
#                  capture-hook wrote .qa/runs/<run-id>/toolstream.jsonl)
#   driver-log  — scripts/session-preflight.sh can resolve a Playwright MCP
#                  --save-session log, so a toolstream is derivable
#   none        — neither. `none` is NOT an error here: it is the honest
#                  input to the run-level UNVERIFIED status. Never `die` on it.
#
# WHY IT LIVES HERE, in cmd_upsert, beside the journal-emptiness run_started
# guard — and NOT in the agent's Phase 0 pre-flight: commands/qa-resume.md
# dispatches a resumed run straight into its recorded phase, "not from
# Pre-flight", so a Phase-0 assertion is silently skipped on every resumed
# run. The journal is the only place a once-per-run fact survives a resume.
#
# WHY THE GUARD IS A SCAN, not a bare `[[ ! -s journal ]]` test (the
# scan-for-an-existing-event variant of the same idiom — cf.
# journal-emit.sh's plan_frozen_exists): in the real orchestrator order the
# plan is frozen via journal-emit.sh at the Generate→Verify boundary, i.e.
# BEFORE the first checkpoint.sh upsert, so the journal is already non-empty
# when cmd_upsert first runs. A bare emptiness test would therefore be dead
# code in every real run and the canary would be silently absent — exactly
# the failure mode this task exists to prevent. The scan keeps both
# guarantees the emptiness test has (fires at most once, never re-fires on
# resume, because a resumed run's journal already carries the event) and adds
# the one it lacks.
# ---------------------------------------------------------------------------

# detect_capture_channel <run-id> -> "toolstream" | "driver-log" | "none"
#
# FIX ROUND 1 (Wave-2 integration Critical). The canary must assert the SAME
# thing the verifier can actually resolve. It used to report `driver-log` on
# the MERE PRESENCE of a .playwright-mcp/*.md; report-to-junit.sh accepted
# that as independent capture, but qa-verify.sh resolves a driver log only
# from QA_NETWORK_LOG / .qa/runs/<run-id>/network-log.json /
# .playwright-mcp/*.har. A run with a stub session.md, no toolstream and no
# HAR therefore presented as "every recorded pass independently verified",
# exit 0 — the exact failure invariant I1b exists to prevent. FILE PRESENCE
# IS NOT CAPTURE.
#
# `driver-log` now requires ONE of:
#   1. a driver log qa-verify.sh would resolve, or
#   2. a --save-session log that CONVERTS to at least one toolstream event
#      (what session-preflight.sh would actually derive).
# Otherwise `none` — including a session .md that converts to zero events.
# `toolstream` still wins when a toolstream line already exists.
#
# `none` is never an error: it is the honest input to the run-level
# UNVERIFIED status.
detect_capture_channel() {
  local run_id="$1"
  if [[ -s "${QA_BASE}/${run_id}/toolstream.jsonl" ]]; then
    echo "toolstream"
    return 0
  fi
  if driver_network_log_resolvable "$run_id"; then
    echo "driver-log"
    return 0
  fi
  local session_log
  session_log="$(resolve_session_log_mirror)"
  if [[ -n "$session_log" ]] && session_log_yields_events "$session_log"; then
    echo "driver-log"
    return 0
  fi
  echo "none"
}

# driver_network_log_resolvable <run-id> -> 0 when a driver network log that
# qa-verify.sh would resolve exists.
#
# DUPLICATED RESOLUTION ORDER — SOURCE OF TRUTH IS `network_log_file()` in
# scripts/qa-verify.sh (~:1557). That function cannot be reused from here:
# qa-verify.sh ends with an unconditional `main "$@"` (no sourcing guard), so
# `source`-ing it would immediately run ITS main against checkpoint.sh's
# arguments, and it exposes no subcommand that just prints the resolved path.
# Keep the two in step; if they ever diverge, this comment is where to look.
#
# The order, verbatim from that function: QA_NETWORK_LOG wins when it names
# an existing file and, being an explicit setting, NEVER falls back;
# otherwise the run's own .qa/runs/<run-id>/network-log.json; otherwise any
# *.har under .playwright-mcp/. EXISTENCE, not non-emptiness — a zero-byte
# log is a resolved channel that happens to carry nothing, which is a
# different fact from no channel at all, and the canary must claim exactly
# what the verifier resolves, never something stricter. Pure-bash globbing
# (no ls/head) so it stays honest under a restricted PATH.
driver_network_log_resolvable() {
  local run_id="$1" candidate
  if [[ -n "${QA_NETWORK_LOG:-}" ]]; then
    [[ -f "$QA_NETWORK_LOG" ]] && return 0
    return 1
  fi
  if [[ -f "${QA_BASE}/${run_id}/network-log.json" ]]; then
    return 0
  fi
  for candidate in .playwright-mcp/*.har; do
    if [[ -f "$candidate" ]]; then
      return 0
    fi
  done
  return 1
}

# resolve_session_log_mirror -> stdout the resolved --save-session log, or
# nothing. Follows scripts/session-preflight.sh's resolve_session_log
# (QA_SESSION_LOG when it names the log — an explicit setting never falls
# back — else any *.md under .playwright-mcp/, the --output-dir every harness
# profile uses for --save-session), with ONE DELIBERATE DIVERGENCE:
#
#   `-s` (a WRITTEN LINE), not `-f` (mere existence).
#
# That operator IS the Wave-2 Critical. Spec §3 I1a and §5.6 are explicit:
# "Capture is proven live, not merely configured … a written line is
# evidence", and "the probe asserts that the capture path is actually
# PRODUCING lines". An empty session.md produces nothing, so it is not a
# channel — even though session-preflight.sh will happily "resolve" it and
# then derive zero events. The realistic trigger is not synthetic: on a host
# with no node, session-preflight.sh:131 exits 0 as an honest degrade, so an
# empty (or unconvertible) log sits there converting to nothing forever.
#
# The `-s` is necessary but NOT sufficient — a NON-empty log that converts to
# zero events is equally not capture — which is why every caller pairs this
# with session_log_yields_events below. HONEST NOTE ON ITS CURRENT WEIGHT:
# with that conversion gate in place the `-s` is a cheap early-out and a
# second line of defence, not the sole load-bearing guard — reverting it to
# `-f` on its own changes no observable behaviour, because an empty log
# converts to zero events anyway (measured: tests/checkpoint is byte-identical
# either way). It is kept because it states the invariant at the point of the
# test, and because it holds the line if the conversion gate is ever loosened.
# `-f &&` is paired with it deliberately: `-s` alone is TRUE for a non-empty
# DIRECTORY, and a directory is not a session log.
resolve_session_log_mirror() {
  local candidate
  if [[ -n "${QA_SESSION_LOG:-}" ]]; then
    if [[ -f "$QA_SESSION_LOG" && -s "$QA_SESSION_LOG" ]]; then
      echo "$QA_SESSION_LOG"
    fi
    return 0
  fi
  for candidate in .playwright-mcp/session-*/session.md .playwright-mcp/*.md; do
    if [[ -f "$candidate" && -s "$candidate" ]]; then
      echo "$candidate"
      return 0
    fi
  done
  return 0
}

# session_log_yields_events <session-log> -> 0 when session-to-toolstream.js
# converts that log into AT LEAST ONE toolstream event — i.e. when
# session-preflight.sh would derive a real toolstream from it, rather than
# printing "no session log / 0 events" and exiting 0.
#
# Runs the CONVERTER only, never session-preflight.sh itself: the preflight
# WRITES .qa/runs/<run-id>/toolstream.jsonl, and a toolstream written from
# inside this probe would silently flip the channel on the next upsert. This
# probe is read-only. Counts non-blank stdout lines — exactly the lines
# session-preflight.sh would feed to `toolstream.sh append`.
#
# No node (or a converter that fails) -> no derivable toolstream -> not a
# driver-log channel. That is the honest answer, not an error: a harness that
# cannot convert its session log has no independent capture.
session_log_yields_events() {
  local session_log="$1"
  command -v node >/dev/null 2>&1 || return 1
  local converter="${BASH_SOURCE[0]%/*}"
  [[ "$converter" == "${BASH_SOURCE[0]}" ]] && converter="."
  converter="${converter}/../../driving-browser-qa/scripts/session-to-toolstream.js"
  [[ -f "$converter" ]] || return 1
  local events line
  events="$(node "$converter" "$session_log" 2>/dev/null)" || return 1
  [[ -n "$events" ]] || return 1
  while IFS= read -r line; do
    if [[ -n "$line" ]]; then
      return 0
    fi
  done <<< "$events"
  return 1
}

build_capture_probed_event() {
  local channel="$1"
  if has_jq; then
    jq -cn --arg channel "$channel" '{event: "capture_probed", channel: $channel}' \
      || die "Failed to build the capture_probed journal event via jq."
  elif has_py; then
    python3 -c '
import json, sys
print(json.dumps({"event": "capture_probed", "channel": sys.argv[1]}))
' "$channel" || die "Failed to build the capture_probed journal event via python3."
  else
    die "checkpoint.sh needs either 'jq' or 'python3' to build journal events."
  fi
}

# capture_probed_exists <run-id> -> 0 when this run's journal already carries
# a capture_probed event, 1 otherwise (including no journal at all).
#
# ONE engine invocation for the whole file (not one per line): the journal is
# read as raw text and each line parsed defensively, so a torn/malformed line
# — including the torn LAST line journal.sh's PIPE_BUF boundary accepts —
# can never abort the scan or be mistaken for the event.
capture_probed_exists() {
  local run_id="$1"
  local journal_path="${QA_BASE}/${run_id}/journal.ndjson"
  [[ -s "$journal_path" ]] || return 1
  if has_jq; then
    jq -e -R -s 'any(split("\n")[];
                   (try fromjson catch null) as $o
                   | if ($o | type) == "object" then ($o.event == "capture_probed") else false end)' \
      >/dev/null 2>&1 < "$journal_path"
  elif has_py; then
    python3 -c '
import json, sys
with open(sys.argv[1]) as f:
    for line in f:
        line = line.strip()
        if not line:
            continue
        try:
            obj = json.loads(line)
        except Exception:
            continue
        if isinstance(obj, dict) and obj.get("event") == "capture_probed":
            sys.exit(0)
sys.exit(1)
' "$journal_path"
  else
    die "checkpoint.sh needs either 'jq' or 'python3' to scan the journal."
  fi
}

# Identity for matching an existing record is the PAIR (criterion_id,
# persona) — scenarioId is the persona when set, else the literal
# "__shared__" sentinel (persona defaults to "" — back-compat: identity is
# criterion_id alone, exactly today's behavior — and personaId is stored
# VERBATIM, i.e. "", never collapsed to the "__shared__" sentinel fold.jq
# uses only for grouping).
build_criterion_verdict_event() {
  local crit_id="$1" verdict="$2" confidence="$3" last_action="$4"
  local evidence_refs_json="$5" bug_ref="$6" kinds_json="$7"
  local persona="$8" nonui_reason="$9"
  local scenario_id
  if [[ -n "$persona" ]]; then scenario_id="$persona"; else scenario_id="__shared__"; fi

  if has_jq; then
    jq -cn \
      --arg scenarioId "$scenario_id" \
      --arg criterionId "$crit_id" \
      --arg personaId "$persona" \
      --arg verdict "$verdict" \
      --arg confidence "$confidence" \
      --arg lastAction "$last_action" \
      --argjson evidenceRefs "$evidence_refs_json" \
      --argjson kinds "$kinds_json" \
      --arg bugRef "$bug_ref" \
      --arg nonUiActionReason "$nonui_reason" \
      '{
        event: "criterion_verdict",
        scenarioId: $scenarioId,
        criterionId: $criterionId,
        personaId: $personaId,
        verdict: $verdict,
        confidence: $confidence,
        lastAction: $lastAction,
        evidenceRefs: $evidenceRefs,
        kinds: $kinds,
        bugRef: $bugRef,
        nonUiActionReason: $nonUiActionReason
      }' \
      || die "Failed to build the criterion_verdict journal event via jq."
  elif has_py; then
    python3 - "$crit_id" "$verdict" "$confidence" "$last_action" "$evidence_refs_json" \
              "$bug_ref" "$kinds_json" "$persona" "$nonui_reason" "$scenario_id" <<'PYEOF' \
      || die "Failed to build the criterion_verdict journal event via python3."
import json, sys
(cid, verdict, confidence, last_action, evidence_refs_json,
 bug_ref, kinds_json, persona, nonui_reason, scenario_id) = sys.argv[1:11]
event = {
    "event": "criterion_verdict",
    "scenarioId": scenario_id,
    "criterionId": cid,
    "personaId": persona,
    "verdict": verdict,
    "confidence": confidence,
    "lastAction": last_action,
    "evidenceRefs": json.loads(evidence_refs_json),
    "kinds": json.loads(kinds_json),
    "bugRef": bug_ref,
    "nonUiActionReason": nonui_reason,
}
print(json.dumps(event))
PYEOF
  else
    die "checkpoint.sh needs either 'jq' or 'python3' to build journal events."
  fi
}

# ---------------------------------------------------------------------------
# --resume: print last completed criterion
# ---------------------------------------------------------------------------

cmd_resume() {
  local run_id="$1"
  validate_token "$run_id" "run-id"
  local file
  file="$(checkpoint_file "$run_id")"
  [[ -f "$file" ]] || { echo "No checkpoint file found for run: ${run_id}" >&2; exit 1; }

  if has_jq; then
    local count
    count=$(jq '(.criteria // []) | length' "$file")
    if [[ "$count" -eq 0 ]]; then
      echo "RESUME: no criteria checkpointed yet — start from the beginning."
      exit 1
    fi
    jq -r '
      .criteria |
      last |
      . as $c |
      ($c.kinds // []) as $kinds |
      (if ($kinds | length) > 0 then ($kinds | join(",")) else "-" end) as $kinds_str |
      (if $c.verdict == "pass" then (if ($kinds | length) > 0 then "complete" else "ungated" end) else "n/a" end) as $evidence |
      (($c.persona // "") | if . == "" then "(none)" else . end) as $persona_str |
      "RESUME cursor:\n  criterion_id:  \($c.criterion_id)\n  verdict:       \($c.verdict)\n  confidence:    \($c.confidence)\n  phase:         \($c.phase)\n  last_action:   \($c.last_action)\n  checkpointed:  \($c.checkpointed_at)\n  persona:       \($persona_str)\n  kinds:         \($kinds_str)\n  evidence:      \($evidence)"
    ' "$file"
    echo ""
    echo "Skip all criteria up to and including: $(jq -r '.criteria | last | .criterion_id' "$file")"
  elif has_py; then
    python3 - "$file" <<'PYEOF' || exit 1
import json, sys
with open(sys.argv[1]) as f:
    data = json.load(f)
criteria = data.get("criteria", [])
if not criteria:
    print("RESUME: no criteria checkpointed yet — start from the beginning.")
    sys.exit(1)
c = criteria[-1]
print("RESUME cursor:")
for k in ("criterion_id", "verdict", "confidence", "phase", "last_action", "checkpointed_at"):
    print(f"  {k}: {c.get(k)}")
kinds = c.get("kinds") or []
kinds_str = ",".join(kinds) if kinds else "-"
if c.get("verdict") == "pass":
    evidence = "complete" if kinds else "ungated"
else:
    evidence = "n/a"
persona_str = c.get("persona") or "(none)"
print(f"  persona: {persona_str}")
print(f"  kinds: {kinds_str}")
print(f"  evidence: {evidence}")
print()
print(f"Skip all criteria up to and including: {c.get('criterion_id')}")
PYEOF
  else
    die "checkpoint.sh --resume needs either 'jq' or 'python3'."
  fi
}

# ---------------------------------------------------------------------------
# --list: print all checkpointed criteria
# ---------------------------------------------------------------------------

cmd_list() {
  local run_id="$1"
  validate_token "$run_id" "run-id"
  local file
  file="$(checkpoint_file "$run_id")"
  [[ -f "$file" ]] || { echo "No checkpoint file found for run: ${run_id}" >&2; exit 1; }

  # NOTE on `persona`: persona is its OWN trailing TSV column, appended after
  # `evidence` — the existing 6 columns keep their positions unchanged, so
  # any consumer reading columns 1-6 positionally is unaffected. Previously
  # persona was folded into the criterion_id CELL as "<criterion_id>@<persona>",
  # which meant a criterion_id containing a literal '@' would collide with
  # that display encoding and conflate two distinct rows/identities. The
  # criterion_id column is now ALWAYS the raw criterion_id, never decorated.
  # persona == "" (back-compat / no --persona) renders the trailing column
  # as an empty string.
  if has_jq; then
    echo "criterion_id	verdict	confidence	checkpointed_at	kinds	evidence	persona"
    jq -r '
      .criteria[] |
      . as $c |
      ($c.kinds // []) as $kinds |
      (if ($kinds | length) > 0 then ($kinds | join(",")) else "-" end) as $kinds_str |
      (if $c.verdict == "pass" then (if ($kinds | length) > 0 then "complete" else "ungated" end) else "n/a" end) as $evidence |
      (($c.persona // "")) as $persona |
      [$c.criterion_id, $c.verdict, $c.confidence, $c.checkpointed_at, $kinds_str, $evidence, $persona] | @tsv
    ' "$file"
  elif has_py; then
    python3 - "$file" <<'PYEOF'
import json, sys
with open(sys.argv[1]) as f:
    data = json.load(f)
print("criterion_id\tverdict\tconfidence\tcheckpointed_at\tkinds\tevidence\tpersona")
for c in data.get("criteria", []):
    kinds = c.get("kinds") or []
    kinds_str = ",".join(kinds) if kinds else "-"
    if c.get("verdict") == "pass":
        evidence = "complete" if kinds else "ungated"
    else:
        evidence = "n/a"
    persona = c.get("persona") or ""
    cid = c.get("criterion_id", "")
    row = [cid] + [str(c.get(k, "")) for k in ("verdict", "confidence", "checkpointed_at")]
    row += [kinds_str, evidence, persona]
    print("\t".join(row))
PYEOF
  else
    die "checkpoint.sh --list needs either 'jq' or 'python3'."
  fi
}

# ---------------------------------------------------------------------------
# evidence gate — on a `pass` upsert, require each --kinds entry's canonical
# artifact to exist, be non-empty, parse as JSON, and contain its required
# keys. "A green toast is not a pass": this is what makes that a machine fact.
# ---------------------------------------------------------------------------

# trim leading/trailing whitespace using pure bash parameter expansion (no
# `tr`/`awk` dependency — checkpoint.sh's documented deps are bash, coreutils,
# and jq-or-python3 only).
trim() {
  local s="$1"
  s="${s#"${s%%[![:space:]]*}"}"
  s="${s%"${s##*[![:space:]]}"}"
  echo "$s"
}

# convert a CSV string ("a, b,c") into a JSON array string (["a","b","c"]),
# using a PROPER JSON encoder — not string concatenation (Fix 27). The old
# implementation built `"\"${item}\""` by hand, which produced INVALID JSON
# for any value containing a `"` or `\` (e.g. --kinds 'bake"evil'); jq's
# --argjson then hard-failed while the python3 fallback silently swallowed
# the parse error and substituted `[]`, so a `pass` recorded on a
# python3-only host lost its evidence trail with no error at all. Here,
# every item — including one with embedded quotes/backslashes/newlines —
# round-trips as data, identically whichever engine builds it: jq via
# `--args`/$ARGS.positional (jq does the escaping), python3 via
# json.dumps() (same guarantee). Whichever engine is actually available is
# also the engine that will build the criterion_verdict journal event
# downstream (build_criterion_verdict_event), so this never introduces an
# encode/decode engine mismatch.
csv_to_json_array() {
  local csv="$1"
  local -a arr items=()
  IFS=',' read -ra arr <<< "$csv"
  local item trimmed
  for item in "${arr[@]}"; do
    trimmed="$(trim "$item")"
    [[ -z "$trimmed" ]] && continue
    items+=("$trimmed")
  done

  if [[ "${#items[@]}" -eq 0 ]]; then
    echo "[]"
    return 0
  fi

  if has_jq; then
    jq -cn --args '$ARGS.positional' -- "${items[@]}" \
      || die "Failed to JSON-encode CSV value(s) via jq: ${csv}"
  elif has_py; then
    python3 -c '
import json, sys
print(json.dumps(sys.argv[1:]))
' "${items[@]}" \
      || die "Failed to JSON-encode CSV value(s) via python3: ${csv}"
  else
    die "csv_to_json_array needs either 'jq' or 'python3' to safely encode JSON."
  fi
}

# validate that $1 is syntactically valid JSON (used for the raw-JSON-array
# passthrough form of --evidence-refs, e.g. '["a","b"]') — dies with a clear
# message naming $2 (the option name) BEFORE the value ever reaches
# build_criterion_verdict_event, so a malformed passthrough value fails the SAME way
# (non-zero, nothing written) regardless of which JSON engine is on PATH —
# closing the other half of Fix 27 (the jq/python3 divergence was not only
# in the CSV builder, but in trusting an unvalidated raw value).
validate_json_string() {
  local json_str="$1" opt_name="$2"
  if has_jq; then
    jq -e . >/dev/null 2>&1 <<< "$json_str" \
      || die "${opt_name} value is not valid JSON: ${json_str}"
  elif has_py; then
    python3 -c 'import json, sys
json.loads(sys.argv[1])' "$json_str" >/dev/null 2>&1 \
      || die "${opt_name} value is not valid JSON: ${json_str}"
  else
    die "checkpoint.sh needs either 'jq' or 'python3' to validate JSON."
  fi
}

# artifact filename for a given kind (mirrors record-evidence.sh's mapping)
kind_artifact() {
  case "$1" in
    bake)     echo "bake-read-back.json" ;;
    computed) echo "recompute.json" ;;
    probe)    echo "network-response.json" ;;
    human-action) echo "action-trace.json" ;;
    *) die "Invalid kind '$1' in --kinds. Must be a CSV subset of: bake | computed | probe | human-action" ;;
  esac
}

# space-separated required keys for a given kind (key PRESENCE only — no
# value/type comparisons here; VALUE is checked separately by
# gate_value_check below, since record-evidence.sh writes e.g. `status` as a
# JSON number and `multiplicity` as a string like "N").
kind_required_keys() {
  case "$1" in
    bake)     echo "readBack multiplicity" ;;
    computed) echo "oracle observed match" ;;
    probe)    echo "status shape ok" ;;
    human-action) echo "steps" ;;
    *)        return 1 ;;
  esac
}

# true (exit 0) iff $1 is a syntactically valid JSON document.
json_is_valid() {
  local file="$1"
  if has_jq; then
    jq -e . "$file" >/dev/null 2>&1
  else
    python3 -c "import json,sys
json.load(open(sys.argv[1]))" "$file" >/dev/null 2>&1
  fi
}

# true (exit 0) iff $1 is a JSON object containing key $2.
json_has_key() {
  local file="$1" key="$2"
  if has_jq; then
    [[ "$(jq -r --arg k "$key" 'if type == "object" then (has($k) | tostring) else "false" end' "$file" 2>/dev/null)" == "true" ]]
  else
    python3 -c "import json,sys
try:
    d = json.load(open(sys.argv[1]))
    sys.exit(0 if isinstance(d, dict) and sys.argv[2] in d else 1)
except Exception:
    sys.exit(1)" "$file" "$key" >/dev/null 2>&1
  fi
}

# print the reject message for one kind/artifact/reason to stderr.
gate_reject() {
  local crit_id="$1" kind="$2" rel_path="$3" reason="$4"
  echo "EVIDENCE GATE: pass rejected for criterion '${crit_id}' — kind '${kind}' artifact '${rel_path}' is ${reason}. Supply the evidence (record-evidence.sh) or record \`blocked\`." >&2
}

# ---------------------------------------------------------------------------
# value-aware gate — beyond key PRESENCE (above), this rejects a `pass` whose
# evidence VALUE itself proves a fail: computed.match:false (recompute
# diverged), probe.ok:false-or-missing (the probe did NOT confirm its
# expectation — note this deliberately never inspects the raw HTTP status
# code/range, since a cross-role ABSENCE probe legitimately expects
# 403/404), or bake.readBack:null while multiplicity != "0" (nothing
# persisted, except a legitimate empty 0-multiplicity state). This is the
# fix for the exact false-green the presence-only gate let through.
# ---------------------------------------------------------------------------

# print the value-contradiction reject message for one kind/artifact/reason.
gate_reject_value() {
  local crit_id="$1" kind="$2" rel_path="$3" reason="$4"
  echo "EVIDENCE GATE: pass rejected for ${crit_id} — ${kind} evidence ${reason}; record 'fail' or supply corrected evidence." >&2
}

# true (exit 0) iff the JSON value at key $2 in file $1 is the JSON boolean
# `true` (not the string "true", not merely truthy).
json_value_is_true() {
  local file="$1" key="$2"
  if has_jq; then
    jq -e --arg k "$key" '(.[$k] // false) == true' "$file" >/dev/null 2>&1
  else
    python3 -c "import json,sys
d = json.load(open(sys.argv[1]))
sys.exit(0 if d.get(sys.argv[2]) is True else 1)" "$file" "$key" >/dev/null 2>&1
  fi
}

# true (exit 0) iff bake evidence is internally consistent: readBack must be
# non-null whenever multiplicity != "0" (a legitimate empty-state
# 0-multiplicity criterion may have null/empty readBack).
json_bake_value_ok() {
  local file="$1"
  local mult
  if has_jq; then
    mult="$(jq -r '.multiplicity // ""' "$file" 2>/dev/null)"
  else
    mult="$(python3 -c "import json,sys
d = json.load(open(sys.argv[1]))
print(d.get('multiplicity', ''))" "$file" 2>/dev/null)"
  fi
  [[ "$mult" == "0" ]] && return 0
  if has_jq; then
    jq -e '.readBack != null' "$file" >/dev/null 2>&1
  else
    python3 -c "import json,sys
d = json.load(open(sys.argv[1]))
sys.exit(0 if d.get('readBack') is not None else 1)" "$file" >/dev/null 2>&1
  fi
}

# NOTE: the human-action opt-out (--nonui-reason) is read directly from the
# CURRENT cmd_upsert invocation and threaded through gate_pass → gate_value_check
# (the gate runs BEFORE the record is written, so a persisted-record lookup would
# always be empty). There is deliberately no record-lookup helper here.

# Validate the evidence VALUE (not just key presence) for one kind. Returns 0
# if consistent with a `pass`; returns 1 (having already printed a
# gate_reject_value message) otherwise. $5 (persona) is OPTIONAL and is only
# consulted by the human-action branch (to look up a logged nonUiActionReason
# opt-out); run_id is recovered from $4 (full_path), which is always built as
# "$(run_dir "$run_id")/${rel_path}" by the caller.
gate_value_check() {
  local crit_id="$1" kind="$2" rel_path="$3" full_path="$4" persona="${5:-}" nonui_reason="${6:-}"
  case "$kind" in
    computed)
      if ! json_value_is_true "$full_path" "match"; then
        gate_reject_value "$crit_id" "computed" "$rel_path" "shows match:false (recompute diverged)"
        return 1
      fi
      ;;
    bake)
      if ! json_bake_value_ok "$full_path"; then
        gate_reject_value "$crit_id" "bake" "$rel_path" "shows readBack:null with non-zero multiplicity (nothing persisted)"
        return 1
      fi
      ;;
    probe)
      if ! json_value_is_true "$full_path" "ok"; then
        gate_reject_value "$crit_id" "probe" "$rel_path" "shows ok:false or missing (the probe did not confirm its expectation)"
        return 1
      fi
      ;;
    human-action)
      # Delegate the act/observe + session.md reconciliation to the Node unit
      # (Check 0∧1∧2). --allow-nonui when THIS invocation carries a tool-limit
      # opt-out (--nonui-reason). The reason must come from the current CLI flag,
      # NOT a persisted-record lookup: the gate runs BEFORE the record is written,
      # so a record lookup would always be empty (the opt-out would be dead).
      local allow=""
      if [[ -n "$nonui_reason" ]]; then allow="--allow-nonui"; fi
      if ! command -v node >/dev/null 2>&1; then
        echo "EVIDENCE GATE: human-action gating requires 'node' (check-action-trace.js) but node is not on PATH — install node, or record a non-pass verdict." >&2
        return 1
      fi
      if ! node "$(dirname "${BASH_SOURCE[0]}")/check-action-trace.js" "$full_path" $allow; then
        return 1   # check-action-trace.js already printed the reason to stderr
      fi
      ;;
  esac
  return 0
}

# Validate every kind in the CSV `$3` for criterion `$2` under run `$1`.
# Optional `$4` is the persona: when set, the gate looks for each artifact
# under the persona-scoped path evidence/<persona>/<crit>/<artifact>.json
# (matching record-evidence.sh's --persona-scoped write path) instead of the
# default evidence/<crit>/<artifact>.json — so two personas' bakes never
# collide or satisfy each other's gate.
# Returns 0 if all pass the gate; returns 1 (having already printed a
# gate_reject message) on the FIRST failure — called before any record is
# written, so a rejected pass mutates nothing.
gate_pass() {
  local run_id="$1" crit_id="$2" kinds_csv="$3" persona="${4:-}" nonui_reason="${5:-}"
  local kind artifact rel_path full_path required_keys key

  local -a kinds_arr
  IFS=',' read -ra kinds_arr <<< "$kinds_csv"

  for kind in "${kinds_arr[@]}"; do
    kind="$(trim "$kind")"
    [[ -z "$kind" ]] && continue

    # Detect an unknown kind name explicitly, here, before calling
    # kind_artifact(). kind_artifact's own `die` runs inside a command
    # substitution (`artifact="$(kind_artifact "$kind")"`); since gate_pass is
    # invoked as `gate_pass ... || exit 1`, errexit is suspended for its
    # entire call tree, so that `die`'s `exit 1` would only end the
    # subshell — the assignment would silently continue with an empty
    # $artifact, producing a second, fabricated "missing" reject message.
    # Fail fast here instead, with exactly one message.
    case "$kind" in
      bake|computed|probe|human-action) ;;
      *)
        echo "EVIDENCE GATE: unknown kind '${kind}' in --kinds (allowed: bake|computed|probe|human-action)." >&2
        return 1
        ;;
    esac

    artifact="$(kind_artifact "$kind")"
    if [[ -n "$persona" ]]; then
      rel_path="evidence/${persona}/${crit_id}/${artifact}"
    else
      rel_path="evidence/${crit_id}/${artifact}"
    fi
    full_path="$(run_dir "$run_id")/${rel_path}"

    if [[ ! -f "$full_path" ]]; then
      gate_reject "$crit_id" "$kind" "$rel_path" "missing"
      return 1
    fi
    if [[ ! -s "$full_path" ]]; then
      gate_reject "$crit_id" "$kind" "$rel_path" "empty"
      return 1
    fi
    if ! json_is_valid "$full_path"; then
      gate_reject "$crit_id" "$kind" "$rel_path" "not valid JSON"
      return 1
    fi

    required_keys="$(kind_required_keys "$kind")"
    for key in $required_keys; do
      if ! json_has_key "$full_path" "$key"; then
        gate_reject "$crit_id" "$kind" "$rel_path" "missing required key '${key}'"
        return 1
      fi
    done

    # value-aware check: reject a `pass` whose evidence VALUE contradicts it
    # (e.g. computed.match:false, probe.ok:false, bake.readBack:null with
    # non-zero multiplicity) — presence alone is not enough.
    gate_value_check "$crit_id" "$kind" "$rel_path" "$full_path" "$persona" "$nonui_reason" || return 1
  done

  return 0
}

# ---------------------------------------------------------------------------
# Plan H1 Task 3 (#2 binding) — the pass-gate independently RE-DERIVES a
# criterion's required evidence kinds from its checklist.json row (never
# trusting the row's own agent-authored `requiredKinds` field) and rejects a
# `pass` unless the recorded --kinds is a SUPERSET of that re-derivation.
# ---------------------------------------------------------------------------

# checklist_row_for <run-id> <crit-id> — print the checklist.json row (a
# single-line JSON object) whose "id" == <crit-id>, or nothing (empty
# stdout) when .qa/runs/<run-id>/checklist.json is absent, not valid JSON,
# not a top-level array, or has no row with a matching id. NEVER dies on an
# absent/malformed checklist.json — "no row found" must be indistinguishable
# from "checklist.json doesn't exist" (today's un-gated pass-gate behavior),
# never treated as an error that blocks a pass.
checklist_row_for() {
  local run_id="$1" crit_id="$2"
  local file
  file="$(run_dir "$run_id")/checklist.json"
  [[ -f "$file" ]] || return 0
  json_is_valid "$file" || return 0

  # ONE JSON pass yields both the match COUNT (line 1) and the first matching
  # ROW (line 2, compact JSON; absent when no match). A checklist.json with >1
  # row for the same id is a plan bug: we deterministically use the FIRST match
  # (behavior unchanged) and surface a one-line stderr note. Split with pure
  # bash parameter expansion — no sed/head, which the restricted-PATH fallback
  # sub-cases don't symlink. This is the hot path (gate_required_kinds calls it
  # per pass), so it must not parse the file twice.
  local out dup_count row
  if has_jq; then
    out="$(jq -r --arg id "$crit_id" '
      (if type == "array" then [ .[] | select(type == "object" and .id == $id) ] else [] end) as $m
      | ($m | length | tostring), (if ($m | length) > 0 then ($m[0] | tojson) else empty end)
    ' "$file" 2>/dev/null || echo 0)"
  elif has_py; then
    out="$(python3 -c '
import json, sys
try:
    data = json.load(open(sys.argv[1]))
except Exception:
    print(0); sys.exit(0)
if not isinstance(data, list):
    print(0); sys.exit(0)
matches = [r for r in data if isinstance(r, dict) and r.get("id") == sys.argv[2]]
print(len(matches))
if matches:
    # compact separators so this row is byte-identical to the jq tojson leg
    # (jq emits no spaces); the value is consumed downstream, not canonicalized.
    print(json.dumps(matches[0], separators=(",", ":")))
' "$file" "$crit_id" 2>/dev/null || echo 0)"
  else
    return 0
  fi

  dup_count="${out%%$'\n'*}"
  if [[ "$out" == *$'\n'* ]]; then row="${out#*$'\n'}"; else row=""; fi
  [[ -n "$row" ]] && printf '%s\n' "$row"
  if [[ "$dup_count" =~ ^[0-9]+$ ]] && (( dup_count > 1 )); then
    echo "NOTE: checklist.json has ${dup_count} rows with id '${crit_id}' — using the first; a duplicate criterion id is a plan bug." >&2
  fi
  return 0
}

# missing_required_kinds <recorded-csv> <required-csv> — print (CSV) the
# kinds present in <required-csv> but absent from <recorded-csv>; empty
# output means <recorded-csv> is already a superset. Trims whitespace on
# each item; exact (case-sensitive) match — both CSVs use the same
# lowercase-hyphenated evidence-kind vocabulary, so no further
# normalization is needed.
missing_required_kinds() {
  local recorded_csv="$1" required_csv="$2"
  local -a req_arr rec_arr rec_trimmed=() missing=()
  IFS=',' read -ra req_arr <<< "$required_csv"
  IFS=',' read -ra rec_arr <<< "$recorded_csv"

  local r
  for r in ${rec_arr[@]+"${rec_arr[@]}"}; do
    r="$(trim "$r")"
    [[ -n "$r" ]] && rec_trimmed+=("$r")
  done

  local rk item found
  for rk in ${req_arr[@]+"${req_arr[@]}"}; do
    rk="$(trim "$rk")"
    [[ -z "$rk" ]] && continue
    found=""
    for item in ${rec_trimmed[@]+"${rec_trimmed[@]}"}; do
      [[ "$item" == "$rk" ]] && { found="yes"; break; }
    done
    [[ -z "$found" ]] && missing+=("$rk")
  done

  (IFS=,; echo "${missing[*]+"${missing[*]}"}")
}

# print the reject message for a checklist.json-tracked criterion whose
# independently re-derived required kind(s) are missing from --kinds.
gate_reject_required_kinds() {
  local crit_id="$1" missing_csv="$2" required_csv="$3" recorded_csv="$4"
  echo "EVIDENCE GATE: pass rejected for criterion '${crit_id}' — checklist.json row requires kind(s) '${missing_csv}' (independently re-derived from kind/tags/action via required-kinds.sh; full required set: ${required_csv}) not present in recorded --kinds '${recorded_csv:-<none>}'. Supply the missing evidence (record-evidence.sh) and include it in --kinds, or record 'blocked'/'fail' instead." >&2
}

# gate_required_kinds <run-id> <crit-id> <kinds-csv> — when this run's
# checklist.json carries a row for <crit-id>, re-derive its required
# evidence kinds via required-kinds.sh (reading ONLY that row's structural
# kind/tags/action — never its own requiredKinds field) and return 1
# (having printed a gate_reject_required_kinds message) unless <kinds-csv>
# is a superset. No checklist.json / no matching row / an empty derivation
# -> returns 0 (today's behavior, unchanged). Called BEFORE gate_pass's
# artifact checks so a dropped required kind fails fast, and BEFORE the
# "--kinds omitted" un-gated note so a checklist.json-tracked criterion with
# a non-empty derivation can no longer slip through un-gated by omitting
# --kinds entirely.
gate_required_kinds() {
  local run_id="$1" crit_id="$2" kinds_csv="$3"

  local checklist_row
  checklist_row="$(checklist_row_for "$run_id" "$crit_id")"
  [[ -z "$checklist_row" ]] && return 0

  local rk_script_dir required_kinds_sh
  rk_script_dir="${BASH_SOURCE[0]%/*}"
  [[ "$rk_script_dir" == "${BASH_SOURCE[0]}" ]] && rk_script_dir="."
  required_kinds_sh="${rk_script_dir}/required-kinds.sh"
  [[ -f "$required_kinds_sh" ]] \
    || die "checkpoint.sh: cannot find required-kinds.sh at ${required_kinds_sh} (expected alongside this script)."

  # Same ext_path/QA_ENGINE discipline cmd_upsert uses for its journal.sh/
  # fold.sh subprocess calls below: append (never prepend) the real bash
  # binary's own directory so required-kinds.sh's OWN shell-out to
  # mutation-flag.sh can find bash/grep/sort even under a deliberately
  # restricted PATH (the characterization suite's fakebin sub-cases), while
  # telling it EXPLICITLY which JSON engine checkpoint.sh itself resolved to
  # (read from the real, unaugmented PATH) so a jq that ext_path incidentally
  # re-exposes never causes an engine mismatch with checkpoint.sh's own
  # decision.
  local rk_ext_path rk_eng
  rk_ext_path="${PATH}:${BASH%/*}:/usr/bin:/bin"
  rk_eng="python3"
  has_jq && rk_eng="jq"

  local required_kinds_csv
  required_kinds_csv="$(QA_ENGINE="$rk_eng" PATH="$rk_ext_path" "$BASH" "$required_kinds_sh" derive "$checklist_row")" \
    || die "checkpoint.sh: required-kinds.sh derive failed for criterion '${crit_id}' (row: ${checklist_row})."

  [[ -z "$required_kinds_csv" ]] && return 0

  local missing_csv
  missing_csv="$(missing_required_kinds "$kinds_csv" "$required_kinds_csv")"
  if [[ -n "$missing_csv" ]]; then
    gate_reject_required_kinds "$crit_id" "$missing_csv" "$required_kinds_csv" "$kinds_csv"
    return 1
  fi
  return 0
}

# ---------------------------------------------------------------------------
# upsert mode
# ---------------------------------------------------------------------------

# ---------------------------------------------------------------------------
# gate_screenshot <run-id> <crit-id> <verdict> [<persona>] — 0.10.0, ADR-0028.
# A `pass` or `fail` of a browser-driven run must carry at least one recorded
# screenshot (record-evidence.sh screenshot) whose image still matches its
# sidecar's sha256. "Browser-driven" = the run's toolstream holds at least one
# captured browser_* call: then the browser was up, a screenshot was one call
# away, and it can be bound — so its absence is refused HERE, while it can
# still be taken (ADR-0027's fail-at-record-time rule), not found by
# qa-verify after the run. Without a toolstream (capture off, non-Claude
# harness) the gate only NOTEs it; qa-verify degrades confidence instead.
# `blocked` is never refused (it can be decided before any page loads) but is
# reminded. Off: report.requireScreenshots:false or QA_REQUIRE_SCREENSHOTS=false.
# ---------------------------------------------------------------------------
gate_screenshot() {
  local run_id="$1" crit_id="$2" verdict="$3" persona="${4:-}"
  local script_dir="${BASH_SOURCE[0]%/*}"
  [[ "$script_dir" == "${BASH_SOURCE[0]}" ]] && script_dir="."
  local shot_sh="${script_dir}/screenshot-evidence.sh"
  [[ -f "$shot_sh" ]] || return 0
  local ext_path="${PATH}:${BASH%/*}:/usr/bin:/bin" eng="python3"
  has_jq && eng="jq"

  local required
  required="$(QA_ENGINE="$eng" PATH="$ext_path" "$BASH" "$shot_sh" required 2>/dev/null)"
  [[ "$required" == "false" ]] && return 0

  local status valid
  status="$(QA_ENGINE="$eng" PATH="$ext_path" "$BASH" "$shot_sh" status "$run_id" "$crit_id" ${persona:+"$persona"} --no-provenance 2>/dev/null)"
  valid=0
  [[ "$status" =~ \"valid\":([0-9]+) ]] && valid="${BASH_REMATCH[1]}"
  [[ "${valid:-0}" -ge 1 ]] && return 0

  local tsf where hint
  tsf="$(run_dir "$run_id")/toolstream.jsonl"
  if [[ -n "$persona" ]]; then where="evidence/${persona}/${crit_id}"; else where="evidence/${crit_id}"; fi
  hint="take browser_take_screenshot (filename: .qa/runs/${run_id}/${where}/screenshot-after.png; fullPage:true when the asserted content is below the fold), then record it: record-evidence.sh ${run_id} ${crit_id} screenshot --phase after${persona:+ --persona ${persona}}"
  if [[ "$verdict" != "blocked" && -s "$tsf" ]] && PATH="$ext_path" grep -Eq '"tool": ?"[^"]*browser_' "$tsf" 2>/dev/null; then
    echo "SCREENSHOT GATE: refusing ${verdict} for '${crit_id}'${persona:+ (persona ${persona})} — no recorded screenshot under ${where}/ (a ${verdict} is shown to its reader, not only asserted). Fix: ${hint}. Set report.requireScreenshots:false in .qa/config.json only if this driver cannot take screenshots." >&2
    return 1
  fi
  echo "NOTE: ${verdict} for '${crit_id}' has no recorded screenshot — ${hint}. qa-verify degrades a pass without one to confidence: low." >&2
  return 0
}

# ---------------------------------------------------------------------------
# Trusted-verdict gates (0.12.0, Increment 2). Each one only ever REFUSES a
# pass; none can turn a non-pass into a pass or raise confidence. They read
# the run's frozen checklist.json row (checklist_row_for) and, where a gate
# depends on the run profile, .qa/runs/<run-id>/effective-config.json
# (written by scripts/profile.sh; an absent file means profile `full`, which
# adds nothing — 0.11.0 behaviour).
# ---------------------------------------------------------------------------

# row_oracle_facts <row-json> — ONE line: `malformed` when the row's `kind`
# or fixture.expect.oracleSource string holds a control character, else
# `ok<US>kind<US>source` (US = \x1f, which the control-character check keeps
# out of both fields). kind is lowercased ("" when absent / not a string);
# source is "" when absent or null, the string itself, or compact JSON for a
# present non-string value (e.g. `false`), which is never a grounded source.
row_oracle_facts() {
  local row="$1"
  if has_jq; then
    jq -r '
      def ctrl: explode | any(. < 32 or . == 127);
      (if (.kind | type) == "string" then .kind else "" end) as $k
      | (((.fixture? | objects | .expect? | objects) // {}) as $ex
         | if ($ex | has("oracleSource")) then $ex.oracleSource else null end) as $s
      | if ($k | ctrl) or ((($s | type) == "string") and ($s | ctrl)) then "malformed"
        else ["ok", ($k | ascii_downcase),
              (if $s == null then "" elif ($s | type) == "string" then $s else ($s | tojson) end)]
             | join("\u001f")
        end
    ' <<< "$row" 2>/dev/null
  else
    python3 -c '
import json, sys
try:
    r = json.loads(sys.argv[1])
except Exception:
    sys.exit(0)
if not isinstance(r, dict):
    sys.exit(0)
def ctrl(s):
    return any(ord(c) < 32 or ord(c) == 127 for c in s)
k = r.get("kind")
k = k if isinstance(k, str) else ""
fx = r.get("fixture")
ex = fx.get("expect") if isinstance(fx, dict) else None
src = ex.get("oracleSource") if isinstance(ex, dict) else None
if ctrl(k) or (isinstance(src, str) and ctrl(src)):
    print("malformed")
    sys.exit(0)
if src is None:
    s = ""
elif isinstance(src, str):
    s = src
else:
    s = json.dumps(src, separators=(",", ":"), ensure_ascii=False)
low = "".join(chr(ord(c) + 32) if "A" <= c <= "Z" else c for c in k)
print("\x1f".join(["ok", low, s]))
' "$row" 2>/dev/null
  fi
}

# effective_config_get <run-id> <dotted.key> — print the string value at the
# key in the run's effective-config.json, or "" when the file is absent, not
# valid JSON, or the value is missing / not a string.
effective_config_get() {
  local run_id="$1" key="$2" file
  file="$(run_dir "$run_id")/effective-config.json"
  [[ -f "$file" ]] || return 0
  if has_jq; then
    jq -r --arg k "$key" '
      (try getpath($k | split(".")) catch null) | if type == "string" then . else "" end
    ' "$file" 2>/dev/null || true
  else
    python3 -c '
import json, sys
try:
    d = json.load(open(sys.argv[1], encoding="utf-8"))
except Exception:
    sys.exit(0)
for part in sys.argv[2].split("."):
    d = d.get(part) if isinstance(d, dict) else None
print(d if isinstance(d, str) else "")
' "$file" "$key" 2>/dev/null || true
  fi
}

# effective_profile <run-id> — the run's resolved profile; `full` when the
# effective config is absent or names none.
effective_profile() {
  local p
  p="$(effective_config_get "$1" profile)"
  printf '%s\n' "${p:-full}"
}

# gate_oracle <run-id> <crit-id> <confidence> <row-json> — ORACLE GATE (D1/D2). Applies
# to a high-confidence pass whose checklist row carries
# fixture.expect.oracleSource, or (effective profile `ship`) whose kind is
# computed-logic|business-rule. Only `human` and `spec` can ground it; any
# other source, or none, is refused. A low-confidence pass is the honest
# downgrade and is always allowed. No row -> 0.11.0 behaviour. A row whose
# kind or oracleSource holds a control character is refused at any
# confidence (malformed: its fields cannot be read reliably).
gate_oracle() {
  local run_id="$1" crit_id="$2" confidence="$3" checklist_row="$4"
  [[ -z "$checklist_row" ]] && return 0

  local facts tag kind source
  facts="$(row_oracle_facts "$checklist_row")"
  if [[ "$facts" == "malformed" ]]; then
    echo "ORACLE GATE: ${crit_id} malformed checklist row (control character in kind or oracleSource) cannot ground a pass" >&2
    return 1
  fi
  [[ "$confidence" == "high" ]] || return 0
  IFS=$'\x1f' read -r tag kind source <<< "$facts"

  if [[ -z "$source" ]]; then
    case "$kind" in
      computed-logic|business-rule) ;;
      *) return 0 ;;
    esac
    [[ "$(effective_profile "$run_id")" == "ship" ]] || return 0
  fi

  case "$source" in
    human|spec) return 0 ;;
  esac
  echo "ORACLE GATE: ${crit_id} oracleSource=${source:-missing} cannot ground a high-confidence pass (allowed: human, spec)" >&2
  return 1
}

# row_is_mutating <row-json> — print `true`/`false` from mutation-flag.sh
# derive on the plan row (the same agent-untrusted classifier
# required-kinds.sh uses), with gate_required_kinds' ext_path/QA_ENGINE
# discipline so a restricted PATH still finds bash/grep/sort and the engine
# matches checkpoint.sh's own. A derive failure prints `false` (no refusal
# can be grounded on a classifier that did not run).
row_is_mutating() {
  local row="$1" mf_dir mf_eng
  mf_dir="${BASH_SOURCE[0]%/*}"
  [[ "$mf_dir" == "${BASH_SOURCE[0]}" ]] && mf_dir="."
  mf_eng="python3"
  has_jq && mf_eng="jq"
  local out
  out="$(QA_ENGINE="$mf_eng" PATH="${PATH}:${BASH%/*}:/usr/bin:/bin" "$BASH" "${mf_dir}/mutation-flag.sh" derive "$row" 2>/dev/null)" || out="false"
  [[ "$out" == "true" ]] && echo true || echo false
}

# gate_state <crit-id> <kinds-csv> <row-json> — STATE GATE (D3). A pass on a
# mutating row must carry persisted-state evidence: `bake` (read-back) or
# `probe` (captured response) in --kinds. Read-only rows may pass on DOM
# evidence; no row -> 0.11.0 behaviour. --nonui-reason does not bypass it.
gate_state() {
  local crit_id="$1" kinds_csv="$2" checklist_row="$3"
  [[ -z "$checklist_row" ]] && return 0
  [[ "$(row_is_mutating "$checklist_row")" == "true" ]] || return 0

  local -a kinds_arr shown=()
  local k
  IFS=',' read -ra kinds_arr <<< "$kinds_csv"
  # ${a[@]+...}: an empty array is "unbound" under set -u on bash 3.2.
  for k in ${kinds_arr[@]+"${kinds_arr[@]}"}; do
    k="$(trim "$k")"
    [[ -z "$k" ]] && continue
    [[ "$k" == "bake" || "$k" == "probe" ]] && return 0
    shown+=("$k")
  done
  local got
  got="$(IFS=,; echo "${shown[*]+"${shown[*]}"}")"
  echo "STATE GATE: ${crit_id} is mutating; a pass needs bake or probe evidence (got: ${got:-none})" >&2
  return 1
}

# typed_values_text <action-trace.json> — print every value the act TYPED,
# one per line: each step's `text`, `value`, `values` and `fields[].value`
# (browser_type / browser_fill_form / browser_select_option shapes). Only
# typed data is checked — never the record's own metadata (run_id,
# recorded_at, criterion_id, tool names, selectors), which would otherwise
# trip a marker or a date window on every pass.
# A step (or fill_form field) whose target/field/selector/element/name names
# a password, passwd, secret, token, otp or pin field, or whose type /
# inputType is `password`, is skipped: a secret is never handed to the checker.
typed_values_text() {
  local file="$1"
  if has_jq; then
    jq -r '
      def secretname: if type == "string" then
          [ gsub("(?<a>[a-z0-9])(?<b>[A-Z])"; "\(.a) \(.b)") | ascii_downcase
            | splits("[^a-z0-9]+") | select(. != "")
            | select(IN("otp", "pin") or test("password|passwd|secret|token")) ] | length > 0
        else false end;
      def secret: objects
        | ([ .target?, .field?, .selector?, .element?, .name? | secretname ] | any)
          or ([ .type?, .inputType? | strings | ascii_downcase == "password" ] | any);
      [ (.steps // []) | if type == "array" then .[] else empty end | objects
        | select(secret | not)
        | (.text?, .value?, .values?,
           ((.fields? // []) | if type == "array" then .[] else empty end | objects
            | select(secret | not) | .value?)) ]
      | [ .. | strings ] | join("\n")
    ' "$file" 2>/dev/null || true
  else
    python3 -c '
import json, re, sys
try:
    d = json.load(open(sys.argv[1], encoding="utf-8"))
except Exception:
    sys.exit(0)
def low(s):
    return "".join(chr(ord(c) + 32) if "A" <= c <= "Z" else c for c in s)
def secretname(v):
    if not isinstance(v, str):
        return False
    toks = [t for t in re.split(r"[^a-z0-9]+", low(re.sub(r"([a-z0-9])([A-Z])", r"\1 \2", v))) if t]
    return any(t in ("otp", "pin") or re.search(r"password|passwd|secret|token", t) for t in toks)
def secret(o):
    if any(secretname(o.get(k)) for k in ("target", "field", "selector", "element", "name")):
        return True
    return any(isinstance(o.get(k), str) and low(o.get(k)) == "password" for k in ("type", "inputType"))
out = []
def walk(x):
    if isinstance(x, str): out.append(x)
    elif isinstance(x, list):
        for i in x: walk(i)
    elif isinstance(x, dict):
        for i in x.values(): walk(i)
steps = d.get("steps") if isinstance(d, dict) else None
for st in (steps if isinstance(steps, list) else []):
    if not isinstance(st, dict) or secret(st): continue
    for k in ("text", "value", "values"):
        if k in st: walk(st[k])
    fl = st.get("fields")
    for f in (fl if isinstance(fl, list) else []):
        if isinstance(f, dict) and not secret(f) and "value" in f: walk(f["value"])
sys.stdout.write("\n".join(out))
' "$file" 2>/dev/null || true
  fi
}

# dp_check_text <config.json> <text> — run data-policy.sh check (path in
# DP_SH_PATH) on <text> via a mode-600 temp file holding it as one JSON string
# (`@file`), never argv, so typed values do not show in the process list.
# Prints data-policy.sh's stdout and returns its exit code.
# The body runs in its own subshell whose EXIT trap removes the temp file, and
# whose INT/TERM/HUP traps turn an interruption into that exit, so the file is
# gone even when the check is interrupted (kill -9 aside). Traps set in a
# subshell never touch the caller's: an EXIT trap the calling shell installed
# (qa-verify's results file) is neither replaced nor run here. bash 3.2-safe.
dp_check_text() {
  local cfg="$1" text="$2"
  (
    tf=""
    trap 'rm -f "$tf"' EXIT
    trap 'exit 129' HUP
    trap 'exit 130' INT
    trap 'exit 143' TERM
    dp_eng="python3"
    has_jq && dp_eng="jq"
    tf="$(umask 077; mktemp "${TMPDIR:-/tmp}/qa-dp.XXXXXX")" || exit 2
    chmod 600 "$tf"
    if has_jq; then
      printf '%s' "$text" | jq -Rs . > "$tf"
    else
      printf '%s' "$text" | python3 -c 'import json,sys; sys.stdout.write(json.dumps(sys.stdin.read(), ensure_ascii=False))' > "$tf"
    fi
    rc=0
    out="$(QA_ENGINE="$dp_eng" PATH="${PATH}:${BASH%/*}:/usr/bin:/bin" "$BASH" "$DP_SH_PATH" check "$cfg" "@${tf}" 2>/dev/null)" || rc=$?
    printf '%s' "$out"
    exit "$rc"
  )
}

# gate_data_policy <run-id> <crit-id> <persona> <row-json> — DATA POLICY GATE
# (D4). Only when the effective config sets gates.dataPolicy == "enforce": on
# a pass of a mutating row, the typed values in its action-trace.json must
# pass scripts/data-policy.sh check (resolved relative to the engine root)
# against the effective config. input-validation rows type invalid values on
# purpose, so their date-window / email-domain violations are ignored; a
# forbidden marker still refuses. An older install without data-policy.sh
# gets a NOTE, never a refusal. At most the first 3 violations are listed.
gate_data_policy() {
  local run_id="$1" crit_id="$2" persona="$3" checklist_row="$4"
  [[ -z "$checklist_row" ]] && return 0
  [[ "$(effective_config_get "$run_id" gates.dataPolicy)" == "enforce" ]] || return 0
  [[ "$(row_is_mutating "$checklist_row")" == "true" ]] || return 0

  local trace
  if [[ -n "$persona" ]]; then
    trace="$(run_dir "$run_id")/evidence/${persona}/${crit_id}/action-trace.json"
  else
    trace="$(run_dir "$run_id")/evidence/${crit_id}/action-trace.json"
  fi
  [[ -f "$trace" ]] || return 0

  local dp_dir dp_sh
  dp_dir="${BASH_SOURCE[0]%/*}"
  [[ "$dp_dir" == "${BASH_SOURCE[0]}" ]] && dp_dir="."
  dp_sh="${dp_dir}/../../../scripts/data-policy.sh"
  if [[ ! -f "$dp_sh" ]]; then
    echo "NOTE: data policy not checked for '${crit_id}' — scripts/data-policy.sh not found (older install); update the engine to enforce gates.dataPolicy." >&2
    return 0
  fi

  local text
  text="$(typed_values_text "$trace")"
  [[ -z "$text" ]] && return 0

  local out rc
  out="$(DP_SH_PATH="$dp_sh" dp_check_text "$(run_dir "$run_id")/effective-config.json" "$text")"
  rc=$?
  [[ "$rc" -eq 0 ]] && return 0
  if [[ "$rc" -ne 1 ]]; then
    echo "DATA POLICY GATE: ${crit_id} typed data could not be checked against dataPolicy (data-policy.sh exit ${rc}; check effective-config.json)" >&2
    return 1
  fi

  local pairs
  if has_jq; then
    pairs="$(jq -r '.violations[]? | "\(.rule)=\(.match)"' <<< "$out" 2>/dev/null)"
  else
    pairs="$(python3 -c '
import json, sys
for v in json.loads(sys.argv[1]).get("violations", []):
    print("%s=%s" % (v.get("rule"), v.get("match")))
' "$out" 2>/dev/null)"
  fi

  local facts tag kind source
  facts="$(row_oracle_facts "$checklist_row")"
  kind=""
  [[ "$facts" == ok* ]] && IFS=$'\x1f' read -r tag kind source <<< "$facts"

  local -a shown=()
  local line
  while IFS= read -r line; do
    [[ -z "$line" ]] && continue
    if [[ "$kind" == "input-validation" ]]; then
      case "$line" in
        date-window=*|email-domain=*) continue ;;
      esac
    fi
    shown+=("$line")
    [[ "${#shown[@]}" -ge 3 ]] && break
  done <<< "$pairs"
  [[ "${#shown[@]}" -eq 0 ]] && return 0

  local listed="${shown[0]}" i
  for (( i = 1; i < ${#shown[@]}; i++ )); do listed+=", ${shown[$i]}"; done
  echo "DATA POLICY GATE: ${crit_id} typed data violates dataPolicy: ${listed}" >&2
  return 1
}

cmd_upsert() {
  local run_id="$1" crit_id="$2" verdict="$3"
  shift 3

  # Fix 28: reject a path-traversal run-id/criterion-id BEFORE it can reach
  # run_dir()/gate_pass()'s path building.
  validate_token "$run_id" "run-id"
  validate_token "$crit_id" "criterion-id"

  local confidence="high"
  local phase="verify"
  local last_action=""
  local evidence_refs="[]"
  local bug_ref=""
  local kinds_csv=""
  local persona=""
  local nonui_reason=""

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --confidence)   confidence="$2";    shift 2 ;;
      --phase)        phase="$2";         shift 2 ;;
      --last-action)  last_action="$2";   shift 2 ;;
      --nonui-reason) nonui_reason="$2";  shift 2 ;;
      --evidence-refs)
        # Accept comma-separated paths or a raw JSON array. Both paths now
        # go through a PROPER encoder/validator (Fix 27) instead of the old
        # hand-rolled awk string-concat, which produced invalid JSON (and a
        # silent jq/python3 divergence) on any value containing a `"`/`\`.
        if [[ "$2" == \[* ]]; then
          validate_json_string "$2" "--evidence-refs"
          evidence_refs="$2"
        else
          evidence_refs="$(csv_to_json_array "$2")"
        fi
        shift 2 ;;
      --bug-ref)      bug_ref="$2";       shift 2 ;;
      --kinds)        kinds_csv="$2";     shift 2 ;;
      --persona)      persona="$2";       shift 2 ;;
      *) die "Unknown option: $1" ;;
    esac
  done

  # Fix 28: reject a path-traversal persona BEFORE it can reach gate_pass()'s
  # persona-scoped path building. Empty persona ("" / omitted) is fine —
  # that's the back-compat no-persona case.
  [[ -n "$persona" ]] && validate_token "$persona" "--persona"

  # A logged --nonui-reason is a tool-limitation opt-out (F4/§2E): the
  # UI-impossibility is disclosed, not proven equivalent, so confidence is
  # FORCED low regardless of any --confidence the caller passed — this is
  # what makes criterion_has_nonui_reason's downstream --allow-nonui widening
  # of the human-action gate safe to grant.
  [[ -n "$nonui_reason" ]] && confidence="low"

  # Validate verdict
  case "$verdict" in
    pass|fail|blocked|deferred|error) ;;
    *) die "Invalid verdict '${verdict}'. Must be: pass | fail | blocked | deferred | error" ;;
  esac

  # Validate confidence
  case "$confidence" in
    high|low) ;;
    *) die "Invalid confidence '${confidence}'. Must be: high | low" ;;
  esac

  # Record-time identity guard (0.11.0, ADR-0029) — BEFORE any gate runs and
  # before anything is appended: a criterion-id with whitespace (a shell loop
  # that joined several ids), an id outside the run's frozen plan, a persona
  # the plan never named for this criterion, or a verdict whose identity
  # differs from the criterion's open criterion_started is refused here,
  # because none of them can be corrected once journaled. plan-guard.sh is
  # the single implementation (journal-emit.sh started calls it too); a run
  # with no plan keeps the legacy behaviour for rules 2-3.
  local pg_script_dir="${BASH_SOURCE[0]%/*}"
  [[ "$pg_script_dir" == "${BASH_SOURCE[0]}" ]] && pg_script_dir="."
  local pg_eng="python3"
  has_jq && pg_eng="jq"
  local pg_scenario="__shared__"
  [[ -n "$persona" ]] && pg_scenario="$persona"
  local pg_msg
  if ! pg_msg="$(QA_BASE="$QA_BASE" QA_ENGINE="$pg_eng" PATH="${PATH}:${BASH%/*}:/usr/bin:/bin" \
        "$BASH" "${pg_script_dir}/plan-guard.sh" check "$run_id" "$crit_id" "$pg_scenario" "$persona" --for verdict 2>&1)"; then
    die "${pg_msg}"
  fi

  # A fail/error should carry a bug-log ref (the bug-log entry is where the suspected
  # layer FE|route|service|migration|DB lives). Not mandatory — that would break
  # characterization — but surface a visible nudge, mirroring the un-gated-pass NOTE.
  if [[ "$verdict" == "fail" || "$verdict" == "error" ]] && [[ -z "$bug_ref" ]]; then
    echo "NOTE: ${verdict} recorded for '${crit_id}' with no --bug-ref — the bug-log entry is where the suspected layer (FE|route|service|migration|DB) is recorded; add one for a complete failure trail." >&2
  fi

  local kinds_json="[]"
  if [[ -n "$kinds_csv" ]]; then
    kinds_json="$(csv_to_json_array "$kinds_csv")"
  fi

  # The evidence gate: only `pass` is gated; non-pass verdicts (fail|blocked|
  # deferred|error) are exempt regardless of --kinds. Absent --kinds on a
  # pass is back-compat (untagged criteria) but un-gated — note it and move on.
  if [[ "$verdict" == "pass" ]]; then
    # Plan H1 Task 3 (#2 binding): re-derive against checklist.json BEFORE
    # the artifact checks below (a dropped required kind fails fast) and
    # BEFORE the un-gated "--kinds omitted" note (a checklist.json-tracked
    # criterion with a non-empty derivation must reject, not slide into the
    # un-gated note, when --kinds is omitted entirely).
    gate_required_kinds "$run_id" "$crit_id" "$kinds_csv" || exit 1

    # 0.12.0 trusted-verdict gates — each refuses a pass that is not grounded.
    # The row is read once more here with stderr dropped: gate_required_kinds
    # above already printed any duplicate-id note for it.
    local pass_row
    pass_row="$(checklist_row_for "$run_id" "$crit_id" 2>/dev/null)"
    gate_oracle "$run_id" "$crit_id" "$confidence" "$pass_row" || exit 1
    gate_state "$crit_id" "$kinds_csv" "$pass_row" || exit 1

    if [[ -z "$kinds_csv" ]]; then
      echo "NOTE: pass recorded for criterion '${crit_id}' with no --kinds specified — evidence gate not enforced (un-gated)." >&2
    else
      gate_pass "$run_id" "$crit_id" "$kinds_csv" "$persona" "$nonui_reason" || exit 1
    fi

    # After gate_pass, so the action-trace it reads is already validated.
    gate_data_policy "$run_id" "$crit_id" "$persona" "$pass_row" || exit 1
  fi

  # The screenshot gate (0.10.0, ADR-0028): a pass or fail must be SEEN.
  if [[ "$verdict" == "pass" || "$verdict" == "fail" || "$verdict" == "blocked" ]]; then
    gate_screenshot "$run_id" "$crit_id" "$verdict" "$persona" || exit 1
  fi

  if ! has_jq && ! has_py; then
    die "checkpoint.sh needs either 'jq' or 'python3' to update JSON safely; neither was found on PATH."
  fi

  local file
  file="$(checkpoint_file "$run_id")"

  # Guard: a PRE-EXISTING checkpoint.json that isn't valid JSON blocks the
  # write with the same "processing failure, nothing new written" symptom
  # the old in-place jq upsert had (Fix 27/2728) — even though the fold path
  # below never actually READS this file (checkpoint.json is now a pure
  # projection of the journal, so a stale/corrupt one would otherwise just
  # get silently overwritten), that silent self-heal would be a surprising,
  # undocumented behavior change from a characterization standpoint. Fail
  # loudly instead; repair/remove the file is the caller's job.
  if [[ -f "$file" ]] && ! json_is_valid "$file"; then
    die "Existing checkpoint file '${file}' is not valid JSON — refusing to update it. Repair or remove the file before retrying."
  fi

  # Locate journal.sh/fold.sh relative to this script WITHOUT the external
  # `dirname` command (pure bash parameter expansion) — this path is taken
  # on every upsert, including the characterization suite's restricted-PATH
  # python3-fallback sub-cases, whose fakebin only symlinks the handful of
  # tools checkpoint.sh's OWN documented dependencies need.
  local script_dir="${BASH_SOURCE[0]%/*}"
  [[ "$script_dir" == "${BASH_SOURCE[0]}" ]] && script_dir="."
  local journal_sh="${script_dir}/journal.sh"
  local fold_sh="${script_dir}/fold.sh"

  # journal.sh/fold.sh need a few more coreutils (mv, rm, dirname, mktemp,
  # grep) plus `bash` itself (fold.sh shells out to journal.sh as a
  # subprocess — see fold.sh's own header comment for why it can't source
  # it) than checkpoint.sh's fakebin sub-cases symlink. Append (never
  # prepend) the real bash binary's own directory as a PATH fallback for
  # JUST these subprocess calls: prepending would shadow a deliberately
  # placed fake tool (e.g. the mv-guard characterization case's failing
  # `mv`), but appending only fills gaps the fakebin left open, and is
  # scoped to this one command (not exported), so checkpoint.sh's OWN
  # has_jq/has_py elsewhere in this file still see the fakebin's restricted
  # PATH untouched.
  local ext_path="${PATH}:${BASH%/*}:/usr/bin:/bin"

  # ${BASH%/*} is almost always /usr/bin, which ALSO holds jq — so the
  # PATH-append above can re-expose a jq the characterization suite's
  # fakebin deliberately hid, silently defeating the fakebin's intent to
  # force journal.sh/fold.sh onto their python3 fallback. Rather than try
  # to curate a jq-less PATH (fragile), tell those subprocesses EXPLICITLY
  # which engine to use, decided from checkpoint.sh's OWN has_jq reading
  # the real, unaugmented PATH — so the leaked jq on ext_path never matters.
  # Scoped to just these calls (not exported globally).
  local eng="python3"
  has_jq && eng="jq"

  local journal_path="${QA_BASE}/${run_id}/journal.ndjson"
  if [[ ! -s "$journal_path" ]]; then
    local run_started_event
    run_started_event="$(build_run_started_event "$run_id")"
    QA_ENGINE="$eng" PATH="$ext_path" "$BASH" "$journal_sh" append "$run_id" "$run_started_event" \
      || die "Failed to append the run_started event to the journal for run '${run_id}'."
    write_latest "$run_id"
  fi

  # Task 7 — the capture-channel canary, behind its own once-guard (see
  # capture_probed_exists' header for why the guard is a scan rather than a
  # bare journal-emptiness test, and why this cannot live in the agent's
  # Phase 0 pre-flight). `channel: none` is an honest degrade, never an
  # error — it is the input to the run-level UNVERIFIED status.
  if ! capture_probed_exists "$run_id"; then
    local capture_channel capture_probed_event
    capture_channel="$(detect_capture_channel "$run_id")"
    capture_probed_event="$(build_capture_probed_event "$capture_channel")"
    QA_ENGINE="$eng" PATH="$ext_path" "$BASH" "$journal_sh" append "$run_id" "$capture_probed_event" \
      || die "Failed to append the capture_probed event to the journal for run '${run_id}'."
  fi

  local phase_event
  phase_event="$(build_phase_entered_event "$phase")"
  QA_ENGINE="$eng" PATH="$ext_path" "$BASH" "$journal_sh" append "$run_id" "$phase_event" \
    || die "Failed to append the phase_entered event to the journal for run '${run_id}'."

  local verdict_event
  verdict_event="$(build_criterion_verdict_event "$crit_id" "$verdict" "$confidence" \
                    "$last_action" "$evidence_refs" "$bug_ref" "$kinds_json" "$persona" "$nonui_reason")"
  QA_ENGINE="$eng" PATH="$ext_path" "$BASH" "$journal_sh" append "$run_id" "$verdict_event" \
    || die "Failed to append the criterion_verdict event to the journal for run '${run_id}'."

  QA_ENGINE="$eng" PATH="$ext_path" "$BASH" "$fold_sh" "$run_id" >/dev/null \
    || die "Failed to fold the journal into checkpoint.json for run '${run_id}'."

  if [[ -n "$persona" ]]; then
    echo "Checkpointed: run=${run_id} criterion=${crit_id} persona=${persona} verdict=${verdict} confidence=${confidence}"
  else
    echo "Checkpointed: run=${run_id} criterion=${crit_id} verdict=${verdict} confidence=${confidence}"
  fi
}

# ---------------------------------------------------------------------------
# entry point
# ---------------------------------------------------------------------------

main() {
  [[ $# -lt 1 ]] && die "Usage: checkpoint.sh <run-id> <criterion-id> <verdict> [options]\n       checkpoint.sh --resume <run-id>\n       checkpoint.sh --list <run-id>"

  case "$1" in
    --resume)
      [[ $# -lt 2 ]] && die "--resume requires <run-id>"
      cmd_resume "$2"
      ;;
    --list)
      [[ $# -lt 2 ]] && die "--list requires <run-id>"
      cmd_list "$2"
      ;;
    -*)
      die "Unknown flag: $1"
      ;;
    *)
      [[ $# -lt 3 ]] && die "Upsert mode requires: <run-id> <criterion-id> <verdict>"
      cmd_upsert "$@"
      ;;
  esac
}

main "$@"
