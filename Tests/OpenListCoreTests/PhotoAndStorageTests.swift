import Foundation
import Testing
@testable import OpenListCore

@Suite("Cloud Photos SQLite Store & 4-Part Local Storage Breakdown")
struct PhotoAndStorageTests {
    @Test("MetadataDatabase persists photo sources, assets in chronological order, favorites, and source cascade delete")
    func photoSourcesAndAssetsRoundTrip() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("old-photos-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let db = try MetadataDatabase(databaseURL: tmp.appendingPathComponent("meta.sqlite"))
        let siteID = UUID()
        let src = PhotoSourceConfig(siteID: siteID, remotePath: "/crypt_yidong/Photos", title: "群晖备份相册")
        try await db.savePhotoSource(src)

        let sources = try await db.fetchPhotoSources(siteID: siteID)
        #expect(sources.count == 1)
        #expect(sources[0].title == "群晖备份相册")

        let d1 = Date(timeIntervalSince1970: 1_750_000_000)
        let d2 = Date(timeIntervalSince1970: 1_760_000_000)
        let a1 = PhotoAsset(
            siteID: siteID,
            sourceID: src.id,
            remotePath: "/crypt_yidong/Photos/2025/IMG_0001.HEIC",
            parentDir: "/crypt_yidong/Photos/2025",
            name: "IMG_0001.HEIC",
            size: 3_200_000,
            mediaType: .livePhoto,
            takenAt: d1,
            width: 4032,
            height: 3024,
            cameraMake: "Apple",
            cameraModel: "iPhone 16 Pro",
            lensModel: "24mm f/1.78",
            focalLength: "24 mm",
            aperture: "f/1.8",
            iso: 64,
            shutterSpeed: "1/500 s",
            gpsLatitude: 31.2304,
            gpsLongitude: 121.4737,
            pairedVideoPath: "/crypt_yidong/Photos/2025/IMG_0001.MOV",
            thumbCacheKey: "abc123"
        )
        let a2 = PhotoAsset(
            siteID: siteID,
            sourceID: src.id,
            remotePath: "/crypt_yidong/Photos/2026/VID_0002.MP4",
            parentDir: "/crypt_yidong/Photos/2026",
            name: "VID_0002.MP4",
            size: 48_000_000,
            mediaType: .video,
            takenAt: d2,
            thumbCacheKey: "def456"
        )
        try await db.upsertPhotoAssets([a1, a2])

        let fetched = try await db.fetchPhotoAssets(siteID: siteID)
        #expect(fetched.count == 2)
        // Newest takenAt MUST come first!
        #expect(fetched[0].name == "VID_0002.MP4")
        #expect(fetched[1].name == "IMG_0001.HEIC")
        #expect(fetched[1].mediaType == .livePhoto)
        #expect(fetched[1].cameraSummary == "Apple iPhone 16 Pro")
        #expect(fetched[1].hasGPS)

        let updated = RemoteFileItem(name: a1.name, path: a1.remotePath, parentPath: a1.parentDir,
            size: a1.size, isDir: false, modified: nil, created: nil, sign: "", thumb: "current",
            fileType: 0, hashInfo: [:], provider: "test", rawURL: nil, canWrite: false)
        let listing = DirectoryListing(path: a1.parentDir, items: [updated], total: 1, provider: "test", canWrite: false)
        try await db.saveDirectoryListing(siteID: UUID(), dirPath: a1.parentDir, listing: listing)
        let isolated = try await db.fetchPhotoAssets(siteID: siteID, sourceID: src.id)
        #expect(isolated[1].remoteThumbURL == nil)
        try await db.saveDirectoryListing(siteID: siteID, dirPath: a1.parentDir, listing: listing)
        let joined = try await db.fetchPhotoAssets(siteID: siteID, sourceID: src.id)
        #expect(joined[1].remoteThumbURL == "current")
        #expect(joined[1].provider == "test")

        let favAfter = try await db.togglePhotoFavorite(id: a1.id)
        #expect(favAfter == true)
        let count = try await db.updatePhotoSourceScanStats(sourceID: src.id, scannedAt: Date())
        #expect(count == 2)

        try await db.deletePhotoSource(id: src.id)
        #expect(try await db.fetchPhotoSources(siteID: siteID).isEmpty)
        #expect(try await db.fetchPhotoAssets(siteID: siteID).isEmpty)
    }

    @Test("SharedContainer computes accurate 4-part local storage breakdown")
    func storageBreakdownCalculatesAllFourBuckets() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("old-storage-test-\(UUID().uuidString)", isDirectory: true)
        let container = SharedContainer(rootURL: tmp)
        defer { try? FileManager.default.removeItem(at: tmp) }

        try Data(repeating: 0xAA, count: 4096).write(to: container.databaseURL)
        try Data(repeating: 0xBB, count: 8192).write(to: container.rcloneVfsCacheURL.appendingPathComponent("chunk.bin"))
        try Data(repeating: 0xCC, count: 2048).write(to: container.photoThumbsDirectoryURL.appendingPathComponent("thumb.jpg"))
        let siteID = UUID()
        container.ensureSiteDirectories(for: siteID)
        try Data(repeating: 0xDD, count: 1024).write(to: container.siteCacheURL(for: siteID).appendingPathComponent("offline.dat"))

        let b = container.computeStorageBreakdown()
        #expect(b.indexDatabaseBytes >= 4096)
        #expect(b.rcloneVfsCacheBytes >= 8192)
        #expect(b.mediaAndPhotoThumbBytes >= 2048)
        #expect(b.syncFileCacheBytes >= 1024)
        #expect(b.totalBytes == b.indexDatabaseBytes + b.rcloneVfsCacheBytes + b.mediaAndPhotoThumbBytes + b.syncFileCacheBytes)
    }
}
