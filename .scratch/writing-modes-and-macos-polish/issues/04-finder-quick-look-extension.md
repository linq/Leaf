# 04: Finder Quick Look 扩展与共享预览渲染

**What to build:** 为 Leaf 增加嵌入主应用包的 macOS Finder Quick Look 扩展，让用户在访达选中任意本地 `.md` `Document` 按空格键时，无需启动主应用即可看到与 Leaf 浅色/深邃暗色配色一致、带代码语法高亮、GFM 表格样式和紧凑 Front Matter 摘要的渲染预览，并通过读取上限、图片体积预算和读图超时降级机制保证预览瞬时呈现且绝不卡死。

**Blocked by:** 02: YAML Front Matter 最小行改写与按需属性区

**Status:** ready-for-agent

- [ ] `LeafCore` 提供纯 Swift 只读 Quick Look 预览渲染入口，复用既有 `MarkdownParsing`（含剥离后的 Front Matter）、`SyntaxHighlighter` 与 HTML 序列化能力输出自包含单页 HTML，内联精简样式并通过 `prefers-color-scheme: dark` 自动适配 Leaf 浅色与深邃暗色配色
- [ ] 预览渲染严格执行内容安全与资源预算：正文最大读取上限 1 MiB（超长时在换行边界截断并显示省略标记）；过滤原始 HTML 中的 `<script>` 标签与内联事件处理器且禁止加载远程外链；本地相对路径图片内联为 Data URL 并受单页 32 MiB 总预算约束，超预算、越界或缺失图片退化为显示替代文本或文件名
- [ ] 预览渲染内置限时降级机制：读取关联图片设定短时超时（默认 250ms），当系统沙盒目录权限等待或慢速卷导致读图阻塞超过阈值时，立即降级返回无图 HTML 预览，全程只读不向磁盘写入任何文件
- [ ] 在 Xcode 工程新增 macOS 26+ Quick Look Preview Extension 目标（基于 `QLPreviewProvider` 返回 `.html` 类型的 `QLPreviewReply`），支持常见 Markdown 文件扩展名与内容类型，嵌入主应用 `PlugIns` 目录并保持 Apple Silicon + Intel 通用架构与主应用版本同步
- [ ] 扩展目标本身保持极薄，仅将预览请求转发给共享渲染入口；验证主应用构建、既有发布打包脚本以及深度代码签名校验（`codesign --verify --deep --strict`）全部通过
- [ ] 在 `LeafCore` 测试覆盖 GFM 渲染、代码高亮、Front Matter 摘要、浅深色样式、1 MiB 截断、图片内联与 32 MiB 预算降级、脚本过滤以及限时超时降级行为，且 `swift test` 与 `xcodebuild test` 全部通过
