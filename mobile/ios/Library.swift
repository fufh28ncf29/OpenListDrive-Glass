import Foundation
import Security
import ImageIO

enum DriveImage {
    static func decode(_ data: Data, edge: Int, whole: Bool, large: Bool) -> CGImage? {
        let options: [CFString: Any] = [
            kCGImageSourceShouldCache: false,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceCreateThumbnailFromImageAlways: large,
            kCGImageSourceCreateThumbnailFromImageIfAbsent: whole,
            kCGImageSourceThumbnailMaxPixelSize: edge
        ]
        guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let primary = CGImageSourceGetPrimaryImageIndex(src)
        let index = primary < CGImageSourceGetCount(src) ? primary : 0
        if let cg = CGImageSourceCreateThumbnailAtIndex(src, index, options as CFDictionary) {
            return cg
        }
        return nil
    }
}

// MARK: - Site Configuration (Local On-Demand + Multi-Remote OpenList)

struct SiteConfig: Codable, Identifiable, Hashable, Sendable {
    var id: String
    var name: String
    var isLocal: Bool
    var baseURL: String   // e.g. "https://nas.example.com:5244" (ignored for isLocal)
    var username: String
    var password: String
    var token: String

    static let localDefault = SiteConfig(
        id: "local-openlist",
        name: "本机 OpenList",
        isLocal: true,
        baseURL: "http://127.0.0.1:5244",
        username: "admin",
        password: "",
        token: ""
    )
}

enum SiteStore {
    private static var fileURL: URL {
        let base = (try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true))
            ?? FileManager.default.temporaryDirectory
        let dir = base.appendingPathComponent("OpenListDrive", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var d = dir
        var rv = URLResourceValues()
        rv.isExcludedFromBackup = true
        try? d.setResourceValues(rv)
        return dir.appendingPathComponent("sites.json")
    }

    private struct Credentials: Codable, Equatable {
        let password: String
        let token: String
    }

    private static func query(_ site: SiteConfig) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "io.openlistdrive.sites.v1",
         kSecAttrAccount as String: site.id + "\n" + site.baseURL + "\n" + site.username]
    }

    private static func read(_ site: SiteConfig) -> Credentials? {
        var request = query(site)
        request[kSecReturnData as String] = true
        var value: CFTypeRef?
        guard SecItemCopyMatching(request as CFDictionary, &value) == errSecSuccess,
              let data = value as? Data else { return nil }
        return try? JSONDecoder().decode(Credentials.self, from: data)
    }

    private static func store(_ site: SiteConfig) -> Bool {
        let secrets = Credentials(password: site.password, token: site.token)
        guard let data = try? JSONEncoder().encode(secrets) else { return false }
        let key = query(site)
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        ]
        let status = SecItemUpdate(key as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            guard SecItemAdd(key.merging(attributes) { _, new in new } as CFDictionary, nil) == errSecSuccess else { return false }
        } else if status != errSecSuccess { return false }
        return read(site) == secrets
    }

    private static func metadata() -> [SiteConfig] {
        guard let data = try? Data(contentsOf: fileURL) else { return [] }
        return (try? JSONDecoder().decode([SiteConfig].self, from: data)) ?? []
    }

    static func loadSites() -> [SiteConfig] {
        var list = metadata()
        guard !list.isEmpty else { return [.localDefault] }
        let migrate = list.contains { !$0.password.isEmpty || !$0.token.isEmpty }
        for index in list.indices where !list[index].isLocal {
            if list[index].password.isEmpty, list[index].token.isEmpty,
               let credentials = read(list[index]) {
                list[index].password = credentials.password
                list[index].token = credentials.token
            }
        }
        if migrate { saveSites(list) }
        return list
    }

    static func saveSites(_ sites: [SiteConfig]) {
        let old = metadata()
        var clean = sites
        for index in sites.indices {
            let site = sites[index]
            if !site.isLocal && (!site.password.isEmpty || !site.token.isEmpty) {
                // Never replace a legacy file before verifying all Keychain writes.
                guard store(site) else { return }
            }
            clean[index].password = ""
            clean[index].token = ""
        }
        guard let data = try? JSONEncoder().encode(clean) else { return }
        do { try data.write(to: fileURL, options: .atomic) } catch { return }
        for site in old where !site.isLocal && !sites.contains(where: { $0.id == site.id }) {
            SecItemDelete(query(site) as CFDictionary)
        }
    }
}

// MARK: - File Entry, Sorting, Sidecar Pairing & EXIF Metadata

enum FileSortOption: String, CaseIterable, Identifiable, Sendable {
    case name = "名称"
    case modified = "添加/修改时间"
    case size = "大小"
    case kind = "类型"
    var id: String { rawValue }
}

