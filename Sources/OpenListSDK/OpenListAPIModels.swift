import Foundation
import OpenListCore

/// Parses OpenList RFC3339 timestamps including nanosecond fractional seconds (e.g. `2026-12-16T01:28:29.11337091+08:00`).
public enum OpenListDateParser {
    public static func parse(_ raw: String?) -> Date? {
        guard let raw, !raw.isEmpty else { return nil }
        // Trim nanoseconds beyond 3 fractional digits so Foundation ISO8601DateFormatter reliably parses it.
        let normalized = normalizeFractionalSeconds(raw)
        let withFrac = ISO8601DateFormatter()
        withFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = withFrac.date(from: normalized) { return d }

        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return plain.date(from: raw)
    }

    private static func normalizeFractionalSeconds(_ s: String) -> String {
        guard let dotIdx = s.firstIndex(of: ".") else { return s }
        let afterDot = s.index(after: dotIdx)
        var tzStart = s.endIndex
        for idx in s[afterDot...].indices {
            let ch = s[idx]
            if ch == "Z" || ch == "+" || ch == "-" {
                tzStart = idx
                break
            }
        }
        let frac = s[afterDot..<tzStart]
        if frac.count <= 3 { return s }
        let prefixPart = String(s[..<afterDot])
        let truncated = String(frac.prefix(3))
        let suffixPart = String(s[tzStart...])
        return "\(prefixPart)\(truncated)\(suffixPart)"
    }
}

public struct OpenListEnvelope<T: Decodable>: Decodable {
    public let code: Int
    public let message: String
    public let data: T?
}

public struct EmptyResponseData: Decodable {}

public struct LoginResponseData: Decodable {
    public let token: String
}

public struct MeResponseData: Decodable {
    public let id: Int
    public let username: String
    public let base_path: String
    public let role: Int
    public let disabled: Bool
    public let permission: Int
    public let otp: Bool?

    public func toDomain() -> UserAccountInfo {
        UserAccountInfo(
            id: id,
            username: username,
            basePath: base_path,
            role: role,
            disabled: disabled,
            permission: permission,
            otpEnabled: otp ?? false
        )
    }
}

public struct FSObjectDTO: Decodable {
    public let name: String
    public let size: Int64
    public let is_dir: Bool
    public let modified: String?
    public let created: String?
    public let sign: String?
    public let thumb: String?
    public let type: Int?
    public let hash_info: [String: String]?
    public let hashinfo: String?

    public func toDomain(parentPath: String, provider: String?, canWrite: Bool) -> RemoteFileItem {
        let fullPath = OpenListPath.joining(parentPath, name)
        var parsedHash = hash_info ?? [:]
        if parsedHash.isEmpty, let rawHashJSON = hashinfo, rawHashJSON != "null",
           let data = rawHashJSON.data(using: .utf8),
           let dict = try? JSONDecoder().decode([String: String].self, from: data) {
            parsedHash = dict
        }
        return RemoteFileItem(
            name: name,
            path: fullPath,
            parentPath: parentPath,
            size: size,
            isDir: is_dir,
            modified: OpenListDateParser.parse(modified),
            created: OpenListDateParser.parse(created),
            sign: sign ?? "",
            thumb: thumb ?? "",
            fileType: type ?? (is_dir ? 1 : 0),
            hashInfo: parsedHash,
            provider: provider,
            rawURL: nil,
            canWrite: canWrite
        )
    }
}

public struct FSListResponseData: Decodable {
    public let content: [FSObjectDTO]?
    public let total: Int?
    public let readme: String?
    public let header: String?
    public let write: Bool?
    public let provider: String?
}

public struct FSGetResponseData: Decodable {
    public let name: String
    public let size: Int64
    public let is_dir: Bool
    public let modified: String?
    public let created: String?
    public let sign: String?
    public let thumb: String?
    public let type: Int?
    public let raw_url: String?
    public let readme: String?
    public let provider: String?
    public let hash_info: [String: String]?
    public let hashinfo: String?

    public func toDomain(path: String, canWrite: Bool = true) -> RemoteFileItem {
        var parsedHash = hash_info ?? [:]
        if parsedHash.isEmpty, let rawHashJSON = hashinfo, rawHashJSON != "null",
           let data = rawHashJSON.data(using: .utf8),
           let dict = try? JSONDecoder().decode([String: String].self, from: data) {
            parsedHash = dict
        }
        return RemoteFileItem(
            name: name,
            path: path,
            size: size,
            isDir: is_dir,
            modified: OpenListDateParser.parse(modified),
            created: OpenListDateParser.parse(created),
            sign: sign ?? "",
            thumb: thumb ?? "",
            fileType: type ?? (is_dir ? 1 : 0),
            hashInfo: parsedHash,
            provider: provider,
            rawURL: raw_url,
            canWrite: canWrite
        )
    }
}

public struct OpenListServerTask: Codable, Hashable, Identifiable, Sendable {
    public let id: String
    public let name: String
    public let state: Int // 0=pending, 1=running, 2=succeeded, 3=canceling, 4=canceled, 5=errored
    public let status: String
    public let progress: Double
    public let error: String

    public var isSucceeded: Bool { state == 2 }
    public var isFailed: Bool { state == 4 || state == 5 || !error.isEmpty }
    public var isFinished: Bool { isSucceeded || isFailed }
}

public struct FSCopyResponseData: Decodable {
    public let message: String?
    public let tasks: [OpenListServerTask]?
}

public struct StorageMountDetailsDTO: Decodable {
    public let total_space: Int64?
    public let free_space: Int64?
}

public struct StorageDTO: Decodable {
    public let id: Int
    public let mount_path: String
    public let driver: String
    public let status: String
    public let remark: String?
    public let disabled: Bool?
    public let order: Int?
    public let cache_expiration: Int?
    public let web_proxy: Bool?
    public let enable_sign: Bool?
    public let webdav_policy: String?
    public let mount_details: StorageMountDetailsDTO?

    public func toDomain() -> StorageMountInfo {
        StorageMountInfo(
            id: id,
            mountPath: mount_path,
            driver: driver,
            status: status,
            remark: remark ?? "",
            disabled: disabled ?? false,
            order: order ?? 0,
            cacheExpiration: cache_expiration ?? 30,
            webProxy: web_proxy ?? false,
            enableSign: enable_sign ?? false,
            totalSpaceBytes: mount_details?.total_space,
            freeSpaceBytes: mount_details?.free_space,
            webdavPolicy: webdav_policy ?? ""
        )
    }
}

public struct StorageListResponseData: Decodable {
    public let content: [StorageDTO]?
    public let total: Int?
}

public struct StorageCreateResponseData: Decodable {
    public let id: Int
}

public struct SearchItemDTO: Decodable {
    public let parent: String
    public let name: String
    public let is_dir: Bool
    public let size: Int64
    public let type: Int?

    public func toDomain() -> RemoteFileItem {
        RemoteFileItem(
            name: name,
            path: OpenListPath.joining(parent, name),
            parentPath: parent,
            size: size,
            isDir: is_dir,
            modified: nil,
            created: nil,
            fileType: type ?? (is_dir ? 1 : 0)
        )
    }
}

public struct FSSearchResponseData: Decodable {
    public let content: [SearchItemDTO]?
    public let total: Int?
}
