# 09: 剪贴板互通（Markdown、净化 HTML 与纯文本）

**What to build:** 打通 Leaf 与外部应用之间的高质量复制粘贴体验：在 `Rendered Mode` 复制时同时输出干净 Markdown 和 HTML，粘贴时自动把 Markdown 文本解析为渲染块或把网页 HTML 净化为 v1 支持的干净内容，同时提供显式纯文本粘贴。

**Blocked by:** 08: 字符级跨块 Document Selection 与全局 Undo/Redo

**Status:** ready-for-agent

- [ ] 对任意单段或跨块 `Document Selection` 执行 `Cmd+C` / `Cmd+X` 时，同时向系统剪贴板写入规范 Markdown（`public.utf8-plain-text`）与对应富文本（`public.html`），贴到终端/代码编辑器得到干净 Markdown，贴到邮件/备忘录/IM 保留排版
- [ ] 执行 `Cmd+V` 时，若剪贴板包含 Markdown 文本则自动解析并在当前位置渲染为对应 `Block` 与 `Inline Run`（必要时自动拆合 `Flow Segment`）；若来自网页 HTML 则按 v1 CommonMark + GFM 白名单净化并剥离无关样式后插入
- [ ] 执行 `Cmd+Shift+V` 时强制以纯文本插入当前位置，不解析 Markdown 或 HTML 样式
- [ ] 所有复制、剪切与粘贴操作均正确维护 `Dirty Block` 标记并支持单步全局 `Undo`/`Redo`
- [ ] 通过 `EditorSession` 行为测试覆盖跨块复制双格式输出、Markdown 粘贴解析、HTML 净化白名单、纯文本粘贴与撤销还原
