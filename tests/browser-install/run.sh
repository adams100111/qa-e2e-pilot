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
command -v node >/dev/null 2>&1 || { echo "ERROR: browser-install: node is required" >&2; exit 1; }
WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT

# The private PATH: the few real tools the fakes need, linked one by one, because the real npm
# and npx live beside node.
TOOLS="$WORK/tools"; mkdir -p "$TOOLS"
for t in node bash sh env cat mkdir chmod cp sleep dirname touch rm; do ln -s "$(command -v "$t")" "$TOOLS/$t"; done
PLAT="$(node -p 'process.platform')"; ARCH="$(node -p 'process.arch')"
NATIVE_PKG="$(node -e 'const l=process.platform==="linux"?(process.report.getReport().header.glibcVersionRuntime?"-gnu":"-musl"):"";console.log(`cli-${process.platform}-${process.arch}${l}`)')"

# A fake agent-browser. FAKE_AB_NEEDS: "browser" = no browser of its own, "sandbox" = Chrome's
# sandbox cannot start, "broken" = always fails.
fake_ab() { # <file> <version> <needs>
  mkdir -p "$(dirname "$1")"
  cat > "$1" <<AB
#!/usr/bin/env bash
if [ "\$1" = --version ]; then echo "agent-browser $2"; exit 0; fi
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
[ -z "${FAKE_NPM_SLEEP:-}" ] || sleep "$FAKE_NPM_SLEEP"
[ -z "${FAKE_NPM_FAIL:-}" ] || { echo "npm error code E404 no such package" >&2; exit 1; }
prefix=""; prev=""
for a in "$@"; do [ "$prev" = --prefix ] && prefix="$a"; prev="$a"; done
case "$*" in
  *agent-browser@*)
    [ ! -d "$prefix/node_modules/@agent-browser/$NATIVE_PKG" ] || { echo "up to date"; exit 0; }
    mkdir -p "$prefix/node_modules/agent-browser"
    [ -n "${FAKE_NPM_NO_NATIVE:-}" ] && exit 0
    mkdir -p "$prefix/node_modules/@agent-browser/$NATIVE_PKG/bin"
    cp "$CASE/native" "$prefix/node_modules/@agent-browser/$NATIVE_PKG/bin/agent-browser"
    chmod 644 "$prefix/node_modules/@agent-browser/$NATIVE_PKG/bin/agent-browser" ;;
  *@playwright/mcp@*)
    [ ! -d "$prefix/node_modules/@playwright/mcp" ] || { echo "up to date"; exit 0; }
    mkdir -p "$prefix/node_modules/playwright-core"; echo '{}' > "$prefix/node_modules/playwright-core/package.json"
    mkdir -p "$prefix/node_modules/@playwright/mcp"
    echo '{"name":"@playwright/mcp","version":"0.0.88"}' > "$prefix/node_modules/@playwright/mcp/package.json"
    echo '//' > "$prefix/node_modules/@playwright/mcp/cli.js" ;;
esac
NPM
  cat > "$BIN/npx" <<'NPX'