enum MobileFileCategory: String, Sendable {
    case folder = "文件夹"
    case video = "视频"
    case photo = "图片"
    case audio = "音频"
    case document = "文档"
    case archive = "压缩包"
    case other = "其他"
}

struct ExifInfo: Codable, Hashable, Sendable {
    var takenAt: Date?
    var width: Int = 0
    var height: Int = 0
    var cameraMake: String?
    var cameraModel: String?
    var lensModel: String?
    var focalLength: String?
    var aperture: String?
    var iso: Int?
    var shutterSpeed: String?
    var gpsLatitude: Double?
    var gpsLongitude: Double?

    var cameraSummary: String? {
        let parts = [cameraMake, cameraModel]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !parts.isEmpty else { return nil }
        if parts.count == 2, parts[1].localizedCaseInsensitiveContains(parts[0]) { return parts[1] }
        return parts.joined(separator: " ")
    }

    var exposureSummary: String? {
        var parts: [String] = []
        if let f = focalLength, !f.isEmpty { parts.append(f) }
        if let a = aperture, !a.isEmpty { parts.append(a) }
        if let s = shutterSpeed, !s.isEmpty { parts.append(s) }
        if let iso, iso > 0 { parts.append("ISO \(iso)") }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    var resolutionText: String? {
        guard width > 0 && height > 0 else { return nil }
        let mp = Double(width * height) / 1_000_000.0
        return mp >= 1.0 ? "\(width) × \(height) (\(String(format: "%.1f", mp)) MP)" : "\(width) × \(height)"
    }

    var hasGPS: Bool { gpsLatitude != nil && gpsLongitude != nil }
}

struct Entry: Codable, Identifiable, Hashable, Sendable {
    let name: String
    let is_dir: Bool
    let size: Int64
    let modified: String?
    var sign: String?
    var thumb: String?
    var raw_url: String?
    var folder: String = "/"
    var provider: String?

    enum CodingKeys: String, CodingKey { case name, is_dir, size, modified, sign, thumb, raw_url, provider }

    var id: String { folder == "/" ? "/" + name : folder + "/" + name }
    var ext: String { (name as NSString).pathExtension.lowercased() }
    var video: Bool { ["mov","mp4","m4v","webm","mkv","3gp","avi","ts","mts","m2ts","flv","wmv","asf","mpg","mpeg","vob","m2v","mxf","f4v","rmvb","rm","ogv","divx","3g2","mpe"].contains(ext) }
    var photo: Bool { ["jpg","jpeg","heif","heic","png","webp","gif","avif","tif","tiff","dng","bmp","cr2","cr3","nef","arw"].contains(ext) }
    var audio: Bool { ["mp3","m4a","aac","flac","wav","ogg","opus","aiff","alac"].contains(ext) }
    var document: Bool { ["pdf","txt","md","json","xml","doc","docx","xls","xlsx","ppt","pptx","pages","numbers","key","rtf","csv","html","nfo","log"].contains(ext) }
    var archive: Bool { ["zip","rar","7z","tar","gz","tgz","bz2","xz","dmg","iso"].contains(ext) }
    var stem: String { folder + "/" + (name as NSString).deletingPathExtension.lowercased() }
    var liveMotion: Bool { !is_dir && ext == "mov" && (1...64*1024*1024).contains(size) }
    var nameStem: String { (name as NSString).deletingPathExtension.lowercased() }

    var category: MobileFileCategory {
        if is_dir { return .folder }
        if video { return .video }
        if photo { return .photo }
        if audio { return .audio }
        if document { return .document }
        if archive { return .archive }
        return .other
    }

    var modifiedDate: Date? {
        guard let modified, !modified.isEmpty else { return nil }
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = iso.date(from: modified) { return d }
        iso.formatOptions = [.withInternetDateTime]
        if let d = iso.date(from: modified) { return d }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        return f.date(from: String(modified.prefix(19)))
    }

    var day: String {
        if let m = name.firstMatch(of: /(?:^|[^0-9])((?:19|20)[0-9]{2})[-_.]?([01][0-9])[-_.]?([0-3][0-9])(?:[^0-9]|$)/),
           let month = Int(m.2), (1...12).contains(month), let day = Int(m.3), (1...31).contains(day) {
            return "\(m.1)-\(m.2)-\(m.3)"
        }
        if let msDate = Self.parseWeChatUnixMillisDate(name) {
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_US_POSIX")
            f.dateFormat = "yyyy-MM-dd"
            return f.string(from: msDate)
        }
        return String(modified?.prefix(10) ?? "未知日期")
    }

    var bestCaptureDate: Date {
        if let parsed = Self.parseFilenameDate(name) { return parsed }
        return modifiedDate ?? Date(timeIntervalSince1970: 0)
    }

