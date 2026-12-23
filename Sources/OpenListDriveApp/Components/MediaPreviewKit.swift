import AppKit
import AVFoundation
import AVKit
import CryptoKit
import ImageIO
import OpenListCore
import OpenListSDK
import SwiftUI
import UniformTypeIdentifiers

public enum MediaKind: String, Sendable {
    case folder
    case photo
    case video
    case audio
    case pdf
    case office
    case codeText
    case archive
    case other

    public static func classify(_ item: RemoteFileItem) -> MediaKind {
        if item.isDir { return .folder }
        let ext = (item.name as NSString).pathExtension.lowercased()
        if MediaSidecarMatcher.videoExtensions.contains(ext) {
            return .video
        }
        if MediaSidecarMatcher.imageExtensions.contains(ext) || ext == "heic" || ext == "heif" || ext == "gif" || ext == "svg" {
            return .photo
        }
        switch ext {
        case "aac", "flac", "mp3", "m4a", "wav", "aiff", "alac", "ogg", "opus":
            return .audio
        case "pdf":
            return .pdf
        case "doc", "docx", "xls", "xlsx", "ppt", "pptx", "pages", "numbers", "key", "rtf":
            return .office
        case "txt", "md", "markdown", "json", "yaml", "yml", "xml", "swift", "py", "js", "tsx", "go", "rs", "c", "cpp", "h", "sh", "html", "css", "sql", "log", "toml", "ini", "nfo":
            return .codeText
        case "zip", "tar", "gz", "tgz", "bz2", "xz", "7z", "rar", "dmg":
            return .archive
        default:
            return .other
        }
    }

    public var displayName: String {
        switch self {
        case .folder: return "文件夹"
        case .photo: return "图片"
        case .video: return "视频"
        case .audio: return "音频"
        case .pdf: return "PDF 文档"
        case .office: return "办公文档"
        case .codeText: return "文本 / 代码"
        case .archive: return "压缩包"
        case .other: return "文件"
        }
    }

    public var symbolName: String {
        switch self {
        case .folder: return "folder.fill"
        case .photo: return "photo.fill"
        case .video: return "film.fill"
        case .audio: return "music.note"
        case .pdf: return "doc.richtext.fill"
        case .office: return "doc.text.fill"
        case .codeText: return "chevron.left.forwardslash.chevron.right"
        case .archive: return "doc.zipper"
        case .other: return "doc.fill"
        }
    }

    public var supportsInlineStreamPreview: Bool {
        self == .photo || self == .video || self == .audio
    }
}

/// Resolves crisp, full-resolution native macOS Finder icons via `NSWorkspace.shared.icon(for:)`.
@MainActor
public enum NativeFinderIconProvider {
    private static var cache: [String: NSImage] = [:]

    public static func folderIcon() -> NSImage {
        if let hit = cache["__folder__"] { return hit }
        let img = NSWorkspace.shared.icon(for: .folder)
        img.size = NSSize(width: 128, height: 128)
        cache["__folder__"] = img
        return img
    }

    public static func icon(forName name: String, isDir: Bool) -> NSImage {
        if isDir { return folderIcon() }
        let ext = (name as NSString).pathExtension.lowercased()
        let key = ext.isEmpty ? "__data__" : "ext:\(ext)"
        if let hit = cache[key] { return hit }

        let type = (!ext.isEmpty ? UTType(filenameExtension: ext) : nil) ?? .data
        let img = NSWorkspace.shared.icon(for: type)
        img.size = NSSize(width: 128, height: 128)
        cache[key] = img
        return img
    }

    public static func icon(for item: RemoteFileItem) -> NSImage {
        icon(forName: item.name, isDir: item.isDir)
    }
}

// MARK: - Bundled Universal Media Tools (FFmpeg / FFprobe / mpv)

public enum BundledMediaTools {
    private static let mpvPreferredExtensions: Set<String> = [
        "mkv", "ts", "m2ts", "mts", "flv", "rmvb", "wmv", "avi", "mxf", "vob", "ogv", "webm"
    ]

    private static let subtitleExtensions: Set<String> = ["srt", "ass", "ssa", "vtt"]

    public static var cinemaResourcesDir: URL? {
        Bundle.main.resourceURL?.appendingPathComponent("Cinema", isDirectory: true)
    }

    public static var ffmpegURL: URL? {
        if let dir = cinemaResourcesDir {
            let bundled = dir.appendingPathComponent("ffmpeg/ffmpeg")
            if FileManager.default.isExecutableFile(atPath: bundled.path) { return bundled }
        }
        for path in ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg"] {
            if FileManager.default.isExecutableFile(atPath: path) { return URL(fileURLWithPath: path) }
        }
        return nil
    }

    public static var ffprobeURL: URL? {
        if let dir = cinemaResourcesDir {
            let bundled = dir.appendingPathComponent("ffmpeg/ffprobe")
            if FileManager.default.isExecutableFile(atPath: bundled.path) { return bundled }
        }
        for path in ["/opt/homebrew/bin/ffprobe", "/usr/local/bin/ffprobe"] {
            if FileManager.default.isExecutableFile(atPath: path) { return URL(fileURLWithPath: path) }
        }
        return nil
    }

    public static var mpvURL: URL? {
        if let dir = cinemaResourcesDir {
            let pathFile = dir.appendingPathComponent("player-path.txt")
            if let rel = try? String(contentsOf: pathFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
               !rel.isEmpty {
                let exe = dir.appendingPathComponent(rel)
                if FileManager.default.isExecutableFile(atPath: exe.path) { return exe }
            }
            let direct = dir.appendingPathComponent("mpv.app/Contents/MacOS/mpv")
            if FileManager.default.isExecutableFile(atPath: direct.path) { return direct }
        }
        for path in ["/opt/homebrew/bin/mpv", "/usr/local/bin/mpv"] {
            if FileManager.default.isExecutableFile(atPath: path) { return URL(fileURLWithPath: path) }
        }
        return nil
    }

    public static func shouldPreferMpv(fileName: String) -> Bool {
        let ext = (fileName as NSString).pathExtension.lowercased()
        return mpvPreferredExtensions.contains(ext)
    }

    public static func collectSiblingSubtitleURLs(
        for item: RemoteFileItem,
        siblings: [RemoteFileItem],
        client: OpenListClient
    ) -> [URL] {
        let stem = (item.name as NSString).deletingPathExtension.lowercased()
        guard !stem.isEmpty else { return [] }
        var urls: [URL] = []
        for s in siblings where !s.isDir {
            let ext = (s.name as NSString).pathExtension.lowercased()
            guard subtitleExtensions.contains(ext) else { continue }
            if s.name.lowercased().hasPrefix(stem + "."),
               let u = client.proxyStreamURL(for: s.path, sign: s.sign) {
                urls.append(u)
                if urls.count >= 12 { break }
            }
        }
        return urls
    }

    public static let browserUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"

    @discardableResult
    public static func launchMpv(
        streamURL: URL,
        title: String,
        subtitleURLs: [URL] = [],
        startFullscreen: Bool = false
    ) -> Bool {
        guard let exe = mpvURL else { return false }
        let proc = Process()
        proc.executableURL = exe
        var args: [String] = []
        if let uiDir = cinemaResourcesDir?.appendingPathComponent("ui"),
           FileManager.default.fileExists(atPath: uiDir.path) {
            args.append("--config-dir=\(uiDir.path)")
            args.append("--osc=no")
        } else {
            args.append("--no-config")
        }
        let cleanTitle = title.replacingOccurrences(of: "\n", with: " ").prefix(180)
        args.append(contentsOf: [
            "--no-terminal",
            "--force-window=immediate",
            "--autofit=85%x85%",
            "--hwdec=auto-safe",
            "--force-media-title=\(cleanTitle)",
            "--sub-auto=no",
            "--ytdl=no",
            "--slang=zh,chi,zho,chs,eng",
            "--alang=zh,chi,zho,jpn,eng",
            "--cache=yes",
            "--cache-secs=20",
            "--demuxer-readahead-secs=15",
            "--demuxer-max-bytes=64MiB",
            "--demuxer-lavf-probesize=1048576",
            "--demuxer-lavf-analyzeduration=1.5",
            "--network-timeout=15",
            "--user-agent=\(browserUserAgent)",
            "--stream-lavf-o=reconnect=1,reconnect_streamed=1,reconnect_delay_max=2"
        ])
        if startFullscreen { args.append("--fs=yes") }
        for sub in subtitleURLs {
            args.append("--sub-file=\(sub.absoluteString)")
        }
        args.append("--")
        args.append(streamURL.absoluteString)
        proc.arguments = args
        if let dir = cinemaResourcesDir { proc.currentDirectoryURL = dir }
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
            return true
        } catch {
            return false
        }
    }

    public static func formatDuration(_ seconds: Double) -> String? {
        guard seconds.isFinite && seconds >= 1 else { return nil }
        let total = Int(seconds.rounded())
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 { return String(format: "%d:%02d:%02d", h, m, s) }
        return String(format: "%02d:%02d", m, s)
    }
}

