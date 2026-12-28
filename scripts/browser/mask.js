'use strict';
/*
 * mask.js — what counts as a secret, and how it is taken out of text before anything is stored or shown.
 * Whole words of a name decide, so `password`, `accessToken` and `X-Api-Key` are secrets, while
 * `passengers`, `passed`, `compass` and `tokens_used` are evidence and stay.
 */
const WORD = new Set(['password', 'passwd', 'passcode', 'passphrase', 'pwd', 'secret', 'token', 'otp', 'pin', 'cvv', 'cvc', 'credential', 'credentials', 'apikey', 'authorization', 'bearer', 'jwt', 'sid', 'signature', 'sessionid']);
const PAIR = /\b(api key|session id|private key|access key|secret key|one time code|cc number|cc csc|security code|verification code)\b/;
const NUMERIC = /\b(password|passwd|passcode|pwd|otp|pin|cvv|cvc|one time code|cc number|cc csc|security code|verification code)\b/;
const words = (name) => String(name).replace(/([a-z0-9])([A-Z])/g, '$1 $2').toLowerCase().replace(/[^a-z0-9]+/g, ' ').trim();
function isSecret(name, value) {
  const w = words(name);
  if (typeof value === 'number') return NUMERIC.test(w);
  return PAIR.test(w) || w.split(' ').some((x) => WORD.has(x) || /(password|passwd|token|secret|apikey)$/.test(x.replace(/\d+$/, '')));
}

