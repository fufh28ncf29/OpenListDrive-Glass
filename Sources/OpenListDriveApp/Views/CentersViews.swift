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
    var activeBookSiteID: String = ""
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
        } else if msgType == "cloud_files_updated", let dirs = payload["dirs"] as? [String], let site = coordinator.selectedSite {
            for dir in dirs where !dir.isEmpty {
                coordinator.invalidateDirectoryCache(siteID: site.id, path: dir)
            }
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
    @Environment(\.colorScheme) private var colorScheme

    @State private var hubURL: URL?
    @State private var statusMessage = "正在启动 MeloX 统一音乐引擎…"
    @State private var bootFailed = false
    @State private var playbackStateJSON = ""

    var body: some View {
        ZStack {
            Color(nsColor: colorScheme == .light
                ? NSColor(red: 0.961, green: 0.961, blue: 0.969, alpha: 1)
                : NSColor(red: 0.020, green: 0.020, blue: 0.027, alpha: 1))
                .ignoresSafeArea()

            if let hubURL {
                MacMusicHubWebView(
                    address: hubURL,
                    theme: colorScheme == .light ? "light" : "dark",
                    playbackStateJSON: playbackStateJSON,
                    onMessage: { payload in handleMusicBridgeMessage(payload) }
                )
            } else {
                VStack(spacing: 14) {
                    if !bootFailed {
                        ProgressView()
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
                            Task { await bootstrapAndLoad() }
                        }
                        .buttonStyle(.borderedProminent)
                    }
                }
                .padding(28)
            }
        }
        .task(id: coordinator.selectedSiteID) {
            await bootstrapAndLoad()
        }
        .task {
            while !Task.isCancelled {
                playbackStateJSON = makePlaybackStateJSON()
                try? await Task.sleep(nanoseconds: audio.isPlaying ? 160_000_000 : 450_000_000)
            }
        }
    }

    private func makePlaybackStateJSON() -> String {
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

    private func bootstrapAndLoad() async {
        bootFailed = false
        hubURL = nil
        statusMessage = "正在启动 MeloX 统一音乐引擎…"

        guard let site = coordinator.selectedSite,
              let client = coordinator.client(for: site.id) else {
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
            statusMessage = "未能启动本机统一引擎（glass-engine），请点击重试"
            return
        }

        let siteIDStr = site.id.uuidString
        let olToken = await client.currentToken() ?? ""
        let musicScopes = store.scopes.filter { $0.siteID == siteIDStr && $0.kind == "music" }

        let scopePayloads: [[String: Any]] = musicScopes.map { sc in
            [
                "scope_id": sc.id,
                "site_id": siteIDStr,
                "root_path": sc.rootPath,
                "kind": "music",
                "label": (sc.rootPath as NSString).lastPathComponent
            ]
        }

        var indexedFiles: [[String: Any]] = []
        if let db = coordinator.database, !musicScopes.isEmpty {
            let exts: Set<String> = ["mp3", "flac", "wav", "aac", "m4a", "ogg", "opus", "wma", "aiff", "alac", "lrc", "ttml", "yrc", "jpg", "jpeg", "png", "webp"]
            var seen = Set<String>()
            for sc in musicScopes {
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

        let body: [String: Any] = [
            "site_id": siteIDStr,
            "openlist_url": client.baseURL.absoluteString,
            "openlist_token": olToken,
            "scopes": scopePayloads,
            "files": indexedFiles
        ]

        if let bootURL = URL(string: "http://127.0.0.1:\(port)/v1/music/bootstrap"),
           let data = try? JSONSerialization.data(withJSONObject: body) {
            var req = URLRequest(url: bootURL)
            req.httpMethod = "POST"
            req.timeoutInterval = 30
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            req.httpBody = data
            _ = try? await URLSession.shared.data(for: req)
        }

        let key = SHA256.hash(data: Data(("glass-music:" + token).utf8))
            .map { String(format: "%02x", $0) }.joined()
        let encodedSite = siteIDStr.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? siteIDStr
        let theme = colorScheme == .light ? "light" : "dark"
        hubURL = URL(string: "http://127.0.0.1:\(port)/v1/music-ui#key=\(key)&site_id=\(encodedSite)&platform=macos&theme=\(theme)")
    }

    private func handleMusicBridgeMessage(_ payload: [String: Any]) {
        guard let msgType = payload["type"] as? String else { return }
        switch msgType {
        case "play_queue":
            let startPath = payload["start_path"] as? String ?? ""
            let wantShuffle = (payload["shuffle"] as? Bool) ?? false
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
            guard let start = items.first(where: { $0.path.caseInsensitiveCompare(startPath) == .orderedSame }) ?? items.first else { return }
            if wantShuffle && !audio.isShuffle { audio.toggleShuffle() }
            audio.playFromFolder(coordinator: coordinator, items: items, startItem: start)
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
            let nm = (payload["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? (rp as NSString).lastPathComponent
            let sg = payload["sign"] as? String ?? ""
            let sz = (payload["size"] as? NSNumber)?.int64Value ?? 0
            let item = RemoteFileItem(name: nm, path: rp, size: sz, isDir: false, modified: nil, created: nil, sign: sg, fileType: 3)
            Task { await coordinator.downloadItemsBatch([item]) }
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

private struct MacMusicHubWebView: NSViewRepresentable {
    let address: URL
    let theme: String
    let playbackStateJSON: String
    let onMessage: @MainActor ([String: Any]) -> Void

    @MainActor
    final class Coordinator: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
        var loadedURL: URL?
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

    func makeNSView(context: Context) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        cfg.userContentController.add(context.coordinator, name: "musicBridge")
        let wv = WKWebView(frame: .zero, configuration: cfg)
        wv.navigationDelegate = context.coordinator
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
            context.coordinator.lastStateJSON = ""
            nsView.load(URLRequest(url: address))
            return
        }
        if context.coordinator.lastTheme != theme {
            context.coordinator.lastTheme = theme
            nsView.evaluateJavaScript("window.__glassMusicSetTheme && window.__glassMusicSetTheme('\(theme)')", completionHandler: nil)
        }
        if !playbackStateJSON.isEmpty && context.coordinator.lastStateJSON != playbackStateJSON {
            context.coordinator.lastStateJSON = playbackStateJSON
            nsView.evaluateJavaScript("window.__glassMusicPlaybackState && window.__glassMusicPlaybackState(\(playbackStateJSON))", completionHandler: nil)
        }
    }

    static func dismantleNSView(_ nsView: WKWebView, coordinator: Coordinator) {
        nsView.configuration.userContentController.removeScriptMessageHandler(forName: "musicBridge")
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
    @Bindable var coordinator: AppCoordinator
    private let store = MacCentersStore.shared
    @Environment(\.colorScheme) private var colorScheme

    @State private var hubURL: URL?
    @State private var statusMessage = "正在启动 Legado 统一图书中心…"
    @State private var bootFailed = false
    @State private var isLoadingBook = false
    @State private var loadingStatus = ""
    @State private var refreshNonce = 0

    private var bundledReaderDir: URL? {
        if let res = Bundle.main.resourceURL?.appendingPathComponent("BookReader"),
           FileManager.default.fileExists(atPath: res.appendingPathComponent("glass-reader.html").path) {
            return res
        }
        return nil
    }

    var body: some View {
        ZStack {
            Color(nsColor: colorScheme == .dark
                ? NSColor(red: 0.047, green: 0.051, blue: 0.063, alpha: 1)
                : NSColor.white)
                .ignoresSafeArea()

            if let hubURL {
                MacBooksHubWebView(
                    address: hubURL,
                    theme: colorScheme == .dark ? "dark" : "light",
                    refreshNonce: refreshNonce,
                    onMessage: { payload in handleBooksBridgeMessage(payload) }
                )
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
                            Task { await bootstrapAndLoad() }
                        }
                        .buttonStyle(.borderedProminent)
                    }
                }
                .padding(28)
            }

            if isLoadingBook {
                VStack(spacing: 10) {
                    ProgressView()
                    Text(loadingStatus.isEmpty ? "正在准备沉浸阅读器…" : loadingStatus)
                        .font(.callout.weight(.semibold))
                }
                .padding(24)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            }
        }
        .task(id: coordinator.selectedSiteID) {
            await bootstrapAndLoad()
        }
        .onChange(of: store.isImmersiveBookOpen) { _, open in
            if !open { refreshNonce += 1 }
        }
    }

    private func bootstrapAndLoad() async {
        bootFailed = false
        hubURL = nil
        statusMessage = "正在启动 Legado 统一图书中心…"

        guard let site = coordinator.selectedSite,
              let client = coordinator.client(for: site.id) else {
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
            statusMessage = "未能启动本机统一引擎（glass-engine），请点击重试"
            return
        }

        let siteIDStr = site.id.uuidString
        let olToken = await client.currentToken() ?? ""
        let bookScopes = store.scopes.filter { $0.siteID == siteIDStr && $0.kind == "books" }

        let scopePayloads: [[String: Any]] = bookScopes.map { sc in
            [
                "scope_id": sc.id,
                "site_id": siteIDStr,
                "root_path": sc.rootPath,
                "kind": "books",
                "label": (sc.rootPath as NSString).lastPathComponent
            ]
        }

        var indexedFiles: [[String: Any]] = []
        if let db = coordinator.database, !bookScopes.isEmpty {
            let exts: Set<String> = ["epub", "mobi", "azw3", "azw", "kf8", "fb2", "pdf", "txt", "md", "markdown", "cbz", "cbr", "jpg", "jpeg", "png", "webp"]
            var seen = Set<String>()
            for sc in bookScopes {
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

        let body: [String: Any] = [
            "site_id": siteIDStr,
            "openlist_url": client.baseURL.absoluteString,
            "openlist_token": olToken,
            "scopes": scopePayloads,
            "files": indexedFiles
        ]

        if let bootURL = URL(string: "http://127.0.0.1:\(port)/v1/books/bootstrap"),
           let data = try? JSONSerialization.data(withJSONObject: body) {
            var req = URLRequest(url: bootURL)
            req.httpMethod = "POST"
            req.timeoutInterval = 30
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            req.httpBody = data
            _ = try? await URLSession.shared.data(for: req)
        }

        let key = SHA256.hash(data: Data(("glass-books:" + token).utf8))
            .map { String(format: "%02x", $0) }.joined()
        let encodedSite = siteIDStr.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? siteIDStr
        let theme = colorScheme == .dark ? "dark" : "light"
        hubURL = URL(string: "http://127.0.0.1:\(port)/v1/books-ui#key=\(key)&site_id=\(encodedSite)&platform=macos&theme=\(theme)")
    }

    private func handleBooksBridgeMessage(_ payload: [String: Any]) {
        guard let msgType = payload["type"] as? String else { return }
        if msgType == "open_cloud_book" {
            guard let rp = payload["remote_path"] as? String, !rp.isEmpty else { return }
            let nm = (payload["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? (rp as NSString).lastPathComponent
            let sg = payload["sign"] as? String ?? ""
            let sz = (payload["size"] as? NSNumber)?.int64Value ?? 0
            if let cfi = payload["cfi"] as? String, !cfi.isEmpty {
                store.bookCfi[rp] = cfi
            }
            let item = RemoteFileItem(name: nm, path: rp, size: sz, isDir: false, modified: nil, created: nil, sign: sg, fileType: 4)
            openBook(item)
        } else if msgType == "scope_deleted", let rp = payload["root_path"] as? String, !rp.isEmpty {
            store.scopes.removeAll { $0.kind == "books" && $0.rootPath.caseInsensitiveCompare(rp) == .orderedSame }
            store.save()
        }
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
                    store.activeBookSiteID = site.id.uuidString
                    store.activeBookTitle = title
                    store.activeBookLocalURL = nil
                    store.activeBookItem = item
                    store.activeBookPdfData = data
                }
            } else if bundledReaderDir != nil {
                store.activeBookSiteID = site.id.uuidString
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

private struct MacBooksHubWebView: NSViewRepresentable {
    let address: URL
    let theme: String
    let refreshNonce: Int
    let onMessage: @MainActor ([String: Any]) -> Void

    @MainActor
    final class Coordinator: NSObject, WKScriptMessageHandler {
        var loadedURL: URL?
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

    func makeNSView(context: Context) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        cfg.userContentController.add(context.coordinator, name: "booksBridge")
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
            nsView.evaluateJavaScript("window.__glassBooksSetTheme && window.__glassBooksSetTheme('\(theme)')", completionHandler: nil)
        }
        if context.coordinator.lastRefreshNonce != refreshNonce {
            context.coordinator.lastRefreshNonce = refreshNonce
            nsView.evaluateJavaScript("window.__glassBooksRefresh && window.__glassBooksRefresh()", completionHandler: nil)
        }
    }

    static func dismantleNSView(_ nsView: WKWebView, coordinator: Coordinator) {
        nsView.configuration.userContentController.removeScriptMessageHandler(forName: "booksBridge")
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
                            let siteID = store.activeBookSiteID.isEmpty ? "local-openlist" : store.activeBookSiteID
                            let pathCopy = item.path
                            Task.detached {
                                let port = await GlassEngineClient.shared.port
                                let token = await GlassEngineClient.shared.token
                                guard port > 0, !token.isEmpty,
                                      let url = URL(string: "http://127.0.0.1:\(port)/v1/books/progress") else { return }
                                var req = URLRequest(url: url)
                                req.httpMethod = "POST"
                                req.timeoutInterval = 5
                                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                                req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
                                let payload: [String: Any] = [
                                    "site_id": siteID,
                                    "remote_path": pathCopy,
                                    "fraction": frac,
                                    "cfi": cfi
                                ]
                                req.httpBody = try? JSONSerialization.data(withJSONObject: payload)
                                _ = try? await URLSession.shared.data(for: req)
                            }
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
