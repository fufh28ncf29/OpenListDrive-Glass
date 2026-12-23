# OpenList Drive macOS 与 Windows 功能对照表

## 一、核心功能基准对比（Windows 完成度 ≥ macOS）

| 功能模块 | 功能项 | macOS 1.0.0 | Windows 1.0.0 | 说明 |
| --- | --- | :---: | :---: | --- |
| **本地与远程服务端** | 内置 OpenList v4.2.10 内核 | ✅ | ✅ | Windows 内置 `openlist.exe`（x64/ARM64），SHA-256 校验 |
| | 启动 / 停止 / 重启 / 默认 `127.0.0.1` | ✅ | ✅ | 新增端口冲突预检 + 崩溃看门狗自动拉起 |
| | 多站点（本机 + NAS/VPS/Docker + 独立 WebDAV） | ✅ | ✅ | 凭据、缓存与索引按站点 ID 严格隔离 |
| | 登录后自动启动 | ✅ | ✅ | HKCU `Run` + `--background` 静默托盘启动 |
| | 数据库备份与恢复 / 内核独立升级与自动回滚 | ✅ | ✅ | 升级前自动备份，新内核启动失败自动回滚 |
| | 零 WebView 原生管理后台（94+ 驱动） | ✅ | ✅ | 支持动态读取全部驱动、存储启停删、用户/元信息/设置 |
| | 原版 Web 管理后台兼容入口 | ✅ | ✅ | 侧边栏与托盘一键在浏览器打开 |
| **系统文件管理器原生集成** | 系统侧边栏原生云盘入口 | ⚠️ 需付费 Apple 签名 | ✅ **已解锁** | Windows **Cloud Files API (`cldapi.dll`)** 免付费证书可用 |
| | 云端占位符 & 按需流式下载 | ⚠️ 需付费 Apple 签名 | ✅ **已解锁** | `CF_CALLBACK_TYPE_FETCH_PLACEHOLDERS` + `FETCH_DATA` |
| | 始终保留离线 & 释放本地空间（防未上传误删） | ⚠️ 需付费 Apple 签名 | ✅ **已解锁** | `CfSetPinState` / `CfHydratePlaceholder` / `CfDehydratePlaceholder` |
| | 外部应用（Office/PS/VS Code）直接编辑自动上传 | ⚠️ 需付费 Apple 签名 | ✅ **已解锁** | `NOTIFY_FILE_CLOSE_COMPLETION` 自动增量回传 |
| | 独立虚拟磁盘盘符（`O:` `P:` `Q:` `R:` `X:`） | — | ✅ **Windows 专属** | 官方已签名 **WinFsp** + 1MB 分块 Range 视频拖动读缓存 |
| | 资源管理器右键菜单（云端 + 本地文件） | — | ✅ **Windows 专属** | HKCU 级联菜单 + `<5ms` 命名管道 IPC（不阻塞 Explorer） |
| **文件同步引擎** | 本地任意目录双向 / 单向上传 / 自动备份 / 单向下载 | ✅ | ✅ | 完整适配 NTFS 文件占用重试、长路径、保留字与大小写碰撞 |
| | 冲突副本保留 & 大规模删除安全保护 | ✅ | ✅ | 绝不因网络错误或认证过期误删本地/云端文件 |
| | 与 CFAPI / 虚拟磁盘严格互斥防循环同步 | ✅ | ✅ | `WindowsNtfsPathGuard` 拦截重叠目录与虚拟盘符 |
| **文件管理与媒体体验** | SQLite WAL 本地目录索引 + 超大目录渐进分页加载 | ✅ | ✅ | 180 秒超时 + 分批渲染，解决超大云端文件夹超时打不开 |
| | 智能媒体配对：`.nfo` + `-poster` + `-thumb` 自动隐藏 | ✅ | ✅ | 仅对存在同名视频的附属文件隐藏，独立照片绝不误隐藏 |
| | 图片画廊 `←` / `→` 键盘及按钮上下张切换 | ✅ | ✅ | `MediaGalleryDialog` 原生支持 |
| | 拖拽上传文件与文件夹 | ✅ | ✅ | 支持拖入文件与多级目录递归上传 |
| **文件分享中心** | 5 类链接作用域严格区分 + Localhost 显式警告 | 🟡 基础 | ✅ **Windows 增强** | 绝不将 localhost 伪装为公网链接 |
| | 密码 / 有效期 / 下载次数限制 / 实时撤销 / 二维码 | 🟡 基础 | ✅ **Windows 增强** | 独立 Token 隔离分享网关真实校验，绝不泄露管理员 JWT |
| **传输任务中心** | 并发上传/下载/跨盘复制与校验后迁移 | ✅ | ✅ | 跨盘迁移先校验目标成功再删除源文件 |
| | 流式大文件传输、限速、速度/ETA、暂停/恢复/重启恢复 | ✅ | ✅ | SQLite 持久化队列，重启不丢任务 |
| **原生交互与分发** | 原生设计语言 & 托盘后台运行 | Liquid Glass | Fluent Design (Mica) | WinUI 3 + 原生 Win32 托盘，关窗后台继续运行 |
| | 一键构建脚本 & CI 自动构建打包 | `.dmg` | `Setup.exe` + 便携 `.zip` | GitHub Actions `windows-latest` + 真实 `openlist.exe` 实测 |
