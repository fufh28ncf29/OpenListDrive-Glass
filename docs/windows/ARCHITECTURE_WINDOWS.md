# OpenList Drive Windows 原生版架构说明

## 一、多平台仓库目录结构

仓库保持 macOS 稳定版完全无损，采用“共享契约 + 平台原生工程”分离结构：

```text
OpenListDrive/
├── shared/                              # 跨平台共享规范（驱动矩阵、忽略规则、媒体配对、SQLite Schema、内核清单）
├── Sources/ & Tests/ & Package.swift    # macOS 原生版（Swift / SwiftUI / AppKit）
├── windows/                             # Windows 原生版（Visual Studio 2022 / .NET 8 / WinUI 3）
│   ├── OpenListDrive.Windows.sln
│   ├── src/
│   │   ├── OpenListDrive.Core/          # 共享模型、NTFS 路径守卫、SQLite WAL、凭据保险库 (CredMan + DPAPI)
│   │   ├── OpenListDrive.SDK/           # OpenList REST/Admin/Range/WebDAV 客户端
│   │   ├── OpenListDrive.SyncEngine/    # 双向同步引擎、冲突副本、大删保护、缓存安全清理、并行传输中心
│   │   ├── OpenListDrive.Service/       # 本地 openlist.exe 守护、端口预检、备份恢复、内核升级回滚、分享网关
│   │   ├── OpenListDrive.CloudFiles/    # Windows Cloud Files API (cldapi.dll + StorageProviderSyncRootManager)
│   │   ├── OpenListDrive.VirtualDisk/   # 官方已签名 WinFsp 动态加载器、分块流式 VFS、多盘符管理
│   │   ├── OpenListDrive.Shell/         # 资源管理器右键菜单注册、非阻塞 Named Pipe IPC、IExplorerCommand 契约
│   │   └── OpenListDrive.App/           # WinUI 3 + Mica 主应用与纯 Win32 系统托盘控制中心
│   ├── tests/                           # 3 套 xUnit 测试工程（含真实 Windows openlist.exe 端到端实测）
│   └── installer/OpenListDrive.iss      # Inno Setup 6 安装包脚本
├── scripts/
│   ├── build.sh                         # macOS 一键构建打包脚本
│   └── build-windows.ps1                # Windows 一键下载内核、构建、实测与打包脚本
└── .github/workflows/
    ├── build.yml                        # macOS CI
    └── build-windows.yml                # Windows x64 实测打包 + ARM64 交叉编译 CI
```

---

## 二、数据安全与三套挂载/同步机制互斥原则

OpenList Drive 在 Windows 上同时提供三种文件系统集成方式：
1. **Cloud Files API (CFAPI) 云盘同步根目录**：适合日常办公、占位符按需下载、离线固定与释放空间。
2. **WinFsp 独立虚拟磁盘盘符（`O:`, `P:` 等）**：适合直接挂载大容量媒体库、视频流式拖动播放、只读访问。
3. **独立本地目录同步任务（`FileSystemWatcher` + SQLite 状态机）**：适合将本机既有目录（如“文档”、“图片”）双向同步或自动备份到指定网盘目录。

**严格互斥防死锁规则（由 `WindowsNtfsPathGuard` 强制执行）：**
- 禁止在同一本地目录或其父/子目录同时启用「CFAPI 同步根目录」与「独立文件夹同步任务」。
- 禁止将任意已挂载的 WinFsp 虚拟磁盘盘符（如 `O:\`）设为本地同步目录或 CFAPI 根目录。
- **未上传保护**：`CacheManager.CanSafelyEvict` 与 `CloudFilesProvider.FreeLocalSpaceSafelyAsync` 在脱水或清理缓存前强制校验 SQLite 状态，凡处于 `LocalModified` / `Uploading` / `Conflict` / `Error` 的文件一律拒绝脱水或清理。
- **分享网关 Token 隔离**：`ShareService` 对带密码/有效期/下载次数限制的分享通过独立 HTTP 网关流式转发，严格剥离并隐藏 OpenList 管理员 JWT，绝不将站点凭据暴露给接收方。
