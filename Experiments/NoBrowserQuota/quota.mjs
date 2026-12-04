// Experimental quota projection, independent of the installed menu-bar app.
// No credentials, private caches or transcripts are read. Only documented
// numeric windows survive projection; a receipt timestamp is not a server age.
import { fork } from 'node:child_process';
import { fileURLToPath } from 'node:url';

const supervisor = fileURLToPath(new URL('./quota-supervisor.mjs', import.meta.url));

const object = value => value !== null && typeof value === 'object' && !Array.isArray(value);
const unavailable = () => ({ status: 'unavailable' });

function quotaWindow(used, resetsAt, now) {
  if (typeof used !== 'number' || !Number.isFinite(used) || used < 0 || used > 100 ||
      !Number.isSafeInteger(resetsAt) || resetsAt <= 0 || resetsAt >= 100000000000) return unavailable();
  if (resetsAt <= now) return { status: 'expired', resetsAt };
  return { status: 'available', usedPercent: used, remainingPercent: 100 - used, resetsAt };
}

function envelope(source, freshness, now, windows) {
  if (!Number.isSafeInteger(now) || now <= 0) throw new Error('invalid-clock');
  return { schemaVersion: 1, source, receivedAt: now, freshness,
    accountBinding: 'unverified', windows };
}

/** Filters official status-line stdin. It never follows transcript_path or cwd.
 * Repeated status-line renders can contain the same old quota; do not treat
 * receivedAt as last-fetched time or merge unbound accounts in production. */
export function normalizeClaude(input, now = Math.floor(Date.now() / 1000)) {
  const rate = object(input?.rate_limits) ? input.rate_limits : {};
  const read = key => object(rate[key])
    ? quotaWindow(rate[key].used_percentage, rate[key].resets_at, now) : unavailable();
  return envelope('claude-code-statusline', 'unverified', now,
    { session: read('five_hour'), weekly: read('seven_day') });
}

/** Prefer the codex bucket when the multi-bucket map exists. Window duration,
 * not primary/secondary position, identifies the week. Ambiguity fails closed. */
export function normalizeCodex(input, now = Math.floor(Date.now() / 1000)) {
  const hasMap = input?.rateLimitsByLimitId != null;
  const bucket = hasMap ? input.rateLimitsByLimitId?.codex : input?.rateLimits;
  // Older single-bucket replies may omit limitId. An explicit conflicting ID
  // is never compatible, even if the map key claims it is the Codex bucket.
  const accepted = object(bucket) && (bucket.limitId == null || bucket.limitId === 'codex');
  const candidates = accepted
    ? [bucket.primary, bucket.secondary].filter(w => object(w) && w.windowDurationMins === 10080) : [];
  const weekly = candidates.length === 1
    ? quotaWindow(candidates[0].usedPercent, candidates[0].resetsAt, now) : unavailable();
  const result = envelope('codex-app-server', 'query-response', now, { weekly });
  // Keep a finite decimal string from the same Codex bucket only. A null
  // balance means unknown; an explicit zero is a real value.
  const credits = accepted ? bucket.credits : null;
  if (object(credits) && typeof credits.hasCredits === 'boolean' && credits.unlimited === false &&
      typeof credits.balance === 'string' && /^\d{1,18}(?:\.\d{1,10})?(?![\s\S])/.test(credits.balance) &&
      (credits.hasCredits || /^0+(?:\.0+)?$/.test(credits.balance))) {
    result.codexCreditsBalance = credits.balance;
  }
  return result;
}

/** One bounded connection to an official CLI. No threads, turns, login/reset,
 * config mutation, listener, raw RPC log or upstream error text is exposed.
 * childArguments is test-only dependency injection for an offline fake server.
 * The owned process group is terminated on completion or caller cancellation.
 * Escaped processes are never signalled; inherited pipe waits are bounded. */
