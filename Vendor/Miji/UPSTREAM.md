# MijiCore 冻结来源与维护边界

本目录是 Wumi 的本地 vendored SwiftPM 包，不通过符号链接或运行中的觅迹 App 提供能力。

## 本次冻结

- 来源：觅迹本机开发工作树（只读复制）。公开仓库不记录本机路径，`SOURCE_MANIFEST.json` 的 `source` 字段同样改为仓库名。
- 来源仓库：https://github.com/kbwumin13-sudo/miji.git （从源仓库 origin 只读核对，本次未联网）。
- 源 HEAD：`2b97bd2ec0aeab241d17c8352d99fff1ddac2ec5`。
- 冻结日期：2026-10-21；精确本地时间见证据目录的 `source-manifest.json`。
- 本次取自实际工作树，**并非仅取 HEAD**；保留 MijiCore 的未提交元数据写入、名称去重、类型过滤与缓存增强，以及 OilFind 名称核心的本地修改和新增实现。
- 43 个原始文件中有 10 个相对 HEAD 修改、3 个尚未跟踪。每个文件的工作树 SHA-256、HEAD SHA-256（如有）、字节数、来源状态见证据目录的 `source-manifest.json`；完整原始字节存于 `source-snapshot.tar.gz`，已跟踪改动另有 `source-dirty.patch`。原项目未被写入。
- 2026-10-21 冻结仅包含 Core；2026-10-23 另从同一本机 MIT 项目的 `Sources/MijiApp/MainView.swift`、`AppModel.swift` 和 `SearchKeyAction.swift` 移植搜索界面、分阶段查询及键盘行为到 Wumi 的 `MijiSearchView.swift`、`MijiSearchModel.swift` 和 `MijiSearchKeyAction.swift`。界面沿用觅迹原设计，索引生命周期改接 Wumi 既有单宿主。原项目只读，没有复制数据库、索引缓存、用户配置或其他项目记忆。

证据目录（相对 Wumi 根）：`artifacts/desktop-search-implementation-20261021/miji-vendor/`。该目录是本地验收材料，不随公开仓库发布。

## SwiftPM 与 helper

包要求 macOS 14、Swift tools 5.9，使用 Swift 5 语言模式。仅导出：

- `MijiCore` 库；依赖内部 target `CSQLite`、`CContentIndex`、`OilFindCore` / `COilFind`。
- `miji-extract` 可执行 helper（target 名保留 `MijiCLI`），调用协议为 `miji-extract extract --file FILE`，stdout 是 `ExtractedContent` JSON，失败退出码为 1、stderr 提示错误。

保留全部 MijiCore 源码。helper 从原 MijiCLI 提取 `extract` 分支并收窄参数，不提供 index/migrate/benchmark/search/roots 等诊断命令。`IsolatedContentExtractor` 的 `extract --file` 协议继续沿用。Wumi 的 `MijiIndexHost` 管理数据库写入和索引生命周期，应用包通过 `Contents/Helpers/miji-extract` 提供按需提取能力；不依赖独立觅迹 App。

不引入 MijiApp、独立 MijiAppUI、MijiAppTests，不声明远程包依赖。P0 仅冻结依赖；后续 Wumi 根包已声明本地 MijiCore 依赖。生产迁移、扫描、应用安装和最终窗口验收由 Main 执行，fixture 检查不代替这些验收。

## 许可

- Miji：MIT，Copyright (c) 2026 kbwumin13-sudo，原文见本目录 `LICENSE`。
- Oil Find：MIT，Copyright (c) 2026 Lin Zhihuang，原文见 `Vendor/OilFind/LICENSE`；其固定上游为 v1.6.2 / `0fdc2f3ebd4fb08a020358503d4401fab358b026`，保留 `Vendor/OilFind/UPSTREAM.md` 说明。
- OilFind 的 `DeduplicatedNameIndex.swift` 等本地增强也随本次工作树冻结，不能只用 Oil Find 上游 tag 重建本包。
- SQLite 通过系统 `sqlite3` 链接；Apple SDK 框架由系统提供，未捆绑这些二进制。
- 许可清单见证据目录 `licenses.json`；本包后续随应用分发时需携带上述 MIT 版权和许可原文。

