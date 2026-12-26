import AppKit
import Foundation
import Observation
import OpenListCore
import OpenListSDK
import OpenListService
import OpenListSyncEngine
import OpenListUpdate
import SwiftUI

public enum SidebarSection: Hashable, Identifiable {
    case files
    case photos
    case cinema
    case music
    case books
    case favorites
    case recents
    case transfers
    case syncAndConflicts
    case devices
    case nativeAdmin
    case localService

    public var id: Self { self }
}

/// Central @MainActor coordinator wiring all OpenList Drive engines, local OpenList service,
/// multi-server OpenList + standalone WebDAV clients, native Finder WebDAV mount, and macOS UI.
/// 100% free of Apple Developer-signing-only dependencies (no FileProvider.appex / no App Groups).
@MainActor
@Observable
public final class AppCoordinator {
    public let container: SharedContainer
    public let configStore: ConfigurationStore
    public let credentialStore: CredentialStoreProtocol
    public let database: MetadataDatabase?
    public let processManager: OpenListProcessManager
    public let kernelUpdateManager: KernelUpdateManager
    public let appUpdateManager: AppUpdateManager
    public let syncEngine: SyncEngine?
    public let transferEngine: TransferEngine?
    public let photoLibrary: PhotoLibraryService

    // Published UI state
    public var settings: AppSettings = AppSettings()
    public var sites: [SiteProfile] = []
    public var selectedSiteID: UUID?
    public var selectedSection: SidebarSection = .files

    // Local OpenList service state
    public var localServiceState: LocalServiceState = .stopped
    public var localServiceLogs: [String] = []
    public var installedKernelVersion: String = "检测中..."
    public var databaseBackups: [DatabaseBackupInfo] = []

    // File browser state + Navigation History + Search
    public var currentPath: String = "/"
    public var backStack: [String] = []
    public var forwardStack: [String] = []
    public var directoryItems: [RemoteFileItem] = []
    public var currentProvider: String = ""
    public var currentDirectoryCanWrite: Bool = false
    public var storagesBySite: [UUID: [StorageMountInfo]] = [:]
    public var userInfoBySite: [UUID: UserAccountInfo] = [:]
    public var favorites: Set<String> = []
    public var recentItems: [(path: String, name: String, isDir: Bool, accessedAt: Date)] = []
    public var isLoadingDirectory: Bool = false
    public var isRefreshingDirectoryInBackground: Bool = false
    public var directoryLoadProgressText: String? = nil
    public var searchQuery: String = ""
    public var searchScopeGlobal: Bool = false
    public var isSearching: Bool = false
    public var selectedItemPaths: Set<String> = []
    public var inspectedItem: RemoteFileItem?
    public var directoryScrollOffsetsY: [String: CGFloat] = [:]
    public var directoryLastOpenedChild: [String: String] = [:]

    // Local Directory Index state (instant subfolder switching & offline search)
    public var localIndexDirectoryCount: Int = 0
    public var localIndexItemCount: Int = 0
    public var isBuildingLocalIndex: Bool = false
    public var localIndexProgressText: String = ""

    // Sync & Transfer state
    public var syncStatus: SyncEngineStatus = .idle
    public var folderSyncTasks: [FolderSyncTask] = []
    public var runningSyncTaskIDs: Set<UUID> = []
    public var conflicts: [SyncConflictRecord] = []
    public var transfers: [TransferTaskRecord] = []
    public var uploadSpeedBps: Double = 0
    public var downloadSpeedBps: Double = 0
    public var cacheUsageBytes: Int64 = 0
    public var storageBreakdown: LocalStorageBreakdown = .zero

    // Native Finder WebDAV & Auto-Tuned rclone Mounts (Zero Developer-Signing Required!)
    public let rcloneMountManager = RcloneMountManager()
    public var activeRcloneMounts: [ActiveRcloneMacMount] = []
    public var isRcloneAvailable: Bool = RcloneMountManager.locateRcloneBinary() != nil
    public var rcloneVersion: String? = RcloneMountManager.detectVersion()
    public var isFUSETAvailable: Bool = RcloneMountManager.isFUSETAvailable()
    public var mountedWebDAVVolumes: [MountedWebDAVVolume] = []
    public var lanIPAddress: String? = WebDAVMountManager.localLANIPAddress()

    // Diagnostics & Updates
    public var auditLogs: [AuditLogEntry] = []
    public var availableAppUpdate: AppReleaseInfo?
    public var availableKernelUpdate: KernelReleaseInfo?
    public var bannerError: String?
    public var bannerInfo: String?
    public var showOnboarding: Bool = false

    // Runtime clients (OpenList + standalone WebDAV)
    private var clients: [UUID: OpenListClient] = [:]
    private var webdavClients: [UUID: WebDAVClient] = [:]
    private var memoryDirectoryCache: [String: (listing: DirectoryListing, fetchedAt: Date)] = [:]
    private var directoryLoadTask: Task<Void, Never>?
    private var localIndexTask: Task<Void, Never>?
    private var syncTimerTask: Task<Void, Never>?

    public init(container: SharedContainer = SharedContainer()) {
        self.container = container
        self.configStore = ConfigurationStore(container: container)
        self.credentialStore = KeychainStore(container: container)
        self.database = try? MetadataDatabase(databaseURL: container.databaseURL)
        self.processManager = OpenListProcessManager(container: container)
        self.kernelUpdateManager = KernelUpdateManager(container: container, processManager: processManager)
        self.appUpdateManager = AppUpdateManager()
        self.photoLibrary = PhotoLibraryService(database: self.database, thumbsDir: container.photoThumbsDirectoryURL)

        if let db = self.database {
            self.syncEngine = SyncEngine(database: db, container: container)
            self.transferEngine = TransferEngine(database: db, container: container)
        } else {
            self.syncEngine = nil
            self.transferEngine = nil
        }
    }

    public var selectedSite: SiteProfile? {
        sites.first { $0.id == selectedSiteID } ?? sites.first
    }

    public func activeOpenListClient(for siteID: UUID) -> OpenListClient? {
        clients[siteID]
    }

    public var currentPathIsReadOnlyProtected: Bool {
        selectedSite?.isPathProtectedReadOnly(currentPath) ?? false
    }

    public var canModifyCurrentDirectory: Bool {
        currentDirectoryCanWrite && !currentPathIsReadOnlyProtected
    }

    public var activeTransferCount: Int {
        transfers.filter { $0.state == .running || $0.state == .queued || $0.state == .verifying }.count
    }

    public var unresolvedConflictCount: Int {
        conflicts.filter { !$0.resolved }.count
    }

    public var aggregatedCloudCapacity: (used: Int64, total: Int64, reportedCount: Int) {
        var used: Int64 = 0
        var total: Int64 = 0
        var count = 0
        for mounts in storagesBySite.values {
            for mount in mounts {
                if let t = mount.totalSpaceBytes, t > 0 {
                    total += t
                    used += mount.usedSpaceBytes ?? 0
                    count += 1
                }
            }
        }
        return (used, total, count)
    }

    // MARK: - Bootstrap

