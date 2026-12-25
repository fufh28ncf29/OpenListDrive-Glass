import AppKit
import OpenListCore
import OpenListSDK
import PDFKit
import SwiftUI
import WebKit
import CryptoKit
import OpenListService

// MARK: - Shared macOS 3-Center Store (Reuses coordinator.database global index — ZERO duplicate DB!)

struct MacLibraryScope: Identifiable, Codable, Hashable {
    var id: String = UUID().uuidString
    var siteID: String
    var rootPath: String
    var kind: String // movie | tv | anime | video_personal | music | books
    var writebackNfo: Bool = true
}

struct MacMediaEnrichment: Codable, Hashable {
    var remotePath: String
    var kind: String
    var title: String
    var originalTitle: String
    var year: Int?
    var overview: String
    var rating: Double?
    var tmdbId: Int?
    var bangumiId: Int?
    var posterURL: String
    var backdropURL: String
    var source: String
}

struct MacScraperConfig: Codable {
    var tmdbApiKey: String = ""
    var tmdbApiBase: String = "https://api.themoviedb.org/3"
    var tmdbImageBase: String = "https://image.tmdb.org/t/p/w500"
    var bangumiApiBase: String = "https://api.bgm.tv"
    var defaultWriteback: Bool = true
}

@MainActor
@Observable
final class MacCentersStore {
    static let shared = MacCentersStore()

    var scopes: [MacLibraryScope] = []
    var enrichments: [String: MacMediaEnrichment] = [:]
    var bookProgress: [String: Double] = [:]
    var bookCfi: [String: String] = [:]
    var scraperConfig = MacScraperConfig()
    var statusText: String = ""

    // Global full-window immersive book reader state (rendered above NavigationSplitView in MainWindowView!)
    var activeBookItem: RemoteFileItem?
    var activeBookLocalURL: URL?
    var activeBookPdfData: Data?
    var activeBookTitle: String = ""
    var isImmersiveBookOpen: Bool { activeBookLocalURL != nil || activeBookPdfData != nil }

    func closeActiveBook() {
        activeBookItem = nil
        activeBookLocalURL = nil
        activeBookPdfData = nil
        activeBookTitle = ""
    }

    private let scopesKey = "openlist.glass.mac.scopes.v1"
    private let enrichKey = "openlist.glass.mac.enrichment.v1"
    private let bookProgKey = "openlist.glass.mac.bookprog.v1"
    private let bookCfiKey = "openlist.glass.mac.bookcfi.v1"
    private let scraperKey = "openlist.glass.mac.scraper.v1"

    private init() {
        if let d = UserDefaults.standard.data(forKey: scopesKey), let s = try? JSONDecoder().decode([MacLibraryScope].self, from: d) { scopes = s }
        if let d = UserDefaults.standard.data(forKey: enrichKey), let e = try? JSONDecoder().decode([String: MacMediaEnrichment].self, from: d) { enrichments = e }
        if let d = UserDefaults.standard.data(forKey: bookProgKey), let p = try? JSONDecoder().decode([String: Double].self, from: d) { bookProgress = p }
        if let d = UserDefaults.standard.data(forKey: bookCfiKey), let c = try? JSONDecoder().decode([String: String].self, from: d) { bookCfi = c }
        if let d = UserDefaults.standard.data(forKey: scraperKey), let c = try? JSONDecoder().decode(MacScraperConfig.self, from: d) { scraperConfig = c }
    }

    func save() {
        if let d = try? JSONEncoder().encode(scopes) { UserDefaults.standard.set(d, forKey: scopesKey) }
        if let d = try? JSONEncoder().encode(enrichments) { UserDefaults.standard.set(d, forKey: enrichKey) }
        if let d = try? JSONEncoder().encode(bookProgress) { UserDefaults.standard.set(d, forKey: bookProgKey) }
        if let d = try? JSONEncoder().encode(bookCfi) { UserDefaults.standard.set(d, forKey: bookCfiKey) }
        if let d = try? JSONEncoder().encode(scraperConfig) { UserDefaults.standard.set(d, forKey: scraperKey) }
    }

    /// Targeted single-scope directory indexing (NEVER crawls unrelated cloud folders!).
    func ensureScopeIndexed(siteID: UUID, client: OpenListClient, db: MetadataDatabase, rootPath: String) async {
        let normalized = rootPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "/" : rootPath
        var queue: [String] = [normalized]
        var visited = Set<String>()
        var dirsVisited = 0
        while !queue.isEmpty && dirsVisited < 100 {
            let cur = queue.removeFirst()
            guard visited.insert(cur).inserted else { continue }
            dirsVisited += 1
            if let listing = try? await client.listAllEntries(path: cur, perPage: 250, refresh: false) {
                try? await db.saveDirectoryListing(siteID: siteID, dirPath: cur, listing: listing)
                for item in listing.items where item.isDir && !item.name.hasPrefix(".") {
                    queue.append(item.path)
                }
            }
        }
    }

