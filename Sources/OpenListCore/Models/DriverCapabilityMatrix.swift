import Foundation

/// Capabilities supported by a given OpenList storage driver.
/// Never assumes every driver supports stable IDs, reliable mtime, hashes, atomic rename,
/// server-side copy/move, or incremental change feeds.
public struct DriverCapabilities: Codable, Hashable, Sendable {
    public let driverName: String
    public let category: DriverCategory
    public let supportsRead: Bool
    public let supportsWrite: Bool
    public let supportsMkdir: Bool
    public let supportsRename: Bool
    public let supportsAtomicMove: Bool
    public let supportsServerCopy: Bool
    public let supportsDelete: Bool
    public let supportsHash: Bool
    public let hashAlgorithms: [String]
    public let hasReliableMtime: Bool
    public let hasStableServerID: Bool
    public let supportsRangeDownload: Bool
    public let supportsResumableUpload: Bool
    public let supportsRecycleBin: Bool
    public let supportsFileHistory: Bool
    public let supportsIncrementalChanges: Bool
    public let recommendedPollIntervalSeconds: TimeInterval
    public let notes: String

    public enum DriverCategory: String, Codable, Sendable {
        case local = "本地存储"
        case objectStorage = "对象存储 (S3/OSS/R2)"
        case networkProtocol = "网络协议 (WebDAV/SMB/SFTP/FTP)"
        case globalCloud = "国际网盘 (OneDrive/Google Drive/Dropbox)"
        case domesticCloud = "国内网盘 (阿里云盘/百度/夸克/115/123)"
        case readOnlyMedia = "只读 / 媒体 / 分享源"
        case virtualAggregate = "虚拟 / 加密 / 聚合驱动"
        case unknown = "未知驱动（保守策略）"
    }

    public init(
        driverName: String,
        category: DriverCategory,
        supportsRead: Bool = true,
        supportsWrite: Bool,
        supportsMkdir: Bool,
        supportsRename: Bool,
        supportsAtomicMove: Bool,
        supportsServerCopy: Bool,
        supportsDelete: Bool,
        supportsHash: Bool,
        hashAlgorithms: [String] = [],
        hasReliableMtime: Bool,
        hasStableServerID: Bool,
        supportsRangeDownload: Bool = true,
        supportsResumableUpload: Bool = false,
        supportsRecycleBin: Bool = false,
        supportsFileHistory: Bool = false,
        supportsIncrementalChanges: Bool = false,
        recommendedPollIntervalSeconds: TimeInterval = 30,
        notes: String = ""
    ) {
        self.driverName = driverName
        self.category = category
        self.supportsRead = supportsRead
        self.supportsWrite = supportsWrite
        self.supportsMkdir = supportsMkdir
        self.supportsRename = supportsRename
        self.supportsAtomicMove = supportsAtomicMove
        self.supportsServerCopy = supportsServerCopy
        self.supportsDelete = supportsDelete
        self.supportsHash = supportsHash
        self.hashAlgorithms = hashAlgorithms
        self.hasReliableMtime = hasReliableMtime
        self.hasStableServerID = hasStableServerID
        self.supportsRangeDownload = supportsRangeDownload
        self.supportsResumableUpload = supportsResumableUpload
        self.supportsRecycleBin = supportsRecycleBin
        self.supportsFileHistory = supportsFileHistory
        self.supportsIncrementalChanges = supportsIncrementalChanges
        self.recommendedPollIntervalSeconds = recommendedPollIntervalSeconds
        self.notes = notes
    }
}

/// Effective runtime capabilities computed from Driver Capabilities + User Permissions + Server `write` flag.
public struct EffectiveFileCapabilities: Hashable, Sendable {
    public let canRead: Bool
    public let canWrite: Bool
    public let canAddChildren: Bool
    public let canRename: Bool
    public let canReparent: Bool
    public let canDelete: Bool
    public let canCopy: Bool
    public let canVerifyChecksum: Bool
    public let canUseRecycleBin: Bool

    public init(
        canRead: Bool,
        canWrite: Bool,
        canAddChildren: Bool,
        canRename: Bool,
        canReparent: Bool,
        canDelete: Bool,
        canCopy: Bool,
        canVerifyChecksum: Bool,
        canUseRecycleBin: Bool
    ) {
        self.canRead = canRead
        self.canWrite = canWrite
        self.canAddChildren = canAddChildren
        self.canRename = canRename
        self.canReparent = canReparent
        self.canDelete = canDelete
        self.canCopy = canCopy
        self.canVerifyChecksum = canVerifyChecksum
        self.canUseRecycleBin = canUseRecycleBin
    }
}

