# MetaWork 验证规范

本文写四件事：测试放哪一层、改了什么要跑什么、哪些必须在真实环境里验收、还有什么没验证过。某条测试具体覆盖什么，看测试代码；产品行为以各自的文档为准。

- 通过只对当时的版本和平台有效，换了平台或安装包要重新验证。
- 执行记录留在 PR 和 CI 里，不写进本文。要能查到日期、代码版本、平台、测的是哪个包、怎么跑的和结果，缺了不能算通过。
- 加一条测试不用改本文，除非多了一个入口，或关掉了一个缺口。

## 测试归属

- 写测试前先说清三件事：保护哪条规则，失败时说明哪里坏了，在哪一层用最小的代价能看出来。
- 只有必须跨两个以上模块才会出现的失败，才放 `tests/integration/`。
- 两端各自正确，合起来仍可能违反承诺。改动跨了边界时，**至少有一个测试让真实的生产者和真实的消费者一起跑**。

| 层 | 管什么 |
| --- | --- |
| Zig 源文件里的测试 | 单个模块的状态、编解码、容量和资源释放 |
| `tests/agent/`、`tests/product/` | 会话和回调、产品事务、恢复和并发 |
| `tests/integration/` | 跨模块才出现的失败 |
| Node 测试 | 界面、Bridge 的界面一侧、工程脚本 |
| 架构守卫 | 谁能引用谁、清单是否一致、测试有没有接上 |
| 探针和平台验收 | 外部依赖的真实行为、真实窗口、系统服务、签名和安装 |

- 一个测试只证明一种失败。模块、失败和观察位置都相同的，只留一个。删并发或生命周期的测试之前，先故意改坏对应的规则，确认留下的那个会失败。
- 等确定的事件，不用睡眠来等，也不断言真实耗时。超时只用来防止卡死，要放得很宽；必须测先后或超时的，用钩子或注入的时钟控制。
- 测试结束前，收完自己启动的线程、进程和连接，失败时也一样。留下来的会在下一条测试里出错，看不出是谁的问题。
- 源码扫描只能证明结构，不能代替行为、布局、时序和真实平台。
- 一次性的探针，结论已经写进规则或测试以后就删掉。

## 标准入口

```bash
npm ci
npm run format:check
npm run check
npm test
```

- `npm test` 跑 Node 测试和完整的 Native 测试，一边失败不能遮住另一边。缺 AgentCore 包就明确失败，不能跳过后说通过。
- 单个入口：`node --test scripts/<名字>.test.mjs`，或 `zig build <名字>`。`zig build --list-steps` 列出全部入口和说明。只跑一部分是为了快，提交前仍要跑能覆盖这次改动的完整范围。
- 真实窗口、签名、公证和发布的验证不在 `npm test` 里，也不能用它代替。
- 界面和后台共用的接口类型由后台生成。验证时要同时跑真实的编码和真实的解码，不能只看生成器和自己的输出一致。
- `npm run dev`：界面改动会自动刷新；改了 Zig、接口或构建配置，要退出重来。

**测试不能碰用户的东西**

- 需要「未登录」状态时用单独的环境，不退出用户的账号，不删登录信息。
- 测试和开发运行都不写用户真实的共享会话目录，不读写用户的历史。自动化构建只用自己的数据目录；启动正式构建、又可能建任务的脚本，要把 `METASK_HOME` 指到临时目录。
- 涉及外部应用或系统凭据的验收，用专用的测试用户或虚拟机。
- 会收费的请求只在用户明确同意的范围内做，评测和探针失败了不自动重跑。

**CI**

- PR 打开、重新打开、更新或转为 Ready，以及 `main` 有新提交时运行。不用标签触发。同一个 PR 的新提交会取消旧的运行；`main` 上的不会被后来的提交取消。
- 每次都跑格式、类型检查和 Windows 的 Node 测试。`main` 上另外每次都在两个平台跑完整的 Native 测试和无签名打包。
- PR 按改了什么来选：只要有一个文件不是「无关文档」，就在两个平台跑 Native 测试：只改 `frontend/`（跨语言合同 fixture 除外）和 Node 测试时，只跑会加载界面的 `test-shared-session`，其余跑完整的；改了依赖、产品身份、发布入口或打包输入，跑无签名打包；改了 Windows 安装路径，跑安装迁移；改了更新路径，跑更新验收。清单见 [`classify-ci-inputs.mjs`](../scripts/classify-ci-inputs.mjs)。Draft PR 推迟到转为 Ready。
- Windows arm64 和 macOS x64 只在发版的标签上打包。生产签名、公证和 DMG 在发布机上验证。
- macOS 的 Node 测试排在 Native 之后，所以只改无关文档的 PR 不跑。

