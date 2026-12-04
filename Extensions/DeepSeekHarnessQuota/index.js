// TokenViewer wallet bridge for DeepSeek Harness (DSH) 0.2.2-rc.5.
//
// What it does, and nothing else:
// * registers the human-only slash command `/tokenviewer-wallet` (dsh-commands:
//   never a model message, zero model tokens);
// * on that deliberate command only — no timer, no retry, single flight —
//   calls the official host `deepseekAccount.getBalance` with this
//   extension's truthful version, locale and timezone;
// * exports a minimal receipt for TokenViewer (see receipt.js).
//
// It never calls profile/identity, credential, sign-in, notification or
// purchase methods. Every host activation starts with no readable value; a
// sign-out, account change, expiry, disposal or new refresh erases the
// previous value, and a result that arrives after any of these is dropped.
// If the previous value cannot be erased, or session changes can no longer be
// observed (the watch failed or ended), the bridge deactivates: it clears what
// it can and never queries or publishes again in this host activation.
import { createReceiptStore, projectReceipt, receiptDirectory, statusReceipt } from './receipt.js'

export const name = 'tokenviewer-dsh-wallet'
export const VERSION = '0.1.0'
export const inject = ['deepseekAccount', 'commands']
const COMMAND = 'tokenviewer-wallet'

function clientMetadata() {
  return {
    version: `tokenviewer-dsh-wallet/${VERSION}`,
    locale: Intl.DateTimeFormat().resolvedOptions().locale,
    timezoneOffsetSeconds: -new Date().getTimezoneOffset() * 60,
  }
}

/**
 * @param {import('@deepseek-ai/cordis').Context} ctx
 * @param {{ directory?: string, now?: () => number }} [config] test hooks only
 */
export function apply(ctx, config = {}) {
  // TokenViewer is macOS-only; elsewhere the command is simply not offered.
  if (process.platform !== 'darwin' && config.directory === undefined) return
  const store = createReceiptStore({ directory: config.directory ?? receiptDirectory() })
  const now = config.now ?? Date.now
  const lifetime = new AbortController()
  let generation = 0
  let inFlight = false
  let active = true

  const invalidate = () => {
    generation += 1
    if (!store.erase()) active = false
  }
  const deactivate = () => {
    active = false
    invalidate()
  }

  ctx.effect(() => () => {
    lifetime.abort()
    deactivate()
  })

  // 1. Never restore a previous host's result: erase before exposing a
  //    command or accepting any session event. If that fails, offer nothing.
  if (!store.erase()) {
    active = false
    return
  }

  // 2. Session state: credential writes/removal, sign-out and expiry.
  ctx.on('deepseek-account/signed-out', invalidate)
  ctx.on('deepseek-account/session-expired', invalidate)
  void (async () => {
    try {
      for await (const update of ctx.deepseekAccount.watch(lifetime.signal)) {
        // The initial snapshot of a signed-in account is not a refresh request.
        if (update?.type === 'credentials-changed' || update?.state?.status !== 'credential-stored') invalidate()
      }
    } catch {
      // Fall through: a failed stream is never retried.
    }
    // Disposal ends the stream deliberately. Any other end means sign-out or
    // account changes would go unnoticed, so stop serving values at once.
    if (!lifetime.signal.aborted) deactivate()
  })()

  // 3. The deliberate in-host refresh entry.
  ctx.commands.register({
    name: COMMAND,
    description: 'Refresh the DeepSeek wallet snapshot shown by TokenViewer (amounts stay in a private local file)',
    recordInput: false,
    handler: async ({ rawInput, signal }) => {
      if (signal?.aborted) return { kind: 'error', text: 'Cancelled before the wallet was queried.' }
      if (!active) return { kind: 'error', text: 'The TokenViewer wallet bridge is inactive in this session. Restart DeepSeek Harness to enable it again.' }
      if (rawInput.trim() !== '') return { kind: 'error', text: `Usage: /${COMMAND}` }
      if (inFlight) return { kind: 'error', text: 'A TokenViewer wallet refresh is already running.' }
      generation += 1
      const ticket = generation
      // A new manual refresh clears the previous value immediately; if that is
      // impossible, nothing is queried or published.
      if (!store.erase()) {
        active = false
        return { kind: 'error', text: 'The previous TokenViewer wallet snapshot could not be removed; nothing was queried.' }
      }
      inFlight = true
      const abandon = () => { if (generation === ticket) invalidate() }
      signal?.addEventListener('abort', abandon, { once: true })
      try {
        let balance
        let failed = false
        try {
          balance = await ctx.deepseekAccount.getBalance(clientMetadata())
        } catch {
          failed = true
        }
        if (ticket !== generation || lifetime.signal.aborted || !active) {
          return { kind: 'error', text: 'Account state changed during the refresh; the result was discarded.' }
        }
        const observedAt = now()
        if (!failed && balance === null) {
          store.publish(statusReceipt('signed-out', observedAt))
          return { kind: 'error', text: 'Not signed in to a DeepSeek account (or the account changed). Sign in and try again.' }
        }
        const receipt = failed ? null : projectReceipt(balance, observedAt)
        if (receipt === null) {
          store.publish(statusReceipt('failed', observedAt))
          return { kind: 'error', text: 'The wallet balance could not be read. Nothing was retried.' }
        }
        if (!store.publish(receipt)) {
          return { kind: 'error', text: 'The private TokenViewer receipt folder failed its safety check; nothing was written.' }
        }
        return { kind: 'success', text: 'Updated the private TokenViewer wallet snapshot.' }
      } finally {
        signal?.removeEventListener('abort', abandon)
        inFlight = false
      }
    },
  })
}
