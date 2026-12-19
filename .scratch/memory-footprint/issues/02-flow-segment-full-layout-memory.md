# 02: 休眠窗口组件延迟加载、FlowTextView 排重与画布视口虚拟化

Status: ready-for-human

## 背景

在完成 01 之后，单窗口打开小文档和中等文档已降到 33–46 MB，但长文档仍明显超过 50 MB：

- `paras.md`（109 KB，800 块纯正文）：62 MB，加载峰值 105 MB
- `tables.md`（100 张 7×3 表格，12.5 KB）：85 MB，峰值 92 MB
- `big.md`（176 KB 混合文档，401 个 CanvasItem）：154 MB，峰值 160 MB

通过 `heap`、`MallocStackLogging` 与独立 AppKit 探针定位到四个剩余来源：

- 每个窗口在启动时就创建并挂载了休眠组件：`LeafWindowController.sidebarHostingView`（`NSHostingView<SidebarView>`，提前拉起 SwiftUI 与 AttributeGraph 约 4 MB）、`SourceModeEditorView`（休眠 `NSTextView`）、`FindReplaceBarView`（9 个隐藏控件）与 `ExternalChangeBannerView`。
- `FlowTextView.renderAttributedString` 在每块循环内执行 `output.string as NSString`，造成 O(N²) 整串复制，在 `paras.md` 上产生约 44 MB 临时 autorelease 对象并把峰值推到 105 MB；同时打开文档时对整段反复调用 `ensureLayout(for: documentRange)`（含 `rebuildCachedHeadingOffsets` 逐个标题触发）。
- `TableCellHostView` 仍为每个单元格持有独立的 `NSTextStorage`、`TableCellLayoutManager` 和 `NSTextContainer`（100 张表即 2100 套），且 100 张表全部挂载在视图树中，引入约 2800 个子视图和 CoreAutoLayout 的 O(N²) `_NSBitSetResize` 开销。
- 长文档在打开时把所有 `CanvasItem`（含几百个离屏 `FlowTextView`、`TableBlockView`、`CodeBlockView`）一次性挂载进 `documentContainer`。

## 改动

- 延迟创建休眠窗口组件：
  - `LeafWindowController` 仅在首次展开侧边栏时创建并挂载 `sidebarHostingView`。
  - `EditorCanvasHost` 将 `sourceEditorView`、`findReplaceBar`、`externalChangeBanner` 改为首次使用或访问时创建，被动路径（主题更新、清理、快捷键与菜单校验、清空查找高亮）不触发实例化。
- 修复 `FlowTextView` 拷贝与重复排版：
  - `renderAttributedString` 改用 `output.mutableString`，消除 O(N²) 字符串复制。
  - 初始化时延迟初始排版（`deferLayout: true`），缓存按宽度的 `computeRequiredHeight`，并为大纲偏移提供单次遍历的 `blockTopOffsets(for:)`。
- 表格共享文本测量栈：
  - `TableCellHostView` 改为共享单一主线程 `TableCellSharedTextEngine`（`NSTextStorage` + `TableCellLayoutManager` + `NSTextContainer`）并缓存单元格高度，不再为每个单元格保留一套 TextKit 1 对象。
- 视口虚拟化与超长正文段分块：
  - `EditorSession.partitionedBlocks()` 在连续正文块达到 40 块（优先在标题/段落边界，硬上限 56 块）时自动切分 `FlowSegment`，并让 `EditorCanvasHost` 在相邻正文块段之间沿用 `FlowTextView.collapsedParagraphSpacing` 保持行距一致。
  - `EditorCanvasHost` 在 `canvasItems.count > 12` 时启用视口虚拟化：只挂载可视区域上下预加载缓冲区内的视图与固定项（首项、选区/光标/第一响应者、浮层锚点、拖拽起点、以及自身已卸载离屏位图的 `ImageBlockView`）；离屏项通过估算与已测高度缓存维护 `itemFrames`，并在焦点、导航、大纲跳转、查找跳转、拖拽命中时按需 `ensureMountedView`；上方项高度修正时补偿滚动偏移避免画面跳动。
- 新增集成测试 `testDormantChromeIsLazyAndLargeDocumentVirtualizesOffscreenItems`。

## 验证与测量结果

测试：

- `swift test --package-path LeafCore`：84 tests in 13 suites 全部通过
- `xcodebuild test`（`LeafTests`）：45 tests 全部通过；万字技术文档测试 `deltaMount` 从 23.83 MB 降至 1.03 MB，`scrollP95 = 1.923 ms`（低于 8.33 ms）

Release 构建单窗口实测（关闭窗口恢复，打开文档 8 秒后用 `footprint` 读取 `phys_footprint`）：

| 文档 | 01 完成后单窗口 | 本次优化后 | 峰值 |
| --- | --- | --- | --- |
| `tiny.md`（3 行） | 33 MB | 26 MB | 26 MB |
| `code.md`（100 个代码块，26 KB） | 42 MB | 27 MB | 27 MB |
| `spec.md`（18 KB 纯文本） | 41 MB | 32 MB | 32 MB |
| `tables.md`（100 张 7×3 表，12.5 KB） | 85 MB | 33 MB | 33 MB |
| `paras.md`（109 KB，800 块正文） | 62 MB（峰值 105） | 35 MB | 35 MB |
| `README.md`（含 2100×1440 截图） | 46 MB | 39 MB | 39 MB |
| `big.md`（176 KB 混合，401 项） | 154 MB | 41 MB | 41 MB |
| `huge-prose.md`（549 KB，4000 块正文） | 未测 | 48 MB | 52 MB |

## 边界与仍可能超过 50 MB 的场景

- 文档视口内同时展示多张高分辨率图片时（ImageIO LRU 缓存上限 32 MB，外加 Core Animation 纹理），总内存仍可能高于 50 MB。
- 同时打开多个标签页或窗口、或在多个窗口展开侧边栏与源码模式时，内存会按窗口累加。
- 超过约 600 KB–1 MB 的超大单文件，仅 `LeafCore` 模型与原文缓冲区就会占去 20 MB 以上。

## Comments