    func syncScopeToEngine(_ sc: MacLibraryScope, deleted: Bool = false) {
        Task {
            let port = await GlassEngineClient.shared.port
            let token = await GlassEngineClient.shared.token
            guard port > 0 else { return }
            if deleted {
                guard let q = sc.id.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
                      let url = URL(string: "http://127.0.0.1:\(port)/v1/scopes?scope_id=\(q)") else { return }
                var req = URLRequest(url: url); req.httpMethod = "DELETE"
                if !token.isEmpty { req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
                _ = try? await URLSession.shared.data(for: req)
            } else {
                guard let url = URL(string: "http://127.0.0.1:\(port)/v1/scopes") else { return }
                var req = URLRequest(url: url); req.httpMethod = "POST"
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                if !token.isEmpty { req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
                req.httpBody = try? JSONSerialization.data(withJSONObject: [
                    "scope_id": sc.id,
                    "site_id": sc.siteID,
                    "root_path": sc.rootPath,
                    "kind": sc.kind,
                    "writeback_nfo": sc.writebackNfo,
                    "label": (sc.rootPath as NSString).lastPathComponent
                ])
                _ = try? await URLSession.shared.data(for: req)
            }
        }
    }

    func cleanTitle(_ fileName: String) -> String {
        let stem = (fileName as NSString).deletingPathExtension
        var s = stem
        // Use ASCII boundary so CJK-glued titles like `好想做一次S01E02.mp4` strip S01E02 cleanly!
        s = s.replacingOccurrences(of: #"(?i)(?<![A-Za-z0-9])S\d{1,2}[\s._-]*E\d{1,4}(?![A-Za-z0-9]).*$"#, with: "", options: .regularExpression)
        s = s.replacingOccurrences(of: #"第\s*\d{1,4}\s*[集话話].*$"#, with: "", options: .regularExpression)
        s = s.replacingOccurrences(of: #"\[[^\]]*\]|【[^】]*】|\([^\)]*\)"#, with: " ", options: .regularExpression)
        s = s.replacingOccurrences(of: #"(?i)\b(2160p|4k|1080p|720p|remux|bluray|blu-ray|web-dl|hevc|x265|x264|hdr10\+?|10bit)\b"#, with: " ", options: .regularExpression)
        s = s.replacingOccurrences(of: ".", with: " ").replacingOccurrences(of: "_", with: " ")
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: " -—·"))
        if s.isEmpty {
            if let rx = try? NSRegularExpression(pattern: #"\[([^\]]+)\]|【([^】]+)】"#) {
                let ns = stem as NSString
                for m in rx.matches(in: stem, range: NSRange(location: 0, length: ns.length)) {
                    let r = m.range(at: 1).location != NSNotFound ? m.range(at: 1) : m.range(at: 2)
                    if r.location != NSNotFound {
                        let cand = ns.substring(with: r).trimmingCharacters(in: .whitespacesAndNewlines)
                        if !cand.isEmpty && cand.range(of: #"(?i)^(全\d|中字|中英|双语|英语|国语|蓝光|1080p|2160p|4k|\d+[gm]b?$)"#, options: .regularExpression) == nil {
                            return cand
                        }
                    }
                }
            }
            return stem
        }
        return s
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

    func scrapeScope(_ scope: MacLibraryScope, files: [RemoteFileItem], client: OpenListClient) async -> Int {
        let allowOnline = ["movie", "tv", "anime"].contains(scope.kind)
        var count = 0
        var seriesCache: [String: MacMediaEnrichment?] = [:]
        statusText = ""
        for file in files {
            let key = "\(scope.siteID)|\(file.path)"
            if let existing = enrichments[key] {
                let matched = (existing.source == "tmdb" || existing.source == "bangumi" || existing.source == "cloud_nfo" || existing.source == "manual")
                    && (!existing.posterURL.isEmpty || existing.tmdbId != nil || existing.bangumiId != nil || existing.source == "manual" || existing.source == "cloud_nfo")
                if matched || (!allowOnline && existing.source == "local_index") { continue }
            }
            let title = cleanTitle(file.name)
            if !allowOnline {
                enrichments[key] = MacMediaEnrichment(remotePath: file.path, kind: "video_personal", title: title, originalTitle: "", year: nil, overview: "", rating: nil, tmdbId: nil, bangumiId: nil, posterURL: "", backdropURL: "", source: "local_index")
                count += 1
                continue
            }
            let cacheKey = "\(scope.kind)|\(title.lowercased())"
            var result: MacMediaEnrichment?
            if let cached = seriesCache[cacheKey] {
                if var hit = cached {
                    hit.remotePath = file.path
                    result = hit
                }
            } else {
                if scope.kind == "anime" {
                    result = await fetchBangumi(remotePath: file.path, query: title)
                }
                if result == nil, !scraperConfig.tmdbApiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    result = await fetchTmdb(remotePath: file.path, kind: scope.kind, query: title)
                }
                if result == nil && scope.kind == "tv" {
                    result = await fetchBangumi(remotePath: file.path, query: title)
                }
                seriesCache[cacheKey] = result
            }
            if let r = result {
                enrichments[key] = r
                count += 1
                if scope.writebackNfo {
                    await writebackNfoAndPoster(file: file, meta: r, client: client)
                }
            }
        }
        save()
        return count
    }

    private func fetchBangumi(remotePath: String, query: String) async -> MacMediaEnrichment? {
        guard let url = URL(string: "\(scraperConfig.bangumiApiBase.trimmingCharacters(in: CharacterSet(charactersIn: "/")))/v0/search/subjects?limit=2") else { return nil }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 180
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("OpenListDrive-Glass/1.0", forHTTPHeaderField: "User-Agent")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["keyword": query, "filter": ["type": [2]]])
        guard let (data, resp) = try? await URLSession.shared.data(for: req), (resp as? HTTPURLResponse)?.statusCode == 200,
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let first = (root["data"] as? [[String: Any]])?.first else { return nil }
        let cn = first["name_cn"] as? String ?? ""
        let orig = first["name"] as? String ?? ""
        let poster = ((first["images"] as? [String: Any])?["large"] as? String) ?? ""
        let score = (first["rating"] as? [String: Any])?["score"] as? Double
        let date = first["date"] as? String ?? ""
        let year = date.count >= 4 ? Int(date.prefix(4)) : nil
        return MacMediaEnrichment(remotePath: remotePath, kind: "anime", title: cn.isEmpty ? orig : cn, originalTitle: orig, year: year, overview: first["summary"] as? String ?? "", rating: score, tmdbId: nil, bangumiId: first["id"] as? Int, posterURL: poster, backdropURL: poster, source: "bangumi")
    }

    private func fetchTmdb(remotePath: String, kind: String, query: String) async -> MacMediaEnrichment? {
        let media = kind == "movie" ? "movie" : "tv"
        var rawKey = scraperConfig.tmdbApiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if rawKey.lowercased().hasPrefix("bearer ") { rawKey = String(rawKey.dropFirst(7)).trimmingCharacters(in: .whitespacesAndNewlines) }
        guard !rawKey.isEmpty, let q = query.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) else { return nil }
        let isBearer = rawKey.count > 45 || rawKey.contains(".")
        let base = scraperConfig.tmdbApiBase.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let urlStr = isBearer
            ? "\(base)/search/\(media)?language=zh-CN&query=\(q)"
            : "\(base)/search/\(media)?api_key=\(rawKey.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? rawKey)&language=zh-CN&query=\(q)"
        guard let url = URL(string: urlStr) else { return nil }
        var req = URLRequest(url: url)
        req.timeoutInterval = 15
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        if isBearer { req.setValue("Bearer \(rawKey)", forHTTPHeaderField: "Authorization") }
        guard let (data, resp) = try? await URLSession.shared.data(for: req) else {
            statusText = "TMDB 连接失败或超时，请检查代理或 TMDB 反代地址"
            return nil
        }
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200 else {
            statusText = code == 401 ? "TMDB Key/Token 无效 (HTTP 401)" : "TMDB 返回 HTTP \(code)"
            return nil
        }
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let first = (root["results"] as? [[String: Any]])?.first else { return nil }
        let title = (media == "tv" ? first["name"] : first["title"]) as? String ?? query
        let orig = (media == "tv" ? first["original_name"] : first["original_title"]) as? String ?? ""
        let date = (media == "tv" ? first["first_air_date"] : first["release_date"]) as? String ?? ""
        let pp = first["poster_path"] as? String ?? ""
        let bp = first["backdrop_path"] as? String ?? pp
        let imgBase = scraperConfig.tmdbImageBase.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return MacMediaEnrichment(remotePath: remotePath, kind: kind, title: title, originalTitle: orig, year: date.count >= 4 ? Int(date.prefix(4)) : nil, overview: first["overview"] as? String ?? "", rating: first["vote_average"] as? Double, tmdbId: first["id"] as? Int, bangumiId: nil, posterURL: pp.isEmpty ? "" : imgBase + pp, backdropURL: bp.isEmpty ? "" : imgBase.replacingOccurrences(of: "/w500", with: "/w1280") + bp, source: "tmdb")
    }

    private func writebackNfoAndPoster(file: RemoteFileItem, meta: MacMediaEnrichment, client: OpenListClient) async {
        let parent = (file.path as NSString).deletingLastPathComponent
        let stem = (file.name as NSString).deletingPathExtension
        let tag = meta.kind == "movie" ? "movie" : "episodedetails"
        let xml = "<?xml version=\"1.0\" encoding=\"utf-8\"?>\n<\(tag)>\n  <title>\(meta.title)</title>\n  <plot>\(meta.overview)</plot>\n</\(tag)>\n"
        let tmpNfo = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).nfo")
        try? xml.write(to: tmpNfo, atomically: true, encoding: .utf8)
        let nfoRemote = parent == "/" ? "/\(stem).nfo" : "\(parent)/\(stem).nfo"
        _ = try? await client.uploadFileStream(localFileURL: tmpNfo, remotePath: nfoRemote, asTask: false, verifyChecksum: false)
        try? FileManager.default.removeItem(at: tmpNfo)

        if let pu = URL(string: meta.posterURL), let (img, _) = try? await URLSession.shared.data(from: pu), img.count > 1024 {
            let tmpImg = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).jpg")
            try? img.write(to: tmpImg)
            let imgRemote = parent == "/" ? "/\(stem)-poster.jpg" : "\(parent)/\(stem)-poster.jpg"
            _ = try? await client.uploadFileStream(localFileURL: tmpImg, remotePath: imgRemote, asTask: false, verifyChecksum: false)
            try? FileManager.default.removeItem(at: tmpImg)
        }
    }
}

