import AVKit
import SwiftUI
import UIKit
import WebKit
import CryptoKit

// MARK: - Mobile 3-Center Shared Store (Reuses existing OpenList directory listings & caches — ZERO duplicate DB!)

struct MobileCenterScope: Identifiable, Codable, Hashable {
    var id: String = UUID().uuidString
    var rootPath: String
    var kind: String // movie | tv | anime | video_personal | music | books
    var writebackNfo: Bool = true
}

struct MobileEnrichedMedia: Codable, Hashable {
    var path: String
    var kind: String
    var title: String
    var overview: String
    var rating: Double?
    var posterURL: String
    var source: String
}

@MainActor
final class MobileCentersStore: ObservableObject {
    static let shared = MobileCentersStore()
    @Published var scopes: [MobileCenterScope] = []
    @Published var enrichments: [String: MobileEnrichedMedia] = [:]
    @Published var tmdbApiKey: String = ""
    @Published var tmdbApiBase: String = "https://api.themoviedb.org/3"
    @Published var defaultWriteback: Bool = true

    private init() {
        if let d = UserDefaults.standard.data(forKey: "mob.centers.scopes.v1"), let v = try? JSONDecoder().decode([MobileCenterScope].self, from: d) { scopes = v }
        if let d = UserDefaults.standard.data(forKey: "mob.centers.enr.v1"), let v = try? JSONDecoder().decode([String: MobileEnrichedMedia].self, from: d) { enrichments = v }
        tmdbApiKey = UserDefaults.standard.string(forKey: "mob.centers.tmdb.key") ?? ""
        tmdbApiBase = UserDefaults.standard.string(forKey: "mob.centers.tmdb.base") ?? "https://api.themoviedb.org/3"
        if UserDefaults.standard.object(forKey: "mob.centers.wb") != nil {
            defaultWriteback = UserDefaults.standard.bool(forKey: "mob.centers.wb")
        }
    }

    func save() {
        if let d = try? JSONEncoder().encode(scopes) { UserDefaults.standard.set(d, forKey: "mob.centers.scopes.v1") }
        if let d = try? JSONEncoder().encode(enrichments) { UserDefaults.standard.set(d, forKey: "mob.centers.enr.v1") }
        UserDefaults.standard.set(tmdbApiKey, forKey: "mob.centers.tmdb.key")
        UserDefaults.standard.set(tmdbApiBase, forKey: "mob.centers.tmdb.base")
        UserDefaults.standard.set(defaultWriteback, forKey: "mob.centers.wb")
    }

