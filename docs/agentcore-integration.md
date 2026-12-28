# MetaWork AgentCore 集成契约

本文定义 MetaWork Agent 执行边界与 Metask AgentCore 之间的规范合同。Agent 与 Product 并列，Application 管理其生命周期，Product Control 直接消费其公共执行表面。顶层模块与故障域见 [高层架构](architecture.md)，Product owner 及其与 Agent 的协作见 [Product 架构](product-architecture.md)，Bridge transport 见 [Renderer Bridge 合同](renderer-bridge-contract.md)，ABI 接受边界见 [AgentCore ABI v1 合同](agentcore-abi-v1.md)。

## 1. 集成原则

1. Metask AgentCore bundle SDK 是 AgentCore canonical typed protocol 的唯一来源；
2. MetaWork 不解析 AgentCore Run 的 Provider SSE；独立 Agent-owned Completion 的封闭 codec 不属于 AgentCore 集成协议；
3. MetaWork 不建立平行的 事件体系；
4. MetaWork 正式 Agent module 只使用 bundle typed SDK 和 binary ABI；
5. AgentCore/tool callback 不直接调用 WebView；
6. MetaWork 只补充产品路由、生命周期、所有权、传输 envelope 和安全校验；
7. Agent 统一拥有固定 built-in 和 Host Tool 集合，工具声明不随登录、模型选择或 Run readiness 变化；
8. 当前 UI request 是同步调用，不伪装成 async suspend/resume；
9. 进程模型变化不得改变 Renderer 看到的产品边界。

Goal/Team 不属于当前产品能力：Runtime 禁用 teams，Session 不传 team，不调度 Goal continuation，并在 Agent 消费边界拒绝 `goal_updated`；operation 中出现不合法的 `goal_conflict` 按合同失败处理。

## 2. 依赖与产品消费

官方发布源、版本锁定、安装及升级验收统一见 [AgentCore ABI v1 合同](agentcore-abi-v1.md)。Agent 只消费官方 SDK；候选 probe 用于验证依赖，不进入正式 Host target，也不承担产品状态映射。SDK 能力的存在不自动开放 MetaWork 产品入口。`RuntimeConfigV1.preview` 固定为 0：MetaWork 不开放 preview 能力（`ExecuteCode`、新增代码注释检查），`enable_teams` 同样为 0。

公开 observation 的消费边界如下；“持久化”均指 Product Task 派生事实，不保存 raw CoreEvent：

| CoreEvent                  | Product Task 消费                                                                                                                                                      | 持久化边界                                                                         |
| -------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ---------------------------------------------------------------------------------- |
| `output_segment_begin/end` | 消费 Agent 已校验的 segment，驱动产品 group 定性                                                                                                                           | 保存 final/partial 分类与安全 assistant 正文起点                                   |
| `text_chunk`               | 写入 open segment，或作为独立段外过程内容保留                                                                                                                                                  | 已闭合可见 group 进入既有 assistant history                                        |
| `thinking_chunk`           | 在有效模型活动范围内更新最近已知 thinking，不改变 Core phase                                                                                                           | 按 Run 过程合同有界保存脱敏文本                                                              |
| `stream_done`              | 清除本次 Provider stream 的模型活动观察，不作为 Run 收尾或完成信号                                                                                                     | 不持久化                                                                           |
| `retry_notice`             | 只补充当前 typed retry phase 的 attempt/max/delay；离开该 phase 或进入新 turn 后清除                                                                                   | 不持久化                                                                           |
| `tool_start`               | 建立/更新工具调用尝试 record，不证明已 dispatch，不覆盖可信 Core phase                                                                                                 | durable boundary，随所在的那一遍消费提交                                           |
| `tool_progress`            | 按 tool identity 更新进度                                                                                                                                              | 随 Run history 保存                                                                |
| `tool_result`              | 完成 Tool record 与 file reference 投影                                                                                                                                | durable boundary，随所在的那一遍消费提交                                           |
| `file_changes`             | Agent typed decode 后由 Product 显式消费；Agent 保留每条 kind/status/locator/bytes/diff/depth 与 event-level overflow/lost，Product 建立 Run-owned bounded observation | 只接纳 applied/partial，全部 agent depth 同等归属当前 Run；不从 Tool/Bash/Git 反推 |
| `run_state`                | 受 transition sequence 保护的阶段与开放工具调用集合，是 active Current activity 的阶段来源                                                                             | phase observation 不持久化                                                         |
| `progress`                 | 通用 turn/tool 通知；也会在模型请求前发出，不改变 Current activity、在途 Tool 数量或发布 revision                                                                      | 不持久化                                                                           |
| `usage`                    | checked delta 累计                                                                                                                                                     | 随 Run history 保存                                                                |
| `context_warning`          | 更新当前 attached Conversation 的 context pressure，并把已有用量读数的占用改为事件给出的大小                                                                           | 不持久化，不跨 attachment                                                          |
| `auto_compact`             | 清除 pressure、在所属 Run 上记下压缩过，并把已有用量读数改为压缩后的大小；事件没有测得大小时丢弃读数。`cause` 只进日志                                                       | 压缩过的标记随 Run history 保存；读数不跨 attachment                                      |
| `permission_provenance`    | 更新 Run/UI permission summary；MCP 调用另按 `tool_call_id` 把连接器给工具起的原名记到该次调用的 Tool record，事件先于 `tool_start` 到达时有界暂存                                      | 随对应 UI history 保存；工具原名随 Run history 保存                                |
| `prompt_manifest`          | Agent 使用官方 typed decoder 校验并有界消费；Product 显式忽略，不改变 Task/Run 状态                                                                                    | 不持久化、不投影                                                                   |

unknown observation 继续走官方 unknown 分支并被忽略，不由 MetaWork 猜测其 payload；有没有 Run 都一样，不结束 Run，也不 poison Session。`notification` 和每一种 unknown observation 在一个 Session 里各记一次日志 `agent.observation_dropped`，只记种类，不记内容。

Session 建立和恢复时，`SessionCallbacksV1.flags` 只打开 `CALLBACK_FLAG_EXTENDED_EVENTS`，为的是取得 `environment_fault`；`diag_*` 仍关闭，也不调用 `poll_events`。打开后，扩展 observation 一律在 callback 内被接受，不进入产品事件泵、不跨执行链路，也不投影：

- `environment_fault`：Agent 校验 `tool`、`code`、`detail` 的 UTF-8，把本 Run count 最大的一条以 `tool`、`code`、`count`、`limit` 记入 `TerminalResult.environment_fault`（`tool`、`code` 各截到 64 字节）。`detail` 含本地路径，不保留。
- `stream_begin`、`set_current_tool`、`clear_current_tool`、`ui_request_pending`、`ui_request_resolved`、`policy_decision`、`context_projection`、`config_changed`、`session_lifecycle`、`agent_lifecycle`、`tasks_changed`、`session_title_updated`：校验后丢弃。拒绝其中任何一条都会结束 Run 并 poison Session。不受 flag 控制的 `notification` 同样校验后丢弃：Core 在 Run 内的自动压缩做不出摘要、改为不带摘要丢掉旧消息时会发它，不显示给用户。
- 改审批模式时 Core 以空 `RunContext` 发 `config_changed`，空闲 Session 和运行中的切换都是如此。空 `RunContext` 的 callback 只接受这几条列出的、会被丢弃的 observation 和 unknown observation，不取 Session lock（调用方可能正持有它）；其他空 `RunContext` callback 仍按身份违约处理。
- `goal_updated` 不属扩展 observation；Goal 未开放，收到仍为 fatal。

### 与 MetaCodes 共用的会话目录

MetaWork 与 MetaCodes 共用会话时，两边读写同一个目录。

