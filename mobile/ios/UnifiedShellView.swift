import CryptoKit
import SwiftUI
import UIKit
import WebKit

/// Thin iOS / iPadOS (iPad mini 8) / Foldable (iPhone Duo) / LiveContainer host
/// for the unified cross-platform Apple Liquid Glass 2.0 shell (`/v1/app-ui`).
struct IOSUnifiedShellView: View {
    @ObservedObject var session: SessionManager
    let drive: Drive
    let onAddSite: () -> Void
    let onExportDiagnostics: () -> Void
    let onOpenNativeSettings: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject private var audio = MobileAudioPlayerController.shared

    @State private var shellURL: URL?
    @State private var bootFailed = false
    @State private var statusText = "正在启动 OpenList Drive Glass 统一界面…"
    @State private var refreshNonce = 0
    @State private var playbackStateJSON = ""
    @State private var playingVideo: Entry?
    @State private var openingBook: Entry?
    @State private var downloadItem: ShareItem?
    @State private var downloadTask: Task<Void, Never>?
    @State private var downloadError: String?

    var body: some View {
        GeometryReader { proxy in
            let safeTop = Int(proxy.safeAreaInsets.top.rounded())
            let safeBottom = Int(proxy.safeAreaInsets.bottom.rounded())
            let theme = colorScheme == .dark ? "dark" : "light"

            ZStack {
                if let url = shellURL {
                    IOSUnifiedShellWebView(
                        address: url,
                        safeTop: safeTop,
                        safeBottom: safeBottom,
                        theme: theme,
                        refreshNonce: refreshNonce,
                        playbackStateJSON: playbackStateJSON,
                        onMessage: { payload in handleBridgeMessage(payload) }
                    )
                    .ignoresSafeArea()
                } else {
                    VStack(spacing: 14) {
                        if !bootFailed {
                            ProgressView()
                        } else {
                            Image(systemName: "cloud.fill")
                                .font(.system(size: 38))
                                .foregroundStyle(.secondary)
                        }
                        Text(statusText)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                        if bootFailed {
                            Button("重新连接统一界面") {
                                Task { await bootstrapAndLoad(safeTop: safeTop, safeBottom: safeBottom) }
                            }
                            .buttonStyle(.borderedProminent)
                            Button("打开原生设置与诊断") {
                                onOpenNativeSettings()
                            }
                            .buttonStyle(.bordered)
                        }
                    }
                    .padding(28)
                }
            }
            .task(id: drive.siteID) {
                await bootstrapAndLoad(safeTop: safeTop, safeBottom: safeBottom)
            }
            .task {
                while !Task.isCancelled {
                    if audio.currentEntry != nil {
                        playbackStateJSON = makePlaybackStateJSON()
                    }
                    try? await Task.sleep(nanoseconds: audio.isPlaying ? 220_000_000 : 800_000_000)
                }
            }
        }
        .sheet(item: $downloadItem) { item in
            ShareSheet(items: [item.url])
        }
        .overlay(alignment: .bottom) {
            if let task = downloadTask {
                HStack {
                    ProgressView()
                    Text("正在下载…")
                    Button("取消") { task.cancel() }
                }
                .padding().background(.regularMaterial, in: Capsule()).padding(.bottom, 64)
            }
        }
        .onDisappear { downloadTask?.cancel() }
        .alert("下载提示", isPresented: Binding(
            get: { downloadError != nil },
            set: { if !$0 { downloadError = nil } }
        )) {
            Button("好") { downloadError = nil }
        } message: { Text(downloadError ?? "") }
        .fullScreenCover(item: $playingVideo, onDismiss: { refreshNonce += 1 }) { entry in
            DirectVideoPlayerSheet(entry: entry, drive: drive)
        }
        .fullScreenCover(item: $openingBook, onDismiss: { refreshNonce += 1 }) { book in
            MobileBookReaderStage(drive: drive, book: book) { openingBook = nil }
        }
    }

