# MetaWork 工程结构与所有权

> 所有者：本文定义稳定的 owner/module root、目录 owner、跨 owner 封装边界与允许的依赖方向；仓库文件树和精确 build graph 由文件系统与构建清单机器定义。

## 1. 文档职责

本文只回答三个问题：一个稳定 owner/module root 属于谁、跨 owner 发布什么边界、依赖允许朝哪个方向流动。

本文不维护逐文件目录树、当前实现清单、产品行为、协议字段、测试命令、平台证据、迁移过程或未来目标结构。实际存在的文件以仓库为准，Zig module/import graph 以 [`build.zig`](../build.zig) 为准，工程命令以 [`package.json`](../package.json) 为准。领域语义、验证责任与平台分发规则按 [`AGENTS.md`](../AGENTS.md) 路由到对应真源。

同一 owner 内新增、删除、改名或拆分内部文件，不需要修改本文。只有稳定 owner/module root、目录 owner、跨 owner 封装边界或允许的依赖方向发生变化时，才更新本文。

## 2. 稳定源码根

### Native 与 Zig

| 稳定根                                                                      | Owner                                      | 边界                                                                                                                                                                                                                                                                                                                                 |
| --------------------------------------------------------------------------- | ------------------------------------------ | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| `src/main.zig`                                                              | Process entry                              | 只进入 Application composition root                                                                                                                                                                                                                                                                                                  |
| `src/app.zig`、`src/app/`                                                   | Application                                | Native SDK composition、平台 capability、资源生命周期和跨 owner 编排；`src/app/identity.zig` 把 `app.zon` 与构建选项投影为 artifact identity，只由 Application 导入；`src/app/web_site.zig` 是 HTML 和 PDF 文件的本机网页服务 owner（站点、监听、连接与停止），请求规则在 `web_site_request.zig`，端口登记在 `web_site_registry.zig`；`src/app/config_files.zig` 在启动时决定每份用户配置在哪，把单个文件交给它的 owner                                                                                                                                                                                                                                                                 |
| `src/product/account.zig`、`src/product/account/`                           | Account                                    | Account public module 与内部 aggregate                                                                                                                                                                                                                                                                                               |
| `src/product/control.zig`、`src/product/control/`                           | Product Control                            | Product composition、shared execution 与跨 aggregate 编排                                                                                                                                                                                                                                                                            |
| `src/product/models.zig`、`src/product/models/`                             | Product Control 持有的 Models aggregate    | Product 通用 Protocol/ModelRef/ExecutionConfig 纯合同、Metask provider/catalog、内置官方 Provider 配置模板、Provider-local/global selection、Custom Provider及其有界 custom model definition registry、metadata provenance、per-model readiness、credential port、持久化与恢复；aggregate root只发布runtime API，不形成新的顶层owner |
| `src/product/agent_protocol_adapter.zig`                                    | Product Control 的 Agent outbound boundary | Product 已开放 Protocol 到 Agent codec Protocol 的唯一穷举映射；无状态且不形成共享 enum 或新 owner                                                                                                                                                                                                                                   |
| `src/product/permission/review.zig` 及策略资源                              | Product permission shared leaf             | 无状态的一次 Completion 建议、策略输入与严格解码；不持有 Task、审批权、Session 或执行调度，不建立 `permission.zig` aggregate root                                                                                                                                                                                                    |
| `src/product/permission/decision.zig`                                       | Product permission shared leaf             | 一次权限请求的纯判断（硬限制、敏感位置、主机、Task 授权、模式）与路径规范化键；无 I/O、无分配，不持有 Task、授权集合或回答通道，事实由 Task runtime 冻结传入 |
| `src/product/permission/sensitive.zig`                                      | Product permission shared leaf             | 敏感位置表（位置、基准目录、各平台的相对路径、命令里的字面词）及路径比较；Application 按用户目录解析，Agent 用字面词生成 Bash ask 规则 |
| `src/product/{attachment,mcp,schedule,skill,task,update,workspace}.zig` 及同名目录 | Product Control 持有的 aggregate           | Attachment 只拥有 transient staged raw bytes、预算与线性消费；其余 aggregate 各自发布窄 public module，均不形成新的顶层 owner                                                                                                                                                                                                        |
| `src/product/config_file.zig` | Product shared leaf | 每份用户配置共同的读、写和坏了以后的做法：整份读取、原子替换、改名另存、每份留最近 3 个、是否已告诉用户、清理自己的临时文件；不认识任何格式，经注入的 `Files` 端口操作。各存储 owner 从 Application 拿到自己那一份的 `File`，只通过它读写 |
| `src/agent.zig`、`src/agent/`                                               | Agent                                      | AgentCore integration、Runtime、Session、Completion 与 callback/event boundary                                                                                                                                                                                                                                                       |
| `src/bridge.zig`、`src/bridge/`                                             | Bridge                                     | Renderer command authority、wire decode 与 ProductDelivery transport                                                                                                                                                                                                                                                                 |
| `src/foundation/`                                                           | Foundation                                 | 基础服务层，按服务族分子目录（`log/`、`http/`、`oauth/`、`storage/`、`image/`、`audio/`、`fs/`），不属于任何族的成员位于顶层。每个成员是独立可 import 的模块根，不发布 `src/foundation.zig`、族根文件、barrel 或统一 facade；纯合同成员任何 owner 都可消费，引擎成员只有 Application 可消费                                                                                     |
| `src/automation.zig`、`src/automation/`                                     | Automation capability                      | compile-time authority selection，不形成产品 owner                                                                                                                                                                                                                                                                                   |