/// Registry of OpenList storage driver capabilities.
/// Unknown drivers default to a conservative profile that never assumes hash, stable ID,
/// atomic rename, or incremental change feeds.
public enum DriverCapabilityMatrix {
    public static let allKnownProfiles: [DriverCapabilities] = [
        DriverCapabilities(
            driverName: "Local",
            category: .local,
            supportsWrite: true,
            supportsMkdir: true,
            supportsRename: true,
            supportsAtomicMove: true,
            supportsServerCopy: true,
            supportsDelete: true,
            supportsHash: false,
            hashAlgorithms: [],
            hasReliableMtime: true,
            hasStableServerID: false,
            supportsRangeDownload: true,
            supportsResumableUpload: false,
            supportsRecycleBin: true,
            supportsFileHistory: false,
            supportsIncrementalChanges: false,
            recommendedPollIntervalSeconds: 10,
            notes: "本地文件系统驱动，mtime 可靠，可选配置回收站目录，默认不返回 hash。"
        ),
        DriverCapabilities(
            driverName: "S3",
            category: .objectStorage,
            supportsWrite: true,
            supportsMkdir: true,
            supportsRename: true,
            supportsAtomicMove: false,
            supportsServerCopy: true,
            supportsDelete: true,
            supportsHash: true,
            hashAlgorithms: ["md5"],
            hasReliableMtime: true,
            hasStableServerID: false,
            supportsRangeDownload: true,
            supportsResumableUpload: false,
            supportsRecycleBin: false,
            supportsFileHistory: false,
            supportsIncrementalChanges: false,
            recommendedPollIntervalSeconds: 30,
            notes: "S3/R2/OSS/MinIO 对象存储：重命名/移动通过服务端 Copy+Delete 实现，非原语原子操作；多段上传 ETag 非标准 MD5。"
        ),
        DriverCapabilities(
            driverName: "WebDav",
            category: .networkProtocol,
            supportsWrite: true,
            supportsMkdir: true,
            supportsRename: true,
            supportsAtomicMove: true,
            supportsServerCopy: true,
            supportsDelete: true,
            supportsHash: false,
            hashAlgorithms: [],
            hasReliableMtime: true,
            hasStableServerID: false,
            supportsRangeDownload: true,
            supportsResumableUpload: false,
            supportsRecycleBin: false,
            supportsFileHistory: false,
            supportsIncrementalChanges: false,
            recommendedPollIntervalSeconds: 20,
            notes: "WebDAV 协议驱动：校验和支持取决于上游服务实现，默认按 mtime + size 检测变更。"
        ),
        DriverCapabilities(
            driverName: "SMB",
            category: .networkProtocol,
            supportsWrite: true,
            supportsMkdir: true,
            supportsRename: true,
            supportsAtomicMove: true,
            supportsServerCopy: false,
            supportsDelete: true,
            supportsHash: false,
            hasReliableMtime: true,
            hasStableServerID: false,
            supportsRangeDownload: true,
            supportsResumableUpload: false,
            recommendedPollIntervalSeconds: 15,
            notes: "SMB 局域网共享：支持原语重命名和移动，跨目录复制由 OpenList 流式任务执行。"
        ),
        DriverCapabilities(
            driverName: "SFTP",
            category: .networkProtocol,
            supportsWrite: true,
            supportsMkdir: true,
            supportsRename: true,
            supportsAtomicMove: true,
            supportsServerCopy: false,
            supportsDelete: true,
            supportsHash: false,
            hasReliableMtime: true,
            hasStableServerID: false,
            supportsRangeDownload: true,
            supportsResumableUpload: false,
            recommendedPollIntervalSeconds: 20,
            notes: "SFTP 驱动：mtime 精度为秒级，无标准校验和接口。"
        ),
        DriverCapabilities(
            driverName: "FTP",
            category: .networkProtocol,
            supportsWrite: true,
            supportsMkdir: true,
            supportsRename: true,
            supportsAtomicMove: true,
            supportsServerCopy: false,
            supportsDelete: true,
            supportsHash: false,
            hasReliableMtime: false,
            hasStableServerID: false,
            supportsRangeDownload: true,
            supportsResumableUpload: false,
            recommendedPollIntervalSeconds: 45,
            notes: "FTP 驱动：部分服务端 LIST 时间无秒精度或时区偏移，需以 size+宽容时间窗口判定变更。"
        ),
        DriverCapabilities(
            driverName: "Onedrive",
            category: .globalCloud,
            supportsWrite: true,
            supportsMkdir: true,
            supportsRename: true,
            supportsAtomicMove: true,
            supportsServerCopy: true,
            supportsDelete: true,
            supportsHash: true,
            hashAlgorithms: ["sha1", "sha256", "quickxor"],
            hasReliableMtime: true,
            hasStableServerID: true,
            supportsRangeDownload: true,
            supportsResumableUpload: true,
            supportsRecycleBin: true,
            supportsFileHistory: true,
            supportsIncrementalChanges: false,
            recommendedPollIntervalSeconds: 30,
            notes: "OneDrive / SharePoint：支持 Graph 校验和与分片上传，OpenList 统一接口未暴露 Graph delta token，因此仍采用限流目录扫描。"
        ),
        DriverCapabilities(
            driverName: "GoogleDrive",
            category: .globalCloud,
            supportsWrite: true,
            supportsMkdir: true,
            supportsRename: true,
            supportsAtomicMove: true,
            supportsServerCopy: true,
            supportsDelete: true,
            supportsHash: true,
            hashAlgorithms: ["md5", "sha1", "sha256"],
            hasReliableMtime: true,
            hasStableServerID: true,
            supportsRangeDownload: true,
            supportsResumableUpload: true,
            supportsRecycleBin: true,
            supportsFileHistory: true,
            supportsIncrementalChanges: false,
            recommendedPollIntervalSeconds: 30,
            notes: "Google Drive：支持 MD5/SHA256 与大文件分片上传，受 API 配额限制需限流轮询。"
        ),
        DriverCapabilities(
            driverName: "Dropbox",
            category: .globalCloud,
            supportsWrite: true,
            supportsMkdir: true,
            supportsRename: true,
            supportsAtomicMove: true,
            supportsServerCopy: true,
            supportsDelete: true,
            supportsHash: true,
            hashAlgorithms: ["sha256"],
            hasReliableMtime: true,
            hasStableServerID: true,
            supportsRangeDownload: true,
            supportsResumableUpload: true,
            supportsRecycleBin: true,
            supportsFileHistory: true,
            recommendedPollIntervalSeconds: 30,
            notes: "Dropbox：支持服务端移动/复制与分片上传。"
        ),
        DriverCapabilities(
            driverName: "AliyundriveOpen",
            category: .domesticCloud,
            supportsWrite: true,
            supportsMkdir: true,
            supportsRename: true,
            supportsAtomicMove: true,
            supportsServerCopy: true,
            supportsDelete: true,
            supportsHash: true,
            hashAlgorithms: ["sha1"],
            hasReliableMtime: true,
            hasStableServerID: true,
            supportsRangeDownload: true,
            supportsResumableUpload: true,
            supportsRecycleBin: true,
            recommendedPollIntervalSeconds: 60,
            notes: "阿里云盘 Open：支持 SHA1 秒传与校验；注意接口限流与第三方下载限速。"
        ),
        DriverCapabilities(
            driverName: "BaiduNetdisk",
            category: .domesticCloud,
            supportsWrite: true,
            supportsMkdir: true,
            supportsRename: true,
            supportsAtomicMove: true,
            supportsServerCopy: true,
            supportsDelete: true,
            supportsHash: true,
            hashAlgorithms: ["md5"],
            hasReliableMtime: true,
            hasStableServerID: true,
            supportsRangeDownload: true,
            supportsResumableUpload: true,
            supportsRecycleBin: true,
            recommendedPollIntervalSeconds: 60,
            notes: "百度网盘：高频扫描易触发风控限流，建议较长轮询间隔。"
        ),
        DriverCapabilities(
            driverName: "Quark",
            category: .domesticCloud,
            supportsWrite: true,
            supportsMkdir: true,
            supportsRename: true,
            supportsAtomicMove: true,
            supportsServerCopy: false,
            supportsDelete: true,
            supportsHash: true,
            hashAlgorithms: ["md5", "sha1"],
            hasReliableMtime: true,
            hasStableServerID: true,
            supportsRangeDownload: true,
            supportsResumableUpload: false,
            supportsRecycleBin: true,
            recommendedPollIntervalSeconds: 60,
            notes: "夸克网盘：Cookie/令牌失效后需重新认证；不支持跨账号原语复制。"
        ),
        DriverCapabilities(
            driverName: "115 Cloud",
            category: .domesticCloud,
            supportsWrite: true,
            supportsMkdir: true,
            supportsRename: true,
            supportsAtomicMove: true,
            supportsServerCopy: true,
            supportsDelete: true,
            supportsHash: true,
            hashAlgorithms: ["sha1"],
            hasReliableMtime: true,
            hasStableServerID: true,
            supportsRangeDownload: true,
            supportsResumableUpload: false,
            supportsRecycleBin: true,
            recommendedPollIntervalSeconds: 90,
            notes: "115 网盘：接口风控严格，客户端强制对列表请求做缓存与限流。"
        ),
        DriverCapabilities(
            driverName: "123Pan",
            category: .domesticCloud,
            supportsWrite: true,
            supportsMkdir: true,
            supportsRename: true,
            supportsAtomicMove: true,
            supportsServerCopy: false,
            supportsDelete: true,
            supportsHash: true,
            hashAlgorithms: ["md5"],
            hasReliableMtime: true,
            hasStableServerID: true,
            supportsRangeDownload: true,
            supportsResumableUpload: false,
            supportsRecycleBin: true,
            recommendedPollIntervalSeconds: 60,
            notes: "123 云盘：支持 MD5 校验，下载流量和直链策略受账号套餐限制。"
        ),
        DriverCapabilities(
            driverName: "PikPak",
            category: .domesticCloud,
            supportsWrite: true,
            supportsMkdir: true,
            supportsRename: true,
            supportsAtomicMove: true,
            supportsServerCopy: true,
            supportsDelete: true,
            supportsHash: true,
            hashAlgorithms: ["md5"],
            hasReliableMtime: true,
            hasStableServerID: true,
            supportsRangeDownload: true,
            supportsResumableUpload: false,
            supportsRecycleBin: true,
            recommendedPollIntervalSeconds: 60,
            notes: "PikPak 网盘驱动。"
        ),
        DriverCapabilities(
            driverName: "Alias",
            category: .virtualAggregate,
            supportsWrite: false,
            supportsMkdir: false,
            supportsRename: false,
            supportsAtomicMove: false,
            supportsServerCopy: false,
            supportsDelete: false,
            supportsHash: false,
            hasReliableMtime: false,
            hasStableServerID: false,
            supportsRangeDownload: true,
            recommendedPollIntervalSeconds: 60,
            notes: "OpenList 虚拟聚合驱动：默认视为只读，实际写能力由 OpenList 响应的 `write` 字段动态决定。"
        ),
        DriverCapabilities(
            driverName: "Crypt",
            category: .virtualAggregate,
            supportsWrite: true,
            supportsMkdir: true,
            supportsRename: true,
            supportsAtomicMove: true,
            supportsServerCopy: false,
            supportsDelete: true,
            supportsHash: false,
            hasReliableMtime: true,
            hasStableServerID: false,
            supportsRangeDownload: true,
            recommendedPollIntervalSeconds: 30,
            notes: "OpenList 加密驱动：密文大小与明文不同，不提供原始明文校验和。"
        ),
        DriverCapabilities(
            driverName: "UrlTree",
            category: .readOnlyMedia,
            supportsWrite: false,
            supportsMkdir: false,
            supportsRename: false,
            supportsAtomicMove: false,
            supportsServerCopy: false,
            supportsDelete: false,
            supportsHash: false,
            hasReliableMtime: false,
            hasStableServerID: false,
            supportsRangeDownload: true,
            recommendedPollIntervalSeconds: 300,
            notes: "静态 URL 树，严格只读。"
        ),
        DriverCapabilities(
            driverName: "GithubReleases",
            category: .readOnlyMedia,
            supportsWrite: false,
            supportsMkdir: false,
            supportsRename: false,
            supportsAtomicMove: false,
            supportsServerCopy: false,
            supportsDelete: false,
            supportsHash: false,
            hasReliableMtime: true,
            hasStableServerID: false,
            supportsRangeDownload: true,
            recommendedPollIntervalSeconds: 300,
            notes: "GitHub Releases 索引驱动，严格只读。"
        )
    ]

