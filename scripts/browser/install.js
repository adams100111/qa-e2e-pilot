'use strict';
// install.js — find what the configured browser driver needs, and install only what is missing.
//
//   findAgentBrowser(cfg, env, {headed}?) -> { path, version, source, env } | null
//       source: "config" (browser.agentBrowserPath) | "path" | "kit". `env` holds the variables
//       to add when starting it; it is {} for a copy that works by itself.
//   findChromium(env, {headed}?) -> { path, source } | null
//       source: "env" | "playwright" | "system".
//   playwrightMcp(env) -> argv that starts the pinned Playwright MCP (kit copy, else npx).
//   ensure(cfg, env, {need, headed, projectDir, log}?) -> {
//       ok, driver, actions: [], missing: [], commands: [], restartRequired, message }
//       need: "agent-browser" | "playwright" | "playwright-fallback"; default: the one cfg.driver
//       starts with. ok means usable NOW, so it is false when restartRequired is true.
//       `message` carries what the operator should read, also when ok. Synchronous.
//
// Rules:
//   - installs only what is missing; never upgrades, replaces or edits a copy it did not install;
//   - writes and deletes only in a directory it created or found empty (KIT_MARKER);
//   - a new kit copy is built beside the old one and replaces it only when it works;
//   - never deletes browsers from Playwright's cache, which other projects use too;
//   - never runs `agent-browser install`, `upgrade` or `doctor --fix`;
//   - Playwright as fallback is not installed up front, only on need "playwright-fallback";
//   - with cfg.source "edited-drivers" (a project set up for Playwright before browser.driver
//     existed) it only looks and reports;
//   - with cfg.playwrightServer "own" it installs nothing for driver "playwright" and never fails;
//   - every child process gets the `env` argument, never process.env.
//
// Environment:
//   QA_BROWSER_HOME                kit directory (default $HOME/.local/share/qa-e2e-pilot/browser)
//   QA_BROWSER_INSTALL_TIMEOUT_MS  limit for each install step
//   QA_BROWSER_LOCK_WAIT_MS        how long to wait for another run's install
//   AGENT_BROWSER_KEEP_SANDBOX     set: never add --no-sandbox
//   QA_HARNESS                     claude | codex | pi | opencode, when it cannot be detected
//   QA_BROWSER_SYSROOT, QA_BROWSER_NODE_VERSION   only with QA_BROWSER_TEST=1 (the suites)
//
// No dependencies; Node 18 syntax (agent-browser's npm package itself needs Node 22).

const fs = require('fs');
const os = require('os');
const path = require('path');
const { spawnSync } = require('child_process');
const { startedAt, isSameProcess, isSameGroup, holderOf } = require('./processes.js');

const AGENT_BROWSER_VERSION = '0.45.1';
const PLAYWRIGHT_MCP_VERSION = '0.0.88';
// The Playwright that @playwright/mcp@0.0.88 depends on (npm view @playwright/mcp@0.0.88
// dependencies). Change both together: it decides which browser builds are downloaded.
const PLAYWRIGHT_VERSION = '1.67.0-alpha-2026-12-17';
const AGENT_BROWSER_SPEC = `agent-browser@${AGENT_BROWSER_VERSION}`;
const PLAYWRIGHT_MCP_SPEC = `@playwright/mcp@${PLAYWRIGHT_MCP_VERSION}`;
const PLAYWRIGHT_SPEC = `playwright@${PLAYWRIGHT_VERSION}`;
const CLAUDE_PLUGIN = 'playwright@claude-plugins-official';
const MIN_NODE_MAJOR = 22;

const MINUTE = 60 * 1000;
const NPM_TIMEOUT = 5 * MINUTE;
const BROWSER_TIMEOUT = 10 * MINUTE;
const CHECK_TIMEOUT = MINUTE;

// ── small helpers ───────────────────────────────────────────────────────────

function homeOf(env) {
  return env.HOME || os.homedir();
}

function kitDir(env) {
  return path.resolve(env.QA_BROWSER_HOME || path.join(homeOf(env), '.local', 'share', 'qa-e2e-pilot', 'browser'));
}

const KIT_MARKER = '.qa-e2e-pilot-kit';

// Each package has its own directory in the kit, so that one can be replaced without the other.
const AGENT_BROWSER_DIR = 'agent-browser';
const PLAYWRIGHT_MCP_DIR = 'playwright-mcp';
// In a package directory: npm finished there. Without it, npm may have been killed halfway, and
// such a copy can still start and print its version.
const INSTALLED = '.installed';

function lstat(file) {
  try {
    return fs.lstatSync(file);
  } catch (err) {
    if (err.code === 'ENOENT' || err.code === 'ENOTDIR') return null;
    throw err;
  }
}

// Null when the kit may read, install and delete here; else the reason it may not.
function kitDirProblem(env) {
  const dir = kitDir(env);
  const isMarked = () => {
    const marker = lstat(path.join(dir, KIT_MARKER));
    return marker !== null && marker.isFile();
  };
  // Looked at again after listing: another first run may have marked and filled it in between.
  if (!isMarked()) {
    return listDir(dir).length === 0 || isMarked() ? null
      : `${dir} has files that this kit did not put there, so nothing was changed. Set QA_BROWSER_HOME to a new or empty directory.`;
  }
  for (const name of [AGENT_BROWSER_DIR, PLAYWRIGHT_MCP_DIR]) {
    const entry = lstat(path.join(dir, name));
    if (entry && entry.isSymbolicLink()) {
      return `${path.join(dir, name)} is a symbolic link, so nothing was changed. Remove the link, or set QA_BROWSER_HOME to another directory.`;
    }
  }
  return null;
}

function claimKitDir(env) {
  const dir = kitDir(env);
  fs.mkdirSync(dir, { recursive: true });
  const problem = kitDirProblem(env);
  if (problem) throw new Error(problem);
  try {
    fs.writeFileSync(path.join(dir, KIT_MARKER), 'Created by qa-e2e-pilot. Everything in this directory can be deleted.\n', { flag: 'wx' });
  } catch (err) {
    if (err.code !== 'EEXIST') throw err;
  }
}

