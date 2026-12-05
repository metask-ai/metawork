# MetaWork 发布流程

## 从版本提交到正式产物

1. 更新 `app.zon` 中的产品版本及各包的版本镜像，在 `CHANGELOG.md` 写入该版本的发布说明。通过 PR 将 `chore: release` 提交合入 `main`。
2. 在合入的确切提交上推送 `v<major>.<minor>.<patch>` 标签。[Release workflow](../.github/workflows/release.yml) 核对标签属于 `main` 的历史、版本与 `app.zon` 一致，并从 CHANGELOG 对应版本段创建或更新 Release 草稿。
3. 草稿作业通过后，CI 从该标签为 Windows 和 macOS 的 x64、ARM64 分别运行打包脚本。Windows 验证未签名安装器，macOS 验证未签名的 `.app`。正式分发使用**同一标签的提交**和对应 target 的锁定 AgentCore bundle，在持有签名身份的机器上按[Windows 分发](windows-distribution.md)生成并验证签名安装器，按[macOS 分发](macos-distribution.md)签名、公证并验证 DMG。
4. 将四个正式产物上传到下载主机，逐一核对下载地址、平台和架构。产物就绪后，在同一次发布操作中公开 GitHub Release 并更新下面的客户端清单。GitHub Release 只刊载版本说明，安装包由下载主机分发。已发布版本的修正使用新的 patch 版本和标签。

## 更新 manifest

客户端从 [Update owner](../src/product/update.zig) 指定的 `https://metawork.metask-ai.com/manifest.json` 检查更新。生产清单在仓库外，由发布者通过 CloudBase 静态托管控制台或 `tcb` CLI 覆盖同一路径。推送标签只启动发布 workflow，清单需要单独上传。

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

> 当前 `src/product/update_public_key.txt` 为空，应用内安装已关闭。清单只发布 `version` 和 `downloads`，不发布 `installers`；下面的安装器签名、macOS 更新 ZIP 及其签名暂不使用。

