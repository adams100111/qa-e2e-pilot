'use strict';
// processes.js — is a process recorded earlier still the same one, and who holds the install lock?

const fs = require('fs');
const path = require('path');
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

// The install lock is a directory with one file, named after its holder: holder-<token>.json, or
// holder-<token>.<pid>~<start time>.json once that holder has started an install step. A step
// begins by renaming that file and a lock is taken away by deleting it, each under the exact name
// it was read with. So only one of two such changes can succeed, and none can hit a later holder.
const HOLDER = /^holder-([\w-]+)(?:\.(\d+)~(.*))?\.json$/;

// The holder's data with token, file, child and childStarted; null when there is none to read.
function holderOf(lock) {
  try {
    for (const name of fs.readdirSync(lock)) {
      const match = HOLDER.exec(name);
      if (!match) continue;
      const file = path.join(lock, name);
      return {
        ...JSON.parse(fs.readFileSync(file, 'utf8')), file, token: match[1],
        child: Number(match[2]) || null, childStarted: decodeURIComponent(match[3] || ''),
      };
    }
  } catch { /* it is changing hands */ }
  return null;
}

// Makes this process the step of the lock held with `token`. False when somebody else holds it.
function recordStep(lock, token) {
  const holder = holderOf(lock);
  if (!holder || holder.token !== token) return false;
  const started = encodeURIComponent(startedAt(process.pid) || '');
  try {
    fs.renameSync(holder.file, path.join(lock, `holder-${token}.${process.pid}~${started}.json`));
    return true;
  } catch (err) {
    if (err.code === 'ENOENT') return false;
    throw err;
  }
}

module.exports = { startedAt, isSameProcess, isSameGroup, groupAlive, holderOf, recordStep };
