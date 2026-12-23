import Foundation
import OpenListCore
import Testing

@Suite("OpenListCore Unit Tests")
struct OpenListCoreTests {
    @Test("Path normalization and joining")
    func pathNormalization() {
        #expect(OpenListPath.normalize("") == "/")
        #expect(OpenListPath.normalize("docs/report.pdf/") == "/docs/report.pdf")
        #expect(OpenListPath.normalize("//a///b//c/") == "/a/b/c")
        #expect(OpenListPath.parent(of: "/a/b/c") == "/a/b")
        #expect(OpenListPath.parent(of: "/a") == "/")
        #expect(OpenListPath.basename(of: "/a/b/hello.txt") == "hello.txt")
        #expect(OpenListPath.joining("/local", "sub/file.txt") == "/local/sub/file.txt")
        #expect(OpenListPath.joining("/", "file.txt") == "/file.txt")
    }

    @Test("Driver capability matrix respects read-only, unknown conservative policy, and user permissions")
    func driverCapabilityMatrix() {
        let localCaps = DriverCapabilityMatrix.capabilities(for: "Local")
        #expect(localCaps.supportsWrite)
        #expect(localCaps.hasReliableMtime)
        #expect(!localCaps.supportsHash)

        let oneDriveCaps = DriverCapabilityMatrix.capabilities(for: "Onedrive")
        #expect(oneDriveCaps.supportsHash)
        #expect(oneDriveCaps.supportsResumableUpload)
        #expect(!oneDriveCaps.supportsIncrementalChanges)

        let readOnlyCaps = DriverCapabilityMatrix.capabilities(for: "UrlTree")
        #expect(!readOnlyCaps.supportsWrite)
        #expect(!readOnlyCaps.supportsDelete)
        #expect(!readOnlyCaps.supportsRename)

        let unknownCaps = DriverCapabilityMatrix.capabilities(for: "SomeFutureCustomDriver")
        #expect(!unknownCaps.supportsHash)
        #expect(!unknownCaps.hasReliableMtime)
        #expect(!unknownCaps.hasStableServerID)
        #expect(!unknownCaps.supportsAtomicMove)

        let readOnlyUser = UserAccountInfo(id: 2, username: "viewer", basePath: "/", role: 0, disabled: false, permission: 0)
        let eff = DriverCapabilityMatrix.effectiveCapabilities(driverName: "Local", user: readOnlyUser, directoryCanWrite: true)
        #expect(eff.canRead)
        #expect(!eff.canWrite)
        #expect(!eff.canDelete)
        #expect(!eff.canRename)
    }

    @Test("Ignore rule matcher filters OS junk and temp files")
    func ignoreRules() {
        #expect(IgnoreRuleMatcher.shouldIgnore(path: ".DS_Store", patterns: IgnoreRuleMatcher.defaultPatterns))
        #expect(IgnoreRuleMatcher.shouldIgnore(path: "folder/._appledouble", patterns: IgnoreRuleMatcher.defaultPatterns))
        #expect(IgnoreRuleMatcher.shouldIgnore(path: "docs/~$budget.xlsx", patterns: IgnoreRuleMatcher.defaultPatterns))
        #expect(IgnoreRuleMatcher.shouldIgnore(path: "a/b/download.part", patterns: IgnoreRuleMatcher.defaultPatterns))
        #expect(!IgnoreRuleMatcher.shouldIgnore(path: "docs/quarterly-report.pdf", patterns: IgnoreRuleMatcher.defaultPatterns))
    }

    @Test("SQLite WAL metadata database persists and strictly isolates sites")
    func metadataDatabaseIsolation() async throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("oldb-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let db = try MetadataDatabase(databaseURL: tmpDir.appendingPathComponent("meta.sqlite"))

        let siteA = UUID()
        let siteB = UUID()

        let gen1 = try await db.nextGeneration(for: siteA)
        #expect(gen1 == 1)

        try await db.upsertItem(IndexedFileRecord(
            siteID: siteA, remotePath: "/local/a.txt", parentID: "NSFileProviderRootContainerItemIdentifier",
            name: "a.txt", isDir: false, size: 123, contentVersion: "v1", syncState: .synced, generation: gen1
        ))
        try await db.upsertItem(IndexedFileRecord(
            siteID: siteB, remotePath: "/local/a.txt", parentID: "NSFileProviderRootContainerItemIdentifier",
            name: "a.txt", isDir: false, size: 999, contentVersion: "vB", syncState: .localModified, generation: 1
        ))

        let fetchedA = try await db.fetchItem(siteID: siteA, remotePath: "/local/a.txt")
        let fetchedB = try await db.fetchItem(siteID: siteB, remotePath: "/local/a.txt")
        #expect(fetchedA?.size == 123)
        #expect(fetchedB?.size == 999)

        #expect((try await db.fetchItemsWithUnuploadedChanges(siteID: siteA)).isEmpty)
        #expect((try await db.fetchItemsWithUnuploadedChanges(siteID: siteB)).count == 1)

        try await db.setFavorite(siteID: siteA, remotePath: "/local/a.txt", isFavorite: true)
        #expect((try await db.fetchFavorites(siteID: siteA)) == ["/local/a.txt"])

        try await db.appendAuditLog(siteID: siteA, category: "Test", action: "verify", targetPath: "/local/a.txt", outcome: "ok", detail: "passed")
        let logs = try await db.fetchAuditLogs(limit: 10)
        #expect(logs.first?.action == "verify")
    }