Windows 应用内安装还需要可选的 `installers` 字段，每个 Windows 架构一项，结构见 [Product 更新合同](product-architecture.md#应用内安装windows)。`installers` 是旧客户端忽略的扩展字段，`downloads` 保持原样。发布者在持有签名私钥的机器上，对最终上传的、已 Authenticode 签名的安装器逐个运行：

```bash
node scripts/sign-update-installer.mjs metawork-0.2.13-windows-x64.exe "https://downloads.metask-ai.com/metawork/v0.2.13/metawork-0.2.13-windows-x64.exe?release=0.2.13&rev=20261116" --private-key <native-update.key>
```

脚本输出 `{ url, size, signature }`，原样填入 `installers.windows.<arch>`。私钥是 Native SDK `native update keygen` 生成的 32 字节 Ed25519 seed 文件，只保存在发布机，不得进入仓库或日志；其公钥写入 `src/product/update_public_key.txt`。脚本在签名前核对私钥与该公钥一致，不一致即失败。签名之后安装器字节不得再改变，否则客户端会拒绝它。

```json
"installers": {
  "windows": {
    "x64": { "url": "https://downloads.metask-ai.com/metawork/v0.2.13/metawork-0.2.13-windows-x64.exe?release=0.2.13&rev=20261116", "size": 123456789, "signature": "<base64>" },
    "arm64": { "url": "https://downloads.metask-ai.com/metawork/v0.2.13/metawork-0.2.13-windows-arm64.exe?release=0.2.13&rev=20261116", "size": 123456789, "signature": "<base64>" }
  }
}
```

产物目录为 `https://downloads.metask-ai.com/metawork/v<version>/`。客户端校验清单及官方目标地址的规则见 [Product 更新合同](product-architecture.md#28-版本提醒与下载交接)。上传后从客户端使用的公开地址读回清单，核对版本和四个下载地址。遇到缓存的旧清单时，按响应的 `Cache-Control` 等待后再核对；已记录的托管配置为 `public, max-age=300, s-maxage=600`。

## macOS 应用内更新

正式 `npm run package:macos` 在 DMG 公证通过后，将 Apple ticket staple 到同一次构建的 `.app` 并验证，然后生成同架构的 `metawork-<version>-macos-<arm64|x64>.zip`。未签名打包只验证 `.app`，不产生正式更新 ZIP。保留 DMG 供新用户和旧客户端下载；两个架构的 ZIP 另行上传到同一版本的官方下载目录。

对每个最终 ZIP 运行以下签名入口。脚本读取 `app.zon` 的产品 identity 与版本、已有更新公钥，调用锁定的 Native SDK `native update sign` 校验 ZIP 的 Bundle ID、版本和可执行文件架构，并生成带大小与 SHA-256 的签名 envelope。私钥与 Windows 共用，不生成或轮换密钥。

```bash
node scripts/sign-macos-update.mjs zig-out/package/metawork-0.3.2-macos-arm64.zip "https://downloads.metask-ai.com/metawork/v0.3.2/metawork-0.3.2-macos-arm64.zip?release=0.3.2&rev=20261204" macos-aarch64 --private-key ~/metawork-update.key
node scripts/sign-macos-update.mjs zig-out/package/metawork-0.3.2-macos-x64.zip "https://downloads.metask-ai.com/metawork/v0.3.2/metawork-0.3.2-macos-x64.zip?release=0.3.2&rev=20261204" macos-x86_64 --private-key ~/metawork-update.key
```

将标准输出的 `{ payload, signature }` 分别原样填入 `installers.macos.arm64` 和 `installers.macos.x64`，与同版本的 Windows 条目、`downloads` 和 `version` 一次发布。每项 envelope 不超过 32 KiB，整个 manifest 不超过 64 KiB。签名后 ZIP 不得再改变。签名核验与安装授权边界见 [Product 更新合同](product-architecture.md#应用内安装macos)。

只有产品更新公钥进入安装包。CI 私钥存放在 metawork 仓库 `release` Environment 的 `METAWORK_UPDATE_SIGNING_KEY` 加密 Secret 中（32 字节 seed 的 base64），本机备份按发布负责人要求保留；不得把私钥放进普通 Variables、Git、产物或日志。当前 release workflow 不消费该 Secret：正式 Apple 签名与公证仍在证书机执行，不能把未签名 CI 产物作为正式 ZIP 发布。

## Office Python 组件

发布负责人在应用版本标签上，分别使用 macOS arm64、macOS x64、Windows arm64、Windows x64 原生机器构建并验收。下面以 macOS arm64 为例，其他机器将目标替换为 `macos-x86_64`、`windows-aarch64` 或 `windows-x86_64`。构建命令核对下载的 CPython 与 wheel 的长度及 SHA-256。验收命令从归档解包，用其中的解释器加载 lxml 与 Pillow 扩展，新建、修改并重新打开 DOCX、PPTX、XLSX。保存成功运行的日志、归档和同名目标记录。[构建锁](../build_support/office-python.lock.json)

```sh
python scripts/office-component/build.py --target macos-aarch64 --cache cache --output ci
python scripts/office-component/test_package.py ci/macos-aarch64.json
```

通过原生验收的两个 Windows 包可直接进入发布目录。macOS 发布负责人在与目标架构相同的签名机器上，对通过原生验收的归档执行以下命令。将示例中的 identity、keychain profile 和路径替换为本次发布的值。

```sh
python3 scripts/office-component/qualify_macos.py ci/macos-aarch64.json \
  --output qualified --identity "Developer ID Application: …" --notary-profile PROFILE
```

签名程序先验证 CI 包并运行文档库，再用同一个 Developer ID 对解释器、dylib、扩展及外层应用签名，启用 hardened runtime。Apple 接受公证后 staple ticket。对最终封装重新解包，设置下载隔离属性，依次执行严格验签、ticket 校验、Gatekeeper 执行评估和原生扩展加载测试。任一项失败时保留失败记录，只将通过的产物纳入发布。

将两个 Windows 包及记录与两个已验证的 macOS 包及记录放入 `qualified/`。先将这四个最终包上传到记录中同版本的 HTTPS 地址。以下命令逐个 GET，核对实际收到的字节数和 SHA-256，全部匹配后才原子写入正式清单。

```sh
python3 scripts/office-component/manifest.py qualified qualified/office-python.json --release
export METAWORK_OFFICE_COMPONENT_MANIFEST="$PWD/qualified/office-python.json"
```

签名桌面打包入口再次回读四个地址并校验，将经过校验的清单快照交给编译器。发布后的同名对象保持不可变，组件更换随新应用版本发布。主包只嵌入这份清单。仓库中的开发清单供无签名构建和集成测试使用。
