# 审批第 4 步 · 形状提议：只读 MCP 不问、更宽的「记住」、已记住的授权列表

> **12 项待决已定（12-14 用户：按主会话意见）。** 待决 6 改为云命令行不给前缀、子命令表只留一层；其余 11 项按建议。先做 PR A（只读 MCP），PR B 等 A 审过再开工。

> 2026-12-14。MetaTeam #43756。基于 main `2a0f6429`（#566 Product PR 3 已合入，`@zogien/agent-sdk 0.21.1-fork.2`）；已按 main `e4fc0d34`（#567 反馈改动）复核，引用的文件和行号不变。
> 范围按用户 12-14 收窄的三件事：只读 MCP 默认不问；Q2 的几种更宽的记住范围；设置页「已记住的授权」列表，能撤销。**不做**每个连接器、每个工具的四档，不做禁用工具，不加任何设置开关。
> 缩写：`TP` = `src/product/task/permission.zig`，`TV` = `src/product/task/view.zig`，`DZ` = `src/product/permission/decision.zig`。Core 源码一律按标签 `fork/v0.21.1-fork.2` 只读查看。本文是临时文档，契约部分随实现写进耐久文档（§9.4）。

## 0. 结论

- **只读 MCP**：connector 在执行进程里旁观 tools/list 的响应，按服务器记下每个工具的注解和一个「定义指纹」；权限请求到来时，Agent 把这两样作为请求事实交给 Product（和第 2 步的路径、主机事实同一条路）。决策层看到 `readOnlyHint=true` 就答 allow_once，不下发任何 Core 规则，不写对话记录。没写、写错、没观察到，都照旧问。
- **新范围只扩「直接允许」，「直接拒绝」一律保持本任务**。原因：全局拒绝一个 MCP 工具就是变相「禁用工具」，用户已经排除。
- **「项目」= Task 自己的 Manual Workspace（id + epoch）**，不是项目归属。依据 requirements.md:48「授权继续使用 Task 自己的 Workspace」和 architecture.md:262「持久规则必须绑定 stable Workspace」。Automatic Workspace 的 Task（没有项目）退回本任务。
- **每张卡只给一种「直接允许」范围**，就是 Q2 给这一类定的范围；说不清就退回今天的本任务范围（相同操作 / 此文件），再说不清就不给。
- **存储**：项目和全局授权各一张新表，在历史库里，和 Task 授权同一个写入者；迁移 0029 只追加。授权 id 改用历史库级的单调计数器，撤销以后不会被复用。
- **撤销立即生效**：MetaWork 从不把授权下发成 Core 规则或 Core 会话授权，决策层每次请求现读内存，所以「规则只在空闲时更新」「更新清掉会话授权」这两条都碰不到撤销。界面要说清的是另外几种「看起来没生效」的情况（§5.2）。
- **列表**用分页读取命令，不放进快照；context 里只多一个版本号，变了 Renderer 重读。
- **给模型看的文字：无。**
- **拆 2 个 PR**：A 只读 MCP（Agent + Product 决策，无迁移、无 Renderer 改动）；B 更宽的范围 + 列表 + 撤销（同一个 PR，撤销入口和更宽的范围一起上，满足 architecture.md:304 的 Gate）。

## 1. 现状（代码）

### 1.1 授权存储：schema 和 kind

| 事实 | 位置 |
|---|---|
| 只有 Task 范围一张表 `task_permission_grants(task_id, grant_id, ordinal, payload)`，外键指向 tasks，延迟检查、不级联；删 Task 时同一事务删 | `migrations/0024_task_permission_grants.sql:8-27`；`docs/product-architecture.md:742` |
| payload 是 `PermissionGrantWire`，`schema = 1`：`id, effect, kind, tool_namespace, tool_name, tool_binding, key, place?, access?, run_id, request_id`。**没有记住的时间，没有可显示的原文** | `task/persistence.zig:1381-1399` |
| 严格解码：schema 必须是 1；`sensitive_read` 必须带 place 和 access，其他 kind 不能带；`exact_call` 的 key 是 64 位小写 hex；`domain` 的 key 只许小写主机字符 | `task/persistence.zig:3046-3099` |
| kind 四种：`exact_call`（同工具同参数摘要）、`file_target`（同工具同文件）、`sensitive_read`（同路径同访问方式，任何读类工具）、`domain`（任何 WebFetch 同主机）；后两种 0025 加入 | `task/state.zig:1564-1610`；`DZ:40`；`migrations/0025_…sql` |
| 每个 Task 最多 64 条，满了卡片不再给「记住」；key 最长 4096 字节 | `task/state.zig:1554-1558, 1617-1619` |
| id 按 Task 分配，加载时 `next_id = max(id) + 1`：**撤销最新一条再重启，新授权会拿到同一个 id**（今天没有撤销，所以没出事） | `task/persistence.zig:2341-2352` |
| 写入：历史写入器每次提交整份状态，Task 的授权逐行写进表 | `control/persistence/codec.zig:477` |
| 命中顺序：硬限制 → 记住的拒绝 → 读类 → WebFetch → 完全访问 → `hard_to_undo` 不被允许命中 → 记住的允许 | `DZ:10-29, 169-187, 233-255` |

### 1.2 「记住」现在的范围

| 环节 | 现状 | 位置 |
|---|---|---|
| 谁决定能不能记住 | `rememberScope`：读类和 WebFetch 用 MetaWork 自己的范围（`sensitive_read`、`domain`），其余工具用 Core 的候选（`exact_call`、`file_target`），而且 Core 必须给了会话选项 | `TP:1383-1410`；`TP:985-994` |
| 「直接允许」能不能说清 | `rememberAllowAvailable`：被遮盖的请求、参数解码不了的、运行文件或内联代码的 Bash（程序表）都只留「直接拒绝」 | `TP:1005-1030`；`permission/command_programs.zig:87-157` |
| 卡片投影 | `availableChoices` 按 Core 的 `responses` 加 MetaWork 自己的范围算；`remember` 只有 `sensitive_read`、`domain` 两种；`candidate` 用来写「后续修改此文件」 | `TV:849-871, 920-971` |
| 回答校验 | `prepareUiRecord` 用同一个判断校验 allow_session / deny_session，Core 只收 allow_once / deny_once | `TP:910-978` |
| 记下来 | `respondUi` 把授权和历史记录同时装进内存，持久化走人工回答那条 best-effort 提交 | `TP:282-325` |
| 范围 | **全部是本任务**；项目和全局范围「要等撤销入口的 Gate 完成后才开放」 | `docs/architecture.md:280, 304` |

### 1.3 撤销路径

**没有。** 授权只会随 Task 一起删。设置页没有授权一节（`frontend/src/app/settings/SettingsPage.tsx:12` 的 `SettingsSection` 是 general、account、models、instructions、archived、about），Bridge 没有列出或撤销授权的命令。

### 1.4 MCP 现在怎么问

