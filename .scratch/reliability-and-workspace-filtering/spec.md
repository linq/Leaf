# Leaf 编辑器可靠性加固与工作区过滤

Status: ready-for-agent

## Problem Statement

随着 Leaf 被用于长期写作和真实开发仓库中的文档维护，三类底层的可靠性与日常摩擦逐渐暴露出来：

1. `Rendered Mode` 下的 `Dirty Block` 增量保存虽然能减少无关 Git diff，但目前在保存前缺少往返语义校验。一旦相邻块被删除、合并或改写导致残留分隔符改变了 Markdown 解析边界，就可能静默写出与内存文档结构不一致的文件；此外，外部 Markdown 中常见的文件级引用链接定义（如 `[ref]: https://...`）在解析后并不对应可见块，容易在相邻块被编辑或删除时意外丢失，跨平台混合换行符文件在保存后也会被统一改写换行符。
2. 混合块级架构同时协调 `Block` AST、`Flow Segment` 拆合、`Heavy Block`、跨块 `Document Selection`、IME 组合态、`Input Rule` 和全局 `Undo`/`Redo`。手工编写的单元测试难以穷举各种操作排列组合，容易在复杂编辑序列下遗漏选区越界、投影断裂或撤销后状态漂移等边界缺陷。
3. 当用户把包含代码仓库的本地文件夹作为 `Workspace` 打开时，侧边栏目录扫描会深入 `node_modules`、`target`、`DerivedData`、`.venv` 等庞大依赖与构建目录，且不尊重 `.gitignore` 规则。这不仅会把第三方包里的说明文档混入侧边栏，还会在后台编译或安装依赖时通过 FSEvents 持续触发目录树全量重扫，拖慢响应并消耗多余电量。

## Solution

本次迭代从编辑引擎验证、Markdown 写入保真和 `Workspace` 过滤三个方向补齐底层基础，不改变 Leaf 原生极简的产品边界与现有交互：

1. 在 `LeafCore` 中为 `Dirty Block` 序列化增加保存前语义往返校验与分级降级回退，保证任何保存结果重新解析后都与当前文档语义一致；独立追踪并保活文件级引用链接定义，保留跨平台混合换行符，并收紧修改块内的不必要转义。
2. 在 `LeafCore` 测试体系中建立确定性随机编辑 Fuzzer，通过高层编辑会话接口执行大规模随机操作序列，在每一步校验文档模型、画布投影、选区、往返序列化与全量撤销重做的全部不变量，遇到缺陷时可凭固定种子一键复现。
3. 为 `Workspace` 的目录扫描器与 FSEvents 监听器引入统一的忽略规则，在遍历阶段直接剪枝常见依赖/构建目录与 `.gitignore` 排除路径，并在文件监听阶段同步过滤被忽略路径下的高频构建写入，同时在 `.gitignore` 自身变更时即时刷新目录树。

## User Stories