    @Test("Streaming checksum verifier validates SHA256 without loading whole file")
    func streamingChecksum() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("hash-\(UUID().uuidString).bin")
        defer { try? FileManager.default.removeItem(at: tmp) }
        try Data("OpenListDriveChecksumTest".utf8).write(to: tmp)

        let sha256 = try ChecksumVerifier.hash(of: tmp, algorithm: "sha256")
        #expect(sha256.count == 64)
        #expect(try ChecksumVerifier.verify(fileURL: tmp, algorithm: "sha256", expectedHex: sha256))
        #expect(!(try ChecksumVerifier.verify(fileURL: tmp, algorithm: "sha256", expectedHex: "deadbeef")))
    }

    @Test("Local sync path validator blocks CloudStorage, /Volumes, and overlapping nested tasks")
    func localSyncPathValidation() {
        let cloudPath = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/CloudStorage/OneDrive").path
        #expect(!LocalSyncPathValidator.validatePath(cloudPath).valid)
        #expect(!LocalSyncPathValidator.validatePath("/Volumes/dav").valid)
        #expect(LocalSyncPathValidator.validatePath("/tmp/OpenListSyncFolder").valid)
        #expect(!LocalSyncPathValidator.validatePath("/tmp/OpenListSyncFolder/sub", existingTaskPaths: ["/tmp/OpenListSyncFolder"]).valid)
    }

    @Test("Per-storage read-only protection accurately guards mount subpaths")
    func readOnlyStorageProtection() {
        let site = SiteProfile(name: "NAS", baseURLString: "http://127.0.0.1:5244", readOnlyStoragePaths: ["/archive"])
        #expect(site.isPathProtectedReadOnly("/archive"))
        #expect(site.isPathProtectedReadOnly("/archive/2026/photo.jpg"))
        #expect(!site.isPathProtectedReadOnly("/work/doc.txt"))
    }

    @Test("Persistent encrypted credential vault survives restarts without Apple Developer signing")
    func persistentCredentialVault() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("vault-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let container = SharedContainer(rootURL: tmp)
        let store1 = KeychainStore(service: "test.openlistdrive.\(UUID().uuidString)", container: container)
        let siteID = UUID()
        try store1.save(SiteCredentials(password: "MySecret#2026", token: "jwt-123"), for: siteID)

        // New instance simulates app relaunch
        let store2 = KeychainStore(service: store1.service, container: container)
        let loaded = try store2.load(for: siteID)
        #expect(loaded?.password == "MySecret#2026")
        #expect(loaded?.token == "jwt-123")
        try store2.delete(for: siteID)
    }

    @Test("MediaSidecarMatcher pairs same-stem video + NFO + poster and auto-hides matched sidecars")
    func mediaSidecarMatcher() {
        let items: [RemoteFileItem] = [
            RemoteFileItem(name: "Inception.mkv", path: "/movies/Inception.mkv", size: 4_000_000_000, isDir: false, modified: nil, created: nil),
            RemoteFileItem(name: "Inception.nfo", path: "/movies/Inception.nfo", size: 2048, isDir: false, modified: nil, created: nil),
            RemoteFileItem(name: "Inception-poster.jpg", path: "/movies/Inception-poster.jpg", size: 180_000, isDir: false, modified: nil, created: nil),
            RemoteFileItem(name: "OrphanVideo.mp4", path: "/movies/OrphanVideo.mp4", size: 500_000_000, isDir: false, modified: nil, created: nil),
            RemoteFileItem(name: "OrphanVideo.nfo", path: "/movies/OrphanVideo.nfo", size: 1024, isDir: false, modified: nil, created: nil),
            RemoteFileItem(name: "Vacation.jpg", path: "/movies/Vacation.jpg", size: 240_000, isDir: false, modified: nil, created: nil)
        ]

        let result = MediaSidecarMatcher.analyze(items, enabled: true, hideMatchedSidecars: true)
        // Inception has BOTH .nfo and poster -> paired & hidden
        #expect(result.poster(forVideoPath: "/movies/Inception.mkv")?.name == "Inception-poster.jpg")
        #expect(result.nfo(forVideoPath: "/movies/Inception.mkv")?.name == "Inception.nfo")
        #expect(result.hiddenCount == 2)
        #expect(result.visibleItems.map(\.name) == ["Inception.mkv", "OrphanVideo.mp4", "OrphanVideo.nfo", "Vacation.jpg"])

        // When revealing hidden sidecars, poster mapping remains active while all files are visible
        let revealed = MediaSidecarMatcher.analyze(items, enabled: true, hideMatchedSidecars: false)
        #expect(revealed.poster(forVideoPath: "/movies/Inception.mkv")?.name == "Inception-poster.jpg")
        #expect(revealed.visibleItems.count == items.count)

        // Single-video movie folder convention: Avatar.mkv + Avatar.nfo + poster.jpg
        let singleMovieDir: [RemoteFileItem] = [
            RemoteFileItem(name: "Avatar.mkv", path: "/movies/Avatar/Avatar.mkv", size: 8_000_000_000, isDir: false, modified: nil, created: nil),
            RemoteFileItem(name: "Avatar.nfo", path: "/movies/Avatar/Avatar.nfo", size: 3000, isDir: false, modified: nil, created: nil),
            RemoteFileItem(name: "poster.jpg", path: "/movies/Avatar/poster.jpg", size: 250_000, isDir: false, modified: nil, created: nil)
        ]
        let singleRes = MediaSidecarMatcher.analyze(singleMovieDir, enabled: true, hideMatchedSidecars: true)
        #expect(singleRes.poster(forVideoPath: "/movies/Avatar/Avatar.mkv")?.name == "poster.jpg")
        #expect(singleRes.visibleItems.map(\.name) == ["Avatar.mkv"])

        // Same-stem -thumb sidecar (both standalone and alongside -poster + .nfo!)
        let thumbItems: [RemoteFileItem] = [
            RemoteFileItem(name: "Episode01.mp4", path: "/tv/Episode01.mp4", size: 600_000_000, isDir: false, modified: nil, created: nil),
            RemoteFileItem(name: "Episode01-thumb.jpg", path: "/tv/Episode01-thumb.jpg", size: 80_000, isDir: false, modified: nil, created: nil),
            RemoteFileItem(name: "Episode02.mkv", path: "/tv/Episode02.mkv", size: 700_000_000, isDir: false, modified: nil, created: nil),
            RemoteFileItem(name: "Episode02.nfo", path: "/tv/Episode02.nfo", size: 2048, isDir: false, modified: nil, created: nil),
            RemoteFileItem(name: "Episode02-poster.jpg", path: "/tv/Episode02-poster.jpg", size: 120_000, isDir: false, modified: nil, created: nil),
            RemoteFileItem(name: "Episode02-thumb.jpg", path: "/tv/Episode02-thumb.jpg", size: 60_000, isDir: false, modified: nil, created: nil),
            // Camera roll safety: plain IMG.MOV + IMG.JPG without .nfo or -thumb MUST remain visible
            RemoteFileItem(name: "IMG_001.MOV", path: "/tv/IMG_001.MOV", size: 15_000_000, isDir: false, modified: nil, created: nil),
            RemoteFileItem(name: "IMG_001.JPG", path: "/tv/IMG_001.JPG", size: 3_000_000, isDir: false, modified: nil, created: nil)
        ]
        let thumbRes = MediaSidecarMatcher.analyze(thumbItems, enabled: true, hideMatchedSidecars: true)
        #expect(thumbRes.poster(forVideoPath: "/tv/Episode01.mp4")?.name == "Episode01-thumb.jpg")
        #expect(thumbRes.poster(forVideoPath: "/tv/Episode02.mkv")?.name == "Episode02-poster.jpg")
        #expect(thumbRes.hiddenCount == 4)
        #expect(thumbRes.visibleItems.map(\.name) == ["Episode01.mp4", "Episode02.mkv", "IMG_001.MOV", "IMG_001.JPG"])
    }

    @Test("SQLite local directory index caches listings, searches offline, and locates folder posters with zero network calls")
    func localDirectoryIndex() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("dir-idx-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let db = try MetadataDatabase(databaseURL: tmp)
        let siteID = UUID()

        let movieListing = DirectoryListing(
            path: "/Movies/Dune",
            items: [
                RemoteFileItem(name: "Dune.mkv", path: "/Movies/Dune/Dune.mkv", size: 9_000_000_000, isDir: false, modified: Date(), created: nil),
                RemoteFileItem(name: "poster.jpg", path: "/Movies/Dune/poster.jpg", size: 150_000, isDir: false, modified: Date(), created: nil)
            ],
            total: 2,
            provider: "Local",
            canWrite: true
        )
        try await db.saveDirectoryListing(siteID: siteID, dirPath: "/Movies/Dune", listing: movieListing)

        let cached = try await db.fetchCachedDirectoryListing(siteID: siteID, dirPath: "/Movies/Dune")
        #expect(cached?.listing.items.count == 2)
        #expect(cached?.listing.provider == "Local")

        let hits = try await db.searchLocalIndex(siteID: siteID, parentPath: "/Movies", keywords: "Dune")
        #expect(hits.contains { $0.name == "Dune.mkv" })

        let folderPoster = try await db.findFolderPosterInIndex(siteID: siteID, folderPath: "/Movies/Dune")
        #expect(folderPoster?.name == "poster.jpg")

        let stats = try await db.localIndexStats(siteID: siteID)
        #expect(stats.directoryCount == 1)
        #expect(stats.itemCount == 2)

        try await db.clearLocalIndex(siteID: siteID)
        let emptyStats = try await db.localIndexStats(siteID: siteID)
        #expect(emptyStats.directoryCount == 0)
    }
}