`src/product/models.zig` 是 Product Control 构造并持有 Models aggregate 的 runtime root，只发布 `Runtime`、启动错误等 aggregate API；Product Control 可按需要同时精确导入该 root、`src/product/models/contract.zig` 的纯模型合同和 `src/product/models/ports.zig` 的窄 effect port。Application adapter消费 Models contract/port与 Metask provider transport leaf，Task与 Schedule只消费 contract，三条路线不经 root转发。`src/product/account/contract.zig`只发布 Account identity/authorization合同；Account root及内部 module不得导入任何 Models module。`src/product/agent_protocol_adapter.zig`只拥有 Product到 Agent的穷举协议映射，不能承载模型执行配置、推断或通用转换。它们都不是新的顶层产品 owner。`src/product/`只是 Account、Product Control及其 aggregate的目录归属，不发布统一 Product facade。

`src/foundation/` 的成员按两条准入收取：它是基础服务，能够原样搬到另一个完全不同的应用；它只依赖 std、其他 Foundation 成员、该服务所需的第三方库和逐文件登记的操作系统接口，不依赖任何业务 owner。第三方库逐个登记允许出现的文件，SQLite C 只允许出现在 `storage/` 族的 SQLite backend 中；成员自己声明的操作系统接口（`extern`）同样逐文件登记，只为补 std 缺不了的能力，合同成员不调用操作系统；这些依赖规则由 architecture guard 强制。成员之间不形成 owner 层级，也不互相转发；族目录内的文件只相对导入本族文件，顶层成员只相对导入顶层文件，族之间以及族与顶层成员之间只经 build 具名模块依赖。新增成员逐个按同一准入判断，不因目录位置自动取得身份。

Foundation 的 `log/contract.zig` 定义可移植的诊断记录与隐私字段，`log/engine.zig` 拥有异步写入和文件保留。Application 安装引擎，其他 owner 可消费纯合同。语义见[日志合同](logging.md)。

Foundation 的 `image/` 族只有纯合同：从有界的编码图片读出元数据（格式、编码尺寸、动画、Exif 方向及编码图片在文件里的结束位置）；按最长边或像素总数等比算出目标尺寸，按面积缩放、按 Exif 方向旋转翻转 RGBA 像素；把 RGBA 像素写成 PNG 或 baseline JPEG，并能在调用方给的尺寸与字节上限内编码：超出字节上限就按超出比例等比缩小再编码。它不解码像素，也不执行平台 effect，只定义平台解码器的调用形状：解成 RGBA、按 Exif 转正、按像素预算等比缩小，任意线程可并发调用。族为调用方分配的结果归调用方所有，族自己分配又不交出去的缓冲在释放前清零。格式准入、尺寸与字节预算及尾部政策由 Agent 与 Product 各自拥有，像素解码由 Application 组合 Native SDK 完成。

Foundation 的 `audio/` 族只有纯合同：从文件的前几个字节认出两个系统网页组件都能播放的音频容器（MP3、WAV、M4A、FLAC），并给出各自的 MIME。容器认得出不等于其中的编码一定能解。大小上限、谁可以播放由 Product 拥有，生成的音频必须是哪一种由 Agent 拥有。

