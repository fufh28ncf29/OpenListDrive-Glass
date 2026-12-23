import AppKit
import AVFoundation
import Foundation
import Observation
import OpenListCore
import OpenListSDK

/// Synology Photos-grade incremental cloud photo/video scanner & on-demand thumbnail loader.
/// - Works seamlessly over OpenList `crypt` (rclone crypt) mounts because OpenList supports byte-level Range decryption!
/// - Reads ONLY 64KB Range headers per photo during scan (zero full-file downloads, zero bandwidth saturation!)
/// - Automatically pairs iPhone Live Photos (`.HEIC`/`.JPG` + `.MOV`) and persists full EXIF + GPS to SQLite.
@MainActor
@Observable
public final class PhotoLibraryService {
    public var sources: [PhotoSourceConfig] = []
    public var assets: [PhotoAsset] = []
    public var isScanning: Bool = false
    public var scanProgressText: String = ""
    public var scannedCount: Int = 0
    public var totalCandidateCount: Int = 0

    private let database: MetadataDatabase?
    private let thumbsDir: URL
    private let memThumbCache = NSCache<NSString, NSImage>()
    private var scanTask: Task<Void, Never>?
    @ObservationIgnored private var activeLoads = 0
    @ObservationIgnored private var pendingThumbs: [String: [CheckedContinuation<Bool, Never>]] = [:]
    @ObservationIgnored private var waiters: [CheckedContinuation<Void, Never>] = []

    public init(database: MetadataDatabase?, thumbsDir: URL) {
        self.database = database
        self.thumbsDir = thumbsDir
        self.memThumbCache.countLimit = 800
        self.memThumbCache.totalCostLimit = 96 * 1024 * 1024
        try? FileManager.default.createDirectory(at: thumbsDir, withIntermediateDirectories: true)
    }

    public func reload(siteID: UUID?) async {
        guard let db = database, let siteID else {
            sources = []
            assets = []
            return
        }
        sources = (try? await db.fetchPhotoSources(siteID: siteID)) ?? []
        if let snapshot = try? await db.fetchPhotoAssets(siteID: siteID) { assets = snapshot }
        else { assets.removeAll { $0.siteID != siteID } }
    }

    public func addSource(siteID: UUID, remotePath: String, title: String?, client: OpenListClient?) async {
        guard let db = database else { return }
        let src = PhotoSourceConfig(siteID: siteID, remotePath: remotePath, title: title)
        try? await db.savePhotoSource(src)
        await reload(siteID: siteID)
        if let client, let saved = sources.first(where: { $0.remotePath == src.remotePath }) {
            startIncrementalScan(source: saved, client: client)
        }
    }

    public func removeSource(_ source: PhotoSourceConfig) async {
        guard let db = database else { return }
        try? await db.deletePhotoSource(id: source.id)
        await reload(siteID: source.siteID)
    }

    public func toggleFavorite(_ asset: PhotoAsset) async {
        guard let db = database else { return }
        if let next = try? await db.togglePhotoFavorite(id: asset.id),
           let idx = assets.firstIndex(where: { $0.id == asset.id }) {
            assets[idx].isFavorite = next
        }
    }

    public func stopScanning() {
        scanTask?.cancel()
        scanTask = nil
        isScanning = false
        scanProgressText = ""
    }

    public func startScanAll(siteID: UUID, client: OpenListClient) {
        let targets = sources.filter { $0.siteID == siteID }
        guard !targets.isEmpty else { return }
        stopScanning()
        isScanning = true
        scannedCount = 0
        totalCandidateCount = 0
        scanProgressText = "正在扫描相册目录…"

        scanTask = Task { [weak self] in
            guard let self else { return }
            for src in targets {
                if Task.isCancelled { break }
                await self.scanSingleSource(src, client: client)
            }
            guard !Task.isCancelled else { return }
            await self.reload(siteID: siteID)
            guard !Task.isCancelled else { return }
            self.isScanning = false
            self.scanProgressText = ""
        }
    }

    public func startIncrementalScan(source: PhotoSourceConfig, client: OpenListClient) {
        stopScanning()
        isScanning = true
        scannedCount = 0
        totalCandidateCount = 0
        scanProgressText = "正在扫描「\(source.title)」…"

        scanTask = Task { [weak self] in
            guard let self else { return }
            await self.scanSingleSource(source, client: client)
            guard !Task.isCancelled else { return }
            await self.reload(siteID: source.siteID)
            guard !Task.isCancelled else { return }
            self.isScanning = false
            self.scanProgressText = ""
        }
    }

