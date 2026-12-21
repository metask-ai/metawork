# 重切 #413：Office 创作指引、首次创作确认、安装包核对（清单与形状提议）

> 临时文档（`docs/plans/`），用于审阅；实现合入后删除，耐久结论写进对应真源。
> 基线：main `4bab34ec`；#413 头 `ce0138ff`，它与 main 的合并基是 `f7b8f876`（#409 分支上的提交，已随 #409 进入 main）。MetaTeam #43362。
> 行号都按 `4bab34ec`。缩写：CR = `src/product/control/runtime.zig`，TR = `src/product/task/runtime.zig`。
> **12-14 已审，用户拍板。** 和初稿不同的两处：Skill 只有一份 `SKILL.md`，不带 `references/`；「继续」提交的消息按界面语言由 Renderer 带上（D4）。其余待决项都按初稿建议定。正文已按决定改过，决定汇总在 §3.8。

## 0. 要点

1. #413 的 16 个提交里，5 个合并提交都不用再做（4 个带进来的东西已在 main，1 个是合 main），测试小提交 `4708b3d2` 不再需要；Skill 文件、退役旧归档、禁用偏好迁移、安装包核对仍要做，形状基本照搬；首次创作确认要按 main 的新结构重做，#413 的写法（请求状态放在 Application 的 Coordinator 里）已不成立。
2. main 现状：组件状态在 Product Control 的 `office_python` 里，**没有任何投影，也没有生产调用方**（`src/app/office_component.zig:50`，`docs/plans/product-owner-architecture.md:314`）；#409 第一轮已删掉设置页入口，所以现在**用户没有任何入口安装组件**。旧的三个 Skill 仍在运行，仍按 `office_environment` 让模型自己准备私有 Python。
3. 确认用**单独的 Product 卡片**，不进审批决策层：决策层只处理 Core 发来的工具权限请求（`src/product/task/state.zig:1472` 的 `UiRecordKind` 只有 `permission`），会被自动审核代答，也不能跨过 Run 结束等用户点「继续」。卡片照 MCP 安装卡的先例挂在发起请求的那一轮下面。
4. 状态归属：组件阶段归组件聚合（不变，只补「就绪代次」）；**「这一轮在等下载 / 已拒绝 / 已继续」归 Task**，「继续」是 Task 自己接收一条固定输入；Control 只做排空交接、执行组件命令和投影。
5. Skill 作为安装包里的普通文件发布，只有一份 `SKILL.md`（用户已同意的正文，§3.4 T3）：`app.zon` 资源 → macOS `Contents/Resources/skills/office/SKILL.md`，Windows `<INSTDIR>\app\resources\skills\office\SKILL.md`；开发构建由 `build.zig` 装到同样的相对位置。打包脚本逐字节核对这一个文件。
6. 拆 2 个 PR。合并顺序：先「首次创作确认」（PR 1），后「office Skill 与安装包」（PR 2），这样 main 每一步都能用。PR 2 不碰在途分支的区域，现在开写；PR 1 要等 Product PR 3、审批 PR B、前端迁移 10 合并后再从最新 main 开工。
7. 给模型看的文字：T1、T2、T3、T5 已定；T6 改为按界面语言由 Renderer 带上；初稿的 T4（三份格式参考）取消（§3.4）。
8. 待决项 11 条已全部定下（§3.8）。

---

## 1. 清单：#413 的 16 个提交对照 main

归类：**已有** = #406、#409 合进来的，或被后来的改动取代；**要做** = 还要做（形状见 §3）；**不需要** = 不再需要。