- 人工和自动审批下，Core 对 MCP 调用一律走模式兜底的询问，`responses` 里有 allow_session（没有 allow_tool）。决策层没有 MCP 分支，卡片用 Core 候选记成本任务的 `exact_call`（`TP:1409`）。
- **注解**：Core 的接口里拿不到（第 0 步 C7）。Core 内部其实解析了 `annotations`（`coding/src/mcp/canonical.zig` 的 `projectTool`），但没有导出。
- **connector 现在只搬字节**：「MCP protocol parsing and negotiation remain inside AgentCore」（`src/agent/mcp/connector.zig:1-3`）。请求事实对 MCP 一律不建（`src/agent/session/permission_facts.zig:123`）。
- **权限请求里的 MCP 身份**：`tool.name` 是服务器上的原工具名；`tool.binding` 是 Core 的 permission binding = sha256(服务器绑定身份、工具名、**输入和输出 schema 的指纹**) 再混入**连接配置指纹**（Core `canonical.zig:219-231`、`agentcore/mcp_session.zig:48-56`）。MetaWork 的连接配置指纹包括 namespace、协商、超时、传输、认证方式和 OAuth 登记与同意（`src/product/mcp/configuration.zig:3812-3831`）。所以 **binding 已经跟着 schema 和连接配置变，但不跟着描述和注解变**。
- **Core 的 tools/list 分页**：同一个 client 上按顺序请求，第一页不带 cursor，以后每页带上一页的 `nextCursor`，没有 `nextCursor` 就结束（Core `coding/src/mcp/client.zig` 的 `paginateTools`）。

## 2. 只读 MCP 工具默认不问（范围 1）

### 2.1 数据流

```text
MCP 服务器 ──tools/list 响应──▶ connector Adapter.request（执行进程，Core 的线程）
                                   │ 旁观：请求的 method 是 tools/list 才解析响应
                                   ▼
                       每个服务器一张「观察表」：工具名 → {注解, 定义指纹}
                                   │（互斥锁；一次完整列表收齐才替换整张表）
Core 权限回调 ─▶ Session.permissionFacts（Core 的循环线程，请求在等）
                   │ request.tool.binding ─▶ Session 的 MCP 选择 ─▶ 服务器 id ─▶ 观察表[tool.name]
                   ▼
           PermissionFacts.target = .mcp{ server, observed, read_only, destructive, digest }
                   │ 执行链 PendingUiRequest.facts（链路 revision +1）
                   ▼
Product 主线程接住请求 ─▶ PolicyKeys.request ─▶ DZ.decide ─▶ allow_once（只读）或照旧
```

- **旁观，不改协议处理**：connector 仍然原样把响应交给 Core。旁观代码放进新模块 `src/agent/mcp/tool_observation.zig`，Adapter 只多一个调用点，`connector.zig:1-3` 的模块说明改一句。
- **识别 tools/list**：用现成的 `envelope.requestMetadata`（`src/agent/mcp/envelope.zig:47`）取请求的 method 和 `cursor` 参数。不带 cursor 是一次新列表的第一页。
- **分页**：第一页开一份待定表，每页追加，收到没有 `nextCursor` 的那页才整张替换观察表。
- **留不下的列表**（PR A 审查后改）：只有交换本身失败（没有响应、HTTP 错误状态、JSON-RPC error）才保留旧表，这时 Core 也保留旧目录。收到了响应却留不下来的（JSON 不合法、某项不是对象或没有 name、`nextCursor` 不是字符串、超过 1024 个工具或 1025 页、cursor 对不上或接不上），整张表换成空表，即「没观察到」：Core 对这些情况会跳过、截断或提前结束后照样发布，旧表可能描述一个已经不在的目录。
- **响应体**：stdio 和 HTTP 交给 Core 的都是一条 JSON-RPC 响应（HTTP 的 SSE 已由 `src/agent/mcp/http.zig` 解开）。
- **请求对到服务器**：`tool.binding` 在 Session 的 MCP 选择里对出服务器绑定身份，再对出 MetaWork 的服务器 id（`mcp-<hex>`）。对不上就是「没观察到」。正式 app 里 Core 在执行进程，selection 经执行链路重建，所以 Core 的 `permission_binding` 要随 catalog 投影（执行进程 → 窗口进程）和 selection（窗口进程 → 执行进程）一起过链路（PR A 审查后补，P1）。
- **换成员不换表**：同一服务器、同一配置指纹的新成员沿用旧成员的观察表：Core 对没变的配置保留原来的服务器实例，列表仍从旧连接来。
- **代价**：每次完整列表多解析一遍 JSON；每个 MCP 权限请求多一次表查找。都不在 Product 主线程。

### 2.2 定义指纹

`sha256("metawork.mcp.tool-definition/v1" ‖ 规范化的 {name, title, description, inputSchema, outputSchema, annotations, execution})`。

- 规范化：对象的键按 UTF-8 字节排序，去掉空白，字符串重新转义成统一写法，数字按原文。没有的字段写入「缺」标记，和空值区分开。所以服务器只是调换键的顺序，指纹不变。
- 覆盖了用户要求的四样：描述、参数（参数名和参数说明都在 inputSchema 里）、schema、注解。Core 的 binding 已经覆盖 schema 和连接配置（§1.4），两者都进授权键，互不依赖对方的规范化。
- 不算 `_meta`（服务器常放易变的东西）和 `icons`（只影响显示）。

### 2.3 判断（`DZ`）

`Request` 加 `mcp: ?Mcp`，`Mcp = { server, observed, read_only: Hint, destructive: Hint, digest: ?[]const u8 }`，`Hint = absent | yes | no | invalid`。

在「WebFetch」之后、「完全访问」之前插一步：

| 条件 | 结果 |
|---|---|
| 不是完全访问，`observed` 且 `read_only == yes`，`destructive` 是 `absent` 或 `no`，Core 按模式询问（`responses` 里有 allow_session），参数没写到敏感位置 | **allow_once**，来源 `read_only_tool`；不写 ui_history，只记 debug 日志（待决 1） |
| `observed` 且 `destructive == yes` | 每次都问，不给「记住」，不被记住的允许命中 |
| `observed`、`read_only == yes`，参数写到敏感位置或解码不了（任何模式，包括完全访问） | 不可审核：交给人，不送审核器；写到敏感位置的原因是 `sensitive_location` |
| 其他 | 往下走，和今天一样问（自动审批模式下照旧送审核） |

- **参数写到敏感位置**（PR A 审查后补，P2.3）：参数解码出的每个字符串（键和值）用命令行那套字面词查一遍，再当绝对路径查是否落在已解析的敏感位置里或在它之上；命中就不走只读放行。参数解码不了的也算命中。
- **写到敏感位置的交给人**（PR A 第二轮审查后补）：命中的请求不可审核（`reviewable = false`），任何模式都出卡片，自动审核模式下不送审核器，和命令行写到敏感位置（`command_place`）一致。卡片原因是 `sensitive_location`；解码不了的没有原因，按无法核实交出。显式破坏性的仍不给「记住」。只读取声明只读的工具的参数：其他 MCP 工具的参数不读，照旧问或送审核。
- **只回答模式询问**（P3.2）：Core 安全上限或显式规则发起的询问没有会话选项，不由声明回答。
- **指纹要合法**（P3.3）：请求事实里 `observed = true` 但指纹不是 64 位小写十六进制的，Product 按没观察到处理。

