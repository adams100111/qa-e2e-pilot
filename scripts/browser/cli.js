'use strict';
/*
 * cli.js — behind scripts/browser.sh (see there for usage). For each capability: choose the driver,
 * run the live gates (block-hook.sh), run the act, print a short result, and hand the full call to
 * capture-hook.sh. Both hooks are the ones the Playwright MCP path uses, so redaction, findings,
 * screenshot hashes, reminders and denials exist once.
 */
const fs = require('fs');
const path = require('path');
const { spawnSync } = require('child_process');
const { Session, DriverError } = require('./session.js');
const { maskUrl } = require('./mask.js');
const { caps, result, FALLBACK, after, target, requests, unseenFailures, unseenErrors } = require('./capabilities.js');
const { resolveDriver } = require('./config.js');

const SCRIPTS = path.join(__dirname, '..');
const NEVER = {
  install: 'it downloads another browser', upgrade: 'it breaks the pinned version', doctor: 'it can make destructive repairs',
  batch: 'each act must be recorded on its own', network: 'use browser_network_requests; faking responses is never allowed in a run',
  close: 'use browser_close or close-run, which close only this run\'s sessions', snapshot: 'use browser_snapshot with a target',
  browser_run_code_unsafe: 'it runs code outside the page and is never allowed', browser_route: 'faking responses is never allowed in a run'
};
const refuse = (m) => { throw new DriverError(m, 2); };

function parse(argv) {
  const o = { verb: argv[0] || '', json: undefined, flags: {} };
  for (let i = 1; i < argv.length; i++) {
    if (/^--(headed|attach)$/.test(argv[i])) o.flags[argv[i].slice(2)] = true;
    else if (/^--(lane|state|out|run)$/.test(argv[i])) { if (argv[i + 1] === undefined) refuse(argv[i] + ' needs a value'); o.flags[argv[i].slice(2)] = argv[++i]; }
    else if (o.json === undefined && !/^--/.test(argv[i])) o.json = argv[i];
    else if (o.verb in NEVER) continue;
    else refuse('unknown argument "' + argv[i] + '"');
  }
  return o;
}

// The run this command is for: --run, else the run of this session, else the last one started. The rule of
// scripts/run-owner.sh, except that a command cannot know which subagent calls it (block-hook.sh does).
function activeRun(named) {
  const base = '.qa/runs', read = (f) => { try { return fs.readFileSync(path.join(base, f), 'utf8').trim(); } catch (e) { return ''; } };
  const sid = /^[A-Za-z0-9_][A-Za-z0-9_-]*$/.test(process.env.CLAUDE_CODE_SESSION_ID || '') ? process.env.CLAUDE_CODE_SESSION_ID : '';
  let id = named || (sid && read('.callers/s-' + sid)) || '';
  if (named && !/[\\/]|\.\.|^-|^\.+$/.test(named) && !fs.existsSync(path.join(base, named))) refuse('there is no run "' + named + '" in ' + base);
  if (!id) {
    id = read('latest');
    let others = []; try { others = fs.readdirSync(path.join(base, '.callers')).filter((n) => /^s-[^.]+$/.test(n)); } catch (e) { /* none */ }
    if (id && sid && others.some((n) => read('.callers/' + n) === id)) {
      process.stderr.write('browser: run ' + id + ' belongs to another session, so this is not part of a run. For a run, add --run <run-id>.\n');
      id = '';
    }
  }
  if (!id) return { id: 'no-run', dir: '.qa/browser' };       // e.g. an attended step outside a run
  if (/[\\/]|\.\.|^-|^\.+$/.test(id)) refuse('the run id "' + id + '" is not a simple name');
  return { id, dir: path.join('.qa/runs', id) };
}

// humanInteraction.saveSession turns the independent action log on, for either driver (default on).
function stepLog(run) {
  for (const f of [path.join(run.dir, 'effective-config.json'), '.qa/config.json']) {
    try { const h = JSON.parse(fs.readFileSync(f, 'utf8')).humanInteraction; if (h && typeof h.saveSession === 'boolean') return h.saveSession; } catch (e) { /* absent */ }
  }
  return true;
}