## 维护规则

本目录由 Wumi 维护。禁止同步时直接用源 HEAD 或上游版本覆盖当前树；升级须重新记录源 HEAD、dirty 状态、逐文件摘要与许可证，逐项审阅本地适配并运行 fixture 回归。源项目继续独立开发，本目录不会反向写入源项目。

`SOURCE_MANIFEST.json`、`SOURCE_FILES.sha256` 和证据目录的原始归档始终表示 P0 捕获的来源字节，不是当前适配后源码的成品摘要；原始来源记录不能被本地修改覆盖。P0 的 `verify.py` 中“未适配文件与来源相等”检查只适用于 P0 状态，不能据此拒绝下列已授权的后端适配。

## Wumi 后端阶段的本地适配

- `NameSearchEngine.swift` 增加完整名称命中的同步流式 API `forEachNameMatch`（单词或多词 AND）和 `indexedCount`，不先取前 N 条再执行 Wumi 过滤/计数。`NameMetadata` 仍只常驻原有紧凑名称元数据，没有新增全盘路径或 FileRecord 副本。
- `Models.swift` / `FileScanner.swift` / `SearchDatabase.swift` 和新增 `WumiCatalog.swift` 保留创建时间、目录与包标识。新增 `wumi_file_metadata` 附加表，支持旧 schema 2 缺少该表时只读查询，并由可写打开补表；不清空旧 files、正文、OCR 或根配置。catalog API 按 ID 分页传递有界记录，正文候选通过 FTS 召回并由调用者校验完整 AST。
- `WumiCatalog.swift` 提供显式 SQLite backup，包含已提交的 WAL 内容；`DatabaseLease.swift` 为目标库提供跨进程占用锁。Wumi 的显式迁移入口是 `MijiIndexHost.backup(from:to:isCancelled:)`，不自动寻找或读取觅迹生产源库。backup/helper 生命周期后续由 Main 指定的对应负责人继续维护。
- `IndexService.swift` 增加停止屏障供宿主退出使用；Wumi 通过单个宿主管理扫描、监听、内容提取和名称缓存。显式 fixture 只读模式不启动这些索引任务，也不启用未索引目录的临时扫描。
- `MijiSearchBackend.swift` 位于 Wumi Core，保留 Wumi AST 的树语义，复用原条件执行器；正文未知时的 AND/NOT 不生成伪命中。普通名称走上述名称核心；高级名称叶子使用同一核心的查询内命中 ID 集，避免 SQL LIKE 全表补召回。临时目录索引由 Main 限为最多两个、30 秒过期，供有界按需查询使用。
- 历史记录缺少 `created` 时，不在候选批次构造阶段读取文件元数据。只有 AST 实际到达创建日期谓词，或完整 AST 已确认匹配且需要 `.created` 排序时，才对在线缺失项读取 URL 的 creationDate。AND 内稳定地优先执行名称、glob、扩展名、大小等纯内存条件，不跨 OR/NOT 搬动谓词；日期范围沿用 Wumi 原有编译器，正文未知的三值逻辑保留。每条记录当前评估中的成功、失败读取都只发生一次，过滤与排序共享结果，后续查询重新解析。已有存储日期优先，离线/不可读/已不存在的缺失日期保持 nil；普通名称及其他排序零创建日期读取。排序仍检查全部已匹配项以保证全局 top-K，不只补显示的前 N 条。此补齐不回写数据库、不重建索引，也不建立持久路径缓存。

### 整词与逐字拼音兼容

Oil Find 的逐字读音可能与 Miji 原有 CFString 整词读音不同，例如 `重庆音乐.txt` 的 `zhongqing` / `chongqing`。`CompactNameIndex.swift` 现在保留逐字全拼/首字母，并在整词全拼/首字母不同时追加别名；名称去重后每种中文名只在构建时计算一次，ASCII 路径保持原优化。普通候选和高级名称 AST 都接受这组键，包含多词、排除和混合正文条件；大小写敏感模式继续按原名匹配。

