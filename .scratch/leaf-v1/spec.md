# Leaf v1 — 原生 macOS 实时渲染 Markdown 编辑器

Status: ready-for-agent

## Problem Statement

在 macOS 上用 Markdown 写作时，写作者往往被迫在两类妥协之间二选一：要么使用 Electron 或 WebView 驱动的所见即所得编辑器（如 Typora），虽然界面干净、实时渲染顺手，但常驻内存偏高、启动和滚动动画不够贴合原生系统；要么使用原生文本编辑器或双栏预览工具，要么满屏裸露标记符号打断阅读，要么光标移入行内就反复跳出 `**` 与 `##` 造成版面抖动，且表格、代码块与图片的原地编辑体验普遍粗糙。与此同时，很多笔记软件把内容锁进私有数据库，破坏了本地 `.md` 文件配合 Git 与其他工具自由流转的工作流。

## Solution

Leaf 是一款完全基于苹果原生技术栈（macOS 26+）构建的极简 Markdown 编辑器。它直接读写磁盘上的本地 `Document`，默认以无常驻工具栏的 `Rendered Mode` 呈现干净画布：用户在输入 Markdown 语法时，由 `Input Rule` 在原地隐藏标记符号并即时渲染标题、列表、引用、表格、代码块与图片，光标再移回已渲染内容时也不会重新展开原始符号；需要查看或直接编辑原始文本时可一键切入 `Source Mode`。底层采用混合块级架构（以 `Block` AST 为唯一真相，将连续文本块合并为轻量 TextKit 2 `Flow Segment`，把表格、代码块、图片和分割线实现为独立原生 `Heavy Block`），配合 `Dirty Block` 增量保真保存、`ImageIO` 下采样图片缓存与 120–180ms 可随时打断的微动效，在保持极低内存占用的同时提供顺滑的原生写作手感。

## User Stories