    public func bootstrap() async {
        settings = await configStore.loadSettings()
        sites = await configStore.loadSites()
        installedKernelVersion = await processManager.installedKernelVersion()
        databaseBackups = processManager.configManager.listBackups()
        mountedWebDAVVolumes = WebDAVMountManager.listMountedWebDAVVolumes()
        lanIPAddress = WebDAVMountManager.localLANIPAddress()
        Task.detached { [root = container.rootURL] in
            _ = await GlassEngineClient.shared.ensureStarted(dataDirectory: root)
        }

        await processManager.setCallbacks(
            onStateChange: { [weak self] newState in
                Task { @MainActor in self?.localServiceState = newState }
            },
            onLogLine: { [weak self] line in
                Task { @MainActor in
                    guard let self else { return }
                    self.localServiceLogs.append(line)
                    if self.localServiceLogs.count > 1000 {
                        self.localServiceLogs.removeFirst(self.localServiceLogs.count - 1000)
                    }
                }
            }
        )

        if let transferEngine {
            await transferEngine.setUpdateCallback { [weak self] updated in
                Task { @MainActor in
                    guard let self else { return }
                    self.transfers = updated
                    let speeds = await transferEngine.currentTransferSpeeds()
                    self.uploadSpeedBps = speeds.uploadBytesPerSec
                    self.downloadSpeedBps = speeds.downloadBytesPerSec
                }
            }
            await transferEngine.setCompletionCallback { [weak self] finished in
                Task { @MainActor in
                    guard let self else { return }
                    if self.settings.notifyOnTransferComplete && finished.totalBytes >= 1024 * 1024 {
                        SystemNotificationManager.notify(
                            title: "OpenList Drive 传输完成",
                            body: "\(finished.kind.displayName)已完成：\(finished.fileName)"
                        )
                    }
                }
            }
            await transferEngine.configure(
                maxConcurrent: max(settings.maxConcurrentUploads, settings.maxConcurrentDownloads),
                uploadSpeedLimitKBps: settings.uploadSpeedLimitKBps,
                downloadSpeedLimitKBps: settings.downloadSpeedLimitKBps,
                verifyChecksums: settings.verifyChecksumWhenSupported
            )
            try? await transferEngine.restorePersistedTasks()
        }

        if let syncEngine {
            await syncEngine.updateSettings(settings)
            await syncEngine.setStatusCallback { [weak self] newStatus in
                Task { @MainActor in
                    guard let self else { return }
                    let prev = self.syncStatus
                    self.syncStatus = newStatus
                    if newStatus != prev {
                        if newStatus == .pausedAuthExpired && self.settings.notifyOnAuthExpired {
                            SystemNotificationManager.notify(title: "OpenList Drive", body: "站点认证已过期，同步已自动暂停")
                        } else if newStatus == .pausedMassDeleteGuard && self.settings.notifyOnSyncError {
                            SystemNotificationManager.notify(title: "OpenList Drive 安全保护", body: "检测到异常批量删除，同步已暂停等待确认")
                        } else if newStatus == .error && self.settings.notifyOnSyncError {
                            SystemNotificationManager.notify(title: "OpenList Drive", body: "同步过程中发生错误，请打开客户端查看详情")
                        }
                    }
                }
            }
            await syncEngine.setTaskUpdatedCallback { [weak self] updatedTask, isRunning in
                Task { @MainActor in
                    guard let self else { return }
                    if isRunning {
                        self.runningSyncTaskIDs.insert(updatedTask.id)
                    } else {
                        self.runningSyncTaskIDs.remove(updatedTask.id)
                    }
                    if let idx = self.folderSyncTasks.firstIndex(where: { $0.id == updatedTask.id }) {
                        self.folderSyncTasks[idx] = updatedTask
                    }
                }
            }
        }

        if sites.isEmpty {
            let local = SiteProfile.defaultLocal(port: settings.localOpenListPort)
            sites = [local]
            try? await configStore.saveSites(sites)
            if !settings.hasCompletedOnboarding {
                showOnboarding = true
            }
        }
        selectedSiteID = sites.first?.id

        if (settings.operationMode == .localServer || settings.operationMode == .hybrid) && settings.localOpenListAutoStart {
            await startLocalOpenList()
        }

        for site in sites where site.enabled {
            await connectSite(site)
        }

        await refreshLocalMetadataSnapshots()
        await syncEngine?.startAllWatchers()
        startPeriodicSyncLoop()

        if !folderSyncTasks.filter(\.enabled).isEmpty {
            Task { [weak self] in
                await self?.triggerManualSyncAll(showEmptyHint: false)
            }
        }

        if let site = selectedSite {
            await refreshSiteFavoritesAndRecents(siteID: site.id)
            await refreshLocalIndexStats(siteID: site.id)
            await loadDirectory(path: site.rootPath, recordHistory: false, refresh: false)
        }
    }

    // MARK: - Local OpenList Service Control

    public func startLocalOpenList(initialPassword: String? = nil) async {
        do {
            var effectivePassword = initialPassword
            if let localSite = sites.first(where: { $0.isLocal }) {
                let stored = try? credentialStore.load(for: localSite.id)
                if effectivePassword == nil || effectivePassword?.isEmpty == true {
                    if let existingPwd = stored?.password, !existingPwd.isEmpty {
                        effectivePassword = existingPwd
                    } else {
                        let generated = "OpenList-\(UUID().uuidString.prefix(8))"
                        effectivePassword = generated
                        try? credentialStore.save(SiteCredentials(password: generated, token: nil), for: localSite.id)
                    }
                } else if let pwd = effectivePassword {
                    try? credentialStore.save(SiteCredentials(password: pwd, token: nil), for: localSite.id)
                }
            }

            try await processManager.start(
                port: settings.localOpenListPort,
                allowLAN: settings.localOpenListAllowLAN || settings.enableLANWebDAVSharing,
                initialAdminPassword: effectivePassword
            )
            installedKernelVersion = await processManager.installedKernelVersion()
            if let localSite = sites.first(where: { $0.isLocal }) {
                await connectSite(localSite)
                // If OpenList cached a first-boot random password in memory before `admin set` completed,
                // restart once cleanly so the configured password takes effect immediately.
                if let updatedLocal = sites.first(where: { $0.id == localSite.id }),
                   updatedLocal.authState.blocksSync,
                   let pwd = effectivePassword, !pwd.isEmpty {
                    try? await processManager.setAdminPassword(pwd)
                    try? await processManager.restart(
                        port: settings.localOpenListPort,
                        allowLAN: settings.localOpenListAllowLAN || settings.enableLANWebDAVSharing
                    )
                    await connectSite(updatedLocal)
                }
                if settings.autoMountLocalWebDAV {
                    await mountSiteInFinderWebDAV(localSite)
                }
            }
            let bindHost = (settings.localOpenListAllowLAN || settings.enableLANWebDAVSharing) ? "0.0.0.0" : "127.0.0.1"
            bannerInfo = "本地 OpenList 服务已启动（监听 \(bindHost):\(settings.localOpenListPort)）"
        } catch {
            bannerError = "启动本地 OpenList 失败: \(error.localizedDescription)"
        }
    }

    public func currentLocalAdminPassword() -> String? {
        guard let localSite = sites.first(where: { $0.isLocal }) else { return nil }
        let pwd = try? credentialStore.load(for: localSite.id)?.password
        return (pwd?.isEmpty == false) ? pwd : nil
    }

    public func resetLocalAdminPassword(_ newPassword: String) async {
        let trimmed = newPassword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        do {
            try await processManager.setAdminPassword(trimmed)
            if let localSite = sites.first(where: { $0.isLocal }) {
                try? credentialStore.save(SiteCredentials(password: trimmed, token: nil), for: localSite.id)
                await connectSite(localSite)
            }
            bannerInfo = "已重置本地 OpenList 管理员 (admin) 密码并自动重新登录"
        } catch {
            bannerError = "重置本地管理员密码失败: \(error.localizedDescription)"
        }
    }

    public func stopLocalOpenList() async {
        await processManager.stop()
        bannerInfo = "本地 OpenList 服务已停止"
    }

    public func restartLocalOpenList() async {
        do {
            try await processManager.restart(
                port: settings.localOpenListPort,
                allowLAN: settings.localOpenListAllowLAN || settings.enableLANWebDAVSharing
            )
            bannerInfo = "本地 OpenList 服务已重启"
        } catch {
            bannerError = "重启本地 OpenList 失败: \(error.localizedDescription)"
        }
    }

    public func createLocalDatabaseBackup(reason: String = "manual") {
        do {
            let info = try processManager.configManager.createBackup(reason: reason)
            databaseBackups = processManager.configManager.listBackups()
            bannerInfo = "数据库备份已创建: \(info.folderURL.lastPathComponent)"
        } catch {
            bannerError = "创建数据库备份失败: \(error.localizedDescription)"
        }
    }

