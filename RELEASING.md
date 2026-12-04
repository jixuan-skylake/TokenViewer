# 发布流程（维护者）

这份流程只针对 **GitHub Releases 公开发布**，不经 Mac App Store。它刻意是手动的：没有任何一步会自动发布未经审核的代码。

## 不变约定

- **固定资产名** `AIQuotaBar-macOS-arm64.dmg`。保留旧资产名以兼容既有下载链接；DMG 内拖拽安装的应用名是 `TokenViewer.app`。
- **保留旧 Release**。不删除、不改写历史 Release 与资产；老版本的下载链接应当继续可用。
- **版本号四处必须一致**：`Info.plist` 的 `CFBundleShortVersionString`、`Sources/AIQuotaBar/main.swift` 的 `appVersion`、`CHANGELOG.md` 最新条目、以及 git tag（`v` + 版本号）。`CFBundleVersion`（build 号）每次公开发布都要递增。`Tests/release_check_test.sh` 会检查前三项；tag 由发布者负责对上。
- **只发布 Apple Silicon（arm64）**，最低 macOS 13.0。要改架构或最低系统，先改 `Scripts/build-release.sh` 里的常量和 `Info.plist`，让回归测试把它们重新钉住，并在 CHANGELOG 的「已知限制」里写清楚。
- **分开演练与正式发布。** `Scripts/build-release.sh` 固定 ad-hoc 签名，不做 Apple 公证，不使用调用环境中的 `CODESIGN_IDENTITY`；它只用于本地打包与校验演练。GitHub 平台本身不要求公证，但 TokenViewer v1.0.0 的正式发布只允许上传本页所列的 Developer ID 已签名、Apple 已接受且已附票的准确资产。

## 步骤

### 1. 准备

```zsh
make test                      # 本地确定性测试
./Tests/install_check_test.sh  # 安装脚本校验回归
./Tests/release_check_test.sh  # 打包边界回归
```

更新 `CHANGELOG.md`：新增一节，写明 **新增 / 修复 / 已知限制**。如果版本号要变，同时改 `Info.plist`（`CFBundleShortVersionString` 与 `CFBundleVersion`）和 `main.swift` 的 `appVersion`。

备好 Apple Silicon 构建机、Xcode 命令行工具和供 `make test` 使用的 Node.js。另备一个可执行 Python 的**绝对路径**，其环境已安装 `ds-store==1.3.3` 和可导入的 `mac_alias`（`mac-alias`）。演练脚本通过 `--layout-python` 接收该路径，在打包时验证导入和 `ds-store` 版本；不会下载依赖。

审核并提交 `Scripts/release-bundle.manifest`。它是**批准的精确 bundle 清单**，不是从当次构建产物自动生成的：每行以 `D|` 或 `F|` 声明相对于 app 根的目录或普通文件，包含目录、资源、可执行文件和签名资源。不接受空行、重复路径或符号链接。演练脚本要求工作树清单与记录提交内的清单一致，并逐项比对实际 bundle，不能放行缺项或额外文件。

### 2. 评审后合并

开 PR，等 CI 绿。**CI 通过不等于可以发布** —— 代码要经过人工评审才合并。不要用管理员权限绕过保护或跳过检查。

### 3. ad-hoc 本地校验演练

从已审核的干净提交演练。以下脚本入口只验证打包边界；即使所有检查通过，也不会产出可上传的正式包：

```zsh
git switch main && git pull --ff-only
git status --porcelain        # 必须为空
./Scripts/build-release.sh --check
./Scripts/build-release.sh --layout-python /absolute/path/to/python \
  --output /absolute/path/to/private-rehearsal-output
```

`--check` 只做基础前置校验，不构建、不打包、不挂载、不写产物。即使尚无批准清单也可能通过，不代表实际打包的清单或布局依赖已经验证。当前演练构建入口只接受 `1.0.0` 的干净提交。

产物在指定的独立演练输出目录；不指定时默认 `dist/`（已被 `.gitignore` 忽略）。以下三项**只用于本地演练，不得上传到 Release**：

- `AIQuotaBar-macOS-arm64.dmg`
- `SHA256SUMS`
- `AIQuotaBar-macOS-arm64.build-info.txt` —— 来源证据（提交、架构、`minos`、签名方式、版本、只读挂载的完整载荷清单及普通文件 SHA256）。**只留在本地**，不随 Release 上传。

脚本自己会做：钉死 `arm64-apple-macos13.0`、把签名身份固定为 ad-hoc、用 `make test` 构建并测试、从 Mach-O 的 load commands 核实架构与 `minos`、组装 bundle、ad-hoc 重签并严格核实签名形态（`Signature=adhoc`、无 `Authority`、无 `TeamIdentifier`），再按批准清单检查完整 bundle。

