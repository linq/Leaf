# 03: Workspace 构建与 `.gitignore` 过滤及 FSEvents 监听降噪

**What to build:** 当用户将包含代码仓库的本地文件夹作为 `Workspace` 打开时，让侧边栏目录树自动跳过第三方依赖目录、代码工程下的构建输出目录以及各级 `.gitignore` 排除的路径，并同步过滤 FSEvents 监听器在这些被忽略路径下收到的高频写入事件，使开发者在打开代码仓库写文档的同时运行构建或依赖安装不会污染侧边栏也不会持续触发重扫。

**Blocked by:** None (can start immediately)

**Status:** ready-for-agent

- [x] `Workspace` 目录扫描始终剪枝明确属于依赖或缓存的非隐藏目录（如 `node_modules`、`Pods`、`Carthage`、`__pycache__`、`DerivedData`），不进入其内部枚举子文件
- [x] 对通用命名的构建输出目录（如 `target`、`build`、`dist`、`out`、`vendor`、`venv`），仅当其所在目录或祖先目录存在常见工程特征文件（如包管理清单、构建脚本或工程文件）时予以跳过；普通纯笔记 `Workspace` 中同名子目录内的 Markdown `Document` 不受误过滤
- [x] 扫描过程解析 `Workspace` 根目录的 `.git/info/exclude`（若存在）及根目录与各级子目录的 `.gitignore`，按层级覆盖求值，支持 `#` 注释、转义字符、目录尾斜杠 `/`、锚定路径、`*`/`?`/`**` 通配符以及 `!` 否定反选规则；当被忽略目录下不存在可能命中的 `!` 反选规则时直接剪枝不向下遍历
- [x] 经忽略规则过滤后不再包含任何可见 Markdown `Document` 的目录不出现在 `WorkspaceTreeStore.nodes` 中，并同步清理 `expandedFolderURLs` 中已失效的目录记录
- [x] `WorkspaceDirectoryWatcher` 复用同一套忽略判定逻辑：FSEvents 收到全部落在隐藏目录、内置忽略目录或 `.gitignore` 忽略路径下的文件或目录变更时，不触发刷新回调；当 `.gitignore` 或 `.git/info/exclude` 本身被创建、修改、重命名或删除时，触发刷新并重新加载最新忽略规则
- [x] 侧边栏忽略规则仅影响 `Workspace` 目录树展示与监听，用户仍可通过访达或显式打开文件正常打开、编辑和保存位于被忽略目录中的单个 `.md` `Document`
- [x] 通过 `WorkspaceTreeStore` 与 `WorkspaceDirectoryWatcher` 在真实临时目录上的 macOS 集成测试覆盖内置依赖目录剪枝、工程特征文件区分纯笔记同名目录、多级 `.gitignore`（含 `**` 与 `!` 反选）、被忽略目录高频写入不触发回调以及修改 `.gitignore` 后即时刷新目录树，且 `xcodebuild test` 全量通过