    static func parseWeChatUnixMillisDate(_ name: String) -> Date? {
        guard let m = name.firstMatch(of: /(?:^|[^0-9])(1[5-9][0-9]{11})(?:[^0-9]|$)/),
              let ms = Double(m.1) else { return nil }
        let d = Date(timeIntervalSince1970: ms / 1000.0)
        return d.timeIntervalSince1970 > 1_262_304_000 ? d : nil
    }

    static func parseFilenameDate(_ name: String) -> Date? {
        if let d = parseWeChatUnixMillisDate(name) { return d }
        guard let m = name.firstMatch(of: /(?:^|[^0-9])((?:19|20)[0-9]{2})[-_.]?([01][0-9])[-_.]?([0-3][0-9])(?:[ T_.-]+([0-2][0-9])[-_.]?([0-5][0-9])[-_.]?([0-5][0-9]))?(?:[^0-9]|$)/),
              let y = Int(m.1), let mo = Int(m.2), (1...12).contains(mo),
              let da = Int(m.3), (1...31).contains(da) else { return nil }
        var comps = DateComponents()
        comps.year = y; comps.month = mo; comps.day = da
        comps.hour = m.4.flatMap { Int($0) } ?? 12
        comps.minute = m.5.flatMap { Int($0) } ?? 0
        comps.second = m.6.flatMap { Int($0) } ?? 0
        return Calendar.current.date(from: comps)
    }

    var key: String { "\(id)\n\(size)\n\(modified ?? "")" }

    func thumbnail(_ base: URL) -> URL? {
        guard let thumb, !thumb.isEmpty, let u = URL(string: thumb, relativeTo: base)?.absoluteURL,
              u.host == base.host, u.port == base.port, u.scheme == base.scheme,
              u.user == nil, u.password == nil, u.path.hasPrefix("/d/") else { return nil }
        return u
    }

    func proxy(_ base: URL) -> URL {
        var u = URLComponents(url: base, resolvingAgainstBaseURL: false)!
        u.path = "/p" + id
        u.queryItems = [
            .init(name: "force", value: "1"),
            .init(name: "d", value: "1"),
            .init(name: "sign", value: sign ?? "")
        ]
        u.percentEncodedQuery = u.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return u.url!
    }
}

/// Restores full macOS parity (`MediaSidecarMatcher`) for smart video + NFO/poster/cover/thumb pairing & clutter hiding on iOS!
/// Uses Unicode NFC normalization so macOS NFD vs NFC Chinese/Japanese filenames always match reliably.
struct MobileSidecarAnalysis: Sendable {
    let visibleItems: [Entry]
    let posterByVideoID: [String: Entry]
    let hiddenCount: Int

    private static let posterStemsSuffixes = ["-poster", "_poster", ".poster"]
    private static let coverStemsSuffixes = ["-cover", "_cover", ".cover"]
    private static let thumbStemsSuffixes = ["-thumb", "_thumb", ".thumb"]
    private static let extraHiddenSuffixes = ["-fanart", "_fanart", ".fanart", "-landscape", "_landscape", ".landscape"]

    private static func normalizedStem(_ name: String) -> String {
        (name as NSString).deletingPathExtension.precomposedStringWithCanonicalMapping.lowercased()
    }

