# MetaWork 产品需求

> 状态：v0.5，确立持续可达的主界面、Task 执行配置与设置边界
> 日期：2026-07-22

## 1. 产品定义

MetaWork 是一款桌面 Agent 应用。它帮助用户在本地工作区中创建和管理 Task，观察 Agent 推理后的可见工作过程，处理工具审批，并查看最终结果。

Agent 面向用户简洁地以 MetaWork AI 助手介绍自己，不主动介绍底层执行内核、模型名称或模型厂商；仅在用户明确询问相关技术信息时，依据会话运行环境提供的事实回答，可用能力也以该环境为准。新建及恢复的内部 Session 使用同一产品身份，子代理保留委派任务角色并归属于 MetaWork。此身份由 Agent 层维护，不增加用户配置入口。

MetaWork 的核心不是模拟终端或展示 Agent 执行流水，而是让用户围绕 Task 提交要求、在必要时介入并读取回复与结果。底层 Run、Tool、usage 和恢复事实只在其产品用途需要时进入界面。

本文只定义产品对象、行为、范围与能力要求；用户界面的信息架构、呈现、交互、视觉与 capability gate 由 [UI 设计规范](ui-design.md)统一定义。

## 2. 产品目标

- 提供清晰、稳定的桌面 Agent 工作入口；
- 支持一个或多个工作区及其 Task；
- 以结构化 UI 展示 Agent 文本、工具调用、进度、审批和结果；
- 允许多个 Task 独立运行和切换；
- 在取消、刷新、关闭和异常后给出明确且可信的状态；
- 首次启动直接进入 应用主界面；可信 Snapshot 建立前不开放 mutation；
- 让用户在创建 Task 前清楚确认 Workspace 与模型，并把低频 API 管理收口到设置；
- 为未来的后台任务、持久化恢复、通知和多 Agent 协作保留合理产品边界。

## 3. 非目标

MetaWork 当前不定义为：

- 完整 IDE；
- Terminal Emulator；
- 旧 AgentCore CLI 的图形化字符镜像；
- 远程 Agent 托管平台；
- 通用浏览器；
- `.native` UI 迁移项目；
- 同时维护 React 和 `.native` 两套 Renderer 的产品。

终端能力未来可以作为一个明确的工具视图存在，但不构成 AgentCore 与 UI 的基础协议。

## 4. 核心对象

### Workspace

代表 Agent 工作所针对的本地目录、任务上下文和授权身份。Workspace 是独立产品对象，不得仅从已有 Task 的路径反向推导。Manual Workspace 首次由用户通过 Host 原生目录选择器明确选择；已保存的选择跨重启保留，Host 验证该精确目录仍存在且可打开后允许直接点选，不要求重复 picker 确认；目录失效或 canonical 路径已改变时才提示不可用并要求重新选择。选择器确认本身就是该目录的产品授权，不追加 `trust`、`Use this folder` 或 Renderer boolean。一个 Manual Workspace 可以承载零个、一个或多个共享文件上下文的 Task；Automatic Workspace 在调用方请求系统分配时由 Product 创建，一个独立目录精确归属一个 Task。两者共用同一个 Workspace registry、Task 引用和 AgentCore admission，`kind` 只表达目录取得方式；Renderer 不得从路径或目录名推断 `kind`。Workspace 当前不是 OS sandbox 或 strict security 边界；未来只有文件、进程、network、symlink 与 TOCTOU enforcement 通过独立 Gate 后，才能扩大其安全承诺。

### 项目

项目组织围绕同一项工作的 Task，并关联一个供新 Task 默认使用的 Manual Workspace。项目复用该目录的稳定身份，由独立入口状态控制是否显示；一个项目可以为空，一条 Task 最多归属一个项目，也可以没有项目。Task 创建后可独立整理项目归属；移入、换项目或移出只改变组织关系，文件、执行、Skill 和授权继续使用 Task 自己的 Workspace。

### Task 与内部 Agent Session

Task 是用户可持续补充的产品工作上下文，绑定实际 Workspace 并独立保存可空的项目归属，拥有消息、运行状态、Run 历史、Session maintenance 历史和不含 secret 的 execution binding 历史。Task 的下一轮模型意图独立于全局默认、实际 Session 配置和已接纳 Run，持久保存完整来源与模型及单调 revision。用户可以在已有 Task 中主动跨 Provider 选择下一轮模型。目录变化不改写已选模型，modelIntent 为空或目标失效时要求用户明确选择，不从历史模型名或偏好推测 Provider。无 intent 以 revision 0 提交并建立 revision 1；原来源已不存在时仍以当前 intent revision 提交，不能重置并发保护；全局默认 Provider 变化不改写已有 Task 的来源，默认 credential、protocol、source 或 generation 变化不单独锁死仍可用的模型选择。运行中选择只影响未来 Run，保存失败保持原意图，结果不确定须经历史恢复确认后才能发送；执行切换失败保留选择及草稿，不得静默换回原模型或默认模型。attached Task 在当前进程中持有一个内部 Agent Session 与 Conversation；Session 是执行生命周期术语，不是第二个产品对象或 Renderer 身份。Run、会改变 Conversation 的 maintenance operation 与 Conversation restore 共用一个 Product Task-owned active operation 槽，不能并发进入同一 Session。历史 Task 可以跨重启恢复为 detached 记录：已有 Conversation 历史时，Host 必须证明最新 checkpoint 精确覆盖所有 included operation，并证明 Task/binding、Workspace 与 ExecutionConfig authority；若从未形成 checkpoint 且全部历史都被明确排除在 Conversation 外，则可以在原 Task 上建立空 Conversation，并从 Product 历史高水位继续分配 operation id。两种路径都不得重放历史输入。Skill、MCP 与 Permission authority 是否完整恢复只决定恢复后的能力状态；它们失效时接受 AgentCore 的 degraded Session并安全收缩能力，不能否定 Conversation恢复成功。

