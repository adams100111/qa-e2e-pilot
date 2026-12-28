#!/usr/bin/env node
// A stand-in for agent-browser 0.45.1. Reply shapes were copied from real 0.45.1 replies. State
// lives in $FAKE_AB_DIR: calls.ndjson (every argv + stdin), sessions.json, and override files.
const fs = require('fs'), path = require('path');
const D = process.env.FAKE_AB_DIR, F = (n) => path.join(D, n);
const rd = (n, d) => { try { return JSON.parse(fs.readFileSync(F(n), 'utf8')); } catch (e) { return d; } };
const argv = process.argv.slice(2);
const VAL = new Set(['--session', '--state', '--capture', '--cdp', '--color-scheme']), glob = {}; let i = 0;
for (; i < argv.length && argv[i].startsWith('--'); i++) { if (VAL.has(argv[i])) { glob[argv[i]] = argv[i + 1]; i++; } else glob[argv[i]] = true; }
const [cmd, ...rest] = argv.slice(i);
let stdin = ''; if (rest.includes('--stdin') || cmd === 'batch') stdin = fs.readFileSync(0, 'utf8');
fs.appendFileSync(F('calls.ndjson'), JSON.stringify({ argv, cmd, rest, glob, stdin, idle: process.env.AGENT_BROWSER_IDLE_TIMEOUT_MS || null, observe: process.env.AGENT_BROWSER_OBSERVE || null, cdp: process.env.AGENT_BROWSER_CDP || null, config: process.env.AGENT_BROWSER_CONFIG ? fs.readFileSync(process.env.AGENT_BROWSER_CONFIG, 'utf8').trim() : null }) + '\n');
const S = rd('sessions.json', {}), name = glob['--session'];
const save = () => { // merge under a lock: real daemons are separate processes, so lanes must not clash here
  for (;;) { try { fs.mkdirSync(F('lk')); break; } catch (e) { /* busy */ } }
  const now = rd('sessions.json', {}); if (S[name]) now[name] = S[name]; else delete now[name];
  fs.writeFileSync(F('sessions.json'), JSON.stringify(now)); fs.rmdirSync(F('lk'));
};
const out = (o, rc) => { save(); process.stdout.write(JSON.stringify(o) + '\n'); process.exit(rc || 0); };
if (cmd === 'session' && rest[0] === 'info') out({ data: { active: !!S[name], runtime: S[name] ? { browserLaunched: true } : null, session: name }, success: true });
if (cmd === 'session' && rest[0] === 'list') out({ success: true, data: { sessions: Object.keys(S) } });
if (cmd === 'close') { const had = !!S[name]; delete S[name]; out({ success: true, data: { closed: had }, error: null }); }
if (!S[name]) {
  if (fs.existsSync(F('limit'))) out({ success: false, data: null, error: 'Session limit reached: 3 sessions are running (max 3). Close a session or raise --max-sessions.', code: 'session_limit' }, 1);
  S[name] = { seq: 0, steps: [], url: 'about:blank', nav: 0 };
}
const s = S[name];
const NAMES = { open: 'navigate', eval: 'evaluate', select: 'select', tab: 'tab_new' };
const names = rd('names.json', {}); // a ref is logged under the element's own name, as the real daemon does
const step = (raw, ok) => { const label = raw.replace(/@e\d+/g, (r) => names[r] || r); s.seq++; s.steps.push({ command: label, ok: ok !== false, requests: 0, saved: false, seq: s.seq, url: s.url }); return { seq: s.seq }; };
const lc = { lifecycle: { launched: false, reused: true } };
const ok = (data, label) => out({ success: true, data: Object.assign({}, lc, data), error: null, recorded: label === null ? undefined : step(label) });
const bad = (error, label) => out({ success: false, data: null, error, recorded: step(label, false) }, 1);
const fail = rd('fail.json', {}); if (fail[cmd]) bad(fail[cmd], cmd); if (rd('failsel.json', null) && rest.includes(rd('failsel.json', null))) bad('not found', cmd);
if (fs.existsSync(F('tabgone'))) { // an attached session whose tab was closed: only a plain new tab helps
  if (cmd === 'tab' && rest[0] === 'new' && !glob['--pin-tab'] && !glob['--capture']) fs.unlinkSync(F('tabgone')); else out({ success: false, data: null, error: 'tab_gone: CDP connection failed: bound tab is gone', code: 'tab_gone' }, 1);
}
const attrs = rd('attrs.json', {});
const ops = rest.filter((x) => x !== '--');
switch (cmd) {
  case 'open': s.url = ops[0]; s.nav++; ok({ title: 'Fix', url: s.url }, 'navigate ' + s.url); break;
  case 'eval': { const r = rd('eval.json', { result: null }); ok({ origin: s.url, result: r.result }, 'evaluate'); break; }
  case 'network':
    if (rest[0] === 'requests') { const all = rd('requests.json', []).slice(-1000); if (fs.existsSync(F('requests.next'))) fs.renameSync(F('requests.next'), F('requests.json')); ok({ requests: all.slice(0, fs.existsSync(F('requests.count')) ? +fs.readFileSync(F('requests.count'), 'utf8') : all.length) }, null); }
    ok(rd('request-detail.json', {}), null); break;
  case 'console': ok({ messages: rd('console.json', []) }, 'console'); break;
  case 'errors': ok({ errors: rd('errors.json', []) }, 'errors'); break;
  case 'snapshot': ok({ origin: s.url, refs: {}, snapshot: '- form\n  - textbox "Name" [ref=e8]: Acme Co' }, 'snapshot'); break;
  case 'get':
    if (rest[0] === 'url') ok({ url: s.url }, 'url');
    if (rest[0] === 'cdp-url') ok({ cdpUrl: 'ws://127.0.0.1:1/devtools/browser/x' }, null);
    ok({ attribute: rest[2], value: (attrs[rest[1]] || {})[rest[2]] || null }, 'getattribute ' + rest[1]); break;
  case 'batch': {
    const rows = JSON.parse(stdin).map((c) => {
      // real batch rows carry no step number, though each command is in the step log
      if (c[0] === 'get') { step('getattribute ' + c[2]); return { command: c, success: true, error: null, result: { value: (attrs[c[2]] || {})[c[3]] || null } }; }
      if (rd('failsel.json', null) === c[1]) { step(c[0] + ' ' + c[1], false); return { command: c, success: false, error: 'not found', result: null }; }
      step(c[0] + ' ' + (c[1] || '')); return { command: c, success: true, error: null, result: {} };
    }); save(); process.stdout.write(JSON.stringify(rows) + '\n'); process.exit(0);
  }
  case 'screenshot': { const p = ops.filter((x) => !x.startsWith('--')).pop(); fs.writeFileSync(p, 'PNG' + s.seq + Math.random()); ok({ path: p }, 'screenshot'); break; }
  case 'dialog': if (rest[0] !== 'status' && fs.existsSync(F('nodialog'))) bad('No dialog is open', 'dialog'); if (rest[0] === 'status') ok({ hasDialog: fs.existsSync(F('dialog')), message: 'Delete it?', type: 'confirm' }, 'dialog'); try { fs.unlinkSync(F('dialog')); } catch (e) {} ok({}, 'dialog'); break;
  case 'flow': out({ success: true, data: { steps: s.steps }, error: null }); break;
  case 'state': { const p = rest[1] + (fs.existsSync(F('encrypt')) ? '.enc' : ''); fs.writeFileSync(p, '{}'); ok({ path: p }, null); break; }
  case 'tab': if (!rest[0] || rest[0] === 'list') ok({ tabs: [{ active: false, tabId: 't1', url: 'http://a/', title: 'A' }, { active: true, tabId: 't4', url: s.url, title: 'B' }] }, 'tab_list'); ok({}, 'tab_new'); break;
  default: ok({}, (NAMES[cmd] || cmd) + (ops[0] ? ' ' + ops[0] : ''));
}
