# 审批第 3 步 · 形状提议：卡片、审核行、通知、文字修正

> **11 项已定（12-13 用户：按建议定）。** 先做 PR A（Product 加 wire，含 Renderer 合同层）；PR B（Renderer 呈现）等前端迁移 8 合入后再开。

> 2026-12-13。MetaTeam #42851。只是提议，没有写产品代码。基于 main `0cfd05a4`（#551 已合入，审批前端在 `frontend/src/features/approvals/`）。
> 依据：`approval-peer-study.md` §2.6、§2.7、§4 第 3 步、§5；第 1、2、8 步的提议和实现报告；12-10 定的 Q3（卡片一直可见、显示已用时间、随时可答；每个审核决定都显示结论、理由、花费；审核拒绝时把实情告诉模型）。
> 文中 `TR` = `src/product/task/runtime.zig`，行号都按 `0cfd05a4`。本文是临时文档，契约部分随实现写进耐久文档（见 §7.3）。

## 0. 结论

- **审核行的数据大半已经有了，只是界面不画。** 结论、理由、转人工的原因已经写进 ui_history、落盘、投影给 Renderer；对话只画「用户本人拒绝」和「没人确认」两种行。缺的只有耗时和花费，还有一处标错：用户在审核途中作答，记录写成「审核失败」。
- **审核期间卡片照常显示**，标明「自动审核中 · 已用 N 秒」，按钮可用。Product 今天已经接受审核中途的用户回答，只是 Renderer 把卡片藏了起来（`ApprovalPanel.tsx:50`）。
- **「允许一次」建议挪到第 7 步。** 它必须靠 T4 告诉模型可以重试；T4 要用 Host 在 Run 中途写给模型的说明，这个机制今天没有，而它正是第 7 步 T1–T4 共用的底座。§3 给出完整形状和 T4 草稿（待用户确认），供选「第 3 步就做」时用。
- **「记住」新增两处隐藏「直接允许」**：一是运行文件或内联代码的 Bash 命令；二是内容被遮盖的请求。其余照旧。
- **通知**：系统通知维持「应用不在前台才发」；加一个所有页面都看得见的「工作台」角标，任务列表的「待处理」改成「等你确认」。任务栏闪烁要等 SDK，建议先不提需求。
- **拆成两个 PR**：PR A 是 Product 加 wire，赶在 Product 重构 PR 3 开工前合入；PR B 是 Renderer。都不动审批切换的状态机，也不加回调。

## 1. 现状（代码）

| 事实 | 位置 |
|---|---|
| 审核在 Control 的 worker 上跑（`permission_job.zig:29`），结果回主线程由 Task 接纳（`TR:3778-3929`）。allow_once、deny 经 `respondUi` 回答 Core，写一条 `answered_by=reviewer` 的 ui_history，带 `review_reason` 和 `review{outcome, reason}` | `TR:3887-3906` |
| needs_user、失败、连续第 3 次拒绝转给人：`settleReview` → `PermissionReviewState.settle`，把 `Audit{outcome, cause, reason}` 留在 Task 上；用户作答时 `prepareUiRecord` 把它抄进记录的 `review` | `TR:3755-3775`、`TR:10737`、`attachment.zig:157-183` |
| `review{outcome, cause, reason}` 已落盘（`ReviewWire`），严格校验 | `persistence.zig:1350-1375`、`4633-4654` |
| 每条记录的 `answeredBy`、`reviewReason`、`review` 已经投影给 Renderer | `view.zig:2391-2405`；`contracts.ts:1388-1416` |
| **对话不画的原因**：阅读流只为 `answeredBy === "user"` 的拒绝和 `unanswered` 建提示行；Product 的过程组也只在这两种记录处分段 | `assistant-output.ts:433-453`；`state.zig:1533` |
| **耗时**：审核开始时刻只在开着日志时记（`log_sink != null`），只进日志 `permission.review_finished.duration_ms` | `TR:3619`、`TR:3737` |
| **花费**：`Suggestion.usage` 在接纳时丢掉；失败结果不带 usage | `review.zig:57-75`；`TR:3887` |
| **审核中卡片被藏**：Renderer 在 `reviewing` 时返回 null；ui-design §10.1 也写「自动评审期间不显示审批卡」 | `ApprovalPanel.tsx:50`；`docs/ui-design.md` §10.1 |
| **审核中用户可以作答**：`respondUi` 不看审核阶段，插入记录时 `settle` 使审核代次作废，晚到的审核结果 `matches` 失败被丢弃。但记录的 `review` 被写成 `{failed, state_changed}`（`auditFor`），读起来像「审核失败」 | `TR:3509-3547`；`attachment.zig:180-189` |
| 连续拒绝的熔断已有：交互式 Run 里连续第 3 次拒绝转给人，原因 `rejection_limit` | `TR:3881-3885`；`attachment.zig:111` |
| 没有 Host 在 Run 中途写给模型的说明：追加输入只有用户消息一种 | `state.zig:745-773` |
| 系统通知：Native SDK 的 `showNotification` 支持标题、正文、**一个**动作按钮、点击命令。MetaWork 只用标题、正文和「点开 Task」；只在应用不在前台时发；每个新请求一次，审核中不发 | SDK `platform/types.zig:1650-1667`（本机 node_modules 是 fork.8，worktree 锁的是 fork.9，没装，未核对）；`window.zig:131-224`；`TR:5138-5211` |
| 任务列表：`waiting_ui` 且不在审核中时信号为 `attention`，显示警告图标和「待处理」；顶栏有「需要你处理」定位入口 | `task/policy.zig:1119-1124`；`TaskList.tsx:749-790`；`App.tsx:5304` |
| SDK 没有任务栏闪烁或程序坞提醒的接口（源码里找不到 FlashWindowEx、requestUserAttention）。托盘存在，只有「打开」「退出」 | SDK `src/`；`window.zig:10-11` |
| 最新迁移 0027，链路修订号 14 | `migrations/0027_unattended_approval.sql`；`link/handshake.zig:27` |

