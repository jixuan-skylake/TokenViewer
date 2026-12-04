# TokenViewer wallet bridge for DeepSeek Harness (experimental)

Lets TokenViewer show the wallet of the account signed in to DeepSeek Harness
(DSH) 0.2.x. **Experimental and unverified on the DSH desktop app.** Nothing is
installed for you; you add it to a DSH profile yourself and can remove it at
any time.

## What it does

- Adds the human-only slash command `/tokenviewer-wallet`. Commands never become
  model messages and use no model tokens.
- Only when you run that command (no timer, no retry, one at a time) it calls
  the official host `deepseekAccount.getBalance` with this extension's own
  version (`tokenviewer-dsh-wallet/0.1.0`), your UI locale and time zone.
- Writes a small receipt to
  `~/Library/Application Support/AIQuotaBar/DSHWallet/receipt.json`
  (folder `0700`, file `0600`, symlinks refused, atomic replace) containing only
  a version, source, observation time, status and per-currency recharge and
  bonus balances as the host's decimal strings. Nothing is summed or converted.
- Never calls profile/identity, credential, sign-in, notification or purchase
  methods. The command's result text, which DSH records in the session log,
  never contains amounts.

If the official host rejects an expired login during the balance query, the
host itself invalidates that login and may ask you to sign in again.

## When the receipt is cleared

Every DSH start begins with no readable value. The receipt is erased before a
new refresh, on sign-out, account switch or session expiry, when the extension
is unloaded, and when a result arrives after any of these. If the receipt
cannot be erased, or the session watch fails or ends, the bridge stops for the
rest of that DSH session and must be restarted with DSH. TokenViewer shows a
receipt only while its observation time is within the last 15 minutes and
always labels it historical.

## Boundary: a written receipt cannot be recalled

Once written, the receipt is an ordinary file readable by processes running as
your macOS user (owner-only permissions keep other users out, not your own
software). Erasing the file, changing permissions or turning the TokenViewer
switch off removes it from now on but cannot undo a copy or read that already
happened. If DSH exits without unloading the extension (crash, forced quit), the
last receipt stays on disk until the next DSH start or refresh erases it;
TokenViewer stops displaying it 15 minutes after its observation time but does
not delete the extension's file. Use the bridge only on a Mac where you trust
the software running under your account.

## Install, use, remove

Requires DSH `>=0.2.2-rc.5 <0.3.0` on macOS.

**TokenViewer 0.2.41 keeps its reader switch disabled** until the four-part
desktop acceptance (extension loading, balance service plus session watch,
in-host refresh command, private atomic receipt) has passed on a real DSH
desktop. Until then the steps below are for that acceptance only; TokenViewer
does not read the receipt.

```sh
dsh plugin --profile <profile> add "/Applications/TokenViewer.app/Contents/Resources/Extensions/DeepSeekHarnessQuota"
```

Restart DSH, run `/tokenviewer-wallet`, then enable **Settings → Kimi Code / DSH →
读取 DSH 扩展写出的钱包凭条** in TokenViewer.

To disconnect, turn that switch off and run:

```sh
dsh plugin --profile <profile> remove tokenviewer-dsh-wallet
```

## Development

```sh
node --test test/extension.test.mjs
```

Tests use a mock host and a throwaway folder only.