    static func analyze(_ items: [Entry], enabled: Bool = true, hideMatchedSidecars: Bool = true) -> MobileSidecarAnalysis {
        guard enabled, !items.isEmpty else {
            return MobileSidecarAnalysis(visibleItems: items, posterByVideoID: [:], hiddenCount: 0)
        }
        let files = items.filter { !$0.is_dir }
        let videos = files.filter(\.video)
        guard !videos.isEmpty else {
            return MobileSidecarAnalysis(visibleItems: items, posterByVideoID: [:], hiddenCount: 0)
        }

        var nfoByStem: [String: [Entry]] = [:]
        var imagesByStem: [String: [Entry]] = [:]
        for file in files {
            let s = normalizedStem(file.name)
            if file.ext == "nfo" {
                nfoByStem[s, default: []].append(file)
            } else if file.photo {
                imagesByStem[s, default: []].append(file)
            }
        }

        let singleVideoDir = videos.count == 1
        var posterByVideoID: [String: Entry] = [:]
        var hiddenIDs: Set<String> = []

        for v in videos {
            let stem = normalizedStem(v.name)
            let matchedNFOs = (nfoByStem[stem] ?? [])
                + (singleVideoDir ? ((nfoByStem["movie"] ?? []) + (nfoByStem["tvshow"] ?? [])) : [])
            let hasNfo = !matchedNFOs.isEmpty

            let pStems = posterStemsSuffixes.map { stem + $0 }
            let cStems = coverStemsSuffixes.map { stem + $0 }
            let tStems = thumbStemsSuffixes.map { stem + $0 }
            let allExplicitStems = pStems + cStems + tStems + extraHiddenSuffixes.map { stem + $0 }

            let explicitPosters = pStems.flatMap { imagesByStem[$0] ?? [] }
            let explicitCovers = cStems.flatMap { imagesByStem[$0] ?? [] }
            let explicitThumbs = tStems.flatMap { imagesByStem[$0] ?? [] }
            let sameStemImages = imagesByStem[stem] ?? []
            let singleFolderImages = singleVideoDir
                ? ["poster", "folder", "cover"].flatMap { imagesByStem[$0] ?? [] }
                : []

            // Priority: -poster > same-stem (when NFO exists) > -cover > -thumb > single-video poster/folder/cover
            var chosen: Entry?
            if let p = preferredImage(explicitPosters) {
                chosen = p
            } else if hasNfo, let same = preferredImage(sameStemImages) {
                chosen = same
            } else if let c = preferredImage(explicitCovers) {
                chosen = c
            } else if let t = preferredImage(explicitThumbs) {
                chosen = t
            } else if hasNfo, let f = preferredImage(singleFolderImages) {
                chosen = f
            }

            guard let displayArtwork = chosen else { continue }
            posterByVideoID[v.id] = displayArtwork
            hiddenIDs.insert(displayArtwork.id)

            for nfo in matchedNFOs { hiddenIDs.insert(nfo.id) }
            for s in allExplicitStems {
                for extra in imagesByStem[s] ?? [] { hiddenIDs.insert(extra.id) }
            }
            if hasNfo {
                for same in sameStemImages { hiddenIDs.insert(same.id) }
                for f in singleFolderImages { hiddenIDs.insert(f.id) }
            }
        }

        let visible = hideMatchedSidecars ? items.filter { !hiddenIDs.contains($0.id) } : items
        return MobileSidecarAnalysis(visibleItems: visible, posterByVideoID: posterByVideoID, hiddenCount: hiddenIDs.count)
    }

    private static func preferredImage(_ candidates: [Entry]) -> Entry? {
        guard !candidates.isEmpty else { return nil }
        let order = ["jpg", "jpeg", "webp", "png", "avif", "heic"]
        return candidates.min { a, b in
            let ia = order.firstIndex(of: a.ext) ?? order.count
            let ib = order.firstIndex(of: b.ext) ?? order.count
            return ia < ib
        }
    }

    static func sort(_ items: [Entry], by option: FileSortOption, descending: Bool) -> [Entry] {
        items.sorted { left, right in
            if left.is_dir != right.is_dir { return left.is_dir && !right.is_dir }
            let (a, b) = descending ? (right, left) : (left, right)
            let asc: Bool
            switch option {
            case .name:
                asc = a.name.localizedStandardCompare(b.name) == .orderedAscending
            case .modified:
                asc = (a.modified ?? "") < (b.modified ?? "")
            case .size:
                asc = a.size < b.size
            case .kind:
                asc = (a.category.rawValue, a.ext, a.name) < (b.category.rawValue, b.ext, b.name)
            }
            return asc
        }
    }

    static func ordered(_ raw: [Entry], visible: [Entry], ends: [Int],
                        by option: FileSortOption, descending: Bool) -> [Entry] {
        guard ends.count > 1, ends.last == raw.count else {
            return sort(visible, by: option, descending: descending)
        }
        let ids = Set(visible.map(\.id))
        var start = 0
        var result = [Entry]()
        result.reserveCapacity(visible.count)
        for end in ends {
            guard end >= start, end <= raw.count else {
                return sort(visible, by: option, descending: descending)
            }
            let slice = raw[start..<end].filter { ids.contains($0.id) }
            result += sort(slice, by: option, descending: descending)
            start = end
        }
        return result
    }
}

struct PhotoAssetRecord: Codable, Identifiable, Hashable, Sendable {
    var id: String            // "\(siteID)::\(remotePath)"
    var siteID: String
    var sourcePath: String
    var remotePath: String
    var parentDir: String
    var name: String
    var size: Int64
    var isVideo: Bool
    var isLivePhoto: Bool
    var takenAt: Date
    var modified: String?
    var sign: String?
    var thumb: String?
    var pairedVideoPath: String?
    var pairedVideoSign: String?
    var isFavorite: Bool
    var exif: ExifInfo

    var entry: Entry {
        Entry(name: name, is_dir: false, size: size, modified: modified, sign: sign, thumb: thumb, folder: parentDir, provider: nil)
    }