    public func restoreLocalDatabaseBackup(_ backup: DatabaseBackupInfo) async {
        let wasRunning = localServiceState == .running
        if wasRunning { await processManager.stop() }
        do {
            try processManager.configManager.restoreBackup(backup)
            if wasRunning {
                try await processManager.start(
                    port: settings.localOpenListPort,
                    allowLAN: settings.localOpenListAllowLAN || settings.enableLANWebDAVSharing
                )
            }
            bannerInfo = "已一键恢复备份: \(backup.folderURL.lastPathComponent)"
        } catch {
            bannerError = "恢复备份失败: \(error.localizedDescription)"
        }
    }

    // MARK: - Site & Account Management (Local OpenList + Remote OpenList + Standalone WebDAV)

    public func addOrUpdateSite(_ site: SiteProfile, password: String?, token: String? = nil) async {
        if let idx = sites.firstIndex(where: { $0.id == site.id }) {
            sites[idx] = site
        } else {
            sites.append(site)
        }
        try? await configStore.saveSites(sites)

        if let password, !password.isEmpty || (token != nil && !(token!.isEmpty)) {
            let existing = try? credentialStore.load(for: site.id)
            let creds = SiteCredentials(
                password: password.isEmpty ? (existing?.password ?? "") : password,
                token: token ?? existing?.token,
                tokenUpdatedAt: token != nil ? Date() : existing?.tokenUpdatedAt
            )
            try? credentialStore.save(creds, for: site.id)
        }

        if selectedSiteID == nil { selectedSiteID = site.id }
        await connectSite(site)
    }

    public func removeSite(_ site: SiteProfile) async {
        sites.removeAll { $0.id == site.id }
        try? await configStore.saveSites(sites)
        try? credentialStore.delete(for: site.id)
        clients.removeValue(forKey: site.id)
        webdavClients.removeValue(forKey: site.id)
        if selectedSiteID == site.id {
            selectedSiteID = sites.first?.id
        }
    }

    public func toggleReadOnlyStorage(siteID: UUID, mountPath: String) async {
        guard let idx = sites.firstIndex(where: { $0.id == siteID }) else { return }
        let norm = OpenListPath.normalize(mountPath)
        if sites[idx].readOnlyStoragePaths.contains(norm) {
            sites[idx].readOnlyStoragePaths.removeAll { $0 == norm }
            bannerInfo = "已解除「\(norm)」的只读保护"
        } else {
            sites[idx].readOnlyStoragePaths.append(norm)
            bannerInfo = "已为「\(norm)」开启逐存储只读保护（阻止写入、重命名与删除）"
        }
        try? await configStore.saveSites(sites)
    }

    public func connectSite(_ site: SiteProfile) async {
        guard let baseURL = site.baseURL else {
            updateSiteAuthState(site.id, state: .unreachable)
            return
        }
        let creds = try? credentialStore.load(for: site.id)

        // Standalone WebDAV server connection
        if site.isWebDAV {
            let dav = WebDAVClient(
                baseURL: baseURL,
                username: site.username,
                password: creds?.password ?? "",
                timeoutSeconds: settings.requestTimeoutSeconds
            )
            webdavClients[site.id] = dav
            await transferEngine?.registerWebDAVClient(dav, for: site.id)
            if await dav.ping() {
                updateSiteAuthState(site.id, state: .authenticated, connectedAt: Date())
            } else {
                updateSiteAuthState(site.id, state: .unreachable)
            }
            return
        }

        // OpenList server connection (Local or Remote)
        let client = OpenListClient(
            baseURL: baseURL,
            token: creds?.token,
            proxyMode: settings.proxyMode,
            proxyHost: settings.proxyHost,
            proxyPort: settings.proxyPort,
            timeoutSeconds: settings.requestTimeoutSeconds
        )
        clients[site.id] = client
        await syncEngine?.registerClient(client, for: site.id)
        await transferEngine?.registerClient(client, for: site.id)

        guard await client.ping() else {
            updateSiteAuthState(site.id, state: .unreachable)
            return
        }

        do {
            if let token = creds?.token, !token.isEmpty {
                await client.setToken(token)
            } else if let pwd = creds?.password, !pwd.isEmpty {
                let newToken = try await client.login(username: site.username, password: pwd)
                try? credentialStore.save(SiteCredentials(password: pwd, token: newToken, tokenUpdatedAt: Date()), for: site.id)
            }

            let user = try await client.me()
            userInfoBySite[site.id] = user
            updateSiteAuthState(site.id, state: .authenticated, connectedAt: Date())

            if user.isAdmin, let storages = try? await client.listStorages() {
                storagesBySite[site.id] = storages
            }
        } catch let olErr as OpenListError where olErr.isAuthFailure {
            if let pwd = creds?.password, !pwd.isEmpty {
                do {
                    let newToken = try await client.login(username: site.username, password: pwd)
                    try? credentialStore.save(SiteCredentials(password: pwd, token: newToken, tokenUpdatedAt: Date()), for: site.id)
                    let user = try await client.me()
                    userInfoBySite[site.id] = user
                    updateSiteAuthState(site.id, state: .authenticated, connectedAt: Date())
                    if user.isAdmin, let storages = try? await client.listStorages() {
                        storagesBySite[site.id] = storages
                    }
                    return
                } catch {
                    updateSiteAuthState(site.id, state: .expired)
                    if settings.autoPauseOnAuthFailure {
                        await syncEngine?.pause()
                        syncStatus = .pausedAuthExpired
                    }
                    return
                }
            }
            updateSiteAuthState(site.id, state: .expired)
            if settings.autoPauseOnAuthFailure {
                await syncEngine?.pause()
                syncStatus = .pausedAuthExpired
            }
        } catch {
            updateSiteAuthState(site.id, state: .unreachable)
        }
    }

    private func updateSiteAuthState(_ siteID: UUID, state: SiteAuthState, connectedAt: Date? = nil) {
        if let idx = sites.firstIndex(where: { $0.id == siteID }) {
            sites[idx].authState = state
            if let connectedAt { sites[idx].lastConnectedAt = connectedAt }
            Task { try? await configStore.saveSites(sites) }
        }
        // Automatically recover SyncEngine whenever no enabled site is blocked by auth failure!
        let hasAnyAuthBlockedSite = sites.contains { $0.enabled && $0.authState.blocksSync }
        if !hasAnyAuthBlockedSite && syncStatus == .pausedAuthExpired {
            syncStatus = .idle
            if let engine = syncEngine {
                Task { await engine.resume() }
            }
        }
    }

    public func reconnectAllSitesAndResumeSync() async {
        for site in sites where site.enabled {
            await connectSite(site)
        }
        let hasBlocked = sites.contains { $0.enabled && $0.authState.blocksSync }
        if !hasBlocked {
            await syncEngine?.resume()
            syncStatus = .idle
            bannerInfo = "站点已重新认证，同步引擎已恢复"
        }
    }

    public func client(for siteID: UUID) -> OpenListClient? { clients[siteID] }
    public func webdavClient(for siteID: UUID) -> WebDAVClient? { webdavClients[siteID] }

    // MARK: - File Browser + Instant Local Directory Index + Hybrid Search

    public func selectSite(_ site: SiteProfile) async {
        directoryLoadTask?.cancel()
        stopLocalDirectoryIndexing()
        selectedSiteID = site.id
        backStack.removeAll()
        forwardStack.removeAll()
        currentPath = site.rootPath
        selectedItemPaths.removeAll()
        inspectedItem = nil
        MediaCoverCache.shared.reset()
        await refreshSiteFavoritesAndRecents(siteID: site.id)
        await refreshLocalIndexStats(siteID: site.id)
        await loadDirectory(path: site.rootPath, recordHistory: false, refresh: false)
    }

    private func directoryCacheKey(siteID: UUID, path: String) -> String {
        "\(siteID.uuidString)::\(OpenListPath.normalize(path))"
    }

    public func invalidateDirectoryCache(siteID: UUID, path: String? = nil) {
        if let path {
            memoryDirectoryCache.removeValue(forKey: directoryCacheKey(siteID: siteID, path: path))
        } else {
            let prefix = "\(siteID.uuidString)::"
            memoryDirectoryCache = memoryDirectoryCache.filter { !$0.key.hasPrefix(prefix) }
        }
    }

