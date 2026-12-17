# MetaWork 发布流程

## 从版本提交到正式产物

1. 更新 `app.zon` 中的产品版本及各包的版本镜像，在 `CHANGELOG.md` 写入该版本的发布说明（写法见 [CHANGELOG 写法](#changelog-写法)）。通过 PR 将 `chore: release` 提交合入 `main`。
2. 在合入的确切提交上推送 `v<major>.<minor>.<patch>` 标签。[Release workflow](../.github/workflows/release.yml) 核对标签属于 `main` 的历史、版本与 `app.zon` 一致，并从 CHANGELOG 对应版本段创建或更新 Release 草稿。
3. 草稿作业通过后，CI 从该标签为 Windows 和 macOS 的 x64、ARM64 分别运行打包脚本。Windows 验证未签名安装器，macOS 验证 ad hoc 签名的 `.app`。正式分发使用**同一标签的提交**和对应 target 的锁定 AgentCore bundle，在持有签名身份的机器上按[Windows 分发](windows-distribution.md)生成并验证签名安装器，按[macOS 分发](macos-distribution.md)签名、公证并验证 DMG。
4. 将两份 macOS DMG、两份 Windows NSIS EXE 和打包同时产出的四份更新 ZIP 上传到本版本的下载目录，逐一读回验证；再在发布机上运行 `node scripts/sign-update.mjs release <版本>` 一次签出四份 feed（见[更新包与签名 feed](#更新包与签名-feed)），最后上传。在同一发布窗口公开 GitHub Release、更新浏览器清单，并从公开的 `manifest.json` 核对四个下载地址。GitHub Release 只刊载版本说明，安装包由下载主机分发。已发布版本的修正使用新的 patch 版本和标签。

### CHANGELOG 写法

读者是使用 MetaWork 的人和团队成员。GitHub Release 的正文直接取 CHANGELOG 里对应版本的那一节。

- 按 Keep a Changelog 分组：Added、Changed、Fixed。
- 每条一句，写清改了什么、对使用者有什么影响；确实需要时补一句，一条不超过两行。同一主题的几项改动合成一条。
- 不写实现细节：时长和阈值这类数值参数、快捷键、退出码、文件路径、内部接口名和 ABI 版本号、测试和验收过程。
- 依赖升级（AgentCore、Native SDK 等）只写它带来的可见变化，没有可见变化的不写。
- 只和开发或发布有关的变化（构建工具版本、签名配置、CI）一句带过，或者不写。

例外：删除过渡代码时的升级说明按[过渡兼容](transition-compatibility.md#删除)的要求写，可以写出留在用户机器上的文件、目录、注册表项或凭据，不受上面几条限制。

参考写法是 [CHANGELOG](../CHANGELOG.md) 的 0.3.9 那一节：一条一行，只说改了什么、带来什么影响。

## 浏览器下载清单

0.3.x 的 macOS 和 Windows 客户端从 `https://metawork.metask-ai.com/manifest.json` 检查更新；之后的版本改由 SDK 应用内更新，不再读取清单，网站继续为 0.3.x 客户端发布它。生产清单在仓库外，由发布者通过 CloudBase 静态托管控制台或 `tcb` CLI 覆盖同一路径。推送标签只启动发布 workflow，清单需要单独上传。

清单的 `version` 与发布版本一致。为每个操作系统和架构填写相应产物的完整 HTTPS 地址，同时更新目录、文件名和查询参数。`release` 取版本号，`rev` 取上传日期（`yyyymmdd`）。下面是 0.2.13 的已发布格式示例。

```json
{
  "version": "0.2.13",
  "downloads": {
    "macos": {
      "arm64": "https://downloads.metask-ai.com/metawork/v0.2.13/metawork-0.2.13-macos-arm64.dmg?release=0.2.13&rev=20261116",
      "x64": "https://downloads.metask-ai.com/metawork/v0.2.13/metawork-0.2.13-macos-x64.dmg?release=0.2.13&rev=20261116"
    },
    "windows": {
      "x64": "https://downloads.metask-ai.com/metawork/v0.2.13/metawork-0.2.13-windows-x64.exe?release=0.2.13&rev=20261116",
      "arm64": "https://downloads.metask-ai.com/metawork/v0.2.13/metawork-0.2.13-windows-arm64.exe?release=0.2.13&rev=20261116"
    }
  }
}
```

继续发布上述四个下载目标。Windows x64 和 arm64 指向已验签、已读回校验的 NSIS EXE，地址位于 `https://downloads.metask-ai.com/` 下。**清单永远不带 `installers` 字段。** 0.3.5–0.3.8 的 Windows 客户端仍会读取它：带上本架构的条目，这些已发布的客户端就会以 Inno 参数静默运行签过名的 EXE，而它们信任的公钥已经停用。

## 更新包与签名 feed

应用内更新由 Native SDK 负责：客户端按 `app.zon` 的 `.updates` 读取 `https://downloads.metask-ai.com/metawork/updates/{channel}/{target}/native-update.json`，用其中信任的公钥验签后下载、校验并安装更新 ZIP。渠道只有 `stable`。feed 的地址固定，与版本无关：已安装的客户端只会请求这一个地址。

`npm run package:windows` 用同一个已签名镜像同时产出安装器和 `metawork-<版本>-windows-<x64|arm64>.zip`；`npm run package:macos` 在 Developer ID 签名、公证之后产出与 DMG 内应用逐字节相同的 `metawork-<版本>-macos-<arm64|x64>.zip`，以及 SDK 放入应用包的 `Contents/Helpers/native-update` 和 `native-update.keys`。

从第一个打开 SDK 更新的版本起，每次发版依次：

1. 把四份 ZIP 与安装包一起上传到 `https://downloads.metask-ai.com/metawork/v<版本>/`，逐一取回，核对字节数和 SHA-256。
2. 在发布机上用主钥（或[换钥](#换钥)规程指定的那把钥）一次签出四份 feed。主钥放在默认位置（见[发布更新密钥](#发布更新密钥)）时不用任何配置，每次发版在该版本标签的检出里只运行：

```bash
node scripts/sign-update.mjs release <版本>
```

命令只从 `https://downloads.metask-ai.com/metawork/v<版本>/` 的固定地址读回第 1 步上传的四份 ZIP，逐一按 `verify` 的规则核对（文件名不带 `-updatetest`，应用信任的公钥与 `app.zon` 一致），再签出并自验四份 feed，写到 `zig-out/update-feeds/v<版本>/updates/stable/<target>/native-update.json`（`--output` 可换目录，目录必须还不存在）。任何一份失败，整条命令失败，不留半套 feed。归档地址按版本和 target 推出，只用 `app.zon` 声明的渠道，不提供降级；`app.zon` 的版本必须就是 `<版本>`。私钥只由 SDK 签名器读取，命令不打印、不记录它的内容和路径。
3. **最后**把 `zig-out/update-feeds/v<版本>/updates/stable/` 下的四份 feed 按原目录名上传到 `https://downloads.metask-ai.com/metawork/updates/stable/`，再以客户端请求的地址取回 feed 和 ZIP，逐一核对：`node scripts/sign-update.mjs verify <取回的 ZIP> <target> <取回的 feed>`。
4. 保留本次四份 feed 的副本。撤回坏版本时把上一版的副本原样重新上传；已装上的用户由新的 patch 版本修复，不签降级。下载主机返回 `Cache-Control: public, max-age=300, s-maxage=600`（2026-12-15 实测），撤回或更新后的 feed 最长约 10 分钟才到达全部客户端；读回仍是旧内容时等待或在 CloudBase 刷新该路径。

CI 的 Windows 打包作业用一次性生成的密钥对本次 ZIP 运行 `node scripts/sign-update.mjs check`，确认它能通过 SDK 的签名检查；发布密钥从不进入 CI。

`release` 和 `verify` 只接受正式归档：文件名带 `-updatetest` 的拒收；另外读归档里应用信任的公钥（Windows 是 `native-install.json` 的 `update_public_keys`，macOS 是应用的 `native-update.keys`），和 `app.zon` 的公钥逐把比对，不一致也拒收。验收构建改成正式文件名，仍然签不出 feed。

### 验收构建

`npm run package:windows -- x64 --update-test-key <base64 公钥>`、`npm run package:macos -- arm64 --update-test-key <base64 公钥>` 打的是验收构建：runner 和安装包只信任这把测试钥（它不能是 `app.zon` 已信任的钥），产物名带 `-updatetest`。验收构建可以签名，但它的文件只给验收用，不上传到下载主机。测试钥由 `native update keygen --private-key <种子文件>` 生成，用完即删；验收 feed 由 `test-feed` 签，只签 `-updatetest` 归档，归档地址只能是 loopback 的 http。CI 的「Update acceptance (Windows x64)」作业就是这样准备两个版本的，见[验证规范](validation.md#应用内更新工作区与-task-历史)。

### 发布更新密钥

客户端信任 `app.zon` `.updates` 中的 `public_key`（主钥 A）和 `public_keys`（离线备用钥 B）。两把私钥都只由发布负责人在发布机上生成和保管，不进入仓库、任何检出或 worktree、构建产物、下载主机或 CI；签 feed 只在发布机上做。

`sign-update.mjs release` 按这个顺序找 A：`--private-key <路径>`（单次指定）；环境变量 `METAWORK_UPDATE_SIGNING_KEY`（值是路径，用来覆盖默认位置）；默认位置 `~/.native/update-keys/com.metask.metawork/update-A.key`。`~` 照 Native SDK 工具的做法取：先 `HOME`，再 `USERPROFILE`。`~/.native` 是 Native SDK 的用户级工具目录（SDK 自己的 Android 调试签名钥也在 `~/.native/android/debug.keystore`），按 app id 分子目录，同一台机器上别的应用不会混用。三处都没有时命令报错，并写出默认位置。默认位置不放在 `~/.metawork` 下：那里是 MetaWork 的全局指令目录，App 的 Agent 会去读。落在仓库目录里的路径（worktree 也在其中）无论从哪里给出都会被拒绝。脚本不读、不打印、不记录私钥内容，签名出错时也不写出它的路径。

**清理 Native SDK 缓存时只删 `~/.native/toolchains`（下载的工具链），不能删整个 `~/.native`：** 那样会连同 `update-keys` 下的主钥一起删掉，丢了只能按[换钥](#换钥)规程处理。

仓库已填入两把正式公钥（2026-12-16）。

首次填写（已于 2026-12-16 完成，换钥时照同样步骤生成新钥）：

1. 在发布机上分别生成两把钥，命令各打印一行 base64 公钥：

```bash
native update keygen --private-key <主钥 A 的保管路径>
native update keygen --private-key <备用钥 B 的保管路径>
```

2. 把 A 的公钥填入 `app.zon` 的 `.public_key = "…"`，把 B 的公钥填入 `.public_keys = .{"…"}`，两处都替换掉占位值，其余字段不动。
3. A 存放在发布机的默认位置 `~/.native/update-keys/com.metask.metawork/update-A.key`（或 `METAWORK_UPDATE_SIGNING_KEY` 指向的位置），并另存一份离线副本；B 只存离线副本，平时不放在发布机上。任何一把丢失都无法补回。

#### 换钥

所有版本的客户端读同一份 feed，只认自己信任的钥。规则：

- **R1** 签 feed 的钥必须被每个仍支持的版本信任。
- **R2** 仍支持的版本：90 天内发布的版本，加上最近两个公开版本。更早的版本验不过新 feed 时，界面提示并提供官网下载，用户手动安装一次。
- **R3** 任何时候都至少有一把离线备用钥被所有仍支持的版本信任。

计划内把主钥 A 换成 C：版本 Vn 信任 `{C, A, B}`，feed 仍用 A 签；Vn 满足 R2（满 90 天且之后又发了两个公开版本）后改用 C 签；之后的版本去掉 A，信任 `{C, B}`。换备用钥 B 为 D 时，先发信任 `{A, B, D}` 的版本，满足 R2 后再去掉 B。信任列表最多四把。

主钥丢失或泄露：立即发出信任 `{C, B, D}`（新主钥 C、旧备用钥 B、新备用钥 D）的版本 Vn，用 B 签它的 feed；Vn 满足 R2 后改用 C 签，再去掉 B。过渡期内旧版本只信任 B，而 B 正在使用，R3 暂不成立。泄露的限制：已安装、尚未升级的客户端仍信任 A，SDK 没有撤销名单，feed 也没有有效期；在它们升级之前，同时掌握 A 和 feed 托管位置的人可以向它们推送签名的更新，包括签名的降级。两把钥都丢失后，只能由用户从官网手动重装。

### 与生产 feed 隔离

正式版构建一启动就请求生产 feed。CI 和人工验证启动这类构建时，都先把 SDK 的 `NATIVE_SDK_UPDATES_FEED_URL` 指向 loopback：

```
NATIVE_SDK_UPDATES_FEED_URL=http://127.0.0.1:9/{channel}/{target}/native-update.json
```

9 号端口没有服务，检查很快以 `network` 失败；端到端测试时改指本机的测试 feed 服务。这个变量在正式构建里也生效，只额外放开 loopback 的 http，信任的公钥仍以 `app.zon` 为准。

- **CI：** `scripts/ci/windows-identity-retire.ps1`、`windows-migration.ps1` 和 `windows-update-acceptance.ps1` 在脚本开头设置它，子进程和启动器拉起的 App 都继承；验收脚本指向本机的测试 feed 服务。`windows-migration.ps1` 静默安装已发布的正式版再原地升级，静默安装不运行 App，所以那个版本全程不启动。`windows-identity-retire.ps1` 另在 hosts 里挡住 `downloads.metask-ai.com`（在取得 0.3.7、0.3.8 安装包之后），并要求正式版构建首次启动后的日志出现 `update.state` 的 `state=error`、`error=network`；出现 `up_to_date`、`available` 或校验类错误即失败，说明请求到达了真实的 feed。`scripts/ci-feed-isolation.test.mjs` 钉住这些。
- **Windows 实机：** 在终端里设好变量，再从同一个终端启动 `<安装目录>\metawork.exe`。
- **macOS 实机：** 经 LaunchServices 启动：`open -n --env "NATIVE_SDK_UPDATES_FEED_URL=<地址>" <App 路径>`。SDK 装好新版本后用 `open` 重新打开 App，那一次不带 `--env`，所以先在已登录用户的「终端」里 `launchctl setenv NATIVE_SDK_UPDATES_FEED_URL <地址>`，之后这个会话里打开的 App 都继承它，测完 `launchctl unsetenv`。不要从终端直接运行 `Contents/MacOS/metawork`：这时终端是责任进程，没有「App 管理」权限的终端写不进 App 包，SDK 会把用户可写的安装当成要管理员授权（见 [E-MAC-UPDATE-T2-20261216](validation.md#e-mac-update-t2-20261216)）。
- 实机上不用 hosts 封锁：下载主机同时托管 Office Python 组件，整站挡掉会让组件检查也失败。

## Office Python 组件

组件按锁定的上游输入独立维护。四个目标分别选择一份 python-build-standalone `install_only_stripped` 归档及配套 wheel，通用 wheel 共用同一对象。桌面应用直接读取仓库中的[构建锁](../build_support/office-python.lock.json)。

锁的 `version` 是锁定日期，写作 `YYYY.MM.DD`，组件对外报告这个值。组件身份由各目标输入的文件名和 SHA-256 以及该目标安装清单的摘要决定，与 `version` 无关：输入和装出的文件都不变时，改日期不会让用户重新下载；同样的输入装出不同的文件（例如组装时去掉 pip）就是另一个组件，已安装的用户要重新下载一次，不会被当成损坏。

### 版本规则

1. 起点是四个主库：python-docx、python-pptx、openpyxl、XlsxWriter，各取最新稳定版，不用预发布版。依赖集合按四个主库声明的 `requires_dist` 确定，另加 defusedxml：openpyxl 检测到它时用它加固 XML 解析。
2. Python 小版本要满足四个主库的 `requires_python`。在此前提下，选同时满足以下条件的最新一个：
   - 还处在修 bug 阶段；
   - x.0 发布已满约半年；
   - python-build-standalone 在四个目标都有 `install_only_stripped` 归档；
   - lxml 和 Pillow 在四个目标都有对应的 wheel。

   主库的 classifiers 没列出这个版本，不算不兼容的证据。
3. 实测把关：在选中的 Python 上，用四个主库把三种文件各新建、修改、重新打开一遍，pptx 要插图片，xlsx 要有公式和图表（见 [Office Python 组件验收](validation.md#office-python-组件验收)）。不通过就退回上一个 Python 小版本。
4. 只在三种情况下升级：
   - 安全公告命中当前锁定的版本，这时尽快升级；
   - 当前 Python 小版本快要进入只修安全问题的阶段；
   - 确实需要新功能。

   不跟随应用发版升级，因为每升级一次，用户都要重新下载组件。
5. 查漏洞要看 GitHub Advisory 数据库、PyPI 的 `vulnerabilities` 字段，以及 lxml、Pillow 各自仓库的安全公告；全局数据库会滞后。
6. 每次改锁文件，都在 PR 里写明日期、来源和理由。
7. 每次复盘顺带看一眼：python-docx、python-pptx、openpyxl 有没有仍在维护的替代品。

### 更新锁和站点缓存

更换 Python 或文档库时，先核对发布方提供的文件名、上游 HTTPS 地址、字节数和 SHA-256，更新锁内的输入及目标选择，并把 `version` 改成当天日期。用 `python3 -I scripts/office-component/stage_inputs.py site --refresh-inventory` 从锁定输入计算各目标安装清单的摘要和文件总大小，审阅锁的差异。安装器改了从运行时归档里留下哪些文件（`omitted`、字节码规则，两处与安装器一致）时，同样重算清单并改 `version`。Windows 上用 `py -3 -I` 代替 `python3 -I`；`site` 应是新建的空目录。

发布负责人在锁变更时执行以下命令。它从上游下载原文件，逐个校验长度和摘要，已有文件也会复核，并核对四个安装清单。成功后将 `site/python/cpython/` 中的 Python 归档按原名上传至 `https://downloads.metask-ai.com/python/cpython/`，`site/python/wheels/` 中的 wheel 按原名上传至 `https://downloads.metask-ai.com/python/wheels/`，已发布的文件保持不可变。路径不带应用或组件名，其他产品钉住同一份原文件时可以共用。地址中的文件名按 URL 规则做百分号编码，`+` 写作 `%2B`，与上游写法一致。

```sh
python3 -I scripts/office-component/stage_inputs.py site
```

应用安装组件时逐文件先读站点缓存，主源不可用或内容校验失败时读取同一文件的锁定上游地址。验证原始输入、本机组装清单和扩展导入之后原子发布代次。输入未变的应用升级直接复用已验证的代次。
