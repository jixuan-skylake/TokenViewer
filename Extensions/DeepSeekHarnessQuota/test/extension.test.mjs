// Mock-host tests for the TokenViewer DSH wallet extension. No real DSH host,
// account, credential or network is involved: the host services are fakes
// shaped like @deepseek-ai/dsh-deepseek-account and @deepseek-ai/dsh-commands
// 0.2.2-rc.5, and receipts go to a throwaway directory.
import { test } from 'node:test'
import assert from 'node:assert/strict'
import { mkdtempSync, mkdirSync, rmSync, existsSync, readFileSync, statSync, lstatSync, symlinkSync,
  writeFileSync, chmodSync, realpathSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import * as plugin from '../index.js'
import { projectReceipt, validDecimal, receiptDirectory, createReceiptStore } from '../receipt.js'

const ready = {
  status: 'ready',
  value: [{ currency: 'CNY', balance: '12.34' }, { currency: 'USD', balance: '0E-16' }],
  bonusWallets: [{ currency: 'CNY', balance: '1.00' }],
}

function sandbox() {
  const base = realpathSync(mkdtempSync(join(tmpdir(), 'tv-dsh-')))
  const directory = join(base, 'AIQuotaBar', 'DSHWallet')
  return { base, directory, receipt: join(directory, 'receipt.json'), cleanup: () => rmSync(base, { recursive: true, force: true }) }
}

function deferred() {
  let resolve, reject
  const promise = new Promise((res, rej) => { resolve = res; reject = rej })
  return { promise, resolve, reject }
}

/** A host shaped like Cordis + deepseekAccount + commands, with call journaling. */
function mockHost({ balance = async () => ready, initial = 'credential-stored', journal = [] } = {}) {
  const effects = []
  const listeners = new Map()
  const balanceCalls = []
  let command
  let pushUpdate
  const pending = []
  const forbidden = () => { throw new Error('forbidden host method') }
  const ctx = {
    effect(factory) { effects.push(factory()) },
    on(name, callback) {
      journal.push(`on:${name}`)
      listeners.set(name, [...(listeners.get(name) ?? []), callback])
      return () => {}
    },
    commands: {
      register(definition) { journal.push('register'); command = definition; return () => {} },
    },
    deepseekAccount: {
      getBalance: (client) => { balanceCalls.push(client); return balance(client) },
      getProfile: forbidden, getPlatformSession: forbidden, getNotifications: forbidden, signIn: forbidden,
      signOut: forbidden, startSignIn: forbidden, resolveCredential: forbidden,
      async *watch(signal) {
        journal.push('watch')
        pending.push({ type: 'snapshot', state: { status: initial, links: {}, attempt: null } })
        while (!signal.aborted) {
          if (pending.length) { yield pending.shift(); continue }
          await new Promise((resolve) => { pushUpdate = resolve; signal.addEventListener('abort', resolve, { once: true }) })
        }
      },
    },
  }
  return {
    ctx, balanceCalls, journal,
    get command() { return command },
    emit(name) { for (const callback of listeners.get(name) ?? []) callback() },
    async update(type, status) { pending.push({ type, state: { status, links: {}, attempt: null } }); pushUpdate?.(); await tick() },
    dispose() { for (const dispose of effects) dispose?.() },
    run(rawInput = '') { return command.handler({ rawInput, signal: new AbortController().signal, attachments: [], agent: {} }) },
  }
}

const tick = () => new Promise((resolve) => setTimeout(resolve, 5))
const NOW = 1_800_000_000_000

function activate(host, box, extra = {}) {
  plugin.apply(host.ctx, { directory: box.directory, now: () => NOW, ...extra })
}

test('activation erases a stale receipt before registering the command or watching the session', async () => {
  const box = sandbox()
  try {
    mkdirSync(box.directory, { recursive: true, mode: 0o700 })
    writeFileSync(box.receipt, '{"stale":true}', { mode: 0o600 })
    const presence = []
    const host = mockHost()
    // Record whether the stale receipt still exists at every host interaction
    // (session listeners, the watch subscription and command registration).
    const { on } = host.ctx
    host.ctx.on = (...args) => { presence.push(['on', existsSync(box.receipt)]); return on(...args) }
    const { register } = host.ctx.commands
    host.ctx.commands.register = (definition) => { presence.push(['register', existsSync(box.receipt)]); return register(definition) }
    const { watch } = host.ctx.deepseekAccount
    host.ctx.deepseekAccount.watch = (signal) => { presence.push(['watch', existsSync(box.receipt)]); return watch(signal) }
    activate(host, box)
    await tick()
    assert.deepEqual(new Set(presence.map(([kind]) => kind)), new Set(['on', 'register', 'watch']))
    assert.ok(presence.every(([, present]) => present === false), JSON.stringify(presence))
    assert.equal(existsSync(box.receipt), false)
    assert.equal(host.balanceCalls.length, 0, 'the initial signed-in snapshot never triggers a query')
    host.dispose()
  } finally { box.cleanup() }
})

test('a deliberate refresh publishes only version, source, time, status and separate wallet lists', async () => {
  const box = sandbox()
  try {
    const host = mockHost()
    activate(host, box)
    const result = await host.run()
    assert.equal(result.kind, 'success')
    assert.doesNotMatch(result.text, /12\.34|0E-16|1\.00|CNY|USD/, 'command output is logged by DSH and must not carry amounts')
    const receipt = JSON.parse(readFileSync(box.receipt, 'utf8'))
    assert.deepEqual(receipt, {
      version: 1, source: 'deepseek-harness-extension', observedAt: NOW, status: 'ready',
      recharge: [{ currency: 'CNY', balance: '12.34' }, { currency: 'USD', balance: '0E-16' }],
      bonus: [{ currency: 'CNY', balance: '1.00' }],
    })
    assert.equal(statSync(box.receipt).mode & 0o777, 0o600)
    assert.equal(statSync(box.directory).mode & 0o777, 0o700)
    assert.equal(host.balanceCalls.length, 1)
    const [client] = host.balanceCalls
    assert.equal(client.version, `tokenviewer-dsh-wallet/${plugin.VERSION}`)
    assert.equal(typeof client.locale, 'string')
    assert.ok(Number.isInteger(client.timezoneOffsetSeconds))
    host.dispose()
  } finally { box.cleanup() }
})

test('null means signed out or changed account, never zero', async () => {
  const box = sandbox()
  try {
    const host = mockHost({ balance: async () => null })
    activate(host, box)
    const result = await host.run()
    assert.equal(result.kind, 'error')
    assert.deepEqual(JSON.parse(readFileSync(box.receipt, 'utf8')),
      { version: 1, source: 'deepseek-harness-extension', observedAt: NOW, status: 'signed-out' })
    host.dispose()
  } finally { box.cleanup() }
})

test('failed reads and thrown reads publish a failure without amounts and are never retried', async () => {
  for (const balance of [async () => ({ status: 'failed' }), async () => { throw new Error('network') }]) {
    const box = sandbox()
    try {
      const host = mockHost({ balance })
      activate(host, box)
      const result = await host.run()
      assert.equal(result.kind, 'error')
      assert.equal(host.balanceCalls.length, 1, 'no retry')
      assert.deepEqual(JSON.parse(readFileSync(box.receipt, 'utf8')).status, 'failed')
      assert.equal(JSON.parse(readFileSync(box.receipt, 'utf8')).recharge, undefined)
      host.dispose()
    } finally { box.cleanup() }
  }
})

test('starting a new refresh clears the previous value immediately', async () => {
  const box = sandbox()
  try {
    let gate
    let calls = 0
    const host = mockHost({ balance: async () => { calls++; if (calls === 2) { gate = deferred(); await gate.promise } return ready } })
    activate(host, box)
    await host.run()
    assert.ok(existsSync(box.receipt))
    const second = host.run()
    await tick()
    assert.equal(existsSync(box.receipt), false, 'old value is gone while the new query is in flight')
    gate.resolve()
    assert.equal((await second).kind, 'success')
    host.dispose()
  } finally { box.cleanup() }
})

test('single flight: a concurrent command does not start a second host query', async () => {
  const box = sandbox()
  try {
    const gate = deferred()
    const host = mockHost({ balance: async () => { await gate.promise; return ready } })
    activate(host, box)
    const first = host.run()
    const second = await host.run()
    assert.equal(second.kind, 'error')
    gate.resolve()
    assert.equal((await first).kind, 'success')
    assert.equal(host.balanceCalls.length, 1)
    host.dispose()
  } finally { box.cleanup() }
})

for (const [label, change] of [
  ['credentials-changed', (host) => host.update('credentials-changed', 'credential-stored')],
  ['signed-out snapshot', (host) => host.update('snapshot', 'signed-out')],
  ['signed-out event', (host) => host.emit('deepseek-account/signed-out')],
  ['session-expired event', (host) => host.emit('deepseek-account/session-expired')],
]) {
  test(`${label} during a query discards the late result and erases the receipt`, async () => {
    const box = sandbox()
    try {
      const gate = deferred()
      const host = mockHost({ balance: async () => { await gate.promise; return ready } })
      activate(host, box)
      await tick()
      const pending = host.run()
      await tick()
      await change(host)
      gate.resolve()
      assert.equal((await pending).kind, 'error')
      assert.equal(existsSync(box.receipt), false)
      host.dispose()
    } finally { box.cleanup() }
  })

  test(`${label} after publication erases the published value`, async () => {
    const box = sandbox()
    try {
      const host = mockHost()
      activate(host, box)
      await tick()
      await host.run()
      assert.ok(existsSync(box.receipt))
      await change(host)
      await tick()
      assert.equal(existsSync(box.receipt), false)
      host.dispose()
    } finally { box.cleanup() }
  })
}

test('disposal erases the receipt and drops a result that arrives afterwards', async () => {
  const box = sandbox()
  try {
    const gate = deferred()
    let calls = 0
    const host = mockHost({ balance: async () => { calls++; if (calls === 2) await gate.promise; return ready } })
    activate(host, box)
    await host.run()
    const late = host.run()
    await tick()
    host.dispose()
    assert.equal(existsSync(box.receipt), false)
    gate.resolve()
    assert.equal((await late).kind, 'error')
    assert.equal(existsSync(box.receipt), false)
  } finally { box.cleanup() }
})

test('a new host after a restart without disposal starts empty and waits for a deliberate refresh', async () => {
  const box = sandbox()
  try {
    const first = mockHost()
    activate(first, box)
    await first.run()
    assert.ok(existsSync(box.receipt))
    // The previous host is gone without disposal (crash/restart); the account
    // may have changed while no extension was active.
    const second = mockHost({ initial: 'credential-stored' })
    activate(second, box)
    await tick()
    assert.equal(existsSync(box.receipt), false, 'never restores a previous host result')
    assert.equal(second.balanceCalls.length, 0, 'initial signed-in status does not query')
    second.dispose()
  } finally { box.cleanup() }
})

test('rejects input text and never calls profile, identity, credential or purchase methods', async () => {
  const box = sandbox()
  try {
    const host = mockHost()
    activate(host, box)
    assert.equal((await host.run(' please')).kind, 'error')
    assert.equal(host.balanceCalls.length, 0)
    assert.equal((await host.run()).kind, 'success')
    assert.equal(host.command.recordInput, false)
    assert.match(host.command.name, /^[a-z0-9_-]+$/)
    host.dispose()
  } finally { box.cleanup() }
})

test('malicious host payloads publish a failure, not a value', async () => {
  const payloads = [
    { status: 'ready', value: [{ currency: 'EUR', balance: '1' }], bonusWallets: [] },
    { status: 'ready', value: [{ currency: 'CNY', balance: 'NaN' }], bonusWallets: [] },
    { status: 'ready', value: [{ currency: 'CNY', balance: '1e999' }], bonusWallets: [] },
    { status: 'ready', value: [{ currency: 'CNY', balance: 1 }], bonusWallets: [] },
    { status: 'ready', value: [{ currency: 'CNY', balance: '1' }, { currency: 'CNY', balance: '2' }], bonusWallets: [] },
    { status: 'ready', value: Array.from({ length: 9 }, () => ({ currency: 'USD', balance: '1' })), bonusWallets: [] },
    { status: 'ready', value: [] },
    { status: 'unknown' },
  ]
  for (const payload of payloads) {
    const box = sandbox()
    try {
      const host = mockHost({ balance: async () => payload })
      activate(host, box)
      assert.equal((await host.run()).kind, 'error')
      assert.equal(JSON.parse(readFileSync(box.receipt, 'utf8')).status, 'failed', JSON.stringify(payload))
      host.dispose()
    } finally { box.cleanup() }
  }
  // Extra host fields are dropped, never exported.
  const projected = projectReceipt({ status: 'ready', value: [{ currency: 'CNY', balance: '2', userId: 'u1' }], bonusWallets: [] }, NOW)
  assert.deepEqual(projected.recharge, [{ currency: 'CNY', balance: '2' }])
})

test('decimal grammar mirrors the host and TokenViewer bounds', () => {
  for (const ok of ['12.34', '0E-16', '-1.5', '.5', '5.', '1e+3', '2E2', '0']) assert.equal(validDecimal(ok), true, ok)
  for (const bad of ['', 'NaN', 'Infinity', '1e999', '1e-41', '1,000', ' 1', '0x10', '+1', '1e', '.', '9'.repeat(65), 1]) {
    assert.equal(validDecimal(bad), false, String(bad))
  }
})

test('refuses a symlinked or shared receipt directory and never writes through links', async () => {
  const box = sandbox()
  try {
    const elsewhere = join(box.base, 'elsewhere')
    mkdirSync(elsewhere, { mode: 0o700 })
    mkdirSync(join(box.base, 'AIQuotaBar'), { mode: 0o700 })
    symlinkSync(elsewhere, box.directory)
    const host = mockHost()
    activate(host, box)
    // An unsafe folder cannot be erased safely at activation: no command is offered.
    assert.ok(host.command === undefined || (await host.run()).kind === 'error')
    assert.equal(host.balanceCalls.length, 0)
    assert.equal(existsSync(join(elsewhere, 'receipt.json')), false)
    host.dispose()
  } finally { box.cleanup() }

  const shared = sandbox()
  try {
    mkdirSync(shared.directory, { recursive: true, mode: 0o700 })
    chmodSync(shared.directory, 0o755)
    const host = mockHost()
    activate(host, shared)
    assert.ok(host.command === undefined || (await host.run()).kind === 'error')
    assert.equal(host.balanceCalls.length, 0)
    assert.equal(existsSync(shared.receipt), false)
    host.dispose()
  } finally { shared.cleanup() }

  const linked = sandbox()
  try {
    mkdirSync(linked.directory, { recursive: true, mode: 0o700 })
    const target = join(linked.base, 'target.json')
    writeFileSync(target, 'untouched', { mode: 0o600 })
    const store = createReceiptStore({ directory: linked.directory })
    symlinkSync(target, linked.receipt)
    assert.equal(store.publish({ version: 1, source: 'deepseek-harness-extension', observedAt: NOW, status: 'failed' }), true)
    assert.equal(readFileSync(target, 'utf8'), 'untouched', 'rename replaces the link, not its target')
    assert.equal(lstatSync(linked.receipt).isSymbolicLink(), false)
  } finally { linked.cleanup() }
})

test('default directory comes from the account home under AIQuotaBar/DSHWallet', () => {
  assert.equal(receiptDirectory('/Users/example'), '/Users/example/Library/Application Support/AIQuotaBar/DSHWallet')
})

test('bundle manifest declares the DSH layer and supported host range', () => {
  const manifest = JSON.parse(readFileSync(new URL('../package.json', import.meta.url), 'utf8'))
  assert.equal(manifest.dsh.bundle.patch, './cordis.patch.yml')
  assert.equal(manifest.engines.dsh, '>=0.2.2-rc.5 <0.3.0')
  assert.equal(manifest.version, plugin.VERSION)
  assert.deepEqual(plugin.inject, ['deepseekAccount', 'commands'])
  assert.equal(manifest.dependencies, undefined, 'no third-party runtime dependencies')
})

test('a command whose signal is already aborted never calls the host', async () => {
  const box = sandbox()
  try {
    const host = mockHost()
    activate(host, box)
    const controller = new AbortController()
    controller.abort()
    const result = await host.command.handler({ rawInput: '', signal: controller.signal, attachments: [], agent: {} })
    assert.equal(result.kind, 'error')
    assert.equal(host.balanceCalls.length, 0)
    assert.equal(existsSync(box.receipt), false)
    host.dispose()
  } finally { box.cleanup() }
})

for (const [label, watch] of [
  ['throws', async function* () { throw new Error('host stream failed') }],
  ['ends early', async function* () { yield { type: 'snapshot', state: { status: 'credential-stored', links: {}, attempt: null } } }],
]) {
  test(`when the session watch ${label}, the bridge deactivates and clears its value`, async () => {
    const box = sandbox()
    try {
      const host = mockHost()
      let release
      const gate = new Promise((resolve) => { release = resolve })
      host.ctx.deepseekAccount.watch = (signal) => (async function* () { await gate; yield* watch(signal) })()
      activate(host, box)
      await host.run()
      assert.ok(existsSync(box.receipt), 'published while the watch is healthy')
      release()
      await tick()
      assert.equal(existsSync(box.receipt), false, 'value cleared once session changes can no longer be observed')
      const after = await host.run()
      assert.equal(after.kind, 'error')
      assert.equal(host.balanceCalls.length, 1, 'no host query after deactivation')
      assert.equal(existsSync(box.receipt), false)
      host.dispose()
    } finally { box.cleanup() }
  })
}

test('if the previous value cannot be erased, the refresh stops before querying or publishing', async () => {
  const box = sandbox()
  try {
    const host = mockHost()
    activate(host, box)
    await host.run()
    assert.ok(existsSync(box.receipt))
    chmodSync(box.directory, 0o500) // owner-only, but unlink now fails with EACCES
    const result = await host.run()
    chmodSync(box.directory, 0o700)
    assert.equal(result.kind, 'error')
    assert.equal(host.balanceCalls.length, 1, 'host not queried when the old value could not be removed')
    host.dispose()
  } finally { chmodSync(box.directory, 0o700); box.cleanup() }
})

test('activation that cannot erase a stale receipt offers no command', async () => {
  const box = sandbox()
  try {
    mkdirSync(box.directory, { recursive: true, mode: 0o700 })
    writeFileSync(box.receipt, '{"stale":true}', { mode: 0o600 })
    chmodSync(box.directory, 0o500)
    const host = mockHost()
    activate(host, box)
    await tick()
    chmodSync(box.directory, 0o700)
    if (host.command) {
      const result = await host.run()
      assert.equal(result.kind, 'error')
    }
    assert.equal(host.balanceCalls.length, 0)
    host.dispose()
  } finally { chmodSync(box.directory, 0o700); box.cleanup() }
})