Finder 载荷包含 `TokenViewer.app`、指向 `/Applications` 的 `Applications` 符号链接、`INSTALL.txt`、`.installer-guide.png` 和 `.DS_Store`。脚本在可写 HFS+ 镜像上生成背景别名和布局，确认除新增的 `.DS_Store` 外与原载荷一致，再转成压缩 UDZO。随后执行 `hdiutil verify`，只读挂载并逐项比对布局卷的完整路径集合、类型、普通文件 SHA256 和符号链接目标（包含 Finder 布局文件；系统卷元数据仅排除 `.fseventsd` 与 `.Trashes` 两个目录）。挂载后再次严格验签，并从 `TokenViewer.app/Contents/MacOS/AIQuotaBar` 跑 `--version` 与 `--self-test`；不启动 GUI。

关于失败与覆盖：

- **DMG 先在独立临时目录里生成并完成全部校验，只有全部通过才会搬进输出目录。** 任何一步不过就中止，输出目录里不会留下未经验证的半成品包。
- **失败时临时目录会被保留**（路径会打印在 stderr 里），构建日志与 manifest diff 都在里面，便于排查；确认之后请自行移除。成功时它会被自动删除。
- **产物永不覆盖。** 三个输出叶子（DMG、`SHA256SUMS`、来源证据）任何一个已经存在，或者是符号链接 / 目录 / 特殊文件，脚本都会直接拒绝 —— 符号链接尤其危险，写入会落到它指向的地方，所以刻意没有提供任何 `--force` 来绕过。要重新打包请先移走旧产物，或用 `--output` 指向一个新的空目录。
- **落地用独占创建，而不是 `mv`。** 每个叶子都以 `O_CREAT|O_EXCL` 打开后写入，再按 SHA256 回验。这一步不是「先检查再移动」：即使在最后一次检查之后、真正写入之前，叶子上冒出了文件、目录或指向目录的符号链接，提交也会直接失败，不会覆盖、也不会把产物写进链接指向的目录。（普通 `mv` 甚至 `mv -n` 都挡不住「目标是目录符号链接」这一种 —— 它们会把目标当容器，把文件塞进去。）
- **「原子」的确切范围要说清楚。** 原子的是**独占创建那一步**：那个路径要么由本次新建，要么直接失败。**文件内容的复制过程不是原子的**，所以在写入过程中去读那个文件，可能看到不完整的中间状态；也不要把「产物已出现」当成「产物已写完并核验过」。源摘要失败、写入失败、目标摘要执行失败、摘要不匹配这四种情况都会以退出码 70 终止，并删掉本次自己创建的那个半成品文件 —— 只删本次创建的，绝不删既存文件或链接。
- **异常终止与外部替换是已知边界。** 进程被 `SIGKILL` 或机器断电时 trap 不会运行，已创建但没写完的文件**不会**被自动清理；这种情况请把输出目录视为不可信，自行清掉后重新打包。如果外部在创建之后把那个路径换成了别的东西，脚本只能删除该路径上的目录项（`rm` 不跟随符号链接），无法分辨它还是不是自己写的那个文件。
- **跨卷输出是支持的。** 落地是通过文件描述符复制而不是 `rename(2)`，所以输出目录与临时目录不在同一个卷上也能正常工作，且上面那些拒绝规则同样生效。
- **三个文件不是一个整体事务。** 每个叶子单独是原子的；如果中间某一个失败，脚本会把本次已经落地的那几个回滚删掉，所以输出目录里不会留下「只写了一两个」的半套产物。但它不提供「要么三个全有、要么一个都没有」那种数据库级事务保证 —— 失败后请以 stderr 里的回滚提示为准，并重新打包。

另外，脚本要求源码来自**真实的 Git 仓库顶层且有有效 HEAD**：不在仓库里、没有提交、从子目录运行、或 `git status` 查询失败，都会直接拒绝 —— 查不到来源绝不会被降级成「clean」。`--allow-dirty` **仅用于 `--check` 诊断**，不允许实际打包，也不放宽「没有有效来源」。

核对演练 `build-info` 里的 `source-commit` 等于本轮审核采用的提交，且 `worktree-state` 是 `clean`。演练包的 SHA256 和 `build-info` 不可用于正式包。

### 4. Developer ID 正式候选与验收

已验收的 v1.0.0（build 50）正式候选是 **`AIQuotaBar-macOS-arm64.dmg`**，Apple 公证状态为 Accepted，DMG 已附票，最终 SHA-256 为：

```text
8202f635d8e63844aacd48d0d497d549cd692c8601483ad9d10ea1628866f4cc
```

只读核对这个已冻结的文件及其最终 `SHA256SUMS`，不要为更新仓库外置文档而重建、重签或重新附票。保留实际构建提交、已审核发布源码与候选的对应记录；后续只改不入包的文档不改变 DMG 的构建来源。

正式候选的生产和验收顺序如下，**不走第 3 节的打包脚本**：