- **没有能用的共享目录时**，执行进程收不到这个目录；Runtime 设置、固定权限规则和 checkpoint 里的授权都和没有这项能力时相同。
- **谁决定**：由窗口进程决定，结论包括目录和禁止写入它的规则路径，用 `--sessions-root=` 和一到两个 `--sessions-closed=` 原样交给执行进程。执行进程不另行推导：把目录的真实位置设为 `RuntimeSettingsV1.sessions_dir`，也就是最后一条规则所指的地方，路上的链接都已解开；`writer_product` 设为 `metawork`，并按这些规则禁止内置 Write/Edit 写入，写到这个目录的命令交给窗口判断（[安全边界](architecture.md#6-安全边界)）。结论定下来以后，执行进程重启拿到的还是它。
- **两边必须一致**：下面几种情况执行进程拒绝启动，不自行改成不共享：两种参数没有成套出现、目录的真实位置和窗口看到的不同、下发的规则盖不住这个目录。它在链路上说明原因后退出，窗口记 `execution.start_refused`，并暂停自动启动，直到用户要求重新启动。
- **不挡窗口**：查磁盘在单独的线程上做，从窗口启动算起有总时限。到时还没有结果，先按不共享处理，不共享的任务照常使用，已经共享的任务只能看。
- **结果晚到**：晚到的结果可以用，但已经启动的执行进程没有这个目录和它的规则，不能中途补给它。窗口在旁边另起一个带着目录和规则的执行进程，等它确认接受，再用它换掉原来的。条件是原来的进程里没有任何 Session、没有正在进行的调用；判断和替换是同一把锁里的一步，这期间要打开的 Session 等新进程接手后在新进程里打开。替换的同时，新任务要不要共享、窗口观察哪个目录、以后的执行进程按什么启动一起改变，在那之前都和没有结果时一样。每次运行最多换一次。已经有 Session 打开、新进程起不来或不接受时不换，按没有结果继续，并请用户重开 MetaWork；Session 都关掉以后可以再换。晚到的结果是不能共享时，直接采用，不换进程。
- **判断不了就不共享**：路径上有一段是指向不存在位置的链接，或系统没有明确回答某一段在不在，都不当作“目录还没建”，按不能共享处理。
- **目录还没建过**：目录由 AgentCore 在建第一条会话时创建，MetaWork 不建。观察时目录确实不存在、它上面最近的一级目录读得到，而且历史里没有它用过的痕迹，就按“还没建过”处理，可以发送。用过的痕迹是：这个任务有过任何一轮，不管存没存成；或者有任务在同一个目录存过共享副本。这时目录是没了，不是还没建，不能在原处另建一个。链接断开或系统说不清时也一样。消息可能抢在第一次观察之前发出，所以第一次保存一条会话之前，执行进程用同样的条件再查一次，不满足就不建。
- **用过的目录不在了**（例如它在外接磁盘上，磁盘没有接）：
  - 跑过或存过的任务按目录不可用处理，消息退回，等目录回来再继续。
  - 从没跑过的任务没有东西会丢，可以发送：发出第一条消息时改为不共享，消息照常进行。建会话之前就失败、退回输入框的消息不算一轮，内核没收下的消息（单条太长等，`InputRefusal`）也不算。
  - 设置页说明新任务为什么没有共享。目录回来以后，再新建的任务照常共享，不用重启；已经改为不共享的不补。
- **只认一个路径**：窗口观察目录、绑定里记的位置、执行进程查目录在不在、AgentCore 实际使用的，都是解开链接后的真实位置。给出的写法只用来核对它现在还通向哪里，以及写进禁止写入的规则。
- **目录搬走、原处留了链接**：绑定里存的是当时的真实位置，不改写。它现在通向正在用的目录，就是同一处，照常使用；通向别处才算换了位置，任务只读。写法相同就是同一处，写法不同要看磁盘，由 `saved_change.sameDirectory` 一处判断，不在主线程上做。打开会话时写法不同、又还没有观察过的，先等一次观察；10 秒没有结论，消息退回，按目录不可用说明。
- **位置**：`METASK_HOME` 有值时是 `$METASK_HOME/sessions`，否则是 `<用户主目录>/.metask/sessions`。开发和自动化构建用自己数据目录里的 `agentcore/shared-sessions`，不写用户的会话：自动化构建从不看 `METASK_HOME`；开发构建只有在 `METAWORK_DEV_METASK_HOME` 和 `METASK_HOME` 相同时才用它，只从终端继承来 `METASK_HOME` 的不用。要和 MetaCodes 一起试时设 `METAWORK_DEV_METASK_HOME`，`npm run dev` 按它设好 `METASK_HOME`；直接运行开发构建时两个都要设。
- **会话**：共享任务新建 Session 时 `persist_transcript` 为 1，`new_session_id` 是历史库里已经存下的编号；没有把这个目录交给 Runtime 时拒绝这样打开，不让 AgentCore 按环境变量另选目录。这种 Session 接受 Run 和压缩报告“已写入”或“写入失败”，写入失败不改变操作自己的结果；“已写入”可以带错误码，表示对话已经存下、只有标题等信息还没更新，按已写入处理，错误码只进日志；其他 Session 收到这两种报告仍是违约。它的 checkpoint 用 `export_state` 导出，内容标识和消息数随结果交给 Product；共享副本到 48 MiB、而且 `describe` 说最后一次写入成功时改用 `export_checkpoint`，结果里标明副本已经太大，之后的处理见 [Product 架构](product-architecture.md#410-共享会话)。副本多大取自内容标识开头的字节数，不读文件；这是唯一拆开看内容标识的地方，认不出格式时当作没有到线；导不出、但 Session 还能用时，在同一个空闲期用 `describe` 取这两样，随失败的结果交出。这两样来自 AgentCore 的内存，这个空闲期里不读共享副本的文件。最后一条消息由 Product Control 之后另外用 `read_messages` 读，不占 Session：AgentCore 为它读整个文件，可能要等文件锁，中途打断不了，磁盘不响应时不会返回。读的时候，下一轮、压缩和让出照常进行。从共享会话打开的 Session，AgentCore 不知道 Task 以前的 Run 和压缩，编号从 0 计：导出时它报 0，只代表打开之前的最后一次；打开之后的必须逐个对上，报了别的编号又对不上的仍是违约。checkpoint 的记录同时存下它自己报的编号，恢复时必须和当初完全一样，不管这个 Task 那时是否还共享；两边编号不同时还要核对消息数，对不上按 checkpoint 不能用处理：共享会话的 checkpoint 有全部消息，数目必须相同；不再共享以后导出的只留压缩后的内容，不能比记录的多。打开共享会话时不顺带导出 checkpoint，下一轮结束后再导。任务一侧的规则见 [Product 架构](product-architecture.md#410-共享会话)。
- **清理**：删除任务和启动时的清理（[Product 架构](product-architecture.md#45-checkpoint-transaction)）只删 MetaWork 自己存放长输出的目录，不碰共享会话目录，包括隔离用的那一个：里面的会话 MetaWork 的任务历史不一定认得。
- **接回之前先问有没有被删**：用检查点接着一条已保存的会话，或用存下的编号新建会话之前，执行进程先用 `session_occupancy` 问这一条。`deleted` 为 true 就不打开，按“已在别处删除”处理；问不到也不打开，稍后再试。没有内容标识的检查点会让 AgentCore 清掉删除标记，把整份对话写回来，新建同一个编号也会清掉标记，所以由 Host 挡住。接着已保存的会话时，如果会话不在、又没有说被删，也不打开，不会重新建一条。
- **改名、归档和删除**：没有在这个 Runtime 里打开的会话用 `transcript` 的 `rename_session`、`set_archived`、`delete_session`；打开着的只能改名，用 `session_control->rename_session`。`delete_session` 一定带 `expected_content_id`，并且只发给修订号 38 及以上的 AgentCore：更早的不认识这个字段，会直接删。`content_changed` 和 `session_open` 是同一个状态码，按返回 JSON 的 `error` 区分。AgentCore 对“没有这条会话”和“目录读不到”的回答相同，所以调用前和得到这个回答后，执行进程都要确认目录读得到、并且是绑定记录里的那一个；没有交给 AgentCore 共享目录时不调用。
- **和 AgentCore 一致**：两边必须得到同一个目录，所以目录由 AgentCore 给出，Host 不自己推算。窗口进程在上面那条单独的线程上调用 `runtime->describe_directories`，取 `shared_sessions_root`；这次调用不需要 Runtime，也不建任何文件，窗口进程里仍然没有 AgentCore Runtime。AgentCore 说不出时，Host 按上面“位置”的规则推算一个，只用来拦住读取，不当作共享目录使用。Host 自己只看 `METASK_HOME` 有没有值，用来决定开发和自动化构建要不要用隔离目录；AgentCore 给出的来源和这一点对不上时，按不共享处理。AgentCore 会用、但 Host 交不过去的值（macOS 上不是 UTF-8 的路径、相对路径的主目录）同样不共享，不退回默认位置。

下面任何一种情况都不共享，其余功能照常，并给出原因：

- AgentCore 给不出目录（没有主目录等），或路径不是绝对路径、不是 UTF-8、过长，包括放不进执行进程的启动参数；
- 下发的写保护规则盖不住这个目录或它的真实位置，包括整套规则放不下的时候；
- 不在本机磁盘上（Windows 的网络共享和映射盘，macOS 上没有标成本地的卷），或系统说不清在哪里；
- 和 MetaWork 的数据目录或安装目录相同，或互相包含，按链接解析后的真实位置比较。只有程序给自己选的隔离目录可以在数据目录里；`METASK_HOME` 指到同一个位置也不行。

`.metask` 本身是链接时照常使用。不共享时，设置页一定说明原因和所要的路径，用户能做同一件事的几种原因合成一句；日志按上面的原因分开记，不记路径。

目录能不能用，和新任务要不要共享，是两件事：

- **目录能用**时，目录和写保护规则一律交给执行进程。已经共享的任务照常打开、续聊、接手，不搬走，不受下面这条影响。
- **新任务**默认共享，用户可以在设置里关掉。没有关掉时，只有 AgentCore 给出证据，说明 MetaCodes 用的不是这个目录时才不共享：`metacodes_sessions_in_use` 是 `fallback`（共享目录写不进去，已退回旧目录），或是 `confirmed`、`unverified` 但指向另一个目录（用户另设了 `METACODES_SESSIONS_DIR` 或 `METACODES_HOME`）。同一个位置的不同写法不算另一个目录。
- `unknown`、没有这个字段、没装或没运行过 MetaCodes，都不算证据，新任务照常共享。
- 结论连同原因和 MetaCodes 实际使用的目录一起给出，本次运行期间不变。去掉那项设置并重启后，新建的任务才共享；这期间建的任务不会补上。隔离目录不看这一条。

两边各自按启动时的环境变量定目录。只在某个终端里设过的变量，从桌面启动的 MetaWork 看不到，所以给用户的原因只能说“从 MetaWork 这里看到的是”，不能说成确定的事实。

### 持有和让出共享会话

执行进程里有一条共享会话的 Session，MetaWork 就持有它，别的产品只能看。持有期间按下面的规则让出；不共享的 Task 不走这里的任何一步，没有定时器、线程和新增调用。

- **应答**：Session 一打开就调一次 `handoff` 的 `poll`，不等内容确认完，别的产品才看得到这条会话可以接手。之后每秒一次，持有的共享会话都问，一次链路调用带回全部结果；已经在让出的不问。AgentCore 正在运行、压缩或内容还没确认时自己拒绝请求。它空闲而 MetaWork 忙时会接受请求，例如内容已确认但历史还没记下、消息还没轮到、checkpoint 还在存，这时 MetaWork 立即回绝并给出原因，不让对方等到超时。能让、但刚存好的一轮还没有读过最后一条消息时，先读再让，最多推后一次询问（约 1 秒）。`poll` 和 `decline` 不占用 Session 的单操作通道。
- **线程**：`handoff` 可能等锁或写盘，只在 Product Control 专用的一个线程上调，结果回到主线程处理。线程和定时器在有 Task 持有共享会话时才存在。
- **什么时候让出**：对方请求；空闲满 2 分钟；同时打开的会话满了，要腾名额；换模型要重建 Session；归档等已经要求的关闭；共享副本太大；退出。有排队的消息、checkpoint 还在存等情况下不让，回复原因。checkpoint 存不成（例如对话太长）不算忙：能不能让出由 `prepare_yield` 决定，AgentCore 只在共享副本里已有全部内容时才让出，写不进去就拒绝，并告诉对方 `share_copy_unsaved`，Task 继续持有。归档也按这一条。
- **怎么让出**：先 `prepare_yield`，就绪后走原有的关闭流程。从决定让出起，Task 不接纳新的工作。每次只问一次：被拒时，腾名额换一个 Task，换模型按没能开始处理，已经要求的关闭照常进行，由 AgentCore 在销毁时再补写一次。关闭失败而 Session 还能用时调 `abort_yield`，Task 继续持有。
- **状态码 37**：Session 准备让出后，AgentCore 拒绝除导出、描述、轮询和收回之外的调用。这只表示这一次调用没有做，按忙处理，不 poison Session。
- **退出**：在最后一份 checkpoint 存完之后、任务历史最后一次写入之前，让出全部共享会话，最多用 3 秒。最后一轮写不进共享目录时，记日志并在历史里标出这一轮，然后照常退出。还在同步中的 Session 不让出，随执行进程关闭；还没入库的同步结果丢掉，下次按没接上处理。还在等对方让出时，先撤回请求。这些调用要等共享目录所在的磁盘，中途打断不了：Run 和压缩等到结束为止，不设上限，它们做过的事要存下来；之后，包括只剩会话还在打开时，最多再等 6 秒，到时结束执行进程，它自己另有最多 5 秒宽限。还没读完的最后一条消息排在最后等，在让出全部会话之后、历史最后一次写入之前，用的是同一个 6 秒。没有回来的调用都按失败返回，窗口照常关闭；正在切换的审批模式这时可能没切成，仍是原来的。

### MetaWork module boundary

- `src/agent.zig` 是 Agent 执行层的 named module root；
- `src/agent/` 直接消费唯一 `metask_agentcore` module，不得 import Product Control、Bridge 或 `metawork_app`；
- Application 不直接 discover AgentCore ABI；`agent.Runtime.init()` 在 Agent 边界内完成 bundle SDK discovery，raw function-table injection 只保留给隔离测试；
- Product Task 只通过 `product/task/agent_session.zig` 的线性 `Binding`/`Access` 协调 `metawork_agent` Session/Run，并消费 SDK-validated `OwnedCoreEvent`/UI types；组合层不保存裸 Session 或 restore route，这不是复制一套 `AgentEvent`/UI schema；
- Bridge DTO 使用 Bridge-owned transport enum，由 Bridge 解码为 Product Control-owned `UiResponse`；Product Control 调用 Agent 的 validated response type，只有 Agent 内部把它映射为 SDK `UiResponse`，任何边界都不返回 SDK enum、owner 或 handle；
- Product Task 的 `RuntimeAttachment` 只持有 `agent_session.Binding`：Agent Runtime 始终拥有真实 Session allocation/slot，Task 拥有唯一使用与归还责任。每个 Run/Compact worker 或同步观察以 `Access` 调用 Agent 公共 API，`Access` 只覆盖实际 Session 操作区间、复用 Session `active_refs` 并 exactly-once 释放；开始关闭后 Binding 被线性移入 close-worker 独占槽，主线程只保留 immutable route id 供已入队 event drain，且只在 join 后读取关闭结果、恢复 owner 或记录 Runtime shutdown relinquish；组合层不得读取或操作 Session internals、AgentCore handle 或 callback state；
- Agent 不解析或查询 Account 当前状态；Account/Application/Product Control 先解析并在受控生命周期内转移 execution-scoped `ExecutionConfig`，Agent 只消费该已解析配置创建或重绑定 Session；
- `src/main.zig` 只进入 `metawork_app`，不能绕过 Application 组装低层模块；
- Executor、queue 与 workers 归 Product Control 独占，Agent Runtime 不接收 Scheduler capability。持久 Scheduled Task 的 recurrence、触发游标、wall clock、timer、恢复和 occurrence admission 同样只归 Product Control；Application 只注入 store/timer/notification/tray 平台能力。到期后必须先创建真实 Task，再由同一 Executor 进入 Agent Run。Agent active Run 只保留 first-writer-wins `TerminationSignal`，并通过 immutable `TerminalResult` 向 Product Control 提交 terminal facts；Session snapshot 不保存 Schedule 或 occurrence 历史结果。

## 3. 执行与恢复边界

SDK 定义 callback 的 borrowed identity/bytes、typed request/response、status/result、catalog 和 checkpoint。MetaWork 验证当前 Session/Run 归属并按本节管理执行及恢复；产品能力范围见[产品需求](requirements.md)。

MetaWork 不调用 `UiBackend.poll()` 注入输入。Agent 对已开始的普通 Run 提供 typed `RunControlLease.submitInput`；generation、输入窗口与提交调用登记由同一 Session lock 校验，SDK 在锁外调用。只有 validated Core starting observation 才开放输入；关闭窗口与登记同锁，Run 收尾须等待已登记提交、callback 和 abort 静止后才能进行 checkpoint 或下一次 Core 操作。lease 只保证对象存活，不代替调用静止屏障。输入关联只保存有界 identity、receipt 与采纳事实，不保存稍后投递的文本。

提交仅在 OK 时读取并验证 receipt，官方定义的拒绝不改变或污染当前 Run；其他 status、无效 diagnostic 或不一致 receipt 按合同失败收口。`input_adopted` 必须匹配已登记 identity、严格递增 sequence 与非零 turn，可早于提交回执；所有已定义 Run 返回状态的 `input_accepted_count / input_adopted_count` 均须对账，已采纳输入必须是已接受输入的前缀，没有可信终态计数时不推断未采纳。Product 的输入交互及后续 Run 准入由 Product 合同定义，Agent 不调度后续 Run；停止沿已有 abort 路径。

独立 Completion 的 Provider codec、probe 与取消合同见 [Completion 架构](completion-architecture.md)。

`agent/mcp/connector.zig` 已建立 Host transport capability 到官方 `McpConnectorV1` 的唯一映射；每个 `McpServerV1` 携带由 Product Control canonical runtime descriptor 计算的非零、非 secret `configuration_fingerprint`。Runtime 线性接收完整 server descriptors、持有 adapters，并通过 `McpApi.applyConfiguration` 应用完整 replacement：Host 串行化 apply/refresh，使用非零 desired revision 并验证 typed report 的 disposition、desired/active revision 与 reserved fields；只有 APPLIED 转移 replacement ownership、交换当前 Servers owner 并更新 registry generation，SUPERSEDED 或 REJECTED 不得取得该 ownership；配置列表持有成员引用，未变化成员共享同一稳定 adapter/transport；旧列表可以在成员仍被其他列表持有时释放自己的引用；退役列表逐次释放，每次引用变化后重新判断下一列表，只有最后一个 Host 引用且 AgentCore retain 与 active connection 均静止时才释放具体成员。最后仍被 Core 使用的旧版本由有界 retired 集合持有，最迟在 Agent Runtime 销毁后统一释放。报告不可信时保留可能已接管的候选资源、停止后续 MCP apply/refresh，并明确区分未知接管与未发布失败。Product Control 在每轮 Run 准入时、Session 空闲期间，经 `SessionPort.updateMcpSelection`（官方 `McpApi.updateSelection`，执行链路方法 `update_mcp_selection`）把既有 Session 的 MCP selection 整体替换为此刻新 Task 的 selection；成员（用户配置）未变化时不调用；只是可用性变化不调用。出现新的可用工具（包括别的服务恢复）时仍会替换，暂时缺席的成员随之失去会话授权；要等 Core 能在替换时带上缺席的服务才能避免。Core 按当前目录逐项校验，任一选择器无法解析即原子拒绝，并保留原 selection 与会话授权；被移除工具的会话级允许和拒绝随替换失效，重新加入后不恢复；只增加工具不影响已有授权。Agent 只接受当前 generation 的 selection，MCP 刷新或 apply 在途时返回 `McpRefreshInProgress`。Agent 不拥有 Desired Registry、Runtime Manifest、mutation transaction 或 Task admission。真实 MCP tool execution继续走既有 AgentCore Run；Renderer 不解码 AgentCore schema。 connector 在 `actual` 连接上向 AgentCore 返回 `MCP_EXCHANGE_FATAL`（包括 transport 判死和 connector 自身对空正文、超限与 sink 失败的转换）时，经 transport 的 `connection_lost` 通知每条连接报告一次，跨执行链路以 `mcp_connection_lost` 回调传递；探测连接和 notify 失败不报告，恢复由 Product 按 [MCP authority](product-architecture.md#25-mcp-authority) 处理。当前锁定合同的 `request_tool_stream` 是唯一 MCP `tools/call` callback；Host 把完整 response 从 byte zero 写入 borrowed sink，sink、取消、上限或 secret 校验失败均 fail closed。 Application 的额外配置 deadline 只作用于尚未接管的 candidate connector；APPLIED 即解除，不能通过 `purpose=actual` 区分共享成员的管理和 Session 流量。Agent 从官方 `request_tool_stream` 映射独立的 Host tool route；连接和目录管理回调按 Product 定义的有效管理 timeout 执行，官方工具执行回调原样传递请求 timeout，具体预算、维护与 TTL 合同见 [Product MCP authority](product-architecture.md#25-mcp-authority)。Application 不解析 MCP JSON 或新增取消 ABI。单步预算耗尽必须等待正式 SDK 结果和资源静止，不能本地超时后丢弃仍在途的 apply。Session Host config 显式使用 ephemeral active-Run journal；durable journal 与 process-plugin/Host stream-tool authority当前均未开放。

Agent 复制官方 MCP catalog 的 `fresh` 与 `ttl_remaining_ms`，供宿主判断何时刷新。TTL 到期时，Core 将目录标记为过期。只要所选绑定和工具仍匹配，已有 Session 在后续 Run 中仍可调用该工具，过期前取得的 Selection 也仍可用于创建 Session。Session create 的官方 `mcp_not_refreshed` 与 `invalid_mcp_selection` 只在无返回 handle 的合法拒绝形态分别保留为 `McpNotRefreshed` 与 `InvalidMcpSelection`，供 Product 按普通 Task admission 合同收缩可选 MCP authority；不得将通用 Core failure 伪装成可恢复的 MCP 拒绝。Session restore 的 `mcp_not_refreshed` 只在空 report、无返回 handle且 cleanup 完整的合法拒绝形态保留为相同错误，其余非 ok/handle/report 组合仍 fail closed 为 ABI contract failure。

纯 catalog refresh 的串行化不构成已发布 authority 的失效屏障。同一配置下，Agent 保留当前 generation 和一次刷新发布交接所需的紧邻上一代，供 Product 安装 completion 前同步创建或恢复；开始下一次刷新时退役更旧的证明。替换空闲 Session 的 Selection 在刷新途中同样接受当前 generation，配置 apply 途中拒绝；刷新途中 Core 以目录或工具不符拒绝的，按交接未完成返回 `McpRefreshInProgress`，由 Product 在刷新后重试，不当作 Selection 无效。Selection 仍须来自同一 Runtime owner，Core 仍核对所选绑定与工具是否匹配当前目录，Product 仍负责原 deadline 与授权 ceiling；这不接受任意历史 generation，也不延长 TTL。配置 apply 同样保留仍有效的已发布 generation；Product 必须先按当前来源版本和授权过滤可借用 Selection，Core 仍执行当刻校验。正式拒绝不清掉该证明；成功接管及 Activation 交接也不能把新成员提前加入旧 Selection。没有已发布 generation 的 apply 窗口继续保留恢复事务屏障；普通 null Selection 创建不受影响。没有可验证发布结果的失败继续 fail closed。restore 准入观察须区分可用、真实容量不足、MCP 事务忙与 Runtime 不可用，调用方不得将后两者作为容量回收依据。 Task 恢复的来源证明来自实际 Runtime descriptor，工具上限来自该 Task 原 Selection 与 Product 当前显式授权；首次 descriptor 的工具列表可能早于后来授权，不能充当当前授权记录。空的原 Selection 不因其他 MCP 成员变化获得工具，恢复也不依赖无关来源仍存在于 Desired。

Agent 将官方 descriptor 调用前的单调时钟观测与该不可变目录一同持有，向 Product 提供可扣除的观测 age；缺少时钟观测、时间倒退或溢出均不能证明 freshness。官方 refresh 入口明确返回 busy、out-of-memory 或 resource-limit 的未发布拒绝时，保留原 generation 并提供 typed `refresh_rejected` 事实；describe/解码/投影失败及未知状态不能按此处理，因为 Core 可能已经发布新目录。此事实只证明未发生替换，不刷新旧 TTL，也不把单服务 `tools/list` 失败发布的收缩目录解释为未发布。

`agent/checkpoint.zig` 独占流式 export 与 typed Session description；`agent/checkpoint_restore.zig` 独占 source callback、restore config/report、post-restore description 与 expectation 对账。Product Control 持久化 opaque blob 和无 secret `CheckpointRecord`；冷启动恢复把经过 size/hash 再校验的 source、精确 Workspace/ExecutionConfig 与 null Skill catalog/policy、null MCP selection、null durable permission rules交给 Agent。AgentCore 可以返回 complete 或 degraded 的有效 Session；二者都保留同一 Conversation，degraded report 精确说明被安全失效的可选 authority。restore 不读取私有 transcript，不从 CLI 行为推断 resume，也不在 `agent/` 外复制 ABI。

`Runtime.restoreSessionRoute` 按 catalog query 的既有并发范式工作：在 `sessions_mutex` 内预留 Session slot 并递增 active restore count，解锁后执行可能流式读取整个 checkpoint 的 ABI 调用，返回后重新加锁对账并在 shutdown 已开始时拒绝安装。`Runtime.shutdown()` 自己等待 restore、catalog 与 MCP in-flight 调用归零，然后关闭 Sessions、检查 catalog leases 并调用 `RuntimeApi.destroy`；Product Control/Application 的正常关闭顺序不能替代这条 Agent-owned fence。

MCP 不进入同进程恢复输入。同进程恢复时 Product 传入此刻新 Task 的 selection，冷启动恢复传 null；Core 取 checkpoint 中的 selection 与之交集，不能扩大。需要增加的工具由下一轮 Run 准入时的 selection 替换补齐。相关连接来源改变不再拒绝恢复，旧连接上的会话授权由 Core 按连接指纹失效。

Session.captureRestoreInputs 在 idle 锁内一致捕获 Skill 和权限输入。权限 mode 从官方 typed Session description 读取，shell policy 和交互方式来自该 Session 原始 Host 配置；成功的权限 mode mutation 后捕获实际新值，不从当前全局默认推断。Host 不复制 session allow/deny 或一次性批准；session 规则只随 Core checkpoint 恢复。捕获输入为线性进程内 owner，跨原 Session close/release 持有，deinit 消费全部引用；不写 history、Snapshot 或 Bridge。Skill 引用释放失败仍沿原 catalog 消费合同报告；关闭保留真实 Session owner 以待既有 close retry，不能为了清理引用跳过 Runtime fence。

Agent-private STDIO/Streamable HTTP backend 只通过 Application 注入的 bounded process/network capability 执行 effect。Agent 拥有 STDIO newline framing、HTTP MCP headers/status/media-type/session 规则、JSON body bound 与 SSE 消息规则：SSE 帧由 Foundation 的 SSE 合同（`metawork_http_sse`）按 HTML 标准还原；Agent 只交付类型为 `message`、且至少一行 `data` 带值的事件，不使用 `id` 与 `retry`，整条响应有累计字节上限，事件数据超出响应上限、超出累计上限或事件流在响应消息之前结束（Agent 不做 `Last-Event-ID` 续接）都只让本次 exchange 以 indeterminate 失败；Application endpoint 只保留 child/pipe/connection 生命周期、原始字节泵、timeout/cancellation，并在 401/403 时分别记录可信 Bearer challenge 或无可信 challenge 的 HTTP 拒绝事实。完整 request response（包括 401/403、400 与 5xx）的 status/body 继续进入 Agent sink，由 connector 作为 transport observation 交给 AgentCore；没有 response descriptor 的 notification 仍把 401/403 收口为 auth failure。effect connection 与 reader 不跨边界转移，Application 只在同步 callback 期间把 borrowed byte slice 交给 Agent-owned sink。OAuth mechanics 与 ref-counted HTTP auth snapshot 不进入 Agent。同一 OAuth consent epoch 的 HTTP token revision 只替换 Application auth snapshot，不改变 Runtime descriptor 或既有 Session selection；运行时授权拒绝只通过 Product Control Admission Authority 收缩后续新 Task 的 authority。Agent 不拥有授权事务，Application 也不把 token 或 raw challenge 传播进 AgentCore 协议。

HTTP 连接只在无法再承载下一次 exchange 时判死，此后该连接上的 request 与 notification 一律返回 fatal、不再发出：2025-11-25 或 2025-06-18 连接上带 `MCP-Session-Id` 的请求收到 404，即服务端已不认这个会话（完整 404 响应仍交给 AgentCore）；协议被破坏，包括成功响应不是合法 JSON-RPC 或 id 不符、媒体类型不对、会话 token 被改、effect 报告完成却没有交付完整响应；本地无法继续，例如为响应分配内存失败。协议被破坏和本地失败本次就返回 fatal，AgentCore 收到 fatal 同样废弃该客户端。网络错误、超时、服务端状态、401/403、取消、结果未知和超出本次上限都只让本次 exchange 失败、不返回 fatal，下一次请求照常发出，并带上 Application auth snapshot 当时的凭据。2026-07-28 没有会话，404 是未知方法的应答，不判死。STDIO 是一条连续字节流，任何失败都判死。

在 2026-07-28 Streamable HTTP 连接上，每个 JSON-RPC POST（含探测和通知）携带与正文一致的 `Mcp-Method`。`tools/call`、`prompts/get` 用 `params.name`，`resources/read` 用 `params.uri` 生成 `Mcp-Name`。该值含非 ASCII、控制字符、首尾空白或形如 `=?base64?…?=` 时，使用 UTF-8 字节的标准 Base64 并包在同一对标记中。2025 两版沿用原有请求头。自定义 HTTP 头不得占用 `Mcp-Method`、`Mcp-Name` 或 `Mcp-Param-` 前缀，头名比较忽略大小写。HTTP 工具调用存在一项已知缺口，目前不支持 `x-mcp-header` 参数映射与非法注解工具过滤。[Streamable HTTP 请求元数据规范](https://modelcontextprotocol.io/specification/2026-07-28/basic/transports/streamable-http#request-metadata)

Agent transport 对出站请求有界读取解转义后的 method，以及该方法需要的直接参数 name 或 uri。其他参数和工具 schema 由 AgentCore 管理。入站 envelope 路由读取 `jsonrpc`、`method`、`id`，跳过 result/error/params 的内容，区分 notification、ping 和匹配当前请求 id 的 response；未知 server request、歧义或不匹配 id 拒绝。路由不建立产品事实、不解析工具 schema，也不代替 Core 的完整响应及 MCP 语义校验。匹配的完整 envelope 原样进入 Core sink，不能只交付 result。跳过消息由累计字节预算和原始绝对 deadline 限制，不设独立的固定消息条数上限；单帧与 HTTP SSE framing 仍须有界，续读不重置预算或 deadline，取消和失败不得重放工具请求。

AgentCore 解析 tools/list 里的 `annotations`，但不经 ABI 导出（`readOnlyHint` 等只在 Core 内部）。MetaWork 的 connector（`agent/mcp/tool_observation.zig`）因此在把 `tools/list` 响应原样交给 AgentCore 的同时旁读一份：按连接收集一次列表的各页（第一页不带 cursor，之后每页的 cursor 必须等于上一页给的 `nextCursor`），列表结束才整张替换这个服务器的观察表，查表时只会看到旧表或新表。只有交换本身失败（没有响应、HTTP 错误状态、JSON-RPC error）才保留旧表，这时 AgentCore 也保留它的目录；列表里某一项不是对象、没有 name 或 name 不是字符串时只跳过那一项，其余照常保留；收到了响应却留不下来的（JSON 不合法、`nextCursor` 不是字符串、超过 1024 个工具或 1025 页、cursor 对不上或接不上），整张表换成空表，即这个服务器什么都没观察到：AgentCore 对这些情况可能截断或提前结束后照样发布，旧表就可能描述一个已经不在的目录。每个工具记两件事：`readOnlyHint`、`destructiveHint` 按声明原样记（没有、是、否、不合法；写成 `null` 按没有处理），以及定义指纹——name、title、description、inputSchema、outputSchema、annotations、execution 规范化（对象键排序、去空白、字符串统一转义、数字照原文）后的 SHA-256。同一列表里同名工具定义不同的，按没观察到处理。观察表归 MCP 成员所有、引用计数；同一服务器、同一 `configuration_fingerprint` 的新成员沿用旧成员的观察表，因为 AgentCore 对没变的配置保留原来的服务器实例，列表仍从旧连接来。Core catalog 给每个工具的 `permission_binding` 只在 Agent 内部使用：它随 catalog 投影从执行进程送到窗口进程、再随 selection 送回（`ProjectionWire.permission_bindings`、`SelectionWire.permission_tools`），Session 在应用 MCP selection 时据此记下每个所选工具属于哪个服务器，权限回调里查表，作为请求事实（`permission_facts.McpTarget`）随待答请求交给 Product。对不上的绑定一律丢掉，结果是没观察到。旁读不改变交给 AgentCore 的字节，也不代替 Core 的协议校验；注解是服务器自己的声明，判断由 Product 做（[安全边界](architecture.md#6-安全边界)）。

STDIO ping 必须先停止本次字节泵，再由 backend 通过现有 notify capability 回复相同 id 的空 result，随后以零 fragment 和剩余 deadline 续读；未消费的 reader 后缀保留，sink callback 内不得重入 Select。HTTP SSE 在同一次 POST 的流中跳过 notification。2026-07-28 响应流出现任何独立服务端请求（含 ping）均按协议错误终止。2025-11-25 和 2025-06-18 的 server ping 先停止字节泵，由 Agent 提供同 id 空 result、同 session/era 的 headers 和独立回复 sink，Application 在 callback 返回后发送单独 pong POST，再由 Agent 验证 202、空 body 与 session 一致性并许可续读。Application 保留原 response、reader 和未读后缀，pong 与原流共享同一请求 lease、取消关系、累计预算和原绝对 deadline；回复失败或结果不合法时停止原请求，不重放工具 POST。网络对象与检查能力都不跨 callback 生命周期转移。

2026-07-28 的 HTTP 请求取消由关闭响应流表达。2025-11-25 与 2025-06-18 的已知缺口是 AgentCore 在工具调用取消时未生成规范建议发送的 `notifications/cancelled`。

Application STDIO owner 关闭不依赖 EOF：停止接纳并终止所属进程树，主动取消读写并等待全部 I/O 静止后才释放句柄与缓冲；stderr 与 stdout 均须处于可取消的 Io 生命周期。Windows child 执行前必须纳入进程树管理，纳管或恢复执行失败必须清理挂起进程；Job 句柄不向 child 交接。Application 可控制的 spawn 在所有平台上共用一个串行化边界，覆盖子进程管道端可能被同时创建的其他进程带走的整个窗口，不跨协议、进程等待或 join：Windows 上是临时可继承句柄的存活期；POSIX 上 std 依赖建管道时原子带上 close-on-exec，而 Darwin 没有 `pipe2`，先建管道、再设 close-on-exec，两次调用之间另一线程 fork 出的进程会带走管道端。窗口进程里只有 MCP STDIO 与执行进程两处 spawn，二者经 Application 的同一个边界模块创建进程。该边界不约束 Core 内部 spawn（Core 运行在执行进程里，执行进程的链路句柄不可继承），不约束 Native Web 视图运行时自身的进程创建，也不证明跨组件句柄隔离；POSIX 保留进程组归属。

HTTP 请求 body（包括 pong）在发送前也须通过同一凭据范围的检查；Authorization header 的合法注入仍由 Application 执行。响应 header 进入 Agent 前须由 Application 检查，Bearer challenge 的 scope 交付 Product 前也须检查；回显凭据的 scope 仅形成不含该内容且标为不完整的授权失败事实。HTTP 响应放行前，Agent 只通过 callback-scoped 检查能力把已完成的 envelope 借给 Application；该能力及 OAuth snapshot/credential 不由 Agent retain。Application 请求 lease 必须活到检查结束，检查覆盖静态 header credential、当前 OAuth snapshot 与仍被在途 lease 使用的旧 snapshot，包括各版本的 access/refresh token 和 client secret；跨 chunk 与 SSE 还原不能绕过检查。动态 OAuth secret 不再作为 Runtime 构建时的静态检查副本交给 Agent。轮换候选在 durable commit 前准备完整，确认后安装不再分配；旧 snapshot 的最后一个在途 lease 释放时清零退役，不建立额外 token 历史。正式 apply 的新 slot 必须在产生网络 effect 前绑定通知，接管后重新消费 pending auth failure；被拒候选的认证事实也必须交付 Product 后才释放其有界 auth 引用，不能依赖下一次故障或重启唤醒。

MetaWork MCP Host 工程接线不得改变上述协议 owner。正式 Runtime 以 canonical empty MCP configuration 创建；恢复出的 Desired 只在 Product Control 与 Application coordinator 就绪后构造 `McpRuntimeInput`，通过官方 `McpApi.applyConfiguration` 完整替换并执行 activation。empty create 后 apply 不是失败 fallback 或第二条 Runtime path，AgentCore `RuntimeApi.create` 仍只调用一次、plugin config 固定为 null，并在失败时终止 Application。Product Control preparation 只把 enabled、配置有效、connection-approved 且 credential/consent-ready 的 owned server input 线性转交 Agent；其他状态保留为 Product Control 产品事实与 Runtime Manifest absence proof。Add/Replace 在用户提交前不得连接网络、启动 child、读取 credential 或打开 browser；显式提交首次手动添加时，可对未保存的无凭据 HTTP 草稿构造短寿命候选 Runtime，真正执行 official refresh/activation，确认后按用户最终提供的请求头再次执行同一隔离验证。只有通过后才提交正式服务配置。已保存服务的 `testConnection` 复用同一隔离机制。候选 Runtime 与正式 Runtime 使用同一 Agent owner/API 和同一有界 connector，遵守上述最小 envelope 路由边界；它最多一个 session，不创建产品 Session，不安装 Manifest/Admission，并在 completion/shutdown 后完整释放。`McpRuntimeInput` 构造以失败零消费、成功全接管的方式持有 backend owner、adapter、official descriptor、稳定 id→binding identity 与 allowlist；apply 在 take 前拒绝保留 input，take 后所有结果均消费 input，只有 applied 将候选交给 Runtime，其他结果由本地释放。Activation 不包含 raw issue detail、schema、fingerprint、transport 或 credential。initial apply 前创建的 Session 同步复制 null MCP authority；apply 完成后，新 Session 创建时取得新 selection，已有 Session 在下一轮 Run 准入时替换为它。

Modern disposable probe 收到完整 HTTP 400 时，MetaWork 保留 status/body，AgentCore 才能判定是否进入 Classic；probe connection 永不升格或与 actual connection 共享 session。OAuth 缺口不要求 AgentCore ABI 扩展：OAuth 是 Streamable HTTP 在产生 preauthorized capability 前的 Host transport authorization，由 Product Control 持有产品状态、Application 执行标准 effect。Product Control 只有在目标 transport 的 approval/auth facts 完整且 secret 满足 Application-owned runtime limits 时才发布 `eligible`；Agent-owned HTTP backend 按成功 response 的 media type 严格分流 JSON 与 event-stream，对非 2xx body 只做有界原样收集，并把 response observation 交给 AgentCore；仅成功消息沿上述最小 envelope 边界路由，MCP 语义仍由 Core 验证。

OAuth effect 的未发送证明只来自首个可能写出 HTTP 字节的操作边界；DNS、连接与 TLS 建立不构成 OAuth 请求已发送。发送阶段只能在能写出请求或访问借用数据的并发 effect 全部静止后读取。已解除订阅、自持资源的系统 DNS 查询可继续到解析器返回。该保证覆盖部分 Select 注册失败、取消与 deadline；不从错误文案推断。已选中的完整响应不得被 loser 清理期间的取消覆盖；未取得可接纳响应且可能已发送时保留结果不确定性，不重放请求。auth failure 的本地快照或交付因资源错误失败时，Application 保留 pending fact，以现有单一 Host timer 有界重试交付；它不重放网络 effect、不复制 Product 的授权或按服务器刷新政策。

## 4. Agent binding

Agent binding 是 Metask AgentCore 的 ABI 消费者，不是 Native SDK Adapter。它直接持有 bundle SDK API table 和 opaque handles。

### Event callback

```text
AgentCore/tool thread
→ SDK validates RunContext layout and borrowed session ID
→ Host atomically binds/compares Session handle + active run ID + stable session ID
→ SDK validates bytes/tag/payload as known or owned unknown observation
→ unknown observation: Host releases the SDK owner and returns continue
→ known observation: Host deep-copies escaping bytes
→ attach workspace/session/run routing envelope
→ push bounded test sink/event pump
→ return CONTINUE or FATAL
```

约束：

- callback bytes 默认只在返回前有效；
- `RunContext` 及其 session ID 也只在 callback 内借用，禁止保存 slice；
- Session handle、active run ID、Session-lifetime session ID 的首次绑定/比较与 callback ref admission 必须在同一 Session lock 内完成；
- invalid layout、错误 handle/run ID、同 Run 或跨 Run session ID 漂移均为 dependency contract failure，返回 fatal 并 poison Session；
- 整段 `CoreEvent` / `UiRequest` JSON 必须先通过严格 UTF-8 校验；官方 typed decoder 返回后，所有进入产品 projection 的文本字段还必须逐项验证，拒绝由合法 JSON byte array 解出的非 UTF-8 `[]u8`；校验和深拷贝必须在 callback 内完成；
- callback 可能来自不同 Session 的并发线程；
- 同一 Run 的事件顺序必须保留；
- 无法验证、复制或接收关键事件时返回 callback fatal；
- valid unknown observation 在 SDK 完成结构、ownership 和 byte-bound 校验后立即释放并忽略，不占用产品事件泵，不得传给 Renderer 或猜测为产品状态；
- callback 不等待 WebView，也不调用 Session destroy 或 re-enter Run。

### UI request callback

```text
Core calls synchronous UI callback
→ SDK validates RunContext and UiRequest
→ Host atomically validates the same full Session/Run identity tuple
→ enqueue control item
→ callback waits on Host-owned condition/channel
→ response / cancel / close / shutdown
→ SDK encodes a response into Host-owned bytes when one was supplied
→ under the Session lock, recheck identity/dependency-contract health
→ transfer answered bytes, or free them and return unavailable/fatal
```

Bridge handler 只写入 response channel，不同步等待 AgentCore。callback wait 仍占用 Run executor slot。

callback admission 只建立 lifetime 与当时的 identity 事实，不保证等待期间不会有另一个并发 callback 发现 identity 漂移。因此 Host 在发布 UI request 前和最终提取 response 的线性化点都必须在同一 Session lock 下重新检查现有 Core identity 与 dependency-contract 状态。检查失败时返回 UI fatal；如果 Renderer response 已完成编码但 ownership 尚未转移给 Core，Host 必须自行释放，禁止返回 answered。

当前锁定 ABI 的 `UiRequest` / `UiResponse` 只有 `ask_question`/`answers` 与 `permission`。Agent 边界继续使用官方 decoder 完整理解该 ABI，但 MetaWork 固定工具集合不注册或允许 `AskUserQuestion`，正式产品路径只会产生 Permission request。Permission request 是携带 request/session/run/tool/digest/policy generation、`responses[]` 与可选 candidate 的 typed flat object；当前 choice 为 `deny_once | deny_session | allow_once | allow_session`，Session choice 只有在 candidate 存在且 scope 为官方 SDK 认可的 `exact_arguments | file_target` 时才可发布；MetaWork 的审批卡只发布其中的 `allow_session`，不发布 `deny_session`。`exact_arguments` 只覆盖同一工具的相同 canonical arguments；`file_target` 只覆盖同一 built-in Write 或 Edit 对同一 canonical file 的后续调用，内容可变，不跨工具、不跨文件。candidate 的 canonical target 只由 Core 提供，Host 不重新规范化或从参数推断；Product 投影遵守 [Renderer Bridge 合同](renderer-bridge-contract.md)，目标命中敏感过滤时隐藏 candidate 和 Session choices。response 必须回显 request identity 与 generation，Session choice 还必须回显 candidate rule ID。Permission request 与 callback `RunContext` identity 不一致时立即 fatal 并 poison Session；`permission_provenance` 是 control event，不得静默丢弃。

Agent Session 的公开回答入口只有 choice-only `respondPermission`。调用方不能提交任意 SDK `UiResponse`：Permission 入口从 pending request 回填 request ID、policy generation 和 candidate rule ID；完整 SDK response 只在 Agent 私有 encoder 边界内构造并校验。AgentCore 独占 Session grant 匹配与 provenance，Product Task 只保存当前 permission occurrence 和有界审计摘要，不维护平行 grant cache 或规则 compiler。ABI decoder 仍识别 `ask_question`，但 Agent capability gate 在建立 pending UI 状态前返回 callback fatal，因此 Product Control、Bridge 与 Renderer 不拥有 answers 产品路径。

为解释重复审批，该有界审计摘要可以保留 AgentCore typed request/provenance 已提供的 canonical arguments digest、policy generation 与 candidate/matched rule identity，但不保留原始参数、credential 或可重放 response。这些字段只是观测与解释事实；只有 AgentCore 当次 request 发布的 `responses[]` 与 candidate 决定可提交 choice，MetaWork 不用 digest 本地命中、延长、恢复或生成 grant。

当前同步 request 是外部执行层的 compatibility surface，不等于 MetaWork 已拥有完整的 effect 或风险语义。`tool_name`、display text、命令字符串和 `exact_arguments` candidate 都不能单独证明操作的真实文件、进程、网络或系统 effect；Product Control 不得据此编译第二套 Bash allowlist、建立确定的“安全命令”分类或承诺跨 Session 的持久权限。用户选择自动评审后，Host 可以接纳有界、非确定的 LLM 本次建议；它不是 effect 证明或安全保证，主 Agent 与审核器使用相同模型可能发生相关错误。审批权、严格 once-only 映射与失败转人工由[Product 架构](product-architecture.md#22-workspace-与-task-admission)定义，不要求 AgentCore 提供审核器。

编辑重跑使用官方 `rewind_to_user_message`（revision 27 起），语义以对真实 Core 的实测为准，不靠推断：position 为 1 基、覆盖含压缩前缀的整段历史，与 `describe` 的 `conversation.message_count` 同一套编号；在同一个 Session 里，一次压缩只抬高 `compact_boundary`、不改变 `message_count`，提交时记录一次的位置不会漂移。从 checkpoint 恢复出的 Session 不是这样：checkpoint 只带最后一次压缩留下的消息，被压缩的前缀换成至多一条摘要（assistant 消息），Core 从 1 重新编号，`message_count` 变小、`compact_boundary` 归零。所以产品侧的位置用 MetaWork 自己只增不减的编号记录，由 Task 的 Session Binding 在每次恢复后换算，Agent 层只认当前 Session 的编号（见 [Product 架构](product-architecture.md#46-conversation-attachment-recovery)）；成功回退后 `message_count` 等于 position − 1，`checkpoint_generation`、`policy_generation` 与 `last_run_id` 都不动——Core 侧没有任何记录说明发生过一次 rewind，产品历史是唯一记录。回退要求 Session 空闲，或者只有即将开跑的那个 Run 已备好、还没开始（`rewindForPreparedRun`）：Agent 在互斥区间内验证这一点、无 callback/Core call/abort/凭据更新引用，先取一次 describe 完成本机自查（position ≤ `message_count`、position > `compact_boundary`），再调用 Core，成功后复查 describe 是否确实变短。四个拒绝码分型保留：越界与压缩在本机自查就被挡掉，剩下的 `NOT_USER_MESSAGE` 只能意味着 Host 的位置映射错了，必须作为缺陷可识别地上报，不能翻译成用户面的不支持该操作；Core 在自查通过之后仍然拒绝，说明两次对同一段历史的读取互相矛盾，分量与 `NOT_USER_MESSAGE` 相同，outcome 因此同时说明拒绝是在哪一侧决定的。保存对话的 Session，Core 在回退返回之前就把变短的对话写盘，写不成也返回成功；Agent 从复查的那次 describe 读 `transcript`，把成功的回退分成三种：已写盘；没写盘（或 Core 没说清），磁盘上仍是回退前的全文，Core 在下一个 Run 结束、交出和关闭 Session 时再写；不保存对话。对 checkpoint 而言，回退不自带持久性：它只在覆盖执行它的那个 Run 的 checkpoint 提交后才生效，所以产品侧的取代标记归属于那个 Run，并随它的 coverage 一同生效或失效；编辑重跑把所有可能失败的准备（输入、历史名额、租约、作业）都放在回退之前，回退之后只剩写历史和开跑。回退之后仍然失败时，attachment 置为 poisoned：不共享的任务从回退前的 checkpoint 重建，被去掉的轮次回到对话里；共享会话在磁盘上已经变短，放不回去，被去掉的轮次留在历史里重新显示，并逐轮标明模型不记得，规则见 [Product 架构](product-architecture.md#46-conversation-attachment-recovery)。另有两条实测事实约束产品形态：system prompt 不计入 message_count；Core 存的用户消息被 Host context block 包起来（21 字节输入存成 378 字节），position 上的那条消息不等于 Host 发出的内容，编辑入口只能编辑产品自己记录的输入。

当前 `PermissionProfile` 由 MetaWork 产品层拥有，与 AgentCore `PermissionMode`、`ShellPolicy` 和 permission rule schema 分离：Product Task 集合保存新 Task 默认审批模式，Task 捕获其 effective profile 与自动评审事实，每个 Run 保存 provenance。人工审批与自动评审都映射 `approval_required → accept_edits + unrestricted`，完全访问映射 `full_access → full_access + unrestricted`；自动评审仅改变 Host 回答当前 callback 的方式，`auto` 和 `dont_ask` 等其他 Core mode 不是 MetaWork 产品档位。Agent 接受 fresh create、按已提交 profile 的 restore，以及 Product 对同一 attachment 明确请求的官方 Session mode mutation；它不拥有默认值、产品模式选择、持久化或 UI。人工与自动评审之间只改变 Host 委托，不调用 Core mutator；跨 profile 使用官方 SDK `update_permission_mode`，不能以规则、Session shadow 或目标 profile restore 模拟。运行中由 RunControlLease 用 Run id 与 generation 登记一次 mutator 调用。Run 收尾等待调用退出，再在空闲时 describe；观察到退回旧 mode 时只重试一次，把实际结果随 terminal 传给 Product。运行中不调用 describe。已发出的 request 仍由其原 generation 回答；主 Run 下一次权限决定发布新 policy。空闲切换时 Agent 在互斥区间验证 idle、无 callback/Core call/abort 引用与完整 Session identity，先调 `update_permission_mode`，并比较前后 typed description 的 mode 和 policy generation：真正改变必须推进 generation，相同 mode 必须保持 generation。所有正式 Session 统一安装同一套固定 Host 权限规则，保证运行中从完全访问收紧回人工或自动审批时从下一次工具调用起立即生效，且恢复历史 checkpoint 时不触发规则失效；完全访问下被固定路由规则送入 Product 的读取、WebFetch 和不涉及系统凭据库的 Bash 命令由 Product 以 routine 直接放行，不写记录，而 AgentCore 自身安全上限（保护路径写入、把已存密码写进文件的命令）、同时命中敏感词规则和系统凭据库的命令以及参数无法解析的命令仍交给人决定。其他只读取已存密码的命令在完全访问下不再询问，Core 照常执行但丢弃输出，只告诉模型输出已隐藏和退出码。Core 按命令文本判断，参数带变量的 `source`、`.`、`eval`、`bash -c` 只在命令里还出现凭据工具的名字时才算读取；它们同时写文件时，按把已存密码写进文件处理，请求带 `reason: credential_to_file`，不能记住。不算读取的按普通命令处理：例如用变量载入 `.ssh` 目录里的脚本并把输出写进文件，完全访问下直接执行；人工审批和自动审批下它仍命中固定的敏感词规则，每次都交给人决定，Core 对固定规则的询问不提供记住的选项。Core 明确拒绝、预算拒绝与 poisoned/未知状态分别返回 typed disposition，不推断成功或静默降级。变更撤销 Session grants，不允许以反向 mutation 假装恢复原授权；Product 的 checkpoint/metadata 事务与旧基线恢复由[Product 架构](product-architecture.md#22-workspace-与-task-admission)拥有。`full_access` callback 不进入 Host 自动评审，保留核心保护的原处理方式。

所有 Session 使用同一种 callback policy：每个 typed permission request 都发布为待答请求并等待回答，没有期限。Scheduled occurrence 的 Session 也一样，仍按定义固定的 PermissionProfile 映射 AgentCore mode。哪个 Run 没人看着是 Product 记在 Run 上的事实（`noninteractive`），等待多久也由 Product 决定：到期或计划再次到期时，Product 调 Session 的 `releaseUiUnanswered`（链路方法 47），callback 不写回答、不请求终止，直接返回 `UI_UNAVAILABLE`。AgentCore 对回答为 null 的请求按「没有人可问、不是用户的决定」的原文拒绝这一步（provenance `deny/callback/unavailable`，`recoverable: false`），Run 继续到 `end_turn`；fork.2 上实测挂起 2 小时 5 分钟后照样如此。Product 也可以只取消一个请求（`cancelUiRequest`，链路方法 50，用于用户插入了新消息）：同样不写回答、不请求终止，返回 `UI_CANCELLED`，同一批里之后的请求照常发布。这一轮已经被请求终止时（不论原因），Core 仍会为同一批剩下的步骤发起请求：Agent 不登记也不等待，直接返回 `UI_CANCELLED`，Product 看不到它们。等待被停止或关闭打断时也返回 `UI_CANCELLED`：这个 Run 被请求终止（用户停止、超时、Host 故障引起的终止）或 Session 关闭（含 Runtime 关闭）时，等待是被终止或关闭打断的：请求没有得到回答，但这既不是用户的拒绝，也不是没有办法问人，所以不能用「没人可问」的说法。AgentCore 记 provenance `user_cancelled`，工具不执行，结果是 `permission_denied`、`recoverable: true`，原文说请求在有人回答前被中断或关闭取消、用户没有拒绝。回答之后才到的终止同样按 `UI_CANCELLED` 处理，回答作废。Core identity 异常或请求通知失败时返回 `UI_FATAL`，优先于以上各种情况。这不是把 Session mode 换成 `dont_ask`：后者会在 callback 前直接拒绝，无法让人先看到请求。没人看着的 Run 的提示另带 `host:unattended-approval` 段（`Instructions.unattended`，order 1160），要求不重试、不绕开被拒的步骤，并在最终回复列出没做成的步骤；用户在同一 Task 里发起的 Run 不带。

主 Run 的跨模式发布撤销按参数记忆的 `allow_session`、`deny_session`。显式 Host 工具规则随配置生效；Core 的 `allow_tool`、`deny_tool` 属于当前 Session 的整工具决定，跨模式保留，不写入 checkpoint。桌面审批卡只展示 Host 接受的选项。已启动的 Task 子 agent 和 `context: fork` Skill 在其子调用中沿用创建时的模式，父 Run 下一次权限决定使用新模式。

PermissionProfile 切换只通过官方 mutator；report、describe、policy generation 与实际权限 effect 的验证责任及平台差异见[验证规范](validation.md)，不从旧 artifact 的结果推导当前版本行为。

UI callback 的 answered bytes 由官方 encoder 构造并按 SDK ownership 释放；unavailable 和 cancelled 交由 Core 按工具语义失败，fatal 终止 Run。每个 Run 最多一个 active UI wait，等待没有 deadline，只由回答、无人应答释放、cancel、close 或 shutdown 结束；stale、duplicate、错误 identity/type 的 response 必须拒绝。进程退出后的同步 wait 和 active Run 不恢复。

### Host tools

`ViewImage(path, question?)` 在无法直接看图时使用。Agent 核验 RunContext，只读本任务原件和已授权工作区内的普通文件，逐级拒绝符号链接和 Windows 重解析点。PNG、JPEG 和静态 WebP 复用附件准备逻辑。独立 Completion 针对问题描述图片、逐字转写可见文字并标明不确定处。成功返回描述、模型名和 `truncated`。生成触顶时保留已有正文并标记截断，正文为空时返回 `output_limit`。两种情况均计入服务返回的用量。请求预算、思考控制和服务失败分类见 [Completion 架构](completion-architecture.md)。省略 `question` 或传入 `null` 时生成一般描述。非法参数返回 `invalid_arguments` 和参数提示；无可用模型、格式不支持、大小超限、路径被拒、服务失败和取消各有独立分类。停止 Run 会取消请求。视觉用量通过终态计入所属 Run 一次。

`ReadOffice(path, sheet?, range?, find?, cursor?, limit?)` 使用与图片读取相同的 Run 级原件和工作区文件授权。Application 在本机解析 DOCX、XLSX、PPTX 和 CSV、TSV，也接受 .docm、.xlsm、.pptm 但从不运行其中的宏，包里有 VBA 工程时警告注明含宏；只返回有内容的单位：XLSX 按工作表分块，每行一个以列字母为键的对象，公式单元格给出公式和保存值，块内列出与本页行相交且左上角有值的合并区域和共享公式范围，日期格式的数值显示为日期；DOCX 返回非空段落（段落号、标题层级、列表层级）和正文表格的行（横向合并写成 span，纵向合并的后续格为 null）；PPTX 每页幻灯片一条，含标题占位符、其余文字、表格、隐藏状态和讲者备注；CSV、TSV 整个文件按一张无名工作表读取，记录即行、行号与 Excel 一致，字段即单元格，空字段跳过，引号内的分隔符、换行和 `""` 按 RFC 4180 解析。CSV、TSV 的编码按 BOM（UTF-8、UTF-16）、严格 UTF-8、GB18030 的顺序对整个文件判定，GB18030 由系统转换器解码（Windows 代码页 54936、macOS CoreFoundation），每页用 `encoding` 写明，不属于这几种编码的文件返回 `invalid_document`。DOCX 返回接受全部修订后的文字：`w:del`、`w:moveFrom` 省略，`w:ins`、`w:moveTo` 保留，读到修订时警告注明；`mc:AlternateContent` 只读第一个分支，文本框的文字不再重复。隐藏内容照常返回并标记：隐藏工作表和行带 `hidden:true`，隐藏列的单元格写成带 `hidden:true` 的对象，概览给出有内容的隐藏行数 `hiddenRows` 和使用范围内的隐藏列 `hiddenColumns`（最多 16 段，多出时 `hiddenColumnsTruncated`）；`w:vanish` 隐藏的文字使段落或表格行整体隐藏时带 `hidden:true`，部分隐藏时用 `hiddenText` 列出隐藏的片段。没有 cursor、sheet、range、find 的第一页附概览：工作表清单与使用范围、最多 200 条标题的大纲或幻灯片数。`sheet` 只用于 XLSX；`range` 在 XLSX 中是该表的单元格范围（必须同时给 sheet），在 CSV、TSV 中是单元格范围，在 DOCX 中是段落号，在 PPTX 中是页码；`find` 只返回文字包含该串的行、段落或幻灯片；`limit` 是每页最多的行、段落或幻灯片数，省略时填满一页。

工具结果 JSON 最多 32 KiB，按整个结果的字节分页。单位不跨页，只有空页也放不下的单位才按单元格或片段续读，长文本按 UTF-8 边界切开。`nextCursor` 绑定路径、文件身份以及 sheet、range、find、limit，参数不同或应用重启后返回 `invalid_cursor`，源文件变化返回 `source_changed`，两者都不带游标重读。Core 不按 schema 校验参数，Host 严格解析并限定各参数长度。未通过权限检查、找不到工作表、损坏、加密或超过资源上限均返回分类失败：授权范围内的路径上没有文件返回 `missing`，范围外的路径一律返回 `path_denied`；复合文档（加密的 Office 文件，或改了扩展名的旧二进制格式）返回 `encrypted`；带宏扩展名的包必须声明对应的启用宏内容类型，否则返回 `unsupported_format`。内存不够返回 `out_of_memory`，提示改读更小的范围；`capacity` 只表示本 Session 同时进行的读取已满（2 个），提示稍后再试。失败 JSON 带一句固定的下一步说明。文档文字只出现在 JSON 字符串值里。

`LoadPythonRuntime` 不接收参数，回答本轮开始时 Product 冻结的 Office Python 组件状态：就绪时为解释器绝对路径与组件版本，否则为阶段（未安装且有人回答时为 `awaiting_confirmation`）及失败原因；用户在卡片上拒绝后，这一轮之后的调用为 `declined`；这一轮无人回答（定时任务的一轮）且未就绪时为 `unattended`。它与 `ReadOffice` 共用本轮的 Office 效果：执行进程经回调 `python_runtime` 交回 UI 进程作答，Run id 只由 Session 给出。回调只读冻结值，不等主线程；有人回答且未就绪时，把请求交给 Product Control 的信箱并唤醒主线程；主线程持锁只为复制已排队的请求，回调最多等这么久，信箱已满才丢弃请求，模型仍得到状态。本轮没有 Office 效果或正在结束时返回 Host 失败，不带正文。

新建和恢复 Session 统一显式传入同一套固定 Host 规则：拒绝写入 MetaWork 数据目录，放行 `LoadPythonRuntime`，并为读取、搜索、抓取、Host 读取与敏感词命令设置 `ask` 路由规则。所有 Session 保持这套固定规则不变，既保证运行中从完全访问收紧回人工或自动审批时从下一次工具调用起立即生效，也保证跨模式或重启恢复 checkpoint 时不触发规则失效；完全访问模式下由 Product 对路由来的读取、WebFetch 与不触及系统凭据库的敏感词 Bash 命令以 routine 直接放行，不写记录。首次恢复规则版本不同的历史 checkpoint 时，Core 可能报告 `degraded / policy_changed`；Product 通过 `restorePermission` 保留 Core 报告的恢复和失效计数。

`ManageMcp` 接收有界的结构化请求，`action` 为 `add | list | remove`。add 接收名称，HTTP 地址或 STDIO 的命令与参数，请求头名（可带固定前缀）与环境变量名，二者都可带用户已贴在对话里的值，以及 `oauth`；地址可以原样带 key，此外不接收 credential locator、allowlist、cwd 或模型声称的来源身份。remove 只接收名称；list 不接收其他字段。Agent 工具合同拥有严格 schema、编码上限、每种错误的固定说明和结果文字。callback 验证当前 RunContext、Session generation 和终止状态，通过冻结 capability 非阻塞交接 owned 请求；add 立即返回 `in_progress`，remove 立即返回 `removing`，名称冲突、找不到、重名、忙、关闭或拒绝分别返回有界分类；list 返回 Host 最近一次发布的有界列表。三者都不等待主线程、安装 worker 或 UI。最终结果直接消费 Product 状态卡与连接器页面；修复由 Host 按名称绑定唯一的失败目标。Run 正常结束不取消已接纳安装；主动 Stop 在可信终止路径取消未完成操作，shutdown 先关闭入口再释放 owner。工具说明让模型按安装说明取得连接地址并原样提交，不让模型改写客户端私有配置或让用户手动添加。add 与 remove 的授权就是这次工具调用的权限判断：`accept_edits` 下每次调用都发同步 permission request，由用户或自动评审回答，remove 不提供「记住」；list 由 Product 直接放行，不询问也不送审；`full_access` 不发请求，即用户已授权直接执行。Host 不从用户消息另判来源意图，网页不授予添加或删除权限。Product 和 Application 的安装、凭据、目录及恢复语义分别由对应领域合同拥有。

`ManageScheduledTasks` 接收有界的结构化请求，`action` 为 `list | create | update | delete`。Agent 工具合同拥有严格 schema、编码上限、每种错误的固定说明与结果文字；参数不合格的调用不越过链路。callback 验证当前 RunContext、Session generation 和终止状态后，经本轮冻结的 capability 把参数副本交给 Product 的信箱，信箱不等待主线程；随后 Session 在执行进程里等待 Product 主线程的回答，一个 Session 同时只有一个这样的调用。主线程用定时任务页的同一组 Control 入口执行，回答经 `answerScheduledTasks` 回到 Session。等待只因回答、终止信号、Session 关闭或 Runtime shutdown 结束，与 UI 请求的等待相同；没有自己的超时。等待时不持 Session 锁。只有有人回答的 Run 拿到这个 capability，定时任务自己触发的 Run 调用时得到「不可用」。授权就是这次工具调用的权限判断：list 由 Product 直接放行；create、update、delete 在 `accept_edits` 下每次都发同步 permission request，不提供「记住」；`full_access` 不发请求。

`ManageMemory` 走同样的路径：Agent 工具合同（`src/agent/manage_memory.zig`）拥有名字、说明、严格 schema、结果与拒绝的固定文字，以及 `host:memory` 段的固定部分；参数不合格的调用不越过链路。经本轮冻结的 capability 交给 Product 的信箱（`memory_requests.zig`），回答经 `answerMemory` 回到 Session，链路上是 `memory` callback 与 `answer_memory` 方法（链路修订 21）。只有带着记忆的 Run（有人回答、记忆开着、段装上了）拿到 capability。其他 Run 不传 capability，Session 改用带约束的入口 `run_input_constrained`，policy 只给 `allowed_tools`：这个 Session 能提供的全部工具（内置、Host、Core 自带的 `ReadArtifact`、`Skill`、`ToolSearch`、`CallTool`，以及 describe 报告的 MCP 工具）去掉 `ManageMemory`；模型硬调时由 Core 拒绝，执行器再拒绝一次兜底。记忆段随用户指令一起装：`surface.Instructions.memory` 是 MetaWork 拼好的整段文本，`host:memory`、order 9700、`PROMPT_OP_ADD`、`interpolate = 0`，排在内核段之后、用户指令之前；Core 拒绝带段的 profile 时，Agent 先去掉记忆段再按原阶梯重试，`InstructionsApplied.memory` 报告段是否装上。

普通 Runtime 固定注册 `GenerateImage`、`PresentFiles`、`ManageMcp`、`GenerateVideo`、`ViewImage`、`ReadOffice`、`LoadPythonRuntime`、`ManageScheduledTasks`、`ManageMemory`、`GenerateAudio`，fresh 与 restore Session 使用相同的 built-in 加 Host tool allowlist。注册、schema 和 wire name 由 Agent 拥有，Product Control 和 Application 只交付执行输入，不按 Account、Models 或 Office 状态增删工具，也不开放任意工具 registry 或运行时能力开关。callback 必须携带并验证 `RunContext`。`GenerateImage` 只接收 `prompt`、可选的 `aspect_ratio` 和可选的 `images`（要修改或参考的 1–3 张图），一次调用请求一张图片，按内容签名与有界容器结构校验接纳 PNG、JPEG 或静态 WebP，返回 owning Workspace 的真实文件引用或有界分类结果，不接收模型提供的 endpoint、model、credential 或输出路径。

生图、生视频和生音频按创建 POST 的发送事实判断是否可能已收费。DNS、TCP 或 TLS 失败且尚未取得发送许可时，工具返回 `not_sent`。取得发送许可后丢失响应时，返回 `outcome_unknown`。执行进程通过媒体 RPC 接收相同的发送事实；RPC 已入队后失去回执也按结果未知处理。视频和音频后续查询和下载沿用创建结果。`GenerateImage` 没有每 Run 的调用次数上限。三个生成工具在一个 Run 中合计至多保存 64 个文件（已保存的和仍可能保存的调用都计入，见 [Product 架构](product-architecture.md#43-workbench-历史存储)），超出时返回 `capacity`；这是快照与历史的边界，不是面向用户的数量限制。

本地并发只按真实的资源约束限制，不设调用数量上限：Session 跟踪在途调用只为停止它们，不限制条数。`GenerateImage` 受进程级图片内存预算约束，预算不足时调用按到达顺序排队（跨 Session 先到先得，后到的即使放得下也不插队），不返回 `capacity`；带图的调用按张数多占：每张编码后至多 4 MiB，另算它的 base64 在请求和执行链路两份副本里的大小，三张约 86 MiB，256 MiB 够两路同时进行。拿到这部分以后才逐张读图，每张读取期间另占下述 `ViewImage` 的读取预留，读完归还；`ViewImage` 从不反过来等图片内存，两边不会互相等住。等待和读图都不计入调用期限，期限从拿到内存、读完图后才开始；Stop、Session 关闭或 Runtime 关闭立即结束等待，调用返回 `cancelled`，不算发送。`GenerateVideo` 和 `GenerateAudio` 只占 64 KiB JSON 缓冲并流式写入文件，不设本地并发约束，同一 Session 的多个调用并行，账号级并发交给网关。`capacity` 只剩申请内存失败和每 Run 生成文件上限。

Metask 网关在授权的并发已满时，于转发给服务商之前返回 HTTP 429，错误体 `error.code` 为 `concurrency_limited`。这样的请求未生成也未计费：Agent 视为未发送，等待后重发同一请求（生图）或重新提交创建请求（生视频、生音频），直到成功、收到其他答复、Stop 或调用期限。等待从 1 秒起按 1、2、4、8 秒翻倍，之后每次 10 秒；Agent transport 不交出响应头，因此不读 `Retry-After`。其他 429、402、4xx、5xx 都不重发。

失败结果在 `status` 旁可带 `reason`，供界面说明原因，也让模型知道该怎么做；`status` 的取值不变，其他失败不带 `reason`：

| 情况 | `reason` |
|---|---|
| 402，`error.code` 为 `insufficient_balance` | `insufficient_balance` |
| 402，`error.code` 为 `key_quota_exhausted` | `quota_exhausted` |
| 400，`error.code` 为 `content_policy_violation`（Metask 数据面对服务商内容审核拒绝的统一答复） | `content_rejected` |
| 调用期限用尽；或请求已发出、结果未知，且不是 Run 停止造成的 | `timeout` |
| `GenerateVideo` 或 `GenerateAudio` 因下述护栏未提交（`status` 为 `not_sent`） | `previous_outcome_unknown` |
| `images` 里有一张不能用，没有发送（`status` 为 `not_sent`），`image` 是它的序号，从 1 起 | `path_denied`、`unsupported_format` 或 `size_limit` |
| `images` 里有一张在工作区里，工作区可能包含共用的会话目录，而那个目录在哪里查不清（包括只知道盘符）（`status` 为 `not_sent`），`image` 同上，另带一句说明 `hint` | `shared_sessions_unlocated` |
| 带图的请求得到 400，`error.code` 为 `unsupported_content` | `images_unsupported` |

调用期限内一直因 `concurrency_limited` 未能发出的生图返回 `{"status":"not_sent","reason":"timeout"}`。

`aspect_ratio` 写成 `宽:高`，两边都是正整数，从 1:8 到 8:1，只在用户要求形状时才传；写错或超出范围按 `invalid_arguments` 返回，不发送。Agent 按比例算出请求的 `size`：总像素不超过 2048×2048 并尽量接近，两边是 16 的倍数，取整后也不超出 1:8 到 8:1，如 16:9 是 `2720x1536`。不传时请求里没有 `size`，由模型决定。

`images` 按顺序写 1–3 个路径，张数不对按 `invalid_arguments` 返回。能用的文件和 `ViewImage` 一样：本任务的附件原件，以及已授权工作区里的普通文件，不跟随链接；由界面进程读取，没有可用的视觉模型时也能读，定时任务同样能用。工作区文件在[敏感位置](architecture.md#6-安全边界)或和 MetaCodes [共用的会话目录](#与-metacodes-共用的会话目录)里的一律拒绝，不询问，完全访问模式也一样；按打开后的文件由 OS 给出的最终路径判断，拿不到就拒绝。共用的会话目录在哪里，每读一张图时现问窗口已有的结论，不在这时碰它所在的磁盘；没有这个目录时不影响用图。谁也说不出它在哪里时，工作区包含它的默认位置、或在默认位置里面的，工作区文件一律不取，返回 `shared_sessions_unlocated`；其他工作区照常。Windows 上只知道它在哪个盘符、没有查到真实位置，而这个盘符现在不是本机的磁盘（映射盘，或还没连上）时，在网络共享上的工作区文件也这样处理，因为对不上是不是同一处；本机磁盘上的照常。附件原件不受这些影响。原文件至多 40 MB。每张图都解码后重新编码，方向已转正，不带原文件的拍摄信息；总像素不超过 2048×2048、最长边不超过 2048、编码后不超过 4 MiB，先用 PNG，放不下时不透明的改用质量 92 的 JPEG，有透明的缩小后仍用 PNG。请求把它们按顺序作为 `data:` 地址放在 `images` 里；不带图时请求里没有这个字段。Agent 不判断模型收不收图，也不因此换模型。

保存成功的结果带实际使用的 `model`，以及从图片字节读出的 `width` 和 `height`（按图片自带方向显示时的宽高）。

生图请求固定要求服务商返回图片网址（`response_format` 为 `url`），应答的第一项里三种形式都接受：`b64_json`、`data:` URL（`;base64`）与 `https` URL。空字符串算没有；内嵌数据和网址同时存在时用内嵌数据，不下载。`https` URL 至多 4096 字节，允许 query，拒绝 userinfo、控制字符、空格和反斜杠；`http` 与其他 scheme 不请求，返回 `unsupported_output`。不按 IP 段拦截，主机由服务商决定。

图片在同一次调用里下载：不带 `Authorization` 或任何其他凭据，不跟随重定向，只接受 HTTP 200。大小上限、格式与像素检查和内嵌图片用同一套，以字节为准，不看 `Content-Type`。连接失败、读到一半断开（含 15 秒没有新数据）、429 和 5xx 等待 1、2、4 秒后重新下载，最多 3 次；其他状态码立即结束。重新下载不会重新发送生成请求。调用期限是 180 秒；拿到合格的网址时剩余不足 60 秒就补到 60 秒，整次调用因此最长 240 秒。只在下载前补一次；已经到期或已被停止的调用不能再补，`concurrency_limited` 的重发也用不到这段时间。

图片已生成但没有下载成功时返回 `{"status":"download_failed"}`，因期限用尽而失败时带 `"reason":"timeout"`；这次生成可能已计费。下载途中被 Stop、关闭或 shutdown 打断仍返回 `outcome_unknown`。完整网址带签名，与凭据同样对待：不进日志、历史、工具结果或诊断，用完即清零。

`GenerateVideo` 只接收 `prompt`。同一 Run 中某次调用已提交创建请求、却没有拿到视频也没有被明确拒绝（结果未知、下载或保存失败等）后，本 Run 的后续调用不再提交，返回 `{"status":"not_sent","reason":"previous_outcome_unknown"}`，以免同一意图被重复扣费；前一次保存成功、被明确拒绝或明确未发出时，后续调用照常提交。Agent 通过冻结的 Metask target 提交 `model`、`input.prompt` 和 `parameters`，校验有界任务 ID，用同一 target 查询终态并从 `/content` 下载。查询遇到瞬时传输错误、HTTP 429 或 5xx 时在同一调用期限内退避重试，收到有效状态后恢复常规轮询间隔。永久错误、无效响应或任务 ID 不一致结束本地等待。每次请求读取当时有效的 Run 凭据副本。只接纳有界的 MP4 响应，使用 Application 的 Workspace 输出 effect 流式写入，提交后返回相对路径、MIME 与大小。保存成功后 Agent 按下述成果回执规则检查文件，并与成功工具结果精确匹配后交给 Product。提交后 Stop 或超时只结束本地等待和下载，远端结果未知时报告 `outcome_unknown`，禁止重发创建请求。Agent 把文件交给输出 effect 时带上任务 ID；网关报告失败、没有可下载的网址或文件不合格时，同样告诉它这个任务不会再有文件。Run 结束后还没了结的任务由 [Product](product-architecture.md#已提交的生成)接着取：`media_job.zig` 的单次查询和下载只有 GET，不进入提交流程。任务 ID 不进工具结果、日志或视图。已知生成后，重新下载不会新建任务，也不再计费：遇到 HTTP 409、429、5xx 或传输错误（DNS、连接、TLS、读写）时，从查询的初始间隔起翻倍退避，最多再下载 3 次（默认等待 5、10、20 秒）。这些等待可被 Stop 或关闭取消，也受同一调用期限约束。其他状态码、内容类型或文件头不符时不再下载。重试用尽或不再下载时报告 `download_failed`，超过 64 MiB 报告 `invalid_response`，本地写入或发布失败报告 `output_failed`，无法确认的清理单独报告。下载期间调用期限用尽报告 `download_failed` 并带 `timeout`，只有 Run 停止才报告 `cancelled`。响应附带的媒体 URL 不参与请求目标选择。

`GenerateAudio` 也只接收 `prompt`，至多 10,000 个字符，与 `GenerateVideo` 共用同一套任务流程（`src/agent/media_job.zig`）：提交、查询、退避、期限、停止、失败分类、流式落盘和 `previous_outcome_unknown` 护栏都相同，护栏按工具分开，视频结果未知不影响音频，反过来也一样。不同之处：创建请求只有 `model`、`generation_mode`、`prompt`、`response_format` 四个字段，固定要 `mp3`；`queued` 与 `processing` 表示还在进行；完成后没有 `/content`，取 `files` 里 `role` 为 `audio` 的一项。它的 `url` 由别的服务器提供，规则与图片网址相同：只接受至多 4096 字节的 `https` 地址，不带 `Authorization` 或任何其他凭据，不跟随重定向，429、5xx、连接失败和读到一半断开时等待 1、2、4 秒后重新下载，最多 3 次，拿到网址时剩余不足 60 秒就补到 60 秒；完整网址不进日志、历史、工具结果或诊断。没有合格的网址，或下载的内容不是 MP3（只看文件头，不看 `Content-Type`），报告 `invalid_response`。

图片 binding 可携带 Host 提供的独立凭据读取 capability，其 context 与 output 一样由 Host 持有到 Run quiescence。Agent 每次图片请求准备时复制到有界请求缓冲区，读取失败不使用初始 key；Agent 不查询 Account、Models 或 Product aggregate。授权、续期资格与旧副本退役由 [Product 架构](product-architecture.md)拥有。

当前 Host Tool ABI 只返回文本，Agent 不改写 Core event 或伪造 `file_refs`。`PresentFiles`、`GenerateImage`、`GenerateVideo`、`GenerateAudio` 让文件成为成果时，Agent 都对该文件做同一次 Workspace 文件检查，产出统一回执 `OutputReceipt{id, path, size, sha256, kind}`：随机非零身份、工具给出的工作区相对路径、实际读出的大小与摘要，以及由 Product Control 唯一规则按内容判断的类型。生成工具在保存成功后检查；检查不随 Stop 取消，因为文件已保存、已计费，读取有界；检查失败或无处保存回执时文件仍在、模型结果不变，只是不成为成果。一次调用的回执连同该调用返回内容的摘要记在当前 Session/Run 的待匹配表中；仅当同一 Run 中同名工具的真实成功 `tool_result` 与返回内容精确匹配时，才把这组回执作为 owning event 唯一的 sideband `output_receipts` 交出（执行链路 Event 只有这一个旁路字段，链路修订号 20 起），owning event 成功入队后才从表中移除。消费者关闭导致未入队时，已匹配的回执通过 TerminalResult 的 `unsent` 尾部交接；`shown` 另列本 Run 每个路径最近一次的回执（含修改时间），Product 在 Run 结束时据此复查这些文件。下一 Run 不继承任何表。队列把回执内存计入既有预算，保留原 JSON 长度校验。Product 把回执接纳为成果记录，生成工具的 Tool 记录只以普通文件引用指向它保存的文件；普通工具文本、失败结果、模型回复及未经匹配的结果都不能产生回执。该表不缓存生成结果、不去重、不重试，也不表示模型已经看过图片。

`ViewImage` 的并发同样只受内存约束：每次调用在 Host 读取并准备图片期间预留 112 MiB（整份不超过 100 MB 附件上限的文件、至多 210 万像素的解码缓冲，以及缩放编码出的模型图片），图片准备好后归还这部分，只保留 8 MiB 直到调用结束（至多 560 KB 的模型图片及其副本、携带它的请求和 4 MiB 响应）。Runtime 共用 256 MiB，可同时读取两张图片，或一张读取、多张描述。预算不足时调用按到达顺序排队，Stop、Session 关闭或 Runtime 关闭结束等待并返回 `cancelled`；`size_limit` 只表示输入超过大小限制（`input`）或内存申请失败（`resource`）。视觉模型请求收到网关 429 `concurrency_limited` 时按上述退避重发，直到成功、收到其他答复或调用被停止；Completion 本身不重试，重发只在 ViewImage 的 transport 一层做。Product 的默认附件上限与解码、编码上限之和须不超过 Agent 的读取预留，由编译期断言保证。`GenerateImage` 读一张图占用同一份读取预留：先放掉原文件再编码。

`PresentFiles` 只接收 1–32 个 Workspace 相对路径（`paths`），同一次调用里重复的路径只算一个；它只展示文件，不创建、编辑或转换文件，也不检查文件内容。每个路径按同一路径规则校验并各做一次文件检查。一个 Run 至多呈现 64 个不同路径（与用户加入合计的每轮上限）：新路径在检查期间占位，回执被持有后才计入，没展示的路径和失败的调用都不占名额；单个文件至多 256 MiB；一个 Session 至多两次调用同时读取文件。结果只说哪些路径已展示、哪些没有及原因：`{"shown":[…]}`，有未展示的路径时加 `"not_shown":[{"path","reason"}]`，一个都没展示时记为工具出错；整次调用不成立时为 `{"error":"…"}`。记为出错的结果由 Core 包进它自己的错误（`{"error":{"code","category","detail","recoverable"}}`），Host 的文字原样放在 `detail` 里。结果不含大小、摘要或成果身份。Product 在 Run admission 后把 Application-owned 文件校验 capability 与 Workspace 身份一起冻结；Agent callback 不持有 Product aggregate 指针。文件读取只能在 worker 上执行，须拒绝链接和路径逃逸、约束大小、流式计算 SHA-256，并验证实际读出的文件身份保持稳定；取消必须通知在途校验并等待 callback quiescence。缺少本 Run capability 时明确不可用，不能复用上轮或恢复历史中的能力。

Agent 对校验成功的文件按上述规则产出回执。结果 `delivered` 只表示 Host 已读取文件身份并提交回执，不承诺 Product 已可靠保存历史。原始 JSON 保持不变，sideband 与 owned result 内存均有界。普通文本、失败结果、同名其他工具和前一 Run 的结果不能产生回执。Product 先接纳可信回执，再处理可降级的 Tool 详情。未匹配的回执不能仅因文件存在或 Run 终态而接纳；队列和终态尾部按回执身份去重。冻结的文件 effect 由 Product Run 持有到 worker 与 canonical event drain 均结束，且不写入 checkpoint 或历史；成果元数据语义由 [Product 架构](product-architecture.md#43-workbench-历史存储)拥有。

Run 没有可用图片配置时仍可执行普通对话；若模型调用图片工具，Core 可以先询问权限，允许后返回 `unavailable`，不发送图片请求或创建文件。`accept_edits` 下使用当次合法审批，Host 不伪造 `allow_session`；`full_access` 和 noninteractive 继续遵循既有 Core 与 Product 合同。Host 解析默认或目录回退模型不构成生成授权；每次调用都是可能收费的新生成意图，工具必须说明失败或取消也可能已生成，禁止自动重试。

旧工具集合 checkpoint 的迁移、真实服务与目标平台验收以[验证规范](validation.md#generateimage-工具集合迁移的恢复缺口)为准；不合法的 report 继续 fail closed，不以 SDK patch、checkpoint 改写或另一套旧工具 Runtime 绕过。

图片执行 client 消费 Host 已解析的来源、target、model、credential 与输出能力。请求体只有 `model`、`prompt`、`n`、`response_format`，以及按比例算出的 `size`，任何来源都不传 `watermark`；该字段是 Metask 网关的扩展，缺省为 `false`，即不开启服务商的可见水印。正式输入只接受有界 HTTPS URL，拒绝 userinfo、query、fragment、控制字符及不安全结构，不在 Agent 复制 Models 的正式地址政策。隔离 fixture 入口只接受固定 loopback Images Generation 目标，不能借该入口访问正式服务。图片 codec、deadline、每 Session 固定并发槽和进程级 owned buffer 预算由 Agent 统一约束，生产与缩小测试预算使用同一校验。working reservation 包含请求、响应缓冲、解码图片与发送前预分配的结果：响应在原缓冲内扫描两遍，第一遍校验结构并算出图片大小，第二遍把内嵌的 Base64 流式解码进图片，不另配解析 scratch；返回网址时图片下载进同一响应缓冲，不另行分配；生产预算每次约 26 MiB，256 MiB 总预算可同时容纳 9 个调用。排队与重发规则见上文。请求发出但没有 saved receipt 时，即使服务拒绝、响应无效或落盘失败，也不能承诺未生成或未计费；工具说明须覆盖这些失败的禁止自动重试语义。

图片 output port 借用已识别格式及原始编码字节，Application 按实际格式生成扩展名；committed receipt 的 MIME 必须与该格式一致，不要求服务端统一返回 PNG，也不转码或在 callback 中等待 Native 主线程解码。此校验约束编码容器结构和像素尺寸，不替代后续查看图片时的完整像素解码。图片 output port 每次返回独立的 committed receipt 或有界分类失败，不通过任意 error 文本、共享错误槽或借用调用栈字符串传递文件事实。清理不完整的 attempted path 必须以 owned value 交付；即使取消同时发生，也不能丢弃该事实或把它当作 saved。输出取消只依赖共享取消 token，不要求 HTTP transport 提供文件 I/O 的唤醒。成功及失败 metadata 都必须装入发送前预留的结果容量，release 仍遵循原有 owned result 合同。

图片配置以 Run preparation 为冻结点：`prepareRunWithImage` 在排队前复制 target、model、credential，并捕获本 Run 的 HTTP/output capability；显式空配置冻结 unavailable，不继承上一 Run、Session fixture 或历史工具结果。调用方只需保持配置字节到 preparation 返回，但必须持有 effect context 到 Run callback 与 I/O 静止。queued cancel、Core 调用前中止及正常/失败 terminal 都在静止后释放执行副本并清零 credential；这不代替 Product 对尚未 drain 的事件保留独立脱敏副本。既有 fixture 配置只作为隔离测试的输入来源，callback 同样只消费冻结后的 Run 数据；配置有无不改变正式工具声明或 Session grants。

## 5. Host envelope 与产品状态

Agent 在 SDK-validated event 外附加 Workspace、Session、Run identity 和单 Session/Run sequence；event 保留原语义及已验证的 stop code/reason。Product 拥有生命周期和派生视图，Renderer wire 由 [Renderer Bridge 合同](renderer-bridge-contract.md)定义，不另建 AgentCore 事件协议。

### Session 产品身份

Agent 内部固定替换官方 `metacodes:identity` 与 `metacodes:subagent` sections，分别维护主助手产品身份和子代理委派角色；显示名称取 canonical manifest。其余 locked safety/system 与模型、平台、工作区环境继续由 AgentCore 提供。此策略不建立 Product、Bridge 或 Renderer 配置、状态或 mutation 接口。

fresh create 同步传入基础 profile（身份段与下节的行为指引）。checkpoint restore 完成原有 report、逻辑身份、模型、generation 与 idle 校验后，Agent 在发布候选 route 前调用官方 idle-only profile setter 套用同一基础 profile；相同 profile 由 SDK 处理为 no-op。恢复 reservation 与 in-flight fence 覆盖 setter 及失败清理，mutation 不持有 sessions mutex。更新失败不发布可用候选，沿既有恢复错误返回；销毁失败时保留 poisoned candidate，由 Runtime shutdown 继续拥有清理责任。不得清空 profile、增加预算、compaction 或无限重试来伪造成功。

profile 的 owned copy、子代理与 isolated Skill 继承、checkpoint 编码均由官方 SDK 拥有。旧 checkpoint 先恢复再应用当前身份；checkpoint 冻结的用户指令段同样被基础 profile 取代，下一轮之前按当前文件重新安装（见[用户指令段](#用户指令段)）；下一次正常导出持久化当时的 profile，不改写历史或批量迁移。带 profile 的官方 checkpoint 不能通过删除 profile 或降级依赖来兼容早期 SDK。`describe.prompt` 与 Run `prompt_manifest` 仅有界消费和验证，不成为上层投影。

### Session 行为指引

除产品身份外，Agent 还约定模型在本机写出什么命令、交付哪些结果，以及何时向用户说明进展。两类段组合进同一个 `PromptProfileV1`：ABI 的模型是逐条独立编辑，组合即拼接。`src/agent/session/prompt.zig` 唯一持有该组合与 profile setter 调用，身份段与行为段各是独立模块；fresh create 与 restore 走同一个组合后的基础 profile，用户指令段只在其后由运行时拼装追加。

- 行为指引通常用 `PROMPT_OP_ADD` 追加 `host:<name>` 段。唯一例外是 `metacodes:progress`。内核要求单步任务省略进展说明，与主会话首次调工具前说明做法的约定直接冲突，追加段无法消除原规则。MetaWork 因此用 `PROMPT_OP_REPLACE` 原位替换并负责维护这段文字。替换操作的 `order` 为 0，主会话以 host 来源渲染在原位（2200）。子代理和 isolated Skill 没有这个内核段，Core 会跳过替换。
- `order` 决定渲染位置（ties 按 id）。收窄既有规则的段排在被收窄的内核段之后：`host:windows-downloads` 取 1100，落在 `metacodes:using-tools`(1000) 之后、`metacodes:tone`(2000) 之前，两侧留出后续 host 段的空位。`host:outputs` 取 1200，细化工具使用规则，排在 `host:windows-downloads` 之后；不靠近 `metacodes:validation`(300)，避免交付被读成检查步骤。身份段和进展段的替换都沿用内核段的位置；
- 平台条件由 Host 侧决定，不写进段文字。`interpolate` 能替换 `{{platform}}` 却不能据此分支，所以按平台选段发生在组合处，非目标平台不携带该平台专有的建议，与平台无关的段在所有平台携带；
- 这类注入改变的是模型倾向，不构成保证，也不是能力或权限控制的替代品。必须被阻止的事情由 built-in tool 选择与 Task-owned `PermissionProfile` 决定，不靠提示段；
- 段文字进入每个 Session 的 system prompt，长度有真实成本：写成约束，不写成教程。

首个段是 `host:windows-downloads`（仅 Windows 构建携带）：联网取字节优先 `curl.exe`（`curl` 是 PowerShell 的 `Invoke-WebRequest` 别名，必须带 `.exe`）；确需 `Invoke-WebRequest` / `Invoke-RestMethod` 时必须带 `-UseBasicParsing`；多个文件合并为单条命令；Windows PowerShell 会去掉传给原生程序的参数里的双引号，所以发送 JSON 请求体时先写进文件，再用 `--data-binary @<file>`（或 stdin）传，不把 JSON 直接放进 `-d` 参数。依据是 PowerShell 5.1 的 web cmdlet 默认走旧 Internet Explorer 解析路径，本机安全软件会在该路径上按命令粒度弹出模态框并阻塞命令，无人值守场景直接挂起。指引降低写出被拦命令的概率；拦截是否消失取决于本机安全软件，不在 MetaWork 可验证的范围内，验收只固定“段按平台到达 provider 的 system 内容”，见[验证规范](validation.md)。

第二个段是 `host:outputs`（所有平台携带）：判断依据是用户要不要打开这个文件才能用上本轮结果，与文件怎样产生无关。要打开才能用的文件（网页、报告、表格、演示文稿、PDF、图表图片、视频，以及修改过的 Office 文档）用 `PresentFiles` 呈现；回复正文已给出的结果、用户只需审查改动的代码/配置/文本修改、过程文件（脚本、中间稿、临时数据、日志）不呈现；代码文件只在用户明确要求时呈现，网页属于成果；生成的图片或视频当素材使用时呈现用它做成的文件，其他方式生成的文件只在用户要的就是它本身时呈现。文件好了就呈现，本轮之后再改不必再呈现，因为 Host 在本轮结束时按文件当时的状态记录；呈现不要求也不表示内容经过检查，Skill 要求的检查各自进行；多个文件构成结果时全部呈现，同时好了就放在一次调用里，不规定顺序。生图、生视频保存成功即自动是成果，这一段不再提及，`GenerateImage`、`GenerateVideo` 的说明里只保留“自动成为本轮成果”。验收同样只固定“段到达 provider 的 system 内容且在所有平台出现”，模型据此呈现哪些文件不在验收范围内。

### 用户指令段

用户自己写的指令（全局 `~/.metawork/AGENTS.md` 与 Task 实际工作目录根部的 `AGENTS.md`）由 Product 读取，以指令文档（来源路径、正文、是否截断）交给 Agent。段的 id、order、段首文字与 `interpolate` 都由 Agent 决定，Product 只能整体替换这两份文档，不能写入任意段。读取范围、上限与失败分类归 Product。

编译期 Host 指引在新建和恢复 Session 中说明全局指令的路径与设置入口，文件缺失时同样提供。用户要求安装、而安装说明要求把规则加进全局规则文件时，Agent 直接写进 `~/.metawork/AGENTS.md`（安装说明点名其他客户端的文件时也写这里）：文件不存在就新建，已有同一来源的规则段就整段替换而不重复追加，其余内容保持原样。读写 `~/.claude`、`~/.codex` 等其他客户端配置须用户明确要求。该指引约束模型行为，实际工具授权由当前权限与执行边界控制。

- 两个 `PROMPT_OP_ADD` 段：`host:user-instructions-global`（order 10000）与 `host:user-instructions-project`（order 10100）。0.16.0-fork.3 实测内核段最大 order 仍是 `metacodes:env` 的 9000，两段排在所有内核段与 host 行为指引之后，项目段在全局段之后。验收以探针断言“渲染位置在所有 kernel 段之后”为准，不依赖这个数；内核出现更大的 order 时调高这两个值；
- 段首依次是标题、`Source: <路径>`、优先级说明（冲突时项目指令优先于全局指令）与“不改变安全、权限和审批规则，也不授予这些规则未给的能力”，随后是原样正文；截断时段尾注明只包含了前多少字节。正文与路径分别以 32 KiB 和 4096 字节为上限，路径不含控制字符，正文不含 NUL；路径规则以 `validInstructionPath` 公开，调用方读文件前逐份检查，一份路径不合格只影响它自己；最坏情况在编译期断言不超过 ABI 的单段、整份与段数上限；
- `interpolate` 恒为 0：用户文本里的 `{{...}}` 原样到达模型。置 1 会让未知占位符原子拒绝整份 profile，连身份段一起失效；
- fresh create 与 restore 只用基础 profile。用户指令只通过 idle-only 的 `Session.setInstructions` 安装，Product 在每轮 `prepareRun` 之前调用；已经开始的 Run 保持开始时的 profile；
- Core 整份拒绝 profile，所以针对文档增量的拒绝按“两份 → 只全局 → 只项目 → 都不带”逐级缩小，返回实际装上的文档，被拒的那份只是不出现。这段阶梯在执行进程内跑完，不来回过 link。会缩小的拒绝有两类：内容拒绝（`INVALID_ARGUMENT`），以及 profile 作为 durable Session state 计入的预算或资源上限（`CHECKPOINT_BUDGET_REQUIRED`、`RESOURCE_LIMIT`）。最后一级是建会话时已被接受的基础 profile：它的内容被拒属于依赖违约，poison Session；它因预算或资源被拒，只说明连基础 profile 也放不下，与其他拒绝一样原 profile 不变，返回 `InstructionsUpdateFailed`。`BUSY` 返回 `SessionNotIdle`；`OUT_OF_MEMORY`、`INTERNAL_ERROR` 返回 `InstructionsUpdateFailed`，原 profile 不变，与 restore 对同样状态的处理一致。`INVALID_STATE`、`CORE_ERROR` 与非法状态码或 diagnostic poison Session，并返回 `SessionPoisoned` 而不是 `InstructionsUpdateFailed`：前者表示 Session 已不可用，调用方不得在其上开轮；后者表示 Session 仍可用、沿用原 profile；
- 子代理与 isolated Skill 由 ABI 继承 profile，Host 不另行注入；
- restore 之后、下一轮之前的 manual compact 使用基础 profile，不带用户指令。compact 只生成摘要，这一差异可以接受；
- 跨执行进程只多一个 link 方法 `set_instructions`，请求是两份可选文档，响应是实际装上了哪几份；create 与 restore 的 link 形状不变。

## 6. Session 与 Runtime 生命周期

### 状态机

```text
Open.Idle
  → Open.Queued
  → Open.Running
  ↔ Open.WaitingUi
  → Open.Idle / terminal Run state

Open.Idle
  → Open.CompactQueued
  → Open.Compacting
  → Open.Idle / terminal Compact state

Open.*
  → Closing
  → Closed
```

`WaitingUi` 是仍在执行的同步 Run 子状态，不是可持久化 `suspended`。

checkpoint restore 不进入既有 Session 状态机：它先占用 Runtime 的候选 slot，成功且完成 report/description 对账后才产生 `Open.Idle` Session；失败或 shutdown 竞态必须释放 slot 和全部 Core/Host candidate。Product Control 的 `session_recovery_in_progress` 是 Task active operation，不是 Agent Session lifecycle。

Compact 的 `Queued / Compacting / Stopping` 不是由 Worker 直接覆盖同一个 phase atomic。Product Control record 分开保存 executor handoff、first-writer pending interruption 与三态 terminal publication；main thread 以 terminal 优先派生产品 phase。`published` 是 terminal linearization point，payload 与 diagnostic bytes 在 release-store 后不可修改；pending interruption 是 advisory control fact，在 terminal race 后即使被设置也不得改变真实 outcome。

### Agent Session 多模态输入

主模型明确声明图片输入为 false 时，Product 将各图片部分替换为原件引用和按需调用 `ViewImage` 的提示。支持或未声明时仍提交图片部分。纯图片首轮同样进入 Conversation。

Agent 的 `RunInput.multimodal` 接受有序 `InputPart`：非空 UTF-8 文本、带来源名称的非空 UTF-8 文本附件，或带 `ImageFormat` 的非空图片文件字节。图片格式为 PNG、JPEG、GIF、WebP；调用方负责图片文件字节与声明格式相符。允许纯图片及图文交错；既有 Text/Skill 语义保持不变。该入口不接受 document part、URL、路径、file ID、调用方 Base64 或音视频。Product 附件能力只消费其中 PNG、JPEG、WebP 及按[产品输入限制](requirements.md#53-task)接纳的其他文件的有界 UTF-8 原件引用，普通附件原件大小不作为模型输入大小。Product 按[附件准入规则](product-architecture.md#26-文件-attachment-staging)提供通过完整容器检查的静态原图或转换后的 PNG，按实际模型输入字节声明格式，并附 Task 本地原件引用文本，按照 attachment chip 顺序提供各附件的 part。用户提供文字时，其 text part 排在所有附件之前。GIF 与正文内图文交错仍只属于 Agent 公共能力，不据此宣称 Renderer 已开放。

调用方只需保证输入 slice 和字节活到 `prepareRun` 返回。Agent 直接从 borrowed 图片字节编码到 owned 标准 Base64，不额外持有一份 raw 副本；文本附件则在同一次 owned allocation 中加入固定的不可信资料声明、经校验的来源名称和字节长度，并与用户指令保持独立 `textPart`。全部输入通过官方 `textPart`、`imagePart` 和 `runMultimodal` 传入 Core，普通附件的 Task 原件引用是有界的不可信资料文本，路径指向保留的 Host-owned copy；Agent 按格式选择可用 Skill 或工具处理原件，文本可用既有 built-in Read/Grep 按需取内容。公共输入类型不暴露 SDK wire，也不增加 AgentCore ABI 或 Provider-specific document path。Provider 协议编码和 Core 模型媒体能力判断仍由 AgentCore 负责；Host 不导入 Account 元数据、不猜模型能力，也不丢弃媒体、自动重试或切换模型。

Core 的 Skill 输入不带 parts，用户为一条带附件的消息选择的 Skill 因此随 multimodal 输入以可空的 `selected_skill` 传入，只含两项目录事实：Core 的 64 位小写十六进制 `skill_id` 与 Skill 工具接受的调用名。Agent 在 admission 时按 Core 目录语法校验二者，不合规即 `InvalidRunInput`，不进入 Core；再把它渲染成本轮唯一的 Host context block，label 固定为 `Selected Skill`，正文是固定的英文说明加这两项事实，要求先调用该 Skill 再处理用户请求与附件。Skill 的显示名、说明、用户文字与参数一律不进 block：前两者是作者文本而非 Host 事实，后两者属于用户 part；由于语法排除了 `<`，block 不可能带上 Core 拒绝整轮的 system-reminder 标签。Core 把它接在 `currentDate` 之后、合成本轮用户记录开头唯一的 system-reminder，并写入对话历史；后续 Run 不再重复发送。Skill 仍由模型经 built-in Skill 工具按 Session 已绑定的 catalog 与 policy 加载，Host 不读取 Skill 正文，也不为这一轮收窄 policy。Skill 是否被调用取决于模型照做，Host 不伪造调用。用户选了 Skill 又引用了之前的内容、没有附件时，Core 的 Skill 输入同样放不下这条消息，Product 照这个方式交付：引用与正文合成一个文字 part，正文不再是 Skill 参数，block 结尾不提附件；Product 自己的记录仍是 Skill 消息。

继续一轮 Conversation 已经丢失的工作时（#701），Product 以专用的 `recovery` 输入准备 Run：`text` 是用户看到的那条消息，`note` 是 Product 用自己的安全历史写成的恢复说明，其中每一步工具调用的内容和结果是引用的数据，写法和取舍见 [Product 架构](product-architecture.md)。Agent 在 admission 时按 Core 的 context block 规则校验 `note`（非空 UTF-8、至多 64 KiB、不含大小写任意的 `<system-reminder` 或 `</system-reminder`），不合规即 `InvalidRunInput`；再以普通 `RUN_INPUT_TEXT` 交给 Core，把 `note` 作为本轮唯一的 Host context block，label 固定为 `MetaWork recovery`。它和 `Selected Skill` 一样进入对话历史与 checkpoint；Renderer 没有任何命令能为一轮写入 block，`note` 只由 Product 生成。

重试失败的模型请求时（#701），Product 以 `continue_history` 输入准备 Run，Agent 交给 Core 的是 `RUN_INPUT_CONTINUE_HISTORY`：各字段为规范空值，不带 Host context block，不调用 `rollback_for_retry`。实测（0.22.0-fork.2）它发出的请求体与失败前最后一次请求逐字节相同，经 checkpoint 恢复后也一样；Core 在失败的 Run 内自己重发断流时加进历史的那句说明因此也在其中。

Core 对空的活跃历史在准入前拒绝，返回 `INVALID_STATE`，不消耗 run id、不改 Session；Session 已中毒时返回同一个状态，两者都没有事件。Agent 不解析诊断文字，只在 `continue_history` 上区分：没有收到过这一轮的开始事件，而且 `describe` 给出已登记、`idle`、`last_run_id` 小于本次 run id 的同一个 Session 时，才认定为准入前拒绝，Session 保持可用，`TerminalResult.refused_before_admission` 置位，这一轮不导出 checkpoint；任何一项缺失或读不到都按中毒处理。Core 以 `BUSY` 或 `STALE_RUN` 拒绝尚未接纳的 `continue_history` 时同样置位。`INVALID_STATE` 在其他输入上的含义不变。输入种类和这个终态字段自链路修订 23 起。

单次输入的 parts 数、单图 Base64 上限和总 prompt 上限使用 canonical SDK 常量。Host 的总 prompt 核算包括用户文字、文本附件封装与正文、Base64 和 media type 字节；全部 text part 合计还受既有 `max_prompt_bytes` 限制。Runtime 的 `max_multimodal_input_bytes` 约束 owned parts 数组与文本/Base64 storage 的总分配请求字节，包括尚未完成 admission 的并发准备；它不表示调用方 raw bytes、Core Conversation、allocator overhead 或进程整体内存上限。Runtime 预算耗尽返回 `RunInputBudgetExceeded`，单次输入超限返回 `RunInputTooLarge`；均在 owned allocation 前失败。已开始执行的输入须在 Core 调用、相关 callback 和 abort 调用静止后释放。

Models 声明的模型事实（图片输入，以及 metadata 的 `max_input_tokens` / `max_output_tokens`）必须随执行配置冻结，并在 Session create 与 restore 时由 Host 填入 canonical `SessionHostConfigV1.model_capabilities`；不得仅保留在模型目录或 Renderer metadata。声明只覆盖同一 source、protocol 和 endpoint 路由中已经可执行的模型，任一事实已知即列入，图片输入包含明确支持与不支持；未知声明不伪造为支持，`image_input_code` 为 0 表示未声明。token 上限经 `ModelCapabilityV1.profile` 交给 AgentCore：`max_input_tokens` 是 provider 公布的完整上下文窗口，`max_output_tokens` 填入 profile 的 `max_tokens`，AgentCore 据此在窗口内预留输出、计算压缩与本地阻断阈值，Anthropic Messages 请求的 `max_tokens` 也取此值。输出上限只随已知窗口声明：AgentCore 在窗口内预留整份声明的输出，窗口未知时它落在内核默认窗口里（OpenAI 兼容路由为 128,000），输出声明得大就可能把窗口整个预留掉、每个请求都在本地停下，所以窗口未知时输出也交给内核默认。两项都不声明时 profile 为 null，只声明窗口时 `max_tokens` 填 0；超出 AgentCore 的 u32 范围时该项不声明，不夹紧，窗口因此未声明时输出同样不声明；没有任何事实可声明的模型不列入。能力表按 canonical ABI 的数量、模型名与唯一性限制验证，不能静默截断。每个默认 execution 与 Task attachment 持有独立副本；默认能力表变化分配新的 execution generation，既有 Task 保持原副本；同一路由的 `set_model` 使用已安装的表，换凭据本身不比较能力表；已安装的表对当前模型（Custom 要求连接即 source generation 不变）或改选目标的声明与当前声明不同时，通过既有 Session rebind/restore 安装当前表；其他模型的声明变化到下次建会话时生效，不热改在飞 Run。恢复使用当次已解析的路由声明，不根据历史 checkpoint 或模型名重建能力。此表是执行期事实，不新增持久化格式，也不授予工具权限。

`image_input_unsupported` 与 `image_input_capability_unknown` 只在本次 Run 含图片时作为 typed admission 拒绝，均映射为既有 Product cause `image_input_unsupported`；Session 保持 reusable。文本附件最终是普通 text part，不借用该 status。文本-only、Text、Skill 或其他 operation 不因认识该 status 而放行。当前 [ABI 消费合同](agentcore-abi-v1.md)不定义 document part 或文档能力拒绝 status；具体接受的修订由 canonical bundle identity 验证。非 OK result 的可读边界由 ABI 合同规定。附件历史保持由 Core 所有；MetaWork 不解析或重写 opaque checkpoint，不静默扩大 checkpoint 预算，也不删除输入以换取保存成功。Product 必须显式配置能够容纳满额模型图片预览、附件引用以及 Core Read 完整图片 JSON 的 checkpoint 单字符串限额；其余 checkpoint 总量、section 和数量预算继续有界，不能在运行时自动扩容。其他超限仍沿既有 typed failure 返回。

### 每 Run 时间上下文

日期采样、系统时区解析、日期文本和注入均由 AgentCore 拥有。Agent 只选择官方系统时间策略，不向 Runtime 注入时钟 callback，不通过 Application 或 Native SDK 取得日期与时区，不以 Host context block 提供日期或时区。普通文本与多模态 Run 在 Core 开始执行时取得本轮日期；排队和恢复后的新 Run 同样重新采样，一个 Run 内的工具循环使用本轮快照。Run 显式选择官方 `TIME_CONTEXT_SYSTEM`，`utc_offset_minutes` 为零；Host `context_blocks` 只在带所选 Skill 的 multimodal Run 上（含带引用的 Skill 消息）为上节唯一的 `Selected Skill` block、在恢复 Run 上为唯一的 `MetaWork recovery` block，其余 Run 为 null、count 为零。

Core 将日期写入本轮用户记录的 `currentDate` system-reminder，系统提示保持稳定；历史和 checkpoint 中旧 Run 的日期继续由 Core 消费，不由 Host 删除、重写或重放。Skill Run 按官方语义同样携带日期 block，独立 Completion 和 manual compact 不建立 Host 日期注入。系统日期的产品范围见 [产品需求](requirements.md#54-agent-交互)，验证责任与已知缺口见 [验证规范](validation.md)。

### 每 Session 规则

- 至多一个 in-flight operation；Run、manual compact、model/Skill/permission/用户指令 mutation 与 destroy 互斥；匹配 Run 的 abort 与文本 submitInput 是受调用静止屏障约束的并发控制调用；
- Permission rule update 不得改变 Task-owned PermissionProfile；Run 与 restore 使用 Task 当前已提交的 profile，profile 切换遵循 [UI request callback](#ui-request-callback) 的独立 mutation 合同；
- Session 已有 in-flight operation 时拒绝第二个 Run；追加文本只用匹配当前 Run 的 submitInput，不在当前同步调用期间再次调用 `session_run_input`；
- run ID 单调且与 Session 绑定；
- fresh/restore Session 可以分别接收 Product 提供的 Run、compact 与 UI request allocation floor；新 Run/compact id 必须严格大于各自 Product operation history 高水位，新 UI request id 必须严格大于 durable UI history 高水位，这些 floor 都不改变 checkpoint restore expectation；
- executor queued Run 的有界输入与身份由 Agent 先准备，实际同步 `session_run_input` 在 worker 执行时才进入 Core；不得把 Core BUSY 解释为会话内排队能力；
- queued Text/Skill input 在复制前按 Host byte limit、catalog identity 和参数数量拒绝，保证 executor 有界时输入内存也有明确上限；
- multimodal input 在任何 owned allocation 前校验 parts、文本附件名称与正文、全部文本和编码图片上限，并预留 Runtime 共享输入预算；预算覆盖并发 prepare、Queued 与 Running，失败回滚及终止释放均恰好一次；
- active Run 独占 Session Conversation；
- 每个正式 Session 在 `create` 与 `restore` 发布前均调用官方 `SessionControlApi.set_run_policy` 启用 AgentCore 的 `stall_gate`（`{"stall_gate":{"mode":"enforce"}}`，沿用内核默认阈值），防止重复无进展的工具调用持续耗尽轮数；调用失败时释放未发布 handle 并 fail closed，不把未配置 run policy 的 Session 交给上层；
- active compact 同样独占 Session Conversation；Host operation ID 在独立 compact ID space 中严格递增，pre-admission rejection 不消费 ID，admitted terminal path 消费 ID；
- callback context 与 Session handle 具有独立 lifetime guard；
- Run 返回不等于可以立刻 free callback context，必须确认 callback refcount 为零。

Agent 使用 bundle SDK 提供的精确 `ApiV1` table 作为可注入依赖，并显式接收 Zig `std.Io` 来实现 mutex/condition；它不导入 AgentCore 实现源码，也不建立 Adapter。`submit` 在持有 Session lock 时完成 bounded executor enqueue，避免 enqueue 与 close 之间出现未入队的悬空 `Queued` 状态。Core callback 在 `Closing` 后不得再取得新的 lifetime reference；已经进入的 callback 必须在 destroy 前归零。

callback 的校验、owned copy 与同步 UI 等待统一遵循 [Agent binding](#4-agent-binding) 的合同。

当前实现由 Product Control 预留 durable Run record、generation 与 terminal diagnostic buffer（Tool 记录随事件增长，不预留），再调用 `Session.prepareRun(RunInput)` 并把 Product Control-owned job 放入自身 bounded Executor。`RunInput` 只有 Text、typed Skill、上述 multimodal 与恢复四个分支；Agent 在 admission 时有界深拷贝整个输入，Skill argument JSON 只通过官方 SDK encoder 在同步 `SessionApi.runSkill` 调用边界内生成，旧 `session_run` 和 slash 字符串不进入 Agent。worker claim 后以原子 `starting` 状态调用 `Session.beginRun()`；成功后先发布 generation-bound `RunControl` 和 `running`，再调用唯一 latch-aware `Run.execute()`。`beginRun()` 失败会在同一 Session lock 下返回 typed completion disposition，Product Control 据此生成 pre-execution terminal payload，不再额外读取 Session snapshot。cancel/close/shutdown 在 `starting` 时只发布 first-writer pending termination，在 `running` 时取得 `RunControlLease` 后于锁外请求终止。Agent Runtime 不 enqueue、不停止、也不销毁 Executor。

checkpoint restore 的 expectation 必须使用 checkpoint description 的精确 `last_run_id / last_compact_id`；AgentCore 接纳了、却没有收下消息的 Run（消息太长）用掉它的编号，下一轮之前 AgentCore 一直把它报成最后一轮，对话的最后一轮仍是前一轮：Session 记住这个编号，导出时要求 AgentCore 报的正是它，记录里两个编号都存，恢复时按 AgentCore 报过的那个精确核对；接纳之前就被拒的 Run 不用掉编号；Product history 中 excluded operation 只进入 Run/compact allocation floor。AgentCore 可以因此在 restore 后跳过被 Product 消耗但从未进入该 Conversation 的 operation ids。durable UI history 独立形成 UI request allocation floor，使新 Session 不会复用已经解决或取消的 request id；UI request 不属于 checkpoint expectation。无 checkpoint 且 Product 确认没有 covered/pending history 时，Product 可以创建普通 fresh Session，并把全部 Product operation history 与 durable UI history 高水位分别作为对应 floor；Agent 不重放 Product history，也不把 excluded operation 写进 Conversation。

### Skill catalog ownership

Agent Runtime 的 catalog resolve 是同步 Core 调用；调用在哪条受界线程运行由 Product Control 决定。输入必须使用 Application 解析并注入的 canonical user home，以及 Product Control canonicalize 并按 Workspace identity、authority 和 epoch 校验的 Workspace root。查询必须显式区分 Workspace 与管理用途。Workspace 查询可以接收 typed additional sources，每项只包含 canonical root、USER/WORKSPACE scope、opaque source instance ID 与 signed source priority；Agent 使用官方 SDK 原样编码，不识别产品品牌、路径模板或勾选状态。Product 负责来源授权、固定根选择及按[产品需求](requirements.md#59-主界面与任务组织)设置来源优先级，默认来源优先级同时传入个人与项目默认来源字段；Agent 在文件系统访问前校验 SDK 数量与总 metadata 预算、文本和绝对路径，再检查传入根的 canonical directory 约束；传入根失效时整个查询失败，不静默丢弃来源。候选解析、范围优先关系、冲突与 winner 由 AgentCore 决定。

顶层管理 catalog 的 root 与 home 都绑定 canonical user home，epoch 为空，只接受 USER additional sources。Core 将 shared root/home 的默认源注册为 WORKSPACE，Agent 因而仅在管理用途内把个人附加源也编码为 SDK WORKSPACE，使个人来源在相同范围内按各自 priority 参与解析；真实 Workspace 查询仍保留 USER/WORKSPACE 编码，priority 在两类查询中保持不变。此适配不创建 Workspace、不改变产品个人归属或文件 authority，不重写 Core provenance、候选解析或冲突决议。Product 结合明确查询用途、已知来源身份及已授权管理目标判断归属，不能用管理查询中的 Core scope 推导项目文件权限。管理 lease 只由 Product Control 持有和释放，禁止借给 Session。AgentCore descriptor 由官方 SDK 校验后立即释放，Agent 只向上层返回两份彼此独立的线性值：

- MetaWork-owned catalog projection：只包含 revision、health、可调用 Skill 的产品字段与 bounded issue；不包含 raw JSON、catalog scope、物理路径、Skill body 或内部 policy；
- opaque catalog lease：内部持有 AgentCore handle 及查询用途、root/home/epoch/Runtime owner 绑定；只有 Workspace 用途可绑定 Session。每个 owned Host 引用由原 Runtime 消费一次；最后一个引用才精确调用一次 Core release，即使该调用报告失败也不重复释放。

projection 与 lease 引用的生命周期独立，释放 query owner 不使已经复制的 projection 或 Session 持有的原 snapshot 失效。Create、Agent restore 与 idle refresh 均须拒绝管理用途或其他 Runtime、Workspace、home、epoch 的 lease。Session 在成功 create/restore/idle replacement 时保留原 lease 和 grant IDs 的 owned 副本，失败保持原输入；Session close 收口自己的引用，独立捕获的输入继续保留原 query snapshot。来源集合不是 Session identity；显式 idle refresh 可以替换同一绑定下的 catalog。Skill policy 仍由 Product 根据稳定 skill_policy_key 编译为 concrete ID；Agent 捕获精确 default-deny grant 集合，narrow 只取该集合与当前 Host ceiling 的交集，不绑定更宽的当前全局目录。冷恢复可用 null catalog/policy，后续交互 Run 按 Product Skill 合同自动准备；同进程切换必须使用原 captured 输入或经明确收缩的副本，不能把丢失输入视为正常空能力。Runtime shutdown 阻止新 query，等待调用收敛并关闭 Sessions；任何仍存活的外部捕获引用继续触发 CatalogLeasesOutstanding，上层释放后重试 shutdown。Agent 不拥有启用 policy、持久 revision、UI 或文件监听。新建和恢复 Session 时，Host 通过 `permission_rules` 统一显式传入同一套固定规则集（拒绝数据目录写入、放行 `LoadPythonRuntime`，并路由读取、抓取与敏感词命令），完全访问下由 Product 对非安全上限的路由请求以 routine 直接放行。

可删除的内置组件来源必须随 query 提供进程内 source lifetime：调用方在查询期间保留其引用，成功 acquisition 由 Agent 再保留一次，直到对应 Core catalog 的最后一个 Host 引用被消费才释放，包括 Session 和同进程捕获的恢复输入。查询失败不留下引用；最终 Core release 报错仍遵守已消费 handle 的一次释放语义。回调只允许 thread-safe、nonblocking 的引用计数，不执行文件、分配、Product mutation 或 Agent 重入。该引用不编码到 SDK、checkpoint、Task 或 Session 持久数据，也不授予来源解析或 winner authority。

本地 Skill 管理不改变上述 Agent 边界。Product Control package/inventory 层可以在 Application 授予的 personal root 与已授权 Manual Workspace root 内执行机械文件检查和事务，但不能生成 AgentCore handle、复制 catalog parser、决定 winner/conflict 或把管理 `install_id` 传给 Session。每次 import/reimport/uninstall publish 后由既有 bounded Executor 发起精确 scope 的 catalog query；只有 AgentCore 返回的 projection 才能把管理资产标记为 runtime ready/degraded。明确属于候选的 definition/resource/conflict issue 触发 Product Control filesystem rollback；query 本身暂不可用只产生 `pending_verification`，不能伪造成空 catalog 或成功。AgentCore 不需要 staged install API，也不承担下载、归档、provenance、导出或删除职责。

当前 Product Control 已将 catalog discovery 接入同一 bounded Executor。顶层管理 job 按 request generation 提交到独立 projection；Manual Workspace job 使用 Application 注入的 canonical home capability 和 Product Control-owned Workspace root/epoch query，主线程只提交仍匹配 Workspace id、epoch、request generation、authorization 和 Runtime 生命周期的结果，过期/取消结果立即释放 projection 与 lease。若 Manual Workspace 在旧 epoch query 尚未收敛时重新授权，Product Control 只记录一次 latest-epoch reschedule intent；旧 job 收口并释放结果后立即通过同一 Executor 发起新 query，不能因已有 job 而把已恢复授权的 Workspace 永久留在 unavailable。Manual Workspace current catalog 与每个 Task 的 pinned catalog 分离；创建 Task 时先复制并计入全局 projection budget，再同步借用 current lease 创建 Session。loading/unavailable 仍允许 text-only Task；此时 Task 没有 pinned catalog，其 Task-level catalog 固定投影为 uninitialized，不镜像 Workspace availability，后续新 Run 通过自动准备绑定 ready/degraded authority。只要 canonical home capability 可用，Session 仍保存同一 epoch，以便按 Product Skill 合同完成安全更新。

Automatic Workspace 复用同一个 Agent Session workspace 合同，不形成 AgentCore 新类型。Product Control 先以 null catalog 创建 owning Task/Session 并提交，再通过同一 bounded Executor 取得精确 root/home/epoch 的 Workspace catalog，只将按个人来源与 User policy 编译的 eligible resolved winners 绑定到 idle Session。Task 发布前失败仍回滚 Workspace record 和本次创建的空目录，此时不得留下 catalog job。不同 Automatic Task 使用不同 root；同一 Task 的后续 Run 继续使用原 Session/root。恢复保持 Core restore 的空 Skill authority，随后完成可用 Session 的初始准备；已有执行绑定在后续交互 Run 前按 [Product Skill 合同](product-architecture.md#24-skill-authority-与本地资产)自动准备，已接纳 Run 不热替换。非交互 Schedule occurrence 不启动此准备。Agent Runtime 不接收目录 store 或回收 capability；Product Control shutdown join catalog/Run jobs 并释放全部 leases 后，由 Application 销毁 Agent Runtime。

Product Control 的 typed Skill admission 在 `Session.prepareRun` 前同时验证 pinned catalog revision、pinned selection revision、skill identity、enabled 状态、参数数量、UTF-8、Workspace/Task epoch 和容量。RunRecord 保存 admission 时的稳定 Skill 身份、invocation/display 与参数副本；disabled Skill 在进入 AgentCore 前以 `skill_unavailable` 拒绝，AgentCore 的五类 Skill rejection 继续映射为独立产品 cause，不 poison Session、不自动刷新和不重放用户动作。

Skill 的产品准入、查询调度、管理事务与自动准备由 [Product Skill 合同](product-architecture.md#24-skill-authority-与本地资产)定义；命令、revision CAS、attachment token 与 Snapshot shape 由 [Renderer Bridge 合同](renderer-bridge-contract.md)定义。Agent 只接收已验证的 typed 输入，不消费 slash 字符串或管理资产路径。

每个 Session 拥有独立分配、存活到 Session release 的 `SessionControlBlock`。`RunControlLease` 用 closed-bit + atomic reference count 保活该 control block，并携带单调 `run_generation`；旧 lease 在下一 Run 复用执行槽后返回 `stale_run`，Run 自然完成后返回 `already_terminal`。Session close 先关闭 lease acquisition gate，再等待 Run、callback 和全部 control lease 归零；该 quiescence wait 不持有 Session/Product Control lock。`Run.execute()` 返回 immutable `TerminalResult`，worker 在释放 execution base lease 前将它提交到 Product Control admission 时预留的 write-once terminal payload。Product Control executor worker 入队前取得的 Task-owned stable record reference 归零前，所属 Task 即使已经归档也不得物理删除；Product Control 保留已受理的删除意图并在引用归零后完成事务；不存在只被测试消费的第二套公开 record-reference 协议。

### Close 顺序

下面顺序描述 Agent Session close 自身。Product 在调用它之前必须先停止 Task admission、收口 active Run/compact、等待 terminal event drain、checkpoint postprocess 与 worker lease settled；可复用 Session 的 checkpoint export 必须发生在 Session destroy 之前。随后 Product 才能排除未进入当前 Conversation 的剩余 pending history，并进入 Agent close。异常进程终止没有该机会，Product 在下一次冷启动按 durable coverage 归一化。

Agent terminal disposition 为 poisoned 时，Product 也必须使用这条唯一 close 顺序：先让产生该 disposition 的 operation、event、checkpoint 与 Product worker lease 收口，再 close/release Session，成功后才 detach 并进入 Product-owned Conversation recovery。close failure 返回的 Session disposition 是实际 attachment health；Product 必须保留相应 owner 与资源，不得把失败解释为 detach，也不得自动循环 destroy。

```text
1. close control lease acquisition gate and CAS Session state → Closing
2. reject new Run/compact and UI response
3. remove/cancel queued Run or compact
4. wake active synchronous UI wait
5. set first-writer-wins TerminationSignal if absent
6. request matching abort for active Run or compact
7. join active Product Control job and wait every abort call to return
8. wait callback refcount == 0
9. wait control refcount == owner only
10. call session_destroy
11. free Host callback/session state and mark Closed
```

规则：

- callback 内不得直接 destroy；
- abort stale/too-late 不跳过 join；
- `session_destroy` busy 说明 Host 顺序错误或 Run 尚未退出，不允许强行 free；
- double close、同一 Session/run ID 的重复 cancel 和 shutdown 竞态必须幂等；stale run ID 必须明确拒绝且不得触发 abort；
- Runtime 记录活跃 Session，只有全部 Session Closed 后才能 destroy；
- Runtime 记录活跃 restore、catalog 与 MCP calls 以及 catalog leases；Core Runtime destroy 前所有 in-flight call 与 Session 都必须归零，lease outstanding 必须明确拒绝 shutdown；
- Host shutdown 对全部 Session 执行同样状态机，不另写一条危险的快速路径。
- Host shutdown 本身必须串行化；并发调用不得重复 join executor、`session_destroy` 或 `runtime_destroy`；暂时的 destroy failure 必须可由后续显式 shutdown/close 重试，失败时不得强行 deinit。
- abort 的 raw status 即使是 stale/too-late 也要保留供 diagnostic/telemetry 使用，且 owned diagnostic 仍按 bundle release contract 释放。
- queued compact 由 Product Control 从 Executor 移除后调用 `cancelPreparedCompact` 并直接发布 pre-Core `aborted`；已由 Worker claim 的 compact 只登记 pending interruption 并通过 Agent typed cancellation 收口。两条路径都必须进入同一个 allocation-free、no-fail terminal commit，terminal 发布后才 release record references。
- `Closed` tombstone 保留到 owner 显式 `releaseClosedSession`，以支持幂等 close 和事后 snapshot；释放后指针失效且 Host slot 才可复用。Host shutdown 开始后禁止单独 release，由统一 teardown 持有所有权。

生命周期、并发 race 与 ownership 的验证归属和入口见[验证规范](validation.md#测试归属)。

## 7. TerminationSignal、TerminalResult 与错误传播

每个 Run 持有：

```text
SessionControlBlock (Session lifetime)
├── closed-bit + atomic control reference count
├── Session termination capability
└── close quiescence wait

RunControl / RunControlLease
├── active run_id
├── monotonic run_generation
└── requestTermination() → requested / already_requested / already_terminal / stale_run / session_closing
```

`TerminationSignal` 是 active Run 唯一可变的 first-writer-wins latch，并按 execution failure domain 分型：external interruption、callback failure、event-pump failure、event-consumer-notification failure。dependency contract failure、ABI status 与 validated StopReason 是 terminal facts，不伪装成 abort cause。`product/task/policy.zig` 是这些 Agent 公共 typed facts 到 Run/Compact phase、outcome 与 product cause 的唯一纯映射；Product Control 只执行 termination、terminal diagnostic 清洗与 write-once publication。

终止意图、abort 接受和实际结束分别表达。Host 进入 Core 调用交接区间不证明 Run 已准入；准入前的 `stale_run`、预算 preflight 的 `invalid_state` 等未成功回应不清除意图。有效 `starting` 上，本轮存在终止意图且尚未记录 abort OK 时，在事件入队之前登记一次匹配 Run/generation 的补发；已有 abort 在途时只登记 pending，等待其返回后再决定，最多一个 abort 在途且准入补发至多一次。Stop、RunControlLease、close 和 shutdown 共享该登记，close 不依赖 `cancel_requested`。匹配的 abort OK 是单调事实，后续非 OK 不覆盖它；无准入即返回或本轮结束后不循环补发。所有已登记调用仍须在下一轮、checkpoint 或销毁前静止。

`TerminalResult.terminationEffect()` 区分未请求、调用前阻止、实际 aborted、受控关闭、未按请求中止及未知；abort OK 本身不证明本轮已停止。Agent 独立保留 `first_host_failure` 的有界类型，不因控制槽已被较早 Stop 占据而丢失真实 Host 故障。因关闭合法拒绝或唤醒 UI/Host 工具 callback 的事实以 `controlled_callback_close` 单独保留，不仅凭 fatal 回应推造 Host 故障；真实解码、身份或接管故障仍按原边界收口。Host 工具的实际 fatal 回应也在 callback lease 内记录，参与 fatal 后返回 OK 的合同检查；已观察到的真实故障优先于控制意图。Core 返回 CALLBACK_FAILED 且没有真实故障或受控关闭事实时，才以非 UI callback 故障提供后备归因，不覆盖已有事实。Product 的归因与恢复入口以 [Product 架构](product-architecture.md#31-产品视图与执行推进)为准。

wire abort reason 只作为 AgentCore 中断机制。`TerminalResult` 同时保留 typed/raw ABI status、typed/raw StopReason、typed/raw abort status、最终 termination latch、completion-time Session disposition，以及 bounded owned diagnostic。诊断只解释终态、不参与判断：Agent 按完整字符截断，并把 Core 给出的非 UTF-8 字节替换掉，Product 收到的始终是合法 UTF-8；Compact 的诊断相同。产品 `RunOutcome` 与 durable cause 只由 Product Control 映射。Renderer transport 不是 active Run cause，不得写入 Agent termination latch。

`TerminalResult.file_changes_lost` 是 monotonic、per-Session observation fact：只要任一 classifier-confirmed `file_changes` event 因单事件编码上限、decode-owned-copy 容量或 event-pump admission 容量未被完整保留，就置 true 并保持至 terminal publication。它不把成功 Run 改成失败，也不允许伪造或补采记录；Product 在固定 terminal drain 后据此把已有 `collecting` observation 收口为 `incomplete`。没有任何 typed observation 且没有已知丢失时继续投影 null；发生已知丢失时即使零记录也必须建立 incomplete observation。

### 结构化模型错误

`TerminalResult.model_error` 是本次 Run 的可空、有界、自包含模型错误观察，保留官方 category、code、type、message、HTTP status、request id、retry、retry-after、attempts、truncated 和 Run identity。SDK parse owner 在 callback 内释放；错误值不借用 SDK、Session 或 Runtime 存储。其固定容量由 Agent 错误值实现唯一拥有，对应 canonical lock 固定的上游 `Model failure detail` 合同，并由现有 canonical Host probe 的长字段场景验证。超出接受容量明确拒绝，不二次静默截断或自动扩容。

Agent 在现有 Session mutex 内捕获至多一条详情。payload identity 必须匹配 callback Run，且详情必须先于 terminal `run_state`；terminal 仅为 `completed | failed | aborted | poisoned`，`finalizing` 只关闭输入窗口。重复、错 Run、terminal 后到达或已识别详情违反容量约束均沿 dependency contract/fatal 路径收口。SDK decode、UTF-8 和原始事件预算失败继续遵循既有 callback 失败语义。详情不进入产品 event pump，也不单独推进产品终态。

Core 返回并完成既有静止与 ABI 结果校验后，Agent 必须在最终 failure/disposition 收口、输入计数发布、Run 完成和 Session 回到 idle 之前对账：合法 `OK + API_ERROR` 必须恰好对应一条详情，其他合法 OK StopReason 不得携带详情；缺失或矛盾形成 dependency contract failure 并关闭后续准入。非 OK 返回不读取未定义的 StopReason。最终 dependency contract failure 时详情必须为 null；已捕获合法详情后发生普通 callback 或非合同违约的 ABI 失败时，必须保留详情作为补充观察，实际终态仍由既有失败规则决定。既有固定格式 callback 拒绝事实解释违约，不拼接模型错误正文。

`failure == null` 不表示 Run 成功，合法模型失败可为 `OK + API_ERROR`。只有该合法组合才将详情作为模型失败终态的解释。`retryable` 不证明整轮重放安全；attempts 只描述最终失败请求的实际尝试，不证明全部重试已耗尽；为 0 表示输入放不进模型窗口、Core 没有发送，此时没有 HTTP status，Run id 仍被占用，照常导出 checkpoint。category 与自由文本不构成 Account 授权、余额或 Models authority 的判定，模型服务权限也不是工具 Permission。HTTP 200 的流内错误与不对应失败 HTTP 请求的 output limit 均可合法出现。

错误值可按值复制，其 view 仅借用所属值；移动、修改或释放后必须重新取得 view。整个 `TerminalResult` 仍保持 owned diagnostic 的单一所有者和恰好一次 deinit 约束。捕获槽在结果转移或放弃后清空，下一轮独立初始化，不建立最近错误缓存或 checkpoint 字段。Product 的按值接收、终态优先级与 Host credential 清洗由 [Product 架构](product-architecture.md#31-产品视图与执行推进)定义；展示、wire 与历史由各自 owner 的合同定义。上游脱敏不等于任意自由文本均可发布，原始详情不进入日志或产品 event pump。

### callback 内失败

event validation、copy 或同步入队失败：

```text
set typed TerminationSignal if absent
→ return EVENT_FATAL
→ session_run_input returns non-OK callback status
→ Host releases diagnostic
→ Run = failed
```

此路径不读取 `RunResult`。

Agent 在所属 Session 的锁内保留本 Run 首次 callback 拒绝的 typed 边界、类别、身份匹配与有界计数；采集使用固定字段，不分配、不在 callback 中写日志或文件。不可关联的历史首因保持未知。Task 独立保留首次事件应用拒绝与终态 drain 发现的未闭合片段事实，后者不覆盖前者。它们只表示各 owner 同步边界内最先保存的观测，不建立跨线程因果顺序，也不改变 termination latch、outcome 或 disposition。Control 在既有终态诊断与主循环安全日志出口输出 enum、计数及由已验证 canonical manifest 派生的 artifact 身份，不记录 callback 正文、private reasoning、工具参数或原始外部身份；容量不足只标记诊断不可用或截断，不制造新 fatal，不扩展 Bridge、Snapshot 或历史 schema。

### notification、projection 与 Renderer transport

Product 对精确 Bash input 的 command/description 和前台 `metacodes.bash-result.v2` UTF-8 stdout/stderr、完整性标记、非空 i32 exit_code 做有界展示转换。未知版本、其他 encoding、缺字段、解析预算耗尽或原始内容截断时不解释结果，仍保留安全原始详情；转换不参与 Agent 执行、状态推断或文件变更判定。退出码为零不等于 Run 完成，未捕获输出不证明目录为空。解析后字段再次经过 Host credential 清洗。

event 入泵后 ownership 已经转移给 Agent event pump。`EventReadyNotifier` 只返回 `scheduled`、`already_pending` 或 `unavailable`；Application 使用原子 pending gate 将重复 Native `services.wake()` 合并为 `already_pending`，并在调用 Product Control 固定 drain 前清 gate，避免 producer 与 consumer 交错时丢 wake。Agent 对 `unavailable` 按 composition 提供的 retry interval 和 deadline 同步重试；deadline 耗尽后 callback 才返回 fatal 并记录 typed `event_consumer_notification_failure`。失败不会撤销已经完成的 pump ownership transfer，事件仍由 pump 负责释放或交给 canonical consumer。

callback 返回后的 Product 事件核算必须先于有界内容保留。Tool 记录、过程记录和输出因全局历史额度不足而未能保留时只使记录不完整，不请求 Agent 终止或覆盖真实执行结果；完整事件的 segment 字节、状态与输入采纳仍按原事实核算。真实协议违约必须覆盖先前的容量缺口并请求终止；allocator failure、非法可信回执及其他非容量 Host 失败也必须终止，不得伪装成可忽略缺口。Product 在 terminal drain 后独立发布记录完整性与真实 outcome；其有界保留不改变 Core 执行、checkpoint 或已发生的 Workspace effects。

AgentCore tool event 的 raw `id` 只在 Product Task 应用当前 event 时用于计算固定长度 SHA-256 correlation key；raw `id` 不保存在产品历史。后续 progress/result 使用同一 digest 关联 Tool record。callback-scoped projection 以 Run 内唯一 activity order 生成稳定且不敏感的产品 tool `id`；`name`、input、progress 和 content 在进入 canonical projection 前统一清理。该 digest 不进入 Renderer wire，也不是第二个产品 tool identity。Renderer decoder 必须拒绝同一 Run 内重复的产品 tool `id` 或 activity order。

### Current activity 的依据与优先级

Product 以正式 terminal facts、terminal event-drain 窗口、自己的 active phase 和 typed Core phase 的顺序派生唯一 Current activity；不得按最近任意事件覆盖状态。正式 terminal 的 activity 为 null；worker 已发布 terminal 但尚未完成 event drain 时为 finalizing；排队、等待用户和停止由 Product phase 优先决定。普通 running 在第一次有效 Core phase 到达前为 starting，之后只消费通过 Run identity、transition sequence 和 phase transition 校验的 `run_state`。

Core phase 与模型活动观察是不同事实。可信 `generating` 内，有效非空 `thinking_chunk` 和通过输出分段验证的非空 `text_chunk` 分别提供最近已知 thinking、writing 活动；没有更具体观察时为 `waiting_model`，覆盖请求等待、推理、输出和工具参数生成。观察不承诺持续的模型内部阶段，不用于计算纯思考时长。连续 thinking 增量更新 Run 的过程版本，正文按原规则发布；通用 `progress` 不覆盖活动、工具数量或发布 revision。Core 的工具、等待用户、重试、压缩、收尾阶段优先于内容观察，嵌套内容不改变父级执行阶段。

模型活动范围在新 Run、新 turn、离开 generating、有效新内容流开始、`stream_done` 或 Product 等待/停止/终态边界清空；同 phase、同 turn 的有效重复快照不机械清空。`output_segment_begin` 可重置观察，但不建立 writing；`segment_end` 只定性内容，不猜下一阶段。已闭合 final/partial response 可在无 Core phase 或可信 generating 中进入 finalizing；commentary、continued、discarded 不表示 Run 收尾。Core finalizing/terminal observation 只进入 finalizing，正式产品终态仍等待下面的 event-drain barrier。

Core 活动依据的可信度独立于上下文、retry 详情等通用 observation 诊断。拒收影响当前 Run 的无效身份或 phase 快照，或对应 tool_start/result 更新后出现快照数量与 running 记录数不一致，才使该依据失效；不能在先发快照与后发公开事件之间、仅凭时长或因忽略重复/过期 sequence 判定失效。记录数只检测一致性，不成为正式工具数量来源。失效后停止呈现旧 Core phase、数量、类别和 retry 详情，清空旧模型活动；普通 running 从 waiting_model 接纳新的合法内容活动，Product 生命周期和 drain 仍优先。保留已接受的身份、sequence 和 phase 校验历史，后续合法新快照恢复依据并重置模型活动范围；拒收事件不重放，不放宽原有校验或 fatal/termination 路径。容量与安全失败仍按原合同终止。

executing_tools 的数量只取同一有效 `run_state.in_flight_tools` 集合，空集合按未知数量处理。它表示尚未闭合的工具调用尝试，不保证实际并发、已 dispatch、权限通过或尚未在预取路径完成；Tool record 的 start/progress/result、历史记录数量及内容不得覆盖这个集合或 Core phase。retry_notice 只丰富当前 retrying phase 的有界详情，不能独立建立重试阶段；有效 phase 离开 retrying 或进入新 turn 后详情失效。压缩结果只更新 Conversation observation，不能替代 Core 的 phase 退出边界。

Product Task 将 `thinking_chunk` 保存为有界、脱敏的独立过程记录，依据 Core 的 `thinking_discarded` 撤回同次尝试的块。实时尾部和分页明细遵循[过程投影合同](renderer-bridge-contract.md#process-page-command)。Agent 在 callback 内校验已声明 output segment 的单一 open、begin/end index/turn/group/原始 UTF-8 bytes 配对及 index 严格递增；允许跳号，不附加 retry-group 关系。只有锁定 ABI 明确保证的约束才能成为违约。段外 `text_chunk` 是合法公共投影，来源不可区分，不能一律拒绝或伪造 frame。Product 将其保留为独立过程内容，从第一个 chunk 起占用现有 output part 序号并安全 provisional 投影；尚未清洗的后缀留在 Host。在下一次 begin 之前或 terminal drain 时，完整清洗并原子提交 commentary，不能并入最终回答。`assistant`、open segment 与 continued group 使用同一个 per-Run byte budget，credential 清理继续只重扫未决后缀；`discarded` 原位清除，`continued` 只合并同 group，`commentary/final/partial` 关闭 group 前先完成所有 fallible reserve，再原子进入 canonical assistant。每个非空 closed commentary group 额外提交一个有界累计 byte end；这只保留产品叙事边界，不复制 raw AgentCore index/turn/group 或事件时间线。Run terminal publication acquire 后，Application 只安排 main-loop调用；`Product Control.drainAgentEvents()` 在事件数和墙钟预算内消费，并观察 terminal publication；只有 terminal 对应 Session 的待消费数为零且取出事件处理完毕后，才调用 Product Task state 同时发布产品可见 terminal phase/outcome/cause、折叠 completion-time Session disposition、提交最终安全 assistant 尾部并关闭该 Run 的 event ingestion。Run 与 compact 均采用此按 Session 的屏障，不等待其他 Session 停止产出；同一 Session 的下一项操作须等待当前操作事件收口。预算耗尽返回主循环并请求后续 wake；每一遍消费遇到的 durable boundary 合并为一次整份历史提交，在该遍返回、terminal 收尾之前完成，某个事件被拒绝而须终止 Run 时，先提交它之前已应用的事件再请求终止；进程异常退出最多丢失最后一遍已消费、尚未提交的事件；生产者静止后的 shutdown 可重复有界 pass 处理有限尾部，资源释放仍须等待尾部收口。closed continued 在 abort、max_turns 或后续流打开失败时可以合法成为尾部；Product 保留为 partial 回复，真实 outcome 仍由执行事实决定。非 OK 中断留下的 open segment 与事件交付缺口不由 Product 反推 Core 违约；Agent 在成功返回时检查未闭合 frame，Product 只处理已交付内容的安全保留。raw terminal publication 本身不能替代这次 drain barrier。barrier 完成前新 Run admission 仍以当前 Run 未结束处理，close completion 和 Task 物理删除也必须等待该 Run 的事件流完成收口；Agent 的 terminal phase observation 在该窗口只投影为 `finalizing`，不能抢先形成产品终态。barrier 后仍到达的 event 属于合同违约；仍开放的 Task 必须关闭 owning Session 并终止可能已经开始的后续 Run，不能只对已经 terminal 的历史 Run 重发无效 termination。上述状态只存在于 Product Task aggregate，不形成第二份 terminal 或 assistant 内容；Product Control 保留事件泵、提交与 revision 编排，并以 callback-scoped capability 提供 bounded projection 与 credential 清洗。

Bridge 异步 payload 必须是 owned copy 或显式 ownership transfer。Native SDK 在 platform loop 上串行执行同步 Bridge handler 与 `app.stop`；Application 先关闭 ingress，用 callback lease 计数断言 quiescence，再依次收口 Product Control 与 Agent 并 detach Product Control。Bridge retained JSON/batch 不借用 Product Control memory，因此在 Product Control deinit 后独立释放。

## 8. Event pump

### 固定路径

```mermaid
flowchart LR
    CORE["AgentCore / Tool Threads"]
    COPY["callback validate + deep copy"]
    QUEUE["bounded per-Session queues"]
    PUMP["Host main-loop pump"]
    PROJECT["Product Control projection"]
    DELIVERY["ProductDelivery revision + snapshot"]
    UI["React"]

    CORE --> COPY --> QUEUE --> PUMP --> PROJECT --> DELIVERY --> UI
```

### 队列预算

事件泵同时约束 global/per-Session count 与 bytes、单事件大小、control reserve 和每次主循环消费的事件数/墙钟预算；两个 terminal 观察之间的消费共用一次预算，跨 Session 保持公平。时间预算在事件处理边界检查，不打断单次同步提交；精确容量由实现和测试拥有。

默认单事件预算必须容纳 canonical SDK 允许的完整单图 Base64 和有界 JSON envelope；global 与 per-Session byte budget 在扣除 control reserve 后也须可准入该事件，并保持有界和公平调度。`Read` 的完整图片结果仍由 Core 用于模型输入；Product 只保留经过精确格式识别的读取摘要，不把 Base64 投影到 Tool 详情、Snapshot 或产品历史，也不改写 Core 的结果或 checkpoint。

单事件尺寸超限继续映射为独立的 Product `event_payload_too_large`；事件泵临时饱和采用可取消背压，不再生成 `queue_capacity_failure`。后者仍可表达执行队列等既有准入失败，Renderer 不将这些原因描述为磁盘或产品历史存储已满。

### 过载语义

| 数据                            | 允许策略                                                                                  |
| ------------------------------- | ----------------------------------------------------------------------------------------- |
| `text_chunk`                    | 当前逐项保留；若后续按 Session/Run 合并，最终字节必须一致                                 |
| `tool_progress`                 | pump 逐项保留；Renderer projection 按同一 tool 覆盖旧进度                                 |
| `usage`                         | pump 逐项保留；Renderer projection 根据 AgentCore 事件语义累计或替换                      |
| diagnostics                     | 按明确配置采样                                                                            |
| tool start/result               | 不得静默丢失                                                                              |
| `file_changes`                  | 正常队列拥塞时背压等待；只有已确认该顶层类型的无法接纳尺寸或 owned copy 失败可降级并设置 `file_changes_lost` |
| UI request/response state       | 不得静默丢失                                                                              |
| run/error/cancel/terminal state | 不得静默丢失                                                                              |

正常消费期间，关键事件在队列饱和时等待空间，不能因消费耗时返回 fatal；等待不持有阻止消费、abort 或 close 推进的 Session 锁。普通 Stop 保持消费，不主动制造缺口。超过整个可用队列字节容量的单事件无法靠等待接纳，仍须明确拒绝，不能永久挂起。

消费者停止推进的 close/shutdown 必须在 join 前设置精确操作范围内粘性的停止等待状态并唤醒 callback；合法但未入队的事件标记本地缺口并返回 `EVENT_CONTINUE`，后续事件不重新等待，真实身份或协议违约仍拒绝。当前活动 Run 在 closing 中的合法事件仍完成接受校验，不能仅因 closing 返回 fatal。缺口沿有界 TerminalResult/terminal publication 交接，不依赖向饱和队列补写事件；已入队的所有权保持不变，新操作不继承旧状态。跨进程时，执行侧只在本 Session 已入队的事件全部发出后才发出 Run/compact 的 terminal，而事件只能发进消费者让出的空间；停止等待状态只解除生产者，不解除 terminal 对消费者的依赖。所以等待 Run terminal 的一方（包括 shutdown join worker）在等待期间必须继续消费事件。

Application 将 Agent 消费通知接入既有 RequiredWake，沿用非阻塞 request、pending 合并与交付；每轮预算耗尽仍有事件时请求后续 wake。通知 unavailable 表示消费路径关闭，解除队列等待并按既有控制路径请求取消，合法 `on_event` 返回 `EVENT_CONTINUE`；匹配 abort 可从 callback 调用。不要另建周期重试或通过 callback fatal 退出。RequiredWake 对底层通知合同违约的原失败处理保持不变。正文记录政策由 Product 合同拥有，本节不授权静默丢弃 text_chunk。

`file_changes` 是补充审查 observation，不是 Run correctness 或 Tool completion 的唯一事实。为避免协议合法但最坏可达约 16 MiB 的多文件 diff event 越过 Host 有界单事件上限并终止 Session，callback 先使用固定 1024-byte discriminator window 只确认一个完整顶层 JSON object 的 `type = file_changes`。确认后，单事件过大、owned decode/copy 容量不足，或单事件超过整个可用队列字节容量时，可以丢弃该整个 event、单调设置 `file_changes_lost` 并返回非 fatal；正常 count/bytes 拥塞与其他事件一样背压等待，不能把主线程同步提交造成的暂时饱和视为丢失理由。malformed、ambiguous、unknown 或任何非 file_changes event 仍按关键事件合同 fatal，不能借该路径吞掉依赖违约。AgentCore 发射侧无需被假定存在与 Host 相同的总事件保证；`diff_complete=false`、event `overflow/lost` 与 Host 本地丢失分别保留各自事实，最终都只使 Product observation incomplete。

按 Session 公平轮转，单一高输出 Session 不得饿死其他 Session。控制容量不能被文本增量占满。

Renderer 的 payload 容量、分块与清理由 [Renderer Bridge 合同](renderer-bridge-contract.md#2-productdelivery-与-snapshot-transport)定义。

## 9. Renderer reload 与重连

Renderer 从仍存活的 Host canonical Product projection 重建视图，重连时仍待决的 UI request 保持原 Session/Run/request identity；reload 或 detach 不终止后台 Run，进程退出后不恢复 active Run。原始 CoreEvent 在 Product 完成 projection 后释放，credential 不进入 Snapshot。

revision、Snapshot、连接隔离、容量与重试规则统一由 [Renderer Bridge 合同](renderer-bridge-contract.md#2-productdelivery-与-snapshot-transport)定义。Agent 不参与视图范围和运输，不因读取范围改变事件接纳、Session identity 或终态 drain 屏障。

普通 Run 的成功返回必须恰有一次 terminal；`STOP_ABORTED` 必须对应 `aborted`，成功 terminal 不得为 `poisoned`，实际 callback fatal 后返回 OK 是合同违约。其他 phase 与 StopReason 不建立完整映射；非 OK 不要求 terminal，terminal 已捕获后入队失败可以合法返回 CALLBACK_FAILED。

Agent 在发布结果和恢复准入前决定 Session disposition：terminal poisoned、已 starting 而非 OK 且没有 terminal 均禁止复用；准入前按 operation 静态表处理。starting + failed + 静态可复用非 OK 仅调用一次 describe：可信 idle 可复用，poisoned 或确认失败隔离；后台 job 导致 BUSY 时保留静态处置，不重试，也不声称已确认 idle。Run 与 compact 通过 `coreWasInvoked()` 提供调用事实，raw 返回记录只用于诊断。健康确认的单次 session_describe 是锁内只读例外：SDK 此调用不回调 Host，当前 Run 的操作槽和静止屏障仍被持有；Session 锁防止凭据更新和 close 穿过确认窗口。它不允许锁内 Run、abort、事件入队等待或 Product effect，也不扩大为其他 Core 操作的例外。

checkpoint 后处理交付更新后的 Session disposition；Product 在执行终态折叠后、解除后处理准入门禁前应用，按原操作和 binding epoch 对齐。该实时健康更新不改写已发布的执行结果和完成时快照。

## 10. RunResult 与 StopReason

`session_run_input` 的处理顺序固定：

```text
call ABI
→ validate typed function Status
→ checkpoint_budget_required: validate only the fields defined for that status and keep Session retryable
→ every other non-OK: release diagnostic, do not read RunResult
→ OK: validate RunResult layout, reserved bytes, checkpoint outcome/result flags and typed StopReason consistency
→ exhaustive Host mapping
```

| StopReason                    | 当前 Host 状态                                                                                 |
| ----------------------------- | ---------------------------------------------------------------------------------------------- |
| `end_turn`                    | completed                                                                                      |
| `max_turns`                   | stopped / Product cause `max_turns`                                                                        |
| `aborted`                     | `TerminalResult.termination_signal` 由 Product Control 映射为 cancelled / interrupted / failed |
| `tool_error`                  | failed / Product cause `tool_failure`                                                          |
| `api_error`                   | failed / Product cause `provider_failure`                                                      |
| `tool_loop`                   | 带已达上限（`count >= limit`）的 `environment_fault`：failed / Product cause `environment_unavailable`，保留该 fault；否则 stopped / Product cause `tool_failure` |
| `checkpoint_budget_exhausted` | stopped / conversation_too_large                                                                       |
| `checkpoint_resource_limit`   | stopped / checkpoint_item_too_large                                                                       |
| `budget`、`backgrounded`      | failed / dependency_contract_failure（Host 未设置 Run 预算，也未请求转入后台）                 |

Run admission 使用 SDK 的 `MAX_TURNS_V1`，不另设产品回合阈值；它是依赖执行边界，不是用户对话次数额度。受控停止后 Task 可等待新的用户意图，但 Run 保持 stopped，不因此产生同步 `waiting_ui` 请求。

Run admission 同时显式授予 `stream_retry_budget`，由 Agent 单点选择并按 ABI 上限校验，不随模型、来源或 Run kind 分流。它只覆盖已接纳的流在已有可见输出后无答案中断——卡住、在 stop report 之前结束、连接断开；服务端声明的错误与本地解码失败不在范围内，仍按 `api_error` 收口。该预算独立于每个请求在尚未发起工具调用时本就有的那一次 re-issue：只发出可见文本便中断的请求由后者覆盖，已完成工具调用的中断取不到它，连续中断则已经用掉它，这两类才消耗预算。每次重新发起都会重新计费该请求的完整输入，因此取值保持保守，只随连续中断的证据调整。被丢弃的那次尝试由 `discarded` segment 原位清除、`thinking_discarded` 撤回思考，并由 `retry_notice` 通告；Product 不保留被丢弃的正文。

每种 operation 按官方合同决定 result 的可读字段，不能从全局 status enum 推断合法性；已定义 Run 返回状态上的两个 input counts 均须验证。未知 status、其他 operation 的 status、未知 enum/flag 或跨字段矛盾均按 dependency contract failure 收口。

MetaWork 对 bundle SDK 的 typed StopReason 使用无 `else` switch。unknown raw code 必须在 SDK validation 层失败，并在 diagnostic 中保留 raw value。

ABI status 的 `checkpoint_budget_required` 表示 Run 未 admission，Host 只读取其合同明确允许的 `checkpoint_outcome_code`、`result_flags`、`durable_usage_bytes` 和 `required_checkpoint_bytes`，并保持 Session 可重试。Core 同时用这个状态报告单轮输入与累计余量不足。Host 按已选模型实际接收的内容计量正文、文本附件包装、原件引用和已知上下文块。内联图片计入含填充的 Base64 字节及 MIME；明确不支持图片的模型计入现有 ViewImage 提示。Run 准备时按实际绑定重新计量。若拒收后 Core 持久用量、可确定的输入下界、结果上限与预留之和已超过 hard，Product 判为对话过大。Skill 展开的实际字节数由 Core 决定，证明累计超限时只计已知下界。其余拒收保留双重原因。当前 Core 的 required 字段可能只是 hard + 1，日志保留其原值，界面不据此推算差额。manual compact 与 idle Session Skill mutation 也分别按自己的 operation-specific status set 接受该 status，当前操作失败但不污染 Session；不能因为 status 属于 当前 SDK typed enum 就跨 operation 接受，也不能把某个 operation 的合法 status 当成 dependency contract failure。`resource_limit` 与 pre-admission `invalid_argument`、`busy`、`stale_run` 一样不污染 Session；一旦 Run 已 admission，`out_of_memory`、`core_error`、`callback_failed` 或 `internal_error` 会 poison Session。Host 在这些状态后拒绝新 Run 并要求关闭或重建 Task 的 AgentCore Session，不能提供虚假的原 Session retry。

checkpoint export 与 Session describe 各自维护独立 disposition。describe 的 `context` 中的占用和窗口随 checkpoint 候选交给 Product 作为当前 attached Conversation 的用量读数，不另发调用；候选能否提交不影响读数，没有候选就没有读数。只在模型答复过的一轮或改变了对话的压缩之后取：刚恢复的 Session 只有 Core 对消息的估计，不含系统提示词和工具定义（实测同一对话由 50023 变为 285），模型再次答复后才回到实际大小。因此审批模式切换、模型换绑等重新导出不取 describe 的占用，而是沿用同一模型的原读数。压缩后的占用也是这种估计（与压缩结果的 after 一致，实测 582），下一次答复后回到实际大小。export 中经 sink 本地原因交叉验证的 `checkpoint_io` 是可再生操作失败，保留旧 blob/descriptor 且 Session reusable；sink `FAILED` 用于 cancel 或普通 I/O 中止，`FATAL` 只用于 Host sink contract failure。`checkpoint_corrupt`、`checkpoint_unsupported`、`checkpoint_incompatible` 与 `logical_session_conflict` 属于 restore 侧语义，不是 export 合法结果。describe 的 `invalid_argument`、`resource_limit`、`busy` 保持 reusable。两条路径的 `out_of_memory`、`core_error` 与 malformed OK 保守关闭 Session 后续 admission；这是上游未承诺失败后 Session 状态时的 MetaWork fail-closed 策略，不宣称为 ABI 保证。`checkpoint_budget_required` 不是 export/describe 的合法结果，出现时走显式 dependency contract failure。checkpoint generation 是 opaque `u64`，允许零值且不推断单调性。shutdown/cancel 只能在 chunk callback 边界请求 `CHECKPOINT_IO_FAILED`；已提交 terminal 产品结果不被 checkpoint 失败改写。

restore 的 checkpoint 损坏、不支持、不兼容、逻辑 Session 冲突或已验证 source I/O 失败只失败本次 candidate；malformed OK、report/expectation 不一致或合同违约必须销毁 candidate 并 fail closed。source callback 允许短读，Core 必须持续读取到 EOF。

Agent sink 同时累计 total bytes、chunk count 与实际 streamed bytes 的 SHA-256，前两者必须与 export result 精确一致。产品 content hash 使用本地 streamed bytes 的 SHA-256；SDK 的 opaque `digest` 不解释为内容哈希，也不离开 Agent。

Product Control 在一处定义会话预算和导出边界。Product 的新建、恢复和换绑 Session 通过两种执行路径传递同一个九字段配置。累计 64 MiB，主动压缩线 36 MiB，本轮输入 8 MiB，单次请求 18 MiB，模型结果 4 MiB，工具及 MCP 结果各 2 MiB，审计和终态各预留 4096 B、1024 B。Core 裁剪旧工具图片的 16 MiB 线低于单次请求上限，后者为 Gemini 的 20,000,000 B 请求体上限留出协议序列化余量。checkpoint 的总量和每段均以累计预算封顶，仍独立限制字符串、消息数、块数和分块传输。历史 checkpoint 中已内联的用户图片沿原格式显示、恢复。命中任一上限只使本次 export 以可再生失败收口，不 poison Session；预算变化须有真实 export/restore 证据，长会话分布仍需持续采样，不得以放大上限替代证据。

`stream_done` 只表示一次模型流结束，不等于整个 Run 完成。只有 ABI status 与 RunResult 映射完成后才能发布 terminal product state。

## 11. Credential、Workspace 与工具安全

### Credential

- credential 的取得、授权与续期由 Account/Product/Application owner 负责，Agent 只消费其交付的执行凭据；
- composition 将 execution defaults 复制进 Product Control-owned process-local storage；该 storage 不进入 Task/Run canonical state，并在 Executor 与全部 workers quiesce 后清零；
- Session fresh/restore 只在同步调用期借用输入，Host 临时副本在返回后清零；Core 内部副本按锁定 bundle 合同持有；
- 不从 Renderer command 接收 key；
- 不写日志、event、snapshot、crash diagnostic 或持久化 view；
- Host 临时 buffer 在不再需要时及时清理；
- AgentCore 是否复制并如何清理 Session credential 以锁定 bundle contract 为准。

Agent 的 `updateCredential` 是官方 Session credential replacement 的唯一包装。只接受共享模型输入上限内、符合 Core 可打印 ASCII 要求的非空凭据；输入只借用到同步调用返回，diagnostic 不进入产品投影。它允许与 queued/active Run 及权限等待重叠，成功后 Core 后续发送及重试使用新凭据，已发送请求保留原副本。手动 Compact 的排队和执行阶段及独立 checkpoint 操作推迟更新，不能将 Run 并发许可扩大到未登记的 Core 操作。

更新使用 retained Session reference，状态锁只保护接纳和收口，不持锁跨 Core 调用；关闭等待更新和所有 retained access 静止后才销毁 raw handle。更新与非 Run mutation 的接纳必须串行。明确拒绝保留原 Core 凭据；未知 status、不允许的 BUSY 或状态违约形成 dependency contract failure，活动 Run 通过内部 typed 凭据失败信号终止并保留真实 terminal，不能伪造用户取消或 provider failure。更新不改变模型、对话、权限、operation identity 或已有工具执行。续期资格、Host 新旧副本及其安全退役归 [Product](product-architecture.md)，不由 Agent 推断 Account 或目录 authority。

### Workspace

Workspace 选择、一次性授权和 registry 事务由 [Product 架构](product-architecture.md#22-workspace-与-task-admission)及 [Renderer Bridge 合同](renderer-bridge-contract.md)拥有。Agent 只接收 Product 已授权、规范化的 Automatic 或 Manual Workspace 绝对路径，并再次拒绝空 component、`.`、`..`、尾随分隔符和临时根的词法逃逸。

路径校验不构成 symlink/TOCTOU 或 strict sandbox 保证；严格安全能力与验收范围以[产品需求](requirements.md)和[验证规范](validation.md)为准。

### built-in tools

- `src/agent/capabilities.zig` 唯一定义 built-in 产品子集的精确工具名与顺序，`AskUserQuestion` 不开放；Agent 将同一非空集合用于 Runtime 注册和 fresh/restore Session allowlist，公开 Session options 不允许调用方扩大或收窄；
- Product 与 Application 不持有 built-in profile、wire name 或 `allowed_tools`；bundle 能力只构成外部上限；
- unknown name、未验证名称和空集合使 Agent 初始化失败，不得静默编码为 `allowed_tools = null`；
- `WebSearch` 与 `WebFetch` 只是 AgentCore built-in 名称，MetaWork 不实现第二个 executor 或 provider-specific tool identity；
- `WebFetch` 按设计只产出文本，不是下载路径：参数只有 `url` 与 `prompt`，没有落盘路径，额外加的路径参数被静默忽略而不报 schema 错；非 ASCII 字节在交给模型之前被替换成 U+FFFD，结果过大时投影到的 artifact blob 里同样已被替换，字节在任何可观察点都不再存在。“把 URL 字节按调用方指定路径存成文件”是 MetaWork 当前没有的能力，提示段不得把 `WebFetch` 写成下载手段；
- Runtime catalog 与 Session allowlist 共同限制可发布工具；
- Provider 伪造未发布工具名必须 dispatch 失败；
- Session 使用 Task-owned PermissionProfile，映射及 mutation 规则见 [UI request callback](#ui-request-callback)；
- 默认 Bash 是非交互 shell，不使用 PTY；
- stdout/stderr/exit code 有界或通过后续对象引用展示。

## 12. 反向控制

### 当前有效路径

```text
React stop command
→ Native SDK main thread handler
→ validate Session/Run
→ set TerminationSignal.interrupted=user_cancel
→ session_abort(run_id)
→ join synchronous run
→ publish terminal state
```

stop 不进入普通 FIFO，也不等待插话回执。abort 只请求中断；UI 必须等待真实 Run 返回后才能显示 terminal state。

Manual compact 的反向控制遵循同一产品原则，但使用独立 identity 与 ABI entry：

```text
React stop compact command
→ Native SDK main thread handler
→ validate Task active operation + compact operation ID
→ publish first-writer pending interruption
→ remove queued Executor job and publish pre-Core aborted
  OR session_abort_compact(operation_id) after Worker claim
→ join synchronous compact
→ allocation-free write-once terminal publication
→ publish typed compact terminal history from canonical snapshot
```

Compact abort 同样不进入普通 FIFO；accepted cancellation 最终必须由 `session_compact` 返回 `STATUS_OK + COMPACT_ABORTED` 才能发布 aborted，acknowledgement 本身不构成 terminal product state。`too_late / stale_compact / invalid_argument / invalid_state` 仍等待并独立验证原 compact result；只有 abort `STATUS_OK` 与非 aborted terminal 的组合属于 dependency contract failure。Compact terminal publication 直接成为产品 terminal fact，不复制 Run 的 event-drain barrier。

当前 Run 插话只通过绑定 Run identity/generation 的 Agent 控制 lease 调用官方 submitInput，Core readiness、并发登记与收尾 barrier 遵守本合同的 Session 规则。Agent 不调度后续 Run；Product 负责有界原文、正常完成后确定未采纳输入的一次接续准入及取消，详见 [Product 架构](product-architecture.md)。安全历史、审批和响应丢失对账由该合同及 [Renderer Bridge 合同](renderer-bridge-contract.md)定义。executor queued Run 仍按原 admission 工作，不能把该调度状态当成插话 readiness。

## 13. Shell 边界

`ShellPolicy` 只决定 AgentCore 的 Bash 执行方式；正式值 `.unrestricted` 不表示 root、不绕过 OS 授权，也不等于 `PermissionProfile.full_access`。Product 的审批模式与 Shell policy 分离，未开放的 SDK 模式不形成产品能力或 Sandbox 承诺。

Bash 使用隐藏的非交互子进程，有界捕获 stdout/stderr，并支持 exit code、timeout 与取消；不提供 Terminal Emulator、PTY/ConPTY，TTY-only 程序须拒绝或明确报错。平台行为与验收见[验证规范](validation.md)，进程及故障域见[高层架构](architecture.md#5-部署状态与故障域)。
