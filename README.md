# PageQuoin

PageQuoin 是一个自用极简 LaTeX 编辑器，完全由 GPT 生成。

[下载 macOS 版（Apple Silicon，2026-12-29）](https://github.com/AgentXK/PageQuoin/releases/download/desktop-2026-12-29/PageQuoin-2026.12.29-macOS-arm64.zip) · [更新说明与校验文件](https://github.com/AgentXK/PageQuoin/releases/tag/desktop-2026-12-29)

## 安装与使用

仅支持搭载 Apple Silicon（arm64）的 Mac，需要 macOS 13 或更新版本。解压 ZIP 后将 `PageQuoin.app` 拖入「应用程序」。按需安装排版工具，也可以在 **Build** 菜单中选择已安装的可执行文件。

- **LaTeX** 用 `brew install tectonic` 安装 Tectonic。打开 `.tex`，按 `⌘R` 编译，双击 PDF 预览可跳回源码。
- **Typst** 用 `brew install typst` 安装 Typst。打开 `.typ` 或选择 **File → New Typst Document**。编辑时由 `typst watch` 实时预览未保存的修改，点击 **Live Preview** 暂停，点击 **Resume** 恢复。

用 **File → Open Project Folder…** 打开项目，在文件树中右键设置主文档。两种格式都会在主文档旁生成同名 PDF。编辑器支持自动保存、大纲跳转和恢复上次的编辑位置。

发行包使用 ad hoc 签名，尚未经过 Apple 公证。 [首次打开应用的说明](https://support.apple.com/en-us/102445)

## 从源码运行

macOS 桌面版需要 Swift 6 工具链。在仓库根目录运行以下命令。

```sh
./scripts/build-app.sh
open .build/PageQuoin.app
```
