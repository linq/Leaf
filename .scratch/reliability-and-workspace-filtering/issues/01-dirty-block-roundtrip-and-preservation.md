# 01: Dirty Block 往返语义校验、引用链接定义保活与混合换行保真

**What to build:** 强化 `LeafCore` 在 `Rendered Mode` 下保存本地 `Document` 的保真能力，让用户编辑外部已有 `.md` `Document` 并保存时，既继续只重序列化改动过的 `Dirty Block` 以最小化 Git diff，又确保写出结果重新解析后与内存文档结构完全等价；同时保活文件级引用链接定义（`[label]: destination`）、逐行保留跨平台混用 LF/CRLF 文件中未改动行的原有换行符，并收紧修改块内多余的反斜杠转义。

**Blocked by:** None (can start immediately)

**Status:** ready-for-agent

- [x] 在 `Rendered Mode` 序列化 `Document` 时，对 `Dirty Block` 增量保真结果执行保存前语义往返校验（通过内部 `MarkdownParsing` 重新解析并与内存 `Block` 语义比对，覆盖块顺序、块类型与属性以及归一化后的 `Inline Run` 文本、行内样式与链接目标，忽略 `BlockID`、脏标记与非语义格式差异）
- [x] 当增量保真输出未通过往返校验（例如编辑或删除相邻块后残留分隔符破坏解析边界）时，先降级为仅重写紧邻 `Dirty Block` 两侧的规范分隔符并保留未改动块原始切片，仍不通过时再降级为可稳定往返的规范化序列化输出；若规范化输出在边缘构造上自身也无法精确往返，则回退保留第一级保真结果
- [x] 解析阶段独立提取非代码块内的 CommonMark 引用链接定义（含可选标题及多行标题定义）；在 `Rendered Mode` 删除、合并或编辑相邻可见 `Block` 时，原位置未被保留的引用链接定义按原始顺序补充到文档末尾，保证重新打开后未改动块中的引用链接依然有效
- [x] 打开仅包含引用链接定义而无可见正文的 `Document` 时，保持单个可编辑空段落，未改动时原样保留定义，新增正文后保存时同时保留原有定义；在 `Source Mode` 中显式修改或删除引用链接定义并切回 `Rendered Mode` 或保存时，以 `Source Mode` 的修改为准不再回写已删除的旧定义
- [x] 对同一份 `Document` 中混用 LF 与 CRLF 的情况，保存后未改动行逐行保留各自原有换行符，修改或新增行沿用邻近行或文档默认换行符；单一换行符文档保持原有快路径
- [x] 重序列化 `Dirty Block` 内普通文本时避免对不会产生语法歧义的字符过度添加反斜杠转义，且由往返语义校验兜底防止漏转义导致解析偏移
- [x] 全部通过 `EditorSession` 公开接缝（`load`、编辑与模式切换接口、`blocks`、`serializeMarkdown`、`markSaved`）补充回归测试，覆盖上述每一项场景并保证 `swift test` 在 `LeafCore` 全部通过
