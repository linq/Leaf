# 写作模式、Front Matter、资源清理与 Finder Quick Look 扩展

Status: ready-for-agent

## Problem Statement

Leaf 已经具备干净的原生 `Rendered Mode` 写作画布与本地 `.md` 读写能力，但在长文沉浸写作、结构化元数据维护以及 macOS 日常文件流转中，用户仍会遇到四类明显缺口：

1. 长文写作时，输入焦点一路落到窗口底部后视线需要不断下移，且整页其他段落同亮度呈现容易分散注意力；市面上不少编辑器的打字机滚动在鼠标点击或中文输入法（IME）组字期间会意外跳动，反而打断写作。
2. 许多使用 Hugo、Jekyll、Obsidian 或技术知识库的本地 `.md` `Document` 顶部包含 YAML Front Matter（如 `title`、`date`、`tags`、`draft`）。目前 Leaf 把顶部的 `---` 当作普通正文或分割线处理，既破坏顶部观感，也无法在不破坏原有 YAML 注释和格式的前提下安全修改属性。
3. 用户频繁粘贴截图或拖入图片到同级 `Asset Folder`（`./assets/`）后，删除正文段落并不会同步清理硬盘上的孤儿图片；时间一长，`assets/` 目录堆积大量无用图片，手动逐一比对既费时又容易误删同目录其他 `Document` 正在引用的图片。
4. 在 macOS 访达（Finder）浏览本地 Markdown 文件时，按下空格键只能看到未经排版的纯文本源码，必须真正打开应用才能预览排版效果。

## Solution

本次迭代在不引入私有数据库或破坏纯本地 `.md` 文件定位的前提下，从写作体验与 macOS 原生生态两个维度补齐四项能力：

1. 提供两个相互独立、可自由叠加的写作模式开关：打字机模式（仅在键盘驱动光标移动时将当前行平滑保持在视口中线，鼠标点击、选区操作和中文 IME 组字期间绝不跳动，仅在文档末尾留半屏空白）和段落聚焦（对非活动 `Block` 整体降透明度，使文字、代码胶囊、表格边框、引用竖线和图片同步弱化）。
2. 为 `Document` 增加 YAML Front Matter 支持：无 Front Matter 的文档画布保持零视觉负担；存在 Front Matter 时在顶部提供可折叠的轻量属性区，底层采用最小行改写策略，只重写被改动属性对应的行，保留原有 YAML 注释、空行、键顺序、引号风格和不可识别的嵌套 YAML，并与全局 `Undo`/`Redo` 及 `Source Mode` 同步。
3. 提供 `Asset Folder` 未引用图片检查与清理能力：汇总同级目录或整个 `Workspace` 内所有 Markdown `Document`（含当前未保存编辑态）的图片引用，列出确认未被任何文档引用的图片文件，经用户确认后安全移入 macOS 废纸篓。
4. 新增内置于应用包的 macOS Finder Quick Look 扩展，复用 `LeafCore` 解析、代码高亮与主题配色能力，在访达按空格瞬时预览排版后的 `.md` `Document`，并通过字节上限、图片预算和超时降级机制防止大文件或磁盘权限弹窗导致预览卡死。

## User Stories

