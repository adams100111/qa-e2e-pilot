'use strict';
/*
 * secrets.js — keeps a value that was typed as a secret out of everything a run records, whatever file,
 * script or variable it came from.
 *
 * browser.sh knows the real value at the moment it types it. Before it does, the value is remembered
 * here as a keyed fingerprint, never as text, in ~/.local/share/qa-e2e-pilot/secrets (only this user can
 * read it, outside the project, so it is not shared with a run folder). <run>/.browser-secrets names
 * that file. Every writer of a run (capture-hook.sh, journal.sh, record-evidence.sh, bug-log.sh) passes
 * its text through `scrub` when that name is there. Lines that were already in the toolstream or the
 * journal are blanked in place, with the same length, so that nobody appending at that moment loses a line.
 *
 * Two levels:
 *   secret  a password-like field, textEnv/valueEnv or textFile/valueFile: masked everywhere
 *   typed   other text that came through standard input, where nobody can say what it is: masked in the
 *           act and in shell commands, while a read-back of it stays usable as evidence
 * Values under 8 characters are matched as whole words only. Under 4 they are masked in shell commands
 * and their output, but not in page text and notes, where "12" or "200" is evidence.
 *
 *   secrets.js learn <run-dir>                        stdin: JSON list of secret values
 *   secrets.js scrub <run-dir> command|output|other   stdin: JSON or text; prints it scrubbed
 *   secrets.js args  <run-dir> <arg>...               prints the arguments scrubbed, each ended by NUL
 * EXIT 0 done · 1 the fingerprints are missing or cannot be written, so nothing was printed
 */
const fs = require('fs'), os = require('os'), path = require('path'), crypto = require('crypto');

const MARKER = '.browser-secrets', MASK = '<redacted>';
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
const whole = (s, from, to) => !(from > 0 && WORDCHAR.test(s[from]) && WORDCHAR.test(s[from - 1])) && !(to < s.length && WORDCHAR.test(s[to - 1]) && WORDCHAR.test(s[to]));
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
  return { file, key: Buffer.from(lines[0].key, 'base64'), base: lines[0].base, items: lines.slice(1) };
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
function learn(runDir, values, level) {
  const wanted = [...new Set(values.map(String))].filter(Boolean);
  if (!wanted.length || !fs.existsSync(runDir)) return;
  if (!open(runDir)) create(runDir);
  const st = open(runDir), known = new Set(st.items.map((i) => i.level + i.mac)), add = [];
  for (const v of wanted) for (const s of spellings(v)) {
    const it = { level, n: v.length, len: s.length, roll: roll(s.slice(0, HEAD), st.base), mac: mac(st.key, s) };
    if (!known.has(it.level + it.mac)) { known.add(it.level + it.mac); add.push(JSON.stringify(it)); }
  }
  if (!add.length) return;                      // known, so everything written since was already checked
  fs.appendFileSync(st.file, add.join('\n') + '\n');
  blank(runDir, wanted, level);
}

// ── taking values out of new text ───────────────────────────────────────────
function scrubText(st, s, where) {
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
        if (items.some((it) => it.mac === m && (it.n >= 8 || whole(s, i, i + len)))) hits.push([i, i + len]);
      }
      if (i + w >= s.length) break;
      h = (Math.imul((h - Math.imul(s.charCodeAt(i) + 1, top)) | 0, st.base) + s.charCodeAt(i + w) + 1) | 0;
    }
  }
  if (!hits.length) return s;
  hits.sort((a, b) => a[0] - b[0] || b[1] - a[1]);
  let out = '', at = 0, end = -1;
  for (const [a, b] of hits) { if (a >= end) { out += s.slice(at, a) + MASK; } end = Math.max(end, b); at = end; }
  return out + s.slice(at);
}
function scrubValue(st, v, where) {
  if (typeof v === 'string') return scrubText(st, v, where);
  if (typeof v === 'number') return scrubText(st, String(v), where) === String(v) ? v : MASK;
  if (Array.isArray(v)) return v.map((x) => scrubValue(st, x, where));
  if (!v || typeof v !== 'object') return v;
  const o = {}; for (const k of Object.keys(v)) Object.defineProperty(o, scrubText(st, k, where), { value: scrubValue(st, v[k], where), enumerable: true, writable: true, configurable: true });
  return o;
}
function scrub(runDir, text, where) {
  const st = open(runDir); if (!st) return text;
  let v; try { v = JSON.parse(text); } catch (e) { return scrubText(st, text, where); }
  if (v === null || typeof v !== 'object') return typeof v === 'string' ? JSON.stringify(scrubText(st, v, where)) : scrubText(st, text, where);
  const out = JSON.stringify(scrubValue(st, v, where));
  return out === JSON.stringify(v) ? text : out;      // untouched text keeps its own form
}