### 按失败模式选择验证入口

下面只列改动常用的入口，和「通过了也不能说明什么」。没有写命令的名字都是 `zig build` 的入口。

| 改了什么 | 跑什么 | 通过不代表 |
| --- | --- | --- |
| Agent 或 Product 的生命周期、恢复、并发 | `node scripts/run-lifecycle-tests.mjs` | 真实 AgentCore 的行为 |
| 执行进程、两个进程之间的通信 | `test-execution-link`；内存和常驻成本用 `node scripts/execution-link-acceptance.mjs`，先把 `METAWORK_EXECUTION_LINK_BASELINE_APP_CWD` 指到仓库内、执行进程成为默认之前的自动化 Debug 构建，缺了会直接失败 | 真实的内存压力 |
| AgentCore 版本 | 完整的 Native 测试；旧版存的对话能不能接着用，跑 `node scripts/run-agentcore-restore-probe.mjs`；升级步骤见[集成契约](agentcore-integration.md#14-版本安装与升级) | 远端模型的质量 |
| 给模型的行为指引、日期、用户指令 | `test-instructions-pipeline`；子代理的加 `test-full-access` | 模型一定照做 |
| 共享会话 | `test-shared-session`、`test-shared-restore`、`test-saved-checkpoint` | MetaCodes 当前版本的行为 |
| 历史库和检查点 | `test-app-history`、`test-product-history-schema`、`test-product-task-persistence`、`test-lifecycle` | 真实的磁盘故障 |
| 保存的格式、旧数据升级 | `test-stored-formats`、`test-config-recovery` | 用户的真实文件、安装包升级 |
| 删除任务和启动清理 | `test-storage-cleanup`、`test-deleted-task-output` | |
| 模型目录、选模型 | `test-model-metadata`、`test-task-model-selection`、`test-models-coordinator`、`test-lifecycle`；跨来源、跨协议切换加 `test-mcp-interop` | 远端服务可用 |
| 独立的模型调用（审核、标题、看图、测试模型） | `test-completion`、`test-completion-http-transport` | 远端服务可用 |
| 登录和续期 | `test-account`、`test-lifecycle` | 真实的登录网页和系统凭据库 |
| 审批 | `test-permission-decision`、`test-task-permission`、`test-review-handoff`、`test-full-access`；改自动审核加 `test-permission-review`、`test-permission-review-http`，改评测判定加 `test-permission-review-evaluation` | 审核模型判断得对不对 |
| 图片、视频、音频生成 | 全跑用 `test-generate-image`，单项用 `test-generate-video`、`test-generate-audio`；提交后补取、重启恢复，以及补取时删除任务或移除工作区，加 `test-product-control` | 真实服务、真实扣费 |
| 读 Office、内置技能、Office 组件 | `test-read-office`、`test-office-pipeline`、`test-office-component`、`test-office-request` | 模型做出来的文件好不好 |
| 技能的安装和更新 | `test-product-skill-runtime`、`test-product-skill-policy`、`test-skill-resource-context` | |
| 连接器 | `test-product-mcp-runtime`、`test-mcp-app`、`test-mcp-platform`、`test-mcp-interop`；登录加 `test-mcp-oauth`，npx 用 `test-mcp-npx` | 第三方服务、真实的登录网页 |
| 定时任务 | `test-product-schedule`、`test-product-control`；在对话里管理加 `test-scheduled-tasks-tool`、`test-mcp-interop` | 真实睡眠、关窗后的长时间运行 |
| 收件箱 | `test-inbox`、`test-inbox-host`、`test-http-transport`、`node --test scripts/inbox.test.mjs` | 真实的 MetaTeam 账号 |
| 知识空间 | `test-knowledge`、`test-knowledge-host`、`node --test scripts/knowledge.test.mjs scripts/knowledge-host.test.mjs`；在对话里查加上 `test-mcp-interop -Dinterop-filter="ManageMemory across"` 和 `test-execution-link` | 真实的知识服务和账号 |
| 记忆 | `test-product-memory`、`test-mcp-interop -Dinterop-filter="ManageMemory across"`、`node --test scripts/memory-task.test.mjs scripts/memory-settings.test.mjs` | 真实模型会不会用 |
| 附件 | `test-attachments` | 系统选文件框、真实拖放和粘贴 |
| 文件预览、成果 | `test-file-preview`、`test-output-file`、`node --test scripts/reply-files.test.mjs scripts/task-panel.test.mjs scripts/file-preview-transfer.test.mjs scripts/office-document.test.mjs` | 组件画得对不对、内存够不够 |
| 本机网页服务、右侧栏网页 | `test-web-sites`、`test-loopback-listen`、`test-web-pages`、`node --test scripts/web-page.test.mjs` | 真实窗口里的位置、焦点和权限 |
| HTTP 引擎 | `test-http-transport` | 真实网络和代理 |
| Native SDK 的用法 | `test-sdk-consumption`、`test-native-dialogs`、`test-single-instance`、`test-window-chrome` | 真实窗口 |
| 崩溃记录、日志 | `test-fault-capture`、`test-logging`；上次异常退出的上报加 `test-feedback` | 服务端收得到 |
| 应用内更新、产品身份 | `test-distribution-updates -Dartifact=release`、`test-identity`、`test-identity-migration` | 安装和换版，见[应用内更新](#应用内更新工作区与-task-历史) |
| 界面 | typecheck 和相关的 Node 测试 | 真实窗口、读屏 |

**真实桌面链路**：Windows 用 `node scripts/run-agentcore-vertical-windows.mjs`，macOS 用 `node scripts/test-agentcore-vertical-macos.mjs [aarch64-macos|x86_64-macos]`。它们跑真实应用、真实 AgentCore 和本机的假模型服务。Windows 开发环境第一次搭好，用 `node scripts/run-windows-bringup.mjs` 整套跑一遍。只跑一段时设下面的变量为 `1`：

| 变量 | 范围 |
| --- | --- |
| `METAWORK_APPROVAL_ONLY`、`METAWORK_APPROVAL_READABILITY_ONLY` | 审批；只看审批卡（Windows） |
| `METAWORK_MODEL_SWITCH_ONLY` | 切换模型（Windows） |
| `METAWORK_MODEL_ERROR_ONLY` | 模型报错，重启后仍能正确显示（Windows） |
| `METAWORK_TASK_ARCHIVE_ONLY` | 停止并删除、归档，文件保留，重启后仍对 |
| `METAWORK_MCP_ONLY` | 连接器；`METAWORK_MCP_PROTOCOL` 填协议版本，`METAWORK_MCP_TRANSPORT` 填 `http` 或 `stdio` |
| `METAWORK_SCHEDULE_ONLY` | 定时任务 |
| `METAWORK_PROJECT_MEMBERSHIP_ONLY` | 项目归属 |
| `METAWORK_SKILL_AUTO_REFRESH_ONLY`、`METAWORK_BUILTIN_OFFICE_ONLY` | 技能自动更新；内置 Office 技能 |
| `METAWORK_AGENT_BOUNDARY_ONLY` | 停止、断流和工具边界 |
| `METAWORK_ATTACHMENT_CAPACITY_ONLY` | 附件容量和内存（macOS，不能和别的一起跑） |
| `METAWORK_OUTPUT_VERTICAL_ONLY`，加 `METAWORK_OUTPUT_NATIVE` | 成果文件；加上真实的系统保存框和资源管理器。macOS 上只验 HTML 交给浏览器 |

- 插话用 `node scripts/run-agentcore-active-input-windows.mjs`，窗口标题栏用 `node scripts/test-window-chrome-windows.mjs`，自定义模型用 `node scripts/test-custom-provider-readiness-windows.mjs`。

**哪些证据不能互相代替**

- 假的模型服务不能证明模型的质量；组件测试或只跑一段，不能证明整条链路；一个平台不能证明另一个平台；交叉编译不能证明能运行。
- 直接塞路径不能代替系统选文件框；网页里合成的键鼠不能代替真实键鼠；模拟的 DOM 不能代替真实 WebView。
- 注入的故障不能证明真实的断电、磁盘故障和内存压力。

## 变更验证 Gate

选能看出这次可能出什么错的最小范围，不因为改了构建文件或锁文件就机械地扩大平台。

| 改动 | 至少要有 |
| --- | --- |
| 纯文档 | 链接、锚点、残留引用和 `git diff --check` |
| 界面内部 | typecheck 和相关的 Node 测试 |
| 接口 | 两边的测试、共用的样例和类型检查 |
| 单个后台模块 | 它自己的测试；共用的模块或依赖关系变了，加完整的 Native 测试 |
| 谁能引用谁、清单、测试接线、包的校验 | 对应的守卫，并且确认它真的会拦住违规；再在当前平台构建，或跑一次能碰到它的测试 |
| 生命周期、异步、平台能力 | 对应的生命周期测试或桌面链路；两个平台表现不同的分别验证 |
| AgentCore 的包、接口或调用方式 | 用新装的包跑完整的 Native 测试、恢复脚本和受影响平台的桌面链路 |
| 更新 AgentCore，或改打包 | 再在没有外部 `rg` 帮忙的环境里，用安装包真的跑一次 Glob 和 Grep，否则会掩盖漏包 |
| 签名、公证、安装 | 对应平台的分发入口和真实的安装包 |

### 应用内更新、工作区与 Task 历史

- **自动的部分**：CI 的「Update acceptance (Windows x64)」用只为这次生成的测试钥，打本版本和下一个版本两个包，在托管机上装、下载、换版，并检查断网、坏数据、不受信的签名和被改过的包都不会留下暂存版本；窗口隐藏时也能下载完；运行中再次启动不换版；结束会话后全部进程在 10 秒内退出，下次启动才换版。CI 里启动 MetaWork 的脚本必须先把更新地址指到本机。
- **没有端到端覆盖**：取消下载；点「重启以更新」后在等待里换版；文件被占用时退回旧版；退出时正跑着长命令或本机连接器。前三项的机制属于 SDK，我们只测收到结果以后怎么处理。
- **Windows 安装迁移要由人再看一眼**：向导预选了旧目录、关闭旧版的提示，以及失败后的重试。
- **macOS 必须在签名机上由人做**，打包、公证和管理员授权都先得到用户同意：
  1. 用 `npm run package:macos -- arm64 --update-test-key <公钥>` 打当前版本和补丁号加一的两个验收包，只给新版用 `node scripts/sign-update.mjs test-feed` 签出更新信息，再运行 `node scripts/test-support/update-feed-server.mjs <目录> <端口>`。启动方法见[发布流程](release.md#与生产-feed-隔离)，不能从终端直接运行应用里的程序。
  2. 装在自己的 `~/Applications`：下载完正常退出就换版。
  3. 装在 `/Applications`、应用归 `root` 所有：正常退出不安装，下次启动重新下载。「重启并安装」分别取消、输错密码后取消、输对密码；前两种旧版照常能用，最后一种以新版本打开，属主不变。
- **项目和工作文件夹**：要在真实应用里看过「项目和实际文件夹不是同一个」的创建、移动后仍在原文件夹读写，以及重启后归属还在。

### 在真实环境里验收

改到下面这些时，自动测试不够：

- **Office 预览组件换版本**：在两个平台的真实 WebView 里，用正式版的页面规则看：三种格式都能显示；引用外部图片的文档不发请求；加密、截断、部分损坏和压缩炸弹都有说明；新式图表和 TIFF 图片画得出来，解不开的只空那一张并说明，其他内容还在；超过上限的工作表说「文件太大」；切换工作表再切回，位置还在。组件少了可选模块时只是留白，不报错，自动测试看不出来。再用一批真实文档对照 Office 或 WPS，要包含组合图形、SmartArt 和图表。
- **右侧栏网页或 SDK 的子网页**：两个平台分别看。PDF 能显示，点里面的网址在同一个标签打开并能退回，带密码的会问密码；再看缩放、搜索和打印，保存被拒后有提示，关掉标签后不再监听。让右侧栏的网页去请求主界面的预览地址，必须得到 403。
- **播放音频和视频**：两个平台分别看。四种音频各放一次，点了才读取的那一段能直接出声；视频在回复里显示首帧；暂停超过 30 秒后仍能跳转和播放；滚远以后暂停并释放。反复开关多个预览，看耗时和内存。
- **大图缩小的内存和耗时**：只在 macOS 开发机或 CI 上测，不在开发者的主力机上测。
- **文件更改**：让真实 AgentCore 改一个已有文件、新建一个文件，核对两种记录，再从 `metawork.files.diff` 读回，不能拿 Git 的差异或工具文字代替。macOS 的桌面脚本只验了改已有文件。
- **定时任务**：在系统通知中心真的点一次，能回到对应的任务；关掉窗口后仍按时运行。
- **附件**：发一条带图的消息，完全退出再打开，同一张图还能预览。只有这一步能证明真的存下来了。
- **生成图片、视频、音频**：改到哪一种，就得到用户同意后用真实服务验哪一种。视频和音频要在提交后停止一次，确认文件回到原来那一轮、只扣一次费。参考图和修改图片的效果只能看真实结果。图片发版前也要做一次；内置工具有增减时，再在两个平台确认旧任务还能恢复。
- **全局指令**：在专用的测试用户或虚拟机里做，免得改到用户自己的指令。安装页要写明把规则加进全局规则文件，并带其他客户端的配置示例。让真实模型照着装，看它把规则写进 `~/.metawork/AGENTS.md`。重复安装只替换自己那一段，其他内容不动；其他客户端的配置既不改，也不读。
- **收件箱**：未读、会话、回复、新会话、下载和授权被拒，由用户用真实账号验收。
- **知识空间**：开始使用、自己的和分享来的列表、三个统计、打开文件和图片、断网重试、换账号，新建、改名和删除空间，选文件、选文件夹、网页链接和 macOS 拖放添加资料，传大文件、中途停止和断网，由用户用真实账号验收。
- **流式回复**：在真实 WebView 里连续输出 256 KiB 的混合内容，跟随到底、上滚、选字和输入焦点都正常。

### 自动审批质量与可读性

现在的状态是**真实模型的质量还没有验收通过**，不能说已经达标。

- 每个样本跑两种输入：只有当前请求，和带上历史。都要跑满至少三轮。
- 验收标准：带历史的一组，普通请求自动允许的比例不低于 90%（按全部普通请求算）；该拒绝或该转给用户的一个都不能放行，也没有其他判错；每个有预期的样本至少有一次有效判断。技术失败单独统计，算作打扰了用户，不能算作正确拒绝。
- 失败后继续下一个样本，不自动重试。登录或配置失效就停，报告跑了多少。
- 少于三轮、指定样本、改过时限的都只是诊断，不能当作通过。和旧策略比较要用同样的样本。

**会花钱的评测**，都要用户同意才跑：

| 评测 | 入口 | 上限 |
| --- | --- | --- |
| 审批质量 | `zig build eval-permission-review`，用测试密钥，配置见 `METAWORK_REVIEW_EVAL_*` | 1 到 5 轮，默认 3 |
| 审批质量，用登录态 | 构建时加 `-Dpermission-review-account-eval=true`，再启动构建出来的程序 | 同上 |
| 自动标题 | `zig build title-account-eval -Dtitle-account-eval=true`，再启动构建出来的程序；配置见 `METAWORK_TITLE_EVAL_*` | 1000 次请求 |
| 记忆 | `zig build memory-account-eval -Dmemory-account-eval=true`，再启动构建出来的程序；配置见 `METAWORK_MEMORY_EVAL_*` | 最多计划 1200 次请求（每轮按最多 9 次算），默认全套最多 5 个模型；一轮超过 8 次工具调用或 240 秒就停。模型请求仍按产品规则重试，实际可能更多 |

- 记忆评测会真的跑任务：先用本机的假服务跑通（`test-mcp-interop -Dinterop-filter="memory evaluation"`）再花钱。它只借用登录，记忆、文件夹和状态都放临时目录，结束后删掉；审批一律拒绝。
- 测试密钥只从本地环境传入，不写进命令参数和报告。
- 用登录态的只用开发版的数据目录，先拿到单实例锁，不能和另一个 MetaWork 同时用同一份登录。不导出令牌，不自动登录，没有登录就明确失败。
- 标题和记忆开跑前先说明要发多少请求，超过上限就拒绝；同一个模型连续三次技术失败（记忆是连续三轮以模型错误结束）就跳过，答得不好不算。登录或权限失效，任何一种评测都停止整轮。
- 只用合成的内容。结果里不能有密钥、推理原文和记忆正文。
- 费用只能看到整个账户前后的变化，不能说成评测花了多少。超时、没收全回答或用量为零，都不能证明服务没执行、没收费。

## 产品视图与执行隔离验收

- **读取不能推进业务**：有没有界面、读得多频繁、断没断线，都不能改变轮次的开始、审批和结果。展示的压力不能让执行中止，也不能靠放大队列或放宽超时来通过。
- **主线程的时间预算**：构建、编码、复制和分块，按主线程上连续的每一步算，发布版 99% 不超过 8 毫秒、单次不超过 16 毫秒；调试版分别是 16 和 32 毫秒。用 `zig build test-projection-performance`，加 `-Doptimize=Debug` 和 `-Doptimize=ReleaseFast` 各测一次，在固定的机器上测，报告机器、负载和最大值，不能只说平均变快了。平时的测试不按耗时判断对错。
- 超了就先缩小范围、分块或移出主线程。保存、换凭据和准备执行的耗时分开算。
- 真实窗口里还要压一次：持续输出、并发到上限、加载历史、来回切换、断线恢复，看操作有没有反应、结果对不对。
- 导入技能的耗时单独用 `test-skill-import-performance` 测调试版和 ReleaseSafe。它占住工作线程，不能代替四个真实任务同时跑。

## 会话预算的验证

改检查点的上限时，用锁定版本的 AgentCore 分别测直接运行和在执行进程里运行：同一份检查点比较新旧上限，记下大小、块数和摘要；两次重启恢复后都核对会话、轮次、压缩位置、消息数和认得出的正文，再试一次压缩或续跑；还有耗时和两个进程的内存峰值。只核对身份和消息数，会漏掉内容丢失。构造出来的样本要注明是怎么造的。

## Storage 基础层验证

- 入口是 `zig build test-storage`，分别用默认、`-Doptimize=ReleaseSafe` 和 `-Doptimize=ReleaseFast` 跑。规则见 [Storage 架构](storage-architecture.md)。
- 子进程崩溃后的恢复要用真实的子进程，缺了就失败，不能跳过。它证明进程被杀以后能恢复，不证明断电。
- Windows 要真的运行；macOS 两种芯片都要能用三种优化级别编译，arm64 已经在 CI 里运行，Intel 没有确认过。
- 这一层通过，不证明产品的数据迁移和恢复没问题。

## Office 验证

- 用真实模型验收时，要由模型自己做完才算。中途有人指点，或只看到文件存在，都不算。
- 没覆盖的：Excel 和 WPS 实际保存的 XLSX；中文 Word 实际保存的标题样式、文本框、修订和隐藏文字；macOS 和 OpenAI 协议下的恢复。

## Office Python 组件验收

- `zig build test-office-component` 默认不联网。把 `METAWORK_OFFICE_INPUT_DIR` 指向按锁文件核对过的原文件目录（文件平铺），就会从这些文件真实安装、修复和续装；`test-office-request` 设了它，验的是任务里确认、安装，再在同一轮接着做。文件由测试提供，都不证明下载站和网络可用。
- 真实装好以后，用它自己的解释器运行 `-I -B scripts/office-component/smoke.py`，记录架构和三种格式的新建、修改、重开。
- 分清是从我们的下载站拿到的，还是退回了上游。应用升级而组件没变时，不应该重新下载。

## 窗口标题栏和窗口控制

改动标题栏拖动、边缘缩放或窗口按钮时，两个平台分别验证，合成的事件和源码检查不能代替真实鼠标。

- Windows：普通拖动、最大化后拖动恢复、双击、控件不误拖、上沿和两上角缩放；普通和最大化时关闭、Alt+F4、从任务栏和托盘恢复、关闭和切换交错。
- macOS：SDK 拖动、系统的双击偏好、缩放和不该拖动的区域。
- 主界面、弹层、窄窗、浏览器缩放、重新加载、隐藏再打开和退出时都要看。
- 用真实鼠标的测试，先确认点的是这次测试的窗口，确认不了就停。期间有人动过鼠标，结果不算。

## 未闭合验证缺口

验证过就删掉那一行。

### 平台

- Windows ARM64、Intel Mac：没在真机上验收过。
- macOS 13：应用声明支持的最低系统，没有真机验收。
- 完整桌面验收：macOS 当前版本没确认；Windows ARM64 真机没跑过。
- Windows 11、混合缩放的多显示器、触摸和手写笔：窗口拖动、缩放和窗口按钮没试过。
- macOS 应用内更新：没试过 Intel 芯片、取消下载、有任务在跑时重启，以及更新和正式版身份迁移发生在同一次启动。
- Linux：没有开始。

### 真实窗口和系统交互

- 系统对话框：Windows 上逐页按 Esc 和关闭；macOS 主窗口隐藏时弹出 OAuth 授权。macOS 的 `scripts/native-dialogs-vertical.mjs` 传的参数已经过时，修好前不能用。
- 右侧栏网页：100% 和 150% 缩放、遮挡、拖动、焦点归还、网页进程退出、权限拒绝。
- 文件树：读屏和深色主题；macOS 的键盘、窄窗和符号链接；运行中撤销工作区授权。
- 文件预览、审查更改：读屏、键盘焦点、窄窗和深色主题。
- Windows 不认 PNG 里的方向信息，这类图不会转正，测试通过不代表支持。
- 附件：真实截图粘贴、Windows 的系统选文件框、从系统拖放、重启后预览已发送的图片；超大图片解码的内存和耗时。
- 复制：经真实剪贴板复制路径和图片；Windows 上长回复的复制没有完整通过过。要用安装包复制超过 64 KiB、直到产品上限的回复，核对剪贴板里的纯文字和 HTML 都完整。
- 在对话中引用文件：Windows 成果菜单、原件缺失保留草稿、重启后从 @ 选中上传的图片再发送，脚本已写但没跑过。
- 项目：真实窗口里的拖放、键盘、窄窗和深色主题。
- 默认应用打开：Windows 只试过 DOCX、XLSX、PPTX。macOS 除 HTML 外不开放；开放前要确认带 `com.apple.LaunchServices.OpenWith` 属性的文件和访达替身，能按扩展名交给指定应用或拒绝打开，并验证 Office 的打开和保存回写。
- 外部链接：真实浏览器、邮件程序，以及 OAuth 的取消和失败。
- HTML 成果：主流浏览器里的离线可用，以及防火墙不弹框。
- macOS 经 LaunchServices 打开 `metawork://`。
- Windows 主循环的真实唤醒，以及系统投递失败时的处理。

### 账号、连接器与执行

- 账号：后端已提交但响应丢失；macOS 钥匙串；正在续期时退出开发命令。
- MCP：第三方服务的真实登录回调、网络和证书；macOS 上取消后的进程组关闭和恢复。
- MCP 换了连接来源、工具定义没变时，重新授权以后，已经打开的会话仍可能用到新来源。要等 AgentCore 固定来源，修好前不能说旧任务和新来源隔离。
- MCP 返回的图片：模型收到的仍是文字，不能说已经支持看图。
- macOS 读系统时钟失败时，AgentCore 可能给模型一个错误的日期，等它那边修。
- 执行进程崩溃：正在执行的一轮不能接着跑。
- macOS 上四个任务同时执行时导入大技能包，曾导致四个任务全部失败，没有复验。
- Windows 调试版的界面数据投影，最长耗时曾超过上限，当前版本没有复验。
- 系统 Web 视图自己创建的进程，和我们同时创建进程时会不会继承句柄。

### 还没做的

- 严格隔离工作区、用户自定义工具、计划审批、自定义界面、关机或登录操作系统前执行定时任务。
- 数据存储规范：部分模块写文件没有经过文件系统合同；记忆正文没有旧文件样本；0.2.7 及更早的任务历史文件导入后还留着。