## 2. 审核行（问题 1）

### 2.1 四项数据各从哪里来

| 项 | owner | 现状 | 要做 |
|---|---|---|---|
| 结论 | Task：记录的 `state` 加 `review.outcome` | 已有、已落盘、已投影 | 只改 Renderer |
| 理由 | Task：`review.reason`，已经过 Host 文本投影和脱敏 | 同上 | Renderer 按纯文本显示，注明来源是审核模型 |
| 耗时 | Task：`PermissionReviewState.Observation` | 只在开日志时记，只进日志 | 不论有没有日志，都用单调时钟记开始；结束时把 `duration_ms` 写进 `Audit` |
| 花费 | Task：`review.Outcome` 带的 usage | 丢弃 | `Audit` 加 `usage{input, output, cache_read, cache_creation}`。失败里凡是收到过模型回复的（`invalid_output`、`output_limit`、`incomplete_output`），`review.zig` 也带回 usage；超时、取消发生在回复到达之后的也带（评审轮补充），回复之前就结束的和连接失败没有，界面写「花费未知」 |
| 审核中已用时 | Task：进行中的审核 | 没有 | 投影 `permissionReviewStartedAtUnixMs`（墙钟，Control 传入，和第 8 步计时器同一来源；只在进程内，不落盘）；Renderer 据此每秒刷新显示 |

**花费的单位**：本地只有 token 数。Metask 的价格表只有图片和视频，自定义服务没有价格，所以先显示 token（「1.2k tokens」）。要显示金额，等第 5 步的 Metask 审核模型由后端返回本次计费。见待决 3。

**新增一个结论 `superseded`**：用户在审核结束前作答，审核作废，不再写成 `failed/state_changed`。

### 2.2 单向门

| 改动 | 需求 | owner | 回退 |
|---|---|---|---|
| 落盘：`ReviewWire` 加 `duration_ms?`、`usage?`；`outcome` 加 `superseded`。严格解码，旧版读不了，所以加**标记迁移 0028**（无 DDL，做法同 0025、0027） | Q3 要求每个决定都显示耗时和花费；重启后历史里的审核行不能少两项 | Product Task 持久化（`product-architecture.md` §4.3、§4.3.1 登记 0028） | 发布前直接回退 PR，开发库按 hard-cut 规矩处理；发布后照现行迁移规则 |
| wire：`UiRecord.review` 加 `durationMs`、`usage`、结论 `superseded`；`TaskView` 加 `permissionReviewStartedAtUnixMs`，只在 `reviewing` 时非 null | 显示耗时、花费和审核中已用时 | Product Task view；`renderer-bridge-contract.md` | Host 与 Renderer 同版发布，没有落盘状态，回退 PR 即可 |
| 过程组分段：审核拒绝、policy 拒绝也分段（今天只有用户拒绝和没人确认） | 没执行的步骤要有自己的一行，放在对的位置 | Product 投影（`state.zig:1533`、`view.zig:1411`） | 投影规则，不落盘 |

不改 Agent 链路，不改 ABI，不碰 Core。不选「只在进程内显示、不落盘」，因为重启后同一行会少两项，前后不一致。

### 2.3 怎么呈现（渲染跟着记录走）

