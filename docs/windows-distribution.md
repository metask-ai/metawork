# MetaWork Windows 分发

> 状态：Windows 主包、内置 Office Skill、Authenticode 与发布验证的 source of truth

`npm run package:windows` 是 Windows 安装 artifact 的正式工程入口，默认选择 x64；`npm run package:windows -- arm64` 选择 ARM64。每次调用输出所选架构的一个版本化安装器和同一安装镜像的更新 ZIP：

Windows development baseline 与平台证据见[验证规范](validation.md)；本文不定义 development bringup。

```text
zig-out/package/metawork-<version>-windows-x64.exe
zig-out/package/metawork-<version>-windows-x64.zip
zig-out/package/metawork-<version>-windows-arm64.exe
zig-out/package/metawork-<version>-windows-arm64.zip
```

安装器按当前用户安装到 `%LOCALAPPDATA%\Programs\MetaWork`，不请求管理员权限；它注册开始菜单入口和卸载程序，并提供默认不勾选的桌面快捷方式。卸载项以安装器的 `app_id`（即 `app.zon` 的 id）命名。发布者是 `app.zon` 的 `.publisher`，值为 `Hangzhou Yuan Renwu Technology Co., Ltd.`：Native SDK 把它写进卸载项的 `Publisher`，以及安装包和 `metawork.exe` 的 CompanyName。它和代码签名证书上的组织名逐字一致，用户在「应用」列表里看到的发布者才和 UAC、SmartScreen、文件属性里显示的对得上。`packaging/windows/migration.nsh` 的 `MW_PUBLISHER` 是同一个值，身份退役用它核对旧卸载程序的签名；换证书时两处一起改，打包测试钉住两者相同。注册表路径 `HKCU\Software\Metask` 是品牌名，不是发布者，不随证书变。安装后运行的是 Native SDK package 中的完整目录，不能把其中的 `metawork.exe` 单独取出分发。