function isKitDir(env) {
  return lstat(path.join(kitDir(env), KIT_MARKER)) !== null && kitDirProblem(env) === null;
}

function testValue(env, name) {
  return env.QA_BROWSER_TEST === '1' ? env[name] || '' : '';
}

// Absolute system paths go through here, so the suites never see the real machine.
function systemPath(env, file) {
  return path.join(testValue(env, 'QA_BROWSER_SYSROOT') || '/', file);
}

function positiveInt(value, fallback) {
  return /^[1-9]\d*$/.test(value || '') ? Number(value) : fallback;
}

function isExecutable(file) {
  try {
    if (!fs.statSync(file).isFile()) return false;
    fs.accessSync(file, fs.constants.X_OK);
    return true;
  } catch {
    return false;
  }
}

function listDir(dir) {
  try {
    return fs.readdirSync(dir);
  } catch {
    return [];
  }
}

function readJson(file) {
  try {
    return JSON.parse(fs.readFileSync(file, 'utf8'));
  } catch {
    return null;
  }
}

function writeKitJson(env, file, data) {
  claimKitDir(env);
  const staged = `${file}.${process.pid}.tmp`;
  fs.writeFileSync(staged, `${JSON.stringify(data)}\n`);
  fs.renameSync(staged, file);
}

function which(name, env) {
  for (const dir of (env.PATH || '').split(path.delimiter)) {
    if (!dir) continue;
    const file = path.join(dir, name);
    if (isExecutable(file)) return file;
  }
  return null;
}

function sleep(ms) {
  Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, ms);
}

