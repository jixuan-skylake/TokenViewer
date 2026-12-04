// Receipt projection and private, symlink-safe atomic publication.
//
// The receipt is the only thing this extension exports to TokenViewer:
// { version, source, observedAt, status, recharge?, bonus? }. Wallet lists
// keep the host's recharge ("normal") and bonus arrays apart, carry only a
// currency and the host's decimal string, and are never summed or converted.
import * as nodeFs from 'node:fs'
import { userInfo } from 'node:os'
import { join } from 'node:path'
import { randomBytes } from 'node:crypto'

export const SOURCE = 'deepseek-harness-extension'
export const RECEIPT_NAME = 'receipt.json'
export const MAX_RECEIPT_BYTES = 8192
const MAX_WALLETS = 8
const CURRENCIES = new Set(['CNY', 'USD'])
// Host grammar (dsh-deepseek-account details.ts); bounds match TokenViewer.
const DECIMAL = /^-?(?:\d+(?:\.\d*)?|\.\d+)(?:e([+-]?\d+))?$/i

/**
 * True for a host decimal string TokenViewer can represent exactly:
 * ≤ 64 characters, ≤ 38 significant digits, |exponent| ≤ 40.
 * @param {unknown} value
 */
export function validDecimal(value) {
  if (typeof value !== 'string' || value.length === 0 || value.length > 64) return false
  const match = DECIMAL.exec(value)
  if (!match) return false
  if (match[1] !== undefined && (match[1].replace(/^[+-]/, '').length > 3 || Math.abs(Number(match[1])) > 40)) return false
  const digits = value.replace(/^-/, '').replace(/e.*$/i, '').replace('.', '').replace(/^0+/, '').replace(/0+$/, '')
  return digits.length <= 38
}

/** @param {string} [home] account home directory */
export function receiptDirectory(home = userInfo().homedir) {
  return join(home, 'Library', 'Application Support', 'AIQuotaBar', 'DSHWallet')
}

function wallets(list) {
  if (!Array.isArray(list) || list.length > MAX_WALLETS) return null
  const seen = new Set()
  const result = []
  for (const wallet of list) {
    if (wallet === null || typeof wallet !== 'object') return null
    const { currency, balance } = wallet
    if (!CURRENCIES.has(currency) || !validDecimal(balance) || seen.has(currency)) return null
    seen.add(currency)
    result.push({ currency, balance })
  }
  return result
}

/**
 * Project a ready host balance into a receipt; null when anything is not
 * exactly the audited shape (the caller then publishes a failure).
 * @param {unknown} balance result of deepseekAccount.getBalance
 * @param {number} observedAt epoch milliseconds
 */
export function projectReceipt(balance, observedAt) {
  if (balance === null || typeof balance !== 'object' || balance.status !== 'ready') return null
  const recharge = wallets(balance.value)
  const bonus = wallets(balance.bonusWallets)
  if (recharge === null || bonus === null) return null
  return { version: 1, source: SOURCE, observedAt, status: 'ready', recharge, bonus }
}

/** @param {'failed' | 'signed-out'} status @param {number} observedAt */
export function statusReceipt(status, observedAt) {
  return { version: 1, source: SOURCE, observedAt, status }
}

/**
 * Owner-only directory without symlinks anywhere in its path; the receipt is
 * written to a fresh O_EXCL|O_NOFOLLOW temporary file and renamed into place.
 * @param {{ directory: string, fs?: typeof nodeFs }} options
 */
export function createReceiptStore({ directory, fs = nodeFs }) {
  const target = join(directory, RECEIPT_NAME)
  const { O_WRONLY, O_CREAT, O_EXCL, O_NOFOLLOW } = fs.constants

  function safeDirectory(create) {
    try {
      if (create) fs.mkdirSync(directory, { recursive: true, mode: 0o700 })
      const info = fs.lstatSync(directory)
      return info.isDirectory() && !info.isSymbolicLink() && info.uid === process.getuid() &&
        (info.mode & 0o077) === 0 && fs.realpathSync(directory) === directory
    } catch {
      return false
    }
  }

  /** Remove the published value. Only touches a directory that passes the checks. */
  function erase() {
    if (!safeDirectory(false)) return !fs.existsSync(directory)
    try {
      fs.unlinkSync(target)
    } catch (error) {
      if (error?.code !== 'ENOENT') return false
    }
    return true
  }

  /** @returns {boolean} false when the write authority check or write failed (and nothing is left readable) */
  function publish(receipt) {
    const body = JSON.stringify(receipt)
    if (Buffer.byteLength(body) > MAX_RECEIPT_BYTES || !safeDirectory(true)) {
      erase()
      return false
    }
    const temporary = join(directory, `.receipt-${randomBytes(8).toString('hex')}.tmp`)
    let fd
    try {
      fd = fs.openSync(temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
      fs.writeSync(fd, body)
      fs.fsyncSync(fd)
      fs.closeSync(fd)
      fd = undefined
      const info = fs.lstatSync(temporary)
      if (!info.isFile() || (info.mode & 0o077) !== 0 || info.nlink !== 1) throw new Error('unexpected temporary file')
      fs.renameSync(temporary, target)
      return true
    } catch {
      if (fd !== undefined) { try { fs.closeSync(fd) } catch {} }
      try { fs.unlinkSync(temporary) } catch {}
      erase()
      return false
    }
  }

  return { publish, erase, directory, target }
}
