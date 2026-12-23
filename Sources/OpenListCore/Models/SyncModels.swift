import Foundation

/// Sync state of an individual tracked item in the local metadata index.
public enum SyncItemState: String, Codable, Sendable {
    case cloudOnly = "cloud_only"
    case downloading = "downloading"
    case synced = "synced"
    case localModified = "local_modified"
    case uploading = "uploading"
    case conflict = "conflict"
    case error = "error"
    case deletedLocally = "deleted_locally"
    case deletedRemotely = "deleted_remotely"

    public var displayName: String {
        switch self {
        case .cloudOnly: return "仅云端"
        case .downloading: return "下载中"
        case .synced: return "已同步"
        case .localModified: return "待上传"
        case .uploading: return "上传中"
        case .conflict: return "存在冲突"
        case .error: return "同步错误"
        case .deletedLocally: return "本地已删除"
        case .deletedRemotely: return "云端已删除"
        }
    }

    /// True if evicting or deleting the local copy would risk losing unconfirmed user edits.
    public var hasUnuploadedLocalData: Bool {
        switch self {
        case .localModified, .uploading, .conflict, .error:
            return true
        default:
            return false
        }
    }
}

/// Persistent metadata record bridging stable File Provider / Sync IDs to OpenList paths.
public struct IndexedFileRecord: Codable, Hashable, Identifiable, Sendable {
    public let id: String // Stable UUID string (used as NSFileProviderItemIdentifier.rawValue)
    public let siteID: UUID
    public var remotePath: String
    public var parentID: String // "NSFileProviderRootContainerItemIdentifier" for root children, or parent UUID
    public var name: String
    public var isDir: Bool
    public var size: Int64
    public var remoteModified: Date?
    public var localModified: Date?
    public var contentVersion: String
    public var metadataVersion: String
    public var hashAlgorithm: String?
    public var hashValue: String?
    public var provider: String?
    public var canWrite: Bool
    public var syncState: SyncItemState
    public var isPinnedOffline: Bool
    public var localCachePath: String?
    public var lastSyncedAt: Date?
    public var lastError: String?
    public var generation: Int64

    public init(
        id: String = UUID().uuidString,
        siteID: UUID,
        remotePath: String,
        parentID: String,
        name: String,
        isDir: Bool,
        size: Int64,
        remoteModified: Date? = nil,
        localModified: Date? = nil,
        contentVersion: String,
        metadataVersion: String = "1",
        hashAlgorithm: String? = nil,
        hashValue: String? = nil,
        provider: String? = nil,
        canWrite: Bool = true,
        syncState: SyncItemState = .cloudOnly,
        isPinnedOffline: Bool = false,
        localCachePath: String? = nil,
        lastSyncedAt: Date? = nil,
        lastError: String? = nil,
        generation: Int64 = 1
    ) {
        self.id = id
        self.siteID = siteID
        self.remotePath = OpenListPath.normalize(remotePath)
        self.parentID = parentID
        self.name = name
        self.isDir = isDir
        self.size = size
        self.remoteModified = remoteModified
        self.localModified = localModified
        self.contentVersion = contentVersion
        self.metadataVersion = metadataVersion
        self.hashAlgorithm = hashAlgorithm
        self.hashValue = hashValue
        self.provider = provider
        self.canWrite = canWrite
        self.syncState = syncState
        self.isPinnedOffline = isPinnedOffline
        self.localCachePath = localCachePath
        self.lastSyncedAt = lastSyncedAt
        self.lastError = lastError
        self.generation = generation
    }
}

/// Standalone local folder bidirectional sync configuration (via FSEvents).
/// Strictly validated so it NEVER overlaps a File Provider domain root (`~/Library/CloudStorage`).
public struct FolderSyncTask: Codable, Identifiable, Hashable, Sendable {
    public let id: UUID
    public var siteID: UUID
    public var name: String
    public var localFolderPath: String
    public var remoteFolderPath: String
    public var direction: SyncDirection
    public var enabled: Bool
    public var selectiveSubpaths: [String] // Empty means sync everything
    public var ignorePatterns: [String]
    public var pollIntervalSeconds: TimeInterval
    public var lastSyncAt: Date?
    public var lastStatus: String

