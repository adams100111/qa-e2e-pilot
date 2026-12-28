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
      if (q === "'") { const e = s.indexOf("'", i); i = e < 0 ? s.length : e + 1; } else { while (i < s.length && s[i] !== '"') i += s[i] === '\\' ? 2 : 1; i++; }
      while (s[i] === '\\' && i + 1 < s.length) i += 2;
      if (s[i] !== "'" && s[i] !== '"') break;
    }
    parts.push([start, Math.min(i, s.length)]);
  }
  return parts;
}

function maskCommand(command) {
  let s = String(command);
  const named = new Set([...s.matchAll(/(?:text|value)Env\\{0,16}["']?\s{0,20}:\s{0,20}\\{0,16}["']?(\w+)/g)].map((m) => m[1]));
  s = s.replace(new RegExp(String.raw`(^|[\s;&|(])(\w+)=` + SHELL_VALUE, 'g'), (m, pre, k) => (named.has(k) || isSecret(k) ? pre + k + '=<redacted>' : m));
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