1. **构建。** 从已审核的干净源码记录实际构建提交。在 Apple Silicon 上将 `BUILD_DIR` 和 `DIST_DIR` 指向独占私有目录，用 `make test` 构建和自检，显式设 `MACOS_ARCH=arm64 MACOS_MIN_VERSION=13.0 CODESIGN_IDENTITY=-`。此时的 ad-hoc 封签仅用于构建自检，不是分发签名。
2. **校验私有 staging。** 将构建包复制为独立的 `TokenViewer.app`，核对完整路径与类型清单、资源字节、Mach-O 清单、arm64、`minos` 和版本/build。使用提交内的批准 bundle 清单，不从当前产物自动放行额外文件。
3. **签 App。** 用所有者批准的 Developer ID Application 身份和预期团队签名。有嵌套代码时先签内层，再签 App，启用 Hardened Runtime 和安全时间戳。严格验签、核团队及运行时标志，并在该签名候选上跑合成自检；不使用 `--deep` 代替逐层签名。
4. **制作并签 DMG。** 用同一签名后的 App 组装 Finder 布局、`Applications` 链接与正确的安装说明，不再重建或 ad-hoc 重签 App。只读挂载确认 bundle 与受控 staging 一致，再用获批身份签最终布局的 DMG。
5. **获得 Apple Accepted，再附票。** 经所有者批准提交准确的已签 DMG，使用其已配置的本机 notarytool profile，等待并核对 Apple 返回的 **Accepted**，保留提交回执并审查问题或警告。Accepted 后才对同一 DMG 执行 `xcrun stapler staple`、`xcrun stapler validate`。提交成功不等于 Accepted；Accepted 不等于已附票。不要在命令或公开文档中放入凭据。
6. **校验最终字节，再生成发布 SHA。** 附票后执行 `hdiutil verify`、严格签名验证、票据验证与 Gatekeeper 评估；只读挂载逐项核对 Finder 布局、bundle 完整字节及链接，并确认挂载 App 的签名、版本和合成自检。所有文件变更结束且复核通过后，才生成正式 `SHA256SUMS` 并独立回验。之后不得修改 DMG；任何字节变化都不能沿用原 SHA 或原验收。

### 5. 打 tag，发 draft，回验后公开

只有获准发布时才创建 `v1.0.0` tag，精确指向审核并合并的公开发布提交。已冻结的正式 DMG 不因 tag 或外置文档变更而重新打包。

先建 **draft** Release，上传第 4 节的**已公证、已附票**的 `AIQuotaBar-macOS-arm64.dmg` 和为它生成的正式 `SHA256SUMS`。不要上传同名 ad-hoc 演练包、演练校验清单或本地来源证据。发布说明以正式候选和 [用户指南](docs/USER-GUIDE.md) 为准。

上传时不要覆盖已存在的 Release 或资产。公开前，从**同一个 GitHub draft** 把 DMG 和 `SHA256SUMS` 都下载到一个独立空目录，不要混入本地原件。进入该目录回验；第一条命令的绝对路径替换为独立保留的正式清单位置：

```zsh
cmp /absolute/path/to/frozen-candidate/SHA256SUMS SHA256SUMS
shasum -a 256 -c SHA256SUMS
hdiutil verify AIQuotaBar-macOS-arm64.dmg
xcrun stapler validate AIQuotaBar-macOS-arm64.dmg
```

任一命令失败即停止，不能公开。下载的清单必须与冻结原件逐字节一致，DMG 的字节数和 SHA256 必须与独立留存的正式候选记录及第 4 节的 SHA 一致。确认无误并获准公开后，才把 Release 从 draft 改为公开并设为 latest。

### 6. 公开之后

在 [TokenViewer Releases](https://github.com/jixuan-skylake/TokenViewer/releases) 核对公开的 `v1.0.0`；用无需登录的下载链接确认 DMG 和 `SHA256SUMS` 均可取得，并按第 5 节核对下载内容。确认应用内手动检查更新指向同一个公开版本。保留下列历史入口，不用新产物覆写历史资产：

- 旧 Release 页面：`https://github.com/jixuan-skylake/AIQuotaBar/releases/latest`
- 旧直链：`https://github.com/jixuan-skylake/AIQuotaBar/releases/latest/download/AIQuotaBar-macOS-arm64.dmg`

README 的版本链接应指向经校验的正式版。

## 不要做的事

- 不要让 CI 自动创建 Release 或上传资产。CI 只跑测试，仓库权限保持只读，不需要任何 secret。
- 不要发布未经评审合并的代码，也不要用本地未提交的改动直接打包发布。
- 不要声称已通过 Apple 公证、Gatekeeper 不再提示、Intel 已验证，或已在 macOS 13 真机上测过 —— 除非确实做了并且有证据。deployment target 检查不等于真机兼容测试。
- 不要在 Release 说明、tag 或 commit 里写内部评审过程、本机路径或任何真实账号用量。