1. 作为一名使用 Git 管理笔记的写作者，我希望在 `Rendered Mode` 编辑外部已有 `.md` `Document` 的一小段并保存时，未改动的 `Block` 保持逐字节不变，且绝不会因为残留空行或分隔符边界错误而写坏相邻块的 Markdown 结构，以便放心保存而不必每次切回 `Source Mode` 人工核对。
2. 作为一名维护技术文档的写作者，我希望编辑并保存包含文件级引用链接定义（`[label]: url`）的 `Document` 时，即使我删除或改写了定义附近的段落，原本的引用链接定义依然被保留下来，以便未改动段落中的 `[文字][label]` 链接重新打开后依然有效。
3. 作为一名写作者，我希望打开仅包含引用链接定义而暂时没有可见正文的 `Document` 后，如果不做编辑直接保存则原样保留文件内容，而在添加正文后保存时也能保留原有链接定义，以便不意外清空参考链接。
4. 作为一名写作者，我希望在 `Source Mode` 中手动修改或删除某条引用链接定义并切回 `Rendered Mode` 后，编辑器尊重我在 `Source Mode` 中的改动，不再把已删掉的旧定义重新写回文件，以便在两种模式间保持一致的编辑预期。
5. 作为一名在 macOS 与 Windows 间协作的写作者，我希望编辑并保存一份内部混用 LF 和 CRLF 换行符的外部 `Document` 时，未改动行保持各自原有的换行符，新增或修改的行沿用邻近行或文档默认换行风格，以便不把整份文件的每一行都变成 Git diff。
6. 作为一名写作者，我希望在 `Rendered Mode` 修改段落文字并保存时，生成的 Markdown 只在语法上确有歧义的位置才添加反斜杠转义，而不是对普通标点过度转义，以便源码保持干净易读。
7. 作为一名写作者，我希望在复杂文档中执行各种连续操作（如跨段落选区删除、在正文中间插入或删除表格与代码块、嵌套列表缩进与反缩进、中文 IME 组字后触发 `Input Rule`、反复 `Undo` 与 `Redo`、切换 `Source Mode` 与 `Rendered Mode`）时，应用不会出现崩溃、选区错位、画布片段分裂异常或撤销后内容丢失，以便长时间安心写作。
8. 作为一名 Leaf 维护者，我希望在本地和 CI 运行测试时，确定性随机编辑 Fuzzer 能自动模拟大量真实随机编辑序列并在每一步校验不变量，以便在合入代码前尽早发现手工用例难以想到的边界缺陷。
9. 作为一名 Leaf 维护者，我希望当 Fuzzer 捕获到任何不变量违规时，测试日志直接给出固定种子、失败步骤与操作序列摘要，且支持通过环境变量提高随机种子数进行深度回归，以便快速定位并稳定复现缺陷。
10. 作为一名开发者，我希望把一个本地代码仓库直接作为 `Workspace` 打开时，侧边栏自动跳过 `node_modules`、`Pods`、`__pycache__`、`.venv` 等第三方依赖目录，只展示我自己编写的项目文档，以便侧边栏保持整洁且打开瞬间完成。
11. 作为一名开发者，我希望当代码仓库包含项目构建文件（如包管理清单或工程文件）时，侧边栏自动跳过 `target`、`DerivedData`、`build`、`dist`、`out` 等构建输出目录，而当我打开一个普通笔记文件夹中恰好名为 `build` 或 `out` 的子目录时，里面的笔记不会被误隐藏，以便兼顾代码仓库与纯笔记目录。
12. 作为一名开发者，我希望 `Workspace` 自动尊重根目录及各级子目录中的 `.gitignore` 规则（包括通配符、目录规则、锚定路径以及 `!` 否定反选规则），以便被 Git 忽略的临时文档或生成文档不出现在侧边栏，而被 `!` 显式放行的文档能够正常显示。
13. 作为一名开发者，我希望在 Leaf 打开代码仓库作为 `Workspace` 的同时，在终端运行构建、测试或依赖安装向构建目录和 `.gitignore` 忽略目录高频写入成百上千个文件时，Leaf 的侧边栏不会反复触发全量重扫或造成界面卡顿，以便写文档和跑编译互不干扰。
14. 作为一名开发者，我希望当我在 `Workspace` 中新建、修改或删除 `.gitignore` 文件后，侧边栏目录树自动重新应用最新的忽略规则，无需手动关闭并重新打开 `Workspace`，以便规则变更立刻生效。
15. 作为一名开发者，我希望当目录树因为忽略规则过滤后某个文件夹下不再包含任何可见 Markdown `Document` 时，该空文件夹不出现在侧边栏中，且之前记录的展开状态随之清理，以便侧边栏没有无意义的空节点。
16. 作为一名写作者，我希望即便某个 `.md` 文件位于被 `.gitignore` 忽略的目录里，我直接从访达双击或通过“打开文件”打开它时，Leaf 仍然能够正常打开、编辑和保存这篇 `Document`，以便侧边栏过滤不影响显式单文件编辑。

## Implementation Decisions

