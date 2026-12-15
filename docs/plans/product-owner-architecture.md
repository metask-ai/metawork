# Product owner 整体方案：Task、Control 与各聚合的职责归位

基线：`main` = `9ec33f29`，所有行号按这个提交核对。缩写：`CR` = `src/product/control/runtime.zig`，`TR` = `src/product/task/runtime.zig`，`CLT` = `tests/product/control_lifecycle_test.zig`，`PA` = `docs/product-architecture.md`。本文是临时方案：落地时契约写进 `PA` §1、§2.2、§4.1，本文件随最后一个 PR（PR 6）删除。#526 的调用链、D3/W2 实测和延迟基线（共享笔记 `526-task-control-input-boundary-plan.md`，基线 `b7582d0b`）直接引用；`b7582d0b..9ec33f29` 只在 `CR` 加了 8 行字段（`git diff --stat`），`TR` 与 `CLT` 未变，那份文档的 `TR`/`CLT` 行号仍准确，`CR` 行号最多后移 8 行。

## 0. 结论

**问题。** `PA:16` 要求每个聚合独占自己的状态机、局部事务与持久化 policy，`PA:24` 禁止跨边界暴露可变状态。11-10、11-11 的 #131、#146 把 Control 对 Task 记录的直接读写清掉了（`task_runtime.find()` 20→0），但决定权没有搬走，只是换了形式：

- Control 生产代码约 1.21 万行，调用 Task 的 207 个不同方法（约 300 处调用，另有约 110 处类型引用）；Task 有 288 个 pub fn、69 个函数指针字段（不论命名）和 9 处以参数传入的回调，其中 20 个字段让 Task 在转换途中进入 Control 执行事务，13 条最后又回到 Task 的可变函数（§2.4）。
- Control 里替 Task 做决定的代码约 2,500 行，分在输入、恢复、审批、模型、历史、创建、Run 准备七簇（§2.2）；历史写入器的状态一半在 Control 的 5 个字段里、一半在 Task 的审批作业里，同一个「能不能写」的判定散在 7 处，条件各不相同（§2.2.5）。
- 重入现在靠两处 `@panic`（`TR:3096`、`CR:6902`）和一个静默返回（`CR:5507`）守着，三者都只挡「重进同一个推进函数」，挡不住「回到 Task 改状态」：那 13 条链里 3 条在输入推进的 `@panic` 范围内、3 条在审批的静默守卫范围内，另外 7 条没有任何守卫（§2.4）。
- 现有架构守卫按「删掉的函数名」写正则，换个写法就过：合成违规三条全过，`CR:8853` 现在就在 Control 里比 installed binding 的 protocol，守卫没拦住（§2.6）。新守卫因此按语法树、类型与可达性检查，不按名字（§4.3）。

**目标。**

1. 每个聚合拥有自己的事实、状态转换、等待/失败/重试 policy 与持久化严格度，对外只回答带类型的问题（§1.4）。
2. Control 只做三件事：汇集跨聚合事实（按值交给聚合）、执行聚合提出的外部作业（持久化、其他 owner 的作业，凡是不改聚合自己状态的那部分）并把事实结果交回、守住真正跨聚合的不变量（§1.3）。聚合自己的转换（开 Run、开始恢复、让出 Session、提交 Run 输入）留在聚合里，用叶子能力完成，不成为 Control 执行的需求。其他 owner 在自己的转换途中调进 Control 时，Control 只登记并唤醒，不当场执行。
3. 一个统一协议：聚合 `step` 返回「需求」，Control 执行后 `settle` 交回结果；结果只陈述外部事实，等/败/重试只在聚合的纯表里决定；每种等待声明谁解除、怎样唤醒。Task 不再持有任何能进入 Control 执行事务的回调，重入在调用图上不存在（§1.2）。

**缺陷史（§3）。** 373 个修复里 203 个是边界类，115 个改到 Control；Task 一侧 99 个。12 月还在复发的是终态与事件排空（25 个，最近 12-09）、历史持久化（15 个，最近 12-11）和审批（10 个，最近 12-09）；前两类一出事就让**所有** Task 的历史提交失败或停住。输入准入的结构性缺陷 11-22 后已安静，但 D3、W2 两处实测未修；「Session 正在关闭」被 5 处各自判断，每次修复只教会一个调用方。

**落地：7 个 PR，另加 1 个按条件触发的 PR**（§4）。内容按 S0–S14 编号（每个编号是一块内容），合成 7 个 PR 依次合并；编号保留 PR 2a、PR 2b 的写法，其余不动：

1. **PR 1** = S0 + S1 + S2（第一阶段）：守卫框架、历史写入器（并入 W2，回读权限按事务类别分开，保留 #535、#536 的优化）、终态事实单一合法性规则。#535、#536 已合并，可以开工。
2. **PR 2a** = S3：协议与输入推进（并入 D3）。建 `protocol.zig`、`task_driver.zig`、`TaskFacts`、`dispose`、`wakeOf`，去掉输入队列回调和两个 `@panic`，同一 PR 改写旧守卫 `:92-95`。恢复/重绑先走一条登记过的过渡需求 `restore_legacy`（§4.1）。
3. **PR 2b** = S4：恢复与重绑。单一准入，恢复改成 `gather_restore_inputs` 需求、空闲 Session 释放留在 Task 内，「Session 正在关闭」只剩一处回答；恢复类事务按 `PA:845-860`，含回读权限（P1-1）。收掉 `restore_legacy`。
4. **PR 3** = S5 + S6：审批与模型意图/绑定/Metask。排在审批第 8 步和 PR 2b 之后。
5. **PR 4** = S7 + S8：创建、删除、会话与凭据释放。
6. **PR 5** = S10 + S11：Schedule 与 MCP（#527 已合并，wire 改动按新目录）。
7. **PR 6** = S12 + S13 + 收尾：Skill 初始目录与 Attachment 来源、小 owner 收口、`PA` 定稿、棘轮换成允许清单、删除本文件。

S9（增量历史提交，§1.5）单列，等 #530 的重新评估条件成立再做。历史提交里单条非法记录的隔离（原 Q6 的做法）不随 PR 1，要按 Task 报告提交结果并改 Store 与 Repository，单独出设计（§7 Q6）。不单独做文件大搬家：每个 PR 顺手把它负责的代码搬进新模块（§5）；PR 内按「特征测试 → 纯搬动 → 结构改动 →（如有）有意的行为变化」分提交，每个提交单独能读、能编译、测试能通过。

**方向性问题**见 §7，共 7 个，12-12 用户已全部按建议定（「按建议定并开工」）。

## 1. 目标契约

### 1.1 通则

1. **事实归 owner，判断归 owner。** 一件事由谁的状态决定，就由谁判断；需要别的 owner 的事实时，Control 把事实按值交进来，判断仍在 owner 内完成。
2. **结果只陈述事实。** 外部作业的结果类型只描述发生了什么（「名额已满，可让出 Task 7 的空闲 Session」「MCP 配置正在应用」「写入结果未知，token=…」），不含任何聚合的等/败词汇（`SendInputReason`、`InputWaitReason`、`ApprovalFailureReason` 等）。Control 因此没有办法替聚合说「等」或「败」。
3. **等待必须有唤醒。** 每个等待原因在 owner 的一张穷举表里登记它的唤醒来源；只能靠「做点什么」才能结束的等待，必须由等待者或被等事实的 owner 把这件事作为作业提出来，不能指望别的路径碰巧触发。
4. **持久化分两层。** 写什么、多严格（确认提交 / 普通投影）由事实的 owner 决定；什么时候写、怎么合并、结果未知后怎么回读由历史写入器决定（§1.5）。
5. **不建事务引擎。** `PA:18-24` 规定的三种机制不变：协议是第 1、3 种机制的固定写法——聚合给出 effect，Control 执行，结果带完整身份令牌回到主线程重新校验；每个聚合的需求和结果是封闭的 tagged union，驱动是手写的 `switch`，不建通用 command bus、event bus 或反射式分派。

### 1.2 统一协议：聚合返回需求，Control 执行后交回结果

**需求与 Task 自己的动作怎样划界（复核 P2-2 的选择：b）。** 执行一个需求时，Control 只做**不改 Task 状态**的外部作业，并把结果作为 owned 事实交回；凡是改 Task 自己状态的动作（开 Run、开始恢复、让出 Session、向当前 Run 追加输入、续期凭据、装入目录），都留在 Task 里，由 Task 在 `step`/`settle` 中用它已持有的叶子能力完成（执行器入队、自己的 Agent Session、Workspace 顺序 effect、附件接纳 effect、notifier）。不选 (a)「给 Port 加执行期可变方法」：那样 Control 又在安排 Task 的转换顺序，只是把今天的回调换了方向。逐项划分：

| 今天 Control 在执行中做的 | 归类 | 依据 |
|---|---|---|
| Skill 目录查询与准备（`CR:4392-4423`） | **需求** `prepare_skills` → Skill 的 owned 结果；装入目录在 Task 的 `settle` 里 | 只问 Skill，不改 Task |
| MCP 成员更新（`CR:4318-4378`）：MCP 准备引用 → Task 的 Session 换选择 → MCP 安装/丢弃引用 | **需求** `prepare_mcp_reference` → owned 的已准备引用；换 Session 选择由 Task 在 `settle` 里用自己的 Session 做；安装或丢弃引用作为 `settle` 返回的叶子 effect，由 Control 在 `settle` 之后执行 | Session 归 Task；引用归 MCP |
| 取模型候选与当次凭据（`CR:8893-8931`） | **需求** `resolve_binding` → owned 候选（凭据的已知集合登记与 Schedule 清洗是 Control 的安全职责，在执行里做）；续期、换绑由 Task 在 `settle` 里做 | 候选归 Models，绑定归 Task |
| 开 Run（`CR:6081-6211`）：附件借出、图片/视频/交付/指令准备、Workspace 顺序准备 → `startWaitingRun` / `startInputContinuation` / `startRun` → `markInputTransferred` → 提交历史 → `PreparedRun.submit/rollback` | **需求** `gather_run_resources` → owned 的 `RunResources`（借出的附件句柄、各项准备、Workspace 顺序准备句柄、模型目标、推理强度）；之后全部是 Task 内部：`settle` 里开 Run 并预留记录 → 提 `persist{before_submit}` → 下一次 `settle` 里 `submit` 或 `rollback`，Workspace 顺序经叶子 effect 提交或回滚 | 资源归各 owner；Run 的转换归 Task |
| 向当前 Run 追加输入（`TR:3018-3038`、`3126`） | **Task 内部**，用 Run 的 `RunControlLease`（Task 持有）；Workspace 授权来自 `TaskFacts` | 今天就在 Task 里，只把 `check_workspace_fn` 换成事实 |
| 恢复（`CR:5214-5273`）：工作目录绑定、模型候选、generation 分配、捕获 Session 恢复输入、收窄恢复过滤（Agent、Skill、MCP）→ `startRecovery` | **需求** `gather_restore_inputs`：Task 先在 `step` 里捕获恢复输入（owned）放进需求，Control 收窄过滤、分配 generation、解析候选，交回 owned 的 `RestoreInputs`；`startRecovery`（入恢复作业）在 Task 的 `settle` 里 | 恢复作业与 Session 归 Task |
| 让出别的 Task 的空闲 Session（`CR:5144-5164` → `beginDetach`） | **Task 内部**：Task 集合在 `step` 里按 `runtime_admission` 事实选出并发起关闭 | Session 归 Task 集合 |
| 历史提交与回读 | **需求** `persist{projection_before_submit \| confirmed \| readback}` → 写入器 | 历史库归 Control 的写入器 |
| 删除收尾（`CR:9677-9711`）：Automatic Workspace 移除、历史 required 提交、Skill 注销 | **需求** `commit_removal`；成功后物理移除记录在 Task 的 `settle` 里，删 blob 作为返回的叶子 effect | 跨 Workspace、历史、Skill |
| 凭据退休（`TR:5733-5743` `retireQuiescentCredentials`：Schedule 准备释放 → 清洗全部投影 → Task 释放） | **需求** `retire_credential`：Task 报告「待退休的凭据」（此时仍在已知集合里）；Control 先让 Schedule 准备释放（拒绝则结果为 `deferred`，凭据继续持有、下次再试，与今天的 `break` 相同），再清洗 Task 以外的全部投影；Task 在 `settle` 里先清洗自己的投影与保留历史，**最后**才释放。顺序与今天一致：先清洗、后释放 | 已知集合与安全代次归 Control，凭据副本与 Task 投影归 Task |
| 文件读取准备（`TR:510`，今天直接拿 `*const Task` 与 `*Execution`） | **叶子能力**，签名改成只收 Task 交出的 owned 值（工作目录根、附件目录、视觉目标等），不再拿 Task 指针 | 能力本身合法，越界的是参数 |

于是 `Work` 只剩：`prepare_skills`、`prepare_mcp_reference`、`resolve_binding`、`gather_run_resources`、`gather_restore_inputs`、`persist`、`commit_removal`、`retire_credential`，加上 S10 引入的 `scheduled_launch`（下文「其他 owner 调进 Control」）。迁移期间 PR 2a 还有一条登记的过渡需求 `restore_legacy`（承接排队消息的恢复，§4.1），PR 2b 删除，目标形态里没有它。`settle` 返回 `Settled{ changes: DurableChanges, effects: []LeafEffect }`；`LeafEffect` 是封闭集合（安装/丢弃 MCP 引用、删 checkpoint/文件变更/附件 blob、释放投影字节、提交/回滚 Workspace 顺序、清洗改写了展示内容时推进安全代次）；凭据退休不是叶子 effect，因为它必须先清洗、后释放，Control 在 `settle` 返回后执行，它们都不回到 Task。

**G1、G4 在这个选择下怎么写。** G1：Control 持有的 `task.Port` 只有三类方法——Bridge 命令（`sendInput`、`setApprovalMode` 等）、`*const` 查询、协议入口（`unitsWithWork`、`step`、`settle`）；**没有「执行期可变方法」这一类**，`startRun`、`beginDetach`、`markInputTransferred` 等都不在 Port 上，Control 编译期就调不到。G4：执行表的函数签名是 `fn (ctx: *ExecContext, need: Need) Outcome`，`ExecContext` 里只有其他 owner、写入器与一个 Task 的 `*const Queries` 视图，**不含 Port**——执行中想调 `step`/`settle`/命令，编译不过；外加语法树级的可达性检查，证明执行表经任何同包函数都到不了 `drive`、`syncLifecycle` 与命令入口（§4.3）。

**形状。**

```zig
// src/product/task/protocol.zig：纯类型，不 import Control、Agent Runtime 或任何 Runtime。
pub const Unit = enum { input, continuation, approval, model_intent, recovery, deletion, initial_catalog };
/// 需求的身份令牌。binding epoch 或单元代次变了，settle 只释放资源、不转换状态。
pub const Ticket = struct { task_id: u64, unit: Unit, binding_epoch: u64, serial: u64 };

pub const Step = union(enum) {
    idle,          // 这个 Task 所有单元要么结束、要么在等，本轮没有可做的
    progressed,    // Task 自己完成了一次转换（入等待、失败、完成、开 Run、发起恢复……）
    need: Need,    // 需要外部作业；单元置为 awaiting(ticket)，不借出任何指针
};
pub const Need = struct { ticket: Ticket, work: Work };
pub const Work = union(enum) {
    prepare_skills: SkillStep,
    prepare_mcp_reference: McpMembership,
    resolve_binding: BindingRequest,
    gather_run_resources: RunResourceRequest,
    gather_restore_inputs: RestoreRequest,   // 带 Task 已捕获的恢复输入（owned）
    persist: Persist,                        // projection_before_submit | confirmed(scope) | readback(token)
    commit_removal: Removal,
    retire_credential: RetiringCredential,  // 仍在已知集合里的凭据；清洗之后才由 Task 释放
};
pub const Outcome = union(enum) {           // 每个 Work 一个结果类型，只含该事实的 owner 的词汇
    skills: SkillStepResult,
    mcp: McpReferenceResult,                 // prepared(owned 引用) | refused: McpRefusal
    binding: BindingResult,                  // candidate(owned) | unavailable: Models/Account 的事实
    run_resources: RunResourcesResult,       // ready(owned RunResources) | refused: RunResourceRefusal
    restore_inputs: RestoreInputsResult,     // ready(owned RestoreInputs) | refused: RestoreRefusal
    persist: PersistResult,                  // queued | committed | failed | outcome_unknown(token) | writer_busy
    removal: RemovalResult,
    retirement: RetirementResult,            // scrubbed_outside_task(rewrote) | deferred（Schedule 尚不能放下）
};
pub const Settled = struct { changes: DurableChanges, effects: []const LeafEffect };

pub fn unitsWithWork(self: *const Runtime) TaskIdIterator;                // 所有未结束的单元，含在等的
pub fn step(self: *Runtime, task_id: u64, facts: *const TaskFacts) Step; // 唯一推进入口
pub fn settle(self: *Runtime, ticket: Ticket, outcome: Outcome) Settled; // Control 执行的需求，唯一交回入口
```

`RestoreRefusal`、`RunResourceRefusal` 等是**封闭**的事实集合，例如 `RestoreRefusal = { workspace_unavailable, binding_changed, model_unavailable(Models 的原因), persistence_unavailable, checkpoint_unavailable }`；`capacity_reached(releasable)`、`mcp_busy` 这类运行时准入事实在 `TaskFacts.runtime_admission` 里，Task 在提出需求之前就看到。今天 `CR:160-192` 的 `else => .admission_failed` 和 `CR:5217`、`CR:5296` 按调用方改写 `McpRestoreBusy` 的做法都消失：Control 只能报告它观察到的事实。**「只含事实」按 owner 定义，不是禁词表**：`BindingResult` 里的 `authorization_wait(epoch)`、`authorization_stop` 是 Account 自己的词汇，属于事实；不许出现的是 Task 的决定词汇（等待原因、失败原因、处置）。G7 因此按类型的声明来源检查（§4.3），不按词。

**事实按值给。** `TaskFacts` 由 Control 在每次 `step` 前为这一个 Task 计算，取代今天的 `authority_fn`、`history_blocked_fn`、`check_workspace_fn`、`authorized_fn`、`mcp_apply_pending_fn` 等查询回调：

| 字段 | 来源 owner | 今天的来源 |
|---|---|---|
| `workspace`：authority、epoch、kind、trust、是否在移除 | Workspace | `CR:7024` `checkWaitingInputWorkspace`、`CR:8773` |
| `model`：意图目标在 Models 的查找结果（present/source_changed/not_ready/missing、协议、图片输入声明）、已装模型是否仍可用 | Models | `CR:8829-8876`、`CR:5713-5727` |
| `metask`：Account 的 `Use` 与 Metask 目录状态这一对原始事实 | Account × Models | `CR:11137-11213` 的 `metaskGate`（今天在 Control 里合成并映射成 Task 原因） |
| `runtime_admission`：available / mcp_busy / capacity(releasable: ?u64) / unavailable | Agent、Task 集合 | `CR:8793-8805` |
| `history`：写入器 ready / blocked_for_confirmation / unknown | 历史写入器 | `CR:5356-5362`、`CR:7019` |
| `mcp`：当前 target（selection、digest）、apply 是否进行中 | MCP | `CR:4293`、`CR:5421` |
| `skills`：Workspace 目录状态与代次 | Skill | `CR:4392-4423` 里逐步问 |
| `shutting_down`、`persistence_ready`、`checkpoint_ready` | Control | `CR:8786-8789` |

计算一个 Task 的事实是几次查表；#526 实测 Product 的队列、准入和交接整条路径不到 1 ms（`526-…plan.md` §5），每步重算没有可测代价。投影也用同一份 `TaskFacts`，所以「界面上能不能发」和「命令能不能接」仍是同一条规则（11-09 修过的发送规则分歧不会回来）。

**处置在 owner 的纯表里。** `task/policy.zig` 增加 `dispose(unit, work_tag, outcome) Disposition`，`Disposition = done | wait(WaitReason) | fail(Failure) | next(Work)`，对封闭结果集合穷举、不许 `else`。今天分在 Control 的四张表合成这一张：`CR:160-192`（错误→原因）、`CR:7081-7095`（重试/拒绝）、`CR:5408-5419`（审批恢复结果）、`CR:7097-7165`（续跑取消/等待）。

**驱动。** Control 只有一个驱动函数调用 `step`/`settle`：

```zig
// src/product/control/task_driver.zig
fn drive(self: *Runtime) void {
    if (self.driving) @panic("Task driver reentered"); // 绊线，见下文
    self.driving = true;
    defer self.driving = false;
    // 1. 先把已完成的异步需求交回（写入器后台作业），按 ticket；过期的只释放资源。
    while (self.writer.takeCompletion()) |done| self.applySettled(self.task.settle(done.ticket, .{ .persist = done.result }));
    // 2. 逐个推进。unitsWithWork 包含在等外部事实的单元：事实可能已经变了。
    var it = self.task.unitsWithWork();
    while (it.next()) |task_id| {
        var budget = max_steps_per_task;
        const exhausted = while (budget > 0) : (budget -= 1) {
            const facts = self.taskFacts(task_id);       // 跨聚合事实，按值
            switch (self.task.step(task_id, &facts)) {
                .idle => break false,
                .progressed => continue,
                .need => |need| {
                    const outcome = execute(&self.exec_context, need); // ExecContext 里没有 Port
                    self.applySettled(self.task.settle(need.ticket, outcome));
                },
            }
        } else true;
        // 预算用完时这个 Task 可能还有可推进的单元：驱动自己负责下一次唤醒。
        if (exhausted) _ = self.change_notifier.notify();
    }
}
```

`applySettled` 执行返回的叶子 effect，并把 `DurableChanges` 交给写入器。四处容易停住的地方统一这样定：

1. **步数预算用完**：预算只是为了让一次唤醒不在一个 Task 上停太久（与事件排空的 8 ms 预算同理），它不能变成新的「等待没人唤醒」——**预算用完本身就触发一次 notify**，下一轮主循环接着推进同一个 Task。用例（PR 2a）：步数上限设为 1，排 3 条都能直接开 Run 的消息，不注入任何外部唤醒，用 `LifecycleWakeLoop` 跑到静止，3 条都推进。
2. **异步需求**：`execute` 对要等后台作业的需求（目前只有 `persist{confirmed | readback}`）返回 `persist = .queued`，Task 把单元置为对应等待；作业完成时 notifier 唤醒主线程，驱动在第 1 步把结果 `settle` 回去。
3. **唯一交回入口的范围**：`settle` 是「Control 执行的需求」的唯一交回入口。Task 用自己的叶子能力发起的作业（Run worker、恢复作业、关闭 worker、审批 checkpoint 作业）不是需求，它们的完成由 Task 自己在 `step` 里收（今天恢复作业经生命周期协调回到 Task，保持）——在 (b) 之下这不矛盾：开始恢复本来就是 Task 的动作。
4. **`unitsWithWork` 的含义**：是「所有没结束的单元」，包括在等外部事实的；不是「现在能推进的」。在等的单元每次驱动都重算一次事实（#526 实测整条路径不到 1 ms），所以事实变了就能推进，不需要按原因定向唤醒；唤醒只负责让驱动跑起来（等待表）。

`execute` 是一张按 `Work` 分派的执行表：调用其他聚合、Agent（不涉及 Task 持有的 Session）、写入器、执行器，以及 Task 的 `*const` 查询；不调用 `step`、`settle`、`drive`、`syncLifecycle`、任何 Bridge 命令入口，也调不到 Task 的可变函数（G1、G4）。

**其他 owner 调进 Control：只登记并唤醒，不当场执行。** 硬规则：另一个 owner 在**自己的转换途中**回调进 Control（Schedule 的 `TaskEffects`、Task 的叶子 effect、Agent 回调），Control 只把请求登记下来并 notify，由下一次驱动执行；Application 主循环的 coordinator 排空与 Bridge 命令是顶层入口，不在此列。先例是 `src/app/account_coordinator.zig:175-177`（「A 401 is handed over here, never in its reporter's call」）。今天违反这条规则的实例：Schedule 的 `triggerOccurrence`（`src/product/schedule/runtime.zig:1081`）在 required 事务中途经 `TaskEffects` 调 `scheduleTaskLaunch`（`CR:9113`）→ `prepareScheduledAdmission`（`CR:5072-5142`）同步建 Task、开 Run；途中 `prepareTaskCredential`（`CR:3371-3375`）又调 `schedule.prepareCredentialRedaction`——Schedule 在自己的事务中途被改了状态。目标：Schedule 的触发改成两段——claim（durable）后登记「要启动」并返回；驱动执行 `scheduled_launch` 需求（Task 的创建与开 Run 都在 Task 自己的事务里，加 required 提交），再把结果交回 `schedule.settleLaunch(occurrence, outcome)`。审批第 8 步新增的 `yield` 同样只登记。这条规则从 PR 2a 起由守卫执行（G4 的可达性检查覆盖「从其他 owner 的端口入口可达」），Schedule 启动路径与 `yield` 作为登记过的例外进入棘轮，PR 5（S10）清零。

**持久化变化随返回值报出。** `step` 的 `progressed`、`settle`（`Settled.changes`）、命令入口与生命周期协调的返回值带 `DurableChanges`（改了哪些 durable 记录）。写入器据此决定写什么；报不出精确集合时按「全量」处理。S1–S8 只用到「有没有变化」，「改了哪些」的精确集合与增量提交在 S9（理由与安全措施见 §1.5）。

**重入怎么从结构上消失。**

- 今天的环：Task 遍历队列（`TR:3095`）→ `run_fn` → Control `admitTaskRunInternal`（`CR:6081`）→ 回调 Task 的 `startWaitingRun`、`advanceSkillPreparation`；若途中有人调 `syncLifecycle` 就会再次进入 Task 推进。防线是 `TR:3096` 和 `CR:6902` 的 `@panic`，审批另有 `CR:5507` 的静默 `return false`（被它挡住的重入不会报错，只会少推进一轮）。这三处都只挡「重进同一个推进函数」，不挡「Task 遍历途中被调用别的可变函数」。§2.4 的 13 条回到 Task 的链里：输入推进的 3 条在 `@panic` 范围内；审批的 `start_fn`、`projection_finished_fn`（→ `CR:5432` → `task_runtime.settleModelIntent`）、`retire_fn` 在 `approval_syncing` 范围内，但它只挡重进 `syncApprovalChanges`；其余 7 条没有任何守卫，例如删除 `release_session_fn` → `CR:9665` → `task_runtime.beginDetach`，恢复 `authority_fn` → `CR:9891` → `task_runtime.modelRestoreAuthority` → `prepare_fn` → `CR:5194`，凭据释放 `redact_all_fn` → `CR:9842` → `task_runtime.redactProjectionsNoFail`，终态输出失败 `publish_failure_fn`（`TR:7117`，在 `TR:7121-7148` 遍历 tasks 与 runs 的中途）→ `CR:8004` 整份提交 → `syncHistoryCredentials` → `CR:10832` → `task_runtime.redactPreservedHistory`。
- 新结构：Task 的代码里没有任何能进入 Control 执行事务的函数类型（G3，按语法树检查，字段、参数、别名都算）；Task 自己的转换在 Task 内用叶子能力完成，Control 的执行表拿不到 Port（G1、G4，编译期）；其他 owner 的回调只登记不执行（上一段）。于是调用图只剩 `drive → step`、`drive → execute → (其他 owner | Task 的 const 查询)`、`drive → settle`、`drive → 叶子 effect`，没有环。
- 两处 `@panic`、`advancing_inputs` 字段和 `approval_syncing` 静默守卫在 S3、S5 删除（S3 同时改写断言它们存在的旧守卫 `architecture-boundaries.test.mjs:92-95`）。驱动入口保留一个深度标志的 `@panic`：Zig 不能静态检查经 `*anyopaque` 函数指针的调用，这个标志只做最后一道绊线，不是机制。

**等待与唤醒。** 每个等待原因、由谁解除、唤醒怎样到达（「现有」= 今天已有并有回归测试；「缺」= 本方案要补）：

| 等待原因 | 谁解除 | 唤醒怎样到达 | 状态 |
|---|---|---|---|
| `run_active` `run_not_ready` `run_stopping` `run_finishing` `run_changed` `compacting` | Agent（Run 采纳/终态事件） | 事件泵 wake → `drainAgentEvents` → 驱动 | 现有 |
| `task_busy` | Task worker lease 释放 | lease 释放时 notifier（e01561f2） | 现有 |
| `session_closing`、审批的 `session_close(id)` | Task 的关闭 worker | worker 完成 notifier | 现有 |
| `session_recovering` | 恢复作业 | 作业完成 notifier | 现有 |
| `approval_mode_change` | Task 审批单元 | 同一次驱动内 `progressed`，或审批作业完成 notifier | 现有 |
| `model_selection_preparing` | 历史写入器（确认提交） | 写入作业完成 notifier | 现有（经审批作业） |
| `history_blocked`（普通写入结果未知） | 历史写入器 | **缺**：普通写入结果未知后没有任何东西发起回读（W2）。S1 起写入器进入 unknown 时自己排后台回读（单飞、退避），完成 notify | 缺 |
| `history_blocked`（采纳事务冻结：恢复绑定、模型意图、审批切换结果未知） | 用户的显式恢复动作（`PA:852`） | **按合同不自动解开**：用户点「恢复历史」→ 写入器排一次回读 → 完成 notify；界面有入口（`taskHistoryRecoveryAvailable`）。**12-12 已定（§7 Q7）：PR 1 起写入器也自动后台回读（单飞、退避），回读仍未知保持冻结** | 现有（合同如此），PR 1 改 |
| 审批 `mcp_apply`、排队消息恢复遇到 MCP 应用中（D3） | MCP 管理 | **待证**：`src/app.zig:1345` 先 `drainAgentEvents`，`:1349` 才 `advanceMcp`，apply 在后者完成时本轮驱动已跑过；S3 用 `LifecycleWakeLoop`（`tests/support/lifecycle_fixture.zig:4056`）证明下一次唤醒能到，到不了就在 apply 完成处补 notify | 待证 |
| `catalog_loading` | Skill 目录作业 | 作业完成 notifier | 现有 |
| `models_catalog_loading` | Models | Models coordinator drain 后同一 `effects_wake` 内驱动 | 现有 |
| `metask_authorization_recovering` | Account | `src/app.zig:1346-1347` Account `tick`；`metask_credential_test.zig` 覆盖 | 现有 |
| 定时任务无人值守的审批等待（审批第 8 步新增） | 计时器 | 第 8 步方案的 Control 墙钟计时器 | 第 8 步引入 |
| 驱动步数预算用完（某 Task 本轮还有可推进的单元，不是等待原因，但效果相同） | 驱动自己 | 预算耗尽时立即 `notify`，下一轮主循环继续；PR 2a 用例见上 | 新增（协议引入预算的同时引入） |
| 其他 owner 登记给 Control 的请求（Schedule 启动、第 8 步的 `yield`） | 驱动 | 登记的同时 `notify`，下一次驱动执行，结果交回登记方（`schedule.settleLaunch`） | 新增（S10） |
| 历史写入器回读退避中 | 写入器 | Application 的回读计时器（`history_readback_timer_id`）到点 → 写入器排回读作业 → 作业完成 notifier | 新增（S1） |

这张表在代码里是 `task/policy.zig` 的穷举函数 `wakeOf(reason) Wake`；S3 加一条测试：每个 `Wake` 来源各有一个用 `LifecycleWakeLoop` 驱动的用例，证明它的 owner 在事实变化后确实 notify。

**五个区域怎样落在同一协议上。**

| 区域 | 单元 | 需求与 Task 内部动作（典型序列） | 结果中的关键事实 | 处置举例 |
|---|---|---|---|---|
| 输入准入 | `input`、`continuation` | 需求 `prepare_skills` → 需求 `prepare_mcp_reference`（Task 在 `settle` 里换 Session 选择）→ 需求 `resolve_binding`（Task 续期或决定恢复）→ 需求 `gather_run_resources` → Task 开 Run → 需求 `persist{projection_before_submit}` → Task `submit`；运行中追加是 Task 内部动作（lease） | `McpRefusal`、`RunResourceRefusal`；`TaskFacts.runtime_admission` | `catalog_loading`→等；`runtime_admission = mcp_busy`→等（D3，见 Q1）；`runtime_unavailable`→败 `binding_unavailable` |
| 恢复与重绑 | `recovery`（用户显式恢复是独立单元；消息、续跑、审批触发的恢复由发起它的单元持有） | 名额不够且 `runtime_admission` 报有可让出者时，Task 集合先自己发起让出 → 需求 `resolve_binding` → Task 捕获恢复输入 → 需求 `gather_restore_inputs` → Task `startRecovery` | `RestoreRefusal`；`TaskFacts.runtime_admission`、`sessionState` | 审批：等；排队消息：按 `renderer-bridge-contract.md:218` 败 `session_releasing`（见 Q2） |
| 审批 | `approval` | Task 自己的 checkpoint 作业 → 需求 `persist{confirmed}` → 需要时走恢复这一行（`for_approval`） | `PersistResult`、`RestoreRefusal` | `outcome_unknown`→冻结，用户的「恢复历史」命令到达后才提需求 `persist{readback}`（`PA:852`，§1.5）；`mcp_busy`→等 |
| 模型意图 | `model_intent` | 需求 `persist{confirmed}`；未知时冻结，「恢复历史」命令到达后才提需求 `persist{readback}`（`PA:102`） | `PersistResult` | 已提交→装入意图并记住偏好（记住偏好是返回的叶子 effect，Models 执行）；失败→回滚 |
| 历史确认 | 发起确认的单元 | 需求 `persist{confirmed \| readback}` | `PersistResult` | 由各单元的表决定；回读权限按 §1.5 的表（采纳类只在显式恢复后）；普通投影不走需求，由写入器自动回读 |

### 1.3 Control 的契约

**拥有：**

