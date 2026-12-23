import Foundation
import OpenListCore
import OpenListSDK

public struct SyncCycleSummary: Sendable {
    public let uploadedCount: Int
    public let downloadedCount: Int
    public let deletedLocalCount: Int
    public let deletedRemoteCount: Int
    public let conflictCount: Int
    public let skippedErrorCount: Int
    public let blockedByMassDeleteGuard: Bool
    public let blockedByAuthExpiry: Bool
    public let completedAt: Date

    public var isFullyClean: Bool {
        skippedErrorCount == 0 && !blockedByMassDeleteGuard && !blockedByAuthExpiry
    }
}

public enum SyncEngineError: Error, LocalizedError, Sendable {
    case overlappingFileProviderDirectory(String)
    case clientNotRegistered(UUID)
    case massDeleteGuardTriggered(count: Int, total: Int)

    public var errorDescription: String? {
        switch self {
        case .overlappingFileProviderDirectory(let path):
            return "本地目录冲突或不允许同步：\(path)"
        case .clientNotRegistered(let id):
            return "目标站点 (\(id.uuidString.prefix(8))) 尚未连接，请先启动本地服务或检查远程站点连接"
        case .massDeleteGuardTriggered(let count, let total):
            return "触发大规模删除保护：检测到 \(count)/\(total) 个文件待删除，同步已自动暂停等待人工确认"
        }
    }
}

