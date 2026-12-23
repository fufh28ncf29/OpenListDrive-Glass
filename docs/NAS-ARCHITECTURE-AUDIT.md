# OpenListDrive-Glass — M0 Multi-Service NAS Architecture Audit

**Date**: 2026-12-24  
**Baseline Repo**: `fufh28ncf29/OpenListDrive-Glass` (`main` @ `a7d5edf`, synced with `fufh28ncf29/OpenListDrive` @ `89d59358`)  
**License**: GNU AGPL-3.0-or-later (`LICENSE`, `mobile/LICENSE`)

---

## 1. Platform Baseline Inventory

| Platform | Entry Point | Existing Site / Credential Store | Task / Cache Isolation | CI Workflow |
|---|---|---|---|---|
| **KMP `shared-core/`** | `io.openlistdrive.shared.*` | `SecureCredentialVault` expect/actual | Deterministic path/media/queue/NAS engines | JVM + `XCFramework` + `mingwX64` DLL |
| **macOS** | `Sources/OpenListDriveApp/OpenListDriveApp.swift`, `MainWindowView.swift` | `AppCoordinator` (`SiteProfile` UUID) + Keychain | Per-site `OpenListClient`, SQLite `MetadataDatabase` | `macos-15-intel` ARM64 `.dmg` |
| **Windows (x64 & ARM64)** | `windows/src/OpenListDrive.App/MainWindow.xaml` | `AppCoordinator` (`SiteProfile` Guid) + DPAPI | Per-site `OpenListClient`, `TransferEngine`, SQLite | `windows-latest` Setup.exe + Portable |
| **iOS / iPadOS / LiveContainer** | `mobile/ios/App.swift` (`RootShellView`) | `SessionManager` (`SiteConfig`) + Keychain (`SiteStore`) | Per-site `Drive` + SQLite `DirectoryCache` + deferred `DriveEngine.framework` (LC) | `macos-15-intel` Standard IPA + LC IPA + `ipa.py` |
| **Android** | `mobile/android/.../MainActivity.kt` (`HomeScaffold`) | `SiteStore` (AES-GCM Keystore) | Per-site `Drive` + SQLite `LocalIndex` | `ubuntu-latest` ARM64 APK + Robolectric |

---

## 2. Upstream Audit & License Compliance Decisions

| Upstream | Pinned Reference | License | Reuse Decision |
|---|---|---|---|
| **OpenList** (`OpenListTeam/OpenList`) | `v4.2.10` (`server/router.go`, `handles/offline_download.go`, `handles/task.go`) | AGPL-3.0 | Bundled isolated binary + exact REST schema (`GET /api/public/offline_download_tools`, `POST /api/fs/add_offline_download`, `GET /api/task/offline_download/{undone,done}`, `GET /api/task/offline_download_transfer/{undone,done}`). |
| **LanStash** (`yuangy1995/dsm-native-client`) | `8f9a15cca87017a14b08fe8809e195097c491e20` (2026-12-21) | Apache-2.0 + **`LICENSE-MITNC` (Non-Commercial)** | **DO NOT COPY SOURCE.** MIT-NC non-commercial restriction is incompatible with GNU AGPL-3.0. Per Section 3.3, implement clean-room Synology DSM clients strictly from public official Synology DSM Web API documentation (`SYNO.API.Info`, `SYNO.API.Auth` v6/v7 + OTP, `SYNO.Core.System.Utilization`, `SYNO.Storage.CGI.Storage`, `SYNO.Docker.Container`, `SYNO.FileStation.List`, `SYNO.Foto.Browse.Item`). |
| **qBittorrent WebUI API** | 4.x (`< 2.11.0`) & 5.x (`>= 2.11.0`) | GPL-2.0+ (Public HTTP API) | Direct HTTP API client auto-probing `/api/v2/app/webapiVersion` to adapt `pause`/`resume` (v4) vs `stop`/`start` (v5). Default `deleteFiles=false`. Full WebUI opened with isolated session / system browser without embedding credentials in URLs. |
| **Tailscale API** | Official REST API v2 (`/api/v2/tailnet/{tailnet}/devices`) | Public HTTP API | Uses existing system Tailscale connection first; optional read-only API token in platform secure vault; zero bundled OAuth client secrets; never creates a competing VPN or modifies system proxy. |

---

## 3. Data Isolation, Migration & Rollback Strategy

- **Zero Breaking Migration**: Existing local/remote OpenList site configs (`sites.json` / `UserDefaults` / `SharedPreferences`) retain their original IDs untouched. NAS device associations and service instances (`NasDevice`, `NasServiceInstance`, `PathMapping`, `IdempotencyLedger`) are stored in an additive sidecar file (`nas-devices.json` / `nasDevicesV1`) with automatic `.bak` snapshot before schema upgrades.
- **Rollback**: Removing `nas-devices.json` cleanly reverts to pure single-site OpenList mode with zero impact on existing sites, local SQLite indexes, CFAPI/rclone mounts, or sync rules.
- **Credential Isolation**: OpenList tokens, DSM SID/DID/passwords, qBittorrent passwords, and Tailscale API tokens are never shared across services, never logged, and never sent until an endpoint passes service identity verification (`EndpointRouter.canSendCredentials`).
