# shellcheck shell=bash
# run-owner.sh — which run does a call belong to? (sourced, bash 3.2, no jq/python/node)
#
# .qa/runs/latest names the run that was STARTED last. With two runs at the same time that is the wrong
# one for half of the calls. So <runs>/.callers/ remembers who works on which run:
#   s-<session>           the run this Claude Code session journaled or resumed last (journal.sh,
#                         qa-resume.sh; the shell knows the session as CLAUDE_CODE_SESSION_ID)
#   a-<session>-<agent>   the run that a subagent, or "main", named in an engine command. Subagents share
#                         the session id, and only hooks are told the agent id, so capture-hook.sh binds it
#   p-<session>           the runs that used the session's Playwright server, one line for each change. Its
#                         subagents share that server and so one page: see owner_page_taken_by
#   n-<session>           this session was told that its calls belong to no run
# Without a session id (Codex, Pi, opencode) `latest` is used as before, and browser.sh takes --run.
#
# Callers set QA_BASE. Nothing here fails a caller: an id that is not a simple token counts as absent.

owner_token() { case "$1" in ''|-*|*[!A-Za-z0-9_-]*) return 1 ;; esac; }
owner_run_id() { case "$1" in ''|-*|.|..|*..*|*/*|*\\*|*[[:space:]]*) return 1 ;; esac; }
owner_read() { local v=""; [[ -f "$1" ]] && IFS= read -r v < "$1"; owner_run_id "$v" && printf '%s' "$v"; }
owner_write() { # <file> <run>: whole or not at all, and only on a change
  [[ "$(owner_read "$1")" == "$2" ]] && return 0
  mkdir -p "${1%/*}" 2>/dev/null && printf '%s\n' "$2" > "$1.$$" 2>/dev/null && mv -f "$1.$$" "$1" 2>/dev/null
  return 0
}

# The session that runs this script goes on with <run>.
owner_session() {
  owner_token "${CLAUDE_CODE_SESSION_ID:-}" && owner_run_id "$1" || return 0
  owner_write "${QA_BASE}/.callers/s-${CLAUDE_CODE_SESSION_ID}" "$1"
}

# <session> <agent> <command>: an engine command that names exactly one existing run binds its caller.
owner_bind() {
  local sid="$1" agent="${2:-main}" cmd="$3" d r found=""
  owner_token "$sid" && owner_token "$agent" || return 0
  case "$cmd" in *checkpoint.sh*|*journal-emit.sh*|*journal.sh*|*qa-resume.sh*|*browser.sh*) ;; *) return 0 ;; esac
  for d in "${QA_BASE}"/*/; do
    r="${d%/}"; r="${r##*/}"
    owner_run_id "$r" || continue
    case " $cmd " in *[!A-Za-z0-9._-]"$r"[!A-Za-z0-9._-]*) ;; *) continue ;; esac
    [[ -n "$found" ]] && return 0
    found="$r"
  done
  [[ -n "$found" ]] && owner_write "${QA_BASE}/.callers/a-${sid}-${agent}" "$found"
  return 0
}

# <session> <agent>: prints the run, or nothing. Returns 3 when the call belongs to no run that is known,
# although there is one: another session's, or one of several subagents'.
owner_resolve() {
  local sid="$1" agent="$2" dir="${QA_BASE}/.callers" run latest f one="" other
  latest="$(owner_read "${QA_BASE}/latest")"
  owner_token "$sid" || { printf '%s' "$latest"; return 0; }
  if owner_token "$agent"; then
    run="$(owner_read "${dir}/a-${sid}-${agent}")"; [[ -n "$run" ]] && { printf '%s' "$run"; return 0; }
  fi
  run="$(owner_read "${dir}/a-${sid}-main")"      # a helper of the main conversation works on its run
  [[ -n "$run" ]] && { printf '%s' "$run"; return 0; }
  for f in "${dir}/a-${sid}-"*; do
    other="$(owner_read "$f")"; [[ -z "$other" ]] && continue
    [[ -n "$one" && "$one" != "$other" ]] && return 3
    one="$other"
  done
  run="$(owner_read "${dir}/s-${sid}")"; [[ -n "$run" ]] && { printf '%s' "$run"; return 0; }
  if [[ -n "$latest" ]]; then
    for f in "${dir}"/s-*; do [[ "$(owner_read "$f")" == "$latest" ]] && return 3; done
  fi
  printf '%s' "$latest"
}

# A Playwright call of <run> was made in <session>.
owner_page_used() {
  owner_token "$1" && owner_run_id "$2" || return 0
  local f="${QA_BASE}/.callers/p-$1"
  [[ "$(tail -n 1 "$f" 2>/dev/null)" == "$2" ]] && return 0
  mkdir -p "${f%/*}" 2>/dev/null && printf '%s\n' "$2" >> "$f" 2>/dev/null
  return 0
}
# <session> <run>: prints the run that has taken the page since <run> last used it. A run that is new on
# the server opens its own page first, so it is let in; one that comes back would act in the other's page.
owner_page_taken_by() {
  owner_token "$1" && owner_run_id "$2" || return 0
  local f="${QA_BASE}/.callers/p-$1" last
  [[ -f "$f" ]] || return 0
  last="$(tail -n 1 "$f" 2>/dev/null)"
  [[ "$last" != "$2" ]] && grep -Fxq -- "$2" "$f" 2>/dev/null && printf '%s' "$last"
  return 0
}
# qa-resume.sh: the page is this run's again.
owner_page_resumed() {
  local f="${QA_BASE}/.callers/p-${CLAUDE_CODE_SESSION_ID:-}"
  [[ -f "$f" ]] && owner_page_used "${CLAUDE_CODE_SESSION_ID:-}" "$1"
  return 0
}