    public func loadDirectory(path: String, recordHistory: Bool = true, refresh: Bool = false) async {
        guard let site = selectedSite else {
            directoryItems = []
            return
        }
        let normPath = OpenListPath.normalize(path)
        if recordHistory && normPath != currentPath {
            backStack.append(currentPath)
            forwardStack.removeAll()
        }

        // Cancel any previous in-flight folder request & thumbnail jobs immediately!
        directoryLoadTask?.cancel()
        MediaCoverCache.shared.cancelPendingForNavigation()

        currentPath = normPath
        selectedItemPaths.removeAll()
        inspectedItem = nil
        if refresh {
            MediaCoverCache.shared.reset()
            invalidateDirectoryCache(siteID: site.id, path: normPath)
        }

        let cacheKey = directoryCacheKey(siteID: site.id, path: normPath)
        let ttl = max(15.0, settings.localIndexTTLSeconds)
        var renderedFromCache = false
        var needsRemoteRefresh = true

        // 1. Sub-millisecond RAM cache hit
        if !refresh, let mem = memoryDirectoryCache[cacheKey] {
            directoryItems = mem.listing.items
            currentProvider = mem.listing.provider
            currentDirectoryCanWrite = mem.listing.canWrite
            renderedFromCache = true
            needsRemoteRefresh = Date().timeIntervalSince(mem.fetchedAt) >= ttl
        } else if !refresh, settings.enableLocalDirectoryIndex, let database,
                  let disk = try? await database.fetchCachedDirectoryListing(siteID: site.id, dirPath: normPath) {
            // 2. <2ms SQLite local directory index hit (survives app restarts!)
            memoryDirectoryCache[cacheKey] = (disk.listing, disk.indexedAt)
            directoryItems = disk.listing.items
            currentProvider = disk.listing.provider
            currentDirectoryCanWrite = disk.listing.canWrite
            renderedFromCache = true
            needsRemoteRefresh = Date().timeIntervalSince(disk.indexedAt) >= ttl
        }

        if renderedFromCache && !needsRemoteRefresh {
            isLoadingDirectory = false
            isRefreshingDirectoryInBackground = false
            directoryLoadProgressText = nil
            return
        }

        if renderedFromCache {
            isLoadingDirectory = false
            isRefreshingDirectoryInBackground = true
            directoryLoadProgressText = nil
        } else {
            directoryItems = []
            isLoadingDirectory = true
            isRefreshingDirectoryInBackground = false
            directoryLoadProgressText = "正在读取云端目录（大型云盘首次读取可能需稍候）…"
        }

        let targetSiteID = site.id
        let isWebDAV = site.isWebDAV
        let davClient = webdavClients[targetSiteID]
        let openListClient = clients[targetSiteID]
        let enableIndex = settings.enableLocalDirectoryIndex

        let task = Task { [weak self] in
            defer {
                Task { @MainActor [weak self] in
                    guard let self, self.selectedSiteID == targetSiteID, self.currentPath == normPath else { return }
                    self.isLoadingDirectory = false
                    self.isRefreshingDirectoryInBackground = false
                    self.directoryLoadProgressText = nil
                }
            }
            do {
                let listing: DirectoryListing
                if isWebDAV, let dav = davClient {
                    listing = try await dav.listDirectory(path: normPath)
                } else if let client = openListClient {
                    listing = try await client.listAllEntriesProgressive(
                        path: normPath,
                        perPage: 250,
                        refresh: refresh
                    ) { [weak self] partial, _ in
                        Task { @MainActor [weak self] in
                            guard let self, self.selectedSiteID == targetSiteID, self.currentPath == normPath else { return }
                            self.directoryItems = partial.items
                            self.currentProvider = partial.provider
                            self.currentDirectoryCanWrite = partial.canWrite
                            self.isLoadingDirectory = false
                            if partial.items.count < partial.total {
                                self.isRefreshingDirectoryInBackground = true
                                self.directoryLoadProgressText = "已加载 \(partial.items.count) / \(partial.total) 项…"
                            } else {
                                self.directoryLoadProgressText = nil
                            }
                        }
                    }
                } else {
                    return
                }
                guard !Task.isCancelled else { return }

                if enableIndex, let db = self?.database {
                    try? await db.saveDirectoryListing(siteID: targetSiteID, dirPath: normPath, listing: listing)
                }

                await MainActor.run {
                    guard let self, !Task.isCancelled else { return }
                    self.memoryDirectoryCache[cacheKey] = (listing, Date())
                    if self.selectedSiteID == targetSiteID && self.currentPath == normPath {
                        self.directoryItems = listing.items
                        self.currentProvider = listing.provider
                        self.currentDirectoryCanWrite = listing.canWrite
                        self.directoryLoadProgressText = nil
                    }
                }
                await self?.refreshLocalIndexStats(siteID: targetSiteID)
            } catch is CancellationError {
                return
            } catch OpenListError.cancelled {
                return
            } catch let olErr as OpenListError where olErr.isAuthFailure {
                await MainActor.run {
                    guard let self, self.selectedSiteID == targetSiteID else { return }
                    self.updateSiteAuthState(targetSiteID, state: .expired)
                    self.bannerError = "站点「\(site.name)」认证已失效，请检查密码或重新连接"
                }
            } catch {
                await MainActor.run {
                    guard let self, self.selectedSiteID == targetSiteID, self.currentPath == normPath else { return }
                    if !renderedFromCache && self.directoryItems.isEmpty {
                        self.bannerError = "加载目录失败: \(error.localizedDescription)"
                    }
                }
            }
        }
        directoryLoadTask = task
        if !renderedFromCache {
            await task.value
        }
    }

    /// Background polite BFS indexer that caches subfolder metadata into SQLite WAL
    /// so subsequent subfolder clicks open in <2ms and offline/instant search works everywhere.
    public func startLocalDirectoryIndexing(fromPath: String? = nil) {
        guard let site = selectedSite, !site.isWebDAV,
              let client = clients[site.id], let database else {
            bannerError = "请先连接到一个 OpenList 站点再建立本地索引"
            return
        }
        stopLocalDirectoryIndexing()

        let startRoot = OpenListPath.normalize(fromPath ?? currentPath)
        let targetSiteID = site.id
        isBuildingLocalIndex = true
        localIndexProgressText = "正在索引 \(startRoot)…"

        localIndexTask = Task(priority: .utility) { [weak self] in
            var queue: [String] = [startRoot]
            var visited: Set<String> = []
            var indexedDirs = 0
            var indexedFiles = 0
            let maxDirsPerRun = 1500

            while !queue.isEmpty && indexedDirs < maxDirsPerRun && !Task.isCancelled {
                let dir = queue.removeFirst()
                guard visited.insert(dir).inserted else { continue }

                // Yield politely when the user is actively navigating a folder in the foreground
                if self?.isLoadingDirectory == true {
                    try? await Task.sleep(nanoseconds: 180_000_000)
                }
                if Task.isCancelled { break }

                do {
                    let listing = try await client.listAllEntries(path: dir, refresh: false)
                    try? await database.saveDirectoryListing(siteID: targetSiteID, dirPath: dir, listing: listing)
                    indexedDirs += 1
                    indexedFiles += listing.items.count

                    for item in listing.items where item.isDir {
                        if !visited.contains(item.path) {
                            queue.append(item.path)
                        }
                    }

                    if let self {
                        self.memoryDirectoryCache[self.directoryCacheKey(siteID: targetSiteID, path: dir)] = (listing, Date())
                        self.localIndexProgressText = "已索引 \(indexedDirs) 目录 / \(indexedFiles) 项（\(dir)）"
                        if indexedDirs % 8 == 0 {
                            await self.refreshLocalIndexStats(siteID: targetSiteID)
                        }
                    }
                    // Polite rate-limit pause so cloud drive APIs aren't throttled
                    try? await Task.sleep(nanoseconds: 60_000_000)
                } catch {
                    // Skip unreadable/restricted subfolders and keep indexing the rest
                    continue
                }
            }

            if let self {
                await self.refreshLocalIndexStats(siteID: targetSiteID)
                await self.refreshStorageBreakdown()
                self.isBuildingLocalIndex = false
                self.localIndexProgressText = ""
                if !Task.isCancelled {
                    self.bannerInfo = "本地索引完成：已缓存 \(indexedDirs) 个目录、\(indexedFiles) 个项目，子目录切换将毫秒响应"
                }
            }
        }
    }

