# MetaWork Account 架构

> 状态：Account Product owner、Metask identity/authorization 与 credential 生命周期的 source of truth。

## 1. 文档职责

本文定义 `src/product/account.zig` 与 `src/product/account/` 的职责、状态机、OAuth/identity 合同、credential 持久化、并发和生命周期。Account 授权如何使内置 Metask provider 可用，以及 Models 如何管理目录、选择和解析，由 [Product 架构](product-architecture.md)定义。

以下事实由其他规范独占：

- 产品可见行为与 Task/模型关系见[产品需求](requirements.md)；
- Models、Product Control 与跨 owner 事务见[Product 架构](product-architecture.md)；
- Renderer 交互见[UI 设计规范](ui-design.md)；
- wire command、Snapshot 与 transport 见[Renderer Bridge 合同](renderer-bridge-contract.md)；
- 测试入口和平台证据见[验证规范](validation.md)。

## 2. Owner 与模块边界

Account 是独立 Product owner，只拥有：

- OAuth Authorization Code + PKCE 登录、refresh token rotation 与退出；
- 当前 access token、通过 OAuth Userinfo 严格验证的 Metask identity，以及进程内无 secret 的 usage history summary、VIP 等级和账号头像；
- Account authorization generation，以及供 Application 单次转移的有界 authorization lease；
- Account command/completion 合法性、attempt identity、deadline/cancel、effect queue 与 mailbox；
- 唯一 canonical、无 secret 的 `AccountView` 与 `AccountFact`；
- Account refresh token 的安全存储、恢复与删除策略。

Account 不拥有：

- provider、model catalog、Custom Provider API Key、模型 metadata、Provider-local/global selection、source generation 或模型配置持久化；
- `Protocol`、`ModelRef`、source candidate、`ExecutionConfig`、默认来源、active binding、Task admission 或 consumer recovery；
- user-managed Custom Provider、credential vault、model probe、provider/source generation 或 readiness；
- Native SDK、HTTP client、窗口、WebView、socket、平台 timer 或 credential-store 具体实现；
- AgentCore、Bridge、Renderer 或任一消费方状态。

依赖方向固定为：

```text
contract.zig          Account identity/authorization 纯合同
oauth.zig             Metask OAuth policy 与 secret value
state.zig             Account identity 事务状态机
runtime.zig           aggregate、effect admission、completion 与 commit
ports.zig             Account 所需的窄平台 capability

Application adapter → Account ports
Application coordinator → Account Runtime + Account commit sink
Product Control / Bridge → Account contract

Account -X-> Models / Product Control / Task / Bridge / Agent / Application
Models  -X-> Account Runtime / Account contract
```

Application 可以同时持有 Account Runtime 与 Models 管理 capability：它把 Account 的授权发布转给 Models，并把当次凭据出口适配成 Models 的凭据端口；何时请求目录由 Models 决定。这属于组合，不形成 Account→Models 或 Models→Account 的模块依赖。

## 3. Canonical Account 合同

公开状态只有：

```text
checking | signed_out | authorizing | authenticated
```

`AccountView` 只包含 `state`、`actions`、`cannot_reach`（wire 名 `unreachable`）、`attempt`、经过验证的 `account_id`、best-effort `display_name/email_hint/phone_hint`、Account-owned error、嵌套的 `summary`，以及 `avatar_revision`；三个资料字段都可以缺失。`avatar_revision` 只在 authenticated 时可以非空，指名 Account 此刻为当前账号持有的头像，新头像或另一账号的头像总是新的值；头像地址、版本与字节不进入 view 或 fact。完整邮箱和手机号不得进入view、fact、Snapshot、日志或安全诊断；非authenticated状态必须隐藏全部identity字段。`actions = { cancel, retry, login, logout, clear }` 由登录、动作与意图推出，界面只提供其中为真的：`cancel` 撤回等着的登录或放弃等回调的登录；`retry` 在没有动作在途、没有登录在等且带错误时为真，持有或已验证的登录立即再确认或续期，读不到凭据库时重读一次；`login` 在登录没验证、凭据库已读、没有登录在进行时为真；`logout` 持有登录时为真；`clear` 是退出留下残留且没有动作在途，发的仍是 `logout`。`cannot_reach` 只在持有或已验证的登录因没发出的失败等着重试时为真。`attempt` 是用户自己最近一次命令 `{ id, action, outcome, error_code, safe_diagnostic }`，见下一段。`summary` 只有全局 `operation = idle | refreshing`、`usage_eligibility = unknown | disabled | enabled`、`history` 与可空的 `vip_level`；`vip_level` 是 Account 查到的 VIP 等级（0–99），没查到为空，不用 0 表示没查到；当前 OAuth 合同在 authenticated history 同步时将 eligibility 置为 enabled，history 发布后端返回的日历范围以及最多 371 个严格递增且日期唯一的每日 input/output/cache creation/cache read/total Token与 recorded cost。日期精确为 `YYYY-MM-DD`，金额和 Token 都以 canonical decimal string 越过 Bridge，Host 不发布浮点数。模型目录、默认模型、source、generation、Task admission、API Key和 connection 均不得进入 `AccountView` 或 `AccountFact`。

