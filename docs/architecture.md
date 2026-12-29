# MetaWork 高层架构

本文只定义 MetaWork 的顶层逻辑边界、依赖方向、运行时组合、部署与故障域、跨模块安全边界、Native SDK 消费边界以及 release/contract identity。

产品对象和行为见[产品需求](requirements.md)，UI 信息架构、交互与视觉见[UI 设计规范](ui-design.md)，Product owner、事务、并发和恢复见[Product 架构](product-architecture.md)。Renderer Bridge wire、AgentCore 集成生命周期、ABI/bundle、Completion 和 Storage 分别由[Renderer Bridge 合同](renderer-bridge-contract.md)、[AgentCore 集成契约](agentcore-integration.md)、[AgentCore ABI v1 合同](agentcore-abi-v1.md)、[Completion 架构](completion-architecture.md)和[Storage 架构](storage-architecture.md)定义。源码根和依赖映射以[工程结构与所有权](project-structure.md)为准，能力状态和验证证据以[验证规范](validation.md)为准。

## 1. 技术决策与非目标

| 架构节点    | 选择                   | 定位                                                                    |
| ----------- | ---------------------- | ----------------------------------------------------------------------- |
| Application | Zig                    | composition、跨 owner 编排、平台 capability 适配与生命周期              |
| Renderer    | React + Tailwind       | 唯一正式 UI，由 Native SDK System WebView 托管                          |
| Bridge      | Zig                    | Renderer 协议、authority 与 ProductDelivery 边界                        |
| Product     | Zig                    | 产品事实、行为、事务、持久化和恢复的逻辑边界                            |
| Agent       | Zig + Metask AgentCore | MetaWork-owned 执行边界及其对 canonical AgentCore bundle 的唯一消费路径 |
| Foundation  | Zig + SQLite           | 基础服务层：能原样搬到另一个应用的服务，不依赖任何业务 owner            |
| Native SDK  | Native SDK             | Application 消费的外部桌面能力依赖                                      |

正式主路径不采用 Tauri + Rust，不建立第二套 Renderer，不以 PTY、xterm、终端字节流或 Provider SSE 作为 Agent UI 协议，不复制 AgentCore ABI 或实现源码，也不建立 Native SDK Adapter、通用 Desktop Interface、可替换框架 facade 或平行系统能力协议。

Metask AgentCore 与 Native SDK 是两个并列外部依赖。AgentCore 的官方 npm 平台包由 `package-lock.json` 锁定，构建按目标消费官方 typed SDK 与静态库。缺包、版本或 ABI 不匹配时明确失败。接受规则见 [AgentCore ABI 合同](agentcore-abi-v1.md)。

Agent 提供的独立 Completion 不属于 AgentCore Runtime、Session 或 AgentLoop，也不形成第二套 Agent 协议。它只消费调用方已冻结的 ExecutionConfig；provider codec、transport 和取消合同由[Completion 架构](completion-architecture.md)定义。

## 2. 顶层边界与运行时组合

```mermaid
flowchart TB
    RENDERER["Renderer<br/>React + Tailwind"]
    APPLICATION["Application<br/>composition / lifecycle"]
    BRIDGE["Bridge<br/>command / authority / ProductDelivery"]
    PRODUCT["Product<br/>Account + Product Control"]
    AGENT["Agent<br/>Runtime / Session / Conversation"]
    FOUNDATION["Foundation<br/>basic services"]
    AGENTCORE["Metask AgentCore<br/>external execution dependency"]
    NATIVE_RUNTIME["Native SDK Runtime API<br/>external desktop dependency"]

    APPLICATION -. "compose" .-> BRIDGE
    APPLICATION -. "compose" .-> PRODUCT
    APPLICATION -. "compose / lifecycle" .-> AGENT
    APPLICATION -. "compose / inject" .-> FOUNDATION
    BRIDGE <-->|"Renderer Bridge"| RENDERER
    BRIDGE <-->|"typed command / projection"| PRODUCT
    PRODUCT -->|"public execution surface"| AGENT
    AGENT -->|"typed SDK / ABI"| AGENTCORE
    APPLICATION -->|"normal system path"| NATIVE_RUNTIME
    NATIVE_RUNTIME -->|"hosts System WebView"| RENDERER
```

这是逻辑边界图，不等于源码目录图或进程图：

1. Application 组装 Bridge、Product 与 Agent，执行平台生命周期和已定义的跨 owner 顺序；它不是业务 owner，也不形成统一 facade；
2. Renderer 的产品操作只通过 Renderer Bridge 访问 Host，不能直接调用 Product、Agent 或任意 OS API；它可以消费 `app.zon` 已开放且 Native SDK 明确面向 System WebView 的 UI/input surface，以及本节明确登记的标准 WebView API，这类消费不授予 Product authority 或通用系统执行权；
3. Product 包含 Account 与 Product Control 两个 named owner，不代表统一 module；Product Control 直接消费 Agent 公共执行能力；
4. Agent 是独立于 Product 的 MetaWork-owned 执行边界，也是 AgentCore SDK/ABI 的唯一正式消费者；
5. Application 经 Native SDK 的 Runtime API 和 §3.5 列出的公开原语使用桌面系统能力；SDK 没有提供的少量系统调用由需要它的 owner 在自己的模块里实现，不另设 compatibility 层、平台层或 SDK 替代品；
6. Foundation 是 MetaWork 的基础服务层，成员的判定标准是能原样搬到另一个应用。架构上它与 Application、Product、Agent、Renderer 平级，指职责和所有权：Foundation 自己决定服务的接口和实现，Application 只负责组合；依赖上它在最底层，只依赖 std、其他 Foundation 成员、基础服务所需的第三方库和逐文件登记的操作系统接口，不依赖任何业务 owner；操作系统接口只用于补 std 缺少的能力，只出现在引擎成员中。有状态服务由 Application 创建唯一实例、管理生命周期并注入使用方。成员分为合同与引擎：合同是不持有状态或句柄、不建立连接、不发起外部 effect 的类型与纯函数，包括结果事实与协议编解码，可被任何 owner 精确导入；引擎只由 Application 组合。endpoint、client 身份、响应解释与错误映射等业务政策留在调用方 owner。成员逐个按准入收取，不因目录位置取得身份。

文档中的 Application 对应代码中的组合类型 `App`；“Product”只指产品逻辑边界；“Agent”只指 MetaWork 对 AgentCore 的产品化集成边界；“Host”在 wire 或依赖合同中泛指 Renderer 之外的可信侧，不能据此建立新的 owner。

## 3. 边界职责

### 3.1 Renderer

Renderer 拥有 WebUI 页面、布局、交互、结构化 Agent 工作展示和纯 UI 临时状态。它可以缓存 canonical Product projection，但不能成为 Workspace、Task、Run、Account、Agent execution、持久化历史、permission 或原生窗口状态的唯一 owner；WebView reload 或重连后必须能够从 Host Snapshot 重建界面。

