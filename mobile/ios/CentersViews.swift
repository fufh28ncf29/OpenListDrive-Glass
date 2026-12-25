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

// MARK: - 1. iOS / iPhone Duo / iPad mini 8 Cinema Center

struct MobileCinemaCenterView: View {
    let drive: Drive
    @ObservedObject private var store = MobileCentersStore.shared
    @State private var entries: [Entry] = []
    @State private var sidecarPosters: [String: Entry] = [:]
    @State private var filter = "all"
    @State private var showAddScope = false
    @State private var showSettings = false
    @State private var newPath = "/"
    @State private var newKind = "movie"
    @State private var newWriteback = true
    @State private var showRootFallback = false
    @State private var selectedEntry: Entry?
    @State private var playingEntry: Entry?
    @State private var favorites: Set<String> = []
    @State private var renamePlan: [[String: Any]] = []
    @State private var showRenamePreview = false
    @State private var renameStatus: String = ""

    private let videoExts: Set<String> = ["mp4", "mkv", "mov", "avi", "m4v", "webm", "ts"]

    private var activeCinemaScopes: [MobileCenterScope] {
        store.scopes.filter { ["movie", "tv", "anime", "video_personal"].contains($0.kind) }
    }

    private func resolveKind(_ e: Entry) -> String {
        if let k = store.enrichments[e.id]?.kind, !k.isEmpty { return k }
        return activeCinemaScopes.first(where: { e.id.hasPrefix($0.rootPath) })?.kind ?? "video_personal"
    }

    private var filteredEntries: [Entry] {
        entries.filter { e in
            if filter == "favorites" { return favorites.contains(e.id) }
            let kind = resolveKind(e)
            return filter == "all" || kind == filter
        }
    }

    private var portraitEntries: [Entry] {
        filteredEntries.filter { ["movie", "tv", "anime"].contains(resolveKind($0)) }
    }

    private var personalEntries: [Entry] {
        filteredEntries.filter { !["movie", "tv", "anime"].contains(resolveKind($0)) }
    }