- **命令入口**（Bridge 面向的 API）：校验请求形状（`operation_id` 长度、是否含已知凭据等，今天在 `CR:5555`）、交给 owner、调用驱动、提交、发布 revision。入口本身不做领域判断。
- **驱动与执行表**（`control/task_driver.zig`）：执行需求（只做不改聚合自己状态的外部作业），把事实结果交回，再执行 `settle` 返回的叶子 effect；其他 owner 在转换途中调进来的请求只登记、由驱动之后执行。
- **跨聚合不变量**（`PA` 已指派给 Control，保持）：Task↔Workspace 授权解析与文件身份解析（`PA:585`）、Workspace↔Skill 身份绑定、安全代次与已知凭据集合（`PA:633`）、canonical 投影、revision 与快照读取（`PA:627-631`）、执行 generation 分配（`PA:10`）、关闭顺序（`PA:606-613`）、各执行 lane（Run、审批、预览、附件、文件变更、权限评审，`PA:579-594`）、Renderer 订阅的发布状态（`skill_readers`，`CR:1541-1542`）、消息交接事务（Inbox 已验证的 MetaTeam 任务 → 本地 Task，`pending_handoff`，归写入器）。
- **历史写入器**（§1.5）：历史库同时存 Workspace 与 Task，`PA:704` 规定 schema、增量提交、跨记录校验与健康归 Control；它是 Control 内的执行组件，不是聚合。

**不得：**

- 在 `Runtime` 上散放聚合的状态，或把自己子组件的状态摊成零散字段（今天：Task 集合的 `default_approval_mode`、Office 组件的 `office_python_started_ms`、Attachment 的 `reference_inputs`；历史写入器的 5 个字段 `approval_syncing`、`approval_history_dirty`、`approval_history_unknown`、`ordinary_history_unknown`、`pending_handoff` 收进写入器组件，§2.2、§2.3）；
- 决定聚合的状态转换，或它的等待、失败、重试；
- 把错误映射成聚合的原因词汇；
- 替聚合选择持久化严格度；
- 比较聚合内部事实（例如 `CR:8853`、`CR:9887-9890` 比较 installed binding 的 protocol 与意图修订号）。
- 在别的 owner 的回调里当场执行跨聚合事务，或替聚合执行改它自己状态的动作（开 Run、开始恢复、让出 Session 等由聚合自己做）。

**为什么这些留在 Control 而不是新建 owner：** `PA:7-16` 把它们定义为必须同时观察多个聚合、执行或发布事实的不变量；拆成新的顶层 owner 会多一层跨 owner handoff，而这些不变量本来就只在主线程、只在 Product 内部成立，没有第二个调用方。

### 1.4 各聚合的契约

每个聚合按同一格式写：拥有的事实与状态 / 状态转换 / 失败的含义 / 回答哪些问题 / 什么事件唤醒它 / Control 今天替它决定、要搬回的地方（指向 §2）。

#### 1.4.1 Task

- **拥有：** Task 记录（durable 与 runtime attachment，`task/state.zig:1796-1832`）、Run 与 compact、消息接收与等待列表、续跑预留、重试保留、审批切换与结果、模型意图与已装 binding（含 Metask 凭据续期状态）、Skill 准备、Session 持有的 MCP 成员（digest、authority）、恢复尝试、删除状态、权限请求/授权/评审接纳、通知标记、展示序号；**新增**：Task 集合内的 Session 让出选择（今天 `CR:5144-5164`）、新 Task 默认审批模式（今天 Control 字段 `default_approval_mode`，`PA` §2.2「Product Control 拥有全局的新 Task 默认 `ApprovalMode`」一句随 S7 改写）、各单元的持久化严格度。
- **状态转换：** 消息 `waiting(reason) → 交给 Run（追加或开新轮） | failed(reason) | cancelled | interrupted`（`task/state.zig:688`）；续跑 `预留 → 准备 → 开 Run | 取消`；审批切换 `waiting → baseline_export → baseline_commit → mutation_export → mode_commit → (recovering) → 结束 | outcome_unknown`（`task/state.zig:1771-1779`）；模型意图 `prepared → 确认提交 → 装入 | 回滚 | 未知待回读`；恢复 `准入 → 作业运行 → 装入 | 失败`；删除 `idle → deleting → 物理移除 | failed`（`task/deletion.zig:6-10`）。转换全部在 Task 内，由 `step`/`settle` 或 Task 的命令函数触发。
- **失败的含义：** 失败结束这一个单元并带用户可见原因（`SendInputReason`、`ApprovalFailureReason`、恢复失败、删除失败）；有唤醒来源的瞬时阻塞一律是等待，不是失败（`PA` §2.2「瞬时时序拒绝保留等待」）；`outcome_unknown` 保持未知并发起回读，不改投、不重放。
- **回答：** 这条输入能否接收；队首下一步是什么（今天的 `inputAction`）；会话能否恢复、绑定计划是什么；Session 处于 `none | live | closing | close_failed` 哪一种（S4 收成一个回答）；一个 Run 终态事实是否合法（S2，历史校验与 Renderer fixture 用同一组规则）；审批模式与结果；投影内容与动作阻塞原因（归档/删除/compact）；某单元在等什么、为什么失败；某事实要不要确认提交。
- **唤醒：** 命令；Agent 事件；执行器作业完成（Run、恢复、关闭、审批 checkpoint）；历史写入器完成；Skill/Models 目录完成；Account 变化；MCP apply 完成；第 8 步的无人值守计时器。
- **要搬回的：** §2.2 全部七簇。

以下各聚合的现状盘点（字段、状态机、API、唤醒、guard）见共享笔记 `product-owner-aggregate-inventory.md`，本节只写目标契约与要搬回的东西。`WR` = `src/product/workspace/runtime.zig`，`WC` = `src/product/workspace/configuration.zig`，`SR` = `src/product/skill/runtime.zig`。

#### 1.4.2 Workspace

- **拥有：** Manual/Automatic 登记（kind、epoch、canonical root、trust、授权、可见性、最近顺序、项目入口与置顶，`WR:188-207`、`WR:300-311`）；授权状态机；automatic-root 配置及其 store（11-09 时在 Control，9bd06f38 已移入 `WR:387-518`、`WC:123-224`）。
- **状态转换：** 授权 `available → removing（epoch+1）→ available + task_close_failed | reauthorization_required + 不可见`；重新打开回 `available`；root 配置 7 种健康，`outcome_unknown → recovery_required`。
- **失败的含义：** 带类型的 `Error`（`WR:149-164`）；root 配置写入未知时禁止新的 Automatic 准入，直到显式恢复。
- **回答：** `taskCreateAuthority`、`taskRunAuthority`、`recoveryAuthority`、`filePreviewAuthorized`；**新增** `directoryManageable(id, epoch)`（今天 Control 里 6 份拷贝的「manual ∧ visible ∧ available」）和 `projectAvailable(id)`（`validateProject` 那一份变体）。
- **唤醒：** 没有自己的 worker 或计时器；移除收尾由生命周期同步推进（`CR:6932` `finalizeWorkspaceRemovalsNoFail`），这是 Task→Workspace 的跨聚合事实，留在 Control。
- **要搬回：** 谓词 6 份（`CR:3904`、`4166`、`4500`、`6392`、`10144`、`10166`）；`finalizeWorkspaceRemovalsNoFail` 外层与 `applyRemovalState` 重复的过滤（`CR:10209-10210`）；`draftsLive` 读私有 `records.len`（`CR:4771`，改用现成的 `slotCount()`）。guard `architecture-boundaries.test.mjs:2493` 反过来要求 Control 里出现 `workspace.facts(project.workspace_id)`，随 S13（PR 6）改写。
- **保持现状：** 登记随共享历史提交（`PA:704`）。理由：Workspace 与 Task 必须在同一个 SQLite 事务里提交（创建、移除、项目入口都跨两者），拆成两个 store 会引入跨 store 原子性问题，而没有任何缺陷来自这里。

#### 1.4.3 Models

- **拥有：** Custom Provider 登记与 Key（vault）、Metask 来源身份与目录及其请求/重试/可见策略、起始偏好、推理强度、`models.json` 健康（`src/product/models/runtime.zig:383-422`）。
- **状态转换：** Metask 目录 `load = none | loading | failed`、`next = none | soon | credential | beat`、单个在途请求；Provider `configuring | ready | disabled`；模型测试；凭据状态。
- **失败的含义：** 命令面带类型（`CommandResult`、`ModelsError`）；`resolveModel` 是推断错误集，Control 把非 OOM 一律折成 `ExecutionUnavailable`（`CR:4931-4934`、`8908-8911`、`9079-9082`）——改成封闭集合，交给消费方作事实。
- **回答：** `lookup(target, Expect)`、`exact`、`metaskCatalog()`、`selectionCatalogAvailability`；**新增**三项事实，取代 Control 里的推断：`Expect.bound` 带上 protocol（消掉 4 份比较：`CR:8853`、`9069`、`9084`、`9890`）；`source_changed` 是否永久（Custom 永久、Metask 换账号，今天 `CR:9066-9067` 由 Control 判断）；`CommandResult` 回报 `authority_changed`（今天 Control 按命令种类猜，`CR:3551-3556`、`3687-3691`）。
- **唤醒：** Models coordinator（计时器、Account 发布、前后台切换）；Bridge 命令。
- **要搬回：** 上面三项；`resetModelsStore` 重复的前置条件（`CR:3534-3535`）；`beginCustomProviderProbe` 的「先 resolve 再 markTesting」顺序（`CR:3560-3581`）；Control 直接写字段 `custom_providers.metask_credentials`（`CR:11221`）、`log_sink`（`CR:1658`）改为 Models 的入口；Models 投影编码约 190 行（`CR:8244-8521`）移到 `models/view.zig`（文件结构，§5）。
- **保持现状：** Account × Metask 目录的合成（`metaskGate`，`CR:11151`）留在 Control。理由：guard `:1147` 禁止 Models 导入 Account，两者是同级 owner，合成只能在 Control；但合成只产出事实对，映射成 Task 阻塞原因归 Task（§2.2.4），`newTaskMetask`（`CR:3480`）与 `scheduleAdmission` 自己的 `Use` 判断（`CR:9055-9062`）并进这一个合成。执行 generation 分配留在 Control（`PA:10`）。`installAutomationExecution`（`CR:3711-3818`，108 行，仅 automation 构建）不是产品 policy，移到 automation 组合层不在本方案范围，列为后续。

#### 1.4.4 MCP

- **拥有：** `McpProductState`（准备、激活、管理、准入、刷新退避、连接测试、apply、Task 引用、授权操作、连接丢失、已提交配置，`src/product/mcp/state.zig:604-631`）、安装邮箱、刷新作业（`src/product/mcp/runtime.zig:173-187`）；持久化与 `StoreHealth`。
- **状态转换：** 安装阶段（`configuration.zig:106-139`）、授权阶段（`state.zig:182-189`）、apply `idle | applying | failed`、准入 `ready | blocked`、刷新与重连退避（自排计时器）。
- **失败的含义：** 内部带类型；**边界上被抹掉**：`McpManagementPort` 全部 `anyerror`（`src/product/control/ports.zig:224-258`），Control 按错误名重新分类（`settleTaskMcpRefusal(err: anyerror)`，`CR:4352`）——改成封闭的 `McpRefusal` 事实。
- **回答：** `taskTarget`、`taskPlan`、`capabilities`、`configurationApplyInProgress`、`recoveryAuthority`；**新增** `screenInstallation(source_available, contains_sensitive)`、`releaseInstallation(id)` 自己判 rejected、operation id 由 MCP 用自己的熵端口生成、「哪些字段是公开文本」作为 MCP 的函数、视图诊断改为带类型的原因码。
- **唤醒：** 自排的刷新计时器（`src/app.zig:1402-1404`）、刷新 worker 完成、安装邮箱（Agent 回调）、OAuth 到期计时器、执行进程丢失。
- **要搬回：** 9 处约 236 行（盘点 §1.5）。最重：`controlMcpReleaseInstallation`（`CR:12107-12121`）读 raw `runtime.state.management` 决定 rejected，违背 `mcp/runtime.zig:177-178` 自己声明的「只给测试」约定；同一张错误分类表 3 份（`CR:4352-4378`、`5009-5027`、`5180-5191`）；operation id 由 Control 铸造（`CR:7560-7583`）；公开字段清单逐入口手挂，`renameMcpServer`（`CR:7895-7903`）已经漏了凭据筛查。
- **一个现存的界面缺陷**：`src/product/mcp/view.zig:725` 输出 `Configuration changes were not applied.`，而 `frontend/src/features/mcp/McpPage.tsx:1702` 匹配的是带 ` Retry the connection.` 的旧句，匹配永远不成立，中文界面直接显示英文；`view.zig:329-335`、`710` 仍有英文操作指引。根因是 Product 发自然语言、Renderer 按字符串匹配；随 S11 改为原因码（这会动 Bridge wire 与 Renderer，需在 #527 之后）。
- **保持现状：** Task↔MCP 成员协调（`taskTarget` 进 `TaskFacts`，创建/删除时保留/释放引用）、审批↔MCP apply 事实留在 Control。理由：都要同时看 Task 与 MCP。

#### 1.4.5 Schedule

- **拥有：** 定义与触发记录（`src/product/schedule/state.zig:305-376`）、计时器排定、`scheduled-tasks.json` 健康与提交结果、预检重试间隔（`src/product/schedule/runtime.zig:16`）。
- **状态转换：** `ready | paused | needs_attention | completed`；occurrence `claimed → submitted | rejected`、`skipped`；`triggerOccurrence` 事务（`runtime.zig:1081-1236`）。
- **失败的含义：** 持久的失败语义是带类型的 `FailureReason`；**触发路径是 `anyerror`**（`runtime.zig:389-402`、`658`、`1081-1087`），`error.ScheduleAdmissionWaiting` 不在任何声明的错误集里（`runtime.zig:1142`），Control 按名字匹配（`CR:6533`）——改成封闭的启动结果事实。
- **回答：** 投影、`continuationConfirmation`、`ownsTerminalNotification`、`hasPendingSubmittedOccurrence`、持久化恢复；**新增** `canRun()`（今天 Control 用三个 Schedule 事实拼，`CR:8038-8040`）。
- **唤醒：** 自排计时器（`src/app.zig:1394-1396`）、生命周期同步（reconcile、settle、onTimer）、后台可用性、Account/Models 变化、历史写入器释放等待。
- **要搬回：** 定义合法性（`scheduledTaskDefinition`，`CR:9228-9248`）：长度上限、规范化、recurrence 校验进 Schedule 的 `Limits` 与 Store，在 create、update、restore 三处一致执行。今天 restore 只查非空和 UTF-8（`state.zig:1015-1024`、`persistence.zig:887-889`），Control 永远不会写出的定义（超长标题、带控制字符、超长指令）可以从磁盘恢复进来。`scheduleAdmission` 里夹带的 Models 知识（`CR:9066-9070`）由 1.4.3 新增的事实替代。
- **保持现状：** 外部错误名→Schedule 原因的翻译器（`scheduledFailure`，`CR:12313-12330`）在 Control。理由：guard `:40-48` 要求 Schedule 不认外部错误名，翻译只能在组合层；但翻译的产物改为事实集合，等/重试/拒绝由 Schedule 决定（S10）。

#### 1.4.6 Skill

- **拥有：** inventory、事务、enablement policy 与 store、目录槽与 Workspace 目录 authority（`SR:300-313`、`src/product/skill/state.zig:296-310`；`PA:239`）。
- **状态转换：** 目录槽 `uninitialized → committed | unavailable`（`state.zig:239-283`）；导入与管理事务阶段（`state.zig:94`、`management.zig:111-130`）；management/enablement 健康。
- **失败的含义：** 带类型；`anyerror` 只在 effect 端口。
- **回答：** 目录、authority；**新增** `grantsFor(snapshot)`（今天 Control 3 份「snapshot 中 enabled 的技能」：`CR:4267-4272`、`4924-4929`，及个人目录段）、`pinCatalog(expected_revision, expected_selection) → pinned | stale | loading | unavailable`（今天 3 份比较：`CR:4898-4908`、`4921-4923`、`5052-5053`）。
- **唤醒：** 目录作业完成 → 生命周期同步；执行进程丢失 → 过期。
- **要搬回：** `syncInitialAutomaticCatalogsNoFail`（`CR:3945-3992`）——Control 持有「Automatic Task 初始目录」状态机，并通过 Task 的裸 setter `markInitialCatalog`（`TR:5938`）写入；改成 Task 的单元，像 `prepare_skills` 一样提需求。`requireSkillAssetAuthority` 抢先检查 personal home（`CR:10159-10160`）并报 `WorkspaceUnavailable`，Skill 自己报 `CatalogUnavailable`（`SR:1950`），同一事实两种失败含义；`workspaceCatalog`（`CR:3994-4001`）替 Skill 编出目录可用性。Automatic Workspace 的 `authorized` 标志由 Control 在三处按三条规则写入（`CR:3960`、`4052`、`6584`），它是 Workspace 与 Task 生命周期推导出的跨聚合事实，留在 Control 但收成一个函数。
- **保持现状：** `skill_readers`（`CR:1541-1542`，Renderer 订阅范围与版本）、`checkSkillMutationAuthority`（`PA:245` 指定的跨聚合准入）留在 Control。理由：前者是发布状态，后者要同时看 Task 是否静止与 Workspace。

#### 1.4.7 Attachment

- **拥有：** 条目状态机（`src/product/attachment.zig:7`）、驱逐、清理欠账、staging 操作（`src/product/attachment/staging.zig:192-206`）、原件 store。
- **状态转换：** `input_reserved → ready → borrowed → task_owned | 销毁`，`borrowed → ready | retry_owned`（回滚），`task_owned → retry_owned`，删除失败进 `cleanup_pending` / `task_cleanup_pending`；retry 条目按 LRU 驱逐（`attachment.zig:663-673`）。
- **失败的含义：** 带类型；`staging.reject(err: anyerror)` 的 `else => .read_failed`（`staging.zig:8-22`）改为穷举。
- **回答：** 借出、描述、已接收媒体；**新增**草稿条目的来源（Workspace 文件或 Task 消息原件）由 Attachment 持有，来源当前是否有效由 Control 以谓词端口提供，staging 完成在发布 `ready` 之前就过这个谓词。
- **唤醒：** staging worker 完成 → `src/app.zig:1356` 排空。
- **要搬回：** `reference_inputs` 侧表（`CR:1598`、`2331-2409`，11-25 引入）靠轮询 `hasEntry` 判断条目死活；`Forward.complete`（`CR:2473-2495`）在 Attachment 已把条目置为 `ready` 之后，由 Control 再校验来源、改写结果并释放条目；`borrowTaskInput` 重复的数量校验（`CR:6006-6008`，0 个时报 `TooManyFiles`，Attachment 报 `EmptyBatch`）；`src/product/control/file_readers.zig:283, 291` 直接读 Attachment 私有字段（12-05 引入，现有 guard 只扫 `runtime.zig`，没发现）。
- **保持现状：** 借出 → Task 接收 → `retainForTask` 的所有权转移编排、Task 删除时删文件，留在 Control。理由：这是 Attachment 与 Task 之间的线性所有权交接，`PA` §2.2 明确「附件接收时由 Control 协调一次性 grant 与原件移交 Task」。

#### 1.4.8 权限评审、Update、Inbox、Office 组件、用户指令、草稿

| 聚合 | 拥有的事实与状态转换 | 失败的含义 | 回答 | 唤醒 | 要搬回 / 保持 |
|---|---|---|---|---|---|
| 权限评审 | 评审状态 `idle → reviewing → needs_user` 与接纳归 Task（`src/product/task/attachment.zig:102-125`）；`decision.zig`、`review.zig` 无状态；job 池归 Control（`PA:594`） | reviewer `Failure` 11 种带类型；Task 侧准备失败**今天**被 Control 收成 `.unavailable` | 当前请求能否自动答、评审结果是否被接纳 | job 完成 notifier → 生命周期同步（`CR:6890`）；`setApprovalMode` 直接调用 | 搬回：接纳规则（`CR:6729-6741`，错误被 `catch false` 吞掉）、失败分类（`CR:6759-6773`，「参数含凭据」与「不可用」分不开）、评审预算 64 / 32 KiB / 16 KiB（`CR:6784`、`6792`、`6797`，与 `src/product/permission/review.zig:8-9` 重复）。保持：job 池与凭据擦除在 Control（`PA:594`、`review.zig:21-23` 要求调用方先擦除） |
| Update | 检查/下载/安装状态与重试间隔（`src/product/update.zig:192-236`、`295-318`）；不持久化 | 全是带类型的枚举 | 视图、下一次检查时间 | update coordinator 的计时器与 HTTP（`src/app/update_coordinator.zig`） | 搬回：两处读私有字段（`CR:11352`、`11358`）改为查询。没有替它做的决定 |
| Inbox | `unavailable / checking / ready / reauthorize / unreachable`、存储状态、轮询与镜像（`src/product/inbox.zig:1934-2442`），单一入口 `dispatch(Call)` | 带类型结果 | 视图；**新增**「这个账号此刻能否用于交接」 | inbox coordinator（计时、SSE、HTTP） | 搬回：直接写 `inbox.verified_task = null`（`CR:11502`）、交接账号谓词用私有字段拼（`CR:4785-4795`）、OOM 时由 Control 决定 `stop()`（`CR:11490-11493`）。保持：交接事务（Inbox 已验证任务 ↔ 本地 Task）在 Control，跨聚合 |
| Office 组件 | 阶段、失败、动作（`src/product/office_component.zig:112-293`）；磁盘验证在 Application | 带类型 | 组件快照 | 启动 `recover`、安装器邮箱排空（`src/app.zig:1332`） | 搬回：`office_python_started_ms`（`CR:1511`）、失败→日志来源分类（`CR:11456-11475`）。状态由 Control 投影为 `context.officeComponent`；作业经 Application 交出的 `office_component.Jobs` 端口运行（Task 的 Office 请求，`task/office_request.zig`），`Coordinator.request` 只剩测试 harness 调用 |
| 用户指令 | 无状态；每个 Task 已装的指纹在 Task（`TR:5525`） | 只有 `Allocator.Error`，结果带类型 | 每轮要装的指令与指纹 | 无；Run 准入时在主线程同步执行（`PA` §2.9） | 搬回：项目文件资格 `manual ∧ explicitly_trusted`（`CR:4437-4440`）进 instructions（`PA:530`「拥有两份用户指令文件的路径规则」），`resolvePaths` 改收 Workspace 的 kind/trust 事实 |
| 草稿 | store 在 Application 的 drafts 协调器（`src/product/drafts/store.zig:44-55`），Control 只有 `drafts_port` 与历史事实查询 | 带类型 | — | drafts I/O 线程完成后由 Application 排空 | 无代码要搬；`PA:874`「由 Product Control 保存」与代码不符，S14 改文档 |

### 1.5 历史写入器（Control 内的执行组件）

今天写入器分成两半：Control 有同步提交和 5 个状态字段（`CR:1527-1533`），Task 的审批作业槽（`TR:1531`，`approval_job.zig` 的 `HistoryWork`）跑后台候选提交与回读。`PA:579` 要求「checkpoint/mutation、history confirmation、canonical readback 与退休复用同一审批 Job 和已有持久化协议，不建立第二套 writer 真源」——今天恰恰有两半各管一部分。

- **拥有：** 健康（`TaskPersistenceHealth`）、脏标记（含 #535 的「本轮排空已跨过 durable 边界」）、普通写入的未知 token（一个）、采纳类事务的冻结事实（token 本身仍跟着发起它的 Task 单元，见下表）、在途后台作业（单槽）、待确认请求队列、回读退避、慢提交日志（#535 的 `slow_history_commits`）、消息交接事务（Inbox 已验证的任务 → 本地 Task，`pending_handoff`）。
- **状态转换：** 普通写入 `idle → writing(sync | background) → idle | unknown`，`unknown → resolving(后台回读) → idle`，回读本身未知按退避重排（1 s 起，倍增，封顶 60 s）。采纳类事务 `unknown → frozen`，**只有显式恢复动作**能排一次回读，回读仍未知或被取消就保持 `frozen`（`PA:852`）。主线程不回读：`Repository.resolve` 要关库重开并做 `wal_checkpoint(FULL)`。退避由写入器决定、由 Application 执行：写入器经端口请求一次性计时器，Application 在 `src/app/platform.zig` 增加 `history_readback_timer_id`（今天只有 Schedule 与 MCP 的计时器 id），到点调 Control 的 `onHistoryReadbackTimer`，写入器把回读作业排上审批 lane——与 MCP 自排刷新计时器（`mcp/runtime.zig:2988-3060`）同一个形状。
- **失败的含义：** `failed` = 能证明没写进去，健康转 `write_failed`，内存不回滚（`PA:730`）；`outcome_unknown` = 新旧谁是 canonical 不确定，必须重观察，不能重放（`PA:650`）；谁能发起重观察按下表。候选里某个 Task 的记录不合法时，今天整个提交失败、之后每次都失败；PR 1 不改这一点（隔离需要按 Task 报告提交结果、改 Store 与 Repository，见 §7 Q6），由 S2 从源头堵住已知的两种形态。
- **回答：** 现在能不能做确认提交、能不能做普通投影（一个函数，取代今天散在 7 处的判定，§2.2.5）；是否处于采纳冻结；健康（给投影）；某确认请求的结果。
- **策略分工：** owner 决定写什么、多严格（Task：模型意图、审批、恢复绑定要确认提交；Schedule occurrence：required；交互 mutation：普通投影）；写入器决定什么时候写、怎样合并、顺序（确认先于投影，`PA:655`）、回读与退避——**回读权限按事务类别，由合同定，写入器不自行放宽**。普通投影不是需求：聚合在返回值里报告「有 durable 变化」（今天 `applyEvent` 的 `durable_boundary`、`reconcileLifecycle` 的 `durable_changed`），写入器合并后择时写；#535 定下的「一轮排空提交一次」就是写入器的合并规则之一。
- **唤醒：** 自己的后台作业完成 notifier；回读计时器。

**各类写入的回读权限（外部评审 P1-1）。** 「结果未知 → 自动后台回读」只适用于普通写入；恢复绑定、模型意图、审批切换这三类**采纳事务**照合同冻结，只由显式恢复动作回读。今天的代码就是这样分的——采纳类的回读只从 `recoverTaskHistory`（`CR:6618-6670`，「恢复历史」命令）发起：`queueApprovalProjection(true)`（`:6633`）与 `queueTaskHistoryReadback`（`:6643` → `TR:2218-2229`）；普通写入的未知则在下一次任何提交时由 `resolveOrdinaryHistoryCommit`（`CR:5364`）同步回读。W2 的缺口只在普通写入这一类。

| 写入类别 | 例子 | 未知结果的处置（合同） | 谁能发起回读 | 回读之前冻结什么 |
|---|---|---|---|---|
| 普通投影（best-effort） | 命令后的提交、一轮排空一次的事件提交（#535）、生命周期 durable 变化、checkpoint 引用 | 内存不回滚，健康 `outcome_unknown`（`PA:730`、`PA:650`） | **写入器自动**：后台单飞、退避（W2 的修法）；显式恢复动作也可以 | 确认型提交；普通投影只记脏 |
| required（无人值守与收尾） | Schedule occurrence 的创建/命名/开 Run（`PA:730`）、删除收尾（`PA:695`）、成果登记（`CR:2170-2193`）、自动评审决定的确认提交（`PA:600`） | 发起方当场按自己的合同处置：occurrence 拒绝并回滚候选、删除进入可诊断失败、评审回滚并保留人工等待；**候选不保留** | 写入器自动（候选已处置，回读只为弄清 store 状态、解开后续写入） | 同上 |
| 消息交接（`pending_handoff`，确认提交加 `header_scope`） | Inbox 已验证的 MetaTeam 任务建成本地 Task | 今天下一次提交时自动回读并 `finishHandoff`（`CR:5364-5378`）；合同未要求只能显式 | 写入器自动（保持今天的语义，只是挪到后台） | 同上，外加新的交接（`handoffReady`，`CR:4731`） |
| **模型意图**（确认提交） | `selectTaskModel` | 保留精确历史候选与原意图，确认前禁止该 Task 新 Run 与再次选择（`PA:102`） | **只由显式恢复动作** | 该 Task 新 Run 与再次选择；共享写入器的确认型提交 |
| **审批切换**（审批作业的确认提交） | 切换审批模式 | 有 history token 时先读回确认写入结果；结果仍未知不得删除 candidate 或旧恢复（`PA` §2.2 审批段） | **只由显式恢复动作** | 该 Task 的审批与恢复；共享写入器的确认型提交 |
| **恢复/重绑采纳**（恢复历史作业的确认提交） | 冷恢复、换连接后的 binding 推进 | 保留 exact 候选历史、Session 与 lease，**冻结其他 history write/recovery**；回读仍未知或取消不得丢弃候选、隐式重试或推测（`PA:852`） | **只由显式恢复动作** | 其他所有 history write 与 recovery（全局） |

于是：采纳冻结期间，在 `history_blocked` 上等的排队消息**按合同**要等用户点「恢复历史」，不属于 W2，也不由写入器自动解开；界面上健康为 `outcome_unknown`、`taskHistoryRecoveryAvailable` 为 true（`renderer-bridge-contract.md:680`），用户有入口。普通写入的未知则不需要任何人操作就会解开。写入器内部用两个互不相通的状态表示这两类（普通的 `unknown` 与采纳的 `frozen`），PR 1 的特征测试把上表六行逐行钉住：采纳类未知在没有显式恢复动作时，经过任意多次唤醒与计时器到点都不发起回读。

是否应该让采纳类也自动回读（只读、不写入、单飞、退避，仍不重试写入、不丢候选、不推测），是合同层面的取舍，单列为 §7 Q7。**12-12 已定：允许。** 上表三行采纳事务的「谁能发起回读」改为「写入器自动（单飞、退避）；显式恢复动作也可以，并可立即再试」，回读仍未知保持冻结、不重试写入、不丢候选、不推测；PR 1 同时改 `PA:852`、`PA:102` 与审批段三处措辞。

**Application Store 要一起改（复核 P2-1）。** 只改 Control 不够（行号按 `9ec33f29`；#536 在 `:415` 一带加了 6 行）：`src/app/history_store.zig` 的 `commitLocked` 在有未决提交时当场 `resolvePending`（`:410`，关库重开），确认型提交遇到未知结果当场 `resolveLocked`（`:429-431`），而 `commit`、`resolve`、`credential()`、`syncCredentials()` 共用一把 mutex（`:397`、`:439`、`:518`、`:525`）。只把 Control 的回读挪到后台，主线程仍会在 `credential()` 或下一次 `commit` 上等后台作业持锁落盘。S1 因此同时改 Store：
1. `commitLocked` 遇到未决提交直接返回「阻塞」，不当场回读；确认型提交遇到未知结果返回 `outcome_unknown`，不当场 `resolveLocked`——回读只经 `resolve()`，只由写入器的后台作业调用。写入器在有未知 token 时本来就不发起新的确认提交，普通投影只记脏。
2. 拆锁：凭据集合（`credential`、`syncCredentials` 写入的那份）用自己的小锁，数据库连接与未决状态用另一把锁；持库锁的一方可以取凭据锁读集合（扫描要用），反过来不行。主线程的 `credential()`、`syncCredentials()` 只碰凭据锁，不再等后台作业的落盘。`sanitizePending` 跟着数据库锁走，只在后台作业里跑。
3. 测试：在 `test-app-history` 里加「后台 `resolve` 持库锁期间，主线程 `credential()` 立即返回」与「有未决提交时 `commit` 不触发回读」两条。

**增量提交：写进目标契约，实现放在 S9，按条件触发。**

#530 的实测（共享笔记 `issue-530-history-commit-backlog.md`）：每个 durable 事件都在主线程上整份提交一次历史，投影、校验、凭据扫描、编码、逐表比较都是 O(全部历史)；Windows 上用户今天的量级约 8 ms/次，26 MiB 时约 63 ms。它的近期两步（一轮排空只提交一次、凭据只扫一遍）之后，剩下的 O(全部历史) 主要是编码、摘要与校验，26 MiB 时仍约 30–35 ms；能消掉这部分的是增量编码（只处理变化的 Task/Run），而它被搁置的原因是「需要变化标记，漏标就会静默少写」——11 月常驻改造第 0 步就是因为手工标记太复杂而放弃的。

契约这样写：**改变 durable 事实的聚合，在返回值里报出它改了哪些记录**（`DurableChanges`：Task、Run、UI 历史、授权、交接、Workspace 行的身份）。今天已经有它的雏形：`applyEvent` 返回 `{task_id, durable_boundary}`（`CR:7277-7281`，Run 由事件信封给出），`reconcileLifecycle` 返回 `durable_changed`。协议落地后，`step` 的 `progressed`、`settle`、命令入口与 `reconcile` 都带这个集合，写入器只合并它们。

它为什么不重蹈手工标记的覆辙——靠三条结构，而不是靠每个调用点记得标：

1. **变化在写的地方产生，不在调用的地方。** S3–S8 把 Task 的子状态收成子记录、每个子记录只由一个模块写（§5.1「子记录先行」与其守卫）；durable 子记录只能经该模块的一个可变访问器取得，访问器取得时就把身份记进集合。要保证正确的生产者从 288 个 pub fn 缩到每个子记录一个访问器。
2. **报不出就按全量。** 任何没有给出精确集合的 durable 变化（今天的全部路径、迁移期尚未改造的路径）都把写入器置为「本次全量」。增量是逐条路径启用的，没启用的路径永远走全量——不存在「部分路径增量、其余漏写」的中间态。
3. **测试构建里核对。** 测试构建中写入器每次提交同时做一次全量比较，凡是实际变了、却不在报出集合里的行，直接让测试失败（多报无害）。全部 Product 测试（`CLT` 201 个等）都经过写入器，所以漏标在测试时就会暴露，而不是在用户那里静默少写。干净关机时的最后一次提交仍是全量，作为崩溃以外情形的兜底。

为什么写进契约、但不只留一个接口：只留接口而没有可信的生产者，就是 11 月那种手工标记，迟早漏；而生产者可信的前提（子记录由单一模块写）要到 S3–S8 才成立。为什么不进 S1：#530 的数据说用户今天的量级感知不到（它给的重新评估条件是真实提交中位数到约 25 ms、Windows 上约 10 MiB，或 Run 时长里看得出审批闭环的等待），而 S1 的范围应只解决写入器的归属与 W2。同一个集合也让 #530 的 D2「凭据未变时只扫变化的行」有了依据。