原则：**没执行的，单独一行；执行了的，按过程组收成一行，可以展开。** 一次 Run 里自动审核放行几十次很常见，每次一行会把过程组切碎。

| 记录 | 呈现 |
|---|---|
| 审核拒绝（`reviewer` + `denied`） | 单独一行，位置同今天的用户拒绝：「自动审核拒绝了 {tool}，本次未执行。」第二行「理由：…」，第三行「审核用时 3 秒 · 1.2k tokens」 |
| policy 拒绝（硬限制 / 记住的拒绝） | 单独一行：「MetaWork 不允许写入自己的数据目录，本次 {tool} 未执行。」/「按本任务记住的选择，本次 {tool} 未执行。」 |
| 用户拒绝 | 照旧。之前转过人的，加一行审核结论（例如审核意见，或「审核超时，未作判断，这不代表操作不安全」） |
| 审核放行、policy 放行（记住的允许、用户写过的主机）、转人工后用户放行 | 记到所在过程组（Host 的 order 落在哪个组的范围）下面的一行「自动处理了 N 项」，展开后逐项列出：工具和目标、谁放行的、理由、用时、花费；转过人的写明审核结论和「你允许了一次」 |
| 审核中的请求 | 卡片照常显示，状态行「自动审核中 · 已用 N 秒。你也可以直接决定。」，按钮可用。秒数不进读屏，读屏只在状态变化时播报 |

审核中的请求**不参与人工关注**：不置顶，不发通知，不计入角标。转给人以后才提醒，和今天一样（待决 10）。

### 2.4 检查失败怎么写

- 失败类原因（`unavailable`、`context_incomplete`、`timeout`、`call_failed`、`invalid_response`、`capacity`）在卡片和审核行里一律补上「未作判断，这不代表操作不安全」。文字见 §6 A。
- 失败从不变成拒绝：交互式和无人值守的 Run 都转给人。所以模型只会在用户本人拒绝时收到拒绝，「user declined」属实，第 3 步不需要给模型补文字。T3 等到某种失败会导致拒绝时再看。

## 3. 「允许一次」（问题 2）

### 3.1 形状（无论哪一步做都按这个）

| 问题 | 做法 |
|---|---|
| 入口 | 审核拒绝那一行上的按钮「改为允许一次」。行上要能看到操作本身（命令或目标，加「请求信息」），让用户看到的和卡片上一样多。只在这次拒绝属于**正在进行的** Run，且 Task 是交互式时出现；Run 结束、摘要为空或被遮盖、已经改过一次，都不显示 |
| 命令 | 新 Bridge 命令，例如 `metawork.tasks.permission.allowDeniedOnce{taskId, runId, requestId}` → Control → Task。Task 再核对一遍上面的条件 |
| 允许落在哪里 | **不改已经交给 Core 的拒绝**，而是给「下一次完全相同的调用」放行一次。Task 在当前 `RunRecord` 上记一条一次性放行：工具身份（namespace、name、binding）加 Core 参数摘要，每个 Run 最多 4 条。只在内存：Run 过不了重启（重启后的 Run 会变成「中断」），放行也就活不过重启。「用户改过」这件事作为审计写进那条记录，要落盘 |
| 怎样保证不再重审 | 决策层（`decision.zig`）在「记住的拒绝」之后、读取和网址判断之前，加一步：命中一次性放行就 allow_once 并消耗掉，记 `answered_by=policy`、依据 `user_retry`。审核在决策层之后，根本走不到 |
| 和 hard_to_undo 的关系 | 这一步放在「hard_to_undo 不用记住的允许」之前：用户看过这一个具体调用才放行，本身就是「每次都问」。硬限制和记住的拒绝仍然优先（§9 列为规则变化） |
| 范围和失效 | 本 Run、这一个调用、一次。用掉即失效；Run 结束、Task 删除、应用退出也失效。切换审批模式不影响。参数不同（比如 Bash 换了说明文字）就不命中，照常审批 |
| 模型怎么知道 | T4：Host 在当前 Run 里写一条说明（user 角色，下一轮被采纳，和 Run 中途发消息一样）。没有 T4，模型手里只有「user declined」，很少原样重试，放行会白白过期 |

### 3.2 为什么建议挪到第 7 步

- T4 要用「Host 写给模型的说明」：需要新的追加输入种类，以及它的落盘、显示方式，还要从「用户写过的主机」和审核意图里排除（第 2 步已经点到）。这是第 7 步的底座，T1–T4 共用。
- 没有 T1 时，模型先收到的是「user declined」（不实），再收到「用户允许了」，前后矛盾。T1 先上，T4 才顺。
- 所以建议：第 3 步只出审核拒绝那一行，不放按钮；第 7 步一起做 T1–T4、这个按钮和一次性放行，一次给出全部改前改后。见待决 1。

