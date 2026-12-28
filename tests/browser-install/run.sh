#!/usr/bin/env bash
# tests/browser-install/run.sh — scripts/browser/install.js: finding and installing what the
# configured browser driver needs. npm, npx, claude and agent-browser are fakes on a private
# PATH that log their arguments; HOME, the kit directory and the system root are temp dirs.
# No network, no real browser, no real HOME.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
MOD="$ROOT/scripts/browser/install.js"
PASS=0; FAIL=0
check() { if [[ "$2" == "$3" ]]; then echo "ok   - $1"; PASS=$((PASS+1)); else echo "FAIL - $1 (got '$2' want '$3')"; FAIL=$((FAIL+1)); fi; }
contains() { if [[ "$2" == *"$3"* ]]; then echo "ok   - $1"; PASS=$((PASS+1)); else echo "FAIL - $1 (got '$2', expected it to contain '$3')"; FAIL=$((FAIL+1)); fi; }
not_contains() { if [[ "$2" != *"$3"* ]]; then echo "ok   - $1"; PASS=$((PASS+1)); else echo "FAIL - $1 (got '$2', expected it NOT to contain '$3')"; FAIL=$((FAIL+1)); fi; }
# fails <name> <ensure result> <text>: ok must be false, and the message must contain the text.
fails() { check "$1: ok is false" "$(get "$2" 'd.ok')" "false"; contains "$1: message" "$(get "$2" 'd.message')" "$3"; }
command -v node >/dev/null 2>&1 || { echo "ERROR: browser-install: node is required" >&2; exit 1; }
WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT

PW_VERSION="1.67.0-alpha-2026-12-17" # what @playwright/mcp@0.0.88 depends on

# The private PATH: the few real tools the fakes need, linked one by one, because the real npm
# and npx live beside node.
TOOLS="$WORK/tools"; mkdir -p "$TOOLS"
for t in node bash sh env cat ls mkdir chmod cp sleep dirname touch rm ps; do ln -s "$(command -v "$t")" "$TOOLS/$t"; done
PLAT="$(node -p 'process.platform')"; ARCH="$(node -p 'process.arch')"
NATIVE_PKG="$(node -e 'const l=process.platform==="linux"?(process.report.getReport().header.glibcVersionRuntime?"-gnu":"-musl"):"";console.log(`cli-${process.platform}-${process.arch}${l}`)')"

# A fake agent-browser. FAKE_AB_NEEDS: "browser" = no browser of its own, "sandbox" = Chrome's
# sandbox cannot start, "broken" = always fails.
fake_ab() { # <file> <version> <needs>
  mkdir -p "$(dirname "$1")"
  cat > "$1" <<AB
#!/usr/bin/env bash
if [ "\$1" = --version ]; then echo "agent-browser $2"; exit 0; fi
echo "conf=\$(cat "\${AGENT_BROWSER_CONFIG:-/nonexistent}" 2>/dev/null) cdp=\${AGENT_BROWSER_CDP:-}\${AGENT_BROWSER_AUTO_CONNECT:-}\${AGENT_BROWSER_PROVIDER:-}" >> "\$CASE/conf"
echo "ab[$2] ns=\${AGENT_BROWSER_NAMESPACE:-} exe=\${AGENT_BROWSER_EXECUTABLE_PATH:-} args=\${AGENT_BROWSER_ARGS:-} :: \$*" >> "\$LOG"
case " \$* " in *" close "*) exit 0 ;; esac
needs="$3"
if [ "\$needs" = broken ]; then echo "x driver_failed_to_start: libnss3.so missing" >&2; exit 1; fi
case "\$needs" in *browser*) if [ -z "\${AGENT_BROWSER_EXECUTABLE_PATH:-}" ]; then echo "x engine_not_installed: Auto-launch failed: Chrome not found." >&2; exit 1; fi ;; esac
case "\$needs" in *sandbox*) case "\${AGENT_BROWSER_ARGS:-}" in *--no-sandbox*) ;; *) echo "No usable sandbox!" >&2; exit 1 ;; esac ;; esac
exit 0
AB
  chmod +x "$1"
}

# new_case — fresh HOME, kit dir, system root and fakes. Sets C, BIN, KIT, LOG.
N=0
new_case() {
  N=$((N+1)); C="$WORK/c$N"; BIN="$C/bin"; KIT="$C/kit"; export LOG="$C/log"
  mkdir -p "$BIN" "$C/home" "$C/sys/proc/sys/kernel" "$C/proj"; : > "$LOG"
  echo 0 > "$C/sys/proc/sys/kernel/apparmor_restrict_unprivileged_userns"
  fake_ab "$C/native" 0.45.1 browser
  cat > "$BIN/npm" <<'NPM'
#!/usr/bin/env bash
echo "npm cwd=$PWD :: $*" >> "$LOG"
[ ! -e "$CASE/npm-running" ] || echo overlap >> "$CASE/overlap"
touch "$CASE/npm-running"; trap 'rm -f "$CASE/npm-running"' EXIT
[ -z "${QA_BROWSER_HOME:-}" ] || ls "$QA_BROWSER_HOME/.install.lock" > "$CASE/lock-seen" 2>/dev/null
[ -z "${FAKE_NPM_LATE:-}" ] || ( sleep 1; echo late > "$CASE/late" ) &
[ -z "${FAKE_NPM_SLEEP:-}" ] || sleep "$FAKE_NPM_SLEEP"
[ -z "${FAKE_NPM_FAIL:-}" ] || { echo "npm error code E404 no such package" >&2; exit 1; }
prefix=""; prev=""
for a in "$@"; do [ "$prev" = --prefix ] && prefix="$a"; prev="$a"; done
case "$*" in
  *agent-browser@*)
    [ ! -d "$prefix/node_modules/@agent-browser/$NATIVE_PKG" ] || { echo "up to date"; exit 0; }
    mkdir -p "$prefix/node_modules/agent-browser"
    [ -z "${FAKE_NPM_NO_NATIVE:-}" ] || exit 0
    mkdir -p "$prefix/node_modules/@agent-browser/$NATIVE_PKG/bin"
    cp "$CASE/native" "$prefix/node_modules/@agent-browser/$NATIVE_PKG/bin/agent-browser"
    chmod 644 "$prefix/node_modules/@agent-browser/$NATIVE_PKG/bin/agent-browser" ;;
  *@playwright/mcp@*)
    [ ! -d "$prefix/node_modules/@playwright/mcp" ] || { echo "up to date"; exit 0; }
    mkdir -p "$prefix/node_modules/playwright-core"; echo '{}' > "$prefix/node_modules/playwright-core/package.json"
    mkdir -p "$prefix/node_modules/@playwright/mcp"
    echo '{"name":"@playwright/mcp","version":"0.0.88"}' > "$prefix/node_modules/@playwright/mcp/package.json"
    echo 'require("playwright-core/package.json"); console.log("Version 0.0.88")' > "$prefix/node_modules/@playwright/mcp/cli.js" ;;
esac
[ -z "${FAKE_NPM_FAIL_LATE:-}" ] || { echo "npm error network" >&2; exit 1; }
exit 0
NPM
  cat > "$BIN/npx" <<'NPX'