别名复用现有紧凑字节列，只为不同键增加字节；使用 `0xff` 隔开，合法 UTF-8 查询不可能跨别名边界产生伪命中。没有新增全文路径列、SQL LIKE 兜底或另一份全量名称索引。原有 C matcher、名称去重和 core 快照字段布局继续沿用。

`NameSnapshotCache` magic 从 `MJNAME01` 改为 `MJNAME02`，让缺少整词别名的旧名称缓存一次性失效并从 catalog 重建；只影响派生名称缓存，不修改数据库记录或正文。下一次可写宿主安静退出可保存新缓存，之后 warm load 保留两组拼音。首次加载可能比原缓存恢复更慢，生产规模耗时及新增键字节数须由 Main 单独测量，不能套用旧缓存基线。

## Wumi 资源占用阶段的本地适配（2026-10-24）

诊断见 Wumi 根目录 `artifacts/weight-diagnosis-20261024/`（本地记录，不随公开仓库发布）：整盘扫描首尾相接、每轮逐行改写 generation，日用版扫描期写盘约 9–19 GiB/小时。

- 扫描只写新增和变化的行。`SearchDatabase.upsertScannedFiles` 对未变行只做查询，把行 ID 记入 `FileIDSet`；`finishScan`/`finishIncrementalScan` 的 `seen` 版本按这组 ID 删除范围内未见的行，在线、启用与保护路径规则同原 generation 版本。原 generation 接口和测试保留。
- `IndexService` 把整根协调请求（`IncrementalIndexState.FullRescan`）和路径队列分开：新根、重新连接、路径变化、手动重建与重新启用立即执行；丢事件、根变化等自动请求在上一次整根扫描完成 30 分钟后才执行，等待期间路径变更照常处理。丢事件和 RootChanged 只作用于事件所属的根，根目录自身的元数据事件不再触发整根扫描。中断的扫描在重启后从范围起点重来，不再保存遍历栈；旧状态文件读取时迁移。事件检查点每 30 秒批量写入。
- 索引队列改为 background QoS，活动断言改为 `.background`；使用电池、低电量模式或温度过高时暂停正文提取和自动整根协调，路径变更照常更新。整根请求原因、开始、完成（写入与删除行数）和电源状态通过 `os.Logger`（subsystem `local.miji`）记录。提取 helper 也以 background QoS 运行。
- `FileWatcher` 在 FSEvents 队列只转交事件，过滤与入队在单独队列执行；路径规范化在加锁前完成，每个事件和每个根各一次。路径入队只追加，合并与去重在取出队列、写盘或超过 4,096 条时进行。
- 待处理路径合并时，上限改为 8,192 条，并且不越过第 4 层目录；合并后仍超过 16,384 条，就改为一次推迟执行的整根协调。原先上限是 2,048 条，超过后会一路合并到 `Users/<name>` 这类宽范围，整根扫描一结束又几乎重扫一遍。
- 子树范围查询拆成“路径本身”和“后代区间”两条语句。原 `relative_path=? OR (relative_path>=? AND relative_path<?)` 只能用到 `root_id`，每次局部扫描的清理都会读完该根的全部索引项（生产库约 400 万行）。`finishIncrementalScan` 两个版本和名称引擎的回退刷新都已改写。
- 名称快照改为直接映射缓存文件。`OilFindCore/MappedStorage.swift` 提供私有映射、对齐分段写入器和 `SegmentedArray`（映射段加内存追加段，映射段的写入只落在进程私有页）。`NameSnapshotCache` 升为 `MJNAME03`，各列按 16 字节对齐分段并以 SHA-256 校验；`MJNAME02` 读取一次后改写。从 SQLite 或旧缓存建成的快照立即写成映射缓存；内存追加行超过 262,144 行，或未排序尾部/墓碑过多时，宿主在 utility 队列压缩重写。搜索面板显示时预读映射。

## Wumi 索引时间片适配（2026-10-26）

`IndexWorkScheduling` 为目录元数据和正文提取提供有界时间片。目录保留扫描会话、迭代器及已见 ID，真正遍历完成才清理过期行；整根核对和局部变更可交替推进，局部已核对范围保护同期新插入项。所有根和范围共享元数据时间及条数预算，短文件范围在同片继续处理，随后通过 `asyncAfter` 让出队列。正文在文件边界检查预算，不因超时片而取消有效 OCR。静止时停止续片，停止服务会取消等待中的工作。真实写入和清理才通知目录变化。

