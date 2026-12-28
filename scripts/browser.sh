#!/usr/bin/env bash
# browser.sh — the browser driver command (ADR-0038). Every browser act of a run on agent-browser goes
# through here, under the engine's own capability names (browser_navigate, browser_click, ...).
#
# USAGE
#   browser.sh <capability> [json | -] [--lane <name>]     '-' reads the JSON from stdin
#   --run <run-id>   the run this command is for. Give it whenever more than one run can be under way;
#                    without it, the run this session journaled last, else the last one started
#   browser.sh open-session [--state <storageState.json>] [--headed] [--attach] [--lane <name>]
#                                            --headed: a window the person can see; --attach: the open browser
#                                            a drivers[] entry points to (used without asking when it is the first)
#   browser.sh save-state --out <file> [--lane <name>]
#   browser.sh session-log [--lane <name>]                 write the independent step log, print its path and count
#   browser.sh close-run                                   close every session this run opened, and no other
#   browser.sh driver                                      print the resolved driver
#   browser.sh ensure                                      install what the configured driver is missing
#
# Arguments use the Playwright MCP names (target, element, text, function, url, ...). A target is a
# snapshot ref (e5 or @e5) or a CSS selector. Secrets: give textEnv/valueEnv (an environment variable
# name) or textFile/valueFile (a file that holds only the value) instead of text/value. Text that comes
# through '-' is masked in the record as well.
#
# EXIT 0 done · 1 the act failed · 2 refused by a rule or a gate · 3 no free session slot · 4 driver unavailable
#
# DEPENDENCIES: node; the hooks it calls need jq or python3.
set -u
DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
command -v node >/dev/null 2>&1 || { echo "browser.sh: Node.js (node) is needed to drive the browser." >&2; exit 4; }
exec node "$DIR/browser/cli.js" "$@"