    public func stopLocalDirectoryIndexing() {
        localIndexTask?.cancel()
        localIndexTask = nil
        isBuildingLocalIndex = false
        localIndexProgressText = ""
    }

    public func clearLocalDirectoryIndex() async {
        stopLocalDirectoryIndexing()
        if let site = selectedSite {
            invalidateDirectoryCache(siteID: site.id)
            try? await database?.clearLocalIndex(siteID: site.id)
            await refreshLocalIndexStats(siteID: site.id)
            await refreshStorageBreakdown()
            bannerInfo = "已清空当前站点的本地目录索引"
        }
    }

    public func refreshLocalIndexStats(siteID: UUID) async {
        guard let database else { return }
        if let stats = try? await database.localIndexStats(siteID: siteID) {
            localIndexDirectoryCount = stats.directoryCount
            localIndexItemCount = stats.itemCount
        }
    }

    public func goBack() async {
        guard let prev = backStack.popLast() else { return }
        forwardStack.append(currentPath)
        await loadDirectory(path: prev, recordHistory: false, refresh: false)
    }

    public func goForward() async {
        guard let next = forwardStack.popLast() else { return }
        backStack.append(currentPath)
        await loadDirectory(path: next, recordHistory: false, refresh: false)
    }

    public func performSearch() async {
        let query = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else {
            await loadDirectory(path: currentPath, recordHistory: false, refresh: false)
            return
        }
        guard let site = selectedSite else { return }
        let searchParent = searchScopeGlobal ? "/" : currentPath
        isSearching = true
        defer { isSearching = false }

        // 1. Instant <3ms local SQLite index search first!
        var localHits: [RemoteFileItem] = []
        if settings.enableLocalDirectoryIndex, let database,
           let hits = try? await database.searchLocalIndex(siteID: site.id, parentPath: searchParent, keywords: query) {
            localHits = hits
            if !hits.isEmpty {
                directoryItems = hits
            }
        }

        // 2. Supplement with remote OpenList search when available (never overwrite good local hits with a server-index-disabled error!)
        guard let client = clients[site.id] else {
            if localHits.isEmpty {
                directoryItems = directoryItems.filter { $0.name.localizedCaseInsensitiveContains(query) }
            }
            return
        }
        do {
            let remoteHits = try await client.search(parent: searchParent, keywords: query)
            if !remoteHits.isEmpty {
                var merged = localHits
                let seen = Set(localHits.map(\.path))
                for r in remoteHits where !seen.contains(r.path) {
                    merged.append(r)
                }
                directoryItems = merged
            } else if localHits.isEmpty {
                directoryItems = []
            }
        } catch {
            if localHits.isEmpty {
                bannerError = "搜索未命中（建议点击工具栏「本地索引」建立本地高速索引，或在 OpenList 后台开启服务端索引）"
            }
        }
    }

    public func createFolder(named name: String) async {
        guard let site = selectedSite, canModifyCurrentDirectory else {
            bannerError = "当前目录受只读保护或无写入权限"
            return
        }
        let target = OpenListPath.joining(currentPath, name)
        do {
            if site.isWebDAV, let dav = webdavClients[site.id] {
                try await dav.mkdir(path: target)
            } else if let client = clients[site.id] {
                try await client.mkdir(path: target)
            }
            await loadDirectory(path: currentPath, recordHistory: false, refresh: true)
        } catch {
            bannerError = "新建目录失败: \(error.localizedDescription)"
        }
    }

    public func renameItem(_ item: RemoteFileItem, to newName: String) async {
        guard let site = selectedSite, !site.isPathProtectedReadOnly(item.path) else {
            bannerError = "该存储已启用只读保护，禁止重命名"
            return
        }
        do {
            if site.isWebDAV, let dav = webdavClients[site.id] {
                let dst = OpenListPath.joining(item.parentPath, newName)
                try await dav.move(from: item.path, to: dst)
            } else if let client = clients[site.id] {
                try await client.rename(path: item.path, newName: newName)
            }
            await loadDirectory(path: currentPath, recordHistory: false, refresh: true)
        } catch {
            bannerError = "重命名失败: \(error.localizedDescription)"
        }
    }

    public func copyItems(_ items: [RemoteFileItem], toDestinationDir dstDir: String) async {
        guard let site = selectedSite, !items.isEmpty else { return }
        let normDst = OpenListPath.normalize(dstDir)
        guard !site.isPathProtectedReadOnly(normDst) else {
            bannerError = "目标路径受只读保护，禁止复制入内"
            return
        }
        let grouped = Dictionary(grouping: items, by: { $0.parentPath })
        do {
            if let client = clients[site.id] {
                for (srcDir, group) in grouped {
                    _ = try await client.copy(srcDir: srcDir, dstDir: normDst, names: group.map(\.name))
                }
            } else {
                bannerError = "当前站点未连接，无法执行云端复制"
                return
            }
            selectedItemPaths.removeAll()
            await invalidateDirectoryCaches(siteID: site.id, paths: [normDst])
            await loadDirectory(path: currentPath, recordHistory: false, refresh: true)
            bannerInfo = "已提交复制 \(items.count) 项到 \(normDst)"
        } catch {
            bannerError = "复制失败: \(error.localizedDescription)"
        }
    }

    public func moveItems(_ items: [RemoteFileItem], toDestinationDir dstDir: String) async {
        guard let site = selectedSite, !items.isEmpty else { return }
        let normDst = OpenListPath.normalize(dstDir)
        guard !site.isPathProtectedReadOnly(normDst) else {
            bannerError = "目标路径受只读保护，禁止移入"
            return
        }
        // Prevent moving a folder into itself or one of its descendants
        if items.contains(where: { $0.isDir && (normDst == $0.path || normDst.hasPrefix($0.path + "/")) }) {
            bannerError = "不能将文件夹移动到自身或其子目录中"
            return
        }
        let grouped = Dictionary(grouping: items, by: { $0.parentPath })
        do {
            if site.isWebDAV, let dav = webdavClients[site.id] {
                for item in items {
                    try await dav.move(from: item.path, to: OpenListPath.joining(normDst, item.name))
                }
            } else if let client = clients[site.id] {
                for (srcDir, group) in grouped {
                    if OpenListPath.normalize(srcDir) == normDst { continue }
                    try await client.move(srcDir: srcDir, dstDir: normDst, names: group.map(\.name))
                }
            }
            selectedItemPaths.removeAll()
            await invalidateDirectoryCaches(siteID: site.id, paths: Array(grouped.keys) + [normDst])
            await loadDirectory(path: currentPath, recordHistory: false, refresh: true)
            bannerInfo = "已移动 \(items.count) 项到 \(normDst)"
        } catch {
            bannerError = "移动失败: \(error.localizedDescription)"
        }
    }

    private func invalidateDirectoryCaches(siteID: UUID, paths: [String]) async {
        for raw in paths {
            let norm = OpenListPath.normalize(raw)
            memoryDirectoryCache.removeValue(forKey: "\(siteID.uuidString)|\(norm)")
            try? await database?.invalidateDirectoryCache(siteID: siteID, dirPath: norm)
            await rcloneMountManager.refreshRemoteParent(siteID: siteID, remotePath: norm == "/" ? "/_" : norm + "/_")
        }
    }

