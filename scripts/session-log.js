'use strict';
/*
 * session-log.js <run-id> — the Playwright session log (--save-session) that belongs to a run, or nothing.
 *
 * Used by session-preflight.sh, which derives the toolstream from it, and by checkpoint.sh, which says
 * whether there is a capture channel. One answer for both: when they differ, a run is called verified on
 * a log that nobody read, or unverified although it has one.
 *
 * QA_SESSION_LOG names the log and is taken as it is. Otherwise it is the newest log under
 * .playwright-mcp/ that was written since the run began and holds at least one call. A log from before the
 * run is some other run's: it proves nothing about this one. Without a known start nothing is accepted.
 */
const fs = require('fs'), path = require('path');
const { spawnSync } = require('child_process');

const ms = (t) => { const n = Date.parse(t); return Number.isFinite(n) ? n : Infinity; };
const mtime = (p) => { try { const st = fs.statSync(p); return st.isFile() ? st.mtimeMs : null; } catch (e) { return null; } };

// The earliest trace of the run: its manifest, its first journal line or its oldest file.
function began(dir) {
  let t = Infinity;
  try { t = Math.min(t, ms(JSON.parse(fs.readFileSync(path.join(dir, 'run-manifest.json'), 'utf8')).started_at)); } catch (e) { /* none */ }
  try { t = Math.min(t, ms(JSON.parse(fs.readFileSync(path.join(dir, 'journal.ndjson'), 'utf8').split('\n')[0]).t)); } catch (e) { /* none */ }
  try { for (const n of fs.readdirSync(dir)) { const m = mtime(path.join(dir, n)); if (m !== null) t = Math.min(t, m); } } catch (e) { /* none */ }
  if (t === Infinity) { try { t = fs.statSync(dir).mtimeMs; } catch (e) { /* no such run */ } } // nothing in it yet
  return t;
}
function hasCalls(file) {
  const r = spawnSync(process.execPath, [path.join(__dirname, '../skills/driving-browser-qa/scripts/session-to-toolstream.js'), file], { encoding: 'utf8', maxBuffer: 1 << 28 });
  return r.status === 0 && r.stdout.trim() !== '';
}
function resolve(runId, env) {
  if (env.QA_SESSION_LOG) return mtime(env.QA_SESSION_LOG) === null ? '' : env.QA_SESSION_LOG;
  const root = '.playwright-mcp', start = began(path.join('.qa/runs', runId)), found = [];
  let names = []; try { names = fs.readdirSync(root); } catch (e) { return ''; }
  for (const n of names) {
    const p = /\.md$/.test(n) ? root + '/' + n : /^session-/.test(n) ? root + '/' + n + '/session.md' : null;
    const m = p && mtime(p);
    if (m && m >= start - 1000) found.push({ p, m }); // some file systems keep whole seconds only
  }
  found.sort((a, b) => b.m - a.m);
  const hit = found.find((f) => hasCalls(f.p));
  return hit ? hit.p : '';
}
module.exports = { resolve };
if (require.main === module) { const p = resolve(process.argv[2] || '', process.env); if (p) process.stdout.write(p + '\n'); }