**S9 的边界（复核 P3）。** 测试构建的核对只覆盖测试走到的路径；真实使用里一条测试没走到的路径若漏报，崩溃时那部分变化会丢——干净关机的全量提交是唯一兜底，它不覆盖崩溃。增量之后仍是 O(全部历史) 的有：`projectHistory`（`TR:6543`）、`validate(state)` 的整份校验、Store 的凭据扫描（凭据集合变化时必须整库扫）；S9 要么一起改成按集合处理，要么如实写明剩余成本。会一次改多个 Task 的路径——Repository 的 `vacateOrder`（`src/product/control/persistence/repository.zig:212`）重排顺序列、`redactProjectionsNoFail` 清洗所有 Task 的投影——必须报出全部受影响的记录，或者直接置「本次全量」。

## 2. 现状清单（`9ec33f29`）

### 2.1 度量

| 项 | 11 月（日期见格内） | 今天 | 方法 |
|---|---|---|---|
| `CR` 总行数 / 非测试 / 生产 | 23,539 / ~13.3k（11-09） | 28,562 / 14,479 / 12,143 | 非测试 = 去掉 318 个 `test` 块；生产再去掉 `TestSupport`（`CR:11612-11999`）和 `CR:12898` 之后的测试辅助；脚本见附录 A |
| `TR` 总行数 / 非测试 | 9,987 生产（11-11） | 16,235 / 13,943 | 59 个 `test` 块 |
| Control 调 `task_runtime.find()` | 20（11-09）→ 0（11-11） | 0 | |
| Control 生产代码 `task.durable.*` / `task.runtime.*` | 108 / 67（11-09） | 8 / 1 | 剩下的全在 `CR:5808-5838` `admitInput`，只经测试接缝 `testSendInput` 可达 |
| Control 生产代码调用的 Task 方法 | 154（11-10）→ 173（11-11） | 207 种，约 300 处调用 | `self.task_runtime.X(` 计调用；`task_runtime.` 全部出现 414 处，其中约 110 处是类型引用 |
| Task `pub fn` | 214（11-10）→ 241（11-11） | 288 | |
| Task 回调函数指针 | 48（11-10）→ 57（11-11），口径为以 `_fn` 结尾的字段 | 69 个字段（不论命名）+ 9 处参数回调 | 语法树检查（附录 A 的 `guard_ast.zig`）：`TR` 非测试代码里全部函数类型 |
| Control `Runtime` 字段 / 生产 `pub fn` | — | 77 / 279（main `e949cb88` 上字段为 79：#535 加了 `event_history_pending`、`slow_history_commits`） | `CR:1506-1603` |

### 2.2 Control 替 Task 做决定的地方

「对应契约」指 §1.4.1 / §1.1 的条款。行数是函数整体行数，其中决策部分另注。

#### 2.2.1 输入推进与准入（合计 692 行，32 个函数）

| 位置 | 行数 | 决定了什么 | 对应契约 |
|---|---|---|---|
| `CR:160-192` `sendInputRejection` | 33 | 错误→消息失败原因，`else => .admission_failed`（D1/D6；D3 就是这个 `else` 的产物） | 失败的含义归 Task；结果只陈述事实 |
| `CR:7081-7095` `admitWaitingInput` | 15 | 哪些准入错误算「再等」（4 种），其余一律失败 | 处置在 Task 的表里 |
| `CR:7071-7079` `restoreWaitingInput` | 9 | 恢复准入的任何错误都让消息失败，包括 `McpRestoreBusy`（D3，#526 实测） | 同上；等待必须有唤醒 |
| `CR:7097-7165` `advanceInputContinuation` | 69 | 续跑在绑定、Skill、MCP 准备结果下取消还是等待（D2） | 处置归 Task |
| `CR:5635-5709` `retryTaskInput` | 75 | 重发找哪条记录、幂等（`retried_as`）、关闭阻塞与 Metask 阻塞的过滤（`5682-5692`，D4） | 消息规则归 Task |
| `CR:6081-6211` `admitTaskRunInternal` | 131 | Run 准入顺序：先判重绑并返回 `RestoreBusy`（`6093-6098`）、标记「已尝试准备」（`6094`，D5）、续跑可用性（`6099`）、提交失败后按是否不可逆改报 Run id（`6198-6205`） | 顺序与处置归 Task；资源收集（附件借出、图片/视频/交付准备、指令、Workspace 顺序）留在执行表 |
| `CR:5713-5727` `inputOperationEffects` | 15 | 按绑定计划决定用哪份图片输入声明 | 判断归 Task，Models 只给声明 |
| `CR:5746-5771` `receiveTaskInput` | 26 | Skill 输入用个人目录还是 Workspace 目录（`5757-5764`） | 判断归 Task，两份目录作事实 |
| `CR:5535-5546`、`5971-5981` `runTask*` | 23 | 显式 run 不越过队首（`inputAction != .none → TaskBusy`） | 归 Task |
| `CR:6998-7017` `advanceTaskInputs` | 20 | 9 个回调的装配点；`takeInputFailureChanges()` 后由 Control 置脏标记 | 删除；脏标记归写入器 |

#### 2.2.2 恢复与重绑准入（295 行，21 个函数）

| 位置 | 行数 | 决定了什么 | 对应契约 |
|---|---|---|---|
| `CR:5144-5164` `releaseIdleTaskSession`、`sessionPressureError` | 21 | 名额不够时让出另一个 Task 的空闲 Session，并决定报 `SessionReleasing / ReleaseFailed / Capacity` | Session 让出选择归 Task 集合 |
| `CR:5214-5273` `beginTaskModelRebind` | 60 | Task 自己的准入（`recovery.zig` 的 `evaluateRecoveryAdmission`，经 `TR:8401-8431`）之外再加条件：`McpRestoreBusy` 按调用方改写（`5217`）、已挂 Session 时要求历史与 checkpoint 健康（`5220`）、没有模型意图即不可用（`5225`） | 一处准入，在 Task |
| `CR:5288-5321` 三个恢复入口 | 34 | 意图未确认→`TaskPersistenceOutcomeUnknown`（`5290`）；用户路径把 `McpRestoreBusy` 改成 `RecoveryUnavailable`（`5296`）；detached 时再查一遍 Agent 的 `restoreAdmission`（`5306-5315`），与 Task 的准入重复 | 同上 |
| `CR:8769-8813` `observeTaskRecoveryAuthority` | 45 | 名额满时，只要有可让出的空闲 Session 就当作可用（`8799-8804`） | 「可让出」是事实，「当作可用」是 Task 的判断 |
| `CR:9869-9905` `taskRuntimeRecoveryAuthority` | 37 | 比较意图修订号、来源、模型 id（`9887-9888`）与协议（`9890`），再回调 Task `modelRestoreAuthority` | 比较 Task 内部事实归 Task |
| `CR:9907-9918` `queueTaskRuntimeBinding` | 12 | 恢复绑定的历史写门（第 6 种写法，见 2.2.5） | 归写入器 |

11-09 的「审批恢复的等待门 Control 查得比 `Task.startRecovery` 少」已由 b22244fc、3789949c（#131）修掉：审批走 typed 等待（`TR:2062-2098`）。剩下的同类问题是 D3（排队消息那条路径）和上面这些双重准入。

#### 2.2.3 审批（155 行，17 个函数）

| 位置 | 行数 | 决定了什么 | 对应契约 |
|---|---|---|---|
| `CR:5408-5419` `startApprovalRecovery` | 12 | 恢复错误→`started / waiting / failed` 的映射 | 处置归 Task |
| `CR:5427-5457` `finishApprovalProjection` | 31 | 审批作业完成后，Control 改写入器字段、改健康，并在 Task 的作业回收途中回调 `task_runtime.settleModelIntent`（`5432`） | 写入器状态归写入器；意图收尾归 Task |
| `CR:5396-5406`、`5524-5533` | 21 | 何时把普通投影交给审批作业、何时冲刷 | 写入器 |
| `CR:5506-5522` `syncApprovalChanges` | 17 | `approval_syncing` 静默防重入（`5507`）；关闭时取恢复见证 token（`5512-5515`） | 删除；见证归写入器 |

#### 2.2.4 模型意图、绑定与 Metask（326 行，30 个函数）

| 位置 | 行数 | 决定了什么 | 对应契约 |
|---|---|---|---|
| `CR:5875-5927` `selectTaskModel` | 53 | 意图必须确认提交、写门用 `.retry_failed`（`5900`）、未知时借用审批的 unknown 槽（`5912`） | 严格度归 Task，执行归写入器 |
| `CR:8829-8876` `taskBindingPlan`、`installedModelAvailable`、`taskModelIntentAuthority` | 48 | 已装模型是否仍可用，含协议比较（`8853`） | 比较归 Task，Models 只给查找结果 |
| `CR:8893-8931` `prepareTaskBinding` | 39 | 续期还是重绑、续期结果 `deferred → TaskBusy`、失败时代 Task 记 `failMetaskCredentialUpdate`（`8917`） | 归 Task |
| `CR:11137-11213` `metaskGate`…`taskMetaskInput` | 77 | Account × Models 合成「Metask 现在能不能用」，并映射成 Task 的输入阻塞原因与恢复 epoch | 两个原始事实给 Task，映射归 Task |
| `CR:4620-4645` `recordCreateRejected` | 26 | 用 Metask 门判断拒绝的日志来源与级别 | 归 Task 的创建处置 |
| `CR:9012-9020` `validateNewTaskModelAdmission` | 9 | 新建 Task 的 Metask 准入 | 归 Task 创建 |

#### 2.2.5 历史写入（425 行，33 个函数）

- **状态在 Control 的 5 个字段里**（`CR:1527-1533`）：`approval_syncing`、`approval_history_dirty`、`approval_history_unknown`、`ordinary_history_unknown`、`pending_handoff`。脏标记在 11 处置位（例如 `setTaskPinned` `6409`、`setTaskProject` `6420` 由 Control 替 Task 判断「这算 durable 变化」）；28 处 `commitTaskStateNoFail()`、8 处 `commitTaskStateBestEffort()`。
- **写门的定义统一了，判定没有。** `Health.allowsWrite(healthy_only | retry_failed | after_readback)`（`src/product/task/persistence.zig:263-270`）已把 11-09 说的 3 套允许集收成一个函数的三个模式；但「现在能不能写」在 7 处各自拼条件：`CR:4729-4732`（交接）、`5145`（让出 Session）、`5220`（重绑）、`5525-5526`（审批冲刷）、`5899-5900`（模型意图）、`9909-9913`（恢复绑定，另加 `enabled`/`restore_failed`/写入器忙/队列满）、`9942-9945` + `10010-10026`（普通与 required）。
- **回读在主线程。** `requiredHistoryBlocked`（`CR:5380-5386`）与 `commitTaskHistory`（`10012`）在主线程同步 `resolveCommit`；存储一直失败时每次唤醒回读一次（11-10 审查留下的 P3）。普通写入未知后没有任何路径主动回读（W2）。Application 的 Store 也一样：`commitLocked` 有未决提交时当场 `resolvePending`（`src/app/history_store.zig:410`，关库重开），确认型提交遇到未知结果当场 `resolveLocked`（`:429-431`），并且和 `credential()`、`syncCredentials()` 共用一把 mutex。
- **另一半在 Task。** 审批作业槽同时跑审批 checkpoint、审批/恢复的历史确认、普通投影和 checkpoint 退休（`TR:1566-1579`），共用 8 个槽。

#### 2.2.6 创建（345 行，7 个函数）

| 位置 | 行数 | 决定了什么 | 对应契约 |
|---|---|---|---|
| `CR:4872-5031` `prepareTaskInWorkspaceInternal` | 160 | Skill 目录钉住与过期判断（`4895-4923`）；审批模式→权限 profile 与是否委托评审（`4942-4949`、`4973-4976`）；MCP 被拒时去掉 MCP 重开一次（`5011-5029`）；名额压力 | 判断归 Task（目录过期判断归 Skill，见 1.4.6） |
| `CR:4691-4725` `createTaskInWorkspaceInternal` | 35 | 记住默认审批模式（`4702-4719`） | 归 Task 集合 |
| `CR:5072-5142` `prepareScheduledAdmission` | 71 | 定时 occurrence 的创建、命名与开 Run 一次完成；以跨聚合编排为主 | 编排留 Control；其中 Task 的判断随 S7 搬 |

#### 2.2.7 Run 准备：MCP 与 Skill（180 行，11 个函数）

| 位置 | 行数 | 决定了什么 | 对应契约 |
|---|---|---|---|
| `CR:4318-4378` `prepareTaskMcp`、`settleTaskMcpRefusal` | 57 | Session 的 MCP 成员要不要换、被拒后等待/退回无 MCP/拒绝 Run（`4353-4377`） | Session 成员策略归 Task，MCP 只给 plan |
| `CR:4392-4423` `prepareTaskSkills` | 32 | 已是步进协议（Task 返回 `start/restart/poll/install/done`），是本方案协议的先例；只需改成 `prepare_skills` 需求 | 形式统一即可 |

#### 2.2.8 删除与会话（经回调）

- `CR:9665-9675` `releaseTaskRuntimeSession`：Task 在 `syncDeletions`/`releaseWorkspaceSessions` 遍历中回调 Control，Control 再调 `task_runtime.beginDetach`——Task→Control→Task，无守卫。
- `CR:9677-9711` `commitTaskRuntimeWithoutTask`：在 Task 的删除回调里执行跨 Workspace、历史、Skill 的一次提交。
- 删除本身的状态机已在 Task（`beginDeletion`，11-11 收尾批），`deleteTask`（`CR:6567-6598`）只剩编排。

### 2.3 Control 替其他聚合做决定的地方

逐处清单（file:line、行数、判断理由）在共享笔记 `product-owner-aggregate-inventory.md`；下表是汇总。「决策点」只算 Control 依据某聚合自己的事实替它选择转换、等/败/重试、校验或持久化 policy 的地方，纯委托、adapter 与真正跨聚合的检查不算。关键结论（`CR:12107-12121`、`mcp/view.zig:725` 对 `McpPage.tsx:1702`、`schedule/state.zig:1015-1024`、`CR:3954-3961`、`CR:9066-9070`、`9084`）已逐条重读源码核对。

| 聚合 | 决策点（处，约行数） | 最严重的一处 | 对应契约 |
|---|---|---|---|
| Workspace | 2，24 | 同一授权谓词 6 份拷贝（1.4.2） | 回答：`directoryManageable` |
| Skill | 7，135 | `syncInitialAutomaticCatalogsNoFail` `CR:3945-3992` 持有初始目录状态机并用 Task 裸 setter | Task 单元 + Skill 回答 `grantsFor`/`pinCatalog` |
| MCP | 9，236（其中无任何跨聚合理由的约 70） | `controlMcpReleaseInstallation` `CR:12107-12121` 读 raw state；错误分类表 3 份 | 失败的含义带类型（`McpRefusal`） |
| Schedule | 3，47 | `scheduledTaskDefinition` `CR:9228-9248`：合法性只在 Control 查，restore 更宽 | Store 一处校验 |
| Models | 6，58（另有 automation-only 108） | bound protocol 比较 4 份（`CR:8853`、`9069`、`9084`、`9890`） | 回答：`Expect.bound` 带 protocol |
| Attachment | 4，90 | `reference_inputs` 侧表与 `Forward.complete` 事后改写 staging 结果（`CR:2367-2409`、`2473-2495`） | 来源归 Attachment，有效性作谓词 |
| 权限评审 | 4，60 | 失败分类 `else => .unavailable` 与评审预算重复（`CR:6759-6812`） | Task 准备结果带类型 |
| Inbox | 4，31 | 直接写 `inbox.verified_task`（`CR:11502`） | Inbox 方法 |
| Office 组件 | 2，37 | 失败→日志来源分类（`CR:11456-11475`） | 组件自己 |
| 用户指令 | 1，4 | 项目文件资格（`CR:4437-4440`） | instructions 模块 |
| Update、草稿、Feedback | 0 | Update 两处读私有字段（`CR:11352`、`11358`） | 查询 |

合计约 42 处、720 行。共性问题有四个，迁移时统一处理：

1. **Control 直接读写聚合字段。** `workspace.records`（`CR:4771`）、`inbox.*`（`CR:4785-4795`、`11502`）、`updates.*`（`CR:11352`、`11358`）、`mcp.state.management`（`CR:12113`）、`custom_providers.metask_credentials`（`CR:11221`）；`src/product/control/file_readers.zig:279-305` 拿整个 `*Control` 再读 Models、Attachment、Task 内部。Zig 字段都是 pub，`PA:24` 的禁令今天只能靠正则执行，而 `file_readers.zig`、`media_source.zig`、`file_action.zig` 不在任何 guard 的扫描范围内。
2. **同一规则在 Control 里多份拷贝，拷贝之间已经分歧。** 例如同一个过渡态（Account 已就绪、Models 尚未 follow）：Task 输入说 `metask_authorization_required`（`CR:11208`），Schedule 说 `catalog_loading`（`CR:9062`），模型选择投影说 `catalog_unavailable`；`selectTaskModel` 不查 Metask 授权（`CR:5882-5892`），`scheduledTaskDefinition`、`validateNewTaskModelAdmission` 查。
3. **边界上的 `anyerror` 抹掉失败含义**，Control 只能按错误名重新分类：`McpManagementPort`、Schedule 触发路径、`startPermissionReview`、`resolveModel`。
4. **两处 guard 反向钉住了 Control 侧的实现**：`:2493` 要求 Control 出现 `workspace.facts(project.workspace_id)`；`:3601-3606` 要求 Control 保留两个 MCP 函数。

Control 自己的子系统（不是聚合）里也有放错位置的策略：预览媒体槽位状态机和 30 s / 15 s 字面量写在 `CR:2776-2832`、`2860-2902`，`src/product/control/file_preview.zig:741` 另有一份 30 s——随 §5 的文件拆分移进 `file_preview.zig`。文件动作、文件变更 diff、账号投影、执行 generation 都是 Control 自己的职责或只执行效果，没有替别人决定。

### 2.4 Task 回调 Control 的接口

`TR` 非测试代码里有 69 个函数指针字段（不论命名；早先按 `_fn` 结尾计的 67 个漏了 `:1372` `output_path_validator`、`:1502` `process_number_for_session`），另有 9 处以**参数**传入的回调（`:3260`、`:3392`、`:3789`、`:3801`、`:5733`、`:6242`、`:7073`、`:7818`、`:7835`）。按它们让 Control 做什么分四类：

| 类 | 个数 | 位置（`TR` 行） | 目标 |
|---|---|---|---|
| 叶子能力：执行器、notifier、凭据投影、时钟、Workspace 顺序、文件读取准备、脱敏、路径校验、进程号、不回到 Task 的跨聚合 effect（Schedule 清洗 `817`、删除后释放 MCP 引用与草稿 `1219`、附件 `271`/`820`、Account 401 上报 `1496`） | 39 字段 + 参数 `3260`、`7073`、`7818`、`7835` | `105`、`182-197`、`271`、`372-386`、`416-417`、`451`、`466-467`、`510`、`817`、`819-820`、`1157-1158`、`1180`、`1207`、`1219-1222`、`1372`、`1496`、`1502`、`2187`、`2192`、`3092`、`7118`、`7835` | 保留；进入 G3 的登记能力类型（混在事务结构里的叶子字段随所在结构拆分后登记）；参数 `3260`（输入资源结算，进 Attachment）改为 `settle` 返回的叶子 effect |
| 事实查询 | 9 字段 + 参数 | 字段 `493`、`1218`、`1355`、`1370`、`2059`、`2188`、`3081`、`3089`、`8298`；参数 `3392`、`3789`、`3801`、`5733`、`6242` | 字段改成 `TaskFacts` 按值给；参数形式的查询（Schedule 事实、附件是否还在、是否有在审的评审）同样并入事实 |
| 事务回调：进入 Control 执行跨聚合作业 | 20 字段 | 写历史：`348`（权限评审）、`1176`（checkpoint）、`1217`（删除收尾，含 Workspace 与 Skill）、`1279`（恢复绑定）、`2189`、`2191`（审批）、**`7117`（终态输出失败：整份提交，早先误归为叶子）**；开 Run / 恢复 / 续跑：`2058`、`3079`、`3080`、`3090`；恢复过滤（Agent、Skill、MCP）：`8296`；**回到 Task 可变函数**（13 条，含上面 `2058`、`3079`、`3080`、`3090`、`7117`）：`818`（→`redactProjectionsNoFail`）、`1198`、`1216`（→`beginDetach`）、`1275`（→`modelRestoreAuthority`）、`1281`（→`refreshModelRestoreCapabilities`）、`1282`、`2193`（→`retireCheckpoint`）、`2190`（→`settleModelIntent`） | 按 §1.2 的 (b) 改成需求、Task 内部动作或 `settle` 返回的叶子 effect |
| 决定 | 1 字段 | `3091` `rejection_reason_fn`：把错误→原因的决定交给 Control | 删除，映射进 Task 的 `dispose` |

`1275` 名义上是查询，但实现（`CR:9869-9905`）比较 Task 内部事实后回调 Task，按事务回调计。`7117` 在 `TR:7121-7148` 遍历 tasks 与 runs 的中途调用，经 `CR:8004` 做一次整份提交，再经 `syncHistoryCredentials` → `CR:10832` → `redactPreservedHistory` 回到 Task；S1 的写入器把「在回调里提交」统一改成「返回值报告 durable 变化、驱动之后合并提交」，这条随之消失。凭据释放（`818`）属于 Control 的安全代次职责（`PA:633`），保留职责、改形式，**顺序不变**：Task 报告「待退休的凭据」（仍在已知集合里），Control 先让 Schedule 准备释放、再清洗 Task 以外的投影，`settle` 回 Task 后 Task 清洗自己的投影并最后释放——与今天 `retireQuiescentCredentials`（`TR:5733-5743`）的「准备 → 清洗 → 释放」一致，只是不再在 Task 遍历途中回到 Task（§1.2 的 `retire_credential`）。

**G3 的基线为什么不是 30。** 上表非叶子的是 30（20 + 9 + 1）。§4.3 的 G3 按语法树检查「函数类型只能出现在登记过的能力类型里」，对今天的 `TR` 报出 55 处：46 个不在登记能力类型里的函数类型（含混在事务结构里的叶子字段，如 `ReleaseEffects` 的 3 个、`DeletionEffects` 的 4 个、`ApprovalEffects` 的 `operation_fn`/`publish_fn`、`TerminalOutputEffects` 的 `invalidate_event_fn`，以及 `Runtime` 自己的两个字段）加 9 处参数回调。随着事务字段被移走，剩下的叶子字段要么搬进登记的能力类型、要么把所在类型登记为能力，基线降到 0。早先文中的「40」是第一版按名字写的原型的数，作废。

### 2.5 11-09 发现逐条复核

| 11-09 发现 | 今天 | 证据 |
|---|---|---|
| Control 用可变指针深入 Task | **已修** | `find()` 0；`durable/runtime` 只剩测试接缝 `CR:5808-5838` |
| Control 决定 Task 事务：审批 ~340、恢复/重绑 ~330、模型意图 ~280、历史 ~250 行 | **仍在，换成回调与 setter**：审批 155、恢复 295、模型/绑定/Metask 326、历史 425（含后来加的消息交接 ~140） | §2.2 |
| 「能不能发送」规则在 Control（`startWaitingInput`） | **已修**：规则在 Task `TR:3205-3227`，投影与命令共用 authority | `CR` 无 `startWaitingInput`；但错误→原因与重试分类仍在 Control（2.2.1） |
| 持久化写门 3 套允许集 | **部分修**：定义收成 `allowsWrite` 三模式；判定仍散在 7 处，条件不同 | 2.2.5 |
| 审批恢复等待门 Control 查得比 `startRecovery` 少 | **已修**（#131）；排队消息路径仍有同类缺陷 D3 | 2.2.2 |
| Workspace 根路径校验 init/retry 与 reset 不一致 | **已修**（9bd06f38）：四条路径都经 `openAutomaticRoot`，只在 custom 模式比较 canonical 路径 | `WR:407-416`；init 的冲突检查推迟到历史恢复后（`WR:402-405`，`CR:1916`） |
| 模型选择器：Renderer 只列意图来源，Product 只要有 custom provider 就报可用 | **已修**：`taskModelSelectionAvailability` 按意图来源判断（`CR:8815-8826`），Host 与 Renderer 共用 `task-model-menu` fixture（`build.zig`、`scripts/task-model-selection.test.mjs`） | |
| 归档/删除、`/compact` 在 Renderer 可点而 Product 会拒 | **已修**：Product 投影动作阻塞原因 | `src/product/task/view.zig:234, 252-256, 578` |
| MCP `view.zig` 内嵌英文下一步句子 | **部分修，又出新冲突**：状态句已删；诊断仍是英文指引；Renderer 按旧句匹配换中文，旧句已不再输出，中文界面显示英文 | `mcp/view.zig:329-335, 710, 725`；`McpPage.tsx:1702` |
| Schedule Store 与恢复校验弱于 Control | **仍在** | `schedule/state.zig:1015-1024`、`persistence.zig:887-889` 只查非空与 UTF-8 |
| Models 来源可用性在 Control 里有 3 种判法 | **部分收敛，仍分叉**：Account × 目录只剩 `metaskGate` 一处；来源级仍有 4 处判断、模型级 8 处各自解释，「为什么不行」的说法不一致 | §2.3 共性问题 2 |
| Control 持有 Workspace 自动根目录状态机 | **已修**（9bd06f38） | `WR:387-518`、`WC:123-224` |
| Control 持有 MCP 安装策略 | **部分修**（0cd1140d 移走阶段推进与授权判定）；仍有筛查、release、replace 形状、operation id 在 Control，release 还改成了读 raw state | 1.4.4 |
| Control 持有 Schedule 定义校验 | **仍在，形态变了**：规范化函数移进 `state.zig:277-289`，但唯一调用者是 Control，上限也来自 Control 的 `Limits` | `CR:9228-9248` |
| Control 持有 Attachment staging | **staging 已迁出**（8456ba94）；之后又以 `reference_inputs` 侧表、`Forward.complete`、`file_readers.zig` 直读私有字段的形式回来 | 1.4.7 |
| 6 个没人调用的 Task 函数副本留在 Control | **已修** | `CR` 中已无 `requestRunTermination`、`checkpointMutationPending` 等，只在 `TR` |
| 凭据匹配器 3 份 | **已修**：统一到 `src/product/credential_match.zig` | |

### 2.6 现有守卫为什么拦不住

`scripts/architecture-boundaries.test.mjs` 里与 Product 归属有关的 6 条测试（`:13-96`、`:2960-3039` 等）都是「删掉的函数名或字段不许再出现」的正则。它们防的是原样恢复，不防同一决定换个写法。合成违规实测（`node` 脚本，附录 A；不改仓库）：

| 守卫（行） | 合成违规 | 拦住了吗 |
|---|---|---|
| binding 比较留在 Task（`:61-64`，禁 `installed.protocol\s*!=`） | `if (!(found.target.protocol == installed.protocol)) return false;` | 没有 |
| 删除由 Task 开始（`:87-90`，禁 `requestDeletion` 等名字） | 调 `beginDeletion` 后按 `.stop_failed` 由 Control 决定下一步 | 没有 |
| Skill 准备归 Task（`:74-77`） | Control 比较代次后调一个新 setter | 没有 |

而且这不只是假设：`CR:8853` `found.target.protocol == installed.protocol` 就是 Control 在比较 installed binding 的协议，守卫没拦住；`CR:9890` 同类。这条批评同样适用于本方案第一版的守卫原型：`guard-proto.mjs` 的 G2、G3、G5 也是按名字写的正则（G3 只看 `_fn` 结尾的字段，漏掉参数回调；G5 的 `installed.protocol` 换个变量名就过），复核指出后作废。§4.3 改为按语法树、类型来源与可达性检查（谁能持有什么类型、谁能调用到什么、结果类型由谁声明），并用「换个写法」的合成违规证明会拦。

## 3. 缺陷史

**口径。** 只用本地 git：`git log --no-merges` 碰过 `CR`、`src/product/task/`、`workspace/`、`mcp/`、`schedule/`、`models/`、`skill/`、`attachment*`、`CLT` 的提交共 945 个，其中 subject 以 `fix` 开头 405 个；排除 32 个（Office 组件资产 24、平台 2、CI/纯测试 2、配置数据 2、声明行为不变 2），保留 373 个。每个提交按「谁的决定错了」归一个领域、一个根因：A 决定在 Control 而事实在聚合（或两边分着做一个决定）；B 两处用不同事实或规则判断同一件事；C 等待没有自己的唤醒；D 回调或同步循环里的重入/顺序；E 错误或原因映射；F 持久化结果处理（未知、忙、回读、required 与 best-effort）；G 聚合内部缺陷；H 其他（资源、生命周期、性能）。A–F 算边界类。逐提交表（hash、日期、PR、类型、落点、一句话）在共享笔记 `product-owner-defect-history.md`。分类是单人判断，没有正文的提交（283 个）靠 diff 里新增的测试名和注释判断，B/E/G 之间个别可商榷。独立复核抽查 8 个提交，6 个归类合理；另 2 个：a0fdb35b 主要改的是 Renderer（不在本表关心的 Control/Task 边界上），66166a0b 更接近 D 或 F。两者都不改变各领域的排序。

**总量。** 373 个里 203 个是边界类，其中 115 个改到了 Control（只改 Control 25、Control 与聚合一起 90）。Task 相关的领域（输入、恢复、审批、模型、历史、终态、删除、权限评审）合计边界类 99 个，65 个改到 Control。MCP、Models、Schedule 的边界类有一半以上修在聚合内部，所以 Control 归位能消掉的主要是 Task 这一侧。

| 领域 | 边界类 A–F | 其中结构性 A–D | 11-11 之后 A–F（去掉 12-03..05 的日志分类批） | 最近一次 A–F | 形态 |
|---|---|---|---|---|---|
| 终态与事件排空 | **25** | 17 | 10（9） | **12-09** | 「什么是合法的终态事实」三层各判：Agent/投影接受、历史校验拒绝，此后**每个 Task 的每次历史提交都失败**（02808b5b 11-24、f924fb1a 12-09，更早 0883940b、4372b5ca）；终态发布与 Session 事件队列的先后（735931fa、50b82f09、d4d2c58d、2baa28f8）；关停 join 等终态、终态等 join 线程排空（2bc566e9） |
| 模型意图/绑定/Metask | 18 | 15 | 10（10） | 11-28 | 同一件事不同地方用不同事实判断（5d40eb70、58581982、470f6294、606fda1a）；登出按下一轮意图而不是 Run 实际模型挑要停的 Run（ed821262）。5d40eb70 收成「one plan」后安静，但 `execution_binding.zig` 11-29 后也只改了 22 行 |
| 历史持久化 | 15 | 1 | 4（3） | **12-11** | F 为主（12 个）：未知结果、回读、required 与投影的顺序（801271ef、4bb1a97b）；12-11 的两个是 blob 清理与编号复用 |
| 恢复与重绑 | 14 | 6 | 7（2） | 12-04 | 投影与准入对 Session 槽的判断不同（c820d963、6516d709）；恢复中断在历史接纳前发布（8b927271） |
| 审批 | 10 | 5 | 2（2） | **12-09** | 12 月仍有结构性修复：d05d3547（实时选择与 Run 返回竞争）、47cfd5d2（从旧 checkpoint 恢复时保留了未覆盖的 profile 变更授予的授权）；7ca30f39（Control 在 Task 对账之后才消费审批完成，恢复要多等一次唤醒）。10 个里 8 个改到 Control |
| 输入准入 | 10 | 4 | 8（5） | 12-04（日志批）/ 11-22 | 结构性的最后一次是 bb5b7587（11-22）；之后只有原因映射与日志级别。D3、W2 是没被修过的两处 |
| 权限评审 | 6 | 2 | 2（0） | 12-04（日志批） | 范围外的 `src/product/permission/` 另有 16 个 fix |
| 删除 | 1 | 0 | 0 | 10-09 | 删除本身少有缺陷，但作为场景出现在别的领域（f4dc3f05、801271ef、4bb1a97b、e01561f2） |
| MCP | 24 | 17 | 9（7） | 12-10 | 15 个只修在 MCP 内（重连/丢失规则）；与 Control 有关的 5 个，最近 00bd8305（12-10，Run 准入用「新 Task 可得集合」覆盖了空闲 Task 的 Session 选择） |
| Models（非 Task） | 22 | 7 | 13（13） | 12-11 | F 13 个在 Models 内；A 4 个是 Metask 来源身份挂错 owner（11-25..28） |
| Schedule | 17 | 6 | 6（3） | 12-05（日志批）/ 11-26 | 6c357eb7（11-26，「Control 对每个绑定回答一个问题，Schedule 只在到期时行动」）之后只剩日志与存储格式；`schedule/` 之后仍改了 1,309 行，安静是真的 |
| Skill | 11 | 6 | 4（4） | 12-08 | 12-08 的 e449dcb4（A）、ddab0a0b（C）在 readers 新代码上 |
| 投影与凭据清洗 | 14 | 13 | 7（6） | 11-26 | Control 的投影从 Task 的租约「学到」哪些值是密钥，而不是从 Models/Account（4–5 个 A；复核认为 66166a0b 更接近 D 或 F），11-26 后改为由 owner 提供 |
| Attachment | 4 | 3 | 3 | 11-27 | |
| Workspace | 2 | 0 | 1（0） | 12-04（日志批） | `workspace/` 11-12 后只改了 435 行，安静一半是改得少 |

**跨领域的同一规则：「Session 正在关闭」至少 5 处各自判断。** 32bee41e（删除，10-09）、becf1e80（Session 压力把没有活 Session 的 Task 也算进去，10-27）、b22244fc / 3789949c（审批恢复，11-09/11-10）、91a0cdbc（输入重试，11-12）、f4dc3f05（审批历史作业，11-24）——每次修复只教会一个调用方等待。关闭状态归 Task，今天 Task 暴露 `pendingSessionCloseTask`、`sessionReleaseFailureTaskId`、`inputRetryBlockedByClose`、`sessionClosePending` 等多个查询，调用方（多在 Control）各自推导「能不能进行」。

**与 #526 归类的核对。** #526 方案的 15 个提交全部在表内，类型都保留；按「谁的决定错了」重新分领域后，那 11 个边界类分到输入 7、审批 2、恢复 1（ccf16a37）、终态 1（e01561f2）。有一处不一致：5d40eb70 提交说明写明投影与准入用不同事实判断 Session 是否仍服务该模型，在模型领域是 B，不是「非边界」。另补一个 #526 没列的：a5a4c56d（11-12，Control 的 `taskMetaskInputBlocker` 把 Metask 目录加载中当失败，E）。