Wumi 的本地键鼠事件接入已有 `setUserActive` 门控，输入停止 350ms 后恢复；仅保持前台不暂停索引。稳定续片不再提前保存事件检查点，普通事件保留原有 30 秒合并落盘，根变化、范围接管/完成与停止仍可靠保存。范围、持久格式、全文/OCR 和电源策略保持原有契约。调度测试使用可注入时钟和排队器验证多次让出后的完整性、批量增量吞吐、全盘与局部及多根公平、输入暂停恢复、停止、静止不空转和事件落盘后重放。

## 本地验证

在本目录执行 `swift test -c release`。只复制了六个以临时 SQLite 或内存构造数据的上游测试文件，另增 `VendoredFixtureTests.swift` 验证全文及固定 OCR 结果持久化、只读重开与离线/恢复查询，`WumiCatalogTests.swift` 验证旧 schema 补表和 WAL backup。未复制上游生产扫描器、IndexService 或真实 OCR 提取测试；`ScanSchedulingTests.swift` 是 Wumi 自己的扫描写入、范围清理、事件分流、状态迁移与冷却/电源调度测试，`NameSnapshotCacheTests` 和 `DeduplicatedNameIndexTests` 覆盖 v3 映射、v2 转换、映射后变更与压缩。名称大规模基准默认条件跳过，需显式环境变量才运行；本轮未启用。

整词/逐字拼音、别名边界、序列化/缓存重启、旧 magic 失效回归分别位于 `NameSearchEngineTests`、`DeduplicatedNameIndexTests`、`NameSnapshotCacheTests`。Wumi 的真实临时文件创建日期补齐、完整排序计数与名称/高级查询拼音一致性回归位于根包 `Tests/DirDeskCoreTests/MijiBackendTests.swift`；读取计数回归覆盖名称/glob 先排除、跨批次候选、重复日期及失败读取仅一次、排序只读取已匹配在线缺失项、OR 短路、NOT/未知正文、取消后不发布行。所有数据库和文件均由测试在临时目录创建，不访问生产库或 Main 的生产副本。

## 觅迹 1.2.0 预览与定位同步（2026-10-31）

本轮来源为独立觅迹的公开 tag `v1.2.0` / commit `56c3cd9bd6d764fd1e0a7202a8dade40cd7ae68c`（https://github.com/kbwumin13-sudo/miji/releases/tag/v1.2.0）。原 P0 来源清单仍保留，未覆盖。新清单 `PREVIEW_SYNC_1_2_0.json` 记录本轮上游文件摘要和 Wumi 对应位置。

- Core 定向合入 `ContentPageRange`、可选 `ExtractedContent.pageRanges`、提取上下文的UTF-8范围及PDF文字层／OCR按页记录；兼容旧JSON和既有schema。Wumi额外文件元数据、目录扫描、索引时间片、名称映射缓存、后台QoS和提取进程树回收均保留。
- UI 由 Wumi 的 `Sources/DirDesk/Search/MijiSearchModel.swift`、`MijiSearchView.swift`、`MijiSearchKeyAction.swift` 及新增的 `MijiPreviewResolver.swift`、`MijiPreviewMedia.swift`、`MijiResultPreviewPane.swift` 承接；全局面板尺寸适配位于 `GlobalSearchController.swift`。窄嵌入区域改为上下布局。
- 右侧预览、摘要高亮、文件复制、PDF匹配页／阅读窗口、代码行定位、网格与按需媒体播放复用 Wumi 唯一宿主的只读连接；没有新增索引写入者，不自动读取或迁移独立觅迹的生产数据库。可见性门控、名称刷新与正文缓存、文件操作和定位回调继续沿用Wumi契约。
- 新增 `PDFPageMapTests.swift`（按本地codec入口适配），扩展应用的 `DebugMijiRun` 验收代码行、页码、离线映射、版本变化、预览去重与隐藏释放、剪贴板和焦点。验收与构建日志在根目录本地 `artifacts/miji-1.2.0-sync-20261031/`，不随公开仓库提交。

