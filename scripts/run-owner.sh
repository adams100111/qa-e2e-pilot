# shellcheck shell=bash
# run-owner.sh — which run does a call belong to? (sourced, bash 3.2, no jq/python/node)
#
# .qa/runs/latest names the run that was STARTED last. With two runs at the same time that is the wrong
# one for half of the calls. So <runs>/.callers/ remembers who works on which run:
#   s-<session>           the run this Claude Code session journaled or resumed last (journal.sh,
#                         qa-resume.sh; the shell knows the session as CLAUDE_CODE_SESSION_ID). Its time
#                         is the session's last sign of life
#   j-<session>           the same, one line for each time
#   a-<session>-<agent>   the run of a subagent, or of "main". Subagents share the session id, and only hooks
#                         are told the agent id. So the hooks look at which run a shell command journaled:
#                         block-hook.sh notes the length of j- before it (o-), capture-hook.sh reads what
#                         was added. The command's text does not matter, it can hold the run in a variable
#   p-<session>           the runs that used the session's Playwright server, one line for each change. Its
#                         subagents share that server and so one page: see owner_page_taken_by
#   n-<session>           this session was told that its calls belong to no run
# session-end-hook.sh removes them when the session ends, also by /clear.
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
  local d="${QA_BASE}/.callers"
  mkdir -p "$d" 2>/dev/null && printf '%s\n' "$1" >> "$d/j-${CLAUDE_CODE_SESSION_ID}" 2>/dev/null
  owner_write "$d/s-${CLAUDE_CODE_SESSION_ID}" "$1"
}
owner_is_engine() { case "$1" in *checkpoint.sh*|*journal*.sh*|*qa-resume.sh*) return 0 ;; *) return 1 ;; esac; }
owner_lines() { local n=0; [[ -f "$1" ]] && n="$(wc -l < "$1" 2>/dev/null)"; printf '%s' "$(( ${n:-0} ))"; }

# <session> <agent>, before and after a shell command of that caller that uses the engine's journal.
owner_before() {
  owner_token "$1" && owner_token "${2:-main}" || return 0
  mkdir -p "${QA_BASE}/.callers" 2>/dev/null && owner_lines "${QA_BASE}/.callers/j-$1" > "${QA_BASE}/.callers/o-$1-${2:-main}" 2>/dev/null
  return 0
}
owner_bind() { # <session> <agent> <command>
  local agent="${2:-main}" d="${QA_BASE}/.callers" from="" added one r named=""
  owner_token "$1" && owner_token "$agent" && [[ -f "$d/o-$1-${agent}" ]] || return 0
  IFS= read -r from < "$d/o-$1-${agent}"; rm -f "$d/o-$1-${agent}"
  case "$from" in ''|*[!0-9]*) return 0 ;; esac
  added="$(tail -n "+$((from + 1))" "$d/j-$1" 2>/dev/null | sort -u)"
  [[ -z "$added" ]] && return 0
  one="$added"
  if [[ "$added" == *$'\n'* ]]; then              # another subagent journaled meanwhile: only the text can tell
    while IFS= read -r r; do
      case " $3 " in *[!A-Za-z0-9._-]"$r"[!A-Za-z0-9._-]*) [[ -n "$named" ]] && return 0; named="$r" ;; esac
    done <<< "$added"
    one="$named"
  fi
  owner_run_id "$one" && owner_write "$d/a-$1-${agent}" "$one"
  return 0
}

# A session keeps its run while it shows signs of life; one that is gone without an end does not.
owner_alive() { [[ -n "$(find "$1" -mmin -120 2>/dev/null)" ]]; }
owner_run_of() { local r; r="$(owner_read "$1")"; [[ -n "$r" && -d "${QA_BASE}/${r}" ]] && printf '%s' "$r"; return 0; }

# <session> <agent>: prints the run, or nothing. Returns 3 when the only run there is belongs to another
# session that is at work.
owner_resolve() {
  local sid="$1" agent="${2:-main}" d="${QA_BASE}/.callers" run latest f
  latest="$(owner_read "${QA_BASE}/latest")"
  owner_token "$sid" || { printf '%s' "$latest"; return 0; }
  if [[ -f "$d/s-${sid}" ]]; then
    # its own; for a helper that has none, the run of the main conversation; else the session's last one
    owner_token "$agent" && run="$(owner_run_of "$d/a-${sid}-${agent}")" || run=""
    [[ -z "$run" ]] && run="$(owner_run_of "$d/a-${sid}-main")"
    [[ -z "$run" ]] && run="$(owner_run_of "$d/s-${sid}")"
    printf '%s' "$run"; return 0
  fi
  if [[ -n "$latest" ]]; then
    for f in "$d"/s-*; do [[ "$(owner_read "$f")" == "$latest" ]] && owner_alive "$f" && return 3; done
  fi
  printf '%s' "$latest"
}
owner_seen() { owner_token "$1" && [[ -f "${QA_BASE}/.callers/s-$1" ]] && touch "${QA_BASE}/.callers/s-$1" 2>/dev/null; return 0; }
owner_end() { # <session>
  owner_token "$1" || return 0
  local d="${QA_BASE}/.callers"
  rm -f "$d/s-$1" "$d/j-$1" "$d/p-$1" "$d/n-$1" "$d/a-$1-"* "$d/o-$1-"* 2>/dev/null
  return 0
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
