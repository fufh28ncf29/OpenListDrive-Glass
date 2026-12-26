import Darwin
import Foundation
import OpenListCore

public struct RcloneHardwareProfile: Sendable, Hashable {
    public let totalRAMBytes: UInt64
    public let cacheDriveFreeBytes: UInt64
    public let cpuCount: Int

    public init(totalRAMBytes: UInt64, cacheDriveFreeBytes: UInt64, cpuCount: Int) {
        self.totalRAMBytes = totalRAMBytes
        self.cacheDriveFreeBytes = cacheDriveFreeBytes
        self.cpuCount = cpuCount
    }

    public static func detect(cacheDir: URL) -> RcloneHardwareProfile {
        let ram = max(UInt64(4) * 1024 * 1024 * 1024, ProcessInfo.processInfo.physicalMemory)
        let cpus = max(2, ProcessInfo.processInfo.activeProcessorCount)
        var freeDisk: UInt64 = UInt64(50) * 1024 * 1024 * 1024
        if let vals = try? cacheDir.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey]) {
            if let important = vals.volumeAvailableCapacityForImportantUsage, important > 0 {
                freeDisk = UInt64(important)
            } else if let avail = vals.volumeAvailableCapacity, avail > 0 {
                freeDisk = UInt64(avail)
            }
        }
        return RcloneHardwareProfile(totalRAMBytes: ram, cacheDriveFreeBytes: freeDisk, cpuCount: cpus)
    }
}

public struct RcloneTunedPlan: Sendable, Hashable {
    public let preset: RcloneMountPreset
    public let engine: RcloneMacMountEngine
    public let vfsCacheMode: String
    public let vfsCacheMaxSizeMB: Int64
    public let vfsReadChunkSizeMB: Int
    public let vfsReadChunkSizeLimitMB: Int
    public let vfsReadAheadMB: Int
    public let bufferSizeMB: Int
    public let multiThreadStreams: Int
    public let multiThreadCutoffMB: Int
    public let transfers: Int
    public let dirCacheTime: String
    public let attrTimeout: String
    public let vfsWriteBack: String
    public let summaryLine: String
}

/// Hardware-aware auto-tuner for macOS `rclone nfsmount` / `rclone mount` (FUSE-T),
/// mirroring Windows `RcloneAutoTuner` so both desktop platforms share consistent performance tiers.
public enum RcloneAutoTuner {
    public static let remoteName = "openlist"

    public static func computePlan(
        preset: RcloneMountPreset,
        engine: RcloneMacMountEngine,
        hw: RcloneHardwareProfile
    ) -> RcloneTunedPlan {
        let ramGB = Double(hw.totalRAMBytes) / (1024.0 * 1024.0 * 1024.0)
        let freeDiskMB = Int64(hw.cacheDriveFreeBytes / (1024 * 1024))
        let safeDiskCapMB = max(Int64(2048), Int64(Double(freeDiskMB) * 0.20))

        let cacheMode: String
        let presetDiskCapMB: Int64
        let chunkMB: Int
        let chunkLimitMB: Int
        let readAheadMB: Int
        let bufferMB: Int
        let multiThreadStreams: Int
        let multiThreadCutoffMB: Int
        let transfers: Int
        let dirCacheTime: String

        switch preset {
        case .lightCache:
            cacheMode = "writes"
            presetDiskCapMB = 4096
            chunkMB = 1
            chunkLimitMB = 32
            readAheadMB = 0
            bufferMB = 4
            multiThreadStreams = 1
            multiThreadCutoffMB = 256
            transfers = 2
            dirCacheTime = "24h"

        case .highThroughput:
            cacheMode = "full"
            presetDiskCapMB = 30720
            chunkMB = 4
            chunkLimitMB = 128
            readAheadMB = ramGB <= 8 ? 16 : 32
            bufferMB = ramGB <= 8 ? 16 : 32
            multiThreadStreams = (ramGB > 16 && hw.cpuCount >= 8) ? 4 : 3
            multiThreadCutoffMB = 64
            transfers = 4
            dirCacheTime = "72h"

        case .streaming:
            // macOS Finder-safe adaptive profile: 1MB initial chunk + 0 read-ahead prevents Finder/QuickLook
            // 4KB header probes from triggering multi-GB bandwidth storms, while sequential video playback
            // automatically ramps chunk sizes 1M -> 2M -> 4M -> 8M -> 16M -> 64M!
            cacheMode = "full"
            presetDiskCapMB = 12288
            chunkMB = 1
            chunkLimitMB = 64
            readAheadMB = 0
            bufferMB = ramGB <= 8 ? 8 : 16
            multiThreadStreams = ramGB <= 8 ? 2 : 3
            multiThreadCutoffMB = 128
            transfers = 3
            dirCacheTime = "72h"
        }

        let maxCacheMB = max(Int64(1024), min(presetDiskCapMB, safeDiskCapMB))
        let cacheGB = Double(maxCacheMB) / 1024.0
        let engineShort = engine == .nfsmount ? "NFS" : "FUSE-T"
        let aheadLabel = readAheadMB > 0 ? "ahead=\(readAheadMB)M" : "按需零预读"
        let summary = "\(engineShort) · \(preset.shortName) · cache=\(cacheMode)(\(String(format: "%.1f", cacheGB))G) · chunk=\(chunkMB)M→\(chunkLimitMB)M · \(aheadLabel) · 索引桥加速"

        return RcloneTunedPlan(
            preset: preset,
            engine: engine,
            vfsCacheMode: cacheMode,
            vfsCacheMaxSizeMB: maxCacheMB,
            vfsReadChunkSizeMB: chunkMB,
            vfsReadChunkSizeLimitMB: chunkLimitMB,
            vfsReadAheadMB: readAheadMB,
            bufferSizeMB: bufferMB,
            multiThreadStreams: multiThreadStreams,
            multiThreadCutoffMB: multiThreadCutoffMB,
            transfers: transfers,
            dirCacheTime: dirCacheTime,
            attrTimeout: "5m",
            vfsWriteBack: "5s",
            summaryLine: summary
        )
    }