    public enum SyncDirection: String, Codable, CaseIterable, Sendable {
        case bidirectional = "bidirectional"
        case uploadOnly = "upload_only"
        case autoBackup = "auto_backup"
        case downloadOnly = "download_only"

        public var displayName: String {
            switch self {
            case .bidirectional: return "双向同步"
            case .uploadOnly: return "单向上传（同步删除）"
            case .autoBackup: return "自动备份（仅上传，永不删除云端）"
            case .downloadOnly: return "单向下载"
            }
        }
    }

    public init(
        id: UUID = UUID(),
        siteID: UUID,
        name: String,
        localFolderPath: String,
        remoteFolderPath: String,
        direction: SyncDirection = .bidirectional,
        enabled: Bool = true,
        selectiveSubpaths: [String] = [],
        ignorePatterns: [String] = IgnoreRuleMatcher.defaultPatterns,
        pollIntervalSeconds: TimeInterval = 30,
        lastSyncAt: Date? = nil,
        lastStatus: String = "等待首次同步"
    ) {
        self.id = id
        self.siteID = siteID
        self.name = name
        self.localFolderPath = localFolderPath
        self.remoteFolderPath = OpenListPath.normalize(remoteFolderPath)
        self.direction = direction
        self.enabled = enabled
        self.selectiveSubpaths = selectiveSubpaths
        self.ignorePatterns = ignorePatterns
        self.pollIntervalSeconds = pollIntervalSeconds
        self.lastSyncAt = lastSyncAt
        self.lastStatus = lastStatus
    }
}

/// Record of a detected file conflict where a conflict copy was safely preserved.
public struct SyncConflictRecord: Codable, Identifiable, Hashable, Sendable {
    public let id: UUID
    public let siteID: UUID
    public let originalPath: String
    public let conflictCopyPath: String
    public let reason: String
    public let detectedAt: Date
    public var resolved: Bool

    public init(
        id: UUID = UUID(),
        siteID: UUID,
        originalPath: String,
        conflictCopyPath: String,
        reason: String,
        detectedAt: Date = Date(),
        resolved: Bool = false
    ) {
        self.id = id
        self.siteID = siteID
        self.originalPath = originalPath
        self.conflictCopyPath = conflictCopyPath
        self.reason = reason
        self.detectedAt = detectedAt
        self.resolved = resolved
    }
}

/// Evaluates glob-style ignore rules (.DS_Store, temporary Office/Finder files, .git, etc.).
public enum IgnoreRuleMatcher {
    public static let defaultPatterns: [String] = [
        ".DS_Store",
        "._*",
        ".Spotlight-V100",
        ".Trashes",
        ".fseventsd",
        ".TemporaryItems",
        "~$*",
        "*.tmp",
        "*.part",
        "*.crdownload",
        ".openlistdrive.tmp*"
    ]

    public static func shouldIgnore(path: String, patterns: [String]) -> Bool {
        let components = path.split(separator: "/").map(String.init)
        guard let filename = components.last else { return false }
        for pattern in patterns {
            let trimmed = pattern.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }
            if fnmatchWildcard(pattern: trimmed, text: filename) || fnmatchWildcard(pattern: trimmed, text: path) {
                return true
            }
            for component in components where fnmatchWildcard(pattern: trimmed, text: component) {
                return true
            }
        }
        return false
    }

    private static func fnmatchWildcard(pattern: String, text: String) -> Bool {
        let regexPattern = "^" + NSRegularExpression.escapedPattern(for: pattern)
            .replacingOccurrences(of: "\\*", with: ".*")
            .replacingOccurrences(of: "\\?", with: ".") + "$"
        return text.range(of: regexPattern, options: .regularExpression) != nil
    }
}

/// Global engine state shown in Menu Bar and Main Window.
public enum SyncEngineStatus: String, Codable, Sendable {
    case idle
    case syncing
    case pausedByUser
    case pausedAuthExpired
    case pausedMassDeleteGuard
    case offline
    case error

    public var displayName: String {
        switch self {
        case .idle: return "已同步"
        case .syncing: return "正在同步"
        case .pausedByUser: return "已暂停"
        case .pausedAuthExpired: return "认证失效，已暂停"
        case .pausedMassDeleteGuard: return "触发批量删除保护，等待确认"
        case .offline: return "网络已断开"
        case .error: return "同步异常（未全部同步）"
        }
    }
}