    var pairedVideoEntry: Entry? {
        guard let p = pairedVideoPath else { return nil }
        let dir = (p as NSString).deletingLastPathComponent
        let n = (p as NSString).lastPathComponent
        return Entry(name: n, is_dir: false, size: 0, modified: modified, sign: pairedVideoSign, thumb: nil, folder: dir.isEmpty ? "/" : dir, provider: nil)
    }
}

// MARK: - OpenList HTTP Client (Supports Both Local 127.0.0.1 and Remote NAS/VPS)

struct Page: Decodable, Sendable {
    var content: [Entry]?
    var rawCount: Int?
    let total: Int
    let provider: String?
    enum CodingKeys: String, CodingKey { case content, total, provider }
    init(content: [Entry]?, total: Int, provider: String? = nil) {
        self.content = content; self.total = total; self.provider = provider
    }
}

struct Reply: Decodable { let code: Int; let message: String?; let data: Page? }
struct LoginData: Decodable { let token: String? }
struct LoginReply: Decodable { let code: Int; let message: String?; let data: LoginData? }
struct SearchPage: Decodable { let content: [SearchItem]?; let total: Int? }
struct SearchResults {
    let items: [Entry]
    let nextPage: Int?

    init(previous: [Entry], page: Int, received: [Entry], total: Int?) {
        var rows = page == 1 ? [] : previous
        var seen = Set(rows.map(\.id))
        let oldCount = rows.count
        rows.append(contentsOf: received.filter { seen.insert($0.id).inserted })
        let complete = total.map { $0 > 0 && rows.count >= $0 } ?? false
        nextPage = rows.count > oldCount && !complete ? page + 1 : nil
        items = rows
    }
}

struct SearchItem: Decodable { let parent: String; let name: String; let is_dir: Bool; let size: Int64 }
struct SearchReply: Decodable { let code: Int; let message: String?; let data: SearchPage? }
struct GetItemReply: Decodable { let code: Int; let message: String?; let data: Entry? }

struct DriveError: LocalizedError, Sendable {
    let text: String
    init(_ message: String) { text = message }
    var errorDescription: String? { text }
}

struct Drive: Sendable {
    let siteID: String
    let siteName: String
    let isLocal: Bool
    let base: URL
    let token: String

    init(base: URL, token: String, siteID: String = "local-openlist", siteName: String = "本机 OpenList", isLocal: Bool = true) {
        self.base = base
        self.token = token
        self.siteID = siteID
        self.siteName = siteName
        self.isLocal = isLocal
    }

    static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.urlCache = nil
        c.httpMaximumConnectionsPerHost = 6
        c.timeoutIntervalForRequest = 30
        c.timeoutIntervalForResource = 0
        return URLSession(configuration: c, delegate: LocalOnly(), delegateQueue: nil)
    }()