### 3.3 T4 草稿（**待用户确认**，只在选「第 3 步就做」时用）

改前：没有这段。模型只收到 Core 的原文 `user declined '{tool}' via prompt`。

改后（发给模型的原文）：

```text
Note from MetaWork, not written by the user: your earlier {tool} call was declined by MetaWork's automatic reviewer, not by the user. The user has now allowed that exact call once: {summary}. If you still need it, you may call it again once with exactly the same arguments; it will run without another review. Any other call is approved as usual.
```

中文对照（不发给模型）：「MetaWork 的说明，不是用户写的：你刚才的 {tool} 调用是被 MetaWork 的自动审核拒绝的，不是用户拒绝的。用户现在允许这个调用执行一次：{summary}。如果还需要，可以用完全相同的参数再调用一次，不会再审核。其他调用照常审批。」

- `{summary}`：Bash 取命令第一行，其他取目标，最多 200 字符，取自记录里 Host 已经脱敏的 detail。
- 定稿前和第 8 步 D3 一样，要在真实模型上做 A/B，由用户跑，或在用户指定的账号上跑。

## 4. 「记住」的显示条件（问题 3）

**「能完整说明范围」的意思**：卡片能用看得见的内容说清这条记住**以后会放行哪些调用**。

1. 键完整可见：命令、参数、文件、路径、主机，卡片上看得到，或者在「请求信息」里看得到全文。
2. 放行的效果不取决于卡片以外、Agent 自己能改的东西；有这种情况的，必须在卡片上写明。
3. 范围和有效期写明（「只对当前任务有效」）。

这三条只约束「直接允许」。「直接拒绝」只会收窄，键存在就可以提供。

| 选项（今天的卡片和第 1、2 步的授权种类） | 键 | 能完整说明吗 | 结论 |
|---|---|---|---|
| 后续相同操作 · MCP 和 Host 工具（`exact_call`） | 工具身份 + 参数摘要 | 能：放行的就是和这次一模一样的调用 | 显示。预览不全时，范围句补「完整内容见「请求信息」」 |
| 后续相同操作 · 普通 Bash 命令 | 命令 + Agent 说明（Core 摘要里有 description） | 能 | 显示。范围句改为「命令和 Agent 说明都必须与本次完全一致」，免得用户以为改了说明也算 |
| 后续相同操作 · **运行文件或内联代码的 Bash 命令**：解释器（python、node、pwsh -File/-Command、bash -c、cmd /c…）、直接运行脚本（`./x.sh`、`.\x.ps1`、`*.bat`）、运行项目脚本（npm/pnpm/yarn run/test/exec、npx、make…） | 同上 | **不能**：同一条命令以后执行的是文件当时的内容。人工审批下 Agent 改工作区文件不用问，所以实际范围是「以后这里放什么代码都能跑」 | **隐藏「直接允许」**，保留「直接拒绝」。程序表是 Product 常量，参考 Codex 的 `BANNED_PREFIX_SUGGESTIONS`，第 4 步的命令前缀复用。分词失败时也隐藏 |
| 后续修改此文件（`file_target`，Write/Edit） | 工具 + 目标路径 | 能：路径完整显示，写明「修改内容可以不同」 | 显示 |
| 后续读取此位置（`sensitive_read`：读、列名、搜索） | 位置 + 最终路径 + 访问方式 | 能 | 显示 |
| 后续访问 {host}（`domain`，本任务） | 主机 | 范围写得出，跳转说明已经在卡片上；但跳转去哪里列不出来 | 显示（12-10 定了按域名记住，卡片已写明）。Core 补上跳转检查后去掉这句。见待决 6 |
| **任何种类，只要请求被遮盖**（卡片显示「敏感内容已隐藏」） | — | 不能：用户看不到要记住的内容 | **隐藏「直接允许」** |
| 已经隐藏的，不变：hard_to_undo、上一个策略下的请求、授权已满 64 条、无法核对的路径或网址、Core 安全上限触发的询问 | | | |
| 第 4 步的种类（只列条件）：命令前缀——前缀不在程序表里，复合命令每一段都列出来；工作区外文件夹——写明「不作用于命令行」；全局域名、MCP 工具——写明「所有任务」和撤销的位置，MCP 写明「工具说明或参数变了就失效」。都要等设置页能撤销后才开放 | | | |

谁决定：Product 的 `rememberScope`、`rememberAvailable` 决定，`availableChoices` 发布，`prepareUiRecord` 用同一个判断校验回答。Renderer 只显示 Host 发布的选项（现有规则）。