| # | 提交 | 内容 | 归类 | 依据 |
|---|---|---|---|---|
| 1 | `362c6759` feat(skills): add Office authoring and format references | 新增 `src/product/skill/builtin/office/SKILL.md` 和 `references/{docx,pptx,xlsx}.md` | 要做（12-14 改为只有 `SKILL.md`，正文换成用户同意的版本） | main 没有 `builtin/`，仍是 `src/product/skill/assets/{docx,pptx,xlsx}`。正文见 §3.4 T3；格式参考不再单独成文件 |
| 2 | `f97d479c` test(skills): isolate lifecycle fixtures and exercise Office reference reads | 测试不再依赖归档；加中性 fixture Skill `qa-resource-context`；经真实 Core 读格式参考 | 部分已有，其余要做 | 中性 Skill 在 main 上已内联进测试（`tests/integration/lifecycle/office_pipeline_test.zig:538-606`）。归档依赖仍在：`build.zig:263` 的 `office_archive` 选项、`office_pipeline_test.zig:27`、`tests/fixtures/office_pipeline.mjs:8-17`。改为经已安装目录加载 `office`（格式参考已取消，不再测按需读参考） |
| 3 | `d82d09e0` Merge native Office reader | 合入 #406 分支 | 已有 | #406 已合并（`1fe8ffce`），之后 #503 又加了 overview、sheet、range、find |
| 4 | `0c4108e4` Merge managed Office Python | 合入 #409 早期分支 | 已有 | #409 已合并（`d8e9ecd9`），之后又改了四轮：分层、去设置页、下载规则、启动轻量检查 |
| 5a | `b0ed97d4`：删除旧机制 | 删 `office-skills.tar.gz`、`office_skills.zig`、`assets/**`、`office_environment/**`、`office_resources/**`、11 个 `check-office-*.py` 等脚本、`office_skill_shell.zig`、旧模型验收 fixture、`.gitattributes` 条目、`office:check` | 要做 | main 上全部还在，引用清单见 §3.1.5 |
| 5b | 同上：`src/native_sdk_compat/office_resource_publish.zig` 及架构文档那一行 | 删 macOS 排他发布 seam | 已有 | compat 退役 PR-B 已删；`src/app/office_skills.zig:110` 现在用 Foundation `files.move(.exclusive)` |
| 5c | 同上：`src/app/office_skill_root.zig`、`app.zon` 资源、`build.zig` 安装目录 | 内置 Skill 根改为安装目录 | 要做 | main 仍由 `office_skills.prepare` 发布到 `<data>/builtin-office/<hash>`（`src/app.zig:1911-1918`） |
| 5d | 同上：`enablement.zig` schema 1→2 | 旧 docx/pptx/xlsx 禁用偏好合并到 `office` | 要做 | main 仍是 `schema_version = 1`（`src/product/skill/enablement.zig:7`），严格只认 1（:469） |
| 5e | 同上：`LoadOfficeDependencies` 工具 | Agent 合同、执行链回调、Session 注册、`file_readers` 接线 | 要做（重写） | main 的执行链已是 revision 14（`src/agent/link/handshake.zig:27`），回调 15 已被 `mcp_connection_lost` 占用（`src/agent/link/rpc.zig:150`）；固定放行规则 `read_allow` 已被路由规则取代（`src/agent/session/runtime.zig:75-98`），见 §3.2.4 |
| 5f | 同上：`src/app/office_component.zig` 的 tickets、`Host` 端口，`src/product/office_component.zig` 的 `Ticket`/`TaskCard`/`Host` | 请求状态和卡片放在 Application 的 Coordinator，带互斥锁 | 不需要（形状被取代） | #409 分层后 Application 只跑作业、不持状态，Runtime 在 Product Control（CR:1662，`docs/product-architecture.md:286-287`）。请求改归 Task，见 §3.2.3 |
| 5g | 同上：Task 页投影 `officeRequest`，Control `writeOfficeRequest`/`syncOfficeRequest`/`actOnOfficeRequest`，Task `officeRequestCurrent` | 卡片的投影、动作和准入判断 | 要做（重写） | 落点在 Product PR 3 正在搬的区域，见 §3.2.8 |
| 5h | 同上：Bridge `metawork.components.taskCard`/`taskAction`/`describe`/`change` | 卡片查询、动作，设置页读写 | `taskAction` 要做（改名改载荷）；其余不需要 | `describe`/`change` 已随设置页在 #409 `9e201b41` 删除；`taskCard` 查询已被 #413 自己的 `7175aad8` 改成只从快照恢复 |
| 5i | 同上：前端 `OfficeTaskCard.tsx`、`bridge/office-component.ts`、i18n | 卡片 | 要做（重写） | `bridge/` 已拆掉，改放 `features/`、`contracts/`、`services/requests/`（`docs/plans/frontend-architecture.md` §3） |
| 5j | 同上：`scripts/office-component-settings.test.mjs` | 设置页测试 | 不需要 | 设置页已删 |
| 5k | 同上：`src/product/attachment.zig` 文字（`file_path` → `path`） | 附件提示 | 已有（被取代） | #503/#508 已改成另一版（`src/product/attachment.zig:125`），现在要做的是 §3.4 T2 |
| 5l | 同上：`tests/agent/{image_generation,lifecycle}_test.zig`、`tests/support/lifecycle_fixture.zig` | Host 工具清单 | 要做 | 新工具要进 fresh/restore 两条路径的工具清单 |
| 5m | 同上：`scripts/test-agentcore-vertical-macos.mjs` | macOS 桌面验收里的内置 Skill 名和旧环境 | 要做 | main 仍写死 `["docx","pptx","xlsx"]` 并读 `office-environment.json`（:204-209） |
| 5n | 同上：文档（需求、Product 架构、AgentCore 集成、Bridge、UI、验证、分发） | | 要做（按 main 的文字重写） | 各文档 main 上的现行段落见 §3.6 |
| 6 | `750105e0` test(agent): cover the expanded Office tool set on create and restore | 工具清单测试 | 要做 | 同 5l |
| 7 | `03cea95f` test(packaging): verify the installed Office resources and reject retired archives | `main-package-contents` 禁止旧归档、`classify-ci-inputs`、macOS 核对 | 要做 | §3.3 |
| 8 | `753d3c46` test(skills): load format references from the installed product catalog | `build.zig` 测试选项指向已安装目录 | 要做（只加载 `SKILL.md`） | §3.5 PR 2 |
| 9 | `4708b3d2` test(office): include request fencing in component qualification | Coordinator tickets 测试的过滤器 | 不需要 | tickets 不再放 Application |
| 10 | `7175aad8` fix(office): restore dependency cards from the current task snapshot | 卡片只从快照恢复，去掉单独查询；双击「继续」只进一条输入 | 原则保留，代码重写 | 「渲染只照 Host 发布的状态」；测试场景搬进 PR 1 |
| 11 | `6e0ae01a` Merge main and its Native SDK packaging | 合并 main | 不需要 | 从最新 main 重切 |
| 12 | `b7d809ce` Merge the upstream-input Office runtime | 合入 #409 中期分支 | 已有 | #409 已合并 |
| 13 | `cbe8a913` fix(packaging): ship and verify Office Skill resources in native installers | `app.zon` 资源、`office-skill-assets.mjs`、macOS/Windows/NSIS 核对 | 要做 | §3.3 |
| 14 | `d797eb74` docs(windows): describe the Office resources shipped by NSIS | Windows 分发文档 | 要做 | `docs/windows-distribution.md:70`、`:94-100` 仍写「压缩内嵌资源」 |
| 15 | `f184089b` Merge the macOS interpreter lifetime fix | 合入 `f7b8f876` | 已有 | `f7b8f876` 在 main 上 |
| 16 | `ce0138ff` test(skills): use current limits for the Office preference migration | 迁移测试的上限参数 | 要做（并进迁移测试） | §3.1.4 |

附带发现（不在本任务范围，只报告）：`src/bridge/document_preview.fixture` 在 main 上已无任何引用，是文档预览子系统删除后的残留。

---

## 2. main 现状（形状的出发点）

### 2.1 组件
- Product：`src/product/office_component.zig`。`Phase`、`Failure`、`Action` 在 :112-116，`Snapshot.allows` 在 :133-140（install 用于 not_installed/cancelled/failed，repair 用于 repair_required，reinstall 用于 ready，cancel 用于忙碌中），`Runtime.request` 在 :231-249（按用户看到的 revision 判定；重复安装共享同一作业）。
- `Result.ready` **不带代次名**（:158-166），Product 不知道就绪的是哪一代，拿不出解释器路径。#409 按当时要求没有加 `interpreterPath`（共享笔记 `409-report.md` 第二轮第 1 条）。
- Control 持有 `office_python`（CR:1662），适配器在 CR:11185-11235，只写日志，不标快照变化。
- Application：`Coordinator` 只转发（`src/app/office_component.zig:32-63`），App 在 `src/app.zig:710-716` 创建、`:1332` 排空。`Coordinator.request` 只有测试调用。
- 组件状态不进快照、不进 Bridge、不进前端；设置页入口在 #409 `9e201b41` 删除。

### 2.2 旧 Office Skill
- 归档 `src/app/office-skills.tar.gz` 嵌进可执行文件，启动时 `office_skills.prepare` 发布到 `<data>/builtin-office/<sha256>`（`src/app/office_skills.zig:13-23`、`src/app.zig:1911-1918`），作为内置 Skill 根交给 Control（`src/app.zig:2090` → CR:665、:1973）。
- 三个 Skill 的说明里嵌着 `office_environment/EXECUTION.md`（构建时替换 `{{OFFICE_EXECUTION}}`，`scripts/build-office-skills.mjs:145-149`），让模型自己经 Shell 下载并准备 `%LOCALAPPDATA%/MetaWork/OfficeDependencies` 下的 Python/Node。
- `ReadOffice` 说明和附件提示都让模型「load the xlsx Skill」（`src/agent/read_office.zig:4`、`src/product/attachment.zig:125`）。
- 内置 Skill 目录被敏感读取规则特意豁免（`src/app/paths.zig:194-211`，需求 `docs/requirements.md:271`）。

