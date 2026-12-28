#!/usr/bin/env bash
# preflight.sh — QA pre-flight gate for qa-e2e-pilot.
# Inspired by opslane/verify's pure-bash preflight pattern (credited in README);
# reimplemented with driver enumeration, build-id capture, and cross-origin detection.
#
# Reads: .qa/config.json (baseUrl, browser, drivers[], auth.storageState)
# Installs what the configured browser driver is missing (browser.autoInstall, section 5a), so a
# first run can take several minutes.
# Exits 0 = all clear; non-zero = abort (reason printed).
#
# Degrades gracefully when jq is absent — falls back to node if present, else grep.

set -euo pipefail

CONFIG_FILE="${QA_CONFIG:-.qa/config.json}"
WARN_STALE_MINUTES="${QA_BUILD_STALE_MINUTES:-30}"

RED='\033[0;31m'; YELLOW='\033[1;33m'; GREEN='\033[0;32m'; RESET='\033[0m'
info()  { printf "${GREEN}[preflight]${RESET} %s\n" "$*"; }
warn()  { printf "${YELLOW}[preflight WARN]${RESET} %s\n" "$*"; }
abort() { printf "${RED}[preflight ABORT]${RESET} %s\n" "$*" >&2; exit 1; }

# ── 1. Config file ──────────────────────────────────────────────────────────
[[ -f "$CONFIG_FILE" ]] || abort "Config not found: $CONFIG_FILE — create it from .qa/config.json.example"

# ── 2. JSON reader (jq → node → grep fallback) ──────────────────────────────
jq_get() {
  # $1 = jq filter (e.g. '.baseUrl'), $2 = default value
  local filter="$1" default="${2:-}"
  if command -v jq &>/dev/null; then
    jq -r "$filter // empty" "$CONFIG_FILE" 2>/dev/null || echo "$default"
  elif command -v node &>/dev/null; then
    node -e "
      try {
        const c = require('fs').readFileSync('$CONFIG_FILE','utf8');
        // simple dotted key extraction (built-ins only — no external deps)
        const keys = '$filter'.replace(/^\./,'').split('.');
        let cur = JSON.parse(c);
        for (const k of keys) { cur = cur == null ? null : cur[k]; }
        process.stdout.write(cur == null ? '' : String(cur));
      } catch(e) { process.stdout.write(''); }
    " 2>/dev/null || echo "$default"
  else
    # last resort: grep for quoted value on a best-effort basis
    grep -o "\"${filter##*.}\"[[:space:]]*:[[:space:]]*\"[^\"]*\"" "$CONFIG_FILE" \
      | head -1 | sed 's/.*: *"\([^"]*\)".*/\1/' || echo "$default"
  fi
}

BASE_URL=$(jq_get '.baseUrl' '')
[[ -n "$BASE_URL" ]] || abort "baseUrl is empty in $CONFIG_FILE"

AUTH_STATE=$(jq_get '.auth.storageState' '')

# ── 3. App liveness ──────────────────────────────────────────────────────────
info "Checking app liveness: $BASE_URL"
# curl prints "000" to stdout on a connection failure; capture it cleanly without
# appending a second "000" (|| true keeps set -e happy on curl's non-zero exit).
HTTP_STATUS=$(curl -s -o /dev/null -w "%{http_code}" --max-time 10 "$BASE_URL" 2>/dev/null || true)
[[ -n "$HTTP_STATUS" ]] || HTTP_STATUS="000"
case "$HTTP_STATUS" in
  2*|3*) info "App responded: HTTP $HTTP_STATUS" ;;
  000)   abort "App unreachable at $BASE_URL (curl timed out or connection refused)" ;;
  *)     abort "App returned HTTP $HTTP_STATUS at $BASE_URL — is it running?" ;;
esac

# ── 4. Auth / storageState check ─────────────────────────────────────────────
if [[ -n "$AUTH_STATE" ]]; then
  if [[ -f "$AUTH_STATE" ]]; then
    info "storageState found: $AUTH_STATE"
    # Warn if file is older than WARN_STALE_MINUTES (sessions expire).
    if command -v find &>/dev/null; then
      STALE=$(find "$AUTH_STATE" -mmin +"$WARN_STALE_MINUTES" 2>/dev/null || true)
      [[ -z "$STALE" ]] || warn "storageState is older than ${WARN_STALE_MINUTES}m — session may have expired"
    fi
  else
    abort "auth.storageState path set but file not found: $AUTH_STATE — run auth capture first"
  fi