- **Dirty Block 序列化往返语义校验与分级降级（`LeafCore`）**：
  - 扩展 `DirtyBlockSerializer` 的序列化流程，在 `Rendered Mode` 生成基于 `Dirty Block` 增量保真的候选 Markdown 后，通过内部 `MarkdownParsing` 边界将其重新解析，并与当前内存 `Block` 模型的语义进行一致性校验。
  - 语义等价比较以重新解析后的结构为准，覆盖 `Block` 序列长度与顺序、每个 `Block` 的类型与属性（标题级别、列表类型与深度、引用深度、代码块语言与正文、表格列对齐与各单元格内容、图片地址与替代文本、分割线、HTML 块与注释等）以及归一化后的 `Inline Run` 文本、行内样式和链接目标；忽略 `BlockID`、脏标记、原始列表标记字符、强调符号变体和块间空行数等非语义格式差异。
  - 当增量保真结果未通过往返校验时，按顺序执行降级策略：第一级仅把紧邻 `Dirty Block` 两侧的块间分隔符替换为规范分隔符，继续保留未修改 `Block` 的原始切片；若仍未通过校验，第二级回退为全量规范序列化输出；在最终采纳全量规范输出前同样校验其自身可往返，若连规范输出在该边缘构造上都无法精确往返，则优先保留第一级保真结果，避免无谓破坏未改动原文。
  - `EditorSession.serializeMarkdown()` 对外签名和 `Source Mode` 直出原缓冲区的行为保持不变，校验逻辑封装在 `LeafCore` 内部。

- **文件级引用链接定义保活（`LeafCore`）**：
  - 在 `MarkdownParsing` 解析阶段新增引用链接定义提取逻辑：按行扫描原始源码（跳过围栏代码块和缩进代码块内部），识别 CommonMark 合法的 `[label]: destination` 引用链接定义（包含可选标题及跨行标题定义），并将其原始文本片段记录在 `ParsedDocument` 中，不再让它们隐式粘连在某个相邻 `Block` 的前置分隔符里随块删除而丢失。
  - 序列化输出时，检查已记录的每条引用链接定义是否仍完整存在于输出的未改动区域或保留分隔符中；对于因相邻块被删除、合并或改写而缺失的定义，按原始出现顺序追加到文档正文末尾（保留原文件末尾是否有换行符的约定）。
  - 对于只包含引用链接定义、不含可见 `Block` 的 `Document`，加载后维持单个可编辑的空段落视图，未修改时原样输出原始定义文本；编辑新增正文后保存时，原有引用链接定义随正文一并保留。
  - 当用户在 `Source Mode` 修改源码并切回 `Rendered Mode` 或执行 `markSaved` 时，重新解析文档并刷新提取的引用链接定义集合，保证 `Source Mode` 对定义的增删改完全生效。

- **混合换行符保真与最小转义（`LeafCore`）**：
  - 在 `ParsedDocument` 中保留原始文本逐行换行符信息（区分子行原有的 `\n` 与 `\r\n`）。当输入文件本身为单一换行符风格时沿用现有快路径；当检测到混用 LF 与 CRLF 时，序列化阶段通过行对齐将未改动行还原为各自原始换行符，仅对修改或新增行使用邻近行或文档默认换行符。
  - 优化 `DirtyBlockSerializer` 对脏块内文本的转义规则，减少对普通字符（例如不会触发语法歧义的标点或非行首符号）的过度反斜杠转义，同时依赖保存前往返语义校验兜底：若最小转义导致解析语义偏移，自动切换到保守转义或规范序列化重试。

