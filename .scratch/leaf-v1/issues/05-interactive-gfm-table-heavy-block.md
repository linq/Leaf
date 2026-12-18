# 05: 交互式 GFM 表格 Heavy Block

**What to build:** 在混合块级画布中交付 Typora 手感的原生交互式 GFM 表格 `Heavy Block`：支持通过输入或快捷键原地创建表格，提供全键盘单元格导航、末格自动增行、单元格内行内样式、悬停/聚焦极简微条调整行列与对齐，以及不破坏未改动块的 GFM 表格序列化。

**Blocked by:** 04: 混合画布动态拆合段、分割线与围栏代码块 Heavy Block

**Status:** ready-for-agent

- [x] 输入 `| 列1 | 列2 |` 回车或按 `Cmd+Option+T` 拆分当前 `Flow Segment` 并原地创建原生 GFM 表格 `Heavy Block`，视觉行序自上而下（表头位于顶部，数据行依次向下排列）
- [x] 表格内 `Tab` / `Shift+Tab` 顺序切换单元格，在最后一个单元格按 `Tab` 平滑追加新行并聚焦首格；按 `Cmd+Enter`（在响应链中稳定拦截）跳出表格并在下方聚焦或新建段落；首行按 `↑` 或末行按 `↓` 顺畅跨出到相邻段
- [x] 表格单元格内部支持粗体、斜体、行内代码和链接等 `Inline Run` 样式，并遵循中文 IME 保护规则
- [x] 悬停或聚焦表格时在顶部浮现极简操作微条，支持增删行、增删列、切换当前列的左/中/右对齐以及删除整表（删除后自动合并相邻 `Flow Segment`）
- [x] 表格增删行或切换对齐时增量复用现有单元格/行视图，避免整表销毁重建造成的内存尖峰；保存时仅将改动过的表格 `Dirty Block` 输出为规范 GFM 表格
- [x] 通过 `EditorSession` 与 `EditorCanvasHost` 测试覆盖表格创建、键盘导航、末格增行、`Cmd+Enter` 跳出、对齐与 GFM 序列化

## Comments

- Prototype primary source archived on git branch `prototype/hybrid-canvas` (`Prototype-HybridCanvas/`). Verified findings: table grid container must be flipped (`isFlipped = true`) so row 0 headers render at the top; intercept `Cmd+Enter` via `performKeyEquivalent`; reuse row/cell views incrementally instead of rebuilding the full grid on every mutation.
- Implemented `TableData`, `TableCell`, `TableColumnAlignment`, `TableCellCoordinate`, `TableCellSelection`, `TableNavigationResult`, and `.table(TableData)` Heavy Block in `LeafCore`, along with `SwiftMarkdownParser` GFM table parsing, pipe-escaping canonical GFM `DirtyBlockSerializer` output, Enter-triggered `| 列1 | 列2 |` Input Rule (IME-gated, preserving inline runs in headers), `insertTable` (`Cmd+Option+T`) with clean boundary separation, full cell navigation (`Tab`/`Shift+Tab`/last-cell auto-row/`Cmd+Enter` focus-or-create below/`↑`/`↓`), row/column/alignment mutations, and cell-level `InlineRun` Input Rules, IME protection, and link editing in `EditorSession+Table.swift`.
- Implemented native AppKit `TableBlockView`, `TableRowView`, `TableCellTextView`, and `TableCellLayoutManager` (`isFlipped = true` top-down row order, incremental row/cell view reuse on add/delete/alignment mutations, inline code rounded pill drawing, `NSTextInputClient` IME gating, hover/focus minimalist top micro-bar, `performKeyEquivalent` interception for standard and numeric-keypad `Cmd+Enter` plus `Cmd+Option+T`, visual-line `↑`/`↓` cross-segment focus transfer, and SwiftUI `LinkPopoverView` integration inside cells).
- Verified with `swift test --package-path LeafCore` (41 tests across 5 suites) and `xcodebuild test` for `Leaf` (14 native integration tests), plus two-axis `code-review` (Standards & Spec) with all Spec bugs and ADR/duplication findings resolved and covered by regression tests.
