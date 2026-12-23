import Foundation
import OpenListCore

/// Manages per-site local cache directories with atomic writes, quota calculation,
/// and strict protection against ever deleting pinned or unuploaded local files.
public actor CacheManager {
    public let container: SharedContainer
    public let database: MetadataDatabase

    public init(container: SharedContainer, database: MetadataDatabase) {
        self.container = container
        self.database = database
    }

    /// Computes total disk bytes used across all per-site cache folders (or a single site).
    public func cacheUsageBytes(for siteID: UUID? = nil) -> Int64 {
        let root: URL
        if let siteID {
            root = container.siteCacheURL(for: siteID)
        } else {
            root = container.sitesDirectoryURL
        }
        return directorySize(at: root)
    }

    /// Returns the deterministic local cache path for an indexed file item.
    public func cacheFileURL(siteID: UUID, itemID: String, fileName: String) -> URL {
        container.ensureSiteDirectories(for: siteID)
        let safeName = fileName.replacingOccurrences(of: "/", with: "_")
        return container.siteCacheURL(for: siteID)
            .appendingPathComponent(itemID, isDirectory: true)
            .appendingPathComponent(safeName)
    }

    /// Atomically copies `sourceURL` into the site's isolated cache and returns the cached URL.
    public func storeAtomically(from sourceURL: URL, siteID: UUID, itemID: String, fileName: String) throws -> URL {
        let dst = cacheFileURL(siteID: siteID, itemID: itemID, fileName: fileName)
        let fm = FileManager.default
        try fm.createDirectory(at: dst.deletingLastPathComponent(), withIntermediateDirectories: true)
        let tmp = dst.deletingLastPathComponent().appendingPathComponent(".\(dst.lastPathComponent).\(UUID().uuidString).tmp")
        try fm.copyItem(at: sourceURL, to: tmp)
        if fm.fileExists(atPath: dst.path) {
            _ = try fm.replaceItemAt(dst, withItemAt: tmp)
        } else {
            try fm.moveItem(at: tmp, to: dst)
        }
        return dst
    }

    /// Evicts oldest unpinned, fully-synced cached files until cache usage is below `maxBytes`.
    /// SAFETY INVARIANT: Never evicts any file with `isPinnedOffline == true` or `syncState.hasUnuploadedLocalData == true`.
    @discardableResult
    public func evictSafely(siteID: UUID, maxBytes: Int64) async throws -> (evictedCount: Int, freedBytes: Int64) {
        var currentUsage = cacheUsageBytes(for: siteID)
        guard currentUsage > maxBytes else { return (0, 0) }

        let allItems = try await database.fetchAllItems(siteID: siteID)
        // Only eligible if synced, NOT pinned offline, NOT having unuploaded local data, and has a cache file on disk.
        let candidates = allItems.filter { item in
            !item.isDir &&
            !item.isPinnedOffline &&
            !item.syncState.hasUnuploadedLocalData &&
            item.syncState == .synced &&
            item.localCachePath != nil
        }.sorted { ($0.lastSyncedAt ?? .distantPast) < ($1.lastSyncedAt ?? .distantPast) }

        let fm = FileManager.default
        var evicted = 0
        var freed: Int64 = 0

        for var item in candidates {
            if currentUsage <= maxBytes { break }
            guard let cachePath = item.localCachePath, fm.fileExists(atPath: cachePath) else { continue }
            let size = (try? fm.attributesOfItem(atPath: cachePath)[.size] as? NSNumber)?.int64Value ?? 0
            try? fm.removeItem(atPath: cachePath)
            item.localCachePath = nil
            item.syncState = .cloudOnly
            try await database.upsertItem(item)
            currentUsage -= size
            freed += size
            evicted += 1
        }

        if evicted > 0 {
            try? await database.appendAuditLog(
                siteID: siteID,
                category: "Cache",
                action: "SafeEvict",
                targetPath: container.siteCacheURL(for: siteID).path,
                outcome: "success",
                detail: "安全释放 \(evicted) 个已同步缓存文件，共 \(freed) 字节（已跳过未上传及离线固定文件）"
            )
        }
        return (evicted, freed)
    }

    /// Clears all safe-to-delete cache for a site, returning how many unuploaded/pinned items were protected.
    public func clearSafeCache(siteID: UUID) async throws -> (evictedCount: Int, protectedCount: Int, freedBytes: Int64) {
        let allItems = try await database.fetchAllItems(siteID: siteID)
        let protected = allItems.filter { !$0.isDir && ($0.isPinnedOffline || $0.syncState.hasUnuploadedLocalData) }.count
        let result = try await evictSafely(siteID: siteID, maxBytes: 0)
        return (result.evictedCount, protected, result.freedBytes)
    }

    private func directorySize(at url: URL) -> Int64 {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: url,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else {
            return 0
        }
        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            guard let vals = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  vals.isRegularFile == true else { continue }
            total += Int64(vals.fileSize ?? 0)
        }
        return total
    }
}
