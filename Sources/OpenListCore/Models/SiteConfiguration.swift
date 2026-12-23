import Foundation

/// Operating mode of OpenList Drive.
public enum OperationMode: String, Codable, CaseIterable, Sendable, Identifiable {
    case localServer = "local"
    case remoteClient = "remote"
    case hybrid = "hybrid"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .localServer: return "本地服务端模式"
        case .remoteClient: return "远程客户端模式"
        case .hybrid: return "混合模式"
        }
    }

    public var subtitle: String {
        switch self {
        case .localServer: return "运行内置 OpenList 内核并挂载本地与云端存储"
        case .remoteClient: return "直接连接 NAS / VPS / Docker 上的远程 OpenList 或独立 WebDAV 服务器"
        case .hybrid: return "同时管理本地 OpenList、多个远程站点与 WebDAV 服务器，凭据与缓存严格隔离"
        }
    }
}

/// Kind of backend server managed by OpenList Drive.
public enum SiteKind: String, Codable, CaseIterable, Sendable, Identifiable {
    case localOpenList = "local_openlist"
    case remoteOpenList = "remote_openlist"
    case webdav = "webdav"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .localOpenList: return "本机 OpenList"
        case .remoteOpenList: return "远程 OpenList (NAS/VPS/Docker)"
        case .webdav: return "独立 WebDAV 服务器"
        }
    }
}

/// Authentication / connectivity state of a site.
public enum SiteAuthState: String, Codable, Sendable {
    case authenticated
    case expired
    case unauthorized
    case unreachable
    case unknown

    public var displayName: String {
        switch self {
        case .authenticated: return "已连接"
        case .expired: return "认证已过期（同步已暂停）"
        case .unauthorized: return "凭据无效"
        case .unreachable: return "无法连接"
        case .unknown: return "未连接"
        }
    }

    public var blocksSync: Bool {
        self == .expired || self == .unauthorized
    }
}

/// Configuration of a managed server instance (Local OpenList, Remote OpenList, or Standalone WebDAV).
/// Passwords and tokens are stored securely via `CredentialStoreProtocol` keyed by `id`.
public struct SiteProfile: Codable, Identifiable, Hashable, Sendable {
    public var id: UUID
    public var name: String
    public var kind: SiteKind
    public var baseURLString: String
    public var username: String
    public var rootPath: String
    public var enabled: Bool
    public var autoMountWebDAV: Bool
    public var localPort: Int
    public var allowLANAccess: Bool
    public var readOnlyStoragePaths: [String]
    public var createdAt: Date
    public var lastConnectedAt: Date?
    public var serverVersion: String?
    public var authState: SiteAuthState

    public var isLocal: Bool {
        kind == .localOpenList
    }

    public var isWebDAV: Bool {
        kind == .webdav
    }

    public init(
        id: UUID = UUID(),
        name: String,
        kind: SiteKind = .remoteOpenList,
        baseURLString: String,
        isLocal: Bool? = nil,
        username: String = "admin",
        rootPath: String = "/",
        enabled: Bool = true,
        autoMountWebDAV: Bool = false,
        localPort: Int = 5244,
        allowLANAccess: Bool = false,
        readOnlyStoragePaths: [String] = [],
        createdAt: Date = Date(),
        lastConnectedAt: Date? = nil,
        serverVersion: String? = nil,
        authState: SiteAuthState = .unknown
    ) {
        self.id = id
        self.name = name
        if let isLocal {
            self.kind = isLocal ? .localOpenList : (kind == .localOpenList ? .remoteOpenList : kind)
        } else {
            self.kind = kind
        }
        self.baseURLString = baseURLString
        self.username = username
        self.rootPath = OpenListPath.normalize(rootPath)
        self.enabled = enabled
        self.autoMountWebDAV = autoMountWebDAV
        self.localPort = localPort
        self.allowLANAccess = allowLANAccess
        self.readOnlyStoragePaths = readOnlyStoragePaths.map { OpenListPath.normalize($0) }
        self.createdAt = createdAt
        self.lastConnectedAt = lastConnectedAt
        self.serverVersion = serverVersion
        self.authState = authState
    }

    public var baseURL: URL? {
        let trimmed = baseURLString.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasSuffix("/") {
            return URL(string: String(trimmed.dropLast()))
        }
        return URL(string: trimmed)
    }

    /// WebDAV endpoint URL for native macOS Finder mounting (`mount volume`).
    public var webDAVEndpointURL: URL? {
        guard let base = baseURL else { return nil }
        if kind == .webdav {
            return base
        }
        return base.appendingPathComponent("dav")
    }

    public var bindAddress: String {
        allowLANAccess ? "0.0.0.0" : "127.0.0.1"
    }

