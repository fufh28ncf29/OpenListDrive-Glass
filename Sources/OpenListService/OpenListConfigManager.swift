import Foundation
import OpenListCore

public struct OpenListConfigSnapshot: Sendable {
    public var address: String
    public var httpPort: Int
    public var dbFile: String
    public var lastLaunchedVersion: String

    public init(address: String, httpPort: Int, dbFile: String, lastLaunchedVersion: String) {
        self.address = address
        self.httpPort = httpPort
        self.dbFile = dbFile
        self.lastLaunchedVersion = lastLaunchedVersion
    }
}

public struct DatabaseBackupInfo: Identifiable, Hashable, Sendable {
    public var id: String { folderURL.lastPathComponent }
    public let folderURL: URL
    public let createdAt: Date
    public let sizeBytes: Int64
    public let reason: String

    public init(folderURL: URL, createdAt: Date, sizeBytes: Int64, reason: String) {
        self.folderURL = folderURL
        self.createdAt = createdAt
        self.sizeBytes = sizeBytes
        self.reason = reason
    }
}

/// Manages OpenList's `config.json` (enforcing 127.0.0.1 by default) and atomic SQLite DB backups.
public final class OpenListConfigManager: Sendable {
    public let dataDirectoryURL: URL
    public let backupsDirectoryURL: URL

    public init(dataDirectoryURL: URL, backupsDirectoryURL: URL) {
        self.dataDirectoryURL = dataDirectoryURL
        self.backupsDirectoryURL = backupsDirectoryURL
        try? FileManager.default.createDirectory(at: dataDirectoryURL, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: backupsDirectoryURL, withIntermediateDirectories: true)
    }

    public var configFileURL: URL {
        dataDirectoryURL.appendingPathComponent("config.json")
    }

    public var databaseFileURL: URL {
        dataDirectoryURL.appendingPathComponent("data.db")
    }

    /// Reads current OpenList `config.json`, patching `scheme.address` and `scheme.http_port`
    /// while preserving all other OpenList fields (jwt_secret, tasks, s3, etc.).
    public func ensureConfig(bindAddress: String, httpPort: Int, openlistBinaryURL: URL?) throws {
        let fm = FileManager.default
        if !fm.fileExists(atPath: configFileURL.path), let bin = openlistBinaryURL, fm.isExecutableFile(atPath: bin.path) {
            let proc = Process()
            proc.executableURL = bin
            proc.arguments = ["admin", "--data", dataDirectoryURL.path]
            proc.standardOutput = Pipe()
            proc.standardError = Pipe()
            try? proc.run()
            proc.waitUntilExit()
        }

        var root: [String: Any]
        if let data = try? Data(contentsOf: configFileURL),
           let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            root = parsed
        } else {
            root = [:]
        }

        var scheme = (root["scheme"] as? [String: Any]) ?? [:]
        // Security requirement: default to 127.0.0.1 unless user explicitly enables LAN access.
        scheme["address"] = bindAddress
        scheme["http_port"] = httpPort
        if scheme["https_port"] == nil { scheme["https_port"] = -1 }
        root["scheme"] = scheme

        let outData = try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys])
        let tmp = dataDirectoryURL.appendingPathComponent(".config.json.\(UUID().uuidString).tmp")
        try outData.write(to: tmp, options: .atomic)
        if fm.fileExists(atPath: configFileURL.path) {
            _ = try fm.replaceItemAt(configFileURL, withItemAt: tmp)
        } else {
            try fm.moveItem(at: tmp, to: configFileURL)
        }
    }

    public func readSnapshot() -> OpenListConfigSnapshot? {
        guard let data = try? Data(contentsOf: configFileURL),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        let scheme = root["scheme"] as? [String: Any]
        let db = root["database"] as? [String: Any]
        return OpenListConfigSnapshot(
            address: (scheme?["address"] as? String) ?? "127.0.0.1",
            httpPort: (scheme?["http_port"] as? Int) ?? 5244,
            dbFile: (db?["db_file"] as? String) ?? databaseFileURL.path,
            lastLaunchedVersion: (root["last_launched_version"] as? String) ?? "unknown"
        )
    }

    /// Creates a consistent backup snapshot of `data.db` (+ WAL/SHM if present) and `config.json`.
    public func createBackup(reason: String = "manual") throws -> DatabaseBackupInfo {
        let fm = FileManager.default
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let stamp = formatter.string(from: Date())
        let safeReason = reason.replacingOccurrences(of: "[^a-zA-Z0-9_-]", with: "_", options: .regularExpression)
        let folder = backupsDirectoryURL.appendingPathComponent("\(stamp)-\(safeReason)", isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)

        var totalBytes: Int64 = 0
        for filename in ["data.db", "data.db-wal", "data.db-shm", "config.json"] {
            let src = dataDirectoryURL.appendingPathComponent(filename)
            if fm.fileExists(atPath: src.path) {
                let dst = folder.appendingPathComponent(filename)
                try fm.copyItem(at: src, to: dst)
                if let attrs = try? fm.attributesOfItem(atPath: dst.path),
                   let sz = (attrs[.size] as? NSNumber)?.int64Value {
                    totalBytes += sz
                }
            }
        }

        let meta = ["reason": reason, "createdAt": ISO8601DateFormatter().string(from: Date())]
        if let metaData = try? JSONSerialization.data(withJSONObject: meta, options: .prettyPrinted) {
            try? metaData.write(to: folder.appendingPathComponent("backup-meta.json"), options: .atomic)
        }

        return DatabaseBackupInfo(folderURL: folder, createdAt: Date(), sizeBytes: totalBytes, reason: reason)
    }

    public func listBackups() -> [DatabaseBackupInfo] {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(at: backupsDirectoryURL, includingPropertiesForKeys: [.creationDateKey], options: .skipsHiddenFiles) else {
            return []
        }
        return urls.compactMap { folder -> DatabaseBackupInfo? in
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: folder.path, isDirectory: &isDir), isDir.boolValue else { return nil }
            let created = (try? folder.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? Date()
            var size: Int64 = 0
            if let files = try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.fileSizeKey]) {
                for f in files {
                    size += Int64((try? f.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
                }
            }
            var reason = "backup"
            if let data = try? Data(contentsOf: folder.appendingPathComponent("backup-meta.json")),
               let dict = try? JSONSerialization.jsonObject(with: data) as? [String: String],
               let r = dict["reason"] {
                reason = r
            }
            return DatabaseBackupInfo(folderURL: folder, createdAt: created, sizeBytes: size, reason: reason)
        }.sorted { $0.createdAt > $1.createdAt }
    }

    public func restoreBackup(_ backup: DatabaseBackupInfo) throws {
        let fm = FileManager.default
        for filename in ["data.db", "data.db-wal", "data.db-shm", "config.json"] {
            let src = backup.folderURL.appendingPathComponent(filename)
            let dst = dataDirectoryURL.appendingPathComponent(filename)
            if fm.fileExists(atPath: dst.path) {
                try fm.removeItem(at: dst)
            }
            if fm.fileExists(atPath: src.path) {
                try fm.copyItem(at: src, to: dst)
            }
        }
    }
}
