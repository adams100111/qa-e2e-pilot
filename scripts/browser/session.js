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
 * humanInteraction.saveSession, like Playwright's --save-session. While a page dialog is open the
 * daemon cannot read the page for its log and each command would wait 30 seconds: see dialogs.js.
 */
const fs = require('fs');
const path = require('path');
const crypto = require('crypto');
const { spawnSync } = require('child_process');
const { maskPairs, maskUrl } = require('./mask.js');
const { scrub } = require('./secrets.js');
const dialogs = require('./dialogs.js');

// The daemon's log names some commands differently.
// The commands that change the page, and the input that must have reached it for "done" to be true.
const ACTS = /^(open|back|click|dblclick|fill|type|press|select|hover|drag|upload|check|uncheck|eval|tab)$/;
const PROOF = { click: ['click', 'auxclick', 'contextmenu'], dblclick: ['dblclick'], press: ['keydown'], drag: ['mouseup', 'drop'] };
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
    const deep = (v) => (v && typeof v === 'object' ? (Array.isArray(v) ? v.map(deep) : Object.fromEntries(Object.entries(v).map(([k, x]) => [k, deep(x)]))) : clean(v));
    const held = (w) => w && Object.assign({}, w, { payload: clean(w.payload) }, w.act ? { act: deep(w.act) } : {});
    const rec = Object.assign({}, this.rec, { url: page(this.rec.url), waiting: held(this.rec.waiting), lostWait: held(this.rec.lostWait), calls: this.rec.calls.map((c) => (c.payload === undefined ? c : Object.assign({}, c, { payload: clean(c.payload) }))), events: this.rec.events.map((e) => (e.url ? Object.assign({}, e, { url: page(e.url) }) : e)) });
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
    const input = opts.input === undefined ? '' : opts.input, timeout = opts.timeout || 90000, keeper = this.keeper();
    let r;
    if (keeper) {
      // A dialog that is already open: this command would only wait for it, so it is not sent.
      if (keeper.open() && !/^(session|close)$/.test(args[0])) throw this.dialogOpened();
      r = dialogs.run(keeper, this.bin, argv, { env: this.env(), input, timeout });
      if (r.waiting) {
        this.rec.waiting = Object.assign(r.waiting, { verb: args[0], payload: opts.payload, batch: opts.batch });
        // An act was sent. It opened the dialog or was overtaken by it: only its reply can tell (finish).
        const verbs = opts.batch ? opts.batch.verbs : [args[0]];
        throw Object.assign(this.dialogOpened(), { acted: verbs.some((v) => ACTS.test(v)) && !(args[0] === 'tab' && args[1] === 'list') });
      }
      if (r.timedOut) r.error = { code: 'ETIMEDOUT' };
    } else r = spawnSync(this.bin, argv, { env: this.env(), encoding: 'utf8', input, timeout, maxBuffer: 256 * 1024 * 1024 });
    return this.read(r, args, opts);
  }
  read(r, args, opts) {
    if (r.error) {
      if (r.error.code === 'ETIMEDOUT') this.rec.calls.push({ seq: null, verb: LOGGED[args[0]] || args[0], payload: opts.payload });
      if (r.error.code === 'ETIMEDOUT') throw new DriverError('agent-browser did not answer "' + args[0] + '" in time. It may or may not have been done: read the page before doing it again');
      throw new DriverError('agent-browser could not be started (' + r.error.message + ')', 4);
    }
    let reply;
    try { reply = JSON.parse(r.stdout.trim().split('\n').pop()); }
    catch (e) { throw Object.assign(new DriverError('agent-browser gave no readable reply to "' + args[0] + '": ' + (r.stderr || r.stdout || 'exit ' + r.status).trim().slice(0, 500)), { unread: true }); }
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
    const rows = this.send(['batch'], { input: JSON.stringify(cmds), batch: { before, verbs: cmds.map((c) => c[0]) } });
    this.owe(before, cmds.map((c) => c[0]));
    if (!Array.isArray(rows)) throw new DriverError('agent-browser gave an unexpected batch reply');
    return rows;
  }
  // The steps of a batch are read afterwards. A dialog can come in between: then the next command does it.
  owe(before, verbs) { (this.rec.unclaimed = this.rec.unclaimed || []).push({ before, verbs }); this.settleClaims(); }
  settleClaims() {
    while (this.rec.unclaimed && this.rec.unclaimed.length) {
      const c = this.rec.unclaimed[0];
      try { this.claimBatch(c.before, c.verbs); } catch (e) { if (e.dialogOpened) return; this.gap(); } // unread steps are a hole in the log, no reason to stop
      this.rec.unclaimed.shift();
    }
  }
  claimBatch(before, verbs) {
    const steps = this.stepLog ? this.steps().filter((s) => s.seq > before) : [];
    // Only the verb is compared: the daemon logs a snapshot ref under the element's own name.
    let at = 0;
    for (const v of verbs) {
      const verb = v === 'get' ? 'getattribute' : v;
      while (at < steps.length && String(steps[at].command).split(' ')[0] !== verb) at++;
      if (at < steps.length) this.claim(steps[at++].seq);
    }
  }

  // ── page dialogs (dialogs.js) ──
  // The process that watches for dialogs, or null when there is none and the daemon has to be asked.
  keeper() {
    if (!this.rec.keeper) return null;
    const k = new dialogs.Keeper(this.rec.keeper);
    if (k.alive()) return k;
    // It was killed. A command that waited for a dialog goes on, because Chrome dismisses the dialog then.
    this.rec.keeper = null;
    if (this.rec.waiting && fs.existsSync(k.rec.dir)) { this.rec.lostDir = k.rec.dir; this.rec.lostWait = this.rec.waiting; this.rec.waiting = null; } else k.stop(); // not alive: this only removes the folder
    return null;
  }
  // Only the step log makes commands wait for a dialog, so without it no keeper is needed.
  keep() {
    if (!this.stepLog || this.rec.unwatched || !dialogs.Keeper.possible() || this.keeper()) return;
    this.rec.unwatched = true;                         // tried once for each browser, unless it works
    const tab = this.cdp ? ((this.send(['tab', 'list']).data || {}).tabs || []).find((t) => t.active) : null;
    if (this.cdp && !(tab && tab.targetId)) return;    // someone's own browser: only the tab that is ours
    const ws = (this.send(['get', 'cdp-url']).data || {}).cdpUrl;
    if (ws) this.rec.keeper = dialogs.Keeper.start(ws, tab ? tab.targetId : '');
    if (this.rec.keeper) this.rec.unwatched = false;
  }
  dialogOpened() {
    const k = this.keeper(), d = k && k.open();
    this.rec.dialog = true;
    const e = new DriverError((d ? 'A ' + d.type + ' dialog is open: "' + d.message + '"' : 'A dialog is open') + '. Answer it with browser_handle_dialog.');
    e.dialogOpened = true; e.leaving = !!d && d.type === 'beforeunload'; return e;
  }
  // Answers the open dialog. Returns what the command that was waiting for it reported when it failed.
  answer(accept, text) {
    const k = this.keeper(), d = k && k.open();
    if (!d) return null;                               // the daemon knows of one that the keeper did not see
    const failed = k.answer(d, accept, text);
    if (failed && !/no dialog/i.test(failed)) throw new DriverError(failed);
    if (!failed) (this.rec.answers = this.rec.answers || []).push('dialog ' + (accept ? 'accept' : 'dismiss'));
    const note = this.finish();
    if (failed) throw new DriverError('the dialog had closed by itself');
    return note;
  }
  // No dialog is open any more: take in the command that was waiting, and what was answered meanwhile.
  // Returns what the caller has to know about it.
  finish() {
    const w = this.rec.waiting, k = this.keeper(); let r = null, note = '';
    for (const until = Date.now() + 60000; w && !r;) {
      if (k && k.open()) throw this.dialogOpened();    // the page went straight on to its next dialog
      r = dialogs.reply(w);
      if (!r && Date.now() > until) { r = { status: 1, stdout: '', stderr: 'it did not finish' }; this.rec.calls.push({ seq: null, verb: LOGGED[w.verb] || w.verb, payload: w.payload }); }
      if (!r) Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, 10);
    }
    this.rec.dialog = false; this.rec.waiting = null;
    if (r) {
      let out = null, err = null;
      if (w.batch) (this.rec.unclaimed = this.rec.unclaimed || []).push(w.batch);
      try { out = this.read(r, [w.verb], { payload: w.payload }); } catch (e) { err = e; }
      this.settleClaims();
      // A person may take long to answer, and the page itself did open.
      if (err && w.verb === 'open' && /^Timed out after \d+ms waiting for load state/.test(err.message)) { err = null; out = {}; }
      note = w.act ? this.settled(w, out, err) : (err ? err.message : '');
    }
    this.settleClaims();
    while (this.rec.answers && this.rec.answers.length) { this.external(this.rec.answers[0], this.rec.url, 'dialogs'); this.rec.answers.shift(); }
    return note;
  }
  // An act whose reply came late: recorded when it was done, and only then.
  settled(w, out, err) {
    const what = w.act.cap + (w.act.args.target ? ' ' + w.act.args.target : '');
    const rows = Array.isArray(out) ? out : [], bad = rows.find((x) => !x.success);
    if (!err && bad) err = new Error(String(bad.error || 'it failed'));
    const unsure = err ? err.unread || /timed? ?out/i.test(err.message) : !this.arrived(w, rows.length ? rows.map((x) => x.result || x.data) : [out.data]);
    if (unsure) {
      this.gap();
      return 'It is not known whether ' + what + ', which was waiting for the dialog, was done, so it is not recorded. Read the page: when it was not done, do it again. A criterion that spans this moment has no independent log; for that, start the criterion again.';
    }
    if (err) return what + ', which was waiting for the dialog, was not done and is not recorded: ' + scrub(this.dir, String(err.message), 'other').replace(/\. Resolve it with .*$/, '') + '. Do it again if it is still needed.';
    if (this.onSettled) this.onSettled(w.act, out && out.data);
    return '';
  }
  // agent-browser can report input as done when a dialog swallowed it, with and without "dialogOpened"
  // (measured), so clicks, keys and drags count only when they reached the page.
  arrived(w, data) {
    if (!PROOF[w.verb]) return !data.some((d) => d && d.dialogOpened);
    const k = this.keeper(), s = k && k.state(), count = (from) => (PROOF[w.verb] || []).reduce((n, t) => n + ((from || {})[t] || 0), 0);
    return !!s && !!w.input && count(s.input) > count(w.input);
  }

  // What a killed watcher left: the reply of the command it held, and its folder.
  salvage() {
    if (!this.rec.lostDir) return '';
    this.rec.waiting = this.rec.lostWait; this.rec.lostWait = null;
    try { return this.rec.waiting ? this.finish() : ''; } finally { fs.rmSync(this.rec.lostDir, { recursive: true, force: true }); this.rec.lostDir = null; }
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
    const fresh = !this.rec.open, first = fresh ? { launch: this.launchFlags() } : {};
    // An attached session stays bound to the tab it last had, even after that tab is gone. Only a plain
    // "tab new" gets past that; the command after it brings the flags, and with them the step log.
    const gone = (e) => this.cdp && (e.code === 'tab_gone' || /tab.*(gone|closed)|tab_gone/i.test(e.message));
    const newTab = () => { this.send(['tab', 'new']); this.send(['tab', 'list'], first); if (this.keeper()) this.watch(); else this.keep(); };
    let r;
    if (fresh && this.stepLog && dialogs.Keeper.possible()) { // a page can open a dialog while it loads: be there first
      try { this.send(['tab', 'list'], first); this.keep(); } catch (e) { /* the next command says what is wrong */ }
    }
    try {
      try { r = this.send(['open', '--', url], first); } catch (e) {
        if (!gone(e)) throw e;
        newTab(); r = this.send(['open', '--', url], first);
      }
    } catch (e) {
      if (e.acted) { // it goes on when the dialog is answered, in a browser that is open now
        if (fresh) { this.rec.open = true; this.event('session-opened', { state: this.rec.state || undefined }); }
        if (!e.leaving) this.rec.url = url;
      } else if (fresh && e.exit !== 3) { this.unwatch(); try { this.send(['close']); } catch (x) { /* it never started */ } } // nobody else would close it
      throw e;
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
  external(command, url, via) {
    if (!this.stepLog) return;
    const doc = this.harvest();
    doc.steps.push({ command, url: maskUrl(url), ok: true, ours: true, via: via || 'playwright' });
    this.writeLog(doc);
  }

  // The browser is gone and its unread steps with it: say so in the log, so no criterion that spans
  // this moment can be called independently checked.
  gap() {
    if (!this.stepLog) return;
    const doc = this.readLog();
    doc.steps.push({ command: 'gap', gap: true });
    this.writeLog(doc);
  }
  lost() {
    this.gap();
    this.event('session-lost', { url: this.rec.url });
    this.reset();
  }

  // Forget a browser that is gone (closed by us, or lost).
  reset() {
    this.unwatch();
    Object.assign(this.rec, { open: false, dialog: false, marks: {}, calls: [], harvested: 0, keeper: null, waiting: null, answers: [], unclaimed: [], owed: false, unwatched: false });
  }
  // In someone's own browser the keeper has to be told about a tab that the session itself opened.
  watch() {
    const k = this.cdp && this.keeper(); if (!k) return;
    const t = ((this.send(['tab', 'list']).data || {}).tabs || []).find((x) => x.active);
    if (t && t.targetId) k.watch(t.targetId);
  }
  unwatch() {
    if (this.rec.keeper) new dialogs.Keeper(this.rec.keeper).stop();
    if (this.rec.lostDir) fs.rmSync(this.rec.lostDir, { recursive: true, force: true });
    this.rec.keeper = null; this.rec.lostDir = null; this.rec.lostWait = null;
  }
  // A dialog that is still open when the session ends is dismissed; its page is going away.
  dismissAll() { for (let i = 0; i < 20 && this.keeper() && this.keeper().open(); i++) { try { this.tell(this.answer(false)); } catch (e) { if (!e.dialogOpened) return; } } }
  tell(note) { if (note && this.onNote) this.onNote(note); }

  close() {
    if (!this.rec.open) return false;
    this.dismissAll();
    if (this.alive()) {
      try { this.keeper(); this.tell(this.salvage()); } catch (e) { this.gap(); } // what a killed watcher left
      let failed = null;
      try { this.harvest(); } catch (e) { failed = e; }
      this.unwatch();                               // it ends with the browser, and the reply is still to be read
      this.send(['close']);                         // whatever the log does, no browser is left running
      const w = this.rec.waiting;                   // an act that was never settled
      if (w) { this.gap(); if (w.act) this.tell('It is not known whether ' + w.act.cap + ' was done, so it is not recorded.'); }
      if (failed) { this.lost(); this.save(); throw failed; }
      this.reset();
    } else {
      this.lost();
      try { this.send(['close']); } catch (e) { /* nothing was left */ } // the daemon can outlive its browser, and holds a session of this machine
    }
    this.event('session-closed'); this.save();
    return true;
  }
}

module.exports = { Session, DriverError };