// MARK: - Media Cover + Video Metadata Cache (FFmpeg + AVFoundation + Disk Cache)

public struct MediaCoverMeta: Codable, Sendable, Hashable {
    public var durationText: String?
    public var resolutionText: String?
    public var durationSeconds: Double?
    public var width: Int?
    public var height: Int?
    public var videoCodec: String?
    public var audioCodec: String?
    public var audioChannels: Int?

    public init(
        durationText: String? = nil,
        resolutionText: String? = nil,
        durationSeconds: Double? = nil,
        width: Int? = nil,
        height: Int? = nil,
        videoCodec: String? = nil,
        audioCodec: String? = nil,
        audioChannels: Int? = nil
    ) {
        self.durationText = durationText
        self.resolutionText = resolutionText
        self.durationSeconds = durationSeconds
        self.width = width
        self.height = height
        self.videoCodec = videoCodec
        self.audioCodec = audioCodec
        self.audioChannels = audioChannels
    }
}

public final class MediaCoverEntry: NSObject {
    public let image: NSImage
    public let meta: MediaCoverMeta
    public init(image: NSImage, meta: MediaCoverMeta = MediaCoverMeta()) {
        self.image = image
        self.meta = meta
    }
}

@MainActor
public final class MediaCoverCache {
    public static let shared = MediaCoverCache()

    private let cache = NSCache<NSString, MediaCoverEntry>()
    private var failedUntil: [String: Date] = [:]
    private var activeImageJobs = 0
    private var activeVideoFrameJobs = 0
    public var generation = UUID()
    public var navigationEpoch: Int = 0

    private let diskCacheDir: URL

    private init() {
        cache.countLimit = 450
        cache.totalCostLimit = 128 * 1024 * 1024
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        diskCacheDir = caches.appendingPathComponent("OpenListDrive/MediaCovers", isDirectory: true)
        try? FileManager.default.createDirectory(at: diskCacheDir, withIntermediateDirectories: true)
    }

    public func reset() {
        cache.removeAllObjects()
        failedUntil.removeAll()
        generation = UUID()
        navigationEpoch &+= 1
    }

    public func cancelPendingForNavigation() {
        navigationEpoch &+= 1
    }

