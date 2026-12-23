import Foundation
import OpenListCore
import OpenListSDK

public enum LocalServiceState: String, Sendable {
    case stopped
    case starting
    case running
    case stopping
    case failed

    public var displayName: String {
        switch self {
        case .stopped: return "已停止"
        case .starting: return "启动中"
        case .running: return "运行中"
        case .stopping: return "停止中"
        case .failed: return "启动失败"
        }
    }
}

public enum OpenListServiceError: Error, LocalizedError, Sendable {
    case binaryNotFound(String)
    case portAlreadyInUse(Int)
    case startTimeout
    case processExitedEarly(Int32, String)

    public var errorDescription: String? {
        switch self {
        case .binaryNotFound(let searched): return "未找到 OpenList 内核可执行文件（已检索: \(searched)）"
        case .portAlreadyInUse(let port): return "本地端口 \(port) 已被其他 OpenList 或系统进程占用，请先停止旧进程或在“设置 → OpenList 内核”中更换端口"
        case .startTimeout: return "OpenList 本地服务启动超时，未能通过 /ping 健康检查"
        case .processExitedEarly(let code, let log): return "OpenList 进程异常退出 (exit \(code)): \(log)"
        }
    }
}

/// Manages the lifecycle of the bundled OpenList Go Core binary as an independent background process.
/// Decoupled from the main SwiftUI window lifecycle; closing the window does NOT stop OpenList.
public actor OpenListProcessManager {
    public nonisolated let container: SharedContainer
    public nonisolated let configManager: OpenListConfigManager

    private var process: Process?
    private var outputPipe: Pipe?
    private var state: LocalServiceState = .stopped
    private var logLines: [String] = []
    private let maxLogLines = 1500
    private var currentPort: Int = 5244
    private var currentBindAddress: String = "127.0.0.1"
    private var customBinaryURL: URL?
    private var onStateChange: (@Sendable (LocalServiceState) -> Void)?
    private var onLogLine: (@Sendable (String) -> Void)?

    public init(
        container: SharedContainer = SharedContainer(),
        customBinaryURL: URL? = nil,
        dataDirectoryURL: URL? = nil
    ) {
        self.container = container
        self.customBinaryURL = customBinaryURL
        self.configManager = OpenListConfigManager(
            dataDirectoryURL: dataDirectoryURL ?? container.localOpenListDataURL,
            backupsDirectoryURL: container.localOpenListBackupsURL
        )
    }

    public func setCallbacks(
        onStateChange: (@Sendable (LocalServiceState) -> Void)?,
        onLogLine: (@Sendable (String) -> Void)?
    ) {
        self.onStateChange = onStateChange
        self.onLogLine = onLogLine
    }

    public func currentState() -> LocalServiceState { state }
    public func recentLogs() -> [String] { logLines }
    public func listeningURL() -> URL {
        let host = (currentBindAddress == "0.0.0.0") ? "127.0.0.1" : currentBindAddress
        return URL(string: "http://\(host):\(currentPort)")!
    }

    /// Resolves the OpenList binary in priority order:
    /// 1. Explicit customBinaryURL (used in tests or user-selected binary)
    /// 2. User-upgraded kernel in `<SharedContainer>/Kernel/openlist`
    /// 3. Bundled binary in `OpenListDrive.app/Contents/Resources/Binaries/openlist`
    /// 4. Development vendor path `Vendor/openlist/openlist`
    public func resolveBinaryURL() -> URL? {
        let fm = FileManager.default
        var candidates: [URL] = []
        if let customBinaryURL { candidates.append(customBinaryURL) }
        candidates.append(container.kernelDirectoryURL.appendingPathComponent("openlist"))
        if let resourceURL = Bundle.main.resourceURL {
            candidates.append(resourceURL.appendingPathComponent("Binaries/openlist"))
            candidates.append(resourceURL.appendingPathComponent("openlist"))
        }
        let cwdVendor = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("Vendor/openlist/openlist")
        candidates.append(cwdVendor)

        for url in candidates {
            if fm.isExecutableFile(atPath: url.path) {
                return url
            }
        }
        return nil
    }

    public func installedKernelVersion() -> String {
        guard let bin = resolveBinaryURL() else { return "未安装" }
        let proc = Process()
        proc.executableURL = bin
        proc.arguments = ["version"]
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = pipe
        do {
            try proc.run()
            proc.waitUntilExit()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            let out = String(data: data, encoding: .utf8) ?? ""
            for line in out.split(separator: "\n") {
                if line.hasPrefix("Version:") {
                    return line.replacingOccurrences(of: "Version:", with: "").trimmingCharacters(in: .whitespaces)
                }
            }
            return out.trimmingCharacters(in: .whitespacesAndNewlines)
        } catch {
            return "读取失败"
        }
    }

    /// Starts the local OpenList server bound to `127.0.0.1` by default (or `0.0.0.0` only if `allowLAN == true`).
    public func start(port: Int = 5244, allowLAN: Bool = false, initialAdminPassword: String? = nil) async throws {
        if state == .running, let p = process, p.isRunning {
            return
        }
        guard let bin = resolveBinaryURL() else {
            updateState(.failed)
            throw OpenListServiceError.binaryNotFound(container.kernelDirectoryURL.path)
        }

        let bindAddress = allowLAN ? "0.0.0.0" : "127.0.0.1"
        self.currentPort = port
        self.currentBindAddress = bindAddress
        updateState(.starting)

        // Reject immediately if another process is already listening on the target port
        let preflightClient = OpenListClient(baseURL: listeningURL())
        if await preflightClient.ping() {
            updateState(.failed)
            throw OpenListServiceError.portAlreadyInUse(port)
        }

        try configManager.ensureConfig(bindAddress: bindAddress, httpPort: port, openlistBinaryURL: bin)

        let proc = Process()
        proc.executableURL = bin
        proc.arguments = ["server", "--data", configManager.dataDirectoryURL.path, "--log-std"]
        var env = ProcessInfo.processInfo.environment
        if let initialAdminPassword, !initialAdminPassword.isEmpty {
            env["OPENLIST_ADMIN_PASSWORD"] = initialAdminPassword
        }
        proc.environment = env

        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = pipe

        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty, let chunk = String(data: data, encoding: .utf8) else { return }
            Task { await self?.ingestLogChunk(chunk) }
        }

        proc.terminationHandler = { [weak self] terminated in
            Task { await self?.handleTermination(exitCode: terminated.terminationStatus) }
        }

        try proc.run()
        self.process = proc
        self.outputPipe = pipe
        DiagnosticLogger.shared.info("OpenListService", "Started local OpenList PID=\(proc.processIdentifier) on \(bindAddress):\(port)")

        // Wait for `/ping` readiness AND verify no bind conflict occurred in logs
        let client = OpenListClient(baseURL: listeningURL())
        var healthy = false
        for _ in 0..<60 {
            if logLines.suffix(15).contains(where: { $0.contains("address already in use") }) {
                await stop()
                updateState(.failed)
                throw OpenListServiceError.portAlreadyInUse(port)
            }
            if !proc.isRunning {
                let tail = logLines.suffix(10).joined(separator: "\n")
                updateState(.failed)
                throw OpenListServiceError.processExitedEarly(proc.terminationStatus, tail)
            }
            if await client.ping() {
                healthy = true
                break
            }
            try await Task.sleep(nanoseconds: 200_000_000)
        }

        guard healthy else {
            await stop()
            updateState(.failed)
            throw OpenListServiceError.startTimeout
        }

        // If an explicit admin password was requested, apply it now that DB/admin user is initialized
        if let initialAdminPassword, !initialAdminPassword.isEmpty {
            try? setAdminPassword(initialAdminPassword)
        }

        updateState(.running)
    }

    public func stop() async {
        guard let proc = process else {
            updateState(.stopped)
            return
        }
        updateState(.stopping)
        outputPipe?.fileHandleForReading.readabilityHandler = nil
        if proc.isRunning {
            proc.terminate()
            let deadline = Date().addingTimeInterval(4.0)
            while proc.isRunning && Date() < deadline {
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            if proc.isRunning {
                kill(proc.processIdentifier, SIGKILL)
            }
        }
        self.process = nil
        self.outputPipe = nil
        updateState(.stopped)
        DiagnosticLogger.shared.info("OpenListService", "Stopped local OpenList service")
    }

    public func restart(port: Int? = nil, allowLAN: Bool? = nil) async throws {
        let targetPort = port ?? currentPort
        let targetLAN = allowLAN ?? (currentBindAddress == "0.0.0.0")
        await stop()
        try await start(port: targetPort, allowLAN: targetLAN)
    }

    /// Sets the local OpenList admin password using the official CLI against the initialized database.
    public func setAdminPassword(_ newPassword: String) throws {
        guard let bin = resolveBinaryURL() else {
            throw OpenListServiceError.binaryNotFound(container.kernelDirectoryURL.path)
        }
        let proc = Process()
        proc.executableURL = bin
        proc.arguments = ["admin", "set", newPassword, "--data", configManager.dataDirectoryURL.path, "--log-std"]
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = pipe
        try proc.run()
        proc.waitUntilExit()
    }

    private func ingestLogChunk(_ chunk: String) {
        let lines = chunk.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
        for line in lines {
            logLines.append(line)
            onLogLine?(line)
        }
        if logLines.count > maxLogLines {
            logLines.removeFirst(logLines.count - maxLogLines)
        }
    }

    private func handleTermination(exitCode: Int32) {
        outputPipe?.fileHandleForReading.readabilityHandler = nil
        if state != .stopping && state != .stopped {
            DiagnosticLogger.shared.error("OpenListService", "Local OpenList exited unexpectedly with code \(exitCode)")
            updateState(.failed)
        } else {
            updateState(.stopped)
        }
        process = nil
        outputPipe = nil
    }

    private func updateState(_ newState: LocalServiceState) {
        self.state = newState
        onStateChange?(newState)
    }
}
