'use strict';
/*
 * secrets.js — keeps a value that was typed as a secret out of everything a run records, whatever file,
 * script or variable it came from.
 *
 * browser.sh knows the real value at the moment it types it. Before it does, the value is remembered
 * here as a keyed fingerprint, never as text, in ~/.local/share/qa-e2e-pilot/secrets (only this user can
 * read it, outside the project, so it is not shared with a run folder). <run>/.browser-secrets names
 * that file. Every writer of a run (capture-hook.sh, toolstream.sh, journal.sh, record-evidence.sh,
 * bug-log.sh, the session files) passes its text through here when that name is there. What was written
 * before is cleaned at the moment a value is learned.
 *
 * Each secret has its own mask, made with the key, as long as the text it replaces. So a record can be
 * cleaned in place without losing a line that is appended at that moment, equal values stay equal and
 * different ones different (from 4 characters on): a read-back still matches the captured call it came from, and a value that
 * was never captured still matches nothing. Identifiers (persona, criterion, verdict, times ...) are
 * never masked, nor is the sign-in name of identity.json when .qa/config.json expects it.
 *
 * Two levels:
 *   secret  a password-like field, textEnv/valueEnv or textFile/valueFile: masked everywhere
 *   typed   other text that came through standard input, where nobody can say what it is: masked in the
 *           act and in shell commands, while a read-back of it stays usable as evidence
 * Values under 8 characters are matched as whole words only. Under 4 they are masked in shell commands
 * and their output, but not in page text and notes, where "12" or "200" is evidence.
 *
 *   secrets.js learn  <run-dir>                                stdin: JSON list of secret values
 *   secrets.js scrub  <run-dir> command|output|other|record    stdin: JSON or text; prints it scrubbed
 *   secrets.js args   <run-dir> <arg>...                       prints record-evidence.sh's options, NUL-ended
 *   secrets.js append <run-dir> <file> toolstream|record       stdin: one line; scrubs and appends it
 *   secrets.js settle <run-dir>                                cleans what the run has recorded so far
 *   secrets.js masked <run-dir>                                stdin: text; says yes when it holds a mask, else no
 * EXIT 0 done · 1 the fingerprints are missing or cannot be written; nothing was printed or appended
 */
const fs = require('fs'), os = require('os'), path = require('path'), crypto = require('crypto');

const MARKER = '.browser-secrets';
const SIGNS = '*#~^=+!:';                         // a mask is made of these, so nobody takes it for a value
const WORDCHAR = /[\p{L}\p{N}]/u;
const mac = (key, s) => crypto.createHmac('sha256', key).update(s, 'utf8').digest('base64');
const dir = () => path.join(process.env.HOME || os.homedir(), '.local', 'share', 'qa-e2e-pilot', 'secrets');

