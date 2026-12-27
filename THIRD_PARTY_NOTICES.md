# Third-Party Open Source Notices & Trademark Disclaimer

OpenListDrive-Glass's original cross-platform source code is licensed under the
**MIT License** (see root `LICENSE`, matching `fufh28ncf29/OpenListDrive` main),
while the embedded mobile OpenList Go binding boundary retains `mobile/LICENSE`
(GNU AGPL-3.0).

This project is built for private, personal, self-compiled use across the
owner's own macOS, Windows, iOS/iPadOS/LiveContainer, and Android devices. All
upstream copyright notices, license texts, and additional clauses are preserved
verbatim under `THIRD_PARTY_LICENSES/`.

---

## 0. LanStash (`yuangy1995/dsm-native-client`) — Direct Source Reuse & Adaptation

- **Upstream Repository**: https://github.com/yuangy1995/dsm-native-client
- **Pinned Commit**: `8f9a15cca87017a14b08fe8809e195097c491e20` (2026-12-21)
- **Copyright**: `Copyright (c) 2026 yuangy1995`
- **Licenses (Preserved Verbatim)**:
  - `THIRD_PARTY_LICENSES/LanStash/LICENSE` (Apache License 2.0)
  - `THIRD_PARTY_LICENSES/LanStash/LICENSE-MITNC` (MIT + NO CLAUDE License, `LicenseRef-MITNC-1.0` — excludes Anthropic, PBC / Claude; explicitly allows copying, modifying, merging, and use by independent non-Anthropic parties under Section 2(c))
- **Ported / Adapted Modules** (detailed file mapping in `docs/LANSTASH-REUSE-MATRIX.md`):
  - Synology QuickConnect resolver (`get_server_info`, regional `sites`, `request_tunnel`, `pingpong.cgi` `ezid` MD5 relay identity verification)
  - DSM API capability discovery (`SYNO.API.Info`), `requestFormat` JSON parameter encoding, Auth v7/v6 + `SynoToken` CSRF + OTP + `did` device token
  - NAS System Overview & Storage Manager (`SYNO.Core.System`, `SYNO.Core.System.Utilization`, `SYNO.Storage.CGI.Storage` pools/volumes/disks SMART)
  - Container Manager (`SYNO.Docker.Container`, `SYNO.Docker.Log`, `SYNO.Docker.Image`, `SYNO.Docker.Network`, `SYNO.Docker.Project`)
  - File Station (`SYNO.FileStation.List` v2 shares/browse, `Search`, `CreateFolder`, `Rename`, `Thumb`, `Download`)
  - Synology Photos dual-space (`SYNO.Foto.*` Personal + `SYNO.FotoTeam.*` Shared with DSM 801 detection, timeline, albums, folders, search, thumbnails, originals)

---

## 0b. Media Engine, Layout & Playback Reference Algorithms (Shared Core)

