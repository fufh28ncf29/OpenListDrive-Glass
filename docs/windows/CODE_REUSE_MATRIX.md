# OpenList Drive 跨平台代码复用与平台适配对照表

本文档对照现有稳定运行的 macOS 正式版（Swift / SwiftUI / AppKit）与本次开发的 Windows 原生版（.NET 8 / C# / WinUI 3 / Win32），按照五个标准类别逐模块明确复用、适配与重实现策略。

---

## 一、五分类总览

| 分类 | 模块 / 能力 | 跨平台实现位置 | 说明 |
| --- | --- | --- | --- |
| **1. 直接复用** | OpenList 内核版本与 SHA-256 清单 | `shared/openlist-core-manifest.json` | 统一记录 macOS arm64、Windows x64/ARM64 官方 v4.2.10 下载地址与校验和 |
| **1. 直接复用** | 21 种主流网盘驱动能力矩阵 | `shared/driver-capabilities.json` | macOS 与 Windows 共用同一份驱动能力定义（是否支持稳定 ID、Hash、重命名、Range 读取、只读等） |
| **1. 直接复用** | 跨平台同步忽略规则集 | `shared/ignore-rules.json` | 统一合并 macOS (`.DS_Store`, `._*`) 与 Windows (`Thumbs.db`, `desktop.ini`, `$RECYCLE.BIN`, `~$*`) |
| **1. 直接复用** | 智能视频附属文件配对规则 | `shared/media-sidecars.json` | 统一定义视频扩展名、图片扩展名、`.nfo` / `-poster` / `-cover` / `-thumb` 自动隐藏规则 |
| **1. 直接复用** | SQLite WAL 核心数据库结构 | `shared/sqlite-schema-v1.sql` | 保留与 macOS 完全一致的 `indexed_files`、`folder_sync_tasks`、`sync_conflicts`、`transfer_tasks`、`cached_directories`、`audit_logs` 表，并增量扩展 Windows 专属表 |
| **2. 适配后复用** | 路径规范化与跨平台安全校验 | `OpenListDrive.Core/Paths/` | 完整继承 macOS `OpenListPath` 逻辑，新增 `WindowsNtfsPathGuard` 处理 NTFS 保留字、非法字符、`\\?\` 长路径、大小写碰撞及三套机制互斥 |
| **2. 适配后复用** | OpenList API SDK & 原生管理后台 API | `OpenListDrive.SDK/` | 完整移植 macOS `OpenListClient`（180s 大目录超时、渐进分页加载、流式上传确认重试、Range 断点续传、94+ 驱动动态读取、WebDAV 客户端），新增 `ReadRangeAsync` 供虚拟磁盘视频拖动 |
| **2. 适配后复用** | 双向文件同步引擎与冲突/防误删保护 | `OpenListDrive.SyncEngine/` | 完整移植状态机、自动建远端根目录、冲突副本保留、大规模删除安全拦截、未上传保护；针对 Windows 适配 `FileSystemWatcher`、NTFS 文件占用指数退避重试与长路径 |
| **2. 适配后复用** | 并行传输任务中心 | `OpenListDrive.SyncEngine/TransferEngine.cs` | 完整移植多任务并发、流式大文件读写、限速器、暂停/恢复/重试、SQLite 重启恢复及跨盘校验迁移，补充任务优先级调度 |
| **2. 适配后复用** | OpenList 本地服务与内核热更新 | `OpenListDrive.Service/` | 完整移植内置 `openlist.exe` 生命周期、默认 `127.0.0.1` 绑定、数据库停机备份与恢复、SHA-256 内核升级及失败自动回滚，新增 Windows 端口冲突检测与崩溃看门狗 |
| **3. Windows 原生重新实现** | 系统凭据安全存储 | `OpenListDrive.Core/Security/WindowsCredentialVault.cs` | 替代 macOS Keychain：使用 Win32 `CredWriteW`/`CredReadW`（Windows 凭据管理器）+ DPAPI `ProtectedData (CurrentUser)`，绝不明文落盘 |
| **3. Windows 原生重新实现** | Fluent Design 主界面与窗口 | `OpenListDrive.App/` | 替代 SwiftUI Liquid Glass：使用 WinUI 3 + Windows App SDK 1.6 + Windows 11 `MicaBackdrop`、浅深色自适应、原生导航侧边栏与图片画廊 `←`/`→` 翻页 |
| **3. Windows 原生重新实现** | 系统托盘控制中心 | `OpenListDrive.App/Tray/SystemTrayController.cs` | 替代 macOS `NSStatusBar`：纯 Win32 `Shell_NotifyIconW` 原生托盘图标与右键控制菜单，关闭主窗口后后台服务继续运行 |
| **3. Windows 原生重新实现** | 开机自启与安装卸载体系 | `WindowsAutoStartManager.cs` + `windows/installer/OpenListDrive.iss` | 替代 macOS `SMAppService` 与 DMG：使用 HKCU `Run` 注册表 + Inno Setup 6 生成 `Setup.exe` 与便携版 ZIP，卸载调用 `--uninstall-cleanup` 保护用户数据 |
| **4. Windows 平台新增功能** | **Windows 资源管理器原生云盘集成 (CFAPI)** | `OpenListDrive.CloudFiles/` | **解锁 macOS 因无付费开发者签名受限的核心功能**：通过 `cldapi.dll` + `StorageProviderSyncRootManager` 实现资源管理器侧边栏云盘、在线占位符、按需流式下载、始终保留离线、释放本地空间与自动回传 |
| **4. Windows 平台新增功能** | **独立虚拟磁盘盘符挂载 (WinFsp)** | `OpenListDrive.VirtualDisk/` | 支持同时挂载 `O:` / `P:` / `Q:` / `R:` / `X:`，动态加载官方已签名 `winfsp-x64.dll` / `winfsp-a64.dll`，1MB 分块 Range 流式读缓存（支持视频进度拖动）、只读挂载与写回暂存 |
| **4. Windows 平台新增功能** | **Windows 原生文件分享与安全网关** | `OpenListDrive.Service/ShareService.cs` + `SharesPage` | 严格区分 5 类链接作用域（本机/LAN/公网/网盘原生/临时直链），本机运行时明确警告不可外部访问；内置独立 Token 隔离分享网关真实执行密码、有效期、次数限制与实时撤销 + PNG 二维码 |
| **4. Windows 平台新增功能** | **资源管理器原生右键菜单与非阻塞 IPC** | `OpenListDrive.Shell/` | 通过 HKCU 级联菜单（无需管理员/证书）+ `<5ms` 命名管道 `ShellIpcBridge` 实现云端与本地文件右键操作，附 Windows 11 `IExplorerCommand` COM 契约 |
| **5. 暂时无法实现且需说明原因** | Windows 11 现代主层右键菜单直接注入（非展开“显示更多选项”）与系统级 UWP Share Charm | `ModernExplorerCommand.cs` + `SIGNING_AND_PERMISSIONS.md` | Windows 11 强制要求主层现代右键菜单及 `IDataTransferManagerInterop` 系统分享面板具备 **MSIX / Sparse Package 应用身份（Package Identity）** 且 MSIX 必须使用受信任代码签名证书签名。当前默认交付的免证书普通 `Setup.exe` 通过 **HKCU 经典右键菜单 + 应用内原生二维码/链接分享中心** 完整实现全部功能；代码已预留 `IExplorerCommand` 契约，取得正式代码签名证书打包 MSIX / Sparse Package 后即可直接激活。 |
