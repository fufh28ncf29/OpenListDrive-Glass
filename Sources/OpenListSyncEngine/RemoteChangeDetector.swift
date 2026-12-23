import Foundation
import OpenListCore
import OpenListSDK

public struct RemoteDirectoryDiff: Sendable {
    public let path: String
    public let added: [RemoteFileItem]
    public let modified: [(previous: IndexedFileRecord, remote: RemoteFileItem)]
    public let renamed: [(previous: IndexedFileRecord, remote: RemoteFileItem)]
    public let deleted: [IndexedFileRecord]
    public let unchanged: [IndexedFileRecord]
    public let provider: String
    public let canWrite: Bool
}

/// Rate-limited, cached, paginated remote directory change detector for OpenList storages
/// that do not expose a native incremental delta/change feed API.
public actor RemoteChangeDetector {
    private struct CachedScan {
        let fetchedAt: Date
        let listing: DirectoryListing
    }

    private var scanCache: [String: CachedScan] = [:]
    private let database: MetadataDatabase

    public init(database: MetadataDatabase) {
        self.database = database
    }

    public func invalidateCache(siteID: UUID, path: String? = nil) {
        if let path {
            scanCache.removeValue(forKey: cacheKey(siteID: siteID, path: path))
        } else {
            let prefix = "\(siteID.uuidString)::"
            scanCache = scanCache.filter { !$0.key.hasPrefix(prefix) }
        }
    }

    /// Scans a remote directory (respecting per-driver rate limits unless `forceRefresh == true`)
    /// and computes exact added, modified, renamed (heuristic by hash or size+mtime), and deleted items.
    /// SAFETY INVARIANT: Throws on network/auth/server errors so callers NEVER misinterpret an error as deletions.
    public func diffDirectory(
        siteID: UUID,
        remotePath: String,
        parentID: String,
        client: OpenListClient,
        forceRefresh: Bool = false,
        minCacheTTL: TimeInterval = 5.0
    ) async throws -> RemoteDirectoryDiff {
        let normPath = OpenListPath.normalize(remotePath)
        let key = cacheKey(siteID: siteID, path: normPath)

        let listing: DirectoryListing
        if !forceRefresh, let cached = scanCache[key], Date().timeIntervalSince(cached.fetchedAt) < minCacheTTL {
            listing = cached.listing
        } else {
            listing = try await client.listAllEntries(path: normPath, refresh: forceRefresh)
            scanCache[key] = CachedScan(fetchedAt: Date(), listing: listing)
        }

        let driverCaps = DriverCapabilityMatrix.capabilities(for: listing.provider)
        let existingChildren = try await database.fetchChildren(siteID: siteID, parentID: parentID)
        var existingByPath: [String: IndexedFileRecord] = [:]
        for item in existingChildren {
            existingByPath[item.remotePath] = item
        }

        var rawAdded: [RemoteFileItem] = []
        var modified: [(IndexedFileRecord, RemoteFileItem)] = []
        var unchanged: [IndexedFileRecord] = []
        var seenPaths: Set<String> = []

        for remote in listing.items {
            seenPaths.insert(remote.path)
            if let existing = existingByPath[remote.path] {
                if hasRemoteChanged(existing: existing, remote: remote, capabilities: driverCaps) {
                    modified.append((existing, remote))
                } else {
                    unchanged.append(existing)
                }
            } else {
                rawAdded.append(remote)
            }
        }

        var rawDeleted = existingChildren.filter { !seenPaths.contains($0.remotePath) }

        // Detect same-directory renames reliably using strong hash (when available) or exact size + mtime + isDir
        var renamed: [(IndexedFileRecord, RemoteFileItem)] = []
        var remainingAdded: [RemoteFileItem] = []

        for addedItem in rawAdded {
            if let matchIdx = rawDeleted.firstIndex(where: { deletedRec in
                guard deletedRec.isDir == addedItem.isDir, deletedRec.size == addedItem.size else { return false }
                if let rHash = addedItem.preferredHash,
                   let dAlgo = deletedRec.hashAlgorithm, let dVal = deletedRec.hashValue,
                   rHash.algorithm == dAlgo && rHash.value == dVal {
                    return true
                }
                if driverCaps.hasReliableMtime,
                   let rMod = addedItem.modified, let dMod = deletedRec.remoteModified,
                   abs(rMod.timeIntervalSince(dMod)) < 1.5, addedItem.size > 0 {
                    return true
                }
                return false
            }) {
                let prev = rawDeleted.remove(at: matchIdx)
                renamed.append((prev, addedItem))
            } else {
                remainingAdded.append(addedItem)
            }
        }

        return RemoteDirectoryDiff(
            path: normPath,
            added: remainingAdded,
            modified: modified,
            renamed: renamed,
            deleted: rawDeleted,
            unchanged: unchanged,
            provider: listing.provider,
            canWrite: listing.canWrite
        )
    }

    private func hasRemoteChanged(
        existing: IndexedFileRecord,
        remote: RemoteFileItem,
        capabilities: DriverCapabilities
    ) -> Bool {
        if existing.isDir != remote.isDir { return true }
        if existing.isDir { return false }
        if existing.size != remote.size { return true }

        // Prefer hash comparison when the driver supports hashes
        if capabilities.supportsHash,
           let rHash = remote.preferredHash,
           let eAlgo = existing.hashAlgorithm, let eVal = existing.hashValue,
           rHash.algorithm == eAlgo {
            return rHash.value != eVal
        }

        // Fallback to reliable mtime with 2-second tolerance (handles FTP/FAT/SFTP rounding)
        if capabilities.hasReliableMtime,
           let rMod = remote.modified, let eMod = existing.remoteModified {
            return abs(rMod.timeIntervalSince(eMod)) > 2.0
        }

        return existing.contentVersion != remote.contentVersionFingerprint
    }

    private func cacheKey(siteID: UUID, path: String) -> String {
        "\(siteID.uuidString)::\(path)"
    }
}
