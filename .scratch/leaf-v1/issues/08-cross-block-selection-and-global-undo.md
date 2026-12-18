# 08: 字符级跨块 Document Selection 与全局 Undo/Redo

**What to build:** 让混合块级画布用起来像一整篇连续文档：支持鼠标拖选、键盘 `Shift+上下方向键` 与 `Cmd+A` 形成跨越多个 `Flow Segment` 和 `Heavy Block` 的字符级 `Document Selection`，支持精准跨块删除并自然合并首尾文本块，并将所有跨段、块转换、重块修改与流段拆合操作统一纳入文档级全局 `Undo`/`Redo` 历史。

**Blocked by:** 02: 块级 Input Rule、引用块、嵌套列表与任务勾选框, 03: 行内 Input Rule、中文 IME 保护与链接上下文浮层, 04: 混合画布动态拆合段、分割线与围栏代码块 Heavy Block, 05: 交互式 GFM 表格 Heavy Block, 06: 本地/网络图片 Heavy Block、Asset Folder 与 ImageIO 下采样缓存

**Status:** ready-for-agent

- [ ] 鼠标拖选或 `Shift+上下方向键` 跨越任意多个 `Flow Segment` 与 `Heavy Block` 时，实时呈现连续跨段高亮选区（图片和分割线按原子块整体高亮，表格内部支持单元格选区、选区跨出表格时按整表高亮）；`Cmd+A` 选中整篇 `Document`
- [ ] 对跨块 `Document Selection` 按退格、删除或直接键入新文字时，精准裁切首尾文本块、删除中间被跨越的块，并在首尾类型兼容时自动合并为连续文本块（若中间 `Heavy Block` 被移除则自动合并相邻 `Flow Segment`）
- [ ] 全局 `Undo`（`Cmd+Z`）与 `Redo`（`Cmd+Shift+Z`）统一记录并精确还原正文编辑、`Input Rule` 块/行内转换、表格行列与单元格改动、代码块与图片增删、流段拆合以及跨块删除前后的 `Document Selection` 与焦点位置
- [ ] 通过 `EditorSession` 行为测试充分覆盖跨流段与跨重块选区、删除合并以及连续多步 `Undo`/`Redo` 状态一致性；通过 `EditorCanvasHost` 集成测试验证鼠标跨段拖选与撤销后的焦点恢复