    private var heroEntry: Entry? {
        portraitEntries.first(where: { !(store.enrichments[$0.id]?.posterURL.isEmpty ?? true) }) ?? portraitEntries.first ?? filteredEntries.first
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    // Swiftfin-style Hero Spotlight Card for iPhone Duo & iPad mini 8
                    if let hero = heroEntry {
                        let enr = store.enrichments[hero.id]
                        ZStack(alignment: .bottomLeading) {
                            RoundedRectangle(cornerRadius: 20).fill(Color.secondary.opacity(0.22)).frame(height: 196)
                            if let pu = enr?.posterURL, let u = URL(string: pu) {
                                AsyncImage(url: u) { img in img.resizable().scaledToFill() } placeholder: { Color.clear }
                                    .frame(height: 196).clipped().clipShape(RoundedRectangle(cornerRadius: 20))
                            }
                            LinearGradient(colors: [.black.opacity(0.84), .clear], startPoint: .bottom, endPoint: .top)
                                .clipShape(RoundedRectangle(cornerRadius: 20))
                            VStack(alignment: .leading, spacing: 6) {
                                let badges = store.extractMediaBadges(hero.name)
                                if !badges.isEmpty {
                                    HStack(spacing: 5) {
                                        ForEach(Array(badges.prefix(3)), id: \.self) { pill in
                                            Text(pill).font(.caption2.bold()).foregroundStyle(.white)
                                                .padding(.horizontal, 6).padding(.vertical, 2)
                                                .background(Color.white.opacity(0.24), in: Capsule())
                                        }
                                    }
                                }
                                Text(enr?.title ?? store.cleanTitle(hero.name)).font(.title3.bold()).foregroundStyle(.white).lineLimit(1)
                                if let ov = enr?.overview, !ov.isEmpty {
                                    Text(ov).font(.caption).foregroundStyle(.white.opacity(0.85)).lineLimit(2)
                                }
                                HStack(spacing: 10) {
                                    Button { playingEntry = hero } label: { Label("立即播放", systemImage: "play.fill").font(.caption.bold()) }
                                        .buttonStyle(.borderedProminent)
                                    Button { selectedEntry = hero } label: { Label("详情 / 字幕 / 弹幕", systemImage: "list.bullet").font(.caption) }
                                        .buttonStyle(.bordered).tint(.white)
                                }
                            }.padding(14)
                        }
                        .padding(.horizontal)
                    }

                    Picker("分类", selection: $filter) {
                        Text("全部").tag("all"); Text("收藏").tag("favorites"); Text("电影").tag("movie"); Text("剧集").tag("tv"); Text("番剧").tag("anime"); Text("自摄").tag("video_personal")
                    }
                    .pickerStyle(.segmented)
                    .padding(.horizontal)

                    if activeCinemaScopes.isEmpty && !showRootFallback {
                        VStack(spacing: 10) {
                            Image(systemName: "film.stack").font(.largeTitle).foregroundStyle(.secondary)
                            Text("尚未添加媒体目录").font(.headline)
                            Text("默认不扫描根目录，避免打开卡顿。").font(.caption).foregroundStyle(.secondary)
                            HStack(spacing: 10) {
                                Button("+ 添加媒体目录") { showAddScope = true }.buttonStyle(.borderedProminent)
                                Button("临时浏览根目录") { showRootFallback = true; Task { await reload() } }.buttonStyle(.bordered)
                            }
                        }
                        .frame(maxWidth: .infinity).padding(24)
                        .liquidGlassCard(cornerRadius: 18)
                        .padding(.horizontal)
                    }

                    if !renameStatus.isEmpty {
                        Text(renameStatus).font(.caption).foregroundStyle(Color.accentColor).padding(.horizontal)
                    }

                    if !portraitEntries.isEmpty {
                        Text("🎬 影视海报墙（2:3 竖版 · \(portraitEntries.count)）")
                            .font(.subheadline.bold()).padding(.horizontal)
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 112, maximum: 158), spacing: 10)], spacing: 10) {
                            ForEach(portraitEntries, id: \.id) { e in
                                let enr = store.enrichments[e.id]
                                Button { selectedEntry = e } label: {
                                    VStack(alignment: .leading, spacing: 5) {
                                        ZStack(alignment: .topTrailing) {
                                            RoundedRectangle(cornerRadius: 12).fill(Color.secondary.opacity(0.18))
                                                .aspectRatio(2.0 / 3.0, contentMode: .fit)
                                            let posterURL: URL? = {
                                                if let pu = enr?.posterURL, !pu.isEmpty, let u = URL(string: pu) { return u }
                                                if let sc = sidecarPosters[e.id] { return sc.proxy(drive.base) }
                                                if let th = e.thumb, !th.isEmpty { return URL(string: th, relativeTo: drive.base) }
                                                return nil
                                            }()
                                            if let u = posterURL {
                                                AsyncImage(url: u) { img in img.resizable().scaledToFill() } placeholder: { Image(systemName: "film").font(.title).foregroundStyle(.secondary) }
                                                    .aspectRatio(2.0 / 3.0, contentMode: .fill).clipped().clipShape(RoundedRectangle(cornerRadius: 12))
                                            } else {
                                                Image(systemName: "film.fill").font(.title).foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
                                            }
                                            Text(enr?.rating.map { String(format: "★ %.1f", $0) } ?? "影视")
                                                .font(.caption2.bold()).padding(.horizontal, 6).padding(.vertical, 2)
                                                .background(.ultraThinMaterial, in: Capsule()).padding(6)
                                            if let pill = store.extractMediaBadges(e.name).first {
                                                Text(pill).font(.caption2.bold()).foregroundStyle(.white)
                                                    .padding(.horizontal, 5).padding(.vertical, 2)
                                                    .background(Color.accentColor.opacity(0.85), in: Capsule())
                                                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                                                    .padding(6)
                                            }
                                            if favorites.contains(e.id) {
                                                Image(systemName: "heart.fill").font(.caption2).foregroundStyle(.pink)
                                                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                                                    .padding(6)
                                            }
                                        }
                                        Text(enr?.title ?? store.cleanTitle(e.name)).font(.caption.weight(.semibold)).lineLimit(1)
                                    }
                                    .padding(6)
                                    .liquidGlassCard(cornerRadius: 14)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.horizontal)
                    }

                    if !personalEntries.isEmpty {
                        Text("🎥 自摄与个人视频（16:9 横版 · \(personalEntries.count)）")
                            .font(.subheadline.bold()).padding(.horizontal).padding(.top, 4)
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 168, maximum: 240), spacing: 10)], spacing: 10) {
                            ForEach(personalEntries, id: \.id) { e in
                                Button { playingEntry = e } label: {
                                    VStack(alignment: .leading, spacing: 5) {
                                        ZStack(alignment: .topTrailing) {
                                            RoundedRectangle(cornerRadius: 12).fill(Color.secondary.opacity(0.18))
                                                .aspectRatio(16.0 / 9.0, contentMode: .fit)
                                            let thumbURL: URL? = {
                                                if let sc = sidecarPosters[e.id] { return sc.proxy(drive.base) }
                                                if let th = e.thumb, !th.isEmpty { return URL(string: th, relativeTo: drive.base) }
                                                return nil
                                            }()
                                            if let u = thumbURL {
                                                AsyncImage(url: u) { img in img.resizable().scaledToFill() } placeholder: { Image(systemName: "video.fill").font(.title2).foregroundStyle(.secondary) }
                                                    .aspectRatio(16.0 / 9.0, contentMode: .fill).clipped().clipShape(RoundedRectangle(cornerRadius: 12))
                                            } else {
                                                Image(systemName: "video.fill").font(.title2).foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
                                            }
                                            Text("16:9 自摄")
                                                .font(.caption2.bold()).padding(.horizontal, 6).padding(.vertical, 2)
                                                .background(.ultraThinMaterial, in: Capsule()).padding(6)
                                        }
                                        Text((e.name as NSString).deletingPathExtension).font(.caption.weight(.semibold)).lineLimit(1)
                                    }
                                    .padding(6)
                                    .liquidGlassCard(cornerRadius: 14)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.horizontal)
                    }
                }
                .padding(.bottom, 100)
            }
            .navigationTitle("媒体中心")
            .toolbar {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button { Task { await previewRenameBeforeScrape() } } label: { Image(systemName: "wand.and.stars") }
                    Button { showAddScope = true } label: { Image(systemName: "folder.badge.plus") }
                    Button { showSettings = true } label: { Image(systemName: "slider.horizontal.3") }
                }
            }
            .sheet(isPresented: $showRenamePreview) {
                NavigationStack {
                    List(Array(renamePlan.prefix(80).enumerated()), id: \.offset) { _, row in
                        VStack(alignment: .leading, spacing: 3) {
                            Text("\(row["is_sidecar"] as? Bool == true ? "[附属]" : "[视频]") \(row["src_name"] as? String ?? "")").font(.caption).foregroundStyle(.secondary)
                            Text("→ \(row["new_name"] as? String ?? "")").font(.subheadline.bold()).foregroundStyle(Color.accentColor)
                        }
                    }
                    .navigationTitle("规范重命名预览 (\(renamePlan.count))")
                    .toolbar {
                        ToolbarItem(placement: .topBarLeading) { Button("取消") { showRenamePreview = false } }
                        ToolbarItem(placement: .topBarTrailing) {
                            Button("执行并刮削") {
                                showRenamePreview = false
                                Task { await applyRenameAndScrape() }
                            }.bold()
                        }
                    }
                }
            }
            .task { await reload() }
            .sheet(item: $selectedEntry) { entry in
                let siblings = entries.filter { $0.folder == entry.folder }
                    .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
                MobileCinemaDetailSheet(
                    drive: drive,
                    entry: entry,
                    siblings: siblings,
                    isFavorited: favorites.contains(entry.id),
                    onToggleFavorite: { nextFav in
                        if nextFav { favorites.insert(entry.id) } else { favorites.remove(entry.id) }
                    },
                    onPlay: { ep in
                        selectedEntry = nil
                        playingEntry = ep
                    },
                    onDismiss: { selectedEntry = nil }
                )
            }
            .fullScreenCover(item: $playingEntry) { entry in
                NavigationStack {
                    VideoPlayer(player: AVPlayer(url: entry.proxy(drive.base)))
                        .ignoresSafeArea()
                        .toolbar {
                            ToolbarItem(placement: .topBarLeading) { Button("完成") { playingEntry = nil } }
                        }
                }
            }
            .sheet(isPresented: $showAddScope) {
                NavigationStack {
                    Form {
                        TextField("云盘目录（如 /Movies 或 /Anime）", text: $newPath).textInputAutocapitalization(.never)
                        Picker("媒体类型", selection: $newKind) {
                            Text("电影（TMDB）").tag("movie"); Text("电视剧（TMDB）").tag("tv")
                            Text("番剧（Bangumi + TMDB）").tag("anime"); Text("自摄/个人视频（不刮削）").tag("video_personal")
                        }
                        Toggle("刮削后默认写回 .nfo 到网盘同目录", isOn: $newWriteback)
                    }
                    .navigationTitle("添加媒体目录")
                    .toolbar {
                        ToolbarItem(placement: .topBarLeading) { Button("取消") { showAddScope = false } }
                        ToolbarItem(placement: .topBarTrailing) {
                            Button("保存并刮削") {
                                let sc = MobileCenterScope(rootPath: newPath, kind: newKind, writebackNfo: newWriteback)
                                store.scopes.append(sc); store.save(); showAddScope = false
                                Task { await reloadAndScrape(scope: sc) }
                            }.bold()
                        }
                    }
                }
            }
            .sheet(isPresented: $showSettings) {
                NavigationStack {
                    Form {
                        TextField("TMDB API Key（Bangumi 无需 Key）", text: $store.tmdbApiKey).textInputAutocapitalization(.never)
                        TextField("TMDB API 地址", text: $store.tmdbApiBase).textInputAutocapitalization(.never)
                        Toggle("默认写回 NFO 到网盘", isOn: $store.defaultWriteback)
                    }
                    .navigationTitle("刮削设置")
                    .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("完成") { store.save(); showSettings = false }.bold() } }
                }
            }
        }
    }

    private func reload() async {
        let roots = activeCinemaScopes.map(\.rootPath)
        if roots.isEmpty && !showRootFallback {
            entries = []
            sidecarPosters = [:]
            return
        }
        let res = await scanCinemaWithSidecars(drive: drive, roots: roots.isEmpty ? ["/"] : roots, videoExts: videoExts)
        entries = res.0
        sidecarPosters = res.1
        await loadFavorites()
    }

    private func loadFavorites() async {
        let engine = MobileGlassEngineClient.shared
        guard engine.port > 0, let url = URL(string: "http://127.0.0.1:\(engine.port)/v1/favorites?site_id=ios&kind=video") else { return }
        var req = URLRequest(url: url)
        if !engine.token.isEmpty { req.setValue("Bearer \(engine.token)", forHTTPHeaderField: "Authorization") }
        if let (data, _) = try? await URLSession.shared.data(for: req),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let arr = obj["favorites"] as? [[String: Any]] {
            favorites = Set(arr.compactMap { $0["remote_path"] as? String })
        }
    }

    private func previewRenameBeforeScrape() async {
        let targetScopes = activeCinemaScopes.filter { ["movie", "tv", "anime"].contains($0.kind) }
        guard !targetScopes.isEmpty else {
            renameStatus = "请先添加电影 / 剧集 / 番剧目录（自摄目录受保护不重命名）"
            return
        }
        let engine = MobileGlassEngineClient.shared
        guard engine.port > 0, let url = URL(string: "http://127.0.0.1:\(engine.port)/v1/cinema/rename/preview") else {
            renameStatus = "本机统一 Go 后端尚未启动"
            return
        }
        renameStatus = "正在分析规范命名…"
        var combined: [[String: Any]] = []
        for sc in targetScopes {
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.timeoutInterval = 180
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            if !engine.token.isEmpty { req.setValue("Bearer \(engine.token)", forHTTPHeaderField: "Authorization") }
            req.httpBody = try? JSONSerialization.data(withJSONObject: [
                "openlist_url": drive.base.absoluteString,
                "openlist_token": drive.token,
                "dir_path": sc.rootPath,
                "kind": sc.kind,
                "resolve_online": true,
                "tmdb_api_key": store.tmdbApiKey,
                "tmdb_api_base": store.tmdbApiBase
            ])
            if let (data, _) = try? await URLSession.shared.data(for: req),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let arr = obj["items"] as? [[String: Any]] {
                combined.append(contentsOf: arr)
            }
        }
        if combined.isEmpty {
            renameStatus = "文件名已符合规范"
        } else {
            renamePlan = combined
            showRenamePreview = true
            renameStatus = ""
        }
    }

    private func applyRenameAndScrape() async {
        let engine = MobileGlassEngineClient.shared
        guard engine.port > 0, let url = URL(string: "http://127.0.0.1:\(engine.port)/v1/cinema/rename/apply") else { return }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 180
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if !engine.token.isEmpty { req.setValue("Bearer \(engine.token)", forHTTPHeaderField: "Authorization") }
        req.httpBody = try? JSONSerialization.data(withJSONObject: [
            "site_id": "ios",
            "openlist_url": drive.base.absoluteString,
            "openlist_token": drive.token,
            "items": renamePlan,
            "scrape_after": true,
            "writeback_nfo": store.defaultWriteback,
            "tmdb_api_key": store.tmdbApiKey,
            "tmdb_api_base": store.tmdbApiBase
        ])
        if let (data, _) = try? await URLSession.shared.data(for: req),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            renameStatus = "规范重命名 \(obj["renamed"] as? Int ?? 0) 项并刮削 \(obj["scraped"] as? Int ?? 0) 项"
        }
        renamePlan = []
        await reload()
        for sc in activeCinemaScopes where ["movie", "tv", "anime"].contains(sc.kind) {
            await reloadAndScrape(scope: sc)
        }
    }

    private func reloadAndScrape(scope: MobileCenterScope) async {
        await reload()
        for e in entries where e.id.hasPrefix(scope.rootPath) {
            await store.scrapeBangumiOrTmdb(entry: e, kind: scope.kind, writeback: scope.writebackNfo, drive: drive)
        }
    }
}