**由此定的先后：**

1. **历史写入器（S1）与终态合法性（S2）先动。** 两者 12 月都还在出事；而且这两类缺陷的后果最重——一个非法终态或一个未知写入，会让**所有** Task 的后续历史提交失败或停住。S2 原计划没有，是缺陷史加出来的。
2. **协议与输入（S3）、恢复（S4）紧随。** 输入领域结构性缺陷已经安静（11-22 之后没有 A–D），但仍有两处实测未修（D3、W2），且恢复领域与「Session 正在关闭」规则横跨删除、恢复、审批、输入四个领域，S4 把它收成 Task 回答的一个问题。
3. **审批（S5）在第 8 步之后尽早做**：12 月仍在复发，8/10 改到 Control。
4. **模型（S6）可以靠后**：结构性缺陷最多，但 5d40eb70 之后已安静两周；它的价值主要是消掉 Control 里剩下的比较与 guard 绕过（`CR:8853`）。
5. **MCP 对 Control 归位的收益有限**（大多是 MCP 内部缺陷），S11 的优先级由那个现存的界面缺陷决定，不由数量决定。

## 4. 迁移计划

### 4.1 总览

内容仍按 S0–S14 编号（每个编号是一块内容，下文和前文都用它指称），落地合成 **7 个 PR**（PR 1、PR 2a、PR 2b、PR 3–PR 6）依次合并，另有 S9 单列、按条件触发。每个 PR 能单独合并、单独回退。

| PR | 内容单元 | 主题 | 并入的缺陷 | 时机与依赖 | 新建或搬入的模块（§5） | 规模（改写 + 纯搬动） |
|---|---|---|---|---|---|---|
| **PR 1** | S0 + S1 + S2 | 守卫框架与特征测试；历史写入器；终态事实单一合法性规则 | **W2**；11-10 遗留的主线程每次唤醒回读；终态 B 类复发（02808b5b、f924fb1a 形态） | 可以开工：#530 的两步小修已合并（#535、#536，main `e949cb88`）；S0 的棘轮基线在审批第 8 步合并后取（否则第 8 步在自己的 PR 里把常量加一） | `control/history_writer.zig`、`task/terminal.zig`、`task/events.zig`；改 `src/app/history_store.zig`（拆锁、不当场回读）、`src/app/platform.zig`（回读计时器 id） | 约 2,700 + 1,200 |
| **PR 2a** | S3 | 协议与输入推进：协议类型、驱动、`TaskFacts`、`dispose`、`wakeOf`；输入推进与 Run 准入（`gather_run_resources`）；去掉输入队列回调与两处 `@panic` | **D3**；D1、D2、D4、D5、D6 的结构性根源 | PR 1 合并后；三条登记的例外进棘轮：Schedule 启动路径、第 8 步的 `yield`（PR 5 清零），过渡需求 `restore_legacy`（PR 2b 清零） | `task/protocol.zig`、`task/input_queue.zig`、`task/run_admission.zig`、`task/projection.zig`、`control/task_driver.zig` | 约 3,000 + 2,600 |
| **PR 2b** | S4 | 恢复与重绑：单一准入；`gather_restore_inputs`；空闲 Session 让出回到 Task；「Session 正在关闭」收成一个回答；恢复类事务按 `PA:845-860`（含回读权限） | 「Session 正在关闭」5 处各判；恢复准入两处各判（`CR:5216-5225`、`CR:5288-5321`） | PR 2a 合并后；删除 `restore_legacy` | `task/recovery_runtime.zig` | 约 1,200 + 1,300 |
| **PR 3** | S5 + S6 | 审批；模型意图、绑定与 Metask | Models 四处 protocol 比较（含 guard 被绕过的 `CR:8853`） | PR 2b 合并、且审批第 8 步合并后 | `task/approval.zig`、`task/model_binding.zig`、`task/permission.zig`、`control/lifecycle.zig`、`control/snapshot.zig`、`models/view.zig` | 约 2,200 + 3,500 |
| **PR 4** | S7 + S8 | 创建；删除、会话与凭据释放 | Skill 三份 grant/revision 规则；三条无守卫的 Task→Control→Task 链 | PR 2a 合并后（逻辑上只依赖 2a；为免同时改 `CR`、`TR`，排在 PR 3 之后） | `task/create.zig`、`task/session.zig`、`task/deletion.zig`（扩充）、`task/checkpoint.zig`、`control/credentials.zig` | 约 1,700 + 1,500 |
| **PR 5** | S10 + S11 | Schedule；MCP | Schedule restore 校验弱于 Control；中文界面显示英文 MCP 诊断；`renameMcpServer` 漏凭据筛查 | PR 3 合并后（S10 要用 S6 的 Models 事实）；#527 已合并，S11 的前置条件已满足，wire 改动按 `frontend/src/contracts/`、`services/` 新目录 | `control/schedule_bridge.zig`、`control/coordinator_ports.zig` | 约 1,600 + 700 |
| **PR 6** | S12 + S13 + S14 | Skill 初始目录与 Attachment 来源；小 owner 收口；收尾 | 评审「参数含凭据」与「不可用」分不开 | PR 4 合并后（S12 用 PR 2a 的协议，S13 无依赖） | `control/files.zig`、`control/limits.zig`，以及前 6 个 PR 搬完后的残余 | 约 1,200 + 2,000 |
| S9（单列） | S9 | 增量历史提交（触发式，§1.5） | #530 剩余的 O(全部历史) 编码与校验 | PR 4 合并（Task 的 durable 写入都已收进各模块访问器），且 #530 的重新评估条件成立 | — | 约 1,000 |

**第一阶段 = PR 1（外部评审建议，确认一致）。** 评审建议第一阶段做：守卫与特征测试、历史写入器（保留 #535、#536 的优化）、W2 加上分清回读权限、终态合法性。这正是 PR 1 的 S0 + S1 + S2：#535、#536 的并入方式见 S1；回读权限按 §1.5 的表分开，W2 只修普通写入这一类；终态合法性是 S2。#530 的两步（#535、#536）已在 main `e949cb88` 上，PR 1 的前置条件满足，可以开工；它的行号要以开工时的 main 重新定位（本文行号基线是 `9ec33f29`；到 `e949cb88`，`CR` 多了约 390 行，大部分是 #535 的测试，生产代码在排空与提交函数一带有偏移，`history_store.zig` 在 `:415` 一带多了 6 行）。

**PR 2a 与 PR 2b 的接口（用户已定「拆成两个」）。** 2a 落地协议、驱动和输入单元，恢复/重绑状态机原样不动；2b 把恢复单元接上协议。两者之间只隔一条登记过的过渡需求 `restore_legacy`，删除条件是 PR 2b 合并。

| | PR 2a 合并后（过渡形态） | PR 2b 合并后 |
|---|---|---|
| 排队消息或续跑需要恢复会话 | 输入单元的 `step` 返回需求 `restore_legacy{task_id, binding_epoch}`。执行表调今天 `restoreWaitingInput`（`CR:7071`）用的同一个入口 `admitUserTaskConversationRestore`，结果只做一次映射交回：成功 → `restore_started`，失败 → `restore_refused{err, blocking_task_id}`。错误原样作为事实交回，不再在 Control 里经 `sendInputRejection` 翻成消息失败原因；等还是败由 Task 的 `dispose` 决定 | 输入单元在 Task 内部把恢复请求交给恢复单元；恢复单元的 `step` 返回 `gather_restore_inputs`，`startRecovery` 在 Task 的 `settle` 里；空闲 Session 的让出在 Task 集合内完成（不再经 Control 调 `releaseIdleSession`）。`restore_legacy` 删除 |
| 审批恢复、用户显式恢复、模型重绑 | 入口不变：审批的 `start_fn` 适配器（`TR:2058`）、`admitTaskConversationRestore`（`CR:5301`）、`beginTaskModelRebind`（`CR:5214`），以及 `RecoveryEffects`、`RestoreCapabilityEffects` 回调 | 三处都进单一准入 `evaluateRecoveryAdmission`；审批的 `start_fn` 适配器改指向单一准入，作为过渡留到 PR 3（S5 删审批回调） |
| 「Session 正在关闭」 | 5 处各判不动；输入单元从 `TaskFacts` 读到的，是今天 `inputRetryBlockedByClose` 等推导出的同一结论 | `sessionState(task)` 一处回答，5 处都改用它，由 `dispose` 决定各自等还是败 |
| D3 | 已修：MCP 应用中的事实在 `TaskFacts.runtime_admission` 里，输入单元在返回 `restore_legacy` 之前就决定等待，不经过恢复路径 | 不变 |
| 回读权限（P1-1） | 恢复绑定的采纳事务仍从今天的调用点进写入器；类别在 PR 1（S1）已按 §1.5 的表分好：未知冻结，只由「恢复历史」排回读 | 类别改由恢复单元的需求 `persist{confirmed}` 带出（事务类别 `restore_adoption`），写入器的规则不变；按 `PA:845-860` 的事务顺序补特征测试 |
| 守卫 | `restore_legacy` 是 G4（执行表可达性）与 G1（Port 上的非命令调用）里登记的一条例外；恢复回调（`RecoveryEffects` 等）仍计在 G3 的数里 | 这条例外和恢复回调从棘轮里减掉（§4.3 阶段表） |

**`restore_legacy` 在 2a 里不会重入。** 它复用的入口今天就是排队消息的恢复路径，`CR` 用例 `"queued input recovery does not run global lifecycle reconciliation"`（`CR:12960`）钉住它不跑全局协调；万一误入 `drive`，驱动入口的绊线（§1.2）会 panic。2a 把这个用例改成经驱动执行同一场景（S3「要改写法的测试」），断言不变。

**每个 PR 单独能合、单独能退：**

- **只合 2a：** 恢复路径的代码不改，只是调用方从输入队列回调 `restore_fn` 换成需求 `restore_legacy`。特征测试表 (b)（恢复：每个 `RestoreRefusal` × 调用方）必须原样通过；表 (a) 只在 D3 和 PR 正文列出的行上有差异。
- **再合 2b：** 表 (b) 只在 PR 正文列出的行上有差异（预期是「Session 正在关闭」各处结论统一后的个别行），表 (a) 不变。
- **回退 2b：** 回到 2a 的状态，`restore_legacy` 和它的棘轮例外随回退提交一起回来，2a 的协议、驱动、输入单元不受影响。
- **回退 2a：** 要先回退 2b（2b 的恢复单元建在 2a 的协议上）；之后已合并的 PR 按相反顺序先退，这是回退的正常顺序。
- **依赖：** PR 3 依赖 2b（审批恢复复用单一准入）；PR 4 逻辑上只依赖 2a（创建、删除不经恢复准入），为免同时改 `CR`、`TR` 排在 PR 3 之后。

**PR 内分提交。** 每个 PR 按下列顺序分提交，每个提交单独能读、能编译、测试能通过：

1. **特征测试**：把这个 PR 要改的处置、准入、写门的今天的行为钉成表（S0 的两张表在 PR 1，其余 PR 各补自己那部分）；
2. **纯搬动**：把这个 PR 负责的代码原样搬进新模块，不改逻辑，以 `git diff --color-moved` 证明；
3. **结构改动**：协议、需求、事实、写入器等；特征测试表此时必须不变；
4. **（如有）有意的行为变化**：单独一个提交，特征测试表的差异逐条对应 PR 正文里「有意改变的行为」。

一个 PR 里有多个内容单元时，每个单元各走一遍 1–4（例如 PR 3 是 S5 的四个提交、再 S6 的四个提交），评审可以按单元、按提交分开读。

**顺序与理由：**

1. **PR 1 先行（第一阶段）。** 守卫与特征测试是之后每个 PR「行为不变」的证明工具；历史写入器与终态合法性是缺陷史（§3）里 12 月还在复发、一出事就拖垮所有 Task 历史提交的两类；输入、审批、模型意图、恢复都要「确认提交」与「历史阻塞」，写入器的 owner 先定下来，PR 2a 起的单元才有地方交需求。PR 1 排在 #530 两步小修之后，把它们的语义原样收进写入器。
2. **PR 2a、PR 2b 是核心。** 协议、驱动、事实结构在 PR 2a 定型；PR 2b 把恢复单元接上并删掉过渡需求；PR 3、PR 4 只是把更多单元接上。输入领域的两处实测缺陷在 PR 1（W2）与 PR 2a（D3）。2a、2b 之间的接口见上文。
3. **PR 3 等审批第 8 步。** 审批恢复复用 PR 2b 的单一准入；同文件、同区域，第 8 步先合，合并后尽早做——审批 12 月仍在复发。模型（S6）虽是结构性缺陷最多的领域、11-28 后已安静，和审批同属「Task 与 Session/Models 的交接」，放在一起评审成本最低。
4. **PR 4 在 PR 3 之后。** 两者没有逻辑依赖，顺序只为避免同时改 `CR`、`TR`。
5. **PR 5、PR 6 是其他聚合与收尾。** PR 5 需要 S6 的 Models 事实；PR 6 只剩搬完以后真正的残余、`PA` 定稿与守卫收尾。
6. **S9 按条件触发。** 它要求 PR 2a–PR 4 已把 Task 的 durable 写入收进各模块的访问器，否则「报出改了哪些记录」又成了手工标记；还要等 #530 给的条件。条件未到就不做，PR 5、PR 6 不依赖它。

### 4.2 每个 PR 的内容与行为证明

通用安全网（每个 PR 都跑）：`test-product-control`（`CR` 内 318 个测试）、`test-product-task-runtime`（`TR` 内 59 个）、`test-lifecycle`（含 `CLT` 201 个与 `tests/integration/lifecycle/metask_credential_test.zig`）、`tests/product/history_schema_test.zig`（62 个）、`node --test scripts/architecture-boundaries.test.mjs` 与 S0 新增的 `scripts/product-ownership.test.mjs`；涉及 Renderer 可见状态的 PR 再跑相关 Node 套件（`composer-submission`、`task-panel`、`task-model-selection`、`task-approval-mode`、`scheduled-tasks`、`mcp-page`）。这些测试几乎都经公开命令（`sendInput`、`syncLifecycle`、`selectTaskModel`、`testSendInput`）驱动——`CLT` 里 44 个用例调 `syncLifecycle`、18 个用 `testSendInput`，只有个位数直接碰要删除的内部函数（下文逐单元列出），所以结构改动不会让安全网跟着改写。

**每个 PR 的通用验收（G8，Control 不变胖）。** 每个 PR 的 CI 跑 `scripts/product-ownership.test.mjs` 与 Zig 侧的编译期守卫测试；验收条件：(1) G8 三个棘轮都不上升，且按该 PR 在 §4.1 表里认领的内容下降到约定值；(2) Control 新增的字段全部登记类别，没有「聚合状态」「聚合策略」类；(3) 新增或改动的命令入口符合薄入口形状；(4) 其他 owner 回调入口的例外数不上升。PR 正文附一张表：Control 字段按类别的数、Port 方法按类别的数、Task 回调数、G5 违规行数、Control 生产代码行数，各列合并前后两个值。

#### PR 1：守卫框架、历史写入器、终态合法性（S0 + S1 + S2）

- **时机：** 已满足——#530 的两步小修已合并（#535、#536）。S0 的棘轮基线在审批第 8 步合并后再取（把第 8 步新增的 `yield` 回调计入）；若 PR 1 先合，第 8 步要在自己的 PR 里把棘轮常量加一并注明由 PR 5 收回。
- **提交：** S0（特征测试与守卫，本身就是「特征测试」提交）→ S1（特征测试：写门与未知结果处理的表 → 纯搬动：写入器相关函数与字段搬进 `control/history_writer.zig` → 结构改动：写入器、审批三个历史回调改接写入器、Store 拆锁与不当场回读、回读计时器 → 有意行为变化：W2、后台回读与退避）→ S2（特征测试：终态边界值在各层的结论 → 纯搬动：事件应用与终态记录搬进 `task/events.zig` → 结构改动：`task/terminal.zig` 与共用校验、视图规则 → 有意行为变化：接纳时归一）。

##### S0 守卫框架与特征测试

- **内容：** 新建 `scripts/product-ownership.test.mjs`，按 §4.3 实现 G1、G3–G7：语法树检查（G3、G4 的可达性、G5 的 facade 访问）用 Zig 的 `std.zig.Ast` 写成检查程序，编译期检查（G1、G6、G7）写成返回违规列表的 comptime 函数；每条都配「换个写法」的合成违规与合规样例；棘轮常量取今天的值（G1 207 种 Task 方法、G3 55 处、G5 约 29 行、G6 79 个字段，均按 main `e949cb88` 复数），超过即失败；G8 的分类棘轮与命令入口形状规则同时落地。`CR` 增加两张特征测试表：(a) 输入准入：每个准入错误 × 单元种类 → 今天的结果（等哪个原因 / 败哪个原因），来源是 `CR:160-192`、`7081-7095`、`7071-7079`；(b) 恢复：每个 `RestoreRefusal` 事实 × 调用方（排队消息、审批、用户显式恢复）→ 今天的结果。
- **行为：** 不变（只加测试）。
- **证明：** 新测试在 `9ec33f29` 上通过；合成违规全部被拒；把 `CR:8853` 原样喂给 G5 被拒（证明能拦住今天就存在的绕过）。

##### S1 历史写入器（并入 W2）

- **内容：** `control/history_writer.zig` 拥有健康、脏标记、唯一未知 token、在途后台作业（单槽，跑在审批 lane 上，`PA:579` 的「同一审批 Job」）、消息交接事务；对外两种请求：普通投影（合并、择时）与确认提交（排队、先于投影）；一个 `writeGate(kind)` 取代 7 处判定；结果未知时自动排后台回读，回读未知按 1 s 起倍增、封顶 60 s 退避；主线程不再 `resolveCommit`。Task 的审批作业槽只留 checkpoint 与退休，历史作业改由写入器发起。`setTaskPinned`、`setTaskProject` 等不再由 Control 置脏标记，改由 Task 的返回值报告「有没有」durable 变化（S1 只到这一步；报出「改了哪些」是 S9）。#530 两步小修的语义（一轮排空只提交一次、凭据只扫一遍）原样收进写入器。 **先把审批的三个历史回调接到写入器**：`ApprovalEffects` 的 `capture_history_fn`、`projection_finished_fn`、`history_health_fn`（`TR:2189-2191`）今天落在 Control 的零散字段上，S1 让它们改走写入器的接口（回调本身留到 S5 删除），否则写入器收不拢审批那一半。**Application Store 同时改**（§1.5「Application Store 要一起改」）：`commitLocked` 不再当场回读、确认提交不再当场 `resolveLocked`，凭据集合与数据库连接拆成两把锁。**回读计时器**：`src/app/platform.zig` 新增 `history_readback_timer_id`，写入器经端口请求、Application 执行，到点调 Control 的 `onHistoryReadbackTimer`。 **回读权限按 §1.5 的表分开**：普通写入与 required、消息交接的未知由写入器自动后台回读；模型意图、审批切换、恢复绑定三类采纳事务的未知照 `PA:102`、`PA:852` 冻结，只由「恢复历史」命令（`recoverTaskHistory`）排回读，回读仍未知就保持冻结。
- **#535、#536 怎样并进写入器（第一阶段要保留这两项优化）：** #535 加在 Control 上的 `event_history_pending` 与 `commitDrainedEventHistory`（main `e949cb88` 的 `CR:1547` 与排空函数）成为写入器的「本轮排空」合并规则：排空中每跨过一个 durable 边界只记一次脏，排空函数返回前（终态收尾之前）写入器提交一次；遍内出错时先提交已应用的事件再请求终止——语义一字不改，只是状态从 Control 的字段搬进写入器。`applyEventUncommitted` 保留，它正是「Task 报告 durable 变化、写入器择时提交」的样子。#535 的 `slow_history_commits` 与 `noteHistoryCommitDuration` 搬进写入器，由写入器给自己的每次整份提交计时（行数取 Store 回报的 `candidate.rows`）。#536 已经去掉 Control 侧的整份凭据扫描、由 Store 拒收并把来源记为 `internal`：写入器保持只靠 Store 那一遍，Store 拆锁时这一遍留在库锁内。#535 的排空用例（`TestEventQueue` 驱动真实 `drainAgentEvents` 的那组）与 #536 的 Store 用例原样进入安全网。
- **并入：** W2（`526-…plan.md` §2.3 的场景）；11-10 审查留下的 P3（存储一直失败时每次唤醒主线程回读一次）。
- **安全网：** `CR` 的 `"ordinary unknown retains original token and backfills newer memory only after confirmation"`、`"pending Task deletion reads back an earlier ordinary history write"`、`"Task model selection unknown commit resolves the original candidate before admitting another intent"`；`CLT` 的 `"interactive Product Task remains accepted when history commit outcome is unknown"`（`:7079`）、`"Task model selection save failure preserves installed execution and unknown blocks new admission"`（`:8191`）、`"recovery binding confirmation retains candidates and never writes on the main thread"`（`:11915`）、`"approval metadata outcomes retain both checkpoints until canonical readback decides"`（`:12501`）；Schedule 的历史等待用例；11-10 的删除 livelock 用例。；`TR` 的审批作业用例 `"approval recovery waits for the observed blocker before admitting one attempt"`（`:14005`）、`"approval intent CAS, no-op, delegation commit and history authority stay distinct"`（`:14458`）、`"Task approval history grows without replacing the oldest decision"`（`:15734`）；`test-app-history` 的 Store 用例（含 `"newly learned credential…"`、`"retains more than 128 credentials…"`），外加 §1.5 列的两条新用例。
- **要改写法的测试：** 直接读写写入器字段的 `CR` 测试 10 个（`approval_history_dirty` 4、`ordinary_history_unknown` 4、`approval_history_unknown` 2）、`CLT` 2 个，改用写入器的测试接口，断言不变。 #535 测试里直接看 `event_history_pending` 的地方改看写入器的测试接口。
- **有意改变的行为：**
  1. W2：**普通写入**未知后，排队消息在后台回读完成后自行继续，不再依赖别的命令碰巧写一次历史。新增用例：526 §2.3 的场景，断言普通唤醒即可继续。采纳类事务的未知不在此列：照合同仍等显式恢复（特征测试钉住）。
  2. required 提交、Schedule 预检、删除遇到未知结果时，不再在主线程同步回读，而是等后台回读完成的唤醒——多等一次唤醒（毫秒级）。
  3. 存储持续失败时回读按退避，不再每次唤醒一次。
- **不做的：** 不隔离单条非法记录（原 Q6 的做法）。复核指出照原写法会弄坏磁盘数据：下游按 Task 使用「已提交」结果（恢复绑定成功后退休旧 checkpoint，`TR:9440`、`9711`；删除成功后物理删 blob，`TR:6408-6416`；交接的 `header_scope`；`settleModelIntent`），被隔离的 Task 保留旧行而整体报「已提交」，会留下指向已删 checkpoint 的行或「Task 在、blob 已删」；外键是 `DEFERRABLE INITIALLY DEFERRED`（`0001_task_history.sql:108`、`0012` 的 `project_id`），冻结的行若引用同一次提交里删掉的 Workspace，整个事务又会失败；Repository 按整份候选 diff、缺的行会被 DELETE，Store 对整份候选做凭据检查（`history_store.zig:416-419`），`validate(state)` 失败时 `entity_id = 0`，`validateCandidate` 只报第一个出错的 Task。隔离要另出设计（§7 Q6）；PR 1 里由 S2 从源头堵住已知的两种形态。
- **守卫收紧：** G6 去掉 7 个写入器字段（5 个原有的，加 #535 的 `event_history_pending`、`slow_history_commits`），Control 字段从 79 变为 73（去掉 7 个，加 1 个写入器组件）；新增「只有 `history_writer.zig` 调 `task_persistence.commit*`/`resolveCommit`」；G8（Control 不变胖）的三个棘轮在本 PR 落地。

##### S2 终态事实的单一合法性规则

- **问题：** 「一个 Run 终态事实是否合法」今天由三层各自判断：Agent 适配层与 Task 接纳、历史校验（`validateCandidate` → `validateTask`，例如 `src/product/task/persistence.zig:4333` 的环境故障检查、`:4690` 的终态阶段检查）、Renderer 解码器。前者放行、后两者拒绝时，非法记录进入内存，之后每次历史提交失败、快照被 Renderer 拒收。这一形态已出现 4 次（0883940b、4372b5ca、02808b5b、f924fb1a），每次都只在出事的那一层补一条规则。
- **内容：** 把 Run 记录（终态阶段与结果、环境故障的 tool/code 边界、诊断文本的字节与 UTF-8 边界、模型错误附属值）的合法性写成 Task 拥有的一组纯函数（`task/terminal.zig`），`persistence.zig` 的 wire 校验调用同一组函数而不是各写一份。**接纳时只能归一，不能拒绝**：`PA:689` 规定终态由 Product 在预留记录中 no-fail、write-once 提交，所以 Task 接纳 Agent 终态时，用同一组函数把越界的部分归一成合法值（例如没有 tool/code 的环境故障按「没有观察到环境故障」处理，与 f924fb1a 在 Agent 侧的做法一致；按字节截断的诊断回退到完整 UTF-8 字符边界，与 02808b5b 一致），绝不让非法值进入 durable 状态。**视图规则一起对齐**：f924fb1a 还有一半在 `src/product/task/view.zig`（处理建议跟着被隐藏的故障走），Run 合法性函数覆盖不到；S2 把「建议只跟随已显示的故障」写成同一模块里的规则，并加用例。Control 的合同 fixture 生成（`writeViewFixture`/`writeAggregateFixture`）加入终态边界样例，Renderer 的解码测试用同一份 fixture，三层的规则由测试绑在一起。
- **安全网：** `src/product/task/persistence.zig` 54 个用例（含 `:7270-7316` 的环境故障边界）、`history_schema_test.zig`、`CR` 终态与模型错误组、`CLT` 终态与事件排空组、Node 合同解码测试（`app-contract.test.mjs` 等）。
- **要改写法的测试：** 无；新增「同一组边界值在 Agent 归一、Task 接纳、历史校验、Renderer 解码四处结论一致」的表测试。
- **有意改变的行为：** 有，且会改已保存和已显示的结果，逐条列在 PR 正文：(1) 越界的终态值在接纳时归一，归一后的值写入历史、显示给用户（例如环境故障消失、Run 以 Agent 报告的其余终态显示）；(2) 处理建议只跟随已显示的故障。今天这两类值的结局是整库提交失败、快照被 Renderer 拒收，所以对用户是改善，但不是「无变化」。已在历史里的旧记录不改写：它们今天能进历史，说明本来就合法。
- **与 #530 的关系：** 不碰提交节奏，只碰合法性规则，可与 #530 并行。

#### PR 2a：协议与输入推进（S3）

- **时机：** PR 1 合并后。登记三条例外进棘轮：Schedule 启动路径（`scheduleTaskLaunch` → `prepareScheduledAdmission`）与审批第 8 步的 `yield` 进「其他 owner 回调只登记」规则，PR 5（S10）清零；过渡需求 `restore_legacy` 进 G4、G1，PR 2b 清零（接口见 §4.1）。
- **提交：** 特征测试表 (a)、(b) 已在 PR 1 → 纯搬动：`input_queue.zig`、`run_admission.zig`、`projection.zig` → 结构改动：协议、驱动、`TaskFacts`、`dispose`、`wakeOf`、`restore_legacy` → 有意行为变化：D3，按 Q1。
- **单独合并的证明：** 表 (b) 原样通过（恢复路径只换了调用方）；表 (a) 只在 D3 与 PR 正文列出的行上有差异。

##### S3 协议与输入推进（并入 D3）

- **内容：** §1.2 的类型与驱动落地，先接 `input`、`continuation` 两个单元，按 §1.2 的 (b) 划界。`TR:2830-3943` 的消息接收、等待列表、续跑、重试移到 `task/input_queue.zig`（先提交纯搬动，再提交改动）。删除 `WaitingInputEffects`、`InputQueueEffects`（`restore_fn`、`run_fn`、`continue_fn`、`check_workspace_fn`、`rejection_reason_fn`、`history_blocked_fn`、`changed_fn`）、`advancing_inputs` 与 `TR:3096`、`CR:6902` 的 `@panic`。`sendInputRejection`、`admitWaitingInput` 的分类、续跑处置、重试规则（`CR:5635-5709`）进 Task 的 `dispose` 与输入模块。`admitTaskRunInternal`（`CR:6081-6211`）拆成：Control 的需求 `gather_run_resources`（附件借出、图片/视频/交付/指令准备、Workspace 顺序准备、模型目标、推理强度，交回 owned 的 `RunResources`）；其余全部回到 Task——重绑优先、只准备一次、续跑可用性、`startWaitingRun`/`startInputContinuation`/`startRun`、`markInputTransferred`、提 `persist{projection_before_submit}`、`submit`/`rollback`、提交失败时的 Run id 判定（用显式的 `published_then_failed` 取代 `TR:3230-3239` 的编号推断）。运行中追加输入留在 Task（只把 `check_workspace_fn` 换成事实）。Skill 准备与 MCP 成员同步改为 `prepare_skills`、`prepare_mcp_reference` 需求，Session 换选择在 Task 的 `settle` 里，`settleTaskMcpRefusal` 的等/退回/拒绝进 `dispose`。`prepareScheduledAdmission` 里的建 Task 与开 Run 暂时改为一个 Task 命令（同一个 Task 事务里完成），作为登记过的例外保留同步调用，PR 5 改两段。
- **并入：** D3。Task 从 `TaskFacts.runtime_admission = mcp_busy` 看到 MCP 配置正在应用，排队消息按 Q1 的决定等待（推荐）或以准确原因失败；等待原因 `session_recovering`，不新增 wire 值。
- **安全网：** 特征测试表 (a)；`CLT` 输入类用例全部（526 附录 A 的回执对账、只执行一次/续跑、审批持有恢复、等待原因、工作区移除各组）；`CR` 的 `"Product logs task and input admission failures at the caller boundary"`、`"sendInput distinguishes allocation failure from a product capacity limit"`、`"Product view queued recovery failure preserves the shared Session blocker fixture"`；Node `composer-submission.test.mjs`、`task-panel.test.mjs`。
- **要改写法的测试：** `TR` 的输入队列 harness（构造 `WaitingInputEffects`/`InputQueueEffects`/`restore_fn` 的 1 个用例）；`CR` 的 `"queued input recovery does not run global lifecycle reconciliation"`（直接调 `restoreWaitingInput`）——改为经驱动执行同一场景，断言不变；测试接缝 `testSendInput`（`CLT` 18 个用例经它）重写为经协议提交，`CR:5808-5838` 里最后 8 处 `task.durable` 访问随之消失。
- **有意改变的行为：** D3（Q1）；特征表中今天落到 `else => admission_failed` 的行逐条列出，默认保持 `admission_failed`、只把日志级别与来源改准，不改 wire。
- **新增测试：** D3 用例，用 `LifecycleWakeLoop` 驱动真实唤醒顺序（若 MCP apply 完成后没有 notify，同 PR 补上，审批路径同样受益）；`wakeOf` 每个唤醒来源一个用例（§1.2）。
- **守卫收紧：** G3 去掉输入队列的 7 个字段与相关参数回调；G1 的 Task 出口清单去掉 `SendInputReason`、`RunAdmission`、`WaitingInputEffects`，G7 生效；G1 的 Port 生效（`startRun` 等不在 Port 上）；G4 生效（执行表拿不到 Port，可达性检查到不了 `drive`、`syncLifecycle`、命令入口），Schedule 启动路径、`yield`、`restore_legacy` 是登记的例外（前两条 PR 5 清零，后一条 PR 2b 清零）；**同一个 PR 里改写旧守卫 `architecture-boundaries.test.mjs:92-95`**——它断言两处 `@panic` 存在，删掉 `@panic` 后会失败，改成断言驱动入口的绊线存在、`advancing_inputs` 不存在。

##### PR 2a 实施记录（12-13，基于 main `5d70f5c3`）

**提交：** 纯搬动 `task/input_queue.zig` → 纯搬动 `task/run_admission.zig` → 结构改动：协议、驱动、执行表、`TaskFacts`、`dispose`/`wakeOf`、`restore_legacy`、命令入口 → 结构改动：Workspace 目录是否已装由 Task 判断（守卫查出的执行表内 Task 可变调用，见下第 2 条）→ 结构改动：执行表登记的新凭据由驱动在 `settle` 之前交给所有 Task（12-13 主会话的四条硬条件，见下第 2 条）→ 有意行为变化：D3 与 `admission_failed` 行的日志级别/来源 → 守卫收紧。每个提交单独编译，Control、lifecycle、Task runtime、policy 测试与守卫脚本单独通过。

**和方案不一致的地方（按代码做，理由）：**

