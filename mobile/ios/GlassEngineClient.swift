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

    func exportLibraryBundle(site: String) async -> [String: Any]? {
        guard port > 0, var parts = URLComponents(string: "http://127.0.0.1:\(port)/v1/config/export") else { return nil }
        parts.queryItems = [URLQueryItem(name: "format", value: "bundle"), URLQueryItem(name: "site_id", value: site)]
        parts.percentEncodedQuery = parts.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        guard let url = parts.url else { return nil }
        var request = URLRequest(url: url)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let bundle = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let engine = bundle["engine_data"] as? [String: Any], engine["scopes"] is [[String: Any]] else { return nil }
        return bundle
    }

    static func libraryImportPayload(_ root: [String: Any], site: String) -> [String: Any] {
        var body: [String: Any] = ["target_site_id": site]
        for key in ["engine_data", "scopes", "scraper", "photos"] { body[key] = root[key] }
        if body["engine_data"] == nil, (root["schema_version"] as? Int) == 2 { body["engine_data"] = root }
        return body
    }

    func importLibraryBundle(_ root: [String: Any], site: String) async -> Int? {
        guard port > 0, let url = URL(string: "http://127.0.0.1:\(port)/v1/config/import"),
              let body = try? JSONSerialization.data(withJSONObject: Self.libraryImportPayload(root, site: site)) else { return nil }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let result = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              result["ok"] as? Bool == true else { return nil }
        return result["imported_scopes"] as? Int
    }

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