    public func deleteItems(_ items: [RemoteFileItem]) async {
        guard let site = selectedSite, !items.isEmpty else { return }
        if items.contains(where: { site.isPathProtectedReadOnly($0.path) }) {
            bannerError = "所选项目包含只读保护存储中的文件，已拦截删除操作"
            return
        }
        let grouped = Dictionary(grouping: items, by: { $0.parentPath })
        do {
            if site.isWebDAV, let dav = webdavClients[site.id] {
                for item in items { try await dav.remove(path: item.path) }
            } else if let client = clients[site.id] {
                for (dir, group) in grouped {
                    try await client.remove(dir: dir, names: group.map(\.name))
                }
            }
            selectedItemPaths.removeAll()
            await loadDirectory(path: currentPath, recordHistory: false, refresh: true)
        } catch {
            bannerError = "删除失败: \(error.localizedDescription)"
        }
    }

    // MARK: - Uploads & Downloads (Single, Batch, Recursive Folder!)

    public func uploadLocalURLs(_ urls: [URL], into remoteDir: String? = nil) async {
        guard let site = selectedSite, let transferEngine else { return }
        let dstDir = OpenListPath.normalize(remoteDir ?? currentPath)
        guard !site.isPathProtectedReadOnly(dstDir) else {
            bannerError = "目标存储已开启只读保护，禁止上传"
            return
        }
        var totalFiles = 0
        for url in urls {
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue {
                let uploaded = (try? await transferEngine.enqueueFolderUpload(
                    localFolderURL: url,
                    destinationSiteID: site.id,
                    remoteParentDir: dstDir,
                    ignorePatterns: settings.defaultIgnorePatterns
                )) ?? 0
                totalFiles += uploaded
            } else {
                let remotePath = OpenListPath.joining(dstDir, url.lastPathComponent)
                _ = try? await transferEngine.enqueueUpload(localFileURL: url, destinationSiteID: site.id, remotePath: remotePath)
                totalFiles += 1
            }
        }
        bannerInfo = "已将 \(totalFiles) 个文件加入并行上传队列"
    }

    public func downloadItem(_ item: RemoteFileItem, to destinationURL: URL) async {
        guard let site = selectedSite, let transferEngine else { return }
        if item.isDir {
            do {
                let count = try await transferEngine.enqueueFolderDownload(
                    sourceSiteID: site.id,
                    remoteDir: item.path,
                    destinationLocalParent: destinationURL
                )
                bannerInfo = "已将目录「\(item.name)」内 \(count) 个文件加入递归下载队列"
            } catch {
                bannerError = "递归目录下载失败: \(error.localizedDescription)"
            }
        } else {
            _ = try? await transferEngine.enqueueDownload(
                sourceSiteID: site.id,
                remotePath: item.path,
                destinationLocalURL: destinationURL,
                totalBytes: item.size
            )
            try? await database?.recordRecentAccess(siteID: site.id, remotePath: item.path, name: item.name, isDir: false)
            bannerInfo = "已将「\(item.name)」加入下载队列"
        }
    }

    public func downloadItemToDefaultFolder(_ item: RemoteFileItem) async {
        let baseDir = URL(fileURLWithPath: settings.defaultDownloadDirectory, isDirectory: true)
        try? FileManager.default.createDirectory(at: baseDir, withIntermediateDirectories: true)
        let target = item.isDir ? baseDir : baseDir.appendingPathComponent(item.name)
        await downloadItem(item, to: target)
    }

    public func downloadItemsBatch(_ items: [RemoteFileItem]) async {
        for item in items {
            await downloadItemToDefaultFolder(item)
        }
    }

    public func migrateItemCrossDrive(
        _ item: RemoteFileItem,
        toSiteID: UUID,
        destinationDir: String,
        deleteSourceAfterVerifiedCopy: Bool
    ) async {
        guard let srcSite = selectedSite, let transferEngine else { return }
        if deleteSourceAfterVerifiedCopy && srcSite.isPathProtectedReadOnly(item.path) {
            bannerError = "源存储受只读保护，已阻止迁移删源（仅支持复制）"
            return
        }
        if let dstSite = sites.first(where: { $0.id == toSiteID }), dstSite.isPathProtectedReadOnly(destinationDir) {
            bannerError = "目标存储受只读保护，禁止写入"
            return
        }
        let dstPath = OpenListPath.joining(destinationDir, item.name)
        _ = try? await transferEngine.enqueueCrossDriveTransfer(
            sourceSiteID: srcSite.id,
            sourcePath: item.path,
            destinationSiteID: toSiteID,
            destinationPath: dstPath,
            deleteSourceAfterVerifiedCopy: deleteSourceAfterVerifiedCopy,
            totalBytes: item.size
        )
        bannerInfo = deleteSourceAfterVerifiedCopy
            ? "已创建跨网盘安全迁移任务（复制校验通过后才删源）"
            : "已创建跨网盘复制任务"
    }

    public func quickLookItem(_ item: RemoteFileItem) async {
        guard !item.isDir, let site = selectedSite else { return }
        do {
            container.ensureSiteDirectories(for: site.id)
            let previewURL = container.siteCacheURL(for: site.id).appendingPathComponent("ql-\(item.name)")
            if site.isWebDAV, let dav = webdavClients[site.id] {
                try await dav.downloadFile(remotePath: item.path, destinationURL: previewURL)
            } else if let client = clients[site.id] {
                _ = try await client.downloadFileStream(remotePath: item.path, destinationURL: previewURL)
            } else {
                return
            }
            try? await database?.recordRecentAccess(siteID: site.id, remotePath: item.path, name: item.name, isDir: false)
            QuickLookCoordinator.shared.preview(urls: [previewURL])
        } catch {
            bannerError = "Quick Look 预览下载失败: \(error.localizedDescription)"
        }
    }

    public func copyShareLink(for item: RemoteFileItem) async {
        guard let site = selectedSite, let client = clients[site.id] else { return }
        do {
            let full = try await client.getItem(path: item.path)
            let link: String
            if let raw = full.rawURL, !raw.isEmpty {
                link = raw
            } else if let base = site.baseURL {
                let encoded = item.path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? item.path
                link = base.absoluteString + "/d" + encoded + (full.sign.isEmpty ? "" : "?sign=\(full.sign)")
            } else {
                return
            }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(link, forType: .string)
            bannerInfo = "已复制「\(item.name)」的分享直链"
        } catch {
            bannerError = "生成分享链接失败: \(error.localizedDescription)"
        }
    }

    public func toggleFavorite(_ item: RemoteFileItem) async {
        guard let site = selectedSite, let database else { return }
        let newState = !favorites.contains(item.path)
        try? await database.setFavorite(siteID: site.id, remotePath: item.path, isFavorite: newState)
        await refreshSiteFavoritesAndRecents(siteID: site.id)
    }

    // MARK: - Zero-Signing Finder Integration (Native WebDAV Mount + Synced Local Folders)

    public func refreshMountedWebDAVVolumes() {
        mountedWebDAVVolumes = WebDAVMountManager.listMountedWebDAVVolumes()
        lanIPAddress = WebDAVMountManager.localLANIPAddress()
        isRcloneAvailable = RcloneMountManager.locateRcloneBinary() != nil
        rcloneVersion = RcloneMountManager.detectVersion()
        isFUSETAvailable = RcloneMountManager.isFUSETAvailable()
        Task {
            activeRcloneMounts = await rcloneMountManager.activeMounts()
        }
    }

    /// Detects enabled Quark/UC/Baidu/115 storages covered by `mountRemoteRoot` whose `webdav_policy` is not yet `native_proxy`.
    public func storagesRequiringWebDAVProxy(siteID: UUID, mountRemoteRoot: String = "/") async -> [StorageMountInfo] {
        guard let site = sites.first(where: { $0.id == siteID }), !site.isWebDAV else { return [] }
        var storages = storagesBySite[siteID] ?? []
        if let client = clients[siteID] {
            if let fresh = try? await client.listStorages() {
                storages = fresh
                storagesBySite[siteID] = fresh
            }
        }
        let normRoot = OpenListPath.normalize(mountRemoteRoot)
        return storages
            .filter(\.requiresWebDAVNativeProxy)
            .filter { s in
                if normRoot == "/" { return true }
                let mp = OpenListPath.normalize(s.mountPath)
                return mp.caseInsensitiveCompare(normRoot) == .orderedSame
                    || mp.lowercased().hasPrefix(normRoot.lowercased() + "/")
                    || normRoot.lowercased().hasPrefix(mp.lowercased() + "/")
            }
    }

