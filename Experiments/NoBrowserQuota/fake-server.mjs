// Offline RPC adversary used only by transport.test.mjs. No network or files.
import readline from 'node:readline';
import {spawn} from 'node:child_process';
import fs from 'node:fs';
const mode = process.argv[2];
if (mode === 'outer-stop' || mode === 'retained-pipe') {
  // This marker contains only PIDs of synthetic children owned by this test.
  // Deliberately detach only the retained-pipe fixture to simulate an inherited
  // descriptor held outside the owned group; it is always test-cleaned.
  const descendant = spawn(process.execPath, ['-e',
    'process.on("SIGTERM",()=>{}); setTimeout(()=>process.exit(0),7000);',
    process.argv[3]], { stdio: ['ignore', 'inherit', 'inherit'], detached: mode === 'retained-pipe' });
  process.on('SIGTERM', () => {});
  // The direct server is already signal-resistant. Deposit process
  // ownership as soon as the descendant has been spawned.
  fs.writeFileSync(process.argv[3], JSON.stringify({ server: process.pid, descendant: descendant.pid }));
  // Do not consume stdin or respond to the request. Bound even the broken test.
  setTimeout(() => process.exit(0), 7000);
} else {
if (mode === 'descendant-ok' || mode === 'descendant-exit') {
  const descendant=spawn(process.execPath,['-e','process.on("SIGTERM",()=>{}); process.stdout.write("ready"); setTimeout(()=>process.exit(0),5000);',process.argv[3]],{stdio:['ignore','pipe','ignore']});
  await new Promise(resolve=>descendant.stdout.once('data',resolve));
  fs.writeFileSync(process.argv[3],String(descendant.pid));
  if(mode==='descendant-exit')process.exit(0);
}
const output = value => process.stdout.write(JSON.stringify(value) + '\n');
const rl = readline.createInterface({ input: process.stdin });
let phase = 0;
rl.on('line', line => {
  const msg = JSON.parse(line);
  if (mode === 'hang') return;
  if (mode === 'malformed') return process.stdout.write('SECRET not json\n');
  if (mode === 'oversize') return process.stdout.write('x'.repeat(1024*1024+1));
  if (mode === 'request') return output({id:90,method:'account/chatgptAuthTokens/refresh',params:{secret:'SECRET'}});
  if (mode === 'rpc-error') return output({id:1,error:{code:-32000,message:'SECRET'}});
  if (mode === 'exit') return process.exit(0);
  if (phase === 0 && msg.id === 1 && msg.method === 'initialize') {
    phase = 1;
    output({ id: 1, result: { userAgent: 'test' } });
  } else if (phase === 1 && msg.method === 'initialized') {
    phase = 2;
  } else if (phase === 2 && msg.id === 2 && msg.method === 'account/rateLimits/read') {
    output({method:'ignored/notification',params:{secret:'SECRET'}});
    output({id:2,result:{accountId:'SECRET',rateLimits:{primary:{usedPercent:3,windowDurationMins:10080,resetsAt:Math.floor(Date.now()/1000)+1000}}}});
  } else process.exit(2);
});
}
