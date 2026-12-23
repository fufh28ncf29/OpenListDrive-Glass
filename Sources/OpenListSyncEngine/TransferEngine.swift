import Foundation
import OpenListCore
import OpenListSDK

/// Persistent, streaming, bandwidth-throttled Transfer Engine supporting:
/// - Uploads (with mandatory post-upload confirmation)
/// - Downloads (with HTTP Range resume & atomic cache writes)
/// - Cross-drive Copy & Move (SAFETY INVARIANT: source is NEVER deleted until destination copy is verified!)
/// - Pause, Resume, Cancel, Retry, Concurrency Pool, and Persistent History in SQLite.
public actor TransferEngine {
    public let database: MetadataDatabase
    public let container: SharedContainer

    private var clients: [UUID: OpenListClient] = [:]
    private var webdavClients: [UUID: WebDAVClient] = [:]
    private var activeTasks: [UUID: Task<Void, Never>] = [:]
    private var records: [UUID: TransferTaskRecord] = [:]
    private var uploadThrottle = BandwidthThrottle(bytesPerSecondLimit: 0)
    private var downloadThrottle = BandwidthThrottle(bytesPerSecondLimit: 0)
    private var maxConcurrentTransfers: Int = 4
    private var verifyChecksums: Bool = true
    private var onRecordsUpdated: (@Sendable ([TransferTaskRecord]) -> Void)?
    private var onTransferFinished: (@Sendable (TransferTaskRecord) -> Void)?

    public init(database: MetadataDatabase, container: SharedContainer) {
        self.database = database
        self.container = container
    }

    public func registerClient(_ client: OpenListClient, for siteID: UUID) {
        clients[siteID] = client
    }

    public func registerWebDAVClient(_ client: WebDAVClient, for siteID: UUID) {
        webdavClients[siteID] = client
    }

    public func setUpdateCallback(_ callback: (@Sendable ([TransferTaskRecord]) -> Void)?) {
        self.onRecordsUpdated = callback
    }

    public func setCompletionCallback(_ callback: (@Sendable (TransferTaskRecord) -> Void)?) {
        self.onTransferFinished = callback
    }

    public func configure(
        maxConcurrent: Int,
        uploadSpeedLimitKBps: Int,
        downloadSpeedLimitKBps: Int,
        verifyChecksums: Bool
    ) async {
        self.maxConcurrentTransfers = max(1, maxConcurrent)
        self.verifyChecksums = verifyChecksums
        await uploadThrottle.updateLimit(Int64(max(0, uploadSpeedLimitKBps)) * 1024)
        await downloadThrottle.updateLimit(Int64(max(0, downloadSpeedLimitKBps)) * 1024)
    }

    /// Restores interrupted transfers from SQLite on app launch (marks previously `running` tasks as `queued` for safe recovery).
    public func restorePersistedTasks() async throws {
        let persisted = try await database.fetchTransfers(limit: 300)
        for var rec in persisted {
            if rec.state == .running || rec.state == .verifying {
                rec.state = .queued
                rec.bytesPerSecond = 0
                try? await database.upsertTransfer(rec)
            }
            records[rec.id] = rec
        }
        emitUpdate()
        scheduleNext()
    }

    public func allTasks() -> [TransferTaskRecord] {
        records.values.sorted { $0.updatedAt > $1.updatedAt }
    }

    public func currentTransferSpeeds() -> (uploadBytesPerSec: Double, downloadBytesPerSec: Double) {
        var up: Double = 0
        var down: Double = 0
        for rec in records.values where rec.state == .running {
            switch rec.kind {
            case .upload: up += rec.bytesPerSecond
            case .download: down += rec.bytesPerSecond
            case .crossDriveCopy, .crossDriveMove:
                up += rec.bytesPerSecond / 2
                down += rec.bytesPerSecond / 2
            }
        }
        return (up, down)
    }

    // MARK: - Enqueue Operations

    @discardableResult
    public func enqueueUpload(
        localFileURL: URL,
        destinationSiteID: UUID,
        remotePath: String
    ) async throws -> TransferTaskRecord {
        let size = (try? FileManager.default.attributesOfItem(atPath: localFileURL.path)[.size] as? NSNumber)?.int64Value ?? 0
        let rec = TransferTaskRecord(
            kind: .upload,
            fileName: localFileURL.lastPathComponent,
            sourceSiteID: nil,
            sourcePath: localFileURL.path,
            destinationSiteID: destinationSiteID,
            destinationPath: OpenListPath.normalize(remotePath),
            totalBytes: size,
            state: .queued
        )
        return try await persistAndQueue(rec)
    }

    @discardableResult
    public func enqueueDownload(
        sourceSiteID: UUID,
        remotePath: String,
        destinationLocalURL: URL,
        totalBytes: Int64 = 0
    ) async throws -> TransferTaskRecord {
        let rec = TransferTaskRecord(
            kind: .download,
            fileName: OpenListPath.basename(of: remotePath),
            sourceSiteID: sourceSiteID,
            sourcePath: OpenListPath.normalize(remotePath),
            destinationSiteID: nil,
            destinationPath: destinationLocalURL.path,
            totalBytes: totalBytes,
            state: .queued
        )
        return try await persistAndQueue(rec)
    }

    @discardableResult
    public func enqueueCrossDriveTransfer(
        sourceSiteID: UUID,
        sourcePath: String,
        destinationSiteID: UUID,
        destinationPath: String,
        deleteSourceAfterVerifiedCopy: Bool,
        totalBytes: Int64 = 0
    ) async throws -> TransferTaskRecord {
        let rec = TransferTaskRecord(
            kind: deleteSourceAfterVerifiedCopy ? .crossDriveMove : .crossDriveCopy,
            fileName: OpenListPath.basename(of: sourcePath),
            sourceSiteID: sourceSiteID,
            sourcePath: OpenListPath.normalize(sourcePath),
            destinationSiteID: destinationSiteID,
            destinationPath: OpenListPath.normalize(destinationPath),
            totalBytes: totalBytes,
            state: .queued
        )
        return try await persistAndQueue(rec)
    }

    // MARK: - Task Control

    public func pauseTask(id: UUID) async {
        activeTasks[id]?.cancel()
        activeTasks.removeValue(forKey: id)
        if var rec = records[id], !rec.state.isTerminal {
            rec.state = .paused
            rec.bytesPerSecond = 0
            rec.updatedAt = Date()
            records[id] = rec
            try? await database.upsertTransfer(rec)
            emitUpdate()
        }
        scheduleNext()
    }

    public func resumeTask(id: UUID) async {
        if var rec = records[id], rec.state == .paused || rec.state == .failed {
            rec.state = .queued
            rec.errorMessage = nil
            rec.updatedAt = Date()
            records[id] = rec
            try? await database.upsertTransfer(rec)
            emitUpdate()
            scheduleNext()
        }
    }

    public func cancelTask(id: UUID) async {
        activeTasks[id]?.cancel()
        activeTasks.removeValue(forKey: id)
        if var rec = records[id], !rec.state.isTerminal {
            rec.state = .cancelled
            rec.bytesPerSecond = 0
            rec.updatedAt = Date()
            records[id] = rec
            try? await database.upsertTransfer(rec)
            emitUpdate()
        }
        scheduleNext()
    }

    public func clearFinishedHistory() async {
        try? await database.clearCompletedTransfers()
        records = records.filter { !$0.value.state.isTerminal || $0.value.state == .failed }
        emitUpdate()
    }

    /// Pauses every active and queued transfer task cleanly.
    public func pauseAll() async {
        for (id, runner) in activeTasks {
            runner.cancel()
            activeTasks.removeValue(forKey: id)
        }
        for (id, var rec) in records where rec.state == .running || rec.state == .queued || rec.state == .verifying {
            rec.state = .paused
            rec.bytesPerSecond = 0
            rec.updatedAt = Date()
            records[id] = rec
            try? await database.upsertTransfer(rec)
        }
        emitUpdate()
    }

    /// Resumes all paused transfer tasks cleanly.
    public func resumeAll() async {
        for (id, var rec) in records where rec.state == .paused {
            rec.state = .queued
            rec.errorMessage = nil
            rec.updatedAt = Date()
            records[id] = rec
            try? await database.upsertTransfer(rec)
        }
        emitUpdate()
        scheduleNext()
    }

    /// Retries all failed transfer tasks cleanly.
    public func retryAllFailed() async {
        for (id, var rec) in records where rec.state == .failed {
            rec.state = .queued
            rec.retryCount = 0
            rec.errorMessage = nil
            rec.updatedAt = Date()
            records[id] = rec
            try? await database.upsertTransfer(rec)
        }
        emitUpdate()
        scheduleNext()
    }

    /// Recursively creates remote subdirectories and enqueues all files inside `localFolderURL`.
    @discardableResult
    public func enqueueFolderUpload(
        localFolderURL: URL,
        destinationSiteID: UUID,
        remoteParentDir: String,
        ignorePatterns: [String] = IgnoreRuleMatcher.defaultPatterns
    ) async throws -> Int {
        let rootName = localFolderURL.lastPathComponent
        let targetRemoteRoot = OpenListPath.joining(remoteParentDir, rootName)

        if let client = clients[destinationSiteID] {
            try? await client.mkdir(path: targetRemoteRoot)
        } else if let dav = webdavClients[destinationSiteID] {
            try? await dav.mkdir(path: targetRemoteRoot)
        }

        let basePath = localFolderURL.standardizedFileURL.path
        var createdDirs: Set<String> = [targetRemoteRoot]
        var count = 0

        let fileURLs = Self.collectLocalURLs(under: localFolderURL)
        for url in fileURLs {
            let full = url.standardizedFileURL.path
            guard full.hasPrefix(basePath) else { continue }
            var rel = String(full.dropFirst(basePath.count))
            if rel.hasPrefix("/") { rel.removeFirst() }
            if rel.isEmpty || IgnoreRuleMatcher.shouldIgnore(path: rel, patterns: ignorePatterns) { continue }

            let vals = try? url.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey])
            let remotePath = OpenListPath.joining(targetRemoteRoot, rel)
            if vals?.isDirectory == true {
                if !createdDirs.contains(remotePath) {
                    if let client = clients[destinationSiteID] { try? await client.mkdir(path: remotePath) }
                    else if let dav = webdavClients[destinationSiteID] { try? await dav.mkdir(path: remotePath) }
                    createdDirs.insert(remotePath)
                }
            } else if vals?.isRegularFile == true {
                let parentRemote = OpenListPath.parent(of: remotePath)
                if !createdDirs.contains(parentRemote) {
                    if let client = clients[destinationSiteID] { try? await client.mkdir(path: parentRemote) }
                    else if let dav = webdavClients[destinationSiteID] { try? await dav.mkdir(path: parentRemote) }
                    createdDirs.insert(parentRemote)
                }
                _ = try await enqueueUpload(localFileURL: url, destinationSiteID: destinationSiteID, remotePath: remotePath)
                count += 1
            }
        }
        return count
    }

    private nonisolated static func collectLocalURLs(under folderURL: URL) -> [URL] {
        guard let enumerator = FileManager.default.enumerator(
            at: folderURL,
            includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey]
        ) else {
            return []
        }
        var results: [URL] = []
        for case let url as URL in enumerator {
            results.append(url)
        }
        return results
    }

    /// Recursively traverses a remote directory and enqueues all contained files for parallel download.
    @discardableResult
    public func enqueueFolderDownload(
        sourceSiteID: UUID,
        remoteDir: String,
        destinationLocalParent: URL
    ) async throws -> Int {
        let normRoot = OpenListPath.normalize(remoteDir)
        let folderName = OpenListPath.basename(of: normRoot)
        let localRoot = destinationLocalParent.appendingPathComponent(folderName == "/" ? "OpenListDownload" : folderName, isDirectory: true)
        try FileManager.default.createDirectory(at: localRoot, withIntermediateDirectories: true)

        var queue: [(remote: String, local: URL)] = [(normRoot, localRoot)]
        var count = 0

        while !queue.isEmpty {
            let current = queue.removeFirst()
            let listing: DirectoryListing
            if let client = clients[sourceSiteID] {
                listing = try await client.listAllEntries(path: current.remote, refresh: false)
            } else if let dav = webdavClients[sourceSiteID] {
                listing = try await dav.listDirectory(path: current.remote)
            } else {
                throw OpenListError.invalidURL("未找到来源站点客户端")
            }

            for item in listing.items {
                let childLocal = current.local.appendingPathComponent(item.name, isDirectory: item.isDir)
                if item.isDir {
                    try FileManager.default.createDirectory(at: childLocal, withIntermediateDirectories: true)
                    queue.append((item.path, childLocal))
                } else {
                    _ = try await enqueueDownload(
                        sourceSiteID: sourceSiteID,
                        remotePath: item.path,
                        destinationLocalURL: childLocal,
                        totalBytes: item.size
                    )
                    count += 1
                }
            }
        }
        return count
    }

    // MARK: - Execution Scheduler

    private func persistAndQueue(_ rec: TransferTaskRecord) async throws -> TransferTaskRecord {
        records[rec.id] = rec
        try await database.upsertTransfer(rec)
        emitUpdate()
        scheduleNext()
        return rec
    }

    private func scheduleNext() {
        while activeTasks.count < maxConcurrentTransfers {
            guard let next = records.values
                .filter({ $0.state == .queued })
                .sorted(by: { $0.createdAt < $1.createdAt })
                .first else {
                break
            }
            let taskID = next.id
            updateRecord(id: taskID) {
                $0.state = .running
                $0.errorMessage = nil
            }
            let runner = Task<Void, Never> { [weak self] in
                await self?.executeTransfer(id: taskID)
            }
            activeTasks[taskID] = runner
        }
    }

    private func executeTransfer(id: UUID) async {
        defer {
            activeTasks.removeValue(forKey: id)
            scheduleNext()
        }
        guard let task = records[id] else { return }

        do {
            switch task.kind {
            case .upload:
                try await runUpload(task)
            case .download:
                try await runDownload(task)
            case .crossDriveCopy:
                try await runCrossDriveTransfer(task, deleteSource: false)
            case .crossDriveMove:
                try await runCrossDriveTransfer(task, deleteSource: true)
            }

            updateRecord(id: id) {
                $0.state = .completed
                $0.completedBytes = max($0.totalBytes, $0.completedBytes)
                $0.bytesPerSecond = 0
                $0.errorMessage = nil
            }
            if let finished = records[id] {
                onTransferFinished?(finished)
            }
            try? await database.appendAuditLog(
                siteID: task.destinationSiteID ?? task.sourceSiteID,
                category: "Transfer",
                action: task.kind.rawValue,
                targetPath: task.destinationPath,
                outcome: "success",
                detail: "传输并校验成功: \(task.fileName)"
            )
        } catch is CancellationError {
            // Pause or cancel already updated state
        } catch OpenListError.cancelled {
            // Handled by caller
        } catch {
            var shouldRetry = false
            updateRecord(id: id) {
                $0.retryCount += 1
                $0.bytesPerSecond = 0
                $0.errorMessage = error.localizedDescription
                if $0.retryCount <= $0.maxRetries,
                   let olErr = error as? OpenListError, olErr.isNetworkOrTransient {
                    $0.state = .queued
                    shouldRetry = true
                } else {
                    $0.state = .failed
                }
            }
            try? await database.appendAuditLog(
                siteID: task.destinationSiteID ?? task.sourceSiteID,
                category: "Transfer",
                action: task.kind.rawValue,
                targetPath: task.destinationPath,
                outcome: "failed",
                detail: error.localizedDescription
            )
            if shouldRetry {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
            }
        }
    }

    private func runUpload(_ task: TransferTaskRecord) async throws {
        guard let siteID = task.destinationSiteID else {
            throw OpenListError.invalidURL("未找到目标站点")
        }
        let localURL = URL(fileURLWithPath: task.sourcePath)
        if let client = clients[siteID] {
            _ = try await client.uploadFileStream(
                localFileURL: localURL,
                remotePath: task.destinationPath,
                asTask: false,
                verifyChecksum: verifyChecksums
            ) { [weak self] done, total, speed in
                Task {
                    await self?.updateProgress(id: task.id, completed: done, total: total, speed: speed)
                }
            }
        } else if let dav = webdavClients[siteID] {
            try await dav.uploadFile(localFileURL: localURL, remotePath: task.destinationPath)
        } else {
            throw OpenListError.invalidURL("未找到目标站点客户端")
        }
    }

    private func runDownload(_ task: TransferTaskRecord) async throws {
        guard let siteID = task.sourceSiteID else {
            throw OpenListError.invalidURL("未找到来源站点")
        }
        let dstURL = URL(fileURLWithPath: task.destinationPath)
        if let client = clients[siteID] {
            container.ensureSiteDirectories(for: siteID)
            let resumeTemp = container.siteTempURL(for: siteID).appendingPathComponent("dl-\(task.id.uuidString).part")
            _ = try await client.downloadFileStream(
                remotePath: task.sourcePath,
                destinationURL: dstURL,
                resumeTempURL: resumeTemp,
                verifyChecksum: verifyChecksums,
                throttle: downloadThrottle
            ) { [weak self] done, total, speed in
                Task {
                    await self?.updateProgress(id: task.id, completed: done, total: total, speed: speed)
                }
            }
        } else if let dav = webdavClients[siteID] {
            try await dav.downloadFile(remotePath: task.sourcePath, destinationURL: dstURL)
        } else {
            throw OpenListError.invalidURL("未找到来源站点客户端")
        }
    }

    /// Cross-drive copy / move.
    /// DATA SAFETY INVARIANT: Source is NEVER deleted until destination file is confirmed present
    /// with matching size (and hash if supported)!
    private func runCrossDriveTransfer(_ task: TransferTaskRecord, deleteSource: Bool) async throws {
        guard let srcSiteID = task.sourceSiteID, let srcClient = clients[srcSiteID],
              let dstSiteID = task.destinationSiteID, let dstClient = clients[dstSiteID] else {
            throw OpenListError.invalidURL("缺少跨网盘传输站点客户端")
        }

        let srcMeta = try await srcClient.getItem(path: task.sourcePath)
        let dstDir = OpenListPath.parent(of: task.destinationPath)
        let dstName = OpenListPath.basename(of: task.destinationPath)

        // Same OpenList instance & same filename: try server-side copy task first, then poll & verify!
        if srcSiteID == dstSiteID && dstName == OpenListPath.basename(of: task.sourcePath) {
            let tasks = try await srcClient.copy(
                srcDir: OpenListPath.parent(of: task.sourcePath),
                dstDir: dstDir,
                names: [OpenListPath.basename(of: task.sourcePath)]
            )
            // Poll server copy task until finished (up to 10 minutes)
            if let serverTask = tasks.first {
                for _ in 0..<600 {
                    try Task.checkCancellation()
                    let status = try await srcClient.getCopyTaskInfo(taskID: serverTask.id)
                    if status.isSucceeded { break }
                    if status.isFailed {
                        throw OpenListError.serverError(code: 500, message: "服务端复制任务失败: \(status.error)")
                    }
                    try await Task.sleep(nanoseconds: 500_000_000)
                }
            }
        } else {
            // Cross-instance or renamed copy: stream download to isolated temp file, then stream upload to destination!
            container.ensureSiteDirectories(for: dstSiteID)
            let stagingURL = container.siteTempURL(for: dstSiteID)
                .appendingPathComponent("xdrive-\(task.id.uuidString)-\(dstName)")
            defer { try? FileManager.default.removeItem(at: stagingURL) }

            _ = try await srcClient.downloadFileStream(
                remotePath: task.sourcePath,
                destinationURL: stagingURL,
                verifyChecksum: verifyChecksums,
                throttle: downloadThrottle
            ) { [weak self] done, total, speed in
                Task {
                    await self?.updateProgress(id: task.id, completed: done / 2, total: max(1, total), speed: speed)
                }
            }

            _ = try await dstClient.uploadFileStream(
                localFileURL: stagingURL,
                remotePath: task.destinationPath,
                asTask: false,
                verifyChecksum: verifyChecksums
            ) { [weak self] done, total, speed in
                Task {
                    let half = max(1, total) / 2
                    await self?.updateProgress(id: task.id, completed: half + done / 2, total: max(1, total), speed: speed)
                }
            }
        }

        // MANDATORY VERIFICATION before any source deletion!
        updateRecord(id: task.id) { $0.state = .verifying }
        let verifiedDst = try await dstClient.getItem(path: task.destinationPath)
        guard !verifiedDst.isDir, verifiedDst.size == srcMeta.size else {
            throw OpenListError.uploadVerificationFailed(
                "跨网盘目标文件校验失败（期望 \(srcMeta.size) 字节，目标 \(verifiedDst.size) 字节），已中止删除源文件！"
            )
        }
        if let srcHash = srcMeta.preferredHash, let dstHash = verifiedDst.preferredHash,
           srcHash.algorithm == dstHash.algorithm, srcHash.value != dstHash.value {
            throw OpenListError.checksumMismatch(
                algorithm: srcHash.algorithm,
                expected: srcHash.value,
                actual: dstHash.value
            )
        }

        if deleteSource {
            try await srcClient.remove(
                dir: OpenListPath.parent(of: task.sourcePath),
                names: [OpenListPath.basename(of: task.sourcePath)]
            )
        }
    }

    private func updateProgress(id: UUID, completed: Int64, total: Int64, speed: Double) {
        guard var rec = records[id] else { return }
        rec.completedBytes = completed
        if total > 0 { rec.totalBytes = total }
        rec.bytesPerSecond = speed
        rec.updatedAt = Date()
        records[id] = rec
        emitUpdate()
    }

    private func updateRecord(id: UUID, mutate: (inout TransferTaskRecord) -> Void) {
        guard var rec = records[id] else { return }
        mutate(&rec)
        rec.updatedAt = Date()
        records[id] = rec
        Task { try? await database.upsertTransfer(rec) }
        emitUpdate()
    }

    private func emitUpdate() {
        onRecordsUpdated?(allTasks())
    }
}
