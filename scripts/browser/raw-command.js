'use strict';
/*
 * raw-command.js — does this shell command run agent-browser itself? Read by block-hook.sh.
 * stdin: the command. Exit 1 = yes, and it would act on a browser; 0 = no, or only asks for information.
 *
 * During a run every browser act must go through scripts/browser.sh, which records it. Only the command
 * position counts, so text that mentions the tool (a grep, a commit message) is left alone.
 */
const INFO = /^(--version|-V|--help|-h|help|skills)\b|^session\s+(list|info)\b/;
const RUNNER = String.raw`(?:timeout|npx|bunx|env|exec|command|nohup|time|sudo|nice|xargs|setsid|stdbuf|uvx|uv\s+run|pnpm\s+(?:exec|dlx)|npm\s+exec|yarn(?:\s+(?:exec|dlx))?|bun\s+x)`;
const WORDS = String.raw`(?:\s+(?:--?[\w-]+=\S*|--?[\w-]+(?:\s+(?:[A-Z]+|\d+[smh]?)(?=\s))?|--|\d+[smh]?|\w+=\S*))*`;
const START = String.raw`(?:^|[;&|(){}\n!` + '`' + String.raw`]|\$\(|\b(?:then|do|else|if|while|until)\s)\s*`;
const CALL = new RegExp(START + String.raw`(?:\w+=\S*\s+)*(?:` + RUNNER + WORDS + String.raw`\s+)*(?:[^\s;&|()=]*/)?agent-browser(?:@\S+)?(?=[\s;&|)]|$)([^;&|\n]*)`, 'g');
const NAME = /^(?:\S*\/)?agent-browser(?:@\S+)?$/;
function actsOnBrowser(command, depth) {
  if ((depth || 0) > 4) return true;
  const inner = [];
  let s = String(command).replace(/\\\n/g, ' ');
  // a heredoc is text, unless a shell reads it
  s = s.replace(/^(.*?)<<-?\s*(['"]?)(\w+)\2([^\n]*)\n([\s\S]*?)\n\s*\3(?=\n|$)/gm, (m, head, q, tag, tail, body) => {
    if (/(?:^|[;&|(\s])(?:\S*\/)?(?:ba|z|da|k)?sh(?:\s+-\S+)*\s*$/.test(head) || /\|\s*(?:ba|z|da|k)?sh\b/.test(tail)) inner.push(body);
    return head + ' ' + tail;
  });
  // so is a quoted string, unless a shell or eval runs it, or it is the command name itself
  s = s.replace(/'([^']*)'|"((?:[^"\\]|\\[\s\S])*)"/g, (m, a, b, at, whole) => {
    const text = a !== undefined ? a : b.replace(/\\(["\\$`])/g, '$1');
    if (NAME.test(text)) return text;
    const before = whole.slice(0, at);
    if (/(?:^|[;&|(\s])(?:\S*\/)?(?:ba|z|da|k)?sh(?:\s+-\w+)*\s+-\w*c\s*$|(?:^|[;&|(\s])eval\s+(?:--\s+)?$/.test(before) || (/(?:echo|printf)\s[^;&|]*$/.test(before) && /^[^;&]*\|\s*(?:ba|z|da|k)?sh\b/.test(whole.slice(at + m.length)))) inner.push(text);
    if (a === undefined) for (const c of text.matchAll(/\$\(([^()]*)\)|`([^`]*)`/g)) inner.push(c[1] || c[2]);
    return 'Q';
  });
  s = s.replace(/\\(?=[\w-])/g, '').replace(/(^|\s)#.*$/gm, '$1');
  if (/(?:^|[\s;&|(])\w+=(?:\S*\/)?agent-browser(?=[\s;&|)]|$)/.test(s)) return true; // A=agent-browser; $A click
  if (/(?:^|[;&|(\s])eval\s+[^;&|\n]*agent-browser/.test(s)) return true;
  for (const m of s.matchAll(CALL)) if (!INFO.test(m[1].trim())) return true;
  return inner.some((t) => actsOnBrowser(t, (depth || 0) + 1));
}
if (require.main === module) process.exitCode = actsOnBrowser(require('fs').readFileSync(0, 'utf8')) ? 1 : 0;
module.exports = { actsOnBrowser };