公开命令只有 `begin_login | cancel_operation | retry_refresh | refresh_summary | open_recharge | open_account_page | open_membership | logout`。`retry_refresh` 只恢复已验证会话的 Account-owned token refresh 调度：token 已到续期点时立即启动 refresh，否则重新启动续期节拍；保存的登录没能确认时（`checking` 且 `actions.retry`），它当场再确认一次；续期失败后等着重试的已验证会话也当场续期。`begin_login` 只在没有登录、或持有的登录还没确认，且没有别的动作在途时接受；已验证的登录不接受，换账号要先退出；`refresh_summary` 只在 authenticated 时显式刷新 usage history 与 VIP 等级，不刷新 token或 Models目录。`open_recharge` 只在authenticated时请求平台通过系统浏览器打开Account-owned固定充值页 `https://www.metask-ai.com/app/billing`，不接收URL、token、account id或query，也不改变Account状态或发布fact。`open_account_page` 同样只在 authenticated 时打开固定账户页 `https://www.metask-ai.com/app/account`：OAuth 合同不提供修改头像和资料的权限，用户在那里修改；打开成功后，窗口下一次回到前台时的资料刷新不受间隔限制（见 §6）。`open_membership` 同样打开固定会员页 `https://www.metask-ai.com/app/subscription`。Account error space只描述 OAuth、identity、refresh token、summary、平台 effect 和自身资源失败，不包含 catalog、model、source、execution、Task、Session 或 consumer 语义。

除 `open_recharge`、`open_account_page` 与 `open_membership` 外，被接受的命令都开一个 attempt，回执里的 attempt id 就是它的 `id`；Account 动作与用量刷新共用一个计数器，从 1 起。它在自己的提交起的动作收口时写结果：登录要等登录结束，用量刷新等那次同步结束，撤回登录总是 `cancelled`，不起动作的命令当场写。结果取那时显示的错误：没有错误为 `succeeded`，`user_cancelled` 为 `cancelled`，其余为 `failed` 并带上错误与诊断；命令之前就在途的动作不是它的。后台的重试、续期和核实不碰它，命令被拒时放回原来那一个。Renderer 按回执号认自己命令的结果，不从 `error_code` 的变化猜；`error_code` 只说明当前状态。

## 4. Authorization lease 与 Metask provider

产品语义上，Account 授权是 Models 内置 `metask` provider 的可用性前提。这个依赖通过单向 capability 表达：

