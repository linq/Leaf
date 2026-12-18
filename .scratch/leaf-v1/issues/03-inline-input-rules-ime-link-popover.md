# 03: 行内 Input Rule、中文 IME 保护与链接上下文浮层

**What to build:** 让用户在 `Rendered Mode` 正文中输入行内 Markdown 语法时即时隐藏标记符号并渲染对应 `Inline Run` 样式，且在中文/日文输入法（IME）拼音选词过程中绝不误触发；用户点击链接或按 `Cmd+K` 时通过轻量上下文浮层原地编辑链接文字与地址，无需切回 `Source Mode`。

**Blocked by:** 01: 端到端贯通：打开、编辑与脏块保存本地 Document

**Status:** ready-for-agent

- [ ] 输入成对的 `**粗体**`、`*斜体*`、`~~删除线~~`、`` `行内代码` ``（带圆角浅底色）及 `[文字](地址)` 后，闭合符号输入完成即隐藏标记并原地渲染，光标落于渲染片段之后且后续继续键入自动恢复普通正文样式
- [ ] 光标移回已渲染的行内样式或链接内部编辑文字时，不重新展开原始标记符号
- [ ] 通过 AppKit `NSTextInputClient` 将组合态（marked text）同步至 `EditorSession`，确保中文/日文 IME 组合输入期间所有块级与行内 `Input Rule` 严格挂起，仅在确认提交后判定触发
- [ ] 点击已渲染链接或使用 `Cmd+K` 时，在链接下方弹出轻量 SwiftUI 上下文浮层，支持查看、修改链接文字与 URL、移除链接或打开目标地址
- [ ] 通过 `EditorSession` 行为测试覆盖全部行内 `Input Rule`、输入法组合态抑制与提交后触发、以及链接编辑后的 `Dirty Block` 序列化；通过 `EditorCanvasHost` 集成测试验证真实 `setMarkedText` → `insertText` → `unmarkText` 流转
