'use strict';
/*
 * session.js — the agent-browser sessions of one run, and how a command is sent to them.
 *
 * One session per run (plus one per parallel read-only lane), named from the run id and the project
 * path, so two projects with the same run id never share a browser. Only sessions recorded here are
 * ever closed; `close --all` is never used, because other agents share the machine.
 *
 * Each lane has its own record file (.qa/runs/<run>/browser-session-<lane>.json), so parallel lanes
 * never write the same file.
 *
 * STEP NUMBERS: with `--capture flow` the agent-browser daemon keeps its own ordered log of every
 * command it ran, and each reply says which step it was (`recorded.seq`). The steps this file caused
 * are kept as `calls`. A step in the daemon's log that is not in `calls` was made by someone else:
 * that is what makes the log an independent check on the acts a run reports. It follows
 * humanInteraction.saveSession, like Playwright's --save-session. KNOWN LIMIT (agent-browser 0.45.1,
 * measured): with the log on, each command waits 30 seconds while a page dialog is open, because the
 * daemon reads the blocked page for its log and that wait is fixed. The act and the answer still work.
 */
const fs = require('fs');
const path = require('path');
const crypto = require('crypto');
const { spawnSync } = require('child_process');
const { maskPairs, maskUrl } = require('./mask.js');
const { scrub } = require('./secrets.js');

// The daemon's log names some commands differently.
const LOGGED = { eval: 'evaluate', open: 'navigate' };

class DriverError extends Error {
  constructor(message, exit) { super(message); this.exit = exit || 1; }
}

class Session {
  constructor(opts) {
    this.dir = opts.dir;               // the run directory, relative to the project
    this.lane = opts.lane || 'main';
    this.bin = opts.bin;
    this.extraEnv = opts.env || {};
    this.cdp = opts.cdp || '';
    this.stepLog = opts.stepLog !== false;
    this.file = path.join(this.dir, 'browser-session-' + this.lane + '.json');
    this.logFile = path.join(this.dir, 'browser-steps-' + this.lane + '.json');
    const hash = crypto.createHash('sha256').update(process.cwd() + '\0' + opts.runId).digest('hex').slice(0, 8);
    const id = opts.runId.replace(/[^A-Za-z0-9_-]/g, '-').slice(0, 32);
    const fallback = { name: 'qa-' + id + '-' + hash + (this.lane === 'main' ? '' : '-' + this.lane), open: false, state: '', url: '', marks: {}, calls: [], events: [] };
    let saved = null;
    if (fs.existsSync(this.file)) {
      try { saved = JSON.parse(fs.readFileSync(this.file, 'utf8')); }
      catch (e) { throw new DriverError('the session record ' + this.file + ' is not valid JSON (' + e.message + ')', 1); }
    }
    this.rec = Object.assign(fallback, saved || {});
  }

  save() {
    fs.mkdirSync(this.dir, { recursive: true });
    const tmp = this.file + '.tmp' + process.pid;
    // A typed secret can stand in an address or a script. The page to open again is then the site itself.
    const clean = (t) => (typeof t === 'string' ? scrub(this.dir, t, 'other') : t);
    const page = (u) => { if (clean(u) === u) return u; try { return new URL(u).origin + '/'; } catch (e) { return ''; } };
    const rec = Object.assign({}, this.rec, { url: page(this.rec.url), calls: this.rec.calls.map((c) => (c.payload === undefined ? c : Object.assign({}, c, { payload: clean(c.payload) }))), events: this.rec.events.map((e) => (e.url ? Object.assign({}, e, { url: page(e.url) }) : e)) });
    fs.writeFileSync(tmp, JSON.stringify(rec, null, 1) + '\n');
    fs.renameSync(tmp, this.file);
  }

  event(name, detail) { this.rec.events.push(Object.assign({ event: name, t: new Date().toISOString() }, detail || {})); }