    private func scanSingleSource(_ source: PhotoSourceConfig, client: OpenListClient) async {
        guard let db = database else { return }
        let existingSigs = (try? await db.fetchExistingPhotoSignatures(sourceID: source.id)) ?? [:]

        // Phase 1: Walk directory tree (reusing SQLite local index when fresh to keep API load minimal!)
        var queue: [String] = [source.remotePath]
        var visited: Set<String> = []
        let pairedPaths = Dictionary(assets.filter { $0.siteID == source.siteID && $0.pairedVideoPath != nil }
            .map { ($0.remotePath, $0.pairedVideoPath ?? "") }, uniquingKeysWith: { first, _ in first })
        var discovered = 0
        var toProcess: [(item: RemoteFileItem, mediaType: PhotoMediaType, pairedVideoPath: String?)] = []
        func consider(_ item: RemoteFileItem, _ kind: PhotoMediaType, _ pair: String? = nil) {
            discovered += 1
            if pairedPaths[item.path] == pair, let prev = existingSigs[item.path], prev.size == item.size {
                switch (prev.modified, item.modified?.timeIntervalSince1970) {
                case (.none, .none): return
                case let (.some(old), .some(new)) where abs(old - new) <= 2: return
                default: break
                }
            }
            toProcess.append((item, kind, pair))
        }
        var incomplete = false

        var cursor = 0
        while cursor < queue.count {
            if Task.isCancelled { return }
            let dir = queue[cursor]
            cursor += 1
            guard visited.insert(dir).inserted else { continue }

            let items: [RemoteFileItem]
            if let cached = try? await db.fetchCachedDirectoryListing(siteID: source.siteID, dirPath: dir),
               Date().timeIntervalSince(cached.indexedAt) < 1800 {
                items = cached.listing.items
            } else if let listing = try? await client.listAllEntries(path: dir, refresh: false) {
                try? await db.saveDirectoryListing(siteID: source.siteID, dirPath: dir, listing: listing)
                items = listing.items
            } else {
                incomplete = true
                continue
            }

            // Detect iPhone Live Photos (same stem .HEIC/.JPG + small .MOV in the same folder)
            var smallMovByStem: [String: RemoteFileItem] = [:]
            for item in items where !item.isDir {
                let ext = (item.name as NSString).pathExtension.lowercased()
                if ext == "mov" && item.size > 0 && item.size <= 64 * 1024 * 1024 {
                    let stem = (item.name as NSString).deletingPathExtension.lowercased()
                    smallMovByStem[stem] = item
                }
            }

            var consumedLiveMovPaths: Set<String> = []
            for item in items {
                if item.isDir {
                    if !item.name.hasPrefix(".") && !item.name.hasPrefix("@") {
                        queue.append(item.path)
                    }
                    continue
                }
                let ext = (item.name as NSString).pathExtension.lowercased()
                if ext == "heif" || ext == "heic" || PhotoMetadataExtractor.classifyExtension(item.name) == .photo {
                    let stem = (item.name as NSString).deletingPathExtension.lowercased()
                    if let pairedMov = smallMovByStem[stem] {
                        consumedLiveMovPaths.insert(pairedMov.path)
                        consider(item, .livePhoto, pairedMov.path)
                    } else {
                        consider(item, .photo)
                    }
                }
            }
            for item in items where !item.isDir {
                guard PhotoMetadataExtractor.classifyExtension(item.name) == .video else { continue }
                if consumedLiveMovPaths.contains(item.path) { continue }
                consider(item, .video)
            }

            totalCandidateCount = discovered
            scanProgressText = "正在发现媒体：\(source.title)（已发现 \(discovered) 项）"
        }

        // Only changed candidates survived discovery.
        guard !Task.isCancelled else { return }
        totalCandidateCount = toProcess.count
        scannedCount = 0
        if toProcess.isEmpty {
            guard !incomplete else { return }
            _ = try? await db.updatePhotoSourceScanStats(sourceID: source.id, scannedAt: Date())
            return
        }

        // Phase 3: Throttled 64KB HTTP Range EXIF extraction (max 4 concurrent requests, NEVER saturates bandwidth!)
        let thumbsDirURL = self.thumbsDir
        var pendingBatch: [PhotoAsset] = []
        var lastSnapshot = Date.distantPast
        var unpublished = 0
        let chunkSize = 4
        var idx = 0

        while idx < toProcess.count {
            if Task.isCancelled { break }
            let end = min(idx + chunkSize, toProcess.count)
            let slice = Array(toProcess[idx..<end])
            idx = end

            let batchResults: [PhotoAsset] = await withTaskGroup(of: PhotoAsset?.self) { group in
                for cand in slice {
                    group.addTask {
                        let item = cand.item
                        let key = PhotoMetadataExtractor.thumbCacheKey(siteID: source.siteID, remotePath: item.path, size: item.size)
                        let thumbFile = thumbsDirURL.appendingPathComponent("\(key).jpg")
                        var headerData = Data()

                        if cand.mediaType == .photo || cand.mediaType == .livePhoto {
                            // Read ONLY first 64KB via HTTP Range -> zero full-file download!
                            if let d = try? await client.downloadRange(item: item, offset: 0, length: 65536) {
                                headerData = d
                            }
                        }

                        let meta = PhotoMetadataExtractor.extract(
                            fromHeaderData: headerData,
                            fileName: item.name,
                            remoteModified: item.modified,
                            thumbnailSaveURL: thumbFile
                        )
                        return PhotoAsset(
                            siteID: source.siteID,
                            sourceID: source.id,
                            remotePath: item.path,
                            parentDir: item.parentPath.isEmpty ? OpenListPath.parent(of: item.path) : item.parentPath,
                            name: item.name,
                            size: item.size,
                            mediaType: cand.mediaType,
                            takenAt: meta.takenAt,
                            remoteModified: item.modified,
                            width: meta.width,
                            height: meta.height,
                            durationSeconds: 0,
                            cameraMake: meta.cameraMake,
                            cameraModel: meta.cameraModel,
                            lensModel: meta.lensModel,
                            focalLength: meta.focalLength,
                            aperture: meta.aperture,
                            iso: meta.iso,
                            shutterSpeed: meta.shutterSpeed,
                            gpsLatitude: meta.gpsLatitude,
                            gpsLongitude: meta.gpsLongitude,
                            pairedVideoPath: cand.pairedVideoPath,
                            thumbCacheKey: key,
                            remoteThumbURL: item.thumb.isEmpty ? nil : item.thumb,
                            isFavorite: false,
                            provider: item.provider
                        )
                    }
                }
                var out: [PhotoAsset] = []
                for await res in group {
                    if let asset = res { out.append(asset) }
                }
                return out
            }

            pendingBatch.append(contentsOf: batchResults)
            scannedCount += slice.count
            scanProgressText = "正在解析 EXIF：\(scannedCount) / \(totalCandidateCount)（64KB 省流模式）"

            if pendingBatch.count >= 20 || idx >= toProcess.count {
                guard !Task.isCancelled else { return }
                do { try await db.upsertPhotoAssets(pendingBatch) } catch { return }
                unpublished += pendingBatch.count
                pendingBatch.removeAll(keepingCapacity: true)
                // The caller reloads on completion. Grow intermediate snapshots geometrically.
                if idx < toProcess.count && (assets.isEmpty || unpublished >= max(500, assets.count / 2))
                    && Date().timeIntervalSince(lastSnapshot) >= 5 {
                    unpublished = 0
                    await reload(siteID: source.siteID)
                    lastSnapshot = Date()
                }
            }
        }

        guard !incomplete, !Task.isCancelled else { return }
        _ = try? await db.updatePhotoSourceScanStats(sourceID: source.id, scannedAt: Date())
    }

