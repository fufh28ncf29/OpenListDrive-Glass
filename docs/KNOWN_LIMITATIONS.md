# 已知限制与架构决策说明 (Known Limitations)

1. **已主动移除所有依赖 Apple 付费开发者签名的功能**：
   - 本版本不再打包 `FileProvider.appex`、不再申请 `com.apple.security.application-groups` 与 App Sandbox 沙盒容器、不再使用需要签名安装的 `SMAppService`。
   - 访达集成改由 **原生 WebDAV 挂载（零签名、零 macFUSE）** 与 **FSEvents 本地任意目录双向同步** 共同承担；开机自启改用标准用户级 `~/Library/LaunchAgents/io.openlistdrive.app.plist`；系统通知改用无需签名的原生 `osascript` 通知通道；凭据持久化采用 Keychain + AES-256-GCM 本地加密保险库（0600 权限），确保 Ad-Hoc 构建重启后无需重新登录。
2. **OpenList 服务端协议限制**：
   - OpenList 统一 API 无跨驱动增量 Delta 变更推送接口，远程变更检测依赖限流分页缓存扫描（`RemoteChangeDetector`）。
   - 全盘搜索依赖 OpenList 服务端管理员开启索引（Bleve / Meilisearch）。
   - 跨驱动回收站与文件历史版本在 OpenList 统一 API 中未统一暴露，因此不伪造假 UI。
   - 云端容量统计依赖各存储驱动在 `mount_details` 中是否实际返回 `total_space` / `free_space`（部分国内网盘或 Local 驱动可能不上报容量）。
3. **无开发者签名下的 Gatekeeper 说明**：
   - Ad-Hoc 签名的 `.app` / `.dmg` 在其他 Mac 上首次打开时，如遇系统“无法验证开发者”提示，可在“系统设置 → 隐私与安全性”点击“仍要打开”，或在终端执行 `xattr -dr com.apple.quarantine /Applications/OpenListDrive.app`。
