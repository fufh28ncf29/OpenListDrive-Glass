import Foundation

public enum PhotoMediaType: String, Codable, CaseIterable, Sendable {
    case photo
    case video
    case livePhoto

    public var displayName: String {
        switch self {
        case .photo: return "照片"
        case .video: return "视频"
        case .livePhoto: return "实况照片"
        }
    }

    public var symbolName: String {
        switch self {
        case .photo: return "photo"
        case .video: return "video.fill"
        case .livePhoto: return "livephoto"
        }
    }
}

public enum PhotoTimelineGranularity: String, CaseIterable, Identifiable, Sendable {
    case day = "按日"
    case month = "按月"
    case year = "按年"
    public var id: String { rawValue }
}

public enum PhotoMediaFilter: String, CaseIterable, Identifiable, Sendable {
    case all = "全部"
    case photos = "仅照片"
    case videos = "仅视频"
    case livePhotos = "实况"
    case favorites = "已收藏"
    public var id: String { rawValue }
}

public enum PhotoBrowseMode: String, CaseIterable, Identifiable, Sendable {
    case timeline = "时间轴"
    case folders = "文件夹"
    public var id: String { rawValue }
}

public struct PhotoSourceConfig: Codable, Identifiable, Hashable, Sendable {
    public let id: UUID
    public let siteID: UUID
    public var remotePath: String
    public var title: String
    public let addedAt: Date
    public var lastScannedAt: Date?
    public var assetCount: Int

    public init(
        id: UUID = UUID(),
        siteID: UUID,
        remotePath: String,
        title: String? = nil,
        addedAt: Date = Date(),
        lastScannedAt: Date? = nil,
        assetCount: Int = 0
    ) {
        let norm = OpenListPath.normalize(remotePath)
        self.id = id
        self.siteID = siteID
        self.remotePath = norm
        let base = norm == "/" ? "全部目录" : OpenListPath.basename(of: norm)
        self.title = (title?.isEmpty == false) ? title! : base
        self.addedAt = addedAt
        self.lastScannedAt = lastScannedAt
        self.assetCount = assetCount
    }
}

public struct PhotoAsset: Codable, Identifiable, Hashable, Sendable {
    public let id: String            // "\(siteID.uuidString)::\(remotePath)"
    public let siteID: UUID
    public let sourceID: UUID
    public let remotePath: String
    public let parentDir: String
    public let name: String
    public let size: Int64
    public let mediaType: PhotoMediaType
    public let takenAt: Date
    public let remoteModified: Date?
    public let width: Int
    public let height: Int
    public let durationSeconds: Double
    public let cameraMake: String?
    public let cameraModel: String?
    public let lensModel: String?
    public let focalLength: String?
    public let aperture: String?
    public let iso: Int?
    public let shutterSpeed: String?
    public let gpsLatitude: Double?
    public let gpsLongitude: Double?
    public let pairedVideoPath: String?
    public let thumbCacheKey: String
    public let remoteThumbURL: String?
    public var isFavorite: Bool
    public let provider: String?

    public init(
        siteID: UUID,
        sourceID: UUID,
        remotePath: String,
        parentDir: String,
        name: String,
        size: Int64,
        mediaType: PhotoMediaType,
        takenAt: Date,
        remoteModified: Date? = nil,
        width: Int = 0,
        height: Int = 0,
        durationSeconds: Double = 0,
        cameraMake: String? = nil,
        cameraModel: String? = nil,
        lensModel: String? = nil,
        focalLength: String? = nil,
        aperture: String? = nil,
        iso: Int? = nil,
        shutterSpeed: String? = nil,
        gpsLatitude: Double? = nil,
        gpsLongitude: Double? = nil,
        pairedVideoPath: String? = nil,
        thumbCacheKey: String,
        remoteThumbURL: String? = nil,
        isFavorite: Bool = false,
        provider: String? = nil
    ) {
        let norm = OpenListPath.normalize(remotePath)
        self.id = "\(siteID.uuidString)::\(norm)"
        self.siteID = siteID
        self.sourceID = sourceID
        self.remotePath = norm
        self.parentDir = OpenListPath.normalize(parentDir)
        self.name = name
        self.size = size
        self.mediaType = mediaType
        self.takenAt = takenAt
        self.remoteModified = remoteModified
        self.width = width
        self.height = height
        self.durationSeconds = durationSeconds
        self.cameraMake = cameraMake
        self.cameraModel = cameraModel
        self.lensModel = lensModel
        self.focalLength = focalLength
        self.aperture = aperture
        self.iso = iso
        self.shutterSpeed = shutterSpeed
        self.gpsLatitude = gpsLatitude
        self.gpsLongitude = gpsLongitude
        self.pairedVideoPath = pairedVideoPath
        self.thumbCacheKey = thumbCacheKey
        self.remoteThumbURL = remoteThumbURL
        self.isFavorite = isFavorite
        self.provider = provider
    }

    public var cameraSummary: String? {
        let parts = [cameraMake, cameraModel]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !parts.isEmpty else { return nil }
        if parts.count == 2, parts[1].localizedCaseInsensitiveContains(parts[0]) {
            return parts[1]
        }
        return parts.joined(separator: " ")
    }

    public var exposureSummary: String? {
        var parts: [String] = []
        if let f = focalLength, !f.isEmpty { parts.append(f) }
        if let a = aperture, !a.isEmpty { parts.append(a) }
        if let s = shutterSpeed, !s.isEmpty { parts.append(s) }
        if let iso, iso > 0 { parts.append("ISO \(iso)") }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    public var resolutionText: String? {
        guard width > 0 && height > 0 else { return nil }
        let mp = Double(width * height) / 1_000_000.0
        if mp >= 1.0 {
            return "\(width) × \(height) (\(String(format: "%.1f", mp)) MP)"
        }
        return "\(width) × \(height)"
    }

    public var hasGPS: Bool {
        gpsLatitude != nil && gpsLongitude != nil
    }

    public func toRemoteFileItem() -> RemoteFileItem {
        RemoteFileItem(
            name: name,
            path: remotePath,
            parentPath: parentDir,
            size: size,
            isDir: false,
            modified: remoteModified ?? takenAt,
            created: takenAt,
            sign: "",
            thumb: remoteThumbURL ?? "",
            fileType: mediaType == .video ? 2 : 5,
            hashInfo: [:],
            provider: provider,
            rawURL: nil,
            canWrite: true
        )
    }
}