Renderer 按消费者范围读取 Host 产品视图：导航使用摘要，页面使用实时上下文，Task 使用当前内容和有界历史。恢复只要求重建当前所需范围，不要求先加载全部 Task 正文。Renderer 缓存只保存 Host 已发布的产品块，内容或安全代次失效时必须按 Host 指示替换；不消费 raw CoreEvent 来重建 Product 状态机。完整运输和一致性语义由 [Renderer Bridge 合同](renderer-bridge-contract.md#2-productdelivery-与-snapshot-transport)定义。

Renderer 是随 MetaWork 桌面应用一同构建、签名和发布的可信 UI 实现，不作为与 Host 对立的恶意安全主体。它可以消费 `app.zon` 已开放且 Native SDK 明确面向 System WebView 的 UI/input surface，并在用户显式交互的有界生命周期内持有对应领域合同允许的 UI 输入或本地资源 locator；本地路径是否可以进入某个 typed command 由对应领域合同决定，不因数据先到达 Renderer 就要求 Native SDK 提供功能重复的 Host-only 接口。credential、raw file content 与原生 handle 仍只按各自明确合同处理，这一定位不授予通用访问权。

可信 UI 身份不使 Renderer 成为 Product authority、credential store 或原生系统 effect owner。Renderer 不访问任意文件或进程，不持有原生 identity/handle，不执行未登记的窗口、托盘、快捷键等平台 effect，也不根据 DOM、Toast、URL、显示文本或本地缓存发明 Product policy。Bridge 对 payload 的严格解码和 Host 对 identity、revision、membership、资源范围与时效的重新校验用于维护 owner、处理陈旧 UI 状态、实现错误隔离并拒绝格式错误，不以 Renderer 是恶意代码为前提。用户在 Custom Provider 表单中显式填写的 API Key 只允许停留到一次 create/replace command 提交完成，之后必须从表单状态清除；该窄例外不赋予 Renderer credential authority。

Renderer 唯一可直接执行的标准 WebView 系统写入是 secure packaged origin 内、由用户手势触发的 Clipboard API 写入。它只承载已经进入 canonical Product projection 的 terminal final/partial response Markdown、由同一 Markdown 安全渲染得到的语义 HTML，该 response 内可见代码块的纯文本，或用户在文件菜单里对一张已显示图片显式选择复制时，由该图片转成的 PNG；这张图片须是 Host 已做完整原件凭据检查并交付、当前安全代次仍有效的预览图，转码使用 WebView 对它的解码结果，不带原件元数据，写入前安全代次变化即放弃。另一项是用户在 Excel 预览里按 Ctrl+C（macOS 为 ⌘C）时，由显示组件写入选中单元格的纯文本；内容就是屏幕上这份仍然有效的文档，选区超过组件上限时不写入。不得主动读取系统剪贴板、写入 provisional/commentary/Tool/状态、从页面 DOM 反取内容、截断后报告成功，或把这条登记扩展为任意 Web API 系统 effect。双格式写入必须由一个 `ClipboardItem` 原子提交；只有运行环境明确缺少多 MIME 能力时才可完整降级为 `writeText(Markdown)`，权限、容量、转换或系统拒绝必须显式失败。

Office 文档由随界面一起构建、锁定版本的组件 `@silurus/ooxml` 显示，只有 `frontend/src/features/task-panel/office-document.ts` 引用它（前端边界检查 R13），第一次打开这类文件时才加载。它放在主界面里而不是独立网页：文档不会成为程序，组件在 worker 里把它解析成数据再画到画布上，宏、脚本和外部资源都不执行、不读取，而独立网页用不了界面的失败说明、文件操作和阅读位置。为它放宽的页面规则只有两条，定义在 `frontend/csp.mjs`：`script-src` 加 `'wasm-unsafe-eval'`，允许编译随应用发布的 WebAssembly；`worker-src blob:`，允许组件用自己的代码启动 worker，worker 受同一份页面规则约束。`eval`、内联脚本、内联样式和外部连接仍然禁止。不使用组件在 worker 里绘制整页的模式，它的文件不进入构建。

Host 只有一种系统剪贴板写入：用户从文件菜单显式选择复制路径后，Application 在原生主线程经 Native SDK Runtime API 以 `text/plain` 写入该工作区文件的完整路径，系统原生格式，不带 Windows 的 `\\?` 前缀。写入前 Product 以同一文件身份再解析一次，Bridge 再确认请求仍有效；Host 不读取系统剪贴板，路径不进入 Bridge 响应、Renderer、Snapshot 或日志，失败显式返回。

标准 WebView `paste` 事件只允许 Renderer 在普通 Composer 的用户显式粘贴处理中取得本次交付的图片 File，并按[文件附件合同](renderer-bridge-contract.md#文件-attachment-commands)传入既有有界字节接收链路。数据不得进入持久化草稿或日志；不开放主动 Clipboard API read、全局剪贴板监听、HTML 解析或远程资源读取，不授予路径、系统 effect 或 Product authority。

### 3.2 Bridge

Bridge 是 Renderer 与 Host 之间的唯一产品通信边界。产品命令面只严格解码、校验 source/window authority、dispatch typed command 并运输 Snapshot/Event；受限平台 capability 面只接受已登记的封闭 intent 并交给 Application。两面可以复用 transport 和 origin policy，但不共享产品状态或系统执行 authority。

Bridge 不决定 Task admission、Workspace authority、Agent cancellation、credential replacement、持久化或恢复，不持有 AgentCore handle、Product 内部指针或系统 handle。除 Custom Provider create/replace，以及 MCP 的三个专用入口（补交凭据、带请求头验证后新增、标为敏感的服务地址）在调用期提交的手动凭据外，Bridge 不接收 raw secret；这些命令只做严格解码、边界校验和同步转交，不记录、缓存、投影或返回 secret。连接、snapshot identity、retry 和 fail-closed 规则由 [Renderer Bridge 合同](renderer-bridge-contract.md)定义；命令、字段和取值以 `src/bridge/` 与 `frontend/src/contracts/` 的代码为准。

ProductDelivery 调用的 Product 查询和版本通知接口不得推进业务；读取、刷新、分块、重试或连接状态不能接纳 Run、安排评审、触发恢复、提交历史或完成删除。业务推进由明确的 command、Agent event、worker completion 和 lifecycle wake 驱动。展示数据构建必须有界，不能让界面读取占据任务调度和 Agent event 消费所需的主线程；具体并发和资源责任由 [Product 架构](product-architecture.md#31-产品视图与执行推进)定义。

### 3.3 Product

Product 是产品事实与行为的逻辑边界。Bridge 把 typed 产品命令交给内部对应 owner；这些 owner 执行 admission、事务、持久化与恢复，并共同生成 canonical 产品 projection。Product policy 不依赖 Renderer component state、DOM、WebView URL 或 Application 平台实现。

Account 与 Product Control 是 Product 的两个 named owner。Models、Workspace、Task、Schedule、Skill 与 MCP 是 Product Control 持有的 aggregate，不形成新的顶层 owner；其中 Account 只拥有 Metask identity/authorization，Models 发布 Product 通用 protocol/config 合同并拥有 Metask provider catalog/selection和 user-managed Custom Provider。Account 授权是 Metask provider 的可用性前提，但 Account 与 Models 不互相导入；Application 只以单次 owned authorization lease完成组合。Product Control 只通过 Agent 公共执行表面消费 Agent 能力；Application 只执行平台 effect、生命周期和跨 owner coordination。内部事务、authority 和失败语义只由[Product 架构](product-architecture.md)与[Account 架构](account-architecture.md)定义。

### 3.4 Agent 与 AgentCore

Agent 拥有 MetaWork 对 AgentCore Runtime、Session、Conversation、callback、event pump、typed terminal fact、built-in tool selection 和独立 Completion 的集成边界。Agent Runtime 运行在窗口之外的执行进程里（§5）；Application 持有该进程的 owner，经它创建并关闭 Agent、注入窄 effect capability并安排主线程 wake；Product Control 调用 Agent 公共执行表面，但不管理 Agent Runtime、不读取 Session 内部字段，也不借 Agent 获取通用 I/O。

Agent 还拥有 MetaWork 对模型行为的塑造边界：除固定产品身份外，它通过 Session prompt profile 的 `host:` 段注入行为约束（模型在本机写出什么命令、把哪些文件作为结果交给用户），通常采用新增段。主会话进展说明是行为指引的唯一替换例外。内核规则与首次调工具前说明做法的约定直接冲突，追加段无法消除冲突，因此由 MetaWork 原位替换并维护该段。该注入改变模型倾向而不构成保证，因此不替代 built-in tool 选择与 PermissionProfile 这类能力与权限控制；Product、Bridge 与 Renderer 不因此取得配置 profile 的接口。用户自己写的指令同样以 `host:` 段注入：Product 读取文件并交出指令文档，段的组合、id、order 与段首仍由 Agent 决定，Product 只能整体替换这两份文档，不能写入任意段。

AgentCore 拥有 provider 调用、agent loop、Conversation、Session、CoreEvent、UI request、RunResult 与官方工具协议；它不拥有 MetaWork Workspace、Task、产品 Run、Executor、projection 或持久化。正式产品只有 Agent 可以消费 AgentCore typed SDK 与 binary ABI；Product 可通过 Agent 公共入口受控复用 SDK 的 data-only 类型，不建立平行事件模型；其他 owner 不直接导入 SDK，不接触 ABI handle、callback 借用存储或原始返回码解释。Application、Bridge 和 Renderer 只消费各自允许的 MetaWork 公共类型。精确生命周期、线程、callback、错误映射与 shutdown 见[AgentCore 集成契约](agentcore-integration.md)。

### 3.5 Native SDK

Native SDK 是 MetaWork 消费的外部桌面依赖。Application 通过其 Runtime API 执行生命周期、窗口、System WebView、菜单、托盘、快捷键、dialog、notification、timer、credential 和其他系统 effect，并把 Product 所需能力收窄成 MetaWork-owned capability；Renderer 可以消费 manifest 已开放、SDK 明确面向 WebView 的 presentation/input API。Product owner 不依赖 Native SDK Runtime 类型，Renderer 使用这些 UI/input API 也不因此取得原生 effect 或 Product authority。

Native SDK 对 MetaWork 是外部依赖，唯一 canonical 输入是 [zogien/native](https://github.com/zogien/native) 维护并以 `@zogien/native-sdk` 发布的固定版本 npm artifact 及其 public API。该 fork 承担 SDK 发布、构建和依赖消费修复；SDK 源码修改、平台 binary 构建与发布属于该仓库的职责，源码 revision 与发布 artifact 必须可追溯，主包与平台包必须来自同一发布版本。MetaWork 的依赖清单与 lockfile 固定所消费版本、registry artifact 与 integrity；更换版本或发布来源时必须核对公开 API 合同，并完成受影响的构建、测试与平台验收；凭据操作的返回语义以 [Account 架构](account-architecture.md)为准。Runtime 凭据调用失败的原因只在 Application 的一处读取，归为凭据库锁定、拒绝访问与其他三类；值不存在是读取的空结果和删除的 false，不算失败。Account、Models、MCP 与身份迁移的绑定都从这一处取类别，带进各自的错误与记录，不各自解释 SDK 的错误名。

MetaWork 不在本仓库 vendor、patch 或直接修改已安装 SDK，不从本地源码树、未发布临时包或可变 tag 消费替代实现，也不静默回退到其他发布来源。SDK public API 未覆盖的能力保持 unsupported，或按本节末尾的条款由需要它的 owner 自己实现；fork 的演进不自动开放产品能力，新发布版仍须重新审计和验收。

Native SDK Bridge API 是独立的正式 transport surface，不属于系统 effect 入口。Bridge 和 Application 只能消费完成 transport authority 所需的公开 contract、data-only DTO 与 opaque identifier；这些值不授予任意系统执行权，也不得传播到 Product owner。

| Native SDK surface                  | 允许消费者                                                            | 边界                                                                                                    |
| ----------------------------------- | --------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------- |
| Runtime API                         | Application                                                           | 正常系统 effect 与 SDK-owned runtime state                                                              |
| WebView UI/input API                | Renderer、browser-side Bridge                                         | 只消费 `app.zon` 已开放的呈现与用户输入能力，不授予 Product authority 或通用系统 effect                 |
| 标准 WebView Clipboard API          | Renderer                                                              | 只允许上述 secure origin、用户手势限定的 canonical response/code、已交付图片的 PNG 与 Excel 预览选中单元格的写入；禁止 clipboard read 与未登记内容 |
| 标准 WebView paste 事件             | Renderer                                                              | 只允许普通 Composer 的显式图片粘贴输入，按文件附件合同消费本次 File；不开放主动 clipboard read          |
| Runtime 子 WebView：`createView`、`updateView`、`closeView`、`webViewAction`，以及网页的导航、新窗口、下载与进程退出事件 | Application 的网页管理（`src/app/web_pages.zig`） | 只用于右侧栏的网页，固定 6 个标签名，不给 Bridge；见下文「右侧栏的网页」 |
| Bridge API / data-only DTO          | Bridge、Application                                                   | transport、source/window authority 与无执行权数据                                                       |
| `single_instance` 与 Effects 通道源 `native-sdk.app.launches` | Application 的启动交接 | 只以 canonical data root 认领单实例 ownership、接收后来的启动；Effects 只开这一个通道源，不发起任何 Effects 请求或文件、进程、网络 effect |
| 内置 bridge 的 `native-sdk.updates.{status,check,download,cancel,restart}` 与 `updates:status` 窗口事件 | Renderer，经 services 层 | 由 SDK 应答，不属于 `metawork.renderer-bridge` 合同；内置策略只列这 5 条，runner 的 `security.permissions` 恰好是 `filesystem`（只供 `openPath`）与 `updates`，JavaScript window API 保持关闭 |
| `updater.engine.attach/detach` 只读 sink | Application 的更新日志 | 只复制 SDK 的状态记录并写日志；SDK 在投递锁内调用它，所以从不向引擎发请求 |
| `PlatformServices` public primitive | Application 的主循环唤醒、图片解码、外部打开 | 外部打开限于 Native loop thread；SDK 允许任意线程并发解码，Product worker 直接调用；唤醒、解码与外部打开仅按下述边界消费 |
| `PlatformServices.context`          | 无                                                                    | SDK 私有 opaque 数据，MetaWork 永不访问、解释或强转                                                     |

Application 只通过以下受限路径消费系统 effect、主循环唤醒、附件图片处理、外部打开与启动交接：

| 路径               | 调用链                                                             | 适用条件                                                    |
| ------------------ | ------------------------------------------------------------------ | ----------------------------------------------------------- |
| 正常路径           | Application → Native SDK Runtime API → SDK internals → OS          | Runtime API 已提供完整能力                                  |
| 主循环唤醒正常路径 | Application → 公开 `PlatformServices.wake` → SDK platform loop     | 只提交有界、非阻塞的跨线程唤醒，不执行窗口或 Product effect |
| 附件图片正常路径   | Application → SDK 公开图片解码 API                      | 按 Product 给定的像素预算解码                                  |
| 外部打开正常路径   | Application → 公开 `PlatformServices.openExternalUrl` → 系统 handler | 只交接下述受领域约束的 intent，不放宽 WebView navigation policy |
| 启动交接正常路径   | Application → SDK `single_instance.claim` 与 Effects 通道源 `native-sdk.app.launches` | 见下述单实例条款 |
| 更新日志正常路径   | Application → SDK `updater.engine.attach/detach`                   | 只读状态并写日志；更新本身由 Renderer 经内置 bridge 请求，SDK 完成 |

应用内更新的信任根是 `app.zon` `.updates` 里的两把 Ed25519 公钥（主钥与离线备用钥）。SDK 的 feed 没有吊销名单和有效期，信任的钥只能随新版客户端更换，已安装的旧版本继续信任它们打包时的钥；换钥按[发布流程](release.md#换钥)的规程进行。

主循环唤醒是 Application 对 SDK 公开跨线程 enqueue 原语的正常消费。Application 在 Native 服务就绪且 wake 可用后才发布回调，以生产者启动或 owner 内同步建立可见性；关闭时先停止入口并 join 在途生产者，再清理平台引用。SDK 调用成功只代表 enqueue 合同，不代表窗口已激活或 Product effect 已完成；最终 effect 仍由主线程处理。这项许可不开放其他低层系统 effect。

Application 把公开的 `PlatformServices.decodeImage` 包成解码能力交给 Product。SDK 合同允许任意线程并发调用，所以附件 lane、ViewImage、GenerateImage 与 File Preview 的 worker 在各自线程上解码，像素写入 worker 提供的有界缓冲区；Product Control 在 Application 停止平台服务之前关闭这些 worker。交给 Product 的像素按原件的 Exif 方向转正，转正由 SDK 的解码完成，Application 不再转动；Windows 的 WIC 不报告 PNG eXIf 的方向，这类 PNG 按存储方向交出，是登记在[验证规范](validation.md#native-sdk-能力证据)的已知缺口。添加附件时同批图片逐张解码，解码和转换都在附件 worker 上，不占主循环。显式重发直接复用附件条目保留的模型输入字节。附件 worker 接管像素，从中缩放、编码 PNG 或 JPEG 并派生 PNG 缩略图，完成后清零并释放。Product 独占原件、类型、配额和生命周期，精确合同见 [Product 架构](product-architecture.md#26-文件-attachment-staging)；Renderer 不参与图片转换，不注册额外 host tool。

预览图片、视频、音频和 Office 文档经 SDK 公开的 `RunOptions.web_resource` 交给界面：`src/app/preview_resource.zig` 登记 `/preview/` 前缀，在主线程上回答每次请求，SDK 负责读文件和按范围传输。这个能力会收到所有 WebView 发往界面来源的请求，包括右侧栏的网页，所以先按窗口和 view 身份确认是主界面，再由 Bridge 与 Product 复核授权。它只交出 Product 写好的[预览副本](product-architecture.md#3-并发与生命周期)，不按路径找文件；精确行为见 [Renderer Bridge 合同](renderer-bridge-contract.md#预览地址)。

系统 effect 与 SDK-owned runtime state 在 Runtime API 已提供语义等价能力时，必须通过 Runtime 消费；等价性包含参数约束、policy、状态与生命周期，不能仅凭方法同名判断。公开 PlatformServices 只在本节定义的正常路径内使用。MetaWork 不访问 `PlatformServices.context`、SDK 私有实现类型或未登记的 system handle，也不建立第二份窗口、WebView、托盘、实例、credential 或应用生命周期状态，不让 OS 状态与 Runtime 状态静默分裂。

System WebView 标题栏拖拽使用 SDK 正式的 `window_drag_regions` 声明和 `data-native-window-drag` / `data-native-window-drag-exclude`。SDK 独占真实原生输入、命中与系统拖动/双击；Application 和 Bridge 不建立手势命令、点击计数、坐标授权或拖动实现。区域与交互排除的产品合同见 [UI 设计规范](ui-design.md#42-窗口栏)，各平台怎么验收见 [验证规范](validation.md#窗口标题栏和窗口控制)。

Windows System WebView 的最大化、还原和用户关闭通过 SDK Runtime API 执行，最大化状态只读取 SDK 随宿主 frame event 更新的窗口事实。Application 在执行按钮操作前仍校验当前主窗口 identity、open 与 hidden；用户关闭遵守窗口 `close_policy`，显式退出使用独立的无条件关闭语义，不以用户关闭代替退出。

Windows System WebView 的顶部与两上角缩放由 Native SDK 原生宿主拥有，包括系统边框命中、光标、原生边缘双击、输入层绘制与窗口生命周期。Application 不捕获 startup HWND、不创建缩放输入子窗口或安装宿主 hook/subclass；窗口尺寸限制与系统 resize loop 继续由 SDK/OS 执行。真实鼠标缩放、无损绘制、reload、最大化/还原、hide/reopen 和 shutdown 须按[验证规范](validation.md#窗口标题栏和窗口控制)验收。

HTML 文件可以在右侧栏里显示，也可以交给默认浏览器。交给默认浏览器时按它在 Workspace 里的位置走两条路。用户从文件菜单或网页的工具栏显式打开 `.html` 或 `.htm` 文件，Product 与 Bridge 复核当前授权、Application 在主线程复核原路径身份后：

- 文件直接在用户自选工作目录的根目录：走 Runtime 正常路径，经 `Runtime.defaultApp("https")` 取系统打开 https 的应用，再用 `Runtime.openPath` 把原路径交给它；`.html` 的文件关联不参与，也不被修改。
- 文件在子文件夹里，或在 MetaWork 为一个任务自动建的工作目录的根目录：交出它的本机站点地址，见下段。右侧栏显示同一个文件时用的也是这个站点。

在右侧栏里显示时，文件不论在哪都从本机站点打开，因为网页打不开 `file:`。Renderer 提交文件目标、网页编号和位置（`metawork.host.webPages.openFile`），不提交也得不到地址；它走与其他文件操作同一条有界 worker：Product 解析授权，worker 核对文件并备好站点，主线程以同一身份再解析、复核原路径身份后，由 Application 激活站点并在网页里打开。

本机站点：由 Application 的本机网页服务（`src/app/web_site.zig`）把 HTML 所在的文件夹、或这一个文件，作为一个站点提供；PDF 只供右侧栏显示，总是这一个文件，端口临时取、不登记，最后一个显示它的网页关闭时站点就停。worker 上解析站点、检查入口名、必要时经 Foundation 的独占回环监听（`src/foundation/loopback_listen.zig`）只在 `127.0.0.1` 上绑定这个站点自己的端口并登记，这时站点对任何请求都答 503；主线程激活站点后，才把站点 owner 构造的 `http://127.0.0.1:<端口>/<文件名>` 经公开 `PlatformServices.openExternalUrl` 交给系统，或交给 Application 自己的网页管理。服务起不来、端口登记读不了或写不进、入口名不合请求规则，都按打开失败返回，不改用文件路径。发布范围、端口与威胁模型见 [Product 架构](product-architecture.md#43-workbench-历史存储)。站点服务在 UI 进程里用自己的 `std.Io.Threaded`（栈 512 KiB，并发任务上限 40 = 16 个监听 + 8 个连接 × 3），同时监听的站点最多 16 个，超出时停掉最久没有请求的那个，正在打开的和右侧栏网页正用着的不停；同时处理的连接最多 8 个（单站点 4 个），多出来的排队等空位，不断开，因为浏览器不会为断开的连接重新请求；每个连接只答一个请求；请求头 10 秒内收不完、响应的每一块 10 秒内写不出去，就取消这次 I/O 并关闭连接。Workspace 撤权、删除有自动工作目录的任务（同一个 Product Control 叶子 effect）和应用退出时，先停掉相关站点、等它的任务全部结束，再继续；应用退出时这一步在平台唤醒服务释放之前完成。

architecture guard 锁定这些路：交给默认浏览器时，只有自选工作目录根目录的文件走 `defaultApp` 加 `openPath`，其余只用站点 owner 构造的地址调用 `openExternalUrl`；在右侧栏显示时，复核原路径身份后只把站点交给网页管理，不经系统；站点只绑定回环地址、不发 CORS 头，根目录属于哪一种、因此怎么打开和发布多大范围，由 Product 按 Workspace 的种类决定，Bridge 与 Renderer 不接触站点、端口或地址。`Runtime.openPath` 要求运行时 `filesystem` 权限，Application 只为此授予；另一项运行时权限 `updates` 只供内置 bridge 的 5 条更新请求。`filesystem` 同时会放开更多 SDK 内置 bridge 命令、JavaScript window API 和 Effects 的 `file_access`，所以由 architecture guard 锁定：运行时权限恰好是这两项，内置 bridge 的策略只列 5 条 `native-sdk.updates.*`，JavaScript window API 保持关闭，SDK Effects 只用于下述启动交接的那一个通道源，不绑定 `file_access`，也不发起任何文件 effect。找不到这样的应用或交接失败时显式返回失败，保留源码与定位入口；成功只表示系统已接收，不表示页面已显示。

外部打开由 Application 在 Native 主线程经公开 `PlatformServices.openExternalUrl` 把 intent 交给系统 handler，不放宽 WebView navigation policy，只消费下述受领域约束的 intent。Renderer 显式点击的有界 `http`、`https` 或 `mailto` 链接，经 Bridge 校验 connection/window、协议、绝对地址、无 userinfo 与控制字符；Account 登录只使用其 OAuth owner 构造的授权 URL，充值只使用 Account 固定目标；MCP 授权只使用当前 server、operation 与 consent 绑定的 AuthorizationAttempt 所生成的 HTTPS URL，打开前仍须满足既有时效、取消与授权检查。MetaTeam 收件箱打开文件只使用 Host 当次从 MetaTeam 重新读取的文件详情中的下载地址：限 `http` 或 `https` 的有界绝对地址，不含 userinfo、fragment、控制字符和设备 key；地址不经过 Renderer，请求与结果见 [Renderer Bridge 合同](renderer-bridge-contract.md)。HTML 成果的本机站点地址只使用站点 owner 由回环地址、它的端口和通过请求规则的文件名构造的 `http://127.0.0.1:<端口>/<文件名>`（见上文 HTML 成果）。项目目录交接仅消费 Product Control 验证的 Manual Workspace canonical root，由 Application 在主线程转义为 file URL 后经同一公开原语同步执行；不得开放 Renderer 任意路径、文件或协议，具体请求与校验以[Renderer Bridge 合同](renderer-bridge-contract.md)为准。工作区文件只在扩展名属于 Host 的打开名单、通过[Product 架构](product-architecture.md#43-workbench-历史存储)的文件校验（DOCX、XLSX、PPTX 另核 OOXML）后，以同一原语交给系统默认应用；名单只收打开即阅读、播放或编辑的类型，不放开任意路径或类型；该交接只在 Windows 开放，macOS 的应用选择不只看扩展名，未验证前不开放。网络 URL 保持原字节，不经 Renderer 转交 Host OAuth 材料，不进入 Snapshot、日志或持久化；OAuth 参数的 ownership 与清零仍归各领域 owner。成功只表示 handler 接收，不表示页面加载或 OAuth 完成；失败沿既有闭合结果和 attempt 清理路径返回，不重试、不重放，也不先尝试 Runtime 再 fallback 到低层原语。除下述右侧栏的网页外，WebView 始终拒绝外部导航。

右侧栏的网页是主窗口的子 WebView，由 Application 独占管理：

- **位置**：固定 6 个标签名，创建、换网址、摆放、隐藏和关闭都只在 Application 的一处发生。Renderer 只用自己给标签的网页编号提请求，不知道也不能指定原生视图，所以没有请求能碰到 `main`。位置换给另一个网页时先关闭再新建，不沿用上一个网页的历史。
- **能打开什么**：运行时传给 runner 的 `security.webviews` 只给这 6 个标签名放开 `http` 与 `https`，摄像头、麦克风、位置、通知和读剪贴板都写明拒绝；macOS 上后三项由系统的 WebKit 处理，SDK 管不到。`main` 的导航规则和 `external_links = deny` 不变，网页打不开 `file:`、`zero:` 和自定义协议。每个网址由 Bridge 按外部链接的规则重新检查，只收 `http` 与 `https`。
- **显示文件**：文件从它的本机站点打开（见上文），网页开着期间站点不会被别的站点挤掉。Application 比对网页的真实网址和这个站点：在站点内时只向 Renderer 报告文件在 Workspace 里的路径，不报告地址，也不报告标题（没有标题的网页，系统网页组件会拿地址当标题）；离开站点后报告真实网址，不再报告文件。网页要为同一站点的另一个文件开新窗口时，报告的也是文件路径，由 Renderer 当作打开那个文件重新请求授权。站点停掉时关闭从它打开的网页，已经跳去外网的也关，因为后退会回到那里。
- **接口**：子 WebView 一律不开 Bridge，SDK 自带的网页命令和 JavaScript window API 保持关闭。SDK 会把网页的原始事件同时发给 `main`，Renderer 不监听它们，只认 Application 带网页编号转发的事件。
- **生命周期**：连接断开、被替换，新的界面文档启动，或重新加载界面之前，Application 先关闭全部网页；SDK 的重新加载只作用于 `main`。只有 `main` 的进程退出触发界面恢复并计入它的 30 秒间隔；网页自己的进程退出或没能启动只影响它的标签。
- **留痕**：网址与标题只作为事件交给 Renderer，不进日志、错误报告、Snapshot 和历史。登录状态与网站数据由系统网页组件保存，6 个网页共用，MetaWork 不读取。

architecture guard 锁定：视图调用只出现在这一处，只用固定标签名，不开 Bridge；runner 用的就是这份规则；Renderer 不订阅 SDK 的网页事件。

单实例走 SDK 的 `single_instance`，必须同时满足：

- 写数据根的唯一授权是 canonical data root 上的 `.metawork-instance.lock` 独占文件 lease，由 OS 在进程结束时释放。SDK ownership、endpoint、PID 和进程名都不授予写权：没有 SDK 协议的旧版本，或 SDK 退回无 ownership 运行时，仍只有取得 lease 的进程写数据根。lease 文件同时承载启动与退出标记，文件名与历次版本一致；
- 启动在打开任何 Store 之前，以 `.root = canonical data root` 调用 `single_instance.claim`。不同数据根各有 owner，测试的临时数据根不会交给正在运行的 MetaWork；manifest 不开 `single_instance`，runner 不再按 bundle id 另行认领；
- 后来的启动由 SDK 把工作目录与参数交给 owner 后退出：交付时退出码为 0，否则按 SDK 的结果退出码退出，交互启动另以系统消息框说明「正在运行的 MetaWork 没有响应」。`metawork://` 链接同样经此交给 owner；owner 不读取启动内容，只在主线程显示并聚焦主窗口；
- owner 在认领并取得 lease 后、Runtime 启动前打开 Effects 通道源 `native-sdk.app.launches`；Runtime 启动后绑定 SDK 平台服务，期间的启动在通道中等待，不丢失。stop 回调在平台服务仍存活时关闭通道，此后 SDK 以 closing 回答后来的启动；
- 取得 lease 时最多等待 3 秒，以容纳正在退出的前一个 owner；仍被占用即视为较旧版本在运行，交互启动提示先从托盘退出它；
- 启动前的系统消息框由单实例模块旁的 `src/app/instance_alert.zig` 显示（Windows `MessageBoxW`，macOS `CFUserNotificationDisplayNotice`），文字由 `instance.zig` 给出，固定用中文：这时还没有 Renderer，也就没有用户选的显示语言。只有启动失败、较旧版本占用、owner 无响应和身份迁移移动数据失败四种。

Native SDK 没有提供、MetaWork 又必须做的系统调用，由需要它的 owner 在自己的模块里实现，不另设 compatibility 层或目录。原先登记为兼容能力的两项就是这样：启动前系统消息框在 `src/app/instance_alert.zig`（见上）；MCP stdio 子进程的 Windows Job 在 `src/app/mcp_platform.zig`，子进程挂起创建，纳入不继承的 kill-on-close Job 后才恢复执行，关闭 Job 的唯一句柄即结束整棵进程树，POSIX 上子进程自成进程组。这两处的系统调用由 architecture guard 逐个钉住；SDK 日后提供等价能力并通过平台验收时改用 SDK。平台证据与未闭合验收由[验证规范](validation.md#native-sdk-能力证据)维护。

### 3.6 Foundation Storage

Storage 是 Foundation 的 SQL 存储服务族。SQL 合同拥有 backend-neutral SQL value、statement、query/mutation outcome、limit 和 migration mechanism；SQLite backend 是引擎，独占 engine connection、transaction、engine profile 与错误映射。Product owner 始终独占自己的 schema、migration 内容、health、恢复、并发和所需 durability policy，Storage 不因承载数据取得业务 policy。

Product Control 的无状态 history schema 窄模块只依赖 SQL 合同，与 backend 消费同一个合同模块；该依赖不授予开库、查询或运行时 policy。Application 创建唯一的 history 数据库实例并拥有其文件生命周期，再向 Product 注入借用 capability，写什么由 Product 决定，见 [Product 架构](product-architecture.md#43-workbench-历史存储)，接线在 `src/app/stores.zig`。直接 SQLite backend、conformance 和未来 backend 原位替换由 [Storage 架构](storage-architecture.md) 定义；新的使用方同样须显式完成 owner composition，不能通过共享数据库或通用 repository 绕过 Product 边界。

```text
Product Control history schema -> Foundation SQL contract <- Foundation SQLite backend -> SQLite
```

### 3.7 持久化权威与故障语义

本节适用于 Account 与 Product Control 持有的全部 Product persistence，不属于 §3.6 的 Storage backend 合同。持久化的逻辑权威与物理载体必须分开：owner 已接受并确认提交的当前格式数据才是跨重启真相；进程内 state 只是在当前进程中已经接纳的产品真相；无法识别、损坏或事务结果未确定的磁盘内容只是待分类证据，不能自行取得 active authority，也不得被冒充为当前数据或声称已经迁移。数据的位置、格式、恢复、迁移和清理以[数据存储规范](data-storage.md)为准；字段、业务校验和 effect gate 由数据所属 owner 定义。Application 只执行受限 I/O，Renderer 不参与文件策略。

`fail closed` 只表示在缺少可靠 authority 时拒绝相应的危险 effect、无人值守执行或权限扩大，不等同于冻结整个应用，也不自动推出“禁止保存任何新状态”。decode 拒绝、数据证据保留、运行时可用性、mutation admission、commit certainty 和恢复可用性是不同事实，必须由 owner 分别建模；一个事实不能代替另一个事实。

### 3.8 Foundation HTTP 执行

MetaWork 自有的出站 HTTP 由 Foundation 的 HTTP 服务执行，Application 创建唯一引擎实例并注入；业务 owner 保留 endpoint、响应解释、重试与 shutdown 顺序，AgentCore 内部网络仍由其自身拥有。HTTP 引擎对请求、解析和连接实行有界 admission，容量不足明确失败；多地址连接不得依赖共享异步额度；除下述复用连接上的一次重试外，单次调用不得重放 HTTP。已占用流的 MCP continuation 使用预留容量并继承原始 deadline，不能延长原流的预算。

引擎在解析主机或取得连接前校验请求头。普通头名必须是 RFC 9110 token，字段值允许空值、内部空格和制表符、可见 ASCII 和 obs-text。首尾空格或制表符、其他控制字节和 DEL 会使请求以 `invalid_request` 结束。业务方在拼接认证前缀前处理凭据，协议要求的编码也由调用方完成。[RFC 9110 §5](https://www.rfc-editor.org/rfc/rfc9110.html#section-5)

普通头禁止使用以下名字，比较忽略 ASCII 大小写。`Host`、`User-Agent`、`Connection`、`Accept-Encoding` 只能通过对应的 `standard_headers` 字段改写，例如用 `.accept_encoding = .{ .override = "identity" }` 请求原始响应字节。所有标准字段的改写值都接受相同校验。`Content-Length` 和 `Transfer-Encoding` 由引擎根据正文管理。`Keep-Alive`、`TE`、`Trailer`、`Upgrade`、`Proxy-Connection` 保留给引擎。[RFC 9112 §6](https://www.rfc-editor.org/rfc/rfc9112.html#section-6)

长时间运行的读取（例如读到底的同步、事件流）走单独的常驻通道：它有自己的容量上限（目前为 2，收件箱的同步读取与事件流各一条），不占普通容量，普通请求占满时也照样能接纳，反过来也一样。常驻读取没有整次调用的 deadline：调用方给出连接预算，并用自己的空闲看门狗经取消来约束它；正文可以边到边交给调用方的 sink，sink 拒收时以 `ResponseTooLarge` 结束，拒收原因由调用方自己保留。continuation 不能同时是常驻读取。读完的连接照常回池；没读完就结束的，连接不回池。

每个响应头块（含终止空行）上限为 64 KiB。这个上限允许较大的合法响应头，同时将 Zig 0.16 每条 TCP 或 TLS 连接新增的读缓冲限制在 56 KiB。HEAD、204、304 在头部结束时即可复用连接。整块、推送与同步借用读取共用一个正文读取器，按 Content-Length、最后一个 chunk 及 trailers 或连接正常关闭确认结束。解压后的 EOF 也要核实外层分帧。提前停止消费的调用立即释放并关闭连接。连接重置、正文提前关闭归为读取失败，分帧语法错误归为无效响应。[RFC 9112 §6.3](https://www.rfc-editor.org/rfc/rfc9112.html#section-6.3)

每个调用方显式提供整次期限、分阶段预算，或建连与网络静默预算。只给建连预算时必须同时提供取消能力。预算、连接空闲时间和寿命按含睡眠的单调时钟计算，恢复调度后最多一秒复查到期。网络静默只计等待 socket 字节的时间，业务处理和落盘时间仍受取消及可选的整次期限约束。重试从 DNS 起也有有限的建连窗口。多地址连接最多两路并行，后一地址至少在前一次尝试开始 250 ms 后才启动；只有其后仍有地址的尝试才按剩余预算分摊设上限（不少于 2 秒），最后或唯一地址使用全部剩余预算。未尝试的地址不构成失败；对外报告的失败按 TLS、连接、DNS 的顺序取最具体者，TCP 成功后进入握手的尝试若在预算耗尽时仍未完成，诊断为 `tls / tls_failed`。

发送许可、选中的终态和资源静止是独立事实。取消先取得发送门闩时不得发出 HTTP；发送许可放行后保守报告可能发送。返回前必须 join 所有能发送请求、访问调用方数据的 I/O 与同步借用回调。仅系统 DNS 查询可在最后一个订阅离开后继续运行，查询自持资源，直到解析结束才归还名额。同名在途查询允许重新订阅。普通、常驻及 continuation 的解析容量分别受限，解析容量用尽以环境 DNS 故障返回。完整响应已经被选中时，清理期间的取消不覆盖该结果，领域对结果的接纳仍由原合同决定。所有调用方停止后才销毁共享执行层。

连接只在同一 origin、TLS 配置与业务 owner 声明的隔离身份内复用，且仅复用未超过空闲与存活期限的连接：空闲上限取 30 秒与服务端 Keep-Alive timeout 减 1 秒中的较小者，提示不足 2 秒时不保留连接；存活上限 300 秒。隔离身份由 owner 提供（Metask 为账号 principal，身份建立前共用一个未认证身份；Feedback 带登录凭据时沿用该账号 principal，未登录时不需要；MCP 为服务 id；Completion 为执行来源），不随 token、路径、查询、headers 或正文变化，执行层只保留其摘要。身份失效时由 owner 请求 retire：Account 清除凭据、MCP 服务的 transport owner 释放时，关闭该身份的空闲连接，正在使用的连接在请求结束时关闭。失活连接在发送前丢弃。复用连接上的失败只在两种情况下换新连接重试一次：本请求一个字节都未写出且方法不是 POST，或请求可重放（默认仅 GET 与 HEAD）且未收到任何响应字节。POST 与新建连接上的失败从不重试，重试也不改变保守的发送事实。每个 origin 保留的空闲连接数有上限，空闲槽不足时淘汰最久未用者。请求控制与 headers 每次重新建立，保留系统 CA 校验和显式直连策略，不隐式读取代理环境配置；新建 TLS 连接以当前时间校验证书，新建 TLS 连接时若距上次扫描已满一个连接存活期则重扫系统根证书，重扫失败时沿用上一份，没有可用根证书时 TLS 失败。可控 HTTP 分配在释放时清零；连接放回池前清零其明文与 socket 读写缓冲中的上一请求头与响应内容。这不构成所有在用 TLS/系统内存副本已清零的承诺。诊断仅记录请求编号、消费者、阶段、typed 原因、耗时、复用、重试和发送事实，以及连接尝试的计数，不记录 URL、地址、headers、正文或凭据。执行层另按消费者累计请求、复用、新建连接、判活结果、复用失败、重试、过期与淘汰次数，以及建连与首包耗时的分桶计数，有请求活动时每小时按消费者将本周期增量写入[运行日志](logging.md)，退出时补报。隔离身份退役关闭的连接数单独汇总。`Engine.stats()` 返回自初始化以来的累计值。这些统计同样不含 URL、host、地址、headers、正文、凭据或隔离身份。

## 4. 跨模块合同

- Renderer → Bridge 只提交产品语义命令或已登记的封闭平台 intent；不得携带平台实现名、任意 action、系统 handle 或任意执行配置。用户通过已开放 Native SDK UI/input surface 明确选择的物理路径，只能进入对应领域明确登记、容量有界的 typed command；路径值本身不建立 Workspace trust、文件读取成功或其他 Product authority，Host 必须按该领域合同重新校验。secret-bearing 产品命令只允许用户显式触发的 Custom Provider create/replace 与上文列出的 MCP 专用入口，其手动凭据只能作为有界字段一次性转交对应 Host owner 的 credential mutation；
- Bridge → Product 只提交严格解码后的 typed command；业务拒绝由 Product 返回 typed result，malformed payload、伪造 ownership 与 authority failure 由 Bridge fail closed；
- Product → Bridge 只发布 canonical、无 secret projection；Bridge 只拥有编码后的 transport bytes、connection/snapshot identity 与 delivery 状态；
- Product Control → Agent 只经 Agent 公共执行表面，Agent → AgentCore 是唯一 typed SDK/ABI 路径；Application 只管理 Agent composition、lifecycle 和 event-ready wake；
- Product owner → system effect 只经其定义的 MetaWork-owned capability进入 Application；Application 不读取领域内部状态形成 policy，也不得用通用 facade 掩盖线程、ownership、deadline、容量和 shutdown；
- Renderer disconnect、Snapshot/Event failure 与 Agent terminal cause 是不同事实；transport failure 默认不终止后台 Run、不覆盖产品历史，也不伪造用户取消；
- Host 不为人类 decision wait 设置 deadline；系统通过 bounded admission、显式取消、断连和 shutdown 收口资源压力，不能把容量压力伪造成用户 timeout、拒绝或 Agent terminal cause；
- 跨边界 borrowed 数据只在调用期有效；需要异步保存时必须验证、深拷贝并由接收 owner 有界持有，释放顺序不能依赖调用方内部对象继续存活。

## 5. 部署、状态与故障域

Product 在 Renderer 生命周期之外拥有产品状态。主视图进程丢失时，Application 决定自动重载或提示人工恢复，Bridge 撤销旧页面连接。后台 Run 继续执行，新页面连接后通过 Snapshot 重建视图；Application restart 先恢复经过校验的 Product history，Conversation attachment 只在需要时重建，例如用户发消息、切换审批模式或接着执行排队的消息，并且都走同一个恢复事务。Bridge transport、Product durable fact 与 Agent execution fact 不能相互覆盖，精确事务见[Product 架构](product-architecture.md)。

| 模型                      | 故障隔离                       | 架构地位                           |
| ------------------------- | ------------------------------ | ---------------------------------- |
| 单 AgentCore 执行进程     | 窗口与 AgentCore crash 隔离    | 当前实现拓扑，所有构建默认         |
| 同进程 + bounded Executor | 无进程级隔离                   | 只用于测试组装，产品不提供         |
| 每 active Session Worker  | Session 级隔离                 | 只有单执行进程证据不足时才评估     |

AgentCore 运行在窗口进程之外的单个执行进程里。执行进程是同一个可执行文件以 `--execution-host` 启动的实例，从不拥有窗口；Application 的执行进程 owner 在第一次有调用需要它时启动，应用退出时随链路结束。两侧经一条 versioned 链路交换：握手先核对产品 version、AgentCore manifest digest 与 ABI revision，任一不符即拒绝；消息按类别有上限、队列有字节上限，事件按 credit 背压，请求与回答按 correlation 配对。反方向的调用复用同一帧与 correlation 表：留在窗口一侧的能力——MCP 连接、OAuth 与凭据，Skill 来源 pin，文件交付登记，图像、视频、音频生成的出站 HTTP、凭据读取与产物提交，MCP 安装——在执行进程里各有一个同接口的转发替身，由窗口在 worker 线程上执行原有实现。

Product 主线程作答的 Host tool 调用（`ManageScheduledTasks`）同样在执行侧等待：UI 侧回调只把调用放进 Product 的信箱，不等主线程；回答作为单独一次调用回到执行侧。等待只因回答、Run 终止、Session 关闭或 Runtime shutdown 结束。

执行侧接纳 UI 请求时，记录所属 Session 最后一个已入队事件的序号。对同一请求的每次查询都返回这个固定序号，并报告截至该序号的事件是否均已转发。查询即使遇到事件等待 credit 也要返回，让主线程继续消费。Product 收到转发完成的回答，并在主线程应用完该序号及以前的事件后，即可发布请求。同一 Session 随后产生的输出可以继续排队。

故障只有一种：执行进程不在了。崩溃、被结束，或超过 5 秒没有回应每秒一次的心跳，都按此处理。短暂资源不足先在链路内有界重试：两个进程各有一份重试预算，链路所需的内存或线程被系统以资源不足拒绝时，所有拒绝点共用从这段资源不足期第一次被拒绝起的 1.5 秒、每 50 ms 重试一次，连续 2 秒不再被拒绝才算这一段结束；预算用完仍被拒绝，才按原样退出或判定失联。心跳的 ping 与 pong 不依赖临时分配，重试期间允许稍有延迟，两侧重试相加仍在心跳期限之内。整机挂起期间不计入心跳等待；若看门狗连续两次检查的间隔超过 5 秒，恢复检查时立即补发心跳，并从该次检查重新计时。失联后，在飞 Run 记为 interrupted 且不进入 Conversation，空闲 Session 被放弃，下一条消息在新进程里从最新 checkpoint 恢复；Product 持有的 MCP 与 Skill 目录随即重新查询，因为它们的租约所钉住的快照随进程而去；窗口与其余 Task 不受影响。没有逐调用的局部失败语义，也没有逐调用超时。窗口主线程对 Agent 的同步调用同样在链路上同步等待回答，上界就是这条心跳；进程活着但处理慢时照常等待，与进程内的同步调用相同。由此有两条禁止：消费事件的线程不调用 Run/compact 的 terminal 方法，因为它们的回答排在需要该线程让出空间的事件之后；等待持有 terminal 调用的线程时不能停止消费事件。执行进程只按需启动，没有主动重启循环。能否启动由状态和时间当场判定，判定从不等待：不能启动时，调用立即得到与进程不在时相同的回答，下一次调用重新判定。三种状态会挡住启动：启动后很快退出的进程连续出现时，后续启动按退避推迟；失联被判定为整机提交内存耗尽时暂缓，直到界面一侧读到的整机可提交余量回升到明显高于判定线的水平，或距该次失联满一个上限时长，只有新的同类失联才会再次暂缓；固定窗口内失联次数达到上限时（启动失败计入，界面主动的正常关闭不计）暂停自动启动，只有用户明确要求重新启动才解除，并清零全部计数。失联原因的四类事实分别记录、不合并：执行进程自报的资源失败，即它因申请不到内存或线程而退出前，在链路上发出的一帧固定大小、不需分配的最后一帧，带上它读到的整机可提交余量，这一帧可能丢失，发送不推迟退出，也不经 stderr；界面一侧判定失联的原因；界面在失联时自己读到的整机余量；退出码以及是否由界面结束。只有执行进程自报、且任一侧读数处于低位时，才判定为系统内存不足，其余一律为意外退出。判定出的原因随失联时这个进程里各 Session 准备过的 Run 一起持久化，界面按每一轮自己记录的原因说明，不读进程此后的状态；用户在执行进程被暂停启动时可以从这一轮的卡片要求重新启动（见 [Product 架构](product-architecture.md)）。整机可提交余量在 Windows 上取整机提交上限减去已提交量；macOS 没有整机提交上限，读数视为不可得，而不是视为充足。具体阈值与时长由 Application 的启动策略持有。不得把 checkpoint 恢复误报为 in-flight Run 恢复。证据状态见[验证规范](validation.md)。

拆分后故障有两个方向，上表的隔离列只陈述 AgentCore 一侧。执行进程一侧的 fatal 是该列要隔离的那一个；窗口一侧的 fatal 或退出使链路结束，而链路结束就是执行进程的关闭：它关闭所持的 Session 后退出，整条退出路径有一个总期限，到期直接结束进程。在飞 Run 随之中断，对话从下次启动时最新的 checkpoint 继续，上次 checkpoint 之后的增量随之丢失。曾选择的收口是保住对话而不保住 Run：执行进程发现窗口不可达后停止接纳新 Run、解除全部未决 UI 请求、终止在飞 Run、导出 checkpoint，再干净退出；该顺序不可重排；它尚未实现。该收口只有在导出结果能被 Product owner 在下次启动按既有 admission 接纳时才成立——checkpoint 的 blob 与指向它的记录分属不同载体，记录的提交权属于 Product owner，exec 承担导出不使它取得持久化 authority，无人接纳的导出字节按 §3.7 只是待分类证据。保住 Run 的重新挂接，即 exec 不退、等待 UI 重启接管，是后续方向；它要求两样当前不存在的东西：exec 持有 UI 给出的 per-session/run 关联身份，以及 UI 启动时先向 exec 查活体清单再决定重新绑定，而不是按持久化中非终态即 interrupted 判定。今天 Product 的 Task 身份与 Agent Session 的 route 身份互相独立，route id 只在进程内分配且不持久化；唯一持久化的相关身份是 checkpoint 记录里由 AgentCore 指定的 logical session id，它只随 checkpoint 存在、不标识 Run，还会把 Task 身份反向绑到 AgentCore 指定的值上，因此不能充当该关联身份。两样要求都落在 Session 创建协议上；链路不为它预留字段，走这个方向时随协议一起定义。

未决的 UI 请求在拆分后不再与 UI 同生共死。单进程里对 UI 的 by-contract 无限等待随进程一同结束，因此无害；拆分后 UI 退出而 exec 存活时，同一个等待会永久占住一个 Core 回调线程连同其 Run。所以 UI 不可达时所有 parked 请求必须按 ABI 既有的 UI 不可用返回路径解除，该路径已经存在，不得为此给人类 decision wait 设置 deadline。解除必须先于终止在飞 Run：park 着的 Core 回调线程不解除，它持有的 Run 就到不了终态，上述导出也就无法进行，这正是该收口顺序不可重排的原因。

跨界持有的引用计数属于同一类事实，方向相反而已。执行侧为一个 lease 持有的 pin 由调用方在请求过界之前取得、在该 lease 释放时放回；pin 的 retain/release 本身不过界，因为其合同要求「nonblocking 的引用计数」，而跨进程调用必然阻塞，且会让执行侧等在一个可能不可达的 UI 上。由此有两条与未决请求镜像的要求：执行侧不可达时，调用方必须释放它为那些 lease 所持的全部 pin，否则引用计数永不归零、被钉住的来源永久泄漏；调用方不可达时，执行侧必须把手中的 pin 视为已失效并终止对应 lease，不得穿过它继续读取被钉住的文件。重新挂接方向下则必须把这些请求重新投给新 UI，不得静默丢弃。

进程级致命故障自身必须留下独立于 Product 持久化的事实，因为它发生时正常提交路径已经不再运行。该事实由故障所在进程在自己的故障处理路径上写出：一条预先分配的定长记录，带构建与 AgentCore artifact 身份、出事线程、故障地址及其所属模块区间和调用栈；一个标明进程内哪些 Run 正在执行的 breadcrumb 环，由持有 Run 的 worker 经 Application 定义的窄 capability 发布，使处理路径只复制内存而不读取 Product state。单实例租约上的标记在启动时记为“运行中”，在停止回调中记为“已完成关闭”，随后按[日志合同](logging.md#8-写入与可靠性)刷写退出日志，主循环正常返回并完成收尾时清除。只有停在“运行中”的标记本身表示上次退出不干净。若故障记录的 pid 和进程启动时间与标记匹配，两个阶段都要报告故障，包括停止回调之后的收尾故障。处理路径只能使用异步信号安全的手段，不分配内存、不取锁、不走正常 I/O 与格式化，否则在真正的致命故障里写不出来；完整记录必须在走栈之前落盘，因为走栈本身在一个已经证明状态错误的进程里可能再次故障。记录只负责离线归因，即把故障地址归到 AgentCore 还是 MetaWork 自己的代码并保留当时在执行的 Run；它不解释产品语义，不代替 Product 对 Run 终态的判定，也不自带上报通道，面向用户的呈现属于产品级反馈机制。两个进程各自安装并写出自己的记录，记录标明由哪一方写出，因为被隔离的那一侧留下的记录正是要读的那一份：窗口写 `faults/last-fault.bin`，执行进程写 `faults/last-execution-fault.bin`，由窗口把数据根传给它。窗口失去执行进程时按该进程的 pid 与启动时间读回它的记录，写出报告；被外部结束或没有派发故障的进程不留记录。

模块归属上，执行进程持有 Run 本身和 compaction 所需的模型凭据，随 Session 的打开与续期传入。首个 Run 的自动标题和自动审批的复核是 Product 的独立 Completion 调用（辅助调用），留在窗口进程；图像、视频、音频生成的出站 HTTP、凭据读取与产物提交也留在窗口，执行进程经反向调用到达它们，所以媒体凭据只在窗口一侧续期。窗口一侧的 fatal 本来就结束执行进程，因此这些调用放在窗口不会让窗口的存活成为一个本可继续的 Run 的前提。复核的输入含工具参数与用户历史，脱敏由持有该数据的 Product 一侧完成；permission 仍是 §6 所定的 Product 与 Agent 协作的安全事实。进程级致命故障的事实来源是上述记录，不是 Run 行上新增的终止原因值；Run 行只需与记录中的 Task 与 Run 标识可关联。

## 6. 安全边界

- Renderer 是可信应用组件；所有 Bridge payload 仍按可陈旧、可畸形的边界输入严格解码。command 默认拒绝，dev/release origin 分离，Host 重新校验 window、identity、ownership、generation、membership、资源范围与时效；这些校验维护 Product owner 与运行时一致性，不把 Renderer 定义为独立敌对安全主体；
- Renderer-facing Native SDK API 是否可以交付路径、文件条目或其他本地输入，由具体产品合同按用户手势、生命周期、容量和后续 Host 校验定义；不得仅因数据先到达 Renderer 就要求 Native SDK 再提供语义重复的 Host-only API，也不得由此推导出通用任意文件或系统 effect 接口；
- trusted Workspace 只能由 Host 原生选择和确认产生的 capability 授权；Renderer 不能提交路径、boolean 或显示名称自行建立 trust；
- credential 和 secret 默认只能存在于对应 Product owner、系统 credential storage 和执行所需的 Application-owned bounded copy。用户显式填写的 Custom Provider API Key 与 MCP static/client secret 可以短暂存在于 Renderer password form 与各自专用 typed Bridge command；输入生命周期按对应产品合同清理，并交给对应 Host owner 写入系统 credential storage。Bridge 不得记录、缓存、投影或返回该字段；任何 secret 仍不得进入 event、snapshot、日志、raw diagnostic、产品历史、checkpoint record 或持久化 metadata；
- production protocol、endpoint、model 与 credential authority 只能来自 Product Models、Account/MCP 等对应合同；Custom Provider 表单只负责创建或替换 Models-owned source，不能把 API Key、arbitrary URL 或临时字段直接注入 Run；
- Host 在形成 projection 前执行 schema-aware filtering、credential redaction、UTF-8 与容量验证；Renderer 不是 secret 过滤边界；
- permission 是 Product/Agent 协作的安全事实，不是 Renderer preference 或平行 AgentCore protocol。持久规则必须绑定 stable Workspace、tool/version、operation、canonical resource constraint 与 rule schema；相关 authority 变化时 fail closed；
- AgentCore 只负责提问。是否放行由 Product 在主线程接住请求的那一点判断：判断函数是纯函数（`src/product/permission/decision.zig`），在登记、排序、通知、投影之前完成；能答的直接回答，答不了的交给审核或卡片。回答 AgentCore 时只用 `allow_once`/`deny_once`，不用 Core 的 Session grant，因为 Core 改规则或运行中切换模式时会把它们清掉。用户在卡片上选择「记住」时，记录的是 Product 自己的授权，存在历史库里，归 Task 所有。判断顺序如下，前面的先生效：
  1. 硬限制：built-in Write/Edit 写进 MetaWork 数据目录（不含其中的自动 Workspace 根目录），所有模式下都拒绝；按字面路径和 OS 解析出的最终路径各查一次；
  2. 记住的拒绝；
  3. MetaWork 自己的常规工具（只认 Host 命名空间，同名的 MCP 或内置工具不算）：PresentFiles、LoadPythonRuntime、GenerateImage、GenerateAudio、ManageMemory，所有模式下都放行，不出卡片，不送审核，不写审计记录，只记调试日志。GenerateVideo 和 ManageMcp 的添加、删除不在其中。GenerateImage 会把用到的图片发给生图模型，读取时由 Product 拒绝敏感位置和共用的会话目录里的工作区文件，与审批模式无关；
  4. 读取（Read、Grep、Glob，以及 MetaWork 自己的 ViewImage、ReadOffice）：
     - 完全访问模式下直接放行，不写审计记录（记住的拒绝在步骤 2 仍先生效）；
     - 人工审批与自动审批模式下，目标无法核对（UNC 或网络盘、设备前缀、`::$DATA` 以外的数据流、OS 拒绝解析的路径、解析出的最终路径无法规范化），交给人，不提供「记住」。本地路径经链接解析到网络共享（最终路径是 `\\?\UNC\…`）的同样算网络路径，除非 Workspace 本身就在那个共享上；
     - 目标在敏感位置里，或 Grep、Glob 的搜索根包含敏感位置：本 Task 为这个路径、这种访问方式记住过的就放行，否则交给人，不送审核；
     - 其余直接放行，不写审计记录。这与 AgentCore 原本对读取的处理一致；
  5. WebFetch：
     - 完全访问模式下放行，不写记录；
     - 主机解析不了，即 MetaWork 和 curl 可能读成不同主机的 URL，交给人，不提供「记住」；
     - 主机是用户在本 Task 消息里写过的，或是本 Task 记住的，就放行，并写审计记录；
     - 其余交给审核或卡片，卡片可以按主机记住，范围是本 Task；
  6. 完全访问模式下的内置 Bash：只因命中 MetaWork 敏感词路由规则（`command_place != null`）且不触及系统凭据库的命令直接放行，不写审计记录（记住的拒绝在步骤 2 仍先生效）；触及系统凭据库（含同时命中敏感词与凭据库的复合命令）、参数无法解析，或未命中敏感词路由（由 AgentCore 自身安全上限发起）的 Bash 命令继续往下走，由记住的允许或人决定；
  7. MCP 工具：连接器由用户安装、工具由用户勾选，这已经是授权，所以人工审批和自动审批模式下，AgentCore 按模式发起的询问（请求里有会话选项）直接放行，不写审计记录，只记调试日志；无人值守的 Run 也一样。`readOnlyHint` 不影响判断；注解是服务器自己的声明，MetaWork 不核实。不下发 Core 的 allow 规则，因为规则只能空闲时更新，更新还会清掉会话授权。以下情况不在这一步放行：
     - 服务器最近一份列表（Agent 的 connector 旁读 tools/list，见 [AgentCore 接入](agentcore-integration.md)）显式声明了 `destructiveHint: true`：当作不可逆，交给审核或卡片，不提供「记住」，也不被记住的允许命中；
     - 某个参数字符串（数组和嵌套对象里的也算）整体就是一个路径，并且就是敏感位置或在它里面：不可审核（`reviewable = false`，原因是 `sensitive_location`），任何模式都交给人。只认绝对路径和 `~/`、`~\` 开头的路径，后者按用户主目录展开，都和已解析的敏感位置比较，不用命令行的字面词。不算的有：正文里提到路径或词、含换行的字符串、对象的键、敏感位置的上层目录（用户主目录、盘符根目录、`/`，它们常作为工作目录传入）、相对路径和 `file:` 网址。能执行命令的 MCP 工具，参数里的命令文本不检查；
     - 参数解码不了或嵌套太深：同样不可审核，没有原因，按无法核实交出；
     - 不知道工具是否声明了破坏性：`destructiveHint` 不合法（写成 `null` 按没写处理），或没观察到这个工具（请求事实里定义指纹不是 64 位小写十六进制的，按没观察到处理），照旧往下判断；
     - AgentCore 的安全上限或显式规则发起的询问（请求里没有会话选项），照旧往下判断；
  8. `hard_to_undo` 的请求，以及目标文件无法规范化的写入：都不被记住的允许命中；
  9. 记住的允许；
  10. 以上都不适用的，交给审核或卡片；人工审批与自动审批模式下写到敏感位置的 Bash，以及完全访问模式下落到这里的安全上限命令，一律交给人，不送审核。
  请求接住时 Task 若还不能送审核，之后才切到自动审批，送审核前会用同一个判断函数重新判一次：不能送审核的直接交给人；重新判断出错也交给人。
  授权目前只有 Task 范围：精确调用、同一文件、敏感位置里的同一路径和同一种访问方式（读这个文件；列出文件名的搜索，即 Glob；读内容的搜索，即 Grep）、同一主机（只限 WebFetch，不支持通配）。项目范围和全局范围要等撤销入口的 Gate 完成后才开放；
  卡片只在能说清一条「直接允许」会放行什么时才提供它，判断归 Product（`judgeRememberAllow`），卡片和回答校验用同一个判断，用的是卡片绘制时的同一个投影（Control 已知的全部凭据）：卡片要遮住任何部分的请求（工具名、原样参数、参数解码后的任何字符串、候选目标），参数解码不了的请求，以及会执行文件或命令自身文字里代码的 Bash 命令（Product 的程序表 `src/product/permission/command_programs.zig`），都只能允许一次，卡片说明原因（参数解码不了的不说明）。程序表只认命令的字面词，不是保护边界；
- 把调用送进回调的路由规则由 Agent Runtime 在 Session 打开时下发，运行中不变，所有 Session 同一套：
  - 对 Read、Grep、Glob、WebFetch、ViewImage、ReadOffice 设整工具的 ask 规则；对写到敏感位置的命令设字面的 Bash ask 规则（`Bash(*<词>*)`）。有共享会话目录时，再加上写到它或整个上一级的命令；没有时，整套规则和没有这项能力时逐字相同。
  - 定时任务的 Session 也是这一套：Agent 不再区分交互方式，哪个 Run 没人看着是 Product 记在 Run 上的事实（见下一条）。
  - Core 规则的顺序是 deny → ask → allow；数据目录的 deny 只针对 Write/Edit，和这些 ask 规则不重叠。
- 无人值守的等待由 Product 定界，Agent 只提供「无人应答」这个出口：
  - 只有定时任务的触发记录开出的 Run 是 `noninteractive`（Run 上的事实）。它的请求和交互式一样先走上面的判断；要人时通知并等待，最长 2 小时（墙钟，Task 计时，Control 的一次性计时器到点唤醒），或到本计划下一次触发，以先到者为准。
  - 到期时 Task 先写 `unanswered` 记录，再调 Agent 的 `releaseUiUnanswered`（链路方法 47）。回调因此返回 `UI_UNAVAILABLE`，AgentCore 用「没有人可问」的原文拒绝这一步，Run 继续。
  - 计划再次到期时，Schedule 先问 Task「上一轮的当前 Run 是否无人值守且在等审批」（纯查询）；是的话只把「这个 Task 的下一次触发已到」登记给 Control 并推迟本次，Task 在自己的下一次生命周期协调里结束那次等待，此后该 Run 的请求一到就以无人应答结束。登记、不在 Schedule 的事务里改 Task，是 Product owner 整体方案的规则。
  - 这个 Run 的提示带 `host:unattended-approval` 段（随 Run 的指令指纹下发），用户在同一 Task 里发起的 Run 不带。
- 读取和抓取的目标由 Agent 在执行进程里确定，作为请求事实随待答请求交给 Product（`src/agent/session/permission_facts.zig`），Product 只做比较，不做 I/O。
  - **路径**：先照 AgentCore 自己的规则处理——去掉首尾空白，`~` 和 `~/` 展开为 home，相对路径拼到工作区，按字面折叠 `.` 和 `..`；再由 OS 解析出最终路径。Windows 上用 `GetFinalPathNameByHandleW`，只取属性权限，大小写、8.3 短名、junction、符号链接、结尾的点或空格、`::$DATA` 都会还原；不存在的路径取最近一个存在的祖先，接上其余部分。macOS 上用 `realpath`。硬链接认不出来。
  - **主机**：严格按 curl 的读法解析。带用户信息、反斜杠、百分号转义、空白的 URL，以及十进制整数、十六进制、八进制、缩写这类非标准写法的数字 IP，都没有主机；主机名转小写，去掉结尾的点。非 ASCII 主机在 Windows 上用 `IdnToAscii` 转换，与 curl 的 WinIDN 一致；其他平台上没有主机。超出转换缓冲区的主机也没有主机，不截断。
  - **重定向**：AgentCore 的 WebFetch 自行跟随重定向，不再询问，结果里也只有请求时的地址。所以允许一个主机，也就允许了它跳转去的地方。
- 敏感位置表由 Product 拥有（`src/product/permission/sensitive.zig`）。
  - Application 在启动时按当前用户的目录解析一次：HOME；Windows 上的 `%APPDATA%` 和 `%LOCALAPPDATA%`，环境变量给出的位置和 HOME 下的默认位置都算；macOS 上的 `~/Library`；以及 MetaWork 数据目录里除自动 Workspace 根目录外的每个登记目录。存在的位置同时记它的最终路径；启动时还不存在的位置，另记它所在基准目录（HOME、`%APPDATA%` 等）的最终路径接上其余部分，这样之后才建出来的位置经 junction 或 8.3 短名访问时也认得出。
  - 本 Task 自己的附件目录 `<attachments>/<task id>` 按设计可读；内置 Office Skill 随应用安装，不在数据目录里。
  - 同一张表生成 Bash 字面词，每个位置在每个平台上至少有一个。字面规则只拦得住命令里直接写出的位置，换一种写法（通配符、拆开引号、先 `cd`）就认不出来，**不是保护边界**；Windows 上没有沙箱。MetaWork 自己的数据只登记历史库的文件名 `workbench-history`（SQLite 库、它的 `-wal` 和旧格式的文件都含这个词）；数据目录和其中的目录名不登记，因为 Office 的 Python、自动 Workspace 和本 Task 的附件都在里面，普通命令也会写到，所以命令里只写出数据目录的其他内容时不会询问。
- MetaWork 数据目录对 built-in Write/Edit 关闭，由两层负责：
  - **Agent Runtime**：给每个 Session 下发固定的 deny 规则，覆盖数据目录根下的文件，以及目录登记表（`src/app/data_directories.zig`）里除自动 Workspace 根目录外的每个目录。AgentCore 的规则里 `*` 只能是通配符、没有转义，路径里自带的 `*` 照原样下发：规则仍覆盖数据目录，也会拦下通配符能匹配到的其他路径的 Write/Edit。数据目录在网络路径上时，AgentCore 的规则表达不了：Agent 照常启动，日志记一条 `agent.write_rules_not_carried`；
  - **Product**：在回调里复核整个数据目录，去掉自动 Workspace 根目录，字面路径和最终路径都查。
  AgentCore 的规则只按字面比对路径，Windows 上不解析 8.3 短名、junction 和符号链接，这些写法可以绕过规则。非完全访问模式下，回调里的最终路径复核能补上；完全访问模式下 Write/Edit 不会回调，这一类写法和表达不了规则的数据目录都没有第二道复核。Bash 和其他工具也不在这条限制之内；
- 和 MetaCodes [共用的会话目录](agentcore-integration.md#与-metacodes-共用的会话目录)对 built-in Write/Edit 关闭：Agent Runtime 的 deny 规则覆盖整个目录，按给出的路径和真实路径下发；规则按路径的写法比对，指向同一位置的其他写法不在规则之内；路径里自带的 `*` 也会多拦下它能匹配到的其他路径。这里没有 Product 的第二道复核，所以规则盖不住它时就不共享。读取和 MetaWork 数据目录用同一条规则：它按给出的路径和真实路径算作 `metawork_data`，别的任务的对话都在里面，所以没有例外；命令按路径的最后两级名字识别（例如 `/.metask/sessions`），`~`、变量和绝对路径开头的写法都认得出；上一级名叫 `.metask` 时，对整个上一级的命令也算（路径到 `.metask` 为止，后面没有别的名字），`.metask` 里别的目录不算。目录晚确认时从确认起生效；到时限还没确认的，读取工具先按给出的路径算。目录不能共享、但知道完整路径时（在网络盘上、规则盖不住它、和安装目录重叠等），这些读取规则照样按它的路径和当时查到的真实路径算，因为 MetaCodes 可能仍在用；Windows 映射盘上的也查真实路径：打开后的文件由 OS 按服务器和共享名给出名字，只凭盘符对不上；没有完整路径的不算；它就是或包含 MetaWork 数据目录的也不算，不管它因为什么不能用；它的磁盘还没回答时，先按两边路径的写法判断。数据目录有自己的规则，里面自动建的 Workspace 仍归 Task 使用。AgentCore 自己打开会话、MetaWork 自己读取别处写的内容，不经过这套规则；
- 外部依赖只从 canonical、已验证输入消费；source copy、可变版本、静默 fallback 和绕过 verifier 的替代路径均不构成有效能力；
- Workspace、process tree、network、environment、审计、撤销或其他危险能力在各自安全 Gate 完成前，Product 与 UI 都不得声称它们可用或开放扩大 authority 的持久选择。

## 7. Release 与合同 identity

MetaWork 桌面产品、根 npm workspace、Renderer workspace 与 Zig package 随同一仓库原子发布并共用 release version。`app.zon` 是产品 version、identity 与 Bundle ID 的机器真源；其他 manifest 只做必须精确一致的消费镜像，派生 lock 只保存工具生成结果。

构建期的 artifact identity（构建种类、产品 version、构建提交、runner id、数据目录名与凭据服务名）由 Application 的 `src/app/identity.zig` 从 `app.zon` 和构建选项投影，只有 Application 导入。

它用一张表给出每种构建的全部值，只写出正式版的两个值：Bundle ID `com.metask.metawork` 和数据目录名 `MetaWork`。开发构建的 id 是正式版加 `.dev`，自动化是开发加 `.automation`；数据目录名是 `MetaWork Dev`、`MetaWork Automation`，在两个平台上相同，所以任何构建都不和正式版共用数据；凭据服务名由各自的 id 加 `.account`、`.mcp` 得出，Models 的服务名在正式版是 `.models`，开发与自动化沿用 `.account.custom-providers`。开发与自动化的值不在代码里拼写，architecture guard 拒绝在测试以外写出它们。macOS 正式版的数据根比目录名再深一层，是 `Application Support/MetaWork/Data`，与 Office 依赖并列；Windows 的数据根由 SDK 解析为 `%LOCALAPPDATA%\MetaWork\Data`。

`app.zon` 的 id 是安装器的 `app_id`、应用 bundle 的 `CFBundleIdentifier` 与签名所用的身份，必须是正式版 id `com.metask.metawork`，写成别的 id 不能编译，`zig build test-identity` 验证这条拒绝。`-Dartifact=release` 就是安装版：没有单独的分发开关，正式版构建总是安装版，其他构建都不是，所以打不出别的身份的安装包；两个打包入口都按它构建。运行时只有打包读 `app.zon` 的 id，开发和自动化构建按身份表运行，不受它影响。Product 需要的值由 Application 在组合时注入，例如 Product Control 的产品 version 经 `Configuration.product_version` 传入；凭据服务名留在 Application 的平台绑定里。architecture guard 拒绝 Product 模块导入该模块。

切换以前发布的正式版以开发身份运行。正式版构建第一次启动时，把它们留下的数据和凭据一次性迁到正式版身份：macOS 的数据根整体改名为 `Application Support/MetaWork/Data`，Task 历史随之改写自己记下的路径并记下这次搬迁，Account、Models、MCP 的凭据搬到正式版的服务名。开发和自动化构建不迁移。这是过渡兼容，做法、边界和删除条件见[过渡兼容](transition-compatibility.md#正式版身份迁移)。

一次性启动迁移有四个固定位置（`src/app/startup_migration.zig`）：建出数据根、取得它的租约之前；持有数据根租约、任何存储打开之前，这时可以要求 Task 历史跟随数据根搬迁；存储打开以后；平台凭据库可用、任何 owner 读凭据之前，在主线程上。Application 的 `startup_migrations` 按列表顺序在每个位置调用各迁移；一步失败就留给下次启动，不阻止启动，只有建出数据根之前的一步可以让这次启动停下。每个迁移有自己的 Foundation 文件客户端编号。

macOS 和 Windows 分发层只拥有各自 artifact staging、签名、安装、公证和卸载职责，不成为 Application Runtime 或 Product owner，也不重写 Native SDK 生成的 runtime artifact。跨平台交付见[发布流程](release.md)，平台产物的接受条件见[macOS 分发](macos-distribution.md)和[Windows 分发](windows-distribution.md)。

Renderer Bridge revision、Account persistence layout、AgentCore artifact version、AgentCore ABI version/revision、bundle manifest schema 与 MetaWork release version分别保护不同合同，不能互相推导或随 release 自动升降。任何合同类版本标识的变更都必须先得到用户明确同意，并同步收口对应真源、实现和验证。
