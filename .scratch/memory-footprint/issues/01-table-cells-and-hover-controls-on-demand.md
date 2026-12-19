# 01: 表格单元格编辑器与悬停控件按需创建

Status: ready-for-human

## 背景

用户反馈打开一个 Markdown 文档就占 200 MB 内存。按文档内容拆开测量（Release 构建，关闭窗口恢复，phys_footprint）后发现，内存随表格、代码块数量线性增长：100 张 7×3 小表（12.5 KB）就占 283 MB。

用 `MallocStackLogging` 加 `heap` 和独立的 AppKit 探针程序确认了原因：

- 在 macOS 26/27 上，每个 `NSTextView` 在 init 时安装约 15 个手势识别器（点击、按压、拖拽、Immediate Action 等），单个视图约 70 KB，和 TextKit 1/2、是否进窗口无关。SDK 中没有公开开关可以关闭。
- 原实现每个表格单元格一个 `TableCellTextView`，100 张小表即 2100 个 `NSTextView`。
- 每个 `NSButton` / `NSPopUpButton` 隐藏状态下也约 50–55 KB。每张表常驻 8 个按钮和 1 个分段控件，每个代码块常驻 1 个语言弹出菜单和 1 个按钮。
- 打开文档时一次性创建这些视图，产生约 90 MB 的临时 autorelease 页和上万个临时计时器。这部分释放后，malloc 页仍计入进程 footprint。

## 改动

- 新增 `TableCellHostView`：用自己的 TextKit 1 栈绘制单元格文字，负责测高、命中测试、查找高亮。只有在聚焦、点击或调用 `cellView(at:)` 时才创建 `TableCellTextView`。表格失去焦点后，释放不在编辑、也不在输入法组字的编辑器。
- 只读的几何查询改用 `cellHost(at:)`，避免为测量而创建编辑器（`EditorCanvasHost+SelectionAndUndo` 的表格内拖选）。
- 表格工具栏控件移到 `TableToolbarControls`，显示时创建，隐藏动画结束后释放。对外保留原有属性名，访问时才创建。
- 代码块头部控件移到 `CodeBlockHeaderControls`，显示时创建，隐藏 1 秒后在 default run loop 模式下释放，避免在语言菜单展开期间拆除。
- 新增集成测试 `testTableCellEditorsAndHoverControlsAreCreatedOnDemandAndReleasedOnBlur`。

## 测量结果

同一测量脚本（先启动空进程再打开文件，等待 12 秒后读 phys_footprint）：

- tiny.md（3 行）：42 MB，改动前后相同
- tables.md（100 张表）：283 MB → 98 MB
- code.md（100 个代码块）：79 MB → 52 MB
- big.md（176 KB 混合文档）：380 MB，加载峰值 404 MB → 171 MB，峰值 174 MB
- README.md：70 MB → 66 MB

## 未覆盖的部分

- 显示态单元格不注册拖放类型，拖入文件落到画布处理；显示态的无障碍信息只暴露为静态文本。
- HTML 块（源码编辑器和预览各一个 `NSTextView`，外加一个按钮）和图片块（3 个常驻按钮）没有做同样的处理。

## Comments

- 2026-12-19 用户反馈：直接双击未聚焦的单元格只放置光标，不选中词。原因是第一次点击落在显示态的 `TableCellHostView` 上，并在这次点击里创建编辑器，新编辑器的手势识别器只收到第二下点击。修复分两部分：每个单元格加悬停跟踪区，指针移入时就创建编辑器、移出时释放（第一响应者、输入法组字中、按住鼠标拖动时不释放），这样真实点击都由 NSTextView 接收；`TableCellTextView` 在没收到过单击的情况下收到双击或三击时，手动按词或段落选中。新测试覆盖了悬停创建与释放，以及第一下落在显示态时的双击选词。临时关掉补选逻辑后，该测试在 NSTextView 的鼠标跟踪循环里挂起，说明测试能区分修复前后。
