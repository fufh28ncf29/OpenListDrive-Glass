import Foundation
import OpenListCore

/// Standalone WebDAV client (RFC 4918) allowing OpenList Drive to connect directly
/// to independent WebDAV servers (NAS, Synology, Nextcloud, InfiniCLOUD, etc.)
/// alongside local and remote OpenList instances.
public actor WebDAVClient {
    public let baseURL: URL
    private let username: String
    private let password: String
    private let session: URLSession

    public init(baseURL: URL, username: String, password: String, timeoutSeconds: TimeInterval = 30) {
        self.baseURL = baseURL
        self.username = username
        self.password = password
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = timeoutSeconds
        config.timeoutIntervalForResource = 60 * 60 * 6
        self.session = URLSession(configuration: config)
    }

    private var authHeader: String? {
        guard !username.isEmpty || !password.isEmpty else { return nil }
        let raw = "\(username):\(password)"
        return "Basic " + Data(raw.utf8).base64EncodedString()
    }

    private func endpointURL(for path: String) -> URL {
        let norm = OpenListPath.normalize(path)
        if norm == "/" { return baseURL }
        let trimmed = String(norm.dropFirst())
        return baseURL.appendingPathComponent(trimmed)
    }

    public func ping() async -> Bool {
        var req = URLRequest(url: baseURL)
        req.httpMethod = "OPTIONS"
        req.timeoutInterval = 8
        if let auth = authHeader { req.setValue(auth, forHTTPHeaderField: "Authorization") }
        do {
            let (_, resp) = try await session.data(for: req)
            guard let http = resp as? HTTPURLResponse else { return false }
            return (200..<400).contains(http.statusCode)
        } catch {
            return false
        }
    }

    public func listDirectory(path: String) async throws -> DirectoryListing {
        let normPath = OpenListPath.normalize(path)
        var req = URLRequest(url: endpointURL(for: normPath))
        req.httpMethod = "PROPFIND"
        req.setValue("1", forHTTPHeaderField: "Depth")
        req.setValue("application/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
        if let auth = authHeader { req.setValue(auth, forHTTPHeaderField: "Authorization") }
        req.httpBody = Data("""
        <?xml version="1.0" encoding="utf-8"?>
        <D:propfind xmlns:D="DAV:">
          <D:prop>
            <D:displayname/>
            <D:getcontentlength/>
            <D:getlastmodified/>
            <D:resourcetype/>
            <D:getetag/>
          </D:prop>
        </D:propfind>
        """.utf8)

        let (data, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse else {
            throw OpenListError.networkError("WebDAV 响应无效")
        }
        if http.statusCode == 401 { throw OpenListError.authExpired("WebDAV 认证失败 (401)") }
        if http.statusCode == 404 { throw OpenListError.notFound("WebDAV 路径不存在: \(normPath)") }
        guard http.statusCode == 207 || http.statusCode == 200 else {
            throw OpenListError.serverError(code: http.statusCode, message: "WebDAV PROPFIND 失败 HTTP \(http.statusCode)")
        }

        let parser = WebDAVPropfindParser(basePath: baseURL.path, requestedPath: normPath)
        let items = parser.parse(data: data)
        return DirectoryListing(path: normPath, items: items, total: items.count, provider: "WebDav", canWrite: true)
    }

    public func mkdir(path: String) async throws {
        var req = URLRequest(url: endpointURL(for: path))
        req.httpMethod = "MKCOL"
        if let auth = authHeader { req.setValue(auth, forHTTPHeaderField: "Authorization") }
        let (_, resp) = try await session.data(for: req)
        guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) || http.statusCode == 405 else {
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 500
            throw OpenListError.serverError(code: code, message: "WebDAV MKCOL 失败 (\(code))")
        }
    }

    public func remove(path: String) async throws {
        var req = URLRequest(url: endpointURL(for: path))
        req.httpMethod = "DELETE"
        if let auth = authHeader { req.setValue(auth, forHTTPHeaderField: "Authorization") }
        let (_, resp) = try await session.data(for: req)
        guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) || http.statusCode == 404 else {
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 500
            throw OpenListError.serverError(code: code, message: "WebDAV DELETE 失败 (\(code))")
        }
    }

    public func move(from sourcePath: String, to destinationPath: String) async throws {
        var req = URLRequest(url: endpointURL(for: sourcePath))
        req.httpMethod = "MOVE"
        req.setValue(endpointURL(for: destinationPath).absoluteString, forHTTPHeaderField: "Destination")
        req.setValue("T", forHTTPHeaderField: "Overwrite")
        if let auth = authHeader { req.setValue(auth, forHTTPHeaderField: "Authorization") }
        let (_, resp) = try await session.data(for: req)
        guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 500
            throw OpenListError.serverError(code: code, message: "WebDAV MOVE 失败 (\(code))")
        }
    }

    public func uploadFile(localFileURL: URL, remotePath: String) async throws {
        var req = URLRequest(url: endpointURL(for: remotePath))
        req.httpMethod = "PUT"
        req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        if let auth = authHeader { req.setValue(auth, forHTTPHeaderField: "Authorization") }
        let (_, resp) = try await session.upload(for: req, fromFile: localFileURL)
        guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 500
            throw OpenListError.serverError(code: code, message: "WebDAV PUT 上传失败 (\(code))")
        }
    }

    public func downloadFile(remotePath: String, destinationURL: URL) async throws {
        var req = URLRequest(url: endpointURL(for: remotePath))
        req.httpMethod = "GET"
        if let auth = authHeader { req.setValue(auth, forHTTPHeaderField: "Authorization") }
        let (tmp, resp) = try await session.download(for: req)
        guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else {
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 500
            throw OpenListError.serverError(code: code, message: "WebDAV 下载失败 (\(code))")
        }
        let fm = FileManager.default
        try fm.createDirectory(at: destinationURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if fm.fileExists(atPath: destinationURL.path) {
            _ = try fm.replaceItemAt(destinationURL, withItemAt: tmp)
        } else {
            try fm.moveItem(at: tmp, to: destinationURL)
        }
    }
}