function binary(cfg, headed) {
  // the suites only
  if (process.env.QA_BROWSER_TEST === '1' && process.env.QA_BROWSER_BIN) return { path: process.env.QA_BROWSER_BIN, env: {} };
  const install = require('./install.js');
  let found = install.findAgentBrowser(cfg, process.env, { headed });
  if (!found) {
    const r = install.ensure(cfg, process.env, { headed });
    if (!r.ok) throw new DriverError(r.message, 4);
    found = install.findAgentBrowser(cfg, process.env, { headed });
  }
  if (!found) throw new DriverError('agent-browser is not available. Run: scripts/browser.sh ensure', 4);
  return found;
}

// The hooks are always this kit's own, with their own settings: nothing in the caller's shell may
// point them elsewhere or turn them off.
let hookRun = '';
function hook(name, event) {
  const env = Object.assign({}, process.env, { CLAUDE_PLUGIN_ROOT: path.resolve(SCRIPTS, '..'), QA_HOOK_RUN: hookRun });
  for (const k of ['BASH_ENV', 'ENV', 'NODE_OPTIONS', 'QA_LOAD_WINDOW_STALE_MIN', 'QA_CAPTURE_RESPONSE_CAP']) delete env[k];
  return spawnSync('bash', [path.join(SCRIPTS, name)], { env, input: JSON.stringify(event), encoding: 'utf8', timeout: 60000, maxBuffer: 64 * 1024 * 1024 });
}

// The live gates: a mutating evaluate, the sanctioned write probe, the load window.
function gate(cap, args) {
  if (cap !== 'browser_evaluate' && cap !== 'browser_navigate') return;
  const r = hook('block-hook.sh', { tool_name: 'agent-browser__' + cap, tool_input: args });
  if (r.status === 0 && !/fail-open/.test(r.stderr || '')) return;
  if (r.status !== 2) refuse('the live gate could not check this call, so it was not made: ' + ((r.stderr || '').trim().split('\n').pop() || 'it did not run'));
  let why = 'refused by the live gate';
  try { why = JSON.parse(r.stdout).hookSpecificOutput.permissionDecisionReason; } catch (e) { /* keep the default */ }
  refuse(why);
}

// Never let a typed secret out of this process: neither to the recorder nor to the terminal.
function forRecord(cap, args) {
  const a = JSON.parse(JSON.stringify(args));
  const hide = (o, key) => { if (o.__secret || o[key + 'Env'] !== undefined || o[key + 'File'] !== undefined) o[key] = '<redacted>'; delete o.__secret; };
  if (cap === 'browser_type') hide(a, 'text');
  if (cap === 'browser_fill_form') (a.fields || []).forEach((f) => hide(f, 'value'));
  return a;
}

// Parallel lanes append to one toolstream. Everything that must stay together (a navigation and the
// read of its load window, an event and its number) is written under this lock.
function locked(run, fn) {
  const release = hold(run, 'record', 60000);
  try { return fn(); } finally { release(); }
}
function oneAtATime(run, lane, fn) { const release = hold(run, 'lane-' + lane, 180000); try { return fn(); } finally { release(); } }

// Remove a lock whose holder is dead. One waiter at a time, and only when it is still that holder's:
// otherwise a second waiter would delete the lock the first one has just taken.
function takeOver(lock, pid) {
  const turn = lock + '.takeover';
  try { fs.mkdirSync(turn); } catch (e) {
    try { if (Date.now() - fs.statSync(turn).mtimeMs > 10000) fs.rmdirSync(turn); } catch (x) { /* just released */ }
    Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, 25); return;
  }
  try {
    let now = 0; try { now = Number(fs.readFileSync(path.join(lock, 'pid'), 'utf8')); } catch (e) { /* none */ }
    if (now === pid) fs.rmSync(lock, { recursive: true, force: true });
  } finally { fs.rmdirSync(turn); }
}

function hold(run, name, ms) {
  fs.mkdirSync(run.dir, { recursive: true });
  const lock = path.join(run.dir, '.browser-' + name + '.lock'), until = Date.now() + ms;
  for (;;) {
    try { fs.mkdirSync(lock); break; } catch (e) {
      if (e.code !== 'EEXIST') throw e;
      let pid = 0, age = 0;
      try { age = Date.now() - fs.statSync(lock).mtimeMs; pid = Number(fs.readFileSync(path.join(lock, 'pid'), 'utf8')); } catch (x) { /* being created or removed */ }
      let gone = false;
      if (pid) { try { process.kill(pid, 0); } catch (x) { gone = x.code === 'ESRCH'; } } else gone = age > 10000;
      if (gone) { takeOver(lock, pid); continue; }
      if (Date.now() > until) throw new DriverError('another browser command (process ' + pid + ') is still running in this session');
      Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, 25);
    }
  }
  fs.writeFileSync(path.join(lock, 'pid'), String(process.pid));
  return () => fs.rmSync(lock, { recursive: true, force: true });
}

