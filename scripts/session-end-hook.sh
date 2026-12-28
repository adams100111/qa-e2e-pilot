#!/usr/bin/env bash
# session-end-hook.sh — SessionEnd hook: a session that ends, also by /clear, no longer holds its QA run,
# so the next session can go on with it (run-owner.sh). Never fails the harness.
QA_BASE=".qa/runs"
[[ -d "${QA_BASE}/.callers" ]] || exit 0
input="$(cat 2>/dev/null)"
# the id is a simple token, so no JSON tool is needed; the hook has 1.5 seconds
[[ "$input" =~ \"session_id\"[[:space:]]*:[[:space:]]*\"([A-Za-z0-9_-]+)\" ]] || exit 0
# shellcheck source=/dev/null
. "${BASH_SOURCE[0]%/*}/run-owner.sh" 2>/dev/null && owner_end "${BASH_REMATCH[1]}"
exit 0
