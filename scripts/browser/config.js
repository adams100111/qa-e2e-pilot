'use strict';
// config.js — which browser driver a project uses.
//
// resolveDriver(projectDir, env) -> {
//   driver:           "agent-browser" | "playwright" | "both",
//   source:           "config"             browser.driver is set
//                   | "default"            no config, or no drivers[] entries
//                   | "bootstrap-default"  drivers[] is exactly the entry init-config.sh writes
//                   | "edited-drivers",    drivers[] was edited: keep today's Playwright
//   notice:           string | null        what changed for a config with no browser.driver
//   autoInstall:      boolean,
//   agentBrowserPath: string               absolute, or "" when not set
//   cdpEndpoint:      string | null        first drivers[] entry that attaches to a browser; an http,
//                                          https, ws or wss URL (a bare host:port is read as http)
//   playwrightServer: "auto" | "own"       "own": the project brings its own MCP server for driver
//                                          "playwright", so nothing is installed for it. Set by
//                                          browser.playwrightServer, or by a first drivers[] entry
//                                          whose server is not the kit's or the official plugin's
//   attach:           boolean              that entry is also the first one, so runs use it by default
// }
// Throws on an invalid value, an unreadable or malformed file, and an unsafe QA_RUN_ID.
//
// Files, first match wins:
//   1. .qa/runs/$QA_RUN_ID/effective-config.json
//   2. $QA_CONFIG                      pre-flight sets it: it runs before `latest` moves to the
//                                      new run, so `latest` may still name the previous one
//   3. .qa/runs/<latest>/effective-config.json   (not when QA_RUN_ID is set)
//   4. .qa/config.json
//
// No dependencies; Node 18 syntax.

const fs = require('fs');
const path = require('path');

const DRIVERS = ['agent-browser', 'playwright', 'both'];
const BOOTSTRAP_SERVERS = ['playwright', 'playwright-qa'];
const PLAYWRIGHT_SERVERS = ['auto', 'own'];
const OFFICIAL_PLUGIN = /plugin[_:]playwright(?![A-Za-z0-9-])/; // as in mcp__plugin_playwright_playwright

const NOTICE = 'This project has no browser.driver setting, so the run uses the default "both": '
  + 'agent-browser drives the browser, and Playwright covers what agent-browser cannot do. '
  + 'To keep Playwright only, add "browser": { "driver": "playwright" } to .qa/config.json, '
  + 'with "playwrightServer": "own" beside it if you start its MCP server yourself.';

function isObject(value) {
  return value !== null && typeof value === 'object' && !Array.isArray(value);
}

function isSafeRunId(id) {
  return id !== '' && id !== '.' && !id.startsWith('-') && !id.includes('..') && !/[\/\\\0-\x1f]/.test(id);
}

// Returns the parsed object, or null when the file does not exist.
function readJson(file) {
  let text;
  try {
    text = fs.readFileSync(file, 'utf8');
  } catch (err) {
    if (err.code === 'ENOENT' || err.code === 'ENOTDIR') return null;
    throw new Error(`cannot read ${file}: ${err.message}`);
  }
  let data;
  try {
    data = JSON.parse(text);
  } catch (err) {
    throw new Error(`invalid JSON in ${file}: ${err.message}`);
  }
  if (!isObject(data)) throw new Error(`${file} must hold a JSON object`);
  return data;
}

function latestRunId(projectDir) {
  let id;
  try {
    id = fs.readFileSync(path.join(projectDir, '.qa', 'runs', 'latest'), 'utf8').trim();
  } catch {
    return '';
  }
  // The hooks treat a bad pointer as "no active run"; so does this.
  return isSafeRunId(id) ? id : '';
}

function readConfig(projectDir, env) {
  const effective = (id) => readJson(path.join(projectDir, '.qa', 'runs', id, 'effective-config.json'));
  const runId = env.QA_RUN_ID || '';
  if (runId) {
    if (!isSafeRunId(runId)) throw new Error(`unsafe run id in QA_RUN_ID: ${JSON.stringify(runId)}`);
    const config = effective(runId);
    if (config) return config;
  }
  if (env.QA_CONFIG) {
    const file = path.resolve(projectDir, env.QA_CONFIG);
    const config = readJson(file);
    if (!config) throw new Error(`QA_CONFIG names a file that does not exist: ${file}`);
    return config;
  }
  if (!runId) {
    const latest = latestRunId(projectDir);
    const config = latest ? effective(latest) : null;
    if (config) return config;
  }
  return readJson(path.join(projectDir, '.qa', 'config.json'));
}

// Exactly the entry init-config.sh writes. Its jq filter `edited_drivers` states the same
// rule; keep the two in step (tests/init-config checks a round trip).
function isBootstrapEntry(entry) {
  return isObject(entry)
    && Object.keys(entry).sort().join(',') === 'id,preset,server'
    && entry.id === 'managed'
    && entry.preset === 'managed'
    && BOOTSTRAP_SERVERS.includes(entry.server);
}

