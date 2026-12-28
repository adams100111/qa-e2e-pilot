'use strict';
// processes.js — is a process recorded earlier still the same one?

const fs = require('fs');
const { spawnSync } = require('child_process');

function signalReaches(target) {
  try {
    process.kill(target, 0);
    return true;
  } catch (err) {
    return err.code === 'EPERM'; // alive, owned by another user
  }
}

// Text that identifies when a process started, or null when it cannot be read.
function startedAt(pid) {
  if (process.platform === 'linux') {
    try {
      const stat = fs.readFileSync(`/proc/${pid}/stat`, 'utf8');
      // The second field is the command in parentheses and may contain spaces; start time is field 22.
      return stat.slice(stat.lastIndexOf(')') + 2).split(' ')[19];
    } catch {
      return null;
    }
  }
  const res = spawnSync('ps', ['-o', 'lstart=', '-p', String(pid)], { encoding: 'utf8', timeout: 5000 });
  return (res.stdout || '').trim() || null;
}

// Pids are reused. A different start time means another process; an unreadable one proves nothing.
function isSameProcess(pid, started) {
  if (!Number.isInteger(pid) || pid <= 0 || !signalReaches(pid)) return false;
  const now = startedAt(pid);
  return !started || !now || started === now;
}

function groupAlive(pgid) {
  return Number.isInteger(pgid) && pgid > 1 && signalReaches(-pgid);
}

// A process group whose leader was `pid`. While members live, the system does not reuse the id;
// a leader with another start time therefore means the whole group is gone.
function isSameGroup(pid, started) {
  if (!groupAlive(pid)) return false;
  const now = startedAt(pid);
  return !started || !now || started === now;
}

module.exports = { startedAt, isSameProcess, isSameGroup, groupAlive };
