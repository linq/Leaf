# 06: 本地/网络图片 Heavy Block、Asset Folder 与 ImageIO 下采样缓存

**What to build:** 在 `Rendered Mode` 中原地渲染本地相对路径和网络图片 `Heavy Block`，提供基于 `ImageIO` 显示尺寸下采样与严格内存上限的 LRU 缓存以保证图文混排极低内存占用；支持粘贴截图和拖拽图片自动按规则归档到 `Asset Folder` 或直接相对引用，并通过轻量上下文微条原地修改图片属性。

**Blocked by:** 04: 混合画布动态拆合段、分割线与围栏代码块 Heavy Block

**Status:** ready-for-agent

- [x] `Rendered Mode` 原地渲染本地相对路径图片与网络图片（异步拉取、支持取消与加载失败占位提示），点击图片选中后在边缘浮现轻量上下文微条，支持修改 alt 说明、图片路径、显示缩放比例或删除图片（删除后自动合并相邻 `Flow Segment`）
- [x] 从剪贴板粘贴截图或从当前 `Workspace` 外拖入图片时，通过 `AssetStore` 自动保存到当前 `Document` 同级的 `Asset Folder`（`./assets/`）并以相对路径插入；从当前 `Workspace` 内已有路径拖入的图片直接生成相对路径引用，不重复复制
- [x] 本地与网络图片解码统一经由 `ImageIO` 按实际显示像素尺寸（含屏幕缩放因子）下采样，存入带严格内存字节上限的 LRU 缓存，避免多张高分辨率截图拉高常驻内存
- [x] 图片块支持键盘焦点穿越、退格删除并纳入 `Dirty Block` 序列化
- [x] 通过 `EditorSession`（注入内存 `AssetStore`）测试覆盖粘贴落盘、`Workspace` 内相对引用与图片属性编辑；通过 `EditorCanvasHost` 集成测试验证 `ImageIO` 下采样尺寸与缓存内存上限淘汰行为

## Comments

- Implemented `ImageData` and `.image(ImageData)` Heavy Block in `LeafCore`, standalone image parsing in `SwiftMarkdownParser`, CommonMark-safe `DirtyBlockSerializer` output (escaping `[`, `]`, trailing `\`, and angle-bracketing whitespace/paren paths), lightweight Enter-triggered standalone image Input Rule in `BlockInputRules` (IME-gated, preserving ADR-0004's parser boundary), `workspaceURL` tracking, `insertImage`, `insertPastedImage`, `insertDroppedImage` (Workspace-internal relative path without copying vs external copy into `Asset Folder`), `updateImage`, and image keyboard traversal/deletion in `EditorSession+Image.swift`.
- Implemented `ImageIODownsampler` (EXIF-aware, display-pixel width & max-height bounded without upscaling), strict byte-bounded `DownsampledImageLRUCache`, cancellable `ImageAssetPipeline` (propagating cancellation into background file reads and ImageIO decoding via `withTaskCancellationHandler`), and shared `ImagePasteboard` helper in `Leaf/ImageAssetPipeline.swift`.
- Implemented native AppKit `ImageBlockView` (selection ring, floating edge micro-bar with scale presets/edit/delete, loading and failed-with-retry placeholders, `viewDidChangeBackingProperties()` dynamic re-downsampling, keyboard traversal `↑`/`↓`/`Backspace`/`Cmd+Enter`) and SwiftUI `ImagePropertiesPopoverView` (`ImagePopoverView.swift`), wired into `EditorCanvasHost` and `FlowTextView` for screenshot paste and drag-and-drop.
- Verified with `swift test --package-path LeafCore` (46 tests across 6 suites) and `xcodebuild test` for `Leaf` (17 native integration tests), plus two-axis `code-review` (Standards & Spec) with all ADR-0004, glossary, cancellation propagation, portrait height-cap, alt-text escaping, and no-op save dirtying findings fixed and covered by regression tests.