#!/usr/bin/env bash
echo "npx :: $*" >> "$LOG"
[ -z "${FAKE_NPX_FAIL:-}" ] || { echo "Error: getaddrinfo ENOTFOUND cdn.playwright.dev" >&2; exit 1; }
cache="$HOME/.cache/ms-playwright"
# Like the real installer: without this variable it deletes browsers it knows no owner of.
case "$*" in *--dry-run*) ;; *) [ "${PLAYWRIGHT_SKIP_BROWSER_GC:-}" = 1 ] || rm -rf "$cache"/firefox-* ;; esac
case "$*" in
  *--dry-run*msedge*) printf '  Install location:    <system>\n\n  Install location:    %s\n' "$cache/ffmpeg-1013"; exit 0 ;;
  *install-browser*msedge*) [ -z "${FAKE_NPX_EDGE:-}" ] || { mkdir -p "$(dirname "$FAKE_NPX_EDGE")"; echo > "$FAKE_NPX_EDGE"; chmod +x "$FAKE_NPX_EDGE"; } ;;
  *--dry-run*) [ -d "$QA_BROWSER_HOME/.install.lock" ] && echo locked > "$CASE/dry"; echo "  Install location:    $cache/chromium-1300"; exit 0 ;;
  *install-browser*) mkdir -p "$cache/chromium-1300"; touch "$cache/chromium-1300/INSTALLATION_COMPLETE" ;;
  *"install --only-shell chromium"*) d="$cache/chromium_headless_shell-1300"; mkdir -p "$d/chrome-headless-shell-linux64"
    touch "$d/INSTALLATION_COMPLETE"; echo '#!/bin/sh' > "$d/chrome-headless-shell-linux64/chrome-headless-shell"; chmod +x "$d/chrome-headless-shell-linux64/chrome-headless-shell" ;;
  *"install chromium"*) d="$cache/chromium-1300"; mkdir -p "$d/chrome-linux64"
    touch "$d/INSTALLATION_COMPLETE"; echo '#!/bin/sh' > "$d/chrome-linux64/chrome"; chmod +x "$d/chrome-linux64/chrome" ;;
esac
NPX
  chmod +x "$BIN/npm" "$BIN/npx"
}
shell_at() { # <cache root> <revision> [no-marker]
  local d="$1/chromium_headless_shell-$2"; mkdir -p "$d/chrome-headless-shell-linux64"
  [ -n "${3:-}" ] || touch "$d/INSTALLATION_COMPLETE"
  printf '#!/bin/sh\n' > "$d/chrome-headless-shell-linux64/chrome-headless-shell"; chmod +x "$d/chrome-headless-shell-linux64/chrome-headless-shell"
}
full_at() { local d="$1/chromium-$2"; mkdir -p "$d/chrome-linux64"; touch "$d/INSTALLATION_COMPLETE"
  printf '#!/bin/sh\n' > "$d/chrome-linux64/chrome"; chmod +x "$d/chrome-linux64/chrome"; }
exe_at() { mkdir -p "$(dirname "$1")"; printf '#!/bin/sh\n' > "$1"; chmod +x "$1"; }
fake_claude() { # <plugin list json> [install rc]
  printf '%s' "$1" > "$C/plugins.json"
  cat > "$BIN/claude" <<CL
#!/usr/bin/env bash
echo "claude :: \$*" >> "\$LOG"
case "\$*" in
  "plugin list --json") cat "$C/plugins.json" ;;
  "plugin install"*) [ "${2:-0}" = 0 ] || { echo "marketplace not found" >&2; exit 1; }
    printf '[{"id":"playwright@claude-plugins-official","enabled":true}]' > "$C/plugins.json" ;;