#!/usr/bin/env bash
echo "npx :: $*" >> "$LOG"
[ -z "${FAKE_NPX_FAIL:-}" ] || { echo "Error: getaddrinfo ENOTFOUND cdn.playwright.dev" >&2; exit 1; }
cache="$HOME/.cache/ms-playwright"
case "$*" in
  *--dry-run*) echo "  Install location:    $cache/chromium-1300"; exit 0 ;;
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
js() {
  local expr="$1" over="${2:-{\}}"; shift; [ $# -gt 0 ] && shift
  ( cd "$C/proj" && env -i PATH="$BIN:$TOOLS" HOME="$C/home" LOG="$LOG" CASE="$C" NATIVE_PKG="$NATIVE_PKG" \
    QA_BROWSER_HOME="$KIT" QA_BROWSER_TEST=1 QA_BROWSER_SYSROOT="$C/sys" "$@" node -e '
    const m = require(process.argv[1]); const env = process.env;
    const cfg = Object.assign({ driver: "both", source: "config", notice: null, autoInstall: true,
      agentBrowserPath: "", cdpEndpoint: null }, JSON.parse(process.argv[2]));
    const v = eval(process.argv[3]);
    console.log(typeof v === "string" ? v : JSON.stringify(v));' "$MOD" "$over" "$expr" 2>&1 )
}
get() { node -e 'let d;try{d=JSON.parse(process.argv[1])}catch(e){console.log("NOT JSON: "+process.argv[1]);process.exit()}
  const v=eval(process.argv[2]);console.log(typeof v==="string"?v:JSON.stringify(v))' "$1" "$2"; }
log() { cat "$LOG"; }
KIT_AB() { echo "$KIT/node_modules/@agent-browser/$NATIVE_PKG/bin/agent-browser"; }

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
new_case
check "findAgentBrowser: nothing -> null" "$(js 'm.findAgentBrowser(cfg,env)')" "null"
fake_ab "$(KIT_AB)" 0.45.1 browser; shell_at "$C/home/.cache/ms-playwright" 1260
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
contains "npm: prefix and version" "$(log)" "--prefix $KIT agent-browser@0.45.1"
contains "npm: optional packages are asked for (they hold the binary)" "$(log)" "--include=optional"
contains "browser: exact Playwright command" "$(log)" "npx :: --yes playwright install --only-shell chromium"
contains "the kit copy was started once to prove it works" "$(log)" "exe=$C/home/.cache/ms-playwright/chromium_headless_shell-1300/"
contains "the proof runs in its own namespace" "$(log)" "ns=qa-e2e-pilot-check"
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
contains "headed: full chromium is installed" "$(log)" "npx :: --yes playwright install chromium"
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
contains "autoInstall:false: browser command given" "$(get "$OUT" 'd.commands.join("\n")')" "npx --yes playwright install --only-shell chromium"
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
contains "browser download failure: its error is shown" "$(get "$OUT" 'd.ok+d.message')" "ENOTFOUND"
new_case; OUT="$(js 'm.ensure(cfg,env,{})' '{}' FAKE_NPM_SLEEP=5 QA_BROWSER_INSTALL_TIMEOUT_MS=300)"
contains "a hung install is stopped" "$(get "$OUT" 'd.ok+d.message')" "timed out"
new_case; OUT="$(js 'm.ensure(cfg,env,{})' '{}' QA_BROWSER_NODE_VERSION=20.11.0)"
contains "Node 20: says Node 22 is needed" "$(get "$OUT" 'd.ok+d.message')" "Node 22"
contains "Node 20: and names the running version" "$(get "$OUT" 'd.message')" "20.11.0"
check "Node 20: npm was not run" "$(log | grep -c '^npm')" "0"
new_case; rm "$BIN/npm"; OUT="$(js 'm.ensure(cfg,env,{})')"
contains "no npm on PATH: says so" "$(get "$OUT" 'd.ok+d.message')" "npm is not on PATH"
new_case; fake_ab "$C/native" 0.45.1 broken; OUT="$(js 'm.ensure(cfg,env,{})')"
contains "a browser that cannot start: not ok, with the tool's own error" "$(get "$OUT" 'd.ok+d.message')" "libnss3.so"

# A damaged or outdated kit copy is repaired. Real npm calls it "up to date", as the fake does.
for damage in empty truncated old; do
  new_case; shell_at "$C/home/.cache/ms-playwright" 1260; js 'm.ensure(cfg,env,{})' >/dev/null; : > "$LOG"
  case "$damage" in
    empty) : > "$(KIT_AB)" ;;
    truncated) printf 'garbage' > "$(KIT_AB)" ;;
    old) fake_ab "$(KIT_AB)" 0.45.0 "" ;;
  esac
  OUT="$(js 'm.ensure(cfg,env,{})')"
  check "kit copy $damage: reinstalled and usable" "$(get "$OUT" 'd.ok')$(log | grep -c '^npm')$(js 'm.findAgentBrowser(cfg,env).version')" "true10.45.1"
  not_contains "kit copy $damage: no claim that it was left alone" "$(get "$OUT" 'd.message')" "left as it is"
