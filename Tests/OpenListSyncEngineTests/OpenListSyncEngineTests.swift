import Foundation
import OpenListCore
import OpenListSDK
import OpenListService
import OpenListSyncEngine
import Testing

@Suite("OpenListSyncEngine & Data Safety Tests")
struct OpenListSyncEngineTests {
    static var openListBinaryURL: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Vendor/openlist/openlist")
    }

    @Test("Conflict copy naming preserves extension and host timestamp")
    func conflictCopyNaming() {
        let name = ConflictResolver.makeConflictFileName(originalName: "Report.docx", hostName: "StudioMac", date: Date(timeIntervalSince1970: 1_700_000_000))
        #expect(name.hasPrefix("Report (冲突副本 StudioMac "))
        #expect(name.hasSuffix(").docx"))
    }

    @Test("Cache eviction NEVER deletes unuploaded or offline-pinned files")
    func cacheEvictionSafety() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("cache-safe-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let container = SharedContainer(rootURL: tmp)
        let db = try MetadataDatabase(databaseURL: container.databaseURL)
        let cache = CacheManager(container: container, database: db)
        let siteID = UUID()

        let src = tmp.appendingPathComponent("sample.dat")
        try Data(repeating: 0xAA, count: 8192).write(to: src)

        let syncedURL = try await cache.storeAtomically(from: src, siteID: siteID, itemID: "item-synced", fileName: "synced.dat")
        let dirtyURL = try await cache.storeAtomically(from: src, siteID: siteID, itemID: "item-dirty", fileName: "dirty.dat")
        let pinnedURL = try await cache.storeAtomically(from: src, siteID: siteID, itemID: "item-pinned", fileName: "pinned.dat")

        try await db.upsertItem(IndexedFileRecord(
            id: "item-synced", siteID: siteID, remotePath: "/synced.dat", parentID: "root", name: "synced.dat",
            isDir: false, size: 8192, contentVersion: "v1", syncState: .synced, isPinnedOffline: false, localCachePath: syncedURL.path, lastSyncedAt: Date()
        ))
        try await db.upsertItem(IndexedFileRecord(
            id: "item-dirty", siteID: siteID, remotePath: "/dirty.dat", parentID: "root", name: "dirty.dat",
            isDir: false, size: 8192, contentVersion: "v1", syncState: .localModified, isPinnedOffline: false, localCachePath: dirtyURL.path, lastSyncedAt: Date()
        ))
        try await db.upsertItem(IndexedFileRecord(
            id: "item-pinned", siteID: siteID, remotePath: "/pinned.dat", parentID: "root", name: "pinned.dat",
            isDir: false, size: 8192, contentVersion: "v1", syncState: .synced, isPinnedOffline: true, localCachePath: pinnedURL.path, lastSyncedAt: Date()
        ))

        let result = try await cache.clearSafeCache(siteID: siteID)
        #expect(result.evictedCount == 1)
        #expect(result.protectedCount == 2)
        #expect(!FileManager.default.fileExists(atPath: syncedURL.path))
        #expect(FileManager.default.fileExists(atPath: dirtyURL.path))
        #expect(FileManager.default.fileExists(atPath: pinnedURL.path))
    }

    @Test("Live bidirectional sync: upload/download, conflict copy, mass-delete guard, and network-error safety")
    func liveBidirectionalSyncAndSafetyGuards() async throws {
        guard FileManager.default.isExecutableFile(atPath: Self.openListBinaryURL.path) else {
            return
        }

        let tmpRoot = FileManager.default.temporaryDirectory.appendingPathComponent("sync-live-\(UUID().uuidString)")
        let dataDir = tmpRoot.appendingPathComponent("data", isDirectory: true)
        let mountDir = tmpRoot.appendingPathComponent("remote_mount", isDirectory: true)
        let localSyncDir = tmpRoot.appendingPathComponent("local_sync", isDirectory: true)
        try FileManager.default.createDirectory(at: dataDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: mountDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: localSyncDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpRoot) }

        let port = Int.random(in: 26100...26800)
        let container = SharedContainer(rootURL: tmpRoot.appendingPathComponent("container"))
        let db = try MetadataDatabase(databaseURL: container.databaseURL)
        let svc = OpenListProcessManager(container: container, customBinaryURL: Self.openListBinaryURL, dataDirectoryURL: dataDir)

        do {
            try await svc.start(port: port, allowLAN: false, initialAdminPassword: "SyncTest#2026")
        } catch {
            if ProcessInfo.processInfo.environment["OPENLIST_REQUIRE_LIVE"] == "1" {
                throw error
            }
            return
        }
        let siteID = UUID()
        let client = OpenListClient(baseURL: URL(string: "http://127.0.0.1:\(port)")!)
        _ = try await client.login(username: "admin", password: "SyncTest#2026")
        _ = try await client.createLocalStorage(mountPath: "/syncdrive", rootFolderPath: mountDir.path)

        let engine = SyncEngine(database: db, container: container)
        var settings = AppSettings()
        settings.massDeleteThresholdCount = 5
        await engine.updateSettings(settings)
        await engine.registerClient(client, for: siteID)

        // Seed 6 files to also test mass-delete guard cleanly
        try Data("local-v1".utf8).write(to: localSyncDir.appendingPathComponent("notes.txt"))
        try Data("remote-v1".utf8).write(to: mountDir.appendingPathComponent("cloud.txt"))
        for i in 1...5 {
            try Data("batch-\(i)".utf8).write(to: localSyncDir.appendingPathComponent("batch_\(i).txt"))
        }

        let task = FolderSyncTask(
            siteID: siteID,
            name: "Live Sync Test",
            localFolderPath: localSyncDir.path,
            remoteFolderPath: "/syncdrive",
            enabled: false
        )
        try await engine.addFolderSyncTask(task)

        // Cycle 1: Bidirectional sync
        let s1 = try await engine.runFolderSync(task: task, forceRemoteRefresh: true)
        #expect(s1.uploadedCount == 6)
        #expect(s1.downloadedCount == 1)
        #expect(s1.isFullyClean)
        #expect(try String(contentsOf: mountDir.appendingPathComponent("notes.txt")) == "local-v1")
        #expect(try String(contentsOf: localSyncDir.appendingPathComponent("cloud.txt")) == "remote-v1")

        // Cycle 2: Simultaneous edit -> Conflict Copy preserved!
        try await Task.sleep(nanoseconds: 2_200_000_000)
        try Data("local-v2-important-user-edit".utf8).write(to: localSyncDir.appendingPathComponent("notes.txt"))
        try Data("remote-v2-other-device-edit".utf8).write(to: mountDir.appendingPathComponent("notes.txt"))

        let s2 = try await engine.runFolderSync(task: task, forceRemoteRefresh: true)
        #expect(s2.conflictCount == 1)
        let conflicts = try await db.fetchConflicts(includeResolved: true)
        #expect(conflicts.count == 1)
        #expect(try String(contentsOf: localSyncDir.appendingPathComponent("notes.txt")) == "remote-v2-other-device-edit")
        let firstConflict = try #require(conflicts.first)
        #expect(try String(contentsOfFile: firstConflict.conflictCopyPath) == "local-v2-important-user-edit")

        // Cycle 3: Mass-delete guard -> deleting 5 files remotely MUST halt local deletion until approved!
        for i in 1...5 {
            try FileManager.default.removeItem(at: mountDir.appendingPathComponent("batch_\(i).txt"))
        }
        let s3 = try await engine.runFolderSync(task: task, forceRemoteRefresh: true)
        #expect(s3.blockedByMassDeleteGuard)
        #expect(s3.deletedLocalCount == 0)
        #expect(await engine.currentStatus() == .pausedMassDeleteGuard)
        #expect(FileManager.default.fileExists(atPath: localSyncDir.appendingPathComponent("batch_1.txt").path))

        // Cycle 4: Network failure -> stop OpenList server, MUST NOT delete local files and MUST NOT report .idle!
        await engine.approvePendingMassDeletion(for: task.id)
        await svc.stop()
        let s4 = try await engine.runFolderSync(task: task, forceRemoteRefresh: true)
        #expect(!s4.isFullyClean)
        #expect(await engine.currentStatus() != .idle)
        #expect(FileManager.default.fileExists(atPath: localSyncDir.appendingPathComponent("notes.txt").path))
        #expect(FileManager.default.fileExists(atPath: localSyncDir.appendingPathComponent("cloud.txt").path))
    }

    @Test("Live folder sync auto-creates missing remote root and handles Chinese filenames cleanly")
    func liveSyncAutoCreatesRemoteRootAndChineseNames() async throws {
        guard FileManager.default.isExecutableFile(atPath: Self.openListBinaryURL.path) else {
            return
        }
        let tmpRoot = FileManager.default.temporaryDirectory.appendingPathComponent("sync-cjk-\(UUID().uuidString)")
        let dataDir = tmpRoot.appendingPathComponent("data", isDirectory: true)
        let mountDir = tmpRoot.appendingPathComponent("remote_mount", isDirectory: true)
        let localSyncDir = tmpRoot.appendingPathComponent("local_sync", isDirectory: true)
        try FileManager.default.createDirectory(at: dataDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: mountDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: localSyncDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpRoot) }

        let port = Int.random(in: 26801...27400)
        let container = SharedContainer(rootURL: tmpRoot.appendingPathComponent("container"))
        let db = try MetadataDatabase(databaseURL: container.databaseURL)
        let svc = OpenListProcessManager(container: container, customBinaryURL: Self.openListBinaryURL, dataDirectoryURL: dataDir)

        do {
            try await svc.start(port: port, allowLAN: false, initialAdminPassword: "CJKTest#2026")
        } catch {
            if ProcessInfo.processInfo.environment["OPENLIST_REQUIRE_LIVE"] == "1" {
                throw error
            }
            return
        }
        defer { Task { await svc.stop() } }

        let siteID = UUID()
        let client = OpenListClient(baseURL: URL(string: "http://127.0.0.1:\(port)")!)
        _ = try await client.login(username: "admin", password: "CJKTest#2026")
        _ = try await client.createLocalStorage(mountPath: "/syncdrive", rootFolderPath: mountDir.path)

        let engine = SyncEngine(database: db, container: container)
        await engine.registerClient(client, for: siteID)

        // Seed a local Chinese-named file, targeting a remote subfolder that does NOT exist yet!
        try Data("本地中文内容-2026".utf8).write(to: localSyncDir.appendingPathComponent("中文测试报告.txt"))
        let task = FolderSyncTask(
            siteID: siteID,
            name: "中文目录同步",
            localFolderPath: localSyncDir.path,
            remoteFolderPath: "/syncdrive/自动创建的目录/子目录",
            direction: .bidirectional,
            enabled: false
        )
        try await engine.addFolderSyncTask(task)

        // Pass 1: Should auto-create `/syncdrive/自动创建的目录/子目录` and upload `中文测试报告.txt`!
        let s1 = try await engine.runFolderSync(task: task, forceRemoteRefresh: true)
        #expect(s1.isFullyClean)
        #expect(s1.uploadedCount == 1)

        // Verify persisted task status updated cleanly (never stuck at "等待首次同步")
        let savedTasks = try await db.fetchFolderSyncTasks()
        #expect(savedTasks.first?.lastStatus.contains("已同步") == true)

        // Pass 2: Put a Chinese-named file on the remote side and verify download works with zero double-encoding 404!
        let remoteTargetDir = mountDir.appendingPathComponent("自动创建的目录/子目录", isDirectory: true)
        try Data("云端中文内容-2026".utf8).write(to: remoteTargetDir.appendingPathComponent("云端电影 说明.txt"))

        let s2 = try await engine.runFolderSync(task: task, forceRemoteRefresh: true)
        #expect(s2.isFullyClean)
        #expect(s2.downloadedCount == 1)
        let downloadedText = try String(contentsOf: localSyncDir.appendingPathComponent("云端电影 说明.txt"), encoding: .utf8)
        #expect(downloadedText == "云端中文内容-2026")

        let fm = FileManager.default
        try fm.removeItem(at: remoteTargetDir.appendingPathComponent("云端电影 说明.txt"))
        let removed = try await engine.runFolderSync(task: task, forceRemoteRefresh: true)
        #expect(removed.deletedLocalCount == 1)
        let recovery = container.rootURL.appendingPathComponent("Recovered")
        let paths = try fm.subpathsOfDirectory(atPath: recovery.path)
        let saved = try #require(paths.first { $0.hasSuffix("云端电影 说明.txt") })
        #expect(try String(contentsOf: recovery.appendingPathComponent(saved), encoding: .utf8) == downloadedText)
        try fm.moveItem(at: localSyncDir, to: tmpRoot.appendingPathComponent("offline"))
        let offline = try await engine.runFolderSync(task: task, forceRemoteRefresh: true)
        #expect(!offline.isFullyClean)
        #expect(fm.fileExists(atPath: remoteTargetDir.appendingPathComponent("中文测试报告.txt").path))
    }
}