else
  warn "auth.storageState not configured — criteria requiring auth will be blocked"
fi

# ── 5a. Browser driver: resolve it and make it available ─────────────────────
# After the liveness and auth checks, so a dead app never triggers an install.
# DRIVER stays "unknown" when it cannot be resolved here; the rest then behaves
# as it does for Playwright.
DRIVER="unknown"

# The engine's scripts/browser. Skills may be linked (scripts/install.sh) or
# copied without the engine's scripts/, so: real path, path as called, plugin root.
find_browser_dir() {
  local here="${BASH_SOURCE[0]%/*}" root
  [[ "$here" != "${BASH_SOURCE[0]}" ]] || here="."
  for root in "$(cd "$here" && pwd -P)/../../.." "$(cd "$here" && pwd -L)/../../.." "${CLAUDE_PLUGIN_ROOT:-}"; do
    [[ -n "$root" && -f "$root/scripts/browser/install.js" ]] || continue
    (cd "$root/scripts/browser" && pwd -P)
    return 0
  done
  return 1
}

# Prints "<kind>\t<text>" lines: driver | info | warn | abort, then "done". Its exit status is lost in
# the process substitution below, so a missing "done" is how a killed node shows. QA_CONFIG is passed on because
# .qa/runs/latest may still name the previous run at this point.
resolve_and_ensure_driver() {
  QA_CONFIG="$CONFIG_FILE" node -e '
    const fs = require("fs");
    const dir = process.argv[1];
    const say = (kind, text) => {
      for (const line of String(text).split("\n")) fs.writeSync(1, `${kind}\t${line}\n`);
    };
    try {
      const { resolveDriver } = require(`${dir}/config.js`);
      const { ensure, findAgentBrowser } = require(`${dir}/install.js`);
      const cfg = resolveDriver(process.cwd(), process.env);
      say("driver", cfg.driver);
      say("info", `Browser driver: ${cfg.driver} (${cfg.source})`);
      if (cfg.notice) say("info", cfg.notice);
      const result = ensure(cfg, process.env, { log: (line) => say("info", line) });
      const usable = result.ok && !result.restartRequired;
      if (result.message) say(usable ? "warn" : "abort", result.message);
      else if (!usable) say("abort", `The ${cfg.driver} browser driver is not available`);
      if (usable && cfg.driver !== "playwright") {
        const found = findAgentBrowser(cfg, process.env);
        say("info", `agent-browser ${found.version} (${found.path}) — OK`);
      }
    } catch (err) {
      say("abort", err.message);
    }
    say("done", "");
  ' "$1"
}

if ! command -v node &>/dev/null; then
  warn "node not found — the browser driver was not resolved or checked; agent-browser cannot be driven without node"
elif ! BROWSER_DIR="$(find_browser_dir)"; then
  warn "scripts/browser not found beside this skill — the browser driver was not resolved or checked"
else
  DRIVER_ERROR=""; DRIVER_CHECKED=0
  while IFS=$'\t' read -r kind text; do
    case "$kind" in
      driver) DRIVER="$text" ;;
      info)   info "$text" ;;
      warn)   warn "$text" ;;
      done)   DRIVER_CHECKED=1 ;;
      abort)  DRIVER_ERROR="${DRIVER_ERROR:+$DRIVER_ERROR$'\n'}$text" ;;
    esac
  done < <(resolve_and_ensure_driver "$BROWSER_DIR")
  [[ -z "$DRIVER_ERROR" ]] || abort "$DRIVER_ERROR"
  [[ "$DRIVER_CHECKED" -eq 1 ]] || abort "The browser driver check did not finish (node stopped early) — run pre-flight again"
fi

# ── 5b. Driver enumeration and ping ──────────────────────────────────────────
# Resolve CDP endpoint per platform preset.
# scripts/browser/config.js presetEndpoint() holds the same table; change both together.
resolve_cdp_endpoint() {
  local preset="$1"
  case "$preset" in
    managed)       echo "managed" ;;
    windows+wsl)
      # Reach the Windows host's Chrome from inside WSL. On mirrored networking,
      # localhost bridges to Windows (set cdpEndpoint to override with localhost);
      # on NAT-mode WSL2 the Windows host is the resolv.conf nameserver.
      local host
      host=$(awk '/^nameserver/{print $2; exit}' /etc/resolv.conf 2>/dev/null)
      [[ -n "$host" ]] && echo "http://${host}:9222" || echo "http://localhost:9222" ;;
    windows)       echo "http://localhost:9222" ;;
    wsl)           echo "http://localhost:9222" ;;   # a CDP server running inside WSL itself
    linux)         echo "http://localhost:9222" ;;
    mac)           echo "http://localhost:9222" ;;
    *)             echo "http://localhost:9222" ;;
  esac
}

