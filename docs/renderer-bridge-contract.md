# MetaWork Renderer Bridge 合同

> 状态：`metawork.renderer-bridge` 固定 revision 1
> 日期：2026-08-07

顶层模块职责见 [MetaWork 高层架构](architecture.md)，用户可见的信息架构、交互与视觉见 [UI 设计规范](ui-design.md)。本文件是 Renderer 与 Product 之间 command、event、Snapshot、连接与运输语义的唯一架构真源；具体源码目录见 [工程结构与所有权](project-structure.md)，持续验收入口见 [验证规范](validation.md)。

## 1. Bridge 定位

Bridge 是 Renderer 与 Host 之间唯一的产品命令和 Product projection 边界，承运两类 surface。产品命令面：验证调用来源与启动窗口 identity、严格解码 payload、把合法输入转换为产品命令、dispatch 给 Product 中对应 owner、编码 typed result，并通过 Snapshot/Event 运输发布产品投影；Bridge 不决定 Task 是否可以运行、Workspace 是否有效、Agent 是否应取消、credential 是否可以替换或历史如何持久化，这些判断必须由 Product 内对应 owner 完成。受限平台 capability 面只承运已登记的 window-chrome bootstrap、external-link handoff 与右侧栏网页 capability，dispatch 给 Application 执行，原生行为与真实状态由 Native SDK/OS 拥有。两面共用同一 transport、origin policy 与 source/window authority，不共用数据面；新增平台面 command 必须与 capability seam 同级登记（identity、SDK 缺口、删除条件），不因该面已存在而豁免。

