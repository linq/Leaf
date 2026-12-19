# 07: Source Mode 切换、原生自动保存与外部文件变更处理

**What to build:** 让用户在 `Rendered Mode` 与 `Source Mode` 之间随时带柔和过渡切换以直接检视或编辑原始 Markdown 源码，并启用完整的 macOS 原生 `NSDocument` 自动保存与外部磁盘变更协调（无冲突自动重载、有冲突顶部轻提示），确保与 Git 及其他编辑器安全协作。

**Blocked by:** 01: 端到端贯通：打开、编辑与脏块保存本地 Document, 04: 混合画布动态拆合段、分割线与围栏代码块 Heavy Block

**Status:** ready-for-agent

- [x] 支持快捷键一键在 `Rendered Mode` 与 `Source Mode` 之间带 150ms 柔和交叉淡入淡出切换（遵循 Reduce Motion）；`Source Mode` 使用内置纯 Swift 词法高亮器为 Markdown 源码提供轻量着色
- [x] 从 `Rendered Mode` 切到 `Source Mode` 时展示与当前 `Dirty Block` 序列化一致的准确源码；从 `Source Mode` 切回 `Rendered Mode` 时重新解析文档、刷新每个顶层 `Block` 的原始源码切片并清空脏标记
- [x] 基于 `NSDocument` 开启静默自动保存与系统版本历史支持
- [x] 当磁盘上的 `.md` 文件被外部程序（如 `git checkout` 或其他编辑器）修改时：若当前窗口无未保存改动则静默自动重载并尽量保持滚动与选区位置；若存在未保存冲突则在画布顶部展示非阻塞轻提示，允许用户选择「加载磁盘版本」或「保留当前编辑」
- [x] 通过 `EditorSession` 测试覆盖双模式切换往返与源码切片刷新；通过 `LeafDocument` 集成测试覆盖外部修改的无冲突静默重载与有冲突提示状态

## Comments

- Implemented `Source Mode` state, `setMode(_:)`, `toggleMode()`, `updateSourceText(_:)`, `sourceHighlightSpans()`, and structural `SelectionSnapshot` (`.text` / `.tableCell`) capture/restore in `LeafCore` (`EditorSession+SourceMode.swift`, `EditorSession.swift`, `DocumentModel.swift`), plus fenced-code-aware Markdown lexical highlighting in `SyntaxHighlighter.swift`.
- Implemented `SourceModeEditorView` (monospaced plain-text `NSTextView` with IME-safe in-place Markdown lexical coloring), `ExternalChangeBannerView` (compact non-blocking top banner with 「加载磁盘版本」 and 「保留当前编辑」), and 150ms interruptible crossfade mode switching (`Cmd+/` + `View > Source Mode`, honoring Reduce Motion and IME composition safety) in `EditorCanvasHost`, `LeafWindowController`, and `LeafApp`.
- Enabled macOS native `autosavesInPlace` and `preservesVersions` in `LeafDocument`, extracted `ExternalDocumentWatcher` (`DispatchSourceFileSystemObject` on parent directory), coordinated `NSFilePresenter` (`presentedItemDidChange()`) and window activation checks with `writeSafely(to:ofType:for:)` safe-save bookkeeping, silent auto-reload preserving viewport scroll and range/table-cell selections without stealing focus, deferred implicit autosave while a conflict is unresolved, and 「加载磁盘版本」 / 「保留当前编辑」 resolution actions.
- Verified with `swift test --package-path LeafCore` (51 tests in 7 suites) and `xcodebuild test` for `Leaf` (20 native integration tests), plus two-axis `code-review` (Standards & Spec) with all safe-save temp-URL, range-selection/focus/animation preservation, IME `Cmd+/` gating, glossary terminology, and helper extraction findings fixed and covered by regression tests.
