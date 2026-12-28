'use strict';
/*
 * copy-runtime.js <dest> [--remove] [--own-folder]
 *
 * Copies to <dest>: scripts/ (without the build, test, CI and install files), adapters/census/,
 * harness-profiles.json and .qa/config.json.example. New runtime scripts ship without a change here.
 *
 * <dest> can be a folder where people keep files of their own (~/.claude), so:
 *  - Every file written is listed with its hash in <dest>/scripts/.qa-e2e-pilot-files, and the list is
 *    saved before a file is touched. A stop at any point can be continued, by an install or a removal.
 *  - A file this script did not write, or that was edited since, is never overwritten or deleted. It is
 *    moved to a free backup name, and removal gives the original back.
 *  - The list can come with someone's project, so its entries are checked and never trusted.
 *  - One run at a time works on a <dest>; another one waits.
 *  - Links below <dest> that lead out of it are refused, unless --own-folder says that <dest> is the
 *    person's own folder (dotfiles are often linked). A link into this engine is always refused.
 */
const fs = require('fs'), os = require('os'), path = require('path'), crypto = require('crypto');

const ROOT = fs.realpathSync(path.resolve(__dirname, '..'));
const TMP = '.qa-e2e-pilot-tmp-', GONE = '.removed-qa-e2e-pilot', LOCK = 'scripts/.qa-e2e-pilot-lock';
const BAK = '.bak-qa-e2e-pilot', EDITED = '.edited-qa-e2e-pilot', LIST = 'scripts/.qa-e2e-pilot-files';
const DEV_ONLY = /^scripts\/(tests\/.*|build-adapter\.sh|validate-adapters\.sh|run-engine-ci\.sh|check-suite-coverage\.sh|install\.sh|copy-runtime\.(sh|js)|skills\.json)$/;
const SHIPPED = /^(scripts\/.+|adapters\/census\/.+|harness-profiles\.json|\.qa\/config\.json\.example)$/;

const args = process.argv.slice(2), flags = args.filter((a) => a.startsWith('--')), rest = args.filter((a) => !a.startsWith('--'));
if (rest.length !== 1 || !rest[0] || flags.some((f) => f !== '--remove' && f !== '--own-folder')) {
  process.stderr.write('usage: copy-runtime.sh <dest> [--remove] [--own-folder]\n'); process.exit(2);
}
const DEST = path.resolve(rest[0]), REMOVE = flags.includes('--remove'), OWN = flags.includes('--own-folder');
const say = (m) => process.stdout.write(m + '\n');
const stop = (m, code) => { process.stderr.write('copy-runtime: ' + m + '\n'); process.exit(code || 1); };

const stat = (p) => { try { return fs.lstatSync(p); } catch (e) { if (e.code === 'ENOENT' || e.code === 'ENOTDIR') return null; throw e; } };
const hash = (p) => crypto.createHash('sha256').update(fs.readFileSync(p)).digest('hex');
const inside = (dir, p) => p === dir || p.startsWith(dir + path.sep);
const at = (rel) => path.join(DEST, rel);
const safeRel = (rel) => SHIPPED.test(rel) && path.posix.normalize(rel) === rel && !rel.split('/').includes('..') && !rel.includes('\\') && rel !== LIST;
function freeName(p) { for (let n = 1; ; n++) { const c = n === 1 ? p : p + '.' + n; if (!stat(c)) return c; } }
function put(p, write) { // whole or not at all
  const tmp = p + TMP + process.pid;
  try { write(tmp); fs.renameSync(tmp, p); } catch (e) { fs.rmSync(tmp, { force: true }); throw e; }
}

// Move a file aside without ever landing on another one, also when something else makes it just then.
function moveAside(from, name) {
  for (;;) {
    const to = freeName(name);
    if (stat(from).isFile()) {
      try { fs.linkSync(from, to); fs.unlinkSync(from); return to; } catch (e) {
        if (e.code === 'EEXIST') continue;
        if (!['EPERM', 'ENOTSUP', 'EOPNOTSUPP', 'ENOSYS', 'EXDEV'].includes(e.code) || stat(to)) throw e; // no hard links here
      }
    }
    fs.renameSync(from, to); return to;
  }
}