function shellWord(word) {
  return /^[\w@%+=:,./-]+$/.test(word) ? word : `'${word.replace(/'/g, `'\\''`)}'`;
}

function commandLine(argv) {
  return argv.map(shellWord).join(' ');
}

const STEP_TIMED_OUT = 124; // from run-step.js

// Runs argv[0] from env.PATH. Returns { ok, stdout, error }; error is a short readable text.
// With `lock` ({ dir, token }) it is an install step, run through run-step.js.
function run(argv, env, { timeout, cwd, lock } = {}) {
  const file = path.isAbsolute(argv[0]) ? argv[0] : which(argv[0], env);
  if (!file) return { ok: false, stdout: '', error: `${argv[0]} is not on PATH` };
  const [command, args, limit] = lock
    // run-step.js applies the timeout; the longer one here only covers run-step.js itself.
    ? [process.execPath, [path.join(__dirname, 'run-step.js'), lock.dir, lock.token, String(timeout), file, ...argv.slice(1)], timeout + 20 * 1000]
    : [file, argv.slice(1), timeout];
  const res = spawnSync(command, args, {
    env, cwd, timeout: limit, encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'], maxBuffer: 32 * 1024 * 1024,
  });
  const stdout = res.stdout || '';
  if (!res.error && res.status === 0) return { ok: true, stdout, error: '' };
  const output = (res.stderr || '').trim() || stdout.trim();
  const tail = output.split('\n').slice(-15).join('\n');
  let reason = `exit code ${res.status}`;
  const timedOut = (res.error && res.error.code === 'ETIMEDOUT') || (lock && res.status === STEP_TIMED_OUT);
  if (timedOut || res.error) reason = timedOut ? `timed out after ${Math.round(timeout / 1000)} s` : res.error.message;
  else if (res.signal) reason = `stopped by ${res.signal}`;
  return { ok: false, stdout, error: tail ? `${reason}\n${tail}` : reason };
}

// ── versions ────────────────────────────────────────────────────────────────

function parseVersion(text) {
  const match = /(\d+)\.(\d+)\.(\d+)/.exec(text || '');
  return match ? match.slice(1).map(Number) : null;
}

function isAtLeast(version, wanted) {
  const a = parseVersion(version);
  const b = parseVersion(wanted);
  if (!a) return false;
  for (let i = 0; i < 3; i++) if (a[i] !== b[i]) return a[i] > b[i];
  return true;
}

function versionOf(file, env) {
  const parsed = parseVersion(run([file, '--version'], env, { timeout: 15 * 1000 }).stdout);
  return parsed ? parsed.join('.') : null;
}

// ── browsers ────────────────────────────────────────────────────────────────

function isHeadlessShell(file) {
  return /headless[-_]shell/i.test(path.basename(file));
}

function playwrightCaches(env) {
  const home = homeOf(env);
  const custom = env.PLAYWRIGHT_BROWSERS_PATH; // "0" means "inside node_modules", not a directory
  return [
    custom && custom !== '0' ? path.resolve(custom) : '',
    path.join(home, 'Library', 'Caches', 'ms-playwright'),
    path.join(env.XDG_CACHE_HOME || path.join(home, '.cache'), 'ms-playwright'),
  ].filter(Boolean);
}

// The newest complete Playwright download of one kind. The folder below the revision differs by
// platform and by Playwright version, so it is searched, not computed.
function newestPlaywrightBrowser(env, prefix, binaries) {
  let best = null;
  for (const root of playwrightCaches(env)) {
    for (const name of listDir(root)) {
      if (!name.startsWith(prefix) || !/^\d+$/.test(name.slice(prefix.length))) continue;
      const revision = Number(name.slice(prefix.length));
      if (best && revision <= best.revision) continue;
      const dir = path.join(root, name);
      if (!fs.existsSync(path.join(dir, 'INSTALLATION_COMPLETE'))) continue;
      for (const platformDir of listDir(dir)) {
        const file = binaries.map((b) => path.join(dir, platformDir, b)).find(isExecutable);
        if (file) {
          best = { revision, path: file };
          break;
        }
      }
    }
  }
  return best && best.path;
}

function systemChrome(env) {
  for (const name of ['google-chrome', 'google-chrome-stable', 'chromium', 'chromium-browser']) {
    const file = which(name, env);
    if (file) return file;
  }
  return ['opt/google/chrome/chrome', MAC_CHROME, 'Applications/Chromium.app/Contents/MacOS/Chromium']
    .map((file) => systemPath(env, file)).find(isExecutable) || null;
}

const MAC_CHROME = 'Applications/Google Chrome.app/Contents/MacOS/Google Chrome';
const FULL_CHROMIUM = [
  'chrome',
  'Google Chrome for Testing.app/Contents/MacOS/Google Chrome for Testing',
  'Chromium.app/Contents/MacOS/Chromium',
];

function findChromium(env, { headed = false } = {}) {
  const own = env.AGENT_BROWSER_EXECUTABLE_PATH;
  if (own && isExecutable(own) && !(headed && isHeadlessShell(own))) return { path: own, source: 'env' };
  const downloaded = (!headed && newestPlaywrightBrowser(env, 'chromium_headless_shell-', ['chrome-headless-shell', 'headless_shell']))
    || newestPlaywrightBrowser(env, 'chromium-', FULL_CHROMIUM);
  if (downloaded) return { path: downloaded, source: 'playwright' };
  const system = systemChrome(env);
  return system ? { path: system, source: 'system' } : null;
}

// Ubuntu blocks the user namespaces Chrome's sandbox needs unless root adds an AppArmor profile.
function sandboxBlocked(env) {
  if (env.AGENT_BROWSER_KEEP_SANDBOX) return false;
  try {
    const file = systemPath(env, 'proc/sys/kernel/apparmor_restrict_unprivileged_userns');
    return fs.readFileSync(file, 'utf8').trim() === '1';
  } catch {
    return false;
  }
}

function sandboxEnv(env) {
  const args = env.AGENT_BROWSER_ARGS || '';
  if (!sandboxBlocked(env) || args.includes('--no-sandbox')) return {};
  return { AGENT_BROWSER_ARGS: args ? `${args},--no-sandbox` : '--no-sandbox' };
}

function browserEnv(env, chromium) {
  return { ...(chromium ? { AGENT_BROWSER_EXECUTABLE_PATH: chromium.path } : {}), ...sandboxEnv(env) };
}

// ── agent-browser ───────────────────────────────────────────────────────────

function hostLibc() {
  const report = process.report.getReport();
  return report.header.glibcVersionRuntime ? 'gnu' : 'musl';
}

// The native binary comes from an optional dependency, @agent-browser/cli-<platform>, so the
// package works without its install script. Some npm versions install both Linux libc variants.
function kitAgentBrowser(env, dir = path.join(kitDir(env), AGENT_BROWSER_DIR)) {
  if (!isKitDir(env) || !fs.existsSync(path.join(dir, INSTALLED))) return null;
  const scope = path.join(dir, 'node_modules', '@agent-browser');
  const prefix = `cli-${process.platform}-`;
  const file = process.platform === 'win32' ? 'agent-browser.exe' : 'agent-browser';
  let binaries = listDir(scope)
    .filter((name) => name.startsWith(prefix) && (process.platform === 'win32' || name.includes(`-${process.arch}`)))
    .map((name) => ({ name, path: path.join(scope, name, 'bin', file) }))
    .filter((entry) => {
      try {
        return fs.statSync(entry.path).size > 0;
      } catch {
        return false;
      }
    });
  if (binaries.length > 1) {
    const libc = hostLibc();
    binaries = binaries.filter((entry) => entry.name.endsWith(`-${libc}`));
  }
  if (binaries.length === 0) return null;
  const binary = binaries[0].path;
  if (!isExecutable(binary)) {
    try {
      fs.chmodSync(binary, 0o755);
    } catch {
      return null;
    }
  }
  return binary;
}

function kitAgentBrowserWorks(env, dir) {
  const binary = kitAgentBrowser(env, dir);
  return binary !== null && isAtLeast(versionOf(binary, env), AGENT_BROWSER_VERSION);
}

// What ensure() learned about a copy the kit does not own: "own" (works by itself), "sandbox"
// (needs --no-sandbox) or "browser" (has no browser). Kept for that exact file only.
function checksFile(env) {
  return path.join(kitDir(env), 'checked.json');
}

function fileKey(file) {
  const real = fs.realpathSync(file);
  const { mtimeMs, size } = fs.statSync(real);
  return { real, stamp: `${mtimeMs}:${size}` };
}

function knownMode(file, env) {
  const { real, stamp } = fileKey(file);
  const entry = (readJson(checksFile(env)) || {})[real];
  return entry && entry.stamp === stamp ? entry.mode : null;
}

function rememberMode(file, mode, env) {
  if (knownMode(file, env) === mode) return;
  const { real, stamp } = fileKey(file);
  try {
    writeKitJson(env, checksFile(env), { ...(readJson(checksFile(env)) || {}), [real]: { stamp, mode } });
  } catch { /* an unwritable kit directory only costs the next run another check */ }
}

function startEnv(found, env, headed) {
  if (found.source === 'kit' || headed) return browserEnv(env, findChromium(env, { headed }));
  const mode = knownMode(found.path, env);
  if (mode === 'browser') return browserEnv(env, findChromium(env));
  return mode === 'sandbox' ? sandboxEnv(env) : {};
}

// Returns { found, rejected }: rejected says why a copy the kit does not own was not taken.
// An unusable kit copy is simply not found; ensure() installs it again.
function locate(cfg, env, headed) {
  const configured = cfg.agentBrowserPath;
  const candidates = configured
    ? [{ source: 'config', path: configured }]
    : [{ source: 'path', path: which('agent-browser', env) }, { source: 'kit', path: kitAgentBrowser(env) }];
  const rejected = [];
  for (const { source, path: file } of candidates) {
    if (!file) continue;
    if (!isExecutable(file)) {
      rejected.push(`${file} is not an executable file`);
      continue;
    }
    const version = versionOf(file, env);
    if (!isAtLeast(version, AGENT_BROWSER_VERSION)) {
      if (source === 'kit') continue;
      rejected.push(version
        ? `${file} is version ${version}, older than the ${AGENT_BROWSER_VERSION} this kit needs`
        : `${file} does not report a version`);
      continue;
    }
    const found = { path: file, version, source };
    return { found: { ...found, env: startEnv(found, env, headed) }, rejected };
  }
  return { found: null, rejected };
}

function findAgentBrowser(cfg, env, { headed = false } = {}) {
  return locate(cfg, env, headed).found;
}

// The only agent-browser settings the check below keeps. The rest could change what it starts, or
// attach it to a browser somebody is using (CDP, AUTO_CONNECT, PROVIDER, PROFILE, RESTORE).
const CHECK_KEEPS = ['AGENT_BROWSER_EXECUTABLE_PATH', 'AGENT_BROWSER_ARGS', 'AGENT_BROWSER_KEEP_SANDBOX'];

// Opens one empty page and closes it. Its own namespace keeps it away from every other session,
// including their session limit.
function startsBrowser(file, extra, env) {
  const childEnv = { ...env, ...extra };
  for (const name of Object.keys(childEnv)) {
    if (name.startsWith('AGENT_BROWSER_') && !CHECK_KEEPS.includes(name)) delete childEnv[name];
  }
  // An explicit config file replaces ~/.agent-browser/config.json and ./agent-browser.json. It must
  // be a real file with an object: 0.45.1 stops on an empty value and on an empty file.
  const scratch = fs.mkdtempSync(path.join(env.TMPDIR || os.tmpdir(), 'qa-browser-check-'));
  const configFile = path.join(scratch, 'config.json');
  fs.writeFileSync(configFile, '{}');
  Object.assign(childEnv, {
    AGENT_BROWSER_CONFIG: configFile, AGENT_BROWSER_NAMESPACE: 'qa-check', AGENT_BROWSER_IDLE_TIMEOUT_MS: '30000',
  });
  // Short: the names and the home directory share a socket path of at most 103 bytes.
  const session = `${process.pid.toString(36)}-${Math.random().toString(36).slice(2, 7)}`;
  const opened = run([file, '--session', session, 'open', 'about:blank'], childEnv, { timeout: CHECK_TIMEOUT });
  run([file, '--session', session, 'close'], childEnv, { timeout: 15 * 1000 });
  fs.rmSync(scratch, { recursive: true, force: true });
  if (opened.ok) return { ok: true };
  return {
    ok: false,
    error: opened.error,
    noBrowser: /engine_not_installed|Chrome not found|no Playwright headless shell/i.test(opened.error),
    sandbox: /No usable sandbox/i.test(opened.error),
  };
}

// ── install lock ────────────────────────────────────────────────────────────

function installTimeout(env, fallback) {
  return positiveInt(env.QA_BROWSER_INSTALL_TIMEOUT_MS, fallback);
}

// Who still holds the lock, or null. On this host only a dead process loses it, however old the
// lock is; the installer it started counts too. Another host's processes cannot be seen, so there
// age decides.
function liveHolder(holder, maxAge) {
  if (holder.host !== os.hostname()) {
    return Date.now() - holder.at > maxAge ? null : `pid ${holder.pid} on ${holder.host}`;
  }
  if (isSameProcess(holder.pid, holder.started)) return `pid ${holder.pid}`;
  if (isSameGroup(holder.child, holder.childStarted)) return `installer pid ${holder.child}`;
  return null;
}

// Runs task({ dir, token }) while holding <kit>/.install.lock, a directory with one file that names
// the holder (see processes.js). It is renamed into place with that file already inside, which only
// works while no lock with a holder is there.
function withLock(env, task) {
  const dir = kitDir(env);
  const lock = path.join(dir, '.install.lock');
  const token = `${process.pid}-${Date.now().toString(36)}-${Math.random().toString(36).slice(2, 8)}`;
  const maxAge = installTimeout(env, BROWSER_TIMEOUT) + 2 * MINUTE;
  const deadline = Date.now() + positiveInt(env.QA_BROWSER_LOCK_WAIT_MS, maxAge);
  const staged = path.join(dir, `.claim-${token}`);
  // Ends exactly the hold that `holder` describes; does nothing when it has already ended.
  const end = (holder) => {
    try {
      fs.unlinkSync(holder.file);
    } catch (err) {
      if (err.code !== 'ENOENT') throw err;
    }
  };
  const removeIfEmpty = () => {
    try {
      fs.rmdirSync(lock);
    } catch { /* already gone, or somebody holds it */ }
  };
  claimKitDir(env);
  fs.mkdirSync(staged);
  fs.writeFileSync(path.join(staged, `holder-${token}.json`), JSON.stringify({
    pid: process.pid, started: startedAt(process.pid), host: os.hostname(), at: Date.now(),
  }));
  try {
    for (;;) {
      try {
        fs.renameSync(staged, lock);
        break;
      } catch (err) {
        const taken = ['ENOTEMPTY', 'EEXIST'].includes(err.code) || (err.code === 'EPERM' && fs.existsSync(lock));
        if (!taken) throw err;
      }
      const holder = holderOf(lock);
      const alive = holder ? liveHolder(holder, maxAge) : 'an unknown process';
      if (!alive) {
        end(holder);
        removeIfEmpty();
        continue;
      }
      if (Date.now() > deadline) {
        throw new Error(`another install is still running (${alive}). If it is not, delete ${lock} and run again.`);
      }
      sleep(200);
    }
    try {
      return task({ dir: lock, token });
    } finally {
      const holder = holderOf(lock);
      if (holder && holder.token === token) end(holder);
      removeIfEmpty();
    }
  } finally {
    fs.rmSync(staged, { recursive: true, force: true });
    for (const name of listDir(dir)) {
      if (!name.startsWith('.claim-')) continue;
      const stale = path.join(dir, name);
      try {
        if (Date.now() - fs.statSync(stale).ctimeMs > 24 * 60 * MINUTE) fs.rmSync(stale, { recursive: true, force: true });
      } catch { /* already removed by another run */ }
    }
  }
}

// ── install steps ───────────────────────────────────────────────────────────

function npmInstall(dir, spec) {
  // --include=optional: a user-level omit=optional would drop the package with the binary.
  return ['npm', 'install', '--ignore-scripts', '--include=optional', '--save-exact', '--no-audit', '--no-fund',
    '--prefix', dir, spec];
}

// How one kit package is installed: into .new-<name>, which replaces <name> only when npm finished
// and works(dir) holds. Until then the copy that is there stays. Use only while holding the lock.
function kitPackage(env, name, spec, works) {
  const [dir, fresh, old] = [name, `.new-${name}`, `.old-${name}`].map((entry) => path.join(kitDir(env), entry));
  const remove = (target) => fs.rmSync(target, { recursive: true, force: true });
  // npm calls a package "up to date" when its directory is there, even with damaged files.
  const byHand = `${fs.existsSync(dir) ? `rm -rf ${shellWord(dir)} && ` : ''}${commandLine(npmInstall(dir, spec))}`
    + ` && touch ${shellWord(path.join(dir, INSTALLED))}`;
  return {
    argv: npmInstall(fresh, spec),
    byHand,
    // A run that was killed between the two renames below left the old copy aside.
    recover: () => {
      if (!lstat(dir) && lstat(old)) fs.renameSync(old, dir);
    },
    prepare: () => remove(fresh),
    accept: () => {
      fs.writeFileSync(path.join(fresh, INSTALLED), '');
      if (!works(fresh)) return false;
      remove(old);
      if (lstat(dir)) fs.renameSync(dir, old);
      try {
        fs.renameSync(fresh, dir);
      } catch (err) {
        if (lstat(old)) fs.renameSync(old, dir);
        throw err;
      }
      remove(old);
      return true;
    },
    cleanUp: () => remove(fresh),
  };
}

// Playwright's browser cache is shared by every project on the machine, and each install deletes the
// builds it finds no owner for. This variable is Playwright's own switch for that; the versions a
// project can pin for its MCP server do not all have the --no-remove option.
function playwrightInstall(...args) {
  return ['env', 'PLAYWRIGHT_SKIP_BROWSER_GC=1', 'npx', '--yes', ...args];
}

function nodeProblem(env) {
  const version = testValue(env, 'QA_BROWSER_NODE_VERSION') || process.versions.node;
  return Number(version.split('.')[0]) >= MIN_NODE_MAJOR ? null
    : `${AGENT_BROWSER_SPEC} needs Node ${MIN_NODE_MAJOR} or later and this is Node ${version}. `
      + 'Use a newer Node, or set browser.agentBrowserPath to an agent-browser you installed yourself.';
}

class Setup {
  constructor(cfg, env, log) {
    this.env = env;
    this.log = log;
    this.autoInstall = cfg.autoInstall !== false;
    this.lock = null; // set while the install lock is held
    this.byHand = false; // something is missing that the operator must install
    this.notes = [];
    this.result = {
      ok: true, driver: cfg.driver, actions: [], missing: [], commands: [], restartRequired: false, message: '',
    };
  }

  run(argv, { timeout, cwd }) {
    return run(argv, this.env, { timeout, cwd, lock: this.lock });
  }

  // Installs one missing thing: argv, then isPresent() must hold. Returns true when it does.
  // `kitPackage` replaces argv for what goes into the kit directory.
  install(what, argv, isPresent, { timeout, notInstalled, problem } = {}) {
    const steps = Array.isArray(argv)
      ? { argv, byHand: commandLine(argv), recover() {}, prepare() {}, accept: () => true, cleanUp() {} } : argv;
    const command = steps.byHand;
    if (!this.autoInstall) {
      if (isPresent()) return true;
      try {
        claimKitDir(this.env); // so that what the printed command puts there is recognised later
      } catch (err) {
        return this.fail(err.message, what);
      }
      this.byHand = true;
      this.result.missing.push(what);
      this.result.commands.push(command);
      return false;
    }
    if (problem) return this.fail(problem, what);
    const step = (lock) => {
      this.lock = lock;
      steps.recover();
      if (isPresent()) return true; // another run installed it while this one waited
      this.log(`Installing ${what}: ${commandLine(steps.argv)}`);
      steps.prepare();
      let res;
      try {
        res = this.run(steps.argv, { timeout: installTimeout(this.env, timeout), cwd: kitDir(this.env) });
        if (res.ok && steps.accept() && isPresent()) {
          this.result.actions.push(`installed ${what}: ${commandLine(steps.argv)}`);
          return true;
        }
      } finally {
        steps.cleanUp();
      }
      this.result.commands.push(command);
      return this.fail(`Installing ${what} failed.\nCommand: ${command}\nError: ${res.ok ? notInstalled : res.error}`, what);
    };
    try {
      return withLock(this.env, step);
    } catch (err) {
      this.result.commands.push(command);
      return this.fail(`Installing ${what} failed: ${err.message}\nCommand: ${command}`, what);
    } finally {
      this.lock = null;
    }
  }

  fail(message, missing) {
    this.result.ok = false;
    if (missing) this.result.missing.push(missing);
    this.notes.push(message);
    return false;
  }

  finish() {
    const { result } = this;
    if (this.byHand) {
      result.ok = false;
      this.notes.push(`Missing: ${result.missing.join(', ')}. browser.autoInstall is false, so nothing was installed. Run:\n`
        + result.commands.map((c) => `  ${c}`).join('\n'));
    }
    result.message = this.notes.join('\n');
    return result;
  }
}

function installChromium(setup, headed) {
  const argv = headed ? playwrightInstall(PLAYWRIGHT_SPEC, 'install', 'chromium')
    : playwrightInstall(PLAYWRIGHT_SPEC, 'install', '--only-shell', 'chromium');
  const isPresent = () => {
    const chromium = findChromium(setup.env, { headed });
    return chromium !== null && chromium.source !== 'system';
  };
  return setup.install('chromium', argv, isPresent, {
    timeout: BROWSER_TIMEOUT, notInstalled: 'the command succeeded, but no Chromium was found afterwards',
  });
}

function ensureAgentBrowser(setup, cfg, headed) {
  const { env } = setup;
  let { found, rejected } = locate(cfg, env, headed);
  if (!found && cfg.agentBrowserPath) {
    setup.fail(`browser.agentBrowserPath cannot be used: ${rejected[0]}. Correct it, or empty it to use the copy on PATH or the kit's own.`,
      'agent-browser');
    return;
  }
  if (rejected.length > 0) setup.notes.push(`Using the kit's own agent-browser: ${rejected.join('; ')}. That copy was left as it is.`);
  if (!found) {
    const kit = kitPackage(env, AGENT_BROWSER_DIR, AGENT_BROWSER_SPEC, (dir) => kitAgentBrowserWorks(env, dir));
    const installed = setup.install('agent-browser', kit, () => kitAgentBrowserWorks(env), {
      timeout: NPM_TIMEOUT,
      problem: nodeProblem(env),
      notInstalled: `npm succeeded, but there is no working native binary for ${process.platform}-${process.arch}`,
    });
    if (!installed) {
      // List every command at once when the operator installs by hand.
      if (!setup.autoInstall && !findChromium(env, { headed })) installChromium(setup, headed);
      return;
    }
    found = locate(cfg, env, headed).found;
  }
  ensureItStarts(setup, found, headed);
}

