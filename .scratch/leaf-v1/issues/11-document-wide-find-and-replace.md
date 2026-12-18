# 11: 文档内查找与替换（跨流段与重块）

**What to build:** 提供覆盖整篇 `Document`（包括所有 `Flow Segment`、围栏代码块和表格单元格）的文档内查找与替换能力，让用户按 `Cmd+F` / `Cmd+Option+F` 即可高亮所有命中项、平滑跳转定位并执行单条或全部替换。

**Blocked by:** 04: 混合画布动态拆合段、分割线与围栏代码块 Heavy Block, 05: 交互式 GFM 表格 Heavy Block, 08: 字符级跨块 Document Selection 与全局 Undo/Redo

**Status:** ready-for-agent

- [ ] `Cmd+F` 呼出顶部轻量查找浮条，`Cmd+Option+F` 展开替换栏，`Esc` 关闭浮条并恢复画布焦点
- [ ] 查找结果按文档顺序统一覆盖全部 `Flow Segment`、代码块与表格单元格，高亮所有匹配项并突出显示当前命中项，支持 `Enter` / `Shift+Enter`（`Cmd+G` / `Cmd+Shift+G`）上下循环跳转并自动滚动到视野内
- [ ] 支持单条替换与全部替换（支持区分大小写开关），替换后正确标脏受影响的 `Dirty Block` 且全部替换可单步 `Cmd+Z` 整体撤销
- [ ] 通过 `EditorSession` 测试覆盖跨 `Flow Segment`、表格单元格与代码块的查找顺序、单条替换、全部替换与撤销还原
