# OpenListDrive-Glass 改良版方案 A：统一共享核心与模块化混合架构方案

> **适用范围**：个人自用全平台客户端（Windows / 幻X 2025、macOS / MacBook Pro 2026 触屏、iOS / iPhone Duo / iPad mini 8 / LiveContainer、Android / 折叠屏 / 平板）。  
> **主仓**：仅维护 `OpenListDrive-Glass`，旧 `OpenListDrive` 归档不再作为主开发项目。

---

## 1. 现状代码审计（2026-12-24 实测）

| 模块 | 技术栈 | 当前有效行数 | 占比 | 现状问题 |
| :--- | :--- | ---: | ---: | :--- |
| `shared-core` | KMP Kotlin | 2,091 | 2.9% | 仅覆盖纯算法/协议片段，不含 SQLite 与网络 I/O |
| `windows/src` | C# + WinUI 3 | 30,122 | 42.1% | 独立维护 SQLite、OpenList SDK、刮削、DSM、UI |
| `Sources` (macOS) | Swift + SwiftUI | 24,244 | 33.9% | 独立维护 SQLite、OpenList SDK、刮削、DSM、UI |
| `mobile/ios` | Swift + SwiftUI | 8,796 | 12.3% | 独立维护列表、刮削、DSM、UI |
| `mobile/android` | Kotlin + Compose | 6,250 | 8.7% | 独立维护列表、刮削、DSM、UI |

**核心痛点**：97.1% 业务与界面在四端各自维护，导致同一功能在不同平台反复踩坑（例如 Windows `parent_path` 列名拼写崩掉三大中心而 macOS 正常、Synology Photos 未复用时光相册排版等）。

---

## 2. Go 与 KMP 唯一权威职责边界（严禁双写同一业务）

| 层次 | 唯一权威载体 | 负责内容 | 明确禁止 |
| :--- | :--- | :--- | :--- |
| **有状态后端与数据引擎** | **`engine-go/`（纯 Go 本地回环服务 + 移动端进程内库）** | 1. 唯一 SQLite WAL 数据库与 Schema 迁移（`dir_index_entries` + 中心扩展表）<br>2. 全局目录索引与按扩展名 SQL 查询<br>3. 媒体中心刮削器（自摄免刮削、TMDB + Bangumi、Kodi/Emby `.nfo` & 海报写回云端）<br>4. 音乐标签提取（Range 读取，参考 Navidrome）+ 多源同步歌词聚合（本地 `.lrc` → LRCLIB → 网易云 → QQ，参考 BetterLyrics / SPlayer）<br>5. 图书书库、阅读进度、多色划线批注与阅读热力图<br>6. NAS 全协议（LanStash DSM / QuickConnect / Docker / File Station / Synology Photos AI 人物地点主题、qBittorrent 免密直连、Aria2、Tailscale）<br>7. 下载队列与云端同步状态机 | 禁止在 Swift / C# / Kotlin 中再各自手写 SQLite DDL、刮削 HTTP 请求或 DSM/qB 协议代码 |
| **UI 线程零延迟同步计算** | **`shared-core/`（KMP Kotlin）** | 1. `JustifiedPhotoLayout`（120Hz 等高时间轴行宽计算）<br>2. `LiquidGlassTokens`（四端一致 Apple Liquid Glass 设计规范）<br>3. `LrcParser`（60fps 歌词行二分定位）<br>4. `AudioQueueReducer`（播放队列状态机）<br>5. `TrackSelector`（音轨/字幕即时选择）<br>6. `OpenListPath` / `MediaSidecarMatcher`（UI 列表实时隐藏 `.nfo`/海报伴生文件） | 禁止放网络 I/O、数据库迁移或后台调度 |
| **模块化共享重度界面** | **`shared/book-reader/` 等独立 Web 模块** | 1. 基于 `foliate-js` + Readest / Anx Reader / legado-ios 交互的跨端完整电子书阅读器（目录、全文搜索、多色划线笔记与导出、排版微调、5 主题、双栏分屏、TXT 自动分章、TTS 朗读）<br>2. qBittorrent 高级 WebUI 嵌入（按需） | 禁止将整个主客户端退化为网页套壳；文件管理、时光相册、导航壳、播放器保持 100% 原生 |
| **原生外壳与系统集成** | **WinUI 3 / SwiftUI (macOS & iOS) / Jetpack Compose** | Apple Liquid Glass 导航壳、系统文件挂载（CFAPI / WinFsp / rclone）、原生视频/音频播放器（libmpv / AVKit / Media3 Foreground Service）、LiveContainer 兼容、触屏与折叠屏/平板自适应布局 | 不再重复实现业务后端 |

---

## 3. 顶级开源项目直接复用矩阵（个人自用，保留 `THIRD_PARTY_LICENSES/` 声明）

