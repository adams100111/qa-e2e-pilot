'use strict';
// run-step.js <lock dir> <token> <timeout ms> <file> [args...] — runs one install step for install.js.
//
// The step gets its own process group, so a timeout or an interrupt ends everything it started
// (npm and npx start further processes). The leader of that group is this script again (--step). It
// writes itself into the lock before it starts the installer, and does not start it when the lock
// is no longer the kit's: if the kit itself is killed, the lock stays held for as long as the step
// works, and a step that had not begun never runs beside the next holder's.
// Exit code: the step's own; 124 when it timed out; 125 when it could not start.

const { spawn } = require('child_process');
const { groupAlive, recordStep } = require('./processes.js');

const KILL_AFTER = 5000;

function start(file, args, options) {
  const child = spawn(file, args, { stdio: ['ignore', 'inherit', 'inherit'], ...options });
  child.on('error', (err) => {
    process.stderr.write(`${err.message}\n`);
    process.exit(125);
  });
  return child;
}

function lead([lock, token, file, ...args]) {
  if (!recordStep(lock, token)) {
    process.stderr.write(`the install lock ${lock} no longer belongs to this run, so the step was not started\n`);
    process.exit(125);
  }
  start(file, args).on('exit', (code, signal) => process.exit(signal ? 125 : code));
}

function supervise([lock, token, timeoutMs, ...step]) {
  const child = start(process.execPath, [__filename, '--step', lock, token, ...step], { detached: true });
  const killGroup = (signal) => {
    try {
      process.kill(-child.pid, signal);
    } catch { /* the group has ended */ }
  };
  let stopping = false;
  const stop = (code) => {
    if (stopping || !child.pid) return;
    stopping = true;
    killGroup('SIGTERM');
    const deadline = Date.now() + KILL_AFTER;
    const timer = setInterval(() => {
      if (groupAlive(child.pid) && Date.now() < deadline) return;
      clearInterval(timer);
      killGroup('SIGKILL');
      process.exit(code);
    }, 50);
  };
  setTimeout(() => stop(124), Number(timeoutMs));
  for (const signal of ['SIGINT', 'SIGTERM', 'SIGHUP']) process.on(signal, () => stop(125));
  child.on('exit', (code, signal) => {
    if (stopping) return;
    if (signal) stop(125); // only the leader was killed; the installer may still run
    else process.exit(code);
  });
}

const argv = process.argv.slice(2);
if (argv[0] === '--step') lead(argv.slice(1));
else supervise(argv);