1. **G4 编译期半（12-13 主会话定：不让 `ExecContext` 持 `*Control`，也不推迟）。** 执行表要的资源收集都是 Control 方法，牵连已知凭据集合、Account、Schedule 清洗与 `file_readers`。`ExecContext` 只持不透明句柄 `exec_resources.Handle`、Skill 的指针和本轮的 `RunSlot`；`control/exec_resources.zig` 为执行表要的每个 Control 函数写一行转发，是唯一把句柄转回 `*Control` 的文件。守卫：编译期（`ExecContext` 可达类型里没有 Control 的 `Runtime`，也没有 Task 的 `Runtime`），语法树（只有 `exec_resources.zig` 读句柄，`x.opaque_control` 与 `@field` 都算），可达性（下一条）。工作量没有超出估计。
2. **可达性查出的真实点与处理（不放宽守卫）。** 可达性按接收者类型连边（别名、`anytype`、`@field`、取函数值、局部容器都跟），除了到 `drive`、`syncLifecycle*`、命令入口（`guard: reentry-root`）的路径，还报到 Task 可变方法（Task `Runtime` 上接收者为 `*Runtime` 的公开方法，由守卫从源码读出，不是名单）的路径。真实源码上**没有一条路径到 reentry root**；到 Task 可变方法的：
   - **发现：人工按调用图逐个追下来，执行表唯一会重入 Task 的地方是 `prepareTaskCredential`，两条路径**：`resolve_binding` 登记绑定候选的凭据，`gather_run_resources` 登记图片、视频准备的凭据。它经 `publishScheduleChangesNoFail` 走到 `task.notePlanDues`，经 `learnProjectionCredential` → `redactAllProductProjectionsNoFail` 走到 `task.redactProjectionsNoFail`、`task.redactPreservedHistory`。处理按 12-13 主会话的四条硬条件：
     1. **清洗覆盖所有 Task。** 执行表只登记（`registerTaskCredential`：Schedule 的持久清洗、已知集合与安全代次、MCP、Task 以外的投影），登记的凭据记在本轮 `RunSlot` 上；驱动拿到这次执行的结果后、`settle` 本单元之前，经 Task 的协议入口 `noteCredentialsLearned` 交给**所有** Task 清洗自己的投影与保留历史，再交历史 Store。顺序：登记 → 全部 Task 清洗 → 本单元 `settle` / 开 Run → 同一轮的快照发布与历史候选抓取。调用 Task 的仍然只有驱动。`gather_run_resources` 失败时，它借出的资源（持有这些凭据的字节）也改由驱动在交完之后收回，所以登记之后再失败的需要同样清洗（原来在 `settle` 里清洗时，提前拒绝的路径会漏掉）。
     2. **只有一份实现。** 学到一个凭据就是三步：(1) `registerProjectionCredential`（已知集合、MCP、Task 以外的投影），(2) `scrubTasksOfCredentials`（全部 Task），(3) 历史 Store；给 Task 用的凭据在 (1) 之前先清 Schedule 的持久存储。非协议调用方（compact、Schedule 启动、恢复、`learnProjectionCredential`）一次跑完；协议路径由执行表跑 (1)、驱动跑 (2)(3)（`learnTaskCredentials`）。`redactAllProductProjectionsNoFail` 也由 (2) 与 Task 以外的清洗拼成，没有第二份。
     3. **`notePlanDues`：** 执行表登记、驱动在本轮结束（快照发布之前）发布 Schedule 的变化，只在 Schedule 真的变了时（`takeChanged`）才交 Task。
     4. **测试：** lifecycle 用例「a credential the execution table registers is gone from every Task before the pass writes history or publishes」，两条路径各一遍（图片准备；Models 用一个 Product 还不知道的凭据解析出新的绑定候选）：另一个 Task 的标题、保留的历史记录、定时计划的指令里事先放着明文；同一轮里的历史候选（写入器抓取时检查）与之后的快照里都已经没有，计划的持久存储已清洗、Schedule 的变化已在本轮发布。变异检查都失败：去掉「交给所有 Task」；把它挪到本轮结束之后（同一轮的历史候选里出现明文）；不发布 Schedule 的变化。PR 1「先清洗、后释放」的顺序用例照样通过。Schedule 的清洗只改标题、模型名与指令，不会改计划的到点时间（`taskDues` 只读启用、健康、绑定、下次时间与最近一次 occurrence），所以「等待卡片的到点时间刷新」在用例里落为「Schedule 的变化在同一轮发布」——到点时间随这次发布交给 Task。
   - **守卫改为按类型连边、并把 Task 可变方法算进来之后，又查出三处**：
   - `prepareTaskCatalogInstall` → `catalogBindingMatches`（取 Session 访问）：「是否已持有这份目录与授权」是 Task 的判断。执行表改为借给 Task 一份 `CatalogOffer`（Skill 的快照与 lease、Control 的授权与投影预算），Task 在 `settle` 里判断，已持有就不装，否则自己复制一份装上并报回释放与计入的字节；`refreshTaskCatalog` 命令走同一个 Task 方法。单独一个结构提交。
   - `installedInstructions`、`projectHistory`：只读，接收者改为 `*const`。
   - **登记为例外、未改：** 写入器 `commit` 前同步历史 Store 的凭据集合（`syncHistoryCredentials`），Store 对每个已知凭据同步回调 Control 的 `scrubPreservedHistory` → `task.redactPreservedHistory`。执行表的 `persist` 需要会走到。新凭据在交给 Task 时已清洗过，这里是重复的、幂等的清洗，不改 Task 的任何决定状态。把这项维护移到 Task 背后要改写入器与 Store 的凭据合同，超出本 PR；登记为例外 `history_scrub`，建议由 PR 4（S8 凭据释放，「先脱敏、再释放」）收口。
   - 登记的例外（棘轮，审查后的数见下文「审查后的修改」）：`restore_legacy`（`restoreLegacy`、`restoreForQueuedInput`、`rebindForInput`），PR 2b 清零；Schedule 启动（`scheduleTaskLaunch`），PR 5 清零；`history_scrub`。例外只豁免「到 Task 可变方法」，不豁免到 reentry root 的路径。**没有 `yield` 例外**：审批第 8 步合并后的形态里它是 `scheduleTaskSuccessorDue`，只登记并 notify，不当场执行。
3. **G1 的 Port = Task `Runtime` 的公开方法面（12-13 主会话定，附条件）。** 开 Run 与输入推进的执行期可变函数（`startRun`、`startWaitingRun`、`startInputContinuation`、`markInputTransferred` 等）是 `task/run_admission.zig`、`task/input_queue.zig` 的文件级函数，不在 `Runtime` 上。**Control 在编译期调不到它们，机制是：** `build.zig` 给 Control 模块（`product_control_runtime`）的 Task 模块只有 facade `metawork_product_task`，facade 不导出这两个文件；Zig 拒绝导入模块目录之外的文件。两条都在真实源码上种过违例：`@import("product_task_state")` 报 `no module named … available within module 'product_control_runtime'`，`@import("../task/state.zig")` 报 `import of file outside module path`。语法树守卫 `imports` 另外禁止 `src/product/control/` 导入 Task 的内部模块或 `src/product/task/` 下的文件，防的是有人在 `build.zig` 里把内部模块递给 Control（合成违例：模块名、相对路径、函数内导入）。登记：Control 调用的每个 Task 方法（守卫按接收者解析：Task 字段及其别名）在 `control/ownership.zig` 的 `task_port` 按类别登记（命令 / 查询 / 协议 / 迁移期其他），未登记或登记了却不再调用都失败，各类计数是棘轮（26 / 91 / 9 / 73）。`protocol` 类方法只许 `task_driver.zig` 调（语法树检查，例外要登记，今天没有）。编译期：命令、查询、协议三类方法签名可达的类型里不出现 Task 的记录类型；查询的接收者必须是 `*const`，命令与「其他」必须是 `*Runtime`。`respondUi`、`startCompact` 返回持有 Task 记录的 `Prepared*`，归「其他」，由 S13/S14 收口。
4. **`step`/`settle` 多一个参数 `Leaves`。** Task 不在调用之间持有 Control 的任何指针（`task/runtime.zig` 头部的约定），叶子能力随每次调用借给它；只有本轮内准备好的 Run 持有到提交或回滚。
5. **不新增 `Unit`：** 显式 `tasks.run` 是 `input` 单元里来源为 `command` 的准入，命令入口经驱动跑完这一个准入（`driveCommand`）再报结果；Bridge 错误码不变。
6. **结果里的拒绝用 owner 报出的原错误（`anyerror`）。** Task 先把它归到 `policy.AdmissionError` 这个闭集（叫不出名的归 `Unclassified`），`refusalReason` 与 `dispose` 对闭集穷举、无 `else`（G7）。
7. **`metaskGate` 的映射提前从 Control 搬进 Task（方案原排 S6）。** 出口清单在本 PR 去掉 `SendInputReason`，而 Control 原来在 `taskMetaskInput` 里把 Account × Models 事实映射成这个类型。现在 `ProjectionAuthority` 只带事实 `metask_gate`，Task 的 `metaskInput` 决定原因与恢复代次。
8. **输入队列的 4 个参数回调**（附件结算、重试附件剪枝、Schedule 续跑闸门与确认）改为普通调用：Task 交出数据，Control 问 Attachment / Schedule 后再调 Task。
9. **未建 `projection.zig`。** 投影的 `authority_fn` 不在输入队列的 7 个回调里，本 PR 的单元也不需要它；按 §5.1 留给需要它的 PR。
10. **`prepareScheduledAdmission` 只合了一半。** 改名与开 Run 合成 Task 的 `startOccurrence`（一个 Task 事务）；建 Task（`openTask`）仍是单独调用，留给 S7（创建）与 S10（两段触发）。
11. **步数预算只数准入以外的步。** 一个准入在一轮内走完、不跨轮（准入的步数有上界），所以 `RunSlot` 只活在本轮的栈上。上限 `max_task_steps_per_pass = 65`，即协议之前队列自己的界（`max_pending_inputs_per_task` + 1）。预算用完时驱动只在该 Task 还有输入工作时 notify。
12. **D3 不需要新增 notify：** MCP apply 结算后协调器已经 `host.notify()`（`src/app/mcp_management_coordinator.zig`，apply 作业收尾处）。D3 用例用 `LifecycleWakeLoop` 证明：apply 期间唤醒多少次都只是等待、不发起恢复；apply 结束后的唤醒即恢复并开 Run。
13. **`wakeOf` 的每来源用例只做了两条：** `mcp_apply`（D3 用例）与预算用完的再唤醒。policy 测试断言每个等待原因都有唤醒来源、`session_recovering` 由恢复作业或 MCP apply 唤醒；其余来源（事件、worker lease、关闭 worker、审批作业、写入器、Skill 目录作业、Models、Account）没有逐个的 `LifecycleWakeLoop` 用例，留给接上对应单元的 PR（2b、3、4）补，各自用真实唤醒驱动。
14. **输入命令入口还不薄。** `sendInput`、`editTaskInput`、`retryTaskInput` 仍各自调 Task 多次（操作回执的开始与结束、拒绝、重试计划），没有标 `guard: command`；本 PR 只标了 `runTask`、`runTaskAtBinding`。回执归 Task 的操作记录后可以变薄，留给 PR 6（S13/S14）或更早接手输入命令的 PR。

**审查后的修改（12-13，独立审查与主会话的条目，另成提交，不改写已有历史）：**

1. **Skill 目录 offer 泄漏（P2）。** 执行表每次 `install` 借给 Task 的 offer，驱动在该次 `settle` 之后立刻收回；之前只在本轮结束时收回最后一个。续跑的 Skill 步骤结束时不设 `skill_scope`，`task.skill_preparation` 留下，同一轮 Run 准入的 `.skills` 再走一次 inspect → poll → ready → install，第一个 offer 的 `granted_skill_ids` 就漏了。用例：带 Skill 的交互 Task 的续跑，测试分配器下去掉修复即报泄漏。「同一轮两个排队准入」：一个 Run 准入结束时自己的 scope 清掉 Skill 准备，下一个准入要重新起目录作业并等它，只有作业恰好在 start 与 poll 之间完成时才会同一轮再 install，用例钉不住这个时序；修复对每次 install 都成立，并加了断言（新 offer 之前槽里必须为空）。**「装两次」本身**（续跑准备一次、随后的 Run 准入再准备一次）是 base 就有的浪费，这次不改行为。方案没有 §13，记在这里：放到 PR 6（S12，Skill 目录的准备在那里重做），做法是续跑刚准备过的目录让随后的 Run 准入直接沿用。
2. **D3 只靠一处预检（P3）。** 执行表在调用今天的恢复入口（`restore_legacy`，排队消息的恢复或重绑）之前，再问一次 MCP 是否正在应用（`restoreAdmission == mcp_busy`，与入口问的是同一件事），是就交回 MCP 自己的拒绝 `McpRestoreBusy`，不调用入口；恢复入口本身不改，表 (b) 不变。`dispose(queued_restore, McpRestoreBusy)` 为等待 `session_recovering`（新增一行，其余照旧失败），排队重绑走 `queued_run`，那一行本来就等待；表 (a) 的说明改准，并加钉 `queued_restore` 那一行。续跑的重绑不在 D3 范围内，照旧。用例：lifecycle「MCP applying between a pass's facts and its restore …」直接经执行表证明窗口关上（去掉这次检查即得 `RecoveryUnavailable`）。**D3 用例改为真实唤醒**，移到 MCP 互通测试：真实的 Coordinator 应用配置（用户关掉再打开服务器，fixture 服务器扣住 apply 的目录请求），apply 期间排队消息只等待、不发起恢复；放开后由 apply 作业结束的 `host.notify()` 与 Coordinator 收尾的 notify 推动，用 `LifecycleWakeLoop` 逐个唤醒走，等待都用确定条件。去掉 D3 的两处检查，用例失败。旧的 lifecycle D3 用例（自己设 Agent 的 phase、自己注入唤醒）删除。
3. **G4 的根扩到所有借出的函数（P3）。** Control 里任何被当作值取走的函数都算借出，都是 G4 的根，除非标为 `guard: entry-port`（Application 主循环调用的顶层入口）或 `guard: control-internal`（只在 Control 自己的组件、自己的栈上调用）；这两类登记在守卫测试的 `NOT_LENT` 里，今天 4 个：`renewMetaskExecutionCredentials`、`retireAccountToken`（Account 协调器在 Account 提交之后调用）、`consumeAgentEventsWhileJoining`（Control 自己的 executor 在关闭 join 时调用）、`writeViewBlock`（Control 自己的视图读取）。取函数值不再算作对它的调用（以前会连出 `writeViewBlock → scheduleTaskEffects → scheduleTaskLaunch` 这种假路径）；借出一个 reentry root 本身就是违规，报在取它的地方。查出的、走到 Task 可变方法的回调都登记为例外，计入棘轮：审批回调（`startApprovalRecovery`、`retireRecoveryCheckpoint`）PR 3；恢复回调（`taskRuntimeRecoveryAuthority`、`refreshModelRestoreCapabilities`）PR 2b；释放回调（`releaseTaskRuntimeSession`、`redactTaskRuntimeProducts`、`prepareTaskRuntimeCredentialRelease`）与凭据回调（Models 常驻 Key 同步的 `admitProviderKey`、Account Token 清洗的 `scrubAccountToken`，原名 `admit`、`visit`，改名以免例外名过宽）PR 4。没有借出的函数走到 reentry root。
4. **`noteCredentialsLearned` 改归「其他」（P3）。** 它服务于凭据的全部路径（驱动交接、退休、Account Token 清洗、Provider Key 准入、`learnProjectionCredential`、`prepareTaskCredential`），不只驱动调用，所以不是协议入口；凭据流归 PR 4（S8）。同时加了语法树规则：`protocol` 类方法只能由 `task_driver.zig` 调用，例外须登记（今天为空），合成违例与真实源码种植都证明能拦住。`syncProviderCredentialsNoFail` 的批量准入改为调用同一组步骤（Schedule 持久清洗、第 1 步、第 2 步），批末只撤一次展示、只同步一次历史 Store；第 1 步改为报告「之前未知」，由调用方撤销展示（批量时一次）。
5. **守卫绕过口（P3）。** 可达性按字段的声明类型连边：`ctx.field.f()`、`@This()` 类型的上下文、从字段取出的局部（`const control = batch.control`）都跟到；Task 可变方法经这些路径同样报出。`RunSlot` 不再持有以 `*anyopaque` 藏着的 Control：执行表只记下 Run 文件读取的 Workspace 根，驱动在借给 Task 叶子能力时才挂上 Control 的读取器。句柄守卫加一条：Control 本身（含别名）作为值写进 `RunSlot` 或 `ExecContext` 即违规（句柄构造函数除外）。各有合成违例，并在真实源码上种过。
6. **`requestRun` 恢复 base 的顺序（P3）。** 去掉提前的 `TaskBusy`：显式 `tasks.run` 先遇到它自己准入里的事（rebind 进行中的 `RestoreBusy`、目录仍在加载的 `CatalogLoading`），到 Run 准备时才因等待中的消息得到 `TaskBusy`，与 base 一致，仍不越过队首。用例：消息在等 Skill 目录时显式 Run 报 `CatalogLoading`，消息随后执行、显式 Run 没有执行。
7. **小的遗留。** 从不发出的 `LeafEffect.history_write_failed` 删掉；守卫测试里「在 settle 里清洗」的注释改准。
8. **测试缺口。** 凭据用例加第三条路径：登记了图片凭据之后 `gather_run_resources` 被拒（只让紧接着的指令准备分配失败一次）。另一个 Task 的标题与保留历史在下一次历史候选、快照之前已清洗；去掉交给所有 Task 的那一步，用例失败。

**守卫前后（main `5d70f5c3` → 本 PR）：** G3 Task 回调 57 → 46（输入队列 7 个字段与 4 个参数回调）；Control 调用的 Task 方法 209 → 199；Control 字段 77 → 78（Task 驱动，组件类）；G5 63 → 63；G1 Port 按类别 命令 26、查询 91、协议 9、其他 73（新），协议类只由驱动调用（新）；G4 到 reentry root 0 条，到 Task 可变方法的登记例外 50 条（新，审查后根扩到所有借出的函数）；G7 编译期与 `dispositions` 在真实源码生效（新）；G8 `runTask`、`runTaskAtBinding` 是薄命令（新）。每条新守卫都有合成违例，并在真实源码上种过一次违例、确认被拒后撤回。

#### PR 2b：恢复与重绑（S4）

- **时机：** PR 2a 合并后。删除 `restore_legacy` 和它在 G4、G1 里的例外；审批的 `start_fn` 适配器改指向单一准入，作为过渡留到 PR 3。
- **提交：** 特征测试：按 `PA:845-860` 逐条补恢复类事务用例（下一条），先在 2a 的状态上按今天的行为写成，今天与合同不符的地方测试按今天写、差异列进「有意改变的行为」→ 纯搬动：`recovery_runtime.zig` → 结构改动：单一准入、`gather_restore_inputs` 需求、Task 集合内的空闲 Session 让出、`sessionState`、删除 `restore_legacy` →（如有）有意行为变化：「Session 正在关闭」各处结论统一后表 (b) 里变化的行，以及上面列出的合同差异。
- **恢复类事务（`PA:845-860`）在 2b 的落法，每条一个用例：**
  1. 冻结输入：`gather_restore_inputs` 交回 owned 的 `RestoreInputs`（source/target authority、generation、按 Agent/Skill/MCP 过滤后的恢复输入），恢复作业不持 Task/Workspace 指针，不查询 Skill、不构造 MCP Selection（`PA:849`）。
  2. attempt 结果（I/O、Agent Runtime、容量、取消、AgentCore 拒绝）作为 `settle` 的 outcome 交回；`dispose` 只结束本次 attempt，不隐式重试、不重放历史（`PA:849`）。
  3. 成功候选回到主线程，Task 在 `settle` 里再次校验全部 token、attachment、归档/移除与关闭；generation 与 durable binding 不同时提需求 `persist{confirmed}`（类别 `restore_adoption`），同一事务推进 binding、binding epoch、checkpoint anchor，以及合法排队输入的 anchor；待决期间旧 binding 不变，候选与 lease 保留，不发布 attachment（`PA:851`、`PA:860`）。
  4. **回读权限（P1-1）：** 采纳结果未知时写入器冻结其他历史写入与恢复，只由「恢复历史」命令排一次不写入、不 quarantine 的回读；回读仍未知或被取消，不丢候选、不重试、不推测（`PA:851`、§1.5 的表）。这条规则在 PR 1 已由写入器执行，2b 只是让事务类别由 Task 的需求带出，而不是由 Control 的调用点决定。
  5. 被拒候选线性转交关闭 owner：先脱敏产品事实、清掉候选的 Host 凭据副本，再转交；生命周期轮询不自动重试关闭（`PA:853`）。与 S8 的凭据释放同一顺序原则：先脱敏，再释放。
  6. 重绑的容量投影可以计入本 Task 随后释放的 route，detached 恢复要求空闲容量，投影不预留槽位（`PA:857`）——这正是 `capacity(releasable)` 事实和 Task 集合内让出选择要表达的。
  7. 目标确认前失败：保留模型意图和待发送输入，原 Session 已释放时至多一次原配置恢复（`PA:859`）。
- **单独回退的证明：** 回退 2b 后 `restore_legacy` 与它的例外随回退提交回来，表 (a)、(b) 回到 2a 的结论；2a 的协议与输入单元不变。

##### PR 2b 实施记录（12-13，基于 main `d4ad0f4c`）

**提交：** 合同用例（`PA:852-870` 七条，按今天的行为写成）→ 纯搬动 `task/recovery_runtime.zig` → 结构改动：单一准入（`gather_restore_inputs`、Task 集合内的 Session 让出、删除 `restore_legacy`）→ 结构改动：attempt 的结算经协议（删除 `RecoveryEffects`、`RestoreCapabilityEffects`、`RecoveryAuthorityQuery`）→ 结构改动：「Session 是否正在关闭」一个回答 → 测试：被拒候选先脱敏、再清凭据、再转交 → 文档。没有有意行为变化的提交：表 (a)、(b) 一行未变。每个提交单独编译，Control、lifecycle、MCP 互通、Task runtime 测试与守卫脚本单独通过。

**和方案不一致的地方（按代码做，理由）：**

1. **行号。** 方案的 `PA:845-860`（`9ec33f29`）在今天的 main 是 `docs/product-architecture.md:852-870`；七条用例按今天的行号引。
2. **守卫收紧不单独成提交。** 棘轮要求常量等于实数（降了也要改常量），所以每个常量随降低它的结构提交一起改；收紧后的每条守卫在真实源码上种过一次违例（下文「守卫前后」）。
3. **驱动入口三个。** `driveRestore`：用户的显式恢复与 compact 的重绑（`guard: reentry-root`）。`admitApprovalRestore`：审批 `start_fn` 适配器调用，只准入这一次恢复、不是 reentry root，计在审批回调的 G4 例外里，PR 3 随适配器去掉。`driveRecovery`：lifecycle 同步在审批同步之后结算各 Task 的 attempt；重绑候选的关闭在本轮结算了（`RecoverySync.rebind_close_settled`）就再结算一轮，让重绑在同一轮继续。排队消息与续跑的恢复、重绑走输入单元自己的准入（`run_admission` 内嵌 `RestoreAdmission`）。
4. **恢复的结果经命令结果交回。** `requestRun` 改为 `requestCommand`（Run 与恢复两种命令），结果用 `takeCommandResult` 取；协议类仍是 9 个方法。
5. **再查事实是 `gather_restore_inputs` 的一个变体。** `RestoreRequest = admit | recheck`：`admit` 收集新 attempt 的输入；`recheck` 在结算每一步之前问 Control 此刻的事实（Workspace、目标是否仍被 Models 与 Account 认可、provider 是否被接纳、从作业捕获的 Skill 副本重新收窄的过滤），不另立需求。确认提交的写入是 `Persist.restore_adoption`；写入器抓取的 owned 候选以 `PersistResult.capture` 交回（方案写作 `queued`），Task 在下一步把它排到自己的审批 lane。
6. **捕获顺序。** Task 先捕获 Session 的恢复输入，再由 Control 查 Workspace 与 Metask；原来 Control 先查。只影响「捕获本身失败、同时 Workspace 也不可用」时报出的是哪一个错误。
7. **`RestoreCapacity{admission, releasable}` 取代 `ProjectionAuthority.runtime_admission`**，Agent 的准入回答与「让出这个 Session 能否腾出名额」分开报；`TaskFacts` 加 `checkpoint_detach_open`（让出要写 checkpoint）。
8. **G1「其他」68，不是 ≤ 67。** 恢复路径的让出已在 Task 内；`releaseIdleSession` 仍由 Control 在建 Task 的 Session 压力里调用（S7，PR 4 收）。删掉的 5 个：`startRecovery`、`captureModelRebindInputs`、`queueRecoveryHistory`、`modelRestoreAuthority`、`refreshModelRestoreCapabilities`。
9. **G5 63 → 61，不是不变。** 意图修订号与 model id 的比较进了 Task，少两行；Models 的协议比较（原 `CR:9890` 那一片）仍在 Control，按方案留到 PR 3。
10. **审批历史回调。** `queueRecoveryBinding`、`recoveryBindingFor` 合成写入器的 `captureRecoveryBinding()`；`retire_checkpoint_fn` 删除：不再需要的 checkpoint 由 Task 自己排到审批 lane 退休，用结算时借给它的 checkpoint store 与审批 executor（`Leaves.settle_restores`）。
11. **`control/ownership.zig` 的 comptime 分支预算 1M → 20M。** Port 签名可达类型的遍历随 `RestoreInputs` 变大。
12. **表 (b) 的恢复映射改从 Task 读**（`product_task.testing.recovery_runtime_module`），结论不变。
13. **PR 2a 实施记录第 13 条的 2b 部分：** 恢复作业、写入器确认与读回的唤醒，由合同用例经 `LifecycleWakeLoop` 的真实唤醒推动，不注入唤醒、不计数等待。

**合同用例（lifecycle `recovery contract: …`，每条一个）：** 冻结输入；一次失败结束本次 attempt；候选经一次确认提交采纳；采纳结果未知时冻结、只等读回；被拒候选不带凭据转交关闭 owner、不自动重试关闭；重绑计入自己的 route、detached 恢复要空闲名额、不预留；目标确认前失败保留意图与排队输入、原配置只恢复一次。七条今天都成立，测试按今天写，没有改行为。Task runtime 另加两条：被拒候选先脱敏、再清候选的凭据副本、再转交（变异检查：先转交、或先清凭据，用例都失败）；过期结果带的资源只释放一次（泄漏检查分配器）。新增的计时用例 8 路并行各跑 200 次，全部通过。

**有意改变的行为：** 一条，见下文「审查后的修改」第 2 条：等过一次失败的恢复或重绑的消息，不再为同一意图自动再试，以 `binding_unavailable` 失败并保留重试。Q2 定为 Session 让出时排队消息照旧以 `session_releasing` 失败，wire 不变。

**发现、未修：** 首轮记的「重绑失败后排队消息马上再重绑」经审查确认为无上限的活锁，已在本 PR 修（「审查后的修改」第 2 条）。

**守卫前后（main `d4ad0f4c` → 本 PR）：** G3 Task 回调 46 → 39（`RecoveryEffects` 4 个、`RecoveryAdmissionEffects` 1 个、`RestoreCapabilityEffects` 2 个；审批 `start_fn` 适配器仍计在内）；Control 调用的 Task 方法 199 → 192；G1 Port 命令 26 → 26、查询 91 → 89、协议 9 → 9、其他 73 → 68；出口清单去掉 `RecoveryEffects`、`RecoveryAdmissionEffects`、`RecoveryAuthorityQuery`、`RecoveryExternalAuthority`，加 `RestoreOrigin`；G5 63 → 61；Control 字段 78 → 78；G4 到 reentry root 0 条，登记例外路径 50 → 21：`restore_legacy` 25 → 0 与恢复回调 3 → 0 删除，审批回调 8 → 7（审查后第 4 条加回 Schedule 发布的一条），Schedule 启动 8、释放回调 3、凭据回调 2、`history_scrub` 1 不变。真实源码上各种过一次违例、确认被拒后撤回：Task 里加一个函数类型字段（G3 39 → 40）；执行表的恢复转发再改 Task（G4：`gatherRestoreInputs -> task.releaseIdleSession` 未登记）；借给 Task 一个改 Task 的恢复回调（G4：借出的函数是根）；Control 调一个新的 Task 查询（G1：方法数与查询类棘轮）；Control 读 Task 自己的字段（G5 61 → 62）；Control 在驱动之外调协议方法（G1）；facade 再导出 `RecoveryEffects`（出口清单）；旧守卫的两条新断言（`run_admission` 经 `restoreStep` 准入、用户恢复经 `driveRestore`）各删一次调用（审查后改为钉住 `startRecovery` 私有，改回 `pub` 即失败）。

**审查后的修改（12-13，独立审查 2 个 P1、1 个 P2 与 P3 各条，另成提交，不改写已有历史）：**

1. **P1-a：拒绝路径上的释放后使用（本 PR 引入）。** 收集恢复输入时，候选的 key 在 Workspace 过滤与 execution generation 这些还可能拒绝的步骤之前就登记进本轮的 `RunSlot`（存的是指向候选 secret 的 slice）；拒绝时 `errdefer` 释放候选，驱动随后在 `finishExecution` 把已释放的字节交给所有 Task 的清洗和历史 Store。改为最后一步才登记、才记下（之后没有会失败的步骤），而不是让候选活到 `finishExecution`：恢复的候选总来自同一次准入里更早的 `resolve_binding`，那一步已经登记过同一个 key 并交给所有 Task 清洗，拒绝不会少清洗任何东西，也就不需要再引入跨函数的所有权。用例：Control 用一个把释放的块涂成 `Q`、到用例结束才真正释放的分配器（泄漏与二次释放照样报），Task 标题里放一串 `Q`；generation 用尽使收集在最后一步失败。变异检查：恢复旧顺序，标题被涂掉的字节清洗成 `notes ****…`，用例失败。
2. **P1-b：目标一直失败时排队消息无限重绑（base 就有）——有意改变的行为。** 原配置恢复后 `bindingPlan` 仍答 `.rebind`，等待中的消息马上发起新的一次重绑，目标持续失败时每轮一次导出、两次确认写入、一次关闭、两次恢复，消息永不运行也永不失败。detached Task 的同类情形：消息等过一次失败的恢复后，仍会发起自己的那一次（`preparation_attempted` 只记它自己发起的）。主会话定 A：一次尝试失败时，给当时等待中的消息记下这次尝试针对的意图修订号（重绑记目标的，不是回退的原配置的）；被记过的消息若还需要为同一修订号恢复或重绑，就按已有的「准备只尝试一次」规则以 `binding_unavailable` 失败，保留重试（`retryAvailable`）。用户重试、新发消息、改模型意图都是新的显式动作，各再尝试一次。没有新增 wire 值；`binding_unavailable` 与 detached 封顶今天的原因一致（`execution_rebind_required` 按合同只表示当前 authority 承载不了该 Task，这里原配置是可用的）。等待中的消息在 wire 上 `reason=null`、Renderer 只显示「等待处理」且没有重试入口，所以不选「保留等待」。用例：目标一直失败时只尝试一次（有上限的等待，重试会使恢复计数超出而失败，不会卡住），两条消息都以该原因失败且可重试，之后若干轮不再恢复，用户重试后再重绑一次并运行；合同用例 7 改为消息失败可重试、用户重试后再重绑；合同用例 2 加一条等过失败恢复的消息；Task runtime 用例覆盖修订号规则的两支；Renderer DOM 用例断言失败卡片上的原因与「重新发送原消息」按钮可点。变异检查：不再记号、或检查恒为否，合同用例 2、7 与新用例都失败（用例 7 与新用例在有界等待内失败），Task runtime 用例也失败。
3. **P2：显式 `tasks.run` 需要重绑时跳过了 D3 的 MCP 检查。** base 里除续跑外的重绑都先问 MCP（`continuation_source_id == null`），命令得到 `McpRestoreBusy` 并保留 Session。重绑来源改带 `asks_mcp`，消息与显式 Run 的重绑置真；用例：MCP apply 期间对命令重绑返回 `McpRestoreBusy`，无导出、无关闭、无恢复，Session 不变。变异检查：恢复旧条件，命令开始重绑并得到 `RestoreBusy`。
4. **P3-1：审批恢复入口不发布 Schedule 的变化。** `admitApprovalRestore` 补上与其他驱动入口相同的 `defer publishScheduleChanges`（base 在 `prepareTaskCredential` 里当场发布）。G4 因此多计一条审批回调路径（`startApprovalRecovery -> admitApprovalRestore -> publishScheduleChanges -> … -> task.notePlanDues`），棘轮 20 → 21，仍远低于 main 的 50，PR 3 随审批回调一并去掉。用例：审批恢复解析出 Product 不知道的凭据，入口返回前计划的持久指令已清洗且变化已发布；去掉 `defer` 则失败。
5. **P3-2：第二轮 `driveRecovery` 结束的恢复，Run 的冻结效果留到下一次唤醒。** 没有改 Control 的顺序：要让它回到 `releaseQuiescentRunEffects` 之前，需要把 `reconcileLifecycle` 拆成两次 Task 调用，Port「其他」要加一个方法（棘轮上升）。改为在 Task 自己的结算里，作业结束（租约是该 Task 最后一个）时当场释放静止 Run 的效果，两轮都覆盖，关机时也不必等唤醒。用例：被拒候选结算后，同一 Task 已结束的 Run 的执行已释放；去掉这一步则失败。
6. **P3-3：`@errorCast`。** 用户恢复的阻断原因改为具名错误集 `UserRestoreBlock`，Control 端由编译器检查。恢复结果本身经协议以 `anyerror` 回来（PR 2a 定的「owner 报出的原错误」），要在编译期检查就得给每个 owner 的拒绝定类型，也就是收窄 Control 一系列返回 `Error!` 的函数，超出本 PR；与 PR 2a 的 `runTask`（`commandRunId`）同一处境，这两处 `@errorCast` 保留。
7. **P3-4：** 只在会读过滤的步骤收窄过滤（`readsFilters`）：确认基线已提交、两种关闭结束、目标恢复、原配置恢复带回候选；导出基线、写基线与只结束的失败不读。第一次只按「是否开始原配置恢复」判断，漏了 `Settling.authority` 对过滤的比较，合同用例全部超时，据此改成现在的条件。
8. **P3-5：** 过期的 `.restore_inputs.checked` 不再落到 `unreachable`：`releaseRestoreInputs` 处理全部三种结果，`releaseOutcome` 带上 Agent 端口归还收窄的 Skill 输入；过期结果用例加一条 `checked`，恢复 `unreachable` 则崩溃。
9. **P3-6：守卫。** `startRecovery` 改为 `recovery_runtime.zig` 私有、删去无人调用的 `Runtime.startRecovery`，由编译器保证恢复只有一个开始；旧守卫两条按调用文本匹配的断言改为钉住它私有（在真实源码上改回 `pub` 即失败）。G1 的签名遍历把 Agent 端口加进 `stops`；仅此不够回到 1M（`settle` 的签名可达约 800 个类型，主要来自本 PR 的 `PersistResult.capture` 带的历史候选），配额定为 2M（实测 2M、4M 通过，1M 超出）。
10. **P3-7：** 「queued input recovery does not run global lifecycle reconciliation」的期望回到 `task_unavailable`：改写时直接调用了收集输入（Task 不会为不存在的 Task 这样做），先撞上 Workspace 检查；改为经 Task 的准入驱动排队恢复，结论与 base 一致，不是行为变化。
11. **P3-8：** 被拒候选在交给关闭 owner 的那一刻断言凭据已清（把清凭据挪到转交之后，用例断言失败）；合同用例 3 补复验失败（目标连接目录变化，候选被销毁、没有写入候选的 epoch，原配置恢复一次；去掉目标检查即被采纳而失败）。