    private func diskPaths(forKey key: String) -> (img: URL, meta: URL) {
        let hex = SHA256.hash(data: Data(key.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
        return (
            diskCacheDir.appendingPathComponent("\(hex).jpg"),
            diskCacheDir.appendingPathComponent("\(hex).json")
        )
    }

    public func seedVideoCover(for item: RemoteFileItem, cgImage: CGImage, jpegData: Data, meta: MediaCoverMeta) {
        let rawKey = "vid2|\(item.path)|\(item.size)|\(item.modified?.timeIntervalSince1970 ?? 0)"
        let cacheKey = rawKey as NSString
        let image = NSImage(cgImage: cgImage, size: .zero)
        let entry = MediaCoverEntry(image: image, meta: meta)
        cache.setObject(entry, forKey: cacheKey, cost: cgImage.bytesPerRow * cgImage.height)
        let paths = diskPaths(forKey: rawKey)
        try? jpegData.write(to: paths.img, options: .atomic)
        if let metaBytes = try? JSONEncoder().encode(meta) {
            try? metaBytes.write(to: paths.meta, options: .atomic)
        }
    }

    public func loadCoverEntry(
        for item: RemoteFileItem,
        overridePoster: RemoteFileItem? = nil,
        hasSiblingNfo: Bool = false,
        canWriteDirectory: Bool = false,
        client: OpenListClient,
        database: MetadataDatabase? = nil,
        siteID: UUID? = nil,
        allowVideoFrameFallback: Bool = true
    ) async -> MediaCoverEntry? {
        // 1. Paired same-stem Poster/Thumb -> load ONLY the lightweight poster image (ZERO video frame probing!)
        if let poster = overridePoster {
            return await loadLightweightImage(for: poster, client: client)
        }

        let kind = MediaKind.classify(item)

        // 2. Folder: server thumb or zero-network SQLite cached poster
        if kind == .folder {
            if !item.thumb.isEmpty {
                return await loadLightweightImage(for: item, client: client)
            }
            if let database, let siteID,
               let indexedPoster = try? await database.findFolderPosterInIndex(siteID: siteID, folderPath: item.path) {
                return await loadLightweightImage(for: indexedPoster, client: client)
            }
            return nil
        }

        // 3. Photo or server-provided thumb
        if kind == .photo || (!item.thumb.isEmpty && kind != .video) {
            return await loadLightweightImage(for: item, client: client)
        }

        // 4. Video without paired poster: extract crisp 16:9 frame + duration + resolution via FFmpeg/AVFoundation (disk cached!)
        if kind == .video {
            if allowVideoFrameFallback {
                if let entry = await loadVideoSnapshot(
                    for: item,
                    hasSiblingNfo: hasSiblingNfo,
                    canWriteDirectory: canWriteDirectory,
                    client: client,
                    database: database,
                    siteID: siteID
                ) {
                    return entry
                }
            }
            if !item.thumb.isEmpty, let serverThumb = await loadLightweightImage(for: item, client: client) {
                return serverThumb
            }
        }

        return nil
    }

    public func loadCover(
        for item: RemoteFileItem,
        overridePoster: RemoteFileItem? = nil,
        client: OpenListClient,
        database: MetadataDatabase? = nil,
        siteID: UUID? = nil,
        allowVideoFrameFallback: Bool = true
    ) async -> NSImage? {
        await loadCoverEntry(
            for: item,
            overridePoster: overridePoster,
            client: client,
            database: database,
            siteID: siteID,
            allowVideoFrameFallback: allowVideoFrameFallback
        )?.image
    }

    private func loadLightweightImage(for item: RemoteFileItem, client: OpenListClient) async -> MediaCoverEntry? {
        let rawKey = "img|\(item.path)|\(item.size)|\(item.modified?.timeIntervalSince1970 ?? 0)"
        let cacheKey = rawKey as NSString
        if let hit = cache.object(forKey: cacheKey) { return hit }
        if let until = failedUntil[rawKey], until > Date() { return nil }

        let paths = diskPaths(forKey: rawKey)
        if let data = try? Data(contentsOf: paths.img), let diskImg = NSImage(data: data) {
            let entry = MediaCoverEntry(image: diskImg)
            cache.setObject(entry, forKey: cacheKey, cost: data.count * 3)
            return entry
        }

        let startEpoch = navigationEpoch
        let currentGen = generation
        while activeImageJobs >= 4 && !Task.isCancelled && startEpoch == navigationEpoch {
            try? await Task.sleep(nanoseconds: 40_000_000)
        }
        guard !Task.isCancelled, startEpoch == navigationEpoch, currentGen == generation else { return nil }

        activeImageJobs += 1
        defer { activeImageJobs -= 1 }

        var cgImage: CGImage?
        if !item.thumb.isEmpty, let thumbURL = URL(string: item.thumb, relativeTo: client.baseURL) {
            cgImage = try? await Self.loadImageThumbnail(from: thumbURL, maxPixels: 560, maxBytes: 4 * 1024 * 1024)
        }
        if cgImage == nil,
           !item.isDir,
           item.size <= 16 * 1024 * 1024,
           let streamURL = client.proxyStreamURL(for: item.path, sign: item.sign) {
            cgImage = try? await Self.loadImageThumbnail(from: streamURL, maxPixels: 560, maxBytes: 16 * 1024 * 1024)
        }

        guard let cg = cgImage, !Task.isCancelled, currentGen == generation else {
            failedUntil[rawKey] = Date().addingTimeInterval(60)
            return nil
        }
        let image = NSImage(cgImage: cg, size: .zero)
        let entry = MediaCoverEntry(image: image)
        cache.setObject(entry, forKey: cacheKey, cost: cg.bytesPerRow * cg.height)
        Self.writeJPEGToDisk(cg, to: paths.img)
        return entry
    }

    private func loadVideoSnapshot(
        for item: RemoteFileItem,
        hasSiblingNfo: Bool,
        canWriteDirectory: Bool,
        client: OpenListClient,
        database: MetadataDatabase?,
        siteID: UUID?
    ) async -> MediaCoverEntry? {
        let rawKey = "vid2|\(item.path)|\(item.size)|\(item.modified?.timeIntervalSince1970 ?? 0)"
        let cacheKey = rawKey as NSString
        if let hit = cache.object(forKey: cacheKey) { return hit }
        if let until = failedUntil[rawKey], until > Date() { return nil }

        let paths = diskPaths(forKey: rawKey)
        if let data = try? Data(contentsOf: paths.img), let diskImg = NSImage(data: data) {
            let meta = (try? JSONDecoder().decode(MediaCoverMeta.self, from: Data(contentsOf: paths.meta))) ?? MediaCoverMeta()
            let entry = MediaCoverEntry(image: diskImg, meta: meta)
            cache.setObject(entry, forKey: cacheKey, cost: data.count * 3)
            if let siteID, canWriteDirectory {
                MediaSidecarGeneratorService.shared.enqueueAutoWriteback(
                    siteID: siteID,
                    dirPath: item.parentPath,
                    video: item,
                    missingPoster: true,
                    missingNfo: !hasSiblingNfo,
                    jpegData: data,
                    meta: meta,
                    client: client,
                    database: database,
                    canWrite: canWriteDirectory
                )
            }
            return entry
        }

        let startEpoch = navigationEpoch
        let currentGen = generation
        while activeVideoFrameJobs >= 3 && !Task.isCancelled && startEpoch == navigationEpoch {
            try? await Task.sleep(nanoseconds: 70_000_000)
        }
        guard !Task.isCancelled, startEpoch == navigationEpoch, currentGen == generation else { return nil }

        activeVideoFrameJobs += 1
        MediaSidecarGeneratorService.shared.beginFFmpegProbe(fileName: item.name)
        defer {
            activeVideoFrameJobs -= 1
            MediaSidecarGeneratorService.shared.endFFmpegProbe()
        }

        // Resolve proxy URL (fetch sign once if missing so Quark/Crypt/115 work!)
        var sign = item.sign
        if sign.isEmpty, let full = try? await client.getItem(path: item.path) {
            sign = full.sign
        }
        guard let streamURL = client.proxyStreamURL(for: item.path, sign: sign) else {
            failedUntil[rawKey] = Date().addingTimeInterval(60)
            return nil
        }

        // Prefer bundled FFmpeg/FFprobe (handles Quark, MKV, AVI, HEVC, Crypt, all formats!), fallback to AVFoundation
        var extracted: (cg: CGImage, jpegData: Data, meta: MediaCoverMeta)? = await Task.detached(priority: .utility) {
            Self.extractVideoFrameAndMetadata(url: streamURL)
        }.value

        if extracted == nil, let av = try? await Self.extractVideoWithAVFoundation(from: streamURL) {
            let rep = NSBitmapImageRep(cgImage: av.cg)
            if let jpg = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.84]) {
                extracted = (av.cg, jpg, av.meta)
            }
        }

        guard let result = extracted, !Task.isCancelled, currentGen == generation else {
            failedUntil[rawKey] = Date().addingTimeInterval(60)
            return nil
        }

        let image = NSImage(cgImage: result.cg, size: .zero)
        let entry = MediaCoverEntry(image: image, meta: result.meta)
        cache.setObject(entry, forKey: cacheKey, cost: result.cg.bytesPerRow * result.cg.height)
        try? result.jpegData.write(to: paths.img, options: .atomic)
        if let metaBytes = try? JSONEncoder().encode(result.meta) {
            try? metaBytes.write(to: paths.meta, options: .atomic)
        }

        // Auto-generate & upload `<stem>-poster.jpg` + `<stem>.nfo` back to cloud when writable!
        if let siteID, canWriteDirectory {
            MediaSidecarGeneratorService.shared.enqueueAutoWriteback(
                siteID: siteID,
                dirPath: item.parentPath,
                video: item,
                missingPoster: true,
                missingNfo: !hasSiblingNfo,
                jpegData: result.jpegData,
                meta: result.meta,
                client: client,
                database: database,
                canWrite: canWriteDirectory
            )
        }

        return entry
    }

