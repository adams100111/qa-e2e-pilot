'use strict';
/*
 * playwright-attach.js — one Playwright MCP call on the page agent-browser already has open.
 *
 * For what agent-browser cannot do (dropping external files or data onto an element). The pinned
 * Playwright MCP is started for this one call, attached to agent-browser's own browser, and ended. The
 * page, its sign-in and its form state are the run's own; no second browser is opened.
 */
const os = require('os');
const fs = require('fs');
const path = require('path');
const { spawn } = require('child_process');
const { DriverError } = require('./session.js');

function rpc(child, ms) {
  let id = 0, buf = '', err = '';
  const waiting = new Map();
  const failAll = (m) => { for (const w of waiting.values()) w.reject(new DriverError(m)); waiting.clear(); };
  child.stdout.on('data', (d) => {
    buf += d;
    for (let i; (i = buf.indexOf('\n')) >= 0;) {
      const line = buf.slice(0, i); buf = buf.slice(i + 1);
      let m; try { m = JSON.parse(line); } catch (e) { continue; }
      const w = waiting.get(m.id); if (!w) continue;
      waiting.delete(m.id); m.error ? w.reject(new DriverError(m.error.message)) : w.resolve(m.result);
    }
  });
  child.stderr.on('data', (d) => { err = (err + d).slice(-2000); });
  child.stdin.on('error', () => {});
  child.on('error', (e) => failAll('the Playwright fallback could not be started: ' + e.message));
  child.on('exit', (c) => failAll('the Playwright fallback ended early (exit ' + c + '): ' + err.trim()));
  const timer = setTimeout(() => failAll('the Playwright fallback did not answer in ' + ms / 1000 + ' s. ' + err.trim()), ms);
  return {
    end() { clearTimeout(timer); child.removeAllListeners('exit'); child.kill(); },
    note(method, params) { child.stdin.write(JSON.stringify({ jsonrpc: '2.0', method, params }) + '\n'); },
    ask(method, params) { return new Promise((resolve, reject) => { waiting.set(++id, { resolve, reject }); child.stdin.write(JSON.stringify({ jsonrpc: '2.0', id, method, params }) + '\n'); }); }
  };
}

async function attachAndCall({ argv, cdpUrl, pageUrl, tool, args }) {
  if (!cdpUrl) throw new DriverError('agent-browser gave no address to attach Playwright to');
  const out = fs.mkdtempSync(path.join(os.tmpdir(), 'qa-pw-'));
  const child = spawn(argv[0], argv.slice(1).concat(['--cdp-endpoint', cdpUrl, '--allow-unrestricted-file-access', '--output-dir', out]), { stdio: ['pipe', 'pipe', 'pipe'] });
  const c = rpc(child, Number(process.env.QA_BROWSER_FALLBACK_MS || 90000));
  const call = async (name, a) => {
    const r = await c.ask('tools/call', { name, arguments: a });
    const text = (r.content || []).map((x) => x.text || '').join('\n');
    if (r.isError) throw new DriverError(text.replace(/^### Error\s*/, ''));
    return text;
  };
  try {
    await c.ask('initialize', { protocolVersion: '2024-11-05', capabilities: {}, clientInfo: { name: 'qa-browser-driver', version: '1' } });
    c.note('notifications/initialized');
    // Playwright picks a tab of its own choosing; act only on the page the run is on.
    const tabs = [...(await call('browser_tabs', { action: 'list' })).matchAll(/^- (\d+): (\(current\) )?\[.*\]\((.*)\)\s*$/gm)].map((m) => ({ i: +m[1], cur: !!m[2], url: m[3] }));
    const same = tabs.filter((t) => t.url === pageUrl);
    if (same.length !== 1) throw new DriverError(same.length ? 'two open tabs show ' + pageUrl + ', so the right one is not certain. Close the other tab first.' : 'Playwright does not see the page ' + pageUrl);
    if (!same[0].cur) await call('browser_tabs', { action: 'select', index: same[0].i });
    await call(tool, args);
  } finally { c.end(); fs.rmSync(out, { recursive: true, force: true }); }
}

module.exports = { attachAndCall };