1. 作为一名长文写作者，我希望在 View 菜单或按 `⌃⌘T` 开启打字机模式，让正在输入的那一行保持在窗口垂直正中央，以便长时间写作时视线固定在舒适高度。
2. 作为一名长文写作者，我希望开启打字机模式后，通过键盘键入、回车、删除、方向键、粘贴、查找跳转或撤销重做移动光标时，当前行能平滑滚到视口中线，以便跟手而不突兀。
3. 作为一名写作者，我希望在打字机模式下用鼠标单击调整光标、拖拽选区或按住 Shift 选中多段文字时，画布不主动跳动滚动，以便精确选词而不丢失目标位置。
4. 作为一名中文写作者，我希望在打字机模式下使用中文输入法（IME）拼音组字选词期间页面保持静止，待候选词提交后的下一次键入再居中，以便输入法候选框绝不跟着画布抖动。
5. 作为一名写作者，我希望在打字机模式下用触控板或鼠标滚轮向上翻看前文时，画布停在我滚到的位置且不被自动拉回，直到我下一次按键输入才重新居中，以便随时回顾上下文。
6. 作为一名写作者，我希望在打字机模式下文档末尾自动留出半屏空白使最后一行能够停在中线，而文档开头不添加额外空白，以便新开文档时光标自然停在顶部熟悉的位置。
7. 作为一名写作者，我希望在 View 菜单或按 `⌘⇧F` 开启段落聚焦，让光标所在 `Block` 之外的所有正文、引用竖线、表格边框、代码块和图片统一降低透明度弱化，以便在浅色与深邃暗色主题下都把注意力集中在当前段落。
8. 作为一名写作者，我希望在开启段落聚焦时，用鼠标或键盘拉出跨多个 `Block` 的 `Document Selection` 时，选区覆盖的所有 `Block` 都保持完全清晰，以便清楚看到完整选中范围。
9. 作为一名写作者，我希望打字机模式与段落聚焦是完全独立的全局偏好开关，重启应用后保持我上次的选择，既可以单独开启其中一项也可以同时叠加，且仅在 `Rendered Mode` 生效、切到 `Source Mode` 自动退回常规编辑体验，以便按场景自由组合。
10. 作为一名开启系统“减弱动态效果”的 macOS 用户，我希望打字机模式居中与段落聚焦切换自动跳过平滑过渡动画、立即到位，以便符合系统无障碍偏好。
11. 作为一名使用静态博客或 Obsidian 的写作者，我希望打开顶部带 YAML Front Matter（`---` 包裹）的 `.md` `Document` 时，元数据在顶部以紧凑、可折叠的属性区展示，不再被误解析为分割线或普通段落，以便文档正文清晰可读。
12. 作为一名不关心 Front Matter 的写作者，我希望普通无 Front Matter 的 `Document` 顶部完全不显示属性区，仅在我主动选择添加属性时才出现，以便默认写作画布保持纯净。
13. 作为一名使用 Git 管理文档的写作者，我希望在属性区修改某一项 Front Matter（如文本、列表标签、数字、复选框、日期或日期时间）并保存时，磁盘文件只重写被改到的那几行，其余属性的注释、空行、键顺序、引号风格和复杂嵌套 YAML 保持逐字节不变，以便不产生无关 Git diff。
14. 作为一名写作者，我希望属性区遇到无法按简单字段表达的复杂 YAML（如嵌套对象或多行块文本）时以只读等宽形式安全显示，且支持一键切入属性区源码框直接编辑原始 YAML 或按 `Esc` 放弃，以便兼顾可视化便捷与完整 YAML 表达力。
15. 作为一名写作者，我希望删掉最后一个 Front Matter 属性时，连同顶部 `---` 分隔线一并干净移除；并且所有 Front Matter 增删改操作都能用 `⌘Z` 撤销和 `⇧⌘Z` 重做，以便放心修改元数据。
16. 作为一名经常截图贴图的写作者，我希望一键检查当前 `Document` 同级 `Asset Folder` 或整个 `Workspace` 中有哪些 `assets/` 图片已不再被任何 `.md` `Document` 引用，以便了解占用空间的孤儿图片。
17. 作为一名在同一个文件夹下维护多篇文档的写作者，我希望未引用图片检查能自动汇总同级目录（或当前 `Workspace`）下所有 `.md` `Document` 以及当前未保存文档内存态中的图片引用，绝不误判其他文档正在引用的图片，以便安全清理不毁坏其他文档。
18. 作为一名写作者，我希望在未引用图片清单里看到文件名、路径和文件大小并允许取消勾选个别项，确认清理后把文件移入 macOS 系统废纸篓而不是永久删除，以便万一反悔还能找回。
19. 作为一名 macOS 用户，我希望在访达中选中任意本地 `.md` 文件按空格键时，通过 Quick Look 直接看到与 Leaf 排版风格一致、自动适配浅色/深色系统外观且带代码语法高亮和表格样式的渲染预览，以便无需启动主应用也能快速浏览文档。
20. 作为一名 macOS 用户，我希望在访达按空格预览超大 `.md` 文件或包含大量本地图片的文档时，预览能在极短时间内呈现（超长文本自动安全截断、图片受体积预算限制、遇到系统目录权限阻塞超时时先返回无图预览），以便访达预览绝不卡死。

## Implementation Decisions

- **写作模式偏好与菜单入口（`LeafCore` 与 macOS App Target）**：
  - 在 `EditorPreferences` 中新增 `typewriterModeEnabled` 与 `paragraphFocusEnabled` 两个独立布尔偏好，默认值均为 `false`，并在自定义解码中保持对历史偏好数据的向后兼容。
  - 在 `AppearanceSettingsStore` 暴露对应可观察属性，变更后沿用既有通知机制广播给全部已打开窗口。
  - 在应用 View 菜单中新增“打字机模式”（快捷键 `⌃⌘T`）与“段落聚焦”（快捷键 `⌘⇧F`）两个独立勾选菜单项，在 `Source Mode` 下或常规状态下均可清晰反馈开关状态；两个模式仅在 `Rendered Mode` 生效。