Foundation 的 `fs/` 族补 std 没有或不能跨平台保证的文件系统能力：持久化的原子替换、独占发布与独占改名、流式写入后提交、目录项落盘、临时文件的命名与清扫、不跟随链接的打开、目录独占锁和单级名字校验。`fs/contract.zig` 定义名字与临时名规则、全为枚举的失败事实和 `Files` 端口；`fs/engine.zig` 实现端口，平台差异只在它的 `windows.zig`、`macos.zig` 中，其他目标在编译期拒绝。Application 组合引擎，其他 owner 只消费合同与注入的端口；文件格式、隔离与恢复政策仍归各存储 owner。语义见[文件系统合同](filesystem.md)。

Foundation 的顶层成员 `thread.zig` 是引擎：启动一个线程，栈按给定大小只预留地址空间、随使用逐页提交。Zig 0.16 的 `std.Thread.spawn` 在 Windows 上把栈大小整份提交，整机提交内存紧张时线程就起不来；POSIX 本来就按需提交，在那里它就是 `std.Thread.spawn`。栈大小在各平台都是上限。返回的是普通 `std.Thread`；系统没有余量时报 `SystemResources`，调用方可以等它过去。Application 组合它，Product 经 Application 注入的端口使用。

Foundation 的顶层成员 `loopback_listen.zig` 是引擎：在 `127.0.0.1` 上独占监听一个端口，返回 std 可以直接 accept 的监听。Zig 0.16 的 `IpAddress.listen` 做不到：Windows 上它经 AFD 以可共享的方式绑定，别人正监听的端口照样绑得上，从不报 `AddressInUse`；POSIX 上不设 `SO_REUSEADDR` 时，本端先关的连接留在 TIME_WAIT 期间端口绑不回，设了又会连带 `SO_REUSEPORT`，别的 socket 就能绑同一地址。所以 Windows 经 Winsock 设 `SO_EXCLUSIVEADDRUSE`，POSIX 只设 `SO_REUSEADDR`。端口被占报 `AddressInUse`，和其他失败分开；监听用它的 `close` 关闭。Application 组合它，HTML 成果的本机网页服务用它。

每个 `*.zig` module root 只显式发布消费者需要的类型、函数或窄 namespace。内部文件不得通过无边界 `usingnamespace`、barrel 或 forwarding facade 重新暴露；build graph 中为隔离测试或依赖形成的 leaf module 不因此取得新的 owner 身份。

### Renderer

| 稳定根                         | Owner                     | 边界                                                                                                                                                       |
| ------------------------------ | ------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `frontend/src/app/`            | Renderer composition      | React composition、窗口级协调与产品 action wiring；`provider.tsx` 组装 Host 会话与 store 的生命周期                                                        |
| `frontend/src/services/`       | Renderer Bridge client    | Host/SDK 通道：`window.zero` 的唯一 browser-side adapter 与 connection/snapshot transport；只放通道代码                                                    |
| `frontend/src/services/react/` | Renderer Host session     | 通道的 React 绑定：`HostProvider` 持有 BridgeClient 与 connection 的生命周期，`useHostSession`、`useHostClient`；只依赖 `services/`、`contracts/` 与 React |
| `frontend/src/contracts/`      | Renderer Bridge contract  | wire 类型、runtime decode、command/event 名与错误类，只有纯数据和纯函数；`__fixtures__/` 放跨语言 wire 样本                                                |
| `frontend/src/stores/`         | Renderer projection       | canonical Host snapshot、操作反馈、`NavigationActions` 接口、selector 与无副作用派生状态；写入口 `*-writer.ts` 只给 `app/`                                 |
| `frontend/src/stores/react/`   | Renderer store binding    | store 的 React 绑定：`useStore` 读 store，`useNavigationActions` 取导航；只依赖 `stores/`、`contracts/` 与 React                                           |
| `frontend/src/features/`       | 用户可见 feature          | 按产品能力分区的交互与呈现，不拥有 Host 领域状态                                                                                                           |
| `frontend/src/components/ui/`  | Foundation UI             | 无产品语义的基础交互 primitive                                                                                                                             |
| `frontend/src/components/ai/`  | AI presentation           | 复用 Foundation UI 的对话呈现 primitive，不拥有 Task、Run 或 AgentCore 语义                                                                                |
| `frontend/src/i18n/`           | Renderer localization     | message catalog、formatter 与 locale runtime                                                                                                               |
| `frontend/src/platform/`       | Renderer-local capability | browser-side 本地偏好与已登记的标准 WebView Clipboard 写入；不拥有 Product 或通用原生平台能力                                                              |

