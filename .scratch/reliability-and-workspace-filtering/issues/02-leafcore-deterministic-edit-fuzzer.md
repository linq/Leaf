# 02: LeafCore 确定性随机编辑 Fuzzer 与引擎不变量回归

**What to build:** 在 `LeafCore` 测试套件中建立确定性随机编辑 Fuzzer，通过 `EditorSession` 公开接口模拟大量覆盖复杂编辑路径的随机操作序列，在每一步验证文档模型、`Document Selection`、`Flow Segment` 与 `Heavy Block` 投影、保存往返一致性以及全量撤销重做的全部不变量，并修复固定种子集下暴露出的引擎边界缺陷。

**Blocked by:** 01: Dirty Block 往返语义校验、引用链接定义保活与混合换行保真

**Status:** ready-for-agent

- [x] 在 `LeafCore` 测试目标中实现无外部依赖的确定性 PRNG 与随机编辑驱动器，所有动作严格通过 `EditorSession` 公开接口执行，不依赖内部私有状态或私有编辑辅助方法
- [x] 预置多类种子 `Document`，至少覆盖空白文档、包含标题/段落/多级引用/有序无序与任务列表/行内样式与链接/表格/代码块/图片/分割线/HTML 块的综合文档，以及包含引用链接定义与混合换行符的外部 Markdown 文档
- [x] 随机操作池覆盖主要用户编辑动作：单点与跨块 `Document Selection`、表格单元格选区与导航、普通文本输入、IME 组合态开始/更新/提交与取消、块级与行内 `Input Rule`、回车拆分、退格与前向删除、块类型转换、列表层级调整与任务勾选、表格行列增删与对齐切换、代码块编辑与语言切换、插入图片与分割线、查找替换、剪贴板复制粘贴、切换 `Source Mode` 与 `Rendered Mode`、`markSaved` 以及 `Undo`/`Redo`
- [x] 每执行一步随机操作后立即断言全部不变量：`blocks` 非空且所有 `BlockID` 唯一；当前 `Document Selection` 与表格单元格选区端点存在且 UTF-16 偏移合法；`canvasProjection` 无遗漏无重复地按顺序覆盖全部 `blocks` 且不存在相邻的两个 `Flow Segment`；各 `Block` 的 `Inline Run` 结构合法且代码块与分割线不携带意外行内样式
- [x] 定期及每轮随机序列末尾校验保存往返语义一致（将 `serializeMarkdown()` 重新加载进全新 `EditorSession` 后文档语义等价），以及全量连续 `Undo` 后再全量 `Redo` 回到等价状态
- [x] 默认测试固定运行适合 CI 耗时预算的种子数与步数，同时支持通过环境变量覆盖起始种子、种子数和步数以进行深度压力回归；任何断言失败时输出可一键复现的种子编号、步骤序号和已执行操作摘要
- [x] 排查并修复默认固定种子集及本地扩展压力种子集运行过程中暴露出的 `EditorSession` 边界缺陷，保证 `swift test` 在 `LeafCore` 全量稳定通过
