// Private group leader for a single local quota query. The official CLI and
// its ordinary descendants inherit this group; the owning transport alone
// speaks IPC. Sending to group 0 uses the caller's *current* process group in
// the kernel and can never target a numeric group ID that has been recycled.
import { execFileSync, spawn } from 'node:child_process';

let ownsGroup = false;
try {
  ownsGroup = typeof process.send === 'function' && process.connected &&
    Number(execFileSync('/bin/ps', ['-p', String(process.pid), '-o', 'pgid='],
      { encoding: 'utf8', timeout: 1000 }).trim()) === process.pid;
} catch { /* fail closed */ }
if (!ownsGroup || !process.argv[2]?.startsWith('/')) process.exit(2);

let stopping = false;
function escalate() {
  // Announce our own escalation before the expected SIGKILL. A supervisor
  // that is killed by an outside process during the grace period cannot send
  // this marker. The fallback still kills the group if the parent is hung.
  const killGroup = () => process.kill(0, 'SIGKILL');
  if (!process.connected) { killGroup(); return; }
  setTimeout(killGroup, 100);
  try { process.send('escalating', killGroup); } catch { killGroup(); }
}

function stop() {
  if (stopping) return;
  stopping = true; // Ignore our own SIGTERM; stay alive to anchor the group.
  process.kill(0, 'SIGTERM');
  setTimeout(escalate, 500);
}
process.on('message', message => { if (message === 'stop') stop(); });
process.on('disconnect', stop);
process.on('SIGTERM', stop);
process.on('SIGINT', stop);
process.on('SIGHUP', stop);

function report(message) {
  if (!process.connected) { stop(); return; }
  process.send(message, error => { if (error) stop(); });
}

try {
  const cli = spawn(process.argv[2], process.argv.slice(3),
    { stdio: [0, 1, 2], shell: false, detached: false });
  cli.once('error', () => report('unavailable'));
  cli.once('exit', () => report('exited'));
} catch {
  report('unavailable');
}
