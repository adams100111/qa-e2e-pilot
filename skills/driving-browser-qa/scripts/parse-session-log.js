'use strict';
/*
 * parse-session-log.js — read a Playwright MCP `--save-session` session.md and
 * emit the ordered calls as classified JSON `[{class, mutating, code}]`.
 * Dependency-free. VERIFIED against the REAL saved file (@playwright/mcp@0.0.79;
 * 0.0.88 still writes the same sections, read from its source):
 * each executed step is a section "### Tool call: <name>" whose "- Result"
 * fenced-json block carries the generated Playwright code in a `code` field
 * (e.g. {"code":"await page.locator('#add').click();", ...}) — NOT MCP tool
 * names, and NOT the "Ran Playwright code" ```js shape (that is the INTERACTIVE
 * response, not the saved file). We extract each Result's `code`, classify by
 * code pattern, and flag `mutating` ONLY when the code writes app state, so
 * read-only observation evaluate is never a workaround.
 *
 * The `classify(code)` here is the SINGLE source of truth also used by
 * check-action-trace.js for act-phase evaluate payloads (Check 2) — keep them
 * one function via the shared export.
 */
const fs = require('fs');
const path = require('path');

// Does this snippet WRITE app/DOM/storage state? (read-only reads are ignored.)
//
// ASSIGN is the assignment-operator tail shared by every "X = ..." alternative:
// plain `=` AND the compound forms (`+=`, `||=`, `??=`, `**=`, `<<=`, ...), but
// NEVER a comparison. Before 0.8.1 each alternative ended in a bare `\s*=`,
// which also matched `==`/`===` — so a READ like
// `typeof window.__qaObserve === 'function'` or `el.value === ''` was judged a
// write, and the block-hook denied read-only probes (and the engine's own
// observe round). `=(?!=)` rejects the comparison; `<=`/`>=`/`!=` never matched
// (their first char is not in the operator set). Compound assignments were a
// genuine gap (`el.value += 'x'` slipped through) and are now caught.
const ASSIGN = String.raw`\s*(?:\*\*|<<|>>>?|&&|\|\||\?\?|[-+*/%&|^])?=(?!=)`;
const MUTATION_RE = new RegExp([
  String.raw`\.setItem\(`, String.raw`\.removeItem\(`, String.raw`localStorage\.clear\(`,
  String.raw`sessionStorage\.(set|remove|clear)`,
  String.raw`\.value` + ASSIGN, String.raw`\.checked` + ASSIGN, String.raw`\.innerHTML` + ASSIGN,
  String.raw`\.innerText` + ASSIGN, String.raw`\.textContent` + ASSIGN,
  String.raw`\.setAttribute\(`, String.raw`\.dispatchEvent\(`, String.raw`\.click\(\)`,
  String.raw`\.submit\(\)`, String.raw`\.requestSubmit\(`, String.raw`\.remove\(\)`,
  String.raw`\[['"` + '`' + String.raw`](value|checked|innerHTML|innerText|textContent)['"` + '`' + String.raw`]\]` + ASSIGN,
  String.raw`document\.\w+` + ASSIGN, String.raw`window\.\w+` + ASSIGN,
  // 0.9.0: the key may itself be quoted ({"method":"POST"} — strict JSON, or
  // a quoted JS key); before, only a bare `method:` key was recognised, so a
  // JSON-quoted write request slipped past the classifier entirely.
  String.raw`['"` + '`' + String.raw`]?method['"` + '`' + String.raw`]?\s*:\s*['"` + '`' + String.raw`]\s*(POST|PUT|PATCH|DELETE)`,
  String.raw`\.open\(\s*['"` + '`' + String.raw`]\s*(POST|PUT|PATCH|DELETE)`,
  String.raw`\.(post|put|patch|delete)\s*\(`, String.raw`sendBeacon\(`, String.raw`\.dispatch\(`,
  String.raw`setState\(`
].join('|'), 'i');