    private nonisolated static func writeJPEGToDisk(_ cg: CGImage, to url: URL) {
        let rep = NSBitmapImageRep(cgImage: cg)
        if let jpg = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.80]) {
            try? jpg.write(to: url, options: .atomic)
        }
    }

    /// Extracts a crisp 16:9 JPEG video frame + full technical metadata (duration, resolution, codecs)
    /// using bundled Jellyfin FFmpeg / FFprobe with browser User-Agent + HTTP reconnect for Quark/Tianyi/Crypt reliability.
    public nonisolated static func extractVideoFrameAndMetadata(url: URL) -> (cg: CGImage, jpegData: Data, meta: MediaCoverMeta)? {
        guard let ffmpeg = BundledMediaTools.ffmpegURL else { return nil }
        var meta = MediaCoverMeta()
        let ua = BundledMediaTools.browserUserAgent

        // 1. Probe duration, resolution & codecs with ffprobe (12s timeout)
        if let ffprobe = BundledMediaTools.ffprobeURL {
            let p = Process()
            p.executableURL = ffprobe
            p.arguments = [
                "-v", "error",
                "-user_agent", ua,
                "-rw_timeout", "12000000",
                "-show_entries", "stream=codec_type,codec_name,width,height,channels:format=duration",
                "-of", "json",
                url.absoluteString
            ]
            let out = Pipe()
            p.standardOutput = out
            p.standardError = FileHandle.nullDevice
            if (try? p.run()) != nil {
                let deadline = Date().addingTimeInterval(12)
                while p.isRunning && Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
                if p.isRunning { p.terminate() }
                let data = out.fileHandleForReading.readDataToEndOfFile()
                if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    if let fmt = obj["format"] as? [String: Any],
                       let durStr = fmt["duration"] as? String,
                       let dur = Double(durStr), dur.isFinite, dur > 0 {
                        meta.durationSeconds = dur
                        meta.durationText = BundledMediaTools.formatDuration(dur)
                    }
                    if let streams = obj["streams"] as? [[String: Any]] {
                        for st in streams {
                            let stype = (st["codec_type"] as? String)?.lowercased()
                            if stype == "video", meta.width == nil {
                                if let w = st["width"] as? Int, let h = st["height"] as? Int, w > 0, h > 0 {
                                    meta.width = w
                                    meta.height = h
                                    meta.resolutionText = "\(w) × \(h)"
                                }
                                if let c = st["codec_name"] as? String, !c.isEmpty {
                                    meta.videoCodec = c
                                }
                            } else if stype == "audio", meta.audioCodec == nil {
                                if let c = st["codec_name"] as? String, !c.isEmpty {
                                    meta.audioCodec = c
                                }
                                if let ch = st["channels"] as? Int, ch > 0 {
                                    meta.audioChannels = ch
                                }
                            }
                        }
                    }
                }
            }
        }

        // 2. Smart seek candidates: ~12% into video (clamped 3..25s), then 1s fast seek, then post-input 0s decode fallback
        let smartSeek: String = {
            if let d = meta.durationSeconds, d > 10 {
                return String(format: "%.1f", min(max(d * 0.12, 3.0), 25.0))
            }
            return "4.0"
        }()

        let attempts: [(fastSeek: String?, postSeek: String?)] = [
            (smartSeek, nil),
            ("1.0", nil),
            (nil, "0.5")
        ]

        for attempt in attempts {
            let p = Process()
            p.executableURL = ffmpeg
            var args: [String] = [
                "-hide_banner", "-loglevel", "error",
                "-user_agent", ua,
                "-reconnect", "1",
                "-reconnect_streamed", "1",
                "-reconnect_delay_max", "2",
                "-rw_timeout", "18000000"
            ]
            if let fast = attempt.fastSeek {
                args.append(contentsOf: ["-ss", fast])
            }
            args.append(contentsOf: ["-i", url.absoluteString])
            if let post = attempt.postSeek {
                args.append(contentsOf: ["-ss", post])
            }
            args.append(contentsOf: [
                "-frames:v", "1",
                "-vf", "scale=640:-2:force_original_aspect_ratio=decrease",
                "-q:v", "3",
                "-f", "image2pipe",
                "-vcodec", "mjpeg",
                "pipe:1"
            ])
            p.arguments = args

            let out = Pipe()
            p.standardOutput = out
            p.standardError = FileHandle.nullDevice
            guard (try? p.run()) != nil else { continue }
            let deadline = Date().addingTimeInterval(18)
            while p.isRunning && Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
            if p.isRunning { p.terminate() }
            let data = out.fileHandleForReading.readDataToEndOfFile()
            if data.count > 256,
               let src = CGImageSourceCreateWithData(data as CFData, nil),
               let cg = CGImageSourceCreateImageAtIndex(src, 0, nil) {
                return (cg, data, meta)
            }
        }
        return nil
    }

    public nonisolated static func loadImageThumbnail(from url: URL, maxPixels: Int, maxBytes: Int) async throws -> CGImage {
        var req = URLRequest(url: url)
        req.timeoutInterval = 14
        let (data, response) = try await URLSession.shared.data(for: req)
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse, [200, 206].contains(http.statusCode), data.count <= maxBytes else {
            throw OpenListError.networkError("缩略图下载失败")
        }
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else {
            throw OpenListError.decodingError("无法读取图片")
        }
        let primary = CGImageSourceGetPrimaryImageIndex(source)
        let index = primary < CGImageSourceGetCount(source) ? primary : 0
        guard let cg = CGImageSourceCreateThumbnailAtIndex(source, index, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixels,
                kCGImageSourceShouldCacheImmediately: true
              ] as CFDictionary) else {
            throw OpenListError.decodingError("无法解码图片缩略图")
        }
        return cg
    }

    public nonisolated static func extractVideoWithAVFoundation(from url: URL) async throws -> (cg: CGImage, meta: MediaCoverMeta) {
        let asset = AVURLAsset(url: url)
        var meta = MediaCoverMeta()
        if let dur = try? await asset.load(.duration) {
            meta.durationText = BundledMediaTools.formatDuration(dur.seconds)
        }
        if let track = try? await asset.loadTracks(withMediaType: .video).first,
           let nat = try? await track.load(.naturalSize), nat.width > 0, nat.height > 0 {
            meta.resolutionText = "\(Int(abs(nat.width))) × \(Int(abs(nat.height)))"
        }
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 520, height: 340)
        let cg: CGImage
        do {
            cg = try await generator.image(at: CMTime(seconds: 5, preferredTimescale: 600)).image
        } catch {
            cg = try await generator.image(at: .zero).image
        }
        return (cg, meta)
    }
}

// MARK: - Media Thumbnail Renderer (Cinema-Style 16:9 Widescreen Cards + Compact List Mode)

struct MediaThumbnailView: View {
    let item: RemoteFileItem
    let overridePoster: RemoteFileItem?
    let hasSiblingNfo: Bool
    let canWriteDirectory: Bool
    let client: OpenListClient?
    let database: MetadataDatabase?
    let siteID: UUID?
    let allowVideoFrameFallback: Bool
    let large: Bool
    var onMetaLoaded: ((MediaCoverMeta) -> Void)? = nil

    @ViewState private var entry: MediaCoverEntry?