    func cleanTitle(_ name: String) -> String {
        let stem = (name as NSString).deletingPathExtension
        var s = stem
        s = s.replacingOccurrences(of: #"(?i)(?<![A-Za-z0-9])S\d{1,2}[\s._-]*E\d{1,4}(?![A-Za-z0-9]).*$"#, with: "", options: .regularExpression)
        s = s.replacingOccurrences(of: #"第\s*\d{1,4}\s*[集话話].*$"#, with: "", options: .regularExpression)
        s = s.replacingOccurrences(of: #"\[[^\]]*\]|【[^】]*】|\([^\)]*\)"#, with: " ", options: .regularExpression)
        s = s.replacingOccurrences(of: ".", with: " ").replacingOccurrences(of: "_", with: " ")
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: " -—·"))
        return s.isEmpty ? stem : s
    }

    func extractMediaBadges(_ fileName: String) -> [String] {
        var pills: [String] = []
        let match: (String) -> Bool = { pattern in
            fileName.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
        }
        if match(#"\b(2160p|4k|uhd)\b"#) { pills.append("4K") }
        else if match(#"\b(1080[pi])\b"#) { pills.append("1080p") }
        else if match(#"\b(720p)\b"#) { pills.append("720p") }

        if match(#"\b(dv|dovi|dolby[ ._-]?vision)\b"#) { pills.append("DV") }
        else if match(#"\b(hdr10\+|hdr10plus)\b"#) { pills.append("HDR10+") }
        else if match(#"\b(hdr10|hdr)\b"#) { pills.append("HDR10") }
        else if match(#"\b(10bit|hi10p)\b"#) { pills.append("10bit") }

        if match(#"\b(av1)\b"#) { pills.append("AV1") }
        else if match(#"\b(hevc|x265|h\.?265)\b"#) { pills.append("HEVC") }
        else if match(#"\b(x264|h\.?264|avc)\b"#) { pills.append("H.264") }

        if match(#"\b(atmos)\b"#) { pills.append("Atmos") }
        else if match(#"\b(truehd)\b"#) { pills.append("TrueHD") }
        else if match(#"\b(dts-?hd|dts:x|dtsx)\b"#) { pills.append("DTS-HD") }
        else if match(#"\b(ddp5\.?1|eac3)\b"#) { pills.append("DDP5.1") }

        if match(#"\b(remux)\b"#) { pills.append("REMUX") }
        else if match(#"\b(blu-?ray|bdrip)\b"#) { pills.append("BluRay") }
        else if match(#"\b(web-?dl|webrip)\b"#) { pills.append("WEB-DL") }
        return pills
    }

    func scrapeBangumiOrTmdb(entry: Entry, kind: String, writeback: Bool, drive: Drive) async {
        guard ["movie", "tv", "anime"].contains(kind) else { return }
        let title = cleanTitle(entry.name)
        var found: MobileEnrichedMedia?

        if kind == "anime", let url = URL(string: "https://api.bgm.tv/v0/search/subjects?limit=1") {
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.timeoutInterval = 180
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.setValue("OpenListDrive-Glass/1.0", forHTTPHeaderField: "User-Agent")
            req.httpBody = try? JSONSerialization.data(withJSONObject: ["keyword": title, "filter": ["type": [2]]])
            if let (d, _) = try? await URLSession.shared.data(for: req),
               let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
               let first = (j["data"] as? [[String: Any]])?.first {
                let cn = first["name_cn"] as? String ?? ""
                let orig = first["name"] as? String ?? title
                let poster = (first["images"] as? [String: Any])?["large"] as? String ?? ""
                let score = (first["rating"] as? [String: Any])?["score"] as? Double
                found = MobileEnrichedMedia(path: entry.id, kind: "anime", title: cn.isEmpty ? orig : cn, overview: first["summary"] as? String ?? "", rating: score, posterURL: poster, source: "bangumi")
            }
        }
        if found == nil {
            var rawKey = tmdbApiKey.trimmingCharacters(in: .whitespacesAndNewlines)
            if rawKey.lowercased().hasPrefix("bearer ") { rawKey = String(rawKey.dropFirst(7)).trimmingCharacters(in: .whitespacesAndNewlines) }
            if !rawKey.isEmpty, let q = title.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) {
                let isBearer = rawKey.count > 45 || rawKey.contains(".")
                let media = kind == "movie" ? "movie" : "tv"
                let base = tmdbApiBase.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                let urlStr = isBearer
                    ? "\(base)/search/\(media)?language=zh-CN&query=\(q)"
                    : "\(base)/search/\(media)?api_key=\(rawKey.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? rawKey)&language=zh-CN&query=\(q)"
                if let url = URL(string: urlStr) {
                    var req = URLRequest(url: url)
                    req.timeoutInterval = 15
                    req.setValue("application/json", forHTTPHeaderField: "Accept")
                    if isBearer { req.setValue("Bearer \(rawKey)", forHTTPHeaderField: "Authorization") }
                    if let (d, resp) = try? await URLSession.shared.data(for: req),
                       (resp as? HTTPURLResponse)?.statusCode == 200,
                       let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                       let first = (j["results"] as? [[String: Any]])?.first {
                        let t = (kind == "movie" ? first["title"] : first["name"]) as? String ?? title
                        let pp = first["poster_path"] as? String ?? ""
                        found = MobileEnrichedMedia(path: entry.id, kind: kind, title: t, overview: first["overview"] as? String ?? "", rating: first["vote_average"] as? Double, posterURL: pp.isEmpty ? "" : "https://image.tmdb.org/t/p/w500\(pp)", source: "tmdb")
                    }
                }
            }
        }
        if let f = found {
            enrichments[entry.id] = f
            save()
            if writeback {
                let parent = entry.folder
                let stem = (entry.name as NSString).deletingPathExtension
                let xml = "<?xml version=\"1.0\" encoding=\"utf-8\"?><movie><title>\(f.title)</title><plot>\(f.overview)</plot></movie>"
                let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("\(stem).nfo")
                try? xml.write(to: tmp, atomically: true, encoding: .utf8)
                try? await drive.uploadFile(localURL: tmp, toDir: parent.isEmpty ? "/" : parent) { _ in }
                try? FileManager.default.removeItem(at: tmp)
            }
        }
    }
}

private func scanCinemaWithSidecars(drive: Drive, roots: [String], videoExts: Set<String>) async -> ([Entry], [String: Entry]) {
    let imgExts: Set<String> = ["jpg", "jpeg", "png", "webp", "heic"]
    var videos: [Entry] = []
    var posters: [String: Entry] = [:]
    var seen = Set<String>()
    for root in roots {
        var queue = [root]
        var visited = 0
        while !queue.isEmpty && visited < 48 {
            let dir = queue.removeFirst()
            visited += 1
            guard let page = try? await drive.list(dir, page: 1, refresh: false) else { continue }
            let items = page.content ?? []
            var imgsByStem: [String: Entry] = [:]
            for e in items where !e.is_dir && imgExts.contains(e.ext) {
                let stem = (e.name as NSString).deletingPathExtension.lowercased()
                imgsByStem[stem] = e
            }
            let dirVideos = items.filter { !$0.is_dir && videoExts.contains($0.ext) }
            for e in items {
                if e.is_dir {
                    if queue.count < 48 { queue.append(e.id) }
                } else if videoExts.contains(e.ext) && seen.insert(e.id).inserted {
                    videos.append(e)
                    let stem = (e.name as NSString).deletingPathExtension.lowercased()
                    let candidates = ["\(stem)-poster", "\(stem)_poster", "\(stem).poster", "\(stem)-thumb", "\(stem)_thumb", "\(stem)-cover", stem]
                        + (dirVideos.count == 1 ? ["poster", "folder", "cover"] : [])
                    if let hit = candidates.compactMap({ imgsByStem[$0] }).first {
                        posters[e.id] = hit
                    }
                }
            }
        }
    }
    MobileDiagnostics.shared.info("Cinema", "iOS scanned \(roots.count) scope(s): \(videos.count) videos, \(posters.count) paired sidecar posters")
    return (videos, posters)
}

private func scanFolderMedia(drive: Drive, roots: [String], exts: Set<String>) async -> [Entry] {
    var out: [Entry] = []
    var seen = Set<String>()
    for root in roots {
        var queue = [root]
        var visited = 0
        while !queue.isEmpty && visited < 24 {
            let dir = queue.removeFirst()
            visited += 1
            guard let page = try? await drive.list(dir, page: 1, refresh: false) else { continue }
            for e in (page.content ?? []) {
                if e.is_dir {
                    if queue.count < 24 { queue.append(e.id) }
                } else {
                    if exts.contains(e.ext) && seen.insert(e.id).inserted { out.append(e) }
                }
            }
        }
    }
    return out
}

// MARK: - 1. iOS / iPhone Duo / iPad mini 8 Cinema Center (Unified Infuse / Tsukimi / 视界 Hub + Native DirectVideoPlayerSheet)

struct MobileCinemaCenterView: View {
    let drive: Drive
    @ObservedObject private var store = MobileCentersStore.shared

    @State private var hubURL: URL?
    @State private var statusMessage = "正在启动视界影院统一引擎…"
    @State private var bootFailed = false
    @State private var playingEntry: Entry?
    @State private var refreshNonce = 0

    var body: some View {
        GeometryReader { geo in
            ZStack {
                Color(red: 7.0 / 255.0, green: 9.0 / 255.0, blue: 15.0 / 255.0)
                    .ignoresSafeArea()

                if let hubURL {
                    IOSCinemaHubWebView(
                        address: hubURL,
                        refreshNonce: refreshNonce,
                        onMessage: { payload in handleCinemaBridgeMessage(payload) }
                    )
                    .ignoresSafeArea()
                } else {
                    VStack(spacing: 14) {
                        if !bootFailed {
                            ProgressView().tint(.white)
                        } else {
                            Image(systemName: "film.stack")
                                .font(.system(size: 38))
                                .foregroundStyle(.secondary)
                        }
                        Text(statusMessage)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white.opacity(0.86))
                            .multilineTextAlignment(.center)
                        if bootFailed {
                            Button("重新连接影院引擎") {
                                Task {
                                    await bootstrapAndLoad(
                                        safeTop: Int(geo.safeAreaInsets.top),
                                        safeBottom: Int(geo.safeAreaInsets.bottom) + 72
                                    )
                                }
                            }
                            .buttonStyle(.borderedProminent)
                        }
                    }
                    .padding(28)
                }
            }
            .task(id: drive.siteID) {
                await bootstrapAndLoad(
                    safeTop: Int(geo.safeAreaInsets.top),
                    safeBottom: Int(geo.safeAreaInsets.bottom) + 72
                )
            }
        }
        .fullScreenCover(item: $playingEntry, onDismiss: { refreshNonce += 1 }) { entry in
            DirectVideoPlayerSheet(entry: entry, drive: drive)
        }
    }

    private func bootstrapAndLoad(safeTop: Int, safeBottom: Int) async {
        bootFailed = false
        hubURL = nil
        statusMessage = "正在启动视界影院统一引擎…"

        let engine = MobileGlassEngineClient.shared
        for _ in 0..<20 {
            if engine.port > 0 && !engine.token.isEmpty { break }
            try? await Task.sleep(nanoseconds: 150_000_000)
        }
        let port = engine.port
        let token = engine.token
        guard port > 0, !token.isEmpty else {
            bootFailed = true
            statusMessage = "本机统一影院引擎尚未就绪，请稍候点击重试"
            return
        }

        let cinemaScopes = store.scopes.filter { ["movie", "tv", "anime", "video_personal"].contains($0.kind) }
        let scopePayloads: [[String: Any]] = cinemaScopes.map { sc in
            [
                "scope_id": sc.id,
                "site_id": drive.siteID,
                "root_path": sc.rootPath,
                "kind": sc.kind,
                "writeback_nfo": sc.writebackNfo,
                "label": (sc.rootPath as NSString).lastPathComponent
            ]
        }
        let body: [String: Any] = [
            "site_id": drive.siteID,
            "openlist_url": drive.base.absoluteString,
            "openlist_token": drive.token,
            "scopes": scopePayloads,
            "scraper_config": [
                "tmdb_api_key": store.tmdbApiKey,
                "tmdb_api_base": store.tmdbApiBase,
                "tmdb_image_base": "https://image.tmdb.org/t/p/w500",
                "bangumi_api_base": "https://api.bgm.tv",
                "default_writeback": store.defaultWriteback
            ]
        ]

        if let bootURL = URL(string: "http://127.0.0.1:\(port)/v1/cinema/bootstrap"),
           let data = try? JSONSerialization.data(withJSONObject: body) {
            var req = URLRequest(url: bootURL)
            req.httpMethod = "POST"
            req.timeoutInterval = 25
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            req.httpBody = data
            _ = try? await URLSession.shared.data(for: req)
        }

        let key = SHA256.hash(data: Data(("glass-cinema:" + token).utf8))
            .map { String(format: "%02x", $0) }.joined()
        let encodedSite = drive.siteID.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? drive.siteID
        hubURL = URL(string: "http://127.0.0.1:\(port)/v1/cinema-ui#key=\(key)&site_id=\(encodedSite)&platform=ios&safe_top=\(safeTop)&safe_bottom=\(safeBottom)")
    }

    private func handleCinemaBridgeMessage(_ payload: [String: Any]) {
        guard let msgType = payload["type"] as? String else { return }
        if msgType == "play" {
            guard let remotePath = payload["remote_path"] as? String, !remotePath.isEmpty else { return }
            let dir = (remotePath as NSString).deletingLastPathComponent
            let name = (payload["name"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                ?? (remotePath as NSString).lastPathComponent
            let sign = payload["sign"] as? String ?? ""
            let size = (payload["size"] as? NSNumber)?.int64Value ?? 0
            playingEntry = Entry(
                name: name,
                is_dir: false,
                size: size,
                modified: nil,
                sign: sign,
                thumb: nil,
                raw_url: nil,
                folder: dir.isEmpty ? "/" : dir,
                provider: nil
            )
        } else if msgType == "scraper_saved", let cfg = payload["config"] as? [String: Any] {
            if let k = cfg["tmdb_api_key"] as? String { store.tmdbApiKey = k }
            if let b = cfg["tmdb_api_base"] as? String, !b.isEmpty { store.tmdbApiBase = b }
            if let wb = cfg["default_writeback"] as? Bool { store.defaultWriteback = wb }
            store.save()
        } else if msgType == "cloud_files_updated", let dirs = payload["dirs"] as? [String], !dirs.isEmpty {
            let siteID = drive.siteID
            Task {
                await MobileDatabase.shared.invalidateDirectories(siteID: siteID, parents: dirs)
            }
        }
    }
}

private struct IOSCinemaHubWebView: UIViewRepresentable {
    let address: URL
    let refreshNonce: Int
    let onMessage: @MainActor ([String: Any]) -> Void

    @MainActor
    final class Coordinator: NSObject, WKScriptMessageHandler {
        var loadedURL: URL?
        var lastRefreshNonce: Int = 0
        var onMessage: @MainActor ([String: Any]) -> Void

        init(onMessage: @escaping @MainActor ([String: Any]) -> Void) {
            self.onMessage = onMessage
        }

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            guard message.name == "cinemaBridge" else { return }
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
        cfg.allowsInlineMediaPlayback = true
        cfg.userContentController.add(context.coordinator, name: "cinemaBridge")
        let wv = WKWebView(frame: .zero, configuration: cfg)
        let bg = UIColor(red: 7.0 / 255.0, green: 9.0 / 255.0, blue: 15.0 / 255.0, alpha: 1.0)
        wv.isOpaque = false
        wv.backgroundColor = bg
        wv.scrollView.backgroundColor = bg
        wv.scrollView.contentInsetAdjustmentBehavior = .never
        context.coordinator.loadedURL = address
        wv.load(URLRequest(url: address))
        return wv
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {
        context.coordinator.onMessage = onMessage
        if context.coordinator.loadedURL != address {
            context.coordinator.loadedURL = address
            uiView.load(URLRequest(url: address))
        } else if context.coordinator.lastRefreshNonce != refreshNonce {
            context.coordinator.lastRefreshNonce = refreshNonce
            uiView.evaluateJavaScript("window.__glassCinemaRefresh && window.__glassCinemaRefresh()", completionHandler: nil)
        }
    }

    static func dismantleUIView(_ uiView: WKWebView, coordinator: Coordinator) {
        uiView.configuration.userContentController.removeScriptMessageHandler(forName: "cinemaBridge")
    }
}

// MARK: - 2. iOS / iPhone Duo / iPad mini 8 Music Center (Apple Music Lyrics + LRCLIB)

struct MobileMusicCenterView: View {
    let drive: Drive
    var hasBottomTabBar: Bool = true
    @ObservedObject private var store = MobileCentersStore.shared
    @ObservedObject private var audio = MobileAudioPlayerController.shared
    @Environment(\.colorScheme) private var colorScheme

    @State private var hubURL: URL?
    @State private var statusMessage = "正在启动 MeloX 统一音乐引擎…"
    @State private var bootFailed = false
    @State private var shareItem: MusicSharePayload?
    @State private var playbackStateJSON = ""

    private struct MusicSharePayload: Identifiable {
        let id = UUID()
        let url: URL
    }

    var body: some View {
        GeometryReader { geo in
            let safeTop = Int(geo.safeAreaInsets.top)
            let safeBottom = Int(geo.safeAreaInsets.bottom) + (hasBottomTabBar ? 62 : 10)
            let theme = colorScheme == .light ? "light" : "dark"

            ZStack {
                Color(red: colorScheme == .light ? 0.961 : 0.020,
                      green: colorScheme == .light ? 0.961 : 0.020,
                      blue: colorScheme == .light ? 0.969 : 0.027)
                    .ignoresSafeArea()

                if let hubURL {
                    IOSMusicHubWebView(
                        address: hubURL,
                        safeTop: safeTop,
                        safeBottom: safeBottom,
                        theme: theme,
                        playbackStateJSON: playbackStateJSON,
                        onMessage: { payload in handleMusicBridgeMessage(payload) }
                    )
                    .ignoresSafeArea()
                } else {
                    VStack(spacing: 14) {
                        if !bootFailed {
                            ProgressView().tint(.white)
                        } else {
                            Image(systemName: "music.note.list")
                                .font(.system(size: 38))
                                .foregroundStyle(.secondary)
                        }
                        Text(statusMessage)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                        if bootFailed {
                            Button("重新连接音乐中心") {
                                Task { await bootstrapAndLoad(safeTop: safeTop, safeBottom: safeBottom) }
                            }
                            .buttonStyle(.borderedProminent)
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
                    playbackStateJSON = makePlaybackStateJSON()
                    try? await Task.sleep(nanoseconds: audio.isPlaying ? 180_000_000 : 500_000_000)
                }
            }
        }
        .sheet(item: $shareItem) { item in
            ShareSheet(items: [item.url])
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
        hubURL = nil
        statusMessage = "正在启动 MeloX 统一音乐引擎…"

        let engine = MobileGlassEngineClient.shared
        for _ in 0..<20 {
            if engine.port > 0 && !engine.token.isEmpty { break }
            try? await Task.sleep(nanoseconds: 150_000_000)
        }
        let port = engine.port
        let token = engine.token
        guard port > 0, !token.isEmpty else {
            bootFailed = true
            statusMessage = "本机统一引擎尚未就绪，请稍候点击重试"
            return
        }

        let scopePayloads: [[String: Any]] = store.scopes
            .filter { $0.kind == "music" }
            .map { sc in
                [
                    "scope_id": sc.id,
                    "site_id": drive.siteID,
                    "root_path": sc.rootPath,
                    "kind": "music",
                    "label": (sc.rootPath as NSString).lastPathComponent
                ]
            }

        let body: [String: Any] = [
            "site_id": drive.siteID,
            "openlist_url": drive.base.absoluteString,
            "openlist_token": drive.token,
            "scopes": scopePayloads
        ]

        if let bootURL = URL(string: "http://127.0.0.1:\(port)/v1/music/bootstrap"),
           let data = try? JSONSerialization.data(withJSONObject: body) {
            var req = URLRequest(url: bootURL)
            req.httpMethod = "POST"
            req.timeoutInterval = 25
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            req.httpBody = data
            _ = try? await URLSession.shared.data(for: req)
        }

        let key = SHA256.hash(data: Data(("glass-music:" + token).utf8))
            .map { String(format: "%02x", $0) }.joined()
        let encodedSite = drive.siteID.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? drive.siteID
        let theme = colorScheme == .light ? "light" : "dark"
        hubURL = URL(string: "http://127.0.0.1:\(port)/v1/music-ui#key=\(key)&site_id=\(encodedSite)&platform=ios&safe_top=\(safeTop)&safe_bottom=\(safeBottom)&theme=\(theme)")
    }

    private func handleMusicBridgeMessage(_ payload: [String: Any]) {
        guard let msgType = payload["type"] as? String else { return }
        switch msgType {
        case "play_queue":
            let startPath = payload["start_path"] as? String ?? ""
            let wantShuffle = (payload["shuffle"] as? Bool) ?? false
            var entries: [Entry] = []
            if let arr = payload["tracks"] as? [[String: Any]] {
                for row in arr {
                    guard let rp = row["remote_path"] as? String, !rp.isEmpty else { continue }
                    let dir = (rp as NSString).deletingLastPathComponent
                    let nm = (row["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? (rp as NSString).lastPathComponent
                    let sg = row["sign"] as? String ?? ""
                    let sz = (row["size"] as? NSNumber)?.int64Value ?? 0
                    entries.append(Entry(name: nm, is_dir: false, size: sz, modified: nil, sign: sg, thumb: nil, raw_url: nil, folder: dir.isEmpty ? "/" : dir, provider: nil))
                }
            }
            guard let start = entries.first(where: { $0.id.caseInsensitiveCompare(startPath) == .orderedSame }) ?? entries.first else { return }
            if wantShuffle && !audio.isShuffle { audio.toggleShuffle() }
            audio.playFromFolder(drive: drive, folderPath: start.folder, entries: entries, startEntry: start)
            playbackStateJSON = makePlaybackStateJSON()
        case "toggle_play":
            audio.togglePlayPause()
            playbackStateJSON = makePlaybackStateJSON()
        case "next":
            audio.next(userInitiated: true)
            playbackStateJSON = makePlaybackStateJSON()
        case "prev":
            audio.previous()
            playbackStateJSON = makePlaybackStateJSON()
        case "seek":
            if let sec = (payload["position_sec"] as? NSNumber)?.doubleValue {
                audio.seek(to: sec)
                playbackStateJSON = makePlaybackStateJSON()
            }
        case "set_volume":
            if let v = (payload["volume"] as? NSNumber)?.doubleValue {
                audio.setVolume(v)
                playbackStateJSON = makePlaybackStateJSON()
            }
        case "toggle_shuffle":
            audio.toggleShuffle()
            playbackStateJSON = makePlaybackStateJSON()
        case "cycle_repeat":
            audio.cycleRepeat()
            playbackStateJSON = makePlaybackStateJSON()
        case "apply_melox_audio":
            if let cfg = payload["config"] as? [String: Any], let autoFetch = cfg["lyrics_auto_fetch"] as? Bool {
                audio.lrclibAutoFetchEnabled = autoFetch
            }
        case "download":
            guard let rp = payload["remote_path"] as? String, !rp.isEmpty else { return }
            let dir = (rp as NSString).deletingLastPathComponent
            let nm = (payload["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? (rp as NSString).lastPathComponent
            let sg = payload["sign"] as? String ?? ""
            let sz = (payload["size"] as? NSNumber)?.int64Value ?? 0
            let entry = Entry(name: nm, is_dir: false, size: sz, modified: nil, sign: sg, thumb: nil, raw_url: nil, folder: dir.isEmpty ? "/" : dir, provider: nil)
            Task {
                if let fileURL = try? await drive.downloadToFile(entry: entry, progress: { _ in }) {
                    await MainActor.run { shareItem = MusicSharePayload(url: fileURL) }
                }
            }
        case "scope_deleted":
            if let rp = payload["root_path"] as? String, !rp.isEmpty {
                store.scopes.removeAll { $0.kind == "music" && $0.rootPath.caseInsensitiveCompare(rp) == .orderedSame }
                store.save()
            }
        default:
            break
        }
    }
}

private struct IOSMusicHubWebView: UIViewRepresentable {
    let address: URL
    let safeTop: Int
    let safeBottom: Int
    let theme: String
    let playbackStateJSON: String
    let onMessage: @MainActor ([String: Any]) -> Void

    @MainActor
    final class Coordinator: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
        var loadedURL: URL?
        var lastSafeTop: Int = -1
        var lastSafeBottom: Int = -1
        var lastTheme: String = ""
        var lastStateJSON: String = ""
        var onMessage: @MainActor ([String: Any]) -> Void

        init(onMessage: @escaping @MainActor ([String: Any]) -> Void) {
            self.onMessage = onMessage
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            if !lastStateJSON.isEmpty {
                webView.evaluateJavaScript("window.__glassMusicPlaybackState && window.__glassMusicPlaybackState(\(lastStateJSON))", completionHandler: nil)
            }
        }

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            guard message.name == "musicBridge" else { return }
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
        cfg.allowsInlineMediaPlayback = true
        cfg.userContentController.add(context.coordinator, name: "musicBridge")
        let wv = WKWebView(frame: .zero, configuration: cfg)
        wv.navigationDelegate = context.coordinator
        let bg = UIColor(red: 5.0 / 255.0, green: 5.0 / 255.0, blue: 7.0 / 255.0, alpha: 1.0)
        wv.isOpaque = false
        wv.backgroundColor = bg
        wv.scrollView.backgroundColor = bg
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
            context.coordinator.lastStateJSON = ""
            uiView.load(URLRequest(url: address))
            return
        }
        if context.coordinator.lastSafeTop != safeTop || context.coordinator.lastSafeBottom != safeBottom {
            context.coordinator.lastSafeTop = safeTop
            context.coordinator.lastSafeBottom = safeBottom
            uiView.evaluateJavaScript("window.__glassMusicSetSafeArea && window.__glassMusicSetSafeArea(\(safeTop), \(safeBottom))", completionHandler: nil)
        }
        if context.coordinator.lastTheme != theme {
            context.coordinator.lastTheme = theme
            uiView.evaluateJavaScript("window.__glassMusicSetTheme && window.__glassMusicSetTheme('\(theme)')", completionHandler: nil)
        }
        if !playbackStateJSON.isEmpty && context.coordinator.lastStateJSON != playbackStateJSON {
            context.coordinator.lastStateJSON = playbackStateJSON
            uiView.evaluateJavaScript("window.__glassMusicPlaybackState && window.__glassMusicPlaybackState(\(playbackStateJSON))", completionHandler: nil)
        }
    }

    static func dismantleUIView(_ uiView: WKWebView, coordinator: Coordinator) {
        uiView.configuration.userContentController.removeScriptMessageHandler(forName: "musicBridge")
    }
}

// MARK: - 3. iOS / iPhone Duo / iPad mini 8 Books & Comics Center (Unified WKURLSchemeHandler + Local Disk Cache — ZERO private WebKit KVC!)

private final class GlassIOSBookSchemeHandler: NSObject, WKURLSchemeHandler {
    let readerDir: URL
    let bookFileURL: URL
    let bookMime: String

    init(readerDir: URL, bookFileURL: URL, bookMime: String) {
        self.readerDir = readerDir
        self.bookFileURL = bookFileURL
        self.bookMime = bookMime
    }

    func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
        guard let reqURL = urlSchemeTask.request.url else {
            urlSchemeTask.didFailWithError(URLError(.badURL))
            return
        }
        let path = reqURL.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let targetURL: URL
        let mime: String
        if path == "book" {
            targetURL = bookFileURL
            mime = bookMime
        } else {
            let fileName = path.isEmpty ? "glass-reader.html" : path
            targetURL = readerDir.appendingPathComponent(fileName)
            if fileName.hasSuffix(".html") { mime = "text/html; charset=utf-8" }
            else if fileName.hasSuffix(".js") || fileName.hasSuffix(".mjs") { mime = "application/javascript; charset=utf-8" }
            else if fileName.hasSuffix(".css") { mime = "text/css; charset=utf-8" }
            else if fileName.hasSuffix(".json") { mime = "application/json; charset=utf-8" }
            else { mime = "application/octet-stream" }
        }
        guard let data = try? Data(contentsOf: targetURL) else {
            if let notFound = HTTPURLResponse(url: reqURL, statusCode: 404, httpVersion: "HTTP/1.1", headerFields: ["Access-Control-Allow-Origin": "*"]) {
                urlSchemeTask.didReceive(notFound)
            }
            urlSchemeTask.didFinish()
            return
        }
        let headers: [String: String] = [
            "Content-Type": mime,
            "Content-Length": "\(data.count)",
            "Access-Control-Allow-Origin": "*",
            "Cache-Control": "no-store"
        ]
        if let resp = HTTPURLResponse(url: reqURL, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers) {
            urlSchemeTask.didReceive(resp)
            urlSchemeTask.didReceive(data)
            urlSchemeTask.didFinish()
        } else {
            urlSchemeTask.didFailWithError(URLError(.cannotDecodeContentData))
        }
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {}
}

private struct MobileBookWebView: UIViewRepresentable {
    let bookLocalURL: URL?
    let bookStreamURL: URL
    let fileName: String
    let savedCfi: String
    let onProgress: (String, Double) -> Void
    let onClose: () -> Void

    final class Coordinator: NSObject, WKScriptMessageHandler {
        let onProgress: (String, Double) -> Void
        let onClose: () -> Void
        weak var webView: WKWebView?
        var schemeHandler: GlassIOSBookSchemeHandler?
        init(onProgress: @escaping (String, Double) -> Void, onClose: @escaping () -> Void) {
            self.onProgress = onProgress
            self.onClose = onClose
        }
        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            guard let text = message.body as? String,
                  let data = text.data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
            let type = json["type"] as? String ?? "progress"
            if type == "close" {
                DispatchQueue.main.async { self.onClose() }
                return
            }
            if type == "progress" {
                onProgress(json["cfi"] as? String ?? "", json["fraction"] as? Double ?? 0)
            }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(onProgress: onProgress, onClose: onClose) }

    func makeUIView(context: Context) -> WKWebView {
        let ext = (fileName as NSString).pathExtension.lowercased()
        let cfg = WKWebViewConfiguration()
        cfg.userContentController.add(context.coordinator, name: "bookBridge")

        if ext != "pdf",
           let localBook = bookLocalURL,
           let readerDir = Bundle.main.resourceURL?.appendingPathComponent("BookReader"),
           FileManager.default.fileExists(atPath: readerDir.appendingPathComponent("glass-reader.html").path) {
            let mime: String = {
                switch ext {
                case "epub": return "application/epub+zip"
                case "txt", "md", "markdown": return "text/plain; charset=utf-8"
                case "cbz": return "application/vnd.comicbook+zip"
                default: return "application/octet-stream"
                }
            }()
            let handler = GlassIOSBookSchemeHandler(readerDir: readerDir, bookFileURL: localBook, bookMime: mime)
            context.coordinator.schemeHandler = handler
            cfg.setURLSchemeHandler(handler, forURLScheme: "glass-reader")
            let wv = WKWebView(frame: .zero, configuration: cfg)
            context.coordinator.webView = wv
            wv.scrollView.contentInsetAdjustmentBehavior = .never
            var comps = URLComponents(string: "glass-reader://app/glass-reader.html")
            comps?.queryItems = [
                URLQueryItem(name: "url", value: "glass-reader://app/book"),
                URLQueryItem(name: "name", value: fileName),
                URLQueryItem(name: "cfi", value: savedCfi),
                URLQueryItem(name: "showBack", value: "1")
            ]
            if let finalURL = comps?.url {
                wv.load(URLRequest(url: finalURL))
                return wv
            }
        }
        let wv = WKWebView(frame: .zero, configuration: cfg)
        context.coordinator.webView = wv
        wv.scrollView.contentInsetAdjustmentBehavior = .never
        wv.load(URLRequest(url: bookStreamURL))
        return wv
    }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
}

private struct MobileBookReaderStage: View {
    let drive: Drive
    let book: Entry
    let onClose: () -> Void

    @State private var localURL: URL?
    @State private var errorText: String?

    private var ext: String { (book.name as NSString).pathExtension.lowercased() }
    private var savedKey: String { "mob.book.cfi.\(book.id)" }

    var body: some View {
        ZStack(alignment: .topLeading) {
            if ext == "pdf" {
                MobileBookWebView(
                    bookLocalURL: nil,
                    bookStreamURL: book.proxy(drive.base),
                    fileName: book.name,
                    savedCfi: "",
                    onProgress: { _, _ in },
                    onClose: onClose
                )
                .ignoresSafeArea()
                Button { onClose() } label: {
                    Image(systemName: "chevron.left").font(.callout.bold()).foregroundStyle(.white)
                        .padding(10).background(.black.opacity(0.45), in: Circle())
                }.padding(.leading, 14).padding(.top, 12)
            } else if let err = errorText {
                VStack(spacing: 12) {
                    Text("图书加载失败").font(.headline)
                    Text(err).font(.caption).foregroundStyle(.secondary)
                    Button("返回书架") { onClose() }.buttonStyle(.borderedProminent)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color(red: 0.96, green: 0.93, blue: 0.86))
            } else if let ready = localURL {
                MobileBookWebView(
                    bookLocalURL: ready,
                    bookStreamURL: book.proxy(drive.base),
                    fileName: book.name,
                    savedCfi: UserDefaults.standard.string(forKey: savedKey) ?? "",
                    onProgress: { cfi, frac in
                        if !cfi.isEmpty { UserDefaults.standard.set(cfi, forKey: savedKey) }
                        let siteID = drive.siteID
                        let remotePath = book.id
                        Task.detached {
                            let port = await MainActor.run { MobileGlassEngineClient.shared.port }
                            let token = await MainActor.run { MobileGlassEngineClient.shared.token }
                            guard port > 0, !token.isEmpty,
                                  let url = URL(string: "http://127.0.0.1:\(port)/v1/books/progress") else { return }
                            var req = URLRequest(url: url)
                            req.httpMethod = "POST"
                            req.timeoutInterval = 5
                            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
                            let payload: [String: Any] = [
                                "site_id": siteID,
                                "remote_path": remotePath,
                                "fraction": frac,
                                "cfi": cfi
                            ]
                            req.httpBody = try? JSONSerialization.data(withJSONObject: payload)
                            _ = try? await URLSession.shared.data(for: req)
                        }
                    },
                    onClose: onClose
                )
                .ignoresSafeArea()
            } else {
                VStack(spacing: 12) {
                    ProgressView()
                    Text("正在缓存「\((book.name as NSString).deletingPathExtension)」…")
                        .font(.subheadline.weight(.medium))
                    Button("取消") { onClose() }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color(red: 0.96, green: 0.93, blue: 0.86))
            }
        }
        .statusBarHidden(true)
        .task {
            guard ext != "pdf" else { return }
            let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            let dir = base.appendingPathComponent("OpenListBooks", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let hash = SHA256.hash(data: Data("\(book.id)|\(book.size)".utf8))
                .map { String(format: "%02x", $0) }.joined().prefix(24)
            let dest = dir.appendingPathComponent("\(hash).\(ext.isEmpty ? "bin" : ext)")
            let existing = (try? FileManager.default.attributesOfItem(atPath: dest.path)[.size] as? Int64) ?? 0
            if FileManager.default.fileExists(atPath: dest.path) && existing > 0 && (book.size <= 0 || existing == book.size) {
                localURL = dest
                return
            }
            var req = URLRequest(url: book.proxy(drive.base))
            if !drive.token.isEmpty { req.setValue(drive.token, forHTTPHeaderField: "Authorization") }
            do {
                let (tmp, resp) = try await Drive.session.download(for: req)
                if let http = resp as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                    errorText = "HTTP \(http.statusCode)"
                    return
                }
                try? FileManager.default.removeItem(at: dest)
                try FileManager.default.moveItem(at: tmp, to: dest)
                localURL = dest
            } catch {
                errorText = error.localizedDescription
            }
        }
    }
}

struct MobileBooksCenterView: View {
    let drive: Drive
    var hasBottomTabBar: Bool = true
    @ObservedObject private var store = MobileCentersStore.shared
    @Environment(\.colorScheme) private var colorScheme

    @State private var hubURL: URL?
    @State private var statusMessage = "正在启动 Legado 统一图书中心…"
    @State private var bootFailed = false
    @State private var openingBook: Entry?
    @State private var refreshNonce = 0

    var body: some View {
        GeometryReader { geo in
            let safeTop = Int(geo.safeAreaInsets.top)
            let safeBottom = Int(geo.safeAreaInsets.bottom) + (hasBottomTabBar ? 60 : 8)
            let theme = colorScheme == .dark ? "dark" : "light"

            ZStack {
                Color(red: colorScheme == .dark ? 0.047 : 1.0,
                      green: colorScheme == .dark ? 0.051 : 1.0,
                      blue: colorScheme == .dark ? 0.063 : 1.0)
                    .ignoresSafeArea()

                if let hubURL {
                    IOSBooksHubWebView(
                        address: hubURL,
                        safeTop: safeTop,
                        safeBottom: safeBottom,
                        theme: theme,
                        refreshNonce: refreshNonce,
                        onMessage: { payload in handleBooksBridgeMessage(payload) }
                    )
                    .ignoresSafeArea()
                } else {
                    VStack(spacing: 14) {
                        if !bootFailed {
                            ProgressView()
                        } else {
                            Image(systemName: "books.vertical")
                                .font(.system(size: 38))
                                .foregroundStyle(.secondary)
                        }
                        Text(statusMessage)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                        if bootFailed {
                            Button("重新连接图书中心") {
                                Task { await bootstrapAndLoad(safeTop: safeTop, safeBottom: safeBottom) }
                            }
                            .buttonStyle(.borderedProminent)
                        }
                    }
                    .padding(28)
                }
            }
            .task(id: drive.siteID) {
                await bootstrapAndLoad(safeTop: safeTop, safeBottom: safeBottom)
            }
        }
        .fullScreenCover(item: $openingBook, onDismiss: { refreshNonce += 1 }) { book in
            MobileBookReaderStage(drive: drive, book: book) { openingBook = nil }
        }
    }

    private func bootstrapAndLoad(safeTop: Int, safeBottom: Int) async {
        bootFailed = false
        hubURL = nil
        statusMessage = "正在启动 Legado 统一图书中心…"

        let engine = MobileGlassEngineClient.shared
        for _ in 0..<20 {
            if engine.port > 0 && !engine.token.isEmpty { break }
            try? await Task.sleep(nanoseconds: 150_000_000)
        }
        let port = engine.port
        let token = engine.token
        guard port > 0, !token.isEmpty else {
            bootFailed = true
            statusMessage = "本机统一引擎尚未就绪，请稍候点击重试"
            return
        }

        let scopePayloads: [[String: Any]] = store.scopes
            .filter { $0.kind == "books" }
            .map { sc in
                [
                    "scope_id": sc.id,
                    "site_id": drive.siteID,
                    "root_path": sc.rootPath,
                    "kind": "books",
                    "label": (sc.rootPath as NSString).lastPathComponent
                ]
            }

        let body: [String: Any] = [
            "site_id": drive.siteID,
            "openlist_url": drive.base.absoluteString,
            "openlist_token": drive.token,
            "scopes": scopePayloads
        ]

        if let bootURL = URL(string: "http://127.0.0.1:\(port)/v1/books/bootstrap"),
           let data = try? JSONSerialization.data(withJSONObject: body) {
            var req = URLRequest(url: bootURL)
            req.httpMethod = "POST"
            req.timeoutInterval = 25
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            req.httpBody = data
            _ = try? await URLSession.shared.data(for: req)
        }

        let key = SHA256.hash(data: Data(("glass-books:" + token).utf8))
            .map { String(format: "%02x", $0) }.joined()
        let encodedSite = drive.siteID.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? drive.siteID
        let theme = colorScheme == .dark ? "dark" : "light"
        hubURL = URL(string: "http://127.0.0.1:\(port)/v1/books-ui#key=\(key)&site_id=\(encodedSite)&platform=ios&safe_top=\(safeTop)&safe_bottom=\(safeBottom)&theme=\(theme)")
    }

    private func handleBooksBridgeMessage(_ payload: [String: Any]) {
        guard let msgType = payload["type"] as? String else { return }
        if msgType == "open_cloud_book" {
            guard let rp = payload["remote_path"] as? String, !rp.isEmpty else { return }
            let dir = (rp as NSString).deletingLastPathComponent
            let nm = (payload["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? (rp as NSString).lastPathComponent
            let sg = payload["sign"] as? String ?? ""
            let sz = (payload["size"] as? NSNumber)?.int64Value ?? 0
            openingBook = Entry(name: nm, is_dir: false, size: sz, modified: nil, sign: sg, thumb: nil, raw_url: nil, folder: dir.isEmpty ? "/" : dir, provider: nil)
        } else if msgType == "scope_deleted", let rp = payload["root_path"] as? String, !rp.isEmpty {
            store.scopes.removeAll { $0.kind == "books" && $0.rootPath.caseInsensitiveCompare(rp) == .orderedSame }
            store.save()
        }
    }
}

private struct IOSBooksHubWebView: UIViewRepresentable {
    let address: URL
    let safeTop: Int
    let safeBottom: Int
    let theme: String
    let refreshNonce: Int
    let onMessage: @MainActor ([String: Any]) -> Void

    @MainActor
    final class Coordinator: NSObject, WKScriptMessageHandler {
        var loadedURL: URL?
        var lastSafeTop: Int = -1
        var lastSafeBottom: Int = -1
        var lastTheme: String = ""
        var lastRefreshNonce: Int = 0
        var onMessage: @MainActor ([String: Any]) -> Void

        init(onMessage: @escaping @MainActor ([String: Any]) -> Void) {
            self.onMessage = onMessage
        }

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            guard message.name == "booksBridge" else { return }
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
        cfg.userContentController.add(context.coordinator, name: "booksBridge")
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
            uiView.evaluateJavaScript("window.__glassBooksSetSafeArea && window.__glassBooksSetSafeArea(\(safeTop), \(safeBottom))", completionHandler: nil)
        }
        if context.coordinator.lastTheme != theme {
            context.coordinator.lastTheme = theme
            uiView.evaluateJavaScript("window.__glassBooksSetTheme && window.__glassBooksSetTheme('\(theme)')", completionHandler: nil)
        }
        if context.coordinator.lastRefreshNonce != refreshNonce {
            context.coordinator.lastRefreshNonce = refreshNonce
            uiView.evaluateJavaScript("window.__glassBooksRefresh && window.__glassBooksRefresh()", completionHandler: nil)
        }
    }

    static func dismantleUIView(_ uiView: WKWebView, coordinator: Coordinator) {
        uiView.configuration.userContentController.removeScriptMessageHandler(forName: "booksBridge")
    }
}