ping_driver() {
  local label="$1" endpoint="$2"
  if [[ "$endpoint" == "managed" ]]; then
    case "$DRIVER" in
      agent-browser|both) info "Driver [$label]: managed browser (agent-browser) — OK" ;;
      *)                  info "Driver [$label]: managed Playwright (zero-config) — OK" ;;
    esac
    return 0
  fi
  # The same patterns as BARE_ENDPOINT and CDP_URL in scripts/browser/config.js. The value itself is never printed: it
  # can hold a password or a token, also in the path or the query.
  local url_re='^(https?|wss?)://([^[:space:]/?#@]*@)?([A-Za-z0-9._-]+|\[[0-9A-Fa-f:.]+\])(:[0-9]+)?(/[^[:space:]?#@]*)?([?#][^[:space:]]*)?$'
  local bare_re='^([^[:space:]/?#@]*@)?([A-Za-z0-9._-]+|\[[0-9A-Fa-f:.]+\]):[0-9]+(/[^[:space:]?#@]*)?([?#][^[:space:]]*)?$'
  if [[ "$endpoint" != -* && "$endpoint" =~ $bare_re ]]; then endpoint="http://$endpoint"; fi
  [[ "$endpoint" =~ $url_re ]] \
    || abort "Driver [$label]: cdpEndpoint must be an http://, https://, ws:// or wss:// URL, or host:port, with special characters in a password percent-encoded"
  local scheme="${BASH_REMATCH[1]}" login="${BASH_REMATCH[2]}" host="${BASH_REMATCH[3]}${BASH_REMATCH[4]}"
  local base="${BASH_REMATCH[5]%/}" query="${BASH_REMATCH[6]%%#*}"
  endpoint="$scheme://$host"
  # A ws(s) URL names one browser or a gateway; the version is asked over http at the same host.
  case "$scheme" in ws) scheme=http; base="" ;; wss) scheme=https; base="" ;; esac
  local status
  status=$(curl -s -g -o /dev/null -w "%{http_code}" --max-time 5 -- "$scheme://$login$host$base/json/version$query" 2>/dev/null || true)
  [[ -n "$status" ]] || status="000"
  case "$status" in
    2*) info  "Driver [$label]: CDP at $endpoint — OK (HTTP $status)" ;;
    000) warn "Driver [$label]: CDP at $endpoint — unreachable (HTTP 000); criteria using this driver will be blocked" ;;
    *)   warn "Driver [$label]: CDP at $endpoint — HTTP $status; may not be available" ;;
  esac
}

# Extract driver array with jq, node, or a simple grep-based approach.
if command -v jq &>/dev/null; then
  DRIVER_COUNT=$(jq '.drivers | length' "$CONFIG_FILE" 2>/dev/null || echo 0)
  for idx in $(seq 0 $((DRIVER_COUNT - 1))); do
    DRV_ID=$(jq -r ".drivers[$idx].id // \"driver-$idx\"" "$CONFIG_FILE")
    DRV_PRESET=$(jq -r ".drivers[$idx].preset // \"managed\"" "$CONFIG_FILE")
    DRV_CDP=$(jq -r ".drivers[$idx].cdpEndpoint // empty" "$CONFIG_FILE")
    # An explicit cdpEndpoint overrides the preset-resolved endpoint.
    if [[ -n "$DRV_CDP" ]]; then ENDPOINT="$DRV_CDP"; else ENDPOINT=$(resolve_cdp_endpoint "$DRV_PRESET"); fi
    ping_driver "$DRV_ID" "$ENDPOINT"
  done
elif command -v node &>/dev/null; then
  node -e "
    const c = JSON.parse(require('fs').readFileSync('$CONFIG_FILE','utf8'));
    const drivers = c.drivers || [];
    drivers.forEach((d,i) => {
      process.stdout.write((d.id||'driver-'+i) + '|' + (d.preset||'managed') + '|' + (d.cdpEndpoint||'') + '\n');
    });
  " 2>/dev/null | while IFS='|' read -r id preset cdp; do
    if [[ -n "$cdp" ]]; then ENDPOINT="$cdp"; else ENDPOINT=$(resolve_cdp_endpoint "$preset"); fi
    ping_driver "$id" "$ENDPOINT"
  done
