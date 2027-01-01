# 01: 独立写作模式：打字机模式与段落聚焦

**What to build:** 在 Leaf 中提供两个相互独立、可自由叠加的写作模式全局开关——打字机模式（`⌃⌘T`）与段落聚焦（`⌘⇧F`），均仅在 `Rendered Mode` 生效并持久化到用户偏好中。开启打字机模式后，键盘驱动的折叠光标移动平滑保持在视口中线，鼠标点击、选区和中文 IME 组字期间绝不跳动，滚轮手动滚动打断后不自动拉回，且仅在文档末尾保留半屏空白；开启段落聚焦后，当前活动 `Block` 之外的所有正文与重块元素统一降至 `0.3` 透明度，跨块 `Document Selection` 覆盖的全部 `Block` 保持完全清晰。

**Blocked by:** None (can start immediately)

**Status:** ready-for-agent

- [ ] `EditorPreferences` 新增 `typewriterModeEnabled` 与 `paragraphFocusEnabled` 两个独立布尔字段（默认均为 `false`），支持向后兼容解码历史偏好数据，并经由 `AppearanceSettingsStore` 持久化且同步通知所有已打开窗口
- [ ] View 菜单提供“打字机模式”（`⌃⌘T`）与“段落聚焦”（`⌘⇧F`）两个独立勾选菜单项，两个开关互不依赖、可单独启用或同时叠加，切入 `Source Mode` 时自动停用且切回 `Rendered Mode` 后恢复生效
- [ ] 打字机模式开启时，仅在文档容器底部动态保留半个视口高度的留白使末行可停在中线，文档开头不添加额外顶部留白；仅由键盘驱动的折叠光标揭示（输入、回车、删除、方向键、查找跳转、粘贴、`Input Rule` 与 `Undo`/`Redo`）触发居中滚动
- [ ] 打字机模式严格遵守不打扰边界：鼠标单击、拖拽选区、非折叠 `Document Selection`、真实 `NSTextInputClient` IME 组合态期间以及高度超过视口的单个目标块均不触发居中；滚轮/触控板手动滚动立即打断动画并保持滚动位置，直到下一次键盘移动光标再重新居中；窗口缩放或侧边栏切换仅在原先已居中时保持中线位置
- [ ] 段落聚焦开启时，对非活动 `Block` 在 `Flow Segment`（经自定义 `NSTextLayoutFragment` 图形上下文统一降透明，覆盖文字、行内代码胶囊、引用竖线、标题下划线和任务勾选框）与 `Heavy Block` 视图上统一施加 `0.3` 透明度；跨块 `Document Selection` 覆盖的所有 `Block` 均保持完全不透明；上下文浮层与微条不受弱化影响
- [ ] 打字机平滑居中（120–180ms 缓出、可被新键入即时打断、超出一屏远跳直接到位）与段落聚焦切换（150ms 缓出）均严格遵循系统“减弱动态效果”设置，开启时无动画立即到位
- [ ] 通过 `EditorPreferences` 单元测试与 `EditorCanvasHost`（配合 `AppearanceSettingsStore` 与真实 IME 回调）的 macOS 集成测试覆盖全部边界，且 `swift test` 与 `xcodebuild test` 全部通过