    // MARK: - On-Demand Disk-Cached Thumbnail Loader (360px JPEG, Never Reloads From Cloud Twice!)

    private static func decodedCost(_ image: NSImage) -> Int {
        image.representations.map { $0.pixelsWide * $0.pixelsHigh * 4 }.max() ?? 360 * 360 * 4
    }

    public func cachedThumbnail(for asset: PhotoAsset) -> NSImage? {
        let key = asset.thumbCacheKey as NSString
        if let mem = memThumbCache.object(forKey: key) {
            return mem
        }
        let diskURL = thumbsDir.appendingPathComponent("\(asset.thumbCacheKey).jpg")
        if FileManager.default.fileExists(atPath: diskURL.path),
           let img = NSImage(contentsOf: diskURL) {
            memThumbCache.setObject(img, forKey: key, cost: Self.decodedCost(img))
            return img
        }
        return nil
    }

    public func loadThumbnail(for asset: PhotoAsset, client: OpenListClient?) async -> NSImage? {
        if let hit = cachedThumbnail(for: asset) { return hit }
        guard let client, !Task.isCancelled else { return nil }
        let requestKey = asset.thumbCacheKey
        if pendingThumbs[requestKey] != nil {
            let retry = await withCheckedContinuation { pendingThumbs[requestKey, default: []].append($0) }
            guard !Task.isCancelled else { return nil }
            if let hit = memThumbCache.object(forKey: requestKey as NSString) { return hit }
            // A reused cell can cancel the owner. Hand the retry to one waiter.
            guard retry else { return nil }
            return await loadThumbnail(for: asset, client: client)
        }
        pendingThumbs[requestKey] = []
        defer {
            for waiter in pendingThumbs.removeValue(forKey: requestKey) ?? [] { waiter.resume(returning: Task.isCancelled) }
        }
        // Re-check the cache after admission. Cancelled cells pass their permit on.
        if activeLoads < 4 { activeLoads += 1 }
        else { await withCheckedContinuation { waiters.append($0) } }
        defer {
            if waiters.isEmpty { activeLoads -= 1 }
            else { waiters.removeFirst().resume() }
        }
        guard !Task.isCancelled else { return nil }
        if let hit = memThumbCache.object(forKey: asset.thumbCacheKey as NSString) { return hit }

        let diskURL = thumbsDir.appendingPathComponent("\(asset.thumbCacheKey).jpg")
        let key = asset.thumbCacheKey as NSString

        // 1. Prefer OpenList's pre-generated thumb URL if available (instant tiny transfer!)
        if let thumbStr = asset.remoteThumbURL, !thumbStr.isEmpty, let url = URL(string: thumbStr) {
            if let (data, resp) = try? await URLSession.shared.data(from: url),
               let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode),
               PhotoMetadataExtractor.saveDownscaledJPEG(fromImageData: data, maxPixelSize: 360, to: diskURL),
               let img = NSImage(contentsOf: diskURL) {
                memThumbCache.setObject(img, forKey: key, cost: Self.decodedCost(img))
                return img
            }
        }

