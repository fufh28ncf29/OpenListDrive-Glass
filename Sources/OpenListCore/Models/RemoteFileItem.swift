import Foundation

/// Path normalization utilities for OpenList POSIX-style virtual paths.
public enum OpenListPath {
    public static func normalize(_ raw: String) -> String {
        var p = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if p.isEmpty { return "/" }
        if !p.hasPrefix("/") { p = "/" + p }
        while p.contains("//") {
            p = p.replacingOccurrences(of: "//", with: "/")
        }
        if p.count > 1 && p.hasSuffix("/") {
            p.removeLast()
        }
        return p
    }

    public static func parent(of path: String) -> String {
        let norm = normalize(path)
        if norm == "/" { return "/" }
        guard let idx = norm.lastIndex(of: "/") else { return "/" }
        if idx == norm.startIndex { return "/" }
        return String(norm[..<idx])
    }

    public static func basename(of path: String) -> String {
        let norm = normalize(path)
        if norm == "/" { return "/" }
        guard let idx = norm.lastIndex(of: "/") else { return norm }
        return String(norm[norm.index(after: idx)...])
    }

    public static func joining(_ parent: String, _ child: String) -> String {
        let normParent = normalize(parent)
        let cleanChild = child.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if cleanChild.isEmpty { return normParent }
        if normParent == "/" { return "/" + cleanChild }
        return normParent + "/" + cleanChild
    }

    /// URL-encodes a full OpenList path for the `File-Path` upload header.
    public static func headerEncoded(_ path: String) -> String {
        let norm = normalize(path)
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return norm.addingPercentEncoding(withAllowedCharacters: allowed) ?? norm
    }
}

/// Normalized metadata of a file or directory on an OpenList server.
public struct RemoteFileItem: Codable, Hashable, Identifiable, Sendable {
    public var id: String { path }
    public let name: String
    public let path: String
    public let parentPath: String
    public let size: Int64
    public let isDir: Bool
    public let modified: Date?
    public let created: Date?
    public let sign: String
    public let thumb: String
    public let fileType: Int // 0=unknown, 1=folder, 2=video, 3=audio, 4=text, 5=image
    public let hashInfo: [String: String]
    public let provider: String?
    public let rawURL: String?
    public let canWrite: Bool

    public init(
        name: String,
        path: String,
        parentPath: String? = nil,
        size: Int64,
        isDir: Bool,
        modified: Date?,
        created: Date?,
        sign: String = "",
        thumb: String = "",
        fileType: Int = 0,
        hashInfo: [String: String] = [:],
        provider: String? = nil,
        rawURL: String? = nil,
        canWrite: Bool = true
    ) {
        let normalized = OpenListPath.normalize(path)
        self.name = name
        self.path = normalized
        self.parentPath = parentPath.map { OpenListPath.normalize($0) } ?? OpenListPath.parent(of: normalized)
        self.size = size
        self.isDir = isDir
        self.modified = modified
        self.created = created
        self.sign = sign
        self.thumb = thumb
        self.fileType = fileType
        self.hashInfo = hashInfo
        self.provider = provider
        self.rawURL = rawURL
        self.canWrite = canWrite
    }

    /// Preferred strong checksum string if reported by the storage driver.
    public var preferredHash: (algorithm: String, value: String)? {
        for algo in ["sha256", "sha1", "md5", "quickxor"] {
            if let v = hashInfo[algo], !v.isEmpty {
                return (algo, v.lowercased())
            }
        }
        return nil
    }

    /// Deterministic version fingerprint used by File Provider & Sync Engine
    /// when a storage driver lacks native revision IDs.
    public var contentVersionFingerprint: String {
        if let hash = preferredHash {
            return "h:\(hash.algorithm):\(hash.value):\(size)"
        }
        let mtimeMs = modified.map { Int64($0.timeIntervalSince1970 * 1000) } ?? 0
        return "m:\(size):\(mtimeMs):\(sign)"
    }
}

/// Represents a configured storage mount from `GET /api/admin/storage/list`.
public struct StorageMountInfo: Codable, Hashable, Identifiable, Sendable {
    public let id: Int
    public let mountPath: String
    public let driver: String
    public let status: String
    public let remark: String
    public let disabled: Bool
    public let order: Int
    public let cacheExpiration: Int
    public let webProxy: Bool
    public let enableSign: Bool
    public let totalSpaceBytes: Int64?
    public let freeSpaceBytes: Int64?
    public let webdavPolicy: String

    public init(
        id: Int,
        mountPath: String,
        driver: String,
        status: String,
        remark: String = "",
        disabled: Bool = false,
        order: Int = 0,
        cacheExpiration: Int = 30,
        webProxy: Bool = false,
        enableSign: Bool = false,
        totalSpaceBytes: Int64? = nil,
        freeSpaceBytes: Int64? = nil,
        webdavPolicy: String = ""
    ) {
        self.id = id
        self.mountPath = OpenListPath.normalize(mountPath)
        self.driver = driver
        self.status = status
        self.remark = remark
        self.disabled = disabled
        self.order = order
        self.cacheExpiration = cacheExpiration
        self.webProxy = webProxy
        self.enableSign = enableSign
        self.totalSpaceBytes = totalSpaceBytes
        self.freeSpaceBytes = freeSpaceBytes
        self.webdavPolicy = webdavPolicy
    }

    public var isHealthy: Bool {
        !disabled && status.lowercased() == "work"
    }

    public var usedSpaceBytes: Int64? {
        guard let total = totalSpaceBytes, let free = freeSpaceBytes, total >= free else { return nil }
        return total - free
    }

    /// True when this enabled storage uses a header-locked CDN driver (Quark/UC/Baidu/115)
    /// whose `webdav_policy` is not yet `native_proxy`.
    public var requiresWebDAVNativeProxy: Bool {
        guard !disabled else { return false }
        let d = driver.lowercased()
        let needsProxy = d == "quark"
            || d == "quarkoruc"
            || d == "uc"
            || d.hasPrefix("baidunetdisk")
            || d.hasPrefix("115")
        return needsProxy && webdavPolicy.lowercased() != "native_proxy"
    }
}

/// Paginated directory listing returned by OpenList `POST /api/fs/list`.
public struct DirectoryListing: Sendable {
    public let path: String
    public let items: [RemoteFileItem]
    public let total: Int
    public let provider: String
    public let canWrite: Bool
    public let readme: String

    public init(
        path: String,
        items: [RemoteFileItem],
        total: Int,
        provider: String,
        canWrite: Bool,
        readme: String = ""
    ) {
        self.path = OpenListPath.normalize(path)
        self.items = items
        self.total = total
        self.provider = provider
        self.canWrite = canWrite
        self.readme = readme
    }
}
