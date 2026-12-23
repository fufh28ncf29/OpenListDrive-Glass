# 数据安全与一致性设计文档 (Data Safety & Consistency)

> **核心原则：数据可靠性绝对优先于界面与功能数量。任何静默数据丢失、错误覆盖、误删或虚假“已同步”状态均视为阻断发布级缺陷。**

## 1. 十大核心数据安全防线

### 防线 1：上传成功二次确认机制 (`Upload Confirmation`)
- `OpenListClient.uploadFileStream` 在 `PUT /api/fs/put` 返回 `code == 200` 后，**不会直接标记文件已同步**。
- 必须紧接着调用 `POST /api/fs/get` 确认目标路径真实存在、文件字节大小与本地完全一致；当存储驱动返回 `sha256` / `sha1` / `md5` 时，流式计算本地文件校验和并比对。任一环节失败均抛出 `OpenListError.uploadVerificationFailed` 或 `.checksumMismatch`。

### 防线 2：严格区分网络/服务端异常与文件不存在
- 实测发现 OpenList v4 在对象不存在时返回 `code == 500, message == "failed to get obj: object not found"`。
- `OpenListError.fromAPIResponse` 将明确的 `object not found / file not found / storage not found / 404` 归类为 `.notFound`；而超时、断网、DNS 失败、普通 500/502/503、限流等归类为 `.networkError` 或 `.serverError`。
- **绝对不变量**：远程目录扫描一旦失败，同步引擎立即中止当前周期并保持本地文件完整，**严禁将请求失败或空异常当作云端删除**。

### 防线 3：杜绝虚假“全部已同步”状态
- 每次同步周期结束后，系统检查：
  1. 本周期是否存在 `skippedErrorCount > 0`；
  2. SQLite `indexed_items` 中是否仍有处于 `local_modified / uploading / conflict / error` 状态的文件；
  3. 是否触发了认证失效暂停（`.pausedAuthExpired`）或批量删除保护（`.pausedMassDeleteGuard`）。
- 只要上述任一条件成立，状态绝不切回 `.idle`（“已同步”）。

### 防线 4：文件冲突副本保留 (`Conflict Copy Preservation`)
- 无论在独立目录双向同步还是 File Provider 的 `modifyItem` 中，只要检测到云端版本指纹（`contentVersionFingerprint`）在本地编辑基准版本之后发生变更：
  - 系统自动保留用户的本地版本为 `<原名> (冲突副本 <主机名> <yyyy-MM-dd HH-mm-ss>).<扩展名>`；
  - 将冲突记录写入 SQLite `sync_conflicts` 表并在菜单栏与同步界面高亮提示；
  - 绝不静默覆盖用户未同步的本地编辑。

### 防线 5：大规模删除安全保护 (`Mass-Delete Safety Guard`)
- 同步引擎在执行任何删除前，先汇总本次周期的待删除清单。
- 若待删除数量 ≥ 阈值（默认 20，可配置）或占已追踪文件比例 ≥ 35%（且至少 5 个文件），立即拦截所有删除操作，切换为 `.pausedMassDeleteGuard`，写入审计日志，必须由用户在界面显式确认后才放行。

### 防线 6：认证失效自动暂停
- 任何请求返回 HTTP 401 或 OpenList `code == 401`（含 Token 过期/失效），尝试使用 Keychain 密码刷新一次；若仍失败，立即将站点标记为 `.expired` 并自动暂停该站点同步，防止重复报错或错误状态推断。

### 防线 7：跨网盘安全迁移（先复制确认，后删除源）
- `TransferEngine.runCrossDriveTransfer` 执行跨网盘迁移（`.crossDriveMove`）时：
  1. 同站点优先发起 OpenList 服务端复制任务并轮询 `/api/task/copy/info` 直至 `state == 2`；跨站点则先流式下载至隔离临时目录，再流式上传至目标站点；
  2. 进入 `.verifying` 状态，查询目标站点 `POST /api/fs/get` 校验目标存在、非目录、字节数与源完全一致（及支持时的 Hash 一致）；
  3. **仅当全部校验通过后**，才调用源站点的 `POST /api/fs/remove`。校验失败时立刻中止并保留源文件。

### 防线 8：原子化本地缓存写入与未上传文件保护
- 所有下载和配置写入均先写入同目录隐藏临时文件（`.openlistdrive.tmp`），调用 `synchronize()` 落盘后通过 `FileManager.replaceItemAt` 原子替换目标文件，防止半截损坏文件被应用读取。
- `CacheManager.evictSafely` 与 `clearSafeCache` **强制跳过** `isPinnedOffline == true` 及 `syncState.hasUnuploadedLocalData == true`（`local_modified / uploading / conflict / error`）的条目。

### 防线 9：禁止与 File Provider 双引擎重叠同步
- `FileProviderIPC.validateNoFileProviderOverlap` 拦截所有指向 `~/Library/CloudStorage` 及其子目录的独立本地同步任务，从根源杜绝两个同步引擎竞争同一目录导致的死循环与文件损坏。

### 防线 10：持久化队列与关键操作审计日志
- 元数据数据库启用 SQLite3 **WAL 模式 + FULLMUTEX + 外键约束 + busy_timeout=5000ms**。
- 所有传输任务持久化于 `transfer_tasks` 表，断网或进程崩溃重启后自动将 `running/verifying` 任务恢复为 `queued` 继续执行（下载支持 HTTP `Range` 续传）。
- 所有关键创建、修改、删除、缓存清理、认证暂停与批量删除拦截均写入 `audit_logs` 表供审计排查。