- **确定性随机编辑 Fuzzer（`LeafCore` 测试模块）**：
  - 在 `LeafCore` 测试目标内实现无外部依赖的确定性伪随机数生成器（PRNG）与状态驱动器，所有操作均严格通过 `EditorSession` 公开 API 执行。
  - 预置多类覆盖不同语法与边界条件的种子 `Document`（空文档、涵盖所有受支持块与行内格式的综合文档、包含引用链接定义与混合换行的外部文档）。
  - 每一随机步从完整编辑动作池中按权重抽样并执行，涵盖：光标与跨块 `Document Selection` 移动、表格单元格选区与导航、文本输入、IME 组合态生命周期、块级与行内 `Input Rule`、回车拆分、退格与前向删除、块类型转换、列表层级调整与任务勾选、表格行列与对齐变更、代码块编辑与语言切换、图片与分割线插入、查找与替换、剪贴板复制粘贴、双模式切换、保存标记以及撤销与重做。
  - 每一步结束后立即运行全量不变量检查器，校验 `blocks` 非空且 `BlockID` 唯一、选区与表格单元格选区不越界、`canvasProjection` 严格划分且无相邻 `Flow Segment`、`Inline Run` 合法、定期往返保存加载语义一致，以及步进末尾全量 `Undo` 再 `Redo` 状态等价。
  - 默认测试运行适中规模的固定种子集以控制单测与 CI 时长；支持通过环境变量覆盖种子起始值、种子数量与单种子步数，方便开发者执行高强度本地压测或单种子精准复现。

- **Workspace 目录扫描剪枝与 `.gitignore` 解析（macOS App Target）**：
  - 在 `Workspace` 目录扫描层引入独立的忽略匹配器（仅依赖 Foundation），封装两类规则：
    - 内置依赖与构建目录规则：始终跳过明确属于第三方依赖或工具缓存的非隐藏目录（如 `node_modules`、`Pods`、`Carthage`、`__pycache__`、`DerivedData`）；对通用命名目录（如 `target`、`build`、`dist`、`out`、`vendor`、`venv`），当所在目录或祖先目录存在常见工程特征文件（如 `Package.swift`、`Cargo.toml`、`package.json`、`pyproject.toml`、`go.mod`、`Makefile`、`CMakeLists.txt`、`*.xcodeproj`、`*.xcworkspace`、`pom.xml`、`build.gradle` 等）时才跳过，避免误过滤纯笔记文件夹中的同名目录。
    - `.gitignore` 规则栈：遍历过程中读取 `Workspace` 根目录的 `.git/info/exclude`（若存在）及根目录与每一级子目录的 `.gitignore`，按层级压栈并按 Git 优先级从下到上求值；支持 `#` 注释、转义空格与 `#`、尾斜杠仅匹配目录、前导或中间斜杠锚定相对路径、`*`/`?`/`**` 通配符以及 `!` 否定反选规则。
  - 遍历目录时优先对目录执行忽略判定：若目录被忽略且当前规则栈中不存在可能重新放行其内部路径的 `!` 否定规则，则直接剪枝跳过，不调用文件系统枚举其子项。
  - 忽略后不包含任何可见 Markdown `Document` 的目录继续按既有约定从结果树中剔除，并同步清理 `WorkspaceTreeStore.expandedFolderURLs` 中失效的目录记录。

- **FSEvents 监听同步过滤与 `.gitignore` 联动（macOS App Target）**：
  - `WorkspaceDirectoryWatcher` 复用上述同一套忽略判定逻辑：在 FSEvents 回调中针对每个相对路径检查是否位于隐藏路径、内置忽略目录或被 `.gitignore` 忽略的路径下；若全部变更事件均落在被忽略路径内，则不触发刷新回调。
  - 当检测到 `.gitignore`（或 `.git/info/exclude`）本身发生创建、修改、重命名或删除事件时，监听器必须将其视为有效变更并触发刷新，同时让扫描器与监听器重新加载最新的忽略规则集。
  - 当 `Workspace` 根目录本身结构变动或 FSEvents 上报 `MustScanSubDirs` 等全量重扫标志时，保持现有的保守策略触发刷新。
  - 侧边栏忽略规则只作用于 `Workspace` 目录树展示与监听，不限制用户通过访达、拖入或“打开文件”单独打开并编辑位于被忽略路径中的 `.md` `Document`。

## Testing Decisions

