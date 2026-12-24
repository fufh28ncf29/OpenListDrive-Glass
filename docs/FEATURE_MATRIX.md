# OpenListDrive-Glass 四端真实功能矩阵（2026-12-24 审计基线）

> **状态说明（严格区分、不夸大）**：
> - ✅ **已实现并 CI 验证**：源码已完成、已通过对应平台 GitHub Actions 编译与测试。
> - 🔨 **已实现待编译验证**：源码已推送至 `main`（`[skip ci]` 阶段），尚未触发全平台打包验证。
> - 🟡 **基础可用（距完整上游仍有差距）**：核心可用，但功能/视觉深度尚未达到所借鉴上游项目的完整水平。
> - ⬜ **未完成**：计划中或尚未迁入。

---

## 1. 统一共享后端（`engine-go/`）与跨设备同步（`.glass/`）

| 能力 | 状态 | 实况与差距说明 |
| :--- | :---: | :--- |
| 独立 SQLite 文件 `glass-engine.db`（彻底隔离旧 `metadata.db` 避免双写冲突） | 🔨 | 已落地 `engine-go/internal/db/store.go` + 只读一次性导入旧 `metadata.db` |
| 逐版本迁移（`v1 → v2 → v3`）+ 迁移前自动备份 + 事务失败回滚 + `ALTER TABLE` 幂等列检查 | 🔨 | 已落地并编写旧 v1 库升级回归测试 `store_test.go`，待 CI 运行 `go test ./...` |
| 完整游标分页（`after_path` Keyset Cursor + `total_count` + `has_more` + `next_cursor`） | 🔨 | 已彻底移除 3000/5000 硬截断，625 条多页遍历测试已写 |
| 无中心服务器 `.glass/` 跨设备增量同步（JSONL 增量日志 + LWW + 软删除墓碑 + 手动匹配锁定保护 + OpenList 自动推拉调度器 `CloudRunner`） | 🔨 | `syncmeta/sync.go` + `syncmeta/cloud_runner.go` + `/v1/sync/run` & `/v1/sync/schedule` + 模拟 OpenList 双设备端到端测试已完成 |
| Windows / macOS `glass-engine` 编译打包、Token 握手与崩溃指数退避自启 Watchdog | 🔨 | 已写入 `build-windows.ps1`、`build.sh`、`build-all.yml`、`GlassEngineClient` 及 `AppCoordinator` 启动/退出链路 |
| iOS / LiveContainer & Android `engine-go/mobile` 进程内绑定（含 iOS Apple SQLite CGO `driver_ios.go` 适配） | 🔨 | 已通过 `mobile/shared/glass_engine_openlistlib.go` + `mobile/core.sh` 联编进 `Openlistlib`（零额外动态库），并在 iOS `Server.swift` / Android `Drive.kt` 启动时自动拉起 |
| 旧原生 SQLite / 刮削 / NAS 协议彻底下线 | ⬜ | 当前处于双轨过渡验证期（互不写同一 DB 文件），待 `engine-go` CI 实跑稳定后再清理旧实现 |

---

## 2. 四端核心功能矩阵

| 模块 / 能力 | Windows (WinUI 3) | macOS (SwiftUI) | iOS / LiveContainer | Android (Compose) | 距完整上游项目的真实差距 |
| :--- | :---: | :---: | :---: | :---: | :--- |
| **本地独立 OpenList + 多网盘挂载 + Crypt 加密代理** | ✅ | ✅ | ✅ | ✅ | 完整可用 |
| **虚拟磁盘 / 系统集成（CFAPI 2MB / WinFsp / rclone）** | ✅ | ✅ (rclone/WebDAV) | ✅ (LiveContainer) | ✅ | 完整可用 |
| **时光相册：等高时间轴（`JustifiedPhotoLayout`）** | ✅ | 🟡（网格，待接等高行） | 🟡（网格，待接等高行） | 🟡（网格，待接等高行） | 仅 Windows 与 Synology Photos 接完等高时间轴，其余三端待对齐 |
| **时光相册：Immich 「那年今日」回忆横幅 + GPS 地图跳转** | 🔨 | ⬜ | ⬜ | ⬜ | 距完整 Immich 仍缺：本地/云端语义搜图（CLIP）、地图聚合足迹视图、相似照清理 |
| **时光相册：中心缩放灯箱（无偏右 Bug）+ EXIF** | ✅ | ✅ | ✅ | ✅ | 已验证 |
| **群晖 Synology Photos（AI 人物/地点/主题/相册 + 同款等高时间轴 + 无限分页）** | ✅ | 🟡 | 🟡 | 🟡 | Windows 已完全对齐时光相册排版并修复卡顿与重复弹窗崩溃；三端待补 AI 人物与等高流 |
| **群晖 DSM / Docker 容器与镜像全操作 / File Station（NFO 隐藏）/ 免密 qBittorrent / Aria2** | ✅ | ✅ | ✅ | ✅ | 完整可用（LanStash 深度整合） |
| **媒体中心：自摄视频优先读已有 NFO/Poster、严禁调用外网** | 🔨 | 🔨 | 🟡 | 🟡 | Windows 与 `engine-go` 已严格按「先读已有 NFO → 自摄绝不联网」实现 |
| **媒体中心：TMDB + Bangumi 刮削与默认写回云端 NFO/海报** | ✅ | ✅ | ✅ | ✅ | 已可用 |
| **媒体中心：单文件精确匹配（自定义片名/年份/候选列表/TMDB ID/Bangumi ID）** | 🔨 | ⬜ | ⬜ | ⬜ | Windows 与 `engine-go` 已完成真单文件匹配（绝不影响同目录其他文件），其余三端待补齐弹窗 |
| **媒体中心：同剧集选集抽屉 + mpv / 断点续播** | 🔨 | 🟡 | 🟡 | 🟡 | 距完整 Swiftfin / NipaPlay 仍缺：演职员表详情页、GPU 弹幕渲染、自动跳过片头片尾 |
| **音乐中心：ATL.NET 1.5MB Range 标签/内嵌封面 + 后台播放** | ✅ (ATL+SMTC) | ✅ (AVPlayer+MPNowPlaying) | ✅ (AVPlayer) | ✅ (Media3 Foreground Service) | Android 真实前台服务已通过 CI；macOS/iOS 远程 Range 标签解析待由 `engine-go` 统一提供 |
| **音乐中心：多源双语同步歌词（本地 `.lrc` → LRCLIB → 网易云 → QQ）+ 沉浸居中滚动** | 🔨 | 🟡 (LRCLIB+网易云) | 🔨 | 🔨 | 距完整 BetterLyrics 仍缺：Win2D GPU 流体着色器背景、逐字卡拉 OK（YRC/TTML）与桌面悬浮歌词 |
| **图书中心：四端共享 `foliate-js` 阅读器（目录/全文搜索/多色笔记导出/5 主题/双栏/TXT 分章/TTS）** | 🔨 | 🔨 (`WKWebView`) | 🔨 (`WKWebView`) | 🔨 (`WebView`) | 四端共享同一套 `glass-reader.html`；距完整 Readest / legado-ios 仍缺：正文鼠标拖选直接高亮、MeloTTS 离线语音、Legado 网文书源引擎、阅读时长热力图 |
