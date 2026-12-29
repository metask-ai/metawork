# MetaWork

MetaWork 是一款桌面 AI 助手，直接在你电脑的文件夹里干活：读写文件、运行命令、处理 Word、Excel 和 PPT，也能生成图片、视频和音频。它做了什么都看得到，需要时由你批准。

支持 Windows 和 macOS，[到官网下载](https://metawork.metask-ai.com/)。每个版本的变化见[更新记录](CHANGELOG.md)。

用着有问题或有建议，欢迎提 GitHub Issue，也欢迎提 PR，怎么写见[贡献指南](CONTRIBUTING.md)。

## 从源码运行

需要 Node.js 24 以上和 Zig 0.16.0。第一次安装依赖要能访问 npm 和 GitHub。

Windows：

```powershell
npm ci
npm run dev
```

macOS 第一次要先选好本地签名用的证书：

```bash
npm ci
node scripts/setup-macos-local-signing.mjs setup
npm run dev
```

启动后，改 React、TypeScript 和 CSS 会自动刷新；改 Zig、Bridge 合同或构建配置，要退出应用重新运行。

处理压缩包附件会用到 Python，默认自动查找。想固定用某一个，运行 `npm run archive:setup -- --python <Python 的完整路径>`。

## 常用命令

| 命令 | 用途 |
| --- | --- |
| `npm run check` | 检查依赖包、界面类型和 SDK 用法 |
| `npm test` | 运行全部测试 |
| `npm run format` | 整理代码格式 |
| `npm run build:release` | 构建正式版本 |
| `npm run package:windows`、`npm run package:macos` | 打安装包，只能在对应系统上运行 |

## 想改代码

先看 [AGENTS.md](AGENTS.md) 里的规则，再按[功能索引](docs/index.md)找到要读的文档。

## 许可证

MetaWork 自有代码采用 [MIT 许可证](LICENSE)，第三方代码和资源适用各自的许可条款。
