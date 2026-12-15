# 前端架构方案：按功能分层，拆分 `app/App.tsx`

> 2026-12-11，基线 main `78e677d9`。MetaTeam #40604。
> 只是方案，没有改产品代码。`docs/plans/` 是临时文档：落地后，属于合同的部分进 `docs/project-structure.md` 和 `scripts/frontend-boundaries.test.mjs`，本文删除。
> 文中「依据」写明每条设计出自哪条原则、哪个来源，或者是从我们自己的数据流推出来的取舍。来源的路径和提交号见 §2。

## 已批准版本（12-12，用户批准）

D1–D14 已由用户在 12-12 批准，实施以本表为准。每条一行：最终决定和一句理由。完整理由见 §14，依据见 §2。「12-12 变化」一列标出 12-12 以来改过或复核过的条目，「—」表示 12-11 定下后没动。

| # | 最终决定 | 理由 | 12-12 变化 |
|---|---|---|---|
| D1 | 分层 `app → features → stores / services → contracts`，`components/`、`i18n/`、`platform/`、`styles/` 是旁支；功能之间不互相导入，跨功能的事在 app 组合 | 8 个桌面项目都只让一层碰原始通道，Cherry 用 lint 强制同样的四层；按功能分，是因为 App 变大的根因是没有功能拥有自己的命令 | 复核，不变；层名随 D6 改为 `services` |
| D2 | client 经 Context（`HostProvider`）提供，不用模块单例 | client 的状态绑在一次连接上，整页测试要反复渲染，会话状态要触发渲染；和 6/8 用单例的项目不同，但最像我们的 Spacedrive 也用 Context | 复核，不变 |
| D3 | 代次分三层：线级留在 `services/`，界面续体交给 `useHostCommand`，Host 的 CAS 参数留在功能 | 四种手写写法已经走样，合同要求旧结果不影响新连接 | 只随 D6 改了路径 |
| D4 | 共享进行中登记只收 5 个 key（`account`、`account.cancel`、`models.configuration`、`workspace.choose`、`task:<id>`），连接状态走 `useHostSession`，其余归功能 | 只有这五类被别的功能读到 | — |
| D5 | `app-state/` 改名 `stores/`，单独成层，位于 features 之下、和 `services/` 并列，只依赖 `contracts/`，写入口只给 app | 有单一推送 store 的 3 个桌面项目都放在通信层之外并限定写入方；快照接纳有 13 步跨功能的顺序 | 复核，不变 |
| D6 | 合同拆到顶层 `contracts/`，fixture 一起搬到 `contracts/__fixtures__/`；其余通信层从 `bridge/` 改名为 `services/`，只放 Host/SDK 通道相关代码（R11）；三件都在 PR B，之后前端不再有 `bridge/` 目录 | 前端这层只是桥一端的客户端，合同拆开后两边靠合同对齐；fixture 是合同样本；`services/` 是 Tauri 项目最常见的叫法；合计约 130 处 import、131 处脚本路径、`build.zig` 21 行，都是前缀替换 | **改**：先改为拆出合同；再由用户定改名为 `services/`；最后用户定 fixture 也搬到 `contracts/__fixtures__/` |
| D7 | 不引入 TanStack Query、zustand、路由库；自写 `useHostRead`、`useHostCommand`，语义和命名照 TanStack；「版本号 → 重读」的映射集中在一处 | 代次、安全失效立刻清空、等已提交视图、释放 Host 订阅，库都不提供；用库的 5 个桌面项目都改了默认值、包了一层，没有一个有安全代次 | **复核，不变**（§15 对照和候选结构复核）；采纳了集中的版本映射 |
| D8 | 设置页是 app 层的组合页，各 section 归各自的功能 | 它装着 4 个功能的内容；桌面项目的设置页也都在组合层 | 复核，不变 |
| D9 | 迁移时显露的代次语义差异，随功能 PR 一起改成丢弃，逐条列出并配测试 | 合同已经规定；单独开 PR，同一段代码要改两次 | — |
| D10 | 防止 App.tsx 再长大：结构规则 R7，加迁移期的 `client.` 棘轮 R10；不设行数上限，也不设 props 数上限 | 直接针对根因；行数门槛拦不住换个地方再长大 | — |
| D11 | 任务对话这一簇（输入框、提交、Run、收件箱交接）动手前先单独出一份形状提议 | 这里耦合最深，先定 owner 再搬 | — |
| D12 | 按 §10.1 的顺序迁移，审批第 2 步合并后开工，一个功能一个 PR | 基础 PR 在前，然后由叶子到中心 | — |
| D13 | 类型化请求放在 `services/requests/<domain>.ts`，按 Host 命名空间拆开 `client.ts` 的 140 个方法，随功能 PR 逐个搬；功能里的编排层叫 `hooks` | 8 个桌面项目都把类型化请求放在通信层；拆分的 owner 是 Host 命名空间，不是行数 | **新增** |
| D14 | 不套 `shared/` 外层目录，`components/`、`i18n/`、`platform/`、`styles/` 留在顶层作为旁支 | 8 个项目都没这样做；套一层要改约 370 处 import，边界规则也不会更好写 | **新增** |


## 0. 结论

1. **根因属实，但比说明里描述的更具体。** App 是全应用唯一能拿到 `BridgeClient` 的地方（`App.tsx:634`）。还有第二个原因：每个操作都要经过三件只有 App 有的东西：代次（`bridgeGenerationRef`）、刷新已提交视图（`refreshSnapshot`）、命令栏反馈（`beginOperationFeedback`）。所以只给 features 一个 Context 里的 client 不够，三件都要变成共享层能力，功能才搬得走。
2. **分层：`app → features → stores / services → contracts`，单向依赖；`components/`、`i18n/`、`platform/`、`styles/` 是旁支。** 依据主要来自 8 个 React 加 Electron/Tauri 的桌面项目（§2，12-12 改），Bulletproof、FSD 降为次要依据。功能之间不互相导入，跨功能的事在 `app/` 组合。类型化请求按 Host 命名空间放在 `services/requests/`，功能里的 `hooks` 只做编排。
3. **「读从 store 取，写归功能」大体成立，要补三处。**
   - 快照是按范围读的（`ViewScope`）。范围由 app 层根据导航和两个功能的输入拼出来。
   - 有十来种按需拉取的读取不在快照里，比如收件箱页、Skill 目录、文件预览、目录列表。它们和命令一样，归各自的功能；共用的代次和重读逻辑由共享原语 `useHostRead` 负责（§5.4）。
   - 写命令之后要「等已提交视图」。这一步由共享的命令 hook 负责。
4. **代次判断分三层。**
   - 线级的（连接、快照读取、请求 identity）留在通信层（今天的 `bridge/`，改名后的 `services/`），逻辑不动。
   - 界面操作的「await 之后丢弃旧代次结果」和「换代时清掉进行中状态」，统一交给一个共享 hook `useHostCommand`。
   - MCP、Skill 等命令参数里的 `expected*Generation` 是 Host 的业务 CAS 条件，不是断线代次，留在功能里。
5. **「操作中」默认归功能。** 会挡住别的功能的五类放进共享登记，按 key 观察，形态仿 TanStack Query 的 `useIsMutating`：
   - `account`
   - `account.cancel`
   - `models.configuration`
   - `workspace.choose`
   - `task:<id>`

   连接状态归 Host 会话。
6. **命名。**
   - 合同从 `bridge/` 拆到顶层 `contracts/`；剩下的通信层改名为 `services/`（12-12 用户定，D6）。fixture 一起搬到 `contracts/__fixtures__/`（12-12 用户定）。三件放在同一个机械改名 PR（PR B），合计约 130 处 import、131 处脚本路径、`build.zig` 21 行、2 份文档、3 行 Zig 注释，之后前端不再有 `bridge/` 目录。`services/` 只放 Host/SDK 通道相关的代码。
   - `bridge` 这个词只留给 Zig 一侧和 Bridge 这条架构边界：`src/bridge/`、`renderer-bridge-contract.md`，以及类名 `BridgeClient`。
   - `client.ts` 按 Host 命名空间拆成 `services/requests/<domain>.ts`（D13）；功能里的编排层叫 `hooks`；不套 `shared/` 外层目录（D14）。
   - `app-state/` 建议改成 `stores/`：迁移后它装的是几个全局 store；而且 `app-` 前缀和「features 不得导入 app」这条规则相冲突。
7. **边界测试要先修。** 现在把目录改个名，规则就会静默失效。还要补上 features → app 等方向，每条规则配违规样例。防止 App.tsx 再长大，靠结构规则：`app/` 不调 Host 命令；迁移期间再加一个 `client.` 调用数的棘轮。不设行数上限。
8. **迁移共约 19 个 PR。**
   - 先做 4 个基础 PR：守卫、改名、Host 会话与快照 store、命令 hook 与反馈 store。
   - 再从叶子功能做起：定时任务 → MCP → Skill → 账号 → 模型 → 设置 → 审批 → 工作区 → 导航与搜索 → 任务列表 → 任务面板。
   - 最后是任务对话这一簇：输入框、提交、Run、收件箱交接。这一簇先单独出一份形状提议，再动手。
   - App.tsx 预计从 7.7k 行降到 1–1.5k 行。开工要等审批第 2 步合并。

## 1. 现状（12-11 在 `78e677d9` 上实测；和说明不一致的地方标「更正」）

| 项 | 实测 | 说明里的说法 |
|---|---|---|
| `app/App.tsx` 行数 | 7,719。历史：09-01 2,939（`1dd5a307`），10-15 4,118，11-15 6,233，12-01 7,251 | 一致 |
| Host 命令 | App 引用了 100 个不同的 `client.*` 成员（grep 出 101 个，其中 `client.ts` 是 import 路径误匹配），去掉 `available`、`attachmentInputMode` 和三个 `on*` 订阅，大约 95 种命令。另外 App 还把 `client` 传进 6 个 hook、1 个组件和 `editCustomModel`（见下面「features 调 client」那一行） | 一致 |
| hook 数量 | App 函数体内（第 416 行起）：`useState` 57、`useEffect` 35（另有 `useLayoutEffect` 4）、`useRef` 65、`useCallback` 15、`useMemo` 12 | **更正**：说明写的是 30 个 useState、38 个 useRef，实际更多。计数方法是按词边界统计出现次数，不含 import 行 |
| 根因 | `App.tsx:634` 的 `const client = useMemo(() => new BridgeClient(), [])`，没有 Context | 一致 |
| features 调 client | **更正**：「没有一处直接调 client」不准确。5 处功能代码通过参数拿到 client 并直接调用：<br>• `useInbox(client…)`，参数类型是 `InboxClient = Pick<BridgeClient,…>`，见 `features/inbox/MessageInbox.tsx:43`<br>• `InboxHandoffProvider`，`Pick<BridgeClient,"handoffSessions"\|"changeHandoff">`<br>• `useSkillScope(client…)`<br>• `useFeedbackReports(client…)`<br>• `features/composer/host-drafts.ts`<br>这是现成的先例：功能声明一个窄端口，由上层注入 | 部分不准 |
| features 从 `bridge/` 导入 | 按语句计 94 条：85 条只导入类型，8 条导入值，1 处 `import()` 类型引用。8 条值导入是：<br>• 合同常量 `maxPreviewImageBytes`、`processToolKinds` 等<br>• `bindWindowTitlebar`<br>• `runDiagnostics`<br>• `BridgeCommandTimeoutError`，在 `ScheduledTasksPage.tsx:30` | 说明的 42/6 是按行算的，口径不同，结论一致 |
| `TaskContent` props | 42 个，加一个 `key`（`App.tsx:7347-7466`）。**输入框更重**：`ComposerFooter` 收 70 个 props（5783-6137），`SettingsPage` 33 个，`McpPage` 25 个 | 说明写 44 |
| features → `app/` | 5 处：<br>• `AboutMetaWorkDialog`、`AboutSettingsContent`、`AccountIdentity` 导入 `app/product-identity.ts`<br>• `FeedbackReports` 导入类型 `HostSettingsControl`（`app/host-settings.ts`）<br>• `ScheduledTasksPage` 导入 `app/new-task-model-selection.ts` | 一致 |
| features 之间互相导入 | 0 处 | — |
| `components/` 根目录 | 10 个文件，约 1.4k 行，只依赖 `ui/`、`i18n/`、`platform/`。每个都有 2 处以上的使用方（各功能、app，或根目录里的其他组件） | 一致 |
| 代次相关 | `App.tsx` 194 行，`bridge/client.ts` 89 行。**但这两个数里混了四种不同的东西**，分类见 §5.1 | 数字一致，含义要拆开 |
| `app/` 里的其他文件 | 共 19 个（不含 App.tsx），其中 8 个属于具体功能或共享层，去向见 §3.3 | 一致 |

**边界测试的现状**（`scripts/frontend-boundaries.test.mjs:37-96`）：
- 用正则扫原始文本，注释里的 import 也会被匹配到。
- 层名是写死的字符串，又没有「未知层」断言。所以只要把 `app-state` 或 `bridge` 改个名，相关规则就会悄悄失效，测试照样通过。
- 没有检查这几个方向：features → app、`i18n`、`platform`，也不限制 app。
- 依赖方向的规则没有违规样例。只有 T6 和交接草稿导入两条规则有违规样例（:664-813）。

**测试对前端路径的依赖**：`scripts/*.test.mjs` 共 106 个，其中 75 个引用了 `frontend/src` 下的真实路径。加载方式有四种：
- **A**：Node 24 原生剥类型，直接 import `.ts`。
- **B**：Vite `ssrLoadModule`，所有 `.tsx` 都这样加载。
- **C**：Vite 插件按路径打桩。
- **D**：读源码文本，再用正则断言。

**直接受迁移影响的是 D 类**：6 个文件里的 13 个用例，在 `App.tsx` 的源码上跑正则，清单见 §10.3。
- 还有 8 个文件通过 Vite SSR 真的渲染整个 App，是最强的回归网：
  - `attachment-removal`
  - `composer-submission`
  - `feedback-interaction`
  - `model-setup`
  - `run-error-report`
  - `skill-import-interaction`
  - `task-archive-visibility`
  - `task-panel`

另有几处路径写死在测试以外：
- `build.zig` 用 `@embedFile` 嵌入了 21 个 `frontend/src/bridge/__fixtures__/*.fixture`。
- `scripts/verify-frontend-build.mjs:44` 导入 `bridge/renderer-errors.ts`，每次构建都会跑。
- `scripts/generate-renderer-wire.mjs:9` 生成 `bridge/generated-wire.ts`。

## 2. 参考来源与取舍

> 12-12 改写。主要依据换成 8 个渲染端用 React、外壳是 Electron 或 Tauri 的桌面项目（2.1–2.3）。Bulletproof、FSD、Redux 风格指南降为次要依据，只保留和桌面项目一致的通用原则（2.5）。用户给的候选目录结构在 2.4 对照。
> 所有来源都用 `gh api` 只读取得（12-12），没有 clone，也没有执行其中的任何命令。各仓库里写给 AI 代理的 AGENTS.md、CLAUDE.md 只当资料读。没有发现可疑内容。

### 2.1 选了哪些项目

标准：渲染端是 React；外壳是 Electron 或 Tauri；9-12 以后还有推送；渲染端的规模不比我们小。我们的 `frontend/src` 是 122 个 `.tsx` 加 104 个 `.ts`。

| 项目 | 外壳 | 提交 | 最后推送 | 渲染端 `.ts/.tsx`（不含测试） | 结论 |
|---|---|---|---|---|---|
| GitHub Desktop `desktop/desktop` | Electron | `55215bf2` | 12-11 | `app/src/ui` 488，另有 `lib` 343、`models` 61 | **选入**。注意它不是瘦客户端：渲染端开了 `nodeIntegration`，关了上下文隔离（`app/src/main-process/app-window.ts:65-72`），git 和数据库都在渲染端 |
| Signal Desktop | Electron | `9ba3cfac` | 12-10 | `ts/` 1,856 | **选入**。整个应用跑在 preload 的隔离环境里（`app/main.main.ts:729-737`） |
| Cherry Studio | Electron | `5f4b9c4e` | 12-12 | `src/renderer` 2,337 | **选入**。状态归主进程、渲染端只做缓存，是 Electron 里和我们最像的一个 |
| Insomnia | Electron | `b0f760f2` | 12-11 | `ui`、`routes`、`basic-components` 共 773 | **选入** |
| clash-verge-rev | Tauri | `0ab23e89` | 12-11 | `src/` 243 | **选入**。规模偏小，但边界规则最严，防旧回复的做法和我们最接近 |
| Jan | Tauri | `49a84bde` | 11-23 | `web-app/src` 616 | **选入** |
| Spacedrive | Tauri | `8d732054` | 12-07 | `packages/interface` 305、`ts-client` 30、`apps/tauri` 14 | **选入**。架构和我们最像：Rust 核心跑在独立进程 `sd-daemon`，前端经代理连接，合同类型由 Rust 生成。**存疑**：`AGENTS.md` 说 Tauri 版是主力，`apps/native/AGENTS.md` 却说发布的是 GPUI 版 |
| Yaak | Tauri | `1e8ecfd1` | 12-07 | `apps/yaak-client` 406，`packages/ui` 191 | **选入** |
| Pot | Tauri | `594d32ed` | 07-04，已归档 | — | 排除：已归档。§15 原来引用过它，已改 |
| Bruno | Electron | `9c3f5242` | 12-11 | 渲染端主要是 `.js` | 排除：渲染端是 JavaScript，没有类型合同可比 |
| Chatbox | Electron | `1120dbe6` | 12-11 | 463 个 `.tsx` | 排除：和 Cherry Studio 同类（AI 聊天客户端）；`package.json` 里 TanStack Router 和 react-router-dom 并存，zustand、jotai、swr、TanStack Query 四种也同时在，正处在迁移中，看不出定型的结构 |
| Clash Nyanpasu | Tauri | `0585769d` | 12-11 | 839 个 `.tsx` | 排除：和 clash-verge-rev 同一领域，保留边界规则更完整的那个 |

### 2.2 八个项目的做法（路径都在所列提交上）

**顶层怎么分**

| 项目 | 外壳 | 共享层 | 功能代码 |
|---|---|---|---|
| GitHub Desktop | `ui/index.tsx` 建好 store 和 `Dispatcher` 后渲染 `ui/app.tsx` | `ui/lib/`（UI 套件）、`models/`、`lib/`（非界面逻辑和 store） | `ui/` 下扁平的功能目录：`changes/`、`history/`、`branches/` 等。没有路由，按状态选视图 |
| Signal | `ts/windows/main/`（分阶段 preload）、`ts/background.preload.ts`、`ts/state/roots/createApp.preload.tsx` | `ts/util`、`ts/types`、`ts/hooks`；设计系统是单独的包 `packages/axo` | `ts/state/{ducks,selectors,smart}` 按领域分；`ts/components` 778 个展示组件；导航是一个 Redux slice（`ts/state/ducks/nav.std.ts`） |
| Cherry Studio | `windows/<name>/`（`entryPoint.tsx`、`XxxApp.tsx`）、`routes/` | `components/`、`hooks/`、`services/`、`utils/`、`data/`、`ipc/`；`packages/ui`、`src/shared` | 目标是 `features/<domain>/`，尚未落地，目前散在 `pages/<domain>` 等处（`docs/dev/references/architecture/renderer.md` §2） |
| Insomnia | `entry.client.tsx`、`root.tsx`、`routes.ts`（React Router v7 framework 模式） | `basic-components/`（UI 套件）；`common/`（主进程和渲染端共用） | `routes/` 下约 170 个路由模块；`ui/components/` 按功能分子目录 |
| clash-verge-rev | `main.tsx`、`pages/_layout.tsx`、`pages/_routers.tsx`、`providers/` | `components/base/`、`utils/`、`types/`、`services/`、`store/` | 按技术类型分：`components/<domain>/`、`pages/*.tsx`、`hooks/use-*.ts` |
| Jan | `main.tsx`、`providers/StartupProvider.tsx`、`routes/__root.tsx` | `components/ui/`、`utils/`、`types/`、`constants/`、`i18n/` | 按技术类型分：`containers/`、`routes/`、`hooks/`、`lib/` |
| Spacedrive | `apps/tauri/src/App.tsx`（平台外壳）、`packages/interface/src/Shell.tsx`（跨平台外壳） | `packages/ts-client`（客户端、生成的类型、hooks）、`hooks/`、`contexts/` | `routes/<feature>/`，如 `explorer` 自带 `hooks/`、`views/` |
| Yaak | `main.tsx`、`routes/__root.tsx` | `packages/ui`、`packages/platform`（宿主抽象）、`lib/` | 按技术类型分：`hooks/`（101 个）、`commands/`、`components/` |

**通信层和命令**

| 项目 | 通信层 | 合同 | 怎么拿到 | 命令放哪 |
|---|---|---|---|---|
| GitHub Desktop | `lib/ipc-renderer.ts`、`ui/main-process-proxy.ts` | 手写共享类型表 `lib/ipc-shared.ts`（`RequestChannels`） | 模块导入 | 集中：`ui/main-process-proxy.ts` 约 60 个函数；应用级动作集中在 `Dispatcher`（`ui/dispatcher/dispatcher.ts`） |
| Signal | 全局对象 `window.IPC`（`ts/windows/main/phase0-sandbox.sandbox.ts`）；SQL 走 `ts/sql/Client.dom.ts` 的 `DataReader`/`DataWriter` | 按领域各自定义类型，没有统一注册表 | 全局对象和模块单例 | 大体集中在 `window.IPC` 一个对象上，约 60 个方法 |
| Cherry Studio | preload 暴露 `window.api`；渲染端门面 `src/renderer/ipc/ipcApi.ts` | `src/shared/ipc/schemas/<domain>.ts`，约 75 个 zod 文件；主进程处理器按领域穷尽检查；渲染端只能 `import type` | 模块单例 `ipcApi` | 合同按领域分；调用 `ipcApi.request('route')` 的地方分散在各处 |
| Insomnia | preload 暴露全局 `window.main` 等（`src/entry.preload.ts`） | 手写：`src/main/ipc/main.ts`、`electron.ts`、`types/global.d.ts` | 全局对象和模块单例 | 旧做法是路由的 `clientAction`；新做法是按领域的 TanStack mutation hook，放在 `src/ui/hooks/data/use-<domain>.ts` |
| clash-verge-rev | `services/`：`cmds.ts` 包装生成的 `bindings.ts` | tauri-specta 生成，CI 检查和 Rust 一致（`.github/workflows/contract-parity.yml`） | 模块导入 | 集中在 `services/cmds.ts`；写操作统一经 `services/mutate.ts` |
| Jan | ServiceHub：`services/<domain>/{types,default,tauri}.ts` | 手写 | 放在 zustand 里（`hooks/useServiceHub.ts`）；非 React 代码用 `getServiceHub()` | 按领域分，但有 10 个文件绕开它直接 `invoke` |
| Spacedrive | `packages/ts-client`：`SpacedriveClient` 加 `TauriTransport` | specta 生成 `generated/types.ts`，10k 行，292 个操作 | **React Context**：`App.tsx:99` 创建实例，由 `SpacedriveProvider` 提供（`hooks/useClient.tsx`） | 没有手写的命令模块，用通用 hook 加操作名，如 `useLibraryMutation('files.copy')` |
| Yaak | `packages/platform`：`rpc`、`listen`、窗口、文件等 | ts-rs 生成 `RpcSchema`（114 个命令），每个 crate 另有自己的 bindings | 模块单例 `platform`（`registry.ts:36`），启动时可以换实现 | 合同集中在一个 `RpcRouter`，调用点分散 |

**推送怎么接**

| 项目 | 在哪订阅 | 放进哪里 | 防止旧回复覆盖新状态 | 重载、重连后怎么恢复 |
|---|---|---|---|---|
| GitHub Desktop | `ui/index.tsx:367-399`、`lib/stores/app-store.ts:1129-1140`、`ui/app.tsx` | `AppStore` 的私有字段，每帧合并一次通知 | IPC 没有；异步工作在 await 之后重新核对身份（`app-store.ts:2329-2343`） | 渲染端全部重建，`loadInitialState()` 读本地库 |
| Signal | `ts/background.preload.ts:1385-1430` | 经 `window.reduxActions` 写进 Redux | IPC 没有；搜索等处丢弃不是最新的结果（`ts/state/ducks/search.preload.ts:786-789`） | 从主进程的 SQL 重建，再 `initializeRedux` |
| Cherry Studio | `useIpcOn`、`ipcApi.on`，分散在组件、hook 和服务里 | AI 流放在 `MessageProjectionService`；数据变化让 SWR 重取 | AI 流有：只接受 revision+1，出现断档就用新的 `subscriptionId` 重新挂上，旧订阅的事件丢弃（`docs/dev/references/ai/execution-overlay.md:85-89`） | 重挂时读取当前基线 |
| Insomnia | `src/ui/renderer-listeners.ts`、`root.tsx`、`AppDataCacheProvider` | 由推送驱动的 TanStack 客户端 `dbQueryClient` | 没有顺序保护，只有几处局部守卫 | 重载时全部重跑；登出时直接 `window.location.reload()` 清空内存状态（`root.tsx:376-384`） |
| clash-verge-rev | **只有一处**：`services/bus/use-event-bus.ts`，在 `pages/_layout.tsx` 挂一次 | 用纯 reducer action 写 store；刷新类事件只让 SWR 重取 | **有**：`store/store-reads.ts` 维护 `runRevision`，读取回来时修订号对不上就丢；`src/AGENTS.md` 明文要求旧回复不能覆盖新状态 | 先订阅，再补读一次（`onSubscribed()`）；窗口聚焦时重读；可见时每 30 秒轮询 |
| Jan | 分散在多个 hook 和组件里 | 各个 zustand store | 没有统一机制，只有几处局部计数器 | 重新初始化 ServiceHub，从 Rust 设置库补回 23 个持久化 store |
| Spacedrive | `SubscriptionManager` 按过滤条件合并订阅 | TanStack 缓存，用 `setQueryData` 深合并 | 没有修订号；事件丢失时后端发 `Refresh`，前端对全部查询 `invalidateQueries()` | 断连时整棵界面树换成遮罩，重连后重新挂载、重新拉取 |
| Yaak | 启动时在模块顶层 `listen`（`crates/yaak-models/guest-js/store.ts:18`） | jotai 原子 | 没有修订号；切换工作区时整份快照替换，也没有请求令牌 | 重载后重读当前工作区的整份快照 |

**全局 store 和库**

| 项目 | 全局 store | 谁能写 | 状态库 | 路由 | 数据请求库 |
|---|---|---|---|---|---|
| GitHub Desktop | `AppStore`（`lib/stores/app-store.ts`，13k 行） | 只经 `Dispatcher`，注释称它为「the hub for state」（`dispatcher.ts:166-181`）；靠约定 | 无，自写 | 无 | 无 |
| Signal | Redux，`ts/state/` | 非 React 代码用 `window.reduxActions`，React 只在 smart 容器里写；文件后缀 lint 间接限制 | redux 5 | 无，导航是 Redux slice | 无 |
| Cherry Studio | 无：状态归主进程 | — | 无 | TanStack Router | SWR |
| Insomnia | 无（`AGENTS.md:113`：不用 Redux 和 Zustand） | — | 无 | react-router 7 | TanStack Query 5 |
| clash-verge-rev | 一个：`store/app-store.tsx`（Context 加 reducer） | 只有事件总线和 store 自己的读取（`src/AGENTS.md`）；靠约定 | 无 | react-router 8 | SWR，外面包了一层 |
| Jan | 多个 zustand store（58 个文件） | 任何地方，包括别的模块直接 `X.setState` | zustand 5 | TanStack Router | 无 |
| Spacedrive | TanStack 缓存加多个 zustand store | 任何地方 | zustand 5 | react-router-dom 6 | TanStack Query 5 |
| Yaak | `jotaiStore`（`lib/jotai.ts`） | 任何地方，18 个文件调用了 `jotaiStore.set` | jotai 2 | TanStack Router | TanStack Query 5 |

### 2.3 归纳：桌面项目的普遍做法

1. **只有一层能碰原始通道。** 8 个项目都有这个意图，其中 6 个用机械检查或明文规定来约束：
   - clash-verge-rev：lint 只许 `services/cmds` 调 `invoke`、只许 `services/bus` 订阅事件，CI 检查不允许用注释关掉（`eslint.config.ts:14-90`、`scripts/check-architecture.mjs`）。
   - GitHub Desktop：禁止直接导入 `ipcRenderer`（`.eslintrc.yml:163-185`）。
   - Cherry：渲染端对合同只能 `import type`（`scripts/lint/import-boundaries.mjs:285-288`）。
   - Signal：按文件后缀限制每个文件能跑在哪个环境。
   - Jan：用测试禁止扩展里直接 `invoke`。
   - Yaak：文档规定只有 `packages/platform/src/tauri` 能碰 `@tauri-apps/*`，实际也遵守了。
2. **类型化请求放在通信层，按后端领域分，或者从合同生成；没有一个项目放进功能目录（8/8）。** 功能侧只做编排：Insomnia 是 `ui/hooks/data/use-<domain>.ts`；clash-verge-rev 是 `hooks/use-*.ts` 加 `services/mutate.ts`；Spacedrive 是通用 hook。
3. **合同多数是生成的，至少也有一份共享类型表。**
   - 生成的：clash-verge-rev（specta，CI 校验）、Spacedrive（specta）、Yaak（ts-rs）。
   - 手写共享表：GitHub Desktop、Cherry（zod，主进程穷尽检查）、Insomnia。
   - 只有 Cherry 把合同单独放成一个目录（`src/shared/ipc`），并限制渲染端只能取类型。其他项目的合同都放在通信层里面，如 `services/bindings.ts`、`ts-client/generated/`、`lib/ipc-shared.ts`。
4. **拿到通道的方式，多数是模块单例或全局对象（6/8）。** Jan 放在 store 里。只用 Context 的是 Spacedrive，它也是 8 个里架构最像我们的：核心跑在独立进程，前端经代理连接，有重连。
5. **推送来的状态有三种放法。**
   - 有单一 store 的 3 个项目都限定了写入方：clash-verge-rev、GitHub Desktop、Signal。
   - 没有 store 的 2 个，状态归主进程，渲染端只做缓存：Cherry、Insomnia。
   - 多个 store、哪里都能写的 3 个，都没有统一的防旧回复机制：Jan、Spacedrive、Yaak。

   store 都放在通信层之外的独立目录（`store/`、`lib/stores/`、`ts/state/`），或者放在客户端包里（Spacedrive 的查询缓存、Yaak 的 models 原子）。
6. **防止旧回复覆盖新状态。** 显式的修订号只有两个项目：clash-verge-rev（运行状态）和 Cherry（AI 流）。其余靠 await 之后核对身份，或者完全没有。**8 个项目都没有「安全代次」这个概念**，最接近的是 Insomnia 在登出时整页重载。
7. **目录。** 明确以 `features/<domain>/` 为目标、并用 lint 强制分层的只有 Cherry。它分四层：组合、领域、共享、原语（`renderer.md` §2，`import-boundaries.mjs:784-812`）。其余项目按技术类型分（`components/`、`hooks/`、`pages/`、`routes/`），或者用扁平的功能目录（GitHub Desktop 的 `ui/<feature>`、Spacedrive 的 `routes/<feature>`）。
8. **库。**
   - 数据请求库 5/8：TanStack Query 3 个（Insomnia、Spacedrive、Yaak），SWR 2 个（clash-verge-rev、Cherry）。用了的都改过默认值、在外面包了一层：
     - Insomnia 由推送驱动的那个客户端设为 `staleTime`/`gcTime: Infinity`、`retry: false`、`networkMode: 'always'`（`AGENTS.md:101`），和 §15 里 B 的配置一样；
     - clash-verge-rev 在 SWR 外面包了一层 TanStack 风格的接口；
     - Yaak 设为 `retry: false`、`refetchOnMount: false`。
   - 路由库 6/8。没有路由的两个（GitHub Desktop、Signal）按状态选视图。
   - 状态库 4/8：zustand 2 个、jotai 1 个、redux 1 个。

### 2.4 候选目标结构对照

用户给了一份示意结构（以 notes 为例）。主链是 `main.tsx → app → features → ipc → contracts`，`shared/ui` 是旁支，供 app 和业务组件复用。它的要点是：
- `app/nativeEvents.ts` 统一订阅窗口级事件，转成缓存刷新等动作；
- `features/<x>/hooks.ts` 负责编排查询和写入，`queryKeys.ts` 放缓存键；
- `ipc/<domain>.ts` 放类型化请求，`ipc/events.ts` 放类型化订阅；
- `contracts/<domain>.ts` 放跨进程的请求、响应和事件载荷。

**和 8 个项目比：**
- 主干（外壳 → 功能 → 通信层 → 合同）和 Cherry 的四层一致。
- 「类型化请求按领域放在 ipc」和 2.3 第 2 条一致。
- 「合同单独成一层」只有 Cherry 这样做。
- `nativeEvents.ts` 集中订阅，和 clash-verge-rev 的 `services/bus` 一致。
- 「hooks 加查询缓存加 queryKeys」是 Insomnia、Spacedrive、Yaak 的做法。

**我们的目录对到这条链上：**

| 候选 | 我们 | 说明 |
|---|---|---|
| `main.tsx` | `main.tsx` | 相同 |
| `app/App.tsx`、`app/providers.tsx` | `app/App.tsx`、`app/provider.tsx`（§3.3） | 相同 |
| `app/nativeEvents.ts` | `app/provider.tsx` 里的快照接纳中枢（§7），加上快捷键和通知点击（`onShortcut`、`onTaskOpen`）的处理 | 我们的推送不是「事件 → 刷新缓存」，而是「修订号 → 连接拉快照 → 按顺序接纳」，要走 §7 的 13 步。快捷键和通知点击可以放进 `app/native-events.ts`；接纳中枢留在 `provider.tsx` |
| `features/<x>/hooks.ts` | 原方案的 `features/<x>/api/`（编排 hook） | **改名为 `hooks`**（见下文） |
| `features/<x>/queryKeys.ts` | 无 | 我们没有查询缓存。按需读取的身份由 `useHostRead` 的 key 表达，写在各功能的 hook 里 |
| `ipc/client.ts` | `bridge/client.ts` 的核心：传输、超时、连接级状态 | 改为 `services/client.ts`（D6，12-12 用户定） |
| `ipc/<domain>.ts` | `bridge/client.ts` 里的 140 个公开方法 | 改为 `services/requests/<domain>.ts`，按 Host 命名空间拆（见下文） |
| `ipc/events.ts` | `bridge/client.ts` 的 `on*` 订阅、`bridge/connection.ts`、`bridge/snapshot/` | 改为 `services/connection.ts`、`services/snapshot/`。连接和快照传输比「事件订阅」重得多：要处理代次、安全代次、修订号合并和读取范围。所以各自成文件 |
| `contracts/<domain>.ts` | `bridge/` 里的 `contracts.ts`、`decode-contracts.ts`、`generated-wire.ts`、`wire-codec.ts`、`commands.ts`、`drafts.ts`、`feedback.ts`、`settings.ts`、`contract-error.ts`、`metawork-error.ts` | 共约 14.2k 行。`commands.ts` 里是命令名和事件名，Zig 一侧的 `src/bridge/dispatcher.zig` 用的是同一份名字，属于合同，所以放合同这边，不放通信层 |
| 通信层的其余部分 | `connection.ts`、`snapshot/`、`attachment-receive.ts`、`file-preview.ts`、`preview-image-pool.ts`、`preview-slots.ts`、`window-chrome.ts`、`renderer-errors.ts` | 连同 `client.ts` 共约 4.3k 行 |
| `shared/ui/` | `components/ui/`、`components/ai/`、`components/` 根目录 | 一一对应 |
| 放不进链里的 | `app-state/`，改为 `stores/`（见下文）；`i18n/`、`platform/`、`styles/` | 后三个是 shared 的旁支，和 `shared/ui` 同级。要不要套一个 `shared/` 外层目录，见下文 |

**快照 store 放在哪一层**（链上没有 store 层）：
- 8 个项目里：
  - 有单一推送 store 的 3 个，都把它放在通信层之外的独立目录：clash-verge-rev 的 `src/store/`、GitHub Desktop 的 `app/src/lib/stores/`、Signal 的 `ts/state/`。写入方限定为事件总线或 `Dispatcher`。
  - Spacedrive、Yaak 把缓存放进客户端包：查询缓存、models 原子。
  - Cherry、Insomnia 没有 store。
- **推荐**：`stores/` 单独成一层，位于 features 之下，和 services 并列：`app → features → stores / services → contracts`。stores 只依赖 contracts（快照类型），不依赖 services 的运行时代码。
- **理由**（从我们的需要推出）：
  - 快照接纳有 13 步顺序依赖，其中多数跨功能（§7）。如果照 Spacedrive、Yaak 的做法把 store 放进通信层，这些步骤要么跟着进通信层，通信层就得知道输入框、草稿和审批；要么在 app 里做完再写回通信层，那写入方实际上还是 app。
  - 单独放在 `stores/`、写入口只给 app，和 clash-verge-rev「只有事件总线能写」、GitHub Desktop「只经 Dispatcher 写」是同一类约束。

**类型化请求放在哪，`client.ts` 要不要拆：**
- **两种写法差在哪**：候选结构把类型化请求放在 `ipc/<domain>.ts`，hooks 只编排。原方案写的是「命令归功能的 `api/`」，但实际 `api/` 里放的也是编排——`useMcpServerActions` 调用的仍然是 `client.renameMcpServer`。是名字和措辞让人以为请求定义在功能里。
- **8 个项目全部**把类型化请求放在通信层，按后端领域分或者从合同生成，没有一个放进功能目录。
- **结论：改。**
  - 类型化请求留在通信层，按 Host 命名空间拆成 `services/requests/<domain>.ts`。
  - 功能里的编排层改名为 `features/<x>/hooks.ts`，内容多了就改成 `hooks/` 目录。这和候选结构一致，也和 Insomnia 的 `use-<domain>.ts` 一致。
- **`client.ts` 要拆**。它有 1,976 行、140 个公开方法。按 `commands.ts` 的命名空间算：
  - `tasks` 25、`mcp` 18、`models` 13、`skills` 12、`attachments` 11；
  - `workspaces` 10、`files` 9、`inbox` 8；
  - `updates`、`scheduledTasks`、`host`、`account` 各 6；
  - 其余的较小。
- **拆分理由是 owner，不是行数**：每个命名空间在 Host 一侧有自己的 owner，和合同文档的章节一一对应。
- **拆法**：
  - `BridgeClient` 只保留传输、超时和连接级状态（`attachmentConnection`、请求序号、预览池）。
  - 各领域的请求做成挂在它上面的对象，如 `client.mcp.rename(…)`。功能声明窄端口时写 `Pick<BridgeClient, "mcp">`。
  - 随各功能的 PR 一个领域一个领域地搬，不单独做一次大拆分。

**D6：合同和 fixture 拆到 `contracts/`，通信层从 `bridge/` 改名为 `services/`（12-12 用户定）。** 下面是写死路径的实测数（12-12，基线 `78e677d9`）：

| 改动 | 前端 import 语句 | 测试和工具脚本里的路径串 | `build.zig` | 文档 | Zig 注释 | 做不做 |
|---|---|---|---|---|---|---|
| ① 合同拆到顶层 `contracts/` | 合同文件被导入约 109 次（`contracts.ts` 99、`drafts.ts` 6、`feedback.ts` 3、`settings.ts` 1），另有 `bridge/` 内部的相互导入 | 约 42 处：`decode-contracts.ts` 21、`contracts.ts` 9、`commands.ts` 5、`generated-wire.ts` 3（含 `generate-renderer-wire.mjs:9` 的写入目标）、错误类 3、`feedback.ts` 1 | 0 | `transition-compatibility.md:150,165` 里的 `commands.ts`；`project-structure.md:51` 那一行 | 2 处：`legacy_preferences_import.zig:11`、`legacy_handoff_import.zig:11`（`commands.ts`） | 做，PR B |
| ② fixture 搬到 `contracts/__fixtures__/` | — | 再加 67 处（28 个脚本） | 21 行 `@embedFile` | — | — | 做，PR B（12-12 用户定） |
| ③ 通信层其余部分从 `bridge/` 改名为 `services/` | 约 20 次：`client.ts` 11、`window-chrome.ts` 3、`renderer-errors.ts` 2、`connection.ts` 2、`attachment-receive.ts` 2 | 约 22 处，其中 1 处在每次构建都会跑的 `verify-frontend-build.mjs:44` | 0（`build.zig` 里另外 2 处 `src/bridge/` 是 Zig 一侧，不动） | 3 行：`transition-compatibility.md:150,165` 里的 `client.ts`；`project-structure.md:51`（§11 本来就要重写这一行）。上一版写「约 5 处」，复核后是 3 行 | 1 处：`legacy_handoff_import.zig:12`（`client.ts`） | 做，PR B（12-12 用户定） |

三项都是机械替换，用 `git mv` 保留历史，一个 PR 就能做完。①②③ 都放进同一个机械改名 PR（PR B），合计约 130 处 import、131 处脚本路径（64 + 67）、`build.zig` 21 行、2 份文档、3 行 Zig 注释。做完以后 `frontend/src/` 下不再有 `bridge/` 目录。
- **①有实际收益。**
  - 今天有 107 个文件从 `bridge/` 导入，绝大多数只要合同类型。拆开以后，边界规则可以按目录写：任何层都能导入 `contracts/`；只有 `services/react` 的 hook 能碰 `services/` 的运行时代码。不用再在通信层里一个文件一个文件地列白名单。
  - 这和 Cherry 的做法一致：渲染端对合同只能取类型。
- **③的理由**（12-12 用户定，取代上一版「保留 `bridge/`」的建议）：
  - Zig 的 `src/bridge/` 才是桥本身，名字贴切；前端这一层只是桥一端的客户端，继续叫 bridge 不准确。
  - 合同拆到 `contracts/` 以后，两边要对得上的是合同，不再需要通信层和 Zig 同名。上一版反对改名的理由（跨语言同名）因此不成立了。
  - `ipc` 是 Electron 原语的叫法，我们不用 Electron。`host/` 和 `useHost*` 这些 hook 名重复。
  - `services/` 在 Tauri 项目里最常见：clash-verge-rev 的 `src/services/`（`cmds.ts`、生成的 `bindings.ts`、`mutate.ts`、`query-client.ts`、`bus/`），Jan 的 `web-app/src/services/<domain>/`（22 个领域）。
  - 风险：同类项目里 `services/` 容易变成大杂烩，比如 Cherry 的 `services/` 里有 AI 传输等业务服务。我们的渲染端没有这类杂项，但仍然写成规则：`services/` 只放 Host/SDK 通道相关的代码（§3.1），顶层条目是登记清单（§9 R11）。
- **②也做：fixture 最终路径是 `frontend/src/contracts/__fixtures__/`**（12-12 用户定，取代上一版「留在原处」）。
  - 22 个样本，其中 21 个由 `build.zig` 用 `@embedFile` 嵌入 Zig 测试，28 个脚本共引用 67 次。它们是合同的线上样本，Zig 和前端两边都读，和合同放在一起。
  - 改法是把 `frontend/src/bridge/__fixtures__/` 这个前缀整体换成 `frontend/src/contracts/__fixtures__/`：`build.zig` 21 行，28 个脚本 67 处。`git grep` 复核过，仓库里引用 fixture 路径的只有这两处，没有文档引用。
  - 这样前端不再留一个只装样本的 `bridge/` 目录，R1 的登记表里也就没有 `bridge`。
- **`bridge` 这个词保留在哪**：只在指 Zig 一侧或指 Bridge 这条架构边界时用，比如 `src/bridge/`、`renderer-bridge-contract.md`、「Renderer Bridge 合同」。
  - 类名 `BridgeClient`（13 个文件 26 处）、`BridgeCommandTimeoutError`（4 个文件 18 处）不改：它们指的是「Bridge 边界的客户端」和「Bridge 命令超时」，属于指称边界。
  - 今天 App 里的 `bridgeGenerationRef`、`bridgeReady`、`bridgeUnavailable` 会随迁移消失，由 `useHostSession()` 的字段取代（§4.2）。
- **文中路径的写法**：带行号、作为现状证据引用的路径，用基线上的真实路径（如 `bridge/client.ts:281`），方便核对；说目标结构时一律写 `services/`、`contracts/`。

**要不要套一个 `shared/` 外层目录：**
- 候选结构把共享 UI 放在 `shared/ui`。8 个项目里没有一个在渲染端用 `shared/` 包住共享层。Cherry 的 `src/shared` 意思不同，是跨进程合同。
- UI 套件多数是单独的包（Signal `packages/axo`、Yaak `packages/ui`、Cherry `packages/ui`），或者放在 `components/ui`、`components/base`。
- 套一层要改约 370 处 import：`components/` 249、`i18n/` 103、`platform/` 17。边界规则按目录写，套不套都一样能写。
- **建议不套。** `components/`、`i18n/`、`platform/`、`styles/` 留在顶层，图上标为 shared 旁支。

**D7：候选结构用的 TanStack Query，在我们这里成不成立**（按 §15 的标准逐条看）：
- **前提不同。** 候选结构的读取靠 hooks 加查询缓存，`nativeEvents.ts` 把事件转成缓存刷新。用这种模型的 Insomnia、Spacedrive、Yaak 有一个共同前提：后端推送的是「哪份数据变了」，前端按 key 失效或合并。
- 我们的主读路径是快照。推送来的只是修订号和安全代次，连接层按当前范围去拉整份快照，还要处理块版本、合并、退避和范围绑定的等待（§4.1，`bridge/connection.ts`）。这条管线 TanStack 替代不了。
- **两种接法：**
  - **把快照也放进查询缓存**，比如 key 是 `["snapshot", scope]`，修订号来了就 invalidate：
    - AppConnection 的块版本和视图缓存（`bridge/snapshot/view-cache.ts`）仍然得保留，查询缓存里就会再存一份同样的快照。这才是 §12 担心的「两个事实源」真正出现的情况。
    - 13 步有序接纳也没有地方放。
    - **不成立。**
  - **只把十来种按需读取放进查询缓存**，由 `nativeEvents.ts` 根据快照里的版本号让对应的 key 失效：
    - 这就是 §15 里的 B。`nativeEvents.ts` 等于把 B 里每个读取各写一遍的「版本变 → invalidate」集中到了一处，这一点比 §15 的写法好。
    - 但 §15 第 1、2、11 条的结论不变：key 要带上代次；安全代次变化时要同步 `removeQueries`，这里依赖文档没写的行为；订阅释放还得自写；缓存寿命和 Host 订阅对不上，只能设 `gcTime: 0`。
- **桌面项目里**，用库的都改了默认值、包了一层（2.3 第 8 条），而且没有一个项目有安全代次。Insomnia 遇到登出这种安全变化，是整页重载。我们的合同不允许这样：要立刻清空正文，同时保留阅读位置、展开状态和自定义模型表单的草稿（`renderer-bridge-contract.md:39`）。
- **D7 不改：不引入。** 但采纳候选结构的一点：「版本号 → 重读」的映射集中放在一处（`app/native-events.ts`，或者 `useHostRead` 读的一张版本表），不分散在各个读取里。

### 2.5 次要依据：通用原则（只保留和桌面项目一致的）

| 原则 | 来源（路径 @ 提交） | 桌面项目里的对应 | 取舍 |
|---|---|---|---|
| 按功能分目录 | Redux 风格指南 `docs/style-guide/style-guide.md` @ `ce8d8362`「Structure Files as Feature Folders」；Bulletproof `docs/project-structure.md` @ `9506629e` | Cherry 以 `features/<domain>/` 为目标；GitHub Desktop、Spacedrive 用功能目录。多数项目按技术类型分，但那是现状，不是谁定下的目标 | 采用（D1）。依据是我们自己的根因：没有哪个功能拥有自己的命令，所以全落进了 App（§0） |
| 单向依赖，用 lint 或测试强制 | Bulletproof `apps/react-vite/.eslintrc.cjs`（`import/no-restricted-paths`）；FSD `src/content/docs/docs/reference/layers.mdx` @ `7baf7a83` | Cherry 的四层加 lint 区域；Signal 的 `no-restricted-paths`；clash-verge-rev 的 IPC 边界检查 | 采用，写成表驱动的测试（§9） |
| 功能之间不互相导入，在上层组合 | Bulletproof `app/routes/app/discussions/discussion.tsx` | Cherry 的领域层规定「mutually isolated」，跨领域的事在组合层做 | 采用 |
| 服务端状态和界面状态按来源分开 | TanStack `docs/framework/react/guides/does-this-replace-client-state.md` @ `fa0f5a98`；RTK Query `docs/rtk-query/overview.md` @ `b0ee55c6` | Cherry、Insomnia：状态归主进程，渲染端只做缓存 | 采用这个分类；用什么工具见 D7、§15 |
| 目录结构不必一步到位 | React 旧文档 `content/docs/faq-structure.md` @ `075d4170`「Don't overthink it」 | Cherry 的 `features/` 也还没落地，按文档分阶段迁 | 功能目录内部不强制分子目录 |
| 不用框架的条件 | react.dev `src/content/learn/creating-a-react-app.md` @ `3d9862bc` | 8 个项目没有一个用 Next、Remix 这类框架；Insomnia 用的是 React Router 的 SPA 模式（`ssr: false`） | 一致 |

外壳的官方文档：
- Electron `docs/tutorial/ipc.md` @ `d68d43e1`:96-107：preload 用 `contextBridge.exposeInMainWorld` 暴露一个全局的 `window.electronAPI`。`context-isolation.md`:9：上下文隔离默认开启。
- Tauri `src/content/docs/develop/calling-rust.mdx` @ `9e07c39b`:71：前端用 `import { invoke } from '@tauri-apps/api/core'`；推送是 Rust 端 `emit`、前端 `listen`（`calling-frontend.mdx`）。
- 两者交给渲染端的原始入口，都是无状态的全局函数。我们的对应物 `window.zero` 也是全局的；`BridgeClient` 是它上面带状态的一层，这一层怎么提供见 D2。

## 3. 目标结构（问题 1）

### 3.1 分层与依赖方向

12-12 按 §2 的桌面项目调研和用户给的候选结构改过：合同从 `bridge/` 拆出来单独成层；剩下的通信层改名为 `services/`（D6，用户定）；类型化请求按 Host 命名空间拆进 `services/requests/`；功能里的编排层改叫 `hooks`。

```text
main.tsx
app/                    组合层：provider、外壳、页面装配、跨功能协调、原生事件到动作的映射（native-events.ts）
  ↓ 可导入下面所有层
features/<x>/           功能：界面、编排 hook（hooks.ts，大了改成 hooks/）、局部状态
  ↓ 只能导入下面各层，不得导入 app/ 和其他功能
stores/                 全局 store：Host 快照读模型、导航、命令栏反馈（写入口只给 app）
services/react/         Host 会话的 React 绑定：Context、会话、useHostCommand、useHostRead、进行中登记
services/               Host/SDK 通道（window.zero 唯一适配）：client 核心、requests/<domain>、连接、快照传输（不导入 React）
contracts/              合同：类型、解码、生成的线上格式、命令名和事件名、错误类（纯数据）；__fixtures__/ 放线上样本，Zig 和前端测试共用
── 旁支（shared，供 app 和功能复用）──
components/  components/ai/  components/ui/  i18n/  platform/  styles/
```

主链是 `app → features → stores / services → contracts`，和候选结构的 `app → features → ipc → contracts` 对应：我们多了一层 `stores/`，`ipc` 叫 `services`（理由见 §2.4、D6）。

**`services/` 只放 Host/SDK 通道相关的代码：**
- 放：`client.ts` 核心（传输、超时、连接级状态）、`requests/<domain>.ts`（按 Host 命名空间的类型化请求）、连接（`connection.ts`）、快照传输（`snapshot/`）、预览资源（`file-preview.ts`、`preview-image-pool.ts`、`preview-slots.ts`）、附件接收（`attachment-receive.ts`）、窗口外框（`window-chrome.ts`）、Renderer 错误报告的传输（`renderer-errors.ts`），以及 `react/` 里这些通道的 React 绑定。
- 不放：业务编排（归功能的 `hooks`）、主题和样式（`styles/`）、国际化（`i18n/`）、本地能力（`platform/`）、全局状态（`stores/`）、合同（`contracts/`），也不放任何「不经过 `window.zero` 的服务」。
- 这条由 §9 的 R11 守住：`services/` 的顶层条目是一份登记清单，新增要改清单，审查时看得见。

下层之间的方向：
- `contracts/` 不导入任何其他层，只允许导入 `platform/` 的类型。
- `services/`（不含 `services/react/`）只能导入 `contracts/` 和 `platform/` 的类型。
- `services/react/` 只能导入 `services/`、`contracts/` 和 `react`。
- `stores/` 只能导入 `contracts/`，不导入 `services/` 的运行时代码。
- 旁支：`components/*` 不得导入 `services/`、`stores/`，只能取 `contracts/` 的类型；`i18n/` 只能导入 `contracts/` 的类型和 `platform/`。
- `contracts/__fixtures__/` 只放样本，`frontend/src` 的源代码不得导入它（只有测试脚本和 `build.zig` 读）。

依据：
- **主要依据是桌面项目**（§2.3）：
  - 只有一层能碰原始通道，8 个项目都有这个意图；
  - 类型化请求放在通信层、按后端领域分，8/8；
  - 合同单独成层，用 lint 限制只能取类型，来自 Cherry；
  - 推送 store 放在通信层之外、写入方受限，来自 clash-verge-rev、GitHub Desktop、Signal；
  - 外壳 → 领域 → 共享 → 原语四层，来自 Cherry 的 `renderer.md` §2。
- 次要依据：Bulletproof 的 lint 区域、FSD 的「严格向下」（§2.5）。
- 下层之间的顺序是从我们的数据流推出来的：传输层不能知道界面；组件只收 props，不碰 Host 状态。现有规则（`frontend-boundaries.test.mjs:69-96`）已经是这样，这里只是补全。
- 拆分的理由是 owner 和依赖隔离，不是行数，符合 `AGENTS.md`「模块拆分必须有具体的 owner…不以行数…为理由」：App 是唯一能调 Host 的地方，所以每个功能的命令、进行中状态和错误都落在 App 里，功能离开 App 就没法单独测试。

### 3.2 各目录负责什么、不负责什么

| 目录 | 负责 | 不负责 / 不得 |
|---|---|---|
| `app/` | <ul><li>`provider.tsx`：组装 HostProvider、各 store 的写入方、I18n</li><li>`App.tsx`：外壳、页面切换、覆盖层</li><li>跨功能协调：导航动作的实现、视图范围组合、快照接纳中枢里跨功能的部分、收件箱交接</li><li>组合页：设置页由各功能的 section 拼成（§7）</li></ul> | 不调 Host 命令（只有 `provider.tsx` 管连接生命周期）；不持有某一个功能自己的进行中、错误或对话框状态 |
| `features/<x>/` | <ul><li>该功能的界面</li><li>`hooks.ts`（大了改成 `hooks/`）：编排这个功能的 Host 命令和按需读取，统一经 `useHostCommand`、`useHostRead` 和 `useHostClient`。请求本身定义在 `services/requests/<domain>.ts`，不在功能里</li><li>局部的进行中、错误、对话框、焦点状态</li><li>只有本功能用的派生</li><li>对外的组件、hook 和 slot</li></ul> | 不导入 `app/` 和其他功能；不写快照和导航 store；不直接访问 `window.zero`；`hooks` 以外的文件不拿 client |
| `components/`（根） | 跨功能共享的产品组件：可以带产品语义（文件菜单、附件缩略图、确认提示），数据和动作都从 props 或回调进来 | 不导入 `services/`、`stores/`、features、app；只有一个使用方的组件放回那个功能 |
| `components/ui/` | Foundation UI，不带产品语义（`docs/ui-design.md:1395`） | 不变 |
| `components/ai/` | AI 对话呈现 | 不变（`frontend-boundaries.test.mjs:101` 的规则保留） |
| `stores/`（原 `app-state/`） | <ul><li>`snapshot`：Host 快照读模型、代次、接收时间，加跨功能共用的 selector</li><li>`navigation`：页面、当前任务、新任务草稿、设置目标、搜索是否打开，以及 `NavigationActions` 接口</li><li>`feedback`：命令栏状态，由 `app/command-bar-status.ts` 移来</li></ul> | 写入接口只给 `app/` 用；不放只有一个功能用的派生（跟着功能走）；不放 `.tsx` |
| `contracts/`（新，从 `bridge/` 拆出） | 合同：`contracts.ts`、`decode-contracts.ts`、`generated-wire.ts`、`wire-codec.ts`、`commands.ts`（命令名和事件名）、`drafts.ts`、`feedback.ts`、`settings.ts`、`contract-error.ts`、`metawork-error.ts`，共约 14.2k 行 | 只放纯数据和纯函数；不导入其他层（`platform/` 的类型除外）；生成文件仍由 `generate-renderer-wire.mjs` 写入；`__fixtures__/`（由 `bridge/__fixtures__/` 搬来）只放线上样本，源代码不导入 |
| `services/`（原 `bridge/` 去掉合同后的部分，D6） | Host/SDK 通道，`window.zero` 的唯一适配：`client.ts` 核心（传输、超时、连接级状态）、`requests/<domain>.ts`（按 Host 命名空间拆，随功能 PR 逐个搬出）、连接、快照传输、预览资源、附件接收、窗口外框、Renderer 错误报告的传输 | 只放和 Host/SDK 通道有关的代码，不放业务编排、主题、国际化、本地能力（§3.1）；顶层条目是登记清单（R11）；不导入 React（新规则）、stores、components、i18n、features、app |
| `services/react/`（新） | <ul><li>`HostProvider`：持有 `BridgeClient` 和 `AppConnection` 的生命周期</li><li>`useHostClient`、`useHostSession`：代次、就绪、`viewSyncFailed`、`refresh`、`retry`</li><li>`useHostCommand`、`useHostRead`、`useHostCommandPending`（§5.3、§5.4、§6）</li></ul> | 不导入 stores、components、i18n；命令栏反馈经 `HostProvider` 注入的端口 `{ begin, settle }` 调用，由 app 接到 `stores/feedback`（12-12 改） |
| `i18n/` | 文案目录、格式化、locale 运行时 | 不变。目录按 locale 全局放，不按功能拆：文案键由全局测试校验（`i18n.test.mjs:112` 遍历全部 `.tsx`） |
| `platform/` | Renderer 本地能力：剪贴板、本地偏好、按键 | 不变 |
| `styles/`、`index.css` | 全局 token 与样式 | 不变 |

依据：
- `contracts/`、`services/`、`services/react/` 三行对应候选结构的 `contracts/`、`ipc/`，以及桌面项目里的通信层（§2.2「通信层和命令」）。`services/` 这个名字和 clash-verge-rev、Jan 的通信层同名（§2.4 D6）。
- `stores/` 对应 clash-verge-rev 的 `store/`、GitHub Desktop 的 `lib/stores/`、Signal 的 `ts/state/`（§2.4「快照 store 放在哪一层」）。
- 「写入只给 app」是从我们的数据流推出来的：快照只能由连接写入，否则 Renderer 会自己造出 Host 事实，违反 `architecture.md` §3.1「不能成为 … owner」。导航由 app 写入，是因为导航动作带有跨功能的副作用（§7）。

### 3.3 `app/` 现有文件的去向

| 文件 | 去向 | 理由 |
|---|---|---|
| `App.tsx`、`AppShell.tsx`、`PluginNavigation.tsx`、`RendererErrorBoundary.tsx` | 留下 | 组合层 |
| `host-settings.ts`、`legacy-preferences-import.ts`、`host-drafts.ts`、`legacy-handoff-drafts-import.ts` | **留下** | 它们是按连接运行一次的 provider 级资源。两份 legacy 文件是登记过的过渡代码（`transition-compatibility.md:149,164`），守卫按路径写死，到期就删。`HostSettingsControl` 也和 `useHostSettings` 一起留在 `host-settings.ts`：它带函数，是一个能力的句柄，不是合同，不进 `contracts/`。功能要用 Host 设置时，自己声明需要的窄端口，由 app 从 `useHostSettings` 的结果适配后传入。PR A 的 `FeedbackReports` 就是这样做的，端口是 `AutomaticErrorReportsSetting` |
| `command-bar-status.ts` | `stores/feedback.ts` | 每个功能都要往命令栏报状态。这对应 Bulletproof 的通知 store |
| `connection-status.ts` | 留在 `app/` | `provider.tsx` 用 `connectionStatus` 把连接状态报给命令栏。`connectionFailurePresentation` 被连接失败页和命令栏两处用到，也是 app 层的组合 |
| `product-identity.ts` | `features/account/` | 3 个使用方都在 account |
| `new-task-model-selection.ts`、`task-model-selection.ts` | 模型选项的派生移到 `stores/`（selector，因为定时任务和 app 都用）；只给输入框用的部分进 `features/composer/` | 消掉 features → app 的导入 |
| `edit-custom-model.ts` | `features/models/hooks.ts` | 模型命令的编排 |
| `task-stop-feedback.ts`、`completion-receipt.ts` | `features/composer/`、`features/tasks/` | 停止反馈归提交引擎（§10.19.2 更正，PR 15 已搬）；完成回执归 Run |
| `attachment-removal.ts` | `features/composer/` | 附件 |
| `conversation-files.ts` | 留在 `app/` | 它跨了 tasks 和 composer：把 Run 里引用的文件给到输入框，属于跨功能协调 |
| `document-attention.ts`、`side-panel-interaction.ts` | 留在 `app/` | 窗口级协调（PR 11 更正：`side-panel-interaction.ts` 里关面板后焦点回哪的 `sidePanelFocusReturnTarget` 只有任务面板用，随面板搬到 `features/task-panel/focus-return.ts`；外壳的 Esc 规则留下，见 §10.18） |

### 3.4 `app-state/` 现有文件的去向（按使用方计）

- **留在 `stores/`**：这几个有 2 个以上的使用方。
  - `store.ts` 拆成 `snapshot` 和 `navigation`：`activeTaskId`、`draftOpen`、`draftProjectId` 这三项是导航状态，按 Bulletproof 的分类不该和 Host 快照混在一起。
  - `selectors.ts`
  - `snapshot-value.ts`
  - `task-visibility.ts`
  - `model-setup.ts`（app、models、scheduled-tasks、settings）
  - `account-identity.ts`（account、settings）
  - `run-input.ts`（composer、tasks，还有测试辅助 `product-view-fixture.mjs`）
  - `run-file-references.ts`（app、task-panel、tasks）
  - `workspace-file-links.ts`（app、tasks）
- **跟着功能走**：
  - `history.ts`（只有 app 用，实际是 tasks 的历史分页）→ `features/tasks/`。
  - `pendingScopes.ts` → 并入 `services/react` 的进行中登记。

## 4. 功能怎么拿到 client 和快照（问题 2）

### 4.1 评估「读统一从 store 取，写归各功能」

方向对，但照字面做会出三处问题：

1. **快照是按范围读的，读这件事也有输入。** `AppConnection.setScope` 的范围包括：
   - `taskId`、`beforeRunId`：当前任务和历史游标；
   - `management`：当前管理页；
   - `search*`；
   - `receipts`：输入框提交的回执。

   这些由 App 在 `App.tsx:2655-2692` 拼好（`renderer-bridge-contract.md` §2）。功能「从 store 读」之前，得先有人把它需要的范围声明出去。
   - **做法**：范围在 app 层组合（`app/view-scope.ts`）。它读导航 store，再读两个功能对外提供的输入：tasks 的历史游标、composer 的回执。
   - 依据：这相当于 React Router 的 loader 挂在路由上、在路由层声明（说明里列的来源）。我们没有路由，就把声明放在 app 层。
2. **有不少读取不在快照里。** 以下都是请求/响应式的读取，已经各自有 hook，按 `(generation, securityEpoch, 目标)` 失效：
   - 收件箱会话和任务：`readInboxConversation`、`readInboxTask`
   - Skill 目录：`readSkillScope`
   - 设置：`describeSettings`
   - 草稿：`readDraft`
   - 文件预览：`previewFile`
   - 目录列表：`listWorkspaceDirectory`
   - 过程页：`readRunProcess`
   - 文件改动：`fileChangeDiff`
   - Skill 详情：`skillDetail`
   - 全局指令：`readGlobalInstructions`
   - 附件缩略图

   对应的 hook 有 `useSkillScope`、`useInbox`、`useWorkspaceFileTree`、`useFilePreviewTabs`、`useHostSettings`、`useHostDrafts`。
   - **做法**：请求本身和命令一样，定义在 `services/requests/<domain>.ts`；编排放在功能的 `hooks` 里。代次、安全代次、合并重读、版本驱动重读和释放 Host 订阅这几件共用的事，由共享原语 `useHostRead` 负责（§5.4，12-12 对照时补）。
   - 依据：8 个桌面项目都把类型化请求放在通信层，由功能侧编排（§2.3 第 2 条）。这类数据在 TanStack 里属于「服务端状态」；是否引入 TanStack Query，对照见 §15。
3. **写命令之后要等已提交视图**，就是 `refreshCommittedView`，App 里出现了 20 多处。
   - **做法**：由共享的 `useHostCommand` 按选项处理。
   - 依据：等价于 TanStack 的「mutation 之后 invalidate」，也和 clash-verge-rev 的 `services/mutate.ts` 一样，统一做重新校验。

另外，「从 store 读」要**真的给功能一个 store**。现在快照在 `useReducer` 里，经 props 往下传；`latestSnapshotRef` 在 App 里被读了十几处，用来在 await 之后取最新值。
- **做法**：`stores/snapshot` 做成外部 store。React 里用 `useSyncExternalStore` 加 selector 读，非 React 代码用 `snapshotStore.get()` 读，后者取代 `latestSnapshotRef`。
- 依据：`useSyncExternalStore` 是 React 为外部 store 提供的官方原语。Redux 的 A 级规则是「Only One Redux Store Per App」：我们是一个快照 store，另加两个纯界面的 store。

### 4.2 形态

```ts
// services/react/host.tsx（shared）
type HostSession = {
  generation: string;          // AppConnection 当前代次；"0" 表示没有连接
  securityEpoch: string;       // 当前安全代次，连接层本来就持有（12-12 补，§15）
  ready: boolean;
  viewSyncFailed: boolean;
  unavailable: boolean;        // = viewSyncFailed || !ready，即今天的 bridgeUnavailable
  retrying: boolean;           // 即今天的 connectionBusy
  refresh(): Promise<void>;    // 等下一次已提交视图，即今天的 refreshSnapshot
  retry(options?: { replaceConnection?: boolean }): Promise<void>;
};
function HostProvider(props: { client?: BridgeClient; onSnapshot: …; onGeneration: …; onSecurityInvalidated: …; children }): JSX.Element;
function useHostSession(): HostSession;
function useHostClient(): BridgeClient;   // 只允许 features/*/hooks* 导入（§9）

// stores/snapshot.ts（shared）
function useSnapshot<T>(select: (s: AppSnapshot) => T, equal?: (a: T, b: T) => boolean): T;
const snapshotStore: { get(): AppSnapshot | null; subscribe(…): () => void };  // 只读面
// stores/snapshot-writer.ts：accept / invalidate / reset，只允许 app/ 导入

// features/mcp/hooks.ts
type McpHost = Pick<BridgeClient, "mcp">;  // 窄端口，沿用 InboxClient 的先例；请求定义在 services/requests/mcp.ts
```

**client 走 Context，不走模块单例。这和多数桌面项目不同**（12-12 改写）：
- 8 个项目里，6 个用模块单例或全局对象（GitHub Desktop、Signal、Cherry、Insomnia、clash-verge-rev、Yaak），Jan 放在 zustand 里，只有 Spacedrive 用 Context（§2.2）。Electron 和 Tauri 交给渲染端的原始入口本来就是全局的（`window.electronAPI`、`invoke`）。
- 我们的原始入口 `window.zero` 也是全局的，这一层不变。Context 管的是它上面带状态的 `BridgeClient`，理由是：
  - `BridgeClient` 的状态绑在一次连接上：`attachmentConnection`、`viewCache`、预览池、请求序号。别的项目的单例要么无状态（`invoke` 的薄包装），要么状态在整个进程里只有一份；我们换代就要换一份。
  - 测试在同一个进程里会多次渲染 App（8 个渲染整个 App 的测试套件）。用单例的话，状态会在用例之间串，要另写一条重置路径。
  - 会话状态（代次、就绪、安全代次）本来就是要触发渲染的状态，总得有一个 provider。
- 架构最像我们的 Spacedrive（核心在独立进程、前端经代理连接、有重连）也这样做：在 `apps/tauri/src/App.tsx:99` 创建 `SpacedriveClient`，由 `SpacedriveProvider` 提供（`packages/ts-client/src/hooks/useClient.tsx`）。

**窄端口**：功能的 `hooks` 用 `Pick<BridgeClient, …>` 声明自己用到哪些领域的请求。测试可以只给部分假实现，审查时也能一眼看清这个功能碰了哪些 Host 命令。依据：仓库里现成的先例 `InboxClient`。

### 4.3 改造前后（MCP 的一个命令）

改造前，`App.tsx:7210-7213`，外加 `commitMcpMutation`（`App.tsx:4833-4846`）：

```tsx
onRename={(generation, serverId, displayName) =>
  commitMcpMutation(() => client.renameMcpServer(generation, serverId, displayName))}
```

改造后：

```ts
// features/mcp/hooks.ts
const refreshWhenChanged = (r: McpMutationResult) =>
  "desiredGeneration" in r && r.outcome !== "unchanged";   // 保留今天 commitMcpMutation 的刷新条件
export function useMcpServerActions() {
  const client: McpHost = useHostClient();
  const command = useHostCommand({ exclusive: true, refresh: refreshWhenChanged, refreshOnError: true });
  return {
    pending: command.pending,      // 取代 McpPage 的 serverActionPending，换代自动清
    rename: (g: string, id: string, name: string) => command.run(() => client.mcp.rename(g, id, name)),
    // …其余 16 个，每个一行
  };
}
// McpPage 自己调用 useMcpServerActions()、useSnapshot(selectMcp)、useHostSession().unavailable
// App.tsx 里只剩：<McpPage pluginNavigation={…} query={pluginQuery} onQuery={setPluginQuery} />
```

`McpPage` 的 25 个 props 减到 3 个。`expectedDesiredGeneration` 仍然由页面从快照读出来，作为参数传给命令（§5.1 的第 3 类）。

## 5. 代次判断归谁（问题 3）

### 5.1 现状：两处的「generation」其实是四种东西

| 类 | 是什么 | 在哪里，有多少 | 归属 |
|---|---|---|---|
| 1. 线级代次 | 连接、读取、通知、请求 identity 属于哪一次连接 | `bridge/connection.ts` 全部；`client.ts` 约 12 处 `attachmentConnection.generation`，加上收件箱、草稿、过程页、附件批次的请求 identity（如 `client.ts:281`、`inboxRequest`、`draftRequest`、`:1809`） | **留在通信层（改名后的 `services/`），逻辑不动。** 合同要求「连接层独占 readiness」「旧异步结果不能影响新连接」（`renderer-bridge-contract.md` §2），这是 transport 的职责 |
| 2. 界面操作的续体 | await 之前记下代次，回来时代次变了就不碰界面 | App 里 `bridgeGenerationRef` 的比较一共 25 行，分布在约 17 个位置：`endTaskPendingOperation` 2923、`runExecutionCommand` 3143-3151、`submitRun`、`addAttachments`、`cancelRun`、`setArchived`、`deleteTask`、通知跳转等。另有两块相关逻辑：换代时由一个中枢统一清空进行中状态（`resetFeedbackContext` 1054-1080，加上 1890-1906）；诊断只在安全代次没变时才显示（`settleOperationFeedback` 963-965，有 11 个调用方） | **交给共享 hook `useHostCommand`**，见 §5.2 |
| 3. Host 的 CAS 条件 | `expectedDesiredGeneration`（MCP）、`expectedCatalogGeneration`/`expectedSourceGeneration`（Skill）、自动工作区根目录的 `expectedGeneration`、`workspaceEpoch`、`bindingEpoch` | `client.ts` 45 行；App 21 行，另有 MCP props 回调参数 24 行 | **留在功能里。** 这些是从快照读出来的业务事实，作为命令参数交给 Host 去判，和断线重连无关，也不该叫「代次判断」 |
| 4. 功能内部的「最新一次请求为准」 | `fileChangesGeneration`/`fileChangeRequestGeneration`（31 行）、`deleteDialogRevision`、通知请求序号、`activeTaskIdRef`、`composerDraftScopeRef`、`attachmentAudience`、`useInbox` 的 `detailSequence` | App 及各功能 | **留在各自的功能里。** `useHostCommand` 可以提供一个 `latest` 选项，但不强制 |

另外还有两类按代次的写法：
- 第 5 类：用代次做 key 重挂组件，约 10 处，例如 `TaskContent key` 7350、`TaskList key` 6608、`draftScope` 5867。
- 第 6 类：换代时重置的 effect，约 9 处。

迁移以后，它们都改为读 `useHostSession().generation`，留在各自的功能里。

提交对账（`reconcileSubmissionProjection` 709-933）同时比对代次、安全代次和历史代次，是提交流程自己的逻辑，跟输入框走，用 `snapshotStore.get()` 取代 `latestSnapshotRef`。

### 5.2 为什么第 2 类交给共享 hook，而不是 client，也不是各功能自己写

- **不交给 client**：
  - client 不是 React 代码，也不持有界面状态。
  - 第 2 类有两半：丢掉旧续体、换代时清掉进行中状态。后一半 client 做不了：即使一个命令永远不返回，进行中标记也要清掉。
  - 如果让 client 把旧代次的结果统一变成 reject，每个功能的 `catch` 都得认出这种错误，否则会把它当成失败显示出来。
- **不让各功能自己写**：这两半必须配套，今天的四种写法已经说明手写会走样：
  1. `runExecutionCommand`、Skill 刷新：`finally` 里比较代次，再加上中枢重置。
  2. `workspaceBusy`：`finally` 里无条件清掉（3431、3477）。
  3. 账号：自己的序号加上反馈 epoch（2999-3003）。
  4. 任务操作：`PendingScopes` 加 `endTaskPendingOperation` 的代次检查，再加上中枢重置。

  还有一些命令路径**完全没有按代次过滤**：
  - MCP 的 `commitMcpMutation`（4833）
  - 定时任务的 `commitScheduleMutation`（4821）
  - Skill 的 `commitSkillMutation`（4796）

  断线重连后，旧连接上的命令结果仍会回到页面的局部状态。按合同，旧结果不该影响新连接；但这样做对用户有没有可见影响，我没有实测。见待决项 D9。
- **交给共享 hook**：两半在同一个地方，每个功能接入后自然就对。依据：TanStack 的 mutation 生命周期（`useMutation`、`useIsMutating`），以及 clash-verge-rev 的 `services/mutate.ts` 统一意图入口和 `store-reads.ts` 的修订号。设计要照这些通行的语义来，不照 App 现在的某一种写法来（「共享层从标准设计，不从第一个使用方设计」）。

### 5.3 `useHostCommand` 的合同（形状提议，PR-D 再定细节）

> 12-12 PR D 已定稿：最终合同和与下面提议的差异、理由见 §10.7。下面保留提议原文。

```ts
type HostCommandOptions<T> = {                   // 每个实例一份
  exclusive?: boolean;          // 同一个 key（没给 key 就是本实例）正在进行时直接返回 busy，取代今天的 xxxBusyRef 守卫
  refresh?: boolean | ((result: T) => boolean);  // 成功后等已提交视图
  refreshOnError?: boolean;     // 失败后也刷新（今天 MCP 和定时任务是这样做的）
};
type HostCommandCall<T> = {                      // 每次调用一份（12-12 对照时补）
  key?: HostCommandKey;         // 进入共享登记（§6），如 `task:${id}`；别的功能可以按 key 观察
  feedback?: {                  // 命令栏反馈：hook 负责 begin/settle 成对
    source: string;
    audience: StatusAudience;
    settle(outcome: HostCommandOutcome<T>): ShellStatus | null;
  };
};
type HostCommandOutcome<T> =
  | { kind: "settled"; value: T }
  | { kind: "failed"; error: unknown; securityEpochChanged: boolean } // 安全代次变了就不显示诊断
  | { kind: "stale" }          // 代次变了：调用方不得改动界面状态
  | { kind: "busy" }
  | { kind: "unavailable" };   // session.unavailable
function useHostCommand<T>(options?: HostCommandOptions<T>): {
  run(call: () => Promise<T>, each?: HostCommandCall<T>): Promise<HostCommandOutcome<T>>;
  pending: boolean;            // 本实例在当前代次里有没有在途调用；换代立即为 false（12-12 对照时补）
};
```

不变量：
1. 只在 `generation` 没变的情况下，结果才会以 `settled` 或 `failed` 返回。
2. 进行中状态（本实例的 `pending` 和共享登记）按代次记账，新代次开始时一定是空的，因此 `resetFeedbackContext` 里清进行中的那些行可以删掉。
3. `refresh` 在原代次里等待。如果等待期间换了代，结果是 `stale`。
4. 不做重试，不吞掉 Host 的拒绝。
5. 反馈成对：调用前 begin；`settled`、`failed` 时 settle；`stale` 不 settle（换代中枢已清空反馈上下文）；`busy`、`unavailable` 不 begin。反馈经 `HostProvider` 注入的端口调用，app 把它接到 `stores/feedback`，所以 `services/react` 仍不导入 stores（§3.2）。

### 5.4 `useHostRead` 的合同（12-12 对照时补，形状提议）

> 12-12 PR D 已定稿：最终合同和与下面提议的差异、理由见 §10.7。下面保留提议原文。

按需读取共用的部分。语义照 TanStack `useQuery`（key、不读时 key 为 null、重读、错误原样返回），但不带缓存：结果只活在使用它的组件里。理由见 §15。

```ts
// services/react/use-host-read.ts
type HostFence = { generation: string; securityEpoch: string };
type HostReadOptions<T> = {
  key: string | null;                     // 读取对象的身份；null = 不读
  read(fence: HostFence): Promise<T>;
  version?: string;                       // Host 公布的读取版本（如 composerSkillVersion）；变了就重读，不清当前数据
  release?(fence: HostFence): void;       // key 变、换代、卸载时调用，用上一次读取的 fence；安全代次变化不调用
};
type HostReadState<T> = {
  data: T | null;
  failure: { error: unknown } | null;
  pending: boolean;                       // 当前受众还没有结果
  retry(): void;
};
function useHostRead<T>(options: HostReadOptions<T>): HostReadState<T>;
```

不变量：
1. 结果绑定受众 `(key, generation, securityEpoch)`。渲染时只返回当前受众的结果，所以换代或安全代次一变，旧结果当帧就不显示。
2. 同一受众同一时刻最多一次在途读取；读取期间的触发合并成结束后的一次重读。
3. 不重试；不可读这类正常结果由 `read` 原样返回，只有命令错误进 `failure`。

这就是今天 `useSkillScope` 里那套写法（受众比较、`dirty` 循环、释放订阅）的通用版。

## 6. 「操作中」状态归谁（问题 4）

**默认归功能。** 每个功能用 `useHostCommand` 加局部 `useState` 管自己的进行中、错误和提示，例如：
- MCP 页的提交中状态；
- Skill 刷新的 `skillRefreshRequest`；
- 置顶、改名的反馈；
- 附件的 `attachmentBusy`。

依据：Redux 的「Evaluate Where Each Piece of State Should Live」，局部值留在组件里。

**会挡住别的功能的，用共享登记**（`services/react` 的 `useHostCommandPending(key)`，形态仿 TanStack 的 `useIsMutating({ mutationKey })`：发起方是 owner，其他功能只能观察）：

| key | 发起方（owner） | 今天的状态 | 被谁读 |
|---|---|---|---|
| 连接本身 | `HostProvider` | `bridgeReady`、`viewSyncFailed`、`connectionBusy` | `bridgeUnavailable` 和由它派生的 `appMutationDisabled`、`taskMutationDisabled` 共出现 83 次，几乎每个功能都读。**这不进登记，直接是 `useHostSession()`** |
| `account` | account | `accountBusy`（558） | 模型设置提示和对话框（6031、7510）、设置页（6932）、充值（7420）、自动打开模型设置（2280） |
| `account.cancel` | account | `accountCancelBusy`（619） | 模型设置提示（6033）、设置页（6518、6934） |
| `models.configuration` | models（自定义 Provider、模型目录刷新、重置；今天叫 `runExecutionCommand`） | `executionBusy`（559） | 设置页（6933）、模型设置（2281、6032、7510）、输入框（6048） |
| `workspace.choose` | workspaces（选目录、加项目） | `workspaceBusy`（560） | 输入框 `canSubmit`（2160）、`actionDisabled`（6054） |
| `task:<id>` | 多个功能：任务列表（改名、归档、删除）、模型（`selectModelForTask`）、Run（`compactTask`） | `taskPending`、`taskPendingScopes`（610、664） | 任务列表、设置页的归档区、撤销 |

不进登记的：
- `handoffLocked`：收件箱交接到输入框，由 app 的交接协调层传进输入框（§7）。
- `approvalRequests`：审批功能对外提供 `taskMutationPending`。
- `attachmentBusy`、`reasoningEffortPending`：只在功能内部用。

**key 是一份封闭清单**，写在 `services/react` 里，新增要改这份清单，审查时看得见。这样「会挡住别的功能」的状态有一个显式名单，不会再散成十几个 ref。

## 7. 跨功能的协调（问题 5）

对照 App 里真实的交互（行号是 `App.tsx` 的），按放在 app 层的哪个模块分组：

| 模块 | 交互 |
|---|---|
| **`app/navigation.ts`**：实现 `stores/navigation` 声明的 `NavigationActions`，以 Context 提供给功能 | 搜索结果 → 打开任务（5116-5131）；通知点击 → 打开任务（2388-2458，要关掉设置、模型设置、搜索，并设置 `pendingTaskSelection`）；定时任务 → 打开任务（7292）；Skill「使用」→ 新任务草稿（7089-7117）；工作区移除菜单 → 新任务（6648）；模型设置 → 设置页或定时任务（2319-2363）；`openSettings(target)` 有 6 个入口（3636）；`openAppPage` 用在插件导航、输入框、收件箱和任务内容里（3631）；快捷键 Cmd+K/N（2756-2785） |
| **`app/view-scope.ts`** | 拼 `ViewScope`：导航，加上 tasks 的历史游标，加上 composer 的回执（2655-2692） |
| **`app/provider.tsx`** 里的快照接纳中枢 | `onSnapshot`（2462-2571）同步做了 13 件事，**有顺序依赖**：观察 UI 响应 → 收窄历史 → 清输入历史 → 账号反馈 → 审批观察 → 本地提交 → 对账 → 裁剪历史请求 → 裁剪草稿并释放附件 → 释放会话 → `dispatch` → 待选任务和草稿转移 |
| **`app/handoff.ts`**：收件箱交接 | 收件箱 → 新任务草稿：`startHandoffDraft` → `showHandoffDraft` → `submitRun` 的交接分支 → `finishDraftCreation`（3707-3795、3892-3984）。牵涉 inbox、composer、models（指定模型）、workspaces（草稿目录） |
| **组合（slot 和 props）** | MCP 安装卡片在任务视图里（`renderRunSupplement` 1109-1151）；`TaskWorkspace` 的 `composer` 和 `taskContent` slot；任务面板接收 `TaskContent` 的预览、改动、成果回调（7398、7423、7439、7451）；文件菜单「引用」→ 输入框（5214-5276）；重试或编辑 → 输入框草稿（5277-5386）；Skill 和 MCP 共用插件页的搜索词（`onQuery` 同时设 `skillsQuery` 和 `mcpQuery`，7083、7173，改为 `PluginNavigation` 持有 `pluginQuery`）；完成回执需要「有没有模态框、在不在当前页」（1929-1966） |
| **不需要 app 参与** | 文件拖放 → 输入框（4506-4521）：输入框自己订阅 `client.onFileDrop`，再读导航 store 判断是否在工作台、有没有覆盖层，不用 app 转发 |

每类放法的依据：
- **导航**：没有路由库的两个桌面项目，导航都是全局状态加一组动作：Signal 用 Redux slice `ts/state/ducks/nav.std.ts`，GitHub Desktop 按 `AppStore` 的状态选视图、经 `Dispatcher` 切换。有路由的项目里，`useNavigate` 也是 app 配置、功能使用的共享设施（Bulletproof 同）。我们没有路由，所以接口放在 shared，实现放在 app。实现必须在 app，因为 `openTask` 会动交接、草稿、焦点这些属于多个功能的状态。
- **快照接纳中枢**：第一批 PR 留在 app，不拆。某个功能搬走时，再把属于它的那一步改成 `snapshotStore` 的同步订阅（接纳时、渲染前回调），并在代码里写明它依赖的顺序。这一步不能简单换成功能里的 `useEffect`：那样会挪到渲染之后执行，时序变了。这是从现有实现推出来的风险。
- **组合（slot）**：Cherry 的组合层（`windows/`、`routes/`、顶层 `pages/`）负责跨领域的外壳，领域之间互不导入（`renderer.md` §2）；Bulletproof、FSD 同。
- **设置页本身是一个组合页**：它装着账号、模型、归档（tasks）、关于（account）、全局指令和自动根目录的 section。目前 `features/settings/` 里还放着模型的 UI（`CustomModelsSettings.tsx`、`model-connection.ts`）。目标是：`SettingsPage` 外壳移到 `app/settings/`，各 section 由各自的功能导出。桌面项目里设置也都是组合层的页面：Jan 的 `routes/settings/*`、Spacedrive 的 `Settings/`、GitHub Desktop 的 `ui/preferences/`。

## 8. 命名（问题 6）

命名是可以自由选择的事，这里只给建议和一句理由。

| 目录 | 建议 | 理由 |
|---|---|---|
| `bridge/` | **拆出合同后，其余改名为 `services/`**（12-12 用户定） | <ul><li>Zig 的 `src/bridge/` 才是桥本身；前端这一层只是桥一端的客户端。合同拆到 `contracts/` 以后，两边要对得上的是合同，通信层不必和 Zig 同名</li><li>不叫 `ipc`：那是 Electron 原语的名字。不叫 `host/`：和 `useHost*` 重名。`services/` 在 Tauri 项目里最常见（clash-verge-rev、Jan）</li><li>同类项目的 `services/` 容易变成大杂烩，所以写成规则：只放 Host/SDK 通道相关的代码，顶层条目登记（§3.1、R11）</li><li>实测约 20 处 import、22 处脚本路径（含 `verify-frontend-build.mjs:44`）、2 份文档 3 行、1 行 Zig 注释（§2.4 表中 ③），和拆合同放在同一个 PR（PR B）</li><li>fixture 一起搬到 `contracts/__fixtures__/`（12-12 用户定）：`build.zig` 21 行、脚本 67 处，之后前端不再有 `bridge/` 目录</li></ul> |
| `contracts/` | **新增，从 `bridge/` 拆出** | <ul><li>今天 107 个文件从 `bridge/` 导入，绝大多数只要合同类型。拆开以后，边界能按目录写，不用在通信层里逐个文件列白名单</li><li>对应候选结构的 `contracts/`，以及 Cherry 的 `src/shared/ipc`（渲染端只能取类型）</li><li>实测约 109 处 import、42 处脚本路径、2 份文档（§2.4 表中 ①），放进 PR B</li></ul> |
| `services/requests/` | 新增 | 按 Host 命名空间拆 `client.ts` 的 140 个方法，随各功能 PR 逐个搬出。对应候选结构的 `ipc/<domain>.ts`；8 个桌面项目都把类型化请求放在通信层（§2.3 第 2 条） |
| `services/react/` | 新增 | 放 Host 会话的 React 绑定。和 transport 放在同一个 owner 下，但单独成一个目录，让 `services/` 其余部分保持不导入 React。对应 Spacedrive 的 `ts-client/hooks`、clash-verge-rev 的 `services/mutate.ts` 和 `services/query-client.ts`：都是通信层自带的 React 接口 |
| `app-state/` | **改成 `stores/`** | <ul><li>迁移后它装的是三个全局 store。桌面项目里同类目录叫 `store/`（clash-verge-rev）、`stores/`（Jan、Spacedrive）、`lib/stores/`（GitHub Desktop）、`state/`（Signal）</li><li>`app-` 前缀读起来像 `app/` 层的一部分，但规则恰恰是 features 能导入它、不能导入 `app/`，名字和规则相冲突</li><li>它在 12-11 刚从 `workbench/` 改名，后面的迁移会让 features 对它的导入成倍增加，要改最好现在改</li></ul> |
| `features/<x>/api/` | **改叫 `hooks`**（`hooks.ts`，大了改成 `hooks/`） | 里面放的是编排，不是请求定义。`api` 这个名字让人以为请求定义在功能里。候选结构叫 `hooks.ts`，Insomnia 叫 `ui/hooks/data/use-<domain>.ts` |
| `components/` 根目录 | 不改，补上定义（§3.2） | 对应候选结构的 `shared/ui` |
| `features/*`、`app/`、`i18n/`、`platform/`、`styles/` | 不改；**不套 `shared/` 外层目录** | 8 个项目都没有在渲染端用 `shared/` 包住共享层；套一层要改约 370 处 import，边界规则也不会因此更好写（§2.4） |

## 9. 边界规则（问题 7）

把 `frontend-boundaries.test.mjs` 的依赖方向部分改写成**表驱动**：一张「层 → 允许导入的层」表就是唯一的事实源，检查逻辑写成纯函数 `checkBoundaries(files: Map<path, source>) → violation[]`。真实源码树和合成的违规样例用同一个函数检查。现有 T6 和交接草稿两条规则用的就是合成样例，可以沿用这个写法。导入解析改用 `typescript`：`ts.createSourceFile` 加遍历 import、export 声明和 `import()`，这样注释里的 import 不会被误判，也能分出「只导入类型」（R5 要用）。`ts.preProcessFile` 分不出只导入类型，不够用。`typescript` 已经是 frontend 的依赖，经 npm workspaces 提升，脚本可以直接用（先例：`scripts/window-chrome.test.mjs:8`）。

下表是最终形态（PR B 之后的目录名）。PR A 先用今天的目录名落地其中的 R1–R6、R9、R10，对照见 §10.4。PR A 有四处比下表更严，以 §10.4 为准，PR B 改名时照搬：R1 也拦截目标不是字面量的 `import()`；根文件按组合层处理；R6 也禁止 `.tsx`；R9 不放过合同文件。R11 在 PR B 加；R7、R8 在 PR C 加（那时才有 `useHostClient` 和 store 写入口），其中 R7 在迁移期间豁免 R10 上限表里的 `app/` 文件，迁完删掉豁免和 R10。

| # | 规则 | 违规样例（每条至少一个，断言 checker 会报出来） |
|---|---|---|
| R1 | `src/` 顶层只能有已登记的条目：`app`、`features`、`components`、`stores`、`services`、`contracts`、`i18n`、`platform`、`styles`、`main.tsx`、`bootstrap.ts`、`index.css`、`*.d.ts`。**修掉「改名后规则静默失效」的问题** | 合成树里多一个 `app-state/`、`bridge/` 或 `lib/` |
| R2 | `features/*` 不得导入 `app/` | `features/x/A.tsx` 导入 `../../app/host-settings.ts` |
| R3 | `features/x` 不得导入 `features/y`（已有，补样例） | `features/mcp/A.tsx` 导入 `../skills/B.ts` |
| R4 | 下层和旁支（`stores/`、`services/**`、`contracts/`、`components/**`、`i18n/`、`platform/`）不得导入 `features/` 和 `app/`（对应 Cherry 的共享区域、Bulletproof 的共享区域） | `stores/s.ts` 导入 `../features/x/y.ts` |
| R5 | 下层之间的顺序按 §3.1；`contracts/` 不导入任何其他层；`components/**` 只能取 `contracts/` 的类型（仿 Cherry 的 `allowTypeImports`） | `services/client.ts` 导入 `../stores/…`；`contracts/x.ts` 导入 `../services/…`；`components/FileMenu.tsx` 值导入 `../contracts/…` |
| R6 | `services/`（不含 `services/react/`）不得导入 `react`；`stores/` 不得有 `.tsx` | `services/x.ts` 含 `from "react"` |
| R7 | **Host 访问点**：`useHostClient` 和 `services/client.ts` 的值导入，只允许出现在 `features/*/hooks.ts`、`features/*/hooks/**` 和 `app/provider.tsx`。`services/react/**` 自己是实现，不受此限。R10 上限表里的 `app/` 文件也是登记过的访问点（12-14 定为最终形态，PR 15 改）：`App.tsx` 管外壳自己的 Host 访问，其余是 provider 级资源和登记过的过渡导入 | `features/mcp/McpPage.tsx` 导入 `useHostClient`；`app/App.tsx` 出现 `client.renameMcpServer` |
| R8 | 快照和导航 store 的写入口（`stores/*-writer.ts`）只允许 `app/` 导入 | `features/x/y.ts` 导入 `../../stores/snapshot-writer.ts` |
| R9 | `window.zero` 只能出现在 `services/`（已有，改路径） | 沿用 |
| R10 | **`app/` 的 client 成员上限**：`app/` 下每个文件里不同的 `client.<member>` 数（按语法树数）不得超过表中的上限，表外的 `app/` 文件上限是 0。真实源码树上每个上限必须等于当前值，所以删掉调用的 PR 要同时调低上限。迁移期间它是棘轮；PR 15 之后是最终规则（12-14 主会话定，§10.19.6）：`App.tsx` 6 个（原生事件、通知文案、外链、文件菜单），`host-settings.ts` 2 个，两份 legacy 导入到期删文件时去掉各自那一项 | 上限设为 N-1 时，checker 报错 |
| R11 | **`services/` 只放 Host/SDK 通道**：顶层条目是登记清单——`client.ts`、`requests/`、`react/`、`connection.ts`、`snapshot/`、`file-preview.ts`、`preview-image-pool.ts`、`preview-slots.ts`、`attachment-receive.ts`、`window-chrome.ts`、`renderer-errors.ts`。新增条目要改清单并写明它走哪条 `window.zero` 通道（12-12 新增） | 合成树里多一个 `services/theme.ts` 或 `services/format-date.ts` |
| R12 | **Native SDK 包只进 `services/`**：`@native-sdk/cli` 只允许 `services/` 导入，类型导入也算；根目录的 `native-sdk.d.ts` 引入 `window.zero` 的全局类型，是唯一的例外（12-12 用户定，PR B 加） | `features/x/y.ts` 里 `import type { NativeSdkJson } from "@native-sdk/cli"` |

**防止 App.tsx 再长大**：
- 根因是只有 App 能调 Host。所以主规则是 R7：新功能想调 Host 只能写在 `features/x/hooks`。`app/` 里只有 R10 表里的文件能碰 client，各有上限；迁完以后 `App.tsx` 只剩外壳自己的 6 个成员（PR 15 更正：原来写的是迁完后 `app/` 除 `provider.tsx` 外都拿不到 client）。
- 迁移期间 R10 是棘轮，保证只减不增；迁完以后它管住上限，表外的 `app/` 文件一个也不能碰。
- **不设行数上限**：`AGENTS.md` 明确「不以行数为理由」拆分，行数门槛也拦不住「换个地方再长大」。
- 另有两条可选的辅助规则，列在待决 D10：
  - `app/` 不得持有某个功能的 `useState`（难以机械判断，不建议）；
  - 组件 props 数量上限（不建议）。

## 10. 迁移计划（问题 8）

### 10.1 顺序

前提：审批第 2 步合并以后才开工（它会改 `ApprovalPanel.tsx`、两份 i18n、`contracts.ts`、`decode-contracts.ts`）。每个 PR 从最新的 main 开出，一个 PR 只搬一个功能。表里的行数取自对 App.tsx 的逐段清点，是去掉新增接线以后的估计值。

| PR | 内容 | 为什么排在这里 | App.tsx 预计减少 |
|---|---|---|---|
| A | 边界守卫改成表驱动，用今天的目录名落地 R1–R6、R9、R10，每条带合成违规样例；清掉今天 5 处 features → app 导入（`product-identity.ts` 搬到 account；`FeedbackReports` 改收自己声明的窄端口 `AutomaticErrorReportsSetting`，由 App 从 `useHostSettings` 适配后传入，`HostSettingsControl` 不搬；`new-task-model-selection.ts` 搬到 `app-state/`）。不改行为。**实施说明见 §10.4** | 改名之前必须先有 R1，否则改名会让规则静默失效 | 约 0（新增 12 行、删 3 行：2 行 import 路径，其余是端口适配） |
| B | **12-12 做了合同、fixture 和 `services/` 三件，实施记录见 §10.5；`app-state/` → `stores/` 挪到 PR C 做了（§10.6）。** 机械改名，用 `git mv`：`app-state/` → `stores/`（D5）；合同文件从 `bridge/` 拆到 `contracts/`，其余通信层从 `bridge/` 改名为 `services/`（D6，12-12 用户定）；fixture 从 `bridge/__fixtures__/` 搬到 `contracts/__fixtures__/`（12-12 用户定），做完前端不再有 `bridge/` 目录。同时加上 R11，把 R1、R4–R7、R9 的层名换成 `services`。不改任何逻辑。`bridge/feedback.ts` 里的 `feedbackStageBytes` 和 `utf8Parts` 是传输用的分块，不是合同，PR B 拆分时要留在 `services/` | 放在搬逻辑之前，后面的 PR 直接落在最终路径上。`stores/` 影响 9 个直接引用的测试、经 `test-support` 间接引用的 18 个测试，以及 `probe-product-state.mjs`。`contracts/`、fixture 和 `services/` 合计约 130 处 import、131 处脚本路径（含每次构建都跑的 `verify-frontend-build.mjs:44` 和 `generate-renderer-wire.mjs:9` 的写入目标）、`build.zig` 21 行、2 份文档、3 行 Zig 注释（§2.4 表中 ①②③） | 0 |
| C | **12-12 已做，实施记录见 §10.6。** `services/react` 的 `HostProvider`、`useHostSession`、`useHostClient`；`stores/snapshot` 外部 store 加写入口；`app/provider.tsx`。连接 effect、`refreshSnapshot`、`retryViewSynchronization`、`latestSnapshotRef` 都移出 App。快照接纳中枢暂时留在 app。加 R7（迁移期间豁免 R10 上限表里的 `app/` 文件）和 R8 | 清点显示，每个功能组都依赖连接、代次、`latestSnapshotRef` 和 `bridgeUnavailable` | −300 ~ −350（实际 −72：接纳中枢留在 App.tsx，见 §10.6） |
| D | **12-12 已做，实施记录见 §10.7。** `useHostCommand`、`useHostRead` 加共享登记，各带单元测试（§5.3、§5.4）；`stores/feedback`（由 `command-bar-status.ts` 移来，带上状态和 `begin`/`settle`）；`stores/navigation` 加上 `NavigationActions` 的 Context，实现暂时仍在 App 里 | 每个功能组都调 `beginOperationFeedback`/`settleOperationFeedback`（17 处）。导航接口先定下来，后面的功能就不用先接 props 再改一遍 | −250 ~ −300（实际 −38：本 PR 不搬调用点，见 §10.7） |
| 1 | **12-12 已做，实施记录见 §10.8。** 定时任务 | 最小：6 个命令，没有自己的状态，对外只有 `openTask`。用它验证 C 和 D 好不好用 | −60（实际 −62） |
| 2 | **12-13 已做，实施记录见 §10.9。** MCP | 17 个命令，内部耦合低（实际是 18 个调用点、三种刷新规则，见 §10.9）。从别处进来的只有任务视图里的安装卡片（slot 留在 app）和插件页共用的搜索词 | −200（实际 −184） |
| 3 | **12-13 已做，实施记录见 §10.10。** Skill（管理页） | 管理页约 165 行。输入框里的 Skill 目录由 app 调 skills 的公开 hook 再传给输入框，等输入框那个 PR 再动 | −170 ~ −200（实际 −125：「使用 Skill」的跨功能回调和目录刷新的状态仍由 app 持有，见 §10.10） |
| 4 | **12-13 已做，实施记录见 §10.11。** 账号加更新 | 账号操作的进行中状态改成登记 key `account` 和 `account.cancel`，模型和设置页改为观察这两个 key | −340 ~ −370（实际 −284：账号反馈的显示和设置页的接线仍在 App，见 §10.11） |
| 5 | **12-13 已做，实施记录见 §10.12。** 模型 | 依赖 PR 4 的 key。包括模型设置对话框和自动打开、自定义 Provider、推理强度。输入框里的模型 props 先留着 | −450 ~ −580（实际 −277：设置页里模型那一节的接线、输入框的模型 props、Task 的模型选择和 `runModelSetupAction` 的跨功能分派仍在 App，见 §10.12） |
| 6 | **12-13 已做，实施记录见 §10.13。** 设置（改成组合页） | `SettingsPage` 外壳移到 `app/settings/`，各 section 由各自的功能导出。还有全局指令和自动根目录。依赖 PR 4、5 | −250（`SettingsPage` 的 JSX 约 190 行离开 App.tsx，但仍留在 app 层；实际 −139：到 `d4ad0f4c` 这个元素只剩 138 行，归档的任务列表状态、T4 那一行、账号和模型命令的实例仍由 App 传，见 §10.13） |
| 7 | **12-13 已做，实施记录见 §10.14。** 审批 | 必须在审批第 2 步之后。约 115 行 | −115（实际 −125：回答权限请求也属于审批，一起搬了；换代时清空请求那一步仍由中枢调用，见 §10.14） |
| 8 | **12-13 已做，实施记录见 §10.15。** 工作区和项目 | 登记 key `workspace.choose`。草稿目录选择约 180 行和输入框耦合，先留着。文件树放到任务面板那个 PR | −200 ~ −250（实际 −142：草稿目录选择、输入框的目录刷新仍在 App，见 §10.15） |
| 9 | **12-14 已做，实施记录见 §10.16。** 导航、搜索、通知、快捷键、完成回执 | 把 `NavigationActions` 的实现从 App.tsx 移到 `app/navigation.ts`，`GlobalSearch` 的状态归 search | −350 ~ −450（实际 −343：client 原生事件的订阅、新任务草稿的准备、接纳中枢里打开待选 Task 那一步仍在 App，见 §10.16） |
| 10 | **12-14 已做，实施记录见 §10.17。** 任务列表 | 改名、归档、删除的对话框；历史恢复提示；登记 key `task:<id>` | −700 ~ −780（实际 −635：`<TaskList>` 的 JSX（项目标题和加项目是 workspaces 的 slot）、`selectModelForTask` 和 `compactTask`（只换了忙闲）仍在 App，见 §10.17） |
| 11 | **12-14 已做，实施记录见 §10.18。** 任务面板（含工作区文件树） | 预览、改动 diff、成果，第 4 类局部序号随之迁走 | −650 ~ −700（实际 −759：渲染时的派生和 `<TaskPanel>` 的 JSX 随组装组件搬了；`TaskContent` 的面板入口、成果列表的 slot、「需要你处理」的定位按钮仍在 App，见 §10.18。请求在 `metawork.files`、`metawork.outputs`，搬进 `services/requests/files.ts`、`outputs.ts`） |
| 12 | **12-14 已做，形状提议见 §10.19。** 形状提议（只写文档） | 输入框、提交引擎、Run、收件箱交接四者的边界。清点显示：`submitRun`、`localSubmissions`、对账、`cancelRun` 被输入框和 Run 共用；`ComposerFooter` 有 70 个 props；交接要经过 4 个功能。先定 owner 再搬。结论：两个 owner，Run 归 tasks，其余三块归 composer | 0 |
| 13 | **12-14 已做，实施记录见 §10.20。** Run 和任务内容 → `features/tasks` | §10.19 | −450（实际 −437：4,576 → 4,139） |
| 14 | **12-15 已做，实施记录见 §10.21。** 输入框 → `features/composer` | §10.19；13–15 按 PR 12 的结论改了顺序（原为收件箱交接 → Run 和任务内容 → 输入框和提交），共 3 个 PR | −1,400（实际 −1,257：4,139 → 2,882） |
| 15 | **12-15 已做，实施记录见 §10.22。** 提交、停止和收件箱交接 → `features/composer` | 交接归 composer，所以放在提交引擎那一步 | −1,050（实际 −1,285：2,882 → 1,597，合入 Office PR 1 后 1,610；§10.19 重估；13–15 原估 −420 / −1,000 / −1,300） |

合计约 −6,200 ~ −6,900 行，另有新增的接线和组合。App.tsx 最后预计在 1k–1.5k 行。剩下的是：provider 组装、外壳的 slot 组装、页面切换、覆盖层、视图范围，以及快照接纳中枢里跨功能的部分。

### 10.2 每个 PR 怎么证明行为不变

1. **搬家 PR 不改行为测试的断言。** 用户可见行为的断言一条都不能改。断言如果要改，只允许一种情况：§5.2 的代次语义差异（D9），而且要在 PR 正文里逐条列出，每条配一个新测试。
   - 测试里的接线可以改（12-12 定，功能迁移 1 之后放宽，原来只许改 import 路径）：props 怎么提供、harness 怎么搭，以及 import 路径。每处接线改动都在 PR 正文里列出。
   - 测试调用或打桩的请求方法名，可以随 D13 改成 `services/requests/` 里的新名字（12-12 定）。这是机械改名，不算改断言，也在 PR 正文里列出；不为它单独开 PR。
2. **每个 PR 都跑渲染整个 App 的 8 个套件**（§1）。它们经 Vite SSR 渲染整个 App，搭配假的 `window.zero`，覆盖面最大；再加上该功能自己的套件，以及引用被移动模块的测试（「定向测试要带上使用方」）。
3. `npm run check`（wire 检查加 `tsc --noEmit`）和改写后的边界测试，包括棘轮。
4. 审查清单：不改 i18n 文案、CSS、DOM 结构和快照 fixture。用 `git diff --stat` 确认这几类文件没有出现在改动里。
5. **Node 直接加载的约束**：A 类测试靠 Node 原生剥类型直接 import `.ts`，所以：
   - 被它们引用的纯逻辑必须留在 `.ts` 文件里；
   - 只用可擦除的语法，不用 `enum`、`namespace`、参数属性；
   - import 带 `.ts` 扩展名。
   - 新的 `features/x/hooks.ts` 可以导入 `react`，Node 能解析。
6. 不在用户的桌面上跑会弹窗口的验收，遵守既有约定。

### 10.3 对 `scripts/*.test.mjs` 的影响

**源码文本断言（D 类），要在搬走对应代码的那个 PR 里，改成指向新文件，或者换成行为测试**：

| 用例 | 断言的内容 | 在哪个 PR 处理 |
|---|---|---|
| `frontend-boundaries:177` | `canCreateTask` 表达式、`!newTaskDraftActive \|\| taskIdentityPending \|\| canCreateTask` | 14（已做：三条改读 `features/composer/hooks/composer.ts`，见 §10.21） |
| `frontend-boundaries:216` | `appMutationDisabled = bridgeUnavailable`、`actionDisabled=…workspaceBusy`、`<TaskList…tasks=`、`<ConfirmationNotice…task-persistence-error` | C（第一个断言）、8、10（8 已做：用例现在在 `:957`，`actionDisabled` 那条删掉，改成 `workspaces-host` 的行为测试「a Task history persistence failure holds neither the draft's directory nor its sending; the session does」；`workspace.choose` 挡住目录选择器由同一文件的选目录、加项目用例覆盖，见 §10.15。10 已做：用例在 `:959`，`<ConfirmationNotice…` 改读 `features/tasks/TaskHistoryRecovery.tsx`，另断言 App 在 `<TaskList` 之前挂 `<TaskHistoryRecovery`；其余几条读的还是 App，照样成立，见 §10.17） |
| `frontend-boundaries:248` | 历史持久化降级时的提示 | 10（已做：用例删掉，换成 `task-list-host` 的行为测试「a damaged Task history offers recovery … a degraded one offers nothing」，见 §10.17） |
| `frontend-boundaries:256` | `setDraftWorkspaceById…kind: "explicit"`、`onSelectTask={(id) => { openTask(id)` | 8、10（8 没动：用例现在在 `:995`，`setDraftWorkspaceById` 是草稿目录选择，按说明留在 App，归输入框那个 PR（15），断言照样成立，见 §10.15。10 也没动：`<TaskList>` 的 JSX 留在 App，`onSelectTask` 照样是 `navigation.openTask(id)`，见 §10.17。14 已做：`setDraftWorkspaceById` 改读 `features/composer/hooks/composer.ts`，「没有 `client.selectWorkspace`」对 App 和它都断言；`onSelectTask` 仍读 App，见 §10.21） |
| `frontend-boundaries:267` | `composerWorkspaceId`、`selectedTaskSummary` | 14（已做：改读 `features/composer/hooks/drafts.ts`，另断言它不读导航的工作区；读 App 的几条照样成立，见 §10.21） |
| `frontend-boundaries:287` | `settingsOpen` 的 `useState`、`settingsRestoreFocus`、`overlay={ settingsOpen ?` | D（导航 store）、6、9（D 不用改；6 已做：用例现在在 `:1030`，读外壳的几条随外壳改读 `app/settings/SettingsPage.tsx`，读 App 的四条守的是导航状态，PR 6 不搬，照样成立，随导航的实现搬到 `app/navigation.ts` 时在 PR 9 改，见 §10.13；9 已做：读 App 的四条换成 `navigation-host` 的行为测试，见 §10.16） |
| `frontend-boundaries:586` | `BridgeCommandTimeoutError…await refreshSnapshot()`、`async function cancelAccountOperation()` | 4（已做：取消的两条改成 `account-host` 的行为测试「an operation holds `account` and a cancellation `account.cancel`, one of each at a time」；超时那条守的是 App 里的 `reconcileCommandTimeout`，不是账号，留在 App，见 §10.11） |
| `account-panel:607`、`:619` | `runExecutionCommand(() => client.createCustomProvider`；`openSettings` 里不调 `refreshAccountCatalog` | 5、4（`:619` 已做：改成 `feedback-interaction` 的行为测试「opening Account settings sends no account command」；`:607` 的第一条随 `runAccountCommand` 改读 `features/account/hooks.ts`，见 §10.11。第二条 PR 5 已做：改成 `models-host` 的行为测试「a configuration command holds models.configuration, not account, and one runs at a time」；第一条的正则随 D13 改为 `client\.models\.`，见 §10.12） |
| `new-task-model-selection:270` | `modelEditable={ newTaskDraftActive ? newTaskModelState.editable`、`setNewTaskRequestedModel(option.modelRef)` | 14（PR 5 没动输入框的模型 props，断言照样成立，见 §10.12。14 已做：改读 `features/composer/TaskComposer.tsx`，见 §10.21） |
| `architecture-boundaries`「Product Models owns custom providers independently of Account」 | `client.ts` 里有 `apiKey: string`（12-13 PR 5 时发现，原表漏了） | 5（已做：自定义 Provider 的请求搬进 `services/requests/models.ts`，改读那个文件，见 §10.12） |
| `scheduled-tasks:1301` | `primary-navigation` 的路由元组；`<McpPage…management={snapshot.mcp}` | 2（MCP 不再从 props 拿 management；已做，改读 `McpManagement.tsx`，见 §10.9）、9（9 没动：主导航的 JSX 仍是 App 交给外壳的 `navigation` slot，路由元组照样成立，见 §10.16） |
| `skills-center:302` | `managementSkills.view?.management`、`commitSkillMutation` | 3（已做：改读 `features/skills/SkillsManagement.tsx`，另断言 App 的 Skill 路由挂的是 `<SkillsManagement`；`commitSkillMutation` 的刷新规则改成 `skills-host` 的行为测试，见 §10.10） |
| `task-completion-receipt:71` | `setCompletionAcknowledgementFailure(key)`、`task: newTaskDraftActive ? null : activeTask` | 9（已做：换成 `navigation-host` 的行为测试，见 §10.16） |

其他影响：

**按路径加载被移动模块的测试（A 类和 B 类）**：只改路径。
- `app-connection`（connection-status）
- `app-navigation`、`feedback-coordination`、`skills-center`（command-bar-status）
- `edit-custom-model`、`new-task-model-selection`、`task-model-selection`、`output-edit`（conversation-files）
- `task-completion-receipt`、`task-stop-feedback`、`attachment-removal`、`host-settings`

**PR 7（审批）**：上表没有标给它的源码文本断言，核对过也没有读审批代码的源码断言。只改了 2 处调用名（D13）：`task-approval-mode` 改调 `client.tasks.setApprovalMode`，`task-panel` 改在 `TaskRequests.prototype` 上打桩 `setApprovalMode`（§10.14）。

**PR 8（工作区和项目）**：上表标给它的两条，`:216` 的 `actionDisabled` 改成行为测试，`:256` 的 `setDraftWorkspaceById` 随草稿目录选择留在 App（见上表）。另外核对过，其他源码断言没有读工作区命令的。调用名（D13）改了 6 个测试文件，清单在 §10.15。

**PR 9（导航）**：上表标给它的三条：`:1030` 读 App 的四条和 `task-completion-receipt:71` 换成 `navigation-host` 的行为测试，`scheduled-tasks:1301` 的主导航没动。另外 `frontend-boundaries`「draft Workspace selection stays local until Task creation」的两条随调用点改：任务列表的选中改成 `navigation.openTask(id)`，搜索结果打开 Task 改读 `features/search/useGlobalSearch.ts`。按路径加载的 `task-completion-receipt` 改从 `features/tasks/` 加载纯逻辑。调用名（D13）只有 `bridge-client` 2 处。清单在 §10.16。

**PR 10（任务列表）**：上表标给它的三条：`:216`（现在 `:959`）里 `<ConfirmationNotice…` 改读 `features/tasks/TaskHistoryRecovery.tsx`，`:248`（现在 `:987`）换成 `task-list-host` 的行为测试，`:256`（现在 `:995`）没动。另外 §13 第九条建议的「timed-out mutations resync from Host state without automatic replay」读 App 的那条正则删掉，换成行为测试（`task-list-host` 的删除、恢复超时，`task-archive-visibility` 已有的改名、归档、移到项目、置顶超时）。调用名（D13）：`bridge-client` 3 处，`task-archive-visibility` 的夹具键 3 个和打桩 6 处。清单在 §10.17。

**PR 14（输入框）**：上表标给它的四条都改了读的文件（见上表）。按路径加载的 `attachment-removal`、`task-model-selection` 改从 `features/composer/` 加载。调用名（D13）改了 7 个测试文件，清单在 §10.21。

**写死路径的地方**：
- `text-context-menu.test.mjs:23` 按 `/src/app/App.tsx` 打桩，`renderer-errors.test.mjs:34` 按 `/src/main.tsx` 打桩。所以 `main.tsx` 要一直从 `./app/App.tsx` 导入。
- `architecture-boundaries.test.mjs:816` 写死了 `product-identity.ts`（PR A）。
- `scheduled-tasks.test.mjs:1317` 写死了 `PluginNavigation.tsx`。

**PR B 改名的影响**：`test-support/product-view-fixture.mjs:4` 和 `probe-product-state.mjs:10` 引用了 `app-state`，`frontend-boundaries` 的层名也要改。

**PR B 拆合同、搬 fixture、改 `services/` 的影响**（§2.4 表中 ①②③）：
- `scripts/verify-frontend-build.mjs:44` 改为导入 `services/renderer-errors.ts`；`scripts/generate-renderer-wire.mjs:9` 的写入目标改为 `contracts/generated-wire.ts`。
- 测试和工具脚本里约 131 处路径串（合同和通信层 64 处，fixture 67 处），都是前缀替换。
- `build.zig` 21 行 `@embedFile`：`frontend/src/bridge/__fixtures__/` 换成 `frontend/src/contracts/__fixtures__/`。另外 2 处 `src/bridge/`（`snapshot_contract.zig`、`renderer_errors.zig`）是 Zig 一侧，不动。改完要跑一次 Zig 构建，确认嵌入路径都找得到。
- Zig 注释 3 行（`legacy_preferences_import.zig:11`、`legacy_handoff_import.zig:11-12`）里的前端路径要跟着改，`src/bridge/commands.zig` 等 Zig 路径不动。

### 10.4 PR A 实施说明（可以直接交给新会话）

**目标**：把依赖方向的守卫改成表驱动、能发现未登记的顶层目录，再清掉今天 5 处 features → app 导入。这样 PR B 改目录名时，规则不会静默失效。**不改运行时行为，不搬 App.tsx 里的逻辑。**

**前提**：从最新 main 开分支；审批第 2 步已经合并（D12）。下面的数字是基线 `78e677d9` 上的实测，开工时重新量一遍；数字变了以开工时为准。

**一、改写守卫**

- 改 `scripts/frontend-boundaries.test.mjs` 第 37–99 行那个用例（"Renderer modules preserve the approved dependency direction"）。同文件里其他用例不动：AI UI、T6、交接草稿，以及 §10.3 列出的源码文本断言。
- 新写纯函数 `checkBoundaries(files)`：输入 `Map<相对 frontend/src 的路径, 源码>`，输出违规列表，每条带文件、导入目标和规则号。真实源码树和合成违规样例都用这个函数检查。可以放在测试文件里，也可以放到 `scripts/test-support/frontend-boundaries.mjs`。
- 导入解析用 `typescript`：用 `ts.createSourceFile` 遍历 import、export 声明、`import()` 调用和 `import("…")` 类型引用，并记下是不是只导入类型（`import type`、`export type`、全部说明符都带 `type`）。
- 指向 `frontend/src` 以外的导入（`assets/brand/*`）和非 TS 文件（`.css`、图片）不按层检查。
- 层表先用今天的目录名，PR B 再整体换名。合同文件是今天 `bridge/` 里的 10 个：`contracts.ts`、`decode-contracts.ts`、`generated-wire.ts`、`wire-codec.ts`、`commands.ts`、`drafts.ts`、`feedback.ts`、`settings.ts`、`contract-error.ts`、`metawork-error.ts`。PR A 把它们当作 `bridge/` 里的一个子层，PR B 再把它们搬进 `contracts/`。

| 层（今天的名字） | 可以导入 | 今天的实测 |
|---|---|---|
| 根文件 `main.tsx`、`bootstrap.ts`、根目录的 `*.d.ts` | 任何层 | 导入 app、bridge、i18n |
| `app/` | 任何层 | — |
| `features/<x>/` | 本功能、`app-state/`、`bridge/`、`components/`、`i18n/`、`platform/`；不得导入 `app/` 和其他功能 | 5 处导入 `app/`，由下面第二部分清掉 |
| `app-state/` | 只有合同文件；不得导入 React，不得有 `.tsx` | 9 处，全是 `contracts.ts` |
| `bridge/` 的合同文件 | 只有其他合同文件和 `platform/` 的类型；不得导入 React，不得有 `.tsx` | 符合：`settings.ts` 只从 `platform/` 取 `Locale` 类型 |
| `bridge/` 的其余文件 | `bridge/` 和 `platform/` 的类型；不得导入 React，不得有 `.tsx` | 符合 |
| `components/`（含 `ai/`、`ui/`） | `components/`、`i18n/`、`platform/`；不得导入 `bridge/`、`app-state/`、features、app | 符合；`components/ai/` 只能经 `../ui/*` 的现有规则保留 |
| `i18n/` | `i18n/`、`platform/`；合同文件只能取类型 | 3 处，全是只取类型 |
| `platform/` | 只有 `platform/` | 符合 |
| `styles/` | 只有 `styles/` | 符合：今天只有 CSS |

- 规则和合成违规样例。每条至少一个样例，断言 checker 报出对应的规则号：
  - **R1** 顶层条目登记：`app`、`app-state`、`bridge`、`components`、`features`、`i18n`、`platform`、`styles`、`main.tsx`、`bootstrap.ts`、`index.css`、`*.d.ts`。层表里查不到的层也算违规，不能静默放过。`import()` 的目标不是字面量时也报 R1，因为没法判断它进了哪一层。样例：`lib/x.ts`；`features/x/a.ts` 含 `import(name)`。
  - **R2** `features/` 不得导入 `app/`。根文件按组合层处理：features 导入根文件也算 R2，下层和旁支导入根文件算 R4。样例：`features/x/A.tsx` 导入 `../../app/host-settings.ts`；`features/x/a.ts` 动态导入 `../../main.tsx`。
  - **R3** 功能之间不互相导入。样例：`features/mcp/A.tsx` 导入 `../skills/B.ts`。
  - **R4** `app-state/`、`bridge/`、`components/`、`i18n/`、`platform/` 不得导入 features 和 app。样例：`app-state/s.ts` 导入 `../features/x/y.ts`；`i18n/x.ts` 导入 `../app/App.tsx`。
  - **R5** 下层之间的顺序按上表。样例：
    - `bridge/client.ts` 导入 `../app-state/store.ts`；
    - `bridge/contracts.ts` 导入 `./client.ts`（合同文件导入了非合同文件）；
    - `app-state/x.ts` 导入 `../bridge/client.ts`；
    - `components/FileMenu.tsx` 导入 `../bridge/contracts.ts`；
    - `i18n/x.ts` 值导入 `../bridge/contracts.ts`。
  - **R6** `bridge/` 不得导入 `react`（新）；`app-state/` 不得导入 `react`、不得有 `.tsx`（已有）。`bridge/`（含合同文件）也不得有 `.tsx`，因为 JSX 会隐式导入 React。样例：`bridge/x.ts` 含 `from "react"`；`app-state/x.tsx`；`bridge/view.tsx`。
  - **R9** `window.zero` 只能出现在 `bridge/`（已有）。合同文件也不行，它们在 PR B 搬出 `bridge/`。按文本匹配，注释里的也算，和旧规则一样。样例：`features/x/y.ts` 含 `window.zero`；`bridge/contracts.ts` 含 `window.zero`。
  - **R10** 迁移期棘轮：`app/` 下每个文件里不同的 `client.<member>` 个数不得超过上限表。按语法树数：对象是 `client`（或 `….client`）的成员访问，跨行的调用也算；注释、字符串和 import 路径不算。今天的上限是 `App.tsx` 103、`edit-custom-model.ts` 3、`host-settings.ts` 2、`legacy-handoff-drafts-import.ts` 2、`legacy-preferences-import.ts` 1。`host-drafts.ts` 只把 `client` 传给别人，没有成员访问，不进表。12-11 用正则数出的 101、4、3、3、2、1 有两处偏差：把 import 路径里的 `client.ts` 也算了进去；又漏了 App.tsx 里 3 个跨行写的调用。表外的 `app/` 文件上限是 0，防止把调用挪到 `app/` 的新文件里。真实源码树上每个上限必须等于当前值：删掉调用的 PR 要同时调低上限，删掉文件时去掉它那一项。样例：上限设为 N-1 时报错；`app/new.ts` 出现 `client.foo` 时报错。
- 旧用例里的每条断言都要在新表里有对应规则，覆盖面不能减少。旧断言是：`App.tsx` 在 `app/` 里、`app-state` 无 React 无 `.tsx`、`bridge` 不导入产品层、`components` 不导入 app/features/bridge/app-state、功能之间不互相导入、`window.zero` 只在 `bridge`。
- R7、R8、R11 不在 PR A 做：R11 在 PR B 加（那时才有 `services/`）；R7、R8 在 PR C 加（那时才有 `useHostClient` 和 store 写入口），R7 在迁移期间豁免 R10 上限表里的 `app/` 文件。

**二、清掉 5 处 features → app**（只改文件位置和类型，运行时行为不变）

| 移动 | 改动的地方 |
|---|---|
| `app/product-identity.ts`（1 行）→ `features/account/product-identity.ts`，用 `git mv` | `features/account/` 下 3 个文件的 import（`AboutMetaWorkDialog.tsx:3`、`AboutSettingsContent.tsx:2`、`AccountIdentity.tsx:3`）；`scripts/architecture-boundaries.test.mjs:816` 的路径 |
| `FeedbackReports` 对 `HostSettingsControl`（`app/host-settings.ts`）的类型导入 → 改由使用方声明自己要的窄端口，`HostSettingsControl` 不搬，和 `useHostSettings` 一起留在 `app/host-settings.ts`。不搬到 `bridge/settings.ts` 的原因：PR B 后它会落进 `contracts/`，那里只放线上格式的类型和解码；`HostSettingsControl` 带函数，是一个能力的句柄，不是合同 | `features/feedback/FeedbackReports.tsx` 定义端口 `AutomaticErrorReportsSetting`（`enabled: boolean \| null`，`record(enabled): Promise<boolean>`），`useFeedbackReports` 改收这个端口；`App.tsx` 拼装时从 `useHostSettings` 的结果适配出端口传进去，行为不变：Host 回复前是 null，写入走同一个 `update`。App.tsx 因此比原写法多几行适配代码 |
| `app/new-task-model-selection.ts`（214 行）→ `app-state/new-task-model-selection.ts`，用 `git mv`；PR B 后在 `stores/` | import 改 5 处：`App.tsx:209`、`App.tsx:292`、`app/task-model-selection.ts:1`、`features/scheduled-tasks/ScheduledTasksPage.tsx:13`、`scripts/new-task-model-selection.test.mjs:10`。还要处理一处类型依赖，见下 |

- **`new-task-model-selection.ts` 的类型依赖**：它第 8 行是 `import type { Brand } from "../components/ui/BrandIcon.tsx"`，而 `app-state` 不能导入 `components`（现有规则）。
  - 做法：在这个文件里定义 `ModelVendor`，取值是 `BuiltinProviderId` 加上 `"qwen" | "claude" | "gemini" | "mimo" | "deepseek" | "glm" | "kimi" | "minimax" | "hunyuan" | "openai" | "custom"`，正好是 `catalogModelVendor` 能返回的值和第 211 行 `builtinProviderId ?? "custom"` 的取值。`vendor` 字段改用这个类型，删掉对 `BrandIcon.tsx` 的导入。
  - 安全性：`ModelSelector.tsx:90,119` 和 `ScheduledTasksPage.tsx:1218` 把 `vendor` 传给 `BrandIcon`，tsc 会检查 `ModelVendor` 是不是 `Brand` 的子集。这是纯类型改动，运行时不变。

**三、完成标准**

1. 真实源码树对 R1–R6、R9、R10 没有违规；每条规则至少有一个合成违规样例，并断言报出的规则号正确。
2. `features/` 不再导入 `app/`，R2 就是证明。
3. 旧用例里的断言都有对应规则（见第一部分最后一条）。
4. 行为不变：不改 i18n 文案、CSS、DOM 结构和 fixture。`git diff --stat` 里除了 `scripts/frontend-boundaries.test.mjs`、新加的 `scripts/test-support/frontend-boundaries.mjs` 和本文，只出现第二部分表里列的文件。`App.tsx` 新增 12 行、删 3 行：2 行 import 路径，其余是把 `useHostSettings` 的结果适配成 `AutomaticErrorReportsSetting` 端口的代码。`FeedbackReports.tsx` 只改这个端口。
5. 不提前做 R7、R8、R11，也不改目录名（那是 PR B）。

**四、要跑的检查**

- `npm run check`：wire 检查、`tsc --noEmit`、SDK 检查。
- `npm run format:check`，至少对改过的文件跑 `prettier --check`。
- 定向测试：
  ```powershell
  node --test scripts/frontend-boundaries.test.mjs scripts/architecture-boundaries.test.mjs scripts/new-task-model-selection.test.mjs scripts/task-model-selection.test.mjs scripts/scheduled-tasks.test.mjs scripts/account-menu.test.mjs scripts/host-settings.test.mjs scripts/feedback-preview.test.mjs
  ```
- 渲染整个 App 的 8 个套件（§1），因为 `App.tsx` 的 import 变了：
  ```powershell
  node --test scripts/attachment-removal.test.mjs scripts/composer-submission.test.mjs scripts/feedback-interaction.test.mjs scripts/model-setup.test.mjs scripts/run-error-report.test.mjs scripts/skill-import-interaction.test.mjs scripts/task-archive-visibility.test.mjs scripts/task-panel.test.mjs
  ```
- 全量 `npm run test:node` 交给 CI。

### 10.5 PR B 实施记录（12-12，基于 main `b7582d0b`）

**做了什么**（全部 `git mv`，第一个提交只有移动）：
- 10 个合同文件和 `__fixtures__/`（23 个样本）从 `frontend/src/bridge/` 搬到 `frontend/src/contracts/`。
- 其余 9 个文件（`client.ts`、`connection.ts`、`snapshot/` 两个、`file-preview.ts`、`preview-image-pool.ts`、`preview-slots.ts`、`attachment-receive.ts`、`window-chrome.ts`、`renderer-errors.ts`）改名到 `frontend/src/services/`。前端不再有 `bridge/` 目录。
- `feedbackStageBytes`、`utf8Parts` 从 `contracts/feedback.ts` 移进 `services/client.ts`，放在唯一的使用方 `stageFeedback` 旁边，不新开顶层条目；D13 拆 `client.ts` 时随反馈请求一起去 `services/requests/`。
- 合入 main `aa6bfe25` 时，R3 在 `bridge/` 下新加的 `legacy-credentials.ts` 放进 `contracts/`：里面只有线上类型 `LegacyCredentials`、`LegacyCredentialsAction` 和纯解码 `decodeLegacyCredentials`，只导入 `wire-codec.ts`；发请求的 `legacyCredentials` 在 `services/client.ts`。合同文件因此是 11 个。
- **没做 `app-state/` → `stores/`**：本 PR 的说明只要求 D6。R1 登记表里因此还是 `app-state`，层表的注释写明它暂不改名。

**守卫**（`scripts/test-support/frontend-boundaries.mjs`）：
- R1 登记表换成 `app`、`app-state`、`components`、`contracts`、`features`、`i18n`、`platform`、`services`、`styles`；`contracts/` 按目录成层，原来按文件列的 `contractFiles` 删掉。
- `contracts/` 只导入 `contracts/`，`platform/` 只取类型；`services/` 导入 `services/`、`contracts/`，`platform/` 只取类型；两层都不导入 React、不放 `.tsx`。
- 按方案放宽：`components/`（含 `ai/`、`ui/`）可以只取 `contracts/` 的类型。`components/ai/` 那条旧的正则用例照旧不许导入 `contracts/`、`services/`，等于原来不许导入 `bridge/`。
- R9 改成只有 `services/` 能碰 `window.zero`。
- 新增 R11：`services/` 的顶层条目是一张「条目 → 走哪条通道」的登记表（`registeredServiceEntries`），含方案列的 11 项；`requests/`、`react/` 还不存在，先登记，`react/` 到 PR C 再单独成层，在那之前按 `services/` 的规则（不导入 React）检查。不在表里的文件，代码和非代码都报 R11。
- 新增 R12（12-12 用户定，单独一个提交）：`@native-sdk/cli` 只允许 `services/` 导入，类型导入和 `import("…")` 类型引用都算；根目录的 `native-sdk.d.ts` 是唯一例外，登记在 `nativeSdkImportExceptions`，真实源码树上断言这个文件存在。样例：features、contracts、app、`main.tsx`、`vite-env.d.ts` 各一个。`services/renderer-errors.ts` 拿 SDK 的报错文本做字符串匹配，不是导入，不归这条管。
- 同一个提交删掉了没人用的 `__NATIVE_SDK_VERSION__`（`frontend/vite.config.ts` 的 define 和只为它读的根 `package.json`、`frontend/src/vite-env.d.ts` 的声明）；全仓库 grep 已无引用。
- 合成样例：R1 加旧目录 `bridge/`；R5 加 `contracts/` 导入 `services/`、`app-state/`、`platform/` 的值，`components/` 值导入合同、导入 `services/` 的类型；R6 加 `contracts/view.tsx`；R11 加 `services/theme.ts`、`services/format-date.ts`、`services/utils/retry.ts`、`services/README.md`。正例加 `components/` 只取合同类型。

**和方案数字的差异**（方案基线 `78e677d9`，本 PR 基线 `b7582d0b`）：

| 项 | 方案 | 实测 | 原因 |
|---|---|---|---|
| 外部导入合同 | 约 109（`contracts.ts` 99） | 122 处，99 个文件；`contracts.ts` 112 | 多出的 13 处是 `import("…/contracts.ts")` 类型引用，方案没数 |
| 外部导入通信层 | 约 20 | 20 | 一致 |
| 实际改写的前端 import | 约 130 | 179 处，117 个文件 | 另有 37 处是原 `bridge/` 内部、合同和通信层之间的相互导入 |
| 脚本里的路径串 | 131（64 + 67） | 181：合同 44、通信层 69、fixture 68 | 方案只数了 `frontend/src/bridge/` 前缀，漏了 Vite 的 `"/src/bridge/…"` 写法 47 处（`client.ts` 41 等）和 `resolve(sourceRoot, "bridge", …)` 2 处；fixture 多 1 处是 `38c223af` 新加的样本 |
| `build.zig` 的 `@embedFile` | 21 行 | 22 行 | `38c223af` 新加 `permission-sensitive-read.fixture`；样本共 23 个，只有 `skill-builtin.fixture` 没被嵌入 |
| 文档 | `project-structure.md:51`、`transition-compatibility.md:150,165` | `project-structure.md:52,60`、`transition-compatibility.md:151,166` | 行号后移一行；`project-structure.md:60` 那段也写了 `bridge/`，一并改 |
| Zig 注释 | 3 行 | 3 行 | 一致 |

### 10.6 PR C 实施记录（12-12，基于 main `a02e35bc`）

**提交**：
1. `refactor(renderer): rename app-state/ to stores/`：只改路径。`git mv` 12 个文件；30 个文件里的 import 和脚本路径（含 `test-support/product-view-fixture.mjs`、`probe-product-state.mjs`）；守卫的 R1 登记表和层表；`project-structure.md` 两处。R1 加了旧目录 `app-state/` 的违规样例。不涉及 `build.zig` 和任何 Zig 文件。
2. `refactor(renderer): move the Host connection out of App into services/react`：会话层、快照 store、`app/provider.tsx`，App.tsx 改接它们；层表给 `services/react/` 单独一行；新测试 `scripts/host-session.test.mjs`。
3. `test(renderer): guard the Host access points and the store writers`：R7、R8 和违规样例；`project-structure.md` 加 `services/react/` 一行和两条规则。
4. 本文 §10.1 的 B、C 两行和本节。
5. `test(renderer): keep the Host connection in app/ and the store read module to the read side`：审阅后补的两处守卫，见下面 R7、R8 的最后一条。

**做了什么**：
- `services/react/host.tsx`：
  - `HostProvider` 持有 `BridgeClient`（可由测试注入，默认自建）和 `AppConnection` 的生命周期：创建、`start`、`pagehide` 时停、卸载时停。
  - `useHostSession()` 返回 `generation`、`ready`、`viewSyncFailed`、`unavailable`、`retrying`、`refresh()`、`retry()`。`retry()` 就是原来的 `retryViewSynchronization`，原样搬过来：同一时刻只跑一次；跑的那次不替换连接时，要求替换的调用等它结束后再跑一次；`expectedGeneration` 已经过去的调用什么都不做。
  - `useHostClient()`；`useHostConnection()` 给 app 层用：`listen(events)` 挂快照接纳中枢（同一时刻一个），`setScope(scope)` 设视图范围。连接还没建好时设的范围会记下，建好后先应用再 `start`。
- `stores/snapshot-writer.ts` 持有快照，是唯一能改它的模块：`accept(snapshot)`、`clear()`。`stores/snapshot.ts` 从它取读面，导出 `snapshotStore`（`get`、`subscribe`）。`snapshotStore.get()` 取代 `latestSnapshotRef`，语义不变：连接送来的原样快照，第一份之前、换代和安全失效之后是 `null`。
- `app/provider.tsx`：`AppProvider` 组装 `HostProvider`，挂载和卸载时清空快照 store（store 是模块状态，这样它和以前 App 的 ref 一样随 provider 开始、结束）。`App.tsx` 的默认导出用它包住内容，渲染整个 App 的测试不用改。
- App.tsx 移出的：连接 effect 里建连接、`start`/`stop`、`pagehide`、`onReady`、`onViewSyncFailed` 的部分；`refreshSnapshot`；`retryViewSynchronization`；`bridgeReady`、`bridgeGeneration`、`viewSyncFailed`、`connectionBusy` 四个状态和 `bridgeUnavailable` 的派生；`connection`、`connectionRetryRef`、`latestSnapshotRef`；只写不读的 `connectionBusyRef` 直接删掉。会话字段用旧名解构（`generation: bridgeGeneration` 等），调用点不动，随各功能 PR 迁出时再换成 `useHostSession()`。
- App.tsx 留下的：快照接纳中枢的四个回调（`onSnapshot`、`onStatus`、`onSecurityInvalidated`、`onGeneration`），经 `hostConnection.listen` 挂上，在原来 `latestSnapshotRef` 赋值的位置调 `snapshotWriter.accept`/`clear`；`rootRenderBlockReason` 和连接状态报给命令栏（命令栏状态还在 App，PR D 移到 `stores/feedback`）；`bridgeGenerationRef` 和 await 之后的代次比较（§5.1 第 2 类，PR D 交给 `useHostCommand`）；视图范围的拼装（改调 `hostConnection.setScope`）。

**守卫**（`scripts/test-support/frontend-boundaries.mjs`）：
- 层表：`services/react/` 单独一行，可以用 React、放 `.tsx`，只导入 `services/react/`、`services/`、`contracts/`；features 可以导入它；`services/` 其余部分、`stores/`、`components/` 不能（R5）。R9（`window.zero`）和 R12（`@native-sdk/cli`）照样拦它。R11 登记表里 `react/` 的说明改成实际内容。
- **R7**：拿 Host client——按名字导入 `useHostClient`、命名空间导入或 `import()` `services/react/host.tsx`、为取值导入 `services/client.ts`（含只执行的 `import "…"`）——只允许 `features/<x>/hooks.ts`、`features/<x>/hooks/**` 和 `app/provider.tsx`。只检查可以导入 `services/` 的几层（根文件、`app/`、features），其余几层 R5 已经拦住。R10 上限表里的 `app/` 文件迁移期间豁免。登记的例外只有一个：`ScheduledTasksPage.tsx` 为 `instanceof` 值导入 `BridgeCommandTimeoutError`，PR 1 把错误类搬走后删掉（§13）；真实源码树上断言这个例外仍然需要，用不上了测试就失败。
  - 违规样例：`McpPage.tsx` 导入 `useHostClient`、改名导入、命名空间导入、值导入 `BridgeClient`；功能里的普通文件 `export { useHostClient }`、`import()` host 模块、只执行地导入 `client.ts`；`hooks.tsx`（不是 `hooks.ts`）；表外的 `app/navigation.ts`；`main.tsx`。
  - 为此 `moduleReferences` 多报两项：每个引用绑定了哪些名字（含类型）、其中哪些以值绑定。PR A 的一个正例（功能里的普通文件值导入 `client.ts` 的 `BridgeCommandTimeoutError`）按 R7 改成只取类型，另加 `useHostSession`。
  - 审阅后补：连接句柄 `useHostConnection`（挂接纳中枢、设视图范围，比 client 权力大）只允许 `app/` 导入，功能的 `hooks` 也不行；按名字导入、改名转导出、命名空间导入或 `import()` host 模块都算，并进 R7。登记例外只管它的 `client.ts` 导入，不管连接。违规样例：`features/x/y.tsx`、`features/mcp/hooks.ts` 导入，功能里转导出，`ScheduledTasksPage.tsx` 导入，`main.tsx` 导入；正例：`app/navigation.ts` 导入。
- **R8**：`stores/<name>-writer.ts` 只允许 `app/` 导入，类型导入也算；唯一例外是这个 store 自己的读模块 `stores/<name>.ts`。违规样例：功能导入 `snapshot-writer.ts`（值和类型各一个）、`stores/selectors.ts` 导入、别的 store 的读模块导入、`main.tsx` 导入。
  - 审阅后补：读模块从写入口只能按名字取读面 `<name>Source`（驼峰，如 `snapshotSource`、`runInputSource`），可以改名转导出；取别的名字、命名空间导入、`export *`、只执行的导入、`import("…")` 类型都算违规，这样它没法把 `accept`、`clear` 转手出去。违规样例：`snapshot.ts` 导入 `snapshotWriter` 再导出 `accept`、`export { snapshotWriter as accept }`、读面和写面一起导入、命名空间、`export *`、只执行的导入、类型导入、`import()` 类型。
- 在真实源码树里临时植入违规（`McpPage.tsx` 导入 `useHostClient`，`TaskList.tsx` 导入 `snapshot-writer.ts`），分别报 R7、R8；把 `ScheduledTasksPage.tsx` 的导入临时改成只取类型，「例外仍然需要」的断言失败。审阅后补的两处也植入过：`TaskList.tsx` 导入 `useHostConnection` 报 R7，`stores/snapshot.ts` 多取 `snapshotWriter` 并导出 `accept` 报 R8。都已还原。
- **R10**：`App.tsx` 上限仍是 103，等于改完后的实测值（基线 `a02e35bc` 也是 103）。移出的代码里没有 `client.<member>`：连接是 `new AppConnection(client, …)`，中枢里的 `client.releaseAttachment` 留在 App。`app/provider.tsx` 为 0，不进表。

**代次语义差异**：没有。下面两处结构变化核对过，都不改变行为：
- 连接改在 App 的全部 effect 之后启动，原来是在 App 的 effect 中间。原来排在它后面的 effect：设视图范围（挂载时就是初始范围，provider 建好连接时应用）、重新对账（挂载时 store 为空，直接返回）、提交会话、键盘、`onShortcut`、`onFileDrop` 订阅、面板 opener 清空、新任务准入，都不依赖连接已经启动。「在连接启动前订阅通知点击、注册通知文案」那两个 effect 仍在前面。
- 原来连接 effect 的依赖里有 `observeUiResponseSnapshot` 和 `taskDrafts.pruneDrafts`，它们一变连接就会重建。两者都是稳定的回调（`useCallback`，依赖为空或只依赖稳定回调），所以从来没重建过；现在它们一变只会重挂中枢，不动连接。

**和方案的差异**：

| 项 | 方案 | 实际 | 原因 |
|---|---|---|---|
| App.tsx 减少 | −300 ~ −350 | −72（7,752 → 7,680） | 接纳中枢四个回调约 170 行留在 App.tsx。它的 13 步写的是输入框、任务、审批、账号、命令栏这些 App 局部状态，挪进 `provider.tsx` 就要连这些状态一起搬，等于提前做后面几个功能 PR。按 §7，中枢随各功能 PR 一步一步改成 store 的同步订阅。`bridgeGenerationRef` 和 25 行续体比较留给 PR D |
| `HostSession.securityEpoch` | §4.2 有 | 没加 | 还没有读者。PR D 的 `useHostRead`（fence）和 `useHostCommand`（`securityEpochChanged`）是第一批读者，到时一起加 |
| `useHostConnection()` | §4.2 没有 | 加了，R7 只许 `app/` 导入 | 中枢在 App 里，连接在 provider 里，中枢得挂到连接上；视图范围由 app 拼好交给连接 |
| `retry` 的参数 | `{ replaceConnection? }` | 另有 `expectedGeneration?` | 原 `retryViewSynchronization` 的第二个参数，附件恢复路径在用 |
| 写入口 | `accept` / `invalidate` / `reset` | `accept` / `clear` | 对 store 来说，安全失效、换代、provider 卸载是同一个动作：清空。为什么清空由会话事件区分，store 不需要知道 |
| store 放在哪 | `snapshot.ts` 是 store，写入口在 `*-writer.ts` | 值放在 `snapshot-writer.ts`，`snapshot.ts` 从它取读面 | JS 模块挡不住别人导入导出的名字。只有持有值的模块能改它，所以值放在写模块里，R8 管住谁能导入它；读模块是 R8 唯一的例外，而且只能取读面 `snapshotSource` |
| store 里放什么 | 快照、代次、接收时间 | 只有快照，语义同 `latestSnapshotRef` | 渲染用的快照在 App 的 `useReducer` 里，是合并过的（保留已读的 Run），安全失效后是空视图而不是 `null`，和 `latestSnapshotRef` 不等价；它又和导航状态在同一个 reducer 里。等 PR D 拆 `stores/navigation` 时一起定，本 PR 不改渲染路径 |
| `useSnapshot` | §4.2 有 | 没加 | 还没有读者；现行 R6 不许 `stores/` 导入 React（§9 最终形态的 R6 只禁 `.tsx`）。第一个用 `useSnapshot` 的 PR 一并放开 R6 |
| R7 例外 | 没写 | `ScheduledTasksPage.tsx` 一处 | 按 §9 的字面，它值导入 `client.ts` 就违规；§13 已经安排 PR 1 处理 |
| §10.3 `frontend-boundaries:216` 第一个断言 | PR C 处理 | 不用改 | App 用旧名解构会话，`appMutationDisabled = bridgeUnavailable` 仍然成立，含义也没变 |

**检查**（HEAD 为本节所在提交）：
- `npm run check`、`npm run format:check`：通过。
- 边界测试两个套件 94/94（含 R7、R8 的样例和真实源码树）。审阅后补完两处守卫，重跑 `check`、`format:check`、两个边界套件和 `host-session`：100/100。那个提交在源码里只改了两处注释，渲染整个 App 的套件没有重跑。
- 渲染整个 App 的 8 个套件：499/499。
- 受影响模块的使用方：`host-session`（新）、`account-panel`、`new-task-model-selection`、`scheduled-tasks`、`skills-center`、`task-completion-receipt`、`text-context-menu`、`renderer-errors`、`app-connection`、`app-store`、`app-history`、`app-navigation`、`account-menu`、`markdown-render`、`task-stop-feedback`、`probe-product-state`、`feedback-coordination`、`attachment-receive` 和两个边界套件：373/373。
- 完整 `npm run test:node`：1,888 个用例，1,878 通过、10 跳过、0 失败（比 PR B 合入后的 1,882 多出的 6 个是 `host-session`）。
- `git diff --stat a02e35bc..HEAD`：没有 CSS、`i18n/`、`contracts/__fixtures__/`、`build.zig`、Zig 文件的改动；DOM 只多了两层不渲染元素的 provider。

### 10.7 PR D 实施记录（12-12，基于 main `8570e22f`）

**提交**（每个提交单独通过 `tsc`、边界测试和相关套件；改到 App.tsx 的都跑了渲染整个 App 的 8 个套件）：
1. `refactor(renderer): move the command bar status into stores/feedback-state.ts`：只改路径。`git mv app/command-bar-status.ts stores/feedback-state.ts`，内容一字未改；改了 App.tsx、`connection-status.ts` 的 import 和 4 个测试里的路径。
2. `feat(renderer): declare NavigationActions and provide them from App`：`stores/navigation.ts`、`stores/react/navigation.ts`，App 提供实现；层表加 `stores/react/` 一行。
3. `refactor(renderer): hold the operation feedback in stores/feedback`：反馈 store（`feedback-writer.ts`、`feedback.ts`）和 `stores/react/use-store.ts`，App 改接它们。
4. `feat(renderer): add useHostCommand, useHostRead and the shared pending registry`：`services/react` 的三个原语、会话的安全代次、命令栏端口；App 的 `bridgeGenerationRef` 改读会话的代次。
5. `refactor(renderer): run the model configuration commands through useHostCommand`：唯一的试点调用点。
6. `test(renderer): keep the Host runtime in services/react and the providers in app/`：R7、R8 的新检查和样例，`project-structure.md`。
7. 本节，以及 §10.1 D 行、§5.3、§5.4 的指引。
8. `fix(renderer): render a store change in the batch that wrote it`：开 PR（#539）后 CI 发现的问题，见下面「CI 发现的问题」。
9. `test(renderer): wait for the batched store render, not a fixed delay`：提交 8 的批次测试不再依赖固定时长。
10. 本节的更正和 CI 问题的记录。

**`useHostCommand` 定稿合同**（`services/react/host-command.ts`）：

```ts
type HostCommandKey = "account" | "account.cancel" | "models.configuration" | "workspace.choose" | `task:${string}`;
type HostCommandOptions<T> = {
  exclusive?: boolean;                           // 有 key 查共享登记，没 key 查本实例；只看当前代次
  refresh?: boolean | ((result: T) => boolean);  // 成功后在原代次里等已提交视图
  refreshOnError?: boolean;
};
type HostCommandResult<T> =                      // 调用方可以显示的结果
  | { kind: "settled"; value: T }
  | { kind: "failed"; error: unknown; securityEpochChanged: boolean };
type HostCommandOutcome<T> = HostCommandResult<T> | { kind: "stale" } | { kind: "busy" } | { kind: "unavailable" };
type HostCommandCall<T> = {
  key?: HostCommandKey;
  feedback?: { source: string; audience: HostFeedbackAudience; settle(result: HostCommandResult<T>): HostFeedbackStatus | null };
};
function useHostCommand<T>(options?: HostCommandOptions<T>): {
  run(call: () => Promise<T>, each?: HostCommandCall<T>): Promise<HostCommandOutcome<T>>;  // run 的身份不变
  pending: boolean;                              // 本实例在当前代次有没有在途调用
};
function useHostCommandPending(key: HostCommandKey): boolean;

// 命令栏端口，由 app 层经 HostProvider 的 feedback 属性传入
type HostFeedbackPort = {
  begin(source: string, audience: HostFeedbackAudience): (status: HostFeedbackStatus | null, securityEpoch: string) => void;
};
interface HostFeedbackRegister {}                // app/provider.tsx 用 declare module 登记 audience、status 的类型
```

`run` 的顺序：会话不可用 → `unavailable`；`exclusive` 且在途 → `busy`；否则登记本实例和 key、begin 反馈，**同步**调用 `call`；await 之后按开始时的代次判断：代次变了是 `stale`，不刷新、不 settle 反馈；没变就按选项等已提交视图（失败吞掉，归连接报告），等待中换代也是 `stale`；最后 settle 反馈、撤掉登记。

和 §5.3 提议的差异：

| 项 | 提议 | 定稿 | 理由 |
|---|---|---|---|
| 反馈端口 | `{ begin, settle }`，hook 经手 token | `begin` 返回这次的 settle 函数 | hook 不用知道 token 的类型，成对由闭包保证 |
| 反馈的类型 | `StatusAudience`、`ShellStatus` | `HostFeedbackAudience`、`HostFeedbackStatus`，由 `app/provider.tsx` 登记（TanStack 的 `Register` 写法） | `services/react` 不导入 stores，类型也不导入（§3.2）；接端口的地方同时登记类型，没有类型断言。没登记时是 `never`，要反馈就编译不过。核对过：登记后错误的 audience 和 status 会被 tsc 拦下 |
| `feedback.settle` 收什么 | 整个 outcome | 只收 `settled`、`failed` | 其余三种按不变量 5 本来就不 settle |
| 诊断按安全代次过滤 | hook 给出 `securityEpochChanged` | hook 照样给出；命令栏的诊断仍由反馈 store 按快照的安全代次判断，端口把开始时的安全代次传过去 | 和 App 今天 `settleOperationFeedback` 的规则一字不差，迁移时不改反馈的行为 |
| 判断「可用」和「代次」的时刻 | 没写 | 可用看最近一次提交的会话（和 App 闭包里的 `bridgeUnavailable` 一致）；代次看此刻（同步的 fence，和 `bridgeGenerationRef` 一致） | 两者都照今天的写法，迁移时不改时机 |
| `call` 何时调用 | 没写 | `run` 里同步调用 | 命令和触发它的事件在同一轮发出，和今天一样 |
| 没接端口 | 没写 | 有 `feedback` 也不显示 | 测试里的 HostProvider 不接命令栏 |
| 卸载 | §15 第 6 条 | 登记、反馈、刷新照常收尾，只是本实例的 `pending` 不再更新 | 同提议，写进合同和测试 |

**`useHostRead` 定稿合同**（`services/react/host-read.ts`）：形状和 §5.4 相同（`key`、`read(fence)`、`version`、`release(fence)` → `data`、`failure`、`pending`、`retry`），`HostFence` 定义在 `host.tsx`。定下的细节：
- 受众 `(key, generation, securityEpoch)` 取渲染时的会话值；受众一变就清掉旧结果，渲染时只返回当前受众的结果，所以换代、换安全代次的那一帧旧结果已经不显示（测试逐帧核对）。
- `release` 用**发出上一次读取的那次渲染**的 `release`，连同那次读取的 fence 一起记下。最初写的是「用最新的 `release`」，测试发现换 key 时会以新 key 的身份释放旧订阅，改了。
- 不看会话是否可用：什么时候值得读由调用方决定（key 设为 null），和今天的 `useSkillScope` 一样。
- `retry` 身份不变。

**共享登记**：key 是上面的封闭清单（D4）。登记放在 `HostProvider` 的 React 状态里，另开一个 Context，只有 `useHostCommandPending` 的使用方随它渲染；同步的忙闲判断读同一份值的 ref。没用 `useSyncExternalStore`（TanStack 的 `useIsMutating` 是这样做的），因为迁移期间登记的值会和 App 自己的状态一起进 effect：例如自动打开模型设置的 effect 同时读 `executionBusy`、快照和十几个 App 状态。`useSyncExternalStore` 的更新总以同步优先级渲染，会和同一续体里之后的 `setState` 拆成两次渲染，中间那次 effect 看到的组合今天不会出现。放在 React 状态里，渲染批次和今天的 `setExecutionBusy` 完全一样。纯逻辑在 `services/react/pending-registry.ts`，Node 直接加载测试。

**会话的新字段**：
- `HostSession.securityEpoch`：连接为当前代次最后一次宣布的安全代次，新代次开始时是 `"0"`，就是 `AppConnection` 私有的那个值。和渲染快照的 `securityEpoch` 有一处不同：第一份快照之前，渲染快照用占位的 `"1"`。PR 3 把 `useSkillScope` 改成 `useHostRead` 时，那段时间的读取会带 `"0"`，要核对。
- `HostConnection.generation`：只读的「此刻代次」，给 App 里还没迁走的续体比较用；App 不再自己维护 `bridgeGenerationRef`，而是读它（名字不变，调用点不动，照 §10.6 的写法）。
- `services/react/runtime.ts`：此刻的 fence、登记、端口，只给 `services/react` 自己（R7）。

**`stores/feedback`**：三个模块。
- `feedback-state.ts`：原 `command-bar-status.ts`，状态和纯转换，另加从 App 移来的「结果在不在视野里」规则 `localFeedbackApplicable`。
- `feedback-writer.ts`：持有状态，`update`、`begin`、`settle`、`observeLocal`、`setContext`、`clear`，就是 App 原来的 `updateFeedbackState`、`beginOperationFeedback`、`settleOperationFeedback`、`observeLocalFeedback` 和 `feedbackContext`。
- `feedback.ts`：读面 `feedbackStore`。
- 拆成三个是因为值必须放在写模块里（§10.6 的理由），而写模块和读模块都要用纯转换；纯转换放在读模块里就成了循环导入。
- App 用旧名解构这几个写方法，调用点不动。「用户在看哪里」仍由 App 每次渲染告诉 store（原来写 ref），store 自己判断要不要播报。`AppProvider` 和快照 store 一样，随挂载、卸载清空它；清空不动「在看哪里」，因为 App 在 provider 的 layout effect 之前已经写过一次。
- `stores/` 因此可以只取 i18n 的**类型**（消息按目录类型命名），值导入仍违规。

**在 React 里读 store：不放开 R6，加 `stores/react/` 一层。**它对 `stores/` 就像 `services/react/` 对 `services/`：store 的 React 绑定单独成层，`stores/` 本身仍不导入 React，接纳中枢和 Node 测试都能直接用 store。这一层只依赖 `stores/`、`contracts/` 和 React，不放 `.tsx`，只有组合层（根文件、app、features）能导入。§9 最终形态的 R6 本来只禁 `.tsx`；这样做更严，也和已批准的 `services/react` 分法一致。
- `useStore(store, select?, equal?)`：订阅 store，变化时在**写入方的那一批**里重新渲染（监听器里调 `setState`，和 App 原来的 `setStatuses` 同一个时机）；选择结果用 `equal` 判等，相等就不渲染、保持同一个引用；内联 selector 安全。**不用 `useSyncExternalStore`**：它的更新总以同步优先级在微任务里渲染，会把同一批里排在前面的其他状态一起提前提交，而排在后面的状态留到下一次。迁移期间 App 还持有大量和 store 一起变化的状态（渲染用的快照、就绪），这样会提交出今天不存在的组合。代价是并发渲染时同一个 store 可能读到两个值；我们没有读 store 的并发渲染。等 App 不再持有和 store 写入同批变化的状态时，再评估换回 `useSyncExternalStore`。
- 最初的提交（`267e88c2`）用的是 `useSyncExternalStore`，判断是「没有 effect 依赖反馈状态，只影响帧」。这个判断错了，CI 发现了问题，见下面「CI 发现的问题」。
- 没有另加 `useSnapshot`：功能读快照写 `useStore(snapshotStore, select)`，第一个读者（PR 1）要别名再加。
- App 用它渲染反馈。

**`NavigationActions`**（`stores/navigation.ts`）：`openTask(taskId)`、`openNewTaskDraft(projectId | null)`、`openAppPage(route)`、`openSettings(target?)`，取自 §7 的跨功能入口。`ShellRoute`、`SettingsFocusTarget` 随它移进 `stores/navigation.ts`（原在 `feedback-state.ts` 和 `SettingsPage.tsx`）。Context 在 `stores/react/navigation.ts`，`useNavigationActions()` 给功能，`NavigationProvider` 只给 app（R8）。App 提供一个身份不变的对象，调用最近一次渲染的实现；实现留在 App.tsx，PR 9 移到 `app/navigation.ts`（12-14 已做：实现在 `useNavigation`，调用最近一次提交的渲染的实现，见 §10.16）。本 PR 没有功能使用它。

**试点调用点：`runExecutionCommand`。**选它的理由：它就是 §5.1 第 2 类的典型（`finally` 里比较代次，加上中枢重置），手写的判断正好是 `useHostCommand` 的语义；它本身只是一个 helper，7 个调用点和 `executionBusy` 的 5 个读者都不用改；`models.configuration` 是 D4 的 key，能同时验证登记。改法：`runExecutionCommand` 变成 key 为 `models.configuration` 的 `run`（`exclusive`、`refresh`、`refreshOnError`），`executionBusy` 改为 `useHostCommandPending("models.configuration")`，删掉 `executionBusyRef`、`setExecutionBusy` 和中枢里重置它的两行。逐条核对等价：不可用、在途都返回 `false`；换代后返回 `false` 且不刷新；成功、失败都在原代次里刷新；忙闲在新代次那一帧变 `false`，和中枢重置的那次渲染相同；渲染批次相同（见「共享登记」）。

**守卫**（`scripts/test-support/frontend-boundaries.mjs`）：
- 层表：`stores` 加 `types: ["i18n"]`；新增 `stores/react` 一行，features 可以导入它。样例：`stores/` 值导入 i18n、混合导入；`stores/` 导入 `stores/react/`；`stores/react/` 导入 `services/`、`services/react/`、features；`services/react/`、`components/` 导入 `stores/react/`；`stores/react/view.tsx`。
- **R7**：`services/react/runtime.ts` 只给 `services/react/`，类型也算，功能的 `hooks` 和 `app/` 也不行。样例：`hooks.ts` 按名字导入、普通文件只取类型、`hooks.ts` 转导出、`app/provider.tsx`、`app/App.tsx` 用 `import()`、`main.tsx` 只执行地导入。
- **R7**：`HostProvider` 和 `useHostConnection` 一样只给 `app/`（它建连接、收命令栏端口；PR C 时没有限制）。样例：功能的普通文件、`hooks.ts` 改名导入、`main.tsx`。
- **R8**：`NavigationProvider` 只给 `app/`，按名字、命名空间、转导出都算。样例四个，含 `main.tsx`。
- 每条新样例都在旧守卫下逐条跑过，13 条全部漏过；新守卫全部报对规则号。在真实源码树里临时植入：`McpPage.tsx` 导入 `HostProvider`（R7）、`useSkillScope.ts` 取 `HostRuntime` 类型（R7）、`TaskList.tsx` 导入 `NavigationProvider`（R8）、`feedback-state.ts` 值导入 i18n（R5）、`stores/selectors.ts` 导入 `useStore`（R5）、`stores/react/use-store.ts` 取 `services/client.ts` 的类型（R5），都报出对应规则，已还原。
- R10：`App.tsx` 上限仍是 103：试点删掉的代码里没有 `client.<member>`。

**测试**：新文件 `host-command`（11 个用例，含纯登记）、`host-read`（8 个）、`feedback-store`（5 个）、`store-bindings`（7 个，`useStore` 和导航 Context）；`task-archive-visibility` 另加 1 个整页用例（见「CI 发现的问题」）。三处变异都被拦住：`useHostRead` 不按受众过滤、`useHostCommand` 不比较代次、`pending` 不按代次记账；「不比较代次」原来会让一个用例挂住，改成断言 stale 时没有发出刷新，现在 3 ms 失败。

**代次语义差异**：没有，行为测试的断言一行没改。核对过的结构变化：
- 反馈 store 经 `useStore` 渲染，和原来的 `setStatuses` 同一批：用下面「CI 发现的问题」里的探针核对过，启动时的提交序列和 main 逐次相同。
- App 的代次 ref 改读会话：provider 在调用中枢的 `onGeneration` **之前**更新它，原来 App 在中枢中途（清空历史请求之后）才更新。这之间的代码（`inputHistoryReader.clear`、`resetFeedbackContext`、清历史读取记录）都不读它。
- 试点的「不可用」改看最近一次提交的会话，原来看定义 `runExecutionCommand` 的那次渲染的闭包；从事件处理器调用时两者相同。
- 反馈 store 挂载时清空发生在 App 的 layout effect 之后；App 的 4 个 layout effect 都不写反馈。

**CI 发现的问题（12-12，PR #539 的 macOS Node 测试）**：
- 现象：`task-archive-visibility` 的「restore failure stays actionable on the archived settings row」在第一步失败，找不到「Archived tasks」链接，耗时 5,197 ms，正好是测试库 5 秒的等待上限。同一次运行里另外两个走同一个 `openArchives` 的用例通过；Windows 通过。main 上 macOS 最近 5 次运行里这个用例 148–545 ms，不在超时边缘。
- 原因：测试等任务列表出现后马上发「打开设置」快捷键，App 在 `bridgeUnavailable` 时会忽略它。启动时连接的顺序是：安全代次失效 → 接纳快照 → ping → `onReady(true)`。安全代次失效会写反馈 store（`clearSecurityFeedback` 每次返回新对象）。用 `useSyncExternalStore` 时，这次写入以同步优先级在微任务里渲染，把已经排队的快照一起提前提交，`ready` 要到 ping 之后的下一个任务才提交，中间有一段「任务列表已显示、会话仍不可用」。测试只要在这段里发快捷键，快捷键就被吞掉。main 上快照和 `ready` 都是普通优先级，在同一次提交里出现。
- 证据：
  - 用 React `Profiler` 写了一个只在本地用的探针，记录启动时每次提交「有没有任务行」「New task 按钮是否因不可用而禁用」。main（`8570e22f`）三次都是 `-U -U -U LR LR LR LR LR LR`，从不出现「有列表且不可用」；PR 的 `beecc983` 三次都是 `-U -U -U -U -U LU LU LU LR …`，列表出现后还有 3 次提交不可用。
  - 二分：`2ffafff1` 和 main 相同，`267e88c2`（反馈 store 和 `useStore`）起出现。
  - 本地复现：单独跑这个用例 12 次都通过（约 0.57 秒），时机碰不上；在旧实现上一边跑完整 `test:node` 制造负载、一边循环跑整个测试文件 8 次，原来的失败复现 1 次，同样是 5 秒超时。
- 修复：`useStore` 改为在写入方的批次里渲染（见上）。探针在修复后三次都是 `-U -U -U LR …`，和 main 相同。
- 新增两个确定性的测试，换回旧实现都会失败：`store-bindings` 的「a store write renders in the batch of the code that wrote it」（在 React 事件之外先写 store、一个微任务后再 `setState`，两者必须同一次渲染）；`task-archive-visibility` 的「the Task list first shows with the session ready」（启动时任务列表出现的每一刻，New task 都可用）。
- 修复后：在完整 `test:node` 的负载下循环跑整个测试文件 8 次，全部通过，这个用例 258–432 ms。

**和方案的差异**：

| 项 | 方案 | 实际 | 原因 |
|---|---|---|---|
| App.tsx 减少 | −250 ~ −300 | −38（7,680 → 7,642） | 本 PR 按说明不搬调用点：17 处 begin/settle 和其余 39 处代次比较都还在 App 里，用旧名接到新机制上，随各功能 PR 换成 `useHostCommand`。导航接线加了 24 行，反馈 −57，试点 −7 |
| 反馈端口 | `{ begin, settle }` | `begin` 返回 settle | 见上表 |
| `useSnapshot` | §4.2 有 | 没加，给了通用的 `useStore` | 没有快照的读者；`useStore(snapshotStore, select)` 就是它 |
| React 里读 store | §4.1：`useSyncExternalStore` 加 selector | 订阅后在写入方的批次里渲染 | 迁移期间 store 和 App 的状态同批变化，`useSyncExternalStore` 会提交出不存在的组合（CI 发现，见上） |
| R6 | §9 最终形态只禁 `.tsx` | 不放开，加 `stores/react/` 一层 | 见上 |
| `stores/` 的依赖 | 只有 `contracts/` | 另可取 i18n 的类型 | 反馈记录要显示哪条消息 |
| `pendingScopes.ts` | §3.4：并入进行中登记 | 没动 | 它给任务操作的 `task:<id>` 用，换成登记就要搬任务列表的调用点，归 PR 10（12-14 已做：删掉，见 §10.17） |
| `HostProvider` | 没限制 | R7 只给 `app/` | 它现在还收命令栏端口 |
| §10.3 `frontend-boundaries:287` | D 处理 | 不用改 | 导航状态（`settingsOpen` 等）本 PR 仍在 App，断言照样成立 |

**留给后面 PR 的**：
- App 里 39 处 `bridgeGenerationRef.current`（原 45 处），和 `beginOperationFeedback` 等旧名，随功能 PR 换成 `useHostCommand` 的 `run` 和 `feedback`。
- 登记 key：`account`、`account.cancel` 在 PR 4（已做，§10.11），`workspace.choose` 在 PR 8（已做，§10.15），`task:<id>`（连同删 `PendingScopes`）在 PR 10（已做，§10.17）。
- PR 3 迁 `useSkillScope` 时核对第一份快照前的安全代次（`"0"` 和占位 `"1"`）。
- `NavigationActions` 的第一个使用方是 PR 1 的 `openTask`；实现在 PR 9 移出 App.tsx（12-14 已做，见 §10.16）。

**检查**（HEAD 为本节所在提交）：
- `npm run check`（wire 检查、`tsc --noEmit`、SDK 检查）、`npm run format:check`：通过。
- 渲染整个 App 的 8 个套件：改到 App.tsx 的 5 个提交（1–5）各跑一次，每次 499/499。
- 受影响模块的使用方：`app-navigation`、`feedback-coordination`、`skills-center`、`host-session`、`app-connection`、`account-panel`、`task-completion-receipt`、`text-context-menu`、`renderer-errors`、`new-task-model-selection` 和两个边界套件，都通过（逐个提交跑过相关的那几个）。
- 新测试：`host-command` 11、`host-read` 8、`feedback-store` 5、`store-bindings` 7，加上 `task-archive-visibility` 的 1 个，共 32 个；边界两个套件 94/94。
- 完整 `npm run test:node`：提交 6 上 1,918 个用例，1,908 通过、10 跳过、0 失败。修复 CI 问题后（同时在负载下循环跑 `store-bindings` 和 `task-archive-visibility` 各 6 次，全部通过）1,920 个用例，1,910 通过、10 跳过、0 失败；比 PR C 合入后的 1,888 多的 32 个就是上面的新测试。修复后的第一次全量里，新加的批次测试因为只等了固定 20 ms、在负载下还没等到渲染而失败过一次（看到的是「没有渲染」，不是被拆开的渲染），已改成等到那次渲染为止（提交 10）。
- `git diff --stat 8570e22f..HEAD`：没有 CSS、`i18n/`、`contracts/__fixtures__/`、`build.zig`、Zig 文件的改动；DOM 只多了三层不渲染元素的 Context provider（导航、Host 运行时、进行中登记）。

### 10.8 功能迁移 1 实施记录：定时任务（12-12，基于 main `e58887f1`）

**提交**（每个提交单独通过 `npm run check`、边界测试和定时任务的套件；改到 App.tsx 或 `services/` 的都跑了渲染整个 App 的 8 个套件，每次 501/501）：
1. `refactor(renderer): give the command timeout error a module of its own`：纯搬动。`BridgeCommandTimeoutError` 原样移到 `services/command-timeout.ts`，R11 登记它服务的通道。`client.ts` 照旧抛出并转导出（和它转导出 `RendererBridgeContractError` 一样），所以 App 和 5 个测试的导入路径不变。页面改从新模块导入，R7 唯一的登记例外删掉（§13）。守卫样例：原来「登记例外」的正例改为从新模块导入；新增反例「页面从 `client.ts` 值导入超时类」，报 R7。
2. `refactor(renderer): move the scheduled task commands out of App`：纯搬动。6 个命令和 `commitScheduleMutation` 原样进 `features/scheduled-tasks/hooks.ts` 的 `useScheduledTaskCommands`，窄端口是 `Pick<BridgeClient, 6 个方法>`；页面接线（加载态、`disabled` 的规则、打开 Task 前的检查）原样进 `ScheduledTasks.tsx`。App 渲染 `<ScheduledTasks snapshot openTask />`。R10：103 → 97。
3. `refactor(renderer): run the scheduled task commands through useHostCommand`：改用新机制，加上三条代次语义差异的测试（见下）。
4. `refactor(renderer): type each useHostCommand call by its own result`：机制改进（见「机制好不好用」第 2 条）。
5. `refactor(renderer): move the scheduled task requests into services/requests`：D13 的第一个命名空间（见「机制好不好用」第 4 条）。
6. 本节、§10.1 第 1 行、§10.2 和 §13。

**结构**：
- `ScheduledTasksPage.tsx`（视图）的 props 不变：回调返回 Promise，忙闲、错误、编辑器都由页面自己管。原因是 `scheduled-tasks.test.mjs` 52 个用例里有 48 个经 props 驱动页面，而 §10.2 只许改导入路径。
- `ScheduledTasks.tsx`（组装）：用 `useStore(snapshotStore)` 读快照，用 `useHostSession()` 取 `generation`、`unavailable`，用 `useNavigationActions().openTask` 打开 Task，再调 `useScheduledTaskCommands()`；页面以 `key={generation}` 挂载。
- `services/requests/scheduled-tasks.ts`：`ScheduledTaskRequests`，6 个请求从 `BridgeClient` 原样搬来，方法按命令名叫 `create`、`update`、`setEnabled`、`runNow`、`delete`、`recoverStore`。它接收 client 的 `invoke`，所以超时和传输照旧，也不导入 client（没有循环导入，写法同 `FilePreviewLoader`）。client 以 `client.scheduledTasks` 提供它。
- `hooks.ts`：窄端口 `Pick<BridgeClient, "scheduledTasks">`。一个 `useHostCommand({ refresh: true, refreshOnError: true })` 跑 6 个命令。`settledValue` 按页面回调的约定交回结果：`settled` 给值；`failed` 抛原错误；`unavailable`、`busy` 抛错，表示没发出；`stale` 返回一个永不 settle 的 Promise。
- App.tsx 里只剩 `<ScheduledTasks />`，没有 props。定时任务原来没有命令栏反馈，也没有 App 里的代次比较（§5.2 列为「没有按代次过滤」），所以 App 的 39 处代次比较、begin/settle 数都不变。

**快照改从 store 读**：核对过和 App 渲染的快照等价。
- 字段：reducer 只合并 `taskPage` 相关的字段；页面的范围里 `taskId` 为 null，没有 `taskPage`，页面用到的字段两边是同一份。
- 清空：换代、安全失效时，中枢在同一个回调里既清 store 又 dispatch；安全失效只对当前代次发出，reducer 的代次判断挡不到它。两边都在同一时刻变成「没有定时任务」，显示加载态。
- 批次：`useStore` 在写入方的批次里渲染（§10.7），和 App 的 dispatch 同一次提交。
- 下面的提交级对照也覆盖了这一点。

**机制好不好用**（本 PR 的另一个用处）：
1. `useHostCommand` 本身好用。`refresh`、`refreshOnError` 正好就是原来的 `commitScheduleMutation`；换代和不可用的判断不用自己写。`useStore(snapshotStore)` 直接可用，不用另加 `useSnapshot`。`NavigationActions.openTask` 也没有问题。
2. **已改（提交 4）**：`run` 的结果类型原来跟着实例走。一个功能的几个命令返回类型不同，又要共用一个实例（`pending`、`exclusive` 都按实例算），就只能逐个 cast，或者每个命令建一个实例。提交 3 用了一处 cast，提交 4 把 `run` 改成每次调用各自的类型 `run<R extends T>`，T 仍是选项看到的上界，cast 随之删掉。只改类型，运行时不变。用一个临时文件让 tsc 核对过：值保留调用的类型，超出上界的调用报错。PR D 的试点不用改。
3. **12-12 已定（主会话）**：本 PR 维持下面的做法；以后的功能 PR，新视图直接收 outcome 更自然时就那样做，§10.2 已放宽为「行为断言不改，测试接线可以改，逐处列出」。原来的分析：结果模型和「回调 props、页面自管忙闲」的视图不贴。`useHostCommand` 要调用方看 `kind`：`stale` 时不动界面，忙闲随换代清零（`pending`）。而页面和共享组件 `ConfirmationNotice` 都经 Promise 回调测试，自己持有 busy。本 PR 的做法是：`stale` 永不 settle，页面 await 之后的代码不会跑；页面按代次 key 重挂，busy、编辑器、确认框随旧代次一起丢掉。这样页面和这 48 个用例都不用改，但 hook 的 `pending` 没用上，「永不 settle」也是一条要写明的约定。如果不按代次 key，页面的 busy 会一直卡着（变异核对过）。MCP 也是这种视图：`mcp-page.test.mjs` 的用例经 props（`management` 和 `on*` 回调）渲染 `McpPage`；Skill 管理页没有核对。建议 PR 2 之前定一个做法：
   - a. 照本 PR：组装组件、结果适配、按代次 key。改动最小；代价是换代时页面的局部状态（编辑中的草稿）一起丢，不过真实应用里原来基本也是这样（见代次差异第 2 条）。
   - b. 视图直接收 outcome，或者直接调 hook，忙闲用 `command.pending`。语义最干净，换代后草稿能留下；代价是视图测试的夹具要改（假回调改成返回 outcome），不符合 §10.2「只改导入路径」，要逐个 PR 放宽这一条。
   - 当时的建议：靠 props 测试的现有视图用 a；新写或整体重写的视图用 b。
4. **12-12 已定（主会话），已做（提交 5）**：D13 要求随功能 PR 把 `client.ts` 的请求逐个搬到 `services/requests/<domain>.ts`，写法是 `client.scheduledTasks.create(…)`。这和原来的 §10.2 冲突：3 个测试文件里有 6 处直接调用或打桩平铺的方法名。定下的做法是允许功能 PR 把这些调用名改成新的请求名（机械改名，不算改断言，PR 正文里列出），不单独开 PR；§10.2 已写入。本 PR 就把定时任务的请求拆出来，作为后面的样板：
   - 每个 Host 命名空间一个类，构造时接收 client 的 `invoke`，方法按命令名起名；client 上挂一个同名只读字段；功能的端口写 `Pick<BridgeClient, "<命名空间>">`。
   - 改名清单：`scheduled-tasks` 4 处（`createScheduledTask`、`setScheduledTaskEnabled`、`runScheduledTaskNow`、`deleteScheduledTask` → `scheduledTasks.create`、`.setEnabled`、`.runNow`、`.delete`）；`bridge-client` 1 处（`recoverScheduledTaskStore` → `scheduledTasks.recoverStore`）；`model-setup` 1 处（`BridgeClient.prototype` 上的 `createScheduledTask` 打桩 → `ScheduledTaskRequests.prototype` 上的 `create`，另加一行加载新模块）。断言都没动。
   - 打桩：请求挂在实例字段上，测试要在请求类的原型上打桩，不能再在 `BridgeClient.prototype` 上。后面的命名空间照此办理。
5. 小处：`NavigationActions.openTask` 调的是最近一次渲染的 `openTask`，App 原来调的是发起那次渲染的。区别只在它里面「是否已归档」的判断看哪份快照。页面自己「快照里有没有这个 Task」的检查仍用发起那次渲染的快照，和原来一样。

**代次语义差异**（D9，逐条列出，每条都有测试，在 `scripts/scheduled-tasks-host.test.mjs`）：
1. 换代后才回来的结果不再进页面：不刷新，不打开 Task，不显示错误。原来会在新代次里再读一次快照；Run now 的结果会打开 Task（如果快照里列着它）；失败会显示错误。测试：「a result that arrives in a newer generation is dropped: no refresh, no Task opened」「a failure that arrives in a newer generation shows nothing」。
2. 换代后总是换一个新页面：编辑器和草稿关掉，忙闲清零。原来只要两个代次之间渲染过一次清空后的快照，页面就已经卸载、重新挂载。真实 WebView 里新快照要再等一次原生消息，基本都会先渲染这一次。只有换代和新快照挤进同一批时，页面才会留着，而且 busy 一直卡到旧结果回来；jsdom 测试里就是这种情况。测试：「a new generation shows a page of its own: an open editor and its draft close」，以及第 1 条测试里的「新代次那一帧 Run now 就能点」。
3. 会话不可用时，确认「重置定时任务存储」不再发出，确认框显示恢复失败；原来照样发出。这来自 `useHostCommand` 的 `unavailable` 判断（§5.3）。页面上别的按钮在不可用时本来就禁用，只有 `ConfirmationNotice` 的确认按钮不看 `disabled`。测试：「store recovery confirmed after the session became unavailable is not sent」。
- 变异核对：`hooks.ts` 换回原来的 `commitScheduleMutation`，第 1、3 条的 3 个用例失败；去掉 `key`，第 1 条「Run now 就能点」和第 2 条失败。第一次做这个核对时测试占满了内存，原因和修法见下面「一次变异核对占满内存」。
- 行为测试的断言一行没改。现有测试只改了提交 5 里的 6 处请求方法名和一行模块加载（见「机制好不好用」第 4 条），以及边界测试的样例和上限。

**一次变异核对占满内存（12-12 23:26，已查清）**：去掉 `key` 做变异核对时，`node --test scripts/scheduled-tasks-host.test.mjs` 占到 21.6 GB，机器只剩 0.1 GB，另一个会话的 Zig 编译因此 OutOfMemory。
- 原因不在产品代码，在测试写法。那次运行里，编辑器按预期没有关，`waitFor(() => assert.equal(screen.queryByRole("dialog", …), null))` 每 50 ms 失败一次。`assert.equal` 失败时，Node 生成错误消息会以 `depth: 1000`、`getters: true` 展开实际值，而实际值是 jsdom 元素，展开会经它的 getter 走遍整个文档和 React fiber。
- 证据：在 1 GB 的 V8 堆上限加 2.5 GB 的外部看门狗下复现：
  - 原写法 7 秒涨到 4 GB 被杀，单独一次失败的 `assert.equal(element, null)` 也在约 1.5 秒内超过 2.5 GB；
  - 同一状态改为比较「有没有」，5 秒后按 `waitFor` 超时正常失败，81 次轮询之间 React 提交 0 次（没有渲染循环），峰值 370 MB。
- 修法：新测试里不把 DOM 元素交给断言，统一用 `assertNotShown(element, what)` 比较是否为 null。已并入提交 3；修好后在 HEAD 上 6/6 通过，两种变异下照样失败，峰值都不到 400 MB。
- 现有测试里同样的写法很多（单行的 `assert.equal(query…, null)` 约 426 处、16 个文件，`assert.equal(document.activeElement, …)` 67 处、9 个文件）。它们只在断言失败时才会这样，本 PR 不改，建议单独处理。之后的功能 PR 新写测试时不要比较 DOM 元素；跑可能失败的测试（比如变异核对）时设内存上限，并先确认没有别的 `zig`、`node --test` 在跑。

**渲染批次核对**（照 §10.7 的提交级对照）：本地探针不提交，放在共享笔记 `frontend-migration-1-commit-probe.test.mjs.txt`。它在整页 App 上用 React `Profiler` 记录每次提交时页面的状态：页面、加载态还是工作台，编辑器，保存中，Run now 是否禁用，确认框，行数，错误文字，当前 Task；同时记下读快照的次数。main 的树用 `git archive` 取出，和本分支交替跑：提交 3 之后各 3 次，提交 4 之后各 2 次。
- 9 个普通场景每次提交的序列和读快照次数都和 main 相同：进入页面、新建成功、新建超时、Run now 新建 Task、Run now 返回已列出的 Task、Run now 被拒、暂停、删除、重置存储。
- 不同的只有 2 个换代场景，就是上面的第 1、2 条。main 上，换代后回来的 Run now 结果打开了 Task 3，多读了 2 次快照；新建的失败在换代后显示错误，多读 1 次，而且换代后编辑器仍开着、显示保存中。本分支上两者都没有提交，读 0 次，换代时页面已经是新的。

**看到但没改的**（已记入 §13）：
- 「立即运行」不会打开它刚建的 Task。页面在 await 之后调的 `onOpenTask` 是点击那次渲染的闭包，「快照里有没有」用的是点击前的快照，刚建的 Task 不在里面，就直接返回了。探针：Run now 返回已列出的 Task 时跳到工作台；返回新建的 Task 时停在原页（main 和本分支一样）。本 PR 保持原样。

**迁移之后要做的**（12-12 用户定，不进本 PR；本 PR 合并后从最新 main 单独开一个小分支）：
- 在定时任务页点「立即运行」后，自动打开刚建好的 Task（用户原话「自动打开」）。
- 只在用户亲手点「立即运行」、并且 Host 确认已经建好 Task 之后才打开；到点自动触发的不抢焦点。
- 用 `NavigationActions.openTask` 打开，不另写跳转。
- Host 确认之前用户已经离开定时任务页的，不跳过去（不打断用户），在那个 PR 的正文里写明。
- 测试：点立即运行 → 打开新 Task；自动触发 → 不跳转。
- **12-13 已做**（`feat(renderer): open the Task that Run now started`，基于 main `e7a9e2ca`，MetaTeam #42453）：
  - 「Host 确认」指 Host 回复了新 Task 的 id，而且之后提交的视图列出了这个 Task；打开前看的是最新快照（`snapshotStore.get()`），不再看点击那次渲染的快照。
  - 「已经离开」按现有的导航状态判断：`NavigationActions.currentPlace()` 返回当前页面、设置是否开着、搜索是否开着，这三项和 App 里 `attachmentAudience` 跟踪的相同。App 每个位置只保留一个对象，任一项变了就换新对象，所以离开后又回来也算动过。`ScheduledTasks` 拿点击那次渲染时记下的位置和当前位置比较。另外，等待期间打开了这个页面自己的编辑器或历史的，也不跳。
  - App.tsx 增加 17 行，没有新增 `client.` 调用，R10 仍是 97。
  - 测试：容器 5 个，整页 3 个；4 个变异都被拦住。完整 `test:node` 共 1,936 个，1,926 通过、10 跳过、0 失败。

**和方案的差异**：

| 项 | 方案 | 实际 | 原因 |
|---|---|---|---|
| App.tsx 减少 | −60 | −62（7,642 → 7,580） | — |
| R10 | 按实际调低 | `App.tsx` 103 → 97 | 6 个定时任务命令 |
| 结构 | §4.3：页面自己调 hook，App 只剩几个 props | 组装组件 `ScheduledTasks` 加不变的视图 | 页面的 48 个用例经 props 驱动（见第 3 条，12-12 定本 PR 维持） |
| 类型化请求 | D13：搬到 `services/requests/` | 搬了，`services/requests/scheduled-tasks.ts`（提交 5） | 原先和 §10.2 第 1 条冲突，12-12 定为允许改调用名（见第 4 条） |
| `useSnapshot` | §4.2 有 | 没加，直接 `useStore(snapshotStore)` | 用不着别名 |
| 错误类 | §13：移到单独的模块 | `services/command-timeout.ts`，`client.ts` 转导出 | 调用方的导入路径不变 |
| R7 登记例外 | §13：PR 1 删 | 删了 | — |

**检查**（HEAD 为本节所在提交）：
- `npm run check`（wire 检查、`tsc --noEmit`、SDK 检查）：每个提交都通过。`npm run format:check`：通过。
- 渲染整个 App 的 8 个套件：提交 1–5 各跑一次，每次 501/501。
- 定时任务的套件：`scheduled-tasks` 52/52（每个提交都跑）；新文件 `scheduled-tasks-host` 6/6（提交 3 起）。
- 用到被挪动模块的测试：`bridge-client`、`attachment-receive`（超时类），`host-command`、`store-bindings`（提交 4 改了 `host-command.ts` 的类型），都通过。提交 5 上，边界、两个定时任务套件、`bridge-client`、`host-command` 和 8 个整页套件一起跑，627/627。
- 边界两个套件：真实源码树没有违规；R7 登记例外已清空；R10 的 `App.tsx` 上限等于实测的 97。
- 完整 `npm run test:node`（提交 5）：1,928 个用例，1,918 通过、10 跳过、0 失败，其中 6 个是新的 `scheduled-tasks-host`。是在看门狗下跑的：每个进程堆上限 2 GB，整个进程树的工作集超过 14 GB 就杀。实际峰值 8.6 GB，用时 102 秒。跑之前确认过没有别的 `zig`、`node --test` 在跑。
- `git diff --stat e58887f1..HEAD`：没有 CSS、`i18n/`、`contracts/`（含 `__fixtures__/`）、`build.zig`、Zig 文件的改动；DOM 结构不变（组装组件不渲染元素，加载态的 `<p>` 原样搬过去）。

### 10.9 功能迁移 2 实施记录：MCP（12-13，基于 main `5f89fcb9`）

**提交**（每个提交单独通过 `tsc`；改到 App.tsx、`services/` 或 MCP 的都跑了渲染整个 App 的 8 个套件和 MCP、Skill、定时任务的套件，见「检查」）：
1. `refactor(renderer): give the plugin pages one search query`：App 里的 `skillsQuery`、`mcpQuery` 每次都一起设成同一个值，合成一个 `pluginQuery`，两个页面收同一个值和 setter。
2. `refactor(renderer): move the MCP commands out of App`：纯搬动。17 个命令和 App 的刷新规则原样进 `features/mcp/hooks.ts`；`McpManagement.tsx`（组装）原样挂上页面；任务视图里安装卡片的内容进 `McpRunInstallations.tsx`，slot 仍由 App 决定。R10：97 → 80。
3. `refactor(renderer): run the MCP commands through useHostCommand`：改用新机制，加上三条代次语义差异和刷新规则的测试（新文件 `mcp-host`）。
4. `refactor(renderer): move the MCP requests into services/requests`：D13 的第二个命名空间 `services/requests/mcp.ts`。
5. 本节、§10.1 第 2 行、§10.3、§13。

**清点**（和 §10.1 的说法对照）：
- App 用到 17 个不同的 MCP `client.*` 方法。`captureMcpSecret` 有两处调用（页面存凭据、安装卡片存凭据），一共 18 个调用点。
- 不都是「提交然后刷新」，有三种刷新规则：
  - 改动，12 个调用点：安装卡片的取消和存凭据、验证并添加草稿、建 OAuth 服务器、改 stdio 和 HTTP 连接、改名、批准、存凭据、启停、允许的工具、删除。Host 存下了期望配置（结果带 `desiredGeneration` 且不是 `unchanged`）才等已提交视图，失败后也等。这就是原来的 `commitMcpMutation`。
  - 发布，3 个：测试连接、应用配置、刷新目录。任何结果之后都等，失败后也等。
  - 请求，3 个：探测草稿、发起授权、取消授权。都不等。
- MCP 没有命令栏反馈，App 里也没有它的代次比较，所以 App 的 39 处代次比较和 begin/settle 的数目都不变。
- 进行中状态都在页面里，App 里没有：`serverActionPending`、`savePending` 加 `saveOperation`、`draftProbePending`、`refreshPending`、`applyPending`、`cancelPending`，另有测试连接的请求状态。

**结构**：
- `McpPage.tsx`（视图）的 25 个 props 不变。
- `McpManagement.tsx`（组装）：用 `useStore(snapshotStore)` 读快照，用 `useHostSession()` 取 `generation`、`unavailable`，再调 `useMcpCommands()`；页面以 `key={generation}` 挂载。app 传 4 个 props：插件导航、加载页、搜索词和它的 setter。加载页 `PluginLoadingPage` 在 app 层，所以作为 slot 传进来；快照还没有 MCP 视图时组装组件显示它，原来是 App 里的 `snapshot.mcp ? … : …`。
- `McpRunInstallations.tsx`：一个 Run 下的安装卡片和「已拒绝」提示，原来是 App 的 `renderRunSupplement` 里那段 JSX。任务视图对 Task 的每个 Run 都调用这个 slot，所以命令放在每张卡片里（`useMcpInstallationCommands()`），只给属于这个 Run 的操作建实例。卡片的 key 是 `${generation}:${serverId}`。
- `hooks.ts`：窄端口 `Pick<BridgeClient, "mcp">`。三种刷新规则各一个 `useHostCommand` 实例，因为 `refresh` 是按实例给的选项。`settledValue` 同 §10.8：`settled` 给值，`failed` 抛原错误，`unavailable`、`busy` 抛错，`stale` 永不 settle。不用 `exclusive`：页面自己按区域上锁，各个锁的范围不同。
- `services/requests/mcp.ts`：`McpRequests`，18 个请求按命令名起名。多出来的 `createStdioServer` 产品代码没用，只有 `bridge-client` 测试调用；它属于同一个命名空间，一起搬了。`invoke` 多收一个可选的超时：探测草稿、验证并添加草稿、批准连接原来就不带命令超时，照旧。批准原来直接调 `bridge().invoke`，和超时为 0 的 `invoke` 完全相同。

**视图形态：沿用迁移 1 的做法**（§10.8 第 3 条：回调返回 Promise，页面自己管忙闲，按代次 key 重挂）。理由：
- 页面的忙闲不是一个值，是 6 个标志加测试连接的请求状态，各锁不同的区域（`mutationLocked`、`serverActionsLocked`、`refreshLocked`、`paneCloseLocked` 等）。`command.pending` 按实例算，要对上就得开 6 个实例，锁的组合仍要页面自己算。
- 保存和探测有「放弃」的语义：关掉面板时，`closePane` 立刻清掉 `savePending`、`draftProbePending`，并用 `saveOperation` 作废在途的结果，用户可以马上再开一次添加。`command.pending` 要等 Host 回复才会变；换成它，这个行为就变了。
- `mcp-page.test.mjs` 的 52 个用例全部经 props（`management` 和 `on*` 回调）驱动页面，改收 outcome 要改夹具。
- 页面的全部状态（面板、草稿、确认框、提示）都属于一个连接代次：命令带的 `expectedDesiredGeneration` 也是从这一代的快照读出来的。按代次 key 整页换掉，正好就是「新代次里没有旧结果、没有旧忙闲」。

**快照改从 store 读**：照 §10.8 核对过。MCP 页面的范围里 `taskId` 为 null，没有 `taskPage`，reducer 原样转交接纳的快照，所以 `mcp`、`mcpInstallation`、`capabilities` 和 store 里的是同一个对象，在同一批渲染。换代和安全失效时两边同时变成「没有 MCP 视图」，显示加载页。安装卡片的 slot 仍读 App 的快照：有 `taskPage` 时 reducer 会沿用旧的 `mcpInstallation` 对象，让 `renderRunSupplement` 在只改 Run 的更新里保持不变（`store.ts` 的注释写明了），这一点不动。

**插件页共用的搜索词**：§7 写的是「改为 PluginNavigation 持有 pluginQuery」，§4.3 写的是 App 里 `query={pluginQuery} onQuery={setPluginQuery}`。按 §4.3 做：`PluginNavigation` 在每个页面（和加载页）里各渲染一份，在 Skills 和 MCP 之间切换时会卸载，搜索词放在它里面，切页就丢了。所以由 app 层持有一个 `pluginQuery`，传给两个页面。原来的两个状态总是一起设成同一个值，合成一个之后，两个页面看到的搜索词不变。

**代次语义差异**（D9，逐条列出，每条都有测试，在 `scripts/mcp-host.test.mjs`）：
1. 换代后才回来的结果和失败，不再进页面或安装卡片：不刷新，不显示提示。原来会在新代次里再读一次快照，旧页面照样显示结果。测试：「a result that arrives in a newer generation is dropped: no refresh, nothing in flight」「a failure that arrives in a newer generation shows nothing」「an installation card in a newer generation has nothing in flight, and the old result shows nothing」。
2. 换代后总是换一个新页面：打开的表单、面板、确认框和草稿关掉，忙闲清零，标题重新取得焦点。原来只要两个代次之间渲染过一次清空后的快照，页面就已经卸载重挂，和现在一样；真实 WebView 里基本都会先渲染这一次。任务视图里的安装卡片原来就随 `TaskContent` 的代次 key 重挂，在 App 里没有差异；`McpRunInstallations` 自己也按代次给 key，不依赖外层。测试：「a new generation shows a page of its own: an open form and its draft close」，以及第 1 条测试里的「新代次那一帧不锁」。
3. 会话不可用时，命令不再发出，页面显示它对失败调用显示的内容。页面在不可用时本来就禁用了它的操作，只有两处不看 `disabled`：配置没有生效的两种横幅里的「Retry connection」（`disabled={applyPending}`），和等待授权时的「Cancel」（`disabled={cancelPending}`）。这两处原来照样发出。任务视图里的安装卡片在不可用时由 `TaskContent` 禁用。测试：「a retry asked after the session became unavailable is not sent」。
- 刷新规则也有测试：Host 存下改动后等已提交视图；`unchanged` 不等；失败后也等；刷新目录不管结果都等；取消授权不等；安装卡片的改动也等。
- 变异核对，都在 `mcp-host` 上跑，内存上限 4 GB，峰值都不到 420 MB：
  - `hooks.ts` 换回提交 2 的原写法：第 1、3 条的 4 个用例失败；
  - 去掉页面的 `key`：第 1 条「新代次不锁」和第 2 条失败；
  - 安装卡片的 key 去掉代次：安装卡片的换代用例失败；
  - 改动的刷新规则改成总是刷新：「unchanged 不等」失败；
  - 刷新目录改用改动的规则：「不管结果都等」失败；
  - 取消授权改用发布的规则：「取消授权不等」失败。
- 新测试判断「没有显示」时只比较有没有（`assertNotShown`、比较布尔值），不把 jsdom 元素交给断言（§10.8「一次变异核对占满内存」）。

**测试改动**（§10.2 允许的两类，PR 正文逐处列出）。行为测试的断言一行没改。
- 接线：`scheduled-tasks` 里 §10.3 标给 PR 2 的源码断言 `<McpPage…management={snapshot.mcp}` 改为读 `features/mcp/McpManagement.tsx`，另加一条，断言 App 的 MCP 路由挂的是 `<McpManagement`；`composer-submission` 的安装卡片用例改在 `McpRequests.prototype` 上打桩，多一行加载这个模块。
- 调用名（D13）：`bridge-client` 20 处，17 个方法名；`composer-submission` 1 处打桩名。
- 边界测试：R10 的 `App.tsx` 上限 97 → 80。

**和方案的差异**：

| 项 | 方案 | 实际 | 原因 |
|---|---|---|---|
| App.tsx 减少 | −200 | −184（7,597 → 7,413） | 提交 1 −6，提交 2 −178 |
| R10 | 按实际调低 | `App.tsx` 97 → 80 | 17 个 MCP 方法 |
| 结构 | §4.3：`McpPage` 自己调 hook，props 减到 3 个 | 组装组件 `McpManagement`（4 个 props），视图不变 | 见「视图形态」 |
| 命令 | §10.1：17 个，都是「提交然后刷新」 | 18 个调用点，三种刷新规则，三个实例 | 见「清点」 |
| 搜索词 | §7：`PluginNavigation` 持有 | App 持有一个 `pluginQuery` | 见「插件页共用的搜索词」 |
| 类型化请求 | D13 | `services/requests/mcp.ts`，18 个 | 多一个产品代码不用的 `createStdioServer` |
| §4.3 的行号 | `App.tsx:7210-7213`、`4833-4846` | 迁移前在 7126 起、4746–4759 | 以代码为准 |

**看到但没改的**（已记入 §13）：
- 「Retry connection」横幅按钮和授权的「Cancel」在会话不可用时仍显示为可点，现在点了会显示失败（差异 3）。不可用时要不要禁用它们，是页面的规则，本 PR 不改。

**留给后面 PR 的**：
- `settledValue`（「永不 settle」的约定）现在在定时任务和 MCP 的 `hooks.ts` 里各有一份。第三个用这种视图的功能（PR 3 的 Skill 管理页）来时，考虑移到 `services/react` 作为共享的适配。**12-13 已处理**：迁移 3 的第一个提交把它移到 `services/react/settled-value.ts`，过期结果改为用具名错误拒绝（§10.10）。

**检查**（HEAD 为本节所在提交）：
- `npm run check`（wire 检查、`tsc --noEmit`、SDK 检查）、`npm run format:check`：通过。
- 每个代码提交跑的定向批次，都在看门狗下（每个进程堆上限 2 GB，整个进程树的工作集超过 14 GB 就杀）：
  - 提交 1：8 个整页套件加 `mcp-page`、`skills-center`、`scheduled-tasks`，618/618，峰值 7.5 GB；
  - 提交 2：再加边界两个套件和 `mcp-configuration-input`，723/723，峰值 5.0 GB；
  - 提交 3：提交 2 的批次去掉 `mcp-configuration-input`、加上 `mcp-host`，725/725，峰值 5.0 GB；
  - 提交 4：再加 `bridge-client`、`attachment-receive`、`scheduled-tasks-host`、`mcp-configuration-input`，808/808，峰值 5.4 GB。
- 完整 `npm run test:node`（提交 4）：1,948 个用例，1,938 通过、10 跳过、0 失败，比 #543 合入后的 1,936 多的 12 个就是 `mcp-host`。在看门狗下跑，峰值 7.9 GB，用时 91 秒；跑之前确认过没有别的 `zig`、`node --test` 在跑。
- `git diff --stat 5f89fcb9..HEAD`：没有 CSS、`i18n/`、`contracts/`（含 `__fixtures__/`）、`build.zig`、Zig 文件的改动。DOM 结构不变：组装组件和 `McpRunInstallations` 不渲染元素，加载页、卡片和提示原样。

### 10.10 功能迁移 3 实施记录：Skill 管理页（12-13，基于 main `eeda0abe`）

**提交**（每个提交单独通过 `tsc` 和边界测试；测试批次见「检查」）：
1. `refactor(renderer): reject a stale Host command by name, from services/react`：12-13 用户定的过期语义（见下「过期结果改为具名错误」），定时任务和 MCP 两处改用共享实现。
2. `refactor(renderer): read the Skill scopes through useHostRead`：`useSkillScope`（输入框和管理页共用的 Skill 目录读取）改建在 `useHostRead` 上，搬进 `features/skills/hooks.ts`。
3. `refactor(renderer): move the Skill management page out of App`：管理页的命令、读取和目录刷新进 `features/skills`，改用 `useHostCommand`；三条代次语义差异的测试（新文件 `skills-host`）。R10：80 → 70。
4. `refactor(renderer): move the Skill requests into services/requests`：D13 的第三个命名空间 `services/requests/skills.ts`。
5. 本节、§10.1 第 3 行、§10.3、§10.9、§13。

**过期结果改为具名错误（12-13 用户定，提交 1）**：
- 原来定时任务和 MCP 的 `hooks.ts` 各有一份 `settledValue`，遇到 `stale` 返回一个永不结束的 Promise。两个页面都把忙闲清理放在 `finally` 里，过期时 `finally` 不执行，现在不出错全靠按代次 key 整页重挂（§13）。
- 改为 `services/react/settled-value.ts`：`settledValue` 遇到 `stale` 用 `StaleHostCommandError` 拒绝，照 `AbortError` 的做法用判断函数 `isStaleHostCommand` 认出它。类没有继承 `MetaWorkError`：那个基类的名字清单由 Zig 生成（`rendererOwnedErrorNames`），加名字要改 Zig；视图都会接住它，不会作为未处理的错误上报。
- 视图的 `catch` 遇到它直接返回，不显示错误，`finally` 照常执行：定时任务页的提交和各操作（「立即运行」不再打开 Task）；MCP 页的探测、保存、服务器改动、授权、测试连接、取消授权、刷新目录、应用配置，安装卡片的存凭据和取消。两处不只是 `finally`：MCP 测试连接的「测试中」请求状态不在 `finally` 里，过期时清掉；`mutateServer` 过期时按「没有发起」返回 `undefined`，删除后的关面板不会执行。
- 共享组件 `ConfirmationNotice` 不能导入 `services/`（R5），所以它的 `onConfirm` 多一种返回值：`undefined` 表示没有要显示的，结束忙闲、对话框保持原样。定时任务页的「重置存储」确认遇到过期时返回它。
- 按代次 key 重挂保留，它负责 D9「换代时丢弃草稿」，和清理是两件事。有 key 时用户看到的行为不变。
- 测试：在测试里用功能自己的 hook、不带 key 渲染定时任务页、MCP 页和安装卡片，检查换代后旧结果或旧失败回来时忙闲清零、不显示错误、不打开 Task（`scheduled-tasks-host` 3 个、`mcp-host` 3 个）；`host-command` 1 个，覆盖值、错误、具名拒绝和不可用。

**结构**：
- `SkillsPage.tsx`（视图）的 props 不变。
- `SkillsManagement.tsx`（组装）：用 `useStore(snapshotStore)` 读快照，用 `useHostSession()` 取 `generation`、`unavailable`，在「会话可用、已有快照、没有被覆盖层盖住」时读管理范围，再调 `useSkillManagementCommands()`；页面以 `key={generation}` 挂载。app 传 7 个 props：插件导航、加载页、搜索词和它的 setter、设置页是否盖住页面（`covered`）、目录刷新（见下）、「使用 Skill」。原来 App 里的 `snapshot.skillManagement ? … : 加载页` 也搬进来。
- `SkillReadFailure.tsx`：读取失败的提示和重试，原来是 App 的 `skillReadFailure()`，输入框和管理页共用，DOM 不变。
- `hooks.ts`：窄端口 `Pick<BridgeClient, "skills">`。`useSkillScope`（输入框由 app 调，管理页由组装组件调）、`useSkillManagementCommands`、`useSkillCatalogRefresh`。
- `services/requests/skills.ts`：`SkillRequests`，12 个请求按命令名起名。`readScope` 原来在 client 上有按读者排队的状态和「连接代次已变就返回 null」的判断，随它一起搬，client 把自己的连接代次以 getter 传进去。选导入和导出原来直接调 `bridge().invoke`，现在走超时为 0 的 `invoke`，和 MCP 的批准一样，完全相同。
- 输入框里的 Skill 目录不动：App 仍调 `useSkillScope("composer", …)` 再传给输入框，输入框的「刷新目录」仍在 App，只把调用名改成 `client.skills.refreshCatalog()`。

**视图形态：沿用迁移 1、2 的做法**（§10.8 第 3 条 a：回调返回 Promise，页面自己管忙闲，按代次 key 重挂）。理由：
- 页面的进行中状态不是一个值：导入、卸载、重试、导出共用 `busy`，启用另有 `enablementBusy`，导入还有自己的受众计数 `importAudience`（关对话框、离开页面就作废在途的选择结果并释放预览）。`command.pending` 按实例算，对不上这些区域，受众计数也替代不了。
- 页面在 `disabled` 变化时清掉忙闲和导入，在卸载时释放预览，这些都是页面自己的规则。
- `skills-center` 的用例全部经 props 静态渲染页面，`skill-import-interaction` 经整页 App 驱动，改收 outcome 要改夹具，又不换来行为上的好处。
- 页面的全部状态（对话框、预览、确认框、提示）都属于一个连接代次，按代次 key 换页正好是「新代次里没有旧结果、没有旧忙闲」。有了提交 1，不靠 key 时旧结果也会结束忙闲。

**目录刷新的状态仍由 app 持有**：
- 原来 App 里的 `skillRefreshRequest`（进行中、错误）跨页面保留：刷新途中离开 Skill 页再回来，仍显示「刷新中」、按钮仍禁用；失败提示也留着；`skillRefreshPending` 保证同时只有一个。换代时由中枢清掉。
- 放进组装组件的话，切页就卸载，这三点都会变（回来能再点一次，会并发两个刷新）。所以命令、状态和规则写在 `features/skills` 的 `useSkillCatalogRefresh`，由 app 调用、把结果传给页面，和输入框的 Skill 目录一样。代价是这份状态的实例挂在 App 的组件上。另一种做法是功能导出一个 provider 由 app 放在外壳上，机制更多，本 PR 不加。
- 换代：进行中用 `command.pending`（按代次记账）；错误记下它所在的代次，渲染时只显示当前代次的，和中枢在换代时清空是同一帧。
- 失败文字在失败时翻译好存下，和原来一样（之后切语言，提示仍是原来的语言）。

**刷新规则**（逐个核对 main `eeda0abe` 的 App 代码，新实现一致；`skills-host` 有测试）：

| 命令 | main 的写法 | 规则 | 新实例 |
|---|---|---|---|
| 安装、重新导入、卸载（含外部 Skill）、重试校验 | `commitSkillMutation`：`try { return await mutation(); } finally { await refreshCommittedView(); }` | 结果后、失败后都等已提交视图 | `{ refresh: true, refreshOnError: true }` |
| 启用、停用 | `setPersonalSkillEnabled`：调用后 `await refreshCommittedView()`，抛错时不等 | 结果后等，失败后不等 | `{ refresh: true }` |
| 选择导入、导出、读详情 | 直接调 client | 不等 | `{}` |
| 丢弃预览（`prepareSkillImport(…, null)`） | 直接调 client，页面 `.catch(() => {})` | 不等 | 不走 `useHostCommand`，照原样发出（见下） |
| 刷新目录 | `refreshSkillsPageCatalog`：在途或不可用就返回；结果后（接受与否）等，抛错后也等；不接受或抛错显示失败；`finally` 里同代次才清进行中、写错误 | 结果后、失败后都等；同时一个 | `{ exclusive: true, refresh: true, refreshOnError: true }` |

- 丢弃预览是释放 Host 为这次导入准备的东西，和 `useHostRead` 的 `release` 一样：之后没有要显示的东西，不需要代次判断；经 `useHostCommand` 的话，会话不可用时不发出，Host 就留着预览。所以照原样直接发。
- 管理范围的读取：main 是 `canReadSkills && route === "skills"`，`canReadSkills = !bridgeUnavailable && snapshotLoaded && !settingsOpen`。组装组件只在 Skill 页挂载，「已有快照」用 store 里的快照是否为空（和 `snapshotLoaded` 在同一个回调里变），「设置页盖住」由 app 传 `covered`。

**`useSkillScope` 改建在 `useHostRead` 上（提交 2）**：
- key 是读取目标（个人，或项目和它的 epoch）；读者版本变了就重读；释放用最后一次读取的 fence。和原来的受众比较、`dirty` 循环、释放订阅一一对应。
- 安全代次原来取渲染快照的 `securityEpoch`，现在取会话的（§10.7 要核对的那一点）。两者只在不读的时候不同：一个代次的第一份快照之前（快照占位 `"1"`，会话 `"0"`），以及安全失效之后、新快照之前（中枢清空快照和会话换安全代次在同一个回调里）。读取要求已有快照，所以每次读取带的安全代次和原来相同。用一个本地探针（不提交）在整页 App 上记录启动、进入 Skill 页、安全代次加一、读者版本加一这几步的每次读取和释放，main 和本分支对比，见「检查」。

**代次语义差异**（D9，逐条列出，每条都有测试，在 `scripts/skills-host.test.mjs`）：
1. 换代后才回来的结果和失败不再进页面，也不再等已提交视图。原来旧页面照样显示（只要没被卸载），而且会在新代次里再读一次快照。目录刷新原来已经按代次丢弃结果，但仍会在新代次里等一次已提交视图，现在不等。测试：「a result that arrives in a newer generation is dropped: no refresh, nothing in flight」「a failure that arrives in a newer generation shows nothing」「a catalog refresh that ends in a newer generation reads no committed view and shows nothing」。
2. 换代后总是换一个新页面：打开的导入关掉，预览由旧页面卸载时释放。原来只要两个代次之间渲染过一次清空后的快照（`skillManagement` 为空，显示加载页），页面就已经卸载重挂，和现在一样。测试：「a new generation shows a page of its own: an open import closes and its preview is released」，以及第 1 条测试里的「新代次的页面没有在途」。
3. Host 为已经过去的代次准备好的导入，由 hook 释放。原来旧页面的续体发现受众变了就释放；现在页面拿不到过期结果，改由 hook 在拒绝之前释放，Host 侧的效果相同。测试：「an import the Host prepared for an older generation is released, not shown」。
- 会话不可用时的判断（迁移 2 的差异 3）在这里没有能碰到的入口：不可用时管理范围不读，资产列表变空，打开的对话框随之关掉，刷新和导入按钮禁用，main 也是这样。
- 目录刷新的错误按代次显示，和中枢在换代时清空一致，不算差异；测试：「a catalog refresh failure belongs to its generation」。
- 不带 key 时：卸载的过期结果不会关掉对话框，忙闲照样结束；详情读取遇到过期结果会在当前代次重读，而不是一直显示「加载中」。测试：两个 `without the generation key` 用例。

**测试改动**（§10.2 允许的两类，PR 正文逐处列出）。行为测试的断言一行没改。
- 接线：`skills-center` 里 §10.3 标给 PR 3 的源码断言改为读 `features/skills/SkillsManagement.tsx`，另加一条，断言 App 的 Skill 路由挂的是 `<SkillsManagement`；`commitSkillMutation` 的刷新规则改成 `skills-host` 的行为测试。`composer-submission`、`skill-import-interaction`、`task-panel`、`run-error-report` 的整页夹具里，搬走的请求用 `"skills.<名字>"` 作键，循环把它们打桩到 `SkillRequests.prototype`，每个文件多一行加载这个模块。
- 调用名（D13）：`bridge-client` 8 处，7 个方法名；`composer-submission` 原型打桩 6 处、夹具键 1 处；`skill-import-interaction` 原型打桩 24 处、夹具键 2 处；`task-panel` 夹具键 3 处；`run-error-report` 夹具键 1 处。
- 边界测试：R10 的 `App.tsx` 上限 80 → 70。

**和方案的差异**：

| 项 | 方案 | 实际 | 原因 |
|---|---|---|---|
| App.tsx 减少 | −170 ~ −200 | −125（7,413 → 7,288） | 提交 2 −6，提交 3 −119。「使用 Skill」把 Skill 放进新任务草稿，牵涉输入框的草稿和导航，是跨功能协调（§7），约 30 行留在 App；目录刷新的状态由 app 持有（见上），加上组装组件的挂载约 15 行 |
| R10 | 按实际调低 | `App.tsx` 80 → 70 | 10 个管理页方法；`refreshSkillCatalog` 输入框还在用，提交 4 起记作 `client.skills` |
| 结构 | §4.3：页面自己调 hook | 组装组件 `SkillsManagement`（7 个 props），视图不变 | 见「视图形态」 |
| 进行中状态 | §6：归功能 | 目录刷新的状态由 app 调功能的 hook 持有 | 跨页面保留（见上） |
| 过期结果 | 迁移 1、2：永不 settle | 具名错误拒绝 | 12-13 用户定 |
| 共享组件 | 不动 | `ConfirmationNotice` 的 `onConfirm` 可以返回 `undefined` | 它不能认出过期错误（R5） |

**看到但没改的**：没有新的。§13 里 `settledValue` 那条已处理。

**检查**（HEAD 为本节所在提交）：
- `npm run check`（wire 检查、`tsc --noEmit`、SDK 检查）、`npm run format:check`：通过。`tsc` 和边界测试每个提交都单独过。
- 每个代码提交上跑的定向批次（8 个整页套件，加 `skills-center`、`scheduled-tasks`、`scheduled-tasks-host`、`mcp-page`、`mcp-host`、`mcp-configuration-input`、`host-command`、`host-read`、`bridge-client` 和两个边界套件，提交 3 起加 `skills-host`），在看门狗下（每个进程堆上限 2 GB，整个进程树的工作集超过 12 GB 就杀）：提交 1 808/808，峰值 8.6 GB；提交 2 808/808，峰值 5.2 GB；提交 3 823/823，峰值 5.6 GB；提交 4 见下面的完整运行。提交 4 上另跑过一次更宽的批次（再加 `store-bindings`、`attachment-receive`、`app-connection`、`output-action`、`task-approval-mode`、`updates-contract`、`user-feedback`），917 个里 5 个失败，都是新测试自己的写法（一处未处理的拒绝、Base UI 开关没有 `disabled` 属性、插件页的「Add」按钮要有插件导航才叫这个名字），已改，现有测试全部通过，峰值 5.8 GB。
- 变异核对，13 处，在 `skills-host`、`scheduled-tasks-host`、`mcp-host`、`host-command` 上跑，每个测试限时 60 秒，峰值 1.4 GB，全部被拦住：
  - `settledValue` 换回永不结束：10 个用例失败（不带 key 的 8 个、`host-command` 的具名拒绝、过期预览的释放）；
  - Skill 页去掉 key：「新代次换新页面」失败；
  - 定时任务页和 MCP 页去掉 key：只有「新代次那一帧就没有在途」和「草稿随换代丢掉」4 个失败，不带 key 的用例都通过，说明去掉 key 以后，旧结果回来时忙闲照样结束；和上一条合起来，就是「去掉 key 忙闲不卡住」靠的是提交 1，不是 key；
  - 改动规则失败后不等：「失败的重试也等」失败；启用规则失败后也等：「启用失败后不等」失败；请求规则改成要等：8 个失败；
  - 不释放过期的预览：对应用例失败；页面自己持有目录刷新：「目录刷新跨页面保留」失败；刷新失败不按代次：「失败属于它的代次」失败；详情遇到过期显示错误：「过期的详情在新代次重读」失败；
  - 视图把过期当失败显示：5 个不带 key 的用例失败；`ConfirmationNotice` 把 `undefined` 当失败：重置存储的不带 key 用例失败；测试连接过期后不清请求：对应用例失败。
- 安全代次探针（本地，不提交）：整页 App 上记录启动、进入 Skill 页、安全代次加一、读者版本加一这几步的每次读取和释放，main（`eeda0abe` 的 `frontend/src`）和本分支的序列逐条相同：`1 1 composer 个人` → 进 Skill 页 → `1 1 composer 释放`、`1 1 management 个人` → 安全代次 2 → `1 1 management 释放`、`1 2 management 个人` → 版本 2 → `1 2 management 个人`。
- 完整 `npm run test:node`（提交 4）：1,982 个用例，1,972 通过、10 跳过、0 失败；新增 22 个（`skills-host` 15、`scheduled-tasks-host` 3、`mcp-host` 3、`host-command` 1）。在看门狗下跑，峰值 8.9 GB，用时 100 秒；每次跑重型测试前都确认过没有别的 `zig`、`node --test` 在跑（Product PR 2a 的会话一直在分批跑 Zig 测试，都在它的空档里跑）。
- 测试和 `zig fmt` 在 worktree 下生成的 `.zig-cache`、`zig-pkg/` 用完已删。
- `git diff --stat eeda0abe..HEAD`：没有 CSS、`i18n/`、`contracts/`（含 `__fixtures__/`）、`build.zig`、Zig 文件的改动。DOM 结构不变：组装组件不渲染元素，`SkillReadFailure` 渲染原来那段 JSX。

### 10.11 功能迁移 4 实施记录：账号和更新（12-13，基于 main `868fc3ba`）

**提交**（每个提交单独通过 `tsc` 和边界测试；测试批次见「检查」）：
1. `feat(renderer): fence a Host command by the security epoch when asked`：`useHostCommand` 加选项 `fence: "securityEpoch"`（见「共享原语的补充」）。
2. `refactor(renderer): move the account commands out of App`：账号的命令、命令栏反馈和请求状态进 `features/account/hooks.ts` 的 `useAccountCommands`；进行中改为共享登记的 `account`、`account.cancel`；中枢里账号那一步改为快照 store 的同步监听。R10：70 → 64。
3. `refactor(renderer): move the update controls out of App`：更新命令纯搬动到 `useUpdateControls`。R10：64 → 58。
4. `refactor(renderer): move the account and update requests into services/requests`：D13 的第四、五个命名空间 `services/requests/account.ts`、`services/requests/updates.ts`。
5. 本节、§10.1 第 4 行、§10.3、§10.7 的指引、§13。

**结构**：
- `useAccountCommands(writeFeedback)`：账号的 6 个操作（登录、重试确认、刷新用量、退出、取消、打开充值页）、它们的命令栏反馈，以及反馈跨快照跟踪的请求状态（原 App 的 `accountFeedbackRequest`）。App 持有唯一的实例，把操作传给提供它们的视图：账号菜单、设置页、模型设置提示和对话框、任务里的充值提示。反馈要跟着用户的命令跨过多次快照，不管命令是从哪个视图发起的，所以实例挂在 App 上，和迁移 3 的目录刷新同理（§10.10）。
- 窄端口 `Pick<BridgeClient, "account">`、`Pick<BridgeClient, "updates">`。一个 `useHostCommand({ exclusive: true, fence: "securityEpoch" })` 实例跑 6 个账号操作：取消用 key `account.cancel`，其余用 `account`。
- **反馈写入口**：账号的反馈是一个跨快照的周期（发送中 → 已收到 → 观察快照里的结果；被拒；结果未知），不是 `useHostCommand` 的 begin/settle 成对反馈，所以不走命令栏端口。功能不能导入 `feedback-writer.ts`（R8），由 App 把反馈 store 的 `update` 作为端口 `AccountFeedbackWrite` 传进来，功能用 `stores/feedback-state.ts` 的纯转换写自己的条目。先例是 PR A 的 `AutomaticErrorReportsSetting`：功能声明需要的窄端口，由 app 接上。
- `useUpdateControls()`：原 App 里的 `updateControls` 对象原样搬来（见「更新」）。
- 视图（`AccountIdentity`、`SettingsPage`、`AboutSettingsContent`、`ModelSetupNotice`、`ModelSetupDialog`、`TaskContent` 的 `recharge`）的 props 和 DOM 都没变。设置页里账号反馈的显示（`accountFeedbackEntries`、关掉、诊断展开）是设置页的组合，仍在 App，归 PR 6。

**共享原语的补充（提交 1）**：
- main 在新代次和安全代次失效两种时候都清掉账号的进行中（`resetFeedbackContext` 和 `invalidateFeedbackSecurity` 都调 `resetAccountFeedback`），`feedback-interaction` 的「an old Account reply after security reset cannot release a newer Account busy slot」要的就是这一点。共享登记原来只按代次记账，安全代次变了，旧调用仍占着 key，直到它的回复回来。
- 做法：`useHostCommand` 的选项 `fence: "securityEpoch"`，表示这个实例的调用也属于开始时的安全代次。安全代次一变，结果为 `stale`，本实例的 `pending` 和它的 key 当帧不再计入，和新代次对所有调用的处理一样。登记的条目从 `(代次, key)` 改为 `(代次, 安全代次或 null, key)`；`useHostCommandPending` 读会话的安全代次。默认仍只按代次，`models.configuration` 不变（main 上 `executionBusy` 跨过安全代次失效）。
- 考虑过、没采用的：
  - 每次调用带一个中止信号，由功能在重置时触发：功能和原语都要多一套机制。
  - 重置时让传给 `run` 的 Promise 提前结束：登记要过几个微任务才撤，和重置不一定在同一次渲染。
  - 所有 key 都按安全代次记账：会改掉 `models.configuration` 的语义。
- 依据：`useHostRead` 的受众本来就是 `(key, 代次, 安全代次)`（§5.4），命令按需加上安全代次，和它对齐。
- 测试：`host-command` 新增 3 个（纯登记、按安全代次的调用、只按代次的调用跨过安全代次）；4 处变异都被拦住（不比较安全代次、观察方不带安全代次、选项被忽略、所有调用都按安全代次）。

**共享登记的读方**（逐一核对 main `868fc3ba`，现在都用 `useHostCommandPending`，由 App 读出后照旧传给视图）：

| key | 读方 | main 行号 | 现在 | §6 表 |
|---|---|---|---|---|
| `account` | 自动打开模型设置的 effect（条件和依赖） | 2202、2230 | 2118、2146 | 2280，有 |
| `account` | 模型设置提示 `ModelSetupNotice` 的 `disabled` | 5774 | 5531 | 6031，有 |
| `account` | 账号菜单 `AccountIdentity` 的 `disabled` | 6260 | 5986 | **漏了** |
| `account` | 设置页 `accountDisabled` | 6682 | 6404 | 6932，有 |
| `account` | 任务里的充值提示 `recharge.busy` | 6977 | 6693 | 7420，有 |
| `account` | 模型设置对话框 `ModelSetupDialog` 的 `disabled` | 7067 | 6783 | 7510，有 |
| `account.cancel` | 模型设置提示的 `disabled` | 5776 | 5533 | 6033，有 |
| `account.cancel` | 账号菜单的 `cancelDisabled` | 6261 | 5987 | 6518，**写成了「设置页」** |
| `account.cancel` | 设置页 `cancelDisabled` | 6684 | 6406 | 6934，有 |

发起方自己的互斥（`runAccountCommand` 2844、`openAccountRecharge` 2949、`cancelAccountOperation` 3191）改由 `useHostCommand` 的 `exclusive` 按 key 判断：打开充值页和其他操作共用 `account`，取消单独用 `account.cancel`，所以登录进行中仍能取消。

**快照接纳中枢里账号那一步**：
- 原来是 `onSnapshot` 里 `snapshotWriter.accept(next)` 之后的 `observeAccountFeedback(next.account, observed)`、`observed = true`。现在是 `useAccountCommands` 在 `useLayoutEffect` 里订阅 `snapshotStore` 的监听，在 `accept` 里同步执行，位置不变：快照已经接纳（之后等已提交视图的命令读到的就是它），在中枢后面的步骤和渲染之前。其他监听只安排渲染，谁先谁后不影响结果。代码里写明了依赖的顺序。
- 重置：原来在 `onGeneration`、`onSecurityInvalidated` 开头调 `resetAccountFeedback`。现在由同一个监听在 store 被清空时重置（序号加一，其余回到初值）。两个回调都会清空 store，位置从回调开头挪到 `snapshotWriter.clear()`，中间的代码都不读账号的请求状态。store 本来就为空时不会通知，这时也没有要重置的东西：命令要求会话可用，而会话要等下一份快照接纳之后才重新可用（推送的安全失效先 `onReady(false)`；读取里发现的安全失效和这份快照在同一次调用里接纳）；过期的续体在第一次检查时就返回，不写状态。
- 测试：`account-host`「a snapshot is observed as it is accepted, before any render; the first one quietly」（在 `act` 里接纳，当场看反馈已经写入、还没有渲染）；`feedback-interaction`「the account observes a snapshot as it is accepted, before the commit that shows it」（整页 App：反馈写入时 store 已经是这份快照，而同一份快照带来的任务行还没出现在 DOM 里）。
- 变异：监听换成渲染之后的 `useLayoutEffect` 或 `useEffect`，两个用例都失败。第一版整页用例用 `Profiler` 数提交，`useLayoutEffect` 的变异拦不住（`onRender` 在子组件的 layout effect 之后才调），改成在写入时看 DOM。

**刷新规则**（逐个核对 main `868fc3ba`，新实现一致；`account-host` 每条都有测试，变异核对见「检查」）：

| 命令 | main 的写法 | 规则 |
|---|---|---|
| 登录、重试确认、刷新用量、退出、取消：被接受 | `startCycle("received")`；`await refreshSnapshot()`，失败只在同一请求时清 `awaitingSync`；然后带播报观察最新快照 | 先显示「已收到」，再等已提交视图；等待失败归连接报告 |
| 同上：被拒 | `await refreshSnapshot().catch()`；不播报地观察；新周期，settle「选项已更新」或「被拒」 | 先等已提交视图，再显示被拒 |
| 同上：抛错（含超时） | settle「结果未知」并记下当时的观察；然后 `await refreshSnapshot().catch()` | 先显示「未知」，再等已提交视图 |
| 同上：请求已不是最新（新的账号命令、新代次、安全代次失效） | 每次 await 之后 `current()` 为假就直接返回 | 不刷新，不写反馈 |
| 打开充值页 | 只 settle 失败与否 | 不等已提交视图 |
| 更新：检查、打开下载、准备安装、取消安装、重启安装 | 结果后 `await refreshSnapshot()`，不吞错误 | 等已提交视图；等待失败就是操作失败（视图显示「未知错误」） |
| 更新：打开网站 | 直接返回 | 不等 |

账号的命令不用 `useHostCommand` 的 `refresh` 选项：被接受时要在刷新之前先显示「已收到」，抛错时要在刷新之前先显示「未知」，选项做不到这个顺序。刷新照原样写在调用里。

**视图形态**：
- 账号：§10.8 第 3 条的两种都不贴。这些视图本来就不持有账号的忙闲，也不 await 结果，只收 `disabled` 和无返回值的回调；结果显示在命令栏和设置页的反馈里。所以视图不改：忙闲来自共享登记的 key（相当于 b 的「忙闲用命令的 pending」，只是跨了实例），回调仍是 `() => void`。不按代次 key 重挂：视图不持有属于某个代次的命令状态，登记本身按代次和安全代次记账。
- 更新：纯搬动，`useUpdateActions` 保持原来的形态（回调返回 Promise，视图自己管进行中和错误，`generation` 或 `disabled` 一变就重置），也就是 a。
- `settledValue`：账号没有 await 命令结果的视图，过期结果在功能自己的序号检查里丢掉，不会到视图；更新这次不走 `useHostCommand`（见下），所以没有要处理的过期结果。

**代次语义差异**（D9）：**没有**，行为测试的断言一行没改。账号原来就是 §5.2 第 3 种写法：自己的序号加反馈 epoch，新代次和安全失效都重置，过期的续体在刷新之前就返回。新实现保留功能自己的序号（第 4 类：取消会让进行中的登录续体作废），忙闲改由登记按同样的边界记账。核对过的结构变化，都不改用户看到的行为：
1. 重置从回调开头挪到 `snapshotWriter.clear()`（见上）。
2. 观察在 `accept` 里随监听执行，原来紧跟在它后面（见上）。
3. 命令结束时撤登记，比原来的 `finally` 晚几个微任务，和原来在同一批渲染里。
4. 「会话不可用」看最近一次提交的会话，原来看渲染时的闭包；从事件处理器调用时相同（§10.7）。
5. 取消前的「账号是否提供取消」用 `useStore(snapshotStore)` 读，原来读 App 渲染的快照。每次渲染两者相同：reducer 把 `account` 原样传过去，换代和安全失效后 App 用占位快照（`actions.cancel` 为 false），store 为空也按 false。

**更新：纯搬动**。App 里的 `updateControls` 对象（`disabled`、`generation` 和 6 个命令）原样搬进 `useUpdateControls`，`bridgeUnavailable`、`bridgeGeneration`、`refreshSnapshot` 换成同一个会话的 `unavailable`、`generation`、`refresh`。规则一条没改，没有走 `useHostCommand`（会带来 D9 差异，见「留给后面 PR 的」）。`account-host` 新增 1 个用例钉住搬过来的规则，5 处变异都被拦住。

**测试改动**（§10.2 允许的两类，PR 正文逐处列出）。描述用户可见行为的断言一行没改。
- 源码断言（§10.3 标给 PR 4 的）：
  - `frontend-boundaries`「timed-out mutations resync…」：去掉 `cancelAccountOperation` 的两条，改成 `account-host` 的行为测试；超时那条守的是 App 里通用的 `reconcileCommandTimeout`（`47cc66bf` 加的），不属于账号，留在 App。
  - `account-panel`：「opening Account settings has no hidden catalog mutation」（`client.refreshAccountCatalog` 已经不存在，原断言是空的）删掉，改成 `feedback-interaction` 的整页行为测试「opening Account settings sends no account command」；「Execution commands never enter the Account busy or error scope」的第一条随 `runAccountCommand` 改读 `features/account/hooks.ts`（否则搬走后它就是空的），第二条仍读 App、归 PR 5。
- 接线：`feedback-interaction` 多加载 `stores/feedback.ts`、`stores/snapshot.ts`（新用例用）和 `services/requests/account.ts`；`feedback-interaction`、`model-setup` 的打桩循环把 `"account.<名字>"` 键打到 `AccountRequests.prototype`。
- 调用名（D13）：
  - `bridge-client` 4 处：`client.refreshAccountSummary`、`openAccountRecharge`、`beginLogin`、`retryAccountRefresh` → `client.account.refreshSummary`、`.openRecharge`、`.beginLogin`、`.retryRefresh`；
  - `updates-contract` 6 处：`client.checkUpdates`、`openUpdateDownload`、`openUpdateWebsite`、`prepareUpdateInstall`、`cancelUpdateInstall`、`restartToInstallUpdate` → `client.updates.check`、`.openDownload`、`.openWebsite`、`.prepareInstall`、`.cancelInstall`、`.restartToInstall`；
  - `feedback-interaction` 夹具键 2 处（`beginLogin`、`retryAccountRefresh` → `account.beginLogin`、`account.retryRefresh`）；
  - `model-setup` 夹具键 2 处（`beginLogin`、`cancelAccountOperation` → `account.beginLogin`、`account.cancelOperation`），原型打桩 1 处（`BridgeClient.prototype.retryAccountRefresh` → `AccountRequests.prototype.retryRefresh`）。
- 边界测试：R10 的 `App.tsx` 上限 70 → 58。
- 新测试 16 个：`account-host`（新文件）11 个，`host-command` 3 个，`feedback-interaction` 2 个；删掉 `account-panel` 的源码断言用例 1 个。

**和方案的差异**：

| 项 | 方案 | 实际 | 原因 |
|---|---|---|---|
| App.tsx 减少 | −340 ~ −370 | −284（7,288 → 7,004） | 提交 2 −256，提交 3 −28。设置页里账号反馈的显示（约 40 行）是设置页的组合，归 PR 6；App 读两个 key 再传给视图的接线留着 |
| R10 | 按实际调低 | `App.tsx` 70 → 58 | 6 个账号方法、6 个更新方法 |
| §6 表的读方 | `account` 5 处、`account.cancel` 2 处 | `account` 6 处、`account.cancel` 3 处 | 表里漏了账号菜单的 `disabled`；`account.cancel` 的「设置页（6518）」其实是账号菜单 |
| 共享登记 | 按代次 | 可选地按安全代次 | 见「共享原语的补充」 |
| 反馈 | §5.3：经命令栏端口 begin/settle | 账号反馈经 App 传入的 `update` 端口 | 账号反馈是跨快照的周期，不是成对的 begin/settle |
| 中枢里账号的重置 | 没写 | 随快照 store 清空 | 见「快照接纳中枢里账号那一步」 |
| 更新 | 改用 `useHostCommand` | 纯搬动 | 主会话说明：这部分只做纯搬动，规则一条不改 |
| §10.3 `frontend-boundaries:586` | 整条在 PR 4 | 取消的两条改行为测试，超时那条留在 App | 超时那条不是账号的 |

**留给后面 PR 的**：
- 更新命令改走 `useHostCommand` 和 `settledValue`。会带来两条 D9 差异，要随那个 PR 列出并配测试：会话不可用时不发出；换代后才回来的结果用具名错误拒绝，`useUpdateActions` 的 `catch` 要认出它。
- 设置页里账号反馈的显示（`accountFeedbackEntries`、关掉、诊断）随 PR 6 交给账号功能导出的 section。**12-13 已做**：`features/account/AccountSettings.tsx`，关掉经 `AccountCommands.dismissFeedback`，见 §10.13。
- `AccountFeedbackWrite` 给的是整个反馈 store 的 `update`。反馈 store 以后如果按功能给写入口，可以收窄到账号自己的条目。
- `account-panel:607` 的第二条（`runExecutionCommand(() => client.createCustomProvider`）仍归 PR 5。账号的端口只有 `account` 命名空间，类型上已经碰不到模型命令。

**检查**（HEAD 为本节所在提交）：
- `npm run check`（wire 检查、`tsc --noEmit`、SDK 检查）、`npm run format:check`：通过。`tsc` 和边界测试每个提交都单独过。
- 每个代码提交上跑的定向批次，都在看门狗下（每个进程堆上限 2 GB，整个进程树的工作集超过 12 GB 就杀）：
  - 提交 1：8 个整页套件，加 `host-command`、`host-read`、`host-session`、`store-bindings`、`scheduled-tasks-host`、`mcp-host`、`skills-host`、`frontend-boundaries`、`new-task-model-selection`、`account-panel`：639/639，峰值 4.67 GB；
  - 提交 2：8 个整页套件，加 `account-host`、`account-panel`、`account-menu`、`updates-contract`、`new-task-model-selection`、`app-connection`、`host-command`、`host-session`、`store-bindings`、两个边界套件、`scheduled-tasks-host`、`mcp-host`、`skills-host`：782/782，峰值 4.99 GB；
  - 提交 3：8 个整页套件，加 `account-host`、`account-panel`、`account-menu`、`updates-contract`、`new-task-model-selection` 和两个边界套件：677/677，峰值 4.34 GB；之后加的更新用例单独跑 `account-host`，11/11；
  - 提交 4：提交 2 的批次，加 `bridge-client`、`attachment-receive`、`host-read`：853/853，峰值 4.78 GB。
- 变异核对 20 处，全部被拦住。每次只跑相关的一两个文件，每个进程堆上限 2 GB；这些文件不变异时在看门狗下峰值 0.2–0.6 GB。
  - 共享原语 4 处：不比较安全代次、观察方不带安全代次、选项被忽略、所有调用都按安全代次。
  - 账号 11 处：监听换成渲染后的 layout effect、换成 effect；清空 store 时不加序号、不重置 `observed`；取消改用 `account`；只按代次；取消不看账号是否提供；抛错时先刷新后显示「未知」；被拒时不刷新；打开充值页也刷新；被接受时先刷新后显示「已收到」。
  - 更新 5 处：刷新失败被吞掉、准备安装不刷新、打开网站也刷新、`disabled` 不跟会话、下载带错版本。其中「打开网站也刷新」第一次是靠 30 秒超时才失败的，已把断言挪到 await 之前，现在 15 ms 失败。
- 完整 `npm run test:node`（提交 4）：1,997 个用例，1,987 通过、10 跳过、0 失败。比 #545 合入后的 1,982 多 15 个：新增 16 个，删掉 1 个源码断言用例。在看门狗下跑，峰值 7.45 GB，用时 96 秒。另一个会话在循环跑 `zig build test-mcp-interop`，每次跑重型批次前都确认过它没在跑；完整运行开始时它恰好又启动了一次，两边重叠了一段，没有失败。
- 完整运行在 worktree 下生成的 `.zig-cache`、`zig-pkg/` 用完已删。
- `git diff --stat 868fc3ba..HEAD`：没有 CSS、`i18n/`、`contracts/`（含 `__fixtures__/`）、`build.zig`、Zig 文件的改动。DOM 结构不变：视图和它们的 props 没改，App 渲染的 JSX 只是回调换成了功能 hook 的函数。

### 10.12 功能迁移 5 实施记录：模型（12-13，基于 main `b24125ea`）

**提交**（每个提交单独通过 `tsc` 和边界测试；测试批次见「检查」）：
1. `refactor(renderer): share the custom model declaration through stores/`：`features/settings/model-declaration.ts` 原样移到 `stores/`；编辑自定义模型的输入输出类型（`ModelEditPart`、`CustomModelEditInput`、`CustomModelEditResult`）从 `CustomModelsSettings.tsx` 原样移到新的 `stores/custom-model-edit.ts`。理由见「共享层」。
2. `refactor(renderer): move the model commands out of App`：纯搬动。模型的命令、进行中、反馈和模型设置对话框进 `features/models/hooks.ts`；`app/edit-custom-model.ts` 移到 `features/models/`。新测试文件 `models-host` 钉住 main 的规则。R10：58 → 51，`app/edit-custom-model.ts` 出表。
3. `refactor(renderer): run the model commands through useHostCommand`：配置命令经 `settledValue` 交给视图，推理强度改用 `useHostCommand`；三条代次语义差异的测试。
4. `refactor(renderer): move the model requests into services/requests`：D13 的第六个命名空间 `services/requests/models.ts`。
5. 本节、§10.1 第 5 行、§10.3、§13。

**清点**（核对 main `b24125ea` 的 App 代码）：
- 模型的请求一共 13 个，都在 Host 命名空间 `metawork.models` 下。App 用到 7 个：目录刷新、重置、建自定义 Provider、建内置 Provider、删模型、测模型、推理强度。编辑模型另经 `app/edit-custom-model.ts` 用 3 个（改地址、换 API Key、替换模型）。`updateBuiltinProviderBaseUrl`、`removeCustomProvider`、`addCustomModel` 产品代码没用，只有 `bridge-client` 测试调用，属于同一个命名空间，一起搬了。
- `runExecutionCommand`（PR D 的试点，§10.7）有 7 个调用点：目录刷新（`runModelSetupAction("refresh")`，模型设置提示和任务里「Retry model refresh」两处入口）、重置、建自定义 Provider、建内置 Provider、改模型、删模型、测模型。
- 推理强度 `setModelReasoningEffort` 是手写的：自己的 `reasoningEffortPending`，没有代次判断，换代不清进行中。
- 模型设置：对话框的 4 个状态（打开、本窗口已处理、焦点回退、输入法组合中）、`modelSetupHandled`、4 个派生（`hasReadyModels`、`customProvidersAvailable`、`setupNotice`、`customModelsNotice`）、3 个函数、输入法监听和自动打开的 effect、提示和对话框的渲染。
- 不在本 PR 的：`selectModelForTask`（Task 的模型选择，登记 key `task:<id>`，归 PR 10；12-14 PR 10 只把它的忙闲换成 `task:<id>`，命令仍在 App，归 PR 15，见 §10.17）；输入框的模型 props（`modelLabel`、`modelOptions`、`modelEditable`、`onSelectModel` 等，归 PR 15）；`new-task-model-selection.ts`、`task-model-selection.ts`。

**结构**：
- `useModelConfiguration(feedback)`：7 个配置命令共用一个 `useHostCommand({ exclusive: true, refresh: true, refreshOnError: true })`，都带 key `models.configuration`，和 `runExecutionCommand` 一样。视图要的回调形状不变（`Promise<boolean>`，改模型返回编辑结果）。重置要的快照修订号、改模型要的模型视图仍由 App 从它渲染的快照传进来（`resetStore(snapshot.revision)`、`saveCustomModel(snapshot.models, input)`）：设置页还是 app 层的组合页（D8），这两个值和原来是同一份。
- `useReasoningEffort()`：一个 `useHostCommand({ exclusive: true, refresh: true, refreshOnError: true })`，反馈走 HostProvider 的命令栏端口（`feedback` 选项）。不进共享登记（§6：只在功能内部用）。
- `useModelSetup(input)`：对话框状态、派生、自动打开，以及 3 个 `disabled` 规则（对话框、两种提示），里面用 `useHostCommandPending` 读 `account`、`account.cancel`、`models.configuration`。App 在原来 `hasReadyModels` 的位置调用它，两个 effect 在 App 的 effect 顺序里位置不变。输入（App 的快照、新任务的模型状态、请求的模型、页面、设置和搜索是否打开、删除确认、输入框草稿、Host 设置）都是原来 effect 读的那些值，依赖表逐个相同。草稿以泛型传入（`draft` 和 `draftHasContent`），因为 `composerDraftHasContent` 在 `features/composer`，模型功能不能导入（R3）；effect 照旧以草稿对象本身为依赖，在同一个位置调用判断函数。
- `ModelSetupNotices`（`features/models/ModelSetup.tsx`）：渲染 App 原来放在输入框 `modelNotice` 里的两种提示，DOM 不变。
- 留在 App 的：`runModelSetupAction`（提示按钮的分派：登录、取消、重试确认走账号，选模型聚焦输入框，「Models」打开设置，「Schedules」切页面，只有「refresh」是模型命令），属于跨功能协调（§7）；`openSettings` 里「打开设置时结束模型设置」的两行；通知跳转时关掉对话框（`modelSetup.hide()`）；快捷键和旧凭据提示读 `modelSetup.open`；设置页模型那一节的接线和它的 `executionDisabled`（归 PR 6）。
- 窄端口：`Pick<BridgeClient, "models">`；`editCustomModel` 收 `Pick<ModelRequests, 3 个方法>`，所以 `edit-custom-model` 测试的假 client 不用改。
- 命令栏反馈：目录刷新的反馈是在命令发出**之前** begin 的（见「刷新规则」），不能用 `useHostCommand` 的 `feedback` 选项（它在 busy、unavailable 时不 begin），所以 App 把反馈 store 的 `begin`/`settle` 作为端口 `ModelFeedback` 传进来，和 PR 4 的 `AccountFeedbackWrite` 同理（R8）。

**共享层**：`declareImageInput`（`model-declaration.ts`）和编辑的输入输出类型，设置页的自定义模型表单（`features/settings`）和模型功能的编辑（`features/models`）两边都要用。R3 连类型导入也拦，两个功能互相导入都不行，所以放进 `stores/`，按 §3.4「2 个以上使用方留在 stores/」，先例是 `stores/model-setup.ts`（app、models、scheduled-tasks、settings 共用）。这是过渡位置：PR 6 让设置页的模型那一节由模型功能导出后，表单、`model-connection.ts`、这两个模块都属于模型功能，可以搬回 `features/models`。考虑过、没采用的：
- 把表单和 `model-connection.ts` 现在就搬进 `features/models`，设置页改收一个 slot：这是 PR 6 的事，`composer-controls` 经设置页 props 驱动表单的十几个用例都要改接线。
- 两边各写一份类型（结构相同，tsc 在 App 接线处核对）：同一个形状两份定义；`declareImageInput` 是运行时函数，复制不了。

**共享登记 `models.configuration` 的读方**（逐一核对 main `b24125ea`）：

| 读方 | main 行号 | 现在 | §6 表 |
|---|---|---|---|
| 自动打开模型设置的 effect（条件和依赖） | 2119、2147 | `features/models/hooks.ts:428`、`:456` | 2281，有 |
| 模型设置提示（输入框 `modelNotice`）的 `disabled` | 5532 | `hooks.ts:482`（`noticeDisabled`） | 6032，有 |
| 自定义模型不可用提示（输入框 `modelNotice`）的 `disabled` | 5548 | `hooks.ts:486`（`customModelsNoticeDisabled`） | 6048「输入框」，有 |
| 设置页 `executionDisabled` | 6405 | `App.tsx:6192` | 6933，有 |
| 模型设置对话框的 `disabled` | 6783 | `hooks.ts:476`（`disabled`） | 7510，有 |

5 处都在表里，没有漏的。`account`、`account.cancel` 在模型设置里的读方（自动打开 2118/2146、提示 5531/5533、对话框 6783）随 `useModelSetup` 搬进功能，仍用 PR 4 的 key；App 里其余的读方（账号菜单、设置页、充值提示）不动。发起方只有 `useModelConfiguration`。

**刷新规则**（逐个核对 main `b24125ea`，新实现一致；`models-host` 每条都有测试）：

| 命令 | main 的写法 | 规则 | 新实现 |
|---|---|---|---|
| 重置、建自定义 Provider、建内置 Provider、删模型、测模型 | `runExecutionCommand`：`useHostCommand` 的 `refresh`、`refreshOnError`，key `models.configuration`，`exclusive` | 结果后（接受与否）、失败后都等已提交视图，再回答；等待失败归连接报告；同一时刻一个 | 同一个实例，同样的选项和 key |
| 改模型 | `runExecutionCommand(async () => editCustomModel(…))` | 编辑每一步之后等一次已提交视图（不吞错，读不到就再等一次，仍读不到按「结果未知」结束），最后整体再等一次 | `edit-custom-model.ts` 未改，同一个实例 |
| 目录刷新 | 先 `beginOperationFeedback("models:catalog")`，再 `runExecutionCommand`，`.then` 里 settle：接受为空，否则「catalog_failed」 | 同上，反馈在命令发出前 begin，所以会话不可用或另一个配置命令在途时也显示失败 | 照原样写在调用里（`useHostCommand` 的 `feedback` 选项做不到这个顺序） |
| 推理强度 | 在途、不可用或模型没有强度选项就返回；begin；调用；`await refreshSnapshot().catch()`；settle；`finally` 清进行中 | 结果后、失败后都先等已提交视图，再显示；失败带诊断 | `useHostCommand` 的 `refresh`、`refreshOnError`、`exclusive` 和 `feedback`：顺序相同（调用 → 等视图 → settle → 撤进行中） |

推理强度失败时的诊断：main 用渲染快照的安全代次，`feedback` 端口用命令开始时会话的安全代次。命令只在会话可用时发出，那时两者相同（§10.7「会话的新字段」：只在第一份快照之前不同，那时会话不可用）。

**视图形态**：§10.8 第 3 条的 a。
- 设置页（重置的确认框）和自定义模型表单（建、改、删、测）都是「回调返回 Promise、视图自己管忙闲」：表单有 `pending`、`dialogVersion`（关掉对话框就作废在途结果）、改模型的部分成功（`savedParts`）和「需要复核」，确认框由共享组件 `ConfirmationNotice` 管忙闲。这些是视图自己的规则，`command.pending` 替代不了。
- 表单原来就按代次 key 挂载（设置页 `modelContext={bridgeGeneration}`），换代整个表单换新，正好是 D9 的「新代次里没有旧草稿、旧忙闲」。
- `composer-controls` 经设置页 props 驱动表单的用例都不用改夹具。
- 过期结果统一用 `settledValue`：视图的 `catch` 用 `isStaleHostCommand` 认出它，直接返回、不显示错误，`finally` 照常结束忙闲。表单的 4 处（建、改、删、测）和设置页重置的 `onConfirm`（返回 `undefined`，§10.10 给 `ConfirmationNotice` 加的约定）。
- 模型设置的提示和对话框不 await 结果，只收 `disabled` 和回调，忙闲来自共享登记，和 PR 4 的账号视图一样，不用按代次 key。

**代次语义差异**（D9，逐条列出，每条都有测试，在 `scripts/models-host.test.mjs`）：
1. 换代后才回来的配置命令结果（建、改、删、测、重置）不再交给视图：用 `StaleHostCommandError` 拒绝，视图不显示，忙闲结束；新代次那一帧 `models.configuration` 已经不在途。原来回答 `false`（改模型回答旧编辑的结果）：不按代次 key 的重置确认框会显示「重置失败」；表单原来就按代次 key 重挂，真实应用里看不到差异。测试：「a configuration answer that arrives in a newer generation is not the view's」「an edit of a user-added model that ends in a newer generation is rejected as stale」，以及 5 个 `without the generation key` 用例（重置、删除、测试、添加、改模型）。
2. 换代后才回来的推理强度结果不再在新代次里等已提交视图，也不 settle 反馈；新代次一开始就没有在途，可以马上再选。原来 `reasoningEffortPending` 一直卡到旧结果回来，然后在新代次里读一次视图。测试：「a reasoning effort that ends in a newer generation is dropped, and a choice can be made at once in the new one」。
3. 换代后才结束的目录刷新不 settle 反馈。原来用旧 token settle「失败」，而换代时 App 已经重置了反馈（epoch 加一），写不进去，所以用户看到的一样。测试：「a catalog refresh that ends in a newer generation reads no committed view and settles nothing」。
- 会话不可用时：配置命令原来回答 `false`，现在 `settledValue` 抛错，视图都按失败显示，文字相同（`ConfirmationNotice` 抛错时显示同一个 `failureMessage`）；推理强度原来和现在都不发出、不显示。不算差异。

**变异核对**，17 处，都在 `models-host` 上跑（M09 另加 `model-setup`），每个测试限时 30 秒，看门狗峰值都不到 0.9 GB，全部被拦住：
- 配置命令：过期仍回答 `false`、改模型过期不拒绝、目录刷新过期也 settle、去掉 `exclusive`、去掉 `refresh`、去掉 `refreshOnError`、不带 key、目录刷新在 busy 时不显示失败；
- 推理强度：去掉 `exclusive`、去掉 `refreshOnError`、换回自己的进行中状态（换代不清）、过期后仍等视图；
- 视图：表单的建、改、删、测四处和设置页重置，各自把过期当失败显示。
- 第一次跑「改模型过期不拒绝」时变异本身有语法错误（整个文件没跑起来），改成有效的写法重跑，被拦住。

**测试改动**（§10.2 允许的两类，PR 正文逐处列出）。描述用户可见行为的断言一行没改。
- 源码断言：
  - `account-panel`「Execution commands never enter the Account busy or error scope」：读 App 的第二条（§10.3 标给 PR 5）删掉，改成 `models-host` 的行为测试（见 §10.3）；第一条的正则从 `client\.(?:refreshModelsCatalog|…)` 改为 `client\.models\.`（请求随 D13 搬进 `client.models`，原正则列的方法名在 client 上已经不存在，留着就成了空断言）；不再读 App，删掉 `appSource`。
  - `architecture-boundaries`「Product Models owns custom providers independently of Account」：`apiKey: string` 改读 `services/requests/models.ts`（§10.3 原表漏了这条）。
- 接线（只改路径）：`edit-custom-model` 改从 `features/models/` 加载；`bridge-client`、`composer-controls`、`edit-custom-model` 改从 `stores/` 加载 `model-declaration.ts`。
- 调用名（D13）：`bridge-client` 15 处，13 个方法（`resetModelsStore`、`setModelReasoningEffort` 改名为 `resetStore`、`setReasoningEffort`，其余加上 `models.`）；`composer-submission` 打桩 2 处（`refreshModelsCatalog`、`setModelReasoningEffort` → `ModelRequests.prototype` 上的 `refreshCatalog`、`setReasoningEffort`，各多一行加载模块）；`model-setup` 夹具键 1 处（`models.refreshCatalog`，循环把 `models.` 打到 `ModelRequests.prototype`）、打桩 1 处（`resetModelsStore` → `resetStore`），多一行加载模块。
- 边界测试：R10 的 `App.tsx` 上限 58 → 51，`app/edit-custom-model.ts` 那一项删掉。
- 新测试：`models-host` 15 个（main 规则 6 个，D9 9 个）。

**和方案的差异**：

| 项 | 方案 | 实际 | 原因 |
|---|---|---|---|
| App.tsx 减少 | −450 ~ −580 | −277（7,004 → 6,727） | 提交 2 −273，提交 3 −4。设置页模型那一节的接线（约 20 行，PR 6）、输入框的模型 props（PR 15）、`selectModelForTask`（PR 10）、`runModelSetupAction` 的跨功能分派（约 35 行，§7）仍在 App；新增 hook 调用约 20 行 |
| R10 | 按实际调低 | `App.tsx` 58 → 51；`app/edit-custom-model.ts` 3 → 出表 | App 的 7 个模型方法；编辑的 3 个随文件搬走 |
| `edit-custom-model.ts` | §3.3：进 `features/models/hooks.ts` | `features/models/edit-custom-model.ts` | 独立的纯函数，测试按路径加载它，只改路径 |
| 共享模块 | 没写 | `stores/model-declaration.ts`、`stores/custom-model-edit.ts` | 见「共享层」，PR 6 后可搬回（**12-13 已搬回** `features/models`，§10.13） |
| 目录刷新的反馈 | §5.3：经命令栏端口 | 经 App 传入的 `begin`/`settle` 端口 | 要在命令发出前 begin，见「结构」 |
| 结构 | §4.3：视图自己调 hook | 设置页仍由 App 组合，传 hook 的结果 | 设置页是 app 层组合页，PR 6 再改 |
| §10.3 `new-task-model-selection:270` | 5 或 15 | 15 | 输入框的模型 props 本 PR 不动 |

**看到但没改的**（已记入 §13）：
- 任务里的「Retry model refresh」按钮只在会话不可用时禁用，不看 `models.configuration`。另一个配置命令在途时（比如设置页里正在建 Provider，关掉设置后点它），刷新不会发出，命令栏却显示「模型目录刷新失败」。输入框里同样的「重试」按钮在途时是禁用的。main 上就是这样，本 PR 照原样保留。
- 改模型是多个 Host 命令（改地址、换 Key、替换模型）组成的一次编辑，每步之间等已提交视图。编辑中途换代时，后面的步骤仍会在新连接上读视图，读得到就继续发下一步（靠 Host 的修订号 CAS 保证不会改错）；`useHostCommand` 只能丢掉最终结果，管不到中间步骤。main 上就是这样。
- `metaskProvider`（§13 第一条）在 App 里输入框的模型 props 那一段，本 PR 没搬到，仍未使用。

**留给后面 PR 的**：
- PR 6：设置页模型那一节（重置确认框、`credentials_retained` 提示、`CustomModelsSettings`、`model-connection.ts`）由模型功能导出，`executionDisabled` 和这几个回调的接线离开 App；`stores/model-declaration.ts`、`stores/custom-model-edit.ts` 随之搬回 `features/models`。**12-13 已做**：`features/models/ModelSettingsContent.tsx`（视图）和 `ModelSettings.tsx`（接线），两个模块在 `features/models/`，见 §10.13。
- PR 15：输入框的模型 props 和 `new-task-model-selection:270` 的源码断言；`metaskProvider`。

**检查**（HEAD 为本节所在提交）：
- `npm run check`（wire 检查、`tsc --noEmit`、SDK 检查）、`npm run format:check`：通过。`tsc` 和边界测试每个提交都单独过。
- 每个代码提交上跑的定向批次，都在看门狗下（每个进程堆上限 2 GB，整个进程树的工作集超过 12 GB 就杀），每个测试限时 180 秒：
  - 提交 1：边界两个套件、`edit-custom-model`、`bridge-client`、`composer-controls`：288/288，峰值 0.87 GB；
  - 提交 2：8 个整页套件，加 `models-host`、`edit-custom-model`、`account-panel`、`account-host`、`account-menu`、`new-task-model-selection`、`task-model-selection`、`composer-controls`、`bridge-client`、两个边界套件、`host-command`：893/893，峰值 4.7 GB；
  - 提交 3：再加 `scheduled-tasks-host`、`mcp-host`、`skills-host`：946/946，峰值 5.66 GB；
  - 提交 4：提交 2 的批次，加 `attachment-receive`、`updates-contract`：932/932，峰值 5.03 GB（第一次跑出 `architecture-boundaries` 读 `client.ts` 的那条源码断言失败，改读新文件后重跑）。
- 完整 `npm run test:node`（提交 4）：2,012 个用例，2,002 通过、10 跳过、0 失败。比 #547 合入后的 1,997 多 15 个，就是 `models-host`。在看门狗下跑（上限 14 GB），峰值 7.82 GB，用时 93 秒；跑之前确认过没有别的 `zig`、`node --test` 在跑。
- `npm run check`、`format:check` 在 worktree 下生成的 `.zig-cache`、`zig-pkg/` 用完已删（删前确认里面没有 junction）。
- `git diff --stat b24125ea..HEAD`：没有 CSS、`i18n/`、`contracts/`（含 `__fixtures__/`）、`build.zig`、Zig 文件的改动。DOM 结构不变：`ModelSetupNotices` 渲染原来那段 JSX，视图的 props 没改。

### 10.13 功能迁移 6 实施记录：设置页（12-13，基于 main `d4ad0f4c`）

**提交**（每个提交单独通过 `tsc` 和边界测试；测试批次见「检查」）：
1. `refactor(renderer): move the Settings page to app/settings`：纯搬动。`features/settings/SettingsPage.tsx` 原样移到 `app/settings/`，只改导入路径。
2. `refactor(renderer): give the Settings section views to their features`：纯搬动 9 个文件（见「结构」），`features/settings/` 不再存在。两个过渡文件 `stores/model-declaration.ts`、`stores/custom-model-edit.ts` 搬回 `features/models`（§10.12「共享层」；§13 没有这两个文件的条目，§10.12 的两处已标为已搬回）。
3. `refactor(renderer): compose the Settings page from the features' sections`：外壳只收 slot；各 section 的视图和接线归各自的功能；App 只渲染 `<Settings>`，传它独有的东西。新测试文件 `settings-host`。R10：51 → 46。`transition-compatibility.md` 里 T4 那一行改指 `app/settings/Settings.tsx` 的 `legacyImport`。
4. `refactor(renderer): move the instructions requests into services/requests`：D13 的第七个命名空间 `services/requests/instructions.ts`。
5. 本节、§10.1 第 6 行、§10.3、§10.11 和 §10.12 的「留给后面 PR 的」、§13。
6. `refactor(renderer): read and save the global instructions through the Host session`（12-13 主会话审查后补）：全局指令的读改走 `useHostRead`、存改走 `useHostCommand`，五条 D9 差异各配测试；本节和 §13 一起更新。见「全局指令接上共享原语」。

**结构**（D8：外壳在 app，section 归功能）：

| 位置 | 归属 | 视图（props 驱动） | 组装（读会话、共享登记、store） | App 传进来的 |
|---|---|---|---|---|
| 外壳 | app | `app/settings/SettingsPage.tsx` | — | 打开时的焦点目标、关闭 |
| 组合 | app | — | `app/settings/Settings.tsx`：把各功能的 section 放进外壳的 slot | 见下 |
| 通用：显示语言 | app（locale 由 `app/provider.tsx` 装上） | `app/settings/GeneralSettings.tsx` | — | — |
| 通用：旧凭据导入（T4） | legacy-import | `LegacyImportSettingsRow`（不变） | — | 这一行本身：T4 守卫只许 App 导入它（`transition-compatibility.md`） |
| 通用：自动工作目录 | workspaces（Host 命名空间 `metawork.workspaces`） | `features/workspaces/AutomaticWorkspaceRootSetting.tsx` | 状态 `useAutomaticWorkspaceRootSetting`（同一文件），命令 `features/workspaces/hooks.ts` 的 `useAutomaticWorkspaceRootCommands`，都由组合页调用 | — |
| 通用：自动错误报告 | feedback | `features/feedback/AutomaticErrorReportsSettings.tsx` | — | 开关的值和 setter（App 的 `useFeedbackReports`） |
| 账号 | account | `features/account/AccountSettingsContent.tsx`；用量 `AccountUsageSummary.tsx`、`AccountUsageHeatmap.tsx`、`account-summary-format.ts` | `features/account/AccountSettings.tsx`：账号反馈的显示、关掉、诊断，`disabled`、`accountDisabled`、`cancelDisabled` | App 持有的 `useAccountCommands` 实例 |
| 模型 | models | `features/models/ModelSettingsContent.tsx`：重置确认框、`credentials_retained` 提示、`CustomModelsSettings.tsx`（`model-connection.ts`、`model-declaration.ts`、`custom-model-edit.ts`） | `features/models/ModelSettings.tsx`：`executionDisabled`、`modelContext`、6 个回调 | App 持有的 `useModelConfiguration` 实例 |
| 全局指令 | instructions（新功能，Host 命名空间 `metawork.instructions`） | `features/instructions/GlobalInstructionsSettings.tsx`：收读取的状态 `file` 和 `save` | `features/instructions/GlobalInstructions.tsx`（按代次和安全代次给编辑器 key）和 `hooks.ts` 的 `useGlobalInstructions`（读走 `useHostRead`，存走 `useHostCommand`，提交 6） | — |
| 归档 | tasks | `features/tasks/ArchivedTasks.tsx` | `features/tasks/ArchivedTaskSettings.tsx`：每个 Task 的本地反馈诊断，`synchronized` | 任务列表的状态和命令（查询词、进行中、错误、恢复、删除，归 PR 10） |
| 关于 | account | `AboutSettingsContent`（已有，不变） | — | App 的 `updateControls`、`openExternalLink` |

- 外壳只剩：对话框、返回、导航、当前是哪一节、切节后标题的焦点和滚动、Esc。它不导入任何功能，section 都是 slot：`general`、`account`、`models`、`about` 放在外壳的标题下；`instructions` 和 `archived` 自带标题（原来就是这样），`instructions` 是一个收标题 ref 的函数，外壳切到这一节时聚焦它。
- 组合页 `Settings`（App 渲染的就是它）收 App 独有的东西：App 渲染的快照、账号和模型命令的唯一实例、更新控制、任务列表的归档状态和命令、T4 那一行、自动错误报告的开关、外部链接、焦点目标和关闭。它自己只读会话的 `unavailable`（自动工作目录那一行的 `disabled`）。
- 各功能的组装组件读自己要的：会话（`useHostSession`）、共享登记（`useHostCommandPending`）、反馈 store（`useStore(feedbackStore)`）。原来这些值由 App 读出再经 props 传下来；现在同一个 Context、同一个 store，在同一次提交里渲染。
- 视图都还是 props 驱动，测试经 `scripts/test-support/settings-page.mjs` 把原来的一组 props 分给外壳和各视图（见「测试改动」）。

**归属怎么定的**：§7 和 §10.1 列了 section，没写全局指令和自动工作目录归谁。按 D13 的 owner（Host 命名空间）定：
- 全局指令走 `metawork.instructions`，没有现成的功能拥有它，新建 `features/instructions`（编辑器、组装组件、`hooks.ts`）。
- 自动工作目录走 `metawork.workspaces`，归 `features/workspaces`（PR 8 的 owner）。这个命名空间有 10 个请求，本 PR 只用到 3 个，请求先留在 `client.ts`，功能的端口写 `Pick<BridgeClient, 3 个方法>`，PR 8 把命名空间整个搬进 `services/requests/`。
- 「隐私与诊断」里的自动错误报告开关不在任务说明的清单里。它是 `features/feedback` 的设置（`FeedbackReports` 的 `AutomaticErrorReportsSetting`），放在外壳里就是外壳持有功能的内容，所以一起交给 feedback，只是搬 JSX。
- 显示语言属于 app：locale 由 `app/provider.tsx` 装上，没有功能拥有它。

**自动工作目录那一行的状态挂在组合页上**：
- 原来「进行中」「失败」两个状态和三个按钮的 ref 在 `SettingsPage` 里，整页开着就一直在：选目录的命令在途时切到别的节再切回来，按钮仍显示进行中的文字、仍禁用，失败提示也还在。
- 如果放进这一行自己，切节就卸载，回来能再点一次，同时发出两个命令。所以状态和规则写在 workspaces 的 `useAutomaticWorkspaceRootSetting`，由组合页调用，生命期和原来一样是整页。和迁移 3 的目录刷新同理（§10.10）。
- 测试：`settings-host`「an automatic workspace root command stays in flight while another section shows」；变异「状态挂在这一行」被拦住。
- 换代的 effect 原来在外壳里排在三个外壳 effect 之后，现在在外壳的父组件里，子组件的 effect 先跑，相对顺序不变。

**快照从哪里读**：组合页收 App 渲染的快照（props），不改读 `snapshotStore`。换代和安全失效后 store 是空的，App 用占位快照，设置页照样开着、显示占位内容；改读 store 就得另给一份占位。账号、模型、自动工作目录、归档、关于读的字段都和原来是同一个对象。

**设置页的打开、关闭、焦点恢复**：`settingsOpen`、`settingsFocus`、`settingsRestoreFocus`、`openSettings`、`closeSettings` 都留在 App，归 PR 9（导航）。组合页只收 `focusTarget` 和 `onBack`，和原来外壳收的一样。
- §10.3 的 `frontend-boundaries:287`（现在在 `:1030`，「Settings is a full content overlay that preserves the App mount」）：读外壳的几条（`role="dialog"`、`aria-modal`、返回、导航图标的顺序、没有工作区设置）随外壳改读 `app/settings/SettingsPage.tsx`；读 App 的四条（`settingsOpen` 的 `useState`、`settingsRestoreFocus` 的 ref 和焦点恢复、`overlay={ settingsOpen ?`）守的是导航状态，本 PR 不搬，照样成立，留给 PR 9。

**账号反馈的显示**（PR 4 留下的，§10.11）：
- 原来 App 读反馈 store，筛出 `audience.scope === "account"` 且没关掉的条目，渲染成 `FeedbackNotice`；关掉时直接写反馈 store，再把焦点放回 `#settings-account h2`；诊断展开在有账号诊断时显示。
- 现在在 `features/account/AccountSettings.tsx`：读同一个 store，关掉经 `AccountCommands.dismissFeedback(key, cycle)` 写，它用的就是 `useAccountCommands` 已经拿着的写入端口（App 传进去的反馈 store 的 `update`），和原来调用的是同一个函数。账号条目只有账号功能写（6 处，都在 `features/account/hooks.ts`），关掉自己的条目也是它的事。

**代次语义差异**（D9）：提交 1–5 **没有**；提交 6 给全局指令带来五条，见「全局指令的代次语义差异」。描述用户可见行为的断言一行没改。
- 账号、模型用的仍是 App 持有的同一个实例，规则不变。
- 自动工作目录是纯搬动，没有改走 `useHostCommand`（改了会带来 D9 差异，见 §13，归 PR 8）。
- 提交 1–5 里核对过的结构变化，都不改用户看到的行为：
  1. 会话（`unavailable`、`ready`、`viewSyncFailed`、`generation`）和共享登记（`account`、`account.cancel`、`models.configuration`）原来由 App 读出经 props 传下来，现在由各组装组件读：同一个 Context、同一份登记，在同一次提交里渲染。
  2. 反馈 store 原来由 App 读，现在由账号和归档的组装组件读：同一个 store，`useStore` 在写入方的批次里渲染（§10.7）。
  3. 全局指令的 `{ read, save }` 原来在 App 里按 client 记忆，提交 3 挪到指令这一节里按 client 记忆。编辑器只在这一节打开时挂载，挂载时本来就读一次；client 在 `HostProvider` 的生命期里不变，两者都不会多读。（提交 6 改成 `useHostRead` / `useHostCommand`，见下。）
  4. 自动工作目录那一行的换代 effect 换了组件，相对顺序不变（见上）。
  5. 语言选项的 `useMemo` 从外壳移到通用分区，纯计算。

**全局指令接上共享原语**（提交 6，12-13 主会话审查要求）：`features/instructions` 是本 PR 新建的功能，§10.1 后面没有哪个 PR 再接手它；原样搬过去，它一开始就带着 §13 记的缺陷。所以这次就接上：
- 读走 `useHostRead`：受众是（key、代次、安全代次），换代或换安全代次后旧结果当帧不再显示、在新的受众里重读。这一代第一份快照之前安全代次是 `"0"`，key 为 null，不读，编辑器显示加载中；拿到安全代次再读，免得在 `"0"` 和真正的安全代次上各读一次。同一代次、同一安全代次里会话暂时不可用（视图同步失败）不改 key，不重读，草稿保留。
- 重读（读取失败和冲突里的「Reload」）用 `retry`。原来重读时编辑器先显示加载中，结果到了再替换；`useHostRead` 重读期间仍给上一次的结果，所以 hook 记下发起重读时的那次结果，在它被替换之前报告加载中。每次读取包一层新对象，编辑器据此认出「来了一次新的读取」，替换正文、草稿和提示。
- 存走 `useHostCommand({ fence: "securityEpoch" })`，结果经 `settledValue` 交给编辑器；过期结果用 `StaleHostCommandError` 拒绝，编辑器的 `catch` 用 `isStaleHostCommand` 认出它，直接返回，`finally` 照常结束「保存中」。按安全代次划界，是因为它保存的是那个安全代次读到并显示的文件（和 PR 4 账号命令的 `fence` 同理）。
- 编辑器 `GlobalInstructionsSettings` 改收 `file`（读取的状态）和 `save`，不再自己读；组装组件 `GlobalInstructions` 按 `${generation}/${securityEpoch}` 给它 key，换代或换安全代次就是一个新编辑器。

**全局指令的规则**（逐条核对 main `d4ad0f4c`，新实现一致；`settings-host` 和 `global-instructions-settings` 有用例）：

| 操作 | main 的写法 | 新实现 |
|---|---|---|
| 读 | 编辑器挂载时读一次；不等已提交视图 | `useHostRead`，同一受众读一次；不等已提交视图 |
| 重读 | 先显示加载中，结果替换正文、草稿、提示；失败显示读取失败 | 同上（见上「重读」） |
| 保存、覆盖 | 直接调用；不等已提交视图；结果写进编辑器，冲突给出 Host 的修订号，抛错显示「保存失败」；不互斥，编辑器的「保存中」挡住第二次 | `useHostCommand`，不 `refresh`、不 `refreshOnError`、不 `exclusive`；结果处理不变 |

**全局指令的代次语义差异**（D9，逐条列出，每条都有测试，在 `scripts/settings-host.test.mjs`）：
1. 换代（重连）后重读文件：旧正文、草稿、提示和「保存中」当帧一起换掉，编辑器显示加载中，拿到新安全代次后读。原来重连后不重读，旧编辑器原样留着。测试：「a new generation reads the global instructions again; the old text, draft and notice go at once」。
2. 安全代次变了也一样：重读，旧草稿和提示当帧丢掉。原来什么都不变。依据：`renderer-bridge-contract.md` §2（第 39 行）新安全代次清除旧 Host 正文，只有自定义模型表单跨代次保留草稿；文件是否含已知凭据（`contains_credential`）也按 Host 当时持有的凭据判断。测试：「a new security epoch reads the global instructions again; the old draft and notice go at once」。
3. 换代后才回来的读取结果不显示。原来只看编辑器自己的序号（只在重读和卸载时加一），照样显示。测试：「a read of the global instructions that answers in a newer generation is not shown」。
4. 换代或换安全代次后才回来的保存结果不显示、不改编辑器；不带 key 时「保存中」照常结束。原来显示「已保存」、冲突或失败，并把文本写进编辑器。测试：「a save of the global instructions answered in a newer generation shows nothing」，以及两个 `without the generation key` 用例（换代、换安全代次）。
5. 这一代第一份快照之前不读，编辑器显示加载中。原来打开这一节就读。测试：「the global instructions are not read before the generation's first snapshot」。
- 会话不可用时，保存经 `useHostCommand` 不发出、抛错；但编辑器的保存和覆盖按钮在不可用时本来就禁用，碰不到，不算差异。
- 结构上的一处不同，不算 D9：冲突提示里的「Reload」在重读途中再点一次，原来后一次读取作废前一次；现在前一次照常回来、先结束等待，后一次再替换。两次读的是同一个文件，最后显示的都是后一次的结果。

**新测试**（`scripts/settings-host.test.mjs`，提交 3 的 16 个加提交 6 的 9 个，共 25 个）：在一个不连 Host 的 `HostProvider` 下渲染 App 用的组合页 `Settings`，账号和模型的命令用真实的 hook 实例，钉住离开 App 的接线：
- 自动工作目录：Host 应用了的改动等已提交视图，取消不等；失败也等，等完才显示失败；会话不可用时不发出、直接答 `false`；命令在途时切节再回来仍在途。
- 全局指令：经 Host 读和存（存带读到的修订号），打开这一节之前不读，读和存都不等已提交视图；会话不可用时编辑器禁用。提交 6 加：读取失败后「Reload」再读；重读等 Host 回答期间显示加载中、不显示旧正文，回答后替换正文并清掉冲突提示；以及上面五条 D9 的用例（换代、换安全代次、迟到的读取、迟到的保存带 key 和不带 key 两种、第一份快照之前不读）。
- 模型：重置带快照的修订号；别的视图发起的配置命令在途时这一节禁用；会话不可用时禁用；换代后表单换新（打开的对话框关掉）。
- 账号：只显示账号自己的反馈，关掉后焦点回到这一节的标题；只有账号的条目带诊断时才显示诊断；`account` 在途或会话不可用时操作禁用；`account.cancel` 在途时取消禁用。
- 归档：每个 Task 只显示它自己的本地反馈的诊断；会话不可用时显示未同步。
- 判断「没有显示」都比较布尔值，不把 DOM 元素交给断言；等待都用 `waitFor`（上限 5 秒，`renderer-testing-library.mjs`）。

**变异核对**，21 处，都在 `settings-host` 上跑（每个测试限时 30 秒，每个进程堆上限 2 GB）：
- 自动工作目录 5 处：不可用时照样发出、应用后不等视图、取消也等视图、失败后不等视图、状态挂在这一行而不是整页；
- 全局指令 2 处：编辑器不看会话、存的两个参数对调；
- 模型 4 处：不看 `models.configuration`、表单不按代次 key、重置带错修订号、不看会话；
- 账号 8 处：关掉后不聚焦标题、关掉的条目照样显示、别的受众的条目也显示、任何受众的诊断都显示、不看 `account`、取消不看 `account.cancel`、不看会话、`dismissFeedback` 什么都不写；
- 归档 2 处：非本地反馈的诊断也显示、不看会话。
- 第一轮 19 处被拦住，2 处漏掉：「模型不看会话」没有用例，补了「the Models section waits for the session」；「关掉后不聚焦标题」被外壳切节时的聚焦掩盖，用例改成先等切节的聚焦落定、再把焦点放到关掉按钮上。另外「不可用时照样发出」让那个用例去等一个永不结束的回复，后面 12 个用例跟着失败，改成先看有没有发出、再等结果。补完重跑这 3 处，都只拦住对应的那一个用例。
- 提交 6 另做 15 处，在 `settings-host` 和 `global-instructions-settings` 上跑（同样的限时和堆上限）：
  - 整体换回 main 的写法（挂载时直接读一次、直接存、编辑器不按代次 key）：五条 D9 的 7 个用例失败；
  - hook 7 处：第一份快照之前就读、重读不等待、重读不再读、存不按安全代次划界、存等已提交视图、读取失败不报告、第一份快照之前不显示加载中；
  - 编辑器 4 处：过期的保存当失败显示、新的读取不换草稿、新的读取不清提示、等待读取时仍显示编辑器；
  - 组装组件 3 处：不按代次 key、key 不带安全代次、不看会话。
  - 第一轮 14 处被拦住；「key 不带安全代次」漏掉：用例在保存后又输入了一次，「已保存」提示被输入本身清掉了，换安全代次时本来就没有提示可看。改用冲突提示（输入不会清它），重跑「不按代次 key」「key 不带安全代次」两处，都被拦住。

**测试改动**（§10.2 允许的两类，PR 正文逐处列出）。描述用户可见行为的断言一行没改。
- 路径（提交 1、2）：
  - 外壳：`account-menu`、`account-panel`、`composer-controls`、`models-host` 改从 `app/settings/` 加载；`architecture-boundaries` 读 `app/settings/SettingsPage.tsx`；`frontend-boundaries` 的「Settings is a full content overlay」读 `app/settings/SettingsPage.tsx`，T4 守卫的合成违规样例改用 `app/settings/SettingsPage.tsx` 这个路径和它会写的导入。
  - 账号用量：`account-heatmap`、`account-panel` 改从 `features/account/` 加载 `AccountUsageHeatmap.tsx`、`account-summary-format.ts`。
  - 模型：`architecture-boundaries`、`composer-controls` 读 `features/models/CustomModelsSettings.tsx`；`bridge-client`、`composer-controls`、`edit-custom-model` 从 `features/models/` 加载 `model-declaration.ts`；`composer-controls`、`edit-custom-model` 从 `features/models/` 加载 `model-connection.ts`。
  - 全局指令：`global-instructions-settings` 改从 `features/instructions/` 加载。
- 接线（提交 3）：
  - 新文件 `scripts/test-support/settings-page.mjs`：返回一个组件，收原来外壳的那一组 props，按 `Settings.tsx` 的组法分给外壳和各功能的视图（自动工作目录的状态同样挂在整页）。`account-menu`、`account-panel`、`composer-controls`、`models-host` 各改 2 行：加载这个辅助、用它代替原来的 `SettingsPage`。它们的 `createElement(SettingsPage, {…})` 和断言都没动，`composer-controls` 经设置页 props 驱动表单的十几个用例也一样。
  - `architecture-boundaries`「Product Models owns custom providers independently of Account」：拼在一起检查的设置页源码多加 `features/models/ModelSettingsContent.tsx`（模型那一节从外壳搬到了这里），断言不变。
  - 边界测试：R10 的 `App.tsx` 上限 51 → 46。
- 调用名（D13，提交 4）：只有新文件 `settings-host` 里 2 个（`instructions.readGlobal`、`instructions.saveGlobal`）；现有测试没有调用这两个方法。
- 接线（提交 6，编辑器不再自己读）：
  - `global-instructions-settings` 的 `editor()` 辅助：原来直接渲染编辑器、传 `actions`；现在在一个不连 Host 的 `HostProvider` 下渲染组装组件 `GlobalInstructions`，测试给的 `read`、`save` 作为 `client.instructions.readGlobal`、`saveGlobal`，会话从代次 "1"、安全代次 "1" 开始就绪。多加载 `HostProvider`、`AppConnection`（在原型上打桩 `start`、`stop`），导入多了 `act` 和 `mock`。8 个用例的内容一行没动。
  - `scripts/test-support/settings-page.mjs`：`globalInstructions` 原来直接作为编辑器的 `actions`；现在由夹具里的小组件把它的 `read` 变成编辑器要的读取状态（打开这一节读一次，重读再读），`save` 照传。只有 `composer-controls`「Settings lists Global instructions after Models and opens the editor from it」用到它，用例没动。
- 新测试：`settings-host` 25 个（提交 3 的 16 个，提交 6 的 9 个）；提交 6 另在提交 3 的「the Instructions section reads and saves the global instructions through the Host」里加了两条：打开这一节之前没有读取、读和存都不等已提交视图（这个用例是本 PR 新写的）。

**和方案的差异**：

| 项 | 方案 | 实际 | 原因 |
|---|---|---|---|
| App.tsx 减少 | −250 | −139（6,727 → 6,588），都在提交 3 | 方案估的「`SettingsPage` 的 JSX 约 190 行」是 PR 4、5 之前的；到 `d4ad0f4c` App 里这个元素是 138 行，换成 31 行的 `<Settings>`，另删全局指令 9 行、自动工作目录 15 行、账号反馈条目 6 行、`executionBusy` 1 行。App 仍传归档的任务列表状态（PR 10）、T4 那一行、账号和模型命令的实例 |
| R10 | 按实际调低 | `App.tsx` 51 → 46 | 全局指令 2 个、自动工作目录 3 个 |
| 结构 | §7：外壳移到 `app/settings/`，各 section 由功能导出 | 外壳 `SettingsPage`、组合页 `Settings`、通用分区 `GeneralSettings` 都在 `app/settings/`；每个功能一个 props 驱动的视图加一个组装组件 | 视图保持 props 驱动，现有测试只改接线 |
| 全局指令、自动工作目录 | 没写归属 | instructions（新功能）、workspaces | 按 D13 的 owner，见「归属怎么定的」 |
| 自动错误报告开关 | 没提 | feedback | 同上 |
| 自动工作目录的请求 | D13 随功能 PR 搬 | 留在 `client.ts` | 命名空间 10 个请求，PR 8 整个搬 |
| 类型化请求 | D13 | `services/requests/instructions.ts`，2 个 | 命名空间整个搬了 |
| 打开、关闭、焦点恢复 | §10.3：D、6 | 留在 App | 导航，归 PR 9 |
| 全局指令的读写 | 没写 | 提交 6 接上 `useHostRead` / `useHostCommand`，五条 D9 差异 | 新功能，§10.1 后面没有 PR 接手（主会话审查要求） |

**看到但没改的**（已记入 §13）：
- 全局指令的读和存不按连接代次过滤：换代后才回来的读取结果或保存结果照样显示（编辑器自己的序号只在重读和卸载时加一）；client 在 `HostProvider` 的生命期里不变，重连后编辑器也不重读。保存靠修订号 CAS，不会写错文件。**提交 6 已处理**（见「全局指令接上共享原语」）。
- 自动工作目录的三个命令不走 `useHostCommand`：换代后才回来的失败，只要 Host 的根目录代次没变，就照样显示「命令失败」。归 PR 8，和 `metawork.workspaces` 搬进 `services/requests/` 一起，按 D9 列出并配测试。
- 测试里传了设置页从来不收的 props：`account-panel` 的 `permissionProfiles`、`onSetDefaultPermissionProfile`；`composer-controls` 的 `onRefresh` 和 `initialSection: "permissions"`（没有这一节，页面什么都不显示）。都是已删功能留下的，不影响结果，本 PR 不动。

**留给后面 PR 的**：
- PR 8：`metawork.workspaces` 整个搬进 `services/requests/`，自动工作目录的命令改走 `useHostCommand`（D9 差异见上）。
- PR 9：设置页的打开、关闭、焦点恢复随 `NavigationActions` 的实现搬到 `app/navigation.ts`；`frontend-boundaries:1030` 读 App 的四条随之改写。**12-14 已做**：打开、关闭和焦点恢复在 `app/navigation.ts`，是否打开和焦点目标在 `stores/navigation`，四条换成 `navigation-host` 的行为测试，见 §10.16。
- PR 10：归档那一节的任务列表状态和命令（查询词、进行中、错误、恢复、删除）离开 App；`ArchivedTaskSettings` 改为自己取。

**检查**（提交 1–4 的数字在提交 4 上量，提交 6 的在末尾）：
- `npm run check`（wire 检查、`tsc --noEmit`、SDK 检查）、`npm run format:check`：通过。`tsc` 和边界测试每个提交都单独过。
- 每个代码提交上跑的定向批次，都在看门狗下（每个进程堆上限 2 GB，整个进程树的工作集超过 12 GB 就杀），每个测试限时 180 秒：
  - 提交 1：边界两个套件、`account-menu`、`account-panel`、`composer-controls`、`models-host`，304/304，峰值 2.78 GB；8 个整页套件 506/506，峰值 3.93 GB；
  - 提交 2：再加 `account-heatmap`、`bridge-client`、`edit-custom-model`、`global-instructions-settings` 和 8 个整页套件，871/871，峰值 4.87 GB；
  - 提交 3：提交 2 的批次加 `settings-host`、`account-host`、`i18n`、`host-command`、`store-bindings`，928/928，峰值 5.11 GB；
  - 提交 4：`settings-host`、边界两个套件、`bridge-client`、`global-instructions-settings`、`attachment-receive`、`account-panel`、`composer-controls`、`models-host` 和 8 个整页套件，867 个里 1 个失败，是 `settings-host` 自己的夹具里一处调用名漏改，改后 16/16；峰值 4.70 GB。这一批开始时 Product PR 2b 的会话正在跑 Zig，重叠了一段，没有失败；之后的完整运行都等它跑完才开始。
- 完整 `npm run test:node`（提交 4）：2,040 个用例，2,030 通过、10 跳过、0 失败；本分支新增的只有 `settings-host` 的 16 个，其他文件的用例数没变。在看门狗下跑（上限 14 GB），峰值 7.66 GB，用时 95 秒；开始前确认没有别的 `zig`、`node --test` 在跑。
- 提交 6：
  - 定向批次：`settings-host`、`global-instructions-settings`、引用设置页模块的 `account-menu`、`account-panel`、`composer-controls`、`models-host`、`frontend-boundaries`、`architecture-boundaries`，加 `host-read`、`host-command`、`bridge-client`、`i18n` 和 8 个整页套件，910/910，峰值 5.17 GB。
  - 完整 `npm run test:node`：2,049 个，2,039 通过、10 跳过、0 失败，比提交 4 多的 9 个就是新加的 `settings-host` 用例；峰值 7.42 GB，用时 94 秒。`npm run check`、`npm run format:check` 通过。
  - 每次跑之前都用脚本等到机器上没有 `zig`、`node --test` 在跑才开始（不只是打印提示）；这几次开始时都已空闲。
- `npm run check`、`format:check` 在 worktree 下生成的 `.zig-cache`、`zig-pkg/` 用完已删（删前确认里面没有 junction）。
- `git diff --stat d4ad0f4c..HEAD`：没有 CSS、`i18n/`、`contracts/`（含 `__fixtures__/`）、`build.zig`、Zig 文件的改动。DOM 结构不变：外壳和各视图渲染的是原来那几段 JSX，只是分进了不同的组件；组装组件和组合页不渲染元素。

### 10.14 功能迁移 7 实施记录：审批（12-13，基于 main `9d9356c7`）

**提交**（每个提交单独通过 `tsc` 和边界测试；测试批次见「检查」）：
1. `test(renderer): pin the approval commands as the whole App runs them`：新测试文件 `approvals-host`，经整页 App 钉住 main 的规则。只加测试，在 main 的 App 上 13/13 通过；后面的提交不改它的断言。
2. `refactor(renderer): move the approval commands out of App`：纯搬动。审批模式切换、它的「刷新状态」、权限请求的回答，连同进行中状态和反馈，进 `features/approvals/hooks.ts` 的 `useApprovals`；中枢里审批的两步改成快照 store 的同步监听。R10：46 → 44。
3. `refactor(renderer): send the approval mode change through useHostCommand`：模式切换改走 `useHostCommand`，结果经 `settledValue`；`approvals-host` 加一条安全代次的用例（在 main 的 App 上也通过）。
4. `refactor(renderer): move the approval requests into services/requests`：D13，`services/requests/tasks.ts` 的 `TaskRequests`，`metawork.tasks` 命名空间先搬这两个请求。
5. `test(renderer): read the Task's own approval menu, and test each reader apart`：变异核对发现的测试问题（见「变异核对」），改后仍在 main 的 App 上通过。
6. 本节、§10.1 第 7 行、§10.3、§13。

**清点**（核对 main `9d9356c7` 的 App 代码）：
- 审批的 Host 命令 2 个，都在 `metawork.tasks` 下：`setApprovalMode`（Task 的审批模式切换，`setTaskApprovalMode` 2626）、`respondUi`（回答权限请求，`respondUi` 4480）。另有不发命令的 `refreshTaskApprovalMode`（菜单里的「刷新状态」：等一次已提交视图，Host 没有显示修改中就放掉请求，2666）和发布观察结果的 `publishApprovalObservations`（2601）。
- 进行中状态两份，都属于审批：模式切换的请求登记 `TaskApprovalRequests`（591 的 ref 和 state），回答的阶段和锁 `useUiResponseStates`（614）。
- 反馈：模式切换在 `permission:<taskId>` 上 begin，只在被拒时 settle；被接受、响应丢失时都不 settle，等观察到 Host 的结果时用 `observeLocal` 替换。回答没有命令栏反馈，阶段显示在审批面板里。
- 代次判断：模式切换靠请求登记。中枢在 `onGeneration` 里 `reset(generation)`（2298），续体用 `requests.current(intent)` 判断，换代、请求已被观察结束、被「刷新状态」放掉都算不是当前；观察只收当前代次的快照（`observe(next, generation)`）。回答没有代次判断（见「回答为什么不走 useHostCommand」）。
- 方案行号：§7 的 `onSnapshot`（2462-2571）在 main `9d9356c7` 是 2151-2245；§6 没给审批的行号。以代码为准。

**结构**：
- `useApprovals(feedback, generationNow)`：App 持有唯一实例，在 `useAccountCommands` 之后调用（见「中枢」），把各部分传给视图：`ApprovalModeMenu` 的 `request`、`onSelect`、`onRefresh`，任务视图的 `onRespond`，`renderPendingUi` 里 `ApprovalPanel` 的 `responsePhase`。视图和它们的 props 不变。请求要跨任务视图的挂载保留，每份快照接纳时也要观察，所以实例挂在 App 上，和账号同理（§10.11）。
- 对外：`taskMutationPending(task)`（§6）；`request`、`setMode`、`refreshMode`、`responsePhase`、`respond` 给审批自己的视图；`startGeneration` 给中枢。
- 端口：请求 `{ tasks: Pick<TaskRequests, "setApprovalMode" | "respondUi"> }`；反馈 `ApprovalFeedback`（`begin`、`settle`、`observeLocal`），App 传反馈 store 的写入方（R8，先例 PR 5 的 `ModelFeedback`）；`GenerationNow`，App 传 `hostConnection.generation`（见「中枢」）。
- 留在 App 的：新任务草稿选的审批模式 `newTaskApprovalOverride`（见读方表）；`ApprovalModeMenu`、`NewTaskApprovalModeMenu`、`ApprovalPanel` 的 JSX（输入框和任务视图的 slot，属于组合）；`focusPendingRequest`（导航，PR 9）。

**读方核对**（逐一核对 main `9d9356c7`）：

| 读的是什么 | 读方 | main 行号 | 现在 | 处理 |
|---|---|---|---|---|
| `taskMutationPending`（审批请求 `approvalRequests` 加 Host 的 `approvalChange`，再和任务列表的 `taskPending` 合起来）→ `taskMutationDisabled` | 输入框移除附件的守卫 `removeAttachment` | 1790-1796、3940 | `App.tsx:1774-1777`、`3834` | 审批那一半改读 `approvals.taskMutationPending(activeTask)`；`taskPending`（`task:<id>`）归 PR 10。用例：两种原因各一条（「…holds the Composer's attachment removal」） |
| 同上 | 斜杠命令 `/compact` 是否可用（`resolveSlashCommandStates`，`features/composer/slash.ts:370`） | 4748 | `App.tsx:4622` | 同上。用例：两种原因各一条（「…holds the Task's other mutations」）；Host 的修改进行中时，Host 本来就把 `compactBlocker` 设为 busy |
| `approvalRequests[activeTask.id]` | 审批模式菜单 `ApprovalModeMenu` 的 `request` | 5127 | `App.tsx:5001` | 审批自己的视图，`approvals.request(id)` |
| `uiResponseStates` | 审批面板 `ApprovalPanel` 的 `responsePhase` | 6323 | `App.tsx:6198` | 审批自己的视图，`approvals.responsePhase(…)` |
| 快照里的 `task.approvalChange`（Host 事实，不是审批功能的状态） | `TaskContent` 的 `canEdit`（`features/tasks/TaskContent.tsx:780`）、`ApprovalModeMenu.tsx:71`、`mode-state.ts` | — | 不变 | 读快照，不经审批功能 |
| 快照里的 `task.pendingUi`（Host 事实） | `focusPendingRequest`（聚焦需要处理的请求；PR 9 核对：是 Task 头部和任务面板里「需要你处理」按钮用的，不是通知跳转） | 2465 | 不变 | 导航，PR 9（已做，见 §10.16） |
| 新任务草稿选的审批模式 `newTaskApprovalOverride`（草稿状态，不是进行中） | 建 Task 的两处（交接 3369、提交 3419）、打开草稿和交接时清空（2376、3126、3432）、`NewTaskApprovalModeMenu`（5120） | 同左 | 不变 | 归输入框和交接（PR 12–15） |

审批自己的视图之外，别的功能今天只经 `taskMutationPending` 读审批的状态，就是前两行，都改了，没有漏的。和 §6 表「`approvalRequests`：审批功能对外提供 `taskMutationPending`」一致；D4 的 key 清单不变。

**快照接纳中枢里审批那两步**：
- main 的 `onSnapshot` 里审批有两步：第一步「观察 UI 响应」`observeUiResponseSnapshot(next)`，在收窄历史、清输入历史之前；接纳之后的「审批观察」`publishApprovalObservations(observe(next, generation))` 加 `setApprovalRequests`。§7 的清单里这两步都在（「观察 UI 响应」「审批观察」）。
- 现在两步合成 `useApprovals` 里的一个快照 store 监听（`features/approvals/hooks.ts:169`），在 `snapshotWriter.accept` 里同步执行：先观察回答，再观察请求。依赖的先后顺序写在代码注释里：
  1. 接纳之后：观察到「失败」时读 store 里这个 Task 的 `approvalResult`，要的就是这份快照。
  2. 同步、渲染之前：观察改的状态和这份快照在同一批渲染；回答的 `begin` 用最新接纳的快照判断请求还在不在，面板还没重新渲染时点下去的回答也按它判断。
  3. 在账号的监听之后：两者都写命令栏，后写的那次播报才是读出来的那次，和中枢原来「账号反馈 → 审批观察」的顺序一样。顺序靠订阅次序：App 先调 `useAccountCommands`、再调 `useApprovals`，两个订阅都在 layout effect 里，依赖都不变，不会重新订阅。App 的调用处也写了注释。
  4. 回答的观察原来排第一，在收窄历史、清输入历史之前。那两步只动历史请求和输入历史，回答的观察只动回答的状态，互不读写，挪到接纳时不改结果。
- **换代那一步留在中枢**：`onGeneration` 里调 `approvals.startGeneration(generation)`（原来的 `reset` 加 `setApprovalRequests({})`），位置不变。没有照账号的做法改成「store 清空时重置」：store 在换代和安全代次失效时都会清空，审批请求却只随换代清空，安全代次失效时保留（main 就是这样，用例「a new security epoch keeps a change in flight…」），store 分不出这两种；store 本来就空的时候换代也不会通知。
- 观察要知道这份快照属于哪个代次（`observe(snapshot, generation)`），store 不带代次。App 把 `hostConnection.generation` 作为端口 `GenerationNow` 传进来：provider 在调中枢的 `onGeneration` 之前更新它，AppConnection 只为当前代次投递快照，所以接纳时它就是中枢原来拿到的那个 `generation`。
- 测试（`approvals-host`，都看 DOM，都在 main 的 App 上通过）：
  - 「a request is observed as its snapshot is accepted, before the commit that shows it」：请求结束、反馈被替换的那一刻，store 已经是这份快照，而同一份快照带来的新标题还没出现在 DOM 里，菜单仍显示「切换中」。
  - 「an answer to a request the accepted snapshot no longer has is not sent, even before that snapshot renders」：在同一个 act 里先接纳不再有这个请求的快照，再点仍显示着的「Allow once」，不发出。
  - 「the approval step follows the account's: its announcement is the one read」：一份快照同时让账号失败、让请求被别的修改取代，写入顺序是先账号后审批，读屏播报区的文字是审批的。

**刷新规则**（逐个核对 main `9d9356c7`，新实现一致；`approvals-host` 每条都有用例）：

| 命令 | main 的写法 | 规则 | 新实现 |
|---|---|---|---|
| 模式切换：被接受 | `requests.accept` → `setApprovalRequests` → `await refreshSnapshot()`，不吞错 | 先把请求改成「等快照」，再等已提交视图；等待失败转「要同步」，再等一次（吞错） | `useHostCommand()` 不带选项，`settledValue` 取结果，刷新照原样写在调用里 |
| 模式切换：被拒 | `requests.reject`，settle「被拒」，再等已提交视图 | 先显示被拒、放开菜单，再等 | 同上 |
| 模式切换：抛错（响应丢失、超时） | `requests.requireSync` → `await refreshSnapshot().catch()` | 不当成被拒，只刷新，不重发 | 同上 |
| 模式切换：请求已不是当前（换代、已被观察结束、已被「刷新状态」放掉） | `requests.current(intent)` 为假就返回 | 不刷新，不写反馈 | 同上；换代时 `settledValue` 先以 `StaleHostCommandError` 拒绝，同样返回 |
| 「刷新状态」 | 等已提交视图（不吞错，失败归连接）；Host 没有显示修改中就放掉请求，显示「未确认」 | 不发命令 | 照搬 |
| 回答权限请求 | 被接受：阶段「等快照」，再等已提交视图（吞错）；抛错：阶段「失败」，再等已提交视图（吞错） | 先改阶段再等 | 照搬，不走 `useHostCommand` |

`useHostCommand` 的 `refresh` 选项做不到模式切换的顺序：它在交回结果之前就等视图，那时请求还是「发送中」，等待途中读到的快照里 Host 的失败不会算这个请求的（观察只认「等快照」或已经见过修改中的请求）；它还吞掉等待失败，被接受之后读不到视图就不会转「要同步」。`feedback` 选项每个结果都 settle，这里只有被拒才 settle。所以照原样写在调用里。

**回答为什么不走 `useHostCommand`**：
- main 的回答不按代次过滤，回答的状态换代也不清：换代后才回来的结果照样把阶段改成「等快照」或「失败」，「失败」可以再答，「等快照」等快照里请求消失。
- 走 `useHostCommand` 的话，换代后的结果是 `stale`，看不出成没成功，阶段停在「发送中」，面板一直锁着；新代次的快照里只要这个请求还在，就答不了。改成「换代清空回答」又要同时定「旧代次里已被接受的回答，换代后能不能再答一次」，这是 UI 的响应规则，本 PR 不改。
- 所以回答照原样搬，守卫 `viewSyncFailed || !bridgeReady` 换成同一个会话的 `unavailable`（两者相同）。记进 §13。

**视图形态**：§10.8 第 3 条的两种都不贴，照 PR 4 账号的做法（§10.11）。
- `ApprovalModeMenu`、`ApprovalPanel` 本来就不持有命令的忙闲，也不 await 结果：菜单收 `request` 和无返回值的 `onSelect`、`onRefresh`，面板收 `responsePhase` 和 `respond`。忙闲来自审批功能的请求登记和回答状态（相当于 b 的「忙闲由命令一方给」），用不着「回调返回 Promise、视图自管忙闲」（a）。
- 不按代次 key 重挂：视图不持有属于某个代次的命令状态，请求登记在换代时由 `startGeneration` 清空。
- 视图的 props 和它们的测试都没改。
- `settledValue`：模式切换的结果经它交回功能自己的续体，过期时以 `StaleHostCommandError` 拒绝，`catch` 认出后返回。没有视图 await 审批命令的结果，所以没有视图要认它。

**代次语义差异**（D9）：**没有**，描述用户可见行为的断言一行没改。
- 模式切换原来就按代次丢弃：中枢换代时清空请求登记，续体的 `requests.current(intent)` 为假就返回，不刷新、不写反馈。`useHostCommand` 在同一时刻判为 `stale`（provider 在调中枢的 `onGeneration` 之前换代次）。用例「a change accepted / lost in a newer generation reads no committed view and shows nothing」在 main 和本分支上都通过。
- 安全代次失效不清请求，`useHostCommand` 默认只按代次划界，和原来一样（用例「a new security epoch keeps a change in flight, and its acceptance still counts」，main 上也通过）。
- 「会话不可用」：模式切换原来看 App 渲染时的 `bridgeUnavailable`，回答看 `viewSyncFailed || !bridgeReady`，现在看同一次渲染里会话的 `unavailable`，值相同。
- 核对过的结构变化，都不改用户看到的行为：
  1. 审批观察在 `accept` 里随监听执行，原来紧跟在它后面；回答的观察从中枢第一步挪到接纳时（见上）。
  2. 换代时清空请求的 `setApprovalRequests({})` 从 `snapshotWriter.clear()` 之后挪到之前：同一个回调，同一批渲染。
  3. 模式切换多经一层 `useHostCommand`：它的 `pending` 在 App 上多一次 setState，和请求登记的 setState 同一批；`call` 在 `run` 里同步发出，命令和点击仍在同一轮。

**变异核对**，15 处，都在 `approvals-host` 上跑（每个测试限时 30 秒，每个进程堆上限 2 GB，看门狗峰值都不到 0.7 GB）。13 处被拦住，2 处按预期拦不住：
- 中枢那一步：监听换成渲染之后的 `useLayoutEffect`、换成 `useEffect`（各拦住 2 条：请求在接纳时观察、面板还没重新渲染时的回答）；审批在账号之前订阅（拦住「the approval step follows the account's」）；监听不再观察回答（拦住「an answer to a request the accepted snapshot no longer has…」）；观察带错的代次（4 条）。
- 换代：中枢不调 `startGeneration`（6 条，含两条「newer generation」）；改成每次 store 清空都清请求，安全代次失效也算（4 条，含「a new security epoch keeps…」）。
- `taskMutationPending`：不看本 Renderer 的请求（2 条）；不看 Host 的修改（1 条，附件移除）。
- 模式切换：被接受后读不到视图时吞错（1 条）；先等视图再改请求（5 条）；被接受也 settle 反馈（1 条）。
- 回答：失败时不记「失败」（1 条）。
- 拦不住的 2 处：去掉 `isStaleHostCommand` 的判断；模式切换不经 `useHostCommand`、直接调 client。两者都只影响换代后才回来的结果，而请求登记在同一时刻已被 `startGeneration` 清空，续体的 `requests.current(intent)` 照样返回。这就是上面说的「没有 D9 差异」：过期结果被丢了两次，用户看到的一样。
- 第一轮变异发现测试自己的两处问题，已在提交 5 修好：
  - 新任务草稿也有一个同名的「Approval mode」菜单，重连后 Task 不再打开，两条「newer generation」用例读到的其实是草稿的菜单（「中枢不调 `startGeneration`」时它们照样通过）。改为按 Task 的 id 找菜单，新代次里重新打开 Task。
  - Host 在修改进行中本来就把 `compactBlocker` 设为 busy，「不看 Host 的修改」在 `/compact` 上看不出来，只有附件移除看得出（第一轮这处没拦住）。改为两个读方、两种原因各测一条。

**测试改动**（§10.2 允许的两类，PR 正文逐处列出）。描述用户可见行为的断言一行没改。
- 调用名（D13，提交 4）：`task-approval-mode`「approval command is strict, identity-bound…」里 `client.setApprovalMode` → `client.tasks.setApprovalMode`；`task-panel`「App switches the current Task only after Host commits…」的打桩从 `BridgeClient.prototype` 改到 `TaskRequests.prototype`，多两行加载这个模块。
- 边界测试：R10 的 `App.tsx` 上限 46 → 44。
- 新测试：`approvals-host` 17 个（提交 1 的 13 个，提交 3 的 1 个；提交 5 把读方的一条拆成两条、加附件移除两条）。整页 App 上跑，`AppConnection` 的 `start`、`stop`、`refresh` 打桩，由测试发出它的回调（照 `scheduled-tasks-host` 的写法），两个审批命令在 client 的传输层按命令名回答，所以四个提交上用的是同一个文件。

**和方案的差异**：

| 项 | 方案 | 实际 | 原因 |
|---|---|---|---|
| App.tsx 减少 | −115 | −125（6,588 → 6,463），都在提交 2 | 回答权限请求（`respondUi` 和回答的状态）也属于审批，一起搬了；新增接线约 8 行 |
| R10 | 按实际调低 | `App.tsx` 46 → 44 | `setApprovalMode`、`respondUi` |
| 中枢 | §7：属于功能的那一步改成同步订阅 | 两步观察改成同步订阅；换代时的清空留在中枢的 `onGeneration`，经 `startGeneration` | store 分不出换代和安全代次失效，见「中枢」 |
| 类型化请求 | D13：按命名空间搬 | `services/requests/tasks.ts` 先只有这两个 | `metawork.tasks` 有 24 个命令，分属任务列表、任务面板、Run、输入框、交接（12-14 PR 11 更正：任务面板一个也没有，它的请求在 `metawork.files`、`metawork.outputs`，见 §10.18），没有哪个 PR 会整个接手它，各自的 PR 把自己的带过来。PR 6 让 `metawork.workspaces` 留在 `client.ts` 等 PR 8 整个搬，情况不同 |
| `useHostCommand` | §10.1：改用 | 模式切换用，回答不用 | 见「回答为什么不走 useHostCommand」 |
| 对外接口 | §6：`taskMutationPending` | 函数 `taskMutationPending(task)` | App 拿当前 Task 调它，再和任务列表的 `taskPending` 合起来 |
| 新端口 | 没写 | `GenerationNow` | 见「中枢」 |

**看到但没改的**（已记入 §13）：
- 回答不按连接代次过滤，回答状态换代也不清（见「回答为什么不走 useHostCommand」）。**已处理**，见下一段。

**回答的代次（审批第 3 步 PR B，12-14）**：用户定以 Host 为准（审批第 3 步提议待决第 9 项）。
- 回答改走 `useHostCommand`（不带选项、不 `exclusive`，每个请求自己上锁），结果经 `settledValue`；换代后才回来的结果以 `StaleHostCommandError` 拒绝，`catch` 认出后直接返回，不改阶段、不等视图。
- 换代时 `startGeneration` 同时清掉回答的状态和锁（`useUiResponseStates.reset`），面板不会锁在「发送中」。新代次的快照里请求还在，就能再答；Host 已经接受过的回答，新快照里不会再有这个请求。
- 安全代次失效不清回答，和模式切换一样（`useHostCommand` 默认只按代次划界）。
- **代次语义差异**（D9，逐条列出，每条都有测试，在 `scripts/approvals-host.test.mjs`）：
  1. 换代前发出的回答，新代次开始时就不再锁面板、不再显示「发送中」；它晚到的「被接受」不改阶段、不等已提交视图，请求在新快照里还在就能再答（main：阶段停在「发送中」，被接受后转「等快照」并一直锁着，直到请求消失）。用例「an answer sent in an older generation holds nothing in the new one…」。
  2. 换代前发出的回答在新代次里失败，不显示「失败」（main：显示「回复结果尚未确认」，可以再答）。用例「an answer that fails in an older generation shows no failure in the new one」。
  - 不变的一条也钉住：安全代次失效时回答照常进行，被接受照样转「等快照」（用例「a new security epoch keeps an answer in flight…」，main 上也通过）。

**留给后面 PR 的**：
- `metawork.tasks` 其余 22 个请求随任务列表（PR 10）、任务面板（PR 11）、Run 和输入框（PR 13–15）搬进 `TaskRequests`。
- `GenerationNow` 目前只有审批用。以后再有功能要「此刻的代次」，考虑由 `services/react` 给一个只读的读法，代替 app 层传端口。
- 换代那一步还在中枢里。快照 store 以后如果区分「换代」和「安全代次失效」两种清空（或带上代次），可以改成监听。

**检查**（代码和测试在 `d5e68525` 上量）：
- `npm run check`（wire 检查、`tsc --noEmit`、SDK 检查）、`npm run format:check`：通过。`tsc` 和边界测试（R3、R7、R8、R10）每个提交都单独过。
- `approvals-host` 也在 main 的前端上跑过（`git checkout 9d9356c7 -- frontend/src`，跑完还原）：提交 1 的 13 条、提交 3 加的 1 条、提交 5 之后的 17 条都通过，说明它钉的就是 main 的规则。
- 每个代码提交上跑的定向批次，都在看门狗下（每个进程堆上限 2 GB，整个进程树的工作集超过 12 GB 就杀），每个测试限时 180 秒：
  - 提交 2：8 个整页套件，加 `approvals-host`、`approval-layout`、`approval-state`、`permission-diagnostics`、`task-approval-mode`、`composer-render`、`composer-controls`、`composer-slash`、两个边界套件、`feedback-store`、`store-bindings`、`host-command`、`account-host`：895/895，峰值 4.88 GB；
  - 提交 3：8 个整页套件，加 `approvals-host`、`task-approval-mode`、`approval-state`、`host-command`、`frontend-boundaries`：568/568，峰值 4.41 GB；
  - 提交 4：提交 2 的批次去掉 `feedback-store`、`store-bindings`、`account-host`，加 `bridge-client`、`attachment-receive`、`app-contract`、`app-store`、`app-navigation`：1,075/1,075，峰值 4.91 GB。
- 完整 `npm run test:node`（提交 5）：2,066 个用例，2,056 通过、10 跳过、0 失败；比 #550 合入后的 2,049 多 17 个，就是 `approvals-host`。在看门狗下跑（上限 14 GB），峰值 7.69 GB，用时 98 秒。
- 每次跑测试前，脚本都先真正等到机器上没有 `zig`、`node --test` 在跑才开始；这几次开始时都已空闲。
- `npm run check`、`format:check` 在 worktree 下生成的 `.zig-cache`、`zig-pkg/` 用完已删（删前确认里面没有 junction）。
- `git diff --stat 9d9356c7..HEAD`：没有 CSS、`i18n/`、`contracts/`（含 `__fixtures__/`）、`build.zig`、Zig 文件的改动。DOM 结构不变：视图和它们的 props 没改，App 渲染的 JSX 只是状态和回调换成了 `approvals` 的。

### 10.15 功能迁移 8 实施记录：工作区和项目（12-13，基于 main `0cfd05a4`）

**提交**（每个提交单独通过 `tsc` 和边界测试；测试批次见「检查」）：
1. `test(renderer): pin the workspace commands as the whole App runs them`：新测试文件 `workspaces-host`，经整页 App 钉住 main 的规则。`metawork.workspaces` 的命令在 client 的原生桥上按命令名回答，所以后面每个提交跑的是同一个文件。只加测试，在 main 的 App 上 14/14 通过；后面的提交不改这 14 条的断言。
2. `refactor(renderer): move the workspace requests into services/requests`：D13 的第八个命名空间，`services/requests/workspaces.ts` 的 `WorkspaceRequests`，10 个请求整个搬，`client.workspaces` 提供。R10：44 → 39。
3. `refactor(renderer): move the workspace commands out of App`：选目录、加项目、置顶项目、打开目录、移除项目进 `features/workspaces/hooks.ts`，走 `useHostCommand`；`workspaceBusy` 改为登记 key `workspace.choose`；§10.3 的 `actionDisabled` 断言改成行为测试；六条 D9 用例。
4. `refactor(renderer): run the automatic workspace root commands through useHostCommand`：PR 6 留下的自动工作目录三个命令；三条 D9 用例（在 `settings-host`）。
5. `test(renderer): test what the mutation check found untested in the workspaces`：变异核对发现的 6 处没有用例（见「变异核对」），补了 4 个用例、加强 1 个。新的整页用例在 main 的前端上也通过。
6. 本节、§10.1 第 8 行、§10.3、§13。

App.tsx 6,463 → 6,321（−142，方案估 −200 ~ −250）：提交 2 +1（一行调用换行），提交 3 −143。差的部分是按说明留下的：草稿目录选择（`beginDraftContextChange`、`chooseWorkspaceForDraft`、`setDraftWorkspaceById`、`retireUnknownDraftSubmission`、`reportDraftPreserved`、目录选择器的 props 和它下面的选择反馈、切草稿时清旧选择反馈的 effect）归输入框那个 PR（15）；输入框里 `/` 的目录刷新（`refreshComposerSkillCatalog`，用 `client.workspaces.refreshSkillCatalog`）也归 15；文件树归 11。

**清点**（核对 main `0cfd05a4`）：
- `metawork.workspaces` 有 10 个命令：`choose`、`addProject`、`open`、`remove`、`removeProject`、`setProjectPinned`、`chooseAutomaticRoot`、`resetAutomaticRoot`、`retryAutomaticRoot`、`refreshSkillCatalog`。产品代码的调用点：App 6 处（选目录 2675、加项目 2735、置顶 2852、打开 5378 和 5747、移除 5754），输入框的目录刷新 1 处（4058），设置页的自动工作目录 3 处（`features/workspaces/hooks.ts`）。`remove` 产品代码没用，只有 `bridge-client` 测试调用；它属于同一个命名空间，一起搬了（同 MCP 的 `createStdioServer`）。
- 三个会打开原生对话框的（`choose`、`addProject`、`chooseAutomaticRoot`）原来直接调 `bridge().invoke`，不带命令超时；现在走超时为 0 的 `invoke`，和原来完全相同（先例：MCP 的批准、Skill 的选导入和导出）。
- 进行中：`workspaceBusy`（state，536）加 `workspaceBusyRef`（624），选目录和加项目共用，`finally` 里无条件清（§5.1 第 2 类）；置顶、打开、移除在 App 里没有进行中状态，打开和移除的在视图里（`useWorkspaceDirectoryOpen` 的 `opening`，`WorkspaceRemovalMenu` 的 `removing`）。
- 反馈：选目录 `workspace:selection:<草稿范围>`，加项目 `workspace:add-project`，置顶 `workspace:pin:<id>`，都经 App 的 `beginOperationFeedback` / `settleOperationFeedback`；打开和移除没有命令栏反馈，失败显示在视图里。
- 代次判断：App 里这几个命令都没有比较代次。选目录看草稿的受众（`attachmentAudience`，含渲染时的代次）决定要不要应用、要不要显示失败；反馈本身在换代时被中枢重置，之后的 settle 无效（`feedbackTokenCurrent`）。

**结构**：
- `features/workspaces/hooks.ts`，窄端口 `Pick<BridgeClient, "workspaces">`：
  - `useWorkspaceChoices()`：`choose(feedback)`、`addProject()`。两个都持有 `workspace.choose`，一次一个。App 持有唯一实例：选目录由草稿发起，加项目由任务列表的按钮发起。
  - `useProjectCommands()`：`setPinned`、`open`、`remove`，给等结果的视图。
  - `useAutomaticWorkspaceRootCommands()`：自动工作目录（提交 4）。
- 组装组件（读会话、反馈 store，调上面的 hook）：
  - `ProjectHeading.tsx`：任务列表里一个项目的标题，`WorkspaceRemovalMenu` 加置顶的反馈；App 的 `renderWorkspaceHeading` 只渲染它，传新任务草稿的导航。
  - `AddProjectNotice.tsx`：任务列表「项目」一节里加项目失败的提示（`addProjectNotice` slot）。
  - `TaskWorkspaceDirectory.tsx`：Task 信息里的工作目录（`WorkspaceDirectoryFact`）。
- 视图（`WorkspaceRemovalMenu`、`WorkspaceDirectoryFact`、`useWorkspaceDirectoryOpen`、`AutomaticWorkspaceRootSetting`）的 props 和 DOM 不变；两个等结果的视图多认出过期结果（见 D9）。自动工作目录那一行的状态 hook 多收一个参数：连接代次（见下）。
- 留在 App 的：草稿目录选择（见上）。`chooseWorkspaceForDraft` 只剩草稿的部分：守卫、给出反馈的位置和失败的文字、把选到的目录放进草稿。反馈条目 `workspace:selection:<草稿范围>` 归草稿：键里有草稿范围，切草稿时由 App 的 effect 清掉，`reportDraftPreserved` 也写同一个键；所以选目录的命令收调用方给的 `feedback`（`HostCommandCall` 的那个形状），由 `useHostCommand` 成对 begin / settle。

**`workspace.choose` 的读方**（逐一核对 main `0cfd05a4`，现在都读 `useHostCommandPending("workspace.choose")`，App 里叫 `workspaceChoosing`）：

| 读的是什么 | 读方 | main 行号 | 现在 | §6 表 |
|---|---|---|---|---|
| `workspaceBusy` | 输入框 `canSubmit` | 1949 | 1953 | 有（2160） |
| `workspaceBusy` | 输入框目录选择器的 `actionDisabled`（`ComposerFooter` 只用它禁用目录选择器，711） | 5183 | 5090 | 有（6054） |
| `workspaceBusyRef` | 草稿上下文守卫 `beginDraftContextChange`（2633）：选目录 2664、选已列出的目录 `setDraftWorkspaceById` 2708、新任务草稿换模型 `onSelectModel` 5245 | 2641 | 2645（调用方 2668、2699、5152） | **漏了** |
| `workspaceBusyRef` | 加项目自己的互斥 | 2727 | `useWorkspaceChoices` 的 `exclusive`，按 key 判断 | 发起方自己 |

- 守卫原来同步读 ref，现在读渲染出来的登记。差别只在同一个事件里、React 还没渲染之前：用户的两次操作是两个事件，中间已经渲染过。选目录和加项目自己的「一次一个」由 `exclusive` 按 key 同步判断，不受影响。
- 「一定会结束」：登记在 `run` 的 `finally` 里撤，和原来的 `finally` 一样无条件；另外新代次开始时立即不算（D9 第 1 条）。
- 用例：`workspaces-host` 的「a directory choice holds the draft…」「Add project holds the draft…」（发不出、目录选择器禁用、换不了模型，等完视图才放开），「a directory choice waits while Add project is in flight」。

**刷新规则和反馈顺序**（逐个核对 main `0cfd05a4`；新实现一致，`workspaces-host`、`settings-host` 每条都有用例）：

| 命令 | main 的写法 | 规则 | 新实现 |
|---|---|---|---|
| 选目录（草稿） | 守卫 → begin → `chooseWorkspace()` → `await refreshSnapshot()`（不吞错）→ 草稿还在看时放进草稿 → settle 空；抛错时草稿还在看就 settle 失败（带诊断）；`finally` 清忙 | 结果之后等视图，读不到视图算这次选择失败；目录在视图之后才放进草稿；忙一直到最后 | 外层 `run`（key、`exclusive`、调用方给的 `feedback`），里面先用内层实例发 Host 命令，再 `await refresh()`（不吞错）；App 拿到结果再放进草稿 |
| 加项目 | 不可用或忙就返回 → begin → `addProject()` → settle（空或失败，不带诊断）→ `finally` 里 `await refreshSnapshot().catch()` → 清忙 | 先显示结果，再等视图（读不到不算失败），忙一直到等完 | 外层 `run` 持有 key；里面内层实例发命令、带 `feedback`（返回之前 settle），然后等视图（吞错） |
| 置顶项目 | 不可用就返回 → begin → 结果：settle（Host 的理由作诊断，但没传安全代次，诊断不保留）→ 等视图（吞错）；抛错：先等视图（吞错），再按超时和最新快照判断已确认、未确认或失败 | 结果先显示后等视图；失败先等视图再解释 | `useHostCommand({ refreshOnError: true })` 带 `feedback`，结果之后在调用里等视图；状态里不放诊断（和 main 保存下来的一样） |
| 打开目录 | 直接调用 | 不等 | `useHostCommand()`，`settledValue` |
| 移除项目 | `try { Host } finally { await refreshSnapshot() }`（不吞错） | 任何答复之后等视图，读不到视图算移除失败 | `useHostCommand()`，有结果或失败时在调用里等视图（不吞错），再 `settledValue` |
| 自动工作目录（选、恢复默认、重试） | 不可用答 `false`；`applied` 等视图（吞错）；`cancelled` 直接答；抛错等视图（吞错）再答 `false` | 同左 | `useHostCommand({ refresh: applied, refreshOnError: true })`，`settledValue`；不可用仍答 `false` |
| 输入框的目录刷新 | `refreshComposerSkillCatalog` | — | 不动，归 PR 15，只改调用名 |

`refresh` 选项做不到的三处照原样写在调用里：选目录读不到视图要算失败（选项吞错）；加项目要先 settle 再等视图（选项先等视图再 settle）；移除读不到视图要算失败。选目录和加项目还要让 key 盖住等视图的这段（main 在等完之后才清 `workspaceBusy`），所以 key 放在外层的 `run` 上，Host 命令用内层实例单独判断代次：旧代次的答复在内层就是 `stale`，外层随之是 `stale`，不会在新代次里等视图。

**视图形态**：
- 选目录、加项目：§10.8 第 3 条的两种都不贴，照 PR 4 账号的做法。输入框和任务列表本来就不持有这两个命令的忙闲，也不 await 结果，只收 `disabled` 一类的值和无返回值的回调；忙闲来自共享登记的 key。
- 项目菜单（打开、移除）和 Task 信息里的目录：a。理由：
  - 视图的状态不是一个值：菜单有菜单开关、确认框、`removing`、`removeFailed`，还有打开失败的提示、关掉提示后焦点回哪里；`command.pending` 按实例算，替代不了。
  - 这些视图只经整页 App 测试（`task-archive-visibility`、`composer-submission`），没有经 props 的用例，改成 b 不换来行为上的好处。
  - 不按代次 key 重挂：项目菜单在任务列表里，任务列表本来就按代次 key 重挂；Task 信息在换代时随对话框关掉。过期结果经 `settledValue` 用 `StaleHostCommandError` 拒绝，视图认出它直接返回，`finally` 照常结束 `opening`、`removing`，不靠重挂（D9 第 5、6 条的不重挂用例）。
- 自动工作目录那一行：a。状态仍由组合页调用、生命期是整页（切节回来仍在途，PR 6 的理由不变）；这一行显示的「进行中」「失败」属于发起时的连接代次，组合页把会话的代次传进来，渲染时只算当前代次的。这相当于「按代次 key 重挂」，又不必卸载整页。状态 hook 不自己读会话，因为视图测试的夹具 `settings-page.mjs` 不在 `HostProvider` 下渲染。
- 过期结果都经 `services/react/settled-value.ts`：打开、移除、自动工作目录的结果给视图；选目录的内层命令在外层调用里。

**代次语义差异**（D9，逐条列出，每条都有测试）：
1. `workspace.choose` 在新代次开始时立即不算：草稿能发送、目录选择器可用、能换目录和模型，加项目能再点。原来 `workspaceBusy` 一直到旧代次的命令回来才清（原生对话框什么时候关由用户定）。测试：`workspaces-host`「a new generation ends a directory choice's hold…」「a new generation ends Add project's hold…」。
2. 换代后才回来的选目录结果：不放进草稿、不显示、不等视图。原来在新代次里等一次视图（读不到还会进失败分支，只是草稿的受众已变，不显示）；草稿的受众已变，所以也不放进草稿。测试同上第一个。
3. 换代后才回来的加项目结果：不显示、不等视图。原来反馈已被换代重置，settle 无效，但仍在新代次里等一次视图。测试同上第二个。
4. 换代后才回来的置顶结果：不显示、不等视图。原来在新代次里等一次视图。测试：「a pin answered in a newer generation shows nothing and reads no view」。
5. 换代后才回来的移除答复：不等视图；确认框不显示「移除失败」、按钮恢复。原来在新代次里等一次视图；菜单随任务列表的代次 key 卸载，经整页看不到，不重挂时会显示失败（只要那次等视图失败或 Host 没接受）。测试：「a removal answered in a newer generation reads no view」「without the Task list's generation key, a removal answered in a newer generation shows no failure and frees its confirmation」。
6. 换代后才回来的打开失败：不显示。原来 Task 信息里的目录在换代时随对话框关掉，经整页看不到；不重挂时会显示「无法打开」。测试：「without a remount, a folder opened from Task information and answered in a newer generation shows no failure」。
7. 自动工作目录：换代后才回来的失败不显示「命令失败」；旧代次的任何答复都不等视图。原来只要那时快照里根目录的代次没变，失败照样显示；`applied` 和失败都在新代次里等一次视图（§13 记的就是这一条）。测试：`settings-host`「an automatic workspace root failure answered in a newer generation shows nothing and reads no view」「an automatic workspace root change applied in a newer generation reads no view」。
8. 自动工作目录那一行的「进行中」和「失败」属于发起时的连接代次：新代次那一帧按钮恢复、文字变回、旧失败不显示；新代次里再点是它自己的。原来一直到旧答复回来、根目录代次变了或关掉设置页。测试：「a new generation shows no automatic workspace root failure of an older one」，以及第 7 条第一个用例里的「新代次那一帧没有在途」。

不算差异、核对过的结构变化：
- 草稿上下文守卫改读渲染出来的登记（见读方表）。
- 选目录失败、而草稿已经不在看时：原来不 settle，留下一条不显示的「进行中」条目，直到下一次选目录或切草稿；现在 settle 为空，条目去掉。两者都不显示（选择器下面只显示 `attention`；本地条目不进命令栏）。
- 选目录成功：原来先放进草稿再 settle 空，现在先 settle 再放进草稿；中间只隔微任务，同一批渲染。
- 会话不可用时：选目录、加项目、置顶原来就由守卫挡住，现在由 `useHostCommand` 挡住，都不 begin 反馈；打开和移除现在不发出、视图显示失败，但它们的按钮在不可用时本来就禁用（`openDisabled`、`disabled`）。
- 置顶的反馈状态里不再写诊断：main 写了但没传安全代次，反馈 store 不保留，所以保存下来的状态相同（`workspaces-host` 断言了没有诊断）。
- 组装组件自己读会话和反馈 store：同一个 Context、同一个 store，`useStore` 在写入方的批次里渲染（§10.7）。

**测试改动**（§10.2 允许的两类，PR 正文逐处列出）。描述用户可见行为的断言一行没改。
- 调用名（D13，提交 2）：
  - `bridge-client` 7 处调用：`client.chooseWorkspace`、`openWorkspace`（3 处）、`setProjectPinned`（2 处）、`refreshWorkspaceSkillCatalog` → `client.workspaces.choose`、`.open`、`.setProjectPinned`、`.refreshSkillCatalog`；移除那组用例的方法表 `removeWorkspace` → `remove`、调用改 `client.workspaces[method]`，用例标题随之变成 `workspaces.remove …` / `workspaces.removeProject …`。
  - `composer-submission`：多加载 `WorkspaceRequests`；5 处打桩从 `BridgeClient.prototype` 的 `refreshWorkspaceSkillCatalog`（2）、`openWorkspace`、`chooseWorkspace`（2）改到 `WorkspaceRequests.prototype` 的 `refreshSkillCatalog`、`open`、`choose`；三个用例里只为打桩加载的 `BridgeClient` 删掉。
  - `task-archive-visibility`：多加载 `WorkspaceRequests`；夹具键 `removeProject`、`addProject`、`chooseWorkspace` → `"workspaces.removeProject"`、`"workspaces.addProject"`、`"workspaces.choose"`，打桩循环把 `workspaces.` 开头的打到 `WorkspaceRequests.prototype`；其余 14 处打桩改到 `WorkspaceRequests.prototype`（`openWorkspace` 4 → `open`，`removeWorkspace` 3 → `remove`，`removeProject` 2，`chooseWorkspace`、`addProject`、`setProjectPinned` 各 1，另有两个循环：一个同时打桩 `removeProject` 和 `removeWorkspace` → `remove`；一个同时打桩 `chooseWorkspace`、`createTask`、`sendInput`，改成按请求类分别打桩）。
  - `task-panel`、`skill-import-interaction`：多加载 `WorkspaceRequests`；夹具键 `chooseWorkspace`、`refreshWorkspaceSkillCatalog` → `"workspaces.choose"`、`"workspaces.refreshSkillCatalog"`，打桩循环同上。
  - `settings-host`：夹具 client 的三个自动工作目录请求挂到 `workspaces` 下，记录名 `chooseAutomaticWorkspaceRoot` 等 → `workspaces.chooseAutomaticRoot` 等（7 处）。
- 接线：`scripts/test-support/settings-page.mjs` 给自动工作目录那一行的状态 hook 传一个连接代次 `"1"`（提交 4，1 行）；用到它的 `account-menu`、`account-panel`、`composer-controls`、`models-host` 用例没动。
- §10.3：`frontend-boundaries`「Task persistence failure remains diagnostic without blocking mutations」删掉 `actionDisabled=…workspaceBusy` 那条，改成 `workspaces-host` 的行为测试（提交 3）。
- 边界测试：R10 的 `App.tsx` 上限 44 → 39（提交 2）。
- 新测试：`workspaces-host` 25 个（提交 1 的 14 个钉住 main，提交 3 的 1 个行为测试和 6 个 D9，提交 5 的 4 个），`settings-host` 3 个（D9）。

**变异核对**：34 处，在 `workspaces-host`、`settings-host` 上跑（App 和组装组件的几处另加 `composer-submission`、`task-archive-visibility`），每个测试限时 30 秒，每个进程堆上限 2 GB，峰值 2.42 GB：
- 选目录 4 处：不带 key、在 key 外等视图、读不到视图吞错、不经内层实例直接发（main 的写法）；选目录和加项目不互斥 1 处；
- 加项目 3 处：先等视图再 settle、在 key 外等视图、过期答复也等视图；
- 置顶 4 处：把 Host 的理由存成诊断、结果先等视图、失败后不等视图、过期答复也等视图；打开 1 处：等视图；移除 2 处：读不到视图吞错、过期答复也等视图；
- 视图 2 处：打开目录、移除确认把过期结果当失败；
- App 5 处：`canSubmit`、`actionDisabled`、草稿守卫不看 key；草稿已经不在看时仍显示选目录的失败、仍把目录放进草稿；
- 组装组件 5 处：项目菜单不看会话、不显示置顶反馈、显示已关掉的置顶反馈、不显示加项目失败、Task 信息里的目录不看会话；
- 自动工作目录 7 处：hook 把过期当失败、每个结果都等视图、失败后不等视图；这一行的在途跨代次、失败跨代次、把过期当失败；组合页传固定的代次。

第一轮 27 处被拦住，漏掉 7 处：
- 草稿已经不在看时的两处（main 的规则，留在 App 的草稿代码里，没有用例）：补「a choice answered after its draft left view is neither applied nor explained when the draft returns」（选中、失败两种）。
- 项目菜单、Task 信息里的目录不看会话（main 的规则，现在由组装组件接线）：补「a project's folder, new task and removal wait for the session」「Task information's folder waits for the session」。
- 自动工作目录的两处「把过期当失败」：这一行的状态按连接代次算，过期答复当成失败也只记在旧代次下，看不到文字；看得到的只有焦点被挪回按钮。D9 第 7 条的第一个用例加了「焦点不动」。
- 显示已关掉的置顶反馈：拦不住是预期的。置顶的反馈没有关掉的入口（只有输入框的目录刷新和模型目录的提示能关），`!dismissed` 是从 main 原样搬来的判断，到不了。
- 补完重跑这 7 处：前 6 处都被拦住，各自只拦住对应的用例。

新的整页用例也在 main 的前端上跑过（`git checkout 0cfd05a4 -- frontend/src`，跑完还原）：钉住 main 规则的 18 个都通过，4 个整页的 D9 用例都失败，说明列出的差异是真的。另外 3 个用例直接渲染本 PR 新加的组装组件，main 上没有这些模块。

**和方案的差异**：

| 项 | 方案 | 实际 | 原因 |
|---|---|---|---|
| App.tsx 减少 | −200 ~ −250 | −142（6,463 → 6,321） | 见开头 |
| R10 | 按实际调低 | 44 → 39 | 去掉 5 个旧方法名；输入框的目录刷新留在 App，多了一个 `client.workspaces` |
| §6 表的读方 | `canSubmit`、`actionDisabled` | 另有草稿上下文守卫 | 表里漏了，见读方表 |
| 发起方 | workspaces（选目录、加项目） | 同；选目录的反馈位置和文字由草稿给 | 反馈条目归草稿，见「结构」 |
| 结构 | §4.3：视图自己调 hook | 组装组件 3 个，视图不变 | 见「视图形态」 |
| 类型化请求 | D13 | `services/requests/workspaces.ts`，10 个 | 命名空间整个搬了，含产品代码不用的 `remove` |
| §10.3 `:256` | 8、10 | 8 没动 | 草稿目录选择留在 App |

**看到但没改的**（已记入 §13）：
- 选目录和移除项目：Host 已经接受之后读不到已提交视图时，界面说这次失败了；加项目、置顶在同样情况下不算失败。两种规则不一致，照原样保留。
- 加项目在途时，任务列表的「添加项目」按钮不禁用（点了什么也不发），输入框的目录选择器是禁用的。（**12-14 用户定：在途时禁用**，PR 10 的提交 12 已做，见 §10.17「有意改变的行为」。）
- 置顶失败的原因没带安全代次，反馈 store 不保留诊断，哪里都看不到。

**留给后面 PR 的**：
- PR 11：工作区文件树（`WorkspaceFileTree`、`useWorkspaceFileTree`）。12-14 已做：搬到 `features/task-panel/`，见 §10.18。
- PR 15：草稿目录选择（见开头）和输入框的目录刷新；`frontend-boundaries:995` 读 `setDraftWorkspaceById` 的断言随之改写。

**检查**（HEAD 为提交 5）：
- `npm run check`（wire 检查、`tsc --noEmit`、SDK 检查）、`npm run format:check`：通过。`tsc` 和边界测试每个提交都单独过。
- 每次跑测试前，脚本都先真正等到机器上没有 `zig`、`node --test` 在跑才开始（Product PR 2b 的会话在跑 Zig，有几次等了 5–10 分钟）。都在看门狗下：每个进程堆上限 2 GB，整个进程树的工作集超过上限（定向 12 GB，完整 14 GB）就杀；每个测试限时 180 秒（定向）。
- 提交 1：`workspaces-host` 在 main 的 App 上 14/14，峰值 0.57 GB。
- 提交 2：8 个整页套件，加 `bridge-client`、`settings-host`、`workspaces-host`、`attachment-receive` 和两个边界套件：702/702，峰值 4.39 GB。
- 提交 3：8 个整页套件，加 `workspaces-host`、`settings-host`、`composer-controls`、`composer-render`、`host-command`、`store-bindings`、`i18n`、`reply-files` 和两个边界套件：917/917，峰值 5.13 GB。
- 提交 4：8 个整页套件，加 `settings-host`、`workspaces-host`、引用设置页模块的 `account-menu`、`account-panel`、`composer-controls`、`models-host`，以及 `host-command`、`i18n` 和两个边界套件：882/882，峰值 5.49 GB；之后收掉一处测不到的分支（改进提交 4），`settings-host`、`account-menu`、`composer-controls` 204/204。
- 提交 5：`workspaces-host`、`settings-host` 53/53，峰值 0.81 GB。
- 完整 `npm run test:node`（提交 5）：2,094 个，2,084 通过、10 跳过、0 失败；比 #551 合入后的 2,066 多 28 个，就是 `workspaces-host` 25 个和 `settings-host` 3 个。峰值 7.98 GB，用时 100 秒。第一次完整运行有 8 个失败，都不是本 PR 的：一个 Zig 测试程序报 `OutOfMemory`，PowerShell 以 `0xC000012D`（提交内存到上限）退出，.NET 起不来，几个文件启动就挂、没有断言失败；当时这台机器的桌面程序已经占了约 32 GB 提交内存（上限 50.8 GB）。等提交内存回落后原样重跑，全部通过。
- `npm run check`、`format:check` 在 worktree 下生成的 `.zig-cache`、`zig-pkg/` 用完已删（删前确认里面没有 junction）。
- `git diff --stat 0cfd05a4..HEAD`：没有 CSS、`i18n/`、`contracts/`（含 `__fixtures__/`）、`build.zig`、Zig 文件的改动。DOM 结构不变：三个组装组件渲染的是原来 App 里那几段 JSX，视图的 props 和 DOM 没改。

### 10.16 功能迁移 9 实施记录：导航、搜索、通知、快捷键、完成回执（12-14，基于 main `458638c1`）

**提交**（每个提交单独通过 `tsc` 和边界测试；测试批次见「检查」）：
1. `test(renderer): pin navigation as the whole App runs it`：新测试文件 `navigation-host`，经整页 App 钉住 main 的规则：设置页和搜索盖在页面上、关掉后焦点回到哪里、快捷键、通知打开 Task、待选的 Task 在列出它的那次提交打开、收件箱页随收件箱离开、Task 的「需要你处理」按钮聚焦请求、完成回执。只加测试，19 条在 main 的 App 上全过，后面的提交不改它们的断言。
2. `refactor(renderer): hold where the person is in stores/navigation`：导航状态放进外部 store，修掉 #543 留下的「渲染期间写 ref」（见「导航 store」）。
3. `refactor(renderer): move the navigation out of App into app/navigation.ts`：`useNavigation`。
4. `refactor(renderer): give the global search's state to features/search`：`useGlobalSearch`。
5. `refactor(renderer): move the completion receipt to features/tasks`：`completion-receipt.ts` 原样搬到 `features/tasks/`，标记已读的 effect 成为 `features/tasks/hooks.ts` 的 `useCompletionReceipt`，请求搬进 `services/requests/tasks.ts`（D13）。R10：39 → 38。
6. 本节、§10.1 第 9 行、§10.3、§13。

App.tsx 6,321 → 5,978（−343，方案估 −350 ~ −450）：提交 2 +15，提交 3 −230，提交 4 −100，提交 5 −28。留在 App 的见「和方案的差异」第一行。

**结构**：

| 位置 | 归属 | 内容 |
|---|---|---|
| `stores/navigation.ts` | stores（读面） | 类型 `ShellRoute`、`SettingsFocusTarget`、`NavigationPlace`、`NavigationState`、`NavigationActions`；读面 `navigationStore`（`get`、`subscribe`） |
| `stores/navigation-writer.ts` | stores（写面，R8 只给 app） | store 本身：`setRoute`、`openSettings(focus)`、`closeSettings`、`setSearchOpen`、`reset`（随 `AppProvider` 挂载、卸载，和快照、反馈 store 一样） |
| `stores/react/navigation.ts` | 不变 | `NavigationProvider`（只给 app，R8）、`useNavigationActions` |
| `app/navigation.ts` | app（跨功能协调，§7） | `useNavigation(input)`：实现 `NavigationActions` 并经 Context 提供给功能；其余跳转：页面、设置页的打开关闭和焦点恢复、搜索的开关和焦点、Cmd+K/N、设置页原生快捷键的规则、通知打开 Task、待选的 Task、收件箱页随收件箱离开、`focusPendingRequest` |
| `features/search/useGlobalSearch.ts` | search | 查询词、停顿 180 ms 后发给 Host 的查询、结果页和游标、选中的结果直到它的 Task 显示、「该任务已不可用」 |
| `features/tasks/completion-receipt.ts`、`features/tasks/hooks.ts` | tasks | 完成回执：候选和提示的纯逻辑；标记已读的命令和它的 effect |
| App | 组合 | 订阅 client 的原生事件（通知点击、快捷键）交给导航；把其他功能还在 App 里的部分交给导航（交接的离开、新任务草稿和它的提交、模型设置、搜索的开始和结束）；接纳中枢里打开待选 Task 那一步；说明 Task 在哪里显示交给完成回执；外壳和对话框的 JSX |

**导航 Context 的形状**：`NavigationActions` 没变，仍是 `openTask(taskId)`、`openNewTaskDraft(projectId)`、`openAppPage(route)`、`openSettings(target?)`、`currentPlace()`，一个对象用到 App 卸载。新增的是读面 `navigationStore`，状态是 `{ place: { route, settingsOpen, searchOpen }, settingsFocus }`：功能读「人在哪里」用 `useStore(navigationStore)` 或 `currentPlace()`，写只有 app。`useNavigation` 返回的其余函数只给 App：`closeSettings`、`openSearch`、`closeSearch`、`showSearchResult`、`restoreSearchFocus`、`showPage`、`beginNewTask`、`settingsShortcut`、`taskOpenRequested`、`notificationUnavailable`、`selectTaskWhenListed`、`forgetPendingTask`、`taskPending`、`openListedTask`、`focusPendingRequest`。

**导航 store，以及 `navigationPlace`（#543）换成了什么**：
- main：App 每次渲染比较页面、设置、搜索三项，变了就在渲染期间给 `navigationPlace.current` 赋一个新对象，`currentPlace` 读这个 ref；提供给功能的 actions 调 `navigation.current`，它也在渲染期间赋值。
- 为什么不能留在 React 状态里：`currentPlace()` 既要在渲染期间返回这一次渲染的位置（定时任务页在渲染时记下位置，「立即运行后自动打开」靠它判断人有没有离开），又要在 await 之后返回此刻的位置，而 Context 里的对象身份不变。状态在 React 里时，子组件在渲染期间只能经父组件在渲染时写好的 ref 读到这次渲染的值。
- 现在：位置对象就是 store 的状态。写入方在页面、设置、搜索任一项变化时换新对象，都没变就保留原对象（「每个位置一个对象」由 store 保证）。写只发生在事件、effect 和 store 的监听里，不在渲染时；`currentPlace = () => navigationStore.get().place`。App 用 `useStore(navigationStore)` 渲染，`useStore` 在渲染时直接读 `store.get()`，所以同一次渲染里 App 和下面的功能读到的是同一个对象。给功能的 actions 调「最近一次提交的渲染」的实现，由 `useInsertionEffect` 更新（在所有 layout effect 之前），不再在渲染期间写。
- 用例：`navigation-store`「a place is one object until the page, Settings or search changes」「every reader in a render sees the place that render shows」；`navigation-actions`「a feature reads, through the actions, the place its render shows」「the provided actions run the navigation of the latest committed render」；整页 `navigation-host`「a page reads where the person is in the very render that shows it」：定时任务页在搜索开关之后的那次渲染记下位置，Run now 之后打开它建的 Task（main 上也通过）。
- 变异：写入方总是换新对象、原地改对象；`currentPlace` 改读 layout effect 里更新的 ref（「不在渲染期间写」最顺手的写法，在 App 和 `useNavigation` 各做一次）；actions 不更新到最近的渲染。都拦住。整页用例第一版拦不住 layout effect 那一处：进入定时任务页之后 App 又渲染了一次，页面记下的是后来那次的位置；改成停在页面上开关一次搜索。

**快照接纳中枢里导航的步骤**：
- 收件箱页随收件箱离开：main 不在中枢里，是 App 渲染中途的 `setRoute("workbench")`（渲染期间更新状态）。页面进了 store 以后不能在渲染时写，改成快照 store 的同步监听（`useNavigation` 在 layout effect 里订阅）：快照被接纳或清空（换代、安全代次失效）时、渲染之前，没有收件箱就把页面换回工作台。要求打开收件箱而当时没有收件箱时直接是工作台，和 main 渲染出来的结果相同。它只写导航 store，和账号、审批的监听互不读写，订阅先后不影响结果，代码注释写明了。用例：「the inbox page leaves in the very commit whose snapshot ends the inbox」，用 `Profiler` 记每次提交：新快照和换代两种情况，都没有一次提交「显示收件箱页却没有收件箱」（main 上也通过）。变异：监听换成渲染后的 `useEffect`、`useLayoutEffect`，或者去掉，都拦住。
- 打开待选的 Task（`pendingTaskSelection`）：**留在中枢**，位置不变。实现搬进 `useNavigation.openListedTask`，App 在中枢里调用它，「把输入框为这个 Task 留的草稿转给它」（`pendingTaskDraftSource`，归 PR 15）作为回调传进去。不能改成 store 的监听：它必须在 `dispatch(snapshot.accepted)` 之后 dispatch `task.selected`，因为 reducer 用自己的快照判断这个 Task 能不能选；store 的监听在 `accept` 时执行，那时 reducer 还没拿到新快照，新建的 Task 会被拒掉。用例：「a waiting Task opens in the very commit that first lists it」（`Profiler`：列出 Task 9 的每一次提交里它都已打开）。变异：挪到 dispatch 之前（3 个用例失败）、推迟到之后的任务（1 个），都拦住。

**跳转、焦点、Esc、覆盖层的先后**（逐条核对 main `458638c1`，新实现一致；`navigation-host` 每条都有用例，都在 main 的 App 上通过）：

| 入口 | main 的写法 | 用例 |
|---|---|---|
| 打开设置页（原生快捷键、账号菜单、命令栏的账号反馈、模型设置、Task 内容） | 模型设置开着就先结束它（不还焦点）；设置页没开时记下焦点（模型设置开着时记输入框）；再盖到页面上，页面 inert、不卸载、视图范围不变 | 「Settings opens over the page…」；从模型设置进来的由 `model-setup`「configure opens Models…」覆盖 |
| 关设置页（Esc、返回） | 关掉，下一帧把焦点还给记下的元素 | 同上；「Back closes Settings…」 |
| 设置页原生快捷键 | 会话不可用、正在改名时忽略 | 「Back closes Settings… waits for the session and the rename」 |
| Cmd+K、搜索按钮 | 已开就不动；记下打开者，关掉后焦点回打开者（打开者已不能聚焦时回搜索按钮）；快捷键在会话不可用、模型设置开着、正在改名时忽略 | 「Cmd+K opens search…」「the search button…」「Cmd+K and Cmd+N wait while a Task is renamed」 |
| 搜索盖在设置页上时按 Esc | 先关搜索（焦点回设置页里的打开者），再按 Esc 才关设置页 | 「Escape closes search over Settings first…」 |
| 选中搜索结果 | 打开 Task；它显示后关掉设置页（不还焦点）和搜索，焦点给 Task 的舞台；没显示就说「该任务已不可用」，搜索留着 | 「a query reaches the Host…」「a result the latest view no longer lists…」「a result whose Task the next view drops…」「only the page the search asked for…」 |
| Cmd+N | 新任务草稿，下一帧聚焦输入框；会话不可用时忽略 | 「Cmd+N opens the new task's draft…」 |
| 通知点击 | 只在它的代次、会话可用时：关设置页、模型设置、搜索（焦点去「外部」，不还）；到工作台；待选这个 Task；等已提交视图，之后没列出就说不可用；更旧代次的丢掉 | 「a notification opens its Task…」「…does not list says so」「…the client cannot read…」「…waits for the session…」「a notification closes search without giving focus back…」 |
| 点当前页面的导航 | 什么也不做，待选的 Task 留着；别的页面放掉它 | 「the page already shown keeps a Task waiting to open…」 |
| 「需要你处理」按钮 | 滚到请求，下一帧聚焦 | 「the request that needs attention gets focus…」 |

刷新规则：导航只有通知跳转等已提交视图（失败归连接报告，只放掉待选）；Cmd+N 和新任务按钮打开的草稿，已有提交建好的 Task 时也等一次。完成回执不等视图。都照原样。

**代次语义差异**（D9）：**没有**，描述用户可见行为的断言一行没改。导航和搜索原来就不跨代次做事：通知按自己的代次走，更旧的丢掉；搜索在新代次、新安全代次时回到第一页（main 就这样，用例「search pages through the Host's results and starts over…」）。完成回执没有改走 `useHostCommand`：effect 的 `current` 已经丢掉作废的答复，换代时快照被清空，候选随之没有，旧答复也就作废；改走 `useHostCommand` 用户看不到任何不同。

核对过的结构变化，都不改用户看到的行为：
1. 位置对象：要求打开收件箱而没有收件箱时，main 在一次渲染里先后造出「收件箱」「工作台」两个位置对象，现在不换（本来就在工作台时）。读位置的只有定时任务页，在工作台上它没有挂载；而且没有收件箱时这个按钮不显示。
2. 给功能的 actions 调「最近一次提交的渲染」的实现，main 调「最近一次渲染的」。渲染之外的调用两者相同，没有功能在渲染时调用它们。
3. 收件箱页的离开从渲染中途挪到快照接纳时，提交序列相同（见上）。
4. 设置页原生快捷键的订阅依赖从 `[bridgeUnavailable, client, renameEditor]` 换成 `[client, settingsShortcut]`（随会话可用和「是否在改名」变）：改名时 main 每敲一个字重订一次，现在不重订；这期间快捷键本来就被忽略，改名结束时两者在同一次渲染重订，拿到同一个 `openSettings`。Cmd+K/N 的监听同理（`renameEditor` 对象换成 `renaming` 布尔值）。
5. 通知、Cmd+K/N 两个 effect 和搜索的 effect 在 App 里的先后位置变了，它们和别的 effect 互不读写；搜索选中的 layout effect 现在排在附件的几个 layout effect 之后，同理。
6. `openNewTaskDraft`：输入框记下草稿来源从 dispatch 之后挪到之前，同一个事件里。
7. 关搜索时「焦点去处、清内容、关」在同一批，main 是「焦点去处、清选中、关、清查询」，同一批。

**测试改动**（§10.2 允许的两类，PR 正文逐处列出）。描述用户可见行为的断言一行没改。
- §10.3 `frontend-boundaries:1030`「Settings is a full content overlay that preserves the App mount」：读 App 的四条（`settingsOpen` 的 `useState`、`settingsRestoreFocus` 的 ref、焦点恢复、`overlay={ settingsOpen ?`）换成 `navigation-host` 的行为测试「Settings opens over the page and keeps it mounted; closing returns focus where it was」（在覆盖层里、页面 inert、Task 列表和打开的 Task 都还在、视图范围不变、Esc 后焦点回打开处）和「Back closes Settings and returns focus…」。读外壳、store 的断言和两条 `doesNotMatch` 照旧（提交 2 去第一条，提交 3 去其余三条）。
- §10.3 `task-completion-receipt:71`：两条源码断言换成 `navigation-host`「an answer for an earlier completion leaves the later one's reminder hidden」「a completion is not marked while Settings or search covers it, or the new task's draft shows」；纯逻辑的导入路径改到 `features/tasks/`（提交 5）。
- `frontend-boundaries`「draft Workspace selection stays local until Task creation」：`onSelectTask={(id) => { openTask(id)` 改成 `navigation.openTask(id)`（调用名，提交 3）；`openTask(result.taskId)` 改读 `features/search/useGlobalSearch.ts`（提交 4）。
- 调用名（D13，提交 5）：`bridge-client`「Task completion acknowledgement preserves exact Task and Run identity」2 处 `client.markTaskCompletionSeen` → `client.tasks.markCompletionSeen`。
- 边界测试：R10 的 `App.tsx` 上限 39 → 38。
- 新测试 37 个：`navigation-host` 31 个（提交 1 的 19 个，之后加 12 个：渲染时的位置 1、搜索 6、待选的 Task 1、改名时的快捷键 1、通知盖在搜索上 1、完成回执 2；31 个都在 main 的前端上通过），`navigation-store` 4 个，`navigation-actions` 2 个。删掉 `task-completion-receipt` 的源码断言用例 1 个。

**变异检查**，46 处（提交 2：6，提交 3：21，提交 4：12，提交 5：7），每次只跑相关的一两个文件，每个测试限时 30 秒，每个进程堆上限 2 GB（这些文件在看门狗下不变异时峰值 0.6 GB）。42 处被拦住，4 处拦不住，都是用户看不出差别的：
- 提交 2：写入方总是换新对象、原地改对象；`currentPlace` 改读 layout effect 更新的 ref；收件箱监听换成 `useEffect`、`useLayoutEffect`，或去掉。
- 提交 3：待选的 Task 在 dispatch 之前打开、推迟到之后；关设置页不还焦点；关搜索不清内容、开搜索不清「已不可用」；通知关搜索时不认「外部」；Cmd+K/N 不看改名、不看会话；设置页快捷键不看改名；通知不关设置页、把焦点还给打开者、不待选、不丢更旧的代次、不等会话；点当前页面也放掉待选；actions 不更新到最近的渲染；`currentPlace` 改读 layout effect 的 ref；从模型设置进设置页时焦点不记输入框、不结束模型设置；不看归档；不监听收件箱。
- 提交 4：防抖 0 ms；换代、换安全代次不回第一页；过期页不回第一页；空页不自动翻页；选中的 Task 没显示时不说不可用；选中时不核对最新快照的页；输入不清「已不可用」；「回到第一页」不出现；Task 显示后不关搜索；关搜索不清查询；渲染时不核对游标；去掉「已有选中」的守卫。
- 提交 5：丢掉 `current`；出错不记失败；重新确认时不清失败；提示不看失败；effect 每次渲染都跑；失败后不再确认；App 去掉「草稿时不交 Task」。
- 拦不住的 4 处：
  - 通知关搜索时不认「外部」：去处是「外部」时，后面两个分支本来都不动焦点，这个提前返回是多余的。为它补的用例「a notification closes search without giving focus back to what opened it」拦住的是「把焦点还给打开者」。
  - 不丢更旧代次的通知：它留在状态里，但代次只增不减，永远不会被执行，下一个通知又会覆盖它。
  - 去掉「已有选中」的守卫：同一次渲染里两次点击读到的都是闭包里的 null；跨渲染时，选中在同一次提交里就由 layout effect 结算掉了。
  - 去掉「草稿时不交 Task」：reducer 保证打开草稿时没有当前 Task，`activeTask` 本来就是 null。
- 第一轮漏掉、补了用例的：`currentPlace` 改读 layout effect 的 ref（整页用例改写，见上）；防抖 0 ms、选中的 Task 没显示、选中时不核对页、渲染时不核对游标（补 3 个用例）；丢掉 `current`（补「同一个完成被重新确认、旧答复后到」）。补完重跑，各自只拦住对应的用例。

**和方案的差异**：

| 项 | 方案 | 实际 | 原因 |
|---|---|---|---|
| App.tsx 减少 | −350 ~ −450 | −343（6,321 → 5,978） | 留在 App 的：client 原生事件的订阅（R7 不让 `app/navigation.ts` 拿 client）；新任务草稿的准备 `prepareNewTaskDraft`（输入框，PR 15）；交接的离开；接纳中枢里打开待选 Task 那一步和草稿转移；搜索对话框的 JSX；文档焦点；通知文案注册；外壳里的主导航 JSX |
| 导航状态 | §3.2：`stores/navigation` 放页面、当前任务、新任务草稿、设置目标、搜索是否打开 | 页面、设置、设置目标、搜索进了 store；当前任务和草稿（`activeTaskId`、`draftOpen`、`draftProjectId`）还在 App 的 reducer | reducer 用自己的快照判断能不能选中 Task（`task.selected`，以及快照接纳时清掉不能选的），拆开要先拆 reducer；本 PR 不需要，见「留给后面 PR 的」 |
| 快捷键 | §7：Cmd+K/N 在 `app/navigation.ts` | Cmd+K/N 的监听和设置页原生快捷键的规则在 `app/navigation.ts`；原生事件的订阅留在 App | R7：只有功能的 hooks 和 `provider.tsx` 能拿 client，app 的新文件 R10 上限是 0 |
| `focusPendingRequest` | §10.14：「通知跳转后聚焦请求」，归导航 | 搬到导航 | 核对代码：它不是通知跳转用的，是 Task 头部和任务面板里「需要你处理」按钮（`focusPendingFromTaskPanel`）用的。按说明归导航 |
| 中枢 | §7：属于功能的那一步改成同步订阅 | 收件箱页离开改成快照 store 的同步监听；打开待选的 Task 留在中枢 | 见「快照接纳中枢里导航的步骤」 |
| 完成回执 | §3.3：`completion-receipt.ts` → `features/tasks/` | 搬了，另加 `features/tasks/hooks.ts`；`document-attention.ts` 按 §3.3 留在 app，App 把文档焦点传进去 | — |
| 方案行号 | §7 的行号 | 以代码为准：main `458638c1` 上通知 2049-2132、`onSnapshot` 2137-2238、`openNewTaskDraft` 和快捷键 2352-2425、`focusPendingRequest` 2446、`openTask` 到 actions 2805-2880、搜索结果打开 Task 4228-4276 | — |

**看到但没改的**（已记入 §13）：
- 设置页开着时再按一次原生「打开设置」快捷键，之后关掉设置页，焦点丢到 body（main 上就是这样，已用不提交的探针复现）。
- App 里还有渲染期间写的东西：`feedbackWriter.setContext`（反馈 store 的「在看哪里」）、`attachmentAudience`、`composerDraftRef` 等十几个 ref。和 #543 同一类，归各自的功能。

**留给后面 PR 的**：
- 当前任务和新任务草稿的导航状态（`activeTaskId`、`draftOpen`、`draftProjectId`）进 `stores/navigation`：要先把 reducer 按快照和导航拆开，任务列表（PR 10）或之后再定。**12-14 PR 10 定**：不在 PR 10 做，在 PR 12 的形状提议里定、PR 14 做，理由见 §10.17「判断」第 1 条。
- 待选 Task 的草稿转移（`pendingTaskDraftSource`）和新任务草稿的准备（`prepareNewTaskDraft`）随输入框（PR 15）。
- 原生事件的订阅（通知点击、快捷键）：§3.1 的 `app/native-events.ts`，要先定 app 层怎么拿 client 的事件（R7）。通知文案注册（`metawork.host.notifications`）的归属一起定。
- 还经 props 拿导航回调的功能视图（`PluginNavigation`、收件箱和 MCP 的「连接器」、`TaskContent` 的 `onOpenSettings`、`AccountIdentity`、`SkillsManagement` 的「使用」）可以改用 `useNavigationActions()`，随各自的 PR。
- 审批第 3 步的 PR B 要给「工作台」导航图标加角标：主导航还是 App 交给外壳的 `navigation` slot（`primary-navigation` 里的 `Tooltip.Trigger`，「工作台」是第一项），本 PR 没动它的结构。

**检查**（HEAD 为提交 5）：
- `tsc` 和边界测试每个提交都单独过。
- 每次跑测试前，脚本都先真正等到机器上没有 `zig`、`node --test` 在跑才开始（审批第 3 步的会话在跑 Zig；这几次开始时都已空闲。单个轻量文件除外）。都在看门狗下：每个进程堆上限 2 GB，整个进程树的工作集超过上限（定向 12 GB，完整 14 GB）就杀。
- 每个代码提交上跑的定向批次（逐个检出提交，工作区干净）：8 个整页套件，加 `navigation-host`、`navigation-store`、`navigation-actions`（有就跑）、`app-navigation`、`composer-controls`、`task-completion-receipt`、`bridge-client`、`scheduled-tasks-host`、`scheduled-tasks`、`settings-host`、`approvals-host`、`workspaces-host`、`store-bindings`、两个边界套件、`feedback-coordination`、`feedback-store`、`models-host`、`account-menu`、`account-panel`、`task-approval-mode`、`attachment-receive`、`host-session`、`app-connection`、`host-command`、`i18n`：提交 2 1,148/1,148（峰值 6.55 GB），提交 3 1,155/1,155（6.60 GB），提交 4 1,159/1,159（6.64 GB），提交 5 1,160/1,160（6.69 GB），每次 83–97 秒。
- `navigation-host` 在 main 的前端上跑过（`git checkout 458638c1 -- frontend/src`，跑完还原）：31/31，说明它钉的就是 main 的规则。
- 完整 `npm run test:node`（提交 5）：2,131 个，2,121 通过、10 跳过、0 失败；比 main 多的 36 个就是本 PR 新增的 37 个减去删掉的 1 个。峰值 8.24 GB，用时 101 秒。
- `npm run check`（wire 检查、`tsc --noEmit`、SDK 检查）、`npm run format:check`：通过。它们在 worktree 下生成的 `.zig-cache`、`zig-pkg/` 用完已删（删前确认里面没有 junction）。
- `git diff --stat 458638c1..HEAD`：没有 CSS、`i18n/`、`contracts/`（含 `__fixtures__/`）、`build.zig`、Zig 文件的改动。DOM 结构不变：搜索对话框、设置页、主导航渲染的是原来的 JSX，只是状态和回调换了来处；新加的 hook 不渲染元素。

### 10.17 功能迁移 10 实施记录：任务列表（12-14，基于 main `e86642a3`）

**提交**（每个提交单独通过 `tsc` 和边界测试；测试批次见「检查」）：
1. `test(renderer): pin the Task list commands as the whole App runs them`：新测试文件 `task-list-host`，经整页 App 钉住 main 的规则。`metawork.tasks` 的命令在 client 的原生桥上按命令名回答，所以后面每个提交跑的是同一个文件。只加测试，在 main 的 App 上 13/13 通过；后面的提交不改这 13 条的断言。
2. `feat(renderer): observe the registry keys a view chooses as it renders`：`services/react` 加 `useHostCommandsPending()`（见「共享原语的补充」）。
3. `refactor(renderer): move the Task list's requests into services/requests`：D13，`metawork.tasks` 里任务列表的 6 个请求搬进 `TaskRequests`。R10：38 → 33。
4. `refactor(renderer): hold a Task's operations under task:<id> through useHostCommand`：`task:<id>` 改走共享登记，删掉 `stores/pendingScopes.ts`；任务列表的 Host 请求改走 `useHostCommand`；D9 用例。
5. `refactor(renderer): move the Task list out of App`：任务列表的命令、对话框、归档提示和归档节的状态进 `features/tasks`，经 `TaskListProvider` 给下面的视图，`ArchivedTaskSettings` 自己取；`features/tasks/hooks.ts` 改成 `hooks/` 目录；§10.3 标给 PR 10 的三条源码断言改掉。R10：33 → 32。
6. `refactor(renderer): drop the Task information trigger ref nothing reads`：见「判断」第 2 条。
7. `test(renderer): pin what the mutation check found untested in the Task list`：变异核对发现的 6 处没有用例（见「变异核对」），补了 6 个用例，都在 main 的 App 上通过。
8. 本节、§10.1 第 10 行、§10.3、§10.7、§10.12、§10.15 和 §10.16 的「留给后面 PR 的」、§13。

审查后补的（12-14，独立审查没有 P1/P2，5 条 P3，见「审查后的修改」）：
9. `fix(renderer): end a Task's pin or project feedback when the command is not sent`
10. `test(renderer): hold the Task list's generation tests to what they can show`
11. 本节的更新。

用户定了「点了什么也不做的控件要显示成不可用」之后补的（12-14，各自独立的提交，见「有意改变的行为」）：
12. `feat(renderer): make Add project unavailable while a directory choice is in flight`
13. `feat(renderer): make a held Task's rename, archive and delete unavailable`
14. 本节、§10.15、§13 的更新。

App.tsx 5,978 → 5,343（−635，方案估 −700 ~ −780）：提交 3 ±0（调用名），提交 4 +21，提交 5 −654，提交 6 −2。差的部分见「和方案的差异」第一行。

**清点**（核对 main `e86642a3`）：
- `metawork.tasks` 里任务列表的请求 6 个：`rename`、`archive`、`delete`、`setPinned`、`setProject`、`recoverHistory`。App 各 1 个调用点：改名 3758、归档和恢复 3822、删除 3909、置顶 2566、移到项目 2524、历史恢复 5252。
- `task:<id>` 的发起方 5 个，都经 `beginTaskPendingOperation`（2346）进 App 自己的 `PendingScopes`（562）和 `taskPending`（527）：改名 3754、归档和恢复 3813、删除 3896、Task 的模型选择 `selectModelForTask` 2382、压缩 `compactTask` 3572。结束都经 `endTaskPendingOperation`（2354，只在原代次撤），换代由中枢 `resetFeedbackContext` 整个清空（831-832）。
- 任务列表的局部状态：改名对话框 `renameEditor`（446）和输入法、输入框的 ref；删除确认 `deleteTargetId`、`deleteError`、`deleteDialogRevision`、打开者；归档提示 `archiveNotice`；归档行的错误 `taskArchiveErrors`；归档节的查询词 `archivedQuery`（417）。换代时由 `resetFeedbackContext` 清空（833-838）。
- 置顶、移到项目、历史恢复不占 `task:<id>`。
- 代次判断：只有归档在每次 await 之后比较代次（`current()`，3818）；改名、删除、置顶、移到项目的答复换代后照样回来，在新代次里等一次已提交视图（反馈已被换代重置，settle 无效）；删除的 `current()` 只管对话框的错误。历史恢复直接调 client。
- 方案行号：§6 表没给 `task:<id>` 的行号；§10.3 的 `frontend-boundaries:216`、`:248` 现在在 `:959`、`:987`。以代码为准。

**结构**：

| 位置 | 归属 | 内容 |
|---|---|---|
| `services/requests/tasks.ts` | services | `TaskRequests` 多 6 个请求（D13） |
| `services/react/host-command.ts` | services/react | `useHostCommandsPending()`（见「共享原语的补充」） |
| `features/tasks/hooks/task-list.ts` | tasks | `useTaskList(input)`：任务列表的命令和显示它们的状态；`TaskListProvider`、`useTaskListContext()` |
| `features/tasks/hooks/completion-receipt.ts` | tasks | 原 `features/tasks/hooks.ts`，一字未改（`useCompletionReceipt`） |
| `features/tasks/TaskRenameDialog.tsx`、`TaskDeleteDialog.tsx` | tasks | 改名对话框、删除确认，原 App 里那两段 JSX |
| `features/tasks/TaskArchiveNotice.tsx` | tasks | 归档提示和撤销（视图 `ArchiveNotice` 不变）；撤销后焦点去输入框还是 Task 那一行，输入框是 app 的，由 `focusComposer` 告诉它 |
| `features/tasks/TaskHistoryRecovery.tsx` | tasks | 历史持久化损坏时的提示和恢复，原 App 侧栏里那段 `ConfirmationNotice` |
| `features/tasks/TaskProjectFeedback.tsx` | tasks | Task 移到项目、置顶失败的提示，原 App 的 `renderProjectFeedback` |
| `features/tasks/ArchivedTaskSettings.tsx` | tasks | 改为自己取：查询词、错误、恢复、删除从 `TaskListProvider`，进行中从共享登记 |
| App | 组合 | 调 `useTaskList` 持有唯一实例并经 `TaskListProvider` 提供；`<TaskList>` 的 JSX（它的项目标题、加项目是 workspaces 的 slot）；`selectModelForTask`、`compactTask` 只把忙闲换成 `task:<id>`；中枢在换代时调 `taskList.startGeneration()` |

- `useTaskList` 的输入：App 渲染的快照、`snapshotLoaded`、反馈 store 的写入方（`TaskListFeedback`，R8，先例 PR 5 的 `ModelFeedback`）、`GenerationNow`（`hostConnection.generation`，先例 PR 7）、`openTask`（改名先打开它改的 Task）。页面和设置页是否打开从导航 store 读。
- 窄端口：`{ tasks: Pick<TaskRequests, 6 个请求> }`。
- 一个 `useHostCommand({ exclusive: true })` 实例持有 `task:<id>`，一个不带选项的实例发 Host 请求（PR 8 的写法）：内层的答复换代后就是 `stale`，在那里结束，不等视图、不显示；外层的 key 盖住等视图的这段，和 main 一样到最后才放。
- 视图 `TaskList`、`ArchivedTasks`、`ArchiveNotice` 的 props 和 DOM 都没改。

**实例为什么挂在 App、为什么用 Context**：
- 对话框和提示跨视图：删除从任务列表的菜单和设置页的归档节打开，确认框盖在哪一页上都一样；归档提示由列表里的归档发出，撤销和归档节的恢复都会改它；归档行的错误由列表里的归档、提示的撤销和归档节的恢复写，显示在设置页里。它们都活过发起它们的视图（设置页关了再开，错误和查询词还在，main 就是这样）。所以实例挂在 App 上，和账号、审批同理（§10.11、§10.14）。
- 说明要求 `ArchivedTaskSettings` 改为自己取，组合页不再转手：所以由任务功能导出 `TaskListProvider`，App 把实例放进去，归档节、对话框、提示经 `useTaskListContext()` 取。§10.10 当时说「功能导出一个 provider 由 app 放在外壳上，机制更多」，没加；这次有了要它的使用方。
- 没放进 store：实例里有 `useHostCommand` 的状态和 React 的 ref，不是纯数据；放进 store 还要另给写入口。

**`task:<id>` 的读方**（逐一核对 main `e86642a3`，现在都经共享登记）：

| 读的是什么 | 读方 | main 行号 | 现在 | §6 表 |
|---|---|---|---|---|
| 当前 Task 的 `taskMutationPending` → `taskMutationDisabled` | 输入框移除附件的守卫、斜杠命令 `/compact` | 1641-1644（3466、4205） | `App.tsx:1618`（经 `useHostCommandsPending`） | **漏了**（表里只写了「任务列表、设置页的归档区、撤销」） |
| 改名对话框的 `renamePending` | 改名对话框（忙闲、输入框和按钮禁用） | 1648 | `features/tasks/hooks/task-list.ts:228` | 算「任务列表」 |
| 同上（同步读 `PendingScopes`） | 关闭改名对话框 `closeRenameDialog` | 3730 | `task-list.ts:391`（读渲染出来的登记） | 同上 |
| `taskPending` | 改名、归档、删除自己的守卫 | 3747、3806、3890 | 发起方 `exclusive` 按 key 判断 | 发起方自己 |
| `taskPending` | 设置页归档行的忙闲 | 5482 | `ArchivedTaskSettings.tsx:27` | 有（「设置页的归档区」） |
| `taskPending` | 归档提示的撤销 | 5782 | `task-list.ts:661` | 有（「撤销」） |
| `taskPending` | 删除确认的删除按钮 | 5930 | `task-list.ts:650` | **漏了** |

- 发起方之间的互斥原来靠 `PendingScopes` 同步判断，现在靠 `exclusive` 加 key 同步读登记（`runtime.isPending`），跨实例、跨功能一样：App 的模型选择、压缩和任务列表的改名、归档、删除在同一个 key 上一次一个。
- 关闭改名对话框原来同步读 ref，现在读渲染出来的登记；差别只在同一个事件里、React 还没渲染之前（PR 8 读方表同理）。
- 新代次开始时登记里旧代次的 key 立即不算，和原来中枢清空 `taskPending` 是同一帧；旧调用回来时只撤自己那一条。

**共享原语的补充**（提交 2）：
- `useHostCommandPending(key)` 的 key 在 hook 调用时就定了，一个列表（归档节的每一行、提示和对话框各看各的 Task）没法用它。
- `useHostCommandsPending()` 返回一个判断函数：对任一 key 答的和 `useHostCommandPending` 一样（当前代次里在途；按安全代次划界的调用还要在当前安全代次）。登记、代次、安全代次一变就换一个新函数，所以读方随之渲染。语义照 TanStack 按 `mutationKey` 过滤的 `useMutationState`。key 的封闭清单（D4）不变。
- `host-command` 1 个用例；3 处变异（不看代次、不看安全代次、登记变了不换函数）都拦住。

**刷新规则和反馈顺序**（逐个核对 main `e86642a3`，新实现一致；`task-list-host` 和 `task-archive-visibility` 有用例）：

| 命令 | main 的写法 | 规则 | 新实现 |
|---|---|---|---|
| 改名 | 守卫 → 占 key → Host；成功：关对话框，再等视图（吞错）；超时：等视图，看视图里标题对不对，关掉或说未确认；失败：等视图（吞错），再说失败；最后撤 key | 对话框在 Host 答复后、读视图前关；失败在读视图后才说；key 一直到读完视图 | 外层持 key（`exclusive`），内层发 Host 请求，后面照原样写在调用里 |
| 归档、恢复 | 占 key → begin 反馈 → 清这一行的错误 → Host；每次 await 后比较代次；成功：等视图 → 发提示 → settle；超时：等视图 → 发提示或说未确认 → settle；失败：归档的先发失败提示 → 等视图 → 记这一行的错误 → settle | 同左 | 同上；内层的 `stale` 就是原来答复后的第一处代次比较，等视图之后的比较照旧读 `GenerationNow` |
| 删除 | 占 key → begin → 清错误 → Host；成功：关确认 → settle → 等视图；超时：等视图 → 说未确认 → settle；失败：等视图 → 说失败 → settle | 成功时确认在读视图前关；错误只在原代次、原对话框里显示 | 同上 |
| 置顶、移到项目 | begin → Host；结果：settle → 等视图（吞错）；抛错：等视图 → 按超时和最新快照判断已确认、未确认或失败 → settle | 结果先显示后等视图；失败先等视图再解释 | 一个不带选项的实例发 Host 请求，其余照原样；请求没发出（会话已不可用）时把已 begin 的反馈 settle 为空（提交 9） |
| 历史恢复 | 直接调 client，不等视图 | 同左 | `settledValue` 交回结果；过期用 `StaleHostCommandError` 拒绝，`recoverHistory` 认出它返回 `undefined`（`ConfirmationNotice` 的约定，§10.10） |
| 模型选择、压缩 | 占 key → 原来的流程 → 撤 key | — | 外层 `taskOperation.run` 持 key，`call` 里是原来的流程，一字未改；续体归输入框（PR 15）和 Run（PR 13–15） |

`refresh` 选项做不到的照原样写在调用里：改名、删除要在等视图之前改对话框，归档要在等视图之后再比较代次，选项都是先等视图再交回结果。

**快照接纳中枢里任务列表那一步**：
- 原来是 `resetFeedbackContext` 里清 `taskPendingScopes`、`taskPending` 和任务列表状态的 8 行（831-838），在 `onGeneration` 里调。
- 现在：`taskPending` 不用清（登记按代次记账）；任务列表的状态由 `taskList.startGeneration()` 清（错误、提示、改名、删除确认、对话框版本），在同一个位置调，同一批渲染。它是 `useCallback`，只用 setter 和 ref，身份不变，中枢的 effect 不重订阅。
- 没照账号的做法改成「快照 store 清空时重置」：store 在安全代次失效时也会清空，main 在安全代次失效时不清任务列表（用例「security refresh preserves … intent through an unloaded snapshot」）。和审批同理（§10.14）。

**代次语义差异**（D9，逐条列出，每条都有测试，在 `scripts/task-list-host.test.mjs`）：
1. 换代后才回来的改名答复（成功或失败）不再在新代次里等已提交视图。原来在新代次里等一次视图。显示上没有差别：换代时对话框已经关掉，main 上迟到的答复也改不了它。测试：「a rename answered in a newer generation reads no view」。
2. 换代后才回来的删除答复同上（确认框已关，main 上迟到的答复只在原代次、原对话框里写错误）。测试：「a deletion answered in a newer generation reads no view」。
3. 换代后才回来的置顶、移到项目的答复（成功或失败）同上。原来的 settle 因反馈已被换代重置而无效，所以只差在等视图。测试：「a pin answered in a newer generation reads no view」「a project change answered in a newer generation reads no view」。
4. 会话不可用时确认历史恢复，不再发出，提示说恢复失败。原来照样发出（`ConfirmationNotice` 的确认按钮不看 `disabled`，同迁移 1 的差异 3）。测试：「a history recovery confirmed after the session became unavailable is not sent」。
5. 换代后才回来的历史恢复答复不再显示，等待照常结束。整页 App 里看不出来：换代时快照被清空，提示随之卸载，新代次里是一个新的提示；只有换代和新快照挤进同一批、提示没卸载时才不同。测试直接渲染组装组件：「without a remount, a history recovery answered in a newer generation shows nothing and ends its wait」。
- 归档原来就在答复后比较代次，没有差异。模型选择和压缩的续体没改（见刷新规则表），没有差异。
- 会话不可用时改名、归档、删除、置顶、移到项目原来就由各自的守卫挡住，现在先由守卫、再由 `useHostCommand` 挡住，都不发出，不算差异。

核对过的结构变化，都不改用户看到的行为：
1. 关闭改名对话框的判断改读渲染出来的登记（见读方表）。
2. 改名关闭的 effect 和删除目标的清理 effect 随 `useTaskList` 挪到 App 里调用它的位置（原来一个在 1651，一个在 903）。它们只在条件成立时 setState，读的值和原来同一次渲染；同一次提交里别的 effect 不读这两个状态。
3. 归档节、两个对话框、提示和侧栏里的提示原来由 App 读状态渲染，现在由各自的组件经 Context 读同一个实例；同一次 App 渲染里取值，同一次提交。
4. Task 的「移到项目、置顶失败」提示原来是 App 的渲染函数，现在是组件 `TaskProjectFeedback`，自己读反馈 store（`useStore` 在写入方的批次里渲染，§10.7），没有条目时返回 null，DOM 不变。

**判断**（说明要求写明结论的三件）：
1. **当前任务和新任务草稿的导航状态（`activeTaskId`、`draftOpen`、`draftProjectId`）不进 `stores/navigation`，本 PR 不做。** 原因：
   - 任务列表不需要：它只读 `activeTaskId` 来高亮当前那一行（App 传），打开 Task 走 `navigation.openTask`。本 PR 拆 reducer 换不来任务列表的任何东西。
   - 拆 reducer 动的是接纳顺序：reducer 在接纳快照的同一次转换里清掉不能选的 Task（`snapshot.accepted`），换代时清空选择（`generation.started`），`task.selected` 用 reducer 自己的快照判断能不能选，中枢里打开待选 Task 那一步必须排在 `dispatch` 之后（§10.16）。拆出来就要同时改这三处和 `selectActiveTask`（它用 reducer 合并过 `taskPage` 的快照加上选择算出当前 Task）。
   - 读这三项的主要是输入框的草稿（`useTaskDrafts`、`newTaskDraftId`）、视图范围、任务内容和任务面板，都在 PR 11–15。reducer 剩下的事（按 `taskPage` 合并 Run）是任务内容的。
   - **建议**：在 PR 12 的形状提议里定（它本来就要定接纳中枢和 reducer 归谁），在 PR 14（Run 和任务内容，reducer 的 `taskPage` 合并随它走）里做；最晚 PR 15 之前。
2. **App 里算出来没用到的值**：
   - `taskInformationTrigger`：**删了**（提交 6）。它从 `1d7fcb91`（09-09）加进来就只传给 `TaskInformation` 的 `triggerRef`，仓库历史里从没读过它的 `.current`（`git log -S` 核对）。`TaskInformation` 只把它挂在 `Popover.Trigger` 的 `ref` 上，这个 prop 本来就可选；删掉不改 DOM。
   - 落在任务列表的：**没有**。`tsc --noUnusedLocals` 核对过 App：没用到的只有 `metaskProvider`（输入框的模型 props，PR 15，§10.12 已记）、`currentTaskStatus`（当前 Task 头部的状态文字，任务内容，PR 14）和 4 个 import（`Message`、`ShellStatus`、`RendererBridgeContractError`、`WorkspaceView`，main 上就是这样，不属于任务列表）。本 PR 搬走代码后变成没用的 10 个 import 已一起删掉。
3. **加项目在途时「添加项目」按钮禁不禁用**（用户可见）。**12-14 用户定：在途时禁用**，连同任务菜单一起，规则是「点了什么也不做的控件要显示成不可用」；做法和改前改后见「有意改变的行为」。下面是当时交给用户的分析。main：按钮的 `disabled` 是 `taskMutationDisabled`，App 传的是 `appMutationDisabled`（只看会话可用），所以 `workspace.choose` 在途时按钮可点，点了 `useWorkspaceChoices.addProject` 因 `exclusive` 返回 `busy`，什么也不发、什么也不显示；输入框的目录选择器在途时是禁用的。两种做法：
   - a. 不禁用（现状）：点了没有反应，也没有说明。
   - b. 在途时禁用：App 把 `workspaceChoosing` 合进传给 `TaskList` 的那个值，或者给 `TaskList` 加一个加项目专用的 `disabled`。前者会连带禁用任务菜单里的其他操作，所以要后者，`TaskList` 多一个 prop，加一条整页用例。

**测试改动**（§10.2 允许的两类，PR 正文逐处列出）。描述用户可见行为的断言一行没改。
- 调用名（D13，提交 3）：
  - `bridge-client` 3 处：`client.recoverTaskHistory` → `client.tasks.recoverHistory`；`client.setTaskPinned`（2 处）→ `client.tasks.setPinned`。
  - `task-archive-visibility`：多加载 `TaskRequests`；夹具键 `deleteTask`、`renameTask`、`setTaskArchived` → `"tasks.delete"`、`"tasks.rename"`、`"tasks.archive"`，打桩循环把 `tasks.` 开头的打到 `TaskRequests.prototype`；`BridgeClient.prototype` 上的 `setTaskProject`（4 处）、`setTaskPinned`（2 处）改到 `TaskRequests.prototype` 的 `setProject`、`setPinned`。
- 删掉的单元测试（提交 4，`PendingScopes` 随 `pendingScopes.ts` 删掉）：
  - `app-store`「pending scopes isolate unrelated mutations and reject duplicate admission」：key 的互斥和隔离由共享登记的用例覆盖（`host-command`「the pending registry counts by key and generation」「a key is shared…」），行为由 `task-list-host`「…holds the Task until it is」覆盖（同一个 Task 的另一个操作不发，另一个 Task 照发）。
  - `task-stop-feedback`「retiring a connection clears its stop latch before a new operation」：停止的锁存（`cancelPendingTasks`，Run 的）原来也用这个类，现在是 `Set`，`.clear()` 照旧在中枢里；换成 `task-list-host` 的行为测试「a stop left unanswered by an older generation does not hold the Task's stop in a new one」（在 main 的 App 上也通过）。
- 源码断言（§10.3 标给 PR 10 的，提交 5）：
  - `frontend-boundaries`「Task persistence failure remains diagnostic without blocking mutations」（原 `:216`，现 `:959`）：`<ConfirmationNotice…task-persistence-error…actionAvailable=` 改读 `features/tasks/TaskHistoryRecovery.tsx`，另加一条断言 App 在 `<TaskList` 之前挂 `<TaskHistoryRecovery`。其余几条（`appMutationDisabled`、`taskMutationDisabled`、`<TaskList…tasks=`）读的还是 App，照旧。
  - `frontend-boundaries`「degraded Task history does not create a permanent sidebar alert」（原 `:248`，现 `:987`）：删掉，换成 `task-list-host` 的行为测试「a damaged Task history offers recovery … a degraded one offers nothing」（在 main 的 App 上也通过）。
  - `frontend-boundaries`「timed-out mutations resync from Host state without automatic replay」：读 App 的那条正则删掉（§13 第九条建议的），换成行为测试：`task-list-host` 的删除、恢复超时两条，加上 `task-archive-visibility` 已有的改名、归档、移到项目、置顶超时用例；那条正则在 App 里实际也盖着压缩和模型选择，审查后补了这两条（提交 10：「a compaction whose answer is lost holds its Task until the view is read, and is not sent again」「a model choice that fails holds its Task until the view is read, and is not sent again」）。读 `services/client.ts` 的三条照旧。
  - §10.3 `:256`（现 `:995`）的 `onSelectTask={(id) => { navigation.openTask(id)`：`<TaskList>` 的 JSX 留在 App，没动，断言照样成立。
- 接线：
  - `settings-host` 的 `AppSettings` 不再给设置页传 `archive`，改为调 `useTaskList`、用 `TaskListProvider` 包住设置页（App 的做法）；多加载 `features/tasks/hooks/task-list.ts`。归档节的用例内容没动。
  - `task-completion-receipt` 一行注释里的路径随 `hooks.ts` 改成 `hooks/completion-receipt.ts`。
  - `navigation-host` 多从测试库取 `within`（提交 7 的新用例用）。
- 边界测试：R10 的 `App.tsx` 上限 38 → 33（提交 3）→ 32（提交 5）。
- 新测试 37 个：`task-list-host` 32 个（提交 1 的 13 个钉住 main；提交 4 的 8 个：停止锁存 1、两个跨功能占 key 的 2、D9 5；提交 5 的 1 个；提交 7 的 5 个；提交 9 的 1 个；提交 10 的 2 个；提交 13 的 2 个），`workspaces-host` 2 个（提交 12），`navigation-host` 1 个（提交 7），`host-command` 2 个（提交 2、提交 10）。删掉 3 个：两个 `PendingScopes` 的单元测试、一个源码断言用例。
- `task-list-host` 里钉住 main 的用例（提交 1 的 13 个、提交 4 的停止锁存和两个占 key、提交 7 的 5 个、提交 10 的 2 个，加上 `navigation-host` 新加的 1 个）都在 main 的前端上跑过（`git archive e86642a3` 取出前端，换上本分支的测试文件），全部通过。

**变异核对**，最终代码上 26 处，加上提交 2 的 3 处，共 29 处，27 处被拦住。都在看门狗下一次只跑一个测试进程（每个测试限时 30 秒，每个进程堆上限 2 GB，峰值都不到 1.4 GB）。
- 共享原语（提交 2，`host-command`）3 处：判断函数不看代次、不看安全代次、登记变了不换函数。都拦住。
- 任务列表的命令（`task-list-host`）：改名、删除、置顶、移到项目不经内层实例（main 的写法）4 处，各拦住对应的 D9 用例；历史恢复不经 `useHostCommand` 1 处（2 个用例）；外层不 `exclusive`（3 个）；改名、删除在 key 外等视图 2 处；`startGeneration` 不清错误、中枢不调它 2 处；删除确认、改名对话框不看 key 2 处；归档节不看 key 1 处。都拦住。
- App：停止锁存换代不清、当前 Task 不看 key、模型选择不带 key、导航的「正在改名」恒为假（`navigation-host` 2 个）4 处。都拦住。
- 第一轮漏掉 8 处：
  - 补了用例的 6 处（提交 7）：归档等完视图后不再比较代次；归档把过期答复当结果；撤销不看 key；压缩不带 key；Task 的项目、置顶提示不看 `tone`（在途时显示「进行中」）；完成回执不看删除确认。补完重跑，6 处都只拦住对应的那一个用例。为撤销后的焦点另做了一处「从不聚焦那一行」，被新用例拦住。
  - 拦不住、用户看不出差别的 2 处：
    - 撤销后焦点永远去 Task 那一行（`focusComposer` 的判断恒为真）：撤销只在已归档的 Task 上出现，归档后 reducer 已经不再选它，`activeTaskIdRef` 等不到它，去输入框那一支到不了。是 main 的代码原样搬来的。
    - 模型设置不看删除确认（`confirmDelete` 恒为假）：同一个 effect 还检查 DOM 里有没有 `[role="alertdialog"]`，删除确认打开时它就在。

**审查后的修改**（12-14，主会话找的独立审查：没有 P1/P2；除了上面 5 条 D9，对照 `e86642a3` 没有别的用户可见变化。5 条 P3 都补成新提交，没改写历史）：
1. 置顶、移到项目在发请求之前就 begin 了反馈，原来只在有结果或失败时 settle，`useHostCommand` 没发出（会话已不可用）时反馈一直挂着「进行中」。能走到这里的是会话变得不可用之前那次渲染的处理函数：它自己的守卫看的是那次渲染的 `unavailable`。改为除了旧代次的答复，其余结果都 settle 为空（提交 9）。测试「a pin or project change the session cannot take leaves no feedback pending」直接渲染 `useTaskList`，拿会话不可用之前那次渲染的函数去调；两处 settle 各去掉一处，都让它失败。
2. D9 用例里几条「什么都不显示」的断言拦不住任何东西（改名、删除的对话框换代时已关；置顶、移到项目的反馈换代时已重置；归档那条里 Task 3 从没被标成已归档）。归档那条改成真的：新代次的视图里 Task 3 已归档，要等的视图都立即读完，迟到的答复如果被采纳就会弹出撤销提示（变异「过期答复直接发提示」只被这条断言拦住）。其余四条改名为「reads no view」，只留等视图次数的断言（提交 10）。
3. 移到项目的 D9 用例原来只有迟到的失败，补了迟到的成功（提交 10）。
4. App 里那条超时正则删掉后，压缩超时（`BridgeCommandTimeoutError` → 等视图）和模型选择失败后等视图都没有行为测试。补了两条，都在 main 的 App 上通过。第一版只断言「请求过一次视图」，变异核对发现拦不住（打开 Task、输入框自己也会请求视图），改成看 Task 是否一直占着 key 到读完那次视图（期间它的归档不发）；去掉各自的等视图，各自失败（提交 10）。
5. `useHostCommandsPending` 只测了「变了就换函数」，补了反方向：没有相关变化的重渲染，函数身份不变；去掉 `useCallback` 就失败（提交 10）。
- 第 6 条不改：D9 第 4 条是「会话不可用时」的说法，不是代次，照迁移 1 的先例列在这里。
- 「添加项目」按钮当时仍等用户定；之后用户定了，见下面「有意改变的行为」。

**和方案的差异**：

| 项 | 方案 | 实际 | 原因 |
|---|---|---|---|
| App.tsx 减少 | −700 ~ −780 | −635（5,978 → 5,343） | 留在 App 的：`<TaskList>` 的 JSX（约 40 行，项目标题和加项目是 workspaces 的 slot，组合）；`selectModelForTask`、`compactTask` 约 125 行（输入框 PR 15、Run PR 13–15，本 PR 只换了忙闲）；新增的接线约 40 行（组件的 import、`useTaskList` 的输入、两个登记实例、`TaskListProvider`、几个组件的挂载） |
| R10 | 按实际调低 | 38 → 32 | 6 个请求名换成 `client.tasks`，之后 `client.tasks` 也随任务列表离开 App |
| §6 表的读方 | 任务列表、设置页的归档区、撤销 | 另有当前 Task 的 `taskMutationDisabled` 和删除确认 | 表里漏了，见读方表 |
| 状态放在哪 | §6：归功能 | 功能的 hook 持有，实例挂在 App，经功能导出的 `TaskListProvider` 给下面的视图 | 跨视图、活过视图，`ArchivedTaskSettings` 要自己取，见「实例为什么挂在 App」 |
| 共享原语 | `useHostCommandPending(key)` | 另加 `useHostCommandsPending()` | 列表要看渲染时才知道的 key |
| `features/tasks/hooks.ts` | §3.2：大了改成 `hooks/` | `hooks/completion-receipt.ts`、`hooks/task-list.ts` | 任务列表这部分约 690 行，和完成回执是两件事 |
| `pendingScopes.ts` | §3.4：并入进行中登记 | 删了；Run 的停止锁存改成 `Set` | 它的两个用法里只有 `task:<id>` 是登记的事 |
| `GenerationNow` | PR 7：以后再有使用方再考虑由 `services/react` 给读法 | 任务列表是第二个使用方，仍用端口 | 本 PR 不动共享层的这一面，见「留给后面 PR 的」 |
| §10.3 | `:216` 的 `<ConfirmationNotice…`、`:248`、`:256` | 改读新文件、换成行为测试、没动 | 见「测试改动」 |

**有意改变的行为**（12-14 用户定：点了什么也不做的控件要显示成不可用。这两处是有意改变的用户可见行为，不算 D9，各自一个提交，配整页用例）：

| 控件 | 改前（main `e86642a3`，以及提交 1–11） | 改后 | 提交、用例 |
|---|---|---|---|
| 任务列表「项目」一节的「添加项目」按钮 | 只在会话不可用时禁用。输入框选目录或另一次加项目在途（`workspace.choose`）时可以点，点了 `useWorkspaceChoices.addProject` 因 `exclusive` 返回 `busy`，什么也不发、什么也不显示；输入框的目录选择器这时是禁用的 | `workspace.choose` 在途时禁用（不论是输入框选目录还是加项目发起的），一直到它等的视图读完；新代次开始时立即恢复。`TaskList` 多一个 `addProjectDisabled`，App 传共享登记里的 `workspace.choose`（就是原来的 `workspaceChoosing`），没有新的本地状态。原生 `disabled` | 提交 12。`workspaces-host`「Add project is unavailable while the draft's directory choice is in flight, until the view it made is read」「Add project in flight makes its own button unavailable; a new generation frees it at once」 |
| 任务菜单的「重命名」「归档」「永久删除」，以及行上的快速归档按钮 | 只看会话、只读、删除中和 Host 的阻塞原因。这个 Task 占着 `task:<id>`（改名、归档、删除、模型选择、压缩在途）时照样可以点：归档什么也不发，改名打开一个已经忙着的对话框，删除打开一个删除按钮禁用的确认 | 这个 Task 占着 `task:<id>` 时这三项和快速归档都禁用，一直到那个操作等的视图读完；新代次开始时立即恢复。别的 Task 不受影响；置顶不占 key，照常可用。`TaskList` 多一个 `taskHeld(taskId)`，App 用共享登记回答，和改名对话框、删除确认、归档提示的撤销读的是同一个 key。菜单项用菜单自己的 `disabled`（渲染为 `aria-disabled`，和菜单里已有的不可用项同一个写法），快速归档用原生 `disabled` | 提交 13。`task-list-host`「a Task held by an operation offers no rename, archive or deletion until the view is read; another Task's stay offered」「a new generation offers a held Task's entries again at once」 |

- 快速归档按钮不在用户点名的清单里，但它和菜单的「归档」是同一个函数（`archiveDisabled`）、同样点了什么也不做，按同一条规则一起禁用。
- 改到的现有断言（行为本来就要变）：`task-list-host`「an archive shows its notice once the view it waits for is read…」原来在 Task 被占着时从菜单打开删除、看确认框里的删除按钮禁用；现在菜单里的「永久删除」就是不可用的，改成看这一项。原来那条也是「删除确认不看 key」这处变异唯一拦得住的地方，所以把这项覆盖挪到「a deletion closes its confirmation…」：删除自己在途时，确认框里的删除按钮不可用（main 上也是这样）。
- 其余点到被占着的 Task 的现有用例（`task-list-host` 里占 key 的几条，`task-archive-visibility`「security refresh retains archive admission…」「generation replacement isolates old archive replies…」，`workspaces-host`「Add project holds the draft…」里的第二次点击）点的现在是不可用的项，断言的「没发出」照样成立，没改。
- 变异核对 7 处，全部拦住：App 不传 `workspace.choose`、`TaskList` 不看 `addProjectDisabled`（两条用例都失败）；App 不传 `taskHeld`，归档（含快速归档）、重命名、删除各自不看它；删除确认不看 key（挪过去的断言拦住）。
- 检查：受影响的 `task-list-host`、`task-archive-visibility`、`composer-render`（直接渲染 `TaskList`）、`navigation-host`、`workspaces-host` 247/247，峰值 2.32 GB；`npm run format:check` 通过。跑之前确认过机器空闲。


**看到但没改的**（已记入 §13）：
- ~~任务菜单的改名、归档、删除在这个 Task 占着 `task:<id>` 时不禁用~~：**已解决**（12-14 用户定，提交 13，见「有意改变的行为」）。
- `TaskContent.tsx` 里没用到的 import `formatInteger`（main 上就是这样，`tsc --noUnusedLocals` 查到的，不属于任务列表）。

**留给后面 PR 的**：
- 当前任务和新任务草稿的导航状态进 `stores/navigation`：PR 12 的形状提议里定，PR 14 做（见「判断」第 1 条）。
- `selectModelForTask`（PR 15）和 `compactTask`（PR 13–15）搬走时，把它们在 App 里的 `taskOperation` 实例一起带走，续体改成内外两层（本 PR 任务列表的写法），按 D9 列出差异。
- `GenerationNow` 现在有审批和任务列表两个使用方：由 `services/react` 给一个只读的「此刻的代次」，代替 app 传端口。
- 任务列表的 `onSelectTask` 仍经 props 拿导航（`TaskList` 是 props 驱动的视图），改名打开 Task 也经 `useTaskList` 的输入：`useTaskList` 在 App 里调，位于 `NavigationProvider` 之上，拿不到 `useNavigationActions()`。等 App 不再持有它时再换。
- ~~「添加项目」按钮和任务菜单在途时禁不禁用~~：**已解决**（12-14 用户定，提交 12、13）。

**检查**（HEAD 为本节所在提交）：
- 每次跑测试前，脚本都先真正等到机器上没有别的 `zig`、`node --test` 在跑才开始（另外两个会话一直在跑 Zig 和变异检查，有几次等了 5–10 分钟）；都在看门狗下（每个进程堆上限 2 GB，整个进程树的工作集超过上限就杀）。
- `tsc` 和两个边界套件：每个提交在 `git archive` 取出的目录里单独跑过，`tsc` 都过；边界套件每次只有「the locked AgentCore bindings assemble the module build.zig replicates」失败，它读 `node_modules/@zogien/agent-sdk-win32-x64`，导出目录里没有 `node_modules`，和改动无关；在 worktree 里两个套件全过。
- `task-list-host` 提交 1 在 main 的 App 上 13/13（峰值 0.83 GB）。
- 定向批次（提交 5 的代码）：8 个整页套件，加 `task-list-host`、`settings-host`、`navigation-host`、`approvals-host`、`workspaces-host`、`account-menu`、`account-panel`、`composer-controls`、`models-host`、`bridge-client`、两个边界套件、`host-command`、`store-bindings`、`app-store`、`task-stop-feedback`、`task-completion-receipt`、`app-navigation`、`i18n`：1,045/1,045，峰值 6.92 GB，用时 89 秒。
- 完整 `npm run test:node`（经 `node scripts/run-tests.mjs --node` 跑，就是这个脚本的命令；先跑 `tsc`）：2,160 个，2,148 通过、10 跳过、2 失败，峰值 8.29 GB，用时 102 秒。2 个失败都是 `dev.test.mjs` 起 Vite 开发服务器时「Port 5173 is already in use」：这台机器上另有一个 `scripts/dev.mjs`（09:38 起，不是本会话起的）占着 5173；本分支没有改 `scripts/dev.mjs` 和 Vite 配置。按改动的测试文件算，比 main 多 26 个（新增 29、删掉 3）；main 的总数没有单独再跑。
- 审查后（提交 9、10）：`task-list-host` 30 个、`host-command` 17 个，全过；`npm run format:check` 通过。新加和改过的断言做了 7 处变异，全部拦住：pin、project 的 settle 各去掉一处，过期的归档答复直接发提示，`useHostCommandsPending` 去掉 `useCallback`，压缩超时、模型选择失败各去掉等视图。
- `npm run check`（wire 检查、`tsc --noEmit`、SDK 检查）、`npm run format:check`：通过。它们在 worktree 下生成的 `.zig-cache`、`zig-pkg/` 用完已删（删前确认里面没有 junction）。
- `git diff --stat e86642a3..HEAD`：没有 CSS、`i18n/`、`contracts/`（含 `__fixtures__/`）、`build.zig`、Zig 文件的改动。DOM 结构不变：五个新组件渲染的是原来 App 里那几段 JSX，位置和顺序不变；`TaskListProvider` 不渲染元素；`TaskProjectFeedback` 没有条目时返回 null。

### 10.18 功能迁移 11 实施记录：任务面板（12-14，基于 main `689c21ff`）

**提交**（每个提交单独通过 `tsc` 和边界测试；测试批次见「检查」）：
1. `refactor(renderer): move the workspace file tree to features/task-panel`：`WorkspaceFileTree.tsx`（含 `useWorkspaceFileTree`）原样从 `features/workspaces/` 搬到 `features/task-panel/`（PR 8 留给本 PR 的，§10.15）。它只在任务面板里显示，面板要组合它，功能之间又不能互相导入。App 和两个按路径加载它的测试改路径。
2. `refactor(renderer): move the Task panel out of App`：面板的状态、命令和内容进 `features/task-panel`：`hooks.ts` 的 `useTaskPanel`、组装组件 `TaskSidePanel.tsx`；关面板后焦点回哪的规则随面板搬到 `features/task-panel/focus-return.ts`。R10：32 → 29。
3. `test(renderer): pin the Task panel's output registration as the whole App runs it`：新测试文件 `task-panel-host`。review 里的「Add to outputs」原来没有任何 node 用例经过 App（只有 client 层的请求测试）。2 个用例钉住 main 的规则，在 main 的 App 上也通过。
4. `refactor(renderer): register a change as an output through useHostCommand`：面板唯一的 Host 命令改走 `useHostCommand`；两条 D9 用例。
5. `test(renderer): pin what the mutation check found untested in the Task panel`：变异核对发现 main 的 5 条规则没有用例经过（见「变异核对」），补了 5 个整页用例，都在 main 的 App 上通过。
6. `refactor(renderer): move the file and output requests into services/requests`：D13，`metawork.files` 和 `metawork.outputs` 两个命名空间整个搬进 `services/requests/files.ts`、`outputs.ts`（见「请求放在哪」）。R10：29 → 27。
7. 合入 main `e4fc0d34`（#566、#567 等），没有冲突。
8. `docs(renderer): say where the Task panel's requests went`：`TaskRequests` 的注释原来把任务面板列在「会把 `metawork.tasks` 请求带过来的功能」里，改成实际去向。
9. `docs(plans): record feature migration 11, the Task panel`：本节、§3.3、§10.1 第 11 行、§10.14 的一处更正、§10.15 的「留给后面 PR 的」、§13、§14 的 D13。

用户定了「会话不可用时『Add to outputs』显示为不可用」之后补的（12-14，见「有意改变的行为」）：
10. `feat(renderer): make Add to outputs unavailable while the session is`

独立审查后补的（12-14，主会话转来的审查：没有 P1/P2，3 条 P3，见「审查后的修改」）：
11. `test(renderer): hold the Task panel's new tests to what they can show`
12. `docs(plans): record the decided output control and the review's changes`：本节和 §13 的更新。

App.tsx 5,338 → 4,579（−759，方案估 −650 ~ −700）：提交 1 ±0（一行 import 路径），提交 2 −759，提交 6 ±0（调用名）。合入 main `e4fc0d34` 后是 4,604 行，同一时刻 main 上是 5,363 行，差也是 759。比估计多的主要是渲染时的派生和 `<TaskPanel>` 的 JSX（约 200 行），随组装组件一起搬了；留在 App 的见「和方案的差异」第一行。

**清点**（核对 main `689c21ff`，行号是那时 App.tsx 的）：
- 状态：面板和文件树是否打开 `rightPanelOpen`、`fileTreeOpen`（427-428）；review 的 `fileChanges` 和三个第 4 类序号 `fileChangesGeneration`、`fileChangeRequestGeneration`、`fileChangeFocusRequest`，加在途集合 `fileChangeRequestsInFlight`（438-444）；面板开关和每个标签的打开者 `taskPanelToggle`、`taskPanelOpeners`（550-551）；聚焦标签的帧 `panelFocusFrame`（947）。
- 函数和 effect：预览 `openFilePreview` 972、`refreshFilePreview` 992；review `clearFileChanges` 1010、`requestFileChangeDiff` 1015、`openFileChanges` 1109、`loadFileChangeDiff` 1193，两个 effect 1213、1216；面板目标 `useTaskPanelTarget` 1263、成果 `showConversationOutputs` 1269、预览标签 `useFilePreviewTabs` 1324、`workspaceFilesAvailable` 1333、文件树 `useWorkspaceFileTree` 1351、`openWorkspaceFile` 1375、`workspaceTreeFile` 1398、`openConversationWorkspaceFile` 1411、标签的视图状态 1420 和两个 effect 1421、1427；换代时清空的 effect（1563-1579）的前一半；中枢安全代次失效那一步的两行（2090-2091）；切 Task 时清打开者的 effect 2184；关面板、关标签、开关面板 2204、2218、2254；渲染时的派生 4422-4475；`<TaskPanel>` 的 JSX 4854-4995；`TaskContent` 的 8 个面板 props 5204-5257。
- 面板发的 Host 请求（client 方法 → 命令）：`previewFile` → `metawork.files.preview`（预览标签），`fileChangeDiff` → `metawork.files.diff`，`listWorkspaceDirectory` → `metawork.files.listDirectory`，`registerOutput` → `metawork.outputs.register`。成果标签里的 `RunOutputs` 另用 `previewFile` 和 `describeFile`（`metawork.files.describe`），这两个 App 也传给 `TaskContent`。文件菜单的 `fileAction`（`metawork.files.action`）属于 app 层的 `FileMenuProvider`，面板只经它打开菜单。**面板没有一个请求在 `metawork.tasks`**：说明写的「`metawork.tasks` 里属于任务面板的请求搬进 `services/requests/tasks.ts`」对不上，见「请求放在哪」。`metawork.tasks.process`（`readRunProcess`）是 Run 过程页的，归 PR 13–15。
- 进行中 key：逐段核对上面的代码和 `features/task-panel/` 全部文件（另用 grep 核对 `useHostCommandPending`、`useHostCommandsPending` 和 App 里 key 的几个别名），**面板不读 D4 的任何 key**，也不发起任何 key。删除中的 Task，面板看的是快照里的 `deletionStatus`（工作区标签、文件树），不是 `task:<id>`。§6 表不用改。
- 代次判断：读取都靠各自的第 4 类序号，加上换代、安全代次失效时的清空：预览每个标签一个 `AbortController` 和序号；diff 按 review 会话序号和当前 Task；文件树的范围里带连接代次和安全代次。登记成果原来直接调 client：旧连接的答复由 client 抛 `AbortError`，按钮显示「失败」；整页里换代时 review 已关、按钮卸载时自己的清理丢掉答复，所以看不到。

**结构**：

| 位置 | 归属 | 内容 |
|---|---|---|
| `features/task-panel/hooks.ts` | task-panel | `useTaskPanel(input)`：上面清点的状态、序号、命令和 effect，原样搬来；窄端口见「请求放在哪」 |
| `features/task-panel/TaskSidePanel.tsx` | task-panel | 面板内容：标签、文件树、当前标签的预览、review 或成果，原 App 的渲染时派生和 `<TaskPanel>` 的 JSX，顺序不变 |
| `features/task-panel/WorkspaceFileTree.tsx` | task-panel | 原 `features/workspaces/WorkspaceFileTree.tsx`，一字未改 |
| `features/task-panel/focus-return.ts` | task-panel | `sidePanelFocusReturnTarget`，原 `app/side-panel-interaction.ts` 里的那个函数 |
| `app/side-panel-interaction.ts` | app | 只剩外壳的 Esc 规则 `shouldDismissSidePanelForEscape` |
| App | 组合 | 调 `useTaskPanel` 持有唯一实例；外壳的开关、关面板和 `rightPanel` slot；`TaskContent` 的预览、review、成果和工作区文件入口；成果标签的内容（`RunOutputs` 是任务内容的视图，作为 slot 交给面板）；「需要你处理」的定位按钮（`focusPendingFromTaskPanel`，导航和面板的组合）；输入框的 `filesInConversation` 读面板的 `workspaceFilesAvailable` 和 `workspace` |

- `useTaskPanel` 的输入：App 渲染的快照、当前 Task 和它的 id、`retainHistory`（App 的历史请求，归任务内容）。连接代次、就绪、`viewSyncFailed` 从 `useHostSession()` 读，页面和设置页是否打开从导航 store 读，都和 App 同一次渲染取值。
- 实例为什么挂在 App：外壳的开关、`TaskContent` 的入口、中枢的那一步都要拿到同一个实例；面板内容只有 `TaskSidePanel` 一个读者，经 props 给，不加 Context。
- 面板里不再从 tasks 导入 `menuFile`：`taskPanelFile`、`workspaceTreeFile` 直接写 `{ target, displayPath }`，`menuFile(target, path)` 返回的就是这个对象。

**请求放在哪（D13）**：
- 说明要把「`metawork.tasks` 里属于任务面板的请求」搬进 `services/requests/tasks.ts`，核对代码后发现面板的请求都在 `metawork.files` 和 `metawork.outputs`，没有一个在 `metawork.tasks`。这一点报给了主会话，主会话定了做法 A（12-14）：照 PR 8 搬 `client.workspaces` 的先例，整个命名空间一起搬，别处只改调用名。
- `services/requests/files.ts` 的 `FileRequests`（`client.files`）：`preview`、`describe`、`listDirectory`、`diff`、`action`，对应 `metawork.files.preview`、`.describe`、`.listDirectory`、`.diff`、`.action`。`services/requests/outputs.ts` 的 `OutputRequests`（`client.outputs`）：`register`，对应 `metawork.outputs.register`。
- 连接级状态留在 `client.ts`、注入给这两个模块：预览资源 `FilePreviewLoader`（准备槽、图片池、安全代次；preview、describe、listDirectory 都经它），以及文件操作的执行函数 `fileOperation`（这次连接的操作序号、中止时经 `metawork.files.cancelAction` 取消、答复的身份和状态核对）。`files.action` 和 `outputs.register` 拿到的是**同一个** `fileOperation`，所以序号是一份、取消是一条路：两者在同一次连接里不会撞号，正在登记的成果也能取消。新用例 `output-action`「Output registration and file actions take one connection's operation identities and cancellation」钉住这一点：登记是 1 号、动作是 2 号，中止登记时取消的是 1 号；换代后两者都从 1 号重新数，旧连接的答复被丢掉、也不在新连接里取消。
- 文件预览、描述、目录的其余几条线上命令（`readImageChunk`、`readVideoChunk`、`release`、`cancelAction`）是 `FilePreviewLoader` 和 `fileOperation` 内部的，不对外。`metawork.media.thumbnail`、`metawork.media.preview`（`attachmentThumbnail`、`previewAttachment`）是另一个命名空间，归输入框和附件（PR 15），没动。`metawork.tasks.process`（`readRunProcess`）不动，归 Run（PR 13–15）。
- 窄端口：面板是 `{ files: Pick<FileRequests, "preview" | "diff" | "listDirectory">; outputs: Pick<OutputRequests, "register"> }`。App 里还有 `client.files` 的三处，只改了调用名：`TaskContent` 和成果列表用的 `loadFilePreview`（`files.preview`）、`describeFile`（`files.describe`），文件菜单的 `runFileAction`（`files.action`）。

**快照接纳中枢里任务面板那一步**：
- 安全代次失效：原来中枢在 `onSecurityInvalidated` 里直接调 `filePreviewTabs.clear(); clearFileChanges();`，现在在同一位置调 `taskPanel.securityInvalidated()`。它只用 ref 和 setter，中枢调的是它订阅那次渲染的函数，原来那两个函数也是，所以行为相同。
- 换代：原来是 App 一个 effect（`previousBridgeGeneration`）的前一半，清面板目标、预览、review 和打开者；后一半是输入框的草稿附件。现在前一半是 `useTaskPanel` 自己的 effect（自己记上一个代次，首次连接同样跳过），App 那个 effect 只剩后一半。两个 effect 在同一次提交里执行，互不读写。

**代次语义差异**（D9，逐条列出，每条都有测试，在 `scripts/task-panel-host.test.mjs`）：
1. 换代后才回来的登记答复不显示「失败」，按钮恢复可用：视图认出 `StaleHostCommandError` 直接返回。原来 client 对旧连接的答复抛 `AbortError`，按钮显示失败。整页里看不出来：换代时 review 随当前 Task 关掉，按钮卸载时自己的清理丢掉答复。测试直接渲染 review 和 `useTaskPanel`：「without a remount, a registration answered in a newer generation shows nothing and frees its button」。
- 会话不可用时：登记改走 `useHostCommand` 后不再发出（`run` 答 `unavailable`）。提交 4 时按钮仍可点、点了显示失败，当时列为 D9 的第 1 条；提交 10 起按钮在会话不可用时禁用，这一支从界面上到不了，改列为「有意改变的行为」（见下），原来的用例换掉了。
- 读取（预览、diff、目录）没有改走 `useHostRead`，没有差异，理由见「判断」第 1 条。

**有意改变的行为**（12-14 用户定：点了不会有任何效果的控件要显示为不可用，和 PR 10 的「添加项目」、任务菜单同一条规则。不算 D9，单独一个提交，配整页用例）：

| 控件 | 改前（main `689c21ff`、`e4fc0d34`） | 改后 | 提交、用例 |
|---|---|---|---|
| review 里每个改动下的「Add to outputs」 | 只在登记在途时禁用。会话不可用（读不到已提交视图，或还没就绪）时照样可点：连接还在就发出 `metawork.outputs.register`，Host 照样登记；连接不在时显示失败。提交 4–9 之间：点了不发出、显示失败 | 会话不可用时禁用（原生 `disabled`，读屏读作不可用），会话恢复的那次渲染就恢复可用；在途时照旧禁用。`useTaskPanel` 给出 `outputRegistrationAvailable`（会话 `unavailable` 的反面），`TaskSidePanel` 传给 `FileChangesView` 的 `registerDisabled`，按钮是 `working \|\| disabled`。没有新的本地状态 | 提交 10。`task-panel-host`「Add to outputs is unavailable while the session is, and available again as soon as it recovers」 |

- 改到的现有用例：提交 4 的「a registration asked for while the session is unavailable is not sent and says it failed」换成上面那条：「点了显示失败」那一支去掉（按钮不可点，点了不发出、也不显示失败），加上「会话恢复后立即可点、点了照常发出」。
- 新用例在 main 的 App 上失败，是有意改变的行为。变异 4 处全部拦住：按钮不看 `disabled`、`TaskSidePanel` 不传、hook 恒为可用、恢复后仍不可用。
- 「View all outputs」和成果列表在会话不可用时本来就禁用，这次没动。

核对过的结构变化，都不改用户看到的行为：
1. 面板的 effect 挪到 App 里调 `useTaskPanel` 的位置（原 `useTaskPanelTarget` 处），换代清空拆成面板自己的 effect；它们只写面板自己的状态和 ref，App 别的 effect 不读这些。
2. `useTaskPanel` 自己订阅导航 store，和 App 的订阅在写入方的同一批里渲染（§10.7）。
3. `RunOutputs` 由 App 建好元素、`TaskSidePanel` 放在原来的位置（`div.task-panel-review` 里空提示之后），DOM 不变。
4. `onShowOutputs` 原来是 App 的内联函数（`panelTask?.id === taskId` 时才打开），现在是 `taskPanel.showOutputs`，同一个判断。

**判断**（说明要求写明的，和搬的时候要定的）：
1. **面板的读取没有改走 `useHostRead`**。§4.1 把 `useWorkspaceFileTree`、`useFilePreviewTabs` 列为由 `useHostRead` 接管共用部分的读取；但 `useHostRead` 一个实例一个 key，面板的读取是多资源的：每个标签一份预览、每个改动一份 diff、每个目录一份列表，资源个数在渲染时才知道，套不进去。要么在共享层加一个按资源记受众的多 key 读取原语（PR 10 为列表加 `useHostCommandsPending()` 是同一类补充），要么把读取拆成每个资源一个子组件（改组件结构）。都不是搬家 PR 该做的。§10.1 第 11 行写的是「第 4 类局部序号随之迁走」，本 PR 照此原样搬。换代和安全代次失效时这些读取没有看得见的旧结果：reducer 在 `generation.started` 清掉快照和当前 Task、在 `security.invalidated` 清掉快照，面板的 Task 当帧就是 null，`reconcileTaskPanelSession` 在渲染时就返回空的标签，预览随标签关掉，review 随 review 标签的 effect 清掉，文件树的范围里本来就有代次和安全代次。记入「留给后面 PR 的」。
2. **成果列表 `RunOutputs` 留在 tasks**，App 把它作为 slot 交给面板。它用 tasks 的 `FileCard`、`reply-files`、`ReplyImage`、`ReplyVideo`，这几个 `TaskContent` 也用，搬不进 task-panel；面板只负责成果标签的外框和空提示。
3. **关面板后焦点回哪**：§3.3 说 `side-panel-interaction.ts` 留在 app（窗口级协调）。核对代码，里面两个函数各有一个使用方：`shouldDismissSidePanelForEscape` 是外壳的，留下；`sidePanelFocusReturnTarget` 只有面板的关面板、关标签用，随面板搬到 `features/task-panel/focus-return.ts`，不然 task-panel 要导入 app（R2）。
4. **「点了没效果」的控件**：逐个核对了面板里的控件（标签的选择和关闭、文件树的开关、展开、刷新、重试、打开文件，预览的刷新、重试和模式，review 的分节开关、加载 diff、重试、「Add to outputs」，成果行，面板开关，「需要你处理」的定位按钮）和 `TaskContent` 里通向面板的入口（文件引用、「Review changes」、过程页里某个文件的改动、「View all outputs」、对话里的工作区文件链接）。main 上没有点了什么也不做的：不能用的都已经禁用、不渲染成按钮，或者点了会显示结果或失败。只有一处要定：登记改走 `useHostCommand` 之后，会话不可用时「Add to outputs」仍可点，点了显示失败而不发出。报给主会话后用户定为显示成不可用（提交 10，见「有意改变的行为」）。

**测试改动**（§10.2 允许的两类，PR 正文逐处列出）。描述用户可见行为的断言一行没改。
- 接线：`task-panel` 从 `features/task-panel/WorkspaceFileTree.tsx` 加载文件树（原 `features/workspaces/`），从 `features/task-panel/focus-return.ts` 加载 `sidePanelFocusReturnTarget`（原 `app/side-panel-interaction.ts`，`shouldDismissSidePanelForEscape` 照旧从那里加载）；`reply-files` 从新路径加载文件树。
- 调用名（D13，提交 6）：
  - `output-action`：`client.fileAction` 8 处、`broken.fileAction` 1 处 → `….files.action`，`client.registerOutput` 1 处 → `client.outputs.register`。
  - `task-panel`：多加载 `FileRequests`，打桩循环把 `files.` 开头的打到 `FileRequests.prototype`；`renderAppFixture` 的默认打桩 `previewFile`、`fileChangeDiff` → `"files.preview"`、`"files.diff"`；覆盖键 `listWorkspaceDirectory` → `"files.listDirectory"`（原有用例 2 处、提交 5 的新用例 1 处），`describeFile` → `"files.describe"`（原有 2 处、新用例 1 处）。`TaskContent` 的 `describeFile` 属性（视图的 prop，不是打桩）没动。
  - `task-archive-visibility`：多加载 `FileRequests`；`BridgeClient.prototype` 上的 `listWorkspaceDirectory`、`previewFile` → `FileRequests.prototype` 的 `listDirectory`、`preview`。
  - `composer-submission`：多加载 `FileRequests`；`BridgeClient.prototype` 上的 `fileAction` → `FileRequests.prototype` 的 `action`。
- 边界测试：R10 的 `App.tsx` 上限 32 → 29（提交 2）→ 27（提交 6）。
- 新测试 11 个：`task-panel-host` 4 个（提交 3 钉住 main 的 2 个，提交 4 的 D9 2 个，其中「会话不可用」那个在提交 10 换成「不可用、恢复后可用」），`task-panel` 6 个（提交 5 的 5 个，提交 11 的 1 个），`output-action` 1 个（提交 6，主会话要求的「登记和动作共用一份序号和取消」）。没有删测试。
- 钉住 main 的 8 个（`task-panel-host` 2 个、`task-panel` 6 个）都在 main 的前端上跑过（`git checkout 689c21ff -- frontend/src` 或 `e4fc0d34 -- frontend/src`，跑完还原），全部通过。提交 11 改过的两个和新加的一个在 `e4fc0d34` 的前端上重跑过：D13 之后打桩名换成了 `files.*`，main 的 client 还是旧方法名，跑的是一份临时副本，把 `files.*` 的桩同时打到旧方法名上，跑完删掉。

**变异核对**：每次只跑一个测试进程，每个测试限时 30 秒，每个进程堆上限 2 GB；跑之前确认过机器空闲。
- 搬走的代码，36 处（`useTaskPanel` 27、`TaskSidePanel` 5、App 4），跑 `task-panel` 和 `task-panel-host`：第一轮拦住 8 处：预览不保留 Run 的历史、关面板不还焦点、关最后一个标签不收面板、对话里的工作区文件不打开面板、聚焦标签什么也不做、登记成果传错 Run、不显示预览的刷新按钮、定位按钮不收起浮层面板。
- 没拦住的 28 处，补了用例的 5 处（提交 5）：面板空着时开关不打开成果、成果为空时不提示、工作区文件读不到时成果行照样提供预览、面板的 Task 不看页面、review 不保留 Run 的历史。补完重跑，各自只拦住对应的用例。其中「面板的 Task 不看页面」第一版用例拦不住：离开任务页后视图范围不再带这个 Task，新快照一到 Task 就没了；差别只在点击后、新快照到之前的那次渲染，用例改成点击后立即断言没有标签（main 上也通过）。
- 审查后又补了 1 处（提交 11）：文件树在设置页盖住时照样读目录。原来算作看不出差别，审查指出整页能数到这次读取，补了用例「while Settings covers the panel, its file tree reads no directory; it reads again once Settings closes」，拦住。第一版这个用例是空测：设置页开着时新快照还没被接纳，「没有读取」的断言就跑了；改成同时改 Task 标题，先等新标题出现在设置页下面仍挂着的页面里，再断言。
- 拦不住、整页里看不出差别的 22 处：
  - 换代清空（5 处：不清目标、不清预览、不清 review、不清打开者、整个 effect 不跑）：reducer 在 `generation.started` 清掉快照和当前 Task，面板的标签当帧就空了，预览随标签关掉，review 和打开者随当前 Task 变化的 effect 清掉，文件树的范围变成 null。面板自己的清空是双保险，main 上也是这样。
  - 安全代次失效（3 处：hook 里不清预览、不清 review，App 的中枢不调这一步）：reducer 在 `security.invalidated` 清掉快照，面板的 Task 当帧就是 null，同上。
  - 切换 Task（2 处：不清 review、不清打开者）：标签随 Task 清空后，review 标签的 effect 和标签 id 的 effect 做同样的事。
  - review 的两个 effect（2 处：Run 或改动从快照里消失时不关 review；review 标签没了时不清 review）：互为备份，各去掉一个，另一个照样关掉。
  - 到不了的守卫（5 处）：预览、review 入口的「是不是当前 Task」（`TaskContent` 只为当前 Task 提供入口）、`showOutputs` 的 Task 核对（同理）、diff 答复的会话序号和当前 Task 核对（setState 的更新函数里还会再核对会话；切 Task 时 review 先关了）。
  - `workspaceFilesAvailable` 不看 `viewSyncFailed`（1 处）：`AppConnection` 读快照失败时先报 `onReady(false)`，恢复时先清 `viewSyncFailed` 再报 `onReady(true)`，所以 `ready` 已经挡住了。补的用例「while the view cannot be synchronized, the workspace file tree is unavailable」拦住的是两个都不看。
  - 文件树的范围不带连接代次（1 处）：换代时面板的 Task 是 null，范围本来就是 null。
  - `TaskSidePanel` 的两处匹配判断（2 处：预览总当作匹配、review 不比 Run）：资源按标签 id 存，标签 id 里就有它的目标；review 的状态和标签在同一个处理函数里设，提交出来的渲染里不会对不上。
  - App 给 `TaskContent` 的工作区文件预览不看是否可读（1 处）：`TaskContent` 还看 `workspaceIdentity`，读不到时它是 null。
- D9（提交 4）2 处：登记直接调 client（main 的写法），当时的两条 D9 用例都失败；按钮不认过期结果，「不重挂」那条失败。
- 有意改变的行为（提交 10）4 处：按钮不看 `disabled`、`TaskSidePanel` 不传 `registerDisabled`、hook 恒为可用、恢复后仍不可用，都拦住。
- 审查后（提交 11）：「离开任务页」用例的后半段加上「旧标签页在 Task 的快照到达后回来」这处变异（`useTaskPanelTarget` 的 effect 在没有 Task 时不清存下的标签），拦住。改之前的写法其实也拦得住：点击外面包着 `act(async)`，桩里的快照请求在 act 返回前就渲染了；改后不再依赖这个时机。

**审查后的修改**（12-14，主会话转来的独立审查：没有 P1/P2；搬动逐段核对是忠实的，用户看得到的变化只有列出的 D9；局部序号和代次、`files` 和 `outputs` 共用的序号和取消、请求模块、#567 合并后完整保留、其余「整页看不出」的理由都核对过。3 条 P3 补成提交 11，没改写历史）：
1. 「离开任务页」用例的后半段可能什么都没测到：回到任务页后等的空面板文字从插件页带过来时就在屏幕上，等待立即返回。改成先等 Task 重新显示（它的 Run 又提供 `a.txt` 的预览入口），再断言标签页没有回来；变异见上。
2. 「工作区文件读不到时，成果行不提供预览」那条里 `fixture.previews.length === 0` 怎么都成立（根本没点过），删掉。
3. 「文件树在设置页盖住时照样读目录」可以测：补了整页用例，从「看不出」里移出（见上）。
- 另记一条，不改：`useTaskPanel` 里登记成果的 `useHostCommand` 实例，每次点「Add to outputs」，它的 `pending` 变化都让 `AppContent` 多渲染一次，而 `pending` 没有读者。看不出后果；以后 App 不再持有面板实例时，渲染只落在面板上。
- D13（提交 6）2 处：登记用自己的一份序号、登记不经取消，`output-action` 的新用例都失败。

**和方案的差异**：

| 项 | 方案 | 实际 | 原因 |
|---|---|---|---|
| App.tsx 减少 | −650 ~ −700 | −759（5,338 → 4,579；合入 `e4fc0d34` 后 5,363 → 4,604） | 渲染时的派生和 `<TaskPanel>` 的 JSX 随组装组件搬了。留在 App 的：`useTaskPanel` 的调用和外壳的 4 个面板 props、成果标签的 `RunOutputs` slot（约 20 行）、`TaskContent` 的 8 个面板 props、「需要你处理」的定位按钮和 `focusPendingFromTaskPanel`（导航和面板的组合）、给 `TaskContent` 的 `loadFilePreview`、`describeFile` 和两个附件预览（PR 14、15）、文件菜单的 `runFileAction`（app 层） |
| R10 | 按实际调低 | 32 → 29 → 27 | 面板独用的 3 个请求离开 App；D13 后 `previewFile`、`describeFile`、`fileAction` 三个合成一个 `client.files` |
| 类型化请求 | 说明：`metawork.tasks` 里属于任务面板的搬进 `services/requests/tasks.ts` | `services/requests/files.ts`、`outputs.ts` | 面板的请求都在 `metawork.files`、`metawork.outputs`，主会话定了做法 A，见「请求放在哪」 |
| 按需读取 | §4.1：`useHostRead` 接管 `useWorkspaceFileTree`、`useFilePreviewTabs` 的共用部分 | 没改，第 4 类序号原样搬 | 多资源读取套不进单 key 的 `useHostRead`，见「判断」第 1 条 |
| `side-panel-interaction.ts` | §3.3：留在 app | 焦点去向那个函数搬到 `features/task-panel/focus-return.ts` | 只有面板用，见「判断」第 3 条 |
| 文件树 | PR 8 留给本 PR | 搬到 `features/task-panel/` | 只有面板用 |
| §6 表的读方 | — | 面板不读也不发起任何 key | 见「清点」 |

**看到但没改的**（已记入 §13）：
- ~~登记改走 `useHostCommand` 之后，会话不可用时 review 里的「Add to outputs」仍可点，点了显示失败、不发出~~：**已解决**（12-14 用户定：显示成不可用，提交 10，见「有意改变的行为」）。

**留给后面 PR 的**：
- 面板的按需读取（预览、diff、目录）走共享的读取原语：先要有按资源记受众的多 key 读取原语，或者把读取拆成每个资源一个组件（见「判断」第 1 条）。
- `TaskContent` 的面板入口（`onPreviewFile`、`onReviewFileChanges`、`onShowOutputs`、`onPreviewWorkspaceFile`、`workspaceRoot`、`workspaceIdentity`）仍由 App 从 `useTaskPanel` 转手，随任务内容（PR 14）再定要不要换成 Context。
- App 给 `TaskContent` 和成果列表的 `loadFilePreview`、`describeFile`（`client.files`）随任务内容（PR 14）；`loadAttachmentThumbnail`、`loadAttachmentPreview`（`metawork.media`）随输入框和附件（PR 15）。文件菜单的 `runFileAction` 和 `FileMenuProvider` 是 app 层跨功能的，留在 App。
- `metawork.tasks.process`（`readRunProcess`）随 Run（PR 13–15）。

**检查**（HEAD 为本节所在提交）：
- `tsc` 和两个边界套件：提交 1–6 每个都单独检出（`git checkout --detach`）跑过，都通过（边界 94/94）；合并后也通过。
- 每次跑测试前都确认机器空闲；另一个会话跑 Zig 时没有开跑重的批次。都在 2–3 GB 的堆上限下。
- 提交 2：`task-panel` 224/224；其余 7 个整页套件加 `reply-files`、`output-action-ui`、`unified-diff`、`composer-render`、`composer-controls`、`navigation-host`、`task-list-host`、`workspaces-host` 635/635。
- 提交 3、4：`task-panel-host` 2/2、4/4；提交 3 的 2 个在 main 的前端上 2/2。
- 提交 5：新用例 5/5，在 main 的前端上 5/5。
- 提交 6：8 个整页套件加 `task-panel-host`、`reply-files`、`output-action-ui`、`composer-render`、`composer-controls`、`navigation-host`、`task-list-host`、`workspaces-host`、`output-action`、`file-preview-transfer`、`bridge-client`、`host-command` 948/948，用时 93 秒。
- 合入 main 后完整 `npm run test:node`（提交 9 时）：2,215 个，2,202 通过、10 跳过、3 失败，用时 142 秒。那时本 PR 新增 10 个测试、没有删；main 的总数没有单独再跑。3 个失败都不是本 PR 的：`dev.test.mjs` 的 2 个是起 Vite 开发服务器时「Port 5173 is already in use」，这台机器上另有一个不是本会话起的 `scripts/dev.mjs` 占着 5173（本分支没有改 `scripts/dev.mjs` 和 Vite 配置）；`generated-wire`「committed Renderer wire is generated from current Host types」是 `zig build generate-renderer-wire` 在 worktree 的空全局缓存里下载 sqlite 包时「unable to connect to server」，单独重跑一次 2/2 通过（本分支没有改 Zig 和合同）。跑完删了 worktree 下生成的 `.zig-cache`、`zig-pkg/`（删前确认里面没有 junction）。
- 提交 10：8 个整页套件加 `task-panel-host`、`reply-files`、`output-action-ui`、`output-action` 和两个边界套件 679/679，用时 78 秒；`task-panel-host` 的新用例在 `e4fc0d34` 的前端上失败（有意改变的行为）。
- 提交 11：`task-panel`、`task-panel-host` 234/234；`npm run format:check` 通过。main 在这之后没有前进（`e4fc0d34`）。最终完整 `npm run test:node`（提交 11 的代码）：2,216 个，2,204 通过、10 跳过、2 失败，用时 107 秒；2 个失败都是 `dev.test.mjs` 起 Vite 开发服务器时「Port 5173 is already in use」（同上，不是本会话起的 `scripts/dev.mjs`），`generated-wire` 这次通过。跑完删了生成的 `.zig-cache`、`zig-pkg/`（删前确认里面没有 junction）。
- `npm run format:check`：通过。
- `git diff e4fc0d34..HEAD --stat`（本分支自己的改动）：没有 CSS、`i18n/`、`contracts/`（含 `__fixtures__/`）、`build.zig`、Zig 文件的改动。DOM 结构不变：`TaskSidePanel` 渲染的是原来 App 里的派生和 JSX，`RunOutputs` 由 App 建好、放在原来的位置。

### 10.19 第 12 步：任务对话一簇的形状提议（12-14，基于 main `6db69462`）

> 只写文档，不改代码。MetaTeam #44653。行号都是 `6db69462` 的 `app/App.tsx`（4,576 行），写了文件名的除外。按 12-14 用户的要求，边界只按现有需求定，不加新的界面、机制或抽象层。

**结论**：
1. **这一簇只有两个 owner。**
   - **Run 归 tasks。** 它负责已经发生、正在进行的执行怎么显示、怎么处理：历史分页、阅读位置、过程页、压缩、失败输入的重试和放弃、改写一条已发的消息、关闭会话失败后的重试。
   - **输入框、提交引擎、停止、收件箱交接都归 composer。** 它负责下一条消息：写什么、带哪些附件、在哪个目录、用哪个模型和审批模式、怎么交给 Host、Host 投影出来之前由谁占位、怎么停。
   - 交接其实就是「带来源的新任务草稿」。它碰到的状态里，除了收件箱自己的 `closeTask`，全是新任务草稿的字段（见清点第 4 部分）。所以收件箱只是入口。
2. **本地提交记录和对账归 composer 的提交引擎。** Run 只显示交给它的记录。
3. **取消也归 composer 的提交引擎**，连同停止反馈和每个 Task 的停止锁存。Run 只读一个布尔值「正在请求停止」。所以 §3.3 写的 `task-stop-feedback.ts` → `features/tasks/` 要改成 → `features/composer/`（理由见 §10.19.2）。
4. **输入框和 Run 之间只经 App 传的具名 props 往来**：输入框给 Run 8 项，Run 给输入框 4 项（§10.19.2 的接口表）。不加 Context、store、事件。
5. **不加新构件**，用到的全是现成的（§10.19.3）。
6. **顺序改为：13 Run → 14 输入框 → 15 提交、停止和交接。** 原表是交接排第一。交接在 composer 里，要是先搬它，就得从 App 接约 25 项输入，否则 `submitRun` 里的交接分支要搬两次。
   - 估计 App.tsx 依次减少 −450、−1,400、−1,050，合计约 −2,900，之后约 1,650 行。
7. **当前任务和新任务草稿的导航状态不进 `stores/navigation`**（PR 10 曾建议在 PR 14 做）。它没有 App 渲染之外的读者；拆 reducer 会把一次原子的状态转换拆成两次写入。
8. **Run 下方的补充卡片**：slot 归 tasks，卡片归各自的功能（mcp、office），把卡片放进 slot 的组合留在 App 原处那段 `useMemo`。13–15 不碰这一段。
9. **边界规则**：R10 的上限 27 → 21 → 12 → 6；R1–R11 的检查不改。15 之后 App 还剩 6 个 `client.` 成员，都不属于这一簇：原生事件、通知文案、外链、文件菜单。12-14 主会话定：它们属于外壳，留在 App，不加第 16 步；R10 对 App.tsx 的上限 6 和 R7 对它的豁免改成最终规则（§10.19.6）。

#### 10.19.1 清点

**（1）输入框**

| 类 | 内容 | 行 | 跨块 |
|---|---|---|---|
| 草稿 | `useTaskDrafts`、`useNewTaskDrafts`、`draftStore`（`app/host-drafts.ts`，provider 级资源，§3.3 留在 app） | 920、950、448 | 中枢裁剪草稿（1511-1520）；交接用新任务草稿的槽位 |
| 当前草稿、scope | `composerDraft`、`updateComposerDraft`、`composerDraftRef`、`composerDraftScope`/`Ref` | 951-963 | scope 里带新任务提交的实例号 `newTaskSubmissionInstances`（提交引擎，462）；`feedbackWriter.setContext`（987）、快速添加模型（1370）、反馈条目的清理 effect（964-986：换草稿时清旧草稿的选目录和目录刷新反馈，也清已删 Task 的本地反馈，后者不限于输入框）都读 scope |
| 草稿字段 | 新任务的审批模式 `newTaskApprovalOverride`（373、796）；指定模型 `newTaskRequestedModel`（375）；目录 `draftDirectoryId`、`composerWorkspace…`（1106-1124） | — | 审批模式菜单是审批功能的视图，经 slot 放进来（3556-3577）；模型选项来自 `stores/new-task-model-selection.ts`；交接的 `pendingWorkspace` 和 `model` 会改写这几项 |
| 模型 | `newTaskModelState`（1168）、`taskModelState`、模型选项、图片警告、标签（1251-1271、1421-1425）；Task 的模型选择 `selectModelForTask`/`sendTaskModelChoice`（1701-1760，占 `task:<id>`） | — | `useModelSetup`（1272，models）要输入框的草稿和 textarea；它的提示 `modelSetup.notice` 决定输入框的模型标签和说明（3687-3694、3716-3734） |
| 目录选择 | `beginDraftContextChange`、`reportDraftPreserved`、`retireUnknownDraftSubmission`、`chooseWorkspaceForDraft`、`setDraftWorkspaceById`（1761-1840） | — | 读提交会话（1762、1786）；选目录走 workspaces 的 `useWorkspaceChoices.choose`；`workspace.choose` 在途时锁住（1241、1769、3741） |
| Skill 目录 | `useSkillScope("composer", …, composerWorkspace)`（1125）、对齐 Skill 草稿（1138-1159）、目录刷新 `refreshComposerSkillCatalog`（381、2918-2961） | — | 目录读取归 skills（§10.10）。它依赖草稿的目录，而提交准入又依赖读到的目录，所以在同一次渲染里是「目录 → 读取 → 准入」三段 |
| 附件 | 状态 382-416；加载缩略图、原图 872-885；`attachmentAudience` 和它的几个 effect 993-1045；`addAttachments` 2490-2688；拖放订阅 2689-2704；`removeAttachment` 2705-2746；`releaseRejectedDraftAttachments` 2474-2488 | — | 加附件前先让出被拒草稿占着的附件（2586-2608，写本地记录）；中枢换代时取消在途的添加（1591-1594）；媒体查看器（4551-4563）既显示草稿附件，也显示 Run 里发出的附件（4482-4485） |
| 准入 | `taskCanCompose`、`taskOperationInFlight`、`taskDraftAction`（1089-1105）；`composerContentReady`（1172）；`canCreateTask`、`canSubmit`、`inputDisabledReason`（1221-1247）；`composerLocked`（3392-3400） | — | `canSubmit` 读提交引擎的 `localSubmissionCount`、`taskIdentityPending` 和交接的 `handoffBlocksSubmission` |
| 输入历史 | `inputHistoryReader`（800）、清空的 effect（1140-1150）、`composerInputHistory`（3336-3379） | — | 中枢在三处清空它（1466、1567、1583） |
| 从 Run 放回草稿 | `prepareRetry`（3051-3160）、`composerDraftFromRunInput`、`skillSelectionFromRunInput`（2871-2917）、`restoreQueuedDraftText`（2395-2415） | — | 由 Run 调用：TaskContent 的「重试」、改写被接受之后 |
| 文件引用 | `filesInConversation`（2977，用 `app/conversation-files.ts` 和面板的工作区）、`chooseConversationFile`、`prepareFileReference`（2988-3035） | — | 文件菜单 `fileMenuHandler`（3036-3050）是 app 层的 |
| 其他入口 | 斜杠命令（2962-2971、3200-3205）；起步卡片 `onApplyPrompt`（4364-4381）；Skill 页的「使用」（4307-4331）；`TaskArchiveNotice` 的聚焦（4543-4547） | — | `/new` 走导航，`/compact` 走 Run |
| 视图 | `composerFooter` 片段 3401-3825，其中 `<ComposerFooter>` 3498-3823 | — | 片段里依次是：关闭会话失败那一行（Run 的命令）、模型输入受阻那一行（models 的动作）、反馈提示、停止那一行（提交引擎）、`ConversationContext`、交接那一行、`SkillReadFailure`（skills 的视图）、`ComposerFooter` |

**`ComposerFooter` 的 70 个 props**（`ComposerFooter.tsx:124-193`），按来源分：
- **59 个由输入框自己就能算出来**：
  - 草稿：`draft`、`draftScope`、`textareaRef`、`onDraftChange`、`inputHistory`、`composeDisabled`、`contextHeader`（交接）。
  - Task 状态：`archived`、`closing`、`unavailable`、`unavailableReason`。
  - 附件，17 个：`attachment*` 8 个、`pendingFiles`、`loadAttachmentThumbnail`、`securityEpoch`、`onChooseAttachments`、`onDropFiles`、`onPasteImages`、`onCancelAttachments`、`onRemoveAttachment`、`onChooseReference`。
  - 目录，11 个：`workspace*` 7 个、`selectedWorkspaceOptionId`、`accessRequired`、`onConfirmAccess`、`onSelectWorkspace`。
  - 模型，9 个：`modelLabel`、`modelTriggerRef`、`modelOptions`、`selectedModelId`、`modelEditable`、`modelSelectionDisabled`、`modelSelectionPending`、`modelContextTitle`、`onSelectModel`。
  - 发送和停止：`canSubmit`、`runInFlight`、`sendDisabledReason`、`actionDisabled`、`onSubmit`、`stopAction`、`stopDisabled`、`onStop`。
  - 斜杠：`slashCommands`、`onRefreshSkillCatalog`。
  - `onOpenConnectors`：容器在 `NavigationProvider` 之内，直接用 `useNavigationActions().openAppPage("mcp")`。
- **11 个来自别的功能，由 App 给**：
  - 审批：`approvalModeControl`（slot）。
  - models：`modelMenuActions`、`modelNotice`（slot）、`reasoningEffortPending`、`onSelectReasoningEffort`。
  - skills：`skillCatalog`。
  - app 的媒体查看器：`onOpenAttachment`。
  - app 的对话文件：`referenceFiles`（要用任务面板的工作区）。
  - Run 的历史：`onLoadEarlierFiles`、`loadingEarlierFiles`。
  - 导航和 Run：`onSlashCommand`（`/new`、`/compact`）。

**（2）提交引擎**

| 类 | 内容 | 行 |
|---|---|---|
| 会话 | `submissionSessions`（按 `代次:scope` 存 `TaskSubmissionSession`）、`newTaskSubmissionInstances`、`releaseNewTaskSubmission` | 461-471 |
| 本地记录 | `LocalTaskSubmission`（302-314）、`localSubmissions` 和它的 ref（474-478）、序号（473） | — |
| 对账 | `submissionReconciliation`、`reconcileSubmissionProjection` | 479-712 |
| 派生 | `localSubmissionCount`、`draftSubmissionSession`、`taskIdentityPending` | 1178-1192 |
| effect | 建好的 Task 列出来后打开它，并转交草稿（1193-1220）；记录一变就重新对账（1644-1648）；打开新任务草稿建出的 Task 时退掉会话（1649-1659） | — |
| 待转交的草稿 | `pendingTaskDraftSource`、`pendingTaskDraftRetention` | 451-456 |
| 新任务草稿的准备 | `prepareNewTaskDraft`（navigation 的输入）：清交接和草稿字段、按会话决定移草稿、返回要等的 Task | 1291-1329 |
| 发送 | `submitRun` | 2012-2313 |
| 停止 | `cancelRun`（2747-2804）；停止反馈 `TaskStopFeedbackController`（355-358，`app/task-stop-feedback.ts`）；每个 Task 的停止锁存 `cancelPendingTasks`、`cancelPending`、`setCancelPendingForTask`（417、458、1691-1700）；观察快照（783-785）；当前的反馈和在途判断（3315-3323） | — |
| 显示 | `visibleSubmissions`（3214-3220）；消息气泡的 JSX（3221-3311），交给 `TaskContent.localSubmissions`（4423）和新任务视图的 `pendingContent`（3312-3314、4386） | — |

- **`submitRun` 逐段**：
  - 准入守卫（2013-2018）。
  - 加上引用后的草稿（2019-2028，交接的引文）。
  - 引用文件的 `check_current`（2029-2068）。这是附件的事，经 `runFileAction` 调 `client.files.action`。
  - 交接分支（2074-2165）：`readInboxTask` → 先把待建标记写盘 → 带来源的 `createTask` → `finishDraftCreation`。
  - 建会话（2166-2214）：`send`、`stop`、`create` 都是 client 调用。`onCreated` 清草稿字段（2202-2203），调导航的 `selectTaskWhenListed`，记下待转交的草稿。
  - 交出草稿（2217-2219）。
  - 追加本地记录、退掉旧的可复用记录（2220-2252）。
  - `session.submit`（2253-2274）。
  - 交还草稿（2275-2278）。
  - 换代就返回（2279）。
  - 写最终状态（2280-2311），最后等视图（2312）。
  - 跨块的地方：输入框（草稿、scope、附件忙闲、引用检查、目录、模型意图、审批模式）、交接、导航、app 的文件动作。
- **`localSubmissions` 的写方**：
  - 对账：标记失败 596-604，移除已投影的 688-701；
  - 换代：标记成未知 725-731；
  - 中枢：已投影的移除、有回执的标成已接受，1473-1499；
  - `submitRun`：2232-2251、2257-2273、2296-2311；
  - 加附件：剥掉被拒草稿的附件，2594-2603；
  - 气泡里的「重新编辑」：移除，3274-3278。
- **`localSubmissions` 的读方**：
  - 准入：`localSubmissionCount`，进 `canSubmit`、`stopAction`、`stopDisabled`；
  - 视图范围的回执：1621-1628；
  - 重新对账的 effect：1644-1648；
  - `submitRun`：2224-2226；
  - 加附件：2586-2591；
  - `cancelRun`：2765-2772；
  - 显示：3214-3220。
  - 跨了输入框、Run、app（视图范围）和中枢四处。
- **对账**有两半，都在 `代次 + 安全代次 + 历史代次` 都没变时才生效：
  - 结果未知的记录：用 `fetchSnapshot` 只问回执（555-605）。Host 说没收到，就标成「没执行」。
  - Host 已收到、但当前投影里还没有的记录：最多读 4 页历史，找到它落在哪个 Run（606-706）。找到以后，如果正看着这个 Task，就让 Run 保留到那一页（`retainTaskHistory`，685），再刷新视图、移除记录。
  - 跨块的地方：Run 的历史、当前任务 id（`activeTaskIdRef`）。
- **`cancelRun`**：
  - 读当前 Task、草稿 scope、此刻的代次、停止反馈、这个 scope 的会话、停止锁存，以及这个 scope 里还在途的本地记录 id（2765-2772）。
  - 有会话就 `session.stop`，没有就 `client.stopTask`。会话的 `stop` 先把还没送出的本地消息标成已取消；Task 还在建时，等它建好再停。这个顺序只有会话知道（`submitTaskInstruction.ts:143-166`）。
  - 停止状态的读方：
    - 输入框：停止那一行 3462-3478、`stopDisabled` 3745-3756；
    - 头部 `TaskInformation` 的诊断：3889-3897；
    - `TaskContent.requestingStop`：4427-4430，用来禁用补充卡片和 Run 的进行中提示。
  - 中枢：换代时清空（722、732-733），安全代次失效时清诊断（737）。

**（3）Run**

| 类 | 内容 | 行 |
|---|---|---|
| 渲染用的快照和选择 | `appState`（reducer：合并过的快照、`activeTaskId`、`draftOpen`、`draftProjectId`）、`activeTask`、`selectedTaskSummary`、`activeTaskIdRef` | 336、798、849、852 |
| 阅读位置 | `taskReadingMemory`、裁剪的 effect、中枢换代时清 | 799、801-820、1586-1588 |
| 历史分页 | `historyRequests`、`retainTaskHistory`、`releaseTaskHistory`、`historyProgress` 和游标 | 821-848 |
| 历史的使用方 | TaskContent 的 `history`（4395-4417）；输入框的「加载更早的文件」（3596-3610）；对账（685）；任务面板（870）；视图范围的 `beforeRunId`（1615）；中枢（1457-1460、1502-1510、1572-1574、1585） | — |
| 读取 | 过程页 `loadRunTools`（854-862，`client.readRunProcess`）；`loadFilePreview`、`describeFile`（886-899，也给成果列表 4218、4226）；发出的附件缩略图（872-878，和输入框共用） | — |
| 命令 | 压缩 `compactTask`/`sendCompaction`（2805-2870，占 `task:<id>`，用 App 的 `taskOperation` 实例 422）；失败输入的重试和放弃 `actOnFailedInput`（2315-2371）；改写 `queuedDraftText`、`editRunInput`（2383-2393、2417-2448）；关闭会话重试 `retryFailedSessionClose`（2449-2472）；三者共用的锁 `inputRetryActions`（335） | — |
| 没用到的 | `currentTaskStatus`（3177-3192，§13） | — |
| 视图 | `<TaskContent>` 4388-4502 | — |

**`TaskContent` 的 42 个 props**：
- **22 个属于 Run，或能就地取得**（Run 的实例从 App 拿渲染用的快照、当前 Task 和接收时间作输入，和 `useTaskPanel` 一样）：
  - 来自 Run 的实例：`task`、`memory`、`history`、`runManifest`、`snapshotReceivedAt`、`onCompact`、`onRetryInput`、`onDiscardInputRetry`、`onEditInput`、`loadRunTools`、`loadFilePreview`、`describeFile`、`loadAttachmentThumbnail`。
  - 来自快照和会话：`revision`、`securityEpoch`、`synchronized`、`responseDisabled`、`fileChangesEnabled`、`outputsEnabled`、`connectorName`。
  - 来自导航：`onOpenSettings`、`onOpenConnectors`，用 `useNavigationActions()`。
- **20 个来自别处**：
  - 输入框 6 个：`localSubmissions`、`requestingStop`、`composerHasDraft`、`retryAvailable`、`onPrepareRetry`、`onInspectDraft`。
  - 任务面板 6 个：`onPreviewFile`、`onReviewFileChanges`、`onShowOutputs`、`onPreviewWorkspaceFile`、`workspaceRoot`、`workspaceIdentity`。
  - 审批 2 个：`onRespond`、`renderPendingUi`。
  - 反馈 2 个：`onReport`、`onRunError`。
  - 账号 1 个：`recharge`。
  - 补充卡片 1 个：`renderRunSupplement`。
  - app 2 个：`webLink`、`onOpenSentAttachment`（媒体查看器）。

**（4）收件箱交接**（逐个功能列出它碰到的东西）

| 功能 | 交接碰到的东西 | 行 |
|---|---|---|
| inbox | 入口 `InboxHandoffProvider`：client 端口 `handoffSessions`、`changeHandoff`，四个事件 `onVerify`、`onOpen`、`onCreate`、`onResume`；记录格式和工具 `features/inbox/handoff-drafts.ts`；`inboxPage.closeTask()` | 4259-4288、1893、1935 |
| composer | 新任务草稿的槽位 `handoff.<id>`（947-949）；起草（1924）；引文开关（3516-3541）；发送时加引文（316-323、1160-1165、2020-2025）；交接状态 `handoffId`、`handoffNotice`、`handoffRequest`、`handoffBusy`（377-380）；草稿列表和当前交接（921-946）；锁的读方（1233、1767、3521、3686、3701、3705）；状态行（3380-3388、3482-3496）；起步卡片被挡（4358）；自动目录不可选（3671）；建好后转交草稿（1943-1962）；`submitRun` 的分支（2074-2165）；断线后核对 `reconcileDraft`（1979-2011）；核对别名 `verifyDraftAliases`（1847-1889） | 见左 |
| models | 交接草稿记着它的模型：`newTaskModelSelectionState(…, handoff?.model ?? newTaskRequestedModel)`（1168-1171）；打开时设成指定模型（1897）；改模型时写回记录（3805-3812）；发送时写进待建记录（2115） | — |
| workspaces | `pendingWorkspace` 就是草稿目录（1107）；建 Task 用的目录和 epoch（2132-2135、2116）；没有目录时不能发（1233）、提示「选目录」（3386-3387） | — |
| 另有 | 审批模式（2139、1896）；导航（1891、1899、1975-1976、`leaveHandoff` 1340-1343、`prepareNewTaskDraft` 1293-1294）；reducer（1898）；提交引擎的待转交草稿（1973） | — |

- 结论：models、workspaces 这两项碰到的，其实都是**新任务草稿的字段**（指定模型、目录）。它们的选项数据分别来自 `stores/` 的 selector 和快照。只有收件箱是另一个功能。

**（5）快照接纳中枢和视图范围里属于这一簇的步骤**（1453-1641）：

| 回调 | 步骤（行） | owner |
|---|---|---|
| `onSnapshot` | 安全代次变了，收窄历史请求（1457-1460） | Run |
|  | 安全代次或历史代次变了，清输入历史（1461-1466） | 输入框 |
|  | `snapshotWriter.accept`（1472） | app |
|  | 本地记录：已投影的移除，有回执的标成已接受（1473-1499） | 提交引擎 |
|  | 对账（1500） | 提交引擎 |
|  | 历史请求只留列出的 Task（1501-1510） | Run |
|  | 裁剪草稿、释放附件、待转交 Task 的保留（1511-1520） | 输入框（保留集合归提交引擎） |
|  | 退掉选不中的 Task 的会话（1521-1529） | 提交引擎 |
|  | `dispatch`（1530-1535）、打开待选 Task（1538） | app |
|  | 打开时转交草稿（1539-1546） | 提交引擎 |
| `onSecurityInvalidated` | 清输入历史（1567）、停止反馈的诊断（737）、收窄历史（1572-1574） | 输入框、提交引擎、Run |
| `onGeneration` | 清输入历史（1583）；停止反馈、会话、本地记录标成未知、停止锁存（722-733）；历史请求（1585）、阅读位置（1586-1588）；取消在途的附件添加（1591-1594） | 输入框、提交引擎、Run |
| 视图范围 | `beforeRunId`（1615）归 Run；`receipts`（1621-1628）归提交引擎；其余归导航和搜索 | — |

#### 10.19.2 owner

| 东西 | owner | 理由 |
|---|---|---|
| 草稿、当前 scope、草稿字段（目录、指定模型、新任务的审批模式）、模型选项和 Task 的模型选择、附件、准入、输入历史、斜杠命令、从 Run 放回草稿、文件引用、输入框的 Skill 目录刷新 | composer | 都是下一条消息的内容和发送条件。Task 的模型选择决定下一次 Run 用什么模型，控件也在输入框里（§10.12 已经把它排给输入框）。审批模式只是新任务草稿的一个字段，菜单本身仍是审批功能的视图，经 slot 放进来 |
| 会话、本地记录、对账、发送 | composer（提交引擎） | 见下面「要定的两件」第 1 件 |
| 取消、停止反馈、停止锁存 | composer（提交引擎） | 见下面「要定的两件」第 2 件 |
| 交接 | composer；收件箱只负责入口 | 清点第 4 部分。交接的状态和流程碰到的，除了 `closeTask` 全是输入框和提交引擎的东西。反过来交给 inbox 的话，inbox 要拿到新任务草稿、Task 草稿、草稿 store、提交会话、scope、目录、模型意图、审批模式，几乎是输入框的全部 |
| `handoff-drafts.ts`（记录格式和工具） | `stores/` | inbox 的 `InboxHandoff.tsx` 和 composer 都要用，功能之间又不能互相导入（R3）。它是只依赖合同类型的纯函数，先例是 `stores/run-input.ts`（composer 和 tasks 共用，§3.4） |
| 历史分页、阅读位置、过程页、文件预览和描述、压缩、失败输入的重试和放弃、改写、关闭会话重试 | tasks（Run） | 对象都是已经存在的 Run 和它的输入。命令都在 `metawork.tasks.*`，由 TaskContent 发起（关闭会话重试的按钮除外：它在输入框上方那一行，命令仍是 Run 的） |
| reducer（合并过的快照、当前任务、草稿开关） | app，留在 `stores/store.ts`，由 App 持有，不拆 | 见 §10.19.3「导航状态」 |
| 中枢 | app | §7。各功能给出同步函数，在原位置调用，顺序不变 |
| 媒体查看器、文件菜单、外链、对话文件（`app/conversation-files.ts`） | app | 都有两个以上的功能在用：查看器服务输入框和 Run，文件菜单服务 Run、面板和输入框（§3.3） |

**要定的两件**：
1. **本地提交记录和对账归提交引擎（composer），不归 Run。**
   - 记录是在发送那一刻、按草稿 scope 建的。它保存的是这次要复用的草稿，状态也跟着会话变：提交中、已接受、未知、失败、已取消。
   - 加附件时要让出被拒草稿的附件，「重新编辑」要把草稿放回输入框。
   - 对账判断的是「这次发送 Host 到底收没收到」，比对的是会话代次和回执，§5.1 已经写明它跟输入框走。
   - Run 对记录只做一件事：显示。它要的是视图数据，经 App 传进来；对账要 Run 保留历史时，调 Run 给出的 `retainHistory`。
   - 反方案：归 Run。那样 Run 要拿到会话、草稿 scope、附件让位和草稿写回，接口反而更宽。
2. **取消归提交引擎（composer），不归 Run。**
   - 停止分本地和 Host 两半。本地一半是把还没送出的消息标成已取消；建 Task 还没结束时，要先等它建好再停，免得停止之后点的发送跑到停止前面去。这个顺序由 `TaskSubmissionSession.stop` 一处保证。
   - 停止反馈开始时，要拿到这个 scope 里还在途的本地记录（`begin` 的第三个参数）；在途判断也按草稿 scope（`pending(scope, task)`）。
   - 停止按钮、双击 Esc 和停止那一行都在输入框里。
   - 反方案：Run 持有反馈和锁存、调 Host 的 `stop`，本地一半由提交引擎交出。这样一次停止要在两个功能之间来回调三次：查会话、取记录 id、`session.stop`，原来的顺序保证也被拆开。
   - Run 要的只有「这个 Task 现在是否在请求停止」，用来禁用补充卡片和 Run 的进行中提示。
   - 停止反馈的文案键叫 `run.*`，那是用户看到的措辞，和代码归谁无关，不改。
   - 所以 §3.3 那一行要更正：`task-stop-feedback.ts` 归 composer，在 PR 15 搬的时候改。

**输入框和 Run 之间的接口**（全部经 App 传 props；两边的实例都由 App 持有）：

| 方向 | 项 | 用途 |
|---|---|---|
| 输入框 → Run | `localSubmissions`（视图数据：id、锚点、状态、原因、阻挡的 Task、超限、草稿正文和附件名、能否复用） | 显示本地消息气泡 |
|  | `onReuseSubmission(operationId)` | 气泡上的「重新编辑」 |
|  | `requestingStop` | 禁用补充卡片和 Run 的进行中提示 |
|  | `composerHasDraft`、`retryAvailable` | Run 上的「重试」是否可用、提示怎么写 |
|  | `onPrepareRetry(input, taskId, runId)` | 把 Run 的输入放回草稿 |
|  | `onInspectDraft()` | 聚焦输入框 |
|  | `onQueuedInputsReturned(taskId, texts)` | 改写被接受后，把被丢掉的排队消息放回草稿（原 `restoreQueuedDraftText`） |
| Run → 输入框 | `history`（`loading`、`loadEarlier()`） | `@` 文件选择器里加载更早的文件 |
|  | `retainHistory(taskId, runId)` | 对账找到已投影的 Run 后保留历史 |
|  | `compact()` | `/compact` |
|  | `retrySessionClose(task)` | 输入框上方「关闭会话失败」那一行的按钮 |

- 消息气泡的视图（3224-3310 那段 JSX）归 tasks，叫 `LocalSubmissionMessage`。它用 tasks 的 `UserInputMessage`、`SkillMessageBody`，自己声明要的视图数据类型，靠结构类型接住输入框的记录，不导入 composer。

#### 10.19.3 只用已有构件

| 需要 | 用什么 | 不加什么 |
|---|---|---|
| 实例放在哪 | App 持有 `useComposer…` 和 `useTaskRun` 的唯一实例，先例是 `useTaskList`（§10.17）、`useTaskPanel`（§10.18）。中枢、视图范围、导航、models 的 `useModelSetup`、收件箱入口、Skill 页、起步卡片都要拿到同一个实例 | 不放进 store：里面有 `useHostCommand` 的状态和 ref，不是纯数据（§10.17 同理） |
| 视图拿数据 | 两个组装组件：`features/composer/TaskComposer.tsx`、`features/tasks/TaskConversation.tsx`。各自只有一个读者，经 props 给 | 不加 Context。§10.18 留下的「`TaskContent` 的面板入口要不要换成 Context」，结论是不换：读者只有 `TaskConversation` |
| `ComposerFooter`、`TaskContent` 本身 | props 和 DOM 都不改。它们被 `composer-render`、`composer-controls`、`task-panel` 等直接渲染 | — |
| 命令的代次 | 压缩、失败输入的重试和放弃、改写、关闭会话重试、Task 的模型选择、输入框的目录刷新，都走 `useHostCommand`。占 `task:<id>` 的照 PR 10 写成内外两层：外层持 key，内层发请求 | 不新增登记 key：composer 占 `task:<id>`、观察 `workspace.choose`，Run 占 `task:<id>`，D4 不变 |
| 提交、停止和改写的代次 | `TaskSubmissionSession` 自己的 `current()`，`cancelRun` 和交接里的 `current()`，原样搬过去。此刻的代次用 `GenerationNow` 端口，由 App 传 `hostConnection.generation`，先例是审批（PR 7）和任务列表（PR 10）。改写一条已发的消息（Run 的 `editRunInput`）也照 main 原样搬（12-14 主会话定，PR 13） | 不套 `useHostCommand`，三者是同一个道理：答复带着 Host 已经改了用户数据的事实，换代之后到达也要照它做。<br>• 发送：换代时还没结果的发送要标成「未知」，留着对账，不能当 `stale` 丢掉（`resetFeedbackContext` 725-731）。<br>• 改写：Host 接受改写的同时丢掉了排在后面的消息，迟到的「已接受」也要把它们的文字放回草稿，否则用户自己写的字就没了（PR 13 实测：main 上换代后迟到的接受照样放回，`task-run-host` 有用例）。`useHostCommand` 的 `stale` 不带答复的值，要「丢掉又放回」只能改共享原语，所以不改。<br>也不加 `services/react` 的「此刻代次」读法：§10.17 提过，但端口能用，三个使用方都是 App 层实例，没有它解决不了的问题 |
| 中枢 | 中枢留在 App。每个功能给出身份不变的同步函数（只用 setter 和 ref），在原位置调用，顺序照 §10.19.1 第 5 部分；先例是 `taskList.startGeneration()`、`taskPanel.securityInvalidated()`。一个功能在同一个回调里有两步、中间夹着别的功能的步骤时，保留两次调用，除非那个 PR 核对过中间的步骤互不读写 | 不改成 `snapshotStore` 的监听：<br>1. 换代和安全代次失效时，store 都是清空，分不出是哪一种，而这几步只在其中一种时做（§10.14、§10.17）。<br>2. 接纳时的几步，顺序写在中枢里看得见；改成监听，顺序就要靠各 hook 在 App 里的调用顺序（439-442 的注释），不显眼 |
| Skill 目录要夹在输入框中间读 | 输入框在 App 里分两次调用：先调 `useComposerDrafts`，得到当前显示哪份草稿、它的目录和 scope；App 再调 skills 的 `useSkillScope("composer", …, drafts.workspace)`；最后调 `useComposer({ drafts, skills, … })` | 不搬 `useSkillScope`、不复制一份：目录读取归 skills（§10.10），能把两个功能连起来的只有 app |
| 导航状态（`activeTaskId`、`draftOpen`、`draftProjectId`） | 留在 reducer，App 当作输入传给两个实例，和今天传给 `useTaskPanel` 一样 | 不进 `stores/navigation`（推翻 §10.17「判断」第 1 条里的建议），原因有三：<br>1. 它们的合法性由 reducer 在同一次转换里，按它合并过的快照判断（`stores/store.ts:203-249、313-340`）；拆开就是一次转换变两次写入。§10.7 那次 CI 失败，就是 store 的写入和 App 的状态没在同一批提交，渲染出了今天不存在的中间组合。<br>2. 打开待选 Task 必须排在 `dispatch` 之后（§10.16）。<br>3. 读者全在 App 的渲染里，13–15 的两个容器经输入拿到。没有 App 之外的读者，也没有它解决不了的问题 |
| 按需读取 | 过程页的读取原样搬（`RunToolsCache` 按 Task 和安全代次保留，TaskContent 按代次的 key 重挂）。输入历史保留它自己的读取器 | 不改走 `useHostRead`：过程页是每个 Run、每页各读一次，属于多资源读取，§10.18「判断」第 1 条已有结论 |
| 渲染期间写 ref（§13 那一条）：`composerDraftRef`、`composerDraftScopeRef`、`attachmentAudience`、`localSubmissionsRef`、`taskDraftActionContext`、`activeTaskIdRef` | 随 owner 原样搬进 hook | 不在 13–15 改写法：这些 ref 被 await 之后的续体读，改写法会改时序；也没有报告过的缺陷。§13 那一条保留 |
| 请求 | D13：`metawork.tasks.*` 的其余请求随各 PR 进 `TaskRequests`；`metawork.attachments.*`、`metawork.media.*` 进 `services/requests/attachments.ts`、`media.ts`。连接级状态照 PR 11 的做法留在 `client.ts`，由它注入 | 不搬 `metawork.inbox.readTask`：收件箱自己也在用，归收件箱以后的 PR。composer 经窄端口调用 |

#### 10.19.4 拆分

每个 PR 都按 §10.2 证明行为不变：
- 描述用户可见行为的断言一行不改，只有 D9 例外，逐条列出、各配测试。
- 每个 PR 都跑渲染整个 App 的 8 个套件，加上相关功能的套件。
- `npm run check`、`npm run format:check`、两个边界套件。
- `git diff --stat` 里没有 CSS、`i18n/`、`contracts/__fixtures__/`、`build.zig`、Zig 文件。
- 先在 main 上钉住搬家要经过、但还没有用例覆盖的规则（先例是 `task-list-host`、`task-panel-host`）。变异只做在新钉住的规则和改写的续体上。
- 两个视图的 props 不变；移动的 effect 要核对它和 App 里其他 effect 的先后（先例 §10.17、§10.18）。

下面的行数是按 §10.19.1 的行段清点、减去新增接线后的粗估。

**PR 13：Run 和任务内容 → `features/tasks`**（约 −450）
- 搬：
  - `features/tasks/hooks/task-run.ts` 的 `useTaskRun`：历史分页（821-848）、阅读位置（799、801-820）、过程页（854-862）、文件预览和描述（886-899）、发出的附件缩略图、压缩（2805-2870，带走自己的 `task:<id>` 实例）、失败输入的重试和放弃（2315-2371）、改写（2383-2393、2417-2448）、关闭会话重试（2449-2472）、`inputRetryActions`；以及中枢的三步（第 5 部分里的 Run 行）。
  - `features/tasks/TaskConversation.tsx`：组装 `TaskContent`，`key` 不变。
  - `features/tasks/LocalSubmissionMessage.tsx`：原样搬 3224-3310 的 JSX。
  - `stores/history.ts` → `features/tasks/history.ts`（§3.4：只有 App 用）。
  - 删掉没用到的 `currentTaskStatus`（§13），用 `tsc --noUnusedLocals` 证明。
- 请求：`metawork.tasks.process`、`.retryInput`、`.discardInputRetry`、`.editInput`、`.retrySessionClose`、`.compact` 进 `TaskRequests`。
- 留在 App：
  - `renderRunSupplement`（756-780，见 §10.19.5）；
  - 审批的 `renderPendingUi`、`onRespond`；
  - 面板入口、`recharge`、`onReport`、`onRunError`、`webLink`、媒体查看器；
  - 本地记录，到 PR 15 为止：由 App 映射成视图数据传进去；
  - `restoreQueuedDraftText`，到 PR 14 为止，作为 `onQueuedInputsReturned` 传进去。
- 预计的 D9（动手时逐条核对，有一条就配一个测试）：
  1. 换代后才回来的压缩答复不再在新代次里等视图（内外两层写法；main 上外层只持 key）。
  2. 换代后才回来的失败输入重试、放弃和关闭会话重试同上；重试抛错之后用 `fetchSnapshot` 核对回执的那一步，也不在新代次里做。
  3. 改写有一处要先核对：main 上旧连接的答复是否还能以「被接受」回来（§10.18 记过 client 对旧连接的答复抛 `AbortError`）。如果能，今天迟到的接受会把排队消息放回草稿；按 D9 丢弃就会丢掉这些文字。那样不能直接丢弃，要报给主会话定。
     - **12-14 已核对、已定**：能回来（client 对普通请求不按连接代次拦截），main 上照样放回。主会话定为改写照原样搬、不走 `useHostCommand`，没有 D9（§10.19.3「提交、停止和改写的代次」，§10.20）。
- 测试：
  - `task-panel`（直接渲染 `TaskContent` 和整页）、`run-error-report`、`output-edit`、`conversation-rail`、`reply-files`、`run-tools`；
  - `app-history`（改路径）；
  - `task-list-host`（压缩占 key、超时的用例）；
  - `composer-submission`（气泡上的「重新编辑」）；
  - `navigation-host`；
  - 新文件 `task-run-host`，先在 main 上钉住重试、放弃、改写、关闭会话重试和压缩的反馈顺序、等视图和锁。
- R10：27 → 21。

**PR 14：输入框 → `features/composer`**（约 −1,400）
- 搬：
  - `hooks/drafts.ts` 的 `useComposerDrafts`：两个草稿 hook（920、950）、新任务草稿的 id 和 scope（947-963）、目录（1106-1124）、选目录和改目录（1761-1840）。
  - `hooks/composer.ts` 的 `useComposer`：
    - 草稿字段（373-376、796-797）；
    - 模型（1168-1171、1251-1271、1421-1425），以及 Task 的模型选择（1701-1760，带走自己的 `task:<id>` 实例）；
    - Skill 草稿对齐（1138-1159）；
    - 准入（1084-1105、1160-1177、1221-1247 里属于输入框的部分）；
    - 输入历史（800、1140-1150、3336-3379）；
    - 斜杠命令；
    - 从 Run 放回草稿（2395-2415、2871-2917、3051-3160）；
    - 文件引用（2988-3035）；
    - 输入框的 Skill 目录刷新（381、2918-2961）；
    - 起步卡片和「使用 Skill」的入口（4364-4381、4307-4331），作为实例上的函数；
    - 中枢里输入框的步骤。
  - `hooks/attachments.ts`：382-416、872-885、993-1045、2474-2746（含拖放订阅）。
  - `TaskComposer.tsx`：3401-3825 那段，顺序不变。前面那几行跨功能的内容按这样处理：
    - 关闭会话重试那一行：由 Run 给命令；
    - 模型输入受阻那一行：由 App 给 `runModelSetupAction("refresh")`；
    - `SkillReadFailure`：skills 的视图，App 作为 slot 放进来。
  - `git mv app/attachment-removal.ts`、`app/task-model-selection.ts` → `features/composer/`（§3.3；两者都只有输入框用）。
  - 删掉没用到的 `metaskProvider`（§13）。
- 请求：`metawork.tasks.selectModel` 进 `TaskRequests`；`metawork.attachments.*`、`metawork.media.*` 进 `requests/attachments.ts`、`media.ts`。
- 留在 App：
  - `useSkillScope("composer", …)`，夹在两次 composer 调用之间；
  - 审批模式菜单的 slot（#574 刚改过，展示不动）；
  - `ModelSetupNotices` slot、快速添加模型、推理强度；
  - 媒体查看器（加载原图的函数改由输入框给）；
  - 文件菜单、`feedbackWriter.setContext` 和反馈条目的清理 effect（964-986）：都是反馈 store 的事，后者也清别的功能的 Task 反馈，读 `composer.scope`。
- 过渡输入（PR 15 删掉）：输入框要读的提交、停止、交接状态，这时还在 App 里。约 16 项：
  - 提交：本地记录数、建 Task 中、这个 scope 有没有会话、退掉结果未知的建 Task、新任务 scope 的实例号、被拒草稿让出附件、`onSubmit`。
  - 停止：`stopAction`、`stopDisabled`、`onStop`、停止那一行。
  - 交接：正在显示的交接草稿、锁、来源头、状态行、改模型时写回记录。
  - 为什么先搬输入框：反过来先搬提交引擎，它要从 App 接约 25 项输入。
- ~~预计的 D9：换代后才回来的 Task 模型选择答复、输入框目录刷新答复，不再在新代次里等视图、不再 settle。main 上 settle 无效（反馈已被换代重置），所以看不出差别。~~
  - **12-15 主会话定：不做**。这一步只负责搬，界面上本来也看不出差别，不为这个单独改行为；两条按 main 原样保留，没有 D9（§10.21）。
- 测试：
  - `composer-render`、`composer-controls`、`composer-slash`、`composer-input-history`；
  - `attachment-add`、`attachment-receive`、`attachment-capacity`、`attachment-removal`（改路径）；
  - `host-drafts`、`model-setup`、`task-model-selection`（改路径）、`workspaces-host`、`navigation-host`、`skill-import-interaction`；
  - 新文件 `composer-host`，先在 main 上钉住：模型选择占 key 和反馈、目录刷新的规则、选目录的反馈键、起步卡片和「使用 Skill」。
- 源码断言：§10.3 原来标给 15 的几条在这一步改。
  - `frontend-boundaries:941`、`:945`（`canCreateTask`）改读 `hooks/composer.ts`；
  - `:1007`（`setDraftWorkspaceById`）、`:1026`（`composerWorkspaceId`）改读 `hooks/drafts.ts`；
  - `:1030`（`selectedTaskSummary`）留在 App，照样成立；
  - `new-task-model-selection:274-279` 改读新文件。
  - §10.3 那张表由这个 PR 更新。
- R10：21 → 12。

**PR 15：提交、停止和收件箱交接 → `features/composer`**（约 −1,050，含删掉 PR 14 的过渡输入）
- 搬：
  - `hooks/submission.ts`：
    - 会话、本地记录和对账（302-314、461-712）；
    - 派生和三个 effect（1178-1220、1644-1659）；
    - `prepareNewTaskDraft`（1291-1329）；
    - `submitRun` 除交接分支外的部分；
    - 停止：`cancelRun`、停止反馈、停止锁存（355-358、417、458、783-785、1691-1700、2747-2804、3315-3323）；
    - 待转交的草稿（451-456）；
    - 显示要用的记录（3214-3220）；
    - 中枢里提交引擎的步骤；
    - 视图范围用的 `receipts`。
  - `hooks/handoff.ts`：316-323、377-380、921-946、1229-1233、1841-2011、2074-2165、3380-3391；交接的状态行和来源头（3482-3496、3500-3544）；改模型时写回记录（3805-3812）。
  - `git mv app/task-stop-feedback.ts` → `features/composer/`（更正 §3.3）。
  - `git mv features/inbox/handoff-drafts.ts` → `stores/handoff-drafts.ts`。
- 请求：`metawork.tasks.create`、`.sendInput`、`.stop`、`.handoff` 进 `TaskRequests`。`.handoff` 的三个请求整个搬：inbox 的端口从 `Pick<BridgeClient, "handoffSessions" | "changeHandoff">` 改成 `{ tasks: Pick<TaskRequests, …> }`，只改调用名。
- 留在 App：
  - `InboxHandoffProvider` 的组合（4259-4288）：四个事件接到 composer 的交接动作。`inboxPage.closeTask()`、导航和 `dispatch` 由 App 在同一个处理函数里按原顺序调用，同一批渲染。
  - 中枢里转交草稿的那一步：`navigation.openListedTask(next, composer.takeDraftFor)`。
- 预计没有 D9：引擎的代次判断原样搬（见 §10.19.3）。真出现差异再逐条列出。
- 测试：
  - `composer-submission`：91 个用例，含交接三条（`Inbox handoff takes the verified task into the workbench: fresh / lost / not-created`）、停止、结果未知和回执；
  - `task-stop-feedback`（改路径）；
  - `inbox`（改路径和调用名）；
  - `host-drafts`、`attachment-removal`。
  - 变异只做在对账和停止顺序里没有用例经过的地方。
- R10：12 → 6，之后这就是最终上限；同一个 PR 把 R7、R10 的说明改成最终形态（§10.19.6）。

**做完 15 之后**：App.tsx 约 1,650 行，比 §10.1 预计的 1k–1.5k 多。多出来的主要是约 270 行 import，以及外壳、设置、插件页、收件箱页、头部的组合。剩下 6 个 `client.` 成员：`available`、`onTaskOpen`、`onShortcut`、`registerNotificationText`、`openExternalLink`、`files`（文件菜单）。它们是原生事件和通知文案（§10.16「留给后面 PR 的」），以及外链和文件菜单，不在这一簇里。12-14 主会话定：它们属于外壳，就留在 App，不再搬（§10.19.6）。

#### 10.19.5 在途工作

- **Office PR 1**（`feat/office-authoring-consent`，本地 `28f9c32a`，基于 `40ed70a3`，还没推送），核对过它的前端改动：
  - App.tsx：`renderRunSupplement` 那段加一个 `OfficeRunRequest`，加一行 import（142 之后）；
  - `stores/store.ts`：初始快照和 reducer 里加 `officeComponent`；
  - 合同、i18n、CSS；
  - 新建 `features/office/`，卡片自带 `useOfficeRequestCommands`，走 `useHostCommand`；
  - 新建 `services/requests/office.ts`。
- **Run 下方的补充卡片最后归谁、从哪里挂进来**：
  - **slot 归 tasks**：`TaskContent.renderRunSupplement({ taskId, runId, disabled })`。`disabled` 由 tasks 自己算（`!synchronized || requestingStop`）。
  - **卡片归各自的功能**：mcp 的 `McpRunInstallations`、office 的 `OfficeRunRequest`。命令和进行中状态都在卡片自己的功能里。
  - **把卡片放进 slot 的组合归 app**：功能之间不能互相导入，能同时拿到两个功能组件的只有 app。就是 App 里现在那段 `useMemo`（756-780），13–15 原样保留。PR 13 只把它的结果作为 prop 交给 `TaskConversation`。
  - 以后有第三张卡片，也在这段里加一行，不加注册表。
- 为了不冲突：
  - 13–15 都不改 `renderRunSupplement` 那段和它前后各三行，不动 142 行附近的 import，不改 reducer 和 i18n。
  - 谁后合并，谁就在合并后重跑渲染整个 App 的 8 个套件和 `task-panel`。两边共用 Run 的 slot，文本上没冲突不等于合在一起也能过。
- **#574**（已在 main，`f452b3da`），它改了审批卡片的显示和 Task 的模型选择：
  - 审批卡片（`renderPendingUi` → `ApprovalPanel`）和审批模式菜单（`ApprovalModeMenu`、`NewTaskApprovalModeMenu`）仍由 App 作为 slot 组合，13–15 不动它们的代码和 props。
  - 模型选择在 PR 14 原样搬：`task-model-selection.ts` 只做 `git mv`，`ModelSelector` 的 props 和 DOM 不变。
  - `TaskContent`、`RunProcess` 不改。

#### 10.19.6 边界规则

- **R10**：各 PR 调到实测值，27 → 21 → 12 → 6。
  - PR 13 去掉 `readRunProcess`、`retryInput`、`discardInputRetry`、`editInput`、`retrySessionClose`、`compact`。
  - PR 14 去掉 `selectTaskModel`、`workspaces`、`skills`、`createAttachmentAdd`、`attachmentInputMode`、`attachmentThumbnail`、`previewAttachment`、`releaseAttachment`、`onFileDrop`。
  - PR 15 去掉 `stopTask`、`fetchSnapshot`、`createTask`、`sendInput`、`reconcileHandoff`、`readInboxTask`。
  - 12-14 用语法树规则核对过：今天正好是 27 个，`registerNotificationText` 是跨行写的，也算在内。
- **15 之后的最终形态**（12-14 主会话定，不加第 16 步）：
  - 剩下的 6 个成员是外壳的 Host 访问，留在 App。
  - R10 不再是迁移期的棘轮，改成最终规则：App.tsx 的上限定为 6，表外的 `app/` 文件仍是 0。其余几项照旧：`host-settings.ts` 2；两份 legacy 导入是登记过的过渡代码，按 `transition-compatibility.md` 到期删文件时去掉各自那一项。
  - R7 对 App.tsx 的豁免同样收成最终形态：不再叫「迁移期间豁免」，App.tsx 就是登记过的 Host 访问点之一，它能碰到多少 client 成员由 R10 的上限管住。
  - §9 里 R7、R10 的说明（R10 那句「迁完删掉这条，由 R7 接管」）、守卫里 R10 的注释和报错文字（今天写的是 migration ratchet），以及 `project-structure.md:63` 的「迁移期间…暂时除外」，都在 PR 15 一起改。
- **R1–R9、R11、R12 的检查都不改**（R7 只改对 App.tsx 的说法，见上）：
  - 新文件都落在已有的层里：`features/composer/hooks/**`、`features/tasks/hooks/**`、两个组装组件、`stores/handoff-drafts.ts`、`services/requests/` 下的新文件。
  - R7：只有 `hooks/**` 拿 client，组装组件只收 hook 的结果。
  - R3：`handoff-drafts.ts` 搬到 `stores/` 后，inbox 和 composer 都不用互相导入。
  - R5：`stores/handoff-drafts.ts` 只导入合同类型。
  - R11：管的是 `services/` 的顶层条目，`requests/` 下的新文件不用登记。
- D10 里两条可选规则（app 不得持有功能的 `useState`、props 上限）仍然不建议加。

#### 10.19.7 待定事项（12-14 主会话已定）

1. **13–15 的顺序**：提议改成 Run → 输入框 → 提交、停止和交接，原表是交接在前（理由见结论第 6 条）。
   - 另一种做法：把 14、15 合成一个 PR，省掉约 16 项过渡输入；代价是这个 PR 的 App.tsx 减少约 2,450 行，比之前最大的迁移 PR 大三倍。
   - 提议分开：提交、停止和交接带着自己的合同（发送身份、结果未知、回执对账、不自动重发、待建标记先落盘），审查和回退的风险都和输入框分开。
   - **定了**：按新顺序，分成三个 PR，14 和 15 不合并。
2. **15 之后剩下的 6 个 `client.` 成员**（原生事件、通知文案、外链、文件菜单）：要不要在 §10.1 加第 16 步。
   - **定了**：不加。它们属于外壳，留在 App；R10、R7 对 App.tsx 的规定收成最终形态，见 §10.19.6。
3. 动手时可能要定一条：PR 13 的改写，如果 main 上旧连接还能以「被接受」回来（§10.19.4 PR 13 的 D9 第 3 条），丢弃它会丢掉放回草稿的排队消息。
   - **定了**：碰到时报给主会话。12-14 PR 13 碰到了，主会话定为照原样搬（§10.19.3、§10.20）。

### 10.20 功能迁移 13 实施记录：Run 和任务内容（12-14，基于 main `2ea5c9c3`）

> 按 §10.19 的第 13 步做。`2ea5c9c3` 的前端和 §10.19 的基线 `6db69462` 相同，§10.19 的行号照样对得上。

**提交**（每个提交单独通过 `tsc` 和边界测试；测试批次见「检查」）：
1. `test(renderer): pin the Run's commands as the whole App runs them`：新测试文件 `task-run-host`，在原生桥上按命令名回答 `metawork.tasks` 的命令，后面每个提交跑的是同一个文件。钉住 main 的规则：失败消息的重发和放弃、改写一条已发的消息、关闭会话重试、压缩，各自显示什么、什么时候等视图、一次一个；另钉住「换代后迟到的改写接受照样把排队消息放回草稿」。8 个用例，在 main 的 App 上 8/8。
2. `refactor(renderer): move the Run's requests into services/requests`：D13，`metawork.tasks.process`、`.retryInput`、`.discardInputRetry`、`.editInput`、`.retrySessionClose`、`.compact` 从 `client.ts` 搬进 `TaskRequests`。R10：27 → 22（去掉 6 个名字，多了 `client.tasks`，下一个提交离开 App）。
3. `refactor(renderer): move the Run out of App`：`features/tasks/hooks/task-run.ts` 的 `useTaskRun`、组装组件 `TaskConversation.tsx`、本地消息视图 `LocalSubmissionMessage.tsx`；`stores/history.ts` → `features/tasks/history.ts`（§3.4：只有 App 用）。续体原样搬，规则一条没改。R10：22 → 21。
4. `refactor(renderer): drop the current Task status text nothing reads`：§13 的 `currentTaskStatus`，连同只有它用的 `taskDisplayState` 导入。
5. `refactor(renderer): send the Run's compaction, resend, discard and Session close retry through useHostCommand`：四条 D9，见下。
6. `test(renderer): show R10 keeps the Run's requests out of App`：R10 的违规样例。
7. `test(renderer): pin what the mutation check found untested in the Run`：变异核对发现没有用例经过的 2 处（见「变异核对」），2 个用例，都在 main 的前端上通过；改写续体加一段注释，说明它为什么照 main 的规则。
8. 本节、§10.1 第 12–15 行、§10.19 里改写那一条的决定。

App.tsx 4,576 → 4,139（−437，方案估 −450）：提交 2 +7（调用名换行），提交 3 −427，提交 4 −17。

**结构**：

| 位置 | 归属 | 内容 |
|---|---|---|
| `features/tasks/hooks/task-run.ts` | tasks | `useTaskRun(input)`：历史分页（原 821-848）、阅读位置和它的裁剪 effect（799、801-820）、过程页的读取（854-862）、文件预览和描述（886-899）、发出的附件缩略图、压缩（2805-2870，自己的 `task:<id>` 实例）、失败消息的重发和放弃（2315-2371）、改写（2383-2393、2417-2448）、关闭会话重试（2449-2472）、三者共用的锁；中枢的四个函数 |
| `features/tasks/TaskConversation.tsx` | tasks | 渲染 `TaskContent`：Run 自己的部分从 `useTaskRun` 的结果取，会话从 `useHostSession()`，导航从 `useNavigationActions()`；`key`（代次、安全代次、历史代次）照旧挂在 `TaskContent` 上 |
| `features/tasks/LocalSubmissionMessage.tsx` | tasks | 原 App 3224-3310 的气泡 JSX，原样；自己声明要显示的记录形状 `LocalSubmissionEntry`，靠结构类型接住 App 的本地记录，不导入 composer |
| `features/tasks/history.ts` | tasks | 原 `stores/history.ts`，只改一行 import 路径 |
| `services/requests/tasks.ts` | services | `TaskRequests` 多 6 个请求；过程页请求的身份（这次连接的代次和请求序号）由 client 注入，序号仍是 client 的连接级状态，新连接从 1 数起 |
| App | 组合 | 调 `useTaskRun` 持有唯一实例（在原来阅读位置那一行）；中枢在原位置调它的四个函数；视图范围读 `run.history.cursor`；`TaskConversation` 收 `run`、当前 Task、快照、`activeTaskId`、接收时间和别的功能给的 20 个 props；输入框读 `run.history.loadEarlierFiles`、`run.history.loading`，关闭会话失败那一行调 `run.retrySessionClose`，`/compact` 调 `run.compact`；成果标签的 `RunOutputs` 用 `run.loadFilePreview`、`run.describeFile` |

- `useTaskRun` 的输入：App 渲染的快照、当前 Task 和它的 id、`snapshotLoaded`、反馈 store 的写入方（`TaskRunFeedback`，R8，先例 `TaskListFeedback`）、`onQueuedInputsReturned`（App 的 `restoreQueuedDraftText`，草稿归输入框，PR 14 搬）。会话从 `useHostSession()` 读。
- 窄端口：`{ tasks: Pick<TaskRequests, 6 个>; files: Pick<FileRequests, "preview" | "describe"> } & Pick<BridgeClient, "attachmentThumbnail" | "fetchSnapshot">`。
- 实例挂在 App、不加 Context：中枢、视图范围、任务面板（`retainHistory`）、输入框和 `TaskConversation` 都要同一个实例；视图的读者只有 `TaskConversation`，经 props 给（§10.19.3）。§10.18 留下的「`TaskContent` 的面板入口要不要换成 Context」：不换，读者只有 `TaskConversation`。

**快照接纳中枢里 Run 的四步**（都只用 setter 和阅读位置，身份不变，中枢的 effect 不重订阅）：
- `onSnapshot` 一开头：`run.observeSnapshot(previous, next)`，安全代次变了就收窄历史请求（原 1457-1460）。
- `onSnapshot` 对账之后：`run.acceptSnapshot(next)`，历史请求只留列出的 Task（原 1501-1510）。`projectedTaskIds` 照旧在 App 里算，给裁剪草稿用。
- `onSecurityInvalidated`：`run.securityInvalidated()`，在原来那几行的位置（1572-1574）。
- `onGeneration`：`run.startGeneration()`，清历史请求和三份阅读记录（1585-1588），在 `resetFeedbackContext()` 之后、`approvals.startGeneration` 之前，和原来一样。

**代次语义差异**（D9，逐条列出，每条都有测试，在 `scripts/task-run-host.test.mjs`；四条测试在提交 3 的代码上都失败）：
1. 换代后才回来的压缩答复不再在新代次里等已提交视图、不再 settle。原来外层只持 key，答复照旧走完原来的续体：在新代次里读一次视图，settle 因反馈已被换代重置而无效。测试：「a compaction answered in a newer generation reads no view」。
2. 换代后才回来的重发答复同上；答复丢了（抛错）时，原来会在新代次里用 `fetchSnapshot` 问一次回执，现在不问。测试：「a resend whose answer is lost in a newer generation asks no receipt and reads no view」。
3. 换代后才回来的放弃答复同上。测试：「a discard answered in a newer generation reads no view」。
4. 换代后才回来的关闭会话重试答复同上。测试：「a Session close retry answered in a newer generation reads no view」。
- 四条在界面上看不出：新代次开始时反馈已重置，原来的 settle 本来就无效；差别只在多读一次视图和多问一次回执。
- 会话不可用时：四条命令原来就由各自的守卫挡住，现在先由守卫、再由 `useHostCommand` 挡住，都不发出。守卫看渲染时的会话，`useHostCommand` 看最近一次提交的会话；两者之间的空隙里如果变成不可用，命令不发出，已经 begin 的反馈 settle 为空（PR 10 提交 9 的写法），界面上没有入口能走到。
- **改写不改**（12-14 主会话定，§10.19.3「提交、停止和改写的代次」）：改写的续体照 main 原样搬，不走 `useHostCommand`，没有 D9。核对的事实：client 对普通请求不按连接代次拦截，Host 接受改写时已经丢掉了排在后面的消息，main 上迟到的「已接受」照样把它们的文字放回草稿；按 D9 丢弃就会丢掉用户自己写的字，`useHostCommand` 的 `stale` 又不带答复的值。提交 1 的用例「an edit accepted after a new generation began still brings back the queued messages」钉住这一条。

核对过的结构变化，都不改用户看到的行为：
1. `useTaskRun` 在原来阅读位置那一行调用，它的裁剪 effect 仍排在 App 其余 effect 之前；新加的两个 `useHostCommand` 实例只有自己的 effect，不读写 App 的状态。
2. `TaskContent` 的 `key` 搬进 `TaskConversation`，值和原来一样（`useHostSession().generation` 就是 App 解构的 `bridgeGeneration`），换代时照样整块重挂；`TaskConversation` 本身不渲染元素。
3. `onOpenSettings`、`onOpenConnectors` 改用 `useNavigationActions()`：它调用最近一次提交的渲染的实现，`TaskContent` 本来就用 `useEventCallback` 包着这两个回调，取到的是同一个实现。
4. `connectorName` 在 `TaskConversation` 里按同一个快照算；头部的「报告问题」仍用 App 自己那一份。
5. 失败消息、改写、关闭会话共用的锁从 `useRef(new Set())` 改成 `useState(() => new Set())`，同一个对象，语义一样。
6. 本地消息：App 仍持有记录，把每条映射成 `LocalSubmissionMessage` 元素交给 `TaskContent.localSubmissions` 和新任务视图的 `pendingContent`，`key` 从 `UserInputMessage` 移到 `LocalSubmissionMessage`，DOM 不变。「重新编辑」的处理照原样留在 App（`reuseLocalSubmission`）：它写输入框的草稿和本地记录，PR 15 随提交引擎搬。

**和方案的差异**：

| 项 | §10.19 | 实际 | 原因 |
|---|---|---|---|
| App.tsx 减少 | −450 | −437 | — |
| 本地消息怎么给 Run | 输入框给 `localSubmissions` 视图数据，Run 自己建气泡 | 气泡的视图在 tasks，App 映射记录、把元素交给 `TaskContent` | 新任务视图的 `pendingContent` 也要同一批元素，它由 App 交给 `TaskWorkspace`；`TaskContent` 的 props 也就不用改（`task-panel` 等直接渲染它）。归属不变：视图在 tasks，记录在输入框 |
| 改写 | §10.19.4 D9 第 3 条：先核对 | 照 main 原样搬，没有 D9 | 主会话定，见上 |
| 新的操作身份 | 没写 | Run 自己生成（`newOperationId`，和输入框 `newComposerOperationId` 同一个写法） | 重发和改写要新的操作身份；功能之间不能互相导入（R3），Host 只要有界的可打印身份 |
| 发出的附件缩略图 | Run 自己的 | Run 和 App 各一份，App 那份给输入框的附件，到 PR 14 | 输入框还在 App |
| 过程页请求 | 进 `TaskRequests` | 进了；身份由 client 注入 | 请求序号是连接级状态，先例 PR 11 的预览资源和文件操作 |
| `FeedbackReports` | 没提 | 只改调用名 `client.tasks.process` | 它也读过程页，D13「别处只改调用名」 |

**测试改动**（§10.2 允许的两类）。描述用户可见行为的断言一行没改。
- 调用名（D13，提交 2）：
  - `bridge-client`：`client.compact`、`client.editInput` → `client.tasks.compact`、`client.tasks.editInput`。
  - `task-panel`：多加载 `TaskRequests`，打桩循环把 `tasks.` 开头的打到 `TaskRequests.prototype`；`renderAppFixture` 的默认打桩 `readRunProcess` → `"tasks.process"`，「App compact errors stay local…」的覆盖键 `compact` → `"tasks.compact"`。
  - `composer-submission`：「A retryable Session close…」把 `retrySessionClose` 打到 `TaskRequests.prototype`（原 `BridgeClient.prototype`）。
- 路径：`app-history` 从 `features/tasks/history.ts` 加载。
- 边界测试：R10 的 `App.tsx` 上限 27 → 22（提交 2）→ 21（提交 3）；提交 6 的新用例：真实的 App.tsx 在上限下不报，加回 `client.tasks.compact` 或 `client.readRunProcess` 任一个就报 R10。把上限临时改回 22，这条和真实源码树的检查都失败。
- 新测试 15 个：`task-run-host` 14 个（提交 1 钉住 main 的 8 个，提交 5 的 D9 4 个，提交 7 的 2 个），`frontend-boundaries` 1 个（提交 6）。没有删测试。§10.3 没有标给本 PR 的源码断言。
- `task-run-host` 钉住 main 的 10 个（提交 1 的 8 个、提交 7 的 2 个）都在 main 的前端上跑过（`git archive 2ea5c9c3` 取出前端，换上本分支的测试文件）：10/10；D9 的 4 个在那里失败，是有意的差异。

**变异核对**：每处只跑相关的套件，每个进程堆上限 2 GB、每个测试限时 60 秒，一处一处跑。
- 搬动的代码 8 处，第一轮拦住 2 处：「重新编辑」什么也不做（`composer-submission` 5 个用例失败）；压缩不占 `task:<id>`（`task-list-host` 2 个失败）。
- 没拦住的 6 处，补了用例的 2 处（提交 7），补完重跑都失败：
  - `TaskContent` 丢掉按代次、安全代次、历史代次的 `key`：「a new history epoch closes a message edit being written」。
  - 输入框的「加载更早的文件」不给：「the Composer's file picker loads earlier files through the Run's history」。
- 拦不住、整页看不出的 4 处，都是中枢里 Run 的步骤，main 上也没有用例：
  - 换代不调 `run.startGeneration()`：它清历史请求和三份阅读记录。历史请求在同一次换代里还会被安全代次那一步按阅读锚点收窄，而 jsdom 没有布局、取不到锚点，收窄时就全清了；阅读位置和展开状态要真实布局，或要过程页的工具记录才看得出。试过一个「换代后重开 Task 从最新的 Run 读起」的用例，在变异下照样通过，没有留下。
  - 不调 `run.acceptSnapshot(next)`：它只剪掉已经不在列表里的 Task 的历史请求，要那个 Task 的 id 再被列出来才看得出。
  - 不调 `run.observeSnapshot` 或 `run.securityInvalidated()`：两者互为备份，安全代次一变，连接报告失效时收窄一次，新代次的快照到达时再收窄一次；去掉一个，另一个照样收窄。
- D9（提交 5）：四条用例在提交 3 的代码上都失败，相当于「请求不经 `useHostCommand`」这处变异。
- R10（提交 6）：上限改回 22，新样例和真实源码树的检查都失败。

**检查**（HEAD 为本节所在提交）：
- `tsc` 和两个边界套件：提交 2–7 各自跑过，都通过。
- 每次跑测试前都确认过机器上的负载；另一个会话在跑 Zig 时，完整运行等它结束才开始（等了 45 秒）。批量运行都设了每进程堆上限。
- 提交 1：`task-run-host` 在 main 的 App 上 8/8。
- 提交 2：8 个整页套件之外的定向批次（两个边界套件、`bridge-client`、`task-run-host`、`composer-submission`、`task-panel`、`feedback-interaction`、`task-list-host`、`run-error-report`）529/529。
- 提交 3：8 个整页套件，加 `task-panel-host`、`task-list-host`、`task-run-host`、`navigation-host`、`app-history`、`conversation-rail`、`reply-files`、`run-tools`、`output-edit`、`bridge-client` 和两个边界套件：817/817，用时 116 秒。
- 提交 4：`i18n` 和边界套件 28/28。
- 提交 5–7：`task-run-host` 12/12、14/14；R10 的两个用例。
- `npm run check`（wire 检查、`tsc --noEmit`、SDK 检查）、`npm run format:check`：通过。生成的 `.zig-cache`、`zig-pkg/` 用完已删，删前确认过里面没有 junction。
- 完整 `npm run test:node`（提交 7 的代码）：2,230 个，2,220 通过、10 跳过、0 失败，用时 102 秒。
- `git diff --stat 2ea5c9c3..HEAD`：没有 CSS、`i18n/`、`contracts/`（含 `__fixtures__/`）、`build.zig`、Zig 文件的改动。DOM 结构不变：`TaskConversation` 不渲染元素，`LocalSubmissionMessage` 渲染的是原来那段 JSX。

**留给后面 PR 的**：
- PR 14：`restoreQueuedDraftText`（`onQueuedInputsReturned` 的实现）、App 给输入框的那份附件缩略图、`prepareRetry` 等从 Run 放回草稿的几件，随输入框搬；`TaskConversation` 收的输入框那 6 个 props 换成输入框实例的成员。
- PR 15：本地记录和「重新编辑」（`reuseLocalSubmission`）、`requestingStop`，随提交引擎搬；`LocalSubmissionMessage` 的映射随之换成提交引擎的记录。
- 头部的 `TaskInformation`、「报告问题」和 `connectorName` 是外壳的组合，留在 App。

### 10.21 功能迁移 14 实施记录：输入框（12-15，基于 main `a28469d6`）

> 按 §10.19 的第 14 步做。§10.19 的行号以 `6db69462` 为准，PR 13 之后对不上了，下面只写搬到哪里。

**提交**（每个提交单独通过 `tsc` 和边界测试；测试批次见「检查」）：
1. `test(renderer): pin the Composer's commands as the whole App runs them`：新测试文件 `composer-host`，在原生桥上按命令名回答。钉住 main 的规则：Task 的模型选择被拒时先读视图再说原因、被接受后读视图；答复丢失时先读视图再说「未确认」；输入框的 Skill 目录刷新一次一个，被拒说原因、不读视图，失败先读视图再说；失败 Run 的输入放回空草稿，有内容的草稿不动。4 个用例，在 main 的 App 上 4/4。
2. `refactor(renderer): move the Composer's requests into services/requests`：D13。`metawork.tasks.selectModel` 进 `TaskRequests`；`metawork.attachments.*` 进 `AttachmentRequests`（`client.attachments`：`add`、`release`、`inputMode`）；`metawork.media.*` 进 `MediaRequests`（`client.media`：`thumbnail`、`preview`）。client 仍持有这次连接的附件输入和批次号，交给 `AttachmentRequests`；`MediaRequests` 用原来的预览资源。App、Run 和 7 个测试只改调用名。R10：21 → 18（去掉 6 个名字，多了 `attachments`、`media`、`tasks`）。
3. `refactor(renderer): move the attachment removal and the Task model choice state to features/composer`：`git mv app/attachment-removal.ts`、`app/task-model-selection.ts`（§3.3）。
4. `refactor(renderer): move the Composer out of App`：三个 hook，见「结构」。规则原样搬；`metaskProvider`（§13）没人读，不带过去。R10：18 → 13。
5. `refactor(renderer): drop the client imports its requests took`：提交 2 在 `client.ts` 留下的 10 个没用的导入。
6. `refactor(renderer): move the Composer's view into TaskComposer`：组装组件。R10：13 → 12。
7. `test(renderer): pin the stop's notice over the Composer`：停止到 PR 15 都在 App，这一步经 slot 进 `TaskComposer`，原来没有用例经过它。1 个用例，main 上通过。
8. `test(renderer): pin what the mutation check found untested in the Composer`：变异核对发现没有用例经过的 3 处（见「变异核对」），2 个用例，都在 main 的前端上通过。
9. `refactor(renderer): move the starter prompt and Use Skill into the Composer`：§10.19 清单里的最后两件，起步卡片放提示词和 Skill 页的「使用 Skill」，作为实例上的函数。
10. 本节、§10.1 第 14–15 行、§10.3。

App.tsx 4,139 → 2,882（−1,257，方案估 −1,400）：提交 4 −933，提交 6 −283，提交 9 −41。

**结构**：

| 位置 | 归属 | 内容 |
|---|---|---|
| `features/composer/hooks/drafts.ts` | composer | `useComposerDrafts(input)`：Task 草稿和新任务草稿两个 hook、显示哪份草稿和它的 scope、草稿的目录和工作区、新任务的工作区是否就绪、用个人目录还是项目目录 |
| `features/composer/hooks/composer.ts` | composer | `useComposer(input)`：草稿字段；新任务和 Task 的模型，Task 的模型选择在自己的 `useHostCommand({ exclusive: true })` 实例上占 `task:<id>`；Skill 草稿对齐；准入；选目录和改目录；输入历史；斜杠命令；从 Run 放回草稿（`restoreQueuedDraftText`、`prepareRetry`）；文件引用；输入框的 Skill 目录刷新；起步卡片放提示词（`applyStarterPrompt`）；「使用 Skill」（`startWithSkill`）。内部调 `useComposerAttachments` |
| `features/composer/hooks/attachments.ts` | composer | `useComposerAttachments(input)`：附件状态和它的 effect、添加、原生拖放的订阅、移除、被拒草稿让出附件、缩略图和查看器原图的加载、中枢的草稿裁剪 `pruneDrafts` |
| `features/composer/TaskComposer.tsx` | composer | App 原来 `composerFooter` 那段 JSX，顺序不变：关闭会话重试、模型输入受阻、Task 的操作反馈、停止那一行、Task 上下文、交接状态行、Skill 读取失败、`ComposerFooter` |
| `services/requests/attachments.ts`、`media.ts` | services | 见提交 2 |
| App | 组合 | `useComposerDrafts` → skills 的 `useSkillScope("composer", …)` → `useComposer`，按原来的名字解构；中枢在原位置调 `pruneDrafts`；`<TaskComposer>` 收别的功能给的 slot |

- 分三段调用：Skill 目录要按草稿的目录读，`useSkillScope` 夹在两次 composer 调用之间（§10.19.4）。
- R3：composer 不导入 inbox 和 app。交接草稿的 key 和 `newTaskDraftId` 由 App 算好传入，`conversationFileReferable`（app 层）也由 App 传入。
- `TaskComposer` 自己读会话、导航、反馈 store 和 `workspace.choose` 的登记。`useComposer` 是在 App 自己的渲染里调的，导航的 provider 在它下面，所以「使用 Skill」打开草稿要 App 传 `openNewTaskDraft`，写法和已有的 `slash.newTask` 一样。
- 别的功能给的 slot：审批模式菜单（#574 改过，原样）、`ModelSetupNotices`、模型设置的提示和菜单动作、`SkillReadFailure`、推理强度、媒体查看器、对话里的文件、Run 的更早历史、关闭会话重试。
- Run 下方补充卡片那段 `useMemo`、`stores/store.ts`、i18n 和样式都没动。

**过渡输入**（PR 15 删掉）：方案估约 16 项，实际 20 项。
- 提交（8 项）：`useComposer.submission` 的本地记录数、建 Task 中、按 key 取会话、退掉会话、新任务 scope 的实例号、本地记录的读取和去掉附件（给附件那段）；`TaskComposer.submit`。
- 停止（4 项）：`TaskComposer.stop` 的 `action`、`disabled`、`onStop`、停止那一行。
- 交接（8 项）：`useComposer.handoff` 的草稿 key、模型、锁、挡住发送；`TaskComposer.handoff` 的是否显示、来源头、状态行、改模型时写回记录（写失败返回 false，显示「交接保存失败」，不改模型）。
- 另外 `useComposerDrafts` 的 `newTaskDraftId`、`pendingWorkspace`、`submissionInstance` 由 App 给：它们属于交接和提交引擎，PR 15 随之换成 composer 自己的。

**代次语义差异**：没有。
- 模型选择照 main 原样搬：main 上它已经在 `useHostCommand` 上占 `task:<id>`，外层只持 key，续体在里面走完。
- 输入框的 Skill 目录刷新照 main 原样搬，不走 `useHostCommand`。
- §10.19.4 预计的两条 D9（换代后才回来的模型选择答复、目录刷新答复不再在新代次里等视图、不再 settle）：这两条按 main 原样保留，没有改成 D9（12-15 主会话定：这一步只负责搬，界面上本来也看不出差别）。

核对过的结构变化，都不改用户看到的行为：
1. `TaskComposer` 渲染的就是原来那段：和 main 的片段逐行比对（`git diff --no-index -w`），差别只在 slot 和 3 处换成输入的名字；模型输入受阻那一行的文案 id 由一个带类型的小函数拼，值和原来一样。
2. effect 的先后：附件的 5 个 effect 和输入历史、Skill 草稿对齐的 3 个，原来排在收件箱、文档监听、输入框的 Skill 读取、提交会话那个 effect 之前，现在在它们之后；原生拖放的订阅原来在最后，现在排在中枢的订阅之前。逐个看过：它们读写的状态互不相交（附件、输入历史、草稿 vs 收件箱、Skill 读取、待选 Task），订阅的是不同的原生事件，先后不影响结果。
3. 中枢的依赖：原来是 `taskDrafts.pruneDrafts`，现在是 `pruneDrafts`（`useCallback` 于 client 和它），client 在 provider 的生命期里不变，中枢重订阅的时机不变。
4. 「使用 Skill」打开草稿原来用 App 渲染时的 `navigation`，现在经输入调用同一个对象，在事件时调用，取到的是同一个实现。

**和方案的差异**：

| 项 | §10.19 | 实际 | 原因 |
|---|---|---|---|
| App.tsx 减少 | −1,400 | −1,257 | slot 的组合（审批菜单、停止那一行、交接的来源头和状态行）照原样写在 App 里，约 120 行 |
| 选目录和改目录 | `hooks/drafts.ts` | `hooks/composer.ts` | 它们要用附件的受众和提交引擎的会话，`useComposerDrafts` 在这两者之前调用 |
| 过渡输入 | 约 16 项 | 20 项 | 交接的来源头、状态行和是否显示要分开给；附件那段要读、改本地记录 |
| D9 | 预计 2 条 | 没做，按 main 原样保留 | 主会话定，见上 |
| App 给输入框的那份附件缩略图 | 随输入框搬（§10.20） | 搬了，在 `attachments.ts` | — |

**测试改动**（§10.2 允许的两类）。描述用户可见行为的断言一行没改。
- 调用名（D13，提交 2）：
  - `composer-submission`：多加载 `AttachmentRequests`、`TaskRequests`，在它们的原型上打桩 `add`、`release`、`selectModel`。
  - `bridge-client`：`client.attachments.release`、`client.tasks.selectModel`。
  - `attachment-receive`：7 处 `client.attachments.add(`。
  - `approvals-host`、`attachment-removal`：桩的键改成 `"attachments.add"`、`"attachments.release"`，打到 `AttachmentRequests.prototype`。
  - `model-setup`：桩的键 `"tasks.selectModel"`，打到 `TaskRequests.prototype`。
  - `task-run-host` 不用改；Run 的端口 `media: Pick<MediaRequests, "thumbnail">`。
- 路径：`attachment-removal`、`task-model-selection` 从 `features/composer/` 加载。
- 源码断言：`frontend-boundaries` 的四条和 `new-task-model-selection:274-279` 改读新文件（§10.3）。
- 边界测试：R10 的 `App.tsx` 上限 21 → 18 → 13 → 12。PR 13 的 R10 样例在提交 2 临时改成旧的平铺名（那时 App 又有 `client.tasks`），提交 6 改回 `client.tasks.compact`；提交 6 加一个样例：真实的 App.tsx 在上限下不报，加回 `client.attachments`、`client.media`、`client.tasks`、`client.workspaces`、`client.onFileDrop` 任一个就报 R10。
- 新测试 8 个：`composer-host` 5 个（提交 1 的 4 个、提交 7 的 1 个），`composer-submission` 2 个（提交 8），`frontend-boundaries` 1 个。没有删测试。
- 钉住 main 的 7 个都在 main 的前端上跑过（把 `frontend/src` 临时换成 `a28469d6` 的，测试里的请求名换回 main 的）：7/7。

**变异核对**：每处只跑相关的套件，每个进程堆上限 2 GB、每个测试限时 60 秒，一处一处跑。
- 搬动的代码和 slot 21 处，第一轮拦住 14 处：模型选择被拒不读视图、不占 `task:<id>`、丢失的说法；目录刷新被拒当成接受、不再一次一个；放回草稿不放；停止那一行、审批菜单、模型设置提示、Skill 读取失败四个 slot 丢掉；反馈不能关；原生拖放不到输入框；「使用 Skill」不打开草稿、不查目录；起步卡片不放提示词。
- 没拦住的，补了用例的 3 处（提交 8），补完重跑都失败：
  - 设置页开着时网页拖放照样加附件：「App takes files dropped on the window only while the workbench shows the Composer…」。
  - 草稿图片的查看器 slot 丢掉：同一个用例。
  - 中枢不裁剪草稿：「App releases a Task draft's attachments once the Task leaves the list」。
- 拦不住的 4 处：
  - 交接写回模型失败时照样改模型：要整页搭一个交接、再让草稿存储写失败，归 PR 15 搬交接时钉住（§10.19.4 PR 15 的测试清单本来就有交接）。
  - 附件批次号到 2⁶⁴ 的检查：测试走不到，main 上也没有用例。
  - 「使用 Skill」不查目录里这个 Skill 是否启用：Skill 页对没启用的 Skill 不给「使用」按钮，走不到这里。
  - 起步卡片放提示词时不看交接：交接显示时起步卡片自己就停下（`contextBlocked`），走不到这里。
- R10（提交 6）：上限改回 13，新样例和真实源码树的检查都失败。

**检查**（HEAD 为本节所在提交）：
- `tsc` 和两个边界套件：提交 2–9 各自跑过，都通过。每次跑测试前都确认过机器上没有别的 Zig 或测试在跑，批量运行都设了每进程堆上限。
- 提交 1：`composer-host` 在 main 的 App 上 4/4。
- 提交 2：定向批次 762 个（整页套件、输入框和附件相关套件、边界套件），只有 PR 13 的 R10 样例失败，同一个提交里改好；`frontend-boundaries` 21/21。
- 提交 3：两个改路径的测试和边界套件 130/130。
- 提交 4：边界套件 95/95；8 个整页套件加输入框、附件、Host 原语、收件箱的套件共 30 个文件，1,127 个，1,125 通过、2 跳过、0 失败。
- 提交 6：同样的批次扩到 41 个文件，1,276 个，1,274 通过、2 跳过、0 失败。
- 提交 7–9：`composer-host` 5/5；`composer-submission` 的两个新用例；`skill-import-interaction` 20/20。
- `npm run check`（wire 检查、`tsc --noEmit`、SDK 检查）、`npm run format:check`：通过。SDK 检查生成的 `.zig-cache`、`zig-pkg/` 用完已删，删前确认过里面没有 junction。
- 完整 `npm run test:node`（提交 9 的代码）：2,243 个，2,233 通过、10 跳过、0 失败，用时 98 秒。
- `git diff --stat a28469d6..HEAD`：没有 CSS、`i18n/`、`contracts/`（含 `__fixtures__/`）、`build.zig`、Zig 文件的改动。

**留给 PR 15 的**：
- 上面 20 项过渡输入，以及 `useComposerDrafts` 的三项。
- 交接写回模型失败的用例（见「变异核对」）。
- `TaskConversation` 的本地记录和「重新编辑」（§10.20）。

### 10.22 功能迁移 15 实施记录：提交、停止和收件箱交接（12-15，基于 main `2b69d1b2`）

> 按 §10.19 的第 15 步做。§10.19 的行号以 `6db69462` 为准，下面只写搬到哪里。

**提交**（每个提交单独通过 `tsc` 和边界测试；测试批次见「检查」）：
1. `test(renderer): pin what a handoff does when its record cannot take the new model`：§10.21 留下的那条。交接的草稿换模型时先写交接记录，写失败就不换模型，并提示「草稿没存上」。原来没有用例经过它。1 个用例，在 main 的前端上通过。
2. `refactor(renderer): move the submission's requests into services/requests`：D13。`metawork.tasks.create`、`.sendInput`、`.stop` 和 `metawork.tasks.handoff` 的三个请求（`handoffSessions`、`reconcileHandoff`、`changeHandoff`）从 `client.ts` 搬进 `TaskRequests`，分别是 `client.tasks.create`、`.sendInput`、`.stop` 和交接的三个原名。收件箱的端口从 `Pick<BridgeClient, …>` 改成 `{ tasks: Pick<TaskRequests, …> }`。App、`InboxHandoff` 和 7 个测试只改调用名，`client.ts` 去掉随之没用的导入。R10：12 → 9（去掉 4 个名字，`client.tasks` 回到 App）。PR 13、14 的 R10 样例暂时改成旧的平铺名。
3. `refactor(renderer): move the stop feedback to features/composer and the handoff records to stores`：`git mv app/task-stop-feedback.ts` → `features/composer/`（更正 §3.3）；`git mv features/inbox/handoff-drafts.ts` → `stores/handoff-drafts.ts`。
4. `refactor(renderer): move the submission, the stop and the inbox handoff out of App`：两个新 hook，见「结构」；PR 14 的过渡输入全部删掉。规则原样搬。R10：9 → 6，PR 13、14 的样例改回 `client.tasks.*`。
5. `test(renderer): show R10 keeps the submission's requests out of App, and make R7 and R10 final`：R10 的违规样例；R7、R10 的注释、报错文字和 `project-structure.md` 改成最终形态（§10.19.6）。
6. `test(renderer): pin what the mutation check found untested in the submission and the handoff`：变异核对发现没有用例经过的 7 处，6 个用例，都在 main 的前端上通过（见「变异核对」）。
7. 本节、§3.3、§9 的 R7 和 R10、§10.1 第 15 行。

App.tsx 2,882 → 1,597（−1,285，方案估 −1,050）：全在提交 4；提交 2 只改调用名，行数不变。合入 main（Office PR 1）后是 1,610：Run 下方补充卡片那段多组合了 Office 卡片（+13）。

**结构**：

| 位置 | 归属 | 内容 |
|---|---|---|
| `features/composer/hooks/submission.ts` | composer | `useSubmissionSessions()`：按 `代次:scope` 存的提交会话、新任务草稿 scope 的实例号、`release`。`useComposerSubmission(input)`：本地记录和它的对账、`send`（原 `submitRun` 建会话之后的部分）、停止 `cancelRun`、停止反馈和每个 Task 的停止锁存、待转交的草稿和保留集合、显示用的记录、视图范围的 `receipts`、「重新编辑」；中枢的几步（`startGeneration`、`securityInvalidated`、`acceptSnapshot`、`retainedTaskIds`、`snapshotListed`、`takeDraftFor`）；三个 effect（建好的 Task 列出来后打开、记录变了重新对账、打开建好的 Task 时退掉会话）和停止反馈观察快照的 effect |
| `features/composer/hooks/handoff.ts` | composer | `useHandoffDraft(input)`：新任务草稿显示哪个交接、它的提示、在途、记录列表、锁。`useComposerHandoff(input)`：写记录、核对别名、显示（Composer 的一半）、起草、带来源建 Task（原 `submitRun` 的交接分支，`create`）、断线后核对、建好后转交草稿、换模型时写回记录、离开、引文开关 |
| `features/composer/hooks/drafts.ts` | composer | 多持有 `useHandoffDraft` 和 `useSubmissionSessions`：交接决定显示哪份草稿（它有自己的槽位和目录），会话的实例号决定 scope，所以由它持有 |
| `features/composer/hooks/composer.ts` | composer | 调提交引擎和交接；`submitRun`（准入、引文、引用文件的检查，然后交给交接的 `create` 和引擎的 `send`）；`prepareNewTaskDraft`；中枢的 `acceptListed`（裁剪草稿，再交给引擎） |
| `features/composer/TaskComposer.tsx` | composer | 停止那一行、交接的来源头和状态行，原来由 App 经 slot 给，现在自己渲染，JSX 原样 |
| `features/composer/task-stop-feedback.ts`、`stores/handoff-drafts.ts` | composer、stores | 提交 3 的 `git mv` |
| App | 组合 | 中枢在原位置调引擎的几步；视图范围读 `receipts`；`InboxHandoffProvider` 的四个事件接到交接；`showHandoffDraft` 按原顺序调导航、交接、`inboxPage.closeTask()`、`dispatch`；把引擎的记录映射成 `LocalSubmissionMessage` 交给 Run；头部诊断读引擎的停止反馈 |

- App 给 composer 的新输入只有别的功能的：Run 的 `readingAnchor`（tasks 的 `localReadingAnchor`）、`retainHistory`；导航的 `selectTaskWhenListed`、`taskPending`、`showPage("workbench")`。`useComposer` 是在 App 自己的渲染里调的，导航在它下面，所以和 `slash.newTask` 一样经输入、在事件时调用。
- App 里还剩 6 个 `client.` 成员：`available`、`onTaskOpen`、`onShortcut`、`registerNotificationText`、`openExternalLink`、`files`，都是外壳的（§10.19.6）。

**过渡输入**：PR 14 留下的 20 项和 `useComposerDrafts` 的 3 项全部删掉（`useComposer` 的 `submission`、`handoff`，`TaskComposer` 的 `submit`、`stop`、`handoff`，`useComposerDrafts` 的 `newTaskDraftId`、`pendingWorkspace`、`submissionInstance`）。`useComposerAttachments` 的 `submissions` 留着，但它是 composer 内部的接线，由引擎给。

**代次语义差异**：没有。
- 提交会话、`cancelRun`、交接里的 `current()` 和对账的代次判断都原样搬，不套 `useHostCommand`（§10.19.3「提交、停止和改写的代次」）。§10.19.4 本来就预计没有 D9。

核对过的结构变化，都不改用户看到的行为：
1. **中枢**：
   - `onSnapshot`：引擎的 `acceptSnapshot`（记录的投影和回执、对账）、Run 的 `acceptSnapshot`、composer 的 `acceptListed`（裁剪草稿，再放开列出的 Task 的保留、退掉选不中的 Task 的会话），顺序和原来一样。Run 那一步夹在中间，保留两次调用。
   - `onGeneration`：原来的 `resetFeedbackContext` 依次是停止反馈、`taskList.startGeneration()`、会话、记录标成未知、停止锁存、反馈 store。现在引擎的四步合成 `startGeneration()`，排在 `taskList.startGeneration()` 之前。`taskList.startGeneration()` 只改任务列表自己的状态（归档报错、归档提示、改名、删除对话框），和这几步互不读写。
   - 转交草稿仍是 `navigation.openListedTask(next, composerState.submission.takeDraftFor)`，在 `dispatch` 之后；`pendingTaskDraftSource` 随引擎搬进 composer，没改成 store 的监听（§10.16：store 的监听在 `accept` 时执行，那时 reducer 还没拿到新快照，新建的 Task 会被拒掉）。
   - 中枢的 effect 只在 `hostConnection`、`approvals.startGeneration`、`pruneDrafts` 变时重订阅，和原来一样；它拿到的引擎函数只用 ref 和 setter。
2. **effect 的先后**：
   - 停止反馈观察快照的 effect 原来排在 App 最前面，现在在 `useComposer` 里，排到任务列表、Run、任务面板、草稿的 effect 之后。它只写停止反馈，和那些 effect 互不读写。
   - 「建好的 Task 列出来后打开」原来就在 `useComposer` 之前，现在是 `useComposer` 里引擎的第二个 effect，仍在输入框自己的 effect 之前。
   - 「记录变了重新对账」「打开建好的 Task 时退掉会话」原来排在中枢和视图范围的 effect 之后，现在在它们之前。逐个看过：对账只读 `snapshotStore` 和记录、发自己的 `fetchSnapshot`，视图范围的 effect 只调 `setScope`，两个请求互不依赖；退掉会话只改会话表，中枢和视图范围都不读它。
   - 附件的几个 effect 只碰附件、错误提示和原生拖放，不碰记录和会话。
3. **`showHandoffDraft`**：原来依次是 `forgetPendingTask`、清待转交草稿、`inboxPage.closeTask()`、交接的四个 setter、`dispatch`、`showPage`。现在交接的 `show` 一次做完清待转交草稿和四个 setter，`inboxPage.closeTask()` 排到它们之后。`closeTask` 只是收件箱自己的 `setTask(null)`；都在同一个事件里，同一批渲染。
4. **起草**：`start` 照旧在 `try` 里调显示，显示出错仍落到「草稿没存上」。
5. **`submitRun` 分三段**：交接分支（`create`）和建会话之后（`send`）各成一个 async 函数，`submitRun` 依次 `await`。各段同步执行的部分不变，只在段与段之间多几个微任务；这中间能插进来的只有别的微任务，Host 的答复和 React 的渲染都是宏任务，插不进来。交接三条用例（fresh、lost、not-created）照样通过。
6. **「打开建好的 Task 时退掉会话」的依赖**：原来是 `[activeTaskId, draftOpen]`，条件 `!activeTaskId || draftOpen`；现在是 `[activeTaskId, newTaskDraftActive]`，条件 `!activeTaskId || newTaskDraftActive`。`activeTaskId` 有值时两者相同；为空时都直接返回。
7. **视图范围的 `receipts`**：原来在 effect 里由记录现算，依赖是记录本身；现在是引擎里按记录 `useMemo` 的数组，记录变它才变，effect 重跑的时机一样。
8. **`handoffInput`**：App 和 `composer.ts` 各有一份，现在只留 `hooks/handoff.ts` 那一份。

**和方案的差异**：

| 项 | §10.19 | 实际 | 原因 |
|---|---|---|---|
| App.tsx 减少 | −1,050 | −1,285 | 交接的来源头、状态行和停止那一行在 PR 14 还是 App 的 slot（约 120 行），这一步随 `TaskComposer` 一起走了；§10.19 的估算按 6db69462 的行段算，没算 PR 14 留下的过渡接线 |
| `submitRun` | 除交接分支外进 `submission.ts`，交接分支进 `handoff.ts` | 准入、引文、引用文件的检查留在 `composer.ts` 的 `submitRun`；交接分支是 `handoff.ts` 的 `create`；建会话之后是 `submission.ts` 的 `send` | 前一段读的全是输入框的状态（准入、附件忙闲、引用检查、Skill 目录），放进引擎就要把它们都传进去；后两段各归其主 |
| `prepareNewTaskDraft` | `submission.ts` | `composer.ts` | 它清交接、清草稿字段、按会话移草稿、记待转交草稿，跨了输入框、交接和引擎三处，放在组装它们的 `useComposer` 里，引擎只给 `keepDraftFor` |
| 交接的选中状态、提交会话 | `handoff.ts`、`submission.ts` | 定义在这两个文件，由 `useComposerDrafts` 持有 | 交接决定显示哪份草稿和它的目录，会话的实例号决定 scope；`useComposerDrafts` 在 Skill 目录之前调用，要先知道这两样 |
| Run → 输入框的接口 | `history`、`retainHistory`、`compact`、`retrySessionClose` | 多一项 `readingAnchor` | 本地消息在 Run 里的位置（锚点）是发送那一刻按 Run 的阅读顺序算的，算法在 tasks（`localReadingAnchor`，用到 Run 输出的切分）。输入框不能导入 tasks（R3），由 App 传入，先例是 PR 14 的 `conversationFileReferable` |
| 中枢转交草稿 | `navigation.openListedTask(next, composer.takeDraftFor)` | `navigation.openListedTask(next, composerState.submission.takeDraftFor)` | 只是名字 |
| 要改的测试 | `composer-submission`、`task-stop-feedback`（路径）、`inbox` | 另有 `bridge-client`、`model-setup`、`skill-import-interaction`、`task-archive-visibility`、`task-panel`；§10.19.4 列的 `host-drafts`、`attachment-removal` 照跑，不用改 | 它们打桩或调用了搬走的请求 |

**测试改动**（§10.2 允许的两类）。描述用户可见行为的断言一行没改。
- 调用名（D13，提交 2）：
  - `composer-submission`：桩的键 `"tasks.create"`、`"tasks.stop"`、`"tasks.sendInput"`、`"tasks.handoffSessions"`、`"tasks.reconcileHandoff"`，打到 `TaskRequests.prototype`；两处 `TaskRequests.prototype.create.mock.calls`。
  - `bridge-client`：`client.tasks.create`、`client.tasks.sendInput`。
  - `inbox`：收件箱端口的假对象包一层 `tasks`。
  - `model-setup`：桩的键 `"tasks.create"`、`"tasks.sendInput"`。
  - `skill-import-interaction`：加载 `TaskRequests`，在它上面打桩 `create`。
  - `task-archive-visibility`：`TaskRequests.prototype` 的 `create`、`sendInput`、`stop`。
  - `task-panel`：`TaskRequests.prototype` 的 `stop`（5 处）；「不重放输入」那条的循环把 `create` 打到 `TaskRequests.prototype`。
- 路径（提交 3）：`task-stop-feedback`、`inbox` 改从新位置加载；`frontend-boundaries` 交接旧键规则的违规样例路径改成 `stores/handoff-drafts.ts`。
- 边界测试：R10 的 `App.tsx` 上限 12 → 9 → 6。PR 13、14 的 R10 样例在提交 2 临时改成旧的平铺名（那时 App 又有 `client.tasks`），提交 4 改回；提交 5 加一个样例：真实的 App.tsx 在上限下不报，加回 `client.tasks.create`、`client.tasks.stop`、`client.fetchSnapshot`、`client.readInboxTask` 任一个就报 R10。R7、R10 的注释和报错文字、`project-structure.md` 改成最终形态。
- §10.3 没有标给本 PR 的源码断言；跑过的源码断言（`frontend-boundaries`、`new-task-model-selection`）都照样成立。
- 新测试 8 个：`composer-submission` 6 个（提交 1 的 1 个、提交 6 的 5 个），`composer-host` 1 个（提交 6），`frontend-boundaries` 1 个（提交 5）。没有删测试。
- 提交 6 把收件箱交接的测试 helper 拆成几个（打开收件箱卡片、起草、让交接记录写不进去），提交 1 那条只换成调 helper，断言不变；`composer-host` 的桥在命令到达时唤醒等待（`sent`），新用例的等待只看布尔值，不在 `waitFor` 里对元素做 `assert`。
- 钉住 main 的 7 个（提交 1 的 1 个、提交 6 的 6 个）都在 main 的前端上跑过：把 `frontend/src` 临时换成 `2b69d1b2` 的，测试里的请求名换回 main 的，7/7。

**变异核对**：每处只跑相关的套件，每个进程堆上限 2 GB、每个测试限时 60 秒，一处一处跑。
- 搬动和改接线的地方 36 处：中枢的几步、App 给输入框的接线、三个 hook 的 effect 和续体、`TaskComposer` 的停止那一行和交接两行。第一轮只跑最相关的套件（`composer-submission`、`task-panel` 等），拦住 19 处：
  - 中枢：不移除已投影的记录、不裁剪草稿和会话、不转交草稿；
  - 视图范围不带回执；Run 不知道正在请求停止；「重新编辑」不放回；
  - 交接：显示时不进输入框、收件箱的 Task 不关、建好后不转交草稿、换模型写回失败照样改、状态行和「检查」按钮和引文开关不工作、发送时不带来源、草稿没有自己的槽位；
  - 停止：停止那一行丢掉、停止反馈不观察快照、停止按钮只看 Task 自己的操作；
  - 打开建好的 Task 时不退掉会话。
- 没拦住的 17 处换 9 个整页套件再跑一遍（`task-list-host`、`composer-host`、`navigation-host`、`task-run-host`、`task-archive-visibility`、`approvals-host`、`task-panel-host`、`model-setup`、`inbox`），又拦住 2 处：换代时不重置提交的状态（`task-list-host`「a stop left unanswered by an older generation does not hold the Task's stop in a new one」）、停止按钮不看每个 Task 的锁存（`composer-host` 停止那一条）。
- 补了用例的 7 处（提交 6），补完重跑都失败：失败停止的诊断不进头部、安全代次失效时不清停止诊断、收件箱核对别名不生效、交接草稿里照样显示起步卡片、打开 Task 时不离开交接、收件箱页不显示交接的提示、本地消息不按 Run 的阅读顺序放。
- 拦不住的 8 处：
  - `prepareNewTaskDraft` 不记待转交草稿、「建好的 Task 列出来后打开」那个 effect 不选中它：两者和发送时 `onCreated` 的同样两步互为备份，去掉一处，另一处照样做。
  - 记录变了重新对账的 effect：每个快照到达时中枢也对账，每次发送结束后又会读一次视图；只有记录变成未知之后 Host 再没有发快照才看得出。
  - 建好 Task 后清新任务草稿的审批模式和模型：回到新任务草稿时 `prepareNewTaskDraft` 也清这两项；只有不经它回到新任务草稿（建好的 Task 被删掉、App 自己打开新任务草稿）时才看得出，main 上也没有用例。
  - 对账找到记录后让 Run 保留历史：只有记录落在当前历史页之外的 Run 上才看得出，要整页翻历史，main 上也没有用例。
  - 交接待建时用记录里的目录：同一页里它总等于草稿自己选的目录（待建时目录选择锁住），只有重启后从 Host 读回记录才可能不同。
  - 交接建好后保留新 Task 的草稿：中枢裁剪的只是内存里的缓存，草稿本身 Host 留着，Task 打开时读回来；保留只对只在内存里的东西有用（超过 Host 上限的草稿、草稿里的附件）。提交 6 的「a lost handoff creation the Host made moves its draft to the Task, even when the Task is listed later」走的就是这条路，但区分不出。
  - 显示交接时清待转交草稿：同一个处理函数里导航先 `forgetPendingTask`，等着打开的 Task 不会再打开，旧的待转交草稿也就不会被取用。
- R10（提交 5）：上限改回 9，新样例、PR 13 和 PR 14 的样例、真实源码树的检查都失败。

**检查**（HEAD 为本节所在提交）：
- `tsc` 和两个边界套件：提交 2–6 各自跑过，都通过。每次跑测试前都确认过机器上没有别的 Zig 或测试在跑（其间等过其他会话的完整 native、Windows 打包和 lifecycle 测试结束），批量运行都设了每进程堆上限。
- 提交 1：用例在 main 的前端上 1/1。
- 提交 6：`composer-submission`、`composer-host` 整个文件 112/112；钉住 main 的 7 个在 `2b69d1b2` 的前端上 7/7。
- 完整 `npm run test:node`：提交 5 的代码 2,245 个，2,235 通过、10 跳过、0 失败，用时 172 秒；提交 6 的代码 2,251 个，2,241 通过、10 跳过、0 失败，用时 113 秒。
- `npm run check`（wire 检查、`tsc --noEmit`、SDK 检查）、`npm run format:check`：通过。第一次 SDK 检查生成的 `.zig-cache`、`zig-pkg/` 用完删了，删前确认过里面没有 junction；12-15 起照新规矩，`.zig-cache` 留到分支推送之后再删。
- `git diff --stat 2b69d1b2..ac35ebe3`（合入 main 之前）和 `git diff --stat 40eb2ed7..HEAD`（之后）：都没有 CSS、`i18n/`、`contracts/`（含 `__fixtures__/`）、`build.zig`、Zig 文件、`CHANGELOG.md` 的改动。
- **合入 main**（12-15 主会话定）：`40eb2ed7`（Office PR 1 #581、#584）merge 进来，合并提交 `1d4e752c`，没有冲突，不 rebase。#581 在前端加的东西逐个核对过，都在该在的层，不用搬：
  - `features/office/`：卡片和 `hooks.ts`，Host 访问在 hook 里（R7）；
  - `services/requests/office.ts`：`client.office`（D13 的写法）；
  - `stores/store.ts`：reducer 复用 `officeComponent` 和 `taskPage.officeRequest`；
  - App：只在 Run 下方补充卡片那段 `useMemo` 里多组合一张卡片，这段按 §10.19.5 归 app；没有新的 `client.` 成员，R10 仍是 6，R7 不变。
  - Office 卡片的禁用读 `TaskContent` 的 `requestingStop`（`!synchronized || requestingStop`），这个值现在来自提交引擎，值不变。
- 合并后：渲染整个 App 的套件加 `task-panel`、`inbox` 和 Office 的两个套件，21 个文件 780/780，用时 137 秒；完整 `npm run test:node` 2,267 个，2,257 通过、10 跳过、0 失败，用时 125 秒（开跑时另有会话在跑 Zig，`test:node` 不在 native 锁的约束里）；`npm run check`、`npm run format:check` 通过；`tsc` 和两个边界套件 97/97。
- 推送前再合入 `785a8554`（#587，Product PR 5），没有冲突：它在前端只改 MCP 页面、合同和 i18n，不碰 App、`services/`、composer、inbox、stores。合完跑了 `mcp-page`、`mcp-host`（70/70）、`tsc`、`npm run format:check`，都通过（主会话定只跑这三样）。

**留给后面的**：
- 任务对话一簇（13–15）搬完。App.tsx 剩下外壳、设置、插件页、收件箱页、头部的组合和快照接纳中枢、视图范围。
- 中枢里还直接碰输入框的两处（`inputHistoryReader.clear()`、换代时取消在途的附件添加）是 PR 14 就留在 App 的，本 PR 没动。

## 11. 长期文档要改的地方（问题 9）

- **`docs/project-structure.md` §2 Renderer**：
  - 表格：`app-state/` 那行换成 `stores/`；第 51 行 `frontend/src/bridge/` 那行换成 `frontend/src/services/`，职责写成「Host/SDK 通道：`window.zero` 的唯一适配、按 Host 命名空间的请求、连接、快照传输；只放通道相关代码」；新增 `contracts/`、`services/react/`、`components/`（根，共享产品组件）、`styles/` 四行，`contracts/` 那行注明 `__fixtures__/` 放线上样本；第 29 行 Zig 的 `src/bridge/` 不动；`app/` 的边界改为「组合、provider、跨功能协调；不调 Host 命令」；`features/` 补上「Host 命令和按需读取的编排在 `hooks`」。
  - 第 59 行那段：补上 features 不得导入 `app/`；只有 `features/*/hooks` 拿 client；store 的写入口只给 app。
  - 仿照 Native 的 §3，新增一段「Renderer 依赖方向」文本块，和 §3.1 的图一致。
  - 落地方式：PR A 先写方向和规则，PR B 改目录名，PR C、D 补 `services/react` 和 `stores` 的边界。
- **`docs/transition-compatibility.md`**：只改第 150、165 行里的两个前端路径：`frontend/src/bridge/commands.ts` → `frontend/src/contracts/commands.ts`，`frontend/src/bridge/client.ts` → `frontend/src/services/client.ts`（PR B）。其余不动：按 §3.3 的建议，`host-settings`、`host-drafts` 和两份 legacy 导入都留在 `app/`，路径和守卫名不变。
- **`docs/validation.md`**：不动。第 172 行引用的测试文件名不变。
- **`docs/architecture.md` §3.1、`docs/renderer-bridge-contract.md`**：不动。它们说的 Bridge 是架构边界，不是前端目录，这个词保留。复核过 `docs/`（不含 `docs/plans/`）：指前端目录的路径只有上面两份文档里的 3 行，其余的 `bridge` 都指架构边界或 Zig 一侧，没有文档引用 fixture 路径。Renderer「可以缓存 canonical projection，但不是 owner」的表述和本方案一致；连接、代次语义的合同不变，本方案只是换了实现的位置。
- 本文落地后删除。规则的事实源是 `frontend-boundaries.test.mjs` 的层表加上 `project-structure.md`。

## 12. 不做的事

- **不引入 TanStack Query**（12-12 按 §15 的对照改写）。
  - 主读路径是 Host 推送修订号、Renderer 按范围拉整份快照，这条管线（`AppConnection`）必须保留。TanStack 能接手的只有十来种按需读取和命令。
  - 原来写的「会和快照形成两个事实源」不准确：核对了 Skill 目录、收件箱、设置三种读取，没有一份数据同时存在两处（§15.3 第 10 条）。真正的问题在新鲜度：这些读取何时过期由快照里的版本号决定，TanStack 的缓存和新鲜度机制大多要关掉（`gcTime: 0`、`staleTime: Infinity`、不重试、`networkMode: "always"`、不按焦点重取）。
  - 我们需要它做的部分——代次、安全失效立刻清空、等已提交视图、释放 Host 订阅、命令栏反馈——它都不提供，仍要自写。它的惯用写法默认绕开代次检查，还得加规则禁止直接用。
  - 按 11 条标准，共享层 B 比 A 少约 60 行，功能层更多，总量不省；另加约 25 kB gzip 和一个运行时依赖。
  - 所以只借用它的语义和命名，写成 `useHostRead`、`useHostCommand`、`useHostCommandPending`（§5.3、§5.4）。重新评估的触发条件见 §15.6。
- **不引入路由库**：没有 URL，页面和覆盖层的焦点语义是我们自定义的。`NavigationActions` 只是一个很薄的「路由」。核对过返回栈、通知深链、按页拆分代码、恢复当前页，今天都没有它能满足而 `NavigationActions` 满足不了的需要（§15.5）。
- **不引入 zustand**：没有它能满足而自写 `useSyncExternalStore` store 满足不了的需要（§15.4）。理由不是体积，它只有 491 B gzip。真正的原因是：它的 store 把 `setState` 暴露给所有导入方，和「只有 app 写」相冲突；包一层只读外观之后，剩下的就是那几十行。它的 devtools 依赖浏览器扩展，在我们的 WebView 里用不上。
- **不按功能拆 i18n 目录**，不拆 `decode-contracts.ts`（PR B 后在 `contracts/`，9.2k 行，它是一份合同的解码，owner 是一个），不动 `components/ui`、`components/ai`。
- 不顺手修迁移中看到的问题，见 §13。

## 13. 看到但不在本方案范围的问题（实施时别顺手改）

- `App.tsx` 里有三个算出来却没用到的值：`metaskProvider`（2167）、`currentTaskStatus`（5422）；`taskInformationTrigger`（676）只传给了 `triggerRef`，没有在别处读。搬到对应功能时，由那个 PR 判断是删掉还是接上。PR 5 核对过：`metaskProvider` 在输入框的模型 props 那一段（main `b24125ea` 的 2005），PR 5 没搬到，留给 PR 15。PR 10 删掉了 `taskInformationTrigger`（从 `1d7fcb91` 加进来就没人读过）；`currentTaskStatus` 是当前 Task 头部的状态文字，不属于任务列表，留给任务内容（PR 14），见 §10.17。
- MCP、定时任务、Skill 的命令结果没有按代次过滤（§5.2）。见待决 D9。定时任务已在 PR 1 改为丢弃（§10.8），MCP 已在 PR 2 改为丢弃（§10.9），Skill 已在 PR 3 改为丢弃（§10.10）。
- `settledValue` 遇到过期结果时返回一个永不结束的 Promise（PR 1、PR 2 的约定）。两个页面都把忙闲清理放在 `finally` 里（定时任务页的 `setBusy(false)`，MCP 页 8 处，安装卡片也有），过期时这些 `finally` 都不执行，不出错全靠「按代次 key 整页重挂」把旧组件卸掉（12-13 评审方提醒，核实属实）。12-13 用户定改为用具名错误拒绝，放在 PR 3 的第一个提交。**已处理**，见 §10.10。
- MCP 页面在会话不可用时禁用它的操作，但配置没有生效的横幅里的「Retry connection」和等待授权时的「Cancel」不看 `disabled`（PR 2 时发现）。PR 2 之后这两处在不可用时不再发出命令，点了显示失败（§10.9 差异 3）；按钮要不要在不可用时禁用，是页面的规则，PR 2 没改。
- `ScheduledTasksPage` 用 `instanceof BridgeCommandTimeoutError` 判断超时，所以要从 `bridge/client.ts` 值导入这个类。PR 1 里把错误类型移到单独的模块，让功能里 `hooks` 以外的文件不再值导入 `client.ts`。PR 1 已做：`services/command-timeout.ts`（§10.8）。
- 定时任务的「立即运行」不会打开它刚建的 Task（PR 1 时发现，main 上就是这样，PR 1 没改）。页面在 await 之后调用的 `onOpenTask` 是点击那次渲染的闭包，「快照里有没有这个 Task」用的是点击前的快照，刚建的 Task 不在里面，直接返回。证据见 §10.8「看到但没改的」。12-12 用户定：改为自动打开，PR 1 合并后单独做，要求见 §10.8「迁移之后要做的」。12-13 已做，见同一处。
- 任务里的「Retry model refresh」按钮（`modelInputBlocker === "models_catalog_failed"`）只看会话是否可用，不看 `models.configuration`：另一个配置命令在途时点它，刷新不会发出，命令栏却显示目录刷新失败；输入框里同样的「重试」在途时是禁用的（PR 5 时发现，main 上就是这样，PR 5 照原样保留，见 §10.12）。按钮要不要在途时禁用，是这个页面的规则。
- 改模型的多步编辑（改地址、换 API Key、替换模型）中途换代时，后面的步骤仍在新连接上读视图、发命令，靠 Host 的修订号 CAS 保证不改错；`useHostCommand` 只丢最终结果（PR 5 时发现，main 上就是这样，见 §10.12）。要不要在换代时停下后面的步骤，是编辑的业务规则。
- `frontend-boundaries`「timed-out mutations resync from Host state without automatic replay」里读 App 的那条正则 `/instanceof BridgeCommandTimeoutError[\s\S]*await refreshSnapshot\(\)/` 跨整个文件匹配：文件里只要有一处超时判断，后面随便哪里有一处刷新就通过，`reconcileCommandTimeout` 不再刷新也拦不住（PR 4 时发现，main 上就是这样）。它守的是任务命令的超时处理，建议在搬任务命令的 PR（10）里改成行为测试。PR 4 没改。**已处理**：PR 10 删掉这条正则，换成 `task-list-host` 的删除、恢复超时用例和 `task-archive-visibility` 已有的超时用例，见 §10.17。
- 全局指令的读和存不按连接代次过滤：换代后才回来的读取结果或保存结果照样显示（编辑器自己的序号只在重读和卸载时加一）；client 在 `HostProvider` 的生命期里不变，重连后编辑器也不重读。保存靠修订号 CAS，不会写错文件（PR 6 时发现，main 上就是这样）。**已处理**：PR 6 的提交 6 改走 `useHostRead` / `useHostCommand`，五条 D9 差异见 §10.13。
- 自动工作目录的三个命令（选目录、恢复默认、重试）不走 `useHostCommand`，换代后才回来的结果不丢：只要那时快照里根目录的代次和发出时相同，失败照样显示「命令失败」（PR 6 时发现，main 上就是这样）。建议 PR 8 把 `metawork.workspaces` 搬进 `services/requests/` 时一起改，按 D9 列出并配测试。**已处理**：PR 8 的提交 4 改走 `useHostCommand`，这一行的「进行中」「失败」也按连接代次算，两条 D9 差异见 §10.15。
- 测试里传了设置页从来不收的 props：`account-panel` 的 `permissionProfiles`、`onSetDefaultPermissionProfile`，`composer-controls` 的 `onRefresh` 和 `initialSection: "permissions"`（没有这一节，页面什么都不显示）。都是已删功能留下的，不影响结果（PR 6 时发现，没动）。
- 权限请求的回答（`respondUi`）不按连接代次过滤，回答的状态（`useUiResponseStates`：阶段和锁）换代也不清：换代后才回来的结果照样改面板的阶段，例如旧连接上的发送失败在新代次里显示「失败」、可以再答；旧连接上被接受的回答在新代次里仍显示「等快照」、仍锁着，直到快照里请求消失（PR 7 时发现，main 上就是这样）。PR 7 照原样搬，没有走 `useHostCommand`：过期结果不再改状态的话，阶段会停在「发送中」、面板一直锁着。按 D9 改要同时定「旧代次里已被接受的回答，换代后能不能再答一次」，属于审批的 UI 响应规则，交给审批机制的后续步骤（§10.14）。**已处理**：审批第 3 步 PR B 定为以 Host 为准，回答改走 `useHostCommand`，换代时清掉回答的状态，请求还在就能再答；两条 D9 差异见 §10.14「回答的代次（审批第 3 步）」。
- 选目录（新任务草稿的「打开本地文件夹」）和移除项目：Host 已经接受之后（目录已登记、移除已生效），如果读不到已提交视图，界面说这次失败了（「未能打开工作区，请重新选择。」「未能移除项目，请重试。」）；加项目、置顶在同样情况下不算失败（读视图的错误归连接报告）。两种写法的规则不一致（PR 8 时发现，main 上就是这样），PR 8 照原样保留，见 §10.15。要不要统一，是这两个视图的规则。
- ~~加项目在途时（`workspace.choose`），任务列表的「添加项目」按钮不禁用，点了什么也不发；输入框的目录选择器在途时是禁用的（PR 8 时发现，main 上就是这样）。~~ **已解决**：12-14 用户定「点了什么也不做的控件要显示成不可用」，PR 10 的提交 12 让它在 `workspace.choose` 在途时禁用，见 §10.17「有意改变的行为」。
- 置顶项目失败的原因（Host 的理由、超时的错误文字）写进反馈时没有带安全代次，反馈 store 不保留诊断，哪里都看不到（PR 8 时发现，main 上就是这样）。PR 8 保持不保留，见 §10.15。
- 设置页开着时再按一次原生「打开设置」快捷键，之后关掉设置页，焦点丢到 body，回不到打开设置页之前的地方（PR 9 时发现，main 上就是这样，用不提交的探针复现过）。原因：App 订阅原生快捷键的 effect 只在会话可用和改名状态变化时重订，回调里的 `openSettings` 是那时渲染的闭包，读到的 `settingsOpen` 还是 false，于是把焦点恢复的目标换成了设置页里正聚焦的元素。PR 9 照原样保留（`settingsShortcut` 的依赖和原来一样），见 §10.16。要不要改，是设置页快捷键的规则。
- App 里还有渲染期间写的东西，和 #543 是同一类：`feedbackWriter.setContext`（反馈 store 记「人在看哪里」，每次渲染写）、`attachmentAudience`、`composerDraftRef`、`composerDraftScopeRef`、`localSubmissionsRef`、`taskDraftActionContext` 等（PR 9 时清点，main 上就是这样）。PR 9 只改了导航的两处（`navigationPlace` 和提供给功能的实现）。其余归反馈 store 和输入框（PR 12–15）；反馈的「在看哪里」里页面和设置两项现在可以直接读导航 store。
- ~~任务菜单的改名、归档、删除在这个 Task 占着 `task:<id>` 时不禁用（PR 10 时发现，main 上就是这样）。~~ **已解决**：同一条用户决定，PR 10 的提交 13 让它们（连同快速归档）在这个 Task 占着 `task:<id>` 时禁用，见 §10.17「有意改变的行为」。
- ~~会话不可用时，review 里的「Add to outputs」仍可点：PR 11 把登记成果改走 `useHostCommand` 以后，点了显示失败、不发出；main 上会发出。~~ **已定、已解决**：12-14 用户定「点了不会有任何效果的控件要显示为不可用」也适用于它，PR 11 的提交 10 让它在会话不可用时禁用、恢复后立即可用，见 §10.18「有意改变的行为」。
- `tsc --noUnusedLocals` 查到的没用的 import：App 的 `Message`、`ShellStatus`、`RendererBridgeContractError`、`WorkspaceView`，`TaskContent.tsx` 的 `formatInteger`（PR 10 时查，main 上就是这样，都不属于任务列表，PR 10 没动）。

## 14. 决定（12-12 用户已批准）

| # | 决定 | 建议 | 理由 |
|---|---|---|---|
| D1 | 采用 §3 的分层：`app → features → stores / services → contracts`，components、i18n、platform、styles 是旁支；功能之间不互相导入；编排在功能的 `hooks`；快照从 store 读，只有 app 能写 | 采用（12-12 按桌面项目复核，不变；通信层的名字随 D6 改为 `services`） | 桌面项目：8 个都只让一层碰原始通道；Cherry 用 lint 强制四层（组合 → 领域 → 共享 → 原语），和这里一致。多数桌面项目按技术类型分目录，我们仍按功能分，理由来自自己的根因：没有功能拥有自己的命令，所以全落进 App。Bulletproof、FSD 降为次要依据（§2.5） |
| D2 | client 走 Context（`HostProvider`），不用模块单例 | Context（12-12 复核，不变，但写明和多数不同） | 桌面项目 6/8 用模块单例或全局对象，Jan 放 store，只有 Spacedrive 用 Context。我们不同的理由来自自己的需要：<br>• `BridgeClient` 的状态绑在一次连接上（`attachmentConnection`、视图缓存、预览池、请求序号），换代要换新的；<br>• 8 个整页测试在同一进程里多次渲染 App，用单例就得另写一条重置路径；<br>• 会话状态（代次、就绪、安全代次）本来就要触发渲染，总得有 provider。<br>架构最像我们的 Spacedrive（核心在独立进程，前端经代理连接，有重连）也是在 `App.tsx:99` 建实例、用 `SpacedriveProvider` 提供。原始入口 `window.zero` 和 Electron、Tauri 一样是全局的，Context 只管它上面带状态的那层 |
| D3 | 代次判断分三层：线级留在通信层（`services/`）；界面续体统一交给 `useHostCommand`；CAS 参数留在功能 | 采用 | 现在四种手写写法已经走样，也有路径漏掉了过滤；合同要求「旧结果不影响新连接」 |
| D4 | 共享进行中登记的 key 清单：`account`、`account.cancel`、`models.configuration`、`workspace.choose`、`task:<id>`；连接状态走 `useHostSession`；其余归功能 | 采用 | 这五类确实被别的功能读到，清单之外默认局部。形态照 TanStack 的 `useIsMutating` |
| D5 | `app-state/` 改名为 `stores/`，单独成一层，位于 features 之下、和 `services/` 并列，只依赖 `contracts/`；在 PR B 做机械改名 | 改（12-12 复核，不变） | 桌面项目里有单一推送 store 的 3 个，都把它放在通信层之外的独立目录（clash-verge-rev `store/`、GitHub Desktop `lib/stores/`、Signal `ts/state/`），并且限定写入方。候选结构没有 store 层；我们需要它，因为快照接纳有 13 步跨功能的顺序依赖，放进通信层就得让通信层认识功能（§2.4）。`app-` 前缀和依赖规则相冲突 |
| D6 | 合同从 `bridge/` 拆到顶层 `contracts/`，fixture 一起搬到 `contracts/__fixtures__/`；剩下的通信层从 `bridge/` 改名为 `services/`，只放 Host/SDK 通道相关代码（§3.1、R11）；三件放在同一个机械改名 PR（PR B），之后前端不再有 `bridge/` 目录；新增 `services/react/`、`services/requests/` | **改**（12-12 三次：先改为拆出合同；再由用户定，通信层改名为 `services/`；最后用户定 fixture 也搬）；已批准 | 拆合同：任何层都能导入合同，只有 `services/react` 碰运行时代码，边界能按目录写；Cherry、候选结构都这样分。改名：Zig 的 `src/bridge/` 才是桥本身，前端这层只是桥一端的客户端；合同拆开后两边对齐靠合同，不靠目录同名；不用 Electron 的 `ipc`；`host/` 和 `useHost*` 重名；`services/` 在 Tauri 项目里最常见（clash-verge-rev、Jan）。fixture 是合同样本，和合同放在一起，前端不留只装样本的 `bridge/` 目录。实测合计约 130 处 import、131 处脚本路径、`build.zig` 21 行、2 份文档、3 行 Zig 注释，都是前缀替换。`bridge` 一词只留给 Zig 一侧和这条架构边界（含类名 `BridgeClient`） |
| D7 | 不引入 TanStack Query、zustand、路由库。store 自己用 `useSyncExternalStore` 写；按需读取和命令用自写原语 `useHostRead`、`useHostCommand`，语义和命名照 TanStack。「版本号 → 重读」的映射集中在一处（采纳候选结构的 `nativeEvents` 思路） | 不引入（§15 对照、§2.4 候选结构复核后不变） | **桌面项目 5/8 用了数据请求库**（TanStack Query 3 个、SWR 2 个），但全部改了默认值、包了一层：Insomnia 推送客户端的配置和 §15 的 B 一样。没有一个项目有安全代次，Insomnia 登出时整页重载，我们的合同不允许这样。候选结构的「hooks + queryKeys + 事件转缓存刷新」在我们这里只有两种接法：把快照也放进缓存，就成了两个事实源；只放按需读取，就是 §15 的 B，结论不变。zustand、路由库没有具体需要（§15.4、§15.5）。重新评估的条件见 §15.6 |
| D8 | 设置页改为 app 层的组合页，各 section 归各自的功能 | 采用（PR 6；12-12 复核，不变） | 它现在装着 4 个功能的内容，模型的 UI 还放在 `features/settings` 里。桌面项目里设置也都是组合层的页面：Jan 是 `routes/settings/*`，Cherry 在 `pages/`，Spacedrive 是 `Settings/`，GitHub Desktop 是 `ui/preferences/` |
| D9 | 迁移时显露的代次语义差异（MCP、定时任务、Skill 的结果不按代次过滤），是随功能 PR 一起改成丢弃，还是先保持原样 | 随 PR 改，并在正文里逐条列出、配测试 | 合同已经规定了；单独开 PR 的话，同一段代码要改两次 |
| D10 | 防止 App.tsx 再长大的方式：结构规则 R7，加迁移期的 `client.` 棘轮 R10 | 采用；不设行数上限，也不加 props 数上限 | 直接针对根因；行数门槛拦不住换个地方再长大，`AGENTS.md` 也不以行数为理由 |
| D11 | 任务对话这一簇（输入框、提交、Run、收件箱交接）在动手前先单独出一份形状提议（PR 12） | 采用 | 这里耦合最深：`ComposerFooter` 有 70 个 props，提交引擎被两边共用，交接要经过 4 个功能。先定 owner 再搬 |
| D12 | 迁移顺序按 §10.1，在审批第 2 步合并后开工，一个功能一个 PR | 采用 | 基础 PR 在前（清点显示每个功能组都依赖连接和反馈），然后由叶子到中心 |
| D13 | 类型化请求放在 `services/requests/<domain>.ts`，按 Host 命名空间（`commands.ts` 的 `metawork.<ns>`）拆开 `client.ts` 的 140 个方法，随各功能 PR 逐个搬；功能里只放编排，目录叫 `hooks` | 采用（12-12 新增） | 8/8 桌面项目把类型化请求放在通信层，候选结构也是 `ipc/<domain>.ts`。拆分的 owner 是 Host 命名空间，和合同文档的章节一一对应，不是行数。原方案「命令归功能的 `api/`」名不副实（里面本来就是编排）。任务面板的请求在 `metawork.files`、`metawork.outputs` 两个命名空间，不在 `metawork.tasks`；PR 11 把这两个命名空间整个搬进 `services/requests/files.ts`、`outputs.ts`（§10.18） |
| D14 | 不套 `shared/` 外层目录；`components/`、`i18n/`、`platform/`、`styles/` 留在顶层，作为旁支 | 不套（12-12 新增） | 8 个项目都没这样做；要改约 370 处 import，边界规则按目录写，套不套都一样 |

## 15. D7 对照：自写原语（A）还是引入 TanStack Query（B）

> 12-12 补。用户要先看两种做法的对照，再决定要不要引入 TanStack Query 等库。顺序是：15.1 先定判断标准，15.2 写两份样本，15.3 逐条对照，最后给推荐。
> TanStack 的行为以 v5 官方文档为准（tanstack.com/query/latest，12-12 读：useQuery、useMutation、useIsMutating、useMutationState、QueryClient、QueryCache、MutationCache 的参考页，以及 mutations、invalidations-from-mutations、query-invalidation、query-cancellation、network-mode、important-defaults、testing、placeholder-query-data 几篇指南）。文档没写的行为都标「待测」。
> 本节没有安装任何依赖，也没有改 `src/`。

### 15.1 判断标准

| # | 标准 | 怎样算做到 |
|---|---|---|
| 1 | 换代后丢弃旧结果 | 旧连接上发出的读取和命令，结果不进入任何界面状态，也不弹提示；新代次开始时，进行中标记是空的。「会漏」指有一种正常写法能绕开这个检查 |
| 2 | 安全代次失效立刻清空正文 | 收到当前 generation 的新安全代次后，旧 Host 正文当帧不再显示，也不留在缓存里；迟到的旧代次结果不能再装回去（`renderer-bridge-contract.md:39`） |
| 3 | 命令之后等已提交视图 | 命令成功时按条件、失败时按需要，等下一份已提交快照装好，再结束「进行中」并给出结果；等待期间换代，按第 1 条处理（今天的 `refreshCommittedView`） |
| 4 | 共享进行中登记 | D4 的 5 个 key，发起方以外的功能能按 key 观察；换代时清零；key 是封闭清单 |
| 5 | 命令栏反馈 begin/settle | 成对：每条结束路径（成功、失败、超时、换代）都会 settle，或由中枢清掉；安全代次变了就不显示诊断（`App.tsx:963-965`） |
| 6 | 取消、卸载、重复点击 | 卸载后结果不改界面，但共享部分（登记、反馈、刷新）照常收尾；重复点击和今天一样，丢弃第二次；同一范围的重复触发合并处理。Host 命令不能中途中止，Native SDK 的 invoke 没有中止，只有显式的取消命令 |
| 7 | 可测性 | 在现有设施里能写单元测试和整页测试，不加新设施。现有设施是 node:test、jsdom、Vite SSR、@testing-library/react，加上假的 `window.zero` |
| 8 | 自维护的共享代码量 | `services/react` 等共享层里我们自己写、自己测的行数（估计） |
| 9 | 依赖成本 | 打包体积、升级风险、供应链面，以及和「主包只有几 MB」的关系 |
| 10 | 同一份数据存两处 | 同一个 Host 事实，是否同时存在快照和读取缓存里 |
| 11 | 版本驱动的重读和 Host 侧订阅 | Host 在快照里公布读取版本（如 `composerSkillVersion`），版本变了要重读，但正在显示的数据不清掉；离开范围时释放 Host 侧订阅，即 `readSkillScope(…, null)`（合同 :590） |

第 10、11 条是说明之外加的：第 10 条是说明里点名要核对的，第 11 条是 Skill 样本本身的需要。

### 15.2 对照样本

#### 今天的行为（两种做法都要保持）

**Skill 目录**：`features/skills/useSkillScope.ts`，137 行，App 在 2037-2056 调用两次。
- 受众是 `(范围, generation, securityEpoch)`。渲染时只显示受众相同的结果（:126），换代或安全代次一变，旧结果当帧就不显示。
- 同一受众同一时刻最多一次读取。读取期间又被触发，就在这次结束后再读一次（:89 起的 `dirty` 循环）。
- 触发重读的有三种：受众变化；Host 版本 `scopeVersion` 变化，这时正在显示的目录不清掉；用户重试。
- 离开范围、换代或卸载时，用上一次读取的安全代次发 `readSkillScope(…, null)`，释放 Host 侧订阅（:72-80）。安全代次变化不释放，因为合同规定同一范围继续读会更新订阅的代次。
- 不可读是正常结果，不算错误。只有真正的失败才映射成提示，提示里不显示 Host 错误名。

**`skillDetail`** 更简单。`SkillContent` 挂载时读一次（`SkillsPage.tsx:126-145`），不带代次，也不带安全代次。换代后会不会继续显示旧正文，取决于 SkillsPage 会不会重挂，**未实测**。A、B 迁移时都会把它接进同一套代次机制，下面不单独写。

**MCP 重命名**：
- 页面从快照读 `desiredGeneration`，作为 CAS 参数（§5.1 第 3 类）。
- `serverActionsLocked` 挡住重复点击（`McpPage.tsx:698`）。`mutateServer` 设本地 `serverActionPending`，在 `finally` 里清掉，不看代次（:1213-1231）。
- App 的 `commitMcpMutation`（4833-4846）：结果带 `desiredGeneration` 且不是 `unchanged` 时，等已提交视图；抛错时先刷新一次再抛。**不比较代次**（D9）。
- MCP 不用命令栏反馈，页内提示由 `mutationNotice` 给出。

#### A：方案的合同（`useHostCommand` + 局部状态 + 共享登记）

> 两边样本都按今天 `client.ts` 的方法名写（如 `client.renameMcpServer`）。D13 落地后会变成 `client.mcp.rename`，路径从 `api/` 改为 `hooks.ts`，不影响对照结论。

为了写成认真的版本，对正文补了四处，都已改到对应位置：
- `HostSession` 加上 `securityEpoch`（§4.2）；
- `useHostCommand` 返回本实例的 `pending`，按代次记账（§5.3）；
- 命令栏反馈改为 `run` 的可选参数，由 hook 负责 begin/settle 成对（§5.3）；
- 按需读取用共享原语 `useHostRead`（§5.4）。

```ts
// features/skills/hooks.ts（A）
type SkillScopeHost = Pick<BridgeClient, "readSkillScope">;
export function useSkillScope(reader: SkillReader, active: boolean, workspace?: WorkspaceView) {
  const client: SkillScopeHost = useHostClient();
  const version = useSnapshot((s) =>
    reader === "composer" ? s.capabilities.composerSkillVersion : s.capabilities.managementSkillVersion);
  const target = useMemo(
    () => skillReadTarget(active, workspace?.id, workspace?.epoch),   // 今天 :52-60 的那段
    [active, workspace?.id, workspace?.epoch]);
  const read = useHostRead({
    key: target && skillTargetKey(target),
    version,
    read: (fence) => client.readSkillScope(fence.generation, fence.securityEpoch, reader, target!), // key 非 null 时 target 非 null
    release: (fence) => void client.readSkillScope(fence.generation, fence.securityEpoch, reader, null).catch(() => {}),
  });
  return {
    view: read.data,
    error: read.failure && skillReadErrorMessageId(read.failure.error),
    retry: read.retry,
    catalog: read.data?.catalog ?? (target && read.pending ? loadingCatalog : unavailableCatalog),
  };
}
```

```ts
// features/mcp/hooks.ts（A），即 §4.3
const refreshWhenChanged = (r: McpMutationResult) => r.desiredGeneration !== null && r.outcome !== "unchanged";
export function useMcpServerActions() {
  const client: McpHost = useHostClient();
  const command = useHostCommand({ exclusive: true, refresh: refreshWhenChanged, refreshOnError: true });
  return {
    pending: command.pending,
    rename: (expected: string, serverId: string, name: string) =>
      command.run(() => client.renameMcpServer(expected, serverId, name)),
    // 其余 16 个，每个一行
  };
}

// features/mcp/McpPage.tsx（A）
const actions = useMcpServerActions();
const serverActionsLocked = mutationLocked || actions.pending;
async function mutateServer(
  call: (expected: string) => Promise<HostCommandOutcome<McpMutationResult>>,
  successNotice?: McpMutationSuccessNotice,
) {
  const expected = management.desiredGeneration;
  if (!expected || serverActionsLocked) return;
  setNotice(null);
  const outcome = await call(expected);
  if (outcome.kind === "settled") mutationNotice(outcome.value, successNotice);
  else if (outcome.kind === "failed") setNotice({ tone: "attention", text: t("mcp.mutation.failed") });
  // stale、busy、unavailable：不碰界面；pending 由 useHostCommand 按代次清
}
// 改名表单：void mutateServer((expected) => actions.rename(expected, selected.id, renameDraft.trim()));
```

#### B：TanStack Query v5 的惯用写法

代次和安全失效接进 QueryClient 的方式：
- 每个 Host 读取的 `queryKey` 最后一项是 fence `{ generation, securityEpoch }`。
- 换代或安全代次变化时，provider 在今天的回调里同步 `removeQueries`。
- 命令由一层薄包装 `useHostMutation` 负责代次检查和等已提交视图。功能里照惯用写法 `mutate(variables, { onSuccess, onError })`。

```ts
// services/react/host-query.ts（B，共享）
export function createHostQueryClient() {
  return new QueryClient({
    defaultOptions: {
      queries: {
        networkMode: "always",       // 默认 online：系统报离线时查询会暂停（network-mode 指南）。Host 调用不走网络
        retry: false,                // 默认客户端重试 3 次；Host 的拒绝不能自动重发
        refetchOnWindowFocus: false, // 默认 true；新鲜度由 Host 版本决定，不由窗口焦点决定
        staleTime: Infinity,         // 默认 0；只在 key 变、版本变、用户重试时重读
        gcTime: 0,                   // 默认 5 分钟；没人观察就丢，因为 Host 订阅已释放，缓存不能再当真
      },                             // refetchOnReconnect 在 networkMode always 下默认就是 false（文档）
      mutations: { networkMode: "always" },  // mutation 默认不重试（文档），只改网络模式
    },
  });
}
export type HostFence = { generation: string; securityEpoch: string };
export const hostKey = <const P extends readonly unknown[]>(fence: HostFence, ...parts: P) => [...parts, fence] as const;
export const notCurrent = (fence: HostFence) => (query: Query) => {
  const last = query.queryKey.at(-1) as Partial<HostFence> | undefined;
  return last?.generation !== fence.generation || last?.securityEpoch !== fence.securityEpoch;
};
// app/provider.tsx：今天的 onGeneration、onSecurityInvalidated 回调里各加一行
queryClient.removeQueries({ predicate: notCurrent(currentFence) });

// services/react/host-mutation.ts（B，共享）
export function useHostMutation<V, T>(options: {
  mutationKey?: HostMutationKey;           // D4 的封闭清单，加上功能自己的前缀如 ["mcp", …]
  mutationFn: (variables: V) => Promise<T>;
  refresh?: boolean | ((result: T) => boolean);
  refreshOnError?: boolean;
}) {
  const session = useHostSessionRef();     // await 之后读最新值
  const { generation } = useHostSession();
  const mutation = useMutation({
    mutationKey: options.mutationKey,
    meta: { generation },                  // 登记按代次过滤用
    mutationFn: async (variables: V) => {
      const started = session.current.generation;
      try {
        const result = await options.mutationFn(variables);
        if (wants(options.refresh, result)) await session.current.refresh().catch(() => {});
        throwIfStale(started);             // 代次变了就抛 StaleHostResult
        return result;
      } catch (error) {
        if (error instanceof StaleHostResult) throw error;
        if (options.refreshOnError) await session.current.refresh().catch(() => {});
        throwIfStale(started);
        throw error;
      }
    },
  });
  // 换代时清掉本实例的 isPending。reset 之后，旧调用的逐次回调还会不会触发，文档没写：待测
  useEffect(() => mutation.reset(), [generation]);
  return {
    ...mutation,
    // 逐次回调再包一层代次检查：在 reset 生效之前到达的旧结果也要挡住，StaleHostResult 不交给功能
    mutate: (variables: V, callbacks?: MutateOptions<T, Error, V>) =>
      session.current.unavailable ? undefined : mutation.mutate(variables, fenced(callbacks, generation)),
  };
}
export function useHostPending(key: HostMutationKey) {
  const { generation } = useHostSession();
  return useIsMutating({ mutationKey: key, predicate: (m) => m.meta?.generation === generation }) > 0;
}
```

```ts
// features/skills/hooks.ts（B）
const skillScopeKey = (reader: SkillReader) => ["skills", "scope", reader] as const;
export function useSkillScope(reader: SkillReader, active: boolean, workspace?: WorkspaceView) {
  const client: SkillScopeHost = useHostClient();
  const queryClient = useQueryClient();
  const fence = useHostFence();
  const version = useSnapshot(/* 同 A */);
  const target = useMemo(/* 同 A */);
  const readEpoch = useRef(fence.securityEpoch);
  const query = useQuery({
    queryKey: hostKey(fence, ...skillScopeKey(reader), target),
    queryFn: () => {
      readEpoch.current = fence.securityEpoch;
      return client.readSkillScope(fence.generation, fence.securityEpoch, reader, target!);
    },
    enabled: target !== null,
  });
  // Host 版本变了：重读，保留当前数据。版本不能直接放进 key，原因见 15.3 第 11 条
  const seen = useRef(version);
  useEffect(() => {
    if (seen.current === version) return;
    seen.current = version;
    void queryClient.invalidateQueries({ queryKey: skillScopeKey(reader) });  // cancelRefetch 默认 true
  }, [queryClient, reader, version]);
  // 释放 Host 侧订阅：TanStack 没有对应概念，照今天的写法
  useEffect(() => {
    if (!target) return;
    return () => void client.readSkillScope(fence.generation, readEpoch.current, reader, null).catch(() => {});
  }, [client, fence.generation, reader, target]);
  return {
    view: query.data ?? null,
    error: query.error && skillReadErrorMessageId(query.error),
    retry: () => void query.refetch(),
    catalog: query.data?.catalog ?? (target && query.isPending ? loadingCatalog : unavailableCatalog),
  };
}
```

```ts
// features/mcp/hooks.ts（B）：惯用写法是一个命令一个 hook
export const mcpServerKey = ["mcp", "server"] as const;
export function useRenameMcpServer() {
  const client: McpHost = useHostClient();
  return useHostMutation({
    mutationKey: mcpServerKey,
    mutationFn: (v: { expected: string; serverId: string; name: string }) =>
      client.renameMcpServer(v.expected, v.serverId, v.name),
    refresh: refreshWhenChanged,
    refreshOnError: true,
  });
}
// 其余 16 个同样各一个 hook

// features/mcp/McpPage.tsx（B）
const rename = useRenameMcpServer();
const serverActionsLocked = mutationLocked || useHostPending(mcpServerKey);
// 改名表单：
rename.mutate(
  { expected, serverId: selected.id, name: renameDraft.trim() },
  {
    onSuccess: (result) => mutationNotice(result, successNotice),
    onError: () => setNotice({ tone: "attention", text: t("mcp.mutation.failed") }),
  },
);
```

### 15.3 逐条对照

| # | A 怎么做 | B 怎么做 | 结果 |
|---|---|---|---|
| 1 换代丢弃 | 读取：`useHostRead` 渲染时按受众过滤。命令：`run` 在 await 和刷新之后比较代次，返回 `stale`；`pending` 按代次记账。功能代码里不写比较 | 读取：key 末项是 fence，换代时 provider 同步 `removeQueries`。命令：`useHostMutation` 在 mutationFn 里比较代次，`reset()` 清掉本实例的 `isPending`，逐次回调再包一层检查。登记用 `meta.generation` 过滤 | **两边都能做到，都要靠「必须走共享原语」这条规则。** A 的绕开写法是在 `hooks` 里直接 `await client.x.y()`，不经 `useHostCommand`。B 的绕开写法正是文档里的惯用写法：直接 `useQuery({ queryKey: ["skills", id] })`，key 里没有 fence；直接 `useMutation`，hook 级的 `onSuccess` 对每次调用都触发（文档），旧代次的结果也照样处理。所以 B 也要加一条边界规则：功能不得直接用 `useQuery`/`useMutation`，只能用 `services/react` 的包装 |
| 2 安全代次清空正文 | 受众里有 securityEpoch，旧结果当帧不显示，下一次 effect 清掉；迟到的结果因为受众不符被丢弃 | key 里有 fence，当帧切到新 key，状态是 pending、没有数据；`onSecurityInvalidated` 里同步 `removeQueries` 清掉缓存 | 两边都能做到。**B 依赖两处文档没写的行为**：一是查询被 remove 之后，它在途的请求返回时会不会再写回缓存；二是正挂着的观察者，在它的查询被删掉以后怎么表现。两处都**待测**。`cancelQueries` 只有在 queryFn 用了 `signal` 时才真正取消（文档），而 Host 调用不能中止 |
| 3 等已提交视图 | `refresh`、`refreshOnError` 选项，在原代次里等 `session.refresh()` | 快照不是 TanStack 的查询，`invalidateQueries` 管不到它。所以要在 mutationFn 里等 `session.refresh()`；也可以在 `onSuccess` 里返回这个 promise，文档说明 mutation 会一直 pending 到它完成。写的是和 A 同一段逻辑 | 一样。TanStack 的「mutation 之后 invalidate」只对按需读取有用，而这些读取何时过期，今天已经由快照里的版本号驱动（第 11 条）。已核对的 Skill、收件箱、设置都是这样，设置是命令回复直接带回新值。所以这个惯用法在我们这里几乎用不上 |
| 4 共享登记 | `useHostCommandPending(key)`；按代次记账；key 是 `services/react` 里的封闭 union。约 45 行 | `useIsMutating({ mutationKey, predicate })` 是文档 API，任何组件都能用；按 `meta.generation` 过滤，就能做到换代清零；封闭清单用 TS 类型表达。约 20 行 | 两边都能做到，**B 现成，少写约 25 行**。旧调用会一直留在 MutationCache 里，直到 Host 回复或超时，但不影响计数 |
| 5 命令栏反馈 | `run` 的 `feedback` 参数：调用前 begin，拿到结果后 settle；`stale` 不 settle；`failed.securityEpochChanged` 时不带诊断。约 30 行 | `MutationCache` 的全局 `onMutate`/`onSettled` 读 `mutation.meta.feedback`，全局回调返回的 promise 会被等待（文档）。meta 的类型要另外声明；stale 靠 `StaleHostResult` 识别。约 35 行 | 一样。两边都让反馈不受组件卸载影响：B 用全局回调，A 靠 hook 内部的 promise，卸载后照样跑完 |
| 6 取消、卸载、重复点击 | 卸载：`run` 照样跑完共享部分，局部 setState 在卸载后不起作用。读取在卸载时直接丢弃结果，并释放订阅。重复点击：`exclusive` 返回 `busy`，或者页面读 `pending`。重复触发：合并成一次重读，同一时刻最多一次在途 | 卸载：文档写明，逐次回调在卸载后不触发，hook 级回调照常触发。读取默认不取消，结果照样进缓存（文档）；在 `gcTime: 0` 下这份结果什么时候被删，**待测**。重复点击：看 `isPending` 或 `useHostPending`。v5 的 `scope: { id }` 是**排队**，不是丢弃（文档），和今天的行为不同，所以不用。重复触发：`invalidateQueries` 默认 `cancelRefetch: true`，先「取消」再发新的；但 Host 调用不能中止，所以 Host 上会同时有两次读取，以后发的那次为准。改成 `cancelRefetch: false` 的话，已有读取在跑时就不再重读，可能漏掉版本变化，所以不能用 | 两边都能保持今天的行为。B 去掉了「同一范围最多一次在途读取」，正确性不受影响；对 Host 负载有没有影响，**待测**。两边都没有中途取消：TanStack 的 mutation 也没有取消 API |
| 7 可测性 | 测试给 `HostProvider` 传一个假 client；整页测试今天已经在用假 `window.zero`。`useHostRead`、`useHostCommand` 要自己写单元测试，覆盖换代、安全代次、合并、释放、刷新，估计 250–300 行 | 每个渲染测试要包一层新的 `QueryClientProvider`；文档建议每个测试新建 client、关掉重试。8 个整页测试经 App 的 provider 自动带上，不用改。包装层要自己测，约 150 行；上面那几个「待测」的行为，还要各补一个探针测试。TanStack 的状态更新会不会让现有断言要多等一拍（`waitFor`），**待测** | 两边都能在现有设施里测。A 要测的自写代码更多；B 要多验证库在我们这些约束下的行为 |
| 8 共享代码量（估计，未写出来实测） | `useHostRead` 约 80 行，`useHostCommand`（含 pending、exclusive、refresh、反馈）约 120 行，登记约 45 行。**合计约 245 行** | QueryClient 配置约 20 行，fence key 和删除约 30 行，`useHostMutation` 约 80 行，`useHostPending` 约 20 行，反馈接入约 35 行。**合计约 185 行** | 共享层 B 少约 60 行，但功能层 B 更多。凡是带版本或订阅的读取，每个都要自己补两个 effect，约 15 行。「一个命令一个 hook」的惯用写法，每个命令约 8 行，MCP 17 个命令约 140 行；A 是每个命令 1 行。**总量上 B 不省** |
| 9 依赖成本 | 无 | `@tanstack/react-query` 5.108.7 本身 13.5 kB（min+gzip），依赖 `@tanstack/query-core` 11.7 kB，合计约 25 kB gzip、88 kB minified（bundlephobia，12-12）。这是 tree-shaking 之前的数，在我们的 Vite 构建里实际增加多少，**待测**。大版本：4.0.0 发布于 2022-07-18，5.0.0 发布于 2023-10-17（npm registry），v4→v5 是一次破坏性升级。到 12-12 没有 6.x 的任何预发布版 | 相对「主包几 MB」，这个体积很小，不构成否决理由，但照规则列出。它会多一个运行时依赖面，要钉死版本 |
| 10 同一份数据存两处 | — | — | **核对了三种读取，没有一份数据同时存在两处**：<br>• Skill 目录：快照的 management 块只有持久化健康、启用策略健康和导入操作，目录本身只在 readScope 的结果里（合同 :588-590）。<br>• 收件箱：快照有会话行和每行的 revision，消息页只在按需读取里。<br>• 设置：`describeSettings` 返回的语言、错误报告、引导标记，快照里没有。<br>其余 8 种读取没有逐个核对。所以 §12 原来「会和快照形成两个事实源」的说法不准确，已改。真正的问题在新鲜度：这些读取何时过期由快照里的版本号决定，TanStack 自己的新鲜度机制（`staleTime`、聚焦重取、重连重取、mutation 后 invalidate）要么关掉，要么改接到版本号上 |
| 11 版本重读和 Host 订阅 | `useHostRead` 的 `version`、`release` 两个选项，各 1 行 | 版本不能直接放进 key：每次版本变化查询都会回到 pending，界面会闪一下 loading。用 `placeholderData: keepPreviousData` 也不行，安全代次变化时它会把旧正文留在屏上，违反第 2 条。可行的做法有两种：一是像上面那样用 effect 调 `invalidateQueries`；二是把版本放进 key，再用 `placeholderData` 的函数形式，只在 fence 相同时保留上一份数据（函数能不能拿到上一个 query，v5 签名**待核实**）。订阅释放在 TanStack 里没有对应概念，照今天的写法写一个 effect。缓存寿命和 Host 订阅寿命对不上，只能设 `gcTime: 0` | A 里这是原语的一部分。B 要在每个读取里补写，而且等于放弃了 TanStack 的缓存 |

**B 在这 11 条之外的真实长处**，结论里要算进去：
- 并发和竞态处理经过大量用户检验；A 的约 245 行要靠我们自己的测试。今天四种手写写法已经走样（§5.2），说明手写确实容易出错。
- devtools 是一个页面内组件，不依赖浏览器扩展，在 WebView 里能用。它是否默认只打进开发构建，**待核实**。
- 用的是通行的术语和文档，新人和代理都更容易上手。
- 以后要用的功能是现成的：分页拼接（`useInfiniteQuery`）、预取、`select`。

**同类项目**（12-12 用 `gh api` 只读取得 package.json；完整的 8 个项目调研见 §2，这里只留最初的 3 个）：
- clash-verge-rev @ `0ab23e89`：swr 2.5.1、react-router 8.4、ahooks。但它在 SWR 外面包了一层自己的 `queryKey`/`queryFn` 外观（`src/services/query-client.ts`），命令入口也是自己写的 `src/services/mutate.ts`（64 行，负责按 id 串行、重新校验 key、出提示）。也就是说，读取用库，命令自写，这正是 B 在我们这里会变成的样子。
- Jan web-app @ `49a84bde`：zustand 5.0.3 和 TanStack Router 1.121，没有用 TanStack Query。
- Pot @ `594d32ed`：jotai 2.10 和 react-router-dom 6.27。**它在 2026-07 已归档**，§2 的调研没有选它。
- 这些项目的状态多半由前端自己持有、自己持久化（Jan、Pot），或者是前端去拉后端（clash-verge-rev），都没有我们这种「Host 推送带安全代次的版本号」的模型。选什么库跟着状态归谁走。我们的状态全归 Host，前端 store 只有一个写入方，所以这些库能帮上的就少。

### 15.4 zustand

今天和方案落地后，有没有哪个具体需要是 zustand 能满足、而自写的 `useSyncExternalStore` store 满足不了的：
- **selector 的相等判断**：自写的 `useSnapshot(select, equal?)` 可以带自定义相等函数。这里有一个已知的坑：getSnapshot 必须返回缓存的值，否则会无限重渲染，写的时候要有测试覆盖。zustand v5 默认用 `Object.is`，浅比较靠 `useShallow`。能力上没有差别。
- **devtools**：zustand 的 `devtools` 中间件接的是 Redux DevTools 浏览器扩展。要在我们的 WebView 里用，需要 Host 开启扩展加载；我没有找到这样的代码（**待核实**）。实际上用不上。
- **在 React 外订阅**：方案里的 `snapshotStore.get()/subscribe()` 已经提供。快照接纳中枢需要「接纳时、渲染前」的同步订阅（§7），自写 store 能直接做到。
- **只有 app 能写**：zustand 的 store 会把 `setState` 暴露给每一个导入方，和 §4.2「写入口只给 app」相冲突。为了守住这条，要再包一层只读外观，包完之后，zustand 剩下的就是那几十行 `useSyncExternalStore`。
- 体积不是问题，zustand 5.1.0 只有 491 B gzip（bundlephobia）。

桌面项目（§2.3 第 5 条）：用 zustand 的 2 个（Jan、Spacedrive）都是多个 store、哪里都能写，也都没有统一的防旧回复机制；有单一 store 并限定写入方的 3 个都没用 zustand（clash-verge-rev 用 Context 加 reducer，GitHub Desktop 自写，Signal 用 Redux）。我们要的正是后一种。

**结论：没有这样的需要。**以后如果要换 zustand 作为实现细节，也不改对外接口。

### 15.5 路由库

今天的页面状态是一个 5 选 1 的 `route`（`App.tsx:430`），加上设置覆盖层和当前任务 id。「返回」只有关闭设置这一层（`onBack={closeSettings}`）。
- **返回栈**：今天没有多级返回的需求，也没有前进/后退键的产品要求。没有。
- **从通知深链**：通知点击的来源是 Host 的 `onTaskOpen` 事件，不是 URL。路由库得先把事件转成 URL，再由 URL 转成状态，比 `NavigationActions.openTask` 多绕一步。没有。
- **按页面拆分代码**：用 `React.lazy` 就能做，不需要路由库。
- **恢复当前页**：状态在 Host，WebView 重载后从快照恢复，不靠 URL。没有。
- 体积：react-router 8.5.4 是 65.5 kB gzip，@tanstack/react-router 1.171 是 31 kB gzip，两者另有依赖（bundlephobia）。

桌面项目里 6/8 用了路由库，用的项目都有按地址区分的多页面：Insomnia 的约 170 个路由模块把组织、项目、请求 id 写在路由参数里；Cherry 每个标签页一个 MemoryRouter，各自有返回历史。没用路由的 GitHub Desktop、Signal 和我们一样，按状态选视图（§7）。

**结论：今天和方案落地后，都没有路由库能满足、而 `NavigationActions` 满足不了的具体需要。**如果以后产品要多级返回历史（比如任务之间「返回上一个」），或者要可分享、可恢复的深链 URL（如 `metawork://task/<id>`），再评估。

### 15.6 结论和推荐

逐条结果汇总：
- 第 1、2、3、5、6、10 条：两边都能做到，B 的写法不比 A 省。第 2、6 条里，B 还依赖几处文档没写明的行为。
- 第 4 条：B 现成，少写约 25 行。
- 第 11 条：A 更直接；B 要在每个读取里补写，并放弃缓存。
- 第 7 条：两边都能测，要测的东西不同。
- 第 8 条：共享层 B 少约 60 行（A 约 245，B 约 185），功能层 B 更多，总量不省。
- 第 9 条：B 多约 25 kB gzip 和一个运行时依赖，体积可以接受。

B 最大的长处是成熟度和 devtools。代价是：要改掉 6 项默认值（查询的 `networkMode`、`retry`、`refetchOnWindowFocus`、`staleTime`、`gcTime`，以及 mutation 的 `networkMode`）；要依赖两三处文档没写明的行为；惯用写法默认会漏代次，所以还得加规则禁止直接用。我们需要它做的那部分——代次、安全失效、等已提交视图、订阅释放、命令栏反馈——它都不提供，仍要自己写。

**推荐：不引入 TanStack Query，也不引入 zustand 和路由库。不做部分引入**：B 能单独带来的只有 `useIsMutating`，为约 25 行代码引入 25 kB 不值。

**附带的做法**：A 的原语照 TanStack 的语义和命名来写（key、不读时 key 为 null、pending、retry、按 key 观察进行中）。这样将来如果改用 B，改动集中在 `services/react` 内部和各功能 `hooks` 里的调用点，分层不用动。

出现下面任一情况，就重新评估引入 TanStack Query：
1. 出现需要跨挂载缓存或分页拼接的读取，比如收件箱历史改成无限加载，或者需要预取；
2. 按需读取多到 `useHostRead` 覆盖不了，功能开始各写各的；
3. 迁移期间 `useHostRead`、`useHostCommand` 出了两次以上并发类缺陷。

**待测清单**（决定 B 时才需要测；选 A 就不用测）：
- 被 remove 的查询，在途请求返回后会不会写回缓存；
- 挂着的观察者，在其查询被删以后的表现；
- `gcTime: 0` 下，卸载后才返回的结果在缓存里停留多久；
- `reset()` 之后，旧调用的逐次回调还触不触发；
- `placeholderData` 函数形式能不能拿到上一个 query；
- 在 Vite 构建里实际增加的体积；
- 现有整页测试需不需要多等一拍；
- Host 上同一范围两次并发读取对负载的影响；
- devtools 是否默认只进开发构建。
