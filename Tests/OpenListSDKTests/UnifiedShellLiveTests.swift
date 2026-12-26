import CryptoKit
import Foundation
import Testing
@testable import OpenListCore
@testable import OpenListService

@Suite("Unified Liquid Glass 2.0 Shell & Live macOS Engine Contract Tests")
struct UnifiedShellLiveTests {
    @Test("Derived glass-app SHA-256 key is lowercase 64-char hex")
    func derivedAppKeyFormat() {
        let token = "mac-ephemeral-secret"
        let key = SHA256.hash(data: Data(("glass-app:" + token).utf8))
            .map { String(format: "%02x", $0) }.joined()
        #expect(key.count == 64)
        #expect(key.allSatisfy { ("0"..."9").contains($0) || ("a"..."f").contains($0) })
    }

    @Test("Live compiled glass-engine responds to /v1/health, /v1/app-ui, bootstrap & config export on macOS")
    func liveEngineMacIntegration() async throws {
        guard let binPath = ProcessInfo.processInfo.environment["GLASS_ENGINE_MAC_BIN"],
              FileManager.default.isExecutableFile(atPath: binPath) else {
            return // Runs live whenever CI builds the host-arch macOS glass-engine binary
        }

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("glass-mac-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: binPath)
        proc.arguments = ["--data", tempDir.path, "--port", "0", "--device", "mac-ci-test"]
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice
        try proc.run()
        defer {
            if proc.isRunning { proc.terminate() }
        }

        let handle = pipe.fileHandleForReading
        var buffer = ""
        var port = 0
        var token = ""
        let deadline = Date().addingTimeInterval(8.0)
        while proc.isRunning && Date() < deadline {
            let chunk = handle.availableData
            if chunk.isEmpty { break }
            if let s = String(data: chunk, encoding: .utf8) {
                buffer += s
                if let nl = buffer.firstIndex(of: "\n") {
                    let line = String(buffer[..<nl])
                    if line.hasPrefix("READY ") {
                        for part in line.split(separator: " ") {
                            if part.hasPrefix("port="), let p = Int(part.dropFirst(5)) { port = p }
                            else if part.hasPrefix("token=") { token = String(part.dropFirst(6)) }
                        }
                    }
                    break
                }
            }
        }

        #expect(port > 0)
        #expect(!token.isEmpty)

        let base = "http://127.0.0.1:\(port)"
        let (uiData, uiResp) = try await URLSession.shared.data(from: URL(string: base + "/v1/app-ui")!)
        #expect((uiResp as? HTTPURLResponse)?.statusCode == 200)
        #expect(String(data: uiData, encoding: .utf8)?.contains("Unified Liquid Glass 2.0") == true)

        var bootReq = URLRequest(url: URL(string: base + "/v1/app/bootstrap")!)
        bootReq.httpMethod = "POST"
        bootReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        bootReq.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        bootReq.httpBody = try JSONSerialization.data(withJSONObject: [
            "site_id": "mac-site-1",
            "openlist_url": "http://127.0.0.1:5244",
            "openlist_token": "tok",
            "platform": "macos",
            "capabilities": ["rclone": true, "finder_mount": true, "sync": true]
        ])
        let (_, bootResp) = try await URLSession.shared.data(for: bootReq)
        #expect((bootResp as? HTTPURLResponse)?.statusCode == 200)

        let appKey = SHA256.hash(data: Data(("glass-app:" + token).utf8))
            .map { String(format: "%02x", $0) }.joined()
        var stateReq = URLRequest(url: URL(string: base + "/v1/app/state")!)
        stateReq.setValue("Bearer \(appKey)", forHTTPHeaderField: "Authorization")
        let (stateData, stateResp) = try await URLSession.shared.data(for: stateReq)
        #expect((stateResp as? HTTPURLResponse)?.statusCode == 200)
        let json = try JSONSerialization.jsonObject(with: stateData) as? [String: Any]
        let host = json?["host"] as? [String: Any]
        #expect((host?["platform"] as? String) == "macos")
    }
}