    init(
        item: RemoteFileItem,
        overridePoster: RemoteFileItem? = nil,
        hasSiblingNfo: Bool = false,
        canWriteDirectory: Bool = false,
        client: OpenListClient?,
        database: MetadataDatabase? = nil,
        siteID: UUID? = nil,
        allowVideoFrameFallback: Bool = true,
        large: Bool,
        onMetaLoaded: ((MediaCoverMeta) -> Void)? = nil
    ) {
        self.item = item
        self.overridePoster = overridePoster
        self.hasSiblingNfo = hasSiblingNfo
        self.canWriteDirectory = canWriteDirectory
        self.client = client
        self.database = database
        self.siteID = siteID
        self.allowVideoFrameFallback = allowVideoFrameFallback
        self.large = large
        self.onMetaLoaded = onMetaLoaded
    }

    var body: some View {
        let kind = MediaKind.classify(item)
        Group {
            if large {
                widescreenCard(kind: kind)
            } else {
                compactListIcon(kind: kind)
            }
        }
        .task(id: "\(item.path)|\(overridePoster?.path ?? "")|\(item.size)|\(MediaCoverCache.shared.generation.uuidString)") {
            entry = nil
            guard let client else { return }
            try? await Task.sleep(nanoseconds: 25_000_000)
            guard !Task.isCancelled else { return }
            let loaded = await MediaCoverCache.shared.loadCoverEntry(
                for: item,
                overridePoster: overridePoster,
                hasSiblingNfo: hasSiblingNfo,
                canWriteDirectory: canWriteDirectory,
                client: client,
                database: database,
                siteID: siteID,
                allowVideoFrameFallback: allowVideoFrameFallback
            )
            entry = loaded
            if let meta = loaded?.meta {
                onMetaLoaded?(meta)
            }
        }
    }

    /// Strictly geometry-locked 16:9 widescreen card:
    /// `Color.clear.aspectRatio(16/9, contentMode: .fit)` defines the EXACT layout frame;
    /// images live inside `.overlay { GeometryReader { ... } }` so portrait/tall images NEVER expand or distort grid alignment!
    @ViewBuilder
    private func widescreenCard(kind: MediaKind) -> some View {
        Color.clear
            .aspectRatio(16.0 / 9.0, contentMode: .fit)
            .background(kind == .video ? Color.black.opacity(0.88) : Color.primary.opacity(0.045))
            .overlay {
                if let loaded = entry {
                    GeometryReader { geo in
                        Image(nsImage: loaded.image)
                            .resizable()
                            .interpolation(.high)
                            .scaledToFill()
                            .frame(width: geo.size.width, height: geo.size.height, alignment: .center)
                            .clipped()
                    }
                } else if kind == .video {
                    VStack(spacing: 6) {
                        Image(systemName: "play.rectangle.fill")
                            .font(.system(size: 34))
                            .foregroundStyle(.white.opacity(0.72))
                        Text((item.name as NSString).pathExtension.uppercased())
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.white.opacity(0.55))
                    }
                } else {
                    let nativeIcon = NativeFinderIconProvider.icon(for: item)
                    Image(nsImage: nativeIcon)
                        .resizable()
                        .interpolation(.high)
                        .scaledToFit()
                        .frame(width: item.isDir ? 74 : 64, height: item.isDir ? 74 : 64)
                        .shadow(color: .black.opacity(0.10), radius: 5, x: 0, y: 2)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.75)
            )
            .overlay(alignment: .bottomTrailing) {
                if kind == .video {
                    let badge = entry?.meta.durationText
                    HStack(spacing: 4) {
                        if badge == nil {
                            Image(systemName: "play.fill").font(.system(size: 9, weight: .bold))
                        }
                        Text(badge ?? (item.name as NSString).pathExtension.uppercased())
                            .font(.caption2.monospacedDigit().weight(.semibold))
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(Color.black.opacity(0.72), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                    .padding(7)
                } else if kind == .folder && entry != nil {
                    Image(systemName: "folder.fill")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(5)
                        .background(Color.black.opacity(0.65), in: Circle())
                        .padding(7)
                }
            }
    }

    @ViewBuilder
    private func compactListIcon(kind: MediaKind) -> some View {
        ZStack {
            if let loaded = entry {
                Image(nsImage: loaded.image)
                    .resizable()
                    .scaledToFill()
                    .frame(width: 44, height: 28)
                    .clipped()
                    .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
            } else {
                Image(nsImage: NativeFinderIconProvider.icon(for: item))
                    .resizable()
                    .interpolation(.high)
                    .scaledToFit()
                    .frame(width: 26, height: 26)
            }
        }
        .frame(width: 44, height: 28)
    }
}

// MARK: - Reusable Native Fullscreen AVPlayerView & Continuous Zoomable Image Canvas

/// Wraps AppKit's `AVPlayerView` with native fullscreen toggle button, PiP, floating transport controls,
/// and playback speed menu — vastly superior to SwiftUI `VideoPlayer` on macOS!
struct NativeFullscreenAVPlayerView: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.player = player
        view.controlsStyle = .floating
        view.showsFullScreenToggleButton = true
        view.allowsPictureInPicturePlayback = true
        view.showsFrameSteppingButtons = false
        view.showsSharingServiceButton = false
        view.videoGravity = .resizeAspect
        return view
    }

    func updateNSView(_ nsView: AVPlayerView, context: Context) {
        if nsView.player !== player {
            nsView.player = player
        }
    }
}

/// Reusable smooth continuous image zoom, pan & touch-swipe canvas for macOS (MacBook Pro 2026 OLED Touch + Trackpad).
struct ZoomableMacImageView: View {
    let image: NSImage
    @Binding var zoomScale: CGFloat
    @Binding var panOffset: CGSize
    var onSwipePrevious: (() -> Void)? = nil
    var onSwipeNext: (() -> Void)? = nil
    @ViewState private var gestureMagnification: CGFloat = 1.0
    @ViewState private var dragStartOffset: CGSize = .zero
    @ViewState private var swipeDragX: CGFloat = 0
    @ViewState private var isDragging = false

    private var effectiveScale: CGFloat {
        min(6.0, max(1.0, zoomScale * gestureMagnification))
    }

    var body: some View {
        GeometryReader { geo in
            Image(nsImage: image)
                .resizable()
                .scaledToFit()
                .frame(width: geo.size.width, height: geo.size.height)
                .scaleEffect(effectiveScale)
                .offset(x: panOffset.width + swipeDragX, y: panOffset.height)
                .contentShape(Rectangle())
                .gesture(
                    MagnifyGesture()
                        .onChanged { value in
                            gestureMagnification = value.magnification
                        }
                        .onEnded { value in
                            let next = min(6.0, max(1.0, zoomScale * value.magnification))
                            withAnimation(.easeOut(duration: 0.16)) {
                                zoomScale = next
                                gestureMagnification = 1.0
                                if next <= 1.01 { panOffset = .zero }
                            }
                        }
                )
                .simultaneousGesture(
                    DragGesture(minimumDistance: 12)
                        .onChanged { value in
                            if effectiveScale > 1.02 {
                                if !isDragging {
                                    isDragging = true
                                    dragStartOffset = panOffset
                                }
                                panOffset = CGSize(
                                    width: dragStartOffset.width + value.translation.width,
                                    height: dragStartOffset.height + value.translation.height
                                )
                            } else if onSwipePrevious != nil || onSwipeNext != nil {
                                if abs(value.translation.width) > abs(value.translation.height) * 1.15 {
                                    swipeDragX = value.translation.width * 0.45
                                }
                            }
                        }
                        .onEnded { value in
                            isDragging = false
                            if effectiveScale <= 1.02, abs(value.translation.width) > 64,
                               abs(value.translation.width) > abs(value.translation.height) * 1.25 {
                                let dx = value.translation.width
                                withAnimation(.spring(response: 0.24, dampingFraction: 0.86)) {
                                    swipeDragX = 0
                                }
                                if dx < 0 { onSwipeNext?() }
                                else { onSwipePrevious?() }
                            } else if swipeDragX != 0 {
                                withAnimation(.spring(response: 0.24, dampingFraction: 0.86)) {
                                    swipeDragX = 0
                                }
                            }
                        }
                )
                .onTapGesture(count: 2) {
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) {
                        if zoomScale > 1.05 {
                            zoomScale = 1.0
                            panOffset = .zero
                        } else {
                            zoomScale = 2.5
                        }
                    }
                }
        }
        .clipped()
    }
}

