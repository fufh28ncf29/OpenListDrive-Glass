# OpenListDrive-Glass — M0 Multi-Service NAS Architecture & License Audit (Corrected)

**Date**: 2026-12-24  
**Baseline Repo**: `fufh28ncf29/OpenListDrive-Glass` (`main`, synced with `fufh28ncf29/OpenListDrive`)  
**Project Usage Scope**: Private, personal, self-compiled, and self-used client software across the owner's own devices (macOS, Windows, iOS/iPadOS/LiveContainer, Android). No commercial sale, public distribution, or app store release.  
**Repository License**: MIT License (`LICENSE`, matching `fufh28ncf29/OpenListDrive` `main`). Bundled OpenList core engine remains under GNU AGPL-3.0 (`mobile/LICENSE`).  
**Development Model Note**: This integration was authored using Google DeepMind's Gemini model (Antigravity), **not** Anthropic / Claude, so it does not trigger the Excluded Party restriction in LanStash's `MITNC-1.0` clause.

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

## 2. Corrected Upstream Audit & Reuse Decisions

> **Correction Notice**: An earlier draft of this audit mistakenly read `LICENSE-MITNC` by filename alone as "MIT Non-Commercial" and switched the root `LICENSE` to AGPL-3.0. That error has been completely reverted and corrected below based on verbatim inspection of every upstream license file.

| Upstream | Pinned Reference | Verified License Terms | Reuse Decision (Personal Self-Use Scope) |
|---|---|---|---|
| **LanStash** (`yuangy1995/dsm-native-client`) | `8f9a15cca87017a14b08fe8809e195097c491e20` (2026-12-21) | Upstream `README.md` declares **Apache License 2.0** (`LICENSE`) for the project and its history, alongside **`LICENSE-MITNC` = MIT + NO CLAUDE License (`MITNC-1.0`)**. `NC` means **No Claude** (excluding Anthropic, PBC and its affiliates/Claude), **NOT** Non-Commercial. Section 2(c) explicitly permits independent non-Anthropic users to copy, modify, merge, use, and even distribute/sell the software. | **DIRECT REUSE & DEEP PORT.** Preserve verbatim `THIRD_PARTY_LICENSES/LanStash/LICENSE`, `THIRD_PARTY_LICENSES/LanStash/LICENSE-MITNC`, and attribution headers in every ported file. Directly port QuickConnect resolution, `SYNO.API.Info` capability discovery & `requestFormat=JSON` encoding, Auth v7/v6 + `X-SYNO-TOKEN` + `did` + OTP, System/Storage/SMART, Container Manager (Containers/Logs/Images/Networks/Projects), File Station, and Synology Photos Dual-Space across all 4 platforms. Detailed file mapping: [LANSTASH-REUSE-MATRIX.md](LANSTASH-REUSE-MATRIX.md). |
| **OpenList** (`OpenListTeam/OpenList`) | `v4.2.10` (`server/router.go`, `handles/offline_download.go`, `handles/task.go`) | GNU AGPL-3.0 (separate upstream binary/binding; `mobile/LICENSE`) | Bundled isolated binary + exact REST schema (`GET /api/public/offline_download_tools`, `POST /api/fs/add_offline_download`, `GET /api/task/offline_download/{undone,done}`, `GET /api/task/offline_download_transfer/{undone,done}`). Root `OpenListDrive` repository remains MIT License. |
| **qBittorrent WebUI API** | 4.x (`< 2.11.0`) & 5.x (`>= 2.11.0`) | Public HTTP WebAPI | Direct HTTP client auto-probing `/api/v2/app/webapiVersion` to adapt `pause`/`resume` (v4) vs `stop`/`start` (v5). Default `deleteFiles=false`. Full WebUI opened with isolated session / system browser without embedding credentials in URLs. |
| **Tailscale API** | Official REST API v2 (`/api/v2/tailnet/{tailnet}/devices`) | Public HTTP API | Uses existing system Tailscale connection first; optional read-only API token stored in platform secure vault; zero bundled OAuth client secrets; never creates a competing VPN or modifies system proxy. |

> **Future Public-Release Note (Not Applicable to Current Private Self-Use)**: If this repository is ever converted from private personal use into a publicly distributed release bundling AGPL-3.0 components alongside `MITNC-1.0` code, conduct a separate public-distribution compliance audit at that time (specifically checking `AGPL-3.0 §7` additional restrictions vs `MITNC-1.0 §2` Excluded Party terms, or relying exclusively on upstream's Apache-2.0 declaration where applicable).

---

## 3. Data Isolation, Migration & Rollback Strategy

- **Zero Breaking Migration**: Existing local/remote OpenList site configs (`sites.json` / `UserDefaults` / `SharedPreferences`) retain their original IDs untouched. NAS device associations and service instances (`NasDevice`, `NasServiceInstance`, `PathMapping`, `IdempotencyLedger`) are stored in an additive sidecar file (`nas-devices.json` / `nasDevicesV1`) with automatic `.bak` snapshot before schema upgrades.
- **Local OpenList Independence**: Local OpenList service remains 100% independently runnable on Windows, macOS, iOS/LiveContainer, and Android even when remote NAS / DSM / QuickConnect / qBittorrent / Tailscale are completely offline or unconfigured.
- **Credential Isolation**: OpenList tokens, DSM SID/DID/SynoToken/passwords, qBittorrent passwords, and Tailscale API tokens are stored in platform secure vaults (Windows DPAPI, Apple Keychain, Android Keystore AES-GCM), never shared across services, never logged, and never sent until an endpoint passes service identity verification (`EndpointRouter.canSendCredentials` / `pingpong.cgi` `ezid == MD5(serverID)`).
- **Download Station Excluded**: Per user requirements, Synology Download Station is intentionally omitted; downloads are handled by Remote OpenList Aria2 and qBittorrent.