React component 不得直接访问 `window.zero`、拼装 Bridge wire payload、解析 AgentCore raw data 或拥有 Host lifecycle。feature 可以消费 `stores/` selector、`contracts/` 与 `services/` 的 typed surface、`useHostSession`，以及共享 component，不得导入其他 feature 的内部文件。Host client（`useHostClient`，或值导入 `services/client.ts`）只给 feature 的 `hooks.ts` 或 `hooks/` 与 `app/provider.tsx`；`app/` 里登记在 `client.` 上限表（R10）里的文件也是 Host 访问点：`App.tsx` 管外壳自己的（原生事件、通知文案、外链、文件菜单），另外几项是 provider 级资源和登记过的过渡导入，每个文件能碰到几个 client 成员由上限管住，表外的 `app/` 文件一个也不能碰。连接句柄 `useHostConnection`（挂快照接纳中枢、设视图范围）和 `HostProvider` 只给 `app/`。功能的 Host 命令和按需读取经 `services/react` 的 `useHostCommand`、`useHostRead`，由它们按代次丢弃旧结果；会挡住别的功能的进行中状态用 `useHostCommandPending` 按 key 观察；它们用的当前代次、进行中登记和反馈端口在 `services/react/runtime.ts`，只给 `services/react/` 自己。store 的写入口 `stores/*-writer.ts` 只给 `app/`；store 自己的读模块 `stores/<name>.ts` 从写入口只取读面 `<name>Source`；app 为功能实现的 Context（`NavigationProvider`）只由 `app/` 提供。`components/ai/` 可以向下依赖 Foundation UI 和共享 Renderer 工具，不得反向导入 `features/`、`stores/`、`contracts/`、`services/` 或 `app/`。

### 支撑根

| 稳定根                           | Owner / purpose                                               |
| -------------------------------- | ------------------------------------------------------------- |
| `tests/agent/`、`tests/product/` | 对应 owner 的 external Zig test root                          |
| `tests/integration/`             | 无法归属单一 owner 的跨边界失败模式                           |
| `tests/support/`                 | test-only fake 与 fixture，不形成产品 owner                   |
| `tests/fixtures/`                | 由测试或 probe 启动的外部进程与协议 fixture，不形成产品 owner |
| `scripts/`                       | 工程编排、回归和 artifact 工具，不形成产品协议                |
| `build_support/`                 | 正式 build graph helper 与 AgentCore 链接配置    |
| `packaging/`                     | 平台分发输入；具体合同归平台分发文档                          |
| `assets/`                        | 品牌与平台用途源资产；语义归 UI 与平台分发文档                |

生成目录、缓存和临时 probe 不是源码 root。正式产品只有 Agent module 可以消费 npm 平台包内的官方 SDK。

## 3. Native 依赖方向

正式顶层依赖方向为：

```text
main -> application
application -> account, models capabilities, product control, agent, bridge, automation, Native SDK
application -> product identity
application -> foundation engines
application, account, product control, agent, bridge -> foundation contracts
foundation -> std, foundation members, registered third-party libraries
bridge -> product control, account contract, Native SDK transport contract
product control -> agent through product agent protocol adapter, account contract, models root/contract/ports
account -> account contract
task, schedule -> models contract
models, account credential boundary -> product identity through Application adapters
agent -> Metask AgentCore bundle SDK
automation -> bridge policy, account contract, Native SDK policy types
foundation storage backend -> SQLite amalgamation
product control history schema, foundation storage backend -> one Foundation SQL contract module
```

Application 只做 composition、capability 注入、资源生命周期和跨 owner 调用顺序，不读取领域内部状态形成 policy。`app/`、`product/`、`agent/` 与 `bridge/` 的下层 owner 都不得反向导入 Application 实现。

Foundation 是 MetaWork 的基础服务层。架构上它与 Application、Product、Agent、Renderer 平级，指职责和所有权：Foundation 自己决定服务的接口和实现，Application 只负责组合；依赖上它在最底层，不依赖任何业务 owner。有状态服务由 Application 创建唯一实例、管理生命周期并注入使用方。它的纯合同成员任何 owner 都可以精确导入：合同是不持有状态或句柄、不建立连接、不发起外部 effect 的类型与纯函数，包括已经发生的结果事实与协议编解码；需要熵的合同函数（如 PKCE 生成）只借用调用方传入的 `Io`。合同编码出的请求字节仍交给调用方的 transport port，由 Application 组合的引擎执行，合同本身不授予发起 effect 的能力。引擎成员只有 Application 可以导入并组合，或被其他 Foundation 引擎依赖；合同成员不依赖引擎。