// --- the engine's OWN read-only payloads: a content-addressed allowance ------
// observe.js (this directory) is the sanctioned read-only observe payload
// (ADR-0006); crawl-safety.js and form-inventory.js are the census crawl's
// read-only payloads (ADR-0030); ux-detectors.js and
// overlay-stack.js read the DOM and register window.__qaUxDetect / window.__overlayStack. None changes the app's persisted/server state
// or the DOM the user acts on, but observe.js and crawl-safety.js DO write
// engine-owned globals that are syntactically a global write:
// `window.__qaObserveInstalled = true`, `window.__qaObserve = ...`, a
// PASS-THROUGH wrapper `window.fetch = function (...) { return of.apply(...) }`
// (observe.js), and `window.__qaRouteMatch = ...` (crawl-safety.js). A regex
// cannot tell a pass-through fetch wrapper from a response-FORGING one
// (`window.fetch = () => Promise.resolve(new Response(...))` — which must stay
// a mutation), so no precise, spoof-proof regex carve-out exists for them.
//
// Instead the allowance is CONTENT-ADDRESSED: each shipped source is read from
// disk (never a hard-coded name, marker, or hash that could drift or be
// spoofed), and every occurrence of it inside a payload — compared with all
// whitespace removed, so the harness wrapper `() => { ... }` or re-indentation
// does not matter — is EXCISED before the regex runs on what remains. So:
//   - a verbatim payload (bare, wrapped, re-indented) -> not mutating;
//   - a copy with ANY non-whitespace edit (e.g. a tampered fetch wrapper)
//     does not match -> classified in full -> `window.fetch =` -> mutating;
//   - a shipped payload PLUS extra code -> the extra code is still classified;
//   - a payload that merely names observe / __qaObserve -> no allowance.
// Whitespace-insensitivity cannot smuggle behaviour in: removing or adding
// whitespace between a source's own tokens can only break it or change
// literal spacing, never introduce a new operation. An excised span becomes
// EXCISED (a NUL, never whitespace and never in a source), so two fragments
// of a shipped source split around another one cannot rejoin into a match.
// A source that cannot be read gets NO allowance (fail-closed to the plain
// classifier — the hook's own fail-open contract is unaffected).
const EXCISED = '\u0000';
const SHIPPED_PAYLOADS = [
  path.join(__dirname, 'observe.js'),
  path.join(__dirname, '..', '..', 'taking-surface-census', 'scripts', 'crawl-safety.js'),
  path.join(__dirname, '..', '..', 'taking-surface-census', 'scripts', 'form-inventory.js'),
  path.join(__dirname, '..', '..', 'detecting-visual-ux', 'scripts', 'ux-detectors.js'),
  path.join(__dirname, '..', '..', 'detecting-interaction-ux', 'scripts', 'overlay-stack.js')
];
const SHIPPED_NORMS = SHIPPED_PAYLOADS.map(function (p) {
  try {
    const n = fs.readFileSync(p, 'utf8').replace(/\s+/g, '');
    return n.length > 200 ? n : null; // never allow-list a truncated/empty file
  } catch (e) { return null; }
}).filter(Boolean);

// Remove every whitespace-insensitive occurrence of `norm` from `s`.
function exciseNorm(s, norm) {
  for (;;) {
    if (s.length < norm.length) return s;
    const chars = []; const map = [];
    for (let i = 0; i < s.length; i++) {
      if (!/\s/.test(s[i])) { chars.push(s[i]); map.push(i); }
    }
    const at = chars.join('').indexOf(norm);
    if (at < 0) return s;
    const start = map[at], end = map[at + norm.length - 1] + 1;
    s = s.slice(0, start) + EXCISED + s.slice(end);
  }
}

// --- the census options: one sanctioned shape ------------------------------
// taking-surface-census sets `window.__qaCrawlOptions = {...}` before injecting
// crawl-safety.js. The ONLY form excised is that global assigned a strict JSON
// object literal: JSON.parse must accept the exact span, so the value is data
// and cannot call, read or write anything. Anything else in the payload is
// still classified; a JS (non-JSON) object, a compound assignment, a call in
// the value, anything chained after the literal (`{...}.constructor`) or a
// write elsewhere is not excised and stays a mutation.
const CRAWL_OPTIONS_RE = /(?<![\w$.])window\.__qaCrawlOptions\s*=(?!=)\s*(?=\{)/g;

// End index (exclusive) of the balanced {...} starting at s[i], or -1.
// Tracks double-quoted strings only: JSON has no other string form.
function objectEnd(s, i) {
  let depth = 0, inStr = false;
  for (let j = i; j < s.length; j++) {
    const ch = s[j];
    if (inStr) {
      if (ch === '\\') j++;
      else if (ch === '"') inStr = false;
    } else if (ch === '"') inStr = true;
    else if (ch === '{' || ch === '[') depth++;
    else if (ch === '}' || ch === ']') { depth--; if (depth === 0) return j + 1; }
  }
  return -1;
}

function exciseCrawlOptions(s) {
  let out = '', last = 0, m;
  CRAWL_OPTIONS_RE.lastIndex = 0;
  while ((m = CRAWL_OPTIONS_RE.exec(s)) !== null) {
    const valueAt = m.index + m[0].length;
    const end = objectEnd(s, valueAt);
    if (end < 0) continue;
    if (!/^\s*(?:[;})]|$)/.test(s.slice(end))) continue; // the statement ends at the literal
    try { JSON.parse(s.slice(valueAt, end)); } catch (e) { continue; }
    out += s.slice(last, m.index) + EXCISED;
    last = end;
    CRAWL_OPTIONS_RE.lastIndex = end;
  }
  return out + s.slice(last);
}

