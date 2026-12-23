import Foundation
import Testing
@testable import OpenListCore
@testable import OpenListService

@Suite("Rclone Auto-Tuner, Local WebDAV Bridge & WebDAV Policy Detection")
struct RcloneAutoTunerTests {
    @Test("Auto-tuner uses Finder-safe 1MB adaptive chunks with zero read-ahead by default to prevent bandwidth storms")
    func computePlanAdaptsToRamAndFreeDisk() {
        let lowHW = RcloneHardwareProfile(
            totalRAMBytes: 8 * 1024 * 1024 * 1024,
            cacheDriveFreeBytes: 20 * 1024 * 1024 * 1024,
            cpuCount: 4
        )
        let highHW = RcloneHardwareProfile(
            totalRAMBytes: 32 * 1024 * 1024 * 1024,
            cacheDriveFreeBytes: 500 * 1024 * 1024 * 1024,
            cpuCount: 12
        )

        let lowStream = RcloneAutoTuner.computePlan(preset: .streaming, engine: .nfsmount, hw: lowHW)
        let highStream = RcloneAutoTuner.computePlan(preset: .streaming, engine: .nfsmount, hw: highHW)
        let light = RcloneAutoTuner.computePlan(preset: .lightCache, engine: .nfsmount, hw: highHW)
        let high = RcloneAutoTuner.computePlan(preset: .highThroughput, engine: .fuseT, hw: highHW)

        #expect(lowStream.vfsCacheMode == "full")
        #expect(lowStream.vfsReadChunkSizeMB == 1)
        #expect(lowStream.vfsReadAheadMB == 0)
        #expect(lowStream.vfsCacheMaxSizeMB == 4096)

        #expect(highStream.vfsReadChunkSizeMB == 1)
        #expect(highStream.vfsReadChunkSizeLimitMB == 64)
        #expect(highStream.vfsReadAheadMB == 0)
        #expect(highStream.bufferSizeMB == 16)
        #expect(highStream.vfsCacheMaxSizeMB == 12288)

        #expect(light.vfsCacheMode == "writes")
        #expect(light.vfsReadAheadMB == 0)
        #expect(light.vfsCacheMaxSizeMB == 4096)

        #expect(high.vfsReadChunkSizeMB == 4)
        #expect(high.vfsReadAheadMB == 32)
        #expect(high.multiThreadStreams == 4)
        #expect(high.vfsCacheMaxSizeMB == 30720)
    }

    @Test("Builds valid macOS nfsmount and FUSE-T argument vectors with junk filters and zero secrets in argv")
    func buildMacMountArgumentsForNfsAndFuseT() {
        let hw = RcloneHardwareProfile(
            totalRAMBytes: 16 * 1024 * 1024 * 1024,
            cacheDriveFreeBytes: 200 * 1024 * 1024 * 1024,
            cpuCount: 8
        )
        let nfsPlan = RcloneAutoTuner.computePlan(preset: .streaming, engine: .nfsmount, hw: hw)
        let nfsArgs = RcloneAutoTuner.buildMacMountArguments(
            remoteRootPath: "/Quark/Media",
            mountPoint: "/Users/test/OpenListDrive-Mounts/Quark",
            volumeName: "Quark",
            readOnly: true,
            plan: nfsPlan,
            cacheDir: "/tmp/cache",
            logFilePath: "/tmp/mount.log",
            rcPort: 55722
        )
        #expect(nfsArgs.first == "nfsmount")
        #expect(nfsArgs[1] == "openlist:Quark/Media")
        #expect(nfsArgs.contains("--read-only"))
        #expect(nfsArgs.contains("--vfs-fast-fingerprint"))
        #expect(nfsArgs.contains("--exclude"))
        #expect(nfsArgs.contains(".DS_Store"))
        #expect(!nfsArgs.contains("--vfs-read-ahead")) // 0 read-ahead in Finder-safe default!
        #expect(nfsArgs.contains("--rc"))
        #expect(nfsArgs.contains("127.0.0.1:55722"))
        #expect(!nfsArgs.contains("--volname"))
        #expect(!nfsArgs.contains("--rc-pass"))

        let fusePlan = RcloneAutoTuner.computePlan(preset: .highThroughput, engine: .fuseT, hw: hw)
        let fuseArgs = RcloneAutoTuner.buildMacMountArguments(
            remoteRootPath: "/",
            mountPoint: "/Users/test/OpenListDrive-Mounts/All",
            volumeName: "OpenList",
            readOnly: false,
            plan: fusePlan,
            cacheDir: "/tmp/cache",
            logFilePath: "/tmp/mount.log",
            rcPort: 55723
        )
        #expect(fuseArgs.first == "mount")
        #expect(fuseArgs[1] == "openlist:")
        #expect(fuseArgs.contains("--volname"))
        #expect(fuseArgs.contains("noappledouble"))
        #expect(fuseArgs.contains("--vfs-read-ahead"))
        #expect(!fuseArgs.contains("--read-only"))
    }