- **打字机模式滚动仲裁与边界策略（macOS App Target）**：
  - 在 `EditorCanvasHost` 中为 `Rendered Mode` 的滚动容器维护打字机模式状态：开启时在文档容器底部动态保留半个视口高度的额外底部留白（至少不小于既有底部余量），开头不额外留白；关闭或切入 `Source Mode` 时收回该底部留白。
  - 区分“键盘驱动光标揭示”与“指针/选择操作”：仅当键盘编辑、方向键、查找跳转、粘贴或撤销重做要求揭示折叠光标且当前不处于 IME 组合态（`isComposing == false`）时，将光标所在行的垂直中心对齐到滚动视口中线；鼠标单击、拖拽选区、非折叠 `Document Selection`、IME 组合态期间以及整块高度超出视口的目标块均退回常规滚动语义。
  - 监听滚轮/触控板用户手动滚动：手动滚动立即取消当前打字机居中动画并标记“已由用户滚离中线”，在用户再次通过键盘移动光标前绝不拉回。
  - 窗口尺寸变化或侧边栏开关时，仅当变化前光标行处于居中锁定状态才同步保持在中线；超过一屏的远距离跳转或系统开启“减弱动态效果”时直接跳转到位，常规连续键入采用可随时打断的 120–180ms 缓出平滑滚动，每帧瞄准最新光标位置。

- **段落聚焦渲染策略（macOS App Target）**：
  - 在 `EditorCanvasHost` 中根据当前 `Document Selection`（及活跃表格单元格选区）派生当前活动 `BlockID` 集合：折叠光标仅包含光标所在 `Block`；跨块选区包含起始 `Block` 至结束 `Block` 闭区间内的全部 `Block`。
  - 对非活动 `Block` 统一施加 `0.3` 透明度弱化，而非单独重算前景色：
    - 在 `FlowTextView` 的自定义 `NSTextLayoutFragment` 绘制阶段，依据片段关联的 `FlowBlockDescriptor` 判定该块是否活动，对非活动块在图形上下文层面统一设置透明度，使正文、行内代码背景、引用竖线、标题下划线和任务勾选框同步弱化。
    - 对非活动的 `Heavy Block` 视图直接设置容器透明度为 `0.3`；上下文浮层、链接/图片微条和查找条不降透明。
  - 活动块集合变化或开关切换时，遵循系统“减弱动态效果”决定采用约 150ms 缓出过渡还是立即切换。

- **YAML Front Matter 模型与最小行改写（`LeafCore`）**：
  - 在 `MarkdownParsing` 解析阶段检测文件起始处（兼容可选 UTF-8 BOM）的合法 `---` 顶置 Front Matter 区块，将其拆分为独立的文档级原始 Front Matter 切片保存于解析结果中，不生成正文 `Block` 也不计入 `Outline`。
  - 定义独立的 Front Matter 值模型，支持 6 种受控类型（文本、列表、数字、复选框、日期、日期时间）以及用于未知/复杂 YAML 结构（嵌套映射、多行字面量块、锚点等）的只读原始 YAML 条目类型；对 `tags` 与 `aliases` 兼容单值写法并在追加项时平滑转为列表。
  - 实现基于原始行的最小改写器：记录每个顶层键对应的原始行区间；未修改 Front Matter 时保存直接原样输出原切片；增删改或重命名某个属性时仅替换受影响的原始行区间，保留其余未改动行的注释、空行、键顺序、缩进、引号风格、原有换行符和复杂 YAML；必要时为可能被 YAML 误判类型的文本自动加双引号。
  - 删光最后一个属性时连同起止 `---` 分隔线一并移除；对原本无 Front Matter 的文档新增首个属性时在顶部生成规范 `---` 区块。
  - 在 `EditorSession` 上暴露高层 Front Matter 读写与编辑接口（读取结构化属性与原始 YAML、设置/修改/重命名/删除/切换类型、整段替换原始 YAML），全部走统一 `Undo`/`Redo` 事务并在切回 `Rendered Mode` 或 `markSaved` 时与 `Source Mode` 保持同步。

- **Front Matter 按需属性区界面（macOS App Target）**：
  - 在 `EditorCanvasHost` 顶部（首个 `Block` 上方、与正文同阅读宽度对齐）按需挂载紧凑原生属性区：文档无 Front Matter 时完全隐藏，不占高度；通过菜单入口可向任意文档添加首个属性。
  - 属性区支持折叠/展开（仅本次打开会话记忆，不写回磁盘）、点击属性名切换类型/重命名/删除、点击值原地编辑（列表项以紧凑标签形式增删）、只读灰色等宽展示复杂 YAML，以及切换至多行等宽 YAML 源码框直接编辑（失焦或确认保存，`Esc` 取消）。

