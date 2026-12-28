'use strict';
/*
 * session-log.js <run-id>            the Playwright session log (--save-session) that belongs to a run
 * session-log.js <run-id> --events   the calls in it that were made during the run, as toolstream events
 * session-log.js <run-id> --note     how long each log is now; journal.sh calls this when a run begins
 *
 * Used by session-preflight.sh, which derives the toolstream, and by checkpoint.sh, which says whether
 * there is a capture channel. One answer for both: when they differ, a run is called verified on a log
 * that nobody read, or unverified although it has one.
 *
 * One Playwright server writes one log for as long as it lives, over any number of runs. A call made
 * during another run proves nothing about this one, so only this run's part of a log counts: from the
 * length noted when it began up to the length noted when the next run began. A run without a note (its
 * journal was started late) gets a log only when it was written since the run began and no other run was
 * active while it was being written. When it cannot be told, nothing is accepted.
 *
 * QA_SESSION_LOG names the log. Otherwise it is the newest one under .playwright-mcp/ with a call in it.
 */
const fs = require('fs'), path = require('path');
const { sessionToEvents } = require('../skills/driving-browser-qa/scripts/session-to-toolstream.js');

const BASE = process.env.QA_BASE || '.qa/runs', NOTE = 'session-logs.json';
const ms = (t) => { const n = Date.parse(t); return Number.isFinite(n) ? n : Infinity; };
const file = (p) => { try { const st = fs.statSync(p); return st.isFile() ? st : null; } catch (e) { return null; } };
const list = (d) => { try { return fs.readdirSync(d); } catch (e) { return []; } };
const json = (p) => { try { return JSON.parse(fs.readFileSync(p, 'utf8')); } catch (e) { return null; } };
const times = (dir) => list(dir).map((n) => file(path.join(dir, n))).filter(Boolean).map((st) => st.mtimeMs);

function logs() {
  const out = process.env.QA_SESSION_LOG ? [process.env.QA_SESSION_LOG] : [];
  for (const n of list('.playwright-mcp')) {
    if (/\.md$/.test(n)) out.push('.playwright-mcp/' + n); else if (/^session-/.test(n)) out.push('.playwright-mcp/' + n + '/session.md');
  }
  return out.filter(file);
}
function noted(id) {
  const d = json(path.join(BASE, id, NOTE));
  return d && Number.isFinite(d.at) && d.logs && typeof d.logs === 'object' ? d : null;
}
function note(id) {
  const dir = path.join(BASE, id), out = { at: Date.now(), logs: {} };
  for (const p of logs()) out.logs[path.resolve(p)] = file(p).size;
  fs.mkdirSync(dir, { recursive: true });
  try { fs.writeFileSync(path.join(dir, NOTE), JSON.stringify(out) + '\n', { flag: 'wx' }); } catch (e) { if (e.code !== 'EEXIST') throw e; }
}

// The earliest trace of the run: its manifest, its first journal line or its oldest file.
function began(id) {
  const dir = path.join(BASE, id); let first = null;
  try { first = JSON.parse(fs.readFileSync(path.join(dir, 'journal.ndjson'), 'utf8').split('\n')[0]); } catch (e) { /* none */ }
  const t = Math.min(ms((json(path.join(dir, 'run-manifest.json')) || {}).started_at), ms((first || {}).t), ...times(dir));
  if (t !== Infinity) return t;
  try { return fs.statSync(dir).mtimeMs; } catch (e) { return t; } // nothing in it yet
}

// The part of a log that was written during the run, or null when that cannot be told.
function part(id, p, explicit) {
  const mine = noted(id), full = path.resolve(p), st = file(p), others = list(BASE).filter((n) => n !== id);
  let from = 0, to = st.size;
  if (mine) {
    from = mine.logs[full] || 0;
    if (from > st.size) return null;              // not the file that was noted
    for (const n of others) { const o = noted(n); if (o && o.at > mine.at && Number.isFinite(o.logs[full])) to = Math.min(to, o.logs[full]); }
  } else if (!explicit) {
    if (st.mtimeMs < began(id) - 1000) return null; // some file systems keep whole seconds only
    if (others.some((n) => times(path.join(BASE, n)).some((t) => t >= (st.birthtimeMs || 0)))) return null;
  }
  return to > from ? fs.readFileSync(p).subarray(from, to).toString('utf8') : '';
}
function resolve(id) {
  const named = process.env.QA_SESSION_LOG;
  if (named) { const text = file(named) && part(id, named, true); return text || text === '' ? { path: named, events: sessionToEvents(text) } : null; }
  for (const p of logs().sort((a, b) => file(b).mtimeMs - file(a).mtimeMs)) {
    const text = part(id, p, false), events = text ? sessionToEvents(text) : [];
    if (events.length) return { path: p, events };
  }
  return null;
}

const [id, mode] = process.argv.slice(2);
if (!id) { process.stderr.write('usage: session-log.js <run-id> [--events|--note]\n'); process.exit(2); }
if (mode === '--note') note(id);
else {
  const r = resolve(id);
  if (r) process.stdout.write(mode === '--events' ? r.events.map((e) => JSON.stringify(e) + '\n').join('') : r.path + '\n');
}