  env() {
    const env = Object.assign({}, process.env, this.extraEnv);
    // Settings from the caller's shell must not change what a run sees: these would hide page text,
    // cut output, or load another sign-in.
    for (const k of ['SESSION', 'OBSERVE', 'STATE', 'RESTORE', 'SESSION_NAME', 'CAPTURE', 'MAX_OUTPUT', 'CONTENT_BOUNDARIES', 'NO_AUTO_DIALOG', 'JSON', 'ANNOTATE', 'INIT_SCRIPTS', 'ACTION_POLICY', 'AUTO_CONNECT', 'PROFILE', 'CDP', 'PROVIDER', 'ALLOWED_DOMAINS', 'CONFIRM_ACTIONS', 'HEADED', 'PIN_TAB', 'ENGINE', 'EXTENSIONS', 'NAMESPACE']) delete env['AGENT_BROWSER_' + k];
    // A person's own agent-browser config can attach to their Chrome or change what a run sees. An empty
    // config replaces it (0.45.1 refuses an empty file or path, so it holds {}).
    const conf = path.resolve(this.dir, '.agent-browser-config.json');
    if (!fs.existsSync(conf)) { fs.mkdirSync(path.dirname(conf), { recursive: true }); fs.writeFileSync(conf, '{}\n'); }
    env.AGENT_BROWSER_CONFIG = conf;
    // A run can pause for a long time between two acts (a person answers, a verifier runs).
    env.AGENT_BROWSER_IDLE_TIMEOUT_MS = process.env.QA_BROWSER_IDLE_MS || '7200000';
    return env;
  }

  // Send one command. Returns the parsed reply; throws DriverError on failure.
  send(args, opts) {
    opts = opts || {};
    const argv = ['--session', this.rec.name, '--json'].concat(opts.launch || [], args);
    const r = spawnSync(this.bin, argv, { env: this.env(), encoding: 'utf8', input: opts.input === undefined ? '' : opts.input, timeout: opts.timeout || 90000, maxBuffer: 256 * 1024 * 1024 });
    if (r.error) {
      if (r.error.code === 'ETIMEDOUT') this.rec.calls.push({ seq: null, verb: LOGGED[args[0]] || args[0], payload: opts.payload });
      if (r.error.code === 'ETIMEDOUT') throw new DriverError('agent-browser did not answer "' + args[0] + '" in time. It may or may not have been done: read the page before doing it again');
      throw new DriverError('agent-browser could not be started (' + r.error.message + ')', 4);
    }
    let reply;
    try { reply = JSON.parse(r.stdout.trim().split('\n').pop()); }
    catch (e) { throw new DriverError('agent-browser gave no readable reply to "' + args[0] + '": ' + (r.stderr || r.stdout || 'exit ' + r.status).trim().slice(0, 500)); }
    if (reply && reply.recorded && Number.isInteger(reply.recorded.seq)) this.claim(reply.recorded.seq, opts.payload);
    if (Array.isArray(reply)) return reply;
    if (!reply.success) {
      const msg = String(reply.error || 'unknown error');
      if (/session.?limit|max.?sessions|sessions are running|too many sessions/i.test(msg + ' ' + (reply.code || ''))) {
        throw new DriverError('no free browser session on this machine: ' + msg + '\nRun these rows one at a time in the main session, or wait for a slot. Do not close a session you did not open.', 3);
      }
      const err = new DriverError(msg);
      err.code = reply.code || (reply.data && reply.data.code) || '';
      throw err;
    }
    return reply;
  }

  claim(seq, payload) {
    const c = { seq };
    if (payload !== undefined) c.payload = payload;
    this.rec.calls.push(c);
  }

  // Several commands in one call, on stdin: values never appear in the process list. Batch rows carry
  // no step number, so the steps are claimed by verb and order from the daemon's log.
  batch(cmds) {
    const before = this.stepLog ? this.lastSeq() : 0;
    const rows = this.send(['batch'], { input: JSON.stringify(cmds) });
    const steps = this.stepLog ? this.steps().filter((s) => s.seq > before) : [];
    // Only the verb is compared: the daemon logs a snapshot ref under the element's own name.
    let at = 0;
    for (const c of cmds) {
      const verb = c[0] === 'get' ? 'getattribute' : c[0];
      while (at < steps.length && String(steps[at].command).split(' ')[0] !== verb) at++;
      if (at < steps.length) this.claim(steps[at++].seq);
    }
    if (!Array.isArray(rows)) throw new DriverError('agent-browser gave an unexpected batch reply');
    return rows;
  }

  steps() {
    const r = this.send(['flow', 'steps']);
    return (r.data && Array.isArray(r.data.steps)) ? r.data.steps : [];
  }
  lastSeq() { const s = this.steps(); return s.length ? s[s.length - 1].seq : 0; }

  alive() {
    const r = this.send(['session', 'info']);
    return !!(r.data && r.data.active && r.data.runtime && r.data.runtime.browserLaunched);
  }

  launchFlags() {
    const see = this.rec.headed ? ['--headed'] : [];
    const f = this.stepLog ? ['--capture', 'flow', '--no-auto-dialog'] : ['--no-auto-dialog'];
    if (this.cdp) return f.concat(['--cdp', this.cdp, '--pin-tab']);
    return f.concat(see, this.rec.state ? ['--state', path.resolve(this.rec.state)] : []);
  }

