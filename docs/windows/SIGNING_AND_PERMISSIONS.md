# Windows 签名、权限与系统限制专项说明

本文档响应需求第 13 节，逐项审查 macOS 版本因 Apple 开发者账号、签名与沙盒限制而被禁用或简化的功能，并说明它们在 Windows 平台上的无证书实现方案与正式发布差异。

---

## 一、macOS 受限功能在 Windows 上的解锁对照

| 原 macOS 受限功能 | macOS 受限原因 | Windows 替代/原生实现 | 是否需要付费代码签名证书？ | 是否需要管理员权限？ |
| --- | --- | --- | :---: | :---: |
| **文件管理器侧边栏云盘 + 占位符 + 按需下载 + 编辑回传** | macOS `NSFileProviderReplicatedExtension` 强制要求 Apple Paid Developer ID 签名与 Provisioning Profile | **Windows Cloud Files API (`cldapi.dll`)** + HKCU Explorer Navigation Pane CLSID 注册 | **不需要**（普通未签名 EXE 即可运行 `CfRegisterSyncRoot` / `CfConnectSyncRoot`） | **不需要**（纯用户态 API + HKCU 注册表） |
| **独立虚拟磁盘盘符挂载 (`O:` / `P:` / `Q:`)** | macOS 取消内核扩展且 macFUSE 需降级安全策略 | 加载**官方 Microsoft 已签名 WinFsp 驱动** (`winfsp-x64.dll` / `winfsp-a64.dll`)；未装时降级为系统原生 WebDAV 盘符映射 | **不需要自购内核驱动签名证书**（合法动态调用官方已签名 WinFsp） | 仅首次安装 WinFsp 官方 MSI 时需一次 UAC；应用日常挂载与卸载均在用户态运行 |
| **系统资源管理器右键菜单** | macOS Finder Sync 需付费签名 | **HKCU 经典级联右键菜单** + 非阻塞命名管道 IPC (`ShellIpcBridge`) | **不需要** | **不需要**（全部写入 `HKEY_CURRENT_USER\Software\Classes`） |
| **系统级凭据保险库（不弹窗）** | macOS 未签名构建触发 Keychain 反复授权弹窗 | **Windows Credential Manager (`advapi32.dll`) + DPAPI `ProtectedData (CurrentUser)`** | **不需要** | **不需要**（绑定当前 Windows 登录会话，零弹窗） |
| **开机自动静默启动** | macOS `SMAppService` 需完整签名与公证 | **HKCU `Software\Microsoft\Windows\CurrentVersion\Run`** | **不需要** | **不需要** |
| **安装包部署与安全卸载** | macOS DMG 需公证否则 Gatekeeper 拦截 | **Inno Setup 6 (`PrivilegesRequired=lowest`) + 便携 ZIP** | 开发与测试阶段**不需要** | 默认按当前用户安装，**不需要**管理员 UAC |

---

## 二、开发测试版（普通 EXE）vs 正式商业发布版（带证书 / MSIX）差异说明

| 能力 | 开发测试 / 开源免费版（当前默认交付） | 正式商业发布版（可选进阶） |
| --- | --- | --- |
| **Windows Defender / SmartScreen** | 未签名 EXE 首次运行可能出现 SmartScreen 提示，严禁要求用户关闭 Defender 或驱动签名验证 | 使用 OV / EV Authenticode 代码签名证书对 `OpenListDrive.exe` 和 `Setup.exe` 签名后消除 SmartScreen 警告 |
| **Cloud Files API 注册方式** | 自动通过 `cldapi.dll` (`CfRegisterSyncRoot`) + HKCU 导航栏注册，完整支持占位符、按需下载、固定离线与释放空间 | 打包为 **MSIX 或 Sparse Package** 后自动命中 `StorageProviderSyncRootManager` 分支，获得与 OneDrive 完全同级的图标覆盖与设置集成 |
| **Windows 11 右键菜单位置** | 通过 HKCU 级联菜单立即可用（Windows 10 直接显示；Windows 11 位于“显示更多选项”或 Shift+右键菜单中） | 打包为 **MSIX / Sparse Package** 并注册项目内已实现的 `IExplorerCommand` COM 组件后，直接显示在 Windows 11 一级现代右键菜单 |
| **WinFsp 虚拟磁盘驱动** | 通过官方发布渠道安装已签名 WinFsp（`winget install WinFsp.WinFsp` 或 https://winfsp.dev/rel/ ）；未装时自动降级兼容盘符映射 | 可在商业安装包中合法再分发官方已签名 WinFsp MSI（遵循 GPLv3 + FLOSS Exception / 商业授权条款） |

> **安全红线声明**：本项目绝不开发、打包或加载任何未签名内核驱动，绝不提示用户关闭 Windows Defender、SmartScreen 或驱动签名强制（DSE）。
