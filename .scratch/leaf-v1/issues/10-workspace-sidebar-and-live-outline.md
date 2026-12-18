# 10: Workspace 目录树侧边栏与实时 Outline 导航

**What to build:** 为画布优先的窗口补上按需滑出的轻量 SwiftUI 侧边栏，让用户可以打开本地文件夹作为 `Workspace` 浏览并切换 `.md` `Document`，并随时通过实时派生的 `Outline` 标题大纲平滑滚动跳转到文档任意章节。

**Blocked by:** 02: 块级 Input Rule、引用块、嵌套列表与任务勾选框

**Status:** ready-for-agent

- [ ] 侧边栏默认收起保持画布极简，支持快捷键或按钮以 150ms 弹性动效展开/收起（遵循 Reduce Motion），并在「文件树」与「大纲」视图间切换
- [ ] 用户可选择本地文件夹作为 `Workspace`，侧边栏展示过滤后的 `.md` 文件目录树，支持展开/折叠子目录、快速切换打开 `Document` 并感知目录内文件新增或删除
- [ ] `Outline` 由当前 `Document` 的 H1–H6 标题 `Block` 实时派生，增删改标题时即时更新；点击大纲条目平滑滚动画布并将光标定位到对应标题，同时随阅读滚动高亮当前所在章节
- [ ] 通过 `EditorSession` 测试覆盖标题增删改与 `Outline` 层级实时同步
