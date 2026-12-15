# MetaWork 发布流程

## 从版本提交到正式产物

1. 更新 `app.zon` 中的产品版本及各包的版本镜像，在 `CHANGELOG.md` 写入该版本的发布说明。通过 PR 将 `chore: release` 提交合入 `main`。
2. 在合入的确切提交上推送 `v<major>.<minor>.<patch>` 标签。[Release workflow](../.github/workflows/release.yml) 核对标签属于 `main` 的历史、版本与 `app.zon` 一致，并从 CHANGELOG 对应版本段创建或更新 Release 草稿。
3. 草稿作业通过后，CI 从该标签为 Windows 和 macOS 的 x64、ARM64 分别运行打包脚本。Windows 验证未签名安装器，macOS 验证 ad hoc 签名的 `.app`。正式分发使用**同一标签的提交**和对应 target 的锁定 AgentCore bundle，在持有签名身份的机器上按[Windows 分发](windows-distribution.md)生成并验证签名安装器，按[macOS 分发](macos-distribution.md)签名、公证并验证 DMG。
4. 将两份 macOS DMG 和两份 Windows NSIS EXE 上传到本版本的下载目录，逐一读回验证。在同一发布窗口公开 GitHub Release、更新浏览器清单，并从公开的 `manifest.json` 核对四个下载地址。本版不发布 macOS 签名 feed，也不上传打包流程生成的 macOS 更新 ZIP。GitHub Release 只刊载版本说明，安装包由下载主机分发。已发布版本的修正使用新的 patch 版本和标签。

## 浏览器下载清单

本版 macOS 和 Windows 客户端都从 [Update owner](../src/product/update.zig) 指定的 `https://metawork.metask-ai.com/manifest.json` 检查更新。生产清单在仓库外，由发布者通过 CloudBase 静态托管控制台或 `tcb` CLI 覆盖同一路径。推送标签只启动发布 workflow，清单需要单独上传。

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

继续发布上述四个下载目标。Windows x64 和 arm64 指向已验签、已读回校验的 NSIS EXE，地址位于 `https://downloads.metask-ai.com/` 下。发布下载页及清单时省略 `installers` 字段，使 Windows 用户通过浏览器下载安装包；现有应用内 Inno 安装路径只适用于提供了相应清单条目的旧分发。

<a name="macos-应用内更新"></a>

## macOS 签名 feed

以下步骤仅供重新启用 macOS 应用内更新后使用。本版跳过本节全部步骤。

每个渠道、每个 SDK target 有一份独立的 Ed25519 envelope。客户端地址为 `https://metawork.metask-ai.com/updates/{channel}/{target}/native-update.json`。默认渠道是 `stable`，测试同事手动选择 `beta`。渠道写入签名 payload；把 beta 升为 stable 时，对已验证的同一版本 ZIP 用 `--channel stable` 重新签名。

1. 从版本标签运行正式 `npm run package:macos`。每个架构使用命令校验通过的最终 DMG/ZIP 对；ZIP 和只读 DMG 中的应用已 staple 且内容逐字节相同。先上传 ZIP，再签最终的 HTTPS 下载地址；地址可经 HTTPS 重定向。feed 的大小与 SHA-256 对应实际上传的 ZIP 字节。
2. 在持有密钥的发布机用下列命令生成所选渠道的两个 feed。设置 `VERSION` 为标签版本号，`CHANNEL` 为 `beta` 或 `stable`，`UPDATE_KEY` 为创建者持有的原 Ed25519 seed 文件路径。`npm ci` 安装 lockfile 固定的 SDK。签名脚本从 `app.zon` 读取应用标识与版本，交给 `native update sign` 检查包内的标识、版本和 Mach-O 架构，签名并验签。正式发布使用 #376 的公钥，客户端公钥文件仍为空的标签可按下例从 Git 历史取出同一把公钥。临时演练时传入测试公钥及对应的临时私钥。

```bash
set -eu
stage=$(mktemp -d)
if [ -s src/product/update_public_key.txt ]; then
  cp src/product/update_public_key.txt "$stage/trusted.pub"
else
  git show 85c0b33c:src/product/update_public_key.txt > "$stage/trusted.pub"
fi
for arch in arm64 x64; do
  case "$arch" in
    arm64) target=macos-aarch64 ;;
    x64)   target=macos-x86_64 ;;
  esac
  zip="metawork-${VERSION}-macos-${arch}.zip"
  url="https://downloads.metask-ai.com/metawork/v${VERSION}/${zip}"
  slot="updates/${CHANNEL}/${target}"
  mkdir -p "$stage/$slot"
  node scripts/sign-macos-update.mjs "zig-out/package/$zip" "$url" "$target" \
    --channel "$CHANNEL" --private-key "$UPDATE_KEY" --public-key "$stage/trusted.pub" \
    > "$stage/$slot/native-update.json"
done
```

3. 将本地 `$stage/updates/$CHANNEL/` 的两个 JSON 按原目录名上传至 CloudBase。单个 feed 是一次完整对象替换。正式渠道在公开前先用暂存地址读回，发布后从客户端的公开地址重复验证。在下面的循环中 `FEED_ROOT` 取对应的 HTTPS 托管根地址，正式环境为 `https://metawork.metask-ai.com`。校验仅需要可信公钥和同一标签的工作树。

```bash
for arch in arm64 x64; do
  case "$arch" in
    arm64) target=macos-aarch64 ;;
    x64)   target=macos-x86_64 ;;
  esac
  zip="metawork-${VERSION}-macos-${arch}.zip"
  url="https://downloads.metask-ai.com/metawork/v${VERSION}/${zip}"
  slot="updates/${CHANNEL}/${target}/native-update.json"
  curl -fsSL --proto '=https' --proto-redir '=https' "$FEED_ROOT/$slot" -o "$stage/readback.json"
  curl -fsSL --proto '=https' --proto-redir '=https' "$url" -o "$stage/readback.zip"
  cmp "$stage/$slot" "$stage/readback.json"
  node scripts/sign-macos-update.mjs "$stage/readback.zip" "$url" "$target" \
    --channel "$CHANNEL" --verify "$stage/readback.json" --public-key "$stage/trusted.pub"
done
```

4. stable 发布后也读回 `manifest.json`，逐项核对两份 DMG 和两份 NSIS EXE 的地址及可下载性。遇到旧缓存按响应的 `Cache-Control` 等待后再核对（现有浏览器清单为 `max-age=300, s-maxage=600`）。保留本次两个 feed 与旧清单的发布副本，任一对象上传失败时以同一批已验产物重试。发布私钥由创建者保管，CI 只验证构建和测试用签名。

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