## 5. 通知（问题 4）

| 情况 | 今天 | 做法 |
|---|---|---|
| 应用不在前台 | 系统通知「任务正在等待你的确认」，点开 Task | 不变。WorkBuddy 延迟 1.5 秒，我们不采用：通知只在请求真正等人时发（审核中不发），应用不在前台时用户也不可能在 1.5 秒内作答，延迟没有要防的情况 |
| 应用在前台，但用户在另一个 Task | 只有任务列表的警告图标「待处理」 | 图标文字改为「等你确认」（Codex 的 Needs approval）；加下一行的角标 |
| 应用在前台，在插件或定时任务页（宽侧栏整个隐藏） | **什么都看不到** | 一级导航「工作台」图标加角标，数等你确认的 Task 数，写法同「消息」的未读角标。数据来自 Product 的 `TaskSummary.signal`，不另设 Host 状态 |
| 通知上的「允许一次」（Claude 桌面版） | 无 | **不做**。我们的通知按 ui-design §13.2 不带命令、路径和参数，在通知上批准等于批准没看到的东西 |
| 任务栏闪烁、程序坞弹跳 | SDK 没有接口 | **要等 SDK**。建议先不提需求：系统通知加角标已经够；用户反映漏看了再说（待决 7） |
| 定时任务（无人值守） | 第 8 步已接上同一条通知路径 | 不变 |

## 6. 文字修正（问题 5）

**进入模型上下文的文字：第 3 步一条都不改。** 下面全是界面文字。T4 只在待决 1 选「第 3 步就做」时出现，见 §3.3。审核策略 `policy.md` 不动（第 6 步）。

**A. 检查失败补「不代表不安全」**

| key | 改前 | 改后 |
|---|---|---|
| `approval.handoff.unavailable` | 自动审核未能完成，需要你确认。 / Automatic review could not finish. Please confirm. | 自动审核没能完成，未作判断，这不代表操作不安全。请你确认。 / Automatic review couldn't finish and made no judgment. That doesn't mean the operation is unsafe. Please confirm. |
| `approval.handoff.timeout` | 自动审核超时，需要你确认。 / Automatic review timed out. Please confirm. | 自动审核超时，未作判断，这不代表操作不安全。请你确认。 / Automatic review timed out and made no judgment. That doesn't mean the operation is unsafe. Please confirm. |
| `approval.handoff.call_failed` | 自动审核暂时不可用，需要你确认。 / …temporarily unavailable. Please confirm. | 自动审核暂时不可用，未作判断，这不代表操作不安全。请你确认。 / Automatic review is unavailable right now and made no judgment. That doesn't mean the operation is unsafe. Please confirm. |
| `approval.handoff.invalid_response` | 自动审核未能给出有效结果，需要你确认。 / …returned no valid decision. Please confirm. | 自动审核没有给出有效结论，这不代表操作不安全。请你确认。 / Automatic review gave no valid decision. That doesn't mean the operation is unsafe. Please confirm. |
| `approval.handoff.context_incomplete` | 自动审核缺少必要信息，需要你确认。 / …is missing required information. Please confirm. | 自动审核缺少必要信息，未作判断，这不代表操作不安全。请你确认。 / Automatic review lacked the information it needs and made no judgment. That doesn't mean the operation is unsafe. Please confirm. |
| `approval.handoff.capacity` | 自动审核繁忙，需要你确认。 / Automatic review is busy. Please confirm. | 自动审核繁忙，未作判断，这不代表操作不安全。请你确认。 / Automatic review is busy and made no judgment. That doesn't mean the operation is unsafe. Please confirm. |
| `approval.handoff.rejection_limit` | 连续审核未通过，请确认本次操作。处理后将恢复自动审批。 / Repeated review denials require your decision… | 自动审核已连续三次不同意，这一次请你决定。之后恢复自动审核。 / Automatic review disagreed three times in a row, so this one is yours to decide. Automatic review resumes afterward. |

**B. 「评审」统一为「审核」**（英文本来就是 review，不改）

| key | 改前 | 改后 |
|---|---|---|
| `task.phase.reviewing` | 自动评审中 | 自动审核中 |
| `permission.mode.auto_review.help` | 模型自动评审，存疑时请你确认 | 模型自动审核，拿不准时请你确认 |
| `permission.auto_review.boundary` | 自动评审使用任务模型…需要你决定或评审失败时转人工。 | 两处「评审」改「审核」，其余不变 |
| `scheduled.permission.auto_review.help` | 先由模型自动评审；评审拒绝或拿不准时… | 先由模型自动审核；审核拒绝或拿不准时…（其余不变） |

