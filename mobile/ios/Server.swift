import Foundation
import Darwin

#if LIVE_CONTAINER
private typealias DriveLog = @convention(c) (Int32, UnsafePointer<CChar>) -> Void
#endif
private typealias Command = @convention(c) (Int32, UnsafePointer<CChar>, DriveLog) -> UnsafeMutablePointer<CChar>?

final class Server: @unchecked Sendable {
    static let shared = Server()
    private let worker = DispatchQueue(label: "drive.core", qos: .userInitiated)
    private var ready = false
    private var command: Command?
    private var handle: UnsafeMutableRawPointer?

    private func load(_ dataPath: String) throws {
        if command != nil {
            MobileDiagnostics.shared.phase("初始化 OpenList")
            try invoke(0, dataPath)
            return
        }
        #if LIVE_CONTAINER
        // Set this before loading the framework. Swift startup is too late for a statically linked archive.
        let previous = getenv("GODEBUG").map { String(cString: $0) }
        setenv("GODEBUG", (previous.map { $0 + "," } ?? "") + "asyncpreemptoff=1", 1)
        defer {
            if let previous { setenv("GODEBUG", previous, 1) }
            else { unsetenv("GODEBUG") }
        }
        let path = Bundle.main.bundleURL.appendingPathComponent("Frameworks/DriveEngine.framework/DriveEngine").path
        guard FileManager.default.fileExists(atPath: path) else {
            throw DriveError("安装包中的 DriveEngine.framework 丢失，请完整导入 LiveContainer 版 IPA。")
        }
        guard let library = dlopen(path, RTLD_NOW | RTLD_LOCAL) else {
            let detail = dlerror().map { String(cString: $0) } ?? "dyld"
            MobileDiagnostics.shared.error("EngineLoader", detail)
            throw DriveError("本机内核载入失败，请确认容器已为内嵌框架签名。可导出诊断日志。")
        }
        handle = library
        guard let symbol = dlsym(library, "OLDCoreCommandV1") else { throw DriveError("本机内核接口版本不匹配") }
        command = unsafeBitCast(symbol, to: Command.self)
        #else
        command = driveCoreCommand
        #endif
        MobileDiagnostics.shared.phase("初始化 OpenList")
        try invoke(0, dataPath)
    }

    @discardableResult private func invoke(_ op: Int32, _ value: String = "") throws -> String {
        guard let command, let ptr = command(op, value, { level, p in
            let text = String(cString: p)
            if level == -1 { MobileDiagnostics.shared.phase(text) }
            else if level <= 2 { MobileDiagnostics.shared.error("OpenListCore", text) }
            else if level == 3 { MobileDiagnostics.shared.warn("OpenListCore", text) }
            else { MobileDiagnostics.shared.info("OpenListCore", text) }
        }) else { throw DriveError("内核未返回结果") }
        defer { free(ptr) }
        let result = String(cString: ptr)
        guard result.first == "+" else { throw DriveError(String(result.dropFirst())) }
        return String(result.dropFirst())
    }

    func flush() {
        worker.async {
            if self.ready { _ = try? self.invoke(4) }
        }
    }

    func connectLocal(restart: Bool = false) async throws -> Drive {
        try await withCheckedThrowingContinuation { continuation in
            worker.async {
                let diag = MobileDiagnostics.shared
                do {
                    if !self.ready {
                        let dir = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
                            .appendingPathComponent("OpenList", isDirectory: true)
                        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                        var privateDir = dir
                        var values = URLResourceValues()
                        values.isExcludedFromBackup = true
                        try privateDir.setResourceValues(values)
                        diag.phase("载入本机框架")
                        try self.load(dir.path)
                        self.ready = true
                    }
                    diag.phase("启动回环服务")
                    if restart { try self.invoke(5) }
                    try self.invoke(1)
                    var endpoint: URL?
                    for _ in 0..<40 {
                        let data = Data(try self.invoke(2).utf8)
                        if let info = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                           info["address"] as? String == "127.0.0.1",
                           (info["endpoints"] as? [String: Bool])?["http"] == true,
                           let port = info["http_port"] as? Int, (1...65535).contains(port) {
                            endpoint = URL(string: "http://127.0.0.1:\(port)")
                            break
                        }
                        Thread.sleep(forTimeInterval: 0.1)
                    }
                    guard let url = endpoint else { throw DriveError("本机 OpenList 尚未就绪，请检查端口或导出日志。") }
                    diag.phase("建立本机会话")
                    let token = try self.invoke(3)
                    guard !token.isEmpty else { throw DriveError("本机管理会话创建失败") }
                    // Start independent local Glass Engine in-process inside Openlistlib (zero extra dylib!)
                    if !MobileGlassEngineClient.shared.isConnected {
                        let dir = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
                            .appendingPathComponent("OpenList", isDirectory: true)
                        let engToken = UUID().uuidString.replacingOccurrences(of: "-", with: "")
                        let devId = "ios-\(ProcessInfo.processInfo.hostName.replacingOccurrences(of: ".", with: "-").lowercased())"
                        if let portStr = try? self.invoke(6, "\(dir.path)\n\(engToken)\n\(devId)"),
                           let engPort = Int(portStr), engPort > 0 {
                            MobileGlassEngineClient.shared.port = engPort
                            MobileGlassEngineClient.shared.token = engToken
                        }
                    }
                    diag.phase("本机服务就绪")
                    continuation.resume(returning: Drive(base: url, token: token, siteID: SiteConfig.localDefault.id, siteName: SiteConfig.localDefault.name, isLocal: true))
                } catch {
                    diag.error("Engine", "本机启动已返回错误")
                    continuation.resume(throwing:error)
                }
            }
        }
    }

    func connectSite(_ site: SiteConfig) async throws -> (drive: Drive, updatedToken: String?) {
        if site.isLocal {
            let d = try await connectLocal()
            return (d, nil)
        }
        return try await Self.connectRemote(site)
    }

    static func connectRemote(_ site: SiteConfig) async throws -> (drive: Drive, updatedToken: String?) {
        guard let url = URL(string: site.baseURL.trimmingCharacters(in: .whitespacesAndNewlines)),
              ["http", "https"].contains(url.scheme?.lowercased() ?? "") else {
            throw DriveError("远程 OpenList 地址格式无效（需以 http:// 或 https:// 开头）")
        }
        MobileDiagnostics.shared.info("RemoteSite", "Connecting remote site '\(site.name)' at \(url.host ?? "unknown")")
        var tok = site.token
        if tok.isEmpty && !site.username.isEmpty && !site.password.isEmpty {
            tok = try await Drive.loginRemote(base: url, username: site.username, password: site.password)
        }
        let drive = Drive(base: url, token: tok, siteID: site.id, siteName: site.name, isLocal: false)
        do {
            _ = try await drive.list("/", page: 1, refresh: false)
            return (drive, tok != site.token ? tok : nil)
        } catch {
            if !site.username.isEmpty && !site.password.isEmpty {
                let fresh = try await Drive.loginRemote(base: url, username: site.username, password: site.password)
                let retryDrive = Drive(base: url, token: fresh, siteID: site.id, siteName: site.name, isLocal: false)
                _ = try await retryDrive.list("/", page: 1, refresh: false)
                return (retryDrive, fresh)
            }
            MobileDiagnostics.shared.error("RemoteSite", "Failed connecting '\(site.name)': \(error.localizedDescription)")
            throw error
        }
    }
}