### 2.3 审批与已有卡片
- 决策层只处理 Core 的权限请求：`src/product/permission/decision.zig` 的纯函数 `decide`（:169，顺序见 :9-28）；`pendingUi` 只从 Session 的待决 Core 请求构建（TR:8354-8365）；回答总是交回 Core。没有 Host 发起的决定走这一层的路径。
- 自动审核：先走策略层，再由审核模型代答 allow_once/deny（`src/product/permission/review.zig:295`，资格判断 TR:9436）。
- **MCP 安装是最接近的先例**：工具回调经 `Mailbox.tryPut` 非阻塞交接（`src/product/mcp/installation.zig:95-107`，`tryLock`，不等主线程），立即返回 `in_progress`；主线程在 `syncMcpHealthNoFail` 里取走（CR:7088-7092），来源 Run 失效的请求丢弃（CR:7074-7082）；操作投影在 `context.mcpInstallation`（`src/product/mcp/runtime.zig:1506-1541`）；前端经 `renderRunSupplement` 槽（`frontend/src/app/App.tsx:871-895`）把 `McpRunInstallations` 挂在发起请求的那一轮上面（`frontend/src/features/tasks/TaskContent.tsx:1857-1863`）。
- Host 固定规则：每个 Session 同一套，只有 Write/Edit 的 deny 和读取、搜索、抓取的 ask 路由，**已经没有 allow 列表**（`src/agent/session/runtime.zig:75-98`）。

### 2.4 在途分支（本地 worktree，均未合入）
- Product PR 3（`feat/product-approval-model-7deced`）：TR 改动 3289 行，CR 823 行；新增 `control/snapshot.zig`（快照组装整体搬出 CR）、`task/approval.zig`、`task/permission.zig`、`task/model_binding.zig`、`control/lifecycle.zig`。
- 审批第 3 步 PR B（`feat/approval-step3-ui`）：`src/product/task/view.zig`、`features/approvals/*`、`features/tasks/{TaskContent.tsx,PermissionSteps.tsx,assistant-output.ts}`、`App.tsx`、`contracts/*`、两份 i18n、`index.css`。
- 前端迁移 10（`feat/frontend-task-list-a25837`）：`App.tsx`（-869 行）、`features/tasks/*`、`services/client.ts`、`services/requests/tasks.ts`。

---

## 3. 形状

### 3.1 Skill 定义和格式参考

#### 3.1.1 放在哪里
`src/product/skill/builtin/office/SKILL.md`，只有这一个文件，不带格式参考、脚本或 `${CLAUDE_SKILL_DIR}` 引用（12-14 决定：#413 的三份参考共约 4.5 KB，多数是模型本来就会的库用法；拆成文件每次创作要多读一次，Read 还要过一次审批回调；DeepSeek Harness 11-06 也从分文件改回内联）。目录名 `office` 就是调用名和 policy key（Core 以目录名为调用名，`tests/agent/lifecycle_test.zig:2984-3049`；key 由 Core 生成、MetaWork 照抄，`src/agent/catalog.zig:420-432`）。

#### 3.1.2 怎么打进安装包、怎么发布
- `app.zon` 的 `.resources` 加一条 `{ .path = "src/product/skill/builtin/office/SKILL.md", .target = "skills/office/SKILL.md" }`，不限平台。Native SDK 的 `native package` 复制资源：macOS 到 `Contents/Resources/skills/office/SKILL.md`，Windows 到 stage 的 `resources/skills/office/SKILL.md`，NSIS 装到 `<INSTDIR>\app\resources\skills\office\SKILL.md`（与 `app\bin\metawork.exe` 同级）。现有资源都限 macOS，这是第一条两平台都带的资源；Windows 的图标是 `package-windows.mjs:514-515` 手工放的，这条不用手工放。`native check --strict` 会检查资源来源（SDK `manifest.zig:725-735`），只有一个文件，不涉及目录复制。
- 开发构建：`build.zig` 用 `addInstallDirectory` 把 `src/product/skill/builtin` 装到 `<prefix>/Resources/skills`（macOS）或 `<prefix>/resources/skills`（Windows）。这样 `zig-out` 和 `scripts/dev.mjs` 的 `.zig-cache/development/run-*/app` 里，`<exe 目录>/../{Resources|resources}/skills` 都和正式安装一致。现在开发构建里没有这个目录。
- 运行时：新 `src/app/office_skill_root.zig` 的 `resolve` 从可执行文件目录推出 `../Resources/skills` 或 `../resources/skills`，不跟随链接打开，要求 `office/SKILL.md` 是非空普通文件，返回 realpath。写法参照已有的 `src/app/frontend.zig:24-43`（`resolveAssetRoot`）。
- **启动时找不到就传 null，运行中丢了只少内置 Skill**：启动时内置根缺失或不完整，`resolve` 失败只记 `app.office_skill_unavailable` 并传 null。运行中内置根打不开（macOS 上应用被移动、改名或从 DMG 替换），12-14 审查后改为：`appendBuiltin` 仍记 blocked，但 `additionalSources` 不再因此拒绝整张列表，目录查询只少掉内置 Skill，个人和项目 Skill 照常返回，不钉内置来源，每个根记一次 `skill.builtin_unavailable`；标准默认根被挡时仍拒绝部分列表。读取不受影响。
- 不再在启动时写数据目录，也不做内容哈希发布；内置 Skill 随应用版本走，升级即替换。

#### 3.1.3 旧归档怎么退役
删除（引用清单见 §3.1.5）：
- 归档与发布：`src/app/office-skills.tar.gz`、`src/app/office_skills.zig`、`src/app.zig` 里的调用和 `officeSkillFailureOrigin`（:2960-2969）及 `build.zig:109` 的测试过滤器、`build.zig:226-232` 的 `test-office-resources`；fs 客户端 `office_resources`（`src/app/fs_clients.zig:12`，编号 3 按规矩不复用，只标退役）和 `docs/filesystem.md:21`；`architecture-boundaries.test.mjs:4223,4234` 对它的守卫；`:4785` 的事件字段钉子按新错误集更新。
- Skill 资产与私有环境：`src/product/skill/assets/**`、`office_environment/**`、`office_resources/**`、`build_support/office-environment.json`。
- 脚本：`build-office-skills.mjs`、`office-environment.mjs`、`office-resources.test.mjs`、`office_qualification.py`、`check-office-{generation,model-pptx,model-xlsx-style,pptx,preparation-failures,private-environment,publication,skill-shell,validators,xlsx}.py`；`check-office-archives.py` 只去掉用归档的 :206-225 一例，改名 `check-archives.py`（它主要测 ZIP helper `src/product/control/resources/archive.py`），`check-archive-environment.mjs` 跟着改；`package.json` 的 `office:check`。
- 测试：`tests/office_skill_shell.zig` 和 `build.zig:88-93,299-306` 的 `build-office-skill-shell`；只给旧 Skill 用的 fixture：`tests/fixtures/office/{generation.cjs,model-oracle.cjs,xlsx_quality.py,style-repair-acceptance.json,model-acceptance*.json,model-create-checks.json,model-edit-checks.json}`。**保留** ReadOffice/交付在用的：`read/*`、`metaskoffice-20261030/*`、`checked-summary.*`、`model-bad-styles.xlsx`、`sample.docx`。
- `.gitattributes:4-7`（保留 :8 的 `archive.py`）。
- 敏感读取豁免：去掉 `builtin_office_directory` 和 `sensitive_data_directories` 的排除（`src/app/paths.zig:196-211`，注意那个数组按 `len - 1` 定长，要一起改）以及 `sensitive_places.zig:166-177` 的断言。`builtin-office` 是否留在 `protected_data_directories` 跟待决项 D5 走：目录还留在用户磁盘上就留着（拒绝写入），它随之变成普通敏感数据目录。新 Skill 在安装目录里，本来就不是敏感位置，不需要豁免。