1. Account 只在公开状态为 `authenticated`、authorization generation 非零且 access token 尚未到 hard expiry 时，向 Application 产生一份 owned authorization lease；`authenticated` 下持有的 credential 就是该 identity 验证时所用的那一份或它的续期，因此 credential 不另带账号；hard expiry 由墙钟与含睡眠的 boot 时钟共同判定，任一到点即到期，到期一次就不再恢复，之后拨回时钟也不算；读不到墙钟时只看 boot 时钟；到续期点本身不撤销仍未过期的 lease，正常 refresh commit 也不得误杀使用同一 generation 的在飞 Models operation；
2. lease 只包含 opaque principal、当前 access token 和 authorization generation，必须有界、单次持有并在结束时清零；
3. 每份 lease 只给一次用途：一次目录请求，或一次解析（取出即复制、清零）；Models module 不导入 Account，也不保存或持久化 OAuth token；
4. Application 在每次发布后把授权交给 Models；Models 如何跟随（只在换账号或退出时清空；已有目录时换代不重新加载，之前加载失败的，拿到新凭据可以马上再试）由 [Product 架构](product-architecture.md#21-models-aggregate-与-account-handoff)定义；custom source 不受影响；
5. 已经交给 Task/Run 的 owned binding 按自己的生命周期收口：新登录与正常刷新一样，已接纳的 Run 原位采用当前凭据。退出登录停掉用 Metask 模型的 Task 正在跑的 Run（结束原因 `account_logout`）和整理；排在后面的消息不因此失败，随后因未登录失败并保留内容，登录后可重发。会话自己失效时不停。后续执行的接纳与续期由 [Product 架构](product-architecture.md#21-models-aggregate-与-account-handoff) 定义。
6. Account 向 Application 提供不分配 secret copy 的主线程授权状态，只有一个判断函数和四个值：`checking(epoch)` 持有登录但还没确认，或凭据库还没读；`signed_out`；与 lease 相同的 authenticated、generation 和 hard-expiry/clock gate 全部满足时为 `available(account, generation)`；已验证 identity 的 access token 已到 hard expiry 时为 `recovering(epoch)`。它只看登录本身，不看 Account 正在做什么：在没确认的登录上开始登录，消费方照旧等，排队的消息不会因此失败。消费方只读由它归成的三种用法：可以（generation）、等（epoch）、停（要登录）；`checking` 与 `recovering` 是等。epoch 数的是进程内有了结果的续期与取身份，消费方只用它把一次等待绑定到一次结果。查询没有副作用。状态、generation 与 epoch 都只在进程内使用，不进入 Renderer、日志或持久化 metadata。每装入一份 access token 推进一次 generation；授权不与 Task 绑定，既有 Task 在任意一次登录后的执行接纳与续期由 [Product 架构](product-architecture.md#21-models-aggregate-与-account-handoff) 定义。
7. Account 向 Product 提供主线程投影 visitor：只在调用期出借已装入的 access token，以及被换下、随退出或会话结束退下来而仍可能被接受的那些，不给出 refresh token。一份 access token 从装入检查到它最迟可能失效之后 60 秒：有效期从装入时刻算起，只看 boot 时钟，换下、退出和墙钟变化都不提前。到时 Application 先交 Product 清洗再销毁；没有份数上限。提交只告诉 Product 有没有 access token 被装入或结束，token 不随提交传递。access token 不落盘，上一个进程的那一份在重启后不再检查。

Account 不知道 provider 当前是否为默认值、是否存在 custom source、是否有 Task 正在运行，也不因这些事实拒绝 logout。Models 也不能调用 Account 登录、刷新或退出；它只能经凭据端口取当次凭据、跟随授权发布。

## 5. Metask OAuth 与 identity 合同

正式客户端只接受以下固定 public-client 合同：

| 项目          | 固定值                                                    |
| ------------- | --------------------------------------------------------- |
| Flow          | OAuth 2.0 Authorization Code + PKCE S256                  |
| Authority     | `https://www.metask-ai.com`                               |
| Authorize     | `https://www.metask-ai.com/oauth/authorize`               |
| Token         | `https://www.metask-ai.com/api/oauth/token`               |
| Userinfo      | bearer `GET https://www.metask-ai.com/api/oauth/userinfo` |
| Client ID     | `metawork`，无 `client_secret`                            |
| Scope         | `read model:invoke`                                       |
| Redirect      | `http://localhost:<dynamic-port>/auth/metask/callback`    |
| Usage history | bearer `GET https://www.metask-ai.com/v1/usage/stats`     |
| VIP level     | bearer `GET https://www.metask-ai.com/api/me/vip`         |
| Avatar        | bearer `GET https://www.metask-ai.com/api/oauth/avatar/<version>` |

Account 只生成 CSPRNG `state` 与 PKCE verifier，只接受 S256 challenge。每次登录由 Application callback listener 在 IPv4 loopback `127.0.0.1` 上绑定 OS 分配的动态端口；授权请求和 authorization-code exchange 必须使用同一个实际端口，并保持精确 `localhost` host 与 callback path。无法取得本地端口时登录明确失败，不改用非 loopback 地址或其他 URI。callback 只接受一次精确路径的 `GET`，严格按 form encoding 解析 query、拒绝已识别参数重复及 code/error 冲突，忽略未知扩展参数，并以 constant-time 比较 `state`；扩展参数不得提供 identity 或改变 issuer 接受政策。callback 带 `error` 时，只有 `access_denied`（用户拒绝）是取消（`user_cancelled`）；其余都是 `oauth_callback_rejected`，`error` 是 RFC 6749 形式的错误码（小写字母与下划线）时作为安全诊断，`error_description` 不保留。

有效授权回调以不含 code、state 或令牌的静态卡片响应，询问用户是否打开 MetaWork；点击 `metawork://open` 只唤起桌面应用，不承载认证材料、不替代 loopback 校验，也不改变 token exchange 与 Userinfo 的成功门槛。页面不得提前宣称账户已登录；拒绝授权与非法回调不得显示授权成功卡片。响应禁止缓存、外部资源和 referrer。用户不点击时，原登录校验仍继续；软件是否登录成功以 Account 状态为准。

authorization-code token response 必须有界解码，包含非空 `access_token`、每次必需的新 `refresh_token`、Bearer `token_type`、正整数 `expires_in`。scope 按大小写敏感的空格分隔权限集合校验，顺序与重复项不改变集合，显式返回时必须恰为 `read` 与 `model:invoke`；首次换取与刷新响应省略 scope 时沿用本次请求或此前已验证的同一权限集合，显式空值、`null`、错误类型、权限不足或额外权限均拒绝，且不得据此删除 refresh credential。refresh request 必须携带固定 `client_id = metawork`，不使用 client secret；refresh response 具有相同 token 与过期字段。token response 不提供 principal；refresh token 成功轮换并 durable commit 后不得恢复旧 token。

只有 Userinfo 是有界、结构完整的 JSON，具有非空 UTF-8 `sub`、精确 `client_id = metawork` 与非空有界 `authorization_id`，Account 才能以 `sub` 提交 authenticated identity。`name`、`email` 与 `phone_number` 都是非阻断、best-effort 资料字段：缺失、`null`、空值、类型错误、格式错误或超出字段边界都不得拒绝 identity。合法有界 UTF-8 `name` 发布为 `display_name`，否则发布空值；合法非空 `email` 必须无控制字符且恰含一个分隔本地部分与域名的 `@`，Account Host 只保留首个 Unicode 码点加 `***@` 与原域名组成的 `email_hint`，否则发布空值；合法 `phone_number` 只允许可选前导 `+` 和 7–20 位 ASCII 数字，Account Host 只保留可选 `+`、前三位数字、`****` 与末四位数字组成的 `phone_hint`；Metask 已打码的号码（数字、一段 `*`、数字，如 `138****0000`）原样发布；否则发布空值。`email` 以 `@phone.metask-ai.com` 结尾且 `email_verified = false` 时是手机号注册的占位地址，不发布 `email_hint`。`picture` 同样是 best-effort 资料字段：只有恰为 `https://www.metask-ai.com/api/oauth/avatar/` 加一个由 1–128 个字母、数字、`-` 或 `_` 组成的路径段时，Account 才保留这个路径段作为头像版本；`null`、缺失、类型错误、其他协议、主机、端口、用户信息、路径、query、fragment、转义或超长一律视为没有头像，不影响 identity。请求只发往这一固定路径加版本，不使用响应给出的完整地址。承载完整资料的 response buffer 在解析后清零。只有失败请求仍是当前 attempt 时，才允许凭据 mutation；在途 attempt 期间没有别的提交能改变 credential。refresh exchange 仅将完整有界 OAuth JSON 的 `400 + invalid_grant` 解释为 refresh credential 失效；`400 + invalid_request / unauthorized_client / unsupported_grant_type / invalid_scope` 与 `401 + invalid_client` 是明确未消费的请求或配置错误，保留 credential，解除持久阻断成功后才恢复刷新资格。Application transport 必须以实际 HTTP 发送边界交付未发送证据：DNS、TCP 连接与 TLS 握手失败，或在发送前结束的 deadline/取消，只有 worker 收口后确认尚未进入任何 HTTP 写入操作，才允许解除阻断并保留刷新资格；不改变对应的网络、deadline 或取消错误分类。其他状态码、损坏或未知响应，以及开始发送后的 network、deadline、取消、`429` 和 `5xx` 均不证明回滚，保留阻断记录且不得重放旧 refresh token。authorization-code exchange 不消费 retained credential，其 `400/401/403` 归类为 `oauth_exchange_failed`，不得删除已有会话。

Userinfo 仅将完整有界 JSON 的 `401 + authorization_revoked / user_not_found` 解释为对应 refresh credential 失效；`401 + invalid_token` 只说明 access token 被拒：保存的登录下一次确认直接换令牌（固定 30 秒）。普通 `401/403` 或协议错误不能证明 refresh token 失效，保留已提交的新 refresh token，登录照旧按退避再确认。正常已验证 refresh 沿用当前 principal，不新增 Userinfo 请求。

新的 OAuth gateway token 只发送给新 OAuth Userinfo、上述固定头像路径、`www.metask-ai.com/v1/*`、固定地址 `https://www.metask-ai.com/api/models/ratios` 与 `https://www.metask-ai.com/api/me/vip`，以及发送反馈和自动上报的固定地址 `https://support.metask-ai.com/v1/feedback`（反馈服务只用它向 Userinfo 核验账号，不保存令牌），还有用户点过「开始使用」以后的知识服务固定地址 `https://mind.metask-ai.com/api/v2/me/*` 与 `https://mind.metask-ai.com/api/v2/kb/*`；不得发送给旧 `/api/v1/auth/me` 或 `/api/v1/usage/dashboard/*`，也不得以旧 `run_mode` 决定 history admission。authenticated identity 建立后，Account 直接把 `usage_eligibility` 置为 enabled并读取以周一为起点、截至上海当天的最近 53 个周列（365–371 个日历日）的 usage stats。history 请求固定使用 `scope=user&granularity=day`，Host拥有 `Asia/Shanghai` 日历范围并把本地日边界换算为 UTC `since`（包含）与 `before`（不包含）；Renderer不提交或推断这些参数。响应必须回显 `scope=user`、`granularity=day`、`timezone=Asia/Shanghai` 与精确查询边界；Host严格校验桶顺序、唯一性、`bucket_start`、Token恒等式与 `totals`。稀疏响应中缺失日期只在整段响应通过验证后由Renderer解释为零使用。`cost_mu` 是非负毫 U 整数并在Host中无损规范化为 U 十进制定点字符串；当前已发布响应允许省略 `unit` 与 `cost_complete`，若出现 `unit` 则必须为 `mU`，每日金额因此只具有 recorded cost语义，不承诺区间费用完整。服务端新增未知JSON字段可以忽略，但已消费字段类型必须严格；identity 的三个 best-effort资料字段是明确例外，字段自身不可用时只丢弃该投影。全部金额必须在Host中规范化为十进制定点字符串，不允许NaN、Infinity、指数形式或二进制浮点直接跨Bridge；Token计数必须规范化为十进制整数文本。history 的范围必须从周一开始并覆盖最近53个周列；范围、日期顺序、唯一性和上界必须整体通过验证后才可提交。失败或不完整响应不得清空旧值或伪造零使用。summary只描述整个Metask账户，不得暗示为MetaWork独占消耗。

`/v1/models`、`/v1/model-load`、`/api/models/ratios` 与 `/v1/messages` 的 request、decode、metadata、固定 provider endpoint 和目录规则属于 Models 的 Metask provider，不在 Account 合同中定义。Account 只通过 generation-bound lease 交付当前 OAuth access token；Models 将其作为目录与模型调用的 transient bearer credential，不建立 Metask API Key 选择。OAuth token、PKCE verifier、authorization code、access/refresh token、Authorization header 和 authorization lease 不得进入 Renderer、Bridge、日志、Snapshot 或产品历史。

## 6. 事务、effect 与 commit

Account 把两件事分开：登录本身，和正在做的那一个动作。

```text
登录  none(reason: unread | absent | unreadable | logged_out, residue) | held | verified(identity)
动作  idle | authorize(attempt, exchanging) | renew(attempt) | identity(attempt)
```

`held` 是持有 refresh token（可能还有 access token）但还没确认身份；`unread` 是凭据库还没读。动作排他，每个非 `idle` 动作拥有非零 attempt identity、至多一个 worker/effect，以及成功、明确失败、取消、deadline 和 shutdown 的 terminal 规则。动作失败只让动作回到 `idle`，登录保持原样；改变登录的只有两类结果：换令牌成功（登录换成时，之前持有或验证过的登录当场结束，新的成为 `held`，再取身份），以及证明登录不能再用的失败（不能安全重发的续期、Userinfo 明说授权没了）。公开状态由两者推出：动作是 `authorize` 时为 `authorizing`，否则按登录取 `checking`（`held` 或 `unread`）、`signed_out`、`authenticated`。command 和 completion 先产生 prepared transition：先做不读写端口的合法性校验，再写盘，写盘的结果决定提交成功还是失败的转换。内存中的 credential 只在提交里改变，与状态一次换好；提交到 `signed_out` 或关闭时一定结束。写盘之后没有能拒绝提交的步骤，唯一不提交的是关闭：它只存盘，不装入。coordinator 必须按 committed current 与 prepared next 把它精确分类为 `starts | continues | finishes | no_attempt`。新 attempt 的 effect admission 失败不得提交；continuation admission 失败先提交已经观察到的外部阶段，再以 typed failure 关闭同一 attempt；terminal/no-attempt admission 失败不得误判为 continuation 或触发无 active attempt 的 panic，shutdown 必须在销毁未提交 effect 后完成收口。

登录路径为：OAuth callback → token exchange → refresh token durable commit → Userinfo identity validation → Account terminal commit。loopback worker 只等待 callback并交付包含 authorization code、PKCE verifier、callback port 与总 deadline 的 owned exchange input；主线程必须先提交 `authorize(exchanging)`，再由独立 network attempt 发出一次 token request，不得在 callback worker 内跨过 commit boundary或自动重放 code exchange。登录总 deadline 为 5 分钟，exchange deadline 为 `min(总 deadline 剩余时间, 30 秒)`。token 已提交后，identity 请求失败不能回滚旧 token：除 Userinfo 明说授权没了之外，新登录保持 `held`，按冷启动确认的退避再取身份。每次显式 `begin_login` 都开始新的 OAuth，不得消费安全存储中保留的 refresh token；它只在没有登录或登录还没确认时接受，所以新登录替换的只能是未确认的那一份，旧 identity 在新 Userinfo 验证成功前不得被新值冒充。

Account coordinator 必须先提交 Account Runtime，再按 [Product 架构](product-architecture.md#1-owner-与事务模型)定义的跨 owner 顺序交付；token 变了就由 Product Control 通过 visitor 清洗并检查。后几步都不会失败，定时任务只对照全部完成后的事实重排。token 到期、墙钟读不到或恢复不是提交：每次检查到点的工作时，coordinator 把当时的授权（不含等待的 epoch）与上次发布的比较，不同就同样依次交付、跟随、重排并发布：墙钟读不到或走偏时装入的 token 可能到这时才可用。交付按 generation 只做一次；跟随每次发布都做，由 Models 自己判断有没有变化。generation 不进入 fact。Models 的 refresh/clear/install 结果不得回写、回滚或补充 Account transaction。

Account summary 归账号，使用独立于 identity transaction 的有界单飞 attempt。authenticated identity commit 后启动一次自动同步；之后只在换账号时自动再取，同一账号的续期、token 到期与新的 authorization generation 都不再取；用户可用 `refresh_summary` 启动一次显式同步。每次触发都取得当次 authorization lease，completion 匹配 `account_id + summary attempt id` 才能提交。history 失败不能清除已有成功值，已有值在失败后转为 stale；初次无值则保持 unavailable。不得轮询、定时刷新或无界重试。token 到期、续期和读不到墙钟都不改变摘要；logout、登录进行中、identity replacement 与 shutdown 必须取消并 join 旧 attempt、清空摘要，迟到 completion只能销毁owned token和数据。

VIP 等级是摘要的一部分，跟着每次摘要同步另发一个单飞请求，没有自己的定时器或触发时机：它和 history 各查各的，互不等待，一个失败不影响另一个，也不进入用户那次刷新的结果；上一次等级请求还在途时不再发第二个。只读响应的 `level`，要求是 0–99 的十进制非负整数，其他字段不读、不存；缺失、类型不对、负数、小数或超出范围都按没查到处理。查到过之后再失败，保留原来的等级；换账号、退出、登录结束与关闭时和摘要一起清掉，在途请求取消，迟到结果只销毁。等级只在内存中，只供显示，不参与授权、模型选择或准入。

账号头像同样归账号，使用独立于 identity transaction 的有界单飞下载。identity 提交后（登录、恢复、核实或下文的资料刷新），Userinfo 给出的每个头像版本用当次 authorization lease 下载一次：要求 `200`、`Content-Type` 为 `image/webp`，正文是完整、静态、无尾随字节的 WebP 容器，不超过 128 KiB（Metask 把头像统一编码为 192 px 的 WebP，通常只有几十 KiB；这个上限留出余量，又能整件经缩略图档交付），最长边不超过 1024 px。字节只在 Account 进程内存中，不写盘、不进日志、产品历史或持久化；Renderer 只经缩略图档按 `avatar_revision` 借出这一次应答的字节。同一账号的续期、token 到期与新的 authorization generation 都保留已有头像，不重新下载；版本变化时旧头像保留到新头像到达，新头像失败则显示中性人像；退出、登录结束、换账号、没有头像或关闭时立即丢弃并取消在途下载，迟到结果只销毁。`404` 表示版本已换：Account 在空闲时向 Userinfo 核实一次（与 401 的核实同一动作），再按新版本下载；这一轮再 `404` 不再核实，直到下载成功或登录变化。`401` 按下文的 401 规则报告，消费方为 avatar，`invalid_token` 计为 token；其余失败显示中性人像，不重试、不轮询，同一版本只在之后又一次读到 identity 时才再下载。

窗口回到前台是用户动作：已验证且没有身份请求在途时，Account 在空闲时向 Userinfo 核实一次，把读到的资料与头像版本替换进 identity。它与 401 后的核实是同一动作和同一结果规则，单飞；距上次读到 identity 不足 60 秒时不发（用户在网站上改完头像回来就能看到，频繁切换窗口每分钟至多一次），`open_account_page` 打开成功后的第一次回到前台不受此限。失败不显示、不改变续期计划、不回滚登录，也不自动重试，只等下一次回到前台；Userinfo 明说授权没了或答出另一个账号时照常结束登录。identity 除此之外仍只在登录、恢复和 401 后的核实中读取，普通 catalog refresh、续期与后台定时路径都不读取。

续期由一个节拍发起。装入 token 时按墙钟与 boot 时钟各记一个续期点：到期前按有效期的四分之一提前（最少 90 秒、最多 240 秒），但不早于装入后 30 秒，也不晚于到期；任一时钟到点即到点，token 一到期就到续期点。节拍是一个 30 秒的 Host 重复 timer，只在有续期点时开；事件循环的每一轮、每个平台 timer 和窗口激活也做同一个检查，所以没有哪一个 timer 单独决定续期是否发生。检查不看谁在查询授权，授权查询也不发起续期。在途 attempt 期间不发起第二个，登录或退出期间错过的续期在其结束后的下一次检查发起；读不到墙钟时照样发起，请求按 0 记日期，新 token 只按 boot 时钟算到期。已退出的会话、正在关闭的 Runtime，以及 token 已被登录换掉而新 identity 未确认的会话都没有续期点，因此没有任何自动刷新。

节拍无法启动时保持已验证 identity，发布一次 `refresh_schedule_failed`，由事件循环的检查继续驱动，节拍启动后收回这个错误。用户可以用显式 `retry_refresh` 立即续期或重新启动节拍；不得依赖 Renderer timer、每次任意 commit 自动重试或继续发放过期 token。

Metask 的 401 只由 Account 判断。用 Account 令牌调 Metask 的地方（模型运行、图片、视频与音频、模型目录、用量、VIP 等级、头像）见到 401，都只报告令牌代次和种类：网关码 `token_expired`、`invalid_token` 是 token，其余是 other；目录、用量、VIP 等级和媒体不解析网关错误体，一律报 other；头像与 Userinfo 共用同一 OAuth 错误体，按其中的 `error` 码归类。报告可来自任何线程，并成一条待处理（代次取最新，种类有 token 就是 token），由 Account 在主线程的下一轮处理，报告方的调用里什么都不提交；不是当前令牌的忽略。下载生成的图片或音频不带令牌，存放文件的服务器答复 401 不算。已验证且空闲时：token 且这一代还没因 401 续过 → 立即续期；其余 → 向 Userinfo 核实一次（单飞）。续期与核实共用 60 秒间隔。核实到同一账号是误报，什么都不显示、续期计划不变；另一个账号或 `authorization_revoked` / `user_not_found` → 删除凭据、结束登录；`invalid_token` → 过了间隔后续期；其余失败也不显示、不改计划。403 不是凭据失效：目录不重试，以 `account_suspended` 结束，新建页提示到 Metask 官网查看、不给刷新；用量按普通失败，运行以 `account_suspended` 提示到 Metask 官网查看，Account 不动。

logout 是一次提交，持有登录或上次退出留下残留时都接受，不管在做什么：先写绑定当前 refresh token 的阻断记录（续期在途时这份记录已经写过，残留时它本来就在），再删除 Account-owned refresh credential 和这条记录，然后提交 `signed_out` 并结束内存中的 credential：refresh token 当场清零，access token 只留给投影检查。在途的动作被放弃：它的 worker 只被告知取消、不被等待，之后给出的任何结果（包括服务端已经轮换出的新 refresh token）都清零丢弃；worker 用的是自己的副本，所以本机删除不必等它。提交后向 Metask 的 `/api/oauth/revoke` 撤销删除的 refresh token（另起线程，5 秒，不等待，失败只记日志；新的撤销取消旧的），删不掉的残留照样撤销，再清一次（`actions.clear`）时也撤销。随后由 Application 通知 Models 授权不可用；它不读取 Models 或 consumer 状态。记录写入报错时什么都没有改变，只发布 Account error，并尽力删一次那条记录（报错不等于没写进去）。refresh token 删除失败时登录照样结束，进入带残留的 `signed_out` 并发布 Account error：那份 token 被记录挡住，永远不会再发；再次 logout 只需删除它。token 删除之后只是记录删不掉，不算失败：记录没有可匹配的 token，什么也挡不住。

Account credential port 的返回合同要求：正常返回成功表示该次保存或删除已提交，正常返回错误表示该次变更未提交。错误按读、写、删分开，并说明原因：凭据库锁定且此刻不能请求解锁（`locked`）、凭据库或用户在系统对话框里拒绝了 MetaWork（`denied`）、其他（`failed`）；原因由 Application binding 从 Application 唯一的凭据失败分类取得。Account 错误码相应为 `credential_store_{read,write,delete}_{failed,locked,denied}`。后续处理只看操作，不看原因：读不到可以重读，写不进的处理与原因无关，删不掉照样结束登录并留下残留；原因只用于说明与记录。SDK 维护方负责公开凭据 API 的返回合同与行为验证，Application binding 负责保持该语义并映射为 Account port 的结果，不在成功提交后追加可能失败的步骤。进程终止或调用没有返回结果不视为明确失败；若接入的 SDK 不能提供该合同，必须先增加 `outcome_unknown`、readback 或 restart reconciliation，再允许后续状态迁移。

## 7. Persistence 与恢复

Account durable authority 由系统安全存储中的 Metask refresh token 与绑定它的刷新阻断记录共同表达：

- credential service identity 为产品 Bundle ID 加 `.account`，automation 构建使用独立 `.automation.account`；
- refresh token 的固定 account name 为 `metask-refresh-token`，保留原始 token 字节格式；
- 刷新阻断记录的固定 account name 为 `metask-refresh-in-flight`，精确 ASCII 格式为 `v1:<64 位小写 SHA-256 十六进制摘要>`，摘要输入为本次旧 refresh token 完整字节；摘要按 credential 材料管理，不进入日志、Bridge、Snapshot 或普通文件，不按 TTL 自动解除；
- Account 不读写 `preferences.json` 或 `models.json`；这些格式归 Models；
- Account summary（含 VIP 等级）与账号头像仅存在于当前进程内，不写入 credential storage、文件、Task历史或日志；
- production 与 automation 的 credential service 隔离，不得相互恢复。
- Account Runtime 和平台 binding 不拥有数据目录、路径创建或文件权限；Models 等其他 owner 的持久化路径不得作为 Account 初始化前置条件。

冷启动是唯一可以消费 retained refresh token 的入口。没有 token 时进入 `signed_out`，合法残留记录仅尝试清理，清不掉也不算失败；有 token 且记录缺失时尝试 restore；记录合法且摘要匹配当前 token 时，禁止刷新并以普通登录入口要求重新登录；记录合法但摘要不匹配时，本地 token 已被替换，可以 restore 当前 token。读取 fail closed，不发 refresh HTTP，发布 Account 存储错误，并严格分两类：存储没有应答或没有内存容纳应答时，`signed_out` 记为读不到，`retry_refresh` 重读一次，不写任何东西，原来的 token 原样保留；未知版本、损坏或超长的记录或 token 重读也不会变，只给登录入口，登录保存新 token 时一并清掉旧记录。两类都不阻止应用启动。每次 restore 必须先 refresh并 durable commit，再以 Userinfo 建立 identity；后续显式登录总是新 OAuth，`signed_out` 之后没有任何自动 restore。

没有证明任何事的 restore 停在 `checking` 并保留错误，不算未登录：一是 refresh 能证明没有发出且记录已清除（与已验证会话的重试是同一个判断）；二是 token 已换并已保存，只是没取到 identity：除 Userinfo 明说授权没了（`authorization_revoked`、`user_not_found`）以外的任何失败，包括网络、deadline、429、5xx、协议错误或 worker 启动失败。它按 boot 时钟隔 30 秒、1 分钟、2 分钟、之后每 5 分钟再确认一次，再试时不清错误；已换好的 token 到自己的续期点之前只重取 identity，不再换。窗口激活、有消息开始等待、或 token 已到期而有 Run 持着 Metask 凭据时，间隔回到起点，下一次提前到上次结束后 30 秒，在途时来的也记下；`retry_refresh` 当场发起。试到成功、被证明无效、结果不确定、用户重新登录或退出为止；结果不确定、服务端明确拒绝、保存失败与 identity 明确失效仍按各自规则进入 `signed_out`。节拍无法启动时不另换错误，由事件循环的检查驱动。

没能确认时也可以重新登录，而且可以换账号；登录期间授权仍是等。授权取消、回调失败、超时或换 token 失败时，保存的 refresh token 没有被替换，回到原来的确认，重试时间不变；换 token 成功后它已被替换，新登录按上一段从头退避再取 identity。已验证的登录不接受新的登录，换账号先退出。

每个 worker 只持自己那份 credential 副本，不借用会话内存；令牌请求在发送前备好存放应答的内存，并要求不压缩的应答，发送之后到保存之前 Account 自己不再分配。备不出内存等于没有发送，也不写阻断记录。每次 refresh 先成功写入绑定当前 token 的阻断记录，再发送唯一 HTTP。它走一条新连接，不复用空闲连接、不探活；连接按 15 秒、发出后的应答按 15 秒限时，都按包含睡眠的单调时钟计。记录写入失败不发 HTTP，并尽力删一次记录（报错不等于没写进去），按凭据库失败退避；调用 transport 前的明确本地失败、transport 证明未发送或服务端明确未消费结果只尝试一次清理记录，清理失败保持阻断。合法轮换必须返回不同的新 refresh token，主线程只尝试一次保存新 token；失败保留旧记录并阻断刷新，释放未提交新 token，不建立本地保存恢复流程。新 token 保存成功后清理旧记录，再随状态一起提交安装；清理失败不回滚成功轮换，因为记录与新 token 摘要不匹配，重启可恢复新 token，下一次 HTTP 前仍必须成功覆盖记录。

已验证会话的 refresh 在两种情况下保留已验证 identity，并在 terminal commit 后按 boot 时钟固定 30 秒自动重试，次数不限：一是遇到明确未发送的 network、deadline 或取消故障，且阻断记录已成功清除；二是在写入阻断记录之前就失败（内存或 worker 启动失败）；记录写入失败按凭据库失败退避。重试开始时不清原来的错误，成功才清。每次到点只发起一个新的 attempt；后续同类失败再延迟一次，不立即循环。保留原失败诊断；只有续期节拍无法启动才发布 `refresh_schedule_failed`，并提供显式 retry。服务端明确拒绝的请求或配置错误不重试，按下一段结束会话；signed_out restore 不增加隐式重试循环。

结果不确定时保持阻断；timer、`retry_refresh`、错误展示变化、登录取消或时间经过都不能解除。`retry_refresh` 只用于未被阻断的已验证会话和没能确认的冷启动登录，不增加 signed_out restore 或保存恢复入口。除上一段的可重试失败外，已验证会话的 refresh 失败一律在本进程内立即进入 `signed_out`，包括结果不确定、收到的响应不是轮换、服务端明确拒绝、新 token 保存失败：

- 提交时结束内存中的 credential；阻断记录永久挡住的 refresh token 删除并撤销（删它不丢任何东西，撤销还能结束服务端也许已轮换出的新 token），删不掉的留在记录后面成为残留；启动读到被记录挡住的 token 同样删除并撤销；
- 错误发布为 `token_refresh_failed`，原因码作为安全诊断；invalid_grant 与删除失败沿用各自的错误。

重启时，restore 从同一 durable 状态得到同一公开状态。显式新 OAuth 保存成功可替换 token 并清理旧记录；失败或取消保留原阻断。invalid_grant、明确 Userinfo 授权失效及 logout 均先删 token 再删记录，token 删除失败不得先清记录。

写记录后、发送 HTTP 前终止进程，会保守要求重新登录；新 token 已保存、旧记录未清理时，可恢复新 token。协议保证正常系统存储返回与进程终止恢复，不承诺丢响应无感恢复、外部存储回滚或断电后的无感连续性。新旧 Host 不得同时修改同一 credential service；更新前退出旧 Host，旧二进制不理解阻断记录，不保证降级防重放。

## 8. 并发、取消、shutdown 与回归不变量

- 所有 Account state commit 与 projection 发生在主线程；worker 只通过有界 mailbox 交付 owned completion；
- 每个 attempt 最多一个 terminal completion，stale completion 必须销毁 owned secret且不能改变 state；
- 只有仍在等待 OAuth callback 的登录可以取消；callback 被主线程提交为 `authorize(exchanging)` 后取消命令即失效，credential persistence 一旦可能提交即跨过取消边界。等在续期后面、还没开始的登录请求可以撤回，续期照常；
- 停下一个动作只有一种做法：放弃。回调等待一被告知就结束，当场 join；网络请求可能卡在取消不到的 DNS 上，只被告知取消、另放一边，结果来了只清零丢弃，结束后才 join，不占新动作的位置。登录请求在没确认的登录上遇到正在取身份时，放弃取身份，浏览器当场打开；遇到续期在途时等这一次，确认成功就不再需要登录；
- 续期节拍、网络、loopback、deadline 与 cancellation 由 Account-owned policy和 Application byte/platform adapter协作收口；
- 被阻断的 refresh 不得调度或发布可重试的 `refresh_schedule_failed` 来覆盖原失败；只有明确未消费且记录解除成功才能恢复刷新资格；
- 已验证 identity 的授权状态只能是 `available` 或 `recovering`；不能安全重试的续期结果，在运行中与重启后给出同一公开状态 `signed_out`；
- 续期节拍无法启动不得静默：`refresh_schedule_failed` 必须保留 `authenticated` identity、提供显式 retry，并与 hard-expiry lease gate 共同 fail closed；授权状态仍是可以或等，由事件循环的检查驱动；
- 真正 Host stop 入口最先停止 Account command、timer、summary 与 Models 的授权跟随；Account 在执行进程关闭之后才收口，等它的续期时没有任务还在跑。Account Runtime 在 Product Control 关闭之后才释放：Product 关闭到最后仍读授权。窗口隐藏、托盘后台与 Renderer reload 不执行 Account shutdown；
- shutdown 只等在飞的 refresh，而且只等 Account 自己的 2 秒（从开始等 Account 时算起）：其间有了结果就 join，在主线程尝试一次持久化合法新 token，然后清理旧记录，没发出的删掉记录；已进入 mailbox 的合法结果同样收口。2 秒内没有结果就放弃它，阻断记录留在盘上，下次启动要求重新登录。取身份、换令牌直接放弃，回调等待当场结束。放弃后仍没结束的 worker（卡在取消不到的 DNS）不 join：闩上后它发布的一切只销毁、不唤醒。它用到的 Account Runtime、HTTP engine 和 Metask 传输放在堆上，此时不释放；其余收口（含实例标记）照常跑完后进程直接退出，不等这条线程。存储与 worker 收口期间保持平台 ports 和单实例 lease 有效；关闭不发送 Userinfo、不安装新 identity、不启动 summary/catalog，也不在退出时重新保存运行中已失败的结果；
- transport selector 已选中完整 refresh 响应时，后到的取消不能覆盖该结果；deadline/cancellation 先胜出时，必须 join worker 后检查发送边界；确认未发送才可解除阻断，否则按结果不确定保留阻断。网络 deadline 不等于 worker join 或系统存储的墙钟上限，不得提前销毁 worker 仍使用的资源；
- 关闭最终只按 Account → Product 顺序提交唯一 shutdown terminal fact，credential 随它结束，再 cancel/join 其他 worker，销毁 mailbox 并断开 ports；`deinit` 不执行平台 effect；
- 登录、refresh、restore、重新登录、取消、logout、明确 credential-store 失败、network/deadline failure、stale completion、mailbox collision 与 shutdown 都必须保持单一 terminal fact；
- Userinfo 未验证时绝不发布 authenticated identity；
- authorization generation 只随可用授权建立/替换，旧 generation 的 lease 和 completion不能再次生效；
- history summary 的 failure 和 stale 只改变 summary子投影，不回滚 identity、token rotation或 authorization generation；
- logout 后 Account 为 `signed_out`，Models 中 Metask provider 不可解析，custom source与已交付的 Task binding 不被改写；
- Account 模块和构建图不得导入 Models contract/root/runtime/ports/provider；模型类型和能力不得重新定义在 Account 中。