- 排在「记住的拒绝」之后：本任务记住过拒绝这个工具的，照样拒绝。
- 硬限制、敏感读取、WebFetch、完全访问的规则不动：MCP 请求不是读类也不是 WebFetch；完全访问下 Core 本来就不问 MCP。
- 无人值守的 Run（第 8 步）也走同一个判断，只读工具同样不问。
- 不下发 Core 的 allow 规则：规则只能空闲时更新，每次更新还会清掉会话授权（第 0 步 C9）。

### 2.4 各种情况

| 情况 | 判断 | 卡片能不能「所有任务都允许」（§3） |
|---|---|---|
| `readOnlyHint: true` | 不问 | — |
| 没有 annotations，或没写 readOnlyHint | 问 | 能（指纹已知） |
| `readOnlyHint: false` | 问 | 能 |
| 注解不合法：annotations 不是对象、hint 不是布尔值 | 按 `invalid`，问 | 能（指纹照算，注解原样进指纹） |
| `readOnlyHint: true` 加不合法的 `destructiveHint` | 问（P2.2） | 能 |
| `readOnlyHint: true` 又 `destructiveHint: true`，自相矛盾 | 按显式破坏性：问，不给「记住」 | 不能 |
| `readOnlyHint: true`，参数写到敏感位置 | 交给人，任何模式都不送审核（P2.3） | 能；但 `mcp_tool` 不命中写到敏感位置的调用（§3.2） |
| 同一份列表里同名工具出现两次且定义不同 | 这个工具按「没观察到」，问 | 不能，退回本任务的「相同操作」 |
| 没观察到：connector 没见过这次的列表（例如 Core 从别处拿到目录），binding 对不上，或最近一份列表留不下来（表已清空） | 问 | 不能，退回本任务的「相同操作」 |
| **工具变了**：下一份完整列表替换观察表 | 只读与否按新定义；记住的全局授权因指纹或 binding 不同而不再命中，下次照常问，卡片可以重新记住 | 能（记新的，旧的被替换，§3.3） |
| Core 拒收了一份 connector 已经观察到的新列表，仍用旧定义 | 观察表比 Core 新。两边说的都是同一个服务器自己的话，信任模型不变；指纹不同只会让全局授权不命中，方向是多问 | — |

### 2.5 信任与限制（写进文档）

- 注解是服务器自己说的，Core 明确不信（#473）。「只读就不问」和 Codex、Claude 桌面版的默认一样，信的是服务器的声明。恶意服务器可以把有副作用的工具标成只读；这种情况在今天的「相同操作」记住里也一样存在。
- 用户没有开关能关掉这条默认（不做四档、不加开关）。设置页的说明里写明这条行为（§8.2）。

## 3. 新的「记住」范围（范围 2）

### 3.1 总则

1. **只扩「直接允许」**。「直接拒绝」的范围和今天一模一样（本任务：相同操作、此文件、此位置、此网站）。新的两张表只存允许。
2. **一张卡只给一种「直接允许」范围**：Q2 给这类请求定的范围。条件不满足时退回今天的本任务范围；再不满足就不给。卡片的「更多授权选项」里不再并列两个范围。
3. **项目 = Task 自己的 Manual Workspace**，键是 `workspace_id + workspace_epoch`。界面上叫「项目「{名字}」」，名字是 Workspace 的显示名。Task 改了项目归属不影响（requirements.md:48）。Automatic Workspace 的 Task 退回本任务。
4. 这些都不变：`hard_to_undo` 的请求不提供记住，也不被任何允许授权命中；上一个审批策略下发出的请求、被遮盖的请求、说不清的请求都不提供「直接允许」（第 3 步的显示条件原样沿用）。
5. 新范围只回答 **Core 给了会话选项**的询问（模式兜底）。Core 安全上限发起的询问（受保护文件、提到凭据库的命令）和我们的敏感字面规则送来的询问，都不被新范围命中。Product 从 `responses` 里有没有 allow_session 判断（第 2 步 M6）。

### 3.2 一览

| kind | 范围 | 键 | 命中 | 作废 | 和现有 kind 的关系 |
|---|---|---|---|---|---|
| `domain` | **全局**（新）；本任务（旧的照旧有效，拒绝仍记本任务） | 小写主机名，不含端口和结尾的点 | 任何 Task 的 WebFetch，主机相同；不覆盖 Bash 里的 curl | 撤销 | 同一 kind，存的表不同。旧的本任务域名授权不迁移 |
| `mcp_tool`（新） | **全局** | MetaWork 服务器 id + 工具名 + Core binding + 定义指纹 | 任何 Task 调这个工具，参数不限；四项都相同；参数写到敏感位置的不命中（同 `command_place`；判断命中时要读参数，不论工具声明了什么） | 撤销；删服务器；binding 变（schema 或连接配置变）；定义指纹变 | 取代 MCP 请求的本任务「相同操作」；指纹未知时退回它 |
| `command_prefix`（新） | **项目**；没有项目退回本任务 | 一个前缀，1–3 个词（§3.4） | Bash 命令的每一段都由允许的前缀覆盖 | 撤销；Workspace 撤销授权或 epoch 变化 | 取代普通 Bash 命令的本任务「相同操作」；分不出前缀时退回它 |
| `folder`（新） | **项目**；没有项目退回本任务 | 文件夹最终路径的比较键 | built-in Write、Edit，目标的字面路径和最终路径都在文件夹下；**不作用于命令行** | 同上 | 取代工作区外写入的本任务「此文件」；不能给文件夹时退回它 |
| `exact_call`、`file_target`、`sensitive_read` | 本任务 | 不变 | 不变 | 不变 | 不变；`sensitive_read` 按 Q2 最多本任务 |

### 3.3 `mcp_tool`（全局）

- **提供条件**：MCP 请求；指纹已知（§2.4）；Core 给了会话选项；`rememberAllowAvailable` 为真；全局表未满。待决 2 若采纳，显式 `destructiveHint: true` 的工具不提供。
- **同一个工具只留一条**：记住新定义时，删掉同一服务器、同一工具名的旧全局授权（旧的已经不会命中）。
- **删服务器**：Control 在 MCP 配置提交后通知 Task 集合删掉这个服务器的 `mcp_tool` 授权，跟着下一次历史提交落盘。两个 store 不在同一事务里：崩溃在中间时，启动时按已提交的 MCP 配置对账删掉孤儿。孤儿本来也不会命中：重新添加的服务器 id 不同，binding 也不同。
- **列表显示**：服务器显示名取 MCP 当前配置；服务器已删时显示「连接器已删除」，这条照样可以撤销。

### 3.4 `command_prefix`（项目）