// Proves that the chosen copy can start a browser, installing one when it has none.
function ensureItStarts(setup, found, headed) {
  const { env } = setup;
  const managed = found.source === 'kit' || headed;
  if (managed && !findChromium(env, { headed }) && !installChromium(setup, headed)) return;

  let mode = managed ? 'browser' : 'own';
  const extra = () => (mode === 'browser' ? browserEnv(env, findChromium(env, { headed })) : mode === 'sandbox' ? sandboxEnv(env) : {});
  let check = startsBrowser(found.path, extra(), env);
  if (!check.ok && mode === 'own' && check.sandbox && Object.keys(sandboxEnv(env)).length > 0) {
    mode = 'sandbox';
    check = startsBrowser(found.path, extra(), env);
  }
  if (!check.ok && mode === 'own' && check.noBrowser) {
    if (!findChromium(env) && !installChromium(setup, false)) return;
    mode = 'browser';
    check = startsBrowser(found.path, extra(), env);
  }
  // An installed Chrome that will not start here is not the end: Playwright's own build may.
  if (!check.ok && mode === 'browser' && (findChromium(env, { headed }) || {}).source === 'system') {
    if (!installChromium(setup, headed)) return;
    check = startsBrowser(found.path, extra(), env);
  }
  if (!check.ok) {
    setup.fail(`agent-browser is installed (${found.path}) but its browser does not start.\nError: ${check.error}`, 'chromium');
    return;
  }
  if (!managed) rememberMode(found.path, mode, env);
  if ('AGENT_BROWSER_ARGS' in extra()) {
    setup.notes.push('The browser runs without Chrome\'s own sandbox (--no-sandbox was added), because this system blocks the user '
      + 'namespaces it needs (kernel.apparmor_restrict_unprivileged_userns is 1). '
      + 'Once an AppArmor profile allows them, set AGENT_BROWSER_KEEP_SANDBOX=1.');
  }
}

