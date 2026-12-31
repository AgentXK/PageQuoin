# PageQuoin

PageQuoin 是一个自用极简 LaTeX 编辑器，完全由 GPT 生成。

[下载 macOS 版（Apple Silicon，2026-12-31）](https://github.com/AgentXK/PageQuoin/releases/download/desktop-2026-12-31/PageQuoin-2026.12.31-macOS-arm64.zip) · [更新说明与校验文件](https://github.com/AgentXK/PageQuoin/releases/tag/desktop-2026-12-31)

## 安装与使用

仅支持搭载 Apple Silicon（arm64）的 Mac，需要 macOS 15 或更新版本。解压 ZIP 后将 `PageQuoin.app` 拖入「应用程序」。按需安装排版工具，也可以在 **Build** 菜单中选择已安装的可执行文件。

- **LaTeX** 用 `brew install tectonic` 安装 Tectonic。按 `⌘R` 生成同名 PDF，按 `⇧⌘J` 定位到预览，双击预览跳回源码。
- **LaTeX 实时预览（可选）** 下载 [TeXpresso 安装脚本](https://github.com/AgentXK/PageQuoin/releases/download/desktop-2026-12-31/install-texpresso.sh)，在终端运行 `bash ~/Downloads/install-texpresso.sh`，然后重新打开 PageQuoin。脚本会下载并校验 [TeXpresso 无窗口运行时](https://github.com/DominikPeters/texpresso-vscode/releases/tag/v2.0.3)，无需安装 VS Code。
- **Typst** 用 `brew install typst` 安装 Typst。打开 `.typ` 或选择 **File → New Typst Document**。编辑时由 `typst watch` 实时预览未保存的修改，点击 **Live Preview** 暂停，点击 **Resume** 恢复。

用 **File → Open Project Folder…** 打开项目，在文件树中右键设置主文档。启动时恢复上次的编辑位置，不生成或覆盖项目里的 PDF。编译后，PDF 保存在主文档旁。

用预览栏的闪电按钮切换 TeXpresso 实时预览，主文件、子文件和 BibTeX 文献库的修改无需保存即可预览。实时预览和 **Auto Compile** 只能开启一项。需要搜索或复制 PDF 文字时，按 `⌘R` 编译并关闭闪电按钮，查看正式 PDF。

按 `⌘,` 打开设置，切换外观、预览字体与行高，或调整自动保存延时。字体可从列表选择，也可直接输入名称。

按 `⌘P` 模糊查找文件。输入 `@标题` 找章节、`:42` 跳到当前文件第 42 行，或输入 `chapter.tex:42` 跨文件跳行。按住 `⌘` 点击引用键或文件路径可打开目标。`⌘[` 和 `⌘]` 在跳转位置间往返，`⇧⌘T` 恢复刚关闭的文件。

发行包使用 ad hoc 签名，尚未经过 Apple 公证。 [首次打开应用的说明](https://support.apple.com/en-us/102445)

## 从源码运行

需要 Swift 6 工具链。在仓库根目录运行以下命令。第一行按需安装 TeXpresso，只需执行一次。

```sh
./scripts/install-texpresso.sh
./scripts/build-app.sh
open .build/PageQuoin.app
```
