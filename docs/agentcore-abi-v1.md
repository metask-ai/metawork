# MetaWork AgentCore ABI v1 合同

Metask AgentCore 是外部依赖，官方 bundle 的 header、typed SDK 和 manifest 定义其 API、ABI layout 与 ownership。本文只定义 MetaWork 的获取、锁定和接受规则；运行时集成见 [AgentCore 集成契约](agentcore-integration.md)，验证入口与平台证据见[验证规范](validation.md)。

## 1. 范围与机器真源

MetaWork 从 `@zogien/agent-sdk` 的 npm 平台包直接消费官方 `bindings/zig` 和静态库。支持 macOS 与 Windows MSVC 的 arm64、x64 目标。仓库根 `package.json` 指定 SDK 精确版本，`package-lock.json` 固定各平台包的版本和完整性。

MetaWork 接受 ABI v1 revision 39。Host 将 `RuntimeConfigV1.progress_updates` 保持为 0，关闭工具运行期间的进度提醒。

执行进程创建 Runtime 时，通过 `RuntimeConfigV1.settings` 将 `RuntimeSettingsV1.state_dir` 设为应用数据目录下 `agentcore/` 的绝对路径。Core 在此读取 `models.toml`，并把 Session 的工具输出 artifact 保存在 `agentcore/sessions/<Session 编号>/`（即应用数据目录下的 `agentcore/agentcore/sessions/`）。不共享的 Task 不打开 Core 的对话保存；`delete_session` 管不到它们的目录，由 MetaWork 随 Task 删除，规则见 [Product 架构](product-architecture.md#45-checkpoint-transaction)；共享的 Task 见[与 MetaCodes 共用的会话目录](agentcore-integration.md#与-metacodes-共用的会话目录)。历史 artifact 保留在原目录，恢复旧 Task 时，对这些文件的引用可能无法读取。

`workspace_home` 仍指向用户主目录。执行进程及其工具子进程按父进程环境继承 `METACODES_HOME`（包括未设置的情况）。Host 在每次启动执行进程前原子写入只有说明注释的 `models.toml`，使上下文窗口只取 Host 声明和协议默认值。目录或文件准备失败时终止本次启动。

### 1.1 官方发布来源与手动更新

升级由用户指定版本，在同一变更中修改 `package.json` 的精确版本、更新 `package-lock.json`、完成集成适配和[恢复验收](#3-调用与恢复验收)。版本只接受 `major.minor.patch-fork.N`。ABI revision、required surface、symbol 或稳定外部格式变化须用户显式批准。回退时整体回退 MetaWork 变更与对应产物。

## 2. 安装与构建

在根目录执行 `npm ci` 安装宿主工具及本机平台包。交叉构建前执行 `npm run deps:target -- <target-id>`，npm 按同一份 lockfile 将依赖安装到 `node_modules/.metawork-targets/<os>-<cpu>`。再次执行根目录的 `npm ci` 后须重新准备交叉目标。

dev、check、测试、构建及打包按 resolved target 选取平台包，检查安装版本和所需目标，缺失或过期时输出对应的 npm 修复命令。Node 绑定不参与构建。Agent Session 链接静态库，开发构建和正式包均部署包内 ripgrep 及其许可证。真实 Glob/Grep 验收须不依赖外部 rg。

官方 SDK 在 `Api.discover()` 时检查 ABI 版本、revision、表结构与所需入口。MetaWork 在编译时断言已接受的 ABI revision。进程握手使用实际 manifest 的摘要识别构建。

## 3. 调用与恢复验收

Agent 按官方 SDK 的 borrowed/owned memory、callback、status/result 和 release 合同消费依赖。Host 侧身份、并发与失败收口约束由[集成契约](agentcore-integration.md)定义；每种返回怎么处理见 [RunResult 与 StopReason](agentcore-integration.md#10-runresult-与-stopreason)，产品终态的映射以 `src/product/task/policy.zig` 为准。

升级必须保留既有产品历史与 checkpoint。使用上一版 Core 导出的非空原始 checkpoint，交给新版官方 restore，核对 Session identity、运行及 checkpoint 元数据，再实际执行一轮证明旧 Conversation 被消费。不能以空 Session 恢复替代；失败时保留原始 bytes 并明确报错，不解析、改写 checkpoint 或静默创建空 Conversation。

跨版本验收使用同一套恢复探针，在旧、新 checkout 中分别执行 `npm ci` 安装对应的 Core。先在旧版设置 `METAWORK_CHECKPOINT_EXPORT` 为绝对路径，运行 `node scripts/run-agentcore-restore-probe.mjs`。再在新版设置 `METAWORK_CHECKPOINT_RESTORE` 为同一路径，运行同一命令。若旧 checkout 的探针参数不同，导出时遵循该版本的验收命令。保留原始 checkpoint 及同名的 `.json` 身份记录。探针用本地 Provider 触发 Glob、Grep，核对恢复后的下一次请求包含旧工具调用、对应结果和新输入。

未发布的 Core 构建在 AgentCore 仓库中验证。MetaWork 探针使用本机已安装的 npm 平台包。

接受产物须验证官方 SDK 的 discovery/link/run、required table/entry/layout/reserved fields、callback identity 与 ownership，以及 operation-specific status/result 的拒绝路径；probe 前后产物内容保持不变。具体用例、命令和平台矩阵由[验证规范](validation.md)维护；没有对应 exact artifact 或跳过真实 AgentCore 调用不能报告通过。
