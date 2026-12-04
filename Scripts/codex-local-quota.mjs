// Forward only normalized quota from the previously verified transport.
// The caller resolves and verifies the official CLI before invoking this.
import { readCodexQuota } from './quota.mjs';

// Swift sends SIGTERM to this wrapper on its outer timeout. Node must stay
// alive to release the separate App Server process group before it exits.
const controller = new AbortController();
const onTerm = () => stop(143);
const onInterrupt = () => stop(130);
function stop(code) {
  if (controller.signal.aborted) return;
  process.exitCode = code;
  controller.abort();
}
process.on('SIGTERM', onTerm);
process.on('SIGINT', onInterrupt);
try {
  const executable = process.argv[2];
  if (process.argv.length !== 3 || !executable.startsWith('/')) process.exit(2);
  const value = await readCodexQuota(executable, {signal: controller.signal});
  if (!controller.signal.aborted) process.stdout.write(JSON.stringify(value) + '\n');
} catch {
  if (!controller.signal.aborted) process.exitCode = 1;
} finally {
  process.off('SIGTERM', onTerm);
  process.off('SIGINT', onInterrupt);
}