    static let remoteSession: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.urlCache = nil
        c.httpMaximumConnectionsPerHost = 6
        c.timeoutIntervalForRequest = 30
        c.timeoutIntervalForResource = 0
        return URLSession(configuration: c)
    }()

    private var activeSession: URLSession { isLocal ? Self.session : Self.remoteSession }

    static func loginRemote(base: URL, username: String, password: String) async throws -> String {
        var req = URLRequest(url: base.appendingPathComponent("api/auth/login"))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: ["username": username, "password": password])
        let (bytes, _) = try await remoteSession.data(for: req)
        let res = try JSONDecoder().decode(LoginReply.self, from: bytes)
        guard res.code == 200, let tok = res.data?.token, !tok.isEmpty else {
            throw DriveError(res.message ?? "远程站点登录失败")
        }
        return tok
    }

    func list(_ path: String, page: Int, refresh: Bool = false, indexing: Bool = false) async throws -> Page {
        var r = URLRequest(url: base.appendingPathComponent("api/fs/list"))
        r.httpMethod = "POST"
        if indexing { r.timeoutInterval = 100 }
        if !token.isEmpty { r.setValue(token, forHTTPHeaderField: "Authorization") }
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        r.httpBody = try JSONSerialization.data(withJSONObject: ["path": path, "page": page, "per_page": 100, "refresh": refresh, "password": ""])
        let (bytes, _) = try await activeSession.data(for: r)
        let res = try JSONDecoder().decode(Reply.self, from: bytes)
        guard res.code == 200, var page = res.data else { throw DriveError(res.message ?? "目录读取失败") }
        var items = page.content ?? []
        for i in items.indices {
            items[i].folder = path
            if items[i].provider == nil { items[i].provider = page.provider }
        }
        page.rawCount = items.count
        page.content = items.filter { !$0.name.isEmpty && ![".", ".."].contains($0.name) && !$0.name.contains("/") }
        return page
    }

    func getItem(_ path: String) async throws -> Entry {
        var r = URLRequest(url: base.appendingPathComponent("api/fs/get"))
        r.httpMethod = "POST"
        if !token.isEmpty { r.setValue(token, forHTTPHeaderField: "Authorization") }
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        r.httpBody = try JSONSerialization.data(withJSONObject: ["path": path, "password": ""])
        let (bytes, _) = try await activeSession.data(for: r)
        let res = try JSONDecoder().decode(GetItemReply.self, from: bytes)
        guard res.code == 200, var item = res.data else { throw DriveError(res.message ?? "获取文件信息失败") }
        let parent = (path as NSString).deletingLastPathComponent
        item.folder = parent.isEmpty ? "/" : parent
        return item
    }

    func search(parent: String, keywords: String, page: Int) async throws -> (items: [Entry], total: Int?) {
        var r = URLRequest(url: base.appendingPathComponent("api/fs/search"))
        r.httpMethod = "POST"
        if !token.isEmpty { r.setValue(token, forHTTPHeaderField: "Authorization") }
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        r.httpBody = try JSONSerialization.data(withJSONObject: ["parent": parent, "keywords": keywords, "scope": 0, "page": page, "per_page": 100, "password": ""])
        let (bytes, _) = try await activeSession.data(for: r)
        let res = try JSONDecoder().decode(SearchReply.self, from: bytes)
        guard res.code == 200 else { throw DriveError(res.message ?? "搜索失败") }
        let items = (res.data?.content ?? []).map {
            Entry(name: $0.name, is_dir: $0.is_dir, size: $0.size, modified: nil, sign: nil, thumb: nil, folder: $0.parent.isEmpty ? "/" : $0.parent, provider: nil)
        }
        return (items, res.data?.total)
    }

    private struct GenericReply: Decodable { let code: Int; let message: String? }

    func copy(srcDir: String, dstDir: String, names: [String]) async throws {
        guard !names.isEmpty else { return }
        var r = URLRequest(url: base.appendingPathComponent("api/fs/copy"))
        r.httpMethod = "POST"
        if !token.isEmpty { r.setValue(token, forHTTPHeaderField: "Authorization") }
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        r.httpBody = try JSONSerialization.data(withJSONObject: ["src_dir": srcDir, "dst_dir": dstDir, "names": names])
        let (bytes, _) = try await activeSession.data(for: r)
        let res = try JSONDecoder().decode(GenericReply.self, from: bytes)
        guard res.code == 200 else { throw DriveError(res.message ?? "复制失败") }
    }

    func move(srcDir: String, dstDir: String, names: [String]) async throws {
        guard !names.isEmpty else { return }
        var r = URLRequest(url: base.appendingPathComponent("api/fs/move"))
        r.httpMethod = "POST"
        if !token.isEmpty { r.setValue(token, forHTTPHeaderField: "Authorization") }
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        r.httpBody = try JSONSerialization.data(withJSONObject: ["src_dir": srcDir, "dst_dir": dstDir, "names": names])
        let (bytes, _) = try await activeSession.data(for: r)
        let res = try JSONDecoder().decode(GenericReply.self, from: bytes)
        guard res.code == 200 else { throw DriveError(res.message ?? "移动失败") }
    }

    func remove(dir: String, names: [String]) async throws {
        guard !names.isEmpty else { return }
        var r = URLRequest(url: base.appendingPathComponent("api/fs/remove"))
        r.httpMethod = "POST"
        if !token.isEmpty { r.setValue(token, forHTTPHeaderField: "Authorization") }
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        r.httpBody = try JSONSerialization.data(withJSONObject: ["dir": dir, "names": names])
        let (bytes, _) = try await activeSession.data(for: r)
        let res = try JSONDecoder().decode(GenericReply.self, from: bytes)
        guard res.code == 200 else { throw DriveError(res.message ?? "删除失败") }
    }

    func makeDirectory(path: String) async throws {
        var r = URLRequest(url: base.appendingPathComponent("api/fs/mkdir"))
        r.httpMethod = "POST"
        if !token.isEmpty { r.setValue(token, forHTTPHeaderField: "Authorization") }
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        r.httpBody = try JSONSerialization.data(withJSONObject: ["path": path])
        let (bytes, _) = try await activeSession.data(for: r)
        let res = try JSONDecoder().decode(GenericReply.self, from: bytes)
        guard res.code == 200 else { throw DriveError(res.message ?? "新建文件夹失败") }
    }

    /// Streams a local file directly to OpenList via `PUT /api/fs/put` (zero full-file RAM buffering).
    func uploadFile(localURL: URL, toDir: String, remoteName: String? = nil, progress: @escaping @Sendable (Double) -> Void) async throws {
        let accessed = localURL.startAccessingSecurityScopedResource()
        defer { if accessed { localURL.stopAccessingSecurityScopedResource() } }

        let fileName = (remoteName?.isEmpty == false ? remoteName! : localURL.lastPathComponent)
            .replacingOccurrences(of: "/", with: "_")
        let cleanDir = toDir == "/" ? "" : (toDir.hasSuffix("/") ? String(toDir.dropLast()) : toDir)
        let targetPath = "\(cleanDir)/\(fileName)"
        let encodedPath = targetPath.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? targetPath

        let fileSize = (try? FileManager.default.attributesOfItem(atPath: localURL.path)[.size] as? Int64) ?? 0
        var req = URLRequest(url: base.appendingPathComponent("api/fs/put"))
        req.httpMethod = "PUT"
        if !token.isEmpty { req.setValue(token, forHTTPHeaderField: "Authorization") }
        req.setValue(encodedPath, forHTTPHeaderField: "File-Path")
        req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        req.setValue("true", forHTTPHeaderField: "As-Task")
        if fileSize > 0 { req.setValue(String(fileSize), forHTTPHeaderField: "Content-Length") }
        req.timeoutInterval = 0

        progress(0.05)
        let (bytes, resp) = try await activeSession.upload(for: req, fromFile: localURL)
        if let http = resp as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw DriveError("上传失败（HTTP \(http.statusCode)）")
        }
        let res = try JSONDecoder().decode(GenericReply.self, from: bytes)
        guard res.code == 200 else { throw DriveError(res.message ?? "上传失败") }
        progress(1.0)
    }

    /// Streams any remote file directly to a local file URL with live progress (zero full-file RAM buffering!).
    func downloadToFile(entry: Entry, progress: @escaping @Sendable (Double) -> Void) async throws -> URL {
        let fresh = (try? await getItem(entry.id)) ?? entry
        let url = fresh.proxy(base)
        var req = URLRequest(url: url)
        if !token.isEmpty { req.setValue(token, forHTTPHeaderField: "Authorization") }
        let (bytes, resp) = try await activeSession.bytes(for: req)
        guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw DriveError("下载失败（HTTP \((resp as? HTTPURLResponse)?.statusCode ?? 0)）")
        }
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("OpenListDriveDownloads", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let safeName = fresh.name.replacingOccurrences(of: "/", with: "_")
        let dest = tempDir.appendingPathComponent(safeName)
        try? FileManager.default.removeItem(at: dest)
        FileManager.default.createFile(atPath: dest.path, contents: nil)
        let fh = try FileHandle(forWritingTo: dest)
        defer { try? fh.close() }

        let total = max(fresh.size, http.expectedContentLength)
        var written: Int64 = 0
        var buf = Data()
        buf.reserveCapacity(128 * 1024)
        for try await byte in bytes {
            try Task.checkCancellation()
            buf.append(byte)
            if buf.count >= 128 * 1024 {
                try fh.write(contentsOf: buf)
                written += Int64(buf.count)
                buf.removeAll(keepingCapacity: true)
                if total > 0 { progress(min(1.0, Double(written) / Double(total))) }
            }
        }
        if !buf.isEmpty {
            try fh.write(contentsOf: buf)
            written += Int64(buf.count)
        }
        progress(1.0)
        return dest
    }
}