## 觅迹 1.2.1 自适应预览同步（2026-11-07）

来源为独立觅迹 1.2.1 的 `97b21e69eadeeae7e289c3e9b41214db6e2aaa92`，文件来源摘要见 `PREVIEW_SYNC_1_2_1.json`。此次仅适配搜索 UI；沿用已交付 Wumi 1.2.4 基线，索引宿主、只读 UI 连接、扫描调度和持久格式保持原样。

- `MijiSearchPreviewPolicy` 用结果元数据选择自动／显示／隐藏模式；纯应用、文件夹、压缩包和无正文的其他文件采用紧凑列表。整组结果决定分栏，选择和异步加载结果不改变窗口尺寸。手动模式在本次搜索会话内保留。
- 内容预览保留 PDF 页码、代码行、正文和按需媒体播放，固定文件头与操作、可滚动正文和可复制路径；加载与失败状态使用原生控件。窄嵌入视图继续使用上下布局。
- 预览只为可见且有内容的选中结果加载；隐藏／关闭取消任务并释放模型内容与 PDF，缩略图取消生成并受原有 24 MiB 缓存上限和关窗清理约束，媒体卸载时停止并释放播放观察。
- `DebugMijiRun` 继续仅在显式临时数据库和只读模式运行，补充自动紧凑、手动模式、混合结果稳定尺寸和隐藏释放回归。

本地 TXT／Markdown／代码没有索引正文时，保留系统原文件预览回退；此回退不提取或写入索引。Wumi 的 GeometryReader 分栏显式填满可用尺寸，保留 800 点紧凑、1060 点分栏及窄嵌入上下布局。

## Wumi 升级与通知契约修复（2026-11-07）

- 保留旧版显式保存的排除项；缺少旧键时继续沿用迁入目录的原默认。用户保存但尚未应用的目录设置记录为 pending，宿主成功应用相同快照后才清除；已单独禁用的根不因应用列表而启用。另以偏好记录因移出显式列表而禁用的根 ID，重新加入时仅恢复此组；独立开关清除该来源，禁用前保存来源、恢复成功后移除来源。
- 加载期间的索引选项通过 pending host 交接，宿主启动使用最新配置。目录事件先发布当前根元数据，查询计划再刷新。
- `IndexService.onContentChange` 在原有正文完成／失败提交后，以及扫描因文件签名变化实际解除正文关联后发通知；新增的批次统计只观测既有写入，未变化扫描不失效，不改变提取、SQL 写入语义、扫描或调度策略。Wumi 将其合并为正文代次，使旧正文缓存失效；普通目录元数据仍复用缓存，可见性与两秒限频保持。首次索引就绪和正文删改可在查询不变时更新。

窄嵌入区域继续上下布局，将结果区从可用高度的 48% 调为 25%，为固定文件头、路径与 PDF 正文保留可见高度；800 点紧凑与 1060 点分栏宽度不变。

原文件 Quick Look 预览以普通 `NSView` 容器承载 `QLPreviewView` 子视图，避免 SwiftUI 直接拆卸 Quick Look provider 时的激活生命周期断言。子视图关闭跟随显式 dismantle，关闭窗口后释放宿主与预览；不通过保留整棵搜索视图回避释放。

宿主的 pending 与已安装状态均由同一 setupQueue 保持生命周期所有权。后继创建前完整关闭前任，迟到的已取消 MainActor 安装任务只向该队列排清理；退出同样在队列上接管并关闭，避免租约释放尚未完成就创建新宿主。


## 内置觅迹 1.3 搜索同步（Wumi 1.2.6）

来源为 Miji PR #2 的已批准 head 731345324b22ae1d383d62692428835827ca7e8e，普通 merge 39a086a1aba1ea3656e575578a91f9f9c60edca9 的 tree 相同。上游正式包源码为 13fe444c8dbb191f115471944fe4c49d00c4b3d9，到批准 head 仅评估文档变化。逐项来源、摘要和保留项见 SEARCH_SYNC_1_3_0.json；旧来源清单继续表示各自历史基线。