// ── taking a value out of lines that were written before it was known ───────
function blank(runDir, values, level) {
  const names = fs.readdirSync(runDir).filter((n) => n === 'toolstream.jsonl' || /^journal(\..+)?\.ndjson$/.test(n));
  const json = (s) => JSON.stringify(s).slice(1, -1);
  const forms = []; for (const v of values) for (const s of new Set(spellings(v).flatMap((x) => [x, json(x)]))) forms.push([s, v.length]);
  forms.sort((a, b) => b[0].length - a[0].length);
  for (const n of names) {
    const file = path.join(runDir, n), buf = fs.readFileSync(file), fd = fs.openSync(file, 'r+');
    try {
      for (let at = 0, nl; (nl = buf.indexOf(10, at)) >= 0; at = nl + 1) {
        const line = buf.toString('utf8', at, nl);
        const shellCall = n === 'toolstream.jsonl' && /"tool":\s?"Bash"/.test(line.slice(0, 40)), split = shellCall ? line.indexOf('"resultDigest"') : -1;
        const fill = (mark) => {
          let out = line;
          for (const [s, len] of forms) for (let i = 0; (i = out.indexOf(s, i)) >= 0; i += s.length) {
            const where = !shellCall ? 'other' : split < 0 || i < split ? 'command' : 'output';
            // an escape such as \n before the value is not a letter that belongs to it
            const escaped = i > 1 && /[bfnrt]/.test(out[i - 1]) && out[i - 2] === '\\';
            if (applies(level, len, where) && (len >= 8 || whole(out, i, i + s.length) || (escaped && whole(out.slice(i), 0, s.length)))) out = out.slice(0, i) + mark.repeat(Buffer.byteLength(s)) + out.slice(i + s.length);
          }
          return out;
        };
        const ok = (t) => { try { JSON.parse(t); return true; } catch (e) { return false; } };
        let out = fill('*');
        if (out === line) continue;
        if (ok(line) && !ok(out)) out = fill('9');    // it stood there as a bare number
        const bytes = Buffer.from(out, 'utf8');
        if (bytes.length !== nl - at) throw new Error('a line of ' + n + ' could not be cleaned');
        fs.writeSync(fd, bytes, 0, bytes.length, at);
      }
    } finally { fs.closeSync(fd); }
  }
}

module.exports = { learn, scrub };
if (require.main === module) {
  const [mode, runDir, ...rest] = process.argv.slice(2);
  try {
    if (mode === 'learn') learn(runDir, JSON.parse(fs.readFileSync(0, 'utf8')).filter((v) => typeof v === 'string'), 'secret');
    else if (mode === 'scrub') process.stdout.write(scrub(runDir, fs.readFileSync(0, 'utf8'), rest[0] || 'other'));
    else if (mode === 'args') process.stdout.write(rest.map((a) => scrub(runDir, a, 'other') + '\0').join(''));
    else { process.stderr.write('usage: secrets.js learn|scrub|args <run-dir> ...\n'); process.exitCode = 2; }
  } catch (e) { process.stderr.write('secrets: ' + e.message + '\n'); process.exitCode = 1; }
}
