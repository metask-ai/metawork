# AGENTS.md

本文件适用于整个 MetaWork 仓库，只写开工方法和不可绕过的规则。

## 开始工作前

先检查工作树并保留用户已有改动。按[功能索引](docs/index.md)找到本次涉及的章节，只读这些，不通读整份文档。

版本、产品身份和 Bridge 命令白名单以 `app.zon` 为准，AgentCore 平台包以 `package-lock.json` 为准。

## 文档更新门槛

默认不改文档。只有下面这些长期约定新增、改变或失效时，才更新对应的一处：

- 用户承诺、产品范围和必须保持的交互行为。
- 模块职责、依赖方向、安全、并发、生命周期和恢复规则。
- 对外接口、跨模块协议、持久化格式、兼容、平台和分发承诺。
- 验证责任、标准入口和未闭合的能力缺口。

只写规则、必要的例外和看不出来的原因。代码、类型、配置或测试已经表达的内容不写，尺寸、文案、状态名和实施过程也不写。旧文档里复述代码的句子不必跟着改，已经不对的直接删掉。

## 工作方式

- 收口当前任务直接造成的代码、测试和 allowlist 不一致，不扩展到未经请求的相邻重构。
- 不为内部实现保留平行 active path、无要求的兼容层或静默 fallback；public contract 或用户明确批准的迁移需要兼容时，以对应合同为准。
- 只有在没有 active contract、回归或长期证据职责时，才删除失去职责的实现、fixture 和阶段材料；Git 历史负责恢复，不建立 active archive。
- 选择满足当前要求的最简单实现。模块拆分必须有具体的 owner、内聚性、依赖隔离、生命周期或可测试性收益，不以行数、目标目录树或未来 capability 为理由。
- 机器 identifier、外部路径、symbol 和 wire name 保持精确；产品文字使用 MetaWork、Metask 和 Metask AgentCore。
- 同一事实只在一份 source of truth 中定义。机器可判定事实优先由唯一机器真源拥有；散文只定义其外部语义、约束和理由。
- feature、fix、refactor、test 或 artifact refresh 默认不修改本文件。只有仓库级执行政策、真源路由或不可绕过 Gate 本身变化时才修改；修改必须能说明它为何适用于未来无关任务，以及为何不能由机器 guard 或领域真源承担。

## 提交与 PR

- PR 默认用 squash 合并，标题和正文会成为 `main` 上的提交标题和说明，按提交说明来写。
- 标题用 Conventional Commits，写清带来什么变化。
- 正文只写问题、改动、验证，先说结论，控制在 20 行以内。详细的测试记录、取舍和给评审的说明写在 PR 评论里。
- 叠在其他 PR 上的 PR，或每个提交都要单独保留的大改动，可以用普通合并，合并前说明原因。

## 不可绕过的 Gate

- 当前请求未明确授权时，不得破坏 public API、持久化数据或格式、外部集成合同及其他稳定外部格式；明确授权的迁移仍必须同步收口实现、验证和对应真源。
- 必须遵守对应架构真源定义的 owner 与依赖方向，不得通过反向 import、通用 facade、直接系统 effect 或平行协议绕过 owner。
- credential 和 secret 默认只能存在于对应 Host owner 与执行所需的有界 owned copy。例外仅限用户在本地桌面客户端显式填写的 Custom Provider API Key 与 MCP static/client secret：它们可以在 Renderer password 表单和各自专用 typed Bridge command 中短暂存在，Bridge 不得记录、缓存或投影，对应 Host owner 必须交给系统 credential storage；输入生命周期由对应产品合同定义；任何 secret 仍不得进入日志、event、snapshot、产品历史或持久化 metadata。Account、OAuth 自动取得的 token/code/PKCE 与其他 secret 不得借此建立 Renderer/Bridge 数据路径。另一例外：用户要求在对话里添加 MCP 服务时，模型交给 `ManageMcp` 的带 key 的完整 HTTP 地址，以及用户已贴在对话里的请求头与环境变量值，可以随这次工具调用进入对话、工具记录、审批卡片与 checkpoint；Host 收下后只交给系统 credential storage，不写进日志、公开投影或持久化 metadata。还有一个例外：共享任务的对话原文由 AgentCore 写进共享会话目录，用户贴在对话里的密钥也会以明文留在那里，MetaCodes 打开这条会话就会显示出来；MetaWork 自己的历史、日志和投影照常清洗，不得把别的 credential 写进对话。
- 外部依赖只通过架构批准的 canonical 输入消费；不得使用源码复制、可变版本或静默 fallback 绕过依赖验证。
- Native SDK 的 canonical 发布来源、维护边界与接受规则以[高层架构](docs/architecture.md#35-native-sdk)为准。不得通过本地 patch、源码复制、修改 `node_modules` 或未登记的替代输入绕过发布 artifact；所选 SDK public API 未覆盖的能力只能按已登记 capability gap 及其允许边界处理。
- machine guard、allowlist 与 fail-closed verifier 的拒绝是强制结果。除非用户明确请求对应政策变化，不得修改或弱化它们，也不得用等价重试、替代路径或跳过验证绕过拒绝；required evidence 或 dependency 缺失时必须明确失败。

## 验证规则

按实际失败模式选择能观察该问题的最小充分测试层；测试文件位置不能反向决定 owner。

- 纯文档删除或改写：检查链接、锚点、残留引用和 `git diff --check`；不运行 runtime 测试。
- Renderer/TypeScript：运行 typecheck 与受影响的 Renderer suite；合同变化追加跨语言 fixture 和 Bridge tests。
- 平台无关 Zig：运行对应 Zig test root；共享 owner 或 module graph 变化运行正式 Native test graph。
- architecture、allowlist 或 bundle verifier：运行对应 guard，以及能命中该失败模式的当前平台 build/probe。
- lifecycle、真实 ProductDelivery 或 AgentCore 调用链：运行对应 lifecycle/vertical；只有存在独立平台失败模式时才追加平台验证。
- 不因修改 `build.zig`、脚本名或 lock 路径机械扩大平台矩阵；若错误会在下一次 build/test 中平台无差异地 fail closed，当前平台验证即可。

标准命令、平台矩阵和长期证据规则以 [验证规范](docs/validation.md) 为准。缺少目标的 AgentCore npm 平台包 时必须明确失败，不能跳过 AgentCore 用例后报告成功。