Renderer 的可信定位与 Native SDK WebView UI/input 边界以[高层架构](architecture.md#31-renderer)为准。Bridge 的严格 command catalog、runtime decode、source/window 校验、CAS 与 Product admission 用于维护 owner、处理陈旧 UI 状态、隔离实现错误并拒绝畸形输入。本地路径等输入只有在具体领域合同明确登记时才能通过容量有界的 typed command 转交，Host 仍独立校验文件类型、范围、当前 authority 与生命周期；这不形成 generic file、process 或 OS action command。

Task binding projection 只运输 `epoch + availability + protocol + model + executionGeneration + unavailableReason`。Scheduled Task 的 `binding` 精确为 `{ status: "bound", modelRef, sourceGeneration, protocol, reasoningEffort }`，没有其他判别分支；`reasoningEffort` 是这个计划下次运行使用的档位，取值与 Task 的 `reasoningEffort` 相同，模型没有可选推理强度或目录还没有就绪时为 null。两处 protocol 均精确取 `openai_responses | openai_chat_completions | anthropic_messages | gemini_native`，不发布厂商类别。revision 1 对这些 shape 原地 hard cut，旧 Scheduled Task `execution`、旧 `provider` 与 migration shape 既不接受也不归一化。`unavailableReason` 当前只有 `runtime_detached`，表示恢复历史没有进程内 Session/ExecutionConfig；Task projection 不包含 account identity、API Key selection/metadata、Custom Provider identity/generation、credential locator 或完整 ExecutionConfig，也不得用当前 Account/Models projection 为历史 Task 补写这些字段。

Bridge 的唯一产品数据面由具体 `Dispatcher` 内部的 `ProductDelivery` 统一拥有：connection generation、revision retry/timer、读取 identity 和 transport storage。Dispatcher 只调用 Product Control 的无业务副作用查询，运输按消费者范围生成的产品视图；查询、版本通知与运输重试不执行 lifecycle、Run admission 或持久化。Application 只注入 Native emit/timer/dialog/window-chrome/main-thread capability，并组织 Bridge、Product、Agent 与 Native SDK 的顶层 shutdown；Agent event 的产品接纳与固定终态 drain 屏障由 Product Control 执行，Application 安排独立于 Renderer 的 main-loop wake。

Bridge policy 约束 origin，Dispatcher 校验单一启动窗口 identity、generation、严格 payload 与主线程；generation 只归 Dispatcher。connect 建立文档会话，其他命令必须绑定该会话，不因 resize、layout 或动作失败隐式 reconnect。SDK 正式 resize event、control 处理后及重新获得焦点时调度 refresh；最多一个在途读取，期间的需求合并为后续读取，新动作/原生变化/卸载使之前的读取失效。刷新失败保留最后确认的 controls/session，不重放动作。卸载须移除按钮监听并撤销连接，迟到 connect 只能清理自身 generation，不能重新安装或覆盖新 UI。

## 2. ProductDelivery 与 Snapshot transport

ProductDelivery 只有一套产品数据面，按消费者需要读取摘要、实时上下文、当前 Task、有界历史和已挂载管理视图。范围是闭合的 typed 产品请求，不允许任意字段选择、raw CoreEvent、通用 JSON patch 或第二套 transport。产品摘要不携带所有 Task 的 Run、Tool 和正文；读取当前 Task 不处理其他 Task 的历史。历史按稳定 Run identity 有界读取，范围和页大小不得缩小产品实际可访问容量。

实时上下文必须覆盖当前消费者所需的 Account、capabilities、permissions、Models、inbox、new-task admission 以及相关 command CAS 事实。Task Composer、TaskInformation、模型选择、Slash 和附件能力在 Task 页面保持实时；Models、Skills、MCP 与 Schedule 的异步管理结果在对应页面挂载期间继续更新，不能仅在进入页面时读取一次。

一次响应冻结同一 Product 提交 revision，明确所返回范围、产品块 identity、内容版本及安全代次。Renderer 只复用 Host 确认仍有效的块，并原子接纳本次页面所需的摘要、上下文和 Task 内容；没有返回某个范围不等于该范围为空。内容版本表达数据变化，不是第二个协议版本。缺失块、错误关联、重复 identity 和未知范围均严格拒绝，不能从其他 Task 或全局默认补造事实。

`snapshot` 请求精确包含消费者范围 `taskId / beforeRunId / runLimit / management / search / searchQuery / searchCursor / receipts` 和 `known = { securityEpoch, versions }`。`versions` 与响应 `blockVersions` 使用同一闭合块目录：`context / workspaces / taskIndex / taskPage / historyPage / management / searchIndex`；请求未知版本为 `"0"`，响应版本为非零 canonical decimal u64。请求中的版本仅是交付提示，不授予 authority，也不参与消费者范围 identity。Host 对相同范围、相同安全代次及相同内容版本确认复用时，响应将块正文置 null 并在唯一、无重复的 `reusedBlocks` 中列出；其他 null 仍按该块原有空值语义解释。Renderer 必须持有本次读取开始时捕获的完全匹配缓存才可补全，严格解码与跨块关联校验成功后才原子安装，禁止根据版本猜测、接受不完整缓存或回退全量通道。实时上下文不重复携带提交 revision；根 revision 绑定本次冻结响应。

已加载历史的复用另受根 `historyEpoch` 与 Run manifest 的 `contentVersion` 确认。historyEpoch 只在整体历史对象被替换时推进，防止持久 identity 与新运行期版本重用；普通产品 revision 不作废其他 Task 的历史。CoreEvent、终态发布、后续输入转移或取消、coverage 排除及异步文件变更结果都推进所修改 Run 的运行期内容版本。Renderer 只保留同一 Task、安全代次、historyEpoch 且 manifest 仍确认相同内容版本的已加载 Run；新返回的当前页和历史页覆盖同 identity 的旧内容。Renderer 只呈现 Host manifest 确认的连续已加载区间，阅读目标按稳定 Run identity 保存，运输游标随连续区间重新计算；范围切换或内容失效造成缺页时有界重取，不得把两端拼成完整历史或丢失访问中间 Run 的入口。这些失效标识不进入历史持久化格式。Product 编码缓存和 Renderer 交付缓存均按总字节预算有界，淘汰只造成后续重建，不改变可访问数据容量；安全失效清空缓存，旧版本不得重新分配给不同内容。

Run manifest 为每个已投影 Run 额外携带提交时间与输入摘录，使未加载的 Run 也能被定位：`submittedAtUnixMs` 与该 Run 正文中的同名字段同源、同值；`excerpt` 取该 Run 自身输入的可读表示（文本原文；Skill 为 `/调用名 参数…`；多模态为文本后接各附件显示名，以空格连接；重试没有用户消息，为空字符串；与搜索匹配的表示是同一定义），把连续空白折成一个空格、去掉首尾空白，再按码点边界截到至多 180 UTF-8 bytes。输入被标记为 redacted，或任一组成部分含有当前已知凭据时，`excerpt` 为 null；凭据检查覆盖完整输入而不是截断后的片段，不得先截断再遮掩。两者在 Run 的生命周期内不变，不推进 `contentVersion`。Renderer 只把它们当展示文本，不据此推断输入内容、附件或执行状态。

Product 在 begin 时冻结同一提交的 owned 事实、范围、安全代次及 receipt，不保留 Product 对象借用或执行句柄。冷读取时，`snapshot` 先返回精确 `{ snapshotId, phase: "preparing" }`；消费者在同一 command 上以精确 `{ preparingSnapshotId }` 继续该读取，每次只推进一个有界 Product 准备步，直到返回既有 `{ snapshotId, bytes, chunkBytes }` descriptor。准备步至多 8 次：begin 一次，七类 Snapshot 块的比对各一次；Tool 记录不进入 Snapshot，见 [过程明细命令](#process-page-command)。准备与 ready 的 snapshotId 必须相同，准备期间拒绝 chunk，未知字段、错误 identity 或失效连接严格拒绝；消费者限制连续准备次数并通过既有读取失败路径恢复，不能重放产品命令。准备只使用 begin 冻结的 Host-owned 临时输入和 credential 副本，完成、替换、撤销或关闭时清除；原始工具 JSON 可能包含编码后的敏感文本，只能由 Host 的唯一工具 formatter 解析、清洗，不能成为 Bridge payload、缓存或 worker 输入。ready 计划仅持已脱敏的 owned 内容、精确编码长度和块版本。
大字符串的 JSON 转义随 chunk 请求有界推进，每次最多一个 Product 编码步；准备及编码均不推进业务或查询新的 aggregate 事实。Bridge 只保存读取 identity、准备状态与运输 bytes，不解释计划或执行 JSON 投影。Renderer 只等待准备并按 descriptor 的 chunk 大小递增读取；允许重读已生成前缀，拒绝越过前缀跳读。旧读取被替换、断开、安全失效或关闭时撤销计划，并在忘记有效长度之前清除准备 scratch 与运输已写入区域。编码结果只有在源内容仍有效时才能回填当前块缓存；同一次冻结读取不因普通后续业务更新而混入新内容。

Bridge transport storage 是有界 encoded bytes，不持有 Product 内部状态或 credential。Product writer 只在同步调用期间借用 output buffer；运输使用绑定读取 identity、generation、window、范围和安全代次的分块，base64 后仍须满足 Native SDK 单次 result 上限。新的 begin 或安全失效必须先撤销旧 descriptor；失败不得继续读取被部分覆盖或安全代次过期的 buffer。缓存和运输容量必须覆盖合法产品范围，不能通过永久 SnapshotTooLarge、缩小产品状态或回退旧全量路径处理合格数据。

Product Control 改变安全代次后，旧代次缓存和在途读取立即失效；版本通知精确携带 `{ generation, revision, securityEpoch }`，绑定当前已连接文档，响应也明确交付新安全代次。安全代次改变本身需要通知，即使提交 revision 不变；通知前先撤销并清除旧运输存储。Renderer 收到当前 generation 的新安全代次即清除旧 Host 正文、历史、预览和读取候选，不等待下一次快照成功；旧 generation 的迟到通知不能撤销新连接内容。Renderer 清除旧代次正文、块版本和读取候选，按当前范围重新获取；迟到分块不得拼接或重新安装。阅读位置、展开状态和历史读取范围只是 Run 与条目的 id 及偏移，不是 Host 正文，跨代次保留；历史只重新读取到各 Task 阅读锚点所在的 Run，跟随最新或没有锚点的不再读取历史。右栏标签的标题与路径是 Host 交付的内容，随推进关闭。设置里的自定义模型表单跨代次保留草稿，其中由 Host 预填的地址、模型 id 和名称也一并保留。Host 与 Renderer 都不得把旧安全代次命中当作缓存成功。

`search = false` 时 query 必须为空且 cursor 为 null，`searchIndex` 为 null；启用时 `searchQuery` 是至多 256 UTF-8 bytes 的有效文本，`searchCursor` 为 null 或闭合 `{ revision, securityEpoch, task, run, part, offset }`，各值均为 canonical decimal u64 string，前两个非零。cursor 是进程内搜索位置，Renderer 只原样续传，不能当作 Task/Run identity。Host 查询未归档 Task 的标题、用户输入的安全可读表示和已完成且事件收口的消息；Skill 的 `/` 前缀、参数及附件名称间的空格、完成消息段落间的换行参与匹配，不能按字段切开而漏掉跨字段查询，也不能把分开的段落拼成并不存在的连续文本，不运输全量语料或工具原始输出；按 Unicode 默认大小写折叠匹配，恢复非 ASCII 字母的大小写匹配；不做归一化、去重音或分词。续读位置仍使用原文 UTF-8 字节边界。`searchIndex` 精确为 `{ stale, results, nextCursor }`：最多 50 个结果，每项为 `{ taskId, runId, part, kind, detail }`，kind 为 `task | instruction | completion`，Task 标题的 runId 为 null，其他为非零 Run id；part 是可为零的片段身份，detail 至多 512 UTF-8 bytes 且边界完整。每次查询最多检查 128 个片段并执行 65,536 次折叠后字节比较；未完成时返回下一 cursor，空工作页不表示无命中。Renderer 自动续读空工作页，只保留当前有命中页，提供继续及返回第一页，不累积全量结果。搜索内容版本只随 Task 创建/删除/归档/恢复、标题、已接纳输入及完成消息发布推进；执行阶段、流式增量、已读回执、管理状态等无关 Product revision 不使 cursor 过期。搜索内容版本或安全代次不符时只返回 `stale = true`、空 results、null cursor，Renderer 丢弃旧位置从头重新查询；不同 query/cursor 的缓存不得互用。

`taskIndex` 中的归档 Task 可带 `lastReplyAtUnixMs`。它取最后一个有可见正文回复的 terminal Run 的 `finishedAtUnixMs`，包括已收口的部分回复；被替换的 Run、过程说明和无正文的运行不参与。最后一条回复的时间缺失或任务没有回复时省略字段。非空值是大于零且不超过 ECMAScript Date 上界的 canonical decimal u64 string。

生产 64 MiB Snapshot 中各块有独立编码字节上限：context 12 MiB，workspaces 和 taskIndex 各 1 MiB，taskPage 与 historyPage 各 12 MiB，management 25 MiB，searchIndex 256 KiB，另预留 768 KiB 给范围、receipt 与运输 metadata；总和为 64 MiB，所有块及整个响应同时 fail closed。正文每页最多 4 个 Run，Run 携带过程段摘要、实时思考尾部与文件引用，完整过程记录按页读取；导航、Run manifest、Compact 和审批继续受现有接纳数量限制并完整发布，不因未返回正文而移除 manifest 身份，也不以截断替代容量错误。正文和普通详情继续受全局 projection 接纳预算约束；可信成果元数据的保留边界以 [Product 架构](product-architecture.md#43-workbench-历史存储) 为准。未来扩大历史数量或正文预算必须先重新满足各视图边界，不能只调大存储配额。

Renderer 在读取开始时冻结本次 revision、消费者范围和目标 identity，读取期间的新通知只产生后续需求；合格读取无需追上未来通知，也不因正常滞后消耗失败预算。每个连接最多一个在途读取，后续需求有界合并；空闲后的通知按固定窗口合并，持续通知不能推迟首次读取。显式刷新只有在调用之后开始的合格读取被当前连接消费后才能完成，不等待整条追赶链；在途失败与退避期间到达的等待者共享同一份有限重试预算。预算耗尽、合同故障、停止、断开及等待期间 generation 被替换均须明确拒绝，不得零读取返回成功或把旧等待者转移到新连接。Task、页面或范围切换后，旧请求不得覆盖当前范围；恢复只重新取得当前所需数据，不先物化全部历史。

连接就绪的内部等待追随当前消费者范围，不因启动或恢复期间的正常切页而断开连接；显式页面刷新等待仍在范围被替换时拒绝。两者都必须由所属 generation 的真实合格读取完成，不能由旧范围完成或仅等待旧 Promise 冒充成功。

已确认的连接在正常同步时，仅当本次范围、安全代次、revision、全局块与所选 Task 身份均通过校验，且解码器明确将错误归属到该 Task 的详情或历史内容，才可隔离该任务。隔离前须核对 Run 清单的身份、版本和顺序，当前页与历史页的请求范围、游标和 Run 归属，以及 Office 请求与最新 Run 的关联。清单中的摘要、终态等内容错误可归属到该任务；两个投影中均有效的共享字段取值冲突或页面关联错误，即使同时有内容错误，仍按全局故障处理。

整份响应及其缓存更新必须拒绝，原读取的等待者收到失败。连接暂停就绪，在同一串行队列另读一次 `taskId = null`、`beforeRunId = null` 的视图，保留其余范围和回执查询。该视图独立通过全部检查并提交后才恢复全局就绪，读取失败按全局故障处理。不得将旧详情拼入此次视图，或根据缺少详情推断命令结果。

隔离期间，通知和回执更新沿用缩小的读取范围。切到其他任务后仍可核对原任务的回执，但不得因此在后台读取其详情或历史。只有显式重试或重新打开任务才重新请求其详情。详情校验成功或任务从索引移除后解除该任务的隔离，连接更替或安全代次失效时清空隔离记录。切换任务、连接更替或安全代次失效时，原范围的在途结果不得生效。启动、全局恢复、范围或身份不符、全局数据错误及无法定位的合同错误仍按全局故障处理。

安全代次按连接推进。当前连接的响应头一旦确认更新的安全代次，立即撤销旧视图、缓存和预览，再判断页面是否仍被选中、内容是否合格。此规则同样适用于回执和历史等独立读取。撤销旧内容不代表接纳这份响应，也不降低已知的 revision 下限。

连接层独占 readiness：新 generation 必须完成有效握手、真实首读与 ping，不能把等待旧 Promise 误判为同步成功；后续正常 pending 不撤销已确认的 readiness，最终命令 admission 仍属于 Host。新 event generation 建立时使旧 snapshot descriptor 失效；读取与 ACK、ping、定时及清理回调均须校验所属连接，旧异步结果不能影响新连接、复活 stopped 连接或清除合同故障。

显式恢复先在现有 generation 内进行一轮有界同步；普通读取失败升级为一次连接重建与新首读、ping，不依赖错误字符串判断 Host 是否仍保有连接，不嵌套重建循环。断开或明确要求连接替换时直接重建；合同故障不按普通读取故障自动重试。普通刷新不隐式重建。保留 generation 的恢复不取消在途附件或重置审批观测，真正重建沿用 connection-bound authority 的撤销语义。恢复升级之间不发布中间终态故障；全部恢复失败才发布最终故障，合同故障仍及时呈现。

Bridge 异步保留的 payload 必须自有；Application 在 shutdown 时先 stop Bridge ingress，在 Native platform loop 上确认同步 handler quiescence，再关闭 delivery connection、取消 timer，并 detach Product Control；随后依次收口 Account/Models coordinator、Product Control 与 Agent，完成 terminal drain/lifecycle sync，最后才独立释放 delivery buffers。

## 3. Renderer Bridge wire contract

Host 与 Renderer 随同一应用包原子发布，不承担旧 Renderer/新 Host 或新 Renderer/旧 Host 的兼容。bootstrap 必须拒绝合同 identity 或经用户批准后出现的 revision 错配；固定 revision 策略下，`connect` 无法通过 revision 数字识别同 revision 的陈旧开发产物。严格 command catalog 和 payload decoder 只能在实际命令或结构差异被触及时失败，不能检测纯 wire 语义错配。此类错配属于 unsupported development state，必须通过 clean rebuild、清理缓存或重新安装恢复；原子打包用于降低发生概率，不构成 runtime compatibility guarantee。Renderer Bridge contract 覆盖全部 product command、event 和 snapshot wire surface；它与产品版本、AgentCore ABI、bundle manifest schema 相互独立。

Renderer Bridge 使用独立合同身份 `metawork.renderer-bridge`，快速开发阶段固定 revision 为 `1`。Host 与 Renderer 随同一应用包原子发布，任何 command、event、payload 字段或 wire 语义变化都直接原地 hard cut，不为临时合同形态递增 revision、不维护兼容层，也不在 snapshot 内维护第二个局部版本。`contractRevision` 仍精确匹配，用于拒绝非当前固定标识，但不承诺识别同 revision 的开发产物错配。任何合同类版本标识的变更都必须先得到用户显式同意；对本文件即包括 Renderer Bridge revision。

`connect` 是 product delivery 的 bootstrap 边界。Host 必须在合同身份与 revision 校验成功后才建立 `ProductDelivery` connection；既有 `requireWindow()` 门禁随后统一保护 Account、Task、event 和 snapshot 产品路径。协商前只允许显式列出的无状态 bootstrap/smoke 命令，不得读取或修改产品状态。合同不匹配返回 typed terminal bootstrap error，Renderer 不把它当作瞬时断线重试。

Zig/TypeScript 的 identity、revision 和完整 command catalog 必须精确一致，`app.zon` allowlist 不得缺项或多项；Host serializer → TypeScript decoder 与 TypeScript bootstrap payload → Host decoder 必须有跨语言 fixture/行为测试。Renderer 内同一 wire enum 的 TypeScript type 与 runtime decoder 必须消费同一值目录，不能维护彼此独立的 union 与 allowlist；Host 新增产品 cause 时，serializer、Renderer 值目录、文案和跨语言 fixture 必须在同一变更中收齐。Renderer 始终 runtime decode Host payload。malformed payload 或 decoder/serializer contract mismatch 一律拒绝整份响应，不能猜测字段或静默降级。除上述可隔离的任务详情错误外，合同故障均进入全局同步失败。

采用结构派生的对象以发布 owner 的纯 Zig wire 类型与显式编码声明为唯一结构定义，实际 Host serializer 必须消费同一定义；Renderer 类型、字段集合、基础 decoder 与共享运输限制从中生成，禁止另行手写维护被接管的表达。Product 的投影类型不得反向依赖 Bridge；Bridge 运输描述符由 Bridge 发布。结构生成不接管脱敏、权限、对象关联或业务状态校验，也不得要求先物化完整 Snapshot 对象图或突破既有流式写入、同步借用与容量预算。不支持的编码必须在构建时明确失败。生成结果随源码提交，其新鲜度及跨语言验证由[验证规范](validation.md#标准入口)负责。

结构诊断只报告发生差异的对象路径、缺少的已知字段及额外字段数量，缺字段名称的条数与总长度必须有界；不得输出任意输入 key、字段值或原始 payload。未知 enum 值不回显原文。结构拒绝不自动证明运行组件版本不同，不触发兼容解码或命令重放。

## 窗口与外部链接

`hidden_inset_tall` 的 System WebView window chrome 是独立于 ProductDelivery connection 的受限 Host bootstrap capability。browser-side Bridge 使用既有 `window.zero.invoke` transport 调用 `metawork.host.windowChrome.connect/refresh/control/disconnect`。`connect` 接受空 payload，返回 document generation、safe insets、caption-button bounds、`rendererControls` 与 `maximized`；`refresh` 只接受 `{ generation }` 并返回同一环境格式，不接受 viewport、DOM 区域或手势模式。`control` 只接受同 generation 的 `minimize | toggle_maximize | close`，成功返回严格的 `{ generation, handled: true }`，只表示受理，不保证原生交互完成。`disconnect` 精确撤销当前 generation，返回 `{ generation, detached: true }`。所有响应均须 runtime decode；只有 connect/refresh 可更新 CSS variables/document dataset。React 只登记标题栏真实 DOM 节点以绑定窗口按钮及清理，不消费 DTO、调用 transport、持有原生 identity 或维护窗口状态。

标题栏拖拽与双击直接使用 Native SDK WebView UI/input surface，精确声明与排除规则见 [UI 设计规范](ui-design.md#43-一体化窗口栏)。它们不依赖 bootstrap 或 ProductDelivery connection，不进入产品 Bridge，不携带 generation、坐标或窗口 identity。revision 1 原位删除旧 `gesture` command、payload、`gestureMode` 环境字段和 Host callback；旧命令与旧响应 shape 不接受，不保留兼容解析。browser-side Bridge 不监听拖拽按下、不按浏览器计数选择动作、不发起或重放手势。

minimize 使用 Native SDK Runtime API；尚未正式覆盖的 maximize/restore、user-close 和 maximized fact 由独立登记的 window-controls seam 补齐，user-close 必须进入 `close_policy = hide`。该 capability 不接受 HWND、任意 window id、platform、任意 action 或脱离会话的查询，不形成通用窗口 facade、第二窗口 owner 或第二产品数据面。原生机制、真实状态与生命周期仍由 SDK/OS 拥有；官方等价能力经平台验收后在 revision 1 原位替换，并删除失去职责的 seam、命令、allowlist、DTO 和测试。automation 只驱动真实产品路径，不注册测试专用协议。

Windows 窗口按钮执行前读取 SDK 当前窗口事实：connect/refresh 要求主窗口仍打开，允许已隐藏；minimize、toggle 与 user-close 还要求未隐藏。Runtime、窗口或 binding 不可用时返回错误，不投影虚假的 maximized=false。旧 generation、错误 identity 仍在 Bridge 拒绝；失败不重试、不重放。disconnect 不新增 Runtime/可见性要求；托盘 Open/Quit 保留 SDK 流程。close ACK 只表示投递，不能撤销此前受理的 OS 请求。这些 Windows 前提不扩展到 macOS 原有按钮路径。SDK 原生标题栏手势的输入与生命周期由 SDK/OS 负责。

外部链接只通过 `metawork.host.links.openExternal` 打开。payload 精确为 `{ url }`，URL 的 UTF-8 长度上限为 4096 bytes；Host 在已连接的启动窗口与主线程上重新校验，只接受不含空白、控制字符、反斜杠或 userinfo 的绝对 `http`/`https` URL，以及非空且不含 CR/LF 注入的 `mailto` URL。结果精确为 `{ outcome: "opened" | "rejected" | "unavailable" }`：`opened` 只表示系统 handler 已接收请求，`rejected` 表示目标不满足闭合策略，`unavailable` 表示平台能力或系统 handler 失败。结构错误、额外字段、不可信 origin、未连接或错误 window 仍是 Bridge error。该命令不允许 `file`、自定义 scheme、相对地址、任意导航、URL 日志、重试或 fallback；Renderer 必须在点击时同步阻止 WebView 默认导航，严格解码结果，并把非 `opened` 与 transport failure 就地呈现。

## 右侧栏的网页

右侧栏的网页由 Application 管理（[高层架构](architecture.md#35-native-sdk)），Renderer 经 `metawork.host.webPages.open/openFile/place/act/close` 提请求，都在当前连接、启动窗口与主线程上执行，除 `openFile` 外都是同步命令。payload 都带 `generation` 与 `pageId`：前者是当前连接代次，后者是 Renderer 给标签的非零 canonical decimal u64 string，在一次连接内不重复使用。payload 没有原生视图的字段，多余字段按结构错误拒绝。

- `open`：`{ generation, pageId, url, bounds }`。`url` 按外部链接的规则重新检查，且只收 `http`/`https`。Application 已有这个网页时换到新网址，没有时新建，超过 6 个就先释放最久没看的那个。新建的网页是隐藏的，由 `place` 显示。
- `openFile`：`{ generation, operationId, pageId, target, bounds }`，在网页里显示一个工作区文件。`target` 是一个 [File target](#file-target)，只收 HTML 和 PDF 文件，按最后一个扩展名判断。它是一次[文件操作](#file-actions)：异步，与 `metawork.files.action` 共用 operationId 空间、在途名额、取消命令和结果形状，成功为 `opened`；授权、worker 核对与主线程复核也相同。Host 不回答文件从哪里提供。同一个网页随后的 `open`、`openFile` 或 `close` 使还没完成的那次以 `cancelled` 结束。
- `place`：`{ generation, pageId, bounds }`。`bounds` 为 null 时隐藏；否则显示在这个位置，并隐藏其他网页。请求按发出的顺序执行，以最后一次为准。网页还没有内容、没能打开或进程已退出时，Application 只记下位置，不显示。
- `act`：`{ generation, pageId, action }`，`action = back | forward | reload | stop`。没有内容可刷新时，`reload` 重新检查并打开没能打开的那个网址。
- `close`：`{ generation, pageId }`。

`bounds` 精确为 `{ x, y, width, height, scale }`：前四项是界面的 CSS 像素，有限且非负，宽高至少为 1；`scale` 是界面的 `devicePixelRatio`，Application 用它和窗口的缩放换算成窗口坐标。结果精确为 `{ outcome }`，`outcome = accepted | rejected | missing | unavailable`：已受理、网址不合规则、Application 没有这个网页、平台没做成。`accepted` 只表示受理，结果以事件为准。`unavailable` 时 Host 记一条 `bridge.command_failed`，不含网址。

`metawork:web-page` event 带 `generation`、`pageId` 与 `kind`，字段随 `kind` 精确变化：

- `state`：`{ address, file, incomplete, title, loading, canGoBack, canGoForward, problem }`，是这个网页的完整状态。网页正在显示（或正在加载、没能打开）`openFile` 打开的文件，或者同一网站里的另一个文件时，`file` 是它在 Workspace 里的相对路径，`address` 为 null，`title` 为空；是不是这个文件由 Application 按真实网址判断。其他时候 `file` 为 null。`incomplete` 只在 `file` 非空、网页没有出错时才可能为 true：这个网页只能读到它自己，并且向旁边要过文件。不表示那个文件存在，也不带文件名、路径和数量。`address` 按顺序取：没能打开或进程退出时是那个网址；`open` 或重试要求的网址还在加载时是目标网址；否则是正在显示的网页的网址，网页自己跳转时等新网页打开后才变。拿不到时为 null，不用旧网址代替。`title` 放不下时为空。`problem = null | network | host_not_found | timeout | certificate | other | ended`，`ended` 表示进程已退出。
- `new_window`：`{ address }`，网页要开新窗口，网址已按 `open` 的规则检查。
- `file_window`：`{ file }`，显示文件的网页要为同一网站里的另一个文件开新窗口。`file` 是 Workspace 相对路径，不是授权；Renderer 按打开这个文件重新请求。
- `download_refused`：网页要下载文件，已拒绝。Application 只在能确认属于这个网页时发出。
- `released`：Application 已关闭这个网页：为别的网页腾出位置，或者它显示的文件不再允许读取。Renderer 在再次显示它的标签时重新 `open` 或 `openFile`，后者重新判断授权。

PDF 没有别的字段：`file` 是 PDF 时的呈现差异由 Renderer 按扩展名决定，也不按 `incomplete` 提示。

Renderer 严格解码，只接受当前代次和自己还有的 `pageId`。连接断开、被替换，或新的界面文档调用 `metawork.host.windowChrome.connect` 时，Application 关闭全部网页，不逐个发事件。网址、标题与文件路径不进日志、Snapshot 和历史。本机网站的地址和端口不出现在任何命令、结果和事件里。Renderer 不监听 SDK 直接发给界面的 `webview:navigate`、`webview:new-window` 与 `download`。

## 工作区与项目

`metawork.workspaces.remove` 只接受 `{ workspaceId, expectedWorkspaceEpoch }` 两个非零 wire ID。Host 校验连接、窗口、Manual Workspace identity 与 epoch 后调用既有移除事务；不接受路径，不删除目录或任务历史。结果精确为 `{ accepted, workspaceId, reason }`，成功 reason 为 null；预期拒绝为 `workspace_unavailable | workspace_changed | workspace_removing | task_close_failed | capacity_reached`。结构、来源、窗口和连接错误仍为 Bridge error。accepted 仅表示受理，进度和关闭失败以 Workspace Snapshot 为准，命令超时先对账，不自动重发。

`metawork.workspaces.removeProject` 只接受 `{ workspaceId, expectedWorkspaceEpoch }` 两个非零 canonical decimal u64 string。Host 校验当前连接、窗口、Manual Workspace identity 与 epoch，仅更新项目入口状态，不调用上述 Workspace 授权移除事务。结果精确为 `{ accepted, workspaceId, reason }`；成功 reason 为 null，预期拒绝为 `workspace_unavailable | workspace_changed | workspace_removing | capacity_reached`，结构或连接错误仍为 Bridge error。成功表示 Host 已更新入口状态，持久化遵循 Product history 的健康语义。Snapshot 的 `workspaces[].projectEntry` 是必需 boolean，Automatic Workspace 必须为 false；该字段仅供项目入口呈现。移除入口仍保留已登记目录的投影；撤销目录授权成功时同时移除登记与入口，未登记 Manual record 即使有 Task 引用也不投影。Renderer 在命令结束或超时后刷新 Snapshot，不自动重放。

`metawork.workspaces.setProjectPinned` 只接受 `{ workspaceId, expectedWorkspaceEpoch, pinned }`：前两项是非零 canonical decimal u64 string，`pinned` 是 boolean。Host 校验当前连接、窗口、Manual Workspace identity 与 epoch 后只更新该项目入口的置顶事实，不改变 Workspace `recentOrder`、epoch 或任何 Task 归属。结果精确为 `{ accepted, workspaceId, reason }`；成功 reason 为 null，预期拒绝为 `workspace_unavailable | workspace_changed | workspace_removing | capacity_reached`，其中没有项目入口时置顶返回 `workspace_unavailable`，取消置顶视为已成立；结构或连接错误仍为 Bridge error。Snapshot 的 `workspaces[].projectPinned` 是必需 boolean，为真时 `projectEntry` 必须为真，Automatic Workspace 必须为 false；移除项目入口或撤销目录授权时 Host 一并清除它。Renderer 在命令结束或超时后刷新 Snapshot，不自动重放。

`metawork.workspaces.choose` 与 `metawork.workspaces.addProject` 的 payload 都精确为 `{}`，由 Host 原生 picker 取得路径并返回既有 Workspace choice。Choose 只登记或重新授权目录，保留已有入口状态；addProject 显式建立或恢复入口。意图归本次 Host dialog continuation 所有，Renderer 不提交路径、授权 token 或入口 boolean。

Task summary 与 detail 均必填 nullable `projectId`，非空为 canonical 非零 u64 string；同一 Snapshot 的头部事实一致。它独立于实际执行的 `workspaceId`，允许引用 Snapshot 外的保留项目身份；引用 record 若在 Snapshot 中，必须为 Manual，入口可以已移除。Host 的完整候选与 SQL loader 验证引用存在且 kind 为 Manual。

`metawork.tasks.create` 必填 nullable `projectId`，与已有 Workspace intent 一起接纳，在同一 Task candidate 建立归属与实际目录。Manual intent 可选 `ensureProjectEntry: true`，此时 `projectId` 必须为 null。Host 在同一次创建中复用或建立该目录的项目入口，并把任务归入该项目。缺省或 false 保留 `projectId` 的显式归属语义。成功结果包含实际 nullable `projectId`；拒绝结果该字段为 null，既有项目入口失效使用 `project_unavailable`。`metawork.tasks.setProject` 精确接收 `{ taskId, projectId }`，按主线程接纳顺序后写生效，重复目标幂等。更改归档 Task 的归属须先恢复；成功精确为 `{ applied: true, taskId, projectId, reason: null }`，业务拒绝精确为 `{ applied: false, taskId, projectId: null, reason }`，reason 为 `task_missing | task_unavailable | project_unavailable | shutting_down`。拒绝的 null 不表示当前归属。超时后刷新当前事实，不自动重放；旧回执不能覆盖 canonical Snapshot 或后续选择。

`metawork.tasks.setPinned` 精确接收 `{ taskId, pinned }`，`taskId` 是非零 canonical decimal u64 string，`pinned` 是 boolean。按主线程接纳顺序后写生效，重复目标幂等，不推进 revision；它不改变 Task `recentOrder`、项目归属或实际 Workspace，归档 Task 的置顶保留。成功精确为 `{ applied: true, taskId, pinned, reason: null }`，`pinned` 是提交后的当前值；业务拒绝精确为 `{ applied: false, taskId, pinned: null, reason }`，reason 为 `task_missing | task_unavailable | shutting_down`，拒绝的 null 不表示当前值。只读历史、删除中与关闭中的 Task 返回 `task_unavailable`。`taskIndex` 摘要必填 boolean `pinned`，`taskPage.task` 不发布该字段。超时后刷新当前事实，不自动重放；旧回执不能覆盖 canonical Snapshot 或后续选择。

消息交接可向 `metawork.tasks.create` 提交 `handoff = { source: { binding, account, referenced, canonical }, storeId, operationId }`，工作目录须显式选择。Host 以当前连接及已验证详情核对来源。首次成功沿用普通创建回执，已有成功回执另带 `existing: true`。接收方打开实际会话并禁止自动重发首条输入。`metawork.tasks.handoff` 的 `list` 按 binding、account、referenced 返回本机 `{ sessions: [{taskId, preferred}], storeId }`。`reconcile` 额外核对 storeId 和 operationId，返回 nullable taskId。仅在已核对当前库且没有创建时才返回 null。变更操作 `link | prefer | unlink` 携带完整 source 字段、storeId 及本地 taskId，成功返回 `{ saved: true }`。身份未知、历史不可读和提交未确认不能投影为空列表或成功。


`metawork.workspaces.open` 只接受 `{ workspaceId, expectedWorkspaceEpoch }` 两个非零 canonical decimal u64 string，不接受路径、URL 或系统命令。Host 校验当前连接、窗口与主线程，再由 Product Control 校验可见 Manual Workspace、epoch、当前授权与未脱敏状态；Application 重新验证精确 canonical root 仍为目录后，在 Native 主线程经 SDK 的公开系统交接能力打开目录。成功结果精确为 `{ opened: true }`，仅表示系统 handler 接收请求，不证明文件管理器已显示；失败结果精确为 `{ opened: false, reason }`，`reason` 为 `workspace_unavailable`（Product Control 拒绝：Workspace 未知、非 Manual、不可见、未授权、已脱敏、epoch 不符，或 Product 正在关闭）、`directory_unavailable`（canonical root 无法重新解析、不是目录或与保存的 root 不一致）或 `system_open_failed`（平台交接能力不可用或系统 handler 拒绝请求）。Host 只记录失败类别与错误名，不记录路径；结构或连接错误仍为 Bridge error。不改变 Product 状态，不自动重试或重放，不扩大外部链接或 WebView 导航权限。

根 snapshot 必须独立发布 `automaticWorkspaceRoot = { generation, mode, canonicalRoot, health, redacted, canChoose, canReset, canRetry }`。`generation` 是非零 canonical decimal wire integer；`mode = system_default | custom | null`，只有 Host 拥有可信配置时非空；`canonicalRoot` 是当前可信 effective canonical path 或 null；`health = ready | path_unavailable | persistence_unavailable | read_failed | corrupt | write_failed | outcome_unknown`。`redacted` 只表示 Host credential redaction 是否改写了可发布路径；不得用占位路径伪造可信 root。三个 action boolean 由 Workspace owner 根据当前 health 一次性计算，Renderer 不从 mode/health 反推。既有 `capabilities.automaticWorkspaces` 仍只表达当前能否分配新 Automatic Workspace，不承担配置诊断。

新建的 Task 与 MetaCodes 共享时，根 snapshot 另有 `newTasksShared = { path }`，`path` 是共享目录的真实位置，和选定的写法是同一处时用选定的写法；过长或含凭据时为 null。不共享时改为 `newTasksNotShared = { reason, path }`。两个字段不会同时出现；时限内还没有结论时都没有。`reason = turned_off | metacodes_elsewhere | metacodes_fell_back | network_path | confirming | unconfirmed | directory_missing | cannot_open | not_absolute | overlaps_metawork | path_unusable | no_home`，按用户能做什么归并，更细的原因只在日志里：`turned_off` 是用户关掉了「与 MetaCodes 共享新任务」，排在其他原因前面，`path` 是已经共享的任务所在的共享目录；`cannot_open` 是目录或它指向的位置打不开、当前用户进不去，或系统说不清；`not_absolute` 是给的不是完整路径；`overlaps_metawork` 是和 MetaWork 的数据目录或安装目录重叠；`path_unusable` 是路径过长或含有交不过去的字符；`no_home` 是没有主目录。`confirming` 是过了时限还在确认共享目录能不能用，`unconfirmed` 是本次运行用不上它了，`directory_missing` 是观察或打开会话时发现目录不在或读不了，其余是结论。`metacodes_` 开头的两种，`path` 是 MetaCodes 实际使用的目录，其他是共享目录；没有、过长或含凭据时为 null。写入 snapshot 不等待判断，有了变化再推进 revision；`confirming` 和 `unconfirmed` 可能因为迟到的结论被改掉或撤掉，`directory_missing` 只在没有别的原因时给出，发现目录又能用时撤掉；结论本身在本次运行期间不变。

共享目录现在用不上时，根 snapshot 另有 `sharedFolder = confirming | not_this_run`，其余时候没有这个字段。`confirming` 表示还可能用上，不需要用户做什么；`not_this_run` 表示要重开 MetaWork 才可能用上。它给已经共享的 Task 用：Task 的 `sharing.root` 为 `unavailable` 时，Renderer 按它说明，不提供「重试」；没有这个字段时才是目录自己出了问题。判断规则见[与 MetaCodes 共用的会话目录](agentcore-integration.md#与-metacodes-共用的会话目录)。

Host-only command 精确为 `metawork.workspaces.chooseAutomaticRoot`、`metawork.workspaces.resetAutomaticRoot` 和 `metawork.workspaces.retryAutomaticRoot`，payload 都只接受 `{ expectedGeneration }`。Choose 在 Application 内打开原生目录选择器，Renderer 不得提交 path、bookmark、token 或 mode；取消不产生 mutation。Reset 恢复 Native SDK `.data` 解析的 system default，Retry 只重新校验并打开已提交 root，不改写配置。三者都必须在 Product/Workspace transaction 内重新校验 generation、health、path 和 registry 冲突，结果与 Snapshot revision 遵守既有 command/resync 语义；Renderer 不做乐观路径替换。

## Task 与 Run

### 模型选择与会话恢复

`metawork.tasks.create` 必须提交非空 `modelSelection = { targetModelRef: { sourceId, modelId }, expectedSourceGeneration, expectedCatalogGeneration }`；generation 是非零 canonical decimal u64。删除 expectedExecutionGeneration、默认 expectedSelectionRevision 与 null 选择 shape。Host 校验具体来源、目录 membership、协议与 credential，建立 Task-owned 配置，不消费起始偏好作为执行 authority。

每个 Task 根对象必须发布 Host-owned `modelSelectionAvailability`，精确取 `available | catalog_loading | catalog_unavailable | task_unavailable`。Product Control 根据 Task 生命周期与各来源 Models catalog 的跨 owner 事实一次性计算；可编辑 Task 只要任一来源有 ready 候选即为 `available`，与当前意图无关。没有候选时，目录加载中或 Account 已就绪而 Metask 目录尚未建立则为 `catalog_loading`，否则为 `catalog_unavailable`。`task_unavailable` 表示 Task 历史只读、归档、删除、关闭或 Host 退出所造成的不可编辑状态。detached attachment 与 Custom Provider 来源不撤销 Task 的模型选择能力。Renderer 只消费该枚举决定菜单可编辑、暂时禁用或只读及其原因，不得再比较根 `models`、`newTaskAdmission` 与 Task 字段重建 authority。缺失、已退休或未知值属于 snapshot contract failure。

每个 Task snapshot 必须发布 `modelIntent: null | { modelRef: { sourceId, modelId }, selectionRevision, state }`。非空时 revision 为非零 canonical decimal u64；`state = committed | outcome_unknown`。前者是已保存的 Task 意图，后者是等待 canonical 读回的精确候选，不表示选择成功，也不能接纳新 Run。该字段不包含 credential、endpoint 或连接句柄，可以与实际 `binding.model`、历史 Run 和 global default 不同，也允许目标暂时离开目录。旧记录缺少可证明的完整来源时发布 null；Renderer 不猜测来源或拒绝这类合法历史。

每个 Task snapshot 必须发布 `reasoningEffort`：下一轮所用模型没有可选推理强度，或目录还没有就绪时为 null，否则是 `minimal | low | medium | high | xhigh | max` 之一，是这个 Task 下一轮使用的档位，由 Host 按 [Models 规则](product-architecture.md#21-models-aggregate-与-account-handoff)算好。它只说明当前模型；菜单里其他模型显示目录里的 `selected`，也就是换过去时开始的档位。

已有 Task 的模型选择使用 `metawork.tasks.selectModel`。它是异步 command：能马上写入历史时马上回答，历史正在写时等写完再提交并回答，从收下起最多等 10 秒，Renderer 等回答的时限比这长。payload 精确为 `{ taskId, expectedSelectionRevision, targetModelRef: { sourceId, modelId }, expectedSourceGeneration, expectedCatalogGeneration }`，结果为 `{ accepted, taskId, selectionRevision, reason }`。Task 意图为空时 expected revision 为 `"0"`，否则必须匹配当前意图；来源和目录 generation 必须非零并匹配目标 ready 来源。目标可以来自任一可用 Metask 或 Custom Provider，不依赖 global default、当前 binding、默认配置 replacement 或 attachment 是否已恢复。成功返回新的非零 selection revision 和 null reason；拒绝时 revision 为 null，reason 精确接受 `model_changed | model_selection_changed | task_unavailable | task_busy | history_busy | history_unconfirmed | approval_mode_changing | shutting_down | capacity_reached | persistence_unavailable | persistence_failed | persistence_outcome_unknown`；目标不在当前模型列表、或来源与目录 generation 已变时为 `model_selection_changed`。等满 10 秒历史仍在写为 `history_busy`；较早一次历史写入结果未知为 `history_unconfirmed`，这个 Task 正在切换审批模式为 `approval_mode_changing`，这两种不等。等待期间同一 Task 又选了一次时，前一次以 `model_changed` 结束；连接断开时以 `shutting_down` 回答，选择照常进行，结果由之后的快照给出。命令只提交无 secret 意图，不触碰当前 Run/Session，不推进 binding epoch。配置了历史存储时必须 confirmed commit；明确失败回滚原意图，结果不确定保留原 canonical witness 并通过既有历史恢复读回决定提交或回滚。Renderer 不自动重放超时或不确定的 mutation，不用本地 pending map 代替 Host 投影。尚未安装的新意图在执行前由 Host 重新解析完整配置并确保安装匹配，失败不得静默使用旧模型或 global default。

Conversation recovery 使用同一 revision 1 数据面上的 `metawork.tasks.restore`。payload 精确为 `{ taskId, expectedBindingEpoch }`，通常结果精确为 `{ accepted, taskId, attemptId, reason }`；`attemptId` 仅在 accepted 时为 canonical decimal `u64`，reason 仅在 rejected 时取 `binding_changed | task_unavailable | recovery_unavailable | capacity_reached | session_releasing | session_capacity | session_close_failed | shutting_down`。Bridge 只负责严格 decode、Task authority 与结果 encode，不读取 checkpoint、不决定 eligibility、不调用 Agent。该 command 可由用户 Retry 或发送路径内部调用；Host 可以据 canonical Product facts 选择 checkpoint restore job，或在没有 checkpoint/covered/pending history 时同步 fresh attach 空 Conversation。两者都返回 accepted attempt identity，Renderer 必须等待同一 Task 的 canonical snapshot 确认 attachment 后才能提交 `tasks.run`，不得重放历史输入。AgentCore complete 与 degraded restore 都通过同一既有 attachment/continuation shape 表示成功；degraded 的 Permission accounting 继续只由 `restorePermission` 表示，不新增 command result、Snapshot 字段或 revision。结果不确定或 Renderer timeout 时只能 resync snapshot，不能自动重放。

`tasks.create` 与 `tasks.restore` 的 Session 名额拒绝使用独立原因：`session_releasing` 表示已开始或正在关闭空闲 Session，用户稍后显式重试；`session_capacity` 表示没有可立即释放的名额；`session_close_failed` 表示仍占名额的 Task 关闭失败。仅最后一种拒绝额外且必须包含非零 canonical u64 `blockingTaskId`，其余结果禁止该字段；Renderer 使用该 Task 的安全标题或 identity 指明需要处理的对象，不误报模型配置失效或持久历史损坏。创建前的 Schedule 脱敏失败分别返回 `schedule_persistence_unavailable | schedule_persistence_failed | schedule_persistence_outcome_unknown`，均为尚未创建 Task 的明确拒绝。明确的 create 拒绝不消耗草稿，下次用户提交可重新创建；timeout/未知结果仍只允许 resync，不自动重放创建、输入或恢复。

根 `capabilities.conversationRecovery` 当前为 true。每个 Task 延续唯一 continuation 模型：`continuationAvailable` 表示现在可启动下一 Run，`continuationUnavailableReason` 精确取 `session_poisoned | closing | task_archived | session_recovery_required | session_recovery_in_progress | session_recovery_failed | persistence_unavailable | checkpoint_unavailable | execution_rebind_required | workspace_unavailable | authority_unavailable | runtime_unavailable | history_read_only | conversation_lost` 或 null，`continuationRecoveryAvailable` 表示当前 snapshot 下允许 Renderer 在普通发送的内部前置步骤提交 restore；它不产生独立的恢复按钮或卡片；历史还没有存下新共享任务的会话编号时为 false，这时 restore 会被拒绝。`conversation_lost` 表示 Host 已确定这个 Conversation 不能再继续：它只能从 checkpoint 接上，而 checkpoint 没有、文件丢失或损坏、或与历史不符；checkpoint 存储不可用、文件这次读不出、正在恢复、还有轮次等着 checkpoint，都不是它。共享 Task 能从共享副本接上，不发布它。`history_read_only` 表示该 Task 只能以忽略未知字段的方式读取，必须同时 `continuationRecoveryAvailable = false`，Host 拒绝其 Run、restore、模型与审批模式选择、重命名、归档和删除。`execution_rebind_required` 只表示当前 protocol/model authority 不能承载该 Task，不能用于表达历史 generation 与当前 generation 不等；Renderer 也不能把它解释为 Conversation 身份失败。Task lifecycle 精确取 `open | closing`，不存在 `closed`；删除用例另以 `deletionStatus = idle | deleting | failed` 表达，删除与 `archived` 独立，未归档 Task 也可以进入 `deleting` 或 `failed`；`deleting` 必须对应 `closing` lifecycle。active operation 可取 `restore`。Decoder 必须联合校验这些字段：attached 可继续态不能同时声称可恢复；required/failed 只有在精确 checkpoint recovery 或无 checkpoint 且无 included/pending history 的 fresh recovery gate 成立时才可发布 recovery available，Task/Workspace identity、Execution target readiness 与 runtime readiness 在两种模式都必须成立，Skill/MCP/Permission/projection readiness 不属于这些 gate；in-progress 必须对应 restore operation；archived/closing、普通 Run/compact 或 capability=false 时不得发布恢复前置步骤。不得新增并行的 `task.recovery` 状态对象。

每个 Run 与 Compact snapshot 必须包含 `conversationCoverage = included | excluded`。`included` 表示该 operation 属于当前 live Conversation 或最新 checkpoint 的恢复上下文，覆盖内部 pending/covered差异；`excluded` 表示它只保留在 Product history，不会出现在恢复后的 AgentCore上下文。Renderer 不得从 phase、outcome、id 或 checkpoint 状态推断此字段；excluded operation 的历史始终保留在主阅读流。excluded 的 Run 在自己的卡片下最多显示一句说明：`recovery.blocker` 非空时只说为什么不能继续，界面此刻给出「继续」时说明继续会带上什么，`forgotten` 为 true 时说明模型不记得这一轮，其余不显示。excluded 的 Compact 不显示说明，成功的也不再显示为已压缩：没有生效的只是那次压缩，之前的消息仍在对话里，没进对话的 Run 各自说明；失败和中断照常显示。`compacts` 只含 `afterRunId` 仍在 Run manifest 里的记录：编辑旧消息替换掉的轮次，其后的压缩随之不发布。这句说明不能覆盖 continuation truth，也不能把所有 unavailable reason 统一解释为“必须新建 Task”。

### Run 输出、活动与记录

Run 的 `elapsedMs` 是 nullable canonical decimal `u64` string，表示从本轮接纳起经过的单调时间，包含排队、批准等待和重试。active Run 发布 Host 在本次 Snapshot 的采样值，时钟推进不发布 revision；Renderer 只从本次 Snapshot 的本地接收时刻低频外推，reload 必须重新采样，不能从组件挂载时起算或将显示时间写回 Host。Product 在完整 terminal event-drain barrier 首次形成正式终态时用同一单调时钟冻结最终值，随 Run 历史持久化且写入后不可修改；terminal Run 的 Renderer 不再外推。时钟不可用以及字段引入前的历史记录保持 null，不用 wall-clock 时间、Snapshot 接收时间或 Tool elapsed 迁移、反推或补写。该字段不是事件活跃度、完成比例或剩余时间。

Run 的 `submittedAtUnixMs` 是 nullable canonical decimal `u64` string，表示 Product 接纳该 Run 输入时观察到的 Unix epoch 毫秒。该字段适用于 active 与 terminal Run，并随 Run 历史持久化；时钟不可用以及字段引入前的历史记录保持 null，不做迁移，不允许 Renderer 以完成时间、Snapshot 接收时间、Run 顺序、Run ID 或 `elapsedMs` 反推。非空值必须大于零且不超过 ECMAScript Date 上界 `8640000000000000`，写入后不可修改；Renderer 只进行本地化相对时间呈现，不把它解释为 Agent 开始执行、事件时间线或执行耗时。

Run 的 `instructions` 是 nullable 运行期事实，说明该 Run 实际带上了哪些用户指令（规则见 [Product 架构](product-architecture.md#29-用户指令)）：`{ global, project }`，`global = { state, truncated, reason }`，`project = { path, state, truncated, reason } | null`。`state = applied | absent | empty | unreadable | rejected | update_failed | unavailable | not_installed`；Session 未能更新时，`update_failed` 表示这一轮仍带着之前装入的这份指令，`not_installed` 表示读到了但这一轮没有带上；`reason` 只在 `unreadable` 时非空，取 `access_denied | not_regular_file | outside_workspace | not_utf8 | invalid_path | io_error`（`invalid_path` 是 Agent 不接受的路径：含控制字符、不是 UTF-8 或过长）；只有读过的文件（`applied | rejected | update_failed | not_installed`）可以 `truncated`。`global.state = unavailable` 表示没有可信 home；`project` 为 null 表示该工作目录不读项目文件（Automatic），`project.state` 不会是 `unavailable`。`path` 是该 Run 准备时实际打开的项目文件（工作目录根部的 `AGENTS.md`）的 Host 投影路径，经凭据清洗，超过 Agent 接受的长度时为 null，不按 Task 当前的根目录重新拼。该字段不持久化：当前 Host 进程之前的历史和没有经过指令准备的 Run 为 null，Renderer 不得据当前文件、设置或其他 Run 补写。

Run 的 `memory` 是 nullable 运行期事实，说明该 Run 的系统提示带了多少条记忆（规则见 [Product 架构](product-architecture.md#48-记忆存储)），精确为 `{ state: "off" }`、`{ state: "applied", global, project, omitted, reinstalled }` 或 `{ state: "unavailable", reason }`：`global`、`project` 是两个范围列出的条数，`omitted` 是因预算没列的条数，都是非负整数；`reinstalled` 表示 Session 的 profile 为这一轮重新装过；`reason = store | not_installed`。只说明带了什么，不说明模型用了什么。不持久化，当前 Host 进程之前的历史为 null。

Run 的 `finishedAtUnixMs` 是 nullable canonical decimal `u64` string，表示 Product 在完整 terminal event-drain barrier 后首次把该 Run 收口为正式终态时观察到的 Unix epoch 毫秒。非 terminal Run 必须为 null；时钟不可用以及该字段引入前的历史记录继续为 null，不允许 Renderer 以 Snapshot 接收、reload、Run 顺序或 `elapsedMs` 反推。非空值必须大于零且不超过 ECMAScript Date 上界 `8640000000000000`，随 Run 历史持久化且写入后不可修改；Renderer 只进行本地化相对时间呈现，绝不把它解释为事件时间线或执行耗时。

Run snapshot 已在 revision 1 内原地 hard cut 删除自由文本 `assistant`、`assistantRedacted`、`status`，以及 Run 顶层 `outcome/cause` 与 Task 顶层 `lastRunOutcome/cause`。每个 Run 精确发布 `execution + elapsedMs + submittedAtUnixMs + finishedAtUnixMs + instructions + memory + output + activity + terminal`：`execution = { generation, protocol, model }`，generation 是非零 canonical decimal wire integer，protocol 为合同既有封闭枚举，model 是该 Run 实际持有的无 secret model identity；它们是不可由 Task 当前 binding 或 Models 当前默认值补写的逐 Run 历史 provenance。Task 最近结果由最后一个非空 Run terminal 派生，不发布第二份摘要。

`output = { commentary, response, responseKind, provisional, redacted, provisionalRedacted }`，其中 `commentary` 是最多 256 项的有序 string array，每一项对应一个非空、已闭合的 Product commentary group；数组顺序只表达 Run 内的稳定叙事顺序，不运输时间戳、CoreEvent identity、Tool 关联或 raw event timeline。credential 清洗跨整个 canonical output 一次完成，可以使个别投影项为空，但不得改变项数或泄漏跨边界 credential。`responseKind = final | partial | null`；null 时 response 必须为空，分类后的 response 不得同时保留 provisional，terminal Run 的 provisional 必须为空。全部 commentary 项、response 与 provisional 来自同一个 Host output byte budget；provisional 只包含 open/continued buffer 中 credential-safe committed bytes，discard 后必须消失。

`activity` 是 nullable discriminated union：简单 kind 为 `queued | starting | waiting_model | thinking | writing_response | waiting_user | compacting_context | finalizing | stopping`；`executing_tools.inFlight` 为 nullable canonical decimal wire integer string，非空时必须为正数；`retrying_provider.attempt/max/delayMs` 要么全部为空、要么都是 canonical decimal wire integer string，attempt/max 为正数、delayMs 可为零且 attempt 不超过 max。`waiting_model` 表示粗粒度模型处理过程，不能解读为仅等待首 token；`thinking | writing_response` 表达 Host 在有效范围内派生的最近已知模型活动，不承诺持续的内部阶段或精确耗时；Renderer 分别本地化呈现，不自行从正文推断。`executing_tools.inFlight` 表示尚未闭合的调用尝试数，不承诺已 dispatch 或实际并发数；Host 的阶段派生规则以 [AgentCore 集成契约](agentcore-integration.md#current-activity-的依据与优先级)为准。`terminal` 精确为 `null | { outcome, cause, diagnosticDisposition, modelError, environmentFault, recordingIncomplete, feedback }`；非 terminal Run 必须具有 activity 且 terminal 为 null，terminal Run 必须没有 activity且 terminal 非空，phase 与 outcome 必须一致。`cause` 保留 Product 已知的稳定分类。`diagnosticDisposition = absent | withheld`：absent 表示 Agent/Provider 终态没有附加诊断，withheld 表示 Host 接收过非空、被截断或被 credential 清洗的附加诊断，但这些内容按安全边界只留在 Host，不进入 snapshot。该字段不证明诊断的具体类别，也不得被 Renderer 扩写成鉴权、限流、网络或配置结论。AgentCore `api_error`、`tool_error` 与 `image_input_unsupported` 分别映射为 Product `provider_failure`、`tool_failure` 与 `image_input_unsupported`，不得折叠成 `agent_failure` 或把 provider raw diagnostic 发布给 Renderer。queued、waiting_ui、stopping phase 分别只接受 queued、waiting_user、stopping activity。`environmentFault` 是必填可空对象 `{ kind, connectorNamespace, tool, code }`，只出现在 failed 的 `environment_unavailable` 上：AgentCore 环境故障熔断结束了这个 Run，`tool` 与 `code` 是它报告的原值（各至多 64 字节，`tool` 非空）。`kind = connector | working_directory | command_start | other`，由 Host 只按这两个字段判断：`tool` 是 AgentCore 的 MCP 别名 `mcp__<namespace>__<digest>` 时为 `connector`，`connectorNamespace` 为其中的 namespace，Renderer 用它查连接器显示名，查不到就显示 namespace；其余 kind 的 `connectorNamespace` 为 null。`modelError` 是必填可空对象，包含 `agentRunId`、`category`、`message`、可空 `code/type/requestId/httpStatus/retryAfterMs/source`、`retry`、`attempts`、`truncated`、`hostRedacted` 与 `hostTruncated`。文本只发布 Host credential 清洗后的值，空与 null 保持区别；容量由 Agent 接受值和跨语言 fixture 约束。Agent identity、attempts 和 retry-after 按 canonical decimal wire integer 编码，attempts 限 u32，为 0 表示输入没有发送，此时 HTTP status 必须为 null；HTTP status 为可空 u16 JSON integer。`source = metask | custom_provider | null` 冻结错误发生时的来源类别，不授予当前授权；分类和重试语义以 [AgentCore 集成契约](agentcore-integration.md#结构化模型错误)为准，Renderer 不从文本、code 或 HTTP status 再分类；历史重开恢复事实，恢复动作由当前 owner 重新校验。独立 diagnosticDisposition 不描述 modelError 的可见性。`recordingIncomplete` 是必填 boolean，表示 Host 已知部分过程或回复未完整保留，与执行 outcome 独立；true 不能推断 Core 未完成、Workspace 效果失败或最终回复一定缺失。旧字段、缺失 execution/terminal 或额外兼容 shape 一律由严格 decoder 拒绝，不归一化、不 fallback。

`feedback` 是必填对象 `{ guidance, reason, retryUnsent? }`，在同一 Run 的正文、历史分页和 manifest 中一致。`guidance` 为 `none | account_settings | model_settings | recharge | membership | review_context | revise_instruction | wait | review_changes | review_permissions | review_image_input | compact_conversation | review_connector | review_workspace`；`review_connector` 与 `review_workspace` 当且仅当 `environmentFault.kind` 分别为 `connector`、`working_directory` 时出现，其他 `environment_unavailable` 用 `none`。`reason` 是必填可空的 Product 第一方原因，取值为 `null | metask_insufficient_balance | metask_account_suspended | metask_vip_level_required | metask_concurrency_limited`，只能出现在主结果为 `failed/provider_failure` 且 `modelError.source = metask` 时；识别规则由 [Product 架构](product-architecture.md#31-产品视图与执行推进)定义，Renderer 不从 code、message 或 HTTP status 自行识别。每个 reason 只搭配一种建议：`metask_insufficient_balance` 搭配 `recharge`，`recharge` 也只随它出现；`metask_account_suspended` 搭配 `none`，因为停用原因只能到 Metask 官网查看；`metask_vip_level_required` 搭配 `membership`，`membership` 也只随它出现；`metask_concurrency_limited` 搭配 `none`；其他搭配由严格 decoder 拒绝。`recharge` 与 `membership` 不授予资格，Renderer 按当前 `AccountView.state` 决定是否提供打开对应页面的命令，Account Host 执行时重新校验。设置建议要求主结果为 `failed/provider_failure` 并有合法 `modelError`，且只指向能修好该错误的设置页：`account_settings` 只能搭配 `modelError.source = metask` 的鉴权或付款分类，`model_settings` 只能搭配 `modelError.source = custom_provider` 的鉴权分类；其他组合由严格 decoder 拒绝，新增的分类或来源不会默认带出设置建议。补充错误只作诊断，可与主结果派生的建议共存。feedback 只说明原因与专门入口，不授予任何恢复动作（#701）；旧 `offerInputPreparation` 与 `modelError.recovery` 作为额外字段拒绝。terminal 另有必填可空的 `executionLoss`，取 `resource_exhaustion | unexpected`，只在 `outcome=interrupted`、`cause=session_close` 时可非空：这一轮的执行进程丢失时执行链路对原因的判定，随该 Run 持久化，不随进程此后的状态变化，`resource_exhaustion` 只在有内存证据时出现。

每个 Run 必填可空的 `recovery`，与 `editAdmitted` 一样是 Task 范围事实，不进 manifest：null 表示此刻没有恢复动作也无需说明；`{ action: "retry", blocker: null }` 表示 Host 此刻接纳把这一轮失败的模型请求原样再发一次，`{ action: "continue", blocker: null }` 表示 Host 此刻接纳这一轮的继续，两者只出现一个；`{ action: null, blocker }` 表示 Conversation 已丢失这一轮但不能继续，blocker 取 `insertion_unknown | request_unavailable | record_unavailable`。非空要求 terminal 非空。Host 只在 Task 的 `inputAcceptance.available` 为 true 时给出继续，与普通消息的准入是同一份事实；Session 已 poison、checkpoint 不可读或尚未登录时普通消息也先被接收、在开跑时失败，继续同样如此。一次继续或重试若 Core 没有接收它的输入（开跑前停止、预算或准入被拒、executor 未接收），这一轮的卡片代表它所恢复的那一轮给出恢复，它自己不保留重发副本。Renderer 只在当前轮、连接正常且 Task 的 `activeOperation`、`approvalChange` 为 null、没有等待消息时提供恢复，不从 `modelError` 自行判断能否重试。

每个 Run 必填布尔 `contextCompacted`：true 表示 AgentCore 在这一轮里自己压缩过对话，一次或多次。它随 Run history 保存，旧历史没有记录，为 false；它不说明压缩的原因、大小和有没有摘要，这些只在日志里。

每个 Run 必填布尔 `forgotten`（#694），同样是 Task 范围事实，不进 manifest：true 表示 Conversation 已丢失这一轮，后面没有哪一轮接过它，从最新一轮也不能再继续它。它只在 `conversationCoverage = excluded` 且 `recovery` 为 null 时可以为 true。以这一轮为来源的继续正在等待、正在运行或已被 Core 接收时都是 false；继续没有被 Core 接收而它仍是最新一轮时也是 false；Task 忙碌、归档等使 `recovery` 暂时为 null 不改变它。接过它的那一轮被编辑取代后，它重新按没有人接过计算。答案改变时 Host 推进该 Run 的 `contentVersion`，已加载的历史页随之重取。Renderer 不从轮次先后、消息文字或 `recovery` 推断它。

共享任务里 AgentCore 没有收下这一轮的消息时，Run 另有 `refusedInput = { kind, returned, replacedTurnGone, goBackTo }`，其余时候没有这个字段。不共享的任务没有它：消息留在原处，可以直接编辑重发，原因见 `terminal.modelError`。`kind = message_too_long`：这条消息自己就超过模型的上下文窗口；`kind = earlier_message_too_long`：对话里已有一条这样的消息，还没有得到回答，它后面的都发不出去。两种都没有发给模型，对话、checkpoint 和共享副本不变，这一轮不给重试或继续。整段对话超过上下文、请求已经发出的失败没有这个字段。`returned` 为 true 时原文还要放回输入框：Renderer 把它放在草稿已有内容之前，确认 Host 已保存草稿后用 `metawork.tasks.deleteInput` 放掉 Host 那一份，这一轮本身留着；含密钥被遮蔽的、带 Skill 的留在对话里，附件在文字之后，用 `metawork.attachments.beginAdd` 的 `message_file` 来源逐个放回，取不回来的由草稿提示重新选择；都试过以后才放掉 Host 那一份。`goBackTo` 是要回退到的那一轮：最后一次回答之后的第一条用户消息；判断不了或不能编辑时为 null，不猜。编辑旧消息被拒时，不共享的 Task 从回退之前的 checkpoint 恢复，原来的那一轮还在；共享会话的回退别处也看得到，不写回来，`replacedTurnGone` 为 true，Renderer 说明那一轮和它后面的内容已经撤掉，不说对话没有受影响。说明和大小在 `terminal.modelError.message` 里，原样显示，不解析。

共享会话里没有这一轮、模型因此不记得它时，Run 另有 `leftConversation = rewound | not_saved`，其余时候没有这个字段。`rewound` 表示存进去过，后来被回退，在别的应用里或在这里编辑重发时；`not_saved` 表示一直没存进去，另一个应用已经接着往下写。还没存上、以后仍可能补存的一轮没有这个字段，已被后面的轮次接过或还能继续的也没有。它和 `conversationCoverage` 无关，两个取值下都可能出现；和 `forgotten` 同时出现时只显示它的原因。Task 改成只在 MetaWork 以后，只有后面有一轮存进过共享会话时才保留。答案改变时推进该 Run 的 `contentVersion`。

已结束的 Run 还有没拿到的视频或音频时，另有 `mediaJobs = { video: { making, lost, waitingForWorkspace, savedWaitingForWorkspace }, audio: { making, lost, waitingForWorkspace, savedWaitingForWorkspace } }`，其余时候没有这个字段；进行中的 Run 带它是合同错误。四个值都是非负整数、互斥计数：普通待取、没能取回、已确认根目录缺失而待取、已落盘但根目录缺失而待登记。后两种只由本次运行的目录检查结果产生，不写入历史；未知、排队和断网仍计入 `making`。它不带任务 ID、网址或原因。个数改变时推进该 Run 的 `contentVersion`，取到的文件同时出现在 `outputs`。

`compact_conversation` 对应 failed/stopped 的 `conversation_too_large` 和 failed 的 `admission_budget_unknown`。准入拒收且 Host 有原始输入时可带 `retryUnsent:true`。执行中的单项超限使用 `checkpoint_item_too_large`，轮数触顶使用 `max_turns`。已确认的本次输入拒绝可在 sendInput 回执携带 `inputSize:{measured,limit}`，两个值均为正十进制字节数字符串且 measured 大于 limit。Task 保存超限时增加 `checkpointLimitAtRun`，可空的十进制 Run ID，null 表示尚无已保存位置。

`taskIndex` 的摘要与 `taskPage.task` 均必填 `signal`，值为 `attention | running | failed | interrupted | null`。同一次冻结读取中同一 Task 的值必须一致。`latestTerminal` 保留 outcome/cause 摘要，完成未读和归档独立。Workspace 的 `signals` 聚合未归档 Task 的同一信号，`failedOrInterrupted` 合计失败和中断。

`taskIndex` 摘要必填 `archiveBlocker`（归档或恢复归档）及 `deleteBlocker`，`taskPage.task` 详情必填 `compactBlocker`。值为 `null` 时表示当次投影允许发起动作，其余值为 `busy | closing | deleting | history_read_only | no_history | unavailable`。Host 使用 Task 的动作准入和当前外部事实产生这些字段，执行命令时重新校验。Renderer 从这些字段呈现资格和原因，另保留连接及本地在途提交门禁。活动 Run 可以进入停止并删除，手动 compact 资格取 Task 的对话覆盖与操作状态，与已加载的历史页无关。

Run terminal cause `approval_mode_change` 用于显示历史上因审批模式切换而停止的 Run，`edit_and_rerun` 表示旧记录中的 Run 为编辑消息重跑让路而被停止，两者都与用户 Stop 的 `user_cancel` 区分；Core 仍只观察到一次取消。`event_payload_too_large` 表示单次执行事件超过 Host 有界接收上限；`queue_capacity_failure` 表示执行或事件队列无法继续准入。两者不代表磁盘空间不足。文件修改 observation 的 incomplete 只表示未能完整确认修改情况，不推断已保存文件损坏。

每个 Run 另精确发布 `fileChanges = null | { observation, changes }`。null 表示没有建立 typed observation，不能解释为“确认没有修改”；observation 只取 `collecting | complete | incomplete`。`changes[]` entry 精确为 `{ id, order, kind, status, displayPath, fromDisplayPath, beforeBytes, afterBytes, diffAvailable, diffComplete, redacted }`：id 是 Run 内 opaque identity，order、beforeBytes、afterBytes 是 canonical decimal `u64` string；kind 只取 `created | modified | deleted | moved`，status 只取 `applied | partial`，fromDisplayPath 只在 moved 时非空，其余安全标志均为 boolean。同一 Run 的 id 和 order 必须唯一并按 order 严格递增；同路径多次记录不得合并。该投影不运输 raw locator、absolute path、AgentCore handle、agent depth、unified diff、credential 或文件当前内容。根 capability `typedFileChanges` 为 true 时 Renderer 才可消费此字段。

每个 Task 精确发布 `context = { usage, pressure }`。usage 为 null，或 `{ usedTokens, windowTokens }`：当前对话的占用和所用模型的上下文窗口；windowTokens 大于零，usedTokens 可以大于 windowTokens。usage 取自 Core 在一轮得到答复或一次压缩改变对话后对空闲 Session 的描述；其间 Core 报告接近上限或自动压缩时，只更新 usedTokens。模型没有答复就结束的一轮、没有改变对话的压缩都不产生读数，原读数继续有效。读数随 checkpoint 保存（见 product-architecture §4.5），没有 attached Conversation 时取自已保存的 checkpoint。读数不再成立时为 null：任务选中的模型不是读数所用的模型、编辑消息回退了对话、一轮或一次压缩结束却没有新读数、自动压缩没有给出大小、checkpoint 没有读数、任务已归档。pressure 为 null，或 `{ sourceRunId, currentTokens, warningThreshold, autoCompactThreshold, blockingLimit, severity }`。所有计量使用 canonical decimal wire integer，sourceRunId 必须引用同一 Task 的 Run history；threshold 顺序、severity 与 token 数必须一致。pressure 在自动压缩、换模型、编辑消息回退，或新读数低于它的 warningThreshold 时清除。pressure 属于当前 attached Conversation，可跨同一 Session 的 Run 保留，但 Task detach/replacement/restart 后为空，且 detached Task 不得发布它。该 surface 不运输 raw CoreEvent tag、transition sequence、private reasoning、provider diagnostic 或 `file_changes`。

Run 的 `toolLog = { count, revision }` 保留工具数与工具版本，二者为十进制 u64 字符串。仅消费工具的缓存使用此版本。

`process = { revision, segments, thinkingLive? }` 描述工具和思考的顺序。`revision` 与[过程明细命令](#process-page-command)同源。过程明细、运行状态或分组边界变化时推进版本，包括用户插话和审批卡改变分组。块已截断后，单纯丢弃后续 chunk 保持当前版本。

每个 segment 是一个过程分组，即两段说明之间的一整段工作，调用再多也不拆开：明细按页读取，分组不为读取设上限。说明和用户插话划分段落；成果不划分，它们一律排在本轮回复的末尾。审批相关的分组边界来自当前需要人工决定的请求，以及没执行的已处理记录：任何来源（`user`、`reviewer`、`policy`）状态为 `denied` 或 `denied_session` 的，和状态为 `unanswered` 或 `skipped_for_input` 的。这些步骤在对话里有自己的一行，AgentCore 仍会为它们报一次失败的调用；这次调用（按 `approvalRequestId` 的同一依据认定）不属于任何分组，不计入 `tools`、`failed` 和 `lastTool`，也不单独成组，但仍计入 `toolLog.count`，并在明细中保留。旧记录认不出是哪次调用，那次调用按普通的失败计入。

| 字段 | 含义 |
| --- | --- |
| `afterOutputCount` | 此前的输出段数。旧工具缺失锚点时归入最后一段说明之后。 |
| `firstOrder`、`lastOrder` | 组内首尾条目的 Run 活动序号，均为十进制 u64 字符串。 |
| `tools` | 按首次出现顺序列出各类别的正整数计数。 |
| `completed` | 成功的数量，写法同 `tools`，按首次成功的顺序，只列非零。`read`、`write`、`edit` 按不同文件计数，其他类别按调用计数。同一个文件只算一次：读取单独算，写入和编辑合在一起，算进它在组内第一次成功改动的类别。记录里认不出文件的调用各算一个。 |
| `changedFiles` | 组内成功改过的文件 `{ kind: "write" \| "edit", path }`，按首次改动的顺序，至多 2 项。`path` 与 `fileChanges` 的 displayPath 同一写法，至多 1 KiB。超过 2 个文件，或有文件无法完整写出（认不出、超长、含已知凭据）时为空数组。非空时各类别的项数与 `completed` 相同。每个 Run 的这些 `path` 源文本合计至多 64 KiB，按分组顺序使用；放不下的分组为空数组，只由 `completed` 给出数量，不因此使快照失败。先到先得，已经给出的名字不会因为后来的分组消失。 |
| `lastTool` | 组内最后一次调用 `{ order, kind, target, connectorNamespace, state }`，state 为 `running \| completed \| failed`。纯思考组为 null。state 为 `failed` 表示这一段停在失败上。target 与 running 共用目标提取、脱敏和 1 KiB 上限，无法提取对象时为 null。`kind = mcp` 时 target 是连接器给工具起的原名（同 Tool 的 `mcpToolName`），没有记录时为 null，不退回模型使用的别名；`connectorNamespace` 同 Tool 的同名字段，其他类别恒为 null。 |
| `failed`、`unfinished`、`thinking` | 失败工具数、Run 终态时尚未完成的工具数和思考块数。运行中 unfinished 为 0。 |
| `thinkingElapsedMs` | 组内思考块时长之和，使用十进制毫秒字符串。无思考时为 `"0"`，任一块缺少时钟数据时为 null。 |
| `runningCount`、`running` | 与最新 Core 在途列表匹配的活动工具数，以及该列表中属于本组的首个工具 `{ order, kind, target, connectorNamespace, startedAtMs }`。组内没有活动工具时分别为 0 和 null。并行调用跨组时，最后一个有活动工具的组是当前组。 |

工具明细的 edit presentation 可以携带 `lineChanges = { added, removed }`，计数来自完整、可读的工具结果 diff。缺少该证据时省略计数。

工具类别为 `read | write | edit | glob | grep | bash | bash_output | kill_shell | web_search | web_fetch | view_image | generate_image | generate_video | generate_audio | deliver_file | skill | manage_mcp | scheduled_tasks | memory | mcp | other`。`manage_mcp` 表示 `ManageMcp` 对服务的管理操作，`mcp` 表示调用服务提供的工具。

当前开放的思考块携带 `thinkingLive = { order, tail, startedAtMs }`。tail 为已脱敏的 UTF-8 末尾窗口，至多 8 KiB。同一待定段或续写中的文字尚未归类时，思考锚定在已提交的说明之后、最终正文之前。final 之后实际发生的组保留在正文之后。呈现方式见 [UI 设计规范](ui-design.md#72-agent-对话渲染机制)。

taskPage 与 historyPage 中的 Run 另精确发布 `fileReferences = { links, linksComplete }`，条目与 Tool `fileRefs[]` 同形：`links` 是带 displayPath 的引用，从最新记录起按 displayPath 去重，最新在前；显示路径含已知凭据的引用不进入 `links`，因为隐藏凭据后两条不同路径可能读起来一样；源文本合计至多 256 KiB，有路径因此被略去时 `linksComplete = false`。正文中的文件链接只从 `fileReferences` 解析，不等待 Tool 页；成果的位置由 `outputs` 给出。

Tool 的 `approvalRequestId` 必填且 nullable，指向这次调用请求批准的那条 `uiHistory` 记录（其 `requestId`），不论放行还是没执行；只用于显示，不参与授权。对应关系只取自 AgentCore 权限请求里的 `tool_call_id`：Host 用它认出上报的那次调用，并把那次调用的序号存进这条记录，重启后仍然成立。没有问过的调用为 null。[迁移 0040](product-architecture.md#43-workbench-历史存储) 以前写下的记录没有序号，Host 不推断，对应的调用也为 null。

Tool 的 `bash` 必填且 nullable，只由 Host 为精确 `Bash` identifier 投影：`{ command: string | null, description: string | null, result: null | { exitCode: i32, stdout: string, stderr: string, stdoutIncomplete: boolean, stderrIncomplete: boolean } }`。description 依附已解析的 command；运行中的 Tool 或截断的原始 content 不得提供 result，截断的 input 不得提供 command。未知、超出解析预算或不完整的 envelope 保留原始安全证据而不猜测可读字段；解码后的文本仍受 credential 清洗。DTO 不改变 Tool state、Run activity、terminal、fileRefs 或持久化格式。

Tool 另必填 `presentation` 与 `errorDetail`。`presentation` 为 null，或仅由 Host 按精确 built-in identifier 投影的 discriminated union：`read { target, offset, limit }`、`write|edit|skill { target }`、`glob { pattern, scope }`、`grep { pattern, scope, include }`、`bash_output { jobId, result }`、`kill_shell { jobId }`、`web_search { query }`、`web_fetch { url, prompt, result }`、`scheduled_tasks { action, paused, result }`（仅 `ManageScheduledTasks`；`result` 为 Host 的结果原文字符串，Renderer 按工具合同的结果形状解码，失败调用取 AgentCore 错误 envelope 里的原文）、`memory { action, result }`（仅 `ManageMemory`；`action = list | view | save | update | delete`，`result` 同上，是 Host 的结果原文；写入的结果带存储写下的内容，`update` 另带 `previous`，卡片只读结果，不读调用参数）；nullable 数字以 canonical decimal `u64` string 发布。`bash_output.result` 精确包含闭合 status `running | exited | killed`、stdout/stderr 与各自 incomplete 标志；`web_fetch.result` 精确包含 url、nullable bytes 与正文。截断 input 不得携带 presentation，运行中或截断 content 不得携带 result。解析失败保持 presentation null，由安全原始字段兜底，不在 Renderer 猜测。`errorDetail` 为 nullable string，只允许 failed Tool，由 Host 从已知错误 envelope 提取并再次 credential 清洗；无法解释时保持 null。上述字段不进入持久化格式，也不建立第二套 Tool identity 或 executor。

`Skill` 的 `running.target`、`lastTool.target` 和 `presentation.target` 均取自本次调用输入的 `name`，不包含 `values`，也不依赖当前技能目录。无法取得调用名时，前两项和 `presentation` 均为 null。

Tool 的 `name` 是模型调用时用的名称；调用连接器的工具时它是 AgentCore 生成的别名，不供显示。Tool 另必填 nullable `mcpToolName` 与 `connectorNamespace`：`mcpToolName` 是连接器给这个工具起的原名，由 Product 按 `tool_call_id` 从该次调用的 `permission_provenance` 取得，随 Run 历史持久化，UTF-8 至多 256 字节，并经 credential 清洗；以前的记录和没有该事件的调用为 null，不从别名猜测。`connectorNamespace` 是别名里的连接器命名空间，由 Host 从 `name` 得出，不持久化；内置与 Host 工具的两项均为 null。显示名由 Renderer 用这两项和 `context.mcpConnectors` 组成，见 [UI 设计规范](ui-design.md#72-agent-对话渲染机制)。

`output`、`activity`、`toolLog`、`process`、`fileReferences`、过程明细页与 `context` 只定义 Renderer 可消费的产品事实和 fail-closed 边界，不规定最终组件、布局、展开策略或更新节奏。当前 Agent 对话的 owner 链、Run exchange 槽位与 active→terminal 呈现收口由 [UI 设计规范](ui-design.md#72-agent-对话渲染机制)定义；wire 字段存在、scripted Provider vertical 或静态 DOM 通过都不能替代真实 Provider cadence 与长任务阅读体验的独立验收。后续纯呈现调整仍可在不改变 revision 1 wire 语义的前提下进行。

每个 Run 另精确发布必需的 `outputs` 数组，每项为 `{ id, displayPath, kind, anchor, sizeBytes, contentVersion, redacted }`，对监测到本轮期间内容变化、且本轮没有再次出现的成果追加 `updated: true`，对当前可以打开的成果追加 `open: "browser" | "default_app"`。无论成果由模型呈现、Host 生成还是用户加入，都是这一种形状，wire 不携带来路：输出相关的合同类型中不得出现 `generated` 字段，Renderer 只按 `kind` 与 `anchor` 呈现。`kind` 为 `"image" | "video" | "audio" | "file"`，是 Host 按内容判断的类型；`anchor` 为 `{ afterOutputCount, presentationOrder }`，语义同消息锚点，表示成果在本轮回复中的位置。`kind`、`anchor`、`sizeBytes` 可为 null，只出现在历史中的旧记录上：`kind` 为 null 时必有 `sizeBytes`，`sizeBytes` 为 null 时 `kind` 必为图片或视频；`anchor` 为 null 表示回复末尾。`open` 与 `metawork.files.action` 的 `open` 在 Host 用同一处判定：路径已隐藏、类型不在名单、平台没有对应能力、工作区身份不再精确或正在关闭时省略。单轮自己的成果至多 128 项（64 个呈现或加入的不同文件，另加生成工具保存的图片与视频合计 64 个），更新可以另行列出会话中其他 Run 的成果，这些项没有 `anchor`。id 是非零、32 位小写十六进制的 opaque Task 成果身份，同一路径在会话中只有一个身份，同一 Run 内只发布一次；sizeBytes 是该轮结束时读到的大小（读不到时为该轮最后一次出现时的大小），可为零的 canonical decimal `u64` string。contentVersion 是 sizeBytes 所述那份内容的版本，为 16 位小写十六进制；没有 sizeBytes 或 redacted 为 true 时为 null，其余必有。它是 opaque 值，内容变了就变，内容没变（包括原样再次出现）就不变；Renderer 只用它判断缩略图、封面、音频和文件描述要不要重新读取，不以大小或位置推断。某一轮的 `outputs` 是该轮留下的事实，后来的轮次改了文件也不变；文件却只有一份，所以回复里的成果按 `conversationOutputs` 里同一 `id` 的值判断。它不是权限依据，也不能用来校验文件。displayPath 只包含用于展示及下述普通指令引用的相对文本，必须是容量不超过 512 UTF-8 bytes 的 Workspace 相对路径，不能包含路径逃逸、绝对路径或控制字符；redacted 为 true 时必须为空。Host 还须在投影时防御性检查已知 credential，不能因旧 redacted flag 不一致而泄露路径。除 contentVersion 外，协议不运输 locator authority、摘要或组件路径，Renderer 不从 Tool 文本构建成果。`capabilities.typedOutputs` 表示可信交付记录的呈现能力；记录不证明当前文件可用，文件操作须按自己的 Host 授权与文件校验收口。该字段与严格 decoder、scoped/history Run projection 和 fixture 在 revision 1 原位同步替换，不接纳缺失字段的旧 wire。

非空时 Task 投影追加 `conversationOutputs`。每项为 Run 成果的同一形状加 `runId`，由该路径首个可见记录的 Run 提供 action scope，覆盖未加载正文的历史轮次。`id`、`anchor` 和顺序同样取首个可见记录；`kind` 取该路径最后一个可见记录，也是“检查文件”比对的那一条；`sizeBytes` 与 `contentVersion` 一起取最后一个可见 Run 留下的内容，包括只被改动、没有再次出现的更新。同一路径只出现一次，所以 `id` 与非脱敏的 `displayPath` 都唯一。顺序按 Run，同一 Run 内按记录顺序。脱敏规则相同：`displayPath` 为空且不带 `open`。

### 输入、停止与上下文整理

Renderer 的 Slash Resolver 只在 Composer 首 token 处理 `/` 手势。单一 Command registry 当前只由 `App` action controller 复用既有 New task 动作；Command 原文在 Renderer 消费，不产生 Run。Skill 候选来自当前 Workspace catalog projection，未选工作目录的新任务草稿使用顶层 personal catalog projection。选择后形成带稳定 identity、pinned revision 与 positional arguments 的 tagged draft，经 `tasks.sendInput` 提交。Command/Skill 同名时裸名称归 Command，Skill 使用 `/skill:name`；Renderer 不读取 Skill body、物理路径或 policy。

`metawork.tasks.run` 的 multimodal input 精确为 `{ kind: "multimodal", text, attachmentTokens, skill }`。`text` 是 string，允许为空；`attachmentTokens` 必须为非空、有界、无重复的 string array；`skill` 必填，为 `null` 或精确的 `{ skillId, catalogRevision, selectionRevision }`，表示用户为这条消息选择的 Skill，不带参数，`skillId` 与 `catalogRevision` 非空，`selectionRevision` 是 wire id。非空 text 成为第一个 Agent part，后续 part 按 token 数组顺序；text 是用户消息，不是 Skill 参数。Skill 变体的平铺字段不能出现在 multimodal 上，混合或缺键 fail closed。所选 Skill 按 Skill input 相同的 revision pair 与 concrete identity 校验，Product 以该轮的 Host context 交给 Agent，不进入 Run 的 part。Bridge 只校验 wire 与 grant authority，Product 决定 Task/Session admission和 token 的 borrow/consume transaction。图片与文件 token 均可随空 `text` 提交。接纳后 Product 将原件保存在 Task 本地存储，非图片文件作为独立有界原件引用 text part 发送，图片为符合预算的原格式字节或派生 PNG，加原件引用；历史 metadata 仍描述用户原文件。Run 接纳后即使 history save、enqueue、transport 或 Agent terminal 失败也不得恢复或自动重放。

Run snapshot 的 `input` 对 multimodal 精确发布 `{ kind, text, attachments, skill, redacted }`；`skill` 为 `null` 或精确的 `{ skillId, catalogRevision, invocationName, displayName }`，即 Skill input 投影去掉 `argumentValues`。`text` 为 nullable string；`attachments[]` 是严格 tagged union：图片精确为 `{ kind: "image", format, displayName, sizeBytes, redacted }`，非图片文件精确为 `{ kind: "file", displayName, sizeBytes, redacted }`。可选 `canReference: true` 表示该记录具备可验证的原件身份，`referenced: true` 表示该条来自一次引用；图片另带布尔值 `media` 表示可否预览。顺序与已接纳 input 一致。附件输入的 Snapshot 与 persistence 不含 token、路径、文件原件正文、raw bytes、Base64、digest 或 provider wire；按需读取产生的 Tool 记录遵守既有有界投影与脱敏合同。旧 history record 没有 attachment 字段时只解释为 text/skill 旧 Run，不从正文或文件引用猜测附件。

消息引用的内容是独立的 `quotes`，不在正文里。`tasks.run`、`tasks.sendInput` 与 `tasks.editInput` 的 text、skill、multimodal 三种 input 都可以带它：1–8 段，每段精确为 `{ source, text }`，`source` 取 `assistant | user | inbox`，`text` 是不全为空白的纯文字。没有引用时不带这个键；空数组、null、多余的键和未知来源按 payload 错误拒绝。只有引用、没有文字的 text input 以 `missing_instruction` 拒绝。Run snapshot 的三种 `input` 与 `additionalInputs[]` 按同一形状发布 `quotes`，同样只在有引用时出现；由几条插入消息合并成的 Run 带它们的全部引用，可以超过 8 段。manifest 摘录和搜索只取正文；给模型看的合成文字由 Product 生成，不进入任何投影。

重试的 Run（#701）`input` 精确为 `{ kind: "retry" }`：没有用户消息，不带文字、附件或 `redacted`，也不能作为 `tasks.run`、`tasks.sendInput` 或 `tasks.editInput` 的输入。

当前 `metawork.tasks.run` 使用 `input.kind = text | skill | multimodal` 的唯一 tagged payload，旧 `prompt` 不兼容；Skill input 精确为 `{ kind, skillId, catalogRevision, selectionRevision, argumentValues }`，multimodal 精确遵守上节 token 合同。`tasks.create` 必须携带 `workspace = { kind: "automatic" } | { kind: "manual", workspaceId, expectedWorkspaceEpoch, ensureProjectEntry? }`、必填非空 `modelSelection`、nullable `expectedSkillCatalogRevision`、nullable `expectedSkillSelectionRevision` 和 `approvalMode = manual | auto_review | full_access`；Text 与不带 Skill 的 multimodal 的两个 Skill revision 均为 `null`，Skill 与带 Skill 的 multimodal 两者均非空，混合状态 fail closed。Manual 创建用 Workspace catalog 校验版本对，Automatic 创建用 personal catalog 校验。Automatic Task 接纳首条消息前可用相同的 personal 版本对通过 `tasks.sendInput` 提交已选 Skill，执行仍须通过该 Task 的 Workspace 准备。create result 与 Task snapshot 都必须包含 `mcpAuthority = { kind: "ready", selection: "selected" | "none" } | { kind: "unavailable", selection: null } | null`，null 表示本进程内尚无该事实：创建时打开的 Session 当时就有；没有 Session，或 Session 由恢复打开而还没有 Run 准入过 MCP 时为 null。因此共享会话的 Task 创建成功时该字段为 null，它到第一条消息才打开 Session；`handoff` 返回重启前建立的 Task 时也可以是 null。Host 不用 unavailable 或 ready 代替未知，Renderer 不因 null 判定创建失败。失败 create result 的该字段为 null。`metawork.tasks.run` 不打开 Session：Task 还没有 Session 时，例如刚创建的共享会话 Task，以 `task_unavailable` 拒绝；Composer 用 `metawork.tasks.sendInput` 发送，由 Host 先打开 Session。`metawork.tasks.run` 在连接器替换失败且无法安全开始本轮时以 `mcp_update_failed` 拒绝。它只描述最近一次创建或 Run 准入替换后的 MCP authority，不包含 server/tool/credential，不授权 Renderer 推断当前 MCP 连接状态。Bridge 与 Product Control 直接使用同一组 `manual | automatic` admission 语义；混合、缺字段或未知 kind/mode 的 payload 一律 fail closed。不存在 `workspaces.select` 命令或 Snapshot 级 selected Workspace；Manual 选择和模型 override 只属于 Renderer New task draft，真正的 Workspace epoch/authorization/recent order 与模型 authority 在 `tasks.create` 事务中校验和提交。`automaticWorkspaces` 只声明新 Automatic Workspace 的分配能力；capability 不可用时，已恢复的 Automatic Workspace 与 owning Task 历史仍可出现在 snapshot 中。Skill 没有 `runSkill` 第二入口。Workspace/Task catalog、typed Run history 和 Skill terminal cause 只从 Product Control snapshot 发布；显式 catalog refresh 也只通过 Bridge 调用 Product Control transaction，Bridge 不持有 catalog lease、不解析 slash、不读取 Skill body。

交互 Task 的自动 Skill 准备与 Automatic Task 初始准备复用 `tasks[].skillCatalog.availability = loading | ready | degraded | unavailable`，不新增平行 Task 状态对象。`tasks.run` 在 loading 时返回未接纳的 `catalog_loading`，不消费附件 token 或建立 Run。普通 Composer 通过 `tasks.sendInput` 一次交付输入，Host 在其接收后推进自动准备；公开 `tasks.run` 保持同步 Run 接纳语义，未准备好时返回既有未接纳原因，不消费附件或伪造 Run。Renderer 不编排等待后重放命令。初始准备 unavailable 不阻止普通 Text/文件引用 Run；它不等同于启用某个 Skill，也不改变 Conversation restore eligibility。

Skill catalog 的每个候选必填 `skillPolicyKey`，来自 Core 的逻辑策略身份；它不是执行授权，也不允许 Renderer 按同名来源猜测替代项。Host 接收显式 Skill 输入时校验 concrete identity 与双 revision 后捕获逻辑选择，后续准备重新核验当前 winner、启用状态和参数。发送 payload 与历史格式保持不变。

`metawork.tasks.sendInput` 是普通 Composer 新输入的发送入口，payload 精确为 `{ operationId, taskId, input, delivery }`，input 复用 text、skill 与 multimodal tagged union。`delivery` 是用户选的投递意图，取 `next_run | current_run`：`next_run` 是默认发送，Run 运行中时消息排队等下一轮；`current_run` 等于同一命令里先接收、再对这条消息做一次 `tasks.insertInput`，插入不成立时消息照常排队，发送结果不因此改变。Renderer 不提供 binding epoch、idle/Run 目标，也不编排 Skill 准备或恢复。Host 校验当前窗口、连接 generation、Task/Workspace authority、内容、附件 grant 和真实容量；Task 在主线程取得唯一 owned payload 与安全展示预留后接收，执行启动、readiness、停止或收尾阶段不能成为普通有效消息的接收拒绝理由。已有公共 `tasks.run` 保留显式新 Run 语义，不能越过更早待处理输入。

`metawork.tasks.editInput` 精确接收 `{ operationId, taskId, runId, input }`，input 复用 text 与 multimodal tagged payload，不接受 skill，multimodal 的 `skill` 必须为 `null`；Renderer 不发送 Conversation position，位置由 Host 从该 Run 的记录读取。Host 校验窗口、连接 generation、Task/Workspace authority、内容与附件 grant，并要求 Task 没有活跃操作或审批模式变更。忙碌时用既有 `task_busy` 拒绝。接纳后，这条消息记住被编辑的 Run，在 Core 空闲时通过普通输入队列回退并启动自己的 Run。返回普通发送接收结果；预期拒绝沿用既有 `sendInputReason`，并新增 `rewind_compacted`（该段对话已被压缩摘要，无法再替换）、`rewind_position_rejected`（Host 未能在对话中定位该消息，属于缺陷，对话未改动）、`edit_continued_elsewhere`（它的位置或之后有别处写的内容，或它已不在共享会话里，对话未改动；接纳之后才查出来的，按下文“没有发出的消息”放回输入框）、`rewind_failed`（Core 没有确认回退，对话可能已经变短；Renderer 不说对话没有改动）与 `edit_and_rerun`（已被 Core 采纳进该轮的插话因这次编辑退出对话，原文保留可重发；该轮本身随回退落地而不再出现，所以这条原因只在回退最终没有发生时可见）。该命令不接收原文位置、checkpoint 或 Core 侧内容。每个 Run snapshot 的 `editAdmitted` 表示该 Run 可作为编辑回退目标。Renderer 同时要求当前 Task 的 `activeOperation` 和 `approvalChange` 均为 null，因此加载过的历史页可随 Task 状态更新编辑入口。被编辑后的消息取代的 Run 不出现在任何投影里：`taskPage.runs`、`historyPage.runs` 与 `runManifest` 都不包含它，`nextBeforeRunId` 与每页数量按仍然可见的轮次计数，指向它的面板 tab 因此按既有的 manifest 规则关闭；Renderer 不需要也拿不到任何「已被取代」标记。编辑被接纳时排队中尚未执行的消息逐条转为 `cancelled`，展示位置取回退后保留下来的最后一轮之后，各保留一次重发，Renderer 不把它们的文本放回草稿。

`metawork.tasks.insertInput` 精确接收 `{ taskId, operationId }`，请求把这条排队的消息插入当时正在运行的那一轮，返回 `{ taskId, operationId, accepted, reason }`。accepted 只表示意图已记下，插入在该轮就绪时由 Host 完成，已就绪时在同一命令里完成；之后是否插入、插在哪里取 Snapshot。reason 在 accepted=true 时为 null，否则取等待记录 `queue.insertBlocker` 的同一组值（`not_waiting | rewind | unsupported_input | no_run | skill_run | run_finishing | run_stopping | capacity_reached`）或 `task_unavailable`；重复请求同一轮无副作用。`metawork.tasks.interruptWithInput` 精确接收 `{ taskId, runId, operationId }`，用于「停止本轮并发送」：停止 `runId` 指明的 Run，并把这条排队的消息移到队首，返回 `{ taskId, operationId, accepted, reason }`。`runId` 是用户看到的那一轮；正在运行的不是它时以 `run_changed` 拒绝，不停止别的 Run。reason 在 accepted=true 时为 null，否则为 `run_changed`、`history_unconfirmed`、`queue.insertBlocker` 的同一组值或 `task_unavailable`，拒绝时队列不变；`history_unconfirmed` 表示较早一次历史写入结果未知（Snapshot 的 `taskHistoryPersistenceHealth` 为 `outcome_unknown`），确认前没有消息能开跑，所以不停止正在运行的 Run；`unsupported_input`、`skill_run` 与 `capacity_reached` 只限制插入，不会以它们拒绝，Renderer 也据此决定按钮是否可用。accepted 只表示停止已请求，这条何时开跑取 Snapshot。`metawork.tasks.withdrawInput` 精确接收 `{ taskId, operationId }`，把还在队列里的消息整条移出（队列行的删除），不留记录，返回 `{ taskId, operationId, withdrawn, reason }`；reason 在 withdrawn=true 时为 null，否则为 `not_waiting`（已开跑、已插入、已失败、已停止或已撤回）、`starting`（它触发的 Session 恢复正在进行）或 `task_unavailable`。已交给 Core 的消息无法撤回。`metawork.tasks.stopInput` 精确接收 `{ taskId, operationId }`，用于取回编辑：把还在队列里的消息标为 `cancelled` 留在记录里，展示位置取当时对话末尾，在共享重发额度内保留副本，返回 `{ taskId, operationId, stopped, reason }`，reason 与撤回相同。编辑只在输入框为空时提供，Host 停止后才放进输入框，草稿确认写入 Host 后才用 `deleteInput` 删除这条已停止的记录，草稿没写入时保留它；被拒时不改草稿。回执期间输入框有了新内容时，Renderer 不合并、不发送，这条消息作为已停止的消息留在对话里。回复丢失时 Renderer 刷新快照，按 operationId 查这条记录：状态为 `cancelled` 即已停止，其余情况只提示结果未确认，不从找不到记录推断结果。`metawork.tasks.deleteInput` 精确接收 `{ taskId, operationId }`，把一条 `cancelled` 的消息连同它保留的重发副本和附件原件整条移出记录，返回 `{ taskId, operationId, deleted, reason }`；reason 在 deleted=true 时为 null，否则为 `not_stopped` 或 `task_unavailable`。

`metawork.tasks.retryInput` 精确接收 `{ taskId, originalOperationId, operationId }`。Host 只以该 Task 的未执行失败或已停止提交及其进程内保留输入为源，返回普通发送接收结果。原提交已转交时返回已接收的新 `operationId`；响应未知时按操作 ID 查回既有快照回执。`metawork.tasks.discardInputRetry` 精确接收 `{ taskId, originalOperationId }`，返回 `{ discarded }`。这两个命令只接收身份，不接收原文、附件路径或 grant。失败或已停止的提交可选 `retryAvailable: true`，仅表示 Host 持有可重发输入，重启或淘汰后省略。

`metawork.tasks.recover` 精确接收 `{ operationId, taskId, sourceRunId, action, text }`（#701），`action` 取 `retry | continue`：`continue` 的 `text` 是用户看到的那条消息（界面语言，1–1024 字节，非空白），`retry` 不发消息，`text` 必须为 null；返回普通发送接收结果。Host 在接纳时用投影同一个判断重新确认来源这一轮此刻给出的就是这个动作，否则以 `continue_unavailable` 拒绝，不换成另一个动作；同一来源已有等待中的恢复，或已有恢复该来源、Core 已接收或仍在执行的 Run 时，同一动作返回那次的 `operationId`，不另开一轮，另一动作拒绝。回复丢失时 Renderer 按这次的 `operationId` 查回执，未确认前保留这个 `operationId`，再次点击沿用它，不自动重发。Host 自己决定继续是普通消息还是带恢复说明，Renderer 不发送也拿不到说明。`metawork.execution.restart` 精确接收 `{}`，返回 `{ outcome }`，取 `resumed | not_held | shutting_down`：它只让下一次请求可以再拉起执行进程，不启动进程、不继续任何 Task。

Task 的可选 `modelInputBlocker` 由 Host 给出当前 Metask 模型准入阻塞原因。Metask 目录加载中以 `models_catalog_loading` 等待，不代表提交已失败；Account 已就绪而 Host 还没有随之建立 Metask 目录的那一刻同样如此，不报需要登录。`metask_authorization_recovering` 也不代表失败：它表示 token 已过期、Account 正在续期，或启动后正在确认登录，消息只等待这一次的结果。那次以可重试的失败结束时，等待的消息以 `metask_connection_unavailable` 失败；进入 `signed_out` 时，以 `metask_authorization_required` 失败。`metask_connection_unavailable` 作为阻塞原因时，表示 Account 读不到墙钟，没有可等的结果。这几个原因只在本进程内有效。现有 `metawork.models.refreshCatalog` 可由旧任务的目录失败提示调用，完成后等待 canonical view。

Task 可选 `sessionCloseRetryAvailable: true` 表示当前关闭失败允许显式重试。`metawork.tasks.retrySessionClose` 精确接收 `{ taskId, expectedBindingEpoch }`，返回 `{ accepted }`。Host 复核同一 Task、binding 与关闭资格；接收只表示关闭重试已请求，结果由后续 Task 投影确认。

operationId 为 1–64 字节可打印 ASCII identity，只关联单次提交，不是重试 key，不得含凭据。result 精确为 `{ taskId, operationId, outcome, reason }`：`accepted` 表示 Task 已取得消息所有权，reason=null；`rejected` 的 reason 非空，不承诺实际 Run identity。接收后投递失败不反向改判未接收。内部 SDK receipt 的 accepted/adopted/unknown 继续保存在执行记录。接收前失败不能部分消费附件；接收后的断连不取消 Task 意图。

交互式 Task 的 `taskPage.turnStart` 必填且可为 null；非 null 时精确包含 `state`（`reading | question | returned | notice`）、可空 `operationId`、canonical decimal `revision`、`projectUnreadable`、`referencesUnresolved`、`previousUnreturned`、可空 `projectReason` 与 `globalReason`、`skillSkipped`。原因只取 `access_denied | not_regular_file | outside_workspace | not_utf8 | invalid_path | io_error`。它是当前 Task 的进程内开轮事实，不写历史；reading/question 对应当前队首，returned 可保留到 Renderer 取回原文，notice 说明最近一轮实际没带上的内容。超过一秒才发布 reading，确定缺失的工作目录引用发布 returned。`metawork.tasks.answerTurnStart` 仅允许 `zero://app`，精确接收 `{ taskId, operationId, revision, answer }`，三个 identity 均须为当前投影对应值，answer 为 `retry | continue_without`。结果精确为 `{ taskId, operationId, answered, reason }`，成功时 reason 为 null，过期时 answered=false、reason=stale；Host 在回答前复核 Task、工作目录和模型代次。取消仍使用 `stopInput`：在这张卡片上，Renderer 把停止的原文放到已有草稿之前，草稿确认保存后才 `deleteInput`；不能合并时停止记录和现有草稿都保留。未答的问题重开后不恢复为卡片，等待记录沿既有恢复规则变为 interrupted，不自动发送。Host 与 Renderer 按本合同从同一应用包原子发布。

Task Snapshot 必填 `inputReady`、`inputAcceptance:{ available, reason }` 和 `inputSubmissions`。inputReady 只展示当前 Run readiness；inputAcceptance 只表达真实接收资格，available 当且仅当 reason=null。等待记录通常精确为 `{ submission, input, state, reason, queue }`；发送触发内部恢复时，名额失败也使用 `session_releasing | session_capacity | session_close_failed`，仅 `state=failed` 且 `reason=session_close_failed` 的记录额外且必须携带非零 canonical u64 `blockingTaskId`，其余记录禁止该字段。Task 自己的 Session 没有按时关闭完，等它的消息也以 `session_releasing` 失败。该 identity 与 reason 一样仅存在于运行时，Renderer 指明阻塞 Task 并保留显式重试语义。state=`waiting | failed | cancelled | interrupted`；waiting 和 interrupted 的 reason=null。重试命令的记录 `input` 为 `{ kind: "retry" }`，不能插入、取回编辑或重发，也不写历史，重启后不出现。具体失败原因只在进程内发布，不写历史；上一轮没有正常结束时排着的消息以 `previous_run_ended` 失败，并带 `retryAvailable`；共享会话在消息发出前被另一个应用续写时以 `conversation_moved_on` 失败，打不开或被占用时以 `shared_conversation_unavailable` 失败，接纳之后才查出不能替换原消息的编辑以 `edit_continued_elsewhere` 失败，所选的模型或推理强度没换成时等着开跑的消息以 `model_not_changed` 失败，其中的编辑以 `edit_model_not_changed` 失败，都同样带 `retryAvailable`；用户停止的排队消息为 `cancelled`，在重发额度内同样带 `retryAvailable`。重启后安全等待记录显示 interrupted，不恢复原文或执行。`queue` 只在消息还在队列里（state=waiting 且不是编辑重跑）时非 null，精确为 `{ phase, insertBlocker, insertNotice }`：phase 为 `queued | inserting | starting`，inserting 表示用户已请求插入当前这一轮、尚未插入，starting 表示它触发的 Session 恢复正在进行、不能撤回；insertBlocker 为 null 或此刻请求插入会被拒的原因（与 `tasks.insertInput` 同源）；insertNotice 为 null 或 `combined_input_too_large | checkpoint_budget_required | resource_limit`，说明上次请求的插入因该轮放不下没能进行，只在 phase=queued 时可非 null。数量由 Product Limits 配置且最多 64，使用有界共享原文/文件及安全投影预算，不建立 durable outbox。

`submission` 精确为 `{ operationId, receivedAtUnixMs, anchorRunId, afterOutputCount, presentationOrder }`。时间和 anchor 为 nullable canonical u64 string，anchor 非零；afterOutputCount 为不超过输出槽位上限的非负整数。presentationOrder 为必填 nullable 非零 canonical u64 string，null 只表示旧历史；新消息接收时取 Task 范围展示序号，与可信图片接纳共用顺序，采纳及转入不改写。排着的消息在离开队列时重新取序号与 anchor：开新一轮的根输入 anchor 为 null、显示在该轮开头，插入的消息取插入那一刻的位置，失败或停止的取当时对话末尾；排着的消息不显示在对话里。它记录原接收时间和展示位置；尚无 Run 的后继等待消息在首个根输入正式准入时，将空 anchor 解析为该 Run 的首个输出前位置，保持点击顺序。每个 Run 根输入和 additional input 都有必填 nullable submission，旧历史允许 null。消息转入执行记录时保持同一 submission，并从等待投影移除；同一 operation 不能同时发布为等待记录和执行输入，不重复生成气泡。Task 级单槽 sendInputResult 不再发布。

每个 Run 的 `additionalInputs` 最多 64 项，精确为 `{ id, afterOutputCount, operationId, submission, text, redacted, sequence, adoptedTurn, order, state, transferredToRunId, continuationReason }` 与可选 `quotes`、`retryAvailable`。id 为 Run 内递增 u64；afterOutputCount 表示投递时前方 canonical 输出槽位数，不从采纳事件补造。sequence 为 nullable 1–64 integer；state=`pending | adopted | unadopted | unknown | continuing | transferred`，adopted/unadopted/continuing/transferred 必有 sequence。adoptedTurn 与 order 同空或同非空，非空仅允许 adopted，分别为非零 u32 和 u64。transferredToRunId 非空当且仅当 transferred，须指向同 Task 更后的真实 Run；该 Run 可能已被编辑重发取代而不在 manifest 中；continuing/transferred 只属于正常 completed 来源。continuationReason 仅 unadopted 可非空，且只在内存展示。可选 `retryAvailable: true` 只在 state=unadopted 且 continuationReason 非空时出现，表示 Host 仍持有该批原文可供一次显式重发，重启或淘汰后省略；重发与放弃复用 `metawork.tasks.retryInput` 与 `metawork.tasks.discardInputRetry`。安全历史不能成为执行来源。

同一来源窗口和 connection generation 内，Bridge 按 Renderer 发起顺序进入 Host 主线程接收事务。Renderer 可在 A 响应前发起 B、C；响应完成顺序不影响 A、B、C 的接收顺序。该保证不扩大到跨窗口或跨连接；真实注册 Dispatcher 接收路径与桌面 transport 共同验证。Renderer 按 operationId 对账所有等待/Run 输入，receipt observed 只证明接收，不证明当前范围有可展示记录；只有安全 canonical 正文与展示位置接管后才能释放唯一消息展示项，范围不足由有界读取补齐。查不到记录不证明未接收；回执未知只刷新，不自动重发、转投或跨重连补发。每次点击立即将本次提交与当前草稿分离，旧响应不能清除较新草稿。首次创建期间有界保留明确点击的提交，共享一个 create 请求，取得身份后按点击顺序交付，不等上一发送回执。创建失败或未知不自动重建，旧 generation 不产生新效果。

`tasks.run` 精确返回 `{ accepted, taskId, runId, reason }`，保留显式新 Run 准入语义；待处理消息或 continuing 预留阻止其抢先。正常未采纳后缀仍由 Task 复用原有一次接续，compact/restore 与实际 Run 继续遵守 Session/worker/checkpoint 门禁。

`metawork.tasks.stop` payload 精确为 `{ taskId }`，返回 `{ taskId, stopRequested:true }`。Host 把此刻每条排队的消息逐条留在记录里标为 cancelled，在重发额度内各保留一次重发，不放回草稿；编辑重跑的消息照旧取消。Task 在同一次主线程处理里取消当时已有等待项/接续，并停止当时实际 operation（含准备），之后接收的消息不受迟到停止终态追溯取消。ack 只表示请求已处理，最终执行状态取 Snapshot。创建期间 Stop 取消之前尚未交付的本地提交；真实 Task 已创建则保留该对象，后来的发送属于新意图。

`metawork.tasks.cancel` 保留 `{ taskId, runId }` 和 `{ taskId, runId, cancelRequested:true }` 的指定 Run 合同：来源 terminal 但仍有接续时可取消该预留，目标已接纳后旧 Run cancel 不影响后续 Run。Composer Stop 使用 Task stop，不拼接多条底层命令。具体 execution failure reason 枚举复用 Task typed `SendInputReason`，接收原因不包含内部阶段的暂态忙碌；malformed/source/connection 错误仍是 command failure。

`metawork.tasks.compact` payload 精确为 `{ taskId, expectedBindingEpoch }`，结果精确为 `{ accepted, taskId, operationId, reason }`。`accepted=true` 表示 Product 已建立该 Compact operation identity，不承诺 executor enqueue 或 Agent compact 成功；即使紧随其后的 queue submit 失败，command 仍返回该 accepted `operationId`，随后 canonical Task snapshot 以同一 operation 发布 `phase=failed, cause=resource_limit` 并清除 active operation。Renderer 必须等待 snapshot terminal，不得把 accepted acknowledgement 改判为 command rejection、恢复旧状态或自动重放。

### 共享会话

只有与其他应用共享会话的 Task 才有下面的字段；不共享的 Task，`taskIndex` 和 `taskPage` 里都没有它们。唯一的例外是 `taskPage` 的 `sharingEnded: true`：共享会话没能建成，任务自己变成不共享，用户还没有看过这条说明；`dismiss` 之后不再出现，重启后也不再出现。`sharingOutgrown: true` 同样只到 `dismiss` 或重启为止，表示共享副本太大，任务自己改成了只在 MetaWork 保存。`savedHereOnly: true` 一直都在，表示任务以前共享过、现在只在 MetaWork 保存，不论是怎么改的。

- `taskIndex` 摘要的 `sharing` 为 `{ state, product }`，`state` 在看过之前为 null，看不出结果时也是；`unavailable` 只表示共享目录有问题。`product` 只取 `metacodes | metawork | other`：其他应用自报的名字不进 wire，认不出或没有名字都是 `other`。
- `taskPage` 的 `sharing` 说明谁在用、能做什么（`controls`）、正在请对方让出的进度、上一次值得告诉用户的事（`notice`），以及共享目录有问题时的路径（`folder`）。`fromCopy`、`wakeupsEnded`（让出时停掉的定时循环个数）、`messageReturned`（会话和用户看到的不一样了，消息没有发出，已退回输入框；可能是别处写的，也可能是 MetaWork 自己没做成的编辑，Renderer 只在最后写入者是 MetaCodes 时点名）和 `editReturned`（编辑没有发出，不能替换原消息，文字退回输入框）各提示一次，`dismiss` 一起清掉；再发一条消息也会清掉后两样。Renderer 按 `controls` 决定按钮能不能用，不自行推断。`controls.send` 为 false 时只禁用发送，草稿照常能写。MetaWork 自己的会话正在关时 `send` 和 `change` 也是 false，关完恢复；关闭失败或超过等待上限（30 秒）时不再禁用，这时发出的消息会退回，并说明原因。`state = deleted` 只在 AgentCore 明确说这条会话被删除时出现；其余找不到会话的情况是 `root`，Renderer 只提供重试。`state = too_large` 表示会话在、没有人占着，但已经大到 AgentCore 打不开；只有这时另有 `canKeep`，说明 Task 能不能从自己的 checkpoint 只在 MetaWork 里继续。`root = emptied` 时仍可以删除 Task：那里没有会话会被一起删掉。
- 别处写的内容不进 Snapshot。`sharing.content` 给出 `version`、消息范围和它接在哪一轮之后（`afterRunId`）；正文用 `metawork.tasks.sharedMessages` 分页读，请求为 `{ generation, requestId, taskId, version, from }`，响应为 `{ generation, requestId, state, securityEpoch, first, messages, next }`。`version` 已过期时 `state = stale`、`messages` 为空，Renderer 改读视图里的新版本。凭据在写出时替换；被截断的文字末尾若是已知凭据的开头，一并去掉。图片数据、思考内容、宿主注入的文字和工具结果旁边的文字不进 wire。用户在别处运行 Skill 时，AgentCore 的调用记录写成 `/名字 参数`；紧跟在它后面的 Skill 全文留着序号，`parts` 为空，前面没有调用记录或开头对不上时照原样给出。
- `taskPage` 的 `sharedSegments` 列出历史里不是 MetaWork 写的段，没有这样的段就没有这个字段；Task 不再共享后仍然有。形状为 `{ state, version, omitted, items }`，`items` 每项为 `{ first, last, kind, afterRunId }`：消息的起止序号（含两端）、`kind = interrupted_run | metacodes | other`、接在哪一轮之后（null 表示在第一轮之前）。最多列最近 64 段，`omitted` 是没有列出的更早的段数。正文也用 `metawork.tasks.sharedMessages` 按 `version` 读，一次得到各段的消息，Renderer 按序号分到各段。`state = loading` 表示正在读；`failed` 表示现在读不到；`gone` 表示已不再共享，读不到了。Renderer 对没有正文的段写明无法显示，不留空。接在未载入的 Run 之后的段等那些 Run 载入后再显示。
- `metawork.tasks.watchShared` 接收 `{ taskId, rows }`：正在显示的共享 Task（或 null）和列表里的共享 Task，最多 200 条。Host 只观察这些；换了连接要重新发。
- `metawork.tasks.actOnShared` 接收 `{ taskId, action }`，`action = take_over | confirm | cancel | retry | open_from_copy | dismiss`，返回 `{ taskId, accepted }`。`accepted = false` 表示这个 Task 已不再共享；动作的结果由后续 Snapshot 给出。
- 因为会话和用户看到的不一样了而没有发出的消息，状态为 `failed`、原因为 `conversation_moved_on`；接纳之后才查出不能替换原消息的编辑，原因为 `edit_continued_elsewhere`；模型或推理强度没换成的，原因为 `model_not_changed`，编辑为 `edit_model_not_changed`。这几种一样处理：Renderer 先把纯文字的内容放回草稿并确认 Host 已保存，再用 `metawork.tasks.deleteInput` 删掉对话里的那一份。

### 归档、删除与完成提醒

`metawork.tasks.delete` 只接受 `{ taskId }`，已归档和未归档 Task 均可提交。成功返回 `{ taskId, deleting: true }`，表示 Product Control 已受理唯一删除意图；它不声称 Task 已经物理删除。Task snapshot 以 `deletionStatus = idle | deleting | failed` 发布该 runtime-only 产品用例：`deleting` 时 Renderer 等待后续 snapshot 移除 Task，`failed` 时保留 Task 及原归档状态，显式重试资格由 `deleteBlocker` 发布。Product Control 自行收口 Attachment、等待 worker/checkpoint quiescence、提交 Task store；Renderer 不重复提交正常推进、不编排 Session teardown，也不解析 checkpoint、close failure 或 worker reference。

共享任务的 `taskIndex` 摘要另有 `sharedCopy`，不共享的任务没有这个字段：`published` 表示别的产品看得到这条会话，此时删除确认必须写明共享文件夹里的对话也会一起删除，MetaCodes 里不再显示；`archiving` 表示归档在等共享副本；`deletionHeld` 表示删除停在说不清副本还在不在的地方；`refused` 是上一次没做成的 `{ change, why }` 或 null，`change` 取 `rename | archive | delete`。共享任务的归档和删除成功返回只表示已受理，结果看后续 snapshot。

`metawork.tasks.retrySharedDeletion` 只接受 `{ taskId }`，返回 `{ taskId, retried: true }`，让停下的删除再问一次；没有停下的删除时不做任何事。`metawork.tasks.keepUnshared` 只接受 `{ taskId }`，返回 `{ taskId, kept: true }`，把共享副本已在别处删除，或 `sharing.state` 为 `too_large` 且 `sharing.canKeep` 为 true 的任务留作只在 MetaWork 的任务；其余情况拒绝。

每个 Task snapshot 必须发布 `unreadCompletionRunId: canonical decimal u64 | null`。非空时必须精确引用该 Task `runs` 中最新的 terminal Run，且其 `terminal.outcome = completed`；不存在成功完成、最新 terminal 是其他 outcome，或该 Run 已由 Product receipt 确认时必须为 null。Renderer 不从 Run 数组另建未读真源。

`metawork.tasks.markCompletionSeen` 只接受 `{ taskId, runId }`，两者都是非零 canonical decimal u64；返回 `{ taskId, runId, marked }`。只有该 Task 仍存在、未进入删除流程，且 `runId` 仍是最新 terminal `completed` Run 时才能推进 receipt 并返回 `marked=true`；重复、迟到、归档已确认或目标消失统一返回 `marked=false`，不得清除后来 Run 的提醒。成功 mutation 发布新的 snapshot revision，但不改变 Task `recentOrder`，也不单独强制 history commit；receipt 随 Product 的下一既有 durable boundary 或 clean shutdown 合并持久化。Renderer 只能在中央 Task 工作面真实暴露且 document 可见、窗口有焦点时调用；Settings、搜索、窄窗左栏、非停靠 Task Panel、断连和同步失败期间不能确认。该命令没有用户可见错误或自动重放；结果不确定时继续以 canonical snapshot 为准。

### 审批模式与权限请求

权限策略沿用同一 revision 1 合同原地 hard cut。根 `capabilities.permissionProfiles` 与根 `permissions = { availableProfiles, availableModes, defaultMode }` 定义新 Task 的可用选择与默认值；`metawork.tasks.create` 必须提交 `approvalMode = manual | auto_review | full_access`，成功创建后 Host 才记住新 Task 默认选择。每个 Task 发布当前 `permissionProfile + approvalMode + permissionReviewState`；每个 Run 的 `permissionProfile + permissionInteraction` 是该 Run 创建时的历史事实，不随 Task 模式切换改写。允许活跃 Run 的创建 profile 与 Task 当前 profile 不同。新 reviewer 记录的 reviewAuthority 含 approvalRevision 与 policyGeneration，依据回答时的委托和请求校验。旧记录沿用 owning Run 的 approval profile 校验。Run 的 `permissionInteraction` 只有定时任务触发记录开出的 Run 是 `noninteractive`，同一 Task 里用户发起的 Run 是 `interactive`；更早写下的定时任务 Task 里每个 Run 都可能是 `noninteractive`，照样合法。

已有 Task 审批切换使用 `metawork.tasks.setApprovalMode`，payload 精确为 `{ taskId, targetMode, expectedBindingEpoch, expectedApprovalRevision }`；三个 identity/revision 是非零 canonical decimal u64，`targetMode = manual | auto_review | full_access`。Host 在同一 Task authority 上执行 epoch 与 approval revision CAS，保留 Workspace、Session 与 Conversation 身份；跨执行 profile 的 Run 控制调用、终态核对、checkpoint、持久化及失败恢复由 Product Control 推进。Bridge 不组合 cancel/restore/run，也不接受 AgentCore mode、grant 或自由 Session identity。

结果精确为 `{ accepted, taskId, approvalRevision, reason }`。accepted 时 revision 是本次 intent 的 revision；相同模式 no-op 返回当前 revision。它只证明受理，不证明模式已提交；rejected 时 revision 为 null，reason 取 `task_not_found | stale_binding | stale_revision | busy | task_closed | unsupported_interaction | unavailable | revision_exhausted | review_exhausted | shutting_down`。A→B→A 仍推进 revision，旧意图不得因为模式名称相同重新获得 authority。未完成事务拒绝重复意图。

Task Snapshot 必须发布 `approvalRevision`、`availableApprovalModes`、nullable `approvalChange` 与 nullable `approvalResult`。revision 是当前 durable 模式 revision；available modes 是 Host 对各目标的同一准入判断结果，Renderer 不自行推导，事务进行时为空。`approvalChange = { revision, targetMode, state: pending | recovering | outcome_unknown }` 的 revision 指向当前或下一 revision；进行时不发布旧 result。`approvalResult = { revision, outcome: verifying | completed | failed, reason }` 只发布最近事务结果。verifying 表示当前 revision 已提交，可再次选择，等待终态核对；completed 的 revision 等于当前 durable revision 且 reason 为 null；failed 的 reason 取 `cancelled | busy | budget_required | mode_update_failed | checkpoint_failed | persistence_failed | outcome_unknown | recovery_failed | dependency_contract`。change/result 是运行中反馈，不是第二份历史或持久化模式真源。断连重启后以 durable mode/revision 重新确认状态。

Renderer 在发送及等待 Snapshot 时锁定同 Task 的重复选择；模式文字只读取 canonical Snapshot。超时或丢失 response 只请求刷新，不自动重发意图、重放输入或继续 Run；显式刷新后仍没有终态证据时说明“未确认”，由用户检查当前 mode/revision 再重新选择。旧 Snapshot、旧失败结果、旧连接 generation 和迟到 acknowledgement 不得覆盖已经确认的模式或解锁另一个请求。

Pending permission projection 使用 `{ requestId, runId, order, redacted, kind: "permission", toolNamespace, tool, toolBinding, args, presentation, availableChoices, policyGeneration, canonicalArgumentsDigest, candidate, remember, onceOnly, reason }`，其中 `candidate` 精确为 `null | { ruleId, scope: "exact_arguments" } | { ruleId, scope: "file_target", target }`。`availableChoices` 由 AgentCore 当前 request 的 `responses[]` 计算，取值只有 `deny_once | allow_once | allow_session`：Host 不发布 `deny_session`，不论 AgentCore 是否提供，Renderer 解码遇到它即为 contract violation。Session choice（`allow_session`）只有在 candidate 或 `remember` 存在时才可发布。

`remember` 精确为 `null | { kind: "sensitive_read", place, access, target } | { kind: "domain", host }`，表示 MetaWork 为读取和 WebFetch 提供的「记住」范围（判断见 [architecture §6](architecture.md#6-安全边界)）。非 null 时 Host 发布 `allow_session`，不论 AgentCore 是否提供了它的 Session choice；不提供 `allow_session` 时 `remember` 为 null。AgentCore 仍只收到 `allow_once` 或 `deny_once`。

`onceOnly` 精确为 `null | "reviewer_denied" | "hidden_content" | "runs_code"`，是卡片本可提供 `allow_session`（MetaWork 自己的范围，或 AgentCore 提供了 Session choice 和 candidate、请求可记住）却因 Product 的判断（`judgeRememberAllow`）不提供时的原因：审核判过 deny 后转给人、卡片要遮住请求的一部分、命令会执行文件或自身文本里的代码。只用于呈现。非 null 时 `availableChoices` 必须含 `allow_once`、不含 `allow_session`，`remember` 为 null，且没有 `previousPolicy`；`runs_code` 只用于 built-in Bash；否则为 contract violation。参数无法解码的请求同样不提供 `allow_session`，`onceOnly` 为 null。`sensitive_read` 只用于 built-in Read/Grep/Glob 与 Host ViewImage/ReadOffice，`access` 与工具一一对应：`read` 对 Read/ViewImage/ReadOffice，`list` 对 Glob，`search` 对 Grep，不对应即为 contract violation；`target` 是 Host 解析出的路径，命中敏感过滤时为 null；`domain` 只用于 built-in WebFetch，`host` 是小写、无端口、无结尾点的主机名或方括号 IPv6。`place` 取值为 `ssh | gnupg | aws | azure | gcloud | kube | docker | gh | git_credentials | netrc | package_tokens | ai_tools | browser_profiles | os_credentials | metawork_data`，其中 `ai_tools` 已经没有位置使用，只为旧记录保留。

`reason` 精确为 `null | { kind: "sensitive_location" | "sensitive_command", place } | { kind: "unverifiable_path" | "unverifiable_url" }`，是 Host 把请求交给人的原因，只供呈现，不是 authority。可选 previousPolicy 为 true 表示切换前已经发出，该卡只发布一次性选项，Host 同样校验。`file_target` 只接受 built-in Write/Edit，target 必须非空且来自 Core canonical target；目标命中敏感过滤时 Host 发布 null candidate 并移除 Session choices。`exact_arguments` 不携带 target，未知 scope、混合字段和非法工具组合必须拒绝。target 只供呈现，不进入 response command 或充当 Renderer authority。Renderer 只能提交实际出现在 `availableChoices` 的 choice。Bridge 仍接受 `deny_session`，Host 照旧为它记下一条 deny 授权（拒绝只会收窄范围），只为此前发出的回答保留，Renderer 不发送它；不得提交 `policyGeneration`、digest、candidate `ruleId` 或原始 AgentCore response。Agent 从 pending request 回填 ABI 字段并完成最终校验。Digest 与 candidate 只用于同 Task 的诊断比较，不是 Renderer grant authority。

Pending `presentation` 精确为 `null | { kind: "command", command, description } | { kind: "read" | "write" | "edit" | "web_fetch", target } | { kind: "scheduled_tasks", ... }`。`scheduled_tasks` 只属于 host `ManageScheduledTasks`，由 Product 从自己的记录写出：`action` 为 `list`，或 `create | pause | resume | delete` 带 `task`（标题、指令、时间规则、时区、下次运行、模型、审批模式），或 `update` 带 `task` 与 `after`（改了的字段），或带 `refusal` 表示这次调用将被拒绝。仅 builtin Bash/Read/Write/Edit/WebFetch 可按对应参数类型发布，未知工具、同名 host/MCP、参数无法解码或摘要超出独立呈现预算时为 null，并显示脱敏后的原始参数；不得因重复呈现扩大 snapshot 容量。不得从 Shell 文本分类 effect。`description` 为 nullable Agent 原用途说明，其他字符串为 Host 脱敏的请求字段，不是执行结果或安全证明。解码后的字段命中敏感过滤时原始 `args` 隐藏，即使摘要因预算被省略也必须如此，防止 JSON escape 重建已隐藏的秘密；typed presentation 不生成 scope 或 choice。Decoder 拒绝与 tool namespace/name 不一致、未知或混合的 presentation。

已处理审批的 `order` 保留请求首次可见时的 Run 活动序号，`afterOutputCount` 保留同一时刻之前的输出槽位数。未经 pending 阶段直接写入的历史记录使用写入时的位置。旧历史缺失输出锚点时省略该字段。

Permission occurrence 在 `uiHistory` 中额外携带 `agentRequestId` 与 nullable `permission` 摘要。摘要字段固定为 `requestId`、`matchedRuleId`、`toolNamespace`、`toolName`、`toolBinding`、`canonicalArgumentsDigest`、`decision`、`source`、`policyGeneration`、`usedSessionRule`、`callbackOutcome`；它只包含非 secret identifier 和脱敏决策结果，不包含原始参数、credential 或可重放 response。Restore 后 Task snapshot 的 `restorePermission` 仅是本次 restore 的 `{ restoredRules, invalidatedRules }` 运行健康投影，不能被 Renderer 当作本地 grant cache。

根 `permissions` 精确增加 `availableModes` 与 `defaultMode`，保留 `availableProfiles` 与 `defaultProfile` 表达对应 Core profile；模式集合及映射由[产品需求](requirements.md#55-审批与输入)定义。Decoder 拒绝数字、数组、未知或重复模式以及 default mode/profile 不一致。Task snapshot 增加 `approvalMode` 与 `permissionReviewState=idle|reviewing|needs_user`；模式只读并由 Task 自己的事实派生，不用全局 default 补写。人工与完全访问只能处于 `idle`，自动评审的已回答请求也恢复 `idle`。不存在会话中 mode mutation command 或独立委托 command。

Task detail 的 `permissionReviewExplanation` 精确为 `null | { cause, reason }`，只在当前请求的 `permissionReviewState=needs_user` 时发布对象；导航 summary 不携带理由。`cause` 只接受 `unavailable | reviewer_concern | rejection_limit | context_incomplete | timeout | call_failed | invalid_response | capacity | input_changed | state_changed | sensitive_location | unverifiable_target`；最后两个表示 MetaWork 自己的判断把请求直接交给人，没有询问审核。分类来自 Host 的实际退出路径，不从模型理由推断。`reason` 仅在 `reviewer_concern | rejection_limit` 时可以是非空、无控制字符、最多 512 UTF-8 字节的 Host 脱敏文本，其他 cause 必须为 null。对象绑定 Task 当前 pending request，不跨请求复用，也不进入持久化或 `uiHistory`。Renderer 将理由标明为审核模型说明，不将它用作 authority 或系统效果证明。

Task detail 还精确发布 `permissionReviewStartedAtUnixMs`：正数 decimal string（Unix 毫秒）或 null。只有 `permissionReviewState=reviewing` 时可以非 null，表示当前审核开始的墙钟时刻；审核中没有时钟可读时也是 null。Renderer 不得据此推断审核结果或超时。

`uiHistory` 只含 manifest 中 Run 的记录：被编辑重发取代的 Run 不再投影，它的记录也不再投影，仍保存在历史里。它的 `state` 另有 `unanswered`：定时任务触发记录开出的 Run 里，没人在 2 小时或计划下一次到期之前回答，Host 以无人应答结束了这一步。它的 `answeredBy` 必为 null，可以带 outcome 为 `needs_user` 的 `review`；对话里显示为「没人确认，这一步已跳过」，不按用户拒绝显示。待答请求 `pendingUi` 另带必填可空的 `unattendedDeadlineUnixMs`（canonical decimal u64 毫秒）：只有这类 Run 在等人时非空，值是这一步会被跳过的时间（2 小时和计划下一次到期中较早的一个），卡片据此写明截止时间；用户发起的 Run 为 null。

`skipped_for_input`：Core 已收下用户插入的消息而模型还没看到，Host 取消了这个请求，步骤没有执行，Run 继续。它的 `answeredBy` 必为 null，`review` 规则与 `cancelled` 相同，任何 Run 都可以有；对话里显示为「你插入了新消息，本次 {工具} 未执行」。

每条 `uiHistory` 记录精确增加 `answeredBy=user|reviewer|policy|null`、nullable `policyBasis` 与 nullable `reviewReason`。`policy` 表示 Host 依据 Task 记住的选择、硬限制或用户写过的主机直接回答，只允许 `allowed_once|denied`，不带 `reviewReason` 和 `reviewAuthority`。`policyBasis` 恰在 `answeredBy=policy` 时非 null，说明依据：`grant`（Task 记住的选择，允许或拒绝）、`hard_limit`（硬限制，只拒绝）、`user_named_host`（用户在本任务里写过的主机，只允许）；其他来源一律为 null，不一致的组合严格拒绝。没执行的步骤（任何来源的 `denied`/`denied_session`，以及 `unanswered`、`skipped_for_input`）是 Run 过程分组的边界，过程组在那里分段；执行了的步骤不分段。同时必含 nullable `review={outcome,cause,reason,durationMs,usage}`：outcome 为 `allow_once | deny | needs_user | failed | not_started | superseded`，cause 为 nullable 当前审核原因 enum，reason 为 nullable、最多 512 UTF-8 字节的非空白、无控制字符 Host 脱敏模型理由。`durationMs` 是 nullable 非负 decimal string，表示请求处在审核中的时长；`usage` 是 nullable `{input,output,cacheRead,cacheCreation}`，均为非负 decimal string，表示审核模型报告的 token 数，只在模型回复过时非 null。模型三种判定必须有 reason，failed/not_started/superseded 的 reason 必须为 null；`not_started` 的 durationMs 与 usage 都必须为 null；`superseded` 表示审核结束前请求已被别的事结束（人回答、停止或关闭、无人值守的请求被释放、用户插入了新消息、切换审批模式后人回答），不是失败，cause 与 usage 必须为 null，只能出现在 `answeredBy=user` 或 `answeredBy=null` 的记录上；`answeredBy=null` 只属于 `cancelled`、`unanswered` 和 `skipped_for_input`；三种判定有 durationMs 时必须有 usage。旧持久记录没有这两项时投影为 null；reviewer 的 outcome 与决定、reason 与旧 reviewReason 一致。人工与取消的 reviewReason 仍必须为 null，审核理由只在 review.reason 中。旧持久历史缺 review 解释为未记录；当前 wire 始终显式投影 null。当前 pending 解释保存在内存，只有回答或取消的唯一终态记录才保存 review。取消记录的来源必须为 null，用户决定不带理由；审核器只允许本次 `allowed_once|denied`，回答时的审批委托按 reviewAuthority 校验（审核拒绝不会直接回答，而是转给人，审核器的 `denied` 只出现在此前版本留下的记录里）；定时任务触发记录开出的 Run（`noninteractive`）在自动审批下同样由审核器回答，那里的审核器记录只能是 `allowed_once`；旧记录按 Run 创建 profile 校验。非空理由必须是有界、非空白、无控制字符的 Host 脱敏 UTF-8 字符串；wire 接纳历史格式已有的 detail 容量，不以模型当前更小的输出预算拒绝旧合法记录。AgentCore 摘要的 `source=callback` 不区分人工与审核器，Renderer 必须使用 Product 的 `answeredBy`，不能从它或理由自行生成可提交 response。

### Process page command

`metawork.tasks.process` 是 revision 1 command catalog 中的异步 command，按 Run 活动序号混排读取工具与思考块。request 精确为 `{ generation, requestId, taskId, runId, afterOrder, throughOrder? }`，各字段都是 canonical decimal `u64` string。`requestId` 非零，只用于让响应对应请求：读取是幂等的，共用一个连接的调用方各自计数，Host 不比较它们；`afterOrder = "0"` 表示从头读，否则只读 activity order 大于它的记录。可选的 `throughOrder` 必须大于 `afterOrder`，表示只读到该 order 为止，Host 不读取也不发送它之后的记录；读取过程分组时传入该组的 lastOrder。Task 与 Run 必须是当前连接可投影的 Task 及其可投影 Run。

响应包含 `{ generation, requestId, state, securityEpoch, revision, total, entries, nextAfterOrder }`。state 为 ready 或 missing。missing 时 entries 为空。total 是两类条目的合计，revision 是运行期过程版本，二者均为十进制 u64 字符串。entries 按 order 严格递增。工具沿用 ToolView，新增必填可空整数 afterOutputCount，null 保留旧历史缺失锚点的事实。思考块为 `{ kind: "thinking", order, afterOutputCount, text, redacted, truncated, elapsedMs }`，elapsedMs 是可空的十进制毫秒字符串。Host 在块内跨 chunk 替换凭据，每块保留至多 256 KiB，每个 Run 合计 1 MiB。1 MiB 上限包含文本缓冲区的预留容量。共享历史预算不足时，Host 将可选思考内容标为 truncated，继续记录 Run。最终正文以 continued 续写时，思考锚点排在待合并文字之前。Core 撤回某次尝试时，其所有思考块随之撤回，包括已脱敏或截断的块。

单页源文本预算为 256 KiB，至少发送一个剩余条目。若单项编码超出 Native SDK 的 1 MiB 响应预算，Host 对工具依次省略 progress、content、input、fileRefs、name，对思考省略 text，并发布 `transportTruncated: true`。nextAfterOrder 是本页最后一项的 order，读完（或已读到 throughOrder）为 null。调用方须丢弃不同 securityEpoch 的响应。活动 Run 的过程版本变化后，以新版本重新核对已读明细，包括已撤回的条目。已结束的工具记录不再变化，所以 Renderer 只从第一条仍在运行的调用起重读；一次读取的各页版本可以递增，不能倒退，整次读取按第一页的版本计。读取延续相同的连接、窗口及关闭状态校验。

## 定时任务

Scheduled Task create/update mutation 的模型字段精确为 `modelSelection: { targetModelRef: { sourceId, modelId }, expectedSourceGeneration, expectedCatalogGeneration }`。Host 精确解析并保存 `ModelRef + source_generation + protocol`；Renderer 不提供 protocol，不携带 selectionRevision 或 execution generation。更新的 modelSelection 必填但可为 null，精确表示保留该 item epoch 下的原绑定；创建只接受非空目标。create/update 另有必填可空的 `reasoningEffort`：非空是用户在表单里选的档位，目标模型不提供时按 `ModelSelectionChanged` 拒绝；null 表示没有选，模型没换就保留计划原来的，新建或换了模型就从这个模型“上次选的”开始。它不改 Models 的“上次选的”。编辑已有定义须由 item epoch 防并发；普通非模型编辑保留既有固定绑定；明确改选或确认恢复 `execution_changed` 时采用当前 ready 目标的新证明。每次 occurrence 按该计划自身来源、模型、source generation、当前目录 membership、授权与 protocol 校验；起始偏好不参与校验或 timer。occurrence taskOutcome 接受 `completed | stopped | cancelled | interrupted | failed | dependency_contract_failure | unavailable | null`。

Scheduled Task recurrence 接受绝对定义 `once: { kind, atUnixSeconds }`、`interval: { kind, startAtUnixSeconds, everySeconds }` 或 `calendar: { kind, startAtUnixSeconds, timezone, frequency, days? }`。绝对时间为正 canonical decimal Unix seconds，calendar 上限为 Gregorian 9999 年末。timezone 为 Host 支持的显式 IANA identity，calendar frequency 为 `hourly | daily | weekly | monthly | yearly`。weekly/monthly 的 `days` 是非空、严格递增且不重复的 JSON 整数数组，分别使用 ISO 周一至周日的 `1..7` 和月内日期 `1..31`。其他频率不得携带 days。缺少 days 的旧周/月规则仍表示起点在所存时区对应的单个星期/日期，Host 在投影与后续持久化写入中明确发布该选择。非时间编辑保留原日历频率、时区及绝对起点。旧 interval 定义继续按原秒数解释。

新建或明确修改日历规则时，Renderer 在 calendar recurrence 中提交 24 小时制 `localTime: "HH:mm"`，替代 `startAtUnixSeconds`，两者不得同时提交。weekly/monthly 必须提供 days。Host 使用自身时钟和与周期执行相同的固定版本 IANA 规则确定首个匹配时间。已有 hourly/yearly 规则修改时分时保留原起点所在的当地日期。Host 仍持久化绝对定义，calendar 投影额外提供 Host 计算的 `localTime`，供 Renderer 显示与回填。

系统通知文字由 Renderer 按语言整表登记（`metawork.host.notifications.registerText`），表里每个 slot 一个必填字段，定时任务另有 `scheduleCompletedUnapproved`：完成但有一步没人批准时使用。系统通知通过 SDK 普通 notification command 请求定位真实 Task。Bridge 的 `metawork:open-task` event 精确为 `{ generation, taskId }`，均为非零 canonical decimal u64，只是当前连接的导航意图，不授予 Task/Run mutation authority。Renderer 先刷新 canonical snapshot，再从真实 Task index 定位；旧 connection generation、未知 Task 或 malformed event 不得定位其他 Task或启动 Run。未连接时 Host 只保留最新一个进程内定位意图，连接后交付；它不进入产品历史或 Schedule store，不承诺跨进程通知重放。

Scheduled Task setEnabled response 的 `enabled` 表示本次提交并完成 timer reconciliation 后的实际状态；恢复时发现 binding 已变化或 timer 不可用，可以返回 false。Renderer 必须刷新 canonical snapshot 解释当前状态，不能把请求值当作恢复成功的证据。

Scheduled Task 发布 `approvalMode = manual | auto_review | full_access`（存储里仍是 `permission_profile` 的 `approval_required | auto_review | full_access`，边界上映射），create/update mutation 也提交 `approvalMode`；不再有计划级的 `permissionProfile`。每个 occurrence 另带必填的 `unapprovedSteps` 与 `awaitingApproval` 两个布尔值，同样由 Host 投影时向 Task 读取、不进 Schedule 存储：前者表示它的 Task 首个 Run 已结束、仍以 `taskOutcome` 结束，并且有一步因没人及时批准被跳过（审批历史里有 `unanswered`）；后者表示那个 Run 还在运行，并且有审批请求正在等人（不在审核中）。Renderer 拒绝 `unapprovedSteps` 而没有 `taskOutcome`、或 `awaitingApproval` 而 occurrence 不是运行中的 submitted。

Scheduled Task 的每个 occurrence 都带必填可空的 `taskCause`：取值与 Run `cause` 相同，表示它的 Task 首个 Run 为什么结束。Schedule 存储不保存它：Host 每次投影时按 occurrence 的 `taskId` 读取该 Task 首个 Run 的结束原因，只在 `taskOutcome` 非空且不为 `unavailable`、且那个 Run 仍以 `taskOutcome` 结束时非空；Task 已删除或读不到时为 null，Renderer 只显示原来的结果文字。Scheduled Task 的 skipped occurrence 可携带 `taskId`，仅当 reason 为 `previous_task_running` 时表示阻塞它的真实 Task，不代表新建 Task；此前没有记录 blocker 的 null 值仍有效。reason 为 `execution_changed` 的 skipped occurrence 表示到点时绑定的模型不在或协议变了，`taskId` 为 null。

Scheduled Task projection 每项另带 `admission`，精确取 `runnable | waiting | signed_out | other_account | model_unavailable | source_changed`，是 Host 按本次投影的一次 Account 采样和当前目录对该绑定的判断，不落盘、不进入 mutation。Renderer 只用它说明已启用计划为什么照现在不会运行，以及在 `model_unavailable`、`source_changed`、`other_account` 时要求编辑重新选择模型；不得自行由 Account 或 Models 状态推导。

## Global instructions commands

设置页的全局指令编辑只用两条 Host 命令，正文不进入 Snapshot。

- `metawork.instructions.readGlobal` 的 payload 是 `{}`，Renderer 不提交路径。结果精确为 `{ path, state, text, revision, byteLength, reason, limitBytes }`：
  - `state = ready | absent | too_large | unreadable | contains_credential | unavailable`；
  - `path` 是 Host 解析的 `~/.metawork/AGENTS.md` 绝对路径，只在 `unavailable`（没有可信 home）时为 null；
  - `text` 只在 `ready` 时非空；`revision` 只在 `ready`（文件字节的 64 位小写十六进制 SHA-256）与 `absent`（字面 `absent`）时非空；
  - `reason` 只在 `unreadable` 时非空，取值同 Run `instructions` 的读取失败原因；`byteLength` 是 nullable canonical decimal 字符串，`too_large` 时必有；`limitBytes` 是保存允许的最大 UTF-8 字节数（32768）；
  - 含 Host 持有的已知凭据的文件以 `contains_credential` 回答，`text` 为 null。
- `metawork.instructions.saveGlobal` 的 payload 精确为 `{ expectedRevision, text }`，因 JSON 转义放宽到 256 KiB，Host 再按解码后的 UTF-8 字节复核 32 KiB 上限。结果精确为 `{ outcome, revision }`：
  - `outcome = saved | conflict | too_large | invalid_text | contains_credential | write_failed | unavailable`；
  - `revision` 只在 `saved`（新文件的摘要）与 `conflict`（当前文件的摘要，文件已被删除时为 `absent`）时非空。
  - 冲突时不写入；Renderer 只能在用户确认后以返回的 `revision` 重新保存，不自动重放。
  - `text` 是要写入的字节：载入的正文用 CRLF 换行时，Renderer 按 CRLF 提交编辑后的正文（textarea 只报告 LF），字节计数也按提交的正文算；判断是否有改动时比较统一换行后的正文。
- 两条命令都不发布 Snapshot revision：保存的效果由下一轮准入读取文件时体现。

## Memory commands

设置页的记忆分区只用两条 Host 命令，都只关于总开关；记忆本身不经 Bridge 读写，也不进入 Snapshot。查看、修改和删除记忆由模型在 Task 里用 `ManageMemory` 完成。存储的格式与规则见 [Product 架构](product-architecture.md#48-记忆存储)。

- `metawork.memory.read` 的 payload 是 `{}`。存储不可用时结果精确为 `{ state: "unavailable" }`；否则精确为 `{ state: "ready", enabled }`，`enabled` 是现在生效的开关（设置读不出或没有时为产品默认）。
- `metawork.memory.setEnabled` 的 payload 精确为 `{ enabled }`，结果精确为 `{ outcome }`，`outcome = saved | unavailable | failed`。
- 两条命令都不发布 Snapshot revision；Renderer 在每次切换后重新读取。

## 文件与成果

### File target

工作区文件在 Bridge 上只有一种身份 `FileTarget`，按 `kind` 精确取下列三种形状之一：

```json
{ "kind": "reference", "taskId": "17", "runId": "23", "fileReferenceId": "file-17-1-1-1" }
{ "kind": "output", "taskId": "17", "runId": "23", "outputId": "03030303030303030303030303030303" }
{ "kind": "workspace", "taskId": "17", "workspaceId": "2", "workspaceEpoch": "3", "path": "docs/说明.md" }
```

每种形状的字段均不可省略、为 null 或增加替代字段，未知 `kind` 直接拒绝；各 id 与 epoch 是非零 canonical decimal `u64` string，`fileReferenceId` 是 1–128 bytes 的 opaque identity，`outputId` 是非零、32 位小写十六进制的成果 ID。`reference` 是该 Run 的文件引用，`output` 是该 Run 呈现的成果，指工作区里现在的那个文件，不是当时的内容；Host 都只在精确 Task + Run 内解析，不做全局扫描。`workspace` 是该 Task 所属工作区内的一个文件，`path` 只接受 UTF-8、最多 4096 bytes、最多 64 段的 `/` 分隔工作区相对路径，不接受空路径、空段、`.`、`..`、反斜杠、冒号、控制字符或绝对路径。Renderer 永不提交物理根路径、绝对路径、URI、shell command、range、Tool name 或 AgentCore handle。

三种形状由 Product Control 在一处解析成工作区 id、epoch、根与相对路径，解析在主线程进行且不读文件。引用先把记录的定位写成根内的相对路径：Windows 上 `/` 与反斜杠都是分隔符并统一成 `/`，其他平台反斜杠是文件名字符；`.` 段和重复的分隔符去掉，`..` 保留并由路径规则拒绝，以分隔符开头的相对定位和以目录结尾的定位不是文件；之后各形状适用上面同一路径规则，worker 都逐段 no-follow 打开，文件或它的任一上级目录不存在为 `missing`。各身份按下表判定：

| 事实 | reference | output | workspace |
| --- | --- | --- | --- |
| Task 不存在或正在删除 | `missing` | `missing` | `restricted` |
| Task 正在关闭 | 不影响 | 不影响 | `restricted` |
| Run 不存在或已被取代、引用或成果不存在 | `missing` | `missing` | — |
| 采用的工作区 | Task 记录的 id、epoch 与根 | 同 reference | 请求的 id 与 epoch；工作区不存在为 `missing`，epoch 与当前不符或不属于该 Task 为 `restricted` |
| 工作区未授权，或 epoch、根与当前不一致 | `restricted` | `restricted` | `restricted` |
| 路径不符规则，或引用的绝对路径不在根内 | `restricted` | `restricted` | `restricted` |
| 成果路径已隐藏 | — | `restricted` | — |
| 路径或根含已知凭据 | `restricted` | `restricted` | `restricted` |
| URI 引用，或生成视频不以工作区相对路径记录 | 预览 `unsupported`，文件操作 `restricted` | — | — |

worker 完成后以同一身份再解析一次，结果与接纳时不同即 `restricted`，之后才交付任何内容。

### File actions

`metawork.files.action` 是异步请求，精确输入 `{ generation, operationId, target, action }`。前两项为非零 canonical decimal u64 string；target 是一个 [File target](#file-target)。Renderer 不提交物理路径、摘要、文件字节或任意 OS intent。operationId 在当前 connection 内严格递增，不接受重放；Host 独立绑定当前 window/connection 并解析 target。

| action | reference | output | workspace | worker | 主线程 |
| --- | --- | --- | --- | --- | --- |
| `reveal` | ✓ | ✓ | ✓ | 定位 | 再解析，请系统在文件管理器中选中该文件 |
| `copy_path` | ✓ | ✓ | ✓ | 定位 | 再解析，把完整路径写入系统剪贴板 |
| `check_current` | ✓ | ✓ | ✓ | 定位 | 再解析 |
| `save` | ✓ | ✓ | ✓ | 复制当前内容 | 再解析，作出一次性发布决定 |
| `open` | ✓ | ✓ | ✓ | 定位，Office 另核 OOXML | 再解析，按名字复核是同一文件，交给浏览器或默认应用 |
| `check` | — | ✓ | — | 整文件摘要，与交付时比对 | 再解析 |

表中没有的组合是格式错误，直接拒绝且不消耗 operationId。**定位**指逐段 no-follow 打开、确认是普通文件、再按名字重新打开确认是同一文件：不读内容，也没有大小上限。`save` 只复制 256 MiB 以内的文件，超出为 `too_large`。

文件操作接受预览接受的路径，只拒绝本平台不能有的名字：Windows 不接受含 `<>"|?*`、以点或空格结尾、或是保留设备名的段，段长最多 255 个 UTF-16 单元；其他平台段长最多 255 字节。不满足时立即返回 `restricted`，`save` 不弹保存对话框；另存的目标文件名适用同一规则。成果登记的路径仍受回执规则约束，两个平台相同。

`metawork.outputs.register` 是异步请求，精确输入 `{ generation, operationId, taskId, runId, changeId }`，与 `metawork.files.action` 共用 operationId 空间和在途名额。changeId 是所属 Run 的 File Change 身份，长度 1–128 bytes。Host 对可提交登记的记录追加 `outputRegistrationAdmitted: true`，其余记录省略该字段。历史正在写时，Host 先检查文件，等那次写入结束再登记，最多等 10 秒，仍在写时返回 `busy`；较早一次写入结果未知时立即返回 `busy`。等待期间占用在途名额，可以取消。登记成功只返回 `registered`，不运输成果字节或新的文件 authority；通过正常 Task 投影返回成果。

两个请求的结果精确为 `{ generation, operationId, state }`，身份与请求一致。state 为 `ready | revealed | saved | registered | outputs_full | opened | open_unsupported | open_failed | path_copied | copy_failed | save_failed | target_changed | cleanup_failed | busy | missing | restricted | changed | too_large | cancelled | timed_out | stale_security | unavailable | failed`。每种请求只有一个成功状态：`open` 为 `opened`，`reveal` 为 `revealed`，`copy_path` 为 `path_copied`，`check_current` 与 `check` 为 `ready`，`save` 为 `saved`，登记为 `registered`；所属 Run 已有 64 条成果时登记返回 `outputs_full`，不改变成果。`revealed` 与 `opened` 只表示系统接收了请求，`saved` 只证明选定目标已原子发布。`changed` 在 `check` 中表示与交付时不同，在其他请求中表示操作期间文件变化。save_failed、target_changed 与 cleanup_failed 分别说明保存失败、目标身份已变化及临时文件清理未完成，只出现在保存请求。后续每次操作都重新校验。

`open` 只接受 Host 名单内的类型，按最后一个扩展名判定、ASCII 大小写不敏感，Renderer 不持有名单。身份解析通过之后、排入 worker 之前判定：类型不在名单或平台没有对应能力时立即返回 `open_unsupported`。HTML 交给系统默认浏览器，其余交给系统默认应用；macOS 没有交给默认应用的能力，名单内除 HTML 外都是 `open_unsupported`，成果也不投影 `open`；DOCX、XLSX、PPTX 另在 worker 核对 OOXML 主部件与扩展名一致，上限 256 MiB，其余类型不读内容。系统没有接受交接时返回 `open_failed`。

`copy_path` 由 Application 在主线程把系统原生格式的完整路径以 `text/plain` 写入系统剪贴板，Windows 为反斜杠且不带 `\\?\` 前缀，不加引号和换行；路径不是合法 UTF-8 或含控制字符时拒绝。系统拒绝写入时返回 `copy_failed`，不重试。响应仍只有三个字段，路径不进入响应、Snapshot 或日志。

Bridge 与 Product 分别有界限制在途请求；文件读取在独立 worker，不能占普通 File Preview worker。worker 完成后 Product 以同一身份再解析一次，结果与接纳时不同即不再继续；发布结果或执行 Application 的文件 effect 前，Bridge 还必须再次证明该请求的 connection/window 仍有效且未取消。取消、断连或安全代次变化之后不补做系统动作。Renderer 换 Task、身份失效、断连或组件卸载时丢弃旧响应并取消在途请求，不持久化检查状态。`metawork.files.cancelAction` 精确输入 `{ generation, operationId }`，同步结果精确为 `{ generation, operationId, cancelled }`；boolean 只表示该连接下仍存在的请求已接受取消，不证明 worker 已物理退出；保存发布决定一旦提交，取消返回 false，不能再把实际保存结果改写为 cancelled。原异步请求只在 worker 静止后完成并释放 owned effect；关闭应用须 join 后逐一结算 responder。文件工作期限覆盖排队、复制和等待发布决定；系统保存对话框的用户选择时间不计算为文件工作。save 的 Renderer transport 不使用普通短 command timeout 催促用户选位置。超时或 transport 失败不自动重放系统动作。

save 由 Application 消费 Native SDK Runtime 保存对话框选择目标，路径只在 Host 有界持有。保存的是文件的当前内容：worker 复制一次稳定读取的字节，核对读取期间源文件未变、临时文件未被替换，不要求与交付时相同。复制完成后，Product 再解析当前身份，Bridge 再检查请求；通过后形成一次性发布决定，worker 才原子替换目标。决定前取消、失效或超时使 worker 丢弃暂存；决定后等待实际发布结果，不再撤销已授权的动作。断连仍阻止旧内容用于新连接，但不能把已经提交的保存改写成未发生。保存不创建历史成果副本。

文件菜单的“在对话中引用”先执行 check_current。与 Composer 选择器一样，它将原目标交给附件 beginAdd。Host 校验来源、准备原件并签发标准草稿附件 grant。选择与手动发送分别核对当前 Task、文件身份与授权；发送和重发时由 Host 确认引用的工作区文件仍在、是普通文件，Renderer 发送前的检查只用于提前提示。跨窗口、断连或已失效的结果不能写入其他草稿。

### File preview command

`metawork.files.preview` 是 revision 1 command catalog 中的异步 command，原地 hard cut 使用 Native SDK async registry；它不出现在同步 handler registry。request 精确为：

```json
{
  "generation": "1",
  "previewId": "1",
  "target": { "kind": "reference", "taskId": "17", "runId": "23", "fileReferenceId": "file-17-1-1-1" }
}
```

三个字段均不可省略或增加替代字段；connection generation 和递增 previewId 必须是 canonical decimal `u64`，target 是一个 [File target](#file-target)。

response result 精确为：

```json
{
  "state": "ready | busy | stale_security | missing | restricted | unsupported | changing | error",
  "content": "...",
  "truncated": false,
  "redacted": false
}
```

`loading` 只属于 Renderer 临时状态，不进入 wire。仅 `ready` 可以携带正文与 true 的 `truncated/redacted`；其他状态必须返回空 `content` 和两个 false。`unsupported` 可以附带 `reason: "image_limit" | "animated_image" | "document_limit"`：`image_limit` 表示图片超过 Host 的派生上限（见下文），Host 不解码它；`document_limit` 表示 Office 文档超过 64 MiB。`error` 可以附带 `reason: "capacity"`：同时交付播放的视频和音频已经有 4 份，这一份没有写盘也没有地址。`changing` 表示同一次有界读取的 before/after metadata 连续两次不稳定，不是 FileChange observation。Host 结果编码必须容纳 256 KiB 正文在 JSON escaping 后仍落在 Native SDK 1 MiB async response 上限内；容量不足独立返回 `busy`，解析、authority 或 shutdown failure 以一次 terminal result 收口，不悬挂 responder。

Product Control 使用独立 2-worker、最多 8 个 in-flight 的 File Preview lane 执行 no-follow、root-contained、regular-file-only 的有界读取；worker 不持有 Product Control/Bridge/Renderer。图片类型及实际大小识别后才在 lane 锁内预留原图额度，文本不占图片槽，锁内不执行文件 IO。主线程交付前重新解析同一 target，并有界分步扫描当前及历史 Task execution credential（含分步边界及全部尾部字节）。文本仅在 callback 期间借用，不落盘。图片、视频和音频检查通过后写成一份临时副本，内存里的字节随即 secure-zero，界面按[预览地址](#预览地址)读取副本；没通过检查的不写盘，也没有地址。Office 文档不做凭据扫描，读完直接写成副本，理由见[产品需求](requirements.md)。正文不进入 Snapshot、Task persistence 或日志，也没有跨请求的缓存。

同一 `metawork.files.preview` 是图片的查看器档，接纳静态 PNG、JPEG 和静态 WebP。原图在 WebView 上限内（单图 10 MiB、16777216 像素、最长边 8192）时交付原图本身，不解码、不缩小、不转码；超出任何一项、但在派生上限内时，交付 Host 按上限缩小的适配版。图片成功响应保留 `state: "ready"`、空 `content` 与两个 false flag，额外且精确提供 `image: { address, mediaType, sizeBytes, version, securityEpoch, width, height, original }`。`address` 见[预览地址](#预览地址)；`version` 是内容的 16 位小写十六进制标记，内容相同标记就相同，只用来判断重新读到的内容变没变，不是安全校验；`sizeBytes` 与 `securityEpoch` 使用 canonical decimal u64 string，尺寸使用正整数。mediaType 只允许 `image/png | image/jpeg | image/webp`。`original` 必填：交付原图时为 null；交付适配版时为原图按 Exif 转正后的尺寸 `{ width, height }`（正整数，最长边不超过 16384），这时 width/height 是适配版的尺寸。文本响应不含 image；非 ready 响应不得携带图片。容器结构校验允许有效主图或 RIFF 容器之后的尾部数据，但完整原件仍受大小及凭据检查；APNG/动画 WebP 拒绝。

适配版不超过 3840×2160 的面积（8294400 像素），最长边不超过 4096，编码字节不超过 10 MiB；没有透明像素时编码为 JPEG（质量 90），有透明时为 PNG，超出字节上限就等比再缩，所以 mediaType 只会是 `image/jpeg` 或 `image/png`。适配版占用与原图相同的额度，同样按地址交付；它是重新解码再编码的像素，不带原件容器 metadata，凭据检查扫描的是交付的适配版字节。Host 只派生 64 MiB 以内、头部声明最长边不超过 16384 且总像素不超过 100000000 的图片，超出的不解码，回答 `unsupported` 并带 `reason: "image_limit"`。解码由 Application 提供的 Native 解码能力在 File Preview worker 上完成，按所需像素数边解码边缩小，不分配原尺寸缓冲。

`metawork.files.preview.release` 是异步 command，精确接收 `{ generation, previewId }`，返回同 key 加 `released: true`；还没有回答时也能取消。回复表示原图和副本已经释放或没有创建。先 release 后迟到的同编号 prepare 不得重新创建资源。

Host 上的图片从开始读取到副本释放，合计最多 2 份 / 20 MiB（交付原图和适配版都计入）。每次请求总期限 30 秒，图片的副本也算在内，到期没有释放就由 Host 删除；派生另有 lane 额度：持有的源文件字节合计不超过 64 MiB，解码缓冲合计不超过 40 MiB，不够时回答 `busy`；描述与缩略图档读源文件只占这份额度，不占原图名额；连接替换、取消、失效、过期及 shutdown 都收口并释放。Renderer 准备请求最多 2 个、接收链路 1 个、显式解码准入 1 个；`busy` 有界重新排队。窗口保留最多 32 张 / 40 MiB 编码字节 / 33554432 像素；额度不足明确反馈，不静默缩图。以上是逻辑准入额度，不是 WebView 物理内存保证。

Renderer 用 `fetch` 一次取完图片，随即释放副本，再以本地 blob URL 交给实际 `<img>` 解码；取不到，或字节数与 `sizeBytes` 不符，按读取失败处理；实际 `decode()` 完成前保持 loading。安全代次变化清除已交付资源；还在展示的待发图片缩略图和打开的附件查看器随即按新代次重新读取一次，转录里的图片随正文重新挂载，都不当作失败；传输中的 `stale_security` 只在观察到更新的 canonical epoch 并重新授权后最多重试一次。关闭、跨 Task、引用/连接失效、内联预览离开保留区域都会取消并释放；打开的标签允许保留 bytes，刷新和关闭后重开重新读取，不建立跨 Task、跨连接或磁盘缓存。模型图片输入准备不属于此协议，继续保持原有策略。

Tool `fileRefs[]`（及 Run `fileReferences` 的条目）精确包含 `{ id, title, displayPath }`，不带来源标记；Host 生成的媒体由 Run `outputs` 给出，该引用的 id 与它登记的成果 id 相同，成果改名后 `displayPath` 不再相同，按 id 对应；更早的历史没有这层对应，按 `displayPath`。AgentCore 可能提供的 kind/range 只可作为 Host 内部历史事实，不进入当前 Renderer wire，Renderer 也不得将其解释为 Files Changed。

#### 预览地址

地址由界面资源的来源、`/preview/` 和 24 随机字节的小写十六进制串组成：Windows 上是 `https://native-sdk-app.localhost/preview/…`，macOS 上是 `zero://app/preview/…`。Renderer 只接受这两种形状。地址只是名字，不是授权，也不含路径和文件名。

请求由 Application 的 `src/app/preview_resource.zig` 在主线程上回答，依次判断：

- 不是主窗口里 MetaWork 自己的界面发出的，回 403。右侧栏的网页也在这里拒绝。
- 方法不是 GET 或 HEAD，回 405。
- 地址不认识、已经释放或带查询参数，回 404。
- 重新检查连接、安全代次和目标的授权；不再成立就释放副本，回 404。

都通过才交出副本，由 Native SDK 读文件，支持按范围读取，播放器因此可以直接跳转。回答带 `Cache-Control: no-store` 与 `X-Content-Type-Options: nosniff`；只有开发模式另带 `Access-Control-Allow-Origin`，值是当时的 Vite 来源。每次请求都重新判断，已经开始的一次读取不中断。

#### MP4 preview

Renderer 通过同一个 `metawork.files.preview` 以 `output` 身份请求视频，Host 按当前 Workspace 授权读取 16 字节至 64 MiB 的 MP4，检查容器标识并对完整字节执行有界凭据检查。`output` 身份按内容识别 MP4，Host 生成的视频也一样：16 字节至 64 MiB、`ftyp` 容器，且主品牌为 `isom`、`iso2`、`iso4`、`iso5`、`iso6`、`mp41`、`mp42`、`avc1`、`M4V `、`dash`、`MSNV` 之一；HEIC、AVIF 与 QuickTime 也是 `ftyp`，不算视频；M4A 是音频（见下节）。`workspace` 身份和普通引用不识别视频，MP4 走文本判定，结果为 `unsupported`。文件变化、缺失、受限或格式不支持分别使用既有预览状态。

成功响应沿用空正文的 `ready` shape，额外且精确携带 `video: { address, mediaType, sizeBytes, version, securityEpoch }`，其中 mediaType 固定为 `video/mp4`，其余字段与图片相同。Renderer 把地址直接交给播放器，不先收完整个文件。Host 同时只有一份视频、音频或 Office 文档整份读入，视频和音频从读取到写完副本为止，[Office 文档](#office-document-preview)到副本释放为止；这时又来一份就回答 `busy`。交付之后由副本供播放，没有期限，暂停多久都能接着播，也不再占在途名额；视频和音频合计最多 4 份，再多回答 `error` 并带 `reason: "capacity"`。离开保留区域、Task 或引用失效、断连及安全代次改变时释放副本；Renderer 的释放请求没有送达就再发一次。地址与副本都不持久化。

#### Audio preview

同一个 `metawork.files.preview` 对任何工作区文件身份（`reference`、`output`、`workspace`）识别音频：12 字节至 64 MiB，文件头是带 ID3v2 标签或直接以 MPEG Layer III 帧开始的 MP3、`RIFF`/`WAVE`、主品牌为 `M4A ` 的 `ftyp`，或 `fLaC`。这四种是 WebView2 与最低支持版本的 WKWebView 都能播放的；Ogg、WebM、AIFF、CAF 和裸 ADTS AAC 不是两边都能播放，走文本判定。只看文件头，不保证其中的编码能解。附件身份不识别音频。

成功响应沿用空正文的 `ready` shape，额外且精确携带 `audio: { address, mediaType, sizeBytes, version, securityEpoch }`，mediaType 为 `audio/mpeg | audio/wav | audio/mp4 | audio/flac`。`image`、`video`、`audio`、`document` 至多出现一个。凭据检查、名额、安全代次与释放规则与视频相同，读取的一份名额和交付的 4 份由视频和音频共用。

#### Office document preview

同一个 `metawork.files.preview` 对任何工作区文件身份识别 Office 文档：最后一个扩展名是 `docx`、`docm`、`xlsx`、`xlsm`、`pptx` 或 `pptm`（ASCII 大小写不敏感），并且文件头是 ZIP，或加密文档使用的复合文件（CFB）。Host 不解包，也不判断里面是不是这种文档，由 Renderer 的显示组件判断。扩展名对、文件头不对的按内容走图片、音频或文本判定。附件身份不识别文档。至多 64 MiB，超过时回答 `unsupported` 并带 `reason: "document_limit"`。

成功响应沿用空正文的 `ready` shape，额外且精确携带 `document: { address, mediaType, sizeBytes, version, securityEpoch }`，mediaType 是 DOCX、XLSX 或 PPTX 的 MIME type，启用宏的按同类文档给出，其余字段与图片相同。Renderer 与图片一样用 `fetch` 一次取完、随即释放副本，字节数不符按读取失败处理。

文档占用视频和音频共用的那一个整份读取名额，直到副本释放，期限和在途名额与图片相同，不计入播放的 4 份。这样交付出去的副本不会多于 Host 为它们准备的位置。Renderer 在一个窗口里为打开的标签合计最多保留 256 MiB 文档字节，超过时显示 `capacity` 的说明；关闭标签、切换 Task、连接替换和安全代次变化时释放，解析出的内容随之销毁。

### File description command

`metawork.files.describe` 是异步 command，request 与 File preview command 相同，精确为 `{ generation, previewId, target }`，`previewId` 共享连接内单调递增空间；取消使用 `metawork.files.preview.release`，没有 grant。它回答这个文件现在是图片、视频、音频还是文件、多大、能不能预览，结果精确为：

```json
{ "state": "ready | busy | missing | restricted | changing | error", "file": null }
```

只有 `ready` 携带 `file`，按 `kind` 精确取下列一种，`sizeBytes` 是 canonical decimal `u64` string，尺寸是 1–16384 的整数：

```json
{ "kind": "image", "sizeBytes": "10485760", "width": 1600, "height": 1200 }
{ "kind": "video", "sizeBytes": "1546" }
{ "kind": "audio", "sizeBytes": "417" }
{ "kind": "file", "sizeBytes": "51712", "previewable": true }
```

描述就是不交付正文的预览：同一个 lane、同一次读取、同一段判定，读完只留下结论，正文和图片字节在 worker 上清零释放。图片是能内联显示的那些，包括超过 WebView 上限、但在派生上限内的图片，尺寸是原图头部声明的尺寸；视频按 [MP4 preview](#mp4-preview) 的规则，只看头部，不读正文、不占视频资源；音频按 [Audio preview](#audio-preview) 的规则，同样只看头部；其余都是文件，`previewable` 表示同一文件的 `workspace` 预览能不能显示内容，超过派生上限的图片、动图、超过上限的 Office 文档和不合格的文本为 false；上限内的 [Office 文档](#office-document-preview)只看名字和文件头就为 true，是否损坏或加密要到显示时才知道。不是普通文件、路径或授权不符为 `restricted`。除 Office 文档外，判断只看当前内容，不看扩展名；结果不携带正文、路径、摘要，也不携带能否在默认应用打开。描述不做正文凭据扫描，因为没有正文离开 Host；真正预览时的脱敏与拒绝不变。描述图片读取的源文件占用派生额度直到 worker 判完，不占原图名额；额度不够时为 `busy`，Renderer 退避重试。

### Workspace file browsing commands

`metawork.files.listDirectory` 是异步 command，精确接收 `{ generation, previewId, taskId, workspaceId, workspaceEpoch, path }`。前五项是 canonical decimal u64 string，Task identity 非零。`previewId` 与 File preview command 共享连接内单调递增空间；`path` 的规则与 `workspace` 文件身份相同，只有列目录可以用空 `path` 表示根目录。它不接受 Run/reference identity、物理根路径或 URI。

Host 以 [File target](#file-target) 的同一套工作区规则解析目录，通过后向同一 File Preview lane 提交 owned 输入。目录与工作区路径逐段拒绝 symlink/reparse 跳转；目录只列一层普通文件与目录，不返回链接或其他特殊文件。worker 在最多观察 4096 个条目、保留 512 项或累计 64 KiB 文件名时停止，达到边界以 `truncated` 说明，不能声称列出全部文件。

目录精确返回 `{ state: "ready" | "busy" | "missing" | "restricted" | "error", entries: [{ name, kind: "file" | "directory" }], truncated, redacted }`。`name` 是单个合法路径段；Renderer 不从展示文字扩大读取权限。仅 ready 可包含 entries 和 true flags。已知凭据命中的名称整体省略并标记 redacted；结果交付前以同一身份重新解析，失效时整份结果清空。每次刷新独立重新授权。

Renderer 的目录缓存与请求绑定 Task、Workspace id/epoch、连接和安全代次；关闭 Task、工作区失效或换代后旧结果不可显示。隐藏视图可保留同一有效 Task 的目录数据，不自动轮询。每个 Task 会话最多缓存 64 个目录，超限明确提示用户刷新；刷新清空缓存及展开状态。目录与打开文件的请求共享准备并发和取消链路，不新增持久读取授权。

### Media commands

可预览媒体按来源注册，每一类身份自带授权依据。工作区文件的查看器档使用 File preview command，附件这类不在工作区内的来源使用自己的 command 并精确接收一个 typed target；缩略图档对两类来源都使用同一个 `metawork.media.thumbnail`。账号头像是第三类来源，只有缩略图档，见本节末。附件 target 有两种：草稿，和 Task 已接收的一条消息里的附件：

```json
{
  "kind": "draftAttachment",
  "token": "0c1d2e3f405162738495a6b7c8d9eafb0c1d2e3f40516273"
}
{
  "kind": "messageAttachment",
  "taskId": "3",
  "message": { "kind": "submission", "operationId": "op-7" },
  "index": 0
}
```

`message` 是这条消息唯一的身份，精确为 `{ kind: "submission", operationId }` 或 `{ kind: "run", runId }`：投影里带 `submission` 的消息用前者，没有的用后者。身份从等待到执行、重启前后不变，Renderer 不按状态或显示位置换地址。

`kind` 必填且只接受在册名称，每种 kind 的字段集合精确，不接受省略、额外或替代字段：草稿 target 没有 `taskId`，Task 侧 target 没有 `token`，两种消息身份不能混用，也不接受 target 之外的扁平 token。`token` 是文件 attachment commands 签发的同一 48 字符小写十六进制 grant，绑定当前 connection/window 且一次性。`taskId`／`runId` 是非零 canonical decimal u64 string，`operationId` 是既有 1–64 字节可打印 ASCII 操作标识，`index` 是该消息内附件的位置，必须是 0 到单条消息附件上限减一之间的整数。未在册的 kind、格式非法的 token、缺失或多余的字段一律 fail closed 为 Bridge error；本连接不持有的 token 返回 `missing`，因为草稿被发送或移除不是协议违规。

本地添加的草稿附件在 New Task 也可凭 grant 请求；引用对话文件取得的 grant 同时要求来源 Task 的原目标在当前安全代次下仍获授权；安全代次推进后按新代次重新核对，推进本身不使它失效。两种来源的图片均读取 Product 私有 store 中的暂存字节；引用的非图片工作区文件不复制，也不是媒体目标。Task 侧 target 不交换 grant：授权依据就是 command 本身已经校验的 connection/window，加上 Product 侧该消息记录仍登记着可解码的持久化标识且未被脱敏；Host 不据此开放下载或重新发送。记录不存在、Run 不再投影、用 Run id 寻址带提交的 Run、提交已不在等待（已取消或失败）、位置不是图片、记录已脱敏、Task 正在删除，或该图片是登记标识之前发送的，一律返回 `missing`——Task 里没有那张图片不是协议违规。附件位置是 Renderer 已经显示的顺序，标识本身始终留在 Product 内，不进入投影。

`metawork.media.thumbnail` 是异步 command，精确接收 `{ generation, previewId, target }`，`previewId` 与 File preview command 共享连接内单调递增空间。target 是一个 [File target](#file-target)，或上面两种附件 target 之一，各自的字段规则不变。它交付缩小版：

- 附件：Host 在 staging 时从同一张图派生的小图。草稿来自内存，已发送的来自随消息写入 Product store 的同一份派生物，一次有界读取；不读原件、不解码图片，在请求内立即回答。单件是 PNG，最长边不超过 256px、编码字节不超过 160 KiB。
- 工作区文件：File Preview worker 从文件的当前内容派生，不落盘，答完不留。最长边不超过 1024px、总像素不超过 1048576、编码字节不超过 384 KiB；没有透明像素时编码为 JPEG（质量 85），有透明时为 PNG，超出字节上限就等比再缩。派生上限、解码方式与额度同 File preview command；它不占原图名额。文件不是图片时回答 `unsupported`，超过派生上限时为 `unsupported` 并带 `reason: "image_limit"`，动图带 `reason: "animated_image"`。

ready 精确返回：

```json
{
  "state": "ready",
  "thumbnail": {
    "mediaType": "image/jpeg",
    "sizeBytes": "41234",
    "width": 1024,
    "height": 576,
    "sourceWidth": 3840,
    "sourceHeight": 2160,
    "securityEpoch": "7",
    "dataBase64": "…"
  }
}
```

`mediaType` 是 `image/png` 或 `image/jpeg`；只有账号头像是 `image/webp`。字节与安全代次是 canonical decimal u64 string，尺寸是正整数，`dataBase64` 是该字节数的标准 Base64。`sourceWidth` 与 `sourceHeight` 必填，是原图按 Exif 转正后的尺寸（最长边不超过 16384）；附件的派生物不记录原图尺寸，两者同为 null。非 ready 精确返回 `{ state: "busy" | "missing" | "restricted" | "unsupported" | "changing" | "error" }`，只有 `unsupported` 可以另带上述 `reason`，且都不得携带 `thumbnail`。`busy` 表示派生额度或 lane 名额不够，Renderer 以新的 `previewId` 有界退避重试。

这一档没有地址：一次响应整件交付（384 KiB 的 Base64 低于 SDK 1 MiB 的异步响应上限），Host 在调用之间不持有字节，因此它结构上不占原图槽位，而不是靠额度记账留出空间。还在派生的请求可以用 `metawork.files.preview.release` 取消，已回答的无需释放。它的凭据检查扫描**被交付的派生字节**，一次扫完，没有跨块边界；派生是重新解码再编码，原件的容器 metadata（EXIF/XMP/文本块）不会进入结果，所以扫描未交付的原件保护不了任何东西。两档都不声称能识别画面内容里的密钥：截图里的 token 是字形而非字节，既有查看器档同样如此，这不是本能力引入的暴露面。

`metawork.media.preview` 是异步 command，精确接收 `{ generation, previewId, target }`，只接受两种附件 target，`previewId` 与 File preview command 共享连接内单调递增空间。它是同一个查看器档：response shape、原图描述符、超出 WebView 上限时的适配版与 `original`、派生上限、预览地址、`metawork.files.preview.release`、2 份 / 20 MiB 的额度与 30 秒期限全部沿用，只有 target 的授权依据与字节来源不同。Host 在交付前及每次按地址读取时重新证明该目标仍成立：草稿 target 要求该草稿仍拥有同一 staged 原件，批次被 Task 借用或附件被移除后目标即不再解析，下一次读取时副本当即释放，不再交出一份已经改变归属的文件；Task 侧 target 要求该 Task 仍可读，已接收的原件不再易手，而清洗改写了展示内容，或期间取得此前未知的 credential，都会推进安全代次，交付与按地址读取本来就据此拒绝。原件被 staging 分类为图片，若读取时已不再是图片则返回 `unsupported`，这一来源不得回落到文本正文路径。

账号头像 target 精确为 `{ "kind": "accountAvatar", "revision": "3" }`，`revision` 是 Account projection `avatarRevision` 给出的非零 canonical decimal u64 string，只用于 `metawork.media.thumbnail`；`metawork.media.preview` 收到它按 payload 错误拒绝。授权依据是该 revision 仍是 Account 此刻显示的那一张：Host 从 Account 内存中借出这次应答的字节，不读盘、不派生、不重新编码，在请求内立即回答；revision 不再是当前值（换了头像、换了账号、退出登录）时返回 `missing`，Renderer 等下一份 projection 的新值再请求。ready 的 `mediaType` 精确为 `image/webp`，字节不超过 128 KiB，尺寸不超过 1024 px，`sourceWidth/sourceHeight` 为 null；凭据检查同样扫描被交付的字节。Renderer 把它与连接、安全代次、账号和 revision 绑定，任一变化即释放，期间显示中性人像。

Renderer 为缩略图档使用独立准入（最多 3 个在途、32 个排队），不与查看器档的 2 个准备名额竞争；派生资源登记在同一窗口图片池（32 张 / 40 MiB / 33554432 像素）并服从同一安全代次失效规则，离开保留区域即释放。池内资源按 target 自身的身份区分，同一条消息内的两张图片是两份资源。原件字节数已随 chip 投影给 Renderer，因此超过派生上限 64 MiB 的附件不提供查看入口，只显示缩略图；超过 10 MiB 的附件在查看器里看到适配版；像素、动图等只能在读取后判定的限制仍由查看器档的既有状态说明。

已发送消息的每个图片 chip 另有一个必填布尔事实，说明 Host 还能不能为它提供媒体；非图片附件没有这个字段。该事实为 false 的 chip 保持既有元数据形态，Renderer 不得据此构造 target，也不得按名称、大小或任何其他投影字段猜测一个可能存在的标识。

### File changes diff command

`metawork.files.diff` 是 revision 1 command catalog 中的异步 command，不出现在同步 handler registry。request 精确为 `{ "taskId": "17", "runId": "23", "fileChangeId": "task:17:run:23:change:1" }`；三个字段均不可省略，Task/Run 必须是 canonical decimal `u64`，change id 必须是 1–128 bytes opaque identity。Renderer 不提交路径、artifact locator、digest、range 或读取上限；Host 只在精确 Task + Run 内解析 change id。

response 是以下 closed union：

```json
{ "status": "ready", "content": "...", "complete": true, "redacted": false }
```

```json
{
  "status": "unavailable",
  "reason": "not_recorded | capacity | missing | corrupt",
  "content": ""
}
```

只有 `ready` 携带 credential-safe unified diff。`complete` 只说明 AgentCore 对该条 diff 没有声明截断，不等价于 Run observation complete；`redacted` 表示 Host 已替换至少一个 credential。`not_recorded` 覆盖没有 artifact reference、请求 identity 已 stale 或 owner 已消失；`capacity` 表示有界读取 lane 没有接纳请求；`missing/corrupt` 分别表示已记录 artifact 不存在或 identity/size/digest/UTF-8 校验失败。unavailable 不得携带部分正文。

Product Control 使用 File Changes 专用 bounded artifact lane 按 reference 读取，不扫描 Workspace 或 Git。异步 completion 在跨 Bridge 前重新校验 Task、Run、change 与 artifact identity 仍一致；Task/Run 切换、删除、shutdown 或 reference replacement 后的旧结果只能返回 `not_recorded`。任一已接纳请求必须恰好一次 terminal response；正文和 retained payload 必须落在 Native SDK async response 与 shutdown 上界内，不进入 Snapshot、Task persistence、日志或 Renderer 缓存。

`metawork.files.changes` 是同步请求，按页列出一个 Task 每个可见 Run 的 File Changes，包括正文未加载的历史 Run。精确输入 `{ "taskId": "17", "after": null }`，`after` 不可省略：`null` 从头读，否则是上一页的 `next`，即 `{ "runId": "9", "order": "41" }`，两者都是非零 canonical decimal `u64`。结果精确为：

```json
{
  "runs": [{ "runId": "9", "changes": [] }],
  "next": { "runId": "9", "order": "41" }
}
```

`changes` 的每一项与 Run 投影里 `fileChanges.changes` 的同名对象完全相同，脱敏和 `outputRegistrationAdmitted` 也由同一处判定；只有路径、种类和大小，不含差异正文。Run 按先后排列，Run 内按 `order` 递增；没有改动的 Run、被编辑重发取代的 Run 不出现，因此每个 `changes` 都不为空。一页的编码不超过 256 KiB，放不下时停在完整的记录上，同一 Run 可以在下一页接着出现；`next` 是本页最后一条记录，没有更多时为 null。续读只比较 Run 与 `order` 的先后，期间 Run 被取代不影响。Task 已不存在时 `runs` 为空，不是错误；关闭期间或没有安全代次时请求失败。Run 的提交时间和用户原话摘要由 `taskPage.runManifest` 提供，不在这里重复；已加载的 Run 以 Task 投影为准，清单里的 Run 内容变化由 manifest 的 `contentVersion` 得知。

### 文件 attachment commands

根 `capabilities.attachments` 精确为 `{ enabled, imageFormats, maxFiles, maxFileBytes, maxStagedBytes }`。`enabled` 为 boolean，`imageFormats` 在开放时精确为有序 `png | jpeg | webp` 数组，表示当前可发送的图片分类；其他 limit 是 canonical decimal `u64` string。`maxFiles` 解释单消息/单批数量，不投影全局记录容量。Renderer 只用该对象解释入口和本地 admission，Host 对 command 重新执行全部限制；所有已支持图片与其他文件共用 `maxFileBytes`；原件字节计入暂存配额，模型输入的预览/引用预算不投影成第二个文件大小上限。store 或图片能力不可用时 `enabled=false`。

成功的 `metawork.events.connect` 响应增加 `attachmentInput = { mode, maxChunkBytes }`，拒绝响应不带该字段。Application 选择拖放入口 `mode = native_paths | file_bytes`；Windows 拖放使用 `file_bytes`，其他平台拖放使用 `native_paths`。mode 只选择拖放入口，不限制统一添加协议接收本次粘贴 File 的字节。`maxChunkBytes` 是非零 canonical decimal raw-byte 上限，不能超过单次 Bridge frame 预算；它只约束字节入口，不是 Product capability。Renderer 每个平台只消费一个拖放入口，不监听另一入口作重试或超时 fallback。

新的添加操作使用 revision 1 上的四个 async command。整批 key 精确为非零 canonical decimal u64 string 的 `{ generation, batchId }`，绑定当前 window/connection。`beginAdd` 精确接收 key、可选 JSON u32 `remainingFiles` 与 `source`：`{ kind: "picker" }`、`{ kind: "native_paths", paths }` 或 `{ kind: "file_bytes", files: [{ name, sizeBytes }] }`；路径仅能来自当前 Native drop，并须匹配 handshake 的 `native_paths` 模式；`file_bytes` 在两种拖放模式下均可使用，DOM 字节仅能来自按当前平台模式开放的拖放 File 或普通 Composer 本次显式粘贴的图片 File，不得由 Renderer 主动读取剪贴板或任意路径建立。`remainingFiles` 只收紧本次单批数量上限，Host 按 `min(maxFiles, remainingFiles)` 接受；缺省沿用单批上限，0 返回 `too_many_files`，null、错误类型或非 u32 整数字面量属于非法 payload。当前 Renderer 传入冻结草稿的剩余名额；Host 在数量已知后、资源检查及复制前执行校验，picker 打开前不因全局资源耗尽拒绝。当前 Task 中引用会话文件时，source 为 `{ kind: "workspace_file", target }` 或 `{ kind: "message_file", attachment }`。target 使用 FileTarget，attachment 仅接受 messageAttachment 媒体目标的消息身份和附件序号；不可传路径代替目标或引用其他窗口的草稿。picker、会话文件与路径在最终整批准备结束后返回 ready/cancelled/rejected；字节来源只有完整预留并初始化 writer 后才返回 accepted。

`appendAdd` 精确接收 key、JSON u32 `fileIndex`、canonical u64 string `offset` 与 `dataBase64`，只允许连续文件、连续 offset 和单块上限；worker 实际写入完成后返回 accepted/cancelled/rejected。`finishAdd` 只接收 key，在 worker 完成原件长度校验和同步及 Native loop 图片准备后，整批原子发布 ready/cancelled/rejected；ready 沿用既有 descriptor。新拒绝原因在既有文件原因上增加 `invalid_transfer | stale_transfer | input_busy | cleanup_failed`，不新增 Snapshot 状态或轮询接口。

`cancelAdd` 只接收 key。取消先撤销 writer admission，等待在途 job 关闭句柄，再撤销未消费 grants 并清理候选；只在确认静止且物理清理完成后返回 `{ status: "cleaned", released: boolean }`，删除失败返回 `{ status: "cleanup_failed" }`。未知/已清理 key 的 released=false 不得掩盖该批次的活 writer 或 cleanup debt；借用和已消费原件受 Product 的 Task 消息与 Run 所有权保护。取消先于 begin 通过有界高水位拒绝迟到请求。每个 async responder 恰好结算一次，pending 输入收到 cancelled，已完成 responder 不重复结算。begin 与 finish 无固定短超时，单块和 cancel 使用既有有界 transport budget；取消结果未知立即替换连接，Renderer 清除旧连接未发送附件并保留文字，Host ledger 不因此重置。不自动重试、重放或建立 Host TTL。

既有 revision 1 命令及其 sync/async 语义保留为同一 Product 资源核心的薄适配；旧字节协议与新协议不能交叉驱动同一 writer。旧拒绝原因不增加新名字：input_busy 映射 staging_capacity，cleanup failure 作为 command failure。原件、配额及债务的 owner 与物理清理不变量见[Product 附件合同](product-architecture.md#26-文件-attachment-staging)。

`metawork.attachments.choose` 是 revision 1 async command，只接受空对象。Application 在当前 source/window authority 下打开不限制扩展名的原生多选 picker。`metawork.attachments.addDropped` 是同一 revision 的 async command，payload 精确为 `{ paths }`；`paths` 是 Native SDK `drop:files` 事件给 Renderer 的非空绝对路径数组，Renderer 只能在当前事件处理中提交，不得缓存或投影。Bridge 对路径数量、编码和总字节有界校验。路径入口随后由同一个 Product Control attachment lane 完成整批 staging，结果严格为以下三种之一：

```json
{ "status": "cancelled" }
```

```json
{
  "status": "ready",
  "attachments": [
    {
      "token": "opaque",
      "kind": "image",
      "format": "png",
      "displayName": "diagram.png",
      "sizeBytes": "42"
    }
  ]
}
```

非图片文件 entry 不含 `format`：

```json
{
  "token": "opaque",
  "kind": "file",
  "displayName": "notes.txt",
  "sizeBytes": "42"
}
```

```json
{
  "status": "rejected",
  "reason": "unsupported_type | file_too_large | too_many_files | staging_capacity | read_failed | file_changed | shutting_down"
}
```

`attachments` 在 ready 时非空且保持入口顺序；entry 是严格 tagged union：`kind=image` 必须带已发布 `format`，`kind=file` 禁止 `format`。token 是 Bridge-owned、不可猜、connection/window/document-generation-bound 的一次性 grant，不是 Product identity 或路径。整批任一候选失败只能返回单一 rejected 并释放全部 candidate，不返回 ready 与 rejected 混合集合。

`file_bytes` 模式使用同一 revision 的四个同步 typed commands。它们只在当前连接和实际 source window 下接受调用，Host 在主线程线性化生命周期；不接收 Renderer 提供的 window identity：

| Command                              | 精确 payload                                             | 结果                                 |
| ------------------------------------ | -------------------------------------------------------- | ------------------------------------ |
| `metawork.attachments.beginReceive`  | `{ generation, batchId, files: [{ name, sizeBytes }] }`  | `{ status: "accepted" }` 或 rejected |
| `metawork.attachments.appendReceive` | `{ generation, batchId, fileIndex, offset, dataBase64 }` | `{ status: "accepted" }` 或 rejected |
| `metawork.attachments.finishReceive` | `{ generation, batchId }`                                | 上述 ready 或 rejected               |
| `metawork.attachments.cancelReceive` | `{ generation, batchId }`                                | `{ released }`                       |

`generation`、`batchId` 是非零 canonical decimal u64；`sizeBytes`、`offset` 是 canonical decimal u64，offset 可为零。`fileIndex` 为零起始 JSON u32，必须对应当前接收文件。batchId 由 Renderer 在 begin 前按连接单调分配；Host 用有界水位拒绝重复或迟到 begin，包括 cancel 先到的批次。每次只传一个原始块，等 accepted 后才读下一块；文件顺序、offset、声明长度和 Base64 必须严格一致，不接受空块、重复、跳跃或超限数据。Host 根据接收字节分类，不信任 MIME/扩展名；不把 DOM File 冒充具备本地路径身份验证的文件。begin 在读取前预留整个批次的 Product 配额，finish 才发布 grant。资源拒绝复用上述 reason；传输顺序或内容错误为 `invalid_transfer`，未知/过期批次为 `stale_transfer`。畸形 wire、错误 source/window/generation 属于 Bridge command failure。

cancel 释放本批 Product 接收资源或本批已发布但未消费的 grant；未知批次返回 released=false，并阻止同 ID 的迟到 begin。它不能撤销已接纳 Run，也不能释放其他 generation 的批次。begin/append/finish 不自动重试；客户端超时、读取错误或用户取消都定向 cancel，无法确认清理则替换现有 connection，清除旧附件并提示重新选择。断连、document replacement、关闭和 shutdown 必须释放全部接收资源。Host 不新增 TTL 或定时重试；冻结 Renderer 最多保留一个配额内批次直到显式或生命周期清理。完成响应迟到不得在已取消 UI 操作中插入 chip；移交草稿后则由既有 attachment release/consume 负责。

`metawork.attachments.release` 是同步 revision 1 command，payload 精确为 `{ token }`，返回 `{ released }`。它只撤销当前 connection 拥有且尚未 borrowed/consumed 的 grant；未知、stale 或已经释放的 token 返回 released=false，不泄露其他 connection 的存在性。disconnect、document generation replacement 与 shutdown 必须等价释放该 connection 全部 grant。

## Skill 管理

### Skill directory discovery

工作台的 context 和 workspaces 块只含工作台与目录摘要。管理块选择 skills 时返回持久化健康、启用策略健康与导入操作。Task 页面保留该 Task 的 pinned catalog。

`metawork.skills.readScope` 在当前窗口连接上读取一个范围。payload 为 `{ generation, securityEpoch, reader, scope, workspaceId, expectedWorkspaceEpoch }`。`reader` 为 `composer` 或 `management`。`workspace` 携带目录 id 和 Renderer 所见的 epoch。范围现在能否读取只由 Host 判定：Manual 目录须已授权，`management` reader 的 `workspace` 请求仅接受 Manual 目录；Automatic 目录只供其交互 Task 的 Composer 读取，须授权可用且该 Task 尚未进入删除流程，Session 尚待恢复时也可读；目录不存在或 epoch 已变化时不可读。`personal` 与 `closed` 的两个目录字段均为 null。`closed` 释放该 reader 在请求 epoch 或更早取得的订阅，并返回 null。安全 epoch 改变后，在同一范围继续读取会更新该订阅的 epoch。切换范围会替换旧订阅，断连释放连接的订阅。打开返回 `{ available, catalog, sourceDiscovery, management }`。可读时 `available` 为 true。不可读时 `available` 为 false，其余三项为 null；这是正常结果而不是命令失败，Host 保留该订阅，Renderer 显示不可用目录、不提示读取失败。只有真正的读取失败才以命令错误返回，Renderer 提示时不展示 Host 错误名。管理读取的 `management.assets` 只含本范围资产，Composer 的 `management` 为 null。冷读先返回 loading。`capabilities.composerSkillVersion` 和 `managementSkillVersion` 是当前连接各 reader 的不透明版本。扫描完成、该范围的权威数据变化，或该范围在可读与不可读之间转换后，对应版本改变，Renderer 根据对应版本重读，不自行推断可读条件。切换范围、授权、安全 epoch 和用户重试也可触发读取。`workspaces` 只包含目录摘要，登记时校验该数组的实际编码字节。

`sourceDiscovery` 是 nullable 根检查数组。非 null 时分别含一个/两个标准根：个人 `agents.user.default`，Workspace 额外包含 `agents.workspace.default`；每项 `{ sourceId, state, reason }`，state 为 `checking | missing | checked | error`，reason 仅 error 时为 `unreadable | unsupported_entry | changed`。无可用 base 或非已授权 Manual Workspace 不得伪造检测结果。checked 只表示根检查通过；Skill winner、冲突和查询健康仍消费既有 catalog。共享 `SkillCatalogView` 与 Task pinned catalog shape 不扩展。不提供兼容目录设置、来源写入或恢复 command，management 不发布来源设置。

`management.assets[].sourceKind` 为 `local_package | local_directory | builtin | external`。`builtin` 仅用于管理投影，须由 Host 核验内置目录的精确 Core 来源、查询范围与贡献身份。内置项无 `installId`，`managementState` 为 `externally_managed`，导出、重新导入、卸载与重试权限为 false。启停继续按现有 catalog 与用户策略授权。

`management.assets[].origin` 为 null 或 `{ ecosystem: agents, scope: personal | project }`；由 Product 通过精确来源关联提供，不代替 asset 的 policy context 或 sourceKind 导入方式。未知 origin 不允许猜测。未登记的个人 `agents` 来源可由 Host 另行授予 `canUninstall`。其他文件操作权限仍由受管资产提供。

`management.assets[].scope` 精确为 `{ kind: personal | project | external, workspaceId }`，project 时 `workspaceId` 非空，其余为 null；asset 不携带 Workspace epoch。Renderer 只按 `workspaceId` 把 project asset 归入 `workspaces[]` 中的 Workspace；所有携带 `expectedWorkspaceEpoch` 的 command 必须取同一 snapshot 中该 Workspace 的当前 `epoch`。

### 启停、导入、卸载与恢复

`metawork.skills.setEnabled` 是 revision 1 内的原地 hard cut command。payload 精确为 `{ scope, workspaceId, expectedWorkspaceEpoch, skillPolicyKey, state, expectedCatalogRevision, expectedSelectionRevision }`：`scope = personal` 时两个 Workspace 字段必须为 null 且 `state = enabled | disabled`；`scope = project` 时两个 Workspace 字段必须是已授权 Manual Workspace 的 canonical identity，且 `state = inherit | enabled | disabled`。`skillPolicyKey` 必须属于对应 current catalog，不能用易随内容变化的 concrete `skillId` 代替。成功返回 `{ applied: true, selectionRevision, reason: null }`，业务拒绝返回 `{ applied: false, selectionRevision: null, reason }`；非法 shape、越权或非 canonical identity 仍 fail closed。按范围读取的 catalog 与 Task pinned catalog 均 含 nullable `selectionRevision`，每个 descriptor 含 effective `enabled`；ready/degraded catalog 的两份 revision 均非空，其他状态均为 null。`skillManagement` 含 `enablementAvailability`，asset 含 nullable `skillPolicyKey`、nullable effective `enabled`、nullable `enablementState`、`canSetEnabled` 与 nullable `selectionRevision`；Personal 的 state 只取 enabled/disabled，Project 的 state 可以 inherit。管理 authority 与 enablement authority 分离，能够精确映射当前 catalog member 的 external asset 也可启停，文件操作权限仍须通过独立的管理授权。

Skill management 使用同一 revision 1 数据面发布 bounded preview/detail/projection 与 typed import/export/reimport/uninstall mutation；command catalog、Zig DTO、TypeScript runtime decoder、snapshot fixture 和 automation 必须完全一致，不建立第二 transport 或局部 revision。

`skills.uninstall` 精确接收 `{ installId }`；`skills.uninstallExternal` 精确接收 `{ skillId, expectedCatalogRevision }`。两者沿用同一 mutation 响应。未登记项需要 `canUninstall`、个人共享目录的来源证明及当前个人 catalog 中的精确身份。Host 拒绝过期 revision、已登记目标、内置与其他来源；payload 不接收路径。

`skills.detail` 成功响应的 `definition` 是只读展示用的作者正文。Host 去掉文件头部元数据和由 MetaWork 写入的精确资源定位说明。导入预览继续呈现源定义，已安装文件与导出包继续遵循 Product artifact 合同。

`skills.chooseImport` 精确接收 `{ kind: package | directory, target }`。target 精确为 `{ kind, workspaceId, expectedWorkspaceEpoch, installId }`，四字段必填；personal 三个 identity 为 null，project 只携带非空 Workspace id/epoch，reimport 只携带原 installId。Host 原生 picker 不使用普通短 command timeout。取消返回 `{ status: cancelled }`，准备失败返回 `{ status: rejected, reason }`；成功返回 `{ status: prepared, previewId, operationId, preparationRevision, sourceKind, scope, effect, installId, invocationName, displayName, description, definition, fileCount, totalBytes, blocker }`。scope 精确为 `{ kind: personal | project, workspaceId, workspaceEpoch }`，personal 两 identity 为 null；effect 为 create、update 或 replace_directory，只有 update 含非空 installId。正文和 metadata 由 Product 安全投影；不得携带源路径或摘要。

`skills.prepareImport` 精确接收 `{ previewId, preparationRevision, target }`，对有效 grant 改选 typed 目标后返回同一 prepared/rejected shape；target 为 null 只放弃尚未提交的准备，返回 cancelled，不取消任何 transaction。改选只推进 preparationRevision，不延长原 grant 的五分钟有效期。`skills.install` 与 `skills.reimport` 精确接收 `{ previewId, preparationRevision, confirmation: create | update | replace_directory }`，后者只接受 update。目标由 Host 准备记录拥有，不接收 scope、installId、allowReplace 或 raw path 的替代 payload。所有 identity/revision 采用 canonical decimal u64 string，installId 沿用 opaque hex identity；格式错误 fail closed。

Bridge 先核验 window/connection/grant/revision，再由 Product 完成生命周期、Task 静止和准备校验，最后在同一同步调用中一次性消费 grant 并提交。接纳前 busy/容量不足保留仍有效 grant，消费后失败不复活。断连、新来源和显式放弃撤销未提交准备；已提交事务独立收口。mutation 继续返回 `{ accepted, installId, verificationPending, reason }` 的既有互斥 shape；pending 不是成功可用，transport 失败不得自动重放。

`skillManagement.importOperation` 必填，值为 null 或有界最近事实 `{ id, preparationRevision, effect, phase, scope, installId, invocationName, reason, canConfirm, canDiscard, blocker }`。phase 为 prepared、pending_verification、ready、rolled_back、recovery_required、rejected、cancelled、outcome_unknown；同步提交不伪造后台 progress。canConfirm/canDiscard 只表示 Product 当前准备资格，不替代 Bridge grant 有效性；非 prepared 不可确认或放弃。结果不持久化、至多一份，查询不推进事务；Renderer 以 operationId/revision 关联命令和投影，并丢弃失效 audience/连接/范围的迟到预览。typed reason 的闭合集合由 Product ImportReason 与严格 wire decoder 对齐，来源读取、定义缺失/歧义/格式、布局、路径、类型、归档损坏、超限、源/目标变化、准入拒绝、文件失败和 outcome_unknown 必须保持可区分。

Skill asset 的 `managementState` 包含派生的 `recovery_required`，不改变持久化 Asset.state 或事务 phase。该状态必须有 installId，并关闭 canExport/canReimport/canUninstall；canRetry 仅可在 management ready 且 Host 的当前恢复/验证准入成立时为 true。现有 Retry command 不变，其物理恢复与验证分派由 Host 决定；ready/external 或 store 不可信时不得宣称可 Retry。恢复、原操作错误与全局 revision 发布的关系由 [Product 架构](product-architecture.md#24-skill-authority-与本地资产)定义。

## MCP 服务与安装

MCP 管理使用同一 revision 1 snapshot 与 command 数据面，原地 hard cut 为 transport-discriminated catalog：既有 typed server commands 之外提供 `metawork.mcp.applyConfiguration`，payload 为 `{}` 或 `{ serverId }`：前者显式重开全部失败结果，后者只重开指定 canonical Desired 成员的失败结果，其他成员的失败不会随之重试；不得暴露 generic upsert 或第二 OAuth callback data plane；手动 header/env/client secret 只允许经 captureSecret 专用 payload 提交；HTTP create/update 可显式携带 `sensitiveEndpoint: true`，此时 endpoint 是 password 表单的一次性 secret 输入，Host 立即交给凭据事务，Bridge 不记录、缓存或投影。未标记地址仍执行公开字段校验。既有逐服务 command 携带 canonical decimal `expectedDesiredGeneration`，create 以外还携带目标 `serverId`；`applyConfiguration` 按上述独立 payload 规则重试 Host 当前配置；create/update 仍只接收结构化 command + ordered arguments 或严格 HTTP endpoint，不接受 shell string。`applyConfiguration` 返回 `started | busy | rejected | unavailable`，只重试把 Host canonical desired 应用到正式 Runtime，不接受 Renderer 提供配置。完整精确命令集由 `app.zon`、Zig 与 TypeScript catalog 同步定义。

create 的结果为严格 `{ outcome, desiredGeneration, serverId }`；其他 mutation 不增加 serverId。`saved` 必须返回确认创建的稳定 identity 与 generation，`saved_recovery_required` 仅在 canonical target 已知时携带 id；其他结果的 id 为 null。Product 在 preparation 释放前取得 owned identity 回执，Renderer 不比较 snapshot 集合或按名称寻找目标。

公共 `context.execution` 为 `{ availability, restartAvailable, refusal? }`，所有 scope 均交付（#701）：availability 取 `available | held | deferred | paused`，是向执行进程发起请求此刻会遇到的启动策略（多次丢失后的保持、内存不足后的推迟、连续丢失后的暂停），restartAvailable 表示 `metawork.execution.restart` 能让此刻不会启动的请求重新启动，availability 为 `available` 时必为 false。它只描述当前状态；某一轮为什么丢失看该轮 terminal 的 `executionLoss`。`refusal = shared_folder_moved | shared_folder_unusable` 只在执行进程不肯按窗口给的设置运行、因此暂停启动时出现，这时 availability 必为 `paused`；前者是共享目录的位置和窗口启动时不同，后者是目录或它的规则用不了。Renderer 只在执行进程丢失的当前轮卡片上、availability 为 `paused` 且没有 `refusal` 时提供「重新启动」；有 `refusal` 时在对话上方说明原因和要做的事，只有 `shared_folder_moved` 同时提供「重新启动」，因为改回原位后它有用。

公共 `context.mcpConnectors` 精确为 `[{ namespace, displayName }]`，必填，所有 scope 均交付，供任何页面把工具调用的 `connectorNamespace` 换成连接器的显示名。它与 `mcp.servers` 来自同一份 Desired Registry：没有启用 MCP、没有连接器或保存结果未知时为空数组；`namespace` 不重复。显示名不能发布的连接器不进入名单，不退回内部 identity；`namespace` 含已知凭据的也不进入。连接器增加、改名或删除后 `context` block 的版本随之增加，停留在会话页的 Renderer 因此能更新已经显示的历史。名单计入 Snapshot 大小上界。

公共 `context.mcpInstallation` 精确为 `{ operations, notice }`，所有 scope 均交付。operations 的严格 shape 由 typed Bridge schema 拥有：绑定 server/Task/Run、revision 与 desired generation，包含安全显示名、阶段、分类失败、目标（HTTP 的 `targetOrigin` 或 STDIO 的可执行文件 `command`，另一项为 null）、可取消性和缺失凭据槽名称（该服务静态槽里尚无值的请求头或环境变量名），以及仅在失败分类为 `authorization_failed` 时非 null 的 `authorizationFailure`（与 server 同名字段同形）；不投影原始请求、完整敏感 URL、参数、凭据值或 locator。notice 为 null 或 `{ taskId, runId, action: add | remove }`，只绑定来源 Run，表示该 Run 的一次 `ManageMcp` 添加或删除没有被执行。Task 与 MCP 页消费同一操作事实，不解析工具文本。`metawork.mcp.cancelInstallation` 仅允许 `zero://app`，精确 payload `{ serverId, installationRevision }`，使用标准 MCP mutation result；旧 revision 不能取消后来操作。`captureSecret.slot` 可使用 `{ kind: installation_credential, name }`，继续要求 expectedDesiredGeneration、精确 server 和专用 password 输入，Host 验证安装处于等待凭据阶段且该服务的静态槽 `name` 尚无值，写入该槽（请求头去掉首尾空白后接在安装给的前缀后）；输入提交前、revision/generation/目标变化及离页均清除，不重放。旧 proposal、proposalId 与 dismissInstallProposal 不再是活跃 wire；手动 create 不附加提议身份。安装 ready 是完成历史，服务后续停用或目录失效由正常 MCP 管理状态显示，不把历史改写成连接中。

公共 `context.officeComponent` 精确为 `{ phase, reason, revision, version, python, bytes, installedBytes, received, cancelledStage, actions }`，所有 scope 均交付：phase 为 `not_installed | downloading | verifying | installing | ready | cancelled | failed | repair_required`；reason 只在 `failed`、`repair_required` 时非 null，取 `network | checksum | archive | no_space | storage | imports | blocked | timeout`；revision 是 u32 数字；version、python 是组件版本与 Python 版本；三个字节数是 canonical decimal u64 string；cancelledStage 只在 phase 为 `cancelled` 时可非 null，取 `downloading | verifying | installing`，说明取消时走到的阶段；actions 是组件提供给 Task 卡片的动作，只取 `install | repair | cancel`，不含重装，启动校验期间不含取消，应用没有组件安装器时为空。进度变化只改 context 块；阶段变化同时使 Task 页失效。`taskPage.officeRequest` 为 null 或 `{ runId, canDecline, canContinue, continueBlocker }`：runId 是该 Task 最新一轮，Renderer 严格校验它是 runManifest 的最后一项；两个布尔由 Task 按自己的状态与组件事实给出，canDecline 只在组件未安装且不忙时为 true；continueBlocker 为 null 或一个 `sendInputReason`，是 Task 现在会拒收这句消息的原因（与 Composer 的 `inputAcceptance`、`modelInputBlocker` 同源；共享会话的 `sharing.controls.send` 为 false 时是 `shared_conversation_unavailable`），非 null 时 canContinue 必为 false，Renderer 照 Composer 的原因文案显示。卡片只照这两块渲染，挂载、重挂载与重连都只读快照，没有单独的查询命令。`metawork.office.answerRequest` 仅允许 `zero://app`，精确 payload `{ taskId, runId, revision, action, text }`：action 为 `install | repair | cancel | decline | continue`，revision 是卡片显示的组件 revision，text 只在 continue 时为非空字符串（至多 1024 字节，Renderer 按界面语言给出的固定句子），其余为 null。Host 由 Task 判断请求是否仍有效、是否接受该答复，组件动作由组件按 revision 判断；continue 时 Task 把 text 作为普通输入接收，与发送消息相同的输入检查，操作以该轮命名，并在同一步把请求标为已继续。结果精确为 `{ accepted }`；被拒时 Renderer 不改本地状态，等待下一份快照。

`metawork.mcp.probeHttpDraft` 是首次手动添加的异步检测，接收 `{ expectedDesiredGeneration, displayName, endpoint }`。Host 使用与手动添加一致的默认 HTTP 配置，对单个未保存候选执行隔离 Runtime activation。结果仅为 `{ outcome: connected | authentication_required | access_denied | oauth_automatic | oauth_existing | failed | busy | rejected | unavailable } 或 { outcome: redirected, endpoint }`。只有解析并校验 OAuth 资源和授权服务器元数据后才返回 OAuth 结果，有注册 endpoint 时返回 `oauth_automatic`。探测收到 307 或 308 时，Host 解析唯一 Location，可返回同源、通过 endpoint 校验且不含 Host 已知凭据的绝对地址。Renderer 可提交一次新的无凭据探测。Host 不返回原始 Location，正式连接和带凭据的验证不跟随重定向。检测不写 registry、读取凭据或改变正式 Runtime。

`metawork.mcp.verifyAndAddHttpDraft` 接收 `{ expectedDesiredGeneration, displayName, endpoint, headers: [{ name, value }] }`，最多四个请求头。值经一次性 password 表单转交 Host，Bridge 不缓存或投影，Host 在隔离 Runtime 验证同一份配置。握手通过且原请求仍有效时，Product 使用当前 generation 重新校验并用既有凭据事务保存连接和值。回复为标准 create 回执或 `{ outcome: failed | busy | unavailable }`。验证失败或断连丢弃候选及临时凭据。

`approveConnection` 只服务 schema 1 迁移留下的 legacy unapproved server；普通 Add/Replace 不经过该 command。`captureSecret` 接收 `{ expectedDesiredGeneration, serverId, slot, secret }`，secret 是用户在 Renderer password input 中显式填写的非空、有界原值；Bridge 同步转交 Host，沿用原有 slot、generation、approval 与事务校验并写入系统 credential store，不记录、缓存、投影或返回 secret。`mcpSecretCapture` 表示此凭据提交能力，不依赖原生输入弹窗。未提交输入在提交、取消、关闭详情、离页、generation 变化或管理不可用时清除，不回填已存值、不持久化、不自动重放。`authorizeOAuth` 只对 approved Streamable HTTP OAuth server 启动全局唯一、server-bound operation，并继续保留独立的 Host consent；当前目标连接失败且未加载的 ready OAuth 授权允许用户显式重新登录，资格由 Host 校验。`testConnection` 使用 `McpServerIdentity` payload，结果精确为 `started | busy | stale_generation | needs_authentication | rejected | unavailable`；started 表示 Host 已启动一个隔离候选 Runtime 的真实 activation，不表示测试已成功。完成状态只经 snapshot/notification 发布，不返回 raw catalog 或 diagnostic。`refreshCatalog` payload 为空，只刷新当前正式 Runtime catalog，不应用 pending connection configuration 或隐式启动 OAuth。

根 `capabilities` 必须包含 boolean `mcpManagement`、`mcpConnectionApproval`、`mcpSecretCapture` 与 `mcpOAuth`，以及非负安全整数 `mcpSecretMaxBytes`。该上限来自 Host 实际注入 MCP management 的 credential storage 字节限制；management 不可用时为 0，可用时必须大于 0。Renderer 按此值执行 UTF-8 字节校验并插值显示提示，不自行定义上限；Host 仍独立校验。根 `mcp` 必须精确包含 `availability`、`managementHealth`、`operation`、`configurationApply`、`authorizationOperation`、`desiredGeneration`、`runtimeAlignment`、`redacted`、`servers`、`retainedMemberCount`、`applyFailureCount`、`runtimeUncertain` 与 `runtimeTimeoutLimitMs`：`configurationApply = idle | applying | failed`，其余 enum 保持既有定义。没有可信 canonical desired或 management outcome unknown 时 configurationApply 必须 idle、generation null、alignment unknown、servers 为空且 authorization operation idle。三个 count 字段（含 server 的 `taskReferenceCount`）均为非负安全整数。`runtimeTimeoutLimitMs` 是 Host 的有效单次连接/目录管理 timeout 上限，必须为正 u32，来自唯一 Product MCP contract 常量，所有管理健康状态均发布。server `timeoutMs` 仍是配置原值，工具调用不应用此管理上限；Renderer 使用该上限提示管理操作的执行行为，不硬编码数值，也不静默重写历史配置。`retainedMemberCount` 计数因 Task 引用而保留的已停用或删除的实际成员；已删除成员没有 Desired server row。`applyFailureCount` 只计当前目标仍匹配且未重开的失败结果，后续其他成员成功不能清掉它。无可信 Desired 时两个根 count 为 0、`runtimeUncertain = false`。`mcpManagement = false` 时发布完整 fail-closed baseline。任何不变量不满足都使 Renderer snapshot decode fail closed。

每个 server 使用唯一 opaque `id` 与唯一 `namespace`，并精确包含 `displayName`、`transport = stdio | streamable_http`、`authMode = none | static | oauth`、`negotiation = automatic | modern_only | compat_only`、正整数 `timeoutMs`、nullable typed `connection`、`approvalStatus`、`authorizationStatus`、boolean `canAuthorize`、`desiredEnabled`、`runtimeStatus`、`connectionRecovery`、`newTaskAccess`、`diagnostic`、`connectionTest`、`authorizationFailure`、`tools`、`taskReferenceCount` 与 `applyStatus`。`taskReferenceCount` 只计匹配该实际应用版本的进程内 Task 引用。`runtimeStatus = not_loaded | ready | disabled | needs_authentication | unreachable | invalid_catalog | disconnected`；`disconnected` 表示 AgentCore 已退休该服务的连接、正等待刷新证明恢复，`connectionRecovery = reconnecting | stopped` 只在 `disconnected` 时非空，表示自动重连仍在进行或已停止；此时 `diagnostic` 只在 STDIO 进程报告了原因时携带该原因，否则为 null；`disconnected` 不能出现在 `availability = ready` 中。`diagnostic` 为 null 或封闭的原因码：`runtime_outcome_unknown | authorization_recovery_pending | connection_capacity_full | process_handshake_incomplete | executable_missing | executable_access_denied | executable_invalid | process_spawn_failed | host_resources_unavailable | process_stdio_closed | refresh_not_scheduled | refresh_paused | catalog_expired | configuration_not_applied | catalog_unavailable | catalog_not_observed | credential_unavailable | server_unavailable | configuration_or_catalog_invalid | server_access_denied`，其中 `server_access_denied` 表示服务对所给凭据（或未给凭据）回答 HTTP 401 或 403。Product 不写自然语言句子，Renderer 按原因码给出当前语言的文案，不按字符串匹配；两端都对照 `frontend/src/contracts/__fixtures__/mcp-diagnostics.fixture` 测试同一组原因码。`applyStatus = current | pending | waiting_auth | applying | rejected | failed | capacity | unknown` 描述成员处理结果，`current` 不证明连接或 catalog 健康；`waiting_auth` 表示当前目标等待授权恢复，不能投影为正在连接或失败。`authorizationStatus = refreshing` 表示 Host 正在更新 grant，不允许 Renderer 取消或重放该非幂等 effect。`canAuthorize` 由 Host 使用命令相同的当前授权准入策略派生，Renderer 仍须与 `capabilities.mcpOAuth` 求交；ready 但未加载且当前目标连接失败时可以为 true，Renderer 不能仅从 ready 推断登录入口关闭，也不能自行把裸 401/403 当成 grant 过期。`rejected` 不归因为该服务的网络故障。`capacity` 表示当前成员应用受连接容量限制，计入 `applyFailureCount`，Renderer 用该类型提示用户关闭不再使用的任务后重试。单步串行期间至多一个 row 为 `applying`，其他 row 保留自己的健康和准入状态。`connectionTest` 精确为 `{ status: untested | testing | connected | failed | unavailable, toolCount, issueCount, diagnostic, httpStatus }`，只存在于当前进程 projection；`connected` 时 `toolCount` 与 `issueCount` 是测试读到的目录中可用的工具数与被拒的工具数，其他状态均为 0。`failed` 表示测试到达了服务而不能使用它，`diagnostic` 恰在此时非空，取与 server 行相同的原因码、由同一映射从 Host 事实得出（STDIO 进程事实、HTTP 401/403、其余为 `server_unavailable`）；`httpStatus` 只在 `failed` 且 Host 观测到失败响应时为 100–599 整数，其余为 null。`unavailable` 表示测试本身未能运行，不说明服务。测试结果是独立事实，不改变 server 行的 `runtimeStatus`、`diagnostic` 或进程观测，也不触发刷新；配置 mutation 清除旧结果，Host 重启后回到 untested。`authorizationFailure` 为 null 或精确 `{ step: discovery | registration | authorization | token_exchange, reason: network | timed_out | http_status | oauth_error | invalid_response | resource_mismatch | unsupported_server | browser_unavailable | invalid_callback | internal, httpStatus, error, errorDescription }`，描述该 server 最近一次以失败结束的授权操作；用户取消不产生该事实。它只存在于当前进程 projection，同一 server 再次开始授权时清除，Host 重启后为 null。`httpStatus` 为 null 或 100–599 整数；`error` 与 `errorDescription` 是远端返回的 OAuth `error` / `error_description`，分别为 null 或不超过 64 / 256 UTF-8 字节、不含控制字符的非空文本，`error` 只含 RFC 6749 字符集。Host 丢弃回显本步骤所发送 secret 或命中已知凭据的整段文本，Renderer 只把它们作为数据显示。`connection` 对有效、未被 credential scrub 的 STDIO 精确发布 command、ordered arguments、nullable cwd 与 environment name/status；对 Streamable HTTP 精确发布 endpoint、header name/status、registration kind、用户提供的 client id、token endpoint auth method 与 client-secret status。敏感地址额外发布 `sensitiveEndpoint: true`，endpoint 仅为 origin；普通地址省略该字段。配置无效或已触发 credential scrub 时 `connection = null`，Renderer 不得猜测或允许盲目替换。

Host 将 Desired Registry 的完整非敏感 typed connection、authorization operation、Runtime Manifest disposition、Agent opaque Activation health 与 Admission Authority 合成为 projection。environment/header value、credential locator、client secret、token/code/PKCE、动态注册所得内部材料、raw OAuth metadata、raw diagnostic、schema body、fingerprint 和 AgentCore handle 不进入 projection；Renderer 不直接解码或镜像 AgentCore MCP schema。`redacted` 只表示 Host 确实移除了可发布文本。Core 接管结果未知时，独立可信的 committed Desired 仍可显示，但必须 `runtimeUncertain = true`、alignment unknown、availability unavailable、所有 row `applyStatus = unknown`、成员计数为 0，且不得发布已发现工具或新 Task 工具权限；连接、catalog 和授权外部 effect 冻结。不得用 last-known Desired 伪装 canonical state；persistence outcome unknown 仍隐藏 Desired。

## 模型与自定义 Provider

`models.defaultSelectionDisplayName` 为必需的 nullable string，仅在保存了非空 Metask 起始偏好显示名时为字符串。新任务 Composer 依据[产品需求](requirements.md#52-账号provider模型与执行配置)将它解析为目录中的当前 `ModelRef`，创建命令继续提交精确模型 ID 和当前 generation。

`providers[]` 中 Metask 的 `catalogState` 只在没有目录时为 `loading` 或 `failed`，有目录时更新不改变它；没有账号时为 `needs_authentication`，退出后 `errorCode = authorization_unavailable`；Metask 拒绝账号本身（403）时为 `failed` 且 `errorCode = account_suspended`，Renderer 提示到 Metask 官网查看、不给刷新，任务页照旧按目录失败显示；`catalogGeneration` 只随目录内容变化。Metask 的 `catalogState`、`errorCode` 与可选模型都与 `persistenceHealth` 无关；顶层 `availability` 只等于 Custom Provider 与起始偏好的持久化是否可信，不约束 Metask。Renderer 只对 Custom 来源要求 `persistenceHealth = ready`。根 `operation = refreshing_catalog` 表示加载或用户自己发起的刷新正在进行，加载期间（含重试间隙）不灭，后台更新不亮。

退役 `metawork.models.configureMetaskSelection` 与 `metawork.models.selectDefault` Renderer command，不提供旧 payload 兼容。起始偏好仅由 Host 在交互 Task 创建成功或主动模型意图 confirmed commit 后 best-effort 保存；自动创建、目录更新或浏览历史不更新。偏好写失败不改变已确认 Task 结果，也不单独提示。

生图模型由 Host 的 Models owner 自动解析，不提供 Renderer 选择或清除命令。退休 `metawork.models.configureMetaskImageSelection` 不再注册或允许；Renderer 不能提交图片 model、endpoint、credential、目录顺序或生成参数。执行凭据在每个 Run 准入时经 Models 的凭据端口即时取得，不由设置操作授予。

`models` 不再发布专用 `imageGeneration` 选择、revision 或候选投影；对话 Provider 与 Composer 只消费对话模型列表。Host 的图片模型解析、候选所有权和目录回退规则由 [Product 架构](product-architecture.md#21-models-aggregate-与-account-handoff)拥有。Renderer 通过现有工具及审批详情显示真实调用结果，不保存或重建图片执行 authority。

`models.persistenceHealth` 取 `ready | read_failed | outcome_unknown | unavailable`：`read_failed` 表示启动时没能读出已保存的自定义模型、原文件没有改动；`outcome_unknown` 表示不能确认最近的更改是否已保存；`unavailable` 表示没有文件能力。没有恢复命令，Host 在下次启动时重新读取；Renderer 只说明原因。含义见 [Product 架构](product-architecture.md#21-models-aggregate-与-account-handoff)。

Custom Provider credential 替换使用 `metawork.models.customProviders.replaceCredential`，payload 精确为 `{ providerId, expectedProviderRevision, apiKey }`。`apiKey` 是用户在本地桌面 Renderer 中显式填写的非空 opaque string，UTF-8 bytes 不得超过 4096；Bridge 只做严格 shape/容量校验并在本次同步调用中转交 Models，不得记录、缓存、投影、返回或异步保留该字段。Models 使用既有两阶段事务，先持久撤销旧 readiness，再写入 credential vault，最后以新的 provider/source generation 恢复为待测试状态。任一中途失败都不得让旧 readiness 配上新 credential；已有 Task/Run 的 owned binding 不受影响。

`models.providers[].models[]` 精确包含 `id`、`displayName` 与 `metadata`。metadata 精确包含 `maxInputTokens`、`maxOutputTokens` 和 `capabilities`。capabilities 精确包含 nullable boolean `textInput`、`imageInput`、`pdfInput`、`audioInput`、`videoInput`、`batch`、`citations`、`codeExecution`、`structuredOutputs`，以及 `output = { text, image, audio, video, embedding }`、`thinking = { supported, adaptive, enabled }`、`effort = { supported, low, medium, high, max }`、`contextManagement = { supported, clearThinking20251015, clearToolUses20250919, compact20260112 }`；各成员均为 nullable boolean。Metask 的缺失/null 能力投影为 false，Custom Provider 的未知声明保留 null。服务声明不直接授予产品能力。

Metask 目录模型 `models.providers[].models[]` 另有必需的 `reasoningEffort`：模型没有可选推理强度时为 null，否则精确为 `{ efforts, selected }`。`efforts` 是至少两项、不重复的 `minimal | low | medium | high | xhigh | max`，按目录声明顺序；`selected` 是其中一项，不为 null，是 Host 按 [Models 规则](product-architecture.md#21-models-aggregate-与-account-handoff)算好的选中项，也是新建 Task 或把 Task 换到这个模型时开始的档位；已有 Task 当前的模型用 Task 自己的 `reasoningEffort`。Renderer 只显示这些值，不从 `metadata` 或别的字段推算。自定义服务商的模型没有这个字段。

Metask 目录模型另有必需的 `vipLock`：当前账号可以使用时为 null，VIP 等级不够时精确为 `{ minLevel }`，`minLevel` 是 1–99 的整数或 null（服务没有给出要几级）。Renderer 只凭它是否为 null 判断能不能选，`minLevel` 只用来写文字，不与 `account.summary.vipLevel` 比较。自定义服务商的模型没有这个字段。

在新建任务页设置模型的推理强度使用 `metawork.models.setReasoningEffort`，payload 精确为 `{ modelRef: { sourceId, modelId }, reasoningEffort }`，`reasoningEffort` 是上述取值之一，不能为 null 或 `none`。结果精确为 `{ accepted, errorCode }`，`errorCode` 取 `none | unavailable | read_failed | persistence_failed`，与 `accepted` 一致：`unavailable` 表示这一档现在不能设（目录不可用、模型不在当前目录或不提供这一档），`read_failed` 表示启动时没能读出已保存的推理强度，这次不能更改，原文件不动；`persistence_failed` 表示写入失败、Host 记住的值不变。与当前记住的值相同时直接接受。命令只改 Models 记着的“上次选的”，之后新建的 Task 从它开始；已有 Task、Scheduled Task、起始偏好和正在运行的 Run 都不变。

在 Task 里设置推理强度使用 `metawork.tasks.setReasoningEffort`，与 `metawork.tasks.selectModel` 一样是异步 command，等待规则相同，两者在同一 Task 上互相取代。payload 精确为 `{ taskId, modelRef: { sourceId, modelId }, reasoningEffort }`，`reasoningEffort` 的取值同上。`modelRef` 是菜单显示的模型，它已经不是这个 Task 下一轮的模型时拒绝。结果精确为 `{ accepted, taskId, reason }`，成功时 reason 为 null，否则取值与 `metawork.tasks.selectModel` 相同：模型已经换了为 `model_changed`，目录现在不提供这一档为 `model_selection_changed`。命令只改这个 Task，从下一轮起使用；保存确认后，它也成为这个模型“上次选的”。

读取 Metask 模型的当前负载使用 `metawork.models.readLoad`。它是异步 command，绑定窗口与主线程，request 精确为 `{ generation, requestId }`，`requestId` 是非零 u64 string；多余字段、连接代不符或零 `requestId` 返回 handler failure。response result 精确为 `{ requestId, state, models }`，`state = ready | superseded | unavailable`，`models[]` 精确为 `{ modelId, level }`，`modelId` 是 Metask 目录模型的 `id`，`level = normal | busy | congested | recovering | unavailable`；非 ready 时 `models` 为空。服务没有给出或给出未知取值的模型不在 `models` 中，这不是失败。`unavailable` 包括未登录、查询失败、期间换了账号和连接断开，不带原因。新请求让未完成的旧请求以 `superseded` 结束。结果不进入 Snapshot 或 Product view，Host 不保存。

读取 Metask 模型的消耗倍率使用 `metawork.models.readRatios`。request、`state` 和上述规则与 `metawork.models.readLoad` 相同，response result 精确为 `{ requestId, state, models }`，`models[]` 精确为 `{ modelId, ratio }`，`ratio` 是有限的正数，与服务给出的数值相同。服务没有给出倍率或给出的不是有限正数的模型不在 `models` 中，这不是失败。两个命令各有自己的未决请求，互不取代。

metadata 的两个 token 字段为 null 或正数 canonical decimal u64 string。所有 wire key 均必需，由 Host serializer 与 Renderer strict decoder 同步消费；metadata 不进入 selection command payload。Custom model metadata command 使用相同能力与 token 字段，Host 保存所有已声明的能力。`models.json` 写出时省略声明里的 null；满额（8 个 Provider × 16 个模型、文本各 64 字节）约 46 KB。旧版本照常读得了这样的文件，但它按旧写法写出 null，模型约 75 个以上时它的写入会超出字节上限而失败：不改文件、不毁数据，回到新版本一切照旧。文本都接近上限时新版本同样写不下，命令以容量不足拒绝，不写文件。当前 metadata 不包含 `limits`；API token 字段来源与缺失语义以 [Product 架构](product-architecture.md) 为准。

Custom Provider mutation 使用同一 revision 1 数据面上的 `metawork.models.customProviders.create | update | replaceCredential | remove`，内置官方模板创建与地址修改分别使用 `metawork.models.builtinProviders.create | updateBaseUrl`，custom model 集合使用 `metawork.models.customModels.add | replace | remove | test`。custom create 接收 `{ displayName, protocol, normalizedBaseUrl, apiKey, model? }`；builtin create 精确接收 `{ providerId, baseUrl, apiKey, model? }`，可选 `model` 与 custom model add 使用同一 typed definition（必需 `id`，可选 `displayName` 与 `metadata`）；缺省时创建空模型集合，存在时必须在 credential effect 前验证并与来源一同提交最终 metadata candidate，不能创建默认选择或 readiness。两条 create 的结果精确为 `{ accepted, errorCode, attemptId, provider, securityEpoch }`：前三项同 Execution command result；`provider` 在 accepted 时精确为 `{ id, providerRevision, sourceGeneration, catalogGeneration }`，即本次提交的新来源，取值与编码同 `customProviders[]` 的对应字段，其他结果为 null；`securityEpoch` 是 Product Control 发布本次命令之后、Bridge 在同一次调用中读到的投影安全代次，拒绝时同样携带，编码同 snapshot 根 `securityEpoch`。键必须齐全，`accepted` 与 `provider` 不一致或代次不是正 u64 属于 contract failure。Renderer 按 `provider` 寻址新来源，只在当前视图处于该 `securityEpoch` 时继续对它操作；不比较前后视图推断新来源，也不推断安全代次的变化由谁引起。其余 mutation 的结果形状不变。其中 `providerId` 只能是 `deepseek | kimi | minimax | glm | hunyuan`，`baseUrl` 是不含 credential、query 或 fragment 的 HTTPS URL，或 HTTP loopback URL。builtin updateBaseUrl 精确接收 `{ providerId, expectedProviderRevision, baseUrl }`，其中 `providerId` 是已创建 Provider 的 source identity。Models 根据 builtin identity 固定 display name 与 protocol，并把 Base URL 映射为该 protocol 的精确 completion endpoint；Renderer 和 Bridge 不提交或推断 protocol。`apiKey` 与 replaceCredential 相同，只能作为调用期 secret 一次性转交 Models credential vault。通用 update/remove 使用 `providerId + expectedProviderRevision`；内置模板 Provider 必须拒绝通用 update，但允许专用 updateBaseUrl、replaceCredential 与 remove。地址变更必须刷新 provider/source generation，并按 Models 既有语义撤销旧 endpoint 上的模型 readiness；已有 Task/Run 的 owned binding 不受影响。test 精确使用 `{ model: ModelRef, expectedProviderRevision, expectedSourceGeneration, expectedCatalogGeneration }`；add 使用 `{ providerId, expectedProviderRevision, expectedCatalogGeneration, model }`，replace/remove 使用完整 `ModelRef` 并携带 expected provider revision 与 catalog generation。Bridge 只接受上述精确结构，不定义旧 payload、别名、归一化或兼容分支。Host 负责 endpoint/protocol、model membership、metadata、credential 状态和全部 revision/generation 校验。删除来源最后一个模型时同时移除该来源并持久排队凭据删除；同厂商或相同 endpoint 的新增来源按独立 source id 与 credential slot 隔离，不由 Bridge 或 Renderer 选择并复用已有来源。

Models snapshot 中的 `builtinProviderPresets[]` 精确发布 `id + displayName + protocol + defaultBaseUrl + apiKeyUrl + documentationUrl + modelIds`；`protocol` 与 `defaultBaseUrl` 是 Models-owned 模板事实，用于 Renderer 呈现默认值和 endpoint 预览，不代表用户当前保存的地址；`modelIds` 为 Host-owned 官方模型 ID 预设数组，成员是非空且不超过 256 UTF-8 bytes 的字符串，只用作添加与编辑表单的输入建议，不代表 readiness 或实时授权目录；不得发布 completion endpoint、credential 或 logo。`customProviders[]` 精确发布 `id + builtinProviderId + displayName + protocol + normalizedBaseUrl + state + credentialStatus + enabled + providerRevision + sourceGeneration + catalogGeneration + models`，其中 `builtinProviderId` 为上述内置 identity 之一或 null；其 `models[]` 成员发布 `id + displayName + metadata + metadataProvenance + testStatus + ready`。Provider 不发布 `selectedModel` 或 Provider 级 `testStatus`；新任务起始偏好只存在于 nullable `defaultSelection`，测试状态只属于具体模型。`state = configuring | ready | disabled` 由当前 source generation 是否存在至少一个 ready model及 credential/enabled 共同决定。成功 probe 建立该精确模型的 ready proof；同一 authority 上的失败重测只改变 latest status，不撤销 proof。任务直接提交完整模型目标，起始偏好仅为 Host-owned metadata，不产生执行配置。根 `capabilities` 必须精确包含 boolean `customProviderManagement`、`customProviderSecretCapture` 与 `customModelTest`；revision 1 保留 `customProviderSecretCapture` wire name，其 true 表示 secret-bearing create/replace typed command 与系统 credential storage 同时可用。Host 只在 management、credential storage 与模型测试均可用时把三者同时发布为 true，任一缺失全部为 false。该判断只消费当次实际 capability，不以平台名建立静态 allowlist；Renderer 只有三者均为 true 才显示 Models 内的自定义模型管理。

## Account

根 `account` 精确包含 `{ state, actions, unreachable, attempt, accountId, displayName, emailHint, phoneHint, errorCode, safeDiagnostic, summary, avatarRevision }`；authenticated 只要求非空 `accountId`，`displayName/emailHint/phoneHint` 均为可空的best-effort资料提示；其他状态的identity字段都为空；完整邮箱和手机号不得越过Bridge。`errorCode=none` 时 `safeDiagnostic` 必须为空，`errorCode` 只说明当前状态。`actions` 精确为 `{ cancel, retry, login, logout, clear }`，每项表示 Host 此刻接受对应命令（`clear` 发的是 `metawork.account.logout`，清掉上次退出留下的残留）；Renderer 只提供为真的动作，不从状态或错误码反推。cancel 只在 `authorizing`；retry 要求带错误且不在 `authorizing`；login 只在 `signed_out` 或 `checking`；logout 不在 `signed_out`；clear 只在 `signed_out`；违反的快照无效。`checking` 带错误表示保存的登录没能确认、Host 会再试。`unreachable` 表示持有或已验证的登录在等着连上 Metask，只在 `checking` 或 authenticated 时为 true。`attempt` 为 null 或精确 `{ id, action, outcome, errorCode, safeDiagnostic }`：`id` 是该命令回执里的非零 canonical decimal `attemptId`，`action` 取 `begin_login | cancel_operation | retry_refresh | refresh_summary | logout`；`outcome` 为 null 表示它起的动作还在进行，此时 `errorCode` 为 `none`；`succeeded` 不带错误，`failed` 带 `none` 与 `user_cancelled` 以外的错误，`cancelled` 不限；`safeDiagnostic` 只随错误出现。Renderer 按回执号认自己命令的结果，不从 `errorCode` 的变化推断。`summary` 精确为 `{ operation, usageEligibility, history, vipLevel }`，operation取 `idle | refreshing`，usageEligibility取 `unknown | disabled | enabled`。history精确为 `{ availability, startDate, endDate, days, syncedAt, errorCode, safeDiagnostic }`，days的每项精确包含 `{ date, inputTokens, outputTokens, cacheCreationTokens, cacheReadTokens, totalTokens, actualCostU }`。availability取 `unavailable | loading | ready | stale`；日期为nullable `YYYY-MM-DD`，ready/stale范围必须从周一开始并覆盖最近53个周列（365–371个日历日），days最多371项且日期严格递增、唯一并位于闭区间；数值均为nullable canonical decimal string，`syncedAt`为nullable canonical decimal Unix milliseconds string。`vipLevel` 是 0–99 的整数或 null，null 表示没有查到，Renderer 不得把它显示成 0 级。非authenticated时summary必须是idle + unknown + unavailable的空history，且 `vipLevel` 为 null；ready/stale必须携带完整对应数据和同步时间，unavailable/loading不得携带数据；usageEligibility=disabled时history必须unavailable且无错误。成功的history响应允许Renderer把返回范围内未列出的日期显示为零，失败或stale转换不得由缺失日期伪造零值。`avatarRevision` 是 nullable 非零 canonical decimal u64 string，只在 authenticated 时可以非空：它指名 Host 此刻为当前账号持有、可以显示的头像，Renderer 以它向缩略图档请求 `accountAvatar` target（见 [Media commands](#media-commands)），null 时显示中性人像。新头像或另一个账号的头像总是新的值，同一进程内不重复；头像地址、版本与下载状态不越过 Bridge。修改头像不经 Bridge：`metawork.account.openAccountPage` 是空 payload 的 Account 命令，返回既有 Account command result，只在 authenticated 时由 Host 用系统浏览器打开固定的 Metask 账户页，不开 attempt、不改变 Account 状态；Renderer 不取得或拼接该 URL。`metawork.account.openMembership` 与它规则相同，打开固定的 Metask 会员页。Account不得出现provider、catalog、model、selection、source、authorization generation、raw run mode、Task admission、API Key或Custom Provider。根`models`精确包含 `{ availability, persistenceHealth, providers, defaultSelection, selectionRevision, operation, errorCode, builtinProviderPresets, customProviders }`。不得发布`connections`或`ModelConnection`。`persistenceHealth`精确取`ready | recovery_required | unavailable`：前者表示canonical可用，中者表示file capability存在但canonical不可信且允许显式reset，后者表示capability不存在且没有reset action。当前内置provider为 `{ id: "metask", displayName, recommended: true, catalogState, principalRef, models, catalogGeneration, sourceGeneration, errorCode, safeDiagnostic }`；Account授权不可用时其catalogState为`needs_authentication`，models数组为空，但无secret的来源authority与起始偏好可以保留。`defaultSelection`是nullable完整`ModelRef`起始偏好，允许引用已离开目录的模型；其revision不授予执行资格。移除metaskSelection/metaskSelectionRevision投影，Metask只有来源authority和目录。Renderer不因偏好不在目录而拒绝合法Snapshot。`catalogState=ready` 表示当前权威目录已接纳，不保证目录非空或 intent 可解析；空目录使用 `errorCode=no_models`。每次执行由Host校验明确目标的membership、source/catalog generation与对应授权。

根 `metaskStopTargets` 是非负整数：退出登录此刻会停掉的、正在跑 Metask 运行或整理的 Task 数，只给退出确认框用。根 `newTaskAdmission` 精确包含 `{ available, reason, metask }`，不含 active binding 或 replacement state。`available` 与 `reason` 只表达通用创建资格，reason 精确为 `none | shutting_down | workspace_unavailable`；可用时 reason 为 none。`metask` 精确为 `none | recovering | unreachable`，只表达以 Metask 模型新建任务是否被连接挡住，与接纳时的校验是同一判断：Account 在等时，持有或已验证的登录在没发出的失败后等着重试（`account.unreachable`）为 unreachable，否则为 recovering；未登录不在其中，由目录和账号状态说明。其他来源的模型不受它影响。具体模型、Workspace 与其他能力仍由对应 Host owner 在命令接纳时校验，偏好有效性不影响该通用资格。

## 历史存储健康状态

`capabilities` 在既有 Task/Schedule persistence health 旁精确发布 `taskHistoryRecoveryAvailable` 与 `scheduledTaskRecoveryAvailable`，并在 `taskHistoryRecoveryAvailable` 之后发布 `retainedTaskHistoryCount`：当前版本无法恢复、按原字节保留的 Task record 数量，十进制 wire integer，不随 commit 清零。两者只在对应 Application file capability 存在且 health 为 `read_failed | corrupt | write_failed | outcome_unknown` 时为 true；`ready | degraded | unavailable` 必须为 false。Task 历史为 `read_failed` 时，只有上一次启动也没读出来才为 true。显式命令分别为 `metawork.tasks.recoverHistory` 与 `metawork.scheduledTasks.recoverStore`，payload 精确为 `{ expectedRevision }`，结果精确为 `{ outcome }`，outcome 取 `recovered | stale_revision | not_required | unavailable | failed | outcome_unknown | shutting_down | readable`；`readable` 只由 Task 历史返回，表示它现在能读出来、没有被替换，下次启动采用。命令只请求对应 Product owner 用当前内存真相替换 store；Renderer 不提交路径、文件内容、reset mode 或重放标志。

## 应用内更新

本合同不承运版本检查：`metawork.updates.*` 命令和实时上下文中的 `updates` 已删除，按本合同的硬切规则原地移除，revision 仍为 1。页面直接使用 Native SDK 内置 bridge 的 `native-sdk.updates.status`、`check`、`download`、`cancel`、`restart` 和窗口事件 `updates:status`；它们由 SDK 应答，不属于 `metawork.renderer-bridge` 合同。内置策略只列这 5 条命令，来源与产品命令相同，`discard`、`notes`、`channel` 不开放。状态记录的格式由 SDK 定义，Renderer 在 services 层严格解码，未知的行或取值即合同失败。

## Renderer 运行错误

`metawork.renderer.reportError` 由启动窗口在主线程调用，允许在 App 握手前发送。请求为 `{ kind, name, location, messageBytes, message, taskId }`，成功返回 `{}`。该命令只写本机日志。

- `kind` 为 `error | unhandledrejection | render | module`。错误名称使用封闭集合，其他名称归为 `Unknown`。
- `location` 为 `null` 或 `{ file, line, column }`。文件标识取自同源的已知包内脚本，构建文件省略内容哈希。行、列为非负整数，未知坐标为零。
- `messageBytes` 是原始消息的 UTF-8 字节数。仅经审查的 MetaWork 错误允许携带 `message`，最多 512 字节，保留完整字符。其他情况传 `null`。Bridge 合同错误可能包含 Host 返回的诊断原文，因此也传 `null`；其中 Task 内容被拒绝（`TaskDetailContractError`）只含解码器写定的字段路径与规则，可以携带。
- `taskId` 是内容被拒绝的 Task，canonical decimal u64 string，其他错误为 `null`。
- Renderer 在原生传输可用时交付缓冲的报告。传输尚未就绪时保留队首，Host 明确拒收时丢弃该条并继续交付。Host 立即记录每组首条报告。一分钟窗口结束或正常退出时，有重复的组各补记一条 `repeat_count`。超过 20 组后的额外报告合计为一条 `overflow_count`。隐私与日志格式见[日志合同 §10](logging.md#10-renderer-错误)。

## 用户反馈

`metawork.feedback.submit` 为异步命令，payload 为 `{ generation?, requestId, delivery, kind, description, key, model?, diagnostics?, transcriptBytes?, crash?, automatic?, taskId?, runId? }`，未知字段拒绝。带 `generation` 时要求已协商的启动窗口与当前连接；不带时只接受启动窗口在主线程提交且不得带会话，用于 App 连接尚未建立或已经失败时上报连接错误。`delivery = upload | archive`；`kind = suggestion | error | bug`；`key` 为 16–64 位 `[A-Za-z0-9-]` 的报告身份，同一报告重试沿用同一个，Host 原样作为 `Idempotency-Key`。`diagnostics = { source: run | connection, category?, code?, httpStatus?, requestId?, attempts? }` 只接受服务端字符集内的标识与数字，任何自由文本使整个请求被拒。`transcriptBytes` 指向此前以同一 `key` 暂存、长度恰好相符的会话。`automatic = true` 表示 MetaWork 按自动上报设置自行发出：只能是 `kind = error`、`delivery = upload`、描述为空，不带会话与 Task，带 `diagnostics` 或 `crash`；Host 不为它附账号凭据和日志。`diagnostics.source` 为 `crash` 或 `abnormal_exit` 的请求一律拒收，这两种来源只由 Host 填写。`crash` 只随自动上报，且只在本次启动仍持有上次非正常退出的摘要时接受；摘要被一份报告取走后不再提供，`diagnostics.source` 由 Host 按有无故障记录定为 `crash` 或 `abnormal_exit`。`taskId` 与 `runId` 是用户发起反馈的 Task 与 Run，canonical decimal wire integer，`runId` 需与 `taskId` 同时出现。用户主动发送的报告由 Host 附上本次启动的日志（见[日志合同](logging.md#12-用户获取与导出)）。结果为 `{ requestId, state, reportId }`，`state = sent | too_large | rate_limited | rejected | unavailable | saved | cancelled | failed`，只有 `sent` 携带报告编号。`archive` 先弹出系统保存对话框，结果在保存或取消后返回。Account 凭据只在 Host 内移入单次上传，不经过 Renderer；原始 checkpoint 不随报告发送。

`metawork.feedback.stage` 为同步命令，payload 为 `{ generation, key, offset, text }`，把会话的一段 UTF-8 文本追加到该 `key` 的暂存末尾，`offset` 必须等于已暂存字节数，`offset = 0` 清空该 key 已有暂存重新开始，因此同一报告的重试与导出 zip 都可重新完整暂存；结果为 `{ stagedBytes }`。单份会话上限 32 MiB，Host 最多同时暂存两份，新 key 替换最早的一份。分段使会话大小不受单条 Bridge 消息上限约束，上传过大时仍可导出 zip。

`metawork.feedback.describe` 为同步命令，只要求启动窗口，payload 为 `{}`，结果为 `{ crashBytes, detailLogs, automaticReports }`：`crashBytes` 是本次启动仍持有、尚未被报告取走的上次非正常退出摘要字节数，没有时为 null；`detailLogs` 表示反馈附带的日志里是否有详细诊断日志；`automaticReports` 表示本构建是否发送自动上报，开发构建为 false，此时 Host 也拒收 `automatic` 报告。用户的设置不允许自动上报时（见下节），Host 同样拒收 `automatic` 报告，上次非正常退出的报告也不例外。

## 用户设置

显示语言、自动上报开关、「与 MetaCodes 共享新任务」和「模型设置引导已处理」是用户的决定，由 Host 保存（[需求](requirements.md#58-桌面能力) 的用户设置一条）；Renderer 不保存它们，只在 localStorage 里留一份上次显示的语言，供连接前的首屏使用，连接后以 Host 的值为准。三条命令都是同步命令，要求当前连接的窗口并在主线程处理，payload 未知字段拒绝。设置以 `{ displayLanguage, automaticErrorReports, modelSetupIntroduced, available }` 表示：`displayLanguage = en-US | zh-CN | pseudo | null`，null 表示跟随系统语言；`automaticErrorReports` 是生效值，用户没有决定过时为 true，设置无法读取或曾被隔离时为 false；`modelSetupIntroduced` 没有决定过时为 false；`available = false` 表示 Host 当前无法记录修改。「与 MetaCodes 共享新任务」不在其中：关着时，根 snapshot 的 `newTasksNotShared.reason` 是 `turned_off`，不另给一份。

- `metawork.settings.describe`：payload 为 `{}`，结果为设置。Renderer 在每次建立连接后读取一次。
- `metawork.settings.update`：payload 恰好带一项 `displayLanguage`、`automaticErrorReports`、`modelSetupIntroduced` 或 `shareNewTasks`，结果为 `{ accepted, settings }`；`accepted = false` 表示没有记录，`settings` 是 Host 当前的值。
- `metawork.settings.importLegacy`：过渡兼容，见[过渡兼容](transition-compatibility.md)。payload 带前三项中的至少一项，是 0.3.x 及更早版本留在 WebView localStorage 里的值；Host 只填补用户尚未决定的项，结果同 `update`。

## 坏了重新开始的配置

用户配置坏了时 Host 自动另存原文件、从空状态继续（[数据存储规范](data-storage.md#5-读不了怎么办)），是否已经告诉用户由另存的副本自己记着，Renderer 不保存。两条命令都是同步命令，要求当前连接的窗口并在主线程处理，payload 未知字段拒绝，结果都是 `{ configs }`：还没告诉用户的配置，取值为 `scheduled_tasks`、`custom_models`、`reasoning_efforts`、`connectors`、`skill_enablement`、`skill_installations`、`settings`、`automatic_workspaces`、`web_sites`、`memory`。

- `metawork.configRecovery.describe`：payload 为 `{}`。Renderer 在每次建立连接后读取一次；连接以后才发现坏了的配置，下次连接时显示，例如第一次打开网页时才读取的本机网页登记。
- `metawork.configRecovery.acknowledge`：payload 为 `{ configs }`，是用户看过的那几份，未知取值拒绝。没能记下的留在结果里，下次启动再提示。

## 旧版留下的凭据

过渡兼容，见[过渡兼容](transition-compatibility.md#正式版身份迁移)。macOS 上读旧钥匙串条目会弹系统对话框，身份迁移在启动时一个都不读，把旧条目按 owner、按条目记在迁移记录里，留给用户；Renderer 只显示一次性说明和设置里的入口，并把用户的回答交给 Host。导入不在这条命令里发生：Host 把它安排到下次启动，在任何 owner 读凭据之前由主程序逐项读取，macOS 每项询问一次。

- `metawork.identity.legacyCredentials`：同步命令，要求当前连接的窗口并在主线程处理。payload 为 `{ action }`，`action = describe | request | dismiss`，未知字段和其他取值拒绝。`request` 安排下次启动时导入，并视为已回答说明；`dismiss` 只回答说明，入口仍保留。结果为 `{ items, notice, requested, signIn }`：`items` 是可以导入的项数：还在等用户、旧条目确实存在、新服务名下还没有值的模型 API Key 和连接器里填的密钥；`notice` 表示一次性说明还没回答；`requested` 表示导入已安排在下次启动；`signIn` 表示登录状态没有迁移、用户也还没有重新登录。只有切换到正式版身份以后的 macOS 正式版构建会有内容，其他构建的结果各项为 0 或 false。Host 读不出或记不下时返回错误。

## Composer 草稿

Task、New task 槽位和收件箱交接的草稿由 Product Control 保存（[Product 草稿合同](product-architecture.md#47-composer-草稿)）；Renderer 只缓存当前连接读到和写出的值，不在 WebView 存储中保存草稿。草稿不进入 Snapshot：只有 Renderer 写它，Host 自己发起的删除（删除 Task、清理孤儿）已由 Task 与 Workspace 投影反映。四条命令都要求当前连接的窗口并在主线程处理，payload 未知字段拒绝。

- 槽位 `slot` 精确为 `{ kind: "task", taskId }`、`{ kind: "new", project }`、`{ kind: "new_handoff", operationId }` 或 `{ kind: "handoff", operationId }`，恰好带其 kind 对应的一个 id：`taskId` 与 Workspace id 是 canonical 十进制 u64，`project` 另可为 `unscoped`，`operationId` 是 32 位小写十六进制。
- 草稿 `draft` 为 `{ kind: "text", text, quotes, attachmentsReloadRequired }` 或 `{ kind: "skill", skillPolicyKey, skillId, invocationName, displayName, catalogRevision, selectionRevision, argumentNames, argumentValues, maxValues, quotes, attachmentsReloadRequired }`；`quotes` 必填，形状与[发送输入](#输入停止与上下文整理)的 `quotes` 相同，但没有引用时是空数组；`skillPolicyKey` 为 null 表示选择需要重选。Task 槽位的值是 `{ draft }`；New task 与交接内容槽位的值是 `{ directory, draft, originalMessage }`，`directory` 为 `{ kind: "project_default" }` 或 `{ kind: "explicit", workspaceId }`（null 为 Automatic），`originalMessage` 为 `{ text, included }` 或 null，`text` 是收件箱原文的纯文字，`included` 表示发送时是否引用它，只有交接内容槽位可以非 null；交接记录是 `{ source: { account, referenced, canonical }, title, aliases, model, pendingWorkspace }`，`model` 为 `{ sourceId, modelId }` 或 null，`pendingWorkspace` 是已发出创建、结果未知时的 Workspace id。
- `metawork.drafts.describe`：同步命令，payload 为 `{}`。结果精确为 `{ available, store, tasks, projects, handoffs }`：`available = false` 时 `store` 为 null、三个列表为空，Renderer 只在内存里保留草稿；否则 `store` 是历史库身份，`tasks` 与 `projects` 列出已有草稿的 Task id 与 New task 槽位，`handoffs` 是全部交接记录，每项另带 `operationId`。Renderer 每次建立连接后读取一次，随后读入列出的草稿。
- `metawork.drafts.read`：异步命令，payload 精确为 `{ generation, requestId, slot }`，`requestId` 是非零 canonical 十进制 u64。结果精确为 `{ requestId, state, value }`，`state = ready | missing | unavailable`，只有 `ready` 带值。
- `metawork.drafts.write`：异步命令，payload 精确为 `{ generation, requestId, slot, value }`，`value` 为 null 时删除。值的形状不符合槽位、超过上限或 Task 与 Workspace 不在当前历史中时不写入。结果精确为 `{ requestId, outcome }`，`outcome = saved | removed | superseded | too_large | quota_exceeded | busy | unavailable | failed`；`superseded` 表示同一槽位后来的写入在它开始之前取代了它，`busy` 与 `failed` 可以重试，其余不重试，Host 保留原有内容。
- `metawork.drafts.importLegacy`：过渡兼容，见[过渡兼容](transition-compatibility.md)。payload 精确为 `{ generation, requestId, items }`，`items` 为 1–128 项 `{ operationId, record, content }`，`record` 是交接记录，`content` 是交接内容槽位的值或 null。结果精确为 `{ requestId, outcomes }`，每项 `{ operationId, outcome }`，`outcome = imported | present | invalid | unavailable | failed`；解不开的项不出现在结果中，Renderer 按 `invalid` 处理。Host 只填补它还没有的交接，已有的不动。

## Inbox commands

实时 context 必须包含 key-free、URL-free 的 `inbox`：`binding`、`state = unavailable | checking | ready | reauthorize | unreachable`、`storage = persistent | temporary | full | failed`、`foreground`、nullable `unreadTotal`、nullable `syncedAtMs`、`conversations`、`conversationsLoaded`、`loadingConversations`、`hasEarlier` 与 nullable `diagnostic`。`binding` 是当前 MetaTeam 连接的版本号，连接出现、消失或被替换时推进，inbox 命令都要带上它。`state` 只反映连接健康；`storage` 单独反映本机镜像（`temporary` 本次运行在内存，`full` 磁盘满、写入暂停，`failed` 不可用），不算 `unreachable`。`foreground` 表示应用在前台。`unreadTotal` 只在 `checking`、`ready` 或 `unreachable` 时出现，数字以 MetaTeam 为准，后者表示仍在显示最近一次成功的结果；`syncedAtMs` 是最近一次成功同步的 Unix 毫秒。`conversations[]` 每项为 `{ peerId, username, name, unread, latest, lastAtMs, revision }`，`username` 为已知的成员用户名或 null，`peerId` 唯一，`peerId = "me"` 是用户发给自己的会话；`latest` 为 null 或 `{ id, direction, preview, sentAtMs, unavailable }`，`unavailable = invalid | credential` 时最新一条无法显示、`direction` 为 null、`preview` 为空，否则 `unavailable` 为 null、`direction = in | out | self`；`lastAtMs` 为 null 或该成员最近一条未读的时间；`revision` 在这个会话里任何显示内容变化时增大，正在查看的会话一定出现在列表中。`unread`、`sentAtMs`、`lastAtMs`、`revision`、`binding` 与 `unreadTotal` 都是 canonical decimal `u64` string，id 一律是字符串。`state = unavailable` 时列表为空。`diagnostic = { phase, cause, elapsed }` 只在 `unreachable` 且请求本身失败时出现，与 `updates.checkDiagnostic` 同为封闭词汇。切片不携带设备 key、服务地址、MCP endpoint 或任何 header。领域规则以[Product 架构](product-architecture.md#210-消息收件箱)为准。

`metawork.inbox.retry` 与 `metawork.inbox.loadEarlier` 是同步 command，payload 都精确为 `{ binding }`，result 都是 `{ outcome: "accepted" | "rejected" | "unavailable" }`，结果经 `inbox` 切片送达。retry 是用户的重试：清零所有退避（含内容类失败的），越过授权拒绝，立即查一次身份、同步并读未读事实；长连接在等待重连或已停止时立即重开，在线或正在连接时保持不动；没有可用连接且上次是凭据读取失败时，它还会重新查找连接。loadEarlier 显示更多会话：本机还有时加大列表行数，没有了而全局历史未完整时向 MetaTeam 往前取一页；本机还没有任何同步结果、或全局历史已完整且本机已显示全部时拒绝。binding 与当前连接不符时为 rejected。

`inbox.accountScope` 是 Host 提供的稳定账号摘要，身份未知时为 null。`readTask` 的 `task.canLink` 表示本次响应已确认当前账号与真实任务编号，编号补显仅供阅读。

`metawork.inbox.markRead` 是同步 command，payload 精确为 `{ binding, peerId, upToId }`，`peerId` 规则同 `readConversation`，`upToId` 是 Renderer 显示过的一条消息或占位行的 id（不是发送回显）；result 为 `{ outcome: "accepted" | "rejected" | "unavailable" }`。它只说明用户在前台看到了该会话直到这一条，是否发出、何时发出、标到哪一条由 Host 决定（见[已读](product-architecture.md#210-消息收件箱)），结果经 `inbox` 切片的未读数送达。应用不在前台、binding 不符、授权被拒、身份未知或 Host 不认识该会话时为 rejected。

`metawork.inbox.readConversation` 是异步 command，request 精确为 `{ generation, binding, requestId, peerId, page, anchorId, sinceRevision }`：`generation` 是当前 Bridge 连接代，必须与发起请求的连接一致；`generation`、`binding` 与非零 `requestId` 都是 canonical decimal `u64` string。`peerId` 必须是列表、未读联系人、成员目录中的成员，或 `me`。`page = latest | before | changes`：`latest` 取本机最新一页，并让 Host 向 MetaTeam 读一次该成员最新一页；`before` 带 `anchorId`（Renderer 已显示的最早一条），取它之前的本机一页，本机翻到头而历史还没到开头时 Host 先向 MetaTeam 往前取一页再回答；`changes` 带 `sinceRevision`（canonical `u64` string），取该会话里 revision 大于它的消息。不用的那个字段为 null。本机还没有任何同步结果时，`latest` 挂起，直到首次同步提交了第一批、首次同步失败、身份变化、授权被拒、本机库不可用或关闭。response result 精确为 `{ binding, requestId, state, peerId, revision, messages, hasEarlier, complete }`，`state = ready | stale_binding | unknown_peer | superseded | unavailable | forbidden | not_found | failed`，非 ready 时 `messages` 为空。`forbidden`、`not_found`、`failed` 只是这一次读取的结果，不改变 `inbox` 的连接状态。`messages[]` 按时间从早到晚，每项为 `{ id, kind, unavailableReason, direction, fromPeerId, fromName, fromAgent, unread, recipients, text, truncated, sentAtMs, taskIds }`：`kind = message` 时 `unavailableReason` 为 null，`direction = in | out | self`、`fromPeerId` 与 `fromName` 非 null；`kind = unavailable` 时 `unavailableReason = invalid | credential`，`direction`、`fromPeerId`、`fromName` 为 null，`text` 为空，`recipients` 与 `taskIds` 为空。`fromAgent` 为 null 或发出它的 agent（`客户端@主机名`），`unread` 表示用户收到它且本机记为未读，`recipients[]` 为 `{ peerId, name, read, readAtMs }`（`readAtMs` 为 null 时可能仍已读，只是时间不可用），`taskIds` 为字符串数组；同一页里的消息 id、每条消息的收件人与 taskId 都不重复。`latest` 与 `before` 的 `revision` 是该会话当前的 revision，Renderer 从它读 `changes`；`changes` 的 `revision` 是本次已包含到的 revision，Renderer 拿它继续读，直到追上列表里这一行的 revision。`complete = false` 表示这一页接不上 Renderer 手里的内容，Renderer 改读 `latest`：本机镜像重建或换库之后；`changes` 里同一个 revision 超过一页 50 条；`before` 的 `anchorId` 已不在本机镜像里；`changes` 放不进结果上限。`hasEarlier` 表示第一条之前还有消息，本机或 MetaTeam 上；`changes` 页为 false。一页最多 50 条、约 512 KiB 正文；`latest` 与 `before` 放不进 Native SDK 1 MiB 结果上限时，Host 只返回能放下的最新一段并置 `hasEarlier`，只有单条消息本身就放不下时才截断它的正文并置 `truncated`；`changes` 放不下时回空页与 `complete = false`。同一时间只有一个会话页在读，新请求让等待或执行中的旧请求立即以 `superseded` 结束；向 MetaTeam 读同一成员的请求排队，读另一成员的请求取消前者。

`metawork.inbox.readTask` 是异步 command，request 精确为 `{ generation, binding, requestId, taskId }`，`taskId` 不能是 `.` 或 `..`。response result 精确为 `{ binding, requestId, state, task, file, project }`，`state = ready | stale_binding | superseded | unavailable | forbidden | not_found | failed`；ready 时 `task`、`file`、`project` 恰好一个非 null，其他状态三者都为 null，且同样不改变连接状态。`task` 为 `{ id, name, progress, state, path, description, assignees, createdBy, updatedAtMs, lastNote, notes, children }`，`lastNote` 与 `notes[]` 的项为 `{ text, atMs, by }`（`notes` 从早到晚），`children[]` 为 `{ id, name, progress }`。`file` 为 `{ id, name, tag, sizeBytes, mime, description, by, updatedAtMs, path, content, contentTruncated, downloadable }`，不含任何地址。`project` 为 `{ id, name, description, path, updatedAtMs, files, filesTruncated, fileTags }`，`files[]` 为 `{ id, name, tag, sizeBytes, mime, by, updatedAtMs }`，`fileTags[]` 为 `{ tag, count }`。`id` 是 MetaTeam 返回的 id，可能与请求的不同；除 id、名称与列表外的字段都可为 null；子任务、项目文件的 id 与分类名不重复。放不进 1 MiB 结果上限时，Host 依次缩短文件内容（置 `contentTruncated`）、描述、最早的进展、子任务与项目文件列表（置 `filesTruncated`）。

`metawork.inbox.openFile` 是异步 command，request 精确为 `{ generation, binding, requestId, fileId }`，规则同 readTask。Host 重新读取该文件的详情，用其中当次有效的下载地址在系统浏览器打开；地址不经过 Renderer。response result 精确为 `{ binding, requestId, state }`，`state = opened | stale_binding | superseded | unavailable | forbidden | not_found | not_downloadable | failed`；`not_downloadable` 表示该 id 不是文件，或没有可用的下载地址（含设备 key 的地址同样拒绝），`failed` 包括系统拒绝打开。

`metawork.inbox.send` 是异步 command，request 精确为 `{ generation, binding, requestId, peerId, text, requestKey }`：`peerId` 是 Host 能命名的会话（列表、未读联系人、成员目录中的成员，或 `me`），Host 以该成员 id（`me` 即发给自己）作为地址。`text` 去掉空白后不能为空，只受 Bridge 消息上限约束。`requestKey` 是 8 到 64 个字母、数字或 `-`，作为 `X-Request-Id`；用户重试同一条消息时 Renderer 原样带回它，Host 与 HTTP 引擎都不会自行重发。response result 精确为 `{ binding, requestId, state, message }`，`state = sent | stale_binding | unknown_peer | busy | superseded | unavailable | forbidden | not_found | rejected | failed`；`message` 只在 `sent` 时可能非 null，是 MetaTeam 答复的这条消息，形状同 `readConversation` 的消息，只用于提前显示：它不进入本机镜像，随后的同步把它带进来，`changes` 带回同一个 id 时 Renderer 以它替换回显。`failed` 表示没有答复或服务出错，同一个 `requestKey` 重试至多被接受一次；`rejected`、`forbidden`、`not_found` 由 MetaTeam 对同一个键重放，只有改过的消息（新键）可以再发。`busy` 表示另一条正在发送，什么也没发；`unknown_peer` 表示 Host 不认识这个会话。发送只影响那一条消息，不改变连接状态；Bridge 断开时以 `superseded` 回答，但发送本身继续完成。

`metawork.inbox.listPeople` 是异步 command，request 精确为 `{ generation, binding, requestId }`，Renderer 在打开消息页或显式重试成员读取时调用。response result 精确为 `{ binding, requestId, state, people }`，`state = ready | stale_binding | superseded | unavailable | forbidden | not_found | failed`，`people[]` 为 `{ peerId, username, name }`，排除该 MetaTeam 连接绑定的账号本人，`peerId` 不重复，`username` 可为 null，非 ready 时为空；新请求让未完成的旧请求以 `superseded` 结束。

inbox 的 command 都要求绑定窗口与主线程；格式错误、多余字段、连接代不符、零 `requestId`、非法 `page`、`anchorId` 或 `sinceRevision` 与 `page` 不配、id 为点段、空文本或非法 `requestKey` 时返回 handler failure，不透露消息。Bridge 连接断开或重连时，Host 立即以 `superseded` 回答所有未决的请求，之后到达的结果不再发送。
