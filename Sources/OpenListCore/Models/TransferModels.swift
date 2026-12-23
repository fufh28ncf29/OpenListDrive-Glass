import Foundation

public enum TransferKind: String, Codable, Sendable {
    case upload
    case download
    case crossDriveCopy
    case crossDriveMove

    public var displayName: String {
        switch self {
        case .upload: return "上传"
        case .download: return "下载"
        case .crossDriveCopy: return "跨网盘复制"
        case .crossDriveMove: return "跨网盘迁移"
        }
    }
}

public enum TransferState: String, Codable, Sendable {
    case queued
    case running
    case verifying
    case paused
    case completed
    case failed
    case cancelled

    public var displayName: String {
        switch self {
        case .queued: return "等待中"
        case .running: return "传输中"
        case .verifying: return "确认中"
        case .paused: return "已暂停"
        case .completed: return "已完成"
        case .failed: return "失败"
        case .cancelled: return "已取消"
        }
    }

    public var isTerminal: Bool {
        self == .completed || self == .failed || self == .cancelled
    }
}

/// Persistent transfer job model for the Transfer Center & resumable queue.
public struct TransferTaskRecord: Codable, Identifiable, Hashable, Sendable {
    public let id: UUID
    public let kind: TransferKind
    public let fileName: String
    public let sourceSiteID: UUID?
    public let sourcePath: String
    public let destinationSiteID: UUID?
    public let destinationPath: String
    public var totalBytes: Int64
    public var completedBytes: Int64
    public var bytesPerSecond: Double
    public var state: TransferState
    public var retryCount: Int
    public var maxRetries: Int
    public var expectedHashAlgorithm: String?
    public var expectedHashValue: String?
    public var errorMessage: String?
    public let createdAt: Date
    public var updatedAt: Date

    public init(
        id: UUID = UUID(),
        kind: TransferKind,
        fileName: String,
        sourceSiteID: UUID?,
        sourcePath: String,
        destinationSiteID: UUID?,
        destinationPath: String,
        totalBytes: Int64,
        completedBytes: Int64 = 0,
        bytesPerSecond: Double = 0,
        state: TransferState = .queued,
        retryCount: Int = 0,
        maxRetries: Int = 3,
        expectedHashAlgorithm: String? = nil,
        expectedHashValue: String? = nil,
        errorMessage: String? = nil,
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.kind = kind
        self.fileName = fileName
        self.sourceSiteID = sourceSiteID
        self.sourcePath = sourcePath
        self.destinationSiteID = destinationSiteID
        self.destinationPath = destinationPath
        self.totalBytes = totalBytes
        self.completedBytes = completedBytes
        self.bytesPerSecond = bytesPerSecond
        self.state = state
        self.retryCount = retryCount
        self.maxRetries = maxRetries
        self.expectedHashAlgorithm = expectedHashAlgorithm
        self.expectedHashValue = expectedHashValue
        self.errorMessage = errorMessage
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    public var progress: Double {
        guard totalBytes > 0 else { return state == .completed ? 1.0 : 0.0 }
        return min(1.0, max(0.0, Double(completedBytes) / Double(totalBytes)))
    }

    public var estimatedSecondsRemaining: TimeInterval? {
        guard state == .running, bytesPerSecond > 1, totalBytes > completedBytes else { return nil }
        return Double(totalBytes - completedBytes) / bytesPerSecond
    }
}

/// Audit log record for critical file/sync/service operations.
public struct AuditLogEntry: Codable, Identifiable, Hashable, Sendable {
    public let id: Int64
    public let timestamp: Date
    public let siteID: UUID?
    public let category: String
    public let action: String
    public let targetPath: String
    public let outcome: String
    public let detail: String

    public init(
        id: Int64 = 0,
        timestamp: Date = Date(),
        siteID: UUID? = nil,
        category: String,
        action: String,
        targetPath: String,
        outcome: String,
        detail: String
    ) {
        self.id = id
        self.timestamp = timestamp
        self.siteID = siteID
        self.category = category
        self.action = action
        self.targetPath = targetPath
        self.outcome = outcome
        self.detail = detail
    }
}