- **测试原则**：所有测试仅通过已确认的高层公开接缝断言外部可观察行为（如序列化出的 Markdown 文本、重新加载后的 `blocks` 与 `canvasProjection`、撤销重做后的文档与选区状态、`WorkspaceTreeStore` 暴露的目录树节点以及 `WorkspaceDirectoryWatcher` 是否触发回调），不直接断言内部解析辅助结构、私有正则或内部忽略规则表示，避免重构内部实现时产生脆弱测试。
- **测试接缝一：`EditorSession`（`LeafCore`）**：
  - 作为 `LeafCore` 唯一高层测试接缝，注入内存版 `AssetStore` 适配器，驱动两类测试：
    - **Markdown 写入保真与引用链接回归测试**：覆盖边界分隔符变动触发往返校验降级而不写坏文档结构、删除/编辑相邻块后引用链接定义仍完整保留且重新加载链接有效、仅含引用链接定义的文档保活、`Source Mode` 删除引用链接定义后不再回写、混用 LF/CRLF 文件只改变改动行换行符、以及脏块内文本不产生多余反斜杠转义。
    - **确定性随机编辑 Fuzzer 测试**：通过 `EditorSession` 公开编辑、选区、IME、表格、代码块、模式切换、保存和撤销重做接口执行多组固定种子随机序列，每步校验全部不变量，并在失败消息中输出可复现参数。
- **测试接缝二：`WorkspaceTreeStore` 与 `WorkspaceDirectoryWatcher`（macOS App Target）**：
  - 使用真实临时目录与真实的 FSEvents 监听驱动集成测试，覆盖：
    - 存在工程特征文件时自动跳过 `node_modules`、`target`、`DerivedData`、`build`、`dist` 等目录，而纯笔记目录中同名的 `build`/`out` 目录仍正常显示。
    - 根目录与嵌套子目录 `.gitignore` 的目录匹配、通配符、`/**/` 深层匹配以及 `!` 否定反选规则，且过滤后无可见文档的目录自动从 `WorkspaceTreeStore.nodes` 移除。
    - 在被忽略目录（如 `target/`、`node_modules/` 或 `.gitignore` 排除路径）内频繁创建/修改大量文件（含 `.md` 文件）时，`WorkspaceDirectoryWatcher` 不触发刷新回调；在未被忽略目录新建 `.md` 文件或修改 `.gitignore` 文件时，正确触发刷新并更新目录树。
- **既有测试先例**：沿用 `LeafCore` 现有的 `EditorSession` 行为测试风格（如 `SourceModeAndReloadTests`、`CrossBlockSelectionAndUndoTests`、`EditorSessionTests`）以及 macOS 集成测试中针对 `WorkspaceTreeStore` 与 `WorkspaceDirectoryWatcher` 的真实临时目录测试先例。

## Out of Scope

- YAML Front Matter 的可视化属性栏编辑与局部行改写（留待中期特性单独立项）。
- 写作体验增强：打字机模式、段落聚焦、专注模式、中英文自动加空格与非正文遮罩拼写检查。
- Finder Quick Look 扩展与文档同级 `Asset Folder` 未引用图片扫描清理。
- 面向 AI Agent 的 `leaf` 命令行工具、自校验块引用协议与 URL scheme 后台定位。
- 面向几十 MB 超大 Markdown 文件的分段流式加载与架构分层静态检查脚本。
- 对全局 `~/.gitignore` 或 Git 子模块跨仓库配置链的完整兼容（本次仅支持当前 `Workspace` 内的 `.gitignore` 与 `.git/info/exclude`）。

## Further Notes

- 领域术语严格遵循仓库根目录的 [GLOSSARY.md](file:///Users/linq/Dev/Leaf/GLOSSARY.md)；实现与测试需继续遵守既有架构决策 [ADR-0001](file:///Users/linq/Dev/Leaf/docs/adr/0001-strict-rendered-block-editor.md)、[ADR-0002](file:///Users/linq/Dev/Leaf/docs/adr/0002-dirty-block-markdown-serialization.md)、[ADR-0003](file:///Users/linq/Dev/Leaf/docs/adr/0003-macos-26-minimum-target.md) 与 [ADR-0004](file:///Users/linq/Dev/Leaf/docs/adr/0004-swift-markdown-over-tree-sitter.md)。
- 后续拆票时可按高内聚竖切分为三张独立实现票：Markdown 写入往返校验与引用定义/混合换行保真、LeafCore 确定性随机编辑 Fuzzer、Workspace 扫描剪枝与 FSEvents 忽略过滤。
