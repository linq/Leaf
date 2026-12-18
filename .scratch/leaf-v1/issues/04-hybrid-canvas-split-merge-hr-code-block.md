# 04: 混合画布动态拆合段、分割线与围栏代码块 Heavy Block

**What to build:** 落地混合块级画布的动态段管理：在 `Flow Segment` 中间插入或删除 `Heavy Block` 时由 AST diff 确定性地拆分或合并相邻 `Flow Segment`，伴随 150ms 可随时打断的 Core Animation 过渡且绝不裁切文本行，并支持上下方向键单次按键跨段转移焦点。在此基础上交付分割线（`---` + 回车）和围栏代码块（```` ```lang ```` + 回车），提供内置纯 Swift 词法语法高亮、语言选择器和键盘流操作。

**Blocked by:** 01: 端到端贯通：打开、编辑与脏块保存本地 Document

**Status:** ready-for-agent

- [x] 在 `Flow Segment` 任意位置输入 `---` 回车创建分割线 `Heavy Block`，或输入 ```` ```语言名 ```` 回车创建围栏代码块 `Heavy Block`，画布自动拆分为「上流段 + 重块 + 下流段」并将焦点直接落入新建重块；删除重块时相邻上下 `Flow Segment` 自动合并回单个 TextKit 2 视图
- [x] 拆合段与块高度变化采用 150ms 物理微动效（随时可打断、绝不阻塞键盘输入，严格遵循系统 Reduce Motion 设置）；动画期间保持 `FlowTextView` 完整目标高度并在动画完成后刷新 TextKit 2 viewport，避免末行裁切
- [x] 上下方向键在 `Flow Segment` 或代码块的首行/末行按下时，第一次按键即顺畅转移焦点到相邻段或重块（单行代码块无需多按一次方向键）
- [x] 围栏代码块支持内置纯 Swift 词法高亮（覆盖 Swift、Python、JS/TS、Rust、Go、C/C++、JSON、YAML、Shell、SQL、HTML/CSS、Markdown）、右上角轻量语言选择器、可选行号、内部 `Tab` 缩进、`Cmd+Enter` 跳出到下方新段落、空代码块首行按退格键删除并合并相邻流段
- [x] 通过 `EditorSession` 测试覆盖动态拆合段投影、代码高亮输出、代码块编辑与 `Dirty Block` 序列化；通过 `EditorCanvasHost` 集成测试验证拆合段后的响应链焦点切换与无裁切排版

## Comments

- Prototype primary source archived on git branch `prototype/hybrid-canvas` (`Prototype-HybridCanvas/`). Verified findings: preserve full `FlowTextView` height during split/merge animations and call `textViewportLayoutController.layoutViewport()` after animation to prevent TextKit 2 bottom-line clipping; check first/last visual line before `super.moveUp`/`moveDown` for single-keypress exit on single-line code blocks.
- Implemented `.thematicBreak` and `.codeBlock(language:)` Heavy Blocks, deterministic `FlowSegment` ID reconciliation on split/merge, Enter-triggered `---` / ```` ```lang ```` Input Rules (with IME gating), code block editing / language switching / `Cmd+Enter` exit / empty-block backspace merge, backtick-safe fenced code Dirty-Block serialization, and a zero-dependency pure Swift UTF-16 lexical `SyntaxHighlighter` covering 15 languages in `LeafCore`.
- Implemented native AppKit `ThematicBreakView`, `CodeBlockView` / `CodeEditorTextView` (top-right language selector, aligned line-number gutter toggle, IME-safe editing & selection sync, `Tab` indentation, `Cmd+Enter` exit, empty backspace delete, single-keypress visual-line Up/Down exit), TextKit 2 first/last visual-line single-keypress navigation in `FlowTextView`, and dynamic hybrid `EditorCanvasHost` with 150ms interruptible Core Animation respecting Reduce Motion and preserving full `FlowTextView` height across split/merge/morph transitions.
- Verified with `swift test --package-path LeafCore` (35 tests across 4 suites) and `xcodebuild test` for `Leaf` (12 native integration tests), plus two-axis `code-review` (Standards & Spec) with all Spec findings and duplicated logic resolved.
