#!/usr/bin/env bash
# scripts/copy-runtime.sh <dest> [--remove] [--own-folder] — put the engine's runtime files beside an
# installed skills/ folder, so <dest>/skills/<skill>/../../scripts/... resolves as it does in the plugin.
# The work and its rules are in copy-runtime.js.
#
# EXIT 0 done · 1 something could not be done (it says what) · 2 usage. DEPENDENCIES: bash, node.
command -v node >/dev/null 2>&1 || { echo "copy-runtime: node is needed (22 or newer; the browser driver needs it too)" >&2; exit 1; }
exec node "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/copy-runtime.js" "$@"