    public static func buildRemoteSpec(_ remoteRootPath: String) -> String {
        let norm = OpenListPath.normalize(remoteRootPath)
        if norm == "/" { return "\(remoteName):" }
        return "\(remoteName):\(norm.dropFirst())"
    }

    public static func sanitizeMountFolderName(_ raw: String) -> String {
        let forbidden = CharacterSet(charactersIn: "/:\\\"<>|?*")
        let parts = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .components(separatedBy: forbidden)
            .filter { !$0.isEmpty }
        let joined = parts.joined(separator: "-")
        let trimmed = String(joined.prefix(40)).trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "OpenListDrive" : trimmed
    }

    /// Builds the macOS `rclone nfsmount` or `rclone mount` (FUSE-T) argument vector.
    /// Zero secrets are ever placed in argv — WebDAV and RC credentials are passed strictly via process environment variables.
    public static func buildMacMountArguments(
        remoteRootPath: String,
        mountPoint: String,
        volumeName: String,
        readOnly: Bool,
        plan: RcloneTunedPlan,
        cacheDir: String,
        logFilePath: String,
        rcPort: Int
    ) -> [String] {
        let subcommand = plan.engine == .nfsmount ? "nfsmount" : "mount"
        var args: [String] = [
            subcommand,
            buildRemoteSpec(remoteRootPath),
            mountPoint,
            "--config", "/dev/null",
            "--cache-dir", cacheDir,
            "--vfs-cache-mode", plan.vfsCacheMode,
            "--vfs-cache-max-size", "\(plan.vfsCacheMaxSizeMB)M",
            "--vfs-cache-max-age", "24h",
            "--vfs-cache-poll-interval", "1m",
            "--vfs-read-chunk-size", "\(plan.vfsReadChunkSizeMB)M",
            "--vfs-read-chunk-size-limit", "\(plan.vfsReadChunkSizeLimitMB)M",
            "--buffer-size", "\(plan.bufferSizeMB)M",
            "--multi-thread-streams", "\(plan.multiThreadStreams)",
            "--multi-thread-cutoff", "\(plan.multiThreadCutoffMB)M",
            "--transfers", "\(plan.transfers)",
            "--dir-cache-time", plan.dirCacheTime,
            "--attr-timeout", plan.attrTimeout,
            "--vfs-write-back", plan.vfsWriteBack,
            "--vfs-read-wait", "10ms",
            "--vfs-fast-fingerprint",
            "--no-modtime",
            "--no-checksum",
            "--exclude", ".DS_Store",
            "--exclude", "._*",
            "--exclude", ".Spotlight-V100/**",
            "--exclude", ".Trashes/**",
            "--exclude", ".fseventsd/**",
            "--exclude", ".TemporaryItems/**",
            "--rc",
            "--rc-addr", "127.0.0.1:\(rcPort)",
            "--log-level", "INFO",
            "--log-file", logFilePath
        ]

        if plan.vfsReadAheadMB > 0 {
            args.append(contentsOf: ["--vfs-read-ahead", "\(plan.vfsReadAheadMB)M"])
        }

        if plan.engine == .fuseT {
            args.append(contentsOf: ["--volname", sanitizeMountFolderName(volumeName), "-o", "noappledouble", "-o", "noapplexattr"])
        }

        if readOnly {
            args.append("--read-only")
        }

        return args
    }
}

