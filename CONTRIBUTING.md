# 贡献指南

欢迎 issue 和 pull request。这是一个小项目，流程尽量简单。

## 开发环境

应用的 macOS 部署目标为 13.0。需要 Xcode 命令行工具（如 `swiftc`、`codesign`、`iconutil`）及供完整测试使用的 Node.js。正式 DMG 的独立 Finder 布局依赖见 [RELEASING.md](RELEASING.md)。

```zsh
make test
```

`make test` 必须通过才提 PR。测试使用仓库内的合成输入、进程私有临时目录及合成回环服务；不要求真实账户或 Chrome 自动化权限，不采集真实会话内容、用量或凭据，也不请求供应商。部分自检可只读少量非秘密界面偏好来选择断言分支。`--self-test` 结束时打印断言通过 / 失败计数。

改动 `Scripts/install-launch-agent.sh` 时还要跑 `./Tests/install_check_test.sh`（只调用 `--check`，不执行真实安装）；若改打包边界，还要跑 `./Tests/release_check_test.sh`。CI 将这两项和 `make test` 分开运行。打包边界回归使用合成目录，不等同于正式 DMG、真实 Finder 布局或安装验证。

`make benchmark`、`make snapshot` 和 `--local-quota-diagnostics` 可能读取本机数据或调用已安装的本机客户端，**不在** `make test` 里。只在使用者明确授权后单独运行，不要加进 CI 或附上真实输出。

## 改解析规则时

本机接入和用量趋势请用合成用例验证：覆盖缺值、过期、错来源、重放、截断和资源上限；缺值不借用相邻指标，也不补零。不要从真实日志、会话或账户抄录 fixture。

**历史 Chrome 路径：** 旧版本曾要求 Chrome 的 Apple Events JavaScript 开关及 macOS 自动化授权；它们不是当前版本的设置或测试前提。常规额度采集不再读取 Chrome，旧浏览器诊断入口也已停用，但历史解析器、传输实现及 `Sources/AIQuotaBar/ChromeSelfTests.swift` 中的合成测试仍在源码中。维护这些历史用例时，只用合成文本，并保持解析器和就绪探针的断言一致。

## 提交前请确认

- 不包含任何真实账号数据：用量数字、重置时间、session id、绝对的个人目录路径、API Key、cookie、token。
- 不包含截图里的个人信息。
- 不提交 `build/`、`dist/`、本机 `config.json` 或统计缓存（`.gitignore` 已覆盖，但请再看一眼 `git status`）。
- commit message 用一句话说清改了什么。

## 代码风格

跟着现有代码走：四空格缩进，注释用中文，只注释不自明的边界条件和契约。不引入新依赖。

## 报告安全问题

请不要开公开 issue，见 [SECURITY.md](SECURITY.md)。