final class LocalOnly: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

// Each scan step commits one directory page. Do not mistake an interrupted scan for a deletion.
struct Cursor {
    var queue: [String]
    var seen: Set<String>
    var page = 1
    var photos = [String: Entry]()
    var movies = [String: Entry]()
    var count = 0
    init(root: String) { queue = [root]; seen = [root] }
    mutating func accept(_ batch: Page) {
        guard !queue.isEmpty else { return }
        let items = batch.content ?? []
        for item in items {
            if item.is_dir {
                if !item.name.hasPrefix("."), !item.name.hasPrefix("@"), seen.insert(item.id).inserted {
                    queue.append(item.id)
                }
            } else if item.video || item.photo {
                photos[item.id] = item
                if item.liveMotion { movies[item.stem] = item }
            }
        }
        count += items.count
        if items.isEmpty || page * 100 >= batch.total { queue.removeFirst(); page = 1 }
        else { page += 1 }
    }
    var sections: [(String, [Entry])] {
        let paired = Set(photos.values.compactMap { $0.photo ? movies[$0.stem]?.id : nil })
        let groups = Dictionary(grouping: photos.values.filter { !paired.contains($0.id) }, by: \.day)
        return groups.keys.sorted(by: >).map { day in
            (day, groups[day]!.sorted { ($0.modified ?? "", $0.id) > ($1.modified ?? "", $1.id) })
        }
    }
}

func formatByteCount(_ bytes: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: max(0, bytes), countStyle: .file)
}