本次定向同步有界正文候选、强正文/名称合并、请求快照与动作门禁、明确状态和系统外观。为使旧 Wumi 核心接上 1.3，另带入其 UTF-8/字形边界精确校验、locationTier 以及只读快速 JSON 读取器；遇到 pageRanges、未知字段等仍回退 JSONDecoder。ContentCodec 的 pack/unpack、持久格式和写入路径保留。

Wumi 的当前目录计划、双只读查询连接、两秒通知合并、正文缓存失效、唯一索引宿主/lease、已有扫描/提取/调度/范围和高级搜索均保留。动作仍走 Wumi 原有打开、定位、Quick Look 和文件操作路由；在延后的菜单与媒体回调捕获请求快照。预览继续使用 Wumi 的 Quick Look 子容器并正常释放整棵 host，不能直接覆盖成独立 Miji 保留 panel 的实现。窄嵌入上下布局、800/1060 宽度及手动预览偏好保留。

上游质量/性能结论不是 Wumi 实测。本项目测试与隔离 GUI 结果在本轮发布说明中单列；未启用语义实验，也不为升级重建生产索引。


Wumi 请求/动作适配还区分扫描暂停与留存结果身份：暂停根的当前查询及当前目录查询仍可使用保留结果。云占位文件的元数据定位与显式打开只检查当前快照、在线根和路径存在；预览/播放/原有本地复制入口继续要求本地内容。按钮按各自动作能力启用。目录补查仅因真实候选/时间/字节预算而停止，普通 top-K 截断继续扩展；沿用绝对目录边界与取消。对应隔离模型回归含 650 项同名子目录干扰，云可用性以存在的临时文件及拒绝本地内容的 provider 可靠重现，没有操作真实 iCloud 账户。


右键 Wumi Copy/Cut、CopyTo/SendTo 与中转站沿用 1.2.5 各入口的 URL/文件处理流程：前置只检查当前快照、根/路径身份、在线和路径存在；不使用预览正文可读性否决这些显式操作。⌘C/预览栏复制保留原 localURL 门禁。剪贴板 helper 仅增加可选目标 pasteboard 以隔离回归，默认仍为 general；目标选择与中转站默认回调仍指向原实现及错误处理。没有新增后台服务或持久配置。


## 觅迹 1.3.1 索引调度同步（Wumi 1.2.8）

源提交为 `925bcbc166e3516f79bed7a79008747b220c6d8d`。文件摘要、基线和来源许可证见 `INDEXING_SYNC_1_3_1.json`。

- FSEvents 使用 500 ms 批次。持久收件箱保存精确文件事件及其认领状态，让它们在较大的目录扫描期间优先执行。整根与普通局部扫描沿用 Wumi 的轮转、共享时间片、已见行集合和自动整根扫描的电源/冷却策略。应用退出后，未完成的遍历从作用范围起点重放，避免重新引入每行 generation 写入。精确事件的认领同步写入普通 `inFlight`，供旧版降级后重放。
- 一条串行队列负责较轻的提取，一条串行队列通过现有 helper 处理 OCR 和较重文档。原索引队列仍独占数据库写入。提交前核对生命周期、文件签名和根状态，宿主在放开数据库租约前等待提取、写入回调和名称缓存落盘。焦点输入暂停派发，已完成且有效的正文仍可提交。休眠、电源限制和关闭会取消进行中的提取。
- 完整字节一致的图片和 PDF 可复用进程内的有界提取结果。文件仍各自入库，警告结果不进入复用缓存。沿用 Wumi 的创建时间、目录、包及已有索引、迁移和查询协议。扫描的无变化行仍不重写。

## 觅迹 1.3.3 查询优化同步（Wumi 1.2.9）

从觅迹 `v1.3.3` 的核心提交 `d4b3e3e00b67aa2d9c575c079c9b8b14ce199f80` 同步选择性路径查询和正文包头读取。名称引擎先筛选名称和元数据，少量候选按行 ID 读取路径，宽查询仍用顺序扫描。正文候选在同一只读事务中使用 SQLite 增量 BLOB 游标读取包头。

