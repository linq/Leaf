# 01: 端到端贯通：打开、编辑与脏块保存本地 Document

**What to build:** 搭建可运行的 macOS 26 原生应用骨架与纯 Swift 核心引擎模块 `LeafCore`，让用户可以从访达或应用内打开本地 `.md` `Document`（支持原生多窗口与标签页、无常驻格式化工具栏的干净画布），在 `Rendered Mode` 的 TextKit 2 `Flow Segment` 中查看和编辑段落与标题，并将修改以 `Dirty Block` 策略保存回磁盘（未改动块逐字节保留原始 Markdown）。同时建立 `EditorSession`（注入内存 `AssetStore` 适配器）和 `EditorCanvasHost` / `LeafDocument` 两处核心测试接缝。

**Blocked by:** None (can start immediately)

**Status:** ready-for-agent

- [x] 独立构建纯 Swift 核心包 `LeafCore`（依赖 `swift-markdown` 并封装在内部解析协议后）与接入它的 macOS 26+ 原生应用工程，应用启动默认呈现无常驻工具栏的画布界面，支持 macOS 原生多窗口与标签页
- [x] 通过 `NSDocument` 打开任意本地 `.md` `Document`，将段落与各级标题渲染在 TextKit 2 `Flow Segment` 中，支持直接编辑文字与创建新段落
- [x] 保存 `Document` 时仅重序列化已修改的 `Dirty Block`，未修改的顶层 `Block` 保持与原文件逐字节一致（不产生多余 diff）
- [x] 建立 `EditorSession` 主测试接缝与内存版 `AssetStore` 适配器，覆盖打开、段落/标题编辑与 `Dirty Block` 往返保存保真行为测试
- [x] 建立 `EditorCanvasHost` 与 `LeafDocument` 原生集成测试接缝，验证基础打开、输入与保存链路跑通

## Comments

- Implemented `LeafCore` standalone Swift package (`EditorSession`, `AssetStore`/`InMemoryAssetStore`, internal `MarkdownParsing`/`SwiftMarkdownParser`, `DirtyBlockSerializer`) and macOS 26+ `Leaf.xcodeproj` (`LeafDocument`, `EditorCanvasHost`, `FlowTextView` on TextKit 2, `LeafWindowController`, `LeafApp`).
- Verified with `swift test` in `LeafCore` (9 tests) and `xcodebuild test` for `Leaf` (5 native integration tests).
