# MetaWork UI 设计规范

> 状态：MetaWork 全部用户界面的唯一设计 source of truth；未通过对应能力验收的界面不得出现
> 设计基线：MetaWork 自有的“明亮界面 + 紫色任务流”；外部产品和参考图只用于提炼交互模式，不构成可复制的布局、品牌或组件规范

## 1. 文档职责

本文档定义 MetaWork 全部用户界面的规范语义。登录、主界面、设置、全局能力页面、平台窗口呈现与后续 capability-gated 界面都以本文为唯一设计真源；其他文档只能链接或提供不产生新设计语义的摘要。

本文定义：

- 用户可见的信息架构与术语；
- Workspace、Task 和一次执行在界面中的关系；
- Task 内容、当前状态、审批、权限、结果与错误状态；
- 左、中、右三栏及输入区的职责；
- 品牌资产使用、Design Token、Foundation 组件与产品视觉；
- 国际化、主题、动效、响应式、平台适配、可访问性和验收矩阵。

本文档不替代其他 source of truth：

- 产品范围与行为以 [产品需求](requirements.md) 为准；
- 系统边界、Renderer/Host/AgentCore 职责以 [高层架构](architecture.md) 为准；
- AgentCore 事件、线程、所有权和生命周期以 [AgentCore 集成契约](agentcore-integration.md) 为准；
- AgentCore 产品能力与投影以 [AgentCore 集成契约](agentcore-integration.md) 为准；
- Renderer 的稳定 module root、目录 owner 与依赖方向以 [工程结构与所有权](project-structure.md) 为准；平台资产生成合同归对应分发文档与构建清单；
- 测试归属、平台证据和未验证能力以 [验证规范](validation.md) 为准。

品牌 SVG、用途图标、`metask-tokens.css`、Foundation 组件和产品样式是本文的可执行实现，不是并列规范。实现不得自行引入新的品牌 primitive、组件语义、页面布局或 capability 表达；发现实现与本文冲突时必须显式裁决并同步收口，不能反过来把偶然实现写成设计真相。

设计稿中出现但当前能力尚未满足的功能必须隐藏、禁用并解释，或明确标注为后续能力；不得用前端模拟状态制造已经可用的假象。

## 2. 产品设计命题

MetaWork 是面向本地工作区的桌面 Agent 应用，不是终端模拟器、聊天应用、完整 IDE 或通用 Agent 门户。

应用启动后直接显示主界面；可信根 Snapshot 建立前不得开放 mutation。Account 登录只决定内置 Metask provider 能否取得授权，不得替换或遮住主界面；New task 是否可以发送仍只服从 Product Control 的 execution admission。

进入主界面后，界面持续回答六个问题：

1. 当前在哪个 Workspace 和 Task；
2. 新 Task 将使用哪个模型；
3. 当前任务是否仍在工作；
4. 是否正在等待用户决定；
5. 已经完成、验证或失败了什么；
6. 最终产生了什么结果。

技术对象不直接成为产品文案。ABI、Host revision、Run ID、事件连接和原始诊断默认只进入 Advanced Diagnostics。

MetaWork 的视觉记忆点不是装饰性的暖色、通用衬线大标题、品牌吉祥物或大面积卡片，而是：

> Task 启动前，Composer 清楚表达 Workspace 与模型；Task 启动后，中间区域优先显示用户输入、Assistant 回复与当前需要处理的状态，不展示 Agent 执行流水。

首个正式视觉版本使用明亮中性工作面和公司紫色品牌系统。紫色只标记品牌、主动作、当前选择、键盘焦点和当前活动轨迹；成功、等待、失败与中断继续使用独立语义色并配合文字或图标。界面不能退化为暗色原型的亮色翻版，也不能只是把既有青绿色字面量替换成紫色。

### 2.1 当前 ABI v1 capability profile

当前 AgentCore 集成合同已为以下既有界面提供可验证数据；target availability 与平台证据见[验证规范](validation.md)，ABI 接受语义见 [AgentCore ABI v1 合同](agentcore-abi-v1.md)。Skill catalog、typed Skill Run 与 Composer Slash 使用同一 Workspace/Task snapshot 和 Run product path：

- 文本流、工具开始/进度/结果、Run progress、usage、context warning、auto compact、retry 和 stream done；
- tool permission 同步用户请求；AgentCore ABI 虽保留 Ask question，但 MetaWork Agent 不开放对应 built-in；
- Workspace current / Task pinned Skill catalog、typed Skill Run 与独立 Skill rejection；
- Run 状态、六种终止原因，以及 Session 是否仍可继续；当前 AgentCore typed `run_state` observation 由 Product 投影为 Current activity，并按 transition sequence 丢弃过期观察。

因此当前产品在 Task 内容区显示用户输入、Agent 可见输出、权限决策面、唯一当前状态、紧凑 Tool 摘要和必要的终止结果；工具异常详情按需在所属 Tool 行下方展开，不展示 Run 用量，context pressure 提醒按需出现在 Composer 附近，历史自动压缩记录不单独占据入口。普通信息不足时，Agent 通过可见回复说明问题并结束当前 Run，用户从 Composer 继续，不进入结构化 Question wait。可见的工具摘要按 Host 锚点呈现在所属 Run 的阅读流中。当前 PermissionProfile 只定义并开放 `请求批准 | 完全访问`；Plan、plan approval、空的 Files changed 概览模块、持久权限管理和 custom UI 均保持隐藏。成果只在所属 Run 存在可信交付记录时展示紧凑文件列表，不显示空模块；文件名、相对路径和大小描述交付时的记录，不能当作当前文件仍存在或未变更的证明。脱敏时隐藏整条路径，不显示猜测的文件名。文件动作由 Host 重新验证后开放，普通工具文字和文件变化不产生该列表。Renderer 不解析工具参数、stdout 或普通文本来猜测这些状态；Current activity 只来自 Host 对受序列保护的 `run_state` 以及 typed text、Tool、retry、context 和 output control event 的产品投影。当前 Renderer 合同已提供独立 Workspace projection、Task-bound ExecutionConfig facts、正式设置 route、设置与 New task 共享的默认 API/模型选择，以及 New task 的 PermissionProfile 选择；跨重启 rebind 等仍须等对应 capability 落地后才能宣称可用，差距由 [验证规范](validation.md)明确记录。

