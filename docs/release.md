# MetaWork 发布流程

## 从版本提交到正式产物

1. 更新 `app.zon` 中的产品版本及各包的版本镜像，在 `CHANGELOG.md` 写入该版本的发布说明。通过 PR 将 `chore: release` 提交合入 `main`。
2. 在合入的确切提交上推送 `v<major>.<minor>.<patch>` 标签。[Release workflow](../.github/workflows/release.yml) 核对标签属于 `main` 的历史、版本与 `app.zon` 一致，并从 CHANGELOG 对应版本段创建或更新 Release 草稿。
3. 草稿作业通过后，CI 从该标签为 Windows 和 macOS 的 x64、ARM64 分别运行打包脚本。Windows 验证未签名安装器，macOS 验证 ad hoc 签名的 `.app`。正式分发使用**同一标签的提交**和对应 target 的锁定 AgentCore bundle，在持有签名身份的机器上按[Windows 分发](windows-distribution.md)生成并验证签名安装器，按[macOS 分发](macos-distribution.md)签名、公证并验证 DMG。
4. 将四个浏览器安装包和两个 macOS 更新 ZIP 上传到本版本的下载目录。逐一读回验证后，在同一发布窗口公开 GitHub Release、发布两个 stable feed 并更新浏览器清单。GitHub Release 只刊载版本说明，安装包由下载主机分发。已发布版本的修正使用新的 patch 版本和标签。

## Windows 和旧版客户端的浏览器下载清单

Windows 和读取旧清单的客户端从 [Update owner](../src/product/update.zig) 指定的 `https://metawork.metask-ai.com/manifest.json` 检查更新。生产清单在仓库外，由发布者通过 CloudBase 静态托管控制台或 `tcb` CLI 覆盖同一路径。推送标签只启动发布 workflow，清单需要单独上传。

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

继续发布同一路径和以上四个下载目标，macOS 指向 DMG，Windows 指向 Inno EXE。用 0.3.3 等旧客户端可接受的官方 HTTPS 下载地址，并保留完整查询参数。beta 发布只更新 beta feed。

Windows 应用内安装读取清单中可选的 `installers` 字段，每个 Windows 架构一项，结构见 [Product 更新合同](product-architecture.md#应用内安装windows)。旧客户端忽略该字段，`downloads` 保持原样。发布者在持有签名私钥的机器上，对最终上传的、已 Authenticode 签名的安装器逐个运行：

```bash
node scripts/sign-update-installer.mjs metawork-0.2.13-windows-x64.exe "https://downloads.metask-ai.com/metawork/v0.2.13/metawork-0.2.13-windows-x64.exe?release=0.2.13&rev=20261116" --private-key <native-update.key>
```

脚本输出 `{ url, size, signature }`，原样填入 `installers.windows.<arch>`。私钥与 macOS feed 共用，是 Native SDK `native update keygen` 生成的 32 字节 Ed25519 seed 文件，不得进入仓库或日志；其公钥为 `src/product/update_public_key.txt`。脚本在签名前核对私钥与该公钥一致，不一致即失败。签名之后安装器字节不得再改变，否则客户端会拒绝它。不带 `installers` 的清单只提供浏览器下载。

```json
"installers": {
  "windows": {
    "x64": { "url": "https://downloads.metask-ai.com/metawork/v0.2.13/metawork-0.2.13-windows-x64.exe?release=0.2.13&rev=20261116", "size": 123456789, "signature": "<base64>" },
    "arm64": { "url": "https://downloads.metask-ai.com/metawork/v0.2.13/metawork-0.2.13-windows-arm64.exe?release=0.2.13&rev=20261116", "size": 123456789, "signature": "<base64>" }
  }
}
```

<a name="macos-应用内更新"></a>

## macOS 签名 feed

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

4. stable 发布后也读回 `manifest.json`，逐项核对两份 DMG 和两份 Inno EXE 的地址及可下载性。遇到旧缓存按响应的 `Cache-Control` 等待后再核对（现有浏览器清单为 `max-age=300, s-maxage=600`）。保留本次两个 feed 与旧清单的发布副本，任一对象上传失败时以同一批已验产物重试。发布私钥由创建者保管，CI 只验证构建和测试用签名。
