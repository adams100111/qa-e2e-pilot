'use strict';
/*
 * raw-command.js — does this shell command run agent-browser itself? Read by block-hook.sh.
 * stdin: the command. Exit 1 = yes, and it would act on a browser; 0 = no, or only asks for information.
 *
 * During a run every browser act must go through scripts/browser.sh, which records it. Only the command
 * position counts, so text that mentions the tool (a grep, a commit message) is left alone.
 */
const INFO = /^(--version|-V|--help|-h|help|skills)\b|^session\s+(list|info)\b/;
const WRAP = String.raw`(?:(?:timeout|npx|bunx|env|exec|command|nohup|time|sudo|nice|xargs)(?:\s+(?:-\S+|\d+[smh]?|\w+=\S*))*\s+)*`;
const CALL = new RegExp(String.raw`(?:^|[;&|(){}\n` + '`' + String.raw`]|\$\(|\b(?:then|do|else)\s)\s*(?:\w+=\S*\s+)*` + WRAP + String.raw`(?:[^\s;&|()]*/)?agent-browser(?:@\S+)?(?=\s|$)([^;&|\n]*)`, 'g');
function actsOnBrowser(command) {
  const plain = String(command).replace(/<<-?\s*(['"]?)(\w+)\1[\s\S]*?\n\s*\2(?=\n|$)/g, ' ').replace(/\\\n/g, ' ').replace(/'[^']*'|"(?:[^"\\]|\\[\s\S])*"/g, 'Q');
  for (const m of plain.matchAll(CALL)) if (!INFO.test(m[1].trim())) return true;
  return false;
}
if (require.main === module) process.exitCode = actsOnBrowser(require('fs').readFileSync(0, 'utf8')) ? 1 : 0;
module.exports = { actsOnBrowser };