    /// Checks whether a given path is protected by per-storage read-only rules.
    public func isPathProtectedReadOnly(_ path: String) -> Bool {
        let norm = OpenListPath.normalize(path)
        for protected in readOnlyStoragePaths {
            let p = OpenListPath.normalize(protected)
            if p == "/" || norm == p || norm.hasPrefix(p + "/") {
                return true
            }
        }
        return false
    }

    public static func defaultLocal(port: Int = 5244) -> SiteProfile {
        SiteProfile(
            name: "本机 OpenList",
            kind: .localOpenList,
            baseURLString: "http://127.0.0.1:\(port)",
            username: "admin",
            rootPath: "/",
            enabled: true,
            autoMountWebDAV: false,
            localPort: port,
            allowLANAccess: false
        )
    }

    // Backwards-compatible decoding for existing sites.json files
    private enum CodingKeys: String, CodingKey {
        case id, name, kind, baseURLString, isLocal, username, rootPath, enabled,
             autoMountWebDAV, localPort, allowLANAccess, readOnlyStoragePaths,
             createdAt, lastConnectedAt, serverVersion, authState
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? "OpenList 站点"
        if let decodedKind = try c.decodeIfPresent(SiteKind.self, forKey: .kind) {
            kind = decodedKind
        } else {
            let legacyLocal = try c.decodeIfPresent(Bool.self, forKey: .isLocal) ?? false
            kind = legacyLocal ? .localOpenList : .remoteOpenList
        }
        baseURLString = try c.decodeIfPresent(String.self, forKey: .baseURLString) ?? "http://127.0.0.1:5244"
        username = try c.decodeIfPresent(String.self, forKey: .username) ?? "admin"
        rootPath = OpenListPath.normalize(try c.decodeIfPresent(String.self, forKey: .rootPath) ?? "/")
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        autoMountWebDAV = try c.decodeIfPresent(Bool.self, forKey: .autoMountWebDAV) ?? false
        localPort = try c.decodeIfPresent(Int.self, forKey: .localPort) ?? 5244
        allowLANAccess = try c.decodeIfPresent(Bool.self, forKey: .allowLANAccess) ?? false
        readOnlyStoragePaths = try c.decodeIfPresent([String].self, forKey: .readOnlyStoragePaths) ?? []
        createdAt = try c.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
        lastConnectedAt = try c.decodeIfPresent(Date.self, forKey: .lastConnectedAt)
        serverVersion = try c.decodeIfPresent(String.self, forKey: .serverVersion)
        authState = try c.decodeIfPresent(SiteAuthState.self, forKey: .authState) ?? .unknown
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encode(kind, forKey: .kind)
        try c.encode(baseURLString, forKey: .baseURLString)
        try c.encode(username, forKey: .username)
        try c.encode(rootPath, forKey: .rootPath)
        try c.encode(enabled, forKey: .enabled)
        try c.encode(autoMountWebDAV, forKey: .autoMountWebDAV)
        try c.encode(localPort, forKey: .localPort)
        try c.encode(allowLANAccess, forKey: .allowLANAccess)
        try c.encode(readOnlyStoragePaths, forKey: .readOnlyStoragePaths)
        try c.encode(createdAt, forKey: .createdAt)
        try c.encodeIfPresent(lastConnectedAt, forKey: .lastConnectedAt)
        try c.encodeIfPresent(serverVersion, forKey: .serverVersion)
        try c.encode(authState, forKey: .authState)
    }
}

/// Decoded user account and permission bitmask from OpenList `GET /api/me`.
public struct UserAccountInfo: Codable, Hashable, Sendable {
    public let id: Int
    public let username: String
    public let basePath: String
    public let role: Int // 0 = general, 1 = guest, 2 = admin
    public let disabled: Bool
    public let permission: Int
    public let otpEnabled: Bool

    public init(
        id: Int,
        username: String,
        basePath: String,
        role: Int,
        disabled: Bool,
        permission: Int,
        otpEnabled: Bool = false
    ) {
        self.id = id
        self.username = username
        self.basePath = basePath
        self.role = role
        self.disabled = disabled
        self.permission = permission
        self.otpEnabled = otpEnabled
    }

    public var isAdmin: Bool { role == 2 }
    public var isGuest: Bool { role == 1 }

    private func hasBit(_ bit: Int) -> Bool {
        if isAdmin { return true }
        return (permission & (1 << bit)) != 0
    }

    public var canSeeHides: Bool { hasBit(0) }
    public var canAccessWithoutPassword: Bool { hasBit(1) }
    public var canAddOfflineDownload: Bool { hasBit(2) }
    public var canWrite: Bool { hasBit(3) }
    public var canRename: Bool { hasBit(4) }
    public var canMove: Bool { hasBit(5) }
    public var canCopy: Bool { hasBit(6) }
    public var canRemove: Bool { hasBit(7) }
    public var canWebDAVRead: Bool { hasBit(8) }
    public var canWebDAVManage: Bool { hasBit(9) }
}