// MARK: - 1. macOS Cinema Center (Unified Infuse / Tsukimi / 视界 Hub + Native MediaTheater Playback)

struct MacCinemaCenterView: View {
    @Bindable var coordinator: AppCoordinator
    private let store = MacCentersStore.shared

    @State private var hubURL: URL?
    @State private var statusMessage: String = "正在启动视界影院统一引擎…"
    @State private var bootFailed = false
    @State private var refreshNonce = 0

    var body: some View {
        ZStack {
            Color(red: 7.0 / 255.0, green: 9.0 / 255.0, blue: 15.0 / 255.0)
                .ignoresSafeArea()

            if let hubURL {
                MacCinemaHubWebView(
                    address: hubURL,
                    refreshNonce: refreshNonce,
                    onMessage: { payload in handleCinemaBridgeMessage(payload) }
                )
            } else {
                VStack(spacing: 14) {
                    if !bootFailed {
                        ProgressView()
                            .controlSize(.large)
                    } else {
                        Image(systemName: "film.stack")
                            .font(.system(size: 40))
                            .foregroundStyle(.secondary)
                    }
                    Text(statusMessage)
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.86))
                    if bootFailed {
                        Button("重新连接影院引擎") {
                            Task { await bootstrapAndLoad() }
                        }
                        .buttonStyle(.borderedProminent)
                    }
                }
                .padding(32)
            }
        }
        .task(id: coordinator.selectedSite?.id) {
            await bootstrapAndLoad()
        }
    }

    private func bootstrapAndLoad() async {
        bootFailed = false
        hubURL = nil
        statusMessage = "正在启动视界影院统一引擎…"

        guard let site = coordinator.selectedSite, let client = coordinator.client(for: site.id) else {
            bootFailed = true
            statusMessage = "请先在左侧连接一个 OpenList 站点"
            return
        }

        let engine = GlassEngineClient.shared
        var port = await engine.port
        var token = await engine.token
        if port <= 0 {
            let root = (FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory)
                .appendingPathComponent("OpenListDriveGlass", isDirectory: true)
            _ = await engine.ensureStarted(dataDirectory: root)
            for _ in 0..<15 {
                port = await engine.port
                token = await engine.token
                if port > 0 && !token.isEmpty { break }
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
        }
        guard port > 0, !token.isEmpty else {
            bootFailed = true
            statusMessage = "未能启动本机统一影院引擎（glass-engine），请点击重试"
            return
        }

        let siteIDStr = site.id.uuidString
        let olToken = await client.currentToken() ?? ""
        let cinemaScopes = store.scopes.filter {
            $0.siteID == siteIDStr && ["movie", "tv", "anime", "video_personal"].contains($0.kind)
        }

        var indexedFiles: [[String: Any]] = []
        if let db = coordinator.database, !cinemaScopes.isEmpty {
            let exts: Set<String> = ["mp4", "mkv", "mov", "avi", "m4v", "webm", "ts", "m2ts", "flv", "wmv", "jpg", "jpeg", "png", "webp", "nfo", "srt", "ass", "ssa", "vtt"]
            var seen = Set<String>()
            for sc in cinemaScopes {
                if let hits = try? await db.queryIndexedFilesByExtensions(siteID: site.id, parentPath: sc.rootPath, extensions: exts) {
                    for h in hits where seen.insert(h.path).inserted {
                        indexedFiles.append([
                            "site_id": siteIDStr,
                            "dir_path": h.parentPath,
                            "remote_path": h.path,
                            "name": h.name,
                            "is_dir": h.isDir,
                            "size": h.size,
                            "modified": h.modified?.timeIntervalSince1970 ?? 0,
                            "sign": h.sign,
                            "thumb": h.thumb,
                            "file_type": h.fileType,
                            "provider": h.provider ?? "",
                            "can_write": h.canWrite
                        ])
                    }
                }
            }
        }

        let scopePayloads: [[String: Any]] = cinemaScopes.map { sc in
            [
                "scope_id": sc.id,
                "site_id": siteIDStr,
                "root_path": sc.rootPath,
                "kind": sc.kind,
                "writeback_nfo": sc.writebackNfo,
                "label": (sc.rootPath as NSString).lastPathComponent
            ]
        }

        let cfg = store.scraperConfig
        let body: [String: Any] = [
            "site_id": siteIDStr,
            "openlist_url": client.baseURL.absoluteString,
            "openlist_token": olToken,
            "scopes": scopePayloads,
            "scraper_config": [
                "tmdb_api_key": cfg.tmdbApiKey,
                "tmdb_api_base": cfg.tmdbApiBase,
                "tmdb_image_base": cfg.tmdbImageBase,
                "bangumi_api_base": cfg.bangumiApiBase,
                "default_writeback": cfg.defaultWriteback
            ],
            "files": indexedFiles
        ]

        if let bootURL = URL(string: "http://127.0.0.1:\(port)/v1/cinema/bootstrap"),
           let data = try? JSONSerialization.data(withJSONObject: body) {
            var req = URLRequest(url: bootURL)
            req.httpMethod = "POST"
            req.timeoutInterval = 30
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            req.httpBody = data
            _ = try? await URLSession.shared.data(for: req)
        }

        let key = SHA256.hash(data: Data(("glass-cinema:" + token).utf8))
            .map { String(format: "%02x", $0) }.joined()
        let encodedSite = siteIDStr.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? siteIDStr
        hubURL = URL(string: "http://127.0.0.1:\(port)/v1/cinema-ui#key=\(key)&site_id=\(encodedSite)&platform=macos")
    }

    private func handleCinemaBridgeMessage(_ payload: [String: Any]) {
        guard let msgType = payload["type"] as? String else { return }
        if msgType == "play" {
            guard let remotePath = payload["remote_path"] as? String, !remotePath.isEmpty else { return }
            let name = (payload["name"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                ?? (remotePath as NSString).lastPathComponent
            let sign = payload["sign"] as? String ?? ""
            let size = (payload["size"] as? NSNumber)?.int64Value ?? 0
            let target = RemoteFileItem(
                name: name,
                path: remotePath,
                size: size,
                isDir: false,
                modified: nil,
                created: nil,
                sign: sign,
                fileType: 2
            )
            var queueItems: [RemoteFileItem] = []
            if let qArr = payload["queue"] as? [[String: Any]] {
                for row in qArr {
                    guard let qp = row["remote_path"] as? String, !qp.isEmpty else { continue }
                    let qn = (row["name"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                        ?? (qp as NSString).lastPathComponent
                    let qsg = row["sign"] as? String ?? ""
                    let qsz = (row["size"] as? NSNumber)?.int64Value ?? 0
                    queueItems.append(RemoteFileItem(
                        name: qn, path: qp, size: qsz, isDir: false,
                        modified: nil, created: nil, sign: qsg, fileType: 2
                    ))
                }
            }
            if !queueItems.contains(where: { $0.path == target.path }) {
                queueItems.insert(target, at: 0)
            }
            MediaTheaterWindowController.shared.open(
                coordinator: coordinator,
                items: queueItems,
                initialItem: target,
                allDirectoryItems: queueItems
            )
        } else if msgType == "scraper_saved", let cfg = payload["config"] as? [String: Any] {
            if let k = cfg["tmdb_api_key"] as? String { store.scraperConfig.tmdbApiKey = k }
            if let b = cfg["tmdb_api_base"] as? String, !b.isEmpty { store.scraperConfig.tmdbApiBase = b }
            if let ib = cfg["tmdb_image_base"] as? String, !ib.isEmpty { store.scraperConfig.tmdbImageBase = ib }
            if let bg = cfg["bangumi_api_base"] as? String, !bg.isEmpty { store.scraperConfig.bangumiApiBase = bg }
            if let wb = cfg["default_writeback"] as? Bool { store.scraperConfig.defaultWriteback = wb }
            store.save()
        }
    }
}

private struct MacCinemaHubWebView: NSViewRepresentable {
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

    func makeNSView(context: Context) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        cfg.userContentController.add(context.coordinator, name: "cinemaBridge")
        let wv = WKWebView(frame: .zero, configuration: cfg)
        wv.setValue(false, forKey: "drawsBackground")
        context.coordinator.loadedURL = address
        wv.load(URLRequest(url: address))
        return wv
    }

    func updateNSView(_ nsView: WKWebView, context: Context) {
        context.coordinator.onMessage = onMessage
        if context.coordinator.loadedURL != address {
            context.coordinator.loadedURL = address
            nsView.load(URLRequest(url: address))
        } else if context.coordinator.lastRefreshNonce != refreshNonce {
            context.coordinator.lastRefreshNonce = refreshNonce
            nsView.evaluateJavaScript("window.__glassCinemaRefresh && window.__glassCinemaRefresh()", completionHandler: nil)
        }
    }

    static func dismantleNSView(_ nsView: WKWebView, coordinator: Coordinator) {
        nsView.configuration.userContentController.removeScriptMessageHandler(forName: "cinemaBridge")
    }
}

// MARK: - 2. macOS Music Center (Explicit Directory Scopes + Apple Music Luminous Lyrics + LRCLIB)

struct MacMusicCenterView: View {
    @Bindable var coordinator: AppCoordinator
    private let store = MacCentersStore.shared
    private let audio = AudioPlaybackController.shared
    @State private var songs: [RemoteFileItem] = []
    @State private var tab = 1
    @State private var search = ""
    @State private var showAllIndexed = false
    @State private var showAddScope = false
    @State private var newMusicPath = "/Music"
    @State private var isIndexing = false
    private let audioExts: Set<String> = ["mp3", "flac", "wav", "aac", "m4a", "ogg", "opus", "alac"]

    private var siteIDStr: String { coordinator.selectedSite?.id.uuidString ?? "" }
    private var musicScopes: [MacLibraryScope] {
        store.scopes.filter { $0.siteID == siteIDStr && $0.kind == "music" }
    }

    private var filtered: [RemoteFileItem] {
        search.isEmpty ? songs : songs.filter { $0.name.localizedCaseInsensitiveContains(search) }
    }

    private var groupedAlbums: [(String, [RemoteFileItem])] {
        Dictionary(grouping: filtered) { item in
            let folder = ((item.path as NSString).deletingLastPathComponent as NSString).lastPathComponent
            return folder.isEmpty || folder == "/" ? "未分类专辑" : folder
        }.sorted { $0.value.count > $1.value.count }
    }

    private var groupedArtists: [(String, [RemoteFileItem])] {
        Dictionary(grouping: filtered) { item in
            let stem = (item.name as NSString).deletingPathExtension
            if let r = stem.range(of: " - ") {
                let a = String(stem[..<r.lowerBound]).trimmingCharacters(in: .whitespaces)
                if !a.isEmpty { return a }
            }
            return "未知歌手"
        }.sorted { $0.value.count > $1.value.count }
    }

    var body: some View {
        VStack(spacing: 12) {
            headerBar
            if !musicScopes.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(musicScopes) { sc in
                            HStack(spacing: 5) {
                                Image(systemName: "folder.fill").font(.caption2).foregroundStyle(Color.accentColor)
                                Text(sc.rootPath).font(.caption).lineLimit(1)
                                Button {
                                    store.scopes.removeAll { $0.id == sc.id }
                                    store.save()
                                    store.syncScopeToEngine(sc, deleted: true)
                                    Task { await loadSongs() }
                                } label: {
                                    Image(systemName: "xmark.circle.fill").font(.caption2).foregroundStyle(.secondary)
                                }.buttonStyle(.plain)
                            }
                            .padding(.horizontal, 10).padding(.vertical, 4)
                            .background(.ultraThinMaterial, in: Capsule())
                        }
                    }
                }
            }
            if tab == 0 {
                immersiveStage
            } else if musicScopes.isEmpty && !showAllIndexed {
                VStack(spacing: 12) {
                    Image(systemName: "music.note.list").font(.system(size: 40)).foregroundStyle(.secondary)
                    Text("尚未添加音乐目录").font(.headline)
                    Text("为避免打开时全盘扫描导致卡顿，请先添加音乐目录（如 /Music），或手动开启右上角「全盘索引」。")
                        .font(.caption).foregroundStyle(.secondary)
                    HStack(spacing: 10) {
                        Button("+ 添加音乐目录") { showAddScope = true }.buttonStyle(.borderedProminent)
                        Button("临时显示全盘已索引音乐") { showAllIndexed = true; Task { await loadSongs() } }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(36)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            } else if tab == 2 {
                albumsGridView
            } else if tab == 3 {
                artistsListView
            } else {
                songsListView
            }
        }
        .padding(20)
        .padding(.bottom, 86)
        .task {
            await loadSongs()
        }
        .sheet(isPresented: $showAddScope) {
            VStack(spacing: 14) {
                Text("添加音乐目录").font(.headline)
                Text("仅索引并展示所选目录，不会全盘扫描其他网盘内容。").font(.caption).foregroundStyle(.secondary)
                TextField("云盘目录路径（如 /Music 或 /无损音乐）", text: $newMusicPath).textFieldStyle(.roundedBorder)
                HStack {
                    Spacer()
                    Button("取消") { showAddScope = false }
                    Button("添加并索引") {
                        let clean = newMusicPath.trimmingCharacters(in: .whitespacesAndNewlines)
                        let path = clean.isEmpty ? "/" : (clean.hasPrefix("/") ? clean : "/" + clean)
                        let sc = MacLibraryScope(siteID: siteIDStr, rootPath: path, kind: "music", writebackNfo: false)
                        store.scopes.append(sc); store.save(); store.syncScopeToEngine(sc); showAddScope = false
                        Task {
                            isIndexing = true
                            if let site = coordinator.selectedSite, let client = coordinator.client(for: site.id), let db = coordinator.database {
                                await store.ensureScopeIndexed(siteID: site.id, client: client, db: db, rootPath: path)
                            }
                            isIndexing = false
                            await loadSongs()
                        }
                    }.buttonStyle(.borderedProminent)
                }
            }.padding(20).frame(width: 440)
        }
    }

    @ViewBuilder
    private var headerBar: some View {
        HStack {
            Image(systemName: "music.note.list")
                .font(.title2)
                .foregroundStyle(Color.accentColor)
            Text("音乐中心")
                .font(.title2.weight(.bold))
            Text("\(songs.count) 首歌曲")
                .font(.caption)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .liquidGlassCapsule(interactive: false)
            if isIndexing { ProgressView().controlSize(.small) }
            Spacer()
            Toggle("全盘索引", isOn: $showAllIndexed)
                .toggleStyle(.switch)
                .controlSize(.small)
                .onChange(of: showAllIndexed) { _, _ in Task { await loadSongs() } }
            Button("+ 添加目录") { showAddScope = true }.buttonStyle(.borderedProminent)
            Toggle("自动歌词", isOn: Binding(
                get: { audio.lrclibAutoFetchEnabled },
                set: { audio.lrclibAutoFetchEnabled = $0 }
            ))
            .toggleStyle(.switch)
            .controlSize(.small)
            Picker("", selection: $tab) {
                Text("✨ 歌词").tag(0)
                Text("全部").tag(1)
                Text("💿 专辑").tag(2)
                Text("🎤 歌手").tag(3)
            }
            .pickerStyle(.segmented)
            .frame(width: 280)
            TextField("搜索歌曲…", text: $search)
                .textFieldStyle(.roundedBorder)
                .frame(width: 150)
        }
    }

    @ViewBuilder
    private var albumsGridView: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 164, maximum: 204), spacing: 14)], spacing: 14) {
                ForEach(groupedAlbums, id: \.0) { albumName, tracks in
                    Button {
                        if let first = tracks.first {
                            audio.playFromFolder(coordinator: coordinator, items: tracks, startItem: first)
                            tab = 0
                        }
                    } label: {
                        VStack(alignment: .leading, spacing: 8) {
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .fill(LinearGradient(colors: [.indigo.opacity(0.65), .purple.opacity(0.55)], startPoint: .topLeading, endPoint: .bottomTrailing))
                                .aspectRatio(1, contentMode: .fit)
                                .overlay(Image(systemName: "opticaldisc.fill").font(.system(size: 42)).foregroundStyle(.white.opacity(0.85)))
                            Text(albumName).font(.callout.weight(.semibold)).lineLimit(1)
                            Text("\(tracks.count) 首歌曲").font(.caption2).foregroundStyle(.secondary)
                        }
                        .padding(10)
                        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    }.buttonStyle(.plain)
                }
            }
        }
    }

    @ViewBuilder
    private var artistsListView: some View {
        List(groupedArtists, id: \.0) { artistName, tracks in
            HStack {
                Image(systemName: "person.crop.circle.fill").font(.title3).foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 2) {
                    Text(artistName).font(.callout.weight(.semibold))
                    Text("\(tracks.count) 首歌曲 · 点击立即连播").font(.caption2).foregroundStyle(.secondary)
                }
                Spacer()
                Image(systemName: "play.fill").foregroundStyle(.secondary)
            }
            .contentShape(Rectangle())
            .onTapGesture {
                if let first = tracks.first {
                    audio.playFromFolder(coordinator: coordinator, items: tracks, startItem: first)
                    tab = 0
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    @ViewBuilder
    private var immersiveStage: some View {
        let seed = audio.currentEntry?.title ?? "OpenList"
        let palettes: [[Color]] = [
            [Color(red: 0.12, green: 0.21, blue: 0.38), Color(red: 0.30, green: 0.16, blue: 0.42), Color(red: 0.06, green: 0.08, blue: 0.13)],
            [Color(red: 0.30, green: 0.12, blue: 0.28), Color(red: 0.50, green: 0.20, blue: 0.38), Color(red: 0.08, green: 0.06, blue: 0.10)],
            [Color(red: 0.10, green: 0.28, blue: 0.24), Color(red: 0.16, green: 0.42, blue: 0.38), Color(red: 0.05, green: 0.09, blue: 0.10)]
        ]
        let pal = palettes[abs(seed.hashValue) % palettes.count]

        ZStack {
            LinearGradient(colors: pal, startPoint: .topLeading, endPoint: .bottomTrailing)
            RadialGradient(colors: [pal[1].opacity(0.65), .clear], center: .topTrailing, startRadius: 30, endRadius: 480)
            RadialGradient(colors: [pal[0].opacity(0.55), .clear], center: .bottomLeading, startRadius: 20, endRadius: 420)
            Color.black.opacity(0.24)

            HStack(spacing: 36) {
                VStack(spacing: 16) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 24, style: .continuous)
                            .fill(LinearGradient(colors: Array(pal.prefix(2)), startPoint: .topLeading, endPoint: .bottomTrailing))
                            .frame(width: 268, height: 268)
                            .shadow(color: .black.opacity(0.45), radius: 26, x: 0, y: 14)
                        Image(systemName: "opticaldisc.fill")
                            .font(.system(size: 86))
                            .foregroundStyle(.white.opacity(0.86))
                    }
                    .scaleEffect(audio.isPlaying ? 1.0 : 0.90)
                    .animation(.spring(response: 0.42, dampingFraction: 0.72), value: audio.isPlaying)

                    VStack(spacing: 4) {
                        Text(audio.currentEntry?.title ?? "从「全部」点选一首歌开始播放")
                            .font(.title2.weight(.bold))
                            .foregroundStyle(.white)
                            .multilineTextAlignment(.center)
                            .lineLimit(2)
                        Text(audio.lyricSourceLabel.isEmpty ? "支持同目录 .lrc + LRCLIB / 网易云双语同步" : audio.lyricSourceLabel)
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.68))
                    }

                    // Live Progress Scrubber
                    VStack(spacing: 4) {
                        Slider(
                            value: Binding(get: { audio.currentTime }, set: { audio.seek(to: $0) }),
                            in: 0...max(audio.duration, 1)
                        )
                        .tint(.white)
                        HStack {
                            Text(macClock(audio.currentTime))
                            Spacer()
                            Text(macClock(audio.duration))
                        }
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.white.opacity(0.68))
                    }

                    // Full 5-Button Apple Music / OuterTune Transport Row
                    HStack(spacing: 18) {
                        Button { audio.toggleShuffle() } label: {
                            Image(systemName: "shuffle")
                                .font(.body)
                                .foregroundStyle(audio.isShuffle ? Color(red: 0.48, green: 0.75, blue: 1.0) : .white.opacity(0.65))
                        }
                        Button { audio.previous() } label: {
                            Image(systemName: "backward.fill").font(.title3).foregroundStyle(.white)
                        }
                        Button { audio.togglePlayPause() } label: {
                            ZStack {
                                RoundedRectangle(cornerRadius: audio.isPlaying ? 18 : 28, style: .continuous)
                                    .fill(.white)
                                    .frame(width: 56, height: 56)
                                Image(systemName: audio.isPlaying ? "pause.fill" : "play.fill")
                                    .font(.title2.weight(.bold))
                                    .foregroundStyle(Color.black.opacity(0.9))
                            }
                            .animation(.easeInOut(duration: 0.2), value: audio.isPlaying)
                        }
                        Button { audio.next(userInitiated: true) } label: {
                            Image(systemName: "forward.fill").font(.title3).foregroundStyle(.white)
                        }
                        Button { audio.cycleRepeat() } label: {
                            Image(systemName: audio.repeatMode == .one ? "repeat.1" : "repeat")
                                .font(.body)
                                .foregroundStyle(audio.repeatMode == .off ? .white.opacity(0.65) : Color(red: 0.48, green: 0.75, blue: 1.0))
                        }
                    }
                    .buttonStyle(.plain)
                }
                .frame(width: 316)

                lyricsScrollView
            }
            .padding(28)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 24, style: .continuous).strokeBorder(.white.opacity(0.14), lineWidth: 1))
    }

    private func macClock(_ secs: Double) -> String {
        guard secs.isFinite && secs >= 0 else { return "0:00" }
        let s = Int(secs)
        return String(format: "%d:%02d", s / 60, s % 60)
    }

    @ViewBuilder
    private var lyricsScrollView: some View {
        ScrollViewReader { proxy in
            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 20) {
                    Spacer().frame(height: 80)
                    if audio.lyrics.isEmpty {
                        Text("暂无同步歌词（播放歌曲后自动读取同目录 .lrc 或请求 LRCLIB）")
                            .font(.title3)
                            .foregroundStyle(.white.opacity(0.55))
                            .padding(.top, 40)
                    } else {
                        ForEach(Array(audio.lyrics.enumerated()), id: \.offset) { idx, line in
                            lyricRowButton(index: idx, line: line)
                                .id(idx)
                        }
                    }
                    Spacer().frame(height: 120)
                }
                .padding(.horizontal, 16)
            }
            .onChange(of: audio.activeLyricIndex) { _, newIdx in
                if newIdx >= 0 && newIdx < audio.lyrics.count {
                    withAnimation(.easeInOut(duration: 0.34)) {
                        proxy.scrollTo(newIdx, anchor: .center)
                    }
                }
            }
        }
    }

    private func lyricRowButton(index idx: Int, line: SharedCoreBridge.LyricLine) -> some View {
        let isActive = idx == audio.activeLyricIndex
        return Button {
            audio.seek(to: Double(line.timeMs) / 1000.0)
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                Text(line.text)
                    .font(.system(size: isActive ? 28 : 21, weight: isActive ? .bold : .medium, design: .rounded))
                    .foregroundStyle(.white.opacity(isActive ? 1.0 : 0.38))
                if let tr = line.translation, !tr.isEmpty {
                    Text(tr)
                        .font(.system(size: isActive ? 17 : 14, weight: .regular))
                        .foregroundStyle(Color(red: 0.76, green: 0.88, blue: 1.0).opacity(isActive ? 0.92 : 0.34))
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .scaleEffect(isActive ? 1.02 : 0.98, anchor: .leading)
            .animation(.easeOut(duration: 0.25), value: isActive)
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private var songsListView: some View {
        List(filtered) { item in
            HStack {
                Image(systemName: "music.note")
                    .foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 2) {
                    Text((item.name as NSString).deletingPathExtension)
                        .font(.callout.weight(.medium))
                    Text((item.path as NSString).deletingLastPathComponent)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Text(Formatters.byteCount(item.size))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .contentShape(Rectangle())
            .onTapGesture {
                audio.playFromFolder(coordinator: coordinator, items: filtered, startItem: item)
                tab = 0
            }
        }
        .scrollContentBackground(.hidden)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    private func loadSongs() async {
        guard let site = coordinator.selectedSite, let db = coordinator.database else { return }
        let scopes = musicScopes
        if scopes.isEmpty && !showAllIndexed {
            songs = []
            return
        }
        let roots = showAllIndexed ? ["/"] : scopes.map(\.rootPath)
        var collected: [RemoteFileItem] = []
        var seen = Set<String>()
        for root in roots {
            if let hits = try? await db.queryIndexedFilesByExtensions(siteID: site.id, parentPath: root, extensions: audioExts) {
                for h in hits where seen.insert(h.path).inserted { collected.append(h) }
            }
        }
        songs = collected.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        if !audio.hasActiveTrack && !songs.isEmpty && tab == 0 { tab = 1 }
    }
}

// MARK: - 3. macOS Books & Comics Center (Unified Readest/Legado WKURLSchemeHandler + Local Disk Cache + Native PDFKit!)

/// Official Apple WKURLSchemeHandler serving BookReader assets & local disk-cached book files over `glass-reader://app/...`.
/// Eliminates the private `allowFileAccessFromFileURLs` KVC call that threw NSUnknownKeyException on macOS!
private final class GlassMacBookSchemeHandler: NSObject, WKURLSchemeHandler {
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

private struct MacFoliateBookWebView: NSViewRepresentable {
    let readerDir: URL
    let bookLocalURL: URL
    let fileName: String
    let savedCfi: String
    let onProgress: (String, Double, String) -> Void
    let onClose: () -> Void

    final class Coordinator: NSObject, WKScriptMessageHandler {
        let onProgress: (String, Double, String) -> Void
        let onClose: () -> Void
        var schemeHandler: GlassMacBookSchemeHandler?
        init(onProgress: @escaping (String, Double, String) -> Void, onClose: @escaping () -> Void) {
            self.onProgress = onProgress
            self.onClose = onClose
        }
        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            guard let text = message.body as? String,
                  let data = text.data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
            let msgType = json["type"] as? String ?? "progress"
            if msgType == "close" {
                DispatchQueue.main.async { self.onClose() }
                return
            }
            guard msgType == "progress" else { return }
            let cfi = json["cfi"] as? String ?? ""
            let frac = json["fraction"] as? Double ?? 0
            let label = json["label"] as? String ?? ""
            onProgress(cfi, frac, label)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(onProgress: onProgress, onClose: onClose) }

    func makeNSView(context: Context) -> WKWebView {
        let ext = (fileName as NSString).pathExtension.lowercased()
        let mime: String = {
            switch ext {
            case "epub": return "application/epub+zip"
            case "txt", "md", "markdown": return "text/plain; charset=utf-8"
            case "cbz": return "application/vnd.comicbook+zip"
            default: return "application/octet-stream"
            }
        }()
        let handler = GlassMacBookSchemeHandler(readerDir: readerDir, bookFileURL: bookLocalURL, bookMime: mime)
        context.coordinator.schemeHandler = handler

        let cfg = WKWebViewConfiguration()
        cfg.userContentController.add(context.coordinator, name: "bookBridge")
        cfg.setURLSchemeHandler(handler, forURLScheme: "glass-reader")
        let wv = WKWebView(frame: .zero, configuration: cfg)

        var comps = URLComponents(string: "glass-reader://app/glass-reader.html")
        comps?.queryItems = [
            URLQueryItem(name: "url", value: "glass-reader://app/book"),
            URLQueryItem(name: "name", value: fileName),
            URLQueryItem(name: "cfi", value: savedCfi),
            URLQueryItem(name: "showBack", value: "1")
        ]
        if let finalURL = comps?.url {
            wv.load(URLRequest(url: finalURL))
        }
        return wv
    }

    func updateNSView(_ nsView: WKWebView, context: Context) {}
}

private struct NativeMacPDFView: NSViewRepresentable {
    let data: Data
    func makeNSView(context: Context) -> PDFView {
        let view = PDFView()
        view.autoScales = true
        view.displayMode = .singlePageContinuous
        view.document = PDFDocument(data: data)
        return view
    }
    func updateNSView(_ nsView: PDFView, context: Context) {}
}

struct MacBooksCenterView: View {
    @State private var showSources = false
    @Bindable var coordinator: AppCoordinator
    private let store = MacCentersStore.shared
    @State private var books: [RemoteFileItem] = []
    @State private var search = ""
    @State private var showAllIndexed = false
    @State private var showAddScope = false
    @State private var newBookPath = "/Books"
    @State private var isIndexing = false
    @State private var isLoadingBook = false
    @State private var loadingStatus = ""
    private let bookExts: Set<String> = ["epub", "mobi", "azw3", "fb2", "pdf", "txt", "md", "markdown", "cbz", "cbr"]

    private var siteIDStr: String { coordinator.selectedSite?.id.uuidString ?? "" }
    private var bookScopes: [MacLibraryScope] {
        store.scopes.filter { $0.siteID == siteIDStr && $0.kind == "books" }
    }

    private var filtered: [RemoteFileItem] {
        search.isEmpty ? books : books.filter { $0.name.localizedCaseInsensitiveContains(search) }
    }

    private var bundledReaderDir: URL? {
        if let res = Bundle.main.resourceURL?.appendingPathComponent("BookReader"),
           FileManager.default.fileExists(atPath: res.appendingPathComponent("glass-reader.html").path) {
            return res
        }
        return nil
    }

    var body: some View {
        shelfScrollView
        .task {
            await loadBooks()
        }
        .sheet(isPresented: $showAddScope) {
            VStack(spacing: 14) {
                Text("添加图书目录").font(.headline)
                Text("仅索引并展示所选书库目录，不会扫描整个网盘。").font(.caption).foregroundStyle(.secondary)
                TextField("云盘图书目录（如 /Books 或 /电子书）", text: $newBookPath).textFieldStyle(.roundedBorder)
                HStack {
                    Spacer()
                    Button("取消") { showAddScope = false }
                    Button("添加并索引") {
                        let clean = newBookPath.trimmingCharacters(in: .whitespacesAndNewlines)
                        let path = clean.isEmpty ? "/" : (clean.hasPrefix("/") ? clean : "/" + clean)
                        let sc = MacLibraryScope(siteID: siteIDStr, rootPath: path, kind: "books", writebackNfo: false)
                        store.scopes.append(sc); store.save(); store.syncScopeToEngine(sc); showAddScope = false
                        Task {
                            isIndexing = true
                            if let site = coordinator.selectedSite, let client = coordinator.client(for: site.id), let db = coordinator.database {
                                await store.ensureScopeIndexed(siteID: site.id, client: client, db: db, rootPath: path)
                            }
                            isIndexing = false
                            await loadBooks()
                        }
                    }.buttonStyle(.borderedProminent)
                }
            }.padding(20).frame(width: 440)
        }
    }

    @ViewBuilder
    private var shelfScrollView: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Image(systemName: "books.vertical.fill").font(.title2).foregroundStyle(Color.accentColor)
                    Text("图书与漫画中心").font(.title2.weight(.bold))
                    Text("\(filtered.count) 本").font(.caption).padding(.horizontal, 10).padding(.vertical, 4).liquidGlassCapsule(interactive: false)
                    if isLoadingBook || isIndexing {
                        ProgressView().controlSize(.small)
                        if !loadingStatus.isEmpty { Text(loadingStatus).font(.caption).foregroundStyle(.secondary) }
                    }
                    Spacer()
                    Toggle("全盘索引", isOn: $showAllIndexed)
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .onChange(of: showAllIndexed) { _, _ in Task { await loadBooks() } }
                    Button("+ 添加书库目录") { showAddScope = true }.buttonStyle(.borderedProminent)
                    Button("在线书源") { showSources = true }
                        .sheet(isPresented: $showSources) {
                            VStack {
                                HStack { Spacer(); Button("完成") { showSources = false } }.padding()
                                SourceLibraryView()
                            }.frame(minWidth: 660, minHeight: 520)
                        }
                    TextField("搜索书名…", text: $search).textFieldStyle(.roundedBorder).frame(width: 180)
                }
                Text("统一 Readest / Legado 跨端阅读引擎（覆盖/平移/仿真卷曲动画 + 本地磁盘秒开缓存）· 原生 PDFKit · 默认不扫全盘")
                    .font(.caption).foregroundStyle(.secondary)

                if !bookScopes.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(bookScopes) { sc in
                                HStack(spacing: 5) {
                                    Image(systemName: "folder.fill").font(.caption2).foregroundStyle(Color.accentColor)
                                    Text(sc.rootPath).font(.caption).lineLimit(1)
                                    Button {
                                        store.scopes.removeAll { $0.id == sc.id }
                                        store.save()
                                        store.syncScopeToEngine(sc, deleted: true)
                                        Task { await loadBooks() }
                                    } label: {
                                        Image(systemName: "xmark.circle.fill").font(.caption2).foregroundStyle(.secondary)
                                    }.buttonStyle(.plain)
                                }
                                .padding(.horizontal, 10).padding(.vertical, 4)
                                .background(.ultraThinMaterial, in: Capsule())
                            }
                        }
                    }
                }

                if bookScopes.isEmpty && !showAllIndexed {
                    VStack(spacing: 12) {
                        Image(systemName: "books.vertical").font(.system(size: 40)).foregroundStyle(.secondary)
                        Text("尚未添加图书目录").font(.headline)
                        Text("已停止默认扫描全盘，避免打开时卡顿。请先添加你的电子书 / PDF 目录，或开启右上角「全盘索引」。")
                            .font(.caption).foregroundStyle(.secondary)
                        HStack(spacing: 10) {
                            Button("+ 添加图书目录") { showAddScope = true }.buttonStyle(.borderedProminent)
                            Button("临时显示全盘已索引图书") { showAllIndexed = true; Task { await loadBooks() } }
                        }
                    }
                    .frame(maxWidth: .infinity).padding(40)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                } else {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 156, maximum: 190), spacing: 14)], spacing: 14) {
                        ForEach(filtered) { item in
                            bookCard(item)
                        }
                    }
                }
            }.padding(20).padding(.bottom, 86)
        }
    }

    private func bookCard(_ item: RemoteFileItem) -> some View {
        let ext = (item.name as NSString).pathExtension.uppercased()
        let pct = Int((store.bookProgress[item.path] ?? 0) * 100)
        return Button { openBook(item) } label: {
            VStack(alignment: .leading, spacing: 8) {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(LinearGradient(colors: ext == "PDF" ? [Color.red.opacity(0.65), Color.purple.opacity(0.55)] : [Color.accentColor.opacity(0.65), Color.indigo.opacity(0.55)], startPoint: .topLeading, endPoint: .bottomTrailing))
                    .frame(height: 180)
                    .overlay(VStack(alignment: .leading, spacing: 6) {
                        Text(ext).font(.caption2.weight(.bold)).padding(.horizontal, 7).padding(.vertical, 2).background(.black.opacity(0.35), in: Capsule()).foregroundStyle(.white)
                        Spacer()
                        Text((item.name as NSString).deletingPathExtension).font(.callout.weight(.bold)).foregroundStyle(.white).lineLimit(3)
                    }.padding(12), alignment: .leading)
                Text((item.name as NSString).deletingPathExtension).font(.caption.weight(.semibold)).lineLimit(1)
                Text(pct > 0 ? "已读 \(pct)% · \(Formatters.byteCount(item.size))" : Formatters.byteCount(item.size)).font(.caption2).foregroundStyle(.secondary)
            }
            .padding(8)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        }.buttonStyle(.plain)
    }

    private func loadBooks() async {
        guard let site = coordinator.selectedSite, let db = coordinator.database else { return }
        let scopes = bookScopes
        if scopes.isEmpty && !showAllIndexed {
            books = []
            return
        }
        let roots = showAllIndexed ? ["/"] : scopes.map(\.rootPath)
        var collected: [RemoteFileItem] = []
        var seen = Set<String>()
        for root in roots {
            if let hits = try? await db.queryIndexedFilesByExtensions(siteID: site.id, parentPath: root, extensions: bookExts) {
                for h in hits where seen.insert(h.path).inserted { collected.append(h) }
            }
        }
        books = collected.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private func localBookCacheFile(siteID: String, item: RemoteFileItem) -> URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = base.appendingPathComponent("OpenListDrive/BooksCache", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let hash = SHA256.hash(data: Data("\(siteID)|\(item.path)|\(item.size)".utf8))
            .map { String(format: "%02x", $0) }.joined().prefix(24)
        let ext = (item.name as NSString).pathExtension.lowercased()
        return dir.appendingPathComponent("\(hash).\(ext.isEmpty ? "bin" : ext)")
    }

    private func openBook(_ item: RemoteFileItem) {
        guard let site = coordinator.selectedSite, let client = coordinator.client(for: site.id) else { return }
        let ext = (item.name as NSString).pathExtension.lowercased()
        let title = (item.name as NSString).deletingPathExtension
        isLoadingBook = true
        loadingStatus = "正在打开「\(title)」…"
        Task {
            defer {
                isLoadingBook = false
                loadingStatus = ""
            }
            let cachedURL = localBookCacheFile(siteID: site.id.uuidString, item: item)
            let existingSize = (try? FileManager.default.attributesOfItem(atPath: cachedURL.path)[.size] as? Int64) ?? 0
            if !(FileManager.default.fileExists(atPath: cachedURL.path) && existingSize > 0 && (item.size <= 0 || existingSize == item.size)) {
                loadingStatus = "正在缓存「\(title)」…"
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

            if ext == "pdf" {
                if let data = try? Data(contentsOf: cachedURL), !data.isEmpty {
                    store.activeBookTitle = title
                    store.activeBookLocalURL = nil
                    store.activeBookItem = item
                    store.activeBookPdfData = data
                }
            } else if bundledReaderDir != nil {
                store.activeBookTitle = title
                store.activeBookPdfData = nil
                store.activeBookItem = item
                store.activeBookLocalURL = cachedURL
            } else {
                NSWorkspace.shared.open(cachedURL)
            }
        }
    }
}

/// Full-window edge-to-edge immersive reader overlay mounted above NavigationSplitView in MainWindowView.
/// ZERO persistent OpenList top exit bar: click center of any EPUB/TXT/MOBI page to toggle the reader's auto-hiding "← 返回书架" bar!
struct MacGlobalImmersiveBookReaderOverlay: View {
    private let store = MacCentersStore.shared

    private var bundledReaderDir: URL? {
        if let res = Bundle.main.resourceURL?.appendingPathComponent("BookReader"),
           FileManager.default.fileExists(atPath: res.appendingPathComponent("glass-reader.html").path) {
            return res
        }
        return nil
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            if let localURL = store.activeBookLocalURL, let item = store.activeBookItem, let readerDir = bundledReaderDir {
                MacFoliateBookWebView(
                    readerDir: readerDir,
                    bookLocalURL: localURL,
                    fileName: item.name,
                    savedCfi: store.bookCfi[item.path] ?? "",
                    onProgress: { cfi, frac, _ in
                        Task { @MainActor in
                            store.bookProgress[item.path] = frac
                            if !cfi.isEmpty { store.bookCfi[item.path] = cfi }
                            store.save()
                        }
                    },
                    onClose: { store.closeActiveBook() }
                )
                .id(item.path)
                .ignoresSafeArea(.all)
            } else if let data = store.activeBookPdfData {
                NativeMacPDFView(data: data)
                    .ignoresSafeArea(.all)
                Button {
                    store.closeActiveBook()
                } label: {
                    Label("返回书架", systemImage: "chevron.left")
                        .font(.callout.weight(.semibold))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(.ultraThinMaterial, in: Capsule())
                }
                .buttonStyle(.plain)
                .padding(.top, 14)
                .padding(.leading, 16)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .windowBackgroundColor))
        .background(MacImmersiveWindowBridge())
        .onKeyPress(.escape) {
            store.closeActiveBook()
            return .handled
        }
    }
}

