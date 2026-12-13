# TokenViewer

[简体中文](README.md) | **English**

TokenViewer (formerly AIQuotaBar) is a native macOS menu-bar app that shows subscription quota, local token usage, and wallet balances separately. Leave the floating bar anywhere or dock it to any screen edge. Near an edge, it previews the position and docks only when you release it.

## Screenshots

**Menu bar quota popover**

<img src="docs/screenshots/quota-popover.png" width="406" alt="The quota popover opens from the menu bar and shows sources including Claude, Codex, and Antigravity">

<table>
  <tr><th>Daily usage trends</th><th>Floating bar</th></tr>
  <tr>
    <td><img src="docs/screenshots/usage-trends.png" width="520" alt="Seven days of local token usage with a daily breakdown for Codex and Claude Code"></td>
    <td align="center"><img src="docs/screenshots/floating-bar.png" width="96" alt="Vertical quota bar docked to the screen edge"></td>
  </tr>
</table>

The screenshots use synthetic demo data, not real account usage.

## Download and install

**1.1.1 (build 53)** is the current stable release. Download it from [GitHub Releases](https://github.com/jixuan-skylake/TokenViewer/releases/tag/v1.1.1); it is not distributed through the Mac App Store. The first stable release was 1.0.0 (build 50).

Version 1.1.1 includes English and Simplified Chinese. Choose a language in Settings or follow the system language; quit and reopen TokenViewer to apply the change.

- The installer supports **Apple Silicon (arm64)** only. **macOS 13.0** is the deployment target, not a claim of testing on every supported macOS version. There is no Intel or Universal installer.
- Download the DMG and `SHA256SUMS` from the same release. Put them in the same directory and run:

  ```sh
  shasum -a 256 -c SHA256SUMS
  ```

  Do not open the DMG if verification fails. A matching checksum does not replace signature or notarization checks.
- Open the verified DMG, drag **TokenViewer** to **Applications**, and launch it from there.
- Signing and notarization status for each download is stated on its GitHub Release. Local **ad-hoc signed** builds are not notarized and may be blocked. See [Apple's guidance](https://support.apple.com/en-us/102445). Do not disable Gatekeeper or other system protections or remove quarantine attributes.

### Updates and history

**Check for Updates** is user-initiated and checks GitHub Releases. The app does not poll, download, or install updates automatically. See the [changelog](CHANGELOG.md).

Version 0.2.18 (build 20) was the first public installer under the former name. Its [versioned release](https://github.com/jixuan-skylake/TokenViewer/releases/tag/v0.2.18) remains available.

## Data sources

| Display | Source and limits |
| --- | --- |
| Codex subscription quota | Uses the local Codex App Server and the existing client login. The installed app needs an executable Node.js at `/opt/homebrew/bin/node` or `/usr/local/bin/node` for quota reads. Local token history does not depend on Node.js. Quota, Credits, and local tokens are distinct metrics. |
| Claude Code subscription quota | By default, reads opt-in local status-line reports. Receipt time is not the server refresh time; a reading is kept until its quota window resets. With several terminals open, the deepest usage within the same window wins; readings from two different account windows are shown as unavailable. You can turn on **Refresh Claude quota in the background** in **Settings → Quota Sources** (off by default): it reuses the Claude Code sign-in on this Mac, asks Claude about every 5 minutes, keeps the last reading while limited, and is skipped when a third-party gateway is configured. |
| Antigravity quota | Reads from a compatible official local CLI. Group and window labels reflect what the source actually returns. |
| Kimi Code quota | In Settings → Kimi Code / DSH, locate the CLI, check the detected Node and Kimi Code paths, then explicitly opt in. Supports the official npm Kimi Code CLI 2.8.1 with native Node.js 22.19.0 or later. TokenViewer does not install it, sign in for you, attest to its download origin, or read Kimi Work membership points. |
| DeepSeek Harness wallet preview | Supports the verified desktop build `0.2.2-rc.5`. Manually install the extension, run `/tokenviewer-wallet` in DSH, and enable manual reading in TokenViewer. Local receipts expire after 15 minutes. This is not an automatically refreshed DeepSeek API wallet or a token count. |

Normal quota refresh does not require Chrome and does not read or reload usage webpages. You can still check the official [Codex](https://chatgpt.com/settings/usage?tab=overview) and [Claude](https://claude.ai/new#settings/usage) pages yourself.

### Local usage trends

- Open **Usage** in the menu-bar popover for **7- or 30-day** totals, grouped by agent and local calendar day. Select a day to see its breakdown. Enable Claude Code, Codex, and Antigravity history separately.
- Claude Code counts readable local assistant usage records. Codex counts compatible local rollout completion records (`0.171.0-alpha.13` format). That format does not identify a model, so TokenViewer does not guess.
- Antigravity counts completed model responses and context-compaction requests from each conversation's original step log under `~/.gemini/antigravity/brain`. It skips the full copy in the same folder, step outputs, and sandbox files. Compaction requests without a model are shown as unlabeled.
- Account statistics, legacy cumulative counters, subscription quota, Kimi Work points, and DSH wallet balances are not included. A missing reading is not zero. Web or hosted activity and activity on other devices may be absent.
- Parsing takes place locally. TokenViewer retains usage metadata needed for the chart, not chat transcripts. Official clients may connect to their own services, and a manual update check contacts GitHub.

## Build from source

Use macOS with the Xcode Command Line Tools. The full test suite also requires Node.js:

```sh
make app
make test
```

The default build directory is `/tmp/AIQuotaBar-build`. Local builds still produce a bundle named `AIQuotaBar.app` with the display name TokenViewer. See [RELEASING.md](RELEASING.md) for maintainer instructions.

## Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md). When [reporting an issue](https://github.com/jixuan-skylake/TokenViewer/issues), include your macOS version, the relevant client version, and steps to reproduce. Do not share credentials, private logs, or account balances. See [SECURITY.md](SECURITY.md) for security reporting.

## Disclaimer and license

TokenViewer is an unofficial third-party project. It is not affiliated with or endorsed by OpenAI, Anthropic, Google, Moonshot AI, or DeepSeek. Refer to the original client for authoritative quota, usage, and wallet values.

[MIT](LICENSE) © 2026 jixuan-skylake
