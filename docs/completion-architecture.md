# MetaWork Completion 架构

> 状态：Agent-owned one-shot Completion 的 source of truth

本文定义 MetaWork 自有的无 Tool Completion 边界：流式接收，收完再整体返回。它不属于 Metask AgentCore Run/Event 协议，也不建立第二套 AgentLoop；测试归属和持续回归入口见[验证规范](validation.md)。

## 1. 目标

Completion 接收文本或带图片的用户消息，返回文本。

```text
Completion.complete(request, cancellation) -> Result | Failure
```

当前消费者包括

- Custom Model Probe；每次 preparation 精确绑定 `ModelRef + provider revision + source generation + catalog generation`，完成时任一 token 过期都只销毁结果，不提交 Models 状态；
- `ViewImage` 发送图片和问题，输出预算为 8192 token。
- 首个 Run 的自动标题生成；
- 目标有没有做完的判断；
- 用户选择自动评审后的本次 permission 建议；接纳、授权与历史仍归 Product Task，见 [Product 架构](product-architecture.md#3-并发与生命周期)。

这些消费者都只要最终文本，所以 Completion 不提供 `Stream` 或 `next()`。但它向 Provider 一律请求流式，不保留非流式分支：

- 有的模型只支持流式，对话也一直是流式。自定义模型的测试和对话用同一种方式，测试通过才说明对话能用。
- 流式能分清模型还在写和连接断了，非流式在写完之前一个字节都没有。

服务不理会流式、返回一整段 JSON 时算 malformed，对话同样用不了这种服务。

## 2. Owner 与配置

- `src/agent` 拥有 Completion 请求、结果、错误、协议 codec 和调用语义。
- `src/app` 为 Completion 实现单次有界 HTTP/TLS 请求及请求级取消。
- Product Models 合同拥有通用 Protocol/ExecutionConfig；Account 只拥有 Metask credential authority，Models aggregate 独立拥有 Custom Provider credential authority，Completion 不拥有任一服务实例或 credential authority。
- 调用方提供冻结的模型绑定。`ViewImage` 使用 Models 为本轮解析的同服务视觉模型，每次调用读取当时的凭据。Models 同时冻结该视觉目标能否关闭思考；是否关闭由[辅助调用](#7-辅助调用)统一决定。
- MetaWork 不修改 `metacodes`，也不要求 AgentCore 提供 Completion。

Agent 的共享输入是 borrowed `ModelTarget { provider_id, protocol, base_url, model }`
与 `ModelBinding { target, credential }`。它只表达执行所需事实，不携带 Product
authority、generation、catalog metadata 或 ownership。Completion、Provider Probe 与
Session 接收同一语义结构，但各自按生命周期决定是否取得 owned copy；公共 binding
本身不分配内存，也没有 `deinit`。

## 3. Provider 与协议

Provider 表示 Product execution source 配置的模型服务实例，其身份、配置与 credential authority 由 [Product Models 与对应 source](product-architecture.md#21-models-aggregate-与-account-handoff)拥有；不同服务实例可以使用相同协议，不能通过协议推导服务身份。Agent 不建立额外的 Provider 类别或继承层次。

Product Models 与 Agent 分别拥有产品已开放的 `Protocol` 和可执行 codec `Protocol`。唯一的 Product-owned outbound adapter 对已开放集合做穷举编译期映射；两侧不共享 enum，不使用字符串转换，也不因 Agent 新增 codec 自动扩大产品能力。Session、Completion 和 Provider Probe 同时接收服务实例引用 `provider_id`、明确协议、endpoint、credential 和 model。`provider_id` 是 Host 侧的不透明引用，不是服务商枚举或协议适配器；协议不能由该引用、URL 或模型名推断。Session 与 Completion 持有引用的 owned copy，不依赖调用方配置缓冲区的生命周期；该引用不进入模型请求、Core ABI、Bridge、event、snapshot 或产品历史。codec 只接收 credential、base URL 与 model；`provider_id` 和已经完成分派的 `protocol` 从类型上不可见。

`provider_id` 作为执行元数据标识 Session 或 Completion 所绑定的服务配置来源；调用方负责提供正确引用，Agent 保留但不分配、解析或重新生成它。身份范围与生命周期由 Product Models source 合同定义，不由潜在的限流、遥测或 credential 分组用途改变。Agent 模型字段的单字段上限与校验由 `model_binding` 唯一拥有，Product Models 可以采用更小的生成范围。Session fresh/restore、model rebind、checkpoint export/restore、Completion 和 Probe 必须复用该规则；credential 是有界 opaque bytes，不做 UTF-8 解释。

endpoint policy 是显式的：Completion 与 Provider Probe 使用
`required_explicit`，必须得到可直接请求的合法 endpoint；Session fresh/restore 使用
`optional_sdk_default`，空 `base_url` 表示由 AgentCore SDK 选择协议默认 endpoint，非空值
仍须通过同一 endpoint 校验。调用方不能用空字符串、URL 或模型名触发协议推断。

| Protocol | Completion 接口 |
| --- | --- |
| `openai_responses` | `POST /v1/responses` |
| `openai_chat_completions` | `POST /v1/chat/completions` |
| `anthropic_messages` | `POST /v1/messages` |
| `gemini_native` | `streamGenerateContent?alt=sse` |

协议推荐和选择由 MetaWork 决定，OpenAI 新接入优先采用 Responses；已有连接仍使用其明确配置的协议，不能因默认策略变化而隐式切换。Session 在创建和恢复时将协议映射为 AgentCore 的 provider/protocol ABI 编码；Core provider 只选择执行适配器，不表示用户配置的服务身份，也不能成为 MetaWork 默认策略。Completion 直接按 `Protocol` 选择 codec，不消费 AgentCore enum。

Responses Completion 固定 `store: false`，仅返回最终文本，不返回或续传 reasoning items，不引入服务端会话状态。

用户消息可以携带有序的文字和图片。Responses 编码 `input_image.image_url`，Chat Completions 编码 `image_url.url`，两者均使用 data URL。Anthropic 编码 base64 `image.source`，Gemini 编码 `inlineData`。请求按 base64 膨胀后的大小和实际序列化结果执行 16 MiB 上限。

- 编码 system/messages、model 和认证 header；
- 编码调用方给出的非零、有界 `max_output_tokens`；
- 解码最终文本、usage 和 stop reason；
- tool/function call、未知 terminal reason 或非文本结果 fail closed。

流用 Foundation 的 SSE 解码器分帧，四种协议按同一条规则判断答案是否完整：模型自己报了停止原因才算说完，否则失败，已收到的文字不交出去。

- 停止原因是 Chat Completions 的 `finish_reason`、Anthropic 的 `stop_reason`、Gemini 的 `finishReason`，以及 Responses 结束流的那个事件。空串和 `FINISH_REASON_UNSPECIFIED` 都算还没停。`[DONE]` 和 `message_stop` 不带信息，不要求有。
- 报停以后再来正文或换一个停止原因，任何位置的错误事件，不止一个候选，都算失败。
- Responses 的用量和结束状态从结束事件里读，文字用它列出的条目。有的服务结束事件里不带正文，就用之前逐条发来的完整条目（`response.output_item.done`），检查规则相同。两种都不拼增量；没有等到结束事件，有完整条目也算失败。
- 用量是累计值，可能分几次报：逐个字段取最新的，没报的保留原值，都没报就是 0。Chat Completions 要用 `stream_options.include_usage` 才会报，和 AgentCore 一样固定带上。

Completion 默认省略思考控制字段。调用方显式请求关闭思考时，codec 使用该协议的标准字段。

| Protocol | 输出预算字段 | 显式关闭思考 |
| --- | --- | --- |
| `openai_responses` | `max_output_tokens` | `reasoning.effort = "none"` |
| `openai_chat_completions` | `max_completion_tokens` | `reasoning_effort = "none"` |
| `anthropic_messages` | `max_tokens` | `thinking.type = "disabled"` |
| `gemini_native` | `generationConfig.maxOutputTokens` | `generationConfig.thinkingConfig.thinkingBudget = 0` |

Completion 不为某个 codec 私设默认预算；每个消费者显式提供自己的有界预算，不从 Provider 或主 Agent 请求继承预算。

Agent 不建立另一套 Provider registry、动态发现、fallback、通用插件框架或第二套 AgentLoop。

## 4. Transport port

`src/agent` 定义一个窄 port：

```text
perform(http_request, cancellation, response_buffer)
    -> { status, body } | TransportError
```

`http_request` 携带必填的 `connect_timeout_ms`，约束 DNS、TCP 与 TLS 建立。`idle_timeout_ms` 由同一消费者提供，约束一次没有 socket 字节进展的等待；Provider 只为保持连接而发的心跳也算进展。可选的 `total_timeout_ms` 约束这一次请求从头到尾的时间，给没有整次期限的消费者挡住只有心跳、没有内容的流。三者均计入系统睡眠，取消覆盖整次调用。与输出预算相同，每个消费者显式提供自己的连接预算，不由 codec 或 Application adapter 私设默认值；`Completion.Request` 在 Transport 前拒绝零预算及超过 60 秒的连接预算。`http_request` 同时携带必填的 `source`，即所绑定的 `provider_id`，只用于 Application 的连接复用隔离，不进入 HTTP 请求，codec 从类型上不可见。

调用方可通过 `performWithEvidence` 同步取得每次调用的 `send` 及可选 HTTP 诊断，成功与失败均可读取。Application 从共享 HTTP 引擎取得这些事实。媒体 RPC 将它们与响应或错误一起传给执行进程。

Application 的 Completion adapter 通过共享 HTTP 执行层完成一次请求：

- 响应完整写入有界 caller-owned buffer，收完才解析；放不下时整次失败；
- 请求声明不要压缩，压缩会攒着小片段不发，让正在写的模型看起来像断了；
- 多地址连接必须在共享异步额度耗尽时仍能取得进展；POST 从不重放，GET 只在复用连接未收到任何响应字节时换新连接重试一次；
- 发送许可与取消竞争；返回前等待所有能访问调用方数据的 I/O 和借用回调静止，具体约束见 Foundation HTTP 生命周期合同；
- 执行容量不足归类为资源限制，DNS、连接、TLS 与读写失败保持各自的 typed 原因；
- 生产 TLS 使用系统 CA，不接受 Completion 自定义证书配置；
- redirect 不自动跟随。

Completion 使用有界 buffered fetch。共享 HTTP adapter 还支持带有界缓冲的 GET，以及在请求 worker 内借用成功响应 reader 的 GET。视频和音频下载使用流式 GET，reader 仅在同步回调内有效，头部字符串应在开始读正文前消费。读取器在报告 EOF 前校验分帧，回调遇到的读取错误会作为原请求错误返回。视频和音频的创建、轮询和下载使用 `require_identity_encoding` 声明需要原始响应字节，由 Application 适配器设置标准请求头。请求返回前须等待读取和回调静止，生成和下载的规则见 [AgentCore 集成契约](agentcore-integration.md#host-tools)，落盘和事后取回见 [Product 架构](product-architecture.md#22-workspace-与-task-admission)。

## 5. Completion 结果

成功结果只包含：

- `text`；
- `usage`；
- `stop_reason`。

`max_tokens` 表示生成预算耗尽，此时最终 `text` 可以为空；仅有 thinking 的合法截断响应也须保留该终止原因和 usage，不能误归为格式错误。消费者必须先检查 `stop_reason` 再接纳文本，截断结果不能成为标题、连通性成功或审批决定。声称 `end_turn` 却没有最终文本的响应仍拒绝。

Chat Completions 的 `completion_tokens` 已包含推理用量。Gemini Native 分开报告候选正文和推理，`output_tokens` 取 `candidatesTokenCount` 与 `thoughtsTokenCount` 之和。`ViewImage` 在触顶且正文为空时返回 `output_limit`。有正文时最多保留 32 KiB 完整 UTF-8 文本，生成触顶、正文裁剪，以及被停止序列、拒答或内容过滤中途停下，都设置 `truncated`。本轮终态回执保留该视觉请求的输入和输出用量。

失败使用 MetaWork-owned typed union：

- invalid config/request；
- cancelled；
- transport failure；
- Provider HTTP rejection；
- malformed/unsupported response；
- resource limit / out of memory。

`ViewImage` 工具结果以 `status` 返回 Completion 的失败类别。`provider_rejected` 附带 `http_status` 和 `category`，`transport_failed` 附带 `stage`。Provider 非 2xx 响应按 HTTP status 分类，不把响应正文、credential 或 header 写入错误、日志、event、snapshot 或产品历史。

Transport 的取消、响应缓冲超限和 host allocation failure 分别投影为
`cancelled`、`resource_limit` 与 `out_of_memory`；只有 DNS、连接、TLS、读写、HTTP
格式和未分类 transport failure 进入 `transport_failed`。`Unexpected` 保留为
`transport_failed.other`，不能吞掉前三类既有语义。

## 6. 取消与生命周期

- 每次 `complete()` 使用一个独立 Cancellation token。
- watchdog 或 shutdown 可以从另一线程请求取消。
- Application transport 必须让被阻塞的整次 fetch 返回，并在 `perform()` 返回前等待 I/O 静止。
- 调用线程等待 `complete()` 返回并 join watchdog 后，才能销毁 Completion 和冻结的模型执行绑定。
- Provider Probe 不产生 credential owned copy；它同步把 borrowed binding 交给 Completion，Completion 在返回前完成自己的复制。
- Completion 在对象生命周期内持有一份 credential copy，销毁时 secure-zero；编码后的 sensitive header copy 在请求结束后 secure-zero。
- Session fresh/restore 只为同步 AgentCore 调用取得一份临时 credential copy，并在调用返回的所有路径 secure-zero；Session 对象不保留 credential。

不存在 Stream owner、abort reason 竞争、exactly-one terminal event 或 Stream-before-Completion teardown 合同。

## 7. 辅助调用

辅助调用是主任务之外单独问模型的一个小问题：自动评审的建议、首个 Run 的自动标题、目标有没有做完的判断和 `ViewImage` 的看图描述。`src/agent/completion/auxiliary.zig` 只负责怎么调，四处共用：

- 路由由调用方给出：调用方交来已绑定模型与凭据的 Completion，以及路由对该模型的能力声明。这里不选模型，也不回退到其他路由。
- 路由声明模型可以关闭思考时一律关闭，请求使用上表中该协议的字段；没有声明时请求不带思考控制字段，与直接调用 Completion 相同。能否关闭只看 Models 的 `can_disable_reasoning`：Metask 目录中 `capabilities.reasoning.disable.supported` 为 `true` 且 `status` 不是 `unknown`；自定义服务商不声明，沿用模型默认行为。
- 每次调用使用独立取消 token，持有者可以从其他线程取消。调用方给出整次调用的期限（awake 时钟）时，看门狗线程等到调用结束或期限到达，不轮询，到期即请求取消。调用返回前 Completion 与看门狗都已静止。没有期限的调用由空闲超时、单次请求上限和取消约束。`ViewImage` 就是这样：空闲 15 分钟，单次请求 30 分钟。因并发满被网关拒绝后再发，上限重新算，等待不计入。
- 失败分为调用方取消（`cancelled`）、到期（`timeout`）、看门狗无法运行（`watchdog_unavailable`）和 Completion 自身的 typed failure。取消或到期之后才到达的回复不交给调用方。回复带停止原因：完整、到达输出上限、被停止序列/拒答/内容过滤截断；是否接纳由调用方决定。
- 有回复就有用量，包括回复到达后才到期或被取消的那次；没有回复的失败没有用量。
- 调用方可以给出去密钥钩子。它在回复离开调用前原位遮掉不该出现的内容，例如这次请求带的凭据；钩子只能缩短文本，遮掉后剩下的尾部清零。
- 在后台运行的辅助调用由所属 owner 的有界 job 池承载：池满时不再启动，每个 job 一个线程，只碰自己持有的数据。只有 owner 的线程启动、取消和回收 job；回收前先 join 线程，shutdown 时取消并逐个 join。job 不持有 owner 的状态，带回的结果由 owner 对照自己的状态核对后才使用。

输出上限、连接与空闲超时、整次期限由各调用方自己给出，不从 Run 或其他调用方继承。业务留在各自 owner：评审的输入、策略与结论落地属于 Product permission 与 Task，标题的触发、输入与替换规则，以及目标何时判断、给什么材料、回答之后做什么，都属于 Task，见 [Product 架构](product-architecture.md#3-并发与生命周期)；`ViewImage` 的读图、提问与结果属于 Agent，它在 Core 的工具回调线程上同步调用，由本轮的取消约束，并发由 Session 自己的槽位限制。

## 8. AgentCore hard cut

MetaWork 产品代码不调用或 re-export AgentCore Completion API，也不保留运行时 fallback、revision 探测或条件编译。

当前 canonical AgentCore artifact 已经删除全部 AgentCore Completion 类型与 slots。产品 Completion 测试仅使用 MetaWork-owned fake Transport，AgentCore lifecycle fixture 不承担 Completion 行为或兼容路径。

## 9. 验证

最小充分验证包括：

- 不同服务实例共享协议、实例引用深拷贝且不进入 HTTP 请求；
- 显式 protocol 的流式请求与脱敏 SSE fixture；在报停之前任何位置截断都失败，报停之后的正文、换原因和错误事件都失败；
- Session 创建、恢复的 Host 调用路径传递所选协议对应的 Core 适配器和协议码，包括 Responses 不被默认码替换的回归；
- tool/function/未知 stop reason fail closed；
- 非 2xx typed rejection；
- 请求前取消及阻塞请求取消；
- credential/header copy 清零；
- model binding 单字段边界、两种 endpoint policy，以及所有 Session/Completion/Probe 入口在外部调用前的一致拒绝；
- 四种 codec 精确编码调用方的输出预算，零值与超限在 Transport 前拒绝；
- 连接预算的零值与超限在 Transport 前拒绝；
- Transport cancellation、response limit、allocation failure 与 unknown failure 保持各自的 typed 结果；单次请求上限在字节不断到来时仍然生效；
- Provider Probe、自动标题与 permission 审核器使用各自对应的冻结模型执行绑定；
- 辅助调用在路由声明可关闭思考时四种协议都发送关闭字段，不能关闭时请求体与直接调用 Completion 逐字节相同；期限到达取消阻塞的调用并等 transport 返回，调用方取消同样收口，取消或到期之后才到的回复不交出；去密钥钩子在回复离开前生效；job 池满时拒绝启动，回收、取消与 shutdown 都先 join 线程；
- architecture guard 证明 Completion/Protocol 不导入 AgentCore SDK；
- lifecycle 与 shutdown 验证。

不把真实 Provider 网络或本地测试证书作为普通 CI 依赖。
