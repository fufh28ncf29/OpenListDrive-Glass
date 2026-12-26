import CFNetwork
import Foundation

/// macOS client & watchdog supervisor for the unified local Go backend (`engine-go` / `glass-engine`).
/// Starts bundled `Contents/Resources/Binaries/glass-engine` on 127.0.0.1 with ephemeral bearer-token auth
/// and exponential-backoff crash recovery (up to 5 restarts).
public actor GlassEngineClient {
    public static let shared = GlassEngineClient()

    public struct LyricLineDTO: Sendable, Codable {
        public let time_ms: Int64
        public let text: String
        public let translation: String?
    }

    public struct LyricsResultDTO: Sendable, Codable {
        public let source: String
        public let lines: [LyricLineDTO]?
    }

    private var process: Process?
    private var lastDataDir: URL?
    private var stopping = false
    private var restartAttempts = 0
    private let maxRestarts = 5
    public private(set) var port: Int = 0
    public private(set) var token: String = ""
    public let deviceID: String = "mac-\(Host.current().localizedName ?? "apple")"

    public var isRunning: Bool { (process?.isRunning ?? false) && port > 0 }
    public var baseURL: String { port > 0 ? "http://127.0.0.1:\(port)" : "" }

    public func ensureStarted(dataDirectory: URL) async -> Bool {
        if isRunning { return true }
        if stopping { return false }
        lastDataDir = dataDirectory
        guard let bin = findEngineBinary() else { return false }

        let proc = Process()
        proc.executableURL = bin
        proc.arguments = ["--data", dataDirectory.path, "--port", "0", "--device", deviceID]
        // Inherit macOS System Proxy settings (Clash/Surge/Shadowrocket) so engine-go can reach TMDB/Bangumi/LRCLIB!
        if let proxyDict = CFNetworkCopySystemProxySettings()?.takeRetainedValue() as? [String: Any] {
            var env = ProcessInfo.processInfo.environment
            var proxyURL: String?
            if (proxyDict["HTTPSEnable"] as? Int) == 1,
               let host = proxyDict["HTTPSProxy"] as? String, !host.isEmpty,
               let portNum = proxyDict["HTTPSPort"] as? Int, portNum > 0 {
                proxyURL = "http://\(host):\(portNum)"
            } else if (proxyDict["HTTPEnable"] as? Int) == 1,
                      let host = proxyDict["HTTPProxy"] as? String, !host.isEmpty,
                      let portNum = proxyDict["HTTPPort"] as? Int, portNum > 0 {
                proxyURL = "http://\(host):\(portNum)"
            } else if (proxyDict["SOCKSEnable"] as? Int) == 1,
                      let host = proxyDict["SOCKSProxy"] as? String, !host.isEmpty,
                      let portNum = proxyDict["SOCKSPort"] as? Int, portNum > 0 {
                proxyURL = "socks5://\(host):\(portNum)"
            }
            if let p = proxyURL {
                env["HTTPS_PROXY"] = p
                env["HTTP_PROXY"] = p
                env["NO_PROXY"] = "127.0.0.1,localhost,::1,10.0.0.0/8,172.16.0.0/12,192.168.0.0/16"
                proc.environment = env
            }
        }
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice
        proc.terminationHandler = { _ in
            Task { await GlassEngineClient.shared.handleUnexpectedExit() }
        }
        do {
            try proc.run()
        } catch {
            return false
        }

        let handle = pipe.fileHandleForReading
        let deadline = Date().addingTimeInterval(5.0)
        var buffer = ""
        while proc.isRunning && Date() < deadline {
            let chunk = handle.availableData
            if chunk.isEmpty { break }
            if let str = String(data: chunk, encoding: .utf8) {
                buffer += str
                if let range = buffer.range(of: "\n") {
                    let line = String(buffer[..<range.lowerBound])
                    if line.hasPrefix("READY ") {
                        for part in line.split(separator: " ") {
                            if part.hasPrefix("port="), let p = Int(part.dropFirst(5)) { port = p }
                            else if part.hasPrefix("token=") { token = String(part.dropFirst(6)) }
                        }
                        if port > 0 {
                            process = proc
                            restartAttempts = 0
                            return true
                        }
                    }
                    break
                }
            }
        }
        proc.terminate()
        return false
    }

    private func handleUnexpectedExit() async {
        guard !stopping, let dir = lastDataDir else { return }
        port = 0
        process = nil
        restartAttempts += 1
        guard restartAttempts <= maxRestarts else { return }
        let backoffSec = min(15.0, 0.5 * pow(2.0, Double(restartAttempts - 1)))
        try? await Task.sleep(nanoseconds: UInt64(backoffSec * 1_000_000_000))
        if !stopping {
            _ = await ensureStarted(dataDirectory: dir)
        }
    }

    public func stop() {
        stopping = true
        process?.terminationHandler = nil
        process?.terminate()
        process = nil
        port = 0
    }

    private func findEngineBinary() -> URL? {
        if let res = Bundle.main.resourceURL?.appendingPathComponent("Binaries/glass-engine"),
           FileManager.default.isExecutableFile(atPath: res.path) {
            return res
        }
        return nil
    }

    public func fetchOnlineLyrics(artist: String, title: String, fileName: String, dataDirectory: URL) async -> LyricsResultDTO? {
        guard await ensureStarted(dataDirectory: dataDirectory), !baseURL.isEmpty else { return nil }
        var comps = URLComponents(string: baseURL + "/v1/music/lyrics")
        comps?.queryItems = [
            URLQueryItem(name: "artist", value: artist),
            URLQueryItem(name: "title", value: title),
            URLQueryItem(name: "filename", value: fileName),
            URLQueryItem(name: "netease", value: "1")
        ]
        guard let url = comps?.url else { return nil }
        var req = URLRequest(url: url)
        if !token.isEmpty { req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return try? JSONDecoder().decode(LyricsResultDTO.self, from: data)
    }

    public func bootstrapApp(_ body: Data) async -> Bool {
        guard isRunning, !baseURL.isEmpty, let url = URL(string: baseURL + "/v1/app/bootstrap") else { return false }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 30
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if !token.isEmpty { req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        req.httpBody = body
        guard let (_, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200 else { return false }
        return true
    }

    public func pushAppHostState(_ body: Data) async {
        guard isRunning, !baseURL.isEmpty, let url = URL(string: baseURL + "/v1/app/host-state") else { return }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 8
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if !token.isEmpty { req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        req.httpBody = body
        _ = try? await URLSession.shared.data(for: req)
    }

    public func exportConfigBundleData() async -> Data? {
        guard isRunning, !baseURL.isEmpty, let url = URL(string: baseURL + "/v1/config/export") else { return nil }
        var req = URLRequest(url: url)
        if !token.isEmpty { req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return data
    }

    public func importConfigBundleData(_ body: Data) async -> Bool {
        guard isRunning, !baseURL.isEmpty, let url = URL(string: baseURL + "/v1/config/import") else { return false }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if !token.isEmpty { req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        req.httpBody = body
        guard let (_, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200 else { return false }
        return true
    }
}