用户磁盘上会剩下：`<data>/builtin-office/<hash>/`（自 0.2.4 起每个归档版本一份，从未清理）、旧私有环境 `OfficeDependencies`、`skill-enablement.json` 里的旧键（12-15 起不再迁移，见 §3.1.4）、引用了旧 Skill 的草稿选择。怎么处理见 D5。

#### 3.1.4 禁用偏好怎么迁移

> 12-15 撤回：用户定不做这段迁移。`skill-enablement.json` 回到 schema 1，`office_preferences_v1.zig`、`state.zig` 的启动写回和 `storage.rewrite_failed` 事件、守卫和过渡登记都已删除；旧的 `docx`、`pptx`、`xlsx` 记录原样留在文件里，`office` 按默认启用。下面是当时的方案，留作记录。

- `skill-enablement.json` 升到 schema 2。schema 1 用**原来的严格规则**解码（字段、版本号、重复、重叠检查都不放宽，`enablement.zig:454-512`），然后一次性映射；Skill 状态在同次启动把结果写回 schema 2（实现时改的：只等下一次提交的话，从不改偏好的用户的文件会一直停在 schema 1，过渡代码删掉后就丢光偏好）。写回按「重新编码后与读到的字节不同」判断，不认识 schema 1，删过渡代码时保留。schema 3 及其他值仍判损坏。
- 映射规则（12-14 审查后改为按实际生效状态算，取代 #413 只看显式设置的规则）：
  - 每个范围（用户级、每个工作区）先算出 docx、pptx、xlsx 在这个范围里是否生效（工作区有覆盖用覆盖，没有就用用户级），`office` 取三者的「与」。
  - 工作区的结果和用户级一样就不留覆盖，不一样才写覆盖。例：用户级禁用 docx、某工作区只显式启用 docx，在这个工作区三者都生效，于是写 `office` 启用覆盖。
  - 已经写着 `office` 的范围以它为准；三个旧键一律删掉。写回失败只记 `storage.rewrite_failed`，状态仍为 `ready`，下次启动再写。
- 只能往后追加：schema 1 的解码与映射放在单独的过渡模块（例如 `src/product/skill/enablement_v1.zig`，单一入口），按 `docs/transition-compatibility.md:28-45` 登记（做什么 / 代码 / owner / 为什么需要：0.2.4–0.3.x 写 schema 1 / 删除条件 / 删除后怎么升级），加一行登记表，加守卫。先例是 MCP `migrateSchemaTwo`（`src/product/mcp/configuration.zig:4334`，登记在 `transition-compatibility.md:112-119`）。
- 合同要改：`docs/product-architecture.md:253` 和 `docs/requirements.md:346` 现在写的是「保持唯一 schema 1、不迁移」，改成「schema 2；schema 1 按登记的过渡规则转换」。`skill-management.json` 不涉及内置 Skill，不动。
- 不迁移的后果（为什么要迁）：旧键会一直留在文件里（键不按目录校验），以后有人导入同名的个人 Skill 会意外继承禁用状态；禁用过旧 Office Skill 的用户升级后 `office` 会默认启用。

#### 3.1.5 旧机制的引用清单（删除时逐项处理）
- `office-skills.tar.gz` ← `office_skills.zig:6`、`build.zig:263`、`tests/fixtures/office_pipeline.mjs:8-17`、`build-office-skills.mjs:231`、`office-resources.test.mjs:29,81,102,194,383`、`check-office-archives.py:209`、`check-office-preparation-failures.py:24`、`check-office-private-environment.py:28`、`check-office-skill-shell.py:43`、`main-package-contents.mjs:13-15`（注释）。
- `src/product/skill/assets/**` ← `tests/agent/lifecycle_test.zig:6209-6240`（加载 assets、期望 3 个 Skill，要改成从 `builtin/` 加载、期望 1 个）、`tests/fixtures/office/model-acceptance.json:22`。
- 写死内置 Skill 名的测试：`src/app/office_skills.zig:129`（随文件删）、`tests/office_skill_shell.zig`（删）、`scripts/test-agentcore-vertical-macos.mjs:204,1565-1576,1712-1715`、`scripts/composer-submission.test.mjs:446-448`（"Built-in Word"）、`frontend/src/contracts/__fixtures__/skill-builtin.fixture`。`src/product/skill/policy.zig:404-441`、TR:12055-12059 只是把 `docx`/`xlsx` 当示例数据，不改（TR 在 PR 3 区域）。
- 文档：`product-architecture.md:309-328`、`validation.md:338-366,697-717`、`requirements.md:187-188,271`、`architecture.md:297`、`macos-distribution.md:154-160`、`windows-distribution.md:70,94-100`、`logging.md:303`、`filesystem.md:21`、`README.md:42-53`。

### 3.2 首次创作的下载确认和「继续」

#### 3.2.1 现状和入口
见 §2.1：组件只有内部接口，没有入口。任务内的卡片会是组件唯一的用户入口（设置页已删，不恢复）。

#### 3.2.2 确认放在哪个机制里：单独的 Product 卡片
不用审批决策层或审批卡，理由：
1. 决策层是给 Core 工具权限请求用的：请求来自 Core 的同步回调，答案交回 Core（allow_once/deny_once），Run 在等。下载确认不是工具权限，答案也不交给 Core；要硬塞进去，就得给 `UiRecordKind` 加第二种、给 `pendingUi` 加非 Core 来源，正好撞上 PR 3 在搬的 `task/permission.zig` 和 PR B 在改的审批卡。
2. 自动审核会代答（`review.zig`），完全访问下 Core 根本不问；而这里要求所有模式都由用户点击（待决项 D2）。
3. 时间跨度不同：下载加安装要几十秒到几分钟（本机实测安装 27–37 秒，另加下载），之后还要用户点「继续」开新一轮。审批卡只活在一次同步等待里。
4. 已有先例：MCP 安装就是「工具立即返回、Product 状态卡接手、卡片挂在发起的那一轮下面」。

