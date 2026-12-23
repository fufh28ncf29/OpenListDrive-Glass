import Foundation

/// Resolves application storage directories under `~/Library/Application Support/OpenListDrive`
/// without requiring App Sandbox or Apple Developer Team App Groups provisioning profiles.
/// Enforces strict per-site directory isolation for caches and temporary transfers.
public struct SharedContainer: Sendable {
    public static let appBundleIdentifier = "io.openlistdrive.app"

    public let rootURL: URL

    public init(rootURL: URL? = nil) {
        if let custom = rootURL {
            self.rootURL = custom
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
            self.rootURL = appSupport.appendingPathComponent("OpenListDrive", isDirectory: true)
        }
        ensureBaseDirectories()
    }

    public var configDirectoryURL: URL { rootURL.appendingPathComponent("Config", isDirectory: true) }
    public var databaseURL: URL { rootURL.appendingPathComponent("Database/metadata.sqlite", isDirectory: true) }
    public var logsDirectoryURL: URL { rootURL.appendingPathComponent("Logs", isDirectory: true) }
    public var localOpenListDataURL: URL { rootURL.appendingPathComponent("LocalOpenList/data", isDirectory: true) }
    public var localOpenListBackupsURL: URL { rootURL.appendingPathComponent("LocalOpenList/backups", isDirectory: true) }
    public var kernelDirectoryURL: URL { rootURL.appendingPathComponent("Kernel", isDirectory: true) }
    public var sitesDirectoryURL: URL { rootURL.appendingPathComponent("Sites", isDirectory: true) }
    public var cacheDirectoryURL: URL { rootURL.appendingPathComponent("Cache", isDirectory: true) }
    public var rcloneVfsCacheURL: URL { cacheDirectoryURL.appendingPathComponent("rclone-vfs", isDirectory: true) }
    public var photoThumbsDirectoryURL: URL { cacheDirectoryURL.appendingPathComponent("PhotoThumbs", isDirectory: true) }
    public var cinemaDirectoryURL: URL { rootURL.appendingPathComponent("Cinema", isDirectory: true) }

    public func siteRootURL(for siteID: UUID) -> URL {
        sitesDirectoryURL.appendingPathComponent(siteID.uuidString, isDirectory: true)
    }

    public func siteCacheURL(for siteID: UUID) -> URL {
        siteRootURL(for: siteID).appendingPathComponent("Cache", isDirectory: true)
    }

    public func siteTempURL(for siteID: UUID) -> URL {
        siteRootURL(for: siteID).appendingPathComponent("Temp", isDirectory: true)
    }

    public func ensureSiteDirectories(for siteID: UUID) {
        let fm = FileManager.default
        try? fm.createDirectory(at: siteCacheURL(for: siteID), withIntermediateDirectories: true)
        try? fm.createDirectory(at: siteTempURL(for: siteID), withIntermediateDirectories: true)
    }

    /// Computes a transparent 4-part local disk usage breakdown across SQLite indexes, rclone VFS cache,
    /// photo/media thumbnails, and offline/sync file caches so users always see exact disk footprint.
    public func computeStorageBreakdown() -> LocalStorageBreakdown {
        let indexBytes = Self.directoryOrFilesSize(at: databaseURL.deletingLastPathComponent())
        let rcloneBytes = Self.directoryOrFilesSize(at: rcloneVfsCacheURL)
        let photoThumbBytes = Self.directoryOrFilesSize(at: photoThumbsDirectoryURL)
            + Self.directoryOrFilesSize(at: cinemaDirectoryURL)
            + Self.directoryOrFilesSize(at: cacheDirectoryURL.appendingPathComponent("Thumbnails", isDirectory: true))
        let syncBytes = Self.directoryOrFilesSize(at: sitesDirectoryURL)
        return LocalStorageBreakdown(
            indexDatabaseBytes: indexBytes,
            rcloneVfsCacheBytes: rcloneBytes,
            mediaAndPhotoThumbBytes: photoThumbBytes,
            syncFileCacheBytes: syncBytes
        )
    }

    public static func directoryOrFilesSize(at url: URL) -> Int64 {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return 0 }
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { return 0 }
        if !isDir.boolValue {
            let vals = try? url.resourceValues(forKeys: [.totalFileAllocatedSizeKey, .fileSizeKey])
            return Int64(vals?.totalFileAllocatedSize ?? vals?.fileSize ?? 0)
        }
        guard let enumerator = fm.enumerator(
            at: url,
            includingPropertiesForKeys: [.isRegularFileKey, .totalFileAllocatedSizeKey, .fileSizeKey],
            options: []
        ) else { return 0 }
        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            guard let vals = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .totalFileAllocatedSizeKey, .fileSizeKey]),
                  vals.isRegularFile == true else { continue }
            total += Int64(vals.totalFileAllocatedSize ?? vals.fileSize ?? 0)
        }
        return total
    }

    private func ensureBaseDirectories() {
        let fm = FileManager.default
        let dirs = [
            rootURL,
            configDirectoryURL,
            databaseURL.deletingLastPathComponent(),
            logsDirectoryURL,
            localOpenListDataURL,
            localOpenListBackupsURL,
            kernelDirectoryURL,
            sitesDirectoryURL,
            cacheDirectoryURL,
            rcloneVfsCacheURL,
            photoThumbsDirectoryURL
        ]
        for dir in dirs {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
    }
}

public struct LocalStorageBreakdown: Sendable, Hashable {
    public let indexDatabaseBytes: Int64
    public let rcloneVfsCacheBytes: Int64
    public let mediaAndPhotoThumbBytes: Int64
    public let syncFileCacheBytes: Int64

    public var totalBytes: Int64 {
        indexDatabaseBytes + rcloneVfsCacheBytes + mediaAndPhotoThumbBytes + syncFileCacheBytes
    }

    public static let zero = LocalStorageBreakdown(
        indexDatabaseBytes: 0,
        rcloneVfsCacheBytes: 0,
        mediaAndPhotoThumbBytes: 0,
        syncFileCacheBytes: 0
    )

    public init(
        indexDatabaseBytes: Int64,
        rcloneVfsCacheBytes: Int64,
        mediaAndPhotoThumbBytes: Int64,
        syncFileCacheBytes: Int64
    ) {
        self.indexDatabaseBytes = indexDatabaseBytes
        self.rcloneVfsCacheBytes = rcloneVfsCacheBytes
        self.mediaAndPhotoThumbBytes = mediaAndPhotoThumbBytes
        self.syncFileCacheBytes = syncFileCacheBytes
    }
}