done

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
new_case; mkdir -p "$KIT/.install.lock"
printf '{"pid":%s,"host":"%s","token":"t1","at":%s}' "$DEAD" "$(node -p 'os.hostname()')" "$(node -p 'Date.now()')" > "$KIT/.install.lock/holder.json"
check "a lock left by a dead process is taken over" "$(js 'm.ensure(cfg,env,{}).ok')" "true"
new_case; mkdir -p "$KIT/.install.lock"
printf '{"pid":%s,"host":"%s","token":"t2","at":%s}' "$$" "$(node -p 'os.hostname()')" "$(node -p 'Date.now()')" > "$KIT/.install.lock/holder.json"
OUT="$(js 'm.ensure(cfg,env,{})' '{}' QA_BROWSER_LOCK_WAIT_MS=300)"
contains "a live holder is respected, and the wait is bounded" "$(get "$OUT" 'd.ok+d.message')" "pid $$"
check "a live holder's lock is left alone" "$([ -f "$KIT/.install.lock/holder.json" ] && echo yes)$(log | grep -c '^npm')" "yes0"

# === Playwright as fallback =================================================
new_case
check "playwrightMcp before install: pinned npx" "$(js 'm.playwrightMcp(env).join(" ")')" "npx --yes @playwright/mcp@0.0.88"
OUT="$(js 'm.ensure(cfg,env,{need:"playwright-fallback"})')"
check "fallback: ok, one npm install, no browser download" "$(get "$OUT" 'd.ok')$(log | grep -c '^npm')$(log | grep -c '^npx')" "true10"
contains "fallback: pinned version" "$(log)" "@playwright/mcp@0.0.88"
contains "playwrightMcp after install: the kit copy, no npx" "$(js 'm.playwrightMcp(env).join(" ")')" "$KIT/node_modules/@playwright/mcp/cli.js"
: > "$LOG"; js 'm.ensure(cfg,env,{need:"playwright-fallback"})' >/dev/null
check "fallback: installed once" "$(log | wc -l | tr -d ' ')" "0"
rm -r "$KIT/node_modules/playwright-core"
check "fallback with a missing dependency: reinstalled" "$(get "$(js 'm.ensure(cfg,env,{need:"playwright-fallback"})')" 'd.ok')$(log | grep -c '^npm')" "true1"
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
contains "plugin install failure: its error" "$(get "$OUT" 'd.ok+d.message')" "marketplace not found"
new_case; fake_claude '[{"id":"playwright@claude-plugins-official","enabled":false}]'
OUT="$(js 'm.ensure(cfg,env,{})' "$PW" CLAUDECODE=1)"
contains "a plugin the user disabled is reported, not switched on" "$(get "$OUT" 'd.ok+d.commands.join()')$(log | grep -cE 'plugin (install|enable)')" "falseclaude plugin enable playwright@claude-plugins-official0"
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
rm -rf "$C/home/.cache"; : > "$LOG"; OUT="$(js 'm.ensure(cfg,env,{})' "$PW" QA_HARNESS=codex)"
check "server set to chromium and it is missing: installed, no restart" "$(get "$OUT" 'd.ok+""+d.restartRequired')$(log | grep -vc dry-run)" "truefalse1"
: > "$LOG"; OUT="$(js 'm.ensure(cfg,env,{})' "$ED" QA_HARNESS=codex)"
check "edited drivers on another harness: nothing run" "$(get "$OUT" 'd.ok')$(log | wc -l | tr -d ' ')" "true0"

echo "---"; echo "PASS=$PASS FAIL=$FAIL"; [[ "$FAIL" -eq 0 ]]