function driverFromEntries(drivers) {
  if (drivers == null || (Array.isArray(drivers) && drivers.length === 0)) {
    return { driver: 'both', source: 'default' };
  }
  if (Array.isArray(drivers) && drivers.length === 1 && isBootstrapEntry(drivers[0])) {
    return { driver: 'both', source: 'bootstrap-default' };
  }
  return { driver: 'playwright', source: 'edited-drivers' };
}

// Same table as resolve_cdp_endpoint in skills/driving-browser-qa/scripts/preflight.sh.
// Change both together.
function presetEndpoint(preset) {
  if (preset === 'managed') return null;
  if (preset === 'windows+wsl') {
    let host = '';
    try {
      const match = /^nameserver\s+(\S+)/m.exec(fs.readFileSync('/etc/resolv.conf', 'utf8'));
      host = match ? match[1] : '';
    } catch { /* no resolv.conf: localhost, as in preflight.sh */ }
    if (host) return `http://${host}:9222`;
  }
  return 'http://localhost:9222';
}

// It is passed to other programs as an argument, so only a URL will do. The same pattern is in
// preflight.sh; change both together. The value is never shown: it can hold a password or a token.
const CDP_URL = /^(https?|wss?):\/\/([^\s\/?#@]*@)?([A-Za-z0-9._-]+|\[[0-9A-Fa-f:.]+\])(:[0-9]+)?(\/[^\s?#@]*)?([?#]\S*)?$/;

const BARE_ENDPOINT = /^([^\s\/?#@]*@)?([A-Za-z0-9._-]+|\[[0-9A-Fa-f:.]+\]):[0-9]+(\/[^\s?#@]*)?([?#]\S*)?$/;

function endpointUrl(value, i) {
  if (typeof value === 'string') {
    const url = !value.startsWith('-') && BARE_ENDPOINT.test(value) ? `http://${value}` : value;
    if (CDP_URL.test(url)) return url;
  }
  throw new Error(`drivers[${i}].cdpEndpoint must be an http://, https://, ws:// or wss:// URL, or host:port, with special characters in a password percent-encoded`);
}

// The entries with every cdpEndpoint checked and written as a URL.
function withEndpointUrls(drivers) {
  if (!Array.isArray(drivers)) return drivers;
  return drivers.map((entry, i) => (!isObject(entry) || entry.cdpEndpoint == null || entry.cdpEndpoint === ''
    ? entry : { ...entry, cdpEndpoint: endpointUrl(entry.cdpEndpoint, i) }));
}

// Runs use the first entry, so only its server says whose Playwright this is.
function namesOwnServer(drivers) {
  const server = Array.isArray(drivers) && isObject(drivers[0]) ? drivers[0].server : null;
  return typeof server === 'string' && server !== '' && !BOOTSTRAP_SERVERS.includes(server) && !OFFICIAL_PLUGIN.test(server);
}

function cdpEndpointOf(drivers) {
  if (!Array.isArray(drivers)) return null;
  for (const entry of drivers) {
    if (!isObject(entry)) continue;
    const endpoint = entry.cdpEndpoint || presetEndpoint(entry.preset || 'managed');
    if (endpoint) return endpoint;
  }
  return null;
}

function resolvePath(value, projectDir, env) {
  if (value === '') return '';
  if (value.startsWith('~/') && env.HOME) return path.join(env.HOME, value.slice(2));
  return path.resolve(projectDir, value);
}

function resolveDriver(projectDir, env = process.env) {
  const config = readConfig(projectDir, env);
  const browser = config && config.browser != null ? config.browser : {};
  if (!isObject(browser)) throw new Error('browser must be an object in the QA config');

  const { driver = null, autoInstall = null, agentBrowserPath = null, playwrightServer = null } = browser;
  if (driver !== null && !DRIVERS.includes(driver)) {
    throw new Error(`browser.driver ${JSON.stringify(driver)} is not valid; use one of: ${DRIVERS.join(', ')}`);
  }
  if (autoInstall !== null && typeof autoInstall !== 'boolean') {
    throw new Error('browser.autoInstall must be true or false');
  }
  if (agentBrowserPath !== null && typeof agentBrowserPath !== 'string') {
    throw new Error('browser.agentBrowserPath must be a string');
  }

  if (playwrightServer !== null && !PLAYWRIGHT_SERVERS.includes(playwrightServer)) {
    throw new Error(`browser.playwrightServer ${JSON.stringify(playwrightServer)} is not valid; use one of: ${PLAYWRIGHT_SERVERS.join(', ')}`);
  }

  const drivers = withEndpointUrls(config ? config.drivers : null);
  const chosen = driver !== null ? { driver, source: 'config' } : driverFromEntries(drivers);
  return {
    driver: chosen.driver,
    source: chosen.source,
    notice: config && driver === null && chosen.driver === 'both' ? NOTICE : null,
    autoInstall: autoInstall !== false,
    agentBrowserPath: resolvePath(agentBrowserPath || '', projectDir, env),
    cdpEndpoint: cdpEndpointOf(drivers),
    playwrightServer: playwrightServer === 'own' || namesOwnServer(drivers) ? 'own' : 'auto',
    attach: Array.isArray(drivers) && drivers.length > 0 && cdpEndpointOf(drivers.slice(0, 1)) !== null,
  };
}

module.exports = { resolveDriver, isSafeRunId };