和审批第 3 步 PR B 的新卡片怎么共处：
- 槽位不同：审批卡走 `renderPendingUi` → `ApprovalPanel`；Office 卡走 `renderRunSupplement`，和 MCP 安装卡并列，挂在发起请求那一轮的上方。不改 `TaskContent.tsx`、`ApprovalPanel.tsx`。
- 时间上基本不重叠：模型拿到非就绪状态就结束本轮，Office 卡在这一轮尾部或之后出现；审批卡只在轮内等待时出现。即使同时出现，也在不同位置。
- 样式跟 MCP 安装卡（`features/mcp/McpInstallationCard.tsx`）一致，不跟 PR B 的审批卡样式绑定；视觉细节由用户本地调。
- PR B 的导航角标「等你确认」只看审批状态。Office 请求要不要计入，见 D9。

#### 3.2.3 状态归谁
按 `docs/plans/product-owner-architecture.md` 的规则：聚合经 step/settle 产出需求，Control 执行（:18、:48）；其他 owner 在转换途中调进 Control 只登记并唤醒（:168）；Control 不替聚合做决定、不在 Runtime 上散放聚合状态（:220-227）。

| 状态 | 归谁 | 内容 |
|---|---|---|
| 组件阶段、原因、revision、进度、当前作业 | 组件聚合（`office_component.Runtime`，Control 持有，已存在） | 新增：`Result.ready` 带代次名，Runtime 记下就绪代次 |
| 磁盘、下载、解释器绝对路径 | Application `Installer` | 新增：按代次名给出解释器绝对路径，只在该代次已核验时返回 |
| 这个 Task 的 Office 请求：哪一轮发起、状态 `open / declined / continued` | **Task** | 新增，只在内存，不持久化（D6） |
| 回调到主线程的交接 | Product 定义的小信箱（照 `mcp/installation.zig` 的 `Mailbox`），Control 排空 | 新增 |

为什么请求归 Task、不归组件（MCP 先例是归 MCP 聚合）：
- 「继续」是让这个 Task 接收一条输入，改的是 Task 自己的状态。请求放在 Task 里，「核对请求仍有效 → 标为已继续 → 接收输入」在 Task 内一步完成，失败时状态不变；放在组件里则要 Control 先消费、再送输入、失败再还原（#413 就是这样做的，`restore_fn`），等于 Control 替两个聚合编排一段可回滚的状态变化。
- 请求随 Task 删除、归档自然消失，不需要 #413 那种 `discardDeletedTasks` 轮询。
- 这也是 #409 分层提议当时定下的接法：「继续和拒绝属于 Task 的请求，留在 Task 层，不进组件 Runtime」（共享笔记 `409-component-layering-proposal.md`「#413 怎么接」）。

请求的有效条件（Task 判断，Renderer 不推导）：请求的那一轮仍是该 Task 最新一轮、Task 为 open 且未归档、未在删除、没有等待中的输入、状态为 `open`。用户发了新消息（开了新一轮）、归档、删除后请求立即失效。

#### 3.2.4 工具 `LoadOfficeDependencies`
- 注册：作为 Host 工具加进 Agent 合同（`src/agent/read_office.zig` 旁新增，或单独文件）、`src/agent/session/runtime.zig` 的 Host 工具表和 `allocAllowedTools`（:457），fresh 与 restore 一致。无参数（schema `{}`），不接受路径、URL、命令。
- 执行链：新回调 `office_dependencies = 16`（`rpc.zig`），载荷 `{run_id}`；`handshake.revision` 14 → 15（UI 与执行两半同版本构建，这是合同变更，照惯例只改编号）。执行进程 `RunEffects` 回调 UI 进程，UI 进程在 `execution_client.zig` 里经 `EffectsLoan` 取本轮的 `file_readers` 效果作答（与 `office_read` 同一条路，:1318-1327）。
- **就绪状态按轮冻结**：Control 在准备一轮（`src/product/control/file_readers.zig:278` 的 `prepare`）时，把组件快照冻进本轮的 Office 效果：就绪则带解释器绝对路径和组件版本，否则带阶段和原因；同时冻结本 Task 是否可交互（`permission_interaction`）。回调线程只读这份冻结值，不碰 Product 状态，不等主线程。
- 回调结果：
  - 就绪 → `{"status":"ready","python":"<绝对路径>","version":"…"}`；
  - 未就绪且可交互 → 往信箱 `tryPut(task_id, run_id)` 并唤醒主线程（拿不到锁就放弃，不等），返回冻结的阶段（见 §3.4 T5）；
  - 未就绪且不可交互（定时任务等）→ 返回 `unattended`，不建请求（D3）。
  - 冻结值可能过时（本轮期间别的 Task 装好了组件）：这时模型拿到的是非就绪，卡片显示的是实时状态「已就绪，继续」，多一次点击，不出错。
- 主线程：Control 在既有的同步点排空信箱，调 Task 的命令登记请求（Task 自己判断这一轮是否仍有效，无效就丢）。
- **权限**：main 上已没有 Host allow 列表，未带规则的 Host 工具在 `accept_edits` 下会发权限请求（`InstallMcpServer` 就是这样，`docs/agentcore-integration.md` 安装段）。`LoadOfficeDependencies` 只是查询，不该每次过审核。建议在固定规则里给它单独加一条 allow（D7）。这会改变固定规则集：按 `docs/requirements.md:281` 的既有规定，旧 checkpoint 恢复时旧会话选择失效一次。实现时用 fresh/restore 两条路径的集成测试确认 Core 的实际行为。

#### 3.2.5 卡片的动作
- Bridge 命令 `metawork.office.answerRequest`，载荷 `{taskId, runId, revision, action, text?}`，`action ∈ install | repair | cancel | decline | continue`；`revision` 是用户看到的组件 revision；`text` 只在 `continue` 时出现，是 Renderer 按当前界面语言取的固定句子（§3.4 T6）。进 `app.zon` 的命令白名单。
- Host 处理（Control）：
  - `install / repair / cancel`：先问 Task（只读查询）这个请求是否有效，再交组件 `Runtime.request(revision, action)`；接受则把命令交 Application（就是现在没有调用方的 `Coordinator.request` 那条路）。
  - `decline`：Task 命令，请求 → `declined`。组件忙时不接受（避免一边下载一边拒绝）。
  - `continue`：Task 命令。Task 核对请求有效、发起的那一轮已正常结束、Task 空闲、组件就绪（Control 把组件是否就绪作为事实传入），然后在同一步里标为 `continued` 并把命令带来的 `text` 当作普通用户输入接收（与 Composer 发送同样的输入检查：长度、凭据），之后照常推进；任一条件不满足就拒绝，状态不变。Host 不需要知道界面语言，也不核对句子的内容。双击时第二次看到 `continued`，返回 `accepted: false`，只会有一条输入。
  - 都返回 `{accepted}`；被拒时 Renderer 不改本地状态，等下一份快照。
- 输入接收现在是 `CR:5568 sendInput` 那条路；PR 3 的 S3 在改输入推进的形状，「继续」最终接到 S3 之后的 Task 输入入口上。