esac
CL
  chmod +x "$BIN/claude"
}
# js <expression using m, cfg, env> [cfg json overrides] [NAME=value ...] — env is built from
# scratch, so nothing leaks in from the caller.
# agent-browser needs Node 22. These are fakes, so the suite also runs where Node is older, as in CI.
js() {
  local expr="$1" over="${2:-{\}}"; shift; [ $# -gt 0 ] && shift
  ( cd "$C/proj" && env -i PATH="$BIN:$TOOLS" HOME="$C/home" LOG="$LOG" CASE="$C" NATIVE_PKG="$NATIVE_PKG" \
    QA_BROWSER_HOME="$KIT" TMPDIR="$C" QA_BROWSER_TEST=1 QA_BROWSER_NODE_VERSION=22.0.0 QA_BROWSER_SYSROOT="$C/sys" "$@" node -e '
    const m = require(process.argv[1]); const env = process.env;
    const cfg = Object.assign({ driver: "both", source: "config", notice: null, autoInstall: true,
      agentBrowserPath: "", cdpEndpoint: null }, JSON.parse(process.argv[2]));
    const v = eval(process.argv[3]);
    console.log(typeof v === "string" ? v : JSON.stringify(v));' "$MOD" "$over" "$expr" 2>&1 )
}
get() { node -e 'let d;try{d=JSON.parse(process.argv[1])}catch(e){console.log("NOT JSON: "+process.argv[1]);process.exit()}
  const v=eval(process.argv[2]);console.log(typeof v==="string"?v:JSON.stringify(v))' "$1" "$2"; }
log() { cat "$LOG"; }
KIT_AB() { echo "$KIT/agent-browser/node_modules/@agent-browser/$NATIVE_PKG/bin/agent-browser"; }

# === findChromium ===========================================================
new_case
check "findChromium: nothing installed -> null" "$(js 'm.findChromium(env,{})')" "null"
CACHE="$C/home/.cache/ms-playwright"
shell_at "$CACHE" 999; shell_at "$CACHE" 1260; shell_at "$CACHE" 1259; shell_at "$CACHE" 1400 no-marker
contains "newest headless shell by number, incomplete downloads skipped" "$(js 'm.findChromium(env,{}).path')" "chromium_headless_shell-1260/"
check "headed never picks a headless shell" "$(js 'm.findChromium(env,{headed:true})')" "null"
full_at "$CACHE" 1250
contains "headed picks the full Chromium" "$(js 'm.findChromium(env,{headed:true}).path')" "chromium-1250/chrome-linux64/chrome"
contains "headless still prefers the shell" "$(js 'm.findChromium(env,{}).path')" "chromium_headless_shell-1260/"
exe_at "$C/custom/chrome"
check "AGENT_BROWSER_EXECUTABLE_PATH comes first" "$(js 'm.findChromium(env,{}).path' '{}' AGENT_BROWSER_EXECUTABLE_PATH="$C/custom/chrome")" "$C/custom/chrome"
exe_at "$C/custom/chrome-headless-shell"
contains "headed ignores an AGENT_BROWSER_EXECUTABLE_PATH that is a headless shell" \
  "$(js 'm.findChromium(env,{headed:true}).path' '{}' AGENT_BROWSER_EXECUTABLE_PATH="$C/custom/chrome-headless-shell")" "chromium-1250/"
contains "a dangling AGENT_BROWSER_EXECUTABLE_PATH is skipped" "$(js 'm.findChromium(env,{}).path' '{}' AGENT_BROWSER_EXECUTABLE_PATH=/nope)" "shell-1260/"
shell_at "$C/pw" 1500
contains "PLAYWRIGHT_BROWSERS_PATH is searched" "$(js 'm.findChromium(env,{}).path' '{}' PLAYWRIGHT_BROWSERS_PATH="$C/pw")" "$C/pw/chromium_headless_shell-1500/"
contains "PLAYWRIGHT_BROWSERS_PATH=0 is not a directory" "$(js 'm.findChromium(env,{}).path' '{}' PLAYWRIGHT_BROWSERS_PATH=0)" "shell-1260/"
new_case; shell_at "$C/home/Library/Caches/ms-playwright" 1261
contains "the macOS cache location is searched" "$(js 'm.findChromium(env,{}).path')" "Library/Caches/ms-playwright/chromium_headless_shell-1261/"
new_case; exe_at "$BIN/google-chrome"
check "an installed Chrome is the last choice" "$(js '[m.findChromium(env,{}).path,m.findChromium(env,{}).source]')" "[\"$BIN/google-chrome\",\"system\"]"
check "an installed Chrome can be headed" "$(js 'm.findChromium(env,{headed:true}).path')" "$BIN/google-chrome"

# === findAgentBrowser =======================================================
kit_ab() { fake_ab "$(KIT_AB)" "$1" "$2"; : > "$KIT/agent-browser/.installed"; } # <version> <needs>
own_kit() { mkdir -p "$KIT"; : > "$KIT/.qa-e2e-pilot-kit"; }
new_case; own_kit
check "findAgentBrowser: nothing -> null" "$(js 'm.findAgentBrowser(cfg,env)')" "null"
kit_ab 0.45.1 browser; shell_at "$C/home/.cache/ms-playwright" 1260
OUT="$(js 'm.findAgentBrowser(cfg,env)')"
check "kit copy: path"    "$(get "$OUT" 'd.path')"    "$(KIT_AB)"
check "kit copy: version" "$(get "$OUT" 'd.version')" "0.45.1"
check "kit copy: source"  "$(get "$OUT" 'd.source')"  "kit"
contains "kit copy: env names the browser" "$(get "$OUT" 'd.env.AGENT_BROWSER_EXECUTABLE_PATH')" "shell-1260/"
check "kit copy: no --no-sandbox when the kernel does not restrict" "$(get "$OUT" '"AGENT_BROWSER_ARGS" in d.env')" "false"
echo 1 > "$C/sys/proc/sys/kernel/apparmor_restrict_unprivileged_userns"
check "kit copy: --no-sandbox when the kernel restricts" "$(js 'm.findAgentBrowser(cfg,env).env.AGENT_BROWSER_ARGS')" "--no-sandbox"
check "existing AGENT_BROWSER_ARGS are kept" "$(js 'm.findAgentBrowser(cfg,env).env.AGENT_BROWSER_ARGS' '{}' AGENT_BROWSER_ARGS=--lang=ar)" "--lang=ar,--no-sandbox"
check "AGENT_BROWSER_KEEP_SANDBOX=1 is honoured" "$(js '"AGENT_BROWSER_ARGS" in m.findAgentBrowser(cfg,env).env' '{}' AGENT_BROWSER_KEEP_SANDBOX=1)" "false"
fake_ab "$BIN/agent-browser" 0.46.0 ""
OUT="$(js 'm.findAgentBrowser(cfg,env)')"
check "PATH copy wins over the kit copy" "$(get "$OUT" '[d.path,d.source,d.version].join()')" "$BIN/agent-browser,path,0.46.0"
check "PATH copy: its executable is not overridden" "$(get "$OUT" 'JSON.stringify(d.env)')" "{}"
fake_ab "$BIN/agent-browser" 0.45.0 ""
check "PATH copy older than 0.45.1 is not used" "$(js 'm.findAgentBrowser(cfg,env).source')" "kit"
fake_ab "$BIN/agent-browser" 0.100.0 ""
check "versions compare as numbers" "$(js 'm.findAgentBrowser(cfg,env).source')" "path"
fake_ab "$C/mine/ab" 0.45.1 ""
check "agentBrowserPath wins over PATH" "$(js '(x=>[x.path,x.source].join())(m.findAgentBrowser(cfg,env))' "{\"agentBrowserPath\":\"$C/mine/ab\"}")" "$C/mine/ab,config"
check "a wrong agentBrowserPath is never replaced silently" "$(js 'm.findAgentBrowser(cfg,env)' '{"agentBrowserPath":"/nope/ab"}')" "null"
: > "$(KIT_AB)"; rm "$BIN/agent-browser"
check "an empty (half-downloaded) kit binary counts as missing" "$(js 'm.findAgentBrowser(cfg,env)')" "null"

# === ensure: agent-browser ==================================================
new_case
OUT="$(js 'm.ensure(cfg,env,{})')"
check "fresh machine: ok" "$(get "$OUT" 'd.ok')" "true"
check "ensure returns exactly the agreed keys" "$(get "$OUT" 'Object.keys(d).sort().join()')" "actions,commands,driver,message,missing,ok,restartRequired"
check "fresh machine: driver" "$(get "$OUT" 'd.driver')" "both"
contains "npm: pinned, no scripts, into the kit dir" "$(log)" "npm cwd=$KIT :: install --ignore-scripts"
contains "npm: prefix and version" "$(log)" "--prefix $KIT/.new-agent-browser agent-browser@0.45.1"
contains "npm: optional packages are asked for (they hold the binary)" "$(log)" "--include=optional"
contains "browser: exact Playwright command" "$(log)" "npx :: --yes playwright@$PW_VERSION install --only-shell chromium"
contains "the kit copy was started once to prove it works" "$(log)" "exe=$C/home/.cache/ms-playwright/chromium_headless_shell-1300/"
contains "the proof runs in its own namespace" "$(log)" "ns=qa-check"
# agent-browser refuses a socket path over 103 bytes, and the home directory uses part of it.
check "its names leave room for a long home directory" "$(log | sed -n 's/.*ns=\([^ ]*\).*--session \([^ ]*\) open.*/\1\2/p' | awk '{ print (length($0) <= 20) }' | sort -u)" "1"
contains "and its session is closed" "$(log)" " close"
not_contains "never close --all" "$(log)" "--all"
not_contains "never agent-browser install/upgrade/doctor" "$(log | grep '^ab')" "install"
not_contains "Playwright MCP is not installed up front" "$(log)" "@playwright/mcp"
check "two actions reported" "$(get "$OUT" 'd.actions.length')" "2"
check "lock is released" "$(ls -A "$KIT" | grep -c lock)" "0"
: > "$LOG"; OUT="$(js 'm.ensure(cfg,env,{})')"
check "second run: ok, nothing installed" "$(get "$OUT" 'd.ok+""+d.actions.length')$(log | grep -c '^np')" "true00"

new_case; shell_at "$C/home/.cache/ms-playwright" 1260
js 'm.ensure(cfg,env,{})' >/dev/null
check "a present browser is reused" "$(log | grep -c '^npx')" "0"
new_case; shell_at "$C/home/.cache/ms-playwright" 1260
OUT="$(js 'm.ensure(cfg,env,{headed:true})')"
contains "headed: full chromium is installed" "$(log)" "npx :: --yes playwright@$PW_VERSION install chromium"
check "headed: ok" "$(get "$OUT" 'd.ok')" "true"

new_case; fake_ab "$BIN/agent-browser" 0.45.1 ""
OUT="$(js 'm.ensure(cfg,env,{})')"
check "a working PATH copy: nothing installed" "$(get "$OUT" 'd.ok')$(log | grep -c '^np')" "true0"
new_case; fake_ab "$BIN/agent-browser" 0.45.1 browser
OUT="$(js 'm.ensure(cfg,env,{})')"
check "a PATH copy with no browser: only the browser is installed" "$(get "$OUT" 'd.ok')$(log | grep -c '^npm')$(log | grep -c '^npx')" "true01"
contains "and later calls give it that browser" "$(js 'm.findAgentBrowser(cfg,env).env.AGENT_BROWSER_EXECUTABLE_PATH')" "shell-1300/"
new_case; fake_ab "$BIN/agent-browser" 0.45.1 sandbox
echo 1 > "$C/sys/proc/sys/kernel/apparmor_restrict_unprivileged_userns"
js 'm.ensure(cfg,env,{})' >/dev/null
check "a PATH copy stopped by the sandbox: later calls get --no-sandbox and nothing else" "$(js 'm.findAgentBrowser(cfg,env).env')" '{"AGENT_BROWSER_ARGS":"--no-sandbox"}'
new_case; fake_ab "$BIN/agent-browser" 0.44.9 ""
OUT="$(js 'm.ensure(cfg,env,{})')"
check "an old PATH copy: the kit copy is installed" "$(get "$OUT" 'd.ok')$(log | grep -c '^npm')" "true1"
contains "and the message says why" "$(get "$OUT" 'd.message')" "0.44.9"
check "the old copy is untouched" "$("$BIN/agent-browser" --version)" "agent-browser 0.44.9"

new_case; OUT="$(js 'm.ensure(cfg,env,{})' '{"agentBrowserPath":"/nope/ab"}')"
check "a wrong agentBrowserPath: not ok, nothing installed" "$(get "$OUT" 'd.ok')$(log | grep -c '^np')" "false0"
contains "and names the setting" "$(get "$OUT" 'd.message')" "browser.agentBrowserPath"

new_case; OUT="$(js 'm.ensure(cfg,env,{})' '{"autoInstall":false}')"
check "autoInstall:false: not ok, nothing run" "$(get "$OUT" 'd.ok')$(log | wc -l | tr -d ' ')" "false0"
contains "autoInstall:false: npm command given" "$(get "$OUT" 'd.commands.join("\n")')" "agent-browser@0.45.1"
contains "autoInstall:false: browser command given" "$(get "$OUT" 'd.commands.join("\n")')" "npx --yes playwright@$PW_VERSION install --only-shell chromium"
check "autoInstall:false: missing listed" "$(get "$OUT" 'd.missing.join()')" "agent-browser,chromium"

new_case; OUT="$(js 'm.ensure(cfg,env,{})' '{}' FAKE_NPM_FAIL=1)"
check "npm failure: not ok" "$(get "$OUT" 'd.ok')" "false"
contains "npm failure: the command is shown" "$(get "$OUT" 'd.message')" "npm install --ignore-scripts"
contains "npm failure: its error is shown" "$(get "$OUT" 'd.message')" "E404"
check "npm failure: lock is released" "$(ls -A "$KIT" | grep -c lock)" "0"
new_case; OUT="$(js 'm.ensure(cfg,env,{})' '{}' FAKE_NPM_NO_NATIVE=1)"
check "npm succeeded without the binary: not ok" "$(get "$OUT" 'd.ok')" "false"
contains "and says the binary is missing" "$(get "$OUT" 'd.message')" "native binary"
new_case; OUT="$(js 'm.ensure(cfg,env,{})' '{}' FAKE_NPX_FAIL=1)"
fails "browser download failure" "$OUT" "ENOTFOUND"
new_case; OUT="$(js 'm.ensure(cfg,env,{})' '{}' FAKE_NPM_SLEEP=5 QA_BROWSER_INSTALL_TIMEOUT_MS=300)"
fails "a hung install is stopped" "$OUT" "timed out"
new_case; OUT="$(js 'm.ensure(cfg,env,{})' '{}' QA_BROWSER_NODE_VERSION=20.11.0)"
fails "Node 20: says Node 22 is needed" "$OUT" "Node 22"
contains "Node 20: and names the running version" "$(get "$OUT" 'd.message')" "20.11.0"
check "Node 20: npm was not run" "$(log | grep -c '^npm')" "0"
new_case; rm "$BIN/npm"; OUT="$(js 'm.ensure(cfg,env,{})')"
fails "no npm on PATH" "$OUT" "npm is not on PATH"
new_case; fake_ab "$C/native" 0.45.1 broken; OUT="$(js 'm.ensure(cfg,env,{})')"
fails "a browser that cannot start" "$OUT" "libnss3.so"

# --no-sandbox is never silent.
new_case; echo 1 > "$C/sys/proc/sys/kernel/apparmor_restrict_unprivileged_userns"
OUT="$(js 'm.ensure(cfg,env,{})')"
contains "--no-sandbox: the message says it was added" "$(get "$OUT" 'd.message')" "--no-sandbox"
contains "--no-sandbox: and why" "$(get "$OUT" 'd.message')" "apparmor_restrict_unprivileged_userns"
check "--no-sandbox: still ok" "$(get "$OUT" 'd.ok')" "true"
new_case; check "no --no-sandbox: no message" "$(get "$(js 'm.ensure(cfg,env,{})')" 'd.message')" ""

# The check must never attach to a browser somebody is using.
new_case; fake_ab "$BIN/agent-browser" 0.45.1 ""
js 'm.ensure(cfg,env,{})' '{}' AGENT_BROWSER_CDP=9222 AGENT_BROWSER_AUTO_CONNECT=1 AGENT_BROWSER_PROVIDER=x AGENT_BROWSER_CONFIG="$C/mine.json" >/dev/null
check "the check uses an empty config and no connection settings" "$(sort -u "$C/conf")" "conf={} cdp="

# === the kit directory belongs to the kit ====================================
new_case; mkdir -p "$KIT/node_modules/@agent-browser/$NATIVE_PKG/bin" "$KIT/node_modules/agent-browser"
echo '{"name":"my-app"}' > "$KIT/package.json"; echo mine > "$KIT/node_modules/agent-browser/index.js"
before="$(cd "$KIT" && find . | sort | cksum)"
for need in agent-browser playwright-fallback; do
  OUT="$(js "m.ensure(cfg,env,{need:'$need'})")"
  fails "somebody else's directory as kit dir ($need)" "$OUT" "QA_BROWSER_HOME"
done
check "somebody else's directory: nothing changed, npm not run" "$(cd "$KIT" && find . | sort | cksum)$(log | grep -c '^np')" "${before}0"
fake_ab "$(KIT_AB)" 0.45.1 ""
check "and its agent-browser is not taken for the kit's" "$(js 'm.findAgentBrowser(cfg,env)')" "null"
new_case; own_kit; mkdir -p "$C/app/node_modules/agent-browser"; ln -s "$C/app" "$KIT/agent-browser"
OUT="$(js 'm.ensure(cfg,env,{})')"
fails "a linked package folder" "$OUT" "symbolic link"
check "a linked package folder: the target is untouched" "$([ -d "$C/app/node_modules/agent-browser" ] && echo yes)$(log | grep -c '^npm')" "yes0"
new_case; own_kit; mkdir -p "$C/app/node_modules/@playwright/mcp"; ln -s "$C/app" "$KIT/playwright-mcp"
OUT="$(js 'm.ensure(cfg,env,{need:"playwright-fallback"})')"
fails "a linked Playwright folder" "$OUT" "symbolic link"
check "a linked Playwright folder: the target is untouched" "$([ -d "$C/app/node_modules/@playwright/mcp" ] && echo yes)" "yes"
new_case; mkdir -p "$KIT"
check "an empty directory is taken and marked" "$(js 'm.ensure(cfg,env,{}).ok')$(ls "$KIT/.qa-e2e-pilot-kit" >/dev/null 2>&1 && echo marked)" "truemarked"
# by_hand <need>: runs the first command ensure() prints, as an operator would.
by_hand() { ( cd "$C" && CASE="$C" NATIVE_PKG="$NATIVE_PKG" PATH="$BIN:$TOOLS" HOME="$C/home" bash -c \
  "$(get "$(js "m.ensure(cfg,env,{need:'$1'})" '{"autoInstall":false}')" 'd.commands[0]')" >/dev/null 2>&1 ); }
new_case; by_hand agent-browser
check "autoInstall:false: a copy installed with the printed command is found" "$(js 'm.findAgentBrowser(cfg,env).source')" "kit"
printf 'garbage' > "$(KIT_AB)"; by_hand agent-browser
check "autoInstall:false: the printed command also repairs a damaged copy" "$(js 'm.findAgentBrowser(cfg,env).source')" "kit"
by_hand playwright-fallback
contains "autoInstall:false: the same for the Playwright server" "$(js 'm.playwrightMcp(env).join(" ")')" "$KIT/playwright-mcp/"

# Parallel first runs: the other run marks and fills the folder between this run's two looks at it.
# HOOK: runs once, inside the process under test, at the moment <when> names.
hook() { cat > "$C/hook.js"; }
new_case; mkdir -p "$KIT"; hook <<'JS'
const fs = require('fs'), path = require('path'), real = fs.readdirSync, kit = process.env.QA_BROWSER_HOME;
let done = false;
fs.readdirSync = (dir, ...rest) => {
  if (!done && dir === kit) { done = true; fs.writeFileSync(path.join(kit, '.qa-e2e-pilot-kit'), ''); fs.mkdirSync(path.join(kit, '.claim-other')); }
  return real(dir, ...rest);
};
JS
not_contains "a folder another run of the kit is just claiming is not refused" \
  "$(js 'm.ensure(cfg,env,{}).message' '{"autoInstall":false}' NODE_OPTIONS="--require=$C/hook.js")" "did not put there"

# A damaged or outdated kit copy is repaired. Real npm calls it "up to date", as the fake does.
for damage in empty truncated old; do
  new_case; shell_at "$C/home/.cache/ms-playwright" 1260; js 'm.ensure(cfg,env,{})' >/dev/null; : > "$LOG"
  case "$damage" in
    empty) : > "$(KIT_AB)" ;;
    truncated) printf 'garbage' > "$(KIT_AB)" ;;
    old) kit_ab 0.45.0 "" ;;
  esac
  OUT="$(js 'm.ensure(cfg,env,{})')"
  check "kit copy $damage: reinstalled and usable" "$(get "$OUT" 'd.ok')$(log | grep -c '^npm')$(js 'm.findAgentBrowser(cfg,env).version')" "true10.45.1"
  not_contains "kit copy $damage: no claim that it was left alone" "$(get "$OUT" 'd.message')" "left as it is"