// MARK: - Dedicated Fullscreen-Capable Native Theater Window (Replaces Cramped Non-Fullscreen Sheet!)

struct MediaGallerySession: Identifiable {
    let id = UUID()
    let items: [RemoteFileItem]
    let initialItem: RemoteFileItem
}

@MainActor
final class MediaTheaterWindowController: NSObject, NSWindowDelegate {
    static let shared = MediaTheaterWindowController()

    private var window: NSWindow?

    func open(coordinator: AppCoordinator, items: [RemoteFileItem], initialItem: RemoteFileItem, allDirectoryItems: [RemoteFileItem] = []) {
        let kind = MediaKind.classify(initialItem)

        // For MKV / AVI / FLV / TS / WMV / WebM / RMVB, immediately launch bundled universal mpv player!
        if kind == .video,
           BundledMediaTools.shouldPreferMpv(fileName: initialItem.name),
           BundledMediaTools.mpvURL != nil,
           let site = coordinator.selectedSite,
           let client = coordinator.client(for: site.id) {
            let subs = BundledMediaTools.collectSiblingSubtitleURLs(for: initialItem, siblings: allDirectoryItems, client: client)
            // Fast 0ms path: if sign is already present on listing item, spawn mpv synchronously with ZERO network wait!
            if !initialItem.sign.isEmpty,
               let url = client.proxyStreamURL(for: initialItem.path, sign: initialItem.sign),
               BundledMediaTools.launchMpv(streamURL: url, title: initialItem.name, subtitleURLs: subs) {
                return
            }
            Task {
                var sign = initialItem.sign
                if sign.isEmpty, let full = try? await client.getItem(path: initialItem.path) { sign = full.sign }
                if let url = client.proxyStreamURL(for: initialItem.path, sign: sign),
                   BundledMediaTools.launchMpv(streamURL: url, title: initialItem.name, subtitleURLs: subs) {
                    return
                }
                self.presentTheaterWindow(coordinator: coordinator, items: items, initialItem: initialItem, allDirectoryItems: allDirectoryItems)
            }
            return
        }

        presentTheaterWindow(coordinator: coordinator, items: items, initialItem: initialItem, allDirectoryItems: allDirectoryItems)
    }

    private func presentTheaterWindow(
        coordinator: AppCoordinator,
        items: [RemoteFileItem],
        initialItem: RemoteFileItem,
        allDirectoryItems: [RemoteFileItem]
    ) {
        if let existing = window {
            existing.close()
            window = nil
        }

        let display = NSApp.keyWindow?.screen ?? NSApp.mainWindow?.screen ?? NSScreen.main
        let visible = (display?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1144, height: 744)).insetBy(dx: 12, dy: 12)
        let size = NSSize(width: min(1120, visible.width), height: min(720, visible.height))
        let frame = NSRect(x: (visible.midX - size.width / 2).rounded(),
                           y: (visible.midY - size.height / 2).rounded(), width: size.width, height: size.height)
        let win = NSWindow(
            contentRect: frame,
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        win.title = initialItem.name
        win.titleVisibility = .hidden
        win.titlebarAppearsTransparent = true
        win.backgroundColor = .black
        win.appearance = NSAppearance(named: .darkAqua)
        win.collectionBehavior = [.fullScreenPrimary, .managed]
        win.isReleasedWhenClosed = false
        win.delegate = self

        let rootView = OnlineMediaPreviewSheet(
            coordinator: coordinator,
            items: items,
            initialItem: initialItem,
            allDirectoryItems: allDirectoryItems,
            hostWindow: win
        )
        let host = NSHostingController(rootView: rootView)
        host.sizingOptions = []
        win.contentViewController = host
        win.minSize = NSSize(width: min(680, size.width), height: min(400, size.height))
        win.setFrame(frame, display: false)
        self.window = win
        win.makeKeyAndOrderFront(nil)
        // Hosting views can change the frame during the first layout pass.
        DispatchQueue.main.async { [weak win] in
            guard let win, win.isVisible, !win.styleMask.contains(.fullScreen),
                  !visible.contains(win.frame) else { return }
            win.setFrame(frame, display: true)
        }
    }

    func windowWillClose(_ notification: Notification) {
        if let w = notification.object as? NSWindow, w === window {
            window = nil
        }
    }
}

/// Fullscreen-capable native theater media player & zoomable image gallery (ZERO Quick Look bloat!).
struct OnlineMediaPreviewSheet: View {
    @Bindable var coordinator: AppCoordinator
    let items: [RemoteFileItem]
    let initialItem: RemoteFileItem
    let allDirectoryItems: [RemoteFileItem]
    weak var hostWindow: NSWindow?
    @Environment(\.dismiss) private var dismiss

    @ViewState private var currentIndex: Int = 0
    @ViewState private var image: NSImage?
    @ViewState private var player: AVPlayer?
    @ViewState private var currentStreamURL: URL?
    @ViewState private var errorMessage: String?
    @ViewState private var isLoading = true
    @ViewState private var prefetchedImages: [String: NSImage] = [:]
    @ViewState private var zoomScale: CGFloat = 1.0
    @ViewState private var panOffset: CGSize = .zero
    @ViewState private var statusObservation: NSKeyValueObservation?

    private var currentItem: RemoteFileItem {
        guard items.indices.contains(currentIndex) else { return initialItem }
        return items[currentIndex]
    }

    private var motionItem: RemoteFileItem? {
        let photo = currentItem
        guard MediaKind.classify(photo) == .photo else { return nil }
        let base = photo.path as NSString
        let stem = (photo.name as NSString).deletingPathExtension.lowercased()
        return allDirectoryItems.first { movie in
            let name = movie.name as NSString
            return !movie.isDir && name.pathExtension.lowercased() == "mov" &&
                movie.size > 0 && movie.size <= 64 * 1024 * 1024 &&
                (movie.path as NSString).deletingLastPathComponent == base.deletingLastPathComponent &&
                name.deletingPathExtension.lowercased() == stem
        }
    }