/// Persistent, standalone bidirectional Sync Engine built over OpenListClient & SQLite MetadataDatabase.
/// Features per-task re-entrancy locking, FSEvents self-write suppression, auto-creation of missing
/// remote sync roots, live task status reporting, conflict copy preservation, and mass-delete protection.
public actor SyncEngine {
    public let database: MetadataDatabase
    public let container: SharedContainer
    public let cacheManager: CacheManager
    public let changeDetector: RemoteChangeDetector

    private var clients: [UUID: OpenListClient] = [:]
    private var watchers: [UUID: LocalFSEventsWatcher] = [:]
    private var runningTaskIDs: Set<UUID> = []
    private var pendingRerunTaskIDs: Set<UUID> = []
    private var recentlyWrittenLocalPaths: [String: Date] = [:]

    private var status: SyncEngineStatus = .idle
    private var isPausedByUser: Bool = false
    private var settings: AppSettings = AppSettings()
    private var approvedMassDeleteTaskIDs: Set<UUID> = []
    private var onStatusChanged: (@Sendable (SyncEngineStatus) -> Void)?
    private var onTaskUpdated: (@Sendable (FolderSyncTask, Bool) -> Void)?

    public init(database: MetadataDatabase, container: SharedContainer) {
        self.database = database
        self.container = container
        self.cacheManager = CacheManager(container: container, database: database)
        self.changeDetector = RemoteChangeDetector(database: database)
    }

    public func setStatusCallback(_ callback: (@Sendable (SyncEngineStatus) -> Void)?) {
        self.onStatusChanged = callback
    }

    public func setTaskUpdatedCallback(_ callback: (@Sendable (FolderSyncTask, Bool) -> Void)?) {
        self.onTaskUpdated = callback
    }

    public func updateSettings(_ newSettings: AppSettings) {
        self.settings = newSettings
    }

    public func registerClient(_ client: OpenListClient, for siteID: UUID) {
        clients[siteID] = client
    }

    public func currentStatus() -> SyncEngineStatus { status }
    public func activeTaskIDsSnapshot() -> Set<UUID> { runningTaskIDs }

    public func pause() {
        isPausedByUser = true
        setStatus(.pausedByUser)
    }

    public func resume() {
        isPausedByUser = false
        setStatus(.idle)
    }

    public func approvePendingMassDeletion(for taskID: UUID) {
        approvedMassDeleteTaskIDs.insert(taskID)
        if status == .pausedMassDeleteGuard {
            setStatus(.idle)
        }
    }

    // MARK: - Standalone Folder Sync Task Management

    public func addFolderSyncTask(_ task: FolderSyncTask) async throws {
        let existing = (try? await database.fetchFolderSyncTasks()) ?? []
        let otherPaths = existing.filter { $0.id != task.id }.map(\.localFolderPath)
        let validation = LocalSyncPathValidator.validatePath(task.localFolderPath, existingTaskPaths: otherPaths)
        guard validation.valid else {
            throw SyncEngineError.overlappingFileProviderDirectory(validation.reason ?? task.localFolderPath)
        }
        try FileManager.default.createDirectory(
            at: URL(fileURLWithPath: task.localFolderPath, isDirectory: true),
            withIntermediateDirectories: true
        )
        try await database.saveFolderSyncTask(task)
        if task.enabled {
            startWatcher(for: task)
        }
    }

    public func setFolderSyncTaskEnabled(id: UUID, enabled: Bool) async throws {
        let tasks = try await database.fetchFolderSyncTasks()
        guard var task = tasks.first(where: { $0.id == id }) else { return }
        task.enabled = enabled
        task.lastStatus = enabled ? "已启用，等待同步" : "已停用"
        try await database.saveFolderSyncTask(task)
        onTaskUpdated?(task, false)
        if enabled {
            startWatcher(for: task)
        } else {
            watchers[id]?.stop()
            watchers.removeValue(forKey: id)
        }
    }

    public func removeFolderSyncTask(id: UUID) async throws {
        watchers[id]?.stop()
        watchers.removeValue(forKey: id)
        pendingRerunTaskIDs.remove(id)
        try await database.deleteFolderSyncTask(id: id)
    }

    public func startAllWatchers() async {
        let tasks = (try? await database.fetchFolderSyncTasks()) ?? []
        for task in tasks where task.enabled {
            startWatcher(for: task)
        }
    }

    public func stopAllWatchers() {
        for watcher in watchers.values {
            watcher.stop()
        }
        watchers.removeAll()
    }

    private func startWatcher(for task: FolderSyncTask) {
        watchers[task.id]?.stop()
        let taskID = task.id
        let watcher = LocalFSEventsWatcher(path: task.localFolderPath) { [weak self] changedPaths in
            Task {
                await self?.handleFSEvents(for: taskID, changedPaths: changedPaths)
            }
        }
        watcher.start()
        watchers[task.id] = watcher
    }

    private func handleFSEvents(for taskID: UUID, changedPaths: [String]) async {
        guard !isPausedByUser else { return }
        pruneExpiredSelfWrites()

        // Filter out events triggered purely by our own recent downloads / temp files
        let meaningful = changedPaths.filter { raw in
            let std = URL(fileURLWithPath: raw).standardizedFileURL.path
            if raw.contains(".openlistdrive.tmp") { return false }
            if let ts = recentlyWrittenLocalPaths[std], Date().timeIntervalSince(ts) < 3.0 {
                return false
            }
            return true
        }
        guard !meaningful.isEmpty else { return }

        guard let tasks = try? await database.fetchFolderSyncTasks(),
              let latestTask = tasks.first(where: { $0.id == taskID && $0.enabled }) else {
            return
        }

        _ = try? await runFolderSync(task: latestTask, forceRemoteRefresh: false)
    }

    // MARK: - Bidirectional Folder Sync Algorithm

    /// Executes one full, deterministic, crash-recoverable sync cycle for a standalone `FolderSyncTask`.
    public func runFolderSync(task: FolderSyncTask, forceRemoteRefresh: Bool = true) async throws -> SyncCycleSummary {
        // Coalesce concurrent triggers for the same task instead of overlapping!
        if runningTaskIDs.contains(task.id) {
            pendingRerunTaskIDs.insert(task.id)
            return SyncCycleSummary(
                uploadedCount: 0, downloadedCount: 0, deletedLocalCount: 0, deletedRemoteCount: 0,
                conflictCount: 0, skippedErrorCount: 0, blockedByMassDeleteGuard: false,
                blockedByAuthExpiry: false, completedAt: Date()
            )
        }

        if isPausedByUser {
            await persistTaskStatus(task, statusText: "同步已暂停（请点击恢复同步）", isRunning: false)
            return SyncCycleSummary(
                uploadedCount: 0, downloadedCount: 0, deletedLocalCount: 0, deletedRemoteCount: 0,
                conflictCount: 0, skippedErrorCount: 0, blockedByMassDeleteGuard: false,
                blockedByAuthExpiry: false, completedAt: Date()
            )
        }

        let validation = LocalSyncPathValidator.validatePath(task.localFolderPath)
        guard validation.valid else {
            let reason = validation.reason ?? task.localFolderPath
            await persistTaskStatus(task, statusText: "配置无效：\(reason)", isRunning: false)
            throw SyncEngineError.overlappingFileProviderDirectory(reason)
        }

        guard let client = clients[task.siteID] else {
            await persistTaskStatus(task, statusText: "站点未连接，请检查服务器状态后重试", isRunning: false)
            throw SyncEngineError.clientNotRegistered(task.siteID)
        }

        runningTaskIDs.insert(task.id)
        defer {
            runningTaskIDs.remove(task.id)
            if pendingRerunTaskIDs.remove(task.id) != nil {
                let rerunID = task.id
                Task { [weak self] in
                    try? await Task.sleep(nanoseconds: 400_000_000)
                    guard let self else { return }
                    if let tasks = try? await self.database.fetchFolderSyncTasks(),
                       let latest = tasks.first(where: { $0.id == rerunID && $0.enabled }) {
                        _ = try? await self.runFolderSync(task: latest, forceRemoteRefresh: false)
                    }
                }
            }
        }

        setStatus(.syncing)
        await persistTaskStatus(task, statusText: "正在扫描本地与云端目录…", isRunning: true)

        // 3. Load tracked baseline index for this task's remote prefix
        let trackedAll = try await database.fetchAllItems(siteID: task.siteID)
        var baselineByRelPath: [String: IndexedFileRecord] = [:]
        for rec in trackedAll where !rec.isDir {
            if let rel = relativePath(of: rec.remotePath, under: task.remoteFolderPath),
               !IgnoreRuleMatcher.shouldIgnore(path: rel, patterns: task.ignorePatterns),
               matchesSelectiveSubpaths(rel, selectiveSubpaths: task.selectiveSubpaths) {
                baselineByRelPath[rel] = rec
            }
        }

        let localRoot = URL(fileURLWithPath: task.localFolderPath, isDirectory: true)
        if !baselineByRelPath.isEmpty && !FileManager.default.fileExists(atPath: localRoot.path) {
            await persistTaskStatus(task, statusText: "同步根目录已离线，已暂停同步以保护云端文件", isRunning: false)
            setStatus(.error)
            return SyncCycleSummary(uploadedCount: 0, downloadedCount: 0, deletedLocalCount: 0, deletedRemoteCount: 0,
                conflictCount: 0, skippedErrorCount: 1, blockedByMassDeleteGuard: false, blockedByAuthExpiry: false, completedAt: Date())
        }
        do {
            try FileManager.default.createDirectory(at: localRoot, withIntermediateDirectories: true)
        } catch {
            await persistTaskStatus(task, statusText: "无法访问本地目录：\(error.localizedDescription)", isRunning: false)
            setStatus(.error)
            throw error
        }

        // 1. Fetch remote listing (auto-create remote root directory if missing & writable; NEVER delete local files on failure!)
        let remoteEntries: [String: RemoteFileItem]
        do {
            remoteEntries = try await collectRemoteTree(
                client: client,
                remoteRoot: task.remoteFolderPath,
                selectiveSubpaths: task.selectiveSubpaths,
                ignorePatterns: task.ignorePatterns,
                refresh: forceRemoteRefresh
            )
        } catch OpenListError.notFound {
            if task.direction != .downloadOnly && baselineByRelPath.isEmpty {
                do {
                    try await ensureRemoteDirectoryChain(client: client, remoteDir: task.remoteFolderPath)
                    remoteEntries = try await collectRemoteTree(client: client, remoteRoot: task.remoteFolderPath,
                        selectiveSubpaths: task.selectiveSubpaths, ignorePatterns: task.ignorePatterns, refresh: true)
                } catch {
                    let msg = "云端目录「\(task.remoteFolderPath)」不存在且无法创建（请确认路径位于已挂载存储下）：\(error.localizedDescription)"
                    await persistTaskStatus(task, statusText: msg, isRunning: false)
                    setStatus(.error)
                    try? await database.appendAuditLog(
                        siteID: task.siteID,
                        category: "Sync",
                        action: "RemoteRootCreateFailed",
                        targetPath: task.remoteFolderPath,
                        outcome: "error",
                        detail: msg
                    )
                    return SyncCycleSummary(
                        uploadedCount: 0, downloadedCount: 0, deletedLocalCount: 0, deletedRemoteCount: 0,
                        conflictCount: 0, skippedErrorCount: 1, blockedByMassDeleteGuard: false,
                        blockedByAuthExpiry: false, completedAt: Date()
                    )
                }
            } else {
                let msg = "云端目录「\(task.remoteFolderPath)」不可用，已中止本轮同步以保护本地文件"
                await persistTaskStatus(task, statusText: msg, isRunning: false)
                setStatus(.error)
                return SyncCycleSummary(
                    uploadedCount: 0, downloadedCount: 0, deletedLocalCount: 0, deletedRemoteCount: 0,
                    conflictCount: 0, skippedErrorCount: 1, blockedByMassDeleteGuard: false,
                    blockedByAuthExpiry: false, completedAt: Date()
                )
            }
        } catch let olErr as OpenListError where olErr.isAuthFailure {
            setStatus(.pausedAuthExpired)
            await persistTaskStatus(task, statusText: "站点认证已失效，请重新认证", isRunning: false)
            try? await database.appendAuditLog(
                siteID: task.siteID,
                category: "Sync",
                action: "AuthPaused",
                targetPath: task.remoteFolderPath,
                outcome: "paused",
                detail: olErr.localizedDescription
            )
            return SyncCycleSummary(
                uploadedCount: 0, downloadedCount: 0, deletedLocalCount: 0, deletedRemoteCount: 0,
                conflictCount: 0, skippedErrorCount: 1, blockedByMassDeleteGuard: false,
                blockedByAuthExpiry: true, completedAt: Date()
            )
        } catch {
            // Network/server error -> NEVER delete local files, NEVER report "All Synced"!
            let msg = "云端读取失败（已保护本地文件）：\(error.localizedDescription)"
            await persistTaskStatus(task, statusText: msg, isRunning: false)
            setStatus(error is OpenListError ? .offline : .error)
            try? await database.appendAuditLog(
                siteID: task.siteID,
                category: "Sync",
                action: "RemoteScanFailed",
                targetPath: task.remoteFolderPath,
                outcome: "error",
                detail: msg
            )
            return SyncCycleSummary(
                uploadedCount: 0, downloadedCount: 0, deletedLocalCount: 0, deletedRemoteCount: 0,
                conflictCount: 0, skippedErrorCount: 1, blockedByMassDeleteGuard: false,
                blockedByAuthExpiry: false, completedAt: Date()
            )
        }

        // 2. Scan local directory tree
        let localFiles: [String: LocalFileEntry]
        do {
            localFiles = try collectLocalTree(
                localRoot: localRoot,
                selectiveSubpaths: task.selectiveSubpaths,
                ignorePatterns: task.ignorePatterns
            )

        } catch {
            await persistTaskStatus(task, statusText: "本地扫描不完整，已中止同步：\(error.localizedDescription)", isRunning: false)
            setStatus(.error)
            throw error
        }

        // 4. Plan actions (and evaluate Mass-Delete Guard BEFORE performing any deletion!)
        let allRelPaths = Set(localFiles.keys).union(remoteEntries.keys).union(baselineByRelPath.keys)
        var pendingLocalDeletes: [(rel: String, localURL: URL, baseline: IndexedFileRecord)] = []
        var pendingRemoteDeletes: [(rel: String, remote: RemoteFileItem, baseline: IndexedFileRecord)] = []

        for rel in allRelPaths {
            let localInfo = localFiles[rel]
            let remoteInfo = remoteEntries[rel]
            let baseline = baselineByRelPath[rel]

            if let localInfo, remoteInfo == nil, let baseline {
                let localModifiedSinceSync = isLocalModified(localInfo: localInfo, baseline: baseline)
                if !localModifiedSinceSync && (task.direction == .bidirectional || task.direction == .downloadOnly) {
                    pendingLocalDeletes.append((rel, localInfo.url, baseline))
                }
            } else if localInfo == nil, let remoteInfo, !remoteInfo.isDir, let baseline {
                let remoteModifiedSinceSync = remoteInfo.contentVersionFingerprint != baseline.contentVersion
                if !remoteModifiedSinceSync && (task.direction == .bidirectional || task.direction == .uploadOnly) {
                    pendingRemoteDeletes.append((rel, remoteInfo, baseline))
                }
            }
        }

        // MASS-DELETE SAFETY GUARD
        let totalPendingDeletes = pendingLocalDeletes.count + pendingRemoteDeletes.count
        let trackedCount = max(1, baselineByRelPath.count)
        let deleteRatio = Double(totalPendingDeletes) / Double(trackedCount)
        let exceedsThreshold = totalPendingDeletes >= settings.massDeleteThresholdCount ||
            (trackedCount >= 10 && deleteRatio >= settings.massDeleteThresholdRatio && totalPendingDeletes >= 5)

        if exceedsThreshold && !approvedMassDeleteTaskIDs.contains(task.id) {
            setStatus(.pausedMassDeleteGuard)
            await persistTaskStatus(
                task,
                statusText: "已触发安全保护：拦截 \(totalPendingDeletes) 个批量删除，等待确认",
                isRunning: false
            )
            try? await database.appendAuditLog(
                siteID: task.siteID,
                category: "SyncSafety",
                action: "MassDeleteGuard",
                targetPath: task.remoteFolderPath,
                outcome: "blocked",
                detail: "拦截 \(totalPendingDeletes)/\(trackedCount) 个异常批量删除操作，等待用户人工确认"
            )
            return SyncCycleSummary(
                uploadedCount: 0, downloadedCount: 0, deletedLocalCount: 0, deletedRemoteCount: 0,
                conflictCount: 0, skippedErrorCount: 0, blockedByMassDeleteGuard: true,
                blockedByAuthExpiry: false, completedAt: Date()
            )
        }
        approvedMassDeleteTaskIDs.remove(task.id)

        // 5. Execute planned sync actions cleanly
        var uploaded = 0
        var downloaded = 0
        var deletedLocal = 0
        var deletedRemote = 0
        var conflicts = 0
        var errors = 0
        var lastErrorSample: String?

        let fm = FileManager.default
        let sortedRels = allRelPaths.sorted()
        let totalCandidates = sortedRels.count

        for (index, rel) in sortedRels.enumerated() {
            let localInfo = localFiles[rel]
            let remoteInfo = remoteEntries[rel]
            let baseline = baselineByRelPath[rel]
            let fullRemotePath = OpenListPath.joining(task.remoteFolderPath, rel)
            let localURL = localRoot.appendingPathComponent(rel)

            do {
                switch (localInfo, remoteInfo, baseline) {
                case let (local?, nil, nil):
                    // New local file -> Upload
                    guard task.direction != .downloadOnly else { continue }
                    await emitLiveProgress(task, text: "正在上传 (\(index + 1)/\(totalCandidates))：\(local.url.lastPathComponent)")
                    try await ensureRemoteParentDirs(client: client, remotePath: fullRemotePath, root: task.remoteFolderPath)
                    let confirmed = try await client.uploadFileStream(
                        localFileURL: local.url,
                        remotePath: fullRemotePath,
                        verifyChecksum: settings.verifyChecksumWhenSupported
                    )
                    try await recordSyncedState(siteID: task.siteID, remote: confirmed, localURL: local.url)
                    uploaded += 1

                case let (nil, remote?, nil):
                    // New remote file -> Download (skipped in uploadOnly and autoBackup)
                    guard !remote.isDir, task.direction == .bidirectional || task.direction == .downloadOnly else { continue }
                    await emitLiveProgress(task, text: "正在下载 (\(index + 1)/\(totalCandidates))：\(remote.name)")
                    markSelfWrite(localURL)
                    let downloadedMeta = try await client.downloadFileStream(
                        remotePath: remote.path,
                        destinationURL: localURL,
                        verifyChecksum: settings.verifyChecksumWhenSupported
                    )
                    markSelfWrite(localURL)
                    try await recordSyncedState(siteID: task.siteID, remote: downloadedMeta, localURL: localURL)
                    downloaded += 1

                case let (local?, remote?, baseline?):
                    guard !remote.isDir else { continue }
                    let localChanged = isLocalModified(localInfo: local, baseline: baseline)
                    let remoteChanged = remote.contentVersionFingerprint != baseline.contentVersion

                    if localChanged && remoteChanged {
                        await emitLiveProgress(task, text: "处理并发冲突：\(local.url.lastPathComponent)")
                        let conflictURL = try ConflictResolver.preserveLocalConflictCopy(at: local.url)
                        markSelfWrite(conflictURL)
                        let conflictRemotePath = OpenListPath.joining(
                            OpenListPath.parent(of: fullRemotePath),
                            conflictURL.lastPathComponent
                        )
                        if task.direction != .downloadOnly {
                            _ = try? await client.uploadFileStream(
                                localFileURL: conflictURL,
                                remotePath: conflictRemotePath,
                                verifyChecksum: settings.verifyChecksumWhenSupported
                            )
                        }
                        markSelfWrite(local.url)
                        let downloadedMeta = try await client.downloadFileStream(
                            remotePath: remote.path,
                            destinationURL: local.url,
                            verifyChecksum: settings.verifyChecksumWhenSupported
                        )
                        markSelfWrite(local.url)
                        try await recordSyncedState(siteID: task.siteID, remote: downloadedMeta, localURL: local.url)
                        let conflictRec = SyncConflictRecord(
                            siteID: task.siteID,
                            originalPath: fullRemotePath,
                            conflictCopyPath: conflictURL.path,
                            reason: "本地与云端在同步间隔内同时被修改，已保留本地冲突副本"
                        )
                        try await database.saveConflict(conflictRec)
                        conflicts += 1
                    } else if localChanged && task.direction != .downloadOnly {
                        await emitLiveProgress(task, text: "上传更新：\(local.url.lastPathComponent)")
                        let confirmed = try await client.uploadFileStream(
                            localFileURL: local.url,
                            remotePath: fullRemotePath,
                            verifyChecksum: settings.verifyChecksumWhenSupported
                        )
                        try await recordSyncedState(siteID: task.siteID, remote: confirmed, localURL: local.url)
                        uploaded += 1
                    } else if remoteChanged && task.direction != .uploadOnly && task.direction != .autoBackup {
                        await emitLiveProgress(task, text: "下载更新：\(remote.name)")
                        markSelfWrite(local.url)
                        let downloadedMeta = try await client.downloadFileStream(
                            remotePath: remote.path,
                            destinationURL: local.url,
                            verifyChecksum: settings.verifyChecksumWhenSupported
                        )
                        markSelfWrite(local.url)
                        try await recordSyncedState(siteID: task.siteID, remote: downloadedMeta, localURL: local.url)
                        downloaded += 1
                    }

                case let (local?, remote?, nil):
                    // Both exist with no baseline (initial sync join)
                    guard !remote.isDir else { continue }
                    if local.size == remote.size {
                        if let rHash = remote.preferredHash {
                            let same = (try? ChecksumVerifier.verify(
                                fileURL: local.url,
                                algorithm: rHash.algorithm,
                                expectedHex: rHash.value
                            )) ?? false
                            if same {
                                try await recordSyncedState(siteID: task.siteID, remote: remote, localURL: local.url)
                                continue
                            }
                        } else {
                            try await recordSyncedState(siteID: task.siteID, remote: remote, localURL: local.url)
                            continue
                        }
                    }
                    // Differing contents without baseline -> preserve local conflict copy safely!
                    let conflictURL = try ConflictResolver.preserveLocalConflictCopy(at: local.url)
                    markSelfWrite(conflictURL)
                    markSelfWrite(local.url)
                    let downloadedMeta = try await client.downloadFileStream(
                        remotePath: remote.path,
                        destinationURL: local.url,
                        verifyChecksum: settings.verifyChecksumWhenSupported
                    )
                    markSelfWrite(local.url)
                    try await recordSyncedState(siteID: task.siteID, remote: downloadedMeta, localURL: local.url)
                    try await database.saveConflict(SyncConflictRecord(
                        siteID: task.siteID,
                        originalPath: fullRemotePath,
                        conflictCopyPath: conflictURL.path,
                        reason: "首次关联同步时本地与云端同名文件内容不一致，已保留本地冲突副本"
                    ))
                    conflicts += 1

                case let (local?, nil, baseline?):
                    if isLocalModified(localInfo: local, baseline: baseline) || task.direction == .autoBackup {
                        if task.direction != .downloadOnly {
                            try await ensureRemoteParentDirs(client: client, remotePath: fullRemotePath, root: task.remoteFolderPath)
                            let confirmed = try await client.uploadFileStream(
                                localFileURL: local.url,
                                remotePath: fullRemotePath,
                                verifyChecksum: settings.verifyChecksumWhenSupported
                            )
                            try await recordSyncedState(siteID: task.siteID, remote: confirmed, localURL: local.url)
                            uploaded += 1
                        }
                    } else if task.direction == .bidirectional || task.direction == .downloadOnly {
                        markSelfWrite(local.url)
                        let archive = container.rootURL.appendingPathComponent("Recovered/\(task.id)/\(UUID())")
                        try fm.createDirectory(at: archive, withIntermediateDirectories: true)
                        try fm.moveItem(at: local.url, to: archive.appendingPathComponent(local.url.lastPathComponent))
                        try await database.deleteItem(id: baseline.id)
                        deletedLocal += 1
                    }

                case let (nil, remote?, baseline?):
                    guard !remote.isDir else { continue }
                    if task.direction == .autoBackup { continue }
                    let remoteChanged = remote.contentVersionFingerprint != baseline.contentVersion
                    if remoteChanged {
                        if task.direction == .bidirectional || task.direction == .downloadOnly {
                            markSelfWrite(localURL)
                            let downloadedMeta = try await client.downloadFileStream(
                                remotePath: remote.path,
                                destinationURL: localURL,
                                verifyChecksum: settings.verifyChecksumWhenSupported
                            )
                            markSelfWrite(localURL)
                            try await recordSyncedState(siteID: task.siteID, remote: downloadedMeta, localURL: localURL)
                            downloaded += 1
                        }
                    } else if task.direction == .bidirectional || task.direction == .uploadOnly {
                        try await client.remove(
                            dir: OpenListPath.parent(of: remote.path),
                            names: [OpenListPath.basename(of: remote.path)]
                        )
                        try await database.deleteItem(id: baseline.id)
                        deletedRemote += 1
                    }

                case let (nil, nil, baseline?):
                    try await database.deleteItem(id: baseline.id)

                case (nil, nil, nil):
                    break
                }
            } catch let olErr as OpenListError where olErr.isAuthFailure {
                setStatus(.pausedAuthExpired)
                await persistTaskStatus(task, statusText: "同步中断：站点认证已失效", isRunning: false)
                return SyncCycleSummary(
                    uploadedCount: uploaded, downloadedCount: downloaded, deletedLocalCount: deletedLocal,
                    deletedRemoteCount: deletedRemote, conflictCount: conflicts, skippedErrorCount: errors + 1,
                    blockedByMassDeleteGuard: false, blockedByAuthExpiry: true, completedAt: Date()
                )
            } catch {
                errors += 1
                lastErrorSample = error.localizedDescription
                DiagnosticLogger.shared.error("SyncEngine", "Failed syncing \(rel): \(error.localizedDescription)")
                try? await database.appendAuditLog(
                    siteID: task.siteID,
                    category: "Sync",
                    action: "FileSyncError",
                    targetPath: fullRemotePath,
                    outcome: "error",
                    detail: error.localizedDescription
                )
            }
        }

        // Persist final task status & notify UI immediately!
        let timeStr = Date().formatted(date: .omitted, time: .shortened)
        let finalStatus: String
        if errors == 0 {
            if uploaded == 0 && downloaded == 0 && deletedLocal == 0 && deletedRemote == 0 && conflicts == 0 {
                finalStatus = "已是最新（共 \(localFiles.count) 个本地文件 · \(timeStr)）"
            } else {
                finalStatus = "已同步（↑\(uploaded) ↓\(downloaded) 删除\(deletedLocal + deletedRemote) 冲突\(conflicts) · \(timeStr)）"
            }
        } else {
            finalStatus = "部分失败（\(errors) 个错误：\(lastErrorSample ?? "请查看审计日志")）"
        }

        await persistTaskStatus(task, statusText: finalStatus, isRunning: false, syncedAt: Date())

        if uploaded > 0 || downloaded > 0 || deletedLocal > 0 || deletedRemote > 0 || conflicts > 0 {
            try? await database.appendAuditLog(
                siteID: task.siteID,
                category: "Sync",
                action: "CycleCompleted",
                targetPath: task.remoteFolderPath,
                outcome: errors == 0 ? "success" : "partial",
                detail: "任务「\(task.name)」\(finalStatus)"
            )
        }

        let remainingUnuploaded = (try? await database.fetchItemsWithUnuploadedChanges(siteID: task.siteID)) ?? []
        if errors > 0 || !remainingUnuploaded.isEmpty {
            setStatus(.error)
        } else {
            setStatus(.idle)
        }

        return SyncCycleSummary(
            uploadedCount: uploaded,
            downloadedCount: downloaded,
            deletedLocalCount: deletedLocal,
            deletedRemoteCount: deletedRemote,
            conflictCount: conflicts,
            skippedErrorCount: errors,
            blockedByMassDeleteGuard: false,
            blockedByAuthExpiry: false,
            completedAt: Date()
        )
    }

    // MARK: - Helpers

    private func persistTaskStatus(_ task: FolderSyncTask, statusText: String, isRunning: Bool, syncedAt: Date? = nil) async {
        var updated = task
        updated.lastStatus = statusText
        if let syncedAt {
            updated.lastSyncAt = syncedAt
        }
        try? await database.saveFolderSyncTask(updated)
        onTaskUpdated?(updated, isRunning)
    }

    private func emitLiveProgress(_ task: FolderSyncTask, text: String) async {
        var transient = task
        transient.lastStatus = text
        onTaskUpdated?(transient, true)
    }

    private func markSelfWrite(_ url: URL) {
        recentlyWrittenLocalPaths[url.standardizedFileURL.path] = Date()
    }

    private func pruneExpiredSelfWrites() {
        let now = Date()
        recentlyWrittenLocalPaths = recentlyWrittenLocalPaths.filter { now.timeIntervalSince($0.value) < 5.0 }
    }

    private struct LocalFileEntry {
        let url: URL
        let size: Int64
        let modified: Date
    }

    private func collectLocalTree(
        localRoot: URL,
        selectiveSubpaths: [String],
        ignorePatterns: [String]
    ) throws -> [String: LocalFileEntry] {
        var result: [String: LocalFileEntry] = [:]
        let fm = FileManager.default
        let failures = NSLockingScanFlag()
        guard let enumerator = fm.enumerator(
            at: localRoot,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey],
            options: [], errorHandler: { _, _ in failures.mark(); return false }
        ) else {
            throw CocoaError(.fileReadUnknown)
        }
        let rootPath = localRoot.standardizedFileURL.path
        for case let fileURL as URL in enumerator {
            let vals = try fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey])
            guard vals.isRegularFile == true else { continue }
            let full = fileURL.standardizedFileURL.path
            guard full.hasPrefix(rootPath) else { continue }
            var rel = String(full.dropFirst(rootPath.count))
            if rel.hasPrefix("/") { rel.removeFirst() }
            if rel.isEmpty { continue }
            if IgnoreRuleMatcher.shouldIgnore(path: rel, patterns: ignorePatterns) { continue }
            if !matchesSelectiveSubpaths(rel, selectiveSubpaths: selectiveSubpaths) { continue }
            result[rel] = LocalFileEntry(
                url: fileURL,
                size: Int64(vals.fileSize ?? 0),
                modified: vals.contentModificationDate ?? Date()
            )
        }
        if failures.failed { throw CocoaError(.fileReadUnknown) }
        return result
    }

    private final class NSLockingScanFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        var failed: Bool { lock.withLock { value } }
        func mark() { lock.withLock { value = true } }
    }

    private func collectRemoteTree(
        client: OpenListClient,
        remoteRoot: String,
        selectiveSubpaths: [String],
        ignorePatterns: [String],
        refresh: Bool
    ) async throws -> [String: RemoteFileItem] {
        var result: [String: RemoteFileItem] = [:]
        var queue: [String] = [OpenListPath.normalize(remoteRoot)]

        while !queue.isEmpty {
            let dir = queue.removeFirst()
            let listing = try await client.listAllEntries(path: dir, refresh: refresh)
            guard listing.items.count == listing.total,
                  Set(listing.items.map { $0.name.lowercased() }).count == listing.items.count else {
                throw OpenListError.decodingError("远程目录分页缺失或文件名冲突，已中止同步")
            }
            for item in listing.items {
                guard let rel = relativePath(of: item.path, under: remoteRoot) else { continue }
                if IgnoreRuleMatcher.shouldIgnore(path: rel, patterns: ignorePatterns) { continue }
                if item.isDir {
                    queue.append(item.path)
                } else {
                    if !matchesSelectiveSubpaths(rel, selectiveSubpaths: selectiveSubpaths) { continue }
                    result[rel] = item
                }
            }
        }
        return result
    }

    /// Ensures the remote root folder chain itself exists (e.g. `/local/Backup/Documents`).
    private func ensureRemoteDirectoryChain(client: OpenListClient, remoteDir: String) async throws {
        let norm = OpenListPath.normalize(remoteDir)
        guard norm != "/" else { return }
        let parts = norm.split(separator: "/").map(String.init)
        var current = ""
        for part in parts {
            current += "/\(part)"
            if (try? await client.getItem(path: current)) != nil {
                continue
            }
            do {
                try await client.mkdir(path: current)
            } catch OpenListError.alreadyExists {
                continue
            } catch {
                if (try? await client.getItem(path: current)) != nil {
                    continue
                }
                throw error
            }
        }
    }

    private func ensureRemoteParentDirs(client: OpenListClient, remotePath: String, root: String) async throws {
        let parent = OpenListPath.parent(of: remotePath)
        let normRoot = OpenListPath.normalize(root)
        guard parent != normRoot && parent.hasPrefix(normRoot) else { return }
        let suffix = String(parent.dropFirst(normRoot.count)).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        var current = normRoot
        for part in suffix.split(separator: "/") {
            current = OpenListPath.joining(current, String(part))
            do {
                try await client.mkdir(path: current)
            } catch OpenListError.alreadyExists {
                continue
            } catch {
                if (try? await client.getItem(path: current)) != nil {
                    continue
                }
                throw error
            }
        }
    }

    private func recordSyncedState(siteID: UUID, remote: RemoteFileItem, localURL: URL) async throws {
        let attrs = try? FileManager.default.attributesOfItem(atPath: localURL.path)
        let localMod = (attrs?[.modificationDate] as? Date) ?? Date()
        let existing = try await database.fetchItem(siteID: siteID, remotePath: remote.path)
        let gen = try await database.nextGeneration(for: siteID)
        let record = IndexedFileRecord(
            id: existing?.id ?? UUID().uuidString,
            siteID: siteID,
            remotePath: remote.path,
            parentID: existing?.parentID ?? "folder_sync",
            name: remote.name,
            isDir: remote.isDir,
            size: remote.size,
            remoteModified: remote.modified,
            localModified: localMod,
            contentVersion: remote.contentVersionFingerprint,
            metadataVersion: "\(gen)",
            hashAlgorithm: remote.preferredHash?.algorithm,
            hashValue: remote.preferredHash?.value,
            provider: remote.provider,
            canWrite: remote.canWrite,
            syncState: .synced,
            isPinnedOffline: true,
            localCachePath: localURL.path,
            lastSyncedAt: Date(),
            lastError: nil,
            generation: gen
        )
        try await database.upsertItem(record)
    }

    private func isLocalModified(localInfo: LocalFileEntry, baseline: IndexedFileRecord) -> Bool {
        if localInfo.size != baseline.size { return true }
        guard let baseMod = baseline.localModified else { return true }
        return abs(localInfo.modified.timeIntervalSince(baseMod)) > 1.5
    }

    private func relativePath(of fullPath: String, under root: String) -> String? {
        let normFull = OpenListPath.normalize(fullPath)
        let normRoot = OpenListPath.normalize(root)
        if normRoot == "/" {
            let trimmed = String(normFull.dropFirst())
            return trimmed.isEmpty ? nil : trimmed
        }
        guard normFull.hasPrefix(normRoot + "/") else { return nil }
        return String(normFull.dropFirst(normRoot.count + 1))
    }

    private func matchesSelectiveSubpaths(_ relPath: String, selectiveSubpaths: [String]) -> Bool {
        if selectiveSubpaths.isEmpty { return true }
        for allowed in selectiveSubpaths {
            let clean = allowed.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            if clean.isEmpty { return true }
            if relPath == clean || relPath.hasPrefix(clean + "/") {
                return true
            }
        }
        return false
    }

    private func setStatus(_ newStatus: SyncEngineStatus) {
        status = newStatus
        onStatusChanged?(newStatus)
    }
}