done

# npm killed while it unpacks leaves a copy that can still print its version.
new_case; own_kit; shell_at "$C/home/.cache/ms-playwright" 1260; fake_ab "$(KIT_AB)" 0.45.1 browser
check "a copy whose install never finished is not used" "$(js 'm.findAgentBrowser(cfg,env)')" "null"
check "and is installed again" "$(js 'm.ensure(cfg,env,{}).ok')$(log | grep -c '^npm')" "true1"
new_case; own_kit; ( CASE="$C" PATH="$TOOLS" "$BIN/npm" install --prefix "$KIT/playwright-mcp" @playwright/mcp@0.0.88 ); : > "$LOG"
check "a Playwright server whose install never finished is not used" "$(js 'm.playwrightMcp(env)[0]')" "npx"
check "and is installed again too" "$(js 'm.ensure(cfg,env,{need:"playwright-fallback"}).ok')$(log | grep -c '^npm')" "true1"

# A kit copy that is only refused for now (too slow to answer, say) survives a failed install.
new_case; own_kit; kit_ab 0.45.0 ""
for how in FAKE_NPM_FAIL=1 FAKE_NPM_FAIL_LATE=1 FAKE_NPM_NO_NATIVE=1; do
  fails "failed reinstall ($how)" "$(js 'm.ensure(cfg,env,{})' '{}' "$how")" "Installing agent-browser failed"
  check "failed reinstall ($how): the copy that was there is still there, and nothing else" \
    "$("$(KIT_AB)" --version) $(ls -A "$KIT" | tr '\n' ' ')" "agent-browser 0.45.0 .qa-e2e-pilot-kit agent-browser "