##### S4 恢复与重绑准入

- **内容：** `recovery` 单元；恢复与重绑状态机移到 `task/recovery_runtime.zig`（范围见 §5.1，纯搬动在先）。准入只在 Task：`evaluateRecoveryAdmission` 吸收 `beginTaskModelRebind` 的附加条件（`CR:5216-5225`）与恢复入口的检查（`CR:5288-5321`）。Task 在 `step` 里捕获恢复输入，需求 `gather_restore_inputs` 由 Control 收窄过滤（Agent、Skill、MCP）、分配 generation、解析候选，交回 owned 的 `RestoreInputs`；`startRecovery` 在 Task 的 `settle` 里。`observeTaskRecoveryAuthority` 只报 `capacity(releasable)` 事实，「当作可用」与「让出哪一个」由 Task 集合判断并自己发起让出（不再经 Control 调 `releaseIdleSession`）。`taskRuntimeRecoveryAuthority` 里修订号、来源、模型 id 的比较（`CR:9887-9889`）进 Task；**协议比较（`CR:9890`）这一片不动**——带协议的 `Expect.bound` 要到 S6 才有，先搬进 Task 再搬进 Models 等于搬两次，留在 G5 的棘轮里到 PR 3 一并消掉。`RestoreCapabilityEffects`、`refresh_capabilities_fn`、`retire_checkpoint_fn` 并入需求或 `settle` 返回的叶子 effect。**「Session 正在关闭」收成一个回答：** Task 提供 `sessionState(task) = none | live | closing(blocking_id) | close_failed(blocking_id)`，取代 `pendingSessionCloseTask`、`sessionReleaseFailureTaskId`、`inputRetryBlockedByClose`、`sessionClosePending` 等各自的推导；删除、Session 压力、审批恢复、输入重试、审批历史作业（§3 列的 5 个修复点）都改用它，由 `dispose` 决定各自是等还是败。
- **安全网：** 特征测试表 (b)；`CLT` `"approval recovery owns restore before waiting input"`（`:11616`）、`"approval recovery waits for Session pressure and the MCP apply barrier"`（`:14700`）、`"…waits for a requested Session close before its worker starts"`（`:14704`）、`"Session pressure never cancels busy work or automatically retries a failed close"`（`:14950`）；`TR` 恢复用例；`metask_credential_test.zig`。
- **要改写法的测试：** `TR` 中构造 `RecoveryEffects` 的 1 个用例。
- **有意改变的行为：** 目前没有已知的一条。两种情况要逐条列进 PR 正文：「Session 正在关闭」收成一个回答后表 (b) 有行变化；PR 2b 第一个提交的合同用例揭出今天与 `PA:845-860` 不符之处。此外，Q2 若选择让排队消息遇到 Session 让出时也等待（那样会改 `renderer-bridge-contract.md:218` 的约定，需同步改合同与 Renderer 文案）。
- **守卫收紧：** G3 去掉 `RecoveryEffects`、`RecoveryAdmissionEffects`、`RestoreCapabilityEffects` 的事务字段（`SessionReleaseEffect` 归 S8，Workspace 移除那条路径）；G4、G1 去掉 `restore_legacy` 这条例外；审批 `start_fn` 适配器仍计在 G3 里，PR 3 去掉。

#### PR 3：审批与模型意图/绑定/Metask（S5 + S6）

- **时机：** PR 2b 合并、且审批第 8 步合并后。
- **提交：** S5（特征测试 → 纯搬动：`approval.zig`、`permission.zig`、`control/lifecycle.zig` → 结构改动）→ S6（特征测试：绑定计划与 Metask 阻塞原因的表 → 纯搬动：`model_binding.zig`、`control/snapshot.zig`、`models/view.zig` → 结构改动 → 有意行为变化：同一过渡态的原因说法统一）。

##### PR 3 实施记录（12-14，基于 main `98a1bc68`，文档提交前合入 main `b37858ea`）

**提交：** S5 特征测试（审批切换写入结果表）→ S5 纯搬动 `task/approval.zig`、`task/permission.zig`、`control/lifecycle.zig` → S5 结构改动：审批切换经 Task 的协议推进，删除审批回调 → S6 特征测试（Metask 事实各消费者的回答表）→ S6 纯搬动 `task/model_binding.zig`、`control/snapshot.zig` → S6 结构改动四个：模型意图的 unknown 留在 Task；Models 回答连接（route）、Task 只交出 Models 的词汇；续期还是重绑由 Task 一次决定；Models 的命令报出可能改了哪个来源 → S6 一处读法收口：新建与 Schedule 预检的 Metask 前置判断都从同一个 gate 派生 → S6 特征表加模型菜单列 → S6 有意行为变化 → 合入 main（`b37858ea`，含修复 main 原生测试卡住的 #557；合并无冲突）→ 文档。合并之前的每个提交单独编译，Control、Task runtime、Models coordinator 测试与两个守卫脚本单独通过。两个纯搬动提交逐行核对过：把机械改动（转发、`self.f(` → `f(self, `、`pub`、别名）还原后，新文件的每一行都在搬动前的原文件里。

**和方案不一致的地方（按代码做，理由）：**

1. **行号。** 方案的 `TR`、`CR` 行号（`9ec33f29`）在今天的 main 都已移动；搬动按声明名单做，不按行号。
2. **守卫收紧不单独成提交（同 PR 2b 第 2 条）。** 棘轮常量随降低它的结构提交一起改。
3. **审批推进的形状。** 驱动入口 `task_driver.driveApproval`（`guard: reentry-root`），取代写入器的 `syncApproval` 与 `syncing` 标志；`setApprovalMode`、关机与 lifecycle 同步调用它。一轮：收审批 lane 的作业（`reapApprovalJobs`，交回写入器事件、lane 健康、已发布与模型意图读回结果）→ 写入器记事件与读回退避 → 关机见证 → 对每个有待处理切换的 Task `step`/`settle` → 最后一次 `bumpRevision`，`defer` 发布 Schedule 的变化。确认提交是 `Persist.approval_confirmation`（方案写作 `persist{confirmed}`），执行表抓取候选，以 `PersistResult.capture` 交回，Task 在 `settle` 里排到自己的审批 lane。切换的恢复经 `admitRestore`：`requestRestore(.approval)` 后接同一个 `commandStep`，即 PR 2b 的单一准入；detached Task 的恢复判断（`detachedRecovery`）读 `TaskFacts.mcp_applying`（新增），结果经 `settleRestore` 交回。删除的回调：`ApprovalEffects`、`ApprovalRecoveryEffects` 的 9 个函数类型（含 PR 2b 留下的 `start_fn` 适配器）；Control 删除 `startApprovalRecovery`、`approvalMcpApplyPending`、`approvalEffects`、`approvalOperationEffects`、`publishApprovalChange`、`retireRecoveryCheckpoint`；写入器删除 `syncing`、`syncApproval`、`writerOf`、`blockedFor`、`captureFor`、`projectionFinishedFor`、`laneHealthFor`。
4. **模型意图的收尾在 S6，不在 S5。** 方案把「`finishApprovalProjection` 替 Task 收尾模型意图那一步回到 Task 的 `settle`」写在 S5；它属于模型意图，放在 S6 与意图的 unknown 一起做：`PreparedModelIntent.unknown` 持有 token，`Writer.commitModelIntent` 只交回 token，读回由 `queueTaskHistoryReadback` 排到审批 lane，lane 收作业时由 Task 结算意图并以事件 `model_intent` 告诉写入器与 Control（记住模型偏好）。`approvalHistoryBlocked` 计入它。
5. **Models 的事实用的名字。** 方案的 `Expect.bound` 实际是 `Expect.route`：`models.Route{source_generation, protocol}`、`BoundModel{target, route}`；`lookupBound`（已装的模型是否仍在原连接上）、`exactRoute`（恢复复核）、`sourceChangeLasts`（来源变化是否持久）、`resolveRoute`（定时启动的复核，`ProtocolChanged` → `ExecutionGenerationMismatch`，与今天一致）。`authority_changed` 是 `CommandResult.authority_changed: ?[]const u8`（update、remove 时给出来源 id），wire 不变。`resolveModel` 的错误集合封闭为 `ResolveError = OutOfMemory || InvalidProvider || CredentialStoreUnavailable || ProtocolChanged`：凭据库端口返回的其他错误由 Models 归为 `CredentialStoreUnavailable`，Control 的 `resolveError` 穷举。
6. **`metaskGate` 保留六态联合，没有拆成「事实对」。** Account 的等待与停止优先于目录状态，这个合成今天就在 Control 一处；它交给 Task 后由 `metaskInput` 映射成输入阻塞与恢复 epoch（方案要的归属）。新建 Task 与 Schedule 预检原本各自重算，改为从同一个 gate 派生（逐行等价，提交说明里有论证）。
7. **Models 与 Account 的投影编码留在 `control/snapshot.zig`，没有移到 `models/view.zig`、`account_projection.zig`。** 两段编码写的是 Control 的 `view_read.Text` 与快照 writer，移出去要么让 Models 依赖 Control 的视图类型，要么先把视图类型下沉，超出纯搬动。
8. **G1「其他」64，不是 ≤ 56。** 删掉审批 3 个（`advanceApprovalChanges`、`flushCheckpointRetirements`、`retireCheckpoint`）与 Metask 续期 2 个（`renewMetaskCredential`、`failMetaskCredentialUpdate`），加 1 个 `adoptBindingCandidate`（定时启动与手动 compact 的 `prepareTaskBinding` 经它让 Task 决定续期与记账；定时启动经它仍在 Schedule 的事务里改 Task，见「守卫前后」）；查询删 `approvalRecoveryOutcome`。留下的与审批、Metask 相关的「其他」：写入器在 Task 的审批 lane 上执行的 `queueApprovalProjection`、`queueTaskHistoryReadback`、`takeShutdownRestoreWitness` 与驱动的 `reapApprovalJobs`（都是执行，不替 Task 决定；归类随 PR 6 的允许清单定）；Account 端口借出新凭据时的 `renewMetaskExecutions`（Application 的 coordinator 端口入口，不经驱动）。
9. **`prepareTaskBinding` 留在 Control，直接调它的 `CR` 用例没改写。** 协议路径（`run_admission`）已改为 Control 只解析候选（`resolveTaskCandidate`）、Task 的 `adoptCandidate` 决定；`prepareTaskBinding` 只剩定时启动与手动 compact 两个调用者，它的续期判断与失败记账已改调 Task，所以直接调它（6 个）与 `taskBindingPlan`（2 个）的用例断言不变。两个调用者随 PR 5 的两段启动与 compact 进协议时去掉。
10. **测试留在原文件。** 搬进 `approval.zig`、`model_binding.zig` 的函数，它们的 `TR` 用例仍在 `task/runtime.zig`（用的测试夹具在那里）；改写法的两个审批用例见下。
11. **子记录先行（§5.1）没有做。** 与 PR 2a、2b 相同，审批与模型意图的字段仍是 `task_state.Task` 的平铺字段，也没有「只有 `approval.zig` 写 `.approval`」的守卫。它是 S9 增量提交的前提，需要在 S9 开工前补上，建议单独定在哪个 PR 做。

**要改写法的测试：** `TR`「approval recovery waits for the observed blocker…」改为经 `detachedRecovery`/`settleRestore` 推进；「an approval change whose history capture keeps failing…」改为用 `step`/`settle` 与输入测试投影的叶子推进；`CR`「full approval lane」用 Task 的 `retireCheckpoint` 与 `driveApproval`；`CLT`「a credential an approval change's restore learns reaches Schedule before the approval pass returns」改为经 detached Task 的审批切换触发恢复（变异检查：去掉 `driveApproval` 的 `defer publishScheduleChanges`，用例失败）；`CR`「Task model selection unknown commit…」读 Task 的 `modelIntentUnknown()`。断言都没变，只有一处例外（提交 `9a5c65f1` 的说明写的是「断言不变」，不准确）：「history capture keeps failing」的「有活动 Run」一行原来期望 `recovering` 加 `recovery_wait`，改写后期望 `failed` 加 `recovery_failed`。原因是原来接的是一个返回 `waiting(mcp_apply)` 的 `start_fn` 桩，改写后换成了真实准入，而这个 Task 的模型未获授权，准入拒绝。那个桩钉的情形在审查后补成单独一行，端到端走真实准入（见下文「审查后的修改」第 4 条）。

**特征表：** S5 `CLT`「approval mode outcomes by confirmed write are pinned (S5 table)」：写入 committed / failed / unknown 后读回 committed / unknown 后读回 failed，各行的结果、原因、审批修订号、委托评审与写入器健康。S6 `CR`「Metask admissions by Account and Models are pinned (S6 table)」：Account（已登录、确认中、已退出）× 目录（无、加载中、失败、就绪）的六行，列为 gate、Schedule 预检、新建、Models 的菜单回答、改选、Task 的模型菜单；`TR`「a Metask message's reason by gate is pinned (S6 table)」：gate 的六态到消息阻塞原因与等待 epoch。

**有意改变的行为（一条，§2.3 共性问题 2）：** Account 已登录、Models 还没有随之建立 Metask 目录的那一刻（gate `absent`），同一组事实的消费者给出三种说法，统一为「目录加载中」。没有新增 wire 值。

| 消费者 | 改前 | 改后 |
|---|---|---|
| 用 Metask 的 Task 的消息（`modelInputBlocker` 与等待记录） | `metask_authorization_required`：排队的消息失败，重发被拒；Renderer「请登录 Metask 后使用此模型。」/「Sign in to Metask to use this model.」 | `models_catalog_loading`：消息等待，Models 跟上账号、目录到达时唤醒，重发被接收；「正在等待 Metask 模型目录刷新。」/「Waiting for the Metask model catalog to refresh.」 |
| 意图在 Metask 上的 Task 的模型菜单（`modelSelectionAvailability`） | `catalog_unavailable`：「当前模型目录不可用；任务仍保留原模型，目录恢复后可再次选择。」/「The model catalog is unavailable…」 | `catalog_loading`：「模型目录正在更新，完成后可继续选择。」/「The model catalog is updating…」 |

新建（`ModelSelectionChanged`）、Schedule 预检（等待目录加载）与 Models 自己的菜单回答（`catalog_unavailable`，不经 Task）不变。

**`selectTaskModel` 是否查 Metask 授权：已定，不查（12-14 用户确认保持不查）。** 理由：改选只改模型意图，不执行任何东西；真正执行时，Run 与恢复的准入仍校验 Account，所以不会越权执行。特征表钉住了现状，不改代码：Account 确认中或已退出时，改选既有 Task 的 Metask 模型成功（只问 Models 这个选择是否确切存在）；同样状态下以 Metask 模型新建 Task 被拒（`ExecutionUnavailable`）。

**发现、未修：**
1. 目录失败（gate `catalog_failed`）时三种说法仍不同：消息以 `models_catalog_failed` 失败，Schedule 预检按目录加载中等待，菜单报 `catalog_unavailable`。不是「同一过渡态」（失败是终态），不在本 PR 的有意变化范围。
2. 守卫缺口：G4 只把以 `self.f`/局部名取值借出的函数当根，以模块限定名借出的（如原来的 `history_writer.projectionFinishedFor`）不算根。本 PR 删掉了这类借出，缺口本身没补。

**守卫前后（main `98a1bc68` → 本 PR）：** G3 Task 回调 39 → 30（审批两组 effects 的 9 个函数类型）；Control 调用的 Task 方法 192 → 187；G1 Port 命令 26 → 26、查询 89 → 88、协议 9 → 9、其他 68 → 64；出口清单去掉 `ApprovalRecoveryOutcome`；G5 61 → 43（Task 的模型事实只含 Models 的词汇，已装 binding 的字段与四处协议比较消失）；Control 字段 78 → 78；G4 到 reentry root 0 条，登记例外路径 21 → 13：审批回调 7 → 0，Schedule 启动 8 → 7。少的这一条只是因为定时启动的续期和失败记账合成了 Task 的一个方法 `adoptBindingCandidate`（`control/runtime.zig` 的 `prepareTaskBinding`），两条路径并成了一条。违规本身还在：定时启动仍在 Schedule 的事务里改 Task，挂在 `schedule_launch` 下，留到 PR 5 处理，释放回调 3、凭据回调 2、`history_scrub` 1 不变。G5 原来断言「Control 读已装 binding 的 `.protocol`」存在（9ec33f29 绕过旧守卫的那一处），改为断言它不存在，G5 的合成违例仍证明这种读法被拒。

**测试（Windows，合入 main `b37858ea` 之后）：** 全量原生（`npm run test:native` 的同一命令，在 PowerShell 里跑）339/339 个 step 通过，用例 3291/3313 通过、22 个跳过；其中 `control_lifecycle_test` 234/234，Product Control 366（2 个跳过），Task runtime 70，Models runtime 54（1 个跳过）。`npm run test:node` 共 2146 条：2134 通过、10 跳过、2 失败。两条失败都在 `dev.test.mjs`，原因是另一个会话的开发服务器占着 5173 端口（`Port 5173 is already in use`），与本 PR 无关。两个守卫脚本也在这次运行里，都通过。`format:check` 通过。新增的两条计时用例（S5 表；审批切换的恢复学到的凭据在返回前到达 Schedule）各 8 路并行 × 200 次，共 1600 次，全部通过。合入之前在 `98a1bc68` 上跑过一次全量：Windows 上 lifecycle 卡住，权限评审一组用例报 `NoWakeBeforeDeadline`。这是 main 上 #554 与 #556 合在一起引出的问题，已由 #557 修好，不计入本 PR。macOS 在 Mac 开发机上验证。

**审查后的修改（12-14）：** 独立审查没有 P1、P2，提了 6 条 P3。Mac 上全量原生 340/340，lifecycle 换 3 个 seed 都是 458/458。修改另成提交，不改写已有历史：

1. **措辞更正。** 本记录「守卫前后」与守卫脚本的注释原来写「定时启动不再判断续期」，这不对。G4 的 Schedule 启动 8 → 7，只是因为续期和失败记账合成了 `adoptBindingCandidate` 这一个方法；定时启动仍在 Schedule 的事务里改 Task，留在 `schedule_launch` 例外下，PR 5 处理。已提交的说明（`64dffe4b`）不改，以本记录为准。
2. **`installAutomationExecution` 逐个列出 `ResolveError` 的成员**，和其他调用处一致。原来是 `else => error.InvalidAutomationExecution`，Models 以后再加错误，这里会静默接住。
3. **审批写入在票号对不上时也撤掉覆盖。** 原来 `approval_write` 已设置、但 ticket 序号对不上时只释放 capture，审批模式、修订号与 checkpoint 覆盖还留在 durable 记录上。这条路今天走不到，因为驱动在下一步之前就结算每个需求。断言在发布构建里拦不住，所以改为先撤掉覆盖、清掉 `approval_write`，再比较票号；之后这个变化的下一步会重新要求写入。补了 Task 单元用例：用过期票号结算后记录复原，重新要求的写入决定这个变化。变异检查：恢复旧顺序，用例失败。
4. **补「capture 失败、有活动 Run、恢复在 MCP apply 上等待」一行。** 端到端走真实准入：Task 有模型意图，Models 为恢复解析出目标（`resolve_binding`），MCP 正在应用配置。capture 失败一次后，恢复准入到 MCP 被挡下；这个变化等 apply，既没有 attempt 也没有结果，下一步是 idle。变异检查：把准入对 MCP 的拒绝映射成失败，这一行失败。
5. **补 S6 的绑定计划特征表（`CR` 两张）。** 方案要的这张表原来一直没补；它是在重构之后才加的，钉住的是重构后的行为。审查已逐项读过，确认和改前等价，今后给 PR 4、PR 5 做回归钉。
   - **Task 的绑定计划与 `prepareTaskBinding`**（Task 3 的 Metask 意图）：不变 → keep；Session 拒绝续期 → renew，`ExecutionUnavailable`，记为续期失败；compact 中续期 → renew，`TaskBusy`，记为 deferred；Session 被要求关闭时续期 → renew，`ExecutionUnavailable`（`unrelated`）；协议改变 → rebind，带候选，已装模型在原 route 上不再可用；模型移除 → blocked（`model_unavailable`），`ExecutionUnavailable`。
   - **Scheduled 绑定按来源事实的准入：** Metask 不变 → run；换了 Metask 账号 → hold（暂时）；Metask 协议改变 → skip；Custom Provider 不变 → run；改名 → 命令报出这个来源，run；换 endpoint → 命令报出这个来源，stop（长期）；移除 → 命令报出这个来源，stop。
   - **`updated` 不在这张表里。** 原位续期成功（`updated`）需要 Task 拥有的 Session，Control 测试的 fixture 绑定不是，所以表里那一行钉的是 Session 拒绝更新。`updated` 由 `tests/integration/lifecycle/metask_credential_test.zig` 在 fake Core 的 Session 上端到端钉住，例如「Metask original configuration restored across a renewal renews at the next admission」「Metask hard expiry with no refresh underway renews on the next message and runs it once」；表的注释写明了这一点。
   - 变异检查：把 deferred 映射成 `ExecutionUnavailable`，或让所有来源变化都算长期，两张表都失败。
6. **两条仍按 sleep 计次的用例改为按唤醒等待。** 「full approval lane…」（2000 × 1 ms）与「Task model selection unknown commit…」（10 万次 yield）都是本 PR 改过的。Control 自己的测试不能导入 lifecycle fixture，所以加了 `TestControlWakes`/`beginTestControlWait`，语义同 `ControlWakes`/`beginControlWait`：数 Control 的 change notifier，第一轮之前开始等，轮与轮之间等下一次唤醒，一个 60 s 期限只为丢失的唤醒。经 `testRuntimeWith` 建的 Control 默认接上它，三个自己调 `Runtime.init` 的用例显式接上。`settleTestHistoryWriter` 本身改为按唤醒等待，因此经它的 17 条用例都受影响，名单见该提交的说明。

**审查后的测试（Windows）：** 受影响的 Zig 定向测试一次跑完：Product Control 368 过（2 个跳过），Task runtime 71，ownership 17，lifecycle 各 root 全过（`control_lifecycle_test` 234/234），共 42/42 个 step、915/917 条用例（2 个跳过）。两个守卫脚本 97/97，`format:check` 通过。改为按唤醒等待的 19 条用例分五个过滤二进制（`unknown` 15 条、`readback` 8 条、「full approval lane」「explicit Task history recovery is revision bound」「Scheduled Task custom binding validates source identity」各 1 条），每个 8 路并行 × 200 次，各 1600 次，全部通过。

##### S5 审批

- **内容：** `approval` 单元；`TR:1311-2428` 移到 `task/approval.zig`。审批的 checkpoint 作业仍归 Task；历史确认改为 `persist{confirmed}` 需求；审批恢复走 S4 的恢复单元（Task 捕获输入 → 需求 `gather_restore_inputs` → Task `startRecovery`，同一个准入）；删除 `ApprovalEffects` 的 `capture_history_fn`、`projection_finished_fn`、`history_health_fn`、`retire_fn`，`finishApprovalProjection` 里替 Task 收尾模型意图（`CR:5432`）的那一步回到 Task 的 `settle`；删除 `approval_syncing`。
- **安全网：** `CLT` 审批组（`:11616`、`:12501`、`:13507`、`:14700`、`:14704`），审批第 8 步新增的用例，`TR` 审批用例，Node `task-approval-mode.test.mjs`。
- **要改写法的测试：** `TR` 中构造 `ApprovalRecoveryEffects` 的 1 个用例。
- **有意改变的行为：** 无。
- **守卫收紧：** G3 去掉 `ApprovalRecoveryEffects`、`ApprovalEffects` 的事务字段；G1 的出口清单去掉 `ApprovalRecoveryOutcome`。

##### S6 模型意图、绑定与 Metask

- **内容：** `model_intent` 单元；意图确认走写入器（今天 `selectTaskModel` 借审批的 unknown 槽，`CR:5912`）；`prepareTaskBinding` 的续期/重绑判断与失败记账进 Task；`taskBindingPlan`、`installedModelAvailable`、`taskModelIntentAuthority` 的比较进 Task，Models 新增 `Expect.bound` 带 protocol、`source_changed` 是否永久、`authority_changed` 三项事实；`metaskGate` 只产出事实对（并入 `newTaskMetask` 与 `scheduleAdmission` 的前置判断），映射成输入阻塞与恢复 epoch 归 Task。`resolveModel` 改封闭错误集合。
- **安全网：** `CLT` 模型类（`:8191` 等，`selectTaskModel` 相关 10 个）、`CR` 相关 9 个、`metask_credential_test.zig`、Node `task-model-selection.test.mjs`、`new-task-model-selection.test.mjs`。
- **要改写法的测试：** `CR` 中直接调 `prepareTaskBinding`（4 个）、`taskBindingPlan`（2 个）的用例，改为经 Task 的绑定计划与 `resolve_binding` 需求，断言不变。
- **有意改变的行为：** 同一过渡态的原因说法统一（§2.3 共性问题 2）。这会改用户看到的等待/失败原因，逐条列出；`selectTaskModel` 是否也查 Metask 授权由特征表暴露后在 PR 里单独确认——今天不查，保持不查是默认。
- **守卫收紧：** Models 的 `Expect.bound` 带上协议后，`CR:8853`、`9069`、`9084`、`9890` 四处协议比较一并消失；G5 的类型可达性检查确认 Task 的查询类型里不再有已装 binding 的内部字段（Control 拿不到就比较不了），棘轮相应下降。

#### PR 4：创建、删除、会话与凭据释放（S7 + S8）

- **时机：** PR 2a 合并后（逻辑上只依赖 2a），排在 PR 3 之后。
- **提交：** S7（特征测试：创建准入的表 → 纯搬动：`create.zig` → 结构改动）→ S8（特征测试 → 纯搬动：`session.zig`、`deletion.zig`、`checkpoint.zig`、`control/credentials.zig` → 结构改动）。

##### PR 4 实施记录（12-14，基于 main `6db69462`）

**提交：** S7 特征测试（创建请求 → 审批模式、profile、委托评审、交互方式、记住的默认值）→ S7 纯搬动 `task/create.zig` → S7 结构改动：创建准入由 Task 决定 → S8 特征测试（删除按历史写入结果留下什么）→ S8 纯搬动 `task/deletion_runtime.zig`、`task/session.zig` → S8 结构改动：删除与凭据退休经协议 → 文档。没有有意改变行为的提交：两张特征表一行未变。每个提交单独编译，Task runtime、Control、lifecycle 与两个守卫脚本单独通过。两个纯搬动提交只做了机械改动（转发、`self.f(` → `f(self, `、`pub`、别名）。

**和方案不一致的地方（按代码做，理由）：**

1. **行号。** 方案的 `CR`、`TR` 行号已移动，搬动与改动按声明名单做。守卫收紧不单独成提交，常量随降低它的结构提交一起改（同 PR 2b、PR 3）。
2. **S7 的 MCP 重开没有 Product 级特征用例。** lifecycle 的 Control 不配 MCP（selection 永远为空），所以「被拒后去掉 MCP 再开一次」在 base 上没有经公开命令可写的用例；改为结构提交里的 Task 单元用例：带 selection 被拒 → 不带再开一次（再失败则报第二次的错）；不带 selection 被拒 → 不重开；名额不够且不能让出 → `SessionCapacity`。变异检查：去掉重开，用例失败。S7 表钉住的是审批模式那一半（九行，含 Automatic Workspace 与 noninteractive）。
3. **默认审批模式的去处。** Task 集合的字段 `default_approval_mode`；新 Task 流程的交互式创建在 `openTask` 成功时记住（原来 Control 在提交前一刻记住，中间只有项目入口与 `setProject`，都不读它；回滚恢复原值，所以结果一样）；消息交接与定时任务不记，与今天一致（Task 按 `CreateEntry` 判断）。写历史经 `projectHistory` 的帧带出，恢复用新的「其他」方法 `restoreApprovalDefault`（放在恢复的第一步，与原来 Control 赋值的位置相同），快照与 `defaultApprovalMode()` 用新查询 `defaultApprovalMode`，所以查询 88 → 89：状态搬进 Task 之后，Control 发布它就要问 Task。第一版想删掉 Control 的 `sessionReleaseFailureTaskId`（查询 `sessionCloseBlockers` 的调用者）来抵掉，全量原生查出 Bridge 的创建结果要用它报出挡住名额的 Task，已恢复（在 S7 的结构提交里修，未推送过）。`releaseIdleSession` 这个「其他」删掉。
4. **MCP 回收与引用释放的时机。** 原来 Control 在重开之前回收过期目录、释放引用；现在 Task 重开之后报告 `mcp_dropped`，Control 再做这两件事。两件事都不碰 Task，重开也不读 MCP，所以结果一样。
5. **Skill 的回答叫 `expectCatalog` 与 `grantsFor`**（`skill/catalog.zig`，方案写作 `pinCatalog`）。`expectCatalog` 只回答「人看到的目录是不是现在这份」，钉不钉住仍由创建自己按目录是否就绪决定（与原来一样，就绪即钉）。Automatic 创建对「revision 与 selection 要么都给要么都不给」的检查留在 Control 的入口，算请求形状校验；两份比较的错误优先次序因此不变（Skill 用例按次序钉了 13 行）。
6. **定时启动（`prepareScheduledAdmission`）里 Task 的判断**（模式、MCP、名额压力）随 `openTask` 进了 Task；建 Task 与开 Run 仍在 Schedule 的事务里同步完成，留给 PR 5 的两段触发。G4 的 Schedule 启动路径 7 → 5（让出空闲 Session 那条与第二次 `openTask` 消失）。
7. **删除的形状。** 驱动入口 `task_driver.driveDeletions`（`guard: reentry-root`），取代 lifecycle 与 `deleteTask` 里的两处 `syncDeletions`。每个在删的 Task 每轮一步（与原来的每轮一个决定相同）：等、取消 checkpoint、Task 自己 `beginDetach`、或把记录移出集合并提需求 `commit_removal`。执行表做原 `commitTaskRuntimeWithoutTask` 的事（取下 Automatic Workspace、required 提交、成功则注销 Skill 并提交移除，否则回滚），结果是写入器的事实 `removal = committed | failed | outcome_unknown | writer_busy`。`settle` 里提交成功才销毁记录，返回叶子 effect `task_removed`（MCP 引用、草稿）与 `delete_task_storage`（checkpoint、文件变更、附件 blob，只在这份历史拥有它们时）；失败或未知放回并标删除失败；忙则放回、下一轮再来。资源是否静止（Skill 目录作业、文件变更作业）与 checkpoint store 是否可用进了 `TaskFacts.removal`。失败经 `Progress.removal`、`Settled.removal` 报给驱动，不加 Port 方法。顺序上唯一的差别：记录先在 `settle` 里销毁，再执行 MCP、草稿与 blob 的 effect（原来先做这三件再销毁）；它们互不读对方，结果一样。Workspace 移除时 `releaseWorkspaceSessions` 收 `OperationEffects`，Task 用自己的 `beginDetach`；`SessionReleaseEffect`、`DeletionEffects` 删除。
8. **`retire_credential` 只用于静止后的退休。** 驱动入口 `driveRetirements`（`Unit` 加 `credential_retirement`），取代 `retireQuiescentCredentials` 与它的 `reviewing` 参数回调（改为事实 `TaskFacts.permission_review_pending`）。执行表让 Schedule 准备释放（不能准备 → `deferred`，凭据继续持有，本 Task 这一轮结束，与原来的 `break` 相同），再清洗 Task 以外的投影；`settle` 里 Task 清洗全部 Task 的投影与保留历史，再调 `releaseRetiredCredential`。顺序不靠类型钉住（Zig 里谁都能造一个 `ScrubbedOutsideTask`），靠两条用例：Task runtime 的退休顺序用例，与 Control 的「静止后的退休让 Workspace 与 Schedule 的投影先清洗」用例（审查后补）。之后的叶子 effect `credential_retired` 由 Control 撤销已显示的内容、同步历史 Store。原来历史 Store 的同步在释放之前、排除这个凭据的指针；现在在释放之后（Task 已不持有它，自然不在集合里），同一轮内没有任何东西观察到差别。Unit 测试钉住顺序（清洗时凭据仍被 Task 持有；`deferred` 时不清洗不释放；审查中的 Task 不提需求），两个变异（跳过 Task 自己的清洗、`deferred` 也释放）都让它失败。
9. **其他释放点没有做成需求。** Run 结束时的图片/视频凭据、Session 关闭、创建回滚、被拒的恢复候选、detach 释放执行凭据：都发生在 Task 自己的转换中途且当场释放，改成需求要把释放推迟到下一轮（行为变化）。这些点仍用叶子 `ReleaseEffects`：Task 先用 `retireCredential` 清洗全部 Task，叶子 `retire_outside_task_fn` 只清洗 Task 以外的投影、撤销显示、同步历史 Store；`prepare_credential_release_fn` 里 Schedule 的变化当场发布 revision，Task 的计划到点时间改由驱动在本轮结束时刷新（`plan_dues_stale`）。Schedule 的写入失败时到点时间可能真的变了（定义会被挡住），没问题的原因是刷新就在同一轮 lifecycle 之内：释放叶子都在 lifecycle 的 Task 协调或某个驱动入口里被调用，之后的驱动入口在返回前发布（lifecycle 每轮的 reconcile 也会把到点时间交给 Task）。这两个字段不是纯叶子——前者提交 Schedule 的存储，后者经历史 Store 的维护回到 Task（第 11 条）——所以 G3 照实计入；只把 `release_projection_bytes_fn`、`discard_retry_attachment_fn` 按字段登记为能力（守卫新增 `file:Container.field` 的登记，审查后改）。
10. **Account Token 与 Provider Key。** Account 的 visit 回调只清洗 Task 以外的投影；Task 自己用 Account 的 `AccessTokenProjection` 走一遍清洗自己（协议类型 `CredentialSource`，登记为能力），调用在 Control 自己的栈上。Models 的常驻 Key 同步里，准入与退休的回调复制一份值（复制失败 → 本次拒绝或继续持有，与 Schedule 不能清洗时相同），Task 的清洗在 Models 走完之后做。退休的 Key 因此在 Models 放下之后、同一调用返回之前才清洗 Task 的投影（Task 的投影一直按已知凭据遮住它；中间没有发布、提交或快照）。
11. **`history_scrub` 没有清零。** 每次同步历史 Store 的凭据集合（写入前、`retire_outside_task_fn`、`commit_removal` 的写入），Store 都对每个已知凭据回调一次，清洗 Task 的保留历史（`retained[*].payload`、`read_only_history.payload`，重复、幂等）。现在回调的是 Task 自己的函数 `scrubPreservedHistory`，Control 把它借给 Store；首版因此把这条从 G4 里算没了，其实只是换成了守卫看不见的写法。审查后守卫把「Control 经 Task facade 借出的 Task 文件级函数」也当作违规，报在借出的地方（合成样例一条），这条重新登记为 `history_scrub` 例外。去掉它要等历史 Store 的凭据合同不再回调聚合（S9 或单独设计）。
12. **G3 不是「事务字段清零」。** 剩 19 处，其中 `ReleaseEffects` 的两个（第 9 条），另有三处仍是写入回调：`CheckpointEffects.commit_fn`（lifecycle 里 checkpoint 结果的确认写入）、`TerminalOutputEffects.publish_failure_fn`（终态输出失败的整份提交）、`PermissionReviewEffects.commit_fn`（自动评审决定的 required 提交）。前两个要把 checkpoint 与终态收尾做成协议单元，第三个在权限评审（同期的 review-handoff 正在改这一块）。其余是参数形式的叶子（执行器、视图、凭据访问）与 `ProjectionEffects.authority_fn`，按方案归 PR 6。
13. **G1「其他」60，不是 ≤ 42。** 删掉 `syncDeletions`、`beginDetach`（Control 的生产代码不再调用，剩下的调用者只给测试用）、`releaseIdleSession`、`retireQuiescentCredentials`、`redactPreservedHistory`，加 `restoreApprovalDefault`。方案估的 14 个里，checkpoint 与文件变更（`reconcileCheckpointStoreNoFail`、`cleanupFileChangeStoreNoFail`、`completeFileChangeArtifact`、`settleCheckpointTransactionsForShutdown`）、编号预留（`reserveTaskNumbers`）、`noteCredentialsLearned`、`releaseWorkspaceSessions`、`renewMetaskExecutions` 没有动：它们不在 S7、S8 的内容里，或者（`noteCredentialsLearned`、`releaseWorkspaceSessions`）只是改了参数。
14. **没建 `control/credentials.zig`、`task/checkpoint.zig`。** 前者是 Control 内部的凭据函数挪文件，后者的 checkpoint 写入没有在本 PR 改形状，单搬无收益；留给 S14 的残余搬动。
15. **守卫缺口补了一个。** 可达性原来不认 `@as(*T, @ptrCast(context)).field` 这种接收者，Models 常驻 Key 同步的退休回调（`Batch.retire`）因此从来没被算作根（它经 `retireProjectionCredential` 清洗所有 Task）。守卫现在按 `@as` 的类型（含 `@This()`）给它定型，合成样例加了一条。
16. **代价与绊线（审查记下，不改）。** 删除与退休每一步都算完整的 `TaskFacts`，比原来每步多问两次 Agent 的 `restoreAdmission`；只在有删除或已退休凭据的 Task 上发生。Account 续期的入口（`renewMetaskExecutionCredentials`，Application 主循环调用）经 `driveRetirements` 多了一个驱动重入绊线；它只在主循环顶层被调用，测试与全量原生都没有触发。