记录和展示容量不足不得终止 Run 或改写真实执行结果；已知记录缺口必须在所属 Run 明确呈现，完成仍可被用户查看、归档并持久保存为已读。真实依赖违约和非容量 Host 失败仍须失败收口；具体消费边界见 [AgentCore 集成契约](agentcore-integration.md#8-event-pump)。

当前 Agent Session 因运行失败进入 poisoned 后，Host 必须在本轮 terminal、checkpoint 与资源引用全部收口后关闭并释放该 Session，再把同一 Task 转为可恢复的 detached 历史；用户后续发送消息沿既有 Conversation restore/fresh attach 路径继续，不要求结束 Task 或创建新 Task。Session close 或资源 release 失败时必须保留真实的 attached/closing 状态并拒绝伪恢复，不能丢弃 owner、泄漏资源或自动无限重试。Host 确认可重试时允许用户在原 Task 重试关闭，完成后按普通会话恢复资格继续，失败消息仍需显式重发。

MCP 不可用不得阻止普通 Text Task 创建。每轮 Run 开始前，Task 的 MCP 工具集合按此刻新建 Task 会得到的集合重新确定；进行中的 Run 不变。标题栏中的只读任务信息显示最近一轮开始时（尚无 Run 时为创建时）的 MCP 状态，区分有可用工具、MCP 已就绪但没有放行的工具，以及 MCP 不可用；本进程内没有该事实时不显示。该信息不能包含 server、tool 或 credential 细节。

### Turn / Run

Turn 是用户提交的一次交互；Run 是 AgentCore 为该交互进行的一次实际运行。产品必须区分排队、运行、同步等待用户、已完成、已取消、失败和中断等状态。当前 ABI v1 提供的 `max_turns`、`tool_loop` 等受控停止不得伪装成完成或笼统失败；成本预算停止只有在 AgentCore 发布相应 typed capability 后才进入产品状态。

未来具备相应 AgentCore capability 后，再加入可恢复 `suspended`、持久化恢复和后台转换状态。

### Tool Call

代表 Agent 发起的一次工具调用，包含工具名、输入、进度、结果、错误和耗时。Tool Call 应通过结构化卡片展示，而不是依赖终端字符解析。

### File Changes

File Changes 是一次 Run 内由 AgentCore typed `file_changes` observation 记录的文件副作用审查事实，归属 Run 而不是单个 Tool。产品接纳 `created | modified | deleted | moved` 的 `applied | partial` 记录，包括嵌套 Agent 产生的记录；同一文件的多次修改在事实层保持多条稳定顺序，在 Review 里按顺序合并成改动前后的一份对比；接不上的分段显示并说明中间有其他改动。它不从 Tool 文本、Bash 输出、Git、Workspace 当前状态或 File Preview 反推，也不表示用户已经接受修改或文件仍保持当时内容。

用户可以从已结束且回执已处理完的轮次，将 File Changes 中已应用的新增或修改文件加入交付成果。Host 验证当前工作区文件。加入的文件与模型呈现、Host 生成的成果是同一种记录，记在该轮，位置在该轮回复末尾。同一会话内同一工作区路径复用已有成果。一轮的成果已有 64 个不同文件时不能再加入，界面在操作处说明这一轮的成果已满。

Windows 上名单内类型的工作区文件可以用系统默认应用打开原文件，DOCX、XLSX、PPTX 须先通过内容检查；HTML 在两个平台都可以在右侧 Task Panel 直接显示成网页、切到源码，也可以交给系统默认浏览器。名单只收打开即阅读、播放或编辑的类型，由 Host 按最后一个扩展名判定；不在名单内的类型不交给系统打开。macOS 可能按扩展属性或访达替身把文件交给扩展名之外的应用，默认应用打开在那里验证通过之前不开放。外部应用保存到原路径后，后续对话可基于该文件继续修改。

### Approval / UI Request

代表 Agent 继续工作前仍缺少的授权决定；由用户回答，或在用户选择自动评审后由 Host 接纳审核器的本次建议。它不是 Tool 名称、Shell 语法或产品安全感的可视化。一个正式权限请求必须对应当前 authority 尚未覆盖、值得中断、可准确描述且执行层能兑现的具体能力或 effect；已由 Workspace picker、当前 Task authority、已配置服务或系统原生授权覆盖的决定不得重复询问。当前 MetaWork Agent 只开放 AgentCore 同步工具 permission；该请求仍是 compatibility baseline，不表示现有 payload 已具备上述完整 effect 语义。AgentCore ABI v1 虽支持结构化问题回答，但该 built-in 不进入 MetaWork Agent 能力集合。需要补充信息时，Agent 以普通 Assistant 回复结束当前 Run，用户通过 Composer 继续。同步等待期间 Run 仍占用 executor slot，不形成可持久化挂起点。计划审批、自定义结构化交互和 typed effect confirmation 只有在 AgentCore 发布相应控制协议并通过 MetaWork 产品验收后才进入产品范围。

### Account、Models 与 ExecutionConfig

Account 是 MetaWork 的 Metask 账号控制面，只负责 OAuth 登录、当前已验证 identity 与 Account credential 生命周期。Product Control 的 Models aggregate 是模型提供方，拥有内置 Metask provider、OAuth-authorized model catalog、新任务起始偏好、source generation、用户管理的 Custom Provider、模型持久化和解析合同。Account 的有效授权是 Metask provider 可用的前提，但两套体系不互相拥有：Account 退出使 Metask provider不能继续目录加载或新解析，不影响 custom source，也不回收已经交给 Task/Run 的 binding。Product Control 按明确目标解析配置、分配 execution generation 并为每个 Task 安装 owned `ExecutionConfig`，不持有全局默认执行配置。配置包含 typed `protocol + model + base_url`、opaque credential 和 binding generation。durable Task 与历史保存 Workspace、无 secret 的模型意图及实际执行 binding facts，不保存 Account identity、credential 或完整 Provider 配置。

### Scheduled Task

Scheduled Task 是持久自动化定义，独立描述“做什么、何时触发”。Task 是一次真实执行及其结果历史，Schedule 是触发规则，Skill 是独立的可复用执行方法；Scheduled Task 不保存 Skill identity、catalog revision 或参数，也不是 AgentCore Session、交互式 Task 草稿、Skill 子对象或第二套 automation 数据面。用户需要采用某个全局 Skill 时可以在任务指令中表达，但 occurrence 始终按普通 Text Run 重新经过当前 Execution、Workspace、容量和 shutdown admission，成功后创建一个新的真实 Task，再通过现有 bounded Executor 启动。每个 occurrence 都请求新的 Automatic Workspace，Scheduled Task 界面不提供 Manual Workspace 选择。Scheduled Task 只持久化无 secret 的指令、固定 PermissionProfile、触发游标、有界 occurrence 事实和 `ModelRef + source_generation + protocol`；不持有 API Key，也不持久化 Product Control 的进程内 execution generation。默认 profile、起始偏好或 Workspace authority 变化时不得静默改绑或重放。occurrence 使用定义固定的非交互 authority，只能执行或以 typed reason 停止，不能进入同步 permission wait、临时升级或把通知当作远程审批通道。

### 持久数据与恢复

本机数据的分类、保存、恢复、改格式和删除以[数据存储规范](data-storage.md)为准。旧磁盘内容不能仅因当前版本不接受就被描述为当前数据或已经迁移。

交互式历史持久化异常不得冻结整个应用，但 UI 必须持续可见地说明当前更改尚未确认保存。会控制重复外部 effect、权限或 credential 生命周期的持久 authority 不可信时，只对相关能力 fail closed，不得扩大到无关 Task。

## 5. 产品功能需求

以下是目标产品需求，不代表当前 ABI v1 baseline 已全部实现。

### 5.1 工作区

- 用户可以选择并打开本地 Workspace；
- Host 校验并保存 Workspace 的规范路径；
- Workspace 记录 immutable `kind = manual | automatic`。Manual Workspace 可承载多个 Task；Automatic Workspace 精确归属一个 Task，两种 kind 不允许对同一 canonical root 相互转换；
- Application 只通过 Native SDK `.data` 目录规则解析系统默认上级目录 `<MetaWork data dir>/workspaces`；Workspace owner 在独立的 schema 1 配置中持久化 `system_default | custom` 选择，custom 值是用户在 Host 原生目录选择器中确认的 canonical absolute path。Renderer、Bridge payload、cwd、home 和环境 fallback 都不能提交或决定该路径；
- 每个 automatic Task 使用 `<effective automatic root>/<16 位随机小写 hex>` 独立目录，同一 Task 的后续 Run 复用该目录。分配必须 exclusive create、有界重试、校验 canonical containment；失败不能回退到共享目录或另一个上级目录；
- automatic root 设置只影响修改后新建的 Task；已存在的 Workspace、Task、Run、Session、checkpoint 和历史记录继续引用创建时的 canonical root；改这项设置不迁移、不删除也不猜测旧目录。Scheduled occurrence 在每次触发时使用当时已提交的 effective root；
- 任一历史 Automatic Workspace 的精确 canonical root 都不能重新注册为 Manual Workspace；当前 effective automatic root 及其子目录也是保留命名空间。custom root 不得等于既有 Manual Workspace，不得等于或位于任一既有 Automatic Workspace 内；它可以是既有 Automatic Workspace 的祖先。用户通过原生 picker 明确选择 automatic root 的祖先仍只取得该 Manual Workspace authority，不因此获得 strict isolation；
- Product 投影 必须把 Workspace 作为独立对象发布，至少包含稳定 identity、kind、显示名称、规范路径、当前授权状态和可汇总的 Task 信号；每个被 Task 引用的 Automatic Workspace 必须出现在同一 canonical snapshot；
- New task 工作目录菜单中的已有目录与侧栏项目列表共用同一组已登记项目。其他本地目录可通过文件夹选择器选中，选择结果保存在当前草稿中。最近使用与重新授权以 Workspace 投影为准。Automatic Workspace 的 owning Task 仍可导航；
- New task 工作目录控件负责选择、登记和重新授权 Manual Workspace，保持其现有项目入口状态。Automatic Workspace 上级目录仍由独立全局存储策略设置。设置覆盖主界面内容区，保留窗口壳层和底层内容的挂载，关闭后恢复原 Task、草稿、滚动和焦点；Renderer 不维护全局 active Workspace 镜像；
- 侧栏“添加项目”经 Host 原生 picker 登记或恢复目录并显式建立项目入口，零项目时仍可用。入口跨重启保存，移除只隐藏分组，保留目录登记、Task 归属、授权、Run 和 Session；再次添加同一 canonical 目录或首次发送使用该目录的新 Task 时恢复分组。仅选择工作目录不建立或恢复入口。每个已登记的 Manual 目录占用一个目录名额；目录登记达到上限时仍可选用已登记的目录。固定不变式为有项目入口就有目录登记：撤销目录授权成功时一并移除其入口、释放目录名额，Task 的项目归属仍保留。撤销只收口实际使用该目录的 Task，同项目但工作在其他有效目录的 Task 继续从“最近”访问；失败保留登记与当时入口状态。Automatic Workspace 仍随 owning Task 管理；
- 用户可以从项目菜单打开其默认目录，从 Task 信息打开该 Task 的实际 Manual 工作目录。系统文件管理器直接进入目录，不切换 Task、不改变授权或历史；只允许打开当前可用且未脱敏的已授权 Manual Workspace，目录缺失、身份变化或系统打开失败须明确反馈，不自动重试；
- 后台创建 Automatic Workspace 不修改 Manual Workspace recent order 或 Renderer New task draft scope；manual 与 automatic record 使用独立容量，后台 Task 不得耗尽用户打开 Workspace 的能力；
- automatic root 配置缺失时初始化为 system default。配置坏了时按[数据存储规范](data-storage.md#5-读不了怎么办)另存原文件，新建 Task 和定时任务改用 system default，并告诉用户现在用的位置。配置读不出来、提交结果不确定，或已保存的位置不可用（例如磁盘没有接上）时不切换、不写配置，保留原事实并 fail closed；这几种故障只关闭 `automaticWorkspaces` capability 并对 automatic admission 返回 typed unavailable；Account、显式 Manual Workspace 和其他可用功能仍可使用；
- bounded Task/Workspace 产品历史跨 Host 重启恢复，但恢复后的 Task 只读且不得伪造 Agent Session 或 Conversation；Automatic Workspace 目录在 Run 结束、shutdown 和重启后保留，不扫描目录来恢复或猜测 Task/Workspace。删除 Task 时，它的 Automatic Workspace 目录是空的就一起删，有文件就保留，启动时的清理见[数据存储规范](data-storage.md#7-删)。目录浏览和其他磁盘清理属于后续独立能力；
- Task/Workspace 历史持久化是交互式主流程的 best-effort projection：历史读取、解码或写入失败时保留原文件与诊断，当前进程仍允许 Workspace 选择、新建 Task、Run、权限响应、取消与后续 mutation；读取或解码失败后本进程不覆盖不可信 store，明确写失败则在后续完整 snapshot 时重新尝试保存，结果不确定时先重新读取，读出结果之前新的一轮先等待并说明原因，已经在运行的不受影响。Host 必须为非健康 store 发布 Product-owned 显式恢复动作；结果不确定时这个动作只是马上再读一次，什么都不替换；其他时候用户确认后，Application 只把当前 canonical 文件改名保留为 recovery copy，并原子写入 Product 编码的当前内存 snapshot，不读取、迁移或删除旧格式。只有 Task 物理删除和 Scheduled occurrence 等明确要求 durable-before-release/effect 的局部事务可以因本次提交失败而拒绝，拒绝不得冻结其他 Product Task 或整个应用。历史 writer 暂忙时，已受理的 Task 删除等待可写后继续，确认后释放资源；
- 文件和工具能力最终必须受 Workspace 与显式权限约束；
- UI 分别说明当前 Task 的项目归属和实际工作目录；非空归属的入口已移除时显示“项目已移除”，不由实际路径猜测项目；
- strict Workspace security 未验证前，产品必须明确限制使用范围，不能制造虚假的安全承诺。

### 5.2 账号、Provider、模型与执行配置

新 Task 必须提交完整 `ModelRef + expected source generation + expected catalog generation`；Host 精确解析目标来源、当前 protocol、endpoint 与 credential，建立 Task-owned execution binding。起始偏好不授予执行资格，不存在进程级 active default execution 或空选模创建路径。已有 Task 与 Run 保留自身 generation 和历史事实。

New task Composer 汇总 Metask 与所有 Custom Provider 的 ready 模型，以完整来源与 model id 区分候选。无草稿选择时使用 Host 保存的起始偏好。Metask 起始偏好按显示名在当前可选 Metask 对话目录中区分大小写匹配，唯一匹配时采用该项的当前模型 ID 和目录代次。未保存显示名、零匹配或重名时要求明确重选。显式草稿选择和 Custom Provider 偏好按完整来源与模型 ID 解析；无偏好时要求明确选择，不自动采用目录首项。偏好或草稿选择失效时保留模型名称与草稿，允许选择其他合法候选，仅阻止无效发送，不回退其他模型。Metask 模型的 VIP 等级要求高于当前账号时，仍列出并说明原因，但不能新选；已经选了它的保留选择，新建任务按选择失效处理，已有 Task 仍可发送，由服务判断。所有创建均提交显式完整目标；创建成功后保存 Task 模型意图。

Metask 模型在 `/v1/models` 的 `capabilities.reasoning` 里声明了至少两档可选的推理强度时，用户可以在输入框的模型菜单里为这个模型选一档。可选项就是声明的档位，按声明顺序；没有“默认”这一项，也没有“不推理”。每个 Task 记着用户为它当前的模型选的档位：在一个 Task 里改，只影响这个 Task，从它的下一轮起生效，正在运行的一轮不变。用户在 Task 里或新建任务页为一个模型选的档位，同时成为这个模型“上次选的”：新建 Task、把 Task 换到这个模型时从它开始，之后各管各的。没选过时用模型声明的默认档；模型没有声明，或声明默认不推理，就用离“中”最近的一档，一样近时取高的。菜单总会选中一档，发送时带上的就是这一档。没选过时用的档位不算用户的选择，不保存；模型的默认档变了，没选过的 Task 跟着变。Task 记着的档位模型暂时不提供时，按没选过处理，恢复提供后继续用。定时任务记着自己的档位，每次运行都用它：新建或换模型时从这个模型上次选的开始，在定时任务页可以另选；在那里选的不算“上次选的”，别处再选也不改它。声明不足两档的模型、生图、生视频、生音频模型和自定义服务商的模型都不显示这一项，模型详情里也不提。规则见 [Product 架构](product-architecture.md#21-models-aggregate-与-account-handoff)。

- 普通用户通过 Metask OAuth 登录，不需要手工填写 protocol、model、base URL 或 API Key；
- 模型选择只列能对话的 Metask 模型，生图、生视频、生音频模型不出现在对话选择里；判定只看服务声明的端点，规则与协议优先级由 [Models source 合同](product-architecture.md#21-models-aggregate-与-account-handoff)拥有。图片等输入能力不影响展示资格，Host 对设置选择与新的执行解析使用同一合格目录。
- Metask managed Provider 使用 OAuth access token 直接访问固定的 `/v1/models` 与 [Models 按明确端点声明选择的执行 endpoint](product-architecture.md#21-models-aggregate-与-account-handoff)，没有可用对话端点声明的成员不作为执行候选，不存在第二次 API Key 选择或配置；用户管理的 Custom Provider 不要求 Metask 登录，但必须先显式创建、配置并通过模型测试，实际执行时由 Host 解析为 Task-owned 配置；
- `AccountView` 只发布 `state`、Host 此刻接受的动作 `actions`、是否在等着连上 Metask、用户自己最近一次命令的结果 `attempt`、经过验证的 `accountId`、best-effort `displayName`、由 Account Host 生成的可选登录邮箱/手机号脱敏提示、Account-owned稳定错误和无 secret 的 Metask账户摘要；资料字段缺失或异常不得阻止登录，完整邮箱和手机号不得越过 Bridge。当前摘要发布按 `Asia/Shanghai` 日历日对齐的最近 53 个周列的每日 Token历史及已记录费用、同步时间和安全错误，以及 VIP 等级；不发布余额、今日或累计用量。摘要不得包含 catalog、model、selection、source、execution、Task admission、Custom Provider、API Key、请求/RPM/TPM/响应时间、标准费用、订阅额度或模型分布。`ModelsView` 独立发布 Metask/custom source 目录、起始偏好、Models revisions、persistence health 与脱敏 Custom Provider；`NewTaskAdmissionView` 只发布通用创建资格，以及以 Metask 模型新建任务是否被连接挡住。精确 wire 以 [Bridge 合同](renderer-bridge-contract.md)为准。三者不得互相伪装；
- Account 的 `checking | signed_out | authorizing | authenticated` 状态都不得替换主界面；登录、等待和取消动作通过 主界面的账号入口、Account 设置及新任务的模型准备引导表达；引导复用同一 Account 命令。可信根 Snapshot 建立前主界面保持不可操作，确认根连接失败后才切换到独立连接恢复表面；已有 live Task 始终可查看和停止；
- 新任务首次缺少模型服务时提供可跳过的开始引导，用户可以登录 Metask 或在运行时能力允许时配置自己的模型服务；可用自定义模型不依赖 Metask 登录。引导只负责用户主动选择入口，不自动登录、配置或发送。跳过后保留草稿，并在输入区按 Host 事实说明模型阻塞原因及可用恢复动作；检查、加载、已有配置失效和存储恢复不得被笼统解释为首次配置。展示、跳过和返回规则由 [UI 设计规范](ui-design.md#141-首次启动) 定义。
- 登录无效即进入 `signed_out`。已验证会话的续期结果不确定，或被服务端明确拒绝时，同样进入 `signed_out`，与重启后的结果一致；能证明续期请求没有发出的失败，保持已登录并自动重试。没能确认的登录（启动时请求没有发出，或 token 已换好但身份暂时取不到，重新登录换完 token 之后也一样）不算未登录：停在 `checking` 并自动重试，联网后无需重新登录；用户可以立即重试，也可以重新登录或换账号，登录期间排队的消息继续等，登录未完成则回到原来的确认。已登录时不能直接重新登录，换账号先退出。登录入口在 `signed_out` 和这种没能确认时提供，Renderer 只提供 Host `actions` 里为真的动作，不从错误码推断需要重新登录；读不到凭据库时可以立即重试，已验证会话续期失败后也可以立即重试，退出没删干净时提供“再清一次”。用户自己命令的结果按回执号认，不从错误码变化猜。授权页上用户拒绝才算取消，授权服务器的其他拒绝带原因显示为失败。Renderer 对建立 identity 只提供统一的 `beginLogin`，每次都开始新的 OAuth，不保留“重新认证”“重新打开登录页”“匹配上次账号”或重用 retained refresh token 的分支；retained refresh 只供冷启动 restore。已验证会话出现 `refresh_schedule_failed` 时提供独立的 `retryRefresh`，它只恢复 Host refresh 调度，不建立第二条登录路径；
- authenticated时，账户信息提供唯一“充值”动作，但不显示当前 OAuth 合同无法取得的余额。Renderer 只发送空 payload 的 typed command；Account Host 只在执行时构造并通过系统浏览器打开固定 Metask充值页，不接受 Renderer 提交 URL、token、account id或query，且该动作不改变 Account/Product状态。账户区之外，只有 Product 识别为 Metask 余额/额度不足的失败 Run 提示可以复用同一 typed command，资格同样取当前 authenticated 状态。固定的 Metask 会员页以同样的规则打开，只从等级不够的模型的详情和因等级不够失败的 Run 提示进入；
- OAuth 浏览器授权、identity 提交和执行目录准备不得暴露内部 C1/C2、operation、generation 或凭据存储步骤；
- 系统凭据库读、写或删除登录凭据失败时，说明原因和下一步：凭据库已锁定、拒绝访问，或其他原因。登录时写不进、启动时读不出，原因显示在「未登录」提示和设置 → 账号；退出登录时删不掉，显示在设置 → 账号。说明不提 MetaWork，凭据库按所在平台称呼（macOS 的钥匙串、Windows 的凭据管理器）；macOS 拒绝访问且系统没有弹出对话框时，先提示改过登录密码后还没有重启过的 Mac 重启后重试；其他原因保留原说明，并提示可以重试或通过反馈入口提交带日志的报告。不为此新增界面状态或动作；
- 登录确认后 Models 为这个账号加载一次目录；起始偏好照旧——有就用，没有就要求用户选择，不自动选；
- 目录加载失败不改变登录状态，也不能根据显示名称、列表顺序或模型名猜测 source identity、protocol 或 target；
- 没有可用模型时必须保持已登录状态，说明目录不可用并提供 `重试`；只有 Host 拥有固定、安全的 Metask 管理入口时才显示 `在 Metask 中管理`，Renderer 不拼接外部 URL；
- 登录是 Account-owned操作；目录加载、模型选择和模型持久化是 Models-owned操作。Renderer 只渲染 Host 发布的状态和脱敏候选，不通过 `useEffect`、隐藏点击或本地定时器推进产品状态；
- 账号入口固定显示在一级导航底部。已登录时，菜单按 `displayName → emailHint → phoneHint → 中性已登录文案` 的顺序显示身份；脱敏提示只用于呈现，不参与登录资格判断；查到用户的 VIP 等级时，菜单和账户设置在名称旁显示等级，没查到就不显示，也不显示权益、升级条件或进度；未登录时显示登录动作。其轻量菜单提供产品级设置入口，设置中的“关于 MetaWork”显示产品名和随应用构建注入的 canonical 产品版本，并提供产品官网首页与联系页入口。这些静态元信息不属于 Account、Models 或 Bridge projection，版本检查结果独立由 Product 投影；在未登录与连接异常时仍可打开。接口不可用、Userinfo client 不匹配或响应不可信时不得从 token payload 推断 principal，也不得回退旧 identity；不得由 Renderer 推断，也不得在普通 catalog refresh 或后台定时路径主动更新。身份资料只在登录、恢复、401 后的核实，以及已登录时 MetaWork 窗口回到前台这一用户动作时由 Account 重新读取：回到前台的读取单飞，距上次读到身份不足 60 秒时不读（从 MetaWork 打开过账户页后的第一次回到前台除外），失败时保留现有身份和头像、不回滚登录、不自动重试；
- 已登录时，账户设置与一级导航底部显示用户在 Metask 设置的头像，未设置、地址不合格或下载失败时显示中性人像。头像由 Host 用当次访问令牌从 Userinfo `picture` 指向的固定头像地址下载，只保存在内存，不写盘、不进日志或持久化，退出登录、换账号或登录结束时清除；Renderer 只取得图片本身和有无头像，不取得地址、不自行请求。OAuth 合同不提供修改权限：设置中头像上的铅笔由 Host 用系统浏览器打开固定的 Metask 账户页，用户在那里修改，回到 MetaWork 后按上一条刷新显示。
- Account authenticated 后，Application 使用同一 generation-bound authorization lease 直接启动独立、单飞、有界的 history 同步；新的 OAuth gateway token 不得发送给旧 `/api/v1/auth/me` 或 `/api/v1/usage/dashboard/*`。history 从 `GET https://www.metask-ai.com/v1/usage/stats` 读取以周一为起点、截至上海当天的最近 53 个周列（365–371 个日历日）的稀疏日桶，并固定提交 `scope=user`、`granularity=day`、包含边界 `since` 与不包含边界 `before`；上海日历日边界由 Host 换算为 UTC。登录 identity 只以新 OAuth Userinfo 的非空 `sub`、精确 `client_id = metawork` 与非空 `authorization_id` 作为门槛，并把 `sub` 绑定到 token；`name/email/phone_number` 缺失或异常不得阻止登录。已经 authenticated 后，history 字段缺失、格式错误或请求失败不得回滚登录，已有值在失败时保留为 stale。history 严格校验响应声明的 `scope=user`、`granularity=day`、`timezone=Asia/Shanghai`、查询边界、日桶顺序、Token恒等式及桶合计；`cost_mu` 固定按毫 U 换算为 U。当前已发布响应不以 `unit` 或 `cost_complete` 为必需字段，因此每日金额只呈现为“已记录费用”，不得声称区间费用完整。只有整段响应成功且严格验证后，范围内缺失日期才解释为零使用；失败不得把缺失值补零。不得轮询或自动重试；
- 用户自行添加的模型统一在 `Models / 模型` 设置管理，不提供平级的 `Providers` 页面，也不要求先创建 Provider。该页只负责用户添加模型的配置管理、测试和删除，不展示 Metask 官方模型目录、目录同步或默认模型设置；任务使用的模型在输入区选择。底层 source-qualified selection 与执行资格仍归 Models 与 Product Control 管理。Metask credential authority 由已登录 OAuth 会话隐式提供；用户管理来源的 credential 由 Host 安全持有，通过添加或编辑模型时的连接设置创建、替换，已保存 secret 不显示或回填。管理模型或连接不得隐式修改 起始偏好。Host 只在 management、API Key 直接写入系统 credential storage 与真实模型测试同时可用时开放自定义模型管理，任一能力缺失都隐藏该分组，自定义模型读不出来的说明仍会显示。开放判断只依据当次运行时 capability，不按平台名建立静态 allowlist；
- 普通 Task 通过固定 `GenerateImage` Host Tool 执行图片生成，不要求用户先选择生图模型，也不在 Models 设置提供生图选择。对话选择器只显示对话模型。Host 按 [Product 架构](product-architecture.md#21-models-aggregate-与-account-handoff)优先使用默认生图模型，不可用时在发送前采用当前 Metask 目录中第一个明确合格的图片模型；没有候选时图片能力不可用，文本仍可执行。每个 Run 冻结实际模型与授权；请求发出后的失败或取消不自动换模型重试。用户可以直接说要什么比例，也可以让它修改或参考已有的图片：至多 3 张，来自工作区或本 Task 的附件，结果是一张新图，原图不动。模型不收图时如实说明，不换模型。当前内部测试已启用，发布前仍须完成真实服务和工具集合迁移验收，恢复缺口以[验证规范](validation.md#generateimage-工具集合迁移的恢复缺口)为准。可能收费的事实通过工具说明呈现，生图属于 MetaWork 的常规操作，不出审批卡（见 §5.5），按内容签名识别并原样保存 PNG、JPEG 或静态 WebP，文件扩展名与返回 MIME 必须匹配实际格式；
- 普通交互 Task 可以通过 `GenerateVideo` 用文本生成一段短 MP4，Host 从当前 Metask 目录选择合格模型。生成经过既有工具权限机制，成片保存到当前 Workspace，经 Host 确认后在所属 Run 的助手回复中直接呈现播放器。远端任务提交后停不下来，做完照常计费：所属 Run 不论怎样结束，还没拿到的视频都由应用在后台取回，放在这一轮的末尾；目录明确不在时显示等待，放回后自动继续取。未落盘任务从提交起满 24 小时截止，已经落盘、只差登记的文件可在本次打开期间继续等待；重开后没有落盘路径，仍按未落盘任务的截止时间处理。只查询和下载，不自动重新提交；提交时没有得到任务的取不了。真实 Metask 服务验收以[验证规范](validation.md#generatevideo-验证)为准；
- Task 可以通过 `GenerateAudio` 用一段描述生成一个 MP3：旁白、对话或播客，可以带背景音乐和音效，要念的台词、音色、语气和时长都写在描述里，描述至多 10,000 字，时长至多 6 分钟。模型由 Host 从当前 Metask 目录选择，不要求用户选择，也不出现在对话模型里。与 `GenerateImage` 一样是常规工具，各审批模式都不询问，定时任务也能用。音频保存到当前 Workspace，文件名是保存时的本机时间（如 `audio-20261224-115230.mp3`），同名时加 `-2`、`-3`，不替换已有文件；它自动成为所属 Run 的成果，在回复里直接播放。停止、计费、事后取回和结果未知时不重复提交的规则与 `GenerateVideo` 相同；真实 Metask 服务验收以[验证规范](validation.md#generateaudio-验证)为准；
- 用户管理的对象是自行添加的模型；服务地址、protocol 与 API Key 是模型的配置，不提供独立 Provider 的创建、命名、选择或复用入口。每次添加都独立保存模型配置与凭据，不按厂商或 endpoint 合并。同一厂商、同一地址可以承载多份独立模型配置，编辑或删除其中一份不影响其他份。模型仍以稳定 `source_id + model_id` 标识，携带 nullable capability/token metadata、明确 provenance、当前 source generation 的 readiness proof 和 `untested | testing | connected | failed` 最新测试状态。unknown 不得伪装为 unsupported/verified，display name 永远不是 identity。protocol 精确取 `openai_responses | openai_chat_completions | anthropic_messages | gemini_native`。内置厂商预设只提供官方地址、固定 protocol、官方模型 ID 建议、API Key 获取地址和文档；不代表实时目录、账号授权或 readiness。图标按可信来源与内置厂商身份呈现，不根据模型名或地址猜测。内置厂商表单不展示或编辑地址与 protocol，需要其他地址或协议时使用自定义服务。已保存地址不因界面变化静默改写；readiness 与 latest test status 分开，同一 source generation 已验证模型的失败重测不能撤销其 readiness 或已有 execution；
- 用户管理 Provider 的 API credential 由用户在本地桌面模型添加或编辑表单中直接填写（模型设置或任务输入区的快捷添加）；Renderer 只能在 create/replace 操作的临时 password state 中持有完整值，并通过专用 typed Bridge command 一次性提交。Bridge 严格校验后立即转交 Models，Models 写入系统安全存储；metadata 以独立、无 secret 的 registry 原子持久化。提交成功、取消、离页或 revision 变化后不得把秘密保留为可恢复 UI 状态；失败后清除临时 API Key，非 secret 字段可留在当前表单供用户修正重试。任何路径都不能提交 Authorization header 或把 arbitrary URL/credential 直接注入 Run。已保存的 Key 从保存起就按秘密遮挡，不等任务第一次使用；短于 16 个字符的 Key（如 `ollama`、`EMPTY`）视为占位值，不遮挡、也不据此拒绝打开文件或保存设置，请求照常发送；
- 模型测试通过 Agent-owned Completion 发起一次有界的非流式请求，复用当前设置选择冻结的 ExecutionConfig，并由 MetaWork 的 Anthropic/OpenAI/Gemini 无 Tool codec 解析最终 JSON 响应；它不调用 AgentCore Completion，也不创建产品 Task、Run history 或持久 Conversation。第一版由用户明确提交 bounded model id，Host 保存其模型 metadata；自动模型发现不在当前范围；
- 当前模型必须显示在 New task Composer 附近；Composer 模型选择器和菜单项显示模型图标与名称；设置页管理自定义模型，任务信息中的来源与实际执行事实按 Task 合同呈现。任务信息显示任务已选 Provider，并按本轮或最近一轮 Run 记录展示实际模型与协议，不能将当前选择推断为历史执行来源。起始偏好只影响后续新 Task；已有 Task 显示当前 binding epoch 的 protocol、opaque execution generation 和模型，历史按 epoch 保留原事实。下一轮的目标解析、执行绑定与恢复遵守 [Product 合同](product-architecture.md#22-workspace-与-task-admission)，不能将意图保存显示为当前 Run 已切换；
- 新建及已有 Task 的 Composer 均列出所有可执行来源的 ready 模型，Metask 在上，自定义模型在独立分组。模型菜单可操作性取决于合法候选及选模事务状态，不取决于当前选择是否有效；发送资格由 Host 对明确目标及其余执行条件独立校验。没有候选时提供对应授权或目录重试入口；自定义模型读不出来时说明原因。
- 进入设置只读取 Host 已提交的 `account` 与 `models` projection，不触发隐藏 mutation；账户用量刷新和 Metask 官方目录的恢复分别归各自 owner，官方目录及重试不进入模型设置页。Models 页以自定义模型列表和“添加模型”为入口，不展示未配置厂商目录。添加弹窗的厂商选择器只列内置厂商预设与自定义服务：预设提供 Base URL、固定 protocol 与官方模型列表，用户填写 API Key 并选择模型；自定义服务填写完整请求 endpoint、API Key 与 bounded model ID，按标准 endpoint 路径自动识别 protocol；无效地址给出字段错误并阻止提交；有效服务根地址须明确确认为 Gemini Native，由应用生成模型路径；添加表单始终填写当前模型的 API Key，不列出或复用已有 Provider、地址或凭据。新来源与首个模型通过同一 create command 在同一最终 metadata candidate 中保存，全部输入在 credential effect 前校验；设置页保存后保持未测试，不自动设为默认。任务输入区的“测试并保存”由用户一次明确发起创建及随后测试，沿用相同能力门控、凭据和测试规则。仅在已提交的模型视图可唯一确认新增来源时发起测试，测试失败保留已保存模型供复测和管理，未确认结果时不自动重放。列表提供逐模型测试、编辑和带确认的删除。内置厂商编辑只提供模型与 API Key，新添加模型的 API Key 独立保存；既有多模型配置编辑仍明确其共同影响；自定义服务允许编辑完整地址并按相同规则识别接口。编辑使用一个保存入口，依次提交有变化的地址、非空 API Key 与模型 ID，每步读取最新 canonical 状态后继续；明确失败披露已保存字段，结果未知停止并要求用户重新核对，不自动重放；地址、protocol 或 credential authority 变化沿用 Models generation/readiness 失效语义。列表只显示模型名称与测试状态，不显示 Provider 名称；删除最后一个模型时同时移除其连接配置，并通过持久凭据清理队列删除 API Key，不留下可供复用的空 Provider；
- Metask 来源 authority 只表达 principal、当前授权、source generation 与目录，不承担 Provider-local 模型选择。目录同步不创建或改写起始偏好，不选目录第一项；合法空目录保持登录并仅关闭该来源的模型执行资格。Models 按 [Product 持久化合同](product-architecture.md#21-models-aggregate-与-account-handoff)保存唯一 nullable `defaultSelection` 与 `selectionRevision`，语义为新任务起始偏好，没有执行消费者。Host 仅在交互 Task 创建成功或用户主动选模 confirmed commit 后独立 best-effort 记忆，偏好保存失败不反转 Task 成功；自动 occurrence、浏览历史与目录刷新不更新偏好。应用在前台时，目录在上次更新结束约 5 分钟后再更新一次，下架和新增的模型一般在前台约 5 分钟内反映出来，更新失败则顺延到下一次，后台不更新；更新进行中或失败时继续用已有目录，界面不变；续期不重新加载目录。
- OAuth access token 同时授权 Metask 账号 API、模型目录与模型调用；Models 不持有 token：目录请求与执行解析各自在那一刻取当次凭据，用完清零；
- 除用户正在填写且尚未提交的 Custom Provider API Key 外，Renderer 只能看到脱敏账号、模型、稳定错误码和状态，不得接触 OAuth token、已保存的完整 API Key、Authorization header、临时 OAuth URL 或凭据存储 locator；
- Product Control 按明确模型目标建立 Task-owned ExecutionConfig；live Session、Run、job 或 worker 保留必要的有界 owned copy。起始偏好不持有配置，偏好变化不得篡改或停止既有运行；最后一个真实运行时引用释放后必须 secure-zero；
- durable Task 和 Run 不保存 account id、OAuth token、完整 custom credential、credential locator 或 Custom Provider identity。恢复记录只保存 Workspace binding、protocol、model、opaque execution generation 和其他无 secret binding facts；运行时配置不可恢复时必须显式进入 `runtime_detached`/恢复路径，不得伪造 Session、secret 或可继续执行能力；
- 显式重新登录、切换账号、退出登录或清除设备凭据只按 Account 自身 identity/credential transaction 收口，不得等待 Models、Product replacement、Schedule scrub、Task、Session、Run、executor job 或 worker reference。既有 Task/Session 已拥有的 ExecutionConfig继续按原生命周期收口；成功退出只结束 Account-owned credential并发布 `signed_out`：refresh token 立即清零，access token 只供脱敏检查到它失效。Models 随之清空目录并进入 `needs_authentication`，保留无 secret 起始偏好；只拒绝依赖该授权的新解析和执行，不全局关闭 custom 来源或已有 owned binding；任何失败都不回滚 logout；退出停掉用 Metask 模型的 Task 正在跑的 Run 与整理，记为“为退出登录而停止”；后面排队的消息在推进时以“需要登录”失败，内容保留，重新登录后可以重发；退出确认框正文为“退出后，重新登录前不能使用 Metask 模型。自定义模型、本地任务和历史记录、工作区文件都会保留。”，此刻有会被停的任务时再说明会停几个；清理上次退出留下的残留不算退出，不停任何运行；
- refresh token成功轮换后必须先原子提交新 token，后续 Models catalog失败不得回滚到已作废的旧 token；Account 只在 authenticated、generation有效且 access token 未到 hard expiry 时签发授权 lease，refresh skew 内的正常在飞目录操作保持有效；续期节拍无法启动必须发布可重试的 Account错误，读不到墙钟时不发起续期也不签发，hard expiry 后 fail closed。明确鉴权无效使 Metask provider无法产生新的解析，但已被 live Run拥有的配置按其生命周期正常收口。同一连续登录内 token 刷新后，已有 Metask 会话下一轮须使用有效的新凭据，保留模型和对话上下文，不要求用户新建会话或切换模型；准备失败时明确阻止发送，不重放工具。过期、退出或重新登录后，旧会话不能自动沿用失效凭据或借用另一次登录的授权；
- New Task尚未形成自身 aggregate，其 admission由 Product Control按明确提交的模型目标、来源与目录 generation、当前授权、Workspace authority和生命周期决定。起始偏好不授予执行资格，也不参与全局准入；Account只提供授权 lease，不能直接允许或阻塞 Product Task；
- production Account接入、内部状态、OAuth/identity transaction和提交必须符合 [Account 架构](account-architecture.md)。Metask OAuth-authorized model catalog、固定 protocol/endpoint、模型 metadata与选择属于 Models provider。Account C1先提交 token rotation，再以严格 Userinfo 交付 authenticated identity；Models 跟随登录确认，自行加载目录。Models 来源与目录提交不等待 Product/Schedule；Product按显式目标完成解析、credential scrub 与 Task-owned 安装前不得接纳相应执行，但不能隐藏 durable history。既有 live Task的后续 Run只服从自身 binding、ExecutionConfig、Session与 active-operation gate。

### 5.3 Task

- 加号选取与拖拽是同一文件添加能力的不同输入方式，共用整批接纳、类型识别、顺序、配额、取消与草稿结果；具体来源的路径身份或 DOM 字节读取失败仍如实区分。用户只看到正在添加和正在取消，不根据来源开放不同文件能力。
- Host 为每个 Task 发布模型选择可用状态，精确区分可用、目录加载、目录不可用、执行替换中、运行时分离、不支持的来源和 authority 已变化；Renderer 只按该状态显示可编辑菜单、暂时禁用菜单或带原因的只读模型，不跨根 projection 猜测权限。
- Renderer 按 Workspace intent 隔离并恢复 New task 草稿。通用新建任务入口预选当前打开的 Task 所属的可用项目。可用项目是仍显示在项目列表、已授权且未脱敏的 Manual Workspace。没有这样的项目时选择默认的 Automatic intent，首次发送时才由 Host 创建 Automatic Workspace。发送前用户可以改选工作目录，首次发送使用届时选定的 Workspace intent。只有 Product Control 发布 ready execution admission 后才能发送；
- New task 首次发送复用一个真实 Task 创建请求；创建期间可以继续编辑和发送，有界保留明确点击的提交。取得 Task identity 后按点击顺序交付，不等待上条发送回执。创建失败或未知逐条展示，不自动创建或补发；Task 已创建则保留对象，执行失败不伪造未接收或 Running；
- 用户可以在 Workspace 中创建、切换、继续、归档和删除 Task；不存在独立的 Task `closed` 产品终态；
- 多个 Task 可以同时存在；
- 后台 Task 的运行状态不能因 UI 切换而丢失；
- 每条事件、审批和工具结果必须路由到正确 Task/Run；
- 每个 Task 在创建时记录无 secret 的 generation、protocol 与模型历史事实；不得固化 Account identity 或 API Key 元数据。全局默认变化不改写 Task 历史或 live Agent Session；
- 没有用户标题的 Task 在首个 Run admission 时立即使用旧的本地有界摘要作为临时标题，避免模型返回前退化为 identity 占位；同时在后台用这一轮的模型（该 Task 已固定的同一 ExecutionConfig）通过独立 Completion 生成一个不超过 32 个 Unicode 字符的标题并替换临时值，不等这一轮结束，也不推迟它开始；该模型声明可以关闭思考时，请求关闭思考。标题只由首个 Run 请求一次，输入仍是第一条消息。该请求不创建 Session、Run history 或 Conversation，也不改变 Run outcome；失败、超时、拒绝或非法结果保留临时标题；标题描述的是用户的请求，这一轮被停止、失败或 Session 关闭都不影响它，只有 Task 被删除、用户改名或应用退出时请求取消，迟到的结果丢弃。用户在生成完成前后设置的标题都具有优先权，后台结果不得覆盖；
- 每个 Task 至多一个 active operation：当前可以是 non-terminal Run、manual compact 或 Conversation restore，包括 executor 中的 `queued` 状态；Run、compact 与 restore 互斥，当前 operation 结束前 Task 拒绝新的 Run、compact、restore 和其他 Session mutation。Task 独占有界待处理消息，支持文本、Skill 与完成 staging 的附件，不占 active-operation 槽，不在接收时创建 Run。有效发送不因内部启动、停止或收尾被阻塞；Task 决定就绪插话、等待或下一 Run。Stop 只取消当时已有消息与当前 operation，之后的新输入保留。原始输入不持久化。已确认未执行的失败消息保留稳定原因；本次应用运行仍有保留输入时，用户可显式重发或放弃。重启时仍在等待的提交显示中断；
- 用户可以编辑对话中较早的一条自己的消息，并从那条消息重跑：对话回退到那条消息之前的上下文，编辑后的文本作为新 Run 接替它的位置。回退只改变对话；已经生成的文件和已经发生的改动全部保留，确认步骤必须原话说明这一点。被取代的 Run 仍留在产品记录与存储里、恢复时跳过，但不再出现在任何投影里（快照的 Run 列表、history page 与 run manifest 都不含它），所以界面上编辑后的文本直接取代原消息、其后被替换的轮次整条不再出现：不变灰、不加已被取代的提示、不做版本切换，Task 仍是一条线性 Run 列表。任务行显示的最近结局、未读完成提醒与运行结束通知同样只看仍在对话里的轮次，不拿被替换轮次的结局当最新消息。位置由提交该 Run 输入时读到的 Conversation 计数加一记录在该 Run 上，之后不再重算——ABI 计数包含回复、工具结果与运行时文本，产品历史没有这些记录，任何由 Run 列表推算的位置都是错的。压缩只抬高边界、不改变计数，所以已记录的位置不漂移；位置落在压缩边界及其以下时该消息无法再被命名，编辑入口不出现。只有 Task 空闲且没有正在变更的审批模式时才能编辑以前的消息。运行、等待审批、停止、压缩或恢复期间，用户可以等操作完成后再编辑。Host 在接收编辑请求时重新确认空闲，忙碌时拒绝请求。编辑被接纳时，排队等待、尚未执行的消息逐条停止，留在对话里回退后仍保留的最后一轮之后、重跑之前，各保留一次重发，也可以删除；不并入输入框草稿。已被 Core 采纳进被替换那一轮的插话随该轮一起消失。一次回退只与执行它的那个 Run 一同生效：covered checkpoint 覆盖该 Run 之前重启，对话从回退前的 checkpoint 恢复，取代标记同时失效。编辑界面只编辑产品自己记录的安全输入文本；Core 存的用户消息带 Host context block，位置上的那条消息不等于 MetaWork 发出的内容，不得回显或解析 Core 那一侧的原文。带附件的消息、Skill 调用和已清洗过的文本没有编辑入口；
- 长对话提供对话导航：对话区左缘按轮次列出整条 Task 的位置，每个已投影的 Run 一行，尚未加载的轮次也在其中；悬停或键盘高亮显示该轮用户消息的摘录与提交时间，选择后跳到那条消息，未加载的轮次先按既有分页连续加载再跳转。摘录与时间来自 Host 的 Run manifest，被 Host 隐藏的输入不显示摘录。导航只读，不改变对话、历史或执行状态；呈现规则见 [UI 设计规范](ui-design.md#76-滚动与密度)。
- Renderer 产品合同为 `metawork.renderer-bridge` 固定 revision 1，严格协商后开放产品路径；Models 投影来源目录、起始偏好、generation/revision 与持久化健康，`newTaskAdmission` 只投影通用创建资格，不含 active execution。`tasks.create` 必须提交 Workspace intent、非空显式 `modelSelection` 及各 owner 的 expected generation/epoch。快速开发阶段原地 hard cut，不接受、转换或双写被替代 payload。
- 预期的 Task/Workspace admission 拒绝必须作为严格 typed result 返回并由 Renderer 映射为产品文案；非法 payload、伪造 ownership 与不可信 origin 仍 fail closed 为 Bridge error，不得把内部 error name 显示给用户；
- 当前固定 revision 1 合同原子提供独立 Workspace projection 与 Task execution binding。一次性目录能力必须由选择命令在 Host 内创建并消费；用户在 Host 原生目录选择器中确认目录即完成 Manual Workspace 授权，不再追加重复的 trust 确认。Renderer 不接收路径授权 token，不从 Task 反推 Workspace，也不能通过可选字段继续发送被取代的临时 payload；
- 未发送的草稿由 Host 按 Task、New task 槽位和收件箱交接分别保存，重启后仍在；附件不随草稿保存，恢复后提示重新选择。保存规则见 [Product 草稿合同](product-architecture.md#47-composer-草稿)。
- 普通文本及多模态输入的用户文字按 Product Control `Limits.max_user_message_bytes` 执行 UTF-8 字节发送上限。输入框不得静默截断；超限时保留完整可编辑草稿、明确提示并禁用发送。草稿保存预算独立于发送预算，支持超限草稿在有界容量内恢复；Skill 输入继续遵守独立的参数与总字节合同。
- Composer 可以通过系统多选文件选择器或操作系统文件拖放添加普通非空文件，也可以在普通文本输入框内主动粘贴剪贴板交付的图片 File；三种入口必须形成相同的 connection/window-bound 一次性 staged authority，并共同服从每条用户消息最多 8 个附件、单文件和共享总暂存容量上限。多次添加按当前草稿累计，超量整批拒绝新批次并保留原草稿；下一条消息重新计算数量名额。其他草稿和待执行原件仍共享有限资源，数量名额独立不承诺资源隔离。拖放依据 Host 公布的接收模式，使用 Native SDK 路径事件或 DOM File 的有界字节输入，经专用 typed Bridge command 提交；Renderer 不得持久化路径、文件句柄、raw bytes、Base64 或 digest；
- 经内容签名识别且可解码的 PNG、JPEG 与 WebP 图片，以及其他非空普通文件可以进入 Run。所有已支持类型共用 Product Control `Limits.max_attachment_file_bytes` 单文件上限；数量和暂存总配额分别由 `max_attachments_per_draft`、`max_staged_attachment_bytes` 定义，默认总配额由数量与单文件上限相乘得到，不额外降低单条消息的附件总量。有至少一个附件即可发送，消息文字可为空。文件扩展名不参与可信分类，仅保留有界安全后缀供工具使用；MetaWork 不在接收阶段解析或执行文件内容。非图片原件作为 Task 本地文件供 Agent 按格式选择可用 Skill 和工具处理，文本可使用既有 Read/Grep 按需读取；图片原件完整保留。静态图片在容器检查通过、容器结束于文件末尾、Exif 方向为正常且符合模型字节和像素预算时，按原格式和原始字节发送。其余可解码图片按转正后的像素转为符合预算的静态图片：先在目标尺寸编码 PNG，超出字节预算时，不透明的图片改用 JPEG，有透明像素的图片继续用 PNG 等比缩小；缩略图始终是 PNG。空文件、不可解码的已识别图片和超限文件在整批 staging 时拒绝；其他文件不要求 UTF-8 或无 NUL。URL、调用方 file ID、正文内图文交错、Scheduled Task 附件、非图片文件粘贴、接收阶段的文档解析/预览/OCR 和历史下载/重新发送不属于该能力；
- 冻结的主模型明确声明不支持图片时，每张图以原件引用和看图提示进入本轮，包括纯图片首轮。主模型需要时用 `ViewImage` 向本服务的视觉模型提问，后续轮次可以沿用上下文。主模型支持图片或没有声明时仍提交图片部分。
- Office 是 MetaWork 的正式文档处理能力，产品目标是可用、好用。Windows 与 macOS 可直接分页读取 DOCX、XLSX、PPTX（含启用宏的 .docm、.xlsm、.pptm，宏不运行）和 CSV、TSV 的文字与表格，CSV、TSV 自动识别 UTF-8、UTF-16 与 GB18030 编码，隐藏的内容照常读出并标明隐藏，读取无需下载组件或加载 Skill；常规文档先看概览，再按工作表、范围或关键字只读需要的部分，计算、统计等整表分析由内置 `office` Skill 用 Office Python 组件的解释器运行脚本完成。内置 `office` Skill 指导新建、针对性修改与交付检查；在明确支持范围内，产出内容必须正确，指定格式必须符合用户要求，核验结论必须与实际检查结果一致。环境准备、文档处理、检查、交付与继续修改应形成连贯流程，正常使用不要求用户掌握内部资源路径或自行编写处理脚本；失败须说明具体原因及可采取的后续操作。Skill 可发现不表示环境就绪；缺依赖不阻止普通 Task 或附件接收。复杂版式完整保真、旧二进制格式、宏执行与加密文档不在当前支持范围内。不提供公式重算、接受修订、渲染成图片、缩略图或 PDF 导出；在右栏查看 Word、Excel 与 PowerPoint 文件是[只读预览](ui-design.md#office-文档)，不经过 Agent，也不改变上述能力；可以设置 XLSX 打开时重算，但不得声称已计算或保证查看器重算。原件保持不变，编辑采用工作副本，未执行的检查不得报告为通过，未完成结果不得交付为成功；
- 内置 `office` Skill 是随安装包发布的一份说明（`skills/office/SKILL.md`），不带脚本、格式参考或私有环境；文件缺失时应用照常启动，读取不受影响。创作和整表计算用[按需安装的 Office Python 组件](#按需安装的-office-python-组件)的解释器运行脚本，编辑工作副本，以库重开和原生读取回读核对，交付时说明仍需视觉确认或公式重算的项目。旧版本发布在数据目录 `builtin-office` 下的三个 Office Skill 副本，以及模型经 Shell 准备的用户级 `OfficeDependencies` 私有环境，都不再使用；前者启动时在后台删除，后者在数据目录外面，不自动删除。边界见 [Product Skill 合同](product-architecture.md#内置-office-skill)；
- 普通 ZIP 由 Agent 根据用户任务经既有 Bash 调用 MetaWork 提供的归档 helper，先查看目录，再按需解压，不作为独立 Skill 或专用 Tool。ZIP 只需要 Python 标准库，不要求 Office 依赖；解释器未预先配置不阻止附件接收或提供 helper 入口，依赖检查、调用与失败解释由 Agent 通过现有工具完成，不新增环境状态或专门弹窗。缺失依赖或拒绝的归档依据实际工具结果如实反馈，不在文件处理中全局安装依赖或提升权限。原件保持不变，编辑采用工作副本；未完成的解压输出不得被报告为成功或复用。执行方法与 helper 的局部检查、失败清理和权限边界见 [Product 附件合同](product-architecture.md#26-文件-attachment-staging)。
- 用户可见 Run 的附件输入历史只保存经过 credential redaction 的附件原名称、类型、原图片格式、原大小和顺序，以及用于重新引用该附件的私有原件标识、是否来自引用和图片发送时派生的有界缩略图产物，用于在历史里预览已发送图片；不自动保存正文、原件路径或送给模型的那份输入预览，逻辑标识与缩略图产物随 Task 删除一并清理。Agent 按需读取产生的 Tool 记录继续遵守既有有界投影与脱敏合同。Product 拥有 Task 本地原件存储，未发送的候选随取消、移除、断连和关闭清理；普通 Composer 的附件随消息被 Task 接收后移交，等待期间继续占用共享资源；未执行消息取消后清理其原件。进入 Run 的原件保留至 Task 删除，以便应用重启和 Conversation 恢复后继续读取。接收前拒绝不消费附件 grant；接收后不因执行失败恢复已消费的附件。AgentCore Conversation 与 opaque checkpoint 继续独占模型侧输入历史，不得由 Product 解析 checkpoint 来推断附件内容或清理原件。可从同一 Task 的文件选择器再次引用原上传；缺少可靠原件标识的旧附件提示重新添加。同名上传按消息和附件序号分别寻址。历史 chip 不据此开放下载或重新发送；
- 会话预算失败分别说明本轮输入、对话余量、单项内容和保存上限。可确认本轮超限时给出草稿入口。累计超限和无法区分的准入拒绝保留本次原始输入，允许用户压缩后显式重发。轮数触顶单独说明。保存失败保留上次成功保存的位置和本次 Run 结果。
- Task 模块独立分配稳定的产品 Task identity；内部 Agent/Gate 原始事件使用单独的 Session route identity 做路由，两者不得复用或假定数值相等。Session route identity 不进入产品 snapshot，Renderer 始终只看到唯一的产品 `taskId`。
- credential 不得因 owner 释放而重新出现在任何 Renderer projection。Host 在安装新 credential 以及 secure-zero 旧默认或 Task-owned credential 之前，必须永久清洗既有 Workspace、Task、Run、tool 和 UI history 投影；同时存在前缀重叠 credential 时按最长匹配脱敏。

### 5.4 Agent 交互

- 每次普通文本或多模态 Run 开始执行时，由 AgentCore 官方日期上下文为模型提供本轮开始时的系统本地日历日期与时区信息，用于解释“今天”“近期”等时间参照，不提供具体钟点。排队、跨日、系统时区变化和 Conversation 恢复后的新 Run 按 Core 官方语义重新采样；同一本地日期且时区信息不变时，上下文正文不随时分秒变化。本地时区不可用时 Core 使用 UTC 日期并说明时区未知。用户明确指定的时区或参考日期仍有效，历史日期只描述旧 Run；该日期不能替代最新事实查询，知识截止日期不得作为当前日期参照。MetaWork 不改变用户输入、产品历史与复制内容，也不建立自有时钟或日期 fallback；当前 Core 的异常时钟行为与验证限制以[验证规范](validation.md)登记为准。

- 用户可以写两份自己的指令，让 Agent 在 Task 里遵守：全局指令是 `~/.metawork/AGENTS.md`，对所有 Task 生效，文件不存在就表示没有全局指令；项目指令是 Task 实际工作目录根部的 `AGENTS.md`，只在用户明确授权的手动工作目录里读取，自动工作目录只用全局指令。项目指令跟着实际工作目录走，与 Task 的项目归属无关，不往上层目录找，也不读子目录里的 `AGENTS.md`；定时任务同样适用。MetaWork 不读取 `CLAUDE.md`。两份指令冲突时项目指令优先，指令不改变安全、权限和审批规则。每份最多 32 KiB（UTF-8 字节），超出部分在字符边界截断，模型看到的段尾注明已截断。每轮开始前检查两个文件，有变化就在这一轮开始前换上新内容，已经开始的一轮不变；恢复的会话在下一轮用当前文件。文件确定读不了（权限不足、不是 UTF-8 文本、不是普通文件、项目文件链接到工作目录之外）或被模型内核拒绝时，只跳过那一份，不阻止这一轮运行，并说明这一轮没带上的内容；项目文件暂时读不到（含超时或已确认的磁盘、网络断开）时，用户发起的消息先停下询问再试、照常发送或取消；读取规则与已知代价见 [Product 架构](product-architecture.md#29-用户指令)。全局指令可以在设置中直接编辑：显示文件路径，第一次保存时才创建 `~/.metawork/` 和文件，超出上限不能保存，文件在外部被改过时先提示而不直接覆盖，含 MetaWork 保存的凭据时不显示正文，界面见 [UI 设计规范](ui-design.md#142-设置结构)。任务信息显示当前轮或最近一轮实际用上了哪些指令：全局指令的状态、项目 `AGENTS.md` 的路径和状态，以及截断和读取失败，见 [UI 设计规范](ui-design.md#11-按需详情与信息归属)；
- 用户发起的一轮开始时，读工作文件夹与技能共享 10 秒上限；超过 1 秒显示等待，期间可停止。技能未读到时照常发送，但这一轮不带任何技能并写明；工作目录里的文件引用确定已不存在时，消息退回输入框，暂时无法核实的引用与项目指令合并为同一次询问。选择照常发送后，引用路径照带，读不到的项目指令这一轮不带；同一任务这次打开期间不再为同一读不到事实反复询问，直到再次读成功。取消和停止保留消息，后续排队消息继续等待；无人在场的一轮若必须询问则不运行，并写明原因。
- 记忆是 MetaWork 在这台电脑上保存的跨任务笔记：用户的偏好、纠正和项目里的事实。全局一份，每个项目一份，项目记忆按 Task 的项目归属分，不按工作目录。记忆属于 MetaWork 的数据目录，不跟 Metask 账号走，切换账号后仍是同一份。总开关默认开，设置读不出时按默认。设置里只有总开关；查看、修改和删除记忆都在任务里告诉 MetaWork，由模型用 `ManageMemory` 去做。读不出的文件和含凭据的文件不会用到，也不显示。模型不能用通用文件工具读写记忆目录。存储规则见 [Product 架构](product-architecture.md#48-记忆存储)。记忆开着时，用户发起的每一轮把全局和这个 Task 所属项目的记忆索引（每条一行：id、类别、概要）放进系统提示，正文由模型用 `ManageMemory` 按需读取；模型也用它新建、修改和删除记忆，每次写入在对话里出一张卡片，显示写入后的内容。项目归属在两轮之间生效，一轮之内的项目范围是这一轮开始时的项目。关闭记忆后，下一轮起不再带记忆，也没有 `ManageMemory`；定时任务自己触发的轮次同样不用记忆。记忆的改动从下一轮起影响所有用到它的任务，已有对话不改写；恢复 checkpoint 不会带回已删除的记忆。任务信息显示这一轮带入了多少条记忆。设置导航在「全局指令」后列出「记忆」；

- 用户可以选中对话里的回复正文或自己以前的消息，把这段文字引用到正在写的消息里，一条最多 8 段。引用和用户写的话分开保存、分开显示，只在发给模型时合成一段文字；它不算用户写的内容，不构成对操作或网址的授权。只有引用、没有文字的消息不能发送。工具执行过程不能引用。界面规则见 [UI 设计规范](ui-design.md#84-引用对话内容)；
- 用户可以提交普通文本，或由图片与其他文件附件组成的多模态输入并启动真实 Agent Run；大文本文件经本地引用按需读取，不等于文档解析能力。模型目录中的 `imageInput` 只提供图片发送前提示，不能替代 Product admission 或 AgentCore typed capability 判断，也不能授权 Renderer 丢弃媒体、切换模型或降级成文本。目录仍可保留上游 `pdfInput` 元数据，但 MetaWork 不据此发送 Provider 原生 PDF part；PDF 文件仍按通用文件引用处理；
- AgentCore → Host → Bridge 持续投影 Agent 可见输出，并把 commentary、final/partial response 与 provisional 区分为稳定过程说明、安全正文和可回滚临时文本；Renderer 必须在正式 terminal fact 前随真实 Snapshot revision 持续更新 Run 的工作过程，不能把已到达的过程事实藏到终态后一次性展示；
- Host 保存可撤回、有容量上限且经过凭据替换的思考块。对话中的思考反馈限于运行中的阶段状态，详见 [UI 设计规范](ui-design.md#72-agent-对话渲染机制)。
- macOS AgentCore 的 visible-output segment 由 `output_segment_begin/end` 权威定性：`commentary` 是可见过程说明，`continued` 与同 group 后续段合并，`final` 是完成答案，`partial` 是可见但未完成输出，`discarded` 必须回滚。Product Task 只把已闭合的可见组提交到 durable visible-output history，并以有界累计边界精确保留每个非空 commentary group，同时持久化 final/partial 分类及安全正文起点；Bridge revision 1 将其派生为有序 commentary array 与 response，而不是把全部过程压平成一个 Markdown body，同时只把 open/continued 中 credential-safe committed bytes 作为可回滚 provisional。open、continued 和 discarded 不形成 durable record，Renderer 也不得从 Tool、`stream_done` 或 StopReason 猜测这些语义；
- 主阅读流按 Host 事实交错显示说明、工具、插话、交互卡片与媒体。工具组以摘要行呈现，运行中点开后有界读取工具明细。
- UI 运行中按发生顺序展示 commentary 和工作过程，两段说明之间的连续工具调用只占一行：进行时写当前动作，之后写做了什么。没有工具在运行时写 Current activity，只在流式输出正文时省略；不展示 Run token usage 表；Composer 仅在当前 Conversation 存在 Host pressure 观测时显示上下文提醒；
- Agent 对话按 Run exchange 组织为用户输入及其元信息、按发生顺序穿插的 Assistant output、工具组与用户插话、待处理请求、文件更改、必要 terminal notice 和末行回复元信息，不存在的部分不占位。每个 closed commentary group 与尾部 provisional/final/partial 都使用按稳定 output ordinal 排列的安全 Markdown part，相邻且未被用户消息分隔的 part 连续呈现，组间只以克制留白分隔，不做卡片、事件时间戳或 Tool 标签；provisional 从首批安全字节起即可呈现 Markdown，但在被 AgentCore 定性前必须禁止链接、文件预览、图片加载和复制等交互，discard 后立即消失。分类变化不得把同一 output part 搬到另一阅读块或替换其 DOM 根。有工具记录的已完成 Run 将正文前的过程折叠，正文后的组保持原位。插话、媒体和待处理请求保持可见。停止、中断或失败时，保留过程、失败原因和未完成的调用。根用户输入元信息只允许复制动作与 Product 持久化的 Run 提交时间，回复末行只允许回复动作与 Product 持久化的 Run 完成时间；两者不得据此伪造 typed facts 之间不存在的严格时间线。具体 owner、槽位和迁移机制由 [UI 设计规范](ui-design.md#72-agent-对话渲染机制)定义；
- 已闭合 commentary、final/partial response 与安全 Markdown 文件预览中的 HTTP(S) 链接，以及对话中的 `mailto` 链接，只在用户显式点击后经 Host 交给系统默认 handler；WebView 不直接导航，Renderer 不用 `window.open` 或普通 anchor fallback。非法目标、Host/Bridge 不可用或系统打开失败必须在对应链接旁显示明确失败，不能静默无响应、自动重试或扩大协议范围；provisional 链接继续保持惰性文字；
- 用户可以一键复制 Product 已接纳的 Run 输入中的文字。普通文本保持 Host 投影的原文，Skill 输入复制为 `/调用名 参数…`。多模态输入只复制已投影正文，有所选 Skill 时复制为 `/调用名 正文`，正文为空时只复制 `/调用名`。附件显示名不进入剪贴板。复制直接使用 typed input，不读取附件内容、内部 locator 或本地路径，也不从 DOM 提取文字。没有可复制文字时不提供复制动作。旧历史即使缺少提交时间也可以复制已有文字。
- 用户可以一键复制任一已 terminal 且非空的 final/partial response。纯文本剪贴板内容必须是 Host 已投影的原始 Markdown，不能 trim、拼接或从 DOM 反向提取；富文本内容必须由同一 Markdown 经当前安全 GFM 渲染策略生成，不包含 commentary、provisional、思考过程、Tool、状态、耗时、按钮、隐藏文本、内部文件导航或远程图片。支持标准多格式剪贴板时一次写入 `text/html` 与 `text/plain`；明确不支持时只降级为完整 Markdown，权限、容量、转换或写入失败不得截断或显示成功。回复内代码块可独立复制其显示代码正文，不包含 Markdown 围栏、语言名、行号或界面文案；
- Product 在接纳 Run 输入与正式 terminal 收口时分别至多一次记录 wall-clock 提交时间和完成时间，并随 Run 历史持久化；时钟不可用或旧记录缺失时对应事实保持未知，不迁移、不由 Renderer 补写。用户输入有可复制文字时，在弱化的本地相对提交时间右侧提供复制动作；具有可复制回复的末行仍在复制动作右侧显示相对完成时间。两种时间都提供机器可读绝对值；相对文案自然推进不得发布 Product revision、改写历史或触发主阅读流滚动；
- terminal notice 必须使用 Product 已知的最具体稳定原因并给出匹配的恢复动作；模型服务错误、不可恢复的工具错误、AgentCore 环境故障熔断与图片输入不支持不得统一展示为泛化故障；环境故障熔断按 AgentCore 报告的工具与错误码说明是哪个连接器不可用、工作目录不在还是命令无法启动，Scheduled Task 历史同样显示这个原因（从该次运行的 Task 读取，Task 已删除时只显示结果）。`provider_failure` 有结构化模型错误时按 category 本地化，Product 识别出第一方原因时改用该原因的明确说明，说明无可用回复或只有部分回复；在对话中直接显示原因和适用的恢复建议，原因下方展示经 Host 脱敏、限长的服务端错误原文。补充观察不覆盖原有终态；历史错误保存后重启仍可查看，操作资格按当前状态判定。设置入口只在能确定问题出在某个设置页、且只有去那里才能修好时提供：Metask 的登录/付款问题提供账号设置入口，自定义模型的凭据问题提供模型设置入口，其余模型错误（包括自定义模型的付款问题）只说明原因，不提供设置入口；Product 识别出 Metask 余额/额度不足时，当前 authenticated 则提供充值，否则退回 Account 设置入口；识别出 VIP 等级不够时同样提供会员页或 Account 设置入口，识别出账户并发已满时只说明原因；这些入口都不改 Account、余额或 Models authority。没有通用的「填回输入框」：恢复动作只由 Product 按当前事实判断（#701），卡片和「…」菜单里只出现当时成立的动作——仍在对话里的一轮，若结束于超时、连接中断、断流，或模型服务报告可以再试的限流、过载和服务端错误，可以「重试」（把那次请求原样再发一次，用当前选择的模型，不产生用户消息，已完成的工具不重跑，已采纳的插话保留）；余额不足、账号停用、VIP 等级不够等只有用户能解决的原因不提供重试；其余仍在对话里的一轮可以「继续」（发出一条普通的「继续」消息）；对话已经丢失的一轮（执行进程丢失、崩溃、会话中毒、checkpoint 未覆盖）可以「继续」，模型同时收到 MetaWork 对这一轮的记录（原话、已采纳的插话、工具名与结果、文件变更路径），这一轮里有插话采纳结果未知、原话被清洗过或含有保留标签、记录超出上限时不提供「继续」并说明原因；还没进入执行的输入按既有规则重新发送；同一轮最多接纳一次恢复，「重试」和「继续」不能各接纳一次，按下的动作已经不成立时拒绝并刷新，不替用户换成另一个；Task 里还有排队或正在执行的工作、或此刻不接收普通消息时不提供恢复；一次继续或重试在模型收到之前就停止或被拒时，仍为原来那一轮提供恢复，不把单独的「继续」两个字当作新请求重发；重启后同样判断，判断不了的旧记录不提供继续。重试、继续与重新发送都不自动重放工具或附件；用户停止后同一批里还没开始的工具仍可能已执行，停止的卡片提示继续前先核对。执行进程丢失的卡片按这一轮自己记录的原因说明（系统内存不足只在有内存证据时出现），执行进程被暂停启动时提供「重新启动」，它只允许下一次请求再拉起进程，不自动继续任务。provider raw body、日志或未经 Host 清洗的文本不得成为展示旁路；
- 每个历史 Run 必须保留并投影解释该次执行所需的精确无 secret provenance：opaque execution generation、protocol 与 model。失败诊断只能引用被选择的同一 Run 事实，不能使用 Task 当前 binding、Models 当前默认值或 Account 状态补写历史；Task 最近结果由有界 Run 历史中的最后一个 terminal 记录派生，不维护可能漂移的 Task 级结果副本；
- 过程叙事密度只取决于 AgentCore 实际提交的 commentary 与其他 typed observation；产品不要求每个 Tool turn 都产生 commentary，也不从 Tool 名称、参数、结果、耗时或 Renderer 本地计时合成 Agent 发言、模型意图或伪进度。上游没有新的可见文本时，主阅读流只原位更新已有 canonical activity，不以重复状态行填充空白；
- Host 为每个 Run 投影 typed File Changes 的 `collecting | complete | incomplete` 观测状态和有界记录；完整记录只表示已消费的 typed observation 没有已知丢失。oversized、队列或 Product 容量不足、非法 locator、diff 截断/存储失败和中断必须单调收口为 incomplete，但不得改变 Run 原有 outcome；
- Run 有可审查记录时显示唯一文件数量和“审查更改”入口，零条记录时隐藏整个文件更改区块。入口和审查均不展示整轮观测完整性提示。“审查更改”在右侧 Task Panel 打开该轮的改动，用户可以换看别的轮次或全部轮次，包括正文未加载的历史轮次；轮次用当时那句话的开头和时间表示。每个文件只列一次，同一文件的多次改动合并成一份对比，移动过的文件沿路径接着算，底层记录身份、顺序和失败仍保持独立。合并只用已记录的 diff，不从 Workspace 或 Git 推算文件现在的内容；记录不完整、含隐藏内容或接不上的改动不合并。差异逐条读取，接近可见区域的先读。完整区分 create/modify/delete/move/partial、脱敏与缺失/损坏状态，增删行数在全部读完后才汇总。文件可以在右栏打开，并带通用文件菜单。不提供跨次打开的 diff cache、Accept/Reject、Git 净 diff、当前文件重读或 Output 推断；
- 用户可以在已有 finalized Run 且 Task 可继续时显式压缩当前 Conversation；manual compact 是 Task maintenance operation，不创建 Turn/Run，不产生用户消息，也不把 `/compact` 原文送入 Bridge 或模型；它调用模型，因此开始前必须确认 Task 持有当前登录的凭证，与 Run 和 Conversation 恢复适用同一条准入；
- manual compact 必须发布真实的 queued/compacting/stopping 与 terminal outcome；`compacted / no_change / degraded / aborted` 保持各自语义，before/after context token 只是估算，不在界面显示，compact provider usage 与 Run usage 分开记录；
- 手动压缩和 AgentCore 在一轮里自己做的压缩，都在对话里所属那一轮的末尾说明已压缩；手动压缩失败或中断也在那里说明，没有可压缩的内容时在输入框旁提示。这些说明在重启后仍在，旧历史没有记录的自动压缩不补；
- 用户可以取消当前 Run；
- 用户可以取消 active compact；Run 或 compact 的取消都必须等待 AgentCore 给出真实终止结果，不能只在 UI 中停止渲染。
- Application 重启后，点击左栏 Task 只负责导航和阅读历史，不得隐式恢复 Session、启动 Run 或重放任何输入；当用户发送下一条消息时，Renderer 可以先请求 Host 重建 attachment，必须等 canonical Snapshot 确认可继续后才能提交新 Run；
- 每个 Run/compact 历史必须发布它是否包含在恢复后的 Conversation 上下文中。被排除的记录仍完整可见；被排除的 Run 若模型已不记得、也没有后面的轮次接着做，必须在该轮说明，仍可继续时说明如何继续，但不得因此禁用已成功重建的 Composer；
- Conversation 恢复优先从最新已提交 checkpoint 重建 Agent Session attachment；仅当没有 checkpoint、没有 included/pending 历史时，才允许在原 Task 上 fresh attach 空 Conversation。恢复完成前禁止新 Run 和其他 Session mutation；已有 included 历史但 checkpoint 缺失、损坏或不精确时继续 fail closed。失败必须保留历史、给出稳定原因并仅在 Host 再次证明资格后允许用户重试。

### 5.5 审批与输入

- Authority、Interaction Policy 与 Sandbox 是三个独立维度：Authority 决定 Task 已取得的 Workspace、Shell、Skill、MCP 与系统能力；Interaction Policy 决定未覆盖操作是否询问；Sandbox 只描述执行时的物理约束。产品、UI 和验证不得把三者合并成一个“安全模式”；
- `PermissionProfile` 是 MetaWork-owned 的产品策略，当前只定义 `approval_required | full_access`。`approval_required` 表示常规 Workspace 编辑自动、其他当前策略未覆盖操作请求批准；`full_access` 表示 MetaWork 不再为常规工具操作请求批准，但 AgentCore 核心保护、操作系统权限、服务授权和进程身份仍可拒绝或要求处理。内部 AgentCore enum、ShellPolicy 和 rule schema 不得成为 Renderer 产品词汇；
- 正式 Session 按 Task-owned profile 使用 `approval_required → accept_edits + unrestricted` 或 `full_access → full_access + unrestricted`；前者会自动执行 Workspace 内 Write/Edit，并对 Workspace 外 Write 与明确有副作用的 Bash 发布同步 permission request。两档都不是 Sandbox、root 或运行不可信 Workspace 的安全保证；
- 用户选择的 `ApprovalMode` 为 `manual | auto_review | full_access`，分别呈现为人工审批、自动审批、完全访问。人工与自动审批都使用 `approval_required`，完全访问使用 `full_access`；自动审批不是第三个 AgentCore profile，也不是 Sandbox 或安全保证。首次安装且没有历史设置时默认为自动审批，已保存的默认模式及已有 Task 模式不因升级或重启被覆盖。唯一例外是加入历史迁移 0029 的那次升级：新 Task 的默认模式为人工审批或没有记录的，一次性改为自动审批，因为此前的全新安装都被错存成了人工审批，和用户自己的选择无法区分；完全访问和已有 Task 的模式不变，之后再选人工审批会一直保留。New task 发送前选择本次模式；交互式 Task 成功创建后，MetaWork 全局记住该模式并随历史持久化，供重启后的新 Task 使用；创建失败或放弃草稿不改变默认值。使用所选模式发送并创建 Task 构成本次授权，不追加确认 modal、独立委托开关或 Settings 权限入口；
- Task 保存当前 effective profile 和审批模式，每个 Run 保留创建时的 profile provenance，审批历史仍归属产生该请求的 Run。已有 interactive Task 可以在同一 Task、Session 和 Conversation 中显式切换三档模式，保留 Workspace、附件与历史；Manual 和 Automatic Workspace 都支持，noninteractive Scheduled occurrence 不开放切换。restore 始终使用 Task 已提交的当前 profile 恢复最近 checkpoint。Core 按策略 fingerprint 作废不兼容的 Session grants，沿用已有的规则失效提示。显式切换使用官方 mutation；
- Shell 是广泛执行 authority。`unrestricted` 只表示获准 Bash 不经过 AgentCore file sandbox，不等于 root，也不决定是否询问；产品不得以 Bash 前缀、命令字符串分类或 `exact_arguments` Session grant 宣称可靠 effect 边界；
- 人工切到自动时，当前未回答的请求可以进入评审。离开自动模式立即取消旧评审资格，迟到结果不得回答或写入审计。运行中跨完全访问切换保留当前 Run 和排队输入，主 Run 从下一次权限决定起使用新模式。已决定的工具执行完毕，子 agent 和 fork Skill 沿用启动模式。已发出的旧策略卡按原 generation 回答一次，只回答这一次，不提供「记住」。新策略发布时 Core 撤销它自己的 Session grants，保留工具级规则；Task 记住的选择由 MetaWork 保存，切换模式不清除它们。发布前切回原模式保留 generation。重复选择当前模式没有副作用；
- 运行中 Core 接受跨档切换且 Host 快照发布新模式和 revision 后，用户即可再次切换。Run 结束时核对实际模式，若 Core 退回旧模式则在空闲时重试一次。重试失败显示实际模式与失败原因。历史提交结果未知或调用送达不明时，阻止冲突操作并按 [Product 架构](product-architecture.md#22-workspace-与-task-admission) 恢复。
- 自动审批适用于交互式 `approval_required` Task 的 builtin、Host 与 MCP permission，统一复用当前 Run 的冻结模型、参数脱敏和独立无 Tool Completion；该模型声明可以关闭思考时，审核请求关闭思考，否则沿用模型默认；不因 namespace 或缺少工具描述整类转人工。只接纳当次 request 允许的 `allow_once`，不生成 Session grant、不缓存“安全命令”。对话里可能有写自其他应用的部分时，告诉审核可能有它看不到的用户消息，不带内容，并要求它从严判断、拿不准转给用户。审核不替用户拒绝：审核判 `deny` 时和拿不准一样转给用户，卡片附审核理由，用户可以允许一次或拒绝，但这张卡不提供「记住允许」（「记住拒绝」照旧）；审批历史仍记审核判定 `deny`，由用户回答，不算自动处理。MetaWork 自己的硬限制和记住的拒绝照旧直接拒绝，它们不是审核的判定。技术失败、超时、资源或输入预算不足，以及 `input_changed` 等有效性保护回到人工，不使原请求过期、不自动重试。模型判断不保证真实 effect，主 Agent 与审核器共享模型可能发生相关错误，额外 usage 计入用户账户；
- 自动审批默认允许任务内必要、常规且风险可接受的实施，不要求用户逐条指定命令、路径或工具。明确与任务无关且不属于合理准备、检查或验证的请求，即使无害或只读也拒绝；工作区外路径或未逐条指定命令本身不构成无关。明确越权、凭据探查、私有数据外传和绕过 Gate 等拒绝；不可逆破坏、对外发送和发布、购买、生产变更、持久安全配置变更、下载并执行未知脚本这六类具体效果，在尚需用户补充决定时转人工，已有具体授权不重复询问，不以一般存疑或开放风险兜底扩展人工范围。跨 Run 用户上下文使用 [Product 架构](product-architecture.md) 的有界连续窗口，历史省略本身不转人工，也不补猜不可见授权；窗口外限制可能不可见，须作为评测局限报告；
- 同一 Run 里审核接连判 `deny` 的请求，每一个都转给用户、各出一张卡片；用户回答后下一请求照常先送审核，不停止 Run、不改变 Task 模式或全局默认值。此前版本「同一 Run 连续第三次拒绝才转人工」留下的记录照旧显示；
- 审批卡的显示时机和拒绝授权后的效果说明由 [UI 设计规范](ui-design.md#101-permission-request) 定义。有效人工决定与自动结果仍由谁先被 Host 接纳谁生效，后来的结果按过期处理；Host 审计区分用户与审核器，并保存有界脱敏理由。取消、删除、关闭和 shutdown 后的迟到结果不得生效；
- 用户可以响应当前 typed permission；结构化 Agent 问答、计划批准或拒绝只有在对应 built-in/control capability 进入 MetaWork 产品集合并通过验收后才显示；
- 当前 permission 卡只能提交 Host 发布的 choice。本次决定和可用的「记住」选项直接显示为按钮。选择前必须说明记住的范围仅限当前 Task。文案与布局见 [UI 设计规范](ui-design.md#101-permission-request)。提供「记住」的条件如下。
  - 读取和 WebFetch 的「记住」由 MetaWork 提供：读取只在目标位于敏感位置时提供，WebFetch 只在主机能解析时提供；目标或主机无法核对的，不提供；
  - 其他工具的「记住」要求 request 提供了 Session choice 和 candidate，并且不是 hard-to-undo，也不是服务器显式声明了 `destructiveHint: true` 的 MCP 工具；
  - 都要求不是上一个审批策略下发出的请求，并且 Task 的授权数没有满（每个 Task 最多 64 条）；
  - 「记住」只用于允许：卡片只提供 `allow_session`，不提供 `deny_session`。用户想让模型以后别再做某件事，拒绝后在对话里说明即可。
  - 只有能准确说明放行范围时，才提供 `allow_session`。如果请求含有 MetaWork 已知的凭据而需要遮蔽部分内容、参数无法解析，或命令会执行文件或命令文本中的代码，不提供「记住」，卡片说明为什么只能允许一次（参数无法解析时不说明）。这类命令包括用解释器或 shell 运行脚本、运行项目脚本的包管理、构建和测试工具、容器、按路径运行脚本、`find -exec` 和 `awk -f` 这类参数、程序位置是变量、带命令替换的命令。同一条命令以后执行的是文件那时的内容，记住它等于以后放进去的代码都能跑。这只决定卡片提供什么，按命令的字面词识别，不是保护边界。
  各选项覆盖的范围：
  - 「相同操作」要求工具相同、AgentCore 的 canonical arguments digest 相同；
  - 「此文件」只覆盖当前工具对同一文件的后续修改，内容可以不同，不跨 Write/Edit 工具，也不跨文件；文件目标必须来自 Host typed projection；
  - 「此位置」只覆盖敏感位置里的这一个路径和这一种访问方式，以 OS 解析出的最终路径为准，不含同一位置里的其他文件。访问方式分三种，互不覆盖：读这个文件（Read、ViewImage、ReadOffice）、列出文件名（Glob）、搜索文件内容（Grep）；
  - 「{主机}」只覆盖 WebFetch 对这个主机的访问，精确匹配，不含子域名。
  拒绝保持为独立操作。用户选了「记住」，MetaWork 就为这个 Task 记下一条授权，AgentCore 只收到 `allow_once` 或 `deny_once`。以前在卡片上记下的拒绝照常生效；这类历史记录（`denied_session`）照常读取，和拒绝一样显示。这条授权只对这个 Task 生效，不用于其他 Task，切换模式也不清除；目前没有撤销入口，删除 Task 时一并删除。不得为了减少点击而伪造 request 未提供的范围，也不得开放跨 Task 的范围；
- MetaWork 在显示卡片和交给自动审核之前，先自己判断能不能直接回答。除普通读取外，判断结果都写进审批历史，记为 `policy`，并注明依据：
  - Task 记住的拒绝在所有模式下生效；
  - Task 记住的允许不用于 hard-to-undo 的请求；在所有模式下均可用于未被直接放行、且可安全键控的请求；
  - built-in Write/Edit 写进 MetaWork 数据目录时一律拒绝，自动 Workspace 根目录除外。这一条在所有模式下都由 Agent 的固定规则拦截；在会回调的模式下，Product 还会按字面路径和 OS 解析出的最终路径各查一次。完全访问模式下这类写入不会回调，Windows 的 8.3 短名、junction 等写法能绕过 Agent 规则，这是已知缺口；
  - MetaWork 自己的常规工具在所有模式下直接放行，不出卡片，不送审核，不写记录；记住的拒绝仍然优先。它们是：`PresentFiles`，把 Task 工作区里已有的文件展示给用户；`LoadPythonRuntime`，只查询 Office 组件状态，从不触发下载；`GenerateImage` 和 `GenerateAudio`，在工作区新建图片或音频，花的是用户自己要求生成所用的额度，而人工审批下写工作区本来就不问，`GenerateImage` 要修改或参考的图片在敏感位置里时直接拒绝，也不询问；`ManageMemory`，只读写 MetaWork 自己的记忆，每次写入在对话里出卡片，用户可在设置里关闭记忆，在任务里让 MetaWork 查看、修改或删除。只认 MetaWork 自己（Host）的这几个工具，同名的 MCP 或内置工具不算。`GenerateVideo` 费用明显更高、耗时也长，`ManageMcp` 的添加和删除会改动全局的 MCP 配置，这两类仍按审批模式询问；
  - 读取（Read、Grep、Glob、ViewImage、ReadOffice）：完全访问模式下直接放行，不写记录（记住的拒绝仍优先）；人工审批与自动审批模式下都要过判断：目标不在敏感位置的直接放行，不写记录；参数里没有路径的读取也直接放行，不写记录，由工具报错（Grep 和 Glob 没写路径时搜索工作区，照常判断）；目标在敏感位置里、或 Grep 和 Glob 的搜索范围包含敏感位置的，交给人；路径写法无法核对的（网络路径、设备前缀、数据流等，包括经链接指向网络共享的本地路径），以及参数解析不了、路径不是字符串的，也交给人，且不提供「记住」；
  - WebFetch：完全访问模式下直接放行；否则，用户在本 Task 消息里写过的主机、本 Task 记住的主机直接放行，其余交给审核或卡片；网址的主机无法核对的，交给人，不提供「记住」；
  - MCP 工具：完全访问模式下 Host 不为 MCP 注入询问规则，常规 MCP 调用由 AgentCore 原生直接放行、不进入 MetaWork 回调。人工审批与自动审批下，AgentCore 每次调用都发起权限回调，MetaWork 默认直接放行，不出卡片，不送审核，不写记录，定时任务的 Run 也一样：连接器是用户安装的，工具是用户勾选的，这已经是授权。注解是服务器自己的声明，MetaWork 不核实。仍然要问的只有：
    - 服务器在最近一份 tools/list 里显式声明了 `destructiveHint: true` 的工具：当作不可逆，每次都交给审核或卡片，不提供「记住」，也不被记住的允许放行；
    - 某个参数整体就是一个路径，并且就是敏感位置或在它里面的调用（绝对路径，或 `~/`、`~\` 开头的路径；数组和嵌套对象里的也算）：交给人决定，卡片写明敏感位置，自动审批模式下不送审核。正文里提到路径或词不算，用户主目录、盘符根目录这类上层目录不算，能执行命令的 MCP 工具里的命令文本不检查；
    - 参数解码不了或嵌套太深的调用：交给人决定；
    - 不知道工具是否声明了破坏性的（没收到能留下的列表，或 `destructiveHint` 写成了布尔值和 `null` 以外的东西），以及 AgentCore 安全上限或显式规则发起的询问：照旧交给审核或卡片；
  - `ManageScheduledTasks`：列出直接放行，不写记录；创建、修改、删除交给审核或卡片，每次都问，不提供「记住」；定时任务自己触发的 Run 里的任何调用按硬限制直接拒绝。送审核时，Product 在审核输入里附上这次调用涉及的计划和改动，取自 Product 自己的记录；
  - 完全访问模式下，AgentCore 原生直接放行未设询问规则的常规操作（包括普通写入、编辑、普通命令与常规 MCP 调用）；被固定路由规则送入 Product 的读取、WebFetch 和不涉及系统凭据库的敏感词 Bash 命令（含读取 `~/.ssh` 等敏感位置或命令行提及它们）由 Product 以 routine 直接放行、不出卡片、不写记录（所有 Session 仍保留同一套 Host 固定路由规则，以保证运行中从完全访问收紧回人工或自动审批时从下一次工具调用起立即生效，且不导致历史 checkpoint 规则失效）；仍交给人决定的只有 AgentCore 自身的安全上限（如写入 `.env`、`.git/config`，以及触及系统凭据库、参数无法解析或未命中敏感词路由的 Bash 安全上限请求）与高成本/配置类 Host 工具；Task 记住的拒绝在完全访问下仍优先生效，写入 MetaWork 数据目录仍按固定拒绝规则拦截（自动 Workspace 根目录除外）；
  - 敏感位置、无法核对的目标、写到敏感位置的命令、参数是敏感位置路径或解不出来的 MCP 调用，在自动审批模式下也不送审核，直接显示卡片，并说明转交原因；请求出现后才切到自动审批的，送审核前会重新判断，同样不送审核；
  - 自动回答不显示卡片，也不发通知；自动审核允许的请求也一样，转给人的才通知；
- 敏感位置是 MetaWork 维护的一张表，在人工审批与自动审批模式下读取它们要由人决定；完全访问模式下读取敏感位置与命令行提及它们均直接放行，仅保留 AgentCore 自身安全上限与 MetaWork 数据目录写入拒绝。初版包括：
  - SSH、GPG 密钥（`~/.ssh`、`~/.gnupg`）；
  - 云服务和开发工具的凭据（`~/.aws`、`~/.azure`、Google Cloud、`~/.kube`、`~/.docker`、GitHub CLI、`~/.git-credentials`、`.netrc`、HOME 下的 `.npmrc`、`.pypirc`）；
  - 浏览器资料（Chrome、Edge、Brave、Firefox，macOS 上还有 Safari 和 Cookies）；
  - 系统凭据库（Windows 的 Credentials、Vault、Protect，macOS 的 Keychains）；
  - MetaWork 自己的数据（其他 Task 的记录、设置和日志）。本 Task 自己的附件除外；内置 Office Skill 随应用安装，不在数据目录里。和 MetaCodes 共用的会话目录用同一条规则，也显示为 MetaWork 的数据；
  项目里的 `.env` 不在初版清单内。设置页展示和用户自行增加位置，留到设置页那一步；
- 命令行读取只按命令文字识别：命令里直接写出敏感位置时会询问；换一种写法（通配符、拆开引号、先切换目录）就识别不出来。这不是保护边界，命令仍能读到电脑上的文件；
- WebFetch 按主机判断：主机名不区分大小写，去掉结尾的点，不看端口。带用户名、反斜杠、百分号转义的网址，以及非标准写法的数字 IP，主机无法核对。「用户写过的主机」只取对话里仍显示的、用户自己输入的消息（包括补充消息、所选 Skill 的参数）里写明 `http://` 或 `https://` 的网址，不算附件、工具结果、模型输出、消息引用的内容，以及手写或旧版本留下的以 `> ` 开头的引用行。网址的主机部分写了非 ASCII 字符的，整个网址不算；主机之后紧跟的中文标点（如「，」「。」）当作网址结束。AgentCore 会自行跟随网页跳转，所以允许一个网站，也就允许了它跳转去的网站；
- 定时任务的 Task 和交互式 Task 走同一套判断：所有 Session 使用同一套 Host 固定规则；人工审批与自动审批的定时任务里，敏感读取、路径无法核对的读取、命令写到敏感位置同样交给人；完全访问的定时任务直接放行读取、WebFetch 与不涉及系统凭据库的命令，仅保留数据目录写入拒绝与 AgentCore 自身安全上限；
- Product 必须保留足以解释重复请求的有界诊断事实：Task/Run/request identity、tool identity/binding、canonical arguments digest、policy generation、candidate/rule identity、decision source、Session rule 命中与 restore 结果。它们只能来自 AgentCore typed request/provenance，不得记录原始参数、credential 或可重放 response，也不得用 tool 文本推断 effect；
- Renderer 可以用同一 Task 内的该诊断事实说明“为什么又请求”，但不维护本地 grant cache，不自行决定允许或实现自动审批。相同 digest 不等于可绕过 AgentCore；
- 审批和回答必须绑定 Task、Run 和请求标识，拒绝过期或重复响应；
- 同步等待必须支持 deadline、用户取消、Task close 和 Application shutdown 唤醒；
- 同步等待区间发生 Host/Core crash 后，Run 标记 `interrupted`，工具不得自动执行；
- `ViewImage` 与 `ReadOffice` 是 Host 固定的只读工具，它们和其他读取一样送进判断，普通路径及完全访问模式下直接放行；该规则不进入用户设置或永久授权界面。`LoadPythonRuntime` 是 Host 固定的查询工具，只报告 Office Python 组件的状态，不接受路径、URL 或命令，也不开始下载；固定规则里单独放行它，任何审批模式下都不发审批、不经自动审核。用户在卡片上选择的「记住」存在 MetaWork 的历史里，不再依赖 checkpoint。Host 固定规则（包括上述放行、询问路由以及数据目录的写入拒绝）变化后，旧 checkpoint 里的 Core 会话授权会失效一次，下一次相同操作重新审批，审批卡显示「恢复时部分会话规则已失效」。
- 文本模型收到图片原件引用，可按需请同服务的视觉模型描述图片。用户可只发一张图，再切换模型继续对话。处理过程给出文件名和实际视觉模型，所属 Run 的用量包含视觉请求消耗的 token。
- 当前产品不创建、管理或展示跨 Session 持久权限规则；AgentCore candidate 只能形成当前 Session scope choice，不得被 Renderer 显示成永久授权，也不得被 Host 复制成平行规则存储；
- async pending、跨重启 pending request 恢复和 subagent suspend 不属于当前产品范围。

### 5.6 命令执行

- 普通 shell 命令以非交互子进程执行；
- UI 展示命令、stdout、stderr、exit code、耗时和错误；
- 普通命令不弹出 Terminal 窗口，也不依赖 PTY/ConPTY；
- 当前阶段明确拒绝或限制需要 TTY 的交互式程序。

### 5.7 状态与恢复

- 每个 Account attempt 必须拥有 Host deadline，并最终进入成功、可重试失败、用户取消或明确失败；浏览器未回调、网络悬挂、worker 启动失败和 completion/notification 异常不得永久保留 active operation；
- OAuth 等待超过正常感知时长时，界面只提供 Host-owned `取消登录`；Renderer 不接触授权 URL。目录等幂读取和已保存 refresh token 的瞬时失败可以有限重试，OAuth code exchange、持久化 mutation 和其他结果不确定操作不得盲目重放；
- Bridge command 或 view refresh 超时必须释放 Renderer 本地 busy 状态并进入 snapshot resync；结果不确定的 mutation 只能依据 Host snapshot 决定后续动作，不能由 Renderer 自动重复；
- 已建立连接后，若异常只涉及所选 Task 的详情，用户仍可在全局视图重新同步后打开其他 Task、新建 Task 和使用独立的管理功能。保留原任务的本地草稿，允许用户重试加载。依赖该任务详情的发送、停止和审批等操作必须等到详情重新验证成功。无法确定影响范围或全局视图无法验证时，按全局同步故障处理。
- Account cancel 是等待 OAuth callback 时的独立逃生动作，不能因普通 mutation busy 被禁用；callback 被主线程提交为 `token_exchange(login)` 后即跨过取消边界，Host 必须撤销 cancel 并等待唯一 terminal completion，不能自动重放 authorization code，也不能在磁盘已提交、main-thread completion 尚未消费的窗口把内存回滚到旧 generation。Bridge 暂不可用时 Host 的 5 分钟总 deadline（其中 exchange 最多占剩余时间与 30 秒的较小值）仍必须收口 attempt，Renderer reload 后从 snapshot 恢复可用动作；
- 用户消息、已完成 Agent 可见输出、工具结果、审批决策、关键 Run 状态和改变 Conversation 的 manual compact 应形成可靠状态边界；Run/compact admission 必须先建立稳定的 Task 记录，terminal payload 一经发布不可变，内部 Agent Session 关闭或销毁后 Task 历史仍可独立生成 snapshot；compact history 有界且 append-only，容量耗尽时拒绝新 compact，不覆盖既有 Conversation 边界；
- 当前 baseline 的 Renderer reload 只能从仍存活的 Host 恢复视图；
- Host 或 AgentCore 进程退出时，当前同步 Run 标记 `interrupted`，不得伪装完成；
- 崩溃后不得自动重放可能产生副作用的工具；
- AgentCore checkpoint export/restore 已接入 Application 重启后的 Conversation 恢复；它不是 transcript 重放，不恢复 checkpoint 之后未完成的 Run，不自动重放工具、permission 或结果不确定的 mutation；
- 共享任务的对话以共享会话为准：checkpoint 只在没有别人写过时使用，否则从共享会话打开，另一个应用续写、回退或压缩的结果照样生效，被回退的内容不会回来。先看到、再发送：消息发出前共享会话里出现了没显示过的内容时，先载入，消息退回输入框，一字不少。没能进入共享会话的一轮仍然看得到，并写明原因。checkpoint 读不了时，只有确认每一轮都在共享会话里才自动改用它，并提示已从共享的对话记录恢复；拿不准时由用户选择；Task 记住的授权由 MetaWork 保存，不受影响；
- 共享任务的对话长到一定大小时，自动改成只在 MetaWork 保存，用户照常继续，并且说明一次；以后任务里一直看得出它只保存在 MetaWork。已经分享过的内容留在共享会话里，MetaCodes 仍能打开和接着写，两边从此互不影响。共享会话已经大到谁都打不开时，写明是太大，不说成别人在用或写不进去，并在能继续时提供只在 MetaWork 里继续；
- async pending、可恢复 suspend/resume 和执行进程崩溃后的 in-flight Run 恢复仍属于后续 capability；
- 成本预算、轮数上限或工具循环熔断后，Task 进入等待用户状态，只有用户明确继续后才创建新 Run。

### 5.8 桌面能力

- 提供窗口与应用生命周期管理；
- 同一 canonical 产品数据目录最多有一个主实例。分发版、普通开发版与自动化各用独立的数据根，互不交接。只有取得 lease 的进程才初始化 Store；
- 重复启动在打开 Store 之前把有界启动参数与工作目录交给主实例，主实例恢复并聚焦窗口；`metawork://` 链接同样交给主实例。同一数据目录上的再次启动不区分版本或构建，只激活已在运行的那个，不提供重启切换；
- 开发入口要求本进程成为主实例：已有实例时它的窗口被激活，开发进程说明原因后以失败状态退出。主实例没有响应或较旧版本占着数据目录时给出可操作提示，并以失败状态退出；只有交给主实例的启动成功退出；
- 一体化标题栏由 Renderer 绘制窗口按钮并提交固定语义意图，Bridge 校验 transport authority 后交由 Application 通过 Native SDK Runtime API 或已登记 Native Compat seam 执行；Windows 用户双击有效标题栏候选区时切换最大化/还原，普通按下仍进入系统拖动语义，macOS 保留 Native SDK 与系统偏好定义的标题栏双击行为；Renderer 不持有原生窗口 identity、handle 或执行权；
- 提供受控的文件/目录选择；
- 版本更新独立于登录，由 Native SDK 负责。正式版构建在启动时检查一次，不在长期运行期间周期检查；账号菜单和关于提供手动检查。发现新版后在后台下载，下载完成提示「重启以更新」；不重启时，Windows 在下次打开时换上新版，macOS 用户可写的安装在退出时安装。macOS 需要管理员授权才能替换的安装不自动下载：用户点「更新」后下载，再点「重启并安装」并输入管理员密码，不安装的话下次打开需要重新下载。有任务在运行时，重启前先确认。不能自动更新的安装（macOS 不在可写位置、Windows 不是安装程序装的）说明原因。「去官网下载」只在应用内更新做不成时提供：不能自动更新的安装、更新信息或更新包没有通过校验，以及未配置更新的构建。客户端不再读取浏览器清单，不再交给浏览器下载，Windows 不再静默运行安装器。职责与日志见[Product 架构](product-architecture.md#28-应用内更新)，呈现见[UI 设计规范](ui-design.md#58-左下角账号入口)。
- 用户反馈发往固定的 `https://support.metask-ai.com`，由 Host 上传；用户主动发送的反馈在已登录时附带当前 Metask 登录以关联账号，自动上报不带。三类入口：意见建议从左下角账号菜单里的“反馈意见”发起，可从最近的 Task 中选一个附上会话；任务顶栏的“反馈问题”对任意 Task 可用，可附上本 Task 的会话。若最近一轮失败且没有新一轮正在运行，顶栏直接报告该轮错误，关联该轮模型和诊断信息；其余情况提交普通产品问题。用户可从失败轮次的“…”菜单直接选择“反馈此错误”，报告该轮错误。工作台中带技术细节的连接提示也提供“反馈此错误”，启动连接失败页不提供反馈入口。报告错误时描述可选，普通产品问题和意见建议需填写描述。从任务中反馈问题或报告运行错误时，默认勾选该任务的完整会话，可取消勾选。账号菜单的“反馈意见”默认不附会话。用户主动发送的每份反馈都附带整个日志目录，不设勾选，日志不含对话内容、文件路径和密钥，存在详细诊断日志时弹窗另加说明；打包前只刷写界面进程，最多等 1 秒；整份请求超过 64 MiB、日志目录读不了或打包失败时，反馈照常发送，不附日志并注明原因，见[日志合同](logging.md#12-用户获取与导出)。报告带上本次启动的日志会话标识，从任务发起时另带 Task 与 Run 编号。附上会话时读取所选 Task 的全部 Run，生成 `transcript.jsonl`（Host 已投影的对话，已隐藏 MetaWork 保存的账号和模型凭据；文件内容和命令输出里的其他密钥无法识别，由用户发送前检查）。报告任务运行错误、反馈普通产品问题或提交意见建议时，无论是否附上会话，都可选择预览报告或直接发送，无需二次确认。会话默认预览最近 5 轮，报告运行错误时默认显示报错轮及之前最多 4 轮。初始预览超过 20 万字符时先移除较早的整轮，单轮超限时只显示该轮开头。用户可继续查看完整会话，包括报错轮之后的内容。每次最多显示 20 万字符，预览范围不影响完整会话的上传；原始 checkpoint 可能保存未脱敏的凭据，在有安全导出前不外发。连接失败的上报不依赖 App 连接，只从启动窗口发送且不带会话。运行错误和上次非正常退出默认静默上报，不带账号和日志，开发构建不发，可在[隐私与诊断设置](ui-design.md#142-设置结构)中关闭：当前打开的 Task 中、本次启动后结束且带模型错误的 Run，只发送错误分类、错误码、HTTP 状态、请求 ID、尝试次数、所用模型及版本与系统信息，不含错误消息原文和会话，同一 Run 只报一次；上次没有正常退出时，启动后发送一次崩溃摘要，有故障记录时按崩溃、没有时按非正常退出，同一次非正常退出只发一次，不再弹窗询问。上传失败或服务拒收（含请求过大）时说明原因，可以重试，或导出与服务端复现包同布局的 zip；
- 显示语言、自动上报开关、「与 MetaCodes 共享新任务」和「模型设置引导已处理」是用户的决定，由 Host 保存在数据根的 `settings/settings.json`（schema 1，严格解码），Renderer 不保存。自动上报在用户从未决定时默认开启；设置文件坏了时按[数据存储规范](data-storage.md#5-读不了怎么办)另存，自动上报按关闭处理并记下这一点，直到用户重新设置，不会因为文件损坏被悄悄打开；设置无法读取时同样按关闭处理并拒绝修改。Host 按这个设置拒收自动上报。「与 MetaCodes 共享新任务」默认打开，文件坏了或读不了时和自动上报一样按关闭处理，设置里没有这一项、旁边却留着另存的副本时也是（旧版本不认识这一项，会把有它的设置另存，再写一份没有它的）；它只管之后新建的任务，已经共享的不变，关闭期间建的重新打开后也不补上。
- 为通知与其他系统集成保留明确入口；
- Renderer 只能调用 Host 显式开放的领域命令。

### 5.9 主界面与任务组织

- Account 未登录只使 Metask provider 无法建立新的目录或解析；是否允许创建和发送新 Task仍只取决于 Product Control 的 ready execution admission。主界面持续展示 Workspace、durable Task 与执行历史，并允许查看和停止真实 live Run；
- 主界面左侧由一级导航和当前模块的侧栏组成。一级导航提供工作台和账号入口，接入 MetaTeam 后提供「消息」入口。工作台侧栏提供新建任务、已接通的技能、连接器与定时任务入口、项目和最近任务。窄窗将两栏合为可打开的抽屉。全局列表保留所有符合实际 Workspace 导航资格的 Task，项目额外按独立归属展示同一 Task，包括使用其他 Manual 或 Automatic 目录的 Task；纯整理保留排序和完成提醒。项目复用 Manual Workspace identity，不从路径推断归属。菜单和本窗口内部拖放共用整理动作，支持无项目，运行和等待中的 Task 也可整理；归档 Task 恢复后才可修改项目归属。只读历史与关闭、删除生命周期拒绝修改。连续合法选择以后接纳的意图生效，旧回执不覆盖最新 canonical 分组；具体呈现与排序以 [UI 设计规范](ui-design.md#56-task-列表项目与排序) 为准；
- New task 中央区域始终以 Composer 为主，实际工作目录和模型在发送前可见。草稿按入口项目分槽，改目录保留内容和明确选择。首次发送使用 Manual Workspace 时，任务创建同时复用或建立所选目录的项目入口并归入该项目；使用 Automatic Workspace 时无初始归属。创建失败保留草稿和原有项目入口状态。来源槽位的目录选择器在创建未结算时锁定，仍可编辑、发送或切换其他槽位，返回来源继续消费同一次创建。默认目录不可用不阻止进入项目草稿，用户可明确选择其他目录。API 管理不进入 Composer；
- Task 启动后中央区域显示该 Task 的 Run exchanges，Composer 固定在底部。叙事、工具组、审批和必要结果提示都在主阅读流。运行中按发生顺序显示 Agent 的说明和工作过程，两段说明之间只占一行，写当前动作或做过的事，可以点开看每一步；成果卡片一直在最后。同一件事只说一次，新内容不把已有内容往下推。有工具记录的 Run 正常完成后，正文前的过程收进折叠入口；停在失败或没做完的步骤上时直接显示原因。结束后有可审查的文件变更时提供“审查更改”。诊断详情使用有界代码面。Run 用量不进入对话或右栏展示。Composer 附近只按 Host pressure 显示当前 Conversation 的上下文提醒，pressure 消失后隐藏。待处理请求只在主区原位显示，由任务列表那一行的「等你确认」和工作台角标提醒，不另设定位入口，不自动开面板、滚动或抢焦点；
- 用户可以在右侧栏打开任意 `http`、`https` 网页：点对话里的网页链接默认在右侧开标签，按住 Ctrl（macOS 为 ⌘）点或选「用浏览器打开」时交给系统浏览器，也可以开空标签自己输入网址。点 HTML 成果、文件卡片、正文文件链接或文件树里的 HTML，也在右侧栏直接显示网页，可以切到源码：在子文件夹里、或在 MetaWork 自动建的工作目录里的，能读到所在文件夹的文件；直接在用户自选工作目录根目录的，只能读到它自己。用系统浏览器打开时，前一类与右侧栏是同一个网站，后一类交出原文件。显示文件时地址栏写文件名，其余时候写真实网址。撤销工作目录授权或删除任务后，从那里打开的网页随即关闭。网页拿不到 MetaWork 的任何接口，不能用 `file:` 打开本机文件；摄像头和麦克风一律拒绝，位置、通知和读剪贴板在 Windows 上拒绝，macOS 由系统网页组件处理。网站的登录状态由系统网页组件保存，网页之间共用。网址和标题不进日志、错误报告和历史，Agent 看不到也不能操作网页。弹窗登录、下载和清除网站数据不支持，用系统浏览器。呈现规则见 [UI 设计规范](ui-design.md#111-网页标签)；
- 应用采用左侧栏、中央工作区、右侧栏的布局；栏的入口、显隐和尺寸属于应用布局，不属于 Task 或具体内容功能。任务列表保存 240–480 px 范围内的绝对宽度；停靠时中央工作区与右栏以 Flex 按保存比例分配扣除停靠的一级导航和任务列表后的剩余宽度，两者都只设置 360 px 最小宽度，不设置固定最大宽度或固定比例范围。约束无法同时满足时右栏改为非模态 overlay，不压缩中央工作区；右栏只在停靠态允许调整，用户调整的实际像素换算为剩余宽度中的比例保存，窗口或左栏变化只按该比例重新分配。右侧栏开关在主工作界面常驻，无 Task 或无可展示内容时仍可打开真实空态。用户打开具体详情可显式展开右栏；切换或删除 Task、切换主页面、目标失效与普通 Run/审批变化只更新或清理内容，不自动改变右栏显隐或保存比例。显隐保持本窗口会话中的用户选择，不记录每 Task 显隐。设置覆盖层及窄窗左右栏互斥规则由 UI 规范定义。右栏不提供概览；文件预览以对话中的有效文件引用为主要入口，修改审查保留所属 Run 的入口，Tool 详情只在所属 Work process 内原位展开。右栏在当前 Task 内使用对象标签：可同时保留多个精确文件预览和一个 File Changes Review，Review 仍直接呈现同 Run 的连续差异文档，不建立列表页、详情页或返回层级。隐藏右栏保留当前 Task 的标签和已读取正文，关闭标签才释放对应资源；切换 Task 清空全部对象但不改变右栏显隐。身份失效必须在渲染前只移除受影响对象并阻止旧内容出现。右栏内部提供可独立收起的工作区文件树区域，布局和空态以 [UI 设计规范](ui-design.md#11-按需详情与信息归属) 为准；文件树只读浏览当前 Task 已授权 Workspace 的目录，子目录按需加载，点击文件在右栏打开独立文件标签；不要求文件先出现在对话引用中，不递归扫描或扩大到工作区以外。面板不提供加号、任意路径读取、编辑器、Git 操作或跨 Task 标签恢复；
- Task 停止入口位于 Composer，动作显隐与键盘确认遵守 [UI 规范](ui-design.md#8-composer-与执行控制)。停止取消当时已有等待消息与当前 operation，之后的新消息等待停止完成；ack 不伪造 Stopped。标题栏不重复提供 Task Stop；
- Windows 和 macOS 将当前 Task 名称放在对话区左上角。标题栏承载 MetaWork 品牌标志、Renderer 绘制的窗口按钮、搜索等全局入口，不显示异常或反馈；不重复说明 Task 的 Workspace，正常连接状态、语言选择和工程诊断也不长期占据主视觉；
- 界面在任一时刻只突出一个与当前阶段一致的主动作；独立的导航和设置入口可以持续可见，但不得与主动作竞争；
- 首个正式版本采用单主窗口；多个 Task 可以后台运行，切换 Task 不停止执行；
- 成功完成提醒是绑定最新 terminal `completed` Run 的一次性未读产品事实，不是 Renderer 会话内装饰状态。用户只有在对应 Task 的中央工作面真实可见且应用位于前台时才确认该 Run；后台完成、全局页面、设置/搜索、窄窗侧栏或全宽 Task Panel 覆盖期间都不得误清。确认结果随 Task 历史在正常关闭后恢复，新成功 Run 使用新 identity 再次提醒；归档 Task 等价于明确处理当前完成提醒。该 receipt 不改变 Task 最近顺序，Renderer 不使用 `localStorage`、时间戳或标题推断；
- 用户可以置顶 Task 和项目。置顶是 Host 持久化的产品事实，不是 Renderer 本地偏好：Task 的置顶随 Task 删除而消失，归档时保留，只是不在置顶分组中显示，取消归档后恢复；项目的置顶属于它的项目入口，移除项目或撤销目录授权时一并清除，目录中各 Task 的置顶不受影响。置顶不改变 Task 或项目的最近顺序，也不改变 Task 的项目归属与实际 Workspace；置顶分组沿用最近顺序。Renderer 不使用 `localStorage` 保存或推断置顶；
- Renderer reload、断开连接以及 Bridge revision/snapshot failure 默认只影响视图同步和重连，不得终止后台 Agent Run；只有 Product 根据 canonical 状态作出的显式 termination 决策才能请求结束 Run；
- 左栏直接列出 canonical snapshot 中 owning Workspace 仍被投影的全部未归档 Task，不提供全局 Workspace 切换器；每个 Task 的路径由自身上下文决定，后台请求不能因路径不同或本机项目分组被移除而从导航中消失。Host 撤销 Workspace 授权并将其移出 Snapshot 时，Product 仍保留历史 Task，但随 Workspace 退出活动导航，重新授权恢复同一稳定 Workspace identity 后才重新出现；
- Task 是可持续补充、归档和删除的产品对象；Task lifecycle、当前 Run phase 和最近一次 Run outcome 是三类独立状态，Renderer 只能从 Product 投影 派生展示标签；
- 中间区域只按产品 Run exchange 组织内容，不按 raw Tool callback 或 AgentCore event 构造时间线。主区可以展示 typed Tool 摘要，但不展示 Tool input/progress/result、usage、Run ID、raw AgentCore event 或 chain-of-thought。Renderer 只消费 typed `output/activity/tools`，不把可见回复提升为 Delivery、Output artifact 或最终成果；成果交付由 Agent 通过固定 Host 工具把已有 Workspace 文件作为本轮结果交给用户，Host 记录交付时的文件身份；Host 生图、生视频、生音频保存成功的媒体自动成为所属 Run 的成果，不经交付工具；成果在所属回复里按图片、视频、音频和文件呈现，类别由 Host 按文件当前内容判定，不另设成果栏；交付的前提只有文件已是本轮最终版本，不要求、也不表示内容经过检查。其回执与最小历史记录分别遵守 [AgentCore 集成契约](agentcore-integration.md)和 [Product 架构](product-architecture.md)，不以普通文件引用或文件变化推断交付。完成、失败、中断与恢复动作只依据独立 canonical outcome/cause；
- 用户可以持续编辑并发送有效消息，Task 先接收；内部执行阶段不能拒绝普通发送。Run 运行中发送的消息默认排队，这一轮结束后按顺序各开一轮，不合并；队列显示在输入框上方，每条可以立即插入正在运行的这一轮、停止本轮并发送、取回编辑或删除，已经开始或已经插入的不能再改。插入只在用户明确要求时发生（队列行的按钮、`Ctrl+Enter`（macOS 同时支持 `Cmd+Enter`）发送草稿，或草稿为空时按该快捷键立即插入首条可插入的排队消息），插入的消息在对话里标「运行中插入」。Stop 时排着的消息逐条留在对话里标为已停止，输入框草稿一字不动；已停止的消息可以单独重新发送（在共享重发预算内保留副本，重启后不保留）或删除（从记录中移除）；取回编辑只在输入框为空时可用；上一轮没有正常结束时，排着的消息不自动发出，各保留一次重发。「停止本轮并发送」和 Stop 一样停掉用户看到的那一轮，这条作为下一轮发出，其余排着的消息按原顺序留在队列；点到时那一轮已经结束，就不停止别的，队列不变；那一轮以报错或中断结束时，排着的消息按上一轮没有正常结束处理。一轮正常完成后若 Task 马上还要开下一轮，不弹完成通知，队列跑完才通知一次。Metask 连接恢复中（token 已过期、Account 正在续期）或启动后正在确认登录时也先接收：消息只等待这一次的结果，成功后执行；失败则显示未执行，可以重发。Skill、附件与非就绪阶段也使用同一入口，保持顺序。Core 插话仍只支持普通文本 Run 的文本，在后续边界采纳，不中断模型流或工具，也不保证本轮采纳；文本不能替代权限或请求回答。Core 收下插入的消息之后、模型看到它之前，这一轮里凡是要问人或要审核的步骤都跳过，包括已经打开的审批卡和正在审核的请求，本轮继续；人工审批与自动审批相同。记住的选择、MetaWork 规则和 AgentCore 自己放行的步骤照旧；没被 Core 收下的消息不影响审批；正常 completed 且可信收尾后的确定未采纳后缀复用一次合并接续，停止、失败、未知或取消不接续，合起来超限时改为每条各保留一次重发；新消息不混入该来源批次，按 Task 队首顺序处理。安全气泡与执行记录保持逐条关联，不重复正文，不从历史恢复执行。生命周期、wire 和交互分别由 Product、Bridge 和 UI 真源定义；
- Composer 以 `/` 作为 context-aware 发现手势，统一显示 Renderer 注册的产品 Command 与当前范围 catalog 投影的 Skill；Slash 文本本身不是 Agent 输入协议，Command 必须在 Renderer 消费且不得进入 Bridge、Task 历史或 AgentCore；
- Command 只复用已有产品动作，不迁移 CLI/TUI 的会话控制语义；V1 只注册 `/new` 与 `/compact`，前者打开既有 New task draft action，后者触发 typed Task maintenance action；不注册 `/model`、`/status`、`/goal`、`/resume`、`/continue` 或其他已有正式界面、与桌面产品对象冲突、缺少 typed capability 的 identifier；
- Composer 在同一条消息内保存普通正文和一个可移除的 Skill 选择，并可同时带附件（文件或图片）：先加附件或先选 Skill 都可以，一次发送。带附件时正文作为用户消息发出，不作为 Skill 参数；Skill 作为本轮的 Host 说明交给模型，由模型先调用它，Host 不伪造调用。只选 Skill、不带附件时仍按 Skill 调用执行。草稿保存 Core 提供的逻辑 skill_policy_key、具体身份和双 revision，用于发送时的精确校验。已选工作目录的草稿和已有任务使用对应 Workspace current catalog。Composer 可通过工具带的“添加技能”入口选择当前范围内已启用的 Skill，保留已输入的文字。未选工作目录的新任务草稿在会话创建前即可用该入口或 `/` 发现并选择已启用的内置与个人 Skill，首次发送时创建 Automatic Workspace，校验选择后执行首条消息。交互 Task 在新 Run 前自动查询并绑定当前授权，已开始的 Run 与插话保持原绑定。同一逻辑能力的内容更新或无关目录变化自动保留参数并采用当前 winner；参数定义变化保留输入并要求检查，删除、禁用或冲突禁止对应执行。用户不需要逐任务刷新或选择版本；Renderer 不读取 Skill body，也不猜测来源与路径；
- Skill 中心是 MetaWork 的全局个人 Skill 管理入口。页面展示个人 Skill 资产及个人目录问题，支持搜索、查看说明、参数、资源和健康状态，以及导入、导出、重新导入、卸载、启停和刷新个人 catalog。目录 Skill 由实际工作目录提供，在使用该目录的 Task 中自动发现，Task 的项目归属不参与 Skill scope。个人开关定义用户级默认值，Workspace 启用覆盖继续在对应 Workspace 生效。Core 提供的 `skill_policy_key` 是逻辑策略身份，具体 `skill_id` 用于精确执行；同 invocation 的 Personal/Project Skill 共用策略键，invocation 改名后策略不跟随；MetaWork 不猜测未公开的来源身份。当前不提供在线市场、远程更新、Skill 创建/编辑器、Preset、标签、排序、中央仓库或多 Agent 同步；
- Skill 管理资产与运行时 catalog 是两份不同真相。Skill 模块拥有本地 package/inventory、安装 provenance、目标范围、安全文件事务和管理状态；AgentCore 继续独占 runtime discovery、优先级解析、winner/conflict、health 与 catalog revision。MetaWork 使用独立 `install_id` 管理资产，运行时身份仍是 `catalog_scope_id + skill_id`；Renderer 不从名称、路径或 invocation 猜测来源、范围、优先级或身份。按 AgentCore projection 发现的未登记 Skill 标记为外部管理。能够精确定位到个人共享 `.agents/skills` 的 Skill 可卸载，包括手动添加与由其他工具安装的 Skill。导出与重新导入仅对受管资产开放。内置 Skill 只提供启停；
- 同一调用名由 AgentCore 先按项目级高于个人级解析，同一范围内标准 `.agents/skills` 高于内置 Skill。只使用胜出定义，不合并同名内容；高优先级定义无效时明确报告问题，不自动回退低优先级候选；
- 个人 Skill 支持从文件夹和安装包导入。个人发现范围为标准 `.agents/skills` 与内置 Skill。导入将源内容复制到个人标准目录，不持续关联源目录。已授权 Manual 工作目录的标准目录仅供实际使用该 Workspace 的 Task 发现和使用，Task 归入其他项目不改变这一范围；Automatic 仍不取得目录 Skill authority；
- Skill 启用状态是 User/Manual Workspace 范围的 Skill 策略，默认启用，只持久化 disabled `skill_policy_key` 与 Workspace override，以及单调 `selection_revision`；持久键精确使用 User policy 或 `workspace_id + skill_policy_key`，不使用易随内容变化的 concrete `skill_id`，也不持久化 Workspace epoch。同一 Manual Workspace registry record 无论经历多少次移除失败或重新授权，其 policy 与本地安装记录都保留；只有该 id 退出 registry 才退休记录，Skill 文件不因此删除。Skill 持久文件能读取但无法解码时，按[数据存储规范](data-storage.md#5-读不了怎么办)另存原文件并告诉用户，MetaWork 从空的管理状态与策略继续，并在同次启动中原子写入空的当前格式，不要求用户清理或重启。另存或自动替换失败，或者文件读取失败时拒绝分配新的 Workspace id（Manual 与 Automatic 均拒绝，New task admission 与 Automatic capability 同步显示不可用），已有 record 仍可重新授权；普通 mutation 的明确写失败仍保留已知 id authority，不阻止分配新 id，但在两个 Skill store 都允许安全退休前不得复用隐藏 Workspace slot。mutation 同时校验 Workspace 当前 epoch、catalog revision 和 selection revision，成功后只影响对应 current policy；已经开始的 Run 不热替换，后续新 Run 自动准备并采用当前 policy。Host 恢复 Conversation 时向 AgentCore 传入空 Skill authority；Manual Task 在下一个交互 Run 前自动采用 Workspace 当前 catalog 与 committed policy。Automatic 交互 Task 安装可用 Session 后，在首个后续 Run 前完成 root/home/epoch 绑定的初始 catalog 查询与 idle 绑定；准备失败显式发布不可用，保留 Task 和草稿，普通运行不硬性要求某个 Skill；已有执行快照在后续新 Run 的安全准备边界自动替换，查询失败与授权收缩遵守 [Product Skill 合同](product-architecture.md#24-skill-authority-与本地资产)；
- 本地导入必须由 Host 原生文件/目录选择产生的一次性、window-bound staged capability 发起；Renderer 不提交任意物理路径。来源菜单区分安装包与文件夹，技能页以个人为导入目标；确认必须绑定实际范围、源内容和目标影响，区分新增、保留身份与启用策略的受管更新，以及已授权未登记目录替换。改选目标重新准备，源或目标变化要求重新确认；接纳前 busy 不消费有效确认，消费后不得复用。目录与归档接受规则以 [Product artifact 合同](product-architecture.md#5-skill-交换-artifact)为准，错误须提供对应的修正动作。导入在目标范围外完成有界解压、路径/类型/容量检查和只读预览，经用户确认后原子发布到个人或指定 Manual Workspace 的 `.agents/skills`。明确属于候选 Skill 的 AgentCore definition/resource/conflict failure 必须回滚；catalog 暂时无法完成验证时保留已发布资产并进入 `pending_verification`，不能伪装成可用。替换或卸载不得与可能消费该范围的 active operation 并发，不得静默覆盖现有目录，并必须保留可恢复的事务前副本直到提交完成；
- 受管导入与重新导入在源摘要校验后，向候选 `SKILL.md` 正文开头补充幂等的资源定位说明，保留作者 front matter、正文和附带资源，原始输入不变。preview 展示源 metadata 并说明安装与导出内容会被补充；grant 仍绑定源摘要，发布、恢复和 inventory 使用实际安装字节的摘要。说明中的 `${CLAUDE_SKILL_DIR}` 由 AgentCore 在激活时展开；其他工具未展开时使用其已知的 `SKILL.md` 所在目录，不将模板 token 当作路径或 shell 环境变量。安装位于共享标准目录，其正文对其他读取方及取得项目副本的协作者可见。导出保留实际安装说明，再次导入不重复添加；不在启动时改写既有安装、手工项目定义或外部管理来源，既有受管资产通过重新导入采用该行为。此说明不授予额外文件或执行权限，无法定位时如实报告，不搜索或猜测安装根；
- 文件事务明确失败时尝试一次当前资产的安全恢复；仍未收敛的资产显示“需要恢复”，通过现有 Retry 重试，不能冒充“等待验证”或 ready。management 持久化失败时暂停管理并提示重启后重新加载、尝试恢复；恢复准入与冻结边界由 [Product 架构](product-architecture.md#24-skill-authority-与本地资产)定义；
- 用户创建或修改 Skill 仍通过普通 Text Run 与 AgentCore built-in Read/Edit 完成，不在 Skill 中心建立第二个创作或文件编辑器。Workspace 内的 `.agents/skills` 服从现有 Workspace authority；用户级目录只有在用户通过原生 picker 明确把目标 Skill 目录授权为 Manual Workspace 后才能修改。Skill 中心可以导航到预填的普通 Text draft；项目 Skill 在下一次选择器检查或新 Run 准备时自动发现，个人 Skill 通过受控本地导入发布。一次 Run 使用已绑定 snapshot，不主动热替换；后续调用自动采用最新完成查询的授权结果。管理替换的 active-operation 保护保持，外部资源改写的真实 Core 拒绝不得伪装成旧版执行成功；
- 由更新版本保存、只因含当前版本无法识别的字段而不能完整读取的历史 Task 以只读方式出现：可阅读，不能发送、重命名、置顶、归档或删除，并说明需要更新的 MetaWork；完全无法读取的已保存 Task 不出现在列表中但原样保留，左栏说明其数量；
- Host 重启后恢复的历史 Task 先以 detached、可阅读状态出现；满足恢复资格时，用户选择左栏 Task 只看到已保存产品历史与普通 Composer，不显示恢复卡片、恢复按钮或专用 placeholder。用户首次发送新消息时，Task 先接收，由 Control 协调一次必要 restore，确认 attachment 后才按队首准入 Run；失败显示该消息未执行，不循环修复，之后新的显式消息可再次准备。只有 source Task/binding、checkpoint ownership、Workspace/Task identity、Conversation、terminal state 与当前 execution target readiness 均可安全恢复后才允许该内部前置步骤；Skill/MCP/Permission continuity 缺失只产生 degraded 能力状态。历史 execution generation 不要求等于当前 generation：同 protocol 且当前 authority 可承载 Task model 时，restore 必须以 durable adoption 同步推进 Task generation、binding epoch 与 checkpoint anchor 后再安装 attachment，并保留旧 Run 的逐 Run provenance。该窄 adoption 只连接同一 Task 的 source Conversation 与当前可执行 target，不允许切换 protocol/model，也不构成通用 rebind；任意配置 rebind 或从历史创建新 Task 仍属于后续显式产品能力，当前实现不得用它们冒充恢复；
- 可预览媒体按来源注册：每一类身份各自声明授权依据与字节来源，Product 在一处登记，调用点不自行决定，未在册的来源不得被推断出来。当前在册的是 Run 中 AgentCore `tool_result.file_refs` 与 Agent 验证的 Host 生图、生视频、生音频保存凭据所形成的结构化文件引用、本会话已登记的成果、当前已授权 Workspace 内的相对路径，以及 Composer 草稿中已 ready 的 staged 图片附件。文件引用、成果与工作区路径三种文件身份由 Host 同一处解析。本地添加的草稿附件凭 connection/window-bound 一次性 grant 授权，New Task 同样可用。通过对话文件引用取得的 grant 还绑定来源 Task，并在展示媒体和接收消息时复核原目标授权。两种来源的暂存字节均位于 Product 私有 store；草稿被发送或移除后该目标即不再解析。Task 已接收消息里的图片附件同样在册，一条消息从等待到执行、重启前后以同一身份寻址：授权依据是该 Task 可读、该消息仍在会话中呈现、其记录仍登记着可解码的持久化逻辑标识、且记录未被脱敏，与草稿 grant 无关；字节同样位于 Product 私有 store，缩略图档读取发送时派生的有界产物，查看器档读取保留至 Task 删除的原件。登记该标识之前发送的图片没有标识可解，其 chip 保持既有元数据形态，不按名称、大小或存储目录猜测匹配。Renderer 在过程说明与结果回复中将可无歧义匹配本 Run 已知引用的文件名称或链接呈现为内联预览入口；未匹配引用的显式本地 Markdown 链接不形成引用，只在可换算为当前 Task 已授权 Workspace 内的相对路径时，按工作区文件树相同的 Host 授权打开文件，否则保留明确的不可用提示，不静默降为普通文字或作为网页导航；工作过程不提供文件预览入口，只允许把结构化 `displayPath` 作为 Tool 单行摘要中的只读文字。用户显式选择正文入口后才通过精确 `taskId + runId + fileReferenceId` 请求 Host 读取 Workspace 中的当前文件内容；预览进入 Task Panel 独占的文件预览视图，以当前路径为标题且不汇总显示全部引用文件；具体入口与切换行为由 [UI 设计规范](ui-design.md#121-文件预览)定义。该能力读取当前内容而非 Run 时版本，只在当前 Task 的已打开标签中保留已读正文，不跨标签关闭、Task 切换或应用会话缓存，不持久化、不自动刷新，也不把 reference 的 kind、Tool 名称、普通文本或 Bash 输出解释为文件变更、Output 或 citation；这些底层语义不要求以常驻提示或说明入口重复展示。Host 必须在独立有界 worker lane 中执行 no-follow、root-contained、regular-file-only 的有界读取：文本最多 256 KiB；静态 PNG、JPEG、静态 WebP 分两档呈现：回复里的图片格子、右栏行和灯箱缩略条一律显示 Host 从文件当前内容派生的缩小版，不论原图多大；灯箱和文件预览标签使用查看器档，原图在 WebView 上限内（单图 10 MiB、16777216 像素、最长边 8192）时读取原图，经完整原件凭据检查后交给 WebView 解码，超出上限时交付 Host 按上限缩小的适配版，并标明已缩小显示。Host 只派生 64 MiB 以内、头部声明最长边 16384 与 1 亿像素以内的图片，超出的不解码，原地显示文件卡片并说明原因；缩小版、适配版的规格与派生额度见 [Renderer Bridge 合同](renderer-bridge-contract.md#file-preview-command)。APNG 和动画 WebP 不支持；有效主图结束后的尾部数据允许保留并纳入大小和凭据检查。Host 原图容量不足独立重新排队，文本不占图片槽；窗口累计图片容量不足明确反馈。主线程在交付前及界面每次读取时重新校验 Task/Run/reference/Workspace authority；文本以当前及历史 execution credential 脱敏，图片、视频和音频命中凭据时拒绝交付，也不写盘；Office 文档不查凭据（见下一条）；交付的在显示或播放期间有一份私有的临时副本，不再需要就删除；实际解码完成前保持加载状态。安全代次、关闭或引用失效使已交付资源失效；非 ready 状态不得携带正文或图片。资源与传输额度见 [Renderer Bridge 合同](renderer-bridge-contract.md#file-preview-command)。该能力分两档交付，共用准入、凭据与授权合同：查看器档一次一张、读原件或适配版，沿用上述有界 no-follow 读取、按地址交付、容量核算与重新校验授权，原件做完整原件凭据检查，适配版扫描交付的字节；缩略图档只交付 Host 从同一张图派生的小图，附件的在暂存时派生并随附件保存，工作区文件的按需从当前内容派生、不落盘，单件上限见 [Renderer Bridge 合同](renderer-bridge-contract.md#media-commands)，在一次响应内整件交付，因而不占原图槽位、不签发 grant、不在调用之间持有字节，其凭据检查扫描被交付的派生字节——重新编码不携带原件容器 metadata，扫描一份不会交付的原件保护不了任何东西。两档都不声称能识别画面内容里的密钥；非 ready 状态同样不得携带正文或图片。单击回复中的普通文件卡片或成果列表中已确认可访问的文件，直接在右栏展示其内容。当前格式无法显示正文时，在同一位置显示文件名、原因和文件菜单。打开右栏不会启动外部应用。回复、右栏文件树与文件标签里的文件可以在默认应用打开、打开所在文件夹、在对话中引用、复制完整路径和另存为，每次由 Host 按当前授权与文件校验执行；已显示的图片还可以复制图片本身；
- 工作区里的 Word、Excel 与 PowerPoint 文件（.docx、.docm、.xlsx、.xlsm、.pptx、.pptm，至多 64 MiB）在右栏预览标签里按原来的版式只读显示，入口、授权、重新读取与失败时的文件操作和其他文件预览相同；宏不运行，文档引用的外部图片不读取，旧的 .doc、.xls、.ppt 不能预览。显示由随应用安装的界面组件完成，不需要下载 Office Python 组件，也不联网。它不计算公式：没有保存结果的公式显示为空并说明；WPS 单元格图片、解不开的 TIFF 图片、数学公式和损坏的部分同样说明没有显示，不让用户误以为文件本来如此。设了密码、太大、损坏的文件不显示内容，说明原因。这类预览不检查文件里的凭据：文件是用户自己的，只显示在这台电脑上，用默认应用打开也看得到；内容在压缩包里，比对原始字节查不出来，解开全文再查，命中后也只能整份不让看；
- 工作区里的 PDF 文件（.pdf，没有大小上限）在右栏的[网页标签](ui-design.md#111-网页标签)里只读显示，入口、授权与撤权和 HTML 文件相同；只提供这一个文件，标签关掉就停。显示由系统网页组件完成，不随应用另带组件；有没有工具条、搜索和打印、是什么样子由系统决定，两个平台不一样。文档里的网址在同一个标签打开，可以退回。预览时也不检查文件里的凭据，理由与 Office 文档相同；
- 成果中按内容判断为图片或视频的，无论由模型呈现、Host 生成还是用户加入，在所属 Run 提供可点击的有界预览，出现在它在回复中的位置；展示只看类型和位置，Renderer 不知道成果是怎么来的。连续的图片或视频按类型分组。每组横向排列，一屏最多显示四张预览图。超出可用宽度时可横向滚动，滚动条仅在鼠标悬停于该行时显示。单击任意图片查看大图，单击视频封面放大播放。放大后可通过缩略图切换同组媒体，右栏保持原状。手动展开右栏可在成果列表找到全部成果，包括正文未加载的轮次，并从右栏打开文件预览标签。内联预览接近可见区域时才请求，超出预览上限或动图等不能内联的按文件呈现；关闭 Task 或成果失效后丢弃迟到响应。历史中没有类型和位置的旧成果按当前内容判断类型，放在回复末尾；没有 Host 来源标记的更老记录不从工具 JSON 或路径补猜。预览只证明文件可以显示，不等于模型看过图片；不增加图库或任意路径读取能力；
- 成果中按内容判断为音频的，无论由模型呈现、Host 生成还是用户加入，在所属 Run 的回复里直接播放，不进图片和视频的方格。只有 Windows 与 macOS 的系统网页组件都能播放的格式算音频：MP3、WAV、M4A、FLAC，至多 64 MiB；其他格式（如 Ogg、AIFF、裸 AAC）和更大的文件仍是普通文件。成果列表和文件树里的这些音频文件都可以在右栏预览里播放；
- `Files changed` 表示实际文件变更集合，`Outputs` 表示用户需要打开文件才能用上的本轮结果（阅读、查看、播放、演示、转发）。回复正文已经给出的结果、用户只需审查改动的代码/配置/文本修改、生成过程中的脚本、中间稿、临时数据和日志都不是 Outputs；代码文件默认不是 Outputs（用户明确要求交付该文件时除外），网页是；Host 生图、生视频、生音频保存成功的文件经 Host 与呈现相同的文件检查后自动是所属 Run 的 Outputs，不需要也不依赖模型交付；当素材使用时，用它做成的文件仍按本条判断交付。其他方式生成的图片、视频、音频和文件只在用户要的就是它本身时才是 Outputs，判断不因这些文件的产生方式而不同。除 Host 生成媒体外，`Files changed` 与 `Outputs` 都不得用“新建文件”或 File Preview reference 自动等同，工作区里普通新建的文件不自动成为 Outputs；同一路径的成果只有工作区里的当前文件，任何一轮的回复和成果列表打开的都是它，不保存、也不提供以前的内容；File Changes 只消费 AgentCore typed `file_changes` observation，并在右侧 Task Panel 的 Review 中按文件首次出现顺序展示，每个文件一份合并后的对比。同一个已打开 Review 保留已经读取的正文，隐藏右栏、切换其他标签或换看别的轮次后继续复用；关闭 Review 标签后不得复用。每条 recorded diff 必须绑定精确的 `taskId + runId + changeId`；关闭 Review 标签、切换 Task 或具体记录失效都必须使对应旧异步结果失效，单条记录失效只更新所属文件而不清空仍有效的 Review；普通 Run 生命周期变化不得关闭仍有效的历史 Review；Outputs 按 capability 开放，是一种记录：模型呈现、Host 生成、用户加入三个入口写成同一种成果，记下 Host 按内容判断的类型（图片、视频、音频、文件）和它在回复中的位置，不记来路。同一轮同一路径只有一条成果，再次出现时原地更新，位置移到最后一次。成果记下的是本轮结束时的文件：本轮出现之后又修改，不需要再次呈现，暂时读不到（被占用、无权限、正在写入、所在磁盘不在）时保留出现时的版本。文件确定不在原路径时，每轮结束时查找它，先找本轮出现过的文件，再找它原来所在的那一层文件夹。只有能认出是同一个文件才算改了名：文件系统给的编号和内容都与本轮读到它时相同。认出后成果改为指向新文件，身份和位置不变，本轮又呈现了新名字也只算一项，连续改名跟到最后的名字。认不出就不跟，内容相同的副本不会被当成原文件：以前几轮的成果保留并显示不可用；本轮新产生的成果，那一层文件夹里还有内容相同的文件时同样保留并显示不可用，没有才去掉。本轮开始前就改了名的文件，无论是用户还是别的任务改的，都不跟，显示不可用。原文件还在时，内容相同的副本是另一项成果；没有轮次运行时不检查。整轮改名查找共用最多 2 秒；到时、停止或退出都没有结论，原记录不动，下一轮可重新找。只有完整查过目录且确定没有（也没有内容相同但编号说不清的候选）的旧成果，在 MetaWork 本次打开期间才不再重复翻目录，但每轮仍观察原路径的内容；文件重新出现后撤销该标记，再删掉时可以重新查找。没有查完整个目录或编号说不清不算确定没有。本轮出现过的路径不标“本轮期间已更新”。文件检查比对该路径最近一次出现那一轮记下的版本。每轮在回复末尾按图片、视频、音频、文件四类呈现该轮其余成果和观测到内容更新的成果，本条回复已显示的图片、视频或音频不再重复，文件的大小是它当前的大小；首个成果出现后的回复可以打开会话成果列表。列表由 Host 给出全部可见 Run 的成果，包括正文未加载的历史轮次；同一工作区路径只出现一次，以它首次出现的成果为身份。历史中旧的 Host 生成媒体没有大小和摘要，不提供文件检查，也不参与本轮更新观测；路径脱敏时不显示文件名或位置，也不提供文件动作；列表中的大小不代表当前文件仍可用。文件动作仍须独立通过 Host 的当前授权与内容检查；
- Task 归档隐藏日常列表且可恢复，统一在设置的“已归档任务”管理。归档后须先恢复，才能查看对话或继续发送。归档成功提示去向并提供撤销。归档 Task 或撤销 Workspace 授权前必须先终止其 queued/running/waiting/stopping Run。Task 可直接删除，无需先归档；运行中可一次确认停止并删除，原归档状态不变。Task 接受一次删除意图后立即拒绝新输入与执行，取消等待输入和接续，停止当前 operation 并收口仍存活的 Session，并在 executor stable record reference、checkpoint 与全部资源 quiescent 后原子提交和物理释放，不要求用户为正常推进重复提交。删除进度以 runtime-only 的 `idle | deleting | failed` 产品事实发布，不持久化、不混入 Task lifecycle 或 Agent Session 状态；明确失败必须保留 Task 及原归档状态并等待用户显式重试，不能伪造成功、静默回弹或自动形成重试循环。若失败后 attachment 已恢复到可用状态，用户显式恢复归档，或未归档任务显式发送新消息、归档，表示放弃该次失败删除；只在新操作安全且被接纳时 Task 才能把删除状态原子重置为 `idle`；仍在 closing 的 Task 不开放恢复归档。删除 Task 记录不删除 Workspace 中的真实文件；撤销 Workspace 授权时先原子进入 `removing` 并推进 Workspace epoch、拒绝新 admission，全部 Task 收口后撤销当前 Host authorization 并退出活动导航；
- 全局搜索覆盖 Task、用户指令、完成消息和 Output 文件名；Workspace 只作为 Task 与 New task 的路径上下文，不作为独立导航结果；工具原始日志默认不进入普通搜索；
- `en-US` 是规范产品文案和回退语言，`zh-CN` 是首个完整 locale；Host 传递 structured code 与参数，Renderer 负责本地化。

### 5.10 MCP 服务

连接器是应用级配置，独立于账号、Workspace 和当前 Task。连接器入口常驻左栏。服务只提供 Tools，传输支持 STDIO 和 Streamable HTTP，认证方式为无凭据、静态凭据或 OAuth（仅 HTTP）。协议策略 `modern_only` 和 `compat_only` 分别固定 `2026-07-28` 和 `2025-11-25`，自动协商还可使用 `2025-06-18`。legacy SSE、Resources、Prompts、Apps、Tasks 不在支持范围。

**手动添加。** 连接器页面提供 HTTP 添加表单，STDIO 服务由 Agent 接入，已有服务可在详情中管理。用户提交连接配置即授权 Host 使用该连接。HTTP 先在草稿中检测地址和认证方式，公开访问或请求头认证在最终验证通过后保存；OAuth 可先保存，再从详情登录。STDIO 使用可执行文件和参数，需要的静态凭据仅注入用户指定的环境变量；HTTP 静态凭据仅发往指定请求头。首次添加默认启用服务，工具初始均未获准。用户可以逐项选择或一次放行当前已发现的工具，后来发现的工具仍需另行授权。

**在对话里添加、列出、删除。** Agent 用 `ManageMcp` 添加、列出和删除服务。添加与删除的每次调用按 Task 的人工审批、自动审批或完全访问模式取得授权，非交互 Task 需要人工回答时停止且不执行；列出只读取连接器页面已经公开的状态，任何模式都不询问。网页内容不能授权添加或删除。添加接收名称，以及 HTTP 地址或 STDIO 的命令与参数；完整 HTTP 地址可以带 key，原样交给 Host，按敏感地址保存。请求头与环境变量的值由用户在对话里贴出时随调用交给 Host，存入该服务自己的凭据槽；未给出的值由用户在安装卡的密码框里填写，请求头可带固定前缀（如 `Bearer `）由 Host 拼接。OAuth 沿服务授权流程处理。安装卡展示实际进度和结果。首次发现的精确工具集合随成功安装放行，就绪后从下一轮 Run 起对所有 Task 生效，包括发起添加的 Task；之后新增的工具须另行选择。显式 Stop 取消未完成安装，Run 正常结束可继续安装。名称按字节完全相同匹配：同名服务上一次安装失败、被取消或没有发现工具，且传输方式相同时，再次添加修复该服务并保留其身份；同名服务已能使用、由用户手动添加或有多个时，添加被拒绝。列出返回每个服务的名称、传输方式、HTTP origin 或 STDIO 可执行文件、启用与连接状态、认证状态、诊断原因与工具数，不含密钥、带路径或 query 的地址、参数和服务端自述文本。删除按名称进行，与连接器页面的删除语义相同，名称不存在或重名时拒绝；不能执行时在该 Run 下说明。

**使用与恢复。** 服务启用意图、连接健康和已允许的工具分别显示。缺少认证、连接中或失败时，普通 Task 仍可创建。每轮 Run 开始时，Task 使用此刻已启用服务中已放行且可用的工具集合，与新建 Task 相同；进行中的 Run 不受影响。配置保存后自动应用，失败可重试。测试连接只诊断选定服务，工具刷新只读取当前目录；两者都不提交配置或授予工具权限。测试失败时说明原因和下一步，与服务行对同一原因的说法相同，观测到失败的 HTTP 状态码时一并给出；成功时给出可用的工具数，目录中有被拒的工具时同时给出无法使用的数量。测试结果不改变服务行的连接健康。停用、删除（包括 Agent 在对话里删除）或撤销工具授权从下一轮 Run 起对所有 Task 生效，进行中的 Run 可以用到结束。停用期间的编辑在重新启用时连接。删除后停止 OAuth 续期，进行中的 Run 只能使用现有 access token 至到期；停用的服务只在仍有进行中的 Run 使用它时续期。旧版未批准配置需明确批准；不可识别的配置保留供恢复，读取或隔离失败时显示实际问题。

**授权与诊断。** OAuth 同意绑定具体服务、授权服务器、资源与 scopes。取消、授权被拒和授权结果未知分别处理，可能已生效的远端操作不能自动重放。动态客户端注册结果未知时，提示再次尝试可能新建远端客户端。用户可查看授权失败的步骤、原因和状态，对需要重新授权的服务显式登录。编辑、诊断和工具选择仅显示允许公开的配置。消息收件箱只按 MetaTeam 规定的 endpoint 格式识别其设备凭据，仅向同一服务 base 发送该凭据。详见[消息收件箱合同](product-architecture.md#210-消息收件箱)。Marketplace、publisher trust、按 Task 或 Workspace 覆盖配置、多账号、远程 token 撤销与进行中 Run 的即时撤权均不在本期范围。

连接器的按钮、表单和状态见[UI 设计](ui-design.md#54-mcp-服务)，配置持久化、OAuth 事务与 Task 准入见[Product 架构](product-architecture.md#25-mcp-authority)，命令、回执和公开字段见[Bridge 合同](renderer-bridge-contract.md#mcp-服务与安装)。

### 5.11 定时任务

- `定时任务` 是与 `新建任务`、`技能` 同级的独立页面，不属于 Skill 中心、交互式 Task 或某个 Workspace 的子页面；页面不显示或选择 Workspace，每次 occurrence 直接请求新的 Automatic Workspace；
- 没有定义时，页面显示“还没有定时任务”，通过页首统一 `新建` 入口创建，不展示建议模板。定时任务使用自动工作区，不要求用户先添加或选择 Manual Workspace。已有定义时支持搜索，并按 `已启用 / 已停用` 组织，异常停用的原因在任务行内说明；仍启用但照现在不会按时运行的（未登录、绑定的是另一个账号、模型已不可用，或已过点仍在等账号或模型），也在行内说明，替代下一次运行时间，结论由 Host 发布。紧凑行显示名称、计划、下一次运行、最近结果及其真实 Task 链接，并提供编辑、暂停/恢复、立即运行和删除；
- 创建流程先填写名称和任务说明，模型及权限整合在任务输入框底部，再设置运行时间。新建仅提供单次、每天、每周、每月。单次可独立设置执行日期和时分，新建默认本机当前时间加一小时，编辑回填原定日期和时分。确认时按本机时区解析所选日期和时分，无效或已过期的时间不能保存。每周可多选星期，每月可多选月内日期，初次切换分别默认今天的星期/日期，至少保留一项。已有计划未改时间规则时保留原起点。明确修改日历规则时，以保存时刻之后下一个符合条件的日期和时间作为起点。模型可由有效起始偏好预填，必须展示最终选择；保存后固定于定义。编辑非模型字段保留原绑定；明确改选模型，或对 `execution_changed` 计划、Host 判定模型已不可用、来源已变或属于另一个账号的计划在编辑表单确认当前模型时，重新解析当前可用目标；未登录时没有可选模型，编辑保留原绑定。目标不可用时必须另选可用模型，不得静默替换或继续提交失效绑定。权限默认采用当前新任务默认值并固定保存；不提供 Workspace 或 Skill 配置，也不展示 protocol、generation 或 Unix seconds 等工程字段。
- 时间规则支持一次性绝对时间、由明确起点开始的固定秒数间隔，以及指定 IANA 时区的每日、每周多个星期、每月多个日期的日历周期；已有每小时、每年规则继续保持原语义，不在新建菜单提供。日历周期保持起始 instant 对应的本地时间；不存在的本地时刻或日期跳过（如短月的 31 日、非闰年的 2 月 29 日），重复时刻只采用较早 instant，一次唤醒仍只接纳最新到期点。Host 保存 canonical Unix time、locale-independent recurrence 与显式提交的创建时 timezone identity，编辑不改变创建时区，旧定义缺失时保留 unknown；固定间隔不得自动转成日历周期。Renderer 只负责本地化显示和结构化编辑，不用本地 timer 推进产品状态；
- 每次自动或手动触发创建一个新的真实 Task。计划定义不复用旧 Conversation、不把结果复制成第二份聊天历史，也不绕过既有 Task/Run admission；
- 同一 Scheduled Task 的上一次 Task 仍有 non-terminal Run 时，自动触发必须跳过本次；跳过不能让计划结束，单次计划的唯一一次改为等待，按 60 秒重试，那个 Task 结束后再运行。例外：上一次触发开出的 Run 正在等审批时不跳过，那一步按无人应答拒绝，本次同样按 60 秒重试、等那个 Run 结束后运行，界面显示延迟触发；在跑的是用户自己发起的 Run 时照旧跳过。手动立即运行在上一次仍在运行时照旧返回忙。不得并发重放同一计划或自动终止已有 Run。若历史中的 Task 已永久不可用，Schedule 必须把该 occurrence 收口为 `unavailable` 并继续检查其他待收口 occurrence，不能形成队头阻塞；
- 自动触发使用 `(scheduledTaskId, plannedAt)` 形成跨 Host 恢复稳定的 occurrence identity；后台 Host 延迟、休眠或重启恢复时最多接纳一个最新的到期 occurrence，过去的多个时间点不批量补跑，并在 occurrence history 中明确标记 delayed/skipped。Task 历史 writer 暂忙时，自动触发在认领前等待可写；立即运行返回暂忙，允许用户显式重试；启动时没能采用 Task 历史时，所有计划都等着：到点不认领、不记录、不停用，立即运行被拒绝，上个进程留下的认领和未确认结果也不结算，恢复或重启后有了历史再按上面的规则补最新一个；
- Scheduled Task 定义、触发游标和有界 occurrence history 由 Schedule 原子持久化，canonical `schema_version = 1` 严格保存 `ModelRef + source_generation + protocol` 和这个计划的推理强度，不保存 global selection revision。无法解码的文件（包括被 hard cut 替代的旧格式）按[数据存储规范](data-storage.md#5-读不了怎么办)先另存原文件，再原子安装空的当前 store 继续，并告诉用户；不双读，不重放旧计划；隔离或安装失败发布真实 I/O/持久化错误，不得假报成功。当前格式的普通提交、结果不确定及显式恢复继续由 Schedule owner 处理。每个计划按自身绑定验证，单个来源失效不得停止其他有效计划；偏好变化不参与 timer 或计划资格。
- 主窗口关闭使用后台/托盘形态而不是销毁 Host；后台 Host 继续 timer、Run、通知与待处理事实，托盘提供重新打开和显式退出。显式退出可以停止本机后台执行，但下次启动仍恢复定义并执行上述单次 missed-run reconciliation；
- 模型绑定只在计划到点、立即运行或用户命令点名它时判断；Models 或 Account 的变化本身不写盘、不停用计划。账号正在确认或恢复、目录还不是这次授权的时，到点等待并按 60 秒重试，不记录；未登录或当前目录属于另一个账号时计划停着，不排定时器、不记录、不通知，条件回来后只补最近一次；同一来源不再列出该模型或协议变了时跳过，记一条 `skipped/execution_changed` 并推进，计划保持启用，但跳过不能让计划结束，没有下一次的单次计划改为停住；Custom Provider 换 Key、改地址或协议、被删除后，绑定它的启用计划在该命令提交时停住。停住即 `needs_attention/execution_changed`，不消耗这一次，用户编辑换模型后恢复；旧版本按观察写下的同一状态不自动恢复。Workspace authority、容量或 shutdown gate 不再满足时，计划进入明确的 `needs_attention`，停止继续计时并保留 typed 原因；用户必须编辑并确认当前事实后才能恢复；
- Scheduled Task 定义必须固定一种可持久化、可恢复的审批模式（人工审批、自动审批、完全访问，存储键仍是 `permission_profile`，取值 `approval_required | auto_review | full_access`）；默认值后续变化不得改写既有定义，编辑生效前必须重新经过 definition admission。编辑 paused 定义只更新未来执行内容，不得静默重新启用；
- 只有触发记录开出的 Run（定时或立即运行）算无人值守；用户在同一 Task 里自己发起的 Run 按交互式处理，等待没有期限。无人值守的 Run 遇到 MetaWork 规则和记住的授权都定不了的请求时：自动审批模式先交给审核，审核允许就放行，审核拒绝或拿不准都转给人；需要人时通知「任务正在等待你的确认」并等待，最长 2 小时或到本计划下一次触发，以先到者为准，审核期间不计时，计时按墙钟（睡眠也算）。用户随时可以在卡片上回答，卡片写明截止时间。没人回答时，这一步以「无人应答」结束：AgentCore 按「没有人可问、不是用户的决定」的原文拒绝，Run 继续；审批历史记 `unanswered`，触发记录显示「已完成 · 有步骤未获批准」并按此通知，定义不进入 `needs_attention`。这个 Run 的提示里写明审批可能没人回答、被拒的步骤不要重试或绕开、最终回复列出没做成的步骤。App 退出时仍在等待的 Run 记 `interrupted`，不写 `unanswered`，下次启动不补。旧版本因权限停止留下的 `permission_required` 记录照旧解码和显示；
- Scheduled Task 和 occurrence 不保存 credential、Authorization header、OAuth URL 或 AgentCore handle；计划标题和 Text instruction 进入产品 projection 前执行与 Task history 相同的有界复制和 credential 清洗；
- 每次 occurrence 必须由 Product Control 按定义自身的 `ModelRef + source_generation + protocol`、当前来源授权与目录 membership 精确解析；起始偏好及其 revision 不参与校验，编辑并发由 item epoch 保护。Product Control 的进程内 generation 可以在冷启动后变化；只要 source authority 未变，该变化不得单独使 Scheduled Task 进入 `needs_attention`。Metask 的 source authority 是账号，token 续期、应用重启和再次登录同一账号都不改变它。Catalog 或 execution authority 尚未就绪属于瞬态 admission 事实：到点按 60 秒等待重试，不推进游标，不得持久化为 definition failure。当 Metask 是定义引用的 provider 时，Account 退出或切到另一个账号使计划停着，回到绑定的账号后自动恢复并只补最近一次；custom provider 不受 Account 状态影响，已创建 Task/Run 也不被追溯撤销；
- occurrence 完成、失败、跳过或等待用户时进入有界历史，并在应用不在前台时发出系统通知；因模型不在而连续跳过的只在第一次通知，中间运行过一次则重新计；历史 Task 已永久不可用时只把 occurrence 收口为 `unavailable`，不得发送误导性的 Task 失败通知。通知点击只定位真实 Task/请求，不携带 secret 或建立第二状态面；通知不可用不得改变 Run terminal cause；
- AgentCore 只执行经 Product 接纳的单次 Run，不拥有 cron、时钟、timer、OS wake 或 Scheduled Task persistence。
- **在对话里管理。** Agent 用 `ManageScheduledTasks` 列出、创建、修改和删除定时任务，与定时任务页走同一套 Product 入口和校验。修改是改标题、指令、时间规则中的几项，或者暂停、恢复，二者不在同一次调用里。列出直接回答，不询问；创建、修改、删除每次都按 Task 的审批模式取得授权，不提供「记住」，网页内容不能授权。新计划用这一轮的模型和推理强度，审批模式取这一轮开始时与当前 Task 模式中较窄的一个；修改不改模型、推理强度和审批模式。审批模式比这个上限宽的计划，在对话里只能暂停或删除，改内容和恢复要到定时任务页。修改和删除按列出时的版本提交：计划在此之后被页面或别的调用改过，就拒绝并请模型重新列出。日期和时刻按系统时区解释，用户点名别的时区时按那个时区；系统时区无法确定时请用户指定。每次触发仍在新的 Automatic Workspace 里运行，看不到当前项目和对话。定时任务自己触发的 Run 不能管理定时任务：会询问的模式下按 MetaWork 硬限制直接拒绝，完全访问下工具答「不可用」。审批卡显示这次调用涉及的完整定义，修改显示改前和改后，删除写明删的是哪一条；工具卡显示 Host 的结果，并能打开定时任务页。加入这个工具改变了每个 Session 的工具清单，所以首次恢复此前的 checkpoint 时，Core 会话授权会失效一次，和 Host 固定规则变化时一样。

### 5.12 消息收件箱

- 消息来自 MetaTeam。收件箱复用已安装并启用的 MetaTeam 连接的设备授权，由 Host 读取 MetaTeam 开放接口，不单独登录，也不另配 key。设备 key 只留在 Host，不进入界面、日志或任何持久化。可以回复会话、给成员发起新会话。不发给整个项目，不在消息里带任务，也不上传或分享文件。
- 没有可用的 MetaTeam 连接时（未安装、已停用、已删除，或连接地址不是 MetaTeam 公布的格式），一级导航隐藏「消息」，已打开的消息页返回工作台。连接被替换后按新连接重新确认身份；同一 MetaTeam 服务的同一账号在同一组织里看到的是同一份本机历史，换账号或换组织后看到对应的另一份，其他的留在本机。
- 读取消息不会把它标为已读，看到才算：会话页显示在前台、窗口可见时，用户看到的消息在片刻后标为已读。一条消息有一半在可见区域内、占了可见区域的一半，或它的底边在可见区域内，就算看到；标到本次打开期间看到的最靠后一条为止，往上翻不会撤回。只有看到的消息里有收到的未读，或 MetaTeam 仍把这个会话记为未读时才标；同步、打开会话、应用在后台或窗口不可见时都不标。刚发出、还在等同步带回的消息不算看到。导航角标和每个会话的未读数以 MetaTeam 给出的数字为准。Host 把收到和发出的消息同步到本机，消息页的会话列表和会话内容都从本机读取。应用运行期间，Host 与 MetaTeam 保持一条长连接，在前台和后台都保持：别人发来的、自己在别处发出的消息，以及在别处的已读和对方的已读回执，经它提示后随即同步。应用在后台时只更新导航角标和会话列表，不弹系统通知，也不标已读。长连接断开后依次等 1、2、5、10、30 秒重连，此后每 30 秒一次；MetaTeam 拒绝设备 key 时不再重连，直到用户重试。在 MetaTeam 切换组织后，收件箱随即换到新组织的身份。没有长连接期间，应用在前台时每 10 秒同步一次，应用在后台时不同步。回到前台时，若距上次同步已满 15 秒，立即同步。第一次同步只取最近 500 条；更早的消息在会话里往前翻、或会话列表往下加载时再取。消息页列出组织成员、当前未读联系人和本机已有会话。会话按成员归组、按最新消息排序，显示最新消息摘要和未读数；列表滚到底时继续加载更早的会话，本机没有时向 MetaTeam 往前取一页。打开会话后显示与该成员的消息，可以往前翻页；会话开着时，同步带来的新消息、编辑和已读回执会自动出现。自己发给自己的消息（包括同一账号的 agent 之间互发，以及包含自己的群发）归入「我自己」会话。本次打开会话期间第一次出现时还是未读的收到消息标「新」，保留到离开这个会话为止；由 agent 发出的注明是哪个 agent；自己发出的消息显示每个收件人是否已读，群发列出全部收件人。只有未读、还没有消息摘要的会话行显示最近一条未读的时间。解析不了的消息显示为一行固定文案，不带内容：「1 条消息无法显示」；含设备凭据的显示「1 条消息含设备凭据，已隐藏」。消息关联的 id 可能是任务、分享的文件或项目，点开时读取详情：任务显示进度、状态、负责人、创建人、最近进展、最近的进展记录和子任务；文件显示名称、大小、类型、分类、位置、上传人和时间，小的文本文件附内容预览，可以下载；项目显示信息、按分类计数的文件和文件列表。子任务和项目里的文件可以继续点开，并能返回。下载由 Host 读取当次有效的下载地址并在系统浏览器中打开，界面拿不到这个地址。打开某个会话、任务或文件失败（无权查看、找不到或暂时读不了）只在原处提示，不改变收件箱的连接状态和未读数。
- 会话底部有回复框，发给该会话的成员；「我自己」会话发给自己。Enter 发送，Shift+Enter 换行，正在输入法组字时不发送。消息发出前不能重复提交，同一时间只发一条。发出后立即显示在会话里，随后的同步把它存进本机。发送失败时保留内容并说明原因：没有收到 MetaTeam 的答复或服务出错时可以重试，重试与原请求是同一个请求，MetaTeam 至多接受一次；MetaTeam 拒绝时（参数不对、无权、找不到收件人），它对同一个请求会一直给出同样的答复，所以不提供原样重试，修改内容后再发就是一条新消息。发送失败只影响这一条消息，不改变收件箱的连接状态。
- 打开消息页时读取一次可收信的其他在职成员，可以按名称或用户名搜索。本人仅在有自发消息或其未读记录时以「我自己」会话出现。已有消息的成员排在前面，其余成员按名称排序。选中成员即在阅读区查看历史、编写和发送消息。打开空会话不产生消息摘要，首次收发消息后按最近活动排序。
- MetaTeam 拒绝授权时（授权失效，或设备尚未确认），收件箱提示重新接入或确认设备，并提供重试；同步暂停，直到连接变化或用户重试。暂时无法读取时，保留本机已有的内容并注明最近一次同步的时间，按退避间隔重试，并提供重试和请求详情。本机消息库只能存在内存里时提示「本次运行的消息不会保存在本机」，磁盘满时提示「本机磁盘已满，消息暂停同步」，连内存库都不可用时提示「本机消息库不可用」；这些都不算连接问题。

已验证的消息任务可关联已有工作会话，也可以在工作台打开独立草稿，手动选择目录并发送后才创建会话。同一任务的多条消息共享会话关联，消息原文由用户选择带入，作为引用随第一条消息发送，和用户自己写的话分开。继续已有会话只打开该会话，用户可以显式选择默认会话或解除关联。切换账号隔离这些关系。

## 6. 非功能需求

### 安全

- Renderer 是随 MetaWork 桌面应用一同构建、签名和发布的可信 UI 组件，精确定位以[高层架构](architecture.md#31-renderer)为准；Bridge payload 仍必须严格解码，Host 仍负责 Product authority、陈旧状态、归属、容量与生命周期校验；
- Renderer 可以消费 `app.zon` 已开放的 Native SDK WebView UI/input surface，并按具体领域合同短暂转交用户明确选择的本地输入，但不因此取得通用任意文件、进程或 OS action 能力；
- Host 命令默认拒绝，只开放白名单；
- 校验来源、payload、Workspace、Task/Run 归属和权限；
- production 执行配置只由 Models 的 Metask provider 或 custom source registry 解析，并经主线程一致性提交链安装到 Product Control；禁止环境默认值、Renderer 临时字段或 Bridge payload 直接注入 Run。Renderer 可以通过 Custom Provider typed mutation提交 protocol、Base URL 与一次性 API Key，但 Models 必须重新校验、写入 registry/vault，并只从已提交 authority 生成执行配置；
- 除用户显式填写的 Custom Provider API Key 与 MCP static/client secret 可以短暂存在于本地 Renderer password form 和各自专用 typed Bridge command 外，API credential 不得进入 Renderer 或 Bridge；任何 API credential 都不得进入日志、事件、view snapshot、response、产品历史或持久化 metadata；
- 例外：用户要求在对话里添加 MCP 服务时，模型交给 `ManageMcp` 的带 key 的完整 HTTP 地址，以及用户已贴在对话里的请求头与环境变量值，随这次工具调用进入对话、工具记录、审批卡片与 checkpoint，暴露范围与用户原消息相同；Host 收下后只存入系统凭据库，不写进日志、公开投影或持久化 metadata；
- Host 接收后的 OAuth token、PKCE verifier、authorization code、完整 API Key 和 Authorization header 必须进入对应单 owner secret buffer；除调用期 Renderer/Bridge 用户输入凭据的 byte view 无法承诺原地清零外，所有 owned copy 在失败、取消、过期 completion、replacement 和 shutdown 路径都先不可消除地清零再释放；
- Host 必须在形成产品 projection 前移除已知 Host-held credential 和 schema 标记的 secret 字段，并对命令与工具输出设置明确上限和 truncation 状态；不得把秘密过滤责任推给 Renderer；
- 文件访问、进程启动和高风险工具最终必须经过能力控制；
- 不向 Renderer 暴露通用任意执行或任意文件接口。

### 可靠性

- 高频事件不能造成无限内存增长；
- 控制事件、工具结果和审批不能静默丢失；
- 单个 Task 的事件不得串入其他 Task；
- Task close 和 Application shutdown 必须等待 Run 与 callback 安全退出；
- 进程模型必须通过故障注入和恢复数据选择。

### 性能

- 文本流应保持可感知的实时性；
- 高频增量允许批量合并，但不得破坏最终内容；
- 大型工具结果应通过有界对象或文件引用展示，避免无限制穿过 WebView Bridge；
- 多 Task 运行时 UI 应保持响应；
- executor、事件泵和 Bridge 必须同时设置 count、byte 和时间边界。

### 平台

- macOS 是当前优先真实验证平台；
- [macOS 分发](macos-distribution.md)默认从两个固定 canonical AgentCore target store 依次生成 arm64 与 x64 DMG，也允许显式只构建其中一个；发布架构不能由上一次 stage 的隐式状态决定，两份 target-specific 产物独立锁定和验证，当前不建立 Universal 包；
- macOS 真实 Account 本地开发必须使用 [macOS 分发](macos-distribution.md#本地签名非分发)定义的 Apple 签发、带稳定 `TeamIdentifier` 的 `Apple Development` identity；自签名或 ad-hoc 签名不能作为 Keychain 跨构建授权稳定性的验收结果；
- Windows development baseline 已完成独立 artifact、Native SDK、Bridge、AgentCore 和桌面自动化验证，不能用 macOS 结果替代；
- [Windows 分发](windows-distribution.md)已提供按当前用户安装的 NSIS 单文件 EXE 安装包，支持显式 Authenticode 签名，并有静默安装和卸载的验收路径。MSI、交互式 Windows 10/11 和完整安全矩阵仍是后续分发交付。
- Linux 是后续目标平台；当前 bundle target-policy 和系统链接输入按 target 隔离，但不宣称已完成 Linux 构建或验收；
- 对进入验证范围的平台形成可复现的开发构建与可运行产物路径；进入分发阶段后再要求可分发包路径。

## 7. 当前交付层级

### 7.1 当前同步执行 baseline

当前核心执行路径为：

```text
Automatic Workspace 或经原生 picker 授权的 Manual Workspace → Task（持有内部 Agent Session）→ 用户输入 → 同步 Agent Run
→ 文本流 → Agent-owned 固定工具集合 → 当前 `approval_required` compatibility permission
→ 工具结果 → 最终回复 → 取消/关闭 → Renderer reload 视图重建
```

它不包含执行进程崩溃后的 in-flight Run 恢复、async suspend/resume、strict Workspace security 或用户自定义 Host tools。正常 Application 重启后的 finalized Conversation attachment 恢复按现有 checkpoint 合同独立提供，不扩大上述边界。

### 7.2 Account 与 Custom Provider 集成 baseline

当前在同步执行路径之前提供：

```text
Metask 登录或配置用户 Provider → Host 后台恢复/验证 API、credential 与模型
→ 用户确认完整模型目标 → Task-owned ExecutionConfig
→ 进入主界面 → 选择 Workspace / 编辑 New task 草稿
→ Composer 确认模型 → Task admission → 当前同步执行 baseline
```

Metask C1 OAuth/login 的 authority、client、scope 与动态 loopback callback 以 [Account 架构](account-architecture.md#5-metask-oauth-与-identity-合同)为唯一合同；Models-owned C2 catalog使用已通过 production复核的无 Profile-ID通用路径。Account先提交 token rotation，再严格验证 `/api/oauth/userinfo` 并提交以 `sub` 为 principal 的 identity；Application随后以 authorization lease启动独立 Models continuation，C2失败不得抹除已完成登录。用户连接使用 Models-owned typed protocol/endpoint/credential流程，不依赖 OAuth，但必须通过 [Completion 架构](completion-architecture.md)定义的 Agent-owned one-shot test。Product Control 的新 Task admission 按显式目标与当前来源 authority 校验，具体合同见 [Product 架构](product-architecture.md#22-workspace-与-task-admission)；不能把仅有 authenticated identity、起始偏好或未验证连接误报成已经可以执行。

### 7.3 Fault-domain 结论

事件泵数据、生命周期压力测试和同进程/最小 Worker fault-domain spike 已完成。结论是选择单 AgentCore 执行进程作为正式故障域，它现在是所有构建的默认拓扑（见[高层架构](architecture.md#5-部署状态与故障域)）；跨进程 in-flight Run 恢复和危险工具重放策略不属于当前交付。

### 7.4 Windows baseline

Windows 支持 x86_64 与 arm64，统一使用 [AgentCore ABI 合同](agentcore-abi-v1.md)定义的 MSVC 消费目标。exact artifact identity 以对应 target repository lock 为准；target availability、Native Debug/Release、真实 AgentCore vertical、干净退出与分发证据以[验证规范](validation.md)为准。精确 bundle、Renderer 与 MetaWork 平台无关测试通过不能替代这些平台证据。

### 7.5 后续产品能力

`PermissionProfile` 的 Task-create owner、same-profile fresh/restore、Run provenance 与 Scheduled noninteractive，以及 typed File Changes 审查和明确成果交付记录的持久化、恢复与呈现已进入当前产品；成果检查，以及工作区文件的默认应用打开、打开文件夹、复制路径与另存，按当前授权和文件校验开放；另存保存文件的当前内容，只在系统对话框选择目标，提交后按实际结果呈现。“在对话中引用”把工作区文件或先前上传的原件加入同一 Task 的附件草稿。用户手动发送后，工作区文件以原文件的绝对路径交给模型，不复制，上传文件使用选定消息的原件；图片另附选择时的快照作为视觉输入；实际修改仍沿既有 Agent、权限与 Skill 路径验收。async pending、更完整的跨重启 execution rebind、strict Workspace security、用户自定义 Host tools、plan progress/approval、custom UI、远程 artifact 发布、自动安装更新和 Linux 接入均未进入当前产品，不能反向伪装成已具备。

具体验证矩阵见 [当前验证规范](validation.md)。

## 8. 待细化的产品问题

- Task 导出格式、敏感信息清理和重新导入语义；
- 多 Agent、子 Agent 和任务图在 UI 中的呈现；
- TerminalTool 是否进入后续正式产品范围。

## 按需安装的 Office Python 组件

应用管理四个目标各自锁定的 CPython 解释器与文档库，无需用户安装系统 Python、配置 PATH 或提权。组件独立于应用安装包发布。[发布流程](release.md#office-python-组件)

组件没有设置页入口，唯一入口是任务内的首次创作确认：
- 模型用 Python 脚本处理文件（读取分析、创建、编辑、计算）前，调用 `LoadPythonRuntime` 查询组件。就绪时得到解释器的绝对路径和组件版本；未就绪时得到组件状态，然后停下，由用户在卡片上决定。
- 未就绪且这一轮有人可以回答时，发起查询的那一轮下方出现 Office 卡片，说明组件版本、Python 版本、下载量和安装后占用。所有审批模式下都要用户点「下载」才开始下载，模型的工具调用本身从不下载。下载或安装中可以取消；失败或损坏时说明原因，可以重试或修复。组件未安装、也没有在下载时，用户可以选「暂不下载」；之后这一轮再查询时，模型得到「用户已拒绝」。卡片不提供重装，也没有组件管理页；应用没有组件安装器时卡片不提供任何组件操作。
- 组件就绪后卡片提供「继续」：按界面语言提交一句固定的用户消息（中文「我已同意下载 Office 组件，请继续完成 Office 任务。」，英文「I approved the Office component download. Continue the Office task.」），Task 把它当作普通输入，开始新的一轮。同一个请求只能继续一次，连点只进一条消息。这句消息要过和输入框发消息同样的接纳条件；接纳不了时「继续」不可点，卡片显示输入框同样的原因。
- 请求随发起的那一轮：这一轮被停止、取消、中断或失败，卡片消失。用户发了新消息（包括并进当前这一轮的消息）、归档或删除 Task 后请求作废，之后取消归档、消息发送失败都不会让卡片回来。请求只在内存里，应用重启后卡片不再出现，用户再提一次需求即可。
- 定时任务的一轮无人回答：组件未就绪时工具直接返回「无人值守」，不出卡片，由模型在回复里说明。未处理的 Office 请求不计入导航的「等你确认」。