前缀由 Product 从命令文字确定，规则放进新模块 `src/product/permission/command_prefix.zig`，复用程序表的分词（`command_programs.zig:221-258`）：

1. **整条命令先过一遍**，有一条成立就不提供前缀（退回本任务「相同操作」）：`runsCode` 为真（命令替换、程序表里的程序、按路径运行、脚本扩展名、变量当程序）；有引号外的 `>` 或 `<`（重定向会写文件）；有转义引号；分不出词。
2. **逐段**（`;`、`|`、`&&`、`||`、换行分开的每一段），有一段不行整条就不行：
   - 段首有 `NAME=value` 环境赋值不行（例如 `GIT_SSH_COMMAND=… git fetch` 会运行别的程序）；
   - 段首是 `if`、`do`、`!`、`{` 这类关键字不行；
   - 程序名转小写（Windows、macOS），去掉 `.exe`、`.com`。
3. **云命令行不给前缀**（已定，待决 6）：段的程序是 aws、az、gcloud 时，整条命令不提供前缀，退回本任务「相同操作」。它们的子命令下面就有破坏性动作（如 `aws s3 rm`）。
4. **前缀** = 程序名；程序在「子命令表」里时，再带上后面紧跟的**一个**子命令词（只认 `[A-Za-z0-9][A-Za-z0-9._:-]*`、不以 `-` 开头）。子命令表（已定）：git、hg、svn、kubectl、helm、winget、choco、scoop、brew、apt、apt-get、dnf、yum、pacman、systemctl、rustup、gh、glab，都只带一层。

   例：`git status --short` → `git status`；`gh pr view 12` → `gh pr`；`ls -la src` → `ls`；`rg TODO src` → `rg`；`aws s3 ls x` → 不给前缀。
5. 一条命令最多 5 个不同前缀，多了不提供。卡片把每个前缀都列出来。记住时每个前缀一条授权，已有的不重复建。
6. **命中**：命令按同样规则逐段算出前缀，每段的前缀都**等于**某条允许的前缀（不做模糊匹配；以后子命令表变了，旧前缀不命中，结果是多问）；而且请求不是 `hard_to_undo`，命令没写到敏感位置（`command_place == null`），Core 给了会话选项。
7. 前缀只认命令开头的文字，不是保护边界。卡片上写明「只看命令开头的文字」，列出不适用的情况。

### 3.5 `folder`（项目）

- **文件夹** = 写入目标最终路径所在的文件夹（待决 5）。
- **提供条件**：built-in Write、Edit；Core 给了会话选项；目标最终路径已知（`file` 或 `missing`）且在 Task 的 Workspace 之外；不是 `hard_to_undo`；说得清。下列文件夹不提供（退回「此文件」）：
  - 文件系统根（`C:\`、`/`）；
  - 敏感位置本身或其中的文件夹；
  - 包含敏感位置、HOME、MetaWork 数据目录的文件夹（HOME、`%APPDATA%` 都因此排除）。
- **命中**：写入的字面路径和最终路径都在文件夹下（经 junction 跳出去的不算）；最终路径不在敏感位置里；Core 给了会话选项。所以文件夹里的受保护文件（例如 `.git/config`，Core 安全上限会问）不会被它放行。
- 只作用于 Write、Edit。读工作区外的普通文件本来就不问；命令行写文件不受它影响。卡片写明「不作用于命令行」。

### 3.6 卡片投影（Bridge 原地 hard cut）

现在的 `candidate` 加 `remember` 表达不了「允许是项目范围、拒绝是本任务」。改成：

```text
pendingUi.remember = { allow: Scope | null, deny: Scope | null }
Scope =
  { kind: "same_call",      scope: "task" }