function exciseShipped(s) {
  for (const norm of SHIPPED_NORMS) s = exciseNorm(s, norm);
  return exciseCrawlOptions(s);
}

// True iff a raw JS snippet writes state. Used BOTH for full session.md code
// AND for a bare action-trace evaluate `payload` (which has no `page.evaluate(`
// wrapper) — so a payload is judged by what it does, not by its wrapper.
function mutates(src) { return MUTATION_RE.test(exciseShipped(String(src || ''))); }

// Decode the body of a single- or double-quoted JS string literal.
function decodeJsString(body) {
  return body.replace(/\\(u\{[0-9a-fA-F]+\}|u[0-9a-fA-F]{4}|x[0-9a-fA-F]{2}|[\s\S])/g, function (m, e) {
    switch (e[0]) {
      case 'n': return e.length === 1 ? '\n' : e;
      case 'r': return e.length === 1 ? '\r' : e;
      case 't': return e.length === 1 ? '\t' : e;
      case 'b': return '\b';
      case 'f': return '\f';
      case 'v': return '\v';
      case '0': return '\0';
      case 'u':
        if (e.length === 1) return e;
        return String.fromCodePoint(parseInt(e[1] === '{' ? e.slice(2, -1) : e.slice(1), 16));
      case 'x': return e.length === 1 ? e : String.fromCharCode(parseInt(e.slice(1), 16));
      default: return e; // \' \" \\ and any identity escape
    }
  });
}

// @playwright/mcp records a browser_evaluate as generated Playwright code with
// the payload QUOTED: `await page.evaluate('() => {\n ... it\'s ...}')`. Inline
// the decoded payload so it is classified exactly as the bare payload would be
// (the escaping would otherwise hide e.g. `method:\'POST\'` from the regex and
// stop the observe allowance from recognising its source).
function unquoteEvaluateArgs(code) {
  return code.replace(/\.(evaluate|evaluateHandle)\(\s*(?:'((?:[^'\\]|\\[\s\S])*)'|"((?:[^"\\]|\\[\s\S])*)")/g,
    function (m, fn, sq, dq) { return '.' + fn + '(' + decodeJsString(sq !== undefined ? sq : dq); });
}

// The text typed into a password-like field is not evidence and must not be copied out of the log.
const SECRET_FIELD = /pass(word|wd|code|phrase)|\bpwd\b|secret|token|\botp\b|\bpin\b|\bcv[vc]\b|credential|api[\s_-]?key|private[\s_-]?key|access[\s_-]?key|security code|one[\s-]time/i;
function maskTyped(code) {
  return String(code).replace(/\.(fill|type|pressSequentially)\(\s*(?:'(?:[^'\\]|\\[\s\S])*'|"(?:[^"\\]|\\[\s\S])*"|`(?:[^`\\]|\\[\s\S])*`)/g, function (m, fn, at, all) {
    return SECRET_FIELD.test(all.slice(all.lastIndexOf('await ', at) + 1, at)) ? '.' + fn + "('<redacted>'" : m;
  });
}

