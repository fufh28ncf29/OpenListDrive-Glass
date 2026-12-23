# OpenList Drive Glass

**Unified 4-Platform Cloud Drive & Media Hub (macOS · Windows · iOS / LiveContainer · Android)**  
Built on a **Kotlin Multiplatform (`shared-core`)** business-logic layer with **native platform UIs** anchored to **Apple Liquid Glass** (`design/liquid-glass-tokens.json`), MIT-licensed.

## Architecture (Scheme B: Shared KMP Core + Native Liquid Glass UI)

| Layer | Technology | Purpose |
| --- | --- | --- |
| **`shared-core/`** | Kotlin Multiplatform (`2.1.21`) + `kotlinx.serialization` | Single source of truth for `OpenListPath`, `IgnoreRuleMatcher`, `DriverCapabilityMatrix` (Quark/UC/Baidu/115 proxy rules), `MediaSidecarMatcher` (NFO/Poster/Thumb/Subtitles + HEIC/MOV Live Photo pairing), `ConflictResolver`, `RcloneAutoTuner`, `LiquidGlassTokens`, and `expect/actual` credential backend contracts. Compiles to `OpenListSharedCore.xcframework` (macOS + iOS), JVM/Android module, and Windows `mingwX64` C-ABI `openlist_shared_core.dll`. |
| **`design/`** | `liquid-glass-tokens.json` | Unified Apple Liquid Glass radii, specular rim highlights, translucency, and color palette across all 4 platforms. |
| **macOS (`Sources/`)** | Swift 6 + SwiftUI (`.glassEffect()` / `GlassEffectContainer`) | Built-in OpenList v4.2.10, auto-tuned `rclone v1.76.1` (`nfsmount` / FUSE-T) + `LocalWebDAVBridge`, Cloud Photos (HEIC + Live Photo + floating timeline), FFmpeg NFO/poster write-back, instant mpv, SyncEngine, TransferEngine, NativeAdmin. |
| **Windows (`windows/`)** | C# + WinUI 3 (`MicaBackdrop BaseAlt` + `LiquidGlassStyles.xaml`) | Built-in OpenList v4.2.10, `openlist_shared_core.dll` P/Invoke bridge, auto-tuned `rclone v1.76.1` + WinFsp 2.2 with 1-click `native_proxy` prompt, CFAPI 2 MB double-buffered pipeline + `PINNED`/`UNPINNED`/`CANCEL_FETCH_DATA`, recursive folder download, Cloud Photos (HEIC + Live Photo), dark theater player + mpv/uosc/thumbfast, Tray & App Icon, Inno Setup installer. |
| **iOS (`mobile/ios/`)** | SwiftUI (`.glassEffect()` + `GlassUI.swift`) | Embedded OpenList Go CGO core with **Apple SQLite** + **LiveContainer bootstrap guard** (`drive_boot.go` + split `DriveEngine.framework`), embedded arm64 `MobileVLCKit` + `AVPlayer`, Cloud Photos (HEIC + paired MOV Live Photo + draggable date rail), 50k-row SQLite index. Produces both standard `.ipa` and **`OpenListDrive-LC-full.ipa` (LiveContainer-optimized)**. |
| **Android (`mobile/android/`)** | Kotlin + Jetpack Compose (`LiquidGlassTheme.kt`) | Directly consumes `:openlist-shared-core`, embedded OpenList Go AAR, SQLite `LocalIndex`, `AlbumScanner` (HEIC + paired MOV), `libvlc` + `ExoPlayer`, stable signed APK. |

## Unified 4-Platform GitHub Actions CI

Every push to `main` runs `.github/workflows/build-all.yml`, building and verifying all 4 platforms in parallel:
- **macOS ARM64**: `OpenListDrive-1.0.0-arm64.dmg`
- **Windows x64 & ARM64**: `OpenListDrive-1.0.0-win-x64-Setup.exe`, `Portable.zip`, `win-arm64-Portable.zip`
- **iOS ARM64 & LiveContainer**: `OpenListDrive-unsigned.ipa` & `OpenListDrive-LC-full.ipa`
- **Android ARM64**: signed `.apk`

## License

**MIT License** (root project, matching `OpenListDrive` main) — see [LICENSE](LICENSE), [mobile/LICENSE](mobile/LICENSE) (OpenList Go mobile binding boundary), [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md), and [THIRD_PARTY_LICENSES/LanStash/](THIRD_PARTY_LICENSES/LanStash/) (Apache-2.0 + MITNC-1.0 verbatim notices for ported LanStash DSM modules). Personal private build for the owner's own devices.