| { kind: "same_file",      scope: "task", tool, target }
| { kind: "sensitive_read", scope: "task", place, access, target | null }
| { kind: "domain",         scope: "task" | "global", host }
| { kind: "mcp_tool",       scope: "global", server: { id, name }, tool }
| { kind: "command_prefix", scope: "workspace" | "task", workspace: { id, name } | null, prefixes: [1..5] }
| { kind: "folder",         scope: "workspace" | "task", workspace: { id, name } | null, folder }
```

- `availableChoices` 里有 `allow_session` 当且仅当 `remember.allow` 非 null，`deny_session` 当且仅当 `remember.deny` 非 null。Renderer 只照 Host 的范围画文字，不自己推断。
- 待答请求的投影去掉 `candidate`（它的两种情况并进了 `same_call`、`same_file`）；`uiHistory` 里的 permission 摘要不变。
- 回答命令仍然只提交 `allow_session` / `deny_session`；Host 用同一个 `rememberScope` 校验，伪造的范围拒绝。
- `scope` 和 `workspace` 在 Renderer 只用于呈现，不是 authority。

### 3.7 判断顺序（`DZ`，改动处加粗）

1. 硬限制 → 2. 记住的拒绝（本任务）→ 3. 读类 → 4. WebFetch：用户写过的主机、**全局或本任务记住的主机** → **4b. 只读 MCP（§2.3）** → 5. 完全访问 → 6. `hard_to_undo`、无法规范化的写入（待决 2 若采纳：加上显式破坏性的 MCP 工具）→ 7. 记住的允许：本任务的，**加上本项目的 `command_prefix`、`folder` 和全局的 `mcp_tool`** → 8. 审核或卡片。

`Facts` 加两段借用的切片：本 Task 所在 Workspace 的授权（epoch 相同才给）、全局授权。都由 `PolicyInput` 在主线程上从 Task 集合取，判断仍然是纯函数。

## 4. 存储与迁移

### 4.1 两张新表（历史库，迁移 0029）

| 表 | 列 | 约束 |
|---|---|---|
| `workspace_permission_grants` | `workspace_id BLOB, grant_id BLOB, ordinal INTEGER, payload TEXT` | 主键 `(workspace_id, grant_id)`；外键指向 `workspaces(id)`，延迟检查、不级联；`(workspace_id, ordinal)` 唯一；BLOB 长度 8、grant_id 非零、payload `json_valid`，写法照 0024 |
| `permission_grants`（全局） | `grant_id BLOB, ordinal INTEGER, payload TEXT` | 主键 `grant_id`；`ordinal` 唯一；其余同上 |

- 历史库，不另开 JSON：和 Task、Workspace 同一个写入者、同一份健康和恢复语义；Workspace 撤销授权时可以同一次提交删掉它的授权。
- 新表只存允许：`workspace_…` 只收 `command_prefix`、`folder`；`permission_grants` 只收 `domain`、`mcp_tool`。表和 kind、effect 的组合由 Product 严格校验。

### 4.2 payload schema 2（三张表共用）

在 schema 1 的字段上：
- `kind` 增加 `mcp_tool`、`command_prefix`、`folder`；
- 新增 `created_at_unix_ms: ?u64`：新授权必填；迁移来的旧授权为 null，界面显示「时间未记录」，不拿 Run 的时间去近似（hard-cut，不猜）；
- 新增 `display: ?string`：列表要显示的原文，经同一个脱敏投影，最长 512 字节。`exact_call` 存命令或参数摘要，`file_target`、`folder`、`sensitive_read` 存 OS 给的原样大小写路径，其他 kind 为 null（键本身就能显示）。旧授权为 null；
- `command_prefix` 带 `prefix: [string]`（1–3 个词），`key` 存它的规范连接；
- `mcp_tool` 带 `server`（MetaWork 服务器 id）和 `definition_digest`（64 位 hex），`tool_binding` 存 Core binding；
- 共享表的授权带 `source_task_id`（Task 授权的来源就是所在 Task）；
- `workspace_…` 的授权带 `workspace_epoch`。

### 4.3 id 不再复用

`history_state` 加列 `next_permission_grant_id`。三张表的新授权都从它取，单调递增，随状态提交。迁移把它设成现有所有 Task 授权 id 的最大值加 1。这样：
- 撤销以后 id 不会回到别的授权上，撤销命令和 ui_history 里的 `grant_id` 都不会指错；
- 旧的按 Task 分配的 id 在各自 Task 里仍然唯一，所以撤销命令带「范围 + 所属 id + 授权 id」。

### 4.4 迁移 0029 做的事（只追加）

1. 建 §4.1 两张表和索引；
2. `history_state` 加 `next_permission_grant_id` 及其约束，按现有最大 id 加 1 填入（实现时按 BLOB 的编码核对 SQL 里的比较方式）；
3. `task_permission_grants` 的 payload 全部改写成 schema 2：`schema = 2`，`created_at_unix_ms`、`display` 写显式 null；
4. `task_ui_history` 里 `policy_basis = 'grant'` 的记录加 `grant_scope = 'task'`（迁移前只有 Task 授权，这是精确值，不是推测）。新记录的 `grant_scope` 取 `task | workspace | global`；
5. 注释写明：payload 的新 kind、新字段和 ui_history 的新枚举都在 typed JSON 里，旧版本在解码前就会拒绝这个库。

提交前再 fetch 一次核对编号：今天 main 上最新是 0028。

### 4.5 删除和作废

| 事件 | 处理 |
|---|---|
| 删 Task | Task 授权照旧同一事务删。共享授权保留，来源显示「已删除的任务」。Task id 由 `history_state.next_task_id` 单调分配，不会被新 Task 接上 |
| Workspace 撤销目录授权（epoch 变化、登记移除） | 同一次提交删掉它的 `workspace_…` 授权；万一残留，epoch 不同也不命中 |
| 只是隐藏项目入口 | 保留（requirements.md:112：移除入口只隐藏分组，目录登记和授权都保留） |
| 删 MCP 服务器 | §3.3 |
| MCP 工具定义变、连接配置变 | 不删，自然不命中；同一工具再记住时替换 |

### 4.6 owner

- 全局和 Workspace 授权的内存真源放在 **Task 集合**（`task/runtime.zig` 的 `Runtime`）。依据：所有者方案把「权限请求、授权、评审接纳」划给 Task（`docs/plans/product-owner-architecture.md:237`），判断本来就在 Task 里。类型和匹配是纯代码，放 `src/product/permission/grants.zig`。
- **跨聚合的**归 Control：Workspace 撤销授权 → 让 Task 集合删对应授权；MCP 删服务器 → 同上；启动时对账。
- 改了授权报进 `DurableChanges`（新增「共享授权」一类），由写入器合并提交。Task 授权仍随 Task。
- 人工回答产生的授权：先装进内存再提交，和今天的 Task 授权一样走 best-effort。提交失败只会让重启后再问一次，方向安全。

### 4.7 容量

全局 256 条，每个 Workspace 256 条，Task 仍是 64 条（本任务的前缀和文件夹也算在内）。满了卡片就退回更窄的范围或不给，不静默丢弃。

## 5. 撤销

### 5.1 怎么做、为什么立即生效

- `metawork.permissions.revokeGrant`（§6.3）→ Control → Task 集合（或该 Task）在**主线程**上从内存删掉 → 推进授权版本 → 交给写入器做一次必需提交 → 回复。
- 决策层在每个请求被接住的那一刻读内存（`TP:159-230`），撤销和接住请求都在主线程，先后有序。所以撤销以后的下一个请求就看不到这条授权，**正在跑的 Run 也一样**：下一次需要它时出卡片（无人值守的 Run 按第 8 步等人或无人应答）。
- **已经放行的那一步不受影响**：它已经执行，撤销收不回。已经在等的卡片、正在跑的审核也不受影响（审核不看授权）。
- **C9 的两条碰不到撤销**：MetaWork 从不把记住的授权下发成 Core 规则，也从不回答 Core allow_session（`TP:947-949`，Core 只收 allow_once / deny_once）。Core 里没有要清的东西，也不用等空闲。

### 5.2 「看起来没生效」的情况，以及界面怎么说真话

| 情况 | 原因 | 界面 |
|---|---|---|
| 撤销了 `git status` 的前缀，`git status` 照样不问 | Core 自己放行只读命令，根本不问 MetaWork（第 0 步 C2） | 列表说明里写：本来就不用确认的操作（只读命令、普通文件读取、声明为只读的连接器工具、你在消息里写过的网址）不在列表里，撤销也不会让它们开始询问 |
| 撤销了全局的网站授权，那个网站照样不问 | 本任务也记住过同一个网站，或者用户在本任务消息里写过它 | 列表把每条授权分别列出，本任务的那条也在；「写过的网址」写进上面那句说明 |
| 撤销了，重启后又回来了 | 撤销已经生效，但提交失败、程序就退出了 | 撤销命令只报「已撤销」；提交失败走现有的历史健康提示（「最近的任务更改未能保存……」），不另造一套。见待决 8 |
| 完全访问下撤销了没区别 | 完全访问本来就不问 | 不单独说明：完全访问的说明里已经写了 |
| 撤销后同一步还是执行了 | 撤销之前那一步已经放行 | 撤销按钮旁的说明：「撤销后立即生效；已经执行的操作不受影响。」 |

列表行在 Host 重新读取后才消失（渲染跟着状态走），不在本地先删。

## 6. 设置页列表：Host 投影和命令

### 6.1 context

根 `permissions` 加 `grantsVersion`（非零 canonical decimal u64）。任何授权的新增、撤销、随 Task / Workspace / 服务器删除都推进它。Renderer 在「授权」一节打开时，版本一变就从头重读。

### 6.2 `metawork.permissions.listGrants`（分页读取）

不放进快照：Task 数量只受历史字节约束，Task 授权的总量没有固定上限，放进 management 块可能撞上块预算（`docs/renderer-bridge-contract.md:45`）。照过程明细命令的写法分页。

- 请求：`{ generation, requestId, cursor }`，`cursor` 为 null 或 `{ version, position }`。
- 响应：`{ generation, requestId, state: "ready" | "stale" | "unavailable", version, total, entries, nextCursor }`。每页最多 100 条且不超过 256 KiB。`version` 和请求里的不一致时 `state = stale`、`entries` 为空，Renderer 从头读。
- 顺序固定：全局 → 各 Workspace（按名字）→ 各 Task（按最近顺序）；同一范围里按记住的时间倒序，时间未记录的排最后。
- 一条：

```text
{
  id, effect: "allow" | "deny",
  scope:  { kind: "global" }
        | { kind: "workspace", workspaceId, name }
        | { kind: "task", taskId, title | null, archived },
  target: { kind: "same_call", tool: { namespace, name, server: { id, name | null } | null }, summary | null }
        | { kind: "same_file", tool, path }
        | { kind: "sensitive_read", place, access, path }
        | { kind: "domain", host }
        | { kind: "mcp_tool", server: { id, name | null }, tool }
        | { kind: "command_prefix", prefix }
        | { kind: "folder", path },
  source: { taskId | null, taskTitle | null, taskPresent, rememberedAtUnixMs | null }
}
```

- 所有字符串都经 Control 当前已知凭据的脱敏投影；命中的显示为 null（标题、摘要、路径）。`server.name` 为 null 表示服务器已删。
- 不带 binding、指纹、key 原文、Workspace epoch。

### 6.3 `metawork.permissions.revokeGrant`

- 请求：`{ generation, scope: "global" | "workspace" | "task", ownerId | null, grantId }`。global 的 `ownerId` 必须为 null，其余必须非 null。
- 结果：`{ outcome: "revoked" | "not_found" | "unavailable" | "shutting_down" }`。`not_found` 表示已经没有这条（别处撤销了、随 Task 删了），Renderer 重读即可。
- 不做 CAS：撤销只会收窄，id 不复用（§4.3），不会误伤别的授权。

### 6.4 Renderer

- 新 feature 组件 `features/approvals/RememberedPermissions.tsx` 和它的 hook、请求函数；`app/settings/SettingsPage.tsx` 加一节 `permissions`，`app/settings/Settings.tsx` 组装。不碰 `App.tsx`。
- 按范围分组显示；每行：种类、目标、允许或拒绝、来源和时间、「撤销」按钮。撤销中按钮禁用；失败就在行内提示，可再点。底部「显示更多」。
- 卡片：`ApprovalPanel.tsx` 改为只按 `remember.allow` / `remember.deny` 画文字（今天在 `:108-131, 379-395` 按 candidate 和两种 remember 分支）。

## 7. 给模型看的文字

**无。** 只读工具和新范围都只把回答换成 allow_once，模型看到的是正常的工具结果；拒绝的范围和拒绝的原文都不变；工具定义、审核策略 `policy.md`、审核输入都不动。

## 8. 界面文字清单

### 8.1 卡片（「直接允许」用新范围时；「直接拒绝」的文字不变）

| key | 中文 | English |
|---|---|---|
| `approval.allow_global_host` | 以后访问 {host}，所有任务都直接允许 | Always allow visits to {host} in every task |
| `approval.scope_global_host` | 对所有任务有效，包括以后新建的任务。允许一个网站，也就允许了它跳转去的网站。可以在「设置 › 授权」里撤销。 | Applies to every task, including new ones. Allowing a site also allows the sites it redirects to. You can revoke this in Settings › Permissions. |
| `approval.allow_mcp_tool` | 以后使用 {server} 的 {tool}，所有任务都直接允许 | Always allow {tool} from {server} in every task |
| `approval.scope_mcp_tool` | 参数可以不同，对所有任务有效。连接器改了这个工具的说明、参数或注解后自动失效。可以在「设置 › 授权」里撤销。 | Any arguments, in every task. It stops applying once the connector changes this tool's description, parameters or annotations. You can revoke this in Settings › Permissions. |
| `approval.allow_prefix_workspace` | 以后在项目「{project}」里，以这些开头的命令直接允许 | In project “{project}”, always allow commands starting with these |
| `approval.allow_prefix_task` | 以后在本任务里，以这些开头的命令直接允许 | In this task, always allow commands starting with these |
| `approval.scope_prefix` | 只看命令开头的文字。带重定向（> 或 <）、环境变量赋值、运行脚本或其他程序的命令，以及云命令行（aws、az、gcloud），不适用，仍会询问。 | Only the start of the command is checked. Commands with redirection (> or <), environment assignments, that run scripts or other programs, and cloud CLIs (aws, az, gcloud) still ask. |
| `approval.scope_prefix_workspace` | 对项目「{project}」里的所有任务有效，可以在「设置 › 授权」里撤销。 | Applies to every task in project “{project}”. You can revoke this in Settings › Permissions. |
| `approval.allow_folder_workspace` | 以后在项目「{project}」里，修改 {folder} 里的文件直接允许 | In project “{project}”, always allow changes to files in {folder} |
| `approval.allow_folder_task` | 以后在本任务里，修改 {folder} 里的文件直接允许 | In this task, always allow changes to files in {folder} |
| `approval.scope_folder` | 包括子文件夹，修改内容可以不同。只适用于 Agent 的写文件和编辑工具，不作用于命令行。敏感位置和受保护的文件仍会询问。 | Includes subfolders; the changes may differ. Covers the Agent's write and edit tools only, not the command line. Sensitive locations and protected files still ask. |
| `approval.scope_folder_workspace` | 对项目「{project}」里的所有任务有效，可以在「设置 › 授权」里撤销。 | Applies to every task in project “{project}”. You can revoke this in Settings › Permissions. |

本任务范围的说明沿用现有的 `approval.session_expiry`（「只对当前任务有效，不会用于其他任务。」）。

### 8.2 设置页「授权」一节

| key | 中文 | English |
|---|---|---|
| `settings.permissions` | 授权 | Permissions |
| `permissions.heading` | 已记住的授权 | Remembered permissions |
| `permissions.description` | 这里列出你在确认卡片上选择「记住」的授权。撤销后立即生效：任务下一次需要时会重新询问，已经执行的操作不受影响。 | These are the answers you chose to remember on approval cards. Revoking takes effect at once: a task asks again the next time it needs it. Steps that already ran are not affected. |
| `permissions.not_listed` | 本来就不用确认的操作不在这里，撤销也不会让它们开始询问：只读命令、普通文件读取、声明为只读的连接器工具、你在任务消息里写过的网址。 | Steps that never need approval are not listed, and revoking won't make them ask: read-only commands, ordinary file reads, connector tools declared read-only, and web addresses you wrote in the task's messages. |
| `permissions.empty` | 还没有记住的授权。 | No remembered permissions yet. |
| `permissions.unavailable` | 暂时无法读取已记住的授权。 | Remembered permissions can't be read right now. |
| `permissions.group.global` | 所有任务 | All tasks |
| `permissions.group.workspace` | 项目「{name}」 | Project “{name}” |
| `permissions.group.task` | 任务「{title}」 | Task “{title}” |
| `permissions.group.task_hidden` | 任务（标题已隐藏） | Task (title hidden) |
| `permissions.effect.allow` | 允许 | Allow |
| `permissions.effect.deny` | 拒绝 | Deny |
| `permissions.kind.same_call` | 相同操作 | Identical operation |
| `permissions.kind.same_file` | 修改文件 | File changes |
| `permissions.kind.sensitive_read` | 敏感位置 | Sensitive location |
| `permissions.kind.domain` | 网站 | Website |
| `permissions.kind.mcp_tool` | 连接器工具 | Connector tool |
| `permissions.kind.command_prefix` | 命令开头 | Command prefix |
| `permissions.kind.folder` | 文件夹 | Folder |
| `permissions.server_deleted` | 连接器已删除 | Connector removed |
| `permissions.summary_unrecorded` | 内容未记录 | Details not recorded |
| `permissions.source` | {time} 在任务「{title}」里记住 | Remembered {time} in “{title}” |
| `permissions.source_task_deleted` | {time} 在已删除的任务里记住 | Remembered {time} in a deleted task |
| `permissions.source_time_unrecorded` | 记住的时间未记录 | Time not recorded |
| `permissions.revoke` | 撤销 | Revoke |
| `permissions.revoking` | 正在撤销… | Revoking… |
| `permissions.revoke_failed` | 没能撤销，请重试。 | Couldn't revoke. Try again. |
| `permissions.show_more` | 显示更多 | Show more |

敏感位置名、读取方式沿用 `approval.place.*`、`approval.scope_place_*`。视觉细节由用户本地调。

## 9. PR、顺序、测试

### 9.1 拆分（待决 9）

| PR | 标题 | 内容 | 主要文件 |
|---|---|---|---|
| **A** | `feat(mcp): let read-only MCP tools run without asking` | §2：connector 旁观 tools/list、观察表、定义指纹；请求事实 `.mcp`；链路 shapes 和 revision；决策层 4b；文档 | `src/agent/mcp/tool_observation.zig`（新）、`connector.zig`、`runtime.zig`；`src/agent/session/permission_facts.zig`、`session.zig`（`permissionFacts`）；`src/agent/link/shapes.zig`、`handshake.zig`；`DZ`、`TP`（`PolicyKeys`）。`src/agent/session/runtime.zig` 持有 `mcp_servers`，可能要加一个在它的锁下查观察表的访问函数；不动固定规则和 Host 工具表 |
| **B** | `feat(permissions): remember wider approvals and list them in settings` | §3–§6，按提交分：① 存储、迁移 0029、owner、删除与对账；② 列表和撤销命令、context 版本、设置页一节；③ 新范围的判断、`rememberScope`、卡片 wire 和卡片文字；④ 耐久文档 | `src/product/permission/grants.zig`、`command_prefix.zig`（新）、`DZ`；`TP`、`TV`、`task/state.zig`、`task/persistence.zig`、`task/runtime.zig`；`control/persistence/*`、迁移 0029；Control 的 Bridge 处理、context、Workspace 和 MCP 联动；`frontend/src/contracts/*`、`features/approvals/*`、`app/settings/*`、两份 i18n |

- 顺序：A 先合，B 依赖 A 的 `.mcp` 事实。
- B 的提交顺序让「撤销入口」先于「更宽的范围」进历史（①②在③之前），每个提交都满足 architecture.md:304 的 Gate。

### 9.2 测试计划

| # | 证明 | 怎么证 | PR |
|---|---|---|---|
| 1 | 观察表：单页和多页列表收齐才替换；中途失败、报错、超页保留旧表；同名冲突按没观察到；注解缺失、不合法、自相矛盾各归各类；指纹在键的顺序、空白、转义写法不同时相同，描述、参数、注解、schema 任一项变了就不同 | `tool_observation` 单元测试，用 connector 现有的 FakeTransport | A |
| 1b | 并发：同一服务器的分页列表正在收时，查表只看到旧的完整表或新的完整表，看不到收了一半的 | 压测：收表线程和查表线程交替跑，8 路 × 200 次 | A |
| 2 | binding 对到服务器和工具；对不上是「没观察到」 | Agent 单元测试 | A |
| 3 | 事实过链路往返；revision 对不上的两半拒绝握手 | `link/shapes.zig`、握手测试 | A |
| 4 | 决策：只读放行；记住的拒绝仍然赢；缺失、false、不合法、没观察到都问；显式 `destructiveHint: true` 不提供记住、不被记住的允许命中；完全访问、读类、WebFetch 结果不变 | `DZ` 单元测试、Task runtime 单元测试 | A |
| 5 | 端到端（真实 Core + 本地假 MCP 服务器）：只读工具不出卡片、工具跑完；没写注解的出卡片；注解自相矛盾的出卡片；服务器换成新定义后按新定义判断 | 真实 Core 的生命周期测试，等待用 `ControlWakes` / `beginControlWait` | A |
| 6 | 0028 的库升到 0029：Task 授权变 schema 2、两个 null；`grant_scope = task`；计数器 = 最大 id + 1；新表约束；严格解码拒绝表与 kind、effect 的错配，拒绝 schema 1 | `history_schema_test.zig` | B |
| 7 | 每种新 kind 的命中和不命中：前缀逐段、重定向、环境赋值、关键字、程序表、云命令行不给前缀、子命令只带一层、5 个上限、`command_place`、Core 没给会话选项；文件夹的字面和最终路径、junction 跳出、敏感位置、受保护文件；全局域名跨 Task；`mcp_tool` 的服务器、binding、指纹各自不同；`hard_to_undo` 一律不命中 | `DZ`、`command_prefix` 单元测试 | B |
| 8 | `rememberScope`：每类请求给哪个允许范围、哪个拒绝范围；无项目退回本任务；容量满了退回；文件夹太宽退回「此文件」；`prepareUiRecord` 拒绝伪造的范围；同一工具记新定义时替换旧的 | Task runtime 单元测试 | B |
| 9 | 撤销立即生效：Run 进行中，第一次调用被项目前缀放行；撤销；同一 Run 的第二次调用出卡片。另测 `not_found`、三种范围、旧的按 Task 分配的 id | Control 生命周期测试，按唤醒等待 | B |
| 10 | Workspace 撤销授权同一次提交删掉它的授权；删 MCP 服务器删掉 `mcp_tool`；启动对账删孤儿 | Control 生命周期测试 | B |
| 11 | 列表：分页、顺序、版本变了返回 stale；标题、摘要、路径的脱敏；已删 Task、已删服务器的显示 | Control 单元测试 + 投影测试 | B |
| 12 | Bridge：Zig 和 TS 的 fixture 一致；decoder 拒绝混合字段、`remember` 与 `availableChoices` 不一致；中英 key 一一对应 | `app-contract.test.mjs`、i18n 测试 | B |
| 13 | 设置页：分组、撤销中禁用、失败可重试、Host 重读后行才消失、显示更多；卡片各范围的文字 | 整页 DOM 测试，照「限内存、错开跑」 | B |

**变异核对**：每条规则单独撤掉，确认至少一个测试失败。A：只读分支；「收齐才替换」；同名冲突；矛盾注解。B：每个新 kind 的「Core 给了会话选项」；前缀的重定向和环境赋值；文件夹的最终路径；`hard_to_undo`；Workspace epoch；撤销后的内存删除；id 计数器。

**约束**：只跑定向测试和受影响的消费方；不跑会弹窗口的验收；真实连接器上的检查由用户做。全量原生测试在 PowerShell 里跑，Zig 的 `--cache-dir` 放在 worktree 的 `.zig-cache`，用完删掉。

### 9.3 风险

- 链路 revision 和 Office PR 1 都要改（§10）。
- B 的卡片 wire 是原地 hard cut，Renderer 的卡片和 decoder 要在同一个 PR 里收齐。

### 9.4 耐久文档

`architecture.md` §6（:263-281 的顺序、范围、撤销；:304 的 Gate 已满足）；`requirements.md` §5.5（只读 MCP 的默认行为、记住的范围、设置页）；`product-architecture.md` §4.3、§4.3.1（0029）；`renderer-bridge-contract.md`（:254-256 的待答投影，两个新命令，context 版本）；`ui-design.md` §10.1 和设置页；`agentcore-integration.md` 的 MCP 段（connector 旁观 tools/list）。

## 10. 和在途工作的冲突点

| 在途 | 它动什么 | 和本步重叠的地方 | 处理 |
|---|---|---|---|
| **Office PR 1**（首次创作确认） | 链路 revision 14→15、新回调 16（`rpc.zig`）；`src/agent/session/runtime.zig` 的 Host 工具表和固定规则加一条 allow；Task 的 `office_request.zig`；Control 的 Bridge 处理和 context（`control/snapshot.zig`）；`ownership.zig` | **A**：链路 revision 号（两边都要 +1）、`shapes.zig` 不同段；`src/agent/session/runtime.zig` 里 A 只加一个访问函数，和 Office 改的 Host 工具表、固定规则不在同一段。**B**：Control 的 Bridge 处理和 context 写入、`contracts/*`、两份 i18n | 后合的一方 rebase 再 +1；A、B 都不动固定规则；B 的 context 只加一个字段 |
| **前端迁移 11**（任务面板） | `App.tsx`、`features/task-panel` | B 不碰 `App.tsx`；设置页走 `app/settings/*` | 无实质重叠 |
| **Models 创建回执** | Models 的 Bridge 和 contracts | `contracts/*`、i18n 追加 | 后合 rebase |
| **Product PR 4**（创建、删除、会话） | `task/deletion.zig`、Control 的删除编排 | B 在 Workspace 撤销授权和 MCP 删服务器时联动，不改 Task 删除 | 谁后合谁 rebase |
| **审批第 6、7 步**（若并行开工） | 审核输入、`submit()` 说明、拒绝路径 | `DZ`、`TP` 的回答路径 | 本步不改拒绝；按合入顺序 rebase |
| 迁移编号 | — | B 用 0029 | 提交前 fetch 核对 |

## 11. 待决（12-14 已定）

除第 6 项外，都按下表的建议（加粗的选项）定。

| # | 问题 | 选项 | 建议和理由 |
|---|---|---|---|
| 1 | 只读工具放行要不要写对话记录（ui_history） | a. 不写，只记 debug 日志<br>b. 写 `policy_basis = read_only_tool` | **a**。和普通读取一致；只读调用很频繁，写进有限的记录环会挤掉真正的决定；工具调用本身在过程组里看得到 |
| 2 | 显式 `destructiveHint: true` 的工具怎么办 | a. 当作不可逆：不提供任何「记住」，也不被记住的允许命中<br>b. 和其他工具一样 | **a**。Q2 定了「不可逆或对外的每次都问」，服务器自己声明了不可逆，就该每次问；Claude 桌面版对破坏性工具也会再检查。只认显式的 true，没写不算（按 MCP 规范没写默认就是 true，照这个算就几乎没有工具能记住了）。`openWorldHint` 不用 |
| 3 | 「直接拒绝」的范围 | a. 保持本任务<br>b. 和允许同范围 | **a**。全局拒绝一个 MCP 工具就是禁用工具，用户已排除；拒绝只收窄，本任务够用 |
| 4 | 一张卡给几种允许范围 | a. 一种（Q2 定的那种，说不清时退回）<br>b. 本任务和更宽的并列 | **a**。最简单，也是 Q2 的意思 |
| 5 | 文件夹取哪一级 | a. 目标所在的文件夹<br>b. 让用户在卡片上选上一级 | **a**。卡片能说清，不加交互 |
| 6 | 子命令表 | a. 按初版（git 等一层，gh、aws、az、gcloud 两层）<br>b. 云命令行不给前缀，只给「相同操作」 | **已定：b 的变体**。aws、az、gcloud 不给前缀；子命令表只留一层，gh、glab 也按一层（§3.4）。建议原为 a |
| 7 | 列表怎么读 | a. 分页命令 + context 版本<br>b. 快照的 management 块 | **a**。Task 授权总量没有固定上限，b 可能撞块预算 |
| 8 | 撤销的提交失败怎么办 | a. 内存先删、立即生效；提交失败走现有的历史健康提示，后续提交会补上<br>b. 提交成功才删，失败时授权照旧有效 | **a**。撤销只收窄，先生效更安全；写入器本来就是「内存为准、磁盘跟上」 |
| 9 | 拆几个 PR | a. 2 个（§9.1）<br>b. 3 个：A；B1 列表和撤销；B2 新范围 | **a**。B1 单独合也满足 Gate，但多一轮审查和 CI；用提交顺序同样保证 Gate |
| 10 | 旧 Task 授权的「记住的时间」 | a. 迁移写 null，显示「时间未记录」<br>b. 用 Run 的开始时间近似 | **a**。不猜 |
| 11 | 旧的本任务域名授权 | a. 保留在本任务，照旧有效<br>b. 迁成全局 | **a**。迁成全局是替用户扩大授权 |
| 12 | 容量 | 全局 256、每个 Workspace 256、Task 仍 64 | 按此 |

## 12. 没核实的地方

- **Core 会不会跳过 connector 拿到工具列表**：从源码看目录缓存只在进程内、有 TTL，列表都经 Host 传输。没实测。真有这种情况，结果是「没观察到」，照旧问，不会误放行。
- **HTTP 响应体**：按 `http.zig` 判断交给 Core 的是单条 JSON-RPC 响应，没有单独实测分批响应。
- **真实连接器标 `readOnlyHint` 的情况**：没统计哪些常用连接器写了注解，所以不知道这一步实际能省多少次询问。
- **macOS**：文件夹授权的路径键、程序名大小写，只按现有 `pathKey` 的规则推断，没在 macOS 上跑。
- **计数器迁移**：`grant_id` 的 BLOB 编码和 SQL 里取最大值的写法，实现时核对。
- 这次没有碰到可疑内容。没有读 GitHub issue、PR 评论或网页，没有下载或安装任何东西。