**C. 「会话」改「任务」**（ui-design 术语表：Task = 任务）

| key | 改前 | 改后 |
|---|---|---|
| `permission.new_task.help` | 记住本次选择，重启后用于新任务。已有会话可单独切换。 / …Existing conversations can change their own mode. | …已有任务可以单独切换。 / …Existing tasks can change their own mode. |
| `permission.task.help` | 显示此会话当前采用的审批模式；可在输入区切换。 / …of this conversation… | 显示此任务当前的审批模式；可在输入区切换。 / Shows this task's current mode. Change it in the composer. |
| `permission.task.full_access.help` | 此会话采用完全访问；… / This session uses Full access; … | 此任务采用完全访问；…（其余不变，「AgentCore」的说法留给第 9 步重写） / This task uses Full access; … |
| `permission.change.rejection.revision_exhausted` | 该会话无法继续切换审批模式。 / This conversation cannot… | 这个任务不能再切换审批模式。 / This task can't change its approval mode again. |
| `permission.change.rejection.review_exhausted` | 该会话无法启用自动审批。 / This conversation cannot enable automatic review. | 这个任务不能启用自动审批。 / This task can't turn on automatic approval. |

**D. 任务列表信号**

| key | 改前 | 改后 |
|---|---|---|
| `task.signal.attention` | 待处理 / Attention | 等你确认 / Needs approval |

信号 `attention` 只来自 `waiting_ui`，而界面请求只有权限一种（`state.zig:1468`），所以这样改不会说错。

**E. 记住的范围句**

| key | 改前 | 改后 |
|---|---|---|
| `approval.scope_session_available`（非 Bash） | 操作内容必须与本次完全一致。 | 不变；预览不全时追加新 key `approval.scope_full_request`：「完整内容见「请求信息」。」 / "See Request information for the full content." |
| 新 `approval.scope_command_session`（Bash） | — | 命令和 Agent 说明都必须与本次完全一致。 / The command and the Agent's description must both match this request exactly. |

**F. 删掉过时的「为什么再次询问」**

第 1 步以后，「记住」是 MetaWork 自己的授权，下面四条讲的是 Core 会话规则，已经不对，连同判断一起删（`permission-diagnostics.ts`），只留 allowed_once、denied_once、policy_changed 三条。卡片也不再显示 `restorePermission`（wire 字段保留，不在这一步改）。

| key | 改前（中文） |
|---|---|
| `approval.reason_candidate_changed` | AgentCore 为本次请求给出了不同的会话规则标识。 |
| `approval.reason_session_choice_unavailable` | AgentCore 没有为本次请求提供会话范围选项。 |
| `approval.reason_session_grant_missed` | 本次请求与上次会话规则相符，但 AgentCore 仍再次询问… |
| `approval.restore_rules_invalidated` | 恢复时有部分会话规则失效… |

**G. 新增（主要几条；完整清单随 PR B 给出，句式照此）**

| key | 中文 | English |
|---|---|---|
| `approval.reviewing` | 自动审核中 · 已用 {seconds} 秒。你也可以直接决定。 | Automatic review in progress · {seconds}s. You can also decide now. |
| `approval.review.denied` | 自动审核拒绝了 {tool}，本次未执行。 | Automatic review denied {tool}, so it did not run. |
| `approval.review.reason` | 理由：{reason} | Reason: {reason} |
| `approval.review.meta` | 审核用时 {seconds} 秒 · {tokens} tokens | Reviewed in {seconds}s · {tokens} tokens |
| `approval.review.meta_no_cost` | 审核用时 {seconds} 秒 · 花费未知 | Reviewed in {seconds}s · cost unknown |
| `approval.policy.hard_limit` | MetaWork 不允许写入自己的数据目录，本次 {tool} 未执行。 | MetaWork doesn't allow writing to its own data folder, so {tool} did not run. |
| `approval.policy.denied_grant` | 按本任务记住的选择，本次 {tool} 未执行。 | {tool} did not run: this task remembers to deny it. |
| `approval.auto_handled` | 自动处理了 {count} 项 | {count} handled automatically |
| `navigation.workbench_waiting` | {count} 个任务等你确认 | {count} tasks need your approval |

## 7. 范围、依赖和拆分（问题 6）

### 7.1 落在哪里

