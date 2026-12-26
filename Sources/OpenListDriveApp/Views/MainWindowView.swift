import AppKit
import CryptoKit
import OpenListCore
import OpenListSDK
import OpenListService
import SwiftUI
import WebKit

/// Thin macOS SwiftUI host for the unified cross-platform Apple Liquid Glass 2.0 shell (`/v1/app-ui`).
/// Eliminates duplicated macOS native pages while keeping macOS-native MediaTheaterWindowController,
/// AudioPlaybackController, MacGlobalImmersiveBookReaderOverlay, rclone/Finder mount, MenuBar & Settings.
struct MainWindowView: View {
    @Bindable var coordinator: AppCoordinator
    let onOpenSettings: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @ViewState private var showAddSiteSheet = false
    @ViewState private var utilitySheetKind: MacUtilitySheet?
    @ViewState private var shellURL: URL?
    @ViewState private var bootFailed = false
    @ViewState private var statusText = "正在启动 OpenList Drive Glass 统一界面…"
    @ViewState private var refreshNonce = 0
    @ViewState private var playbackStateJSON = ""
    @ViewState private var isOpeningBook = false

    private enum MacUtilitySheet: String, Identifiable {
        case sync, service
        var id: String { rawValue }
    }

    var body: some View {
        ZStack {
            ZStack(alignment: .bottom) {
                if let url = shellURL {
                    MacUnifiedShellWebView(
                        address: url,
                        theme: colorScheme == .dark ? "dark" : "light",
                        refreshNonce: refreshNonce,
                        playbackStateJSON: playbackStateJSON,
                        onMessage: { payload in handleBridgeMessage(payload) }
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    VStack(spacing: 14) {
                        if !bootFailed {
                            ProgressView()
                                .controlSize(.large)
                        } else {
                            Image(systemName: "cloud.fill")
                                .font(.system(size: 38))
                                .foregroundStyle(.secondary)
                        }
                        Text(statusText)
                            .font(.callout.weight(.semibold))
                            .foregroundStyle(.secondary)
                        if bootFailed {
                            Button("重新连接统一界面") {
                                Task { await bootstrapAndLoad() }
                            }
                            .buttonStyle(.borderedProminent)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }

                VStack(spacing: 8) {
                    if isOpeningBook {
                        floatingToast(message: "正在缓存并打开电子书…", icon: "book.fill", color: .accentColor, onDismiss: {})
                    }
                    if let err = coordinator.bannerError {
                        floatingToast(
                            message: err,
                            icon: "exclamationmark.triangle.fill",
                            color: .red,
                            onDismiss: { coordinator.bannerError = nil }
                        )
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                    } else if let info = coordinator.bannerInfo {
                        floatingToast(
                            message: info,
                            icon: "checkmark.circle.fill",
                            color: .accentColor,
                            onDismiss: { coordinator.bannerInfo = nil }
                        )
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                    }

                    LiquidGlassAudioMiniPlayer()
                }
                .padding(.bottom, AudioPlaybackController.shared.hasActiveTrack ? 6 : 16)
            }
            .animation(.spring(response: 0.30, dampingFraction: 0.84), value: coordinator.bannerError)
            .animation(.spring(response: 0.30, dampingFraction: 0.84), value: coordinator.bannerInfo)
            .animation(.spring(response: 0.30, dampingFraction: 0.84), value: AudioPlaybackController.shared.hasActiveTrack)

            // True Full-Window Immersive Book Reader (covers entire window — ZERO persistent exit bar!)
            if MacCentersStore.shared.isImmersiveBookOpen {
                MacGlobalImmersiveBookReaderOverlay()
                    .zIndex(999)
                    .transition(.opacity)
            }
        }
        .frame(minWidth: 960, minHeight: 640)
        .task(id: coordinator.selectedSiteID) {
            await bootstrapAndLoad()
        }
        .task {
            while !Task.isCancelled {
                let audio = AudioPlaybackController.shared
                if audio.hasActiveTrack {
                    playbackStateJSON = makePlaybackStateJSON(audio)
                }
                await pushHostTelemetry()
                try? await Task.sleep(nanoseconds: audio.isPlaying ? 250_000_000 : 1_800_000_000)
            }
        }
        .sheet(isPresented: $showAddSiteSheet) {
            SiteEditorSheet(existingSite: nil) { profile, password, token in
                Task {
                    await coordinator.addOrUpdateSite(profile, password: password, token: token)
                    await bootstrapAndLoad()
                }
            }
        }
        .sheet(isPresented: $coordinator.showOnboarding) {
            OnboardingWizardView(coordinator: coordinator)
        }
        .sheet(item: $utilitySheetKind) { kind in
            VStack(spacing: 0) {
                HStack {
                    Text(kind == .sync ? "本地目录同步" : "本地 OpenList 服务与日志")
                        .font(.headline)
                    Spacer()
                    Button("完成") { utilitySheetKind = nil }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                }
                .padding(14)
                Divider()
                if kind == .sync {
                    SyncManagerView(coordinator: coordinator)
                } else {
                    ServiceAndLogsView(coordinator: coordinator)
                }
            }
            .frame(minWidth: 760, minHeight: 540)
        }
    }

    private func floatingToast(message: String, icon: String, color: Color, onDismiss: @escaping () -> Void) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon)
                .font(.callout.weight(.semibold))
                .foregroundStyle(color)
            Text(message)
                .font(.callout)
                .lineLimit(2)
            Button { onDismiss() } label: {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .frame(maxWidth: 620)
        .liquidGlassCapsule(interactive: true, tint: color.opacity(0.14))
        .shadow(color: .black.opacity(0.14), radius: 16, x: 0, y: 8)
    }

    private func makePlaybackStateJSON(_ audio: AudioPlaybackController) -> String {
        let rep: String = switch audio.repeatMode {
        case .one: "one"
        case .all: "all"
        case .off: "off"
        }
        let dict: [String: Any] = [
            "path": audio.currentEntry?.item.path ?? "",
            "is_playing": audio.isPlaying,
            "position_ms": Int64(max(0, audio.currentTime * 1000)),
            "duration_ms": Int64(max(0, audio.duration * 1000)),
            "shuffle": audio.isShuffle,
            "repeat": rep,
            "volume": Double(audio.volume)
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: dict),
              let str = String(data: data, encoding: .utf8) else { return "{}" }
        return str
    }

    private func buildHostSnapshot(includeBootstrapExtras: Bool) async -> [String: Any] {
        let site = coordinator.selectedSite
        let client = site.flatMap { coordinator.client(for: $0.id) }
        let siteIDStr = site?.id.uuidString ?? "local-openlist"
        let olURL = client?.baseURL.absoluteString ?? site?.baseURLString ?? ""
        let olToken = await client?.currentToken() ?? ""

        let sitesPayload: [[String: Any]] = coordinator.sites.map { s in
            [
                "id": s.id.uuidString,
                "name": s.name,
                "kind": s.kind.rawValue,
                "base_url": s.baseURLString,
                "is_local": s.isLocal,
                "auth_state": s.authState == .authenticated ? "online" : "offline"
            ]
        }

        let rcloneMounted = !coordinator.activeRcloneMounts.isEmpty
        let webdavMounted = !coordinator.mountedWebDAVVolumes.isEmpty
        let mountPoint = coordinator.activeRcloneMounts.first?.mountPoint
            ?? coordinator.mountedWebDAVVolumes.first?.mountPoint ?? ""
        let mountStatus: [String: Any] = [
            "mounted": rcloneMounted || webdavMounted,
            "mount_point": mountPoint,
            "summary": rcloneMounted ? "rclone 卷已挂载" : (webdavMounted ? "Finder WebDAV 已挂载" : "OpenList 本机在线"),
            "detail": mountPoint.isEmpty ? "支持 rclone FUSE-T / Finder WebDAV 挂载" : "挂载路径：\(mountPoint)"
        ]

        let svcRunning = (coordinator.localServiceState == .running)
        let localService: [String: Any] = [
            "running": svcRunning,
            "port": site?.localPort ?? 5244,
            "label": svcRunning ? "本机 OpenList 运行中" : "本机服务待命",
            "detail": "内核：\(coordinator.installedKernelVersion) · 已索引 \(coordinator.localIndexDirectoryCount) 目录 / \(coordinator.localIndexItemCount) 项"
        ]

        let syncTasks: [[String: Any]] = coordinator.folderSyncTasks.map { t in
            [
                "id": t.id.uuidString,
                "name": t.name.isEmpty ? (t.localFolderPath as NSString).lastPathComponent : t.name,
                "local_path": t.localFolderPath,
                "remote_path": t.remoteFolderPath
            ]
        }

        let hostTransfers: [[String: Any]] = coordinator.transfers.prefix(60).map { t in
            [
                "id": t.id.uuidString,
                "file_name": t.fileName,
                "remote_path": t.destinationPath.isEmpty ? t.sourcePath : t.destinationPath,
                "direction": t.kind.rawValue,
                "origin": t.kind.displayName,
                "state": t.state.rawValue,
                "total_bytes": t.totalBytes,
                "completed_bytes": t.completedBytes,
                "speed_bps": Int64(t.bytesPerSecond),
                "progress_pct": t.progress * 100.0,
                "error": t.errorMessage ?? "",
                "can_cancel": !t.state.isTerminal,
                "source": "host"
            ]
        }

        var payload: [String: Any] = [
            "site_id": siteIDStr,
            "openlist_url": olURL,
            "openlist_token": olToken,
            "sites": sitesPayload,
            "local_service": localService,
            "mount_status": mountStatus,
            "sync_tasks": syncTasks,
            "host_transfers": hostTransfers,
            "upload_speed_bps": Int64(coordinator.uploadSpeedBps),
            "download_speed_bps": Int64(coordinator.downloadSpeedBps),
            "service_log_preview": Array(coordinator.localServiceLogs.suffix(60))
        ]

        if includeBootstrapExtras {
            let store = MacCentersStore.shared
            let scopesPayload: [[String: Any]] = store.scopes
                .filter { $0.siteID == siteIDStr }
                .map { sc in
                    [
                        "scope_id": sc.id,
                        "site_id": siteIDStr,
                        "root_path": sc.rootPath,
                        "kind": sc.kind,
                        "writeback_nfo": sc.writebackNfo,
                        "label": (sc.rootPath as NSString).lastPathComponent
                    ]
                }
            payload["platform"] = "macos"
            payload["app_version"] = "glass-unified-2.0"
            payload["capabilities"] = [
                "rclone": true,
                "finder_mount": true,
                "sync": true,
                "local_service": true
            ]
            payload["scopes"] = scopesPayload
            payload["scraper_config"] = [
                "tmdb_api_key": store.scraperConfig.tmdbApiKey,
                "tmdb_api_base": store.scraperConfig.tmdbApiBase,
                "tmdb_image_base": store.scraperConfig.tmdbImageBase,
                "bangumi_api_base": store.scraperConfig.bangumiApiBase,
                "default_writeback": store.scraperConfig.defaultWriteback
            ]
        }
        return payload
    }

    private func pushHostTelemetry() async {
        let engine = GlassEngineClient.shared
        guard await engine.isRunning else { return }
        let payload = await buildHostSnapshot(includeBootstrapExtras: false)
        if let data = try? JSONSerialization.data(withJSONObject: payload) {
            await engine.pushAppHostState(data)
        }
    }

    private func bootstrapAndLoad() async {
        bootFailed = false
        statusText = "正在启动 OpenList Drive Glass 统一界面…"

        let engine = GlassEngineClient.shared
        var port = await engine.port
        var token = await engine.token
        if port <= 0 {
            let root = (FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory)
                .appendingPathComponent("OpenListDriveGlass", isDirectory: true)
            _ = await engine.ensureStarted(dataDirectory: root)
            for _ in 0..<20 {
                port = await engine.port
                token = await engine.token
                if port > 0 && !token.isEmpty { break }
                try? await Task.sleep(nanoseconds: 180_000_000)
            }
        }
        guard port > 0, !token.isEmpty else {
            bootFailed = true
            statusText = "未能启动本机统一引擎（glass-engine），请点击重试"
            return
        }

        let payload = await buildHostSnapshot(includeBootstrapExtras: true)
        if let data = try? JSONSerialization.data(withJSONObject: payload) {
            _ = await engine.bootstrapApp(data)
        }

        let key = SHA256.hash(data: Data(("glass-app:" + token).utf8))
            .map { String(format: "%02x", $0) }.joined()
        let siteIDStr = coordinator.selectedSite?.id.uuidString ?? "local-openlist"
        let encodedSite = siteIDStr.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? siteIDStr
        let theme = colorScheme == .dark ? "dark" : "light"
        shellURL = URL(string: "http://127.0.0.1:\(port)/v1/app-ui#key=\(key)&site_id=\(encodedSite)&platform=macos&theme=\(theme)")
        refreshNonce += 1
    }

    private func handleBridgeMessage(_ payload: [String: Any]) {
        if let version = payload["bridge_version"] {
            guard let number = version as? NSNumber, String(cString: number.objCType) != "c", number.doubleValue == 1 else { return }
        }
        guard let msgType = payload["type"] as? String else { return }
        let audio = AudioPlaybackController.shared
        switch msgType {
        case "play", "open_video":
            guard let rp = payload["remote_path"] as? String, !rp.isEmpty else { return }
            let nm = (payload["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? (rp as NSString).lastPathComponent
            let sg = payload["sign"] as? String ?? ""
            let sz = (payload["size"] as? NSNumber)?.int64Value ?? 0
            let target = RemoteFileItem(name: nm, path: rp, size: sz, isDir: false, modified: nil, created: nil, sign: sg, fileType: 2)
            var queueItems: [RemoteFileItem] = []
            if let qArr = payload["queue"] as? [[String: Any]] {
                for row in qArr {
                    guard let qp = row["remote_path"] as? String, !qp.isEmpty else { continue }
                    let qn = (row["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? (qp as NSString).lastPathComponent
                    let qsg = row["sign"] as? String ?? ""
                    let qsz = (row["size"] as? NSNumber)?.int64Value ?? 0
                    queueItems.append(RemoteFileItem(name: qn, path: qp, size: qsz, isDir: false, modified: nil, created: nil, sign: qsg, fileType: 2))
                }
            }
            if !queueItems.contains(where: { $0.path == target.path }) { queueItems.insert(target, at: 0) }
            MediaTheaterWindowController.shared.open(coordinator: coordinator, items: queueItems, initialItem: target, allDirectoryItems: queueItems)

        case "open_stream_url", "open_external_url":
            if let uStr = payload["url"] as? String, let u = URL(string: uStr) {
                NSWorkspace.shared.open(u)
            }

        case "play_audio", "play_queue":
            let startPath = (payload["start_path"] as? String) ?? (payload["remote_path"] as? String) ?? ""
            var items: [RemoteFileItem] = []
            if let arr = payload["tracks"] as? [[String: Any]] {
                for row in arr {
                    guard let rp = row["remote_path"] as? String, !rp.isEmpty else { continue }
                    let nm = (row["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? (rp as NSString).lastPathComponent
                    let sg = row["sign"] as? String ?? ""
                    let sz = (row["size"] as? NSNumber)?.int64Value ?? 0
                    items.append(RemoteFileItem(name: nm, path: rp, size: sz, isDir: false, modified: nil, created: nil, sign: sg, fileType: 3))
                }
            }
            let start = items.first(where: { $0.path.caseInsensitiveCompare(startPath) == .orderedSame })
                ?? (startPath.isEmpty ? items.first : RemoteFileItem(name: (startPath as NSString).lastPathComponent, path: startPath, size: 0, isDir: false, modified: nil, created: nil, sign: payload["sign"] as? String ?? "", fileType: 3))
            guard let first = start else { return }
            if items.isEmpty { items.append(first) }
            if (payload["shuffle"] as? Bool) == true && !audio.isShuffle { audio.toggleShuffle() }
            audio.playFromFolder(coordinator: coordinator, items: items, startItem: first)

        case "toggle_play": audio.togglePlayPause()
        case "next": audio.next(userInitiated: true)
        case "prev": audio.previous()
        case "seek":
            if let sec = (payload["position_sec"] as? NSNumber)?.doubleValue { audio.seek(to: max(0, sec)) }
        case "set_volume":
            if let vol = (payload["volume"] as? NSNumber)?.doubleValue { audio.setVolume(vol) }
        case "toggle_shuffle": audio.toggleShuffle()
        case "cycle_repeat": audio.cycleRepeat()
        case "apply_melox_audio":
            if let cfg = payload["config"] as? [String: Any], let on = cfg["lyrics_auto_fetch"] as? Bool {
                audio.lrclibAutoFetchEnabled = on
            }

        case "open_book", "open_cloud_book":
            guard let rp = payload["remote_path"] as? String, !rp.isEmpty else { return }
            let nm = (payload["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? (rp as NSString).lastPathComponent
            let sg = payload["sign"] as? String ?? ""
            let sz = (payload["size"] as? NSNumber)?.int64Value ?? 0
            if let cfi = payload["cfi"] as? String, !cfi.isEmpty { MacCentersStore.shared.bookCfi[rp] = cfi }
            openMacBook(RemoteFileItem(name: nm, path: rp, size: sz, isDir: false, modified: nil, created: nil, sign: sg, fileType: 4))

        case "download", "download_file":
            guard let rp = payload["remote_path"] as? String, !rp.isEmpty else { return }
            let nm = (payload["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? (rp as NSString).lastPathComponent
            let sg = payload["sign"] as? String ?? ""
            let sz = (payload["size"] as? NSNumber)?.int64Value ?? 0
            let item = RemoteFileItem(name: nm, path: rp, size: sz, isDir: false, modified: nil, created: nil, sign: sg, fileType: 0)
            Task { await coordinator.downloadItemsBatch([item]) }

        case "select_site":
            if let idStr = payload["site_id"] as? String,
               let target = coordinator.sites.first(where: { $0.id.uuidString == idStr }) {
                Task { await coordinator.selectSite(target) }
            }

        case "add_site":
            showAddSiteSheet = true

        case "copy_text":
            if let txt = payload["text"] as? String {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(txt, forType: .string)
            }

        case "host_action":
            handleHostAction(payload["action"] as? String ?? "")

        case "scope_deleted":
            if let rp = payload["root_path"] as? String, !rp.isEmpty {
                MacCentersStore.shared.scopes.removeAll { $0.rootPath.caseInsensitiveCompare(rp) == .orderedSame }
                MacCentersStore.shared.save()
            }

        case "scraper_saved":
            if let cfg = payload["config"] as? [String: Any] {
                let s = MacCentersStore.shared
                if let k = cfg["tmdb_api_key"] as? String { s.scraperConfig.tmdbApiKey = k }
                if let b = cfg["tmdb_api_base"] as? String, !b.isEmpty { s.scraperConfig.tmdbApiBase = b }
                if let ib = cfg["tmdb_image_base"] as? String, !ib.isEmpty { s.scraperConfig.tmdbImageBase = ib }
                if let bg = cfg["bangumi_api_base"] as? String, !bg.isEmpty { s.scraperConfig.bangumiApiBase = bg }
                if let wb = cfg["default_writeback"] as? Bool { s.scraperConfig.defaultWriteback = wb }
                s.save()
            }

        case "cancel_transfer":
            if let raw = payload["id"] as? String, let id = UUID(uuidString: raw) {
                Task { await coordinator.transferEngine?.cancelTask(id: id) }
            }
        case "clear_completed_transfers":
            Task { await coordinator.transferEngine?.clearFinishedHistory() }

        case "cloud_files_updated":
            if let dirs = payload["dirs"] as? [String], let site = coordinator.selectedSite {
                for d in dirs where !d.isEmpty { coordinator.invalidateDirectoryCache(siteID: site.id, path: d) }
            }

        default:
            break
        }
    }

    private func handleHostAction(_ action: String) {
        switch action {
        case "open_mount":
            coordinator.openPrimaryDriveInFinder()
        case "mount_disk":
            if let site = coordinator.selectedSite {
                Task {
                    if coordinator.isRcloneAvailable {
                        await coordinator.mountSiteWithRclone(site)
                    } else {
                        await coordinator.mountSiteInFinderWebDAV(site)
                    }
                    await pushHostTelemetry()
                }
            }
        case "unmount_disk", "open_native_mount":
            utilitySheetKind = .service
        case "manage_sync":
            utilitySheetKind = .sync
        case "restart_service":
            Task { await coordinator.restartLocalOpenList() }
        case "rebuild_index":
            coordinator.startLocalDirectoryIndexing(fromPath: "/")
            coordinator.bannerInfo = "已启动后台全站 SQLite 索引"
        case "export_config", "import_config", "export_diagnostics", "open_native_settings":
            onOpenSettings()
        default:
            break
        }
    }

    private func openMacBook(_ item: RemoteFileItem) {
        guard let site = coordinator.selectedSite, let client = coordinator.client(for: site.id) else { return }
        let ext = (item.name as NSString).pathExtension.lowercased()
        let title = (item.name as NSString).deletingPathExtension
        isOpeningBook = true
        Task {
            defer { isOpeningBook = false }
            let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first ?? FileManager.default.temporaryDirectory
            let dir = base.appendingPathComponent("OpenListDrive/BooksCache", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let hash = SHA256.hash(data: Data("\(site.id.uuidString)|\(item.path)|\(item.size)".utf8))
                .map { String(format: "%02x", $0) }.joined().prefix(24)
            let cachedURL = dir.appendingPathComponent("\(hash).\(ext.isEmpty ? "bin" : ext)")

            let existingSize = (try? FileManager.default.attributesOfItem(atPath: cachedURL.path)[.size] as? Int64) ?? 0
            if !(FileManager.default.fileExists(atPath: cachedURL.path) && existingSize > 0 && (item.size <= 0 || existingSize == item.size)) {
                let streamURL: URL?
                if !item.sign.isEmpty, let proxy = client.proxyStreamURL(for: item.path, sign: item.sign) {
                    streamURL = proxy
                } else if let full = try? await client.getItem(path: item.path) {
                    streamURL = client.proxyStreamURL(for: full.path, sign: full.sign)
                } else {
                    streamURL = nil
                }
                guard let bookURL = streamURL else {
                    coordinator.bannerError = "无法获取图书下载地址：\(item.name)"
                    return
                }
                do {
                    let (tmpFile, resp) = try await URLSession.shared.download(from: bookURL)
                    if let http = resp as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                        coordinator.bannerError = "下载图书失败（HTTP \(http.statusCode)）"
                        return
                    }
                    try? FileManager.default.removeItem(at: cachedURL)
                    try FileManager.default.moveItem(at: tmpFile, to: cachedURL)
                } catch {
                    coordinator.bannerError = "缓存图书失败：\(error.localizedDescription)"
                    return
                }
            }

            let store = MacCentersStore.shared
            if ext == "pdf", let data = try? Data(contentsOf: cachedURL), !data.isEmpty {
                store.activeBookSiteID = site.id.uuidString
                store.activeBookTitle = title
                store.activeBookLocalURL = nil
                store.activeBookItem = item
                store.activeBookPdfData = data
            } else {
                store.activeBookSiteID = site.id.uuidString
                store.activeBookTitle = title
                store.activeBookPdfData = nil
                store.activeBookItem = item
                store.activeBookLocalURL = cachedURL
            }
        }
    }
}

private struct MacUnifiedShellWebView: NSViewRepresentable {
    let address: URL
    let theme: String
    let refreshNonce: Int
    let playbackStateJSON: String
    let onMessage: @MainActor ([String: Any]) -> Void

    @MainActor
    final class Coordinator: NSObject, WKScriptMessageHandler {
        var loadedURL: URL?
        var lastTheme = ""
        var lastRefreshNonce = 0
        var lastPlaybackJSON = ""
        var onMessage: @MainActor ([String: Any]) -> Void

        init(onMessage: @escaping @MainActor ([String: Any]) -> Void) { self.onMessage = onMessage }

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            guard message.name == "appBridge" else { return }
            if let dict = message.body as? [String: Any] {
                onMessage(dict)
            } else if let str = message.body as? String,
                      let data = str.data(using: .utf8),
                      let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                onMessage(dict)
            }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(onMessage: onMessage) }

    func makeNSView(context: Context) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        cfg.userContentController.add(context.coordinator, name: "appBridge")
        let wv = WKWebView(frame: .zero, configuration: cfg)
        wv.setValue(false, forKey: "drawsBackground")
        context.coordinator.loadedURL = address
        context.coordinator.lastTheme = theme
        wv.load(URLRequest(url: address))
        return wv
    }

    func updateNSView(_ nsView: WKWebView, context: Context) {
        context.coordinator.onMessage = onMessage
        if context.coordinator.loadedURL != address {
            context.coordinator.loadedURL = address
            context.coordinator.lastTheme = theme
            nsView.load(URLRequest(url: address))
            return
        }
        if context.coordinator.lastTheme != theme {
            context.coordinator.lastTheme = theme
            nsView.evaluateJavaScript("window.__glassAppSetTheme && window.__glassAppSetTheme('\(theme)')", completionHandler: nil)
        }
        if context.coordinator.lastRefreshNonce != refreshNonce {
            context.coordinator.lastRefreshNonce = refreshNonce
            nsView.evaluateJavaScript("window.__glassAppRefresh && window.__glassAppRefresh()", completionHandler: nil)
        }
        if !playbackStateJSON.isEmpty && context.coordinator.lastPlaybackJSON != playbackStateJSON {
            context.coordinator.lastPlaybackJSON = playbackStateJSON
            nsView.evaluateJavaScript("window.__glassAppMusicState && window.__glassAppMusicState(\(playbackStateJSON))", completionHandler: nil)
        }
    }

    static func dismantleNSView(_ nsView: WKWebView, coordinator: Coordinator) {
        nsView.configuration.userContentController.removeScriptMessageHandler(forName: "appBridge")
    }
}
