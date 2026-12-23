import AppKit
import Foundation
import Observation
import OpenListCore
import OpenListSDK

/// Unified FFmpeg video frame / `.nfo` / `-poster.jpg` sidecar generator & cloud uploader.
/// Reuses the shared Local Directory Index SQLite database (`dir_index_entries` + `dir_index_meta`)
/// so both on-the-fly browsing and 1-click Full-Drive Video Backfill stay fast, visible, and deduplicated.
@MainActor
@Observable
public final class MediaSidecarGeneratorService {
    public static let shared = MediaSidecarGeneratorService()

    public var autoWritebackEnabled: Bool {
        didSet { UserDefaults.standard.set(autoWritebackEnabled, forKey: "openlistdrive.autoGenerateVideoSidecars") }
    }

    // Live visible status (shown in Sidebar & File Browser status bar!)
    public var isBatchRunning: Bool = false
    public var activeFFmpegCount: Int = 0
    public var activeUploadCount: Int = 0
    public var currentFileName: String = ""
    public var currentStage: String = ""
    public var totalScannedVideos: Int = 0
    public var totalMissingVideos: Int = 0
    public var processedCount: Int = 0
    public var uploadedPosterCount: Int = 0
    public var uploadedNfoCount: Int = 0
    public var failedCount: Int = 0
    public var lastSummary: String = ""

    private var batchTask: Task<Void, Never>?
    private var inFlightAutoKeys: Set<String> = []
    private var completedAutoKeys: Set<String> = []
    private var autoQueue: [AutoWritebackJob] = []
    private var autoWorkerTask: Task<Void, Never>?

    public var isBusy: Bool {
        isBatchRunning || activeFFmpegCount > 0 || activeUploadCount > 0 || !autoQueue.isEmpty
    }

    public var liveActivityLine: String {
        if isBatchRunning {
            let head = totalMissingVideos > 0
                ? "视频补全 \(processedCount)/\(totalMissingVideos)"
                : "正在扫描视频"
            let stage = currentStage.isEmpty ? "" : " · \(currentStage)"
            let name = currentFileName.isEmpty ? "" : " \(currentFileName)"
            return "\(head)\(stage)\(name)"
        }
        if activeUploadCount > 0 || !autoQueue.isEmpty {
            let name = currentFileName.isEmpty ? "" : " \(currentFileName)"
            let q = autoQueue.isEmpty ? "" : " (队列 \(autoQueue.count))"
            return "正在回传 NFO/海报\(name)\(q)"
        }
        if activeFFmpegCount > 0 {
            let name = currentFileName.isEmpty ? "" : " \(currentFileName)"
            return "FFmpeg 正在抽帧 (\(activeFFmpegCount))\(name)"
        }
        return lastSummary
    }

    private struct AutoWritebackJob {
        let siteID: UUID
        let dirPath: String
        let video: RemoteFileItem
        let missingPoster: Bool
        let missingNfo: Bool
        let jpegData: Data
        let meta: MediaCoverMeta
        let client: OpenListClient
        let database: MetadataDatabase?
        let onUploaded: (@MainActor () -> Void)?
    }

    private init() {
        if UserDefaults.standard.object(forKey: "openlistdrive.autoGenerateVideoSidecars") == nil {
            self.autoWritebackEnabled = true
        } else {
            self.autoWritebackEnabled = UserDefaults.standard.bool(forKey: "openlistdrive.autoGenerateVideoSidecars")
        }
    }

    public func beginFFmpegProbe(fileName: String) {
        activeFFmpegCount += 1
        if !isBatchRunning {
            currentFileName = fileName
            currentStage = "FFmpeg 抽帧"
        }
    }

    public func endFFmpegProbe() {
        activeFFmpegCount = max(0, activeFFmpegCount - 1)
        if activeFFmpegCount == 0 && activeUploadCount == 0 && !isBatchRunning {
            currentStage = ""
            currentFileName = ""
        }
    }