public struct ActiveRcloneMacMount: Identifiable, Hashable, Sendable {
    public let id: UUID
    public let siteID: UUID
    public let siteName: String
    public let remoteRootPath: String
    public let mountPoint: String
    public let plan: RcloneTunedPlan
    public let mountedAt: Date
    public let rcPort: Int
}

public struct RcloneMacLiveStats: Sendable, Hashable {
    public let speedBytesPerSec: Double
    public let totalBytes: Int64
    public let activeTransfers: Int
    public let vfsPendingUploads: Int
    public let errors: Int
}

/// Manages macOS `rclone nfsmount` (zero kext/macFUSE default) and optional `FUSE-T` mounts
/// with auto-tuned VFS parameters, env-only credentials, RC live stats/refresh, and clean unmount.
public actor RcloneMountManager {
    private struct RunningMount {
        let info: ActiveRcloneMacMount
        let process: Process
        let bridge: LocalWebDAVBridge?
        let rcUser: String
        let rcPass: String
        let logFilePath: String
    }

    private var mounts: [UUID: RunningMount] = [:]

    public init() {}

    public static func locateRcloneBinary() -> String? {
        var candidates: [String] = []
        if let resURL = Bundle.main.resourceURL {
            candidates.append(resURL.appendingPathComponent("Binaries/rclone").path)
            candidates.append(resURL.appendingPathComponent("rclone").path)
        }
        candidates.append(Bundle.main.bundleURL.appendingPathComponent("Contents/Resources/Binaries/rclone").path)
        candidates.append(contentsOf: [
            "/opt/homebrew/bin/rclone",
            "/usr/local/bin/rclone",
            "/usr/bin/rclone"
        ])

        let fm = FileManager.default
        for path in candidates where fm.isExecutableFile(atPath: path) {
            return path
        }
        return nil
    }

    public static func isFUSETAvailable() -> Bool {
        let fm = FileManager.default
        let markers = [
            "/usr/local/lib/libfuse-t.dylib",
            "/opt/homebrew/lib/libfuse-t.dylib",
            "/Library/Application Support/fuse-t"
        ]
        return markers.contains { fm.fileExists(atPath: $0) }
    }

    public static func detectVersion(executablePath: String? = nil) -> String? {
        guard let bin = executablePath ?? locateRcloneBinary() else { return nil }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: bin)
        proc.arguments = ["version"]
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = Pipe()
        guard (try? proc.run()) != nil else { return nil }
        proc.waitUntilExit()
        let out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        return out.split(separator: "\n").first.map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
    }

    public func activeMounts() -> [ActiveRcloneMacMount] {
        // Prune exited processes
        for (id, entry) in mounts where !entry.process.isRunning {
            mounts.removeValue(forKey: id)
        }
        return mounts.values.map(\.info).sorted { $0.mountedAt < $1.mountedAt }
    }

    public func mount(
        site: SiteProfile,
        password: String,
        remoteRootPath: String = "/",
        preset: RcloneMountPreset = .streaming,
        engine: RcloneMacMountEngine = .nfsmount,
        readOnly: Bool = false,
        cacheBaseDir: URL,
        logsDir: URL,
        database: MetadataDatabase? = nil
    ) async throws -> ActiveRcloneMacMount {
        guard let rcloneBin = Self.locateRcloneBinary() else {
            throw NSError(domain: "OpenListDrive.Rclone", code: -1, userInfo: [
                NSLocalizedDescriptionKey: "未找到内置或系统 rclone 可执行文件。请重新安装包含 rclone 的安装包或执行 `brew install rclone`。"
            ])
        }
        guard let webDAVURL = site.webDAVEndpointURL else {
            throw NSError(domain: "OpenListDrive.Rclone", code: -2, userInfo: [
                NSLocalizedDescriptionKey: "站点缺少有效的 WebDAV 端点地址"
            ])
        }

        let effectiveEngine: RcloneMacMountEngine = (engine == .fuseT && !Self.isFUSETAvailable()) ? .nfsmount : engine

        // Reuse existing active mount if same site & path
        if let existing = mounts.values.first(where: {
            $0.info.siteID == site.id
            && $0.info.remoteRootPath == OpenListPath.normalize(remoteRootPath)
            && $0.process.isRunning
        }) {
            return existing.info
        }

        let mountID = UUID()
        let fm = FileManager.default
        let mountRoot = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("OpenListDrive-Mounts", isDirectory: true)
        try fm.createDirectory(at: mountRoot, withIntermediateDirectories: true)

        let baseFolderName = RcloneAutoTuner.sanitizeMountFolderName(
            remoteRootPath == "/" ? site.name : "\(site.name)-\(OpenListPath.basename(of: remoteRootPath))"
        )
        var mountURL = mountRoot.appendingPathComponent(baseFolderName, isDirectory: true)
        if mounts.values.contains(where: { $0.info.mountPoint == mountURL.path }) {
            mountURL = mountRoot.appendingPathComponent("\(baseFolderName)-\(mountID.uuidString.prefix(4))", isDirectory: true)
        }
        try fm.createDirectory(at: mountURL, withIntermediateDirectories: true)

        let cacheDir = cacheBaseDir.appendingPathComponent("rclone-vfs/\(mountID.uuidString)", isDirectory: true)
        try fm.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: logsDir, withIntermediateDirectories: true)

        let logFile = logsDir.appendingPathComponent("rclone-mount-\(baseFolderName).log").path
        let hw = RcloneHardwareProfile.detect(cacheDir: cacheDir)
        let plan = RcloneAutoTuner.computePlan(preset: preset, engine: effectiveEngine, hw: hw)
        let rcPort = try Self.allocateLoopbackPort()
        let rcUser = "oldrive"
        let rcPass = Self.randomSecret()

        let obscuredPass = password.isEmpty ? "" : try await Self.obscurePassword(rcloneBin: rcloneBin, plainPassword: password)
        let args = RcloneAutoTuner.buildMacMountArguments(
            remoteRootPath: remoteRootPath,
            mountPoint: mountURL.path,
            volumeName: baseFolderName,
            readOnly: readOnly,
            plan: plan,
            cacheDir: cacheDir.path,
            logFilePath: logFile,
            rcPort: rcPort
        )

        // Start thin Local WebDAV Index & Junk-Filter Bridge in front of OpenList /dav!
        // Intercepts .DS_Store / ._* / Spotlight noise in memory and serves indexed directories from SQLite in <2ms!
        var bridge: LocalWebDAVBridge?
        var effectiveWebDAVURL = webDAVURL.absoluteString.hasSuffix("/")
            ? webDAVURL
            : (URL(string: webDAVURL.absoluteString + "/") ?? webDAVURL)
        do {
            let b = LocalWebDAVBridge(siteID: site.id, upstreamWebDAVURL: effectiveWebDAVURL, database: database)
            _ = try await b.start()
            bridge = b
            effectiveWebDAVURL = b.localWebDAVURL.absoluteString.hasSuffix("/")
                ? b.localWebDAVURL
                : (URL(string: b.localWebDAVURL.absoluteString + "/") ?? b.localWebDAVURL)
        } catch {
            DiagnosticLogger.shared.warning("RcloneMount", "Local WebDAV bridge unavailable, falling back to direct OpenList WebDAV: \(error.localizedDescription)")
        }

        let effectiveUser = site.username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "admin" : site.username.trimmingCharacters(in: .whitespacesAndNewlines)
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: rcloneBin)
        proc.arguments = args
        var env = ProcessInfo.processInfo.environment
        env["RCLONE_CONFIG_OPENLIST_TYPE"] = "webdav"
        env["RCLONE_CONFIG_OPENLIST_URL"] = effectiveWebDAVURL.absoluteString
        env["RCLONE_CONFIG_OPENLIST_VENDOR"] = "other"
        if !effectiveUser.isEmpty {
            env["RCLONE_CONFIG_OPENLIST_USER"] = effectiveUser
        }
        if !obscuredPass.isEmpty {
            env["RCLONE_CONFIG_OPENLIST_PASS"] = obscuredPass
        }
        env["RCLONE_RC_USER"] = rcUser
        env["RCLONE_RC_PASS"] = rcPass
        proc.environment = env
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        DiagnosticLogger.shared.info("RcloneMount", "Launching rclone -> \(effectiveWebDAVURL.absoluteString) (user='\(effectiveUser)', hasPass=\(!obscuredPass.isEmpty), root='\(remoteRootPath)')")

        do {
            try proc.run()
        } catch {
            bridge?.stop()
            throw error
        }

        // Wait up to 12 seconds for mountPoint to show up in active OS mount table
        var mounted = false
        for _ in 0..<60 {
            if !proc.isRunning {
                bridge?.stop()
                let tail = Self.readLogTail(logFile)
                throw NSError(domain: "OpenListDrive.Rclone", code: Int(proc.terminationStatus), userInfo: [
                    NSLocalizedDescriptionKey: "rclone 挂载启动失败 (exit=\(proc.terminationStatus))\(tail.isEmpty ? "" : "：\(tail)")"
                ])
            }
            if Self.isPathMounted(mountURL.path) {
                mounted = true
                break
            }
            try await Task.sleep(nanoseconds: 200_000_000)
        }

        if !mounted {
            let tail = Self.readLogTail(logFile)
            proc.terminate()
            bridge?.stop()
            throw NSError(domain: "OpenListDrive.Rclone", code: -3, userInfo: [
                NSLocalizedDescriptionKey: "rclone 挂载超时未就绪\(tail.isEmpty ? "" : "：\(tail)")"
            ])
        }

        let info = ActiveRcloneMacMount(
            id: mountID,
            siteID: site.id,
            siteName: site.name,
            remoteRootPath: OpenListPath.normalize(remoteRootPath),
            mountPoint: mountURL.path,
            plan: plan,
            mountedAt: Date(),
            rcPort: rcPort
        )
        mounts[mountID] = RunningMount(info: info, process: proc, bridge: bridge, rcUser: rcUser, rcPass: rcPass, logFilePath: logFile)
        DiagnosticLogger.shared.info("RcloneMount", "Mounted \(info.mountPoint) -> \(info.remoteRootPath) (\(plan.summaryLine))")

        // Prewarm root directory listing asynchronously via RC so first Finder open is instant!
        Task {
            _ = await self.postRC(port: rcPort, user: rcUser, pass: rcPass, endpoint: "/vfs/refresh", body: ["_async": true])
        }
        return info
    }

    public func liveStats(for mountID: UUID) async -> RcloneMacLiveStats? {
        guard let entry = mounts[mountID], entry.process.isRunning else { return nil }
        guard let statsObj = await postRC(port: entry.info.rcPort, user: entry.rcUser, pass: entry.rcPass, endpoint: "/core/stats", body: [:]) else {
            return nil
        }
        let speed = statsObj["speed"] as? Double ?? 0
        let bytes = (statsObj["bytes"] as? NSNumber)?.int64Value ?? 0
        let transferring = (statsObj["transferring"] as? [Any])?.count ?? 0
        let errors = statsObj["errors"] as? Int ?? 0

        var pending = 0
        if let qObj = await postRC(port: entry.info.rcPort, user: entry.rcUser, pass: entry.rcPass, endpoint: "/vfs/queue", body: [:]),
           let qArr = qObj["queue"] as? [Any] {
            pending = qArr.count
        }
        return RcloneMacLiveStats(
            speedBytesPerSec: speed,
            totalBytes: bytes,
            activeTransfers: transferring,
            vfsPendingUploads: pending,
            errors: errors
        )
    }

    public func refreshRemoteParent(siteID: UUID, remotePath: String) async {
        let norm = OpenListPath.normalize(remotePath)
        let parent = OpenListPath.parent(of: norm)
        for entry in mounts.values where entry.info.siteID == siteID && entry.process.isRunning {
            let root = entry.info.remoteRootPath
            let relDir: String
            if root == "/" {
                relDir = String(parent.dropFirst())
            } else if parent == root {
                relDir = ""
            } else if parent.hasPrefix(root + "/") {
                relDir = String(parent.dropFirst(root.count + 1))
            } else {
                continue
            }
            _ = await postRC(
                port: entry.info.rcPort,
                user: entry.rcUser,
                pass: entry.rcPass,
                endpoint: "/vfs/refresh",
                body: ["dir": relDir, "_async": true]
            )
        }
    }

    public func bridgeStats(for mountID: UUID) async -> LocalWebDAVBridgeStats {
        guard let bridge = mounts[mountID]?.bridge else { return .zero }
        return await bridge.stats()
    }

    public func unmount(mountID: UUID) async {
        guard let entry = mounts.removeValue(forKey: mountID) else { return }
        if entry.process.isRunning {
            _ = await postRC(port: entry.info.rcPort, user: entry.rcUser, pass: entry.rcPass, endpoint: "/core/quit", body: [:])
            for _ in 0..<20 where entry.process.isRunning {
                try? await Task.sleep(nanoseconds: 150_000_000)
            }
        }
        if Self.isPathMounted(entry.info.mountPoint) {
            try? await WebDAVMountManager.unmountVolume(at: entry.info.mountPoint)
        }
        if entry.process.isRunning {
            entry.process.terminate()
        }
        entry.bridge?.stop()
        DiagnosticLogger.shared.info("RcloneMount", "Unmounted \(entry.info.mountPoint)")
    }

    public func unmountAll() async {
        let ids = Array(mounts.keys)
        for id in ids {
            await unmount(mountID: id)
        }
    }

    // MARK: - Helpers

    private func postRC(port: Int, user: String, pass: String, endpoint: String, body: [String: Any]) async -> [String: Any]? {
        guard let url = URL(string: "http://127.0.0.1:\(port)\(endpoint)") else { return nil }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 3
        let creds = Data("\(user):\(pass)".utf8).base64EncodedString()
        req.setValue("Basic \(creds)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse,
              (200..<300).contains(http.statusCode) else {
            return nil
        }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    private static func obscurePassword(rcloneBin: String, plainPassword: String) async throws -> String {
        try await withCheckedThrowingContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: rcloneBin)
                proc.arguments = ["obscure", "-"]
                let inPipe = Pipe()
                let outPipe = Pipe()
                let errPipe = Pipe()
                proc.standardInput = inPipe
                proc.standardOutput = outPipe
                proc.standardError = errPipe
                do {
                    try proc.run()
                    // Write raw UTF-8 password without CR/LF so rclone obscure never embeds newline bytes
                    if let data = plainPassword.data(using: .utf8) {
                        inPipe.fileHandleForWriting.write(data)
                    }
                    try? inPipe.fileHandleForWriting.close()
                    proc.waitUntilExit()
                    let out = String(data: outPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
                        .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    if proc.terminationStatus == 0 && !out.isEmpty {
                        cont.resume(returning: out)
                    } else {
                        let err = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
                        cont.resume(throwing: NSError(domain: "OpenListDrive.Rclone", code: Int(proc.terminationStatus), userInfo: [
                            NSLocalizedDescriptionKey: "rclone obscure 失败: \(err)"
                        ]))
                    }
                } catch {
                    cont.resume(throwing: error)
                }
            }
        }
    }

    private static func isPathMounted(_ mountPoint: String) -> Bool {
        let target = URL(fileURLWithPath: mountPoint).standardizedFileURL.path
        var st = statfs()
        if statfs(target, &st) == 0 {
            let mntOn = withUnsafePointer(to: &st.f_mntonname) { ptr in
                ptr.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
            }
            if URL(fileURLWithPath: mntOn).standardizedFileURL.path == target {
                return true
            }
        }
        return false
    }

    private static func allocateLoopbackPort() throws -> Int {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw NSError(domain: "OpenListDrive.Rclone", code: -10, userInfo: [NSLocalizedDescriptionKey: "无法创建本地端口"])
        }
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let bindResult = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0 else {
            throw NSError(domain: "OpenListDrive.Rclone", code: -11, userInfo: [NSLocalizedDescriptionKey: "无法分配 RC 监听端口"])
        }
        var boundAddr = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &boundAddr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &len)
            }
        }
        return Int(UInt16(bigEndian: boundAddr.sin_port))
    }

    private static func randomSecret() -> String {
        var bytes = [UInt8](repeating: 0, count: 24)
        for i in 0..<bytes.count {
            bytes[i] = UInt8.random(in: 0...255)
        }
        return Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private static func readLogTail(_ path: String) -> String {
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return "" }
        let lines = text.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        return lines.suffix(3).joined(separator: " | ")
    }
}