export function readCodexQuota(executable, { timeoutMs = 15000,
  childArguments = ['app-server', '--stdio'], signal } = {}) {
  if (!Number.isInteger(timeoutMs) || timeoutMs < 50 || timeoutMs > 30000) {
    return Promise.reject(new Error('invalid-timeout'));
  }
  if (signal?.aborted) return Promise.reject(new Error('cancelled'));
  return new Promise((resolve, reject) => {
    const child = fork(supervisor, [executable, ...childArguments], {
      stdio: ['pipe', 'pipe', 'pipe', 'ipc'], execArgv: [], detached: true,
    });
    let buffer = '', byteCount = 0, phase = 'initialize', settled = false;
    let outcome, failure, closeSeen = false, leaderExited = false, pipeDeadline, exitDrain;
    let stdoutClosed = false, stderrClosed = false, killedAfterStop = false;
    let escalationReported = false, reapCheckScheduled = false;
    const complete = () => {
      if (!closeSeen || !settled) return;
      clearTimeout(pipeDeadline);
      signal?.removeEventListener('abort', cancel);
      if (failure) reject(failure); else resolve(outcome);
    };
    const finish = (error, value) => {
      if (settled) return;
      settled = true;
      failure = error;
      outcome = value;
      clearTimeout(deadline);
      clearTimeout(exitDrain);
      child.stdin.end();
      // Disconnect is also a supervisor stop signal, including if this
      // wrapper itself is unexpectedly killed before an IPC send completes.
      if (child.connected) child.send('stop', error => {
        if (error && child.connected) child.disconnect();
      });
      // A descriptor copied outside the owned group must not keep Swift
      // blocked. Preserve the original error, or fail a would-be success.
      pipeDeadline = setTimeout(() => {
        failure ??= new Error('cleanup-incomplete');
        if (child.connected) child.disconnect();
        child.stdin.destroy();
        child.stdout.destroy();
        child.stderr.destroy();
        child.unref();
        closeSeen = true;
        complete();
      }, 1500);
      complete();
    };
    const cancel = () => finish(new Error('cancelled'));
    const deadline = setTimeout(() => finish(new Error('timeout')), timeoutMs);
    signal?.addEventListener('abort', cancel, {once: true});
    child.once('error', () => finish(new Error('process-unavailable')));
    child.stdin.on('error', () => {
      // IPC reports exec errors and normal early exits more precisely.
      if (!exitDrain && !settled && !leaderExited) {
        exitDrain = setTimeout(() => finish(new Error('transport-closed')), 100);
      }
    });
    child.stderr.on('data', () => {}); // Drain, never persist possibly sensitive diagnostics.
    child.on('message', message => {
      if (message === 'escalating' && settled) escalationReported = true;
      if (message === 'unavailable') finish(new Error('process-unavailable'));
      if (message === 'exited' && !settled) {
        // The final RPC bytes and the exit notification use distinct
        // channels. Give the pipe a bounded chance to deliver its tail.
        clearTimeout(exitDrain);
        exitDrain = setTimeout(() => finish(new Error('process-exited-before-result')), 100);
      }
    });
    const whenDrained = () => {
      // Track the streams directly rather than waiting for Node's aggregate
      // close event, which also accounts for the IPC channel.
      if (!leaderExited || !stdoutClosed || !stderrClosed || reapCheckScheduled) return;
      reapCheckScheduled = true;
      setTimeout(() => {
        // Require the private IPC marker as well as the signal and EOF. An
        // external SIGKILL of the supervisor alone is not an acknowledgement.
        if (settled && !failure && !(escalationReported && killedAfterStop)) {
          failure = new Error('cleanup-incomplete');
        }
        closeSeen = true;
        if (!settled) finish(new Error('process-exited-before-result'));
        else complete();
      }, 50);
    };
    child.once('exit', (code, closingSignal) => {
      leaderExited = true;
      killedAfterStop = code === null && closingSignal === 'SIGKILL' && settled;
      whenDrained();
    });
    for (const event of ['end', 'close']) {
      child.stdout.once(event, () => { stdoutClosed = true; whenDrained(); });
      child.stderr.once(event, () => { stderrClosed = true; whenDrained(); });
    }
    const send = value => child.stdin.write(JSON.stringify(value) + '\n');
    child.stdout.setEncoding('utf8');
    child.stdout.on('data', chunk => {
      if (settled) return;
      byteCount += Buffer.byteLength(chunk);
      if (byteCount > 1024 * 1024) return finish(new Error('response-too-large'));
      buffer += chunk;
      let newline;
      while (!settled && (newline = buffer.indexOf('\n')) >= 0) {
        const line = buffer.slice(0, newline);
        buffer = buffer.slice(newline + 1);
        if (!line.trim()) continue;
        let message;
        try { message = JSON.parse(line); } catch { return finish(new Error('invalid-rpc-json')); }
        if (!object(message)) return finish(new Error('invalid-rpc-message'));
        if (message.method && message.id != null) return finish(new Error('unsupported-server-request'));
        if (message.id == null) continue; // Notifications are neither data nor instructions.
        const expected = phase === 'initialize' ? 1 : 2;
        if (message.id !== expected) return finish(new Error('unexpected-response-id'));
        if (message.error) {
          const code = Number.isSafeInteger(message.error.code) ? message.error.code : 'unknown';
          return finish(new Error(`rpc-error-${code}`));
        }
        if (!object(message.result)) return finish(new Error('missing-result'));
        if (phase === 'initialize') {
          phase = 'quota';
          send({ method: 'initialized', params: {} });
          send({ id: 2, method: 'account/rateLimits/read' });
        } else {
          finish(null, normalizeCodex(message.result));
        }
      }
    });
    send({ id: 1, method: 'initialize', params: {
      clientInfo: { name: 'aiquotabar_quota_probe', title: 'AIQuotaBar Quota Probe', version: '0.1.0' },
    } });
  });
}