    /// Automatically enqueues `<stem>-poster.jpg` & `<stem>.nfo` generation + upload back to OpenList
    /// right after FFmpeg extracts a frame & metadata for a video in a writable folder.
    public func enqueueAutoWriteback(
        siteID: UUID,
        dirPath: String,
        video: RemoteFileItem,
        missingPoster: Bool,
        missingNfo: Bool,
        jpegData: Data,
        meta: MediaCoverMeta,
        client: OpenListClient,
        database: MetadataDatabase?,
        canWrite: Bool,
        onUploaded: (@MainActor () -> Void)? = nil
    ) {
        guard autoWritebackEnabled, canWrite, (missingPoster || missingNfo), !jpegData.isEmpty else { return }
        let key = "\(siteID.uuidString)|\(video.path)"
        guard !inFlightAutoKeys.contains(key), !completedAutoKeys.contains(key) else { return }
        inFlightAutoKeys.insert(key)

        autoQueue.append(AutoWritebackJob(
            siteID: siteID,
            dirPath: OpenListPath.normalize(dirPath),
            video: video,
            missingPoster: missingPoster,
            missingNfo: missingNfo,
            jpegData: jpegData,
            meta: meta,
            client: client,
            database: database,
            onUploaded: onUploaded
        ))

        if autoWorkerTask == nil {
            autoWorkerTask = Task(priority: .utility) { [weak self] in
                await self?.drainAutoQueue()
            }
        }
    }