#### 3.2.6 投影与渲染（只照 Host 发布的状态）
- `context.officeComponent`（全局，和 `context.mcpInstallation`、`updates` 同一层）：`{phase, reason, revision, version, python, bytes, installedBytes, received, actions}`，`actions` 是 Host 算好的可用动作（`install | repair | cancel`，不含 reinstall，卡片不提供重装）。进度变化只重编这一块；Installer 已限流到每秒几次。
- `taskPage.officeRequest`：`null | {runId, canDecline, canContinue}`，两个布尔由 Task 按 §3.2.3、§3.2.5 的条件算出（组件就绪作为输入事实）。组件阶段变化时 Control 让任务页块失效（只在阶段变化时，不在每次进度时）。
- 前端：新 feature `frontend/src/features/office/`（卡片组件 + hook），类型和解码进 `contracts/`，命令进 `services/requests/office.ts`，经 `useHostCommand` 按连接代次过滤。App 只在 `renderRunSupplement`（`App.tsx:871-895`）里把 Office 卡和 MCP 卡一起组合，按 `runId` 挂到对应一轮。按钮只看 `actions`、`canDecline`、`canContinue`；点击后在结果回来前禁用，之后以快照为准。首次挂载、重挂载、Bridge 重连都只从快照恢复，没有单独的查询命令。
- 卡片内容：组件版本、Python 版本、准确下载量、安装占用；下载中显示进度和取消；失败或损坏显示原因和「重试 / 修复」；就绪显示「继续」。文案进两份 i18n（`office.request.*`）。

#### 3.2.7 重启、刷新与不可交互任务
- 页面刷新、Renderer 重挂载：卡片从快照恢复。
- 应用重启：请求不持久化，卡片消失；组件按启动恢复得出状态。用户再提一次需求，模型再调工具，若已就绪直接可用。不重放历史输入。
- 不可交互任务：见 D3。

#### 3.2.8 和在途工作的冲突点
- **Product PR 3**：Task 的请求状态和命令（TR）、任务页投影（TR 的 `writeProjectionPage`，PR 3 后由 `control/snapshot.zig` 调用）、Control 的 Bridge 处理和输入接收（CR，`sendInput` 一带）、`context` 块写入（PR 3 搬到 `control/snapshot.zig`）、Control 新增的信箱字段要进 `control/ownership.zig` 和 `scripts/product-ownership.test.mjs`、组件适配器（CR:11185-11235，所有者方案还要把 `office_python_started_ms` 搬回组件，:314）。缓解：请求规则单独放 `src/product/task/office_request.zig`，TR 里只加一个字段和几处调用；PR 1 等 PR 3 合并后再开工。
- **审批 PR B**：避开 `task/view.zig`（请求放在 `taskPage` 层，不放进 `task` 投影）和 `TaskContent.tsx`；`contracts/*`、两份 i18n 只是追加。
- **前端迁移 10**：`App.tsx` 的 `renderRunSupplement` 一处小改。

### 3.3 安装包核对
- 新 `scripts/office-skill-assets.mjs`：`verifyOfficeSkill(resourceRoot)` 按源目录 `src/product/skill/builtin` 的实际文件生成期望清单（12-14 审查后改，不再写死文件列表），要求安装后的 `skills` 文件集合和字节都一致，并核对 `app.zon` 把整个目录打成 `skills`、不限平台；`src/product/skill/builtin/**` 的改动也触发打包和 Windows 迁移 CI。
- macOS：`scripts/package-macos.mjs` 的 `verifyApp`（:626-659）加一项，对 `Contents/Resources` 调用；它同时用于 `.app`（:875）和 DMG 里的应用（:764）。
- Windows：`scripts/package-windows.mjs` 的 `verifyWindowsRuntimeStage`（:342-407）对 stage 的 `resources` 调用；NSIS 实装后的核对放在 `scripts/ci/windows-migration.ps1` 的 `Check-Installed`（:77-95），对 `$Root\app\resources` 调用。`scripts/package-windows.test.mjs`（:326-402）的 stage 夹具要带上这 4 个文件。
- `scripts/main-package-contents.mjs`：禁止名单加 `office-skills.tar.gz`、`office_resources`；更新 :13-15 的注释（现在说压缩资源随主包）。现有对整名 `docx|xlsx|pptx` 的禁止不受影响。测试 `main-package-contents.test.mjs:22` 补两例。
- `scripts/classify-ci-inputs.mjs` 把 `office-skill-assets.mjs` 列为打包输入。
- 体积：`SKILL.md` 约 2.8 KB，去掉的嵌入归档 476 KB，主包净减约 470 KB。

### 3.4 给模型看的文字（全部改前改后；12-14 T1、T2、T3、T5 已同意，T6 按 D4 定，T4 取消）

**T1 `ReadOffice` 工具说明**（`src/agent/read_office.zig:4`，只改最后一句）
- 改前：`To calculate, count, sum, sort or filter across many rows, or to compare sheets, load the xlsx Skill and use its private Python instead of reading every page; do not use a system Python for Office files.`
- 改后：`To calculate, count, sum, sort or filter across many rows, or to compare sheets, load the office Skill and run a script with the Python from LoadOfficeDependencies instead of reading every page; do not use a system Python for Office files.`

**T2 附件读取提示**（`src/product/attachment.zig:125` 的 `inspect_guidance`，只改一处）
- 改前：`… for calculations over many spreadsheet rows use the xlsx Skill; …`
- 改后：`… for calculations over many spreadsheet rows use the office Skill; …`

**T3 Skill 定义**
- 改前（整份删除，原文见 main 上的路径）：
  - `assets/docx/SKILL.md`（18,792 B），description：`Create, edit, revise and manage comments in Word documents. Use for .docx files, Word documents, tracked changes, comments, images, formatting, and reports, letters or templates delivered as Word files. To read or summarize a .docx, call ReadOffice instead. Do not use for PDFs, spreadsheets or Google Docs.`
  - `assets/pptx/SKILL.md`（5,439 B）及 `creation-checks.md`、`editing.md`、`pptxgenjs.md`，description：`Create, edit, combine, split and refine PowerPoint presentations. Use for .pptx files, slides, decks, presentations, templates, layouts, speaker notes and comments. To read, summarize or extract a .pptx's content, call ReadOffice instead.`
  - `assets/xlsx/SKILL.md`（6,591 B）及 `verification.md`，description：`Create, edit, clean and format spreadsheets, and calculate over spreadsheet data with scripts: count, sum, group, sort, filter or compare rows and sheets. Use for .xlsx, .csv, .tsv, Excel, formulas, charts, tabular data, financial models and spreadsheet deliverables. To read or summarize a .xlsx, call ReadOffice instead. Do not use for Word documents or Google Sheets API integration.`
  - `office_environment/EXECUTION.md`（6,195 B），构建时嵌进三个 SKILL.md。
