# 开源项目研究与许可证合规清单 (License Compliance)

在开发 OpenList Drive 之前，团队系统研究了相关开源项目与官方技术文档，并建立了严格的许可证隔离与洁净室开发规范。

## 1. 研究项目许可证审计表

| 项目 / 文档 | 仓库 / 地址 | 许可证 | 传染性等级 | 本项目使用方式与合规策略 |
| :--- | :--- | :--- | :--- | :--- |
| **OpenList** | `OpenListTeam/OpenList` | **GNU AGPL-3.0** | 强 Copyleft（含网络服务条款） | **仅以独立子进程二进制方式集成**（未经修改的官方 v4.2.10 Release，通过公开 HTTP REST API 通信，不静态链接、不内嵌其 Go 源码到 Swift 进程中），并在“关于与开源许可证”中明确声明 AGPL-3.0 与官方源码获取地址。 |
| **OpenList-Desktop** | `OpenListTeam/OpenList-Desktop` | **GNU GPL-3.0** | 强 Copyleft | **仅作功能与打包调研参考，零代码复用**。 |
| **OpenListApp / OpenListLib** | `OpenListApp/OpenListApp`、`OpenListApp/OpenListLib` | **GNU AGPL-3.0** | 强 Copyleft | **仅作接口调用调研参考，零代码复用**（且官方 OpenListTeam 已声明与 OpenListApp 无官方隶属关系）。 |
| **nextcloud/apple-clients** | `nextcloud/apple-clients` | **LGPL-3.0 / GPL-3.0** | 弱/强 Copyleft | 仅学习其 macOS `NSFileProviderReplicatedExtension` 架构经验（按需占位符、工作集锚点、包文件处理），**零代码复制**。 |
| **nextcloud/desktop** | `nextcloud/desktop` | **AGPL-3.0-or-later** | 强 Copyleft | 仅参考同步冲突副本命名、忽略规则与批量删除保护的行业设计思路，**零代码复制**。 |
| **rclone/rclone** | `rclone/rclone` | **MIT** | 宽松 | 参考多网盘驱动能力矩阵与校验和策略，未使用 rclone 挂载冒充 File Provider。 |
| **syncthing/syncthing** | `syncthing/syncthing` | **MPL-2.0** | 文件级 Copyleft | 参考本地变更扫描、忽略规则及持久化索引思路，**零代码复制**。 |
| **sparkle-project/Sparkle** | `sparkle-project/Sparkle` | **MIT** | 宽松 | 兼容 Sparkle Appcast 2.0 XML 及签名校验规范；Xcode 工程可直接集成官方 Sparkle.xcframework。 |
| **GRDB.swift** | `groue/GRDB.swift` | **MIT** | 宽松 | 调研参考；为实现零外部依赖离线编译并直接利用 macOS 系统内置 `libsqlite3`，本项目以 Swift 6 Actor 封装系统 `SQLite3` WAL 引擎。 |
| **Apple macOS 系统框架** | Apple Developer Documentation | Apple SDK | 系统框架 | 仅调用官方 macOS SDK 框架（`SwiftUI`、`AppKit`、`AVKit`、`AVFoundation`、`QuickLookUI`、`CoreServices/FSEvents`、`CryptoKit`、`UniformTypeIdentifiers`、`ImageIO`、`libsqlite3`）；零第三方 Swift Package 依赖，零 Apple 开发者签名专有依赖。 |
| **Dropbox / OneDrive / iCloud Drive** | 商业闭源软件 | 商业专有 | 严格禁止复制 | 仅学习 macOS 菜单栏交互范式、Finder 侧边栏体验与同步状态语义；**零专有代码、零商标、零受版权保护视觉资产复制**。本项目图标为 `scripts/generate_icon.swift` 原创矢量程序生成。 |

## 2. 分发合规清单

1. `OpenListDrive.app/Contents/Resources/Binaries/openlist` 分发的是官方未修改的 `OpenListTeam/OpenList` v4.2.10 (`darwin/arm64`) 发行二进制，校验和见 `Vendor/openlist/openlist-darwin-arm64.tar.gz` SHA256: `160f22aba518107bc4523c4b1a27afb6af3b00aed9870ea37505ebca2d4b8ccc`。
2. OpenList 独立进程通过 loopback HTTP API 与原生 Swift 客户端进程边界隔离，避免衍生作品传染风险；同时在应用“设置 → 关于与开源许可证”及发布文档中随附 AGPL-3.0 版权声明与源码仓库链接 (`https://github.com/OpenListTeam/OpenList`)。
3. 所有 Swift 源代码均为本项目原创洁净室编写。