// The lock is a folder that holds one file, named after its holder. It is renamed into place with that
// file already in it, which only works while nobody holds it. Only that very file is ever removed, and
// the folder only when it is empty, so a late waiter cannot take away the next holder's lock.
function lock() {
  const dir = at(LOCK), host = os.hostname().replace(/[^\w.-]/g, '_');
  const me = process.pid + '-' + crypto.randomBytes(6).toString('hex') + '@' + host, staged = dir + '-' + me;
  const until = Date.now() + 60000;
  const quiet = (fn) => { try { return fn(); } catch (e) { return null; } }; // someone else was first
  const dead = (name) => {
    const m = /^(\d+)-[0-9a-f]+@(.*)$/.exec(name);
    if (!m || m[2] !== host) return false;
    try { process.kill(Number(m[1]), 0); return false; } catch (e) { return e.code === 'ESRCH'; }
  };
  const drop = (d, name) => { quiet(() => fs.unlinkSync(path.join(d, name))); quiet(() => fs.rmdirSync(d)); };
  process.on('exit', () => { drop(staged, me); });
  for (;;) {
    try {
      fs.mkdirSync(staged, { recursive: true }); fs.writeFileSync(path.join(staged, me), '');
      fs.renameSync(staged, dir);
      const release = () => drop(dir, me);
      process.on('exit', release);
      for (const n of quiet(() => fs.readdirSync(path.dirname(dir))) || []) { // left by a run that was killed
        const name = n.slice(path.basename(dir).length + 1);
        if (n.startsWith(path.basename(dir) + '-') && dead(name)) drop(path.join(path.dirname(dir), n), name);
      }
      return release;
    } catch (e) { if (!['EEXIST', 'ENOTEMPTY', 'ENOENT', 'EPERM', 'EBUSY'].includes(e.code)) throw e; }
    for (const n of quiet(() => fs.readdirSync(dir)) || []) if (dead(n)) drop(dir, n);
    if (Date.now() > until) stop('another install or removal is working in ' + DEST + ' (' + dir + '). Nothing was changed.');
    Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, 50);
  }
}

// The folder that a path really lies in, for the part of it that exists.
function realParent(p) {
  let d = path.dirname(p); const missing = [];
  while (!fs.existsSync(d)) {
    const st = stat(d);
    if (st && !st.isSymbolicLink()) continue;              // made just now by a run at the same time
    if (st) stop(d + ' is a link to nothing. Remove it and run this again.');
    missing.unshift(path.basename(d)); d = path.dirname(d);
  }
  return path.join(fs.realpathSync(d), ...missing);
}
function checkPlace(rel) {
  const real = realParent(at(rel)), dest = fs.realpathSync(DEST);
  if (inside(ROOT, real) && (!inside(ROOT, dest) || real === path.join(ROOT, path.dirname(rel)))) stop(path.dirname(at(rel)) + ' is a link into the engine itself (' + ROOT + '). Remove the link first.');
  if (!OWN && !inside(dest, real)) stop(path.dirname(at(rel)) + ' is a link that leads out of ' + DEST + ', so nothing was changed there.');
}

function load() {
  if (!stat(at(LIST))) return {};
  let files;
  try { files = JSON.parse(fs.readFileSync(at(LIST), 'utf8')).files; } catch (e) { files = null; }
  if (!files || typeof files !== 'object' || Array.isArray(files)) stop(at(LIST) + ' cannot be read, so it is not known which files are ours. Nothing was changed.');
  const out = {};
  for (const rel of Object.keys(files)) {
    const f = files[rel];
    const ok = safeRel(rel) && f && Array.isArray(f.sha) && f.sha.every((h) => /^[0-9a-f]{64}$/.test(h))
      && (f.backup === null || (typeof f.backup === 'string' && f.backup.startsWith(rel + BAK) && /^(\.\d+)?$/.test(f.backup.slice((rel + BAK).length))));
    if (!ok) { process.stderr.write('copy-runtime: ignored a list entry that this script did not write: ' + JSON.stringify(rel) + '\n'); continue; }
    out[rel] = { sha: f.sha, backup: f.backup, theirs: f.theirs === true, removing: f.removing === true };
  }
  return out;
}
function save(files) {
  fs.mkdirSync(path.dirname(at(LIST)), { recursive: true });
  put(at(LIST), (tmp) => fs.writeFileSync(tmp, JSON.stringify({ version: 1, files }, null, 1) + '\n'));
}
const isOurs = (rel, f) => { const st = stat(at(rel)); return !!(st && st.isFile() && f && !f.theirs && f.sha.includes(hash(at(rel)))); };

