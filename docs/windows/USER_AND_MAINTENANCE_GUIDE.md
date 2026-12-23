# OpenList Drive for Windows 安装、使用与维护指南

## 一、系统要求

- **操作系统**：Windows 11（推荐，原生支持 Mica 材质与 CFAPI）或 Windows 10 22H2（19041+）
- **架构**：x64（已提供安装包与便携版）或 ARM64（提供便携版）
- **运行环境**：**安装即用**，已自包含 .NET 8、Windows App SDK 1.6 与 OpenList Core v4.2.10（无需用户安装 Docker、WSL、Go、Python、Node.js 或 .NET Runtime）
- **可选组件**：如需高性能虚拟磁盘盘符挂载（支持 4K 视频进度拖动与本地写回缓存），推荐安装官方已签名 **WinFsp**：
  ```powershell
  winget install WinFsp.WinFsp
  ```

---

## 二、安装与启动

1. **安装版（推荐）**：从 GitHub Actions / Releases 下载 `OpenListDrive-1.0.0-win-x64-Setup.exe`，双击运行。默认安装到 `%LOCALAPPDATA%\Programs\OpenListDrive`，无需管理员权限。
2. **便携版**：下载 `OpenListDrive-1.0.0-win-x64-Portable.zip`，解压后直接双击 `OpenListDrive.exe`。
3. 首次启动会自动初始化并启动内置 `openlist.exe`（默认仅监听 `127.0.0.1:5244`），自动生成强密码并加密保存在 Windows 凭据管理器中。

---

## 三、核心功能使用

- **资源管理器云盘（Cloud Files API）**：进入「云盘与虚拟磁盘」→「添加云盘同步根目录」，选择本地目录（例如 `C:\Users\<你>\OpenList Drive`）与云端路径，即可在资源管理器侧边栏直接浏览占位符、双击按需下载、右键固定离线或释放空间。
- **独立虚拟磁盘盘符（WinFsp）**：进入「云盘与虚拟磁盘」→「新建虚拟盘符挂载」，选择空闲盘符（如 `O:` / `P:`）和云端路径；可勾选「只读挂载」保护重要资料。
- **本地任意目录双向同步**：进入「本地目录同步」→「新建同步任务」，支持双向同步、单向上传、自动备份（只增不删）和单向下载。
- **安全文件分享**：在文件列表选中文件点击「分享所选」，可设置密码、过期时间与最大下载次数，自动生成二维码。若仅监听本机 `127.0.0.1`，界面会明确警告外部设备无法访问；如需局域网访问请在「设置」中主动开启「局域网共享」。
- **超大目录与媒体优化**：在「全部文件」点击「本地索引」可将云端目录树高速缓存到 SQLite WAL；同时默认启用智能媒体配对，自动用同名 `-poster`/`-thumb` 替代视频封面并隐藏 `.nfo`/`-poster`/`-thumb` 附属文件。

---

## 四、从源码一键构建（Windows 开发者）

在安装有 .NET 8 SDK（可选 Inno Setup 6）的 Windows 10/11 机器上执行：

```powershell
.\scripts\build-windows.ps1
```

脚本将自动完成：
1. 下载 OpenList v4.2.10 官方 Windows 包并校验 SHA-256；
2. 编译整个 `windows/OpenListDrive.Windows.sln`；
3. 启动真实 `openlist.exe` 运行全部 3 套 xUnit 自动化测试；
4. 发布自包含 `OpenListDrive.exe`，打包 `Setup.exe`、`Portable.zip` 与 `SHA256SUMS.txt` 到 `dist\win-x64\`。

---

## 五、安全卸载与数据保留

- 通过 Windows「应用和功能」卸载时，安装程序会自动执行 `OpenListDrive.exe --uninstall-cleanup`，安全注销 CFAPI 同步根目录、资源管理器右键菜单及开机自启项。
- **绝不删除**用户的本地已同步文件、尚未上传的文件以及 `%LOCALAPPDATA%\OpenListDrive` 下的备份目录（如需彻底清除配置，可在确认无未上传文件后手动删除该目录）。
