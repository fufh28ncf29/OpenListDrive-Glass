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
        var s = (name as NSString).deletingPathExtension
        s = s.replacingOccurrences(of: #"(?i)\bS\d{1,2}E\d{1,3}\b.*$"#, with: "", options: .regularExpression)
        s = s.replacingOccurrences(of: #"\[[^\]]*\]|【[^】]*】|\([^\)]*\)"#, with: " ", options: .regularExpression)
        return s.replacingOccurrences(of: ".", with: " ").replacingOccurrences(of: "_", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func scrapeBangumiOrTmdb(entry: Entry, kind: String, writeback: Bool, drive: Drive) async {
        guard ["movie", "tv", "anime"].contains(kind) else { return }
        let title = cleanTitle(entry.name)
        var found: MobileEnrichedMedia?

        if kind == "anime", let url = URL(string: "https://api.bgm.tv/v0/search/subjects?limit=1") {
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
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
        if found == nil, !tmdbApiKey.isEmpty, let q = title.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
           let k = tmdbApiKey.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
           let url = URL(string: "\(tmdbApiBase.trimmingCharacters(in: CharacterSet(charactersIn: "/")))/search/\(kind == "movie" ? "movie" : "tv")?api_key=\(k)&language=zh-CN&query=\(q)"),
           let (d, _) = try? await URLSession.shared.data(from: url),
           let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
           let first = (j["results"] as? [[String: Any]])?.first {
            let t = (kind == "movie" ? first["title"] : first["name"]) as? String ?? title
            let pp = first["poster_path"] as? String ?? ""
            found = MobileEnrichedMedia(path: entry.id, kind: kind, title: t, overview: first["overview"] as? String ?? "", rating: first["vote_average"] as? Double, posterURL: pp.isEmpty ? "" : "https://image.tmdb.org/t/p/w500\(pp)", source: "tmdb")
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
    @State private var filter = "all"
    @State private var showAddScope = false
    @State private var showSettings = false
    @State private var newPath = "/"
    @State private var newKind = "movie"
    @State private var newWriteback = true
    @State private var showRootFallback = false
    @State private var selectedEntry: Entry?
    @State private var playingEntry: Entry?

    private let videoExts: Set<String> = ["mp4", "mkv", "mov", "avi", "m4v", "webm", "ts"]

    private var activeCinemaScopes: [MobileCenterScope] {
        store.scopes.filter { ["movie", "tv", "anime", "video_personal"].contains($0.kind) }
    }

    private var filteredEntries: [Entry] {
        entries.filter { e in
            let kind = store.enrichments[e.id]?.kind ?? "video_personal"
            return filter == "all" || kind == filter
        }
    }

    private var heroEntry: Entry? {
        filteredEntries.first(where: { !(store.enrichments[$0.id]?.posterURL.isEmpty ?? true) }) ?? filteredEntries.first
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
                                Text(enr?.title ?? store.cleanTitle(hero.name)).font(.title3.bold()).foregroundStyle(.white).lineLimit(1)
                                if let ov = enr?.overview, !ov.isEmpty {
                                    Text(ov).font(.caption).foregroundStyle(.white.opacity(0.85)).lineLimit(2)
                                }
                                HStack(spacing: 10) {
                                    Button { playingEntry = hero } label: { Label("立即播放", systemImage: "play.fill").font(.caption.bold()) }
                                        .buttonStyle(.borderedProminent)
                                    Button { selectedEntry = hero } label: { Label("详情与选集", systemImage: "list.bullet").font(.caption) }
                                        .buttonStyle(.bordered).tint(.white)
                                }
                            }.padding(14)
                        }
                        .padding(.horizontal)
                    }

                    Picker("分类", selection: $filter) {
                        Text("全部").tag("all"); Text("电影").tag("movie"); Text("剧集").tag("tv"); Text("番剧").tag("anime"); Text("自摄").tag("video_personal")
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

                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 146, maximum: 190), spacing: 12)], spacing: 12) {
                        ForEach(filteredEntries, id: \.id) { e in
                            let enr = store.enrichments[e.id]
                            Button { selectedEntry = e } label: {
                                VStack(alignment: .leading, spacing: 6) {
                                    ZStack(alignment: .topTrailing) {
                                        RoundedRectangle(cornerRadius: 14).fill(Color.secondary.opacity(0.18)).frame(height: 196)
                                        if let pu = enr?.posterURL, let u = URL(string: pu) {
                                            AsyncImage(url: u) { img in img.resizable().scaledToFill() } placeholder: { Image(systemName: "film").font(.title).foregroundStyle(.secondary) }
                                                .frame(height: 196).clipShape(RoundedRectangle(cornerRadius: 14))
                                        } else {
                                            Image(systemName: "film.fill").font(.largeTitle).foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: 196)
                                        }
                                        Text(enr?.rating.map { String(format: "★ %.1f", $0) } ?? "自摄")
                                            .font(.caption2.bold()).padding(.horizontal, 6).padding(.vertical, 2)
                                            .background(.ultraThinMaterial, in: Capsule()).padding(6)
                                    }
                                    Text(enr?.title ?? store.cleanTitle(e.name)).font(.caption.weight(.semibold)).lineLimit(1)
                                }
                                .padding(6)
                                .liquidGlassCard(cornerRadius: 16)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal)
                }
                .padding(.bottom, 100)
            }
            .navigationTitle("媒体中心")
            .toolbar {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button { showAddScope = true } label: { Image(systemName: "folder.badge.plus") }
                    Button { showSettings = true } label: { Image(systemName: "slider.horizontal.3") }
                }
            }
            .task { await reload() }
            .sheet(item: $selectedEntry) { entry in
                let enr = store.enrichments[entry.id]
                let siblings = entries.filter { $0.folder == entry.folder }
                    .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
                NavigationStack {
                    List {
                        Section {
                            VStack(alignment: .leading, spacing: 8) {
                                Text(enr?.title ?? store.cleanTitle(entry.name)).font(.title3.bold())
                                if let ov = enr?.overview, !ov.isEmpty { Text(ov).font(.subheadline).foregroundStyle(.secondary) }
                                Button {
                                    selectedEntry = nil
                                    playingEntry = entry
                                } label: {
                                    Label("立即播放", systemImage: "play.fill").frame(maxWidth: .infinity)
                                }.buttonStyle(.borderedProminent)
                            }
                        }
                        if siblings.count > 1 {
                            Section("同目录选集（共 \(siblings.count) 集）") {
                                ForEach(siblings, id: \.id) { ep in
                                    Button {
                                        selectedEntry = nil
                                        playingEntry = ep
                                    } label: {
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
                    .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("关闭") { selectedEntry = nil } } }
                }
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
            return
        }
        entries = await scanFolderMedia(drive: drive, roots: roots.isEmpty ? ["/"] : roots, exts: videoExts)
    }

    private func reloadAndScrape(scope: MobileCenterScope) async {
        await reload()
        for e in entries where e.id.hasPrefix(scope.rootPath) {
            await store.scrapeBangumiOrTmdb(entry: e, kind: scope.kind, writeback: scope.writebackNfo, drive: drive)
        }
    }
}

// MARK: - 2. iOS / iPhone Duo / iPad mini 8 Music Center (Apple Music Lyrics + LRCLIB)

struct MobileMusicCenterView: View {
    let drive: Drive
    @ObservedObject private var audio = MobileAudioPlayerController.shared
    @State private var songs: [Entry] = []
    @State private var tab = 0
    private let audioExts: Set<String> = ["mp3", "flac", "wav", "aac", "m4a", "ogg", "opus", "alac"]

    var body: some View {
        NavigationStack {
            VStack(spacing: 10) {
                Picker("", selection: $tab) {
                    Text("全部歌曲").tag(0)
                    Text("✨ 同步歌词").tag(1)
                }
                .pickerStyle(.segmented)
                .padding(.horizontal)

                if tab == 1 {
                    lyricsView
                } else {
                    songsListView
                }
            }
            .navigationTitle("音乐中心")
            .task { songs = await scanFolderMedia(drive: drive, roots: ["/"], exts: audioExts) }
        }
    }

    @ViewBuilder
    private var lyricsView: some View {
        ScrollView {
            VStack(spacing: 14) {
                Toggle("LRCLIB 在线同步歌词自动补齐", isOn: $audio.lrclibAutoFetchEnabled)
                    .padding(.horizontal)
                Text(audio.currentEntry?.title ?? "请先从歌曲列表点一首歌")
                    .font(.title3.bold())
                Text(audio.lyricSourceLabel)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                ForEach(Array(audio.lyrics.enumerated()), id: \.offset) { idx, line in
                    let isActive = idx == audio.activeLyricIndex
                    Button {
                        audio.seek(to: Double(line.timeMs) / 1000.0)
                    } label: {
                        Text(line.text)
                            .font(isActive ? .title3.bold() : .body)
                            .foregroundStyle(isActive ? Color.primary : Color.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding()
            .padding(.bottom, 100)
        }
    }

    @ViewBuilder
    private var songsListView: some View {
        List(songs, id: \.id) { item in
            Button {
                audio.playFromFolder(drive: drive, folderPath: item.folder, entries: songs, startEntry: item)
                tab = 1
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

// MARK: - 3. iOS / iPhone Duo / iPad mini 8 Books & Comics Center (Shared Cross-Platform foliate-js Readest-Grade WKWebView!)

private struct MobileBookWebView: UIViewRepresentable {
    let bookStreamURL: URL
    let fileName: String
    let savedCfi: String
    let onProgress: (String, Double) -> Void

    final class Coordinator: NSObject, WKScriptMessageHandler {
        let onProgress: (String, Double) -> Void
        init(onProgress: @escaping (String, Double) -> Void) { self.onProgress = onProgress }
        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            guard let text = message.body as? String,
                  let data = text.data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
            onProgress(json["cfi"] as? String ?? "", json["fraction"] as? Double ?? 0)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(onProgress: onProgress) }

    func makeUIView(context: Context) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        cfg.userContentController.add(context.coordinator, name: "bookBridge")
        cfg.preferences.setValue(true, forKey: "allowFileAccessFromFileURLs")
        let wv = WKWebView(frame: .zero, configuration: cfg)
        let ext = (fileName as NSString).pathExtension.lowercased()
        if ext != "pdf",
           let readerDir = Bundle.main.resourceURL?.appendingPathComponent("BookReader"),
           FileManager.default.fileExists(atPath: readerDir.appendingPathComponent("glass-reader.html").path) {
            var comps = URLComponents(url: readerDir.appendingPathComponent("glass-reader.html"), resolvingAgainstBaseURL: false)
            comps?.queryItems = [
                URLQueryItem(name: "url", value: bookStreamURL.absoluteString),
                URLQueryItem(name: "name", value: fileName),
                URLQueryItem(name: "cfi", value: savedCfi)
            ]
            if let finalURL = comps?.url {
                wv.loadFileURL(finalURL, allowingReadAccessTo: readerDir)
                return wv
            }
        }
        wv.load(URLRequest(url: bookStreamURL))
        return wv
    }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
}

struct MobileBooksCenterView: View {
    let drive: Drive
    @State private var books: [Entry] = []
    @State private var openingBook: Entry?
    private let bookExts: Set<String> = ["epub", "mobi", "azw3", "fb2", "pdf", "txt", "md", "cbz", "cbr"]

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 140, maximum: 184), spacing: 12)], spacing: 12) {
                    ForEach(books, id: \.id) { item in
                        let ext = (item.name as NSString).pathExtension.uppercased()
                        Button { openingBook = item } label: {
                            VStack(alignment: .leading, spacing: 6) {
                                RoundedRectangle(cornerRadius: 12)
                                    .fill(LinearGradient(colors: [.accentColor.opacity(0.65), .indigo.opacity(0.55)], startPoint: .topLeading, endPoint: .bottomTrailing))
                                    .frame(height: 168)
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
            .navigationTitle("图书中心")
            .toolbar { ToolbarItem(placement: .topBarTrailing) { NavigationLink("在线书源") { SourceLibraryView().navigationTitle("在线书源") } } }
            .task { books = await scanFolderMedia(drive: drive, roots: ["/"], exts: bookExts) }
            .fullScreenCover(item: $openingBook) { book in
                NavigationStack {
                    let savedKey = "mob.book.cfi.\(book.id)"
                    MobileBookWebView(
                        bookStreamURL: book.proxy(drive.base),
                        fileName: book.name,
                        savedCfi: UserDefaults.standard.string(forKey: savedKey) ?? "",
                        onProgress: { cfi, _ in
                            if !cfi.isEmpty { UserDefaults.standard.set(cfi, forKey: savedKey) }
                        }
                    )
                    .navigationTitle((book.name as NSString).deletingPathExtension)
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar { ToolbarItem(placement: .topBarLeading) { Button("返回书架") { openingBook = nil } } }
                }
            }
        }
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