上述边界同时约束 Agent 对话渲染：工作过程必须在 terminal 前随真实 Snapshot revision 可见，终态的折叠入口遵循[对话渲染机制](#72-agent-对话渲染机制)；过程与正式回复保持主次层级，用户可以检查 Tool 证据而无需离开阅读上下文。该信息架构只呈现实际到达的 commentary 与 typed activity，不承诺 Provider 在每个 Tool turn 输出自然语言，也不允许 Renderer 为提高信息密度而生成中间对话、推断模型意图或补造进度。

### 2.2 Capability 标记

本文在每个依赖未落地合同的章节就地标记状态，不要求实现者只靠本节的全局免责声明推断：

- **当前**：现有锁定合同可以提供，仍需按验证矩阵确认具体实现；
- **目标**：产品行为已经批准，但必须等标注的 Host、Bridge、persistence 或 AgentCore capability 完整落地后才显示；
- **未来**：只保留设计边界，不进入当前实现范围；
- **混合**：章节同时包含当前与 gated 行为，具体条目必须继续标注。

未达到依赖条件的目标或未来 UI 必须保持隐藏，不能用 Renderer 推断、静态假数据或 disabled 空壳提前占位。

## 3. 用户可见对象与术语

> Capability：**混合**。Task/Run、Account 状态与当前事件对象已经存在；独立 Workspace、binding epoch history 和 typed Outputs 按各自目标 capability 落地。

### 3.1 对象关系

```text
Account
├── Metask identity and API catalog
├── Custom Provider registry
└── Default execution selection

Project（可空归属；Manual Workspace 提供默认目录）
└── Task（独立绑定实际 Workspace）
    ├── Bound execution generation / model
    ├── User instructions
    ├── Agent responses and work activity
    ├── Current execution
    ├── Decisions and permissions
    └── Outputs
```

- `Workspace` 对用户显示为 `Workspace / 工作区`。
- `Account` 只负责 Metask 身份与授权；`Models` 将有效的 Account 授权映射为内置 Metask provider，并与用户管理的 Custom Provider 一起提供模型配置。Account 退出后 Metask provider 对新的 catalog/resolve 失效，自定义来源与已交付给既有 Task/Run 的 binding 不受影响。
- `Custom Provider` 是一个明确协议、endpoint、credential 状态和模型目录的 Host-owned 配置，不是第二个 Account identity。
- `Workspace` 是独立产品对象，不能只从 Task 路径反推。
- 产品对象就是 `Task / 任务`；每个 live Task 在当前进程中持有一个内部 Agent `Session`，但 Renderer 合同不暴露 Session 身份。
- `Turn` 和 `Run` 通常不直接命名，用当前活动、排队、停止和结果表达。
- 一项 Task 可以包含多次用户补充和多次执行；停止一次执行不会删除 Task。

当前 Renderer 产品合同为 `metawork.renderer-bridge` 固定 revision 1：`connect`精确协商后才开放产品路径，snapshot根节点包含无 secret `capabilities`、`account`、`models`、`newTaskAdmission`、`skillManagement`、`mcp`、`workspaces`、`scheduledTasks`与 `tasks`且不维护局部版本。Account只发布 Metask identity/authorization状态；Models 独立发布 provider catalog、起始偏好、persistence health 与 Custom Provider；Product Control 的 `newTaskAdmission` 只发布通用创建资格，精确 shape 由 [Bridge 合同](renderer-bridge-contract.md)定义。三者可以形成合法的独立状态组合：界面保留账号、模型 intent、历史 Task与恢复动作，只禁用当前选择或通用创建资格不满足的 New task 发送，模型菜单仍可恢复选择，不把 Models或 Product admission失败误报成账号失效。Workspace独立于 Task发布，durable Task不携带 Account identity、API Key元数据或 connection credential locator。快速开发阶段直接原地 hard cut合同内容，不提供临时形态兼容层或可选字段退路；任何合同类版本标识的变更都必须先得到用户显式同意。Agent内部 Session route identity不属于 Renderer产品模型。

### 3.2 规范术语

`en-US` 文案定义产品语义，`zh-CN` 是首个完整本地化版本。

| English source       | 简体中文        | 使用说明                              |
| -------------------- | --------------- | ------------------------------------- |
| Workspace            | 工作区          | 实际工作目录与授权身份                |
| Project              | 项目            | 会话组织归属，关联默认目录            |
| Task                 | 任务            | 用户可持续补充的工作上下文            |
| New task             | 新建任务        | 不使用 New session                    |
| Skills               | 技能            | MetaWork 用户 Skill 目录与健康        |
| MCP                  | MCP             | 可信服务、连接状态与已发现工具目录    |
| Account              | 账号            | Metask 登录、身份、授权与退出         |
| Providers            | Provider        | 用户管理的模型服务、协议、地址与凭据  |
| Models               | 模型            | 用户自行添加的模型与服务配置管理      |
| Custom Provider      | 自定义 Provider | 用户创建并由 Models 持久化的 Provider |
| Model                | 模型            | 新 Task 的执行模型，不称模式          |
| Task Panel           | 任务面板        | 当前 Task 的统一右侧详情容器          |
| Task information     | 任务信息        | 执行模型与任务 authority 的只读说明   |
| Current activity     | 当前活动        | Agent 此刻正在进行的可观察动作        |
| Plan                 | 计划            | 只在有真实结构化计划时显示            |
| Outputs              | 结果文件        | 用户关心的最终交付，不称 Artifacts    |
| Files changed        | 文件变更        | Agent 实际修改过的文件集合            |
| Needs your attention | 需要你处理      | 权限审批或计划确认                    |
| Allow once           | 允许一次        | 仅批准当前请求                        |
| Stop task            | 停止任务        | 停止当前执行，不删除任务              |
| Stopping             | 正在停止        | 等待真实停止结果                      |
| Interrupted          | 意外中断        | 与明确失败区分                        |
| Show in Finder       | 在访达中显示    | Windows 为 Show in Explorer           |

## 4. 主窗口信息架构

> Capability：**当前**。持续可达的主界面、独立 Workspace projection、左栏、New task、Settings overlay、Task 内容与统一 Task Panel 已进入当前 shell；未通过 capability gate 的模块与标签仍必须隐藏。

本轮回复展示交付成果时，在最后一张文件卡片或最后一项媒体下方放置轻量文字入口「查看全部成果（数量）」，点击打开当前 Task 的右栏成果列表。数量取可信 conversationOutputs 的总数并随 Host 投影更新，不从文件树、正文或工具文本推断；未知、0 项或本轮没有交付成果时不显示。文字使用 12.5 px、400 常规字重与次要颜色，仅配小右箭头，无按钮底色、描边或独立标题；与文件卡片之间保留约 10 px 间距，排在复制、时间和模型之前。断连时禁用操作。

顶部右上角只保留「任务信息」和侧栏折叠/展开两个图标按钮，不提供独立工作目录入口，不显示成果文字和数量。侧栏开合保留当前标签及内容；首次打开且没有当前内容时，有可信成果投影则默认显示「交付成果」标签。文件树入口位于侧栏标签栏内，按需展开与收起。图标保持明确可访问名称与悬停提示，桌面命中区32px、触屏至少44px；成果数量变化不自动开栏。对话内的「查看全部成果（数量）」始终激活同一成果标签。 展开时也可单击中央内容区空白处收起，保留标签、已加载内容与宽度。仅空白布局区域响应，不响应正文、文件卡片、输入框、按钮或弹出的菜单；拖动、文本选择、组合按键点击与键盘激活不得误收起。

成果列表展示全部可信交付物并保留 Host 顺序，不仅展示文档。按 Host 当前内容描述区分类型：每项采用左侧缩略图、右侧文件名的紧凑横排：图片显示保留比例的缩略图，视频显示首帧及播放标记，文档及其他文件显示文件类型图标；列表不直接铺开大图或播放控件。点击可预览的项目后打开或激活对应文件标签；图片显示大图，视频显示带原生控件的播放器且不自动播放，可通过「交付成果」标签回到列表。每项保留文件名与适用文件菜单；类型未知、加载失败或不支持内嵌时仍保留文件入口，不按扩展名伪造可预览能力。媒体复用既有按可见区域加载、解码许可、容量限制、资源释放与授权失效规则；脱敏或断连时不读取媒体。

### 4.1 总体布局

```text
┌───────────────────────────────────────────────────────────────┐
│ Integrated title/command bar · context · search · controls    │
├──────────────┬────────────────────────────────┬───────────────┤
│ New task     │ New task Composer              │ Task Panel    │
│ Workspaces   │ or Task content                │ when useful   │
│ Task groups  │                                │               │
│              ├────────────────────────────────┤               │
│ Account      │ Composer / execution control   │               │
└──────────────┴────────────────────────────────┴───────────────┘
```

默认尺寸：

- 一体化命令栏：默认 52 px 产品视觉基线；Windows 沿用历史实现的 40 px 标题栏，macOS 交通灯安全区由 Host geometry 注入；
- 一级导航位于最左侧，常规桌面宽 64 px，底部放置账户与应用入口。旁边的任务列表默认 320 px，可通过分界线在 240–480 px 范围内调整并保存偏好，支持键盘方向键。调宽热区保持透明，悬停与拖动不显示整高彩色线；键盘聚焦时仅在中点显示24 px中性短标记。空间不足时收窄显示中的列表，为中央工作区保留 360 px，保存宽度保持原值；
- 横向工作区：`app-window` 继续用 Grid 管理命令栏与工作区两行，并作为可用宽度的唯一 owner；工作区内部使用受父级约束的 Flex，子栏及其内容不得反向撑宽父级或成为自身宽度计算的测量源。扣除停靠的一级导航与任务列表后，剩余空间默认按中央 Task stage 2 份、Task Panel 1 份分配。停靠时中央 Task stage 与 Task Panel 都只设置 360 px 硬下限；最小宽度约束优先于保存比例，保存比例优先于默认 2:1；
- Task Panel：停靠态保存其在剩余工作区中的比例，默认 `1/3`；分界线仅在停靠态出现，拖拽和键盘调整以 16 px 为步进显示实际宽度，再换算为比例保存。其动态可调范围为 360 px 至“剩余工作区减去中央 360 px”，不另设上限。侧栏采用 Standard 风格的无回弹过渡：展开约 260 ms 自然减速、收起约 200 ms 加速退出并在末段淡去。停靠栏使用 `flex-basis` 过渡，内部内容保持目标宽度，避免收起过程中反复挤压换行；拖拽调整直接跟手且不使用过渡；扣除左栏后的空间少于 720 px 时改用右侧非模态 overlay，默认 400 px 且不允许拉伸，overlay 使用不参与工作区布局的 `transform` 过渡。退出期间内容随面板保留到实际动画结束，但立即退出可访问与交互树；快速反向打开复用当前内容并从当前位置继续过渡，不等待旧动画后卸载新内容。内容继续接受当前 Task 与授权状态更新，不冻结旧资源；无动画或减少动态效果时及时完成退出。空间恢复后沿用保存比例。入口、显隐和比例属于应用布局，用户可独立开合或通过具体对象入口展开；无 Task、无内容时也允许打开空栏，不触发普通 Run 或审批状态驱动的自动开合；
- 已有 Task 不额外占用独立内容标题区；Task 名称只在顶部命令栏显示，使用 14 px、400 常规字重；
- 中间正文推荐最大宽度：760 px；
- 表格、diff、日志和文件预览可以使用中间区域的可用宽度；
- 左栏任务导航与对话阅读区使用约 6 px 的细滚动条，允许占用少量内容宽度，但不为左栏额外预留常驻滚动条槽位；左栏滚动条贴近栏的右侧边缘，内容仍保留正常内边距；不显示独立轨道底色和上下箭头。滑块使用低对比中性色，悬停与拖动时适度加深，深浅主题保持相同结构；滚轮、触控、键盘和拖动均继续操作原滚动视口，历史阅读锚点与自动跟随语义不变；
- Native 主窗口声明 320 × 520 logical px 的系统最小尺寸，保证窗口不能被缩到 Renderer 已定义布局下限之外；960 × 680 仍只是窄窗口回归样本，不是固定设计画布；
- Task Panel 的停靠由扣除桌面左栏后的 720 px 最小工作区决定，而不是单独的 viewport 断点；低于 820 px 时左栏和 Task Panel 互斥，低于 620 px 时 Task Panel 使用全宽 overlay；低于约 560 px 时命令栏隐藏次级文字。

常规桌面上，命令栏左侧开关控制任务列表，一级导航和账户入口始终可达。低于 820 px 时两栏合为浮动抽屉，默认收起；命令栏按钮打开抽屉，选择页面、任务或新建任务后关闭，Escape 和点击遮罩也可关闭。抽屉开合不改写桌面列表的显隐与宽度偏好，回到桌面宽度后按偏好恢复；最小化或隐藏产生的空视口不视为变窄。左侧占用变化时，中央与右栏按保存比例重新分配。右侧栏显隐与对象选择分别管理：常驻开关、关闭、Escape 与窄窗互斥操作控制显隐，打开具体对象可显式展开右栏。切换或删除 Task、切换主页面及目标失效只清空不再适用的内容，保持右栏显隐与比例。显隐默认关闭，在本窗口会话中保持，不建立每 Task 记忆。折叠只改变视图，不改变 Task、审批或运行状态。

在已有任务或工作台工具页面收起左栏时，命令栏在搜索图标之后显示「新建任务」按钮。手动折叠和窄窗自动收起使用同一入口。按钮复用左栏新建任务动作，打开草稿并聚焦 Composer，tooltip 显示当前平台的快捷键。已进入新建任务页时隐藏命令栏按钮。左栏展开时由左栏提供入口。

消息入口位于最左侧图标栏的「工作台」下方、「插件」上方，接入 MetaTeam 后显示带可访问名称的消息图标。未读总数大于零时显示图标角标，超过 99 显示「99+」，可访问名称包含未读数。宽窗中，消息左栏的显隐与工作台任务列表分别管理。窄窗中点「消息」后抽屉保持打开并显示会话列表，选择会话后关闭。

收件箱复用左侧列表与中央阅读区。左栏顶部直接放置成员搜索框，不显示新建任务入口，支持按名称或用户名搜索；成员列表紧随其下。搜索框聚焦时仅加深原位的灰色边框。已有消息的成员按最近活动排在前面，显示头像字、名称、最新消息摘要（自己发出的以「你：」开头）、时间和未读数，没有摘要的未读行显示最近一条未读的时间，历史会话末尾自动加载更早的会话。其余成员按名称平铺在同一列表，显示头像字和名称；出现重名时附上用户名以便区分。自己发给自己的会话名为「我自己」。阅读区使用中性背景，会话选中态沿用工作台侧栏的灰阶高亮，未读数量使用强调色。选中会话后，阅读区按日期分隔显示与该成员的消息，最新消息在底部，顶部可以加载更早的消息。消息头部在发件人和时间旁标出「新」和「由 <agent> 发送」：「新」标在本次打开会话期间第一次出现时还未读的收到消息上；消息在前台进入可视区域约 500 ms 后提交已读，Host 确认成功后自动清除已读范围内的「新」，无需重复点击会话。未看到或已读确认失败的消息保留标记，晚到回执不得清除其他账号或会话的标记。解析不了的消息显示为一行灰色说明（「1 条消息无法显示」，含设备凭据的为「1 条消息含设备凭据，已隐藏」），不带内容，同样可以标「新」；会话行的最新一条无法显示时，摘要处显示同样的说明。自己发出的消息在气泡下方显示「已读」或「未读」，群发逐个列出「成员：已读/未读」，悬停可见已读时间。消息正文可选取，每个关联项紧随正文显示为气泡内的灰阶附件。打开会话后，卡片自动补齐关联项的标题和类型。标题独占一行区域，过长时最多显示两行；下一行左侧显示类型和编号，右侧放工作台入口。等待读取或无法读取时保留编号。点击附件标题或图标打开详情。点开入口后弹窗按类型显示：任务（描述、进度、状态、负责人、创建人、位置、更新时间、最近进展、进展记录、可点开的子任务），文件（大小、类型、分类、位置、上传人、时间、等宽字体的内容预览、「下载」按钮及其结果），项目（描述、分类计数、可点开的文件列表）。从子任务或文件继续点开时，弹窗左上角出现返回按钮。没有查看权限、已不存在或暂时读不了时，弹窗里直接说明，收件箱其余部分不变。会话读取失败时，提示显示在该会话的阅读区顶部并提供重试。

消息日期仅居中显示日期文字，两侧不显示横线。消息页的成员搜索区、存储提示条和会话标题下方不叠加横向分隔线，通过留白与轻微底色变化区分；搜索输入本身与左右栏的必要边界保留。

消息中的任务详情保留完整标题，下方用一行展示所属项目（可识别时）、编号、进度和负责人，关闭或删除等状态也在此处显示。正文先展示最新进展及其作者、时间，再显示任务描述。历史进展、子任务和更多信息默认收起，展开后可查看记录和完整位置等属性。经确认可交接的任务在详情底部提供继续工作会话、继续草稿或新建会话的主操作，其他方式收进菜单。选择关联已有会话时，同一弹窗保留任务标题，按最近使用列出会话，支持按标题和目录搜索。选中后须显式确认，关联保存成功才打开对应会话；返回详情保留阅读位置和展开状态。每张任务附件最多显示一个工作台入口。有可用默认会话时直接继续，只有一个去向时可直接打开会话、草稿或归档历史；有多个去向且无可用默认会话时，通过「选择会话」菜单选择。会话名称仅在选择时展示。草稿和会话可以并存，草稿各自保留内容、目录与模型。从任务详情新建工作草稿时，输入框顶部标明来源任务的标题和编号，正文仅预填含编号的可编辑要求，让 Agent 先查 MetaTeam 的最新进展再继续处理。草稿可勾选「引用原消息」，默认不勾选。勾选后预览原消息，首次发送时将发送人、代发 Agent、时间、任务编号及逐行引用的原文附在用户要求之后。取消勾选保留已编辑的要求。恢复同一草稿时保留其原消息及勾选状态。进入已创建的会话（包括继续处理、关联已有会话和恢复已创建的结果）时使用常规输入框。创建回执不明时，工作台锁定目录与模型并提供核对入口，核实成功后打开实际会话，首条输入由用户确认发送。

阅读区底部是回复框，与任务输入框同一个外壳：圆角容器、无边框输入区、右下角圆形箭头发送按钮，占位文字为「写消息…」，Enter 发送、Shift+Enter 换行。每个会话有自己的回复框，切走再回来时内容和发送状态不变；发送中外壳处于运行状态，输入框只读，其他会话此时发送会提示还有一条正在发送。发送成功后消息立即出现在会话底部，本人当前新发的气泡以约400 ms从发送瞬间输入框左侧文字的实际位置斜向滑入右侧气泡，终点按底部跟随后的气泡位置测量；短暂的只读视觉副本越过滚动裁切区移动，原消息保留布局且供辅助技术读取，视觉副本不参与交互或重复朗读，结束、滚动、窗口变化或离页时清理并显示原气泡；文字沿连续阻尼曲线飞出，起止速度平滑衔接，文字保持原尺寸；接近落点时才渐显气泡背景，末段融入小于1 px的轻微回弹，不在到位时另起一段跳动；消息同步与自动滚动到底部不打断动画，用户主动滚动或操作时可直接收住，文字与气泡最终作为整体运动；不使用圆点过渡或裁切，不推迟发送或伪造已送达状态；历史消息、切换会话和同步接替不重播，减少动态效果时直接显示。同步把它存进本机后由本机的那一条接替。失败时在输入框上方用一行小字说明原因；只有没收到答复或服务出错时显示「重试」，被拒绝时提示修改后再发。点击成员即可在阅读区使用这个输入框。该成员没有历史消息时，聊天记录区域留空。

停用或移除 MetaTeam 连接时，如果用户正在消息页，返回工作台。连接中显示连接状态。授权被拒绝时，说明可能是授权失效或设备尚未确认，并提供重试和「打开连接器」。暂时无法读取且没有可显示的内容时，显示错误、重试和请求详情；已有内容时，在阅读区顶部用横幅注明内容的读取时间并提供重试。本机消息库临时保存在内存中时不显示常驻提示；磁盘已满或不可用时，阅读区顶部另用一条横幅说明，它与连接状态无关。

### 4.2 窗口模型

首个正式版本采用单主窗口模型：

- 多个 Task 在同一窗口内切换；
- 后台 Task 不因切换而停止；
- 系统通知用于提醒后台 Task 等待用户、完成、失败或中断；
- 多窗口属于后续能力，不进入当前设计范围。

### 4.3 一体化窗口栏

主窗口使用 `hidden_inset_tall`：Renderer 命令栏承担自定义标题栏的产品视觉，不叠加独立的标准系统标题行。React 绘制产品 header，以 SDK 正式标记声明拖拽区域及交互排除，并绘制带固定 `data-metawork-window-control` 语义的窗口按钮；browser-side Bridge 只把窗口按钮转换为受限 Host command。Native SDK/OS 承担 native hit test、拖动循环、系统菜单、resize、close policy 与真实窗口状态；SDK 缺失的原生输入路径只按[已登记兼容能力](architecture.md#35-native-sdk)补齐。React component 不推断平台、不直接调用 transport，也不持有原生窗口 identity、handle 或执行权。

- 命令栏与一级导航共用背景色。品牌标志与操作图标组拉开间距：标志后额外保留30 px留白，使左栏开关与下方新建任务图标按中心线对齐；左栏开关和搜索之间沿用4 px按钮间距。一级导航常驻且系统窗口按钮安全区允许时，品牌标志与下方导航图标居中对齐。左侧按钮组右侧的标题栏空白可拖动窗口。任务列表和中央工作区的上沿由同色细线相接，侧栏与工作区的竖分隔线及其交互高亮均从命令栏下沿开始。
- macOS 保留系统交通灯；Windows 由 Renderer 绘制最小化、最大化/还原与关闭按钮。Host 只发布 `rendererControls` capability、`maximized` 真值和安全 inset，browser-side Bridge 将它们转换为 document dataset/CSS variables；React 不读取平台名或调用 transport，最大化与还原使用互斥的可访问按钮，由 Host 真值控制显隐；
- 产品 header 默认视觉基线为 52 px；Windows Renderer header 沿用历史实现的 40 px 高度，每个 window control 使用 46 px 命中宽度并贴齐窗口右缘。关闭 hover/focus 使用系统危险红色，其余按钮保持中性色。macOS 交通灯与可拖动 top band 的真实安全区以 Host geometry 为准；
- MetaWork 品牌标志位于命令栏左端、左栏开关之前，避开系统窗口按钮的安全区。命令栏另承载当前 Task 名称、全局搜索、只读任务信息、Task Panel 常驻开关和按需异常/审批定位入口；不在 Task 名称前重复 Workspace，`左栏开关` 只控制能力与 Task 导航，不兼任 Task Panel 开关；
- 主窗口启用 SDK `window_drag_regions`，`WindowTitlebar` 仅在真实 header 声明 `data-native-window-drag`。标题栏内按钮（含 disabled 与 SVG 子节点）、输入、选择框、标签、链接、disclosure、可编辑/可聚焦内容及其他交互子树必须自身或由可命中的外层显式声明 `data-native-window-drag-exclude`；SDK 不自动推断产品控件语义。动态动作与菜单沿同一规则。inert 子树的可命中外层仍保留排除标记，避免浏览器跳过 inert 内容后命中可拖动 header。菜单、popover、tooltip、select/combobox、dialog/drawer 及其 backdrop 的实际 portal 根统一显式排除：Windows 原生区域不会因任意 DOM 遮挡自动消失，浮层即使挂在 header 之外也必须声明 no-drag。不维护几何镜像。普通标题文字保持可拖动；业务控件保留点击、编辑和键盘行为，不因原生拖拽取消或移动窗口；
- 窗口 resize/maximize/restore 由 Native SDK/OS 执行，browser-side Bridge 由 SDK 正式 resize event、动作受理后和重新获得焦点时触发同 generation 的 `refresh`。窗口状态只从 `connect/refresh` 响应投影；动作确认不代表原生交互完成。刷新最多一个在途请求并合并后续需求，新动作和原生变化使旧读取失效；卸载后迟到响应不得恢复 UI 或覆盖新文档。不得因 resize、layout 或 command failure 重新 `connect`。React 只由 Host 的 `maximized` 真值选择互斥按钮；
- SDK/OS 独占原生按下、命中、拖动循环、双击时间/距离与系统偏好；Windows 使用 SDK 正式 WebView2 非客户区支持，macOS 使用 SDK/AppKit 原生事件。应用不监听拖拽 pointerdown/mousedown、不选择浏览器点击计数动作、不实现双击计时，不通过 Bridge 发起手势或模拟窗口位移。声明区域按实际呈现位置与缩放参与 SDK 命中，不再由应用额外裁剪到固定 native top-band；React 不注册标题栏 double-click 或 context-menu handler；
- window-chrome bootstrap capability 不依赖 ProductDelivery connection，仅接受同文档的 connect/refresh/disconnect 与 `minimize | toggle_maximize | close` 固定按钮动作；不接受手势、window id 或任意 action。SDK 拖拽独立于这两种连接，登录/连接失败页仍保留系统窗口交互；
- 正常连接、恢复成功和普通操作成功不持续占据命令栏；只有同步失败、命令失败或其他确实需要用户行动的异常才显示状态入口；
- 异常反馈由唯一 Renderer 协调层按来源及对象协调；并行 Task 的结果不得互相覆盖。命令栏突出当前上下文的首要问题，并保留查看其他适用问题的入口；账号操作结果的完整说明位于账号操作上下文，命令栏只提供导航，生命周期遵守 §4.4；
- 已有 Task 的标题附近提供键盘可达的“任务信息”纯图标只读入口，所有宽度均保留图标、完整 accessible name、tooltip 和可见焦点，不常驻文字标签；左栏折叠时仍可用，New task 与无 Task 时隐藏。右侧栏开关由应用外壳提供，在主工作界面的各内容页面常驻，使用匹配实际显隐的 accessible name 和 aria-expanded；无 Task 或无内容时仍可操作，不因任务暂无文件而隐藏或禁用。设置仍使用覆盖层，底层开关与工作面共同 inert，不丢失先前显隐选择。窄窗将命令栏审批定位收为有完整 accessible name 的图标按钮，保证两侧栏开关与搜索不会被长标签遮挡；
- 根启动或连接失败界面的应用工具栏只保留产品 identity、语言入口与真实窗口控件；语言不能藏进尚不可进入的设置；
- Renderer 关闭按钮必须进入平台的 user-close 语义并遵循 manifest `close_policy = hide`，后台 Application 与计划任务继续运行；重新打开由 Native SDK 托盘菜单进入 Application 的 `showWindow`/`focusWindow` capability，显式 Quit 才进入应用 shutdown；
- 不使用 `chromeless`；系统 resize frame、Snap Layout、拖动、双击、系统菜单、DPI 与高对比行为只按真实平台验收声明，不由 WebUI 模拟。Renderer 只绘制按钮并提交固定语义意图，不复制这些底层行为；
- 语言、API、模型和诊断进入设置或对应任务上下文，不常驻命令栏；
- 不在命令栏放 ABI、protocol、Host mode 等工程状态。

平台文案、路径、快捷键和文件管理器动作按 OS 切换。

### 4.4 反馈协调与生命周期

业务接入负责从已有 typed 事实生成反馈、提供真实可用的动作及有效性依据；Renderer 组合层统一协调身份、替换、关闭、可见性和优先级；共享呈现只负责正文、操作、详情与可访问性。恢复动作仍经原业务入口校验和执行。各业务维护自己的映射，不通过错误文本推断结果、服务健康或共同故障。

机制严谨，界面简洁。日常反馈默认用一句话说明事实，只突出一个必要动作；原因明确时不叠加泛化错误标题，普通成功自然结束。用户判断影响和选择动作所需的信息直接呈现，技术诊断不作为每条错误的标配按钮。局部校验、资源读取失败、复制结果与工具执行证据继续由所属上下文呈现。

- **当前状况**按来源及受影响对象更新，只有原来源的可信状态可以确认解除。连接恢复与可信同步由连接 owner 确认；普通 Snapshot 到达、静默时长或成功提交某条命令都不能代替连接恢复事实；
- **操作结果**区分命令被接受、明确提交、明确失败与结果待确认。接受不等于完成；已提交的操作不会因后续视图刷新失败而变成业务失败。刷新失败只归连接状况，不在操作所属范围重复保存“最新状态尚未加载”；同步恢复后以业务事实确认结果，仍无证据时保持待确认，不能自动重发或把同步成功解释为操作成功；
- 操作反馈绑定来源、对象和能够取得的请求身份。同一展示周期内重复状态只更新，不反复播报；迟到返回不能覆盖更新请求的结果。关闭只隐藏该周期的展示，不改变业务状态或确认恢复；独立问题不得因其他来源的成功而被清除；
- Account 的最近错误不代表 Metask 当前健康状态。没有最近结束 attempt 的身份时，不声称某条错误属于本次请求；本 Renderer 的账号命令被接受后开启新的展示周期并重置关闭选择，保留返回的 attempt 身份，并主动请求接受确认之后的可信同步。同步后的已知状态在新周期允许展示和播报一次；仍在处理时保持处理中，旧错误只能表述为当前仍记录的问题，不因未观察到中间清空而吞掉相同错误。需要精确关联异步结果时，由业务 owner 补充事实，本机制不补造关联；
- 待确认状态不能冻结业务来源的观察。账号错误或安全诊断与进入待确认时的观测不同后，恢复最近结果的正常展示；相同观测的重复同步仍不能证明操作完成。新事实不被认定为该次请求造成，也不触发自动重放；
- 同一反馈只有一个完整说明位置，其他标记负责导航。账号最近结果靠近账号操作，跨页面连接状况使用全局入口；历史 Run 结果仍归对应 Run，Task、草稿和其他局部操作结果不进入全局反馈集合。同一来源的新操作开启自己的展示周期，成功只撤下该来源的操作说明，不按 Task 或 Workspace 范围清除其他独立问题；
- 诊断按来源保留低频入口：连接诊断位于根故障页或全局连接入口内，账号诊断位于设置页账号区，Run 诊断绑定对应轮次，目录选择失败在所属草稿的输入框下方说明，更新检查诊断位于检查失败的更新弹窗中，必要的诊断在同一处展开。入口与临时说明的关闭独立，仅消费已清洗的安全数据；没有对应事实时不制造诊断。替代入口可达后才撤下原详情按钮，不建立全局诊断集合。展开控件使用可访问 disclosure，声明展开状态和正文关联，位于可卸载正文之外，收起后焦点保留；
- 目录选择结果绑定发起时的草稿、连接与呈现上下文，迟到的 picker 或读取结果不得迁移其他草稿、强制导航或移动焦点。目录已选择但后续读取失败只归连接来源，保留原草稿；取消或成功不追加常驻说明。附件反馈继续绑定原草稿与操作 identity，由附件区域呈现，清理结果未知不伪装成功；
- 模型表单、审批回复、改名、归档、删除与定时任务等已有局部结果时，只由所属表单、请求或管理位置解释，不再重复发布全局错误。缺少明确失败事实的命令异常保守表达为结果尚未确认，后续读取失败不能推翻已提交结果。其他 Task 操作按独立来源在当前操作区呈现，不以同一 Task 范围互相覆盖；操作诊断位于该 Task 的任务信息，归档记录也可在其管理行查阅，草稿的目录选择诊断随失败提示展开，目录 Skill 刷新诊断由工作目录控件承接，已有 Task 的目录 Skill 刷新诊断归入任务信息。通知导航无法定位对象时可使用全局提示，但不得把读取失败再归为通知故障；
- 动作资格取实时业务状态；关闭说明不得移除仍具备资格的恢复入口，持续状况的恢复操作保留在对应业务操作区。历史 Run 的终态摘要不能整条关闭，新轮不清除旧轮事实。关闭、展开与展示周期按对象隔离，仅存于 Renderer 会话，不写入 Bridge 或持久化。安全代次变化清洗旧投影与诊断，账号展示按所属上下文重置；其他来源的在途操作身份、防重复标记及反馈 token 继续有效。generation 更换才清理旧连接的操作身份与展示周期，迟到回执不得释放新操作。可信投影重读期间，暂缺的对象或索引不得解释为对象已删除；
- 初次恢复的最近结果与历史信息不作为新错误自动播报；新展示周期和明确的新状态才通知辅助技术。状态变化、详情展开与关闭不得丢失键盘焦点；桌面与约 390 px 窄窗、明暗主题均须通过真实 WebView 检查。

## 5. 左栏：能力与 Task

> Capability：**部分当前、部分目标**。Renderer 合同已提供 MetaWork 顶层与 Workspace/Task 分离的 AgentCore Skill catalog projection；本地 package/inventory、详情与管理 mutation 是本次目标合同。shell 已提供稳定 New task、全局 Task 与项目导航和左下角账号入口。工作台提供 Skill 中心、消费 Host-owned management/Runtime/admission 事实的连接器页面和持久定时任务。

### 5.1 Task 列表与路径上下文

工作台侧栏从上到下提供独立的「新建任务」动作、已接通的工作台工具、项目和最近任务，随左栏开关展开或收起。搜索由标题栏或命令面板提供。

- 新建任务、可操作的项目目录行与 Task 行使用紧凑行高、对齐的高亮边缘和中性状态样式。滚动条不缩窄高亮范围。粗指针设备保留至少 44 px 的命中高度。项目目录行与 Task 行在操作菜单展开时沿用当前项底色，菜单关闭后恢复悬停或默认状态；
- “项目”“最近”标题左边缘与文件夹图标对齐。组内保持紧凑行间距，项目区与“最近”以分组留白区分；
- 左栏保留全局 Task 列表，并按 [Task 列表、项目与排序](#56-task-列表项目与排序) 额外展示按归属组织的项目导航，并提供显式“添加项目”；不提供全局 Workspace 切换器。只消费同一 canonical snapshot 中的 Workspace、项目入口状态与所属 Task；项目入口状态不改变全局 Task 列表，Host 撤销授权并移出 Snapshot 的 Workspace 不生成可点击的死入口；
- Task 被选择后使用自身绑定的 Workspace 路径，不提交额外的全局 Workspace 导航动作；不同路径下的后台 Task 都必须持续可见；
- 无项目草稿默认选择 Automatic Workspace，项目草稿默认采用项目关联目录，已有明确目录选择优先。Automatic intent 的工具带按钮显示“选择工作目录”；此时不提前创建 Workspace 或 Task，首次发送才请求 Host 分配 Automatic Workspace。用户可以在发送前切换到已有 Manual Workspace 或打开原生目录选择器；用户确认目录后即完成授权并只更新草稿上下文，不得追加 trust 确认、自动创建 Task 或发送已有内容。选定 Manual Workspace 后，按钮显示目录名，悬停可查看完整目录。创建后可在右上角的任务信息查看已选目录。选择器先显示最近使用的已登记目录，支持展开全部，或按名称、可展示的路径搜索所有目录。输入框和 Skill 管理页在范围读取失败时展示原因，并提供重试。
- New task 草稿按可空项目身份隔离，目录作为本槽位属性保存默认、明确 Manual 或 Automatic 选择。改目录保留文字与附件；从全局草稿进入项目草稿时，仅在目标没有内容或明确目录选择时迁移，目标已有任一项则保留两份并打开目标，通过轻量提示说明原草稿已保留。项目默认目录在目标槽位解析，已有 Task 草稿仍按 Task identity 保存；
- Workspace projection 的 `kind` 是 Host 事实；一个 Manual Workspace 可以承载多个 Task，Automatic Workspace 精确归属一个 Task；
- Composer 的工作目录控件选择、登记或重新授权 New task 路径，目录选择保存在项目草稿内。设置作为覆盖整个 主界面内容区的长期 surface 打开，保留窗口壳层和底层内容的挂载，拥有自己的分区导航与内容滚动，关闭后恢复原工作面；
- 历史 Manual 目录经 Host 恢复检查仍可用时可直接点选，不显示“需要访问权限”或要求重复目录选择器；真实失效目录才显示“目录不可用”并提供重新选择。再次打开历史 Task 只保证可浏览记录，能否继续执行还必须服从 §6.4 的 Conversation 与 execution binding 规则；
- MetaWork 重启后，左栏直接使用 Product 恢复的 Task 列表和顺序；点击 Task 打开其已保存时间线，不自动创建新 Task、不重放最后一次输入，也不把恢复的 `interrupted` 显示成仍在运行；
- `taskHistoryPersistenceHealth = degraded` 本身不显示常驻提示；`retainedTaskHistoryCount > 0` 时，左栏 Task 列表以一行静态说明告知有多少已保存 Task 无法在当前版本打开且已原样保留，不提供动作、不阻塞任何操作。`history_read_only` Task 正常出现在列表中，Composer 以 placeholder 说明只能查看，菜单中的重命名、归档与删除不可用。`read_failed / corrupt / write_failed / outcome_unknown` 显示非阻塞保存提示，但不得禁用 Composer、Task 操作、Workspace 选择、权限响应或取消。Host 发布 recovery available 时，提示内提供“使用新的存储继续”，并在就地确认中明确当前文件会保留为恢复副本；Renderer 只提交当前 snapshot revision，不选择路径或操作文件。取消不改变状态，失败保留提示，成功等待 Host snapshot 收口；
- Task 行不保留可见的文字状态标签。运行中使用紫色旋转 loading 图标，需要处理或失败使用对应语义图标；完成使用醒目的实心提示点作为一次性未读提醒，颜色沿用主操作色。Host 只为最新 terminal `completed` Run 发布 nullable 未读 identity；后台完成时显示，用户打开该 Task 后只有中央工作面未被 Settings、搜索、窄窗左栏或非停靠 Task Panel 覆盖，且应用页面可见并获得焦点时才确认并隐藏。当前可见 Task 完成后可直接确认，不闪烁自身提示点；遮挡、失焦、Bridge 失败或 stale acknowledgement 不得提前吞掉提醒。Task 再次完成新的 Run 时重新显示；归档等价于明确处理当前完成提醒，恢复时不复活旧提示点。
- 未归档 Task 的重命名、归档和删除通过左侧 Task 行的右键菜单访问；归档任务由设置管理，当前归档历史工作面提供恢复及返回归档列表入口。停止当前运行仍保留在内容区作为即时运行控制；不存在独立的“结束任务”动作。
- Task 重命名使用 Foundation 模态 Dialog，具有“重命名任务”标题、名称字段以及取消和保存动作，任务标题区只展示名称。打开时绑定目标 Task identity，聚焦并选中原名称；菜单关闭不得抢回焦点，Tab 焦点限制在 Dialog 内；关闭后的焦点沿用 Foundation Dialog 默认行为，不额外聚焦任务行或导航入口。点击保存、保存按钮的键盘激活与输入框 Enter 统一提交，IME 组合期间 Enter 不提交；空白名称不可保存。未提交时取消、Escape 或点击遮罩丢弃草稿；保存中禁止重复提交、编辑与关闭，结果返回或完成超时对账后解除关闭限制。明确拒绝保留草稿并在 Dialog 内显示原因；超时遵循既有读回对账且不自动重发，未确认时明确提示。成功关闭并由 Host projection 更新任务标题和侧栏；目标被删除、归档或变为只读时关闭，迟到响应不得关闭其他编辑或清除新草稿。窄窗保留边距，字段和操作不得横向溢出。

### 5.2 全局能力入口

> Capability：**当前与受 gate 目标**。Skill 入口只依赖现有 AgentCore discovery/catalog；定时任务入口依赖 Schedule 持久状态的投影、后台 Host timer/notification 与真实 Task admission。连接器入口与 route 已进入稳定 shell；当前合同由 Product MCP 的 typed 管理能力、Runtime/catalog availability 与新 Task authority 三类事实共同驱动，页面不得把其中任何一个状态冒充另一个。

一级导航的「工作台」「消息」「插件」「定时任务」入口在图标下方常驻显示名称，使用 11 px、400 字重、14 px 行高，图文间距 4 px；图标与名称共用一个按钮，保持至少 44 × 44 px 命中区及完整可访问名称。导航列宽 64 px，单项宽 56 px、最小高 60 px，长名称可自然换行；未读角标保留在消息图标右上方。悬停或键盘聚焦仍可提示完整名称。仅在工作台页面选中；进入插件或定时任务时选中对应工具入口。宽侧栏顶部保留「新建任务」，消息入口不在宽侧栏重复显示；最左侧图标栏由上到下排列「工作台」「消息」「插件」「定时任务」，图标提供悬停提示与可访问名称；不在宽侧栏重复显示工作台标题或这两个工具入口。消息与任务页面共用这些图标入口。底部账户区域保持不变。进入「插件」（技能或连接器）与「定时任务」时，隐藏整个工作台宽侧栏及其调宽控件，不显示新建任务、消息、项目和最近，也不保留空白列；只保留最左侧图标导航与当前管理页。返回工作台或消息时按原有展开状态与宽度恢复，不覆盖用户布局偏好。窄窗仍提供图标导航抽屉入口。顶部折叠按钮只控制任务或会话宽侧栏，一级图标导航在桌面上始终保留；插件/定时任务页没有宽侧栏时，按钮保留原位置并置灰，提示「此页面没有可折叠的侧栏」，不改变工作台侧栏的展开和宽度偏好。窄窗仍通过同一按钮打开必要的导航抽屉。当前工具使用中性选中样式并设置 `aria-current="page"`。「插件」统一承载技能与连接器，页首显示「插件」标题与简短说明，页面内提供「技能 / 连接器」分段导航。任一类型的数据尚未加载时，仍保留标题和分类导航，允许切换到另一类型。两类内容共用搜索和添加的布局，搜索词随切换保留；添加按当前类型打开技能来源菜单或连接器配置。两个类型使用各自已有的真实状态、权限和管理动作，进入任一类型均保持侧栏「插件」选中。

- 返回工作台恢复当前 Task 或草稿。新建任务是任务列表和命令栏内的独立动作；
- 一个能力可用时只显示一行；后续能力按真实 owner 与使用频率增加，不预留 disabled 占位、不用 `More` 收纳尚不存在的产品；
- 点击能力入口保留主界面左栏和 Task 选择，只替换中央 route；点击 New task 或 Task 回到对应页面。Settings 覆盖整个 主界面内容区，保留窗口壳层和底层内容的挂载，不重复显示或操作 Task 左栏；
- 能力页面打开期间后台 Task 继续运行，左栏的 `Needs your attention`、Running 与失败信号继续更新。

### 5.3 Skill 中心

> Capability：**当前合同**。页面默认显示个人 Skill，范围控件可切换到任一已授权的 Manual 工作目录。展示的目录、管理操作与启用设置对应当前范围。

中央工作面沿用主界面内容底色与轻量标题。技能中心采用最大 1040 px 内容宽度，开放式双列排列；当主面板宽度小于 760 px 时改为单列。只有分组标题下保留分隔线，技能项之间用留白区分，不加卡片描边。
三个页面的主面板负责纵向滚动，滚动条位于主面板右缘，内容列居中。

页面与列表：

- 页首右侧依次放置常驻的圆角搜索框、低强调刷新图标和中性主按钮 `Import`。导入按钮使用与连接器添加按钮相同的加号。搜索按名称、用途和调用名即时筛选，提供清空操作；窄面板将工具栏放到标题下方，搜索框占用剩余宽度。导入、重新导入或卸载成功后仍自动请求 catalog reconciliation；显式 Refresh 是恢复与外部文件变化入口；
- 资产列表展示当前范围。搜索过滤 display name、description、invocation 和 argument name；资产计数与分组从筛选结果派生。所选目录的问题独立展示，搜索时仍可见；
- `pending_verification` 独立进入“等待验证”，其他资产进入「技能」分组（英文为 `Skills`）；空分组不渲染，同一资产不重复。普通技能列表不重复显示「技能」标题、计数或分组横线，直接接在类型标签下；需要处理/等待验证等实际状态分组仍保留名称和计数。目录问题在资产之前按 code 和可空 invocation 独立展示与计数，即使没有 winner/资产也保持可见；asset issueCodes 仅解释关联问题，不再重复计为目录问题。不猜测冲突双方，不提供选择 winner 或通过单 Skill 启停消除冲突的动作；
- 技能项使用 40 px 中性圆角图标底座，名称为 14 px 常规字重，下一行显示 12 px 单行用途说明，名称与说明左侧对齐；长文本截断并可通过悬停或详情查看完整内容。需处理状态文字保持可见。由 Host 标识为内置的技能在名称旁显示带细边框的「内置」标签。可查看的技能正文在详情弹窗中展示；
- 能精确映射到当前范围 catalog 的资产在行尾显示独立启用开关。catalog 或 selection 不可用、身份无法确认时，开关不可操作；
- 打开详情的按钮与开关是并列控件。开关最小命中区为 44 × 44 px，开启时与连接器、定时任务共用绿色状态 token，关闭时使用中性边框色。控件提供文字和键盘焦点，等待已提交的策略与范围读取结果后更新。窄面板仍将开关保留在技能项右侧，状态由开关及其可访问名称表达，不重复常驻「已启用」文字；
- Skill invocation、display name、description、argument name、文件名和用户内容不翻译；页面标题、范围、状态、动作、错误和空状态进入完整 locale catalog。

目录：

页面提供当前范围的 Skill 导入操作。

当前范围的目录问题独立呈现。页首刷新以该范围的 catalog 为目标，失败时保留最后已提交的视图。正常根检查结果不占用常驻列表。

详情弹窗：

- 点击行主体打开与连接器、定时任务同款的居中模态弹窗。窄窗保留安全边距，长内容只在正文区域滚动，标题和底部操作保持可见。正文按技能名称、用途说明、可读取的技能正文呈现。打开详情时读取有权查看的 `SKILL.md`，以只读 Markdown 呈现正文，跳过文件开头的元数据与重复标题。禁用、等待验证、需要恢复和目录问题就近显示；
- Markdown 禁止 raw HTML、script、远程 embed 和隐式网络加载；文件区只允许查看 package 内受支持的文本资源，不形成通用仓库或磁盘浏览器；物理路径、raw diagnostic、credential、内部 handle 和 hash 不进入普通详情；
- 详情底栏与连接器一致，左侧提供当前可执行的启用或停用，右侧提供卸载。卸载使用独立确认弹窗，显示技能名与删除范围，初始焦点落在「取消」。启停失败只在发起操作的技能详情中提示，也可在列表中按名称说明。等待恢复时显示可执行的重试。导出与重新导入仅在具有对应权限时出现在右上角「更多操作」菜单。
- 打开时聚焦标题，关闭后焦点回到原行的详情按钮。异步刷新不抢焦点或关闭用户正在阅读的详情。

导入弹窗：

- 页首 `Import` 与详情菜单中的 `Re-import` 提供相同的来源选择，选择 `Choose .skill or .zip` 或 `Choose folder` 后打开对应 Host 原生 picker，再进入同款居中预览弹窗；当前产品合同尚未开放 Skill 导入拖放，因此不显示不可兑现的拖放热区，也不提供 GitHub、skills.sh、URL、市场或代理配置；Renderer 与 Native SDK UI/input 的边界以[高层架构](architecture.md#31-renderer)为准；
- Native 选择先生成 window-bound、一次性 staged capability；Renderer 只消费 opaque preview identity。Preview 显示名称、description、`SKILL.md`、文件清单、总大小、候选 invocation 和机械安全检查结果；导出同样通过 Host 原生目录选择取得一次性目标 authority，由 Host 生成规范文件名并写入，不让 Renderer提交路径；
- 导入和重新导入的确认区显示所选范围；
- 同名目录、相同 invocation 或 external asset 都必须在确认前说明精确影响，安全默认是取消；不提供自动重命名 invocation、静默覆盖或“仍然继续”绕过失败。新增个人技能与 Host 标记的内置技能具有同一调用名时，提示个人版本安装成功后会优先于内置版本；
- 确认显示目标调用名及新增、受管更新或未登记目录替换的精确影响。更新说明保留启用设置，替换说明保留原目录副本直至验证完成。同步提交期间显示 Working；发布后通过 Host 最近操作和资产状态显示等待验证、可用、已回滚、需恢复或结果未确认，不伪造后台进度。验证失败后的新尝试重新选择来源，不复用已消费 grant。busy 等接纳前拒绝允许显式再次确认；源/目标变化要求重新准备。传输失败同步最新状态并提示结果未确认，不自动重试。关闭、换页或断连撤销未提交准备；已发布事务继续收口。

状态、空状态与恢复：

- 未完成的文件恢复与 catalog 等待验证都进入“需要处理”分组，分别显示“需要恢复”和“等待验证”。详情沿用现有 Retry，严格消费 Host canRetry；需要恢复时不尝试读取可能正在移动的 definition，也不显示普通导出/替换/卸载动作。management 写失败或结果不确定必须在中心级说明重启后重新加载并尝试恢复，即使已没有资产行；不得承诺重启必定修复目录访问或文件占用。
- `ready` 展示已提交 inventory 与 health；`degraded` 保留可用资产并独立展示目录问题。issue 只使用 bounded code、scope 和可选 invocation，不显示 raw diagnostic；
- refresh pending 只禁用 Refresh 并显示 `Refreshing…`；失败保留最后 committed view 并提供 Retry，不清空成“没有 Skill”；
- 首次目录加载且当前范围为空时显示加载提示；`unavailable` 显示恢复说明与 Refresh；真正 ready/degraded 且当前筛选无资产才显示空状态；
- 全局空状态提供 `Import skill` 与 `Create in new task`。后者只打开预填 Text draft；返回 Skill 中心保留搜索，不持久化瞬时弹窗或操作进度；
- delete/uninstall 确认必须写明个人范围，并把安全的 Cancel 作为初始焦点。成功后焦点移到相邻行或分组标题；失败保留资产和操作入口，不静默消失。

### 5.4 MCP 服务

> Capability：**目标合同**。Renderer 通过 revision 1 strict snapshot 与 transport-discriminated typed command 管理 Product MCP 的 Desired Registry；Runtime/catalog availability、credential submission、OAuth operation 和 Admission Authority 是彼此独立的 Host capability/state。页面始终可达。`capabilities.mcpManagement` 决定是否提供管理动作，`mcp.availability` 描述当前运行时和目录的可用性。其余动作按 Host 发布的资格分别显示。

连接器位于「插件」页的「连接器」标签（英文为 `Connectors`），共享插件页首、常驻搜索和添加入口。配置和诊断使用 MCP 指明协议。连接器页面沿用定时任务的内容底色、有界阅读宽度、标题和低强调搜索。页面默认展示用户现有服务。服务按状态分组，与技能共用开放式双列排版：40 px 浅灰图标底座、14 px 常规名称、12 px 单行连接说明、88 px 最小条目主体及12 / 24 px 行列间距；主面板不足760 px时单列。普通可用/已停用分组不额外显示标题、计数或横线，列表直接接在类型标签下；只有需要处理的异常分组保留标题与分隔线。不显示逐行横线或状态竖线，连接异常继续通过真实状态文字与图标表达。启停常驻右侧，编辑/删除在悬停或键盘聚焦时显示，触屏始终显示。窄窗允许页首动作和服务信息换行，保留需要处理的状态、常用操作和启停开关。详情与 Add/Edit 使用定时任务同款居中模态弹窗，窄窗保留视口边距。弹窗正文独立滚动，标题及添加、编辑的底部动作保持可见。弹窗使用统一遮罩、焦点陷阱、Escape、关闭按钮和触发点焦点恢复。

#### 服务列表与详情

管理可用时，页首右侧的「手动添加」按钮沿用定时任务页的按钮样式，点击后打开添加弹窗。空列表提示用户可在 Task 中将接入说明链接交给 Agent。已有服务时，在同一行显示带可访问名称和悬停说明的刷新、搜索图标。搜索就地展开，关闭时保留筛选并可重新打开清除。

列表占据完整管理页宽度；每个服务行都为带文字状态的启停 switch 保留固定位置，switch 与打开详情的主点击区是并列交互元素，不能嵌套，切换不自动打开详情。连接配置被遮蔽或 legacy approval 尚未完成时仍显示 switch，但以 disabled 状态配合同行的明确问题状态引导用户进入详情，不能直接移除控制而让启停能力不可发现。停用只收缩后续新 Task authority且可恢复，直接提交并显示已打开 Task 不变的结果；启用在没有已允许工具时同样直接提交，只有恢复非空 tool allowlist 时才确认并明确将重新开放的工具数量。正常服务行省略工具数量和“新任务可用”的重复摘要，右侧提供编辑连接、删除服务图标和启停开关；异常、待授权、正在连接及待选择工具的状态仍在行内显示，已有 Task 引用数继续保留。编辑直接打开该服务的编辑弹窗，删除进入同一确认流程；图标有悬停提示和可访问名称，各操作受该服务和管理层当前状态约束。

点击连接主体打开详情弹窗。Add/Edit 与详情复用弹窗样式，分别呈现对应标题和动作。弹窗关闭时保留列表滚动与筛选并把焦点还给原触发点。目标服务从 authoritative projection 消失时关闭弹窗并恢复到列表上下文。弹窗内正在保存或执行服务管理操作时禁用关闭、取消、遮罩和 Escape 退出。

分组顺序固定为 `Needs attention / Available servers / Disabled`，空分组不渲染；状态同时使用细色轨、文字和语义图标。正常产品状态收敛为 `Connecting / Connected / Needs attention / Disabled`。只有 `applyStatus = applying` 的当前候选行显示 Connecting；全局单步期间冻结冲突动作，健康行仍显示自己的工具可用状态。失败结果按成员保留，即使其他成员随后成功也要继续提示；行内重试只重开该成员，整体重试才重开全部失败。已知失败调用 `metawork.mcp.applyConfiguration`，不要求重启。Core 接管结果未知则单独提示重启确认，并冻结连接、catalog 和授权操作，不能伪装成某一成员网络故障。desired-disabled 服务始终归入 Disabled。被现有 Task 引用的行显示实际版本的引用数；已停用或删除成员的保留总数即使没有 Desired 行也须可见。停用后的编辑只保存配置，详情须说明现有任务保留已应用配置、重新启用后才应用修改。OAuth 删除确认必须说明停止续期、当前授权到期后现有任务不可用。

详情用 `Connection → MCP handshake → Tools` 展示连接进度。详情按当前状态呈现至多一个主要处理动作，相关诊断并入同一提示。其后依次显示 Tool permissions、Connection and authentication、默认折叠的 Advanced settings 和危险操作。连接尚未就绪且没有已知工具时隐藏 Tool permissions；有已知工具时，工具列表用紧凑行显示名称和真实 Checkbox，区域标题汇总已授权数；仅在工具不在当前目录中或已授权但新任务暂不可用时显示逐行提示。长列表限制高度并在列表内部滚动。新发现工具默认关闭。Connection 显示完整 executable/endpoint 与授权状态；秘密值只显示 `Set / Replace / Missing`。测试连接与编辑连接使用紧凑的图标按钮，提供悬停提示和可访问名称，窄窗保持并排。`Test connection` 始终是连接详情内的可选诊断，不是正式 apply gate；测试进度、启动失败和最终结果只在 Connection 区域的同一状态行显示。测试期间禁用测试按钮并隐藏上次结果，完成后以 Host 投影显示本次结果。正式 Runtime 不可用时，顶部恢复动作只能调用正式 apply 或 refresh，不能用候选测试冒充恢复。`Refresh tools` 只刷新当前正式 Runtime catalog。

空 registry 是可管理的正常空状态，显示 Add server；management capability 未接通才显示不可用说明。没有 MetaWork-owned 可信 catalog、签名与 publisher verification 前不显示 marketplace、推荐、publisher trust、Resources、Prompts、Apps、Tasks、Workspace override 或占位入口。交互基线参考 VS Code、Claude、Cursor、Continue 与 Hermes Desktop，但不复制其配置格式、市场数据或信任结论。

#### 添加、编辑与工具授权

用户模型只有两层：连接服务、选择工具。手动添加沿 `继续 → 检测连接 → 确认添加 → 保存并加载服务 → 选择允许的工具 → 新 Task 可用`；Agent 安装沿来源 Task 的安装卡自动完成配置和首次精确工具授权，不要求重复 Add/Choose tools。每次工具调用仍沿既有权限。手动发现工具但 allowlist 为空时，详情提供 Choose tools；已自动授权则呈现当前可用状态。连接测试是详情内的次级诊断，不作为常规成功步骤。

手动添加的 Streamable HTTP 表单仅要求填写显示名称和服务地址，名称在上。输入无效地址时在字段下方说明格式要求。地址按普通连接配置保存，使用默认协议策略和请求超时。点击「继续」在弹窗内检测连接，检测期间可取消。若服务返回可保留请求方法的同源重定向，则按服务指定的地址重新检测一次，进入第二步时展示实际检测的地址。失败保留名称和地址并显示提示。

握手通过或收到认证要求后，在同一弹窗显示名称、地址和认证方式。检测到的选项预选并标注「已检测」，用户可改选或返回修改地址。选 OAuth 时显示可用的客户端注册选项，点击「添加服务」保存待授权配置并进入详情，详情提供「登录」动作。其他方式提供可展开的请求头，值使用 password 输入，在提交、返回或关闭后清除。点击「添加服务」验证当前配置，握手通过才保存并进入详情。

手动添加与编辑中的 HTTP 服务地址使用普通地址输入，不要求用户选择地址凭据属性。已有敏感地址按其保存属性继续使用 password 输入，只显示域名，不回填完整地址；替换连接时明确要求重新填写完整地址，关闭或提交后清除输入。

编辑连接沿用添加表单的宽度、字段和底部动作样式，以显示名称、服务地址、身份认证和 OAuth 客户端选项为主，直接预选已保存的认证及注册方式，不显示不可切换的连接类型卡片。更换已有认证连接的地址或启动程序时，提示需要重新配置密钥或登录。添加和编辑表单均不暴露协议策略和请求超时；首次添加使用默认值，编辑时沿用该服务已有值。

STDIO 服务由 Agent 接入，已有服务可在详情中管理。Edit 的 command 与有序 argv 使用独立字段，无修改保存不经过命令字符串；只有用户明确改为编辑完整启动命令时，才按本机桌面平台成对分词与格式化，保留空参数及字面值，并拒绝管道、重定向和变量或命令替换。cwd、environment slot、auth、协议策略、timeout 与 OAuth 注册和标头保持 typed。OAuth 只适用于 Streamable HTTP。

Add/Edit 的提交按钮分别使用 `Add server` / `Save connection`，其显式提交授权对应的完整 typed connection。首次手动添加在检测通过并点击「添加服务」后保存 connection fingerprint，编辑直接随替换事务保存；按钮不声称默认关闭的工具已经向 Task 开放，也不再让用户重复 `Review connection`。Add 默认 enabled 且 tool allowlist 为空，Edit 在底层仍提交完整 replacement，并对新目标重新生成 approval；提交前不产生 child/network/credential/browser effect。schema 1 迁移留下的 unapproved 配置才显示一次 `Connect and enable` legacy action，Renderer 不自行比较 fingerprint。

Agent 安装以 Host 操作状态卡显示在来源 Task 和连接器页面，普通进度不要求点击，也不自动导航或抢占已打开表单。缺少凭据时只显示专用 password 输入；只有凭据计划跨 origin 传递凭据时使用 Host 确认，OAuth 使用现有授权流。进行中可按精确身份取消；凭据在提交、目标/revision/generation 变化或离页时清除，不回填或重放。安装完成保留完成历史；后续启停与目录有效性由正常服务状态呈现，不显示成仍在连接。

#### 登录、刷新与故障反馈

Connection approval 后按 auth mode 收敛：None 进入 ready-to-enable；Static 的每个 secret slot 与 OAuth pre-registered client secret 使用普通 password input，显示名称、已设置/缺失状态与保存/取消动作，已保存值不回填。输入清理与提交遵守 [Renderer Bridge 合同](renderer-bridge-contract.md)；超过凭据存储 UTF-8 字节上限时，在本地阻止提交并明确提示上限与修改方式，不截断输入；提交期间禁用重复保存，失败显示既有 mutation 反馈。OAuth 先显示 discovery progress，再由 Host-owned consent 展示 canonical resource、exact issuer、requested scopes、redirect 与 registration plan，确认页须事先说明确认会替换现有授权、确认后取消或浏览器失败仍需重新登录；具体 grant 退休边界以 [Product 架构](product-architecture.md#25-mcp-authority) 为准。用户确认后才打开系统浏览器。缺少 DCR 与 pre-registered client 时回到可操作的 `Existing client required`，不泛化成 unreachable。OAuth operation 全局占用时，其他 OAuth action 显示 busy，目标 server 的替换/删除/授权动作禁用；其他 server 管理和普通 Task 不被冻结。新的服务连接等待授权结束，页面必须明确说明；已打开 Task 的工具不变。列表与详情分别显示等待恢复授权和正在更新授权，恢复完成后自动连接，期间不提供重试连接或取消 refresh。ready 但当前未加载目标连接失败时，按 Host `canAuthorize` 保留重新登录出口，同时保留显式连接重试；裸 401/403 不显示为已确认 token 过期。

授权以失败结束时，安装状态卡与连接器详情的授权提示显示失败步骤、原因与 HTTP 状态，并逐字显示服务端返回的 error 与 error_description；新一次授权开始后不再显示旧失败。

仍有效授权上的周期性后台目录刷新保持既有可用状态，不反复切换列表分组或显示全页刷新进度；显式刷新仍呈现其操作进度。真实到期、正式目录收缩及失败按对应事实呈现，不能以后台作业存在推断工具不可用。自动刷新调度失败或持续失败暂停时，提供明确诊断并保留可执行的显式刷新动作，不让页面永久卡在刷新中。

配置应用、整体目录可用性和单服务健康分别呈现。应用失败保留用户配置与仍适用于相同来源的正式健康事实，没有该服务观测时显示未加载，不推断网络不可达；只有正式 Activation 的单服务失败可显示不可达。整体 Activation 失败不能因各行显示未加载而变成全局可用。同 ID 改变连接来源后，旧健康与工具发现不能证明新来源已连接。未接管的配置通过重试连接再次 apply；已接管但缺目录时重试刷新，孤立连接测试不恢复正式准入。

Add/Edit/Enable/Disable/Delete 成功保存后自动 apply；Rename 与 tool-only mutation直接更新对应产品事实。apply 成功才原子安装新 Manifest/Activation/Admission，失败保留已保存 desired 并允许重试。已打开 Task 保持创建时 authority；UI 不暗示即时撤权。Delete、批量放行和恢复非空 tool allowlist 的 Enable 使用 modal confirmation；Disable 与不恢复工具权限的 Enable 直接提交。`runtimeAlignment = unknown` 或 management outcome unknown 时禁用普通编辑并隐藏未经确认的 desired 列表，但恢复文案也不得要求重启。

Refresh 只刷新当前 Runtime catalog，不应用 pending connection configuration，也不隐式发起 OAuth。refreshing 时禁用会与 catalog/authority 冲突的动作；失败保持 fail-closed new Task access，不恢复旧 catalog selection。OAuth success/refresh 只有同一 consent epoch 的 token revision 可以原子替换 Runtime HTTP auth snapshot；已开始的请求完成后才释放旧 snapshot，既有 Session 的 tool selection 不变。`reauth_required` 禁止新 Task 获得该 server，但不宣称已撤销既有 Session authority。401/403 scope challenge 进入 `Sign in again`，consent 显示原 scopes 与新 challenge scopes 的 union，不自动循环重试失败 tool call。

Host projection 发布完整非敏感 typed connection：STDIO 的 command/ordered argv/cwd/environment name，Streamable HTTP 的完整 endpoint/header name，以及用户选择的 OAuth registration plan、公开 client id 和 token endpoint auth method。environment/header value、credential locator、client secret、token、code、PKCE、动态注册所得内部材料、raw OAuth document、schema、fingerprint 和 AgentCore handle 仍不从 Host 返回 Renderer；手动填写的值仅按上述表单合同短暂存在。`redacted = true` 时明确说明 Host 移除了敏感文本，对应 `connection = null`；该状态优先于 approval/auth/desired presentation，进入只读恢复面，禁用 Connect、Enable、Edit、Test、Rename 与 tool mutation，只保留 Delete 后重新添加，不以摘要或空表单冒充旧配置。

STDIO 安全诊断区分未找到程序、权限拒绝、格式无效、其他启动失败、Host 资源不足与启动后 STDIO 关闭，并给出检查 command、安装、路径、参数或依赖的动作。只展示当前连接来源及正式尝试的事实，成功/停用后不继续显示旧失败；不回显原始 stderr，不以 EOF 宣称进程退出或臆造退出码。

连接失败横幅只反映当前目标仍有效的失败；停用、删除或相关配置变化使旧失败失效时立即清除，无关来源成功不得清除其他来源失败。需要重新登录时以对应来源的授权动作引导，不把所有 OAuth 故障统一解释为重试连接。

所有 mutation 使用当前 `expectedDesiredGeneration`，长 OAuth 流程额外使用 opaque server-bound operation id；无关 server mutation 不使 operation stale，Renderer 不参与 rebase。outcome unknown 由顶层 management health 接管，不能盲目重试；启动发现遗留 OAuth operation 时只提供 `Sign in again`，不提供 Resume。Cancel 若发生在 DCR/token request 可能发送之后，结果必须显示 `Sign in again` 而不是 `Cancelled`。DCR outcome unknown 的说明必须明确再次尝试可能在远端创建另一个 client，不能暗示 MetaWork 已撤销或复用了未知 registration。

### 5.5 定时任务

> Capability：**当前**。Schedule 拥有持久计划定义、recurrence、后台 timer admission、missed-run reconciliation、occurrence history 与通知事实；AgentCore 只执行触发后创建的真实 Run。主窗口关闭后 Host 继续在后台运行，重新启动后从 canonical store 恢复。

定时任务是与 Skill 中心同级的全局自动化页，不跟随当前 Task 的路径上下文，也不要求先创建交互式 Task。Task 回答“这一次做了什么”，Schedule 回答“何时自动触发”，Skill 回答“可选地如何执行”；页面不把三者做成父子信息架构。

没有已安排任务时，页面显示“还没有定时任务”，由页首统一 `新建` 入口创建，不展示建议模板，也不增加无法可靠推导时间规则的自然语言快捷入口。新建按钮使用中性深色底、白色文字、加号与圆角，深色主题使用对应反色。已有定义时在页首「新建」左侧显示低强调的搜索图标，点击在图标原位横向展开紧凑搜索框，与新建按钮保持同一行，不向下弹出面板；搜索过滤标题和任务指令；收起搜索框保留筛选，存在关键词时图标显示激活态，清除后恢复完整列表，不再单独展示整行搜索工具栏和总数；下面与技能/连接器共用开放双列排版：40 px 浅灰时钟图标底座，名称、任务说明、运行时间依次呈现，88 px 最小条目主体、12 / 24 px 行列间距；主面板不足760 px时单列。普通已启用/已停用任务在同一网格展示，不重复分组标题、数量或横线，启停状态由右侧开关表达；需处理任务独立保留状态分组和原因。点击任务名称编辑；立即运行、编辑、执行历史在悬停或键盘聚焦时显示，触屏始终显示，启停开关常驻。

- 标题下用一条简短说明合并自动执行、完成通知与后台运行信息；后台运行说明仅在 Host capability 支持时出现，窄窗允许自然换行。
- 定时任务直接使用自动工作区，不得因为标题或说明提到“项目”“工作区”或某个 Skill 就切换到 Manual Workspace；页面不显示 Workspace 配置；
- 页面沿用对话页的白色内容底（深色主题使用对应 surface）、居中阅读宽度、无衬线字体和克制的文字层级；搜索框使用中性边框与圆角，列表使用轻分隔线，操作控件使用中性悬停反馈，不使用统计卡、流程画布或常驻左右分栏。每行显示识别图标、名称、自然语言计划摘要、短说明、下一次/最近结果；内容区域不承担点击操作，不显示整行悬停背景和右侧导航箭头；每行右侧直接显示立即运行、编辑、执行历史的纯图标按钮和明确表示启用/停用的 Switch 开关（开启时为绿色），有可访问的最近结果时，在「最近运行」状态旁提供查看入口，不向操作栏插入额外按钮；图标按钮提供完整可访问名称和悬停说明，不使用 `···` 菜单；窄窗将操作换到行下方，键盘和触屏均可直接访问；
- 完整触发规则放在任务名称下方，任务说明另起一行；相对执行时间放在触发规则这一行的右端，使用低强调的小字号，不单独占据整行高度的列；下方任务说明延伸到倒计时下方，只为操作按钮保留空间。窄窗允许规则与倒计时换行，操作按钮放到行下方。日历规则显示频率、所选星期/日期和固定时分，如「每天 08:00」「每周 周六 10:30」；单次规则显示「单次」和原定日期时间。只有存在真实下次运行时间时才显示「8小时后执行」一类相对时间，悬停可查看绝对时间；按分钟刷新呈现，到期而 Host 尚未推进时显示「等待执行」，Renderer 不因此接纳或推进运行。Host 发布的 `admission` 表明已启用计划照现在不会运行时（未登录、绑定的是另一个账号、模型已不可用、来源已变，或已过点仍在等账号或模型），在原因位置说明，并替代相对时间与「等待执行」；未过点的等待照常显示相对时间，避免续期后的短暂等待闪烁。未启用或已结束的计划不显示倒计时；启用/停用由开关表达，行内不显示状态徽章；最近结果在名称和摘要区域标明“最近运行”，原因说明也在该区域左对齐。计划的启用状态与最近运行结果分别表达，已停用计划也保留最近一次运行结果；没有下次执行时间时不显示空时间占位。窄窗仍保留计划状态和时间，不靠隐藏信息解决拥挤；触屏下操作入口持续可见。
- 新建与编辑复用同一套居中模态弹窗与紧凑表单，按钮、焦点与下拉选中态统一使用中性色，不引入紫色强调；窄窗保留安全边距；弹窗限制在可用视口内，表单正文滚动，标题和底部动作保持可见；底部使用加宽且等宽的「取消」「确认」按钮。执行历史图标打开较窄的居中只读历史弹窗，标题与计划名称分层呈现，列表按新到旧展示时间、低强调状态与查看真实 Task 的图标入口；原因和延迟说明放在对应记录下方。空历史直接显示空态，通过右上角关闭或 Escape 返回，不另设底部关闭栏；不重复任务定义或提供编辑、删除等管理动作。任务定义在编辑表单查看，删除入口位于编辑弹窗底部左侧，使用低强调的垃圾桶图标按钮，提供可访问名称和悬停说明，悬停时显示危险色。定时任务模块不保留 Drawer 实现。名称输入位于最上方；任务内容采用对话输入框形式，工具栏复用主页对话栏的布局与控件样式，权限居左、模型居右，模型按内容宽度呈现并使用对应来源图标，权限说明在选择菜单中完整提供；重复方式与时间（旧间隔计划另有间隔）使用标签和值同一字号、同一行的紧凑控件，宽窗横排且重复方式与时间等宽、窄窗自然换行，不展示未接通的有效期设置。权限只显示已接通的 profile，新建时采用当前默认值，编辑时显示定义已固定的值；帮助文案明确无人值守运行在权限不足时停止并进入待处理，不提供临时升级或后台审批。任务内容只有一段 Text 指令，不提供 Workspace、Skill 类型切换、Skill 选择器、catalog revision 或参数配置；需要采用某个全局 Skill 时由用户在指令中说明。每次 occurrence 由 MetaWork 分配新的 Automatic Workspace，界面不要求用户理解或选择 Workspace；
- Host 投影 `automaticWorkspaces = false` 时，已有计划仍可查看，但创建/编辑不可保存；不得静默采用当前或第一个 Manual Workspace；
- 频率菜单只提供 `单次 / 每天 / 每周 / 每月`；每周、每月分别展开可多选的星期/日期二级菜单，首次选择默认当前星期/日期，最后一项不能取消。选中后保持二级菜单展开，点击外部或 Escape 收起，最终由表单确认保存。收起后显示「每周 周一、周三」「每月 1日、15日」，按升序展示。移除每年新建选项。已有每小时、每年和固定间隔定义不被静默转换。
- 单次的「时间」同时显示日期和时分，并在同一 Foundation 弹层内分别设置。宽窗把月历和时分选择并排，窄窗通过「日期」「时间」页签切换。月历高亮已选日期，提供上月、下月和「今天」，早于今天的日期禁选。方向键移动日期，Page Up 和 Page Down 翻月。选择结果立即显示在时间控件里，关闭按钮或 Escape 收起弹层并把焦点还给触发器。所有频率共用小时、分钟双列选择和文字规格。时分列表使用细窄的中性滑块和透明轨道，悬停或键盘聚焦时提高滑块对比度。校验失败在时间区下方显示提示。回填、保存与日历规则起点遵循[定时任务需求](requirements.md#511-定时任务)。每月不存在的日期跳过，不自动挪到月末。Renderer 只提交 Host 可验证的结构化 recurrence，不拥有 timer 或 occurrence；
- 表单不重复展示运行摘要或时区说明；protocol、generation、Unix seconds 和 catalog revision 不进入产品文案；
- 定时任务新建或明确改选从 Models ready候选选择完整目标，提交expected source/catalog generation，由Host解析protocol；已有定义的其他编辑保留固定绑定；`execution_changed`，以及 `admission` 为模型已不可用、来源已变或另一个账号的计划，编辑确认按[产品恢复语义](requirements.md#511-定时任务)提交当前目标证明，不要求切换到其他模型再切回，也不重复展示保存确认说明。保存、暂停/恢复、立即运行和删除使用Host typed result与item epoch。 Bridge 可用且定时任务存储就绪时可删除既有定义；后台唤醒能力不参与删除的可用性判断。编辑草稿固定打开时的 epoch，外部更新保留草稿并要求显式重新载入，不能采用实时 snapshot 的新 epoch 覆盖并发修改；timeout后刷新而不重放，起始偏好不参与已保存计划的执行资格。
- 执行历史弹窗只展示有界运行历史。每个 occurrence 链接到其真实 Task，并显示完成、失败、已跳过、延迟或等待处理及 Host 提供的原因；重叠跳过时说明上一次任务仍在运行，链接明确标为“查看上次任务”，不把 blocker 当作本次新建的结果。结果历史不复制 Task timeline；
- 删除计划不停止或删除已经创建的真实 Task。定时器到点、因上一次任务仍在运行而跳过时，历史显示 `已跳过：上一次仍在运行`。手动 `立即运行` 通过同一 occurrence 与 Task admission。最近一次运行已领取或已提交且任务尚未结束时，按钮置灰，悬停提示和可访问名称均说明上一次任务仍在运行。
- 模型 authority、Workspace authority 或定义固定的非交互 PermissionProfile 不再满足时归入 `已停用`，行内显示具体原因并要求用户编辑确认；立即运行与恢复启用在确认前禁用。occurrence 不得进入同步 Agent permission wait。未覆盖操作使该次运行以 typed 原因停止，通知只定位真实 Task 和处理原因，不提供远程批准、临时升级或继续原 Run；
- Schedule store 只使用当前 schema 1；旧 shape、未知 version 或损坏数据只进入通用持久化恢复确认面，不向 Renderer 发布迁移状态或历史 binding。确认恢复时必须明确说明原文件会保留为恢复副本；
- 每次 default occurrence 创建新的真实 Task 与 Automatic Workspace；同一 occurrence 所属 Task 的后续 Run 复用该目录。运行历史链接 Task，不展示 automatic `workspace-key`；目录保留不等于 Host 重启后恢复 Task。
- 页面不再显示“仅在 MetaWork 运行时触发”限制条。窗口关闭时 MetaWork 留在系统后台并继续计划；托盘显式退出直接进入应用 shutdown，不弹出确认，重启后定义与触发游标从 Host store 恢复；
- 已有定义时的搜索使用 `type="search"`；分区是带可访问名称的 region/list；行内各操作都有明确 button 语义，内容区域保持静态呈现。新建和编辑弹窗打开后聚焦名称输入，执行历史弹窗打开后聚焦标题；`Escape` 或关闭动作回到原触发入口，运行历史更新不抢焦点。

### 5.6 Task 列表、项目与排序

全局 Task 列表以“最近 / Recent”为标题，保留所有可见任务，每个 Task 在该列表中只出现一次；其上方展示“项目”区域，canonical snapshot 中 `projectEntry` 为真的 Manual Workspace 使用自己的 identity 和目录名称提供项目入口，Task 以独立 `projectId` 分组。Automatic Workspace 不生成项目，包括用户调整了默认目录上级位置的情形。两处任务入口共享选择、状态、完成提醒和任务操作，不复制 Task 状态或因项目展示改变绑定。

全局列表与每个项目内部共用同一排序：依次按需要处理、正在运行、排队、其他未归档的优先级排列，同一优先级内按 Task `recentOrder` 倒序；状态优先级不生成标题、分隔或独立栏目。项目之间按 Workspace `recentOrder` 倒序：

```text
Projects
  [Directory name]
    [Task assigned to this project] [status icon]
Recent
  [Task name]  [status icon]
  [Task name]  [status icon]
  [Task name]
```

- 列表不按状态拆分栏目，不显示 `Needs your attention / Running / Queued / Archived` 等状态标题；
- “项目”区始终提供添加项目入口，即使尚无项目。添加失败在入口下方提示。目录摘要的编码字节超限时说明原因，并提示选择已登记的目录。仅有入口的 Manual Workspace 生成分组；目录标题使用文件夹图标与单行名称，文件夹图标和名称分别与上方能力导航的图标、文字对齐；完整安全路径放在 hover title 中，redacted 时不显示路径。项目内任务名称与文件夹名称左对齐，空项目提示沿用同一文字起点；任务行的点击区域、悬停与选中底色占满项目列表可用宽度，不随文字缩进。不在每个任务行重复目录说明；同名目录保留 canonical identity，可通过标题的路径区分；
- 项目任务默认展开。点击目录标题或用 Enter / Space 激活标题可独立展开或收起该项目，标题通过 `aria-expanded` 提供可访问状态。按 Manual Workspace identity 将收起的项目保存在本机界面偏好中，重启后恢复。收起仅隐藏该项目的任务列表及空态提示，不改变当前 Task、工作面或全局“最近”列表。空项目展开时显示无任务说明；全局与项目列表固定隐藏归档任务，不提供归档显示开关；项目只有隐藏的归档任务时说明归档已隐藏，不误称项目没有任务；全局任务计数只计算唯一 Task，不因项目入口重复计数；
- 当前排序优先级只决定行的位置，不在视觉上形成分组；排序规则后续变化不得重新引入状态栏目；
- 任务标题使用扣除右侧状态与操作区后的可用宽度，超出时在可见区域末端淡出。悬停或键盘聚焦任务行片刻后，溢出标题在同一区域内横向滚动一次，离开后恢复末端淡出。开启减少动效时保留静态淡出；
- Task 列表项显示任务名称，状态信号与“…”按钮共用行右侧的同一位置：默认显示状态信号，鼠标悬停任务行或操作按钮获得键盘焦点时依次显示归档图标和“…”；仅选中或点击任务行不保持操作按钮显示；“…”占据状态图标原位置，归档图标在其前方，不因显隐移动文字或图标。归档快捷按钮复用菜单的禁用条件与既有归档流程，不切换当前任务。操作图标统一为 14 px，默认使用低对比中性色，按钮自身保持透明，悬停或键盘聚焦时仅加深图标颜色，不绘制独立背景块。两个操作按钮均与任务选择按钮并列；点击“…”只打开同一份任务右键菜单，不切换任务或改变草稿；菜单以按钮定位，Escape 关闭后焦点回到按钮，Enter/Space 可操作。项目内和“最近”使用同一规则。不在名称下追加 Workspace、`Default / 默认`、模型或其他配置标签；同名 Task 仍保持原名称，由用户按需重命名，不用第二行元数据替代命名；
- 运行中、排队、等待用户、失败和中断使用图标和颜色共同表达；可访问名称通过 `aria-label` 和 tooltip 提供，不在行内保留文字状态标签；
- 后台 Task 产生待处理请求时必须取得最高排序优先级，并继续由行内图标表达；
- 不能只用绿点、灰点区分状态。

应用内容区统一禁用 WebView 默认浏览器右键菜单，包括正文、空白区域、输入框与覆盖层；文本选择、复制粘贴快捷键和产品提供的操作继续可用。项目、Task 与工作区文件的业务右键菜单保留指针及键盘操作，不因禁用浏览器菜单而被阻止。

项目与 Task 的右键菜单复用 [Foundation 菜单规则](#165-foundation-组件)。Task 菜单的重命名、归档和永久删除在文字前分别配铅笔、归档盒和垃圾桶线性图标；项目菜单的“移除项目”配文件夹减号图标并使用中性色，永久删除使用危险样式。确认弹窗沿用既有圆角。项目与 Task 的右键菜单默认将菜单左上角与本次点击的鼠标坐标对齐，不额外添加间距，并在窗口边缘自动避让；Shift+F10 或菜单键打开时以当前列表项定位，关闭后焦点返回原列表项。鼠标打开菜单时聚焦菜单容器，不默认高亮子项；键盘打开时聚焦首个可用项，方向键在菜单项间移动，Enter 执行。工作区文件的菜单沿用同样的定位、避让、聚焦和焦点返回规则，内容见[文件菜单](#124-文件菜单)。

项目菜单按“打开项目目录”“移除项目”排列；打开使用文件夹打开图标与普通菜单样式，点击后直接请求系统文件管理器进入项目目录，不弹确认或切换工作面。目录不可用、脱敏、连接尚不可用或打开请求未完成时禁用打开项，移除入口保持自身语义；失败在所属项目旁按项目状态变化、目录不可用、系统文件管理器未能打开或请求未完成分别显示可读提示，不泄露路径或原始错误；提示带可访问的关闭按钮，关闭只隐藏提示并把焦点还给发起打开的入口，不移除项目或改动目录。用户可显式重试，重试成功撤下提示，再次失败重新显示。任务信息中的工作目录打开入口沿用同一规则。

项目标题在横向“…”前提供“新建会话”快捷按钮，使用与全局新建任务相同的线性图标；点击后打开该项目的 New task 草稿并聚焦 Composer，默认采用关联目录，仍可另选目录或 Automatic，复用草稿隔离和起始偏好规则，首次发送前不创建 Task、不执行 Run 或弹目录选择器。连接不可用时禁用新建入口；默认目录不可用时仍允许编辑草稿和改选其他目录。项目标题通过右键菜单或行右侧的横向“…”按钮提供同一份项目菜单；两个快捷按钮在鼠标悬停项目行或任一操作按钮获得键盘焦点时显示，与 Task 的三点入口对齐并沿用其尺寸、颜色和透明背景规则，不显示常驻下拉按钮。点击“…”以按钮定位菜单，不切换当前任务或改变草稿；Enter/Space 可操作，聚焦项目标题或三点按钮后也可用 Shift+F10 或菜单键打开。关闭菜单或取消确认后焦点返回本次打开菜单的入口。确认框默认聚焦取消，标题仅询问是否移除指定项目；提示只说明任务及其历史记录保留、执行不受影响和项目可重新添加，不引用左栏位置或“最近”等导航名称。确认后请求 Host 移除项目入口，等待期间禁用重复提交，并按刷新后的 canonical Snapshot 更新分组；拒绝或失败保留入口并在确认框提供可重试提示，超时只刷新事实而不自动重发。保留当前 Task、工作面、草稿和全部执行状态，不调用 Workspace 授权撤销或任务停止命令，不建立任务关闭重试流程。空项目和目录不可用的项目仍可移除入口。入口状态不参与目录身份或授权判定；显式“添加项目”或首次发送使用同一目录的新 Task 可恢复分组；仅选择工作目录保持已有入口状态。已有有效授权保持原样，取消或授权失败不添加。选择完成前切换工作面不得切换当前任务或迁移过期草稿；项目列表仍以 Host 的最新事实为准。

Task 菜单在归档之后提供“移入项目”或“更改项目”，打开 Foundation Dialog 并复用紧凑选择菜单，包含“无项目”。选择后提交整理，提示工作目录保持不变；关闭后焦点返回同一 Task 的稳定列表行。日常 Task 可内部拖入项目标题或“最近”标题，后者清除归属；外部伪造拖放和文件拖放不执行整理。菜单与拖放采用同一操作，连续选择不因前一个回执未到而锁定；分组只取 canonical Snapshot，超时先刷新事实，不自动重发。只读历史与关闭、删除中的 Task 禁用整理。

### 5.7 创建、命名、归档与删除

- 点击 `New task` 只打开空白任务页；第一次发送后才创建真实 Task，避免空记录；
- 标题根据首条用户指令自动生成，用户可以重命名；
- 归档从日常列表隐藏，保留记录和引用，由设置的“已归档任务”统一管理；Host 确认成功后提示“任务已归档，可在设置 → 已归档任务中查看”，提供撤销和查看。提示按准确 Task identity 绑定，悬停或键盘焦点位于其中时暂停自动消失，不抢焦点。失败保留原列表项，命令超时先对账，不自动重发；
- 当前任务归档后保留历史工作面，持续显示已归档、恢复任务和返回已归档任务，不提供可发送 Composer、重命名、模型或审批模式编辑；只读呈现由 archived 控制，不冒用 historyReadOnly；
- Task 可直接删除，无需归档。确认目标绑定 Task identity 并显示名称，明确永久删除历史、保留工作目录文件；有活动操作时显示“停止并删除”，默认焦点为取消。Host 一次受理后自行停止、收口 Session 与资源、确认历史提交再移除记录，Renderer 不编排停止和删除；
- 删除进入 `deleting` 后禁用该 Task 的重命名、恢复归档和重复删除，等待 Host 自行推进；进入 `failed` 时保留 Task 及原归档状态、显示失败信号并重新开放同一删除动作，Renderer 不显示或编排 checkpoint、Session release 等内部阶段。若此时 Task 已回到 `open`，用户也可以恢复归档，或在未归档 Task 显式发送新消息、归档，由 Host 在确认安全并接纳操作时原子清除失败的删除用例；仍为 `closing` 时只开放删除重试；
- 删除确认必须明确说明文件不会被删除；
- 有 active operation 的 Task 不能归档，必须先停止或取消并等待真实 terminal；删除允许停止并删除。deleting 保留原列表行显示进度，禁用冲突操作，命令 ACK 不等于删除成功；删除当前 Task 成功后回到新任务页并保留已有草稿，删除其他 Task 不改变当前工作面。

### 5.8 左下角账号入口

一级导航底部固定显示账户与应用入口。已登录时用头像或首字母作触发器，完整显示名在菜单顶部及触发器的辅助说明中可见。未登录时触发器显示「登录」，菜单同时提供登录、设置和检查更新。检查中和授权中显示账户图标，状态在辅助说明和菜单中提供。

点击后从入口右侧朝上展开最宽 224 px 的轻量菜单，位置随视口空间调整，视觉复用 [Foundation 菜单规则](#165-foundation-组件)：

```text
张三

设置
检查更新              v<当前版本>
反馈建议
─────────────────────────
退出登录
```

- “检查更新”使用圆形上箭头图标，右侧显示当前版本。点击后收起菜单，在独立的小弹窗中显示检查进度和结果。已是最新版时显示一句提示和“确定”；失败可重试，发现新版时提供下载入口。只有用户选择下载或官网入口时才打开浏览器。关闭弹窗后焦点回到头像入口。
- 有新版时在账号入口正上方显示独立的「新版本」轻量提示，44 × 48 px 圆角浅色按钮内上下排列下载图标与 11 px 常规文字，使用低强度品牌色边界与底色，不闪烁、不使用红点；无新版时隐藏，不占用额外空位。底部账户区与上方导航以留白区分。悬停或键盘聚焦显示「有新版」，可访问名称包括版本号。两者均保持至少 44 × 44 px 命中区和可见键盘焦点。更新入口独立于登录状态；
- “有新版”直接打开紧凑的产品信息弹窗，不打开账号菜单或自动下载。关闭后焦点返回原更新按钮；该按钮已经消失时回到账户与应用入口。关于的版本区域呈现未检查、检查中、最新、发现新版、缺本平台包、检查失败及下载交接状态，提供检查/重试、可用时的下载动作，以及始终可见的官网下载。查看产品信息本身不触发网络检查；Bridge 不可用时保留静态信息并禁用无法执行的动作，不能虚构最新状态；
- 下载按钮绑定显示的版本，只在用户点击后请求预检与系统浏览器交接。检查与命令在途防重复提交；交接成功只写“已交给浏览器，请在浏览器中查看下载”，保留角落提醒，不展示虚假的下载进度或完成。失效链接明确提示“下载链接暂不可用，请前往官网下载”，临时失败、缺包与版本漂移使用对应可操作原因；官网仅由用户点击打开。检查失败允许显示上次确认版本并标明本次未刷新，不报最新；
- 可应用内安装时，主按钮依次为「下载并安装」与「重启以更新」，不再显示浏览器下载；下载中、已就绪和正在重启各用一句状态说明，就绪说明写明重启会中断正在运行的任务。下载或校验失败、无法保存和无法启动安装程序各有可操作的错误文字，官网下载始终可见；
- 更新状态由 Host 发布，局部 command busy/error 只属于发起操作的设置分区或弹窗及当前 connection generation；关闭、卸载或连接变化后的迟到回执不得恢复旧反馈。检查/下载结果在发起操作的位置呈现，普通后台失败不抢焦点；状态使用可访问的 live region，错误有可读文字。窄窗操作行可换行，沿用既有深浅主题与 Foundation 组件。领域与下载失败语义以[Product 架构](product-architecture.md#28-版本提醒与下载交接)为准；
- 菜单与触发器的无障碍名称必须表达“账户与应用”；
- 账号菜单中的退出登录使用退出图标和与其他菜单项一致的中性颜色，不在尚未执行的导航层提前使用危险色；点击后在当前界面上直接打开危险操作确认框，不先导航到设置，最终确认按钮才使用危险样式。确认按钮只写“退出登录”；确认文案与账号设置的退出确认相同：“退出后，重新登录前不能使用 Metask 模型。自定义模型、本地任务和历史记录、工作区文件都会保留。”，不使用范围不明的“清除设备信息”。Account logout 不等待 Product execution replacement 或 Schedule scrub；后续 Product cleanup 失败由 Execution/Schedule recovery surface 表达，不能补写 Account error。账号设置可以保留同一 Host 命令的独立退出入口，但不是账号菜单退出的必经路径；
- 账号菜单只负责身份和导航；Metask API/model目录与用户管理的服务都进入 Models设置，不成为 Account字段；
- 未登录时保留本地 Task 历史，并把左栏账号入口切换成登录动作。

## 6. Task 生命周期

> Capability：**混合**。四轴 Run/Task 状态、单 Task 单 in-flight Run 与只读跨重启产品历史属于当前合同；Agent Session/Conversation continuation 和显式 rebind 属于目标能力。

### 6.1 核心规则

- 每个 Task 同时最多一个 active operation；当前 operation 可以是 Run、manual compact 或 Conversation restore，三者不能并发；
- 每个 Task 创建时建立 execution binding epoch，并持有 owned ExecutionConfig。下一轮模型意图与实际 binding、历史 Run 分别呈现；保存意图和同连接 setModel 不推进 epoch。默认配置变化不改写既有 Task，也不禁用其模型选择；实际连接重绑定遵守 Task 执行事务和 epoch 合同；
- 多个 Task 可以后台运行，超过 Host executor 能力时明确排队；
- 切换 Task 不停止执行；
- `Stop task` 只停止当前执行，不删除历史、输入或已有文件；
- 一次执行完成后 Task 回到空闲，可以继续补充要求；
- `Failed` 表示得到明确失败结果；
- `Interrupted` 表示 Host/Core 生命周期被破坏，结果可能不完整；
- 中断后不得自动重放可能有副作用的工具。

### 6.2 状态模型

不得把 Task 生命周期、当前 Run 阶段和最近一次 Run 结果压成一个 enum。Host projection 提供 Task 状态和逐 Run terminal 历史，Renderer 从最后一个 terminal Run 派生最近结果与展示标签，不接收或维护 Task 级结果副本。

| 状态轴               | 值                                                                                            | 含义                                         |
| -------------------- | --------------------------------------------------------------------------------------------- | -------------------------------------------- |
| Task lifecycle       | `open / closing`                                                                              | 当前 attachment 是否正在收口                 |
| Archived             | `false / true`                                                                                | Task 是否参与日常列表                        |
| Deletion status      | `idle / deleting / failed`                                                                    | 删除用例的等待、进行中与显式重试事实         |
| Active operation     | `none / run / compact / restore`                                                              | 当前占用唯一 Session operation 槽的操作种类  |
| Active Run phase     | `none / queued / running / waiting_user / stopping`                                           | `run` operation 的调度、工作或等待状态       |
| Active compact phase | `none / queued / compacting / stopping`                                                       | `compact` operation 的调度、工作或取消状态   |
| Last Run outcome     | `none / completed / stopped / cancelled / failed / interrupted / dependency_contract_failure` | 最近一次 terminal Run 的结果，不关闭 Task    |
| View sync            | `ready / syncing / failed`                                                                    | 当前连接已确认、最近一次合格读取成功且无故障 |

`draft` 是未创建真实Task的Renderer临时页面，不进入Host生命周期；持有Automatic或Manual Workspace intent与runtime-only完整模型选择。没有草稿选择时显示Host起始偏好，发送始终提交非空明确目标及对应来源/目录generation，不使用全局默认执行配置。

正常通知滞后不构成 View sync 故障：一次合格快照被当前连接消费后，后续仍有更新需求不撤销 readiness；命令的最终接纳仍由 Host 校验。显式恢复在顶栏既有状态入口轻量显示“正在恢复同步”，普通读取失败自动升级一次重建时不闪中间故障；最终失败在同一入口提供“重试同步”和可折叠技术详情，不在对话正文叠加故障卡或重复横幅。恢复动作可直接使用键盘，窄窗保持可访问名称与安全换行；已收到内容和本地草稿保留。启动时尚无可信视图仍使用根连接失败页面。

Execution binding availability 是下一次 admission 的独立前置事实，不得塞入上述四个状态轴或改写最近一次 Run 结果。Host projection 只发布 `available / rebind_required / unavailable` 及脱敏原因；Renderer 不根据当前默认模型自行判断能否继续。

### 6.3 展示标签与优先级

| 条件                                         | English UI           | 中文 UI    | 主要动作                       |
| -------------------------------------------- | -------------------- | ---------- | ------------------------------ |
| draft page                                   | New task             | 新建任务   | 输入并发送                     |
| view sync = failed                           | Sync failed          | 同步失败   | 重试同步，禁用依赖 Host 的操作 |
| waiting_user + permission review = reviewing | Automatic review     | 自动评审中 | 可直接批准、拒绝或停止         |
| waiting_user + no active permission review   | Needs your attention | 需要你处理 | 回答、批准、拒绝或停止         |
| run phase = stopping                         | Stopping             | 正在停止   | 等待真实结果                   |
| run phase = running                          | Working              | 正在工作   | 草拟、发送文本插话或停止       |
| run phase = queued                           | Queued               | 排队中     | 草拟或停止                     |
| no active Run + outcome = completed          | Completed            | 已完成     | 继续输入、打开结果             |
| no active Run + outcome = cancelled          | Stopped              | 已停止     | 继续输入或重试                 |
| no active Run + outcome = failed             | Failed               | 失败       | 修复问题、重试或继续           |
| no active Run + outcome = interrupted        | Interrupted          | 意外中断   | 查看说明并明确继续             |

表格按优先级匹配。`Completed` 等 terminal 标签只描述最近一次执行；归档状态由独立标记表达，不得覆盖需要处理或正在停止的运行状态。

连接失败必须按可恢复边界呈现：只有 bootstrap `connect` 明确返回 Renderer Bridge identity 或 revision 不匹配时，才显示“组件不匹配”并要求关闭后重建或安装；snapshot、revision notification 或 Host signal 的 malformed/unknown payload 仍然 fail closed、禁止 mutation，但显示对应的视图读取失败、技术来源和显式重新连接入口，不能伪装成已经证实的组件版本问题。

启动时收到的数据格式不符合预期，主提示使用“无法加载 MetaWork”等用户能够理解的描述。原因说明只陈述已观察到的数据异常；对象路径和有界字段差异收入可折叠技术详情，不在主提示罗列内部字段，也不推断版本错配。该文案不改变既有拒绝与显式恢复边界。

没有 active Run 且 execution binding 为 `rebind_required` 或 `unavailable` 时，左栏仍保留最近一次 Run 的 outcome；Composer 区域另外显示 `需要确认执行配置` 或 `当前无法继续`。不得用 binding 问题把历史结果改标成 Failed，也不得继续显示可发送输入造成错误暗示。

项目和最近任务行消费 Host 派生的导航信号。失败与中断分别使用准确的可访问名称。Run 停止或取消的原因留在该轮，历史 Compact 失败在所属操作位置查阅。完成未读和归档沿用各自的标记规则。

### 6.4 跨重启 Conversation 恢复与 execution rebind

> Capability：**已接通**。Product 可以从最新 finalized checkpoint 恢复原 Conversation attachment；这覆盖正常 Application 重启和执行进程丢失后的下一条消息，不代表 in-flight Run 或 suspend/resume 已可恢复。显式模型意图与执行 rebind 遵守 [Product 合同](product-architecture.md#22-workspace-与-task-admission)。

当前恢复规则：

1. Host 从 有界的产品历史存储 恢复 Workspace/Task、消息、Run/tool/UI 决策、compact 历史、无 secret execution binding 与 checkpoint record；不得把当前默认配置静默写入历史 Task；
2. 没有 live owner 的 non-terminal Run 或 compact 显示为 `Interrupted`，不显示 Running/Stopping，不自动重放输入、工具或 permission；
3. 点击左栏 Task 始终只是导航。满足资格的 detached Task 使用普通 Composer，不显示恢复卡片、恢复按钮、专用 placeholder 或其他 capability continuity 提示；用户发送第一条新消息时，Renderer 才在同一次发送意图内提交现有 restore，并等待 Host snapshot 确认 attachment 后继续提交该条 Run；选择、reload 或 timeout 不会自动触发 restore；
4. restore 只表现为该次普通发送的 preparing/busy 状态，期间禁用发送、compact 和重复提交，不显示 `Restoring conversation / 正在恢复对话`。左栏只更新该 Task 的运行状态图标与排序位置，不能创建恢复分组、伪造 Agent Run 或 Stop 按钮；
5. restore 失败时保留可阅读历史、用户草稿与稳定原因，并显示准确、可执行的失败说明；Host 仍发布 `continuationRecoveryAvailable = true` 时，下一次普通发送重试同一前置流程，不建立专用 `Try again / 重试` 按钮。timeout 只触发 canonical snapshot resync，绝不重放 restore 或 Run；
6. 成功后 Host 原子发布 attachment 与 `continuationAvailable = true`，Renderer 只在这一状态确认后提交一次 Run。`continuationAvailable`、`continuationUnavailableReason` 和 `continuationRecoveryAvailable` 是同一 continuation 模型；不得建立第二个 `recovery.state` 或由 Renderer 猜测资格；
7. checkpoint、Task/Workspace/Execution identity、Agent Runtime 或 checkpoint store 任一恢复事实不满足时显示对应 unavailable 说明，不开放该历史 Conversation 的恢复发送。Workspace 是否因导航语义 `visible=false`、Skill catalog 是否 ready、MCP selection 是否可重建、Permission 是否仍有效、projection capacity 以及 Task persistence health 都不是 Product Task 的全局运行资格；这些可选能力缺失时 Host 可以发布成功但 degraded 的 attachment，普通 Text 立即可用，相关能力按各自现有显式流程恢复。Task store read/corrupt/write/outcome-unknown health 由 Host 发布，Renderer 只提示，不自行清空、修复、迁移或阻塞 mutation；
8. `closed` 不是 Task 产品状态。非归档 Task 只要 Host gate 允许，就应恢复 attachment 并继续；归档只控制日常列表可见性，删除才永久移除记录。

恢复的 checkpoint、Task/binding、目标配置与提交 authority 以 [Product 恢复合同](product-architecture.md#4-产品历史持久化与恢复)为唯一真源。Task 必须具有明确模型意图；无 intent 时先由用户选模。冷恢复与显式 rebind 安装前重新校验当前来源与 Workspace authority，保留历史 Run 的实际模型、protocol 与 generation；失败保留意图、草稿和历史，不回退到起始偏好。

## 7. 中间区域：Task 内容

> Capability：**混合**。用户输入、Agent 可见输出、permission、typed activity、Tool 摘要与 Run 状态属于当前产品路径；可信文件交付记录与 File Changes 只按各自 typed 合同呈现；其他 typed Delivery 与 Plan 仍是未来 capability，不得从 Agent 文本或普通 Tool 记录推断。

中间区域使用同一套 MetaWork AI UI 基础语义：`Conversation` 组织阅读面，`Message` 表达用户与 Assistant 发言，`Activity` 表达当前过程与必要终止状态，`Intervention` 表达真正需要用户介入的决定，`Composer` 控制下一步输入，`Markdown` 与 `CodeBlock` 呈现回复内容。它们是 Renderer 视觉语法，不把 Bridge 或 AgentCore 对象直接变成组件。当前不存在第二套 Task 专用消息、状态、请求或输入表面，也不以 Tool、Reasoning、Question 或 Approval Card 建立平行组件分类。

### 7.1 内容模型

Task 按稳定 Run 顺序显示对话。每轮从用户输入开始，运行中依发生顺序呈现说明、活动、插话、审批和生成媒体。final 或 partial 是本轮正文。完成后的过程与成果遵守 [Agent 对话渲染机制](#72-agent-对话渲染机制)。

### 7.2 Agent 对话渲染机制

Agent 对话不是 CoreEvent 列表、Tool timeline 或逐 chunk DOM append。它是 Product Task 已经定性的 Run projection，由 Bridge 按当前 Task 和历史范围交付后，再派生为稳定的 Run exchange。运输、版本、范围与安全失效只由 [Renderer Bridge 合同](renderer-bridge-contract.md#2-productdelivery-与-snapshot-transport)定义；Renderer 不根据范围读取进度推断执行进度。唯一 owner 链为：

```text
AgentCore typed CoreEvent
  → Product Task：output / activity / tools / terminal facts
  → Renderer Bridge revision 1：范围内的 canonical Run projection
  → deriveRunPresentation(run)：纯 presentation derivation
  → TaskContent：稳定 Run exchange 槽位
  → RunProcess：active status 与可展开的 current/historical technical evidence
```

各层职责不可互换：

- Product Task 独占 output-segment 定性、commentary 边界、provisional rollback、Current activity、Tool lifecycle、terminal outcome/cause 和 credential-safe projection；
- Bridge 运输完整 typed facts，不运输 raw event identity、未获准展示的内容或组件状态；
- `deriveRunPresentation()` 只派生 active、response/process visibility、Host-order Tool 列表、唯一 running Tool presentation 和 terminal notice 条件，不保存或推进产品状态；
- Task 呈现派生统一负责加载范围内的消息关联、去重、图片定位及 Run 槽位顺序；`TaskContent` 消费派生结果并协调阅读、焦点及 disclosure。输出 part 使用稳定 ordinal，用户消息与可信生成图片使用 Host 展示锚点；不把 Snapshot revision 当消息、不从文本或 Tool 内容推断新事实；
- Renderer 本地只拥有 Task+Run disclosure、逐 Tool disclosure、每 Task 阅读位置和 following-latest 等可丢弃 UI 状态；reload 后它们可以重置，不能写回 Product history。

每个 Run exchange 使用以下条件槽位，而不是为每类事件创建节点：

| 槽位              | 出现条件                                                                  | 更新方式                                                                                       |
| ----------------- | ------------------------------------------------------------------------- | ---------------------------------------------------------------------------------------------- |
| User instruction  | Run 存在                                                                  | 历史稳定；正文下方始终有复制动作，可用时带弱化提交时间                                         |
| Assistant output  | 至少一个非空 commentary、provisional、final/partial 或必要 redaction note | 按插话锚点分为连续阅读块；closed part 稳定，尾部原位增长、定性或回滚                           |
| Process surface   | Host 投影的工具组                                                         | 运行中与说明穿插显示组摘要并可点开明细，终态只保留摘要、失败原因和文件审查入口                 |
| Intervention      | 当前 Run 存在 pending UI                                                  | 只显示唯一可操作控件，不伪装成 Assistant 文本                                                  |
| Terminal notice   | partial、非 completed outcome 或完成但无 response                         | 与 partial 合并为唯一准确提示，不重复成功结果                                                  |
| Response metadata | Run 已 terminal 且存在非空 final/partial response                         | 位于所属回复块末尾，有生成图片或视频时排在最后一个预览下方；复制动作、完成时间和本轮模型同一行 |

运行中，本轮顶部显示来自 Host 样本的计时。主阅读流按 Host 顺序穿插显示 `commentary`、已到达的 `provisional` 与工具组。每组用一行摘要表示，例如「已读取 3 个文件 · 已运行 2 条命令」；含失败、未完成或运行中调用的组显示调用数及对应数量。用户点开组后按页读取组内全部调用，正在执行的调用以动作和对象呈现，例如「正在运行 npm test」；明细随过程版本限频刷新。未点开的组只在需要直接显示失败原因或文件审查入口时读取明细。流底部始终用一行显示当前动作：有活动工具时显示其动作和对象，并行跨组时采用最后一个活动组的工具；没有活动工具时显示 Host 阶段，`thinking` 只显示「正在思考」。只有 `writing_response` 时不显示该行，流式正文本身就是进度。说明与当前动作行互不替代。需要人工决定、停止或恢复连接的状态独立呈现。思考块的正文和耗时不进入阅读流或展开明细，仅有思考块的过程段不占位。

连续工具调用按 [Renderer Bridge 的过程分组边界](renderer-bridge-contract.md#run-输出活动与记录)呈现。审批流程中，只有需要用户操作的审批卡和用户拒绝后的影响提示隔开工具组。

终态辅助内容整体位于本轮最后一个 Assistant 内容条目之后、尾部用户消息之前；没有 Assistant 内容时位于根指令之后、尾部消息之前。Assistant 内容包含文字与可信生成图片、视频。插话继续作为独立的用户消息显示，尾部插话位于本轮结果之后。结束提示表达所属 Run 的结果。

用户消息与生成媒体的发生顺序以 Host 的 Task 范围 `presentationOrder` 为准，使用各自 `afterOutputCount` 确定 canonical 输出槽位之间的边界。按此顺序对槽位锚点取前缀最大值，再限制到当前槽位数。空槽位和脱敏占位先参与定位，再过滤不可见正文。运行中，生成媒体按阅读流出现。同一段 Assistant 回复先显示文字，再按接纳顺序显示图片和视频。完成后，本轮的生成媒体按既有顺序集中展示在最终回复之后。图片和视频沿用稳定的预览 identity。

本地点击发送即保存会话内临时 Run、输出槽位、已观察展示序号 frontier 与点击顺序，进入状态及审批之前的阅读流；Host 到达后以同一 operation identity 接管并使用权威位置。没有新事实时确认不换槽。接收 receipt 只结束发送不确定状态，只有带安全正文和锚点的可见 canonical 记录接管后才释放唯一展示项；范围不足通过有界读取补齐，不自动重发。发送回执丢失后，必须按 operation identity 继续向 Host 提问，并消费两个方向的回答：已接收进入既有接管路径；在回执丢失之后产生的回答仍未接收时，该条收敛为未执行终态，保留原文与再次发送入口，不再主张发送仍在进行，并按既有终态规则交还本地提交额度。不确定不得由本地推断收敛：Task 看起来空闲、本轮已终止或回答暂时读取失败时保持原状态，等待 Host 的回答。New Task 与已有 Task 共用提交消息展示组件，提交事务和草稿仍归 App。

隐藏输入前必须确认当前加载范围有实际展示位置。根输入的锚点 Run 不在范围内时显示该 Run 已有根输入；接续原始消息可见时逐条展示并省略重复根输入，来源未加载时展示目标已有输入，不重建未知消息。补载后重新关联、去重。阅读恢复优先使用消息、输出 part 或图片的稳定 identity 与视口偏移，条目失效时选择最近存活条目，再使用 Run 位置；图片运行态与终态保持同一父级与 key，安全失效仍撤销资源和迟到结果。

[拒绝导致的操作跳过提示](#101-permission-request)按请求发生时的输出锚点和活动顺序定位。旧记录缺失输出锚点时，使用后续最近工具或思考组的输出槽位；无后续组时放在最后一段说明之后。完成后，正文前发生的拒绝提示和本轮已采纳的用户插话仍在主阅读流，按其发生顺序显示在「已完成」折叠上方。本轮没有采纳的消息（排队等待、转入新的 Run 或留待显式重发）开启下一段交流，显示在本轮回答与成果之后、锚定在回答之后的消息之前；用户消息之间的先后顺序始终不变，所以只移动最后一条已采纳消息之后的那些。

完成后，结果之前的 Agent 说明与工具调用按发生顺序收进同一个「已完成」折叠，入口位于结果上方。`writing_response` 不区分中间说明和最终回复，所以开始输出正文时不收起，只在本轮正常完成后收起。标题旁只显示可用的整轮用时。仅有说明且没有任何结果或工具调用时，说明直接可见。折叠标题使用 400 常规字重，上方仅用留白分隔。用户在运行中展开过工具组、异常详情或文件更改时默认展开。展开后，成功的例行工具组只显示摘要，失败原因和已验证的文件审查入口随组呈现。正文之后发生的工具组保留在结果之后。停止、中断或失败时保留阅读流及相关工具摘要，失败原因和未完成调用可直接查看。存在非空 final/partial response 时，回复元信息跟随正文及所属成果。复制图标在左，Product 提供完成时间时在其右侧显示弱化的本地相对时间。

#### Output projection 与可见迁移

`commentary`、`provisional` 和 `final/partial` 共用正文的字号和行高。在主阅读流中使用正文色，完成后位于过程折叠内的 `commentary` 展开时使用次级文字色。

Renderer 每次只读取当前完整 `RunOutput`，不在本地累积 text chunk：

| Host output 状态                                    | Renderer 行为                                                  |
| --------------------------------------------------- | -------------------------------------------------------------- |
| open/continued 或段外过程内容有安全 committed bytes | 作为 commentary 后的惰性交互 Markdown provisional 原位显示     |
| segment 关闭为 commentary                           | 同一尾部 part 原位定性为稳定 commentary                        |
| segment 关闭为 final/partial                        | 同一尾部 part 原位定性为 final/partial response                |
| segment 关闭为 discarded                            | provisional 从下一 Snapshot 消失，不保留撤回占位               |
| closed commentary 已持久化                          | terminal、reload 后仍按原 group 顺序恢复                       |
| response 已定性但 terminal 尚未发布                 | response 可以显示，同时 active process surface 保持 finalizing |
| formal terminal 已发布                              | activity 必须为 null；未决 provisional 必须为空                |

段外过程内容从首个 chunk 起占用既有输出序号并呈现安全 provisional；提交 commentary 后沿用同一位置，追加输入锚点不得跳到它前面。terminal 时未完成续写的 closed continued 作为 partial 回复显示；段外过程内容单独提交 commentary，不并入最终回答。

Renderer 从 `Run identity + output ordinal` 纯派生每个 part 的 identity；provisional 定性只改变 disposition，不改变所属 Assistant 阅读块、React key 或 part DOM 根。只有 discarded、空内容或整个 Run 卸载才移除对应节点。credential 清理可能使某个 commentary item 为空，但 Renderer 不合并相邻 item，也不改变后续边界。

provisional 与 closed output 复用同一个安全 GFM 渲染根并始终跳过 raw HTML；代码块、列表、引用和表格可随已到达字节渐进形成，未闭合 Markdown 按当前完整前缀做 best-effort 解析，不引入修复器、第二套 parser、逐字动画或分类时交叉淡入。provisional 必须是惰性交互态：链接与文件引用只显示文字，图片只显示 alt text，代码与整段均无复制动作，也不新增正文 live region；唯一 canonical Activity 负责状态播报。final/partial 或 commentary 定性后才开放其对应链接、结构化文件引用和 terminal-only copy policy。

数学公式渲染挂在同一个 GFM 渲染根上，作为 remark/rehype 插件，不新增 renderer 或并行 AST。CommonMark 没有数学，所以这里必须明确方言：采用 GitHub 的 `$$…$$` 块级分隔符（含写在同一行的形式）与 ` ```math ` 围栏，不是“标准 Markdown 数学”——没有那个标准。两种块级写法解析后按同一个公式节点处理，共用同一条流式守卫、同一条回退路径和同一条复制路径，不各自走一套规则。单 `$` 行内公式**保持关闭**：模型与文档里货币比行内公式常见得多，开启后 `价格从 $5 涨到 $10` 会被解析成公式并吞掉两个金额，那是比公式不渲染更坏的回归。Pandoc / Jupyter 的 `\(…\)`、`\[…\]` 方言不支持，代码块与行内代码里的 `$` 一律不解析。

公式只排版为 MathML 并交给 WebView 布局：产品不随应用提供数学字体或数学样式表，渲染结果不含内联 `style`（间距与定界由 MathML 属性承载），也不因此放宽 CSP。自成一行的公式按 display 呈现并在超出栏宽时在自身盒内横向滚动，正文中的公式保持 inline。未闭合的公式按已到达的源码原样显示，等闭合分隔符到达后才成为公式，不引入修复器或第二套 parser。闭合判据从开头那个分隔符读出：`$$` 写法按美元符数量判定，围栏写法按围栏标记判定且闭合行的标记数不得少于开头那一行，与 micromark 判定块结束用的是同一条规则。未闭合的 `$$` 写法显示为正文文本，未闭合的围栏保持代码块形态——围栏天然跨行，这样既不丢作者写的换行，也与同一文档里其他未闭合围栏的流式表现一致。

该渲染根由 Assistant 回复、Skill 说明（SKILL.md 可以来自归档或用户自有文件）和工作区文件预览（用户仓库里的 `.md`）共用，三类来源都是不可信输入：`\href`、`\url`、`\includegraphics` 一类命令不展开，宏展开次数设有上限以阻断自递归 `\def` 造成的拒绝服务，未知命令、无法解析与超出上限的公式都可见地退回带分隔符的源码，不渲染为空白。这条回退统一输出 `$$…$$`，围栏写法也归一到这一形式：渲染失败发生在排版这一层，作者用的是哪种块级写法在那里已经不可辨，归一成一种拼写比按写法分支更可靠。富文本复制输出 `$$…$$` 源码而不是 MathML，围栏写法同样归一到这一形式，两种写法复制出的字节相同：富文本要经另一个 Markdown 读取器粘回去，`$$…$$` 段落能读回公式，而围栏只能裹在代码块里过去，代码块里每个字符都是字面的、它携带的围栏标记也是，于是粘回去永远不再是公式。

只有非空且仍在增长的 provisional 可以通过 React 调度让旧前缀短暂保留以避免高频 parse 阻塞；分类、discard、Task 切换和 terminal projection 必须立即使用最新 canonical 内容，不能显示 deferred stale text。已闭合 part 在正文与可用引用 alias 集不变时不得因 activity、Tool、elapsed 或无关 Snapshot revision 重新解析；alias 集晚到或失效时必须重新解析并更新可点击状态。第一阶段不维护增量 Markdown AST 或并行兼容 renderer；真实 WebView 的 256 KiB 混合 GFM 验收不通过时，应单独建立增量 parser 评估任务，而不是在运行时静默回退。

#### Activity 与 Tool presentation

非 terminal Run 必须有唯一 canonical activity；terminal Run 必须没有 activity。Host 的状态依据、优先级和退出条件由 [AgentCore 集成契约](agentcore-integration.md#current-activity-的依据与优先级)定义。Renderer 不复制状态机，只把 Host activity 本地化并做有界呈现：activity 缺失时只能使用同 phase 的防御性通用标签。`waiting_model` 显示“正在处理”，`thinking` 显示“正在思考”，`writing_response` 不显示当前动作行，`finalizing` 显示“正在收尾”。阶段标签仅表示最近已知活动。缺少可呈现的活动工具时使用 `executing_tools.inFlight`，已知正数时显示“正在处理 N 项工具调用”，为 null 时显示“正在处理工具调用”；数量为 1 且只有一条一致的 running 记录时保留“正在检查工作区”“正在更新内容”“正在运行操作”等已知单工具类别，未知名称或记录未到齐则显示数量。数量表示开放调用尝试，不表示实际并发运行。不从 Tool 列表重建数量，也不按 Tool identifier、参数、结果或历史记录推断主状态或 Agent 当前意图。重试显示“正在重试模型请求”，不将缺少原因的 notice 扩写为连接问题。

Tool start/progress/result 按 Host 顺序更新对应组内的同一条调用记录。运行中可展开组查看明细，终态按本节的完成、停止和失败规则保留展开入口。Tool record 的 running 状态显示“处理中”，表示调用尚未收口，不承诺实际已执行。每条 Tool 主记录固定为单行：左侧依次显示名称及至多一项 Host 安全摘要，右侧固定显示状态、Host elapsed 与可用的 disclosure 箭头；摘要依次取 Bash description、有限 progress 摘录或结构化 fileRefs 的 `displayPath`，空间不足时单行省略，不把不同来源拆成多行。fileRefs 在这里仅作为只读文件名摘要，不提供图标、按钮或预览交互；存在可呈现的 input/progress/result、Bash 字段、截断或脱敏说明时，用户点击对应 Tool 后在该行下方独立展开详情，多个 Tool disclosure 可以同时打开。没有详情正文或说明的 Tool 行保持只读摘要，不提供空 disclosure。

#### Snapshot revision、阅读位置与稀疏输出

ProductDelivery 可以合并短窗口 revision；Renderer 原子接纳当前页面所需的范围和版本，未变化的产品块保持引用与阅读位置。commentary block 稳定追加、provisional 原位变化、activity 原位替换、Tool 行按 Host order 更新，不能把 revision 数、事件次数或历史加载页数显示成进度。用户正在 following latest 时才自动滚动；用户上滚后任何流式更新或历史补载都不得抢回位置，只显示 `Jump to latest`。Task 切换和安全失效清除不再有效的候选，迟到结果不得恢复旧正文。

历史阅读不提供独立的“加载更多”按钮或常驻占位。用户向上浏览进入顶部附近时按页补载；已到顶部或当前内容不足一屏时，继续向上滚轮、触控板或键盘翻阅仍可请求更早内容，内嵌代码和工具区域优先消费自己的滚动。沿用同一分页与阅读锚点恢复，补载不得跳到最新或把用户移到新页开头。仅正在读取且已同步时，在已加载内容顶部留白内居中显示 16px 中性圆环加载图标，不显示可见状态文字，保留本地化读屏状态；图标随内容滚动，不覆盖可见正文或占用正文布局，减少动效时停止旋转。失败沿用既有同步恢复反馈，新的向上浏览动作可再次触发读取，不以计时器循环重试。初次打开、Task 切换、布局变化和恢复滚动位置不主动发起补载；请求等待响应、未同步或没有更早历史时不重复请求。

Provider 没有提交新文字时，既有说明和正文保持原样。工具组和阶段行随 Host 投影更新，界面不从工具结果编写说明或用动画模拟进度。

#### 本轮耗时

本轮顶部显示 Host 采样的“本轮已用时”，包含排队、等待批准和重试；仅表示经过时间，不表示进展或健康。Renderer 从该 Run 投影的本地接收时刻低频外推，切换 Task 不重新起算，reload 后使用新 Host 样本；terminal 后停止外推。Host 最终 `elapsedMs` 非空时，在已完成折叠行或异常终态标题中显示最终耗时，耗时不可得时不占位，不为耗时单独保留 surface。计时必须位于状态读屏 live region 之外，不触发逐秒播报、自动滚动或逐秒 Snapshot；计时变化不能用来生成叙事、推进状态或判断超时。排队与启动使用不同文案。

### 7.3 用户指令

- 用户指令使用靠右、随内容收缩的浅中性灰区块，复用 `panel-2` 语义表面适配深浅主题，不使用紫色底色、可见边框或阴影；圆角 18px，内边距上下 12px、左右 16px，正文沿用现有字体，使用 15px、400 字重与 1.6 行高。最大宽度为正文的 78% 且不超过 660px，在窄窗口下放宽到 88%；长文本保留原始换行并允许长单词及路径断行。不使用聊天尾巴、头像，也不重复显示“你”等归属标签；
- 首条指令建立 Task 目标，后续指令作为明确的补充或重试节点；普通界面不显示 Run ID；
- 附件以文件/目录 chip 展示名称、数量和大小，使用中性细边框、`panel` 表面与 muted 类型标记，不使用紫色竖线或品牌色装饰；长名称视觉省略但保留完整文本；
- 用户消息与回复共用统一的“消息信息栏”，由整栏拥有显隐、间距、对齐与换行：用户消息按时间、复制、可用的编辑操作排列并靠右，回复按复制、时间、实际模型排列。信息栏距所属正文 4px，最小高度与图标按钮点击区均为 32px；时间与模型使用 12px、1.4 行高及 muted 语义色，不叠加降低文字对比度的透明度，长模型名允许换行，操作图标始终与第一行元信息对齐。最新一条始终可见，历史条目仅在对应消息正文或信息栏 hover 或 focus-within 时整体显示，不因同一 Run 内其他消息或整个 Run 被悬停而显示；复制进行中及成功/失败反馈期间保留整栏，coarse pointer 设备始终显示。隐藏时保留布局占位；时间、模型与操作不各自维护显隐状态，信息栏元信息不进入正文复制。等待、取消和失败等消息状态在信息栏之外独立表达。
- 指令有可复制文字时，信息栏显示纯图标“复制输入”。普通文本保持 Host 投影原文，Skill 输入复制为 `/调用名 参数…`。多模态输入只复制已投影正文，有所选 Skill 时复制为 `/调用名 正文`，正文为空时只复制 `/调用名`。复制时省略附件显示名，不读取附件内容、内部 locator 或本地路径，也不从 DOM 提取文字。没有可复制文字时，信息栏隐藏复制按钮，仍显示已有的提交时间。
- Product 提供 Run 提交时间时，在复制图标左侧使用 12px muted 本地化相对时间，一分钟内使用“刚刚”，完整本地日期时间由统一产品 tooltip 展示并作为 accessible name；时间同属消息信息栏，遵守整栏的显隐规则。时间缺失时不占位，禁止使用完成时间、Snapshot 接收时间、Run ID 或 `elapsedMs` 补造。相对文案与回复完成时间共用每分钟低频更新，不发布 Snapshot、不自动滚动、不改变历史；
- 可编辑的普通用户消息使用纯铅笔图标，tooltip 与可访问名称为“编辑”。复制和编辑的点击区相邻，时间与这组按钮之间留 4px。点击或键盘激活后，在原消息位置打开与气泡同侧对齐的紧凑编辑框，复用 Composer 的表面、边框和焦点样式。打开时聚焦输入框，光标置于原文末尾。输入随正文自动增高，达到 Composer 的高度上限后内部滚动。“取消”和黑底白字的“发送”在框内右下角，回退说明在框下随宽度换行。用户明确发送后才从该消息重跑，遵守 [Task 编辑规则](requirements.md#53-task)。

- Conversation 保存为已保存会话的 Task，会话中没有对应 Run 的消息以「会话记录段」显示在它们在对话中的位置：一段排在其后那个 Run 的用户指令之前（无论阅读计划把该指令放在哪个 Run exchange 里），延伸到会话末尾的一段排在最后一个 Run 之后；Task 还没有 Run 时，整个会话就是这一段。段首一行 muted micro 说明「来自已保存的会话：导入的历史，或在 MetaCodes CLI 里的对话」并带 history 图标。段内用户消息复用用户指令气泡，助手文字复用回复的 Markdown 正文，二者都没有消息信息栏，不提供复制、编辑、重试、文件预览或审查入口。工具调用与工具结果各占一行 muted 活动行（「调用了 <工具名>」「工具结果」「工具结果（失败）」），有内容时是默认折叠的 disclosure，展开为有界等宽预览；图片只显示「图片」占位行。被 Host 截断的文字或消息在其后注明「内容过长，仅显示一部分。」。
- 会话记录段按页读取，先显示最新一页；更早的内容通过段首的「显示更早的消息」按钮逐页加载，加载时按钮显示读取中并禁用，不自动连续加载。首次读取完成前该段不占位；读取失败时在原位显示「这些消息没有加载出来。」与重试。延伸到会话末尾的一段在窗口重新获得焦点时重新读取。Task 没有任何 Run 且会话为空时，显示与普通空 Task 相同的空状态。

### 7.4 Agent 回复

- 不使用头像和大气泡，使用正文排版；
- 回复正文遵循本节的[回复正文排版](#回复正文排版)，保留可辨认的 Markdown 层级与强调；
- 支持 Markdown、表格、代码、引用和链接；
- commentary 作为 Assistant 过程叙事按 Host 提供的有序 group array 渲染为同一 Assistant message 内的独立 Markdown block；Renderer 不自行按换行切组，也不按 chunk 或 Tool 穿插伪造顺序。Host 发布新的 closed commentary group 后，主阅读流随 Snapshot revision 追加一个稳定 block；
- `commentary | provisional | final | partial` 共用安全 Markdown 排版；尚未收到 output-segment 定性的 provisional 不称为草稿，保持惰性交互并在 discard 后随下一 Snapshot 立即消失；流式生成不增加光标、骨架或第二个活动指示；
- 已闭合 commentary 与 final/partial 中的 `http`、`https`、`mailto` 链接保留链接色、下划线、键盘可达性和可复制 `href`，但点击必须同步阻止 WebView 默认导航并交给 Host；请求期间同一链接不重复提交，打开失败在原链接后以紧凑 danger 文案就地提示并允许再次点击，不使用与目标脱节的全局 Toast。非法协议、相对网页地址和 provisional 链接只显示文字；
- 已 terminal 且非空的 `final | partial` response 在所属 Assistant 回复的信息栏中提供纯图标“复制回复”，沿用[统一消息信息栏](#73-用户指令)的显隐与布局规则；active、commentary、provisional、Tool 与 terminal notice 不提供整条复制。点击后用同一份原始 Markdown 生成纯文本与安全语义 HTML；真实写入完成前不得显示成功，成功约 1.2 秒切换为勾选，失败约 1.5 秒切换为 warning，重复操作重置反馈周期，动态 accessible name、tooltip 和读屏状态分别使用“复制回复 / 已复制 / 复制失败”。代码块右上角提供独立的纯图标“复制代码”，只复制当前显示的代码正文；两类按钮都具备可见键盘焦点、明确 accessible name、tooltip 和至少 32px 点击区，不把语言名、围栏、行号或 UI 文案带入剪贴板；
- 回复末行在复制图标右侧显示 Product 提供的 Run 完成时间，使用 12px muted 文本和本地化相对表达，一分钟内使用“刚刚”，完整本地日期时间由统一产品 tooltip 展示并作为 accessible name，不使用浏览器原生 `title` 提示；时间与同条复制图标共用显隐条件，遵循用户指令时间的相同规则。Renderer 每分钟低频更新相对文案，不发布 Snapshot、不自动滚动、不改变历史；时间缺失或超出可信范围时整项隐藏，禁止使用 `Date.now()`、Snapshot 接收时间、Run ID 或 `elapsedMs` 补造；
- 回复完成时间后以同样的 12px muted 样式显示该 Run 的实际 `execution.model`，时间存在时用间隔点分隔；模型与时间和复制按钮同步显隐，长名称在窄窗口可换行。模型只读取该 Run 已保存的执行事实，不使用当前默认、Task 下一轮选择或当前目录名称补写历史，不在此展示 Provider、protocol 或 generation；时间缺失不隐藏已有模型事实，模型文字不属于回复正文或复制内容。
- 不展示原始 chain-of-thought，不从内容 delta 推断持续运行阶段；Current activity 的文案、工具调用数量和 retry detail 遵守 [Activity 与 Tool presentation](#activity-与-tool-presentation)，可见输出独立渐进呈现，不能把整个 active Run 的明确生命周期统一退化成一个不变的通用标签；
- output 只表示 Agent 可见输出，不标记为 Delivery、Output artifact 或最终成果；Host 登记的成果作为回复的一部分呈现在正文之后（见[回复里的文件](#123-回复里的文件)），不由正文推断；
- 不从回复文本解析活动、计划、文件变化或完成状态；不得为每条内容重复“Agent”标签或品牌头像。

正常回复不显示仅包含「报告问题」的三点菜单，也不为该入口保留空白；已有错误诊断与恢复操作沿用其真实可用条件。

任务信息弹层沿用轻量层级：标题13 px、500字重，字段标签12 px、400，字段值12.5 px、400；用途与范围说明11 px、1.5行高。字段按稳定两列排列、行距8 px，底部说明与字段左缘对齐，长值允许换行。

#### 回复正文排版

回复沿用[现有字体栈](#164-字体间距与形态)，不引入额外字体资源。以下为 Assistant 回复的阅读尺度，独立于界面控件的默认正文尺度；代码块和行内代码继续使用现有等宽排版，回复中的代码块使用中性浅底与正文色，复制操作使用次要文字色；表格保持紧凑字号。

| 内容                   | 字号                   | 字重          | 行高             |
| ---------------------- | ---------------------- | ------------- | ---------------- |
| 普通正文               | 14 px                  | 400 / regular | 1.7              |
| 一级标题 `h1`          | 18 px                  | 500 / medium  | 1.5              |
| 二级标题 `h2`          | 17 px                  | 500 / medium  | 1.5              |
| 三级标题 `h3`          | 15 px                  | 500 / medium  | 1.5              |
| 四至六级标题 `h4`–`h6` | 14 px                  | 500 / medium  | 1.5              |
| 正文加粗与表头         | 沿用所属正文或表格字号 | 500 / medium  | 沿用所属内容行高 |

- 标题上方留白 18 px，下方 8 px；每个 Markdown 输出块首元素取消顶部留白，末元素取消底部留白；
- 段落、列表、引用与表格下方留白 10 px，相邻列表项间距 4 px，父项到首个嵌套子项也使用 4 px，列表项内段落不叠加外部段落间距；相邻独立输出块间距 12 px；有序列表保留编号，无序列表保留圆点，任务清单沿用复选框语义；
- 标题内的加粗继承标题字重，避免重复强调；列表标记使用中性次要文字色，行内代码使用浅底色而不叠加描边。用户消息使用 14 px 常规字重、10 / 14 px 内边距与 14 px 圆角浅灰气泡，与回复的阅读尺度一致。
- 保留 Markdown 的真实标题级别、加粗、列表、引用、链接、代码与表格结构。普通开场句保持正文，不能因内容位于回复开头而自动提升为标题；
- 会话阅读面使用现有 `panel` 语义色，文字使用正文语义色。该排版只作用于 Assistant 回复正文，其他页面、文件预览、消息元信息、执行详情和输入区不继承这套局部尺度；
- Renderer 验证须覆盖中英文混排、长文、标题阶梯、嵌套列表、表格和代码；常规桌面及约 390 px 窄窗均须检查可读性与横向溢出，不能用 CSS 源码检查代替实际渲染检查。

回复底部先独立展示文件卡片，再隔8 px显示复制、时间与模型组成的低强调工具栏；本次改动与工具过程共用默认折叠的「已完成」入口，不单设「执行详情」，也不与成果文件并列常驻；展开后过程标题（如「已读取」）与「本次改动」统一使用13 px、400常规字重，文件数继承同字号；保留紧凑的改动入口，桌面最小行高32 px，触屏保留44 px命中区。过程记录遵循当前的时间线与折叠规则，活动过程、审批和错误反馈不受该收紧规则影响。

回复以正文为第一层、附件为第二层、结果入口和元信息为第三层。普通文件附件使用与回复内容等宽的紧凑浅底行，文件名14 px常规字重，与回复正文同级、说明11 px、图标20 px，不因文件名加粗或铺满整列抢占正文层级；长名称可换行，窄窗不超出阅读区。结果入口使用12 px常规字重的低强调文字按钮，保留键盘焦点与悬停反馈。回复中的可复制代码块使用13 px等宽文字、10 / 12 px内边距，复制按钮置于独立的右侧36 px操作列，代码滚动区与按钮互不遮挡，不在顶部预留整行空白。

### 7.5 当前状态、请求与结果

- 已确认未执行的消息在原条目显示 Host 的失败原因。有保留输入时在同一条目提供「重发原消息」与次要的「放弃重发」。重发进入正常阅读顺序并保留原失败条目。接收前拒绝可恢复原草稿及仍有效的附件；目标已有新内容时保留原提交的恢复入口。
- 已有 Task 的 Composer 按 Host 提供的原因显示 Metask 目录等待、目录加载失败或授权变化。目录失败时可从当前 Task 重试刷新；历史失败条目仍说明当时的结果。
- 当前 Task 的 Session 关闭失败且可重试时，在 Composer 附近提供「重试关闭会话」。关闭成功后按普通发送恢复会话，已失败的提交仍由用户显式重发。
- 运行中的当前动作行与 Agent 说明同时可见：有活动工具时呈现该工具，否则呈现 canonical activity；只有 `writing_response` 时不显示。
- 展开组时从组首活动序号按页读取到组末，工具与思考按顺序显示。详情以 Task、Run、安全代次和过程版本区分。收取失败提供原位重试，正文保持可读。
- pending UI 位于当前 Assistant 回复之后、Composer 之前，并提供唯一可操作控件；
- Host 明确标记记录不完整时，在所属 Run 的唯一终态 notice 中说明“部分过程或回复未完整保留”；即使真实结果为 completed 且有 final response 也须可见。与已有失败原因或 partial 提示合并，不改称执行失败，不推断缺失的是最终回复，也不据此自动重试。
- `completed` 且已有 final response 时不追加重复的完成条；空 final response、停止、失败、中断或 dependency failure 只显示准确状态、原因与真实可用的恢复动作；partial response 与 terminal outcome 必须合并为唯一 notice，同时表达“回复未完整生成”和真实终止原因，不能再追加第二条 partial 警告；
- terminal cause 使用最具体的稳定本地化文案：`provider_failure` 无结构化详情时显示“模型服务请求失败”，有合法详情时按 category 表达凭据拒绝、服务权限、支付状态、上下文/输出限制、限流、服务繁忙、超时或连接/流中断；Product feedback 带有第一方 `reason` 时，以该原因的 MetaWork 文案代替 category 句。Renderer 不能根据 code、message 或 HTTP status 推断业务状态。`tool_failure` 与 `image_input_unsupported` 保持各自原因和恢复建议，不展示 provider raw body；
- `provider_failure` 有结构化详情时，主区 notice 直接用一句话说明 Product 已知的原因；部分回复把未完成与原因合并表达，不追加重复标题或内容已保留说明。适用的处理建议在同一 notice 内简短呈现。凭据与付款问题分别说明；除 Product 已识别的 Metask 余额/额度不足外，不把付款分类解释成余额不足，也不解释成登录失效或充值后必然恢复，不承诺设置页提供不存在的支付状态查询。当前及历史 Run 的卡片只呈现原因句、适用的建议和一个动作。服务端原文、HTTP status、code、type 与 request ID 仅在运行诊断中呈现。不据 Tool 数量、完成状态或 `isError` 推断业务操作已经完成；工具证据保留自己的入口。只有 Product 给出 `account_settings` 或 `model_settings` 建议时才显示对应设置按钮，Renderer 不按 category 或来源自行补设置入口；Account/模型设置按钮只导航到当前产品入口，后续登录、充值或修改继续由对应 owner 校验，不直接触发。`recharge` 建议在当前 Account 为 authenticated 时提供与账户区相同的主动作“充值”及外链图标，发送同一空 payload typed command，失败沿用账户充值反馈；否则退回“打开账号设置”。是否提供充值只取当前 Account 状态，历史 Run 同样适用，断连或 Account 命令进行中时禁用。补充模型错误只放入运行诊断，不覆盖 pipeline、权限或 dependency failure 的主提示；
- 恢复动作的主次由 Product 的 `feedback` 决定，不推断当前问题是否已解决：设置或充值建议突出对应入口，填回输入框作为次要动作；准备再次发送建议可突出填回输入框，等待建议为主时，合格的填回入口仍为次要动作。调整指令时只承诺准备草稿。设置导航与充值入口可以保留在历史 Run，执行准备仍受当前 Task 资格约束，不机械共用最新 Run 限制；
- 失败 Run 的诊断经所属轮次的低频运行菜单进入，不在日常错误旁常驻“详情”按钮；仅用户打开时挂载正文，关闭后卸载。标题与关闭按钮同排，摘要沿用卡片的原因句，其下列出本轮模型和结束时间；有服务端请求 ID 时以可选中的等宽文本独占一行。“复制诊断信息”以逐行带标签的纯文本输出这些字段和全部技术细节，复制范围限于诊断。默认收起的可访问 disclosure 展开后依次呈现 Host 清洗后的服务端原文、简短错误类型、HTTP 状态码、服务端代码与类型、尝试次数、再次请求建议、执行协议、运行 ID 和错误标识。服务端原文以纯文本安全换行，保留上游截断、Host 清洗及截断说明，完全清除时使用隐私占位。独立诊断被隐去时在技术细节中说明，缺失时省略；补充模型错误说明也归入此处。没有结构化详情时不得猜测鉴权、限流或网络分类。设置入口在断连时禁用；只有当前轮且 Task 可继续时才提供既有准备重试或查看待保留草稿动作，文字明确只把指令填入 Composer；打开诊断本身不执行恢复动作。有模型错误时诊断末尾提供“上报此错误”；运行菜单对每个已结束的 Run 提供“报告问题”，两者打开同一反馈弹窗；
- Renderer reload、成功同步、Tool completion 与 Compact history 不生成主区记录；只有同步失败、当前 maintenance 或内容可能不完整时显示相应状态。同步失败或 Bridge 不可用时，保留已有内容，但 active Run 的唯一状态改为“状态尚未同步”、停止活动动效并暂停耗时外推；恢复后以新 Host Snapshot 为准，不因静默时长推断 Agent 卡死，也不自动终止或重跑。停止命令请求中及已受理、等待 Host 事实期间显示“正在请求停止”，同一目标不得重复请求；只有结果未知才显示停止结果尚未确认。应答不等于终态，正式 stopping/terminal 仍由 Host 确认，失败沿用当前 Task 的操作反馈。
- 停止反馈记录点击时的连接代次、Task 与可取得的目标 Run 身份。同一目标 Run 被可信状态确认为 `stopping` 或任一终态后解除结果待确认；只描述其真实结局，完成不能称为停止成功。其他轮次、当前轮次变更或普通同步成功不能代替确认，目标暂未加载不等于结束。没有 Run 或 Compact 时，记录当时的 restore 身份与 Host 中处于 waiting 的输入 identity；原 restore 结束且这些输入均有已取消、失败或中断的可信记录后结束等待，不要求创建 Run。若原输入明确进入 Run，则沿该 Run 的状态继续确认；缺少原输入记录或只有后续输入的结果均不能代替确认。记录反馈目标不改变 Task stop 命令的业务作用范围。首次提交尚未交付时按本地取消事实表达；取得 Task 后沿原提交会话衔接，只有明确的提交关联才能取得目标 Run，不把后来任意一轮认作旧操作的结果。停止前已有输入与停止后的新输入保持隔离；

- 编辑较早的消息并从它重跑：Task 空闲时，编辑入口在用户消息的信息栏内，只对产品记录了对话位置、位置在压缩边界之上、不带附件且不是 Skill 调用的自己的消息出现。Task 转为忙碌时隐藏编辑入口，已打开的编辑框保留内容、只读且禁用发送，空闲后可继续编辑。编辑框在原位置展开，确认前原话说明「对话会回退到这条消息；已经生成的文件和已经发生的改动都会保留」。确认后这条消息显示为编辑后的文本，其后被替换的轮次整条不再出现——不变灰、不加已被取代的提示、不提供版本切换，被替换轮次的文件改动面板随之关闭。排队中尚未执行的消息随被替换的轮次一起离开对话，其纯文本退回该 Task 的输入框草稿：已有的附件或 Skill 草稿不被覆盖，超出输入框上限时最早的消息先让位。

### 7.6 滚动与密度

- 根指令的信息栏与同轮后续阅读内容相隔 12px；同轮阅读流条目使用 16px 基础间距，相邻 Run 之间额外留白 32px，区分轮次并保持连续追问的阅读节奏。消息信息栏隐藏时仍保留占位，hover、焦点与复制反馈不得改变正文位置；正文内部段落与输出块间距遵循 §7.4；
- 用户位于底部时自动跟随最新内容；
- 用户向上查看历史时停止自动滚动；
- 离开底部时，在会话区底部居中显示 `Jump to latest` 纯图标入口：细线向下箭头、32px 中性圆形表面和细边框，保留 44px 点击区；悬停及键盘聚焦提供本地化 tooltip、accessible name 和可见焦点。点击后才返回底部，恢复跟随并隐藏入口，不能强制抢回滚动位置；
- 对话导航：Task 有两轮以上，且还有未加载的轮次或已加载内容超出一屏时，会话区左缘常驻一列导航，每个已投影 Run 一行，按轮次顺序排列，不按时间或内容高度比例排布，也不区分已加载、失败或中断。整列垂直居中，最高 `min(70vh, 40rem)` 且不超出会话区；轮次更多时在列内滚动，隐藏滚动条，被遮住的一端边缘渐隐，当前阅读位置所在行自动保持在列内可见。行高固定 10px；内容左侧留白足够时命中宽约 36px，内容铺满会话区只剩 32px 内边距时收窄到 24px，不压正文；左缘让出左栏拖拽手柄伸入的 5px；窗口窄到内容内边距变为 16px 时隐藏。刻度只用中性 `--ui-*` 色：空闲淡显，指针进入或键盘聚焦时整列加深，当前阅读位置更长更深，悬停、键盘高亮或等待跳转的行介于两者之间；整列出现时淡入，减少动效时直接出现；
- 悬停或键盘高亮一行时，用统一产品 tooltip 在其右侧显示该轮用户消息的摘录（至多三行）和“第 k 轮 · 本地日期时间”；提交时间缺失时只显示轮次，摘录被 Host 隐藏时显示“敏感值已隐藏”。点击或按 Enter 跳到该轮用户消息：已加载的滚到视口顶部下方 16px，两屏以内平滑滚动、更远或减少动效时直接到位，焦点交给该消息；未加载的沿用历史分页连续加载，顶部显示既有加载圈，该轮进入已加载区间后再跳。等待期间手动滚动、切换 Task、目标轮次被编辑取代或安全失效都会取消跳转并停止继续加载。跳转后按普通阅读位置处理：离开底部即显示 `Jump to latest`，流式输出不抢回位置；
- 对话导航是单个键盘停靠点（listbox），只在自身获得焦点时响应 ↑/↓、PageUp/PageDown（10 轮）、Home/End、Enter/空格与 Esc（收起提示），不与输入框 ↑ 调历史输入冲突，不提供全局快捷键。单行 10px 低于 44px 命中高度，作为紧凑桌面控件在此登记例外，键盘路径是可达的替代；
- 流式更新不能破坏文本选择、输入焦点或当前阅读位置；
- 每个 Task 独立保存当前 Renderer 会话内的阅读位置和 following-latest 状态，切换 Task 不得继承另一个 Task 的位置；
- `Jump to latest` 是普通长内容阅读能力，不使用 Timeline 命名；不增加改变底层信息可见性的密度模式。

## 8. Composer 与执行控制

> Capability：**混合**。当前 Run gate、停止、本地草稿、New task 主视觉、起始偏好和 Task 模型选择已由 Renderer 合同表达；Conversation 恢复与显式 rebind 遵守 §6.4 的独立资格与交互规则。

已有 Task 的 Composer 固定在中间区域底部，并为滚动内容预留空间。New task 的 Composer 位于工作面的视觉中心；Host 确认创建真实 Task 后，它再通过一次克制过渡落到底部。

New task 页面以 Composer 为绝对主视觉。其上方只显示直接的行动标题；Composer 下方不放示例、推荐卡片或快捷指令。输入框附近只放与“这次 Task 如何开始”直接相关的上下文：连接与模型、Workspace、添加内容和发送。API Key、连接编辑、账号目录刷新、权限默认值、显示密度与诊断不得堆入同一行。

```text
┌────────────────────────────────────────────────────┐
│ 描述你希望 MetaWork 完成什么……                   │
│                                                    │
│ ＋  审批模式 ▾  选择工作目录 ▾    当前模型 ▾  发送 │
└────────────────────────────────────────────────────┘
```

模型选择规则：

- New task 无草稿选择时显示 Host 保存的起始偏好；无偏好显示“选择模型”，不自动取目录首项。候选汇总全部 ready 来源，按 Metask、自定义模型分组；完整 ModelRef 区分同名模型。菜单仅在需要说明模型状态时显示提示。菜单选择只更新草稿；Host 确认交互 Task 创建或主动 Task 选模后独立记忆起始偏好。
- 当前偏好或草稿模型不可用时保留名称、原因及草稿，菜单仍允许选择合法候选；无候选时提供授权、目录重试或 Models 配置入口，不自动选择其他来源。所有创建提交明确模型目标，不发设默认命令。
- Models 来源或目录变化仅改变相应来源的可解析资格。Task/Run 保留自己的意图与实际执行；Task 恢复和 rebind 校验精确目标及来源 authority，起始偏好不参与 binding 安装。
- 已有 Task 的 Composer 从 Host modelIntent 显示所选模型，按钮和菜单项只显示模型名称，不随运行状态增加“下一轮使用”等前缀；来源或模型离开可用目录时仍保留模型名称，找不到显示名称时使用保存的模型 id。Provider 保留在设置页与任务信息中：任务信息按 modelIntent 显示“所选 Provider”，来源已移除时保留来源 id，历史来源未知时明确显示未知，不根据模型名或全局默认猜测 Provider；本轮或最近一轮的实际模型与协议直接取自对应 Run 记录，不能用所选模型覆盖执行事实。modelIntent 非空且原来源仍存在时菜单列出其 Provider 的 ready 模型；modelIntent 为空或原来源已不存在时例外列出全部 ready 来源。无 intent 以 revision 0 提交；原来源不存在仍以当前 intent revision 提交，不猜测历史来源或重置 revision。来源仍存在但禁用、加载中或目录为空时不触发跨来源例外。菜单不受 global default 的来源变化或忙碌状态约束；当前已知来源不可用时保留模型事实；历史来源未知时允许用户明确选择来源。Host modelSelectionAvailability 决定目录可用性；modelIntent.state=outcome_unknown 时显示未确认原因并禁用再次选择；已接收消息由 Task 等待权威确认，保留输入并引导既有历史恢复。明确保存失败和过期 revision 刷新 Host 事实，不预测成功、不自动重发，不保留 Renderer 本地模型真源；
- 偏好保存不冻结模型选择、发送、导航、历史阅读或其他 Task；真实模型意图事务结果不确定时仍遵守对应 Task 的恢复保护。
- 模型不可用时说明原因并给出刷新或设置入口，不能留下永久 disabled selector。

Composer 布局与输入规则：

- 输入容器使用白色 `panel` 语义面、细中性边框和极轻阴影。新建任务与已有会话共享此表面。聚焦时仅将中性边框轻微加深，并以短过渡切换。减少动效时省去过渡，内部控件保留独立、清楚的键盘焦点。输入正文使用 15 px、400 字重与 1.6 行高。工具栏采用常规字重、透明默认底色和中性悬停，所属模型、审批与 Workspace 菜单使用浅中性选中底色及明确的选择标记。可发送按钮保留品牌紫，禁用时使用中性底色和灰色图标。危险、授权与错误状态使用各自语义色；
- 底部工具带左侧放添加菜单与审批，模型选择与唯一的发送或停止主动作组成右侧操作组；中央可用宽度不足时，右侧组整体换到下一行并保持靠右，模型名称可以省略，但发送/停止维持完整点击区。换行由输入框实际可用宽度决定，不只依赖整个窗口的宽度。textarea 与底部工具带共同组成一个完整圆角容器，不得拆成相互竞争的表单块。New task 的工作目录选择器紧跟审批，窄窗可换行。项目归属在创建后通过侧栏分组查看。
- New task 没有有效模型选择时，在输入框下方显示一份模型准备提示，区分首次配置、授权、目录加载与失效重选。已有候选时直接打开模型列表；所有创建提交明确模型目标，创建失败保留草稿。偏好记忆失败不单独提示，也不把已成功 Task 显示成创建失败。
- Composer 的模型和工作目录菜单使用基础选择菜单的紧凑布局。工作目录菜单文字为 12.5 px、400 字重、20 px 行高，图标为 16 px，与文字间距为 8 px；选中项以中性背景和勾选标记区分，不额外加粗。
- New task 工具带内的 Workspace 菜单按最近使用顺序列出已登记的手动目录，每项显示文件夹图标和目录名，不可用的目录保留状态提示。菜单底部依次提供原生目录选择入口和带文件夹叉号图标的“不使用工作目录”。通过文件夹选择器选中的目录在触发按钮上显示目录名，悬停显示完整安全路径。
- 输入框不允许用户拖拽改变大小。它随内容自动增高，达到约 7–8 行或视口高度的 28% 后改为内部滚动；
- Automatic intent 不是 Workspace 缺失；`automaticWorkspaces` 可用时普通 Text 可以直接发送。只有所选 Manual Workspace 缺失或授权失效时发送才保持禁用，并在工作目录控件处提供明确恢复动作；Workspace 选择和发送是两个独立动作。

Composer 是唯一 Task 停止入口，发送与停止共用一个主动作位置，任何时刻不同时显示。用户输入有效文本（纯空白不算内容）、选择 Skill、保留附件或处于 IME 组合输入时，只显示发送；未满足发送条件时保留禁用的发送及原因，不退回停止。只有草稿没有内容、没有组合输入且存在可停止的当前 operation、准备或等待消息时，才显示 Stop；清空草稿或发送后由当前权威执行状态决定是否切换为停止，空闲空草稿显示禁用发送。发送使用向上箭头，停止使用小实心方块；两者共享 36 px 可见圆形底座与 44 px 点击区，发送可用时使用品牌紫，停止使用深色底座及白色实心方块，禁用态与键盘焦点继续清晰可辨。停止控制不使用删除操作的危险按钮外观。文本、Skill、附件均经同一 Task 发送入口，不以 readiness、Skill Run、compact、restore、停止或收尾阶段禁用有效发送；发送只受内容、连接、真实接收资格与容量约束。顶部命令栏不重复放 Stop。Stop acknowledgement 只表示请求处理，真实 terminal 取 Snapshot；重复停止请求可暂时禁用 Stop，但不能因此阻止新消息。

普通文本与带附件草稿遵守[产品输入限制](requirements.md#53-task)，按 UTF-8 字节预算判断发送能力。输入框不设置会截断粘贴的字符上限；超限时保留全文、禁用按钮与 Enter 发送，并在输入框附近提示如何缩短内容或改用文本文件。超限草稿仍可在本地有界保存预算内恢复。

每次点击发送或使用允许的提交组合，将本次提交与当前草稿分离，立即清空本次编辑版本并允许编辑、发送下一条。逐条显示正在提交、等待或明确未执行；只有 Host 事实才能确认接收。未知回执不自动重发，用户可将失败/未确认内容放回编辑器检查后明确发送，不能覆盖已有草稿，失效附件需重新选择。旧响应不能修改较新草稿或抢走其他控件/Task 的焦点。

普通文本与带 Skill 标签的消息使用一致的输入法保护：组合输入及用于确认或取消候选的按键只交给输入法，不提交消息、执行 Slash、浏览历史、停止执行或关闭反馈弹层与右栏，也不阻止输入法默认动作。确认候选的回车即使在组合结束事件之后交付，也不得作为提交；随后独立按下的有效提交组合正常生效。组词状态属于实际输入控件，New task 创建交接保留同一控件时不得中断仍在进行的组词。

| 按键                                          | 消息编辑器                                       |
| --------------------------------------------- | ------------------------------------------------ |
| 裸 `Enter`                                    | 满足发送条件时提交，不满足时不提交，也不插入换行 |
| `Shift+Enter`                                 | 换行                                             |
| macOS `Cmd+Enter`、Windows/Linux `Ctrl+Enter` | 同裸 `Enter`                                     |
| 其他修饰组合                                  | 保留原生编辑行为                                 |

上述提交不增加强制中断或排队模式，也不绕过未解析 Slash 的限制。输入框的提交处理不得重复执行按钮原生的 Enter/Space 激活。

Composer 内未被子控件消费的裸 `Escape` 在当前存在可用停止动作时进入一秒确认窗口；窗口内第二次独立按下才通过既有停止入口执行。长按产生的重复事件不进入或完成确认，截止时间以当次按键时刻核对，不依赖定时器及时回调。Stop 可见时，首次按键将其方块改为 `Esc`，维持底座、点击区和焦点，提供明确的可访问确认名称；Stop 不可见时确认仍生效，不添加替代提示、文案或播报。鼠标点击 Stop 直接停止。确认与停止均不提交或清空草稿，不提前宣称执行已结束。

非 Escape 按键、带修饰键的 Escape、草稿编辑、开始组词、指针操作、焦点离开整个 Composer、窗口失焦、Composer scope 或停止动作变化、停止不可用以及卸载均清除确认；内部字段间移动焦点本身不清除确认。确认只属于当前窗口运行态，不持久化，不按 Run identity 建立另一套停止语义。

Escape 按输入法、当前打开的命令栏反馈弹层、当前输入控件的候选/菜单、Composer 停止确认的顺序处理。反馈弹层打开时应在 Composer 处理前消费按键并沿既有规则恢复焦点；关闭弹层或 Slash 的按键不得同时进入停止确认。Composer 已消费的按键不得继续关闭右栏；其他控件保留自己的 Escape 行为。

Composer 输入历史只召回当前 Task 中 Host 已确认接收且可安全读取的普通文本，包括追加输入及尚在等待执行的已接收消息；本地提交中、接收结果未知、带附件、Skill 和被脱敏的输入不参与。按原提交顺序浏览，同一提交转入后续 Run 时只出现一次；连续完全相同的可召回文本合并为一条。应用重启后复用仍保留的 Task 历史，不另建输入历史存储；已不再保存或无法安全读取的原文不能重建。New task 没有 Task identity，不跨任务召回。

普通编辑下，仅 `kind = text`、文本精确为空且没有附件重载标记时，裸 `ArrowUp` 召回最近一条并进入历史浏览；空格、换行、附件和 Skill 均不满足准入。裸 `ArrowDown` 不进入浏览。浏览态下即使文本非空或多行，裸上下方向键仍按整条记录向更早/更新方向移动，最早处停住，越过最近一条后恢复进入时的空草稿并退出，不循环、不自动发送或修改原消息。首次读取可以异步分页，但候选以进入时的提交边界固定，加载与失败在输入区如实提示；失败保留草稿，只由用户再次按上箭头重试。后续新消息和历史页加载不得使浏览位置漂移。

历史导航之外的任何草稿替换都结束浏览并保留新草稿，包括内容编辑、附件增删、Output 编辑引用及外部回填；仅移动光标、选择、复制或改变焦点不结束浏览。退出后不会因文本再次相同自动恢复，发送及 Composer scope、连接或安全身份失效也结束浏览。浏览状态只属于窗口运行态，不进入草稿持久化格式；召回文本仍按普通草稿规则保存及控制发送/停止显隐，切走后返回保留草稿但不恢复浏览位置。输入法组合与 Slash 候选菜单优先处理方向键；历史导航只接管不带修饰键的上下方向键。判断外部草稿变化必须覆盖同步 owner 更新早于 Renderer 重绘的窗口，不能只观察 textarea 事件或已渲染的文本。

### 8.1 Slash、Command 与 Skill draft

Slash 是 Composer 的输入手势，不是 CLI 模式。空 draft 的首个非空白字符为 `/` 时，输入框上方打开与 Composer 等宽的候选面；不位于首 token 的 `/`，以及 token 内仍含 `/` 的 URL、路径和代码片段不触发。单段绝对路径与 Slash identifier 在语法上不可区分，若未命中候选则按 unknown Slash 禁止发送，用户需要补充正文语境或改写。候选只有两处真值：

- `Commands` 来自 Renderer 单一 registry，只注册当前产品真实存在且适合从 Composer 发起的动作；
- `Skills` 表示下一轮候选。已选工作目录的草稿和已有任务使用对应 Workspace current catalog。未选工作目录的新任务草稿使用 personal catalog，包含已启用的内置与个人 Skill。离开后重新选择该目录时先显示读取中，完成后显示该目录的候选。打开候选面时自动刷新对应范围，只有发送才创建 Task 和 Automatic Workspace。Session 已安装的执行快照不要求用户手动推进；Renderer 只消费 Host 提供的逻辑 policy key 和已授权目录，不扫描或合并来源。

菜单贴附于 Composer，而不是全局模态命令面板。Command 与 Skill 分组显示，中文标题为「命令」和「技能」，键盘提示放在首个分组标题同行。命令候选统一使用终端图标，技能候选统一使用拼图图标。名称省略触发字符 `/`。技能候选在宽窄面板均使用两行轻量布局：第一行显示名称优先，调用名以次要等宽小字靠右；第二行显示实际用途说明，无说明时如实提示，不生成示例或猜测能力。「＋ → 添加技能」复用同一候选内容，保留原菜单键盘操作；其下提供插头图标的「添加连接器」，点击打开「插件 → 连接器」管理页，保留当前草稿、附件及任务选择；该入口不冒充本条消息已选择或已调用连接器。高亮使用中性背景。使用确定性的大小写不敏感 prefix/substring 过滤；裸 `ArrowUp / ArrowDown` 移动，裸 `Enter` 选择当前可用候选，裸 `Escape` 或点击候选面与输入框所在容器之外会关闭菜单并保留可见文本。裸 `Tab` 只在当前候选真实可用时选择，否则关闭候选并正常移动焦点；`Shift+Tab` 关闭候选并正常反向移动焦点，`Shift+Enter` 保留换行，修饰方向键保留原生光标与选区操作。目录刷新后高亮候选失效也遵守该规则。菜单打开时 Enter 不得提交普通 Text，即使没有可用候选或带提交修饰键；IME composition 期间不打开、过滤或执行。textarea 使用 combobox 语义，候选容器使用 listbox/group/option，并同步 `aria-expanded`、`aria-controls` 与 `aria-activedescendant`。不可用 Command 保留可发现性并显示真实原因。

Command 只是现有动作的键盘入口。选择后由 `App` action controller 消费，不创建 command history，也不把原始 `/command` 送入 Bridge。V1 registry 包含 `/new` 与 `/compact`：`/new` 从已有 Task 打开 New task；`/compact` 在已有 finalized Run、continuation available 且没有 active operation 时触发 typed Task maintenance action。不可用 Command 保留候选并明确显示各自的禁用原因；New task draft 中 `/new` 说明草稿已打开，`/compact` 说明尚无可压缩历史，不能让一个 Command 的 gate 覆盖另一个 Command。`/model`、`/status`、`/goal`、`/resume`、`/continue` 以及其他尚无正式产品 owner/合同的 CLI/TUI identifier 不注册。带尾随参数的 Command 不执行；无法解析的首 token Slash 保持可见但发送禁用，用户必须选择候选、删除 `/` 或改写为普通正文。Command 与 Skill 同名时，裸 `/name` 归 Command，Skill 通过 `/skill:name` 显式选择。

选择 Skill 后，在同一 Composer 输入框内、正文上方显示带图标的紧凑中性标签（32 px 高、12 px 常规字重），不挤占正文行宽。点击标签名称打开技能说明浮层，显示名称、当前目录中的真实说明和调用名，支持关闭和 Escape；独立移除按钮保留，移除后保留正文并回到编辑器。继续用原多行编辑器写消息。`/review src/main.zig` 选择后把尾随文本保留为正文，光标位于标签之后、正文之前。正文起点无选区时，裸 Backspace 一次移除整枚标签并保留正文，其他位置沿用原生删除和输入法行为。Composer、失败提示、重试和历史统一使用标签与正文。发送时正文作为完整值随明确选择提交，适用现有 Skill 输入预算及 Host 校验；每条消息至多一个 Skill，已选 Skill 时“添加技能”禁用并说明这一点。Skill 标签可以与附件 chip 同在一条草稿里，见 [§8.2](#82-文件附件)；已有附件且尚未选 Skill 时，首 token 的 `/` 只列技能，不列命令，因为命令不消费草稿里的附件。已有草稿的历史值按原数据读入并显示为正文，编辑后按完整消息提交。

Skill draft 与 Text draft 一样按 Task/New-task scope 保存在 Renderer session storage；有效输入与失败/未知提交的恢复继续遵守既有草稿合同。草稿按 Core 逻辑 policy key 关联当前候选：参数定义不变时自动更新具体身份和双 revision，保留参数；参数定义改变时保留内容并提示检查，缺失、禁用或冲突时显示真实不可用原因。无关 Skill 更新不使草稿失效。旧 session 草稿没有逻辑 key 时，只能在原 concrete ID 与双 revision 仍精确匹配当前候选后补齐；否则保留参数并要求重选，不能按名称或路径迁移。用户发送后由 Host 接收并串行完成新 Run 的目录查询、恢复与绑定准备，Renderer 不执行“先刷新 Workspace、再刷新 Task”的两步流程，也不自动重放已发送命令。普通文字保持可编辑与可接收；刷新仅作为主动重查与异常恢复动作。

| Task state                                        | Composer behavior                                   |
| ------------------------------------------------- | --------------------------------------------------- |
| idle / queued / starting / running / waiting_user | 允许有效发送，Task 决定何时执行；请求回答独立于消息 |
| stopping / compact / restore / 收尾               | 允许有效发送并显示等待；不以执行阶段冻结输入        |
| failed / interrupted                              | 允许有资格的新意图，旧失败不自动重发                |
| archived / 删除中 / 真实 authority 或容量失效     | 保留草稿，按 Host 接收资格说明不可发送原因          |

输入区中的模式选择只有在语义明确时才出现。审批模式在 New task 输入框左下角作为紧凑下拉菜单出现，紧邻模型选择，显示当前模式的图标和名称；展开列出三种模式名称及各自一句简短说明，不在输入框上方保留独立设置区或铺开说明，不得与模型、执行强度或显示密度混为一谈；已有 Task 只读显示自己采用的模式，不提供会话中切换或 disabled 预告。

Task 决定同步插话或等待下一轮，不使用 `UiBackend.poll()`。Renderer 统一提交消息，不在执行阶段选择路径。连接暂时不可用时草稿保持可编辑且不失焦，恢复连接不自动发送。Host 的 continuing 仅用于内部接续；来源保持真实完成状态，新草稿不混入已有批次，新发送由 Task 顺序处理。根据真实转入关联省略接续目标的重复根输入、时间与复制栏；不按文本相同去重，不显示采纳、接续或转入等技术状态。每条消息使用安全正文、原接收时间与锚点，等待消息转入执行后保持关联，只显示一次。

追加消息与普通用户消息使用相同气泡和复制操作，安全正文靠右显示，不另做状态卡片，不隐藏在默认折叠的技术过程内。内部采纳状态不改变消息外观或位置。Renderer 按 Host 提供的 `afterOutputCount` 将插话放在前 N 个 canonical 输出槽位之后，空的已闭合槽位和脱敏尾部占位仍参与计数，不能先按正文非空过滤再定位。按消息提交顺序对锚点取前缀最大值，再与当前输出槽位数取较小值；同一位置按递增消息 identity 排列，锚点超过实际输出时放在末尾，撤回导致后续锚点下降也不得颠倒用户消息。两个插话边界之间排序后相邻的 Assistant part 连续呈现，不按序号是否连续判断，也不切割同一流式 Markdown。整份临时输出被丢弃并重试时，重试可复用原槽位而显示在插话上方，这是接受的显示差异，不承诺严格的首次出现时间线。采纳锚点保留为内部事实，不产生额外消息、状态说明或重复正文。新消息及图片的共同排序遵守 §7.2；位置未知的旧历史保留原有消息顺序，图片使用该 Run 历史 Assistant 图片区，之后才呈现新接收消息。

命令超时后按 [Bridge 对账合同](renderer-bridge-contract.md)刷新并显示结果未知，不自动重发，不阻塞后续新意图；提交已与草稿分离，旧 connection 的迟到回执不能清除新草稿或抢回焦点。消息采纳不强制滚动或打开右栏；左侧不新增消息槽位图标，既有 completion receipt 与 Schedule 完成确认语义不改变。

### 8.2 文件附件

Composer 工具带左侧使用加号按钮打开“添加内容”菜单，按钮带可访问名称和 tooltip，与模型控件等高并在工具带内垂直居中。附件可用时菜单提供“添加文件”，打开系统原生多选文件选择器并接受普通文件。“添加技能”打开当前范围的 Skill 子菜单，打开时刷新目录，选择已启用的 Skill 后在当前草稿加入可移除的标签、保留已输入的文字与附件并将焦点交回编辑器。已选 Skill 的草稿同样可以添加文件、拖放和粘贴图片；用户也可以把操作系统文件拖入当前包含可编辑 Composer 的窗口，拖入时只在输入框范围显示克制的强调轮廓和“拖放文件以添加”提示。picker、拖放与普通 Composer 的图片粘贴只是文件接收入口，之后必须复用相同的附件 staging、结果和草稿；不提供 WebView file input。添加前按当前草稿累计校验消息数量，已知超量时不读取文件或打开选择器；picker 返回后由 Host 在复制前校验剩余名额。超量整批拒绝并保留原内容，资源不足与清理失败分别提示，不推测用户应删除哪个草稿。处理期间只允许一个添加操作，禁止再次添加和发送，文字仍可编辑；所有来源使用同一种添加操作；处理时按钮提供“取消添加”，取消请求发出后显示“正在取消添加”并禁用重复操作，直到 Host 确认 writer 静止及清理结果。原生 picker 仍由系统取消；窗口 scope 失效时撤销候选 authority，忽略迟到的 picker 结果。整批成功且当前 scope/generation 的草稿同步确认提交后才显示 chip；已移交附件不会被旧操作清理。取消保留已有草稿，typed rejection 在 Composer 就地说明原因且不产生部分 chip；清理失败明确说明残留，取消结果未知立即恢复连接并清除该连接未发送附件，保留文字和重新选择提示。离开当前 Composer scope 或关闭接收界面取消尚未移交草稿的操作；操作 identity 必须避免切换离开再返回后接纳迟到结果，已经 ready 的附件仍按下文规则保留。

图片粘贴只绑定普通 Composer 文本框，已选 Skill 时同样适用，不接管其他表单或整个窗口。用户通过系统粘贴动作交付的 `image/*` File 按事件顺序作为同一批附件追加，保留已有文字和附件；类型、大小与格式仍以[产品附件准入](requirements.md#53-task)为准，不按 MIME 建立另一套可信分类或格式承诺，不自动转码。没有图片 File 时保留原生文字粘贴、选区替换与撤销；有图片时同步接管默认动作，不插入同次剪贴板附带的 HTML 或文字表示，不解析 HTML 或获取 URL。未命名 File 使用中性显示名；不按名称或内容自动去重，不自动发送。输入框可编辑但附件正忙或当前不能添加时，在现有附件反馈区域明确说明原因，不排队或静默丢弃；禁用输入框不接管粘贴。异步添加完成时合并最新草稿，不能覆盖处理中输入的文字。

已有 Task 的加号菜单提供“引用对话文件”；在正文开头或空白后输入 @ 打开同一选择器。列表同时收录回复文件与用户上传，提供加载更早消息的入口。同一工作区路径合并，同名上传保留各自来源和时间。选中后聚焦正文并通过下述附件 chip 展示；重复选择只保留一张，点击文件名可展开来源，移除保留已输入的指令。已登记但无法定位的旧上传提示重新添加。

粘贴或拖入文件后，Composer 立即按输入顺序显示「处理中」卡片，使用 File 名称、大小并预留 56px 缩略图方框。仅有 Native 拖放路径时先显示 basename，大小在就绪后补齐。处理期间禁用发送，成功后原位显示正式卡片，取消或失败时移除占位。文件选择器沿用批次进度提示。

ready 附件按选择顺序显示可换行的紧凑 chip，包含经过 Host 校验的 basename、文件类别与格式化大小，并提供逐项移除按钮。图片在 chip 内显示 56px 方形缩略图：由 Host 在 staging 时从同一张图派生，按视口就近读取、离开后释放；未取到或 Host 没有派生结果时在同一方框内退回已识别格式文字，方框尺寸始终预留，chip 不因缩略图到达而改变尺寸。其他文件使用通用文件图标。chip 不显示绝对路径、hash、上传进度或 provider wire。文件名保持原文且服从普通用户内容方向规则；超长名称截断，完整安全名称通过 title 与可访问名称提供。键盘焦点按选择顺序进入可打开的缩略图、可展开的引用详情以及该 chip 的移除按钮，删除后移到相邻 chip 或加号按钮。窄窗不得因附件列表或缩略图产生页面横向滚动。

带所选 Skill 的已发送消息先显示与 Composer 相同的 Skill 标签，再是正文和附件行。已发送消息的附件行使用同一个 chip 方框：Host 还能提供媒体的图片在原本显示格式徽标的位置显示同尺寸缩略图，并共用同一个灯箱；多张图片时打开用户点选的那一张。非图片附件、已脱敏的记录，以及登记标识之前发送的图片保持既有元数据 chip，不出现点了没有反应的入口，也不按名称或大小猜测标识。历史 chip 仍不提供下载或重新发送。

缩略图在原件可被查看器档读取时是键盘可达的预览入口，入口只看原件，不看缩略图：缩略图还没到或加载失败时 chip 显示格式角标，入口照样在，灯箱打开后说明原件的真实状态；点击在当前窗口内以就地灯箱显示 Host 交付的原图，标题只用附件显示名，不提供下载、另存、复制或重新发送。关闭灯箱保留原草稿、文字与全部附件（从历史打开时保留阅读位置与草稿），焦点回到原 chip。原件超过[查看器档单图上限](renderer-bridge-contract.md#attachment-media-commands)时不提供点击入口，只显示缩略图——一个点了必然失败的入口不如不给；像素、动图等只能在读取后判定的限制仍按既有预览状态在灯箱内说明原因。附件灯箱不进入 §12.1 的 Task Panel 对象标签体系：附件原件不可变、没有用户可见路径可作标题、没有刷新语义，New Task 也没有 Task identity；生成媒体的预览入口不受本节影响。

逐项移除在开始时同步更新所属草稿，保留最新文字和其他附件；Host 回包只结算原操作，不能覆盖草稿或将结果写到其他 Task。移除等待期间文字编辑和 Task 切换仍可用，添加、重复移除和发送保持互斥，并以“正在移除文件”区别于添加/取消添加。操作及反馈绑定草稿 scope、连接 generation 和操作 identity，切走再返回也不接纳旧反馈；旧操作收尾不能解除新操作的互斥，焦点不能迁移到其他草稿。release=false 遵守既有幂等语义，不恢复旧 token；无法确认清理结果时明确提示，并复用连接恢复、清除旧连接未发送附件和保留文字/重选提示的规则，不能猜测删除成功或恢复可能已撤销的 token。

Text draft 可以为空，只要附件全部是 ready 图片；非空文字固定先于全部附件提交，chip 顺序就是 input part 顺序。经 Host 按[产品输入限制](requirements.md#53-task)接纳的非图片文件以“文件”展示并可与图片混合发送；草稿含非图片附件时，去除首尾空白后的用户指令必须非空，否则发送按钮保持禁用，不额外显示常驻提示。空文件、超限或无法解码的已识别图片在整批 staging 时以 typed reason 拒绝，不发布部分 chip。附件可以与一个 Skill 同在一条消息：先选 Skill 再加附件时，标签保留，原正文按输入框显示的样子成为消息文字；先加附件再选 Skill 时，附件与文字保留。带附件时正文是用户消息，不作为 Skill 参数，因此 Skill 参数定义变化不阻止发送，适用多模态的文字上限；含非图片文件时仍须有非空指令。移除标签保留文字与附件；移除最后一个附件回到 Skill 草稿，文字成为它的唯一参数值。模型明确声明不支持图片时仍可发送，Host 按下文规则将图片转换成原件引用。

附件 token 与 metadata 只保存在当前 Renderer connection 的内存草稿；Task 切换可以保留，document generation replacement、reload 或 disconnect 后必须清除。Renderer 只允许保存一个不含名称、大小、类型和 token 的 generic marker，使 reload 后能提示“未发送的附件需要重新选择”。文字/Skill 仍按既有 tagged session storage 保存；带 Skill 的附件草稿保存为带该 marker 的 Skill 草稿，文字为其唯一参数值。普通 Composer 提交会话捕获本次附件与文字后清空所属草稿，后续编辑成为独立草稿，不等待实际 Run 启动。New task 创建期间沿用同一有界提交会话，取得 Task identity 后按序交付；旧回执只结算原提交，不清除新草稿。timeout 先 resync snapshot，不自动重放或恢复已消费 token；接收和原件结算见 [Product 附件合同](product-architecture.md#26-文件-attachment-staging)。

图片模型输入可以经过缩放和 PNG 转码，原件仍完整保留；其他文件由 Agent 按需选择工具或 Skill 处理本地原件。内部预览、引用和上下文预算不作为附件类型的另一套文件大小上限展示。

Host 明确拒绝接收后，当前连接在独立额度内暂存可复制的草稿，额度用尽时优先释放最早的记录。新增附件时，拒收草稿的附件授权让位，仍可复制文字，并提示重新选择附件。复制只填入空 Composer。

历史用户指令的附件 chip 只显示已保存名称、类型、可选图片格式、大小和顺序，不含文本正文，不可点击、预览、下载或一键重新发送。主模型明确不支持图片且草稿含图时，输入框提示「当前模型不能直接查看图片，需要时会通过视觉模型看图」。发送后原件引用作为用户消息进入历史，切换模型可继续本轮上下文。能力未知时仍以 Core 实际接纳结果收口。

处理过程中的 `ViewImage` 成功摘要显示图片文件名和实际使用的视觉模型。恢复旧会话时，Core 报告的失效计数保留在 `restorePermission`。相同操作需要重新审批时，卡片显示「恢复时部分会话规则已失效」。

### 8.3 New task 首次发送

首次发送提交实际目录，区分创建真实 Task、Task 接收消息和实际执行。来源槽位首次创建未结算时锁定目录选择器，事件处理也检查锁定；其他项目槽位仍可使用，返回来源消费原创建，明确失败或未知结算后解除锁定。Renderer 对同一 New task 只发起一次 create；创建期间继续编辑和发送，有界保留明确提交，取得 identity 后依点击顺序交付，不等待上条响应，也不等待 Skill/restore/readiness。准备和推进属于 Task，Renderer 不管理底层执行逻辑。

创建失败或未知逐条显示失败/未确认且不自动重建；切页不改变原提交目标。创建期间停止取消此前尚未交付的提交；创建结果迟到时保留真实 Task，不再交付被取消项。之后的新发送是新意图。连接 generation 失效不跨重连补发。

Host 确认创建后，若用户仍在原 New task，则以 canonical Snapshot 切换真实 Task；保留同一个 Composer、输入、caret、IME 和焦点，约 220ms 动画在减少动效时直接切换。若用户已切页，迟到创建不能强制导航。消息转入执行后保留原接收时间、位置和 operation 关联，普通气泡及复制只出现一次；不显示采纳/转入等底层状态。等待、取消、中断和真实失败有简洁用户说明。内部等待不显示伪造 Running。

### 8.4 从已有会话继续

New task 页面在 Composer 下方提供一行次级入口，标签为「从已有会话继续」，后接两个 ghost 小按钮：「打开 CLI 会话」和「导入会话」。它们作用于 Composer 当前选中的项目文件夹，并使用 Composer 当前的模型与审批模式；该行不属于 Composer，不随输入内容变化。

- 没有选中项目文件夹（Automatic intent）时两个按钮禁用，按钮下方一行 micro 文字说明「请先选择项目文件夹：会话按文件夹保存。」；Composer 被锁定、模型未就绪或项目文件夹未授权时同样禁用。由 handoff 发起的 New task 不显示这一行；
- 「打开 CLI 会话」打开居中对话框：标题同按钮，说明写明所列为 MetaCodes CLI 在该文件夹保存的会话、打开后会新建一个任务接着聊。列表按最近修改排序，每行显示会话标题（没有标题时显示「未命名会话」）、消息条数与最后修改的本地日期时间；已经有 Task 的会话以该 Task 的标题列出，并带「已有任务」标记。整行可点击：已有 Task 的直接打开该 Task，其余新建 Task 并打开；成功后对话框关闭。读取中、没有会话、读取失败（带重试）各有一行状态文字；拒绝原因显示在对话框内，列表保留；
- 「导入会话」是下拉菜单，四项来源：Claude Code、Codex、WorkBuddy / CodeBuddy Code、DSH。选择后由 Host 打开原生文件选择器，初始目录为该来源在用户目录下保存会话的位置；选择文件后按钮显示「正在导入…」并禁用两个入口，成功即新建并打开 Task，取消文件选择器不产生任何提示，失败原因以一行 error 色 micro 文字显示在该行下方。Renderer 不显示也不持有文件路径；
- 新建成功后的导航与 New task 首次发送一致：以 canonical Snapshot 切换到真实 Task；创建时连接已更换则不强制导航。

## 9. 审批与计划确认

> Capability：**混合**。tool permission 属于当前产品路径；Question 虽属于当前 AgentCore ABI，但未进入 MetaWork Agent 能力集合；Plan approval 和其他 typed request 必须等 AgentCore 发布对应 capability。

### 9.1 请求类型

以下请求使用不同语义和组件：

- Tool permission：由 AgentCore request 的 `responses[]` 驱动，当前可取 `Deny once / Deny for this session / Allow once / Allow for this session`；
- Plan approval：`Request changes / Start work`；
- 应用级危险操作：使用原生确认窗口或应用级 sheet。

待处理请求是当前 wait state，不是历史：它显示在当前 Assistant 回复之后、Composer 之前；响应完成后从主内容移除。左栏与当前 Task 的“需要处理”入口只负责提醒；顶部与右栏头部均可提供定位入口以保证全宽 overlay 可达，点击后定位原请求，不在多个位置重复生成可操作按钮。

权限请求只在当前 Task authority 未覆盖、用户决定确有必要、界面能准确说明 effect 且执行层能兑现该决定时出现。原生 Workspace picker、已选 PermissionProfile、当前 Task 已取得的 Workspace/Skill/MCP authority 和操作系统自己的授权都不得被 Renderer 再包装成“信任此工作区”或重复批准。当前 AgentCore payload 只能支撑 compatibility permission 时，卡片忠实显示其 typed tool/request 事实，不从命令文本猜测风险等级、安全性或持久作用域。

### 9.2 请求状态

请求响应后仍留在时间线中：

- Waiting for your approval；
- Sending your decision；
- Allowed once；
- Allowed for this session；
- Denied；
- Cancelled because the task stopped；
- No longer available。

用户点击后立即禁用重复操作，但只有 Host 确认接受后才能显示最终决定。UI wait 没有 Host deadline，只由 answered、cancel、close 或 shutdown 结束；Renderer reload 后必须从 Host 状态恢复，已取消或不再可用的请求不能重新变成可操作状态。

危险批准不能由裸 Enter 触发。

## 10. 权限策略

> Capability：**当前**。审批模式由 MetaWork 拥有，审批 occurrence 与 Session scope choice 由 AgentCore 拥有；自动评审不建立第三个 Core profile 或跨 Session 持久权限规则。

### 10.1 Permission request

授权卡片沿用轻量文字层级：标题 14 px、400 字重，字面操作预览 12 px 等宽字、400 字重与 1.65 行高，辅助说明 12 px。卡片内边距 16 px，预览使用无描边的浅中性底色，外框保持低对比。决定按钮为 13 px、400 字重，精确指针设备高度 36 px，触控设备保持至少 44 px；“查看具体操作”作为带浅底色和展开箭头的次要轻按钮，箭头随展开状态改变方向，与决定按钮共用紧凑页脚。命令用途正文使用 13 px、400 字重，会话选项使用 14 px、400 字重；来源前缀与文件作用域说明为 12 px、400 字重。相同参数的会话选项菜单仅展示选择项，不再附通用参数一致与有效期提示；文件范围选项仍显示准确目标与范围。会话选项菜单按内容自适应宽度，最大 320 px 且不超过视口减 24 px，适配窄窗，选项和说明左缘对齐，精确指针设备选项最小高度 36 px，触控保持 44 px。

任务页首次展示交互请求时，必须已经反映同一 Session 在该请求产生前入队的事件。例如，生成视频后申请交付文件，首次显示交付审批的任务快照必须已经包含该视频的播放器引用。其他 Session 的事件独立处理。

审批卡片只能展示 AgentCore 当前 typed request 提供的 choice。`allow_once` 只批准本次请求；只有 request 带有精确 candidate 时才可展示 Session scope choice。Renderer 不得自行扩大 choice、持久化 grant、显示 `Always allow`，或从工具名称和命令文本推断作用域。

授权确认融入当前任务，默认收敛为动作与对象、必要操作内容和决定按钮；短请求通常为三至四行，完整目标路径或网址不截断。结构化内置工具只按 Host typed presentation 表达动作，文件名进入问题标题，完整目标路径或网址仍可见，不丢失工作区外位置。Bash 标题只确认运行命令，用途以“Agent 说明”短前缀标注来源，主区以中性代码面展示 Host 脱敏请求字段的字面预览，短命令全文可见，长命令或多行命令可按固定字符和行数边界展示首尾片段，必须明确标明部分展示并提供完整内容入口；预览不得解析 Shell、改写效果或只保留 Agent 用途；不按命令前缀分类效果，不将用途呈现为已核验事实。主区前置 Host 标为审核顾虑的有效理由，以简短来源前缀区分；自动模式下审核未完成转人工时，按 Host 实际分类显示一句简短原因，不将技术故障暗示为危险。不铺开通用确认提示或按钮使用说明。仅本次的范围由主按钮文字表达；真实可用的会话选项收入同一菜单，用“后续相同操作，直接允许/拒绝”等普通用语表达选择；文件范围单独表达后续修改该文件，选择前可见准确范围、文件目标与会话有效期，不暗示跨会话生效。没有结构化摘要的非 Bash 工具复用上述字面预览与部分展示提示，完整脱敏参数可在详情中核对；Renderer 不猜测效果。长请求的完整命令、完整参数、手动模式说明、命令影响未核验说明和重复询问诊断统一收入默认关闭的“查看具体操作”。命令不可提取时显示明确提示，通过详情查看脱敏参数；缺用途时省略用途行，不显示占位说明，也不从原始参数自行重建用途。详情按请求身份展开，新请求不继承旧请求的展开状态；原有响应中、失效与键盘焦点语义不变。可读性验收按工具区分：结构化工具能说明动作目标；Bash 能区分确定事实与 Agent/审核意见，并理解本次与会话选择的范围。

审批的 Session 选项必须按 Host candidate scope 呈现：`exact_arguments` 表达相同参数，`file_target` 表达当前 Write/Edit 工具对同一文件的后续修改并显示 Host 发布的目标文件；明确内容可变且不跨工具或文件。允许与拒绝的 Session 选项都遵守同一范围，主操作仍是仅本次。长路径必须换行，不撑破窄窗。目标被敏感过滤隐藏时只保留本次选择，不从参数重建路径。

重复请求说明只能依据可关联到该请求的诊断事实归因。restore 的规则失效总数只能作为“部分会话规则曾失效”的补充信息，并明确与当前请求的关系未知，不得宣称当前规则未能恢复或覆盖具体请求的诊断。

审批卡只在当前权限请求需要人工决定时显示，不仅按 Task 的审批模式判断。自动评审期间不显示审批卡、参数或批准与拒绝按钮，仅在执行状态中以 `aria-live` 说明“自动评审中”；用户仍可停止任务。评审中计入处理中，不计入人工关注数、不按人工待处理置顶，也不显示“需要你处理”的定位提醒；评审无法决定、失败或超时转人工后，立即显示审批卡并恢复人工关注与提醒，人工按钮与键盘决定保持可用。不改变底层 Run 等待审批的事实。不显示伪倒计时、自动重试或“已验证安全”。有效人工决定与自动结果仍由谁先被 Host 接纳谁生效，后来的回答按过期处理。已处理的审批决定保留在 Host 审计中。用户拒绝且 Host 接纳决定后，对话告知本次操作未执行，已知工具身份时显示工具名。整轮因缺少权限而终止时，终态提示说明本轮无法继续。提示使用 Host 确认的请求和终态事实，参数与评审理由留在原有边界内。

### 10.2 审批模式

New task 与已有 Task 的模式菜单及触发按钮使用同一组图标，分别以人物、带勾的盾牌和带感叹号的盾牌表示人工审批、自动审批和完全访问。菜单选项名称使用 13 px、400 字重，顶部提示与选项说明使用 12 px、400 字重及 1.5 行高；说明与名称左缘对齐。已选项通过浅中性底色和勾选标记区分，名称不额外加粗。New task 的模式菜单展示三个选项：

```text
人工审批
自动审批
完全访问
```

- `人工审批`：常规 Workspace 编辑自动执行，当前策略未覆盖的操作请求用户决定；
- `自动审批`按任务意图统一评审 builtin、Host 和 MCP 请求，常规实施默认允许；需要用户具体决定、评审失败或新指令尚未采纳等状态保护时转人工。菜单说明模型评审和额外 usage，模型评审不提供安全保证。
- 自动审核连续第三次拒绝时，只显示当前请求的人工卡，说明连续审核未通过并保留本次模型理由。用户处理后恢复自动，提示随当前请求消失，不显示整轮人工模式或要求停止重发。
- `完全访问`：MetaWork 不再为常规工具操作请求批准；AgentCore 核心保护、操作系统权限、服务授权和进程身份仍可拒绝或要求处理。它不是 root、Sandbox 或“信任 Workspace”。

New task 直接显示 Host 发布的默认审批模式，并允许在发送前修改本次选择；首次默认值、选择记忆、授权与恢复边界由[产品需求](requirements.md#55-审批与输入)定义，不叠加第二个确认 modal 或独立委托开关。New task 的审批选择保持紧凑，不常驻展示模式详情、费用说明或风险说明块；这些呈现变化不改变各模式的实际权限、费用和转人工语义。已有交互式 Task 在 Composer 显示同一三档菜单，Task 信息显示当前模式，不受新 Task 默认值影响。Settings 不提供权限入口。

已有 Task 的菜单只消费 Host `availableApprovalModes`，保留当前模式文字；不具备切换 authority 时只读。切换请求受理后显示忙碌状态并禁用重复选择，直到 canonical Snapshot 确认当前模式及 revision；不能乐观切换。跨完全访问边界且已有 Run 时，目标选项明确“先停止当前运行，再切换；不会自动重启运行”。已排队的消息保留并显示显式重发入口，使用既有重发命令。Renderer 不另建 stop-then-switch 编排，也不重发当前输入。

恢复原会话、结果未知与失败各自提供真实状态文字。超时或断连不能呈现成功，结果未确认时提供显式“刷新状态”，只刷新 Snapshot；用户查看最新模式后才可再次选择。菜单使用既有键盘导航、可见 focus 与 Escape/选择后 trigger 焦点恢复，完全访问边界说明保持可读；390px 窄窗控件换行且不得遮挡发送/停止动作。

Renderer 只显示 Host capability projection 声明的模式，不独立审核或更改 authority。Scheduled Task 继续采用其固定非交互 PermissionProfile，不显示自动审批选择；对应映射及授权语义由[产品需求](requirements.md#55-审批与输入)唯一拥有。

## 11. 按需详情与信息归属

> Capability：**当前**。右侧栏是应用三栏布局的辅助容器，Task Panel 是其中承载任务内容的视图；布局开关不属于该视图或任一具体功能，不提供概览根页、日志时间线、任意文件浏览、文件编辑或 Git 操作。

主阅读流拥有叙事、当前阶段、审批、失败恢复与所属工具组。默认折叠规则见 §7.2；运行中点开组可查看全部调用，终态中成功的例行调用只使用组摘要，失败或未完成的调用在所属组内呈现。需要排查时，可在精确 `taskId + runId + toolId` 的 Tool 行下方独立展开详情，详情随该 Run 的 Tool 页重读原位更新。已验证的 Write/Edit 路径入口复用文件审查。Renderer 不从 Tool 内容推断 Agent 发言、File Changes 或 Output。详情只呈现未在行内表达且具有诊断价值的证据。Host 为内置 Tool 投影稳定的可读参数与结果，Renderer 不解析 provider 私有文本；未知或动态 Tool 才使用安全原始 input/result 兜底。成功的 `Write`/`Edit` 通过文件变更入口审查，成功的 `WebSearch` 与 `KillShell` 不建立空 disclosure；任何 Tool 失败都必须保留可读失败原因或安全原始结果。`Read`、`Glob`、`Grep`、`BashOutput` 与 `WebFetch` 使用各自的语义字段和证据内容。每个代码面最大高度为 `min(360px, 45vh)`，超出后内部滚动；代码面使用由 Tool 框架拥有的中性低对比表面、等宽排版和细边界，不复用 Agent 回复代码块的高对比背景；统一不提供专用复制动作，用户仍可使用平台原生文本选择与复制。该规则不影响 Agent 回复、文件预览或其他内容界面的代码面与复制策略。Host 提供可读 Bash 字段时，详情只呈现 command、exit status、非空 stdout/stderr 与不完整捕获说明，不重复已经解释的原始 input/result。只有部分 Bash 字段无法解释时，未解释的安全原始字段才进入第二层“未解析数据” disclosure；全部无法解释时直接说明并呈现安全原始字段。空 stdout/stderr 不占位；Renderer 仍不得从空输出推断目录为空或任务完成。

信息按事实的生命周期放置：

- Run 的 input/output/cache read/cache creation 统计不进入对话、任务信息或右栏，也不保留空 disclosure、隐藏组件或兼容入口；Host/Bridge 的统计、持久化和数据合同不变。不合并为 Task 用量，也不推算总运行耗时；
- Composer 仅在当前 attached Conversation 有 Host pressure 观测时显示对应 warning/critical 的可读提醒；只有用户打开后才展示最近观测说明和 current/auto-compact/blocking token 数。没有 pressure 时整块隐藏，即使存在 lastAutoCompact 历史也不创建入口；不展示压缩前后 token、dropped/kept、伪百分比、连续实时用量、raw source Run identity 或跨 attachment 历史。Host 清除 pressure 后提醒与已展开详情同步卸载，不由 Renderer 计时或历史推断恢复；
- Task 标题附近的“任务信息”使用独立 info 图标，仅在用户打开后展示已绑定的 Manual 工作目录名称、实际执行模型、固定 permission profile（受 capability gate 控制）与创建时 MCP 三态。工作目录行仅在目录名称可公开时显示，并提供打开目录的图标按钮。按钮复用项目菜单的打开资格与失败反馈，长名称可以换行。模型取当前 Run 的冻结 execution；没有当前 Run 时取最近一轮 Run，并标明“最近一轮模型”；没有 Run 时不展示执行模型，不用 Composer 选择或 global default 伪造执行事实。MCP 不是实时连接状态，不暗示可热附加。用户指令同样跟随当前轮或最近一轮 Run，分两行显示：“全局指令”给出已使用（截断时注明截断到 32 KiB）、未设置、文件为空、读取失败及原因、被拒绝、本轮未能更新（沿用之前装入的版本，或这一轮没有带上这份指令）或没有用户主目录；“项目指令”先给出这一轮实际打开的工作目录根部 `AGENTS.md` 的路径，再给出同一套状态，Automatic 工作目录不显示这一行。该 Run 没有指令记录（当前 Host 进程之前的历史）时两行都不显示，不按当前文件或设置补写。不增加通用设置页或第二个概览；
- pendingUi 派生“需要处理”定位入口，不存已读或自动展开记忆；只有原始主区审批提供操作按钮。用户点击定位时，overlay 先关闭再滚动/聚焦原请求；停靠面板保持。新请求自身不触发滚动、焦点移动或面板开合，全宽覆盖时定位入口仍可达。

右栏显隐不属于内容目标。内容是当前 Task 内的对象标签会话：可以同时保留多个精确文件预览，File Changes Review 最多保留一个；未打开对象时呈现通用空态。文件预览从对话内联引用或工作区文件树进入，工作过程不重复文件入口；记录审查保留所属 Run 的入口；文件树只按用户展开读取当前目录，不递归扫描、不自动读取正文。Review 是按文件首次出现顺序纵向展开的连续差异文档，同一 `displayPath` 的稳定顺序记录汇入一个文件区块；Review 不建立记录列表、单条详情页、返回层级或旧概览兼容开关。

Review 的文件区块只在 Host 确认可登记时提供「加入交付成果」。在原区块反馈结果，提交期间停用按钮。

每个顶层标签代表一个具体对象，不代表“预览/审查”功能模式。对话文件标签以精确 `taskId + runId + referenceId` 去重，工作区文件标签以 `taskId + workspaceId + workspaceEpoch + relativePath` 去重，不伪造 Run 或引用身份；标题和 `displayPath` 只用于呈现，不能推断对象相同。Review 标签在当前 Task 内是 singleton：重开同一 Run 只激活已有标签，打开另一有效 Run 时在原位置原子替换其目标；验证失败不得先清空既有 Review。标签按首次创建顺序保持稳定，重新激活不重排；关闭活动标签后优先选择其右邻，否则选择左邻，用户关闭最后一个标签时同步隐藏右栏并把焦点返回该标签的真实 opener，opener 失效时回到稳定的 Task Panel 开关。对象因 Task 切换或身份失效而被清空时不自动改变右栏显隐。

隐藏右栏只改变布局显隐，保留当前 Task 会话内的标签、已读取内容、活动标签和各标签视图状态；关闭单个标签才释放对应正文并使未完成请求 stale。切换 Task、删除当前 Task、离开可承载 Task 内容的页面或连接身份整体失效时清空全部对象内容，但保留用户选择的右栏显隐与宽度；无 Task 时呈现空态。普通 Run 开始、终态和 Snapshot revision 不关闭仍有效的对象。Review 中单条记录失效只移除该记录及正文；所属 Run 或全部记录失效只关闭 Review 标签，不连带清除文件标签；文件引用失效也只关闭对应文件标签。

身份有效性必须在渲染前判定，不能仅依赖 effect 清理。文件读取与 diff 请求继续使用精确身份和每对象独立的递增 request generation；标签关闭、Review 目标替换、Task 切换与目标失效后，晚到成功或失败都不能覆盖新内容。只挂载活动标签的正文，非活动标签保留会话内资源和视图状态但不得保留隐藏 DOM 或进入辅助技术树；不声称已取消 Host IO。显式刷新重新请求，激活已有成功文件标签不得无故重读。

保留右栏宽度偏好及第 4 节的停靠/覆盖规则。有对象标签时，面板头部提供单行对象标签条、活动对象动作和文件树入口，不再重复提供隐藏整个侧栏的 X；顶部侧栏图标统一控制显隐，标签自身的 X 只关闭该标签。未打开对象的空栏仍保留顶部文件树开关和可访问名称，不显示通用容器标题、空标签条、活动对象动作或重复隐藏按钮；右栏显隐由命令栏常驻开关控制。每个标签记录最近一次真实 opener；从面板隐藏时焦点返回活动标签 opener，opener 已消失或 disabled 时回到稳定的 Task Panel 开关，从全局开关隐藏则焦点留在该开关。文件标签与文件树里的文件带[文件菜单](#124-文件菜单)，Review 与成果标签、目录没有。标签使用标准 tablist/tab/tabpanel 语义和手动键盘激活，嵌套 menu/dialog/popover 优先处理 Escape，面板尊重 defaultPrevented。隐藏右栏不改变 Task、审批或运行状态。

右栏顶部标签和面板操作共用一行，下方以左右分区容纳活动内容和工作区文件树区域；文件树位于内容右侧，不插入标签与正文之间。两区滚动互不带动，文件树收起后内容占满可用宽度；窄栏仍保持左右关系，不改为上下堆叠，也不引起工作区横向溢出。文件树默认收起，预览独占内容区，用户需要浏览目录时手动展开；尚未接入项目识别时不根据路径、文件类型或回复推断 Git 项目并自动展开。顶部图标开关具备完整 accessible name、显隐 tooltip、aria-expanded、可见键盘焦点及 Enter/Space 操作，空栏也可切换。文件树显隐为窗口会话内的应用布局选择，隐藏或重开右栏、切换 Task 和进入设置均保留，不影响对象标签或正文状态；应用重启恢复默认。“工作区文件”区只浏览当前 Task 已授权 Workspace；展开文件树才读取根目录，子目录按展开请求，目录优先并按名称排序，文件名使用单行省略与完整路径提示。树使用 tree/treeitem/group 语义，方向键、Home/End 导航，Enter/Space 展开目录或打开文件，明确标记选中文件。刷新由用户触发并清空目录缓存及展开状态；不使用 watcher 或后台递归扫描。目录 loading、缺失、受限、失败、结果截断及脱敏分别如实反馈，失败可显式重试；无可浏览条目只表示本次允许显示的集合为空。窗口会话内目录缓存有界，达到上限须提示刷新后浏览其他目录。隐藏右栏或文件树保留当前 Task 的目录状态，切换 Task、Workspace identity/epoch、安全代次、连接身份或授权失效时在渲染前清除旧树并丢弃迟到响应。没有可用 Task/Workspace 时显示明确空态。

文件树左缘提供可聚焦的纵向分隔条，支持指针拖动、左右方向键调宽，以及 Home/End 到达当前最小/最大宽度。宽度受右栏可用空间约束，为预览保留空间；窄栏自动收缩，空间恢复时恢复本次挂载期间的用户选择，收起再展开不重置宽度。展开和收起使用短促的侧向滑动及淡入淡出，拖动时立即跟随指针，减少动效偏好下直接切换；收起内容退出键盘导航与辅助技术树。目录使用随展开状态变化的文件夹图标，文件树和文件标签复用按扩展名选择的类型图标与语义色，未知类型使用通用文件图标；图标只作装饰，不影响 Host 的授权、分类或预览资格。

Plan、typed Outputs 与尚未开放的能力不渲染空壳或占位符。

## 12. 文件预览、文件变更与结果文件

### 12.1 文件预览

> Capability：**当前**。可预览目标来自 AgentCore `tool_result.file_refs` 或 Agent 验证的 Host 生成媒体保存凭据，并由 Product 持久化为结构化文件引用；对话引用预览是按需读取当前文件内容的只读能力。工作区文件树与对话中未匹配引用的显式本地 Markdown 链接另以当前 Task + Workspace id/epoch + 相对路径经 Host 授权打开文件，复用相同的正文、图片、容量与失败呈现；不要求 Run 或已有引用，也不因此新增 File Changes 或 Output。

- Host 来源标记的生成图片按 §7.2 展示锚点作为所属 Run 的 Assistant 内容展示紧凑缩略图，横图限制宽度、竖图限制高度，窄窗随正文收缩，完整保留画面比例；图片本身是键盘可达的预览入口，点击激活现有右侧文件标签；图片下方不重复展示路径或“打开预览”文字栏，完整 accessible name 仍标识目标文件，文件操作在图片的[文件菜单](#124-文件菜单)里。可信图片在接近可见区域时读取。加载、失败和显式重试原位呈现；引用/Task/连接失效后不显示旧图或接受迟到响应。超出预览上限、动图或内容不是图片时，原位改为文件卡片，不再尝试内联。成果图片的呈现相同，并用 Host 给出的宽高预留位置，加载时不移动正文。历史记录缺少来源标记时不猜测，不把普通工具 JSON、文件后缀或 provisional Markdown 转成自动加载图片；
- Host 来源标记的生成视频复用生成图片的 Assistant 展示锚点和可见区域加载规则。图片和视频左对齐正文。视频保留适合播放的宽度，窄窗中随正文可用宽度缩放。视频直接显示首帧与原生播放控件，由用户发起播放。播放器周围无路径、标题或文件操作按钮，文件操作在视频的[文件菜单](#124-文件菜单)里；「执行详情」不提供文件操作。内容不是可内联的视频时原位改为文件卡片；系统不能播放其编码时保留播放失败说明，菜单仍可用。成果视频的呈现相同。离开保留区域、切换 Task 或引用失效时暂停并释放。
- 主要入口位于所属 Run 的已闭合 commentary 与 final/partial 回复中：普通文字中的完整文件名、行内代码和显式 Markdown 文件链接能匹配本 Run 结构化引用时呈现为可点击内联入口；显式 Markdown 文件链接未匹配时按下述工作区链接处理，普通文字与行内代码仍只匹配引用。保持原文字与正文行高，使用链接色、下划线、完整 accessible name 和可见键盘焦点；点击直接在右栏预览，不要求展开工作过程。provisional 虽按 Markdown 排版但保持惰性交互，不执行引用识别；代码块、图片说明和外部链接不做文件识别，也不把未知文件文本伪装成可打开入口；
- 可点击的入口同时带该文件的[文件菜单](#124-文件菜单)，用点击时的同一身份。匹配只使用 Host `displayPath`、其显式相对写法及无歧义文件名，区分大小写，不查询文件系统、不从 Tool 参数拼装 authority。同一路径的重复引用为正文入口选择最后一条有序引用以读取当前内容，不宣称它是该句的历史版本或新文件身份；不同目录的同名文件不得仅按文件名选中，未匹配的本地 Markdown 路径不作为网页导航。引用晚到或失效随 Snapshot 更新可点击状态，不触发自动读取；
- 未匹配引用的显式本地 Markdown 链接（相对路径、`<…>` 包裹路径、绝对路径或本机 `file:` URL）按 URL 语义换算为 Workspace 相对路径：相对路径以 Workspace 根为基准，绝对路径须位于 Host 发布且未脱敏的 Workspace 根内，忽略 query/fragment，并按 Host 工作区路径规则预先拒绝越界和不支持的写法；可换算且当前 Task Workspace 可浏览时，呈现与引用相同的内联入口，点击在右栏打开或激活工作区文件标签。换算不查询文件系统、不建立 Run 引用事实；换算后的路径按上述规则匹配本 Run 引用 `displayPath` 时仍用该引用身份，文件缺失或受限由标签如实呈现。工作区授权与可用状态随 Snapshot 更新入口；
- 无法打开的本地链接不静默降为普通文字：保留原文字，以次要文字色和点状下划线表示不可执行，可键盘聚焦但不响应激活；悬停或聚焦时以产品 tooltip 显示“无法打开：不在当前工作区内 / 当前工作区不可用 / 不支持的文件路径”及原链接目标，辅助技术以 disabled link 和相同描述朗读；
- 工作过程不提供 fileRefs 预览入口，只允许在 Tool 单行摘要缺少 description/progress 时显示只读 `displayPath`，也不把引用聚合到回复 footer 或右栏列表；正文内联入口按精确引用身份（工作区链接按工作区文件身份）在 Task Panel 打开或激活对应对象标签，对象标签只显示用户已经显式打开的文件；侧栏文件树由 §11 定义，不作为全部引用选择器；
- 文件预览使用 Task Panel 顶部对象标签表达当前路径，活动标签右侧只提供刷新和标签关闭/面板隐藏动作，正文不追加资源副标题、状态标签、常驻说明或信息入口。`.md`、`.markdown`（后缀不区分大小写）默认安全渲染文档，支持标题、列表、表格、引用与代码块，并在正文上方提供更弱层级的“预览 / 源码”切换；切换只使用已读取正文、不重新请求文件。刷新保持当前模式，切换标签后恢复各文件自己的模式和滚动位置，关闭后重开恢复默认模式；非活动视图不保留隐藏正文；
- Markdown 复用安全 Markdown 呈现边界，不执行内嵌 HTML 或脚本；图片只显示替代文字，不请求本地或远程资源；相对资源链接不作为应用导航，只有 HTTP(S) 链接可按主阅读流相同的 Host handoff 与就地失败反馈打开，不接受 `mailto` 或新增资源读取、网络权限。文档主体纵向滚动，宽表格与代码块各自横向滚动；
- 静态 PNG、JPEG 与静态 WebP 文件在同一预览标签中显示 Host 交付的完整原图，实际 WebView 解码完成前保持 loading，完成后按解码尺寸保持比例并使用容器内可用空间，不显示源码模式或原始 Base64。点击已显示的图片或按 Enter、空格可在当前窗口的灯箱中放大查看，复用标签已读取的原图。关闭灯箱保留当前预览，并将焦点交回图片。APNG/动画 WebP、单图超限和窗口累计容量不足分别解释原因，不静默缩图；容量不足允许用户关闭现有预览后重试。内联图片离开保留区域释放资源，重新接近时按需读取；
- 普通文本、代码文件及其他已支持的文本格式显示中性等宽源码，保留空白并允许自身横向滚动，不增加模式切换。源码左侧显示从 1 开始的单列行号；行号与正文共用滚动容器，横向滚动时固定在左侧，不进入文本选择、复制内容或辅助技术朗读，只编号当前实际显示的文件前缀且不推断截断后的未读取行数。已识别且处于 Renderer 高亮预算内的代码文件自动渐进增强为主题适配的语法颜色，Markdown 的“源码”模式同样适用；未知格式、超出预算、模块加载失败、grammar 异常或高亮结果校验失败时静默保留完整纯文本，不自动猜测语言、不增加状态、重试、开关或语言选择。SVG、XML 与 HTML 始终显示惰性源码。文件预览不做 diff、range 高亮、自动刷新或文件 watcher；
- UI-only `loading` 不进入 Host wire；稳定呈现状态为 `ready | missing | restricted | unsupported | changing | error`，传输的 `busy` 有界重新排队并保持 loading，安全代次重试规则由 [Renderer Bridge 合同](renderer-bridge-contract.md#file-preview-command) 定义。`changing`、`error` 与累计容量不足可以显式重试，其他非 ready 状态只解释原因且正文必须为空；`truncated` 和 `redacted` 以文字说明，不只依赖颜色；
- Renderer 为每个文件标签独立维护 request generation。首次打开和刷新推进该标签 generation；关闭标签、切换 Task、reference 从新 snapshot 消失或该标签后续请求开始后，旧 Promise 即使完成也不得覆盖当前内容。切换到其他标签只卸载当前文件 DOM，不清除仍打开标签的已读取 bytes；重新激活 ready 标签不请求，关闭后显式重开才重新请求；
- 对话引用预览只陈述“这个 Run 引用了哪个文件，以及它现在可读取的内容”；工作区预览只陈述当前授权工作区内该路径的本次读取结果，不建立 Run 引用事实。Renderer 不从 reference kind、Tool 名称、Assistant 文本、Bash 输出或文件后缀推断 create/modify/delete、Output、citation 或 Run 时版本。

### 12.2 Files changed 与 Outputs

> Capability：File Changes 与可信文件交付记录 **当前**；其余 typed Output 形式尚未开放。File Changes 只消费 AgentCore typed `file_changes` observation，不能从 Tool 文本、Bash 输出、Git、文件后缀或 File Preview reference 推断。它是已记录副作用的审查视图，不承诺 Workspace 当前净状态。

- 每个 Run 将实际变更记录入口收在本轮答案上方既有的「已完成」过程折叠内，没有过程但存在变更时也只显示一个折叠入口，名称为「本次改动」，不在正文或成果文件旁重复显示。至少一条记录时，整行使用一个原生按钮，只显示低饱和品牌紫 diff 图标、中性灰“本次改动 · 唯一文件数”和“审查更改”动作；不使用卡片、图标底板、过程竖线或第二行状态，也不暴露内部修改记录次数。零条记录时，文件更改区块不占位；
- “审查更改”在既有右侧 Task Panel 打开为 singleton 对象标签，不建立独立 route 或占用整个工作区。Review 绑定一个明确 Task + Run，标签使用“审查更改”，活动正文立即进入按文件首次出现顺序排列的连续差异文档；不重复显示类型、标题或常规说明区。Run 级入口打开即请求并展示首个文件的首条 diff；Edit/Write 的已验证路径入口则展开、滚动并聚焦对应文件头，优先请求该文件的首条 diff。同文件后续记录在该文件区块接近可见区域时按稳定 `order` 逐条接入，后续文件纵向衔接，不经过列表页、单条详情页或返回动作。打开时显式展开右栏；切换其他标签保留已读 diff、折叠与滚动状态，关闭 Review 标签才释放这些内容；
- 每个文件使用一个克制文件头区分身份和边界：文件名前以 Git 惯例的 `A/M/D/R` 等宽字母和对应语义色表示聚合后的 created/modified/deleted/moved，不再重复状态文字；partial 是正交的异常事实，只在文件名后显示 warning 图标，并以“更改可能未完整应用”的可访问说明解释。文件头继续显示完整可取得的 `displayPath`、moved 的 `from → to` 与增删摘要，不显示同路径记录序号。文件默认展开，整个文件头是带 `aria-expanded` 的原生按钮，点击、Enter 或 Space 只折叠/展开所属文件的 diff、加载状态和错误说明，文件身份及增删摘要保持可见；折叠状态只属于当前挂载的 Review，不持久化，也不触发尚未开始的按需读取。ready 后可从已经汇入该文件区块的 recorded diff 派生增删行数，但不得据此宣称 Workspace、Git 或 Run 的当前净变化。区块使用分隔线形成连续文档，不包装成可导航卡片；底层多条记录、稳定顺序、独立读取失败与 stale identity 不得因呈现聚合而丢失。停靠、左栏互斥和窄窗全宽 overlay 仅沿用 Task Panel 的统一响应式规则；
- diff 只通过 `metawork.files.diff` 读取 Product 已记录的 credential-safe unified diff。首条立即读取；其余区块仅在进入或接近 Review 可见区域时各自按需读取，不因打开而批量预取。已读取正文只在当前 Task 的 Review 标签内并存，不形成跨 Task、跨关闭或持久化的 Renderer cache。每条请求绑定精确 `taskId + runId + changeId + request generation`；关闭 Review 标签、替换其 Run、切换 Task、目标 Run/记录消失或同记录后续请求开始，都必须使对应旧 Promise stale，不能覆盖其他记录或新 Review；
- ready diff 使用等宽 unified-diff 视图，显示新旧双行号与整行增删背景；Renderer 使用 hunk header 计算行号和可证明的未修改行缺口，但不重复显示原始 `@@ … @@` 文本。长行在正文区域横向滚动，路径可截断但必须能取得完整值。malformed 或未识别行安全降级为原文，不执行正文或依赖颜色表达唯一语义；
- 单条记录的 `diffComplete=false`、redacted、not recorded、capacity、missing 与 corrupt 都显示明确说明；ready artifact 不提供刷新，只有瞬时 capacity 或普通请求失败提供重试。第一版不合并为累计或 Git 净 diff，不汇总可能失真的 Run 级增删行数，不扫描 Workspace，不重读当前文件，也不提供语法 token 高亮、Accept/Reject、revert、stage 或 Output 标记；
- `Outputs` 展示本轮作为结果交给用户、需要打开才能用上的文件：由 Agent 交付或用户从文件更改中加入，Host 记录交付时的身份；呈现不表示文件内容经过检查。登记或观测到内容变化的轮次在回复里呈现对应成果，规则见[回复里的文件](#123-回复里的文件)。成果卡片或媒体下方以轻量文字「查看全部成果（数量）」打开当前 Task 的成果列表，文件本身仍可直接操作。顶部侧栏图标仅控制右栏显隐。右栏每项显示类型图标与单行文件名，长文件名截断时保留扩展名。悬停提示与辅助说明提供完整相对路径及交付时大小或更新状态；脱敏项隐藏名称、位置和操作。单击可预览的行进入右栏文件预览。右键、菜单键、Shift+F10 或行末的更多按钮打开同一文件菜单；更多按钮在鼠标悬停、键盘聚焦或触屏时显示。成果菜单另提供“检查文件”，HTML 可在浏览器中打开并在当前工作区可预览时查看源码。选择文件操作后，Host 按该命令复核目标。操作期间可从同一菜单取消，取消以 Host 实际终态为准。主动检查在文件行下显示检查结果，一致性仅代表检查时刻。定位结果只说明系统已接收请求；断连禁用操作，换 Task、失效或卸载取消在途请求并丢弃旧响应。另存只在系统对话框选择目标，不在 Renderer 编辑或显示目标路径；对话框允许正常停留，取消或关闭由系统交互完成。成功和取消按文件菜单规则静默处理，目标已变化、失败或清理未完成时显示具体原因；发布提交点之后取消被拒绝时继续呈现实际结果。未取得保存终态的 transport 失败只能显示结果未确认并提示检查所选位置，不能断言目标未变化或操作已取消，也不自动重试。在对话中引用须先由 Host 核对文件当前可达，再在同一 Task 的 Composer 加入与“添加文件”一致的附件卡片并聚焦输入。已有文字、Skill 选择和附件保留，由用户手动发送。冲突、容量不足和陈旧 audience 在操作所在位置解释，切换 Task 或断连后的旧结果不得填入新输入框。链接与结构化成果尚未开放。

### 12.3 回复里的文件

> Capability：**当前**。成果来自 Host 登记，类别、大小和能否预览由 Host 按文件当前内容给出；Renderer 不按文件名或扩展名归类。

- 位置：完成后，本轮最终回复下方先呈现生成媒体，再呈现未重复展示的成果文件。没有正文时直接呈现成果。运行中，成果块排在阅读流末尾。成果列表入口紧随本轮最后一张文件卡片或媒体，以轻量文字「查看全部成果（数量）」显示并排在复制、时间、模型之前。成果块内依次为图片、视频、文件，同类内保持 Host 给出的顺序，标题、边框和操作区省略；
- 去重：本条回复已经显示的生成图片或视频不再重复呈现，按 Host `displayPath` 精确比较，只看本条回复实际排进阅读流的条目。正文里的文字链接只是提及，不算显示；路径脱敏的成果不参与比较；
- 归类：接近可见区域后依次向 Host 取得每个文件的当前描述，全部有结果后一次排好；之前显示等高、不可聚焦的骨架，只有文件名。离开再回来会重新取得，旧排布保留到新结果到达，不加 watcher；
- 图片与视频的呈现遵守 §12.1，不显示大小和更新标记。图片用描述给出的宽高预留位置；
- 生成文件卡片：使用略带灰的偏白底色（8%次要文字色与92%白色混合），悬停轻微加深至12%、12 px 圆角、至少64 px高度，占满正文宽度。左侧40 px透明图标区域内放28 px类型图标，不另铺对比底色，右侧两行：文件名16 px、400常规字重，大小12 px弱化；可打开时最右侧显示低强调箭头，不可打开时不显示，本轮观测到更新时大小后加「本轮期间文件已更新」。不显示路径、“已交付”或按钮。图标按扩展名选择形状和颜色，只是装饰，与归类、预览和打开无关；
- 能在右栏预览的卡片是原生按钮，点击在右栏打开预览，名称以「预览」开头；Host 判定不能预览的，或工作区当前不可浏览时，卡片不是按钮、不响应激活，也不产生请求，但仍可聚焦并打开文件菜单。重新取得描述后两种形态互换时，焦点留在该卡片上；
- 描述失败时仍显示卡片，大小的位置写明「文件已不可用」「当前无法访问此文件」「文件正在变化」或「暂时无法读取此文件」，不可点击，菜单项全部置灰；
- 路径脱敏的成果显示「文件路径已隐藏」，没有菜单，不可点击。

同一路径再次登记仍是同一项成果，不构造版本控制。

### 12.4 文件菜单

> Capability：**当前**。回复里的图片、视频、文件卡片和正文文件链接，右栏成果列表、文件树里的文件、文件预览标签和预览中的图片共用一份菜单：在默认应用打开、打开文件夹、在对话中引用、复制路径、另存为。通用操作的顺序一致，成果列表按 §12.2 追加交付检查与 HTML 源码入口；不能用的置灰，不隐藏。显示出来的图片（回复里和右栏预览正文里）菜单最上面多一项「复制图片」，其余位置手里没有图片内容，不提供。

没有文件菜单的位置：文件树里的目录、预览的文本与 Markdown 正文（右键留给文本选择，从文件标签进入菜单）、文件更改入口与审查、执行详情、附件、审批卡里的路径，以及无法打开的链接和网页链接。

- 打开方式：鼠标右键或 macOS Ctrl+单击，菜单左上角对齐鼠标，不激活该元素，也不切换文件；菜单键或 Shift+F10，以当前元素定位并聚焦首个可用项。文件树的方向键规则不变。Esc 关闭后焦点返回触发元素，元素已不在时回到它所在的区域。入口以 `aria-keyshortcuts` 标明，不把以预览为主动作的按钮标成菜单按钮；
- 置灰只看界面已知的事实，弹出菜单前不向 Host 发任何请求：断连、该文件有操作在进行、文件缺失或不可访问时全部置灰；成果没有 Host 给出的打开方式时「在默认应用打开」置灰；当前任务不能接收输入或附件能力未开启时「在对话中引用」置灰。界面不知道能否打开的文件不预先置灰，由 Host 在执行时判定；Host 不打开的类型显示“这种类型的文件不能在默认应用打开，请用‘打开文件夹’。”；
- 文件菜单在后台校验并执行。常规操作在进行中、成功及用户取消时保持对话和面板布局稳定。操作只锁住它所针对的那个文件，同一区域里其他文件的菜单照常可用；操作未结束时，再次打开该文件的菜单可以取消。成果的“检查文件”可能要等一阵，进行中在该行下方显示“正在校验文件…”和取消按钮。收到失败或另存结果未确认时，在操作所在区域显示一行具体说明并以 role="status" 播报。下次操作或切换右栏内容清除旧说明。换 Task、断连、卸载或目标变化时撤销在途请求并丢弃迟到结果。
- 复制图片把已显示的图片以原始分辨率、PNG 格式写入剪贴板，方向按显示的样子，不带原件元数据。图片还没解码完成或没有显示出来时置灰，运行环境不支持写 PNG 时没有这一项。解码、转码或写入失败显示“复制失败，请重试。”，复制途中安全代次变化时不写入并提示重新检查；
- 复制路径由 Host 把已复核文件的完整路径写入系统剪贴板，路径不经过 Renderer；在默认应用打开只对 Host 名单内的类型，HTML 交给默认浏览器；
- 另存为和引用复用右栏成果列表的文件处理规则（§12.2），菜单反馈由本节定义。

### 12.5 结果完成态

一次执行完成时，中间区域提供简洁交付摘要：

- 完成了什么；
- 处理数量和关键指标；
- 异常、警告或需要复核的内容；
- 结果文件；
- 建议的后续动作。

未来 typed Output 进入 Task Panel 时同步更新，但不重复整段完成说明。

## 13. 搜索、历史与后台任务

> Capability：**目标**。全局搜索、持久历史与后台通知需要对应 产品历史存储和搜索索引 和平台通知能力；当前实现只保留信息边界，不提前显示假入口。

### 13.1 搜索

标题栏提供全局搜索，默认搜索：

- Task 标题；
- 用户指令与 Agent 完成消息；
- Output 文件名。

Workspace 只作为 Task 与 New task 的路径上下文，不生成独立搜索结果；搜索命中 Task 时可以显示其安全路径说明，但不能把 Workspace 结果伪装成隐式 New task 动作。

搜索期间呈现进行中状态。当前页没有可打开的命中且仍有游标时继续查询，扫描完成后才显示无结果。命中页提供键盘可达的继续搜索和返回第一页；操作使当前按钮失效时，焦点回到输入框。切换查询后旧结果立即隐藏；安全失效清除旧页，历史变化使游标过期时重新查询，不累计全量搜索语料。查询、结果摘要与续读边界由 [Renderer Bridge 合同](renderer-bridge-contract.md) 唯一定义。

打开弹层时聚焦搜索输入框。方向键切换活动结果并使其进入可视范围，Enter 打开活动结果，输入法组合键保留原生行为。关闭按钮、Escape 或遮罩取消搜索后恢复原焦点，原控件不可用时回到标题栏搜索入口。结果通过当前 Task 导航资格校验后才关闭弹层，焦点交给打开的 Task；目标失效时保留查询和弹层。

工具原始日志和 stdout/stderr 不进入全局搜索。用户只能在已经打开的工具详情中搜索当前已加载内容；当前不提供 `Detailed/Advanced` 全局搜索模式。

### 13.2 后台通知

只为需要行动或阶段性结果发送系统通知：

- Task 需要用户处理；
- Task 完成；
- Task 失败或中断。

不为每次工具调用和文本增量发送通知。同一待处理请求只通知一次；点击通知打开对应 Task 和请求卡片。

系统通知默认只显示 Task 标题和状态，不包含命令、路径、用户内容、Agent 输出或审批 payload；设置中允许进一步隐藏 Task 标题。锁屏可见内容遵循操作系统通知隐私设置。

## 14. 首次启动与设置

> Capability：**混合**。当前 Renderer 合同已提供持续可达的主界面、长期 Settings overlay、Models 管理与独立的 Composer 选模；恢复与 execution rebind 按其独立合同验收。

### 14.1 首次启动

首次启动不设置独立登录页面。Renderer 直接挂载主界面；可信根 Snapshot 到达前全部 mutation 保持关闭，确认根连接失败后使用独立连接恢复表面，只表达连接事实、重试和安全诊断，不显示任何登录文案。

Account 状态在主界面的账号入口、Account 设置及新任务输入区中表达，开始弹层只提供统一登录入口：动作只按 Host 的 `actions` 提供，为假的不显示：“立即重试”（`retry`）、登录或“重新登录”（`login`）、“再清一次”（`clear`）、取消（`cancel`）与退出登录（`logout`）。`checking` 没有错误时显示检查状态，带错误时显示“暂时无法确认登录状态”，再试在途时“立即重试”不出现、文字不变；`signed_out` 提供统一登录动作，读不到凭据库时还有“立即重试”，退出没删干净时有“再清一次”；`authorizing` 显示等待；`authenticated` 显示已验证 identity，续期失败后等着重试时有“重试登录刷新”。Account 状态不得自动打开设置、替换主界面、隐藏 durable Task，或重新解释 Product Control 发布的 New task admission。OAuth 成功后由 Host 把 Account 授权交给独立 Models continuation 加载目录；目录完成不自动选择模型，也不覆盖起始偏好或 Task 意图。任何 live Task 始终可查看和停止。

新任务的首次模型准备引导使用紧凑的“开始使用 MetaWork”弹层，主动作“登录 Metask”、次动作“配置自己的模型”，并提供“暂时跳过”。次动作与 Models 页的自定义模型管理复用同一运行时能力 gate，能力未开放时隐藏并使用仅登录的说明；弹层不承载 credential 表单，不承诺模型安装或下载。

自动展示须在可信 Snapshot 与正常连接建立后，仅在新任务工作面、Account 已确认 signed_out、没有可用模型或更具体的配置恢复问题时发生。检查、授权、目录加载、执行配置替换、存储恢复、账号错误、已有自定义配置待修复和显式草稿选择失效优先呈现自己的状态。历史、执行中的 Task、设置、搜索、其他模态界面和正在输入的草稿不被首次引导打断。

本机轻量 UI 偏好记住引导已处理，不保存账号、模型或 credential：用户选择任一入口、跳过或关闭后记为已处理；首次确认已有可用模型也视为已处理。记录跨 reload/重启保留，不随退出登录或模型失效重置；存储失败不阻止使用，当前 Renderer 会话仍抑制重复自动展示。关闭按钮、Esc 和遮罩关闭等同跳过。输入区“开始使用”可主动重新打开弹层。

点击登录后关闭开始弹层并调用既有 beginLogin；输入区显示“请在浏览器中完成登录”，取消只在 Host `actions.cancel` 为真时提供。点击配置后关闭弹层并打开 Models 的自定义模型分组，通过“添加模型”同时准备连接与模型，添加和测试在 Models 完成，选择在任务输入区完成；不复制配置向导、不自动设置默认值、不因后台配置成功强制关闭设置。两条路径均保留原草稿、Workspace 与审批模式，不自动创建 Task 或发送。

跳过后输入框继续可编辑，模型尚未配置时显示“登录或配置模型后即可发送”及“开始使用”；已有模型事实仍保留。Metask 所选模型需要授权时直接提供登录，自己的模型配置入口开放时同时提供“其他方式”重开开始弹层，其他来源已有可用模型不应自动关闭用户主动打开的选择面；已有候选但缺少选择时直接打开输入区模型列表；目录失败或无模型时提供重试；自定义服务缺少凭据或被禁用时进入 Models 的自定义模型分组，服务已保存但模型尚未就绪时进入 Models 添加或测试；所选自定义模型因模型存储异常不可用时进入 Models；模型存储不可读期间，输入区在主要模型提示之外另显示一句不挡发送的说明“自定义模型配置无法读取，自定义模型暂不可用；Metask 模型照常可用。”，Metask 模型照常可选、可发送；实际credential清洗所需的定时任务存储不可用时说明对应操作原因，并仅在管理或恢复能力开放时进入定时任务页；本机资源不足如实说明，不提供无效的模型设置恢复承诺。检查、加载与准备状态不提供伪恢复动作；没能确认登录时输入区说明并提供“立即重试”，Host 的 `actions.retry` 为假时不可用；Host 说明 Metask 连接挡住新任务时，选中 Metask 模型的草稿不可发送，输入区说明正在连接或暂时连不上，不提供动作，定时任务新选 Metask 模型时用同一句话说明并不可保存；输入区只显示一份主要模型提示，模型恢复后移除，其他发送条件保持独立。按钮和 Enter 保持发送语义，不隐式改为登录或配置。

弹层复用 Foundation Dialog，具备可见标题、描述、焦点限制、关闭及焦点返回；初始焦点落在登录主动作，手动关闭回到原触发位置，自动展示关闭回到 Composer。跳往设置时焦点交给设置页。窄窗正文和动作可换行，不截断阻塞原因。

### 14.2 设置结构

```text
General
└── Language

Account
├── Account information（authenticated identity and balance; sign-in state when unauthenticated）
├── Account usage（daily Token history and recorded cost）
├── Refresh account usage
├── Sign in
└── Sign out

Models
└── Custom models（capability-gated）
    ├── Model list（test / edit / remove）
    └── Add model dialog（vendor preset / custom service）

Global instructions
└── ~/.metawork/AGENTS.md（path / editor / save）

Working directories
├── Choose / Reauthorize directory
└── Revoke authorization

Archived tasks
├── Search by task name
└── View history / Change project / Restore / Delete

About

```

设置是覆盖整个 主界面内容区的正式全局 surface，不用狭窄 popover 承载目录选择、错误恢复和危险退出。它保留窗口壳层，底层内容继续挂载但不可操作；进入后不重复显示或操作 Task 左栏，也不改变离开前的 Task、草稿、滚动和焦点状态。窗口标题栏保持一致，页面内 `返回主界面` 是返回入口；左下角用户菜单只负责打开该 surface 和少量直接动作。

“关于”是设置导航的最后一项，紧随“已归档任务”。右侧内容区采用两行布局：第一行并列显示“当前版本”和随构建注入的版本号，右侧的“检查更新”打开与头像菜单共用的检查结果弹窗；第二行显示“关于 MetaWork”，右侧依次提供“前往官网”、“联系我们”和“反馈建议”，前两个通过系统浏览器打开产品官网首页和联系页，“反馈建议”打开应用内反馈弹窗。第三行是“自动上报运行错误”开关及一句说明。空间不足时按钮可换行。未登录或连接异常时仍可查看当前版本。

“已归档任务”作为独立设置分区，即使为空仍可访问。列表消费 Host task index 的归档记录，按名称搜索、按 recentOrder 倒序，显示名称、独立的项目归属、实际目录说明和更改项目/恢复/删除；不显示推断的归档时间、不提供 Workspace 管理或新的全文索引。无归档时显示一条空状态提示。有归档时在列表上方提供搜索和归档总数，搜索无结果时保留搜索框。加载与失败各自呈现；historyReadOnly 只允许阅读。项目候选共用当前项目入口，入口移除时显示“项目已移除”。恢复/删除中按 Task 禁用动作，失败就地显示和显式重试，不能因目录当前不可执行就丢弃已发布历史。已投影的归档 Task 可在 owning Workspace 不参与活动导航时显式打开只读历史；不因此恢复 Workspace 授权或开放执行。

点击归档历史显式离开设置，复用现有 Task 工作面；返回归档列表保留搜索、滚动和合理焦点。列表恢复留在设置，工作面恢复留在原 Task；恢复不新建 Task、不自动发送、不复活旧完成提醒，继续执行仍受 Host gate。已有搜索命中归档任务应标明归档且不自动恢复。普通设置开关仍保持原工作面与草稿；只有显式查看归档历史才导航 Task。

设置树只列当前阶段已经完整设计并通过 capability gate 的项目。显示密度不作为设置；`Appearance` 只有在第二套主题完成设计、可访问性和平台验收后才能加入，首个浅色版本不显示空入口。

设置树不提供权限分区或权限设置项。New task 只显示 Host 声明的审批模式并记住成功创建 Task 时的选择，既有 Task 的会话模式选择与当前值展示见[审批模式](#102-审批模式)。

安装、更新、重新安装、检查与清理由 Host action facts 决定是否可用，不因 Task 正在运行而整体禁用。移除使用危险动作和确认弹层，默认焦点为取消；说明新 Task 回到基础 Skill，仍被使用的资源待清理，必要时重启完成。清理与移除须提示本机其他 MetaWork 构建可能需要重新安装环境。环境就绪时说明新 Task 使用新资源、既有 Task 在后续新 Run 前自动采用当前 Skill，不宣称正在运行的 Session 已切换。该分组遵循现有设置行、错误、焦点、深浅主题及窄窗规则，不建立插件商店或通用拓展管理页面。

`Models / 模型` 只管理用户自行添加的模型与对应服务配置，不再提供平级 `Providers` 导航。模型服务管理分组只有在 management、API Key 写入系统 credential storage、模型测试和已开放 protocol admission 共同可用时才显示；该组隐藏不影响配置恢复入口。不能显示不可完成的空壳或“能力不可用”配置表单。Host 按当次运行时 capability 决定是否开放，不按 Windows/macOS 平台名建立静态 allowlist；目标平台尚未形成完整验收证据时由验证规范保留风险事实，不把已有运行能力永久屏蔽为产品缺失。

`Global instructions / 全局指令` 是“模型”之后的平级分区，编辑 `~/.metawork/AGENTS.md`，也就是每个 Task 都会带上的全局指令；读取与注入规则见 [产品需求](requirements.md#54-agent-交互)。进入分区才向 Host 读取一次，页面显示 Host 给出的文件路径与说明：冲突时项目指令优先，指令不改变安全、权限和审批规则。文件不存在时编辑框为空，并说明保存时才创建；Renderer 不提交路径，只通过 Host 命令读和存。编辑框下方显示按 UTF-8 计的字节数和 32 KiB 上限，超限时就地说明并禁用保存；没有改动或正在保存时也不能保存。保存成功后以 Host 返回的 revision 为准，并说明之后开始的轮次使用新指令；不做乐观更新。文件在载入后被外部修改时，Host 返回冲突，页面保留草稿并提供“重新载入”（换成外部版本）和“覆盖保存”（确认后按 Host 报告的新 revision 保存），不直接覆盖。文件含 MetaWork 保存的凭据时不显示正文，提示用外部编辑器打开上面的路径修改；文件太大（超过 128 KiB）、不能作为文本读取或没有用户主目录时同样不提供编辑框，只给出路径和原因。保存被拒（超限、无效文本、含凭据）或写入失败时保留草稿并就地说明。

`General / 常规` 中提供一行“Automatic Workspace 位置”，它只设置未来随机子目录的直接上级目录，不关闭随机目录、不改名、不迁移也不删除既有 Workspace。主值始终显示 Host 发布的 effective canonical path；system default 只在路径旁显示为“默认”状态标签，不能用“系统默认位置”等抽象文案替代真实路径。辅助文案明确“仅影响新建任务”；动作为“选择文件夹”与仅在非默认或需要显式恢复时出现的“恢复默认”。Choose 只打开 Host 原生 picker，并在 Host 拥有 canonical path 时以当前路径作为初始目录；没有可信路径时不猜测目录。取消后保持页面和焦点；命令完成前禁用该行动作，成功后等待 canonical Snapshot 刷新，不乐观替换路径。

`path_unavailable`、`persistence_unavailable`、`read_failed`、`corrupt`、`write_failed` 和 `outcome_unknown` 都使用该行下方的局部错误文案，只展示 Host 明确发布的 Choose/Reset/Retry 动作。不可用路径仍显示已保存值，不伪装成系统默认；不可信配置则不显示猜测路径。错误不离开 Settings、不触发 New task、不改变底层 draft；原生 picker 关闭后恢复到发起按钮。

`Account`规则：

- 只显示 Metask identity、授权状态、登录/取消、token refresh恢复、账户用量摘要和退出；不得把 API/model catalog、默认模型、Models错误或连接状态显示成 Account字段；
- authenticated时，“账户信息”组显示已认证用户名与Host生成的邮箱、手机号脱敏提示，不重复显示“Metask 已连接”或成功状态点；邮箱缺失时省略该项。组内放置唯一智能紫主动作“充值”并配外链图标，点击后由Host通过系统浏览器打开固定Metask充值页；按钮可触区域不小于44px，不显示当前 OAuth 合同无法取得的余额。非 authenticated 状态仍显示检查、授权或登录说明及其有效动作。随后在现有设置 group/list语法中增加一个克制的“账户用量”分组，直接显示“Token 使用记录”日历热力图。热力图默认选择范围结束日，以完整日期、总量、输入、输出、缓存创建、缓存读取和已记录费用承担当日明细；组尾显示最近同步时间与唯一刷新动作。必须注明这些数字属于整个 Metask账户，不是 MetaWork单应用统计；金额单位统一为 U；
- 热力图按每日 total Token 使用紫色五级强度呈现，日历语义固定为 `Asia/Shanghai`。宽窗显示最近53个周列，小于620px时显示最近13个周列且不产生水平滚动；每个视图均从周一开始，截至当天，因此当前周尚未发生的日期保持范围外占位。月份标签锚定该月在当前可见范围内首次出现的周列；两个相邻月份的标签锚定同一周列时只显示后一个月份，不移动标签或移除日期格。范围外占位与成功响应中的零使用日必须视觉可区分；颜色不能作为唯一信息，图例必须同时给出“少/多”文本和强度格。焦点日下方持续显示完整日期、总量、输入、输出、缓存创建、缓存读取和已记录费用；鼠标悬停、点击以及键盘方向键移动都能选择日期，并有可见focus样式；
- history 按 unavailable/loading/ready/stale显示。已有值刷新失败时继续显示并标注“可能已过期”，不得清空成0；初次不可用只给局部、可操作说明，不把Account伪装成未登录。只有整个history范围成功且通过严格验证时，范围内缺失日期才显示为0；失败不能生成零值热力图。刷新只由用户点击或authenticated/generation建立后的Host自动同步触发；进入设置、Renderer reload、snapshot update和本地timer都不能触发；
- authenticated 后用量分组直接展示 history，不读取或推断旧 `run_mode`。不得显示当前 OAuth 合同无法取得的余额、今日或累计摘要，也不得显示完整email、account id、标准费用、请求数、RPM/TPM、响应时间、API Key数量、订阅额度、模型分布、按模型趋势、最近请求、任意外部管理链接或其他装饰性图表；固定充值页是账户区唯一允许的外部动作；账户区之外只有 Product 识别为 Metask 余额/额度不足的 Run 失败提示可以复用同一充值命令（见 [当前状态、请求与结果](#75-当前状态请求与结果)），Renderer不得取得或拼接其URL；
- 请求或配置错误、网络失败与刷新结果不确定不得被描述为“凭据过期”“后端撤销”或“已从设备移除”。Account 错误可以保留 authenticated identity；此时错误只在账户 feedback 中说明，账户信息和账号菜单不提供登录动作。登录动作在 `signed_out` 时提供，没能确认登录（`checking` 带错误）时以“重新登录”提供；不能安全重试的续期结果，由 Host 转为 `signed_out`。Renderer 不从错误码推断需要重新登录。刷新阻断由Host校验，不从错误文字反推权限、不自动重试旧token、不增加保存恢复页面或公开状态；
- 已验证 identity 的续期节拍无法启动时继续显示 `authenticated`，在 Account 设置错误区说明自动刷新未安排，并在 Host 的 `actions.retry` 为真时提供唯一 `重试登录刷新`；该动作调用 Host `retryRefresh`，不得由 Renderer timer、reload 或普通 snapshot update 自动重放；hard expiry 后 Metask 新目录/解析由 Host fail closed。access token 到 hard expiry 时，由 Host 自动恢复连接，输入区按 Host 给出的原因显示“正在连接 Metask”，并说明连上后执行、这次没连上就标为未执行；启动后确认登录时显示同一句。期间发出的消息保持等待；所等的那次没有连上时，消息以“暂时无法连接 Metask，消息未执行”显示，并保留重发入口；
- 重新登录或退出登录不得因 Models、Task、Session、Run、job、worker或 Task-owned credential的运行时引用而被阻止；退出登录停掉用 Metask 模型的 Task 正在跑的 Run 和整理，并在确认弹窗里事先说明，Run 与整理记为“为退出登录而停止”，后面排队的消息在推进时以“需要登录”失败，内容保留，重新登录后可以重发；其余既有 Task按创建时取得的 ExecutionConfig继续收口；
- 已登录时，账号设置在账户用量下方显示一个通栏的危险样式“退出登录”按钮。设置和账号菜单共用确认弹窗，打开时聚焦“取消”，点击确认才提交退出。弹窗正文为“退出后，重新登录前不能使用 Metask 模型。自定义模型、本地任务和历史记录、工作区文件都会保留。”；此刻有使用 Metask 模型的 Task 正在运行时，再加一句“有 N 个任务正在使用 Metask 模型，退出后会停止。”

`Models / 模型`规则：

- `persistenceHealth = recovery_required` 显示单一显式恢复确认面；文案必须说明 Host 会先重新读取并原样恢复本版本能读的配置；读不了的（缺失、损坏、另一个版本写的或超出大小上限）才清空自定义模型，清空前先另存原文件，其中能识别的自定义模型 Key 从系统凭据库删除；不得无条件承诺删除 Provider 或模型配置。Metask 模型不受这个状态影响。操作成功后完全以新 snapshot 为准；失败保留恢复面，不由 Renderer 猜测磁盘结果或自动重放；
- 原文件里有识别不了的 Key 时，恢复成功后 Host 发布 `errorCode = credentials_retained`，设置页在模型分区说明可能仍有凭据未清理、原文件已另存；
- 进入该设置 route 只渲染 Host 已提交的用户模型与配置持久化事实，不触发同步或隐藏 mutation；Metask 官方模型的目录加载、重试和选择属于任务输入区，不在本页提供官方目录或同步入口；
- 页面名称固定为“模型”，只列出用户自行添加的模型，包括通过内置厂商预设添加的模型；提供添加、编辑、测试与删除。不展示 Metask 官方模型目录、官方登录/同步/加载/空态或错误，也不提供默认模型设置。任务使用的模型在输入区选择；
- 管理页与对话 Composer 只呈现对话模型，不设置生图模型选择区域、生成按钮或连接测试。生图模型由 Host 自动解析，Renderer 不渲染图片目录或维护第二份配置。生成可能收费及失败后不自动重试的事实使用既有工具说明和审批详情呈现；结果沿既有工具详情提供真实文件引用或不可用原因，不伪造图片预览、图库或模型已看过图的事实；
- Metask 的 credential authority 由 OAuth 会话隐式提供，Models 页面不显示或选择 API Key；user-managed Provider 的 credential 通过 Models 内专用服务配置表单管理，不要求先选择默认模型，已保存 secret 永不显示或回填；

- 添加模型时选择厂商或自定义服务只准备表单，不会隐式替换 global default，也不改写 durable Task 历史或正在运行的 Session；
- 模型管理不提交模型选择 mutation。New task Composer 直接列出所有来源的 ready 模型，Metask 同名项在菜单内附上各自的模型 ID 以便重选；缺少选择但已有可用候选时，恢复动作直接打开输入区模型列表，不能再要求用户进入管理页设置默认值；
- 模型图标表示模型厂商品牌，使用同一套本地打包的小尺寸标志；未知厂商与自定义来源的通用模型图标使用线框立方体。Metask 官方目录按模型 ID 的已知系列映射对应厂商，无法识别时使用通用模型图标；内置厂商预设按 Host 发布的预设身份显示对应厂商标志；自定义接口始终使用通用模型图标，不根据用户填写的模型 ID、显示名称、服务名称或地址推断厂商。该展示映射不参与模型 identity、protocol、credential 或执行资格判定。添加模型的厂商选择器、模型管理列表、Composer 菜单与当前模型触发器复用同一图标组件，沿用文字颜色适配深浅主题，不增加 Provider 名称文案、独立操作或可访问名称；来源仍由菜单分组表达。
- 既有 Task 只显示解释历史所需的 protocol、模型与 generation；不显示或保存 Account identity 与 API Key 元数据；
- 跨重启历史 Task 保持可读，恢复资格由 Host 发布；设置变化不能使其静默采用起始偏好或伪造 Session；
- `在 Metask 中管理`只有在 Host发布固定安全入口后才显示；当前没有该 capability时不放置链接或假入口；
- 用户模型管理不依赖 Metask 登录；Account 或 Metask 官方目录的加载和失败不得隐藏已保存的用户模型或阻塞其管理；
- 自定义模型列表始终提供新增入口，每个模型提供独立测试、编辑与带确认的删除动作，只有 ready 模型可在任务输入区选择。新增后续模型不得要求删除或覆盖已有模型；

设置页保留左侧分区导航与右侧内容的双栏布局。桌面双栏直接消费应用左侧导航轨的已保存宽度，使设置内容起点与主界面的导航分界线保持一致；设置页不建立第二份宽度状态或第二个拖动器。它是桌面控制面，不使用营销页式 Hero，也不为视觉饱满度增加无产品语义的卡片、渐变、玻璃材质或装饰性图表。顶部只保留与左侧导航对齐的返回入口，不重复展示全局设置标题和说明；标准窗口下当前分区标题和第一组设置必须在首屏形成紧凑、稳定的阅读起点；窄窗口可把分区导航收成横向行，但不得改变设置 owner 或复制页面状态。

设置视觉与控件遵循以下规则：

- 页面背景、工作面、交互组和浮层使用视觉系统中的 `surface-app` / `surface-work`、分隔线与真实抬升关系建立层级；普通设置行不逐项卡片化，用户添加的模型使用同一管理列表；
- 每个设置分区页面在内容列顶部使用一个醒目的页面标题；页面标题下用 13–15 px 的小分组标题组织设置项，具体控件再使用自己的字段标签。不得在页面标题、分组标题和字段标签之间重复写“设置”或同义标题；
- 页面标题约 22–26 px，设置主文案 13–15 px，辅助文案不小于 12 px；disabled 状态只改变语义色和对比度，不缩小字号；
- 语言和模型来源统一使用经过键盘、焦点、碰撞和长列表验证的同一 headless Select primitive；正式设置页禁止依赖 WebView 平台主题的原生 `<select>`，也不建立另一套自绘菜单；
- 基础选择菜单在按钮和选项左侧使用统一的 16 px 图标，普通项使用常规字重，选中项加重并在右侧显示勾号。紧凑布局缩小桌面行距，弹层宽度按内容确定并受窗口可用宽度约束，粗指针设备保留 44 px 最小行高；
- compact 选择器只显示一个短值；添加模型时厂商选择器只列内置厂商预设与自定义服务，不提供已有 Provider 或连接的选择与复用。内置厂商按显示名称排序，中文名称按拼音与英文名称一起按字母顺序排列，自定义服务列在末尾；编辑模型时不再显示不可修改的来源选择器；自定义地址按下述端点规则识别接口；
- 管理页没有默认模型步骤、配置链或模型选择控件；credential 只在添加或编辑模型时处理；
- 模型目录加载、选择和持久化只冻结相关配置组，不得冻结语言、导航、历史阅读或取消仍被 Host 接受的操作；
- 管理页的添加、编辑、测试和删除分别消费 Host typed command 与 canonical Snapshot；页面不通过本地选中态或默认模型 mutation 准备任务。任务模型选择的接纳和绑定以对应 Task 合同为准；
- 常规桌面宽度下左侧分区导航切换独立的设置分区页面，右侧一次只渲染当前分区；页面标题和左侧分区导航保持稳定，当前分区内容列可独立滚动。窄窗口改为顶部横向分区导航，标签保持单行，必要时仅导航自身横向滚动，仍不让导航与内容共享滚动层；
- 浮层只在打开时使用克制的透明度与位置过渡；loading 指示只出现在真实运行的配置项，`prefers-reduced-motion` 下移除非必要动画；
- 「返回主界面」与设置分区共用图标列和文字起点，沿用主界面左栏的常规字重与中性悬停底色。当前分区通过常驻底色和 `aria-current` 标识，键盘焦点另有清晰轮廓。菜单选中勾选、状态色和文字共同表达相应状态。
- 桌面壳注册标准 `primary + ,` 设置快捷键，直接打开正式设置 route；快捷键只负责页面导航，不建立绕过 Account/Bridge gate 的第二命令面。

Account与 Models状态在设置中分别投影：Account按 `checking | signed_out | authorizing | authenticated`显示 identity action，并在authenticated时直接消费Host发布的summary子投影；Models独立按 `needs_authentication | loading | ready | failed | unavailable`显示provider配置。Account authenticated不能被summary或Models失败伪装成未登录，Account signed_out也不能隐藏Custom Provider。Renderer不从任一公开状态恢复内部operation，也不区分或展示credential persistence子步骤。

本页只展示 Host 发布的用户模型和相应配置状态；即使官方目录非空、为空或失败，也不在本页显示其模型、同步、登录或恢复提示。共享 Models 配置存储需要恢复时保留明确确认入口；任务模型选择和执行资格仍以 Host 事实为准。

`Models` 中的自定义模型管理规则：

- Renderer 同时校验 `customProviderManagement`、`customProviderSecretCapture` 与 `customModelTest`；只有三者均为 true 才显示自定义模型分组。Host 从实际 management、credential storage 与模型测试能力发布全 true 或全 false，不按平台名决定产品可见性；不得提供缺少 credential 写入或测试能力的局部路径；
- 页面只列出已添加的模型，以“添加模型”为主入口，不展示未配置厂商目录，不要求先添加 Provider。每行只显示模型名和最新测试状态，状态以简短标签放在模型名称右侧，窄窗空间不足时允许换行，不显示 Provider 或服务名称，测试、编辑和删除使用三个图标按钮，保留本地化 accessible name、键盘焦点和 hover/focus tooltip；测试中显示加载状态并禁用重复测试，无法启动测试时显示包含模型名的可重试提示；删除仍需明确确认，弹层使用独立短标题和包含目标模型名称的影响说明，不重复标题与正文，也不把内部 Provider 身份当作模型删除对象；删除最后一个模型时连同其连接配置与 API Key 一起清理，不留下空服务入口；删除确认消费最新 revision，目标消失时关闭，完成后焦点返回仍存在的原按钮或新增入口；
- 添加与编辑弹窗使用同一 Foundation Dialog、Select 与表单组件，各自提供对应操作的说明，不复用旧 Provider 配置步骤或默认模型说明。保存只在提交进行中或编辑没有变化时禁用；其余条件未满足时点击保存不提交，而是在对应字段旁说明原因（未选厂商、缺少或无效的地址、未确认的根地址、缺少 API Key 或模型 ID）并将焦点移到第一个问题字段，不得静默无响应。模型配置恢复只定位同一个 Models 设置分区，不保留独立 Provider 导航或焦点入口。先选择内置厂商预设或自定义服务；内置厂商使用 Host 发布的固定官方 Base URL 与 protocol；只展示 API Key、模型 ID 和图片输入，不展示连接设置、地址、协议或实际 endpoint。模型 ID 可直接填写，Host 发布的官方模型 ID 只作为输入建议，填写不在建议里的 ID 同样可以保存；填写 API Key 和模型 ID 即可保存。自定义服务直接填写完整请求地址、API Key 和模型 ID；标准 endpoint 的 protocol 由确定性路径识别，无效地址在字段旁解释原因；Gemini Native 使用服务根地址并单独确认。每次添加都保存独立模型配置，不因同厂商或同地址而复用已有凭据或增加已有 Provider 的模型；不存在“连接”“填写新连接”或“使用已有服务”选择步骤。创建新来源与首个模型使用同一 typed command，成功后以 Snapshot 为准，不猜测新来源 identity；
- 内置模型列表是填写建议，不授予授权、能力或 readiness，不做自动模型发现。保存后须明确测试；未通过测试的模型不能用于新任务选择。新增模型或进入编辑不隐式修改 global default；
- 添加自定义模型的字段依次为模型厂商、请求地址、API Key、模型 ID、图片输入；图片输入三选一：支持、不支持、不确定，默认不确定，分别写入模型声明的 `imageInput` 为 true、false、null，并说明不确定时按模型名称自动判断、判断不了的按不支持处理；内置厂商与自定义服务相同；请求地址位于 API Key 上方，直接平铺展示，不放入“连接设置”等折叠区域；自定义服务开放 OpenAI Responses、OpenAI Chat Completions、Anthropic Messages 与 Gemini Native。前三种协议的地址字段标为“请求地址（Endpoint）”，直接显示并提交完整请求 URL，不自动补路径、不剥离已有路径，也不重复显示推算的地址预览。完整 URL 的 path 分别以 `/chat/completions`、`/responses`、`/v1/messages` 结束时自动识别对应 protocol 并显示只读接口提示，不提供协议选择；空地址不预选 protocol；仅有效的根地址提供 Gemini Native 确认，未确认时禁止提交。无效 URL、非本机 HTTP、携带凭据、query 或 fragment，以及不支持的路径在粘贴、失焦或尝试保存后显示具体错误，此后随输入更新并禁止提交；非本机 HTTP 的错误说明 API Key 会以明文发送。不支持的路径以 `/v` 加数字的版本段结尾时，错误旁提供补全为 `…/chat/completions` 的显式建议，只有用户点击才写入地址框并按同一规则识别。改写地址重新识别并清除旧的 Gemini 确认。不根据 hostname、query、fragment、模型名或请求试错猜测 protocol。Gemini Native 明确标为服务根地址，并说明模型路径由应用生成；不把它伪装成完整 endpoint。自定义服务显示 API Key 的目标 host；Host 独立校验 scheme、host、协议路径、长度与控制字符；
- 编辑模型使用完整 `ModelRef`、expected provider revision 与 catalog generation。内置厂商编辑只提供模型与 API Key，自定义服务才提供地址与协议编辑；新模型的连接与凭据独立管理；既有共享配置只有在同源存在多个模型时才说明共同影响。弹窗使用一个“保存”动作，按地址、非空 API Key、模型（模型 ID 或图片输入）的实际变化顺序提交现有 revision-bound mutation；模型替换是整条替换，以该步之前读回的 Host 当前声明为底只改图片输入，不清掉表单不展示的声明；每步须重新读取 canonical Models 并核对 revision、catalog 与目标模型后才继续，不假装为原子事务。明确失败时说明已保存的字段，保留其余非 secret 草稿并更新 revision；结果未知或配置发生冲突时停止，清除临时 secret，并提示重新打开确认，不自动重放。API Key 留空表示保留已有凭据。已保存地址保持原事实，若与模板不同，替换 Key 时必须披露真实目标 host，不静默改用官方地址。API Key 使用空的 password input，可粘贴、禁用自动填充，永不回填；成功、失败、取消、离页、失去 capability 或来源 revision 变化后清除临时 secret；
- endpoint、protocol 或 credential authority 变化推进 source generation 并使同源全部模型回到待验证状态；普通模型 add/replace/remove 只推进对应 revision/catalog generation。Provider 可在模型集合为空时持久处于 configuring，不把模型伪装成 Provider identity 的一部分；
- `Test model` 只通过 Host/Agent Completion 发起有界请求，不创建 Task、历史 Run 或持久 Conversation；generation readiness 与最新测试状态分别显示。ready 模型失败重测不撤销已验证 generation、默认选择或既有 owned binding；
- 管理页不提供默认模型设置；Account 只影响 Metask 授权，自定义模型独立可用。后台同步只更新目录与状态，不隐式选择其他来源或改写草稿、既有 Task 或定时任务绑定；有目录时的后台更新不显示加载、不清空或重排模型菜单，只有目录内容真变了菜单才变；
- 编辑和删除不因来源正被 Task/Session/Run 使用而禁用，也不查询 consumer usage。若 mutation 使 desired default 不可解析，Product Control 独立关闭新 admission 并进入 reconciliation；既有消费者保持 owned binding，历史不改写。该分组不扩展到 Workspace、权限策略或 AgentCore 内部状态。

Skill 中心、MCP 与定时任务按 §5.2–§5.5 进入工作台工具区。MCP 使用稳定入口，并分别消费 Host-owned management health、Runtime/catalog availability 与 new Task access。空 registry 是可管理空状态，management capability 未接通或 outcome unknown 才进入对应不可用/恢复面；Renderer 不从 Runtime ready 推导管理动作。其他连接器和 IM 频道仍只有在真实接通并形成清晰产品 owner 后才进入导航，不照搬其他 Agent 产品的信息架构。

## 15. 国际化

> Capability：**当前**。Locale ownership、structured code 与 catalog parity 约束立即生效；新增登录、设置、Task Panel 和 rebind 文案必须随对应功能同步补齐，不得先落单语言字符串。

### 15.1 Locale 策略

- `en-US` 是规范文案和最终回退语言；
- `zh-CN` 是首个完整本地化版本；
- 首次启动跟随系统语言；不支持的系统语言回退到 `en-US`；
- 用户选择的语言持久化；
- 切换语言不要求重启；
- 缺少翻译时回退英文并在开发/测试环境报告缺失 key。

代码使用稳定的语义 message ID，不使用英文原句作为 key：

```text
task.status.running
task.action.stop
approval.allow_once
```

Host/Core 传递状态 code 和结构化参数，Renderer 负责本地化。用户输入、Agent 内容、路径、文件名、命令、stdout/stderr、技能名和 MCP server 名称不翻译。

日期、时间、数量、货币和相对时间使用 locale-aware formatter，禁止字符串拼接。

### 15.2 测试 Locale

- `en-US`；
- `zh-CN`；
- 扩展约 30% 文案长度的 pseudo-locale；
- 缺失 key 回退；
- 运行时切换与 reload 后持久化。

## 16. 视觉与设计系统

> Capability：**当前与受 gate 目标**。明亮紫色视觉系统已经进入正式 Renderer；当前产品只开放浅色主题。Dark primitive 或语义映射的存在不代表深色产品主题已经通过设计、可访问性和平台验收，也不授权显示主题开关。

### 16.1 视觉方向

MetaWork 采用“明亮界面 + 紫色任务流”的桌面工具方向。视觉个性来自克制的紫色交互信号、信息密度转换和本地执行语义，而不是暗色全局背景、暖米色加通用衬线、巨大品牌空态、吉祥物、渐变或每块内容一张圆角卡片。外部参考只用于判断主次关系，不能复制品牌字形、导航结构、输入框比例、图标或配色。

智能紫只表达品牌、关键操作、当前选择、键盘焦点与正在活动的真实路径。普通正文、图标、边框和面板使用中性色，生成文件卡片允许使用极浅品牌紫底色；成功、等待与失败使用独立语义色并同时提供文字、图标或形状。应用背景、普通卡片和完整首屏不得铺设大面积紫色渐变、发光、玻璃拟态或装饰性粒子；正常完成不使用庆祝动画。

### 16.2 品牌资产

- `assets/brand/logo-ui-glass.png` 用于 Renderer 的品牌图形，采用用户提供的低饱和品牌浅紫四瓣气泡图标，主体保持浅紫，顶部反射与边缘高光清晰可见，按原参考将紫蓝层次作为气泡本体中的宽幅柔和渐变分布，白色环保持平面白色、不附加沿环阴影，浅紫仍为整体主色，外部白底透明，内部白色无限符号保持不透明；紧裁外围留白并按原比例缩放，命令栏图形高度 32 px。安装图标同步使用同款气泡图形，维护 1024 px PNG、Windows 多尺寸 ICO 与字节一致的 macOS Icon Composer 图层。命令栏只显示图形；需要横版组合时使用 `assets/brand/logo-wordmark.svg` 中的 MetaWork 字形轮廓，字标沿用主题正文色。应用名称保持 MetaWork，品牌图形不改变 UI 交互 token。
- `assets/brand/logo-mark.svg` 保留为应用图标与托盘用途的几何母版，沿用紫色双环和原稿色 `#684096`。以下平台资产继续按各自用途画布处理安全区、背景、视觉居中和小尺寸适配；
- `assets/icons/app-icon.png` 是当前低饱和浅紫气泡应用图标的 1024 px 透明母版，macOS Icon Composer 图层与其保持字节一致；保留图片原有渐变与高光，不额外叠加 shadow、specular 或 translucency。旧 `app-icon.svg` 为历史资产，不再作为当前应用图标生成来源；
- Windows 的 `assets/icons/app-icon.ico` 从同款气泡 PNG 派生，包含 16、24、32、48、64、128、256 px 尺寸，使用透明背景，各尺寸保留透明通道与平滑边缘；开发窗口、任务栏及安装快捷方式使用同一 ICO，不叠加白色底板；
- `assets/icons/tray-icon.svg` 使用透明背景，主体约占画布宽度 88%；macOS 作为 template image 使用，Windows 保留品牌色；
- favicon 或其他用途资产只有出现真实 consumer 时才新增。用途资产可以调整内容占比、视觉居中、背景和小尺寸细节，但不得重新设计基础几何；
- 图标编译、平台资源 staging、PE/ICNS/Assets.car、签名与打包验证属于工程和分发合同，分别由工程结构、平台文档与验证规范定义，不在本文复制实现步骤。

### 16.3 Design Token

当前批准的品牌 primitive 为：

| Token                        | Value     | Role                           |
| ---------------------------- | --------- | ------------------------------ |
| `--metask-primary`           | `#684096` | 品牌标志、主动作与核心动效点紫 |
| `--metask-primary-deep`      | `#4C2B73` | Hover、pressed 与高对比强调    |
| `--metask-primary-soft`      | `#ECE6F4` | 浅色主题弱强调背景             |
| `--metask-accent`            | `#7D56AB` | 运行中、智能活动和轻量状态     |
| `--metask-state-running`     | `#684096` | 明确的运行与活动状态           |
| `--metask-state-warning`     | `#9C5B10` | 等待用户与警告                 |
| `--metask-state-warning-ink` | `#7D4308` | 浅色表面上的警告文字           |
| `--metask-state-complete`    | `#4C9A72` | 完成、健康与校验通过           |
| `--metask-state-error`       | `#C85A5A` | 异常、失败与破坏性反馈         |
| `--metask-light-canvas`      | `#F6F6F4` | 浅色页面背景                   |
| `--metask-light-panel`       | `#FAFAF8` | 浅色面板                       |
| `--metask-light-panel-2`     | `#F3F3F1` | 浅色次级或抬升表面             |
| `--metask-light-text`        | `#171717` | 浅色主题主要文字               |
| `--metask-light-text-muted`  | `#6E6E74` | 浅色主题次要文字               |
| `--metask-light-border`      | `#E3E3E5` | 浅色主题边界                   |
| `--metask-dark-canvas`       | `#0F1115` | 深色主题页面背景 primitive     |
| `--metask-dark-panel`        | `#12141B` | 深色主题面板 primitive         |
| `--metask-dark-panel-2`      | `#181A23` | 深色主题抬升表面 primitive     |
| `--metask-dark-text`         | `#F4F5F7` | 深色主题主要文字 primitive     |
| `--metask-dark-text-muted`   | `#A7ABB7` | 深色主题次要文字 primitive     |
| `--metask-dark-border`       | `#2B2F3A` | 深色主题边界 primitive         |

大面积阅读区、管理页和设置页统一采用接近白色、略暖的低饱和表面，减少纯白的明亮感，避免深灰或冷蓝灰形成蒙灰观感；侧栏与标题栏采用轻微明度差保持区域层次。文字、品牌色及状态色保持独立语义。

Token 只有三层：

1. `--metask-*` 是品牌 primitive，逐字镜像本文批准的值；
2. `--ui-*` 是 Foundation semantic token，只表达 surface、content、action、status、focus、overlay 等组件语义；
3. Tailwind `@theme inline` 只是消费桥接层，不拥有新的视觉值。

Foundation 组件只消费 `--ui-*`；只有直接表现品牌或状态本身时才消费对应 `--metask-*`。产品 CSS、组件和其他文档不得复制另一套品牌 primitive。新增 semantic token 必须有当前 consumer，并优先由现有 primitive、surface 和 `color-mix()` 推导；若该 token 参与未来主题切换，Light/Dark 必须同时定义。文件类型图标的颜色是一组 `--ui-file-*`（网页与代码紫、文档蓝、表格绿、演示橙、PDF 红、压缩包琥珀、音视频与图片粉、其他为次要文字色），两套主题各自定义，只用于图标，不表达状态。`frontend/src/styles/metask-tokens.css` 是上述规则的实现镜像，不是独立设计真源。

“项目”和“最近”分组右侧提供折叠/展开按钮；项目标题与新增项目入口、最近标题始终可见，最近分组不展示会话数量。收起只隐藏该组列表，不删除、归档或切换当前会话；刷新保留折叠偏好。按钮支持键盘，提供明确名称、展开状态及受控列表关联。

消息侧栏同步轻量文字层级：成员名称、头像文字和搜索输入12.5 px、400，摘要12 px、400，时间11 px、400。未读状态通过独立计数与标记呈现，不将成员名称加粗；会话阅读区保持独立阅读尺度。

### 16.4 字体、间距与形态

插件（技能与连接器）和定时任务管理页统一使用同一系统字体：页面标题 24 px / 400 / 1.2 行高，条目名称 14 px / 400 / 1.45，描述 12 px / 400 / 1.5。分组标题保留 13 px / 500；时间等运行元信息使用 11 px 次要文字；连接器条目的连接方式说明使用 12 px，不与名称同权重。 三类管理页共用最大 1040 px 内容宽度、36 / 32 / 52 px 的顶部/水平/底部内边距，主面板不足 760 px 时使用 28 / 20 / 44 px 并将工具栏移到标题下方。搜索常驻，搜索、刷新及主按钮高度统一 36 px，主按钮宽 104 px；列表条目主体最小 88 px 高、12 / 8 px 内边距。

采用轻量桌面工具的文字层级：系统字体，常规 400、标题与控件强调 500，正文语义加粗保留 600；不使用 650–760 重字重。界面统一使用系统字体配置，无额外正文字体下载。侧栏导航及项目名称使用12.5 px、400常规字重，分组标题13 px、500，作为项目名称的上一级；选中态主要由中性背景区分，不增重文字。开关选中态使用中性石墨色（`--ui-control-checked`），品牌紫（`#684096`）严格克制于品牌标志与主动作按钮。首页采用纯平面极简布局：Composer停靠底部，快捷入口位于输入框上方10 px，整排入口居中；每项的图标与标题、说明也居中对齐。短窗允许滚动而不裁切内容。页面气泡 Logo 使用低饱和度浅紫色，顶部与首页一致，保留玻璃高光与层次。上方中央显示 56 px 当前气泡 Logo，鼠标进入约 100 px 范围时，图形以弹簧运动主动靠近鼠标，最大偏移 10 px；触碰图形时仅接触附近发生局部凹陷，不把整张图缩放冒充局部形变。移开后用衰减弹簧轻晃约两次回到原位。动效稳定后停止逐帧更新，离页、窗口失焦或减少动态效果偏好变化时清理。触控不启用鼠标磁吸；首页 Logo 在鼠标或触控按下时约 110 ms 压扁至原高度的 52%、宽度扩至 125%，同时下沉 13 px 并保持；松开后约 720 ms 播放垂直弹簧跳跃：向上弹起约 24 px，落地压缩，再以约 6 px 小回弹落稳，不左右旋转。按压和跳跃期间暂停鼠标磁吸与局部凹陷，落稳后恢复；在图形外松开也能恢复，取消手势立即复位，不由后续 click 重复触发。键盘激活播放完整果冻反馈，连续点击替换上一次效果而不叠加，点击形变不覆盖原有磁吸位移。减少动态效果设置下全部保持静止，离页和失焦取消未完成动画；这组互动仅用于首页邀请语上方的 Logo，命令栏左上角 Logo 始终静止。下方间隔 20 px 显示邀请语「今天想做点什么？」，整体居中，文字字号26–32 px、400常规字重，不显示动态图形与附属字标；下方使用最大宽度 734 px 的能力快捷入口与底部 Composer（入口56 px高，采用小图标与12 px常规400字重名称，下一行用11 px次要文字说明用途；说明分别为「按计划自动执行」「调用技能与连接器」「分析和修改本地文件」，不显示箭头及卡片描边，居中排列、窄窗自然换行，触屏至少44 px，按实际可用能力展示定时自动化、插件协作与本地工作区；每次点击所选入口均产生填词动效，其余入口保持可见；动画期间点击另一入口会切换到最新选择。填词后全部入口继续显示，再次点击以新标签的提示文字替换上一条提示，附件与上下文保留，不自动发送；结构化技能与任务交接草稿隐藏这些通用入口）。左下角账户入口使用固定的中性极简人像头像，账户菜单不提供头像样式选择。底部上下文控件使用 12 px 文字、14 px 图标，模型名称最多占 200 px，完整名称由模型选择菜单提供。

- `--metask-font-sans` 精确为 `-apple-system, BlinkMacSystemFont, "Segoe UI", "PingFang SC", "Microsoft YaHei", Arial, sans-serif`；不依赖运行时网络字体，不使用通用 serif 制造空态“高级感”；
- `--metask-font-mono` 精确为 `"SFMono-Regular", Menlo, Monaco, Consolas, "Liberation Mono", monospace`；命令、路径、版本、稳定标识和数据才使用等宽字体，普通 Task、按钮、设置、状态和正文保持无衬线；
- 字号 token 固定为 `--metask-text-micro: 11px`、`--metask-text-label: 12px`、`--metask-text-control: 13px`、`--metask-text-body: 13px`、`--metask-text-lead: 15px`、`--metask-text-title: 17px`、`--metask-text-title-lg: 19px`、`--metask-text-display: 22px` 与 `--metask-text-display-lg: 24px`；默认界面正文为 13 px，主要阅读内容不得低于 13 px；Assistant 回复采用[回复正文排版](#回复正文排版)规定的局部阅读尺度，不修改全局字号 token；
- 间距以 8 px 为基础节奏，紧凑桌面控件可以使用 4 px micro gap；优先复用 8 / 16 / 24 / 32 px，不为单个页面建立新的间距阶梯；
- 小型控件使用约 6 px 圆角，导航、按钮与输入使用约 7 px，卡片和命令面使用约 12 px，Composer 与大面板使用约 16 px；
- 按钮、输入和触控动作默认使用至少 44 px 命中高度；平台窗口按钮和明确的紧凑桌面控件只按各自已记录且经过键盘、DPI 与窄屏验收的规则例外；
- 组件层级依靠排版、间距、背景和分隔线建立。圆角只服务输入区、弹层和需要形成边界的交互组；普通消息、活动和设置项不默认卡片化，阴影只用于真实抬升层。

### 16.5 Foundation 组件

设置页沿用轻量文字层级：导航与返回入口为 12.5 px、400 字重，页面标题为 24 px、400 字重，分组标题为 13 px、500 字重，字段名称为 13 px、400 字重，说明和操作按钮为 12 px、400 字重。说明采用 1.5 行高，分组间距为 24 px，常规设置行内边距为 16 px；选中导航通过中性背景区分，不额外加粗。

图标 Tooltip 的默认悬停等待为 150 ms，替代组件库的 600 ms 默认值；鼠标移出沿用即时关闭，键盘焦点触发沿用 Foundation 行为。业务只有明确需要时才覆盖延迟。

主消息输入框（Composer）使用无可见描边的圆角表面，以浅灰色柔和投影区分背景；聚焦时仅适度加强中性投影，不显示边框或紫色光晕。默认占位文字为「和 MetaWork 一起工作」，使用比次要正文更浅的中性灰色，实际输入文字保持正文颜色。文件拖入与错误状态保留必要的语义提示。底部工具栏的左侧上下文操作与右侧模型和发送按钮共用同一底部行，控件垂直居中；长模型名优先截断，窄屏左侧操作允许换行，最后一行与发送按钮对齐。

输入、搜索和选择控件的聚焦状态由 Foundation 统一使用 `--ui-control-focus-border`：以普通边框混入少量中性文字色，呈现轻微加深的细边框。基础 Input、Textarea、Select 与其他组合输入框复用该规则（主消息 Composer 按上述投影规范）；页面不得改用主动作色或自行调配另一种聚焦边框。错误状态保留原语义色。不叠加外圈、光晕或扩散阴影，键盘焦点仍须明确可见。

- `frontend/src/components/ui/` 只实现无业务语义的 Foundation primitive；业务 feature 通过公开 preset、slot 和 token 组合，不在产品 CSS 中重建 Button、Input、Dialog、Drawer、Popover 或状态体系；
- 同一区域只允许一个紫色主动作。次级动作使用中性表面与边界，危险动作使用异常红，不使用紫色表达删除；
- 按钮、输入、菜单、开关和弹层必须提供一致的 resting、hover、active、disabled 与 `focus-visible` 状态；操作名称、反馈和结果使用同一用户语言；
- 所有动作菜单共用 Foundation `Menu` 的视觉默认值，账号、Task 与项目不得分别维护重复的视觉覆盖：外框使用 10 px 圆角与 5 px 内边距，紧凑菜单项至少 32 px 高、6 px 圆角与 9 px 横向内边距，文字使用 label 字号，直接图标统一为 14 px、与文字间距 8 px。账号标题与动作分组使用共用分隔线，线的上下各保留 4 px 留白，不让菜单项高亮贴线。悬停与键盘高亮使用同一中性底色，浅色主题为淡灰色，深色主题使用对应中性色，不使用品牌紫底色；危险动作的文字与图标在高亮时仍保持危险色，普通导航和退出登录保持中性色。图标不重复进入可访问名称。业务可按内容设置菜单宽度、分组、说明和必要的更高命中区，不另建一套选中态；
- 状态色必须同时配合文字、图标或形状。标签只描述类别或状态，不承担按钮功能；
- 卡片与面板使用边界、间距和表面层级组织信息，不依赖强阴影或渐变；同一页面不为不同模块发明互不兼容的卡片结构；
- Foundation primitive 不拥有 Workspace、Task、Run、AgentCore、Bridge command 或 capability gate；产品 feature 也不得反向修改 Foundation 的定位和 lifecycle 内部细节。

### 16.6 主题与动效

- 当前产品只开放浅色主题；`Appearance` 和主题切换在第二套主题完成完整设计、WCAG、约 390 px 窄屏及 Windows/macOS 平台验收前保持隐藏；
- 深浅主题必须保持相同 DOM 结构、内容顺序、信息密度和状态语义，只替换 surface、content、border、shadow 与 glow 变量；
- Task 输入、回复与行动状态通过排版和间距形成清晰关系，不用装饰线、节点或卡片伪造底层时序；
- 只让当前运行节点旋转，避免全屏多个 spinner；
- Hover / Press 只在约 100–120 ms 内改变颜色或背景，不做位移；菜单、Popover、审批/工作目录/模型选择卡片统一使用约160 ms淡入、110 ms淡出及1.5%以内轻微缩放，围绕真实弹出锚点过渡，无等待延迟；关闭过渡期间不可交互，焦点仍按原组件规则恢复；Slash menu使用约120–150 ms淡入和最多4 px位移；
- 左栏的平移或列宽变化约 160–180 ms；Task Panel 按 Standard 风格展开约 260 ms、收起约 200 ms，无回弹；不能使用内容状态驱动高频开合。用户展开或收起项目任务列表时使用短暂的高度过渡，减少动效时直接切换；
- capability 到位后的新 Output 只使用约 160 ms 轻微淡入；
- 从 New task 到运行 Task 的布局变化使用一次约 220 ms 的克制过渡：Composer 从中央主视觉落到底部，Task 内容获得空间；不散布无意义入场动画；
- Task Panel 不随普通 Run 开始或 terminal 自动改变列宽；显隐只由用户布局动作改变，设置覆盖层与窄窗左右栏互斥除外，避免正文高频重排；
- 完成状态不使用庆祝动画；所有非必要动画为 `prefers-reduced-motion` 提供静态等价状态。

## 17. 空状态与异常状态

> Capability：**混合**。错误表达、Host/Core 中断、持续可达的主界面、独立 Workspace 和无伪 Resume 属于当前约束；execution rebind 与完整历史恢复按各自目标 capability 显示。

### 17.1 未登录

未登录是 Account 与 Metask provider 的局部状态，不是应用级页面。主界面继续显示本地能力与历史，左下角账号入口提供统一登录动作；新任务模型准备引导、等待浏览器授权与取消遵守 [首次启动](#141-首次启动)，复用账号动作。目录准备和真实模型歧义进入 Models职责，不得回退或跳转成账号页面。

### 17.2 New task

显示：

- 中央轻量邀请语标题「今天想做点什么？」；
- 底部停靠的 Composer 及其上方对应真实能力（定时自动化、插件协作、本地工作区）的紧凑双行快捷入口；
- 当前模型与实际工作目录选择；
- Composer 下方的「从已有会话继续」入口，见 [§8.4](#84-从已有会话继续)；
- 当真实能力边界影响本次执行时，显示准确、可操作的 authority 限制提示；不得显示泛化的“信任此工作区”。

Automatic intent 可直接发送并由 Host 创建独立目录，明确选定的 Manual 目录不可用时保留草稿并引导改选或重新授权；用户在原生目录 picker 中确认即完成 Manual Workspace 授权，不追加“Use this folder”或 trust 弹窗。模型尚未准备时同时遵守 §14.1 的模型提示，不把 Workspace 问题解释为登录问题。

### 17.3 错误原则

错误说明用一句话表达已知原因，结果不完整时合并说明影响，并提供当前真正可用的处理动作。没有有效动作时只显示事实，不制造重试承诺。技术诊断按[反馈协调与生命周期](#44-反馈协调与生命周期)保留来源入口，不要求每条错误附带详情按钮。

Account 错误必须保留本地 Workspace、Task 和草稿。OAuth 尚未完成时提供取消；已认证后的 Account refresh 调度失败保持 `authenticated`，在 Account 设置错误区提供显式 `重试登录刷新`；Models目录失败仍由 Models区域重试。凭据失效直接进入 `signed_out`，由普通登录建立新 identity。Product/Schedule error 不得进入 Account error 或触发 Account 设置 redirect；对应 recovery action 必须在 Account ready 时仍可见、可操作。错误动作必须与当前四态合同一致，普通异常不能留下无动作 spinner。

工具失败但 Agent 已恢复时不能把整个 Task 标记为失败。任务级失败才进入左栏 Failed 状态。

### 17.4 当前 baseline 限制

- Renderer reload 只能恢复仍存活 Host 中的视图；
- Host/Core 退出后当前执行显示 Interrupted；
- 不显示伪造的 Resume 或自动重放；
- strict Workspace security 未验证时必须明确限制适用范围；
- async pending、持久化恢复和后台 suspend 只有在真实 capability 存在后才能进入界面。

## 18. 可访问性与键盘

> Capability：**当前**。以下是所有已显示界面的最低验收要求；目标功能落地时必须同时满足，不能事后补做。

- 所有交互元素具有可见 focus 状态；
- 状态不能只依赖颜色；
- 图标按钮必须提供本地化可访问名称；
- Renderer 窗口按钮必须键盘可达；最大化/还原的可访问名称与 Host 发布的真实状态一致；
- 流式文本不按 token 频率向辅助技术播报，使用节流后的有意义状态；
- 任务完成、失败和待处理请求使用适度的 live region；
- 窄窗口、200% 文本缩放和长英文文案不得导致关键操作不可用；
- 支持 `Cmd/Ctrl + K` 搜索、`Cmd/Ctrl + N` 新建 Task、`Esc` 关闭浮层；
- 危险批准不绑定裸 Enter。

## 19. UI 验收矩阵

本矩阵按前文章节的 capability 标记启用：当前项必须持续通过；目标项随完整合同一起验收；未来项在 capability 到位前只验收“界面不存在”，不能把占位组件当作进度。

### 19.1 视图尺寸

- 1440 × 900；
- 1320 × 812（常规桌面回归样本）；
- 1100 × 720（验证中央与右栏的 360 px 最小宽度及左栏变化后的停靠边界）；
- 960 × 680（窄窗口回归样本）。

这些尺寸用于稳定复现布局问题，不是产品最小尺寸、固定设计画布或断点来源；断点应由内容拥挤、可达性与平台窗口行为验证得出。

### 19.2 Locale

- `en-US`；
- `zh-CN`；
- pseudo-locale；
- 缺失翻译回退。

### 19.3 Task 状态

- Composer 主动作遵循第 8 节的单按钮切换规则，覆盖输入、清空、IME 组合、附件、Skill 与不可发送草稿，验证发送与停止不同时出现；发送立即清空本次编辑版本，允许继续编辑；Enter 不破坏 IME、换行和 Slash 选择；审批始终保留独立处理面；
- 按第 8 节验证普通文本与 Skill 的输入法和提交组合、Slash 的原生编辑及焦点移动、Esc 确认期限/重复事件/失焦清理，以及反馈弹层、候选、Composer 与右栏的一次按键只完成一项动作。有草稿时静默确认仍可停止且保留草稿；真实中文输入法候选确认和长按 Esc 须分别在 macOS、Windows 桌面验收，DOM 回归不替代平台证据；
- 插话在所有内部状态下都保持普通用户气泡、通用脱敏提示和复制操作，不展示采纳、接续、转入状态或专属动作，技术过程不重复正文；响应丢失沿用既有发送对账反馈；
- 较新草稿、切换 Task、重载及旧连接迟到响应不丢输入、不重发、不抢焦点；桌面和约 390px、深浅主题、键盘、长内容及减少动效均须验收；

- New task；
- Queued；
- Working；
- Needs your attention；
- Stopping；
- Completed；
- Stopped；
- Failed；
- Interrupted；
- View unavailable。

### 19.4 Account 与首次启动

- cold restore 保持稳定的主界面，可信 Snapshot 到达前不开放 mutation，也不闪现独立登录页；
- 首次 signed out 且没有可用模型：保持主界面，按 §14.1 展示可跳过的开始弹层与输入区恢复提示；不得制造 saved account、上一次登录或 mismatch 分支；
- OAuth 正常完成、浏览器未回调、取消和 hard deadline；
- 历史选择命中、唯一 Key/模型自动推进；
- 多 API、多模型真实选择以及选择期间 reload；OAuth identity 成功后不退回未登录；
- catalog timeout/有限重试、OAuth exchange 失败、持久化确定失败与结果不确定；
- Metask 无可用模型、目录加载失败以及 Host 未提供管理入口时的可理解恢复文案；
- Bridge invoke timeout 后释放 busy、snapshot resync 后恢复 Host 动作；
- ready 后进入主界面，左下角显示 identity；重认证、设置和退出只按 Account busy/error scope 收口，Product execution/Schedule recovery 使用独立 scope；Account ready + Execution unavailable 时 recovery action 可见且不会被账号设置 redirect 遮挡。

### 19.5 Workspace、模型与设置

- Workspace 是独立 projection：空 Workspace、最近使用、重新授权、移除和跨 Workspace Task signal；
- Automatic Workspace 位置行覆盖 system default/custom、仅影响新 Task 的说明、Choose 取消和焦点恢复、Reset/Retry 的 Host capability gate，以及全部 typed health；旧 Task 不显示已迁移，Renderer 不提交或乐观镜像物理路径；
- 原生目录 picker 确认后直接完成 Manual Workspace 注册，不出现第二次 trust / `Use this folder` 请求，Renderer 不提交 `trusted` boolean；
- New task Composer 始终分别显示当前模型、项目和工作目录，上下文缺失时提供明确下一步而非静默 disabled；
- New task 首次发送覆盖本地 admission 不满足、`create_rejected`、`create_failed`、Task 已创建后的 `run_rejected` / `run_failed`、Run accepted 与 command timeout；每种结果都保持正确页面和草稿 scope，不伪造指令、Running 或失败定论；
- 模型管理中的添加、编辑、测试与删除结果与 Composer 的可用模型候选一致；模型切换 pending/error 在任务输入区呈现；
- 模型设置页只管理用户添加的模型，厂商预设只准备表单；没有默认 API、默认模型或独立 Provider 配置步骤，任务模型在输入区选择，不自动改绑已有 Task；
- 已有 live Task 保留当前 execution binding epoch，默认变化不改写历史或 live Session；detached Task 的 Conversation restore 可按 §6.4 为兼容 credential target 建立 adoption epoch，任意 protocol/model 变化仍只有未来的显式 rebind 可以建立新 epoch；
- Host 重启后点击左栏 Task 只浏览已保存时间线，未完成 operation 显示 `Interrupted`；满足 Host 恢复资格时 Composer 保持普通输入形态，用户发送时在同一意图内执行 restore→Run，required、restoring 与 failed/retry 不形成独立恢复控件或文案。不得因导航自动 restore、伪造 Run/Stop、显示假的 rebind，或仅因当前默认配置看似匹配而开放发送；
- API 只在设置中显示脱敏名称、protocol 和尾号；完整 secret 不进入 DOM、snapshot、日志或错误；
- 全局指令分区覆盖文件不存在、可编辑、超限禁用保存、保存成功、外部修改后的冲突（重新载入与覆盖保存）、含凭据不显示正文、太大或不能读取只给路径，以及没有用户主目录；中英文文案齐全；
- 左下账号入口在窄窗口、长姓名、重认证和 200% text 下仍可用。

### 19.6 内容状态

- 短文本和长文本流；
- 连续工具调用按 §7.2 分组，每组最多 20 次；展开后按 Host 顺序逐项显示有界摘要与可用详情；
- Bash 失败和长 stdout/stderr 使用有界预览；没有真实 Tool projection 时不显示假详情入口；
- Read 大量文件；
- Edit diff；
- one-time permission；
- permission 请求只针对当前 authority 未覆盖且执行层能兑现的决定；Workspace picker、Task profile、MCP/Skill authority 与系统授权不重复请求；
- capability 未验收时 Plan、plan approval、跨 Session 持久授权与 Output 完全不出现；File Changes 只在 Host `typedFileChanges=true` 时出现；
- File Changes 覆盖 created/modified/deleted/moved、applied/partial、同路径多记录聚合且底层身份独立、嵌套 Agent 记录、diff incomplete/redacted、观测不完整时有记录可审查及零记录隐藏、missing/corrupt/capacity、Task 切换 stale response，以及宽窗/窄窗、键盘焦点和无颜色状态；
- 回复里的文件覆盖图片、视频、文件三类及其顺序，生成媒体与成果去重，骨架只排定一次，可点击与不可点击的卡片，描述失败、路径脱敏、本轮更新、不能内联的图片与视频退为卡片，以及信息栏和执行详情的先后；
- 对应 capability 未来验收后，Plan 创建/更新、计划确认与 Output 的目标状态按各章节启用；
- 会话记录段覆盖：导入或打开的会话在首个 Run 之前、MetaCodes CLI 追加的轮次在两个 Run 之间和最后一个 Run 之后、后一个 Run 的指令被阅读计划放进前一个 Run exchange 时仍排在该指令之前、长段分页加载更早消息、读取失败与重试、空会话的空状态；
- 后台 Task 通知；
- Renderer reload 和视图重新同步。

### 19.7 权限策略

- Host 未发布 permission capability 时不显示模式入口；选择、费用与边界说明、评审状态、只读旧会话以及人工响应符合 §10；
- 默认 profile 只影响新 Task；Task effective profile 不可变，Run provenance、same-profile fresh/restore、Task archive/delete 和 Scheduled noninteractive 语义一致；已有 Task 不显示伪切换；
- `full_access` 文案明确保留 AgentCore 核心保护、操作系统权限、服务授权和进程身份边界，不宣称 root、Sandbox 或 Workspace trust；选择动作不再追加第二个确认 modal；
- 权限卡片只显示当前 request 支持的 once/Session choice，不显示跨 Session 持久授权；
- 权限卡每次只有一个智能紫主操作：默认为“允许一次”；仅当 request 提供 `allow_session` 时，在该主操作的分裂展开菜单中显示“本会话允许相同参数”。拒绝是视觉中性但语义清晰的独立操作，`deny_session` 如存在放在其自身展开选项中；不得并列多个紫色主按钮；
- 同一 Task 内出现与已解决 occurrence 相同的 tool binding 和 canonical arguments digest 时，卡片显示简短的“为什么又请求”说明，优先区分上次只允许一次、policy generation/candidate 已变化、Session grant 未恢复或无 Session choice。不显示 digest/rule ID 原值，不声称已证明真实 effect；
- stale、duplicate、expired 和错误 Task/Run/request 响应必须被拒绝；
- Renderer reload 后当前请求状态从 Host 恢复，已响应或取消的请求不得重新可操作。

### 19.8 交互与可访问性

- 键盘完整操作；
- focus 不丢失；
- 用户上滚时不强制自动滚动；
- 对话导航在 30 与 300 轮下位置、列内滚动与当前行可见正确，不压正文、不挡左栏拖拽手柄；已加载与未加载轮次跳转落点正确，等待中手动滚动取消；编辑后被取代的轮次消失；键盘路径可用且输入框 ↑ 照常；窄窗口隐藏；
- 每个 Task 在当前 Renderer 会话内恢复自己的阅读位置与 following-latest 状态，不泄漏另一个 Task 的位置；首次选择 Task 时定位最新内容；
- reduced motion；
- 状态在无颜色条件下仍可识别；
- 长英文、中文和 pseudo-locale 不溢出；
- `queued / running / waiting_user` 的可见 Stop 只出现在 Composer 发送位置；顶部命令栏不重复出现，`stopping` 阻止重复请求并等待真实 terminal；
- 右侧栏常驻开关可由键盘操作，无 Task 时也能独立开合；Task 切换、删除、目标失效不改变布局显隐或保存比例；任务信息纯图标、上下文压力提醒与审批定位入口可由键盘操作，缺少 pressure 时不显示上下文入口；Run 用量和历史 auto compact 不独立展示；
- 右侧只挂载活动标签的成果列表、文件预览或同 Run File Changes Review，非活动内容退出 DOM 并保留有效资源与视图状态；成果标签与精确文件标签可切换和关闭，关闭最后一个标签同步隐藏面板。顶部只保留任务信息和侧栏开关，文件树仅从侧栏内部入口按需展开；Review 保持明确 Task + Run 身份并直接呈现连续差异；Escape 隐藏侧栏并回到有效 opener；
- 文件菜单在图片、视频、文件卡片、正文链接、文件树、文件预览标签和右栏图片上都是同样五项，显示出来的图片最上面另有复制图片，菜单里的按键与滚轮不翻动它所在的对话；右键、菜单键与 Shift+F10 均可打开，弹出前没有请求，Esc 返回焦点；不可点击的卡片可聚焦、读出文件名与大小、不读成按钮；置灰原因、断连、取消与迟到结果分别验证；长文件名、200% 缩放与约 390 px 窄窗换行不溢出，粗指针下卡片不低于 44 px；
- 普通 Run start/terminal、新 pendingUi 和 usage revision 不自动开合右栏、不抢焦点；切换 Task 或对象失效不泄漏旧详情和已读取 bytes，晚到 Promise 不覆盖新对象；隐藏右栏保留当前 Task 会话，切换 Task 清空会话；
- 常规窗口收起任务列表后，一级导航、账号与命令栏入口仍可达。窄窗打开或关闭抽屉、切换页面与恢复桌面偏好分别验证。Task Panel 停靠态为中央工作面与 Task Panel 各保留至少 360 px；扣除一级导航和任务列表后的空间少于 720 px 时切换 overlay，低于 820 px 与抽屉互斥，低于 620 px 使用全宽 overlay。覆盖任务列表宽度调整、列表关闭、右栏停靠边界和超宽窗口。
- Windows Renderer 窗口按钮在根启动/连接失败表面与主界面均可见、键盘可达；最小化、最大化/还原和遵循 `close_policy = hide` 的关闭命中真实窗口，按钮区域不进入 drag candidate；

### 19.9 视觉与 Foundation

- `ui-design.md` 是唯一设计规范，品牌资产、token CSS、Foundation 组件与产品样式只作为实现镜像；
- 品牌 primitive 与本文逐字一致，不存在 `brand-*`、组件局部色板或其他平行视觉值；
- Foundation 组件只消费 semantic token；Tailwind bridge 不引入新值，产品 feature 不重建基础控件；
- 智能紫只用于品牌、关键动作、当前选择、焦点和真实活动路径；成功、等待、失败与删除保持独立语义并提供非颜色提示；
- 当前 Light 主题在桌面与约 390 px 窄屏下完成对比度、键盘焦点、长中英文、横向溢出和 reduced-motion 检查；未经同等验收不得显示 Dark/Appearance；
- 标志、应用图标与托盘图标保持同一基础几何和各自用途安全区；平台生成资产不得引入未经设计的渐变、阴影或材质；
- 普通页面不使用大面积紫色渐变、玻璃拟态、装饰性节点、粒子、3D 透视或游戏 HUD。