    /// Resolves capabilities for any OpenList `provider` string using exact and normalized prefix matching.
    public static func capabilities(for driverName: String?) -> DriverCapabilities {
        guard let raw = driverName?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return conservativeUnknown(named: "Unknown")
        }
        let lower = raw.lowercased()

        if let exact = allKnownProfiles.first(where: { $0.driverName.lowercased() == lower }) {
            return exact
        }

        // Normalize common OpenList driver variants
        if lower.contains("local") { return allKnownProfiles[0] }
        if lower.contains("s3") || lower.contains("oss") || lower.contains("cos") || lower.contains("obs") || lower.contains("r2") || lower.contains("minio") || lower.contains("b2") {
            return allKnownProfiles[1]
        }
        if lower.contains("webdav") || lower.contains("nextcloud") || lower.contains("owncloud") {
            return allKnownProfiles[2]
        }
        if lower.contains("smb") { return allKnownProfiles[3] }
        if lower.contains("sftp") { return allKnownProfiles[4] }
        if lower.contains("ftp") { return allKnownProfiles[5] }
        if lower.contains("onedrive") || lower.contains("sharepoint") { return allKnownProfiles[6] }
        if lower.contains("google") { return allKnownProfiles[7] }
        if lower.contains("dropbox") { return allKnownProfiles[8] }
        if lower.contains("aliyun") { return allKnownProfiles[9] }
        if lower.contains("baidu") { return allKnownProfiles[10] }
        if lower.contains("quark") || lower.contains("uc") { return allKnownProfiles[11] }
        if lower.contains("115") { return allKnownProfiles[12] }
        if lower.contains("123") { return allKnownProfiles[13] }
        if lower.contains("pikpak") { return allKnownProfiles[14] }
        if lower.contains("alias") { return allKnownProfiles[15] }
        if lower.contains("crypt") { return allKnownProfiles[16] }
        if lower.contains("url") || lower.contains("github") || lower.contains("emby") || lower.contains("strm") || lower.contains("share") {
            return DriverCapabilities(
                driverName: raw,
                category: .readOnlyMedia,
                supportsWrite: false,
                supportsMkdir: false,
                supportsRename: false,
                supportsAtomicMove: false,
                supportsServerCopy: false,
                supportsDelete: false,
                supportsHash: false,
                hasReliableMtime: false,
                hasStableServerID: false,
                supportsRangeDownload: true,
                recommendedPollIntervalSeconds: 300,
                notes: "只读或分享类驱动，禁用写入和删除操作。"
            )
        }

