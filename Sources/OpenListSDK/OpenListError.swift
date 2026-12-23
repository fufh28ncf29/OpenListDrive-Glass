import Foundation

/// Strictly classifies OpenList errors so that network/server failures are NEVER
/// confused with genuine remote file deletion (`.notFound`).
public enum OpenListError: Error, LocalizedError, Sendable {
    case invalidURL(String)
    case networkError(String)
    case authExpired(String)
    case permissionDenied(String)
    case alreadyExists(String)
    case notFound(String)
    case driverUnsupported(String)
    case serverError(code: Int, message: String)
    case decodingError(String)
    case uploadVerificationFailed(String)
    case checksumMismatch(algorithm: String, expected: String, actual: String)
    case cancelled

    public var isAuthFailure: Bool {
        if case .authExpired = self { return true }
        return false
    }

    public var isNetworkOrTransient: Bool {
        switch self {
        case .networkError, .serverError:
            return true
        default:
            return false
        }
    }

    public var isConfirmedNotFound: Bool {
        if case .notFound = self { return true }
        return false
    }

    public var errorDescription: String? {
        switch self {
        case .invalidURL(let url): return "无效的服务器地址: \(url)"
        case .networkError(let msg): return "网络请求失败: \(msg)"
        case .authExpired(let msg): return "登录凭据已失效: \(msg)"
        case .permissionDenied(let msg): return "没有操作权限: \(msg)"
        case .alreadyExists(let msg): return "目标文件已存在: \(msg)"
        case .notFound(let msg): return "云端对象不存在: \(msg)"
        case .driverUnsupported(let msg): return "当前存储驱动不支持此操作: \(msg)"
        case .serverError(let code, let msg): return "OpenList 服务端错误 (\(code)): \(msg)"
        case .decodingError(let msg): return "API 响应解析失败: \(msg)"
        case .uploadVerificationFailed(let msg): return "上传确认失败: \(msg)"
        case .checksumMismatch(let algo, let expected, let actual):
            return "文件完整性校验失败 (\(algo)): 期望 \(expected)，实际 \(actual)"
        case .cancelled: return "操作已取消"
        }
    }

    /// Maps an OpenList JSON envelope `(code, message)` to a typed `OpenListError`.
    /// Verified against real OpenList v4.2.10:
    ///   - Missing objects return `code == 500` with `"object not found"` in `message`.
    ///   - Existing move/rename conflicts return `code == 403` with `"exists"` in `message`.
    ///   - Invalid/expired tokens return `code == 401`.
    public static func fromAPIResponse(code: Int, message: String) -> OpenListError {
        let lower = message.lowercased()
        if code == 401 || lower.contains("token is expired") || lower.contains("token is invalidated") || lower.contains("invalid username or password") {
            return .authExpired(message)
        }
        if code == 403 {
            if lower.contains("exists") {
                return .alreadyExists(message)
            }
            return .permissionDenied(message)
        }
        if code == 404 ||
            lower.contains("object not found") ||
            lower.contains("file not found") ||
            lower.contains("no such file") ||
            lower.contains("storage not found") {
            return .notFound(message)
        }
        if lower.contains("not support") || lower.contains("not implement") || lower.contains("unsupported") {
            return .driverUnsupported(message)
        }
        return .serverError(code: code, message: message)
    }
}