- **Flickr `justified-layout` (MIT License)** — https://github.com/flickr/justified-layout
  - Variable-count aspect-ratio-preserving photo row justification and orphan last-row clamping algorithm cleanly ported to Kotlin Multiplatform in `shared-core/src/commonMain/kotlin/io/openlistdrive/shared/JustifiedPhotoLayout.kt` (and C# / Swift parity bridges) for `PhotosPage` / `PhotosView`.
- **NipaPlay-Reload (MIT License)** — https://github.com/MCDFSteve/NipaPlay-Reload
  - Audio/subtitle track intent resolution (`FollowDefault` / `ForceOff` / `ManualSelect`) and sibling external subtitle matching rules adapted in `shared-core/src/commonMain/kotlin/io/openlistdrive/shared/TrackSelector.kt`.
- **LRC Synced Lyrics Format & Multi-Timestamp Parser** — inspired by `accompanist-lyrics-core` (Apache-2.0, https://github.com/rory-dev/accompanist-lyrics-core) and `amlv` (Apache-2.0, https://github.com/chenqiao0708/amlv).
  - Clean KMP implementation supporting multi-timestamp lines, `[offset:]`, bilingual same-timestamp grouping, and binary-search active-line lookup in `shared-core/src/commonMain/kotlin/io/openlistdrive/shared/LrcParser.kt`.
- **AndroidX Media3 (`media3-exoplayer`, `media3-ui`, `media3-datasource-okhttp`)** — Apache-2.0, https://github.com/androidx/media
- **VideoLAN `MobileVLCKit` / `libvlc-all`** — LGPL-2.1-or-later, https://code.videolan.org/videolan/VLCKit

---

## 1. OpenList Core (Bundled Standalone Executable in Release Artifacts)

- **Component**: OpenList (`OpenListTeam/OpenList`) v4.2.10 (`darwin/arm64`, `windows/amd64`, `windows/arm64`)
- **License**: GNU Affero General Public License v3.0 (AGPL-3.0)
- **Official Repository & Source Code**: https://github.com/OpenListTeam/OpenList
- **Official Release**: https://github.com/OpenListTeam/OpenList/releases/tag/v4.2.10
- **Verified Archive SHA-256 Digests**:
  - `openlist-darwin-arm64.tar.gz`: `160f22aba518107bc4523c4b1a27afb6af3b00aed9870ea37505ebca2d4b8ccc`
  - `openlist-windows-amd64.zip`: `e5317fb186a541558421ffebd4b0b9579d0292f9e884025f0b85994bbf6c7c81`
  - `openlist-windows-arm64.zip`: `90a695c3e0b2d18bcae14beeda0828980d75419f7b0d2c0d89d03b5f8e1831e1`
- **Integration Boundary**:
  - The OpenList binary is **not** committed into this Git repository; it is
    downloaded unmodified during release/CI packaging.
  - At runtime, OpenList runs strictly as an isolated standalone child process
    (`Contents/Resources/Binaries/openlist` on macOS, `openlist.exe` on Windows)
    communicating with OpenList Drive exclusively over its public localhost HTTP
    REST / WebDAV APIs. No OpenList source code is compiled or linked into the
    Swift or .NET application binaries.
  - In accordance with GNU AGPL-3.0, unmodified source code for OpenList is
    publicly available at https://github.com/OpenListTeam/OpenList. Full text
    of the GNU AGPL-3.0 license: https://www.gnu.org/licenses/agpl-3.0.txt

---

## 1b. rclone (Bundled Standalone Virtual-Disk Engine in Release Artifacts)

- **Component**: rclone (`rclone/rclone`) v1.76.1 (`darwin/arm64`, `windows/amd64`, `windows/arm64`)
- **License**: MIT License
- **Official Repository & Homepage**: https://github.com/rclone/rclone · https://rclone.org/
- **Official Release**: https://github.com/rclone/rclone/releases/tag/v1.76.1
- **Verified Archive SHA-256 Digests**:
  - `rclone-v1.76.1-osx-arm64.zip`: `f8a11796fca19cf93e8f2ea9975c63ce976b48975af3f3ccf734441479eac292`
  - `rclone-v1.76.1-windows-amd64.zip`: `dd427474e0cdb8bf1461c742340c893f153ec7bede92e5c1c80659248ec1dfa8`
  - `rclone-v1.76.1-windows-arm64.zip`: `66b5f01604aa913284689a6b0c1111523c4d8317d47650232cf995a9fe50f805`
- **Integration Boundary**:
  - The unmodified official `rclone` binary is downloaded and SHA-256 verified during release/CI packaging (`Contents/Resources/Binaries/rclone` on macOS, `rclone.exe` on Windows) and runs as an isolated child process communicating with OpenList over localhost WebDAV + localhost RC HTTP API.

---

## 2. Windows Edition NuGet & Optional System Dependencies

- **Microsoft.WindowsAppSDK** (WinUI 3) & **Microsoft.Windows.SDK.BuildTools**: MIT / Microsoft Windows App SDK License — https://github.com/microsoft/WindowsAppSDK
- **Microsoft.Data.Sqlite** (SQLitePCLRaw + SQLite3): MIT / Apache-2.0 / Public Domain — https://github.com/dotnet/efcore
- **System.Security.Cryptography.ProtectedData** (Windows DPAPI): MIT — https://github.com/dotnet/runtime
- **QRCoder** (QR code PNG generation): MIT — https://github.com/codebude/QRCoder
- **xUnit.net** (test runner, test projects only): Apache-2.0 — https://github.com/xunit/xunit
- **WinFsp & `winfsp.net`** (Managed `.NET` host binding + optional external WinFsp runtime dynamically loaded when installed via official Microsoft-signed installer): GPLv3 with FLOSS Exception / Commercial — https://winfsp.dev/ . OpenList Drive does **not** bundle or modify WinFsp kernel driver binaries in this repository.

---

## 3. System Libraries & Operating System Frameworks

- **SQLite3** (`libsqlite3`, macOS system library): Public Domain — https://www.sqlite.org/copyright.html
- **Apple macOS Frameworks** (`SwiftUI`, `AppKit`, `AVFoundation`, `AVKit`,
  `QuickLookUI`, `CryptoKit`, `CoreServices`, `UniformTypeIdentifiers`,
  `ImageIO`): Provided by macOS / Apple SDK. File and folder icons are rendered
  at runtime through macOS system APIs (`NSWorkspace.shared.icon(for:)` and SF Symbols).

---

## 3. Trademark & Non-Affiliation Disclaimer

OpenList Drive is an independent, community-developed macOS client. It is not
officially affiliated with, endorsed by, or sponsored by OpenListTeam, Apple Inc.,
Dropbox, Microsoft, or any cloud storage provider mentioned in documentation or
driver lists. All product names, logos, and brands are property of their
respective owners.

## Cinema
The unmodified filename rules in shared/cinema/rules.json come from
https://github.com/LandonLi/openlist_scraper/blob/v1.4.3/resources/default_rules.json
MIT License

Copyright (c) 2025 LandonLi

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.

Cinema uses an isolated Node.js runtime (nodejs.org, LICENSE distributed alongside it)
and an independent mpv process (v0.42.0, https://github.com/mpv-player/mpv/releases/tag/v0.42.0).
The mpv distribution retains its accompanying notices. Source and build instructions:
https://github.com/mpv-player/mpv/tree/v0.42.0 and https://github.com/mpv-player/mpv/tree/v0.42.0/.github/workflows
This product uses the TMDB API but is not endorsed or certified by TMDB.

Cinema bundles independent FFmpeg / FFprobe executables from Jellyfin FFmpeg 8.1.3-2
(GPL build, see Cinema/ffmpeg/GPLv3.txt). Corresponding source and build scripts:
https://github.com/jellyfin/jellyfin-ffmpeg/tree/v8.1.3-2
https://github.com/jellyfin/jellyfin-ffmpeg/releases/tag/v8.1.3-2

The mpv interface uses uosc 5.13.0 by tomasklaen and contributors, distributed with
its Lua source and fonts (LGPL 2.1, see Cinema/ui/LGPLv2.1.txt). OpenListDrive
supplies its own script options. https://github.com/tomasklaen/uosc/tree/5.13.0

Timeline hover thumbnails in mpv use thumbfast by po5 and contributors, distributed
with its unmodified Lua source (MPL 2.0, see Cinema/ui/MPL-2.0-thumbfast.txt).
https://github.com/po5/thumbfast/tree/330d25ff55c749046051370a2afe5cd045e8f9fe

## Glass library integrations

The Windows client links these pinned NuGet packages. Their notices ship in THIRD_PARTY_LICENSES.

* [metadata-extractor-dotnet 2.9.0](https://github.com/drewnoakes/metadata-extractor-dotnet) — Apache 2.0. Replaces the handwritten TIFF/JPEG/EXIF reader. The client supplies a bounded stream and maps tags to the timeline.
* [NaturalSort.Extension 4.4.1](https://github.com/tompazourek/NaturalSort.Extension) — MIT. Used by the local library index, episode picker, albums and books.
* [FuzzySharp 2.0.2](https://github.com/JakeBayer/FuzzySharp) — MIT. Scores normalized title and alias pairs for automatic TMDB and Bangumi matches.

The reader uses the bundled [foliate-js](https://github.com/johnfactotum/foliate-js) View and Overlayer APIs for selection ranges, highlights and reflow. Annotation persistence and the native progress bridge belong to Glass.

The Windows DSM activity adapter includes FirstContainerString, ActivityText and ParseServiceEventLevel from [LanStash 8f9a15cca](https://github.com/yuangy1995/dsm-native-client/blob/8f9a15cca/windows/src/LanStash.Infrastructure/Features/Containers/PrivateApi/DsmRepository.ContainerManager.Private.cs). Glass skips malformed fields, supports container stdout and maps levels to display text. See THIRD_PARTY_LICENSES/LanStash.

The Windows lyrics scrolling motion in LyricScrollMotion.cs is adapted from
[BetterLyrics ValueTransition.cs](https://github.com/jayfunc/BetterLyrics/blob/dad48ab9af30cbd59cd7f6908031978811963fb2/src/BetterLyrics.DotNet/BetterLyrics.Core/Helpers/ValueTransition.cs)
under GPL-3.0, with attribution to its upstream motion reference preserved.
The private build includes this GPL component. The repository's MIT notice does not
relicense that code. Review combined distribution terms and provide corresponding
source before distributing any combined build outside private use.

### Windows embedded playback and shared file browser

The offline front end includes React and ReactDOM 18.3.1 (MIT, Facebook, Inc.
and its affiliates). See engine-go/internal/api/workbench/LICENSE.react.txt.
The Windows video window links to the mpv client library (libmpv-2.dll).
The packaging script uses the verified mpv v0.42.0 archive above where available,
or the pinned mpv-dev build afd386480c (20261210) from
https://github.com/shinchiro/mpv-winbuild-cmake/releases/tag/20261210 .
Build recipes and sources: https://github.com/shinchiro/mpv-winbuild-cmake
and https://github.com/mpv-player/mpv/tree/afd386480c . See the bundled
GPLv3 and accompanying player distribution notices.

## go-parse-torrent-name

The cinema renamer uses the release parser from https://github.com/middelink/go-parse-torrent-name/tree/3ff4efacd4c4f1d986926da2289f428c89971594.
The parser.go (with a slice bounds guard) and patterns.go are included in engine-go/internal/thirdparty/ptn/ with the MIT license (Copyright 2017 Pauline Middelink).
