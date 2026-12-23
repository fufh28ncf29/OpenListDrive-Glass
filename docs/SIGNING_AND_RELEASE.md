# 签名、公证与发布说明 (Signing, Notarization & Release)

## 1. 为什么 File Provider Extension 对签名有严格要求

macOS 的 `fileproviderd` 守护进程和 AMFI（Apple Mobile File Integrity）对 `NSFileProviderReplicatedExtension`（`.appex`）与 App Groups 有如下系统级强制要求：

1. **App Sandbox 强制要求**：`OpenListFileProvider.appex` 必须启用 `com.apple.security.app-sandbox = true` 以及 `com.apple.security.network.client = true`。
2. **App Groups 匹配**：主应用 `OpenListDrive.app` 与扩展 `OpenListFileProvider.appex` 必须声明完全一致的 `com.apple.security.application-groups`（本项目默认为 `group.io.openlistdrive.shared`），且对外分发时必须附带由 Apple Developer Portal 签发、包含该 App Group 权限的 **Provisioning Profile**。
3. **由内向外签名（Inside-Out Signing）**：必须按以下顺序逐层签名，并开启 Hardened Runtime（`--options runtime`）与时间戳（`--timestamp`）：
   1. `Contents/Resources/Binaries/openlist`
   2. `Contents/PlugIns/OpenListFileProvider.appex`（附带 `Entitlements/OpenListFileProvider.entitlements`）
   3. `OpenListDrive.app`（附带 `Entitlements/OpenListDrive-Direct.entitlements` 或沙盒版 `Entitlements/OpenListDrive.entitlements`）

## 2. 本地开发构建（Ad-Hoc / Personal Team）

```bash
# 仅构建 .app、.appex 与 .dmg（使用 Ad-Hoc 签名）
./scripts/build.sh
```

在安装完整 Xcode.app 的机器上：
1. 打开 `OpenListDrive.xcodeproj`；
2. 在 `OpenListDrive` 与 `OpenListFileProvider` 两个 Target 的 **Signing & Capabilities** 中选择您的 Apple Developer Team；
3. 确认两个 Target 均勾选了同一个 App Group（如 `group.<team>.openlistdrive.shared`，并同步更新 `Resources/Info-FileProvider.plist` 与 `SharedContainer.appGroupIdentifier`）；
4. 如需将本地 OpenList 子进程独立分发（Developer ID 直发版），`OpenListDrive` 主 Target 保持使用 `Entitlements/OpenListDrive-Direct.entitlements`，`OpenListFileProvider` 保持沙盒化 `Entitlements/OpenListFileProvider.entitlements`。

## 3. 正式商业发布：Developer ID 签名与 Apple 公证

```bash
# 1. 使用 Developer ID Application 证书构建并签名
SIGN_IDENTITY="Developer ID Application: Your Company Name (TEAMID)" ./scripts/build.sh

# 2. 校验深度签名与 Gatekeeper
codesign --verify --deep --strict --verbose=2 dist/OpenListDrive.app
spctl --assess --type execute --verbose dist/OpenListDrive.app

# 3. 提交 Apple Notary Service 公证 DMG
xcrun notarytool submit dist/OpenListDrive-1.0.0-arm64.dmg \
  --keychain-profile "AC_NOTARY_PROFILE" \
  --wait

# 4. 装订公证票据 (Staple)
xcrun stapler staple dist/OpenListDrive-1.0.0-arm64.dmg
xcrun stapler validate dist/OpenListDrive-1.0.0-arm64.dmg
```

## 4. Sparkle Appcast 2.0 发布流程

主应用更新与 OpenList 内核更新独立发布：

1. 使用 Sparkle `generate_appcast` 对公证后的 `OpenListDrive-<version>-arm64.dmg` 生成 EdDSA 签名 (`sparkle:edSignature`)；
2. 在 `<enclosure>` 中附带 `sparkle:shortVersionString`、`sparkle:version`、`sparkle:edSignature` 及 `sparkle:sha256`；
3. 发布至 `Info-App.plist` 中 `SUFeedURL` 指向的 HTTPS 地址；
4. OpenList 内核则通过 `KernelUpdateManager` 独立检测官方 `OpenListTeam/OpenList` Releases，强制校验 SHA256 与大版本兼容性并在升级前备份 `data.db`，失败自动回滚。
