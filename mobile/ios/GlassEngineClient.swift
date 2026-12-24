import Foundation

/// Thin iOS / iPadOS / LiveContainer client for the unified Go backend (`engine-go/mobile`).
/// Connects to the in-process loopback server when active; cleanly falls back to direct multi-source lyrics (LRCLIB + NetEase).
final class MobileGlassEngineClient: @unchecked Sendable {
    static let shared = MobileGlassEngineClient()

    struct LyricLineDTO: Codable, Sendable {
        let time_ms: Int64
        let text: String
        let translation: String?
    }

    struct LyricsResultDTO: Codable, Sendable {
        let source: String
        let lines: [LyricLineDTO]?
    }

    var port: Int = 0
    var token: String = ""
    var isConnected: Bool { port > 0 }

    func fetchOnlineLyrics(artist: String, title: String, fileName: String) async -> LyricsResultDTO? {
        guard port > 0 else { return nil }
        var comps = URLComponents(string: "http://127.0.0.1:\(port)/v1/music/lyrics")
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