// The ways in which one value is written: as it is, in JSON (also inside a JSON string), in shell
// quotes, in an address, in HTML and in base64.
function spellings(v) {
  const json = (s) => JSON.stringify(s).slice(1, -1), ascii = (s) => s.replace(/[^\x20-\x7e]/g, (c) => '\\u' + c.charCodeAt(0).toString(16).padStart(4, '0'));
  const shell = (s) => s.replace(/'/g, "'\\''"), dq = (s) => s.replace(/(["\\$`])/g, '\\$1');
  const uri = encodeURIComponent(v.replace(/[\uD800-\uDFFF]/g, (c, i) => (/[\uD800-\uDBFF][\uDC00-\uDFFF]/.test(v.slice(i, i + 2)) || (i && /[\uD800-\uDBFF][\uDC00-\uDFFF]/.test(v.slice(i - 1, i + 1))) ? c : '\uFFFD')));
  const strict = uri.replace(/[!'()*]/g, (c) => '%' + c.charCodeAt(0).toString(16).toUpperCase());
  const lower = (s) => s.replace(/%[0-9A-F]{2}/g, (c) => c.toLowerCase());
  const b64 = Buffer.from(v, 'utf8').toString('base64');
  const out = [v, json(v), ascii(json(v)), shell(v), shell(json(v)), v.replace(/'/g, "'\"'\"'"), dq(v), dq(json(v)), v.replace(/(['\\])/g, '\\$1'),
    v.replace(/[^\w@%+=:,./-]/g, '\\$&'), uri, strict, lower(strict), lower(uri), uri.replace(/%20/g, '+'), strict.replace(/%20/g, '+'),
    v.replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;'), v.replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;').replace(/"/g, '&quot;').replace(/'/g, '&#39;')];
  if (v.length >= 4) out.push(b64, Buffer.from(v + '\n', 'utf8').toString('base64'), b64.replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, ''));
  // any of them can stand in JSON, and that JSON in a JSON string (a tool's output that holds a document)
  return [...new Set(out.flatMap((s) => [s, json(s), json(json(s))]))].filter(Boolean);
}
// An escape such as \n before the value is not a letter that belongs to it.
const whole = (s, from, to) => !(from > 0 && WORDCHAR.test(s[from]) && WORDCHAR.test(s[from - 1]) && !(from > 1 && /[bfnrt]/.test(s[from - 1]) && s[from - 2] === '\\'))
  && !(to < s.length && WORDCHAR.test(s[to - 1]) && WORDCHAR.test(s[to]));
const applies = (level, n, where) => (level === 'secret' ? n >= 4 || where !== 'other' : n >= 4 && where === 'command');

// ── the fingerprints ────────────────────────────────────────────────────────
const HEAD = 8;                                   // how much of a value is looked for before all of it is compared
const roll = (s, base) => { let h = 0; for (let i = 0; i < s.length; i++) h = (Math.imul(h, base) + s.charCodeAt(i) + 1) | 0; return h; };
const lost = (runDir) => new Error('the fingerprints of the secrets typed in this run are missing, so nothing can be checked against them. If the run was moved here from another machine, delete ' + path.join(runDir, MARKER));

function open(runDir) {
  const marker = path.join(runDir, MARKER);
  let file; try { file = fs.readFileSync(marker, 'utf8').trim(); } catch (e) { if (e.code === 'ENOENT') return null; throw e; }
  if (!/[\\/]qa-e2e-pilot[\\/]secrets[\\/][0-9a-f]{32}$/.test(file)) throw lost(runDir);
  let lines; try { lines = fs.readFileSync(file, 'utf8').split('\n').filter(Boolean).map((l) => JSON.parse(l)); } catch (e) { throw lost(runDir); }
  if (!lines.length || !lines[0].key) throw lost(runDir);
  return { run: runDir, file, key: Buffer.from(lines[0].key, 'base64'), base: lines[0].base, items: lines.slice(1) };
}
function create(runDir) {
  fs.mkdirSync(dir(), { recursive: true, mode: 0o700 });
  for (const n of fs.readdirSync(dir())) { // runs that were deleted since
    const f = path.join(dir(), n);
    try { if (/^[0-9a-f]{32}$/.test(n) && !fs.existsSync(JSON.parse(fs.readFileSync(f, 'utf8').split('\n')[0]).run)) fs.unlinkSync(f); } catch (e) { /* being written */ }
  }
  const file = path.join(dir(), crypto.randomBytes(16).toString('hex'));
  fs.writeFileSync(file, JSON.stringify({ run: fs.realpathSync(runDir), key: crypto.randomBytes(32).toString('base64'), base: crypto.randomBytes(4).readInt32LE(0) | 1 }) + '\n', { mode: 0o600, flag: 'wx' });
  const tmp = path.join(runDir, MARKER + '.' + process.pid);
  fs.writeFileSync(tmp, file + '\n');
  try { fs.linkSync(tmp, path.join(runDir, MARKER)); } catch (e) {
    if (e.code === 'EEXIST') fs.unlinkSync(file); else fs.copyFileSync(tmp, path.join(runDir, MARKER), fs.constants.COPYFILE_EXCL); // no hard links here
  } finally { fs.unlinkSync(tmp); }
}
// The sign-in names the project expects stand in its config. qa-verify compares the recorded identity
// with them, by the rule of its subject_matches_expected, so that one field keeps such a name.
function isExpectedName(runDir, name) {
  let c; try { c = JSON.parse(fs.readFileSync(path.join(runDir, '..', '..', 'config.json'), 'utf8')); } catch (e) { return false; }
  const n = name.toLowerCase();
  return n !== '' && (Array.isArray(c.personas) ? c.personas : []).flatMap((p) => [p && p.expectedSubject].concat((p && p.expectedSubjects) || [])).some((x) => {
    if (typeof x !== 'string' || !x) return false;
    const e = x.toLowerCase();
    if (/[*?]/.test(e)) return new RegExp('^' + e.replace(/[.+^${}()|[\]\\]/g, '\\$&').replace(/\*/g, '[^]*').replace(/\?/g, '[^]') + '$').test(n);
    return n.includes(e) || e.includes(n);
  });
}
// The mask of one value. A value that is a number gets digits, so that it fits where JSON has a number.
// Two values of a run never share one, as far as their length leaves room.
function maskOf(st, v, taken) {
  const bytes = Buffer.byteLength(v), number = /^-?\d+(\.\d+)?$/.test(v); let mask = '';
  for (let turn = 0; turn < 500; turn++) {
    const h = crypto.createHmac('sha256', st.key).update('mask:' + turn + ':' + v, 'utf8').digest();
    mask = number ? '9' + [...h].map((b) => b % 10).join('') : '*' + [...h].map((b) => SIGNS[b & 7]).join('');
    mask = mask.slice(0, bytes).padEnd(bytes, number ? '9' : '*');
    if (mask !== v && !taken.has(mask)) break;
  }
  taken.add(mask); return mask;
}
function learn(runDir, values, level) {
  const wanted = [...new Set(values.map(String))].filter((v) => v && v !== '<redacted>');
  if (!wanted.length || !fs.existsSync(runDir)) return;
  if (!open(runDir)) create(runDir);
  const st = open(runDir), known = new Set(st.items.map((i) => i.level + i.mac)), add = [];
  const taken = new Set(st.items.map((i) => i.mask));
  for (const v of wanted) {
    const same = mac(st.key, v), had = st.items.find((i) => i.mac === same && i.n === v.length);
    const mask = had ? had.mask : maskOf(st, v, taken);
    for (const s of spellings(v)) {
      const it = { level, n: v.length, len: s.length, roll: roll(s.slice(0, HEAD), st.base), mac: mac(st.key, s), mask };
      if (!known.has(it.level + it.mac)) { known.add(it.level + it.mac); add.push(JSON.stringify(it)); }
    }
  }
  if (add.length) fs.appendFileSync(st.file, add.join('\n') + '\n');
  settle(runDir);                               // always: an earlier try can have stopped half way
}

// ── taking values out of new text ───────────────────────────────────────────
// Values in one piece of text, as [from, to, value]. In JSON source an escape is never cut in two.
function find(st, s, where, json) {
  const heads = new Map();                         // length of the head -> its hash -> length of the value -> values
  for (const it of st.items) {
    if (it.len > s.length || !applies(it.level, it.n, where)) continue;
    const w = Math.min(it.len, HEAD); if (!heads.has(w)) heads.set(w, new Map());
    const rolls = heads.get(w); if (!rolls.has(it.roll)) rolls.set(it.roll, new Map());
    const lens = rolls.get(it.roll); if (!lens.has(it.len)) lens.set(it.len, []); lens.get(it.len).push(it);
  }
  const hits = [];
  for (const [w, rolls] of heads) {
    let top = 1; for (let i = 1; i < w; i++) top = Math.imul(top, st.base);
    let h = roll(s.slice(0, w), st.base);
    for (let i = 0; ; i++) {
      const lens = rolls.get(h);
      if (lens) for (const [len, items] of lens) {
        if (i + len > s.length) continue;
        const m = mac(st.key, s.slice(i, i + len));
        const it = items.find((x) => x.mac === m && (x.n >= 8 || whole(s, i, i + len)));
        if (it && !(json && (inEscape(s, i) || inEscape(s, i + len)))) hits.push([i, i + len, it]);
      }
      if (i + w >= s.length) break;
      h = (Math.imul((h - Math.imul(s.charCodeAt(i) + 1, top)) | 0, st.base) + s.charCodeAt(i + w) + 1) | 0;
    }
  }
  return hits.sort((a, b) => a[0] - b[0] || b[1] - a[1]);
}
function inEscape(s, at) { let n = 0; while (s[at - 1 - n] === '\\') n++; return n % 2 === 1; }
const fit = (mask, bytes, fill) => mask.slice(0, bytes).padEnd(bytes, fill);
function scrubText(st, s, where, json) {
  const hits = find(st, s, where, json); if (!hits.length) return s;
  let out = '', at = 0;
  for (let k = 0; k < hits.length;) {
    const [from, first, it] = hits[k]; let to = first;
    for (k++; k < hits.length && hits[k][0] < to; k++) to = Math.max(to, hits[k][1]);
    out += s.slice(at, from) + fit(it.mask, Buffer.byteLength(s.slice(from, to)), '*'); at = to;
  }
  return out + s.slice(at);
}
function scrubNumber(st, s, where) { // only the value itself: the sign and further decimals stay, as in text
  const out = scrubText(st, s, where);
  return out === s || /^-?(0|[1-9]\d*)(\.\d+)?([eE][-+]?\d+)?$/.test(out) ? out : s.replace(/\d/g, '9');
}
// Does this text hold the mask of a value of this run? A mask of digits is known only from the list.
function hasMask(runDir, text) {
  if (/\*[*#~^=+!:]{3,}/.test(text)) return true;
  const st = open(runDir); if (!st) return false;
  for (const m of new Set(st.items.map((i) => i.mask))) if (m.length >= 4) for (let i = -1; (i = text.indexOf(m, i + 1)) >= 0;) if (whole(text, i, i + m.length)) return true;
  return false;
}

// The strings and numbers of a JSON source text: [from, to, path, isNumber].
function pieces(s) {
  const out = [], stack = []; let i = 0;
  const here = () => stack.map((f) => (f.list ? '#' : f.key));
  while (i < s.length) {
    const c = s[i], top = stack[stack.length - 1];
    if (c === '"') {
      let j = i + 1; while (s[j] !== '"') j += s[j] === '\\' ? 2 : 1;
      if (top && !top.list && top.name) { top.key = JSON.parse(s.slice(i, j + 1)); top.name = false; } // a field name
      out.push([i + 1, j, here(), false]); i = j + 1;
    } else if (c === '{') { stack.push({ name: true }); i++; } else if (c === '[') { stack.push({ list: true }); i++; } else if (c === '}' || c === ']') { stack.pop(); i++; } else if (c === ',') { if (!top.list) top.name = true; i++; } else if (/[-\d]/.test(c)) {
      let j = i + 1; while (j < s.length && /[-+.\deE]/.test(s[j])) j++;
      out.push([i, j, here(), true]); i = j;
    } else i++;
  }
  return out;
}
// Fields of a record that hold no page content, only what the kit itself calls things.
const OWN = new Set(['seq', 't', 'ts', 'event', 'childId', 'childSeq', 'runId', 'run_id', 'criterionId', 'criterion_id', 'criterion', 'scenarioId', 'scenario_id', 'personaId', 'persona_id', 'persona', 'journey_id', 'phase', 'verdict', 'confidence',
  'layer', 'suspectedLayer', 'suspected_layer', 'severity', 'kinds', 'kind', 'evidenceRefs', 'evidence_refs', 'detailRef', 'bugRef', 'bug_ref', 'bugId', 'bug_id', 'logged_at', 'criteria_order', 'order', 'tool', 'class', 'mutating', 'boundAt', 'recordedAt', 'capturedAt', 'updated_at',
  'started_at', 'sourceRef', 'provenance', 'resultDigest', 'sha256', 'file', 'sessionLog', 'channel', 'dataPolicy', 'screenshot', 'surfaceId', 'detector', 'selector', 'axis', 'observedIn', 'variant', 'originClass', 'statusClass', 'method', 'truncated', 'harness', 'format', 'schema']);
const WRAP = new Set(['#', 'criteria', 'entries', 'bugs', 'records', 'verdicts', 'steps', 'findings', 'cursor', 'outsidePlan']);
function scrubJson(st, s, whereOf) {
  let out = '', at = 0;
  for (const [from, to, where, number] of pieces(s)) {
    if (from === to) continue;
    const old = s.slice(from, to), w = whereOf(where, old); if (!w) continue;
    const now = number ? scrubNumber(st, old, w) : scrubText(st, old, w, true);
    if (now !== old) { out += s.slice(at, from) + now; at = to; }
  }
  if (!at) return s;
  out += s.slice(at); JSON.parse(out);            // never hand on a broken record
  return out;
}
const isJson = (s) => { try { const v = JSON.parse(s); return v !== null && typeof v === 'object'; } catch (e) { return false; } };
// The name of a file the kit has to find again.
const isFile = (p) => p[p.length - 1] === 'filename' && (p.length === 1 || (p.length === 2 && p[0] === 'args'));
function scrubAs(st, text, kind) {
  if (!isJson(text)) return kind === 'record' || kind === 'toolstream' ? text : scrubText(st, text, kind);
  if (kind === 'toolstream') {
    const shell = JSON.parse(text).tool === 'Bash';
    return scrubJson(st, text, (p) => (OWN.has(p[0]) || isFile(p) ? null : shell ? (p[0] === 'args' ? 'command' : 'output') : 'other'));
  }
  if (kind === 'record') return scrubJson(st, text, (p, v) => { let i = 0; while (WRAP.has(p[i])) i++; return OWN.has(p[i]) || (p[i] === 'capturedSubject' && isExpectedName(st.run, v)) ? null : 'other'; });
  return scrubJson(st, text, (p) => (kind === 'other' && isFile(p) ? null : kind));
}
function scrub(runDir, text, kind) { const st = open(runDir); return st ? scrubAs(st, text, kind) : text; }

// record-evidence.sh's options. Only those that carry content of the page are checked.
const CONTENT = new Set(['--read-back', '--observed', '--oracle', '--shape', '--steps', '--fingerprint-before', '--fingerprint-after', '--fingerprint-target', '--session-calls', '--subject', '--action', '--match', '--status', '--multiplicity']);
function scrubArgs(runDir, args) { return args.map((a, i) => (CONTENT.has(args[i - 1]) && !(args[i - 1] === '--subject' && isExpectedName(runDir, a)) ? scrub(runDir, a, 'other') : a)); }

// ── what the run has recorded so far ────────────────────────────────────────
// Written in place, each value over the same bytes, so a line that is appended meanwhile is not lost.
function cleanFile(st, file, kind) {
  const buf = fs.readFileSync(file); let fd = null;
  const put = (from, to) => {
    const old = buf.toString('utf8', from, to), now = scrubAs(st, old, kind); if (now === old) return;
    const bytes = Buffer.from(now, 'utf8'); if (bytes.length !== to - from) throw new Error(file + ' could not be cleaned');
    if (fd === null) fd = fs.openSync(file, 'r+');
    fs.writeSync(fd, bytes, 0, bytes.length, from);
  };
  try {
    if (file.endsWith('.json')) put(0, buf.length);
    else for (let at = 0, nl; (nl = buf.indexOf(10, at)) >= 0; at = nl + 1) put(at, nl);
  } finally { if (fd !== null) fs.closeSync(fd); }
}
// The plan and the settings are inputs of the run, not a record of it; a session file is written by its
// owner; created-records.json holds the ids that the clean-up deletes, which must stay usable.
const INPUTS = /^(created-records|checklist|effective-config|run-config|coverage|journeys|browser-session-)/;
function settle(runDir) {
  const st = open(runDir); if (!st) return;
  const walk = (dir, top) => {
    for (const e of fs.readdirSync(dir, { withFileTypes: true })) {
      const f = path.join(dir, e.name);
      if (e.isDirectory()) { if (!top || e.name === 'evidence') walk(f, false); continue; }
      if (!e.isFile() || (top && INPUTS.test(e.name)) || !(/\.json$/.test(e.name) || (top && /^(toolstream\.jsonl|journal(\..+)?\.ndjson)$/.test(e.name)))) continue;
      try { cleanFile(st, f, e.name === 'toolstream.jsonl' ? 'toolstream' : 'record'); } catch (err) { if (err.code !== 'ENOENT') throw err; } // replaced meanwhile
    }
  };
  walk(runDir, true);
}
// A value can be learned between the check and the append; the size of the list of fingerprints tells.
function append(runDir, file, line, kind) {
  const st = open(runDir), size = fs.statSync(st.file).size;
  fs.appendFileSync(file, scrubAs(st, line.replace(/\n$/, ''), kind) + '\n');
  if (fs.statSync(st.file).size !== size) cleanFile(open(runDir), file, kind);
}

module.exports = { learn, scrub };
if (require.main === module) {
  const [mode, runDir, ...rest] = process.argv.slice(2), stdin = () => fs.readFileSync(0, 'utf8');
  try {
    if (mode === 'learn') learn(runDir, JSON.parse(stdin()).filter((v) => typeof v === 'string'), 'secret');
    else if (mode === 'scrub') process.stdout.write(scrub(runDir, stdin(), rest[0] || 'other'));
    else if (mode === 'args') process.stdout.write(scrubArgs(runDir, rest).map((a) => a + '\0').join(''));
    else if (mode === 'append') append(runDir, rest[0], stdin(), rest[1]);
    else if (mode === 'settle') settle(runDir);
    else if (mode === 'masked') process.stdout.write(hasMask(runDir, stdin()) ? 'yes' : 'no');
    else { process.stderr.write('usage: secrets.js learn|scrub|args|append|settle|masked <run-dir> ...\n'); process.exitCode = 2; }
  } catch (e) { process.stderr.write('secrets: ' + e.message + '\n'); process.exitCode = 1; }
}