  open(url) {
    const fresh = !this.rec.open;
    let r;
    try { r = this.send(['open', '--', url], fresh ? { launch: this.launchFlags() } : {}); } catch (e) {
      // An attached session stays bound to the tab it last had, even after that tab is gone.
      if (!fresh || !this.cdp || !(e.code === 'tab_gone' || /tab.*(gone|closed)|tab_gone/i.test(e.message))) throw e;
      r = this.send(['tab', 'new', '--', url]);
    }
    if (fresh) { this.rec.open = true; this.event('session-opened', { state: this.rec.state || undefined }); }
    this.rec.url = (r.data && r.data.url) || url;
    return r;
  }

  // Turn the daemon's log into the independent log parse-session-log.js reads. Appends the steps not
  // written yet, so the file survives a session that is closed and opened again.
  harvest() {
    if (!this.stepLog) return { steps: [] };
    const doc = this.readLog();
    // The record moves on only once the file is written: until then the same steps are read again.
    let upTo = this.rec.harvested || 0, calls = this.rec.calls.slice();
    if (this.rec.open) {
      const mine = new Map(calls.map((c) => [c.seq, c]));
      const done = upTo;
      for (const s of this.steps()) {
        if (s.seq <= done) continue;
        upTo = s.seq;
        let c = mine.get(s.seq);
        if (!c) { // a command that timed out here can still finish in the daemon
          const i = calls.findIndex((x) => x.seq === null && String(s.command).split(' ')[0] === x.verb);
          if (i >= 0) c = calls.splice(i, 1)[0];
        }
        const step = { command: scrub(this.dir, maskPairs(s.command), 'other'), url: scrub(this.dir, maskUrl(s.url), 'other'), ok: s.ok, ours: !!c };
        if (c && c.payload !== undefined) step.payload = typeof c.payload === 'string' ? scrub(this.dir, c.payload, 'other') : c.payload;
        doc.steps.push(step);
      }
      calls = calls.filter((c) => c.seq === null || c.seq > upTo);
    }
    this.writeLog(doc);
    this.rec.harvested = upTo; this.rec.calls = calls;
    return doc;
  }

  // A log that cannot be read is set aside, and the new one begins with a gap: what it held is unknown.
  readLog() {
    const fresh = { format: 'agent-browser-steps', steps: [] };
    if (!fs.existsSync(this.logFile)) return fresh;
    const text = fs.readFileSync(this.logFile, 'utf8');
    try { const d = JSON.parse(text); if (d && Array.isArray(d.steps)) return d; } catch (e) { /* damaged */ }
    fs.renameSync(this.logFile, this.logFile + '.damaged-' + Date.now());
    fresh.steps.push({ command: 'gap', gap: true });
    return fresh;
  }
  writeLog(doc) { // whole or not at all
    fs.mkdirSync(this.dir, { recursive: true });
    const tmp = this.logFile + '.tmp';
    fs.writeFileSync(tmp, JSON.stringify(doc, null, 1) + '\n'); fs.renameSync(tmp, this.logFile);
  }

  // An act another tool made on this browser for us (the Playwright fallback): not in the daemon's log.
  external(command, url) {
    if (!this.stepLog) return;
    const doc = this.harvest();
    doc.steps.push({ command, url: maskUrl(url), ok: true, ours: true, via: 'playwright' });
    this.writeLog(doc);
  }

  // The browser is gone and its unread steps with it: say so in the log, so no criterion that spans
  // this moment can be called independently checked.
  lost() {
    if (this.stepLog) {
      const doc = this.readLog();
      doc.steps.push({ command: 'gap', gap: true });
      this.writeLog(doc);
    }
    this.event('session-lost', { url: this.rec.url });
    this.reset();
  }

  // Forget a browser that is gone (closed by us, or lost).
  reset() { Object.assign(this.rec, { open: false, dialog: false, marks: {}, calls: [], harvested: 0 }); }

  close() {
    if (!this.rec.open) return false;
    if (this.alive()) {
      let failed = null;
      try { this.harvest(); } catch (e) { failed = e; }
      this.send(['close']);                         // whatever the log does, no browser is left running
      if (failed) { this.lost(); throw failed; }
      this.reset();
    } else this.lost();
    this.event('session-closed'); this.save();
    return true;
  }
}

module.exports = { Session, DriverError };
