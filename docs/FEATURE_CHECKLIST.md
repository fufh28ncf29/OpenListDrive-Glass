# OpenList Drive 53 项需求对照与完成清单 (Zero Developer-Signing Edition)

> 已全面移除依赖付费 Apple 开发者账号签名的 File Provider Extension / App Groups / `SMAppService` 限制，全部非签名核心需求均已原生实现并通过真实 OpenList v4.2.10 验证。

## 1. 访达集成（零开发者签名替代方案）

| 需求 | 状态 | 实现方式 |
| :--- | :---: | :--- |
| Finder 云盘入口 | 🟢 替代实现 | 通过 OpenList 内置 `/dav` 实现一键 **原生 macOS WebDAV 访达挂载** (`WebDAVMountManager`)，挂载到 `/Volumes` 并支持卸载与自动挂载；零开发者签名、零 macFUSE。 |
| 多个网盘及服务器挂载 | 🟢 已实现 | 支持本机 OpenList、NAS/VPS/Docker 远程 OpenList 及独立 WebDAV 服务器分别挂载到访达。 |
| 离线可用 / 本地编辑 / 拖拽上传 | 🟢 替代实现 | 配合 **FSEvents 本地目录双向同步**，任何本地目录（文稿/下载/图片/电影/工作资料）在 Finder 中均可原生编辑、拖拽、离线使用并自动同步至云端。 |
| File Provider 扩展（在线占位符 / 系统角标 / 右键释放空间） | ⏭️ 已移除 | 依赖付费 Apple Developer Team 签名与 App Group Provisioning Profile，按要求已从工程与安装包彻底移除。 |

## 2. 同步引擎（10 / 10 全部实现）

| 需求 | 状态 | 模块 / 实现 |
| :--- | :---: | :--- |
| 本地与云端双向同步 | 🟢 已实现 | `SyncEngine`（含实测验证） |
| 本地任意目录同步（文稿/下载/图片/电影/加密目录） | 🟢 已实现 | `LocalFSEventsWatcher` + 5 套常用场景模板（`SyncTaskPreset`） |
| 单向上传 / 自动备份（永不删云端）/ 单向下载 | 🟢 已实现 | `FolderSyncTask.SyncDirection` 4 种模式 |
| 选择性同步 | 🟢 已实现 | `selectiveSubpaths` 子路径过滤 |
| 增量变更检测 | 🟢 已实现 | `RemoteChangeDetector` 限流分页缓存比对 + FSEvents 实时触发 |
| 断网后恢复同步 | 🟢 已实现 | SQLite WAL 持久化基线 + 断网保护本地文件不被误删 |
| 文件修改冲突处理 | 🟢 已实现 | `ConflictResolver` 自动保留 `<原名> (冲突副本 主机名 时间)` |
| 文件重命名及移动同步 | 🟢 已实现 | `RemoteChangeDetector` Hash + 可靠 mtime 启发式识别 |
| 删除保护及异常删除检测 | 🟢 已实现 | Mass-Delete Guard（阈值拦截 + 人工确认）+ 实测验证 |
| 排除文件及目录规则 & 任务持久化 | 🟢 已实现 | `IgnoreRuleMatcher` + SQLite `folder_sync_tasks` 表 |

## 3. 上传下载管理（8 / 8 全部实现）

| 需求 | 状态 | 模块 / 实现 |
| :--- | :---: | :--- |
| 并行上传下载 & 批量上传下载 | 🟢 已实现 | `TransferEngine` 可配置并发池 |
| 文件夹递归上传 & 文件夹递归下载 | 🟢 已实现 | `enqueueFolderUpload` / `enqueueFolderDownload` |
| 实时传输速度及剩余时间 (ETA) | 🟢 已实现 | `bytesPerSecond` + `estimatedSecondsRemaining` |
| 单任务 & 全局暂停全部 / 继续全部 | 🟢 已实现 | `pauseTask` / `resumeTask` / `pauseAll` / `resumeAll` |
| 失败自动重试 & 一键重试全部失败 | 🟢 已实现 | 瞬时网络错误自动重试 + `retryAllFailed` |
| 上传/下载带宽限速 | 🟢 已实现 | `BandwidthThrottle` 令牌桶限速 |
| HTTP Range 断点续传 & 大文件流式传输 | 🟢 已实现 | `URLSession.upload(fromFile:)` + `Range` 流式写入 `.part`（零全量内存加载） |
| 持久化历史记录 & 重启恢复 & 自定义默认下载目录 | 🟢 已实现 | SQLite `transfer_tasks` 持久化 + `defaultDownloadDirectory` |

