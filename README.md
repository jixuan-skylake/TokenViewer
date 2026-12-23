# TokenViewer

**简体中文** | [English](README.en.md)

TokenViewer（原 AIQuotaBar）是原生 macOS 菜单栏工具，把客户端的订阅额度、本机 Token 用量和钱包余额分开显示。悬浮条可自由摆放，也可吸附到屏幕四边；靠近边缘时预览落点，松手后才吸附。

## 应用截图

**菜单栏额度弹窗**

<img src="docs/screenshots/quota-popover.png" width="406" alt="点击菜单栏图标后展开的额度弹窗，显示 Claude、Codex 和 Antigravity 等来源">

<table>
  <tr><th>每日用量趋势</th><th>侧边浮条</th></tr>
  <tr>
    <td><img src="docs/screenshots/usage-trends.png" width="520" alt="7 天本机 Token 趋势及 Codex、Claude Code 的用量明细"></td>
    <td align="center"><img src="docs/screenshots/floating-bar.png" width="96" alt="竖排侧边额度浮条"></td>
  </tr>
</table>

截图使用合成演示数据，不包含真实账户用量。

## 下载与安装

**1.1.2（build 54）** 是 TokenViewer 当前的正式版本，通过 [GitHub Release v1.1.2](https://github.com/jixuan-skylake/TokenViewer/releases/tag/v1.1.2) 分发，不经 Mac App Store。首个正式版为 1.0.0（build 50）。

1.1.2 提供简体中文和英文界面，可在设置中选择或跟随系统语言，退出并重新打开后生效。

- 仅提供 **Apple Silicon（arm64）** 安装包。**macOS 13.0** 是部署目标，不代表在全部支持系统上逐一做过兼容测试。不提供 Intel 或 Universal 安装包。
- 在同一 Release 下载 DMG 和 `SHA256SUMS`，放到同一目录，打开 DMG 前先校验：

  ```sh
  shasum -a 256 -c SHA256SUMS
  ```

  若 DMG 校验未通过，请不要打开。SHA-256 用于确认文件与该 Release 提供的校验清单一致，不替代签名或公证。
- 校验通过后打开 DMG，把 **TokenViewer** 拖到 **Applications（应用程序）**。
- 下载包的签名和公证状态以对应 GitHub Release 为准。本地 **ad-hoc 签名**构建未经 Apple 公证，首次打开可能被 macOS 或设备管理策略拦截。确认来源和校验值后，仅按系统针对该应用提供的选项处理；若系统不允许打开，请停止。参阅 [Apple 官方说明](https://support.apple.com/en-us/102445)。**请勿关闭 Gatekeeper、系统完整性保护或其他系统保护，也不要移除隔离属性。**

### 更新与历史

可从菜单或设置手动「检查更新」，只检查 GitHub Releases，不会自动轮询、下载或安装。更新内容见 [CHANGELOG.md](CHANGELOG.md)。

0.2.18（build 20）是旧名称下的首个公开安装包，并非本次正式版。保留旧 [AIQuotaBar DMG 链接](https://github.com/jixuan-skylake/AIQuotaBar/releases/latest/download/AIQuotaBar-macOS-arm64.dmg) 和 [旧 Releases 入口](https://github.com/jixuan-skylake/AIQuotaBar/releases/latest) 作为历史链接；下载本版请走上面的版本页。

## 数据来源

| 显示内容 | 来源与边界 |
| --- | --- |
| Codex 订阅额度 | 使用本机 Codex App Server，采用客户端已有登录；按来源返回的字段显示。安装版需要在 `/opt/homebrew/bin/node` 或 `/usr/local/bin/node` 找到可执行的 Node.js 才能查询订阅额度；两处都找不到时该查询不可用，但不影响 Codex 本机历史 Token 趋势。额度、Credits 和本机 Token 用量不是同一个数。 |
| Claude Code 订阅额度 | 默认读取用户已经启用的本机状态栏被动上报：接收时间不等于服务器刷新时间，读数保留到该额度窗口的重置时刻；同时开着多个终端时取同一周期内消耗最深的一份，出现两个不同账号的周期时显示不可用。可在「设置 → 额度来源」勾选「后台主动刷新 Claude 额度」（默认关闭）：复用 Claude Code 在本机的登录，约每 5 分钟向 Claude 官方查询一次，受限时沿用上次读数；使用第三方网关时自动跳过。 |
| Antigravity 额度 | 可通过兼容的官方本机 CLI 读取；以实际返回的分组和窗口为准。 |
| Kimi Code 额度 | 在「设置 → Kimi Code / DSH」点「查找 CLI」，核对检测到的 Node 和 Kimi Code 路径，再主动选择「信任并读取」。当前仅支持官方 npm Kimi Code CLI 2.8.1，要求原生 Node 22.19.0 或更新版本。应用不替你安装或登录，不凭本机校验证明下载来源，也不读取 Kimi Work 会员积分。 |
| DeepSeek Harness 钱包预览 | 仅支持通过校验的 DeepSeek Harness 桌面版 `0.2.2-rc.5`（build 同为 `0.2.2-rc.5`）。按应用指引手动安装扩展，再在 DSH 中手动运行 `/tokenviewer-wallet` 生成本机凭条；TokenViewer 显示未过期凭条，15 分钟后不再显示。不会以后台请求代替操作，也不是 DeepSeek API Key 钱包或 Token 用量。 |

常规额度刷新不需要打开 Chrome，不会自动读取或刷新网页。仍可自行查看官方网页：[Codex 用量](https://chatgpt.com/settings/usage?tab=overview)（[旧入口](https://chatgpt.com/codex/cloud/settings/analytics)）、[Claude 用量](https://claude.ai/new#settings/usage)（[旧入口](https://claude.ai/settings/usage)）。

### 本机用量趋势

- 菜单「用量趋势」按 Agent 和本机日历日显示 **7 天或 30 天**，可点选日期查看明细。Claude Code、Codex 与 Antigravity 本机趋势需分别手动启用。
- Claude Code 仅统计可读的本机助手用量记录；Codex 仅统计符合当前读取契约的本机活动 rollout 完成响应记录（`0.171.0-alpha.13` 格式）。该 Codex 格式不提供模型字段，不猜测模型。
- Antigravity 仅统计 `~/.gemini/antigravity/brain` 下每个会话原始步骤记录中已完成的模型回复与上下文压缩请求，不读取同目录的完整副本、步骤输出或沙箱文件。上下文压缩请求未标注模型时，按「未标注模型」显示。
- 不把账户统计、旧版累计计数、订阅额度、Kimi Work 积分或 DSH 钱包放进趋势。未读到记录不等于零，也不代表完整覆盖网页、托管任务或其他设备。
- 趋势解析在本机进行，保留统计所需的用量元数据，不保存聊天正文。调用官方本机客户端时，客户端可能自行联网；手动检查更新会访问 GitHub，因此「本机数据源」不等于整个工具完全离线。

## 从源码构建

需要 macOS、Xcode 命令行工具；运行完整测试还需要 Node.js。以下是本机构建入口，不是 GitHub 发布流程：

```sh
make app      # 构建应用
make test     # 本地构建、签名校验及合成回归
```

默认构建目录为 `/tmp/AIQuotaBar-build`，源码构建的应用包仍名为 `AIQuotaBar.app`，显示名为 TokenViewer。历史发布流程见 [RELEASING.md](RELEASING.md)。

## 免责声明

TokenViewer 是非官方第三方工具，不隶属于 OpenAI、Anthropic、Google、Moonshot AI 或 DeepSeek，也未获得其背书。额度、用量及余额仅供参考，请以相应客户端为准。

## 许可证

[MIT](LICENSE) © 2026 jixuan-skylake
