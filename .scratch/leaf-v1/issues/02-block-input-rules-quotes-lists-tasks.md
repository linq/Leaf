# 02: 块级 Input Rule、引用块、嵌套列表与任务勾选框

**What to build:** 在 `Rendered Mode` 的 `Flow Segment` 中交付完整的文本流块级写作体验：用户在行首输入 `# `..`###### `、`> `、`- `、`* `、`1. `、`- [ ] ` 或 `- [x] ` 时立即隐藏标记符号并原地渲染对应 `Block`，光标移回后符号始终保持隐藏；支持行首退格逐级退回、`Tab`/`Shift+Tab` 嵌套缩进、空列表/引用回车退出，以及点击左侧勾选框直接切换任务状态。

**Blocked by:** 01: 端到端贯通：打开、编辑与脏块保存本地 Document

**Status:** ready-for-agent

- [x] 行首输入 `# ` 至 `###### ` 隐藏 `#` 并原地渲染 H1–H6 标题；行首输入 `> ` 渲染引用块，在引用块内再次输入 `> ` 支持逐级嵌套
- [x] 行首输入 `- `、`* `、`1. ` 原地渲染无序或有序列表，回车自动延续列表（有序列表自动递增编号）；逐键输入 `- ` 转为无序列表后再输入 `[ ] ` 或 `[x] ` 时，原地升级为同缩进深度的任务列表项并隐藏 `[ ] `（整段粘贴 `- [ ] ` 同样生效）
- [x] 标题、引用块和列表项在行首按退格键时逐级降级或退回普通段落；列表项支持 `Tab` / `Shift+Tab` 增减嵌套深度；空引用或空列表项按回车退出回到普通段落
- [x] TextKit 2 `NSTextLayoutFragment` 在左侧缩进槽内绘制引用竖线（多行折行紧贴完整高度）、多级列表圆点/编号和任务勾选框，并向左扩展 `renderingSurfaceBounds` 防止图层裁切，确保标记绝不与首字重叠且点击勾选框仅在左侧选框区域触发（不误触首字）
- [x] 修改已有列表项并保存时，`Dirty Block` 序列化尽量沿用该列表原有的标记符号（如 `*` 或 `-`），未修改块仍逐字节保留
- [x] 通过 `EditorSession` 行为测试覆盖所有块级 `Input Rule`、嵌套升降级、任务切换与列表符号保真，通过 `EditorCanvasHost` 集成测试验证 `NSTextLayoutFragment` 排版几何与勾选框命中区无重叠

## Comments

- Prototype primary source archived on git branch `prototype/hybrid-canvas` (`Prototype-HybridCanvas/`). Verified findings: TextKit 2 `layoutFragmentFrame.origin.x` already includes `headIndent` (gutter decorations draw left of `textLeftX` and require expanding `renderingSurfaceBounds` leftward); key-by-key `- [ ] ` needs unordered-list → task promotion.
- Implemented structured blockquotes (including nested), unordered/ordered/nested lists, and task lists in `LeafCore` (`DocumentModel`, `SwiftMarkdownParser`, `DirtyBlockSerializer`, `BlockInputRules`, `EditorSession` with IME `isComposing` gating, CommonMark-valid nested ordered indent, ordered sibling renumbering, and original marker preservation).
- Implemented TextKit 2 `LeafTextLayoutFragment` gutter rendering and non-overlapping task checkbox hit-testing in `FlowTextView` + `EditorCanvasHost` (including trailing empty-line extra line fragment handling and positive-X anchoring).
- Verified with `swift test --package-path LeafCore` (23 tests across 2 suites) and `xcodebuild test` for `Leaf` (7 native integration tests), plus two-axis `code-review` (Standards & Spec) with all findings resolved.