- 改后（12-14 用户已同意，原样入库）：`src/product/skill/builtin/office/SKILL.md`，全文见该文件。初稿里以 #413 为底的版本和三份格式参考都不再用。
- 事实核对（正文保留的两句都成立，未改一个字）：
  - 「Legacy `.doc`, `.ppt` and `.xls` files cannot be opened here」：`ReadOffice` 只认 `.docx`/`.xlsx`/`.pptx` 三个扩展名（`src/app/output_file.zig:87-89` 的 `OfficeKind.fromPath`），其余返回 `unsupported_format`（`src/app/office/reader.zig:412`），还要再核 OOXML 内容类型（:431）；组件锁里没有能读旧二进制格式的库（没有 xlrd 一类），python-docx、python-pptx、openpyxl 都只认 OOXML。
  - 「it has python-docx, python-pptx, openpyxl, lxml and Pillow」：四个目标的锁都带这五个库（`build_support/office-python.lock.json`，python_pptx 1.0.2）。另外还带 XlsxWriter 和它们的依赖（defusedxml、et_xmlfile、typing_extensions），正文没列 XlsxWriter，不算错，是否补上由你们定。
- YAML：description 用双引号，PyYAML `safe_load` 能解析出 `name`、`description` 两个键。
- 体积：整个文件 2,459 字节；正文（frontmatter 之后）2,111 字节。token 估算：正文约 456–528（按词和标点切分 456 段；按 4 字符 1 token 为 528），整个文件约 542–615。本机没有分词器，这是估算，不是实测；精确值要装一个分词器（例如 PyPI 的 tiktoken）再量。

**T4 三份格式参考**：12-14 取消，不再单独成文件，相关内容已并进 T3 的正文。

**T5 `LoadOfficeDependencies` 工具说明与返回值**（新增，12-14 照初稿定）
- 名称：`LoadOfficeDependencies`；参数 schema：`{"type":"object","properties":{},"additionalProperties":false}`。
- 说明：`Get the product-managed Python for Office creation, editing and calculation. This query never starts a download. Only ready returns an executable. Otherwise report the status and stop; the user continues from the product card.`
- 返回值（模型看到的 JSON）：
  - `{"status":"ready","python":"<absolute path>","version":"2026.12.12"}`
  - `{"status":"awaiting_confirmation"}`：未安装，卡片已出（可交互任务）
  - `{"status":"downloading"}` / `verifying` / `installing`
  - `{"status":"failed","reason":"network"}`，`reason` 取 `network | checksum | archive | no_space | storage | imports | blocked | timeout`；`repair_required` 同样带 `reason`；`cancelled`
  - `{"status":"unattended"}`：未就绪且当前任务不可交互（D3）
  - 和 #413 的差别：不再把 `requestId` 给模型（模型用不到，卡片按 Task 和轮次定位）；去掉 `settings_required`（设置页已删）；`awaiting_continue`、`declined`、`continued` 不再返回给模型（这些是卡片状态，模型此时已经停下）。

**T6 「继续」时提交的消息**（新增，12-14 定：按界面语言，由 Renderer 在「继续」命令里带上，Task 当作普通用户输入接收）
- 中文界面：`我已同意下载 Office 组件，请继续完成 Office 任务。`
- 英文界面：`I approved the Office component download. Continue the Office task.`
- #413 原文 `Continue the Office task. The user confirmed and the managed Office Python component is ready.` 不再使用。两句进两份 i18n，作为用户消息显示在历史里。

**不改**：`LoadOfficeDependencies` 若按 D7 加固定 allow，就不进权限审核，`hostToolPermissionContext`（`src/agent/capabilities.zig`）不用给它加说明；审核模型的 `review/policy.md` 不涉及 Office。

### 3.5 拆成两个 PR

合并顺序：PR 1 → PR 2。PR 1 合入后，旧 Skill 仍按旧流程工作，新工具已在但没有 Skill 指向它；PR 2 合入后切到新 Skill。反过来（先 Skill）会让新 Skill 指向一个还不存在的工具。

开工顺序：PR 2 不碰在途分支的区域，现在开写；PR 1 等 Product PR 3、审批 PR B、前端迁移 10 合并后从最新 main 开工。PR 2 的 Skill 正文让模型调用 `LoadOfficeDependencies`，这个工具 PR 1 才有，所以 PR 2 要等 PR 1 合入后才合。

#### PR 1 `feat(office): confirm the first Office authoring download and continue the task`
提交顺序：
1. `feat(components): report the ready generation and resolve its interpreter`：`Result.ready` 带代次名，Runtime 记录；Installer 按代次给绝对路径；单测（Product 纯状态 + Application）。
2. `feat(agent): add the LoadOfficeDependencies Host tool`：Agent 合同、回调 16、revision 15、Session 注册、固定 allow（D7）、执行链两端、`file_readers` 按轮冻结、信箱 `tryPut`；fresh/restore 工具清单测试（`tests/agent/lifecycle_test.zig`、`image_generation_test.zig`、`tests/support/lifecycle_fixture.zig`）。
3. `feat(task): hold a Task's Office request and continue it once`：`task/office_request.zig` 规则、Task 字段与命令（登记、拒绝、继续），单测覆盖失效条件（新消息、归档、删除、轮次不符、非空闲、组件未就绪、双击）。
4. `feat(control): route Office request actions and project the component`：排空信箱、Bridge 命令和白名单、`context.officeComponent`、`taskPage.officeRequest`、按阶段失效任务页；契约 fixture 重新生成；所有权登记。
5. `feat(renderer): show the Office request card under its Run`：`features/office/`、`contracts/`、`services/requests/office.ts`、i18n（含 T6 的两句）、`renderRunSupplement` 组合；Renderer 测试（只从快照渲染、重挂载、按钮只看 Host 字段、过期结果按代次丢弃、双击只发一次）。
6. `test(lifecycle): consent, install and continue the Office request`：`office_pipeline_test.zig` 用真实 Core + 本地 provider：默认自动审核下模型调工具 → 快照有卡片、点击前传输 0 → 点「下载」→ 用 `METAWORK_OFFICE_INPUT_DIR` 真实安装 → 卡片显示「继续」→ 双击只进一条输入、Run 总数 2；不可交互任务返回 `unattended`、不出卡片。等待一律用 `ControlWakes` / `beginControlWait`。
7. `docs: …`：需求、Product 架构、AgentCore 集成、Bridge 合同、UI 设计、验证规范（§3.6）。

测试计划：
- 定向：`metawork-product-office-component`、`metawork-office-component`、Task/Control 单测、`test-office-pipeline`、Agent 工具清单、`npm run test:node` 里受影响的 Renderer 套件、`architecture-boundaries`、`frontend-boundaries`、`product-ownership`、类型检查、`format:check`。
- 真实安装：只用 `METAWORK_OFFICE_INPUT_DIR`（平铺目录，从 `E:\project\downloads-site-staging-2026.12.12` 的 `python/cpython`、`python/wheels` 复制到 scratchpad 里的一个平铺目录），不运行安装程序，不碰 `%LOCALAPPDATA%\MetaWork\Data`、`D:\MetaWork`、凭据存储。
- 全量原生在 PowerShell 跑一次；一次只跑一个重型任务，开跑前确认机器空闲；自己的 `npm ci`；Zig `--cache-dir` 放 worktree 的 `.zig-cache`，用完删。
- 改了执行链和 Task 的 Zig 代码，PR 推送后 CI 自动在两个平台跑全量原生测试。
- 不能在本机覆盖的：macOS（CI 的 macOS 现在不作门槛）；真实账号 6 例由用户跑。

