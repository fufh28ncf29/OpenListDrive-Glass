import Foundation
import OpenListCore

public struct KernelReleaseInfo: Codable, Hashable, Sendable {
    public let version: String
    public let downloadURL: URL
    public let expectedSHA256: String?
    public let releaseNotes: String
    public let isMajorUpgrade: Bool

    public init(
        version: String,
        downloadURL: URL,
        expectedSHA256: String?,
        releaseNotes: String = "",
        isMajorUpgrade: Bool = false
    ) {
        self.version = version
        self.downloadURL = downloadURL
        self.expectedSHA256 = expectedSHA256
        self.releaseNotes = releaseNotes
        self.isMajorUpgrade = isMajorUpgrade
    }
}

public enum KernelUpdateError: Error, LocalizedError, Sendable {
    case incompatibleMajorVersion(current: String, target: String)
    case checksumMismatch(expected: String, actual: String)
    case downloadFailed(String)
    case extractionFailed(String)
    case smokeTestFailed(String)

    public var errorDescription: String? {
        switch self {
        case .incompatibleMajorVersion(let cur, let target):
            return "检测到跨大版本升级 (\(cur) → \(target))，需用户显式授权以避免数据库不兼容"
        case .checksumMismatch(let exp, let act):
            return "内核完整性校验失败：期望 SHA256 \(exp)，实际 \(act)"
        case .downloadFailed(let msg): return "下载 OpenList 内核失败: \(msg)"
        case .extractionFailed(let msg): return "解压 OpenList 内核失败: \(msg)"
        case .smokeTestFailed(let msg): return "新内核自检失败，已自动回滚到旧版本: \(msg)"
        }
    }
}