// A navigation and the read of its load window, recorded as one pair. The failures on the page that is
// being left are recorded first: once it is gone nobody can read them.
function navigate(s, args, run) {
  const left = recordLate(s, run);
  const text = caps.browser_navigate(s, args);
  s.leaving = null;
  after(s, '');
  let seen;
  try { seen = caps.browser_network_requests(s, {}); } catch (e) { // the page did load: record that, and read the rest later
    s.rec.owed = true;
    const open = e.dialogOpened ? '\n' + e.message : '';
    const note = locked(run, () => record(run, 'agent-browser', 'browser_navigate', args, text + open));
    if (!e.dialogOpened) throw e;
    return { text: (left ? left + '\n' : '') + text + open, note };
  }
  const note = locked(run, () => { record(run, 'agent-browser', 'browser_navigate', args, text); return record(run, 'agent-browser', 'browser_network_requests', {}, seen); });
  const bad = seen.split('\n').filter((l) => /=> \[(FAILED|[45]\d\d)\]/.test(l));
  return { text: (left ? left + '\n' : '') + text + (bad.length ? '\nFailed requests while loading:\n' + bad.join('\n') : ''), note };
}
// An act that a dialog left waiting. What is certain is recorded now; the act itself when the dialog is
// answered and its reply says that it was done.
function wait(s, run, verb, args, e) {
  if (e.done) locked(run, () => record(run, 'agent-browser', verb, e.done, 'Partly done: ' + e.message));
  const act = e.act || { cap: verb, args };
  s.rec.waiting.act = { cap: act.cap, args: forRecord(act.cap, act.args) };
  if (e.rest) process.exitCode = 1;
  return e.message + '\nWhether ' + act.cap + ' was done is known, and recorded, once the dialog is answered.' + (e.rest ? ' ' + e.rest : '');
}
function settled(s, run, act, data) {
  let text = 'Done';
  if (act.cap === 'browser_evaluate') text = result(data);
  if (act.cap === 'browser_navigate') {
    if (data && data.url) s.rec.url = maskUrl(data.url);
    text = 'Page: ' + s.rec.url + '\nTitle: ' + ((data && data.title) || '');
    s.rec.owed = true;                               // its load window is read next
  }
  locked(run, () => record(run, 'agent-browser', act.cap, act.args, text));
  if (act.cap === 'browser_tabs') { try { s.watch(); } catch (e) { /* the page it opened shows a dialog of its own */ } }
}
// The load window of a page whose loading a dialog interrupted: read as soon as nothing is open.
function loaded(s, run) {
  if (!s.rec.owed || !s.rec.open || s.rec.dialog) return '';
  let seen; try { seen = caps.browser_network_requests(s, {}); } catch (e) { return ''; } // still owed
  s.rec.owed = false;
  locked(run, () => record(run, 'agent-browser', 'browser_network_requests', {}, seen));
  const bad = seen.split('\n').filter((l) => /=> \[(FAILED|[45]\d\d)\]/.test(l));
  return bad.length ? '\nFailed requests while loading:\n' + bad.join('\n') : '';
}
// What went wrong on a page since it was last read. Recorded before the page is left, and shown.
function recordLate(s, run) {
  if (!s.rec.open || s.rec.dialog) return '';
  const out = [];
  // One list for the check, the record and the place where the next page begins: what arrives after it
  // is shown with the next page instead of being lost between two reads.
  s.leaving = requests(s);
  if (unseenFailures(s, s.leaving).length) {
    const text = caps.browser_network_requests(s, {}, s.leaving);
    locked(run, () => record(run, 'agent-browser', 'browser_network_requests', {}, text));
    out.push('Requests that failed on the page you left:\n' + text.split('\n').filter((l) => /=> \[(FAILED|[45]\d\d)\]/.test(l)).join('\n'));
  }
  if (unseenErrors(s)) {
    const text = caps.browser_console_messages(s, { level: 'error' });
    locked(run, () => record(run, 'agent-browser', 'browser_console_messages', { level: 'error' }, text));
    out.push('Errors on the page you left:\n' + text);
  }
  return out.join('\n');
}

