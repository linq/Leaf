# 12: macOS 26 原生自适应主题、排版偏好与微动效收尾

**What to build:** 完成 Leaf v1 的视觉与手感打磨：建立贴合 macOS 26 浅色/深色模式的原生主题令牌体系和 2–3 套精调预设，提供可持久化的排版偏好调节与可选顺滑光标移动，并对整套应用的 Reduce Motion 遵守、常驻内存占用与 120Hz 滚动流畅度做最终收口验证。

**Blocked by:** 02: 块级 Input Rule、引用块、嵌套列表与任务勾选框, 04: 混合画布动态拆合段、分割线与围栏代码块 Heavy Block, 05: 交互式 GFM 表格 Heavy Block, 06: 本地/网络图片 Heavy Block、Asset Folder 与 ImageIO 下采样缓存, 10: Workspace 目录树侧边栏与实时 Outline 导航

**Status:** ready-for-agent

- [x] 基于原生 macOS 26 色彩与材质令牌实现浅色/深色自动切换，内置 2–3 套克制预设主题（如原生默认、暖纸、深邃暗色），所有 `Flow Segment`、`Heavy Block`（表格、代码块、图片、分割线）、侧边栏和浮层视觉风格统一且对比度舒适
- [x] 提供 SwiftUI 偏好设置窗口，支持调节并持久化正文字体族、字号、行高、正文最大阅读宽度以及「顺滑光标移动」开关，调整时编辑画布实时响应无闪烁
- [x] 核验所有微动效（块形态转换、重块拆合段、侧边栏展开、双模式切换、顺滑光标）严格限定在 120–180ms、连续高速打字时随时可打断零卡键，并在开启系统“减弱动态效果”时自动退化为无位移瞬时切换
- [x] 在 Release 构建下以包含数百个块、多个表格、代码块与高分辨率图片的典型万字技术 `Document` 做内存与滚动验收，确认无明显内存泄漏、常驻内存保持在几十 MB 级别且滚动流畅

## Comments

- Added pure-Swift persisted preference value model `EditorPreferences`, `ThemePreset` (`.system`, `.warmPaper`, `.midnight`), and `BodyFontFamily` (`.system`, `.serif`, `.rounded`, `.monospace`) with clamping and proportional typography scaling (`LeafCore/Sources/LeafCore/EditorPreferences.swift`).
- Built adaptive macOS 26 theme token system, font resolver, and centralized 120–180ms motion specification (`Leaf/LeafTheme.swift`), persistent `@Observable` settings store (`Leaf/AppearanceSettingsStore.swift`), and native SwiftUI Settings window wired to `Cmd+,` (`Leaf/PreferencesView.swift`, `Leaf/LeafApp.swift`).
- Propagated theme and typography tokens synchronously with zero flicker across `LeafWindowController`, `EditorCanvasHost`, `FlowTextView` & `LeafTextLayoutFragment`, `ThematicBreakView`, `CodeBlockView`, `TableBlockView`/`TableCellTextView`, `ImageBlockView`, `SourceModeEditorView`, `FindReplaceBarView`, `ExternalChangeBannerView`, `SidebarView`, `LinkPopoverView`, and `ImagePropertiesPopoverView`.
- Implemented interruptible GPU-composited 135ms `SmoothCaretController` (`Leaf/SmoothCaretController.swift`) on `FlowTextView` with IME suspension, key-window awareness, and automatic instant fallback when disabled or when Reduce Motion is enabled; added TextKit 2 teardown cleanup (`FlowTextView.teardownForRemoval`) and bounded concurrent ImageIO decoding (`ImageDecodeGate`) to prevent retain cycles and multi-image decode spikes.
- Verified with `swift test --package-path LeafCore` (77 tests in 12 suites), full `xcodebuild test` for `Leaf` (34 native integration tests), Release-configuration performance & teardown tests (`words=11776`, `blocks=202`, `4×4K` images: `deltaParse=0.89MB`, `deltaMount=23.83MB`, `imageCache=17.80MB`, `scrollMean=0.064ms`, `scrollP95=0.074ms`), standalone Release `Leaf.app` profiling (`28.2MB` idle footprint, `52.2MB` malloc heap on 11k-word+4×4K doc, `leaks`: `0 leaks for 0 total leaked bytes`), and two-axis `code-review` (Standards & Spec) with review findings resolved and regression-tested.
