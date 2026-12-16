# Changelog

本文记录 MetaWork 各版本显著的开发、架构、依赖与验证变更，不作为面向用户的发布说明。

格式遵循 [Keep a Changelog](https://keepachangelog.com/en/1.1.0/)，版本号遵循 [Semantic Versioning](https://semver.org/spec/v2.0.0.html)，真源是 `app.zon`。当前能力边界与验证状态以 [docs/validation.md](docs/validation.md) 为准。

## [Unreleased]

## [0.3.9] - 2026-12-16

### Added

- 应用内更新：启动时检查新版本并在后台下载，下载好后账号入口提示「重启以更新」；有任务在运行时，重启前先确认。macOS 上需要管理员授权的安装由你点「更新」开始，下载失败时点「重试」；关于页随时可以「去官网下载」。从 0.3.x 升到本版仍要手动安装，之后的版本可以在应用内更新。
- 可以在对话里让 MetaWork 列出、创建、修改、暂停、恢复和删除定时任务（`ManageScheduledTasks`）。列出不询问；创建、修改、删除每次按审批模式确认，不能「始终允许」，审批卡写明完整定义，修改时显示改前和改后。审批模式比当前任务宽的定时任务，在对话里只能暂停或删除。日期和时刻按系统时区理解；定时任务自己的运行不能管理定时任务。
- 可以在对话里让 MetaWork 添加、列出、删除 MCP 服务（`ManageMcp`，取代 `InstallMcpServer`）。你在对话里贴出的 env、header 值直接保存，缺的值在状态卡片上填写；同名服务上次没加成功时，再加会原地重试。列出不询问；添加和删除按审批模式确认，删除不能「始终允许」。
- 生成的图片和视频直接算这一轮的成果，不用再交付；只生成了图片或视频的回复也显示「查看全部成果」。升级前生成、没交付的图片和视频也会出现在成果列表里。
- 同一轮生成的多张图片、多段视频在对话里横排显示，单击放大查看或播放，可以用缩略图切换。单击对话里的文件直接在右栏打开；右栏文件列表可以搜索、按类型筛选，CSV、TSV 显示为表格。
- `ReadOffice` 能读 CSV、TSV（识别 UTF-8、UTF-16、GB18030）和 .docm、.xlsm、.pptm（宏从不运行）；隐藏的行、列和 Word 隐藏文字照常读出并标明隐藏；文件不存在、设了密码、内存不够各有说明。
- 第一次需要 Office 组件时，任务里出现下载卡片，写明版本、下载量和占用，你点「下载」才下载，可以取消、重试、修复或暂不下载；装好后点「继续」接着做。定时任务里组件没装好时，模型在回复里说明。
- 任务因 U 币余额不足失败时，提示「U 币余额不足」，可以「去充值」，当前对话和草稿保留。

### Changed

- 改用正式版身份 `com.metask.metawork`。这是第一个以正式身份发布的版本，只能下载安装包手动安装；第一次启动时把 0.3.x 的数据和凭据迁移过来：
  - Windows：安装时先移除旧版程序，数据和设置保留，装在原来的目录；登录、模型 Key、MCP 凭据保留。开始菜单磁贴、Windows 11「开始」固定项可能要重新固定，通知设置回到默认。静默安装 `/S` 装进原目录会失败（退出码 1），先运行旧版的 `uninstall.exe /S`，或用 `/D=` 另选目录。
  - macOS：先从托盘退出旧版，再把新的 MetaWork 拖进「应用程序」替换。数据从 `~/Library/Application Support/MetaWork Dev` 移到 `~/Library/Application Support/MetaWork/Data`，日志在 `~/Library/Logs/MetaWork`。需要重新登录 Metask；自定义模型 Key 和 MCP 手填密钥可以点「导入」（重开时每项在钥匙串对话框里允许一次），也可以重新填写；OAuth 连接器要重新授权；通知，以及「文稿」「桌面」「下载」里项目的访问权限要重新允许；模型在自动工作区里装的本地 MCP 服务要重新安装。跳过 0.3.8 直接升级的，语言跟随系统，自动错误报告按默认开启。旧的 MetaWork.app 如果还留在别处，请删掉。
  - 之前「记住」的操作授权要重新确认一次。
  - 开发构建仍用开发身份，Windows 上的数据也改放在 `MetaWork Dev`，不和正式版共用。
- 再次打开 MetaWork 时只激活已在运行的那个，不论版本是否相同，不再询问是否切换版本。
- 自动审核不再替你拒绝：它认为不该执行的步骤会弹出审批卡，写明理由，由你决定这一次。
- 审批卡去掉「始终拒绝」，已经记住的拒绝照常生效。只能允许一次时，卡片说明原因：命令会执行脚本或文件里的代码、自动审核认为不该执行，或卡片无法完整显示请求内容。Bash 命令直接显示在卡片上，过长时可以展开；审批卡背景比对话亮一级。
- 交付文件、取得 MetaWork 自带的 Python、生图不再询问；生视频、添加和删除 MCP 服务仍按审批模式询问。MCP 服务声明为只读的工具不再询问，参数涉及敏感位置时仍交给你；声明有破坏性的工具每次都问，不能「始终允许」。
- 全新安装时新任务默认「自动审批」（此前误为「人工审批」）。升级时，新任务的默认模式如果是「人工审批」，一次性改为「自动审批」；已有任务的模式和「完全访问」不变，之后再选「人工审批」会一直保留。
- Office：
  - 内置的 docx、pptx、xlsx 三个 Skill 合为一个 `office`，随安装包提供，默认开启。Skill 开关文件仍是 0.3.8 的格式：其他 Skill 的开关和工作区设置照旧，以前关过 docx、pptx、xlsx 的，`office` 也是开启的。
  - 凡是处理文件的 Python 脚本，包括读取和分析 Word、PowerPoint、Excel、CSV、TSV，都用 MetaWork 自带的 Python（`LoadPythonRuntime`），不再用系统 Python。
  - Office 组件不再带 pip，每个平台少约 8 MB；下载中断后再装只下载没下完的文件。0.3.8 里装过组件的，升级后要重新下载一次（约 35–39 MB）。
  - 旧版留下的 `builtin-office/` 和 `OfficeDependencies` 目录不再使用，也不自动删除，确认没有任务在用后可以手动删除。
- 生图默认不带水印。生视频默认模型改为 `seedance-2.0-fast`；视频下载失败时自动重新下载，最多 3 次，不重新生成、不重复计费。
- 应用图标和应用内的标志统一为紫色 ∞。
- 桌面端字号统一，对话正文、导航和会话名为 14 px；回复的标题、列表、表格排版调整，宽表格在表格内滚动。Windows 和 macOS 上当前任务名固定在对话区左上角；新建任务和已有对话的输入框等宽；运行中的执行记录更紧凑；账户菜单显示头像。
- 中文界面下 MCP 服务的状态说明显示为中文。
- 失败日志补全：文件操作、附件、设置、工作区、Skill、MCP 配置、模型、Office 组件、账户、反馈、收件箱、任务命令、后台任务、存储恢复、图片工具和自定义模型测试失败时，日志记下失败的阶段和原因；正常结果不再记成错误。
- Native SDK 升至 `0.11.1-fork.10`，Windows 可执行文件带上产品名和版本信息；Windows 上带 eXIf 方向的 PNG 按存储方向显示。
- 历史库 schema 从 28 升到 29（迁移 0029），MCP 配置 schema 从 3 升到 4（启动时迁移一次，服务保留），执行链路修订号从 14 升到 19。
- Renderer 把任务面板、Run、输入框和提交从 App 拆到各功能模块，Product owner 重构和 Native SDK 兼容层清理完成，行为不变。

### Fixed

- 打开含 MCP 管理过程的任务时，不再因为界面认不出这条记录而让所有任务停止同步；单个任务的详情出错时只隔离这个任务，可以切换或新建任务，原任务保留草稿并可以重新加载。
- 在对话里快捷添加自定义模型后，测试的总是刚保存的那个模型，不再停在「请到模型设置中核对」。
- macOS 上新建任务页的标志第一次就显示，不再要鼠标移上去才出现。
- 放大的图片点击周围空白处可以关闭。
- Word 文本框和移动修订里的文字不再重复读出。

## [0.3.8] - 2026-12-14

### Added

- 自动审核在后台进行，只有需要人决定时才弹出审批卡；对话里记下审核的结论、理由和用时，自动放行的步骤收成「自动处理了 N 项」；左栏显示有几个任务在等你确认。
- 定时任务遇到需要确认的步骤时，最多等 2 小时或等到下一次触发；没人回答就跳过这一步继续，结果里写明哪些步骤没有执行。
- 已有任务可以改选任何来源的模型，下一轮生效；可以直接在对话的模型菜单里添加并测试自定义模型。
- 模型菜单显示厂商图标，悬停时可以预览推理强度。
- 「立即运行」后直接打开这次开始的任务。

### Changed

- 读取 `.ssh`、浏览器资料、凭据库等敏感位置时，任何审批模式都先问你；网页抓取按站点授权。「始终允许」只在卡片说得清范围时提供，命令和参数收进「请求信息」。
- 失败的那一轮直接显示脱敏后的服务端错误，可以从「…」菜单反馈；从任务发起的反馈默认带上完整会话，发送前可以预览。
- 设置和输入框草稿改由应用保存，升级时自动导入原来的设置。
- `ReadOffice` 按行、段落或幻灯片返回，可以按工作表、范围或关键字读取。
- Windows 上照片按拍摄方向转正，过大的照片转成 JPEG 再发送。
- 技能页按宽度在单列和双列之间切换；更新 GLM、混元、MiniMax 的模型建议；Windows 任务栏图标恢复为透明底的紫色图标，卸载项显示发布者。
- AgentCore 升至 `0.22.0-fork.1`，Native SDK 升至 `0.11.1-fork.9`。
- 历史库 schema 从 22 升到 28（迁移 0023–0028），执行链路修订号从 11 升到 14。
- 正式版身份的迁移代码已合入，但本版仍是开发身份，升级时不迁移身份。
- Renderer 按功能拆分、Product owner 重构、Foundation 新增 fs 与图片模块，行为不变。

### Fixed

- 模型因为一张图片返回 400 后，同一任务后面的运行不再因为这张图失败。
- 模型目录还在加载时，消息等目录加载完再发送，不再提示「请登录 Metask」。
- 切换审批模式不再卡住；无人值守运行里没人回答的请求，重启后不再被当成你的回答。
- 运行交给内核后立即开始，不再偶尔要等下一次唤醒。
- 从 0.3.0–0.3.4（Inno）升级时，有别的应用在用 WebView2（新版 Teams、Outlook、Windows 11 小组件等）也不再卡在「迁移未完成」。
- Windows 上激活应用不再强制还原主窗口，任务栏最小化和托盘菜单不再被打断。
- 恢复和清理时，无法确认是孤儿的数据一律保留。

## [0.3.7] - 2026-12-10

### Added

- 可以在模型详情里选择推理强度，只对 Metask `/v1/models` 在 `capabilities.reasoning` 里声明了至少两档的模型显示。档位按模型记住，所有 Task 共用，存在 `reasoning-efforts.json`；每轮 Run 开始前通过 AgentCore `set_reasoning_effort` 生效。
- 主动反馈附上 `logs.zip`（日志目录里的全部 `.log`，超过上传上限时不附并注明），报告带上日志 session 标识；从任务里发起的还带任务和运行编号。
- 新增 `scripts/read-logs.mjs`：把日志目录或 `logs.zip` 里各进程的日志合成一条时间线，可以筛选，并标出被丢弃的记录和序号缺口。
- 新增日志事件 `input.waiting`（消息已收下、还没开始运行时在等什么）和 `task.recovery_started`。
- 技能页可以卸载共享 `.agents/skills` 里的个人技能，确认框说明对其他客户端的影响；内置技能仍然只能启用或停用。

### Changed

- 已有 Task 的 MCP 选择改为跟随用户配置，不再跟随可用性：服务暂时连不上、目录过期、OAuth 续期中或 `reauth_required` 时，保留选择和会话授权。缺席期间有新工具加入，仍整张替换，缺席服务的授权随之丢失。
- 去掉启动时的「上次异常退出」弹窗。开着自动上报时，上次非正常退出静默上报一次（来源 `crash` 或新增的 `abnormal_exit`），不带令牌和日志，开发构建不发。反馈入口统一命名。
- 反馈默认不附会话，去掉运行出错后询问是否附上会话的提示。
- 模型菜单改为贴着按钮弹出的紧凑列表，宽窗口下右侧显示已选模型的详情；只展示 Host 声明的能力。
- 左栏没有置顶项时隐藏「置顶」分组；全局技能页去掉工作目录下拉框；统一每一轮的结束状态、耗时和过程折叠的展示。
- Release 草稿的标题只写版本号。
- 没有新的历史库迁移，schema 仍为 22，执行链路修订号仍为 11；旧版本不读取 `reasoning-efforts.json`。

### Fixed

- 卸载技能时留下的备份不再出现在技能发现中，正常卸载后不再提示目录有问题。

## [0.3.6] - 2026-12-10

### Added

- 新增 Host 工具 `ReadOffice`，分页读取 DOCX、XLSX、PPTX；读取 Office 附件不再需要准备文档创作环境。新增构建依赖 Expat 2.11.0。
- 对话和项目可以置顶，左栏新增「置顶」分组，置顶由 Host 存进历史库。
- 反馈可以附上任务会话：模型出错后询问、在「反馈建议」里选择、崩溃上报时勾选，任务顶栏新增「报告问题」。上传前仍先预览，预览截断时注明上传的是完整内容。

### Changed

- 历史库 schema 从 18 升到 22，迁移 0019–0022 分别记录跨档审批切换、Run 预算原因、置顶和环境故障。用过 0.3.6 的数据再用 0.3.5 打开，历史不会加载，新任务也不会保存；回到 0.3.6 后照常。
- 执行链路修订号从 4 升到 11。
- MCP 服务的增删、停用和工具放行，从下一轮 Run 起对已有 Task 生效，进行中的 Run 不受影响。
- Run 预算统一，并计入附件和图片；超出时按原因拒收，保留草稿和图片。
- 品牌标志和应用图标更新；插件页改为左侧导航，技能分「系统 / 个人」，可以从技能详情带入新对话；左栏「项目」「最近」可以分别折叠。
- 首次调用工具前，主会话先写一条简短更新，只调用一次工具的任务也一样。

### Fixed

- 运行中切换审批模式，当前 Run 不再中止。
- MCP Streamable HTTP 只在会话失效或协议损坏时判死连接；判死后显示「连接已断开」，按退避自动重连，MCP 页也可以手动重连。
- AgentCore 因环境故障熔断时，Run 以「运行环境不可用」结束，并说明是连接器、工作目录还是命令出了问题。
- AgentCore 状态改放在 `<数据目录>/agentcore`，不再覆盖 `METACODES_HOME`，工具输出不再写进用户主目录。
- 只有文件、没有文字的草稿可以发送。
- Foundation HTTP：DNS 解析卡住不再拖住取消和退出；超时按「无网络进度」计算；响应截断不再当作成功；生图、生视频区分「未发出」和「结果未知」。
- AgentCore 升级至 `0.21.1-fork.1`：kimi 的流不再被误判为中断；请求里的图片超出预算时，替换最旧的图片后继续，不再停下。

## [0.3.5] - 2026-12-08

### Added

- 图片大图改为沉浸式查看层，附件和右侧栏图片共用。深色背景，不显示文件名（文件名只作为无障碍名称）。底部工具条可缩小、放大，并在「适应窗口」和「1:1」之间切换；滚轮以光标为中心缩放，放大后可拖动，双击图片切换显示模式，键盘支持 `+`、`-`、`0`。右侧栏生成图片的大图另有复制图片、另存为、在默认应用打开、打开文件夹，沿用文件菜单的命令和可用规则；附件大图只提供缩放。
- 对话中的生成图片：单击约 300 ms 后打开右侧栏，双击只打开大图，按 Enter 立即打开右侧栏。
- Windows 交互式安装和卸载遇到正在运行的 MetaWork 时，先征求确认，确认后请求应用正常退出。15 秒内没有退出，就强制结束安装目录中剩余的进程；仍被占用时，提示从系统托盘退出后重试。新版布局和 Inno 旧布局都适用；静默模式（`/S`）检测到应用运行时仍以退出码 2 结束。

### Changed

- Windows 安装包改由 Native SDK 生成 NSIS 安装器，仍按当前用户安装到 `%LOCALAPPDATA%\Programs\MetaWork`。从 Inno 版本升级时自动迁移：
  - 向导预选旧目录；
  - 先保护旧版 WebView2 配置，再卸载 Inno 版本，任务数据保持原位；
  - 迁移脚本在后台运行，不显示控制台窗口。
  
  签名命令写入 `app.zon`；发布构建需要 NSIS 3.08 或更高版本。
- macOS 正式包改由 Native SDK 完成签名、公证和 DMG 制作。打包前检查登录钥匙串已解锁，并且只有一个有效的 Developer ID Application 身份。
- Native SDK 升级至 `0.11.1-fork.8`：
  - Windows 上 WebView2 浏览器进程正常退出后，界面自动重载，不再一直白屏；
  - 安装中断后，可以重新装回同一目录；
  - 应用自己的对话框打开、关闭时，不再误报失活和激活；
  - DMG 排版不再依赖 Finder。
- 主视图引擎退出后的恢复由应用负责，并在日志中记录处理结果；连续退出时不再停在白屏。
- 生图默认使用 `qwen-image-3.0-pro`（目录中没有时沿用第一个合格模型），并对 Metask 请求显式要求可见水印。
- 文字选区使用独立的主题配色，浅色和深色主题都与界面协调；首页标题可以选中复制。左侧任务栏默认宽度改为 240 px，已保存的宽度偏好继续沿用。

### Fixed

- AgentCore 升级至 `0.20.0-fork.1`（ABI revision 31）。中文 Windows 的 Bash 代码页文本可直接显示，完整内联输出不再引导模型读取缺失的 artifact。
- 没有归到左侧栏项目的任务（自动工作目录），读取和刷新 Skill 时不再要求会话已恢复：重启后打开历史任务，发第一条消息前就能在 `/` 和「＋ → 添加技能」里选择 Skill，发送时先恢复会话再绑定。任务进入删除流程后不可读。
- 安装或卸载个人 Skill 后，输入框当前订阅的范围自动重新查询，不用重启或重开会话就能选用新 Skill。
- 输入框暂时读不到 Skill 时显示为不可用，不再提示「读取 Skill 失败」，也不再显示错误名。
- 斜杠菜单用方向键选择时，列表跟随滚动，让选中项完整可见；鼠标悬停改变选中项时不滚动。
- 左栏任务只在用户开始新一轮或 Agent 有结果时置顶；停止任务、按运行状态都不再改变它的位置。
- 新建任务的工作目录选择器只列出左栏项目，菜单的图标、分隔线和状态提示恢复正常。
- 选择菜单在触发按钮旁弹出，不再盖住按钮。

## [0.3.4] - 2026-12-06

### Added

- 工作目录选择器显示最近使用的手动目录，可展开全部并按名称、路径搜索。

### Changed

- 运行中显示 Agent 的工作：说明、工具组摘要（如「已读取 3 个文件 · 已运行 2 条命令」）和底部当前动作行按顺序显示，当前动作行只在正文流式输出时隐藏，不再被说明替代。运行中的工具组可点开，点开后才读取组内明细；有失败调用的组直接显示失败原因。整轮正常完成后仍收进「已完成」折叠。
- Skill 目录按范围读取：工作区摘要和常规快照不再携带目录、个人及管理页的 Skill 列表，输入框和技能管理页通过 `metawork.skills.readScope` 读取当前范围并共享同一次查询，最后一个读者离开时释放；启动、恢复和登记目录时不再扫描 Skill。技能管理页可在个人和目录范围之间切换并修改启用设置。
- 工作目录登记按目录身份、名称和路径的实际 JSON 编码字节准入，预算 1 MiB，并为已有目录可变的摘要字段预留增长空间，超额登记回滚。目录 Skill 槽按需分配，启用设置只受 512 KiB 文件大小限制。输入框只在 Skill 范围版本变化时重读，读取失败显示原因并可重试。
- 过程页读取 `metawork.tasks.process` 新增可选结束位置 `throughOrder`，工具组明细只读到该组最后一条记录，不再读出之后的整段过程。

### Fixed

- 运行中展开的工具组明细不再闪烁：刷新时保留已读到的内容，接受更新版本的页、拒绝更旧的页，展开的组最多每 500 ms 刷新一次，读取失败的版本不自动重试。
- 已完成的 Run 中本轮没有采纳的消息（排队消息、转到新 Run 的跟进、待重发消息）显示在回答之后，新消息不再出现在上一轮回答上方；没有工具组时，展开折叠后一轮回复不再被拆成两块。
- Skill 导入接受 Windows 工具打的 ZIP：反斜杠路径、零属性空目录，以及未标记 UTF-8 的 GBK 文件名（按整包判断编码，Windows 按系统 OEM 代码页解码，macOS 拒绝该包）。导出时非 ASCII 文件名在两个 ZIP 头中都设置 UTF-8 标记。

### Removed

- 移除 32 个工作目录的登记上限。

## [0.3.3] - 2026-12-05

### Added

- 单实例按构建转交：第二次启动随请求带上产品版本、构建提交、构建类型和可执行文件路径（协议 revision 2）。同一构建只激活已有窗口；打开另一个安装版时，主实例先恢复窗口，再询问是否重启切换，确认后由目标程序等原进程退出再接管。遇到 0.3.2 及更早的主实例时，新进程提示先从托盘退出旧版本。未成为主实例的启动写 `launch.<pid>.log`，启动头新增 `build_commit`；正式打包以 `-Ddistribution=true` 标记分发构建，并要求完整的构建提交。
- 接入反馈服务 `support.metask-ai.com`：可从设置 → 关于和账号菜单提交意见建议，附带版本与环境信息。
- 应用内更新的下载与安装实现：Windows 校验安装器的 Ed25519 签名后静默安装并重新打开，macOS 通过 Native SDK 更新器暂存签名的应用 ZIP。本版本清空更新公钥，应用内安装不启用，仍走浏览器下载，更新清单只发布 `downloads`。

### Changed

- 日志覆盖各 owner：任务运行与执行进程生命周期、Renderer 错误与 Bridge 失败、任务准入、压缩、恢复与权限评估、存储打开与健康、MCP 刷新、配置与授权、Metask 账号与模型目录、定时任务、HTTP 传输失败与统计、收件箱和更新都记为注册表中的类型化事件，带 `origin` 区分来源。旧日志适配层已移除，源码守卫禁止直接使用 `std.log`。
- 主会话要求模型在首次调用工具前简述做法，并在开始修改、完成阶段或发现影响后续做法的信息时说明进展。
- 运行过程按发生顺序呈现工具和思考，每组最多 20 个工具调用；本轮完成后收进一个「已完成」折叠，标题显示用时。思考正文和用时不进入对话；已处理的审批和自动评审记录不再显示，只显示用户拒绝造成的影响，Host 只在用户拒绝和等待人工审批处切分工具组。
- 流式更新按 Run 缓存阅读顺序和渲染结果，长历史任务的更新间隔不再随已加载的历史增长。
- 界面统一轻量排版和系统字体；技能与连接器归入「插件」，左侧导航图标常驻名称；首页、品牌图形与安装图标更新。回复中的交付文件、「查看全部成果」链接和成果侧栏重新布局，侧栏可点击中央空白处收起。
- AgentCore 升级至 `0.18.0-fork.2`，适配 ABI revision 30 扩充后的必需接口。
- Native SDK 升级至 `0.11.1-fork.6`，WebView 引擎进程退出后默认自动重载界面。
- CI：PR 默认运行静态检查和双平台 Node 测试，Native 测试和打包按改动的输入自动触发。

### Fixed

- 收件箱：自己群发、且已有多人已读的消息写入缓存时不再生成重复的回执键，会话不再显示“暂时无法读取这段会话”。消息缓存升到 version 2，升级时清空本地消息、会话和同步游标后重新同步；单行解码失败只把该条标为不可用，不再让整页失败。
- 全局搜索弹窗在视口中居中。
- 已有任务的审批模式菜单不再显示多余的说明行。

### Removed

- 移除对话中针对单次运行的「报告问题」入口、文件更改的三条通用提示和账户头像样式选择。

## [0.3.2] - 2026-12-03

### Added

- 应用日志：界面进程和执行进程各自写 JSON Lines 本地日志（Windows `%LOCALAPPDATA%\MetaWork\Logs\`，macOS `~/Library/Logs/MetaWork Dev/`），和数据目录分开；单个文件写满 5 MiB 轮转，目录总量超过 50 MiB 从最旧的归档开始清理。记录启动、托盘、窗口、单实例交接和退出事件；SDK 运行时 trace 关闭。

### Changed

- AgentCore 升级至 `0.18.0-fork.1`（ABI revision 30）。Windows 上通过 Bash 修改文件时，后台子进程不再闪出控制台窗口。含图片的对话切到纯文本模型后可以继续，历史图片以文字占位。取消单次工具审批后，同一会话仍可继续使用。
- AgentCore 只从 npm 平台包获取：开发、测试和打包直接使用 `node_modules` 中对应 target 的包，交叉 target 先执行 `npm run deps:target -- <target>`。移除 `.agentcore/` 暂存副本、四份 target lock 和 `AGENTCORE_BUNDLE_ROOT`，开发机上残留的 `.agentcore/` 目录可以删除。期望的 ABI revision 以编译期断言固定。
- 流式回复按块渲染，已定稿的段落不再重复解析，长回复的后半段不再越来越卡；`micromark-extension-gfm-table` 升至 2.1.2。
- 任务失败卡片只显示一句原因和一个操作，不再引用模型服务的原文。错误详情先显示本轮模型、结束时间和请求 ID，可以复制诊断信息，技术细节默认收起。
- 项目入口不再限制数量（原上限 16 个），手动登记的目录仍最多 32 个。
- Native 测试卡住时报告仍在运行的用例，并缩短 Native 测试图的关键路径。

### Fixed

- 查看图片时，视觉模型不再因思考用尽输出预算而返回空描述（预算提高到 8192 token，只在模型声明支持时关闭思考）；失败时区分服务拒绝、网络故障和输出触顶等原因。
- Windows 安装器或系统结束会话关闭应用后，下次启动不再误报“上次没有正常退出”。
- 日志目录不可写时，从托盘退出不再等满 5 秒。
- 界面连接结束时，执行进程会释放替界面保管的 Skill 目录租约，退出时 AgentCore runtime 能正常销毁。
- 定时任务正在启动或运行时点击“立即运行”，会说明不能运行的原因。
- Metask 目录中的 Claude、GPT、Gemini 和 MiMo 系列模型显示各自的图标。
- Windows 上隔离旧存储文件时不再可能卡住：打开文件时的非阻塞标记与打开方式保持一致。

## [0.3.1] - 2026-12-02

### Added

- 重新开放消息入口（MetaTeam 收件箱），只在配置了 MetaTeam 连接时显示。消息经 MetaTeam `/open/v1` 同步进本机镜像 `message.sqlite`，在前台看到后才标为已读；应用运行期间保持长连接 `GET /open/v1/events`，新消息、别处的已读和回执随即同步，长连接不在时前台每 10 秒轮询。
- 对话里提到的文件可以直接作为附件引用（Renderer 新增直接依赖 `unified` 与 `remark-parse`）。
- 不支持图片的文本模型可以按需查看任务里的图片。
- 自定义模型可以声明是否支持图片输入。
- 一次性定时任务可以选择日期。

### Changed

- AgentCore 升级至 `0.17.0-fork.3`（ABI revision 29）。Bash 改动的文件会出现在本轮文件修改面板；需要审批时，Core 识别的只读 Bash 搜索直接执行，写入命令仍需审批；Windows 装有 Git Bash 时优先使用它。模型的 token 上限按声明交给 AgentCore。
- Native SDK 升级至 `0.11.1-fork.5`。
- Product 历史库 schema 升到 17，记录上传附件的原件身份；旧版本打开新库会判为不兼容。
- 新增 Foundation SSE 解码合同 `metawork_http_sse`，按 HTML 标准解析事件流；MCP 的 SSE 帧还原改用它，流开头不完整的 BOM 按普通字节处理，不再立即判失败。
- 改进模型菜单和任务控件。

### Removed

- 移除“模型偏好未保存”提示。

### Fixed

- 任务运行中输入框只有空白时，停止按钮不再消失。
- 从托盘退出时不再崩溃，下次启动也不再提示“上次没有正常退出”。
- Metask 模型目录跟随当前账号，在前台刷新；模型模块出错不再影响其他模块。
- 上下文压缩后任务不再卡住。
- 失败提示只在能解决问题的页面给出设置入口。
- 睡眠唤醒后不再误判执行超时。
- 临时写入遵守用户明确的输出限制。
- 准备图片附件时界面不再卡顿；重试时复用已准备好的图片。
- MCP 的 Streamable HTTP 请求带上规范要求的请求头；非法请求头在连接前就拒绝。
- 复制用户消息时只复制文字。
- 审批不再先于它之前的会话事件出现。

## [0.3.0] - 2026-11-26

### Added

- 消息模块（MetaTeam 收件箱）已实现，入口暂时隐藏，不对外开放。
- 新增对话轮次导航栏，可跳到更早的轮次。
- 支持全局与项目 `AGENTS.md` 长期指令；项目指令只在明确信任的工作目录读取。
- Composer 可在一条消息里同时发送 Skill 与附件。

### Changed

- AgentCore 在所有构建中运行于独立执行进程，进程级故障不再带垮窗口；删除未接入的旧转发层。
- AgentCore 改从 `@zogien/agent-sdk` 获取，版本与 bundle 不变。
- Account 按完整合同重做登录、续期、退出与撤销；续期不再推进安全代次，退出会撤销服务端授权。
- 定时任务改为到点时判断能否运行：续期、登录、换账号或目录短暂漏列不再停用计划，只有自定义来源换 Key、改地址或协议、被删除时才停住。
- 会话成果改为显示在回复正文之后，移除单独的成果栏。
- 模型会主动交付用户需要打开的结果文件。
- 一轮 Run 保留全部工具记录，移除 32 条上限。
- 降低长历史每次保存的比对成本。
- 新增工作台导航栏，“关于”移入设置，账号菜单加入检查更新。
- 移除已落地的临时文档，重新组织契约文档。

### Removed

- 移除设置中的“工作目录”分区。

### Fixed

- 自定义模型 Key 从保存起即受遮蔽保护，不再触发安全代次推进；代次推进后图片与附件能恢复。
- MCP OAuth 按规范选择 scope 并说明失败原因；可按安装页的 http 地址安装 MCP。
- 非法 UTF-8 诊断不再使历史提交一直失败；会话关闭时不再因审批写入而断言崩溃。
- “另存为”不再在期限前提前失败。

## [0.2.14] - 2026-11-20

### Added

- Task 空闲时可编辑仍在可回退范围内的历史纯文本消息并重新运行；回退只影响对话，保留已生成的文件和已发生的修改。
- 新增 Task 项目归属与工作目录管理：调整项目只改变分组，保留实际目录与授权；新 Task 首次发送时按所选工作目录确定项目归属。
- 会话成果支持从已结束 Run 的 File Changes 登记已应用的新增或修改文件，并跟踪后续轮次的内容更新；Office 原文件可用默认应用打开，HTML 可在浏览器打开。
- Markdown 新增 `$$…$$` 与 `math` 围栏的 MathML 公式渲染，统一处理流式未闭合内容、失败回退与富文本复制。
- 新增 Host 致命故障记录与上次异常退出诊断，可关联构建身份、故障位置及受影响的 Run，供离线排查。

### Changed

- AgentCore 切换至固定的 `0.15.0-fork.1` npm 平台包，移除发布归档下载入口；Native SDK 升级至 `0.11.1-fork.3`。
- Windows Session 新增下载命令指引，优先使用 `curl.exe`；使用 PowerShell Web cmdlet 时要求 `-UseBasicParsing`，以减少旧版解析路径造成的阻塞。
- OAuth 公共编解码与 Storage 归入 Foundation，Account 和 MCP 复用同一套 OAuth 基础能力。
- Product 改为通过类型化接口调用 Agent，并新增有界双向调用协议及失联处理基础；正式执行仍在 Host 进程内，尚未接入进程隔离。
- 常规 CI 增加 Windows 安装器与 macOS `.app` 的无签名打包检查；Windows 打包移除体积基线维护，仅报告最终体积与摘要。
- 采用 MIT 许可证，并将许可证随安装包分发。

### Removed

- 移除 Composer 的“引用工作区文件”选择器及其专用输入管线。

### Fixed

- 修复跨架构打包生成 Renderer wire 时丢失目标架构与 macOS 图标编译工具校验的问题；Apple 时间戳请求瞬时失败时增加有限重试。
- Snapshot 传输缓冲区改为写入时按需映射，避免启动时触碰整块预留空间造成额外内存占用。

## [0.2.13] - 2026-11-16

### Added

- Composer 将附件、Workspace 文件和 Skill 统一到一个添加菜单；折叠侧栏也可直接新建 Task。
- Models 新增腾讯混元预设，更新 Kimi、MiniMax 和 GLM 预设，并按显示名称排列内置厂商。
- 图片附件新增缩略图和就地灯箱，草稿与已发送消息共用同一套预览体验，并可在重启后继续查看历史图片。
- 系统通知统一由本地化呈现层生成，以 Task 标题作为通知标题，并在点击后安全定位对应 Task。
- 新增 Windows 与 macOS 分层 CI，以及 tag-first 发布工作流；后者校验 tag 指向的精确提交、创建 Release 草稿，并运行双架构 Windows 无签名打包矩阵。

### Changed

- Task 变更操作明确限定影响范围；审批模式切换不再丢失排队输入，重复补发保持幂等，手动压缩前会续期 Metask 凭据。
- 既有 Metask Task 不再与创建时的登录会话绑定，重新登录后可原位继续；Provider 失败会展示已知原因，并在确认余额或额度不足时提供充值入口。
- Foundation 新增有界共享 HTTP 执行层，统一供 Metask、MCP、Completion 和更新检查使用，并向更新检查返回失败阶段与原因。
- AgentCore 升级至官方 `0.15.0` / ABI revision 28，并为 Agent stream 启用有限重试预算；Native SDK 升级至 `0.11.1-fork.2`，同时刷新 Windows 与 macOS 的 x86_64/ARM64 bundles。
- Windows 系统通知从托盘气泡改为系统原生 WinRT toast，应用身份由 Native SDK 在运行时注册；来源名因此显示为 MetaWork，不再是内部标识符。
- 正式分发改用 `ReleaseSafe`；Windows 安装器固定使用 Inno Setup 7，整包体积由阻断 Gate 改为按同架构上一版本报告增量。
- 限制 Host 自建线程与 Control worker 的栈空间，并新增生产内存增长验证入口。

### Fixed

- 修复执行前被拒绝的输入无法恢复、未知提交结果无法按 Host 回执收口，以及未分类失败错误引导到模型设置的问题。
- 修复 Windows 非 ASCII 项目路径无法打开、主窗口图标缺失，以及卸载后通知 AUMID 残留的问题。
- 修复自动更新检查丢失服务器响应诊断、失败后下一次检查调度过晚，以及下载预检拒绝原因不明确的问题。
- 修复附件暂存为一次传输持有多个目标句柄的问题。

## [0.2.12] - 2026-11-11

### Added

- 普通 Task 现在可以通过 `GenerateVideo` 调用 Metask 模型生成短 MP4。成片会保存到当前 Workspace，并直接显示在对应回复中，支持播放和文件操作。
- 定时任务新增基于 IANA 时区的日历规则，支持每日、每周多日和每月多日期执行；时间编辑、任务管理和运行历史界面同步重做。

### Changed

- AgentCore 执行边界进一步收紧：分别记录 Stop 意图、abort 回执与实际终止结果，根据终态事实和 Session 健康度决定是否复用，并保留合法的段外输出与 Host 故障原因。
- Task、Workspace、Schedule、Attachment 和 MCP 的运行推进与恢复职责进一步明确；排队输入、审批进度和终态输出由 Task 自身管理，单个 Schedule 故障不再影响其他 Task。
- MCP 页面更名为“连接器”。手动添加 HTTP 服务时会在保存前进行隔离验证，OAuth 登录则延后到配置确认之后；服务列表、详情和编辑流程也同步简化。
- Skill 页面调整为全局个人 Skill 管理入口，统一提供导入、启停和健康状态；项目 Skill 仍由已授权项目中的 Task 自动发现，内置 Skill 也会明确标识。

### Removed

- 连接器页面不再提供“粘贴配置”和 JSON 导入表单。
- Skill 页面不再提供 Claude/Codex 兼容目录开关和项目范围管理，也不再自动发现这些工具的专有目录。

### Fixed

- 修复定时任务在触发准入、已消费触发点重放、重启恢复、权限失败隔离和瞬时凭据读取方面的问题。
- 修复排队输入可能抢占审批恢复、Run 终态交接与反馈不一致，以及确认型历史提交可能被普通投影延迟或覆盖的问题。
- 修复自定义模型无法保存时看不到原因的问题；对于包含版本路径的 Base URL，新增 Chat Completions endpoint 选项。
- 修复全局搜索的键盘导航、焦点和分页；同时修复 Workspace 文件链接无法打开、侧栏状态恢复、代码复制按钮遮挡、快速连续召回输入历史和退出登录确认等 Renderer 问题。

## [0.2.11] - 2026-11-07

### Added

- 项目和 Task 行新增快捷操作，支持从项目菜单或 Task 信息直接在系统文件管理器中打开工作目录，并保留项目展开状态。
- New task 在尚未选择工作目录时即可发现并选择已启用的内置或个人 Skill，首次发送后在新建的 Automatic Workspace 中执行。
- MCP 设置支持导入严格的 `mcpServers` JSON 配置，逐项检查并复用现有添加流程，不采纳外部配置中的自动授权声明。
- 用户在 Task 中提供 MCP 安装链接后，Agent 可发起结构化安装，由 Host 完成凭据或 OAuth、连接、工具发现和首次精确授权，并在 Task 与 MCP 页面展示真实进度。

### Changed

- 移除项目现在只移除左栏快捷入口，不再停止或隐藏已有 Task、撤销目录授权或删除本地文件；重新添加同一目录可恢复入口。
- 自动审批扩展至 builtin、Host 和 MCP 权限，审批记录归入执行详情；同一 Run 连续第三次自动拒绝时仅将当前请求转交人工处理。
- AgentCore 升级至官方 `0.14.0` / ABI revision 26，并刷新 Windows 与 macOS 的 x86_64/ARM64 bundles。

### Fixed

- 修复 MCP 跨平台路径和结构化参数保真、进程启动与关闭诊断，以及安装提议提示可能失真或残留的问题。

## [0.2.10] - 2026-11-04

### Added

- Composer 支持在当前 Task 中使用上下方向键召回已确认接收的普通文本输入，并在重启后复用仍保留的历史。

### Changed

- 账号、连接、模型、Workspace、Task 和定时任务的操作反馈改为绑定各自业务上下文，避免无关状态变化覆盖当前结果。
- New task 必须显式选择模型；最近确认的选择仅作为新任务起始偏好，既有 Task 和定时任务继续使用各自保存的执行目标。
- Composer 统一普通文本与 Skill 参数的输入法安全提交规则；运行中按两次 `Escape` 才请求停止，鼠标点击仍可直接停止。
- 每条用户消息最多接收 8 个附件，超量批次在复制前整体拒绝，并与共享暂存容量分开计算。
- 文件选择、另存为、MCP 确认和 OAuth 授权改为可取消的异步原生对话框；Native SDK 升级至 `0.11.0-fork.5`。
- MCP 连接器按运行成员共享并持续收敛配置，增量应用、超时、HTTP 流恢复和无效启动记录隔离使用统一生命周期。
- AgentCore 切换至官方 `0.13.0` / ABI revision 26，并刷新 Windows 与 macOS 的 x86_64/ARM64 bundles。

### Fixed

- 修复事件队列或展示容量压力可能污染 Session、改写真实 Run 结果或丢失工具回执与文件变更完整性的问题。
- 修复 MCP OAuth grant 恢复、认证拒绝、过期准入和应用失败可能无法正确收口或恢复的问题。

## [0.2.9] - 2026-11-01

### Added

- Task Panel 新增按需展开的工作区文件树，支持分层浏览、键盘导航、刷新及文本和图片预览。
- Models 设置支持添加、编辑、测试和删除用户模型；任务输入区统一列出已就绪模型，并显示本地厂商品牌图标。
- Skill 中心支持从 `.skill`、`.zip` 或目录导入，以及导出、重新导入和卸载受管 Skill。
- Run 新增模型等待、思考、输出、工具调用和收尾等活动状态；脱敏后的模型错误随历史保存，并提供对应恢复提示。

### Changed

- 调整会话阅读区、消息、Composer 和历史导航的排版与操作层级。
- Skill 在后续交互 Run 前自动采用最新目录；Office Skills 合并共享资源，并补充 XLSX 验证、PPTX 收尾检查及 Windows 归档导入修复。
- Metask credential 支持续期而无需重建 Session；AgentCore 升级至 `0.13.0-dev+723af0baee8d` / ABI revision 26，并刷新全平台 bundles。

### Fixed

- 修复 HTTP、图片生成、MCP、OAuth 和主循环唤醒在并发取消时可能遗留等待或形成死锁的问题。
- 修复 Manual Workspace 无法安全移除、项目与 Task 右键菜单行为不一致，以及用量热力图月份标签错误的问题。
- 修复审批上下文丢失或超出容量，以及模型失败后文件观察状态未正确收口的问题。

## [0.2.8] - 2026-10-28

### Added

- 设置新增“已归档任务”，支持搜索、查看只读历史、恢复和删除；归档成功后提供撤销与查看入口。Task 现在无需先归档即可直接删除，活动中的 Task 可以一次确认停止并删除，Workspace 中的真实文件保持不变。
- 分发构建新增正式版本检查：后台和手动检查官方 manifest，在左下角提示新版本，并通过“关于 MetaWork”按当前平台与架构把下载交给系统浏览器；不自动下载、安装、重启或切换目标。

### Changed

- Product 历史改用类型化 SQLite schema、原子事务和有界分批读写，保留旧历史恢复，并提高大型 Task、Run 集合和积压提交的容量；credential 清洗与持久确认纳入同一恢复边界。
- 全局搜索改为 Host 端有界分页查询，覆盖 Task、用户指令、完成消息和 Output 文件名；使用固定 Unicode 大小写折叠，并在历史变化或安全失效时使旧游标失效。
- Task 重命名改用独立对话框，不再占用标题栏进行内联编辑；提交失败或结果未确认时在原对话框内保留草稿和反馈。
- 审批卡片改为直接展示可读的动作、目标、完整脱敏内容和真实转人工原因；自动评审使用当前请求及已确认采纳的近期用户上下文，并受有界执行与取消预算约束。
- Run 执行资源与已恢复历史分离，空闲 Session 可以在容量压力下回收；容量暂时不足时发布明确状态，并只在用户显式操作后重试。
- AgentCore 升级至 `0.11.0-dev+e75ad43c4557` / ABI revision 24，并刷新 Windows 与 macOS 的 x86_64/ARM64 bundles。
- Metask 模型目录、执行与 OAuth 端点迁移至 `www.metask-ai.com`。

### Fixed

- 修复定时任务在执行配置变化或使用 Custom Provider 时可能错误触发、丢失待处理执行或被重叠状态持续阻塞的问题；通知和管理动作现在始终指向真实 Task，并明确呈现恢复结果。
- 修复 MCP 主动刷新造成短暂准入中断的问题；刷新改用独立控制容量和有界恢复，不再受等待审批的 Run 阻塞，也不再用配置应用失败覆盖单个服务的健康状态。
- 修复 Office 资源校验错误依赖生成器版本，避免生成器升级使内容未变化的已发布资源失效。
- 修复文件预览标签尚在等待聚焦时关闭 Task Panel，迟到的聚焦回调可能把焦点移到无关控件的问题。

## [0.2.7] - 2026-10-24

### Added

- 内置 DOCX、PPTX 与 XLSX Office Skills，并为 Windows 与 macOS 的 x86_64/ARM64 目标锁定私有 Python、Node 和文档库输入；依赖经现有 Shell 与权限链按需准备到应用私有目录，不依赖或改写系统解释器。各目标的真实桌面与正式分发证据仍以验证规范记录的边界为准。
- Run 的可信文件交付记录新增“检查文件”“定位文件”“另存为”和“继续修改”操作；每次操作都重新核验当前 Workspace 授权与实际文件字节，另存通过系统对话框原子发布，目标路径不会进入 Renderer。
- 新增模型首次设置与不可用状态的引导界面，根据实际 Account、Provider、模型目录和持久化状态提供登录、配置、重试或恢复入口。
- Task 会话为用户消息、Agent 输出和生成图片新增持久化呈现锚点，分页、恢复和增量刷新保持稳定阅读顺序。

### Changed

- 消息信息栏统一使用实际模型元数据，不再由不同消息类型各自拼接模型说明。
- 更新 MetaWork 标志、字标、应用图标与托盘图标，并为 Windows 主包增加体积和资源预算检查。
- Native SDK 升级至 `@zogien/native-sdk 0.11.0-fork.4`，窗口顶部缩放改由 SDK 原生能力承担。

### Fixed

- 修复 Metask 凭据续期时未保留等待消息，以及模型目录变化后 credential authority 未随新授权推进的问题；既有 Task 已持有的执行 binding 不被追溯替换。
- 修复 Windows 升级时托盘驻留 Host 未退出便替换运行文件的问题。
- 修复复制操作和时间戳作用到错误消息，以及旧历史图片与末尾用户输入顺序不稳定的问题。

## [0.2.6] - 2026-10-21

### Added

- Task 现在可以持续接收有效的文本、Skill 和已完成 staging 的附件消息，不再因当前 Run 的启动、停止或收尾阶段拒绝普通发送；消息按 Task 顺序等待，只有普通文本可以作为当前 Run 的插话，Skill 和附件留待后续 Run。Stop 只取消当时已有的等待消息和当前 operation，之后提交的新消息继续保留。
- Agent Runtime 新增固定的 `GenerateImage` Host Tool 桌面执行链：每个 Run 从当前 Metask 授权解析图片模型，按权限、并发、容量和取消边界生成一张 PNG、JPEG 或静态 WebP，并保存到所属 Workspace；失败或结果不确定时禁止自动重试。该能力仍处于内部测试阶段，图片模型设置尚未向用户开放，正式服务与发布验收尚未闭合。
- Host 生成图片可以在所属 Run 中内联显示并打开完整预览；文件预览新增静态 PNG、JPEG 和 WebP 原图读取，通过有界临时授权和分块传输交付，不把原图复制到 Snapshot、产品历史或额外磁盘缓存。

### Changed

- Renderer 产品数据面改为按消费范围读取版本化视图，并按页补充 Task 历史；缓存复用、权限失效和范围替换由 Host 明确控制，不再要求先运输全部 Task 正文，同时保留阅读位置和已打开面板状态。
- 插话统一呈现为普通用户消息，不再显示采纳、接续或转入等内部状态；等待消息转入执行后仍只显示一次。
- AgentCore 升级至 `0.11.0-dev+9c2f68671198` / ABI revision 24，并刷新 Windows 与 macOS 的 x86_64/ARM64 bundles。

### Fixed

- 修复审批恢复在历史写入完成后未继续收口，以及长回复可能撑出中央阅读列的问题。
- 修复图片生成的 JPEG/WebP 结果、模型图片能力传递、费用事实、取消与清理竞态，并确保拒绝或结果不确定时不会隐式重试。
- 修复分区视图刷新时历史连续性、阅读锚点、已提交命令对账、Account 图片凭据识别和安全撤权不稳定的问题。
- 修复单实例启动期间激活请求过早接纳或唤醒丢失，以及图片预览失效后的重试、拒绝原因保留和 shutdown 资源收口问题。

## [0.2.5] - 2026-10-18

### Added

- 既有 Task 现在可以在保留 Task、Conversation 与历史身份的前提下切换其已选 Provider 内的模型；模型选择独立于实际 Session 和历史 Run 持久化，并在后续 Run 前应用。
- Run 进行期间可以直接提交文本插话；消息以普通用户气泡保留在提交时对应的输出位置，并显示等待采纳、已采纳、本轮未采纳或结果未知状态。
- Run 正常完成并收尾后，已确认未采纳的输入会按提交顺序合并进入一个真实的后续 Run；消息只显示一次，并可从来源定位后续 Run。停止、失败、中断、结果未知、取消或重启不会触发接续，转入也不代表后续 Run 执行成功。Skill Run、Skill 草稿和附件草稿不支持插话。该机制取代 0.2.4 的下一轮排队输入。

### Changed

- 模型选择器按 Task 已选 Provider 限定候选项；Task 信息与历史 Run 分别显示目标模型和实际执行模型，并简化选择器标签和提示。
- Task 模型重绑定与分离状态恢复使用已提交的模型来源，并按原有能力与当前授权的交集恢复 MCP、Skill 和权限；失效能力安全收缩，不回退到全局默认配置。
- Agent 日期与时区上下文改由 AgentCore 生成，Host 不再维护平行的时间上下文实现。
- AgentCore 升级至 `0.11.0-dev+68ac95c2d42b` / ABI revision 24，并刷新 Windows 与 macOS 的 x86_64/ARM64 bundles；Windows 正式目标由 GNU 切换为 MSVC。
- Native SDK 升级至 `@zogien/native-sdk 0.11.0-fork.3`，Windows 最小化、最大化、还原和关闭操作改由 SDK 原生窗口控制 API 承担。

### Fixed

- 修复审批 checkpoint 错误依赖 Task 当前模型，以及模型切换和分离状态 Task 恢复中的模型意图映射问题。
- 修复插话在历史投影中丢失身份标识、接续后的用户消息重复显示，以及接续取消范围和失败提示不准确的问题。
- 修复传输恢复期间本地草稿无法继续编辑，以及活跃 Run 下 Skill 草稿的不可用原因提示不准确的问题。

## [0.2.4] - 2026-10-17

### Added

- Run 进行期间可以排队一条文本或 Skill 输入；绑定 Run 正常完成并收尾后自动按普通准入启动下一次 Run，支持查看、编辑和撤回；非正常结局或准入失败时保留为待处理，应用重启后不恢复。
- Composer 支持直接粘贴剪贴板图片，并复用现有附件接收、校验、取消与草稿生命周期；不主动读取系统剪贴板，不插入同次粘贴的 HTML 或文字表示，也不自动发送。

### Changed

- New task 可以直接选择已有且仍获授权的 Manual Workspace；系统选择器只用于新增或重新授权目录，Automatic Workspace 统一显示为“默认”。
- 审批模式界面文案调整为“自动审批 / 直接执行”并压缩选择器说明；权限、额外用量与存疑转人工语义不变。
- Agent 时间上下文只传递本轮日历日期与时区信息，不再包含具体钟点。
- Renderer Bridge 的两类共享 wire 结构改由 Host 类型生成；开发启动与构建改用隔离、成对产物，避免跨语言合同漂移和旧产物混用。
- Native SDK 切换至维护版 `@zogien/native-sdk 0.11.0-fork.2`；System WebView 标题栏拖动改用 SDK 原生声明区域，移除应用自有手势与拖动兼容路径。
- Windows 与 macOS 的 x86_64/ARM64 AgentCore bundles 统一刷新至 `0.6.0-dev+4e826cef9799` / ABI revision 19。

### Fixed

- 修复提交输入时可能丢失 Composer 焦点或草稿的问题。
- 修复已保存 Manual Workspace 恢复后仍重复要求目录选择，以及 Renderer/Host Snapshot 对 Compact 阶段、附件可用性和合同差异的处理不一致。

## [0.2.3] - 2026-10-14

### Added

- 既有 Task 现在可以在同一 Session 中切换“人工审批 / 自动评审 / 完全访问”，保留 Task、Conversation 与历史身份，并以持久化的 approval revision 防止陈旧或重复提交；旧的“以完全访问继续”successor Task 流程已移除。
- 附件新增 DOCX、XLSX、PPTX 与 ZIP 原件支持；内置本地 Office Skills 和有界归档资源，通过既有 Skill/Bash 路径完成读取、编辑、校验与解包，不引入通用文档输入协议。
- 含未知字段但仍可校验的已保存 Task 现在以只读状态打开；当前版本完全无法读取的记录继续原样保留，并在左栏说明未打开的 Task 数量。

### Changed

- AgentCore 升级至 `0.6.0-dev+c4b0af79fe20` / ABI revision 19，并刷新 Windows 与 macOS 的 x86_64/ARM64 bundles。
- Metask 模型目录以声明的 endpoint protocol 作为准入真源，完整保留输入模态与根级 token limits；不可用的既有模型 intent 保持可见，并提供当前合格替代项。
- Composer 附件统一为异步批次接收协议，系统选择器与拖放共享预留、传输、取消和草稿移除生命周期。
- 托盘退出不再显示额外确认，仍按既有 shutdown 流程安全收口。

### Fixed

- 修复 Workbench snapshot 刷新可能无界等待或接纳旧 generation、同步恢复动作未稳定保留在命令栏，以及启动失败与已提交结果显示不准确的问题。
- 修复附件不完整读取、Windows positional I/O、跨草稿移除、批次取消和关闭竞态，确保未完整传输的文件不会发布、Task 原件不会被迟到操作误删。

## [0.2.2] - 2026-10-10

### Added

- Agent Session 新增固定的 MetaWork 产品身份；每次普通文本或多模态 Run 都注入重新采样的系统时间、UTC offset 与平台时区 identity，不改写用户输入或产品历史。
- 左栏新增 Manual Workspace 项目导航，在保留全局 Task 列表的同时按项目展示同一批 Task。

### Changed

- 升级至 AgentCore ABI revision 18，并将 Windows 与 macOS 的 x86_64/ARM64 bundles 刷新至 revision `eeff8dc69607`，接入 Session prompt profile、per-Run context blocks 与新版 typed input 合同。
- Composer 输入框随内容扩展且不再截断草稿；超限草稿保持可编辑并禁止发送。单个受支持附件上限提高至 100 MB，Run 接纳后的原件由 Task 持有，可跨重启与 Conversation 恢复继续读取，并随 Task 删除。
- Metask OAuth scope 对齐已部署的 `read model:invoke` 合同；scope 按集合校验，callback 接受不改变身份与 issuer policy 的扩展参数。

### Fixed

- 修复 refresh token 轮换在发送前失败、结果不确定、重启与 Host shutdown 下的恢复：仅在可证明请求未发送时重试，无法证明安全时跨重启保持阻断，并保留可达的登录入口。
- 修复 Task 删除在 Session 真正关闭前完成、Conversation coverage 在取消或 worker failure 的 terminal barrier 处错误纳入，以及 Run 时间采样未及时响应中断的问题。

## [0.2.1] - 2026-10-08

### Added

- 新增“人工审批 / 自动评审 / 完全访问”三档 Task 审批模式；自动评审对当前内置工具请求给出一次性建议，失败、超时、证据不足或参数不透明时回到人工处理，并随 Task 和默认设置跨重启恢复。
- 新增权限请求诊断与审批来源记录；Manual Workspace 可在当前 Run 终止后创建独立的“以完全访问继续”Task，不继承 Conversation、待处理请求或 Session grant。

### Changed

- 新安装默认使用自动评审；审批卡仅在仍需人工决定时显示，自动处理结果保留为可追溯记录，并完善窄窗口与键盘操作。
- Metask OAuth callback 改为每次登录绑定由 OS 分配的 loopback 动态端口，并在授权与 code exchange 中使用同一个 redirect URI。

### Fixed

- 修复 macOS x64 应用签名可能破坏主程序内容的问题，并新增 deployment target、Mach-O section 与最终 DMG 内应用的一致性验证。

## [0.2.0] - 2026-09-26

### Added

- Metask OAuth 授权现在直接用于模型目录和模型调用；token 只通过绑定 authorization generation 的有界 lease 传递，并作为 transient execution credential 使用，不进入持久化或投影。
- Account 设置新增最近 53 周的每日 Token 使用与已记录费用热力图，支持日期明细、显式刷新和 stale 数据保留；充值动作由 Host 打开固定 Metask 页面。

### Changed

- Metask OAuth authority、token 与 Userinfo 合同切换到 `app.metask-ai.com`、client `metawork` 和 `openid profile email` scope；登录 identity 改由严格校验的 Userinfo 建立。
- 账户用量改用同一 OAuth gateway token 请求 `app.metask-ai.com/v1/usage/stats`；不再调用 `napi.metask-ai.com` 的旧 `/api/v1/auth/me` 与 `/api/v1/usage/dashboard/*`，也不展示当前合同无法取得的余额、今日或累计摘要。
- Metask 模型调用固定使用 Anthropic Messages `/v1/messages`，模型目录与调用 credential 均来自当前 OAuth 授权。
- 移除 Metask API Key 选择及对应 Bridge command；Models 设置统一为 `Provider → 默认模型` 流程，Custom Provider credential 继续由独立 Providers 设置管理。
- 刷新 macOS 与 Windows 的 x64/ARM64 AgentCore bundles 至 revision `95980e10aadd`。
- macOS 图标打包在既有 Xcode 26.6 基线外，新增对精确 Xcode 27.0 `actool` 的支持。

### Fixed

- 修复 OAuth 回调端口与 Metask 已注册 redirect 不一致的问题，固定使用 `http://localhost:13090/auth/metask/callback`。

## [0.1.12] - 2026-09-21

### Added

- 新增安全外部链接打开机制：Agent 回复中的 HTTP(S)/mailto 及 Markdown 文件预览中的 HTTP(S) 链接由 Host 交给系统处理，并在原位置反馈失败。
- 新增终态 Run 耗时持久化；当 Run 包含 Tool 时，在“执行详情”中显示最终耗时。
- 建立 Product 历史的 SQL schema 与有序迁移验证基线；生产持久化仍沿用既有 framed history。

### Changed

- 移除应用级 Account Gate：无论登录状态均进入 Workbench；未登录时保留本地历史，账号状态仅在账号入口与设置中呈现。
- Tool 详情改为展示 Host 为内置 Tool 投影的语义化证据，Edit/Write 路径可直达同一 Run 的文件更改审查。
- System WebView 标题栏手势收口到实际标题栏节点的浏览器事件，Host 仍按原生窗口事实复核授权。
- 优化侧栏开合动画、Task Panel 空态，以及关闭最后一个对象标签后的显隐与焦点恢复。

### Fixed

- 修复 Metask 资料字段不完整时错误阻断登录；用户名、邮箱、手机号和并发额度改为非阻断的可选投影，并新增脱敏手机号提示。
- 修复中断尾部或 `poisoned` Session 导致既有 Task 无法安全继续的问题；持久化 Conversation coverage，并保留未纳入恢复上下文的历史。

## [0.1.11] - 2026-09-18

### Added

- 新增 Automatic Workspace 根目录设置，支持选择、恢复默认和重试；仅影响后续新建 Task，不迁移既有 Workspace。
- Task Panel 新增对象标签会话，可并行保留多个文件预览和一个 File Changes Review，以及各自的加载结果、模式与滚动位置。
- 新增已发送用户输入的复制操作和 Product 记录的提交时间显示。
- Windows 标题栏支持原生双击最大化与还原。

### Changed

- Workbench 改用比例列布局，优化侧栏密度并压缩账号菜单。
- 收口 System WebView 标题栏手势路由：Renderer 仅声明 DOM 候选，Host 依据原生窗口事实授权。
- 明确 Native SDK upstream-only 策略：仅消费官方固定版本与 public API，未覆盖能力按已登记 capability gap 管理。

### Fixed

- 修复 Windows System WebView 顶边无法原生缩放及相关绘制、输入生命周期问题。
- 修复 Task Panel 隐藏或切换时对象会话丢失、Review 替换后状态残留及意外宽度上限。
- 修复纯文本复制缺少显式 `text/plain` MIME 写入路径的问题。
- 修复 Windows 应用图标白底，改用透明 ICO 资源。

## [0.1.10] - 2026-09-15

### Added

- 新增 Metask Account 用量摘要，展示 U 余额、当日与累计 Token/费用、按上海自然周排列的每日用量热力图，以及脱敏邮箱、并发额度、手动刷新和充值入口。
- 新增 Agent 回复与代码块复制；支持多格式剪贴板时一次写入原始 Markdown 和安全 HTML，明确不支持时回退为完整 Markdown；回复末行同时显示 Product 记录的完成时间。
- 文件预览新增行号和有界语法高亮；未知格式、超限或高亮失败时保持完整纯文本。

### Changed

- 流式 provisional output 从首批安全字节开始按 Markdown 呈现，并在后续定性和运行状态更新时保持同一 Assistant 内容块。
- 移除独立 Permission 设置；New Task 中成功创建时所选的 PermissionProfile 直接成为后续默认值，既有 Task 仍保持创建时的只读策略。
- MCP static/client secret 改由 Renderer password 表单经专用 typed Bridge command 交给 Host 安全存储，删除原生 secure-input 兼容层。
- Tool 详情改为在所属过程行内展开，并进一步收紧 Task 列表密度与终态呈现。
- 刷新 Windows AgentCore bundles。

### Fixed

- 修复 Conversation 恢复后提交仍使用旧 binding epoch，导致后续指令被错误拒绝的问题。
- 修复 Skill 文件事务恢复、损坏 store 原子重建，以及 Workspace identity 复用可能造成的策略错配。
- 修复 Windows runtime stage 和安装包缺少 canonical 托盘图标的问题。

## [0.1.9] - 2026-09-13

### Added

- Skill 中心新增 Claude 与 Codex 兼容来源开关，可分别启用对应的个人目录和全部已授权 Manual Workspace 固定目录，并支持持久化选择与异常恢复。
- 新增 Run 已用时和有界的可读 Tool 证据，在不推断进度或模型意图的前提下展示当前执行事实。
- 新增 Task 完成回执，仅在最新一次成功完成尚未被用户实际看到时显示未读提醒；确认状态随既有 Task 持久化边界保存。
- 新增“关于 MetaWork”对话框，展示产品身份、Metask 开发者归属和构建版本。

### Changed

- File Changes Review 改为按文件聚合的连续差异文档，支持文件级折叠与渐进式按需读取，同时保留底层记录顺序。
- 统一 PermissionProfile 的界面表达，明确“请求批准”和“完全访问”的边界、默认值、单 Task 覆盖与既有 Task 只读语义，并移除重复确认。
- 简化 Task 列表状态和文件预览界面，移除重复的元数据标签与冗余框架。

### Fixed

- 修复 macOS 安装包未完整部署 AgentCore runtime assets 的问题。
- 修复同步失败与停止请求反馈不准确的问题。
- 修复 recorded diff 行号和语义样式丢失的问题。
- 修复 Automatic Workspace 错误携带 Skill catalog，以及个人兼容 Skill 来源查询缺失的问题。

## [0.1.8] - 2026-09-10

### Added

- 新增 Composer 文件附件，支持通过系统选择器添加 PNG、JPEG、WebP 与 UTF-8 文本，并在 Windows 支持文件拖放；附件以有界、原子的 staging 流程接入 Run。
- 新增 New Task 模型选择，可在当前 execution source 与 catalog authority 内为单个 Task 覆盖默认模型。
- 新增 Run 失败诊断，在所属 Run 内呈现稳定终态原因，并明确附加诊断是否因安全边界未投影。

### Changed

- 简化 Task 详情：移除低价值 overview，将只读任务信息内联到会话，并由右侧面板按需承载 Tool detail 与文件预览；Markdown 预览支持切换源码。
- AgentCore hard cut 到 ABI v1 revision 15，不再接受 PDF/document part；图片仍使用媒体 part，UTF-8 文本附件编码为受限的普通文本 part。

### Fixed

- 修复会话文件引用无法打开预览，以及侧栏布局与 Task 内容耦合的问题。
- 补齐附件大小限制展示，并移除重复的文本附件提示。
- 修复下拉选择器被浮层遮挡，以及生产 CSS 构建守卫仍要求已废弃响应式断点的问题。

## [0.1.7] - 2026-09-05

### Added

- 新增 DeepSeek、Kimi、MiniMax 与智谱 GLM 内置 Provider 配方，提供引导式配置、已复核 endpoint 和可选 Base URL override。
- 将 Task overview、Tool detail、File Preview 与 File Changes 统一到可调整宽度的右侧 Task Panel。

### Changed

- 统一 Agent 模型 execution binding 与校验边界。
- Scheduled Task store hard cut 为唯一 schema 1，完整持久化 source-qualified model binding；旧 shape、未知版本和损坏数据 fail closed，仅允许用户显式恢复。
- 收口 Custom Provider 设置流程，在设置页优先呈现官方 Provider 引导，并统一表单交互与视觉层级。

### Fixed

- 修复模型绑定收口后 Completion 请求资源所有权语义被改变的问题。
- 修复 Models canonical store 恢复、未知提交验证、credential tombstone 清理及借用生命周期问题。
- 修复 MCP refresh/OAuth 无关阻塞 Text Task admission，以及运行时鉴权失败未被保留的问题。
- 修复 MCP mutation、token rotation ownership 与 auth scope 校验未完整 fail closed 的问题。
- 修复 Product Skill prepared backup 恢复与不确定写入冻结问题。
- 修复 Account credential invalidation 越过对应 active request 边界的问题。
- 修复 Scheduled Task persistence、reconciliation 和恢复 artifact 收口不一致的问题。
- 修复 Task Panel resize transaction 丢失，以及 Provider 表单重复 focus ring 等界面问题。

## [0.1.6] - 2026-09-04

### Added

- 新增由 Product Models 管理的 Custom Provider、用户自定义模型与全局默认选择；支持直接录入 API Key 和独立模型测试，无需 Metask 登录，并完成 Windows/macOS connection readiness 验证。
- 新增 PNG、JPEG、WebP 与 PDF 多模态输入，贯通原生文件选择、Host staging、Run admission、Agent 输入和脱敏历史。
- 新增 typed File Changes，提供有界持久化、artifact reconciliation、路径重新校验和按 Run 查看变更的抽屉。
- 新增 Task Permission Profile 首个切片，支持 `approval_required` 与 `full_access`；Scheduled Task 固定非交互执行策略并持久化 source-qualified model binding。
- 新增 backend-neutral SQL contract 与直接 SQLite backend，覆盖 migration、transaction、lifecycle 和 crash recovery；尚未接入正式 Product persistence。

### Changed

- AgentCore hard cut 到 ABI v1 revision 16；Host 使用显式模型协议，并接入 OpenAI Responses、图片与 PDF input part。
- Native SDK 升级至 `0.10.1`。
- 将模型与执行 authority 从 Account 解耦，由 Product Models 独占 Provider、catalog、selection 和 execution source；删除 `ModelConnection` 与 `ProviderKind` 旧模型。
- 重组 Settings 为独立导航页面，分离 Provider 配置、模型管理、默认模型与 Account 登录状态。
- 收紧 Product Task 的 worker lease、durability preparation、checkpoint outcome 与 lifecycle transaction 边界。

### Fixed

- 修复 Account OAuth callback、token refresh、cold restore 与 Bridge validation 的生命周期缺口。
- 修复模型默认值与 canonical store 恢复，以及 Provider registry 变更时在途模型测试未正确收口的问题。
- 修复 Task 持久化失败后的可用性、未知 checkpoint outcome、late credential 清洗与 recovery artifact 回收。
- 修复 File Changes diff 重读、terminal persistence 与 execution source replacement 的原子性问题。
- 修复 Scheduled Task 未可靠清除 credential、缺少 Task persistence 时仍可能进入 admission，以及 permission-required 后台停止未完整收口的问题。
- 移除选择 Manual Workspace 后重复出现的 trust 确认。

## [0.1.5] - 2026-08-29

### Added

- 新增 Windows ARM64 签名打包流程；x64 与 ARM64 分别生成版本化安装器，并遵循相同的 Authenticode 验证规则。
- 新增原生单实例协调与受控启动转交，并补充进程级生命周期验证。
- 新增异步文件预览抽屉；Host 在读取前重新校验 Task、Run 与文件引用，并限制读取范围和响应大小。
- 新增 Agent 对话过程呈现，区分过程说明与最终回复，并展示统一的 Run 执行状态。

### Changed

- AgentCore 升级至 ABI v1 revision 14，并锁定 macOS arm64/x64、Windows x64/ARM64 四个目标的独立 bundle。
- Completion 脱离 AgentCore Runtime，改由 Agent 提供独立、一次性的非流式调用能力。
- 将原 Workbench composition owner 收口为 Product Control，并将 Workspace 与 Schedule 状态分别归入各自 Runtime。
- 收紧 Account execution authority，避免 Product Control 持有或推导不属于自身的执行配置事实。

### Fixed

- 修复 Task 终态事件尚未排空时提前发布结果，以及活跃 Run 阶段被错误视为终态的问题。
- 修复 Task 模型选择未精确绑定 Metask execution authority 的问题。
- 修复 Scheduled Task 将 execution credential 遗留在持久状态中的问题。
- 修复单实例 endpoint 安全、启动转交重试和失败结果不确定的问题。

## [0.1.4] - 2026-08-26

### Added

- 新增 macOS x64 发布目标；macOS 打包默认同时生成 arm64 与 x64 DMG，并保留已有架构产物。
- MCP server 启用状态进入产品投影，启动不再等待 server activation，并简化配置与恢复流程。

### Changed

- 将 Product Task、MCP 与 Skill 收口为各自的 live aggregate，关闭跨 owner 的内部状态与生命周期入口，并隔离 executor job 和 catalog refresh worker。
- AgentCore bundle 改为按目标平台选择 canonical bundle，开发与发布流程使用同一 target-specific 规则。

### Fixed

- 修复 Conversation 恢复错误绑定历史 execution generation 的问题；兼容当前 provider/model authority 时持久化推进 Task binding，并在首次发送前透明恢复。
- 修复 Task Session 所有权竞态与 recovery authority 失效处理。
- 修复 Skill 无效重调度，以及 MCP applying 状态和 mutation locking。
- 修复 Windows 主程序图标嵌入，以及 macOS flat icon 打包与 staged icon cache 刷新。

## [0.1.3] - 2026-08-24

### Added

- 新增 Agent Completion capability；Workbench 在首个 Run admission 时显示 provisional title，并在 Run 收口后通过独立 Completion 生成不超过 32 个 Unicode 字符的 Task 标题。

### Changed

- 统一 Agent provider identity，并将 Account provider probe 迁移到 Completion capability。
- 定义 Account transaction architecture，收口 transaction kernel 状态模型，并 hard cut model preference transaction 路径。

### Fixed

- 修复 MCP catalog freshness 生命周期，覆盖 refresh operation 串行化、deadline 保留、Workbench pending request 和 Conversation restore。
- 修复 Account identity 切换或退出被 live Task 阻止的问题；既有 Task 继续使用已取得的 ExecutionConfig 收口，不被中止或改写。
- 修复账号菜单退出必须先打开设置页，以及 signed-out identity 与菜单状态不清晰的问题。
- 修复 Account terminal transaction 在 preference recovery 与 catalog terminal handoff 后遗留 shadow、candidate 或 secret session 的问题。

## [0.1.2] - 2026-08-22

### Added

- 启用并重设计 MCP 管理页，覆盖 server 配置、授权、测试、启停、工具 allowlist 与恢复交互。
- 新增 Workbench-owned 持久化分层 Skill 启用策略，支持用户默认值、项目 override，并端到端接入 Workspace 与 Run admission。
- 新增 SDK-independent SQL foundation contract、直连 SQLite backend 及对应 migration、transaction 和 conformance tests。
- 建立统一的应用与托盘图标资产管线。
- 新增签名的 Windows x64 安装包，以及带 Applications 拖拽布局、签名和公证的 macOS DMG 发布流程。

### Changed

- AgentCore hard cut 到 ABI v1 revision 9 skill policy contract；Skill authority 改为不可变、事务化的 Run 输入，并停止注册 `AskUserQuestion`。
- MCP 配置现在可在不重启应用的情况下应用；管理页统一布局，并 hard cut 到当前 AgentCore HTTP response contract。
- Renderer conversation surfaces 迁移到统一 AI UI primitives，收口重复的消息、活动状态和交互实现。
- Account hard move 到 `src/product/account/`；Application 通过 Account-owned ports 绑定 HTTP、OAuth loopback、credential persistence 和其他平台 effect。
- 收紧 Agent 与 Application 的 MCP transport boundary，减少跨 owner 的具体 transport 依赖。
- 更新 Windows/macOS AgentCore staged artifacts，纳入 Conversation restore、Skill policy 与 MCP 修复。
- 重新明确验证 owner、失败模式与最小充分测试层，并将 lifecycle roots 和真实架构边界接入默认测试守卫。
- 隔离 automation runner identity，并更新 vertical fixtures 以匹配当前产品合同。

### Fixed

- 修复 Skill 管理与 Run admission 共享可变 policy context，以及 enablement 持久化失败后的状态一致性问题。
- 修复 MCP stdio executable `PATH`、stderr EOF teardown 和 SSE 空事件处理问题。
- 修复 MCP 恢复交互与管理页重构后的残留状态、组件和样式路径。
- 修复关闭 Task 后的删除协调流程，以及不适用的降级历史提示仍被显示的问题。
- 明确定义并修复 Storage receiver callback 的 reentrancy 行为。
- 修复 macOS package 缺少托盘图标资源及 Settings sidebar 样式不一致的问题。

## [0.1.1] - 2026-08-18

### Added

- 新增 Account-owned 用户模型连接运行时、持久化 registry、Bridge command/projection，以及 Metask managed 与 user-managed execution source 的显式切换事务。
- 接入 OpenAI Chat Completions 与 Gemini Native typed provider contract、AgentCore provider probe 和合同测试；Anthropic Messages 在原生 `x-api-key` 合同可用前保持 capability gate 关闭。
- 新增 Windows/macOS `native_sdk_compat/secure_input` 窄 capability seam，并将 MCP secret capture 接入 Host-owned 安全输入路径。
- 新增 `TaskContent`、`TaskOverview` Run activity 投影与可拖拽工作台侧栏；补齐对应 Renderer contract、decode、i18n 和交互测试。

### Changed

- 将 Agent Session 拆分为 `control`、`binding`、`runtime`、`wire` 叶模块，并把 MCP 实现收口到 `src/agent/mcp/`；同步强化 owner-boundary 与 inline coverage guard。
- Renderer hard cut 从 `AgentWorkSurface`/本地 conversation projection 切换到 Host 投影驱动的 `TaskContent`，删除失去职责的旧 AI 组件和样式路径。
- Workbench Run projection 区分 thinking、responding 与 tool activity，并统一 Task 消息排版和活动状态呈现。
- Workspace Edit permission 默认决策调整为 accept。
- Native SDK 升级到 `0.9.2`，并更新 Windows/macOS AgentCore staged bundle、lock 与 ABI 验证基线。

### Fixed

- 修复 Agent Runtime MCP selection update 未向外暴露的问题。
- 修复 UI request 在用户响应前提前离开 pending 状态，以及 Renderer 未在对应阅读位置渲染 pending request 的问题。
- 修复活跃 Run 进度未同步到 Task 内容区和详情投影的问题。
- 修复 Account 菜单设置入口未打开设置根页面的问题。

## [0.1.0] - 2026-08-16

### Added

- 桌面 Agent Workbench 首个发布版本：Windows x86_64（development baseline）与 macOS arm64（本地签名打包）。
- Metask Account：OAuth 登录、API Key 与模型目录、默认 API/模型切换与持久化；默认配置变更不影响已有 Task。
- Task 工作台：Task 创建、重命名、归档、关闭与删除；自动标题回退；任务状态通知；每个 Task 独立绑定模型。
- Agent 执行：基于 Metask AgentCore（ABI v1 revision 8）的 typed Text/Skill Run；内置 Read/Bash/Edit 工具；question/permission 用户决策；Run 取消；结构化 run 状态投影。
- 会话管理：手动 `/compact` 压缩；checkpoint 持久化，应用重启后从最近 finalized checkpoint 显式恢复 Conversation。
- Workspace：Manual Workspace 授权与复用；Automatic Workspace 按 Task 独立分配目录。
- 技能管理：本地 Skill 导入（包/目录）、导出、重新导入与卸载，支持个人与项目两种作用域。
- 定时任务：本地进程内 cron 调度；窗口关闭后继续运行；下次启动执行单次 missed-run reconciliation。
- 界面：中英双语；统一的 Metask 设计语言字号阶梯与组件体系。

[unreleased]: https://github.com/metask-ai/metawork/compare/v0.3.9...HEAD
[0.3.9]: https://github.com/metask-ai/metawork/compare/v0.3.8...v0.3.9
[0.3.8]: https://github.com/metask-ai/metawork/compare/v0.3.7...v0.3.8
[0.3.7]: https://github.com/metask-ai/metawork/compare/v0.3.6...v0.3.7
[0.3.6]: https://github.com/metask-ai/metawork/compare/v0.3.5...v0.3.6
[0.3.5]: https://github.com/metask-ai/metawork/compare/v0.3.4...v0.3.5
[0.3.4]: https://github.com/metask-ai/metawork/compare/v0.3.3...v0.3.4
[0.3.3]: https://github.com/metask-ai/metawork/compare/v0.3.2...v0.3.3
[0.3.2]: https://github.com/metask-ai/metawork/compare/v0.3.1...v0.3.2
[0.3.1]: https://github.com/metask-ai/metawork/compare/v0.3.0...v0.3.1
[0.3.0]: https://github.com/metask-ai/metawork/compare/v0.2.14...v0.3.0
[0.2.14]: https://github.com/metask-ai/metawork/compare/v0.2.13...v0.2.14
[0.2.13]: https://github.com/metask-ai/metawork/compare/v0.2.12...v0.2.13
[0.2.12]: https://github.com/metask-ai/metawork/compare/v0.2.11...v0.2.12
[0.2.11]: https://github.com/metask-ai/metawork/compare/v0.2.10...v0.2.11
[0.2.10]: https://github.com/metask-ai/metawork/compare/v0.2.9...v0.2.10
[0.2.9]: https://github.com/metask-ai/metawork/compare/v0.2.8...v0.2.9
[0.2.8]: https://github.com/metask-ai/metawork/compare/v0.2.7...v0.2.8
[0.2.7]: https://github.com/metask-ai/metawork/compare/v0.2.6...v0.2.7
[0.2.6]: https://github.com/metask-ai/metawork/compare/v0.2.5...v0.2.6
[0.2.5]: https://github.com/metask-ai/metawork/compare/v0.2.4...v0.2.5
[0.2.4]: https://github.com/metask-ai/metawork/compare/v0.2.3...v0.2.4
[0.2.3]: https://github.com/metask-ai/metawork/compare/v0.2.2...v0.2.3
[0.2.2]: https://github.com/metask-ai/metawork/compare/v0.2.1...v0.2.2
[0.2.1]: https://github.com/metask-ai/metawork/compare/v0.2.0...v0.2.1
[0.2.0]: https://github.com/metask-ai/metawork/compare/v0.1.12...v0.2.0
[0.1.12]: https://github.com/metask-ai/metawork/compare/v0.1.11...v0.1.12
[0.1.11]: https://github.com/metask-ai/metawork/compare/v0.1.10...v0.1.11
[0.1.10]: https://github.com/metask-ai/metawork/compare/v0.1.9...v0.1.10
[0.1.9]: https://github.com/metask-ai/metawork/compare/v0.1.8...v0.1.9
[0.1.8]: https://github.com/metask-ai/metawork/compare/v0.1.7...v0.1.8
[0.1.7]: https://github.com/metask-ai/metawork/compare/v0.1.6...v0.1.7
[0.1.6]: https://github.com/metask-ai/metawork/compare/v0.1.5...v0.1.6
[0.1.5]: https://github.com/metask-ai/metawork/compare/v0.1.4...v0.1.5
[0.1.4]: https://github.com/metask-ai/metawork/compare/v0.1.3...v0.1.4
[0.1.3]: https://github.com/metask-ai/metawork/compare/v0.1.2...v0.1.3
[0.1.2]: https://github.com/metask-ai/metawork/compare/v0.1.1...v0.1.2
[0.1.1]: https://github.com/metask-ai/metawork/compare/v0.1.0...v0.1.1
[0.1.0]: https://github.com/metask-ai/metawork/releases/tag/v0.1.0
