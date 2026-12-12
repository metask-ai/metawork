# MetaWork macOS 分发

> 状态：macOS 本地签名、Developer ID、DMG、公证和发布验证的 source of truth

本文定义 macOS 平台使用的两套签名身份。Apple Development 只保证本机构建在重新签名后仍有稳定 `TeamIdentifier`，从而维持 Account Keychain 身份；它不是分发身份。`npm run package:macos` 使用独立的 `Developer ID Application` identity，按显式架构选择生成经过签名、公证和验证的 DMG，以及包含已 staple 应用的更新 ZIP；ZIP 的发布与签名入口见[发布流程](release.md#macos-应用内更新)。

开发和打包签名彼此独立：跨平台 `scripts/dev.mjs` 独占 Apple Development 本地签名策略，setup 只复用该 owner；`scripts/package-macos.mjs` 选择 Developer ID、准备打包输入并验证 SDK 产物。正式分发不能在 identity 缺失或歧义时回退到开发证书、自签名或 ad-hoc 签名。

打包读取 `app.zon` 中的 Bundle ID 与 executable name，当前分别是 `com.metask.metawork.dev` 和 `metawork`；本地开发签名使用身份表派生的开发 id（正式版 id `com.metask.metawork` 加 `.dev`，见[高层架构](architecture.md#7-release-与合同-identity)），切换到正式版身份之前两者相同。`app.zon` 是跨平台产品 identity 与 release version 的唯一真源，Application 通过 `src/app/identity.zig` 消费同一个 Native SDK manifest module。Account 在所有平台使用同一 persistence 合同：`com.metask.metawork.dev.account` secure service 只保存 refresh token；模型选择由 Models 的 `models.json` 独立持久化。开发构建不迁移旧开发命名空间与 retired Models 文件，也不 fallback；正式版构建第一次启动时把切换以前的正式版留下的数据根和凭据迁到正式版身份，见[过渡兼容](transition-compatibility.md#正式版身份迁移)。

## 本地签名（非分发）

MetaWork 的真实 Account 开发流程使用 Apple 签发、带稳定 `TeamIdentifier` 的 `Apple Development` Code Signing identity。它只解决同一台开发机上重新构建后的 macOS Keychain 身份稳定性，不用于向测试人员或用户分发应用。

自签名证书不是可接受的替代品。真实复验证明，即使自签名证书和 designated requirement 保持不变，签名报告仍是 `TeamIdentifier=not set`；Keychain partition 会继续绑定随构建变化的 CDHash，用户选择“始终允许”后，下一次构建仍可能再次弹出授权框。

### 一次性平台准备

免费 Apple Account 可以通过兼容当前 macOS 的 Xcode 创建 Personal Team 开发证书：

1. 打开 Xcode → Settings → Accounts；
2. 登录 Apple Account；
3. 选择 Personal Team，打开 Manage Certificates；
4. 新增 `Apple Development` certificate。

付费 Apple Developer Program 账号也可以通过开发者网站创建证书并将证书与对应 private key 导入登录钥匙串。无论采用哪种方式，MetaWork 都不会生成、撤销或删除 Apple Development identity。

确认登录钥匙串中存在有效 identity：

```bash
security find-identity -v -p codesigning ~/Library/Keychains/login.keychain-db
```

如果 Xcode 已创建证书与 private key，但上面的命令仍没有列出 Apple Development identity，通常是 WWDR G3 中间证书缺失。setup 会优先跟随 `xcode-select -p` 当前选择的 Xcode，并以标准位置 `/Applications/Xcode.app` 作为 fallback，导入 Xcode 自带的 Apple 官方 G3 中间证书；它不会设置自定义 trust。两个位置都不可用时，先从 [Apple PKI](https://www.apple.com/certificateauthority/)手动安装 `Worldwide Developer Relations - G3`。

### 项目一次性选择

执行：

```bash
node scripts/setup-macos-local-signing.mjs setup
```

如果存在多个 Apple Development identity，命令会 fail closed。将 `security find-identity` 输出中的 40 位 fingerprint 显式传入：

```bash
node scripts/setup-macos-local-signing.mjs setup 0123456789ABCDEF0123456789ABCDEF01234567
```

setup 只做以下操作：

- 选择一个精确 fingerprint；
- 签名并验证安全临时探针；
- 从探针的 `codesign` 报告读取真实 `TeamIdentifier`，绝不从证书显示名称末尾的括号推断；
- 把 fingerprint、证书名称和 Team ID 写入被 Git 忽略且权限为 `0600` 的 `.metawork-local-signing.json`。

临时探针位于权限受限的系统临时目录，成功、失败或收到终止信号都会清理。macOS 如果询问 `/usr/bin/codesign` 使用 private key，完成一次授权即可。

清除项目的本机选择使用：

```bash
node scripts/setup-macos-local-signing.mjs clear
```

该命令不会修改或删除钥匙串中的 Apple Development identity。

### 开发入口

```bash
npm run dev
```

macOS `dev` 以身份表派生的开发 id（`scripts/package-metadata.mjs` 从 `src/app/identity.zig` 读出）作为 identifier，确认本机已选择的 identity 仍然有效；Renderer 静态资源和 Debug Host 从构建输出开始使用本次独立目录，再对最终运行位置的 executable 写入 canonical designated requirement。验证阶段必须精确读回该 requirement，并由系统 requirement engine 独立复核 identifier、Apple anchor、Team 与所选 Apple Development certificate。开发入口直接启动这组成套产物，不启动 Vite，也不继承前端 URL/HMR 覆盖；进程存活期间资源不被后续构建覆盖。默认开发循环是正常退出后重新构建启动。

开发启动要求取得新 primary；已有同身份实例占用时明确失败，不把激活旧窗口算作新构建成功。普通产品重复打开的单实例激活语义保持不变。开发脚本只管理自己的子进程，正常退出后清理本次目录；异常退出不能证明全部后代已停止时保留目录，不能仅凭原进程组消失就删除资源。构建、部署或签名失败不能回退上次产物。Office、archive、Skill 开发配置和 credential namespace 保持原 owner 的既有规则。

取消开发启动时先请求自有子进程退出；宽限期后仍存活时，仅终止其自有进程组并等待关闭，不能无限等待不响应退出信号的进程。该兜底不改变异常输出目录的保留规则，也不能用于停止其他实例。

## 凭据准备

先在 Xcode 的 Team `Manage Certificates` 中创建 `Developer ID Application`，并确认登录钥匙串同时持有证书和 private key：

```bash
security find-identity -v -p codesigning ~/Library/Keychains/login.keychain-db
```

为同一 Team 的 Apple ID 生成 app-specific password，并以安全交互提示一次性写入本机钥匙串；不得把 password 放在命令参数、环境文件或仓库中：

```bash
xcrun notarytool store-credentials "metawork-notary" \
  --apple-id "<Apple ID>" \
  --team-id "<Team ID>" \
  --validate
```

不提供 `--password` 时 `notarytool` 才会使用安全提示。

## 正式 DMG

正式打包前，签名账户须已登录，登录钥匙串须已解锁。脚本在构建前检查钥匙串的锁定状态，并确认其中恰好有一个有效的 `Developer ID Application` 签名身份。从 Native SDK fork.8 起，SDK 直接写入 `.DS_Store`，制作 DMG 无需 Finder。在版本标签对应的工作树中运行以下命令，首次打包时先准备布局验证器的依赖。

```bash
set -e
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
python3 -m venv .native/dmg-layout
.native/dmg-layout/bin/pip install -r packaging/macos/dmg-layout-requirements.lock
npm ci
npm run deps:target -- x86_64-macos
npm run package:macos
```

以上命令用于 arm64 发布机。宿主工具和 arm64 平台包使用根目录的安装；Intel 构建使用独立 npm 目录中的 x64 平台包。

不带参数的 `package:macos` 等价于 `all`，按 arm64、x64 的固定顺序分别完成完整签名与公证，并输出两个 DMG。只构建一个架构时显式执行：

```bash
npm run package:macos -- arm64
npm run package:macos -- x64
npm run package:macos -- all
```

`arm64`、`x64` 与 `all` 是唯一有效选择；缺少所选 target 的 npm 平台包时在访问签名 identity 前明确失败。打包参数选择发布架构。

## CI 的 ad hoc 验证

`package:macos` 默认 `--signing required`：正式发版命令不变，缺少 Developer ID identity 时仍然明确失败。没有证书的机器显式要求未签名模式：

```bash
npm run package:macos -- arm64 --signing none
```

该入口向 SDK 传 `--signing adhoc`，在没有分发凭据的 CI 上验证应用、rg 的签名、架构、主程序 section、最低系统、图标、Renderer 和声明的资源字节。输出只供验证。正式路径才使用钥匙串、归档、公证及 Gatekeeper。

DMG 是拖放式分发，不提供能代替用户退出旧 Host 的安装器事务。第一次部署具备单实例能力的版本时，测试者或用户必须先显式退出仍在运行的旧 MetaWork，再替换 `/Applications` 中的 `.app`；旧 Host 尚未持有数据目录 lease，也不理解新的启动转交协议，因此这一代际边界不具备并行运行或双写保护。完成首次切换后，同一 artifact 与数据目录的兼容版本由应用自身执行单实例转交。

### 正式产物的验证与恢复

打包前检查全部所选 target 的锁定 AgentCore 包，按架构逐字节暂存并核验 rg 和许可证，按现有 UTF-8 `trim()` 规则暂存更新公钥。检查 Icon Composer 结构、源 PNG 和 Xcode actool build 允许清单（`scripts/macos-icon-preflight.mjs`，这是 MetaWork 自己的打包检查，不是 Native SDK 兼容能力）。SDK 用 actool 编译图标；更新允许清单前须复核多尺寸渲染。主程序 ReleaseSafe 构建开启自动更新检查，打包器记录原始 Mach-O 的所有 file-backed section。macOS 最低系统由 `app.zon` 声明，开发版和正式版均要求 macOS 13.0。打包时核验 Info.plist 的 `LSMinimumSystemVersion` 和主程序的 Mach-O minos 均为 13.0。

SDK 从 `app.zon` 读取 Icon Composer 源和仅供 macOS 打包的 rg、许可证、公钥与托盘 PNG。每个架构只调用一次 SDK packager，以唯一 Developer ID Application 证书的 SHA-1 指纹签名。SDK 依次签署内嵌 rg 和 app，将 app 提交公证并 staple，再制作、签署、公证和 staple DMG。每架构一轮最多两次提交。签名后的应用内容只读。脚本立即将 SDK 的 DMG 改为含架构的文件名，并从同一份已 staple 的 app 用 ditto 生成更新 ZIP。

打包后核验 Developer ID leaf、Team ID、Apple anchor、hardened runtime、可信时间戳、主程序和 rg 的标识及单一目标架构。主程序所有 file-backed section 的地址、文件偏移、长度和字节必须与构建输出相同，load command 不得与 section 重叠。在本地 app 及最终 DMG 内复核这些条件、最低系统和 plist 身份字段，核对 Renderer 集合与摘要、AppIcon 产物、托盘、许可证和更新公钥。应用通过 Renderer 携带仓库根目录的 [MIT 许可证](../LICENSE)。

验证最终 DMG 的签名、票据、Gatekeeper 与 hdiutil 校验和，然后只读挂载。根目录条目必须恰好为 `.DS_Store`、`.background`、`MetaWork.app` 和精确指向 `/Applications` 的符号链接。读取卷中持久化的 Finder 窗口、图标视图、背景和两项坐标。解开 ZIP，与 DMG 内应用逐项比较文件类型、模式、链接目标、普通文件及资源叉字节；两份 app 都须通过 staple 与 Gatekeeper 校验。

**全部校验通过后才能上传和发布。** 成功时输出带架构名的 DMG、ZIP 和各自的 SHA-256，然后才开始下一个架构。失败时整个命令返回非零；已经完成的前序架构独立有效。SDK 的 notarytool 等待没有脚本设置的两小时上限。失败后记录阶段及已有 submission ID，用原 ID 查询结果以便诊断。可恢复的网络或时间戳故障仅重新运行失败架构的完整 `npm run package:macos -- arm64` 或 `-- x64`；凭据、输入、公证拒绝或验证失败先处理原因。签名机锁屏后若找不到 `metawork-notary`，在本机恢复钥匙串访问再重试。

现有 development Bundle ID `com.metask.metawork.dev` 及其数据和 credential namespace 保持不变；DMG 是只读拖拽分发容器，不是带安装逻辑的 PKG，不执行自动替换或安装。打包入口显式开启 `automatic-update-check`，并在签名、公证前将同一份 feed 公钥写入应用的 `Contents/Resources/native-update.keys`。本版暂时关闭 SDK 更新引擎。重新启用后，SDK runner 才会从分发配置取得 stable/beta HTTPS feed 和公钥；届时测试同事退出主实例后，可用 `METAWORK_UPDATE_CHANNEL=beta /path/to/MetaWork.app/Contents/MacOS/metawork` 启动，切回时指定 `stable`。隔离演练可设置 SDK 的 `NATIVE_SDK_UPDATES_FEED_URL` 指向回环服务，并用临时测试公钥构建测试应用。应用内版本提醒与浏览器下载遵循[Product 架构](product-architecture.md#28-版本提醒与下载交接)，不构成 DMG 安装事务。`.dev` identity 仍是当前产品 Bundle ID，不因产物改为 DMG 而自动升级成独立 production channel。

普通 `check`、`test`、Debug/Release build、Windows baseline 和 automation 不依赖 Apple Development、Developer ID 或 notary credential，也不访问真实 Keychain。

跨平台标签、CI 打包、正式产物上传和更新清单发布见[发布流程](release.md)。

## Office Skill 与私有依赖

Office 能力由[产品需求](requirements.md#53-task)拥有，跨平台准备、执行和故障恢复只由 [Product Skill 合同](product-architecture.md#内置-office-skill)定义。主包携带压缩 Skill、固定入口与锁定输入，不携带 Python、Node 或文档库；Application 资源发布仍属于自有数据根，macOS 排他发布只经[已登记窄 seam](architecture.md#35-native-sdk)。

macOS 的固定 Python 来源为 Astral `python-build-standalone` 的标准 GIL `install_only` 发行包，Node 来源为官方 Darwin archive；arm64 与 x64 分别锁定输入和原生 wheel，不查询 latest、不安装 uv、不消费系统解释器或 Homebrew fallback。固定发行摘要在解包和执行前完整核验；发行归档接受检查须覆盖相对链接、执行位、可搬移性及系统基线，系统 tar 可保留受信任固定发行所需内部链接。这不降低用户附件的有界归档规则。解释器、原生扩展和其动态依赖的最低系统不能高于应用从 canonical Core 派生的基线。

固定 Shell 入口只使用基线系统已有的绝对工具路径；缺少工具明确失败，不静默切换来源或能力。包管理器保留既有用户网络配置，私有安装目标、哈希和禁用安装脚本等参数固定，不修改全局 PATH、用户配置或系统安装位置。Apple Development 的开发执行不能替代 Developer ID 应用/DMG 的运行验收；正式产物须实际验证私有解释器和 wheel 扩展可执行，不删除 quarantine、关闭校验或临时重签第三方 artifact 取得通过。两个架构、最低系统、当前系统与正式分发证据分别记录于[验证规范](validation.md#office-skill-与私有环境验证)；尚缺证据的目标不得报告正式分发通过。