交互式安装和卸载检测到 MetaWork 正在运行时，会先征求用户确认。点击“确定”后，向导请求应用正常退出，并显示等待提示。宽限期结束后，向导会强制结束安装目录中仍在运行的应用进程。正在执行的任务会停止。点击“取消”会退出向导，应用继续运行。如果自动关闭失败，可从系统托盘退出 MetaWork 后点击“重试”。静默模式（`/S`）检测到应用运行时以退出码 2 结束。替换或卸载前，SDK 先把旧版本整体移到安装目录下的 `.native-old\`；有其他程序占用其中文件、移不动时，旧版本原样保留，交互式向导列出占用的程序并提供“重试”，静默模式以退出码 4 结束。卸载时已移开但仍被占用、删不掉的文件留在 `.native-old\`，Windows 在用户下次登录时删除，卸载程序以退出码 3010 结束。

装好之后由 SDK 在应用内更新（见 [Product 架构](product-architecture.md#28-应用内更新)）：更新包解到安装目录的 `app.next\`，启动器在「重启以更新」或下次打开时换上新版。有其他程序占用安装目录里的文件、换不过去时，启动器短暂重试，仍不行就退回旧版并打开它，已下载的新版留到下次再换，界面说明没有装上。换版的是安装目录根部那个启动器，新版本启动后才用自带的替换它，所以启动器的改动从再下一次更新起生效。这条路径不运行安装器，也不运行安装钩子，「设置 → 应用」里显示的版本号保持安装时的值。不是用安装程序装的副本不能自动更新，界面提示去官网下载安装程序。

## 工具与执行

安装 NSIS 3.08 或更高版本。CI 和发布验证固定 3.13。SDK 查找 PATH、注册表和标准安装位置；可用 `METAWORK_MAKENSIS` 指定编译器绝对路径。

```powershell
winget install --id NSIS.NSIS --version 3.13 -e
npm run package:windows
npm run package:windows -- arm64
```

在配置了 ARM64 MSVC 工具链与 Windows SDK 的 x64 机器上，按以下顺序生成 ARM64 未签名安装器：

```powershell
npm ci
npm run deps:target -- aarch64-windows-msvc
npm run package:windows -- arm64 --signing none
```

## 现有 Inno 用户

以原账户打开新版安装器，向导预选旧目录。安装器查找当前用户的 Inno 卸载登记，旧版运行时也会提示确认关闭。无界面部署使用 `/S`；旧目录在其他位置时，以最后一个参数 `/D=完整目录` 指定目标。旧版运行中返回 2，其他迁移失败返回 1。改选目标时仍从原根迁移。

迁移先保护旧版 WebView2 profile，再运行 Inno 卸载程序并等待整个进程树。旧 profile 仅在新位置不存在时复制，经校验后同卷改名发布。原 `bin\metawork.exe.WebView2` 永久留作备份，升级和卸载均保留它及其父目录；只有用户确认新版本数据完整后才可自行删除。应用任务、账号和日志沿用当前账户原有位置。

只有检测到 Inno 安装才调用系统 Windows PowerShell。启动、进程检测或卸载等待失败会中止迁移。仅 Shell COM 不可用时，安装器记录原因，由 Inno 卸载器清理旧入口，并跳过快捷方式恢复。如果 Inno 卸载器也缺失，迁移会在清理旧 Host 和卸载登记前中止，保留旧快捷方式。恢复 Shell COM 或原版 Inno 卸载器后，重新运行新版安装包即可重试。安装器拒绝原因及迁移日志位于 `%LOCALAPPDATA%\<安装器的 app_id>` 的 installer.log 和 migration.log。重试所需的清理阶段、原目录、目标目录、桌面项和匹配的固定项名称存于 `HKCU\Software\Metask\MetaWork\InnoMigration`，恢复完成和 NSIS 卸载时清除。任务栏固定沿用原 lnk，Win10 开始屏幕旧磁贴可能需要重新固定。重新运行旧 Inno 安装器会写回旧卸载项、快捷方式和协议；此降级不受支持。

这项迁移的登记与删除条件见[过渡兼容](transition-compatibility.md#inno-安装迁移)。

## 0.3.x 用户（开发身份的安装）

0.3.5 起、正式版身份切换以前的 NSIS 安装包以 `com.metask.metawork.dev` 安装。从切换到正式版身份 `com.metask.metawork` 的版本起，安装器先退役这样的安装，再装进它原来的目录，只留下一个 MetaWork；切换以前的安装包不做这一步。

交互安装时，目录页预选旧安装的目录。离开欢迎页时，向导说明将先移除旧版程序、数据和设置都会保留；旧版正在运行时先征求关闭。确认后，向导运行旧版的卸载程序，核对旧卸载项和协议注册都已不在，再把旧的 WebView2 profile 和窗口状态复制到新 id 的目录（不含浏览器会自己重建的缓存，原件保留），然后照常安装，最后以新身份重建桌面快捷方式、改写任务栏上的固定项。旧卸载程序只在签名有效、证书组织名与卸载项发布者一致、正式版没有已装在别处、也没有进行中的 Inno 迁移时才运行，否则由向导按旧镜像的清单自行清理，共用的协议和开始菜单项只在仍指向旧目录时才删。卸载项登记的目录里认不出旧版的镜像时（例如目录被删或换成了别的应用），向导只删旧版的登记，不碰这个目录里的文件。在退役之后、安装之前取消，旧程序已经移除、数据还在，重新运行安装包即可。

静默部署（`/S`）在 Native SDK 的目录检查之前没有可用的钩子（缺口 G1），装进旧版所在的目录会以退出码 1 结束，旧安装原样不动。静默部署任选一种：

1. 先运行旧版的卸载程序：`"<旧目录>\uninstall.exe" /S`，再运行新版安装包。数据保留，但新版不会复制旧的 WebView2 profile 和窗口状态（界面语言等已由 Host 保存的设置不受影响），也不恢复桌面快捷方式和任务栏固定项。
2. 用 `/D=<另一个目录>` 安装，由安装器自己退役旧版，安装位置随之改变，入口都会恢复。

旧版运行中返回 2，其他退役失败返回 1，任何失败都不会在旧安装还在时继续安装。日志位于 `%LOCALAPPDATA%\com.metask.metawork` 的 installer.log 和 identity-retire.log；中途停下时，续做所需的旧目录、桌面项和固定项名称存于 `HKCU\Software\Metask\MetaWork\IdentityMigration`，完成后清除。

这项退役的登记与删除条件见[过渡兼容](transition-compatibility.md#正式版身份安装器退役旧安装)。

## 构建和升级 SDK 时的复核项

1. 构建所选架构的 ReleaseSafe Host 和 Renderer，检查 GUI subsystem、PE machine、automation isolation 和主包资源边界。SDK 生成安装镜像和单文件 NSIS 包，根启动器启动 `app\bin\metawork.exe`。
2. 复核 `windows_nsis.zig` 在 MUI2 之后、页面及语言宏之前 include 项目 hooks，安装前后钩子仍在相应阶段，初始目录与 helper 接口仍适用。CI 编译正确位置，并要求两种错误位置触发编译错误。
3. 复核 `createDesktopArtifact` 复用干净的预置 staging 并在其后枚举整个安装镜像。图标、rg 和许可证由脚本在 SDK 调用前放入既有相对路径。CI 对真实安装后的这四个文件逐字节比对源镜像，staging 另与仓库图标及锁定的目标包核对。从已发布版本原地升级的 CI 场景还依赖 SDK 的三点行为：不带 `/D` 的静默安装装进卸载项登记的目录；写入前先把原有的 `app`、`app.next`、`app.prev`（以及换版中途暂存旧备份的 `.native-switch-prev`）移到 `.native-old\` 再删掉；装好后 `app` 与整个安装镜像（不含 `install\`）逐文件一致。SDK 改变其中任何一点，这个场景都会失败。
4. 打包脚本使用 `app.zon`，以 `--installer --update-archive` 从同一安装镜像产出安装器和更新 ZIP（改名为 `metawork-<版本>-windows-<x64|arm64>.zip`，见[更新包与签名 feed](release.md#更新包与签名-feed)）。默认的 `--signing none` 向 SDK 传入 `--no-sign`。`--signing required` 使用清单中的 `installer.sign_command`，由同一 Certum EV 封装签署和验证 Host、SDK 启动器、卸载器及最终安装器。产物使用既有架构文件名，输出字节数与 SHA-256。

安装包通过 Renderer 资源携带仓库根目录的 [MetaWork MIT 许可证](../LICENSE)。

发布产物前，runtime stage 必须通过主包资源检查，不混入展开的 Office 资源树、Python、Node 或给脚本用的文档库。内置 Skill 在安装目录的 `app\resources\skills`（现在只有 `office\SKILL.md`），runtime stage 检查和 NSIS 实装检查都要求它与源目录 `src/product/skill/builtin` 的文件集合和字节一致（`scripts/office-skill-assets.mjs`）；文件缺失不阻止应用启动。整包体积不设上限，也不记录基线：打包成功日志输出最终安装器的体积与 SHA-256，不与任何历史版本比较。应用自身代码的合理增长可以接受，主包不携带解释器、给脚本用的文档库和展开资源树才是边界（界面里显示 Office 文档的组件是 Renderer 自身代码的一部分，随界面构建，不在此列），由 [`scripts/main-package-contents.mjs`](../scripts/main-package-contents.mjs) 的主包资源检查强制执行：命中即抛出，不接受任何体积数字替代，也不以单个 executable 或资源压缩量代替整包测量。已发布产物的权威体积在下载主机上，每个文件的 `content-length` 都可直接查询，仓库不维护副本。

跨平台标签、CI 打包、正式产物上传、更新 feed 与浏览器清单的发布见[发布流程](release.md)。

## 签名边界

在仓库根目录直接调用 `native package --target windows --installer` 时，省略 `--no-sign` 就会执行 `app.zon` 中的签名命令。

普通 x64 或 ARM64 package 调用生成不读取签名身份的本地未签名安装器。正式签名构建必须显式要求 signing，并通过环境传入当前证书的精确 SHA-1 thumbprint；两个架构共用同一套 Authenticode、WebView2 原厂签名验证和 SDK SignTool 流程：

```powershell
$env:METAWORK_WINDOWS_SIGNING_CERTIFICATE_SHA1 = "<40 位证书指纹>"
npm run package:windows -- --signing required
npm run package:windows -- arm64 --signing required
```

签名入口只发现当前 Windows SDK 中版本最高的 x64 `signtool.exe`，不搜索 `PATH`，也不读取供应商附带的旧工具目录。非标准 SDK 位置可通过 `METAWORK_WINDOWS_SIGNTOOL` 显式指定绝对路径；RFC 3161 服务默认使用 `http://time.certum.pl`，需要切换供应商时通过 `METAWORK_WINDOWS_TIMESTAMP_URL` 显式替换。证书 thumbprint 和工具路径不是私钥；PIN、token、PFX 密码及云签名 credential 不得进入仓库、命令参数、日志或持久配置。