else
  warn "jq and node not found — skipping driver enumeration; defaulting to managed Playwright"
fi

# ── 6. Cross-origin capability detection ─────────────────────────────────────
API_ORIGIN=$(jq_get '.apiOrigin' '')
if [[ -n "$API_ORIGIN" ]] && [[ "$API_ORIGIN" != "$BASE_URL" ]]; then
  info "Cross-origin API detected: $API_ORIGIN — probing will use session cookies; verify CORS allows credentials"
fi

# ── 7. Build / deploy ID freshness ───────────────────────────────────────────
info "Checking deployed build ID..."
# Try Vercel dpl_ hash in headers or well-known asset.
BUILD_ID=""
BUILD_SOURCE=""

# Vercel: x-vercel-deployment-url or x-deployment-id header.
VERCEL_HDR=$(curl -sI --max-time 8 "$BASE_URL" 2>/dev/null \
  | grep -i 'x-vercel-deployment-id\|x-deployment-id\|x-vercel-id' \
  | head -1 | tr -d '\r' || true)
if [[ -n "$VERCEL_HDR" ]]; then
  BUILD_ID=$(echo "$VERCEL_HDR" | sed 's/.*: *//')
  BUILD_SOURCE="Vercel header"
fi

# Next.js: /_next/static/chunks/main-*.js build hash.
if [[ -z "$BUILD_ID" ]]; then
  NEXT_MANIFEST=$(curl -s --max-time 8 "${BASE_URL}/_next/static/chunks/main-app.js" 2>/dev/null \
    | grep -o '"buildId":"[^"]*"' | head -1 | sed 's/"buildId":"//;s/"//' || true)
  if [[ -n "$NEXT_MANIFEST" ]]; then
    BUILD_ID="$NEXT_MANIFEST"
    BUILD_SOURCE="Next.js buildId"
  fi
fi

# Generic: ETag or Last-Modified.
if [[ -z "$BUILD_ID" ]]; then
  ETAG=$(curl -sI --max-time 8 "$BASE_URL" 2>/dev/null | grep -i '^etag:' | head -1 | tr -d '\r' | sed 's/.*: *//' || true)
  if [[ -n "$ETAG" ]]; then
    BUILD_ID="$ETAG"
    BUILD_SOURCE="ETag"
  fi
fi

if [[ -n "$BUILD_ID" ]]; then
  PREVIOUS_ID_FILE=".qa/runs/.last-build-id"
  if [[ -f "$PREVIOUS_ID_FILE" ]]; then
    PREVIOUS_ID=$(cat "$PREVIOUS_ID_FILE")
    if [[ "$PREVIOUS_ID" == "$BUILD_ID" ]]; then
      warn "Build ID unchanged since last run ($BUILD_ID via $BUILD_SOURCE) — if a fix was expected, it may not be deployed yet"
    else
      info "Build ID changed: $PREVIOUS_ID → $BUILD_ID ($BUILD_SOURCE) — fix appears deployed"
    fi
  else
    info "Build ID: $BUILD_ID ($BUILD_SOURCE) — recorded for next run"
  fi
  mkdir -p .qa/runs
  printf '%s' "$BUILD_ID" > "$PREVIOUS_ID_FILE"
else
  warn "Could not detect build/deploy ID — cannot confirm fix is live"
fi

# ── 7b. Production-target safety warning ──────────────────────────────────────
# Mirror detect-stack.sh's environment inference: explicit config wins; else infer
# production from a non-localhost baseUrl with no seedable-env marker.
ENV_CFG=$(jq_get '.environment' 'auto')
SEED_MARKER=$(jq_get '.seedableEnvMarker' '')
if [[ "$SEED_MARKER" == "QA_DISPOSABLE_ENV" ]]; then
  warn "seedableEnvMarker is the historical bootstrap default sentinel 'QA_DISPOSABLE_ENV' — treated as NOT disposable (it was never a deliberate opt-in). Set a custom marker string to mark this environment disposable."
  SEED_MARKER=""
fi
IS_PROD=0
if [[ "$ENV_CFG" == "production" ]]; then
  IS_PROD=1