#### PR 2 `feat(skills): ship one office Skill with the app and retire the archived Skills`

12-14 已实现，分支 `feat/office-authoring-recut-cce9c6`，基于 main `4bab34ec`，未推送。实际提交顺序（和初稿的差别是把测试改造提前到删除之前，免得中间提交跑不通）：
1. `feat(skills): ship the office Skill as an installed resource`：`SKILL.md`（T3）、`app.zon` 资源、`build.zig` 开发安装、`office_skill_root.zig`、`app.zig` 接线；删 `office_skills.zig`、fs 客户端 3、敏感豁免（`builtin-office` 留在保护名单里，变成普通敏感数据目录）；`tests/agent/lifecycle_test.zig` 改为加载 `builtin/`。
2. `feat(skills): carry Office Skill preferences over to the combined Skill`：schema 2、过渡模块 `office_preferences_v1.zig`、`state.zig` 启动写回、守卫。
3. `test(office): qualify the Product pipeline without the archived Skills`：`office_pipeline.mjs` 不再解包归档；只服务旧私有环境的三个模式（`missing-environment`，macOS 的 `stale-entry`、`unreachable-preparation`）删除。
4. `chore(office): retire the archived Office Skills and their private environment`：§3.1.3 的删除清单、`check-archives.py` 改名并改测 helper 自己的命令行、`package.json`、`.gitattributes`、`build.zig` 的 `build-office-skill-shell`、macOS 桌面验收（`test-agentcore-vertical-macos.mjs`、`skill-auto-refresh-vertical.mjs`：内置 Skill 名改为 `office`，「发布失败」场景改为「安装的 `SKILL.md` 为空」）。
5. `test(packaging): verify the installed office Skill in each installer`：§3.3。
6. `feat(prompts): point ReadOffice and attachments at the office Skill`：T1、T2。
7. `docs: …`：§3.6 的段落、`transition-compatibility.md` 登记、CHANGELOG、README，以及本文件。

12-14 审查后补的提交（不改写历史）：内置根运行中消失只少内置 Skill（P2）；打包核对按源目录生成清单、`app.zon` 打整个目录；启动写回失败只记日志；迁移改按实际生效状态；`<O>` 由守卫保证升版本时填上；CHANGELOG 去掉本分支删掉的三条。

和初稿不同、没改的：`scripts/composer-submission.test.mjs` 的 "Built-in Word" 和 `frontend/src/contracts/__fixtures__/skill-builtin.fixture` 只是把 docx 当示例数据，不依赖实际随包的 Skill，保持不动。`validation.md` 长期证据账本里的旧 Office 实测记录是历史记录，保持不动。

测试计划与结果见主会话的交付报告（共享笔记）。PR 2 的 Skill 正文要调用 `LoadOfficeDependencies`，要等 PR 1 合入后再合。

### 3.6 要改的耐久文档（实现时按 main 现行文字逐段改，不照搬 #413）
- `docs/requirements.md`：:187-188（Office 段，去掉私有 Python/Node 准备、「不新增安装卡片」）、:271（敏感位置的豁免）、:281（固定工具，加入 `LoadOfficeDependencies`）、:346（Skill 文件不迁移）、:492-494（组件段：任务内首次创作的确认与继续）。
- `docs/product-architecture.md`：:253（enablement schema）、:281-307（组件：Task 请求、就绪代次、按轮冻结）、:309-328（内置 Office Skill 整段重写）。
- `docs/agentcore-integration.md`：:186-194（工具列表与固定规则）。
- `docs/renderer-bridge-contract.md`：`context.officeComponent`、`taskPage.officeRequest`、`metawork.office.answerRequest`。
- `docs/ui-design.md`：任务内 Office 卡。
- `docs/validation.md`：:338-366、:697-717（Office 验证入口与证据）。
- `docs/architecture.md:297`、`docs/macos-distribution.md:154-160`、`docs/windows-distribution.md:70,94-100`、`docs/logging.md:303`、`docs/filesystem.md:21`、`docs/transition-compatibility.md`（新登记）。

### 3.7 不做的事和如实写的缺口
- 不加：设置页、组件管理页、重装入口、预览、渲染、公式重算、安装界面。卡片只是任务内的一次确认。
- 缺口：
  - 设置页已删，用户无法提前准备组件；不可交互任务（定时任务）在组件未就绪时无法自己装（D3）。
  - 请求不跨应用重启（D6）。
  - Skill 只能用库重开和 `ReadOffice` 回读做检查，不能渲染页面、不能重算公式，交付时如实说明（Skill 原文已写）。
  - macOS x64 的解释器运行验收需要 Intel Mac 或 Rosetta（#413 正文记录）；macOS 打包核对要等 macOS 机器。

### 3.8 待决项（12-14 已定）

| # | 问题 | 决定 |
|---|---|---|
| D1 | office 的 description 要不要覆盖 .csv/.tsv 计算 | 写进 description（T3 已含） |
| D2 | 完全访问模式下也要点「下载」吗 | 所有模式都要点；这是网络和磁盘的同意，不是工具权限 |
| D3 | 不可交互任务遇到未安装 | 工具返回 `unattended`，不出卡片，模型在回复里说明 |
| D4 | 「继续」提交的消息 | 按界面语言，由 Renderer 在「继续」命令里带上，Task 当作普通用户输入接收，和「标为已继续」同一步完成；Host 不需要知道界面语言（句子见 T6） |
| D5 | 用户磁盘上的旧数据（`<data>/builtin-office/*`、旧 `OfficeDependencies`） | 留着不动，在 CHANGELOG 写明位置，用户可手动删除 |
| D6 | 请求要不要持久化 | 只放内存 |
| D7 | `LoadOfficeDependencies` 怎样免审核 | 固定规则里单独加一条 allow |
| D8 | 就绪状态在工具回调里怎么取 | 准备一轮时冻结 |
| D9 | 未处理的 Office 请求算不算「等你确认」 | 先不算 |
| D10 | 卡片挂在哪 | 挂在发起请求的那一轮上（`renderRunSupplement`） |
| D11 | 开工顺序 | PR 2 现在开写；PR 1 等三条在途分支合并 |
| — | 格式参考（初稿 T4） | 取消；只有一份 `SKILL.md`，正文用用户同意的版本 |
| — | 过渡代码 | schema 1→2 的偏好迁移按 `docs/transition-compatibility.md` 登记，在 MetaTeam #43362 下另建清理任务写明删除条件 |