signed path 使用 `/sha1` 在默认的当前用户个人证书库中精确选择由 SimplySign CSP 暴露的证书，固定 `/fd SHA256 /tr <URL> /td SHA256`。WebView2Loader.dll 保留 Microsoft 原厂签名并用 Authenticode policy 验证。上游 rg 按锁定 bundle 原字节交付。SDK 的 sign_command 以及 NSIS 的 finalize 和 uninstfinalize 负责自有二进制签名。每个 MetaWork-owned 可执行文件签名后都必须运行 `signtool verify /pa /all /v`；任何签名、时间戳或验证失败都会终止 package，不允许退回未签名 artifact。最终 SHA-256 只在所有签名和验证完成后输出。

该入口只调用现有 Windows certificate provider，不安装、升级、登录或修改 SimplySign，不导入导出证书，也不改变 CSP/KSP、证书库或 PIN 设置。是否弹出 SimplySign 授权由现有 provider 和证书策略决定。

打包入口构建的是正式版（`-Dartifact=release`），正式版本身就开启更新检查。已安装的 0.3.9 及以后版本经 SDK 更新 feed 取得更新 ZIP；下载清单只为 0.3.x 客户端交付新的 NSIS 包。见[发布流程](release.md)。

## Office Skill

Office 能力由[产品需求](requirements.md#53-task)拥有，Skill 的加载与失败边界由 [Product Skill 合同](product-architecture.md#内置-office-skill)拥有。安装包只带内置 office Skill 的一份 `SKILL.md`，不带解释器、文档库、脚本或旧 Skill 归档。创作用的 Python 是独立发布、按需下载的组件，见[发布流程](release.md#office-python-组件)。
