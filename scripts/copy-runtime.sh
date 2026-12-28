#!/usr/bin/env bash
# scripts/copy-runtime.sh <dest> [--remove] — put the engine's runtime files beside an installed
# skills/ folder, so <dest>/skills/<skill>/../../scripts/... resolves as it does in the plugin.
#
# Copied to <dest>: scripts/ (without the build, test, CI and install files), adapters/census/,
# harness-profiles.json and .qa/config.json.example. New runtime scripts ship without a change here.
#
# <dest> can be a folder the user also keeps files in (~/.claude). A file of the same name that this
# script did not write is moved to <name>.bak-qa-e2e-pilot first, and --remove puts it back. The files
# written are listed in <dest>/scripts/.qa-e2e-pilot-files; --remove deletes only those.
#
# EXIT 0 done · 1 a copy failed · 2 usage. DEPENDENCIES: bash, coreutils, find, grep.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DEST="${1:-}"; MODE="${2:-}"
[[ -n "$DEST" && ( -z "$MODE" || "$MODE" == "--remove" ) ]] || { echo "usage: copy-runtime.sh <dest> [--remove]" >&2; exit 2; }
LIST="$DEST/scripts/.qa-e2e-pilot-files"
BAK=".bak-qa-e2e-pilot"

# Not needed to run QA in a project.
is_dev_only() {
  case "$1" in
    scripts/tests/*|scripts/build-adapter.sh|scripts/validate-adapters.sh|scripts/run-engine-ci.sh) return 0 ;;
    scripts/check-suite-coverage.sh|scripts/install.sh|scripts/copy-runtime.sh|scripts/skills.json) return 0 ;;
  esac
  return 1
}

if [[ "$MODE" == "--remove" ]]; then
  [[ -f "$LIST" ]] || exit 0
  while IFS= read -r rel; do
    [[ -n "$rel" ]] || continue
    rm -f "$DEST/$rel"
    if [[ -e "$DEST/$rel$BAK" ]]; then mv "$DEST/$rel$BAK" "$DEST/$rel"; fi
  done < "$LIST"
  rm -f "$LIST"
  for d in scripts/browser scripts adapters/census adapters .qa; do rmdir "$DEST/$d" 2>/dev/null || true; done   # empty ones only
  echo "removed the engine's runtime files from $DEST"
  exit 0
fi

if [[ -d "$DEST" && "$DEST" -ef "$ROOT" ]]; then echo "copy-runtime: $DEST is the engine itself" >&2; exit 2; fi
mkdir -p "$DEST/scripts"
OLD="$(cat "$LIST" 2>/dev/null || true)"
NEW=""
while IFS= read -r rel; do
  if is_dev_only "$rel"; then continue; fi
  to="$DEST/$rel"
  mkdir -p "$(dirname "$to")"
  if [[ -e "$to" || -L "$to" ]]; then
    if grep -qxF -- "$rel" <<< "$OLD" || cmp -s "$ROOT/$rel" "$to"; then rm -f "$to"
    else mv "$to" "$to$BAK"; echo "kept your $to as $to$BAK"; fi
  fi
  cp -p "$ROOT/$rel" "$to"
  NEW+="$rel"$'\n'
done < <(cd "$ROOT" && find scripts adapters/census harness-profiles.json .qa/config.json.example -type f | LC_ALL=C sort)

# Files an earlier version installed and this one no longer has.
while IFS= read -r rel; do
  if [[ -n "$rel" ]] && ! grep -qxF -- "$rel" <<< "$NEW"; then rm -f "$DEST/$rel"; fi
done <<< "$OLD"
printf '%s' "$NEW" > "$LIST"
echo "runtime scripts placed under $DEST/scripts"
