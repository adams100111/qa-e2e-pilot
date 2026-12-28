'use strict';
/*
 * raw-command.js — does this shell command run agent-browser itself? Read by block-hook.sh.
 * stdin: the command. Exit 1 = yes, and it would act on a browser; 0 = no, or only asks for information.
 *
 * During a run every browser act must go through scripts/browser.sh, which records it. Only the command
 * position counts, so text that mentions the tool (a grep, a commit message) is left alone.
 */
const RUNNER = new Set(['timeout', 'npx', 'bunx', 'env', 'exec', 'command', 'builtin', 'nohup', 'time', 'sudo', 'nice', 'xargs', 'setsid', 'stdbuf', 'uvx', 'uv', 'pnpm', 'npm', 'yarn', 'bun', 'eval']);
const KEYWORD = new Set(['then', 'do', 'else', 'elif', 'if', 'while', 'until', '!']);
const SHELL = /^(?:\S*\/)?(?:ba|z|da|k)?sh$/;
const NAME = /^(?:\S*\/)?agent-browser(?:@\S+)?$/;
const ASSIGN = /^(\w+)=(.*)$/;

// Is this one simple command, given as words, an agent-browser act?
function acts(words) {
  let i = 0, piped = false;
  while (i < words.length) {
    const w = words[i];
    if (KEYWORD.has(w) || ASSIGN.test(w)) { i++; continue; }
    if (NAME.test(w)) {
      const rest = words.slice(i + 1);
      if (!rest.length) return piped;                                   // prints its help, or is a case label
      if (/^(--version|-V|--help|-h|help|skills)$/.test(rest[0]) || rest.includes('--help')) return false;
      const plain = rest.filter((x, n) => !/^--(session|json)$/.test(x) && rest[n - 1] !== '--session');
      return !(plain[0] === 'session' && /^(list|info)$/.test(plain[1] || ''));
    }
    if (!RUNNER.has(w.replace(/^.*\//, ''))) return false;
    if (w === 'command' && /^-[vV]$/.test(words[i + 1] || '')) return false; // asks where it is
    if (w === 'xargs') piped = true;
    // past the runner's own options, their values, durations and sub-commands
    for (i++; i < words.length && !NAME.test(words[i]) && !RUNNER.has(words[i]); i++) {
      if (/^-/.test(words[i]) || ASSIGN.test(words[i]) || /^(\d+[smhd]?|[A-Z]+|run|exec|dlx|x)$/.test(words[i])) continue;
      if (/^-/.test(words[i - 1]) && (NAME.test(words[i + 1] || ''))) continue; // the value of an option
      break;
    }
  }
  return false;
}

function actsOnBrowser(command, depth) {
  if ((depth || 0) > 4) return true;
  const inner = [];
  let s = String(command).replace(/\\\n/g, ' ');
  // a heredoc is text, unless a shell reads it
  const lines = s.split('\n'), kept = [];
  for (let i = 0; i < lines.length; i++) {
    const m = /<<-?\s*(['"]?)(\w+)\1/.exec(lines[i]);
    kept.push(m ? lines[i].slice(0, m.index) + ' ' + lines[i].slice(m.index + m[0].length) : lines[i]);
    if (!m) continue;
    const body = [];
    for (i++; i < lines.length && lines[i].trim() !== m[2]; i++) body.push(lines[i]);
    if (kept[kept.length - 1].split(/[;&|(]/).some((c) => SHELL.test(c.trim().split(/\s+/)[0]))) inner.push(body.join('\n'));
  }
  s = kept.join('\n');
  // so is a quoted string, unless a shell or eval runs it, or it is the command name itself
  s = s.replace(/'([^']*)'|"((?:[^"\\]|\\[\s\S])*)"/g, (m, a, b, at, whole) => {
    const text = a !== undefined ? a : b.replace(/\\(["\\$`])/g, '$1');
    if (NAME.test(text)) return text;
    if (!text.includes('agent-browser')) return a === undefined && /^\$\{?\w+\}?$/.test(text) ? text : 'Q';
    const before = whole.slice(0, at).split(/[;&|(\n]/).pop().trim().split(/\s+/);
    const next = /^\s*\|\s*(\S+)/.exec(whole.slice(at + m.length));
    if ((/^-\w*c$/.test(before[before.length - 1]) && before.some((w) => SHELL.test(w))) || before[0] === 'eval' || (next && SHELL.test(next[1]))) inner.push(text);
    if (a === undefined) for (const c of text.matchAll(/\$\(([^()]*)\)|`([^`]*)`/g)) inner.push(c[1] || c[2]);
    return 'Q';
  });
  s = s.replace(/\\(?=[\w-])/g, '').replace(/(^|\s)#.*$/gm, '$1');
  const parts = s.replace(/\$\{(\w+)\}/g, '$$$1').split(/[;&|(){}\n`]|\$\(/).map((p) => p.trim().split(/\s+/).filter(Boolean));
  // A=agent-browser; $A click
  const vars = new Set();
  for (const p of parts) for (const w of p) { const m = ASSIGN.exec(w); if (m && NAME.test(m[2])) vars.add('$' + m[1]); }
  if (vars.size) for (const p of parts) for (let i = 0; i < p.length; i++) if (vars.has(p[i])) p[i] = 'agent-browser';
  return parts.some(acts) || inner.some((t) => actsOnBrowser(t, (depth || 0) + 1));
}
if (require.main === module) process.exitCode = actsOnBrowser(require('fs').readFileSync(0, 'utf8')) ? 1 : 0;
module.exports = { actsOnBrowser };