elif [[ "$ENV_CFG" != "disposable" ]]; then
  case "$BASE_URL" in
    *localhost*|*127.0.0.1*|*.ddev.site*) IS_PROD=0 ;;
    *) [[ -z "$SEED_MARKER" ]] && IS_PROD=1 ;;
  esac
fi
if [[ "$IS_PROD" -eq 1 ]]; then
  warn "PRODUCTION target ($BASE_URL): API writes will be forced OFF and black-box crawl stays off unless allowBlackboxCrawl=true. Use a DEDICATED test account/tenant — the run drives a real authenticated session against real data."
fi

# ── 7c. Independent action log (--save-session) ──────────────────────────────
# humanInteraction.saveSession (default true) only ENABLES Check 0; the
# Playwright MCP must actually be launched with --save-session (or
# PLAYWRIGHT_MCP_SAVE_SESSION) for a session log to exist. Two real runs set
# the flag, never got a log, and degraded silently. Detect it here, up front.
# Detection is best-effort and never aborts: the env var wins; otherwise the
# MCP config files a harness reads are scanned for a Playwright server entry
# carrying --save-session. (The capture hook re-checks for a real log at the
# run's 3rd browser call.)
# Only for the Playwright driver: agent-browser keeps its own action log.
# (not jq_get: its `// empty` would turn an explicit false into "unset")
if command -v jq &>/dev/null; then
  SAVE_SESSION_CFG=$(jq -r 'if .humanInteraction.saveSession == false then "false" else "true" end' "$CONFIG_FILE" 2>/dev/null || echo true)
elif command -v node &>/dev/null; then
  SAVE_SESSION_CFG=$(node -e "try { const c = JSON.parse(require('fs').readFileSync('$CONFIG_FILE','utf8')); process.stdout.write(((c.humanInteraction||{}).saveSession === false) ? 'false' : 'true'); } catch (e) { process.stdout.write('true'); }" 2>/dev/null || echo true)
else
  SAVE_SESSION_CFG=true
  grep -q '"saveSession"[[:space:]]*:[[:space:]]*false' "$CONFIG_FILE" 2>/dev/null && SAVE_SESSION_CFG=false
fi
if [[ "$SAVE_SESSION_CFG" != "false" && "$DRIVER" != "agent-browser" && "$DRIVER" != "both" ]]; then
  SS_STATE="absent"
  case "$(printf '%s' "${PLAYWRIGHT_MCP_SAVE_SESSION:-}" | tr '[:upper:]' '[:lower:]')" in
    1|true|yes|on) SS_STATE="detected (PLAYWRIGHT_MCP_SAVE_SESSION)" ;;
  esac
  if [[ "$SS_STATE" == "absent" ]]; then
    SS_CANDIDATES=(".mcp.json" "$HOME/.claude.json" "$HOME/.codex/config.toml" "opencode.json" "$HOME/.config/opencode/opencode.json")
    if [[ -n "${QA_PLAYWRIGHT_MCP_CONFIG:-}" ]]; then SS_CANDIDATES+=("$QA_PLAYWRIGHT_MCP_CONFIG"); fi
    while IFS= read -r f; do [[ -n "$f" ]] && SS_CANDIDATES+=("$f"); done < <(find "$HOME/.claude/plugins" -maxdepth 6 -name '.mcp.json' -path '*playwright*' 2>/dev/null | head -20)
    for f in "${SS_CANDIDATES[@]}"; do
      [[ -f "$f" ]] || continue
      if grep -q 'playwright' "$f" 2>/dev/null && grep -q -- '--save-session' "$f" 2>/dev/null; then
        SS_STATE="detected ($f)"
        break
      fi
    done
  fi
  if [[ "$SS_STATE" == absent ]]; then
    warn "save-session: absent — humanInteraction.saveSession is on, but the Playwright MCP does not appear to be launched with --save-session, so Check 0 (independent reconciliation of each human-action act) will be UNAVAILABLE and every human-action pass keeps only the act lint + fingerprints. Enable it: start the harness with PLAYWRIGHT_MCP_SAVE_SESSION=true PLAYWRIGHT_MCP_OUTPUT_DIR=.playwright-mcp in its environment, or add \"--save-session\", \"--output-dir\", \".playwright-mcp\" to the args of a Playwright MCP server you control. To accept the degrade, set humanInteraction.saveSession:false."
  else
    info "save-session: ${SS_STATE}"
  fi
fi

# ── 8. Final verdict ─────────────────────────────────────────────────────────
info "Pre-flight complete — app is live, drivers enumerated. Proceed with the run."
exit 0