done
new_case; own_kit; shell_at "$C/home/.cache/ms-playwright" 1260; kit_ab 0.45.1 browser; mv "$KIT/agent-browser" "$KIT/.old-agent-browser"
check "a swap that was cut off is undone, without npm" "$(js 'm.ensure(cfg,env,{}).ok')$(log | grep -c '^npm')" "true0"
new_case; js 'm.ensure(cfg,env,{need:"playwright-fallback"})' >/dev/null; js 'm.ensure(cfg,env,{})' >/dev/null
check "installing one package leaves the other" "$(js 'm.findAgentBrowser(cfg,env).source')$(js 'm.playwrightMcp(env).length')$(js 'm.playwrightMcp(env)[0]' | grep -c npx)" "kit20"

# Playwright's cache is shared with every other project on the machine.
new_case; mkdir -p "$C/home/.cache/ms-playwright/firefox-1200"
js 'm.ensure(cfg,env,{})' >/dev/null; js 'm.ensure(cfg,env,{headed:true})' >/dev/null
check "installing Chromium keeps other projects' browsers" "$(log | grep -c '^npx')$([ -d "$C/home/.cache/ms-playwright/firefox-1200" ] && echo kept)" "2kept"
contains "and so does the command for installing by hand" \
  "$(new_case; get "$(js 'm.ensure(cfg,env,{})' '{"autoInstall":false}')" 'd.commands[1]')" "env PLAYWRIGHT_SKIP_BROWSER_GC=1 npx "

# === lock ===================================================================
new_case
js 'm.ensure(cfg,env,{}).ok' '{}' FAKE_NPM_SLEEP=1 > "$C/a" & A=$!
js 'm.ensure(cfg,env,{}).ok' '{}' FAKE_NPM_SLEEP=1 > "$C/b" & B=$!
wait "$A" "$B"
check "two runs at once: both ok, one npm install" "$(cat "$C/a" "$C/b" | tr -d '\n')$(log | grep -c '^npm')" "truetrue1"
new_case
for i in 1 2 3 4 5 6; do js 'm.ensure(cfg,env,{}).ok' > "$C/w$i" & done; wait
check "six runs at once: all ok, one npm install" "$(cat "$C"/w? | sort | uniq -c | tr -s ' ')$(log | grep -c '^npm')" " 6 true1"
check "a finished lock leaves no lock directory" "$([ -e "$KIT/.install.lock" ] && echo yes || echo no)" "no"
sleep 0 & DEAD=$!; wait "$DEAD"
new_case; own_kit; mkdir -p "$KIT/.install.lock"
printf '{"pid":%s,"host":"%s","at":%s}' "$DEAD" "$(node -p 'os.hostname()')" "$(node -p 'Date.now()')" > "$KIT/.install.lock/holder-t1.json"
check "a lock left by a dead process is taken over" "$(js 'm.ensure(cfg,env,{}).ok')" "true"
new_case; own_kit; mkdir -p "$KIT/.install.lock"
printf '{"pid":%s,"host":"%s","at":%s}' "$$" "$(node -p 'os.hostname()')" "$(node -p 'Date.now()')" > "$KIT/.install.lock/holder-t2.json"
OUT="$(js 'm.ensure(cfg,env,{})' '{}' QA_BROWSER_LOCK_WAIT_MS=300)"
fails "a live holder is respected, and the wait is bounded" "$OUT" "pid $$"
check "a live holder's lock is left alone" "$([ -f "$KIT/.install.lock/holder-t2.json" ] && echo yes)$(log | grep -c '^npm')" "yes0"

