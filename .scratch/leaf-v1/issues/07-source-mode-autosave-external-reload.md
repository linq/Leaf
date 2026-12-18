# 07: Source Mode 切换、原生自动保存与外部文件变更处理

**What to build:** 让用户在 `Rendered Mode` 与 `Source Mode` 之间随时带柔和过渡切换以直接检视或编辑原始 Markdown 源码，并启用完整的 macOS 原生 `NSDocument` 自动保存与外部磁盘变更协调（无冲突自动重载、有冲突顶部轻提示），确保与 Git 及其他编辑器安全协作。

**Blocked by:** 01: 端到端贯通：打开、编辑与脏块保存本地 Document, 04: 混合画布动态拆合段、分割线与围栏代码块 Heavy Block

**Status:** ready-for-agent

- [ ] 支持快捷键一键在 `Rendered Mode` 与 `Source Mode` 之间带 150ms 柔和交叉淡入淡出切换（遵循 Reduce Motion）；`Source Mode` 使用内置纯 Swift 词法高亮器为 Markdown 源码提供轻量着色
- [ ] 从 `Rendered Mode` 切到 `Source Mode` 时展示与当前 `Dirty Block` 序列化一致的准确源码；从 `Source Mode` 切回 `Rendered Mode` 时重新解析文档、刷新每个顶层 `Block` 的原始源码切片并清空脏标记
- [ ] 基于 `NSDocument` 开启静默自动保存与系统版本历史支持
- [ ] 当磁盘上的 `.md` 文件被外部程序（如 `git checkout` 或其他编辑器）修改时：若当前窗口无未保存改动则静默自动重载并尽量保持滚动与选区位置；若存在未保存冲突则在画布顶部展示非阻塞轻提示，允许用户选择「加载磁盘版本」或「保留当前编辑」
- [ ] 通过 `EditorSession` 测试覆盖双模式切换往返与源码切片刷新；通过 `LeafDocument` 集成测试覆盖外部修改的无冲突静默重载与有冲突提示状态