- **`Asset Folder` 未引用图片审计与清理（`LeafCore` 与 macOS App Target）**：
  - 在 `LeafCore` 中提供统一的 Markdown 图片引用提取能力，从原始 Markdown 文本及当前内存 `EditorSession` 提取所有图片相对路径（覆盖标准行内图片、引用式图片与 HTML `<img>` 标签，规范化 `./` 前缀与百分号编码，排除 `http://`、`https://`、`data:` 等非本地资源）。
  - 在应用层提供单一高层清理服务（挂载于本地资产存储模块旁），支持两种作用域：
    - 单文档作用域：扫描当前已保存 `Document` 同级目录下的全部 `.md` 文件（并叠加当前内存中已打开文档的未保存引用）对同级 `./assets/` 的引用。
    - `Workspace` 作用域：在已打开 `Workspace` 内扫描所有有效 `.md` 文件（跳过隐藏目录与既有工作区忽略目录，叠加当前内存中已打开文档的未保存引用），对工作区内所有 `./assets/` 目录分别比对引用。
  - 将 `Asset Folder` 中未被任何文档引用的普通文件（忽略 `.DS_Store` 等隐藏文件与子目录）汇总为只读审计报告（包含文件 URL、相对路径、字节大小与总数）；用户通过确认面板勾选并确认后，全部通过系统废纸篓接口移入废纸篓，绝不执行不可逆直接删除，并返回移入成功数与失败明细。

- **Finder Quick Look 扩展与共享预览渲染（`LeafCore` 与 macOS App Target）**：
  - 在 `LeafCore` 中提供纯 Swift 只读预览渲染入口，复用既有 `MarkdownParsing`、`SyntaxHighlighter` 与 HTML 序列化能力生成自包含单页 HTML：
    - 内联精简 CSS，使用 `@media (prefers-color-scheme: dark)` 自动匹配 Leaf 浅色与深邃暗色主题配色，支持标题、列表、任务勾选框、引用、GFM 表格、代码块语法高亮与紧凑 Front Matter 元数据块。
    - 强制内容安全与资源上限：读取正文上限默认 1 MiB（超长时按换行安全截断并显示省略标记）；过滤原始 HTML 中的 `<script>` 标签与内联事件属性且禁止远程外链资源；仅对本地相对路径图片内联 Data URL 并限制单页图片总字节预算（默认 32 MiB），超预算或缺失图片降级为显示替代文本。
    - 内置限时降级机制：读取关联图片设定超时阈值（默认 250ms），若系统目录访问授权等待或慢速卷导致读图超时，立即降级返回无图预览 HTML，防止访达空格预览挂起。
  - 在 Xcode 工程中新增 macOS 26+ Quick Look Preview Extension 目标（基于 `QLPreviewProvider` 返回 `.html` 类型的 `QLPreviewReply`），注册 Markdown 常见内容类型，嵌入主应用 `PlugIns` 目录，保持通用架构（Apple Silicon + Intel）与主应用版本同步，并通过既有发布打包脚本的深度签名校验。

## Testing Decisions

- **测试原则**：只通过已确认的 4 个高层接缝断言外部可观察行为（序列化输出、重新解析后的文档与属性语义、滚动位置与透明度状态、预览 HTML 输出内容与超时降级结果、磁盘废纸篓清理结果），不耦合内部正则、私有行表或底层绘制实现细节。
- **测试接缝一：`EditorSession` 与 `EditorPreferences`（`LeafCore`）**：
  - 验证 `EditorPreferences` 新增 `typewriterModeEnabled` 与 `paragraphFocusEnabled` 的默认值、往返编解码以及缺失字段的旧版本 JSON 向后兼容解码。
  - 验证 YAML Front Matter 的完整行为矩阵：带注释/空行/复杂嵌套 YAML 的文档修改单一字段后未改动行逐字节不变、新增/重命名/类型转换/删光移除 `---`、仅含或新增 Front Matter 时的文档结构、`Undo`/`Redo` 准确还原、`Source Mode` 双向同步，以及不影响正文 `Dirty Block` 增量保真和 `Outline`。
  - 验证 Markdown 本地图片引用提取覆盖标准图片、引用式图片、HTML `<img>`、URL 编码路径并排除网络 URL。