# Age never beats a live process; a reused pid does not count as one.
# hold <holder json> [file name]: a lock as another run leaves it.
hold() { own_kit; mkdir -p "$KIT/.install.lock"; printf '%s' "$1" > "$KIT/.install.lock/${2:-holder-t.json}"; }
HOST="$(node -p 'os.hostname()')"; NOW="$(node -p 'Date.now()')"; OLD=$((NOW - 86400000))
new_case; hold "{\"pid\":$$,\"host\":\"$HOST\",\"at\":$OLD}"
fails "a live holder from yesterday is still respected" "$(js 'm.ensure(cfg,env,{})' '{}' QA_BROWSER_LOCK_WAIT_MS=300)" "pid $$"
new_case; hold "{\"pid\":$$,\"started\":\"long ago\",\"host\":\"$HOST\",\"at\":$NOW}"
check "a pid now used by another process is not the holder" "$(js 'm.ensure(cfg,env,{}).ok' '{}' QA_BROWSER_LOCK_WAIT_MS=300)" "true"
new_case; hold "{\"pid\":$DEAD,\"host\":\"other-host\",\"at\":$NOW}"
fails "another host's fresh lock is respected" "$(js 'm.ensure(cfg,env,{})' '{}' QA_BROWSER_LOCK_WAIT_MS=300)" "other-host"
new_case; hold "{\"pid\":$$,\"host\":\"other-host\",\"at\":$OLD}"
check "another host's old lock expires" "$(js 'm.ensure(cfg,env,{}).ok')" "true"
CHILD="$(node -e 'const c=require("child_process").spawn("sleep",["30"],{detached:true,stdio:"ignore"});c.unref();console.log(c.pid)')"
new_case; hold "{\"pid\":$DEAD,\"host\":\"$HOST\",\"at\":$NOW}" "holder-t.$CHILD~.json"
fails "a dead holder whose installer still runs keeps the lock" "$(js 'm.ensure(cfg,env,{})' '{}' QA_BROWSER_LOCK_WAIT_MS=300)" "pid $CHILD"
kill "$CHILD"
check "and loses it when the installer ends" "$(js 'm.ensure(cfg,env,{}).ok')" "true"

# The installer runs in its own process group: a timeout ends all of it, and killing the kit
# does not let a second install start beside the first.
new_case; js 'm.ensure(cfg,env,{})' '{}' FAKE_NPM_LATE=1 FAKE_NPM_SLEEP=5 QA_BROWSER_INSTALL_TIMEOUT_MS=300 >/dev/null
sleep 1.2; check "timeout: the installer's own children are stopped too" "$([ -e "$C/late" ] && echo alive || echo stopped)" "stopped"
new_case; js 'm.ensure(cfg,env,{})' '{}' FAKE_NPM_SLEEP=2 >/dev/null 2>&1 & A=$!
for _ in $(seq 1 50); do [ -e "$C/lock-seen" ] && break; sleep 0.1; done
check "the lock names the installer's process group before the installer runs" "$(grep -cE '^holder-[a-z0-9-]+\.[0-9]+~' "$C/lock-seen")" "1"
kill -9 "$(get "$(cat "$KIT"/.install.lock/holder-*.json)" 'd.pid')"; wait "$A" 2>/dev/null
check "the kit is killed: the next run waits for that installer, then installs" "$(js 'm.ensure(cfg,env,{}).ok')$([ -e "$C/overlap" ] && echo overlap)" "true"

# A step whose kit died before it began must not run, or write into the next holder's lock.
step() { ( cd "$C" && env -i PATH="$TOOLS" node "$ROOT/scripts/browser/run-step.js" "$KIT/.install.lock" "$1" 5000 "$TOOLS/touch" "$C/step-ran" 2>&1 ); }
new_case; hold "{\"pid\":$$,\"host\":\"$HOST\",\"at\":$NOW}" holder-next.json
OUT="$(step gone)"; RC=$?
check "a step whose lock was taken over does not run" "$RC$([ -e "$C/step-ran" ] && echo ran)" "125"
contains "and says why" "$OUT" "install lock"
check "and leaves the next holder's lock as it was" "$(ls "$KIT/.install.lock")$(cat "$KIT/.install.lock/holder-next.json")" "holder-next.json{\"pid\":$$,\"host\":\"$HOST\",\"at\":$NOW}"
step next >/dev/null; check "the holder's own step runs" "$?$([ -e "$C/step-ran" ] && echo ran)" "0ran"

# A waiter judges a dead holder; before it acts, another run takes the lock. The waiter must not
# remove that run's lock.
new_case; hold "{\"pid\":$DEAD,\"host\":\"$HOST\",\"at\":$NOW}"; hook <<'JS'
const fs = require('fs'), path = require('path'), lock = path.join(process.env.QA_BROWSER_HOME, '.install.lock');
let done = false;
delete process.env.NODE_OPTIONS; // this process only, not the ones it starts
for (const name of ['renameSync', 'unlinkSync', 'rmSync']) {
  const real = fs[name];
  fs[name] = (file, ...rest) => {
    if (!done && (file === lock || path.dirname(String(file)) === lock)) {
      done = true;
      require('child_process').execFileSync('rm', ['-rf', lock]);
      fs.mkdirSync(lock);
      fs.writeFileSync(path.join(lock, 'holder-new.json'), process.env.NEW_HOLDER);
    }
    return real(file, ...rest);
  };
}
JS
OUT="$(js 'm.ensure(cfg,env,{})' '{}' NODE_OPTIONS="--require=$C/hook.js" NEW_HOLDER="{\"pid\":$$,\"host\":\"$HOST\",\"at\":$NOW}" QA_BROWSER_LOCK_WAIT_MS=300)"
fails "a lock taken by another run in the meantime is respected" "$OUT" "pid $$"
check "and is still there" "$(ls "$KIT/.install.lock")$(log | grep -c '^npm')" "holder-new.json0"

# === Playwright as fallback =================================================
new_case
check "playwrightMcp before install: pinned npx" "$(js 'm.playwrightMcp(env).join(" ")')" "npx --yes @playwright/mcp@0.0.88"
OUT="$(js 'm.ensure(cfg,env,{need:"playwright-fallback"})')"
check "fallback: ok, one npm install, no browser download" "$(get "$OUT" 'd.ok')$(log | grep -c '^npm')$(log | grep -c '^npx')" "true10"
contains "fallback: pinned version" "$(log)" "@playwright/mcp@0.0.88"
contains "playwrightMcp after install: the kit copy, no npx" "$(js 'm.playwrightMcp(env).join(" ")')" "$KIT/playwright-mcp/node_modules/@playwright/mcp/cli.js"
: > "$LOG"; js 'm.ensure(cfg,env,{need:"playwright-fallback"})' >/dev/null
check "fallback: installed once" "$(log | wc -l | tr -d ' ')" "0"
rm -r "$KIT/playwright-mcp/node_modules/playwright-core"
check "fallback with a missing dependency: reinstalled" "$(get "$(js 'm.ensure(cfg,env,{need:"playwright-fallback"})')" 'd.ok')$(log | grep -c '^npm')" "true1"
echo 'throw new Error("cut short")' > "$KIT/playwright-mcp/node_modules/@playwright/mcp/cli.js"
check "playwrightMcp never returns a server that does not start" "$(js 'm.playwrightMcp(env)[0]')" "npx"
: > "$LOG"
check "fallback that does not start: reinstalled" "$(get "$(js 'm.ensure(cfg,env,{need:"playwright-fallback"})')" 'd.ok')$(log | grep -c '^npm')" "true1"
new_case; OUT="$(js 'm.ensure(cfg,env,{need:"playwright-fallback"})' '{"driver":"agent-browser"}')"
check "driver agent-browser never gets Playwright" "$(get "$OUT" 'd.ok')$(log | wc -l | tr -d ' ')" "false0"
contains "and the message names the setting" "$(get "$OUT" 'd.message')" 'browser.driver'
check "an unknown need throws" "$(js '(()=>{try{m.ensure(cfg,env,{need:"x"})}catch(e){return "threw"}})()')" "threw"