**特征表：** S7 `CLT`「Task creation admission by request is pinned (S7 table)」；S8 `CLT`「what a Task's deletion leaves by its history write is pinned (S8 table)」：写入 committed → 记录移除、草稿删除一次；failed → 删除失败、记录保留未归档、再删一次命令报 `TaskPersistenceFailed`、改为 committed 后删除；outcome_unknown → 删除失败、再删一次时写入器仍挡着未知的写入，删除保持进行中（没有 Application 的回读计时器）。

**有意改变的行为（一条，审查查出）：** `deleteTask` 在一个边角上的错误码。同一轮删除里先有别的 Task 的写入结果未知、随后当前 Task 释放 Session 失败：main 报 `TaskPersistenceOutcomeUnknown`（`DeletionSync.failed_commit` 不随后来的失败清掉，借了别的 Task 的结果），现在报 `TaskPersistenceFailed`（失败按 Task 报告，释放 Session 失败不带写入结果）。新的说法与这个 Task 自己的事实一致；wire 不变。

**发现、未修：** 写入结果未知后再删一次，删除一直等到写入器解开；lifecycle 测试里没有回读计时器，那一行只钉到「等待」为止。

**守卫前后（main `6db69462` → 本 PR，审查后的实数）：** G3 Task 回调 30 → 19（删除 effects 7、Session 释放 effect 1、退休的评审参数回调 1；`ReleaseEffects` 的 4 个里只有两个纯叶子按字段登记，`prepare_credential_release_fn` 与 `retire_outside_task_fn` 仍计入；新增的 `CredentialSource` 登记为能力）；Control 调用的 Task 方法 187 → 184；G1 Port 命令 26 → 26、查询 88 → 89（加 `defaultApprovalMode`，见第 3 条）、协议 9 → 9、其他 64 → 60；出口清单去掉 `DeletionEffects`、`SessionReleaseOutcome`，加 `ApprovalRequest`、`CreateEntry`、`CreateReport`、`scrubPreservedHistory`；G5 43 → 43；Control 字段 78 → 77（`default_approval_mode`），错位类 4 → 3；G4 到 reentry root 0 条，登记例外路径 13 → 6：释放回调 3、凭据回调 2 清零，Schedule 启动 7 → 5，`history_scrub` 1 → 1（第 11 条）。真实源码上各种过一次违例、确认被拒后撤回：Control 的释放叶子再清洗 Task（G4 报未登记路径）；Account 的 visit 回调改回清洗全部投影（G4）；Models 退休回调里清洗 Task（G4）；`Leaves` 加一个函数字段（G3 17 → 18）；Control 再调 `releaseIdleSession`（G1 未登记、方法数上升、G4 上升）。

**测试（Windows，`6db69462` + 本 PR）：** 全量原生（`npm run test:native` 的两条命令，PowerShell 里经 `cmd /c` 跑）：分发更新检查通过；测试图 341/341 个 step，用例 3332/3354 通过、22 个跳过。其中 `control_lifecycle_test` 237/237，Product Control 368（2 个跳过），Task runtime 73，MCP 互通 98，Bridge 92，App 343（3 个跳过），Schedule runtime 67，Skill catalog 3。第一次全量查出 S7 结构提交删掉的 `sessionReleaseFailureTaskId` 还被 Bridge 用着，已在那个提交里恢复（见第 3 条），第二次全量即上面的数。`npm run test:node` 2215 条：2205 通过、10 跳过、0 失败（含 `first-task-flow`、`new-task-model-selection`、两个守卫脚本）。`format:check` 通过。变异检查都让用例失败：去掉 MCP 被拒后的重开（Task 单元用例）；记住默认模式时不看是否交互（S7 表）；去掉删除成功后的 `task_removed`（S8 表）；退休时跳过 Task 自己的清洗、`deferred` 也释放（退休顺序用例）。

**审查后的修改（12-14，独立审查没有 P1，合入 main `a28469d6` 之后改，另成提交）：**

1. **P2：守卫数字有一部分不实。** `history_scrub` 只是换成了守卫看不见的写法（第 11 条）：可达性改为把 Control 经 Task facade 借出的 Task 文件级函数报在借出处，合成样例一条，这条重新登记为例外，G4 实数 6；在真实源码上再借出一次即 6 → 7 被拒。`ReleaseEffects` 不再整体登记为能力（第 9 条）：守卫支持按字段登记（`file:Container.field`，合成样例一条：同一容器里登记的字段放行、另一个仍报），只登记两个纯叶子，G3 实数 19。PR 正文与第 11、12 条的说法跟着改。
2. **P3-1：** 「释放函数要 `ScrubbedOutsideTask` 才调得了」不成立（谁都能造一个，函数也不读它），删掉这个参数与这句说法；顺序由两条用例钉住（第 8 条）。
3. **P3-2：** 补 Control 级用例：一个静止 Task 的已退休凭据先在 Workspace 投影与 Schedule 定义里被清洗，之后才不再是已知凭据。变异检查：去掉 `retireTaskCredentialOutside` 里的外部清洗，用例失败。Schedule 拒绝那一支在这个夹具里走不到：凭据已知时 Schedule 的协调先遮住了内存里的值，准备释放时没有东西可拒，这与 main 相同；那一支由 Task runtime 的用例钉住。
4. **P3-3：** S7 表补两行。消息交接的创建（CLT）：确认写入失败而回滚、以及创建成功，Task 都拿交接给的模式，默认值都不变；变异「记住时不看来源」让它失败。「记住之后回滚」：新 Task 流程在 `openTask` 之后经公开命令走不到回滚（它的历史写入是 best-effort），改为 Task runtime 用例（桩 Agent 端口，开成功后回滚：新 Task 恢复原默认值，交接与定时任务从不动它）；变异「回滚不恢复默认值」让它失败。
5. **P3-4：** `deleteTask` 边角的错误码变化写进「有意改变的行为」。
6. **P3-5：** 为搬文件新开的 `pub`（`reserveTaskSlot`、`takeTaskId`、`peekTaskId`、`recordPermissionAnswer`）改回 `Runtime` 的私有方法；`create.zig` 用文件级的 `reserveCreateSlot`、`takeCreateTaskId`、`peekCreateTaskId`（照 `findTask` 的做法），`session.zig` 直接调 `permission.zig` 的函数。
7. **P3-6、P3-7：** 第 9 条的理由改准；第 16 条记下代价与绊线。

**审查后的测试（Windows，合入 main `a28469d6` 之后）：** 全量原生（同上两条命令）：分发更新检查通过；测试图 344/344 个 step，用例 3340/3362 通过、22 个跳过。其中 `control_lifecycle_test` 238/238，Product Control 369（2 个跳过），Task runtime 74，MCP 互通 98，Bridge 94，App 343（3 个跳过）。合并后先单独跑过 Task runtime、Control 与 lifecycle：903/905 通过、2 个跳过。`npm run test:node` 2235 条：2225 通过、10 跳过、0 失败。`format:check` 通过。新守卫与新用例的变异检查都让它们失败（见上各条）。

##### S7 创建

- **内容：** 创建准入的判断进 Task（`task/create.zig`）：审批模式→权限 profile 与评审委托、MCP 被拒时去掉 MCP 重开一次、名额压力、新 Task 默认审批模式（Control 字段 `default_approval_mode` 移入 Task 集合，`PA` §2.2 对应句改写）；Skill 回答 `pinCatalog`、`grantsFor`，取代 3 份拷贝；`prepareScheduledAdmission` 中 Task 的判断同样走 Task，编排留在 Control。
- **安全网：** `CLT` 创建类、`first-task-flow.test.mjs`、`new-task-model-selection.test.mjs`、Schedule 启动用例。
- **要改写法的测试：** 无（都经公开的创建命令）。
- **有意改变的行为：** 无。

##### S8 删除、会话与凭据释放

- **内容：** `deletion` 单元提 `commit_removal` 需求（取代 `commitTaskRuntimeWithoutTask` 在回调里做跨 Workspace/历史/Skill 的提交）；提交成功后物理移除记录在 Task 的 `settle` 里，删 checkpoint/文件变更/附件 blob 作为返回的叶子 effect。`release_session_fn` 与 `SessionReleaseEffect`（`TR:1196`，本片独占，S4 不碰）去掉：删除与 Workspace 移除时关 Session 是 Task 自己的动作（Task 命令里用自己的关闭 worker），不再经 Control 回到 `beginDetach`。`redact_all_fn` 改为需求 `retire_credential`（§1.2）：**先清洗、后释放**，顺序与今天一致——Task 报告待退休的凭据（仍在已知集合里），Control 让 Schedule 准备释放、清洗 Task 以外的投影，Task 在 `settle` 里清洗自己的投影与保留历史，最后释放。外部评审指出方案早先写成了「先释放、再清洗」，那会出现凭据已离开已知集合、投影里还留着明文的窗口，已更正。**钉住顺序**：(1) 类型——Task 的释放函数只接受 `retire_credential` 结果里的 `scrubbed_outside_task` 值，拿不到这个值就调不了释放；(2) 测试——一个同时出现在 Task 投影、Schedule 内存与 Workspace 投影里的凭据，在释放发生的那一刻断言三处都已清洗、且释放之前 `containsKnownCredential` 一直为真；Schedule 拒绝准备时断言凭据保持持有、未清洗也未释放。
- **安全网：** `CLT` 删除与工作区移除组（`:9408` 等）、`TR` 删除用例。
- **要改写法的测试：** `CR` 中构造 `ReleaseEffects` 的 2 个用例。
- **有意改变的行为：** 无。
- **守卫收紧：** G3 剩余事务字段清零，只留允许清单里的叶子能力。

#### S9（单列）增量历史提交（触发式）

- **开工条件：** PR 2a–PR 4 已合并（S3–S8 完成后，Task 的 durable 子记录只由各自模块的访问器写）；并且 #530 给的重新评估条件成立（真实用户的提交中位数约 25 ms、Windows 上约 10 MiB，或审批闭环等待在 Run 时长里可见）。条件不成立就不做。
- **内容：** §1.5「增量提交」三条结构：访问器取得 durable 子记录时记下身份，`step`/`settle`/命令/`applyEvent`/`reconcile` 在返回值里带 `DurableChanges`；写入器合并集合，Repository 只编码、比较报出的行；任何没有精确集合的 durable 变化把本次提交置为全量。启用顺序：先事件路径（`applyEvent` 今天就返回 Task 与 Run 身份，是 #530 的热路径），再命令与 `settle`，最后生命周期协调。凭据扫描在凭据集合未变时只扫报出的行（#530 的 D2）。
- **安全网：** 测试构建的核对模式（每次提交另做全量比较，实际变化不在集合里即失败）让全部 Product 测试都成为漏标检查；`history_schema_test.zig`；#530 的探针补丁复测（不作 CI 门槛）。
- **要改写法的测试：** 用计数持久化替身断言「提交次数」的用例（#530 第 ① 步新增的那批）若断言候选内容，改为断言报出集合与候选一致。
- **有意改变的行为：** 无（相同的 canonical 结果，提交更便宜）。若核对模式在某条路径上发现漏标，那条路径保持全量，不带着漏标启用。
- **边界：** 核对只覆盖测试走到的路径，崩溃时漏报的变化会丢；`projectHistory`、`validate(state)`、凭据集合变化时的整库扫描仍是 O(全部历史)；`vacateOrder`、`redactProjectionsNoFail` 一次改多个 Task，必须报全或置全量（§1.5「S9 的边界」）。

#### PR 5：Schedule 与 MCP（S10 + S11）

- **时机：** PR 3 合并后。#527 已合并：S11 的 Renderer 改动按 `frontend/src/contracts/`（合同与 fixture）、`frontend/src/services/`（通信层）新目录做。
- **提交：** S10（特征测试：定义校验与触发结果的表 → 纯搬动：`control/schedule_bridge.zig` → 结构改动 → 有意行为变化：restore 收紧）→ S11（特征测试 → 纯搬动：`control/coordinator_ports.zig` → 结构改动 → 有意行为变化：原因码、`renameMcpServer` 筛查）。

##### PR 5 实施记录（12-15，基于 main `2b69d1b2`，测试前合入 main `40eb2ed7`）

**提交：** S10 特征测试（定义校验与顺序、restore 收什么、手动与定时触发的结果）→ S10 纯搬动 `control/schedule_bridge.zig` → S10 结构改动：触发两段、封闭的触发结果、定时启动的绑定计划归 Task、`Limits` 进 Schedule、`canRun()` → S10 有意行为变化：restore 收紧 → S11 特征测试（每种状态的诊断、rename 不筛查）→ S11 纯搬动 `control/coordinator_ports.zig` → S11 结构改动：安装释放、operation id、公开字段归 MCP，诊断成封闭枚举（线上文本不变），两个 MCP 端口的封闭错误集合 → S11 有意行为变化：原因码与 rename 筛查 → 文档。每个提交单独编译，相关测试单独通过；两个纯搬动提交只有机械改动（转发、`self.f(` → `f(self, `、`pub`、别名）。

**和方案不一致的地方（按代码做，理由）：**

1. **「下一次驱动执行」改为「Schedule 返回之后、同一个顶层调用里执行」。** Schedule 的触发只在持久 claim 之后把这次 occurrence 记成内存里的 `pending_launch`（已 claim、未启动）并返回；Control 在 Schedule 的调用返回后立刻执行启动（lifecycle 里紧跟 `onTimer`，手动运行紧跟 `runNow`），再 `settleLaunch` 交回。没有推到下一轮唤醒，理由两条：手动运行的 Bridge 命令要回 Task id（推迟就是 wire 变化）；`settleLaunch` 用 claim 时预留的候选存储收尾（预留是为了「Task 已经启动后不会因分配失败留下没收尾的 claim」），claim 与 settle 之间不能让别的 Schedule 调用改它的存储。启动期间唯一会改 Schedule 的是凭据准备（`prepareCredentialRedaction`），它与今天一样发生在 claim 之后、settle 之前，settle 提交时按已知凭据再清洗一遍，结果不变。崩溃落在 claim 与 settle 之间，沿用今天的 `interruptClaimedOccurrences` → `rejected/host_interrupted`，不加持久字段。G4 的 `schedule_launch` 例外清零：启动不再是所有者回调，回调里再调启动会被 G4 报出整条路径（真实源码上试过一次）。
2. **触发结果的封闭集合。** 预检的事实是 `ready | wait | retry(unavailable | execution_changed) | out_of_memory`：Control 的预检只可能得到这几种（`validateScheduledLaunch` 的错误集收窄为 `OutOfMemory`、`ExecutionUnavailable`、`ExecutionGenerationMismatch`，原来 `retry` 里的 `ExecutionInUse` 走不到）。手动运行没启动时 Schedule 返回自己声明的 `TriggerError`（含 `ScheduleAdmissionWaiting`、`ScheduledTaskPreflightUnavailable`、`ScheduledTaskExecutionChanged`），Control 换成与原来相同的 Bridge 错误；启动失败的原因由 Control 自己保留，Schedule 只记 `FailureReason`（`TaskLaunchFailure.cause` 删除）。Schedule 的测试桩改成两步（`testRunNow`、`testOnTimer`），用例断言不变；「预检只看类别不看不透明原因」那条改为四个封闭类别（原因已经不存在）。
3. **定时启动不再调 `prepareTaskBinding`（PR 4 记录第 9 条）。** Control 只取 Models 与 Account 的事实、在计划要装东西时解析候选（`gatherOccurrenceBinding`）；计划、续期与失败记账在 Task 的 `startOccurrence` 里（`adoptOccurrenceBinding`，与 Run 准入用同一个 `adoptCandidate`）。新表「定时启动的绑定计划与 compact 一致」逐行对照 S6 的六行；变异（Task 跳过续期）让它失败。顺序上的差别：被挡住的计划原来在准备 Run 资源之前报错，现在在之后（资源准备不改状态、不写日志）；对刚建好的 Task 计划总是 `keep`，被挡住与资源准备失败同时发生走不到。手动 compact 仍用 `prepareTaskBinding`（compact 不在 PR 5 的范围，它的单元还没进协议，`startCompact` 仍是「其他」），所以 `adoptBindingCandidate` 留在 G1。
4. **建 Task 与开 Run 没有合成一个 Task 命令。** PR 2a 第 10 条留下的「建 Task 仍是单独调用」：两步现在都在 Schedule 返回之后、各自是 Task 的命令并由 `PreparedScheduledAdmission` 一起回滚；合成一个命令要把创建的全部准入输入与 Run 资源一次交给 Task，不在本 PR。
5. **定义规则与报错顺序。** `Limits` 加标题与指令上限；Store 的 create、update 自己规范化并检查（`normalized`），restore 用同一组函数检查（`keeps`）。Control 的 `scheduledTaskDefinition` 仍按原来的顺序调用 Schedule 的规范化函数（标题 → Workspace root → recurrence → 指令），只为几处同时出错时报的还是同一个错（S10 表钉了顺序）；规则与上限都在 Schedule。
6. **restore 的收紧只看规则本身。** 超长、标题含控制字符、超长指令被拒，整库进入既有的显式恢复；首尾空白不要求已去掉（规则允许，旧文件可能有）。上限自 8 月起未变，Control 从 8 月起就先去空白再检查，所以 Control 写过的文件都满足。
7. **G1「其他」仍是 60，不是 ≤ 36。** 方案列的 Schedule 六个（`startOccurrence`、`notePlanDues`、两处续跑闸门与确认、`continuations`、`startUnattendedWaits`）没有动：`startOccurrence` 交出 `PreparedRun`（G1 不把交出 Task 记录的命令算作命令），其余是 lifecycle 每轮按 Schedule 事实协调 Task，要做成协议单元或事实，不在 S10 的内容里。方案估的 36 还假定前面各 PR 已经清掉别的「其他」，实际没有（见 PR 3、PR 4 记录）。
8. **MCP 的三份错误分类表。** 现在都在 Task 里（`task/create.zig` 的重开、`run_admission` 的 MCP 处置、`recovery_job` 的恢复映射），是 Task 自己的处置，PR 2a、PR 4 已移走；本 PR 不动。
9. **两个 MCP 端口的封闭错误集合是 MCP 自己的错误。** `McpManagementError = mcp.Error || mcp_contract.Error`。Control 方法原来用 `@errorCast` 并进 Control 的大错误集，现在直接返回；编译器查出的两个集合外的名字都是 MCP 的：撞上正在跑的刷新（`McpManagementBusy`，并进 MCP 的 `Error`）与写入器的输出缓冲（`std.Io.Writer.Error`，同上）。OAuth 端口与管理端口共用两个适配函数，所以一起收紧。
10. **原因码与 wire 往返。** MCP server 的 `safeDiagnostic`（英文句子）改为 `diagnostic`：19 个原因码之一或 null（`docs/renderer-bridge-contract.md`）。两端共用 `frontend/src/contracts/__fixtures__/mcp-diagnostics.fixture`：Zig 侧经 build 选项嵌入，断言 `view.Diagnostic` 与它逐项相同、真实运行时投影写出的码都在其中（S11 表 11 行）；Renderer 侧断言合同的 `mcpDiagnosticValues` 与它相同、解码器接受每一个码而拒绝旧句子、MCP 页面对每一个码在中英文下都显示文案而不是码本身。变异检查：页面直接显示码、删掉一条中文文案、fixture 删掉一项（两端同时失败）。

**特征表：** S10 `CR`「a Scheduled Task definition's checks and their order on create and update」（14 行加 4 行无 root）；Schedule「a restored definition Control never writes」（行为提交翻转三行）；`CLT`「what a scheduled trigger answers and records for each launch outcome」（手动与定时各 4 行：启动、Session 名额满、历史写不进、上一次还在跑）。S11 MCP runtime「what a server's diagnostic says in each state」（11 行，行为提交改为原因码）；`CR`「a rename's display name and the known credentials」（行为提交翻转）。

**有意改变的行为：**

1. restore 拒绝超长或标题含控制字符的定义（第 6 条），整库进入显式恢复；没有单条隔离。
2. MCP 诊断改为原因码，中文界面不再显示英文；英文文案也由 Renderer 给出，措辞与原来 Product 的句子略有不同（表见 PR 正文）。
3. `renameMcpServer` 对显示名做与其他写入一样的凭据筛查：含已知凭据的名字被拒（`rejected`），不再保存。

**守卫前后（合入后的 main `40eb2ed7` → 本 PR，实数）：** G4 到 reentry root 0 条，登记例外路径 6 → 1：Schedule 启动 5 清零，只剩 `history_scrub` 1；G3 Task 回调 19 → 19，新增 Schedule 的 G3（`TaskEffects` 按字段登记，计数 0）；G5 43 → 42；G1 Control 调用的 Task 方法 187 → 187，Port 命令 28、查询 90、协议 9、其他 60 都不变；G6 字段 79 → 79、错位 3 → 3。分支点 `2b69d1b2` 上 G1 是 184（26 / 89 / 9 / 60）、字段 77，与上面的差额都来自合入的 Office #581。真实源码上种过违例、确认被拒后撤回：`TaskEffects` 加回 `launch_fn`（Schedule G3 0 → 1）；Schedule 的所有者回调里直接调启动（G4 报出到 `task.startOccurrence`、`task.openTask` 等的完整路径）。

**测试（Windows，合入 main `40eb2ed7` 之后）：** 全量原生（`npm run test:native` 的两条命令，PowerShell 里经 `cmd /c` 跑）：分发更新检查通过；测试图 349/349 个 step，用例 3370/3393 通过、23 个跳过。其中 `control_lifecycle_test` 239/239，Product Control 379（2 个跳过），Task runtime 81，Schedule runtime 67、persistence 20、state 15，MCP runtime 58、view 5，MCP 互通 98，Bridge 95，App 344（3 个跳过）。`npm run test:node` 2261 条：2251 通过、10 跳过、0 失败；Renderer 类型检查与生成 wire 的核对通过；`format:check` 通过；两个守卫脚本通过。各提交单独跑过的：Schedule 全部、Task runtime、Product Control、MCP runtime 与 view、MCP 互通、lifecycle 里名字含 schedule 的 37 条与两张 S10 表。第一次全量查出 OAuth 端口的几个测试桩仍返回集合外的错误（`UnexpectedCall`、桩里的测试断言），已改为集合内的错误并入 S11 的结构提交（未推送过）。变异检查都让用例失败：Task 跳过定时启动的续期（S10 绑定计划对照表）；`settleLaunch` 不再重排定时器（Schedule 的定时用例）；restore 不查规则（S10 restore 表）；页面直接显示原因码、删掉一条中文文案（MCP 页面的 fixture 用例）；fixture 删掉一项（Zig 的「编码即 fixture」与 Renderer 的合同、页面用例同时失败）；去掉 rename 的筛查（rename 表）。

##### S10 Schedule

- **内容：** `Limits` 增加标题/指令上限，规范化与 recurrence 校验在 Store 的 create、update、restore 一致执行；`scheduledTaskDefinition` 只留跨聚合部分（Models 精确选择、Metask 授权、Workspace root）；触发路径的 `anyerror` 改为封闭的启动结果事实，`error.ScheduleAdmissionWaiting` 进声明的错误集；`canRun()`。 **触发改两段（§1.2「其他 owner 调进 Control」）：** `triggerOccurrence` 在 claim（durable）之后只登记「要启动」并返回；驱动执行 `scheduled_launch` 需求——Task 在自己的事务里创建并开 Run，写入器做 required 提交——再把结果交回 `schedule.settleLaunch(occurrence, outcome)`。今天在 Schedule 事务中途经 `prepareTaskCredential` 回到 `schedule.prepareCredentialRedaction`（`CR:3371-3375`）的重入随之消失。审批第 8 步的 `yield` 同样改为登记。PR 2a 登记的 Schedule 两条例外（启动、`yield`）在这里清零，G4 的例外归零。Schedule 的 occurrence 多一个只在内存里的中间态（已 claim、待启动）；崩溃时沿用今天的 `interruptClaimedOccurrences` → `rejected/host_interrupted`，不新增持久化字段。
- **有意改变的行为：** 磁盘上超长或含控制字符的定义，restore 时与今天其他非法条目同样处理——`restoreItem` 拒绝（`src/product/schedule/state.zig:442-455`），整库进入既有的显式恢复。这是收紧：Control 从来写不出这样的定义，只有手改文件或旧开发版会遇到；Schedule 目前没有「单条隔离」语义，这里不新增。
- **安全网：** `src/product/schedule/` 的 95 个用例、`scheduled-tasks.test.mjs`、`CLT` 定时任务组。
- **要改写法的测试：** `schedule/runtime.zig` 的 `TestEffects` harness（触发路径的返回类型从 `anyerror` 改为事实集合），用它的用例断言不变。

##### S11 MCP

- **内容：** 1.4.4 的「要搬回」全部；`McpManagementPort` 改封闭错误集合；视图诊断改原因码，Renderer 按原因码出中英文（删掉 `McpPage.tsx:1700-1704` 的字符串匹配）；改写钉住 Control 实现的 guard `:3601-3606`。
- **有意改变的行为：** 中文界面不再显示英文诊断；`renameMcpServer` 补上凭据筛查（今天含已知凭据的名字会被接受）。
- **安全网：** `src/product/mcp/` 的 144 个用例、`test-product-control-mcp`、`mcp-page.test.mjs`、`mcp-configuration-input.test.mjs`。
- **要改写法的测试：** `mcp/view.zig` 断言英文句子的用例改为断言原因码；`scripts/mcp-page.test.mjs:2183` 至今用的是 Product 已不再输出的旧句（这也是缺陷没被发现的原因：两侧各测各的字符串），改为与 Host 共用的原因码 fixture。

#### PR 6：Skill 初始目录与 Attachment 来源、小 owner 收口、收尾（S12 + S13 + S14）

- **时机：** PR 4 合并后（S12 用 PR 2a 的协议；S13 无依赖）。
- **提交：** S12（特征测试 → 纯搬动：`control/files.zig` → 结构改动 → 有意行为变化）→ S13（同样四步）→ S14 收尾（纯搬动：残余 → 文档与守卫）。

##### S12 Skill 初始目录与 Attachment 来源

- **内容：** `syncInitialAutomaticCatalogsNoFail` 改为 Task 的初始目录单元（`markInitialCatalog` 删除）；Automatic Workspace `authorized` 的三处写入收成一个 Control 函数；`reference_inputs` 移进 Attachment 条目，`Forward.complete` 改为 staging 完成前的有效性谓词；`file_readers.zig` 改为接收窄能力而不是 `*Control`。
- **有意改变的行为：** `borrowTaskInput` 的 0 个附件错误与 Attachment 一致（`EmptyBatch`，今天 Control 报 `TooManyFiles`）。staging 的来源校验提前到 Attachment 置 `ready` 之前，Renderer 收到的结果不变（今天的撤回发生在交给 sink 之前，`CR:2473-2495`）。
- **安全网：** `attachment.zig` 31 个用例、`CR` 附件与引用组、`CLT` 附件交接组、Skill 初始目录用例。
- **要改写法的测试：** `CR` 中读 `reference_inputs` 的 2 个用例。

##### S13 小 owner 收口

- **内容：** Workspace 新增 `directoryManageable`、`projectAvailable` 并替换 6 份拷贝（改写 guard `:2493`）；权限评审准备结果带类型、预算归 review 模块；Inbox、Update、Office 组件、用户指令按 1.4.8 收口。
- **要改写法的测试：** 无（今天没有测试直接读写这些私有字段）。
- **有意改变的行为：** 评审「参数含凭据」与「不可用」分开记录（只影响诊断原因，不影响审批结果）。
- **安全网：** `CR` 中 Workspace、Skill 管理、评审、Inbox 交接、Update、Office 组件的用例；`permission/review.zig` 18 个用例；`inbox.zig` 54 个；`update.zig` 20 个。

##### S14 收尾（不再单独做大搬家）

- **内容：** 前面各 PR 已经把各自负责的代码搬进新模块（§5），这里只处理搬完以后真正的残余：`control/limits.zig`（`Limits`、持久化上限、快照预算）与 `CR`、`TR` 中仍不属于任何模块的零散声明；`PA` §1（协议与 Control 契约）、§2.2、§4.1 定稿，`PA:16` 的聚合列表补上 Attachment、权限评审、Office 组件、用户指令，`PA:874` 改正；棘轮常量换成允许清单（G1 的 Port 方法清单、G3 的能力结构清单、G6 的字段清单定稿），删除被新守卫完全覆盖的旧正则（`architecture-boundaries.test.mjs:50-96`）；删除本文件。
- **证明：** 残余搬动单独一个提交，以 `git diff --color-moved` 与全量测试证明不改逻辑；文档与守卫各一个提交。

### 4.3 防回退的架构守卫

现有守卫的问题（§2.6）是「记住旧写法」，第一版原型也犯了同样的错。新守卫按三种机制写，**不按名字匹配用法**：

- **编译期类型**：让违规写不出来或编译不过（Port、`ExecContext`、类型来源检查）。Zig 可以在 comptime 遍历 `@typeInfo` 的字段与函数签名、用 `@typeName` 得到类型的声明模块，所以「从某个类型可达的所有类型」能在测试里算出来。
- **语法树**：用 Zig 自带的 `std.zig.Ast` 解析源码，按节点种类判断（函数类型、字段访问、调用），不看标识符长什么样。
- **可达性**：在语法树上建同包调用图，判断某类入口能不能到达某类函数。锚点（如驱动入口、生命周期同步）用声明上的标记注释识别，改名不影响。

名字只出现在**登记清单**里（哪些类型是能力、哪些字段属于哪类），清单本身是评审的对象；新增一项要改清单。