| 模块 | 首选复用/借鉴开源项目 | 复用的具体能力与代码 |
| :--- | :--- | :--- |
| **图书中心** | **`johnfactotum/foliate-js`** (MIT)<br>**`readest/readest`** (AGPL-3.0)<br>**`Anxcye/anx-reader`** (MIT)<br>**`Aminark/legado-ios`** (GPL-3.0) | 四端共享 `foliate-js` 渲染引擎 + Readest/Anx Reader 级目录/全文搜索/多色划线笔记/排版面板/双栏阅读/5 套主题 + `legado-ios` TXT 智能分章与 TTS 朗读 |
| **音乐中心** | **`jayfunc/BetterLyrics`** (GPL-3.0, C# WinUI 3/Win2D)<br>**`imsyy/SPlayer`** + **`Steve-xmh/applemusic-like-lyrics`** (AGPL-3.0)<br>**`navidrome/navidrome`** (GPL-3.0, Go)<br>**`OuterTune/OuterTune`** (GPL-3.0, Kotlin Compose)<br>**`BLeeEZ/amperfy`** (GPL-3.0, Swift) | `engine-go` 借鉴 Navidrome 标签入库 + BetterLyrics/SPlayer 多源同步歌词（本地 `.lrc` → LRCLIB → 网易云 → QQ）；Windows 直接借鉴 BetterLyrics WinUI 3 动态流光封面与大字歌词；Android 借鉴 OuterTune Material 3 + Media3；Apple 借鉴 Apple Music / Amperfy 原生交互 |
| **媒体中心** | **`jellyfin/Swiftfin`** (MPL-2.0, Swift)<br>**`MCDFSteve/NipaPlay-Reload`** (MIT, 含 Cupertino 主题 + 弹幕 + 跳过片头片尾)<br>**`jarnedemeulemeester/findroid`** (GPL-3.0, Kotlin)<br>**`abababkjvthvdr/infuse-webdav-player`** (GPL-3.0) | Hero Spotlight 轮播横幅、分季分集抽屉、演职员/画质角标、mpv 无边框沉浸 HUD、跳过片头片尾与多源选轨 |
| **时光相册** | **`immich-app/immich`** (AGPL-3.0)<br>**`ente-io/ente`** (AGPL-3.0) | 顶部「那年今日」回忆横幅、虚拟化等高时间轴 + 月份快速拖动条、单图查看器下滑关闭/上滑 EXIF+相机参数芯片+地图、网盘时光与群晖 Synology Photos 统一合并视图 |
| **NAS 与下载** | **`yuangy1995/dsm-native-client` (LanStash)** (Apache-2.0 / MITNC) | 保留已有深度整合的 DSM / QuickConnect / Docker / 存储 SMART / File Station / Synology Photos，后续逐步收敛进 `engine-go` |

---

## 4. 分阶段迁移路线

- **阶段 1（本次 PoC 已落地源码）**：
  1. 搭建统一 Go 业务引擎骨架与首条端到端垂直切片 [`engine-go/`](../engine-go/)（纯 Go 零 CGO SQLite + 全局索引扩展名查询 + TMDB/Bangumi/NFO 刮削 + 本地/LRCLIB/网易云多源歌词 + 图书进度与划线笔记 API + 单元测试 + 桌面守护进程 & 移动进程内入口）。
  2. 正式放开 macOS [`scripts/build.sh`](../scripts/build.sh) 零 WebKit 绝对限制，允许模块化 WebView 嵌入，打包 `BookReader` 资源。
  3. 升级四端共享阅读器 [`shared/book-reader/glass-reader.html`](../shared/book-reader/glass-reader.html) 至 Readest / Anx Reader / legado-ios 级完整交互（目录抽屉、全文搜索、多色划线与 Markdown 导出、字距/行距/字体/单双栏排版面板、5 套护眼主题、TXT 正则分章、Web Speech TTS 朗读、四端统一 JS 桥），并同步接入 Windows / Android / macOS / iOS。
- **阶段 2（数据与三大中心全面接管）**：
  - 将 Windows / macOS / iOS / Android 的三大中心直接切换为调用 `engine-go` 本地回环 API，删除四端重复的 SQLite DDL 与刮削代码。
  - 音乐中心按 BetterLyrics / SPlayer / OuterTune 全面升级动态流光封面、多源逐行/逐字歌词与专辑歌手库。
- **阶段 3（时光相册与群晖 Photos 统一 + 媒体中心升级）**：
  - 按 Immich / Ente 升级时光相册（合并群晖 Synology Photos、那年今日回忆横幅、上滑 EXIF 相机参数芯片、四端统一等高时间轴）。
  - 按 Swiftfin / NipaPlay / Findroid 升级媒体中心详情页、分季分集与沉浸播放 HUD。
- **阶段 4（NAS / 下载 / 同步收口与全四端 CI 打包验证）**：
  - 将 LanStash DSM / qBittorrent / Aria2 协议层收敛入 `engine-go`，跑通全四端（含 LiveContainer 与 ARM64）打包发布。