// ── Playwright ──────────────────────────────────────────────────────────────

let workingMcp = ''; // the server this process already started once

// The kit's Playwright MCP, only if it starts and is the pinned version: files alone do not show a
// damaged install.
function kitPlaywrightMcp(env, dir = path.join(kitDir(env), PLAYWRIGHT_MCP_DIR)) {
  if (!isKitDir(env) || !fs.existsSync(path.join(dir, INSTALLED))) return null;
  const cli = path.join(dir, 'node_modules', '@playwright', 'mcp', 'cli.js');
  if (cli === workingMcp) return cli;
  if (!fs.existsSync(cli)) return null;
  const started = run([process.execPath, cli, '--version'], env, { timeout: 30 * 1000 });
  if (!started.ok || (parseVersion(started.stdout) || []).join('.') !== PLAYWRIGHT_MCP_VERSION) return null;
  workingMcp = cli;
  return cli;
}

function playwrightMcp(env) {
  const cli = kitPlaywrightMcp(env);
  return cli ? [process.execPath, cli] : ['npx', '--yes', PLAYWRIGHT_MCP_SPEC];
}

function ensurePlaywrightFallback(setup, cfg) {
  if (cfg.driver === 'agent-browser') {
    setup.fail('browser.driver is "agent-browser", so Playwright is never used. Set it to "both" to cover this action.');
    return;
  }
  // It attaches to agent-browser's browser over CDP, so it needs no browser of its own.
  if (kitPlaywrightMcp(setup.env)) return;
  const kit = kitPackage(setup.env, PLAYWRIGHT_MCP_DIR, PLAYWRIGHT_MCP_SPEC, (dir) => kitPlaywrightMcp(setup.env, dir) !== null);
  setup.install('@playwright/mcp', kit, () => kitPlaywrightMcp(setup.env) !== null, {
    timeout: NPM_TIMEOUT,
    notInstalled: 'npm succeeded, but the server does not start',
  });
}

