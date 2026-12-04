// Exercise the production probe transport against controlled child processes,
// never the official CLI or user accounts. Static errors must not leak payloads.
import test from 'node:test';
import assert from 'node:assert/strict';
import {fileURLToPath} from 'node:url';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import {spawn, execFileSync} from 'node:child_process';
import {once} from 'node:events';
import {setTimeout as delay} from 'node:timers/promises';
import {readCodexQuota} from './quota.mjs';
const fake = fileURLToPath(new URL('./fake-server.mjs', import.meta.url));
// The transport deadline includes starting both the Node supervisor and fixture.
// Allow startup headroom when asserting a fixture outcome, but keep the
// deliberate hang deadline short and the separate cleanup bound unchanged.
const fixtureTimeoutMs = 2000;
const hangTimeoutMs = 500;
const run = mode => readCodexQuota(process.execPath, {
  timeoutMs: mode === 'hang' ? hangTimeoutMs : fixtureTimeoutMs,
  childArguments: [fake, mode],
});
test('pre-cancelled transport does not start the supervisor', async () => {
  const cancellation = new AbortController();
  cancellation.abort();
  await assert.rejects(readCodexQuota('/nonexistent-aiquotabar-probe',
    {signal: cancellation.signal}), {message: 'cancelled'});
});
test('only initialize, initialized and quota read, with notification projection', async () => {
  const r = await run('ok');
  assert.equal(r.windows.weekly.remainingPercent,97);
  assert.ok(!JSON.stringify(r).includes('SECRET'));
});
for (const [mode, error] of [['hang','timeout'],['malformed','invalid-rpc-json'],
  ['oversize','response-too-large'],['request','unsupported-server-request'],
  ['rpc-error','rpc-error--32000'],['exit','process-exited-before-result']]) {
  test(`bounded cleanup on ${mode}`, async () => {
    const started=Date.now();
    await assert.rejects(run(mode), {message:error});
    assert.ok(Date.now()-started<2500);
  });
}
test('missing process produces a static error',async()=>{
  await assert.rejects(readCodexQuota('/nonexistent-aiquotabar-probe'),{message:'process-unavailable'});
});
for(const mode of ['descendant-ok','descendant-exit']) {
  test(`parent close still cleans up same-group descendant: ${mode}`,async()=>{
    const dir=fs.mkdtempSync(path.join(os.tmpdir(),'aiquota-child-test-'));
    const marker=path.join(dir,'pid');
    let pid;
    try {
      const query=readCodexQuota(process.execPath,{timeoutMs:fixtureTimeoutMs,childArguments:[fake,mode,marker]});
      if(mode==='descendant-exit')await assert.rejects(query,{message:'process-exited-before-result'});
      else await query;
      pid=Number(fs.readFileSync(marker,'utf8'));
      assert.throws(()=>process.kill(pid,0),{code:'ESRCH'});
    } finally {
      if(!pid && fs.existsSync(marker))pid=Number(fs.readFileSync(marker,'utf8'));
      killFixture(pid, marker);
      fs.rmSync(dir,{recursive:true,force:true});
    }
  });
}

const wrapperScript = fileURLToPath(new URL('../../Scripts/codex-local-quota.mjs', import.meta.url));
const transportScript = fileURLToPath(new URL('./quota.mjs', import.meta.url));
const supervisorScript = fileURLToPath(new URL('./quota-supervisor.mjs', import.meta.url));
const shellQuote = value => "'" + value.replaceAll("'", "'\\''") + "'";

async function fixturePids(marker, describe = () => '') {
  for (let i = 0; i < 450; i++) {
    try { return JSON.parse(fs.readFileSync(marker, 'utf8')); } catch { await delay(10); }
  }
  throw new Error('synthetic fixture did not start ' + describe());
}

function killFixture(pid, marker) {
  if (!Number.isSafeInteger(pid) || pid < 2) return;
  try {
    const command = execFileSync('ps', ['-p', String(pid), '-o', 'command='], {encoding: 'utf8'});
    if (command.includes(marker)) process.kill(pid, 'SIGKILL');
  } catch { /* already gone */ }
}