| 守卫 | 机制 | 合成违规（换写法也必须被拒） | 今天的基线 |
|---|---|---|---|
| G1 Task 端口与出口 | 编译期：Port 是 Task `Runtime` 的公开方法面（PR 2a 实施记录第 3 条）。执行期可变函数是 `task/run_admission.zig`、`task/input_queue.zig` 的文件级函数，Control 的模块拿不到：`build.zig` 只给它 Task facade，Zig 拒绝导入模块目录外的文件；语法树守卫 `imports` 防 `build.zig` 把内部模块递给 Control。Control 调用的每个 Task 方法按接收者解析后在 `control/ownership.zig` 的 `task_port` 登记类别（Bridge 命令、`*const` 查询、协议入口、迁移期其他），未登记即失败；comptime 检查前三类方法签名可达的类型里不出现 Task 的记录类型，查询的接收者是 `*const`、命令与其他是可变的。语法树：`src/product/task.zig` 的 `pub` 出口按清单登记（今天它已不导出 `state`/`policy` 等模块，`architecture-boundaries.test.mjs:3009-3012`；新守卫把清单写全，包括 `SendInputReason` 这类决定类型不再出口给 Control） | 在 Control 里 `@import("product_task_state")` 或 `@import("../task/state.zig")`：编译失败；调一个未登记的 Task 方法：登记测试失败；在 `task.zig` 加 `pub const internal = @import(...)`：出口清单测试失败 | Control 调用 207 种 Task 方法（PR 2a 后 199：命令 26、查询 91、协议 9、其他 73；PR 2b 后 192：命令 26、查询 89、协议 9、其他 68；PR 3 后 187：命令 26、查询 88、协议 9、其他 64；PR 4 后 184：命令 26、查询 89、协议 9、其他 60；Office #581 合入后 187：命令 28、查询 90、协议 9、其他 60；PR 5 后不变） |
| G3 回调形状 | 语法树：`task/*.zig` 非测试代码里，**任何**函数类型（字段不论命名、函数参数、类型别名、局部类型）只能出现在登记的能力类型里；参数形式的回调一律违规 | 参数传入的回调；不以 `_fn` 结尾的字段；藏在类型别名后面的函数类型（三种都已在原型上验证被拒，见下） | 55 处（原型实测：46 个函数类型不在登记能力类型里 + 9 个参数回调） |
| G4 唯一驱动、执行表不可重入、其他 owner 只登记 | 编译期：执行表函数签名是 `fn (*ExecContext, Need) Outcome`，comptime 检查 `ExecContext` 可达的类型里没有 Task 与 Control 的 `Runtime`：它只持不透明句柄，`control/exec_resources.zig` 为每个所需的 Control 函数写一行转发，是唯一读句柄的文件（语法树守卫 `handle`）。可达性：在 `src/product/control/` 的同包调用图上（按接收者类型连边，跟别名、`anytype`、`@field`、取函数值、局部容器），从执行表函数、从登记为「其他 owner 回调入口」的函数（Schedule `TaskEffects` 适配、Task 叶子 effect 适配）出发，到达不了带 `guard: reentry-root` 标记的声明（`drive`、`syncLifecycle*`、Bridge 命令入口），也到达不了接收者可变的 Task 公开方法 | 执行表函数调用一个辅助函数，辅助函数再调 `self.syncLifecycle()`：可达性检查报出整条路径；Schedule 适配器里直接调 Task 命令：报违规（登记的例外除外，见下文棘轮阶段表） | PR 2a 生效；例外按棘轮阶段表，PR 5 清零 |
| G5 不读聚合内部 | 编译期：Task 查询返回的类型只来自 `task/protocol.zig` 的事实类型（`@typeName` 来源检查），不含已装 binding 等内部记录，Control 拿不到就比较不了。其他聚合：Control 只经各自的 facade 持有聚合（G6 检查字段类型），facade 唯一的内部字段名由守卫从 facade 的声明里读出，`src/product/control/` 任何对它的访问都是违规——经局部别名访问也一样，因为锚点是字段而不是变量名 | `const b = facts.installed.?; if (b.protocol != x)`：查询类型里没有 `installed` 的内部字段，编译失败；`const m = &self.mcp; _ = m.inner.state.management;`：语法树报违规 | 今天按字段路径统计约 29 行（`CR:8853`、`9887-9890`、`12113`、`4771`、`11502`、`11221`、`11352` 等）；facade 随各聚合所在 PR 引入，未引入前以该数为棘轮 |
| G6 Control 状态 | 编译期：comptime 遍历 Control `Runtime` 的字段，每个字段的**类型**必须在登记清单里归类（组件、lane、facade、跨聚合不变量）；同类型的新字段也要登记 | 新增 `approval_history_dirty: bool`，或改名为 `x_dirty: bool`：都是未登记的 `bool` 字段，测试失败 | 79 个字段（main `e949cb88`，含 #535 新加的 `event_history_pending`、`slow_history_commits`），S0 全部登记归类 |
| G7 结果只含事实 | 编译期：comptime 遍历 `Outcome` 的全部可达类型，每个类型的声明模块必须是该事实的 owner（Models、Account、Agent、MCP、Workspace、写入器）或 `task/protocol.zig` 的中性事实类型；声明在 `task/state.zig`、`task/policy.zig` 的 Task 决定词汇（等待原因、失败原因、处置）一律拒绝。**不是禁词表**：`BindingResult` 里的 `authorization_wait`、`authorization_stop` 声明在 Account 的合同里，属于事实，允许。语法树：标记为 `guard: disposition` 的函数里的 `switch` 不许有 `else` | 在 `RestoreRefusal` 里加 `wait: InputWaitReason`，或在 `protocol.zig` 里写 `const Reason = task_state.InputWaitReason;` 再用别名：类型来源都是 `task/state.zig`，被拒；`dispose` 里加 `else => .fail`：语法树报违规 | PR 2a（S3）生效 |

**G8：Control 不随产品能力变胖（外部评审列为本轮最重要的验收项）。** 机器检查，三个棘轮只许下降，外加两条形状规则：

| 指标 | 怎么数 | 规则 | 今天（main `e949cb88`） |
|---|---|---|---|
| Control `Runtime` 字段，按 G6 的类别 | comptime 遍历字段，按登记清单归类 | 「聚合状态」「聚合策略」两类**必须为 0 且只许保持 0**；「组件/facade、lane、跨聚合不变量、发布状态」四类允许因新能力增加，但每加一个要登记类别并在 PR 正文写理由 | 79（未分类；PR 1 的 S0 全部登记，同一 PR 里写入器收走 7 个） |
| Control 调用 Task 的方法，按 Port 的类别 | 编译期：Port 的方法清单（G1） | 「查询」「协议入口」与迁移期的「其他」只许下降；「命令」允许随新的 Bridge 命令增加，但每个命令入口必须是**薄的**（下一行） | 207 种（迁移完成时「其他」为 0） |
| Task 的回调 | 语法树（G3） | 登记能力类型之外的函数类型只许下降，S14 时为 0；能力类型清单增加要评审 | 55 处 |
| 命令入口的形状 | 语法树：Control 里标记为 `guard: command` 的函数体只能包含停机检查、请求形状校验（长度、已知凭据）、**一次** Port 命令调用、`drive`、发布 revision，不能有分支到聚合事实的判断 | 违反即失败 | PR 2a 起生效 |
| 其他 owner 的回调入口 | G4 的可达性 | 只登记、不执行；例外只许减少 | PR 2a 起按棘轮阶段表，PR 5 清零 |

为什么「调用 Task 的方法数」不能一律只许下降：新的产品能力往往就是一个新的 Bridge 命令，它在 Task 上多一个命令、在 Control 上多一个转发入口；若总数也只许降，就只能把所有命令走一个通用分派——`PA:24` 明确不建通用 command bus。所以命令单列：允许增加，但入口必须是薄的，策略进不了 Control。同理，新增一个聚合需要在 Control 上多一个 facade 字段，这是组件类，不是 Control 变胖。Control 生产代码行数只作为每个 PR 正文里的报告数字，不作门槛（命令入口本身会随能力增加）。


原 G2（「Control 不得出现决定词汇」）不再单列：它原本是按名字写的；在 (b) 之下 Control 不需要构造任何 Task 决定值，G1 的出口清单让它拿不到这些类型，G7 让结果类型里没有它们，两条合起来是结构性的。

扫描与检查范围是整个 `src/product/control/`（包括今天不在任何 guard 范围内的 `file_readers.zig`、`media_source.zig`、`file_action.zig`）与 `src/product/task/`；S10 起 G3、G4 同样覆盖 `src/product/schedule/` 的 `TaskEffects`。

**原型实测（写作时在 scratchpad 跑，未改仓库；脚本见附录 A）。** `guard_ast.zig`（G3 的语法树原型，约 140 行，用 Zig 0.16 的 `std.zig.Ast`）：
- 合成文件里，同一个事务回调的三种写法——函数参数、不以 `_fn` 结尾的字段名、类型别名——全部报出；测试块里的回调正确跳过；登记的能力字段放行。
- 对今天的 `src/product/task/runtime.zig` 报出 55 处，与 §2.4 的逐个归类一致（9 个参数回调 `:3260`、`:3392`、`:3789`、`:3801`、`:5733`、`:6242`、`:7073`、`:7818`、`:7835` 全在内），放行 25 个登记能力里的字段。
- 第一版按名字写的原型（`guard-proto.mjs` 的 G2、G3、G5）作废：复核指出 G3 只看 `_fn` 字段、漏了参数回调，G5 换个变量名就过。
- G1、G6、G7 是编译期检查，S0 用同一个测试文件里定义的合成类型证明：把 comptime 遍历写成返回违规列表的函数（不直接 `@compileError`），测试断言「对合成的违规类型返回非空、对合规类型返回空」，这样不需要「期望编译失败」的外部 harness。G4 的可达性检查与 G5 的 facade 访问检查在 S0 用合成源码文件证明，与 G3 原型同一方式。

**棘轮：** 迁移期间每条守卫有一个常量（今天的违规数），每个 PR 只许下降；S14 把常量换成允许清单。两处反向钉住 Control 实现的旧 guard（`:2493`、`:3601-3606`）在 S13、S11 改写；断言两处 `@panic` 存在的旧 guard（`:92-95`）在 S3 改写；被新守卫完全覆盖的旧正则（`:50-96` 其余部分）在 S14 删除。

**棘轮阶段表（每个 PR 合并后的值；数字以开工时的 main 复数为准，这里按 main `e949cb88`）。** 每个 PR 的 CI 把下表那一行写成常量，超过即失败；PR 正文列合并前后的值。

| PR | 生效或收紧的守卫 | 合并后登记的例外 |
|---|---|---|
| PR 1 | S0 落地 G1、G3、G5、G6、G8 的计数守卫，基线：G1 Task 方法 207 种、G3 55 处、G5 约 29 行、G6 79 个字段（全部登记类别）；S1 后 G6 降到 73；新增「只有 `history_writer.zig` 调 `commit*`/`resolveCommit`」。G3 在本 PR 不降：审批三个历史回调改接写入器，回调本身到 S5 才删 | G4 未生效，无例外。若审批第 8 步晚于 PR 1 合并，G3 常量随第 8 步加一（`yield`），注明由 PR 5 收回 |
| PR 2a | G1 的 Port 生效（`startRun` 等离开 Port），按类别登记：命令 26、查询 91、协议 9、其他 73，协议类只由驱动调用；出口清单去掉 `SendInputReason`、`RunAdmission`、`WaitingInputEffects`；G3 57 → 46；G4、G7、命令入口形状规则生效（`runTask`、`runTaskAtBinding`）；旧守卫 `:92-95` 改写为断言驱动绊线存在、`advancing_inputs` 不存在 | 50 条路径（实施记录「审查后的修改」）：`restore_legacy` 25、Schedule 启动 8、审批回调 8、恢复回调 3、释放回调 3、凭据回调 2、历史 Store 凭据清洗 `history_scrub` 1。没有 `yield` 例外：第 8 步的它已只登记并 notify。G3 的 Task 回调数不变 |
| PR 2b | G3 46 → 39（`RecoveryEffects`、`RecoveryAdmissionEffects`、`RestoreCapabilityEffects` 的 7 个函数类型）；G4、G1 减去 `restore_legacy`；G1 查询 89、协议 9、其他 68（删掉 `startRecovery`、`captureModelRebindInputs`、`queueRecoveryHistory`、`modelRestoreAuthority`、`refreshModelRestoreCapabilities`；`releaseIdleSession` 仍由建 Task 的 Session 压力调用，PR 4 收）；G5 63 → 61（修订号与 model id 的比较进 Task；`CR:9890` 的协议比较留到 PR 3）。实施记录见 §4.2 PR 2b | 21 条路径：Schedule 启动 8、审批回调 7、释放回调 3、凭据回调 2、`history_scrub` 1；`restore_legacy` 与恢复回调清零。审批 `start_fn` 适配器指向单一准入，仍计在 G3 里 |
| PR 3 | G3 39 → 30（`ApprovalRecoveryEffects`、`ApprovalEffects` 的 9 个函数类型，含 `start_fn` 适配器）；G1 出口清单去掉 `ApprovalRecoveryOutcome`，查询 88、协议 9、其他 64（方案估 ≤ 56，差额见 §4.2 PR 3 实施记录第 8 条）；G5 61 → 43（四处协议比较与已装 binding 的字段随 Task 的模型事实改用 Models 的词汇消失）。实施记录见 §4.2 PR 3 | 13 条路径：Schedule 启动 7（其中定时启动的续期经 `adoptBindingCandidate` 仍改 Task，PR 5 收）、释放回调 3、凭据回调 2、`history_scrub` 1；审批回调清零 |
| PR 4 | G3 30 → 19（删除、Session 释放与退休参数的回调 9 个；`ReleaseEffects` 的两个纯叶子按字段登记，`CredentialSource` 登记为能力；`ReleaseEffects` 另两个与三处写入回调仍计入，见 §4.2 PR 4 实施记录第 9、12 条）；G6 字段 78 → 77（`default_approval_mode` 进 Task 集合），错位类 4 → 3；G1 查询 89（默认审批模式进 Task 后 Control 要问它，实施记录第 3 条）、协议 9、其他 60（方案估 ≤ 42，差额见第 13 条）；G4 释放回调、凭据回调清零，可达性认 `@as(*T, …)` 的接收者，Control 经 facade 借出的 Task 函数报在借出处。实施记录见 §4.2 PR 4 | 6 条路径：Schedule 启动 5（7 → 5，S7 把名额压力与 MCP 重开收进 Task）、`history_scrub` 1（等历史 Store 的凭据合同） |
| PR 5 | G4 的 Schedule 启动例外清零（触发改两段），登记例外路径 6 → 1（只剩 `history_scrub`）；G3 扩到 `src/product/schedule/`（`TaskEffects` 按字段登记，0）；G5 43 → 42（MCP 安装释放不再读原始注册表）；旧守卫 `:3601-3606` 改为断言刷新作业、新鲜度与计时器归 MCP；G1「其他」仍 60（方案估 ≤ 36，见 §4.2 PR 5 实施记录第 7 条）。实施记录见 §4.2 PR 5 | 1 条路径：`history_scrub`（等历史 Store 的凭据合同） |
| PR 6 | G5 减去 Workspace、Inbox、Update 等小 owner 的内部访问（如 `CR:4771`、`11502`、`11352`），G5 归零；G1「其他」0：余下 36 个（事件排空 9、关闭 8、身份与加载 5、历史页与保留记录 5、compact 与 UI 回应 2、输入回执与结算 5、初始目录 2）归入命令、协议或查询，或随所属单元移走；旧守卫 `:2493` 改写；所有常量换成允许清单（G1 的 Port 方法清单、G3 的能力类型清单、G6 的字段清单），删除旧正则 `:50-96` 的其余部分 | 无 |
| S9 | 不改守卫数；新增测试构建下「报出集合 ⊇ 全量 diff」的检查 | — |

**驱动入口的绊线：** 保留一个深度标志的 `@panic`。理由：Schedule 的 effect、Application coordinator 的端口都是经 `*anyopaque` 的函数指针进入 Control，可达性检查看不到动态调用路径；这一行在 ReleaseFast 下也生效，成本是一个 bool。它是最后一道防线，不是机制。

## 5. 文件结构

按职责拆，不按行数拆。不单独做一次文件大搬家：每个 PR 在自己的「纯搬动」提交里把它负责的代码搬进下表的模块，原本无人负责的模块分给最贴近的 PR；PR 6 只处理残余。每个模块对应一个 owner 的一块状态或一种执行职责；测试随它测的逻辑一起走（今天的文件内测试依赖非 pub 声明，不能先集中搬测试）。

### 5.1 `src/product/task/`

| 模块 | 职责 | 来源（`TR` 行） | 由哪个 PR 建 |
|---|---|---|---|
| `runtime.zig` | Task 集合（槽位、id、预算）、`step`/`settle` 分派、生命周期 `reconcile` 入口、命令入口 | `1499-1600` 与各入口 | 逐个 PR 变薄 |
| `protocol.zig` | `Unit`、`Ticket`、`Step`、`Need`、`Work`、`Outcome`、`TaskFacts` | 新 | PR 2a（S3） |
| `policy.zig`（已有） | 增加 `dispose`、`wakeOf`；纯函数 | 已有 1,833 行 | PR 2a（S3）起 |
| `terminal.zig` | Run 记录合法性的纯函数（终态阶段与结果、环境故障、诊断文本、模型错误附属值），Task 接纳与 `persistence.zig` 校验共用 | 从 `persistence.zig` 的 run 校验与 Task 的终态接纳中提取 | PR 1（S2） |
| `input_queue.zig` | 消息接收、等待列表、续跑、重试 | `2830-3943` | PR 2a（S3） |
| `run_admission.zig` | Run/compact 的准备、预留与启动；输入编译 | `4041-4369`、`11461-11924` | PR 2a（S3） |
| `recovery_runtime.zig` | 恢复与重绑状态机（`recovery.zig` 保持纯 policy） | `8269-8800` 与 `9198-9923` 中的恢复部分（`startRecovery`、`syncTaskRecovery`、`syncRebindPreparation`、`finishRecovery` 等；同区间的 `syncOperationRecords` 归 `run_admission.zig`） | PR 2b（S4） |
| `approval.zig` | 审批切换状态机（`approval_job.zig` 保持作业） | `1311-2428` | PR 3（S5） |
| `model_binding.zig` | 模型意图、绑定计划、Metask 凭据续期 | `5051-5120`、`5431-5520`、`5542-5700`、`12102-12135` | PR 3（S6） |
| `create.zig` | 创建准入与回滚 | `2596-2823`、`11238-11272` | PR 4（S7） |
| `session.zig` | Session 让出、detach、关闭 worker | `5132-5251`、`12477-12528` | PR 4（S8） |
| `deletion.zig`（已有 85 行） | 删除状态机全部 | `6361-6442` | PR 4（S8） |
| `permission.zig` | 权限请求、策略回答、授权、评审接纳 | `4474-5044` 中的权限部分（`answerFromPolicy`、`respondUi`、`preparePermissionReview`、`acceptPermissionReview`）、`12827-13232` | PR 3（S5，权限请求与审批共用 profile） |
| `events.zig` | Agent 事件应用、输出与文件变更记录、终态 | `6828-7294`、`10380-11063` | PR 1（S2，终态接纳所在） |
| `projection.zig` | 投影写出与脱敏（与 `view.zig` 合并或并列，PR 2a 搬动时按依赖定） | `7883-8267`、`10061-10355` | PR 2a（S3，投影改用 `TaskFacts`） |
| `checkpoint.zig` | checkpoint 收尾、协调与清理 | `7324-7515` | PR 4（S8，删除与会话关闭时的 checkpoint 清理） |

**子记录先行：** 每个 PR 建模块时，把该子状态的字段从 `task_state.Task` 的平铺字段收成一个子记录（如 `input: InputState`、`approval: ApprovalState`），只有对应模块写它；G1 之外再加一条模块内守卫「只有 `approval.zig` 写 `.approval`」。durable 子记录只经模块的一个可变访问器取得，这是 S9 增量提交可信的前提（§1.5）。11-11 提过的坑：子模块不得各自定义面向 Control 的 Effects，所有对外需求都走 `protocol.zig`。

### 5.2 `src/product/control/`

| 模块 | 职责 | 来源（`CR` 行） | 由哪个 PR 建 |
|---|---|---|---|
| `runtime.zig` | `Runtime` 字段、init/deinit、Bridge 命令入口（薄）、关闭顺序、revision | 余下部分 | 逐个 PR 变薄 |
| `task_driver.zig` | 驱动与执行表、`TaskFacts` 汇集 | `6998-7165`、`6081-6211` 的执行部分等 | PR 2a（S3） |
| `history_writer.zig` | 历史写入器 | `5356-5533`、`6604-6670`、`9939-10066`、`4727-4870` | PR 1（S1） |
| `lifecycle.zig` | `syncLifecycleFacts` 的跨聚合顺序（唤醒后各 owner 的推进次序） | `6882-6996` | PR 3（S5，审批同步是其中最大的一段；等审批第 8 步） |
| `credentials.zig` | 安全代次、已知凭据集合、清洗与脱敏 | `10231-10454`、`10620-10939`、`12463-12577` | PR 4（S8，凭据释放改为返回值） |
| `files.zig`（或 `files/` 目录） | 文件身份解析、文件动作、预览、文件变更 diff、附件引用（今天的 `file_action.zig`、`file_preview.zig` 等之上的编排） | `1959-3127` | PR 6（S12，附件来源与 `file_readers.zig`） |
| `snapshot.zig` | canonical 投影组装与快照读取 | `8019-8571`（Models 编码移到 `models/view.zig`，Account 编码移到 `account_projection.zig`） | PR 3（S6，Models 视图编码同时移出） |
| `schedule_bridge.zig` | Schedule ↔ Task 的启动、预检、观察与翻译 | `9022-9248`、`12274-12330` | PR 5（S10） |
| `coordinator_ports.zig` | 给 Application coordinator 的端口与一行 adapter | `11243-11524`、`12001-12220` | PR 5（S11，`McpManagementPort` 去 `anyerror`） |
| `limits.zig` | `Limits`、持久化上限、快照预算 | `194-290`、`12729-12897` | PR 6（S14 残余） |

`CR` 今天 14,083 行测试随各模块在对应 PR 的纯搬动提交里分走；`TestSupport`（`CR:11612-11999`）随之拆成各模块的测试辅助，PR 6 收掉剩下的部分。

## 6. 和同期工作的关系

| 工作 | 冲突点 | 先后 |
|---|---|---|
| **#530**（每个 durable 事件在主线程整份提交历史；两步小修已合并：#535 一轮排空只提交一次、#536 凭据只扫一遍，main `e949cb88`） | #535 在 Control 上加了 `event_history_pending`、`slow_history_commits` 与排空函数里的一次提交，#536 去掉了 `commitTaskHistory` 的 Control 侧凭据扫描——都在 PR 1 写入器（S1）要收拢的那一片 | **已完成，PR 1 在其上开工**，把两项优化原样收进写入器（§4.2 S1「#535、#536 怎样并进写入器」）：「一轮一次」成为写入器的合并规则，慢提交日志由写入器给自己的提交计时，「只扫一遍」保持由 Store 扫。#530 列给用户定的 `synchronous=NORMAL` 与「崩溃窗口从 1 个事件变为 1 轮」已有决定（保持 FULL，接受按轮），本方案不改。#530 搁置的增量编码，本方案把前提（聚合报出改了哪些记录）写进契约、由 S9 在条件成立时实现（§1.5）；提交移出主线程（#530 的做法 C）不在本方案内，到时与 S9 一起比较 |
| **审批第 8 步**（无人值守定时任务遇到审批；方案已写，`approval-step8-unattended-plan.md`） | Task 的权限等待、Schedule 新增 `TaskEffects.yield`（经 Control 转给 Task，又一个事务回调）、Control 计时器、`syncLifecycleFactsWithScheduleTimer` 的顺序 | **第 8 步先合**，**PR 3**（审批，并把生命周期同步搬进 `control/lifecycle.zig`）与 **PR 5**（Schedule，触发改两段、`yield` 只登记）在它之后。`yield` 是 Schedule 在自己的事务里回调进 Control、再转给 Task 的新路径，按 §1.2「其他 owner 调进 Control：只登记并唤醒」，PR 2a 起它是登记的例外，PR 5 清零。若 PR 1 先于第 8 步合并，PR 1 的 G3 棘轮会拦下 `yield` 这个新增的回调：第 8 步需在同一 PR 里把棘轮常量加一、注明由 PR 5 收回 |
| **#73**（运行中输入默认排队还是插入） | `inputAction` 里 `.submit` 的条件（`TR:3018-3038`） | **建议在 PR 2a 之后做。** PR 2a 把输入 policy 收进 Task 的一张表，#73 只改表；先做 #73 就要在今天的 `inputAction` 与 Control 的分类里各加分支，PR 2a 再搬一次（Q4） |
| **#364**（会话存储：对话内容从 Product checkpoint 移到 Core 会话文件；等 Core 的 transcript 与 import） | 恢复的执行（checkpoint 导入 vs transcript）、删除是否删会话 | **PR 2b 在先，#364 在后。** PR 2b（S4）定下 `restore` 需求与单一准入后，#364 只换执行表里的恢复方式与恢复作业，不动 Task 的准入和协议。本方案不为 #364 预留抽象 |
| **#527**（前端 PR B：合同拆到 `frontend/src/contracts/`，通信层 `bridge/` 改名 `services/`） | 改 wire 的内容单元会碰 Renderer：PR 5 的 MCP 原因码（S11）；Q1/Q2 若改原因；Q6 的单独设计若做，也会加 Task 级字段 | **已合并**（main `a02e35bc`）。以上改动一律按新目录做：合同与 fixture 在 `frontend/src/contracts/`，通信层在 `frontend/src/services/`。本方案的行号基线仍是 `9ec33f29`：到 `a02e35bc` 为止，`CR`、`TR`、`CLT` 都没有变，`architecture-boundaries.test.mjs` 净增约 134 行（R4 安装器退役与 #527 目录改名带来的守卫），文中引用的守卫行号以 `9ec33f29` 为准 |
| `native_sdk_compat` 核对（PR-A #531 已合并）、正式版身份 R4、前端 PR C（#537 已合并） | 不碰 Product 的 `src/product` | 无冲突；#537 只改 Renderer，S11 的 Renderer 改动在它之后的目录结构上做 |

## 7. 方向性问题（12-12 已定）

12-12 用户批准本方案（「按建议定并开工」），7 个问题全部按建议定。每条开头的「已定」写的是决定，原问题与理由保留作记录。

1. **已定：等待（PR 2a，S3）。** **D3：MCP 配置正在应用时，给需要恢复会话的 Task 发的消息，等还是失败？** 今天直接失败为 `admission_failed`（用户要手动重发），审批切换遇到同样情况会等待。**建议等待。** 理由：`PA` §2.2「瞬时时序拒绝保留等待」；这个阻塞有确定的唤醒（apply 结束）；与审批一致。（#526 方案 §8 的同一问题，尚未定。）
2. **已定：PR 2b（S4）保持失败 `session_releasing`，行为不变；「改为等待」以后单独出小方案。** **Session 名额满、正在让出别的 Task 的空闲 Session 时，排队消息是失败还是等待？** 今天按 `renderer-bridge-contract.md:218` 失败为 `session_releasing`，审批恢复遇到同样情况会等待（`CLT:14700`）。**建议 S4 先保持失败（行为不变），把「改为等待」作为单独的小 PR 在 S4 之后做。** 理由：改它要同时改 Bridge 合同和 Renderer 文案，且让出可能失败（`session_close_failed`），等待需要再定一个上限；不应混在结构迁移里。如果你倾向统一为等待，我在 S4 之后出这个小方案。
3. **已定：随各 PR 一起做，本条关闭。** **Task 内部按子状态机拆模块，是随各片一起做（推荐），还是放到最后？**（**状态更新**：用户已定按 6 个 PR 改、每个 PR 顺手把它负责的代码搬进新模块，之后又定 PR 2 拆成两个（共 7 个），实质上选了「随各片做」；保留本条作记录，请确认可以关掉。） 11-11 你说过「这个工作太大了，后续再考虑」。**建议随各片做：** 每片本来就要重写那块子状态机，先提交纯搬动、再提交改动，评审能分开看；放到最后等于把 1.4 万行再搬一次，还要和所有在途 PR 冲突。
4. **已定：#73 排在 PR 2a 之后。** **#73 是否等 S3 合并后再做？** **建议等。** 理由见 §6；如果 #73 有更急的产品时间要求，它可以先做，代价是 S3 要多搬一组分支。
5. **已定：纳入本轮，排在 Task 主线之后，S11、S10 先于 S12、S13。** **其他聚合（S10–S13）是否纳入本轮？** **建议纳入，但排在 Task 主线之后、按缺陷驱动的优先级做：** S11（MCP，有现存界面缺陷和漏筛查）和 S10（Schedule，restore 校验更宽）先于 S12、S13。只做 Task 主线也能达到「Control 不再替 Task 决定」，但 §2.3 的 42 处、约 720 行会继续以副本和私有字段读写的形式扩散——11-11 把 Attachment staging 迁出后，`reference_inputs` 侧表（11-25）和 `file_readers.zig` 直读 Attachment 私有字段（12-05）就是这样新长出来的。缺陷史也说明 MCP、Models、Schedule 的缺陷多半修在聚合内部，这几片的收益是止住扩散，不是大幅减少缺陷。
6. **已定：不随 PR 1，单独出设计，暂缓；PR 1 合并后先看 S2 是否已堵住。** **历史提交里某个 Task 的记录不合法时，要不要只隔离这一个 Task？** 今天一条非法记录会让之后每个 Task 的每次历史提交都失败，直到那条记录被改掉（02808b5b、f924fb1a 两次实际发生）。**隔离需要按 Task 报告提交结果，并且要改 Store 与 Repository，单独出设计，不随 PR 1。** PR 1 里由 S2 从源头堵住已知的两种形态（接纳时归一）。
   - **为什么不能照最初的写法做**（复核 P1，已逐条核实）：「已提交」这个结果今天被按 Task 使用——恢复绑定提交后退休旧 checkpoint（`TR:9440`、`9711`），删除提交后物理删 blob（`TR:6408-6416`），交接用 `header_scope`，模型意图靠它 `settleModelIntent`。被隔离的 Task 保留旧行、整体却报「已提交」，会留下指向已删 checkpoint 的行，或「Task 还在、blob 已删」。外键是 `DEFERRABLE INITIALLY DEFERRED`（`0001_task_history.sql:108`、`0012` 的 `project_id`），冻结的旧行若引用同一次提交里删掉的 Workspace，整个事务又会失败。Repository 按整份候选 diff，候选里缺的行会被 DELETE；Store 对整份候选做凭据检查（`src/app/history_store.zig:416-419`）；`validate(state)` 失败时 `entity_id = 0`，`validateCandidate` 只报第一个出错的 Task。
   - **前提**（单独设计要回答的）：(1) 提交结果按 Task 返回（`committed | frozen(previous) | failed`），所有按 Task 消费「已提交」的下游（checkpoint 退休、blob 删除、交接、模型意图）改为只看自己那一份；(2) Repository 能「保留某 Task 的旧行」而不是按缺行删除，且对跨 Task 的引用（Workspace、项目入口）给出确定的规则——冻结的 Task 引用的 Workspace 不能在同一次提交里删；(3) Store 的凭据检查与 `validate` 能按 Task 报出全部违规，而不是第一个；(4) 健康挂在**产品可用性**轴（`PA:651`），不挂数据观察轴的 `degraded`（`PA:649`）——`handoffReady`（`CR:4729-4730`）拒绝 `degraded`，挂错轴会让所有交接停掉；(5) 遵守 `PA` §4.3「不得冻结其他 Task」；(6) 新的 Task 级 wire 字段（例如 `historyWrite = saved | failed` 加原因码）与 `ui-design.md` 的非阻塞显示规则。
   - **代价**：Store、Repository、写入器、所有按 Task 消费提交结果的 Task 路径都要改，规模接近一个 PR；被隔离的 Task 在修好之前的变化不落盘，重启回到上次提交的样子。今天的代价是所有 Task 都不落盘。
   - **建议**：PR 1 合并后先看 S2 是否已经堵住（四次复发都是终态字段越界）；单独设计在 PR 2b 之后、按是否再出现同类事故决定要不要做。

7. **已定：允许自动后台回读。** 只读、单飞、退避；回读仍未知就保持冻结；不重试写入、不丢候选、不推测结果；显式恢复动作照旧可用，并可立即再试。PR 1 改 `PA` 的三处措辞（模型意图、审批段、恢复绑定），特征测试里这三行从「不回读」改为「退避回读」，在 PR 正文列为有意改变的行为。§1.2、§1.5 中「采纳类只由显式恢复动作回读」的写法按此改读。 **采纳事务（恢复绑定、模型意图、审批切换）结果未知时，是否也允许写入器自动后台回读？** 现行合同（`PA:852`；`PA:102` 与审批段同义）是：冻结、只有显式恢复动作能排回读，回读仍未知不重试。方案按现行合同做（§1.5 的表），这里只问合同要不要改。
   - **今天的代价**：恢复绑定未知时冻结的是**所有** Task 的历史写入与恢复（`PA:852`「冻结其他 history write/recovery」），直到用户去点「恢复历史」；用户不点，存储早就恢复了也一直冻着。模型意图与审批切换未知时冻结的是该 Task 的新 Run、再次选择、审批，以及共享写入器的确认型提交。
   - **自动回读本身不违背合同想防的东西**：回读是「不写入、不 quarantine 的 canonical 读回」（`PA:852` 原文），合同禁止的是隐式重试写入、丢弃候选、推测结果，这三条自动回读都可以照样守住；W2 的单飞与退避也防住了「存储一直失败时反复关库重开」。
   - **保留显式的理由**：用户知道有一个未决的恢复/选择，由用户决定何时重试可以避免在存储不稳时反复读；而且这三类出现得很少（要先有一次写入结果未知）。
   - **建议**：允许自动后台回读（只读、单飞、退避、回读仍未知保持冻结、不重试写入、不丢候选、不推测），显式恢复动作照旧可用且可以「立即再试」。理由是全局冻结的代价远大于一次只读回读的代价。若同意，改 `PA:852`、`PA:102` 与审批段三处措辞，并在 PR 1 的特征测试里把这三行从「不回读」改成「退避回读」；不同意则保持现状，方案不需要别的改动。


## 附录 A：度量与原型

- 函数与测试块扫描：`scratchpad/zigfns.mjs`（去掉字符串和注释后匹配大括号，识别顶层与缩进的 `test` 块和 `fn`）；`ctlinv.mjs`（每个函数的行数与对各聚合的引用数）；`prodlines.mjs`（去掉测试块与指定区间后的生产代码）；`clusters.mjs`（§2.2 各簇的行数）。生产代码口径：`CR` 去掉 318 个测试块、`TestSupport`（`11612-11999`）和 `12898` 之后的测试辅助，得 12,143 行。
- Task 回调归类：`grep -nE '^\s+[a-z_]+_fn: \??\*const fn' src/product/task/runtime.zig` 得 67 个字段，逐个按实现归类（§2.4）。
- 现有守卫绕过实测：`guard-bypass.mjs`，把三条现有守卫的正则应用到合成违规与 `CR` 现有代码。
- 新守卫原型：`guard_ast.zig` 与 `guard_ast_synthetic.zig`（G3 的语法树原型与三种换写法的合成违规；编译方式：`zig build-exe guard_ast.zig --cache-dir <worktree>\.zig-cache\product-owner-guard --global-cache-dir 同上`，运行：`guard_ast <登记能力类型,逗号分隔> <文件>...`）。`guard-proto.mjs`（按名字写的 G2、G3、G5）是第一版，已作废，只留作对照。
- 以上脚本复制在共享笔记 `product-owner-scripts/`；运行方式：在 worktree 根目录 `node <脚本>`，不写仓库。
