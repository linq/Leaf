# Leaf

Leaf 是一款原生 macOS Markdown 编辑器，直接打开和保存本地 `.md` 文件。默认在排版后的文档里写作，即使把光标移回标题或粗体文字，Markdown 标记也会保持隐藏。按 `⌘/` 可随时切换到源码模式。

![Leaf 深邃暗色主题下的文档大纲、表格和 Swift 代码块](docs/images/leaf-midnight.png)

## 开始写作

- **打开文档**　按 `⌘O` 选择文件，或把 Markdown 文件拖入窗口。按 `⇧⌘O` 打开整个文件夹，在侧边栏浏览工作区。
- **输入格式**　在行首输入 `##`、`>` 或 `-` 再按空格，分别创建二级标题、引用或列表。输入 `**重点**` 即可得到粗体文字。
- **编辑表格和代码**　按 `⌥⌘T` 插入表格，可直接编辑单元格、调整列对齐方式。代码块支持选择语言、语法高亮和行号。
- **插入图片**　先保存文档，再粘贴截图或拖入图片。Leaf 将图片存到文档同级的 `assets/` 文件夹，并用相对路径引用。分享文档时请一并带上所引用的图片。
- **调整外观**　按 `⌘,` 设置字体、字号、行高和阅读宽度。「原生默认」和「暖纸」跟随系统外观，「深邃暗色」使用取自 [Catppuccin Macchiato](https://catppuccin.com/palette/) 的配色。

在渲染模式下保存时，Leaf 只重新生成改动过的块。比如只修改一段正文，其他段落原有的强调符号和列表标记会保留下来，方便用 Git 查看差异。

## 常用快捷键

| 操作 | 快捷键 |
| --- | --- |
| 切换渲染模式与源码模式 | `⌘/` |
| 显示或隐藏侧边栏 | `⌃⌘S` |
| 查看工作区文档 | `⌃⌘1` |
| 查看当前文档大纲 | `⌃⌘2` |
| 编辑链接 | `⌘K` |
| 查找 | `⌘F` |
| 查找并替换 | `⌥⌘F` |
| 下一个或上一个匹配项 | `⌘G` / `⇧⌘G` |
| 粘贴为纯文本 | `⇧⌘V` |

## 从源码运行

需要 macOS 26 或更高版本，以及包含 Swift 6.2 或更新工具链的 Xcode。首次构建时，Swift Package Manager 会下载 [swift-markdown](https://github.com/swiftlang/swift-markdown) 等依赖。

在 Xcode 中打开 [Leaf.xcodeproj](Leaf.xcodeproj)，选择 `Leaf` 方案和 `My Mac`，按 `⌘R` 运行。

也可以在仓库根目录运行以下命令。如果终端默认使用 Command Line Tools，先执行 `export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer`，按实际安装位置调整路径。

```sh
xcodebuild -project Leaf.xcodeproj -scheme Leaf -configuration Debug \
  -destination 'platform=macOS' -derivedDataPath DerivedData build
open DerivedData/Build/Products/Debug/Leaf.app
```

## 开发与测试

[LeafCore](LeafCore/) 是独立的 Swift 包，负责 Markdown 解析、编辑操作、撤销重做和保存。[Leaf](Leaf/) 使用 AppKit 和 TextKit 2 实现编辑画布，用 SwiftUI 构建侧边栏和设置界面。设计背景见[架构决策记录](docs/adr/)，项目术语见[术语表](GLOSSARY.md)。

在仓库根目录分别运行核心单元测试和 macOS 集成测试。

```sh
swift test --package-path LeafCore

xcodebuild -project Leaf.xcodeproj -scheme Leaf \
  -destination 'platform=macOS' -derivedDataPath DerivedData test
```