private struct MobileCinemaDetailSheet: View {
    let drive: Drive
    let entry: Entry
    let siblings: [Entry]
    let isFavorited: Bool
    let onToggleFavorite: (Bool) -> Void
    let onPlay: (Entry) -> Void
    let onDismiss: () -> Void

    @ObservedObject private var store = MobileCentersStore.shared
    @State private var favState = false
    @State private var statusText = ""
    @State private var subs: [[String: Any]] = []
    @State private var danmu: [[String: Any]] = []
    @State private var introSec = "0"
    @State private var outroSec = "0"

    var body: some View {
        let enr = store.enrichments[entry.id]
        let badges = store.extractMediaBadges(entry.name)
        let title = enr?.title ?? store.cleanTitle(entry.name)
        NavigationStack {
            List {
                Section {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text(title).font(.title3.bold())
                            Spacer()
                            Button {
                                favState.toggle()
                                onToggleFavorite(favState)
                                Task { await pushFav(favState) }
                            } label: {
                                Image(systemName: favState ? "heart.fill" : "heart").foregroundStyle(favState ? .pink : .secondary)
                            }
                        }
                        if !badges.isEmpty {
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 6) {
                                    ForEach(badges, id: \.self) { p in
                                        Text(p).font(.caption2.bold()).padding(.horizontal, 7).padding(.vertical, 3)
                                            .background(Color.accentColor.opacity(0.18), in: Capsule())
                                    }
                                }
                            }
                        }
                        if let ov = enr?.overview, !ov.isEmpty { Text(ov).font(.subheadline).foregroundStyle(.secondary) }
                        Button { onPlay(entry) } label: {
                            Label("立即播放", systemImage: "play.fill").frame(maxWidth: .infinity)
                        }.buttonStyle(.borderedProminent)
                    }
                }

                Section("NeoPlayer 字幕 / 弹幕 / 跳过") {
                    Button { Task { await searchSubs(title) } } label: { Label("Wyzie 在线搜字幕存云盘", systemImage: "captions.bubble") }
                    Button { Task { await searchDanmu(title) } } label: { Label("弹弹play 弹幕匹配", systemImage: "text.bubble") }
                    HStack {
                        Text("片头(s)").font(.caption)
                        TextField("0", text: $introSec).keyboardType(.numberPad).frame(width: 54)
                        Text("片尾(s)").font(.caption)
                        TextField("0", text: $outroSec).keyboardType(.numberPad).frame(width: 54)
                        Spacer()
                        Button("保存") { Task { await saveSkip() } }.buttonStyle(.bordered)
                    }
                    if !statusText.isEmpty { Text(statusText).font(.caption).foregroundStyle(Color.accentColor) }
                }

                if !subs.isEmpty {
                    Section("中文字幕（点选写入云盘同目录）") {
                        ForEach(Array(subs.prefix(10).enumerated()), id: \.offset) { _, row in
                            let fmt = (row["format"] as? String ?? "srt").uppercased()
                            let disp = (row["display"] as? String ?? "").isEmpty ? (row["file_name"] as? String ?? "字幕") : (row["display"] as? String ?? "字幕")
                            Button { Task { await downloadSub(row) } } label: {
                                Label("[\(fmt)] \(disp)", systemImage: "icloud.and.arrow.down").font(.caption)
                            }
                        }
                    }
                }

                if !danmu.isEmpty {
                    Section("弹弹play 匹配集数") {
                        ForEach(Array(danmu.prefix(10).enumerated()), id: \.offset) { _, row in
                            let anime = row["anime_title"] as? String ?? ""
                            let ep = row["episode_title"] as? String ?? ""
                            Text("\(anime) · \(ep)").font(.caption)
                        }
                    }
                }

                if siblings.count > 1 {
                    Section("同目录选集（共 \(siblings.count) 集）") {
                        ForEach(siblings, id: \.id) { ep in
                            Button { onPlay(ep) } label: {
                                HStack {
                                    Image(systemName: ep.id == entry.id ? "play.circle.fill" : "play.circle")
                                    Text(ep.name).lineLimit(1)
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("影片详情")
            .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("关闭") { onDismiss() } } }
            .onAppear { favState = isFavorited }
            .task { await loadSkip() }
        }
    }

    private func pushFav(_ fav: Bool) async {
        let engine = MobileGlassEngineClient.shared
        guard engine.port > 0, let url = URL(string: "http://127.0.0.1:\(engine.port)/v1/favorites") else { return }
        var req = URLRequest(url: url); req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if !engine.token.isEmpty { req.setValue("Bearer \(engine.token)", forHTTPHeaderField: "Authorization") }
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["site_id": "ios", "remote_path": entry.id, "kind": "video", "deleted": !fav])
        _ = try? await URLSession.shared.data(for: req)
    }

    private func searchSubs(_ title: String) async {
        let engine = MobileGlassEngineClient.shared
        guard engine.port > 0, let q = title.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let url = URL(string: "http://127.0.0.1:\(engine.port)/v1/cinema/subtitles/search?query=\(q)&lang=zh") else { statusText = "引擎未就绪"; return }
        statusText = "正在搜索中文字幕…"
        var req = URLRequest(url: url)
        if !engine.token.isEmpty { req.setValue("Bearer \(engine.token)", forHTTPHeaderField: "Authorization") }
        if let (data, _) = try? await URLSession.shared.data(for: req),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let arr = obj["subtitles"] as? [[String: Any]] {
            subs = arr
            statusText = arr.isEmpty ? "未找到在线字幕" : "找到 \(arr.count) 条字幕"
        } else { statusText = "字幕搜索失败" }
    }

    private func downloadSub(_ row: [String: Any]) async {
        let engine = MobileGlassEngineClient.shared
        guard engine.port > 0, let url = URL(string: "http://127.0.0.1:\(engine.port)/v1/cinema/subtitles/download-to-cloud") else { return }
        statusText = "正在写入云盘…"
        var req = URLRequest(url: url); req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if !engine.token.isEmpty { req.setValue("Bearer \(engine.token)", forHTTPHeaderField: "Authorization") }
        req.httpBody = try? JSONSerialization.data(withJSONObject: [
            "subtitle_url": row["url"] as? String ?? "",
            "video_remote_path": entry.id,
            "lang": row["language"] as? String ?? "zh",
            "format": row["format"] as? String ?? "srt",
            "openlist_url": drive.base.absoluteString,
            "openlist_token": drive.token
        ])
        if let (data, resp) = try? await URLSession.shared.data(for: req),
           (resp as? HTTPURLResponse)?.statusCode == 200,
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            statusText = "✅ 已保存到云盘：\(obj["saved_path"] as? String ?? "")"
        } else { statusText = "写入云盘失败" }
    }

    private func searchDanmu(_ title: String) async {
        let engine = MobileGlassEngineClient.shared
        guard engine.port > 0, let q = title.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let url = URL(string: "http://127.0.0.1:\(engine.port)/v1/cinema/danmaku/search?anime=\(q)") else { statusText = "引擎未就绪"; return }
        statusText = "正在检索弹弹play…"
        var req = URLRequest(url: url)
        if !engine.token.isEmpty { req.setValue("Bearer \(engine.token)", forHTTPHeaderField: "Authorization") }
        if let (data, _) = try? await URLSession.shared.data(for: req),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let arr = obj["episodes"] as? [[String: Any]] {
            danmu = arr
            statusText = arr.isEmpty ? "未找到弹幕匹配" : "匹配到 \(arr.count) 条剧集"
        } else { statusText = "弹幕检索失败" }
    }

    private func loadSkip() async {
        let engine = MobileGlassEngineClient.shared
        let folder = entry.folder.isEmpty ? "/" : entry.folder
        guard engine.port > 0, let q = folder.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let url = URL(string: "http://127.0.0.1:\(engine.port)/v1/cinema/skip-config?scope_key=\(q)") else { return }
        var req = URLRequest(url: url)
        if !engine.token.isEmpty { req.setValue("Bearer \(engine.token)", forHTTPHeaderField: "Authorization") }
        if let (data, _) = try? await URLSession.shared.data(for: req),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let cfg = obj["config"] as? [String: Any] {
            introSec = "\(cfg["intro_sec"] as? Int ?? 0)"
            outroSec = "\(cfg["outro_sec"] as? Int ?? 0)"
        }
    }

    private func saveSkip() async {
        let engine = MobileGlassEngineClient.shared
        let folder = entry.folder.isEmpty ? "/" : entry.folder
        guard engine.port > 0, let url = URL(string: "http://127.0.0.1:\(engine.port)/v1/cinema/skip-config") else { return }
        var req = URLRequest(url: url); req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if !engine.token.isEmpty { req.setValue("Bearer \(engine.token)", forHTTPHeaderField: "Authorization") }
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["scope_key": folder, "intro_sec": Int(introSec) ?? 0, "outro_sec": Int(outroSec) ?? 0])
        if let (_, resp) = try? await URLSession.shared.data(for: req), (resp as? HTTPURLResponse)?.statusCode == 200 {
            statusText = "已保存片头 \(introSec)s / 片尾 \(outroSec)s 跳过配置"
        }
    }
}