        guard !Task.isCancelled else { return nil }
        // 2. For photos without embedded EXIF thumb: download image only when visible in viewport & cache 360px JPEG locally!
        if asset.mediaType == .photo || asset.mediaType == .livePhoto {
            // Guard against huge 100MB+ RAW files auto-downloading in grid
            if asset.size > 0 && asset.size <= 35 * 1024 * 1024,
               let fullItem = try? await client.getItem(path: asset.remotePath),
               let data = try? await client.downloadRange(item: fullItem, offset: 0, length: asset.size),
               PhotoMetadataExtractor.saveDownscaledJPEG(fromImageData: data, maxPixelSize: 360, to: diskURL),
               let img = NSImage(contentsOf: diskURL) {
                memThumbCache.setObject(img, forKey: key, cost: Self.decodedCost(img))
                return img
            }
        } else if asset.mediaType == .video {
            // 3. For videos: extract a single lightweight frame via AVAssetImageGenerator on OpenList stream URL
            if let fullItem = try? await client.getItem(path: asset.remotePath),
               let streamURL = try? await client.buildProxyStreamURL(remotePath: fullItem.path, sign: fullItem.sign) {
                let avAsset = AVURLAsset(url: streamURL)
                let gen = AVAssetImageGenerator(asset: avAsset)
                gen.appliesPreferredTrackTransform = true
                gen.maximumSize = CGSize(width: 420, height: 420)
                if let cg = try? await gen.image(at: CMTime(seconds: 1.0, preferredTimescale: 600)).image,
                   PhotoMetadataExtractor.saveCGImageAsJPEG(cg, to: diskURL),
                   let img = NSImage(contentsOf: diskURL) {
                    memThumbCache.setObject(img, forKey: key, cost: Self.decodedCost(img))
                    return img
                }
            }
        }
        return nil
    }
}