保留 Wumi 的排序规则、名称快照格式、独立名称/正文读连接、索引写宿主和高级布尔搜索。此批改动不修改数据库列、正文格式或索引写入协议。上游文件及许可摘要见 `SEARCH_SYNC_1_3_3.json`。

## 觅迹 1.4.0 同步（Wumi 1.3.0）

来源为觅迹正式 tag `v1.4.0`，提交 `74ed57767273cb824fcd27a9b7fbb2e079b4d9be`，MIT。固定来源见 `SEARCH_SYNC_1_4_0.json`。

- Wumi 全局搜索采用原版搜索浮窗、应用与剪贴板浏览、最近文件和预览布局，以及随显示刷新驱动的窗口动效。入口沿用 Wumi 快捷键与全局搜索生命周期。
- 从 Core 同步最近文件排序和文件类型排除。打开记录使用附属本地文件，绑定当前索引的设备与 inode，隔离只读宿主不会产生记录。索引 schema、WAL、路径过滤和正文缓存沿用 Wumi 已有实现。
- 复用 Wumi 的索引宿主、已有授权检查、预览资源释放和文件操作契约。狭窄的内嵌搜索继续使用其现有容器，和全局浮窗共用此版 Core。

## 觅迹 1.4.1 搜索窗口同步（Wumi 1.3.1）

来源为觅迹 `v1.4.1`，提交 `83c5ebfc9a0df4311ee6a8cfe7f3ed71dd6bb514`。同步搜索框的原生占位文字与剪贴板图片预览，在 Wumi 的窗口事件处理中清除输入法组字时的选中结果标题。继续使用 Wumi 的索引宿主和文件操作入口。

## Wumi 1.3.2 本地索引优化

Wumi 对内置版的整盘扫描收尾使用分片清理。处理已持久化的局部扫描积压时，合并保存进度，新增事件的路径与游标仍在扫描前一起落盘。沿用现有 SQLite 和增量状态文件格式。

## 觅迹路径查询优化（Wumi 1.3.3）

从觅迹提交 `2f308849ea965218d5fad4410b829801523263fe`、`8a5cb8c64932e8a6996a9a4e7034591802a0a00c` 和 `88ad84a236e5e3cc27d709d2a9bc5d26b3568906` 同步普通名称搜索的路径筛选，沿用 MIT 许可。广域查询允许 SQLite 从现有的 `(root_id, relative_path)` 索引直接读取路径和行 ID，结果继续由 Wumi 的排序器决定。可打印 ASCII 路径词在纯 ASCII 或含基本汉字的路径上直接匹配 SQLite 的 UTF-8 字节，其余路径和查询词沿用 Swift 的 Unicode 规范化。

高级布尔搜索、`MJNAME03` 名称缓存和索引宿主沿用 Wumi 的实现。

## 觅迹 1.5.0 → Wumi 1.6.0

以 [Miji v1.5.0](https://github.com/kbwumin13-sudo/miji/tree/e000092bf45679b27b55109abc038c7b93b04ac9) 为基准，接入日期、大小和目录条件、临时文本补查、稳定正文编码、同文折叠、常用搜索、覆盖诊断、额外收录目录和失败项重试。上游与适配后文件摘要见 `SEARCH_SYNC_1_5_0.json`。

- 沿用 Wumi 的映射名称缓存。临时补查先按扩展名、时间和大小筛出有界候选，再用目录表的 locationTier 和目录前缀复核，避免为旧缓存新增一整列或重建数据库。候选截取次序可能与独立版有差异。
- 保留 Wumi 的绝对路径边界、后台可见性检查、高级布尔搜索、打开文件路由和单写入宿主。临时结果使用稳定负 ID，不记入名称打开历史。临时正文不持久化。
- 正文目录规则接入现有增量队列，重试走已有写入队列并使旧扫描游标失效。保留 Wumi 的七区监听、断点恢复和低负载调度。维护选项默认保留已存正文及离线位置。
- 保留内置提取助手的最小参数集合。独立版的启动器、调试环境变量、迁移和压缩 CLI 不作为 Wumi 的第二个入口。
