import Foundation
import OpenListCore
import OpenListSDK
import OpenListService
import Testing

@Suite("OpenListSDK Live Integration Tests")
struct OpenListSDKTests {
    static var openListBinaryURL: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Vendor/openlist/openlist")
    }

    @Test("Error classification strictly separates notFound from network/server errors and auth expiry")
    func errorClassification() {
        let nf = OpenListError.fromAPIResponse(code: 500, message: "failed to get obj: object not found")
        #expect(nf.isConfirmedNotFound)
        #expect(!nf.isNetworkOrTransient)

        let generic500 = OpenListError.fromAPIResponse(code: 500, message: "upstream rate limit exceeded")
        #expect(!generic500.isConfirmedNotFound)
        #expect(generic500.isNetworkOrTransient)

        let auth = OpenListError.fromAPIResponse(code: 401, message: "token is expired")
        #expect(auth.isAuthFailure)

        let exists = OpenListError.fromAPIResponse(code: 403, message: "file [foo.txt] exists")
        if case .alreadyExists = exists { } else { Issue.record("Expected alreadyExists") }
    }

    @Test("RFC3339 parser handles OpenList nanosecond timestamps")
    func dateParser() {
        #expect(OpenListDateParser.parse("2026-12-16T01:28:29.11337091+08:00") != nil)
    }

    @Test("Live OpenList v4.2.10 CRUD, 127.0.0.1 binding, and 2MB streaming upload/download")
    func liveOpenListCRUDAndStreaming() async throws {
        guard FileManager.default.isExecutableFile(atPath: Self.openListBinaryURL.path) else {
            return
        }

        let tmpRoot = FileManager.default.temporaryDirectory.appendingPathComponent("olsdk-live-\(UUID().uuidString)")
        let dataDir = tmpRoot.appendingPathComponent("data", isDirectory: true)
        let mountDir = tmpRoot.appendingPathComponent("mount", isDirectory: true)
        try FileManager.default.createDirectory(at: dataDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: mountDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpRoot) }

        let port = Int.random(in: 25100...25800)
        let container = SharedContainer(rootURL: tmpRoot.appendingPathComponent("container"))
        let svc = OpenListProcessManager(container: container, customBinaryURL: Self.openListBinaryURL, dataDirectoryURL: dataDir)

        do {
            try await svc.start(port: port, allowLAN: false, initialAdminPassword: "SDKTest#Password1")
        } catch {
            if ProcessInfo.processInfo.environment["OPENLIST_REQUIRE_LIVE"] == "1" {
                throw error
            }
            return
        }

        do {
            let snap = svc.configManager.readSnapshot()
            #expect(snap?.address == "127.0.0.1")
            #expect(snap?.httpPort == port)

            let client = OpenListClient(baseURL: URL(string: "http://127.0.0.1:\(port)")!)
            #expect(await client.ping())

            let token = try await client.login(username: "admin", password: "SDKTest#Password1")
            #expect(!token.isEmpty)

            let me = try await client.me()
            #expect(me.username == "admin")
            #expect(me.isAdmin)

            let storageID = try await client.createLocalStorage(mountPath: "/drive", rootFolderPath: mountDir.path, remark: "SDK Test")
            #expect(storageID > 0)

            let storages = try await client.listStorages()
            #expect(storages.contains { $0.mountPath == "/drive" && $0.driver == "Local" })

            // Verify native OpenList driver schema registry loads 80+ drivers
            let drivers = try await client.fetchDriverSchemas()
            #expect(drivers.count >= 80)
            #expect(drivers["Local"] != nil)

            try await client.mkdir(path: "/drive/Projects")

            let uploadSrc = tmpRoot.appendingPathComponent("payload.bin")
            let payload = Data(repeating: 0x5A, count: 2 * 1024 * 1024)
            try payload.write(to: uploadSrc)

            let uploaded = try await client.uploadFileStream(
                localFileURL: uploadSrc,
                remotePath: "/drive/Projects/payload.bin",
                asTask: false,
                verifyChecksum: true
            )
            #expect(uploaded.size == Int64(payload.count))

            let dlDst = tmpRoot.appendingPathComponent("downloaded.bin")
            let downloaded = try await client.downloadFileStream(
                remotePath: "/drive/Projects/payload.bin",
                destinationURL: dlDst
            )
            #expect(downloaded.size == Int64(payload.count))
            #expect(try Data(contentsOf: dlDst) == payload)

            try await client.rename(path: "/drive/Projects/payload.bin", newName: "renamed.bin")
            let renamedMeta = try await client.getItem(path: "/drive/Projects/renamed.bin")
            #expect(renamedMeta.name == "renamed.bin")

            try await client.move(srcDir: "/drive/Projects", dstDir: "/drive", names: ["renamed.bin"])
            let movedMeta = try await client.getItem(path: "/drive/renamed.bin")
            #expect(movedMeta.size == Int64(payload.count))

            try await client.remove(dir: "/drive", names: ["renamed.bin"])
            do {
                _ = try await client.getItem(path: "/drive/renamed.bin")
                Issue.record("Expected notFound after removal")
            } catch let err as OpenListError {
                #expect(err.isConfirmedNotFound)
            }
            await svc.stop()
        } catch {
            await svc.stop()
            throw error
        }
    }
}
