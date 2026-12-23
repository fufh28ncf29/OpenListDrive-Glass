import Foundation

/// Validates local sync folder paths to prevent conflicting overlapping sync roots
/// (including CloudStorage, mounted `/Volumes` WebDAV drives, and nested duplicate sync tasks).
public enum LocalSyncPathValidator {
    public static func validatePath(_ localPath: String, existingTaskPaths: [String] = []) -> (valid: Bool, reason: String?) {
        let resolved = URL(fileURLWithPath: localPath).standardizedFileURL.resolvingSymlinksInPath().path
        if resolved == "/" || resolved == NSHomeDirectory() {
            return (false, "禁止将整个系统根目录或用户主目录设为同步文件夹")
        }
        let cloudStorageRoot = URL(fileURLWithPath: NSHomeDirectory())
            .appendingPathComponent("Library/CloudStorage")
            .standardizedFileURL.resolvingSymlinksInPath().path
        if resolved == cloudStorageRoot || resolved.hasPrefix(cloudStorageRoot + "/") {
            return (false, "禁止对 ~/Library/CloudStorage 下的第三方云盘目录重复运行同步引擎")
        }
        if resolved.hasPrefix("/Volumes/") {
            return (false, "禁止将已挂载的网络卷 /Volumes 目录作为本地同步目录，请直接选择本机磁盘文件夹")
        }
        for existing in existingTaskPaths {
            let ex = URL(fileURLWithPath: existing).standardizedFileURL.resolvingSymlinksInPath().path
            if resolved == ex || resolved.hasPrefix(ex + "/") || ex.hasPrefix(resolved + "/") {
                return (false, "该目录与已有同步任务 (\(existing)) 存在嵌套或重叠，禁止重复同步")
            }
        }
        return (true, nil)
    }
}

/// Atomic JSON configuration store under `~/Library/Application Support/OpenListDrive/Config`.
public actor ConfigurationStore {
    public let container: SharedContainer
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    public init(container: SharedContainer = SharedContainer()) {
        self.container = container
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        enc.dateEncodingStrategy = .iso8601
        self.encoder = enc

        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        self.decoder = dec
    }

    private var sitesURL: URL { container.configDirectoryURL.appendingPathComponent("sites.json") }
    private var settingsURL: URL { container.configDirectoryURL.appendingPathComponent("settings.json") }

    public func loadSites() -> [SiteProfile] {
        guard let data = try? Data(contentsOf: sitesURL),
              let sites = try? decoder.decode([SiteProfile].self, from: data) else {
            return []
        }
        return sites
    }

    public func saveSites(_ sites: [SiteProfile]) throws {
        try atomicWrite(sites, to: sitesURL)
    }

    public func loadSettings() -> AppSettings {
        guard let data = try? Data(contentsOf: settingsURL),
              let settings = try? decoder.decode(AppSettings.self, from: data) else {
            return AppSettings()
        }
        return settings
    }

    public func saveSettings(_ settings: AppSettings) throws {
        try atomicWrite(settings, to: settingsURL)
    }

    private func atomicWrite<T: Encodable>(_ value: T, to url: URL) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let data = try encoder.encode(value)
        let tempURL = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        try data.write(to: tempURL, options: .atomic)
        if FileManager.default.fileExists(atPath: url.path) {
            _ = try FileManager.default.replaceItemAt(url, withItemAt: tempURL)
        } else {
            try FileManager.default.moveItem(at: tempURL, to: url)
        }
    }
}