function maskPairs(text) {
  return String(text).replace(/([?&;#]|^)([^=&?#\s"'{}]{1,64})=([^&\s"'#]*)/g, (m, sep, k, v) => {
    let key = k; try { key = decodeURIComponent(k); } catch (e) { /* as written */ }
    return v && isSecret(key) ? sep + k + '=<redacted>' : m;
  });
}
const maskUrl = (u) => (/[?#]/.test(String(u)) ? maskPairs(u) : String(u));

function maskBody(body) {
  if (body === undefined || body === null) return '';
  const walk = (v) => {
    if (Array.isArray(v)) return v.map(walk);
    if (!v || typeof v !== 'object') return v;
    const o = {};
    for (const k of Object.keys(v)) o[k] = (typeof v[k] === 'string' || typeof v[k] === 'number') && v[k] !== '' && isSecret(k, v[k]) ? '<redacted>' : walk(v[k]);
    return o;
  };
  if (typeof body !== 'string') return JSON.stringify(walk(body));
  try { const v = JSON.parse(body); if (v && typeof v === 'object') return JSON.stringify(walk(v)); } catch (e) { /* not JSON */ }
  // form data, multipart fields, or JSON that was cut off
  return maskPairs(body)
    .replace(/(name="([^"]+)"\r?\n(?:[^\r\n]{1,1000}\r?\n){0,8}\r?\n)([^\r\n]*)/g, (m, head, k) => (isSecret(k) ? head + '<redacted>' : m))
    .replace(/("([^"\\]{1,64})"\s*:\s*")((?:[^"\\]|\\.)*)/g, (m, head, k) => (isSecret(k) ? head + '<redacted>' : m));
}

// A shell command that calls browser.sh: take out what is typed into the page and the secrets handed
// over beside it, and keep the rest of the command as it was.
const SHELL_VALUE = String.raw`('(?:[^']|'\\'')*'|"(?:[^"\\]|\\[\s\S])*"|[^\s;&|]+)`;
// The index after a double-quoted string, or after a $( ) in one, which has quotes of its own.
function afterDouble(s, i) {
  while (i < s.length && s[i] !== '"') i = s[i] === '\\' ? i + 2 : s[i] === '$' && s[i + 1] === '(' ? afterParen(s, i + 2) : i + 1;
  return i + 1;
}
function afterParen(s, i) {
  for (let open = 1; i < s.length;) {
    const c = s[i];
    if (c === '\\') i += 2;
    else if (c === "'") { const e = s.indexOf("'", i + 1); i = e < 0 ? s.length : e + 1; }
    else if (c === '"') i = afterDouble(s, i + 1);
    else { i++; if (c === '(') open++; else if (c === ')' && !--open) break; }
  }
  return i;
}
// Where the quoted parts of a shell command end. 'it'\''s' and "a"'b' are one part. A heredoc body is
// not shell text, so quotes in it mean nothing here.
function quotedParts(s) {
  const parts = [];
  let i = 0;
  while (i < s.length) {
    const c = s[i];
    if (c === '\\') { i += 2; continue; }
    if (c === '<' && s[i + 1] === '<') {
      const h = /^<<-?[ \t]*(['"]?)(\w+)\1/.exec(s.slice(i, i + 200));
      if (h) {
        const from = s.indexOf('\n', i); if (from < 0) return parts;
        const end = new RegExp('\\n[ \\t]*' + h[2] + '(?=\\n|$)', 'g'); end.lastIndex = from;
        const m = end.exec(s); if (!m) return parts;
        i = m.index + m[0].length; continue;
      }
    }
    if (c !== "'" && c !== '"') { i++; continue; }
    const start = i;
    for (;;) {
      const q = s[i++];
      if (q === "'") { const e = s.indexOf("'", i); i = e < 0 ? s.length : e + 1; } else i = afterDouble(s, i);
      while (s[i] === '\\' && i + 1 < s.length) i += 2;
      if (s[i] !== "'" && s[i] !== '"') break;
    }
    parts.push([start, Math.min(i, s.length)]);
  }
  return parts;
}

const KNOWN = new Set(['target', 'element', 'startTarget', 'endTarget', 'startElement', 'endElement', 'ref', 'selector', 'fields', 'name', 'type', 'url', 'key', 'text', 'textEnv', 'textFile', 'value', 'valueEnv', 'valueFile', 'values', 'promptText', 'accept', 'paths', 'width', 'height', 'function', 'submit', 'slowly', 'time', 'textGone', 'button', 'doubleClick', 'modifiers', 'filename', 'fullPage', 'level', 'action', 'index']);
// A call's own JSON: every key is one that a browser capability has, so its typed values can be found.
const object = (text) => {
  const ok = (v) => !v || typeof v !== 'object' || (Array.isArray(v) ? v.every(ok) : Object.keys(v).every((k) => KNOWN.has(k) && ok(v[k])));
  try { const v = JSON.parse(text); return !!v && typeof v === 'object' && ok(v); } catch (e) { return false; }
};
const unquoted = (w) => (/^'[^']*'$/.test(w) ? w.slice(1, -1) : /^"(?:[^"\\]|\\[\s\S])*"$/.test(w) ? w.slice(1, -1).replace(/\\(["\\$`])/g, '$1') : w);

// `… | browser.sh <verb> -`: whatever builds the input can hold the typed text in any form (a printf
// argument, a jq program), so every literal there goes. Kept: command names, flags, "$names", printf
// formats, cat's files, and JSON objects, whose typed values maskCommand takes out itself.
function maskFeeds(s, vars) {
  // the verb, so that `bash "$BR" browser_type -` counts too, with its input piped in or built by $( )
  const calls = [...s.matchAll(/\bbrowser_[a-z_]{1,40}["']?(?:\s|\\\n){1,20}(?:--(?:lane|state|out)(?:\s|\\\n){1,20}[^\s;|&]{1,200}(?:\s|\\\n){1,20}){0,3}(?:-(?=[\s;|&<)]|$)|(?="?\$\())/g)];
  if (!calls.length) return s;
  if (calls.length > 200) return '<withheld: too many browser calls in one command>';
  const parts = quotedParts(s), endAt = new Map(parts), startAt = new Map(parts.map(([a, b]) => [b, a]));
  const breaks = (i) => ((s[i] === ';' || (s[i] === '&' && s[i - 1] !== '>' && s[i + 1] !== '>') || (s[i] === '\n' && !/\|[ \t]*$/.test(s.slice(Math.max(0, i - 20), i)))) && s[i - 1] !== '\\');
  const edits = [];
  let covered = s.length, later = s.length;   // where the last handled pipeline and the last handled call start
  for (const c of calls.reverse()) {
    const known = c.index >= covered;           // its pipeline was handled with a later call's
    // back to where this pipeline starts, taking a { group } or ( group ) in it as a whole
    let from = c.index, depth = 0;
    const holder = parts.find(([a, b]) => a < c.index && c.index < b); if (holder) from = holder[0];
    while (!known && from > 0) {
      const i = from - 1;
      if (startAt.has(from)) { from = startAt.get(from); continue; }
      if (s[i] === ')' || s[i] === '}') depth++;
      else if (s[i] === '(' || s[i] === '{') { if (!depth) break; depth--; } else if (!depth && breaks(i)) break;
      from = i;
    }
    const feed = [];                              // [from, to, only what is quoted or a here-string]
    let bar = c.index - 1; while (!known && bar >= from && s[bar] !== '|') bar--;
    if (!known && bar >= from) feed.push([from, bar, false]);
    let to = c.index + c[0].length; const tail = to;
    for (let open = 0; to < later && (open || (!breaks(to) && s[to] !== '|')); to = endAt.has(to) ? endAt.get(to) : to + 1) {
      if (s[to] === '(') open++; else if (s[to] === ')' && --open < 0) break;
    }
    feed.push([tail, to, true]);
    later = c.index; if (!known) covered = from;
    for (const [a, b, after] of feed) {
      let first = true, cat = false, here = false, open = 0;
      for (let i = a; i < b;) {
        if (!endAt.has(i) && /[\s|;&(){}<>]/.test(s[i])) { if (/[|;&({\n]/.test(s[i])) first = true; if (s[i] === '(') open++; else if (s[i] === ')') open--; if (s.startsWith('<<<', i)) here = true; i++; continue; }
        const w0 = i; let quotes = false;
        while (i < b && (endAt.has(i) || !/[\s|;&(){}<>]/.test(s[i]))) { if (endAt.has(i)) { quotes = true; i = endAt.get(i); } else i += s[i] === '\\' ? 2 : 1; }
        const w = s.slice(w0, Math.min(i, b)), name = first && !quotes; let keep = 0;
        for (const v of w.matchAll(/\$\{?(\w+)/g)) vars.add(v[1]);
        if (name && (!after || open) && !/^\w+=/.test(w)) { first = false; cat = w === 'cat'; continue; }
        const eq = /^(?:-[\w-]*|\w+)=/.exec(w); if (eq) keep = eq[0].length; else first = false;
        const v = w.slice(keep);
        if (!v || (after && !quotes && !here && !open) || cat || /^"?\$\{?\w+\}?"?$/.test(v) || /^['"]?(?:%s|\\n)+['"]?$/.test(v) || (!keep && /^-[\w-]*$/.test(v)) || object(unquoted(v))) { here = false; continue; }
        here = false; edits.push([w0 + keep, w0 + w.length]);
      }
    }
  }
  let out = '', at = 0;
  for (const [a, b] of edits.sort((x, y) => x[0] - y[0])) { if (a < at) continue; out += s.slice(at, a) + '<typed value>'; at = b; }
  return out + s.slice(at);
}

function maskCommand(command) {
  const vars = new Set();
  let s = maskFeeds(String(command), vars);
  const named = new Set([...s.matchAll(/(?:text|value)Env\\{0,16}["']?\s{0,20}:\s{0,20}\\{0,16}["']?(\w+)/g)].map((m) => m[1]));
  s = s.replace(new RegExp(String.raw`(^|[\s;&|(])(\w+)=` + SHELL_VALUE, 'g'), (m, pre, k, v) => (named.has(k) || isSecret(k) || (vars.has(k) && v !== '<typed' && !object(unquoted(v))) ? pre + k + '=<redacted>' : m));
  s = s.replace(new RegExp(String.raw`(--arg(?:json)?\s+\w+\s+)` + SHELL_VALUE, 'g'), (m, head) => head + '<typed value>');
  const parts = quotedParts(s);
  let out = '', at = 0, p = 0;
  // the name with or without quotes (JSON, jq), then a quoted value of any escape depth, or a bare one
  for (const m of s.matchAll(/(?<![\w$.-])(?:text|value|promptText)(?:\\{0,16}["'])?\s{0,20}:\s{0,20}(?:(\\{0,16})(["'])|(?=[^\s"'\\]))/g)) {
    if (m.index < at) continue;
    const start = m.index + m[0].length;
    while (p < parts.length && parts[p][1] <= m.index) p++;
    const limit = p < parts.length && parts[p][0] < m.index && parts[p][1] > start ? parts[p][1] - 1 : s.length;
    let end = start;
    if (m[2]) {
      const depth = m[1].length;
      for (let n = 0; end < limit; end++) {
        if (s[end] === '\\') { n++; continue; }
        if (s[end] === m[2] && n === depth) { end -= n; break; } // closed at the depth it was opened
        n = 0;
      }
    } else while (end < limit && !/[\s,}\]'"]/.test(s[end])) end++;
    out += s.slice(at, start) + '<typed value>'; at = end;
  }
  return out + s.slice(at);
}
module.exports = { isSecret, maskPairs, maskUrl, maskBody, maskCommand };
if (require.main === module) { // stdin: a hook's tool_input JSON
  const d = JSON.parse(require('fs').readFileSync(0, 'utf8'));
  d.command = maskCommand(d.command === undefined ? '' : d.command);
  process.stdout.write(JSON.stringify(d));
}