# === Playwright as the main driver, Claude ==================================
PW='{"driver":"playwright","source":"config"}'
ED='{"driver":"playwright","source":"edited-drivers"}'
new_case; fake_claude '[{"id":"playwright@claude-plugins-official","enabled":true}]'
OUT="$(js 'm.ensure(cfg,env,{})' "$PW" CLAUDECODE=1)"
check "plugin present: ok, nothing installed" "$(get "$OUT" 'd.ok+""+d.restartRequired')$(log | grep -c 'plugin install')" "truefalse0"
check "driver playwright never touches agent-browser" "$(log | grep -cE '^(npm|npx|ab)')" "0"
new_case; fake_claude '[]'
OUT="$(js 'm.ensure(cfg,env,{})' "$PW" CLAUDECODE=1 CLAUDE_PID=77)"
contains "plugin missing: installed" "$(log)" "claude :: plugin install playwright@claude-plugins-official"
check "plugin just installed: not usable yet, restart required" "$(get "$OUT" 'd.ok+""+d.restartRequired')" "falsetrue"
contains "and says to restart" "$(get "$OUT" 'd.message')" "estart"
check "same session again: still restart required" "$(get "$(js 'm.ensure(cfg,env,{})' "$PW" CLAUDECODE=1 CLAUDE_PID=77)" 'd.restartRequired')" "true"
check "a new session: ok" "$(get "$(js 'm.ensure(cfg,env,{})' "$PW" CLAUDECODE=1 CLAUDE_PID=78)" 'd.ok')" "true"
new_case; fake_claude '[]'
OUT="$(js 'm.ensure(cfg,env,{})' "$PW" QA_HARNESS=claude)"
check "outside a session (CI): installed, no restart needed" "$(get "$OUT" 'd.ok+""+d.restartRequired')" "truefalse"
new_case; fake_claude '[]' 1
OUT="$(js 'm.ensure(cfg,env,{})' "$PW" CLAUDECODE=1)"
fails "plugin install failure" "$OUT" "marketplace not found"
new_case; fake_claude '[{"id":"playwright@claude-plugins-official","enabled":false}]'
OUT="$(js 'm.ensure(cfg,env,{})' "$PW" CLAUDECODE=1)"
check "a plugin the user disabled is reported, not switched on" "$(get "$OUT" 'd.ok+d.commands.join()')$(log | grep -cE 'plugin (install|enable)')" "falseclaude plugin enable playwright@claude-plugins-official0"
new_case; fake_claude '[]'
OUT="$(js 'm.ensure(cfg,env,{})' '{"driver":"playwright","source":"config","autoInstall":false}' CLAUDECODE=1)"
check "autoInstall:false: command only" "$(get "$OUT" 'd.ok+d.commands.join()')$(log | grep -c 'plugin install')" "falseclaude plugin install playwright@claude-plugins-official0"
new_case; fake_claude '[]'
OUT="$(js 'm.ensure(cfg,env,{})' "$ED" CLAUDECODE=1)"
check "edited drivers: verify only, never install, never fail" "$(get "$OUT" 'd.ok')$(log | grep -c 'plugin install')" "true0"
contains "edited drivers: but it says the plugin is missing" "$(get "$OUT" 'd.message')" "claude plugin install"
new_case; fake_claude '[{"id":"playwright@claude-plugins-official","enabled":false}]'
check "edited drivers, autoInstall:false, plugin off: still never fails" \
  "$(get "$(js 'm.ensure(cfg,env,{})' '{"driver":"playwright","source":"edited-drivers","autoInstall":false}' CLAUDECODE=1)" 'd.ok')" "true"
new_case; OUT="$(js 'm.ensure(cfg,env,{})' "$PW" CLAUDECODE=1)"
check "claude not on PATH: never fails the run" "$(get "$OUT" 'd.ok')" "true"
contains "claude not on PATH: says it was not checked" "$(get "$OUT" 'd.message')" "not on PATH"
new_case; fake_claude 'garbage'
check "unreadable plugin list: never fails the run" "$(get "$(js 'm.ensure(cfg,env,{})' "$PW" CLAUDECODE=1)" 'd.ok')$(log | grep -c 'plugin install')" "true0"

# A server given only on the command line (claude --mcp-config) is in no file: the project says so.
new_case; fake_claude '[]'
for auto in true false; do
  : > "$LOG"; OUT="$(js 'm.ensure(cfg,env,{})' "{\"driver\":\"playwright\",\"source\":\"config\",\"playwrightServer\":\"own\",\"autoInstall\":$auto}" CLAUDECODE=1)"
  check "playwrightServer own, autoInstall $auto: ok, nothing installed" "$(get "$OUT" 'd.ok+""+d.restartRequired+d.missing.length')$(log | grep -c 'plugin install')" "truefalse00"
  contains "playwrightServer own, autoInstall $auto: says what is not recorded" "$(get "$OUT" 'd.message')" "gate and record only the official plugin"
  contains "playwrightServer own, autoInstall $auto: says the server was not found in a file" "$(get "$OUT" 'd.message')" "--mcp-config"
done
new_case; fake_claude '[{"id":"playwright@claude-plugins-official","enabled":false}]'
check "playwrightServer own: a plugin that is switched off does not matter" \
  "$(get "$(js 'm.ensure(cfg,env,{})' '{"driver":"playwright","source":"config","playwrightServer":"own"}' CLAUDECODE=1)" 'd.ok')" "true"
new_case; OUT="$(js 'm.ensure(cfg,env,{})' '{"driver":"playwright","source":"config","playwrightServer":"own"}' QA_HARNESS=codex)"
check "playwrightServer own on another harness: ok, nothing run" "$(get "$OUT" 'd.ok')$(log | wc -l | tr -d ' ')" "true0"
hint() { contains "$1: the message names browser.playwrightServer" "$(get "$2" 'd.message')" '"playwrightServer": "own"'; }
new_case; fake_claude '[]'
hint "plugin missing, autoInstall false" "$(js 'm.ensure(cfg,env,{})' '{"driver":"playwright","source":"config","autoInstall":false}' CLAUDECODE=1)"
new_case; fake_claude '[]' 1; hint "plugin install failed" "$(js 'm.ensure(cfg,env,{})' "$PW" CLAUDECODE=1)"
new_case; fake_claude '[]'; hint "plugin just installed" "$(js 'm.ensure(cfg,env,{})' "$PW" CLAUDECODE=1)"
new_case; fake_claude '[{"id":"playwright@claude-plugins-official","enabled":false}]'; hint "plugin switched off" "$(js 'm.ensure(cfg,env,{})' "$PW" CLAUDECODE=1)"
new_case; hint "browser install failed on codex" "$(js 'm.ensure(cfg,env,{})' "$PW" QA_HARNESS=codex FAKE_NPX_FAIL=1)"

