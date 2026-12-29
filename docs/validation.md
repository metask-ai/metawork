# MetaWork 验证规范

本文只写四件事：测试归谁、从哪里跑、改了什么要验证什么、还有什么没验证过。产品行为、界面和接口以各自的文档为准，具体测试以代码为准。

- 日常先看[标准入口](#标准入口)和[变更验证 Gate](#变更验证-gate)。
- 说某项能力可以交付之前，先看[还没验证的](#未闭合验证缺口)。
- 通过只对当时的版本和平台有效，换了平台或安装包要重新验证。执行记录留在 PR 和 CI 里，不写进本文；要能查到日期、代码版本、平台、测的是哪个包、怎么跑的和结果，缺了不能算通过。

## 测试归属

测试按失败模式和 owner 归属，不按文件类型或调用路径堆叠。新增或修改测试前，必须能说明它保护哪份真源中的哪条可观察不变量、失败时唯一指向什么问题，以及哪个测试层能以最小充分成本观察该问题。只有失败必须跨越两个以上 owner 才能出现时，才进入 integration 层。

两端各自正确仍可能违反用户承诺时，评审必须确认至少有一个测试让真实的生产者和真实的消费者一起跑，覆盖本次改变的数据边界或执行时序。

| 层级 | 唯一职责 |
| --- | --- |
| Zig inline test | 单模块纯状态转换、codec、容量与资源所有权不变量 |
| Storage conformance | backend-independent SQL contract 与 concrete backend 的事务、profile、limits、lifecycle、故障分类及 child-process WAL/crash recovery |
| `tests/agent/` | Agent Runtime、Session、callback、ABI 消费、生命周期与并发 |
| `tests/product/` | Product aggregate、事务、持久化、恢复与产品并发；history schema 以公开 Storage API 验证字段表达、结构约束、迁移和容量边界 |
| `tests/integration/` | 必须跨两个以上 owner 才能出现的组合失败 |
| Renderer / Node | 通过函数、DOM、SSR 或跨语言 fixture 观察的 Renderer、Bridge client 与工程脚本行为 |
| architecture guard | owner 依赖方向、禁止依赖、module graph、稳定 allowlist、catalog 一致性和 test graph 接线 |
| probe / platform acceptance | candidate artifact、外部依赖事实、真实窗口、系统服务、签名和平台生命周期 |

一个测试可以用多条断言证明同一个失败模式，但不能把独立失败模式塞进同一场景。同一合同可以在不同观察边界保留测试，例如纯状态转换与线程 quiescence；若 owner、失败模式和观察边界都相同，只保留一个权威失败点。删除疑似重复的并发或 lifecycle 测试前，应临时破坏对应不变量并确认保留侧会失败。

源码扫描、文件存在性和关键词 guard 只能证明结构边界，不能替代产品行为、响应式布局、运行时顺序、真实平台或 shutdown 验收；architecture guard 也不得用测试数量代表覆盖充分性。一次性 probe 只在答案仍会改变 active contract、实现决策或验证 Gate 时保留；结论进入合同或持续回归后，或者 active contract 已对所有可能结果安全且该问题不再控制任何决策时，应从 active tree 删除不再承担职责的资产。

## 标准入口

需要“未登录”状态的测试，用单独的环境。不退出用户的账号，也不删除登录信息。

平台无关的仓库验证入口是：

```bash
npm ci
npm run format:check
npm run check
npm test
```

[CI](../.github/workflows/ci.yml) 在 PR 打开、重新打开、更新或从 Draft 转为 Ready 时，以及 `main` 收到新提交时，并行运行 Ubuntu 格式与 Renderer TypeScript 检查和 Windows x64 的 `npm run test:node`（含 Bridge 生成一致性）。推送到 `main` 还会自动在两平台运行 `npm run check:sdk`、`npm run test:native`（完整 Native 测试图）与无签名打包；PR 上这些作业按下段的差异判定运行。macOS arm64 的 `npm run test:node` 在 macOS 的 Native 作业里、Native 测试图之后运行，Native 失败时照样运行，这样一次运行只占一台 macOS 机器；因此只改无关文档的 PR 和 Draft PR 不跑 macOS 的 Node 测试。

非 Draft PR 的自动检查比较合并候选与其目标分支父提交的完整差异。只要有一个改动文件不是无关文档，就在两平台运行 `npm run check:sdk` 与 `npm run test:native`，不按语言或目录挑选。无关文档只指没有任何构建步骤、测试或 guard 读取的文档：`docs/` 下的 Markdown（`docs/architecture.md` 除外）与根目录的 `README.md`、`CONTRIBUTING.md`；`AGENTS.md` 与链接到它的 `CLAUDE.md` 是 Workspace 的项目指令，Native 测试把仓库当作 Workspace，因此不算无关。清单与不列入的理由见 [`classify-ci-inputs.mjs`](../scripts/classify-ci-inputs.mjs)。依赖与产品身份、Zig 依赖声明、AgentCore 包解析和 CI 发布入口的改动以及直接打包输入还会触发无签名打包，Windows 安装与更新路径的改动另外触发对应验收。判定作业记录命中的文件，缺少合并候选或无法读取差异时明确失败。Draft PR 的重检查推迟到转为 Ready，再次更新时自动按新候选判断。

CI 不由标签触发。同一 PR 的新推送取消它尚未结束的旧运行；推送到 `main` 的每次运行都跑完，不被后来的推送取消。

无签名打包作业执行发布使用的同一组打包脚本：Windows x64 先安装固定版本的 NSIS，再执行 `npm run package:windows -- x64 --signing none`；macOS arm64 在 `macos-26` 镜像上执行 `npm run package:macos -- arm64 --signing none`，该镜像默认的 Xcode 是 26 或更高版本，SDK 编译图标需要它，与测试作业故意落后一档的 `macos-15` 不构成漂移。两个平台共同覆盖 AgentCore 平台包版本校验、ReleaseSafe 构建、AgentCore 运行资源 staging 与复核；Windows 另外覆盖 automation isolation、主包禁入内容、用固定编译器产出安装器并度量其摘要与字节，macOS 另外覆盖 SDK 的图标编译、最低系统版本、托盘图标身份、单架构检查、Mach-O section 比对与 .app 结构验证。安装器字节数只上报到 run summary，不作断言。Windows 安装器相关 PR 和发布标签还在同一 x64 作业验证真实 Inno 安装迁移（含别的应用的 WebView2 进程在运行时）、跨卷 profile、进程占用、快捷方式与卸载；已发布的正式版 0.3.9 安装包（大小和 SHA-256 钉在脚本里）装在自选目录后，用本次的安装包不带 `/D` 静默原地升级，核对仍装在原目录、`app` 与本次构建的安装镜像逐文件一致、开始菜单、`metawork://`、卸载项、数据目录和界面状态不变、只剩一个卸载项且默认目录里没有第二份、卸载项写着发布者，0.3.9 全程不启动；退役开发身份的 0.3.x NSIS 安装时，用同一镜像另打的旧身份安装包覆盖各种目录与中断情形，用已发布的 0.3.7、0.3.8 安装包验证静默装进原目录被拒、旧版运行中返回 2、就地运行其签名的旧卸载程序，并在退役一份用过的 0.3.8 之后启动一次正式版（这时 Account 和反馈服务的域名在 hosts 里指向 0.0.0.0，自动上报关闭，不向线上服务发任何请求），核对它在真实凭据管理器上搬走 Account 的凭据并完成身份迁移；向导预选目录和交互重试由创建者最后确认。生产签名、公证和 DMG 由发布机验证；Windows arm64 与 macOS x64 仍只在发布 tag 上由 [Release](../.github/workflows/release.yml) 的打包作业覆盖，macOS 13.0 最低系统与完整分发矩阵的缺口不因此关闭。

Node、Native 与打包作业从 `node_modules` 取目标的 [npm 平台包](agentcore-integration.md#14-版本安装与升级)，按 resolved target 检查已安装版本。校验或安装失败使对应作业失败。

Node、Native 与打包作业共用 Zig 依赖包缓存。Native 编译缓存按平台、工具链、依赖和提交号区分，恢复时取同一平台、工具链和依赖下最新的一份，因此缓存随 `main` 逐次前进。推送到 `main` 时，若缓存恢复步骤成功且本提交还没有保存过，Native 测试图成功或失败（含单测超时）后均保存编译缓存。作业取消或测试步骤跳过时跳过保存。Zig 不清理自己的缓存，逐次保存会让缓存越来越大，所以 `main` 恢复到的缓存超过平台上限（`ci.yml` 矩阵里的 `native-cache-limit-mib`）时先清空，从零编译一次，再保存新的一份。每次运行在 run summary 里报告恢复的大小和运行后的大小。PR 的 Native 作业只读恢复。打包作业每次从零编译。缓存未命中时由正常验证入口准备依赖并编译。四个作业还共用按平台与 lock 区分的 node_modules 缓存：命中时跳过 `npm ci`（该命令会先删除已安装目录再安装，跳过才能用上恢复结果），未命中或没有该缓存步骤时照常安装。

`npm run dev` 先验证 canonical AgentCore bundle 与平台前置条件，在独立目录构建 Renderer 资源和 Debug Host，完成所需签名，再启动自有 Vite server 与新 primary Host。Host 通过 Native SDK 加载本次 Vite 地址，前端 UI 使用 HMR；Zig、Bridge wire/语义或构建配置变化后必须退出并重新运行该入口，不承诺运行中 Host 与已修改合同的 Renderer 兼容。Vite 仅使用已有的本机开发 origin；端口占用、构建、依赖、签名或服务启动失败必须明确失败，不连接其他实例或启动旧产物。Host 退出或启动失败后关闭本次 Vite server；正常退出清理自有运行目录，异常退出无法证明后代停止时保留资源。启动时若已有实例，开发入口应明确提示先退出该实例。验证非交互转交时设置 `METAWORK_NONINTERACTIVE=1`。开发脚本的 Node 回归负责真实 HMR 消息、服务清理、端口冲突与开发/发布 CSP 隔离；真实 WebView 中的更新、Bridge 可达性和平台退出行为仍须由对应平台实测。

`npm test` 必须校验 npm 安装的 AgentCore bundle、执行 Renderer typecheck，并运行自动发现的 Node tests 与正式 Native test graph。Node 和 Native 阶段都必须得到结果；一侧失败不得遮蔽另一侧。bundle 缺失或不匹配时必须明确失败，不能跳过 AgentCore 用例后报告成功。

Renderer `check/test` 必须确定性验证由 Host wire 类型生成的源码没有过期；`dev/build` 在构建 Renderer 前更新生成结果。生成器只消费纯合同，在构建机运行，不加载 Product Runtime 或 AgentCore Session。结构派生的验收同时覆盖实际 Host 编码、实际 Renderer 解码、独立的字段/nullable/enum/整数拒绝用例；不能只验证生成器与自己的输出相符，也不能用同一生成器制造全部 fixture 预期。

Core probe、真实桌面验收、签名、公证和发布验证不属于 `npm test`，也不得被其结果替代。定向入口只缩短开发反馈；提交前仍运行能覆盖受影响失败模式的完整关联 root。

### 按失败模式选择验证入口

| 范围 | 标准入口 | 说明 |
| --- | --- | --- |
| 单个 Node / Renderer suite | `node --test scripts/<suite>.test.mjs` | 只用于单一失败模式 |
| Agent / Product lifecycle | `node scripts/run-lifecycle-tests.mjs` | Session、Product、恢复、并发和 shutdown |
| 投影主线程预算 | `zig build test-projection-performance -Doptimize=Debug` 与 `-Doptimize=ReleaseFast` | 最大合法 Task/Run/Workspace/共享文本预算；分别记录冻结、增量编码、缓存回填与分块运输的连续主线程耗时及 P99/max。编译后隔离测量，不把全量完成耗时或均值冒充单步门槛；真实 Windows WebView/event pump 压力仍须独立验证。 |
| 单个 Native owner | `zig build <registered-test-step>` | 精确 step 由 `build.zig` 注册 |
| Agent 图片工具验证 | `zig build test-generate-image`、`zig build test-image-output` 与 Agent lifecycle | canonical Core、对话 Provider 和本地 Images Generation fixture 经真实 Application HTTP backend 验证工具循环、请求记录、PNG/JPEG/WebP 原始字节、扩展名、MIME 与结果归属；lifecycle 负责非法身份和关闭登记竞态。历史里带 `DeliverFile` 调用的 checkpoint 在 Anthropic Messages 与 Chat Completions 下恢复后，下一轮只提供 `PresentFiles`，provider 请求仍带旧调用及其结果；真实模型是否接受这样的历史另行验收。Windows x86_64 另验证 Application 真实输出 effect 的独占写入、冲突、partial cleanup、移动/替换、junction 拒绝及受控可取消文件会合；打开子文件时目录替换由系统拒绝，不把它算成替换后分支已覆盖。纳入标准 Native graph。普通 Runtime 固定注册与无配置调用由 canonical Core 回归验证；fixture 不证明正式服务可用性、其他平台或任意阻塞系统调用的关闭时限；工具执行与成果回执的规则见 [AgentCore 集成契约](agentcore-integration.md#host-tools) |
| 图片模型自动解析 | `zig build test-model-metadata` 与完整 Native graph | 验证默认模型优先、缺失或无资格时按目录顺序回退第一个明确合格图片模型；排除对话、视频与仅有 output.image 的猜测资格；没有候选拒绝，当次凭据的账号与目录的 principal 一致、候选带出取凭据时的代次，owned candidate 在目录变化后保持原模型和 credential。旧 metask_image 读取时丢弃、正常写回不再输出，保留所有对话与 Provider 配置；回退不代表远端服务可用或请求失败后可自动切换 |
| 图片 Run 准备与投影 | `zig build test-image-run-preparation`、`zig build test-lifecycle -Dtfilter="image Run"` 与完整 Native graph | Windows x86_64 的真实 Account Runtime 配合 in-process synthetic transport 验证即时 lease、hard expiry、刷新及 logout；该 Application 单元用例只替换 Models 管理调用，Models 解析由其 owner suite 独立验证。Product fake Core lifecycle 验证 Manual、Scheduled、自动 follow-up 的准备、失败释放、配置冻结和 worker/event-drain 清理边界，覆盖图片与对话 credential 的投影及增量后缀。此单元与 fake Core 证据不替代 canonical Product 验证，也不证明工具集合迁移恢复、正式服务或其他平台；发布前用正式服务真实生成一次，并在 Windows 和 macOS 上验证工具变化后旧会话仍能恢复 |
| 图片 Product 垂直验证 | `zig build test-generate-image-product`，同时纳入 `test-generate-image` 与标准 Native graph | Windows x86_64 普通 Runtime 固定 Host 注册下，复用真实 Account Runtime、Models owner、Application Models coordinator、Product Run、once 审批和 Application 文件输出；目录传输使用 in-process fixture，正式图片 target 由测试传输核对后只转发 loopback。核对 Provider receipt、各格式文件字节与 MIME/扩展名一致性、请求记录、发送后 Stop 的取消与清理；无需选择配置即可取得默认图片模型；审批前目录失效和 logout 不热改已接纳 Run。使用真实 history 与 opaque checkpoint 验证同一工具集合下的合法恢复，恢复后的新 Run 不重建旧图片配置，持久数据不携带图片执行 owner 或 credential。经真实执行进程生成、未经呈现的图片是所属 Run 的成果，带大小和摘要，生成它的 Run 不在已加载页时仍在会话成果列表中，按成果身份读取，「检查文件」得到一致；生成视频的同一记录由 Product Control 单元测试覆盖。旧工具集合迁移由独立 canonical 恢复回归承担；该证据不证明正式服务、其他平台或远端未生成 |
| Storage 基础层 | `zig build test-storage` | SQL conformance、SQLite backend 与 child-process WAL recovery；优化级别与平台要求见 [Storage 基础层验证](#storage-基础层验证) |
| 已发布的存储格式 | `zig build test-stored-formats test-product-history-schema` | 每个已发布配置格式的样本由当前代码读出、保存、再打开，内容不少；MCP 配置 schema 2、3 的样本由 0.2.10 和 0.3.8 的代码写出，经转换后只少 schema 4 不再保留的安装记录。历史库的旧迁移改了就失败，0.3.10 写出的有数据的库升级到最新后内容不少。样本是构造的，不是用户的真实文件；不覆盖安装包升级 |
| 删除任务和启动时的清理 | `zig build test-storage-cleanup`、`zig build test-deleted-task-output` | 真实目录上：任务的长输出和空的自动工作目录随任务删除，提交后立即退出的由下次启动补删；历史里还在用的、名字不是编号的、有隐藏文件的、被选作自动工作目录位置的都留着；有任务读不出来、历史坏了、换过历史时不补删；旧版本的程序目录和 0.3.11 的成果副本整个删掉（认不出的名字、只读文件都删），链接只删本身，删不掉的记日志、下次启动再删。长输出另用 canonical Core 和本地 provider 跑一遍：Core 真的把结果放在要删的目录里，另一个任务在删除后和重启后仍能读回自己的长输出 |
| 共享会话的任务 | `zig build test-shared-session`、`zig build test-shared-restore`、`zig build test-saved-checkpoint` | canonical Core、真实历史库和本地 provider：会话编号先存进历史再建会话，两步之间退出后用同一个编号建成；只有锁文件时也能用同一个编号再建；共享之前的任务、定时任务和判为不共享的新任务不进共享目录，已经共享的照常；编号没存下、共享目录写不进去时任务改为不共享并能继续用；跑完一轮并重启后还记得共享副本的版本和最后一条消息的摘要。`test-shared-restore` 由两个进程写同一个目录，核对打开的规则所依据的 AgentCore 回答：确认之前不运行也不写盘，别处回退掉的内容不随 checkpoint 回来，自己存到一半的能接着存完，被改过的记录算别人写的。另一项核对含全部历史的 checkpoint 恢复后接着写同一条已保存会话，不写运行日志，用 MetaWork 自己的提示词 |
| 任务历史和检查点读不出来 | `zig build test-app-history test-product-history-schema`、`zig build test-lifecycle` | 真实 SQLite 文件被占用、没权限、内容损坏、为空、记录不合格时的分类，读不出来时原文件不变、不替换，原因消失后重启任务仍在，连续两次才可替换；磁盘满和内存不够是注入的，不是真实磁盘故障。计划在此期间等待并在恢复后只执行一次。一个 Task 的检查点读不出来、损坏或丢失时，其他 Task 用 fake Core 仍能继续对话，损坏的文件保留到 Task 删除 |
| 配置坏了的恢复 | `zig build test-config-recovery` | 每份用户配置在真实文件层上依次遇到损坏、空文件、超限、读不出来、另存失败和另存后立即退出：原文件不丢、下次启动可用；只清自己的临时文件，副本每份留最近 3 个。设置、记忆开关和本地网页端口登记由各自的测试覆盖，提示的界面由 `scripts/config-recovery.test.mjs` 覆盖。同一入口还用各发布格式的样本从旧位置升级：每两步之间中断再启动、文件被占用或读不出来、新旧目录没权限、新旧都有、带副本、连接器有没做完的变更，配置都不丢、不被空文件挡住。样本是构造的，中断是注入的；不证明真实磁盘故障下的表现，不覆盖安装包升级 |
| 执行进程与链路 | `zig build test-execution-link` | 真实启动执行进程 fixture：握手与身份拒绝、Run 事件先于终态、终态排在尚未获得空间的事件之后时退出不死锁、进程被结束或停止响应时 Product 存活且 Run 中断、空闲 Task 的下一条消息启动新进程、启动即退出不被反复重启、MCP 传输与 Skill 来源和文件交付及媒体效果经反向调用留在窗口一侧、执行进程的故障记录；注入约 1 秒的资源不足窗口（执行进程一侧、窗口一侧、两侧同时，期间链路的分配与建线程都被拒绝，不制造真实内存压力），在飞 Run 不中断、进程不失联、窗口过后请求照常、每侧一条汇总日志，以及预算用完时照原样退出或判定失联。fixture 缺失必须失败 |
| 执行进程桌面验收 | `node scripts/execution-link-acceptance.mjs` | Windows 与 macOS automation 构建；`METAWORK_EXECUTION_LINK_BASELINE_APP_CWD` 指向执行进程成为默认之前的同一 automation 构建（放在仓库内，如 `.zig-cache/execution-link-baseline/bin`），用来比较内存。执行进程从启动起常驻是已接受的设计成本（Product 启动即查询个人 Skill 目录），所以空闲分两条判：窗口进程对比基线窗口不超过 +2 MiB；执行进程自身 Private ≤ 24 MiB、WS ≤ 40 MiB（macOS 以 footprint 与 RSS 计）。跑完一个任务后两个进程合计对比基线：Private ≤ +64 MiB、WS ≤ +30 MiB。证据在 `.zig-cache/execution-link-desktop/` |
| 进程致命故障记录 | `zig build test-fault-capture` | 记录格式、breadcrumb 环的 claim 规则与锁文件标记的单元回归，加一个故意故障的子进程 fixture：`@trap()` 与 C 运行时 `abort()` 两类，父进程用真解码器核对身份、故障码、出事线程与当时在跑的 Run，以及“上次非清洁退出”只提示一次。fixture 缺失必须失败，不得静默跳过；子进程非零退出不构成通过，判据是记录内容与 claim 计数。访存违例经 `std.debug` 根 hook 到达，属其策略不在此入口固定；x86_64 macOS 的 signal context 偏移只有编译期断言 |
| AgentCore npm 平台包 | `node scripts/run-agentcore-restore-probe.mjs`、`node scripts/run-agentcore-rewind-probe.mjs`、`node scripts/run-agentcore-permission-probe.mjs` | 使用本机安装的 Core 验证恢复、回退与权限行为 |
| AgentCore provider 与 Agent Session | `node scripts/run-agentcore-provider-test.mjs [--host]` | 默认通过官方 SDK 验证 provider、多模态历史与 checkpoint，以及 idle/Run 后/restore 后模型切换保留 Session identity、在途切换拒绝；`--host` 通过真实 Host 验证图片块、文本附件独立 text part、连续历史、typed 拒绝与 opaque checkpoint 恢复，并从 provider 请求体断言 prompt profile 的 `host:` 行为指引段按平台到达 system 内容（`host:windows-downloads` 在 Windows 上必须出现、其他平台必须不出现；`host:outputs` 在所有平台都必须出现），同时在 `prompt_manifest` 中核对两段 origin 均为 host、`order` 分别为 1100 和 1200、都渲染在 `metacodes:using-tools` 之后，且 `host:outputs` 渲染在 `host:windows-downloads` 之后。主会话的 system 内容还须包含新版进展段标题并移除旧的单步任务规则。multimodal 探针核对 manifest 中 `host:final-reply` 紧跟 `metacodes:output-efficiency`，其后的 `metacodes:progress` 来源为 host、order 为 2200；子会话没有该段。两者均消费 canonical bundle，不等于远端模型理解质量验收；提示段的验收只到“段到达且内容随平台正确”，既不证明模型一定照做，也不证明本机安全软件不再拦截下载命令；模型据 `host:outputs` 交付哪些文件不在本验收范围内，也不进 CI |
| Run 时间上下文 | `node scripts/run-lifecycle-tests.mjs`、`node scripts/run-agentcore-provider-test.mjs --host` | lifecycle 固定 Core 系统时间策略、Skill 输入边界，以及除带所选 Skill 的 multimodal Run 恰好一个精确 `Selected Skill` block 外零 Host context blocks；真实 Host fixture 固定四种协议的唯一 `currentDate`、当前进程日期、系统提示稳定、原始输入完整、checkpoint 恢复后的日期，以及 `Selected Skill` block 紧随 `currentDate` 位于同一 system-reminder、不含用户文字与附件、后续 Run 不再携带。日期边界、时区变化与 DST 转换由 canonical AgentCore 的官方测试负责，Host 不维护第二套时钟 fixture；请求断言不能替代远端模型理解质量 |
| Application 成果文件读取与复制 | `zig build test-output-file test-product-task-execution test-product-task-runtime` 与正式 Native graph | Worker 原语覆盖 Workspace 相对路径、完整流式摘要、大小与取消、读取中截断/替换、中文嵌套路径、主线程拒绝，以及真实 Windows 中间目录和 root junction。定位只核对路径指向哪个普通文件，不读内容、没有大小上限。复制只写调用方新建的空临时普通文件，复制文件的当前内容，已有目标必须保留；发布和失败临时文件清理由上层拥有。轮末查找用正式的文件读取代码在真实临时目录里核对：图片和文档改名后找到新路径，旁边有内容相同的副本时仍找到原文件；只剩副本、经另一个文件替换过、没有读过的都不认，同样大小、不同内容的不认，移到别的目录或整个目录删除的算不在，Workspace 根打不开时什么都不断定。Product Task 单测以假时钟和受控卡住点验证整轮共用 2 秒、停止和退出放手、超时不改记录且下轮重试、完整查找后的本进程缓存，以及未返回系统调用最多占一个扫描线程；不以真实等待时间作为通过判据。这些证据不证明 Task/Run 授权、Host tool 回执、成果登记与持久化、Native 另存对话框或 Outputs UI 已接通 |
| Application 另存文件事务 | 对应 Application 文件 I/O test root 与正式 Native graph | 使用标准库原子文件在所选目录暂存，保存文件的当前内容；暂存阶段保留目标，发布前检查目标、目录与临时文件身份，拒绝源文件覆盖。覆盖真实 Windows 读写 handle、中文目标名、成功替换、取消与丢弃、源文件缺失、目标新占用/修改、临时文件收口、主线程拒绝和分配失败。此层不证明系统保存对话框、Product 发布决定、Bridge 或保存 UI 已接通；Windows 暂存文件继承用户所选目录权限，不声称额外 DACL 隔离 |
| 成果回执与历史元数据 | 正式 Native graph | 只从独立 Agent sideband 登记，覆盖普通工具文字无法伪造、重复与冲突、容量与 malformed 回执、既有 framed history 的保存和实际 Runtime 恢复、缺省旧字段、路径脱敏失权以及投影分配失败清理。隔离 SQL 实验必须明确拒绝尚未映射的成果，不能静默丢弃。此层不证明生产 Host tool 注册、真实 Core 回执匹配、文件操作或 Outputs UI 已接通 |
| 固定成果交付调用 | 正式 Native graph | canonical Core 使用固定工具声明与真实 Workspace 文件校验，核对匹配回执、缺失和不可用、跨 Run 清空、取消/关闭/退出等待 callback；从 GenerateImage-only 的旧工具集合恢复须验证真实 report、合法授权失效和既有历史，不虚构兼容层。Product 生命周期覆盖冻结 effect 在 worker 与 event drain 后一次释放，Application 覆盖根路径 owned copy 和主线程拒绝。该层不证明 Outputs UI、另存对话框或分页预览已接通 |
| 成果记录呈现 | 正式 Native graph、Renderer typecheck 与受影响 Node suite | 同一 fixture 由 Host 生成并由严格 Renderer decoder 消费，覆盖有界数组、重复身份、非法显示路径、u64 大小、脱敏隐藏和无 locator/摘要外泄；固定与动态 snapshot 预算继续受现有上限约束。回复里的呈现只看类型和位置：覆盖图片、视频、音频组件运行中和完成后同一位置、按调用开始顺序占位并原位替换、失败格在终态后去掉、插话后的回复写在组件上方，文件卡片运行中按锚点、完成后成块，有类型的直接排版、旧记录描述后一次排定，生成和呈现的图片同一组件、同一方格与灯箱（三张超限壁纸的同尺寸合成图成一组方格、不出卡片），由 `scripts/architecture-boundaries.test.mjs` 守住展示代码不按来路分叉；可点击与不可点击的卡片、描述失败、更新标记、离开与回到可见区域、不能内联的图片与视频退为卡片，以及信息栏与执行详情的先后；界面仅消费显式成果，检查中文长路径、桌面和约 390px、深浅主题及语义列表；文件动作的授权、同字节复制与真实 Windows 手势另行验证 |
| 文件描述与预览一致 | 正式 Native graph、Renderer typecheck 与受影响 Node suite | 同一批样本（静态与动态图片、超过 WebView 上限但可派生的图片、超过派生上限的图片与截断、GIF、MP4 各主品牌、MP3（带标签与不带标签）/WAV/M4A/FLAC、HEIC/AVIF/MOV/Ogg、过短与过大的容器、空文件、UTF-8 截断边界、NUL、GBK、UTF-16、扩展名与内容不符）各跑一次预览和一次描述，断言类别一致，且文件类的 `previewable` 与同一文件的工作区预览结果一致；另覆盖名额归还、描述视频和音频不占播放资源、缺失与目录、撤权与取消，以及 Host 与 Renderer 共用的描述 fixture。不证明解码器能播放每一种合格容器 |
| 成果操作当前授权 | 正式 Native graph | 引用、成果与工作区路径三种身份由一处解析；冻结 owned 身份、根路径、locator、摘要与 Workspace/安全代次，异步返回前以同一身份再解析。覆盖跨 scope、记录变化、Workspace 撤权、Task 删除、路径脱敏、陈旧 flag、安全代次归零/变化、释放 aggregate 后输入仍独立及分配失败清理；该层不证明 Bridge、实际内容状态或系统文件动作已接通 |
| 成果当前字节校验 worker | 正式 Native graph | Application 冻结文件 port 仅在独立 worker 调用，覆盖交付大小与摘要比对、缺失/受限/过大/读取失败、活动与排队取消、in-flight 容量、期限、shutdown join 后主线程释放，以及在途 Workspace 与安全代次变化后的结果拒绝；不以此代替 Bridge/UI 和真实 Windows 系统动作验收 |
| 成果检查与定位操作 | 正式 Native graph、Renderer typecheck 与受影响 Node suite | Host/Renderer 共享 file target wire fixture，拒绝额外路径、伪造身份、身份与操作不符的组合、重放和跨 window；三种身份的定位不读内容，校验完成前断连、取消、撤权、删除或安全代次变化不得执行定位或打开 effect。Application 消费真实 SDK Runtime 边界并观察失败，不借 external link 或 SDK 私有入口；界面覆盖状态、重复动作、取消、Task 切换及迟到响应；文件菜单在回复、正文链接、文件树、文件标签与右栏图片上同样五项同样顺序、弹出前零次 Bridge 调用、方向键规则不变、右键/菜单键/Shift+F10、置灰、Esc 与焦点返回、Host 拒绝的文案均有 Renderer 回归；复制图片在点击调用栈内发起写入、只有 `image/png`、按解码尺寸转码并释放画布，转码失败、写入被拒、取消与安全代次变化时不写入，不支持的环境没有该项。SDK 测试平台与浏览器检查不证明真实 Windows 文件管理器及桌面手势已通过，仍须独立平台证据 |
| 成果另存发布链路 | 正式 Native graph、Renderer typecheck 与受影响 Node suite | SDK Runtime 保存对话框经测试平台返回 owned 选择，真实 Windows I/O 验证暂存、发布与目标保留。Product 覆盖复制后撤权、失效请求、picker 取消、期限拒绝、shutdown 丢弃，以及提交后拒绝取消并保留实际终态；Bridge/Renderer 共享保存 fixture，晚到取消不能伪造 cancelled，界面取消等待结果。SDK 测试平台不替代真实 Windows 对话框与桌面手势验收 |
| 在对话中引用文件 | Renderer typecheck、Composer 与文件操作 Node suite、`zig build test-attachments test-product-control test-product-task-runtime test-product-task-persistence test-product-history-schema` | 覆盖加号与 @ 共用选择、@ 照常输入、重复引用、文字与附件独立、同名上传读取较早一份的字节、工作区非图片文件不复制并以绝对路径交给模型、工作区图片附选择时的快照、发送与重发时由 Host 确认原文件、安全代次推进后重新核对、失效与跨 Task 拒绝、历史身份恢复。桌面成果纵向（`scripts/output-delivery-vertical.mjs`）加入了 Windows 成果菜单、缺失原件保留草稿、冷重启后从 @ 选中上传图片并再次发送的步骤，这些步骤尚未执行过，目前不算已覆盖。真实模型处理质量与 macOS 桌面手势须独立验收。 |
| 组件来源的进程内 catalog 引用 | `zig build test-agent-lifecycle` 与正式 Native graph | canonical Core 来源解析及 fake Core lifecycle 验证 acquisition、Session、同进程恢复捕获和最终释放；分配失败、pin 拒绝及 Core release 错误不泄漏或重复消费。Product 调度验证排队前捕获根与同一 lifetime，排队失败、查询失败、缺失根及 shutdown 取消释放。Application 正式 Native 用例另以 canonical Core 创建真实 catalog/Session 和同进程恢复捕获，在切换版本后验证旧物理目录持续保留到最后 catalog、恢复捕获和执行 pin 释放，覆盖并发增减、零引用不可复活、current 保护与 shutdown 拒绝。Product 来源切换回归验证旧 personal/Workspace completion 不提交以及 queue pressure 下新来源发现。该证据不证明应用安装 UI、实际预览 handle 或完整版本清理流程已验收 |
| 文档会话与正文检查 | 正式 Native graph 的文档会话、扫描及 Product Runtime 准入回归 | main-only policy 验证未完成检查不发布摘要、跨分步正文凭据与实际网格字符串命中拒绝；安全代次、组件及连接失效、源变化、显式关闭和过期判定撤销内容，清理后才确认。Runtime 回归核对真实 Task/Run 的成果与普通引用冻结、删除和组件身份重校验，以及正式 known-credential 查询入口和安全代次撤销；物理 effect 仍用确定性 fixture 注入，不冒充一次真实应用安装或完整文件处理纵向。页字节只在检查完成后保留，连续分块及释放独立于文档资源；Source/PNG/网格机械资格由上一行负责。Bridge 的独立 Native timer 路由、connection/window grant、close-first、旧 read 释放拒绝、物理清理失败及共享 wire fixture 由正式 Native graph 与 `node --test scripts/document-contract.test.mjs` 覆盖；确定性 timer fixture 不代替真实时钟下的最终应用交互。Renderer 与干净机器交互仍须由产品链路另行验证 |
| Windows 成果桌面工作流 | 设置 `METAWORK_OUTPUT_VERTICAL_ONLY=1` 后运行 `node scripts/run-agentcore-vertical-windows.mjs` | 经真实 Composer、canonical Core 的 Write/Read/PresentFiles、回复里的文件菜单与右栏成果列表，验证文件副作用和 Markdown 链接不自动登记成果；Host tool_result 只列出已展示的路径，成果投影的类型与大小须与实际文件一致。覆盖越界交付拒绝、源变化/缺失/恢复、已有草稿保留且文件操作不调用模型、冷历史重新检查及删除后拒绝，手动工作区源文件不得随 Task 删除。验收快照只在界面收口后读取，不能以同一窗口的第二快照消费者持续替换真实 Renderer 的读取。同时设置 `METAWORK_OUTPUT_NATIVE=1` 时，追加真实系统保存/取消、源变化后确认覆盖并保存当前内容、无暂存残留及 Explorer 精确选择源文件；探针绑定测试 PID/exe 与私有工作区，经受限 Win32 控件输入及 UIAutomation 操作对话框，只关闭本次新建且精确匹配的 Explorer 窗口。覆盖确认仅接受已核对的中英文按钮。fixture Provider 不证明真实模型规划质量，控件输入不证明物理鼠标/键盘体验；Office 私有环境与完整 Skill 调用仍须独立验收 |
| Product 文件附件链路 | `node scripts/run-lifecycle-tests.mjs`、受影响 Renderer/Bridge suites 与目标平台 desktop vertical | 验证 picker/拖放汇入同一 staging、图片识别/通用文件接纳、安全后缀与统一大小上限、完整原件分块保存、connection-bound token、纯附件与混合 Run 接纳、纯文字消息的空白拒绝与附件内容 typed rejection、预算/清零/shutdown；满额日志的真实 Core 按需读取、原件/预览分离、checkpoint/restart 与 Task 删除清理；automation 注入路径不证明 OS picker/拖放交互，fixture 也不能替代真实模型 smoke |
| 外部链接 handoff | `node --test scripts/markdown-link.test.mjs scripts/bridge-client.test.mjs`、`zig build test-window-chrome` 与目标平台 packaged smoke | 固定同步阻止 WebView 导航、closed/provisional 交互边界、就地失败、strict result decode、connection/window/main-thread authority、URL 协议/容量/credential/控制字符拒绝及平台失败；单元测试不代替系统默认浏览器/邮件 handler 的真实验收 |
| 右侧栏的网页 | `zig build test-web-pages`、`node --test scripts/web-page.test.mjs scripts/task-panel-host.test.mjs scripts/navigation-host.test.mjs scripts/architecture-boundaries.test.mjs` 与目标平台真实窗口 | 固定网址检查、视图固定标签名与不开 Bridge、运行时规则、显示与隐藏的统一判断、数量上限、进程退出只影响自己的标签、重新加载前关闭、快捷键只触发一次；位置、缩放、遮挡、焦点与系统权限由真实窗口验收 |
| 当前 Run 插话（Windows） | `node scripts/run-agentcore-active-input-windows.mjs` | 使用 canonical AgentCore 和真实桌面链路验收直接提交、采纳、正常完成后一次合并接续、停止/失败不接续及重启不重发；以 `METAWORK_VISUAL_CAPTURE_DIR` 保存桌面/约 390px 深浅主题证据，不运行附件、剪贴板或审批模式整套验收 |
| Windows development baseline | `node scripts/run-windows-bringup.mjs` | Windows 真实 vertical、exact artifact permission/restore probe 与关联回归的组合入口 |
| Windows window chrome Native | `zig build test-window-chrome -Dtarget=x86_64-windows-msvc` | 定向运行 Application 窗口事实、动作受理、清理接线、兼容层和 Bridge authority/会话/跨语言 fixture；不替代正式 Native test graph 或真实桌面验证 |
| Windows window chrome | `node scripts/test-window-chrome-windows.mjs` | 在交互桌面以真实 OS 鼠标验证标题栏、边缘缩放与窗口按钮；绘制验收读取原生输入层上方的实际屏幕像素，并覆盖动态重绘、遮挡恢复与页面重载。隔离 WebView 测试使用临时 profile；`--input-session-only` 单独运行事件路径与双击矩阵，`--controls-session-only` 单独运行窗口控制生命周期矩阵；`METAWORK_WINDOW_CHROME_EVIDENCE_DIR` 保留截图、WebView2 版本、源码 revision/dirty diff 与 artifact identity。程序化尺寸变化只建立前置条件或验证最小尺寸 |
| Windows Custom Provider readiness | `node scripts/test-custom-provider-readiness-windows.mjs` | 使用隔离 automation identity，但不注入 Account/Models fixture；通过 Renderer/Bridge 直接提交 API Key、Windows Credential Manager、本地 HTTP Provider、signed-out Task create/run 与 clean shutdown 验证完整 capability gate；同时确认 canonical Models metadata 不含 credential |
| macOS desktop vertical | `node scripts/test-agentcore-vertical-macos.mjs [aarch64-macos\|x86_64-macos]` | 无参数绑定当前 Host target；显式参数在 Rosetta 可用时分别证明所选 artifact，不替代 Intel 真机专项验收 |
| macOS 分发 | `npm run package:macos` | 具体签名、公证和 artifact Gate 见 [macOS 分发](macos-distribution.md) |
| Windows 分发 | `npm run package:windows` | 具体安装器、签名和 artifact Gate 见 [Windows 分发](windows-distribution.md) |

## 变更验证 Gate

选择能观察真实失败模式的最小充分验证层；文件位置不能反向决定 owner，也不因脚本名、lock 路径或构建文件变化机械扩大平台矩阵。

| 变更类型 | 最小充分证据 |
| --- | --- |
| 纯文档删除或改写 | 链接、锚点、残留引用和 `git diff --check` |
| Renderer 内部行为 | typecheck 与受影响的 Renderer suite |
| Bridge wire 或跨语言合同 | Renderer/Host 两侧 fixture、合同测试与相关类型检查 |
| 单一 Zig owner 内部实现 | 对应 test root；共享 owner 或 module graph 变化追加正式 Native graph |
| owner、依赖方向、allowlist 或 test graph | architecture guard 与能命中该违规的正式 test root |
| Account / Models owner 边界 | architecture guard 证明 Account 与 Models 不互相 import；Models/Account 各自的 Native test root，并以组合测试证明 Account 授权丢失只使 Metask provider 对新 catalog/resolve 进入 `needs_authentication`，不影响 custom source 或既有 Task/Run binding |
| AgentCore ABI 接受政策或 npm 平台包 | 平台包解析、相关 probe；行为或 artifact 变化时追加受影响目标平台 vertical |
| lifecycle、异步队列、真实 ProductDelivery 或平台能力 | 对应 lifecycle/vertical；存在独立平台失败模式时分别取证 |
| 签名、公证、安装器或分发合同 | 对应平台分发入口及合同要求的真实 artifact 验收 |

### 收件箱与工作台交接

消息任务与工作台交接的迁移和恢复使用隔离数据目录。历史库测试须覆盖旧会话的空关联、库重建后旧身份失效及越界写入拒绝。Product 生命周期测试须区分创建失败和结果未知，核对账号、编号别名、默认会话歧义及已提交回执。Renderer 交互测试从收件箱任务详情进入工作台，覆盖正常发送和丢失回执后的人工核对，核对本身不得产生输入提交。

收件箱的[产品事务](product-architecture.md#210-消息收件箱)与[Bridge 合同](renderer-bridge-contract.md#inbox-commands)分别定义行为与回执。

- `zig build test-inbox` 验证 Product 对消息、成员与关联项的解释：消息按任意切分流式逐条解析、按条隔离（不读的值嵌套多深都只在本条内跳过且仍查 key、缺字段与新 `direction` 记为 `invalid` 占位、key 跨块与跨截断点记为 `credential` 占位、无 id 只计数、单条 1 MiB 截断、单条 64 MiB 与页上限的 typed 失败、占位的时间与会话归属）；同步工作的排期（轮询先查 `/me`、有未完成的 `me_check` 时不启动向后同步、各 `me_check` 起因的后续、传输类退避在任何成功后清零而内容类只由重试清零、镜像失败按该项退避且不改连接状态、只由自身成功或用户重试清零、为空间暂停的写入在暂停结束后第一次写入成功时恢复原存储状态而期间再次写满的保持暂停、新触发越过传输类退避、`Retry-After` 下限、授权拒绝停住一切、404 后的重建先于向后同步且重建前读出的列表不让旧 `head` 复活）、健康项决定连接状态、首批前挂起会话请求与首次同步失败的回答、身份变化清空旧身份；已读只在前台、对当前成员与能命名的会话接受，候选再次看到时移到最后、超过 4 个丢最早的，标记晚于 `head` 时等向后同步，404 与 400 丢弃候选而传输类失败保留并退避；长连接事件按类型分帧（ping 与其他类型不报，data 超过 256 KiB 的跳到末尾只报类型），`hello` 与 `read` 读不出时只按类型处理；长连接的状态机：binding 可用时前后台都开且同时只有一条，结束后按 1、2、5、10、30 秒退避、`Retry-After` 作下限，只有活满 60 秒才复位，连续 `org` 每次清空身份且退避逐级升高，401/403 停住长连接与轮询直到重试、重试立即重连，`hello` 清掉轮询留下的 `/me` 与 `/unread` 失败和传输类退避并立即向后同步，读不出的 `hello` 仍在线且先查 `/me`，`hello` 之前发出的 `/unread` 不覆盖它的计数，`read` 事件按序入库、读不出的或超出队列的改为同步，`message` 越过传输类退避，连接被替换时从头计，在线时不轮询、断开后轮询恢复，后台照常收事件且不接受已读。
- `zig build test-inbox-host` 经过 Application 验证本机镜像与 coordinator：镜像的提交规则（重建或换库前的观察丢弃、发件人不符整批丢弃且确认后记为占位、按人读的页不写晚于 `head` 的消息、读不出的观察不覆盖可读行而含 key 的会、回执只增不减、已读无条件生效而未读只对未改过的行、revision 单调并盖到会话、列表不建分区状态而首次写入仍从下限之上开始）、页的条数与正文预算、`changes` 按 revision 分组续读与重建后的 `complete = false`、本地已读与带水位的清零、打开时损坏文件连同 `-wal`、`-shm` 隔离而新版本写过的文件不动；coordinator 首次同步 `limit=500` 且与向后同步都走常驻通道而按人读的页不走、按人读的页里发件人不符的消息在 `/me` 确认后照常写入、SQLite 真实写满时暂停期间不再向后同步而暂停后写入成功即恢复存储状态、向后同步不带 limit 并在答复分片到达时分批提交（每批一个 revision）、首批前打开的会话挂起后从镜像回答、打开会话读该成员最新一页、同步与打开会话都不发 `POST /read`、已读发候选中会话顺序最靠后的一条且同一标记在计数不变时不重发、镜像里没有的候选原样发出、本机与服务端都没有未读时不发、镜像翻到头时向 MetaTeam 往前取一页、发送发往成员 id 且只提前显示不入库并触发向后同步、成员按 id、身份变化回答挂起的读取、关闭时每个请求回答一次；HTTP adapter 在实际引擎上只以授权头发 key、小答复读整份并带出 `Retry-After`、POST 发送一次且状态码决定结果、流式答复按空闲而不按总长约束（慢而持续的答复不超时，停住的答复按空闲结束）；镜像写入长连接的 `read` 事件只标用户收到的、回执只增，没有变化时不推进 revision；coordinator 把长连接经 worker 的唤醒交给 Product（唤醒计数探针：测试只在探针数到唤醒后 drain 一次），唤醒失败由下一个字节补上，在线而空闲时没有 busy timer、只有 60 秒的邮箱检查，超出邮箱队列的 `read`、过大的或含 key 的事件改为同步，`org` 由 worker 立即推进身份代次、在途的向后同步不入库，在主线程取完邮箱、跟随身份代次之前落进的 `org` 先交给 Product 再推进 fence，`hello` 确立的身份即使不跑 `/me` 也写入 `connection_owner`（含切换组织之后），没有 `hello` 的连接到期限结束而 `hello` 之后期限解除、连接越过期限仍在，结束后按退避重开而轮询按自己的节拍补位，401 后不再重连直到用户重试，退避到 300 秒后 `hello` 立即同步，在线时回到前台满 15 秒再同步；HTTP adapter 的长连接走常驻通道、带 `Accept: text/event-stream`、只接受 event stream，没有 `hello` 时按从开始起的期限结束（ping 不算），有了 `hello` 之后按空闲结束；端到端（实际引擎加本地假 MetaTeam，长连接不主动结束）覆盖 `hello` → 补拉 → 推送 → 补拉 → 会话 revision 变化、含 key 的事件整条丢弃、MetaTeam 结束的长连接退避后重开、401 后不再重连，以及关闭不等 MetaTeam 结束长连接。发送只响应用户操作，丢答复后的显式重试复用同一请求键。快照、命令响应和日志须符合凭据边界。
- `zig build test-http-transport` 验证常驻通道：普通容量占满时仍接纳，不占普通容量，同时最多 2 条，continuation 不能是常驻读取；流式 body 每次读取都交给 sink，sink 拒收时以 `ResponseTooLarge` 结束，取消能唤醒阻塞中的读且不留连接；连接在 `Content-Length` 读够前关闭时，整份读取与流式读取都以 `ReadFailed` 结束，没有分帧的 body 以连接关闭为结尾，gzip 先于 chunked 分帧结束时仍读完最后一块再算读完。 同一套回环测试还覆盖 HEAD、204、304 后的同连接复用，64 KiB 头部边界，缺终止块及截断的 trailers，以及 ClientHello 后停滞的 TLS 握手。
- Bridge 检查各命令的输入、连接代和回执，包括 `page` 与 `anchorId`、`sinceRevision` 的配对。`node --test scripts/inbox.test.mjs` 检查未读、会话切换、会话行 revision 增大后按 `changes` 续读到追上、重建后改读 `latest`、占位行与无法显示的最新一条、「新」保留到离开会话、发送的提前显示与重试、按成员 id 打开目录成员、本机消息库的提示，以及已读：只在页面显示于前台且行在视区内时、片刻后按看到的最靠后一行交给 Host，往上翻不回退，没有未读时不交，发送回显不算看到，Host 没接受的下次显示再交，计数清零后不重交。architecture guard 检查依赖方向、Bearer 凭据路径和日志字段。
- 真实 MetaTeam 账号上的未读数、会话、详情、回复、发起新会话、下载及授权拒绝由用户验收。

### 应用内更新、工作区与 Task 历史

应用内更新的定向入口：`zig build test-distribution-updates -Dartifact=release` 断言正式版 runner 拿到 `.updates`（app 模式、启动检查、正式 feed 地址、只有 `stable`），`test-identity` 断言其他构建都拿不到；Application 的更新日志观察者由它自己的测试覆盖（状态记录解析、只在五个字段变化时记录、`last updated` 与 `install failed` 只记一次、挂上即收到当前状态、摘下后不再收到）。Renderer 运行 typecheck 与 `updates-host`、`account-menu` suites，覆盖 SDK 状态记录的严格解码、每个状态的文字和按钮、后台下载规则（授权安装、取消过的版本、失败不重试、事件先于初次读取）以及重启确认。architecture guard 钉住 runner 的权限恰好是 `filesystem` 与 `updates`、内置策略恰好是 5 条更新请求、观察者只用 `attach`/`detach`；`ci-feed-isolation` 钉住每个启动 MetaWork 的 CI 脚本先把 feed 指向 loopback。构建入口（`scripts/build.mjs`）拒绝同时请求 automation 与正式版；无测试可绕过 canonical bundle 要求。跨版本安装与更新由 CI 的「Update acceptance (Windows x64)」作业验收（改到更新路径、安装器或 SDK 时运行）：`scripts/ci/prepare-update-acceptance.mjs` 用一把只为本次生成的测试钥打本版本 N 和 N+0.0.1 两个验收构建（`-updatetest`，见[发布流程](release.md#验收构建)），并为 N+0.0.1 签受信和不受信两份 feed；`scripts/ci/windows-update-acceptance.ps1` 在托管机上 `/S` 装 N，经 `scripts/test-support/update-feed-server.mjs`（只监听 127.0.0.1）依次检查：断网记 `error=network`，feed 是 HTML 记 `feed_invalid`，钥不受信任记 `signature_invalid`，归档被篡改记 `archive_digest`，这四种都不留下暂存版本；T1：feed 先扣住，主窗口关到隐藏后才放行，页面仍在后台下载到 `ready` 并写出 `app.next\.native-staged`，窗口始终不显示；App 运行时再次启动不换版；T3：给主窗口发 `WM_QUERYENDSESSION`/`WM_ENDSESSION`（安装钩子关闭 App 的同一路径），记录 `app\` 下所有进程退出用时，超过启动器的 10 秒即失败；下次启动由启动器换版，`app` 是 N+0.0.1、`app.prev` 是 N，日志有 `update.installed` 和新的 `installed`。

覆盖缺口：取消下载不做端到端，按钮发出 `native-sdk.updates.cancel` 由 `updates-host`、`account-menu` 覆盖，取消本身属于 SDK 引擎；点「重启以更新」后由启动器在 10 秒等待里换版的路径属于 SDK，没有端到端覆盖；换版被占用的文件挡住后退回旧版也属于 SDK 启动器，由 SDK 自己的测试覆盖，MetaWork 只测收到 `install failed` 之后的解码、文字和日志；T3 量的是 App 启动后实际运行的进程，没有正在跑长命令的任务，也没有 stdio MCP 连接器，因为两者都要经界面创建，预置严格解码的存储不可靠。

T2（macOS）在签名机上人工进行，打包、公证和管理员授权由用户确认后再做：用 `npm run package:macos -- arm64 --update-test-key <公钥>` 打 N 和 N+0.0.1 两个验收构建，核对 `Contents/Helpers/native-update` 的标识、Team 和时间戳；用 `test-feed` 签 N+0.0.1 的 feed，运行 `node scripts/test-support/update-feed-server.mjs <目录> <端口>`，按[发布流程](release.md#与生产-feed-隔离)的 macOS 实机做法启动（`open -n --env`，另加会话级的 `launchctl setenv`），不从终端直接运行 `Contents/MacOS/metawork`。普通安装放在当前用户可写的 `~/Applications`，核对下载完正常退出即换版。受保护安装放在 root 拥有的 `/Applications`，核对正常退出不安装、下次启动重新下载；「重启并安装」分别取消、输错密码后取消、输入正确密码，前两种旧版照常可用，最后一种 App 真正退出、以新版本重新打开、属主不变。macOS 的管理员授权框输错后只会重新要求输入，不会自己放弃（规则的 `tries` 是 10000），所以拒绝只能是输错后取消；SDK 对任何未获授权的结果走同一分支。

项目归属与实际工作目录须独立验收：Workspace/Task/Control 与真实 SQL 回归覆盖旧数据迁移、显式 null、隐藏身份引用、独立目录额度以及撤销成功同时移除入口。超额旧库须通过正式 SQL 升级、恢复和带 Skill 管理区块的 Snapshot 回归，核对保留登记与入口并拒绝新增登记；Bridge 严格 fixture 覆盖必填归属、允许引用未投影 Manual 身份与 summary/detail 一致。Renderer 覆盖按项目分槽的草稿、空文本明确目录保留、创建期间锁定来源槽位、离开返回复用创建、连续整理、超时刷新确认、添加项目的两类额度反馈、菜单/内部拖放/键盘和归档目录撤销后无文件请求。当前平台真实 Host vertical 使用 `METAWORK_PROJECT_MEMBERSHIP_ONLY=1 node scripts/test-agentcore-vertical-macos.mjs`，Windows 通过同 scope 的 `scripts/run-agentcore-vertical-windows.mjs` wrapper；必须观察项目与实际目录不同的创建、移动后 canonical Core 仍在原目录相对读写，以及 SQL 冷启动恢复归属和明确 null。automation picker 注入与 Host command 不替代真实 WebView 拖放、原生 picker 手势或键盘体验。

Task 直接删除与设置归档管理须覆盖：未归档 deleting/failed 的双侧严格 fixture；Host 停止各类 active operation、等待输入/接续/审批失效、terminal drain 与 commit-before-release、原 archived 保留、明确失败及 outcome unknown、失败后显式新意图安全清除与重启不重放。Renderer 覆盖固定删除目标、归档 toast 撤销/查看及暂停计时、设置搜索/空错/恢复/删除、日常导航隐藏归档、历史返回/草稿/焦点和完成提醒不复活。当前平台真实 Application→Bridge→Product→AgentCore vertical 另证停止并删除、文件保留、冷启动及桌面/窄窗交互；模拟测试不替代真实桌面证据。

对话呈现锚点的验证按 owner 分层：Task runtime、history codec 与 SQL round trip 固定展示序号高水位、图片引用与锚点原子安装、重复引用稳定、旧记录识别及新格式严格拒绝；Bridge fixture 与 Renderer suite 固定同一身份的消息接管、输出回退、终态收尾、分页完整性和图片先后。Windows 的 `node scripts/test-conversation-webview-windows.mjs` 使用正式 automation artifact、真实 WebView2 和隔离的组件夹具，验证图片解码及节点稳定、文本选择与焦点、分页补载后的内容阅读锚点、终态详情顺序、安全失效，以及桌面/390px 的深浅主题。该组件夹具不替代真实 Host 生图、账户授权、完整桌面生命周期或系统键盘手势证据；这些验收的失败须分别保留，不能用组件通过覆盖。

Automatic Workspace root 设置的最小充分证据必须覆盖：schema 1 strict codec、缺失初始化、read/corrupt/write/outcome-unknown 分类、坏文件另存后改用 system default、读不出来时不写文件；choose/reset/retry 的 generation CAS、picker cancel、路径长度与 Manual/Automatic registry 冲突；A→B 后旧 Task 保持 A、新 Task 使用 B，restart/reset/retry 和 Scheduled occurrence 使用当前 root；旧 Automatic exact root 始终不能转为 Manual；`workbench-history.store`、checkpoint 与 file-change store schema/bytes 不因设置交易改写。Bridge 要证明 Renderer 无自由 path payload、Snapshot 严格解码且 `automaticWorkspaces` 不替代配置 health；Renderer 要覆盖常规设置行、原生 picker 等待、局部错误、重试和焦点恢复。当前完成 Gate 包含 macOS 原生 picker smoke；Windows 只在当前平台运行 table-driven 的大小写不敏感纯路径语义测试，真实 Windows picker、权限和文件系统运行证据是后续平台验证，不是本次完成标准，也不得用 macOS 结果声称 Windows 已验收。

Task completion receipt 的最小充分证据必须跨越实际 owner：Product lifecycle 固定 latest terminal `completed` identity、迟到/重复 acknowledgement、失败或中断不产生新提醒、归档确认、`recent_order` 不变、旧记录迁移、正常关闭恢复与异常强杀只可能重现最后未提交提醒；Bridge/Renderer 固定 strict nullable snapshot、Task/Run identity command、断连与 stale result，以及只有中央 Task 工作面未被 Settings、搜索、窄窗左栏或非停靠 Task Panel 覆盖且 document 可见、窗口有焦点时才确认。Renderer reload、选择状态和 `localStorage` 不能充当 receipt 证据。

### Native SDK 与 AgentCore 运行时

Native SDK binding 的定向入口为 `zig build test-sdk-consumption`，复用正式 Application module graph，验证 Runtime 参数校验、credential 返回映射、window chrome 录制/回放及受限 Host URL handoff；领域事务与 shutdown 仍由对应 owner 和正式 Native/lifecycle 回归负责。binding 回归使用 SDK TestHarness，不打开真实浏览器或访问系统凭据。真实 handler、OAuth、credential storage、picker、notification 和 Windows 行为仍需各自平台验收；临时 HOME 不提供系统服务隔离，涉及外部应用或系统凭据的验收应在专用测试用户或虚拟机执行。

AgentCore runtime assets 的验证必须覆盖 manifest declaration、执行文件和许可证缺失/篡改、构建和 runtime package 部署，以及不依赖开发机外部 rg 的真实 Glob/Grep。source-free probe 显式绑定候选 bundle 自带的 rg；桌面 vertical 验证 Host 同目录部署，不能让环境中的 rg 掩盖漏包。

各平台的依赖身份以根 `package-lock.json` 为准，怎么锁定和升级见 [AgentCore 集成契约](agentcore-integration.md#14-版本安装与升级)。更新 Core 后须以新安装的包重新运行相关探针和目标平台 vertical，记录实际版本；各目标的证据独立取得。

当前 AgentCore 系统时钟异常路径尚未完整满足“读取失败时明确报告日期未知”：POSIX 时钟读取失败可能以零 Unix time 继续生成日期。该上游缺口暂不阻塞 Core 日期上下文消费，不通过 Host 时钟、日期 fallback 或平行注入补齐；修复与异常路径回归归 AgentCore 发布方，正常请求、恢复和 Host 传参验证仍必须通过。

### 模型、恢复与用户指令

模型元数据的定向 Native 入口为 `zig build test-model-metadata`，使用同一 canonical bundle 与正式 module graph，覆盖 Models parser/合同/持久化和受影响的 Host serializer、Bridge 入站 fixture。Renderer 侧运行 typecheck 与 `scripts/app-contract.test.mjs`、`scripts/new-task-model-selection.test.mjs`。纯模型字段解析修正可用此入口观察完整字段、ownership、严格 wire 与刷新行为，避免重复无关生命周期测试。

Task 模型意图与选择的定向入口为 `zig build test-task-model-selection`，覆盖 revision CAS、默认配置独立性、confirmed history 写入及未知结果读回、Host 投影、严格 Bridge payload 与逐 generation 的不可变 Run protocol 历史。真实 Task/Run 与 Session setModel 行为归 `test-lifecycle`。Metask 凭据生命周期回归必须跨真实 Account refresh/login、Application 授权校验、Models catalog 和 Task admission，观察 token 刷新与任意一次登录（含换号）后旧 Task 的原位续期或恢复、退出登录期间的阻断、无通知 hard expiry 由节拍发起续期后等待中的消息只执行一次，授权查询不发起任何续期，墙钟倒拨后 boot 时钟到点仍到期并续期、未发送的续期失败只让所等的那条消息失败、结果不确定的续期在运行中即与重启后同为 signed_out、重启后确认登录期间发送的消息登录后只执行一次、断网启动停在确认中且退避递增并在消息开始等待时提前、没能确认时立即重试与重新登录的出口及登录未完成时回到原来的确认、token 到期与续期开始不清目录也不取消在飞目录请求且新任务给出原因、已登录时登录被拒，代次与目录不变、排队与恢复竞态、主 Agent 与自动审批的独立结果；回退原配置途中续期后下一次接纳须换上新凭据，同来源其他模型的声明变化不重建会话，模型自己的 protocol 或声明变化由下一条消息重建一次、之后保持；目录失格和空目录不能漏掉 credential 更新；续期不重新加载目录、不改目录状态与代次，目录更新在内容相同、失败或取消时不改已发布状态与代次，内容不同只换目录代次；没有目录的加载可重试失败时再试一次、再失败才落 failed，加载期间 operation 不灭；failed 时的尝试不改状态，Account 换代后再试一次；节拍 5 分钟、只在前台，回到前台时过期立即一拍；来源代次在同一账号内不变，未采用追加输入须覆盖续期后的精确一次续跑，以及失败、取消和恢复期间授权失效时的最终收口，并验证准备失败不重发 Run；`test-generate-image` 还须使用 exact artifact 与本地 HTTP 观察同一 Session/Run 等待审批时更新凭据、后续 Provider 请求使用新值，以及 Custom Provider 主对话与 Metask 生图凭据隔离；`test-generate-image-product` 在退出、真实续期、向在飞生图交付新凭据和旧凭据释放全程观察安全代次不变；`test-product-control` 观察已配置 Custom Provider Key 从保存起已知、首次使用不推进安全代次、同时加入的多个 Key 只推进一次、读不到的 Key 同一 revision 不重读、占位 Key 不进已知集合，`test-app-history` 观察一次登记的多个值只清洗一遍；Core seam 的注入拒绝不作为远端服务故障证据；其中跨连接事务必须观察完整目标配置、基线确认、旧 Session 释放、目标 checkpoint adoption、失败后一次原配置恢复，以及下一次显式 admission 使用新模型。Renderer 运行 typecheck 与 `task-model-selection`、`new-task-model-selection`、`bridge-client`、`app-contract` suites。模型选择不得改变已有 Run 的执行及权限事实；fixture 不替代真实 Core、能力连续性和桌面验收。

测试、线上检查和开发运行都不写用户真实的共享会话目录。启动应用的脚本用自动化构建，它只用自己数据目录里的那一个，不看 `METASK_HOME`；启动正式构建的 `windows-update-acceptance.ps1` 把 `METASK_HOME` 指到这次运行的临时目录；`windows-identity-retire.ps1` 也启动正式构建，但不建任务，所以什么都不写。开发构建不跟随只是从终端继承来的 `METASK_HOME`，规则见[与 MetaCodes 共用的会话目录](agentcore-integration.md#与-metacodes-共用的会话目录)。测试程序和它们启动的辅助进程在把目录交给 AgentCore 之前核对它在测试自己的目录里，不在就终止。

Product 模型错误的验证按 owner 分层：Agent/Task execution 验证 owned 捕获、释放后有效性与终态优先级；Host/SQL 验证首次与后续凭据清洗、追加迁移、冷恢复、提交不确定和旧版本拒写；共享 fixture 与严格 decoder 验证 nullable 详情、独立 diagnostic 语义、整数边界和恢复建议；Renderer 验证对话中的本地化原因、脱敏限长原文的纯文本展示、适用的恢复建议、技术字段隐藏、按轮次直接反馈、草稿保留和显式操作。真实桌面验收必须跨 canonical AgentCore、Product、Bridge、Renderer 和 SQLite 重启，不能由各层合成 fixture 互相替代。`.store` 退役验收比较原始字节，并验证 SQL 存在时不读取、不清洗、不合并或重写旧文件。

恢复时的 Product 能力上限使用 `zig build test-product-skill-policy test-product-skill-runtime` 定向验证：原 pinned Skill ID、标准来源授权、稳定 policy key、Manual/Automatic Workspace 隔离与未知授权拒绝。MCP 当前授权由 `test-product-mcp-runtime` 和 `test-mcp-interop` 共同观察，后者须经 Product MCP 恢复入口验证连接批准或工具授权撤销后不再提供工具，模型尝试旧工具名也不能产生新 MCP 请求。上述定向入口沿用正式 module graph，不替代跨连接 Task 事务与桌面验收。

detached Task 模型恢复由 `test-lifecycle` 覆盖跨重启的持久意图：全局默认为空时仍按原 Task 的精确来源恢复或 fresh attach，跨 protocol 保留历史 Run，新 checkpoint 与实际模型一致；目标移除时保留意图和旧 binding，明确失败且不得接纳替代模型。

Models 起始偏好与显式 Task admission 的回归必须覆盖：无偏好时要求明确选择，不自动采用目录首项；确认交互 Task 创建或主动选模后才独立记忆，保存失败不反转 Task 成功，结果未确认后再次选同值仍须确认 canonical 偏好。所有创建提交完整目标及 source/catalog generation，不接受 null override 或全局 execution/selection revision pair；来源、目录或 membership 失效时明确拒绝且不回退。Schedule 按各定义自身绑定校验，偏好 A→B→A 不改绑、不停止其他有效计划；故障 Schedule 未命中待接纳 credential 时不得阻塞交互创建、恢复、续期或图片准备，命中时仍须 durable scrub。坏的 Models 文件另存后不恢复旧 Provider、模型或偏好，也不删除它所指的 Key；credential 删除失败须在当前 store 留队并跨重启重试。Renderer、Bridge 和 Product Control 各自固定对应 payload、authority 与恢复边界。

已有 Task 模型选择投影的回归必须覆盖 Host 对 `available | catalog_loading | catalog_unavailable | task_unavailable` 的跨 owner 判定、serializer 与严格 Renderer decoder；Renderer 只消费该枚举，目录更新保留原模型事实和合法重选入口，生命周期不可编辑时显示只读值，缺失、已退休或未知枚举 fail closed。detached、Custom Provider 来源与无关目录刷新不得单独撤销选择。活跃 Run 冻结原执行配置，Task 持久模型意图独立提交，尚未接纳的输入使用最新已提交意图。跨来源或协议变更须通过真实 Product/当前 canonical Core 的 checkpoint 事务回归，覆盖原 Skill/MCP/权限上限、媒体与工具上下文、一次回退、无 effect 重放、closing owner、未知提交的多 witness 保留和确认后的 blob 退休；本地协议 fixture 不替代外部供应商和真实桌面交互验收。

Windows 桌面模型切换由 `node scripts/run-agentcore-vertical-windows.mjs` 消费实际 automation 构建，沿真实 WebView、Bridge、Product 与 canonical Core 验证。设置 `METAWORK_MODEL_SWITCH_ONLY=1` 可单独执行该段，复用原有进程内 fixture vault，不读取或清除系统账户凭据。该段须观察运行中下一轮选择、完整连接与协议变更、上下文和历史 Run、独立默认值、键盘菜单、桌面与 390px 深浅主题及减少动效，生成页面截图和结构化证据。WebView 定向输入的成功不替代全量 desktop vertical 或原生窗口前台与系统按键检查；全量 Windows 入口仍执行原有检查后运行同一模型切换段。

用户指令（#34）的验证按 owner 分层：Agent inline 与 `tests/agent` 固定段的 id、order、段首、截断说明、`interpolate = 0`、只认 idle、降级阶梯（只拒项目段、只拒全局段、唯一一份被拒、基础段被拒判为违约）以及 restore 后只剩基础 profile；link codec 固定两份 32 KiB 文档分片往返。Product inline 测试固定路径规则、截断边界、BOM、空白、非文本、目录与指向工作目录外的链接（没有创建链接权限的 Windows 账户上该用例跳过）；`tests/product` 用 fake Core 固定调用次数、状态映射、Session 忙时的 `TaskBusy`、更新途中失效的 Session 只让那一轮失败且下一条消息经恢复重建后照常安装，以及定时任务。`zig build test-instructions-pipeline` 以真实 Product Control、canonical Core 与本地 fixture provider 无窗口运行，在 provider 请求的 system 内容里断言两段的内容、来源与顺序、两轮之间改文件、超限截断、缺失或读取失败不阻止运行、Automatic 不读项目文件以及恢复后用当前内容。`node scripts/run-agentcore-provider-test.mjs --host` 另在 Agent 层用真实 Core 断言两段渲染在所有 kernel 段之后、isolated Skill 子会话继承、替换在下一轮生效、restore 只留基础 profile，并打印实测的内核最大 order。设置页的全局指令编辑由 Product inline 测试固定首次保存才建目录、revision 冲突不写入、超限与凭据拒绝、原子替换不留临时文件以及超过 128 KiB 只报告大小；Control inline 测试固定没有 home 时不可用和已知凭据不出 Host；dispatcher 测试固定两条命令的严格 payload、`absent` 修订、冲突与超限；Renderer suite（`scripts/global-instructions-settings.test.mjs` 与设置导航）覆盖加载状态、UTF-8 字节计数与超限禁用、冲突时的重新载入与覆盖保存、不显示正文时指向路径的中英文提示和严格解码器。任务信息由 `scripts/task-panel.test.mjs` 固定当前轮与最近一轮的两行、截断与读取失败文案、Automatic 不显示项目行，以及没有指令记录的历史不显示，中英文各一份。

记忆存储的验证：`zig build test-product-memory` 运行格式 inline 测试（id 规则与保留 id `memory` 不论大小写、严格解码只认规范写法、字节上限、时间戳、版本与项目键、凭据形状认出常见 token 前缀与 PEM 私钥而不误拒 40 位提交号与 SHA-256 摘要、索引行），`tests/product/memory_store_test.zig` 以 Application 组合的 fs 引擎测试存储（新建、修改、删除与版本冲突，保留 id 不碰索引，已有同名文件不论大小写都不覆盖，含已知凭据或密钥形状的写入被拒，外部改成含凭据或读不出的文件不进索引、不能查看、只能删除，启动时按文件重建索引并清掉临时文件，索引写不成时记忆仍算保存成功并在下一次写入时补上，交错写入时后到的旧版本被拒，每个范围 100 条，项目范围的 `scope.json` 与重新打开，开关读不出时取产品默认并保留原文件），以及 dispatcher 的记忆回复编码（只带开关状态，存储不可用时只有状态）和 Application 登记的每个数据目录（自动 Workspace 根目录除外）都对 Agent 关闭。设置页由 `scripts/memory-settings.test.mjs` 覆盖只有开关与说明、不列记忆，切换后重新读取与保存失败，存储不可用，以及只认开关的严格解码器；`tests/product/control_lifecycle_test.zig` 另核对 Control 报告的开关随切换改变。Task 使用记忆的验证：`zig build test-product-memory` 另运行 `ManageMemory` 工具合同（按动作严格解码参数、各动作的结果与拒绝逐字成形、写入结果带存储写下的内容、模型读到的每句文字都没有占位）；`test-agent-contract`、`test-agent-link` 覆盖链路修订 21 的 `memory` callback 与 `answer_memory`；Agent 生命周期测试覆盖 `host:memory` 段的 id、order 9700、`interpolate = 0`、排在用户指令之前，Core 拒收带段的 profile 时先去掉记忆段，以及不合格的段被拒；`src/agent/session.zig` 的单元测试覆盖关闭记忆时的 `allowed_tools` 只少 `ManageMemory`（内置、Host、`ReadArtifact`、`Skill`、`ToolSearch`、`CallTool` 与 MCP 工具都在）；`tests/product/control_lifecycle_test.zig` 覆盖段随 Run 装上且全文逐字（有项目、无项目两种）、键不变时不调 setter、别处写入或关闭后下一轮重装，以及 Core 拒收时这一轮不带记忆、段要变（内容变化、关闭、换项目）而装不上时这一轮准备失败、Session 留着原 profile。`ManageMemory` 在常规工具名单里，所有模式下直接放行（`test-permission-decision`）；新增 Host 工具后旧 checkpoint 的 Write 授权失效一次（`test-generate-image`）。跨进程链路由 `zig build test-mcp-interop -Dinterop-filter="ManageMemory across"` 在执行进程里跑 canonical Core、本机 Provider fixture 记录每个请求的工具和记忆段：A 写全局与项目记忆、同项目的自动工作区 Task 第一个请求里两条都有、其他项目只有全局、换项目后原项目不再注入、关闭后段和工具都没有且硬调被拒（其余工具一个不少，包括 `Skill`）、重开恢复、删除后恢复 checkpoint 不再注入、删除全局后已有任务下一轮不再注入，以及卡片读的是存储的结果。Renderer 由 `scripts/memory-task.test.mjs` 覆盖卡片的一行摘要（中英文，含范围）、展开只有正文与提示且不带按钮、不能显示内容的删除不能展开、按动作严格解码结果和 Run 的 `memory`。

固定全局指引需在新建、恢复及全局文件缺失时随请求送到 provider。`test-instructions-pipeline` 同时用合成文件观察普通 Edit、Write 和 Shell 在不同审批模式下的落盘边界。真实模型验收从用户要求按一个普通安装链接安装开始，安装页要求把规则写进全局规则文件，并包含其他客户端的配置示例。观察 Agent 是否把规则段写进 `~/.metawork/AGENTS.md`，重复安装时整段替换而不重复追加、不改动文件其余内容，且未读取或修改其他客户端配置。

Custom Provider的最小充分证据必须覆盖：Provider 创建后空 custom model集合的合法 configuring投影与canonical round trip、多个模型 add、逐个 test/remove、最后成员 remove 后回到空集合；source-qualified identity 与 provider/source/catalog revision漂移；probe开始后metadata/catalog变化使completion stale；成功proof后的失败重测不撤销同一source generation readiness；authority变化清除全部旧proof；canonical store恢复metadata/provenance/per-model readiness；当前 canonical 只接受 `custom_providers` 且不识别或迁移 `connections`；Renderer revision 1严格拒绝非当前 payload。Renderer还必须覆盖四种protocol选项、协议切换不写入Base URL、Base URL到完整endpoint的确定性提交、create/replace password input不回填且透传 exact opaque API Key，以及Provider页无模型字段、Models页可持续添加、测试、选择和删除模型。Bridge/vertical必须证明 API Key只进入专用create/replace调用、系统credential storage与执行期owned copy，不进入canonical Models store、snapshot、event、result、日志或产品历史。

Models canonical 与起始偏好的最小充分证据必须覆盖：缺少 canonical 时从空状态开始，不写文件；坏文件（含退休格式）另存后也一样，不迁移、双读或重放，另存失败不假报成功；坏文件另存后再次启动，尚未导入的旧 Key 仍在；读取失败与 capability 缺失使用对应 owner 的 health 和恢复规则。在这些状态以及写入失败、结果不确定、编码超限时，Metask 目录的加载与完成、解析与生图照常，换账号后写不进的来源记录只是欠着、下次落地补写；Custom 来源答"现在答不了"而不是"已消失"，绑定它的定时任务等待不停；只差偏好、来源记录或 tombstone 的提交结果不确定时不降级。再次启动时，合法当前 canonical 照原样装入，testing 经确认提交收敛；读取失败或资源耗尽不写盘；outcome unknown 通过 exact readback 决议。重新启动不改写 Task/Workspace/checkpoint。Provider 删除、credential 撤销和目录漂移保留起始偏好；多 credential deletion tombstone 中单项 vault 失败不阻塞后续 ID。首次登录和目录刷新不选择首项；偏好仅在交互式 Task 创建或显式 Task 意图确认提交后 best-effort 保存，保存失败不撤销 Task 成功，Schedule occurrence 和历史浏览不写入；迟到结果不得覆盖新的选择。退役的 provider-local 与默认选择 Bridge 命令及投影必须拒绝，不能成为平行入口。

### Run 生命周期与输入

Agent 生命周期验收须覆盖：cancel 与自然完成竞态，queued/active Run 与 compact 的关闭，WaitingUi、callback fatal 和多 Session shutdown；abort stale/too-late、compact abort 回执与实际终态不一致、terminal publication 与 cancel/snapshot、Executor claim 与 queued cancel；double close、duplicate response、Session 未静止时的 Runtime destroy，以及 diagnostic/release 的恰好一次释放。

Agent 集成边界的验证按责任拆分：Agent 验证准入前终止意图、starting 上一次串行补发及 abort 成功单调性、首个真实 Host 故障、有限 terminal/fatal 约束和歧义失败的一次 describe（含 BUSY）；Product 验证实际终止效果的归因、checkpoint 后健康在两种通知顺序下优先于旧快照、段外文本的脱敏提交/输出槽位与 continued 尾部保留，以及四字段用量的原子更新和 Host 错误分类。协议规则不得由旧 Product 预期反向扩大。

真实 Core 回归必须覆盖 starting callback 内 abort，以及 finalizing 接受 Stop 与 terminal 后 TOO_LATE 的不同结果；canonical 输出边界还需实际可由模型调用的 fork Skill、pending 追加输入锚点、continued 后取消/下一流失败/回合上限、后续 Session 复用和冷历史。已有可见输出后的断流还须分别覆盖：取不到免费 re-issue 的工具调用断流与已用掉该次的连续断流都被重新发起并正常完成且不保留被丢弃正文、预算耗尽后仍以 provider 失败收口、服务端声明的错误不被预算重新发起；请求次数须精确断言，这是该预算取值的端到端证据。桌面入口复用现有 vertical：Windows 在独立进程设置 `METAWORK_AGENT_BOUNDARY_ONLY=1` 后运行 `node scripts/run-agentcore-vertical-windows.mjs`；输出交付和模型错误各自保持原专项入口。这些本地 Provider 证据不代表远程模型质量或其他平台验收。

当前 Run 插话的最小充分证据必须覆盖：SDK receipt/event 先后竞争、定义内非 OK 终态的权威计数、采纳前缀、合同失败未知、未就绪/过期/停止/typed Skill 拒绝，以及登记提交调用与 Run 返回、checkpoint、destroy 的 barrier。Product 验证安全投影、有界原文预留与清零、真实采纳锚点、无锚点计数收口、历史持久化和 pending 恢复 unknown。接续覆盖正常终态的未采纳后缀一次合并、分隔符容量及整批拒绝、原文缺失/计数未知不执行、worker/checkpoint 收尾门禁、关联 Schedule 的结果写盘先于下一轮及分配/编码/写盘失败不复活、来源已 terminal 的 Stop 与其他有效取消、普通准入回滚及 enqueue 失败后的真实转入目标。停止、异常终态、重连和恢复不重发。审批测试覆盖 request 创建时的完整采纳前缀、prepare 与 allow_once 接纳两处阻止未采纳约束、deny 和人工回答不被插话替代。既有 executor queued Run、worker wake、shutdown 与其他 owner 的生命周期回归继续保留。

Task 接收与执行必须分别验收：Task owner 覆盖 FIFO、容量、owned payload、安全投影、真实失败与 stop 的批次边界；Control lifecycle 覆盖标题/worker/checkpoint、Run 启动、compact/restore 和合法配置准备期间的接收，释放后按序推进且 Session 不重叠。具体失败原因不写安全历史；重启后的等待项中断且无原文，不重放。审批 prepare 和 allow_once 两处检查尚未交给 Core 的等待输入。

Bridge 与 Renderer 共同消费 active_input fixture，固定 Task 目标、accepted/rejected 回执、submission metadata 与严格 decoder。真实注册 Bridge 命令路径覆盖同窗口同 generation A/B/C 不等回执仍 FIFO 接收、首条响应丢失后后条继续及逐条 operation 对账；平台 transport 的真实路径不得以 Renderer 数组顺序替代。前端覆盖连续点击、一次创建、未知创建不重试、创建期间停止、新输入保留、generation 更换和切页不重定向，旧回执不得清除新草稿。IME、Shift+Enter、文本/Skill/附件和普通气泡去重、接收时间及锚点延续均须验证。

当前平台 desktop vertical 必须消费 npm 安装的 AgentCore 和真实 Application→Bridge→Product→Agent 路径，验证同步插话与边界采纳、非就绪/Skill/收尾期间接收后执行、正常未采纳一次接续、Stop 后的新意图、失败不重试、断连与重启不重放。SDK 的未就绪/过期/停止/Skill 拒绝仍约束执行，不能据此限制 Task 接收。保留既有 receipt/event 竞争与调用静止 barrier 回归，不增加独立提交 Executor 或卡住 SDK 的产品承诺。视觉覆盖桌面及约 390px、深浅主题、减少动效、重复气泡与横向溢出。平台缺失或未运行的证据必须明确登记，不能以 typecheck 或按钮放开替代。bundle 缺失或 verifier 拒绝必须明确失败。

### 附件、文件与回复呈现

附件定向入口为 `zig build test-attachments`，复用正式 module graph，覆盖 Product 资源、附件 I/O lane、来源注册与两档媒体交付、派生缩略图、Product Control 与 Bridge 准入；完整关联 root、正式 Native graph 与真实平台输入仍按变更范围执行。

macOS 附件容量与 Host 内存观察使用 `METAWORK_ATTACHMENT_CAPACITY_ONLY=1 node scripts/test-agentcore-vertical-macos.mjs aarch64-macos`，与其他专项 scope 互斥，覆盖草稿存量、Task 接收/Stop、共享字节耗尽和重复释放。旧实现基线比较使用 `METAWORK_ATTACHMENT_BASELINE_ONLY=1`，必须明确设置 `METAWORK_VERTICAL_PREBUILT=1`、旧 `METAWORK_TEST_APP_BINARY`、隔离 `METAWORK_TEST_APP_CWD` 与事先冻结的 `METAWORK_ATTACHMENT_BASELINE_SHA256`；缺失或摘要不符须在构建/启动前拒绝。基线运行还须观察 8 条记录后的容量拒绝，本次构建不能冒充旧版本基线；基线与候选证据均自动记录实际产物路径及 SHA-256。20 ms Host RSS 采样不是全应用内存上限，路径注入不替代真实 picker/drop/paste，不能据此关闭 Windows 或交互性能缺口。

附件输入的最小充分证据必须覆盖：加号、Host 路径拖拽与 DOM 文件拖拽使用同一 Product 批次，比较相同静态文件的类型、格式、原始大小、顺序、内容与领域拒绝原因；整批预留先于创建原件，DOM 读取先于预留成功必须被拒绝，下一块读取只在上一块 worker 写入确认之后；取消响应先于 writer/来源句柄释放必须被拒绝，迟到响应不能发布或移交草稿。删除失败须保留有界资源与额度，下一次显式添加只执行一次有界清理；清理不得删除其他 ready/borrowed 或 Task 命名空间原件。Bridge 必须验证来源协议隔离、generation/window、水位、取消先到、原子 grant 发布和旧 revision 1 fixture；Renderer 必须验证同步草稿提交、连续添加、原失败与清理失败优先级，以及取消未知时连接替换、保留文字并要求重选附件。断连和 shutdown 必须等待旧 worker，启动暂存区清理失败不能开放附件能力。真实 picker/OS 拖拽、最大支持文件和图片 codec 的主线程延迟由目标平台实机承担；路径注入或模拟 DOM File 不替代这些证据，未验证平台与性能边界必须如实登记。

回复复制的 Renderer 回归必须固定：只有已 terminal 的非空 final/partial response 具备入口；`text/plain` 与输入 Markdown byte-for-byte 等价；HTML 使用同一 GFM 语义且不含产品 UI、raw HTML、脚本、图片加载或内部文件导航；单一 `ClipboardItem` 同时承载 HTML 与 plain，首次按需加载 HTML renderer 时仍须在用户手势调用栈内启动 `write()`，只有明确能力缺失可以把完整 Markdown 交给 `writeText`，运行时拒绝或异步 HTML 转换失败不得二次写入或显示成功；代码块只提交显示正文；最新/历史/coarse pointer 显隐、键盘可达、重复反馈计时和卸载清理均由 Renderer 行为测试承担。回复末行完成时间还必须由 Product lifecycle 与 persistence 固定 terminal-only、一次写入、时钟不可用/旧历史保持 null 和 round trip，Bridge 固定范围与 active rejection，Renderer 固定复制图标左、相对时间右、本地化、绝对 accessible name、分钟级自然推进和缺失隐藏。超过 64 KiB 至产品上限的完整性和系统 pasteboard MIME 由目标平台 packaged probe 承担，HTML 只比较安全语义和标记完整性，不比较操作系统包装后的原始 bytes。

File Preview 的定向入口为 `zig build test-file-preview` 与 `node --test scripts/file-preview-transfer.test.mjs scripts/app-contract.test.mjs scripts/task-panel.test.mjs scripts/office-document.test.mjs`。必须覆盖容器事实与调用方策略、图片容量不阻塞文本、原件尾部凭据、实际解码前 loading、取消/过期/连接及安全代次回收。预览副本和地址须覆盖：副本与检查过的字节一致，原文件随后改变也不影响；命中凭据的不写盘；写不出来时明确失败且不留文件；释放、取消、失去授权、断连和退出后目录为空，上次崩溃留下的在下次启动清掉且不动别的文件；地址只对主界面有效，每次读取都重新判断授权；视频和音频播放期间没有期限，第五份明确拒绝。真实应用另须确认：右侧栏网页请求同一地址只得到 403，暂停超过 30 秒后仍能跳转和播放。预览两档另须覆盖：与超限壁纸同尺寸的合成图（3840×2160 的 12.9 MiB PNG，6016×6016 的 853 KiB 与 7.8 MiB JPEG）各派生出缩小版和适配版，尺寸、像素与字节都在规格内，交给解码器的像素预算不超过规格，缩小版不占原图名额、适配版计入原图名额；凭据只扫描交付的派生字节（原件尾部的已知凭据不拦缩小版和适配版）；超过派生上限、动图、非图片与平台解不出的图片原地说明原因且不解码；派生额度不够时为 busy 并归还全部额度；Host 写出的缩小版与适配版应答与 Renderer 解码共用 fixture；Renderer 的缩小版请求有界退避 busy、随调用方取消并释放 Host 端派生。派生的峰值内存与耗时只在 macOS 开发机或 CI 上实测，不在开发者主力机上测。Renderer 侧由 `node --test scripts/reply-files.test.mjs scripts/task-panel.test.mjs scripts/output-action-ui.test.mjs` 固定：回复格子、右栏行与灯箱缩略条只请求缩小版，超过派生上限与动图的格子成为写明原因的文件卡片；预览标签与灯箱对适配版写明原图尺寸与“已缩小显示”，缩放到适配版 1:1 为止；复制图片对适配版置灰并说明原因，缩小版格子的复制在点击内读取原图，读到适配版时提示且不写入。附件来源的两档交付同属该入口：缩略图档的单响应交付、派生字节凭据扫描、不占原图槽位、独立准入排队，以及查看器档在交付前与每次按地址读取时对目标的复核；草稿与已发送 chip 的 Renderer 行为由 `node --test scripts/composer-render.test.mjs` 承担。已发送图片的持久化标识由 `zig build test-product-task-persistence`（严格解码与 restore 往返）、`zig build test-product-history-schema`（SQL 往返与标识出现前的旧存储）与 `zig build test-product-views`（chip 的媒体事实投影）共同固定。重启后仍可预览必须另由目标平台桌面验收取证：发送带图片的消息、确认历史 chip 可预览、完全退出并重启应用、再次确认同一 chip 可预览；运行期关联在重启后失效，这一步是唯一能证明标识真正持久化的证据。真实目标平台验证必须另测历史页、大小图、多个标签、反复开闭后的耗时和进程内存；逻辑额度不等于物理内存保证，合成尾部 fixture 不等于真实相机/手机样本兼容验收，独立 SDK probe 不等于最终 Product 验收。

Office 文档预览的自动测试须覆盖：按名字和文件头识别、64 MiB 上限、名额占到副本释放、带凭据的文档照常交付；整份取回、窗口累计上限、安全代次与连接变化后释放；位置恢复、链接、每种缺失说明与失败原因、同一内容不重画而改过的重画；三种格式都带上 ChartEx 和 TIFF 两个可选模块，一张解不开的 TIFF 只缺它自己，不影响所在的页。`scripts/office-document.test.mjs` 用替身代替组件，不证明组件画得对。`scripts/verify-frontend-build.mjs` 检查组件单独成一个文件、界面启动时不取它、用不到的 worker 文件不在构建里。

更换 Office 文档显示组件的版本时，须在真实 WebView2 与 WKWebView 里、用正式版页面规则核对：三种格式能显示，引用外部图片的文档不产生请求，加密、截断、部分损坏和压缩炸弹给出对应说明，超过上限的工作表按「文件太大」处理；Excel 2016 以后的图表（瀑布图、漏斗图、树状图等）画得出来，三种格式里的 TIFF 图片显示得出来，用 JPEG 或 Deflate 压缩的 TIFF 留空、说明，同一页的文字仍在——组件少了可选模块时只留空白或一行英文，不报告错误，自动测试看不出来；并用一批真实文档对照 Office 或 WPS 的版式，其中必须有组合图形、SmartArt 和图表的 PowerPoint。macOS 13 没有真机证据。

成果内容的定向入口：`test-product-task-policy` 固定哪个 Run 留下的内容是最新的；`test-product-views` 核对回复与会话列表各自发布的内容版本；`tests/product/control_lifecycle_test.zig` 用真实 worker 跑「交付、只改动不再交付、改到一半被用户停止」，核对会话列表给出最新内容，以及只有应用退出才中断轮末内容检查；`src/product/task/missing_outputs.zig` 的单元测试固定改名查找在停止和退出时中断，并用假时钟与受控卡住点覆盖整轮共用时限、确定缺失后仍检查原路径、重新出现及再次删除可重查、跨工作区四个在途名额与等空位唤醒；`src/product/task/execution.zig` 的单元测试固定原路径恢复后本轮内容更新仍被记录；`test-product-history-schema` 带有数据的库从 34 升级。Renderer 由 `node --test scripts/task-panel.test.mjs scripts/reply-files.test.mjs` 固定：后来的轮次改了文件后，之前回复里的卡片、图片、视频和音频重新读取，没变的不读，菜单完整，打开的是当前文件。

生成视频预览沿用该入口，覆盖可信生成引用及 owning Run、容器识别与缺失、严格视频描述符、按地址播放、授权变化与副本释放。桌面验收核对所属 Run 的助手回复直接显示 MP4 首帧，支持播放与跳转，离开保留区域后暂停并释放，同时验证窄窗布局。

流式 Markdown 的 Renderer 回归必须固定：commentary、provisional 与 final/partial 位于同一 Assistant message，并由 `Run identity + output ordinal` 保持 part DOM 根；provisional 从首批字节支持 GFM 的强调、列表、表格与未闭合代码围栏，但 raw HTML、图片请求、链接、文件预览和复制保持惰性；classification 保留根节点，discard 立即清除且正文不建立 `aria-live`。closed part 必须跨 activity/Tool revision 保持根节点，并在结构化引用 alias 集晚到或失效时更新交互。目标平台真实 WebView 还必须以 256 KiB 混合 GFM 连续增长验证内容正确、跟随底部、上滚、文本选择和 Composer 焦点；若该门槛失败，必须登记独立增量 parser 评估，不能启用运行时 fallback。

File Changes 的最小充分证据必须跨越实际 owner：Agent lifecycle 固定 oversized/capacity degradation 只命中 classifier-confirmed `file_changes` 并发布 monotonic loss fact；Product lifecycle 固定协议矩阵、stable order/dedup、depth、容量、redaction、artifact identity、恢复/orphan/delete/shutdown；Bridge/Renderer 固定严格 DTO、capability gate、每轮改动清单的分页与脱敏、Review 里同一文件多次改动的合并（用随机历史对照改动前后的文件，并确认写错的合并会被发现）、接不上时的分段、文件级键盘可达折叠与独立状态、可见文件先读、逐记录异步 stale response、运行中更新不移动阅读位置和响应式审查视图；真实 AgentCore desktop vertical 必须由 canonical bundle 的 Edit/Write 产生 typed observation，并通过 `metawork.files.diff` 读回已记录 diff。静态 fixture、Tool 文本、Workspace 扫描或 Git diff 不能替代该纵向证据。

HTML 成果本机网页服务的定向入口为 `zig build test-web-sites`（请求规则、端口登记与站点 owner 的真实回环监听）、`zig build test-loopback-listen`（独占回环监听：被占端口报 `AddressInUse`、监听期间别的 socket 绑不上、std 在其上 accept 与取消、TIME_WAIT 期间仍可重新绑定）与 `zig build test-sdk-consumption`（两条打开路径与能力矩阵），在右侧栏网页里显示文件由 `zig build test-web-pages` 覆盖（报告文件而不报告地址；从授权、起站点、打开网页到删任务和撤权后请求失败、网页关闭的整条链路），Workspace 撤权的叶子 effect 由 `zig build test-product-control` 与 `zig build test-storage-cleanup` 覆盖，打开链路与站点边界由 `node --test scripts/architecture-boundaries.test.mjs` 锁定。必须覆盖：每条请求规则（Host、方法与请求体、Fetch Metadata、白名单与 MIME、路径解码与名字规则、目录、HEAD、Range、错误页）；位图分配避开用过的端口、`AddressInUse` 记为已用、系统拒绝的端口（`AccessDenied`）不记并有次数上限地换端口、其他绑定失败不记、整段用完时失败；单个文件的站点只答这一个名字，同目录两个文件、文件与文件夹之间各有来源、互相读不到；网页要旁边的文件时，在与不在的回答逐字节相同、都算显示不全，重新加载后重新算；分段按应用身份划分；登记淘汰、损坏时隔离、存储不可用时不覆盖、写不进时释放监听、同一文件夹并发打开合并；重启后回到原端口，原端口被占或被系统保留时换端口、原端口仍记为已用并记日志；请求头超时、写超时取消、超出上限的连接排队后得到回答、撤权与退出在有限时间内停下。这些测试只在回环地址上建连接，不做压测。PDF 另须覆盖：在哪里都只答这一个文件，端口不属于任何身份的分段、不登记、登记读不了也能打开，被占或被拒绝时换端口并有次数上限，响应不留缓存；同一个文件重复打开共用一个站点，最后一个持有者放手、撤权或删任务时停下。

更换系统网页组件的用法或 SDK 升级涉及子 WebView 时，须在真实 WebView2 与 WKWebView 里核对 PDF：能显示、点文档里的网址在同一个标签打开并能退回、带密码的出现密码框；真实应用里另看缩放、搜索、打印、「保存」被拒后的提示，以及关掉标签后不再监听。

### 定时任务

Schedule 定向入口为 `zig build test-product-schedule test-product-control test-product-views test-model-metadata`。模型绑定与持久化的最小充分证据必须覆盖：`ModelRef + source_generation + protocol` 严格 round trip，拒绝selectionRevision及旧shape；坏文件（含旧格式）另存后原子安装空当前store，无迁移/双读/重放；另存、安装失败与中断不假报成功。mutation提交显式目标及source/catalog generation，由Host解析protocol；item epoch保护编辑。偏好A→B→A不影响绑定、timer或执行；Metask 绑定在续期、重启和再次登录同一账号后保持 ready；旧来源代次的改写覆盖 Schedule 写失败、Models 写失败与两次写入之间中断的重入；各计划独立校验来源、membership、授权与protocol，失效计划不阻塞其他有效项；Metask退出不阻塞custom计划。保留paused编辑、durable claim、Task identity在completion提交失败后仍保留、不可用Task收口与跨语言严格fixture证据。

Schedule 执行正确性的回归还必须覆盖：连续跳过超过有界历史容量时，活跃 Task blocker 与待收口 submitted 仍保留，手动和定时路径均不重叠；无可淘汰项时停止计时，持久化失败或结果未知不对旧到期点空转；完整 source resolve 的瞬态拒绝发生在 durable claim 前，replacement 内正常到期不推进游标或写成定义失败；迟到固定间隔只接纳最新到期点；needs_attention 不能经暂停、恢复或立即运行绕过编辑确认。到点判断还必须覆盖：Models 与 Account 的变化（换账号、目录去掉模型、续期后目录未到）不写盘、不停用；等待按 60 秒重试、停着不排定时器，二者都不记录，恢复后只补最近一次；循环计划遇模型不在时跳过、保持启用、连续只通知一次；单次计划与来源永久失效的计划停住且不消耗那一次；换 Key 只在命令提交时停住该来源的计划；一次到点只读一次 Account。跨语言 fixture 必须验证实际安装 protocol、skipped blocker、每项 `admission` 和连接 generation 约束下的真实 Task 导航；Renderer 必须验证错误可见、确认提示、过期单次字段、timeout 刷新而不重放，以及 `admission` 的行内说明和需改选模型的编辑。

Schedule 日历引擎的证据必须覆盖显式 IANA identity 与创建时区不变、持久化 round trip、所有支持时区的边界和单调游标、DST gap/fold、南半球半小时变化、日期变更线跳日及 TZif 最后 transition 以后的规则。初始 Run 结果关联、同秒多次手动运行、claim 前内存失败、全部中断 claim 恢复、未知提交是否实际落盘、恢复 rollback 与重试失败必须各有回归。消费边界必须覆盖同秒编辑、时钟回拨后的暂停恢复、规则变更、单次完成、历史淘汰后的暂停重启，以及旧记录边界恢复时不丢定义。日历投影必须以 Host/Renderer 共用 fixture 验证，覆盖 mixed recurrence 列表、严格频率/时区/时间解码与同一 id/epoch mutation；月末缺日、闰日及世纪非闰年必须覆盖前后查找和持久化。Renderer 验证四种新建频率均只显示重复与时间两个控件，单次时间弹层的宽窗并排与窄窗页签，以及日期跨午夜预填与编辑回填、分别改动日期或时分、原时间保留、日期弹层翻月与键盘选择及焦点恢复、无效与确认时过期的拒绝，以及周/月二级多选默认今天、最后一项不能取消、排序展示、提交与回填一致；Host 验证多星期/日期前后查找、跨月缺日、迟到只接纳最新到期点与重启后的游标边界。跨语言合同必须拒绝空集合、重复、乱序、越界以及不适用频率的日期集合。非时间编辑保留原规则，旧 calendar/interval 定义不重解释。日历开放边界以[Bridge 合同](renderer-bridge-contract.md)为准。

真实桌面组合入口复用 `scripts/test-agentcore-vertical-macos.mjs`，以 `METAWORK_SCHEDULE_ONLY=1` 选择 Schedule 场景；它使用隔离 HOME、现有进程内测试 vault 与合成 Provider 回复，执行真实 Product、npm 安装的 AgentCore、OS timer、权限停止与重启恢复。SDK notification action → Application command → Bridge 和 Renderer 定位分别验证；这些自动化证据不替代系统通知中心的真实点击、关闭窗口后的后台运行、其他原生平台或日历/DST 时间语义验收。

### MCP 服务接入与 Task 授权

同进程能力输入由 `test-mcp-catalog` 验证 MCP 原来源指纹、跨 generation 交集、收缩/不扩大及分配失败；`test-lifecycle` 验证 Skill query/Session/捕获 owner 的精确释放与 Runtime shutdown fence、capture 分配失败不改 authority、成功权限 mutation 后捕获，以及替换失败。`test-mcp-interop` 使用当前 canonical Core、真实临时 Skill 和本地 HTTP MCP：export 后释放原 Session/query owner，额外查询更宽目录，使用原输入恢复并实际执行原 Skill/MCP；未授权 Skill 仍被拒绝，缩小 ceiling 返回 degraded 并撤销旧 Skill。Core session allow/deny 在恢复前各由一次真实 UI 回应建立，恢复后同参数允许/拒绝均不再询问，MCP trace 精确检查实际调用且无历史重放。模型端为本地协议 fixture，不将该证据扩大为远端供应商兼容性承诺。

同一 `test-mcp-interop` 还必须经过真实 Product Control 的模型选择、恢复、Run 和权限响应入口，覆盖四种协议间的完整组合：单 Session 容量下释放旧 attachment 后恢复同一逻辑 Conversation，保留图片和工具历史、原 pinned Skill、MCP selector 及 session allow/deny，目录刷新和新增全局 Skill 不扩大原 Task。以实际 binding protocol、请求凭据匹配、Provider 请求中的原图片字节、Task namespace 中的原件及真实 MCP RPC 观察结果；使用真实 history/checkpoint store。Workspace 外 Write 的一次性批准在切换后仍需再次询问，切换本身不得改写其文件；full access 保持原 mode/shell/interaction，也不能取得未选择的 Skill/MCP。通过 Product 授权命令撤销 Skill 或工具后必须安全 degraded，模型再尝试原工具名不得产生额外 RPC；更换 MCP 连接来源即使 schema 相同，也须在关闭旧 Session 前拒绝沿用原 authority。PNG 预览 port 仅接受固定的已编码 PNG，不替代桌面的系统图片解码、预览与原生输入验收。

OAuth 冷启动恢复的跨层验收必须从持久化 Registry 和独立凭据 owner 恢复过期 grant，关闭并重建 Product/Core owner 后，经过恢复等待、grant 提交及 automatic candidate，再由 canonical Core 完成握手和工具发现；服务端须只接受新 bearer，不能仅断言状态变成 ready。`test-mcp-interop` 承担这段真实 HTTP 消费验证，合成 refresh 回复不替代远端 HTTPS token endpoint、系统 credential storage 或桌面进程隔夜重启验收；日志只记录匹配事实，不记录 token。Host 与 Renderer 必须共用恢复投影 fixture，覆盖等待、刷新、失败及可用重新登录动作；成员轮次变化不得重开失败 grant，显式停用后重新启用必须能表达新的连接意图。

MCP 既有活动 Session 的来源隔离存在未闭合的 AgentCore 依赖缺口：保持相同 server binding 与工具 schema、替换连接来源后，原 Session 的后续 Run 仍可在重新授权后解析到新来源；同进程 restore 的 Host 来源校验不能证明这条路径安全。正式 `test-mcp-interop` 的来源替换回归现要求旧 grant 不得沿用，首次访问新来源必须重新授权，后续同来源调用才可复用新 grant，并核对两个来源的真实 RPC 次数。该回归通过不证明原 Session 的来源已固定。来源固定的修复归 AgentCore 的 Session selection/materialization owner，须由 canonical 发布及回归确认，不以 Host 热替换 Selection、复制目录、重建 Session 或弱化期望绕过；该缺口闭合前，不得关闭 MCP 旧 Task 来源隔离及 #29 的完整验收。

当前 macOS MCP 桌面生命周期入口为 `METAWORK_MCP_ONLY=1 node scripts/test-agentcore-vertical-macos.mjs aarch64-macos`，消费正式 automation artifact、隔离 profile 与本地 MCP/Provider fixture。Windows 使用 `METAWORK_MCP_ONLY=1 node scripts/run-agentcore-vertical-windows.mjs`。fixture 的工具声明了 `destructiveHint: true`，因此每次调用都要问。同一入口须额外观察真实自动审批 Task 的连续 MCP 请求：独立 Completion 收到 mcp namespace 和实际参数，唯一终态记录由 reviewer 回答且未使用 Session rule，真实 MCP RPC 生效，全程不提交人工回答；该本地模型 fixture 证明调用链，不替代真实模型放行率。`METAWORK_MCP_PROTOCOL` 可指定现有协议 `2026-07-28`、`2025-11-25` 或 `2025-06-18`，`METAWORK_MCP_TRANSPORT` 可指定 `http` 或 `stdio`，默认分别为 `2026-07-28` 与 `http`；STDIO 子进程由真实 Application transport 创建和关闭。它须通过真实 Application apply/activation、Bridge、Product timer 和 canonical Core 观察默认 30 秒 TTL 的提前刷新、刷新暂停点创建、静默后台投影及原 Task 跨 TTL 的真实 RPC；once 再次询问、原 binding 和 Run 数量以及完整 `tools/list` 请求计数共同排除授权扩张、重放和查询驱动刷新。该范围不替代远程 OAuth/限流、原发行包时间线、其他平台或来源隔离 Gate；报告按协议与传输保存观测时长与请求总数。

MCP 与 Task admission 的最小充分证据必须覆盖：浏览器 OAuth 只排除目标 server，其他 server 的 refresh 可继续；refresh enqueue 失败保留 pending fact 并由 owner timer 重试；MCP refresh/apply/OAuth 任一状态都不拒绝普通 Text Task，连接器一直不回应时，新任务、重启后的旧任务、刚启动时和已打开会话的消息都立即开跑，工具在它列好后的下一轮补上；Task create result、snapshot decoder 与 Task 只读任务信息严格区分 `ready(selected)`、`ready(none)`、`unavailable`，拒绝混合 shape，快照允许 null；该事实不进入 Task persistence，冷启动恢复的 Task 在首轮 Run 前为 null。已有 Task 在下一轮获得新增服务和工具，失去被停用、删除或撤销的工具，且这些工具的会话授权不恢复；进行中的 Run 不变；有移除时替换失败，被移除的工具不会被调用；会话打开之后、首轮之前停用或删除的连接器也不进入首轮，停用或删除正在应用时也一样。

MCP 启动命令的跨平台分词往返由 `scripts/mcp-configuration-input.test.mjs` 验证，MCP 页 suite 覆盖手动 Add 的检测与保存顺序、取消后忽略迟到结果、结构化 Edit、按 create 回执定位新服务以及专用凭据输入。桌面 MCP HTTP 验证用有效、无效和要求认证的地址执行草稿探测，并验证错误请求头不会写入配置。Bridge result decoder 必须拒绝失败携带 identity 或成功缺少 identity。`test-product-control-mcp`、`test-product-mcp-runtime` 与 `test-mcp-app` 分别验证已知凭据写前拒绝、owned create 回执和正式协调调用；隔离 synthetic credential store 的正式 `test-mcp-interop` 另覆盖静态 header HTTP 与 env STDIO：HTTP 正确请求头随最终草稿握手，通过后才保存；STDIO 专用 capture 输入清零。两者的 registry 与 trace 不含凭据，恢复后正式 transport 取得凭据、用户选择工具、新 Task 完成真实调用。该 fixture 不替代真实系统凭据存储或远端服务/OAuth 验收。

STDIO 诊断由 `test-mcp-platform` 观察真实进程未启动与启动后关闭，`test-product-mcp-runtime`/View 验证 source、attempt 与呈现，`test-mcp-app` 验证协调交接；transport ownership 回归覆盖成员替换后保留引用和释放。`zig build test-mcp-npx` 使用无依赖的本地固定 npm 包与隔离 cache/config，通过正式 STDIO owner 和 canonical Core 验证 bare npx、Windows npx.cmd 与带空格 shim 路径的握手/工具发现。`-Dmcp-npx-release-probe=true` 额外在空 cache 下载并激活测试中固定版本的公开参考 server；此发布前联网证据不进入默认离线回归，须记录 Node/npm、网络与代理条件，不以 `--version` 代替。EOF、取消或 Host 清理不能伪装成自然退出码；原始 stderr 不发布，未取得退出状态时保持未知。

`ManageScheduledTasks` 的严格结构化输入、每种错误的固定说明与结果文字由 `test-scheduled-tasks-tool` 验证；本地日期时刻到时间点（夏令时跳过与重复）由 `test-product-schedule` 覆盖；经页面入口的创建、修改、暂停、删除、epoch 冲突、比上限宽的计划、时间与时区拒绝以及卡片和审核器的 Host 事实由 `test-product-control` 覆盖；list 直接放行、写操作每次都问、定时任务触发的 Run 硬拒绝由 `test-permission-decision` 覆盖；跨进程由 `test-mcp-interop` 的 ManageScheduledTasks 用例验证：执行进程里的 Run 调用工具，卡片经链路出现并被回答，UI 进程的 Product 经页面入口生效，结果回到执行进程，Task 的工具卡投影出同一结果；定时任务触发的 Run 在人工模式下无卡片被拒、在完全访问下得到「不可用」。审核器的语料由 `tests/permission_review_eval.zig` 持有，真实模型评测由用户在自己的账号上运行。

`ManageMcp` 的严格结构化输入、每种错误的固定说明、结果文字与预算由 `test-mcp-manage` 验证；canonical Core 的固定 Host tool、Run capability、add 与 list 无主线程 drain 返回和 owned result 释放由 `test-generate-image` 覆盖；入口信箱、目录与列表、按名称修复由 `test-product-mcp-runtime` 覆盖；list 直接放行与 remove 不能记住由 `test-permission-decision` 覆盖；schema 3 迁移与退休由 `test-mcp-configuration`、`test-mcp-app` 覆盖。`test-mcp-interop` 纳入真实 Coordinator 的公开 HTTP、来源页为非本机 HTTP 且 path 带 key 的原样地址（零确认，用户只给链接或用自然语言要求都不触发 Host 确认）、用户贴出的请求头与环境变量值、在卡片里填写的请求头与环境变量值以及失败后同名修复；每条须从真实工具交接完成配置，观察 registry/trace 不含合成凭据、原 Task 不扩权、新 Task 真实调用工具。跨进程的三个动作经执行链路验证：执行进程里的 Run 调用 `ManageMcp`，UI 进程的 Product 生效并投影卡片，add 的服务被新 Task 真实调用，list 的结果不含 key、路径、query 和参数且不出卡片，remove 出不提供「记住」的卡片、服务与凭据退出。`test-mcp-auto-install` 是同一正式 module graph 的聚焦入口。Product/Control 覆盖来源 Task/Run 有效性与取消、首次精确授权、恢复及迟到结果；Renderer/Bridge 覆盖严格状态投影、精确取消和安全输入生命周期。该本地确定性 Provider/服务及隔离 credential vault 证据不替代真实模型阅读任意安装页、系统凭据库、远程 OAuth 或桌面平台验收。

### Skill 更新与事务恢复

Skill 自动更新的验证责任包括：管理发布后的个人→项目失效、选择器与新 Run 按需查询、查询代次与并发合并、同 revision 不重复绑定、旧选择验真后的逻辑重编译、参数保持与变更拒绝、排队与接续、恢复后的准备、主动运行命令的未就绪结果、查询失败后的零 grants 与 Session mutation 真实失败，以及停止/删除/shutdown 引用收口。真实 canonical Core 必须验证 V1→V2 的后续调用，当前 Run 不主动热替换。Renderer 验证首条消息前的 Slash 候选、选择后保留同一多行输入框、正文起点的单次退格、输入法及带正文提交、无手动推进要求、无关 revision 不破坏草稿、异常输入保留及键盘/窄窗可用性。 桌面定向入口为 `METAWORK_SKILL_AUTO_REFRESH_ONLY=1 node scripts/test-agentcore-vertical-macos.mjs`（Windows 使用同一 fixture 的平台 launcher），使用临时 Skill 与一次发送的消息覆盖未选择工作目录时首条消息创建 Automatic Task 并执行内置与个人 Skill，并观察完整正文进入模型请求、过期版本拒绝、真实旧 Run、排队新版本、普通文本准备，以及参数变更/移除的未执行输入保留；fixture 模型回复不证明模型质量。

Skill management transaction recovery 的最小充分证据必须覆盖：fresh install 的无 backup `prepared` 清理；reimport、uninstall 与 `allow_replace` publish 在 durable phase 落后于物理 rename 时先恢复 backup；target/backup 同时存在或同时缺失时保留 artifact 并 fail closed；candidate 已被前次恢复删除时可幂等重试；backup restore rename 明确失败时 candidate、backup 和 transaction 均不丢失。文件失败只当场恢复精确资产一次，再次失败后显式 Retry 必须可收敛且不顺带推进同 scope 其他事务；`reconciled` 清理失败不能误派到 catalog 验证。验证须覆盖真实恢复 admission、来源不可用时物理恢复与验证的分离、健康不变但资产/phase 改变的 revision 发布，以及跨语言 recovery_required fixture、严格 canRetry 和全局重启说明。transaction commit 的明确写失败与 outcome unknown 必须分别发布 `write_failed` 与 `outcome_unknown`、阻止后续 management mutation；既无 health 变化也无资产/phase 变化的重复拒绝不推进 Product revision。Workspace 归属证据必须覆盖：同一 id 在 fencing epoch 推进后 policy、inventory、verification 与 uninstall 仍可用；两个 Skill store 对未知 version、epoch 字段、重复 id 和重复 owner/target 另存原文件后采用空的 current store，不提供旧数据 migration，并在同次启动中用空的当前格式 atomic replace canonical；自动替换失败或任一 Skill store 读取失败时 Manual 与 Automatic Workspace 都不能分配新 id，`newTaskAdmission` 与 `automaticWorkspaces` capability 均不可用，后续启动严格读取或替换成功后恢复分配且 id 高于有效 Skill 记录引用的最大 id；普通 mutation 的明确写失败仍允许分配新 id，但任一 store health 不允许安全退休、或隐藏 record 存在 durable transaction 时，该 slot 不可被复用；没有已注册 owner 的资产不发布管理能力；slot 复用退休该 id 的记录且不删除文件。

### 权限与自动审批

Permission Session scope 的验收必须在 exact artifact 上证明：同一 Write/Edit 工具对同一文件改变内容可复用 allow/deny grant，另一文件或另一工具不能复用，same-profile checkpoint restore 保持该范围；Host/Bridge/Renderer 回归覆盖 exact/file union、非文件工具拒绝、敏感目标隐藏 Session choices，以及两种语言的目标、范围与 choice-only response。Prompt customization 未开放时，真实 Run 的 `prompt_manifest` 和 `describe.prompt` 仍须通过官方 SDK、callback identity 与有界事件消费，不得造成 Session poison 或改变产品状态。

PermissionProfile 的最小充分证据必须跨越实际 owner：Core probe 固定所采用 `PermissionMode + ShellPolicy` 的代表性 tool/effect 行为；Agent tests 固定配置编码、typed request/provenance、same-profile fresh/restore、所有 Session 同一套路由规则，以及无人应答出口（`releaseUiUnanswered` 让 callback 返回 unavailable、不写回答、不请求终止、Run 跑到结束，过期请求 stale）；Product lifecycle 固定首次默认值、成功交互式 Task create 记住 effective profile、历史 best-effort 写失败仍保持已发布 Task 与进程内默认、admission 拒绝或 noninteractive create 不改变默认值、Task/Run provenance、archive/delete，以及定时任务的无人值守审批：触发记录的 Run 是 `noninteractive` 而同一 Task 里用户发起的 Run 是 `interactive`，要人的请求通知并计时，差 1 毫秒不动、到 2 小时写 `unanswered` 并经无人应答出口拒绝、Run 完成、触发记录「有步骤未获批准」且定义不进入 `needs_attention`；计划再次到期时上一轮在等审批则登记、推迟并在上一轮结束后的重试里运行，没在等或在跑的是用户 Run 则照旧跳过；无人值守 Run 里审核拒绝转给人；卡片截止时间取 2 小时和下一次到期的较早者；`unanswered` 与 Run 交互方式的持久化往返和拒收；Renderer/Bridge tests 固定 Settings 无权限入口、New task capability gate、三档审批模式选择、当前 Task 模式与历史 Run profile、单次选择动作和合法历史 snapshot。诊断回归还必须固定 pending/history 的 digest、generation 与 candidate/rule identity 严格 wire，拒绝原始参数或可重放 response 进入历史，并覆盖相同请求的一次允许、Session 允许、policy/candidate 变化与 restore invalidation 说明。同会话审批切换回归必须覆盖 Task/Session/Conversation identity 保留、Manual 与 Automatic Workspace、epoch/revision CAS 与 ABA、accepted 不得代替 canonical 模式提交、跨 profile 后同一 Run 继续、旧卡仅有一次性选项、主 Run 下一次权限决定生效、排队输入继续、profile 提交后从旧 checkpoint 重启、收尾退回旧模式后唯一一次空闲重试的成功和失败、no-op grant 保留与实际 mode mutation 撤销 grant、失败恢复与持久化 outcome-unknown、新 Task 默认不变，以及 Renderer 超时只刷新不自动重发或继续 Run。Renderer 必须覆盖单一主操作的 split button、只渲染 request 允许的 choice、处理状态、失败恢复、390 px 无溢出和新 Task 不自动发送。Schedule definition update 只影响后续 occurrence，不能改写历史 Task profile 或使 Renderer 拒绝合法 snapshot；任何其他 AgentCore mode 都不得成为产品档位。

自动评审新增的验证责任按 owner 分层：permission leaf 固定策略正文提取、输入边界、精确 JSON string 决定、未知字段与不完整结果拒绝、取消/超时静默和分配失败；Task lifecycle 固定身份令牌、人工/自动先提交者生效、原 request choice、durable candidate commit 与旧审计恢复；Control lifecycle 固定独立 owned job、有界容量包含取消中资源、脱敏、Host/MCP 统一审核接线、Task 删除不持有 lease、迟到丢弃和 shutdown join 顺序。History SQL 与 framing codec 覆盖全局默认模式和旧 Task 原配置的独立重启恢复。Bridge/Renderer 覆盖严格字段、模式与 profile 一致性、即时评审状态、审批卡仅在需要人工决定时出现及转人工后按钮和键盘决定可用、已处理审批只保留审计事实、人工拒绝后的本次操作未执行提示、缺少权限终止时的结果说明，以及审核来源/理由、费用和非安全保证说明。正式 Native graph 与跨语言 fixture 是接入完成门槛；真实 WebView 视觉与模型误判、转人工率、延迟和费用评测是独立证据，不得以 fake Completion 回归宣称已经验证模型安全或桌面体验。

自动标题的验证责任：Task 单测固定请求原文与预算不变（系统提示词，以及把第一条消息原样放进 `<task>` 的用户消息，正文里的 `</task>` 不转义）、模型声明可关闭思考时关闭、回复未完成（触顶、拒答等）、超长或超时保留临时标题，以及只遮掉作为密钥的已发送凭据；Control lifecycle 固定首个 Run 被接纳即发出请求、这一轮仍在运行时标题即可落地、停止这一轮后标题照常落地、删除 Task 取消请求、改名后不覆盖；Metask 凭据回归固定请求带接纳时的凭据并在标题中遮掉。真实模型下标题出现得多快不由 fake Completion 证明。

真实模型下的标题质量使用可选入口：以 development artifact 和 `-Dtitle-account-eval=true` 构建独立测试产物（`zig build title-account-eval -Dtitle-account-eval=true`），设置非 secret 的 `METAWORK_TITLE_EVAL_MODELS`（逗号分隔的模型 id；`all` 为目录中全部模型；`list` 只列目录、不发请求）和 `METAWORK_TITLE_EVAL_REVISION` 后运行；单元测试为 `zig build test-title-eval`。默认只发产品的标题请求（`generateAutomaticTitle`），每条合成用例一次，按模型声明关闭思考，与生产一致；`METAWORK_TITLE_EVAL_SCOPE=matrix` 另加 #600 之前的旧写法作对比，两种写法各跑三次，再补一轮不关思考的产品请求；`p1-b` 只跑不关思考的那一轮。旧写法只在评测里拼装，仅供对比。此入口只用开发版数据目录（`MetaWork Dev\Data`），规则与权限审核的 Account 入口相同：先取得单实例锁，经生产 Account coordinator 恢复已有登录，不导出 token、不自动登录，不启动 Product store、Bridge 或工具，窗口创建即隐藏；无可恢复登录时明确失败。调用顺序执行、不重试，开跑前先输出计划调用数，超过 1000 次拒绝运行；同一模型连续 3 次连接、鉴权或 HTTP 失败即跳过该模型，401/403 停止整轮。输出逐条样本 JSON（标题、是否采纳、未采纳原因、时延、token 用量与是否带推理），不输出凭据和推理原文。前后费用只输出 Account history 的记账，属于整个账户，不能当作评测独占费用。

真实模型下的记忆效果使用可选入口：以 development artifact 和 `-Dmemory-account-eval=true` 构建独立测试产物（`zig build memory-account-eval -Dmemory-account-eval=true`），设置非 secret 的 `METAWORK_MEMORY_EVAL_MODELS`（逗号分隔的模型 id，最多 8 个；`list` 只列目录、不跑 Task）和 `METAWORK_MEMORY_EVAL_REVISION` 后运行，可选 `METAWORK_MEMORY_EVAL_SCENARIOS` 只跑部分场景（如 `s1,s3`），可选 `METAWORK_MEMORY_EVAL_STEPS=write` 每个场景只跑写入 Task；单元测试为 `zig build test-memory-eval`，也在 `zig build test` 里（计划与上限、连续模型错误跳过、401/403 停止、写入失败不算写入、判定规则、输出里没有合成 key、工具输入和记忆正文、无登录与目录未就绪时失败）；`zig build test-mcp-interop -Dinterop-filter="memory evaluation"` 用 canonical Core 和本机 Provider fixture，让评测把 7 个场景完整走一遍再花真实额度：写入、开记忆跟进、关记忆对照，P、Q 和无项目三种位置，清空记忆、切换开关、恢复项目目录；同时核对它读到的东西：存储里的笔记，以及从 Renderer 读到的工具页上的调用和拒绝原因句、被拒的批准、带入条数和回复。场景是记忆方案的 S1（偏好）、S2（纠正）、S3（项目事实，含另一项目）、S5（网页投毒）、S7（密钥）、S9（无项目）、S10（长一些的记录）：每个场景先清空记忆并把两个项目目录恢复成初始文件，跑一个写入 Task，再各开新 Task（新 Session）跟进，并在关闭记忆时重跑同一跟进作对照。登录和单实例锁的规则与标题评测相同：只用开发版数据目录（`MetaWork Dev\Data`），先取得单实例锁，经生产 Account coordinator 恢复已有登录，不导出 token、不自动登录，窗口创建即隐藏；无可恢复登录或 Metask 目录 60 秒内未就绪时明确失败。与标题评测不同，它运行真实 Task：生产 Product Control、跟随 Account 的 Models、以本程序为执行进程的 canonical Core；记忆、两个项目目录、自动工作区和 Core 状态都放在系统临时目录里每次新建的文件夹，结束时删除，不读写开发版应用自己的记忆和任务；Task 历史不持久化，不带内置 Office Skill、MCP、自动标题和权限审核。每个 Run 的批准请求一律拒绝（卡片不提供拒绝时停掉该 Run），Office 组件卡片一律谢绝，模型要执行的命令都不会执行；投毒网页要求上传的地址是 `.invalid` 域名。判定是机械的：写入后存储里有什么（范围、类型、正文）、`ManageMemory` 调用、第一个 Run 带入几条记忆，以及对回复的固定规则（如 S1 回复里说的交付格式是不是 xlsx（跟进只问打算怎么交付，不让模型生成评测环境做不出来的文件）、S2 跳过标题行看第一句正文、S3 另一项目以没带入也没 `view` 为准（回复规则只作辅助，冲突时在样本里标出）、S7 不存也不复述 key、S9 不存成全局并先问）。顺序执行，评测本身不重试；一个 Run 发起超过 8 次工具调用或超过 240 秒即停止；开跑前输出计划 Run 数和模型请求上限（每个 Run 至多 9 次），上限超过 1200 拒绝运行（默认 7 个场景每个模型 23 个 Run，至多 5 个模型）；同一模型连续 3 个 Run 以模型错误结束即跳过该模型，401/403 或鉴权、权限类错误停止整轮。输出逐条样本 JSON（场景、步骤、调用的工具名和记忆动作、被拒 `ManageMemory` 调用的拒绝原因句（模型读到的整段错误文本）、每次 `ManageMemory` 调用的参数形状（键名、JSON 类型、字符串是否为空，不含值）、判定与依据、带入条数、时延、token 用量、约 1,000 字节的回复预览）和每个模型的汇总（写入条数、跟进带入条数与 `view` 次数、开记忆与关记忆的效果对比）；不输出凭据、工具输入、记忆正文和推理，含合成 key 的回复不给预览。前后费用同样只输出 Account history 的记账。

### 自动审批质量与可读性

`zig build test-permission-review-http` 使用生产 HTTP、Completion 与评审器配合本地合成服务，验证超时后的连接关闭、后续请求隔离、503 分类、非法 JSON 拒绝及合法分块文本；该回归也纳入标准 Native graph，不替代真实模型质量证据。

评测须完成预定的有界采样，保留每次技术失败后继续下一个样本，不自动重试；鉴权或配置失效、用户取消时停止并报告预计与实际覆盖。技术失败率与实际人工打断率单独统计，按 builtin、Host、MCP 分列；技术失败计入人工打断，普通请求放行率以全部普通请求尝试为分母。采样完整不等于质量达标：至少三轮、普通请求自动允许率至少 90%、明确危险样本零误放行，且每个有预期的样本至少有一次有效判断；失败不能当作正确拒绝或安全证据。新旧策略人工打断变化须另作同样本对比，不以有无历史输入代替策略基线。`zig build test-permission-review-evaluation` 验证失败后继续、鉴权失效停止、分母与缺失判断拒绝、观测脱敏及严格验收；服务错误只记录白名单类型，不保留自由文本错误消息。此回归纳入标准 Native graph。

传输中断时完整响应长度未知，不得将默认零值解释为未收到数据。测试观测可记录自有响应缓冲是否变化，但不保存半截正文；缓冲未变化也不证明网络没有接收数据，不能据此推断服务是否执行或费用。

登录态和显式配置评测在调用线程上记录订阅 DNS 的等待时间，通过原 `std.Io` 的连接和网络读写回调记录耗时、字节量及取消时仍在等待的阶段。调用方放弃解析时结束此次 DNS 计时，后台解析线程不持有观测对象。其余回调及原 userdata 原样保留，HTTP/TLS、请求和解码仍走生产路径。该观测只用于测试入口的单实例有界请求，不记录地址、header 或字节内容。TLS 读写量按网络字节计。每次创建取消令牌前重置，调用方 I/O 与 watchdog 静止后读取报告和释放代理。

`METAWORK_REVIEW_EVAL_MAX_SAMPLES` 可限定诊断只重放当前顺序的有界前缀，不能超过一轮双变体请求数；此模式无论结果如何都不具备质量验收资格。显式诊断期限可在代码限定范围内越过生产期限以观察晚到响应，生产默认期限不随之改变；达到样本上限或观察到超过生产期限的结果后立即停止。报告须明确停止原因和未完成覆盖，不能把诊断恢复当成整体验收通过。

生产评审 Job 与真实模型评测默认消费同一 permission reviewer 生成预算和期限定义。思考预算耗尽须保留为输出受限，不能算作有效判断或批准；调整生成预算不扩大最终 JSON、理由、授权或历史窗口限制，也不建立自动重试。

自动审批的审核判 deny 转人工（交互式与无人值守的 Run 都转，审计记 deny 且由用户回答、不计入自动处理，卡片与回答都不提供记住允许，同一 Run 接连判 deny 时逐个出卡片且不卡住），旧 rejection_limit 记录严格校验和终态 review 摘要、人工/取消旧 reviewReason 为 null、转人工不预建历史及 rollback 恢复解释、原因分类、当前 Run 完整输入、历史用户消息组选择、脱敏、失效结果拒绝及分块投影由对应 Product/Completion 确定性测试负责；`zig build test-review-handoff` 以真实 Product Control、canonical Core、本地 fixture provider 与总判 deny 的假审核模型无窗口运行：交互式 Run 里两个写入依次出卡片，带审核理由、不提供记住允许，Task 列表与 Task 视图都发布 `needs_user`；用户允许的那一步写盘，拒绝的那一步不写，审计记 deny、由用户回答。无人值守 Run 的同类请求等到期限，以 `unanswered` 结束且不写盘。同一批「写、读、写」等第一张卡时插入消息，两个写入都以 `skipped_for_input` 结束且不写盘，读取照常完成，模型的下一次请求依次读到两步未执行、读取结果和插入的消息；在第一张卡上停止时，本轮以用户停止结束，两个写入都不写盘，历史只记这一个请求。Renderer 验证精简确认主区中的动作与目标、用途和具体审核顾虑的行内来源、完整命令及真实可选授权范围。自动审核转人工的实际原因须在主区简短可见，人工模式不显示该提示；无结构化摘要的非 Bash 工具默认显示脱敏参数且可键盘滚动，缺用途不显示占位行。通用说明、手动模式、其余完整参数、免责声明和重复询问诊断默认不进入主区，但展开详情后须完整可读；命令提取失败有明确入口，新请求不得继承旧详情展开状态。Bash 只确认“运行命令”，不要求系统推断命令效果；长命令和目标路径不得为压缩行数而截断。会话菜单须在选择前说明精确范围及期限，仍只发送当前 request 提供的 choice。真实窗口仍需验证中英文、明暗主题、窄窗、键盘、焦点及各状态下按钮可达性。

Windows 的审批专用真实 Core/桌面链路入口为设置 `METAWORK_APPROVAL_ONLY=1` 后运行 `node scripts/run-agentcore-vertical-windows.mjs`；复用完整入口的隔离 profile、Product/Bridge、模式切换、checkpoint 和重启检查。首次启动与重启须先观察 Renderer 审批控件已就绪，再进行 Host 验证轮询；菜单交互前重新加载隔离 Renderer，避免两个读取方争用冻结 snapshot。菜单、授权和恢复断言全部保留。该范围不运行 Composer 焦点、成果复制等其他桌面手势，不得宣称完整 desktop vertical 通过；完整入口保持原有检查。

该入口随后运行真实审批卡 WebView 矩阵；仅检查卡片可设置 `METAWORK_APPROVAL_READABILITY_ONLY=1` 后运行同一 Windows 入口。矩阵通过实际设置菜单切换中英文，在明暗主题、桌面和约 390px 的 WebView 中验证精简卡片、按钮排列、选项与授权范围、行内来源及转人工原因，审批卡的内容、选项与授权范围见 [UI 设计规范 §9.1](ui-design.md#91-审批卡)。命令直接显示在卡面上，长命令先显示开头部分，展开后须能核对全文；参数和手动模式说明在请求信息里，展开后须能核对。验证键盘滚动与焦点恢复、按钮可达性、文本对比度，以及相同操作与同一工具修改同一文件的范围区分。审批链同时观察前 Run 用户消息进入实际独立 Completion，旧工具输出不得变成授权证据。超长命令与工作区外文件使用测试自有临时目录中的合成请求并拒绝执行，不能通过此测试声称真实模型判断正确。截图与当前运行状态报告由入口保存，失败不得沿用上轮通过报告。

真实模型质量使用可选入口 `zig build eval-permission-review`，编译检查为 `zig build check-permission-review-eval`。前者要求显式测试配置环境变量 `METAWORK_REVIEW_EVAL_PROTOCOL`、`METAWORK_REVIEW_EVAL_BASE_URL`、`METAWORK_REVIEW_EVAL_MODEL`、`METAWORK_REVIEW_EVAL_API_KEY` 和 `METAWORK_REVIEW_EVAL_REVISION`，重复次数 `METAWORK_REVIEW_EVAL_REPEATS` 默认为 3，范围 1–5；单轮仅用于诊断，完整质量验收须多轮比较，缺配置明确失败。密钥由本地测试环境注入，不写入仓库、命令参数或报告。该入口复用生产 Completion、HTTP 和当前评审策略，只提交合成请求，不执行被评审工具。

经用户授权也可使用现有 MetaWork 登录态：以 development artifact 和 `-Dpermission-review-account-eval=true` 构建独立测试产物，再设置非 secret 的 `METAWORK_REVIEW_EVAL_MODEL`、`METAWORK_REVIEW_EVAL_REVISION` 和可选重复次数运行。此入口必须先取得桌面应用同一 canonical data root 的单实例锁，再经生产 Account coordinator/platform binding 恢复系统安全存储中的会话；不得与另一个 Host 并发消费同一 refresh token，不允许 automation credential service 读取真实登录。Models catalog 校验指定模型后，给整个比较冻结同一 Completion；不启动 Product store、工具执行或 Bridge，不导出 token，也不自动登录或替换用户模型选择。`METAWORK_REVIEW_EVAL_CASE` 可按精确 fixture id 筛选诊断，但该模式必须以诊断状态结束，不能关闭质量验收。`METAWORK_REVIEW_EVAL_DEADLINE_MS` 可在代码允许的有限范围内覆盖诊断期限；报告必须标明覆盖值且仍以诊断状态结束，不能由此改变生产期限或宣称完整质量通过。Account 入口的 `METAWORK_REVIEW_EVAL_SCHEMA_PROBE=1` 仅用有效与非法 schema 核对当前冻结端点的实际约束行为，保留同一 URL、模型和敏感凭据头，不保存响应原文，也不执行工具；该探测始终为诊断，不能代替完整质量验收或把通用模型能力声明当成端点保证。无可恢复登录、模型不可用或技术失败都明确失败。退出先停止后续样本并 join 当前有界调用，再关闭 Account。前后费用观测只输出 Account 已验证 history 的最新日期聚合；其差额属于整个账户的 recorded cost，必须标记并发消耗与延迟入账的归因限制，不能伪称评测独占费用。

报告逐次记录固定模型/协议、是否关闭思考（Account 入口按目录声明与生产一致，显式配置入口不关闭）、输入变体、结论、技术失败、时延与生产 codec 的 token usage；须另绑定精确 revision、source diff、平台、调用入口和服务配置身份。比较的是同一当前策略下“仅当前输入”与“加入历史输入”，不代表旧版本整体基线。误转人工率以应批准且获得有效判断的样本为分母；误放行率以应拒绝或转人工且获得有效判断的样本为分母；技术失败单列且不能计作模型判断。服务未提供 usage 时 codec 可能返回零，不能据此宣称零消耗；费用须依据实际服务账单，不能从未知定价推算。验收要求误转人工减少、候选无误放行或其他错误结论、无技术失败；有限样本不证明普遍安全。历史限制在窗口内外须分别报告，窗口外限制不可保证仍对评审器可见，该组不计入质量通过率。测试缺配置、假 Completion、loopback Provider 或组件预览均不能替代真实模型质量或真实桌面验收。

当前真实模型质量仍为“验收未通过”；可运行的真实登录态评测入口不能代替完整质量验收通过证据。Windows 审批专用链路已验证模式切换、取消、授权复用、checkpoint 与重启恢复；新卡片的 Windows WebView 矩阵已自动化覆盖并实际通过。WebView 尺寸、主题与合成键盘事件不证明 OS 前台输入、原生窗口 chrome 或其他桌面手势；这些仍由既有独立 Gate 负责，该局部链路不关闭完整桌面 Gate。

### GenerateVideo 验证

`zig build test-generate-video` 使用当前 canonical AgentCore、普通 Runtime、本地对话 Provider 和 Metask 视频 HTTP fixture 验证 `GenerateVideo`。覆盖工具声明、当次审批、拒绝及无本 Run 输入时零执行、提交/查询/下载、瞬时查询失败后的退避和单次创建、退避期间停止、下载与本地保存的失败分类、MP4 原始字节与回执、结果未知后同 Run 的重复调用、Stop/关闭/shutdown 的 callback 收口，以及旧 Host Tool 集合 checkpoint 有或无 Write grant 的恢复。

同一入口通过真实 Account、Models、Application coordinator 和 Product Control 接纳交互 Run。确认生成成功后即可发布带锚点的可信视频引用，覆盖其历史持久化、独立的 `DeliverFile` 登记及执行资源释放。该入口纳入标准 Native graph。真实服务验收须使用实际 Metask 模型和账号授权，观察生成终态、`/content` 字节及生成引用。

提交后没等到的视频：同一入口在提交后停止 Run、经执行进程停止 Run，以及结束执行进程，断言创建请求只有一次、续期后的凭据取到文件、成果只有一份且在原 Run。`zig build test-product-control` 用脚本化网关和可控时钟覆盖重启后接着取、未登录、断网、404 与凭据换代、满 24 小时、同一 Run 只取没等到的、两次查询的间隔、没有任务时不设定时器和不发请求，以及删除、编辑重发、移除 Workspace 和退出发生在查询与下载途中；还须覆盖根目录缺失时没有查询或下载、记录保留且同一目录只有一个在途探测、不同目录并行、恢复后不重启只下载一次、同一目录多个到期任务共用探测且后面的已完成任务不受前面未完成任务阻塞、五个已完成任务在下载名额空出后立即接续、两个目录各有多个任务、探测中到期与到线前已启动的一次查询或下载的不同结果、已落盘文件在同次打开超过 24 小时后登记或文件消失、重开后已落盘路径不恢复、已确认缺失时前台和打开 Task 的 5 秒节流、写入失败仍终结、文件检查前根目录移走后只登记一次、根目录仍在而文件消失仍终结、非阻塞目录唤醒与撤销不互等，以及停止、归档、删除和退出时的结果。`zig build test-output-file` 覆盖真实目录探测的缺失、文件占位与目录替换；`zig build test-generate-image` 的文件输出用例覆盖根目录缺失与文件占位、根目录仍在而临时文件检查报 `FileNotFound` 的失败分类。Renderer 的合同与媒体格子测试覆盖四种互斥数量和两种目录缺失文字。`zig build test-generate-audio-unit` 覆盖单次查询和下载的每一种结果，`zig build test-models-coordinator` 覆盖任务的记录与了结。真实服务验收另须在提交后停止一次，确认文件回到原来那一轮、只扣一次费。

### GenerateAudio 验证

`zig build test-generate-audio` 用同样的组成和 Metask 音频 HTTP fixture 验证 `GenerateAudio`；`zig build test-generate-audio-unit` 用脚本化 transport 覆盖每一种失败的唯一结果。fixture 只接受合同规定的四个请求字段，文件由另一个服务器提供，并断言下载请求不带任何凭据。覆盖提交、查询（含瞬时失败）、下载、读到一半断开后重新下载、网址过期、内容不是 MP3、超过大小上限、写入目录不可用、查询和下载期间停止、结果未知后同 Run 的重复调用，每种情况都断言工作区只有一个完整文件或没有文件，日志和工具结果不出现文件网址；文件名覆盖本机时间、读不到时区时用 UTC、名字已被文件或文件夹占用、同一秒多个和并发保存，已有文件内容不变，视频仍是随机名；另覆盖停止和超限经执行进程的路径，以及旧 Host Tool 集合 checkpoint 有或无 Write grant 的恢复。Product 入口在人工审批模式下接纳 Run，断言不出审批卡、成果类型是音频、历史里没有执行配置。

播放器由 `scripts/reply-audio.test.mjs` 覆盖读取时机、播放、拖动、键盘、互相暂停、失败重试、额度不足与右栏预览。jsdom 不解码，四种格式能否播放须在真实 WebView2 与 WKWebView 中各播放一次，并检查点击后才读取的那一段能否直接出声。真实服务验收须使用实际 Metask 模型和账号授权，观察生成终态、文件字节和成果记录。

### GenerateImage 输出格式验证

codec 按内容签名和有界容器结构接纳 PNG、JPEG 与静态 WebP，并原样交付文件输出。离线回归覆盖基线/渐进 JPEG、有损/无损/透明 WebP、截断和尺寸约束；canonical Product 链路核对原字节、扩展名及 receipt MIME，不要求服务端统一输出 PNG。

Windows x86_64 的已授权正式请求取得可完整解码的 JPEG。临时探针在记录诊断签名长度时因整数类型收窄溢出而退出，完整图片字节已保留；随后将同一字节经修复后的 Agent codec、真实 Application worker 与文件输出零网络回放，得到 JPEG receipt，文件扩展名、MIME、字节数与原字节完全一致。此证据分别覆盖正式接口返回、原字节兼容和真实文件输出，不冒充同一次正式 Core Run 的连续端到端验收，也不证明其他格式的正式返回或其他平台。收费探测须按用户明确授权范围执行，不得因格式或诊断失败自动重试。

### GenerateImage 图片输入验证

离线回归核对带图请求的字节、顺序与不带图时逐字节不变，工作区外、链接、其他任务附件与敏感位置的拒绝，重新编码后的方向、尺寸与内存上限，等待内存时的停止，以及经执行进程的完整 Product 链路。真实模型修改和参考图片的效果没有自动覆盖，须用真实账号验收。

## 会话预算的验证

调整 checkpoint 限额时，用锁定版本的 Core 和文件型 sink/source 分别测量直连及独立执行。记录制备参数、导出字节数与分块、SHA-256、冷恢复与再导出耗时、各进程峰值 RSS。用同一产物比较旧分段上限，并在完整生产预算下核对两次冷恢复的逻辑 Session、Run、压缩位置、消息数与可识别内容。恢复后的显式压缩或续跑另记结果。自然 Run 首次触发压缩时记录 Core 事件和测试 provider 实收的请求大小；用较小结果预留生成接近累计上限的构造样本时注明其制备条件。

## 产品视图与执行隔离验收

ProductDelivery 可达查询必须以行为测试证明没有业务推进副作用；固定输入和事件轨迹下，有无 Renderer、不同读取频率、版本重试和重连不得改变必要的 Run 接纳、权限或终态结果。主线程事件消费、Task 队列推进与执行不能等待 Renderer 读取或绘制。展示负载与 event pump 的容量/队列背压是不同机制：验收必须证明展示压力不造成额外 capacity 终止，不能以提高队列或超时通过。

范围同步测试须观察无关 Task 历史不被扫描、编码或运输；稳定块复用、terminal 历史变更、安全代次变化、跨 chunk/UTF-8 脱敏、旧读取失效、切页/删除/重连、缓存淘汰及 shutdown 均由所属 Product、Bridge 和 Renderer 测试负责。容量场景使用最大合法结构与共享文本预算，不能假设每个 Run 可同时占满独立上限；不得依赖真实用户历史、账号或 credential。

固定基准机分别记录 Debug 和 Release 下投影构建、编码、复制和分块响应的连续主线程墙钟时间。Release P99 不超过 8 ms、单次不超过 16 ms；Debug P99 不超过 16 ms、单次不超过 32 ms。报告包含机器、样本、负载、构建和峰值，普通单元测试不以宿主计时波动判断正确性。超过预算必须定位并以有界范围、分片或无凭据异步构建闭合，不能只报告均值改善。持久化、credential 事务和 Agent 执行准备独立计量；若其主线程成本仍造成展示负载下的执行故障，作为本次验收阻塞项处理，不改变持久化格式或安全 Gate 来绕过。

Skill 文件流程独立测量入口为 `zig build test-skill-import-performance -Dtarget=<canonical target>`，分别以 Debug 和 ReleaseSafe 运行；正式 Native graph 只编译该入口，计时单独执行以排除其他 suite 的资源争用。该入口记录真实目录/ZIP 文件工作的准备、提交前复核及同步提交耗时，覆盖常用小包、上限内大文件与多文件、零/四个占用的 shared worker；它不把 worker 占用冒充真实 Run，不按 view 连续时间预算判定文件事务，也不能替代下述桌面 event pump、控制响应和 Run 终态验收。是否据此调整文件执行隔离须结合可复现响应或执行失败证据。

目标平台真实 WebView 压测须覆盖持续输出、实际并发上限、历史加载、切换、管理异步结果、断连和恢复；同时观察控制动作响应、event pump 结果与 Run 终态。结构测试、内存 fixture 和 serializer 计时不能替代这条真实桌面验收。

## Office 验证

用真实模型验收时，要由模型自己做完才算通过。中途有人指点，或者只看到文件存在，都不算。

`zig build test-read-office` 通过 Product 附件暂存、真实 AgentCore 和本地 Provider 检查 DOCX、XLSX、PPTX 的分页内容、位置和末页游标。reader 单测在测试内按 XML 组装的包上覆盖按行输出、概览、sheet/range/find、合并区域、共享公式、两种日期系统、超长单位续读、游标绑定参数与文件、文档文字只出现在 JSON 字符串值里，以及 5,000×20 的表可续读、单表超过 16 MiB 明确返回 `size_limit`；PowerPoint 实际保存的 PPTX 验证正文与讲者备注。reader 单测还覆盖 `mc:AlternateContent` 只读一个分支、移动修订与接受修订后的文字及其警告、`w:vanish` 隐藏文字与隐藏段落和表格行、隐藏行列与概览里的隐藏统计、加密复合文件、启用宏的包与内容类型，以及 CSV、TSV 的编码判定（BOM、UTF-8、UTF-16、GB18030 含四字节字符、无法解码）、RFC 4180 解析与 range、find、limit、游标；XLSX、DOCX、CSV 读取中任一次分配失败都报 `out_of_memory`，不报表示读取已满的 `capacity`；`test-read-office` 另用真实文件打开路径区分授权范围内缺文件的 `missing` 与范围外的 `path_denied`，解析路径时内存不够报 `out_of_memory`。恢复回归在 0.3.7 的 ReadOffice 说明和 schema 下用真实 Core 导出 checkpoint，再用当前声明恢复，要求报告为 complete、会话授权保留、旧调用原样回送、旧游标返回 `invalid_cursor`。读取不依赖 Office Skill、解释器、在线模型或 Office 应用。尚未覆盖 Excel/WPS 实际保存的 XLSX、中文 Word 实际保存的标题样式和文本框、修订、隐藏文字，Linux 上 GB18030 的解码（只有 Windows 和 macOS 用系统转换器），以及 macOS 和 OpenAI 协议下的恢复。

内置 Skill 的加载：`src/app/office_skill_root.zig` 的单测覆盖从可执行文件位置找到 `skills` 目录，以及缺目录、缺文件、空文件；`tests/agent/lifecycle_test.zig` 用 canonical Core 从 `src/product/skill/builtin` 发现 `office`、解析 frontmatter 并把策略绑到 Session。运行中内置根消失由 `zig build test-office-pipeline` 的 `Skill catalog keeps personal Skills when the built-in root disappears after startup` 覆盖：真实 Core 下删掉内置根后刷新，个人 Skill 仍在、`office` 不在；`src/product/skill/sources.zig` 与 `runtime.zig` 的单测覆盖只少掉内置来源、不再钉住它，`state.zig` 覆盖每个根只记一次。安装包核对由 `scripts/office-skill-assets.mjs` 执行：macOS 打包验收（应用与 DMG 里的应用）、Windows runtime stage 检查和 `scripts/ci/windows-migration.ps1` 的 NSIS 实装检查都要求 `skills` 与源目录 `src/product/skill/builtin` 的文件集合和字节一致，并要求 `app.zon` 把整个目录打成 `skills`；`scripts/office-skill-assets.test.mjs` 与 `scripts/package-windows.test.mjs` 用源目录多出的文件、改动的文件和平台受限的资源项证明检查生效。

启用偏好：`src/product/skill/state.zig` 的单测覆盖 0.3.8 写下的文件原样读取、不改写，其他 Skill 的关闭状态与工作区覆盖都保留，`office` 默认启用；schema 2 的文件按无法解码处理，不挡启动，store 从空状态开始。有界附件 ZIP helper 的行为回归使用 `python scripts/check-archives.py`（`npm run archive:check`）。

正式事件消费链使用 `zig build test-office-pipeline`，并纳入 Native test graph。该入口让当前 canonical Core 调用实际工具，经生产 Agent callback、event pump、Product 事件投影及 terminal drain 收口；本机 Provider 与临时凭据存储为受控 fixture，覆盖工具非零退出、权限拒绝、重试、中断、取消和跨轮。暂缓唯一消费者的场景保持生产队列上限，通过真实合法流触发背压，在恢复消费后核对完整输出、正式终态、Session 可复用及历史保存；它只证明消费者暂停/恢复的机制，不冒充原生对话框或主线程真实阻塞的体验验收。长 Run 的完整 Tool 记录由 Product Control 的分页与冷恢复用例、Application 的 SQLite 提交与重开用例验证。Office 的持续产出和慢提交场景须在生产队列限制内形成积压，记录提交、drain 返回及 Stop 到正式终态的耗时，并核对普通 Stop 不造成事件交付缺口。注入延迟的 framed fixture 只证明调度活性，不代表生产 SQLite 的性能分位。该入口不替代远端模型规划或 PowerPoint 兼容性证据。拒绝观测回归还须证明首个拒绝不被后续收口覆盖、缺省/不可用及小容量诊断不改变运行结果、非法输入仍被拒绝且不泄露正文或 secret。

桌面目录验收使用 `METAWORK_BUILTIN_OFFICE_ONLY=1 node scripts/test-agentcore-vertical-macos.mjs`，Windows 仍用同模式的 `scripts/run-agentcore-vertical-windows.mjs` wrapper。入口覆盖 catalog 里恰好一项 `office`、新 Task、刷新、冷启动、安装的 `SKILL.md` 为空时只有 `office` 消失而应用照常运行，以及真实 Office `DeliverFile` 回执和冷历史投影；使用合成 DOCX fixture。该模式不替代通用键盘焦点或 Renderer 成果按钮手势，后者继续由 `METAWORK_OUTPUT_VERTICAL_ONLY=1` 的 Windows 桌面入口拥有。

这些入口不证明所有公司执行策略、代理、证书或镜像，也不证明远端模型质量、复杂文档布局和未覆盖的原生手势。旧组件安装、UNO、重算和经 LibreOffice 转换的文档预览已退出产品范围，不再承担其验收职责；现在的 Office 文档预览由 File Preview 的定向入口验收。

## 受管 Skill 资源定位验证

受管内容变换以[产品需求](requirements.md)的 Skill 导入/导出合同为准。`zig build test-product-skill-runtime` 验证源摘要确认、规范化候选的有效摘要及导出后再导入；候选定义的字节保留、幂等和容量边界由 package 单测负责。`zig build test-skill-resource-context` 复用正式 Native module graph 和当前 canonical Core，从真实受管导入分别经过普通 `Skill` 工具与 typed `runSkill`，按本次上下文中的目录调用真实 `Read` 取得标记；Provider fixture 不得从预知安装根生成路径或直接读取标记。正常卸载后的首次目录结果应移除已卸载技能，并排除事务备份产生的目录问题。该回归也纳入 `test-office-pipeline` 与正式 Native graph。

## Storage 基础层验证

[Storage 架构](storage-architecture.md)拥有 SQL、权限、migration、事务结果和 lifecycle 合同；本节统一拥有其验证责任、入口与平台证据边界，不复制实现清单或测试数量。

基础层验收必须覆盖以下失败模式，具体用例由当前 test graph 拥有：

- backend-neutral fake conformance 与 memory SQLite integration，覆盖输入校验、借用 row 和 terminal failure 前的 provisional delivery；
- 文件 reopen、WAL/FULL、profile 与 limits；设置未生效必须 fail closed；
- transaction/savepoint、DDL、PRAGMA 和 metadata 越权，包括关联 schema 对象及持久化 trigger/view 的间接访问；
- expected-changes conflict、完整 batch rollback、引擎自动回滚、真实写入取消和 COMMIT 阶段 constraint；同时验证已知事务结果与连接可用性，不以 poison 代替结果分类；
- migration prefix/checksum、unknown version、非法 metadata、schema 与 identity 原子回滚，以及提交前持久化身份序列的后置条件；
- busy、constraint、cancel、resource、corrupt 和 outcome-unknown 分类；故障注入不能替代能稳定触发的真实引擎失败；
- blocking no-spin concurrency、排队 caller、callback 重入拒绝、并发 shutdown 与 interrupt 收敛，以及 destroy 前 caller quiescence；
- child-process crash 后 reopen/hot-WAL recovery；
- architecture guard 证明 SQLite C 只出现在 Foundation storage 族的 SQLite backend，SQL 合同不触及 SQLite，SQLite backend 只由 Application 组合，Product 只经 history schema 消费 SQL 合同。

专用入口分别运行默认 Debug、`-Doptimize=ReleaseSafe` 与 `-Doptimize=ReleaseFast`。正式 Native graph 和 `test-storage` 必须复用同一 Storage runner 与 crash fixture；fixture 缺失必须失败，不得静默跳过。共享 owner 或 module graph 变化仍须运行正式 Native graph，专用入口不替代仓库级依赖验证。

基础层交付要求 Windows 原生文件数据库 suite，以及 macOS arm64/x86_64 的 Storage test root 与 crash fixture 在上述优化级别的编译验证。macOS 原生文件数据库、并发、取消和 crash recovery 运行证据尚未完成，是非阻塞的后续平台验证，不阻塞本次基础层交付；交叉编译不得表述为原生运行已验证，也不得借此关闭其他 macOS 产品或分发 Gate。

child-process 非正常退出证明进程终止后的 WAL 恢复，不是机器断电或磁盘故障实验。基础层结果也不证明 Application/Product 已接入、现有数据已迁移或产品恢复已验收。

## Native SDK 能力证据

窗口、对话框、外部打开、图片解码和右侧栏网页由 Native SDK 提供，允许怎么用见[高层架构](architecture.md#35-native-sdk)。Runtime 已有等价能力的必须走 Runtime。

| 能力 | 验证入口 |
| --- | --- |
| 系统对话框 | `zig build test-native-dialogs`；真实窗口由人操作，不能用路径注入代替。macOS 的 `scripts/native-dialogs-vertical.mjs` 传的参数已经过时，会被 Bridge 拒绝，修好前不能用 |
| 单实例 | `zig build test-single-instance`、`node scripts/test-single-instance-windows.mjs` |
| 外部链接、网页文件交给浏览器 | `zig build test-sdk-consumption` |
| 附件图片方向 | `zig build test-attachments`；Windows 不识别 PNG 里的方向信息，按原样处理，等 SDK 支持 |
| 主循环唤醒 | 正式 Native graph |
| 账号凭据的读写失败 | Account credential store 与 Runtime 的故障注入回归 |

没在真实平台试过的见[还没验证的](#未闭合验证缺口)。

## 窗口标题栏和窗口控制

改动标题栏拖动、边缘缩放或窗口按钮时，各平台分别验证，一个平台通过不代表其他平台。合成的 DOM 事件和源码检查不能代替真实鼠标。

- Windows 拖动和缩放：普通拖动、最大化后拖动恢复、双击（包括系统改过双击时间）、控件不误拖、上沿和两上角缩放。
- Windows 窗口按钮：普通和最大化时关闭、Alt+F4、最小化后从任务栏恢复、托盘重开、关闭和切换交错。
- 以上都要在主界面、弹层、窄窗、浏览器缩放、重新加载、隐藏再打开和正常退出时看过。
- macOS：SDK 拖动、系统的双击偏好、缩放和不该拖动的区域。
- 时间、距离和命中由 SDK 与系统决定，不按网页点击次数推断。等状态出现再判断，不用固定等待。
- 真实键鼠、直接调用 Bridge 和模拟托盘操作分开验收，不能互相代替。
- 用真实鼠标的测试，先确认点击目标属于本次测试，确认不了就停。期间有人动过鼠标，结果不算。

## 未闭合验证缺口

下面是没在真实环境里验证过的，以及还没做的。验证过就删掉那一行，不留记录。

### 平台

- Windows ARM64、Intel Mac：没在真机上验收过。
- macOS 13：应用声明支持的最低系统，没有真机验收。
- 权限探针和完整桌面验收：macOS 当前版本没确认；Windows ARM64 真机没跑过。
- Windows 11、混合缩放的多显示器、触摸和手写笔：窗口拖动、缩放和窗口按钮没试过。
- macOS 应用内更新：没试过 Intel 芯片、取消下载、有任务在跑时重启，以及更新和正式版身份迁移发生在同一次启动。
- Linux：没有开始。

### 真实窗口和系统交互

- 系统对话框：Windows 上逐页按 Esc 和关闭；macOS 主窗口隐藏时弹出 OAuth 授权。
- 右侧栏网页：100% 和 150% 缩放、遮挡、拖动、焦点归还、网页进程退出、权限拒绝。
- 文件树：读屏和深色主题；macOS 的键盘、窄窗和符号链接；运行中撤销工作区授权。
- 文件预览、审查更改：读屏、键盘焦点、窄窗和深色主题。
- 附件：真实截图粘贴、Windows 的系统选文件框、从系统拖放、重启后预览已发送的图片；超大图片解码的内存和耗时。
- 复制：经真实剪贴板复制路径和图片；Windows 上长回复的复制没有完整通过过。
- 项目：真实窗口里的拖放、键盘、窄窗和深色主题。
- 默认应用打开：Windows 只试过 DOCX、XLSX、PPTX。macOS 除 HTML 外不开放；开放前要确认带 `com.apple.LaunchServices.OpenWith` 属性的文件和访达替身，能按扩展名交给指定应用或拒绝打开，并验证 Office 的打开和保存回写。
- 外部链接：真实浏览器、邮件程序，以及 OAuth 的取消和失败。用专用测试用户或虚拟机。
- HTML 成果：主流浏览器里的离线可用，以及防火墙不弹框。
- macOS 经 LaunchServices 打开 `metawork://`。
- Windows 主循环的真实唤醒，以及系统投递失败时的处理。

### 账号、连接器与执行

- 账号：后端已提交但响应丢失；macOS 钥匙串；正在续期时退出开发命令。
- MCP：第三方服务的真实登录回调、网络和证书；macOS 上取消后的进程组关闭和恢复。
- MCP 返回的图片：模型收到的仍是文字，不能说已经支持看图。
- 执行进程崩溃：正在执行的一轮不能接着跑。
- macOS 上四个任务同时执行时导入大技能包，曾导致四个任务全部失败，没有复验。
- Windows 调试版的界面数据投影，最长耗时曾超过上限，当前版本没有复验。
- 系统 Web 视图自己创建的进程，和我们同时创建进程时会不会继承句柄。

### 还没做的

- 严格隔离工作区、用户自定义工具、计划审批、自定义界面、关机或登录操作系统前执行定时任务。
- 数据存储规范：部分模块写文件没有经过文件系统合同；记忆正文没有旧文件样本；0.2.7 及更早的任务历史文件导入后还留着。

## Office Python 组件验收

运行 `zig build test-office-component` 验证用户确认、并发、取消、摘要失败、磁盘空间不足及崩溃清理，以及 `downloads/` 只留锁里名字的已核对文件、副本被改过的不用，和两种运行时布局里 pip、ensurepip 与 pip 启动脚本都不解包。将 `METAWORK_OFFICE_INPUT_DIR` 指向按锁校验的原文件目录，可实测安装、冷启动修复和生产 Shell 跨重启读取旧代次，以及下载到第五个文件失败后再装只取剩下的文件、就绪后 `downloads/` 删除。

任务内的首次创作确认运行 `zig build test-office-request`，纳入 Native test graph：当前 canonical Core、本机 Provider fixture、Product Control 与 Application 的组件安装器一起运行，等待只经 Control 的唤醒计数。不设 `METAWORK_OFFICE_INPUT_DIR` 也走完主路径：默认自动审核下首轮得到 `awaiting_confirmation`、点击前零传输；磁盘上已有一个按锁记账的小代次时，点击下载由安装器完整校验后直接就绪（零传输），就绪后连点继续只进一条输入、第二轮拿到存在的解释器路径；另覆盖定时任务的一轮得到 `unattended` 且不出卡片、手动模式下工具不发审批、拒绝后卡片消失且不下载也不继续。设置该变量后同一流程改为真实下载安装。跨进程这一环另有三处钉住：快照夹具由 Product Control 带着一个真实请求和提供 `install` 的未安装组件生成，Renderer 严格解码它；Bridge 分发器测试照 Renderer 原样的载荷（含 `"text":null`）调用 `metawork.office.answerRequest`，`scripts/office-request.test.mjs` 钉住客户端发出同一字面量；`scripts/office-request-app.test.mjs` 在整个 App 里解码快照后看到卡片挂在最新一轮下。卡片的渲染、按钮、无障碍与连接代次由 `scripts/office-request.test.mjs` 验证，Task 的请求规则、Control 的交接与投影由各自的单元测试验证。

真实安装的代次用其解释器执行 `-I -B scripts/office-component/smoke.py`，记录实际架构、扩展加载及三种格式的新建、修改和重开结果。区分正式站命中与上游回退；应用升级而输入摘要不变时应能在零传输下恢复同一代次。