    public func switchStoragesToWebDAVNativeProxy(siteID: UUID, storages: [StorageMountInfo]) async throws -> Int {
        guard let client = clients[siteID] else {
            throw OpenListError.networkError("目标站点尚未连接")
        }
        var updated = 0
        for storage in storages {
            try await client.updateStorageWebDAVPolicy(id: storage.id, webdavPolicy: "native_proxy", enableWebProxy: true)
            updated += 1
        }
        if let fresh = try? await client.listStorages() {
            storagesBySite[siteID] = fresh
        }
        return updated
    }

    /// Prompts the user with a native macOS dialog offering 1-click switch to `native_proxy` when
    /// Quark/UC/Baidu/115 storages still use `302_redirect`. Returns false only if the user cancelled.
    private func confirmAndFixWebDAVPolicyIfNeeded(site: SiteProfile, remoteRootPath: String) async -> Bool {
        let flagged = await storagesRequiringWebDAVProxy(siteID: site.id, mountRemoteRoot: remoteRootPath)
        guard !flagged.isEmpty else { return true }

        let listText = flagged.map { s in
            let cur = s.webdavPolicy.isEmpty ? "302_redirect" : s.webdavPolicy
            return "• \(s.mountPath)（\(s.driver)，当前：\(cur)）"
        }.joined(separator: "\n")

        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = "建议优化网盘 WebDAV 代理策略"
        alert.informativeText = """
        检测到以下已启用网盘的 OpenList WebDAV 策略仍为直链重定向（302_redirect）：

        \(listText)

        夸克 / UC / 百度 / 115 网盘直链要求附带 Cookie / Referer 请求头，rclone 通过 WebDAV 跟随 302 跳转会触发 HTTP 412 / 403 报错。建议一键切换为「本地代理（native_proxy）」，确保挂载读写与视频播放稳定满速。
        """
        alert.addButton(withTitle: "一键切换为本地代理并挂载")
        alert.addButton(withTitle: "保持原配置继续挂载")
        alert.addButton(withTitle: "取消")

        let response = alert.runModal()
        if response == .alertThirdButtonReturn {
            return false
        }
        if response == .alertFirstButtonReturn {
            do {
                let count = try await switchStoragesToWebDAVNativeProxy(siteID: site.id, storages: flagged)
                bannerInfo = "已将 \(count) 个网盘自动切换为本地代理 (native_proxy)，正在挂载…"
            } catch {
                bannerError = "自动切换 WebDAV 策略失败（仍将继续挂载）：\(error.localizedDescription)"
            }
        }
        return true
    }

    public func mountSiteWithRclone(_ site: SiteProfile, remoteRootPath: String = "/", readOnly: Bool = false) async {
        guard await confirmAndFixWebDAVPolicyIfNeeded(site: site, remoteRootPath: remoteRootPath) else {
            return
        }
        let creds = try? credentialStore.load(for: site.id)
        var effectivePass = creds?.password ?? ""
        if !site.isWebDAV, let davURL = site.webDAVEndpointURL, let client = clients[site.id] {
            let check = await client.ensureWebDAVWriteAccess(
                webDAVURL: davURL,
                username: site.username,
                password: effectivePass,
                allowLocalAdminPasswordSync: site.isLocal
            )
            if !check.effectivePassword.isEmpty && check.effectivePassword != effectivePass {
                effectivePass = check.effectivePassword
                try? credentialStore.save(
                    SiteCredentials(password: effectivePass, token: creds?.token, tokenUpdatedAt: creds?.tokenUpdatedAt),
                    for: site.id
                )
            }
            if !check.ready {
                DiagnosticLogger.shared.warning("RcloneMount", "WebDAV preflight warning: \(check.diagnostic)")
            }
        }
        let cacheBase = container.rootURL.appendingPathComponent("Cache", isDirectory: true)
        do {
            let mounted = try await rcloneMountManager.mount(
                site: site,
                password: effectivePass,
                remoteRootPath: remoteRootPath,
                preset: settings.rcloneMountPreset,
                engine: settings.rcloneMacEngine,
                readOnly: readOnly,
                cacheBaseDir: cacheBase,
                logsDir: container.logsDirectoryURL,
                database: database
            )
            activeRcloneMounts = await rcloneMountManager.activeMounts()
            await refreshStorageBreakdown()
            bannerInfo = "已通过 rclone 极速挂载「\(site.name)」至 \(mounted.mountPoint)（\(mounted.plan.summaryLine)）"
            NSWorkspace.shared.open(URL(fileURLWithPath: mounted.mountPoint))
        } catch {
            bannerError = error.localizedDescription
        }
    }

    public func unmountRcloneMount(_ mount: ActiveRcloneMacMount) async {
        await rcloneMountManager.unmount(mountID: mount.id)
        activeRcloneMounts = await rcloneMountManager.activeMounts()
        bannerInfo = "已安全卸载 rclone 挂载卷：\(mount.siteName)"
    }

    public func unmountAllRcloneMounts() async {
        await rcloneMountManager.unmountAll()
        activeRcloneMounts = []
    }

    public func mountSiteInFinderWebDAV(_ site: SiteProfile) async {
        guard let url = site.webDAVEndpointURL else {
            bannerError = "站点缺少有效的 WebDAV 地址"
            return
        }
        let creds = try? credentialStore.load(for: site.id)
        do {
            try await WebDAVMountManager.mountInFinder(
                webDAVURL: url,
                username: site.username,
                password: creds?.password ?? ""
            )
            refreshMountedWebDAVVolumes()
            bannerInfo = "已通过原生 WebDAV 将「\(site.name)」挂载至访达 /Volumes"
        } catch {
            bannerError = error.localizedDescription
        }
    }

    public func unmountWebDAVVolume(_ vol: MountedWebDAVVolume) async {
        do {
            try await WebDAVMountManager.unmountVolume(at: vol.mountPoint)
            refreshMountedWebDAVVolumes()
            bannerInfo = "已安全卸载访达卷：\(vol.name)"
        } catch {
            bannerError = "卸载失败: \(error.localizedDescription)"
        }
    }

    public func openPrimaryDriveInFinder() {
        refreshMountedWebDAVVolumes()
        if let firstRclone = activeRcloneMounts.first {
            NSWorkspace.shared.open(URL(fileURLWithPath: firstRclone.mountPoint))
            return
        }
        if let firstVol = mountedWebDAVVolumes.first {
            NSWorkspace.shared.open(URL(fileURLWithPath: firstVol.mountPoint))
            return
        }
        if let firstSync = folderSyncTasks.first {
            NSWorkspace.shared.open(URL(fileURLWithPath: firstSync.localFolderPath))
            return
        }
        NSWorkspace.shared.open(URL(fileURLWithPath: settings.defaultDownloadDirectory))
    }

    // MARK: - Sync & Cache Actions

    public func addFolderSyncTask(_ task: FolderSyncTask) async {
        guard let syncEngine else { return }
        do {
            // Ensure the target site is connected & registered with SyncEngine before running!
            if clients[task.siteID] == nil, let site = sites.first(where: { $0.id == task.siteID }) {
                await connectSite(site)
            }
            try await syncEngine.addFolderSyncTask(task)
            await refreshLocalMetadataSnapshots()
            bannerInfo = "已创建本地目录同步任务「\(task.name)」，正在开始首次同步…"
            // Immediately run the first sync pass instead of leaving it idle!
            Task { [weak self] in
                await self?.runFolderSyncNow(task)
            }
        } catch {
            bannerError = error.localizedDescription
        }
    }

    public func toggleFolderSyncTaskEnabled(_ task: FolderSyncTask) async {
        guard let syncEngine else { return }
        do {
            let next = !task.enabled
            try await syncEngine.setFolderSyncTaskEnabled(id: task.id, enabled: next)
            await refreshLocalMetadataSnapshots()
            if next, let refreshed = folderSyncTasks.first(where: { $0.id == task.id }) {
                await runFolderSyncNow(refreshed)
            }
        } catch {
            bannerError = "切换同步任务状态失败: \(error.localizedDescription)"
        }
    }