function record(run, driver, cap, args, text) {
  const file = path.join(run.dir, 'toolstream.jsonl');
  const size = () => { try { return fs.statSync(file).size; } catch (e) { return 0; } };
  const before = size();
  const r = hook('capture-hook.sh', {
    tool_name: driver + '__' + cap, tool_input: forRecord(cap, args),
    tool_response: [{ type: 'text', text: '### Result\n' + text }], cwd: process.cwd()
  });
  if (run.id !== 'no-run' && size() <= before && !/captureHook is false/.test(r.stderr || '')) {
    throw new DriverError(cap + ' was done but could not be recorded, so it cannot be used as evidence: ' + ((r.stderr || '').trim().split('\n').pop() || 'the recorder did not run'));
  }
  try { return JSON.parse(r.stdout).hookSpecificOutput.additionalContext; } catch (e) { return ''; }
}

function lanes(run) {
  let names = [];
  try { names = fs.readdirSync(run.dir); } catch (e) { return []; }
  return names.map((n) => /^browser-session-(.+)\.json$/.exec(n)).filter(Boolean).map((m) => m[1]);
}

// The browser of an open session is gone (idle timeout, crash, reboot). Open the last page again and
// stop: the act was meant for a page state that no longer exists.
function recover(s, run) {
  const url = s.rec.url.replace(/[?#][^?#]*<redacted>.*$/, '');
  s.lost();
  if (url && url !== 'about:blank') {
    navigate(s, { url }, run);
  }
  s.save();
  throw new DriverError('the browser session was lost, so this act was not performed. ' + (url ? 'The page ' + url + ' was opened again' : 'Navigate again') +
    (s.rec.state ? ' with the saved sign-in' : '') + ', but everything typed or opened on it is gone. Take a new snapshot and repeat the steps of this criterion'
    + (s.stepLog ? ' with a new session-log count as its --session-from.' : '.'));
}

// Keep the step log file up to date after every act: evidence is taken from that file, and an act
// missing from it reads as an act nobody saw. An open dialog blocks the read, so then the next command
// does it; so does a failed read, and session-log reports one that keeps failing.
function current(s) {
  if (!s.stepLog || !s.rec.open || s.rec.dialog) return;
  try { s.harvest(); } catch (e) { /* the next command reads the same steps again */ }
}

// Close a session after keeping what only it knows.
function leave(s, run) {
  if (s.rec.open) s.dismissAll();
  if (s.rec.open && s.alive()) { try { recordLate(s, run); } finally { s.close(); } return true; }
  return s.close();
}

async function main() {
  const o = parse(process.argv.slice(2));
  if (!o.verb || o.verb === '--help' || o.verb === 'help') { process.stdout.write(fs.readFileSync(path.join(SCRIPTS, 'browser.sh'), 'utf8').split('\n').filter((l) => /^# /.test(l)).map((l) => l.slice(2)).join('\n') + '\n'); return; }
  if (o.verb in NEVER) refuse('"' + o.verb + '" is not allowed: ' + NEVER[o.verb]);

  const cfg = resolveDriver(process.cwd(), process.env);
  if (o.verb === 'driver') { process.stdout.write(JSON.stringify(cfg) + '\n'); return; }
  if (o.verb === 'ensure') {
    const r = require('./install.js').ensure(cfg, process.env, {});
    process.stdout.write(JSON.stringify(r) + '\n');
    if (!r.ok) process.exitCode = 4;
    return;
  }
  const isCap = Object.prototype.hasOwnProperty.call(caps, o.verb) || FALLBACK.has(o.verb);
  const VERBS = ['open-session', 'save-state', 'session-log', 'close-run'];
  if (!isCap && VERBS.indexOf(o.verb) < 0) refuse('unknown capability "' + o.verb + '"');
  if (cfg.driver === 'playwright') throw new DriverError('this project uses Playwright (browser.driver). Call the Playwright MCP tools directly.', 4);

  const lane = o.flags.lane || process.env.QA_BROWSER_LANE || 'main';
  if (!/^[A-Za-z0-9][A-Za-z0-9_-]{0,23}$/.test(lane)) refuse('a lane name has letters, digits, - and _ only, 24 at most');
  let args = {};
  if (isCap) {
    try { args = JSON.parse(o.json === '-' ? fs.readFileSync(0, 'utf8') : (o.json || '{}')); } catch (e) { refuse('the arguments are not valid JSON (' + e.message + ')'); }
    if (!args || typeof args !== 'object' || Array.isArray(args)) refuse('the arguments must be a JSON object');
  }
  if (!fs.existsSync('.qa')) {
    for (let d = path.dirname(process.cwd()); d !== path.dirname(d); d = path.dirname(d)) if (fs.existsSync(path.join(d, '.qa', 'runs'))) refuse('run this from the project directory ' + d + ', or the act is not recorded in its run');
  }
  // Read a payload from its file, so a shipped script is never retyped; "then" is run after it.
  if (o.verb === 'browser_evaluate' && args.filename !== undefined) {
    let src;
    try { src = fs.readFileSync(args.filename, 'utf8'); } catch (e) { refuse('"filename" could not be read: ' + e.message); }
    args = Object.assign({ function: src + (args.then ? '\n' + args.then : '') }, args.target === undefined ? {} : { target: args.target });
  }
  // Larger calls cannot be passed to the checks and the recorder whole.
  if (JSON.stringify(args).replace(/[^\x20-\x7e]/g, 'uuuuuu').length > 100000) refuse('the arguments are over 100 KB, too large to check and record');
  const run = activeRun(o.flags.run || process.env.QA_RUN_ID), log = stepLog(run), bins = {};
  hookRun = run.id === 'no-run' ? '-' : run.id;      // '-': outside a run, so nothing is recorded
  const session = (l) => {
    const s = new Session({ dir: run.dir, runId: run.id, lane: l, bin: '', stepLog: log });
    if (o.verb === 'open-session') Object.assign(s.rec.open ? s.next = {} : s.rec, { headed: !!o.flags.headed, attach: !!o.flags.attach });
    const headed = !!(s.next || s.rec).headed;
    const b = bins[headed] = bins[headed] || binary(cfg, headed);
    s.bin = b.path; s.extraEnv = b.env;
    s.stdin = o.json === '-'; s.remember = (fn) => locked(run, fn);
    s.onNote = (t) => process.stderr.write('[qa] ' + t + '\n');
    s.onSettled = (act, data) => settled(s, run, act, data);
    // Someone's own browser is used only when it is the project's first driver or was asked for.
    if (cfg.attach || (s.next || s.rec).attach) {
      if (!cfg.cdpEndpoint) refuse('no driver in drivers[] attaches to an open browser');
      s.cdp = cfg.cdpEndpoint;
    }
    return s;
  };

  if (o.verb === 'close-run') {
    const closed = [], failed = [];
    for (const l of lanes(run)) {
      try { oneAtATime(run, l, () => { const s = session(l); if (leave(s, run)) closed.push(s.rec.name); }); } catch (e) { failed.push(l + ': ' + e.message); }
    }
    process.stdout.write(JSON.stringify(failed.length ? { closed, failed } : { closed }) + '\n');
    if (failed.length) process.exitCode = 1;
    return;
  }
  const release = hold(run, 'lane-' + lane, 180000);   // one command at a time in a session
  let s;
  try {
    s = session(lane);
    if (o.verb === 'open-session') {
      const st = o.flags.state || '';
      if (st && !fs.existsSync(st)) refuse('the storageState file ' + st + ' does not exist');
      if (st && s.cdp) refuse('this session attaches to a person\'s own browser, which keeps its own sign-in. Sign in there, or use the managed browser for ' + st);
      leave(s, run); Object.assign(s.rec, s.next || {}); s.rec.state = st; s.rec.url = '';
      process.stdout.write('Ready. The session ' + s.rec.name + ' opens at the next browser_navigate' + (st ? ' with ' + st : '') + '.\n'); return;
    }
    if (o.verb === 'session-log') {
      if (!s.stepLog) { process.stdout.write(JSON.stringify({ path: '', count: 0, unavailable: 'humanInteraction.saveSession is false' }) + '\n'); return; }
      if (s.rec.open && !s.alive()) s.lost();
      s.harvest();
      const count = require('../../skills/driving-browser-qa/scripts/parse-session-log.js').parse(fs.readFileSync(s.logFile, 'utf8')).length;
      process.stdout.write(JSON.stringify({ path: s.logFile, count }) + '\n'); return;
    }
    const keeper = s.keeper();
    if (keeper) { // a dialog can open, or close by itself, between two commands
      if (keeper.open()) s.rec.dialog = true;
      else if (s.rec.dialog && o.verb !== 'browser_handle_dialog') s.rec.dialog = false;
    }
    // First whether there still is a browser: nothing that waited in one that is gone can be read.
    const gone = s.rec.open && !(keeper && s.rec.dialog) && !s.alive();
    if (gone && o.verb !== 'browser_close') recover(s, run);
    if (!gone && !(keeper && keeper.open())) {
      const say = (t) => { if (t) process.stdout.write(t + '\n'); };
      say(s.salvage());
      if (s.rec.waiting && o.verb !== 'browser_handle_dialog') say(s.finish());
      if (s.rec.open && !s.rec.dialog) s.settleClaims();
      if (o.verb !== 'browser_handle_dialog') say(loaded(s, run).trim());
    }
    if (s.rec.open && !s.rec.dialog) s.keep();
    if (!s.rec.open && o.verb !== 'browser_navigate' && o.verb !== 'browser_close') throw new DriverError('no page is open in this session. Start with browser_navigate.');
    if (s.rec.dialog && o.verb !== 'browser_handle_dialog' && o.verb !== 'browser_close') throw new DriverError('a page dialog is still open and blocks the page' + (keeper && keeper.open() ? ' (' + keeper.open().type + ': "' + keeper.open().message + '")' : '') + '. Answer it first with browser_handle_dialog.');
    if (o.verb === 'save-state') {
      if (!o.flags.out) refuse('--out is required');
      fs.mkdirSync(path.dirname(path.resolve(o.flags.out)), { recursive: true });
      const p = (s.send(['state', 'save', path.resolve(o.flags.out)]).data || {}).path || path.resolve(o.flags.out);
      process.stdout.write(path.relative(process.cwd(), p) + '\n'); return;
    }

    if (o.verb === 'browser_navigate') loaded(s, run);
    if (o.verb === 'browser_navigate') locked(run, () => gate(o.verb, args)); else gate(o.verb, args);
    if (o.verb === 'browser_navigate') {
      let n;
      try { n = navigate(s, args, run); } catch (e) { if (!(e.acted && s.rec.waiting)) throw e; n = { text: wait(s, run, o.verb, args, e) }; }
      current(s); process.stdout.write(n.text + '\n' + (n.note ? '\n[qa] ' + n.note + '\n' : '')); return;
    }
    const left = o.verb === 'browser_close' && !gone ? recordLate(s, run) : '';
    let text, driver = 'agent-browser';
    if (FALLBACK.has(o.verb)) {
      if (cfg.driver !== 'both') throw new DriverError('agent-browser cannot drop external files or data onto an element. Playwright can: set browser.driver to "both" in .qa/config.json. Otherwise record the criterion blocked with this reason.', 4);
      driver = 'playwright';
      const sel = target(args);
      if (sel[0] === '@') refuse('browser_drop takes a CSS selector as its target: a snapshot ref belongs to agent-browser and Playwright cannot read it');
      const install = require('./install.js');
      const r = install.ensure(cfg, process.env, { need: 'playwright-fallback' });
      if (!r.ok) throw new DriverError(r.message, 4);
      const url = (s.send(['get', 'url']).data || {}).url;
      const pass = { target: sel, element: args.element || sel };
      if (args.paths) pass.paths = args.paths.map((p) => path.resolve(p));
      if (args.data) pass.data = args.data;
      await require('./playwright-attach.js').attachAndCall({ argv: install.playwrightMcp(process.env), cdpUrl: (s.send(['get', 'cdp-url']).data || {}).cdpUrl, pageUrl: url, tool: o.verb, args: pass });
      s.external('drop ' + sel, url);
      text = after(s, 'Done');
    } else {
      try { text = caps[o.verb](s, args); } catch (e) {
        if (!(e.acted && s.rec.waiting)) throw e;
        process.stdout.write(wait(s, run, o.verb, args, e) + '\n'); return;
      }
    }
    const note = locked(run, () => record(run, driver, o.verb, args, text));
    if (left) text = left + '\n' + text;
    text += loaded(s, run);
    current(s);
    process.stdout.write(text + '\n' + (note ? '\n[qa] ' + note + '\n' : ''));
  } catch (e) {
    if (e && e.done) locked(run, () => record(run, 'agent-browser', o.verb, e.done, 'Partly done: ' + e.message));
    throw e;
  } finally { try { if (s) s.save(); } finally { release(); require('./dialogs.js').end(); } }
}

main().catch((e) => {
  process.stderr.write('browser: ' + (e instanceof DriverError ? e.message : (e && e.stack) || e) + '\n');
  process.exitCode = (e && e.exit) || 1;
});
