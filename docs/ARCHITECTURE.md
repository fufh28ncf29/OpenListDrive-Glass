# OpenList Drive 架构说明 (Architecture)

## 1. 总体架构

OpenList Drive 是一款商业级完成度的 macOS 原生云存储与同步客户端，基于 Swift 6、SwiftUI + AppKit 与 Apple File Provider Framework (`NSFileProviderReplicatedExtension`) 构建，将 OpenList 聚合的多云存储以系统级本地目录的方式原生呈现至 macOS 访达（Finder）。

```mermaid
flowchart TB
    subgraph UI["主应用与菜单栏 (OpenListDrive.app)"]
        AppUI["SwiftUI + AppKit 主窗口\n文件浏览器 / 传输中心 / 同步管理 / 14 项设置"]
        MenuBar["NSStatusItem + NSPopover\n菜单栏控制中心"]
        Coord["AppCoordinator (@MainActor @Observable)"]
    end

    subgraph Engines["核心业务引擎 (Swift Packages)"]
        Sync["OpenListSyncEngine\n双向同步 / FSEvents / 冲突副本 / 批量删除保护"]
        Transfer["TransferEngine\n流式上传下载 / Range 续传 / 跨网盘安全迁移"]
        Service["OpenListService\n本地 OpenList 进程管理 / 备份 / 内核安全升级 / SMAppService"]
        Update["OpenListUpdate\nSparkle Appcast 2.0 更新引擎"]
        SDK["OpenListSDK\nOpenList v4 HTTP API 客户端 & 错误严格分类"]
        Core["OpenListCore\nSQLite WAL 元数据 / Keychain / 驱动能力矩阵 / IPC"]
    end

    subgraph FP["Apple File Provider 子系统"]
        Finder["macOS Finder & 第三方原生应用"]
        FPD["fileproviderd (系统守护进程)"]
        AppEx["OpenListFileProvider.appex\n(NSFileProviderReplicatedExtension)"]
    end

    subgraph Backends["OpenList 服务端（本地 / 远程 / 混合）"]
        LocalOL["内置 OpenList v4.2.10 Go Core\n默认仅监听 127.0.0.1:5244"]
        RemoteOL["远程 OpenList 实例\nNAS / VPS / Docker"]
    end

    Finder <--> FPD <--> AppEx
    AppUI <--> Coord
    MenuBar <--> Coord
    Coord --> Sync & Transfer & Service & Update & SDK
    AppEx --> Core & SDK
    Sync & Transfer --> Core & SDK
    SDK <--> LocalOL & RemoteOL
    Service --> LocalOL
```

## 2. 模块划分与职责边界

| 模块 | 路径 | 核心职责 |
| :--- | :--- | :--- |
| **OpenListCore** | `Sources/OpenListCore/` | 数据模型（站点、文件、同步任务、传输记录、14 类设置）、SQLite3 WAL 持久化元数据数据库（`MetadataDatabase`）、macOS Keychain 凭据隔离（`KeychainStore`）、流式校验和验证（`ChecksumVerifier`）、80+ 驱动能力矩阵（`DriverCapabilityMatrix`）、App Group 容器与 Darwin Notification IPC（`SharedContainer` / `FileProviderIPC` / `DomainCoordinator`）。 |
| **OpenListSDK** | `Sources/OpenListSDK/` | 经真实 OpenList v4.2.10 实测验证的 REST API SDK：`/ping`、`/api/auth/login`、`/api/me`、`/api/fs/{list,get,put,mkdir,rename,move,copy,remove,search}`、`/api/admin/storage/*`、`/api/task/copy/info`；零内存整文件加载的流式上传下载、HTTP Range 断点续传、上传后二次确认、以及网络错误与对象不存在的严格区分。 |
| **OpenListService** | `Sources/OpenListService/` | 管理内置 OpenList Go 二进制独立后台进程（不绑定主窗口生命周期）、强制默认监听 `127.0.0.1`、实时日志流、SQLite `data.db` 备份与恢复、`SMAppService` 登录项注册、以及独立的 OpenList 内核升级（版本兼容校验、SHA256 验证、升级前备份、失败自动回滚）。 |
| **OpenListSyncEngine** | `Sources/OpenListSyncEngine/` | 独立本地目录 FSEvents 监控（`LocalFSEventsWatcher`）、限流分页远程差异检测（`RemoteChangeDetector`）、双向同步与选择性同步（`SyncEngine`）、冲突副本保留（`ConflictResolver`）、批量删除安全保护、以及安全缓存清理（`CacheManager`）。 |
| **OpenListFileProviderKit** & **Extension** | `Sources/OpenListFileProviderKit/`<br>`Sources/OpenListFileProviderExtension/` | 独立运行的 `NSFileProviderReplicatedExtension`（`.appex`，入口 `_NSExtensionMain`）：实现容器枚举、Working Set 增量锚点、按需下载（`.downloadLazily`）、保留离线下载（`.downloadEagerlyAndKeepDownloaded`）、创建/编辑上传/重命名/移动/删除、冲突保护与缩略图拉取。 |
| **OpenListUpdate** | `Sources/OpenListUpdate/` | Sparkle Appcast 2.0 XML 解析与校验，独立管理主应用版本与 OpenList 内核版本。 |
| **OpenListDriveApp** | `Sources/OpenListDriveApp/` | 原生 macOS SwiftUI + AppKit 界面：菜单栏控制中心、多站点侧边栏文件浏览器（列表/网格、拖拽、Quick Look、检查器）、传输中心、同步与冲突管理、本地服务与审计日志、14 项设置中心与首次启动向导。适配 macOS 26/27 Liquid Glass（`.glassEffect`）并向后兼容 macOS 14/15 原生材质。 |

## 3. 进程生命周期与隔离模型

1. **窗口与后台解耦**：关闭主应用窗口时（`applicationShouldTerminateAfterLastWindowClosed` 返回 `false`），菜单栏控制中心、FSEvents 同步引擎、传输队列及本地 OpenList 进程持续在后台运行。菜单栏中明确区分“暂停同步引擎”、“仅停止本地 OpenList 服务”与“完全退出 OpenList Drive”。
2. **Extension 独立运行**：`OpenListFileProvider.appex` 由 macOS `fileproviderd` 按需拉起，通过 App Group 容器（`group.io.openlistdrive.shared`）访问共享的 WAL SQLite 数据库和站点配置，不依赖主应用窗口保持打开。
3. **多站点严格隔离**：每个站点拥有独立的 `UUID`：
   - Keychain 凭据以 `siteID.uuidString` 为独立 `kSecAttrAccount`；
   - 缓存与临时文件隔离在 `Sites/<siteID>/Cache` 和 `Sites/<siteID>/Temp`；
   - SQLite 索引表使用 `(site_id, remote_path)` 联合唯一索引；
   - File Provider 支持按站点、按存储挂载或按自定义路径注册多个独立 `NSFileProviderDomain`。