## 4. OpenList 服务与多服务器管理（9 / 9 全部实现）

| 需求 | 状态 | 模块 / 实现 |
| :--- | :---: | :--- |
| 内置 OpenList v4.2.10 + 启动/停止/重启 + 端口占用冲突检测 | 🟢 已实现 | `OpenListProcessManager`（默认 `127.0.0.1`） |
| 登录后自动启动（零开发者签名） | 🟢 已实现 | `LoginItemManager` (`~/Library/LaunchAgents/io.openlistdrive.app.plist`) |
| 多服务器管理（本机 / NAS / VPS / Docker / 独立 WebDAV） | 🟢 已实现 | `SiteKind` + `OpenListClient` + `WebDAVClient` |
| 原生存储挂载管理（读取全部 94+ 驱动动态表单） | 🟢 已实现 | `NativeAdminView`（存储 / 用户16项权限 / 元信息 / 14组站点设置） |
| 配置和数据库备份 + 一键恢复 | 🟢 已实现 | `OpenListConfigManager.createBackup` & `restoreBackup` |
| 内核版本独立升级及失败自动回滚 | 🟢 已实现 | `KernelUpdateManager`（SHA256 校验 + 升级前备份 + 自检失败自动回滚） |
| 完整实时内核日志 & 审计日志 & 密码一键复制/重设 | 🟢 已实现 | `ServiceAndLogsView` + `resetLocalAdminPassword` |
| 原版 Web 管理后台兼容入口 | 🟢 已实现 | 工具栏与菜单栏一键在系统浏览器打开 |

## 5. macOS 原生体验（9 / 9 全部实现）

| 需求 | 状态 | 模块 / 实现 |
| :--- | :---: | :--- |
| SwiftUI + AppKit 原生主窗口（零 WebKit 依赖） | 🟢 已实现 | 构建脚本 `otool -L` 强制校验无 WebKit |
| Liquid Glass 兼容设计（macOS 26/27 `.glassEffect` + 14/15 原生材质） | 🟢 已实现 | `AdaptiveGlassSurfaceModifier` |
| 菜单栏控制中心 | 🟢 已实现 | `MenuBarController`（状态、速率、任务、WebDAV 挂载、启停服务、区分关闭窗口与完全退出） |
| 原生 macOS 系统通知（零签名可用） | 🟢 已实现 | `SystemNotificationManager` |
| 双模式预览：在线图片/视频/音频 (`AVPlayer`) + 空格键真 Quick Look (`QLPreviewPanel`) + 图片/视频/文件夹封面缩略图 | 🟢 已实现 | `MediaPreviewKit` + `QuickLookCoordinator`（支持 PDF、Office、代码、压缩包） |
| 凭据持久化（重启/重编译免重新登录） | 🟢 已实现 | `KeychainStore`（macOS Keychain + AES-256-GCM 0600 本地加密保险库） |
| 深浅色模式 & Apple Silicon 原生 arm64 & Sparkle Appcast 2.0 | 🟢 已实现 | `AppUpdateManager` + GitHub Actions CI |

## 6. 高级扩展功能

| 需求 | 状态 | 模块 / 实现 |
| :--- | :---: | :--- |
| 跨网盘文件复制及安全迁移（先校验后删源） | 🟢 已实现 | `TransferEngine.runCrossDriveTransfer` |
| 云端文件分享直链 | 🟢 已实现 | `copyShareLink` |
| 全局搜索 & 当前目录搜索切换 | 🟢 已实现 | `searchScopeGlobal` + `/api/fs/search` |
| 云端容量统计 | 🟢 已实现 | 解析 `storage/list` `mount_details` 汇总已用/总容量展示于侧边栏 |
| 局域网 WebDAV / HTTP 共享 | 🟢 已实现 | 一键切换 `0.0.0.0` 并显示本机局域网 WebDAV URL |
| 逐存储只读保护 | 🟢 已实现 | `SiteProfile.readOnlyStoragePaths` 拦截上传/新建/重命名/移动/删除/迁移删源 |
| 回收站与文件版本历史 | ⚠️ 依赖后端 | OpenList 统一 API 未跨驱动暴露统一回收站/历史版本接口，仅在底层网盘后台支持时生效，不伪造假界面 |