| PR | 内容 | 主要文件 |
|---|---|---|
| **A：Product 加 wire**（Zig） | §2.1 的耗时、花费、`superseded`、审核开始时刻；`ReviewWire` 和迁移 0028；投影的新字段；过程组分段；§4 的两处隐藏 | `TR`（`preparePermissionReview`、`settleReview`、`acceptPermissionReview`、`prepareUiRecord`、`rememberScope`）、`task/attachment.zig`、`task/state.zig`、`task/persistence.zig`、`task/view.zig`、`permission/review.zig`、新程序表常量、`control/runtime.zig`（`syncPermissionReviews` 传入墙钟）、迁移 0028 |
| **B：Renderer** | 审核中显示卡片和已用时间；审核行、policy 行和「自动处理了 N 项」；工作台角标；§6 的文字；删过时诊断；换代后的回答状态（待决 9） | `features/approvals/`（`ApprovalPanel.tsx`、`permission-diagnostics.ts`、`response-state.ts`）、`features/tasks/`（`assistant-output.ts`、`TaskContent.tsx`、`TaskList.tsx`）、导航、`contracts/`、两份 i18n |

### 7.2 和 Product 重构的关系

- **PR 3（S5 审批）**：要把审批**切换**状态机（`TR:1311-2428`）搬进 `task/approval.zig`，权限请求的代码搬进 `task/permission.zig`。PR A 不碰审批切换、`ApprovalEffects`、`approval_job`；但改的权限请求和审核代码，正是要搬进 `task/permission.zig` 的那一块。**建议 PR A 在 PR 3 开工前合入**，PR 3 照样纯搬动。如果 PR 3 先开工，PR A 就等它合入后，在新文件上重做。
- **PR 2b（恢复与重绑）**：改恢复准入和「Session 正在关闭」，和 PR A 只在 `control/runtime.zig` 里隔得很远的两段相遇。PR A 不加任何回调、不加 effects 字段，审批回调例外的棘轮（8→6）不受影响。只给已登记的 Port 方法 `prepareNextPermissionReview` 加一个参数，类别不变。谁后合谁 rebase。
- **前端迁移 8（工作区，进行中）**：PR B 要动导航和 `features/tasks`。建议等迁移 8 合入后再开工；角标放进导航组件，不往 `App.tsx` 里加。
- 第 7 步在 PR A、B 的审核拒绝行上加「改为允许一次」。

### 7.3 耐久文档

`ui-design.md` §6.3（「自动审核中」那一行）、§10.1（审核中显示卡片、审核行、policy 行、记住的条件）、§13.2（角标）；`requirements.md` §5.5；`renderer-bridge-contract.md`；`product-architecture.md` §4.3、§4.3.1（0028）；`architecture.md` §6（记住的条件、程序表）。

## 8. 测试（问题 7）

**要证明的事，以及怎么证**

| # | 证明 | 怎么证 |
|---|---|---|
| 1 | 审核的 allow、deny、needs_user、各类失败都留下准确的耗时和花费；没有回复的失败花费为 null | Task runtime 单元测试，注入假时钟（`RunClock`），耗时按精确值断言；假传输返回固定 usage |
| 2 | 审核中用户作答：记录是 `superseded`，晚到的审核结果被丢弃，Core 只收到一次回答 | Control 生命周期测试，假 Core 加阻塞的假审核器；等待用现成的唤醒通道（`ControlWakes` / `LifecycleWakeLoop`），不用 sleep |
| 3 | 落盘往返；严格解码拒绝不一致（`not_started` 带 usage、`superseded` 带理由等）；0027 的库升到 0028 能完整加载 | `history_schema_test.zig` |
| 4 | 投影：`permissionReviewStartedAtUnixMs` 恰好在 `reviewing` 时非 null；新字段进 fixture | view 测试，重新生成 contract fixture |
| 5 | 过程组在审核拒绝、policy 拒绝处分段，审核放行不分段 | view 测试 |
| 6 | 运行文件的命令和被遮盖的请求不出「直接允许」、仍有「直接拒绝」；普通命令两样都有；`prepareUiRecord` 拒绝绕过界面送来的 allow_session | Task runtime 单元测试 |
| 7 | 审核中卡片可见、按钮可用、点击送出回答；已用时间按 Host 的开始时刻算 | 整页 DOM 测试（task-panel 那套）。用假定时器推进 1 秒，断言文字，不等真实时间 |
| 8 | 审核拒绝行、policy 行、「自动处理了 N 项」展开后的内容；失败项含「不代表操作不安全」 | 整页 DOM 测试，fixture 覆盖每种记录 |
| 9 | 另一个 Task 等确认时工作台出角标，答完消失；插件页也看得见 | 整页 DOM 测试 |
| 10 | 中英文 key 一一对应；解码器接受新字段、拒绝不一致的组合 | `app-contract.test.mjs`、i18n 测试 |