private final class WebDAVPropfindParser: NSObject, XMLParserDelegate {
    let basePath: String
    let requestedPath: String
    private var items: [RemoteFileItem] = []

    private var inResponse = false
    private var currentElement = ""
    private var textBuffer = ""
    private var href = ""
    private var displayName = ""
    private var contentLength: Int64 = 0
    private var lastModified = ""
    private var isCollection = false

    init(basePath: String, requestedPath: String) {
        self.basePath = OpenListPath.normalize(basePath)
        self.requestedPath = OpenListPath.normalize(requestedPath)
    }

    func parse(data: Data) -> [RemoteFileItem] {
        let parser = XMLParser(data: data)
        parser.delegate = self
        parser.parse()
        return items
    }

    private func localName(_ element: String) -> String {
        element.split(separator: ":").last.map(String.init)?.lowercased() ?? element.lowercased()
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        let name = localName(elementName)
        currentElement = name
        textBuffer = ""
        if name == "response" {
            inResponse = true
            href = ""
            displayName = ""
            contentLength = 0
            lastModified = ""
            isCollection = false
        } else if inResponse && name == "collection" {
            isCollection = true
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if inResponse { textBuffer += string }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        guard inResponse else { return }
        let name = localName(elementName)
        let val = textBuffer.trimmingCharacters(in: .whitespacesAndNewlines)
        switch name {
        case "href": href = val.removingPercentEncoding ?? val
        case "displayname": displayName = val
        case "getcontentlength": contentLength = Int64(val) ?? 0
        case "getlastmodified": lastModified = val
        case "response":
            inResponse = false
            // Extract relative path under basePath
            var fullPath = href
            if let url = URL(string: href), url.scheme != nil {
                fullPath = url.path
            }
            fullPath = OpenListPath.normalize(fullPath)
            var relPath = fullPath
            if basePath != "/" && fullPath.hasPrefix(basePath) {
                relPath = OpenListPath.normalize(String(fullPath.dropFirst(basePath.count)))
            }
            // Skip self directory entry
            if relPath == requestedPath { return }
            let itemName = !displayName.isEmpty ? displayName : OpenListPath.basename(of: relPath)
            guard !itemName.isEmpty, itemName != "/" else { return }
            items.append(RemoteFileItem(
                name: itemName,
                path: relPath,
                parentPath: requestedPath,
                size: isCollection ? 0 : contentLength,
                isDir: isCollection,
                modified: parseHTTPDate(lastModified),
                created: nil,
                provider: "WebDav",
                canWrite: true
            ))
        default: break
        }
    }

    private func parseHTTPDate(_ str: String) -> Date? {
        guard !str.isEmpty else { return nil }
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return df.date(from: str) ?? OpenListDateParser.parse(str)
    }
}
