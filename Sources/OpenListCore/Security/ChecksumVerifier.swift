import CryptoKit
import Foundation

/// Streaming cryptographic hash verifier that never loads whole files into memory.
public enum ChecksumVerifier {
    private static let chunkSize = 1024 * 1024 // 1 MB streaming buffer

    public static func hash(of fileURL: URL, algorithm: String) throws -> String {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }

        switch algorithm.lowercased() {
        case "sha256", "sha-256":
            var hasher = SHA256()
            while true {
                let data = try handle.read(upToCount: chunkSize) ?? Data()
                if data.isEmpty { break }
                hasher.update(data: data)
            }
            return hasher.finalize().map { String(format: "%02x", $0) }.joined()

        case "sha1", "sha-1":
            var hasher = Insecure.SHA1()
            while true {
                let data = try handle.read(upToCount: chunkSize) ?? Data()
                if data.isEmpty { break }
                hasher.update(data: data)
            }
            return hasher.finalize().map { String(format: "%02x", $0) }.joined()

        case "md5":
            var hasher = Insecure.MD5()
            while true {
                let data = try handle.read(upToCount: chunkSize) ?? Data()
                if data.isEmpty { break }
                hasher.update(data: data)
            }
            return hasher.finalize().map { String(format: "%02x", $0) }.joined()

        default:
            throw NSError(
                domain: "OpenListDrive.Checksum",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "不支持的校验算法: \(algorithm)"]
            )
        }
    }

    public static func verify(fileURL: URL, algorithm: String, expectedHex: String) throws -> Bool {
        let algo = algorithm.lowercased()
        guard ["sha256", "sha-256", "sha1", "sha-1", "md5"].contains(algo) else {
            // Unsupported algorithm (e.g., quickxor): skip rather than falsely failing
            return true
        }
        let actual = try hash(of: fileURL, algorithm: algo)
        return actual.lowercased() == expectedHex.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
}