**变异核对**：每条规则单独撤掉，确认至少一个测试失败。要撤的有：Observation 只在开日志时记；接纳时丢掉 usage；`superseded` 写回 `failed`；分段规则；两处隐藏；`reviewing` 时返回 null；角标条件。

**约束**：DOM 断言照「限内存、错开跑」的规矩；所有 `node --test` 的等待都要有上限。不跑会弹窗口的验收；真实 app 里的检查由用户做。

## 9. 规则：不改的和动到的

**不改**：什么时候问、谁来决定（模式、决策层顺序、审核资格）、授权怎么命中、审核超时（第 6 步）。

**动到的**，单独列出：
1. **审核中显示卡片**：ui-design §10.1 现在写「不显示」，要改。这是 12-10 Q3 定的；Product 本来就接受审核中的回答，只改呈现和文档。
2. **两处隐藏「直接允许」**（运行文件的 Bash 命令、被遮盖的请求）：只收窄提供的选项，不改授权的匹配。
3. **过程组分段多了两种记录**：只改呈现。
4. （第 7 步）**一次性放行排在 hard_to_undo 之前**：这是判断规则，理由见 §3.1。

## 10. 待决

| # | 问题 | 选项 | 建议和理由 |
|---|---|---|---|
| 1 | 「允许一次」和 T4 放在哪一步 | a. 挪到第 7 步，和 T1–T3 一起<br>b. 第 3 步就做，连带 Host 说明机制，T4 按 §3.3（待用户确认） | **a**。T4 离不开「Host 写给模型的说明」，这是第 7 步的底座；没有 T1 时，模型先听到「用户拒绝」、再听到「用户允许」，前后矛盾 |
| 2 | 自动处理的记录怎么呈现 | a. 没执行的单独一行，执行了的按过程组收成一行、可展开<br>b. 每个审核决定一行 | **a**。一次 Run 审核放行几十次很常见，b 会把过程组切碎；a 展开后每个决定都看得到，满足 Q3 |
| 3 | 花费显示什么 | a. 先显示 token，金额等第 5 步由后端返回<br>b. 第 3 步不显示花费 | **a**。本地没有价格表，token 是唯一真实的数 |
| 4 | 运行文件的 Bash 命令隐藏「直接允许」 | a. 第 3 步做，程序表第 4 步复用<br>b. 留到第 4 步 | **a**。人工审批下 Agent 改工作区文件不用问，记住 `python x.py` 等于以后什么代码都能跑，卡片说不清 |
| 5 | 被遮盖的请求隐藏「直接允许」 | 做 / 不做 | **做**。用户看不到要记住的是什么 |
| 6 | 跳转缺口在，按域名记住还保留吗 | 保留 / 隐藏到 Core 补上 | **保留**。12-10 定了按域名记住，卡片已写明会跟着跳转 |
| 7 | 通知 | 工作台角标、任务栏闪烁 | **角标做；任务栏闪烁先不向 SDK 提需求**。系统通知加角标已经覆盖各种情况，漏看了再说 |
| 8 | 通知上放「允许一次」按钮 | 做 / 不做 | **不做**。通知不带操作内容，等于批准没看到的东西 |
| 9 | 换代后的回答状态（#38400 遗留：respondUi 的结果不按连接代次过滤） | 以 Host 为准：换代时清掉本地的回答状态；请求还在就能再答，已被接受的不会再出现 | **按此做，放进 PR B**。和 ui-design §9.2「reload 后从 Host 状态恢复」一致，不是新规则 |
| 10 | 审核中的请求算不算人工关注（置顶、通知、角标） | 不算 / 算 | **不算**，维持现状。卡片在任务页可见，用户想答随时可以答；转给人以后才提醒 |
| 11 | 拆分 | PR A（Product + wire）在 PR 3 开工前合入；PR B（Renderer）等前端迁移 8 合入后开工 | **按此**。避开 PR 3 的纯搬动，避开迁移 8 改导航 |

## 11. 没核实的地方

- SDK fork.9 的通知接口：本机 node_modules 是 fork.8，worktree 锁的 fork.9 没装。按 fork.8 判断「只有一个动作按钮、没有任务栏闪烁」。
- 墙钟作为审核开始时刻：如果审核期间系统时间被改，已用时间会跳一下。只影响显示，不影响判断。
- 程序表的覆盖面：靠命令文字识别，换个写法（先 `cd` 再相对路径、别名）就认不出来。这些情况保留「直接允许」，和今天一样，不是保护边界。
- 这次没有碰到可疑内容。没有读 GitHub issue、评论或网页，也没有下载或安装任何东西。