/// AppKit window bridge that hides macOS NSToolbar / titlebar / traffic-light buttons and enters native full-screen
/// while reading a book, restoring exact previous window chrome & full-screen state when exiting.
private struct MacImmersiveWindowBridge: NSViewRepresentable {
    @MainActor
    final class Coordinator {
        weak var window: NSWindow?
        var prevToolbarVisible = true
        var prevTitleVisibility: NSWindow.TitleVisibility = .visible
        var prevTitlebarTransparent = false
        var enteredFullScreen = false
        var applied = false

        func apply(to win: NSWindow) {
            guard !applied else { return }
            applied = true
            window = win
            prevToolbarVisible = win.toolbar?.isVisible ?? true
            prevTitleVisibility = win.titleVisibility
            prevTitlebarTransparent = win.titlebarAppearsTransparent

            win.toolbar?.isVisible = false
            win.titleVisibility = .hidden
            win.titlebarAppearsTransparent = true
            for btn: NSWindow.ButtonType in [.closeButton, .miniaturizeButton, .zoomButton] {
                win.standardWindowButton(btn)?.isHidden = true
            }
            if !win.styleMask.contains(.fullScreen) {
                enteredFullScreen = true
                win.toggleFullScreen(nil)
            }
        }

        func restore() {
            guard applied, let win = window else { return }
            applied = false
            win.toolbar?.isVisible = prevToolbarVisible
            win.titleVisibility = prevTitleVisibility
            win.titlebarAppearsTransparent = prevTitlebarTransparent
            for btn: NSWindow.ButtonType in [.closeButton, .miniaturizeButton, .zoomButton] {
                win.standardWindowButton(btn)?.isHidden = false
            }
            if enteredFullScreen && win.styleMask.contains(.fullScreen) {
                win.toggleFullScreen(nil)
            }
            enteredFullScreen = false
            window = nil
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView {
        let v = NSView(frame: .zero)
        let coord = context.coordinator
        Task { @MainActor in
            if let win = v.window ?? NSApp.keyWindow ?? NSApp.mainWindow {
                coord.apply(to: win)
            }
        }
        return v
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        if !context.coordinator.applied, let win = nsView.window ?? NSApp.keyWindow ?? NSApp.mainWindow {
            context.coordinator.apply(to: win)
        }
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        coordinator.restore()
    }
}

private struct SourceLibraryView: View {
    @State private var address: URL?
    @State private var failed = false
    var body: some View {
        Group {
            if let address { SourceLibraryBrowser(address: address) }
            else if failed { Text("本机图书引擎尚未启动，请稍后重新打开") }
            else { ProgressView() }
        }
        .task {
            let engine = GlassEngineClient.shared
            let port = await engine.port
            let token = await engine.token
            guard port > 0, !token.isEmpty else { failed = true; return }
            let key = SHA256.hash(data: Data(("glass-books:" + token).utf8)).map { String(format: "%02x", $0) }.joined()
            address = URL(string: "http://127.0.0.1:\(port)/v1/book-ui#\(key)")
        }
    }
}

private struct SourceLibraryBrowser: NSViewRepresentable {
    let address: URL
    func makeNSView(context: Context) -> WKWebView {
        let browser = WKWebView(frame: .zero)
        browser.load(URLRequest(url: address))
        return browser
    }
    func updateNSView(_ browser: WKWebView, context: Context) {}
}
