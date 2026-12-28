'use strict';
// run-step.js <holder.json> <timeout ms> <file> [args...] — runs one install step for install.js.
//
// The step gets its own process group, so a timeout or an interrupt ends everything it started
// (npm and npx start further processes). Its pid goes into the lock's holder file: if the kit
// itself is killed, the lock stays held for as long as the step is still working.
// Exit code: the step's own; 124 when it timed out; 125 when it could not start.

const fs = require('fs');
const { spawn } = require('child_process');
const { startedAt, groupAlive } = require('./processes.js');

const [holderFile, timeoutMs, file, ...args] = process.argv.slice(2);
const KILL_AFTER = 5000;

function killGroup(signal) {
  try {
    process.kill(-child.pid, signal);
  } catch { /* the group has ended */ }
}

function recordChild() {
  const holder = JSON.parse(fs.readFileSync(holderFile, 'utf8'));
  const staged = `${holderFile}.${process.pid}.tmp`;
  fs.writeFileSync(staged, JSON.stringify({ ...holder, child: child.pid, childStarted: startedAt(child.pid) }));
  fs.renameSync(staged, holderFile);
}

let stopCode = null;
function stop(code) {
  if (stopCode !== null) return;
  stopCode = code;
  killGroup('SIGTERM');
  const deadline = Date.now() + KILL_AFTER;
  const timer = setInterval(() => {
    if (groupAlive(child.pid) && Date.now() < deadline) return;
    clearInterval(timer);
    killGroup('SIGKILL');
    process.exit(code);
  }, 50);
}

const child = spawn(file, args, { detached: true, stdio: ['ignore', 'inherit', 'inherit'] });
child.on('error', (err) => {
  process.stderr.write(`${err.message}\n`);
  process.exit(125);
});
if (child.pid) {
  try {
    recordChild();
  } catch (err) {
    process.stderr.write(`cannot record the install step in ${holderFile}: ${err.message}\n`);
    stop(125);
  }
  setTimeout(() => stop(124), Number(timeoutMs));
  for (const signal of ['SIGINT', 'SIGTERM', 'SIGHUP']) process.on(signal, () => stop(125));
  child.on('exit', (code, signal) => {
    if (stopCode === null) process.exit(signal ? 125 : code);
  });
}