    private func toggleMotion(_ movie: RemoteFileItem) {
        if player != nil { cleanupPlayer(); return }
        guard let site = coordinator.selectedSite, let client = coordinator.client(for: site.id) else { return }
        let path = currentItem.path
        Task {
            guard let url = try? await resolveStreamURL(for: movie, client: client),
                  currentItem.path == path, hostWindow?.isVisible == true else { return }
            let motion = AVPlayer(url: url)
            player = motion
            motion.play()
        }
    }

    private var hasPrevious: Bool { currentIndex > 0 }
    private var hasNext: Bool { currentIndex < items.count - 1 }

    init(
        coordinator: AppCoordinator,
        items: [RemoteFileItem],
        initialItem: RemoteFileItem,
        allDirectoryItems: [RemoteFileItem] = [],
        hostWindow: NSWindow? = nil
    ) {
        self.coordinator = coordinator
        let effectiveItems = items.isEmpty ? [initialItem] : items
        self.items = effectiveItems
        self.initialItem = initialItem
        self.allDirectoryItems = allDirectoryItems
        self.hostWindow = hostWindow
        let startIdx = effectiveItems.firstIndex(where: { $0.path == initialItem.path }) ?? 0
        self._currentIndex = ViewState(initialValue: startIdx)
    }

    var body: some View {
        let activeItem = currentItem
        let kind = MediaKind.classify(activeItem)
        VStack(spacing: 0) {
            // Sleek Dark Theater Top Bar (No Quick Look bloat, clean dark-glass buttons, true Fullscreen & Zoom!)
            HStack(spacing: 10) {
                Color.clear.frame(width: hostWindow != nil ? 68 : 0, height: 1)

                VStack(alignment: .leading, spacing: 1) {
                    Text(activeItem.name)
                        .font(.headline)
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    HStack(spacing: 6) {
                        if items.count > 1 {
                            Text("\(currentIndex + 1) / \(items.count)")
                                .font(.caption.weight(.semibold).monospacedDigit())
                                .foregroundStyle(Color.accentColor)
                            Text("·").foregroundStyle(.white.opacity(0.4))
                        }
                        Text("\(kind.displayName) · \(Formatters.byteCount(activeItem.size))")
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.68))
                    }
                }

                Spacer()

                if kind == .photo {
                    if let motionItem {
                        theaterLabelButton(player == nil ? "实况" : "静态", systemImage: "livephoto") {
                            toggleMotion(motionItem)
                        }
                    }
                    HStack(spacing: 4) {
                        theaterIconButton("minus.magnifyingglass", help: "缩小 (⌘-)") {
                            withAnimation(.easeOut(duration: 0.15)) {
                                zoomScale = max(1.0, zoomScale - 0.5)
                                if zoomScale <= 1.01 { panOffset = .zero }
                            }
                        }
                        .disabled(zoomScale <= 1.01)

                        Button {
                            withAnimation(.easeOut(duration: 0.15)) {
                                zoomScale = 1.0
                                panOffset = .zero
                            }
                        } label: {
                            Text("\(Int((zoomScale * 100).rounded()))%")
                                .font(.caption.monospacedDigit().weight(.semibold))
                                .foregroundStyle(.white)
                                .frame(minWidth: 44)
                                .padding(.vertical, 5)
                                .background(Color.white.opacity(0.14), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .help("重置为 100%")

                        theaterIconButton("plus.magnifyingglass", help: "放大 (⌘+)") {
                            withAnimation(.easeOut(duration: 0.15)) {
                                zoomScale = min(6.0, zoomScale + 0.5)
                            }
                        }
                    }
                }

                if (kind == .video || kind == .audio) && BundledMediaTools.mpvURL != nil {
                    theaterLabelButton("mpv 全格式", systemImage: "film.stack") {
                        handoffToMpv(activeItem)
                    }
                    .help("使用内置 mpv 引擎播放（支持 MKV / HEVC / HDR / 多音轨与外挂字幕）")
                }

                theaterLabelButton("全屏", systemImage: "arrow.up.left.and.arrow.down.right") {
                    toggleFullscreen()
                }
                .help("切换全屏 (F)")

                theaterLabelButton("下载", systemImage: "arrow.down.circle") {
                    Task { await coordinator.downloadItemToDefaultFolder(activeItem) }
                }

                theaterIconButton("xmark", help: "关闭 (Esc)") {
                    closeTheater()
                }
                .keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(Color(white: 0.08))

            // Main Theater Canvas
            ZStack {
                Color.black

                if let errorMessage {
                    VStack(spacing: 14) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 36))
                            .foregroundStyle(.orange)
                        Text("播放或预览遇到问题")
                            .font(.headline)
                            .foregroundStyle(.white)
                        Text(errorMessage)
                            .font(.callout)
                            .foregroundStyle(.white.opacity(0.75))
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: 480)
                        if (kind == .video || kind == .audio) && BundledMediaTools.mpvURL != nil {
                            Button {
                                handoffToMpv(activeItem)
                            } label: {
                                Label("使用内置 mpv 全格式引擎播放", systemImage: "play.fill")
                            }
                            .buttonStyle(.borderedProminent)
                        }
                    }
                    .padding(24)
                } else if let player {
                    NativeFullscreenAVPlayerView(player: player)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let image {
                    ZoomableMacImageView(
                        image: image,
                        zoomScale: $zoomScale,
                        panOffset: $panOffset,
                        onSwipePrevious: hasPrevious ? { stepPrevious() } : nil,
                        onSwipeNext: hasNext ? { stepNext() } : nil
                    )
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .padding(.horizontal, items.count > 1 ? 62 : 12)
                        .padding(.vertical, 12)
                } else if isLoading {
                    VStack(spacing: 10) {
                        ProgressView().controlSize(.large).tint(.white)
                        Text("正在加载 \(activeItem.name)…")
                            .font(.callout)
                            .foregroundStyle(.white.opacity(0.75))
                    }
                }

                // Floating Left / Right Arrows (48x48pt Apple HIG touch targets for MacBook Pro 2026 Touch)
                if items.count > 1 {
                    HStack {
                        Button { stepPrevious() } label: {
                            Image(systemName: "chevron.left")
                                .font(.system(size: 19, weight: .semibold))
                                .foregroundStyle(.white)
                                .frame(width: 48, height: 48)
                                .background(Color.black.opacity(0.55), in: Circle())
                                .overlay(Circle().strokeBorder(.white.opacity(0.24), lineWidth: 1))
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .disabled(!hasPrevious)
                        .opacity(hasPrevious ? 0.94 : 0.22)
                        .padding(.leading, 14)

                        Spacer()

                        Button { stepNext() } label: {
                            Image(systemName: "chevron.right")
                                .font(.system(size: 19, weight: .semibold))
                                .foregroundStyle(.white)
                                .frame(width: 48, height: 48)
                                .background(Color.black.opacity(0.55), in: Circle())
                                .overlay(Circle().strokeBorder(.white.opacity(0.24), lineWidth: 1))
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .disabled(!hasNext)
                        .opacity(hasNext ? 0.94 : 0.22)
                        .padding(.trailing, 14)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .focusable()
            .onKeyPress(.leftArrow) { stepPrevious(); return .handled }
            .onKeyPress(.rightArrow) { stepNext(); return .handled }
            .onKeyPress("f") { toggleFullscreen(); return .handled }
            .onKeyPress("+") { if kind == .photo { zoomScale = min(6.0, zoomScale + 0.5) }; return .handled }
            .onKeyPress("=") { if kind == .photo { zoomScale = min(6.0, zoomScale + 0.5) }; return .handled }
            .onKeyPress("-") { if kind == .photo { zoomScale = max(1.0, zoomScale - 0.5); if zoomScale <= 1.01 { panOffset = .zero } }; return .handled }
            .onKeyPress("0") { if kind == .photo { zoomScale = 1.0; panOffset = .zero }; return .handled }
        }
        .preferredColorScheme(.dark)
        .onReceive(NotificationCenter.default.publisher(for: AVPlayerItem.didPlayToEndTimeNotification)) { event in
            if let ended = event.object as? AVPlayerItem, ended === player?.currentItem,
               MediaKind.classify(currentItem) == .photo { cleanupPlayer() }
        }
        .task(id: currentItem.path) {
            zoomScale = 1.0
            panOffset = .zero
            hostWindow?.title = currentItem.name
            await loadMedia(for: currentItem)
        }
        .onDisappear {
            cleanupPlayer()
            prefetchedImages.removeAll()
        }
    }

    private func theaterIconButton(_ symbol: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 30, height: 28)
                .background(Color.white.opacity(0.15), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
        .buttonStyle(.plain)
        .help(help)
    }

    private func theaterLabelButton(_ title: String, systemImage: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: systemImage)
                .font(.caption.weight(.medium))
                .foregroundStyle(.white)
                .padding(.horizontal, 10)
                .frame(height: 28)
                .background(Color.white.opacity(0.15), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    private func toggleFullscreen() {
        (hostWindow ?? NSApp.keyWindow)?.toggleFullScreen(nil)
    }

    private func closeTheater() {
        cleanupPlayer()
        if let hostWindow { hostWindow.close() } else { dismiss() }
    }

    private func cleanupPlayer() {
        statusObservation?.invalidate()
        statusObservation = nil
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        player = nil
    }

    private func handoffToMpv(_ item: RemoteFileItem) {
        cleanupPlayer()
        guard let url = currentStreamURL,
              let site = coordinator.selectedSite,
              let client = coordinator.client(for: site.id) else { return }
        let subs = BundledMediaTools.collectSiblingSubtitleURLs(for: item, siblings: allDirectoryItems, client: client)
        if BundledMediaTools.launchMpv(streamURL: url, title: item.name, subtitleURLs: subs) {
            closeTheater()
        }
    }

    private func stepPrevious() { guard hasPrevious else { return }; currentIndex -= 1 }
    private func stepNext() { guard hasNext else { return }; currentIndex += 1 }

    private func loadMedia(for target: RemoteFileItem) async {
        cleanupPlayer()
        errorMessage = nil
        currentStreamURL = nil

        let kind = MediaKind.classify(target)
        if kind == .photo, let cached = prefetchedImages[target.path] {
            image = cached
            isLoading = false
            prefetchNeighbors(around: currentIndex)
            return
        }

        image = nil
        isLoading = true
        defer { isLoading = false }

        guard let site = coordinator.selectedSite,
              let client = coordinator.client(for: site.id) else {
            errorMessage = "当前站点未连接，请重新连接后重试。"
            return
        }

        do {
            let streamURL = try await resolveStreamURL(for: target, client: client)
            try Task.checkCancellation()
            currentStreamURL = streamURL

            if kind == .photo {
                let cg = try await MediaCoverCache.loadImageThumbnail(from: streamURL, maxPixels: 4096, maxBytes: 64 * 1024 * 1024)
                try Task.checkCancellation()
                let img = NSImage(cgImage: cg, size: .zero)
                image = img
                prefetchedImages[target.path] = img
                trimPrefetchWindow(around: currentIndex)
                prefetchNeighbors(around: currentIndex)
            } else if kind == .video || kind == .audio {
                // If format requires mpv (MKV/AVI/TS/FLV/WMV/WebM/RMVB), hand off automatically!
                if kind == .video && BundledMediaTools.shouldPreferMpv(fileName: target.name) && BundledMediaTools.mpvURL != nil {
                    let subs = BundledMediaTools.collectSiblingSubtitleURLs(for: target, siblings: allDirectoryItems, client: client)
                    if BundledMediaTools.launchMpv(streamURL: streamURL, title: target.name, subtitleURLs: subs) {
                        closeTheater()
                        return
                    }
                }
                let avItem = AVPlayerItem(url: streamURL)
                avItem.preferredForwardBufferDuration = 8
                statusObservation = avItem.observe(\.status, options: [.new]) { item, _ in
                    if item.status == .failed {
                        let msg = item.error?.localizedDescription ?? "AVPlayer 无法解码此媒体编码格式"
                        Task { @MainActor in
                            if BundledMediaTools.mpvURL != nil {
                                self.handoffToMpv(target)
                            } else {
                                self.errorMessage = msg
                            }
                        }
                    }
                }
                let p = AVPlayer(playerItem: avItem)
                player = p
                p.play()
            } else {
                errorMessage = "暂不支持在线播放此文件格式，请点击右上角「下载」保存到本地。"
            }
        } catch is CancellationError {
            return
        } catch {
            if error.localizedDescription.localizedCaseInsensitiveContains("plf_invalid") {
                errorMessage = "网盘拒绝了取链接请求（plf_invalid）。请在 OpenList 后台检查该挂载的登录状态和驱动配置，再重试。"
            } else {
                errorMessage = "加载失败：\(error.localizedDescription)"
            }
        }
    }

    private func resolveStreamURL(for target: RemoteFileItem, client: OpenListClient) async throws -> URL {
        if !target.sign.isEmpty, let proxy = client.proxyStreamURL(for: target.path, sign: target.sign) {
            return proxy
        }
        let fullItem = try await client.getItem(path: target.path)
        if let proxy = client.proxyStreamURL(for: target.path, sign: fullItem.sign) {
            return proxy
        }
        if let raw = fullItem.rawURL, let u = URL(string: raw) {
            return u
        }
        throw OpenListError.driverUnsupported("无法获取媒体流地址")
    }

    private func prefetchNeighbors(around index: Int) {
        guard let site = coordinator.selectedSite,
              let client = coordinator.client(for: site.id) else { return }
        let neighborIndices = [index + 1, index - 1].filter { items.indices.contains($0) }
        for nIdx in neighborIndices {
            let neighbor = items[nIdx]
            guard MediaKind.classify(neighbor) == .photo,
                  prefetchedImages[neighbor.path] == nil else { continue }
            Task {
                if let url = try? await resolveStreamURL(for: neighbor, client: client),
                   let cg = try? await MediaCoverCache.loadImageThumbnail(from: url, maxPixels: 4096, maxBytes: 64 * 1024 * 1024) {
                    prefetchedImages[neighbor.path] = NSImage(cgImage: cg, size: .zero)
                    trimPrefetchWindow(around: currentIndex)
                }
            }
        }
    }

    private func trimPrefetchWindow(around index: Int) {
        guard prefetchedImages.count > 5 else { return }
        let keep = Set(
            max(0, index - 2)...min(items.count - 1, index + 2)
        ).map { items[$0].path }
        prefetchedImages = prefetchedImages.filter { keep.contains($0.key) }
    }
}