for (const [signal, code, mode] of [
  ['SIGTERM',143,'outer-stop'], ['SIGINT',130,'outer-stop'], ['SIGTERM',143,'retained-pipe'],
  ['SIGKILL',null,'outer-stop'],
]) {
  test(`production wrapper closes output and cleans up on ${signal}: ${mode}`, {timeout: 9000}, async context => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'aiquota-outer-stop-'));
    const marker = path.join(dir, 'pids.json');
    const cli = path.join(dir, 'fake-cli');
    fs.writeFileSync(cli, '#!/bin/sh\nexec ' + [process.execPath, fake, mode, marker].map(shellQuote).join(' ') + '\n', {mode: 0o700});
    // Match the bundle's production layout: the two scripts are siblings.
    const entry = path.join(dir, 'codex-local-quota.mjs');
    fs.copyFileSync(wrapperScript, entry);
    fs.copyFileSync(transportScript, path.join(dir, 'quota.mjs'));
    fs.copyFileSync(supervisorScript, path.join(dir, 'quota-supervisor.mjs'));
    const wrapper = spawn(process.execPath, [entry, cli], {stdio: ['ignore', 'pipe', 'pipe']});
    const closed = once(wrapper, 'close', {signal: context.signal});
    closed.catch(() => {}); // The close wait can abort before the fixture marker arrives.
    let output = '', diagnostics = '';
    wrapper.stdout.on('data', data => { output += data.toString(); });
    wrapper.stderr.on('data', data => { diagnostics += data.toString(); });
    let pids;
    try {
      pids = await fixturePids(marker, () => `(exit=${wrapper.exitCode}, signal=${wrapper.signalCode}, stderr=${diagnostics.slice(0, 300)})`);
      wrapper.kill(signal);
      assert.deepEqual(await closed, [code, code === null ? signal : null]);
      assert.equal(output, '');
      if (code === null) {
        // A killed wrapper cannot run its signal handler. Its disconnected
        // supervisor must still clean up independently before the deadline.
        for (let i = 0; i < 150; i++) {
          if (Object.values(pids).every(pid => !isAlive(pid))) break;
          await delay(12);
        }
      }
      assert.throws(() => process.kill(pids.server, 0), {code: 'ESRCH'});
      if (mode === 'outer-stop') {
        assert.throws(() => process.kill(pids.descendant, 0), {code: 'ESRCH'});
      } else {
        assert.equal(process.kill(pids.descendant, 0), true);
      }
    } finally {
      if (wrapper.exitCode === null && wrapper.signalCode === null) wrapper.kill('SIGKILL');
      for (const pid of Object.values(pids ?? {})) killFixture(pid, marker);
      fs.rmSync(dir, {recursive: true, force: true});
    }
  });
}

function isAlive(pid) {
  try { return process.kill(pid, 0); } catch (error) {
    if (error.code !== 'ESRCH') throw error;
    return false;
  }
}

test('the transport rejects before an out-of-group pipe holder exits', {timeout: 5500}, async () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'aiquota-retained-pipe-'));
  const marker = path.join(dir, 'pids.json');
  const start = Date.now();
  let pids;
  try {
    const query = readCodexQuota(process.execPath, {timeoutMs: 400, childArguments: [fake, 'retained-pipe', marker]});
    const rejection = assert.rejects(query, {message: 'timeout'});
    pids = await fixturePids(marker);
    await rejection;
    assert.ok(Date.now() - start < 3000, 'retained pipe kept transport open');
    assert.throws(() => process.kill(pids.server, 0), {code: 'ESRCH'});
    // A deliberately escaped process is not the production group’s to signal.
    assert.equal(process.kill(pids.descendant, 0), true);
  } finally {
    for (const pid of Object.values(pids ?? {})) killFixture(pid, marker);
    fs.rmSync(dir, {recursive: true, force: true});
  }
});