function installOne(rel, files) {
  const src = path.join(ROOT, rel), to = at(rel), want = hash(src);
  fs.mkdirSync(path.dirname(to), { recursive: true });
  const st = stat(to);
  let f = files[rel];
  if (st && !isOurs(rel, f)) {
    const same = st.isFile() && hash(to) === want;
    if (same && (!f || f.theirs)) { files[rel] = { sha: [want], backup: null, theirs: true }; save(files); return; } // their own copy stays theirs
    if (!same) {
      // Theirs from before we came, unless we had already installed ours here: then it is our file, edited.
      const original = !f || f.theirs || f.removing || (f.backup !== null && !stat(at(f.backup)));
      const keep = path.relative(DEST, freeName(to + (original ? BAK : EDITED)));
      if (original) { files[rel] = f = { sha: [want], backup: keep }; save(files); }
      say('kept your ' + to + ' as ' + moveAside(to, at(keep)));
    }
  }
  // Both versions count as ours until the new one is in place.
  files[rel] = { sha: [...new Set([...(f && !f.theirs ? f.sha : []), want])], backup: f && !f.theirs ? f.backup : null };
  save(files);
  put(to, (tmp) => { fs.copyFileSync(src, tmp); fs.chmodSync(tmp, fs.statSync(src).mode & 0o777); });
  files[rel].sha = [want]; save(files);
}

function removeOne(rel, files) {
  const f = files[rel], to = at(rel), bak = f.backup && at(f.backup), haveBak = !!(bak && stat(bak));
  const done = () => { delete files[rel]; save(files); };
  if (f.theirs) return done();
  if (f.removing && bak && !haveBak) return done();          // given back before an earlier run stopped
  const st = stat(to);
  if (st && !isOurs(rel, f)) {
    if (!haveBak) { say('left ' + to + ': it was changed after it was installed'); return done(); }
    say('kept your changed ' + to + ' as ' + moveAside(to, to + EDITED));
  }
  // The list may be someone else's: a file this version does not ship is moved aside, not deleted.
  if (stat(to) && !shipped.includes(rel)) say('moved ' + to + ', which is no longer used, to ' + moveAside(to, to + GONE));
  if (haveBak) { f.removing = true; save(files); fs.renameSync(bak, to); } else if (stat(to)) fs.unlinkSync(to);
  done();
}

function sources() {
  const out = [];
  const walk = (rel) => {
    const st = fs.statSync(path.join(ROOT, rel));
    if (st.isDirectory()) { for (const n of fs.readdirSync(path.join(ROOT, rel)).sort()) walk(rel + '/' + n); } else if (!DEV_ONLY.test(rel) && safeRel(rel)) out.push(rel);
  };
  ['scripts', 'adapters/census', 'harness-profiles.json', '.qa/config.json.example'].forEach(walk);
  return out;
}

// What an interrupted run left half written.
function sweep(rels) {
  for (const d of new Set([LIST, ...rels].map((r) => path.dirname(at(r))))) {
    let names = []; try { names = fs.readdirSync(d); } catch (e) { continue; }
    for (const n of names) { const i = n.lastIndexOf(TMP); if (i > 0 && /^\d+$/.test(n.slice(i + TMP.length))) fs.rmSync(path.join(d, n), { force: true }); }
  }
}

const shipped = sources();
let failed = 0;
const each = (list, fn) => { for (const rel of list) { try { fn(rel); } catch (e) { failed++; process.stderr.write('copy-runtime: ' + at(rel) + ': ' + e.message + '\n'); } } };

if (REMOVE) {
  if (!stat(at(LIST))) process.exit(0);
  checkPlace(LIST);
  const release = lock();
  const files = load(), rels = Object.keys(files);
  rels.forEach(checkPlace); sweep(rels);
  each(rels, (rel) => removeOne(rel, files));
  if (failed) stop(failed + ' file(s) could not be removed. Fix the cause above and run this again.');
  fs.rmSync(at(LIST), { force: true });
  const prune = (d) => { try { fs.rmdirSync(at(d)); } catch (e) { /* not empty, a link, or not there */ } };
  ['scripts/browser', 'adapters/census', 'adapters', '.qa'].forEach(prune);
  release(); prune('scripts');
  say('removed the engine\'s runtime files from ' + DEST);
} else {
  fs.mkdirSync(DEST, { recursive: true });
  if (fs.realpathSync(DEST) === ROOT) stop(DEST + ' is the engine itself', 2);
  const list = shipped;
  checkPlace(LIST);
  lock();
  list.forEach(checkPlace);
  const files = load(), gone = Object.keys(files).filter((r) => !list.includes(r));
  gone.forEach(checkPlace); sweep(list.concat(gone));
  for (const rel of list) { const st = stat(at(rel)); if (st && st.isDirectory()) stop(at(rel) + ' is a folder, and a file belongs there. Nothing was changed.'); }
  each(list, (rel) => installOne(rel, files));
  each(gone, (rel) => removeOne(rel, files));               // shipped by an earlier version only
  if (failed) stop(failed + ' file(s) could not be installed. Fix the cause above and run this again.');
  say('runtime scripts placed under ' + at('scripts'));
}
