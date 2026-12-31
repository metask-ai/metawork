# 过渡兼容

> 状态：过渡兼容的范围、隔离、登记与删除规则，以及现有每一项的登记与删除条件的 source of truth

本文定义为让旧版本用户平滑升级而保留的代码怎样隔离、登记和删除，并登记仓库中现有的每一项。各项的行为仍由对应真源定义，例如安装器迁移归 [Windows 分发](windows-distribution.md)，历史导入归 [Product 架构](product-architecture.md#43-workbench-历史存储)；这些文档只链接到本文，登记事实和删除条件只写在本文。

## 范围

过渡兼容是只因旧的对外版本存在才需要的代码：

- 数据或身份迁移；
- 读取旧格式、旧位置、旧身份或旧协议，并转成当前形式；
- 一次性导入；
- 安装器识别、迁移或清理旧安装。

以下不是过渡兼容，不在本文登记：

- 损坏数据的恢复与隔离（quarantine、recovery）、保留无法解码的记录、只读打开含未知字段的数据，由各存储 owner 按[数据存储规范](data-storage.md)处理；
- 按 Storage 合同追加的 SQL 迁移。已应用的迁移记录必须是当前迁移序列的精确前缀，迁移属于常规的 schema 演进，不能删除；迁移之外为读取旧的非 SQL 格式而写的一次性步骤仍按本文登记；
- 同一安装包内 Renderer 与 Host 之间的 wire 兼容。两端总是一起发布，不需要兼容旧形状。

旧形式没有对外版本写出过，或写出的数据到不了新版本时，不需要兼容。这类读取路径属于 [AGENTS.md](../AGENTS.md) 所说的无要求的兼容层，可以删除，不登记。

## 规则

### 隔离

每一项集中在一个独立模块里，只有一个入口。旧身份、旧格式、旧文件名、旧协议常量这类字面量只出现在该模块及其测试中。architecture guard 登记该模块与这些字面量，拒绝它们出现在模块以外，并用违规样本证明 guard 生效。打包输入按同样的规则隔离在独立文件里。

模块的头部注释写明它对应的登记项和删除条件，与本文一致。

隔离和 guard 规则只约束新增的过渡兼容。现有条目的情况见[现有条目的已知情况](#现有条目的已知情况)。

### 登记

新增过渡兼容的变更同时在本文登记。每一项写明：

- **做什么**；
- **代码**：模块、入口、guard 条目和测试，写到文件和符号。行号由代码拥有，不写进本文；
- **owner**；
- **为什么需要**：旧形式由哪些对外版本写出，新形式从哪个版本开始；
- **删除条件**：用对外版本表达，例如「某版本之后再发出两个对外版本」。对外版本指经[发布流程](release.md)交付给用户的版本；
- **删除后旧版本用户怎么升级**：例如先升级到某个仍包含该项的中间版本，或会失去什么。

删除条件拿不准、需要用户决定时标「待定」，并写一句建议。

### 删除

删除条件满足只表示可以删除；真要删除之前，由用户再评估一次。评估后决定删除的，在同一个变更里删除模块、入口、guard 条目和测试，改写引用它的真源，并删除本文的登记项。CHANGELOG 写明升级路径的变化：哪些旧版本不能再直接升级、应先升级到哪个版本；同时写明删除后仍会留在用户机器上的文件、目录、注册表项或凭据。

### 长期规则

需要长期保留的有界兼容规则同样登记，标注「长期」，写明边界：接受什么、拒绝什么、为什么不会扩大。长期规则不写删除条件。

## 登记表

| 登记项 | 类型 | 服务的旧版本 |
| --- | --- | --- |
| [Inno 安装迁移](#inno-安装迁移) | 过渡 | Windows 0.1.2–0.3.4 |
| [历史库一次性导入](#历史库一次性导入) | 过渡 | 0.1.0–0.2.7 |
| [Metask 来源代次改写](#metask-来源代次改写) | 过渡 | 0.2.10–0.2.14 |
| [MCP 配置 schema 2 迁移](#mcp-配置-schema-2-迁移) | 过渡 | 0.1.0–0.2.10 |
| [MCP 配置 schema 3 迁移](#mcp-配置-schema-3-迁移) | 过渡 | 0.2.11 至 0.3.9 的前一个版本 |
| [定时任务计时边界补建](#定时任务计时边界补建) | 过渡 | 0.1.7–0.2.11 |
| [用户设置的一次性导入](#用户设置的一次性导入) | 过渡 | 0.1.0–0.3.7 |
| [交接草稿的一次性导入](#交接草稿的一次性导入)         | 过渡 | 0.3.0–0.3.7 |
| [草稿 schema 1 的读取](#草稿-schema-1-的读取) | 过渡 | 0.3.8–0.3.11 |
| [正式版身份迁移](#正式版身份迁移) | 过渡 | 0.1.0 至 0.3.9 的前一个版本 |
| [正式版身份：安装器退役旧安装](#正式版身份安装器退役旧安装) | 过渡 | Windows 0.3.5 至 0.3.9 的前一个版本 |
| [旧版本留下的程序目录](#旧版本留下的程序目录) | 过渡 | 0.2.7–0.3.8 |
| [小配置与消息缓存的新位置](#小配置与消息缓存的新位置) | 过渡 | 0.1.0–0.3.10 |
| [0.3.11 留下的成果副本](#0311-留下的成果副本) | 过渡 | 0.3.11 |
| [旧任务和旧计划的推理强度](#旧任务和旧计划的推理强度) | 过渡 | 0.3.7–0.3.11 |
| [为旧版发布浏览器清单](#为旧版发布浏览器清单) | 过渡 | 0.2.8–0.3.8 |
| [读取工具认旧路径](#读取工具认旧路径) | 长期 | macOS 0.1.0 至 0.3.9 的前一个版本 |
| [MCP 静态请求头旧值](#mcp-静态请求头旧值) | 长期 | 待核实 |
| [历史中位置未知的旧记录](#历史中位置未知的旧记录) | 长期 | 0.1.0–0.2.6 |
| [历史中的旧成果形状](#历史中的旧成果形状) | 长期 | 0.3.9 及之前 |
| [历史中的旧工具名 DeliverFile](#历史中的旧工具名-deliverfile) | 长期 | 0.3.9 及之前 |
| [定时任务旧间隔规则的编辑](#定时任务旧间隔规则的编辑) | 长期 | 0.1.0–0.2.11 |
| [共享之前的任务](#共享之前的任务) | 长期 | 打开共享会话的第一个版本之前的所有版本 |

### Inno 安装迁移

- **做什么**：NSIS 安装器找到当前用户的 Inno 安装时，预选旧目录，保护旧 WebView2 profile，运行 Inno 卸载程序，清理旧入口，再恢复桌面快捷方式和任务栏固定项。行为见 [Windows 分发](windows-distribution.md#现有-inno-用户)。
- **代码**：`packaging/windows/migration.ps1`；`packaging/windows/migration.nsh` 中的 `MetaWorkFindLegacy`、`MetaWorkSelectDirectory`、`NATIVE_HOOK_PREINSTALL`、`NATIVE_HOOK_POSTINSTALL`、`NATIVE_HOOK_POSTUNINSTALL` 及 `MW_INNO`、`MW_RECOVERY`。入口是 `app.zon` 的 `installer.hooks`。测试是 `scripts/ci/windows-migration.ps1` 的 Inno 场景，它下载并核验 0.3.4 安装器，默认目录迁移时另有一个别的应用的 WebView2 进程（替身）在运行；`scripts/ci/windows-migration-hooks.nsi` 检查钩子的 include 位置；`scripts/packaging-inno-migration.test.mjs` 在本机用替身进程测运行检查，分得清旧安装自己的 WebView2 和别的应用的。没有 guard。`migration.nsh` 把两个身份传给 `migration.ps1`：`-AppId` 是安装包的 app_id（从 `app.zon` 读出，旧 profile 复制到它的目录、日志也写在那里），`-InnoAppId` 是 Inno 时代的包运行时的身份（核对旧镜像、清理它的通知注册），借用[正式版身份：安装器退役旧安装](#正式版身份安装器退役旧安装)的 `MW_LEGACY_ID`。
- **owner**：Windows 分发。
- **为什么需要**：0.1.2–0.3.4 的 Windows 安装器是 Inno，0.3.5 起是 Native SDK 生成的 NSIS。
- **删除条件**：待定。在 0.4.0 删除；原先还规定「正式版身份切换先于 0.4.0 发布时，在切换的那个版本删除」，理由是免得为新身份重写钩子和脚本里写死的 `com.metask.metawork.dev`。现在它们不再写死身份，切换以后照样能用，这条理由已不成立。建议只按 0.4.0 删除，让 Inno 时代的用户也能直接升级到切换的版本。
- **删除后旧版本用户怎么升级**：先安装最后一个仍含迁移的版本，再升级。直接运行删除后的安装器不会识别 Inno 安装，会与它并存（推断）。旧目录下的 `bin\metawork.exe.WebView2` 备份和 `%LOCALAPPDATA%\<当时安装包的 app_id>\migration.log` 留在用户机器上；中断过的迁移留下的 `HKCU\Software\Metask\MetaWork\InnoMigration` 也不再被卸载程序清除。

### 历史库一次性导入

- **做什么**：正式 SQL 历史库不存在时，读取旧的 framed `workbench-history.store`，宽松解码后在同目录临时库中一次性发布为 `workbench-history.sqlite`，原文件原样保留。行为见 [Product 架构](product-architecture.md#43-workbench-历史存储)。
- **代码**：`src/app/history_store.zig` 中 `Store.load` 的导入分支、`publish` 对旧 store 的处理、`removeImport` 和 `hasSqlRecoveryEvidence`；framed 解码在 `src/product/task/persistence.zig` 的 `file_name`、`decodeRecovering`、`normalizeRecoveredDefaults`，以及只为导入记录存在的 `LegacyWorkspaceWire`、`TaskWire.lastLiveProfileRunId` 的回退、`approval_revision` 默认值和 `default_approval_mode`。入口是 `src/app/stores.zig` 对 `Store.load` 的调用。测试在 `history_store.zig` 和 `tests/product/history_schema_test.zig`。guard 禁止业务写入调用旧 store 的 commit 或 recover。
- **owner**：Application 拥有文件与导入发布，Product Control 拥有 framed 解码。
- **为什么需要**：0.1.0–0.2.7 用 framed store 保存历史，0.2.8 起用 SQLite。
- **删除条件**：在 0.4.0 删除，0.3.x 的最后一个版本作为中间版本。
- **删除后旧版本用户怎么升级**：0.2.7 及更早的用户先安装任一 0.2.8–0.3.x 版本并启动一次，再升级。直接升级时新版本找不到 SQL 库，会以空历史启动（推断）。`workbench/workbench-history.store` 及 `.bak` 留在用户机器上。

### Metask 来源代次改写

- **做什么**：旧版本在 `models.json` 里记了随机抽取的 Metask 来源代次，现在代次由账号 principal 派生。Models 启动时，先把定时任务绑定中的旧代次换成派生值，再改写 `models.json`。行为见 [Product 架构](product-architecture.md#21-models-aggregate-与-account-handoff)的 Models 一节和 [Scheduled Task](product-architecture.md#23-scheduled-task) 一节。
- **代码**：入口是 `src/product/control/runtime.zig` 的 `adoptMetaskSourceNoFail`，由 `startCustomProviders` 调用；`src/product/models/runtime.zig` 的 `pendingMetaskAdoption`、`adoptMetaskGeneration` 及 `persistMetaskSource` 对旧代次的判断；`src/product/schedule/runtime.zig` 的 `rebindSourceNoFail`。测试在这三个文件里。没有 guard。
- **owner**：Product Control，涉及 Models 和 Schedule aggregate。
- **为什么需要**：0.2.10–0.2.14 写入随机代次，0.3.0 起改为派生。
- **删除条件**：在 0.4.0 删除，0.3.x 的最后一个版本作为中间版本。
- **删除后旧版本用户怎么升级**：0.2.10–0.2.14 的用户先安装任一 0.3.x 并启动一次。直接升级时，仍绑定旧代次的定时任务无法解析来源（推断）。

### MCP 配置 schema 2 迁移

- **做什么**：把 schema 2 的连接器配置单向迁移为当前 schema，保留已有批准、工具选择和凭据引用。
- **代码**：`src/product/mcp/configuration.zig` 的 `migrateSchemaTwo` 及其分派；入口是 `src/app/mcp_startup.zig` 的配置读取。测试在 `configuration.zig`。没有 guard。
- **owner**：Product Control 持有的 MCP aggregate。
- **为什么需要**：0.1.0–0.2.10 写 schema 2，0.2.11 起写 schema 3。
- **删除条件**：在 0.4.0 删除，0.3.x 的最后一个版本作为中间版本。
- **删除后旧版本用户怎么升级**：先安装任一 0.2.11–0.3.x 版本并启动一次。直接升级时 schema 2 配置按坏文件处理：另存原文件、装入空配置，用户需要重新添加连接器；系统凭据库里的旧凭据留在原处。

### MCP 配置 schema 3 迁移

- **做什么**：把 schema 3 的连接器配置单向迁移为 schema 4：去掉每个服务的安装记录（Agent 安装留下的原始请求、来源和中间凭据槽），服务本身原样保留；记录里 Stop 尚未停用的服务改为停用。只被这些记录引用的凭据（请求副本与中间凭据）在迁移提交时经凭据 journal 退休，提交失败时按 journal 的现有恢复收尾。
- **代码**：`src/product/mcp/configuration.zig` 的 `migrateSchemaThree`、`schemaThreeRetiredLocators`、`planSchemaThreeRetirement` 与 schema 3 的旧类型；入口是 `src/app/mcp_startup.zig` 的配置读取。测试在 `configuration.zig` 与 `mcp_startup.zig`。没有 guard。
- **owner**：Product Control 持有的 MCP aggregate。
- **为什么需要**：0.2.11 到 0.3.9 的前一个版本写 schema 3，0.3.9 起写 schema 4（`ManageMcp` 取代 `InstallMcpServer`）。
- **删除条件**：0.3.9 发出满 90 天，并且之后至少又发出两个对外版本。0.3.9 是第一个带 `ManageMcp` 的对外版本。
- **删除后旧版本用户怎么升级**：先安装 0.3.9 到删除前的任一版本并启动一次。直接升级时 schema 3 配置按坏文件处理：另存原文件、装入空配置，用户需要重新添加连接器；系统凭据库里的旧凭据留在原处。

### 定时任务计时边界补建

- **做什么**：启用中的旧记录缺少 `last_timer_planned_at_unix_seconds` 时，从保留的计时事实补建边界，并修正被旧编辑或恢复路径回拨的游标。
- **代码**：`src/product/schedule/state.zig` 恢复快照时的补建分支。测试在 `src/product/schedule/persistence.zig`。没有 guard。
- **owner**：Schedule aggregate。
- **为什么需要**：0.1.7–0.2.11 的记录没有这个字段，0.2.12 起写入。
- **删除条件**：在 0.4.0 删除，0.3.x 的最后一个版本作为中间版本；删除前先核实补建结果在哪一次提交中落盘。
- **删除后旧版本用户怎么升级**：先在任一 0.2.12–0.3.x 版本中让每个启用的定时任务至少完成一次提交（推断）。

### 用户设置的一次性导入

- **做什么**：显示语言、自动上报开关和「模型设置引导已处理」由 Host 保存以前，这三项存在 WebView 的 localStorage 里。Renderer 每次连上 Host 时先看这三个旧键：有能用的值，就交给 Host 一次，Host 只填补用户还没决定的项，记录成功后 Renderer 删除旧键；旧键里没有能用的值，直接删除。导入在读取 Host 的设置之前完成，所以用户在旧版本关掉的自动上报不会先被当作开启。Host 自己发的上次异常退出报告可能早于导入，所以「没决定过」不一定能当作默认开启：Host 里已经有任何一项决定，说明导入过（macOS 由身份迁移补上的也算：那里的旧开关已经读不到，按默认开启）；数据目录是新建的，说明没有旧版本用过；建目录的那次启动没有正常退出时，锁上的标记把这一点带给下一次。两样都不是，就等 Renderer 连上再说，这次启动等不到就不发。已知的缝：Renderer 来读设置，Host 就当作已经导入过，所以导入请求恰好没到 Host 的那一次，仍会按默认开启发一份。行为见 [Renderer Bridge 合同](renderer-bridge-contract.md#用户设置)和[产品需求](requirements.md#58-桌面能力)。
- **代码**：
  - Renderer：`frontend/src/app/legacy-preferences-import.ts` 的 `importLegacyPreferences`，入口是 `frontend/src/app/host-settings.ts` 的 `useHostSettings`。三个旧键名只出现在这个模块里。
  - Host：`src/app/legacy_preferences_import.zig` 的 `import` 和 `settled`，入口是 `src/app.zig` 的 `App.importLegacySettings` 和 `App.exitReportPermission`；`settled` 用到的「数据目录是新建的」来自 `src/app/instance_lease.zig` 的 `Lease.created` 和 `src/app/fault.zig` 标记里的 `new_data_root`，随这一项一起删；经 `SettingsHost.import_legacy_fn` 接到 `metawork.settings.importLegacy`。这条命令登记在 `src/bridge/commands.zig`、`app.zon` 和 `frontend/src/contracts/commands.ts`，由 `src/bridge/dispatcher.zig` 的 `importLegacySettings` 处理，Renderer 经 `frontend/src/services/client.ts` 的 `importLegacySettings` 调用。
  - guard：`scripts/frontend-boundaries.test.mjs` 的 `transition T6 keeps the old preference keys and their import in one module`，以及 `scripts/architecture-boundaries.test.mjs` 的 `transition T6 is imported only by the Application composition`，都用违规样本证明生效。
  - 测试：`scripts/host-settings.test.mjs`；`scripts/run-error-report.test.mjs` 里旧版本关掉自动上报的用例；`src/app/legacy_preferences_import.zig` 的单元测试；`src/app.zig` 里异常退出报告等旧开关导入的用例（`test-feedback`）；`src/bridge/dispatcher.zig` 里 `metawork.settings.importLegacy` 的断言。
- **owner**：Application（用户设置，`src/app/settings.zig`）。
- **为什么需要**：
  - 显示语言 `metawork.locale` 从 0.1.0 起写在 localStorage，模型设置引导 `metawork.model-setup-handled` 从 0.2.7 起，自动上报开关 `metawork.feedback.automatic-error-reports` 从 0.3.3 起。从 0.3.8 起，这三项由 Host 保存。
  - 正式版身份切换以后，Windows 安装器会把旧身份的 WebView2 profile 复制到新身份，所以跳过 0.3.8 直接装上切换后版本的用户，也要靠这一项把旧值带进 Host。macOS 的 WebView 存储按 bundle id 分开，只有在旧身份下运行过 0.3.8 及以后版本的用户能带过来；其余用户由[正式版身份迁移](#正式版身份迁移)在搬迁数据根时把模型设置引导记为已处理；自动上报回到默认开启，语言跟随系统。
- **删除条件**：0.3.9 发出满 90 天，并且之后至少又发出两个对外版本。0.3.9 是正式版身份切换所在的对外版本。只数版本不够：发版几乎每天一次，两个版本可能一周就发完，而 0.3.x 到 0.3.9 只能手动安装，不常打开 MetaWork 的用户会跳过中间的版本。
- **删除后旧版本用户怎么升级**：先安装删除之前的最后一个对外版本，并打开一次，再升级。直接升级会失去这三项旧值：语言回到跟随系统；自动上报回到默认开启，用户以前关掉的会重新打开；模型设置引导会再出现一次。三个旧的 localStorage 键留在 WebView profile 里。

### 交接草稿的一次性导入

- **做什么**：Composer 草稿由 Host 保存以前，收件箱交接的草稿存在 WebView 的 localStorage 里：交接记录和它的 New task 槽位各一个键，引用的原文在记录里。Renderer 每次连上 Host 时先看这两类旧键：读得懂、属于当前历史库的，按当前形状交给 Host 一次（引用的原文改放到内容槽位，每行开头的 `> ` 去掉），Host 只填补它还没有的交接；Host 记录了或已经有了，Renderer 删除旧键。读不懂的、属于别的历史库的（今天也永远匹配不上），直接删除。行为见 [Renderer Bridge 合同](renderer-bridge-contract.md#composer-草稿)和 [Product 草稿合同](product-architecture.md#47-composer-草稿)。普通 Task 草稿和 New task 草稿过去存在 sessionStorage，升级所需的重启会清掉它们，不需要导入。
- **代码**：
  - Renderer：`frontend/src/app/legacy-handoff-drafts-import.ts` 的 `importLegacyHandoffDrafts`，入口是 `frontend/src/app/host-drafts.ts` 的 `useHostDrafts`。旧键前缀只出现在这个模块里。
  - Host：`src/product/drafts/legacy_handoff_import.zig` 的 `prepare` 与 `import`，只由 `src/product/drafts.zig` 引入，经 `src/app/drafts_coordinator.zig` 的 `Coordinator.importLegacy` 接到 `metawork.drafts.importLegacy`。这条命令登记在 `src/bridge/commands.zig`、`app.zon` 和 `frontend/src/contracts/commands.ts`，由 `src/bridge/dispatcher.zig` 的 `beginDraftImport` 处理，Renderer 经 `frontend/src/services/client.ts` 的 `importLegacyDrafts` 调用。
  - guard：`scripts/frontend-boundaries.test.mjs` 的 `the handoff drafts import keeps the old draft keys and its call in one module`，以及 `scripts/architecture-boundaries.test.mjs` 的 `the handoff drafts import is reached only through its command`，都用违规样本证明生效。
  - 测试：`src/app/drafts_coordinator.zig` 的 `legacy handoff import fills only what the store does not have` 与 `drafts coordinator imports old handoffs and lists them`；`src/bridge/dispatcher.zig` 里 `metawork.drafts.importLegacy` 的断言；`scripts/host-drafts.test.mjs` 的 `an old handoff's quoted message is imported as plain text, and stays chosen`。
- **owner**：Product Control（Composer 草稿，`src/product/drafts.zig`）。
- **为什么需要**：
  - 交接草稿从 0.3.0 起写在 localStorage（`c1fb5d99`）。从 0.3.8 起，所有草稿由 Host 保存。
  - 正式版身份切换以后，Windows 安装器会把旧身份的 WebView2 profile 复制到新身份，所以跳过 0.3.8 直接装上切换后版本的用户，也要靠这一项把交接草稿带进 Host。macOS 的 WebView 存储按 bundle id 分开，只有在旧身份下运行过 0.3.8 及以后版本的用户能带过来。
- **删除条件**：与[用户设置的一次性导入](#用户设置的一次性导入)相同，0.3.9 发出满 90 天，并且之后至少又发出两个对外版本，可以在同一个变更里一起删除。
- **删除后旧版本用户怎么升级**：先安装删除之前的最后一个对外版本，并打开一次，再升级。直接升级会失去还没完成的交接草稿，包括「已发出创建、结果未知」的标记：创建如果已经在 Host 成功，Task 本身还在，只是收件箱里不再显示「继续草稿」。旧的 localStorage 键留在 WebView profile 里。

### 草稿 schema 1 的读取

- **做什么**：读 schema 1 的 Composer 草稿文件，草稿按没有引用处理；交接内容槽位里的收件箱原文以前每行带 `> `，读时各去掉一个，是否引用保持不变。只读不写，这个槽位下次写入时就是 schema 2。
- **代码**：`src/product/drafts/format.zig` 的 `legacy_schema`，以及 `decodeValue`、`decodeDraft`、`exactDraftKeys`、`decodeQuotes` 的 `legacy` 分支和 `withoutQuoteMarks`。没有 guard。测试是同文件的 `an inbox message of schema 1 loses one mark on each line` 与 `tests/product/stored_formats_test.zig` 的 `released drafts are kept`，样本是 `tests/product/stored_formats/draft-*-1.json`。
- **owner**：Product Control（Composer 草稿，`src/product/drafts.zig`）。
- **为什么需要**：0.3.8 至 0.3.11 写 schema 1，之后的版本写 schema 2，草稿里多了引用的内容，收件箱原文改存纯文字。
- **删除条件**：待定。草稿是用户还没发出去的内容，建议在写 schema 2 的第一个对外版本发出满 90 天、并且之后至少又发出两个对外版本时删除，和[交接草稿的一次性导入](#交接草稿的一次性导入)的条件写法一致。
- **删除后旧版本用户怎么升级**：先安装删除之前的最后一个对外版本，打开一次有草稿的任务并改动草稿，再升级。直接升级时，schema 1 的草稿按解不开处理：文件改名保留，输入框是空的。

### 正式版身份迁移

- **做什么**：0.3.9 以前的正式版以开发身份 `com.metask.metawork.dev` 运行。正式版构建第一次启动时，把这些数据和凭据一次性迁到正式版身份 `com.metask.metawork`，此后不再迁移：
  - macOS 的数据根从 `~/Library/Application Support/MetaWork Dev` 整体改名为 `~/Library/Application Support/MetaWork/Data`。改名在建出新数据根之前、持有旧数据根的单实例租约时完成，同一卷上一次改名，从不复制。旧数据根被另一个进程占着时（旧版还开着），这次启动停下，提示先退出旧版，不在新位置建任何东西。Windows 的数据根不变。
  - 数据根改名以后，Task 历史在加载时把它自己记下的绝对路径（Workspace 和 Task 的根、按绝对路径定位的文件引用、原样保留的记录里的同样路径）从旧根改到新根，并在同一个事务里写下一条数据根搬迁记录（历史库的 `data_root_relocations`，见 [Product 架构](product-architecture.md#43-workbench-历史存储)）。对话、审批记录和 AgentCore checkpoint 里的旧路径不改写；Task 记住的授权也不改写，旧根下的授权搬迁后不再命中，同一操作按没有记住过处理（见 [Product 架构](product-architecture.md#43-workbench-历史存储) 的 Task 授权）。
  - 改名时旧数据根里没有 `settings/` 目录，说明这个数据根从没运行过由 Host 保存用户设置的版本（0.3.8 起，见[用户设置的一次性导入](#用户设置的一次性导入)）。这些设置留在旧 bundle id 的 WebKit 存储里，新身份读不到。改名前在迁移记录里记下这一点；取得租约以后、设置的 store 打开之前，经设置的 owner 只填用户还没定的项：模型设置引导记为已处理（这些版本第一次启动就会弹出它）。自动错误报告不填，按默认开启；语言不填，跟随系统。填不上时不挡其他步骤，下次启动再试。Windows 的数据根不搬，安装器复制了旧 WebView2 profile，由用户设置的一次性导入带过去，不做这一步。
  - 历史以外的存储里，MetaWork 自己默认不写数据根下的绝对路径，搬迁时没有别的文件要改写。只有用户或模型把位置选在了数据根里才会有，这两处不跟随搬迁：MCP 连接器里 STDIO 服务器的命令、参数和工作目录（模型在自动工作区里装本地 MCP 服务器时会出现），搬迁后这个连接器启动不了，重新安装一次即可；改它会改变连接的批准指纹，不为一段过渡代码改变批准的语义。自定义的自动工作区根选在旧数据根里时，搬迁后显示不可用，重新选择或恢复默认即可。
  - 凭据在各 owner 读凭据之前，从旧服务名 `com.metask.metawork.dev.account`、`….account.custom-providers`、`….mcp` 搬到 `com.metask.metawork.account`、`….models`、`….mcp`。要搬的账户名由 Account、Models、MCP 只读地列出；每一项读旧、写新、读回核对，相同才删旧；旧条目删不掉时覆盖成占位值，此后旧服务名下只剩占位值的条目不算有旧值，从不搬；新服务名下已经有值时，以新的为准，读回以后删旧（不同只会出现在上一次失败、owner 随后运行并写了自己的值的时候）。Account 的 refresh token 和与它绑定的进行中标记作为一个单元：新服务名下任何一个有了自己的值，新的一对保留，旧的一对一起删。Models 排队等删除的槽位先删，不搬。每一项单独成败，一项失败不挡后面的项，失败的下次启动重试。以上是 Windows 的做法：凭据管理器按当前用户存放，不区分程序，静默完成。
  - macOS 上读别的程序建的钥匙串条目会弹系统对话框，所以启动时一个旧值都不读：只用不读值的属性查询找出哪些旧条目存在，新服务名下已经有值的旧条目不读就退役（删不掉就覆盖成占位值，从不在没有条目的地方新建），其余按 owner、按条目记进迁移记录（`waiting`），留给用户。之后每次启动先结清这份清单，同样不读任何值：新服务名下有了值（例如用户重新登录、重新填写）或 owner 已经不再引用的旧条目退役，已经不存在的移出清单；owner 的文件不在，或者坏文件另存的副本还在（当前清单不完整）时，不按清单退役，旧条目留着，作为恢复的依据。一个 owner 清单空了就算完成。
  - 留给用户的条目里，模型 API Key 和用户在连接器里填的密钥（传输的参数、环境变量、请求头、敏感地址，以及安装要求的密钥）可以在用户同意后导入：一次性说明和设置里的「从旧版导入」把用户的回答交给 Host，导入安排在下次启动、任何 owner 读凭据之前，由主程序逐项读旧值，macOS 每项弹一次钥匙串对话框，再按上面同样的规则写新、读回、处理旧条目。只计入、只读取确实存在、新服务名下还没有值的旧条目；新服务名下已经有值的不读就退役。每一项单独成败，用户拒绝的留在清单里，可以再次要求导入；一次要求只导入一次。Account 的 refresh token、MCP 的 OAuth 授权（客户端密钥、token、私有资源地址）不导入，用户重新登录、重新授权即可，不用为它们放行钥匙串；连接器没完成的变更里引用的定位符也不导入，那次变更按 MCP 自己的恢复规则收尾。owner 自己不会在运行中看到凭据被换掉。
  - 新旧数据根并存时，新根就是数据根，旧根原样留着、不读。Account 的凭据照样搬：它的两个账户名不来自数据根里的任何文件，搬了用户就不用重新登录。Models、MCP 的账户名按新根里的文件列出，只被旧根里的文件引用的条目留在旧服务名下，和引用它们的数据在一起。
  - 每一步做完或者留给下次启动，崩溃以后从中断处续做。进度记在数据根的 `.metawork-identity.json`，旧数据根的路径记在这里，改名前写进旧根，随目录一起搬走；改名以后记录读不出来时，按 macOS 的目录布局推出旧根，历史照样跟随。
  - 没有旧数据根时，这一步从不挡住启动，交给原来的数据根解析；旧版占着旧根时，等待期间反复尝试它的租约；同版本的另一个实例先改了名，就跟着用新根。改名失败时提示数据没能移到新位置、仍在原处。这一步的结果在日志装好以后补记，停下的启动记在启动结果那一行里。
- **代码**：
  - 模块：`src/app/identity_migration/`。`root.zig` 的 `migration` 是唯一入口，只有 `src/app.zig` 的 `startupMigrationsFor` 引用一行，并且只在 release 构建里列入：开发和自动化构建有各自的身份，不迁移。`src/app.zig` 的单元测试钉住这一条。旧身份的值只写在 `legacy.zig` 里；`record.zig` 是进度记录，`data_root.zig` 是 macOS 数据根改名，`credentials.zig` 是凭据搬迁（Windows 的 `move`，macOS 的 `leave`），`credentials_macos.zig` 是 macOS 上不读值、只看旧条目在不在的钥匙串查询，`faults.zig` 是测试用的崩溃注入。
  - 不做的事：方案原来在 macOS 包里放一个签名为旧身份的助手（`app.zon` 里名为 `dev` 的 `external_bin`），让它不弹框地读旧条目。审查发现它只能认启动它的父进程，认不出实际通信的管道；MetaWork 自己会启动不受信任的子进程（MCP 服务器、执行进程下的工具命令），它们可以拿自己的管道启动助手，读出的值会进到工具输出。所以去掉了助手，旧条目只走用户确认的导入。正式版身份切换因此不再加这个 `external_bin`，打包脚本也不再核对它的签名。
  - 用户同意后的导入：`src/app/identity_migration/legacy_import.zig`。`run` 描述还在等用户同意的项并记下回答（记录的 `import_requested`、`import_notice_answered`），`settle` 和 `importAtLaunch` 在每次启动由 `root.zig` 的 macOS 凭据步骤调用。`src/app.zig` 只引用它一次，并且只在 macOS 的 release 构建里装上 Bridge host（`legacy_credentials_enabled`）。命令 `metawork.identity.legacyCredentials` 登记在 `src/bridge/commands.zig`、`app.zon` 和 `frontend/src/contracts/commands.ts`，由 `src/bridge/dispatcher.zig` 的 `legacyCredentials` 处理（同文件的 `commandFailureOrigin` 还有一处引用，一起删），Renderer 经 `frontend/src/services/client.ts` 的 `legacyCredentials` 调用、`frontend/src/contracts/legacy-credentials.ts` 解码。Renderer 侧集中在 `frontend/src/features/legacy-import/`，只有 `frontend/src/app/App.tsx` 使用它：外壳里的一次性说明，和交给设置页通用分区的那一行（`app/settings/Settings.tsx` 的 `legacyImport`）；文案是 `legacy_import.*`。MCP 的 `configuration.readEnteredSecretLocators` 是 owner 的只读能力，不是过渡代码。
  - 启动点：`src/app/startup_migration.zig` 定义一次性启动迁移在启动中的四个位置，不是过渡代码。
  - 用到的 owner 能力不是过渡代码，也不认识任何身份：Task 历史的数据根搬迁（`src/product/task/history_relocation.zig`、`Repository.relocate`、`history_store.Store.relocation`），Models 的 `providers.readCredentialAccounts`，MCP 的 `configuration.readCredentialLocators`。
  - guard：`scripts/architecture-boundaries.test.mjs` 的 `transition T3 spells the retired identity only in its legacy module`、`transition T3 is reached only from one row of Application's startup migrations` 和 `transition T4's import of what was left for the user has one command and one host`（命令名只在命令表和 `app.zon` 里，处理只注册一次，`legacy_import.zig` 只被 `src/app.zig` 引用一次，host 只在上述构建里装上），以及 `scripts/frontend-boundaries.test.mjs` 的 `transition T4 keeps the import of old credentials in one feature that only the App uses`，都用违规样本证明生效。字面量规则没有临时条目：`app.zon` 写的是正式版身份。[安装器退役旧安装](#正式版身份安装器退役旧安装)的模块和 CI 场景也在它的允许列表里。
  - 测试：`zig build test-identity-migration`。`src/app/identity_migration/tests.zig` 在临时目录和内存凭据库里跑完整迁移，在每两步之间注入崩溃再重跑，并覆盖旧版占着旧根（等待期间反复尝试租约）、同版本另一个实例已经改名（包括旧根在取租约时消失）、没有旧根而数据根的位置被文件占着、新旧数据根并存、凭据新旧并存（包括 Account 一对里只有一个冲突、上次失败后 owner 写了自己的值）、读回不一致、owner 文件解不开、改名失败、改名后记录读不出来、迁移完成后旧数据再次出现、一项失败不挡后面的项几种情况，以及旧根没有 `settings/` 时补上设置、有时不动、补之前用户已经定的项保留、补不上不挡历史改写；macOS 的部分覆盖启动时不读任何旧值、按 owner 和条目留给用户、新服务名下已有值的不读就退役、只记存在的条目、不在没有条目的地方新建占位值、每次启动结清清单（重新登录、重新填写、owner 不再引用、条目不在了；owner 文件不在或另存的副本还在时留着）、只提示一次、下次启动只导入用户要求的且只读确实存在的、拒绝的留下、已经搬过的退役、没有记录或没有留下的值时什么都不提供；`legacy_import.zig` 的测试覆盖 MCP 只导入用户填的密钥；`src/app.zig` 的测试钉住 host 只在 macOS 的 release 构建里装上，并在每个目标上编译它。`src/bridge/dispatcher.zig` 里有这条命令的断言（`zig build test-drafts`），`scripts/legacy-import.test.mjs` 测 Renderer 的说明和设置行。
- **owner**：Application（启动顺序、数据根、凭据搬迁的机制）。路径改写和搬迁记录归 Product Control；要搬的账户名由 Account、Models、MCP 各自列出。
- **为什么需要**：0.1.0 至 0.3.9 的前一个版本以开发身份发布，数据和凭据都在开发身份的位置和服务名下；从 0.3.9 起正式版用自己的身份。
- **和[小配置的新位置](#小配置与消息缓存的新位置)的先后**：同一次启动里先改名数据根，再搬配置，然后历史跟随搬迁、搬凭据。身份迁移只决定数据根在哪；搬凭据、清理旧凭据和设置页里的导入都用 Application 这次启动定下的同一份位置结果读配置，搬没搬过都一样。两边不读写对方的进度。
- **删除条件**：0.3.9 发出满 90 天，并且之后至少又发出两个对外版本（理由见[用户设置的一次性导入](#用户设置的一次性导入)）。可以和那一项在同一个变更里删除。
- **删除后旧版本用户怎么升级**：先安装删除之前的最后一个对外版本并打开一次，等迁移完成，再升级。直接升级时，macOS 以空数据启动，旧数据原样留在 `~/Library/Application Support/MetaWork Dev`；两个平台上登录状态、模型 Key 和 MCP 凭据都留在旧服务名下，显示为缺失。删除以后，数据根里的 `.metawork-identity.json` 留在用户机器上，以后没有程序再读；没搬走的旧凭据（包括 macOS 上还在等用户导入的）留在旧服务名下。历史库的数据根搬迁记录和读取它的代码不删除。

### 正式版身份：安装器退役旧安装

- **做什么**：0.3.5 起、0.3.9 以前的 Windows NSIS 安装包以 `com.metask.metawork.dev` 安装：卸载项、快捷方式的 AUMID、`%LOCALAPPDATA%` 下 Native SDK 的目录都按这个 id。正式版身份的安装包遇到这样的安装时先把它退役，再照常安装，结果只剩一个 MetaWork，装在原来的目录：
  - Native SDK 只认自己 app_id 的安装，并在任何安装钩子之前，把装着别的 app_id 镜像的目录判为另一个应用、拒绝安装（缺口 G1）。所以退役放在这次检查之前：交互安装由 GUIINIT 把目录页预选为旧安装的目录（只在 Native SDK 也认定那里是旧身份的镜像时），在欢迎页离开时说明将移除旧版程序、数据和设置保留，用户确认后退役。静默安装（`/S`）在检查之前没有任何钩子：装进旧目录时按 G1 以退出码 1 结束，旧安装原样不动；`/D=` 指向另一个目录时在 PREINSTALL 里退役，安装位置随之改变。
  - 卸载项登记的目录先按 Native SDK 的规则认归属：`app\native-install.json` 是旧身份，`app.next`、`app.prev` 也没有别的应用的镜像。登记的路径还要是完整写法（不含 8.3 短名、连续的反斜杠和以点或空格结尾的名字），否则中止。
  - 认定是旧安装时：进程还在运行就先关闭，交互时征得同意，静默时以退出码 2 结束；记下桌面快捷方式和指向旧目录的任务栏固定项；移除旧安装。旧卸载程序同时满足三条时就地运行它（`/S _?=`）：签名有效且证书的组织名正是卸载项的发布者（同一个常量）；正式版身份没有已装在别处（旧卸载程序会不问归属地删掉共用的开始菜单快捷方式和协议）；没有进行中的 Inno 迁移（它的 POSTUNINSTALL 会删掉那条记录）。否则按镜像自己的注册项清单移除旧卸载程序会移除的东西，不跟随 junction，共用的协议键、开始菜单和桌面快捷方式只在仍指向旧目录时才删。
  - 认不出是旧安装时（目录被删、被别的应用占用、镜像读不出或不是旧身份）：只删登记，即卸载项、通知注册和目标在这个目录下的快捷方式；不查进程，不删这个目录里的任何文件，任务栏固定项也不动，不把这个目录记为可续做的位置。
  - 退役完成后，才把旧 id 目录下的 WebView2 profile 和 `State\windows.zon` 复制到新 id 的目录：profile 里 Chromium 缺了会自己重建的缓存不复制，即用户数据目录 `EBWebView` 和其中各 profile 目录下的 HTTP 缓存、代码缓存、GPU 着色器和管线缓存、组件下载缓存和崩溃报告（清单和依据在 worker 里），它们占了用过的 profile 的绝大部分；认不准是不是缓存的目录照常复制。目标已存在时不复制，profile 仍被 WebView2 占用时最多等 10 秒，之后跳过并记日志，原件不动。退役失败、用户继续用 0.3.x 时，不会留下一份过期的副本。上次中途停下留下的临时副本在下一次运行时清掉。
  - 移除后核对旧卸载项、镜像、启动器和仍指向旧目录的协议注册都已不在。任何一步失败就中止安装，旧安装还在时绝不继续装。进度记在 `HKCU\Software\Metask\MetaWork\IdentityMigration`：中途停下的退役由下一次运行续做；装好以后（POSTINSTALL）以新的 AUMID 重建桌面快捷方式、改写任务栏固定项，再删除这个键。取消发生在退役之后、安装之前时，旧程序已经移除，数据还在，重新运行安装包会装进原目录并恢复这些入口。
  - PREINSTALL 先退役，再做 Inno 迁移：旧 NSIS 卸载程序会删掉 Inno 迁移的记录。
  - 切换以前的安装包本身就是旧身份，不编入这些步骤，行为不变。
- **代码**：
  - 模块：`packaging/windows/identity-retire.nsh` 是入口，旧身份的值只写在这里；它在 PowerShell 里运行 `packaging/windows/identity-retire.ps1`，身份由它传入。`migration.nsh` 引入一次，在编译时从 `app.zon` 读出安装包的 app_id（`MW_APP_ID`），等于旧身份时只编入空函数。调用四处：`migration.nsh` 的 `MetaWorkSelectDirectory`（GUIINIT）、`NATIVE_HOOK_PREINSTALL`、`NATIVE_HOOK_POSTINSTALL`，以及 `close-running.nsh` 里安装程序那一份 `MetaWorkCloseSdkApp`（欢迎页离开）。和 Inno 迁移共用 `migration.nsh` 的日志、失败提示和关闭进程的函数。
  - guard：`scripts/architecture-boundaries.test.mjs` 的 `transition T2 is reached only from the installer hooks' four places`；旧身份的字面量由[正式版身份迁移](#正式版身份迁移)的字面量规则管，这个模块和它的 CI 场景在允许列表里。都用违规样本证明生效。
  - 测试：`scripts/packaging-identity-retire.test.mjs` 在临时目录里测 worker 的身份、路径、目录归属、只删登记、按目标判断快捷方式（含重定向的桌面）、签名者、临时副本清理、不跟随 junction 的检查和复制 profile 时略过的缓存；注册表操作换成记录器，不碰注册表。`scripts/ci/windows-identity-retire.ps1` 在 CI Windows x64 打包任务和发布标签的 x64 打包任务里运行：从同一份镜像另打一个身份的安装包，在托管机上真实安装、退役和卸载；再下载并核验已发布的 0.3.7、0.3.8 安装包（大小和 SHA-256 钉在脚本里），验证静默装进原目录被拒、旧版运行中返回 2、就地运行它们签名的旧卸载程序；最后退役一份运行过的 0.3.8，启动一次正式版，核对它把凭据管理器里旧服务名下的 Account 凭据搬走、迁移记录完成、程序仍在运行；启动期间 Account 和反馈服务的域名在 hosts 里指向 0.0.0.0，自动上报关闭，不向线上服务发请求。结束时自己清理。交互安装要开窗口，留给实机验证。
  - 另打安装包：打包步骤留下的镜像是 Native SDK 打包的产物，已经含有它从 `app.zon` 复制的文件（`resources`、`external_bin`）；打包只在目标不存在时复制这些文件（用来查出两条指向同一位置的条目），所以不能直接拿这份镜像再打一次。`scripts/packager-owned-files.mjs` 按打包的读法从 `app.zon` 列出 Windows 上这些文件，场景从复制的镜像里去掉它们再交给打包，打包完核对每一个都放回了，内置 Skill 与源目录逐字节一致；装好后在安装目录里再核对一次内置 Skill。`scripts/packager-owned-files.test.mjs` 钉住清单是从 `app.zon` 算的（新增一条 Windows 资源或 `external_bin` 就进清单）、平台选择与打包一致、读不懂的条目直接报错。两个文件随 T2 一起删。
- **owner**：Windows 分发。
- **为什么需要**：0.3.5 至 0.3.9 的前一个版本的 Windows 安装包以开发身份安装；从 0.3.9 起以 `com.metask.metawork` 安装。不退役的话，装进原目录会被拒绝；装到别的目录会出现两个 MetaWork，之后卸载旧版还会删掉两者共用的开始菜单快捷方式和 `metawork://` 协议注册。
- **删除条件**：0.3.9 发出满 90 天，并且之后至少又发出两个对外版本，和[正式版身份迁移](#正式版身份迁移)在同一个变更里删除。
- **删除后旧版本用户怎么升级**：先安装删除之前的最后一个对外版本，再升级。直接运行删除后的安装包时，装进 0.3.x 所在的目录会提示这个目录属于另一个应用、装不上；改装到别的目录会出现两个 MetaWork。删除以后，`%LOCALAPPDATA%\com.metask.metawork.dev`（旧的 WebView2 profile、窗口状态和 Native SDK 的旧日志）留在用户机器上；只有安装中途停下才会留下的 `HKCU\Software\Metask\MetaWork\IdentityMigration`，以后没有程序再读。

### 旧版本留下的程序目录

- **做什么**：每次启动在后台把数据目录下的 `updates` 和 `builtin-office` 按名字整个删掉，遇到链接只删链接本身。删不掉就记日志，下次启动再试，不影响启动。没删掉之前它们仍在受保护目录里：Agent 的内置 Write、Edit 写不进去，Task 读它们要经用户同意。
- **代码**：`src/app.zig` 的 `retired_directories` 交给 `src/app/storage_cleanup.zig` 的 `Places.retired`；目录登记表 `src/app/data_directories.zig` 里的这两项。测试：`zig build test-storage-cleanup` 核对两个目录都被删掉、里面和本身的链接不跟进去；登记表的测试核对每个登记的目录都受保护。没有 guard。
- **owner**：Application。
- **为什么需要**：0.3.3–0.3.8 的 Windows 版在应用内下载并核验更新安装包，放在 `<数据目录>/updates`；macOS 版只转到浏览器下载，不写这个目录。0.3.9 起应用内更新交给 Native SDK，不再用它。0.2.7 至 0.3.8 把内置的 Office Skill 发布在 `<数据目录>/builtin-office`，之后改为随安装包发布。两个目录里都只有程序文件，没有用户内容。
- **删除条件**：待定。建议和[正式版身份迁移](#正式版身份迁移)在同一个变更里删除：那以后 0.3.x 用户要先装一个中间版本，启动它就清掉了这两个目录。
- **删除后旧版本用户怎么升级**：升级路径不变。没有启动过中间版本的，这两个目录留在用户机器上，不再在 Agent 的写入拒绝名单和需要用户同意的读取位置里。

### 小配置与消息缓存的新位置

- **做什么**：
  - 0.3.10 及以前，用户配置分散在四个目录，消息缓存直接放在数据目录的根下。现在配置都在 `settings` 下，消息缓存在 `cache` 下。每次启动，在取得租约以后、任何存储打开以前，把还在旧位置的配置逐个改名搬过去：

    | 旧位置 | 新位置（`settings/` 下） |
    | --- | --- |
    | `account/models.json`、`account/reasoning-efforts.json` | 同名 |
    | `mcp/registry.json` | `connectors.json` |
    | `workbench/scheduled-tasks.json`、`workbench/skill-enablement.json`、`workbench/skill-management.json` | 同名 |
    | `workbench/automatic-workspace-root.store` | `workspace-location.json` |
    | `memory/settings.json` | `memory.json` |

  - 改名是独占的，不覆盖，也不读内容。所以中途退出、旧文件被占用或读不出来，文件都完整地留在两处中的一处。
  - 搬完以后按实际情况决定这次用哪里：新位置有，就用新的；确认新位置没有、旧的有或者看不清，用旧的，下次启动再搬；两边都确认没有，从新位置开始。新位置看不清时，这份配置这次不可用，两处都不写，免得新建的空文件从此挡住真的那份。两边都有只会在又跑过旧版本以后出现，以新的为准，旧的不动。
  - 坏文件另存的副本先搬，主文件后搬；副本没搬完，主文件就留在原处等下次。「还没告诉用户」写在副本的名字里，跟着走。找副本和显示提示时，新旧两处都看。0.3.10 把连接器的坏文件另存在 `mcp/.quarantine/`，那个目录留在原处，仍算作有副本。
  - 连接器有没做完的变更（`mcp/transaction.json`）时先不搬，在旧位置按现有流程做完，下次启动再搬。第一次添加连接器时中断，只留下变更记录、还没有 `mcp/registry.json` 的，也这样做。新位置已经有连接器时以新的为准。变更的记录本身不搬，做完就删；搬完以后新的变更记在 `settings/connector-change.json`。
  - 写到一半的临时文件和不再使用的 `mcp/.registry.lock` 按名字清掉，其他认不出的文件留在旧目录。
  - 旧的消息缓存不搬，`message.sqlite`、它的 `-wal`、`-shm` 和坏了以后另存的那一组按名字删掉，消息从 MetaTeam 重新同步。
- **代码**：`src/app/earlier_places.zig`。入口是 `resolve`（只由 `src/app/config_files.zig` 调用）和 `removeMessageCache`（只由 `src/app.zig` 调用），`directoryOf` 与 `hasQuarantine` 供 `config_files.zig` 找副本。旧目录 `account`、`mcp` 仍在目录登记表里，因为可能还有没搬走的文件。guard：`scripts/architecture-boundaries.test.mjs` 的 `transition T7 knows the earlier places of configuration files in one module`，用违规样本证明生效。测试：`tests/product/config_upgrade_test.zig`（`zig build test-config-recovery`）用各发布格式的样本升级，在每两步之间中断；`src/app/identity_migration/tests.zig` 和正式版身份迁移连着跑，每两步之间注入崩溃。
- **owner**：Application（位置）。文件内容归各自的 owner。
- **为什么需要**：旧位置由 0.1.0–0.3.10 写出，新位置从 0.3.10 之后的第一个对外版本开始。
- **删除条件**：和[正式版身份迁移](#正式版身份迁移)在同一个变更里删除，因为清理旧凭据时也要看旧位置。
- **删除后旧版本用户怎么升级**：0.3.10 及更早的用户先安装删除之前的最后一个对外版本，打开到配置搬完为止，再升级：一般一次，连接器有没做完的变更、或者有文件搬不动时要再开一次。直接升级时配置从空开始，旧文件留在原处，没有程序再读。

### 0.3.11 留下的成果副本

- **做什么**：每次启动在后台把数据目录下的 `outputs` 按名字整个删掉，不逐个判断里面的文件：这个目录只有 0.3.11 写过。遇到链接只删链接本身。删不掉就记日志 `storage.cleanup_failed`，下次启动再试，不影响启动。没删掉之前它仍在受保护目录里，规则同[旧版本留下的程序目录](#旧版本留下的程序目录)。
- **代码**：`src/app/earlier_output_copies.zig`，入口是 `directory`，只由 `src/app.zig` 交给 `src/app/storage_cleanup.zig` 的 `Places.retired`；目录登记表 `src/app/data_directories.zig` 里的 `outputs`。guard：`scripts/architecture-boundaries.test.mjs` 的 `transition T8 names the output copies of 0.3.11 in one module`，用违规样本证明生效。测试在同一个模块里（`zig build test-storage-cleanup`）：认不出的名字、写到一半的临时文件、只读文件、目录里和目录本身的链接、被占用时留到下次。
- **owner**：Application。
- **为什么需要**：0.3.11 在每一轮结束时把交付过或改动过的成果各复制一份，放在 `<数据目录>/outputs/<任务编号>/<SHA-256>`，一个任务最多 1 GB。之后的版本里成果只有工作目录里的当前文件，没有程序再读这些副本。副本里是用户文件以前的内容，删掉后不能找回；工作目录里的文件不受影响。
- **删除条件**：不再写副本的第一个对外版本之后，再发出两个对外版本。
- **删除后旧版本用户怎么升级**：升级路径不变。从 0.3.11 直接升到删除之后的版本时，`outputs` 留在用户机器上，占着空间，也不再受保护，要自己删。

### 旧任务和旧计划的推理强度

- **做什么**：升级后第一次启动时，给没有记录推理强度的 Task 和定时任务各补一次：它的模型在 `reasoning-efforts.json` 里有上次选的档位就用那一档，没有就记 `unset`（没选过）。这样升级本身不改变任何一个的档位，之后各管各的。
  - 只补空的，已经记着档位或 `unset` 的不动；补过一次就没有空的，以后每次启动都无事可做。
  - Task 用一条 `UPDATE` 在一个事务里补完，在读出历史之前；定时任务改完整份文件提交一次。两边互不影响。
  - 没有 `reasoning-efforts.json`，或者它坏了，都按没人选过，全部记 `unset`；坏文件仍由 Models 另存。文件在但读不出来时，这次两边都不补。
  - 写不进去时记日志 `storage.upgrade_failed`，这次照原样使用，空的按没选过处理，下次启动再补。不影响启动，也不影响历史库继续写入。
- **代码**：`src/product/control/earlier_reasoning_efforts.zig` 的 `EarlierReasoningEfforts`，由 `src/product/control.zig` 导出；`src/app/stores.zig` 读文件并补定时任务，`src/app/history_store.zig` 的 `Store.take` 补 Task。guard：`scripts/architecture-boundaries.test.mjs` 的 `transition T9 fills the efforts of old Tasks and plans in one module`，用违规样本证明生效。测试：`src/app/earlier_reasoning_efforts_test.zig`。
- **owner**：Product Control。
- **为什么需要**：0.3.7–0.3.11 只按模型记推理强度，所有 Task 和定时任务共用，存在 `reasoning-efforts.json`。之后的第一个对外版本起，每个 Task 和定时任务记自己的。不补的话，用户以前为模型选过的档位在已有的 Task 和定时任务里不再生效。
- **删除条件**：待定。建议：每个 Task 记自己推理强度的第一个对外版本发出满 90 天，并且之后至少又发出两个对外版本。
- **删除后旧版本用户怎么升级**：先安装删除之前的最后一个对外版本，打开一次，再升级。直接升级时，已有的 Task 和定时任务都按没选过处理，用模型默认的档位；内容不丢，用户可以重新选。新建的 Task 不受影响，仍从上次选的开始。

### 为旧版发布浏览器清单

- **做什么**：每次发版在同一发布窗口更新网站的 `https://metawork.metask-ai.com/manifest.json`，指向新版本的四个安装包，让还读它的旧客户端看到新版本；清单永远不带 `installers` 字段。格式和规则见[发布流程](release.md#浏览器下载清单)。
- **代码**：不在仓库里：生产清单由发布者在 CloudBase 静态托管上覆盖，仓库里只有[发布流程](release.md#浏览器下载清单)的步骤和 `.github/workflows/release.yml` 运行摘要里的提示。没有 guard 和测试。
- **owner**：发布流程，由发布负责人执行。
- **为什么需要**：0.2.8–0.3.8 的客户端从这份清单检查更新，0.3.3–0.3.8 的 Windows 版还读其中的 `installers`；0.3.9 起改由 Native SDK 读签名 feed，不再读清单。不更新清单，这些用户就看不到新版本。
- **删除条件**：待定。建议从删除[正式版身份迁移](#正式版身份迁移)和[安装器退役旧安装](#正式版身份安装器退役旧安装)的那个版本起停止更新清单，让它一直指向删除前的最后一个对外版本：0.3.x 用户经它装上仍含迁移的版本，再由应用内更新升到最新。清单文件留在网站上，不删。
- **删除后旧版本用户怎么升级**：清单停在最后一个仍含迁移的版本，0.3.x 用户装上它以后由应用内更新升到最新。清单如果继续指向更新的版本，0.3.x 用户会直接装上不含迁移的版本，后果见上面两项。

### 读取工具认旧路径

- **类型**：长期。
- **做什么**：数据根整体搬走以后，ViewImage、ReadOffice 和 GenerateImage 遇到对话和 AgentCore checkpoint 里写着的旧路径时，把正好是旧根或在旧根下面的路径换成新根下面的同一路径，再按现有规则判断能不能读：附件只认本 Task 登记过的原件，工作区文件只认本 Task 自己的 Workspace 根下面。
- **代码**：`src/product/control/file_readers.zig` 的 `Files.current` 和 `Relocations`，模块注释写明这条规则和边界。搬迁记录由 `src/product/control/persistence/codec.zig` 的 `loadRelocations` 读出，经 `src/app/history_store.zig` 的 `Store.load` 随历史交出（`RecoveredState.relocations`），Product Control 在 `restoreTaskState` 里保存为 `Runtime.data_root_relocations`。测试：`file_readers.zig` 的单元测试；`tests/agent/image_generation_test.zig` 里用正式打开函数读旧附件和旧工作区路径的用例；`history_store.zig` 里搬迁记录随历史交出、不合法的记录让历史读取失败的用例。没有 guard：这一项不含旧身份字面量，也不是过渡模块。
- **owner**：Product Control。
- **为什么需要**：0.1.0 至 0.3.9 的前一个版本在 macOS 上把数据放在 `MetaWork Dev`，从 0.3.9 起搬到 `MetaWork/Data`（见[正式版身份迁移](#正式版身份迁移)）。对话和 checkpoint 按合同不改写，只要迁移前的 Task 还在，模型就会按旧路径读附件和自动工作区里的文件。
- **边界**：
  - 旧根只来自历史库的 `data_root_relocations`，由 Product Control 在改写历史路径的同一个事务里写下；代码里不写任何身份或目录布局，正式版身份迁移删除以后照常工作。
  - 只有正好是旧根或在它下面的路径才换，比较方式和判断其他根时相同；只是前缀相同的、已经在新根下面的都不换。搬迁过不止一次时，按记录的先后依次换。
  - 换完以后照常检查：附件只认本 Task 登记过的原件；工作区只认本 Task 自己的 Workspace 根，它已随历史一起搬走，所以旧的自动工作区路径只对原来的那个 Task 有效。
  - 从不打开旧位置。在新位置读不到的，换了也读不到，所以不会扩大可读范围。
  - AgentCore 自己的 Read、Write 按旧路径访问时不经过这里：读不到，写要审批，都是如实的结果。

### MCP 静态请求头旧值

- **类型**：长期。
- **做什么**：系统凭据库里保存的静态请求头值带首尾空白或只有空白时，去掉 SP/HTAB 后发送，只剩空串时发送空字段。
- **代码**：`src/product/mcp/configuration.zig` 的 `storedStaticHeaderValue`，由同文件和 `src/app/mcp_platform.zig` 调用。测试在 `tests/agent/mcp_interop_test.zig`。没有 guard。
- **owner**：MCP aggregate。
- **为什么需要**：保存时的严格校验加入之前写入的值。哪些版本写出过这类值待核实。
- **边界**：只作用于发送前读出的已保存静态请求头值，只去掉首尾的 SP 和 HTAB；空值，或去掉空白后仍不是合法请求头值的，连接器不可用。保存新值时仍按严格校验拒绝空值和首尾空白，去空白不扩展到其他凭据或保存路径。凭据库里的值不随升级改写，没有一次性收口的时机，所以长期保留。

### 历史中位置未知的旧记录

- **类型**：长期。
- **做什么**：没有 `presentation_format` 的旧 Task 记录读取为位置未知，下一次写回时显式保存 `legacy`；Renderer 把这些没有锚点的图片成果放在该 Run 的输出之后、后续用户输入之前。合同见 [Product 架构](product-architecture.md#42-durable-history-与-runtime-attachment)。
- **代码**：`src/product/task/persistence.zig` 对空 `presentation_format` 的读取和 `legacy` 呈现状态；`src/product/task/view.zig` 投影空锚点；`frontend/src/features/tasks/assistant-output.ts` 的旧图片放置。
- **owner**：Product Control 持有的 Task aggregate；Renderer 呈现。
- **为什么需要**：0.1.0–0.2.6 写入的记录没有位置事实，0.2.7 起写入。
- **边界**：只有无 format 的旧记录和显式 `legacy` 状态可以没有位置；新接收或生成的记录只能写 anchored；不伪造旧数据的顺序。旧记录的顺序事实已经丢失，无法一次性改写，只要历史存在就要能读。

### 历史中的旧成果形状

- **类型**：长期。
- **做什么**：成果只用一种记录之前写下的两种形状，读取时严格转成该记录，不做数据迁移，读出时不写回：只有五个键的交付或用户加入记录（`runs.outputs_json`）读成类型和位置为空的成果；工具文件引用上带 Host 生成标记（`generated_image`、`generated_video`、旧的 `presentation_state: "generated_video"`）的生图、生视频读成该 Run 的成果，身份由记录位置派生，没有大小和摘要。该 Run 以后被正常写回时按新形状保存。合同见 [Product 架构](product-architecture.md#43-workbench-历史存储)。
- **代码**：`src/product/task/legacy_outputs.zig`：`Delivery` 是旧交付形状，由 `src/product/task/persistence.zig` 的 `OutputWire.jsonParseFromValue` 严格读取；`appendGenerated` 把带生成标记的引用读成成果，由同一文件的 `restoreOutputs` 调用。生成标记字段只在 `FileReferenceWire`（只供读取）和 SQL 行读取的 `normalizeLegacyVideo` 中出现。guard：`scripts/architecture-boundaries.test.mjs` 的 “older history's output shapes are read in one module…”，附违规样本。
- **owner**：Product Control 持有的 Task aggregate。
- **为什么需要**：0.3.9 及之前的版本按来路把成果写成两种记录。
- **边界**：旧交付形状只认那五个键，多一个少一个都拒绝；生成标记只认既有组合；同一 Run 已有同一路径的成果时不转；没有标记的更老记录不补猜；写出永远是新形状。旧记录只要历史还在就要能读，所以长期保留。

### 历史中的旧工具名 DeliverFile

- **类型**：长期。
- **做什么**：呈现工具改名为 `PresentFiles` 之前，历史里的工具记录名为 `DeliverFile`。过程行的工具类别映射把两个名字归到同一类（`deliver_file`），界面文字不变；旧调用只有一个 `path`，仍作为它的过程目标显示。旧工具结果文本（`{"status":"delivered",…}`）只在过程详情里当文本显示，不解码。合同见 [Product 架构](product-architecture.md#43-workbench-历史存储)。
- **代码**：`src/product/task/view.zig` 的 `toolKind` 中 `DeliverFile` 一项和 `runningTarget` 对旧 `path` 的读取。guard：`scripts/architecture-boundaries.test.mjs` 的 “the tool's name before PresentFiles is read only where a step's kind is named…”，附违规样本。
- **owner**：Product Task 的过程投影。
- **为什么需要**：工具名在历史里是普通文本，0.3.9 及之前的 Task 都可能带这个名字。
- **边界**：只用于显示历史里的步骤；`DeliverFile` 不是当前工具，不在常规工具名单里，按旧名记住的拒绝不迁移、改名后不再匹配。继续这样的旧 Task 时，模型在历史里看到当前工具表没有的工具名，两种协议都接受这样的历史（`zig build test-generate-image` 中 “a checkpoint whose Session called DeliverFile restores…” 的两个用例）。只要历史还在就要能读，所以长期保留。

### 定时任务旧间隔规则的编辑

- **类型**：长期。
- **做什么**：新建菜单只提供单次、每天、每周、每月；已有的固定间隔定时任务在编辑时保留原种类，可以继续编辑，不被静默转换。界面规则见 [UI 设计规范](ui-design.md#55-定时任务)。
- **代码**：`frontend/src/features/scheduled-tasks/ScheduleRecurrencePicker.tsx` 的 `legacyKind`，由 `ScheduledTasksPage.tsx` 按所选定义传入。固定间隔本身是 Host 现行支持的规则，不属于本项。
- **owner**：Renderer 定时任务 feature。
- **为什么需要**：0.1.0–0.2.11 可以新建固定间隔的定时任务，0.2.12 起新建菜单不再提供。
- **边界**：只对已存在的固定间隔定义显示该种类，新建时不提供。用户保存的定义不随升级改写，所以长期保留。

### 共享之前的任务

- **类型**：长期。
- **做什么**：没有共享会话绑定的任务照旧只从自己的 checkpoint 恢复，不生成共享副本，也不转成共享任务。规则见 [Product 架构](product-architecture.md#410-共享会话)。
- **代码**：`src/product/task/policy.zig` 的 `savedSessionToOpen` 对没有绑定的任务返回 `none`；这些任务的每一轮 `shared_copy` 都是 `unknown`，不当成已存。测试在 `src/product/task/sharing/opening.zig` 和 `src/product/task/sharing/adoption.zig`。
- **owner**：Product Task。
- **为什么需要**：打开共享会话之前的版本创建的任务没有绑定，checkpoint 里也没有共享副本的内容标识。
- **边界**：定时任务建的任务、共享目录用不了时建的任务走的是同一条路，所以它不只服务旧数据，长期保留。不按时间或版本猜一个任务该不该共享。

## 现有条目的已知情况

[隔离](#隔离)和 guard 规则只约束新增的过渡兼容。现有条目不为隔离改造，按各自的删除条件到期删除。下面记录它们不满足隔离规则的事实，作为已知情况：

- **Inno 安装迁移**：`migration.nsh` 同时承载长期钩子（安装日志、`close-running.nsh` 的 include）和迁移，没有独立模块；Inno 卸载键与 `InnoMigration` 字面量没有 guard；`scripts/ci/windows-migration.ps1` 把 NSIS 安装、修复、卸载测试和迁移场景混在一起；Inno 时代的身份借用安装器退役旧安装的 `MW_LEGACY_ID`，那一项删除时，如果这项还在，要把这个值写回 `migration.nsh`。
- **历史库一次性导入**：`Store.legacy` 的 `wire.FileStore` 同时持有数据根写锁和所有 SQL 文件操作的目录句柄；framed 编解码还被大量测试当作序列化工具。删除时要先把这两项移出。现有 guard 只管旧 store 的 commit 和 recover，不限制 `workbench-history.store` 字面量。
- **其余过渡项**：都写在各自 store 的现行模块里，没有独立模块和 guard。
- **旧版本留下的程序目录**：是数据目录登记表里的两项和清理时的一份名单，没有独立模块和 guard。**为旧版发布浏览器清单**是发布步骤，不是代码。
- **所有登记项**：模块注释都没有写删除条件。

## 删除时评估的残留

以下代码服务的旧形式没有对外版本写出过，或写出的数据到不了新版本。按[范围](#范围)它们不是过渡兼容，不登记；可以删除，删除前按[删除](#删除)规则由用户评估：

- MCP 配置 schema 1 迁移，以及只由它产生的「未批准」连接状态和批准命令链：0.1.0 已经写 schema 2。
- 历史中 `generated_video` 呈现值的转换：旧值和新值在同一个版本（0.2.12）中引入。
- Models 退役字段 `metadata.limits` 的读取：字段在同一个版本（0.2.3）中加入和退役。
- 定时任务的每小时、每年日历规则分支和缺少 `days` 的日历规则：日历规则、`days` 与现行新建菜单都在 0.2.12 中引入，新建菜单从未提供每小时和每年（推断）。删除时同步改写[产品需求](requirements.md)里「已有每小时、每年规则」的说法。
