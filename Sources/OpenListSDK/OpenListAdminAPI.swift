import Foundation
import OpenListCore

/// Dynamic field specification returned by OpenList `GET /api/admin/driver/list` (94+ drivers).
public struct AdminFieldSpec: Codable, Hashable, Identifiable, Sendable {
    public var id: String { name }
    public let name: String
    public let type: String
    public let defaultValue: String
    public let options: [String]
    public let required: Bool
    public let help: String

    public init(
        name: String,
        type: String = "string",
        defaultValue: String = "",
        options: [String] = [],
        required: Bool = false,
        help: String = ""
    ) {
        self.name = name
        self.type = type
        self.defaultValue = defaultValue
        self.options = options
        self.required = required
        self.help = help
    }
}

public struct AdminDriverSchema: Sendable {
    public let name: String
    public let common: [AdminFieldSpec]
    public let additional: [AdminFieldSpec]

    public var allFields: [AdminFieldSpec] { common + additional }
    public var additionalKeySet: Set<String> { Set(additional.map(\.name)) }
}

/// Sendable JSON wrapper for raw OpenList admin records (storages, users, metas, settings).
public struct AdminJSONRecord: Identifiable, Sendable {
    public let id: String
    public let numericID: Int
    public let jsonData: Data

    public init(id: String, numericID: Int = 0, dictionary: [String: Any]) throws {
        self.id = id
        self.numericID = numericID
        self.jsonData = try JSONSerialization.data(withJSONObject: dictionary)
    }

    public func dictionary() -> [String: Any] {
        (try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any]) ?? [:]
    }

    public func string(_ key: String) -> String {
        dictionary()[key] as? String ?? ""
    }

    public func int(_ key: String) -> Int {
        dictionary()[key] as? Int ?? 0
    }

    public func bool(_ key: String) -> Bool {
        dictionary()[key] as? Bool ?? false
    }
}

public extension OpenListClient {
    /// Builds an OpenList proxy stream URL (`/p/<path>?force=1&d=1&sign=...`) suitable for
    /// AVPlayer video/audio playback, image thumbnails, and media previews.
    nonisolated func proxyStreamURL(for path: String, sign: String? = nil) -> URL? {
        let norm = OpenListPath.normalize(path)
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else { return nil }
        components.path = "/p" + norm
        var query = [
            URLQueryItem(name: "force", value: "1"),
            URLQueryItem(name: "d", value: "1")
        ]
        if let sign, !sign.isEmpty {
            query.append(URLQueryItem(name: "sign", value: sign))
        }
        components.queryItems = query
        components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return components.url
    }

    /// Fetches OpenList's full driver schema registry (`GET /api/admin/driver/list` — 94+ drivers).
    func fetchDriverSchemas() async throws -> [String: AdminDriverSchema] {
        let raw = try await rawAdminRequest(method: "GET", path: "/api/admin/driver/list", bodyData: nil)
        guard let dict = raw as? [String: Any] else {
            throw OpenListError.decodingError("无法解析驱动列表")
        }
        var result: [String: AdminDriverSchema] = [:]
        for (driverName, val) in dict {
            guard let info = val as? [String: Any] else { continue }
            let common = Self.parseFieldSpecs(info["common"] as? [[String: Any]] ?? [])
            let additional = Self.parseFieldSpecs(info["additional"] as? [[String: Any]] ?? [])
            result[driverName] = AdminDriverSchema(name: driverName, common: common, additional: additional)
        }
        return result
    }

