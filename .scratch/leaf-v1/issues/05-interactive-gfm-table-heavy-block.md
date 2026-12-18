# 05: 交互式 GFM 表格 Heavy Block

**What to build:** 在混合块级画布中交付 Typora 手感的原生交互式 GFM 表格 `Heavy Block`：支持通过输入或快捷键原地创建表格，提供全键盘单元格导航、末格自动增行、单元格内行内样式、悬停/聚焦极简微条调整行列与对齐，以及不破坏未改动块的 GFM 表格序列化。

**Blocked by:** 04: 混合画布动态拆合段、分割线与围栏代码块 Heavy Block

**Status:** ready-for-agent

- [ ] 输入 `| 列1 | 列2 |` 回车或按 `Cmd+Option+T` 拆分当前 `Flow Segment` 并原地创建原生 GFM 表格 `Heavy Block`，视觉行序自上而下（表头位于顶部，数据行依次向下排列）
- [ ] 表格内 `Tab` / `Shift+Tab` 顺序切换单元格，在最后一个单元格按 `Tab` 平滑追加新行并聚焦首格；按 `Cmd+Enter`（在响应链中稳定拦截）跳出表格并在下方聚焦或新建段落；首行按 `↑` 或末行按 `↓` 顺畅跨出到相邻段
- [ ] 表格单元格内部支持粗体、斜体、行内代码和链接等 `Inline Run` 样式，并遵循中文 IME 保护规则
- [ ] 悬停或聚焦表格时在顶部浮现极简操作微条，支持增删行、增删列、切换当前列的左/中/右对齐以及删除整表（删除后自动合并相邻 `Flow Segment`）
- [ ] 表格增删行或切换对齐时增量复用现有单元格/行视图，避免整表销毁重建造成的内存尖峰；保存时仅将改动过的表格 `Dirty Block` 输出为规范 GFM 表格
- [ ] 通过 `EditorSession` 与 `EditorCanvasHost` 测试覆盖表格创建、键盘导航、末格增行、`Cmd+Enter` 跳出、对齐与 GFM 序列化

## Comments

- Prototype primary source archived on git branch `prototype/hybrid-canvas` (`Prototype-HybridCanvas/`). Verified findings: table grid container must be flipped (`isFlipped = true`) so row 0 headers render at the top; intercept `Cmd+Enter` via `performKeyEquivalent`; reuse row/cell views incrementally instead of rebuilding the full grid on every mutation.