// Classify one Playwright code snippet into a behavior class + mutating flag.
function classify(code) {
  const c = String(code || '');
  const isEval  = /\.(evaluate|evaluateHandle|\$eval|\$\$eval)\s*\(/.test(c);
  const isRoute = /\.route(FromHAR)?\s*\(/.test(c);
  const isHuman = /\.(click|dblclick|fill|type|press|selectOption|hover|check|uncheck|setInputFiles|dragTo|tap)\s*\(/.test(c);
  let cls = 'other';
  if (isRoute) cls = 'route';
  else if (isEval) cls = 'evaluate';
  else if (isHuman) cls = 'human-path';
  // human-path acts are inherently state-driving (that's the point) and are the
  // SANCTIONED path — mutating:true but class human-path => never a workaround.
  // evaluate/route are workarounds ONLY when they mutate; route is treated as
  // mutating (backend interception manufactures state) unless it is a passive
  // read. `other` (navigation, waits) is not mutating.
  let mutating;
  if (cls === 'human-path') mutating = true;
  else if (cls === 'route') mutating = true;
  else if (cls === 'evaluate') mutating = mutates(unquoteEvaluateArgs(c));
  else mutating = false;
  return { class: cls, mutating: mutating, code: c.slice(0, 200) };
}

// --- the agent-browser step log ---------------------------------------------
// scripts/browser.sh session-log writes {"format":"agent-browser-steps","steps":[...]}: the ordered log
// the agent-browser daemon keeps of every command it ran, with `ours` on the steps browser.sh caused
// (matched by the daemon's own step number). A step that is not ours was made around the recorded
// command; unless it only read the page it is reported as a mutating call no recorded step discloses.
const AB_HUMAN = /^(click|dblclick|fill|type|press|select|hover|check|uncheck|drag|drop|upload|tap)\b/;
const AB_READ = /^(snapshot|screenshot|url|title|getattribute|gettext|inputvalue|innertext|innerhtml|console|errors|tab_list|count|boundingbox|isvisible|isenabled|ischecked|wait\w*)\b/;
function parseSteps(doc) {
  return (Array.isArray(doc.steps) ? doc.steps : []).map(function (s) {
    if (s.gap) return { class: 'evaluate', mutating: true, code: 'unrecorded: the step log has a gap (the browser session was lost here)' };
    const cmd = String(s.command || '');
    if (!s.ours) {
      if (AB_READ.test(cmd)) return { class: 'other', mutating: false, code: cmd.slice(0, 200) };
      return { class: 'evaluate', mutating: true, code: ('unrecorded: ' + cmd).slice(0, 200) };
    }
    if (typeof s.payload === 'string') return { class: 'evaluate', mutating: mutates(s.payload), code: ('await page.evaluate(' + s.payload + ')').slice(0, 200) };
    if (AB_HUMAN.test(cmd) && s.ok !== false) return { class: 'human-path', mutating: true, code: cmd.slice(0, 200) };
    return { class: 'other', mutating: false, code: cmd.slice(0, 200) };
  });
}

function parse(md) {
  const text = String(md || '');
  if (/^\s*\{/.test(text)) {
    let doc = null;
    try { doc = JSON.parse(text); } catch (e) { /* not a step log */ }
    if (doc && doc.format === 'agent-browser-steps') return parseSteps(doc);
  }
  const calls = [];
  const FENCE = String.fromCharCode(96,96,96); // three backticks (kept out of source literally)
  // REAL @playwright/mcp --save-session format: one "### Tool call: <name>"
  // section per call; the executed Playwright code is the `code` field inside
  // that call's "- Result" fenced-json block (NOT a "Ran Playwright code" js
  // block — that is the interactive response format, not the saved file).
  const sections = text.split(/^###\s+Tool call:/m).slice(1);
  const reJson = new RegExp(FENCE + 'json\\s*([\\s\\S]*?)' + FENCE);
  for (let k = 0; k < sections.length; k++) {
    const sec = sections[k];
    const rIdx = sec.indexOf('- Result');
    if (rIdx < 0) continue;
    const m = sec.slice(rIdx).match(reJson);
    if (!m) continue;
    let code = '';
    try { const obj = JSON.parse(m[1]); code = typeof obj.code === 'string' ? obj.code : ''; }
    catch (e) { continue; }
    if (code.trim()) calls.push(classify(maskTyped(code)));
  }
  return calls;
}
if (require.main === module) {
  const p = process.argv[2];
  if (!p) { process.stderr.write('usage: parse-session-log.js <session.md>\n'); process.exit(2); }
  process.stdout.write(JSON.stringify(parse(fs.readFileSync(p, 'utf8'))) + '\n');
}
module.exports = { parse: parse, classify: classify, mutates: mutates };