    public func removeFolderSyncTask(_ task: FolderSyncTask) async {
        guard let syncEngine else { return }
        try? await syncEngine.removeFolderSyncTask(id: task.id)
        runningSyncTaskIDs.remove(task.id)
        await refreshLocalMetadataSnapshots()
    }

    public func runFolderSyncNow(_ task: FolderSyncTask) async {
        guard let syncEngine else { return }
        // If user explicitly clicks sync while paused, resume cleanly first
        if syncStatus == .pausedByUser {
            await syncEngine.resume()
            syncStatus = .idle
        }
        // Auto-connect site if client wasn't registered yet
        if clients[task.siteID] == nil, let site = sites.first(where: { $0.id == task.siteID }) {
            await connectSite(site)
        }
        do {
            let summary = try await syncEngine.runFolderSync(task: task, forceRemoteRefresh: true)
            if summary.conflictCount > 0 && settings.notifyOnConflict {
                SystemNotificationManager.notify(
                    title: "OpenList Drive 冲突保护",
                    body: "任务「\(task.name)」检测到 \(summary.conflictCount) 个并发冲突，已自动保留冲突副本"
                )
            }
            if summary.uploadedCount > 0 || summary.downloadedCount > 0 {
                invalidateDirectoryCache(siteID: task.siteID)
            }
        } catch {
            bannerError = "同步「\(task.name)」失败: \(error.localizedDescription)"
        }
        await refreshLocalMetadataSnapshots()
    }

    public func triggerManualSyncAll(showEmptyHint: Bool = true) async {
        guard let syncEngine else { return }
        let enabledTasks = folderSyncTasks.filter(\.enabled)
        guard !enabledTasks.isEmpty else {
            if showEmptyHint {
                bannerInfo = "当前没有启用的本地目录同步任务"
            }
            return
        }
        if syncStatus == .pausedByUser {
            await syncEngine.resume()
            syncStatus = .idle
        }
        for task in enabledTasks {
            await runFolderSyncNow(task)
        }
    }

    public func togglePauseSync() async {
        guard let syncEngine else { return }
        if syncStatus == .pausedByUser {
            await syncEngine.resume()
        } else {
            await syncEngine.pause()
        }
    }

    public func approveMassDeletion(for taskID: UUID) async {
        guard let syncEngine else { return }
        await syncEngine.approvePendingMassDeletion(for: taskID)
        if let task = folderSyncTasks.first(where: { $0.id == taskID }) {
            _ = try? await syncEngine.runFolderSync(task: task, forceRemoteRefresh: true)
        }
        await refreshLocalMetadataSnapshots()
    }

    public func resolveConflict(_ conflict: SyncConflictRecord) async {
        guard let database else { return }
        var updated = conflict
        updated.resolved = true
        try? await database.saveConflict(updated)
        await refreshLocalMetadataSnapshots()
    }

    public func clearSafeCacheForAllSites() async {
        guard let syncEngine else { return }
        var totalEvicted = 0
        var totalProtected = 0
        var totalFreed: Int64 = 0
        for site in sites {
            if let res = try? await syncEngine.cacheManager.clearSafeCache(siteID: site.id) {
                totalEvicted += res.evictedCount
                totalProtected += res.protectedCount
                totalFreed += res.freedBytes
            }
        }
        await refreshStorageBreakdown()
        bannerInfo = "已安全清理 \(totalEvicted) 个缓存文件（释放 \(Formatters.byteCount(totalFreed))），已保护 \(totalProtected) 个未上传/离线文件"
    }

    public func refreshStorageBreakdown() async {
        let containerRef = container
        let breakdown = await Task.detached(priority: .utility) {
            containerRef.computeStorageBreakdown()
        }.value
        storageBreakdown = breakdown
        cacheUsageBytes = breakdown.totalBytes
    }

    public func clearRcloneVfsCache() async {
        if !activeRcloneMounts.isEmpty {
            bannerError = "请先安全卸载所有运行中的 rclone 挂载卷，再清理 VFS 磁盘缓存。"
            return
        }
        let dir = container.rcloneVfsCacheURL
        let before = SharedContainer.directoryOrFilesSize(at: dir)
        try? FileManager.default.removeItem(at: dir)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        await refreshStorageBreakdown()
        bannerInfo = "已清理 rclone VFS 磁盘缓存（释放 \(Formatters.byteCount(before))）"
    }

    public func clearMediaAndPhotoThumbCache() async {
        let dir = container.photoThumbsDirectoryURL
        let before = SharedContainer.directoryOrFilesSize(at: dir)
        try? FileManager.default.removeItem(at: dir)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        await refreshStorageBreakdown()
        bannerInfo = "已清理相册与媒体缩略图缓存（释放 \(Formatters.byteCount(before))），浏览时将按需重新生成"
    }

    // MARK: - Settings & Updates

    public func saveSettings() async {
        try? await configStore.saveSettings(settings)
        await syncEngine?.updateSettings(settings)
        await transferEngine?.configure(
            maxConcurrent: max(settings.maxConcurrentUploads, settings.maxConcurrentDownloads),
            uploadSpeedLimitKBps: settings.uploadSpeedLimitKBps,
            downloadSpeedLimitKBps: settings.downloadSpeedLimitKBps,
            verifyChecksums: settings.verifyChecksumWhenSupported
        )
        applyTheme()
    }

    public func applyTheme() {
        switch settings.theme {
        case .system: NSApp.appearance = nil
        case .light: NSApp.appearance = NSAppearance(named: .aqua)
        case .dark: NSApp.appearance = NSAppearance(named: .darkAqua)
        }
    }

    public func checkKernelUpdate() async {
        do {
            availableKernelUpdate = try await kernelUpdateManager.checkForKernelUpdate()
            if let release = availableKernelUpdate {
                bannerInfo = "发现 OpenList 内核版本 \(release.version)"
            }
        } catch {
            bannerError = "检查内核更新失败: \(error.localizedDescription)"
        }
    }

    public func checkAppUpdate() async {
        do {
            availableAppUpdate = try await appUpdateManager.checkForUpdates(feedURLString: settings.appUpdateFeedURL)
            if let rel = availableAppUpdate {
                bannerInfo = "发现新版本 OpenList Drive \(rel.version)"
            } else {
                bannerInfo = "当前已是最新版本"
            }
        } catch {
            bannerError = error.localizedDescription
        }
    }

    public func openWebAdmin() {
        guard let site = selectedSite ?? sites.first(where: { $0.isLocal }),
              let url = site.baseURL else { return }
        NSWorkspace.shared.open(url)
    }

    // MARK: - Periodic Background Refresh

    private func startPeriodicSyncLoop() {
        syncTimerTask?.cancel()
        syncTimerTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let interval = max(10, self.settings.syncIntervalSeconds)
                try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
                guard !Task.isCancelled else { return }
                if self.syncStatus != .pausedByUser && self.syncStatus != .pausedAuthExpired && self.syncStatus != .pausedMassDeleteGuard {
                    await self.triggerManualSyncAll(showEmptyHint: false)
                }
            }
        }
    }

    public func refreshLocalMetadataSnapshots() async {
        if let database {
            folderSyncTasks = (try? await database.fetchFolderSyncTasks()) ?? []
            conflicts = (try? await database.fetchConflicts(includeResolved: false)) ?? []
            auditLogs = (try? await database.fetchAuditLogs(limit: 150)) ?? []
        }
        await refreshStorageBreakdown()
        databaseBackups = processManager.configManager.listBackups()
        refreshMountedWebDAVVolumes()
    }

    private func refreshSiteFavoritesAndRecents(siteID: UUID) async {
        guard let database else { return }
        let favList = (try? await database.fetchFavorites(siteID: siteID)) ?? []
        favorites = Set(favList)
        recentItems = (try? await database.fetchRecentItems(siteID: siteID, limit: 50)) ?? []
    }
}