# A Claude user's own Playwright server is enough: not blocked, no plugin installed.
own_server_ok() { # <name>
  local o; o="$(js 'm.ensure(cfg,env,{})' "$PW" CLAUDECODE=1)"
  check "own server, $1: ok, no plugin" "$(get "$o" 'd.ok+""+d.restartRequired')$(log | grep -c 'plugin install')" "truefalse0"
  contains "own server, $1: says what is recorded" "$(get "$o" 'd.message')" "official plugin"
  not_contains "own server, $1: file contents are not printed" "$o" "s3cret"
}
SRV='{"mcpServers":{"mybrowser":{"command":"npx","args":["-y","@playwright/mcp@latest"],"env":{"KEY":"s3cret"}}}}'
new_case; fake_claude '[]'; printf '%s' "$SRV" > "$C/proj/.mcp.json"; own_server_ok "project .mcp.json"
new_case; fake_claude '[]'; printf '%s' "$SRV" > "$C/home/.claude.json"; own_server_ok "user"
new_case; fake_claude '[]'; printf '{"projects":{"%s":%s}}' "$C/proj" "${SRV/npx/\/opt\/s3cret\/mcp-server-playwright}" > "$C/home/.claude.json"; own_server_ok "this project in the user file"
new_case; fake_claude '[]'; printf '{"projects":{"/some/other":%s}}' "$SRV" > "$C/home/.claude.json"
js 'm.ensure(cfg,env,{})' "$PW" CLAUDECODE=1 >/dev/null
check "another project's server does not count" "$(log | grep -c 'plugin install')" "1"
new_case; fake_claude '[]'; printf '{"mcpServers":{"x":{"command":"npx","args":["other"],"env":{"A":"@playwright/mcp"}}}}' > "$C/home/.claude.json"
js 'm.ensure(cfg,env,{})' "$PW" CLAUDECODE=1 >/dev/null
check "only command and args are looked at" "$(log | grep -c 'plugin install')" "1"
new_case; fake_claude '[]'; printf '%s' "$SRV" > "$C/proj/.mcp.json"; printf '{"projects":{"%s":{"disabledMcpjsonServers":["mybrowser"]}}}' "$C/proj" > "$C/home/.claude.json"
js 'm.ensure(cfg,env,{})' "$PW" CLAUDECODE=1 >/dev/null
check "a server switched off for this project does not count" "$(log | grep -c 'plugin install')" "1"

# === Playwright as the main driver, other harnesses =========================
new_case; fake_claude '[]'; exe_at "$C/sys/opt/google/chrome/chrome"; exe_at "$C/sys/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"
OUT="$(js 'm.ensure(cfg,env,{})' "$PW" QA_HARNESS=codex)"
check "codex with Google Chrome: ok, nothing run" "$(get "$OUT" 'd.ok')$(log | wc -l | tr -d ' ')" "true0"
new_case; mkdir -p "$C/proj/.codex"
printf '[mcp_servers.playwright-qa]\ncommand = "npx"\nargs = ["-y", "@playwright/mcp@0.0.79", "--save-session"]\n' > "$C/proj/.codex/config.toml"
OUT="$(js 'm.ensure(cfg,env,{})' "$PW" QA_HARNESS=codex)"
contains "no Chrome: the configured server's own version installs its browser" "$(log)" "npx :: --yes @playwright/mcp@0.0.79 install-browser chromium"
check "and the server must be told to use it" "$(get "$OUT" 'd.ok+""+d.restartRequired')" "falsetrue"
contains "with the exact argument" "$(get "$OUT" 'd.message')" '"--browser", "chromium"'
printf '[mcp_servers.playwright-qa]\nargs = ["-y", "@playwright/mcp@0.0.79", "--browser", "chromium"]\n[x]\nargs = ["--browser", "firefox"]\n' > "$C/proj/.codex/config.toml"
: > "$LOG"; OUT="$(js 'm.ensure(cfg,env,{})' "$PW" QA_HARNESS=codex)"
check "server set to chromium and it is present: ok" "$(get "$OUT" 'd.ok')$(log | grep -v dry-run | wc -l | tr -d ' ')" "true0"
check "the browser is checked while holding the lock" "$(cat "$C/dry")" "locked"
rm -rf "$C/home/.cache"; : > "$LOG"; OUT="$(js 'm.ensure(cfg,env,{})' "$PW" QA_HARNESS=codex)"
check "server set to chromium and it is missing: installed, no restart" "$(get "$OUT" 'd.ok+""+d.restartRequired')$(log | grep -vc dry-run)" "truefalse1"
# Microsoft Edge is a system browser: Playwright's dry run lists "<system>" for it, there or not.
edge() { mkdir -p "$C/proj/.codex" "$C/home/.cache/ms-playwright/ffmpeg-1013" "$C/home/.cache/ms-playwright/firefox-1200"; touch "$C/home/.cache/ms-playwright/ffmpeg-1013/INSTALLATION_COMPLETE"
  printf '[mcp_servers.p]\nargs = ["-y", "@playwright/mcp@0.0.88", "--browser", "%s"]\n' "$1" > "$C/proj/.codex/config.toml"; }
EDGE=opt/microsoft/msedge/msedge; [ "$PLAT" != darwin ] || EDGE="Applications/Microsoft Edge.app/Contents/MacOS/Microsoft Edge"
new_case; edge msedge; exe_at "$C/sys/$EDGE"
check "Edge wanted and there: ok, nothing run" "$(get "$(js 'm.ensure(cfg,env,{})' "$PW" QA_HARNESS=codex)" 'd.ok')$(log | wc -l | tr -d ' ')" "true0"
new_case; edge msedge
fails "Edge wanted and missing" "$(js 'm.ensure(cfg,env,{})' "$PW" QA_HARNESS=codex)" "install-browser msedge"
new_case; edge msedge; OUT="$(js 'm.ensure(cfg,env,{})' "$PW" QA_HARNESS=codex FAKE_NPX_EDGE="$C/sys/$EDGE")"
check "Edge wanted and installed: ok, other projects' browsers kept" "$(get "$OUT" 'd.ok')$([ -d "$C/home/.cache/ms-playwright/firefox-1200" ] && echo kept)" "truekept"
new_case; edge --with-deps
fails "an option in place of the browser name" "$(js 'm.ensure(cfg,env,{})' "$PW" QA_HARNESS=codex)" "--with-deps"
check "an option in place of the browser name: nothing run" "$(log | wc -l | tr -d ' ')" "0"
for v in "" "@latest"; do
  new_case; mkdir -p "$C/proj/.codex"
  printf '[mcp_servers.p]\nargs = ["-y", "@playwright/mcp%s", "--browser", "chromium"]\n' "$v" > "$C/proj/.codex/config.toml"
  OUT="$(js 'm.ensure(cfg,env,{})' "$PW" QA_HARNESS=codex)"
  contains "server '$v' without a fixed version: the pinned one's browser" "$(log)" "npx :: --yes @playwright/mcp@0.0.88 install-browser chromium"
  contains "server '$v' without a fixed version: says it may differ" "$(get "$OUT" 'd.ok+d.message')" "true"
  contains "server '$v' without a fixed version: names the pin" "$(get "$OUT" 'd.message')" "@playwright/mcp@0.0.88"
done
: > "$LOG"; OUT="$(js 'm.ensure(cfg,env,{})' "$ED" QA_HARNESS=codex)"
check "edited drivers on another harness: nothing run" "$(get "$OUT" 'd.ok')$(log | wc -l | tr -d ' ')" "true0"

echo "---"; echo "PASS=$PASS FAIL=$FAIL"; [[ "$FAIL" -eq 0 ]]