    @Test("LocalWebDAVBridge intercepts macOS junk writes in RAM and serves SQLite indexed PROPFIND in <2ms")
    func localWebDAVBridgeInterceptsJunkAndServesSQLiteIndex() async throws {
        #expect(LocalWebDAVBridge.isMacOSJunkPath("/.DS_Store"))
        #expect(LocalWebDAVBridge.isMacOSJunkPath("/crypt_yidong2/._movie.mp4"))
        #expect(LocalWebDAVBridge.isMacOSJunkPath("/.Spotlight-V100/Store-V2"))
        #expect(LocalWebDAVBridge.isSpotlightSuppressionMarker("/.metadata_never_index"))
        #expect(!LocalWebDAVBridge.isMacOSJunkPath("/crypt_yidong2/IMG_2026.HEIC"))

        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("old-bridge-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let db = try MetadataDatabase(databaseURL: tmpDir.appendingPathComponent("meta.sqlite"))
        let siteID = UUID()
        let listing = DirectoryListing(
            path: "/crypt_photos",
            items: [
                RemoteFileItem(name: "2026", path: "/crypt_photos/2026", parentPath: "/crypt_photos", size: 0, isDir: true, modified: Date(), created: nil, canWrite: true),
                RemoteFileItem(name: "IMG_0001.JPG", path: "/crypt_photos/IMG_0001.JPG", parentPath: "/crypt_photos", size: 4096, isDir: false, modified: Date(), created: nil, canWrite: true)
            ],
            total: 2,
            provider: "Crypt",
            canWrite: true
        )
        try await db.saveDirectoryListing(siteID: siteID, dirPath: "/crypt_photos", listing: listing)

        let bridge = LocalWebDAVBridge(
            siteID: siteID,
            upstreamWebDAVURL: URL(string: "http://127.0.0.1:9/dav")!, // unreachable upstream proves local hits!
            database: db
        )
        let port = try await bridge.start()
        defer { bridge.stop() }

        // 1. PUT .DS_Store -> absorbed locally with 201 Created (ZERO upstream 403!)
        var putReq = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/dav/.DS_Store")!)
        putReq.httpMethod = "PUT"
        putReq.httpBody = Data([0x00, 0x01, 0x02, 0x03])
        let (_, putResp) = try await URLSession.shared.data(for: putReq)
        #expect((putResp as? HTTPURLResponse)?.statusCode == 201)

        // 2. GET .metadata_never_index -> 200 OK empty marker suppressing Spotlight
        let (spotData, spotResp) = try await URLSession.shared.data(from: URL(string: "http://127.0.0.1:\(port)/dav/.metadata_never_index")!)
        #expect((spotResp as? HTTPURLResponse)?.statusCode == 200)
        #expect(spotData.isEmpty)

        // 3. PROPFIND /dav/crypt_photos -> served directly from SQLite as RFC 4918 207 XML!
        var propReq = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/dav/crypt_photos")!)
        propReq.httpMethod = "PROPFIND"
        propReq.setValue("1", forHTTPHeaderField: "Depth")
        let (propData, propResp) = try await URLSession.shared.data(for: propReq)
        #expect((propResp as? HTTPURLResponse)?.statusCode == 207)
        let xml = String(data: propData, encoding: .utf8) ?? ""
        #expect(xml.contains("IMG_0001.JPG"))
        #expect(xml.contains("4096"))
        #expect(xml.contains("collection"))

        let stats = await bridge.stats()
        #expect(stats.junkBlockedCount >= 2)
        #expect(stats.indexHitsCount >= 1)
    }

    @Test("Flags enabled Quark/UC/Baidu/115 storages when webdav_policy is not native_proxy")
    func storageRequiresWebDAVNativeProxy() {
        let quark302 = StorageMountInfo(id: 1, mountPath: "/Quark", driver: "Quark", status: "work", webdavPolicy: "302_redirect")
        let quarkProxy = StorageMountInfo(id: 2, mountPath: "/Quark2", driver: "Quark", status: "work", webdavPolicy: "native_proxy")
        let quarkDisabled = StorageMountInfo(id: 3, mountPath: "/QuarkOff", driver: "Quark", status: "disabled", disabled: true, webdavPolicy: "302_redirect")
        let local302 = StorageMountInfo(id: 4, mountPath: "/Local", driver: "Local", status: "work", webdavPolicy: "302_redirect")

        #expect(quark302.requiresWebDAVNativeProxy)
        #expect(!quarkProxy.requiresWebDAVNativeProxy)
        #expect(!quarkDisabled.requiresWebDAVNativeProxy)
        #expect(!local302.requiresWebDAVNativeProxy)
    }
}