    func fetchAdminRecords(route: String) async throws -> [AdminJSONRecord] {
        if route == "setting" {
            let raw = try await rawAdminRequest(method: "GET", path: "/api/admin/setting/list", bodyData: nil)
            guard let list = raw as? [[String: Any]] else { return [] }
            return list
                .filter { ($0["flag"] as? Int ?? 0) < 3 && ($0["key"] as? String) != "token" }
                .sorted { ($0["index"] as? Int ?? 0) < ($1["index"] as? Int ?? 0) }
                .compactMap { item in
                    let key = item["key"] as? String ?? UUID().uuidString
                    return try? AdminJSONRecord(id: key, numericID: 0, dictionary: item)
                }
        }

        var collected: [AdminJSONRecord] = []
        var page = 1
        while page <= 50 {
            let raw = try await rawAdminRequest(method: "GET", path: "/api/admin/\(route)/list?page=\(page)&per_page=100", bodyData: nil)
            guard let dict = raw as? [String: Any] else { break }
            let total = dict["total"] as? Int ?? 0
            let batch = dict["content"] as? [[String: Any]] ?? []
            for item in batch {
                let numID = item["id"] as? Int ?? 0
                if let rec = try? AdminJSONRecord(id: "\(route)-\(numID)", numericID: numID, dictionary: item) {
                    collected.append(rec)
                }
            }
            if batch.isEmpty || collected.count >= total { break }
            page += 1
        }
        return collected
    }

    func fetchAdminStorageDetail(id: Int) async throws -> AdminJSONRecord {
        let raw = try await rawAdminRequest(method: "GET", path: "/api/admin/storage/get?id=\(id)", bodyData: nil)
        guard let dict = raw as? [String: Any] else {
            throw OpenListError.decodingError("无法解析存储详情")
        }
        return try AdminJSONRecord(id: "storage-\(id)", numericID: id, dictionary: dict)
    }

    func saveAdminRecord(route: String, jsonData: Data, isCreating: Bool) async throws {
        if route == "setting" {
            _ = try await rawAdminRequest(method: "POST", path: "/api/admin/setting/save", bodyData: jsonData)
        } else {
            let action = isCreating ? "create" : "update"
            _ = try await rawAdminRequest(method: "POST", path: "/api/admin/\(route)/\(action)", bodyData: jsonData)
        }
    }

    func performAdminAction(route: String, action: String, id: Int) async throws {
        let empty = Data("{}".utf8)
        _ = try await rawAdminRequest(method: "POST", path: "/api/admin/\(route)/\(action)?id=\(id)", bodyData: empty)
    }

    /// Updates a storage's `webdav_policy` (e.g. `native_proxy`) without losing any driver configuration fields.
    func updateStorageWebDAVPolicy(id: Int, webdavPolicy: String, enableWebProxy: Bool? = nil) async throws {
        let detail = try await fetchAdminStorageDetail(id: id)
        var dict = detail.dictionary()
        dict["webdav_policy"] = webdavPolicy
        if let enableWebProxy {
            dict["web_proxy"] = enableWebProxy
        }
        let body = try JSONSerialization.data(withJSONObject: dict)
        try await saveAdminRecord(route: "storage", jsonData: body, isCreating: false)
    }

    private func rawAdminRequest(method: String, path: String, bodyData: Data?) async throws -> Any {
        guard let url = URL(string: path, relativeTo: baseURL) else {
            throw OpenListError.invalidURL(baseURL.absoluteString + path)
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let token = currentToken(), !token.isEmpty {
            request.setValue(token, forHTTPHeaderField: "Authorization")
        }
        if let bodyData {
            request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
            request.httpBody = bodyData
        }

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw OpenListError.networkError("无效的 HTTP 响应")
        }
        if http.statusCode == 401 { throw OpenListError.authExpired("HTTP 401") }
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw OpenListError.decodingError("管理接口返回非 JSON 数据")
        }
        let code = obj["code"] as? Int ?? 500
        let msg = obj["message"] as? String ?? "error"
        guard code == 200 else {
            throw OpenListError.fromAPIResponse(code: code, message: msg)
        }
        return obj["data"] ?? NSNull()
    }

    private static func parseFieldSpecs(_ rows: [[String: Any]]) -> [AdminFieldSpec] {
        rows.compactMap { row in
            guard let name = row["name"] as? String, !name.isEmpty else { return nil }
            let type = row["type"] as? String ?? "string"
            let defVal = row["default"] as? String ?? ""
            let optStr = row["options"] as? String ?? ""
            let options = optStr.split(separator: ",").map(String.init).filter { !$0.isEmpty }
            let required = row["required"] as? Bool ?? false
            let help = row["help"] as? String ?? ""
            return AdminFieldSpec(name: name, type: type, defaultValue: defVal, options: options, required: required, help: help)
        }
    }
}
