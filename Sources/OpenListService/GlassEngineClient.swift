import Foundation

/// Thin macOS client & lifecycle supervisor for the unified Go backend (`engine-go` / `glass-engine`).
/// Starts bundled `Contents/Resources/Binaries/glass-engine` on 127.0.0.1 with bearer token auth.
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
    public private(set) var port: Int = 0
    public private(set) var token: String = ""

    public var isRunning: Bool { (process?.isRunning ?? false) && port > 0 }
    public var baseURL: String { port > 0 ? "http://127.0.0.1:\(port)" : "" }

    public func ensureStarted(dataDirectory: URL) async -> Bool {
        if isRunning { return true }
        guard let bin = findEngineBinary() else { return false }
        let proc = Process()
        proc.executableURL = bin
        proc.arguments = ["--data", dataDirectory.path, "--port", "0"]
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
        } catch {
            return false
        }
        let handle = pipe.fileHandleForReading
        let deadline = Date().addingTimeInterval(4.0)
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

    public func stop() {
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
}