Product Control 可以消费 Agent、Account 与 Models 的纯合同，并可构造 Models aggregate，但不得导入 AgentCore SDK、Account Runtime、Bridge 或 Renderer。Models contract/registry/runtime/provider 不得反向导入 Account 或消费方；Account root/contract/state/runtime不得导入 Models root/contract/runtime/ports/provider。Application可以同时组合两者并把一次 Account authorization lease交给 Metask catalog worker，但不得因此建立领域反向边。Task与 Schedule不得通过 Account取得模型执行类型，也不得导入 Models runtime/root/ports。Bridge可以消费 Product Control public surface、Models command/view、Account脱敏合同与 Native SDK transport contract，但不得持有 Account Runtime、AgentCore handle、`PlatformServices`、OS handle或具体平台实现。Agent不得导入 Product Control、Models、Bridge、Application或 Renderer。`src/app/identity.zig`只消费 `app.zon` manifest与 build-time artifact option，只由 Application导入；Application的 Models/Account/MCP credential adapter读取其派生 identity，Product只经 Application组合注入取得所需的值；它不得反向依赖领域模块。Foundation SQL 合同不依赖 SQLite C 类型，只有 SQLite backend 可以依赖 SQLite；Product 只经 history schema 消费 SQL 合同。

Foundation 的 OAuth 族不发布统一 OAuth flow 或业务 policy，其 loopback 引擎只由 Application 组合。RFC 6749 授权请求、token 请求体、token 响应与 error 响应的协议层编解码属于 OAuth 合同。Account 与 Application MCP OAuth 可以消费 OAuth 合同，但必须各自拥有 endpoint、client 身份、scope、必需字段、callback path、redirect/issuer/resource 接受规则、大小上限和 invalid-request budget、时间单位、用户响应与错误映射；MCP 不得导入 Account 私有 OAuth 或 loopback policy。

Native SDK 没有提供的系统调用由需要它的 owner 在自己的模块里实现，不设 compatibility 目录或 Native SDK adapter 层，见[高层架构](architecture.md#35-native-sdk)。

精确 module imports 由 `build.zig` 强制，本文不复制内部 leaf graph。跨 owner import 必须符合上述方向，并只消费发布者显式暴露且由 build graph 具名注入的 root、contract、port 或窄 leaf；具名 leaf 不因此取得新的 owner 身份。

Product Control 的 history schema 位于其 persistence 子模块，只提供静态迁移清单与编译期校验，不拥有连接、health 或恢复方法。它消费具名的纯 SQL contract；测试负责组合真实 backend。生产 Application/Runtime 接入与业务 adapter 另行完成，不能把 schema 的具名导入扩展为任意 Product 模块直接消费 backend 的许可。历史结构与接入条件由 [Product 架构](product-architecture.md#431-history-schema) 唯一承载。

## 4. 文件放置与封装规则

- 类型和状态跟随拥有其不变量与生命周期的 owner；effect interface 由需要该 effect 的 owner 定义，由 Application 绑定具体平台实现。
- 只有形成独立 owner、公开边界或可单独测试的不变量时才拆 module；不为行数、命名整齐或未来 capability 创建空层。
- 不建立无 owner 的 `models`、`common`、`helpers`、`services` 或 `managers` 聚合目录；真正跨 owner 的纯合同必须有明确发布者和消费者。
- feature 和 aggregate 不得借目录位置升级为新的顶层 owner，也不得建立平行协议或统一 facade。
- 测试优先与实现共置；external test 进入对应 owner root，只有跨 owner 失败模式进入 `tests/integration/`。测试目录不能反向决定产品 owner。
- 删除 owner 或 public root 时，同步删除 build graph、allowlist、测试入口和规范引用；不把失去职责的实现移动到 active archive。
- 目录搬迁不得顺带改变领域合同。若同时改变 owner、public surface 或依赖方向，必须按对应真源与验证 Gate 一并收口。

## 5. 文档更新 Gate

以下变化需要更新本文：

- 新增、删除或重命名稳定 owner/module root；
- 目录转移到不同 owner；
- public module 的封装责任发生变化；
- 顶层允许或禁止的依赖方向发生变化。

以下变化不需要更新本文：同一 owner 内的文件增删改名、内部 helper 或 leaf module 调整、测试文件变化、build command 变化、artifact refresh、实现进度和 capability 状态变化。它们分别由代码、构建清单、测试或对应领域真源承担。