/// Manages OpenList Go Core version checks, compatibility validation, pre-upgrade DB backup,
/// SHA256 integrity verification, atomic replacement, and automatic rollback on failure.
public actor KernelUpdateManager {
    public let container: SharedContainer
    public let processManager: OpenListProcessManager

    public init(container: SharedContainer, processManager: OpenListProcessManager) {
        self.container = container
        self.processManager = processManager
    }

    public static func majorVersion(of versionString: String) -> Int? {
        let cleaned = versionString.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "^v", with: "", options: .regularExpression)
        guard let first = cleaned.split(separator: ".").first else { return nil }
        return Int(first)
    }

    /// Checks whether upgrading from `currentVersion` to `targetVersion` crosses a major version boundary.
    public static func isCompatibleMinorOrPatchUpgrade(from current: String, to target: String) -> Bool {
        guard let curMajor = majorVersion(of: current),
              let tgtMajor = majorVersion(of: target) else {
            return false
        }
        return curMajor == tgtMajor
    }

    /// Queries the official OpenListTeam/OpenList GitHub Releases page for the latest macOS archive.
    public func checkForKernelUpdate() async throws -> KernelReleaseInfo {
        let current = await processManager.installedKernelVersion()
        let arch = Self.currentArchSuffix()
        guard let releaseURL = URL(string: "https://api.github.com/repos/OpenListTeam/OpenList/releases/latest") else {
            throw KernelUpdateError.downloadFailed("无效的发布地址")
        }
        var request = URLRequest(url: releaseURL)
        request.setValue("OpenListDrive-macOS/1.0", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw KernelUpdateError.downloadFailed("GitHub API 返回非 200 状态码")
        }
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tag = json["tag_name"] as? String,
              let assets = json["assets"] as? [[String: Any]] else {
            throw KernelUpdateError.downloadFailed("无法解析发布元数据")
        }

        let targetAssetName = "openlist-darwin-\(arch).tar.gz"
        guard let asset = assets.first(where: { ($0["name"] as? String) == targetAssetName }),
              let dlStr = asset["browser_download_url"] as? String,
              let dlURL = URL(string: dlStr) else {
            throw KernelUpdateError.downloadFailed("未找到适配架构的资产: \(targetAssetName)")
        }

        // Attempt to read SHA256 from release checksums if available
        var sha256: String?
        if let digest = asset["digest"] as? String, digest.hasPrefix("sha256:") {
            sha256 = String(digest.dropFirst("sha256:".count))
        }

        let isMajor = !Self.isCompatibleMinorOrPatchUpgrade(from: current, to: tag)
        let notes = (json["body"] as? String) ?? ""
        return KernelReleaseInfo(
            version: tag,
            downloadURL: dlURL,
            expectedSHA256: sha256,
            releaseNotes: notes,
            isMajorUpgrade: isMajor
        )
    }

    /// Safely installs a verified OpenList kernel archive:
    /// 1. Enforces compatibility check (rejects unapproved major upgrades).
    /// 2. Verifies SHA256 integrity of the downloaded archive.
    /// 3. Creates a pre-upgrade backup of OpenList's SQLite DB & config.
    /// 4. Extracts & verifies `./openlist version`.
    /// 5. Atomically swaps binary, restarts service, and automatically rolls back on any error.
    public func installRelease(
        _ release: KernelReleaseInfo,
        userAuthorizedMajorUpgrade: Bool = false
    ) async throws {
        let currentVersion = await processManager.installedKernelVersion()
        if release.isMajorUpgrade && !userAuthorizedMajorUpgrade {
            throw KernelUpdateError.incompatibleMajorVersion(current: currentVersion, target: release.version)
        }

        let fm = FileManager.default
        let stagingDir = container.kernelDirectoryURL.appendingPathComponent("staging-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: stagingDir) }

        // 1. Download archive
        let archiveURL = stagingDir.appendingPathComponent("openlist.tar.gz")
        let (tmpFile, response) = try await URLSession.shared.download(from: release.downloadURL)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw KernelUpdateError.downloadFailed("HTTP 状态异常")
        }
        try fm.moveItem(at: tmpFile, to: archiveURL)

        // 2. Verify SHA256 if provided
        if let expected = release.expectedSHA256, !expected.isEmpty {
            let actual = try ChecksumVerifier.hash(of: archiveURL, algorithm: "sha256")
            if actual.lowercased() != expected.lowercased() {
                throw KernelUpdateError.checksumMismatch(expected: expected, actual: actual)
            }
        }

        // 3. Extract archive
        let tarProc = Process()
        tarProc.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        tarProc.arguments = ["-xzf", archiveURL.path, "-C", stagingDir.path]
        try tarProc.run()
        tarProc.waitUntilExit()
        guard tarProc.terminationStatus == 0 else {
            throw KernelUpdateError.extractionFailed("tar 解压退出码 \(tarProc.terminationStatus)")
        }

        let extractedBinary = stagingDir.appendingPathComponent("openlist")
        guard fm.fileExists(atPath: extractedBinary.path) else {
            throw KernelUpdateError.extractionFailed("压缩包中缺少 openlist 二进制文件")
        }
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: extractedBinary.path)

        // 4. Smoke test new binary before touching live installation
        let checkProc = Process()
        checkProc.executableURL = extractedBinary
        checkProc.arguments = ["version"]
        try checkProc.run()
        checkProc.waitUntilExit()
        guard checkProc.terminationStatus == 0 else {
            throw KernelUpdateError.smokeTestFailed("新内核无法执行 version 自检")
        }

        // 5. Stop running server & backup database
        let wasRunning = (await processManager.currentState()) == .running
        if wasRunning {
            await processManager.stop()
        }
        let dbBackup = try processManager.configManager.createBackup(reason: "pre-kernel-\(release.version)")

        // 6. Swap binary with rollback copy
        let liveBinary = container.kernelDirectoryURL.appendingPathComponent("openlist")
        let rollbackBinary = container.kernelDirectoryURL.appendingPathComponent("openlist.rollback")
        try? fm.removeItem(at: rollbackBinary)
        if fm.fileExists(atPath: liveBinary.path) {
            try fm.moveItem(at: liveBinary, to: rollbackBinary)
        }

        do {
            try fm.moveItem(at: extractedBinary, to: liveBinary)
            if wasRunning {
                try await processManager.start()
            }
            try? fm.removeItem(at: rollbackBinary)
            DiagnosticLogger.shared.info("KernelUpdate", "Successfully upgraded OpenList kernel to \(release.version)")
        } catch {
            // Rollback binary AND database snapshot!
            try? fm.removeItem(at: liveBinary)
            if fm.fileExists(atPath: rollbackBinary.path) {
                try? fm.moveItem(at: rollbackBinary, to: liveBinary)
            }
            try? processManager.configManager.restoreBackup(dbBackup)
            if wasRunning {
                try? await processManager.start()
            }
            throw KernelUpdateError.smokeTestFailed(error.localizedDescription)
        }
    }

    private static func currentArchSuffix() -> String {
        #if arch(arm64)
        return "arm64"
        #else
        return "amd64"
        #endif
    }
}