// Use the current window, including split-screen and an unfolded phone.
struct DriveWindowLayout {
    let width: CGFloat
    let height: CGFloat
    let tablet: Bool
    var sidebar: Bool { tablet ? width >= 820 : (width >= 760 && height >= 520) }
    var photoDensity: Int {
        if width < 360 { return 3 }
        return min(8, max(4, Int(width / (tablet ? 112 : 104))))
    }
    var inspectorWidth: CGFloat { min(328, max(246, width * 0.34)) }
    var inlineInspector: Bool { width >= 690 && height >= 500 }
}

func photoRowSize(width: CGFloat, density: Int, ratios: [CGFloat], gap: CGFloat) -> CGFloat {
    let usable = max(1, width - gap * CGFloat(max(0, ratios.count - 1)))
    let fit = usable / max(0.1, ratios.reduce(0, +))
    return ratios.count == density ? fit : min(fit, width * 1.28 / CGFloat(max(1,density)))
}

enum PhotoTimelineGranularity: String, CaseIterable, Identifiable, Sendable {
    case day = "按日"
    case month = "按月"
    case year = "按年"
    var id: String { rawValue }
}

enum PhotoBrowseMode: String, CaseIterable, Identifiable, Sendable {
    case timeline = "时间轴"
    case folders = "文件夹"
    var id: String { rawValue }
}

enum PhotoFilterKind: String, CaseIterable, Identifiable, Sendable {
    case all = "全部"
    case photos = "照片"
    case videos = "视频"
    case live = "实况"
    case favorites = "收藏"
    var id: String { rawValue }
}

// Group lightweight offsets, not copies of every photo. The snapshot retains
// its own immutable array so a concurrent scan cannot invalidate row indices.
struct AlbumQuery: Equatable, Sendable {
    let revision: Int
    let filter: PhotoFilterKind
    let mode: PhotoBrowseMode
    let period: PhotoTimelineGranularity
    let folder: String?
    let text: String
}

struct AlbumPresentation: Sendable {
    struct Section: Sendable {
        let key: String
        let title: String
        var indices: [Int]
    }
    struct Folder: Sendable {
        let folder: String
        var count: Int
        let cover: PhotoAssetRecord
    }
    var assets: [PhotoAssetRecord] = []
    var sections: [Section] = []
    var folders: [Folder] = []
    var count = 0

    func viewerItems() -> [PhotoAssetRecord] {
        if count == assets.count, !sections.isEmpty {
            var offset = 0
            if sections.allSatisfy({ section in
                defer { offset += section.indices.count }
                return section.indices.first == offset && section.indices.last == offset + section.indices.count - 1
            }) { return assets }
        }
        return sections.flatMap { section in section.indices.map { assets[$0] } }
    }

    static func build(_ rows: [PhotoAssetRecord], _ q: AlbumQuery) async -> Self {
        let needle = q.text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let cal = Calendar(identifier: .gregorian)
        var result = Self(assets: rows)
        var folders: [String: Folder] = [:]
        var days: [Int: [Int]] = [:]
        for (i, item) in rows.enumerated() {
            if i % 256 == 0 && Task.isCancelled { return Self() }
            if q.mode == .folders, let folder = q.folder, item.parentDir != folder { continue }
            switch q.filter {
            case .photos where item.isVideo, .videos where !item.isVideo,
                 .live where !item.isLivePhoto, .favorites where !item.isFavorite: continue
            default: break
            }
            if !needle.isEmpty && !item.name.lowercased().contains(needle)
                && !item.parentDir.lowercased().contains(needle)
                && !(item.exif.cameraSummary ?? "").lowercased().contains(needle) { continue }
            result.count += 1
            if q.mode == .folders && q.folder == nil {
                let path = item.parentDir
                folders[path, default: Folder(folder: path, count: 0, cover: item)].count += 1
                continue
            }
            let date = item.exif.takenAt ?? item.takenAt
            var key = 0
            if date.timeIntervalSince1970 > 0 {
                let c = cal.dateComponents([.year,.month,.day], from: date)
                key = (c.year ?? 0) * 10000
                if q.period != .year { key += (c.month ?? 0) * 100 }
                if q.period == .day { key += c.day ?? 0 }
            }
            days[key, default: []].append(i)
        }
        result.folders = folders.values.sorted { $0.folder < $1.folder }
        result.sections = days.keys.sorted(by: >).map { number in
            let y = number / 10000, m = number / 100 % 100, d = number % 100
            var key = String(format: "%04d", y)
            var title = "\(y)年"
            if m != 0 { key += String(format: "-%02d", m); title += "\(m)月" }
            if d != 0 { key += String(format: "-%02d", d); title += "\(d)日" }
            if number == 0 { key = "0000-00-00"; title = "未知日期" }
            return Section(key: key, title: title, indices: days[number] ?? [])
        }
        return result
    }
}