    private func drainAutoQueue() async {
        defer {
            autoWorkerTask = nil
            if activeFFmpegCount == 0 && !isBatchRunning {
                currentStage = ""
                currentFileName = ""
            }
        }

        while !autoQueue.isEmpty {
            let job = autoQueue.removeFirst()
            let key = "\(job.siteID.uuidString)|\(job.video.path)"
            activeUploadCount += 1
            currentFileName = job.video.name
            currentStage = "生成并回传 NFO/海报"

            let result = await Self.uploadSidecars(
                video: job.video,
                dirPath: job.dirPath,
                missingPoster: job.missingPoster,
                missingNfo: job.missingNfo,
                jpegData: job.jpegData,
                meta: job.meta,
                client: job.client
            )

            activeUploadCount = max(0, activeUploadCount - 1)
            inFlightAutoKeys.remove(key)

            if result.posterUploaded || result.nfoUploaded {
                completedAutoKeys.insert(key)
                if result.posterUploaded { uploadedPosterCount += 1 }
                if result.nfoUploaded { uploadedNfoCount += 1 }
                lastSummary = "已自动回传 \(job.video.name) 的" + Self.uploadedLabel(poster: result.posterUploaded, nfo: result.nfoUploaded)
                if let db = job.database {
                    try? await db.invalidateDirectoryCache(siteID: job.siteID, dirPath: job.dirPath)
                }
                job.onUploaded?()
            } else {
                failedCount += 1
            }

            // Polite spacing so cloud drives don't throttle rapid sidecar PUTs
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
    }

    /// Scans the shared Local Index SQLite database (`dir_index_entries`) for all videos missing `.nfo` or poster,
    /// extracts frames & metadata with FFmpeg, generates `.nfo` + `-poster.jpg`, and uploads them back to OpenList.
    public func startFullDriveBackfill(
        site: SiteProfile,
        client: OpenListClient,
        database: MetadataDatabase,
        rootPath: String = "/",
        onDirectoryUpdated: (@MainActor (String) -> Void)? = nil
    ) {
        stopBatch()
        let normRoot = OpenListPath.normalize(rootPath)
        isBatchRunning = true
        currentFileName = ""
        currentStage = "查询本地索引数据库…"
        totalScannedVideos = 0
        totalMissingVideos = 0
        processedCount = 0
        uploadedPosterCount = 0
        uploadedNfoCount = 0
        failedCount = 0
        lastSummary = ""

        batchTask = Task(priority: .utility) { [weak self] in
            guard let self else { return }
            defer {
                self.isBatchRunning = false
                self.currentStage = ""
                self.currentFileName = ""
                self.batchTask = nil
            }

            // 1. Check shared SQLite local index first; if empty under rootPath, populate it via quick BFS
            let stats = (try? await database.localIndexStats(siteID: site.id)) ?? (directoryCount: 0, itemCount: 0)
            if stats.directoryCount == 0 {
                self.currentStage = "本地索引为空，正在快速扫描目录树…"
                await self.quickPopulateIndex(siteID: site.id, rootPath: normRoot, client: client, database: database)
            }
            guard !Task.isCancelled else {
                self.lastSummary = "已停止视频补全扫描"
                return
            }

            // 2. Query missing sidecars directly from the shared SQLite local index
            guard let scan = try? await database.findIndexedVideosMissingSidecars(siteID: site.id, rootPath: normRoot) else {
                self.lastSummary = "读取本地索引数据库失败"
                return
            }

            let writableMissing = scan.missing.filter { $0.canWrite && !site.isPathProtectedReadOnly($0.dirPath) }
            self.totalScannedVideos = scan.totalVideos
            self.totalMissingVideos = writableMissing.count

            if writableMissing.isEmpty {
                self.lastSummary = scan.totalVideos == 0
                    ? "本地索引中暂无视频（请先点击「全站索引」建立索引）"
                    : "已核查 \(scan.totalVideos) 个视频，全部已具备 NFO 与海报！"
                return
            }

            var updatedDirs: Set<String> = []
            for entry in writableMissing {
                guard !Task.isCancelled else { break }
                self.currentFileName = entry.video.name
                self.currentStage = "FFmpeg 抽帧与探测"

                var sign = entry.video.sign
                if sign.isEmpty, let full = try? await client.getItem(path: entry.video.path) {
                    sign = full.sign
                }
                guard let streamURL = client.proxyStreamURL(for: entry.video.path, sign: sign) else {
                    self.failedCount += 1
                    self.processedCount += 1
                    continue
                }

                self.activeFFmpegCount += 1
                let extracted = await Task.detached(priority: .utility) {
                    MediaCoverCache.extractVideoFrameAndMetadata(url: streamURL)
                }.value
                self.activeFFmpegCount = max(0, self.activeFFmpegCount - 1)

                guard !Task.isCancelled else { break }
                guard let extracted else {
                    self.failedCount += 1
                    self.processedCount += 1
                    continue
                }

                // Seed cover cache immediately so browsing this folder is instant
                MediaCoverCache.shared.seedVideoCover(
                    for: entry.video,
                    cgImage: extracted.cg,
                    jpegData: extracted.jpegData,
                    meta: extracted.meta
                )

                self.currentStage = "生成并回传 NFO/海报"
                self.activeUploadCount += 1
                let up = await Self.uploadSidecars(
                    video: entry.video,
                    dirPath: entry.dirPath,
                    missingPoster: entry.missingPoster,
                    missingNfo: entry.missingNfo,
                    jpegData: extracted.jpegData,
                    meta: extracted.meta,
                    client: client
                )
                self.activeUploadCount = max(0, self.activeUploadCount - 1)

                if up.posterUploaded { self.uploadedPosterCount += 1 }
                if up.nfoUploaded { self.uploadedNfoCount += 1 }
                if !up.posterUploaded && !up.nfoUploaded {
                    self.failedCount += 1
                } else {
                    updatedDirs.insert(entry.dirPath)
                    // Refresh this directory in SQLite index so subsequent scans know sidecars exist
                    if let fresh = try? await client.listAllEntries(path: entry.dirPath, refresh: true) {
                        try? await database.saveDirectoryListing(siteID: site.id, dirPath: entry.dirPath, listing: fresh)
                    } else {
                        try? await database.invalidateDirectoryCache(siteID: site.id, dirPath: entry.dirPath)
                    }
                    onDirectoryUpdated?(entry.dirPath)
                }

                self.processedCount += 1
                try? await Task.sleep(nanoseconds: 180_000_000)
            }

            self.lastSummary = Task.isCancelled
                ? "已暂停补全：已处理 \(self.processedCount)/\(self.totalMissingVideos)（回传海报 \(self.uploadedPosterCount) · NFO \(self.uploadedNfoCount)）"
                : "全盘视频补全完成：检查 \(self.totalScannedVideos) 视频，回传海报 \(self.uploadedPosterCount) · NFO \(self.uploadedNfoCount)" + (self.failedCount > 0 ? " · 失败 \(self.failedCount)" : "")
        }
    }

    public func stopBatch() {
        batchTask?.cancel()
        batchTask = nil
        isBatchRunning = false
        currentStage = ""
        currentFileName = ""
    }

    /// Manually generates & uploads missing poster + NFO for one specific video immediately.
    public func generateForSingleVideo(
        site: SiteProfile,
        dirPath: String,
        video: RemoteFileItem,
        client: OpenListClient,
        database: MetadataDatabase?,
        onCompleted: (@MainActor () -> Void)? = nil
    ) {
        Task(priority: .userInitiated) {
            self.activeFFmpegCount += 1
            self.currentFileName = video.name
            self.currentStage = "FFmpeg 抽帧与探测"

            var sign = video.sign
            if sign.isEmpty, let full = try? await client.getItem(path: video.path) { sign = full.sign }
            guard let streamURL = client.proxyStreamURL(for: video.path, sign: sign) else {
                self.activeFFmpegCount = max(0, self.activeFFmpegCount - 1)
                self.lastSummary = "无法获取 \(video.name) 的流地址"
                return
            }

            let extracted = await Task.detached(priority: .utility) {
                MediaCoverCache.extractVideoFrameAndMetadata(url: streamURL)
            }.value
            self.activeFFmpegCount = max(0, self.activeFFmpegCount - 1)

            guard let extracted else {
                self.currentStage = ""
                self.currentFileName = ""
                self.lastSummary = "FFmpeg 抽帧失败：\(video.name)"
                return
            }

            MediaCoverCache.shared.seedVideoCover(
                for: video,
                cgImage: extracted.cg,
                jpegData: extracted.jpegData,
                meta: extracted.meta
            )

            self.activeUploadCount += 1
            self.currentStage = "回传海报与 NFO"
            let up = await Self.uploadSidecars(
                video: video,
                dirPath: dirPath,
                missingPoster: true,
                missingNfo: true,
                jpegData: extracted.jpegData,
                meta: extracted.meta,
                client: client
            )
            self.activeUploadCount = max(0, self.activeUploadCount - 1)
            self.currentStage = ""
            self.currentFileName = ""

            if up.posterUploaded { self.uploadedPosterCount += 1 }
            if up.nfoUploaded { self.uploadedNfoCount += 1 }
            self.lastSummary = (up.posterUploaded || up.nfoUploaded)
                ? "已生成并回传 \(video.name) 的" + Self.uploadedLabel(poster: up.posterUploaded, nfo: up.nfoUploaded)
                : "回传 \(video.name) 失败（请检查目录写入权限）"

            if let database {
                if let fresh = try? await client.listAllEntries(path: dirPath, refresh: true) {
                    try? await database.saveDirectoryListing(siteID: site.id, dirPath: dirPath, listing: fresh)
                } else {
                    try? await database.invalidateDirectoryCache(siteID: site.id, dirPath: dirPath)
                }
            }
            onCompleted?()
        }
    }

    private func quickPopulateIndex(
        siteID: UUID,
        rootPath: String,
        client: OpenListClient,
        database: MetadataDatabase
    ) async {
        var queue: [String] = [rootPath]
        var visited: Set<String> = []
        var count = 0
        while !queue.isEmpty && count < 400 && !Task.isCancelled {
            let dir = queue.removeFirst()
            guard visited.insert(dir).inserted else { continue }
            currentFileName = dir
            do {
                let listing = try await client.listAllEntries(path: dir, refresh: false)
                try? await database.saveDirectoryListing(siteID: siteID, dirPath: dir, listing: listing)
                count += 1
                for item in listing.items where item.isDir {
                    if !visited.contains(item.path) { queue.append(item.path) }
                }
                try? await Task.sleep(nanoseconds: 50_000_000)
            } catch {
                continue
            }
        }
    }

    private nonisolated static func uploadSidecars(
        video: RemoteFileItem,
        dirPath: String,
        missingPoster: Bool,
        missingNfo: Bool,
        jpegData: Data,
        meta: MediaCoverMeta,
        client: OpenListClient
    ) async -> (posterUploaded: Bool, nfoUploaded: Bool) {
        let stem = (video.name as NSString).deletingPathExtension
        guard !stem.isEmpty else { return (false, false) }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("OpenListDriveSidecars-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        var posterOk = false
        var nfoOk = false

        if missingPoster && !jpegData.isEmpty {
            let fileName = "\(stem)-poster.jpg"
            let localPoster = tempDir.appendingPathComponent(fileName)
            let remotePoster = OpenListPath.normalize(dirPath == "/" ? "/\(fileName)" : "\(dirPath)/\(fileName)")
            do {
                try jpegData.write(to: localPoster, options: .atomic)
                _ = try await client.uploadFileStream(
                    localFileURL: localPoster,
                    remotePath: remotePoster,
                    asTask: false,
                    verifyChecksum: false
                )
                posterOk = true
            } catch {
                posterOk = false
            }
        }

        if missingNfo {
            let fileName = "\(stem).nfo"
            let xml = buildNfoXML(video: video, meta: meta)
            let localNfo = tempDir.appendingPathComponent(fileName)
            let remoteNfo = OpenListPath.normalize(dirPath == "/" ? "/\(fileName)" : "\(dirPath)/\(fileName)")
            do {
                try Data(xml.utf8).write(to: localNfo, options: .atomic)
                _ = try await client.uploadFileStream(
                    localFileURL: localNfo,
                    remotePath: remoteNfo,
                    asTask: false,
                    verifyChecksum: false
                )
                nfoOk = true
            } catch {
                nfoOk = false
            }
        }

        return (posterOk, nfoOk)
    }

    public nonisolated static func buildNfoXML(video: RemoteFileItem, meta: MediaCoverMeta) -> String {
        let title = xmlEscape((video.name as NSString).deletingPathExtension)
        let runtimeMin = max(1, Int(((meta.durationSeconds ?? 0) / 60.0).rounded()))
        let durationSec = Int((meta.durationSeconds ?? 0).rounded())
        let df = ISO8601DateFormatter()
        df.formatOptions = [.withFullDate, .withTime, .withColonSeparatorInTime, .withSpaceBetweenDateAndTime]
        let dateAdded = df.string(from: video.modified ?? Date())

        var lines: [String] = [
            "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>",
            "<movie>",
            "  <title>\(title)</title>",
            "  <originaltitle>\(title)</originaltitle>"
        ]
        if durationSec > 0 {
            lines.append("  <runtime>\(runtimeMin)</runtime>")
        }
        lines.append("  <dateadded>\(xmlEscape(dateAdded))</dateadded>")
        lines.append("  <thumb aspect=\"poster\">\(xmlEscape((video.name as NSString).deletingPathExtension))-poster.jpg</thumb>")
        lines.append("  <fileinfo>")
        lines.append("    <streamdetails>")
        lines.append("      <video>")
        if let vcodec = meta.videoCodec, !vcodec.isEmpty {
            lines.append("        <codec>\(xmlEscape(vcodec))</codec>")
        }
        if let w = meta.width, w > 0 {
            lines.append("        <width>\(w)</width>")
        }
        if let h = meta.height, h > 0 {
            lines.append("        <height>\(h)</height>")
        }
        if durationSec > 0 {
            lines.append("        <durationinseconds>\(durationSec)</durationinseconds>")
        }
        lines.append("      </video>")
        if let acodec = meta.audioCodec, !acodec.isEmpty {
            lines.append("      <audio>")
            lines.append("        <codec>\(xmlEscape(acodec))</codec>")
            if let ch = meta.audioChannels, ch > 0 {
                lines.append("        <channels>\(ch)</channels>")
            }
            lines.append("      </audio>")
        }
        lines.append("    </streamdetails>")
        lines.append("  </fileinfo>")
        lines.append("</movie>")
        return lines.joined(separator: "\n") + "\n"
    }

    private nonisolated static func xmlEscape(_ text: String) -> String {
        text
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&apos;")
    }

    private static func uploadedLabel(poster: Bool, nfo: Bool) -> String {
        switch (poster, nfo) {
        case (true, true): return "海报与 NFO"
        case (true, false): return "海报"
        case (false, true): return "NFO"
        case (false, false): return ""
        }
    }
}
