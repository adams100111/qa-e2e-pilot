'use strict';
/*
 * session-log.js <run-id>            the Playwright session log (--save-session) that belongs to a run
 * session-log.js <run-id> --events   the calls in it that were made during the run, as toolstream events
 * session-log.js <run-id> --mark     this run is active from now on (--late: it already was for a while;
 *                                    --fresh: its journal begins here, so earlier marks are an earlier try's;
 *                                    --resumed: it was paused and goes on now)
 *
 * Used by session-preflight.sh, which derives the toolstream, and by checkpoint.sh, which says whether
 * there is a capture channel. One answer for both: when they differ, a run is called verified on a log
 * that nobody read, or unverified although it has one.
 *
 * One Playwright server writes one log for as long as it lives, over any number of runs. A call made
 * during another run proves nothing about this one. So a timeline is kept in <runs>/.session-marks.ndjson:
 * whenever another run than the last one writes to its journal, journal.sh marks how long each log is.
 * The stretch up to the next mark belongs to the run that was marked. A run whose journal was opened late
 * was active before its mark, so the stretch before it is of nobody, unless no other run was there at all.
 * When it cannot be told, nothing is accepted.
 *
 * TWO RUNS AT THE SAME TIME on one server cannot be told apart afterwards: a call in the log names neither
 * its caller nor a time (measured on Playwright MCP 0.0.88), and both runs share one page. They show in the
 * timeline: a run that journals again after another one, without /qa-resume, was never paused. Everything
 * the others did since its last mark is then nobody's.
 *
 * QA_SESSION_LOG names the log. Otherwise it is the newest one under .playwright-mcp/ with a call in it.
 */
const fs = require('fs'), path = require('path');
const { sessionToEvents } = require('../skills/driving-browser-qa/scripts/session-to-toolstream.js');

const BASE = process.env.QA_BASE || '.qa/runs', MARKS = path.join(BASE, '.session-marks.ndjson'), OWNER = path.join(BASE, '.session-owner');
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
function marks() {
  let text = ''; try { text = fs.readFileSync(MARKS, 'utf8'); } catch (e) { return []; }
  const out = [];
  for (const l of text.split('\n')) { if (!l) continue; try { const m = JSON.parse(l); if (m && m.run && m.logs) out.push(m); else out.push({ run: null, logs: {} }); } catch (e) { out.push({ run: null, logs: {} }); } }
  return out;
}
function mark(id, late, fresh, resumed) {
  const m = { run: id, at: Date.now(), late, fresh, resumed, logs: {} };
  for (const p of logs()) m.logs[path.resolve(p)] = file(p).size;
  fs.mkdirSync(BASE, { recursive: true });
  fs.appendFileSync(MARKS, JSON.stringify(m) + '\n');
  fs.writeFileSync(OWNER, id + '\n');            // journal.sh reads this, and calls here only on a change
}

// The earliest trace of the run: its manifest, its first journal line or its oldest file.
function began(id) {
  const dir = path.join(BASE, id); let first = null;
  try { first = JSON.parse(fs.readFileSync(path.join(dir, 'journal.ndjson'), 'utf8').split('\n')[0]); } catch (e) { /* none */ }
  const t = Math.min(ms((json(path.join(dir, 'run-manifest.json')) || {}).started_at), ms((first || {}).t), ...times(dir));
  if (t !== Infinity) return t;
  try { return fs.statSync(dir).mtimeMs; } catch (e) { return t; } // nothing in it yet
}

// Which marks begin a stretch that another run shared, and which run that was.
function shared(all) {
  const out = new Map();
  all.forEach((m, i) => {
    if (!m.run || m.resumed || m.fresh) return;
    let last = i - 1; while (last >= 0 && all[last].run !== m.run) last--;
    if (last >= 0) for (let j = last + 1; j < i; j++) out.set(j, m.run);
  });
  return out;
}
let mixed = false;

// What was written to a log while the run was active, or null when that cannot be told.
function part(id, p, explicit) {
  const full = path.resolve(p), st = file(p), all = marks();
  const begins = all.map((m) => m.run === id && m.fresh).lastIndexOf(true), first = begins < 0 ? all.findIndex((m) => m.run === id) : begins;
  const managed = full.startsWith(path.resolve('.playwright-mcp') + path.sep);
  // Length at a mark: a log that was not there yet had none. For a log elsewhere only its age can tell.
  const at = (m) => (Number.isFinite(m.logs[full]) ? m.logs[full] : managed || m.at < (st.birthtimeMs || 0) ? 0 : NaN);
  let out = '';
  if (first < 0 || (first === 0 && all[0].late)) {
    // Nothing says when it began to use the log: take it whole, or up to the next run, if it was alone.
    if (!explicit) {
      if (st.mtimeMs < began(id) - 1000) return null; // some file systems keep whole seconds only
      if (list(BASE).some((n) => n !== id && n[0] !== '.' && !all.some((m) => m.run === n) && times(path.join(BASE, n)).some((t) => t >= (st.birthtimeMs || 0)))) return null;
    }
    if (first < 0) return all.length ? null : fs.readFileSync(p, 'utf8');
  }
  const bytes = fs.readFileSync(p), both = shared(all);
  for (let i = Math.max(first, 0); i < all.length; i++) {
    if (all[i].run !== id) continue;
    let next = i + 1; while (next < all.length && all[next].run === id) next++;
    const from = i === 0 && all[0].late ? 0 : at(all[i]), to = next < all.length ? at(all[next]) : bytes.length;
    const lost = next < all.length && (all[next].late || !all[next].run); // the next one was here already
    if (!(from <= to && to <= bytes.length)) return null; // not the file that was marked
    let alone = true; for (let j = i; j < next; j++) if (both.has(j)) alone = false;
    if (!alone && to > from) mixed = true;
    if (!lost && alone) out += bytes.subarray(from, to).toString('utf8') + '\n';
    i = next - 1;
  }
  return out;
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
if (!id) { process.stderr.write('usage: session-log.js <run-id> [--events|--mark [--late] [--fresh]]\n'); process.exit(2); }
if (mode === '--mark') mark(id, process.argv.includes('--late'), process.argv.includes('--fresh'), process.argv.includes('--resumed'));
else {
  const r = resolve(id);
  // Also said by the other run, whose calls may be in a stretch that is nobody's.
  if (mixed || [...shared(marks()).values()].includes(id)) {
    process.stderr.write('Two runs worked at the same time on one Playwright server. Its log does not say which run made a call, so the calls made meanwhile count for neither. Use the agent-browser driver (browser.driver), which gives each run its own browser, or run one after the other; /qa-resume goes on with a paused run.\n');
  }
  if (r) process.stdout.write(mode === '--events' ? r.events.map((e) => JSON.stringify(e) + '\n').join('') : r.path + '\n');
}
