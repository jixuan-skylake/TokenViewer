# TokenViewer v1.1.2

TokenViewer（原 AIQuotaBar）是免费的开源 macOS 菜单栏工具。它把 AI 工具的订阅额度、本机 Token 用量和钱包余额分开显示，不必在多个客户端里反复打开额度页。

## 安装

- 本版提供 Apple Silicon（arm64）安装包，部署目标为 macOS 13.0；没有 Intel 或 Universal 安装包。
- 从本次 Release 一起下载 `AIQuotaBar-macOS-arm64.dmg` 和 `SHA256SUMS`。文件名保留旧下载习惯，镜像里是 **TokenViewer.app**。在下载目录运行 `shasum -a 256 -c SHA256SUMS`，通过后打开 DMG，把左边的 TokenViewer 拖进右侧 Applications，再从「应用程序」打开。
- 签名与 Apple 公证状态以本次 GitHub Release 页面的说明为准。请用同一 Release 随附的 `SHA256SUMS` 校验下载的 DMG，校验不通过就不要打开。本地 ad-hoc 构建未经 Apple 公证，不能替代正式包。
- macOS 仍可能显示正常的首次打开确认。不要关闭系统安全保护。旧版升级后，如果系统要求重新授权某个数据来源，按应用内提示处理。

## 第一次使用

从菜单栏打开 TokenViewer，在「设置 → 额度来源」选择数据源。界面提供简体中文和英文，可在设置中选择或跟随系统语言，退出并重新打开后生效。优先使用客户端已有登录或已授权的本机来源；TokenViewer 不要求你向它输入账号密码，不读取浏览器 Cookie，也不靠网页额度页刷新。

| 功能 | 怎么用 |
| --- | --- |
| 额度速览 | 点击菜单栏图标查看各来源；选中额度指标可作为显示项。可以在设置里调整来源顺序。 |
| 菜单栏显示 | 在「设置 → 菜单栏显示」选择双行 A/C、双行 G/C (Gemini/Claude)、最低额度，或只显示 Claude、Codex、Gemini。 |
| 浮条 | 可关闭，也可自由摆放或贴屏幕四边。靠近边缘时先预览落点；自由摆放可选横向或竖向。 |
| 每日 Token 趋势 | 在「用量」分别启用 Claude Code、Codex 或 Antigravity，选 7 天或 30 天；点一天查看各 Agent 的统计。没有读到不等于 0。 |
| 检查更新 | 你点击后才向 GitHub 查询版本；选择「打开发布页」才会打开浏览器。不会自动下载或安装。 |

## 数据来源和已知限制

- **Codex**：额度使用本机 App Server 和已有登录；需要在 `/opt/homebrew/bin/node` 或 `/usr/local/bin/node` 找到可执行 Node.js。没有 Node 不影响本机 Token 历史。当来源确认周额度为 0，且剩余 Credits 大于 0 时，速览可切换显示 Credits；它们不是 Tokens。
- **Claude Code**：额度默认来自已启用的本机状态栏被动上报，可能有延迟；只显示来源实际提供的额度项。读数保留到该额度窗口的重置时刻，停手较久也不会提前消失；多个终端同时开着时，取同一周期里消耗最深的那份。可在「设置 → 额度来源」勾选「后台主动刷新 Claude 额度」（默认关闭），复用 Claude Code 在本机的登录约每 5 分钟查询一次；第一次读取时 macOS 可能请你确认是否允许访问该登录信息，拒绝后 30 分钟内后台刷新不会再次询问；重新勾选开关或点「一键检测并接入」可立即重试。没有可用读数时不会猜测或读取网页补齐。
- **Antigravity**：使用已登录的兼容官方 CLI；额度以 CLI 实际返回的模型组和周期为准，可识别 Gemini 4 Carbon / Neon / Hydrogen 与 Gemini Models 分组。桌面手动读数需要用户授权，不是持续驱动桌面的后台读取。启用本机 Token 趋势后，只统计 `~/.gemini/antigravity/brain` 下每个会话原始步骤记录中已完成的模型回复与上下文压缩请求。
- **Kimi Code（兼容范围有限）**：在「设置 → Kimi Code / DSH」查找官方 npm CLI，核对路径后手动确认。当前仅支持 Kimi Code CLI `2.8.1` 和原生 Node `22.19.0+` 的受支持安装路径；不包含 Kimi Work 会员积分，不替用户安装或登录。
- **DeepSeek Harness 钱包（实验）**：仅支持通过校验的桌面版 `0.2.2-rc.5`。在 DSH 中安装扩展并手动运行 `/tokenviewer-wallet`，然后到 TokenViewer「设置 → Kimi Code / DSH」开启「手动读取（预览）」。此开关默认关闭。金额来自本机凭条，15 分钟后不再显示。它不是自动刷新的 DeepSeek API 余额，也不进入百分比浮条。
- 本机 Token 历史当前按 Agent 汇总 Claude Code、Codex 和 Antigravity 的可读取记录，不是官方账号全量历史。部分、缺失和旧数据不会伪装成完整用量。不能保证浮条盖在每一种全屏窗口之上；多屏和全屏场景仍需更多设备反馈。

## 接下来计划做什么

- 简化 Kimi Code、DSH 等来源的首次接入，优先改善错误提示和可恢复步骤。
- 验证更多客户端和版本，同时把订阅期限、API 账单和钱包余额区分清楚。
- 改进全屏、多屏和浮条体验；探索更细的用量趋势，以及仅在客户端安全支持时提供的多账号切换。

路线图不是交付承诺。遇到问题请在 [GitHub Issues](https://github.com/jixuan-skylake/TokenViewer/issues) 提供 macOS 版本、客户端版本和触发步骤，不要贴账号、密钥、私有日志或真实余额。喜欢这个方向，也欢迎给 [TokenViewer](https://github.com/jixuan-skylake/TokenViewer) 点个 Star。
