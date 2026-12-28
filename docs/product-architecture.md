# MetaWork Product 架构

本文定义 Product 内部 owner、跨 owner 与跨 aggregate 事务、并发、生命周期、持久化和恢复、Product-owned 稳定交换 artifact，以及 Product Control 与相邻 Agent 执行边界的协作。它不定义用户可观察产品行为、Account 内部状态机、Renderer Bridge wire、AgentCore ABI、源码 leaf graph 或当前验证状态；这些内容分别以[产品需求](requirements.md)、[Account 架构](account-architecture.md)、[Renderer Bridge 合同](renderer-bridge-contract.md)、[AgentCore 集成契约](agentcore-integration.md)、[工程结构与所有权](project-structure.md)和[验证规范](validation.md)为准。顶层进程、故障域和安全边界见[高层架构](architecture.md)。

## 1. Owner 与事务模型

Product 由两个 named owner 组成，跨 owner 用例由对应的 Application coordinator 编排：

- Account 只拥有 Metask OAuth identity、access/refresh credential、authorization generation 及其内部事务与恢复；
- Product Control 拥有 Models aggregate、执行 generation 分配、Task-owned binding、实际 credential 的 Schedule scrub、Workspace、Task、Skill、MCP、共享 Executor、跨 aggregate admission、canonical projection、revision、历史与关闭顺序；Models 拥有模型来源（内置 Metask 来源的身份与目录、用户的 Custom Provider 及其 Key）、起始偏好，以及把明确目标解析成候选，以及每个模型的声明（协议与端点、接收哪些输入、上下文与输出上限、生图、生视频与生音频用途）及其含义：声明支持、声明不支持、或不知道，Metask 只有明确为 true 才算支持；目录何时更新、失败怎样重试、什么变化让人看见，是 Models 的 policy。Metask 凭据归 Account，Models 只在解析时经端口取当次凭据，不保存。Models 不持有进程级 active default execution。

Agent 位于 Product 之外，拥有 MetaWork 对 AgentCore Runtime、Session、Conversation、callback、event pump 与 terminal execution fact 的集成生命周期。Product Control 只调用 Agent 的公共执行能力，不管理 Agent Runtime 生命周期、不读取其内部状态，也不借 Agent 获取通用 I/O。Application 创建和关闭 Agent、安排主线程 wake，并协调 Account 与 Product Control；它不持有领域运行状态，也不独立决定这些 owner 的 policy。

Application 必须分别组装 Account coordinator 与 Models coordinator。前者编排 Account Runtime terminal commit，并拥有授权查询、当次 credential 的唯一出口与已接纳执行的换凭据交付。后者是 Models 的效应执行者：发目录请求（一份当次凭据、一个线程）、按 Models 给的时刻排定时器、转交前台切换与 Account 的授权发布，并把 Account 的当次凭据出口适配成 Models 的凭据端口，另外绑定 credential vault、Agent-owned model probe 与 Models 管理生命周期；它只用授权发布、当次凭据与 401 上报（`UnauthorizedReport`：只说某一代凭据被网关拒绝，怎么处理由 Account 判断）这三个 Account 出口，不读 Account 内部状态，不把 Models 结果写回 Account，也不决定何时请求、是否重试、结果是否可见。Account commit 后，Application 先把 Account fact 交给 Product Control，再交付换凭据，再把授权状态交给 Models coordinator，最后重排定时任务并发布；这个跨 owner 顺序只在此处定义。用户在桌面 Renderer 中显式填写的 Custom Provider API Key 只经专用 create/replace typed command 调用期转交 Models credential mutation；Bridge 不保留副本，Models 立即将其写入 credential vault，canonical metadata、projection、result、event、日志和历史均不得包含该值。Models 来源提交、实际 credential 的 Schedule scrub 和 Task-owned execution 安装属于 Product Control 内部事务，不得由 Application coordinator 重新拼装。

Models、Workspace、Task、Schedule、Skill、MCP、Attachment、Inbox、Office 组件与记忆是 Product Control 持有的 aggregate，不形成新的顶层 Product owner。权限评审与用户指令没有自己的状态：评审的状态与接纳归 Task，评审调用（`src/product/permission/review.zig`）与指令文件的路径规则和读取（`src/product/instructions/`）是 Product Control 调用的无状态模块，各自拥有自己的规则。各 aggregate 独占自身状态机、局部事务与持久化 policy；Product Control 只拥有必须同时观察多个 aggregate、execution、publication 或生命周期事实的不变量。组合层——Product Control 与 Application coordinator——都不能吸收局部 policy；coordinator 只执行 aggregate 给出的 effect（线程、定时器、HTTP、平台信号）。

Product 事务只使用三种机制：

1. **aggregate-local transaction**：对应 aggregate 完成 candidate、effect、typed outcome 与 committed install；
2. **cross-owner handoff**：Application coordinator 在主线程按已定义顺序转移线性所有权，任何 payload 只在明确的 take、install 与 commit 点移动一次；
3. **asynchronous reconciliation**：worker 只持 owned payload、窄 effect capability 和不可变或 atomic facts，完成回到主线程后按完整 authority token 重新校验，stale 结果只销毁、不安装、不自动重放。

Product 不建立统一事务引擎、通用 command bus 或 Product event bus。跨边界 capability 必须按用例裁剪，不得暴露完整 Runtime、内部 aggregate、可变状态指针或 raw getter；其具体语言表示和 leaf module 由代码与 build graph 决定。

### 1.1 Task 与 Product Control 之间的协议

四条通则：

1. **事实与判断归 owner。** 一件事由谁的状态决定，就由谁判断；需要别的 owner 的事实时，Product Control 按值交进来，判断仍在 owner 内完成。
2. **结果只陈述事实。** 外部作业的结果类型只含该事实 owner 的词汇（例如 Account 的 `authorization_wait(epoch)`），不含 Task 的等待原因、失败原因或处置；Product Control 因此不能替 aggregate 说「等」或「败」。
3. **等待必须有唤醒。** 每个等待原因在 owner 的穷举表里登记唤醒来源（Task 的是 `src/product/task/policy.zig`）；只能靠「做点什么」结束的等待，由等待者或被等事实的 owner 把这件事作为作业提出来。
4. **持久化分两层。** 写什么、多严格由事实的 owner 决定；何时写、怎样合并、结果未知后怎样回读由历史写入器决定（§4.1）。

协议的类型在 `src/product/task/protocol.zig`，不 import Product Control、Agent Runtime 或任何 Runtime。Task 的入口只有 `unitsWithWork`（所有未结束的单元，含在等的）、`step` 与 `settle`：

- `step(task_id, facts, leaves)` 返回 `idle`（本轮无可做）、`progressed`（Task 自己完成了一次转换）或 `need`（需要外部作业；单元等在 ticket 上，不借出任何指针）。单元有 `input`、`continuation`、`approval`、`model_intent`、`recovery`、`deletion`、`credential_retirement`、`initial_catalog`。
- `Work` 是封闭集合：`prepare_skills`、`prepare_mcp_reference`、`resolve_binding`、`gather_run_resources`、`gather_restore_inputs`、`persist`、`commit_removal`、`commit_deletion_mark`、`retire_credential`、`prepare_initial_catalog`；每个 `Work` 一个只含事实的 `Outcome`。
- `settle(ticket, outcome, leaves)` 是 Product Control 执行的需求唯一的交回入口，返回 `Settled{ changes, effects }`：`changes` 报告 durable 变化，`effects` 是封闭的叶子 effect 集合（安装或丢弃 MCP 引用、目录装入后的投影字节、提交或释放 Run 资源、立即提交历史、Task 已移除、删除 Task 存储、凭据已退休等），由 Product Control 在 `settle` 返回后执行，不回到 Task。`Ticket` 带 Task、单元、binding epoch 与序号；任何一项变了，`settle` 只释放资源、不转换状态。
- `TaskFacts` 在每次 `step` 前由 Product Control 为这一个 Task 按值计算：Workspace、绑定、历史、MCP 应用、目录、移除、评审与初始目录等事实。投影用同一份事实，所以「界面上能不能发」与「命令能不能接」是同一条规则。处置在 Task 的纯表里（`policy.zig` 的 `dispose`，对封闭结果穷举）。

需求与 Task 自己的动作这样划界：执行需求时 Product Control 只做**不改 Task 状态**的外部作业，并把结果作为 owned 事实交回；开 Run、开始恢复、让出 Session、向当前 Run 追加输入、续期凭据、装入目录等改 Task 自己状态的动作，由 Task 在 `step`/`settle` 中用它持有的叶子能力完成。Task 自己发起的作业（Run worker、恢复作业、关闭 worker、审批 checkpoint 作业）不是需求，完成由 Task 在 `step` 里收。

驱动在 `src/product/control/task_driver.zig`。每个驱动 pass 标为 `// guard: reentry-root`，入口有一个深度标志的绊线（Zig 不能静态检查经函数指针的调用，它只是最后一道检查，不是机制）；一个 Task 在一次 pass 内最多走 `Limits.max_task_steps_per_pass` 步，预算用完本身就请求下一次唤醒。要等后台作业的需求（确认提交与回读）返回 `persist = queued`，作业完成由 notifier 唤醒，驱动再把结果 `settle` 回去。执行表的函数标为 `// guard: exec-table`，只经不透明句柄（`exec_resources.zig`）调用其他 owner、写入器、执行器与 Task 的 `*const` 查询，拿不到 Task 的 Port，也到不了 `step`、`settle`、驱动、生命周期同步或 Bridge 命令入口。

另一个 owner 在**自己的转换途中**调进 Product Control 时，Product Control 只登记请求并唤醒，不当场执行跨 aggregate 事务；Application 主循环的 coordinator 排空与 Bridge 命令是顶层入口，不在此列。Schedule 的启动按此分两段：Schedule 的 claim 返回后，同一个顶层调用里再建 Task、开 Run，并把结果交回 `settleLaunch`（§2.3）。

Product Control 持有的 Task Port 由 `src/product/control/ownership.zig` 的 `task_port` 逐个列出，分为命令、`*const` 查询、协议入口与迁移余项（尚未归入前三类、逐个登记的方法）；Task 交给 Product Control 的回调标为 `// guard: owner-callback`。`scripts/product-ownership.test.mjs` 按语法与类型检查这些规则：Port 清单、Task 内部类型不外泄、回调与能力结构清单、执行表的可达性、Product Control 读取 aggregate 私有字段的行、Product Control 字段的类别登记、结果类型的词汇来源与重入根。

### 1.2 Product Control 的职责

Product Control 拥有：

- **命令入口**：校验请求形状（长度、是否含已知凭据等），交给 owner，调用驱动，提交，发布 revision；入口不做领域判断。
- **驱动与执行表**（§1.1）。
- **跨 aggregate 不变量**：Task↔Workspace 授权与文件身份解析、Workspace↔Skill 身份绑定、安全代次与已知凭据集合、canonical 投影、revision 与快照读取、执行 generation 分配、关闭顺序、各执行 lane（Run、审批、预览、附件、文件变更、权限评审）、Renderer 订阅的发布状态，以及消息交接事务（Inbox 已验证的 MetaTeam 任务 → 本地 Task）。
- **历史写入器**（§4.1）：它是 Product Control 内的执行组件，不是 aggregate。
- **上限**：`src/product/control/limits.zig` 的 `Limits`、Session 的 durable 预算、恢复接纳的上限与内部快照的字节预算。

Product Control 不得：在 `Runtime` 上散放 aggregate 的状态（每个字段在 `ownership.zig` 登记类别）；决定 aggregate 的状态转换、等待、失败或重试；把错误映射成 aggregate 的原因词汇；替 aggregate 选择持久化严格度；比较 aggregate 的内部事实；在别的 owner 的回调里当场执行跨 aggregate 事务，或替 aggregate 执行改它自己状态的动作。这些不变量留在 Product Control 而不另建 owner，是因为它们必须同时观察多个 aggregate、执行或发布事实，只在主线程、只在 Product 内部成立。

## 2. 跨边界事务

### 2.1 Models aggregate 与 Account handoff

Account 和 Product Control 是同级 owner，彼此不导入对方 Runtime。Models 是 Product Control 持有的 aggregate，不是第三个顶层 owner；它发布不依赖 Account、Application、Bridge、Agent 或消费方的纯值合同：模型身份 `ModelRef`、协议、Models command/view、已解析候选（不含 Product 代次）与线性 owned 执行配置（含 Product 代次）；具体类型名由代码决定。Task 与 Schedule 只能消费这份纯合同，不能导入 Models runtime/root/ports；Account 不消费 Models 的任何 module，也不定义或转发模型类型。

Metask provider 的运行时数据流为：

```text
Account publishes its authorization
→ Models follows the account and decides when to ask
→ Models coordinator loads `/v1/models` with one credential of that moment
→ Models accepts the content by request id and account (no token kept)

explicit Task/Schedule target
→ Models resolves it, reading the credential of that moment through its port
→ Product Control installs one owned execution
→ Agent Session consumption
```

Metask 模型的当前负载来自 `/v1/model-load`，消耗倍率来自 `/api/models/ratios`，同样由 Models coordinator 用当时的一份 credential 读取，解析和大小限制与目录相同。它们只在 Renderer 请求时读取，彼此独立，每一项同一时间只有一个请求，期间再来的读取等同一个结果；登录身份变化时在途的读取立即作废。结果直接回答请求，不进入 Models 状态、`ModelsView`、`models.json` 或历史，也不参与解析和准入。

Models 可以独立于全局默认值，按精确 `ModelRef` 与预期 source/catalog generation 解析完整 owned execution candidate。protocol 与 endpoint 只取目标来源的声明，Custom Provider 还必须有当前 source generation 的 readiness proof；来源、目录、模型或 credential 不可用时明确失败，不回退到默认值。解析不修改起始偏好或 Task 意图，已交付 candidate 不受后续目录或 credential 状态变更改写。Task 等消费者的操作资格与安装事务仍由 Product Control 所有。

Custom Provider execution 的数据流为：

```text
Renderer password form → typed Bridge create/replace → Models credential mutation
→ Models credential vault + source registry
→ explicit Task/Schedule target resolves one owned execution candidate
→ Agent Session consumption
```

两条来源最终都必须形成同一份显式 protocol、endpoint、model、credential、source generation 与 Product binding generation。Models 解析 source 时产生不含 Product generation 的 `OwnedSourceCandidate`；只有 Product Control 可以分配 binding generation 并将其转成 `ExecutionConfig`。Metask source id 固定为 `metask`；Models 按目标模型 `capabilities.endpoints` 中明确 `supported = true` 的端点选择 protocol，固定优先级为 `messages → anthropic_messages`、`responses → openai_responses`、`chat_completions → openai_chat_completions`。缺失、null、false 或只有 status 声明的端点不参与选择；端点内部 input/output 不作为第二套能力判定。所选 protocol 分别绑定固定的 `https://www.metask-ai.com/v1/messages`、`/v1/responses`、`/v1/chat/completions` URL；不按模型名猜测、不因执行失败自动换协议重发。目录请求与执行解析各自在发出或解析的那一刻取当次 OAuth 凭据；Custom Provider source id 为稳定 Provider id。`ModelRef = source_id + model_id` 是模型身份，display name 永远不是 identity。source generation、selection revision、catalog generation、provider revision、Account 凭据代次与 Product binding generation是不同轴，不能互相替代或假设有序。

同一 Metask catalog 请求和有界解析同时分类对话、生图、生视频与生音频，共享目录 owner、快照和刷新生命周期。对话候选排除明确支持 `images_generations`、`videos` 或 `audio_generations` 的成员。生图、生视频和生音频分别要求对应 `capabilities.endpoints` 条目显式 `supported == true`，同一模型可以具备多种生成资格并计为一个目录成员。缺失、null、false、名称、旧 alias 或 `output` 都不能补授资格。生成候选无需对话 protocol，各用途共用总量上限和严格已知字段校验。Renderer 只取得对话候选；目录声明表示服务能力。

Task attachment 和后台消费者各自持有所需 owned copy；Session、恢复、测试和标题使用已解析完整配置，不按厂商、名称或 source id 猜测 protocol。Task model intent 可保存无 secret source id；credential locator 不进入历史。

Custom Provider 使用显式的 `openai_responses | openai_chat_completions | anthropic_messages | gemini_native` protocol。前三者要求 endpoint path 分别以 `/responses`、`/chat/completions`、`/v1/messages` 结尾，从而保留官方 API 所需的版本或产品前缀；Gemini Native 使用由消费者追加 model 与 operation path 的 base URL。自定义表单对前三种协议直接接收并提交完整 endpoint，不自动补路径；Renderer 仅按 URL path 的明确协议后缀确定待提交的 protocol，无效地址阻止提交，有效服务根地址只提供 Gemini Native 明确确认；Host 仍独立校验声明与路径，不按厂商、域名或失败请求猜测与切换；Gemini Native 则明确接收服务根地址，由执行消费者生成模型路径；内置厂商模板直接提供已复核的官方 endpoint。Host 仍独立规范化并严格校验 scheme、host、path、长度和控制字符，Renderer 不能绕过该校验或把 query credential 注入 Run。当前不做 model discovery；Models 原子管理有界的 custom model definition 集合。新建 Provider 可以在 credential 已安全保存后以空集合处于 `configuring`，不能解析、测试或成为默认来源；create 可以携带首个模型；Models 在 credential effect 前校验完整 Provider 与模型输入，并在同一最终 metadata candidate 中持久化两者，不暴露只完成一半的配置。未携带模型的公开 create 仍允许空集合，后续模型由 add mutation 加入；删除最后一个模型时移除该来源，保留可能已失效的起始偏好身份，在同一 metadata candidate 中持久排队凭据删除，由既有 credential cleanup 收口；不会重新保留为空 Provider。创建不建立 readiness 或默认选择。桌面每次添加模型都创建独立来源及独立 credential slot，不复用已有 Provider；厂商预设 identity 与 protocol/endpoint 不是来源唯一键，同一厂商或 endpoint 的多份配置按稳定 source id 隔离，解码与编辑遵守同一规则。内置模板还提供 Host-owned 官方模型 ID 预设，只是填写建议，不替代实时目录或执行资格。每个成员使用完整 `ModelRef`，保存 nullable capability/token metadata及其 `unknown | user_declared | provider_declared | runtime_verified` provenance。用户提交的声明只能标记为 `user_declared`，一次连通性 probe 不能把未验证的 capability metadata升级为 `runtime_verified`。

每个 custom model 的 readiness proof 精确绑定当前 source generation，latest probe status与 readiness分离：成功 probe建立 proof，随后对同一 authority 的失败或中断重测只更新 latest status；endpoint、protocol或credential改变会生成新 source generation并清除该 Provider 全部旧 proof。普通 model metadata add/replace/remove只推进 provider revision和catalog generation，不自动 probe或设为默认；identity 被替换或删除时保留起始偏好身份，不查询或改写消费方。

Models registry 与 Account identity 独立。不同 Provider 即使 credential 相同也保持不同 Provider id；更新名称、endpoint、protocol、credential 或模型保留 Provider id，但影响 source authority 的变化产生新的 source generation。首次成功的 Agent-owned one-shot Completion test 使当前 generation ready；失败重测只更新 latest test status，不撤销已 ready generation或已交付 binding。Models 的 Provider edit/delete 不查询 Task/Session/Run 等消费者，也不以 `execution_in_use` 拒绝；后续执行按自身显式目标重新校验来源，既有消费者保持自己的 owned binding；来源编辑或删除不安装全局默认执行。

Metask catalog completion 只交付 owned 目录，不选择模型。Models 独立维护 principal、来源与目录 generation；目录 generation 只随目录内容变化。每个目标 protocol 从当前目录精确解析，目录更新不改写起始偏好或 Task 意图。

Metask 的输入能力仅来自 `capabilities.input.{text,image,pdf,audio,video}.supported`，输出能力仅来自 `capabilities.output.{text,image,audio,video,embedding}.supported`；只有 boolean true 表示支持，缺失、null、false 均投影为不支持，非法已知字段类型使整个目录响应无效。旧 `*_input/*_output`、`input.document` 与端点内部 input/output 不解析、不回退；PDF 支持只由 `input.pdf.supported` 声明，格式列表不能授予能力。Models 有界持有全部已知声明并随目录复制和替换，下游 metadata 保存这些事实；图片输入与 token 上限声明随已解析执行配置冻结并交给 Agent，Session 创建、恢复与模型切换的消费合同见 [AgentCore 集成契约](agentcore-integration.md)。声明不增加第二套模型用途 gate，也不自动开放 MetaWork 尚未实现的附件或输出功能。

Metask 的推理强度只来自 `capabilities.reasoning`：`supported` 为 true 时，`efforts` 按返回顺序去掉 `none`、本版不认识的取值和重复项，剩下至少两档才算这个对话模型可选，`default_effort` 只在它是其中一档时保留；生图、生视频、生音频模型和自定义服务商没有可选档位。`reasoning.disable` 仍只供 ViewImage 关闭思考，旧 `effort`、`thinking` 声明和网关的 `translated` 都不参与。选中项按顺序取：用户选过且仍可选的档位；`default_effort`；可选档位里离 `medium` 最近的一档，一样近时取较强的。只要模型可选，就一定有选中项。菜单、Task 投影和每一轮交给 Agent 的档位出自同一个函数（`ReasoningEffortChoices.selected`）；没有可选档位的模型不指定（null），由模型取默认。“用户选过的”有三处：Task 记着自己当前模型的档位（`KeptReasoningEffort`，见 [§4.2](#42-durable-history-与-runtime-attachment)），决定这个 Task 的投影和每一轮；Scheduled Task 的绑定记着这个计划的档位（见 [§2.3](#23-scheduled-task)），每次 occurrence 新建的 Task 从它开始；Models 记着每个模型上次选的档位，只用来开始：新建 Task、新建计划，以及把 Task 或计划换到这个模型时抄一份，没有就记 `unset`，之后互不影响。同一个模型再选一次不算换，保留 Task 自己的档位。规则自己取的档位（后两项）三处都不写。目录少了某一档时三处的记录都不动，这一档回来后恢复。

Metask 模型是否受 VIP 等级限制只看模型根级的 `vip_locked`：为 `true` 表示当前账号的等级不够；`min_vip_level` 只用来说明要几级，不参与判断，不是 1–99 的整数时视为没有给出。两个字段缺失、为 null 或类型不对都当作没有限制，不使目录无效：能不能用最终由网关决定。锁定是目录内容的一部分，随目录刷新更新，升级后下一次目录就解除。锁定的模型保留在目录里，顺序不变，`ModelsView` 带上 `vip_lock`；Host 自动挑选看图、生图、生视频和生音频模型时跳过它，与默认模型不在目录时一样取下一个合格的，没有就按没有模型处理。锁定不改变精确目标的解析和准入：已有 Task 与 Scheduled Task 照常发送，由网关拒绝或放行。

Metask 当前只消费模型根级 `max_input_tokens` 与 `max_tokens`，分别保存为 metadata 的输入与输出 token 上限；暂不解析或应用 `capabilities.limits`，也不从其中回退、补齐或推断根级字段。Token 值只接纳十进制非负 JSON integer，零、缺失、null 表示未知；负数、字符串、浮点、指数或 u64 溢出使整个目录无效。所有已知字段校验在模型筛选之前完成。其他限制的字段校对与消费另行确定。Custom Provider 的声明仍允许 null 表示未知，已有持久数据省略新增能力字段时保持其原有声明；`models.json` 写出时省略声明里的 null，读时缺省即 null，这是当前格式的写法规则，各版本都能读；本地配置中的已退役 `metadata.limits` 只在读取时丢弃，不能覆盖 token 或能力，后续写出不再包含它，其他未知持久字段仍拒绝。

Models 的目录失败只改变 Models 自己的状态：不调用 Account abort、不改变登录状态，也不补写 Account error；catalog worker 不拥有 committed state，陈旧 completion 只能销毁。

授权丢失时 Application 只取消在途的目录请求，不在主线程等它；请求结束时销毁其凭据，结果交给 Models 按请求号丢弃，结束前不发下一次请求；Models 清除可解析目录并发布 needs_authentication，保留无 secret 起始偏好。目录内容归账号；换账号前必经退出，清空就是换号的全部处理。只关闭 Metask 新解析与执行资格，custom 来源及既有 owned binding 不被全局暂停；再次登录后既有 Task 按下文规则采用当前授权。

Task 与 Schedule 的显式模型目标通过 Models 精确解析；起始偏好独立保存，不产生 execution authority：

```text
User submits explicit ModelRef and source/catalog generations
→ Models validates and resolves one owned candidate
→ Product Control prepares credential scrub and the owning Task/Schedule transaction
→ confirmed owner commit and execution installation
→ publish canonical projection
→ interactive confirmed choice may independently persist the starting preference
```

Models 为 Metask 来源只保留跟随的 principal、由它派生的 source generation（持久）与这个 principal 的目录（内存）。Metask 的 source generation 由 principal 派生：同一账号在续期、重启和再次登录后不变，换账号随之改变，换回得到同一个值。protocol 由每个具体模型的当前目录解析，不依赖 Provider-local 选择。`defaultSelection` 仅为起始偏好，更新不解析 credential、不安装配置、不触发执行替换或 Schedule timer。仅偏好变化的提交未确认时拒绝该次记忆、保留旧内存偏好并独立诊断；两种可能 canonical 的来源 authority 相同，不撤销执行或冻结其他 Task。普通来源 mutation 的未知结果仍关闭其 canonical mutation 资格。

Models 配置与纯偏好事务不等待 Task 或 Schedule 消费者。Task 与 Schedule 显式解析后分别取得 owned candidate；后续安装或持久化失败只进入对应 owner 的恢复，不回滚 Models 或 Account。

目录 completion 只在请求号是当前的、内容属于跟随的 principal 时采纳；有目录时的更新只在内容不同时整体替换并换目录 generation，只换顺序不算内容变化。每个实际消费者在创建、恢复或 rebind 时解析自己的候选，不安装全局默认配置。

Product Control 协调 Task-owned execution 安装与恢复，已有 Session/Run 按其 owned binding 收口。起始偏好及其 revision 不参与执行 generation、Task admission 或 credential ownership；execution generation 由执行 owner 分配，不随偏好变化推进。

New task 创建只接受完整 `ModelRef + source generation + catalog generation`。Models 精确解析该来源全部配置；没有 active default 或 null 选择路径，不把跨来源选择降格为替换某个默认配置的 model 字段。

既有 Task 的模型选择由 Task owner 准备完整 ModelRef 与独立 revision 的 history overlay，Product Control 验证目标来源并完成 confirmed commit；选择不调用忙碌的 Session，不改变当前 Run 或实际 binding。明确失败回滚 overlay；未知结果的 token 与精确历史候选、原意图一起留在 Task 的模型意图里，由历史写入器排到 Task 的审批 lane 自动读回（与审批切换、恢复绑定同一条 lane；只读、一次一个，仍未知则按退避再读，显式恢复动作可以立即再读），确认前禁止该 Task 新 Run 和再次选择，读回仍未知时保持冻结，不重试写入、不推测结果。确认提交后保留新意图，确认未提交则恢复原意图；不能用后来状态重写未知候选来推断原结果。尚未安装的新意图在执行接纳前重新解析目标；已安装的同一意图保持自己的模型，不借用目录刷新或全局默认改变用户意图。Custom Provider 的 protocol、endpoint 与 credential 保持到用户再次选择；连接（source generation）不变而模型自己的图片声明与已安装会话不同时，下一次接纳按当前目录重建一次会话，不换连接，同来源其他模型的变化不影响它；Metask 模型自己的 protocol、endpoint 或图片声明与已安装会话不同时，下一次接纳按当前目录重建一次会话，同来源其他模型的变化不影响它。

Metask 的凭据续期与新执行接纳分开：Account 刷新或任意一次登录后，Application 通过独立 capability 借出当前 access token；Product Control 以该凭据更新已接纳的 Metask 执行，不经过 Models catalog gate。credential 的新旧由随 candidate 交付的 Account 凭据代次表示，不由 source generation 表示；已选模型失格或合法空目录时仍接收新 credential，保留的模型意图仍不可执行，其他合格模型按新 credential 解析；纯 credential 轮换不改变用户的模型 selection revision。idle、queued、在飞或等待审批的 Session 使用官方原位更新，同步替换 attachment 的当前凭据；单纯轮换不改变 Task binding epoch、execution generation、模型意图、对话或权限，也不重建 Session、重放 Run 或工具。新的 Run 接纳仍校验 Account 与当前目录；Task 已安装的凭据代次与 Account 当前代次不同，或上次原位更新失败，才算凭据旧；代次随解析出的候选带入，安装时不读取 Account 现值，因此恢复期间的续期不会把旧凭据记为当前凭据，下一次接纳原位更新。投影与接纳共用同一个绑定判断（保持、换凭据、setModel、重建、恢复、阻塞），投影不解析 credential。Task 的模型事实只用 Models 的词汇：意图是 `ModelRef`，已安装的是 `BoundModel{target, route}`；连接是否仍是那一条（source generation、protocol）、来源变化是否持久，由 Models 回答，Control 不比较 binding 的字段。续期还是重绑、候选被延后与续期失败的记账，由 Task 在采纳 Models 解析出的候选时一次决定。恢复候选沿用既有接纳校验，过时的配置、来源或目录代次拒绝发布，不新增候选热更新或自动重试路径。

自动审批与自动标题都在主线程准备后立即派发，准备时复制 attachment 当前凭据；已发出的独立请求保留自己的副本。生图在每次请求准备时读取当前凭据，目标、模型、可用性和 effect 生命周期保持冻结；读取失败使用各自既有失败语义，不回退到初始 token。生图的 Metask 授权独立于主对话来源，不能把 Metask token 注入 Custom Provider Session。旧凭据仍参与全局脱敏，不能仅因过期或进入 waiting_ui 而删除；相关 operation 返回并经过 canonical event drain、Host 请求静止且历史维护完成后，才释放最后的保留副本。单个长 operation 的保留量及扫描成本可以随刷新次数增长，不以刷新次数上限终止 Run。

Task 不与登录或账号绑定。新登录（相同或不同 principal）与正常刷新一样，已接纳的 Run 及 Session 仍在的 Task 原位采用当前凭据，binding 保持不变；退出登录停掉用 Metask 模型的 Run（`account_logout`）和整理，后面排队的消息在推进时以“需要登录”失败，内容保留，重新登录后可以重发；Session 已释放的 Task 沿既有恢复路径以当前凭据重建。退出登录或凭据清除不撤销在飞 Run 已持有的凭据，也不伪造热撤权。hard expiry 本身不阻止发送：此时 Account 处于恢复中，新消息先被 Task 接收，只等待下一次续期的结果，续期成功后按当前授权执行；冷启动正在确认登录时同样先接收，只等待这一次确认的结果。等待的那次结果失败、目录失败或候选失去授权，仍阻止新的执行。准入、各 Task 的阻塞原因、模型菜单与 Schedule 预检，读的是同一次 Account 采样与同一份 Models 目录答复，在 Product Control 的一处判断里合成一个事实：可用（Account 代次）、等 Account 的这次结果（epoch）、目录加载中、目录失败、停止、Metask 目录尚未建立；把它映射成输入阻塞原因与等待的 epoch 归 Task。Account 已就绪而 Models 尚未建立 Metask 目录时，使用 Metask 的消息按目录加载中等待。模型菜单只在没有其他可用候选时等待该目录。改选既有 Task 的模型只校验目标来源与目录，不查 Account 授权。目标模型自己的 provider、protocol、endpoint 或图片声明与已安装会话不同时，走既有 checkpoint 与 binding 事务；仅改选模型且这些一致时使用 setModel。比较不含账号、凭据和其他模型的声明；Custom Provider 改选时另比 source generation。排队和未采用的追加输入保留精确一次语义，失败或取消明确收口，不能重放已采用输入或复活已取消批次。

普通 Task 已接收的队首消息只在当前账号还没有目录、而它的加载仍在进行时等待新 Run 准入或恢复。目录完成事件经 Application 的常规生命周期唤醒推进队列。加载中可重试的失败（服务不可用、超时、401）由 Models 在 2 秒后再试一次，再失败才按失败结算；授权失效按当时事实结算。有目录时的更新不形成等待，也不让等待提前结算。目录重试只恢复目录资格，失败的用户提交由用户显式重发。

Models 在前台每 5 分钟更新一次目录，回到前台时距上次请求结束满 5 分钟立即更新，后台不更新；没有目录且加载失败时，Account 换代后再试一次，这次不可见，成功才可用。有目录时更新的进行、失败与内容不变都不发布；用户自己发起的刷新只在进行中亮起操作状态。时机、间隔、重试与可见性都是 Models 的 policy，Application 只执行定时器与请求，并把前台切换与 Account 的授权发布转给 Models。

Account identity/token rotation与 Models registry是独立 durable authority；任一方的提交、恢复或 outcome unknown 不得由另一方解释或回滚。Account 只回答当前授权——可用（带代次）、等一次结果或必须登录——并提供当次凭据；Models 只回答某个来源现在能否解析出目标（来源在不在、能不能答、模型在不在、什么协议）和它声明了什么：查询只有 `lookup` 一个入口（按来源的当前身份，或绑定时的身份），精确判定只有 `exact` 一个入口（来源与目录代次都须相同）；Product Control 把两者合成具体 Task、定时任务与新建的准入。

Renderer reload、断连或命令 timeout 只影响交互与 resync，不能取消 Host 中的 deadline、mutation 或 terminal completion。Renderer Account command 只涉及登录、取消和退出；Models command 使用 source-qualified identifier 与对应 expected revision。除用户显式提交 Custom Provider create/replace 或 MCP captureSecret 时一次性转交手动凭据外，Renderer 不参与 prepare、commit、authorization lease 或 credential transfer；该表单值不属于可恢复 UI 状态。

Identity transition、Task-owned execution 安装/释放与 durable Task history 是不同边界。history 保存实际 protocol/model、execution generation、binding facts 及独立 Task model intent，不保存 Account identity、credential locator 或可重建 secret。

Canonical snapshot 保持 owner 边界：Account 发布身份与授权事实，Models 发布来源、目录、起始偏好及健康，newTaskAdmission 只发布通用创建资格，以及以 Metask 模型新建任务是否被连接挡住。Task modelIntent 是后续选择，binding/Run 是安装与历史事实；模型候选不以全局偏好或 attachment 已恢复为前提。无 intent Task 允许全部 ready 来源明确选模，不猜测旧来源。

Models 每次 resolve 只产生精确 `ModelRef + source_generation + protocol` 的调用方 owned candidate。Product Control 在 Task 创建、恢复/rebind 安装、凭据续期及释放边界执行产品文本与 Schedule durable scrub；完成必要持久提交后才安装、转移或 secure-zero 对应 credential。失败保留所需 owner 与诊断，不建立 default desired/active mismatch。

`models.json` 是 Models aggregate 的 canonical store，按模型记住的推理强度除外；当前 schema 3 保存 Metask 来源身份的无 secret 记录（principal 与 source generation；身份以 Models 内存为准：装入哪个账号的目录，来源就是那个账号、代次由 principal 派生；记录写不进时只是欠着，每次目录请求成功落地后补写，从不影响 Metask 的回答）、source-qualified 起始偏好及其 revision、Metask 起始偏好的可选 `default_selection.display_name`、Custom Provider 的 id/display name/protocol/normalized endpoint、有界 model metadata、credential/test status、provider/source/catalog revision 和待完成 credential deletion tombstone。旧版写入的随机 Metask source generation 以本文件的记录为准（不看内存里跟随的是哪个账号），在 Models 启动时改写为派生值：先改 Schedule 中等于它的绑定，未写成则两边都保持原值；再写本文件，未写成则文件留着原值；下次启动时重做。改写完成前，记录里的旧值只由这次改写来改：换号后目录落地也不覆盖它，内存里账号的记录先欠着，改写成功时一并写入。它不保存 Provider-local 模型选择、OAuth token、API credential、credential locator 或 Product binding generation；Custom Provider credential 只进入系统安全存储。Metask source id 固定为 `metask`。确认交互选择时，Models 从当时的有效 Metask 目录保存非空显示名。Metask 偏好缺少显示名时，新任务要求用户明确重选。读取偏好和目录刷新均不改写已保存偏好。生图不形成用户选择、独立 revision 或持久化 intent。

每个模型上次选的推理强度单独存在 `reasoning-efforts.json`，格式为 `{"schema":1,"entries":[{"source_id","model_id","effort"}]}`，键是完整 `ModelRef`，本版只接受 Metask。它与 `models.json` 的读取和 persistence health 互不影响，其他版本不读它。文件缺失时当作空表；坏了时按[数据存储规范](data-storage.md#5-读不了怎么办)另存后从空表开始；读不出来时本次没有记忆，也不写这个文件，下次启动再读。写入是原子替换，每次只保留当前目录里还有的模型；写入失败时命令报告没有保存，内存里的记忆不变。

`models.json` 坏了（包括退役格式和不认识的 schema）时按[数据存储规范](data-storage.md#5-读不了怎么办)另存原文件并从空状态开始，不恢复旧 Provider、模型、偏好或执行 authority。没有用户的删除动作就不删 Key：被另存的文件所指的 Key、内存里随它一起丢弃的 Provider 的 Key 都保留在系统凭据库，修好另存的副本时仍可用。没有文件时，不论是刚另存还是本来就没有，启动都不写文件。之后写出的清单不含另存副本里的 Provider，所以只要另存的副本还在，旧凭据的清理（[正式版身份迁移](transition-compatibility.md#正式版身份迁移)）就不按当前清单删 Key。只有当前 registry 已排队的 tombstone 照常删除：canonical 提交确认后才删除系统凭据，删除失败保留 tombstone 并跨重启重试。

看图在 Run 准备时按主模型来源冻结。Metask 首选支持图片输入的对话模型 `DeepSeek-V4.1-Flash-1017`，其次取目录顺序中首个明确支持图片的对话模型。自定义服务取同一实例中用户标为支持图片的首个模型。无合格模型时返回不可用，每次调用只发送一次请求。

生图、生视频与生音频的默认模型和正式服务 target 由 [Models 值合同](../src/product/models/contract.zig)拥有。每次 Run preparation 优先采用当前目录中具备对应资格的默认模型，缺失或不合格时按已发布目录的顺序采用第一个具备对应资格的成员。没有合格成员时返回不可用。模型解析仅在请求发送前发生。

生成执行 candidate 由 Models 在解析时经凭据端口取当次凭据构造：凭据的账号须与目录的 principal 一致，没有目录时拒绝。Models 在同一主线程调用内解析模型并复制这份有界 credential，不保存它，也不获取、刷新或持久化授权。owned model、固定 Metask target、catalog generation 与 credential 构成生成配置，并带上取凭据时的 Account 代次，供之后原位续期与 401 报告；不包含对话 protocol、Product execution generation 或 principal。消费者不提交或覆盖模型与 URL。已接纳 Run 冻结目标、模型与可用性，credential 按上述续期规则消费，执行 owner 静止后清零释放。

Bootstrap 只严格读取当前 canonical 格式，不迁移、不双读、不重放旧记录，另存的副本不进入任何 decoder。另存或安装失败必须发布真实 persistence health，原文件不丢失。canonical 缺失时初始化空 store；`preferences.json` 与 `custom-providers.json` 不参与读取、恢复或 fallback。[Metask 来源代次改写](transition-compatibility.md#metask-来源代次改写)登记在过渡兼容，删除条件见该文。

Models persistence health 精确区分：当前 canonical 可用为 `ready`；启动时读不出来，或坏文件没能另存，为 `read_failed`，原文件不动；启动时没能写成，或最近一次提交的结果不确定，为 `outcome_unknown`；file capability 不存在为 `unavailable`。这四态只约束 Custom Provider 与起始偏好：Metask 的目录加载与完成、解析、生图生视频与来源身份都不读它。不是 `ready` 时不写 `models.json`；每个 Custom 来源都答"现在答不了"，绑定它的 Task 不改持久状态（意图、已装绑定、生命周期、历史），下次启动读回后照常可用，期间消息在准入时以 `binding_unavailable` 被拒，定时任务只等待、不停止。只差偏好、Metask 来源记录或凭据删除 tombstone 的提交结果不确定时不降级：两种可能的文件授予的执行资格相同。这些状态没有恢复命令，也不需要用户处理：它们都只在下次启动时解决。启动时重新读取 canonical：当前格式照原样装入，中断的 `testing` 状态收敛为 `failed` 后提交；没有文件或坏文件已另存时从空状态开始，不写盘；读取失败也不写盘。commit outcome unknown 先通过 exact readback 决议，仍不能确定才进入 `outcome_unknown`。这些过程不改写 Account、Workspace、Task、Run 或 checkpoint。

Provider 删除先提交 credential cleanup tombstone，再删除系统 credential，最后原子清除 tombstone；创建先提交目标 id tombstone，再写 credential，最后一次 registry commit 替换为完整 Provider。credential 替换先持久撤销 readiness，再覆盖同一稳定 credential locator，最后以新的 provider/source generation 恢复为待测试状态；写入或最终提交失败保持 `missing/configuring`。确认 credential 缺失时持久化 `credential_status = missing`，安全存储暂时不可读不能误写为已确认缺失。上述操作不改写起始偏好；失效身份继续可见，执行消费者独立校验来源与具体模型。启动和后续 mutation 排空 tombstone，单个 vault 失败不阻塞其他 ID。

### 2.2 Workspace 与 Task admission

Workspace 是 Product Control-owned 产品对象；产品语义和用户操作以[产品需求](requirements.md)为准，wire 以[Renderer Bridge 合同](renderer-bridge-contract.md)为准。本节只定义 Workspace、Task、ExecutionConfig 与 Agent Session 之间的 admission 和提交关系。

Manual Workspace 的项目入口状态由 Workspace owner 独立持有，并进入 Product history；它不具有执行授权语义。入口使用正向 `project_entry`，满足有入口必有目录登记；已登记目录可以没有入口。目录登记与显式添加项目共用 canonical identity，但目录选择不建立或恢复入口。移除入口不改变 Workspace epoch、授权或 Task/Session；撤销目录授权则沿实际 Workspace 收口 Session，成功时在同一次状态转换中移除登记与入口，失败保持当时有效状态。未登记 Manual record 不投影，引用只保护 Host 内的稳定身份。

Workspace 回答 Task 与 Product Control 要用的授权问题：`taskCreateAuthority`、`taskRunAuthority`、`recoveryAuthority`、`filePreviewAuthorized`；目录是否由用户在这里管理（`directoryManageable`：manual、可见、授权可用，用于 Skill 管理、Skill 目录与打开目录）；一个 Workspace 能否作为 Task 的项目（`projectAvailable`：manual、可见、有项目入口）；以及哪些 Workspace 的移除在等 Task 收尾（`removingAt`）。调用方只按各自顺序核对 epoch 并把回答映射成自己的错误，不复写这些规则。

Task owner 独立持有 nullable `project_id`，非空时引用 Manual record，实际执行、目录 Skill、权限和恢复继续使用 `workspace_id`。整理按主线程接纳顺序后写生效，不改执行绑定、排序或完成提醒；入口移除、目录撤销和归档都保留归属。创建在同一 Task candidate 中同时建立归属与实际 Workspace。按工作目录建立项目的请求校验 Workspace authority，并由 Workspace owner 复用或建立入口；新增入口与 Task 进入同一历史候选，创建回滚时一并撤下新增入口。归属变化先登记 history dirty，再进入普通 best-effort 提交，后台旧候选只能收口自身操作，后续提交从当前 Task 重建。Workspace 退休必须同时检查 Task 的实际目录与项目引用，不能因记录未投影而复用其身份。Manual 目录登记在持久化前按快照编码器计量整个 workspaces 块，包含本次新增或恢复可见的摘要。身份、目录名和路径按实际 JSON 编码计量，并为已有行的版本、排序、项目标记、脱敏标记、授权、移除失败原因及任务信号预留可增长的编码宽度。达到登记预算后，移除项目入口、重选原目录或更新任务状态仍可发布完整快照。超出区块字节上限时回滚本次登记。已有目录、项目关系和 Task 继续可用。

Manual Workspace 与 Automatic Workspace 共用一个 registry 和 Task 引用关系，`kind` 在 record 生命周期内不可改变。Manual intent 必须重新校验 Workspace identity、epoch 与 authorization；Automatic intent 必须取得 Workspace Runtime 当前已安装的 automatic-root capability。Renderer 不提交物理路径、automatic root 或目录授权 token。已严格恢复的可见 Manual record 保留用户先前的目录选择：Workspace owner 重新解析精确 canonical root 并打开目录验证实际可用性，成功恢复为 available，失败保留 record 为不可用供重新选择；不把重启本身视为撤销选择，不恢复已移除记录的可见性、不改变 epoch，也不接受路径已重定向的目录。恢复为 available 的 Manual record 和重启前一样是用户明确信任的目录，与有没有项目入口无关；授权已撤销或要重新选择的不是，自动化构建也不是（它的目录都按临时打开，历史不作区分）。同一路径上删掉重建的目录认不出来，运行中和重启后都一样。明确信任只决定读不读[目录里的 `AGENTS.md`](#29-用户指令)，不放宽任何权限判断。此检查不代表后续文件访问永久成功，执行仍遵循既有准入和实际 I/O 结果。

Manual、Scheduled 首次创建及后续 Run、自动 follow-up 共用图片准备规则：Product 在 admission 中取得当前 Workspace authority，Models 经凭据端口取当次凭据，解析默认或目录回退模型。准备不发起登录、刷新、目录请求或生成，也不创建文件；主线程 handoff 不需要第二份选择快照或 CAS。没有合格模型、授权过期、解析拒绝或 Application 图片准备资源不足时，本 Run 的图片配置为空，文本接纳继续；同一 Run 不因后续授权或目录变化而升级、替换配置或自动重发，下一 Run 重新准备。effect capability 只提供执行输入，不改变 Host Tool 注册集合。

Product 的每 Run owned 图片 candidate 与输出 effect 在准备失败、回滚或执行结束后按所有权释放。Agent 的执行副本在 callback/I/O 静止后清零；Product 的独立投影清理副本须等该 Task 的 worker 静止且该 Run canonical event drain 已完成，先清洗已知产品投影再清零释放。增量文本、工具字段、权限记录、review、标题及终态诊断同时覆盖对话和图片 credential；未决文本后缀不能因新增凭据类型而提前公开。上述图片配置、secret 和 effect owner 都是临时执行数据，不进入历史或 checkpoint；恢复后的新 Run 重新取得当前配置。

交互 Task 在相同 Run 接纳边界准备视频配置，并与图片、文件交付一同交给 Agent。视频配置、下载 effect 和凭据遵守同一冻结、续期、脱敏和释放规则。成片在 owning Workspace 内限量暂存并排他发布，保存成功后经与呈现相同的 Workspace 文件检查成为所属 Run 的成果；`DeliverFile` 的可信回执进入同一种成果记录。远端任务由 Metask 网关持有，本地等待和下载归当次 Run，Run 结束后按[已提交的生成](#已提交的生成)接着取。音频使用同一种执行配置和落盘方式，固定目录是 `generated-audio/`。音频按保存时的本机时间命名为 `audio-YYYYMMDD-HHMMSS.mp3`，时区用系统当前的 IANA 时区，读不到时用 UTC；名字已被占用（包括用户自己的文件和并发保存）时依次加 `-2`、`-3`，从不替换已有文件。视频沿用随机名。它与图片一样不需要有人审批，所以每个 Run 都准备，包括定时任务；视频要先问人，只在交互 Task 准备。

图片输出的 Workspace authority 由 Product 在 Run admission 校验并冻结，Application 文件 effect 只复制执行所需的 Workspace identity、epoch 与有界 canonical root，不保存可变 Task/Workspace 指针。捕获不打开目录或预创建文件；Agent 只借用窄 output port，Application 对象必须存活到全部调用与文件 I/O 静止。实际效果在 worker 上按 §4.3 的方式打开 Workspace 根目录，再以 no-follow 打开固定子目录并检查句柄类型，拒绝 symlink/reparse 跳转；Host 在固定 `generated-images/` 内以随机名称独占创建文件，不覆盖既存文件，名称冲突只在同一次落盘中有界换名。文件名和 receipt 在写入前准备，完整写入、同步、命名文件及目录身份复核均在关闭前完成，关闭后返回 committed receipt。该结果不承诺崩溃持久性或对任意 Workspace 写入者的完整原子隔离。

已提交文件保留，后续取消不能撤销 saved 事实；未提交失败仅尝试删除本次创建且当前身份仍一致的文件。文件移动、替换或清理 I/O 失败时保留现场，以本次返回值报告 `cleanup_incomplete` 和 Host 生成的 attempted path；它不是文件仍位于该路径或已被删除的证明。不建立共享 last-error、持久 cleanup debt、启动扫描或自动重生成。取消通过现有可取消 I/O 会合，返回前必须等待文件操作及清理静止；不能把受控会合的关闭证据扩展为任意阻塞系统调用均有严格时限。Manual 文件属于用户 Workspace，Automatic 目录继续遵循既有移除合同。

#### 已提交的生成

网关接下的视频或音频任务归提交它的 Run：拿到任务 ID，就负责把文件取回来，不管这个 Run 怎样结束。一个任务只在它的文件成为这个 Run 的成果，或者确定不会有文件时，才算了结。

- 提交请求由应用进程发出，回答先到这里。Application 为 Run 准备的执行 effect 在成功的回答里认出任务 ID，记进自己的清单并唤醒主线程；文件落盘时再记一笔它的路径，不合格、写不进 Workspace，或 Agent 报告任务不会再有文件时记一笔了结。回调线程只交出副本，不等主线程。Task 在 lifecycle 同步、登记成果和释放执行 effect 时取走这些记录，随 Run 历史提交：种类、任务 ID、提交时间、是否没能取回；落盘的路径只留在内存里。停止、断线和文件落盘都不算了结：落盘的文件要等回执到了才是成果，而回执要等同一批工具都执行完，这期间执行进程可能退出。提交成功后、历史保存前应用崩溃，这条记录会丢。
- Run 结束且事件收口后，Product Control 同时至多执行 4 个取回作业：只查询一次，完成后下载、检查和登记，从不重新提交。已落盘但未登记的文件只检查原路径，不查询或下载，也不依赖登录。每次作业之前在后台检查原 Workspace 根路径；一次结果供同一根路径当时到期的任务共用。明确缺失时不查询、不下载、不检查文件，留待恢复。目录探测、探测名额或下载名额排队不算查询；下载名额空出后，到期任务立即接上。一次查询后至少隔 30 秒才再查；无待取任务时不设定时器。
- 根路径明确缺失才显示等待目录；探测未返回、结果不明、断网和排队仍显示普通等待。探测的权限或类型错误不提前终结远端任务，由实际落盘或文件检查决定结果。固定生成子目录缺失由落盘过程创建；根路径换成文件、链接或其他目录时按当前路径安全处理，不复用旧目录的文件。发布时遇到 `FileNotFound` 要重新确认根路径：根路径确实消失且临时文件已清理才继续等待，根路径仍在则按写入失败处理；清理不完整仍按既有失败处理。
- 目录探测不在主线程；每个 Workspace 根路径至多一个未返回的探测，整个进程同时至多 4 个，不同根路径可以并行。探测完成即通过可撤销的非阻塞中继唤醒 Control，撤销锁内不等待 Native Host；退出不等待被系统阻塞的探测，晚到结果不得触碰已释放的 Control。文件检查失败后也在后台重新确认根目录：明确缺失或不确定时保留已存路径、等待恢复，根目录在而文件检查失败时照旧终结。普通等待每 30 秒由一次性定时器再查；已落盘且目录缺失的文件在提交满 24 小时后改为每 10 分钟检查。应用回到前台或打开相应 Task 时也检查已确认缺失的根路径，同一路径两次额外检查至少隔 5 秒，未返回的探测不重复启动；后台不增加检查频率。无待取任务时取消定时器。
- 未落盘任务从提交起满 24 小时记为没能取回，目录缺失不延长截止；到线前已开始的那一次取回（查询或下载）允许完成并登记，到线后不开始新一次取回，停在目录探测的则截止。已落盘但尚未登记的文件在同一次打开期间不受 24 小时限制，目录放回后检查原文件并登记，文件不存在或检查失败且根目录仍在则按现有规则终结；它的路径只留在内存，重开后按未落盘任务重新查询，满 24 小时则截止。断网、服务繁忙、未登录下次再查；404 在同一代凭据下不再查，换代或重启后重试。网关明确失败、文件不合格、写不进 Workspace、成果已满则终结。失败原因记 `host_tool.failed`；旧历史中已失败的记录不重新开启。
- Task 正在删除、Run 因编辑重发不再显示、Workspace 不再可用时取消作业，接纳前复核；归档不终止仍显示的 Run。退出时取消下载并等它们静止，但不等待目录探测；未完成的记录留待重启。
- 工具结果带来的、Run 结束时补交的和后台取到的文件，经同一个接纳函数成为成果，后两种记在原 Run 回复的末尾；接纳函数按回执的原始路径找到任务的记录，在同一次历史提交里去掉。文件已落盘而应用在这次提交之前崩溃，下次会再取一份，不覆盖已有文件。
- 任务 ID 和下载地址不进日志、模型输入或产品视图；视图只有普通等待、目录缺失等待、已落盘目录缺失等待和没能取回的数量。

Workspace owner 以 `<MetaWork data dir>/settings/workspace-location.json` 作为唯一 canonical 配置。文件只接受 schema 1 的 `{ mode: system_default, custom_root: null } | { mode: custom, custom_root: canonical absolute path }`，不持久 revision、effective root、Workspace identity 或 Task 引用，也不读取旧格式、不迁移、不静默 fallback。进程内非零 `generation` 只服务于 command CAS；Host 重启后由新 connection/snapshot 建立新的 freshness 边界，没有 durable object 引用该 generation。Application 只提供 Native SDK 解析的 system-default path、该文件 capability 和 Host 原生 picker；路径模式、健康、交易和是否可分配均由 Workspace owner 决定。

启动时文件缺失则原子初始化 system default；文件坏了时按[数据存储规范](data-storage.md#5-读不了怎么办)另存后同样从 system default 开始，另存失败发布 `corrupt`；读失败保留 canonical、发布 `read_failed`，choose/reset 都不开放，下次启动再读。提交结果不确定时禁止新 Automatic admission。普通 choose/reset 交易按 `expectedGeneration`校验，由 Host 取得候选路径并 canonicalize/stat，Workspace 再校验路径长度和 registry 冲突、打开候选 Root、原子提交配置，最后以不失败的内存交换安装新 allocator 并推进 generation/Product revision。明确写失败保留旧设置与 allocator；outcome unknown 禁止后续 automatic allocation；picker cancel 无副作用。

启动恢复不打开用户选的目录。手动目录和 custom root 都只确认还在、是目录、规范路径没变：这一步在主窗口出现之前的主线程上，而 macOS 打开受保护的文件夹时会停下来等用户授权。目录能不能读，用到时才知道；custom root 由第一次 allocation 打开，打不开时发布 `path_unavailable`。

custom root 必须为随机 child 预留路径容量，且不得等于 Manual record、不得等于或位于已存在的 Automatic record 内；它可以是既有 Automatic record 的祖先。路径比较在 Windows 语义下大小写不敏感，其他平台按 byte-exact canonical path。任一历史 Automatic record 的精确 root 始终拒绝 Manual open，不得因当前 allocator 已切换而把该 record 重解释为 Manual。

Task 创建在产生外部 effect 前必须证明：

- 明确模型目标的 source/catalog generation、membership、protocol 与 credential authority 仍有效；
- Workspace intent、ownership、epoch 与 authorization 有效；
- Workspace、Task、Agent Session 与 projection 容量可用；
- Product Control 尚未进入 shutdown，相关 owner 没有阻止该事务的未决提交。

Automatic admission 在完成上述证明后才创建候选目录、临时 Workspace record、Agent Session 和 Task record。发布前的任何失败必须释放 Session 与候选 record，并只回滚本次创建且仍为空的目录；Task 已 durable 发布后的 Run admission 或执行失败不能回滚真实 Task 或目录。Manual admission 对 registry、recent order 与 Task 引用的变化必须与 Task candidate 一同提交，不能发布只更新一半的关系。

每个 Task 在创建时取得 owned ExecutionConfig 和初始 binding epoch。起始偏好变化不热替换已有 Task；显式改变 Task execution 必须在 Task idle、authority 精确且持久化 candidate 可提交时形成新的 binding。Run、manual compact 与 Conversation recovery 共享 Task-owned active-operation 槽，并共享同一条模型准入：会调用模型的 Task 变更在开始前确认 Task 持有当前登录的凭证，不另建只续期凭证的平行路径；删除和 Session replacement 是独立生命周期用例，必须与该槽互斥并等待已有 operation 收口，不能通过不同入口并发改变同一个 attachment。

Task aggregate 独占普通消息的接收、顺序、推进、停止及失败状态。Renderer 只提交 Task、operationId 与内容，以及插入、停止本轮并发送、撤回、取回编辑这几个用 operationId 指明消息的命令，其中停止本轮并发送还带用户看到的那个 Run；Control 只协调 Workspace、Models、Skill、Attachment、Schedule 与执行资源，不持有第二份队列或复制 Task 的调度规则。Task 在主线程先取得唯一 owned payload 与安全投影预留，接收不等待 Run readiness、标题、checkpoint、compact、restore 或合法配置准备；真实 authority、内容和容量失败仍明确拒绝。

Task 使用有界待处理列表和现有 lifecycle wake。Run 运行中收到的消息默认排队，等这一轮结束后按顺序各开一轮，不合并；只有用户要求「停止本轮并发送」的那条会提到队首。每条消息带一个只在内存里的投递意图：默认是下一轮；用户明确「立即插入」时绑定到当时运行的那一轮。插入命令只改意图，真正的插入仍由队列推进完成：该轮就绪时通过现有 RunControlLease 同步 submitInput，可以越过队首，按提交顺序进行。能否插入只由 Task 的 `insertBlocker` 判断，命令、推进和投影都调它，先看这一轮、再看这条消息，所以带附件的消息在这一轮停止时也说正在停止：已离开队列、编辑重跑、非纯文本（Core 只接受文本插入）、没有运行中的 Run、Skill Run、收尾中、停止中、该轮追加槽已满时不能插入；该轮未就绪不算阻挡，消息等它就绪。意图只在所绑定的那一轮内有效：阻挡出现或那一轮结束时意图回到下一轮，消息留在原来的排队位置；提交时因这一轮放不下（`combined_input_too_large`、`checkpoint_budget_required`、`resource_limit`）被拒的，同样回到下一轮，并记下原因供队列显示；`too_late`、`run_stopping` 只回到下一轮。撤回命令（队列行的删除）把还在队列里的消息整条移出，不留记录；它所触发的 Session 恢复正在进行时拒绝（`starting`），已开跑、已插入、已失败或已停止的拒绝（`not_waiting`）。取回编辑不移出消息：Host 把它和 Stop 一样标为已停止，留在对话末尾，在重发额度内保留副本，拒绝条件与撤回相同；Renderer 在输入框仍为空时把它放进输入框，确认 Host 已经写下这份草稿后才删除这条已停止的记录（没写下就保留并提示一次），输入框已有内容就让它留在对话里。这样任何时刻消息都不丢、不自动发送、不并入草稿，回执丢失时按 operationId 读这条记录的状态对账。删除命令只针对已停止、从未执行的消息，把它连同保留的重发副本和附件原件整条移出记录；其他状态拒绝（`not_stopped`）。空闲后队首领取和普通 Run admission 在同一主线程事务中完成，自身预留不阻挡自身，显式 run 不得越过队首。必要准备只登记一次，Control 调用对应 owner；明确失败不循环修复。瞬时时序拒绝保留等待，真正的无效输入、依赖/预算失败结束该消息，unknown 保留真实合同失败，不改投。复用 Session 同步控制能力，不建立 submit Executor job 或异步回执归并屏障。

输入的推进经 Task 的协议。Task 的 `step` 交出下一步：已推进、需要 Control 做一件事（Skill 目录准备、MCP 成员、绑定候选、Run 资源、恢复的输入、开 Run 前的历史写入与恢复的确认提交），或无事可做。Control 的 Task 驱动（`control/task_driver.zig`）是唯一调 `step` 与 `settle` 的地方：它执行这件事，把各 owner 报出的事实和原错误交回 `settle`，由 Task 决定继续、等待还是失败（`task/policy.zig` 的 `dispose`，按单元与错误逐行显式）。执行这件事的函数只持 Control 的不透明句柄，经 `control/exec_resources.zig` 的转发取资源，到不了驱动、lifecycle 同步、命令入口或 Task 的可变方法。执行时若登记了 Product 原本不知道的凭据（绑定候选、图片或视频准备），驱动在 `settle` 之前把它交给所有 Task，各 Task 清洗自己的投影和保留历史，再交历史 Store；所以本轮之后发布的快照与抓取的历史候选里都已没有它。这与 Product 在协议之外取得凭据时是同一组步骤。一个准入在一轮驱动内走完；每轮每个 Task 推进的其余步数有上限，用完而仍有输入工作时再请求一次唤醒。每个等待原因都登记由谁唤醒（`wakeOf`）。显式 `tasks.run` 是同一个准入，命令入口经驱动跑完它再报结果；它不越过等待中的消息，先报自己准入里遇到的（rebind 进行中、目录仍在加载），到 Run 准备时才因等待中的消息被拒。无原因可报的拒绝仍以 `admission_failed` 结束，日志按拒绝它的 owner 记录级别与来源。

恢复与重绑（§4.6 的事务）走同一协议，准入只有一处，在 Task：用户的显式恢复、排队消息需要的恢复、消息、续跑与 compaction 的重绑、审批切换的恢复都经它，由发起方决定适用哪些检查、拒绝报成什么（审批切换等 Session 关闭）。一次恢复或重绑的尝试失败后，等过它的消息不再为同一模型意图自动再试，以 `binding_unavailable` 失败并保留重试；用户重试、新发消息或改意图才再试一次。名额已满而另一个 Task 有可让出的空闲 Session 时，Task 集合自己发起让出，本次以 `SessionReleasing` 结束；Control 只报告 Agent 的回答，以及让出那个 Session 能否腾出名额。Task 先捕获 Session 的恢复输入，再请 Control 收集恢复的输入（Workspace 绑定、用户目录、意图在 Models 与 Account 的授权、从捕获收窄的能力过滤、新的 execution generation，候选凭据按上文登记），在 `settle` 里自己开始恢复作业。作业的结果仍在 Control 的 lifecycle 同步中回到 Task：驱动借给 Task 结算所需的能力，Task 每一步先问 Control 此刻的事实（Workspace、Models 与 Account 是否仍认作业解析的目标、Account 是否接纳作业的 provider、从作业捕获的副本重新收窄的过滤），在 `settle` 里对作业结果做一步转换；意图修订号、来源、模型与审批修订号的比较在 Task。重绑基线的确认与候选采纳的确认提交由 Task 交历史写入器抓取，再排到自己的审批 lane。「Session 是否正在关闭」只有一个回答（`sessionState`：无、可用、关闭中、关闭失败），删除、Session 压力、审批切换的恢复、重发输入、审批 lane 的历史作业与 Run 准入都读它，各自决定等待还是失败。Session 正在关闭时收到的消息（发送、编辑、重发、继续上一轮）等关闭结束再开始；关闭开始 30 秒后仍未结束，等待的消息以 `session_releasing` 失败，发送、编辑和重发的保留重试，此后的重发在关闭结束前被拒绝；关闭失败时以 `session_close_failed` 失败。

创建、删除与凭据退休的判断同样在 Task。创建时 Task 决定请求的审批模式对应的 profile、是否委托评审以及是否记住默认值；MCP 拒绝了候选带的 selection 时，Task 去掉它再开一次 Session；Session 名额不够时，由 Task 让出空闲 Session（历史写入器允许为 checkpoint 让出、checkpoint store 就绪时）并决定报 `SessionReleasing`、`SessionReleaseFailed` 还是 `SessionCapacity`。Control 只交入事实，并执行 Task 报告的事：MCP 回收过期目录、释放为该 Task 保留的引用，让出开始时发布 revision。删除是协议单元：释放 Session 是 Task 自己的 detach；记录先离开集合，Control 写不含它的历史（`commit_removal`，连同它拥有的 Automatic Workspace 与该 Workspace 的 Skill 登记）；提交成功后 Task 移除记录，MCP 引用、草稿与 blob 作为叶子 effect 释放；写入失败或结果未知时记录放回并标为删除失败，写入器忙则留待下一轮。Workspace 移除时 Task 同样用自己的 detach 释放其 Task 的 Session。静止 Task 的已退休凭据经 `retire_credential` 释放：Schedule 先准备释放（不能准备时凭据继续持有），Control 清洗 Task 以外的投影，Task 再清洗全部 Task 的投影与保留历史，最后才释放，之后历史 Store 学到不含它的集合。其他随 Run 结束、Session 关闭或候选被拒而释放的凭据，由 Task 先清洗全部 Task，再交 Control 清洗 Task 以外的部分。

接收 metadata 随所有权移入根输入或 additional input，保留 operationId 与原接收时间且只投影一次；展示位置在消息离开队列时确定：开新一轮的根输入显示在该轮开头（编辑重跑仍在被取代的位置），插入的消息取插入那一刻的位置，失败或停止的取当时对话末尾；编辑重跑被接纳时停止的消息取回退后保留下来的最后一轮之后，显示在重跑之前。排着的消息不进入 Run 过程分段。原文复用共享内存预算；附件接收时由 Control 协调一次性 grant 与原件移交 Task，等待期间不得保存栈上 callback 或 grant。未交付资源在取消时由原 owner 清理，已交付原件沿 Task 生命周期保留，清理失败保留原 owner 的有界 cleanup debt。安全历史保存展示记录、执行关联和已确认失败的稳定原因类别。重启时仍在等待的提交转为中断，原始输入不从历史重建。

确认未进入 Run 的失败提交，以及用户停止（Stop 或编辑重跑）时还没开始的提交，可在独立有界额度内保留重建输入所需的数据；继续和重试命令自己的提交不保留，它们离开上下文就没有意义；Task 在失败结算时释放在途 payload，附件条目继续持有重发所需的图片字节，生命周期见[附件能力](#26-文件-attachment-staging)。保留原件移回启动可清理的暂存目录，逻辑上归原 Task 和失败提交独占；保留项继续计入物理容量，正常暂存需要容量时优先整条淘汰。Task 记录挤出、放弃和删除调用同一资源清理，实际删除后才释放额度。显式重发保护来源记录，重新校验 authority 并准备新 payload；新提交接收、原件移交和进程内关联在同一主线程事务完成。新提交进入新 Run 的正常顺序，原历史保留失败原因。失败或结果未知的命令不会自行再次执行。

Task 在调用前预留有界 identity、安全消息投影及独立的原文 owned copy；Agent 调用仍只同步借用输入。原文预留失败必须先于 Core 效果拒绝，拒绝释放候选，接受保留 receipt sequence，合同失败保留 unknown。安全投影归属于原 Run，只供历史展示、对账和权限上下文使用，不能成为执行来源。原文仅在 Host 内存中按 Runtime 共享预算持有，单条遵守普通输入容量，数量与累计字节不得超过 Agent 发布的 Core 上限；Runtime 原文缓存总量不超过累计字节上限，合并临时缓冲另限为一个普通输入。原文不进入日志、Snapshot 或历史，收口和销毁必须清零释放，释放不重置 Core 已接受的累计额度。事件 input_adopted 提供真实 turn 与活动顺序；终态在 event-drain barrier 后以 Agent 权威计数收口接受前缀为 adopted/unadopted，计数无效时剩余记录为 unknown，已知采纳事实保留。仅由计数确认的采纳不伪造活动位置。

自动评审的转人工原因归 Task 的当前请求运行时状态所有，第一次有效结算同时保存原因及已投影的有界理由，后续 worker 清理不得覆盖；身份失效时清理，迟到结果不得创建人工提醒。Control 只报告它实际观察的容量、支持边界、启动或调用失败，不把技术故障当作模型存疑；watchdog 使用取消令牌结束调用仍须保留其 timeout 事实，取消后的模型建议不得生效。原因不新增持久化字段、审计 occurrence 或日志系统；wire shape 由 [Renderer Bridge 合同](renderer-bridge-contract.md) 定义。

自动审批必须完整保留当前 Run 根输入及该 request 创建时 Agent 已确认采纳的追加输入前缀，不得截断当前约束后批准。历史仅收集同 Task 的根输入和 `adopted` 追加输入，只含对话里仍显示的，排除 `pending/unadopted/unknown/transferred`；按真实采纳顺序构成完整 Run 组，从最近历史向前选连续组，首个放不下即停止，再按时间顺序提供。当前请求与当前 Run 优先占用预算，历史在 Host 最后一次脱敏后依据实际 JSON 编码预算保留最近连续后缀，明确给出省略消息数量。省略本身不使请求转人工，不能补猜被省略的授权；历史窗口不能保证包含窗口外的早期限制。当前 commentary 只是既有不可信背景，不加入历史 Tool 输出、自动摘要或 Agent 自选证据。prepare 与接纳 allow_once 时均检查用户正在插入该 Run 的消息（投递意图为该 Run、尚未提交）、该 Run 的已接受未采纳输入和正在进行的 submit 调用，存在任一项则结束自动审核并交给人工；只排到下一轮的消息不改变这一轮，不阻挡自动审批，不等待输入、不重复审核；审核判 deny 时本来就交给人工。插话不能作为权限授权或替代 UI 回答。Core 收下插入的消息（`additional_inputs` 里已有回执 `sequence`、尚未收到 `input_adopted`）之后，这一轮等人或等审核的请求都由 Task 跳过：收下的那一刻处理 Task 已经接纳的请求，之后的请求在接纳时、现有规则答不了之后处理，不出卡片、不通知、不送审。先写 `skipped_for_input` 记录，再调 Agent 的 `cancelUiRequest`，两者同成同败，失败时请求照旧交给人。刚收下消息时不查询执行进程里的请求，它可能是模型看过消息之后才提出的。Stop 沿用独立 abort 入口；Agent 关闭提交窗口并等待已登记调用返回后，才能导出 checkpoint、发起其他 Core 调用或销毁 Session。worker 的退出清理及通知对象仍须保持到最后 lease 释放和全部 worker join；shutdown 关闭所有新 admission。

Task 只在来源 Run 正常 completed、完整事件排空后计数整体可信、Session reusable 且无输出投影故障时，为确定未采纳且原文完整的消息建立运行时接续预留；已采纳和未知消息不带走。停止、失败、中断、预算或轮数停止均不接续。确认采纳的原文立即清零释放，其余原文在取消、失败或目标取得输入所有权后释放。批次按提交 identity 合并全部未采纳原文，以两个换行分隔，分隔符计入普通输入字节上限；批次里有引用时，每条消息各带自己的引用，按顺序逐条写给模型。超限整批结束，不截断、不拆分，每条在共享重发预算内各保留一次重发。每个来源至多尝试一次，恢复或重复 lifecycle wake 不重新激活。

消息可以引用之前的内容（`src/product/task/quote.zig`）。引用是输入的独立字段，和正文分开保存，每段记下来自回复、用户自己以前的消息还是收件箱原文；历史、排队与重发的原文副本、插话和草稿都这样存。标题、搜索、输入历史、「用户写过的主机」和用户指令只读正文，所以引用里的网址和话不会算成用户写的。两者只在交给 AgentCore 时合成一段文字：先逐段写引用，每行（Unicode 换行也算）以 `> ` 开头，再在 `[User message]` 下写正文，引用里的内容因此冒充不了标题行。这段文字不进入历史、投影或日志，上限和本轮预算按它的长度计算。插入运行中的 Run 时 Core 只收一段文字，所以不用 Host context block。

Task 决定等待来源事件、Session 调用、worker lease 与 checkpoint 全部收尾，Control 协调跨对象结果；checkpoint 失败结束本批，等待写入器不是失败（见 §4.5）。有关联待确认 Scheduled occurrence 时，必须先确认原 Run 结果并成功写盘，复用 pending occurrence 与 persistence health，并观察本次确认的明确失败（包括未改变健康状态的分配或编码失败）；不能让后续 Run 替换 Schedule 观察的终态，不等待系统通知送达。失败或未知取消相关批次，恢复存储不复活；无关 Task 不受此门禁影响。等待期间 Task 接收新消息，拒绝冲突的显式新 Run、compact 与 restore，但不伪造来源 Run 的 active phase。收尾完成后，认领与一次普通准入在同一主线程同步完成，不发布中间空闲状态；准入仍检查 binding、工作目录、模型、审批、容量、存储与 shutdown，不能被自身预留阻挡。

Task stop 在同一次主线程事务里结束当时已有等待消息与接续，并请求停止当前 operation。同一窗口、同一连接里 Bridge 按发起顺序把请求交给主线程，所以用户在 Stop 之前发出、晚于 Stop 才送达的消息不存在：它总在 Stop 之前被接收，并被这次 Stop 标为已停止；Stop 之后用户新发的消息是新的意图，等待停止完成，不被旧 stopped/cancelled 终态取消。Stop 时每条排队的消息都逐条留在记录里标为已停止，在重发额度内各保留一次显式重发，可以删除；没有消息放回草稿。「停止本轮并发送」走同一条停止路径，但不结束等待的消息：Task 只在命令指明的 Run 仍在运行、没有在停止或收尾，并且没有结果未知的历史写入时受理（确认前没有消息能开跑，停下也发不出去），先请求停止，成功后才把这条移到队首，其余顺序不变；该 Run 以 stopped、cancelled 或 completed 结束时队列继续，以其他方式结束时等待项照常以 `previous_run_ended` 结束。该 Run 里已插入、未采纳的消息与 Stop 时一样不接续。编辑重跑的消息不是队列项，照旧停止。独立真实失败首次收口时结束当时等待项，原因为 `previous_run_ended`（仅运行时），每条在重发额度内保留一次显式重发；之后新输入不被旧回调追溯取消。指定 Run cancel 的取消意图绑定来源 Run，独立于普通 cancel_requested。有效 Stop、归档、删除、移除 Workspace、关闭 Task、显式退出或 authority 失效，在目标接纳前均结束本批；来源已 terminal 仍可停止预留，旧来源 Stop 不影响已接纳目标。取消只覆盖当时已有的消息，不得恢复旧消息的接续；审批修改保留本批，来源仍在运行时随后接收的插话加入同一批次。隐藏窗口、切页面或 Renderer 断连不取消 Host 意图。来源转入关联与真实目标 Run 在同一候选历史中发布；准备失败且目标回滚时恢复未采纳，普通准入已接纳的目标即使 enqueue 失败也保留真实终态与转入关联。沿用普通 admission 的 best-effort 历史写入语义，不从写入错误推断执行未接纳、不自动重试。目标后续失败或停止不回流来源；未读回执语义保持现状。完成通知只在 Task 停下来等用户时发：一轮 completed 后 Task 马上还有下一轮要跑（已开始的后续 Run、等待中的消息或接续），这一轮先不通知，通知标记也不推进；Task 停下来时，如果没有更新的终态 Run（例如排着的消息在开跑前失败），这一轮作为 completed 通知一次，否则只通知更新的那一轮，被跳过的这一轮不再通知。failed 照常通知；第一次见到 Task 时仍只采用现状、不通知。

结束的一轮能否恢复、怎样恢复（#701）只由 Task 的 `recoveryDecision` 判断，投影和命令接纳都调它，`runFeedback` 只给原因和专门入口。它要求：Task 此刻会接收普通消息（与投影的 `inputAcceptance` 同一份事实，命令接纳时 Control 按同一 authority 重新算出；Session 已 poison、checkpoint 不可读、未登录都不在准入时拒绝普通消息，继续也一样，开跑时再失败），没有活跃操作、审批变更、worker、等待消息或接续；这一轮是最新的、未被取代、事件流已收口、不是显式 Skill 调用（fork Skill 的子 Conversation 已丢弃）；Core 接收了这一轮的输入（`core_received_input`：worker 在 Agent begin 成功、发布 running、调用 execute 之前记下「已交给 Core」，主线程第一次看到它的那一轮生命周期推进把它作为必须提交的变更，与 Run 进入 running 一起写入历史；开跑前停止、begin 失败、executor 未接收时记「未交给」；执行中进程丢失、用户停止都不改变已交给的事实；从不按 phase 名称或 Core 返回码推断。begin 成功到那次提交落盘之间应用崩溃，记录里是未知，按未交给处理；没有这一事实的旧历史一律不给继续；Core 在准入时拒绝或预算拒收的、因放不进模型窗口而没有发送的（模型错误的 `attempts` 为 0）也不算接收），也不是 `conversation_too_large`、`checkpoint_item_too_large`、`edit_and_rerun`；coverage 已结算。被 compact 折叠进摘要的轮次照样给普通「继续」：模型在摘要里读得到这一轮，只有编辑需要原位置。`covered` 且这一轮结束于一次值得原样再发的模型请求时给「重试」（见下段），其余 `covered` 给普通「继续」：一条普通文字消息，Conversation 里有这一轮。`excluded` 给带恢复说明的「继续」：同一条消息，加 Product 用自己的安全历史写成的一个恢复 context block（原话、按 Core 接收顺序即回执 `sequence` 排列的已采纳插话、按顺序编号的每一步工具调用、显示路径；一条插话的采纳结果未知、已采纳插话缺序号或序号重复、原话被清洗或含保留标签、来源链断开、用户的话放不进一个 block 时不给，并说明原因）。消息引用的内容以 JSON 字符串写在那条消息的原话后面，注明来源，每条消息合计至多 2 KiB，去掉保留标签；放不下时只注明省去多少字节，不影响能否继续。每一步写工具名、状态（completed、failed 或 result unknown）、调用内容和结果，都取自已脱敏的工具记录；只写工具名分不清同名的几步，模型可能把已经成功的操作再做一次（#720）。调用与结果是外部文字，各占一行，结果写成 JSON 字符串，不能冒充说明自己的条目；Core 保留的标签只把标签本身换成省略标记，被截断、被遮盖的地方都写明。工具内容再多也不影响给不给「继续」：放不下时先缩短结果、再缩短过长的调用，各留开头和结尾，还放不下就省略最早的步骤并写明几步；文件路径超过额度时只写其余的数量。`pending` 不给。一次继续或重试若 Core 没有接收它的输入，它不代表新的一轮：它的卡片代表它所恢复的那一轮给出恢复（`recoveryTarget`），它自己不保留重发副本，因为脱离那一轮没有意义。命令带来源 Run、用户按下的动作和操作 id；接纳时重新判断，此刻给出的动作和用户按下的不同就拒绝，不替用户换。同一轮只接纳一次恢复，重试与继续合在一起算：已有等待中的恢复，或已有恢复该轮、Core 已接收或仍在执行的 Run 时，同一动作用它的操作 id 回答，另一动作拒绝。恢复说明在 Run 准备时按同一份历史生成，沿 `prepare_run` 的专用恢复输入交给 Agent，Renderer 无法注入 block。Run 持久化 `recovery_source_run_id`，必须是同一 Task 里更早的 Run；继续本身再丢失时沿来源链找回真正的原话并合并链上各轮的记录，链上找不到来源时不写说明。应用重启后，还在 running 的工具记录不进入投影，单独随这一轮保留（`RunRecord.unfinished_tools`），之后每次保存原样写回，说明里带着调用内容标为结果未知；只存了名字的较早历史照旧只写名字。工具从开始那一刻起就落盘（`tool_start` 是 durable boundary），应用在工具执行中崩溃时，这一步才留得下来。执行进程丢失时，执行链路判定的原因沿 `takeLoss → abandonSessionsInRouteRange` 记到这个进程里各 Session 准备过的 Run 上，失联终态先到或后到都一样；只有以 interrupted 结束、原因为 `session_close` 的 Run 发布并持久化它，history 触发器、恢复读取和 Renderer 解码按同一条规则校验。

「重试」把模型服务没有完成的那次请求从现有 Conversation 再发一次，不回滚、不加消息，已完成的工具和已采纳的插话都在历史里，不重跑也不重发。只有失败的模型请求结束了这一轮（`provider_failure` 且有结构化错误）时才给：`timeout`、`connection`、`stream_interrupted` 直接给，`rate_limited`、`overloaded`、`server_error` 只在 Core 报 `retry = retryable` 时给；Product 识别出只有用户账户变化才能解除的第一方原因（余额不足、账号停用、VIP 等级不够）时不给，并发已满不在此列，其余类别给普通「继续」。它用 Task 当前的模型和配置，不用失败那次的。

重试开的是一个没有用户消息的 Run：`RunInput.retry` 不带内容，`recovery_source_run_id` 必填，保存和恢复都严格校验这一点。「这一轮用户要的是什么」只由 `task_policy.requestTurns` 沿来源链回答：第一轮的原话，加上链上每一轮已采纳的插话。恢复说明和自动审批的用户意图都用它；链断开或某条插话的结果不明时，自动审批按 `ReviewIntentUnavailable` 收口，恢复说明按上段的规则不给。其他读输入的地方把重试当作没有内容：标题、搜索、输入历史、对话导航、反馈和复制不为它产生条目，它自己不可编辑；编辑来源那一轮或更早的轮次时，它随之被取代。

重试的 Run 本身按同样的规则再判断：又失败于同样的原因，对它自己给重试；被用户停止，给普通「继续」；执行进程丢失，给带说明的「继续」；Core 还没接收就结束，回到来源那一轮。Core 答复 Conversation 里没有可以继续的内容时（`NothingToContinue`，只在 Product 的判断和 Core 对不上时出现），这个 Run 以 `dependency_contract_failure` 结束、记为未交给 Core，Session 保持可用，来源那一轮从此只给普通「继续」；这个结论从那条 Run 自己的记录推出，不另存状态。等待中或开跑前失败的重试不写入历史：重启后由来源那一轮重新给出。

Product Task 还拥有绑定 Run identity 的 completion receipt。durable `completion_seen_run_id` 只记录 Renderer 已明确观察的当前最新 terminal `completed` Run；Product projection 只在该 Run identity 与 receipt 不同且它仍是最新 terminal outcome 时发布未读 identity。acknowledgement 必须同时携带 Task/Run identity，迟到、重复、其他 outcome、已删除 Task 或已被新 terminal Run 取代的请求无副作用；它不改变 Task `recent_order`。归档在同一 Task mutation 中确认当前 completion。Renderer 只报告中央 Task 工作面是否真正暴露，不从本地缓存、选择状态或时间推断 canonical receipt。

Product Task 集合拥有全局的新 Task 默认 `ApprovalMode`，在 create admission 时由 Task 读取；新 Task 流程成功提交交互式 Task 时，同一 canonical mutation 记住其模式（消息交接建的 Task 不记），并随 Task 历史进行同一次 best-effort projection commit，admission 拒绝、回滚和 noninteractive Scheduled occurrence 均不得改变。历史写入失败不回滚已发布的交互式 Task 或进程内默认值，后续完整 snapshot 按现有恢复规则重试持久化。旧合法历史缺少模式默认值时，从原默认 profile 恢复人工审批或完全访问；不得把新默认值覆盖到已有 Task。

Product Task 持有当前 effective profile、是否采用自动评审、interaction fact 与单调 approval revision；每个 Run 保留创建时的 profile 与 interaction provenance。两处 interaction 的含义不同：Task 上的 `permission_interaction = noninteractive` 只表示这个 Task 是定时任务建的，管它不能切换审批模式、不能接收消息接力这类限制，不表示有没有人在；有没有人在看 Run 上的值——只有触发记录开出的 Run 是 `noninteractive`，用户在同一 Task 里发起的 Run 都是 `interactive`。字段名沿用旧名，读的时候不要照字面理解成「这个 Task 有没有人在」。`ApprovalMode` 从 Task 的唯一 profile 和评审事实派生，不建立平行的模式或委托真源；自动评审选择随 Task 持久化恢复。显式切换在同一 interactive Task、Workspace、Session 和 Conversation 中完成，Manual 与 Automatic Workspace 都适用；noninteractive Scheduled occurrence 不开放切换。新 Task 默认模式仍由 create transaction 独立拥有，已有 Task 切换不改变默认值。模式的产品语义及 Core profile 映射见[产品需求](requirements.md#55-审批与输入)。

审批切换 admission 同时校验 Task identity、binding epoch 与 approval revision，拒绝 stale、并发 mutation、归档、删除和 shutdown。每个 Task 最多持有一个待处理切换意图；共享后台作业容量独立约束实际入队的作业。相同模式无副作用；真正提交推进 approval revision，防止 A→B→A 使旧意图重新有效。人工与自动评审共享同一 Core profile：切到自动评审可以为当前未回答 request 启动一次评审，切回人工立即使旧 review identity 失效并请求取消，保留当前 request，不能等待审核线程退出或接纳已排队的旧结果。离开自动评审同样撤销旧评审资格。跨 profile 调用绑定当前 Run 的控制 lease；保留当前工具、旧请求与输入队列。新 Run 等待已提交模式的终态核对。切换经 Task 的协议推进：驱动每一轮先收审批 lane 的作业、把写入器的事件交给 Task，再对有待处理切换的 Task 逐个 `step`/`settle`；切换的确认提交是 Task 提出的需求，写入器抓取候选后由 Task 排到自己的审批 lane；需要的恢复走下文同一个准入。Control 不再借回调给 Task 收尾切换。

Product Control 在 Core 受理运行中切换后原子提交 Task profile、委托、approval revision 和本次跨 profile 切换所属的 Run ID，保留现有 checkpoint 与覆盖边界。确认提交后发布可再次选择的快照。Run worker 在返回时观察 Core 的实际模式；若退回旧模式，空闲时按最后一次受理的目标重试一次。仍不一致时 Product 提交实际模式并报告失败。随后沿用 Run 的 checkpoint 导出。冷启动按已提交 profile 恢复既有 checkpoint；Core 依据 fingerprint 作废不兼容的 grants。若最近一次已提交跨 profile 切换的 Run ID 超过 checkpoint 自身覆盖的 last_run_id，旧 blob 即使与当前 profile 匹配，也可能含有已撤销的会话规则。恢复时若 Core 报告还原了规则，Host 在候选 Session 空闲、尚未交付前重新提交原 Host rules，并通过 describe 核对相同 Session、模式与递增的 policy generation。任一步失败都关闭候选。该标记记录已提交事实；若进程在 Core 发布前退出，也可能多询问一次。人工与自动评审之间的切换不推进标记。空闲切换仍使用基线导出、官方 mutation、新 blob 与 metadata 确认事务。写入失败须待 Run 静止才回收 attachment 或恢复旧基线。RPC 送达不明或 history 提交结果未知时，阻止冲突准入；保留恢复点，RPC 未获回执且尚无写入 token 时，回收旧连接并按已提交的 profile 恢复；有 history token 时先读回确认写入结果：读回由历史写入器自动排队（一次一个，仍未知则按退避再读），显式恢复动作也可以立即再读。两种情况下均不重放切换或原 Run。已明确拒绝且不被 canonical checkpoint 引用的 candidate blob 交由同一有界 retirement owner 清理；暂时没有作业容量时保留可退休 identity，容量释放后继续清理。审批阶段在尚未入队的作业容量暂满时保留进度，等待完成唤醒。Session 关闭只在 Task 没有 worker lease 时开始，也只在没有时释放，而审批历史写入与读回不经 Session 准入：从关闭开始到其结果收口，不启动该 Task 的审批历史作业，收口后继续。结果仍未知时不得删除 candidate 或旧恢复点。

权限诊断是 Product Task history 的有界审计投影，不是第二个 policy engine。Pending request 与 resolved occurrence 可以投影 AgentCore 已提供的 canonical arguments digest、policy generation 和 candidate/rule identity，并与既有 tool identity、decision source、Session rule 命中和 restore 结果共同用于解释重复请求。Product 不记录原始参数、credential 或可重放 response，不从 digest/tool text 推断 effect，也不自行匹配或生成 grant。

Automatic Workspace record 只有在 owning Task 已物理删除且相关 Run event、worker、Session 和 catalog lease 全部 quiescent 后才能释放。真实目录不因 Task 删除、shutdown 或重启被递归删除，也不能通过扫描遗留目录猜测或恢复 Product record。Task 删除提交后，Application 对它的目录执行一次系统的「删空目录」：里面有任何东西，包括隐藏文件，系统就拒绝，目录保留。启动时同样只删空目录，而且只看默认位置：名字是 Product 生成的编号，没有 Workspace 用它，也不是当前设置的 automatic root。对照只比编号，因为数据目录可能搬过；automatic root 的设置读不出来时这次不清。

automatic-root 配置不进入 `workbench-history.store`、checkpoint 或 file-change blob，也不改变其 schema。A→B 切换后，既有 Task/Workspace 继续使用已记录的 A child，只有后续新 Task 从 B 分配；A 不可用时历史仍可读，但需要该路径的 restore/run 明确不可用。Scheduled occurrence 每次触发都通过同一当前 allocator admission，不在 definition 中固化 automatic root。

### 2.3 Scheduled Task

Schedule aggregate 拥有 Scheduled Task definition、触发游标、occurrence history、persistence health 与 occurrence reconciliation。Application 只提供持久化、wall clock、单一平台 timer、notification 和后台窗口生命周期 capability；它不决定 recurrence、missed occurrence 或 Task admission policy。

到期 callback 只唤醒 Schedule reconciliation，不能直接调用 Agent。一个已接纳 occurrence 必须通过 Product Control 的既有 Task 创建、命名和 Run admission 形成真实 Task，并复用同一 Workspace、ExecutionConfig、Executor、Session、event pump、permission、persistence 与 snapshot 路径；不得建立绕过这些 Gate 的 schedule queue、worker 或 AgentCore 调用路径。

Schedule definition 固定自己的审批模式；每个 occurrence 在 launch 时复制当时的模式，建一个 `noninteractive` 的 Task（自动审批模式同时委托审核），开它的第一个 Run，也是唯一的 `noninteractive` Run。后续 definition update 只影响未来 occurrence，不改写历史 Task。这个 Run 的审批等待归 Task：要人的请求在可通知时开始按墙钟计时（审核期间不计），到 2 小时由 Task 写 `unanswered` 记录并调 Agent 的无人应答出口，Run 继续；Control 按 Task 给出的最早到期时间设一次性计时器（每次最多睡 60 秒），每轮生命周期（以及计划被编辑、暂停、删除时）把每个运行中的定时任务 Task 的计划下一次到期时间按值交给 Task，只给 Schedule 真会触发的计划（后台可用、存储就绪、有执行绑定、没被账号挂起），卡片的截止时间取两者较早的一个。放行失败时保留计时，一分钟后再试。计划再次到期而上一轮的当前 Run 还在等审批时，Schedule 只做纯查询和登记：登记交给 Control，Control 在下一轮生命周期开始时按值交给 Task，Task 在自己的协调里结束那次等待；Schedule 推迟本次、60 秒重试，不跳过；重试时只要还是那次触发自己的 Run 在跑就继续推迟，换成用户在这个 Task 里发起的 Run 挡着时照旧跳过。Schedule 从初始 Run 读取终态和「有步骤未获批准」（是否有 `unanswered` 记录），按[定时任务产品规则](requirements.md#511-定时任务)结算，不再因为权限进入 `needs_attention`；旧版本留下的 `permission_required` 记录照旧可读。

Schedule 只持久化已提交的 occurrence 与 Task identity，不持有 Product Control capability、可变 Task 指针、API credential 或 live Session。Task launch 的明确失败按 occurrence transaction 收口；结果不确定时不得重放可能已经创建 Task 的 launch。 已确认持久化的启动拒绝只影响该定义，其他到期计划继续由共享 timer 调度。真实 Task 一旦已经创建，其 identity 必须先保留在 Schedule 的 live candidate；后续 Schedule commit 失败时保留该 candidate 并关闭 timer，显式 recovery 可提交当前真相，进程重启则由 durable `claimed` fact 收口为 `host_interrupted`，两条路径都不得重复 launch。Task 仍存在但未 terminal 时跳过，Task 已永久不可用时把该 occurrence 收口为 `unavailable`；单条不可用记录不得阻塞后续 occurrence reconciliation，也不得伪装成 Task 执行失败并发送失败通知。系统通知只消费已提交的 occurrence/Task terminal fact，通知失败不能回滚产品事实或伪造 Run cause。

触发分两步。Schedule 在自己的事务里只做准入判断、预检与持久 claim，把这次 occurrence 记成内存里待启动的 claim 后返回，事务中途不建 Task、不开 Run。Product Control 在 Schedule 的调用返回之后、同一个顶层调用里执行启动：定时触发紧跟 `onTimer`，立即运行紧跟 `runNow`，所以立即运行仍然回答它开出的 Task。启动由 Task 自己建 Task、决定绑定计划与续期、开 Run，Control 做 required 提交，再用 `settleLaunch` 把结果交回 Schedule 收口；claim 与收口之间崩溃，按上文的 `host_interrupted` 收口。Schedule 给 Control 的回调只有查询与一次登记（上一轮的 Run 在等审批时登记其计划已到期），预检结果是封闭的 `ready | wait | retry | out_of_memory`；启动失败的原因由 Control 保留，Schedule 只记 occurrence 的原因。定义的标题与指令规则（去首尾空白、上限、标题不含控制字符）和上限都在 Schedule：Store 在 create、update 时规范化并检查，restore 用同一规则检查，不合规则的磁盘定义与其他非法条目一样算文件损坏：另存整个文件，从空状态开始，并告诉用户。

Schedule 的可执行定义保存 `ModelRef + source_generation + protocol` 和推理强度（`KeptReasoningEffort`；旧文件里没有，由启动时[补上](transition-compatibility.md#旧任务和旧计划的推理强度)）。页面选的档位要在这个模型的可选档位里；请求没带档位时，计划的模型没换就保留原来的，否则从 Models 抄上次选的；对话里新建的计划用那一轮 execution 里的模型和档位。三种情况都不改 Models 的记录。Product Control 在每次 mutation 的明确改选及 occurrence 前按该项来源、模型、source generation、目录 membership、授权与 protocol 校验并 resolve；不比较起始偏好、不保存 Product execution generation。更新请求的 modelSelection 必填但可为 null，null 精确表示保留该 item epoch 下的原绑定；创建必须为非空目标。绑定由 Product Control 的一个判断回答：一次 Account 采样（只读 `Use`）加当前目录，给出 `run{目录代次} | wait | hold{signed_out | other_account} | skip | stop`；Models 只报目录事实（不可用、来源已变、模型不在、在且带协议），Metask 来源已变即账号不符，Custom Provider 来源已变即永久失效。Schedule 只在到点、立即运行或用户命令点名某项时按结论转换；Models 与 Account 的提交只重排定时器（hold 不排），不写盘。改变 Custom Provider 来源身份的命令（换 Key、改地址或协议、删除）提交时只对该来源判 stop，`update`/`setEnabled` 只判本项。坏了的 `models.json` 另存后，绑定其中来源的项按目录事实答来源已变，到点时停。认领后的启动按判断给出的目录代次解析，不再判第二次；Task 自己的准入照旧读 Account。同一结论按项投影给 Renderer，不落盘。timer readiness 按每项计算，失效项不阻塞其他项。

完整 resolve 的瞬态拒绝只为该计划设置进程内重试时间，既不推进游标、写入 occurrence 或使定义失效，也不阻塞其他计划。Host timer 自动重试仍符合准入条件的计划，恢复后按既有规则仅接纳最新的到期点。来源或授权事实刷新、明确编辑可清除重试等待。共享 Task 历史 writer 暂不可写时，自动触发在 claim 前等待 writer 恢复，不消费到期点或重置其他准入退避；立即运行返回暂忙，由用户显式重试。claim 提交前必须完成启动后结果收口所需的内存预留。occurrence 结果只观察它创建的 Task 的初始 Run；后续用户 Run 不得替换待提交的结果。中断恢复必须处理全部未收口 claim；恢复准备失败也不得重新开放 timer。

日历时间的产品语义以[产品需求](requirements.md#511-定时任务)为准。Schedule 以 Gregorian 本地时间计算，支持 Unix seconds `1..253402300799`（截至 9999 年）；各平台使用同一 checksum-pinned IANA 数据和时间库，不读取系统规则计算计划，也不从系统时区推断或伪造创建 identity。canonical schema 1 以可选创建时区和独立 calendar recurrence 扩展，原有 once/interval 的字段及语义保持有效。自动 occurrence 的消费边界必须独立于有界历史持久化并保持单调；编辑、规则变更、暂停恢复及重启不得让未来游标回到已消费边界以内，已消费的单次计划不能因改名或恢复再次计时。旧记录缺少独立边界时，只依据仍保留的 timer occurrence 恢复边界，并纠正旧编辑/恢复路径回退的游标，不能据此丢弃定义。平台相对 timer 必须定期复核 wall clock。

启动时计划文件坏了按[数据存储规范](data-storage.md#5-读不了怎么办)另存，再安装空的当前 store，以前的计划不再触发；读不出来时本次不触发也不写文件，不提供恢复动作。显式恢复用于提交失败、结果不确定或另存失败：校验全局 snapshot revision，原文件坏了的先另存，再提交内存里的计划。只有提交确认后重新开放 mutation 与 timer；另存的副本不进入 decoder 或自动迁移。

Schedule store 保持 canonical `schema_version = 1`，严格保存 `ModelRef + source_generation + protocol`，删除 global selection revision。被替代的旧格式也按坏文件处理，无转换、双读或重放；失败保持真实错误。当前格式的提交、未知结果与显式恢复仍由 Schedule owner 处理，不用起始偏好作为恢复依据。Models 启动时对 Metask 来源代次的改写只替换绑定中的代次，不改 epoch、启用状态与健康；已经 needs_attention 的定义不自动恢复。[计时边界补建](transition-compatibility.md#定时任务计时边界补建)登记在过渡兼容，删除条件见该文。

#### 在对话里管理

Run 的 `ManageScheduledTasks` 调用由 Product Control 的 `scheduled_task_requests` 接住：回调线程只把调用放进有界信箱并唤醒主线程，从不等它；主线程在 `drainAgentEvents` 的事件处理之后逐个回答，经 Task 交回执行进程里等待的 Session。回答用的是定时任务页的同一组入口：`createScheduledTask`、`updateScheduledTask`、`setScheduledTaskEnabled`、`deleteScheduledTask`，校验、持久化与 epoch 并发保护都与页面相同；列出读 Schedule 的只读视图，标题与指令按页面投影的方式隐去已知凭据。

审批卡、审核器和执行都经同一个 `plan` 得出一次调用要做什么。Run 的模型和推理强度取自 Task 的 execution；审批模式上限是 Run 接纳时 Task 的模式（只在内存中记在 Run 上）与当前模式中较窄的一个，所以用户在卡片挂着时把 Task 改宽，建出的计划也不会比卡片显示的宽。系统时区由 Application 经端口提供，每次读取；对不上固定 IANA 集合时不猜。Task 在请求需要卡片或审核时保存参数副本；Control 在 lifecycle pass 中、审核准备之前写好卡片的 presentation 与审核器的 Host 事实，按值交给 Task。修改和删除提交列出时的 epoch，epoch 只在编辑、暂停、恢复时增加，触发运行不改变它。工具卡从历史里这次调用的结果投影，不另存记录。

### 2.4 Skill authority 与本地资产

Product Skill aggregate 拥有本地资产 inventory、management transaction、enablement policy、Workspace catalog authority 与其持久化健康。Agent 拥有 AgentCore catalog acquisition、opaque lease 与运行时 catalog identity；Application 只注入 FileStore、受限文件能力、原生 picker 和经过验证的内置 Skill 根。Product Control 负责 Workspace/Task authority、shared Executor admission、全局 revision 与完整 snapshot，不读取 Skill 内部 state 或拼装物理路径。

Manual Workspace 登记和启动恢复只建立目录身份与授权记录。工作台快照的目录行只承担摘要展示。Composer 或管理页选中一个范围时，Control 使用该范围的 CatalogJob 在共享 Executor 上取得结果。同一范围和查询代的消费者共用一次扫描。最后一个消费者离开时释放 current snapshot 与 Agent lease，再次进入从 loading 开始。Run 准备和资产验证可以独立持有该范围至操作收口。Task 已绑定的执行快照依其自身生命周期释放。启用设置按目录身份保存，读写均以文件的实际编码字节为界。

本地导入准备由 Skill aggregate 有界持有一份：来源 locator、解析后的唯一 root、源摘要、元数据、目标 scope/epoch、目标 inventory identity 与实际内容摘要，以及单调 revision。准备、改选目标和放弃均不修改 canonical 文件或 durable inventory；准备允许已有 Task 运行，只投影正式提交的当前 blocker。改选 scope 必须复核来源并重新观察目标，产生新 revision；提交仅接受该 revision 与明确的 create、managed update 或未登记目录替换确认。managed update 保留 install identity，不能通过同名重新安装建立第二条记录。

正式提交由 Product Control 先同步生命周期并验证 scope、Task 静止与 Skill mutation admission，再由 Bridge 消费连接授权，在同一 owner 调用中交给 Skill 原有 transaction。Skill 重新核对来源 root/摘要和目标 identity/内容；变化必须重新准备，不能把旧确认应用到新字节或新目标。准备的连接撤销、替换或进程结束释放其临时资源；已经发布的 transaction 继续沿现有精确 catalog reconciliation 和恢复规则收口。当前/最近导入结果是进程内有界事实，读取只投影，不推进验证、恢复或重放导入，也不改变持久化 schema。

内置来源根与可选的组件 source lifetime 在 owner 线程作为一对输入捕获到 catalog job，排队前复制路径并保留引用。之后替换来源只影响后续捕获，不能让旧 job 使用新版本的 lifetime。查询期间由 job 保留资源，成功后由 [Agent catalog lease](agentcore-integration.md#skill-catalog-ownership) 接续；排队拒绝、取消、检查失败、stale completion 和 shutdown 都必须释放各自拥有的引用。旧组件的文件删除不能依据 Task 历史或绝对路径文本推断引用；只有进程内引用静止后才能回收。 来源切换由 Product owner 线程接收已验证的根与同一个 lifetime；切换前检查 shutdown、相关 request generation 容量及未完成的资产 reconciliation，拒绝时保留旧输入。成功时推进正在使用的 personal 和已授权 Workspace 的查询 generation，使旧 completion 失去提交资格，并合并后续发现 intent；不修改已有 Task 的 pinned authority，不重放工具。Application 保留旧 current 引用到该 handoff 成功后再退休。

Skill 持久记录只按 Workspace id 归属；`skill-enablement.json` 与 `skill-management.json` 保持唯一 canonical `schema_version = 1`，格式原地硬切，不持久化 Workspace epoch，严格解码当前格式，不存在旧格式 fallback、折叠或迁移。能读取但无法按当前格式解码的数据失去 authority：按[数据存储规范](data-storage.md#5-读不了怎么办)另存原文件，store 从空状态继续，并在同次启动中以 atomic replace 写入空的当前格式；两步都成功才是 `ready`，任何一步失败均为 `corrupt`，文件读取失败为 `read_failed`。Workspace epoch 只做 command、job 与 completion 的 freshness 校验，移除开始时推进、不回退；任何路径都不得用 epoch 推断记录归属。身份连续性由 Workspace identity allocator 保证：启动时 allocator 必须高于有效 Skill 记录引用的最大 id；两个 Skill store 只要有一个是 `read_failed`、`corrupt` 或 `outcome_unknown`，就不能证明 canonical 中哪些 id 仍有 authority，此时禁止分配任何新的 Workspace id（Manual 与 Automatic），`newTaskAdmission` 与 `automaticWorkspaces` capability 同步发布不可用，只允许重新授权已存在的 record，直到后续启动严格读取或替换成功。普通 mutation 的 `write_failed` 仍保留已知的内存与 canonical id authority，不阻止分配新 id。记录只在隐藏 record 被 slot 复用、id 永久退出 registry 时退休：复用前 Control 先确认两个 Skill store 均为 `ready` 或 `unavailable` 且该 id 没有 durable transaction，否则保留隐藏 record 并按既有容量规则拒绝新增。退休只删 policy/inventory 记录，不触碰目录；各 store 独立提交，失败按各自 health 规则冻结。没有已注册 owner 的记录不可管理，也不做任何启动时的归属推断或清理。

Personal 或 Workspace 的 committed Skill authority 必须不可分地拥有 immutable catalog snapshot、policy revision 与对应 Agent lease。catalog acquisition、policy mutation 或本地资产 reconciliation 先形成完整 candidate，并在提交时重新校验 Workspace identity/epoch、catalog identity、policy revision、相关 active operation 与 shutdown。stale candidate 只销毁并释放 lease，不安装、不自动重试。

Enablement mutation 先构造受影响 authority 的完整 candidate，再提交无 secret policy store，最后 no-fail 替换 committed authority。明确 write failure 保持旧 authority；outcome unknown 必须冻结新的 Skill authority mutation 和 Skill admission，不能降级为全启用。尚无 committed authority 的 Workspace 不得锁死无关 scope 的 mutation，但以后取得 catalog 时必须按最新 committed policy 编译。

交互 Task 的 Skill authority 在每个新 Run 的准备边界自动更新。Product Control 在消息接收、必要的 Conversation 恢复或模型切换完成后，以 owning Workspace 的 root/home/epoch 查询当前目录并应用 committed policy；只有 Session 空闲、原 Run 等共享 Session 的 operation 已收口时才原子绑定 catalog 和 grants，再创建 Run。已经接纳的 Run 与其插话保留原绑定；排队输入和自动接续形成新 Run 时重新准备。相同 catalog/selection 不重复绑定：是否相同由 Task 判断，Control 只提供 Skill 的当前目录、授权与投影预算，Task 自己保留安装的副本。Conversation recovery 不以 Skill readiness 为资格，恢复事务保持原有能力上限，新的运行准备在恢复安装完成后独立进行。Schedule 不因此取得 Skill 或启动 catalog job。

Composer 的下一轮候选来自 owning Workspace current authority。个人 Skill 安装或卸载后，当前 Composer 订阅的范围自动重查，其他空闲 Workspace 在下次读取或准备 Run 时重查。未选工作目录的新任务草稿使用 personal current authority 发现候选。带 Skill 版本对的 Automatic Task 创建请求先校验该 personal 版本对，再分配工作区。Task 仅在进程内保留该版本对，首条接纳的消息消耗它。匹配该版本对的首条 Skill 消息以当前 personal catalog 验真并捕获逻辑选择，随后按已有 Run 准备流程在 owning Workspace 下查询、重新校验并绑定执行授权。Session 的 pinned snapshot 只表示当前安装的执行绑定，不要求用户手动推进。显式 Skill 消息（含带所选 Skill 的附件消息）先按用户看到的 revision pair 和 concrete identity 验证，再捕获 Core 提供的逻辑 policy key、参数定义与 owned 参数；附件消息不带参数，参数定义变化不阻止它执行。运行准备从当前 resolved winners 编译该逻辑选择，不根据显示名称或文件路径猜测。内容更新或无关目录变化可自动跟随；参数定义改变须保留输入并要求检查，禁用、删除或冲突不得执行。历史 Run 保存实际执行的身份与 revision，不重写旧历史，也不恢复或重放未执行的原文。

每条待执行输入只登记一次有界准备，按 Task/binding、Workspace epoch、来源与 policy 代次接纳查询完成；过期结果只释放。查询失败不能把 last-good 绑定当成更新成功：显式 Skill 输入（含带所选 Skill 的 multimodal）失败并保留安全展示，普通 Text/multimodal 只有在可靠撤去 Skill grants 后才可继续；Session mutation 的合同失败按其真实生命周期收口。空 grants 是授权收缩，不伪造查询成功的空 catalog。停止、删除与 shutdown 撤销准备意图并收口 jobs/leases，不分配虚假 Run identity。

本地资产 import、reimport、uninstall 与 retry 使用同一 staged transaction：preview capability 绑定 source、内容摘要、目标 scope 与有效期；commit 重新校验 capability、目标 Workspace authority、冲突 generation 和相关 Task quiescence；publish 后必须完成 Agent catalog reconciliation。卸载备份保留在同一管理根中、技能发现层级之外，由事务记录定位。明确且可归因于候选的失败回滚 candidate/backup；catalog 暂时不可验证时保留可恢复 transaction 并发布 `pending_verification`，不能声称 ready。恢复只能完成或回滚已登记 transaction，不扫描、接管或删除 canonical root 外的目录。

恢复 durable `prepared` transaction 时，只有 transaction 记录了 backup 才检查 target/backup 物理状态：target 存在且 backup 不存在表示 rename 尚未发生或回滚已恢复；target 不存在且 backup 存在时必须先原子恢复 backup，再幂等删除未发布 candidate；两者同时存在或同时缺失必须保留全部 artifact 与 transaction 并 fail closed。fresh install 没有 backup，target 与 backup 同时缺失是正常的未发布状态。恢复磁盘事实后才能清除 transaction 或临时 inventory owner；任一步持久化结果不确定必须将 management health 置为 `outcome_unknown`，明确写失败置为 `write_failed`，两者都阻止后续 management mutation，直到重启严格加载 canonical 后重新尝试恢复；不得用当前领先于磁盘的内存 phase 开放普通 mutation。状态/phase 或 health 的变化均通过 Product revision 发布，即使原操作仍返回错误、或资产已从内存清除。

文件事务明确失败后，在仍持有该次授权 root 且 inventory 可信时，只对失败 install_id 尝试一次既有 phase 恢复；失败不自动循环。`pending_verification` 只适用于 state 与 `reconciliation_pending` phase 同时成立的资产，其余有 recovery 的资产派生为 `recovery_required`；包括已 `reconciled` 但清理文件尚未完成的情况。现有 Retry 按同一判定进行物理恢复或登记新的精确 catalog verification，不能把恢复成功当作验证成功。物理恢复仍要求当前 root authority、相关 Task quiescence、无 active reconciliation、目标 scope 无 job/reschedule 与未 shutdown。资源、目录访问和时钟失败保留事务，不误改 canonical health。启动/重新授权恢复与显式 Retry 共用同一物理 phase 实现；不重新加载并替换飞行中的 inventory。

Product Skill 只授权标准 `.agents/skills` 与内置来源，不发现 Claude/Codex 专有目录，不再读取或写入旧 `skill-sources.json`；旧文件留存，不形成当前 authority。根检查在有界 worker 中执行，仅授权固定相对目录；缺失根可缺席，不可读、不支持类型或变化的根不得静默跳过后发布部分 authority。AgentCore 独占 Skill 解析及 winner/conflict 判定，Product 不实现候选 fallback。

内置来源根由 Application 按可执行文件位置在应用资源目录里取得并 canonicalize，开发构建与安装版同一布局（见[内置 Office Skill](#内置-office-skill)）；Product Skill 以固定 source instance ID `metawork.builtin`、个人归属的 additional source 参与 personal 管理查询和已授权 Workspace 查询。该根不属于管理 inventory，不复制到用户 Skill 目录，不授予 import/reimport/uninstall 文件权限；同名冲突与 Workspace 优先级仍由 AgentCore 裁决。Application 保持借用路径到 Product shutdown 完成，catalog job 在排队前复制根路径并独立持有；配置的根缺失、不可读或不满足 canonical directory 约束时整个查询失去 authority，不发布部分 catalog。未配置时不推断安装路径或启用其他来源；该开发入口不形成 release 安装包承诺。

Automatic 的交互式 Task 在 Workspace 授权有效、epoch 匹配且 Task 尚未进入删除流程时，可由 Composer 查询或刷新其 Workspace 的 Skill 目录，包括重启后尚待恢复 Session 的历史 Task。发送时由输入队列推进 Session 恢复，再按 Run 准备流程校验并绑定 Skill。它只消费个人标准根与内置根，按 User policy 编译 resolved winners；workspace-local winner 或未知 provenance 必须禁用，不能选取被它遮蔽的个人候选。工作文件、ZIP 解压目录和其中的 SKILL.md 都不构成 Skill 授权；Automatic 不开放项目 policy override 或安装/卸载管理权限。初始准备、显式 refresh 和 job completion 都重新核验 owner、epoch、来源根、policy 与投影容量。删除撤销查询 authority，并等待 catalog job、Session 与 Task worker 静止后才提交 Workspace record 退休和 Task 专用原件/artifact 目录删除；Automatic 的实际工作目录继续遵守既有保留合同；shutdown 先停止 admission、join jobs，再释放全部 catalog lease。

每个查询 scope 至多保留一个 job 与一个 latest reschedule intent。内置来源替换时即推进 request generation；旧 generation 或 Workspace epoch 的结果只释放，不得因 A→B→A 恢复同值而发布。shared Executor 的 QueueFull 保留 intent，沿既有 completion/wake 与 Control sync 有界轮转重试；其他错误结束该次准备，后续显式输入或重查可以重新请求，不增加 timer、watcher 或无限自动重试。管理发布只验证精确资产 scope，并标记依赖它的 current authority 需要重新查询；个人变更不能遗漏已授权项目，也不主动重扫全部项目。选择器打开和新 Run 准备通过同一 query 路径发现外部文件变化；普通查询不得完成管理 transaction。

管理资产关联必须同时证明 query purpose、provider、固定 source identity/scope 与 invocation，不能仅凭同名 winner 借用外部来源的健康、policy 或文件权限。管理记录与同名 external winner 可同时存在。验证 job 绑定 install identity、operation、scope/epoch 和 request generation；普通刷新不得完成 pending transaction，取消只清理匹配的 active verification，不丢弃 durable pending。发布验证还必须核对授权目标的实际 package 与 candidate 摘要；卸载验证证明该精确管理目标不存在，不要求其他来源的同名 Skill 一并消失。未登记的个人 Skill 仅可按当前目录 revision 与确切贡献身份移除个人共享根内的直接目录条目。Host 以不跟随链接的方式打开管理根及目标。卸载由临时 inventory 记录复用同一文件事务，回滚时恢复目录并移除临时记录。

#### Office Python 组件

组件身份由目标架构、组装布局和所选上游输入摘要决定。应用升级而输入不变时复用原代次。安装失败保留原来的已发布目录；重新安装产生新代次。

职责分两层：

- **Product**（`src/product/office_component.zig` 的 `Runtime`）：管阶段、原因、revision、当前作业和用户动作，只在主线程运行，不做 I/O。它由 Product Control 持有，状态变化的日志也由 Product Control 写；Application 经 `office_component.Management` 的 recover、request、report 三个入口调用它。动作按 revision 提交，通过后交给 Application 一个作业：恢复、安装或取消，每个作业有自己的 id。Application 的汇报按作业 id 认领，不是当前作业的汇报一律丢弃。重复的安装请求共享正在运行的作业；作业结束后才到的取消不接受，状态也不退回。
- **Application**（`src/app/office_component.zig` 的 `Installer`）：只跑作业，不判断状态。它在一个 worker 上逐文件下载、核对长度与摘要、在本机组装、验证清单及导入后原子发布，并经主线程唤醒汇报各阶段、进度和结果；进度每秒最多唤醒几次。核对过的输入以 SHA-256 为名留在组件目录的 `downloads/` 下，取消或失败后再装只下载还没有的文件，已有的重新核对长度与摘要后直接用；下载中的文件是 `<sha256>.partial`，不续传，再装时删掉重下。锁里没有的文件每次安装前删除；代次发布后，或启动时已就绪，整个 `downloads/` 删除。导入检查加载 python-docx、python-pptx、openpyxl、XlsxWriter、lxml 和 Pillow 的二进制模块。Application 的 `Coordinator` 只把命令交给 `Installer`、把汇报交回 Product，自己不持有状态。
- 取消与切换当前代次在同一提交边界排序：替换 `current` 之前收到的取消使作业结束为已取消，之后收到的不再生效。

下载规则由组件自己的模块（`src/app/office_component_download.zig`）负责。调用方只交出锁定的输入和来源，不交出地址。自家下载站不跟随跳转；只有上游 GitHub 的运行时归档允许跳转一次，并且只能跳到 `release-assets.githubusercontent.com`。下载站可用时，上游一个请求都不发；下载站不可达或字节不符时，才读同一文件的锁定上游地址。

组件保存在数据目录的 `components` 下，该目录与其他状态目录一样对 built-in Write/Edit 关闭。启动时组件先显示校验中，由 worker 在安装锁内完成恢复后再报告结果：

- 收拾未提交的 staging；
- 把带产品归属标记、空闲的旧代次先改名为退役名再删除，删除中断留下的退役目录在下次启动时删除；
- 检查已发布的代次，全部通过才是就绪：`current` 指向有效；归属标记和清单的摘要与锁一致；清单里每个文件都存在，大小与组装时记录在清单旁的一致；没有清单外的文件。这一步只取文件元数据，不读内容；
- 从未安装过时尽快落到「未安装」。

启动线程不等待这些工作。完整的内容摘要只在这几个时机计算：组装完成、发布之前；修复时；安装时复用已有代次之前。修复和安装都先对已发布的代次做一次完整校验，通过就重写清单旁的记账文件、直接就绪，不再下载；失败才重新下载组装。记账文件整份替换写入，内容不变就不写。安装后内容被改动但大小不变的情况，启动时有意不检查，留给使用解释器时发现。Shell 启动的解释器仍在使用旧代次，或宿主无法确认代次空闲时，须保留整个目录到后续启动。解释器自己写在 `__pycache__/` 下的 `.pyc`（包括写入中断留下的 `.pyc.<数字>` 临时文件）不在清单内也不算损坏，其他额外文件仍判为需要修复。运行时归档里的 pip、ensurepip 以及 `bin/`、`Scripts/` 下的 pip 启动脚本不解包、不进清单，脚本装不进别的包，也就不会因此把代次弄成需要修复。运行时归档自带的 `__pycache__/` 字节码不解包、不进清单：它头部记的是构建机上的源文件时间，解包后必然过期，解释器不带 `-B` 运行时会原地重写，若在清单内就会被判为损坏。下载地址、解释器路径、文件内容均由 Host 持有。

发布时 staging 改名为代次若被扫描或索引程序暂时占用而拒绝，有限次退避重试，总时长有上限；只有替换 `current` 才是提交。失败原因按发生的步骤区分：

- 下载失败为 network；
- 本机步骤超时为 timeout；
- 系统拒绝运行解释器为 blocked；
- 组装脚本按退出码区分归档无效、磁盘已满与存储失败；
- 解释器无法完成步骤为 imports。

取消和退出应用会立即结束正在运行的子进程。

作业以就绪结束时报告它核验的代次名：恢复报告已发布的代次，复用报告完整校验过的代次，安装报告刚发布的代次。Product 的 Runtime 只在就绪期间持有这个代次名，任何作业开始或以其他结果结束时丢弃。Product Control 经 Application 交出的 `office_component.Jobs` 端口运行 Runtime 开始的作业，并按代次名取解释器的绝对路径；Installer 只回答它最近收取的作业核验过的代次，其他代次名一律没有路径。Task 卡片上可做的动作由组件决定（`Runtime.offers`）：照状态允许的动作，但不提供重装，取消只针对安装作业，不取消启动校验；没有 Application 端口时一个都不提供。作业被取消时，Runtime 记下它走到的阶段（下载、校验或安装），直到下一个作业开始。

##### 首次创作的下载确认

`LoadPythonRuntime` 的答案在 Product 准备一轮的 Office 效果时冻结（`src/product/control/file_readers.zig`）：组件就绪时为解释器绝对路径与组件版本，否则为阶段与原因，并按这一轮的 `permission_interaction` 记下是否有人回答。回调线程只读这份冻结值，不碰 Product 状态，不等主线程。冻结值可能过时（本轮期间组件在别处装好）：模型拿到的是未就绪，卡片显示的是实时状态，多一次点击，不出错。有人回答且未就绪时，回调把 `(task, run)` 放进 Control 持有的交接信箱（`control/office_handoff.zig`）并唤醒主线程；主线程持锁只为复制已排队的请求，所以回调不等主线程的工作，信箱已满才丢弃，模型仍得到状态。用户拒绝后 Control 把这一轮记进同一个信箱，这一轮之后的调用得到 `declined`，不再发起请求。

请求属于 Task（`src/product/task/office_request.zig`），只在内存：哪一轮发起，状态为未答复、已拒绝、已继续或已作废。Control 在每次生命周期 pass 排空信箱，把请求交给 Task；Task 只为最新一轮保留请求，同一轮再次发起不改变已有答复，只有已作废的请求在它那一轮仍是最新一轮时可以重新打开。请求有效的条件由 Task 判断：未答复，是最新一轮的且这一轮仍在投影里，这一轮在运行或已正常完成（停止、取消、中断、失败都使它失效），Task 打开、未归档、未在删除。Task 在接收任何普通输入（包括并进当前一轮的消息）、归档和开始删除时把请求作废，之后取消归档或消息失败都不会恢复它。拒绝只在组件未安装且不忙时提供。继续要求组件就绪、发起的那一轮正常完成、Task 空闲，共享会话还要现在可以发送；Task 在同一步里把 Renderer 给出的句子当作普通输入接收（与发送消息相同的检查，操作以该轮命名）并标为已继续，接收失败时状态不变。投影里的 `continueBlocker` 用输入框的接纳原因（`inputAcceptanceReason`、Metask 输入阻挡）预告会被拒的继续；被拒的答复由 Task 记 `office.request_refused`，输入接纳失败照普通消息记 `input.rejected`。组件的事实（是否就绪、是否在忙、是否未安装）由 Control 按值交给 Task。

用户的答复经 `metawork.office.answerRequest` 进入 Control：下载、修复、取消先问 Task 请求是否仍有效（只读查询），再由组件按用户看到的 revision 决定是否接受，Control 只运行组件开始的作业；没有 Application 端口时不接受。Control 发布 `context.officeComponent`（组件状态与卡片可做的动作）和 `taskPage.officeRequest`（Task 按自己状态算出的卡片）；进度变化只使 context 块失效，阶段变化使全部块失效。应用重启不恢复请求，也不重放输入。

#### 内置 Office Skill

普通 Office 读取由 Product 冻结本轮授权的附件原件和 Workspace 文件范围，Application 在 worker 上有界读取 OOXML 部件。创作依赖和 Skill 状态不影响读取。

内置 Skill 随应用安装：安装包在应用资源目录放 `skills/office/SKILL.md`（macOS 为 `Contents/Resources`，Windows 为 `bin` 旁的 `resources`），构建在可执行文件的同一相对位置安装同一文件，开发与安装版读同一布局。Application 启动时从可执行文件位置推出 `skills` 目录，核对 `office/SKILL.md` 是非空普通文件后，把规范路径作为内置来源根交给 Product；缺失或不完整时记 `app.office_skill_unavailable` 并且不交内置根，其他 Skill 来源和读取照常可用。运行中内置根打不开（例如应用被移动或替换）时，目录查询只少掉内置 Skill，个人和项目 Skill 照常返回，每个内置根记一次 `skill.builtin_unavailable`；标准默认根被挡时仍拒绝返回部分列表，只有内置根例外，因为它跟着应用走，不归用户的 Skill 目录管。启动不写数据目录，也不做内容发布；内置 Skill 只随应用版本变化。

`office` Skill 只有一份说明，不带脚本、格式参考或私有环境：读取文字交给 `ReadOffice`；`ReadOffice` 不返回的版式、样式、形状位置、图表等的分析，以及创作和整表计算，都用 `LoadPythonRuntime` 返回的 [Office Python 组件](#office-python-组件)解释器运行脚本；保存后用同一个库重开、用 `ReadOffice` 回读核对再交付，并说明仍需视觉确认或公式重算的部分。

旧版本把 docx、pptx、xlsx 三个 Skill 发布在数据目录的 `builtin-office` 下，并让模型经 Shell 在用户级 `OfficeDependencies` 目录准备私有 Python 与 Node。两者都不再使用。`builtin-office` 每次启动在后台删除（见[过渡兼容](transition-compatibility.md#旧版本留下的程序目录)），删掉之前仍按 MetaWork 数据目录保护和判定敏感读取；`OfficeDependencies` 在数据目录外面，不自动删除。旧版本对 `docx`、`pptx`、`xlsx` 的启用偏好不转给 `office`：这些记录原样留在 `skill-enablement.json` 里，没有 Skill 用到它们，`office` 按默认启用。以后装了同名的个人 Skill，会沿用这条旧记录。

### 2.5 MCP authority

Product Control 拥有 MCP Desired Registry、connection approval、OAuth consent、credential locator、Runtime Manifest、Admission Authority、mutation/recovery 与 Task admission。Agent 拥有 connector/backend 生命周期、AgentCore descriptor、declarative Runtime apply、Activation、catalog 与 Selection。Application 只执行 child、network、系统 credential、OAuth、HTTP auth snapshot 与跨 owner coordination，不拥有 MCP JSON-RPC、产品状态或 admission policy。Account 与 MCP 不共享 ownership、credential service 或 persistence。

#### 对话里的添加、列出、删除与首次工具授权

Product MCP 拥有 `ManageMcp` 的进程内入口：添加、删除各一个容量一的信箱，以及主线程发布、回调线程只读的目录。Run admission 冻结窄 capability，Task owner 校验来源 Task/Run 有效性。Agent 在锁外解码有界请求；callback 只在短锁内按目录检查名称、转移 owner 并保留名额，解锁后 RequiredWake，不等待主线程；列出只复制主线程最近一次发布的列表。目录与列表在 MCP 状态变化后由主线程重新生成，列表沿用 MCP 视图对行的同一组推导（运行状态、新 Task 可用性、认证状态、诊断原因），只含公开事实：名称、传输方式、HTTP origin 或 STDIO 可执行文件、工具数和安装阶段，不含密钥、地址路径与 query、参数和服务端自述文本，并有字节上限。主线程取走添加仍占名额，取走删除即释放名额；已知凭据检查在接管及每次投影前执行，拒绝时释放并在来源 Run 下发布提示。协调器按请求 ID 领取添加，等待占用事务的目录刷新结束，再由 Product 按名称确定新建或修复的目标并启动持久安装。删除由 Product 在主线程执行：校验来源 Task/Run 仍有效，按目录解析出的 server identity 走连接器页面删除的同一事务，刷新占用边界时等待其完成；不能执行时在来源 Run 下发布提示。主线程发布有界状态与回执，原始请求不进入快照。关闭先关 ingress，再取消/join Executor 和 Session，callback 静止后释放 owner，锁不跨唤醒或 join。信箱条目不持久化，不依赖 Tool 展示槽，snapshot 容量独立预留其公开上限及结构开销。

自动安装的 durable operation 绑定精确 server 与来源 Task/Run；metadata 只保留 revision、阶段、失败分类、请求头前缀与首次授权标记，不保存原始请求或来源。启动在一次凭据事务中提交完整的最终连接（HTTP 地址按敏感地址保存）和请求带来的静态凭据值，服务先保持 disabled；缺少的值由安装卡写入该服务自己的静态槽（请求头去掉首尾空白后接在前缀后），再认证并连接。首次工具集合与一次性授权标记在同一凭据事务中保存，先准备 Admission 再提交，恢复只复用已经保存的精确集合。ready 的首次发布还必须证明当前正式成员、目录和新 Task Admission 有效；完成后保留安装历史，当前可用性独立取正常 Admission，不因停用或过期把完成历史改成连接中。以失败、取消或没有工具结束的安装，服务之后已启用并放行了至少一个工具时，视为已由正常状态接管：只取已保存的配置，与此刻是否连上无关，重启前后一致；安装记录原样保留，Host 不再把它作为安装操作投影，同名添加按「同名服务能用」拒绝。Stop 的取消 marker 可在 Core apply 未结束时独立提交，不等待 worker；它立刻否决新加载和新准入，后续再对账停用配置。marker 不改变 descriptor 或 credential 引用、不推进 desired generation；正常 target 变更仍推进 generation，取消与完成都按 operation revision 拒绝迟到结果。

安装授权取自该 Task 的 `ManageMcp` 添加调用；Host 校验来源 Task/Run 仍有效，不再有额外的安装确认，服务的 OAuth 同意单独处理。修复的目标按名称确定：显示名逐字节相同的服务只有一个、其安装记录为失败、已取消或没有工具、传输方式相同且 identity 由 Product 创建时，修复保留该 server identity，可以来自任何 Task；同名服务能用、手动添加、正在安装或有多个时拒绝，不按域名或来源猜测。首次发现为空且允许列表仍为空的 `no_tools` 目标，在用户显式重试安装时可重新完成首次工具授权；重试时仍非空的允许列表保持原边界，目录刷新不得自动扩权。目录刷新占用 mutation 边界时保留已接纳的安装请求，由刷新完成事件继续推进；阶段提交后需继续结算的安装必须主动唤醒主线程，不能依赖来源 Run 或其他无关事件。OAuth 授权取消或未授权结束将本次安装结算为取消或失败，不自动重新打开浏览器；网络阶段消耗执行预算，用户输入、人工确认和浏览器等待不消耗。

#### 连接配置、凭据与持久化

STDIO 配置只接受可执行文件、argv、可选 cwd、environment name 与对应 secret slot；不提供 shell string、命令替换、credential argv 或整个进程环境继承。Host 只从启动环境复制非敏感 executable search path，并在绝对 command 前置其所在目录，以支持 `/usr/bin/env` shebang 和 bare executable lookup；该 `PATH` 与 Windows `SystemRoot` 是不可由用户 environment slot 覆盖的受控基线，其他变量一律不继承。Streamable HTTP 配置只接受 endpoint、auth mode 和有界 header name；endpoint 只允许原始 authority 被完整、无歧义解析的 HTTP 或 HTTPS 地址，任何主机均可使用 HTTP，允许原样保留 query，禁止 userinfo、fragment、authority percent encoding、空白、控制字符和反斜杠。新增或编辑服务时拒绝占用 MCP 协议保留头名或 [Foundation 引擎管理的头名](architecture.md#38-foundation-http-执行) 的配置。升级后，已保存的冲突服务保留原记录和凭据引用，单独标为配置无效，修正后可重新加载。协议头归属见 [AgentCore 集成契约](agentcore-integration.md#3-执行与恢复边界)。

Renderer 可以提交公开配置，并通过普通 password input 临时采集用户显式填写的 static secret 与 OAuth client secret，经专用 typed command 交给 Host 写入独立系统 credential service；输入生命周期与提交边界遵守 [Renderer Bridge 合同](renderer-bridge-contract.md#mcp-服务与安装)。

敏感 HTTP endpoint 的有序地址片段只进入系统 credential storage；Desired 保存 origin、稳定 identity 和片段引用，公开投影只有 origin。OAuth 的授权 resource 与 endpoint 分开绑定：Host 在确认前暂存私有 resource 引用，授权事务将其转为 consent 的私有绑定，DCR 与恢复使用同一事务；公开 resource 行为保持不变。连接、授权、code exchange 和 refresh 只在 Host 中解析完整地址，临时 owned copy 在释放前清零；指纹只消费公开绑定与引用，不包含秘密或秘密 hash。

未知 URL path/query 凭据没有可靠通用识别，不建立站点或名称猜测规则来决定哪些部分是凭据。

Host 从 `<MetaWork data dir>/settings/connectors.json` schema 4 恢复稳定 identity/namespace、transport、auth mode、connection approval、OAuth consent/registration/grant 的非 secret 事实、credential locator、启停、timeout、协商策略、显式 tool allowlist，以及 nullable 顶层 `oauth_operation` marker；marker kind 只允许 `dynamic_registration | code_exchange | refresh`。

Host 分别生成外部稳定 server identity 与 AgentCore namespace：identity 使用 `mcp-<20 位小写 hex>`，namespace 使用 `mcp_<20 位小写 hex>`，namespace 必须以 ASCII 字母开头且其余字符只允许 ASCII 字母、数字或 `_`，不能把 identity 直接复用为 namespace。

旧 registry 中结构可恢复但不满足运行时语法的 namespace 只使对应 server 进入 `invalid_catalog`，不得污染整个 registry 或进入 Agent Runtime；用户删除后重新创建服务即可获得新 namespace。schema 1 只迁移既有 identity/config/allowlist/locator，并统一落为 disabled + unapproved；schema 2 单向迁移保留既有批准、工具选择和凭据引用，不因升级自动扩权；schema 3 单向迁移去掉各服务的安装记录、保留服务本身，并经凭据 journal 退休这些记录引用的请求副本与中间凭据。两者的删除条件见[过渡兼容](transition-compatibility.md#mcp-配置-schema-2-迁移)。

Registry 保持单一全局 desired generation、单一 credential transaction journal 和全 registry locator 引用差分，不保存 secret、token、authorization code 或 PKCE verifier。写入/清除 operation marker 是同一 registry 文件上的 operation-state commit，不推进 desired generation；只有 server target 变化才推进 generation。

连接 timeout 表达单次请求等待时限；连接和目录管理按 Host 公布的有效上限执行，工具调用保留用户配置的 timeout。较大的历史保存值保留，界面说明上限只适用于管理操作。

每次配置修改绑定 `expectedDesiredGeneration`。工具授权变更先准备新的 Selection，按 journal、凭据、registry 的既有顺序提交。明确成功后安装新配置与 Selection；明确失败沿用旧配置与授权。`saved_recovery_required` 安装已知目标后冻结后续修改，`outcome_unknown` 停止发布未经确认的 generation，并阻止新 Task 取得 MCP 授权。

Static credential locator 只在接收目标未改变时按同名 slot 沿用：STDIO 目标由 command、ordered argv 与 cwd 共同确定，HTTP 目标由 endpoint 确定；目标、auth mode 或 slot 变化使不再引用的 locator 经同一事务退休，display name、timeout 与协议策略变化不移动 credential。OAuth 编辑在 endpoint 与 registration plan 不变时保留 consent epoch、client identity、有效 grant、token revision 和 credential 引用；派生 fingerprint 按当前配置重算，目标或注册计划变化才重新授权。

Product Control 在 MCP 全部创建和替换连接入口复用 Host 已知凭据 predicate，在持久化与 effect 前拒绝敏感公开字段；不以名称、熵值或全部 env 值扩展凭据集合，也不改写既有记录。创建回执在 preparation 释放前持有确认 target 的稳定 identity，只有确定保存结果可以返回它；后续凭据捕获仍由当前 generation、server、auth mode 与 slot 校验，不通过 snapshot 猜测 identity。

STDIO 启动诊断由 Application 的具体 transport owner 发布有界安全事实，绑定公开 server id、连接来源指纹与本次正式 apply attempt；引用计数保护其跨 worker/transport 生命周期，callback 只写原子事实并非阻塞唤醒，不持有或修改 Product。主线程通过窄 MCP port 接纳，与当前 Desired source 和已开始的 attempt 不符的晚到事实拒绝，隔离测试不进入正式诊断。Product 按成员保留事实，配置变化使旧事实失效；不把原始 stderr、系统错误文本或未确认退出码写入 snapshot、历史或 registry。EOF 仅证明 STDIO 关闭，不为取得诊断等待仍运行的 child；既有 Core failure ABI 与进程关闭协议不变。

MCP server 行的诊断是 Product 的封闭原因码（`diagnostic`，见 Renderer–Bridge 合同），由 MCP 视图在一处按固定顺序选出；Product 不写自然语言句子，Renderer 按原因码给出当前语言的文案。安装请求释放时是否算被拒、授权 operation id 的生成、server 写入里哪些字段是公开文本，都归 MCP；Control 只借出已知凭据的判断。管理与 OAuth 端口返回 MCP 自己的封闭错误集合。

#### 配置应用、工具目录与新 Task 准入

Desired Registry、Runtime Manifest 和 Admission Authority 是三个不同事实：

- Desired Registry 表达已 durable 提交的用户意图；
- Runtime Manifest 表达正式 Agent Runtime 已接管的 descriptor，或无法接管的无 secret absence proof；
- Admission Authority 表达新 Task 当前可以同步借用的已验证 Selection，或明确的 blocked reason。

授权缺失的 absence proof 按连接是否真正需要加载对账：未具备加载条件时，consent、DCR 注册所得 client identity/secret locator 或 reauthorization 中间状态变化不能单独使正式 Runtime 失配；具备加载条件后仍须真实 apply 才能成为 loaded，不能将授权成功当作 Runtime 接管成功。static credential absence 仍绑定对应 credential 引用，不能借 OAuth 中间态规则放宽其校验。

MCP mutation 先提交 canonical Desired；Product Control 再以最后已确认的 Runtime Manifest 为起点，每步加入、替换或移除一个目标，构造完整成员集合。Application coordinator 只执行该步 preparation、Agent declarative apply 与正式 Activation；Product Control 逐步接纳 Manifest、Activation 与按当前授权派生的 Admission Authority，不等待整轮结束。Agent 复用未变化成员的 connector owner，不为每步复制整组执行资源。已有 Task 的 Session 在每轮 Run 准入时，成员（Desired 中的启用、来源指纹、工具清单、连接批准）有变化或出现新的可用工具时，才替换为此刻新 Task 的 Selection；只有可用性变化时不调用，见〈Task 恢复、目录刷新与关闭〉。

registry commit 明确失败时保持旧 Desired 与 authority；commit 结果不确定时不能宣称 canonical generation，必须保留 recovery fact 并冻结后续 mutation。正式拒绝只记录对应目标本次未接管，并保留仍可证明有效的旧 Runtime/catalog authority；新准入仍须按当前已提交授权、来源版本与原 deadline 过滤，不能恢复旧权限或重置 TTL。无法信任的 ABI/report 必须停止后续 MCP effect、关闭相应准入，并保留 Core 可能持有的资源直到安全释放；不能把未确认的 descriptor 标记为 loaded。已应用但 Activation 失败时保留接管事实，以既有有界目录刷新恢复 authority，不重新应用已确认的成员。candidate Runtime test 与正式 Runtime 隔离，不安装 Manifest、Admission 或 Task authority。 Application 只对尚未接管的 candidate 绑定本次 apply 的额外绝对 transport 预算；只有其 connector 尚不可能被 Session 使用时，该归属才成立。普通 candidate 在 APPLIED 后立即解除。首次安装的新成员在尚未发布新 Task authority 的作用域内，可将首次握手预算延续至同一 apply job 的 Activation 结算；结算即释放，已加载成员和工具调用均不借用该预算，也不得从 `purpose=actual` 推断用途。`timeout_ms` 按官方 SDK 的单次 RPC 语义消费；有效运行上限和 candidate 总尝试窗口由 Product MCP contract 的唯一常量拥有，历史较大值仍可读取且保留原值，Host 执行时收紧到公开投影的上限，Renderer 明确提示。已有成员时，candidate 总尝试预算为若干完整请求窗口，不能直接等同于一次 RPC timeout，也不按成员数量平分；空 Runtime 不施加额外总预算。Host timeout 上限只限制连接和目录管理回调；传给 SDK 的 descriptor 保留用户 timeout 原值，官方 `tools/call` 回调也原样传递 timeout，避免在任何一层压短长工具调用。独立连接测试采用相同管理上限；OAuth 保留自身有界 deadline。apply 与 refresh 不能并行执行，正式 apply 没有官方取消。调度先执行已到期且可执行的维护，再推进 candidate；不能用缩短用户请求 timeout 来保证目录永不过期，也不得重置或延长 TTL。每个来源的准入窗口以旧授权实际到期时刻 E 与新鲜目录、Admission 完成发布时刻 P 为界，缺口长度为 `max(0, P - E)`；P 包括实际串行等待、apply、Activation 或恢复刷新及发布耗时。只收缩失去有效证明的来源，其他来源继续按自己的 deadline 准入；窗口内创建的 Task 以当时的集合创建，下一轮 Run 准入时再按当刻集合替换。每步结算后让维护获得一次调度机会，目录退避及 OAuth Host 全局时间下限期间仍可推进候选，不因一个已到期但尚不能调度的维护项永远阻塞收敛。

Product 使用同一纯成员规划结果驱动 alignment、选步与 row 状态；未加载、替换、资格失效、停用及删除均按实际成员和 Task 保留义务处理。已启用但不具备加载资格时，有引用保留实际版本，无引用则移除；等待认证或 approval 不构成持续调度的工作。没有可执行动作时停止自唤醒；全部候选失败且没有实际成员时结束 pending 状态，普通 Task 使用空 MCP authority。`runtimeAlignment = current` 表示目标已处理且结果已接纳，不表示全部服务健康。逐目标结果绑定来源版本；无关 Desired generation 或成员增加不重开失败。相关成员移除、替换可以在本轮结束后重开，单轮每个候选最多尝试一次；显式应用重试可重开失败结果，目录刷新不隐式重试未加入的来源。结果存储必须在 effect 前准备，后续失败不能抹掉此前已确认的接管。

Task 的进程内 MCP 引用记录其 Session 当前持有的工具与来源版本，不拥有凭据；创建时建立，每次 Run 准入替换成功后更新，创建失败、null authority 降级或 prepared rollback 必须释放。Task 删除明确提交后释放，删除失败或结果未知必须保留。引用只在该 Task 有进行中的 Run 时，为已停用、已删除或不再具备加载资格的成员承担保留义务；Task 空闲时不保留这些成员：成员停用、删除或改了来源时，它的下一轮在调用任何工具前先替换 Selection；只是不再具备加载资格（如 `reauth_required`）时，成员卸载后 Core 在每轮物化时不提供它的工具。成员保留按逻辑服务计算，来源指纹只参与比较和授权，保留计数本身不授权新版本，也不阻止 enabled 来源替换。

Disable/Delete 从下一轮 Run 起对所有 Task 生效；仍有进行中的 Run 引用该成员时保留实际成员，最后一个进行中的 Run 收口后自动收敛移除。disabled Edit 只更新 Desired，重新启用后才尝试替换。同进程恢复传入此刻新 Task 的 Selection，取不到时传 null，冷启动恢复传 null；Core 与 checkpoint 求交，下一轮 Run 准入时的替换补齐，来源变化不拒绝恢复。进程引用不写入持久化格式，也不在冷启动重建已删除来源。OAuth grant 恢复必须证明 Desired 仍存在、连接获批且当前授权绑定有效；enabled 来源不以 Runtime 已加载为前提，disabled 来源仍须与实际版本一致且有进行中的 Run 引用。未加载目标使用当前授权连接失败后停止该绑定的自动 grant 恢复；该失败跨其他成员移除/替换触发的收敛轮次保持有效，不能在重新准备候选时丢失；相关配置或显式用户重试才能重开，无关成员变更、目录刷新、唤醒或再次到期不得重开。已知 expiry 只阻止新增或替换候选在授权恢复前执行，不改变成员资格、指纹或移除规则；等待授权是已处理的等待结果，由授权 completion、退避 timer 或显式用户操作重新推进。只有该 id 不存在实际已加载成员时，无法刷新且已过期的 grant 才因本地 expiry 进入重新授权；同 id 旧成员仍在线时，不因该时钟事实退休 grant 或调度移除。若待替换目标使用此类 grant，则记为可重试且可重新登录的失败，不宣称存在自动恢复。Delete 不续期，按现有事务立即退休凭据，已有执行副本只使用现存 access token 到自然到期。refresh 开始时固定未加载、当前 descriptor 匹配或同 id 旧 descriptor 仍在线的进程内 Product 证明，持久 marker 与 apply 串行化边界保证其交接。未加载目标可以独立提交新 grant；当前 descriptor 匹配时必须预备 HTTP snapshot rotation，slot 缺失或版本不匹配必须 recover。仅有同 id 旧 descriptor 时仍尝试轮换兼容 slot；slot 缺失或 consent epoch 不同则保留旧成员并独立提交新 grant，不能让旧成员的认证方式或旧 consent 退休当前授权；token revision 冲突仍必须 recover。主循环先结算已完成的目录工作再调度 MCP；已加载连接的到期维护优先，未加载授权恢复与普通候选交替，timer 只唤醒同一调度入口。浏览器交互授权期间保留全局 apply 限制，由页面明确说明等待状态。目录不可用不应与 OAuth 续期互相等待：可先持久提交 blocked/reduced Admission 后开始操作；不能证明已收缩授权、准备失败或接管结果未知时不产生外部 effect。

成功接管零个服务时提交零 entry 的 Runtime Manifest。配置应用结果 `configurationApply = idle | applying | failed` 与目录可用性分别发布。`runtimeAlignment = restart_required` 表示已保存的目标与已接管的连接仍有差异。界面根据实际进度显示正在连接或可重试的应用失败，用户可以在当前进程内完成恢复。同一 OAuth consent epoch 内的 token revision 仍通过 CAS 原子替换 ref-counted HTTP auth snapshot。tool-only mutation 可以直接更新后续新 Task authority，不重建 transport。

故障独立于普通 Task。首次手动 HTTP 添加可由用户发起无凭据的草稿探测，探测不会建立正式成员。已保存服务的隔离连接测试只发布进程内结果、工具数与问题数。正式加载、工具授权和 Task 准入分别由相应事务提交。

#### Registry 与凭据恢复

MCP 启动遇到坏的 registry（包括不认识的格式版本）时按[数据存储规范](data-storage.md#5-读不了怎么办)另存，从空配置继续；合法旧格式沿现有迁移政策处理。读取、资源耗尽或另存失败保留真实诊断，不显示为正常空配置。原 registry 所指的系统凭据保留，不自动使用或删除；诊断不展示 locator，也不推断遗留凭据的数量。

credential journal 的恢复资格必须同时来自可信 canonical registry 和 journal：generation 必须对应 base 或 target，candidate 与 retired locator 的当前引用关系也必须分别符合该阶段。任何 credential 删除前先完成整组关联检查；不从无法解码、未知格式或读取失败的 registry 推导删除资格，OOM 也不得被重分类为损坏。

registry 坏了时先另存关联 journal，再另存 registry：journal 离开以后，任何一步中断，下次启动看到的仍是坏的 registry，按同样的顺序做完。只是 journal 坏了或与 registry 不匹配时，只另存 journal，保留可信 registry，不删除任何凭据，也不提示用户，因为里面没有用户的选择。

Application 启动时只创建一次 canonical empty Agent Runtime；恢复出的 Desired 必须在 Product Control 与 coordinator 就绪后沿与后续 mutation 相同的 apply 路径安装。empty create 后 apply 是正常启动协议，不是失败 fallback 或第二条 Runtime path。Agent Runtime create 失败终止启动；外部 MCP child、network、handshake 或 catalog failure 只能使相关 MCP authority unavailable，不能关闭普通 Text Task admission。

#### OAuth 发现、同意与事务恢复

本版 registration plan 明确为用户提供 client id 与 `none | client_secret_basic | client_secret_post` token endpoint auth method 的 `pre_registered`，或 authorization server metadata 明确提供 endpoint 时的 `dynamic_registration`，前者需要的 client secret 由专用 password 表单提交。DCR confidential result 只有在 `client_secret_expires_at` 缺失或为 `0` 时才能进入现有 client-credential revision；非零 expiry 在没有 secret renewal owner 的本期必须按已可能产生远端 client 的 outcome unknown 收口。

OAuth discovery 以发现性和鲁棒性为准：只校验格式的偏差予以容忍，保护安全的检查不放宽。protected resource metadata 依次尝试 challenge 的 `resource_metadata`、RFC 9728 path-specific 与根 well-known 文档，某个失败只转向下一个；GET 未取得 challenge 时再以不带凭据的 `initialize` POST 探测一次，无法解析的 challenge 只丢失其提示。metadata 不要求 JSON Content-Type，接受可选成员的显式 null，重复参数取第一个，不可用或重复的 `authorization_servers` 与 scope 被跳过，缺省 `response_types_supported` 视为 `code`，不可用的 `registration_endpoint` 视为不存在；列出多个 authorization server 时按序取第一个可用者。

声明的 `resource` 只要与端点同 scheme、host 与 port，且去掉末尾 `/` 后按路径段边界是端点路径的前缀（根路径覆盖全部，`/mc` 不覆盖 `/mcp`，带 query 的只覆盖其自身）即视为覆盖该端点；authorization 与 token 请求、consent 均使用声明的 resource，与端点不同时 consent 同时显示 MCP server 地址，未声明时使用端点。issuer 身份只容忍末尾 `/` 差异；HTTPS、PKCE S256、state、redirect identity、callback `iss` 与 DCR 结果中的 redirect URI 保持严格。DCR 结果改用 authorization server 支持的其他 token endpoint auth method 时按结果接受；同时省略 method 与 secret 且服务器支持 `none` 时视为 public client。仍被拒绝的情况按授权失败事实报告原因。

requested scopes 按 MCP scope selection 顺序取得：Bearer challenge 的 `scope`，否则 protected resource metadata 的全部 `scopes_supported`，两者都没有时授权请求不带 scope；重新登录仍取既有 requested scopes 与新 challenge scopes 的 union。refresh 只要求 challenge 明确要求的 scope 被既有 consent 覆盖，资源新增声明的 supported scope 不使已有 grant 失效。DCR 请求的 `grant_types` 固定为 `authorization_code` 与 `refresh_token`；服务端登记的 grant 少于请求时只要求含 `authorization_code`。OAuth Consent 绑定 connection approval、canonical resource、exact issuer、requested scopes、redirect identity、registration kind、client identity 与 client-credential revision；callback 必须校验 state、PKCE S256、redirect identity，并按 2026-07-28 规则对出现的 `iss` 做 exact comparison。

授权操作以失败结束时，Host 向 Product 交付失败步骤、分类、HTTP 状态与远端 OAuth error/error_description，Product 只作为进程内事实保存并投影，不写入 Registry；用户取消不产生失败事实。

`oauth_operation` 活跃时拒绝同 server 的编辑/删除/授权 mutation；其他 server mutation 可以提交，但必须原样保留 marker。外部结果返回后不要求起始 global generation 仍相同，而是先按 operation id 和 server-bound fingerprints 校验当前 canonical registry，再从当前 generation 构建 target，确保无关 server 变更不会丢失或把已成功的远端 effect 误判为 stale。

DCR、authorization-code exchange 与 refresh 都是不可回滚外部操作，统一使用持久 `oauth_operation`。操作开始前若目标 server 当前进入 Admission Authority，Product MCP 必须先基于 current catalog 预构建排除该 server 的 owned selection；marker 落盘后 no-fail 安装 reduced authority，再允许发送请求，无法构建时不得产生外部 effect。

每次 marker 绑定 kind、server、connection approval、consent draft/epoch 和适用 token revision；DCR success 构造 issued client identity 和可选 fresh client-secret locator，token success 构造 fresh token locators、当前 registry target、HTTP auth snapshot 与恢复目标 server 的 Admission candidate，再经既有事务提交并 no-fail 安装。

明确收到未创建 client 的 DCR rejection 可以清除 marker 并进入 `client_registration_required`；`invalid_grant`、响应丢失、成功后落盘失败、结果不确定或启动发现遗留 marker 都进入 `reauth_required` 并保持 reduced authority，不得重放、回滚到旧 active token 或猜测成功。DCR outcome unknown 可能遗留一个远端 registration，UI 必须说明再次尝试可能新建 client，本期不声称远端 revoke。

能够可靠证明 non-idempotent request 尚未发送时，可以按当前 operation 清除 marker 并保留原授权事实，由 Product 决定后续重试；取消、超时和网络错误本身不构成未发送证明。用户 Cancel 在请求可能已发送后只能停止本地等待并提交 `reauth_required`，不能把 socket cancel 当作远端未执行。已经选中的完整响应不因清理阶段的取消失去已知结果，其采纳仍须通过当前绑定校验。

MCP apply、catalog refresh、durable OAuth mutation 与运行时 reauthorization 共享 Product Control 的串行化边界；浏览器授权等待不占用该边界，只携带 server-bound operation identity。浏览器等待期间，其他 server 的 OAuth refresh 和 reduced-authority catalog refresh 仍可运行；进入单一 durable `oauth_operation` 后才按事务串行。所有 completion 必须按 operation、server/connection fingerprint、consent epoch 与当前 generation 重新授权，stale 结果只清理自身资源。目标 server 进入 OAuth 或 reauthorization 时必须先提交排除它的 reduced authority，不能无关地冻结其他 server。

#### Task 恢复、目录刷新与关闭

普通 Text Task admission 不属于 MCP 边界：MCP 未就绪、refresh/apply/OAuth 在途或 freshness failure 都不得拒绝 Task 创建。创建时复制当刻安全可用的 Selection，不可用时以 null 创建；之后每轮 Run 准入时，成员（Desired 中的启用、来源指纹、工具清单、连接批准）有变化或出现新的可用工具时，才替换为此刻新 Task 的 Selection；只有可用性变化（目录缺席、TTL 过期、OAuth 续期或 `reauth_required`、Admission blocked）时不调用，Core 在每轮物化时不提供暂时不可用成员的工具，会话授权保留；用户重新登录使 consent epoch 加一、来源指纹随之变化，按成员变化处理；注册表结果未知时按现行收紧。替换时 Core 不接受解析不了的选择器，暂时不可用的成员随之移除、会话授权随之丢失，服务恢复后的下一轮补回并重新询问。会话的打开和 Run 的开始有什么用什么，不该有的绝不带，永远不等连接器：Core 在目录刷新和配置 apply（包括启动后的首次 apply）途中都接受新建与恢复 Session、替换 Selection 和 Run，所以此刻可用什么就带什么，还没好的这一轮不带，好了以后由下一轮的替换补上。恢复出来的 Session 不知道自己恰好持有什么，首轮总要替换一次。替换不成时 Session 保持原 Selection：没有用户已撤下的成员，就带着它继续本轮；有，或者不知道持有什么，改为 null 继续本轮；null 也换不上才拒绝本轮（`mcp_update_failed`），不带着该移除的工具开跑。打开途中连接器有变化不使恢复作废，首轮的替换会去掉用户已撤下的；Core 已不认交给它的 Selection 时，改为不带连接器打开，并触发目录刷新。Task 的进程期 authority fact 记录最近一次创建或替换后的 `ready(selected)`、`ready(none)` 或 `unavailable`，进入 Snapshot 与 create result，不进入 Task persistence；冷启动恢复的 Task 在首轮 Run 前没有该事实。freshness failure 必须使旧 MCP Admission fail closed 并触发现有异步 refresh；原 restore 或 mutation 不自动重放。边界忙时必须保留 runtime authorization failure 与 refresh pending 事实；refresh enqueue 失败必须由 owner timer 有界重试。关闭时先停止 MCP management、OAuth/refresh timer 与新 MCP admission，再 settle/join worker，释放 Admission 与 Activation，最后由 Agent owner 释放 transport 与 Runtime。

纯目录主动刷新不撤销仍有效的已发布 Admission；创建及恢复可以在原来源、配置、授权 ceiling 和保守 deadline 内继续借用它，Core 的正式收缩或拒绝仍是强制结果。Selection 与创建时 authority fact 必须在同一准入观察中取得，不能因两次 freshness 读取跨过 deadline 而彼此矛盾。deadline 从 Agent 的官方 descriptor 观测派生，并扣除排队与 completion 交付耗时；不能从安装时间重置 TTL。到期及时收缩，不以正在刷新或重试频率限制延长有效期。只有明确的未发布拒绝可保留旧目录至原 deadline；未知失败不能据此保留。恢复准入中的 Runtime 不可用不得走 Session 容量回收路径。

Product MCP 的自动刷新共享单一作业并合并重复请求；极短 TTL 受最小网络间隔约束，持续失败有有界退避和暂停，普通 Task 输入不能重置预算或跳过退避。显式刷新或新配置可以恢复尝试；队列、timer/wake 与网络失败分别保留可诊断事实。查询只观察当前 freshness，不登记网络或恢复工作；正常推进由 Host timer、控制入口和 completion 承担。

AgentCore 在一次 MCP exchange 得到 `MCP_EXCHANGE_FATAL` 后永久退休该客户端，只有之后的目录刷新才会为该服务打开替代连接。Agent connector 在 `actual` 连接上返回 FATAL 时向该成员的 transport 报告一次连接丢失（执行进程经执行链路回调 `mcp_connection_lost` 交给窗口进程），Application 把它记为该成员的连接观测；transport 自己持有这份观测，直到 transport 释放，所以替换、结果未知的 apply 或先于 Agent 停止的 Host 都不会让报告落空。Product MCP 只接受当前 Runtime 仍以同一来源加载、且用户仍以同一来源启用的成员：

- 该服务显示为 `disconnected`，`connectionRecovery` 为 `reconnecting` 或 `stopped`，直到之后的刷新证明它已恢复，或该成员不再可恢复（停用、删除、编辑导致来源变化，或离开 Runtime）；在证明恢复之前，同一成员的后续报告都属于这次丢失，不重新计数；
- 恢复使用普通目录刷新（重连全部服务），不使 Admission 失效。Task 的 Selection 按成员（用户配置）而不是可用性决定：恢复刷新成功与否都不替换既有 Task 的 Selection，服务仍连不上时 Core 在每轮物化时不提供它的工具，会话授权保留，恢复后的下一轮直接可用；新 Task 拿到的是此刻可用的集合，服务恢复后在下一轮补齐；
- 任何在丢失之后才开始打开连接的刷新（其 request generation 不小于记录的 generation），只要显示该服务 ready 且目录新鲜，就清除记录，不论是谁发起的、记录正在等待、退避还是已停止；
- 每次重连尝试是记录所依托的一次刷新：自己排的，或已在路上、且在丢失之后才开始的那次；只有这次刷新结束时服务仍未 ready 才计一次尝试，目录为自身原因（如 TTL）做的刷新不消耗次数。失败后按 5 s、30 s、2 min、5 min 再试，共 5 次后停止定时自动重连；耗尽后，或在全部服务不可达导致目录因连续失败（`consecutive_failures`）暂停后，在窗口回到前台（`setInFront(true)`）或用户发起新任务/发送/重发/编辑消息（`createTask*`、`runTask*`、`sendInput`、`retryTaskInput`、`editTaskInput`）时，满当前冷却时间可触发一次单次重试（不重置 5 次自动重连循环，也不使现有 Admission 失效）。发消息/重发/编辑消息触发的冷却重试推迟到该条消息对应的 Run 完成准入并启动之后再入队，避免卡住冷恢复旧任务的 `CatalogLoading` 准入。冷却重试连续失败后冷却按 1 min → 5 min → 15 min 递增并保持 15 min，一次刷新结束时统一更新所有仍未恢复的耗尽服务的冷却锚点；一旦恢复成功或用户显式手动刷新，冷却立即重置回 1 min。OAuth 授权进行中（`authorization_operation` 或持久 `oauth_operation` 活跃）不触发冷却重试；
- 因 `apply_outcome_unknown` 暂停的目录绝对不自动重试；因 `consecutive_failures` 暂停的目录不走定时轮询，仅在用户上述活跃入口且满冷却时间后放行一次目录刷新，若仍失败则继续保持暂停并推进冷却，成功则按正常逻辑解除暂停；其余非冷却态下暂停目录显示为 `stopped`，记录保留已有次数，显式刷新或 apply 解除暂停后自动重连继续；
- 冷却自动重试在排队尚未被 worker 领走（`.queued`）前，若用户发起管理、编辑或 OAuth 登录操作，直接取消该排队作业（不计尝试、不计失败、不推进冷却）并立即放行用户操作；一旦已被 worker 领走开始执行（`.running`），投影照实呈现在途状态（`operation: "refreshing"`、`connectionRecovery: "reconnecting"`、`canAuthorize: false`）以禁用受影响操作按钮，直到本次刷新结束，期间用户点击手动刷新视为原地转正（升为可见手动刷新、重置重连与冷却预算、返回成功而不报忙）；
- 已准入的 Run 保留它在准入时取得的环境，用不了被退休的连接；丢失期间准入的 Run 同样如此，恢复后的下一轮 Run 才用上新连接；
- STDIO 进程崩溃时进程观测与连接丢失来自同一次故障：进程观测从不触发刷新，Application 先交付进程事实再交付连接丢失，状态以 `disconnected` 为准，说明使用进程观测给出的原因；
- 连接丢失只保存在内存中，不持久化，也不作为执行链路断开的恢复依据。

无可信 challenge 的 HTTP 401/403 只形成绑定来源与 token revision 的拒绝事实，不自动退休 grant。手动重试仅凭该事实请求一次受控刷新；普通网络失败不触发无依据的刷新，已知过期仍遵守连接前恢复。当前目标失败且未加载的 ready 授权允许用户显式重新登录。重新登录在确认 consent 前取消不改变旧 grant；确认 consent 即提交新 epoch 并退休旧 access/refresh grant，之后取消、浏览器打不开或拒绝授权均不恢复旧 grant，停在 awaiting_tokens 并允许再次登录。旧 Runtime 成员继续遵循 Task 引用规则；无引用的待替换旧成员可能因当前 Desired 不再具备加载资格而移除。此行为必须在确认前告知用户，不能把取消解释为旧授权仍有效。disabled 来源的认证失败作为不再适用的终态确认，不退休 grant 或反复定时投递。失败候选只保留不在 active 集合中的候选 slot，形成一份待交付的有界引用集合，不作为实际成员或 rotation authority；Product 消费或判定过期后释放，分配失败由既有 OAuth 交付 timer 重试。

OAuth grant 的提前刷新时间在提交安装或启动恢复时固定；暂缺合法时间时，由后续显式生命周期观察补齐，查询保持纯读并暂用真实 expiry。Product 按 server、connection/consent 和 token revision 保留进程内有界退避，返回 `max(refresh_due, retry_not_before)` 最早的一台；marker 确认清除或目标刷新 begin 被拒后才推进相应重试状态，全局事务忙不归为单台服务器失败。旧 operation 不得影响新绑定；调度不得改写 grant 的真实 expiry。Product Control 只注入既有系统时钟的读能力，Application 继续拥有单个 OAuth timer 及其全局下限，不借用 Schedule 的 arm/cancel 或另建持久化调度状态。catalog refresh 等待 OAuth marker/apply/在途作业时由完成事件继续推进，不能以到期的 retry floor 形成毫秒轮询；独立的 freshness deadline 仍须及时失效准入。

Product Control 为该共享刷新作业持有独立于 Run 池的有界控制执行容量，所有 Run worker 等待人工审批或 Run 队列已满时，目录刷新仍须推进；此容量不执行 Run，不改变 MCP apply/OAuth/refresh 的既有串行化边界。关闭先停止 MCP admission/timer 并取消尚未开始的刷新，join 在途刷新后才接纳或丢弃其 completion、释放对应 owner；Agent Runtime 和 transport 必须活到该 join 完成。

关闭期间返回的正式 apply completion 仍须按当前绑定接纳已发生的 Runtime 接管事实并更新 Manifest，但不能重新安装 Activation、Selection、新 Task 准入或刷新任务；候选执行资源由完成交接的 owner 释放。stale completion 不消费候选，失败 completion 不能覆盖 shutting_down 边界。

### 2.6 文件 attachment staging

Attachment staging 是 Product Control 内部候选资源 owner，原件存储属于 Product 附件能力，不形成新的顶层 Product owner 或 Renderer 产品对象。Application 组装 store、持有独占 writer lock，并注入公开 Native SDK 的解码能力，任何线程都可调用。Product 决定分类、配额、接纳与清理，附件 worker 负责解码、缩放、编码和缩略图派生。输入可以是系统 picker/Native SDK 拖放提供的本地路径，或 Renderer 从本次 DOM File 提取的有界字节块。Bridge 只拥有 source/window/connection authority、批次关联及 Renderer opaque token 到 Product identity 的 grant，不缓存正文、原路径或 Product 指针。

路径输入在 Product 登记唯一 preparing 批次后，使用独立 bounded attachment lane 探测普通非空文件。preparing 只登记身份和互斥，不以资源额度拒绝；来源数量确定后先校验数量，再进行清理重试和资源准入。每个源文件只 no-follow 打开一次；主线程按探测元数据预留整批配额后，把冻结的 store identity 与已打开源句柄交给有界复制 job，并在同一源句柄上确认前后 stat 不变；用户源路径只活到候选建立，不进入日志、Snapshot、持久化或发送时重读。DOM 字节输入只接收本次 File 的连续块，不宣称具备路径身份或 stat 保证；每个主窗口连接至多一个接收批次，在开始时预留完整数量和原件字节配额，逐块写入 store，不分配文件总大小的接收 buffer。预留和 ready/borrowed 附件共用总配额，不能被 picker 绕过；它不等于进程总内存上限。

单条消息/单批数量与全局存活记录容量分别约束。全局记录池在初始化时固定分配，草稿、待执行原件与删除债务共用；Bridge grant、清理关联及完整断连释放必须覆盖该存量上界，不能复用单批数量作为存量限制。删除债务关联去重后须对应不同的存活 Product 记录；关联容量不足明确失败并保留现有 batch/grant 追踪，不能 panic、丢失关联或误报已经清理。

添加普通附件的路径和字节入口都整批原子 staging，共用单文件、数量和总容量限制。Product 按签名识别 PNG/JPEG/WebP，在 worker 上检查容器结构、尺寸、动画标记及结束位置。容器检查通过、恰好在文件末尾结束且符合模型字节和像素预算的静态图片，在附件 worker 上经 Application 的解码能力按缩略图预算解码一次，成功后原件字节连同容器内元数据直接作为模型输入。其余已识别图片（包括容器检查失败或带尾随数据的图片）均按模型像素预算交给 Native 解码一次。解码失败时拒绝该批次，成功后立即清零并释放内存中的原件副本，由 worker 从像素生成 PNG，超出字节预算时对同一批像素做面积平均缩小后再编码；其他非空普通文件保留为不透明原件，不校验 UTF-8 或 NUL。图片和其他文件共用单文件上限，不按扩展名或 MIME 分类；非图片仍使用既有 file grant，不新增 binary wire kind。所有来源共用一个 Product 输入批次与固定容量的资源槽；整批元数据和数量、字节配额必须在创建任何原件前完成校验与预留。失败必须撤销整批候选 authority；清理候选时，只有确认物理删除的原件才返还配额。删除失败的 identity 保留为有界 cleanup debt，不发布 descriptor，不阻止其他合法 ready/borrowed 附件；后续显式添加可有界重试清理，不能用重连或取消假装释放。原件的存储 identity 只由 Host 生成。未发送原件位于 store 的 staging namespace，重启清除该 namespace，已接纳原件不因此丢失。

主模型明确声明不支持图片时，提交按附件顺序保留原件引用和看图提示。模型可在本轮或后续轮次按需调用 `ViewImage`。Host 根据本任务持有的原件身份和当前工作区授权读取文件。数据根整体搬走以后，对话里写着的旧根路径先按历史库记下的搬迁换到新根下面，再这样判断（长期规则，见[过渡兼容](transition-compatibility.md#读取工具认旧路径)）。

附件条目在首次准备图片时取得模型输入、缩略图及其尺寸，交给 Task 时只清零释放本次借用的引用文字。输入仍待交付、转为可重发或重发借用回滚时，条目继续持有这些派生数据。显式重发同步借用首次发送的模型输入字节，跳过原件内容读取、Native 解码和 worker 转换。输入交付、放弃、驱逐或关闭时清零释放派生字节；原件物理清理失败时仍保留清理记录和相应配额。

Core 在准入时拒收后，Task 仍持有该提交在进程内的原始输入和原附件引用。用户显式重发才分配新提交，关联原操作并再次校验 Task、工作区和 Skill。重发、放弃或释放 Task 时清零原文。重启后保留历史原因，原文重发资格仅在持有执行副本期间发布。

每张图片的模型输入最多 560,000 B，长边最多 2000 px，总像素最多 210 万。经验证完整、静态、Exif 方向为正常且符合三项边界的容器可原样发送，方向不正常的原图按转正后的像素重新编码；需要转换时先在目标尺寸编码 PNG；超出字节上限时，不透明的图片改编 JPEG（质量由 Product 固定），有透明像素的继续用 PNG，再等比缩小直到不超限。缩略图始终是 PNG。缩略图最多 160 KiB（163,840 B）。每条消息最多 8 个附件；128 个共享槽位全为图片时，模型图与缩略图的合计上限为 92,651,520 B。该上限只计条目持有的两份字节。暂存容量不足时优先整组驱逐最老的可重发输入。

staging 状态精确为 `staging | ready | borrowed | consumed | released | failed`。Bridge 在 `tasks.sendInput` 或 `tasks.run` 前校验 token 属于当前 connection/window、均为 ready 且不重复。Product 在 Task authority 校验后将原件移入 Task namespace并构造有界、不可信资料引用；图片同时提供带实际格式的有界模型输入，非图片原件不嵌入 prompt。顺序为可空用户文字 part 后接 chip 顺序的图片预览/原件引用。文件和图片均可单独发送，选了 Skill 时文字也可为空。消息带所选 Skill 时仍是一个 multimodal Run：Product 在 Run 准备时从已绑定的 catalog 取出该 Skill 的 concrete identity 与调用名交给 Agent，由 Agent 渲染本轮唯一的 Host context block，见 [AgentCore 集成契约](agentcore-integration.md#agent-session-多模态输入)；Product 不写提示文字。历史记录以 Skill 输入同样的四个身份字段记下所选 Skill，旧记录没有这四项即没有所选 Skill。Agent 消费普通 text/image part，按文件格式选择可用 Skill 与工具；文本仍可用既有 built-in Read/Grep，Office 文件可使用固定的 ReadOffice 工具，不增加 AgentCore ABI 或 Provider-specific document path。准备失败回滚至可重试 staging。普通 Composer 以 Task 接收 `tasks.sendInput` 为 token 消费点：Task 取得 owned payload，Attachment 将原件标为 Task-owned 并结束草稿借用，Bridge 消费 grants；waiting 原件仍占共享记录和原件字节额度。进入 Run 时保留原件并退出该工作集，未执行取消则在物理删除成功后返还资源，删除失败继续占用。显式 `tasks.run` 仍以 Run 接纳为 token 消费点。任一接纳成功后，即使 history save、enqueue、transport 或 terminal 失败也不得恢复或重放 token。

已接纳原件完整保留在 Task namespace，文件名由 Host 随机 identity 与有界 ASCII 安全后缀构成；非图片保留原名称的安全后缀，缺失或不安全后缀使用中性后缀，图片使用已识别格式；既有持久化原件路径保持不变，上传文件的模型引用指向 Task 内的原件副本；引用工作区文件时不复制原文件：模型取得经过原目标授权核对的工作区绝对路径，并被告知那是工作区里的当前文件；只有图片在选择时暂存字节，作为视觉输入和缩略图，随消息存入 Task，说明里写明它是选择时的快照。重新选择已上传文件须通过原消息和附件序号解析其私有原件标识。引用暂存、消息接收时都要复核来源权限，草稿不可移交给其他 Task；附件输入历史只投影原名称、类型、原图片格式、原大小和顺序。Task 删除必须在 Session、executor 和 worker lease 静止后释放整个 Task 原件目录，owned Task floor 以下的目录除外（见 §4.3）。删除提交后、目录释放前进程退出留下的原件目录，由可信启动在 history 为 ready 时清理：只删 floor 以上、history 不再提到该编号（含保留帧与失败记录）的 Task 原件目录。Product 不解析 opaque checkpoint，不从模型文本反推附件 identity，也不自动将路径或原件正文写入附件输入 Snapshot、Task history metadata 或日志；Agent 按需读取产生的 Tool 记录继续遵守既有有界投影与脱敏合同。恢复继续使用原 checkpoint 中的引用与保留的原件；原件无法读取时明确失败，不能改读用户源路径或伪造空内容。

本地开发归档资源由 Application 通过 `METAWORK_LOCAL_ARCHIVE_HELPER` 取得、canonicalize 并验证为普通文件；可选的 `METAWORK_LOCAL_ARCHIVE_PYTHON` 显式指定解释器，存在时同样严格校验，配置损坏明确失败，不切换其他来源。release 不消费该开发入口。未指定解释器不撤销 helper 入口，也不证明系统缺少 Python；Agent 经既有 Bash/权限机制根据任务需要检查可用的 Python、调用 helper，并依据实际工具结果说明缺失依赖或处理失败，Product 不新增环境状态或专门提示。Application 仅注入有界资源描述，不替 Product 执行解包；Product Attachment 初始化时验证并复制描述及依赖要求，在非图片原件引用中把产品提供的调用方法与不可信文件资料分开，不新增 Snapshot、Bridge command、Product 持久化格式或 Skill policy。归档资源是 Product Control 提供的执行方法，ZIP 不加入 Skill catalog；Office 自包含资源从同一 canonical helper 生成。

受支持的 ZIP 与 Office 解包流程使用有界 helper：在库分配成员 metadata 前限制目录与真实成员数，校验路径、类型、碰撞和压缩方式，并对实际解压字节计数，不能只相信声明大小。默认在 Task 工作区操作；显式基目录与输出的路径关系由 helper 校验，该调用参数不取得不可篡改的 Task authority。输出为基目录中新建的数据子目录，不合并或覆盖既有目标。正常失败清理本次目录并保留原件；未完成标记只在完整校验成功后移除，强杀残留不能被报告为成功或覆盖复用，不增加后台回收或改变 Automatic 工作目录保留政策。归档中的 SKILL.md 是普通数据，不能被流程安装、执行或提升为授权来源；Automatic winner 授权继续遵守 §2.4。该流程不构成对任意 Bash 或完整进程资源隔离的安全承诺。

Product Control 还拥有一层可预览媒体的来源注册：Run 文件引用、Host 生成媒体与用户附件各自有自己的身份与授权，File Preview 的 target key 假设字节由某个 Run 产出并位于已授权 Workspace 内，因此附件在结构上进不去——它的字节在 Product 私有 store 或内存里，Workspace id/epoch/root 对它并不存在。注册表把"有哪几类身份、各自由什么授权、字节从哪来、允许哪一档"收在一处，调用点不再各自决定；在册的是草稿 staged 图片附件、Task 已接收的消息里的图片附件，以及当前账号的头像。消息从被接收到成为 Run、再到重启后只有一个身份：经提交接收的是它的 operationId，没有提交的（直接启动的 Run、定时任务）是它的 Run id，带提交的 Run 不能再用 Run id 寻址。Task 按这个身份回答，调用方不需要知道消息是否已成为 Run：有 Run 就只由 Run 的记录回答，否则由提交记录回答；不再投影的 Run 不回答，也不退回提交记录。草稿的授权依据是 Bridge 侧 grant，不涉及 Task identity；Task 侧的授权依据是该 Task 可读、该消息记录仍登记着可解码的持久化标识且未被脱敏，记录由 Task 解析后把事实交给注册表，注册表不自己去翻 Task 状态。账号头像只有缩略图档：授权依据是请求的 revision 仍是 Account projection 此刻显示的那一张，字节由 Account（下载并只在内存持有，见 [Account 架构](account-architecture.md#6-事务effect-与-commit)）经窄端口在这一次应答内借出，Product 不保存、不派生，同样扫描被交付的字节。

两档交付共用准入、凭据与授权合同，差别只在：缩略图档交付 staging 时派生的小图，一次响应整件交付，不读原件、不预留原图额度、调用之间不持有字节，凭据检查扫描被交付的派生字节；查看器档交付原件，沿用既有有界读取 lane、原图槽位与额度、按地址交付、完整原件凭据扫描与期限，并在交付前及每次按地址读取时重新证明目标仍成立。原件超过 WebView 上限（10 MiB、16777216 像素、最长边 8192）时，查看器档交付 File Preview lane 派生的适配版，凭据检查改为扫描交付的适配版字节。工作区文件同样分两档，缩小版按需从当前内容派生、不保存，见 [§3](#3-并发与生命周期) 的 File Preview lane。派生的机制（按边或像素缩放、在字节上限内反复编码）属于 Foundation image，规格（多大、什么格式）由 Product 给出：附件缩略图最长边 256、≤160 KiB、PNG；工作区缩小版最长边 1024、≤1048576 像素、≤384 KiB；适配版 ≤8294400 像素、最长边 4096、≤10 MiB；后两者不透明用 JPEG（分别为质量 85、90），有透明用 PNG。附件 worker 从同一次 Native 解码的像素派生缩略图，限制长边和编码字节数；派生失败只让 chip 失去缩略图，不拒绝已接纳的图片。

每次借用图片时，Product 从条目的内存缩略图写出历史缩略图文件，与原件放在同一 Task 的 store 目录。Task 持久化两个 store 名字，重启后仍能读取历史缩略图。模型输入只保存在内存中。借用回滚、未执行消息被丢弃或转为可重发时，Product 删除上次借用写出的缩略图文件。成功交付的消息保留文件供历史读取，删除 Task 时一并清理。写入失败时消息仍可接纳，历史只显示附件元数据。

### 2.7 Identity 与 credential redaction

Product Task identity、Agent Session route identity、execution generation、Workspace identity、Skill policy identity 和 MCP server identity 各自属于对应 owner，不共享生成器，也不能依赖数值相等。跨边界只传递完成当前校验所需的稳定 identity 和 generation，不传递内部指针或 secret-bearing owner。

Credential redaction 是 owner 释放协议，而不是 snapshot 时的偶然过滤：

1. Task 创建、恢复/rebind 安装取得新 credential 前，先清洗所有可能包含它的既有产品文本，包括 Schedule durable candidate；
2. 实际 credential 替换或释放前，清洗 Workspace、Task、Run、Tool、UI 与 Schedule 的相关 durable candidate；不依赖全局默认 execution；
3. 释放 quiescent Task-owned ExecutionConfig 前，再用即将释放的 credential 清洗该 Task 的全部产品历史；
4. durable commit 成功后才能转移或 secure-zero 对应的 Task credential ownership；
5. 新构建的投影块在交付前继续扫描所有 live credential，作为提交前的第二道防线；仅在内容版本和安全代次均未改变时，才允许复用已经检查过的编码块。

Account 的 access token 单列：它在装入之前不可能出现在任何产品文本里，每次提交和离开检查之前都按正在检查的 token 清洗内存中的产品文本，没有落盘前置条件；续期只把已经在检查的 token 借给已接纳的执行，之后每次 Schedule 写入照常按全部在用 credential 清洗并检查。

Schedule 的落盘前置条件只对 Task 取得和释放的 credential 成立：已加载计划内容命中它时才建立；未命中时不得读取健康度或执行 I/O，也不得阻塞无关 Task。它由实际 credential 安装及释放边界触发，覆盖新 credential 可能命中的既有计划文本及即将释放 credential 的历史；清洗失败或提交结果不确定时保留必要 owned credential 与恢复证据，禁止该次未完成保护的安装或释放。Models 纯偏好提交与该过程无关。

用户要求在对话里添加 MCP 服务时，模型交给 `ManageMcp` 的带 key 的完整 HTTP 地址，以及用户已贴在对话里的请求头与环境变量值，随这次工具调用进入对话、工具记录、审批卡片与 checkpoint，暴露范围与用户原消息相同；Host 收下后只存入系统凭据库，不写进日志、公开投影或持久化 metadata。

共享任务的对话原文由 AgentCore 写进[共享会话](#410-共享会话)的 transcript，不经过 Product 的清洗：用户贴在对话里的密钥会以明文留在共享目录，MetaCodes 打开这条会话就会显示在终端里。Product 自己的历史、投影、日志和 checkpoint record 仍按上面的规则清洗，清洗不改动共享副本。

Credential 是 opaque bytes。redaction 必须覆盖流式跨 chunk 与 UTF-8 codepoint 边界；多个 credential 前缀重叠时采用最长匹配，不能因替换 secret 产生非法 UTF-8 产品事实。除 Custom Provider create/replace 与 MCP captureSecret command 的调用期手动凭据外，credential 不进入 Bridge 或 Renderer；credential、locator、Authorization header 和可重建 secret 的 metadata 永远不进入 projection、result、event、日志、产品历史或 checkpoint record。

### 2.8 应用内更新

更新由 Native SDK 负责，Product 没有 Update aggregate。检查、下载、验签、暂存、换版和重启都在 SDK 的更新引擎里完成：feed 地址、信任的公钥和渠道来自 `app.zon` 的 `.updates`，只有正式版构建的 runner 拿到这一块，其他构建看不到它，引擎报告未配置。引擎在 runner 配置时发起启动检查，此外不做周期检查。

MetaWork 只做三件事：

- **界面：** Renderer 经内置 bridge 发 5 条 `native-sdk.updates.*` 请求，从 `updates:status` 读状态（[Renderer Bridge 合同](renderer-bridge-contract.md#应用内更新)），呈现见 [UI 设计规范](ui-design.md#58-左下角账号入口)。
- **后台下载的触发：** Renderer 的更新 hook 在状态变为发现新版时请求下载；状态带 `authorization`（macOS 需要管理员授权才能替换的安装）时不自动下载，用户本次运行取消过的版本不再自动下载，下载失败不自动重试。重启前有任务在运行时由界面确认；重启经 SDK 退出，走正常关闭路径，正在运行的 Run 随退出中断，按既有恢复规则继续。
- **日志：** Application 在 `App.start` 用 `updater.engine.attach` 挂一个只读观察者、`App.stop` 时摘下。SDK 在持有投递锁时调用它，所以它只复制状态、写日志，从不向引擎发请求。`state`、`version`、`error`、`reason`、`authorization` 任一变化时记一条 `update.state`，带上 `installed` 和 `channel`，`state = error` 记 warn；状态带 `last updated` 时记一次 `update.installed`，带 `install failed` 时记一次 `update.install_failed`（warn）。不记进度和耗时，不推导挂上之前发生的事。

### 2.9 用户指令

Product 的用户指令模块（`src/product/instructions`）拥有两份用户指令文件的路径规则、读取与每轮报告；段的组合与安装归 Agent，见 [AgentCore 集成契约](agentcore-integration.md#用户指令段)。

- 来源：全局文件是 canonical user home 下的 `.metawork/AGENTS.md`，没有可信 home 时全局指令不可用。项目文件是 Task 实际工作目录根部的 `AGENTS.md`，只有 kind 为 Manual 且 trust 为 explicitly trusted 的 Workspace 才有；Automatic Workspace（含定时任务）只有全局指令。不往上层目录找，不读子目录，不看 Task 的项目归属，与目录 Skill 的范围规则一致。不读取 `CLAUDE.md`。每份的路径先按 Agent 自己的路径规则（`validInstructionPath`：非空 UTF-8、不含控制字符、不超过 4096 字节）单独检查，不合格的那一份报告 `invalid_path`，不打开、不截断成另一个文件名，另一份照常；
- 读取规则：每轮准入时 Product Control 先打开两个路径（跟随链接），之后的判断都以句柄为准，检查的就是读到的那个文件。POSIX 上以 `O_NONBLOCK` 打开，FIFO、设备一类对象不会让打开阻塞，句柄 fstat 不是普通文件就关闭不读；是普通文件则清掉非阻塞标志再读。项目文件按句柄解析出的真实路径判断是否仍在工作目录根内，指向目录外的链接报告 `outside_workspace`，不读取，留在目录内的链接（如 `AGENTS.md → CLAUDE.md`）照常读取。句柄上的结果（不存在、大小与修改时间、或失败原因）构成指纹；交互式轮次在后台每次读取全局正文，项目文件先比整份指纹：项目、全局、运行类型或记忆身份变了，或还没装过时才经同一句柄读项目正文，整份相同时不替换。每份最多读 32 KiB（UTF-8 字节，开头的 UTF-8 BOM 另计并去掉），超出部分在字符边界截断并标记截断；不是 UTF-8 或含 NUL 字节报告 `not_utf8`；只有空白报告 `empty`，不生成段。只按大小和修改时间决定是否替换意味着修改时间粒度内大小不变的改动可能漏检；
- 线程与等待：交互式 Task 在轮到一条消息准备 Run 时启动一次短生命周期后台读取，10 秒上限包括等待读取名额；超过 1 秒才显示等待。一个线程顺序读全局文件、适用的项目文件、工作目录文件引用和 Skill 来源，逐步发布本轮结果，再等执行链路的 catalog 查询。四个在途读取是全程序硬上限；同目录未超过 10 秒的读取可各自进行，超过后同目录不再开新读；其他目录仍可读，满四个时等完成通知直到本轮截止。全局文件属于用户主目录，单独判断；项目文件报不存在后还要确认工作目录仍在，目录消失算暂时读不到。读取线程只在有工作时存在；等待和截止使用一次性计时，空闲不唤醒。查询链路在 AgentCore 内串行：若目录在本地检查后、执行进程扫描时断开，其他目录的 Skill 可能暂时扫不到；一次查询超过 10 秒未返回，后续本轮不再发新查询，返回后恢复。退出先关闭执行链路并等查询线程返回；卡在本地文件系统的读取不阻止收尾和进程退出；
- 安装：`prepareRun` 在模型意图之后、`prepareRunWithTools` 之前调用 Session 的 idle-only `setInstructions`。Session 不带任何指令段、这一轮也没有文档时不调用。安装结果记录在 live attachment 上（指纹、每份状态、是否带段），属于进程内事实；fresh 与恢复的 attachment 都从“未安装”开始，所以恢复后的下一轮按当前文件重新安装。已经开始的 Run 不受影响；
- 失败分类：确定读不了的文件（`access_denied`、`not_regular_file`、`outside_workspace`、`not_utf8`、`invalid_path` 和非暂时性的 `io_error`）只跳过那一份并逐轮说明；项目文件超时或明确的磁盘、网络断开时，交互消息停下让用户再试、照常发送或取消。照常发送时这一轮不带该项目指令，同一 Task 在本次打开期间不再重复询问，直到后来一次成功读取；全局文件读不到只跳过并说明。内核拒绝某一份记 `rejected`，另一份照常。这两类都记入已安装指纹，同一个文件不会每轮重复尝试，文件改动后重新读取。打开成功、读取本身失败（如另一个程序锁住了文件）时，指纹里这一份记成失败而不是打开时看到的大小与时间，所以下一轮即使文件大小和时间都没变也会重读。Session 无法更新但仍可用（内存不足、预算放不下、link 不可达等）时，这一轮沿用 Session 原有的 profile，不更新已安装指纹，下一轮重试；每份按 Session 实际带着什么报告：仍带着之前装入的这份段记 `update_failed`（这一轮用的是之前的版本），没带这份段时报告本轮读到的状态，读到了却装不进去记 `not_installed`（这一轮没有这份指令）；Session 忙时按 `TaskBusy` 让排队稍后再来。只有用户选了照常发送、项目文件暂时读不到、原 profile 确实装有项目指令且替换又被拒时，这一轮准备失败，消息原文可重发，不产生模型请求，原 profile 和指纹不变：不能向用户说不带项目指令却继续用旧的。其他安装失败仍按前述规则。Session 在更新途中失效（Agent 返回 `SessionPoisoned`）不属于指令问题：这一轮失败，attachment 标记为 poisoned 并交给既有的关闭流程，下一条消息经 Conversation 恢复重建 Session，新 Session 照常安装当前文件；
- 每轮报告：Run 记录运行期事实 `instructions`（每份的状态、是否截断、读取失败原因；项目文件不适用时为空）和准备时实际打开的项目文件路径，随 Run 投影，不持久化；路径是这一轮打开的那个文件，不按 Task 当前的根目录重新拼。重启前的历史和没有经过指令准备的 Run 报告为空，不据当前文件补写；
- 全局文件编辑：设置页通过 Product Control 读和存，在 Control 线程同步完成，与其他小型 Host 配置文件一致。读取与开轮读取一样先打开文件，之后的判断都以句柄为准（POSIX 上不阻塞地打开，不是普通文件就关闭不读）；读取不创建任何目录或文件，最多读 128 KiB：更大的文件只报告大小，不交给编辑器。不是文本、不是普通文件、读不了的文件报告原因。文件里出现 Host 持有的已知凭据时报告 `contains_credential`，正文不离开 Host；匹配用的是 Host 投影文本时的同一个已知凭据判断（`containsKnownCredential`）。revision 是文件字节的 SHA-256，文件不存在时是 `absent`；只有可编辑的文件（存在且可读，或不存在）才发布 revision。保存先校验正文：UTF-8 字节数不超过 32 KiB、合法 UTF-8、不含 NUL、不含已知凭据。然后打开当前文件，经同一句柄算出当前 revision 和它的真实路径；与编辑器载入时的 revision 不同就返回冲突和当前 revision，不写入。`~/.metawork/AGENTS.md` 是链接时，替换的是链接指向的那个文件：在目标文件所在目录写临时文件，POSIX 上沿用目标文件的权限，链接本身保留；指向不存在文件的链接不替换，返回 `write_failed`。文件不存在时只在 `~/.metawork` 不存在时创建它（POSIX 上为 0700）。写临时文件、fsync 后 rename 覆盖，再同步目录；rename 之前任何失败都不改变原文件，也不留下临时文件。检查 revision 与 rename 之间的外部修改不在保护范围内。保存不通知任何 Session：下一轮准入会发现变化。

### 2.10 消息收件箱

Inbox aggregate（`src/product/inbox.zig`）独占 MetaTeam 连接的识别规则、连接状态、身份、未读事实、同步工作及其排期、会话列表与 Renderer 请求的接纳；设备 key 只在 Application 使用。消息模块拥有数据目录 `cache` 下独立的本机镜像 `message.sqlite` 及其表结构（`src/product/message/cache.sql`）；Application 的镜像适配器（`src/app/message_cache.zig`）负责打开、失败分类、提交规则和查询。Application 的 inbox coordinator 执行注入的连接查找、timer、长连接、按通道划分的有界 worker 与 HTTP（Foundation 引擎，consumer `inbox`，isolation 按 MCP server 与连接 fingerprint 区分）。worker 持有 owned 请求、key 副本、窄 transport 与镜像的 SQL capability，从不持有 Product 状态。主线程按 binding 与身份代次校验结果，再交给 Product；代次不一致的结果整个丢弃。

- **识别**：候选是 MCP 运行时按自身准备规则会连接的服务器（`prepare` 判为 eligible），且为 streamable_http、无 OAuth、无静态 header。Application 在主线程解析 endpoint（敏感 endpoint 只经 credential storage 组装），交给 Inbox 的纯函数按 MetaTeam 公布的格式 `<服务地址>/agent/v1/mcp/k/<key>` 精确匹配；服务地址可带 base path，开放接口为 `<base>/open/v1/...`，主机名与显示名不参与。多个匹配取 registry 中最后一个，即最新创建的。停用、删除、不再匹配都是未接入；fingerprint 变化即新 binding，旧 key 清零、旧连接按 isolation retire。凭据库读不到时进入 unreachable，60 秒后或用户重试时再找。只在 MCP desired generation 变化、到期重试或用户重试时查找，不在每次 wake 读凭据库。
- **key**：只存在于 coordinator 的自有缓冲与 worker 副本中，用完 `secureZero`；只以 `Authorization: Bearer` 发往匹配出的服务 base，不进 URL、日志、projection、Bridge 或持久化；引擎不跟随重定向。消息逐条检查：每个解码后的字符串（含被截掉的正文尾部）跨块滚动匹配 key，命中的消息整条记为 `credential` 占位、不留正文；`/me`、`/people`、`/unread` 整份检查，命中按不可用答复处理。日志只记 consumer、状态码、正文字节数、各类条目计数与 phase/cause。
- **读取**：读取从不改变已读状态。未读总数与各联系人只来自 `GET /open/v1/unread`，数字以服务端为准。消息只经同步进入本机镜像，Renderer 的会话页全部从镜像读：
  - **首次同步**（镜像为空）：`GET /open/v1/messages?limit=500`，和向后同步一样在 HTTP 引擎的常驻通道上从早到晚流式读到底，每 200 条或约 1 MiB 正文提交一批；第一批定下 `tail`，每批把 `head` 推到本批最后一条有 id 的条目。整页读完且条目数不足 500 时，全局历史完整。
  - **向后同步**（`head` 不为空）：`GET /open/v1/messages?afterId=<head>`，不带 limit，在 HTTP 引擎的常驻通道上读到底，不主动切断，分批提交并推进 `head`。中途断线、空闲超时或取消时，已完整解析的条目照常提交；推进过 `head` 的立即再拉，没推进的按退避。`head` 只由这两种同步推进，镜像里任何一条都不晚于 `head`。`afterId` 回 404 时先查 `/me`：身份没变就重建镜像（清空本 scope 的消息与游标，revision 继续递增并记为重建点），重建完成前不再用旧的 `head` 同步，之后做首次同步；重建前读出的列表结果丢弃。
  - **列表往前翻**：`GET /open/v1/messages?beforeId=<tail>&limit=L`，L 从 500 起，超出页上限时减半并保留到下一次；读到一半的页不提交。`tail` 回 404 时查 `/me`，身份没变就改用 `before=<tail 时间 + 1>`。
  - **会话页**：打开会话时按 `peer=<id>&limit=50` 读一次该成员最新一页，用于带回编辑和回执；镜像里翻到头而该成员和全局都还没到历史开头时，按 `peer=<id>&beforeId=<镜像中最早一条>&limit=50` 往前读一页。每行记下读它的解析版本，以后解析规则变了，就能找出旧版本留下的 `invalid` 占位重读；重读本身等版本真的变了再加。这些按人读的页只写不晚于 `head` 的消息，每条都登记到被查询的成员；晚于 `head` 的触发一次向后同步。`peer` 回 404 时该成员的历史记为完整。
  - **身份**：`GET /open/v1/me` 给出当前组织里的成员 id；`GET /open/v1/people` 给出成员目录（排除本人，按 id 去重）。搜索在本地进行。当前会话卡片缺少标题时可逐个读取关联项，仅缓存其类型、标题和编号；用户打开详情的请求优先，文件下载仍由用户发起。
  - 只有健康项（向后同步含首次同步、`/unread`、`/me`）的结果决定连接状态：任一最近一次失败为 `unreachable`，401/403 为 `reauthorize`，三项都还没有结果为 `checking`。会话页、往前翻、关联项、下载、成员列表与发送的结果只属于那一次请求，401/403 为 forbidden，404/410 为 not_found，其余为 failed（发送另见下文）。
- **长连接**：`GET /open/v1/events`，`Accept: text/event-stream`，在 HTTP 引擎的常驻通道上读；只接受 2xx、identity 编码的 event stream，其他答复按断开处理。事件帧由 Foundation 的 SSE 合同按 HTML 标准还原，Inbox 给事件类型 16 字节、data 256 KiB；data 放不下的事件跳到末尾，只按类型处理。只认 `hello`、`message`、`read`、`org`，其他类型以及 `id`、`retry` 都不用：MetaTeam 不重放，重连间隔按它公布的。事件 data 整份检查 key，含 key 的整条丢弃，也只按类型处理。
  - **事件只是提示**：`hello` 就是 `/me` 与 `/unread` 的一次成功：确立身份、更新未读数，清掉这两项的失败和所有传输类退避，并立即向后同步、再读一次 `/unread`；读不出的 `hello` 改为查 `/me`。`message` 触发向后同步。`read` 进入 sync 通道上的 `apply_reads`：`who = me` 把这些消息在本机标为已读，再读一次 `/unread`；`who = peer` 记为该成员的已读回执（只增不减）。读不出的 `read`，或者排队超过 32 条的，改为向后同步加读 `/unread`。`org` 是身份清空（见身份变化）：worker 收到时就推进身份代次，在途的提交都丢弃，并结束这条连接。未读数以较新的事实为准：`hello` 按主线程把它交给 Product 的时刻排先后，`/unread` 按发出时排先后；在 `hello` 到达和交出之间发出的 `/unread` 算作较旧，由 `hello` 随后要求的那次 `/unread` 补上。
  - **期限**：连接 10 秒；从开始起 60 秒内要收到 `hello`（等响应头也算在内），之后相邻两个字节之间不超过 60 秒（MetaTeam 每 25 秒发一行 `: ping`）。看门狗和其他流式请求一样，在请求的取消等待里按计入睡眠的时钟检查。
  - **生命周期**：binding 可用（授权未被拒、本机库可用）时就保持，前台、后台都一样；同一 binding 同时只有一条，旧的 join 之后才开新的。结束后依次等 1、2、5、10、30 秒（之后都是 30 秒）再开，`Retry-After` 秒数作为下限（最多 300 秒）；只有活满 60 秒的连接结束时才从 1 秒重新开始，所以被账号的 10 条上限挤掉的连接不会每秒重连。`org` 之后同样按退避，不立即重连。401/403 停止长连接和一切同步，直到 binding 变化或用户重试；用户重试时，等待重连或已停止的长连接立即重开，在线或正在连接的保持不动。binding 变化时重新开始计退避。
  - **worker**：只还原和投递事件，不碰镜像。它把最新的 `hello`、`message` 提示、有界的 `read` 队列和溢出标志、`org` 写进邮箱，每个事件后唤醒主线程；唤醒失败时，下一个字节到来时再唤醒，最多晚一个 ping 的间隔。长连接在跑时，timer 至少每 60 秒读一次邮箱。长连接不算在途请求，不启动 100 ms 的 busy timer；只有被要求结束后、join 之前才算。
- **本机镜像**：按 `sha256(规范化服务地址 ‖ 成员 id)` 分区，同一账号换设备 key 或重装连接不换分区；换账号、换组织即换分区，其他分区留在本机。`connection_owner` 记连接上次确认的成员 id，离线启动时先显示该分区，`/me` 回来再确认。提交按来源受限，在一个事务里完成：重建或换库之前发出的观察丢弃；用户发出（`out`、`self`）的消息发件人不是本人时整批丢弃并查 `/me`，确认身份没变后这些 id 记为 `invalid` 占位照常提交，向后同步、往前翻的全局页和按人读的页都按同一份已确认 id 提交。同一消息再次观察时内容取最新观察，但读不出的观察不覆盖已可读的行，只有含 key 的会把它降为占位；回执只增不减；`readAt` 非空就标已读，为空时只有自请求发出后没改过的行才改回未读。每个事务把分区 revision 加一，盖到改动过的消息和展示它们的会话上；换库或改用内存库时从 Product 记住的下限加一开始并记为重建点。打开时：更新的版本写过的文件不动、本次运行用内存库；暂时性失败、迁移执行失败或连接设置不上（与文件内容无关，换新文件也一样）用内存库；损坏或迁移不符时先把 `-wal`、`-shm`、再把主文件改名为 `.quarantine*`，三步都成功才新建空库，否则用内存库。运行中磁盘满（已回滚）时写库的同步暂停 60 秒后重试，之后第一次写入成功即恢复原来的存储状态；文件忙、内存不足或语句与结果不可用时，同一实例上按这项工作自己的退避重试并记日志，语句不可用只由用户重试清除，都不改连接状态，也不会让请求无间隔重发；实例不可信或损坏时停下所有用库的 worker、关闭并重开，损坏的先隔离，第三次改用内存库。不做淘汰。
- 旧镜像的回执无法可靠归属到收件人时，升级会清空各分区的消息和会话，重置同步游标并推进重建点，保留连接上次确认的成员。读会话页时，单条缓存消息的内容解码失败就按原 id 和时间返回 `invalid` 占位，同页其他消息照常显示。
- **自己**：`direction = self` 是用户发给自己的消息（同一账号的 agent 互发，或包含自己的群发），归入合成的 `me` 会话（MetaTeam 自己的 `peer` 名），群发还归入其他每个收件人；用户自己的成员 id 不成为会话，未读里的本人 id 归入 `me`。
- **工作会话的来源身份**：Host 以规范化服务基址（含部署路径）及 `/me` 确认的成员 id 区分账号，随组织变化。任务关联需要详情实际返回有效编号并明确表明是任务，或在未声明类型时给出可识别的任务进度。
- **身份变化**：`/me` 或 `hello` 给出的成员与当前不同（包括从未知变成已知），或连接被替换、解绑、长连接收到 `org` 时：身份代次加一，取消用镜像的 worker，清空各项待办、退避、未读事实、成员目录、已确认不符的消息和列表，回答所有挂起的会话请求 `unavailable`；确立新身份时写入 `connection_owner`，读出新分区的列表，立即同步并读未读。

- **关联项**：`/open/v1/tasks/{id}` 的 id 可能是任务、分享的文件或项目，声明了 `type`（task、file、project）时以它为准；否则按字段区分：有 `tag` 或 `mime` 是文件，有 `progress` 是任务，带 `files`/`fileTags` 是项目，其余仍按任务。返回的 `id` 优先于请求的 id。可选字段与列表项缺失或类型不对时只略去它们；子任务与项目文件按 id、分类按名称去重。文件的 `downloadUrl`（带签名、10 分钟有效）与 `webUrl` 不进入任何 projection：下载时 coordinator 重新读取一次该文件，校验 `downloadUrl` 为 http/https、无 userinfo 与 fragment、不含设备 key、不超过平台外部地址上限，再交给 Host 的外部打开能力在系统浏览器中打开，只回结果。
- **发送**：`POST /open/v1/messages`，正文 `{"to":["<成员 id>"|"me"],"text":...}`；只发往 Inbox 能命名的会话（列表中的、未读联系人、成员目录里的，或 `me`），其他回 `unknown_peer`、不发送。`X-Request-Id` 是 Renderer 生成的请求键。引擎从不重放 POST，coordinator 也不重试：只有用户的重试会以同一个键再发一次。没有答复或 5xx 为 `failed`（同键重试至多被接受一次），400 类为 `rejected`、401/403 为 `forbidden`、404 为 `not_found`，这三种对同键会一直重放，Renderer 不提供原样重试，改过的消息用新键。同一时间只发一条，第二条回 `busy`；发送不被新请求取代，连接变化或 Bridge 断开都不取消它（断开时立即以 `superseded` 回答，结果不再发送），只有关闭时取消。2xx 即已发送：答复里的那条消息流式解析后随结果交给 Renderer 提前显示，不写入镜像；读不出也仍是已发送。发送成功或结果不明都触发一次向后同步，由它把消息带进镜像。不发给 `project`，不带 `taskIds`。
- **已读**：只有 `POST /open/v1/read`（正文 `{"peer":<成员 id>,"upTo":<消息 id>}`）标记已读，只为用户看到的内容发出。Renderer 在会话页显示、窗口可见且应用在前台时，取本次打开期间看到的最靠后一行（行有一半在视区内、占视区一半，或底边在视区内；提前显示的发送回显不算），500 ms 后经 `metawork.inbox.markRead` 交给 Host，往上翻不回退；只有看到的行里有对方发来的未读，或服务端仍把该会话计为未读时才交；Host 没有接受的，页面下次显示时再交，同一条只在服务端仍计未读且计数变了时重交。Product 只在前台、当前 binding 与成员、授权有效、能命名该会话时接受，每个会话记最近 4 个候选（再次看到的移到最后），在 sync 通道上排在 `rebuild` 与长连接 `read` 事件的写入之后、`unread_refresh` 之前，一次一个会话；接受之后又来的候选让它再跑一次。worker 在镜像里取候选中会话顺序最靠后的一条：晚于 `head` 时等向后同步推进后再发；镜像里到它为止没有未读、服务端计数也为 0，或与上次成功的标记相同且服务端计数没变时不发；候选都不在镜像里时（如重建后）原样发最后一个，由 MetaTeam 决定。成功后本机把到它为止的收到消息标为已读，并立即读一次 `/unread`。成功和其他请求一样清零传输类退避。404 与 400 丢弃该会话的候选，用户再看到时重新发；传输类失败保留候选按退避重试。已读不进入健康项、不改变连接状态。身份变化清空所有候选。
- **会话列表与正文**：列表是镜像里按最近活动排序的前 K 行（K 从 200 起），加上服务端有未读、镜像里却没有消息的联系人，以及正在查看的会话（即使不在前 K 行、甚至镜像里没有）。每行带 revision，正在查看的会话取 `max(行的 revision, 重建点)`。往下加载更多会话时，镜像里还有就把 K 加 200；没有了而全局历史未完整就往前翻一页（见读取），完成后 K 加 200。会话页每页最多 50 条、正文约 512 KiB；`changes` 按 revision 分组返回，带回已包含到的 revision，可续读。接不上 Renderer 手里内容的页回 `complete = false`，Renderer 改读最新一页：重建或换库之后、同一个 revision 超过一页 50 条、往前翻的锚点已不在镜像里、`changes` 放不进结果上限。
- **排期**：同步工作各有待办标志：`me_check`、`rebuild`、`apply_reads`、已读、`unread_refresh`、`list_backfill` 在 sync 通道上一次一项按此顺序执行，向后同步在自己的通道上并行；有未完成的 `me_check` 时不启动向后同步。没有长连接期间（包括正在连接），应用在前台且授权有效时每 10 秒一轮：先 `/me`，再向后同步与 `/unread`；长连接在线时不轮询。回到前台时若距上次向后同步满 15 秒立即再同步，长连接在线时也一样。长连接的 `hello` 与 `message`、发送、回到前台、身份确立、重建、按人读到晚于 `head` 的消息都是新的触发，越过传输类失败的退避立即执行。失败依次等 30、60、120 秒，此后每 300 秒，`Retry-After` 秒数作为下限（最多 300 秒）；同一 binding 上任何请求成功都清零传输类失败的退避，内容类失败（单条超过 64 MiB、答复用不了、400）的退避只有用户重试才清零。401/403 停止一切同步，直到 binding 变化或用户重试。向后同步提交了新收到的消息后立即读一次未读；`/unread` 结果里为 0 的联系人，只把请求发出前没改过的本机标记清为已读。
- **响应**：MetaTeam 未公布响应 schema，只读用到的字段，未知字段忽略。消息列表按条流式解析、按条隔离：缺字段、类型不对、`direction` 是新值、`out` 没有收件人或时间读不出的消息记为 `invalid` 占位（保留 id、时间和能确定的会话归属，正文不留），没有可读 id 的条目只计数；只有 JSON 本身或外层结构不对才算整份不可用。单条正文保留 1 MiB，超出部分读完丢弃并标记截断；单条在网络上超过 64 MiB 时这一项失败，是唯一会让同步停住的情况。带 `limit` 的页保留正文超过 4 MiB 或网络字节超过 16 MiB 时减半重读。数字 id 保留 JSON 原文作为字符串，只用于判等与原样回传，不经过浮点；时间接受 Unix 毫秒或 ISO 8601；晚于 JavaScript 能表示的时刻（8.64e15 毫秒）时，可选时间只丢这一项，消息自身的时间读不出则记为占位。流式请求只限连接 10 秒，此后按空闲计：等响应头时首次同步与向后同步 60 秒（等 MetaTeam 确认服务端是否边算边发，确认后只改这一个值）、其他 15 秒，答复开始后相邻两个字节之间 15 秒；等待 inbox 锁和提交事务的时间不算空闲，看门狗在请求的取消等待里按计入睡眠的时钟检查。其他请求仍有整次期限。放不进一个 Bridge 结果的详情按长短裁剪：文件内容、描述、最早的进展、子任务、项目文件列表，并分别标注。
- **关闭**：coordinator 在 Bridge 证明静止之前关闭：撤销 timer，取消并 join 所有 worker，包括 MetaTeam 一直不结束的长连接（提交中的事务照常结束），给未决读请求和挂起的会话请求回 `unavailable`、未完成的发送按答复或 `failed` 回答，清零 key，retire 连接，关闭镜像，最后通知 Inbox 停止。

工作台交接以 MetaTeam 服务身份、已核实的成员 ID 和详情返回的任务 ID 为依据。Product Task 拥有关联，一个本地会话最多关联一个远端任务，同一远端任务可有多个本地会话。Host 随关联保存消息引用过的编号别名。首次关联设为默认，打开其他会话保留默认，同一任务不同编号合并后若出现两个默认则清除歧义，由用户指定。关联、解除、设置默认及创建回执均须由任务历史确认提交后发布。创建和首次关联共享一次限定范围的事务，创建操作仅固定成功结果，数据库重建后旧草稿不能按重用的本地编号寻址。

## 3. 并发与生命周期

- 每个 Agent Session 至多一个 in-flight operation；Run、manual compact、Session mutation 与 destroy 互斥。Conversation recovery 按 §2.2 的 Task-owned active-operation 槽互斥，成功提交后才形成新的 Session attachment；
- 每个 Session 在创建时绑定 immutable ExecutionConfig generation；默认配置变化不热替换 live Session，显式 Task rebind 也必须形成新的 Session attachment；
- Product Control 创建、排队、取消并关闭 bounded Executor；Agent Runtime 不接收 scheduler capability，worker 只能从 Product Control admission 进入 Agent 调用；
- 审批事务使用独立于 Run 池的有界控制执行容量；所有 Run 等待权限回复时，模式保存和审批委托仍必须能够完成，不能形成 Run 等待委托、委托保存又等待 Run worker 的依赖环。checkpoint/mutation、history confirmation、canonical readback 与退休复用同一审批 Job 和已有持久化协议，不建立第二套 writer 真源；主线程 admission、Task lease、Session idle fence、结果确认屏障和 source/target freshness 仍适用。关闭时取消 queued/running job，join 该 lane，再接纳确认事实与释放其引用；join 之后的最后一次历史写入不再为没了结的切换让路，写下的是已确认的模式，结果未知的写入仍留给下次启动核实；
- worker job 只持 owned payload、稳定 record reference、scoped Agent Session access 和完成本次工作所需的窄 capability，不保存 Product Control、aggregate Runtime 或主线程可变状态指针；
- queued cancel、worker completion、terminal publication 与 worker reference 必须各自 exactly once 收口。terminal fact 在通知、释放引用或触发外部 owner 前完成 write-once publication；
- Bridge/main thread 不执行长耗时 Agent 调用，也不等待 permission。Renderer response、snapshot failure 与 transport disconnect 只作为 typed transport fact 进入 Product policy，默认不能中止后台 Run 或覆盖 terminal cause；
- Attachment staging 使用独立 bounded execution lane；native picker 返回后，先进行 worker 探测，再由 Product 全量预留并提交有界复制。DOM 初始化、单块写入与原件同步/UTF-8 校验也使用短生命周期 job，不建立等待 Renderer 的常驻 worker。取消撤销后续写入资格，等待已冻结 writer lease 的 completion 和句柄关闭，再清理候选并确认；shutdown 必须先停止输入并 join 该 lane，随后才释放 store。completion 回主线程后必须重新校验 batch、connection/window grant、shutdown token 与 staging identity，再推进图片准备。添加附件时，同批图片逐张交给附件 worker 解码并转换，主循环只交接与安装，不执行 Native 解码；stale completion 撤销候选并按物理清理结果保留必要 debt。解码、缩放、编码与缩略图派生都归附件 worker，原件、预览与模型引用的生命周期由[附件能力](#26-文件-attachment-staging)定义；
- File Preview 使用独立于 Run、catalog、restore 与 MCP 的 bounded execution lane。worker 只接收深拷贝的 root-relative locator 和读取上限；识别图片及实际大小后才在 lane 锁内预留图片额度，文本不占原图槽，文件 IO 不在锁内执行。完成回主线程后以同一身份重新解析并核对结果未变；文本执行 credential redaction，在 WebView 上限内的图片原件（含容器尾部）按主线程步骤预算扫描凭据后写成预览副本，按地址交付（见下一条）。图片的缩小版和超限原图的适配版由 worker 派生：读入源文件后经 Application 的 Native 解码能力按所需像素数边解码边缩小（不分配原尺寸缓冲），随即清零释放源文件，再用 Foundation image 在规格内编码；派生字节在主线程一次扫描凭据，缩小版整件随一次应答交付，适配版与原图一样写成预览副本。只派生 64 MiB 以内、头部声明最长边 16384 与 1 亿像素以内的图片，超出的回答 `image_limit`。原图预算覆盖读取、检查与预览副本，不在移交间隙释放额度，交付适配版时计适配版字节；只为判定或派生而读的源文件（描述、缩小版、超过 10 MiB 的查看）改计派生额度：源文件合计 64 MiB、解码缓冲合计 40 MiB，不够时回答 `busy`；取消、期限、安全代次及 shutdown 统一回收，worker 未物理结束时不能提前确认已释放。raw bytes 不进入 Product history、Snapshot 或日志，落盘的只有预览副本；具体容量及 wire 由 [Renderer Bridge 合同](renderer-bridge-contract.md#file-preview-command) 唯一定义。文件描述走同一 lane、同一次读取和同一段判定，只在最后丢弃字节、留下类别、大小与能否预览，所以描述与预览不会得出不同结论；能按视频读取的只有在原位播放的身份（Host 生成的视频引用与成果），音频则任何工作区文件身份都能读，视频、音频和 Office 文档共用一个整份读取名额，交付播放的视频和音频合计最多 4 份；Office 文档按扩展名和文件头识别，不解包，名额占到它的副本释放为止，所以在途与播放的副本合起来不超过 Control 固定的位置数。共享容器 leaf 只报告格式、尺寸、动画和结束位置，生图严格结束策略与预览允许尾部策略分别由调用方拥有；
- 预览副本是图片、视频、音频和 Office 文档交给界面时写的临时文件，由 File Preview lane 拥有，同一个预览任务从读取一直拿着它到释放，取消、授权复核和 shutdown 都走这个任务：
  - **种类与位置**：[运行时数据](data-storage.md#1-先分种类)，单独的文件，放在登记的 `previews` 目录。Agent 不能写，读之前要问用户。文件名随机，与原文件无关，由[文件系统合同](filesystem.md#63-stagecommitdiscard流式写入)的 `stage` 建立，没有格式和版本。
  - **写什么**：只写读到的那些字节，在 worker 上写；图片、视频和音频先通过凭据检查，Office 文档不查。原文件之后怎么变，都不影响已经交付的内容。
  - **写不出来**：磁盘满、没有权限时，这次预览回答失败并记日志，不重试，写了一半的文件删掉。启动时这个目录打不开，图片、视频、音频和 Office 文档在这次运行里都这样回答，没有别的交付办法；文本和缩略图不受影响。
  - **谁删**：图片和 Office 文档由界面取完后立即释放；视频和音频在关闭或离开保留区域时释放。Task 或工作区失去授权、安全代次变化、界面重新连接和应用退出也都释放。释放时删除文件。
  - **没删掉的**：崩溃、强制结束或系统暂时占用留下的副本，下次启动取得单实例锁之后清掉；只删名字符合格式的普通文件，不从上次的副本里读任何内容。
- 工作区文件只有一种带类型的身份（Run 文件引用、成果，或工作区相对路径），由 Product Control 在一处解析成 Workspace id/epoch/root 与相对路径：任务未删除、带 Run 的身份要求该 Run 可见、工作区授权与根一致、路径与根不含已知 credential。解析在主线程进行，不读文件，结果只借用；等待 worker 的调用方持有深拷贝，完成后以同一身份再解析一次。工作区目录以同一套工作区规则接纳。两者在既有 File Preview bounded lane 中执行，worker 只持有深拷贝事实。目录只枚举请求的一层，路径逐段 no-follow 打开，不授予工作区外路径或跟随链接的能力；文件预览复用文本脱敏与原图检查/交付；Office 文档不查凭据，规则与理由见[产品需求](requirements.md)。完成、按地址读取、取消与 shutdown 继续检查当前授权；目录名在发布前检查当前已知凭据，命中条目整体省略，不发布被改写后仍可点击的 locator。目录与文件内容不写历史、Snapshot、日志或磁盘缓存；目录上限和 wire 由 [Renderer Bridge 合同](renderer-bridge-contract.md#workspace-file-browsing-commands) 唯一定义。
- Host 生图文件引用使用 Agent 验证的当次保存凭据，来源随既有 file reference 持久化；旧记录缺省为普通引用，恢复不解析工具文本补授来源。该来源可以直接预览，同时是会话成果投影的一个来源（见 §4.3 成果段），不等同于文件变更；
- Host 生视频引用复用生图的回执接纳、助手展示锚点和历史持久化。历史记录将视频来源与锚点状态分别编码，读入时将旧视频状态归一为可信视频来源及锚点状态，再按同一规则验证。文件读取沿用 File Preview 的引用授权和生命周期。资源上限与释放规则由 [Renderer Bridge 合同](renderer-bridge-contract.md#mp4-preview) 定义。
- File Changes 使用独立单 worker、有界 in-flight 的 artifact lane。diff 在入队前按当前及历史 Task credential 脱敏，worker 只持有 immutable Task/run/change identity、owned diff 和专用 store capability；完成回主线程后重新校验 Product artifact ownership。stale 或 Task 已删除的成功写入立即回收，读取结果在跨 Bridge 前再次校验引用仍属于同一 Task/Run/change；
- async completion 必须按开始时冻结的 attempt、object identity、epoch/generation、attachment 与 shutdown token 全量重新校验。任一 token stale 都只销毁 candidate，不安装、不自动重放原请求；
- capability 只在同步调用或明确的 worker lifetime 内借用；关闭开始后不得建立新的 job、timer、callback 或 responder 对 owner 的引用。

自动评审的审批权与历史仍由 Task 拥有；独立 `permission/review` leaf 只构造有界输入、发送固定策略并严格解码一次无 Tool Completion 的建议。这次调用是一次[辅助调用](completion-architecture.md#7-辅助调用)：路由是当前 Run 的模型，是否关闭思考看本轮 execution binding 冻结的该模型声明；整次期限 60 秒，连接 15 秒，输出上限 4096 token。关闭思考时不降低输出上限：上限只是封顶，回复本身很短；而服务可能接受关闭字段却照样思考，较低的上限会让这类回复在给出结论前触顶、转人工。Product Control 拥有独立、有界的 job 执行与回收，不借用被同步 callback 占用的 Run executor；job 由辅助调用的有界 job 池承载，同时最多 8 个。job 只持有深拷贝输入、冻结 execution binding、独立取消 token 与身份令牌，不持有 Task/Run 指针、Session access 或 Task worker lease。取消中和尚未回收的 job 仍占容量；shutdown 必须先取消并 join 全部审核 job，再释放 Completion、execution binding 及其依赖的 transport owner。删除 Task 不等待审核 job 的 Task lease，迟到结果由身份重新校验丢弃。

Task 拥有捕获的自动评审模式、当前请求状态、结果接纳与审批历史。preparation 只转移有界 owned 输入和完整身份令牌，用户文本或明确选择的 Skill/附件 metadata 可解释意图；未提供的 Skill 指令、附件内容和脚本效果不得被猜测为授权。超限或准备失败保留原人工等待，同一请求不因轮询重试，只在新的请求重新准备。 固定 Host 生图工具的评审输入还必须携带 Agent 拥有的实际效果说明，明确可能收费、失败或中断后可能已生成及不可自动重试；只按精确 Host namespace/name 取得该事实，同名 built-in/MCP 或模型参数不能提供或覆盖它。效果事实不授予权限，不携带 credential 或推测价格，也不改变[产品需求](requirements.md#55-审批与输入)定义的自动评审资格。

审核必需输入包含当次用户意图、最近一段 Agent 文字、工具名、参数和工作目录；必需输入超限拒绝而不截断。消息引用的内容不是用户的指令：它附在那条消息的原话后面，单独标明，写成 JSON 一行；用户的话和选中的历史都放完之后才用剩余空间，合计至多 2 KiB，放不下就只注明有引用，不会因此转人工。历史消息的引用只注明，不给内容。历史用户指令从最新完整消息组向前选择连续后缀，按最终 JSON 编码使用全部剩余容量，首个放不下即停止并计数省略消息，不能使合法必需输入失败。对话里可能有写自其他应用的部分时（Task 记着任何一段别处写的内容，不论标成谁写的；停止共享以后仍然算），评审输入的 `host.unseen_user_messages` 说明可能有用户消息没有提供，策略正文后面接上针对这一项的一节，要求从严判断、拿不准交给用户。它只说有这件事，不带那些消息的内容、标题或数量，算必需输入，不会因为放不下而省略。没有这样的部分时，请求和策略都不变。当前 AgentCore 合同没有提供与待批请求绑定的完整前序工具调用事实，因此历史工具输入和结果不进入评审输入；Host 观测顺序、进度采样或单条 Permission provenance 不构成完整性证明，不据此选择旧脚本内容作为补证。Product 在发送前脱敏已知 credential，并按 JSON 解码后的字符串处理转义值；builtin、Host 与 MCP 统一复用现有参数脱敏和有界输入，不因 namespace 或没有工具描述整类回退；准备失败保留人工。上下文和原始参数仅存在于有界内存，用完清零，不进入日志或历史。策略引用、lifecycle 注释不进入模型请求。审核建议经 projector 脱敏后，先保存在当前请求运行期状态；转人工不预建 UiRecord，回答或取消时才随唯一终态记录保存可选 `review={outcome,cause,reason,duration_ms,usage}`。`duration_ms` 是请求处在审核中的时长，用 Control 交给 Task 的单调时钟量，与是否记日志无关；从没送审的（`not_started`）没有。`usage` 是审核模型报告的 token 数，只在模型回复过时有：回复了但不是有效结论（无效输出、超长、未完成）也算；超时、取消或看门狗不可用发生在回复已经到达之后的，也带着那次回复的 usage（Completion 在取消之后到达的回复直接丢弃，所以这只在 `complete()` 返回后才到期或取消时出现）；回复之前就结束的和连接失败没有。审核还在进行时请求就被别的事结束，记 `superseded`：被人回答、随 Run 停止或会话关闭、无人值守的请求被释放（计划再次到点），或审批模式从自动审核切走后再由人回答。它不是失败，没有 cause、理由和 usage，只记已用时长。审核已经转给人的请求，切换审批模式时保留原来的审核审计。审计只属于它评审过的那个请求：之后不经审核直接转给人的请求，不会带上前一个请求的审计。审核进行中，Task 详情发布审核的墙钟开始时刻。这个时刻只在进程内，不落盘。复制早于 settle/invalidate，rollback 恢复当前解释。旧 `review_reason` 仍仅属于 reviewer 决定，人工和取消的模型理由只进入 `review.reason`；取消没有决定来源。请求解决前崩溃或终态保存失败可能丢失本次原因，不承诺完整审计；旧合法历史未带来源时仍按原用户决定恢复。Completion 生命周期由[Completion 架构](completion-architecture.md#6-取消与生命周期)定义；模型判断不是安全边界。

准备与提交均在 Host 主线程经过 Task authority。结果接纳必须精确匹配 Task、Run、generation、binding、Workspace epoch、route、request、policy 与评审 generation，并重新确认当前 Workspace authorization 和当次 `responses[]`。`allow_once` 只映射 `allow_once`；`deny` 不回答 Core，和 `needs_user` 一样带理由以 `reviewer_concern` settle 为人工，审计 outcome 仍记 `deny`，交互式和无人值守的 Run 都是如此；其他建议、失败、取消、超时、容量或准备不足均 settle 为人工，不重试同一请求，不使原 Core request 过期。人工与自动共用既有 prepare/deliver 入口，谁先被 Host 接纳谁生效；人工 prepare 立即使旧评审失效。自动 candidate 必须 confirmed durable commit 后才能 deliver，失败或 outcome unknown 回滚并保留人工等待，不沿用人工决定的 best-effort 保存路径。
审核不替用户拒绝，所以没有连续拒绝计数：同一 Run 里被判 deny 的每个请求都按上文转人工，保留原 callback，不提交未解决记录；用户回答后下一请求照常准备评审，rollback 保留当前解释。不存在整轮人工接管、Core mode mutation 或自动重发。此前版本以 `rejection_limit` 留下的审计（同一 Run 第三次连续拒绝转人工）照旧严格解码，Host 不再产生它。

人工回答入口的前置生命周期同步不得先接纳自动评审结果；有效人工回答通过当前 Task/Run/request 与当次 choice 校验后，在 Task prepare 中使对应评审失效。过期、非法或无法校验的人工响应不能撤销有效评审；已经先被 Host 提交的自动决定也不能被后来回答撤回。
投递失败后按现有事务回滚并重新提交该观察。Task 状态失效不等于 worker 已静止：Control 必须取消、等待 Completion/watchdog 与 worker 收口后才能释放准备数据和 credential，不能用 Task 删除阻塞或遗留 lease 代替该责任。

首个 Run 的自动标题由 Task 决定何时请求、用什么输入、能否替换标题；请求本身是一次[辅助调用](completion-architecture.md#7-辅助调用)，由 Product Control 在这一轮被接纳后立即作为独立 job 启动，与这一轮并行。job 只持有第一条消息的副本和这一轮模型在 Task execution 上的冻结副本（含准备时的凭据），不持有 Task/Run 指针、Session access 或 Task worker lease，因此不推迟 checkpoint、排队输入、审批切换、恢复或删除；它的请求走窗口进程的 Completion transport，不占执行链路，与这一轮的第一个模型请求同时发出时只共享服务商与密钥。每个 Task 只为第一轮请求一次；job 池同时最多 8 个，池满时标题等下一个空位。只有 Task 删除、用户改名或应用退出时 Control 取消 job；这一轮被停止、失败或 Session 关闭都不影响它，job 自己持有所需的一切。回答回到主线程后按请求身份重新校验，已不需要或不是同一请求的结果直接丢弃，保留临时标题。整次期限 15 秒，输出上限 4096 token，模型声明可以关闭思考时关闭。回复离开 job 前遮掉这次请求带的凭据（自定义服务商的占位 key 除外），成为标题前再按本轮凭据投影；job 在池中时，Task 的退役凭据不释放。

Application 关闭 Product 路径时必须遵守以下顺序：

1. 停止 Bridge ingress、新 Product admission、Schedule/MCP timer 与会产生新工作的 coordinator；
2. 停止独立 execution lane，并在主线程 drain completion、重新授权、脱敏且 settle responder 恰好一次；
3. 取消 queued/running Product jobs，join Executor，并等待 Task access、worker reference 与 aggregate completion quiescent；join 期间主线程持续按最终屏障的同一方式消费 Agent 事件，因为跨进程的 Run terminal 排在其 Session 已入队事件之后，靠消费者让出的空间才能送达；
4. 停止 Product 对 Agent 的新调用，再结束与执行进程的链路：执行进程据此执行完整的 Agent Runtime shutdown 后退出，宿主的宽限期限界住不退出的进程；宽限期从开始停止时计，覆盖写完已排队消息、等子进程退出和等读线程三段，到期结束子进程；
5. 完成最终 event drain 与 lifecycle sync，才释放残留 attachment、execution authority、aggregate 和 Product Control；
6. Models 停止新管理命令，取消目录定时器，cancel/join Metask catalog与模型测试 worker并释放 credential vault port；Metask 凭据端口在停止后不再被读，不另行释放；Account committed shutdown effect取消自身 timer、join attempt worker并清空 Account 平台 port；随后 Application 才释放两个彼此独立的平台 binding。

Agent Session、callback、UI request、event pump、close race、错误映射和 Agent Runtime 内部销毁顺序只由[AgentCore 集成契约](agentcore-integration.md)定义；Product/Application 不得拆开或替代 Agent-owned shutdown fence。

### 3.1 产品视图与执行推进

Run 准入时预留固定容量的独立 owned 错误存储，Product 在 Agent 结果释放前按值复制合法 `model_error` 并随终态一次性发布；捕获不新增分配失败点，Run 关闭静止后唯一释放。其容量复用 Agent 公共错误值，不借用 Session 或 SDK 存储；冷历史仅为实际存在的错误分配该固定值，保持历史记录本体的既有内存上限。Host 使用既有 credential projector 清洗 message、code、type 与 request ID，分别保留上游截断和 Host 清洗/截断事实；后续首次获知、替换或释放凭据时再次清洗。该观察不改变 Agent 执行结果、Session disposition 或 Product 原有终态优先级；普通 ABI/callback 或后续 pipeline/合同失败附带的合法观察仅作补充。Agent Run identity 只作执行来源，不成为 Product 路由。错误正文不进入日志或 event pump，不从 diagnostic 反推详情。

来源类别在执行准入时从 Models 的真实来源冻结为 Metask 或 Custom Provider；历史缺失时保留未知，不从模型名、协议或当前绑定猜测。Task policy 根据正式 Run 结果、原因及模型错误的 category 与来源派生处理建议，Renderer 按建议呈现文案与入口。设置建议只在能确定问题出在某个设置页、且只有去那里才能修好时给出：Metask 的鉴权或付款分类提供 Account 设置入口，Custom Provider 的鉴权分类提供模型设置入口；Custom Provider 的付款分类要到服务商处处理，权限、模型不存在与请求无效没有 MetaWork 设置页能修复，来源未知时无从确定设置页，这些情况都不给设置建议。主结果为 provider_failure 且来源为 Metask 时，policy 只以 Metask 网关已登记错误码逐字节匹配 `code` 识别第一方原因，不解析 message、type 或 HTTP status，也不依赖 category；已登记四个：`insufficient_balance` 表示该 Metask 账户可用余额和套餐额度不足，派生余额不足的原因与充值建议；`account_suspended` 表示该 Metask 账户已被停用，派生账户停用的原因，不给建议；`vip_level_required` 表示账户的 VIP 等级不够用这个模型，派生等级不够的原因与会员页建议；`concurrency_limited` 表示账户同时进行的请求已达上限、自动重试后仍失败，派生并发已满的原因，不给建议。未登记、缺失或经 Host 清洗改写的 code 及其他来源仍按通用建议处理；识别出的原因同样随投影派生，历史 Run 按已保存的来源与 code 获得。充值与会员页入口是否可用取当前 Account 状态，不从历史错误继承。建议不改 Account 状态、余额、Models 可用性或当前 generation，不执行登录、支付、模型测试或整轮重放；`retryable` 只描述上游请求层。非 provider_failure 的补充模型观察只作诊断。输入准备只使用安全的原始 Run 输入，填回仍需当前 Task 可接收输入且空闲。发送经过现有准入，附件历史不恢复文件授权。Run 反馈随投影派生，不写入持久化。

产品终态映射消费 Agent 的实际终止效果和独立首个 Host 故障，不因 `termination_signal` 非空就覆盖 Core 已发生的失败。无独立 Host 故障时，模型鉴权失败后 Stop 得到 `too_late` 仍为 failed/provider_failure，保留模型详情与适用恢复入口；工具失败同样保留 tool_failure。调用前阻止、实际 aborted 和受控关闭分别按相应控制事实处理；finalizing 中接受并实际生效的 Stop 可合法收口为 aborted，不补造已被 Core 省略的模型错误。Stop 后真实 callback/事件故障仍有确定的 Host cause，关闭导致的合法 UI callback 结束保留 session_close。permission_required 继续具有显式产品优先级；已确认凭据更新故障分别以 dependency_contract_failure、resource_limit 或 agent_failure 解释，合法模型观察仅作补充且不提供恢复动作，合同违约仍抑制其公开交付。

Task policy 为正文、索引和 Workspace 聚合派生同一个导航信号。需要用户处理的等待优先，其次为执行、自动评审、Compact 或恢复进行中，再次为删除失败，最后为最近正式 Run 的失败或中断。Run 停止、取消和历史 Compact 失败各归所属操作。归档 Task 不参与 Workspace 计数，完成未读独立于导航信号。

一个待答请求是否在等用户，由 Task policy 一处判断；系统通知、Task 排序、无人值守的计时和上面的导航信号都用它。审核器将要接手（哪怕评审还没开始）或正在评审的请求不算，转给人以后才算；正在停止或已经结束的 Run 的请求不算。Control 在每轮生命周期收完评审结果之后再看一次，所以转给人的请求在同一轮里就通知并开始计时，不等下一次唤醒。

Product aggregate 独占产品事实、局部事务和执行资格。Product Control 投影只读取已经提交的事实，生成用于展示的摘要、页面上下文、当前 Task 和有界历史，不接纳 Run、不推进 lifecycle、不提交历史。Bridge 可达的版本、Workspace、Task、catalog、permission 与视图查询适用同一约束。Application 按明确 command、Agent event、worker completion 和 lifecycle wake 安排业务推进；有无 Renderer、读频率、分块和重试不得改变必要的推进路径。

投影按稳定产品 identity 和内容版本维护有界编码缓存。无关 Task 的正文不参与局部展示更新；terminal Run 的脱敏、coverage 或关联事实变化仍须使对应块失效。缓存只保存可重建的产品视图，不成为产品事实或持久化的第二 owner。容量不足时淘汰可重建块，不能缩小产品限制、丢失历史访问能力或把合格数据永久变成不可显示。

大视图读取使用 Product-owned 的单个有界冻结计划。begin 冻结同一提交的 owned 事实；有界准备步逐块比较版本，不能推进业务或重新采样 aggregate。Tool 记录不进入大视图：Run 只带 Tool 摘要与文件引用，记录由按页读取命令在主线程同步格式化，每页源文本至多 256 KiB 且至少一条，与大视图使用同一 credential 集合。准备期的 credential 副本仅在 Host 临时 owner 内存在，完成或取消即清除；原始工具 JSON 与 credential 不得进入缓存、Bridge payload 或 worker。ready 计划只持已脱敏的 owned 内容、结构和内容版本，按编码预算逐步写入调用期借用的运输 buffer。工具展示只有一个 formatter；解析、脱敏、JSON 编码和缓存回填仍由 Product 拥有，Bridge 只承运准备状态、读取 identity 和 bytes，Renderer 只等待并渲染。版本比较基于精确的脱敏源内容，不能为取得长度或确认稳定版本而先同步编码完整正文；缓存只接纳源内容仍有效的结果。普通业务更新可以使当前缓存失效，但不会把已冻结读取拼接成多个提交；安全失效、读取替换和关闭则直接撤销计划。

安全代次归 Product Control。安装、替换或释放 credential 仍须遵守原地清洗与 durable commit 协议；清洗没有改写展示内容时不推进代次。已知凭据按精确字节值及现有 Host owner 判定，包含与对话来源独立的 Account access token，以及 Models 从保存起常驻的已配置 Custom Provider Key（Models 与历史库各留一份）；Account 仅通过主线程调用期 visitor 提供脱敏检查或有界冻结读取副本，Product 不长期保留其 token。Account 签发给自己的 access token 在装入之前没有出口，任何展示都不可能带着它，被换下或结束的那一份继续检查到最迟失效之后；因此装入、续期、登录、退出和会话结束都不推进代次，只在 token 变化时按全部正在检查的 token 清洗一遍，到期离开之前再清洗一遍，清洗改写或丢弃了展示内容才推进。取得一个此前不是已知凭据的值时推进，因为它在此之前可能已被明文展示；再次取得已知值不推进，Task 也不为它额外建立长期凭据副本。Models 载入或保存一个 Key 就是取得（含 Schedule 持久清洗），同一次加入的多个 Key 只推进一次，之后 Task 第一次使用它不再推进；凭据库读不到的 Key 退回到 Task 首次使用时取得，同一 provider revision 不再重读；Schedule 一时写不进去、没能取得或放下的 Key 也不重读，等 revision 变化或 Schedule 恢复后再试。Custom Provider 短于 16 个 Unicode 字符的 Key 不算秘密，不进已知集合，既不遮也不拦，请求照常发送：已知集合还用来拒绝路径、MCP 配置、模型 id 和预览字节，本地服务常拿 `ollama`、`EMPTY` 这类占位值当 Key，当作秘密会让带这个词的文件都打不开。Metask credential 远长于此；MCP 的秘密不在已知集合内。释放只使已知集合变小，已展示的内容只会遮得更多，因此只在清洗改写或丢弃了展示内容时推进。执行安全 authority 变化同样推进。推进使旧代次缓存和在途展示结果失效；即使外围 command 随后失败，也必须主动发布安全失效。缓存命中只在内容版本和安全代次均匹配时成立，新构建内容继续执行交付前的完整检查。Renderer 接收安全代次并清除过期缓存；它不持有 credential，也不执行脱敏。

主线程上的展示构建、编码、复制和分块处理必须满足[验证规范](validation.md#产品视图与执行隔离验收)的连续时间预算。首先使用有界范围与稳定块复用；只有测量表明仍超预算时，才引入有界分片或独立执行容量。异步投影不能持有 credential、Product Runtime 或可变 aggregate 指针，只接受 owned 数据或不可变输入；接纳结果前重新校验对象、连接、内容版本和安全代次。不能以编码已经移出主线程为由接受仍然超预算的脱敏操作。

持久化和 credential 事务仍由原 owner 决定，展示缓存不改变持久化格式或 commit 语义。两类操作的主线程成本必须与投影成本分开测量；若任一同步路径在展示压力下使 event pump 超时或改变 Run 终态，仍属于执行隔离验收的阻塞项，不得通过放宽队列、超时或跳过安全检查掩盖。

## 4. 产品历史、持久化与恢复

### 4.1 持久化权威、状态与恢复通则

本节只统一 Product Control store 的状态语义；Account persistence 由[高层架构](architecture.md#37-持久化权威与故障语义)和 [Account 架构](account-architecture.md)定义。

每个 Product Control store 必须分别建模三条轴，禁止再用单一 `corrupt` 或 `fail closed` 推导全部行为：

| 轴          | 稳定语义                                                                                                                                                                                        |
| ----------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| 数据观察    | `absent` 表示 owner 能证明没有当前 store；`ready` 表示完整当前格式；`degraded` 表示当前格式中可隔离的局部记录失效；无法识别的格式、当前格式损坏和物理读取失败是不同事实                         |
| commit 结果 | `committed` 表示 durable candidate 已成为 canonical；`failed` 表示能够证明没有提交；`outcome_unknown` 表示无法证明新旧哪一方 canonical，必须重观察，不能自动重放可能产生外部 effect 的原 intent |
| 产品可用性  | interactive mutation、durable save、自动执行、权限/approval admission、cleanup 与显式 recovery 分别由 owner 决定；其中一个不可用不能伪造其他能力不可用，也不能冻结无关 aggregate                |

对外 wire 可以在不需要不同用户动作时合并内部诊断，但不得用更强的词误导用户；一旦不同事实需要不同迁移、文案或恢复动作，Bridge 必须先增加相应 typed contract，Renderer 不从诊断文本或文件名猜测。`unavailable` 表示能力或物理 store 没有建立，不等于空数据、损坏或首次启动。

待处理的审批意图只约束对应 Task。普通历史投影可合并到后台 writer；需要确认的提交按实际 writer 和未决结果准入。writer 释放后先推进已就绪的确认型事务，再补写未被已确认快照覆盖的普通投影。Task 删除遇到尚未尝试写入的暂忙时保留删除状态和资源，在 writer 恢复后继续；暂忙不发布持久化失败，也不登记投影变化。

**历史写入器。** 历史库同时存 Workspace 与 Task，schema、提交、跨记录校验与健康归 Product Control 的历史写入器（`src/product/control/history_writer.zig`）。它拥有健康、脏标记（含「本轮事件排空已跨过 durable 边界」，一轮只提交一次）、主线程写入的未知 token、审批 lane 上写入的未知 token、消息交接事务、慢提交日志、回读计时器与退避（1 s 起倍增，封顶 60 s）和审批 lane 上的单个回读。某种写入现在能否开始只由 `Writer.gate` 回答（`open`、`not_configured`、`busy`、`outcome_unknown`、`unavailable`），调用方只把回答映射成自己的错误。owner 决定写什么、多严格（Task：模型意图、审批切换与恢复绑定要确认提交；Schedule occurrence 与删除收尾是 required；交互 mutation 是普通投影）；写入器决定何时写、怎样合并、顺序（确认先于投影）与回读。普通投影不是需求：aggregate 在返回值里报告 durable 变化，写入器合并后择时写。

| 写入类别                                   | 未知结果的处置                                                         | 谁发起回读                                           | 回读之前冻结什么                                                        |
| ------------------------------------------ | ---------------------------------------------------------------------- | ---------------------------------------------------- | ----------------------------------------------------------------------- |
| 普通投影                                   | 内存不回滚，健康 `outcome_unknown`                                     | 写入器自动（后台单飞、退避）；显式恢复动作也可以     | 确认型提交；普通投影只记脏                                              |
| required（occurrence、删除收尾、评审决定） | 发起方当场按自己的合同处置，候选不保留                                 | 写入器自动                                           | 同上                                                                    |
| 消息交接（确认提交）                       | 回读后完成或放弃交接                                                   | 写入器自动                                           | 同上，另加新的交接                                                      |
| 模型意图、审批切换、恢复绑定（采纳事务）   | 保留精确候选与原状态，不重试写入、不丢候选、不推测；回读仍未知保持冻结 | 写入器自动（单飞、退避）；显式「恢复历史」可立即再试 | 该 Task 的新 Run 与再次选择、审批与恢复；恢复绑定冻结其他历史写入与恢复 |

Run 与 compact 的 checkpoint 在主线程提交，只等正在进行的历史写入：审批 lane 上的写入，或已经写入、尚未采纳的恢复绑定，不论属于哪个 Task。待处理的审批切换不让它等，因为切换可能正在等这个 checkpoint 持有的 lease；未知结果冻结历史期间也不等，按提交失败处置。写入器对它的回答分 `committed`、`busy`、`failed`、`outcome_unknown`，Task 不从错误名推断。

主线程不做回读（Store 的回读要关库重开）；只有关闭时，主线程写入的未知结果在 lane 已停止后回读一次，Task 自己的采纳事务留到下次启动。Store 的凭据集合用独立的小锁，主线程取凭据不等后台落盘。

增量提交是契约、按条件实现：改变 durable 事实的 aggregate 在返回值里报出改了哪些记录（`DurableChanges`，今天只报「有没有变化」）；任何报不出精确集合的变化都让本次提交按全量处理，测试构建中每次提交另做一次全量比较，实际变了却未报出即失败。启用条件是 #530 给出的重新评估条件之一成立：真实用户的提交中位数到约 25 ms、Windows 上历史到约 10 MiB，或审批闭环的等待在 Run 时长里可见；条件不成立就不做。增量之后仍是 O(全部历史) 的（历史投影、整份校验、凭据集合变化时的整库扫描）要一并改成按集合处理或如实写明，一次改多个 Task 的路径（顺序重排、全部投影清洗）必须报全或按全量。

格式演进、迁移、恢复和清理以[数据存储规范](data-storage.md)为准；恢复单位和 replace transaction 由各 aggregate 的章节定义。不得从本节推导新的 wire、磁盘布局或用户操作。

### 4.2 Durable history 与 runtime attachment

#### 展示位置事实

Task 主线程独占用户消息接收与可信生成图片引用接纳的单调展示序号。消息 submission 保存原 Run/输出槽位锚点及可空展示序号；生成图片引用保存可空 `{ after_output_count, presentation_order }`。消息在接收时、图片在首次安全投影接纳时取号，提交前验证完整候选并一起安装引用与位置；排队的消息在离开队列时重新取号与锚点（见 §2.2）。采纳、转入、重复投影、预览重试及相同引用刷新保留位置，新结果使用独立 identity。展示序号不复用工具活动 order，不证明执行或回复因果。

高水位随 Task 保存，裁剪不降低；序号允许空洞，已提交记录的序号不回用，溢出或非法关系明确失败。图片引用、锚点和高水位进入同一历史快照；保存失败沿用既有健康及 outcome_unknown，不扩展执行幂等保证。锚点按容量校验，允许撤回后超过现存输出数。

canonical Task record 的 `presentation_format=1` 明确启用位置编码：`next_presentation_order` 必填；submission 及生成图片引用的 `presentation_state` 必须为 `anchored | legacy`。anchored 必须含合法位置，legacy 必须显式为空且仅表示受控读取的旧事实；新接收/生成记录只能写 anchored。旧 Task 无 format 时只按既有 canonical 旧字段受控读取为位置未知，下一次写回显式保留 legacy；新版缺字段或非法状态不得退作旧历史。保持原 framed store、损坏隔离、原 payload 保护与恢复机制，不伪造旧数据顺序；旧记录的读取登记为[长期过渡兼容](transition-compatibility.md#历史中位置未知的旧记录)。Renderer 展示规则由 [UI 设计规范](ui-design.md#72-agent-对话渲染机制) 唯一拥有。

插话 `transferred` 只表示输入已交给同一 Task 内真实存在且顺序更后的目标 Run，不表示原轮采纳或目标执行成功；必须保留 receipt，且不能携带原轮采纳活动锚点。其他状态不得关联转入目标。旧记录缺少可空转入关联时仅解释为没有转入事实，不推测目标；等待接续、失败原因和原文均为运行时事实，不由恢复重新激活。

用量 delta 只由 Product 累计；四个 checked-add 全部成功后一次更新，任一字段溢出保持四字段原值，属于 Host 统计/事件处理失败。Agent 负责追加输入登记、receipt、采纳协议及终态计数；Product 保留本地记录关联检查，其记录缺失或内部矛盾属于本地错误，不冒充 Core 协议违约。工具关联与两种 receipt 的授权、匹配和释放职责保持各自已有合同，不增加平行 ledger。

段外过程内容在下一次 frame begin 前或 terminal drain 时完成脱敏并原子提交 commentary；closed continued 尾部作为 partial 回复保留，不改变真实 Run outcome。输出协议由 Agent 校验，Product 的保留不足、记录关联和统计表示失败属于本地处理，不能据此宣称 Core 违约。段外提交容量不足时只记录保留缺口并清空 pending 内容及其 incomplete 标记，后续 frame 仍正常接纳；本地缺失 open 的 end 也只收口保留缺口。当前产品历史只保留一个已分类回答：final/partial 之后的合法输出不再追加正文或 commentary 边界，记录保留缺口并保持已保存回答与历史记录可恢复，不将此产品表示限制升级为 Core 违约或执行失败。

追加消息的安全文本、identity、receipt sequence、采纳状态、真实采纳活动锚点及提交时的输出槽位锚点随所属 Run 持久化；不持久化可执行 payload。输出槽位锚点计入已闭合 commentary、已分类回答及临时尾部（含脱敏占位）；合法段外过程内容从首个 chunk 起占用一个槽位，即使敏感后缀尚不能公开也保留位置，不暴露其原文；它在同步提交前预留，接受或未知时保留，拒绝时释放，不随采纳状态变化。临时尾部可能被丢弃，因此锚点允许超过剩余输出段数，不能按当前正文长度拒绝。旧历史缺少消息数组解释为空；有追加消息的记录必须包含合法锚点，不兼容未部署的缺锚点记录，不引入迁移或位置推测。恢复将仍为 pending 的消息降为 unknown，仅供阅读，不提交给新 Session。Task 安全接收记录及 Run 输入保留逐条 operation 关联，用于响应丢失对账；不发布单槽结果，也不建立持久 ACK 或跨重启 exactly-once 承诺。重载、断连和导航不撤销 Core 已接受的输入，也不触发重发。

Product history 保存用户可观察且跨重启仍有意义的 Workspace、Task、用户消息、已提交 assistant 输出、Tool 结果、File Changes metadata/artifact reference、UI 决策、Run/compact terminal fact、execution provenance 与 checkpoint reference。完整产品范围以[产品需求](requirements.md)为准。

Durable Task record 与 runtime attachment 必须分离。durable record 不保存 live Agent Session、catalog lease、pointer、atomic、worker/control payload、credential 或 `closed` 产品终态；runtime attachment 线性拥有 Agent Binding、ExecutionConfig 与必要 lease 的唯一使用和归还责任。Task detach 或 replacement 必须先关闭并归还 live Binding，不能丢弃或复制所有权。

Task 的下一轮模型意图是可空的 `ModelRef` 与非零 selection revision，独立于已安装 binding 以及历史 Run 的 execution 事实。它只保存有界、有效 UTF-8、无控制字符的来源和模型 identity，不含 credential 或连接 authority。旧 Task frame 缺少该可选字段时保持未知意图，不能从当前全局默认选择推断来源；读写继续保留原 binding、Run 历史与 checkpoint。该附属记录在既有 framed history 内编码，不改变 frame identity 或替换历史存储。

Task 当前模型的推理强度和模型意图存在同一条记录里（`tasks.reasoning_effort`）：六档之一是用户选的，`unset` 是没选过，空是 0.3.11 及之前写的、还没[补上](transition-compatibility.md#旧任务和旧计划的推理强度)，按没选过处理。它没有自己的 revision，也不推进意图的 revision。选档位（`selectTaskReasoningEffort`）沿用选模型的事务：同一个 history overlay、confirmed commit、回滚与读回，一次只有一个；命令带着所选的模型，它已经不是 Task 下一轮的模型时拒绝（`TaskModelMismatch`），什么都不改。换模型时，意图和档位在同一次提交里一起换。提交确认后才更新 Models 的“上次选的”；那一步写不成只记日志，不影响 Task。

用户选模型或档位时，审批 lane 可能正在写历史，不论为哪个 Task。这时 Product Control 留下这次选择（`model_choices.zig`），写完后先于历史的下一次写入提交，不要用户再选一次；从收下起最多等 10 秒。只等会自己结束的写入：较早一次写入结果未知，或这个 Task 正在切换审批模式，立即拒绝并说明。读共享会话最后一条消息不占历史，不用等它，只有随后的写入算。没有确认之前 Task 仍是原来的模型。这个 Task 的消息等选择有了结果再开始。没换成时，等着的消息全部退回（`model_not_changed`，编辑为 `edit_model_not_changed`），包括已请求插入、当前那一轮还没收下的，次序不变，不自动用原来的模型发出：用户在意花费。写入明确失败、或读回后确定没写进去时同样；结果还没查清时继续等。当场就被拒绝的选择没有让消息等，不退；应用退出时按退出处理。同一 Task 后一次选择取代前一次；等待中 Task 归档或删除、来源或目录变了、应用退出，选择都以相应原因结束，什么都不改。

两个运行入口（交互准入与 Scheduled occurrence）用 Task 记着的档位，按这一轮所用模型（有意图时取意图目标，否则取已安装的模型）向 Models 取值，`prepareRun` 在应用模型意图之后、安装用户指令之前，每一轮都调用 Session 的 idle-only `setReasoningEffort`，不指定时也调用：检查点不带推理强度，新建与恢复的 Session 都从模型默认开始，跟踪“Session 当前是哪一档”的状态省掉，代价是每轮一次跨进程调用。Session 忙时按 `TaskBusy` 让排队稍后再来；Session 在调用中失效按用户指令同样的 poisoned 流程处理；其他拒绝（包括 provider 不接受推理强度的 `effort_unsupported`）记一条 warn 日志 `task.reasoning_effort_update_failed`，这一轮照常以 Session 已有的设置运行。推理强度不阻止用户的消息。

Run 的 execution generation 与 protocol 是接纳时冻结的历史事实，同一 generation 必须使用同一 protocol。非终态 Run 及属于当前 Task generation 的 Run 必须与当前 binding protocol 一致；旧 generation 的终态 Run 可以使用不同 protocol，连接切换不得重写或隔离这些合法历史。

审批模式由 Task 当前 profile 与自动评审事实派生，连同非零 approval revision 随 Task 恢复；合法旧 metadata 缺少 revision 时从初始 revision 恢复，不重写历史 Run 的 profile。全局 default mode 独立持久化，缺少新字段的合法旧 metadata 从原 default profile 派生，缺少 Task 自动评审事实时保持人工。新数据目录第一次发布的历史明确写入首次安装的默认模式（自动审批），不留空，否则读回时会按旧 metadata 派生成人工；此前已错存的默认值由迁移 0029 一次性重置。历史 Run 的 profile 可以不同于 Task 当前 profile，UI 审计按所属 Run 的 profile 与 interaction 校验，不能因当前模式变化丢弃合法旧决定。运行期 generation、当前评审 identity 和 in-flight job 不进入 durable history，恢复不得重放待决评审或审批。UI 历史只保存来源、typed permission 摘要和审核 outcome/cause/脱敏有界 reason，不保存原始输入或模型输出；旧非取消 UI 决定缺少来源时按用户恢复，取消保持无来源。历史决定、理由和摘要本身不具有当前授权效力。

Run/compact 的 terminal result 由 Agent 以自包含事实返回，Product 在预留 record 中 no-fail、write-once 提交后才能通知、释放 worker reference 或推进后续事务。queued-before-execute 由 Product 生成独立的 pre-execution terminal fact；Agent Session snapshot 只描述 live lifecycle，不承担历史 terminal truth。

Run durable record 在 Product 接纳输入时至多一次记录 nullable wall-clock 提交时间。时钟不可用或旧 canonical record 缺少该字段时保持 null；恢复不得迁移、推断或用完成时间与加载时间补写。该事实只描述输入接纳，不承担 Agent 开始执行、排队耗时或事件时间线语义。

Run 接纳执行时可以保留 runtime-only 单调起点；Product 在完整 terminal event-drain barrier 首次形成正式终态时用同一单调时钟冻结 nullable 最终耗时，并随 Run durable history 持久化。该值包含排队、批准等待和重试，写入后不可修改；时钟不可用、回拨或旧 canonical record 缺少该字段时保持 null，恢复不得用提交/完成 wall-clock、Tool elapsed、加载时间或 Run 顺序推断补写。active Run 的当前耗时只从 runtime-only 起点采样，不进入 durable record。

Task 删除是跨持久化、checkpoint、event、Session 和 worker reference 的独立 Product 生命周期用例，不占用 active-operation 槽；其 `idle | deleting | failed` 状态只存在于当前 Runtime，不进入 durable Task record。删除无需归档，受理不改变原 archived；受理时取消等待输入与接续并失效待决审批，Product Control 通过既有 operation owner 请求停止，禁止新 admission。删除意图可以先进入 `deleting`，但只有相关 active operation、checkpoint、terminal event、Session access 和 worker reference 全部收口且 durable history commit 成功后才能物理移除 record。明确失败或结果不确定只使本次删除进入可诊断失败；用户可以重试删除。Task 已回到 open 且安全时，恢复归档或未归档 Task 的显式新消息、归档在接纳同一 mutation 中清除 failed，拒绝不清除；仍 closing 或结果未知不得借此绕过原事务 gate。删除意图不持久化，重启不自动继续；Task 的其他可用操作与整个应用 不得因此冻结。

### 4.3 Workbench 历史存储

可信成果元数据和可省略的展示详情分开保留。交付回执与 Host 生图引用受既有每 Run 数量、路径及字段长度、历史存储和 Bridge 块边界约束，复制仍经过同一 Host 全量凭据清洗；它们不消耗可淘汰的普通文本详情额度，也不建立新的全局预留或准入机制。生图引用归属于不可淘汰的最小 Tool 记录，占用自己的记录位置，不省略或挤占普通 Tool 记录；一轮的 Tool 记录没有条数上限，只受单字段上限与全局历史额度约束；Tool 名称和产品身份的运行时计费标记不进入持久化格式，冷恢复由可信生图引用重建同一所有权。allocator failure 仍是 Host 失败，不伪装成普通容量缺口。

Agent worker 只在预留的 Run execution owner 中写入有界回执尾部，并随 terminal release publication 交给主线程。主线程在该 Session 队列消费完后，按稳定身份去重并接纳回执，再发布 Product 终态；worker 不直接修改 durable Task。其槽位、路径及原 Tool 关联不依赖展示事件队列，Task 删除与 Run retirement 遵循同一静止和释放屏障。

`<MetaWork data dir>/workbench/workbench-history.sqlite` 是 Workspace 与 Task 产品历史的唯一 canonical store。Application 在 restore 前取得进程级 OS writer lock，拥有具体 Storage Database 和文件生命周期；Product Control 拥有 schema、逐行增量提交、跨记录校验与健康状态。普通业务提交不得写回旧 framed store，不双写。所有借用和历史 worker 收口后才关闭 Database。

Run 模型错误作为可空 typed 附属值与该 Run 的终态在同一历史事务保存；保留安全文本、执行来源、typed 分类、请求重试事实及上游/Host 清洗截断事实。旧 SQL 和首次导入的旧 Run 缺少该值时恢复为 null，不从诊断文本重建。恢复只重建观察，不执行登录、支付、请求或工具；当前操作资格不得从历史错误继承。字段继续参与 SQL、只读/保留 payload 和候选的统一 credential 检查与再清洗，实际清洗须保留 Host redacted 事实。持久化通过追加迁移扩展已发布身份，不改写既有迁移。

成果归属 Task，只有一种记录。模型呈现（`PresentFiles`）、Host 生成（`GenerateImage`、`GenerateVideo`、`GenerateAudio` 保存成功）和用户加入三个触发，都经 Product Task 的同一个接纳函数写成同一种记录，记录不保存来路。Agent 对每个文件做一次 no-follow、根内、普通文件的 Workspace 读取，产出回执 `{id, path, size, sha256, kind}`；类型按内容头判断（静态 PNG、JPEG、WebP 为 `image`，主品牌在名单里的 MP4 为 `video`，64 MiB 以内的 MP3、WAV、M4A、FLAC 为 `audio`，其余为 `file`），规则只在 Product Control 一处。回执与 Core 的 `tool_result` 精确匹配后随该事件交给 Product；结果已被 Core 记录、事件却没进入队列的回执作为终态尾部，在终态接纳时放到回复末尾。每条记录有非零身份、Workspace 相对 locator、类型、在回复中的位置 `{after_output_count, presentation_order}`（与插话和 Run 过程分段共用 Task 的呈现顺序）、最后一次读到的大小和 SHA-256，以及脱敏标记。同一 Run 里同一路径只有一条记录：再次出现时保留身份，类型、大小、摘要和位置以最后一次为准；相同回执重复到达不增加记录，一个身份对应两组事实必须拒绝。同一 Task 中相同 locator 的首个可见记录提供会话中的成果身份，以后各 Run 的记录以该身份出现，会话成果列表的类型取最后一条可见记录，大小和内容版本（摘要的前 8 字节）取最后一个可见 Run 留下的内容，包括下文只被改动、没有再次出现的更新；编辑重跑沿正常 Run 可见性移除被取代的记录。回执只说明文件当时的身份，不表示内容经过检查；普通工具文字、普通文件引用和 File Changes 本身不构成成果。一个 Run 至多有 64 个模型呈现或用户加入的不同文件，另加生成工具保存的媒体：图片、视频和音频合计至多 64 个，共 128 条：每个 Run 的成果都在 Product 快照里，快照预算按每条记录计结构开销，路径作为投影文本计入全局投影额度，由此定下这个数。生成部分是快照与历史的边界，不是面向用户的数量限制；它只能调大，按更小上限写下的历史照常读取。locator 经过现有 credential sanitizer；被脱敏或截断的 locator 丧失文件操作 authority，写入历史时必须为空。恢复仍须重新检查 Workspace authority 与当前文件内容，历史元数据本身不授予读取权限。该集合随所属 Run 的 SQL 记录（`runs.outputs_json`）保存，旧记录缺少 `outputs` 时恢复为空；不得重放呈现动作。回执随既有 Tool result durable boundary 提交，保存失败继续遵守本节的 best-effort health 语义。

用户加入命中可见 Run 的 applied created 或 modified 记录。只有 Product 终态已发布且事件与回执收口后才开放。Product Control 使用 Application 同一路径规则及 Workspace 文件检查验证当前文件，得到同一种回执，并在提交前复核会话、记录、权限和安全代次；回执经同一个接纳函数记在该 Run，位置在回复末尾。相同 locator 已是会话成果时复用，该 Run 已有 64 条记录时拒绝并返回 `outputs_full`。新记录使用已有 Run history 事务，结果仅在确认成功时返回 registered。审批 lane 正在写历史时，检查过的文件最多等 10 秒，那次写入结束后先于历史的下一次写入提交；每次重新看时都复核会话、权限和请求，取消、断开连接、删除 Task 或退出就不再登记；较早一次写入结果未知时不等。文件仍留在原 Workspace 路径。

生成工具的 Tool 记录以普通文件引用（kind `created`）指向它保存的文件，引用不带任何来源标记，成果由回执记下；引用的 id 就是回执的身份（十六进制小写），文件改名后仍能对上是哪次调用保存的，之前的历史仍是旧 id，只能按路径对应。更早的历史按旧形状严格读取，不做数据迁移、读出时不写回：只有 `id`、`locator`、`size_bytes`、`sha256`、`redacted` 五个键的交付或加入记录读成类型和位置为空的记录，类型由描述当前内容决定，显示在回复末尾；工具文件引用上带 Host 生成标记的生图、生视频读成该 Run 的一条记录，身份取（Task、Run、Tool id、引用序号）的 SHA-256 前 16 字节，类型取标记，位置取引用上的锚点，没有大小和摘要，所以不提供“检查文件”，也不参与成果更新观测；所属 Tool 记录被凭据清洗过时只以脱敏形态出现；同一 Run 已有同一路径的记录时不转。引用本身读成普通引用。两种转换集中在 Product Task persistence 的一个读取函数里，保留帧和只读 Task 的载荷走同一个解码；该 Run 以后被正常写回时按新形状保存。没有来源标记的更老记录不补猜。

Run 结束时，Run worker 把本轮出现过的每个路径（Agent 终态尾部给出各路径最近一张回执）再检查一次：大小和修改时间与出现时相同就不重读；否则复用冻结的 Workspace 文件检查重读，读到就把该路径记录的类型、大小和摘要换成本轮结束时的值，位置不变；读不到（被占用、正在变）保留出现时的值，文件已不在的按下文处理。结果随终态尾部由主线程接纳，随 Run 历史提交；修改时间只用于这次比较，不进历史。所以模型先呈现、后修改文件，不必再次呈现，“检查文件”也不会误报。“检查文件”比对的是该路径最近一次出现，即可见 Run 中最后一条同路径记录记下的大小和摘要。

Run worker 还对开始前已登记的可见成果复用冻结的 Workspace 文件检查，执行前读取稳定内容身份，执行后只重读大小或修改时间变了的文件。两次都可验证且摘要不同，才记录该 Run 期间的成果更新；本轮再次出现的路径是本轮自己的成果，记的就是本轮结束时的内容，不记为更新。观察不区分 Agent 工具、脚本和用户保存。运行期只持有观察所需的路径和临时摘要，发布终态时保留相应成果身份和改动后的大小、SHA-256，随 Run 历史提交。观察只引用已登记成果，允许原登记被编辑替换后随正常会话可见性消失。

在这两项检查之前，Run worker 先找出已不在原路径的成果，本轮的和以前可见 Run 的都找。只有 Workspace 根能打开而文件或它的上级目录不存在才算不在，其他打不开的情形一律不动记录。文件系统给的编号、大小和 SHA-256 都相同才是同一个文件：副本内容相同而编号不同，有的文件系统又会把删掉的文件的编号给新文件。Host 每次成功检查一个文件，就在该 Run 的文件能力里记下路径、读到的事实和编号；只在内存里，随该能力释放（如有未返回扫描线程持有该能力，由最后放手的一方释放），不进历史，也不过执行链路。编号按路径加读到的事实取，没有记录、文件系统不给编号、或同样的事实对应两个编号，都算没有编号。本轮的成果取回执里的事实；以前的取该 Run 开始时读到的，那时已读不到或没有编号的不查。先在本轮出现过的文件里找，再在原来那一层目录里找，目录按大小筛出候选再读摘要，至多看 4096 项。仍在原处的另一项成果的路径不作候选（路径比较不分大小写）；同一个文件的几个旧路径可以都找到同一个新路径。目录没能看完，有候选读不了，或有内容相同而认不出是不是它的文件，视为没有结论。整轮所有成果只共用 2 秒查找时限；停止、退出或到时的结果全部弃置，下轮从头查，避免跨轮保存目录游标及其失效状态。Run 执行线程最多等待这 2 秒，扫描在独立线程；查找完成用事件唤醒 Run 线程，等待期间每 10 毫秒检查停止与退出，没有查找时没有扫描线程或定时器。单次系统读取不能唤醒时 Run 放弃等待，线程返回后释放其自有文件源与缓冲区。全程序同时最多四个在途改名扫描；满额的 Run 在同一 2 秒内等待空位，由扫描结束事件唤醒，到时仍无空位才按没有结论处理。同一工作区已有放手但仍未返回的扫描时，新的查找立即按没有结论处理；其他工作区仍可使用空位。隔离键使用准入时已有的 Workspace id，不需为取得键再读盘。完整查找且确定不存在、也没有编号说不清的候选的旧成果 id 只在当前进程缓存，后续 Run 仍观察其原路径，但不再为它翻目录；原文件重新出现时撤销缓存，之后再消失可以重新查找；不完整、编号说不清或被中断的下轮仍可查。结果随其他终态事实交给主线程：找到的，把任务内每个 Run 中该路径的记录都改为新 locator，本轮同时有新旧两条时合成一条，保留先登记那条的身份和位置，取新路径的内容事实；有结论而找不到的，只去掉本轮的记录，以前 Run 的不动。新 locator 命中已知凭据时不改。历史形状不变。轮末重新读取本轮成果及已登记成果的单文件调用仍可能单独卡住，不属本次改名查找边界。

被停止的 Run 不再继续改名查找，已经找到但整轮尚未完成的结果也不采用；其余两项文件检查照常做，仍可记录停在一半时留下的内容。应用退出时三项检查均中断。

工作区文件打开由 Application 文件 owner 的一张名单判定，只看最后一个扩展名：名单只收打开即阅读、播放或编辑的类型，两个平台一份，平台差异只在有没有浏览器或默认应用的交接能力。系统按扩展名选择应用，会运行什么取决于机器上装了什么，黑名单写不全，所以只用名单；macOS 还可能按 `com.apple.LaunchServices.OpenWith` 扩展属性或访达替身选择应用，名单在那里不成立，默认应用的交接能力为无，HTML 指定了浏览器不受影响；名单与取舍由 `src/app/output_file.zig` 唯一定义。成果投影的 `open`、`open` 操作的接纳和实际交接都用同一处结果。对于 DOCX、XLSX、PPTX，从 OOXML 包级关系和内容类型清单核对内部主部件与扩展名，文档内容由默认 Office 应用处理；其余类型不核对内容，与扩展名不符的文件由打开它的应用自己拒绝。HTML 用系统默认浏览器打开时：直接在用户自选工作目录根目录的交出原文件，其余的（在子文件夹里，或在 MetaWork 自动建的工作目录根目录）从本机网页服务打开（见下段）。在右侧栏里显示的 HTML 都从本机网页服务打开；两处都从本机网页服务打开时，是同一个站点、同一个来源。Product 在主线程交接前以同一身份再解析请求，Application 复核原路径仍指向已校验的文件。交接原文件时使用工作区原路径，读写生命周期归外部应用。

右侧栏显示的 PDF 也从本机网页服务打开，见下面的「临时站点」；它不交给浏览器。

从本机网页服务打开的 HTML 由 Application 提供，`fetch`、ES 模块和 Service Worker 因此能用。

- **发布多少**由 HTML 在哪、Workspace 是哪一种决定，Product Control 按 Workspace 的种类告诉 Application，Renderer 不能指定：
  - 在子文件夹里：发布这个文件夹。
  - 在 MetaWork 为一个任务自动建的工作目录的根目录：发布整个根目录，它就是这个任务自己的文件夹。
  - 在用户自选工作目录的根目录：只发布这一个 HTML 文件。请求解码后的路径必须和文件名逐字节相同，旁边的样式、脚本、图片和数据一律 404，页面引用了它们就显示不全，这时用系统浏览器打开，界面会提示。Host 不查旁边有没有那个文件，在与不在的回答和提示都一样，网页试不出来。浏览器自己要的 `favicon.ico` 和不提供的类型不算；网页重新加载后重新算；不进日志。这种站点只供右侧栏使用，系统浏览器拿到的是原文件。
- **发布文件夹时**，它就是网站根目录，`/sw.js`、`"scope": "/"` 这类以 `/` 开头的写法也能用；文件夹里白名单类型的文件（包括 `json`、`csv` 这类数据文件），这个网页和它引入的脚本都读得到。白名单、MIME、路径规则和响应头由 `src/app/web_site_request.zig` 唯一定义：只提供 GET 和 HEAD，名字按 Foundation 的 `validateName` 检查，另外拒绝以 `.` 开头的名字，打开文件时逐级不跟随链接、最终必须是普通文件。
- **站点与来源**：站点用它发布的文件夹或单个文件的规范路径认，同一路径先是文件夹、后来是文件，算两个站点。每个站点一个端口、一个来源，同一站点的页面共用浏览器存储，不同站点之间互相读不到文件和存储；Cookie 除外，浏览器不按端口区分 Cookie，本机所有端口上的网页共用。端口按应用身份分段，都在系统动态端口之下（`src/app/web_site.zig`）；分出去的端口记在 `<data>/settings/web-sites.json`（schema 1，严格解码）的位图里，永不分给别的站点，所以重启后来源不变，网页自己存的数据还在；端口不能重复用，是因为旧数据留在浏览器里，分给别人就会被读到。每个身份约有一万个端口，一个站点用掉一个，同一个文件再打开不多占；用完以后新的站点打不开，已登记的不受影响。网页自己的缓存怎么更新、浏览器会不会清掉这些数据，MetaWork 不作保证。站点的端口是独占的：别人占着的端口记为已用、换下一个，站点在监听时别的程序也绑不上它。系统拒绝的端口（Windows 把 Hyper-V、WSL、Docker 保留的端口段拒绝绑定，这些段每次开机都可能变）不记为已用，从另一个随机位置重试，一次打开最多跳过 64 个，仍找不到就这次打开失败；其他绑定失败（资源不足、网络不可用等）这次打开失败，什么都不记。原来的端口被占或被系统保留时直接换新端口，原端口仍记为已用，只记日志 `web_site.address_changed`，原来源的数据留在浏览器里，MetaWork 不再能打开它。登记最多记 4096 个站点，超出时去掉最久没打开、当前没在服务的那条，它的端口仍记为已用，再打开时换新端口。登记存储读不了时这次打开失败，不覆盖原文件；坏了时按[数据存储规范](data-storage.md#5-读不了怎么办)另存，从空记录开始，这时旧端口可能被重新分给别的站点，这是剩余风险。启动时不逐个访问历史目录。
- **临时站点**：右侧栏的 PDF 不论在哪都只发布这一个文件，判断和响应规则与单个 HTML 文件的站点相同。PDF 不在浏览器里存东西，来源不必保留，所以端口临时从系统动态端口（49152 起）里随机取，不登记，也不占上面那一万个；动态端口从不分给要保留来源的站点，两边不会撞上。被占或被系统拒绝就换一个，最多 64 次。响应带 `Cache-Control: no-store`，免得内容留在一个不会再用的地址下。同一个文件还开着时再打开，用的是同一个站点；最后一个显示它的网页关闭、换了别的内容或被释放时，站点停止。端口登记读不了不影响 PDF。
- **威胁模型**：要防的是外部网页。站点只监听 `127.0.0.1`；`Host` 必须恰好一个且精确等于 `127.0.0.1:<本端口>`，挡住 DNS rebinding；按 Fetch Metadata 拒绝其他站点（同一台机器上的其他端口都算 same-site）发起的请求，只放行顶层导航，因为导航不把内容交给发起方；所有响应带 `X-Content-Type-Options: nosniff` 与 `Cross-Origin-Resource-Policy: same-origin`，HTML 只允许同源框住；不发 CORS 头。不设访问凭据，参照 VS Code Live Preview 的做法。不防的：MetaWork 运行期间，本机其他程序（包括其他系统用户的程序）能读到已发布文件夹里白名单类型的文件，多出来的暴露只在多人共用一台电脑时存在；有相应权限的浏览器扩展；MetaWork 退出期间，其他程序占用某个旧端口，用户这时访问旧地址，那个程序能读到这个来源在浏览器里存的数据。
- **撤权**：Product Control 在 `removeWorkspaceAtEpoch` 提交撤权后，以及删除任务并提交、它的自动工作目录随之移除时，调用 Application 注入的叶子 effect `WorkspaceRevocation`。Application 停掉这个 Workspace 的所有站点，包括发布根目录自身的，再关掉右侧栏里从这些站点打开的网页，返回时都已完成，系统浏览器里打开着的同一地址也随之失效；它不回答也不回调 Product。移除项目入口不算撤权。站点停掉后端口仍是它的，再打开时回到原端口。

工作区文件操作由 Product Control 按文件身份在同一处解析：三种身份（引用、成果、工作区路径）共用一套规则，拒绝尚未退出删除事务的 Task、不可见的 Run、失效 Workspace 以及脱敏或含已知 credential 的路径。进入异步文件工作前须复制文件身份、根路径、相对路径、Workspace 身份、安全代次以及成果的交付摘要和大小；不得借用 Task 内部指针。该 owned 输入只是一次操作的冻结事实，不是持续授权：在 worker 返回后、发布内容或执行系统动作前，必须以同一身份再解析一次，结果与接纳时不同即不再继续。文件校验还须独立证明实际的文件；两项检查不能互相代替，也不替代 Bridge connection/window 的有效性检查。定位、打开、复制路径和引用前的检查只核对路径指向哪个普通文件，不读内容；“检查文件”与登记读取整个文件算摘要；另存复制文件的当前内容。文件校验消费 Application 冻结的能力，使用独立、懒启动且有界的 worker，不占 File Preview lane；结果只包含状态，不持有文件内容。请求期限、取消与 shutdown 都须先停止执行并观测物理静止，再由主线程释放 effect 和冻结输入。系统动作（在文件管理器中选中、写入剪贴板、交给默认应用）只在文件校验成功、当前 Product authority 通过且 Bridge 请求仍有效之后，在主线程通过 Application 注入的窄 effect 执行；文件校验、显示路径或先前 ready 结果不能单独触发它。取消、断连或安全代次变化不得在 worker 返回后补发系统动作。另存由 Application 的系统保存对话框选择目标，并返回只持有冻结源身份及所选目标的 owned effect；Product 和 Renderer 不接收该目标路径。worker 将一次稳定读取的字节暂存，再等待主线程核对当前 Product authority 和 Bridge 请求；主线程的一次性发布决定是保存提交点。提交前撤销会唤醒 worker 丢弃，提交后取消须被拒绝，shutdown 等待已提交的发布完成。保存终态据实际 I/O 返回，不因之后的 Task、连接或安全代次变化虚构 cancelled；该结果不授予未来读取权限。失败保留已有目标，暂存清理失败必须单独报告。

Application 对 Workspace 根目录和另存的目标目录只有一种打开方式，生图、生视频与生音频保存、本机网页和 Agent 的读图、读 Office 也用它：路径上任何一级是链接、`.` 或 `..` 都拒绝。macOS 上一次打开这个目录本身，只要「经过」的权限，从不打开它的上级：上级可能是用户没有选过的受保护文件夹（如「下载」），打开它系统会弹出授权，这次调用要等用户回答才返回。由此得到的句柄不能列目录。Windows 没有等价的单次检查，逐级打开并拒绝重解析点。

正式 SQL 不存在时，单向导入旧 canonical framed store（删除条件见[过渡兼容](transition-compatibility.md#历史库一次性导入)），保留合法事实、只读 payload、无法解释的完整记录及身份高水位；不读取更早的 JSON envelope 或开发期废弃格式。导入在同目录临时库中完成，经完整 loader 校验、WAL TRUNCATE 和连接关闭后才 rename 发布。原 framed 文件原样保留；成功迁移后不再读取、清洗、写回或自动合并它，本阶段不删除或自动隔离。既有 SQL（包括已发布版本创建的库）直接使用 SQL，不为核对旧来源重新读取 `.store`。正式 SQL 一旦存在就不退回旧 store。缺 canonical 但存在恢复证据不是首次启动：原来的任务可能还在那些文件里，从空库开始会让用户以为任务都没了；未知 schema 版本不得保存、quarantine 或替换正式库，即使显式恢复也必须拒绝。启动时没能采用的历史分两种：读到了但不能用（SQLite 报损坏或不是数据库、没有历史、记录不合格、只剩上次恢复中断留下的文件）是损坏，health 为 `corrupt`；其他任何失败，包括分不清的，只说明没读出来，health 为 `read_failed`。两种都关闭连接，在显式恢复之前不再对这份历史发起任何写入，包括凭据清洗，health 也不会变成 `write_failed`。显式恢复保全原件和现存 DB/WAL/SHM 组件，再发布经验证的关闭候选。

数据根整体搬走以后（目前只有正式版身份迁移在 macOS 上这样做，见[过渡兼容](transition-compatibility.md#正式版身份迁移)），Application 在加载前把「旧根 → 新根」交给历史库。Product Control 在读出历史之后、交出 restore 之前，把它自己记下的绝对路径改到新根：Workspace 和 Task 的根（两者逐字节一致）、`locator_kind` 为 `absolute_path` 的文件引用，以及只读 payload 和保留帧里以旧根开头的整段 JSON 字符串；并在同一个事务里向 `data_root_relocations` 写一行（旧根、新根）。只有正好是旧根或在它下面的路径才改，只是前缀相同的不改；对话文本、工具输入输出、审批记录（工具参数的投影）和 AgentCore checkpoint 不改写，Task 授权的键也不改写（见下文 Task 授权的「数据根搬迁」）。搬迁记录是 Product Control 的长期数据，不在逐行 diff 的表里；对话里旧路径的读取按它把旧前缀映射到当前位置。已经搬过的历史再搬一次时不改任何行，也不重复记录；搬迁失败时原样交出历史，下次启动再试。

framed 恢复分类必须包含实际 Task 恢复约束：仅解码或局部校验通过、但完整恢复失败的 Task 继续保留原帧，不能使整批导入或随后携带保留帧的正常保存失败。同 kind、同身份的多条保留帧仍是不同 occurrence，必须保留各自 payload、顺序事实和重复次数，不能按身份覆盖或按内容去重。Automatic Workspace 的 owner 无法恢复时，其 scope 原帧一并保留；只读映射只引用已恢复的 Task，高水位不因降级而倒退。默认审批偏好的导入回退复用 Runtime 判定并反馈启动降级事实，不改变历史 Task/Run 的权限；执行资源、I/O 或提交失败仍中止导入，不发布空候选代替有效记录。当前 SQL 加载与业务候选继续严格校验，导入恢复不构成静默 SQL 修复路径。

历史凭据检查与清洗共用字段分类：自由文本及携密内容须清洗，结构 tag、枚举及固定格式身份和摘要不因字节巧合被替换。只读记录须保留未知字段、数值精度与数组顺序；保留原帧的无损要求以安全清洗为例外，命中时可脱敏但不得丢记录或改变身份、顺序与重复次数。Control 持有的保留及只读原文、SQL 必须一并纳入维护，防止后续候选重新带回旧原文；未命中 payload 保持原文。已退出运行路径的旧 `.store` 原样留存，不参与凭据维护，也不为它延长 credential lease；该遗留副本可能保留明文，不承诺已清洗或清除，删除另行定义。维护复用现有安全代次及有界 credential lease，不能改动 worker 正在读取的 owned 输入或未知事务的确认依据；清洗失败继续保留必要 lease 和可诊断状态，未完成前不得报告安全 ready。

非健康 history store 的显式 recovery 必须校验全局 revision，并由 Product 编码当前内存 Workspace/Task snapshot。损坏的历史随时可以恢复；没读出来的，只有上一次启动也没读出来才可以：Application 用历史目录里一个空的标记文件记下这件事，采用了历史就删掉，写不了标记不影响启动。启动时没能采用的历史，替换前按路径重新打开再读一次，不新建、不导入：现在能读出来就不替换，结果是 `readable`，请用户重启；重读时变成读不出来，而上次启动没有同样失败，也不替换。Application 只能把当前 canonical 文件改名为唯一 quarantine artifact，再通过既有 durable atomic replace 安装该 candidate。读取/codec 失败时当前内存为空，因此形成 canonical empty history；write failure 或 outcome unknown 时保存当前进程仍持有的有效历史。失败不得清空内存或删除原文件，outcome unknown 继续发布 typed health；只有 committed 才恢复 ready。Renderer 不接触文件名、路径或 bytes，quarantine artifact 不进入 snapshot、日志或自动清理。

Task 编号也是 checkpoint、File Changes 与附件 store 里 Task 目录的十进制名字，这些目录可以比写下它们的 history 活得久：history 被 recovery 移开、或文件丢失后，目录仍在。因此 Task 编号不复用磁盘上仍被占着的编号：启动时在任何分配之前，Product 把下一编号提高到 history 记录的下一编号、三个 blob store 中规范十进制名字的最大编号加一（任何类型的条目都算）与 Schedule 可读 occurrence 记录中最大 Task 编号加一三者之上；Schedule 记录读不出时只少这一个来源，occurrence 不占目录。每个 history 记录一个 owned Task floor：floor 以下的 blob 目录属于同一数据目录里更早的 history，孤儿清理与 Task 删除都不碰。数据目录首次发布的 history，以及本进程没能恢复磁盘 history 时由显式 recovery 发布的 history，floor 高于开始时磁盘上全部 blob 目录的编号；计算时任一 blob store 读不了就证明不了任何编号空闲，新 history 不拥有任何 Task 目录。从旧 framed store 导入的 history 与 floor 出现之前写下的 history 拥有全部编号，但导入时若有记录连 Task 编号都读不出，导入的 history 不拥有导入时磁盘上已有的任何目录；recovery 发布的是本进程已恢复的 history 时沿用它的 floor。history 持有但没能恢复的 Task（原样保留的记录与失败记录）只知道编号、不知道引用了哪些 blob，它们的整个目录视为有引用，三类孤儿清理都跳过。被 recovery 移开的 history 所引用的 blob 因此留在原处，把 quarantine 改回去仍能从 checkpoint 继续，代价是这些 blob 一直占着磁盘，直到用户删除隔离物。已知限制：手工把 quarantine 改回 canonical 时，换回来的 history 不知道之后那份 history 存在过；它的 floor 若低于后者用过的编号（floor 出现之前写下的 history 为 1），会把后者 Task 的目录当成自己的，孤儿清理可能删掉其中的 blob；它的 floor 为 1 时，启动补删也会把后者 Task 的长输出和空的自动工作目录当成没人用的。

交互式 Product Task mutation 以内存 Runtime 为当前进程真源，持久化是 best-effort projection；保存失败不得回滚已经接纳的新建、Run、模型选择、权限响应、重命名、置顶、归档、取消或 Workspace 导航 mutation。Schedule occurrence 是独立的无人值守边界：Product Control 必须为其 Task create、命名与 Run intent 注入 required durable effect，任一步未可靠提交都拒绝本次 occurrence，Schedule 按既有 transaction 进入可诊断状态，但不得冻结其他 Product Task。若 required commit 明确失败，Control 回滚候选并删除仍可证明未发布的 Automatic Workspace 空目录；若结果不确定，Control 同样回滚内存 Task/Run/Workspace 候选但必须保留物理目录，因为 canonical store 可能已经引用它。两种拒绝都保持 occurrence `task_id = 0`，不得伪造 interrupted Run 或 terminal cause。Task 物理删除仍遵守 §4.2 的 commit-before-release 边界。

completion receipt 是上述 best-effort Task projection 的低频视图事实。acknowledgement 只修改当前内存 Task 并发布 revision，不得为每个前台完成额外强制重写完整 history store；它随下一次既有 Task durable commit 或 clean shutdown 的最终 commit 合并写入。异常强杀可以丢失尚未进入 durable boundary 的最后一条 receipt，但不得损坏或回滚 Task/Run 历史。旧 Task record 缺少 receipt 字段时，必须在恢复出 canonical Task 并完成无 live owner 的 interrupted normalization 后，把当时最新 terminal `completed` Run 初始化为已读；当前 writer 始终写出明确数字，避免升级后把全部历史完成误报为新提醒。

旧 framed 导入源仍遵守其原有读取边界，正式 SQL 不继承整库 16 MiB 上限。普通提交通过 SQL 原子事务确认，区分 `committed | failed | outcome_unknown`；临时候选仅用于首次导入及显式恢复，关闭后同目录发布。具体额度、帧布局与 SQL 字段由唯一实现与测试拥有，不在本文镜像。

Task 授权保存的是用户在审批卡片上选择「记住」的结果（判断顺序见 [architecture §6](architecture.md#6-安全边界)）。

- **归属与生效**：授权归 Task 所有，只对这个 Task 生效。当前进程内的真源是内存里的 Runtime：判断只读内存，新授权在回答 AgentCore 之前就已生效。持久化与其他交互式 mutation 一样是 best-effort；没提交成功的授权，重启后丢失，用户会被再问一次。
- **存储**：存在 `task_permission_grants`，一行一个授权，payload 是带 rule schema 版本的 typed JSON。删 Task 时在同一事务里显式删除，外键延迟检查、不级联。
- **记录内容**：
  - 效果：allow 或 deny；
  - 种类，以及各自的键和适用范围：
    - `exact_call`：键是 AgentCore 的 canonical arguments digest；
    - `file_target`：键是 AgentCore 候选目标的规范化路径；
    - `sensitive_read`：键是敏感位置里那个路径的最终路径规范化后的结果，另记它所在的位置 `place` 和访问方式 `access`：`read`（读这个文件：Read、ViewImage、ReadOffice）、`list`（列出文件名的搜索：Glob）、`search`（读内容的搜索：Grep）。三种访问方式精确匹配、互不覆盖；只管这一个路径，不含其下的其他路径。`place` 里的 `ai_tools` 已经没有位置使用，只为读出旧记录保留；
    - `domain`：键是 WebFetch 的规范化主机；只管 WebFetch，精确匹配，不支持通配；
  - 工具身份：namespace、name、binding。`sensitive_read` 和 `domain` 匹配时不看工具身份；
  - 产生它的 Run 和请求。
- **MCP 工具的匹配**：MCP 工具按 server/schema binding 区分。工具因为服务断连暂时离开选择、之后以同一个 binding 回来时，授权仍然命中；binding 一变，授权就不再命中。
- **容量**：每个 Task 最多 64 条，满了以后卡片不再提供「记住」。
- **谁能产生**：只有用户在卡片上的选择能产生授权；自动审核只给「这一次」。hard-to-undo 的请求、上一个审批策略下提出的请求，以及目标或主机无法核对的读取和抓取，都不提供「记住」。
- **卡片只提供记住允许**：`availableChoices` 里没有 `deny_session`，不论 AgentCore 是否给出它的会话拒绝（`task/view.zig` 的 `writePendingUi`）。Bridge 和 `prepareUiRecord` 仍接受送来的 `deny_session`，照旧记下一条 deny 授权，因为拒绝只会收窄范围；已经记下的 deny 授权照常生效。
- **只有卡片能说明放行范围时，才提供 `allow_session`**（`judgeRememberAllow`，卡片和对回答的校验用同一个判断；绕过卡片送来的 `allow_session` 被拒绝）。以下三类请求不提供「记住」，卡片也不带 `remember` 范围；判断同时给出原因（`reviewer_denied`、`hidden_content`、`runs_code`），卡片本可提供「记住」时以 `onceOnly` 发出，参数解码不了的不给原因。
  - 审核判 deny、转给用户的请求：审核已经认为它有风险，用户可以允许这一次，但不能一键变成以后都放行。依据是 Task 当前请求的审核审计（判定 `deny`），切换审批模式后保留的审计也算；
  - 卡片要遮住请求的任何部分：工具名、原样的参数、参数解码后（转义还原）的任何键和字符串、候选目标里带着 Control 已知的凭据；参数解码不了也算。判断用卡片绘制时的同一个投影：回答经 `respondUi` 带着 Control 当时的投影过来，不带投影的回答（审核器自己的一次性回答）一律不能记住允许；
  - Bash 命令会执行文件或命令自身文字里的代码：命令里任何一个程序在 Product 的程序表上（解释器、shell、运行项目脚本的包管理和构建工具、测试运行器、容器、启动别的程序的启动器，`src/product/permission/command_programs.zig`），或者按路径、按脚本扩展名运行文件，或者带着运行代码的参数（`find -exec`、`awk -f`、`sed -f`），或者程序位置上是变量（`$CMD`），或者有命令替换、转义的引号，或者分不出词。shell 关键字（`if`、`then`、`do`、`else`、`while` 等）后面的词按程序算；PowerShell 赋值（`$r = node x.js`）右边按命令算。同一条命令以后执行的是文件那时的内容，而人工审批下 Agent 改工作区文件不用问，所以记住它等于以后放进去的代码都能跑。没有 `command` 字符串的参数什么也不运行（AgentCore 拒绝它），不受此限。
- **由谁提供「记住」**：
  - 读取和抓取的「记住」范围由 Product 提供，不看 AgentCore 有没有给出它的会话选择：它们是由 MetaWork 的 ask 规则送来的，AgentCore 本来就不提供；
  - 其他工具仍要 AgentCore 给出了会话选择才提供；
  - 两种情况下，回答 AgentCore 都只用 `allow_once`、`deny_once`。
- **ui_history 记录**：
  - 用户选「记住」的那条记录带 `grant_id`；
  - 被 MetaWork 直接回答的请求记 `answered_by=policy`，并记 `policy_basis`：
    - `grant`：带 `grant_id`；
    - `hard_limit`：只会是 deny，不带 `grant_id`；
    - `user_named_host`：只会是 allow，不带 `grant_id`；
  - 普通读取，以及完全访问下直接放行的读取、WebFetch 和不涉及系统凭据库的 Bash 命令，不写记录，这和 AgentCore 自行放行时一样；
  - 以上记录都不带审核理由。
- **解码**：严格解码。被凭据扫描遮盖过的 digest 仍是合法历史，但不再命中任何请求。
- **数据根搬迁**：历史跟着数据根搬迁时（见上文），授权的键不改写。键是判断时比较用的，不是记下的路径：`exact_call` 是参数摘要；路径键经过规范化，在 macOS 和 Windows 上折叠大小写，`sensitive_read` 取 OS 解析出的最终路径。macOS 上的路径键全是小写，而记下的旧根含大写（`/Users/…/Library/Application Support/…`），所以不会被当成旧根下的路径改写，只读 payload 里的也一样。旧根下的授权（自动 Workspace 里的文件、MetaWork 数据目录里的路径）搬迁后不再命中，同一操作按没有记住过处理：敏感位置的读取交给人，写入按 Task 的审批方式交给审核或卡片。记住的允许因此失效，记住的拒绝也不再自动拒绝。数据目录以外的授权不受影响。
- **切换模式**：不清除授权。Task 记住的拒绝在所有模式下生效；记住的允许在所有模式下对非 hard-to-undo 且可键控的请求均生效。
- **一次性硬切换**：MetaWork 从此不再把 Session 授权交给 AgentCore，Host 规则也随之改变。从旧 checkpoint 恢复的 Core Session 授权会被 Core 判为失效，用户以前的「记住」选择要再确认一次。不做迁移。

Host 重启从通过校验的 store 重建 durable history 和 detached attachment。没有 live owner 的 non-terminal Run/compact 保守收口为 interrupted，不重放输入、工具、permission 或结果不确定 mutation；所有在进程终止时仍为 `pending` 的 Run/compact 都原子转为 `excluded`，terminal operation 保留原 phase/outcome，non-terminal operation 再收口为 interrupted。其 File Changes `collecting` 若存在必须收口为 `incomplete` 并保留已记录项。旧历史缺少 Run 提交时间或 File Changes 字段时恢复为 `null`，不能伪造时间或空观测。未完成 Tool 不进入恢复 projection，记录只留给恢复说明；已经 durable 完成的 Tool result 保留。

#### 4.3.1 History schema

工作台会话关联与创建回执由 Task 历史库持有，随 Task 行删除。回执在同一历史库内唯一，每个库具有独立持久身份，用于区分原库重开与库重建。会话创建、远端编号别名和默认会话选择的变更在同一 SQLite 事务提交。既有会话迁移后没有交接来源。

Product Control 统一拥有同一个 history 数据库的结构和有序迁移清单，业务 aggregate 不独立执行迁移。schema 是无状态模块，直接产出 Storage 的 `sql.Migration`；版本从清单推导，新建与升级共用同一条迁移链。清单在编译期校验连续版本和有效 UTF-8/LF 字节，已成为需保留数据库身份的历史迁移不得原地改写。唯一建表 SQL 拥有精确列、约束与索引定义，文档不维护第二份字段表。

历史 SQL 表达保留原有完整 u64、可空状态与已有身份关系。Workspace 和 Task 顶层集合按身份升序恢复，容器槽位不属于持久化语义；导航保持业务排序，排序条件相同时按身份升序确定顺序。追加输入已有严格递增的身份顺序，按该身份恢复。Run、工具、文件变更、Compact、UI history 和输入提交保留原有数组顺序，不能以 generation 或 activity order 的唯一性推断数组递增；这些事实各有独立语义。独立表须有当前查询、更新或容量收益；随所属记录整体读写的有界附属集合使用 typed JSON，单个可选附属记录可以使用全空或全有的字段组。关系列中的 u64 用等长 big-endian BLOB 表达，自由字符串用 UTF-8 字节 BLOB 保留现有 codec 接受的 NUL，有限 tag 与有界嵌套 JSON 使用 TEXT。JSON 直接按 Product wire 类型编码和解码，u64 不经浮点中转，JSON 内数组顺序与转义字符串必须无损。SHA-256 引用以 32 字节 BLOB 存储并与原有小写 hex 精确转换。

DDL 负责关系列的非空、存储类型、局部唯一性与父子关系；JSON 内的数量、字段、唯一性、引用以及跨记录语义由 Product 校验，不能把 SQL 写入成功视作历史有效。Product 继续校验 UTF-8 与字节预算，加载还须覆盖原编码器的恢复失败记录限制和实际 Task 恢复中的 checkpoint 校验，不能仅凭局部 candidate 校验或字段往返宣称可恢复。合并或移除物理表不能丢失恢复诊断，历史权限仍不具有当前授权效力。

父子记录的物理删除由 Product 在同一事务内显式完成，外键延迟到提交检查且不得级联删除；遗漏子记录须使整个事务失败。单个可选 checkpoint 使用同一组完整字段表达 Run、Compact 与审批 anchor，不能按 anchor 种类分裂存储；审批 anchor 的 revision 上界同时受行内 SQL 约束和 Product 校验。局部约束与非主键唯一性必须可在既定 Storage 权限内演进，不以关闭外键或放宽 authorizer 作为升级前提。

持久化 JSON 的结构、枚举域或接受语义发生版本变化时，必须同步推进唯一 migration identity；即使没有 DDL 也须有标记迁移，使旧版本在解码前以 `VersionUnknown` 拒绝写入和替换。验证须覆盖允许持久化的枚举全集及未知值拒绝，不将运行时专用状态误当作持久化能力。

迁移 0024（`task_permission_grants`）做两件事：

- 新建 Task 授权表；
- 作为 ui_history payload 两处变化的 migration identity：`answered_by` 增加 `policy`，记录增加 `grant_id`。

迁移 0025（`permission_reads_and_fetches`）不改 DDL，作为下面这些 typed JSON 变化的 migration identity：

- 授权 payload 增加 kind `sensitive_read`（带 `place` 和 `access`）和 `domain`；
- ui_history 记录增加 `policy_basis`；
- 审核审计的 cause 增加 `sensitive_location` 和 `unverifiable_target`。

0024 写下的 `answered_by=policy` 记录只有两种：带 `grant_id` 的授权答复和不带 `grant_id` 的硬限制拒绝。0025 按这一点给它们补上 `policy_basis`（`grant` 或 `hard_limit`），严格解码才能继续接受这些 Task；不补的话，整个历史库会读失败，所有 Task 都打不开。此后旧版本会在解码前拒绝这个库。

迁移 0027（`unattended_approval`）做三件事：

- 把 `tasks_delegated_permission` 换成只要求 `permission_profile='approval_required'`：定时任务的自动审批模式也委托审核，委托不再要求 Task 是 interactive；
- 作为 ui_history 状态 `unanswered` 的 migration identity（`answered_by` 为 null，所属 Run 必须是 `noninteractive`）；
- 作为 `runs.permission_interaction` 含义变化的 migration identity：它改为每个 Run 自己的事实，只有定时任务触发记录开出的 Run 是 `noninteractive`。取值域不变；交互式 Task 的 Run 必须是 `interactive`，定时任务 Task 的 Run 两种都可以，所以以前写下的定时任务 Task（每个 Run 都是 `noninteractive`）照常读取。

迁移 0028（`permission_review_audit`）不改 DDL，作为审核审计三处 typed JSON 变化的 migration identity：`review` 增加 `duration_ms` 和 `usage`，`outcome` 增加 `superseded`。之前写下的记录两个字段都没有，照常读取；旧版本在解码前拒绝这个库。严格解码拒绝审核不会产生的组合：`not_started` 带时长或 usage；`superseded` 带 cause、理由或 usage（它只出现在人的回答或没人回答的记录上：取消、关闭、无人值守释放；审核器的回答必须是它的决定，policy 回答不带审核，这两条已有规则排除了其他来源）；审核的三种结论（`allow_once`、`deny`、`needs_user`）记了时长就必须有 usage。Product 写出审计的每条路径在每个审核阶段写出的形状，列在 Renderer 合同 fixture `permission-review-audits.fixture` 里：Product 的生命周期测试逐条驱动并校验历史，Renderer 的合同测试逐条解码。

迁移 0029（`default_approval_mode_reset`）不改 DDL，把 `history_state` 里新 Task 的默认审批模式一次性重置：`default_permission_profile` 为 `approval_required` 且 `default_approval_mode` 为 `manual` 或为空的，改为 `auto_review`；`full_access` 不动，各 Task 自己的模式不动。原因是接入 SQL 历史以来，新数据目录第一次发布的历史没写默认模式，读回时派生成人工审批并在下一次提交写成 `manual`，和用户自己选的人工审批无法区分。迁移只执行一次，之后用户再选人工审批照常保留。旧版本在解码前拒绝这个库。

迁移 0030（`output_kinds_and_places`）不改 DDL，也不改写任何行，作为 `runs.outputs_json` 新记录形状的 migration identity：每条记录都有 `kind` 与 `anchor` 两个键（读回旧记录再写出时可为 null），`size_bytes` 与 `sha256` 同时存在或同时为 null，`kind` 为 null 时必须有摘要，没有摘要时必须是 `image` 或 `video`；Host 生成的媒体是成果记录，不再是工具文件引用上的标记。旧形状按上文规则读取；旧版本在解码前拒绝这个库。

迁移 0035（`run_updated_output_contents`）给 `runs` 加一列 `updated_output_contents_json`，与原有的 `updated_output_ids_json` 逐项对应，记下本轮改动后没有再次出现的成果当时的大小和 SHA-256。原列的含义不变。旧行这一列为 NULL，读成「改过，内容没有记录」，不补猜；两列长度不一致是损坏。

迁移 0036（`audio_outputs`）不改 DDL，也不改写任何行，作为 `runs.outputs_json` 的 `kind` 增加 `audio` 的 migration identity。`audio` 与 `file` 一样必须有大小和摘要。之前写下的音频文件记的是 `file`，照原样读取，不按内容改判；旧版本在解码前拒绝这个库。

迁移 0037（`message_quotes`）不改 DDL，也不改写任何行，作为消息新形状的 migration identity：`runs.input_json`、`run_additional_inputs.payload` 与 `task_input_submissions.payload` 里的消息可以有 `quotes`，每项是 `{ source, text }`。没有引用的为 null，旧行没有这个键，读法相同。未知来源、空文字、空数组、插话超过 8 段是损坏。旧版本在解码前拒绝这个库。

迁移 0038（`run_context_compacted`）给 `runs` 加一列 `context_compacted`，1 表示 AgentCore 在这一轮里自己压缩过对话。旧行为 0：此前没有记录，不从用量或位置推断。手动压缩一直保存在 `task_compacts`，不受影响。旧版本在解码前拒绝这个库。

迁移 0039（`task_reasoning_effort`）给 `tasks` 加一列 `reasoning_effort`：用户为这个 Task 当前模型选的推理强度，值是六档的名称之一，或表示没选过的 `unset`，由触发器限定。规则自己取的档位不写。旧行为空，按没选过处理，直到[补上](transition-compatibility.md#旧任务和旧计划的推理强度)。旧程序不认识这个版本，不打开历史库。

迁移 0040（`requested_calls`）不改 DDL，也不改写任何行，作为 `task_ui_history.payload` 增加可空 `tool_order` 的 migration identity：它是这条请求所问的那次调用在本轮里的活动序号。AgentCore 在权限请求里给出调用编号，Host 只在内存里用它认出上报的调用，认出后记下序号，那一刻随调用的开始一起提交；记录本身在回答时已经保存过一次。序号必须大于记录自己的 `order`。同一次调用被问过两次时，以最后一次回答为准。之前写下的记录没有这个键，读成 null，不推断；旧版本在解码前拒绝这个库。

迁移 0041（`skipped_requests`）不改 DDL，也不改写任何行，作为 ui_history 状态 `skipped_for_input` 的 migration identity：用户插入的消息已被 Core 收下、模型还没看到，这一步因此没有执行（`answered_by` 为 null，任何 Run 都可以有）。旧版本在解码前拒绝这个库。

迁移 0043（`run_media_jobs`）给 `runs` 加一列 `media_jobs_json`：这一轮提交后还没拿到文件的视频和音频任务，每项是 `{ kind, id, submitted_at_unix_ms, lost }`，没有时为 NULL。旧行为 NULL：此前没有记录。未知种类、不合法或重复的 `id`、超过 128 项是损坏。旧版本在解码前拒绝这个库。

迁移 0044（`task_title_by_user`）给 `tasks` 加一列 `title_by_user`：1 表示标题是用户在 MetaWork 里起的，0 表示是模型起的、从第一条消息截的，或跟随别的应用的。它只用来决定[共享会话](#410-共享会话)两边标题不同时留哪个。旧行为空，表示不知道，不推断。旧程序不认识这个版本，不打开历史库。

未执行输入的失败原因使用独立的历史枚举。仅记录已确认失败的安全类别。目录刷新中的等待、Metask 连接恢复中的等待及其续期失败、Run 接收竞态及接续状态，都不得写入此字段；旧记录缺少原因时保留为未知。

schema 迁移仅建立空业务表，不建立默认 Runtime 状态。迁移完成不等于 history ready；loader 必须验证业务状态和完整关系，不能把已有业务记录但缺少根状态的库当作空新库。`MigrationMismatch`、`VersionUnknown` 与恢复资格归 Product Control，Application 只转交开库结果和执行被授权的文件 effect；不能自动清空、重建或把一次主文件 rename 当作完整 WAL 恢复。

普通同步保存仅在调用期间借用 typed 候选；Repository prepare 必须独立拥有后续提交和确认需要的 SQL 参数、索引及 witness，不能保留对调用方内存的引用。已有跨线程审批及恢复任务独立拥有 typed 输入，沿用同一 writer、lease、完成通知和确认屏障。普通保存严格校验完整候选；任一 Task 无效时拒绝整次提交，保留内存事实并报告不含 secret 的 Task 身份及失败类别，不隐式降级成保留帧。旧 store 导入仍按逐条恢复规则降级。启动由 Application 移交 owned typed 恢复结果，Product 恢复后释放；SQL 加载不经过 framed 编解码，分页超出 Storage 预算时必须丢弃整页后缩小重读，不采纳部分结果。

生产使用单个串行写入者。每次提交将已确认行摘要与完整候选事实比较，只写变化及删除；此前失败、TaskBusy 跳过和被动已读回执都必须随后续候选补齐，只有整个候选被确认才恢复 ready。共享业务原子组不拆分；大候选按 Storage 输入额度分块，同一事务提交全部块及 witness，不把单块额度当作累计历史上限。每次新 prepare 由 Application 的安全随机源生成 32 字节不透明提交标识，随机失败拒绝写入；该标识与单调 generation 组成 witness，与变化同事务保存，不作为全量内容摘要。结果不确定时保留 Prepared 和原 token、暂停后续写入及磁盘清洗，重开并读回原 witness，再完成 Storage 同步确认，不重放业务 effect。读回只由 Product Control 的历史写入器在审批 lane 上发起，不在主线程、也不在后续提交中顺带执行：一次一个，仍未知则从 1 s 起倍增、封顶 60 s 后再读；读回确认前，等待历史的消息与 required 提交保持等待，确认后自行继续。凭据首次获知时清洗当前及保留历史，清除旧 WAL 版本；重复借用不重复触发维护，未完成清洗的有界凭据副本不得提前释放。旧迁移源不再参与日常清洗，不影响 SQL 保存及安全状态；SQL 本身的清洗及 purge 失败仍须保持原有屏障。历史写入 capability 冻结凭据安全代次；首次获知凭据后，旧代次候选即使尚未派发、且凭据后来已释放，也不得再写入。未确认事务只能读回原 witness，不能借换代重放；冻结缓冲释放时清零。历史 Task 数不消耗 Session 名额，Task、Run 和 Compact 集合按需增长；借用中的记录地址必须稳定，Run/Compact 仅在全部 worker lease 静止后移动容器。历史额度与 Renderer 单次快照、catalog 额度分开，达到历史额度保留既有历史并拒绝新增占用，不删除旧记录。

### 4.4 File Changes artifact transaction

`<MetaWork data dir>/workbench/file-change-blobs/` 是 Product Task 专用的 credential-safe unified-diff store，不是 checkpoint 目录、当前 Workspace 镜像或通用 Artifact Framework。Application 持有进程级 writer lock 和 store/lane 生命周期；Product Task history 只保存 Task、run generation、change order、size 与 SHA-256 identity，不保存完整 diff 或物理路径。

写入先完成 no-follow、resolve-beneath、私有权限、文件 sync 与同目录原子 rename，成功 completion 重新校验 owner 后才把 reference 安装进 history。队列满、diff/record/path/projection 容量不足、存储失败或 shutdown 只使现有 metadata 保留、diff unavailable 且 observation 单调变成 incomplete；这些补充审查失败不得产生 generic consumer rejection、终止 Session 或改写 Run outcome。

Task 删除必须等该 Task 的 FileChange read/write job 及 completion 被 owner 收口，才能释放 artifact 目录；其他 Task 的 job 不阻止它。

可信启动只在 Task history health 为 ready 时根据完整 reference 集合删除临时文件和明确 orphan，且只处理编号不低于 owned Task floor 的 Task 目录（见 §4.3）；history 不可用、degraded 或不可信时禁止 orphan cleanup。读取必须重新校验 identity、size、digest 和 UTF-8，missing/corrupt 作为 typed unavailable 结果返回。Task record 只有在 durable history 删除提交成功后才删除对应 artifact 目录，floor 以下的目录不删；删除期间迟到的异步成功写入因无 Product owner 而立即回收。

### 4.5 Checkpoint transaction

AgentCore checkpoint blob 与 Product checkpoint record 是两个提交边界。每个成功收口且 Session 可复用的 Run/compact 可以在 terminal product fact 发布后导出 checkpoint；blob 必须先 durable commit，随后 Product 才能把引用它的 checkpoint record 提交进 Task history。

Run/compact 的 durable coverage 精确取 `pending | covered | excluded`。`pending` 表示当前 live attachment 仍可能把 operation 纳入后续 checkpoint；`covered` 表示 canonical checkpoint 已知包含它；`excluded` 表示记录保留在 Product history，但不属于恢复后的 Conversation。checkpoint record commit 与其 coverage overlay 是一个 Product transaction：overlay 后 checkpoint 的 last ids 必须分别等于最大 covered Run/compact id，且不能剩余 pending；不满足即拒绝 commit 并记录 dependency contract failure。`excluded` 不得转回 `covered`，跨 attachment 也不存在 pending 继承。

写入器忙时不算提交失败（见 §4.1）：候选、blob 和它的 lease 原样保留，coverage 仍为 `pending`，正在进行的写入结束后的 lifecycle pass 再提交这同一个候选。等待期间 operation 按真实终态展示，Task 视为尚未收尾：继续接收消息但不开始新 operation，用户可以停止、归档或删除。导出时观察到的 live Session 事实只在首次观察时记录，再次尝试提交不重复记录。等待没有计时器和次数上限；那次写入以失败结束时照常提交本候选，以未知结果结束时按提交失败处置。

checkpoint record 只保存：

- blob 的 Task/generation/size/digest identity；
- AgentCore description 中恢复消费者需要的无 secret Session facts；
- 导出时 Conversation 的消息条数，用 MetaWork 的编号（见 §4.6）。迁移 32 之前写下的 checkpoint 没有这个数；
- 这段 Conversation 的上下文用量读数：模型来源、占用和窗口大小，模型名即 Session facts 中的模型。它是 Task 接受该 checkpoint 时手上仍成立的读数，不是导出时 Core 的描述（见 agentcore-integration 的 checkpoint export 一节），模型不同就不记。迁移 33 之前写下的 checkpoint 没有读数；
- Product 提交时的最新 terminal 与 binding anchor。

它不保存 credential、catalog handle、permission rule、raw Conversation、临时 export metrics 或 live Session identity。

新 blob 明确成功但 history record 明确失败时，blob 可以暂时成为孤儿；record commit outcome unknown 时必须把相关 blob 当作可能的 orphan 保留，但不能冻结 Product Task，后续完整 history commit 可以建立新的 canonical snapshot。可信启动先逐个校验 record 引用的 blob，再反向删除无 record 的 orphan。校验的结果只属于那一个 Task：blob 不在或内容不符时把 `checkpoint_anchor` 记为 `blob_missing` 或 `blob_mismatch`，record 和 blob 都保留，直到 Task 删除，以后校验通过就恢复为 `available`；读不出来不算失效，Task 继续对话时再读；只有 record 没有覆盖任何一轮时才清除它，让 Task 从空的 Conversation 开始。清理按文件名对照引用，不打开 blob，一个目录清不了就留到下次，不影响其他目录，也不改变 checkpoint store 的健康状态。orphan 只在编号不低于 owned Task floor 的 Task 目录中认定（见 §4.3），Task 删除同样不删 floor 以下的目录。Product history degraded 或 checkpoint store 不可信时不得执行孤儿清理，以免删除未知 Task 的有效数据。

AgentCore 把一个 Session 的长输出放在以 Session 编号命名的目录里（位置见 [AgentCore ABI v1 合同](agentcore-abi-v1.md)），恢复对话不换编号。Product 只从 checkpoint record 知道这个编号：Task 删除提交后，把 record 里的编号交给 Application 删除那个目录；编号必须正好是 24 位小写十六进制，否则不删。没来得及删的，以及第一次保存 checkpoint 之前就中断、后来换了编号的，由启动补删：在任何 Session 打开之前列出目录，减去所有 record 里的编号，剩下的删除。目录名里没有 Task 编号，所以只有 history 完整读出、没有恢复不了的 Task、floor 为 1 时才补删。删除都在 Application 自己的线程上进行，失败只记日志（`src/app/storage_cleanup.zig`）。

### 4.6 Conversation attachment recovery

共享任务从哪里恢复、什么时候可以恢复另由 [§4.10](#410-共享会话) 规定；下面关于恢复来源的条件只约束不共享的任务。Conversation recovery 是 detached Task 的 attachment 重建事务，不是 transcript 重放、Task 克隆或新的 Product owner。Product 分别维护 Product history 高水位、Conversation covered 前沿和 checkpoint 前沿，三者不得混为“最新终态”。checkpoint restore 资格必须同时证明：

- source Task、binding、checkpoint 与 terminal anchor 未变化；
- Workspace identity、kind、epoch、root、authorization 与 Automatic owner 精确；
- target ExecutionConfig 能够承载所选模型，且其 generation 在 start 到 commit 期间保持不变；已有显式模型意图时按精确来源解析完整配置，允许更换 protocol，不依赖全局默认；旧记录没有来源意图时要求用户先明确选择模型，不推断历史来源或借用起始偏好；
- persistence、checkpoint store 与 Agent Runtime 可用；
- Task 未归档、删除、运行其他 operation、replacement 或 shutdown；
- 当前 recovery attempt 和 poison 状态允许进入。

checkpoint 必须与 covered 前沿精确相等，并且不能存在 pending operation；`checkpoint <= Product history` 不是合法替代。checkpoint 之后允许存在且仅允许存在连续的 excluded 尾部。若历史中出现晚于 checkpoint 的 covered operation、checkpoint 前沿不是最大 covered id、anchor 未 covered/terminal 或存在 pending，恢复必须拒绝。所有新 Session 的 Run/compact allocator 都以各自 Product operation history 高水位为 floor，UI request allocator 则以 durable UI history 高水位为独立 floor；restore expectation 仍只使用 checkpoint 自己的精确 Run/compact ids，任何 allocation floor 都不得替代 expectation。

唯一无 checkpoint 恢复例外是：Task 没有 checkpoint record、covered 前沿均为零且没有 pending operation。此时 Product 可以在原 Task 上 fresh attach 空 Conversation，以完整 Product operation history 和 durable UI history 高水位初始化各自 allocator；全部 excluded 历史继续可见，不进入新上下文，也不自动重放。只要存在 covered 历史，checkpoint 缺失、损坏或 store 不可用都必须 fail closed。

编辑旧消息要靠每个 Run 提交时记录的 Conversation 位置回退到那一轮之前。位置使用 MetaWork 自己只增不减的编号；checkpoint 只带最后一次压缩留下的部分，恢复出的 Session 从 1 重新编号，所以每次恢复都重新换算：

- 偏移等于 checkpoint record 记录的消息条数减去恢复后 AgentCore 报告的条数，只随 Session Binding 留在内存，不写历史。所有经 Task 的 Session Access 读到的条数、压缩边界和导出描述都加上它，回退时减去它，其他代码只见到 MetaWork 的编号。
- 恢复后的压缩边界也由偏移得出，安装时写回 Task。摘要占用它所覆盖的最后一条消息的编号；没有摘要时那条消息直接消失。已观察到的边界能说明是哪一种，说明不了就按摘要处理，那条消息不可编辑。
- 条数没有记录，或少于实际条数时，checkpoint 覆盖的消息一律不可编辑，之后的新消息从这些位置之后继续编号，照常可编辑。
- 没进入该 checkpoint 的 excluded 尾部，原来的编号会分给之后的新消息。安装时把它们的位置改到恢复内容的末尾；前面没有其他丢失轮次的，原位置仍然准确，保持不变。用同一 checkpoint 再次恢复得到相同结果，写入前后崩溃都不会重复换算。

等待回退的编辑只记被编辑的 Run，执行回退时再读该 Run 的位置，等待期间发生的恢复因此同样生效。

编辑重跑的次序是：所有可能失败的准备，回退，一次历史写入（取代关系、各轮在不在共享副本里、上次确认到哪一条），开跑。共享会话在回退返回时就已经在磁盘上变短，放不回去，所以回退之后仍然失败时，被去掉的轮次一律留在历史里重新显示，并逐轮说明模型不记得：

- 历史没能接受新的一轮：这一轮不留，消息退回可以重发，取代关系撤销。
- 新的一轮没能开跑，或 AgentCore 没有收下它的消息：这一轮留下并显示失败的原因，被它取代的轮次重新显示。
- 回退的回答丢了，或回退之后历史还没写就断掉：以重新打开时磁盘上实际有的内容为准。

不共享的任务从回退之前的 checkpoint 恢复，被去掉的轮次回到对话里。

迁移 32 清空了此前记录的全部位置和压缩边界：更早的历史没有记录 Run 内的自动压缩，分不清哪些位置仍然准确，所以升级前发出的消息不可编辑。

历史 execution generation 只证明历史 Run 使用过哪个 execution，不是恢复当前 credential 的句柄，也不要求等于 target generation。Skill、MCP、Permission 和 projection continuity 是恢复后的可选能力状态，不是 Conversation 恢复资格；AgentCore 合法返回 degraded Session 时，Product 接受已恢复 Conversation，并让不可重建 authority 保持安全失效。

冷恢复按 Task 的显式目标解析新的 owned 配置并分配 execution generation；安装确认后推进 Task binding epoch，历史 Run identity 保持不可改写。

detached Task 的显式模型意图沿同一恢复事务提交：冻结该来源的当前 authority，先按旧 checkpoint 的模型 expectation 恢复，模型改变时设置目标模型并导出对应 checkpoint，确认实际 model/protocol/binding 后才能安装。原模型未变时可沿用原 checkpoint，不能为冷恢复额外制造新的覆盖事实。没有原 live attachment 时，不构造原连接 credential 或进程前的 Skill/MCP 恢复输入，也不执行原配置回退；失败保持原 Task、意图和历史，等待明确重试。目标来源或模型已失效时不得借用全局默认。无 covered 历史且没有 checkpoint 的 Task 仍可走既有 fresh attach 例外，并使用所选完整配置。

用户显式发起恢复后，Product 冻结完整 source/target authority 并提交 bounded recovery job。checkpoint restore 与上述空 Conversation fresh attach 使用同一恢复执行与提交边界；job 不保存 Task/Workspace 指针，不查询 Product Skill，不构造 MCP Selection，也不取得 durable permission rule，只按不可变输入验证 checkpoint source 并调用 Agent restore，或创建符合无 checkpoint 例外的空 Session。I/O、Agent Runtime、capacity、cancellation 与 typed AgentCore refusal 必须作为 attempt 结果返回；排队取消或一次失败结束本次 attempt，不得隐式重试或重放历史。

成功 candidate 回到主线程后必须再次校验全部 source/target token、attachment、archive/removal、replacement 与 shutdown。持久 adoption 前失效的 candidate 只销毁。若 target generation 与 durable binding 不同，主线程只捕获独立拥有、无 secret 的 typed 候选历史，由既有共享 bounded history writer 执行一次 durable adoption transaction，同时推进 Task binding、binding epoch 与存在的 checkpoint anchor（刚改成不共享、还没说过话的任务不等这次写入，见 [§4.10](#410-共享会话)）；保存待决时，旧内存 binding 不变，candidate 与恢复 lease 保留，不能发布 attachment。确认提交后先接受 canonical binding，再重新校验 Session 安装资格；外部 authority 在保存期间失效时丢弃 Session，但不得回滚或覆盖已确认的 binding。明确失败结束 attempt 并拒绝 candidate；结果未知保留 exact 候选历史、Session 与 lease，冻结其他 history write/recovery；历史写入器自动排队执行不写入、不 quarantine 的 canonical 读回（一次一个，仍未知则按退避再读），显式恢复动作也可以立即再读。读回仍未知或取消不得丢弃候选、重试写入或推测结果，冻结保持到读回确认；确认 candidate 或旧 canonical 后才分别接受或拒绝 adoption。事务期间的独立产品事实由后续共享 writer 补齐，补写失败不得由生命周期轮询自动重试。

被拒绝的恢复 candidate 必须线性转交同一有界 Session close/release owner，不得在主线程同步调用 Agent destroy，也不得短暂发布可执行 attachment。转交前脱敏产品事实并清除 candidate 的 Host credential 副本，关闭 owner 只保留资源释放所需 metadata 和 Binding。它没有已接纳的 Run，可以在恢复 lease 释放后直接进入异步关闭；关闭成功才 detach，关闭失败保留真实 closing/attached owner、诊断和不可执行状态。即使失败报告为 reusable，也不能将这个未获安装资格的 candidate 变成可执行 attachment；生命周期轮询不得自动重试，既有显式 Host close 动作仍可安全重试。

同进程显式模型意图要求更换连接或 protocol 时，沿本节同一 operation、恢复 worker、history writer 与关闭 owner 执行重绑定。原 attachment 必须 idle 且事件、worker 和权限 mutation 静止；先冻结完整目标配置、原配置和实际能力输入，导出并确认基线 checkpoint，才能关闭并释放原 Session。此时目标 protocol 不必等于原 protocol，但 checkpoint 的模型与操作前沿 expectation 仍使用原始精确事实；恢复后调用官方 `setModel`，再导出与目标实际模型一致的 checkpoint。不得同时保留两个相同逻辑 Session identity 的 live handle，或发送中间模型请求。

重绑定容量投影可以计入随后释放的当前 Task owned route；Runtime 必须核验该 route 仍由自身持有，并保持 shutdown、Core availability 与 MCP refresh 屏障。该观察不预留槽位，也不替代释放旧 Session 后的实际 restore admission；并发消费者占用槽位时仍明确失败。detached 恢复没有可释放的 owned route，继续要求空闲容量；poisoned 或 closing attachment 不能因此投影成可重绑定。

Skill 的原 pinned 投影留在 Task attachment，由主线程管理；worker 只接收 Agent-owned 恢复输入。原 Skill grant、MCP selector/来源与实际 permission mode、shell policy、interaction 是恢复上限，还须与 Product 当前 Workspace、来源授权和工具授权求交，发布前再次核验。选择 revision、Models source/catalog authority、审批 revision、Workspace 或生命周期变化使目标 candidate 失去安装资格；不能采用更新的全局能力列表来补齐或扩大原 Task。

目标确认前失败时，保留原模型意图和待发送输入。原 Session 已释放的，候选必须先经普通关闭 owner 清理，才允许使用原配置、同一基线和当前授权上限执行至多一次恢复；失败后保持真实 detached/closing 状态。回退不接纳 Run、不回放审批或用户输入，也不将原模型伪装成已安装的目标。确认目标 binding 后，合法排队输入的 anchor 在同一 Task 事务内随 epoch 推进；失败且未确认 binding 时不推进 anchor。若 authority 在 durable commit 期间变化，仍须先接受已确认的 canonical binding，再清理候选并独立提交必要的原配置恢复，不能倒退已确认的 epoch。

关闭必须接纳已确认的 durable binding，即使不再安装 Session；未知结果不能因关闭而重写历史或启动读回。释放 candidate 和 lease 后仍保留未知事务屏障，下一次启动从实际 canonical binding/anchor 恢复。进程若在 durable adoption 后、attachment install 前退出，下次启动同样使用已推进的 binding/anchor，不改写历史 Run provenance。

历史 Task 不占用永久 Session 名额。Session 容量不足时，Product 可以按近期使用顺序选择可恢复且完全静止的 attachment，沿既有异步 close/release owner 释放；不得取消 active operation、输入接续、权限事务、尚未消费的事件或 worker/artifact 引用来腾出名额。释放前保留同进程的 Skill/MCP 能力上限与目录投影，恢复沿现有 authority 收窄和候选提交边界，不保留执行 credential、SDK Session handle 或额外的持久化恢复事实。关闭待决只拒绝本次 admission，调用方显式重试，不接纳虚假的 Task/attempt，也不把 Session 压力映射为历史 Task 容量；关闭失败不得自动重试。未具备精确 checkpoint 或合法空 Conversation 恢复条件的 attachment 不参与压力回收。

graceful close/shutdown 必须先停止 admission，对已进入 AgentCore 的 operation 请求终止并等待真实 terminal/event drain（等待期间持续消费事件，terminal 可能排在尚未获得空间的事件之后），再等待 checkpoint postprocess 与全部 worker lease settled；只有此后才能把剩余 pending 标为 excluded、持久化最终历史并开始 Session close/release。checkpoint commit 与 pending exclusion 不得并发交错。关闭时仍在等待写入器的 checkpoint，在审批 lane 停止、其写入结果已采纳之后提交；那时仍不能提交的丢弃，例如另一 Task 已取消重绑、其 Session 还在关闭。已提交 history 但尚未进入 Core 的失败直接归为 excluded；尚未提交 history 的 prepared operation 不产生可排除记录。

Agent terminal fact 将当前 attachment 标记为 poisoned 后，Product 必须停止该 Session 的新 admission，并在 terminal event、checkpoint postprocess、Session access 与全部 worker lease 收口后自动进入同一 close/release 路径。只有 Session 已成功 close、Agent Runtime slot 已 release 且 Product 仍持有完整 owner 事实时，Task 才能 detach，并按本节的 checkpoint restore 或 fresh attach 规则继续；close 失败必须保留真实的 attached/closing attachment、execution authority 与资源 owner，不得伪装 detached、开放 recovery 或自动形成无界重试循环。已获接纳 attachment 的可复用 close failure 可以恢复原 admission；poisoned/closing failure 继续不可用，直到已有显式生命周期动作安全重试。

### 4.7 Composer 草稿

Composer 草稿是用户写下还没发送的内容，由 Product 的草稿存储（`src/product/drafts.zig`）保存，Application 的草稿协调器持有它；Product Control 只在 Task 删除提交后经 `DraftsPort` 让它删除该 Task 的草稿，并回答启动清理要用的 Task 与 Workspace 集合（`draftsLive`）。草稿与 Task 历史分开：不进入历史库，不加历史迁移，坏掉的草稿只影响它自己。草稿按历史库身份分目录，存在 `<data>/drafts/<store>/`，`<store>` 是历史库的身份（32 位小写十六进制）。Task 与 Workspace id 只在它们所属的历史中有意义，所以换了历史库就换目录；其他历史的目录不读、不删。

每个槽位一个文件，`schema` 为 2，严格解码：未知或缺少的键、重复的键、类型不符或超过上限都算解不开。0.3.8 至 0.3.11 写的 schema 1 照样读，没有 `quotes`，读成没有引用，交接原文每行开头的 `> ` 去掉，下次写入时换成 schema 2（见[过渡兼容](transition-compatibility.md#草稿-schema-1-的读取)）。

| 槽位           | 文件                                          | 内容                                                           |
| -------------- | --------------------------------------------- | -------------------------------------------------------------- |
| Task 草稿      | `task-<taskId>.json`                          | `{ schema, draft }`                                            |
| New task 槽位  | `new-unscoped.json`、`new-<workspaceId>.json` | `{ schema, directory, draft, original_message: null }`         |
| 交接的内容槽位 | `new-handoff-<operationId>.json`              | 同上，`original_message` 可为 `{ text, included }`             |
| 交接记录       | `handoff-<operationId>.json`                  | `{ schema, source, title, aliases, model, pending_workspace }` |

`draft` 是 `{ kind: "text", text, quotes, attachments_reload_required }` 或带 Skill 身份、双 revision、参数名、参数值与 `quotes` 的 Skill 草稿；`quotes` 是草稿引用的内容，每项 `{ source, text }`，没有时是空数组；`skill_policy_key` 为 null 表示这个选择需要重选。附件从不保存：带附件的草稿只保存文字或 Skill 草稿，并记下附件需要重新选择。

上限：文字 512 KiB（UTF-8 字节），引用至多 8 段、合计 256 KiB，Skill 草稿的身份与参数合计 128 KiB，交接引用的原文 256 KiB；单个文件 1 MiB，交接记录 4 KiB，最多 128 条交接，一个目录最多 4096 个文件、合计 64 MiB。Renderer 读写的值还要放得进一条 Bridge 消息。到了上限一律拒绝新写入，已有内容不动，不按条数淘汰旧草稿。

读写由 Application 的草稿 I/O 线程经 Foundation fs 端口执行（`src/app/drafts_coordinator.zig`，客户端编号 `drafts`），主线程只做解码、校验和编码。同一槽位排队中的写入被新写入取代。写入是 `replace`，删除是 `remove`。解不开的文件改名为 `.<原名>.<16 位十六进制>.quarantine`，该槽位按空处理并记日志；副本不限个数，任务（或 Workspace）不在了才随启动时的清理一起删；物理读失败时只回答 `unavailable`，不改文件。退出时排队的写入最多等 1 s。

草稿存储在 Product Control 读完历史后、Bridge 打开之前开始：历史不可读时，本次启动草稿不可用，Renderer 只在内存里保留草稿。同一次启动内，历史库被恢复为新的存储时，Task 原样写入新库，草稿仍用启动时的目录；下次启动按新身份打开新目录，旧目录里的草稿留在原处。

| 事件                        | 处理                                                                                                                        |
| --------------------------- | --------------------------------------------------------------------------------------------------------------------------- |
| 删除 Task                   | 提交 Task 已不存在之后删除它的草稿，与 checkpoint、附件同属删除清理；提交失败或结果不确定时不删                             |
| 启动                        | 历史为 `ready` 时，删除 Task 不在历史中的 `task-*`、Workspace 已退出 registry 的 `new-<id>`，以及没有交接记录的交接内容槽位 |
| 归档 Task、退出登录、换账号 | 草稿保留；交接按账号范围显示                                                                                                |
| 发送                        | Renderer 立即清空输入框；Host 中的草稿在输入被接受后才删除，未被接受或结果未知时保留                                        |
| 交接完成                    | 先写目标 Task 草稿，再删除交接的内容槽位和记录                                                                              |

Renderer 一侧的写入节流、发送时序和 Bridge 命令见 [UI 设计规范](ui-design.md)与 [Renderer Bridge 合同](renderer-bridge-contract.md#composer-草稿)。0.3.0 起的交接草稿曾存在 WebView localStorage，一次性导入见[过渡兼容](transition-compatibility.md)。

### 4.8 记忆存储

跨任务的记忆由 Product 的记忆存储（`src/product/memory.zig`）保存，Product Control 持有它，并且是它唯一的调用方：Settings 的开关命令和 Task 的记忆工具都在 Control 线程上调用，写入因此一条一条按到达顺序执行，存储是唯一的写入方。Application 只在启动时交给 Control 记忆目录、总开关的文件和 Foundation fs 端口（客户端编号 `memory`），由 Control 打开存储；目录不可用时记 `storage.open_failed`，记忆不可用。记忆与历史库无关，不进历史，不加迁移；记忆属于这个数据目录，不跟 Metask 账号走。

总开关存在 `<data>/settings/memory.json`。记忆本身在 `<data>/memory/` 下：`global/` 是全局范围，`projects/<项目键>/` 是一个项目的范围并带 `scope.json`（项目的 canonical root 与名称，供项目入口移除后仍能显示）。项目键是项目所在 Manual Workspace canonical identity 的 SHA-256 前 16 字节，写成 32 位小写十六进制；范围按 Task 的项目归属，不按工作目录。每个范围是一个扁平目录：一条记忆一个 `<id>.md`，旁边是 MetaWork 生成的 `MEMORY.md` 索引。

| 文件 | 格式 |
| --- | --- |
| `<id>.md` | frontmatter `name`、`description`、`metadata.type`（`user`、`feedback`、`project` 或 `reference`）、`metadata.updated`（UTC，`YYYY-MM-DDTHH:MM:SSZ`）、`metadata.metawork: 1`，空一行后是正文。值都写成 JSON 转义的双引号字符串 |
| `MEMORY.md` | 每条记忆一行 `- [<id>](<id>.md) — <description>`，新的在前；不含读不出或含凭据的文件 |
| `memory.json` | `{ schema: 1, enabled }` |
| `scope.json` | `{ schema: 1, root, name }` |

格式沿用 MetaCodes 的 memdir（frontmatter 前三项与索引行），多出更新时间与格式版本，范围目录按项目键而不是工作目录哈希。解码是严格的：一份文件只有在按解出的内容重新编码得到同样的字节时才是记忆，否则就是「读不出」。读不出的文件、含 Host 已知凭据或常见密钥形状（常见 token 前缀、PEM 私钥）的文件都不进索引、不能查看、不会用到，文件留在磁盘上不动；凭据在加载、生成索引、查看与列出时都按当前已知的凭据重新判断。`memory.json` 读不出或没有时用产品默认（开），原文件保留，用户重新选择时才写。

一条记忆的 id 是 1–64 个小写字母、数字或连字符，不以连字符开头；`memory` 不论大小写都是保留 id，因为在不区分大小写的文件系统上 `memory.md` 就是索引。上限是硬性的字节数：描述一行、至多 300 字节，正文至多 8 KiB，每个范围至多 100 条。

一条记忆的版本是它文件字节的 SHA-256 前 8 字节，不另存。修改与删除都带调用方看到的版本，版本不符时拒绝并返回当前版本。新建用独占的 `create`，目录里已有（不区分大小写的）同名文件时拒绝，不覆盖任何文件；修改用 `replace`，删除用 `remove`。记忆文件是唯一真源：文件落盘后这次写入就算成功；之后在同一次调用里重写这个范围的 `MEMORY.md`，没写成只记 `memory.operation_failed` 并在下次写入或启动时重建，不把失败报给调用方。启动时按文件重建每个范围的索引，并清掉 Foundation 前缀的临时文件。结果不确定（`OutcomeUnknown`）时，存储按磁盘上的实际文件重读这一条再回答。

记忆目录在 Agent 的数据目录保护清单里：模型不能用内置 Write、Edit 写，用 Read 读要人批准。

**Task 使用记忆。** 每一轮在 `prepareRun` 里准备，和用户指令在同一处：Control（`memory_requests.zig`）按开关和 Task 的项目归属算出这一轮的记忆——关闭、读不出，或整段 `host:memory` 文本及其 SHA-256 键与项目范围（项目所在 Workspace 和项目键）。段由 Agent 工具合同的固定文字和存储给出的索引拼成：先全局再项目，每个范围新的在前、至多 8 KiB 的索引行，放不下的从最旧的起不列并写明数目；概要带控制字符的不列。键和 Session 已装的不同，Control 就让指令文件重新读一遍，好让 Task 把 profile 整个装上；相同则不调 setter，prompt cache 不丢。Task（`run_admission.applyInstructions`）只装段、给工具、记报告，不读记忆文件：段要变而 profile 装不上时，这一轮的准备失败，不带着旧记忆继续；Core 拒收带段的 profile 时 Agent 已改装不带段的，这一轮照常运行但不带记忆。定时任务自己触发的轮次一律不带记忆。只有带着记忆的 Run 拿到 `ManageMemory` capability，其他 Run 由 Agent 用 Run Constraints 去掉这个工具，其余工具不受影响。

Run 的 `memory` 是运行期事实，不持久化：`off`、`applied`（全局与项目各列了几条、几条没列、这一轮是否重新装过）或 `unavailable`（`store` 读不出，`not_installed` 没装上），以及这一轮的项目范围。模型的调用经信箱到 Control 主线程，`memory_requests.perform` 按这一轮的项目范围调用存储：项目所在 Workspace 已不是同一个目录时，项目范围的调用被拒。写入的结果带着存储写下的内容（`update` 还带改前的内容），对话卡片只读这个结果。记忆在这一轮里被关掉时，之后的调用被拒。

### 4.9 成果的内容

成果就是工作目录里的那个文件，MetaWork 不另存它的内容，也不保存以前的内容。从哪一轮的回复、成果列表或右栏打开，读到的都是它现在的内容；文件不在了就是不可用。

历史只记每个可见 Run 留下的大小和 SHA-256（见 §4.3），规则在 `src/product/task/policy.zig`，只用来判断内容有没有变：

- **最新内容**：最后一个可见 Run 留在该路径的内容，不论是再次出现，还是被改动而没有再次出现。只记下「改过」、没有内容的旧更新跳过，沿用它之前的记录。旧历史里同一 Run 对同一路径有多条记录时，内容取最后一条，位置取第一条。
- **重新读取**：会话成果列表带最新内容的版本（`contentVersion`）。之前各轮的回复也按这个值重新读取自己的文件，不按该轮自己的记录，因为那一条以后不会再变。

0.3.11 曾给每一轮留下的内容各存一份副本，现在每次启动把它们清掉，见[过渡兼容](transition-compatibility.md#0311-留下的成果副本)。

### 4.10 共享会话

任务可以把对话保存成一条 AgentCore 已保存会话，放在与 MetaCodes 共用的目录里，两边接着写同一条。新任务默认共享；以前的任务、定时任务、目录不可用时新建的任务和用户选了只在 MetaWork 用的任务没有绑定，下面各条都不发生。目录怎么定、什么时候不可用，见 [AgentCore 集成契约](agentcore-integration.md#与-metacodes-共用的会话目录)。

- **哪些任务共享**：用户新建的任务，在“新任务要共享”成立时。用户关掉“与 MetaCodes 共享新任务”时不成立：创建时直接按不共享处理，不等目录的判断；已经共享的照常，关闭期间建的以后也不转换。它和“共享目录能不能用”是两件事：目录能用、但有证据说明 MetaCodes 用的是别的目录时，新任务不共享，已经共享的照常。定时任务建的、共享之前的任务不共享，也不转换。
- **绑定**：每个任务最多一条，一条会话只属于一个任务。记录会话编号、谁建的、目录的真实路径、有没有确认过共享副本里有对话（`share_published`）、是不是正在删除、两边上次一致的标题和归档、上次确认时共享副本的内容标识、消息数和最后一条消息的摘要。对方有没有占着会话每次现查，不存。
- **先存编号再建会话**：共享任务创建时不打开 Session，编号随任务一起提交。历史正在写别的，或正在读回上一次写入的结果时，新任务照样是共享的，编号等下一次写入；打开会话之前再确认一次，历史里还没有这个编号就先不建会话，消息等着。只有历史确实写不了时，新任务才不共享：创建时就知道的，任务从一开始就有自己的 Session，第一条消息照常能发；打开前才知道的，任务在那时变成不共享。上一次写入的结果不明不算写不了：那时所有任务的新一轮都在等读回，放弃共享也发不出去，所以继续等，任务仍是共享的，读回有结论后自己接着做。两种都告诉用户一次，并记日志。第二种任务还没说过话时，打开会话不要求历史能写，新的 binding 也不等历史确认，随下一次写入存下：它没有 checkpoint，历史里没有会和它对不上的东西，和从一开始就有 Session 的任务一样。第一条消息走 Conversation recovery 里没有恢复点的那一支，用这个编号建会话。共享目录建不了会话时，同一次恢复改为不保存，任务变成不共享；以前用过的目录现在不在时也这样，但只限从没跑过的任务。
- **没有建成不等于被删**：`share_published` 为假的会话可能从来没有建过，不能说成“已被删除”。绑定只在读到共享目录、并且确认里面没有这条会话时才清掉，任务和草稿保留，并告诉用户一次；目录读不了就不清。第一轮没存进去、但有可用的 checkpoint 时也不清：下次打开从 checkpoint 恢复，把那一轮补写进共享副本。曾经确认过、现在不在的会话，只有 AgentCore 明确说它被删了，才算被删；AgentCore 没有说就算没有，别的会话还在不在不作为依据。
- **一轮有没有进共享副本**：每个 Run 记 `shared_copy`，默认是“未知”，AgentCore 确认落盘后才是“已存”。没存进去记“还没保存”，不改变这一轮自己的结果，AgentCore 下一次落盘会补上。“未知”不能当成“已存”。
- **checkpoint**：共享任务导出含全部历史的格式，AgentCore 在里面带上共享副本的内容标识；其他任务仍用原来的格式。有 Run 还没存进共享副本时，不更新绑定里的内容标识。副本太大以后见下面“副本太大”。
- **副本太大**：AgentCore 不读超过 128 MiB 的已保存会话，写的时候却不拦，所以一条一直共享的长对话早晚会谁都打不开。共享副本到 48 MiB 时，任务在这一轮结束后改成只在 MetaWork 保存，照常继续：
  - 这条线对绝大多数对话够用，但不是上限：一轮里写多少没有上限，写进副本时的转义也不定。越过 128 MiB 也不要紧，checkpoint 从 AgentCore 的内存导出，和副本多大无关。
  - 副本到线、并且 AgentCore 说最后一次写入成功时，checkpoint 只导出最后一次压缩以后的内容，和不共享的任务一样。这种 checkpoint 接不回共享副本；各轮都存进了副本时，以后打开直接从副本打开，不先试它。
  - checkpoint 提交以后，任务请 AgentCore 放开会话（原因 `large_copy`），期间不开始新的一轮，消息照常排队。放开以后，下面几条都成立才解除绑定：这次启动亲眼看到 checkpoint 是和哪一版副本一起导出的，而且 AgentCore 放开时报的正是这一版；checkpoint 可用；没有哪一轮没进副本；不是别人来要才放开的；没有正在改标题，也没有在删除。有一条不成立就继续共享，下一轮结束再看。解除以后会忘掉 checkpoint 里没有的内容，而且接不回来，所以拿不准时不解除。
  - 先提交 checkpoint，再解除绑定，历史写成功才算解除：写之前暂时换成解除后的样子，写不进去就换回来，仍是共享的，下一轮结束再看；历史正忙，或不知道写成没有，就等下一次处理再试。等的时候不打开会话，消息照常排队，也不开始改标题。不能先解除、历史以后再补：历史写不进去时不共享的任务照样往下说，断电就全没了。中间退出或断电时任务仍是共享的，从副本打开，内容齐全；导出时是哪一版只在内存里，所以重启后要再说一轮才会解除。
  - 解除以后绑定没有了：对副本的观察、读取和放开晚到的结果都不再改变任务，不会又变回共享。共享目录里那一份原样留着，MetaCodes 可以接着写；标题、归档和删除从此各管各的，删除任务也不删那一份。别处写的几段只剩位置，正文要到 MetaCodes 里看，模型仍然记得。
  - 副本已经超过 128 MiB、又没有人占着时，状态是 `too_large`：不读、不打开，也不能改名和删除（AgentCore 删除前要先读它），归档照常。有可用的 checkpoint 时用户可以把它留作只在 MetaWork 的任务，从 checkpoint 继续，checkpoint 以后的内容模型不记得。有人占着时照常显示谁在用。
- **上次确认的是哪一版**：绑定里有内容标识、消息数和最后一条消息的摘要。一轮或一次压缩之后存 checkpoint 的那一步只更新内容标识，跟这一步的结果在同一次历史提交里记下；checkpoint 存不成（例如对话太长，或 checkpoint 存储不可用）也照样记，被取消的不记，有一轮没存进去时不更新。消息数和摘要要等最后一条消息读出来以后才一起更新，并且读到的内容标识和总条数必须就是那一版。
- **有没有变看内容标识**：读共享副本时，内容标识和绑定里的一样，就是一字没变：后面没有算进消息数的也是 MetaWork 自己的，不显示成新内容，也不退回消息。不一样时，用消息数、最后一条消息和 MetaWork 自己最后一轮的提问分清哪些是新的；这几样都没变，说明变在中间，当前对话整段重读。压缩也会换标识、却不改消息，所以要看压缩到哪里：比绑定里那一版压缩得更远时，只按那几样判断；打开会话会先把历史里的压缩位置换成现在的，归类之前仍拿打开前的比。标识不能拆开看，所以有两种认不出：同时又压缩了一次；变在中间以后又接着写了，原来的最后一条却在原处一字不差。后一种只显示多出来的几轮，另记一段，那之前的不能编辑，中间换掉的一轮仍记成在对话里。存过的各轮按位置算，对话至少有多长是知道的；比那还短，就是有几轮不在了，不论标识是否一样都整段重读：编辑重发撤回了几轮、历史却没有记下时，让出会话记下的正是缩短以后的标识。
- **读最后一条消息**：由 Product Control 在单独的一个线程上做（`src/product/control/shared_tail.zig`），下一条消息、对其他会话的观察都不等它；让出和编辑最多等约 1 秒，见下。一轮存好以后先不读，等 2 秒里没有新的一轮、也没有消息在排队再读，所以连着发时只读最后一版。有一直没读的一轮时最多等 30 秒；会话正在让出、已经放开、任务没打开，或正在退出时不等，立刻读。这两个时间用睡眠也算在内的时钟，醒来就到点。副本太大、马上要解除共享时不读。对方来要、又有没读的时，立刻开始读，读完或满约 1 秒就让出，不管读没读完。编辑一开始就要截短共享副本，和读用同一把锁：没开始的不读；正在读的最多等约 1 秒，之后照常编辑。编辑、重试和解除共享都不看读出来的结果。整个程序同时只读一个，各任务轮流；还没轮到的不排在后面，只在任务里等，又有新的一版就换成最新的，不妨碍这个任务的别的事。AgentCore 读的时候拿着文件锁，补写标题也要这把锁，等锁时还占着会话，所以同一个任务的这两件事不同时做：真正在读时先不写标题，正在写时不开始读，两件都只在主线程上开始，开始前先看另一件；退出时先收下已经读完的，仍在读的，标题留到下次启动再写。结果晚到时，只有绑定仍是当时的样子、之后没有编辑重发、没有重新采纳、也不在打开会话时才收，否则丢掉；已经让出、但还没有载入别处写的内容时可以收。可以比实际少，不能多：没读到、没来得及读或读到了没写进历史就崩溃时，最后一轮没有算进消息数，按下面采纳的规则认。

- **能不能写只有一个状态**：每个共享任务在内存里有一个状态（`src/product/task/sharing/machine.zig`），事件进去，新状态和要做的动作出来。执行进程里有这条会话的 Session 才能写；没有就是只读，重启后重新看。Product Control 照动作去做（`src/product/control/shared_tasks.zig`），结果再作为事件送回。
- Session 放开或意外失去后，任务已不在屏幕上、最近要求的观察已有结果、没有待告诉用户的原因、没有排队的消息或未保存的编辑、也不在打开或接手、没有待完成的解除共享事务时，回到不观察的关闭态；暂时不能关闭的，等这些事结束后再判断。观察看到、没看到或失败都算有结果；离屏后才答复的接手拒绝按已撤回处理。等着写的标题不阻止关闭。关闭前在途的读取即使任务马上重新上屏也不能把旧内容放回缓存，且不能延迟新一次读取；观察不能把关闭态重新打开。任务再次上屏或列表行可见时仍按既有规则观察。标题仍按既有优先级，经 AgentCore 检查占用后写入；没有共享任务要等待或观察时不保留定时器。
- **怎么打开**：没建成的用存好的编号新建；有 checkpoint 的先用它恢复，由 AgentCore 判断有没有别人写过；写过、没有 checkpoint，或历史已经知道版本不同，就从共享副本打开。都走 §4.6 的同一个恢复事务，只是恢复的来源由上面的状态指定；状态没有在打开时，共享任务不能开始恢复。被占用、正在交接和不认识的状态码都按“别人在用”处理：保持只读，不重试写。格式比自己新的一直只读。
- **先看到，再发送**：每次打开都带同步闸门。界面显示的那一版经 AgentCore 确认和磁盘一致，才算打开；在这之前磁盘上的对话不变，任务不开始新的 operation。新建的会话在第一轮结束时才写进磁盘，确认时磁盘上还没有它；这时不去读，按空对话采纳。确认连续 3 次不通过、读不出来、写不进去或超过 30 秒，就销毁 Session 放开会话，回到只读。历史提交结果未知时不计时，等读回。退出时还没确认的直接销毁。
- **采纳**：确认之后、发送之前，在一次历史提交里记下别处写的内容排在哪一轮之后，以及每一轮在不在共享副本里。是不是 MetaWork 自己的一轮，要位置和输入都对得上，并且记录过已存；对不上的按别处写的显示，不会漏掉。原处有人说过话、却看不出说的是什么时，那里照样算新一轮的开头，不并进前面 MetaWork 自己的一轮，也不认成 MetaWork 自己的。一轮里插入的消息在共享副本里各是单独一条用户消息，不算新一轮的开头：历史记着已被采纳、而且按采纳顺序逐条对得上的，仍属于插入它的那一轮；从第一条对不上或比不了的起（带引用、遮掉过凭据，或有一条不知道采纳没有），照样算新一轮的开头。MetaWork 最后一轮后面没有新的一轮，而上次写的是别人时，自己那一轮到哪里为止说不准：上次确认的消息数已经包含它的，不受影响；没有包含的，从它的提问之后（认得出插入的消息时，从最后那条之后）起都按别处写的显示。上次确认的消息数包含它、却没有最后一条消息的摘要时也一样，因为只重新生成最后一个回答不改变消息数；提问本身也比不了的，从提问起就算。内容标识和绑定里的完全相同时，什么都没有变，后面没有算进消息数的也是 MetaWork 自己的，不用这一条。中断的一轮留下的内容单独成段，和之后别处续写的分开。上次确认的最后一条消息变了，或 MetaWork 自己最后一轮问的那句话不在原处了，说明被回退过，以前记的段作废，当前对话整段显示。只看最后一条不够：换一句重说，回答可能一字不差。这两样都没变、后面也没有新内容，内容标识却不同时，全部读一遍，逐轮看自己的提问还在不在原处：都在就照旧，有一轮不在就按回退过处理。中间只有回答换了时看不出是哪一轮，不标记。那句话带引用、技能、附件或被遮掉的凭据时，历史里没有能比的原文；原处的话被 AgentCore 当成它自己加的提示时，也比不了；这两种只看最后一条。读不到原处那句时不归类，消息退回，历史不变。例外是上次写的就是 MetaWork 自己，而且剩下的每一轮都按位置和输入认得出：那是自己编辑重发时回退的，只是历史没记下；认得出的各轮不变，不在的标成已不在对话里，只有认不出的那一段另外显示。checkpoint 被 AgentCore 接受时，没有别人写过，不判断回退。
- **退回的消息**：打开没有成功、或消息写在别人的新内容之前时，排着的消息全部退回，原文保留，不自动发送。
- **编辑重发**：一轮之后有别处写的段，或它不在共享副本里，就不能编辑重发；最后一段之后的照常。没进对话的一轮（中断、没收下）还要看位置：它的位置或之后有别处写的内容，同样不能编辑，因为回退会把那些内容从共享副本里删掉。记成 MetaWork 自己中断留下的段也算：认不出是谁写的内容，归谁看共享副本记的最后写的人，而对话存好了、这个名字没存成时，记的还是上一个。界面上能不能编辑只是提示：别处写的内容要到打开会话、采纳之后才记下，真正回退之前按记下的位置再查一次，这时会话一直由 MetaWork 占着，别处写不进来。查出来不能编辑时不开新的一轮、不回退，改好的文字按退回的消息放回输入框。任务改成只在 MetaWork 以后，以前记的段仍在，只用来挡没进对话的那几轮，之后正常说完的不受影响。
- **谁去改共享副本**：改名、归档、删除由 Task 准备（`src/product/task/shared_changes.zig`），Product Control 在自己的工作线程上请 AgentCore 做，每个任务同时只有一件。结果回到主线程，只认还在等的那一件。左栏里没打开的任务，和打开着但还没有看出结果的任务，也可以发起，有没有被占用由 AgentCore 拿锁时判断；其他任务按状态给出的可用操作。
- **删除**：停下操作、放开 Session 之后，先把“正在删除”和当时的内容标识提交进历史，确认提交了才请 AgentCore 删共享副本，副本没了才删任务。只要有绑定就请求一次，不看有没有确认过副本里有对话。中途退出，下次启动按标记接着删。
  - 请求必须带内容标识：用户看过的那一版，没有就用绑定里上次确认的，再没有就用“从没存过”。启动接着删时只用绑定里的。所以没人看过的新内容不会被删；AgentCore 不支持比对时不发请求。
  - 会话被占用、正在交接、有新内容、工作目录不在了，或 AgentCore 说没删成：撤掉标记，任务回到原状并说明原因。有新内容时用户再删一次，就按刚才看到的那一版删。返回的标识和请求的一样，说明不同的是另一处的副本，重试没有用，要在 MetaCodes 里处理。
  - “没有这条会话”在共享目录读得到、位置没变时就算删成：用户要的就是它不在，不问是谁删的。否则，或者一直问不出结果，标记、任务和绑定都留着，等用户重试或下次启动。
- **归档**：先归档共享副本，成功后在一次历史提交里改任务和两边上次一致的标记。任务的工作目录不在时，AgentCore 找不到副本：只改任务自己的标记，两边上次一致的不动，目录回来、下次看到副本时按“MetaWork 改过”补写过去。没打开的任务不会被查看，所以每次启动后再主动补一次：在改共享副本的那条工作线程上做，一次只补一个任务，排在用户要做的改动后面，不挡启动和窗口；目录仍不在、会话被占用或没有结果时什么都不改也不提示，等下次启动或打开它。对方这期间接着写过也照样补，内容不动，对方可以再取消归档；对方也归档了就只记下一致；两边还没有一致过、副本又已经有了的，分不清谁改过，不归档并说明原因。有 Session 时先放开它。中途退出时副本已改、任务没改，下次看到副本时按“对方改过”补上。两边第一次一致之前，以任务自己的标记去比较。
- **标题**：先改任务，和上次一致的标题不同就是还没写到副本，能写时再写；会话开着、任务空闲时又回忙，隔 10 秒再问；自动标题定下来之后才写。副本保存的标题更短，超出的按字符截断后再比较。只有对方改过就跟随对方，两边都改过用 MetaWork 的。AgentCore 从第一句话猜的标题不算谁改的，MetaWork 从第一条消息截出来的临时标题也不算，还没有标题时同样。两边还没有一致过时，看各自是谁起的：用户在 MetaWork 起的，一律用 MetaWork 的；模型起的，对方是用户起的就跟随对方，对方是模型起的仍用 MetaWork 的；临时的或没有标题，对方起过名字就跟随对方。Task 记着标题是不是用户起的（`title_by_user`），改名时记为是，自动标题和跟随对方时记为不是。旧版本留下的标题不知道是谁起的，按用户起的算，因为用户起的名字不能丢；和临时标题一样的仍按临时标题算。写进副本之前，执行进程先看一眼副本现在的标题，按同一条规则该让的就不写，把对方的拿过来；每次重试都重新看。会话由 MetaWork 开着时没有别人能写；没开着时，看完到写下之间还有几毫秒，对方正好在这时改名会被盖掉，AgentCore 的改名接口不能带条件，补不上。退出时，会话还开着、用户或模型起的标题还没写到副本的，放开之前补写一次；写不进去就等下次启动，不推迟退出。临时标题和空标题退出时不补写，下次启动看过对方以后再写。重启后，临时标题要等看过对方有没有起名字，才写到副本。补写标题时 AgentCore 把会话当作有人占着，等着打开会话的消息先等它写完，通常只有几毫秒；最多等 5 秒，到时照常去打开，打不开就按有人占着退回消息。归档和删除不让消息等。自己的改名、归档或删除进行中，或在查看期间有过，那次查看的结果整个不用：占着会话的可能就是 MetaWork 自己，标题和归档标记也可能是改动之前的。改动一结束，不论结果，马上再看一次；已经在打开会话时不用看：会话打开以后、确认之前，占着它再问一次最后是谁写的，据此分清哪些是自己写的。问不出来就用上一次看到的，照常打开。
- **对方删了会话**：任务不自动删。只有 AgentCore 明确说它被删了，用户才可以把它留作只在 MetaWork 的任务，或连任务一起删；副本太大、谁都打不开时也可以留作只在 MetaWork 的任务（见上）。其余不在的情况，包括目录出问题，只提供重试，也不能解除绑定。

按[数据存储规范](data-storage.md#8-新增一份数据之前)的六个问题：绑定和别处内容的位置归 Task，属于用户内容，和任务历史存在同一个数据库，由历史迁移 42 加入；随任务历史一起损坏、一起恢复；随任务一起删。共享副本的文件归 AgentCore，MetaWork 只通过 AgentCore 删除，启动补删不碰它。

**观察别处的会话。** 只观察用户看得见的共享 Task。所有查询都在一条专用线程上依次进行，经执行链路调用 AgentCore，不占窗口主线程；这条线程和它的定时器在第一次需要时才启动，没有共享任务时都不存在。

- 占用探测的间隔：正在显示的 2 秒，MetaWork 在后台时 10 秒，正在请对方让出时 0.5 秒，列表里看得见的 5 秒（同一工作目录合成一次）。结果超过 5 秒没有更新就不再相信，发送和接手保持禁用，界面显示“检查中”；MetaWork 在后台时，这行字到 15 秒才显示，能不能操作仍按 5 秒算。打开被拒、还没有再看过时也显示“检查中”，任务列表不标有人在用，归档和删除被拒也不说正在别处使用。回到前台马上再查，并按 5 秒重新判断。
- 只有探测到内容变了才读正文，并且从已显示的最后一条读起、先核对这一条没有变。同一次读取的各页必须属于同一个版本，否则从头重读。读取占用的时间不超过总时间的十分之一。
- 结果回到主线程后，先确认 Task 还在、会话没换，再送进状态机。别处写的正文只在内存里，每个 Task 最多 4 MiB，离开 Task 就释放，不写入历史。
- 历史记下的段（采纳过的内容）只有起止位置。Task 显示时按位置从共享副本读回正文，重启后也一样；读回时核对上次确认的最后一条消息还在原处，不在就说明被回退过，这些位置不再可信，不显示正文。刚采纳的内容沿用已经读到的正文，直到整份读回。读不到时界面写明这一段无法显示，10 秒后再试；被回退的不再重试。读回的正文同样最多 4 MiB，超出时先放弃最早的。
- 只有 AgentCore 明确说会话已被删除，才算被删除。共享目录读不到、换了位置，或找不到会话而没有删除记录，都按共享目录有问题处理：不解除绑定，也不删除任何内容。

## 5. `.skill` 交换 artifact

`.skill` 是 MetaWork 对外可交换的 ZIP envelope。规范 archive root 必须直接包含精确大小写的 `SKILL.md` 及同一 Skill 的相对资源；本地目录和 ZIP-compatible 安装包导入只允许所选根本身或唯一的一层 wrapper directory 成为候选 Skill root。排除平台 metadata 后，整个候选只允许一个精确 `SKILL.md`；多个定义（包括嵌套示例）、多个候选根、更深 wrapper 或缺少 root 均失败。预览与提交共用根解析规则，提交仍重新检查源摘要，不把预览当作可绕过源变化检查的安装快照。

带 UTF-8 标记的 ZIP 条目名始终按 UTF-8 严格解码。整包只用无标记且含非 ASCII 字节的条目名判断其余名称的编码。若这些名称全部是合法 UTF-8，且各自的创建方均非 FAT、NTFS 或 VFAT（`version made by` 高字节分别为 0、11、14），则按 UTF-8 读取。否则，Windows 按系统 OEM 代码页严格解码包内全部无标记名称，转换失败则拒绝；macOS 直接拒绝该包。纯 ASCII 名称不参与判定，因此只含 ASCII 名称的 DOS 包也能跨平台导入。

解码后将反斜杠统一为 `/`，预检和解包使用同一相对路径。非 Unix 创建方写入的条目，若名称以 `/` 结尾、展开大小为零且外部属性为零，按目录解包。目录位已设置的条目仍须以分隔符结尾。

导入必须在目标 root 之外 materialize 为 staged tree，并拒绝 absolute、drive/UNC、空、`.`、`..`、NUL、无效 UTF-8 路径、重复归一化、Windows 保留名和尾随点/空格路径；symlink、hardlink、device、socket、FIFO 与其他特殊 entry 一律拒绝。Importer 只读取或复制 regular bytes，不执行脚本、不解析远程链接、不访问网络。

稳定资源上限为：

- 最多 512 个 regular files；
- 解压总量最多 64 MiB；
- 单文件最多 16 MiB；
- UTF-8 相对路径最多 512 bytes；
- 单 path component 最多 128 UTF-8 bytes；
- `.skill` 压缩输入最多 32 MiB。

目录与归档从候选中排除 `.git`、`__MACOSX`、`.DS_Store`、`Thumbs.db` 和 AppleDouble `._*` metadata。排除不豁免原始归档的路径、entry 类型、重复路径、压缩方式和输入/展开容量校验，不授予 metadata 中的链接或特殊文件任何访问能力。

export 服从同一文件、定义唯一性和路径边界，使用稳定相对路径顺序，不包含绝对路径、provenance store、credential 或上述 metadata。非 ASCII 条目名使用 UTF-8，并在 ZIP local header 和 central header 中设置 bit 11。成功导出的 `.skill` 必须能通过同一 importer 的机械检查，输出大小包含 ZIP header 和目录开销，超过压缩输入上限明确失败，不能只按展开总量判断。具体 ZIP library、staging 目录、hash 实现和文件事务 helper 由代码与测试拥有；上述 envelope、拒绝规则和容量属于稳定 artifact 合同。