// MARK: - 2. iOS / iPhone Duo / iPad mini 8 Music Center (Apple Music Lyrics + LRCLIB)

struct MobileMusicCenterView: View {
    let drive: Drive
    @ObservedObject private var store = MobileCentersStore.shared
    @ObservedObject private var audio = MobileAudioPlayerController.shared
    @State private var songs: [Entry] = []
    @State private var tab = 0
    @State private var showAddScope = false
    @State private var newMusicPath = "/"
    @State private var showRootFallback = false
    private let audioExts: Set<String> = ["mp3", "flac", "wav", "aac", "m4a", "ogg", "opus", "alac"]

    private var musicScopes: [MobileCenterScope] {
        store.scopes.filter { $0.kind == "music" }
    }

    private var groupedAlbums: [(String, [Entry])] {
        Dictionary(grouping: songs) { item in
            let name = (item.folder as NSString).lastPathComponent
            return name.isEmpty || name == "/" ? "未分类专辑" : name
        }.sorted { $0.value.count > $1.value.count }
    }

    private var groupedArtists: [(String, [Entry])] {
        Dictionary(grouping: songs) { item in
            let stem = (item.name as NSString).deletingPathExtension
            if let r = stem.range(of: " - ") {
                let a = String(stem[..<r.lowerBound]).trimmingCharacters(in: .whitespaces)
                if !a.isEmpty { return a }
            }
            return "未知歌手"
        }.sorted { $0.value.count > $1.value.count }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 10) {
                Picker("", selection: $tab) {
                    Text("歌曲").tag(0)
                    Text("专辑").tag(2)
                    Text("歌手").tag(3)
                    Text("✨ 歌词").tag(1)
                }
                .pickerStyle(.segmented)
                .padding(.horizontal)

                if tab == 1 {
                    lyricsView
                } else if musicScopes.isEmpty && !showRootFallback {
                    VStack(spacing: 10) {
                        Image(systemName: "music.note.list").font(.largeTitle).foregroundStyle(.secondary)
                        Text("尚未添加音乐目录").font(.headline)
                        Text("默认不扫描根目录，避免打开卡顿。").font(.caption).foregroundStyle(.secondary)
                        HStack(spacing: 10) {
                            Button("+ 添加音乐目录") { showAddScope = true }.buttonStyle(.borderedProminent)
                            Button("临时浏览根目录") { showRootFallback = true; Task { await reloadSongs() } }.buttonStyle(.bordered)
                        }
                    }
                    .frame(maxWidth: .infinity).padding(24)
                    .liquidGlassCard(cornerRadius: 18)
                    .padding()
                    Spacer()
                } else if tab == 2 {
                    List(groupedAlbums, id: \.0) { albumName, tracks in
                        Button {
                            if let first = tracks.first {
                                audio.playFromFolder(drive: drive, folderPath: first.folder, entries: tracks, startEntry: first)
                                audio.showExpandedSheet = true
                            }
                        } label: {
                            HStack {
                                Image(systemName: "opticaldisc.fill").foregroundStyle(Color.accentColor)
                                VStack(alignment: .leading) {
                                    Text(albumName).font(.subheadline.weight(.semibold)).lineLimit(1)
                                    Text("\(tracks.count) 首歌曲").font(.caption2).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                } else if tab == 3 {
                    List(groupedArtists, id: \.0) { artistName, tracks in
                        Button {
                            if let first = tracks.first {
                                audio.playFromFolder(drive: drive, folderPath: first.folder, entries: tracks, startEntry: first)
                                audio.showExpandedSheet = true
                            }
                        } label: {
                            HStack {
                                Image(systemName: "person.crop.circle.fill").foregroundStyle(Color.accentColor)
                                VStack(alignment: .leading) {
                                    Text(artistName).font(.subheadline.weight(.semibold)).lineLimit(1)
                                    Text("\(tracks.count) 首歌曲").font(.caption2).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                } else {
                    songsListView
                }
            }
            .navigationTitle("音乐中心")
            .toolbar { ToolbarItem(placement: .topBarTrailing) { Button { showAddScope = true } label: { Image(systemName: "folder.badge.plus") } } }
            .task { await reloadSongs() }
            .sheet(isPresented: $showAddScope) {
                NavigationStack {
                    Form { TextField("云盘音乐目录（如 /Music）", text: $newMusicPath).textInputAutocapitalization(.never) }
                        .navigationTitle("添加音乐目录")
                        .toolbar {
                            ToolbarItem(placement: .topBarLeading) { Button("取消") { showAddScope = false } }
                            ToolbarItem(placement: .topBarTrailing) {
                                Button("添加") {
                                    store.scopes.append(MobileCenterScope(rootPath: newMusicPath, kind: "music", writebackNfo: false))
                                    store.save(); showAddScope = false
                                    Task { await reloadSongs() }
                                }.bold()
                            }
                        }
                }
            }
        }
    }

    private func reloadSongs() async {
        let roots = musicScopes.map(\.rootPath)
        if roots.isEmpty && !showRootFallback {
            songs = []
            return
        }
        songs = await scanFolderMedia(drive: drive, roots: roots.isEmpty ? ["/"] : roots, exts: audioExts)
    }

    @ViewBuilder
    private var lyricsView: some View {
        VStack(spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(audio.currentEntry?.title ?? "请先从歌曲列表点一首歌")
                        .font(.headline.bold()).foregroundStyle(.white).lineLimit(1)
                    Text(audio.lyricSourceLabel.isEmpty ? "本地 .lrc + LRCLIB / 网易云双语同步" : audio.lyricSourceLabel)
                        .font(.caption2).foregroundStyle(.white.opacity(0.68))
                }
                Spacer()
                if audio.hasActiveTrack {
                    Button {
                        audio.showExpandedSheet = true
                    } label: {
                        Label("全屏沉浸", systemImage: "arrow.up.left.and.arrow.down.right")
                            .font(.caption.bold())
                            .padding(.horizontal, 10).padding(.vertical, 6)
                            .background(.white.opacity(0.18), in: Capsule())
                            .foregroundStyle(.white)
                    }
                    .buttonStyle(.plain)
                }
            }
            Toggle("在线双语歌词自动补齐", isOn: $audio.lrclibAutoFetchEnabled)
                .tint(Color(red: 0.45, green: 0.72, blue: 1.0))
                .foregroundStyle(.white.opacity(0.85))
                .font(.caption)

            ScrollViewReader { proxy in
                ScrollView(showsIndicators: false) {
                    LazyVStack(spacing: 16) {
                        if audio.lyrics.isEmpty {
                            Text("播放歌曲后自动加载同步歌词")
                                .font(.callout).foregroundStyle(.white.opacity(0.55))
                                .padding(.top, 60)
                        } else {
                            ForEach(Array(audio.lyrics.enumerated()), id: \.offset) { idx, line in
                                let isActive = idx == audio.activeLyricIndex
                                Button {
                                    audio.seek(to: Double(line.timeMs) / 1000.0)
                                } label: {
                                    VStack(spacing: 3) {
                                        Text(line.text)
                                            .font(isActive ? .title3.bold() : .body)
                                            .foregroundStyle(.white.opacity(isActive ? 1.0 : 0.42))
                                            .multilineTextAlignment(.center)
                                        if let tr = line.translation, !tr.isEmpty {
                                            Text(tr)
                                                .font(.caption)
                                                .foregroundStyle(Color(red: 0.75, green: 0.87, blue: 1.0).opacity(isActive ? 0.92 : 0.35))
                                                .multilineTextAlignment(.center)
                                        }
                                    }
                                    .frame(maxWidth: .infinity)
                                }
                                .buttonStyle(.plain)
                                .id(idx)
                            }
                        }
                    }
                    .padding(.vertical, 20)
                    .padding(.bottom, 80)
                }
                .onChange(of: audio.activeLyricIndex) { _, idx in
                    if idx >= 0 && idx < audio.lyrics.count {
                        withAnimation(.easeInOut(duration: 0.3)) { proxy.scrollTo(idx, anchor: .center) }
                    }
                }
            }
        }
        .padding(16)
        .background(
            LinearGradient(
                colors: [Color(red: 0.11, green: 0.18, blue: 0.32), Color(red: 0.06, green: 0.08, blue: 0.14)],
                startPoint: .topLeading, endPoint: .bottomTrailing
            ),
            in: RoundedRectangle(cornerRadius: 22, style: .continuous)
        )
        .padding(.horizontal)
        .padding(.bottom, 86)
    }

    @ViewBuilder
    private var songsListView: some View {
        List(songs, id: \.id) { item in
            Button {
                audio.playFromFolder(drive: drive, folderPath: item.folder, entries: songs, startEntry: item)
                audio.showExpandedSheet = true
            } label: {
                HStack {
                    Image(systemName: "music.note")
                        .foregroundStyle(Color.accentColor)
                    VStack(alignment: .leading) {
                        Text((item.name as NSString).deletingPathExtension)
                            .font(.subheadline.weight(.medium))
                            .lineLimit(1)
                        Text(item.folder)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
            }
        }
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
                    onProgress: { cfi, _ in
                        if !cfi.isEmpty { UserDefaults.standard.set(cfi, forKey: savedKey) }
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
    @ObservedObject private var store = MobileCentersStore.shared
    @State private var books: [Entry] = []
    @State private var openingBook: Entry?
    @State private var showSources = false
    @State private var showAddScope = false
    @State private var newBookPath = "/"
    @State private var showRootFallback = false
    private let bookExts: Set<String> = ["epub", "mobi", "azw3", "fb2", "pdf", "txt", "md", "cbz", "cbr"]

    private var bookScopes: [MobileCenterScope] {
        store.scopes.filter { $0.kind == "books" }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                if bookScopes.isEmpty && !showRootFallback {
                    VStack(spacing: 10) {
                        Image(systemName: "books.vertical").font(.largeTitle).foregroundStyle(.secondary)
                        Text("尚未添加图书目录").font(.headline)
                        Text("默认不扫全盘。支持全屏沉浸阅读 PDF / EPUB / TXT / CBZ 及右上角 Legado 在线书源。").font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
                        HStack(spacing: 10) {
                            Button("+ 添加图书目录") { showAddScope = true }.buttonStyle(.borderedProminent)
                            Button("临时浏览根目录") { showRootFallback = true; Task { await reloadBooks() } }.buttonStyle(.bordered)
                        }
                    }
                    .frame(maxWidth: .infinity).padding(24)
                    .liquidGlassCard(cornerRadius: 18)
                    .padding()
                } else {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 120, maximum: 170), spacing: 12)], spacing: 12) {
                        ForEach(books, id: \.id) { item in
                            let ext = (item.name as NSString).pathExtension.uppercased()
                            Button { openingBook = item } label: {
                                VStack(alignment: .leading, spacing: 6) {
                                    RoundedRectangle(cornerRadius: 12)
                                        .fill(LinearGradient(colors: ext == "PDF" ? [.red.opacity(0.65), .purple.opacity(0.55)] : [.accentColor.opacity(0.65), .indigo.opacity(0.55)], startPoint: .topLeading, endPoint: .bottomTrailing))
                                        .aspectRatio(2.0 / 3.0, contentMode: .fit)
                                        .overlay(VStack(alignment: .leading) {
                                            Text(ext).font(.caption2.bold()).padding(.horizontal, 6).padding(.vertical, 2).background(.black.opacity(0.35), in: Capsule()).foregroundStyle(.white)
                                            Spacer()
                                            Text((item.name as NSString).deletingPathExtension).font(.caption.bold()).foregroundStyle(.white).lineLimit(3)
                                        }.padding(10), alignment: .leading)
                                    Text((item.name as NSString).deletingPathExtension).font(.caption.weight(.semibold)).lineLimit(1)
                                }
                                .padding(6)
                                .liquidGlassCard(cornerRadius: 14)
                            }.buttonStyle(.plain)
                        }
                    }
                    .padding().padding(.bottom, 100)
                }
            }
            .navigationTitle("图书中心")
            .toolbar {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button("在线书源") { showSources = true }
                    Button { showAddScope = true } label: { Image(systemName: "folder.badge.plus") }
                }
            }
            .task { await reloadBooks() }
            .sheet(isPresented: $showAddScope) {
                NavigationStack {
                    Form {
                        TextField("云盘图书目录（如 /Books）", text: $newBookPath).textInputAutocapitalization(.never)
                    }
                    .navigationTitle("添加图书目录")
                    .toolbar {
                        ToolbarItem(placement: .topBarLeading) { Button("取消") { showAddScope = false } }
                        ToolbarItem(placement: .topBarTrailing) {
                            Button("添加") {
                                store.scopes.append(MobileCenterScope(rootPath: newBookPath, kind: "books", writebackNfo: false))
                                store.save(); showAddScope = false
                                Task { await reloadBooks() }
                            }.bold()
                        }
                    }
                }
            }
            .fullScreenCover(isPresented: $showSources) {
                ZStack(alignment: .topTrailing) {
                    SourceLibraryView().ignoresSafeArea()
                    Button { showSources = false } label: {
                        Image(systemName: "xmark").font(.callout.bold()).foregroundStyle(.white)
                            .padding(10).background(.ultraThinMaterial, in: Circle())
                    }.padding(14)
                }
                .statusBarHidden(true)
            }
            .fullScreenCover(item: $openingBook) { book in
                MobileBookReaderStage(drive: drive, book: book) { openingBook = nil }
            }
        }
    }

    private func reloadBooks() async {
        let roots = bookScopes.map(\.rootPath)
        if roots.isEmpty && !showRootFallback {
            books = []
            return
        }
        books = await scanFolderMedia(drive: drive, roots: roots.isEmpty ? ["/"] : roots, exts: bookExts)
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
            let engine = MobileGlassEngineClient.shared
            let port = engine.port
            let token = engine.token
            guard port > 0, !token.isEmpty else { failed = true; return }
            let key = SHA256.hash(data: Data(("glass-books:" + token).utf8)).map { String(format: "%02x", $0) }.joined()
            address = URL(string: "http://127.0.0.1:\(port)/v1/book-ui#\(key)")
        }
    }
}

private struct SourceLibraryBrowser: UIViewRepresentable {
    let address: URL
    func makeUIView(context: Context) -> WKWebView {
        let browser = WKWebView(frame: .zero)
        browser.load(URLRequest(url: address))
        return browser
    }
    func updateUIView(_ browser: WKWebView, context: Context) {}
}
