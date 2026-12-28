# MetaWork 日志合同

> 状态：运行日志的记录格式、隐私边界、存放与保留、写入可靠性、多进程关联与用户获取的 source of truth

本文定义 MetaWork 的运行日志：每个进程把状态变化与失败按统一格式写入本机文件，供用户交给开发者还原现场。日志是诊断证据，不是产品历史、审计记录或用户可见状态，任何产品行为都不得依赖日志内容。

Foundation 的定位与依赖规则见[高层架构](architecture.md)，源码 owner 见[工程结构与所有权](project-structure.md)，验证责任见[验证规范](validation.md)。

## 1. 目的与范围

日志回答四个问题：发生了什么、按什么顺序、在哪个进程和哪次运行、处于什么版本与环境。它覆盖：

- 界面进程（Application、Bridge、Product、Account 等全部 Zig owner）；
- 执行进程（Application 的执行半边与它对 AgentCore 结果的处理）；
- Renderer 的运行错误（经 Bridge 交给界面进程记录）；
- Native SDK 运行时的生命周期事实（由 Application 记录，见 §11）。

不在本合同内：进程崩溃记录（`fault`）、卡死检测、调试符号、自动上传与遥测。日志不得自动离开用户设备；只在用户主动发送反馈或导出时离开本机（§12）。自动外发只有运行错误和上次非正常退出的静默上报，两者都不含任何日志行，也不带账号凭据：运行错误只发送 Run 模型错误的分类、错误码、HTTP 状态、请求 ID、尝试次数与所用模型；上次非正常退出只发送其 owner 写下的崩溃摘要；两者都附版本、构建类型、系统、架构和 AgentCore 版本，不含错误消息原文或会话内容。用户可在设置中关闭。范围以[产品需求](requirements.md#58-桌面能力)为准。

## 2. Owner 与模块边界

- **Foundation `log` 合同成员**定义记录模型、级别、事件名规则和日志字段的值类型（含 §5 的专用类型）。它是纯合同成员，任何 owner 都可消费，用它产生记录。
- **Foundation `log` 引擎成员**负责队列、写入线程、文件轮转与保留清理。它是引擎成员，只有 Application 可消费。
- **Application** 在每个进程启动时安装日志：
  - 选择目录，生成会话标识，写入启动头；
  - 把会话标识交给执行进程；
  - 关闭 Native SDK 运行时轨迹文件（§11）；
  - 在退出期限内刷写（§8）。
- **业务 owner** 只记录自己拥有的事实：自己状态的变化、自己操作的失败与结果。不得替其他 owner 推断或补记，也不得为记日志去读取其他 owner 的内部状态。
- **向界面返回失败的操作**：
  - 由把具体错误转换成界面状态或原因的 owner 在转换处记一次，带操作、阶段、错误名、`origin` 和关联标识。
  - 在工作线程上发生的失败，要把阶段和错误带回主线程，按界面最终得到的状态记录。
  - owner 把失败作为错误交给 Bridge 时不另记，由 Bridge 的命令失败记录；Bridge 正常返回业务结果时不记。
  - 用户取消、目标已变、请求已过期、容量已满或正忙这类正常结果不记为失败。
- **Bridge 与 Renderer**：Renderer 只上报自身运行错误，Bridge 负责接收、限流并交给 Application 写入（§10）。
- 反馈附带的日志、导出与"打开日志文件夹"的用户入口属于产品反馈机制（§12）：Application 的反馈协调器负责刷写、读取和打包，Product 反馈 owner 决定报告怎样成包。Renderer 不拼接路径，也不读取日志内容。

## 3. 记录格式

日志文件是 UTF-8 编码的 JSON Lines，每行一条记录，以 `\n` 结束。每条记录包含以下字段：

| 字段 | 含义 |
|---|---|
| `ts` | UTC 时间，RFC 3339，精确到毫秒 |
| `level` | `error`、`warn`、`info`、`debug` 之一 |
| `proc` | `ui`、`execution`、`launch`、`renderer` 之一 |
| `pid` | 写入该记录的操作系统进程号 |
| `tid` | 产生记录的线程号；Renderer 记录为 0 |
| `session` | 本次应用启动的会话标识（§9） |
| `seq` | 本进程内从 1 起严格递增的记录序号；缺号表示有记录被丢弃 |
| `event` | 稳定事件名（§4） |
| `fields` | 该事件的有类型字段对象，可以为空 |

- **记录长度**：单条记录不超过 4 KiB。超长时截断 `fields` 中最长的值，并加上 `"truncated": true`，不得拆成多行。
- **启动头**：每个文件的第一条记录是 `log.header`，包含：
  - 产品版本、构建时提交号（`build_commit`，本地构建无法确定时为 null）、构建类型（分发、开发、自动化）与 Zig 优化模式（`optimize`）；
  - 操作系统名称与版本、处理器架构；
  - 执行进程另记 AgentCore 版本、ABI revision 和本次会话内从 1 开始的启动序号 `process_number`。

  启动头只包含进程启动时即可得到的事实，任何字段都不得等待界面或其他进程。轮转产生的新文件同样以启动头开始。
- **丢弃说明**：写入线程恢复写入后的第一条记录之前，必须先写一条 `log.dropped`，说明丢弃的条数与时间范围。

## 4. 级别与事件

### 4.1 级别

| 级别 | 用途 |
|---|---|
| `error` | owner 的操作失败，且没有自行恢复 |
| `warn` | 失败已被降级、重试或回退，功能仍可用 |
| `info` | 状态变化、生命周期节点与结果 |
| `debug` | 排查细节，只在详细诊断模式下写入（§6） |

默认写入 `info` 及以上。失败事件必须带 `origin` 字段，指出该由谁处理。级别仍按操作结果和恢复情况决定。

| `origin` | 含义 |
|---|---|
| `internal` | MetaWork 自身的问题 |
| `external_service` | 按外部服务合同判定为该服务的问题 |
| `environment` | 用户本机环境的问题，如磁盘、网络、文件占用或浏览器 |
| `user` | 用户自己的操作 |
| `unknown` | 无法归类或结果未知 |

owner 在自己的分类函数中逐个写明每个错误枚举值对应的 `origin`。记录同一失败的后果时，后果事件沿用原因事件的 `origin`。

### 4.2 事件名

事件名格式为 `<owner>.<subject>_<verb 或 state>`，全部小写，用下划线连接，例如 `execution.restarted`、`account.renewal_failed`。

- 同一事件名在各版本间语义不变，字段只增不改。
- 改变语义必须换用新名称。
- 现行事件清单由代码中的唯一注册表拥有，本文只规定命名规则和必须覆盖的事件族（§4.3）。

### 4.3 必须覆盖的事件族

| owner | 必须记录 |
|---|---|
| Application | 启动，包括未成为主实例时的结果、阶段和 Native SDK 的交接结果（§7.2）；每次启动时共享会话目录的来源和不能用的原因，不记路径，时限内没有结论、后来采用了晚到的结论时再记一次；退出及退出原因（用户退出、单实例交接、系统会话结束、安装器关闭、启动失败），用户退出只指 MetaWork 自己的退出入口（托盘、界面恢复对话框和更新重启），macOS 应用菜单的「退出」（⌘Q）由 SDK 作为一般关闭送达，同其他关闭一样记为 `unknown`；收到系统或安装器的关闭请求（Windows 的会话结束与 Restart Manager 关闭请求、macOS 的系统关机或注销）及其处理结果；后来的启动交到时激活主窗口及其失败，收不到后来的启动（SDK 未取得 ownership 或启动通道没有打开）时记一条警告；Runtime 启动后记一条 `app.webview_engine`，含 SDK 报告的 WebView 引擎名和版本号（WebView2 预览渠道附带的渠道名不记），SDK 说不出时记一条警告；托盘操作；窗口创建与关闭；MetaWork 成为当前应用或不再是当前应用时记 `app.activation_changed`，同一状态不重复记。关闭来源（系统会话结束、安装器关闭、关机或注销）需要 Native SDK 提供分类型通知；在此之前记为 `unknown`。 |
| 执行进程管理 | 启动、就绪、心跳超时、重启及退避、按证据暂缓启动及其结束、防崩溃循环暂停自动启动与用户要求的重新启动、退出码；链路上一段资源不足期的汇总（见 §8）；执行进程自报的资源失败及其读到的整机可提交余量、界面判定失联的原因、界面失联时读到的整机余量与据此判定的原因，各自作为独立事实记录；执行进程拒绝按当前参数启动时的原因 |
| Account | 状态切换、续期结果；凭据被拒绝时记录（见 §5 的请求标识）；充值页打不开、后台刷新余额摘要失败时记录 |
| Models | 目录刷新结果、来源变更、解析失败；用户要求的 Provider 与模型变更和推理强度保存失败时，记录操作、阶段、界面原因、错误名和 `origin`；读取模型当前负载或消耗倍率失败 |
| Task 与 Run | Run 的开始与终态（结果、原因、耗时）、恢复、压缩、终止请求 |
| 定时任务 | 触发结果、延迟及错过的计划时间点数，准入延后状态变化、需人工处理的原因、一次性计划完成，以及持久化故障使自动执行停止 |
| 审批与自动审核 | 自动审核的结果、失败原因及转交用户的情况，最终审批决定及决定方；Run 终态汇总审批请求与自动允许次数 |
| 任务准入与排队 | Product 拒绝创建任务、发送、编辑或重试的原因；输入已接收后在队列中开始等待及等待原因的变化；以及在队列中失败的原因 |
| MCP | 服务状态变化、启动失败、授权结果；用户要求的配置变更没有保存时记录操作、停在哪一步和 `origin` |
| 反馈 | 上传和另存为各记录一次结果，包括准备失败、服务端拒绝、用户取消和文件写入失败。 |
| 收件箱、更新 | 连接状态变化、检查结果、失败 |
| 存储 | 数据库打开、迁移结果、损坏后的处理 |
| 文件操作与预览 | 打开、在文件夹中显示、复制路径、检查、另存为、加入交付成果、预览、文件描述、列目录、媒体预览和变更对比在界面上显示失败时，记录操作、阶段、界面状态、错误名、`origin` 和数字关联标识，不记录路径原文 |
| 附件 | 添加附件（选择、拖放、粘贴、从对话或工作区引用）在界面上显示失败时，记录阶段、原因、错误名、`origin`、请求与批次编号，读取源文件时另带路径特征；已暂存的文件删不掉时记 warn |
| 全局指令与设置 | 全局指令的读写和设置的保存因系统原因失败时，记录操作、阶段、错误名和 `origin` |
| 工作区 | 自动工作区根目录在启动时打不开或与已有工作区冲突时记录阶段、错误名、`origin` 和路径特征；打开工作区目录失败时记录原因与平台错误名 |
| Skill | 导入、安装、重新导入、导出、卸载、重试、启用停用和查看详情在界面上显示失败时，记录操作、阶段、界面原因、错误名、`origin` 和数字关联标识；目录查询失败时记 warn。不记 Skill 名称和路径 |
| HTTP | 失败请求，以及按消费者每小时汇总的统计 |
| Bridge | Renderer 连接与断开、命令失败、Renderer 错误；Renderer 选定的显示语言（连接后首次上报一条，之后每次变更一条） |
| Application 计时器 | 心跳观察间隔过长时记录观察者与间隔时长。仅凭计时器间隔不能推断系统睡眠。 |
| 系统睡眠与唤醒 | 恢复时记录挂起时长，依赖 Native SDK 提供事件 |
| WebView | Application 记录主视图进程丢失、自动重载决定、同步错误、恢复提示及人工重载结果。页面重新连接由 Bridge 记录。右侧栏网页的进程退出或没能启动记一条 `app.web_page_process_gone`，字段同主视图的进程、原因和平台代码，不含网址和标题 |

周期性或高频事实，例如唤醒、计时器、逐条流事件，不得逐条记录，只能以计数汇总的形式按固定间隔记录一条。

### 4.4 产品日志入口

产品代码通过 Foundation 的有类型 Sink 写入注册事件。代码守卫检查产品源码中的旧日志 scope。标准库和依赖的 `std.log` 使用 Zig 默认输出。

改名查找占满四个在途名额且等到本轮 2 秒截止仍没有空位时记 `run.output_rename_capacity_timeout`（info），只含 Task、Run、Workspace 内部数字 id、等待毫秒数与名额数，不记路径；正常等待、单个查找超时和停止均不记。

会话限额事件 `run.budget_limit` 标记宿主输入、追加、准入或执行阶段，用 Task/Run 身份关联，记录该阶段可获得的宿主输入字节数、单轮上限、Core status、stop reason、checkpoint outcome 及持久用量和所需字节数。准入的 required 可为占位值。Core 未发布序列化请求大小和 Skill 展开大小。checkpoint 导出超限使用 `task.checkpoint_limit`，记录上次成功保存的 Run。

共享任务没有完整进入共享会话目录时记 `task.shared_copy_degraded`（warn），任务照常使用：`task_id`、`run_id`、`kind`（`not_saved` 是这一轮或这次压缩没存进去，`details_behind` 是对话已经存下、只有标题等信息还没更新，`not_shared` 是新任务建不了共享会话、改为只在 MetaWork 保存，`tail_unread` 是存好以后没能读回最后一条消息，或读回来时已经不能确定它还属于当时那一版），这两种带 `failure`。不带路径、会话编号和内容。

查看共享会话慢时记 `task.shared_look_slow`（info）：`task_id`、`kind`、`waited_ms`（排队多久）、`took_ms`、`in_front`（当时 MetaWork 是不是当前应用）、`suppressed`。`look` 是一次占用探测，`read` 是一次读取，排队和执行合计超过 2 秒才记；几个任务合成一次的探测只记第一个任务。`checking` 是界面连续显示“检查中”超过 5 秒，`took_ms` 是到那时为止；记过的那一段结束时再记一条 `checking_over`，`took_ms` 是总时长。前三种各自每分钟最多记一条，其间没有记的条数放进下一条的 `suppressed`。

## 5. 隐私

### 5.1 原则

日志按"可能被公开"设计：用户可能把它贴进公开 issue、转发或上传。判断一个值能否入日志，标准只有一条：原样公开是否会伤害用户。不在 §5.2 列出的类别，一律不得写入。

### 5.2 允许的值

- 整数、布尔、时长、字节数、计数；
- 枚举名与 Zig 错误名；
- owner 的内部数字标识，如 Task、Run、Session、Workspace、Schedule 的内部 id；
- 编译期常量字符串；
- 以下专用类型，它们只能由合同成员提供的构造函数产生：

| 类型 | 内容 |
|---|---|
| 版本 | 产品、构建、操作系统、WebView、AgentCore 的版本文本 |
| 语言标签 | BCP 47 形式，只允许字母、数字和连字符，最长 35 字节。不符合时记为 `invalid`。 |
| 模型标识（`Model`） | 模型 id 与协议种类。id 为 1–256 个 ASCII 字母、数字或 `-`、`_`、`/`、`:`、`.`。模型标签的 `:` 须位于所有命名空间分隔符 `/` 之后。模型 id 开头或分隔符后的片段若带有凭据前缀（忽略大小写），整个模型字段记为 `null`。拒绝主机名（含 `localhost`）和 IP 地址，拒绝含 `://`、以 `/` 开头或含 `@`、`?`、`#`、空白、控制字符的值。 |
| 非数字内部标识 | 仅接受 owner 已定义的固定格式。MCP 服务器 id 为 `mcp-` 后接 20 位小写十六进制。收件箱为每次发送生成独立的小写 UUIDv4。调用方传入的幂等键仅用于业务请求。 |
| 构建提交号（`BuildCommit`） | 7–40 位小写十六进制 |
| Renderer 错误消息（`RendererText`） | 来源限于 §10 允许的 message。全文须为合法 UTF-8 且无控制字符。超过 512 字节时保留完整字符前缀，在 `fields` 中标记 `truncated: true`。 |
| 请求标识 | 服务端为本次请求返回的关联编号，例如 Metask 网关的 `X-Metask-Request-Id` |
| 模型服务端错误码和类型（`ModelErrorTag`） | 只允许有界的符号名或短数字码。缺失、不符合格式或疑似凭据的值记为 `null`。不把错误消息当成标识使用。 |
| 模型服务端错误说明（`ModelErrorMessage`） | 仅限 `run.finished_model_error` 的 `model_error_message`。从 Host 已清除已知凭据的模型错误消息中提取首段说明，去掉动态参数、链接及后续内容。检测到敏感信息、非法文本或无可用说明时记为 `null`。按 UTF-8 完整字符截取，最多 512 字节。另记脱敏前的 Host 投影字节数、是否脱敏或隐藏、是否截断。 |
| 路径特征 | 字节长度、是否含非 ASCII 字符、是否含空格、位置类别（工作区内、工作区外、OneDrive、网络位置、系统目录），以及是否超过平台路径长度限制 |
| HTTP 摘要 | 消费者、阶段、状态码、typed 原因、重试与复用事实（沿用[高层架构](architecture.md#38-foundation-http-执行)的诊断字段） |
| HTTP 耗时分布（`HttpLatency`） | 八个互斥区间的计数。字段名标明毫秒上界或溢出区间。 |
| HTTP 连接探测（`HttpProbeCounts`） | 五种空闲连接探测结果的计数：idle、fin、rst、extra_data、unknown。 |

### 5.3 禁止的内容

- 凭据与 secret：token、API Key、密码、OAuth code 或参数、PKCE 材料。
- 用户内容：消息、任务标题、附件与文件内容、工具参数与结果、模型输出、Skill 内容、剪贴板。
- 个人标识：邮箱、手机号、账号 id 或显示名、系统用户名，以及它们的摘要。
- 路径原文（包括工作区根、文件路径、安装路径）、URL、主机名、IP 地址。
- 外部来源的原文：AgentCore 诊断文字、操作系统错误描述、MCP 服务输出、服务端响应正文。常规日志只记录类型、状态与字节长度，模型错误可另记 §5.2 定义的脱敏说明。完整响应正文不得写入常规日志。详细诊断模式见 §6。

需要关联服务端日志时，使用请求标识，不使用账号信息。

### 5.4 强制方式

- 有类型接口在编译期拒绝运行时字符串。运行时文本只能经 §5.2 的专用类型写入。
- 发现违反 §5 的记录时，修正产生它的代码，不在写入层做文本清洗。

## 6. 详细诊断模式

详细诊断模式由用户在界面中显式开启，用于排查默认日志不足以定位的问题。

- **开启后增加的内容**：`debug` 级别记录，以及 §5.3 中外部来源的原文。原文写入前仍须去掉凭据形态的内容；凭据、用户内容和个人标识在此模式下同样禁止。
- **单独存放**：写入单独的 `*.detail.log` 文件，不混入默认日志。
- **自动关闭**：开启后 24 小时自动关闭，应用重启也随即关闭。关闭时不删除已写入的文件，它们按 §7 的规则清理。
- **导出提示**：导出诊断包时，如果包含详细日志文件，必须明确提示用户其中可能含有路径和外部原文。

## 7. 存放、轮转与保留

### 7.1 位置

日志目录由 Native SDK 的应用目录解析得到，使用与数据目录相同的产品目录名。日志与数据目录分开，数据目录中的任何内容都不进入日志目录。

| 平台或构建 | 目录 |
|---|---|
| 正式版，Windows | `%LOCALAPPDATA%\MetaWork\Logs\` |
| 正式版，macOS | `~/Library/Logs/MetaWork/` |
| 开发构建 | Windows `%LOCALAPPDATA%\MetaWork Dev\Logs\`；macOS `~/Library/Logs/MetaWork Dev/` |
| 自动化构建 | 与其数据目录同名的独立日志目录 |

每种构建的日志目录各自独立。正式版身份以前的 macOS 版本把日志写在 `~/Library/Logs/MetaWork Dev/`；迁移不移动这些文件，正式版也不清理那个目录（本地开发构建仍在用它）。

### 7.2 文件

| 文件 | 内容 |
|---|---|
| `ui.log` | 主实例的界面进程与 Renderer 的记录 |
| `launch.<pid>.log` | 每次未成为主实例的启动独占一份，内容只有启动头和一条启动结果。该文件适用相同的保留期限和目录总量上限。 |
| `execution.<pid>.log` | 每个执行进程实例一份，文件名带该进程的进程号 |
| `ui.detail.log`、`execution.<pid>.detail.log` | 详细诊断模式（§6） |

未成为主实例时，`log.header` 后只写一条 `app.launch_result`。结果区分已交给主实例（`handed_over`）、未交付（`not_delivered`）及失败，记录阶段、原因、错误和 Native SDK 的交接结果（`notify`，如 `not_responding`、`closing`）。主实例用 `app.instance_handoff` 记录激活。日志省略可执行路径、argv 和 cwd。

每个日志文件同一时刻只有一个写入进程。系统复用 PID 时先归档已有的同名启动日志。

- **轮转**：当前文件写满 5 MiB 时改名为带时间戳的归档文件，再新建当前文件。
- **保留**：清理在启动时和每次轮转后进行，规则如下：
  - 删除最后写入时间超过 14 天的归档；
  - 日志目录总大小超过 50 MiB 时，从最旧的归档开始删除，直到不超过上限；
  - 不删除本进程正在写入的文件。
- **目录权限**：与数据目录相同；macOS 上为 `0700`。

## 8. 写入与可靠性

写入线程启动后立即开始写盘，不等待界面或其他进程的任何事实。

- 产生记录的线程只把记录放入有界队列，由每个进程唯一的写入线程顺序写入。入队时可以持有只保护内存拷贝的短锁，但任何调用方都不得等待磁盘 I/O 或写入线程，界面主线程尤其如此。
- 队列满时丢弃新记录并计数，恢复后写入 `log.dropped`（§3）。
- 写入线程保持文件句柄常开，每条记录一次写入，不调用 fsync。进程崩溃时，已写出的记录由操作系统保留；仍在队列中的记录可能丢失。
- 轮转改名失败时，继续写入当前文件，之后再重试轮转；只有当前文件本身无法写入时才丢弃记录。
- 目录不可创建、磁盘已满或写入失败时，写入线程按退避间隔重试，期间丢弃记录并计数。任何功能都不得因日志失败而失败或改变行为。
- 资源不足期间不逐次记录：链路上被拒绝的内存或线程在预算内等待重试（[高层架构](architecture.md)），每多写一条记录就多一次分配。一段资源不足期结束时（连续 2 秒没有再被拒绝，或预算用完），该进程只写一条 `execution.shortage_ended`，界面进程和执行进程各写各的：`outcome` 为 `recovered`（`warn`）或 `exhausted`（`error`，随后照原样退出或判定失联）；`span_ms` 是从第一次被拒绝到最后一次（或到预算用完）的时长；`waited_ms` 是各重试点等待时长之和，多个线程同时等待时会大于 `span_ms`；`commit_headroom_start_bytes` 与 `commit_headroom_end_bytes` 是这一段开始和结束时整机的可提交余量，进程读不到时为 `null`；其余每个字段是一个重试点被拒绝的次数，没有被拒绝的为 `null`：`read_buffer`（接收端为重组消息扩容）、`send_copy`（发送端复制消息）、`receive_copy`（复制收到的消息交给处理线程）、`encode`、`decode`、`bookkeeping`（一次调用在服务期间要登记的条目，如 Session、Run、租约、暂缓的回答、替身、反向调用）、`event`（把收到的事件做成事件泵里的事件）、`call_thread`（请求或反向调用的线程）、`watch_thread`（界面一侧看守执行进程的线程）、`close_thread`（界面一侧关闭 Session 的线程）；`origin` 为 `unknown`，是整机不足还是本进程自己，要看余量判断。
- 日志不得拖慢正常退出。Application 先记录退出事件、写好关闭标记，最后刷写队列。刷写只等写入线程仍能写出的记录；如果线程正在退避，立即唤醒它重试一次，仍失败就把本次刷写范围内的剩余记录计为丢弃并返回。既有退出期限仅用于兜底。崩溃处理路径不得刷写。

## 9. 多进程关联

- 界面进程启动时生成随机会话标识，在本次运行期间不变。
- 执行进程由界面进程启动时，通过启动参数接收日志目录与会话标识，写入自己的 `execution.<pid>.log`。执行进程重启沿用同一会话标识。系统复用进程号时，新实例先将同名旧文件原样归档，再从自己的 `log.header`（`seq = 1`）开始写入。
- Renderer 的记录由界面进程写入 `ui.log`，`proc` 为 `renderer`。
- 每个进程写自己的文件，不同进程不写同一个文件。

## 10. Renderer 错误

- Renderer 在主 bundle 加载前安装全局 `error` 和 `unhandledrejection` 监听器，并用顶层错误边界捕获渲染错误。专用上报命令允许在 Bridge 连接前调用，早期报告先缓冲，连接后交付。wire 由 [Renderer Bridge 合同](renderer-bridge-contract.md) 定义。
- 只有 MetaWork 自己的 Error 子类可记录 message，使用 §5.2 的 `RendererText`。这类消息必须满足 §5 隐私要求，可附组件栈中的组件名。界面拒绝一个 Task 的内容时，message 只有出错的字段路径和它违反的规则，两者都是写在解码器里的固定文字，不含该字段的值，也不含多出来的键名；同时记录 `task_id`，与该 Task 的其他事件对应。打开一次最多记一条，每次重新加载最多再记一条。其他错误只记录名称、message 的字节数和出错位置。位置限定为应用包内的文件、行、列。
- Bridge 按 `(kind, location, task_id)` 分组，首次立即记录，重复次数按分钟汇总。每个窗口最多立即记录 20 组。窗口结束或正常退出时，只对有重复的组补记重复次数，超出 20 组的报告另记一条总数。
- 错误边界之后的界面呈现由 [UI 设计规范](ui-design.md) 定义。

## 11. Native SDK 运行时轨迹

- MetaWork 关闭 Native SDK 运行时轨迹文件。
- 启动、退出、窗口与托盘等生命周期事实由 Application 按 §4.3 记录。
- Native SDK 的 panic 捕获属于崩溃记录，不在本合同内，保持不变。

## 12. 用户获取与导出

- 用户主动发送的每份反馈都附带一个 `logs.zip`，不设勾选；上传失败时导出的反馈 zip 里也有它。它装着日志目录中名字以 `.log` 结尾的全部文件，包括归档、`launch.*` 和存在时的详细日志文件，按修改时间从新到旧，经同一个压缩器依次写入。系统信息就在每个文件开头的启动头里。
- 打包前只刷写界面进程，最多等 1 秒；到期照常打包，报告的 `client.logs` 记为不完整。执行进程不单独刷写：它的写入线程随到随写，文件也很小。
- 报告、会话与 `logs.zip` 合起来超过一次上传的上限（64 MiB）时，不附日志。
- 日志不能让反馈发不出去：超过上限、目录读不了或打包失败时，反馈照常发送，报告的 `client.logs` 注明没有附带及原因；单个文件读不了只略去该文件。
- 报告的 `client` 带上本次启动的会话标识；从任务发起时另带 Task 与 Run 编号。
- 存在详细诊断日志时，反馈弹窗另加一行说明其中可能含有路径和外部原文（§6）。
- 自动上报不附日志；开发构建不发自动上报；用户的设置不允许时（关掉了，或设置无法读取、曾被隔离），Host 拒收自动上报。
- 界面提供"打开日志文件夹"，由 Host 打开 §7.1 的目录。
- 界面提供"导出诊断包"：Host 在用户选择的位置生成一个压缩包，内容如下：
  - 日志目录中的全部文件（包括存在的详细日志文件）；
  - 一份系统信息摘要，其内容与启动头相同；
  - 崩溃记录（由其 owner 提供位置）。
- 导出不包含数据目录中的任何其他内容。
- 导出完成后，界面告知包内包含哪些类别的文件。
- 这两个入口都只在用户显式操作时执行，导出不上传。

## 13. 读取工具

仓库提供开发者使用的读取脚本，能力包括：

- 把同一会话的 `ui.log` 与 `execution.<pid>.log`（包括归档）按 `ts` 和 `seq` 合并为一条时间线；
- 按会话、进程、事件名、Task 或 Run 的 id、级别筛选；
- 标出 `log.dropped` 与 `seq` 缺号。

输入是日志目录或反馈附带的 `logs.zip`。脚本只读取传入的日志，不访问用户数据；不是合法记录的行跳过，并在末尾报告数量。

## 14. 验证

| 方面 | 必须覆盖 |
|---|---|
| 写入 | 轮转边界；按时间与总量清理；队列满时丢弃并写入 `log.dropped`；目录不可写与磁盘写满时不影响调用方；多线程并发写入的行完整性；目录不可写或写入失败时，退出耗时与可写时相当 |
| 隐私 | 编译期测试证明有类型接口拒绝运行时字符串；扫描测试运行代表性集成场景并扫描所产生的日志，不得出现 URL、主机名、IP、路径、邮箱、手机号、token 形态的文本，以及测试中注入的哨兵用户内容 |
| 关联 | 一次完整 Run 在 `ui.log` 与 `execution.<pid>.log` 中产生 §4.3 规定的事件，会话标识一致，`seq` 连续 |
| 格式 | 每行都是合法 JSON 且含 §3 的全部字段；文件首条是 `log.header`；单条记录不超过上限 |
| Renderer | 错误边界与全局监听把错误经 Bridge 写入日志；首屏失败后在一分钟内强制退出仍有首条记录；限流生效 |

测试归属与入口以[验证规范](validation.md)为准。

## 15. 实现状态

- Application 在每次主视图丢失时记录 SDK 的进程类别、原因、可用的平台错误码、距上次自动尝试的间隔及本次决定。首次间隔为空。重载请求返回后，新的拉起失败由后续丢失事件记录，页面握手由 Bridge 记录。原生恢复框的延后、失败、取消及按钮选择与手动重载请求分别可查。
- 已实现记录格式、有类型字段（含 `Origin`、`OpaqueId`、`BuildCommit`、`RendererText` 和放宽后的 `Model`）、界面与执行进程日志的写入和保留，以及 §8、§9、§11。已接入的事件以 §4.2 的注册表为准。
- Product 通过 Application 提供的可选日志 Sink 记录 Run 的生命周期。提交、自动压缩、首次请求停止和最终结果可按 Task 与 Run 关联。停止请求的 `reason` 记录触发原因。恢复历史时，上次退出前未结束的 Run 标为 `previous_exit`，并汇总中断数。Run 的失败归属及模型错误分类已接入。
- 每次压缩记一条：AgentCore 在一轮里自己做的是 `run.context_compacted`，手动的是 `task.compact_finished`。两条都带前后大小和耗时。自动的 `cause` 取自 AgentCore 的原因名，不认识的记为 `other`；`summary_fallback` 和 `context_window_exceeded_trim` 表示丢掉旧消息而没有留下摘要，记 warn。手动的用 `phase` 记结果，`degraded` 同样表示没有摘要，记 warn。自动压缩没有成功时 AgentCore 不发事件，因此没有这条，看所在 Run 的结果。
- 自动审核结束时记录决定、转人工原因、HTTP 状态和耗时。Run 终态汇总升级到 Host 的审批请求数和自动放行数。模型错误明细以相同的 Task、Run 标识单独记录，包含分类、服务端错误码和类型、脱敏说明（§5.2）、HTTP 状态、请求标识、重试建议与等待时间、尝试次数和来源。
- 审批模式切换在一次推进里连走的步数超过阶段数时（只有某一步回退才会发生），停在当前阶段留给下一轮，并以 error 记 `task.approval_steps_exhausted`，带 Task 编号、当前阶段和步数。
- 共享会话的状态要求做一个动作、但没有接手它的实现时，Product Control 以 error 记 `task.sharing_action_unhandled`，带 `task_id`、`action` 和 `origin`，并按没有做成回答状态机，Task 保持只读。
- 退出时最后一轮没能写进共享目录，Product Control 以 warn 记 `task.shared_copy_unsaved`，带 `task_id` 和 `origin`，并在历史库里标出这一轮；退出照常进行。
- Host 记录审批最终选项及回应方。用户停止 Run 使审核作废，或排队消息使自动审核转交用户时，分别以 info 记录放弃或跳过。Product 记录任务创建与输入操作被拒的原因、排队输入失败的原因，以及手动压缩和恢复的结果与耗时。排队输入开始等待或等待原因改变时各记一次，带 Task 编号、该输入在 Task 内的展示序号和封闭的原因；同一原因持续期间不重复记，输入开始运行、失败或取消后不再记。恢复开始时记录 Task 编号、尝试序号与方式，恢复迟迟不返回时也能看出它开始于何时。输入准入拒绝和排队失败按同一原因定级，Run 终态导致排队消息批量失败时，每条消息各记一次，携带同一 `run_id`，沿用 `run.finished` 的级别和 `origin`。恢复终态用 `session_state` 标明接回目标、回退到原 Session、保留已有 Session、正在关闭或已脱离。此前没有真实故障时，用户停止或授权变化记 info。真实失败后的停止或授权变化保留先前失败的原因。原 Session 一直可用或回退后仍可用记 warn，Task 已脱离、Session 已损坏或恢复清理失败记 error。打开共享会话时，AgentCore 的三种回答是正常情况，不是故障：别的应用正占着（`in_use`）、正在移交（`handing_over`）、别人写过新内容所以检查点落后，改从共享副本打开（`superseded`）。它们记 info，`origin=environment`，`declined` 写明是哪一种；`failure` 仍是 `restore_rejected`。其他失败的 `declined` 为 null，照上面定级，包括 AgentCore 回了本版本不认识的状态：产品按正被占着处理，日志按失败记。
- 界面进程通过 `process_number` 关联执行进程的启动、丢失、回收和子进程启动头。回收时记录原始退出类型、状态值（Windows 为完整退出码，macOS 异常终止为信号编号）及是否由宿主强制结束。心跳观察间隔过长时记 `app.timer_gap` 并重新计时。
- 执行进程记录服务就绪、异常退出、Runtime 失败以及宿主工具失败。工具事件用同一 Task 和 Run 编号关联，原因取自工具的类型化结果。同一原因有多个来源时，按具体失败处判定 `origin`。例如 ViewImage 的 `size_limit` 在文件过大时归为 `user`，在分配内存失败时归为 `internal`。GenerateVideo 和 GenerateAudio 发出过下载请求时，失败记录还带三项：最后一次下载请求的 HTTP 状态码 `http_status`（没有收到响应为 null）、传输错误类型 `transport_error`（`dns`、`connect`、`tls`、`write`、`read` 或 `other`），以及下载请求次数 `attempts`；不记 URL。所属 Run 结束后由应用进程接着取的文件没能取回时，应用进程以同一事件记原因，不带这三项。对方回了错误状态码导致的 `download_failed` 归为 `external_service`。GenerateImage 的请求收到响应或在传输中失败时，失败记录同样带 `http_status` 和 `transport_error`，取自最后一次请求；另带 `answered_with`（图片怎样返回：`b64_json`、`data_url`、`https_url`，或被拒绝的 `http_url`、`refused_url`；没有取得图片应答为 null）和下载次数 `attempts`（0 表示最后一次请求是生成请求）。图片保存成功时以 info 记 `host_tool.image_saved`，带同样的 `answered_with` 和 `attempts`。两条都不记网址和主机名。ViewImage 的 `completion_failed` 带服务商的 `http_status` 和拒绝类别 `category`，传输失败时带 `transport_error`（取自补全的传输阶段）。图片结果写不进 Host 自己的结果缓冲时，模型看到的仍是 `outcome_unknown`，记录的原因是 `capacity`、`origin=internal`。GenerateImage 因为一张要用的图不能用而没有发送时，原因记那张图的问题（`path_denied`、`unsupported_format` 或 `size_limit`），`origin=user`，不记路径；因为查不清共用的会话目录在哪里而没有发送时，原因是 `shared_sessions_unlocated`，`origin=environment`。用户取消记为 info。
- Foundation HTTP 以 info 记录请求的传输失败和阶段归属，取消时跳过。证书重扫失败后仍能使用旧证书包时记 warn。有请求活动的周期按消费者记录计数与耗时分布的增量，并单列退役连接数，退出时补报。
- 存储打开或初次加载失败时记录错误名与归属。文件系统、设备、权限及系统资源限制导致的失败归为 `environment`。成功时记录 schema 版本（无版本的文件存储为 null）和实际迁移数。各存储 owner 记录运行中健康状态的变化。Skill 放弃损坏记录、Task 历史不变量拒绝及附件退出清理未完成均通过有类型字段记录。Task 历史在主线程上的一次整份提交超过 16 ms 时记 `task.history_commit_slow`，带耗时、提交后库中的行数和常驻历史文本字节数；每小时最多记一条，其间其余的慢提交计入下一条的 `suppressed`。
- Product MCP 在满一小时后的首次刷新完成时汇总本周期，退出时补报，有实际启动的刷新才写入。用各原因的启动数除以 `period_s` 可比较不同时段的频率。用户请求、TTL 到期、准入因目录过期被拦、配置应用后刷新和失败重试各自计数。合并保留首个请求的原因。汇总同时给出合并数、推迟数、成功数、保留旧目录数、失败数，以及当前服务器数、最小非零 TTL 和零 TTL 服务器数。运行时清单中的已加载服务器从配置生效起计入 `server_count`，即使首次目录刷新失败也计入。TTL 取自当前目录，没有非零 TTL 时 `min_ttl_ms` 为 null。
- Product MCP 记录刷新或配置应用引起的服务器健康变化。变为 ready 记 info，变为 degraded 或 unavailable 记 warn。整次刷新失败后恢复时仍可按服务器 ID 关联。每个周期每台服务器最多单记十次，余下次数写入汇总的 `state_changes_suppressed`。单台服务器的失败归属为 unknown，整次失败按目录或调用错误归类。连续失败五次或配置应用结果未知导致自动刷新暂停时，记录一次 error 和当时的连续失败数。
- MCP 每次配置应用记录提交结果。配置提交后，记录服务器增删和启停。进程观察记录已确认的启动失败及其原因。授权结束时记录步骤、结果、类型化原因和可用的 HTTP 状态码。连接测试区分已保存服务器、草稿检测和添加前验证，记录探测结果、失败原因与可用的 HTTP 错误状态码。服务器标识遵循 §5.2。
- 用户配置坏了、被另存时记 `storage.quarantined`（warn）：`store`、`kind`（哪一份配置）、`reason`，`origin=unknown`，不记文件名和内容；另存失败或读不出来按打开失败记录。MCP 的 OAuth 恢复提交导致管理存储不可用时记录健康状态变化。
- Account 在提交实际状态变化时记录原因。用户操作和自动续期的结束事件记录耗时、结果、错误归属及续期决定。已安排重试的失败记 warn，最终失败记 error，取消记 info。Metask 凭据被拒时记录消费者和拒绝类型，撤销失败时记录原因。
- Models 记录每次目录请求的结果，以及来源切换或目录替换时移除的模型数。加载的短间隔重试与下一次独立的周期刷新分别结算。Account 和 Models 使用同一 HTTP 引擎编号与经校验的网关响应头 `X-Metask-Request-Id` 关联请求。日志字段不含账户标识或凭据。
- 定时任务记录自动触发和手动运行的结果、与最近计划时间点的时差，以及补跑时跳过的时间点数。准入延后按计划记录首次观察和原因变化。若到点前已观察到账号限制，且限制持续至到点后，延后时长从应触发时间算起。首次观察到延后超过一小时就记 warn，同一原因持续期间只记一次 warn。一次性计划提交后记录完成，计划停用时记录原因，持久化故障阻止自动执行时沿用存储事件的归属。
- §10 的 Renderer 首次错误和重复汇总已接入 `ui.log`。Bridge 记录连接、断开、合同不匹配、已提交变更的唤醒失败，以及 Host 命令的意外失败。任务忙、关闭中等预期业务结果跳过记录。定时任务立即运行时的内部资源耗尽和持久化失败记为 `internal`。权限或文件系统故障归入 `environment`，其余意外命令失败归入 `internal`。打开目录时，工作区已失效或请求过期属于预期结果；实际目录访问或系统打开失败才记录路径特征（§5）。
- 收件箱记录连接状态变化、请求拒绝、丢弃含凭据的事件及运行中缓存失败。请求在本机就失败、没有到达服务端时（编码发送内容、启动请求线程、系统打不开下载的文件）记 `inbox.request_failed`：字段 `request`、`stage`、`error`、`origin`；用户在等的请求记 error，后台的转发、列表、同步和长连接记 warn；未绑定时没有可启动的请求，不记。发送请求的客户端关联键限于收件箱生成的 UUIDv4。
- 更新只记 SDK 明确给出的事实。Application 挂在 SDK 更新引擎上的只读观察者在状态的 `state`、`version`、`error`、`reason`、`authorization` 任一变化时记一条 `update.state`，另带 `installed` 和 `channel`；`state = error` 记 warn，其余记 info。`authorization` 是 SDK 的 `required`/`pending`，表示 macOS 安装需要管理员授权，不是凭据。换版后的第一次启动，状态带 `last updated` 时记一次 `update.installed`，字段 `from_version`、`to_version`。Windows 换版被占用的文件挡住、启动器退回旧版的那次启动，状态带 `install failed`，记一次 `update.install_failed`（warn），字段相同，`from_version` 是仍在运行的旧版本；SDK 不报告是哪个程序占用。不记下载进度、耗时、地址，也不推导观察者挂上之前发生的事：启动检查在 runner 配置引擎时就已发起，挂上时 SDK 给出的当前状态就是第一条记录。经「重启以更新」退出时，`app.exited` 的原因是 `unknown`。
- 每次反馈提交按交付方式记录一条上传或另存结果。上传另记 HTTP 执行编号、响应状态和读取的响应字节数。限流及服务端不可用记 warn，传输失败记 `origin=unknown`，通过执行编号关联 HTTP 明细。另存记录保存、取消或失败的原因，省略文件路径和反馈内容。
- 启动时记录故障捕获不可用、上次未正常退出及内置 Office Skill 资源不可用（`app.office_skill_unavailable`）；运行中内置 Skill 根打不开时，每个根记一次 `skill.builtin_unavailable`。
- Product Control 的文件操作在界面上显示失败时，记一次 `file.operation_failed`。在右侧栏网页里显示文件的 `operation` 是 `show_page`。
  - 字段：`operation`、`stage`、界面得到的 `state`、`error`、`origin`、`completion_id`，以及能拿到的 Task、Run、Workspace 编号和路径特征（§5.2）。
  - 另存为区分五个阶段：对话框、写临时副本、等待主线程决定、替换目标、清理副本。
  - 预览区分八个阶段：打开 Workspace 根目录、打开文件、读取元数据、读取内容、分配内存、列目录、编码派生图、写预览副本。预览地址、副本的路径和名字不记。缩小版请求的 `operation` 是 `thumbnail`；平台解不出的图片按“图片无法显示”回答，不记。
  - 变更对比记录读不出或已损坏的变更内容。
  - 不记：用户取消、目标已变、文件已不在，以及按规则拒绝的情况（链接、不写的名字、源文件即目标）。临时副本没清理掉时记 warn。
  - 检查交付文件时，读取错误由 Application 的交付端口带回；跨执行链路的检查结果仍然只带失败种类。
- 添加附件失败记 `attachment.operation_failed`（`operation=add`）。
  - 字段：阶段、界面得到的 `reason`、错误名、`origin`、`completion_id`、批次编号；读取用户的源文件时另带路径特征。
  - 附件存储把系统错误折成 `ReadFailed`、`WriteFailed`、`DeleteFailed` 时，记录用折叠前的系统错误。
  - 不记：用户取消、类型或大小不收、文件太多、读取时文件变了、传输被取代或正忙、正在关闭；容量拒绝只在内存不足时记。
  - 已暂存的文件删不掉时，在删除处记一次 `operation=cleanup` 的 warn。
  - 附件错误的含义只由 Product 决定（`refuseAttachmentAdd`），Bridge 只编码结果。
- 记忆存储的写入因系统原因失败时记 `memory.operation_failed`，结果不确定（`OutcomeUnknown`）也算。`operation` 取 `save`、`update`、`delete`、`index`、`settings` 或 `scope`，`stage` 取文件层停下的步骤，`error` 是文件层返回的错误名，`cause` 是停下那一步自己的原因（文件层 `Diagnostic` 的 `Cause`，例如 `in_use`），`origin` 按 `cause` 判断。不带路径、名字或内容。版本冲突、上限、含凭据、已有同名文件这些存储自己的答复不记。存储目录打不开时记 `storage.open_failed`（`store=memory`）。
- 全局指令读写因系统原因失败时记 `instructions.operation_failed`。保存区分读取原文件、建目录、命名、创建、写入、保留权限、同步、改名；读取只记 `io_error`。冲突、过长、非文本、含凭据这些编辑器自己的答复不记。
- HTML 成果的本机网页服务只记站点的生命周期，不记单个请求，也不记路径、文件名或 URL。
  - 站点开始服务（第一次交给浏览器或右侧栏的网页）记 `web_site.serving`（info，`port`）。
  - 站点停止记 `web_site.stopped`（info）：`port`、`reason`（`workspace_revoked`、`evicted`、`closed`、`shutdown`，`closed` 是显示 PDF 的最后一个网页关闭了），以及它按规则拒绝过的请求数 `refused`（只算 400、403、405）。从没交出去就停掉的站点不记。
  - 原来的端口被别人占着、换了新端口，记 `web_site.address_changed`（warn，`from_port`、`port`）。
  - 打开时站点起不来记 `web_site.start_failed`（error）：`stage`（`folder`、`registry`、`bind`、`ports`、`commit`、`capacity`、`start`）、`error`、`origin`。界面得到的打开失败另由 `file.operation_failed` 记一次。
- 设置的保存和旧设置导入写入失败时记 `settings.operation_failed`，阶段取文件层的步骤。设置存储在启动时就不可用的，已在打开时记过，不再记。
- 自动工作区根目录在启动时打不开、或恢复后与已有工作区冲突时，记一次 `workspace.operation_failed`（warn）。选择、重置、重试根目录的命令失败仍由 `bridge.command_failed` 记录。
- `workspace.open_failed` 带平台给的错误名，Host 自身的问题记 `internal`。打开外部链接失败时记一次 `bridge.command_failed`，不记地址。
- Skill 的操作在界面上显示失败时，Skill 记一次 `skill.operation_failed`。
  - 字段：`operation`、`stage`、界面得到的 `reason`、`error`、`origin`，以及能拿到的 Workspace 编号和导入准备编号。不记 Skill 名称、安装标识和路径。
  - 错误的含义只由 Skill 决定（导入一张表，已安装 Skill 的变更与详情一张表），Bridge 只编码结果。
  - 打开用户的源目录或压缩包、暂存、随机数、打开 Skill 根目录、检查目标、打开导出位置、写导出文件和写启用选择时，Skill 把系统错误折成自己的错误名；记录用折叠前的系统错误和这一步的 `stage`。其余步骤（解包、发布事务、清单写入）记 Skill 的错误名，没有 `stage`。
  - 不记：用户取消，包本身的问题，状态已变、正忙、目录加载中、Workspace 已变或不可用、正在关闭，导出位置已有同名文件，以及存储在请求前就已不可用（变为不可用时已记过）。容量拒绝只在内存不足或编码失败时记。没有原因、由 Bridge 当作命令失败返回的错误，由 `bridge.command_failed` 记。
  - 文件已不在不算失败，除非界面原因本身就是失败（例如已安装 Skill 的文件被删，详情读不出）。
  - 目录查询在发现来源、内置来源、附加来源、查询或编译时失败，记一次 warn：Skill 仍按上次的目录运行。
- 用户要求的 MCP 配置变更（新建、安装、修改、改名、启停、允许的工具、删除、保存密钥、批准连接）没有保存时，MCP 记一次 `mcp.operation_failed`。
  - 字段：`operation`、`stage`（编码、检查凭据位置、写事务日志、写凭据、写注册表）、`error`、`origin`。
  - 事务日志、凭据和注册表的写入只回报环境是否拒绝，所以这几步的 `error` 为空，`origin` 是 `environment` 或 `unknown`；检查凭据位置时凭据库锁定或拒绝访问，`error` 记 `CredentialStoreLocked` 或 `CredentialStoreAccessDenied`，其他情况为空，`origin` 都是 `environment`；编码出错时记 Zig 错误名，`origin=internal`。
  - 不记：用户输入没通过校验、存储在请求前就已阻塞（变为阻塞时已由 `storage.health_changed` 记过），以及授权、刷新这类 MCP 自己发起的变更（它们有自己的结果记录）。
  - HTTP 草稿探测的应答编码失败、验证后添加的结果编码失败，由 Bridge 记 `bridge.command_failed`。
- 本机 STDIO 发出结束指令后满 5 秒仍未收走直接子进程，记一次 `mcp.process_close_timed_out`（warn）：`mcp_server_id` 为可用时的 opaque 标识，否则为 null，`waited_ms` 为实际经过的毫秒数，`wait_limit_ms` 为完整判定时限，`origin=environment`。调用方先结束等待不构成超时。Windows 等待 API 或 macOS `waitpid` 返回失败时另记 `mcp.process_close_wait_failed`（error），字段为同一 opaque id、实际 `waited_ms`、`wait_error_code`（Windows 系统错误码或 macOS errno）和 `origin=environment`，不当作子进程未退出。App shutdown 停止这两种迟到报告；退出时没有界面，不产生新的关闭提示或关闭日志。
- 用户要求的 Models 变更失败时，Models 记一次 `models.operation_failed`。
  - 操作：新建、修改、删除 Provider，测试模型，增、改、删模型，记录测试结果，修改内置 Provider 的地址，替换密钥，保存推理强度。
  - 字段：`operation`、`stage`、界面得到的 `reason`、`error`、`origin`。阶段区分取新代次（随机数）、编码、凭据存储、注册表自身的账目和提交。提交失败记折叠前的系统错误。
  - 不记：输入校验、Provider 或模型已不在、代次已变、容量、正在进行，以及存储在请求前就已不可用。Models 自己发起的账目写入（清理凭据、标记凭据缺失）不记。
  - 测试自定义模型失败、结果已落到模型上时，记一次 warn（`operation=test_model`，`stage=probe`）：探测的原因、服务商的 `http_status` 和拒绝类别 `category`、传输失败的阶段 `transport`、没能开始时 Host 的 `error`。密钥、地址、模型名被拒归为 `user`，限流和服务商故障归为 `external_service`，传输失败归为 `environment`。关闭时取消的探测和已过期的结果不记；界面仍只看到成功或失败。
  - 测试没能开始、原因是读不到密钥或请求配置不出来时，记 `stage=start`，原因是界面得到的 `test_unavailable`：凭据库读不了归为 `environment`，存的密钥不能用、配置不出来、内存不足归为 `internal`。Provider 或模型已不在、代次已变、Provider 已停用或密钥未就绪、凭据库里没有这把密钥，都是用户看得到的状态，不记。
  - 读取 Metask 模型的当前负载或消耗倍率失败：warn，`operation=read_load` 或 `read_ratios`，带 `error`、`origin` 和 HTTP 观察（执行编号、状态码、请求编号）。界面只说没有查到，不带 `reason`。取消和 401（已记 `account.credential_rejected`）不记。
- 系统凭据库的失败按原因记：锁定（此刻不能请求解锁）、拒绝访问、其他。Account 的 `account.state_changed` 与 `account.attempt_finished` 以错误码 `credential_store_{read,write,delete}_{locked,denied,failed}` 记，锁定与拒绝访问的 `origin` 为 `environment`，其他仍为 `internal`；Models 的 `models.operation_failed` 与 `app.identity_migration` 的 `error` 记 `CredentialStoreLocked` 或 `CredentialStoreAccessDenied`，归为 `environment`。不记服务名、条目名或凭据内容。
- Account 记 `account.operation_failed`，补两类没有用户尝试记录的失败：
  - 系统打不开充值页、账户页或会员页：error，`operation=open_recharge`、`open_account_page` 或 `open_membership`，带系统错误名，Host 不在自己线程上记 `internal`，其余记 `environment`。
  - 后台刷新余额摘要失败：warn，`operation=refresh_summary`，带界面原因和 HTTP 观察（执行编号、状态码、请求编号）。用户自己点的刷新已有 `account.attempt_finished`；取消和 401（已记 `account.credential_rejected`）不记。
  - VIP 等级没有查到：warn，`operation=load_vip_level`，字段同上，不记等级；用户自己点的刷新也由它记，取消和 401 不记。
  - 头像下载失败：warn，`operation=load_avatar`，字段同上；头像的地址、版本和字节都不记。404（头像已换）、取消和 401 不记。
- 反馈暂存对话记录的一段失败时，暂存返回有类型的错误（键不对、偏移不对、会话过大、内存不足），由 `bridge.command_failed` 记录，`origin=internal`；会话过大是用户自己的内容，不记。
- Task 的命令（运行、切换审批模式、切换模型、手动压缩、恢复会话）被拒、原因是真失败时，Product Control 记一次 `task.command_rejected`：`command`、界面得到的 `reason`、`error`、`origin`、`task_id`。
  - 记：运行的 `binding_unavailable`、`mcp_update_failed`、`capacity_reached`；审批模式的 `unavailable`、`revision_exhausted`、`review_exhausted`；切换模型的 `persistence_failed`、`capacity_reached`；压缩的 `capacity_reached` 和执行不可用造成的 `binding_unavailable`；恢复会话的 `capacity_reached`。
  - 不记：状态已变、正忙、已关闭、Workspace 或目录的状态、用户输入，以及存储在请求前就已不可用。因为有 Session 关闭失败、还占着位置而被拒的压缩和恢复会话也不记：关闭失败时已记过 `task.session_close_failed`。
  - 命令的原因只由 Product Control 决定（`task_rejection.zig`），Bridge 只编码；没有原因的错误由 Bridge 当作命令失败返回，由 `bridge.command_failed` 记，Product 不再记第二次。`task.create_rejected` 也照此只记有原因的拒绝。
- 定时任务「立即运行」因 Host 时钟不可用而没能开始时，`bridge.command_failed` 记一次，`origin=environment`；以前这个错误被当作正常结果跳过。
- 运行中追加的消息没能续上当前 Run 时，Task 记一条 `input.failed`，带 `kind=additional` 和原因背后的 `error`；级别和 `origin` 与排队消息失败的规则相同。
- 用户把排队的消息「立即插入」当前 Run 时，Task 记一条 info 的 `input.insert_requested`，带 Task、Run 和消息的展示序号，`origin=user`；同一轮重复请求不再记。用户对排队的消息用「停止本轮并发送」并被受理时记一条 info 的 `input.interrupt_requested`，字段相同，Run 是被停止的那一轮。用户删除排队的消息时记一条 info 的 `input.withdrawn`，带 Task 和展示序号，`origin=user`；取回编辑把它停下时记 `input.stopped`，字段相同。用户删除一条已停止、没有执行过的消息时记一条 info 的 `input.deleted`，字段相同。继续一轮的命令（#701）未被接收时照普通消息记 `input.rejected`，动作为 `recover`。插入没能进行而回到下一轮时不另记事件。
- 用户要求恢复历史库或定时任务存储而恢复失败时，记一次 `storage.recovery_failed`：`store`、`stage`（历史库分回读、投影、构建、凭据检查、恢复；定时任务分复制、分配、编码、凭据检查、另存、恢复）、步骤返回的 `error`、`origin`。恢复后存储健康状态不变，`storage.health_changed` 不会再记。
- 后台清理没删掉一个目录，或者列不出要清理的位置时，记 `storage.cleanup_failed`（warn）：`leftover`（`session` 是任务的长输出，`workspace` 是空的自动工作目录，`retired` 是旧版本留下的程序目录）、`error`、`origin`，不带路径和编号。自动工作目录里有东西、目录已经不在不算失败，不记。
- 存储已经打开，但启动时没能把旧版本的数据补齐，记一次 `storage.upgrade_failed`（warn）：`store`（`history` 或 `schedules`）、`error`、`origin`。这次照原样使用，下次启动再补。
- Session 关不掉时，Task 记一次 `task.session_close_failed`：`task_id`、`stage`（关闭、关闭后释放、起不了关闭线程）、`error`、关闭结果 `completion`、`origin`。关闭线程把阶段和错误写进附着状态，再发布完成标志；记录在主线程合并完成时做。恢复会话丢弃候选时关不掉，由 `task.recovery_finished` 记，不在这里重复。
- 删除任务失败时，Product Control 在删除流程得知失败的地方记一次 `task.delete_failed`：`task_id`、`stage`（释放 Session、写历史）、写历史的结果、释放失败的 `error`、`origin`。用户的删除命令和之后的生命周期轮次都在这一处记；命令以 `TaskPersistenceFailed` 或 `TaskPersistenceOutcomeUnknown` 回答时，Bridge 不再记。Session 关不掉导致删除失败的，已由 `task.session_close_failed` 记。
- 审批模式切换最终失败时，Task 记一次 `task.approval_change_failed`：`task_id`、`revision`、界面得到的 `reason`、恢复前的第一个原因 `first_reason`、遇到错误的步骤 `stage` 与 `error`、`origin`。后台任务把步骤和错误带回主线程；需要先恢复会话的，失败原因和错误先存下，等切换结束时一起记。取消、正忙、需要预算不记。
- `bridge.command_failed` 不记命令的正常结果：停止、取消、回答 UI 请求时任务或 Run 已结束、请求已被回答或替换；取消压缩时压缩已不在；运行和恢复会话时恢复或续期正在进行、历史最后一次写入结果未知、Session 正在关闭或暂无空闲；取消添加附件时正在两步之间；自动工作区根目录已被另一次修改抢先；窗口外框文档已被替换；在第一次投影发布前读取。定时任务的输入不合法记 `origin=user`。附件模块已记录的清理失败（`CleanupFailed`），Bridge 不再重复记。
- 文件预览、描述、列目录、媒体预览、变更对比和拖放添加附件这几个异步命令，在到达 Product 之前就失败的（请求读不懂、窗口不对、连接不对），记 `bridge.command_failed`；回给界面的内容不变。预览在打开前已被释放或替换是正常结果（`StalePreviewRequest`），不记。到达 Product 之后的失败由 Product 自己记。
- §7.2 的启动结果由单实例仲裁记录。§12 中反馈附带的日志与 §13 的读取脚本已实现；"打开日志文件夹"与"导出诊断包"、§6 及 §14 中相应的验证仍待实现。

后续每一步完成时同步更新本节。

## Office 组件

由 UI 进程记录 `component.requested`、`component.state_changed`、`component.retired` 和 `component.unavailable`。阶段变化可带组件、目标、版本、操作、接收字节、耗时及归因。安装或修复失败时，`component.state_changed` 另带安装器遇到的错误名，服务端拒绝下载时带 HTTP 状态码。下载进度不逐块写日志。路径、URL、子进程输出和凭据不进入这些事件。

Task 卡片上的拒绝或继续未被接受时，Task 记 `office.request_refused`，带 Task、轮次、动作和原因（`request_unavailable | not_offered | component_not_ready | run_not_completed | task_busy | conversation_held`；`conversation_held` 是共享会话现在不能发送，`origin=environment`，其余为 `user`）；「继续」的消息未被接收时照普通消息记 `input.rejected`，动作为 `office_continue`。
