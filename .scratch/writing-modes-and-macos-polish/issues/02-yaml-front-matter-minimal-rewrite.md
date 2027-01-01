# 02: YAML Front Matter 最小行改写与按需属性区

**What to build:** 为本地 `.md` `Document` 增加 YAML Front Matter 支持：打开顶部带合法 `---` Front Matter 的文档时，将其剥离为文档级元数据并在画布顶部以紧凑可折叠的原生属性区呈现（不误解析为分割线或正文 `Block`，也不污染 `Outline`）；无 Front Matter 的文档画布保持零视觉负担，仅在用户主动添加属性时出现。编辑属性时采用最小行改写策略，只重写受影响属性对应的行，保留原有注释、空行、键顺序、引号风格和不可识别的复杂 YAML，并纳入统一 `Undo`/`Redo` 与 `Source Mode` 同步。

**Blocked by:** None (can start immediately)

**Status:** ready-for-agent

- [ ] `MarkdownParsing` 在文档起始处（兼容可选 UTF-8 BOM）识别合法的 `---` 包裹 YAML Front Matter 并剥离为独立原始切片，不再将其解析为分割线或段落 `Block`，也不进入正文 `Outline`
- [ ] `LeafCore` 提供 Front Matter 结构化模型，支持 6 种受控类型（文本、列表、数字、复选框、日期、日期时间）与用于嵌套对象、多行块文本或锚点等复杂 YAML 的只读原始条目；对 `tags` 与 `aliases` 兼容单值写法并在追加项时平滑转为列表
- [ ] 实现基于原始行的最小改写器：未修改 Front Matter 时原样写回原切片与换行风格；新增、修改、重命名、切换类型或删除属性时仅重写受影响属性对应行，保留其余未改动属性、YAML 注释、空行、键顺序、引号风格与复杂 YAML；对易产生 YAML 类型歧义的文本自动补双引号
- [ ] 删除最后一个属性时连同起止 `---` 分隔线及紧随多余空行一并移除；对原本无 Front Matter 的文档新增首个属性时在顶部生成规范 `---` 区块；所有 Front Matter 变更均进入 `EditorSession` 统一 `Undo`/`Redo` 栈并与 `Source Mode` 双向同步，且不影响正文 `Dirty Block` 增量保真保存
- [ ] `EditorCanvasHost` 顶部按需挂载与正文同阅读宽度对齐的紧凑原生属性区：无 Front Matter 时完全隐藏不占空间，提供菜单入口向文档添加首个属性；支持折叠/展开（会话内记忆）、原地编辑 6 种类型（列表以紧凑标签增删）、点击属性名切换类型/重命名/删除、只读等宽显示复杂 YAML，以及一键切入局部多行 YAML 源码框编辑并支持 `Esc` 放弃
- [ ] 通过 `EditorSession` 单元测试与 `EditorCanvasHost` macOS 集成测试覆盖解析、最小行改写保真、末项删除移除分隔线、复杂 YAML 保留、撤销重做、`Source Mode` 同步与属性区交互，且 `swift test` 与 `xcodebuild test` 全部通过