// { name, sure }: sure is false when nothing identifies the harness.
function harnessOf(env) {
  if (env.QA_HARNESS) return { name: env.QA_HARNESS, sure: true };
  if (env.CLAUDECODE) return { name: 'claude', sure: true };
  const installedIn = { '.agents': 'codex', '.pi': 'pi', '.opencode': 'opencode' };
  for (const part of __dirname.split(path.sep)) if (installedIn[part]) return { name: installedIn[part], sure: true };
  return { name: 'claude', sure: false };
}

// The directories whose Claude settings apply to the project: itself and its repository root.
function claudeProjectDirs(projectDir) {
  const start = path.resolve(projectDir);
  for (let dir = start; ; dir = path.dirname(dir)) {
    if (fs.existsSync(path.join(dir, '.git'))) return [...new Set([start, dir])];
    if (dir === path.dirname(dir)) return [start];
  }
}

// True when the user configured a Playwright MCP server of their own. Reads command and args only
// and reports nothing else: these files can hold secrets.
function hasOwnPlaywrightServer(env, projectDir) {
  const isObject = (value) => value !== null && typeof value === 'object';
  const user = readJson(path.join(env.CLAUDE_CONFIG_DIR || homeOf(env), '.claude.json')) || {};
  const dirs = claudeProjectDirs(projectDir);
  const projects = dirs.map((dir) => (isObject(user.projects) && user.projects[dir]) || {}).filter(isObject);
  const switchedOff = (key) => projects.flatMap((project) => (Array.isArray(project[key]) ? project[key] : []));
  const offHere = switchedOff('disabledMcpServers');
  const offInFile = [...offHere, ...switchedOff('disabledMcpjsonServers')];
  const isPlaywright = (servers, off) => isObject(servers) && Object.entries(servers).some(([name, server]) => {
    if (off.includes(name) || !isObject(server)) return false;
    const words = [server.command, ...(Array.isArray(server.args) ? server.args : [])];
    return words.some((word) => typeof word === 'string' && /(^|[\\/\s])(@playwright\/mcp|playwright-mcp|mcp-server-playwright)(?![\w-])/.test(word));
  });
  return isPlaywright(user.mcpServers, offHere)
    || projects.some((project) => isPlaywright(project.mcpServers, offHere))
    || dirs.some((dir) => isPlaywright((readJson(path.join(dir, '.mcp.json')) || {}).mcpServers, offInFile));
}

