#!/usr/bin/env bash
# One command to gate the ENGINE's self-contained test suites. THIS list is the single source of
# truth — CI (.github/workflows/adapters.yml) calls this script, so adding a suite here enrolls it,
# and developers get a one-command local gate. Mirrors qa-kit/scripts/run-qakit-ci.sh.
#
# A blanket tests/*/run.sh glob is NOT used: some suites need a live browser/app. Enrolled below =
# every non-qa-kit suite that passes standalone under `timeout 90`. (The qa-kit suites are gated
# separately by qa-kit/scripts/run-qakit-ci.sh.) All 67 self-contained engine suites are enrolled —
# rebake + qa-reconcile were RED on main@147e5a9 (their act_intent/act_committed emissions predated
# the FSM guard's criterion_started requirement) and were fixed in the audit-remediation branch.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SUITES=(
  action-trace bash32-safety block-hook bug-log capture-hook checkpoint classify-finding cost-summary critic-coverage detect-stack
  find-spec-kit findings-ledger fold frontier
  index-routes init-config installers interaction-ux journal journal-emit journal-merge known-defects memory-sync mutation-flag persona-identity
  portability preflight provenance qa-ci-verify qa-reconcile qa-resume qa-verify qa-verify-phase rebake render-report screenshots
  required-kinds resume-idempotency resume-supersession session-preflight session-to-toolstream skill-gate-consistency
  state-machine toolstream skillopt-pilot
  ux-adjudicate ux-conventions ux-detectors ux-sweep validate-adapters validate-checklist-json vision-binding
  write-persona-config
  census-adapters census-merge profile journeys data-policy checklist-ship-schema crawl-safety
  gate-oracle gate-state gate-data-policy verify-ship-gates ship-summary bug-export adjudication
  qa-dashboard
  browser-config browser-install browser-driver browser-secrets browser-live run-owner
)

# SELF-CHECK on the enrolment surface itself. `scripts/check-suite-coverage.sh` already catches a
# suite enrolled NOWHERE (set difference against tests/<name>/), but it reads this array into a
# python SET, so a name listed TWICE is structurally invisible to it — the suite then runs twice and
# the array reads fuller than it is. This guard is that blind spot, checked before any suite runs.
dupes="$(printf '%s\n' "${SUITES[@]}" | sort | uniq -d | tr '\n' ' ')"
if [ -n "${dupes% }" ]; then
  echo "run-engine-ci: DUPLICATE entries in SUITES: ${dupes% }" >&2
  exit 2
fi
# Each suite is self-contained and finishes in seconds; the 120s cap is a hang
# backstop (a runaway suite fails CI loudly with exit 124 instead of stalling the
# job until its global timeout). `timeout` is coreutils, present on the runner.
for d in "${SUITES[@]}"; do
  echo "== tests/$d =="
  timeout 120 bash "$ROOT/tests/$d/run.sh" || {
    rc=$?; [ "$rc" -eq 124 ] && echo "TIMEOUT: tests/$d exceeded 120s" >&2; exit "$rc";
  }
done
echo "run-engine-ci: all green"