    private func makePlaybackStateJSON() -> String {
        let rep: String = switch audio.repeatMode {
        case .one: "one"
        case .all: "all"
        case .off: "off"
        }
        let dict: [String: Any] = [
            "path": audio.currentEntry?.entry.id ?? "",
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

    private func bootstrapAndLoad(safeTop: Int, safeBottom: Int) async {
        bootFailed = false
        shellURL = nil
        statusText = "正在启动 OpenList Drive Glass 统一界面…"

        let engine = MobileGlassEngineClient.shared
        for _ in 0..<24 {
            if engine.port > 0 && !engine.token.isEmpty { break }
            try? await Task.sleep(nanoseconds: 150_000_000)
        }
        let port = engine.port
        let token = engine.token
        guard port > 0, !token.isEmpty else {
            bootFailed = true
            statusText = "本机统一引擎尚未就绪，请稍候点击重试"
            return
        }

        let sitesPayload: [[String: Any]] = session.sites.map { s in
            [
                "id": s.id,
                "name": s.name,
                "kind": s.isLocal ? "local" : "remote",
                "base_url": s.baseURL,
                "is_local": s.isLocal,
                "auth_state": s.id == session.activeSiteID ? "online" : "offline"
            ]
        }

        let store = MobileCentersStore.shared
        var scopePayloads: [[String: Any]] = store.scopes.map { sc in
            [
                "scope_id": sc.id,
                "site_id": drive.siteID,
                "root_path": sc.rootPath,
                "kind": sc.kind,
                "writeback_nfo": sc.writebackNfo,
                "label": (sc.rootPath as NSString).lastPathComponent
            ]
        }

        let album = UserDefaults.standard.string(forKey: "albumRoot")?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !album.isEmpty && album != "/" {
            scopePayloads.append(["site_id": drive.siteID, "root_path": album, "kind": "photos",
                                  "label": (album as NSString).lastPathComponent, "writeback_nfo": false])
        }

        let body: [String: Any] = [
            "site_id": drive.siteID,
            "openlist_url": drive.base.absoluteString,
            "openlist_token": drive.token,
            "platform": "ios",
            "app_version": "glass-unified-2.0",
            "sites": sitesPayload,
            "capabilities": [
                "local_service": true
            ],
            "local_service": [
                "running": true,
                "label": drive.isLocal ? "iOS 本机 OpenList 内核运行中" : "远程直连模式",
                "detail": MobileDiagnostics.isLikelyLiveContainer() ? "LiveContainer 兼容模式已启用" : "原生 iOS / iPadOS 运行中"
            ],
            "scopes": scopePayloads,
            "scraper_config": [
                "tmdb_api_key": store.tmdbApiKey,
                "tmdb_api_base": store.tmdbApiBase,
                "default_writeback": store.defaultWriteback
            ]
        ]

        var bootstrapped = false
        if let bootURL = URL(string: "http://127.0.0.1:\(port)/v1/app/bootstrap"),
           let data = try? JSONSerialization.data(withJSONObject: body) {
            var req = URLRequest(url: bootURL)
            req.httpMethod = "POST"
            req.timeoutInterval = 25
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            req.httpBody = data
            if let (_, response) = try? await URLSession.shared.data(for: req) {
                bootstrapped = (response as? HTTPURLResponse)?.statusCode == 200
            }
        }
        guard bootstrapped else {
            bootFailed = true
            statusText = "本机引擎初始化失败，请重试"
            return
        }

        let key = SHA256.hash(data: Data(("glass-app:" + token).utf8))
            .map { String(format: "%02x", $0) }.joined()
        let encodedSite = drive.siteID.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? drive.siteID
        let theme = colorScheme == .dark ? "dark" : "light"
        shellURL = URL(string: "http://127.0.0.1:\(port)/v1/app-ui#key=\(key)&site_id=\(encodedSite)&platform=ios&safe_top=\(safeTop)&safe_bottom=\(safeBottom)&theme=\(theme)")
    }

    private func makeEntry(path rp: String, name: String?, sign: String?, size: Int64) -> Entry {
        let dir = (rp as NSString).deletingLastPathComponent
        let nm = (name.flatMap { $0.isEmpty ? nil : $0 }) ?? (rp as NSString).lastPathComponent
        return Entry(name: nm, is_dir: false, size: size, modified: nil, sign: sign ?? "", thumb: nil, raw_url: nil, folder: dir.isEmpty ? "/" : dir, provider: nil)
    }

    private func handleBridgeMessage(_ payload: [String: Any]) {
        if let version = payload["bridge_version"] {
            guard let number = version as? NSNumber, String(cString: number.objCType) != "c", number.doubleValue == 1 else { return }
        }
        guard let msgType = payload["type"] as? String else { return }
        switch msgType {
        case "play", "open_video":
            guard let rp = payload["remote_path"] as? String, !rp.isEmpty else { return }
            let sz = (payload["size"] as? NSNumber)?.int64Value ?? 0
            playingVideo = makeEntry(path: rp, name: payload["name"] as? String, sign: payload["sign"] as? String, size: sz)

        case "open_stream_url", "open_external_url":
            if let uStr = payload["url"] as? String, let u = URL(string: uStr) {
                UIApplication.shared.open(u)
            }

        case "play_audio", "play_queue":
            let startPath = (payload["start_path"] as? String) ?? (payload["remote_path"] as? String) ?? ""
            var entries: [Entry] = []
            if let arr = payload["tracks"] as? [[String: Any]] {
                for row in arr {
                    guard let rp = row["remote_path"] as? String, !rp.isEmpty else { continue }
                    let sz = (row["size"] as? NSNumber)?.int64Value ?? 0
                    entries.append(makeEntry(path: rp, name: row["name"] as? String, sign: row["sign"] as? String, size: sz))
                }
            }
            let start = entries.first(where: { $0.id.caseInsensitiveCompare(startPath) == .orderedSame })
                ?? (startPath.isEmpty ? entries.first : makeEntry(path: startPath, name: payload["name"] as? String, sign: payload["sign"] as? String, size: 0))
            guard let first = start else { return }
            if entries.isEmpty { entries.append(first) }
            if (payload["shuffle"] as? Bool) == true && !audio.isShuffle { audio.toggleShuffle() }
            audio.playFromFolder(drive: drive, folderPath: first.folder, entries: entries, startEntry: first)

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
            let sz = (payload["size"] as? NSNumber)?.int64Value ?? 0
            openingBook = makeEntry(path: rp, name: payload["name"] as? String, sign: payload["sign"] as? String, size: sz)

        case "download", "download_file":
            guard let path = payload["remote_path"] as? String, !path.isEmpty else { return }
            guard downloadTask == nil else {
                downloadError = "请等待当前下载完成，或先取消下载。"
                return
            }
            let entry = makeEntry(path: path, name: nil, sign: payload["sign"] as? String,
                                  size: (payload["size"] as? NSNumber)?.int64Value ?? 0)
            downloadTask = Task { @MainActor in
                defer { downloadTask = nil }
                do {
                    let url = try await drive.downloadToFile(entry: entry, progress: { _ in })
                    try Task.checkCancellation()
                    downloadItem = ShareItem(url: url)
                } catch {
                    if !Task.isCancelled { downloadError = error.localizedDescription }
                }
            }
        case "select_site":
            if let sid = payload["site_id"] as? String, !sid.isEmpty {
                session.selectSite(sid)
            }

        case "add_site":
            onAddSite()

        case "copy_text":
            if let txt = payload["text"] as? String {
                UIPasteboard.general.string = txt
            }

        case "host_action":
            let act = payload["action"] as? String ?? ""
            if act == "export_diagnostics" {
                onExportDiagnostics()
            } else if act == "restart_service" {
                session.connectCurrent()
            } else if act == "export_config" || act == "import_config" || act == "open_native_settings" {
                onOpenNativeSettings()
            }

        case "scope_deleted":
            if let rp = payload["root_path"] as? String, !rp.isEmpty {
                MobileCentersStore.shared.scopes.removeAll { $0.rootPath.caseInsensitiveCompare(rp) == .orderedSame }
                MobileCentersStore.shared.save()
            }

        case "scraper_saved":
            if let cfg = payload["config"] as? [String: Any] {
                if let k = cfg["tmdb_api_key"] as? String { MobileCentersStore.shared.tmdbApiKey = k }
                if let b = cfg["tmdb_api_base"] as? String, !b.isEmpty { MobileCentersStore.shared.tmdbApiBase = b }
                if let wb = cfg["default_writeback"] as? Bool { MobileCentersStore.shared.defaultWriteback = wb }
                MobileCentersStore.shared.save()
            }

        default:
            break
        }
    }
}

private struct IOSUnifiedShellWebView: UIViewRepresentable {
    let address: URL
    let safeTop: Int
    let safeBottom: Int
    let theme: String
    let refreshNonce: Int
    let playbackStateJSON: String
    let onMessage: @MainActor ([String: Any]) -> Void

    @MainActor
    final class Coordinator: NSObject, WKScriptMessageHandler {
        var loadedURL: URL?
        var lastSafeTop = -1
        var lastSafeBottom = -1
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

    func makeUIView(context: Context) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        cfg.userContentController.add(context.coordinator, name: "appBridge")
        cfg.allowsInlineMediaPlayback = true
        let wv = WKWebView(frame: .zero, configuration: cfg)
        wv.isOpaque = false
        wv.backgroundColor = .clear
        wv.scrollView.backgroundColor = .clear
        wv.scrollView.contentInsetAdjustmentBehavior = .never
        context.coordinator.loadedURL = address
        context.coordinator.lastSafeTop = safeTop
        context.coordinator.lastSafeBottom = safeBottom
        context.coordinator.lastTheme = theme
        wv.load(URLRequest(url: address))
        return wv
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {
        context.coordinator.onMessage = onMessage
        if context.coordinator.loadedURL != address {
            context.coordinator.loadedURL = address
            context.coordinator.lastSafeTop = safeTop
            context.coordinator.lastSafeBottom = safeBottom
            context.coordinator.lastTheme = theme
            uiView.load(URLRequest(url: address))
            return
        }
        if context.coordinator.lastSafeTop != safeTop || context.coordinator.lastSafeBottom != safeBottom {
            context.coordinator.lastSafeTop = safeTop
            context.coordinator.lastSafeBottom = safeBottom
            uiView.evaluateJavaScript("window.__glassAppSetSafeArea && window.__glassAppSetSafeArea(\(safeTop), \(safeBottom))", completionHandler: nil)
        }
        if context.coordinator.lastTheme != theme {
            context.coordinator.lastTheme = theme
            uiView.evaluateJavaScript("window.__glassAppSetTheme && window.__glassAppSetTheme('\(theme)')", completionHandler: nil)
        }
        if context.coordinator.lastRefreshNonce != refreshNonce {
            context.coordinator.lastRefreshNonce = refreshNonce
            uiView.evaluateJavaScript("window.__glassAppRefresh && window.__glassAppRefresh()", completionHandler: nil)
        }
        if !playbackStateJSON.isEmpty && context.coordinator.lastPlaybackJSON != playbackStateJSON {
            context.coordinator.lastPlaybackJSON = playbackStateJSON
            uiView.evaluateJavaScript("window.__glassAppMusicState && window.__glassAppMusicState(\(playbackStateJSON))", completionHandler: nil)
        }
    }

    static func dismantleUIView(_ uiView: WKWebView, coordinator: Coordinator) {
        uiView.configuration.userContentController.removeScriptMessageHandler(forName: "appBridge")
    }
}