        return conservativeUnknown(named: raw)
    }

    /// Unknown drivers are NEVER assumed to have hashes, stable IDs, reliable mtime, or atomic moves.
    public static func conservativeUnknown(named name: String) -> DriverCapabilities {
        DriverCapabilities(
            driverName: name,
            category: .unknown,
            supportsRead: true,
            supportsWrite: true,
            supportsMkdir: true,
            supportsRename: true,
            supportsAtomicMove: false,
            supportsServerCopy: false,
            supportsDelete: true,
            supportsHash: false,
            hashAlgorithms: [],
            hasReliableMtime: false,
            hasStableServerID: false,
            supportsRangeDownload: true,
            supportsResumableUpload: false,
            supportsRecycleBin: false,
            supportsFileHistory: false,
            supportsIncrementalChanges: false,
            recommendedPollIntervalSeconds: 60,
            notes: "未知 OpenList 驱动：采用保守策略（不假设稳定 ID、Hash、可靠 mtime 或原语移动），写权限由服务端 `write` 字段及用户权限控制。"
        )
    }

    /// Combines driver capabilities, user permission bitmask, and directory-level `write` flag.
    public static func effectiveCapabilities(
        driverName: String?,
        user: UserAccountInfo?,
        directoryCanWrite: Bool
    ) -> EffectiveFileCapabilities {
        let driver = capabilities(for: driverName)
        let allowWriteByUser = user?.canWrite ?? true
        let allowRenameByUser = user?.canRename ?? true
        let allowMoveByUser = user?.canMove ?? true
        let allowCopyByUser = user?.canCopy ?? true
        let allowRemoveByUser = user?.canRemove ?? true

        let canWrite = driver.supportsWrite && directoryCanWrite && allowWriteByUser
        return EffectiveFileCapabilities(
            canRead: driver.supportsRead,
            canWrite: canWrite,
            canAddChildren: driver.supportsMkdir && directoryCanWrite && allowWriteByUser,
            canRename: driver.supportsRename && directoryCanWrite && allowRenameByUser,
            canReparent: (driver.supportsAtomicMove || driver.supportsWrite) && directoryCanWrite && allowMoveByUser,
            canDelete: driver.supportsDelete && directoryCanWrite && allowRemoveByUser,
            canCopy: allowCopyByUser,
            canVerifyChecksum: driver.supportsHash,
            canUseRecycleBin: driver.supportsRecycleBin
        )
    }
}