- **测试接缝二：`EditorCanvasHost` 配合 `AppearanceSettingsStore`（macOS App Target）**：
  - 验证打字机模式：键盘输入/回车/方向键将光标行居中、文档末尾留出半屏空白而开头不加空白、鼠标单击与拖选不触发滚动、真实 `NSTextInputClient` IME 组字期间不滚动且提交后恢复、用户滚轮打断后不自动拉回、切换 `Source Mode` 停用以及“减弱动态效果”下无动画立即到位。
  - 验证段落聚焦：活动 `Block` 保持不透明而其他 `Flow Segment` 片段与 `Heavy Block` 视图降为约 `0.3` 透明度、跨块选区覆盖的所有 `Block` 均保持清晰、与打字机模式可独立开关及叠加。
  - 验证 Front Matter 属性区：无 Front Matter 时隐藏、有 Front Matter 时按需展示并支持编辑、折叠、源码切换及 `Esc` 放弃。
- **测试接缝三：Quick Look 共享预览渲染入口（`LeafCore`）与扩展构建验证**：
  - 使用真实临时 `.md` 文件和图片测试：常见 GFM 语法与代码高亮输出、浅/深色样式声明、Front Matter 渲染、超过 1 MiB 截断标记、图片 Data URL 内联与超出 32 MiB 预算降级、脚本标签过滤，以及通过注入慢读取或极短超时验证限时降级返回无图 HTML。
  - 通过 `xcodebuild` 构建与签名校验验证 Quick Look 扩展目标成功编译、嵌入主应用包且不破坏既有测试与打包检查。
- **测试接缝四：`Asset Folder` 未引用资源审计与清理服务（macOS App Target）**：
  - 在真实临时目录构造单文档与多文档共享 `./assets/` 及多子目录 `Workspace` 场景：验证同目录另一篇文档引用的图片不会被判为未引用、当前未保存 `EditorSession` 新插入的图片不会被误判、未引用图片清单准确列出路径与大小、执行清理后仅目标文件移出原 `assets/` 目录且引用中的图片完好无损。
- **既有测试先例**：沿用 `LeafCore` 既有的 `EditorSessionTests`、`EditorPreferencesTests`、`ImageHeavyBlockTests`、`SourceModeAndReloadTests` 风格，以及 macOS 集成测试中针对 `EditorCanvasHost`（含真实 `NSTextInputClient` IME 回调与滚动检查）和临时文件系统的测试先例。

## Out of Scope

- 专注模式（隐藏红绿灯、顶栏与侧栏的窗口级 Zen 模式）——本次写作模式聚焦于相互独立的打字机模式与段落聚焦，窗口级专注模式如需支持可后续单独立项。
- 中英文自动加空格（盘古之白）与非正文遮罩系统拼写检查。
- Obsidian Bases 风格的文件夹属性数据库表格视图、`tags` 全局标签索引面板与 `aliases` 双向链接跳转。
- 面向 AI Agent 的 `leaf` 命令行工具、自校验块引用协议与 URL scheme 后台定位。
- Quick Look 扩展中渲染动态 JavaScript Mermaid 图表或拉取远程网络图片（出于沙盒、隐私和瞬时出图约束，Quick Look 仅做离线静态渲染，Mermaid 代码块按高亮代码展示）。
- 自动在删除正文图片块时静默删除磁盘图片文件（清理必须由用户主动触发并经清单确认后移入废纸篓）。

## Further Notes

- 领域术语以仓库根目录的 [GLOSSARY.md](file:///Users/linq/Dev/Leaf/GLOSSARY.md) 为准；架构与解析决策遵循 [ADR-0001](file:///Users/linq/Dev/Leaf/docs/adr/0001-strict-rendered-block-editor.md)、[ADR-0002](file:///Users/linq/Dev/Leaf/docs/adr/0002-dirty-block-markdown-serialization.md)、[ADR-0003](file:///Users/linq/Dev/Leaf/docs/adr/0003-macos-26-minimum-target.md) 与 [ADR-0004](file:///Users/linq/Dev/Leaf/docs/adr/0004-swift-markdown-over-tree-sitter.md)。
- 与此前发布的 [.scratch/reliability-and-workspace-filtering/spec.md](file:///Users/linq/Dev/Leaf/.scratch/reliability-and-workspace-filtering/spec.md) 彼此解耦：其中 Front Matter 最小行改写需确保与 `Dirty Block` 往返校验协作顺畅，未引用图片审计在 `Workspace` 作用域下可复用其目录忽略规则。
- 后续拆票时四项能力彼此边界清晰，可天然拆分为四张独立竖切票（打字机模式与段落聚焦、YAML Front Matter 解析与属性区、`assets/` 未引用图片审计与清理、Finder Quick Look 扩展与预览渲染器）。