// The project brings its own server. It may be named only on the command line (claude --mcp-config),
// which nothing here can see, so a server that is not found is said, never an error.
function reportOwnServer(setup, harness, projectDir) {
  if (harness !== 'claude') {
    setup.notes.push('Using your own Playwright MCP server, so nothing was checked or installed for it.');
    return;
  }
  setup.notes.push(OWN_SERVER_NOTE);
  if (!hasOwnPlaywrightServer(setup.env, projectDir)) {
    setup.notes.push('No Playwright server was found in the project\'s or user\'s Claude settings, so the session must get it another way, for example claude --mcp-config.');
  }
}

const OWN_SERVER_NOTE = 'Using your own Playwright MCP server. On Claude Code the kit\'s hooks gate and record only the official plugin\'s '
  + `browser tools (${CLAUDE_PLUGIN}), so calls through your server are not checked as they happen or recorded as independent evidence.`;
const OWN_SERVER_HINT = 'If the session gets its Playwright server another way (for example claude --mcp-config), '
  + 'set "browser": { "playwrightServer": "own" } in .qa/config.json; then nothing is installed for it.';

function ensureClaudePlugin(setup, lookOnly, projectDir) {
  const { env, result } = setup;
  const install = ['claude', 'plugin', 'install', CLAUDE_PLUGIN];
  const listPlugin = () => {
    const res = run(['claude', 'plugin', 'list', '--json'], env, { timeout: 20 * 1000 });
    if (!res.ok) return { error: res.error };
    try {
      return { entries: JSON.parse(res.stdout).filter((entry) => entry.id === CLAUDE_PLUGIN) };
    } catch {
      return { error: 'its plugin list could not be read' };
    }
  };
  const { entries, error } = listPlugin();
  const pluginOn = !error && entries.some((entry) => entry.enabled !== false);
  if (!pluginOn && hasOwnPlaywrightServer(env, projectDir)) {
    setup.notes.push(OWN_SERVER_NOTE);
    return;
  }
  if (error) {
    setup.notes.push(`The Playwright plugin was not checked: ${error.split('\n')[0]}.`);
    return;
  }
  const marker = path.join(kitDir(env), 'plugin-installed.json');
  if (pluginOn) {
    const installed = readJson(marker);
    if (installed && env.CLAUDE_PID && installed.pid === env.CLAUDE_PID) askForRestart();
    return;
  }
  if (entries.length > 0) {
    const enable = `claude plugin enable ${CLAUDE_PLUGIN}`;
    result.commands.push(enable);
    const text = `The Playwright plugin is installed but switched off. Switch it on with: ${enable}, then restart the session.`;
    if (lookOnly) setup.notes.push(text);
    else setup.fail(text, CLAUDE_PLUGIN);
    return;
  }
  if (lookOnly) {
    result.missing.push(CLAUDE_PLUGIN);
    setup.notes.push(`The Playwright plugin is not installed. Install it with: ${commandLine(install)}`);
    return;
  }
  const isPresent = () => (listPlugin().entries || []).some((entry) => entry.enabled !== false);
  if (!setup.install(CLAUDE_PLUGIN, install, isPresent, { timeout: 3 * MINUTE, notInstalled: 'the plugin is still not listed' })) return;
  if (!env.CLAUDECODE) return; // no session is open yet, so the next one loads it
  if (env.CLAUDE_PID) {
    try {
      writeKitJson(env, marker, { pid: env.CLAUDE_PID });
    } catch { /* only the reminder on a second run is lost */ }
  }
  askForRestart();

  function askForRestart() {
    result.ok = false;
    result.restartRequired = true;
    setup.notes.push('The Playwright plugin was installed. Restart the session, then start the run again: '
      + 'new browser tools only load in a new session.');
  }
}

const MCP_CONFIGS = {
  codex: ['.codex/config.toml', '~/.codex/config.toml'],
  pi: ['.pi/mcp.json'],
  opencode: ['opencode.json', '~/.config/opencode/opencode.json'],
};

// The Playwright server this harness starts: its version and the browser its arguments choose.
function configuredMcp(harness, env, projectDir) {
  for (const name of MCP_CONFIGS[harness] || []) {
    const file = name.startsWith('~/') ? path.join(homeOf(env), name.slice(2)) : path.join(projectDir, name);
    let text;
    try {
      text = fs.readFileSync(file, 'utf8');
    } catch {
      continue;
    }
    const match = /@playwright\/mcp(?:@([\w.-]+))?([^\]]*)/.exec(text);
    if (!match) continue;
    const isFixed = /^\d+\.\d+\.\d+/.test(match[1] || '');
    const option = (flag) => (new RegExp(`${flag}["',\\s=]+([^"',\\s]+)`).exec(match[2]) || [])[1];
    return {
      spec: isFixed ? `@playwright/mcp@${match[1]}` : PLAYWRIGHT_MCP_SPEC,
      isFixed,
      browser: option('--browser'),
      ownBrowser: Boolean(option('--executable-path') || option('--cdp-endpoint')),
    };
  }
  return { spec: PLAYWRIGHT_MCP_SPEC, isFixed: true, browser: undefined, ownBrowser: false };
}