1. 作为一名 macOS 写作者，我希望直接从访达或应用内打开并保存本地 `.md` 格式的 `Document`，以便不依赖私有数据库也能自由配合 Git 和其他工具使用。
2. 作为一名 macOS 写作者，我希望打开一个本地文件夹作为 `Workspace`，在可折叠的侧边栏里浏览目录树并快速切换其中的 `Document`，以便高效管理多篇文档。
3. 作为一名 macOS 写作者，我希望侧边栏提供基于当前 `Document` 标题实时生成的 `Outline`，点击条目即可平滑滚动定位到对应标题，以便快速浏览长文结构。
4. 作为一名 macOS 写作者，我希望默认界面没有任何常驻的富文本格式化工具栏，只保留干净的写作画布，以便专注思考和文字本身。
5. 作为一名 macOS 写作者，我希望使用 macOS 原生多窗口与标签页同时打开多个 `Document`，以便对照阅读和写作。
6. 作为一名写作者，我希望在行首输入 `# ` 至 `###### ` 时立刻隐藏 `#` 符号并将当前段落原地转换为对应级别的标题 `Block`，同时伴随柔和的字号与高度过渡动画，以便无打断地组织文章层级。
7. 作为一名写作者，我希望在标题、引用块或列表项的起始位置按退格键时，能够平滑退回普通段落（或在嵌套列表中降级缩进），以便自然撤销块级格式。
8. 作为一名写作者，我希望在行首输入 `> ` 时原地渲染带左侧竖线的引用 `Block`，并在其中支持自然换行与退格退出，以便清晰呈现引文。
9. 作为一名写作者，我希望在行首输入 `- `、`* `、`1. ` 或 `- [ ] ` 时原地渲染无序列表、有序列表与可点击勾选的任务列表，并通过 `Tab` 与 `Shift+Tab` 调整嵌套层级，以便流畅记录清单与步骤。
10. 作为一名写作者，我希望在输入 `---` 并回车时原地渲染清晰的分割线 `Heavy Block`，以便划分文档章节。
11. 作为一名写作者，我希望在正文中输入成对的 `**文字**`、`*文字*`、`~~文字~~`、`` `代码` `` 或 `[文字](地址)` 后，在闭合符号输入完成时立刻隐藏标记符号并原地渲染对应 `Inline Run` 样式，以便边写边看到最终排版。
12. 作为一名中文写作者，我希望所有 `Input Rule` 只在中文/日文输入法（IME）组合态确认提交后再判定触发，拼音选词过程中绝不误吞字符或误触隐藏，以便中文输入稳定顺手。
13. 作为一名写作者，我希望在 `Rendered Mode` 下把光标移回已渲染的标题、粗体、斜体、链接或表格内部编辑文字时，原始 Markdown 标记符号始终保持隐藏不跳出，以便获得沉浸的所见即所得阅读与修改体验。
14. 作为一名写作者，我希望可以随时一键在 `Rendered Mode` 与 `Source Mode` 之间带柔和过渡地切换，以便在需要时直接检查或批量修改原始 Markdown 源码。
15. 作为一名写作者，我希望使用快捷键或输入 `| 列1 | 列2 |` 回车原地创建可编辑的原生 GFM 表格 `Heavy Block`，以便无需手敲竖线对齐即可录入结构化数据。
16. 作为一名写作者，我希望在表格 `Heavy Block` 内按 `Tab` 与 `Shift+Tab` 在单元格间顺序跳转，在最后一个单元格按 `Tab` 自动追加新行，按 `Cmd+Enter` 直接跳出表格并在下方新建段落，以便全程不离键盘完成制表。
17. 作为一名写作者，我希望表格单元格内部支持粗体、斜体、行内代码和链接等行内样式，且在悬停或聚焦表格时于表格顶部出现极简操作微条用于增删行列和切换左/中/右对齐，以便按需调整表格而不污染画布。
18. 作为一名写作者，我希望输入 ```` ```语言名 ```` 并回车时原地展开原生代码块 `Heavy Block`，提供轻量语法高亮、右上角语言选择器与可选行号，以便清晰编写和阅读代码片段。
19. 作为一名写作者，我希望在代码块 `Heavy Block` 内按 `Tab` 插入缩进、按 `Cmd+Enter` 跳出到下方新段落、在空代码块首行按退格键退回普通段落，以便键盘操作顺畅一致。
20. 作为一名写作者，我希望文档中的本地相对路径图片和网络图片在 `Rendered Mode` 下自动原地渲染，且超大分辨率图片经下采样缓存展示，以便图文混排时滚动流畅且内存占用极低。
21. 作为一名写作者，我希望从剪贴板粘贴截图或从应用外部拖入图片时，图片自动保存到文档同级的 `Asset Folder` 并以相对路径插入，而从当前 `Workspace` 内已有路径拖入的图片直接引用相对路径且不重复复制，以便文档目录整洁且易于迁移。
22. 作为一名写作者，我希望点击已渲染的链接（或按 `Cmd+K`）时在下方弹出轻量上下文浮层来修改链接文字或地址，单击图片后在边缘浮现轻量微条修改 alt 说明、路径或显示缩放，以便无需切到 `Source Mode` 也能快速修改属性。
23. 作为一名写作者，我希望鼠标拖选或按 `Shift+上下方向键` 可以无缝跨越多个段落、标题、列表甚至跨越表格和代码块形成连续的字符级 `Document Selection`，并支持精准复制或一键删除合并首尾文本块，以便像操作一整篇连续文档一样编辑内容。
24. 作为一名写作者，我希望跨块删除、块转换、表格行列增删和流段拆合都纳入统一的全局 `Undo` 与 `Redo` 历史，按 `Cmd+Z` 能准确还原编辑前的结构与选区，以便放心编辑。
25. 作为一名使用 Git 的写作者，我希望编辑外部已有 `.md` 文件的一小段并保存时，只重序列化改动过的 `Dirty Block`，未修改的 `Block` 原样保留其原始 Markdown 文本和格式细节（且修改过的列表尽量沿用原列表符号），以便不产生无关 Git diff。
26. 作为一名写作者，我希望 `Document` 支持 macOS 原生自动保存；当外部工具（如 `git checkout` 或其他编辑器）修改了磁盘文件时，若当前无未保存改动则静默自动重载，若存在冲突则在顶部轻提示让我选择加载磁盘版本或保留当前内容，以便安全协作不丢稿。
27. 作为一名写作者，我希望在 `Rendered Mode` 下复制内容（`Cmd+C`）时剪贴板同时包含干净的 Markdown 纯文本和对应 HTML，粘贴（`Cmd+V`）时能自动把 Markdown 文本解析为渲染块、把网页 HTML 净化为 v1 支持的干净内容，按 `Cmd+Shift+V` 则强制纯文本粘贴，以便顺畅与其他应用互通。
28. 作为一名写作者，我希望使用 `Cmd+F` 与 `Cmd+Option+F` 在当前 `Document` 的所有 `Flow Segment`、表格和代码块中统一查找高亮与替换文本，以便快速修订长文。
29. 作为一名 macOS 写作者，我希望应用原生适配 macOS 26 浅色与深色模式，内置 2–3 套克制的预设主题，并允许调节正文字体、字号、行高与最大阅读宽度，以便获得舒适的阅读与写作观感。
30. 作为一名追求手感的写作者，我希望块形态切换、重块插入拆合、侧边栏与大纲展开、双模式切换以及可选的顺滑光标移动均具备 120–180ms 物理微动效，在快速连续打字时可立即打断衔接、绝不卡键，并自动遵循系统“减弱动态效果”设置，以便兼得视觉流畅与输入跟手。

## Implementation Decisions

- **模块划分与依赖方向**：项目拆分为两个高层模块——纯 Swift 的核心编辑引擎包 `LeafCore`（无 AppKit/SwiftUI 依赖，可独立编译并运行毫秒级测试）和 macOS 应用工程（依赖 `LeafCore`，负责 AppKit 编辑画布、SwiftUI 外壳与系统集成）。最低系统目标定为 macOS 26+，不保留旧系统或 iOS/iPadOS 兼容分支（见 ADR-0003）。
- **混合块级架构（Hybrid Block Architecture）**：以结构化 `Block` AST 作为唯一编辑态真相。画布投影器将连续相邻的文本类 `Block`（段落、标题、列表、任务列表、引用块）合并为单个轻量 TextKit 2 `Flow Segment`；将交互或视觉型 `Heavy Block`（GFM 表格、围栏代码块、图片块、分割线）渲染为独立原生 AppKit 视图，与 `Flow Segment` 平级排布在 `NSScrollView` 的垂直容器中。当在 `Flow Segment` 中间插入或删除 `Heavy Block` 时，由 AST diff 确定性地触发 `Flow Segment` 的拆分或合并（见 ADR-0001）。
- **AppKit 核心画布与 SwiftUI 外壳分工**：编辑器画布、滚动容器、`FlowTextView`（TextKit 2 + 自定义 `NSTextLayoutFragment` 绘制引用竖线、嵌套列表缩进和任务勾选框）、原生 `Heavy Block` 视图、键盘与 IME 路由以及 `NSDocument` 生命周期全部由 AppKit 掌控；窗口外壳、`Workspace` 目录树、`Outline` 侧边栏、主题与排版设置以及链接/图片上下文浮层由 SwiftUI 实现。
- **核心深模块接口 `EditorSession`**：`LeafCore` 通过单一主模块 `EditorSession` 向调用方和测试暴露高层接口，内部封装文档解析、AST 变更、画布 `Flow Segment`/`Heavy Block` 投影、IME 安全的 `Input Rule` 引擎、字符级跨块 `Document Selection`、全局 `Undo`/`Redo` 栈、模式切换、剪贴板编解码、文档内查找替换、`Outline` 派生以及 `Dirty Block` 序列化。外部文件与图片存储通过一个极小的可替换 `AssetStore` 适配器注入，确保 `LeafCore` 本身无直接磁盘副作用。
- **Markdown 解析与 Dirty-Block 序列化**：使用苹果官方 `swift-markdown`（封装 `cmark-gfm`）并包在内部解析协议后，负责加载文档、切回 `Rendered Mode` 和粘贴 Markdown 片段，同时利用其 `SourceRange` 为每个顶层 `Block` 缓存原始 Markdown 切片（见 ADR-0004）。编辑操作仅把受影响的顶层 `Block` 标为 `Dirty Block`；保存时未标脏的 `Block` 原样写回原始切片，标脏的 `Block` 序列化为规范 Markdown，且被修改的列表尽量继承原有列表标记字符。切回 `Rendered Mode` 时重新解析并刷新全部原始切片、清空脏标记（见 ADR-0002）。
- **轻量纯 Swift 词法高亮器**：代码块语法高亮采用内置纯 Swift 词法扫描器，覆盖主流常用语言（Swift、Python、JS/TS、Rust、Go、C/C++、JSON、YAML、Shell、SQL、HTML/CSS、Markdown）及 `Source Mode` 轻量着色，避免引入 Tree-sitter C runtime 和多语言 grammar 动态库的内存与包体开销。
- **跨块选区与编辑一致性**：`Document Selection` 从第一天按 `(blockID, utf16Offset)` 的锚点与焦点对建模。选区完全落在同一 `Flow Segment` 内时直接委托原生 TextKit 2 渲染选区；跨过 `Heavy Block` 或跨多个 `Flow Segment` 时由画布协调器统一高亮跨段范围（图片和分割线按原子块计入，表格内支持单元格选区、跨出表格时按整表计入），删除跨块选区时精准裁切首尾文本块并在类型兼容时自然合并。
- **IME 安全输入触发契约**：`FlowTextView` 通过 AppKit `NSTextInputClient` 明确向 `EditorSession` 同步组合态（`composing` 开始、更新、提交/取消）。所有块级与行内 `Input Rule` 严格在非组合态或组合态提交完成后才执行判定，确保拼音及假名候选期间零误触发。
- **图片资源与内存上限控制**：粘贴剪贴板图片或从 `Workspace` 外拖入图片时，通过 `AssetStore` 落盘到当前 `Document` 同级的 `Asset Folder`（`./assets/`）并写入相对路径；`Workspace` 内部已有图片直接生成相对路径引用。本地与网络图片解码全部经由 `ImageIO` 按实际显示像素尺寸（含屏幕缩放因子）下采样，并放入有严格内存上限的 LRU 缓存中，网络图片异步拉取且支持取消。
- **剪贴板与外部文件变更策略**：复制同时提供 `public.utf8-plain-text`（规范 Markdown）与 `public.html`；粘贴优先识别显式纯文本命令（`Cmd+Shift+V`），常规粘贴按 Markdown 文本解析或对 HTML 做白名单净化转换（仅保留 v1 支持的 CommonMark + GFM 结构）。外部磁盘修改监听依托 `NSDocument` 协调机制：文档无未保存变更时静默重载并尽量保持滚动与选区位置，有冲突时展示顶部非阻塞轻提示由用户决定。
- **微动效与性能约束**：所有界面与画布动效限定为 120–180ms 弹簧或缓出曲线，采用 Core Animation 图层动画，保证随时可被后续键入打断且永不阻塞键盘事件队列；读取并严格遵守系统 `NSWorkspace.accessibilityDisplayShouldReduceMotion` 设置。
- **主题与排版令牌**：基于原生 macOS 26 色彩与材质令牌构建主题系统，支持浅色/深色自动切换、2–3 套内置精调预设以及字体族、字号、行高和正文最大宽度的持久化调节，不包含 CSS 解析或 Web 样式注入层。

## Testing Decisions

- **测试原则**：只测试通过外部 `Interface` 可观察到的行为，不测试或断言内部私有数据结构（如内部 AST 节点私有字段、正则匹配辅助函数或内部 diff 细节），确保内部重构不会导致大量脆弱测试失效。
- **主测试接缝：`EditorSession`（`LeafCore`）**：作为最高层纯 Swift 测试接缝，通过注入内存版 `AssetStore` 适配器，以真实用户操作序列驱动绝大多数功能测试，包括：
  - CommonMark + GFM 往返加载与 `Dirty Block` 保存保真（验证未改动块逐字节不变、已改动列表沿用原列表符号、切回 `Rendered Mode` 后切片刷新）。
  - 块级与行内 `Input Rule`（标题、引用、列表、任务列表、分割线、代码块、表格、加粗/斜体/删除线/行内代码/链接）以及 IME 组合态期间绝不误触发的边界用例。
  - `Flow Segment` 与 `Heavy Block` 投影及动态拆合（在正文中间插入/删除表格或代码块后的段结构与光标位置）。
  - 字符级跨块 `Document Selection`、跨段复制/删除合并，以及覆盖跨段与重块操作的全局 `Undo`/`Redo`。
  - 表格键盘导航（`Tab`/`Shift+Tab`/末格增行/`Cmd+Enter`、对齐与行列增删）与代码块操作（语言切换、缩进、空块退格还原）。
  - 剪贴板 Markdown/HTML 导入导出、图片粘贴落盘到 `Asset Folder` vs `Workspace` 内相对引用、文档内查找替换与 `Outline` 实时同步。
  - 纯 Swift 词法高亮器对主流语言输出的可观察高亮片段验证。
- **原生集成测试接缝：`EditorCanvasHost` 与 `LeafDocument`（macOS App Target）**：仅覆盖纯 Swift 无法观察的 AppKit / macOS 原生行为，不重复测试 `LeafCore` 逻辑：
  - `FlowTextView` 与自定义 `NSTextLayoutFragment` 的排版几何回归（引用竖线、多级列表缩进、任务勾选框命中区与零重叠）。
  - 真实 AppKit `NSTextInputClient` IME 回调（`setMarkedText` → `insertText` → `unmarkText`）串联 `EditorSession` 的端到端测试。
  - `Flow Segment` 拆合以及与 `Heavy Block` 视图之间的响应链焦点切换。
  - `ImageIO` 下采样缓存的内存边界行为，以及 `NSDocument` 面对外部文件变更时的无冲突自动重载与冲突提示状态。
- **既有测试先例**：当前为全新绿地仓库，尚无既有测试代码；`LeafCore` 的 `EditorSession` 行为测试集将作为本仓库后续所有特性的测试先例。

## Out of Scope

- iOS / iPadOS 支持及任何跨平台 UI 抽象层。
- macOS 26 之前的旧系统兼容代码路径。
- 私有笔记数据库、专有文件格式、内置云同步或标签文库系统。
- Obsidian Live Preview / Bear 式的“光标移入即展开原始 Markdown 符号”模式。
- LaTeX 数学公式、Mermaid 图表、脚注、YAML Frontmatter 可视化编辑及内嵌原生 HTML 渲染。
- Typora 式的开放自定义 CSS 主题引擎。
- 针对几 MB、十万行级超大日志文件型 Markdown 的专项极限虚拟化优化。
- PDF / HTML 导出与跨 `Workspace` 全文索引检索（留待 v1.1）。

## Further Notes

- 关键领域术语以 [GLOSSARY.md](file:///Users/linq/Dev/Leaf/GLOSSARY.md) 为准；已沉淀的架构决策位于 `docs/adr/`（ADR-0001 至 ADR-0004）。
- **前置风险验证建议**：在全面铺开所有块类型与外壳功能前，先按约定做一个最小技术原型，专门验证三件最难返工的底层手感：`FlowTextView` 中 `NSTextLayoutFragment` 绘制引用块与嵌套列表的稳定性、真实中文 IME 与 `Input Rule` 的协作、以及插入/删除 `Heavy Block` 拆合 `Flow Segment` 时的 120Hz 动画与焦点衔接。