// Where Playwright looks for the browsers it calls channels, from its registry (1.63 and 1.67). They
// belong to the system, and its dry run prints "<system>" for them whether they are there or not.
const CHANNEL_FILES = {
  chrome: ['opt/google/chrome/chrome', MAC_CHROME],
  'chrome-beta': ['opt/google/chrome-beta/chrome', 'Applications/Google Chrome Beta.app/Contents/MacOS/Google Chrome Beta'],
  'chrome-dev': ['opt/google/chrome-unstable/chrome', 'Applications/Google Chrome Dev.app/Contents/MacOS/Google Chrome Dev'],
  'chrome-canary': ['opt/google/chrome-canary/chrome', 'Applications/Google Chrome Canary.app/Contents/MacOS/Google Chrome Canary'],
  msedge: ['opt/microsoft/msedge/msedge', 'Applications/Microsoft Edge.app/Contents/MacOS/Microsoft Edge'],
  'msedge-beta': ['opt/microsoft/msedge-beta/msedge', 'Applications/Microsoft Edge Beta.app/Contents/MacOS/Microsoft Edge Beta'],
  'msedge-dev': ['opt/microsoft/msedge-dev/msedge', 'Applications/Microsoft Edge Dev.app/Contents/MacOS/Microsoft Edge Dev'],
  'msedge-canary': ['Applications/Microsoft Edge Canary.app/Contents/MacOS/Microsoft Edge Canary'],
  'moz-firefox': ['snap/bin/firefox', 'Applications/Firefox.app/Contents/MacOS/firefox'],
  'moz-firefox-beta': ['opt/firefox-beta/firefox', 'Applications/Firefox.app/Contents/MacOS/firefox'],
  'moz-firefox-nightly': ['opt/firefox-nightly/firefox', 'Applications/Firefox Nightly.app/Contents/MacOS/firefox'],
};

function hasChannel(env, name) {
  return Object.hasOwn(CHANNEL_FILES, name) && CHANNEL_FILES[name].some((file) => isExecutable(systemPath(env, file)));
}

// The server's version decides which browser build it accepts, so its own installer is used.
// Without --browser it starts Google Chrome, which only the system can install.
function ensureMcpBrowser(setup, harness, projectDir) {
  const { env, result } = setup;
  const server = configuredMcp(harness, env, projectDir);
  if (server.ownBrowser || env.PLAYWRIGHT_MCP_EXECUTABLE_PATH || env.PLAYWRIGHT_MCP_CDP_ENDPOINT) return;
  const wanted = server.browser || env.PLAYWRIGHT_MCP_BROWSER || 'chrome';
  if (!/^[a-z][a-z0-9-]*$/.test(wanted)) {
    setup.fail(`The ${harness} MCP configuration asks for the browser ${JSON.stringify(wanted)}, which is not a browser name. Correct its "--browser" argument.`);
    return;
  }
  if (hasChannel(env, wanted)) return;

  const browser = wanted === 'chrome' ? 'chromium' : wanted;
  const installer = [server.spec, 'install-browser'];
  const isPresent = () => {
    const fetch = setup.autoInstall ? '--yes' : '--no-install';
    const res = setup.run(['npx', fetch, ...installer, '--dry-run', browser], { timeout: 2 * MINUTE, cwd: homeOf(env) });
    const dirs = [...res.stdout.matchAll(/Install location:\s+(\S.*)/g)].map((m) => m[1].trim());
    return res.ok && dirs.length > 0
      && dirs.every((dir) => (dir === '<system>' ? hasChannel(env, browser) : fs.existsSync(path.join(dir, 'INSTALLATION_COMPLETE'))));
  };
  if (!server.isFixed) {
    setup.notes.push(`The ${harness} MCP configuration does not fix the @playwright/mcp version. The browser is the one for ${server.spec}; `
      + `another version may ask for a different one. Set it to ${server.spec} there.`);
  }
  const present = setup.install(browser, playwrightInstall(...installer, browser), isPresent, {
    timeout: BROWSER_TIMEOUT, notInstalled: 'the browser is still not there',
  });
  if (present && wanted === 'chrome') {
    result.ok = false;
    result.restartRequired = true;
    setup.notes.push('Google Chrome is not installed, so Playwright\'s own Chromium is there instead. Add "--browser", "chromium" '
      + `to the arguments of ${server.spec} in the ${harness} MCP configuration, then restart the session.`);
  }
}

// ── ensure ──────────────────────────────────────────────────────────────────

function ensure(cfg, env = process.env, options = {}) {
  const { headed = false, projectDir = process.cwd(), log = () => {} } = options;
  const need = options.need || (cfg.driver === 'playwright' ? 'playwright' : 'agent-browser');
  const setup = new Setup(cfg, env, log);
  if (need === 'agent-browser') {
    ensureAgentBrowser(setup, cfg, headed);
  } else if (need === 'playwright-fallback') {
    ensurePlaywrightFallback(setup, cfg);
  } else if (need === 'playwright') {
    const harness = harnessOf(env);
    const lookOnly = cfg.source === 'edited-drivers';
    if (cfg.playwrightServer === 'own') reportOwnServer(setup, harness.name, projectDir);
    else if (harness.name === 'claude') ensureClaudePlugin(setup, lookOnly || !harness.sure, projectDir);
    else if (!lookOnly) ensureMcpBrowser(setup, harness.name, projectDir);
    if (!setup.result.ok || setup.byHand) setup.notes.push(OWN_SERVER_HINT);
  } else {
    throw new Error(`ensure: unknown need ${JSON.stringify(need)}`);
  }
  return setup.finish();
}

module.exports = {
  AGENT_BROWSER_VERSION, PLAYWRIGHT_MCP_VERSION, PLAYWRIGHT_VERSION, findAgentBrowser, findChromium, playwrightMcp, ensure, kitDir,
};
