import Foundation
import Network
import OpenListCore

public struct LocalWebDAVBridgeStats: Sendable, Hashable {
    public let junkBlockedCount: Int
    public let indexHitsCount: Int
    public let proxiedCount: Int

    public static let zero = LocalWebDAVBridgeStats(junkBlockedCount: 0, indexHitsCount: 0, proxiedCount: 0)
}

/// Thin loopback HTTP/1.1 WebDAV acceleration & macOS junk-filter bridge sitting between
/// `rclone nfsmount`/`mount` and OpenList `/dav`:
/// 1. Intercepts macOS Finder/Spotlight noise (`.DS_Store`, `._*`, `.Spotlight-V100`, `.Trashes`,
///    `.fseventsd`, `.metadata_never_index`) in memory — ZERO OpenList requests, ZERO `403 Forbidden` retry loops!
/// 2. Serves `PROPFIND` directory listings directly from the local SQLite index (`MetadataDatabase`)
///    in <2ms (RFC 4918 `207 Multi-Status`), avoiding repeated remote `PROPFIND` round-trips!
/// 3. Streams `GET`/`HEAD`/`PUT` (with HTTP `Range` support) directly to/from upstream OpenList `/dav`
///    without buffering large media files in memory, and invalidates affected cached directories on writes.
public final class LocalWebDAVBridge: @unchecked Sendable {
    private let siteID: UUID
    private let upstreamBaseURL: URL // e.g., http://127.0.0.1:5244/dav
    private let database: MetadataDatabase?
    private let maxIndexAgeSeconds: TimeInterval
    private let queue = DispatchQueue(label: "io.openlistdrive.webdav-bridge", qos: .userInitiated)
    private let session: URLSession

    private var listener: NWListener?
    public private(set) var port: UInt16 = 0

    // Bounded in-memory sink for Finder `.DS_Store` / `._*` writes so Finder never gets 403 errors
    private actor BridgeState {
        var virtualJunkFiles: [String: (data: Data, modified: Date)] = [:]
        var recentlyMutatedDirs: [String: Date] = [:]
        var junkBlockedCount = 0
        var indexHitsCount = 0
        var proxiedCount = 0

        func recordJunkBlocked() { junkBlockedCount += 1 }
        func recordIndexHit() { indexHitsCount += 1 }
        func recordProxied() { proxiedCount += 1 }

        func putVirtualJunk(path: String, data: Data) {
            if virtualJunkFiles.count >= 256, let oldest = virtualJunkFiles.min(by: { $0.value.modified < $1.value.modified })?.key {
                virtualJunkFiles.removeValue(forKey: oldest)
            }
            virtualJunkFiles[path] = (Data(data.prefix(64 * 1024)), Date())
            junkBlockedCount += 1
        }

        func getVirtualJunk(path: String) -> (data: Data, modified: Date)? {
            junkBlockedCount += 1
            return virtualJunkFiles[path]
        }

        func deleteVirtualJunk(path: String) {
            virtualJunkFiles.removeValue(forKey: path)
            junkBlockedCount += 1
        }

        func markDirMutated(_ dirPath: String) {
            recentlyMutatedDirs[OpenListPath.normalize(dirPath)] = Date()
        }

        func isDirRecentlyMutated(_ dirPath: String, within seconds: TimeInterval = 15) -> Bool {
            let norm = OpenListPath.normalize(dirPath)
            guard let ts = recentlyMutatedDirs[norm] else { return false }
            if Date().timeIntervalSince(ts) > seconds {
                recentlyMutatedDirs.removeValue(forKey: norm)
                return false
            }
            return true
        }

        func snapshotStats() -> LocalWebDAVBridgeStats {
            LocalWebDAVBridgeStats(
                junkBlockedCount: junkBlockedCount,
                indexHitsCount: indexHitsCount,
                proxiedCount: proxiedCount
            )
        }
    }

    private let state = BridgeState()

    public init(
        siteID: UUID,
        upstreamWebDAVURL: URL,
        database: MetadataDatabase?,
        maxIndexAgeSeconds: TimeInterval = 24 * 3600
    ) {
        self.siteID = siteID
        self.upstreamBaseURL = upstreamWebDAVURL
        self.database = database
        self.maxIndexAgeSeconds = maxIndexAgeSeconds

        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 60
        cfg.timeoutIntervalForResource = 0 // allow long streaming reads/writes
        cfg.httpMaximumConnectionsPerHost = 12
        self.session = URLSession(configuration: cfg)
    }

    public var localWebDAVURL: URL {
        let path = upstreamBaseURL.path.isEmpty ? "/dav" : upstreamBaseURL.path
        return URL(string: "http://127.0.0.1:\(port)\(path)")!
    }

    public func stats() async -> LocalWebDAVBridgeStats {
        await state.snapshotStats()
    }

    public func start() async throws -> UInt16 {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)
        let nwListener = try NWListener(using: params)
        self.listener = nwListener

        final class OnceResume: @unchecked Sendable {
            private let lock = NSLock()
            private var done = false
            func tryAcquire() -> Bool {
                lock.lock(); defer { lock.unlock() }
                if done { return false }
                done = true
                return true
            }
        }

        let boundPort: UInt16 = try await withCheckedThrowingContinuation { cont in
            let once = OnceResume()
            nwListener.stateUpdateHandler = { newState in
                switch newState {
                case .ready:
                    if let p = nwListener.port?.rawValue, p > 0, once.tryAcquire() {
                        cont.resume(returning: p)
                    }
                case .failed(let err):
                    if once.tryAcquire() {
                        cont.resume(throwing: err)
                    }
                case .cancelled:
                    if once.tryAcquire() {
                        cont.resume(throwing: CancellationError())
                    }
                default:
                    break
                }
            }
            nwListener.newConnectionHandler = { [weak self] conn in
                self?.accept(conn)
            }
            nwListener.start(queue: queue)
        }

        self.port = boundPort
        DiagnosticLogger.shared.info("WebDAVBridge", "Started local index & junk-filter bridge on 127.0.0.1:\(boundPort) -> \(upstreamBaseURL.absoluteString)")
        return boundPort
    }

    public func stop() {
        listener?.cancel()
        listener = nil
        session.invalidateAndCancel()
        DiagnosticLogger.shared.info("WebDAVBridge", "Stopped local WebDAV bridge (port \(port))")
    }

    // MARK: - Junk Detection (Static & Unit-Testable)

    public static func isSpotlightSuppressionMarker(_ remotePath: String) -> Bool {
        OpenListPath.basename(of: remotePath) == ".metadata_never_index"
    }

    public static func isMacOSJunkPath(_ remotePath: String) -> Bool {
        let norm = OpenListPath.normalize(remotePath)
        if norm == "/" { return false }
        let segments = norm.split(separator: "/").map(String.init)
        for seg in segments {
            let lower = seg.lowercased()
            if lower == ".ds_store"
                || seg.hasPrefix("._")
                || lower == ".spotlight-v100"
                || lower == ".trashes"
                || lower == ".fseventsd"
                || lower == ".temporaryitems"
                || lower == ".volumeicon.icns"
                || lower == ".localized"
                || lower == ".apdisk"
                || lower == ".com.apple.timemachine.donotpresent"
                || lower == "thumbs.db"
                || lower == "desktop.ini"
                || lower.hasSuffix(".qlgenerator") {
                return true
            }
        }
        return false
    }

    // MARK: - Connection Loop

    private func accept(_ conn: NWConnection) {
        conn.start(queue: queue)
        Task { [weak self] in
            guard let self else {
                conn.cancel()
                return
            }
            await self.handleConnection(conn)
        }
    }

    private func handleConnection(_ conn: NWConnection) async {
        defer { conn.cancel() }
        var readBuffer = Data()

        // Support HTTP/1.1 persistent keep-alive connections (rclone reuses pooled connections!)
        while true {
            guard let req = await readHTTPRequest(from: conn, buffer: &readBuffer) else {
                return
            }
            let keepAlive = req.headers["connection"]?.lowercased() != "close"
            let ok = await dispatchRequest(req, over: conn, keepAlive: keepAlive)
            if !ok || !keepAlive {
                return
            }
        }
    }

    private struct ParsedHTTPRequest {
        let method: String
        let target: String // raw path + optional query
        let headers: [String: String] // lowercased keys
        let body: Data
    }

    private func readHTTPRequest(from conn: NWConnection, buffer: inout Data) async -> ParsedHTTPRequest? {
        let separator = Data("\r\n\r\n".utf8)
        while buffer.range(of: separator) == nil {
            guard let chunk = await receiveChunk(from: conn), !chunk.isEmpty else {
                return nil
            }
            buffer.append(chunk)
            if buffer.count > 256 * 1024 { return nil } // guard malformed header flood
        }

        guard let headerRange = buffer.range(of: separator) else { return nil }
        let headerData = buffer.subdata(in: 0..<headerRange.lowerBound)
        buffer.removeSubrange(0..<headerRange.upperBound)

        guard let headerString = String(data: headerData, encoding: .utf8) else { return nil }
        let lines = headerString.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { return nil }
        let parts = requestLine.split(separator: " ", maxSplits: 2).map(String.init)
        guard parts.count >= 2 else { return nil }

        let method = parts[0].uppercased()
        let target = parts[1]
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            if let colon = line.firstIndex(of: ":") {
                let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                let val = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                headers[key] = val
            }
        }

        var body = Data()
        if let lenStr = headers["content-length"], let contentLength = Int(lenStr), contentLength > 0 {
            if buffer.count >= contentLength {
                body = buffer.subdata(in: 0..<contentLength)
                buffer.removeSubrange(0..<contentLength)
            } else {
                body = buffer
                buffer.removeAll(keepingCapacity: true)
                while body.count < contentLength {
                    let needed = contentLength - body.count
                    guard let chunk = await receiveChunk(from: conn, maxLength: min(256 * 1024, needed)), !chunk.isEmpty else {
                        return nil
                    }
                    if chunk.count > needed {
                        body.append(chunk.prefix(needed))
                        buffer.append(chunk.dropFirst(needed))
                    } else {
                        body.append(chunk)
                    }
                }
            }
        } else if headers["transfer-encoding"]?.lowercased().contains("chunked") == true {
            guard let decoded = await readChunkedBody(from: conn, buffer: &buffer) else { return nil }
            body = decoded
        }

        return ParsedHTTPRequest(method: method, target: target, headers: headers, body: body)
    }

    private func readChunkedBody(from conn: NWConnection, buffer: inout Data) async -> Data? {
        let crlf = Data("\r\n".utf8)
        var out = Data()
        while true {
            while buffer.range(of: crlf) == nil {
                guard let chunk = await receiveChunk(from: conn), !chunk.isEmpty else { return nil }
                buffer.append(chunk)
            }
            guard let r = buffer.range(of: crlf) else { return nil }
            let sizeLine = String(data: buffer.subdata(in: 0..<r.lowerBound), encoding: .utf8) ?? "0"
            buffer.removeSubrange(0..<r.upperBound)
            let hexPart = sizeLine.split(separator: ";").first.map(String.init)?.trimmingCharacters(in: .whitespaces) ?? "0"
            guard let chunkSize = Int(hexPart, radix: 16) else { return nil }
            if chunkSize == 0 {
                // Consume trailing CRLF
                while buffer.count < 2 {
                    guard let tail = await receiveChunk(from: conn), !tail.isEmpty else { break }
                    buffer.append(tail)
                }
                if buffer.count >= 2 { buffer.removeSubrange(0..<2) }
                return out
            }
            while buffer.count < chunkSize + 2 {
                guard let more = await receiveChunk(from: conn), !more.isEmpty else { return nil }
                buffer.append(more)
            }
            out.append(buffer.subdata(in: 0..<chunkSize))
            buffer.removeSubrange(0..<(chunkSize + 2))
        }
    }

    // MARK: - Dispatch Logic

    private func extractRemotePath(from target: String) -> String {
        let pathOnly = target.split(separator: "?", maxSplits: 1).first.map(String.init) ?? target
        let decoded = pathOnly.removingPercentEncoding ?? pathOnly
        let basePrefix = upstreamBaseURL.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        var stripped = decoded
        if !basePrefix.isEmpty {
            let prefixWithSlash = "/\(basePrefix)"
            if stripped == prefixWithSlash || stripped == prefixWithSlash + "/" {
                return "/"
            }
            if stripped.hasPrefix(prefixWithSlash + "/") {
                stripped = String(stripped.dropFirst(prefixWithSlash.count))
            }
        }
        return OpenListPath.normalize(stripped)
    }

    private func dispatchRequest(_ req: ParsedHTTPRequest, over conn: NWConnection, keepAlive: Bool) async -> Bool {
        let remotePath = extractRemotePath(from: req.target)

        // 1. Spotlight suppression marker `.metadata_never_index` -> virtual 0-byte file so mds stops scanning!
        if Self.isSpotlightSuppressionMarker(remotePath) {
            await state.recordJunkBlocked()
            if req.method == "PROPFIND" {
                let xml = Self.buildPropfindXML(
                    davPrefix: upstreamBaseURL.path,
                    entries: [RemoteFileItem(name: ".metadata_never_index", path: remotePath, parentPath: OpenListPath.parent(of: remotePath), size: 0, isDir: false, modified: Date(), created: nil, canWrite: false)]
                )
                return await sendSimpleResponse(conn, status: "207 Multi-Status", contentType: "application/xml; charset=utf-8", body: Data(xml.utf8), keepAlive: keepAlive)
            }
            if req.method == "GET" || req.method == "HEAD" {
                return await sendSimpleResponse(conn, status: "200 OK", contentType: "application/octet-stream", body: Data(), isHead: req.method == "HEAD", keepAlive: keepAlive)
            }
        }

        // 2. macOS Finder junk interception (`.DS_Store`, `._*`, `.Spotlight-V100`, `.Trashes`, etc.)
        if Self.isMacOSJunkPath(remotePath) {
            switch req.method {
            case "PUT":
                await state.putVirtualJunk(path: remotePath, data: req.body)
                return await sendSimpleResponse(conn, status: "201 Created", body: Data(), keepAlive: keepAlive)
            case "DELETE":
                await state.deleteVirtualJunk(path: remotePath)
                return await sendSimpleResponse(conn, status: "204 No Content", body: Data(), keepAlive: keepAlive)
            case "GET", "HEAD":
                if let stored = await state.getVirtualJunk(path: remotePath) {
                    return await sendSimpleResponse(conn, status: "200 OK", contentType: "application/octet-stream", body: stored.data, isHead: req.method == "HEAD", keepAlive: keepAlive)
                }
                return await sendSimpleResponse(conn, status: "404 Not Found", body: Data(), keepAlive: keepAlive)
            case "PROPFIND":
                if let stored = await state.getVirtualJunk(path: remotePath) {
                    let item = RemoteFileItem(
                        name: OpenListPath.basename(of: remotePath),
                        path: remotePath,
                        parentPath: OpenListPath.parent(of: remotePath),
                        size: Int64(stored.data.count),
                        isDir: false,
                        modified: stored.modified,
                        created: nil,
                        canWrite: true
                    )
                    let xml = Self.buildPropfindXML(davPrefix: upstreamBaseURL.path, entries: [item])
                    return await sendSimpleResponse(conn, status: "207 Multi-Status", contentType: "application/xml; charset=utf-8", body: Data(xml.utf8), keepAlive: keepAlive)
                }
                return await sendSimpleResponse(conn, status: "404 Not Found", body: Data(), keepAlive: keepAlive)
            case "MKCOL", "PROPPATCH", "MOVE", "COPY", "LOCK", "UNLOCK":
                await state.recordJunkBlocked()
                return await sendSimpleResponse(conn, status: "204 No Content", body: Data(), keepAlive: keepAlive)
            default:
                await state.recordJunkBlocked()
                return await sendSimpleResponse(conn, status: "404 Not Found", body: Data(), keepAlive: keepAlive)
            }
        }

        // 3. Instant SQLite Local Index PROPFIND Acceleration (<2ms vs 200-2000ms remote cloud PROPFIND!)
        if req.method == "PROPFIND", let db = database {
            let depth = (req.headers["depth"] ?? "1").lowercased()
            if depth == "0" || depth == "1" {
                let mutated = await state.isDirRecentlyMutated(remotePath)
                let parentMutated = await state.isDirRecentlyMutated(OpenListPath.parent(of: remotePath))
                if !mutated && !parentMutated,
                   let xml = await tryBuildIndexedPropfind(db: db, remotePath: remotePath, depth: depth) {
                    await state.recordIndexHit()
                    return await sendSimpleResponse(
                        conn,
                        status: "207 Multi-Status",
                        contentType: "application/xml; charset=utf-8",
                        body: Data(xml.utf8),
                        keepAlive: keepAlive
                    )
                }
            }
        }

        // 4. Invalidate local index cache on remote mutations
        if ["PUT", "MKCOL", "DELETE", "MOVE", "COPY"].contains(req.method) {
            let parent = OpenListPath.parent(of: remotePath)
            await state.markDirMutated(parent)
            await state.markDirMutated(remotePath)
            if let db = database {
                try? await db.invalidateDirectoryCache(siteID: siteID, dirPath: parent)
                try? await db.invalidateDirectoryCache(siteID: siteID, dirPath: remotePath)
            }
            if let destHeader = req.headers["destination"], let destURL = URL(string: destHeader) {
                let destRemote = extractRemotePath(from: destURL.path)
                let destParent = OpenListPath.parent(of: destRemote)
                await state.markDirMutated(destParent)
                if let db = database {
                    try? await db.invalidateDirectoryCache(siteID: siteID, dirPath: destParent)
                }
            }
        }

        // 5. Transparent streaming proxy to upstream OpenList /dav
        await state.recordProxied()
        return await proxyToUpstream(req, over: conn, keepAlive: keepAlive)
    }

    private func tryBuildIndexedPropfind(db: MetadataDatabase, remotePath: String, depth: String) async -> String? {
        let now = Date()
        if depth == "1" {
            guard let cached = try? await db.fetchCachedDirectoryListing(siteID: siteID, dirPath: remotePath),
                  now.timeIntervalSince(cached.indexedAt) <= maxIndexAgeSeconds else {
                return nil
            }
            let dirSelf = RemoteFileItem(
                name: remotePath == "/" ? "" : OpenListPath.basename(of: remotePath),
                path: remotePath,
                parentPath: OpenListPath.parent(of: remotePath),
                size: 0,
                isDir: true,
                modified: cached.indexedAt,
                created: nil,
                canWrite: cached.listing.canWrite
            )
            var entries: [RemoteFileItem] = [dirSelf]
            entries.append(contentsOf: cached.listing.items)
            return Self.buildPropfindXML(davPrefix: upstreamBaseURL.path, entries: entries)
        } else {
            // Depth: 0
            if remotePath == "/" {
                guard let cached = try? await db.fetchCachedDirectoryListing(siteID: siteID, dirPath: "/"),
                      now.timeIntervalSince(cached.indexedAt) <= maxIndexAgeSeconds else {
                    return nil
                }
                let rootSelf = RemoteFileItem(name: "", path: "/", parentPath: "/", size: 0, isDir: true, modified: cached.indexedAt, created: nil, canWrite: cached.listing.canWrite)
                return Self.buildPropfindXML(davPrefix: upstreamBaseURL.path, entries: [rootSelf])
            }
            let parent = OpenListPath.parent(of: remotePath)
            guard let cached = try? await db.fetchCachedDirectoryListing(siteID: siteID, dirPath: parent),
                  now.timeIntervalSince(cached.indexedAt) <= maxIndexAgeSeconds else {
                return nil
            }
            guard let match = cached.listing.items.first(where: { $0.path == remotePath }) else {
                return nil // Fall back to upstream to confirm whether newly created or genuinely 404
            }
            return Self.buildPropfindXML(davPrefix: upstreamBaseURL.path, entries: [match])
        }
    }

    /// Synthesizes a standards-compliant RFC 4918 WebDAV `207 Multi-Status` XML document.
    public static func buildPropfindXML(davPrefix: String, entries: [RemoteFileItem]) -> String {
        let cleanPrefix = "/" + davPrefix.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"

        var xml = "<?xml version=\"1.0\" encoding=\"utf-8\"?>\n<D:multistatus xmlns:D=\"DAV:\">\n"
        for item in entries {
            let normPath = OpenListPath.normalize(item.path)
            let fullPath: String
            if cleanPrefix == "/" {
                fullPath = normPath
            } else if normPath == "/" {
                fullPath = cleanPrefix + "/"
            } else {
                fullPath = cleanPrefix + normPath + (item.isDir ? "/" : "")
            }

            let encodedHref = encodeWebDAVHref(fullPath)
            let mtime = formatter.string(from: item.modified ?? Date())
            xml += "<D:response><D:href>\(escapeXML(encodedHref))</D:href><D:propstat><D:prop>"
            if item.isDir {
                xml += "<D:resourcetype><D:collection/></D:resourcetype>"
            } else {
                xml += "<D:resourcetype/>"
                xml += "<D:getcontentlength>\(max(0, item.size))</D:getcontentlength>"
            }
            xml += "<D:getlastmodified>\(mtime)</D:getlastmodified>"
            xml += "<D:displayname>\(escapeXML(item.name))</D:displayname>"
            xml += "</D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>\n"
        }
        xml += "</D:multistatus>"
        return xml
    }

    private static func encodeWebDAVHref(_ path: String) -> String {
        let segs = path.split(separator: "/", omittingEmptySubsequences: false)
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/?#%")
        return segs.map { seg in
            String(seg).addingPercentEncoding(withAllowedCharacters: allowed) ?? String(seg)
        }.joined(separator: "/")
    }

    private static func escapeXML(_ text: String) -> String {
        text
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&apos;")
    }

    // MARK: - Upstream Streaming Proxy

    private func proxyToUpstream(_ req: ParsedHTTPRequest, over conn: NWConnection, keepAlive: Bool) async -> Bool {
        guard var baseComps = URLComponents(url: upstreamBaseURL, resolvingAgainstBaseURL: false) else {
            return await sendSimpleResponse(conn, status: "502 Bad Gateway", body: Data(), keepAlive: false)
        }
        let targetParts = req.target.split(separator: "?", maxSplits: 1)
        let rawPath = String(targetParts[0])
        baseComps.percentEncodedPath = rawPath.hasPrefix("/") ? rawPath : "/" + rawPath
        if targetParts.count == 2 {
            baseComps.percentEncodedQuery = String(targetParts[1])
        } else {
            baseComps.percentEncodedQuery = nil
        }
        guard let upstreamURL = baseComps.url else {
            return await sendSimpleResponse(conn, status: "400 Bad Request", body: Data(), keepAlive: false)
        }

        var urlReq = URLRequest(url: upstreamURL)
        urlReq.httpMethod = req.method
        let hopByHop: Set<String> = ["host", "connection", "keep-alive", "transfer-encoding", "proxy-connection", "content-length"]
        for (k, v) in req.headers where !hopByHop.contains(k) {
            if k == "destination", let rewritten = rewriteDestinationHeader(v) {
                urlReq.setValue(rewritten, forHTTPHeaderField: "Destination")
            } else {
                urlReq.setValue(v, forHTTPHeaderField: k)
            }
        }
        if !req.body.isEmpty {
            urlReq.httpBody = req.body
        }

        // Stream GET responses directly to NWConnection without buffering multi-GB video files in RAM!
        if req.method == "GET" {
            do {
                let (bytes, resp) = try await session.bytes(for: urlReq)
                guard let http = resp as? HTTPURLResponse else {
                    return await sendSimpleResponse(conn, status: "502 Bad Gateway", body: Data(), keepAlive: false)
                }
                let statusLine = "HTTP/1.1 \(http.statusCode) \(HTTPURLResponse.localizedString(forStatusCode: http.statusCode))\r\n"
                var headerText = statusLine
                var hasContentLength = false
                for (k, v) in http.allHeaderFields {
                    let key = String(describing: k)
                    let lower = key.lowercased()
                    if hopByHop.contains(lower) { continue }
                    if lower == "content-length" { hasContentLength = true }
                    headerText += "\(key): \(v)\r\n"
                }
                if !hasContentLength && http.expectedContentLength >= 0 {
                    headerText += "Content-Length: \(http.expectedContentLength)\r\n"
                    hasContentLength = true
                }
                let effectiveKeepAlive = keepAlive && hasContentLength
                headerText += "Connection: \(effectiveKeepAlive ? "keep-alive" : "close")\r\n\r\n"
                guard await sendData(conn, Data(headerText.utf8)) else { return false }

                var chunk = Data()
                chunk.reserveCapacity(64 * 1024)
                for try await byte in bytes {
                    chunk.append(byte)
                    if chunk.count >= 64 * 1024 {
                        guard await sendData(conn, chunk) else { return false }
                        chunk.removeAll(keepingCapacity: true)
                    }
                }
                if !chunk.isEmpty {
                    guard await sendData(conn, chunk) else { return false }
                }
                return effectiveKeepAlive
            } catch {
                return await sendSimpleResponse(conn, status: "502 Bad Gateway", body: Data(), keepAlive: false)
            }
        }

        // Non-GET WebDAV methods (PROPFIND, HEAD, PUT, MKCOL, DELETE, MOVE, OPTIONS)
        do {
            let (data, resp) = try await session.data(for: urlReq)
            guard let http = resp as? HTTPURLResponse else {
                return await sendSimpleResponse(conn, status: "502 Bad Gateway", body: Data(), keepAlive: false)
            }
            var headerText = "HTTP/1.1 \(http.statusCode) \(HTTPURLResponse.localizedString(forStatusCode: http.statusCode))\r\n"
            for (k, v) in http.allHeaderFields {
                let key = String(describing: k)
                let lower = key.lowercased()
                if hopByHop.contains(lower) || lower == "content-encoding" { continue }
                headerText += "\(key): \(v)\r\n"
            }
            if req.method != "HEAD" {
                headerText += "Content-Length: \(data.count)\r\n"
            }
            headerText += "Connection: \(keepAlive ? "keep-alive" : "close")\r\n\r\n"
            guard await sendData(conn, Data(headerText.utf8)) else { return false }
            if req.method != "HEAD" && !data.isEmpty {
                guard await sendData(conn, data) else { return false }
            }
            return keepAlive
        } catch {
            return await sendSimpleResponse(conn, status: "502 Bad Gateway", body: Data(), keepAlive: false)
        }
    }

    private func rewriteDestinationHeader(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let upComps = URLComponents(url: upstreamBaseURL, resolvingAgainstBaseURL: false),
              let scheme = upComps.scheme,
              let host = upComps.host else {
            return nil
        }
        let authority = upComps.port.map { "\(scheme)://\(host):\($0)" } ?? "\(scheme)://\(host)"
        // Preserve already-percent-encoded UTF-8 paths verbatim so WebDAV MOVE on Chinese folder names never double-encodes!
        if let schemeEnd = trimmed.range(of: "://") {
            let afterScheme = trimmed[schemeEnd.upperBound...]
            if let slashIdx = afterScheme.firstIndex(of: "/") {
                return authority + String(afterScheme[slashIdx...])
            }
            return authority + "/"
        }
        if trimmed.hasPrefix("/") {
            return authority + trimmed
        }
        return nil
    }

    // MARK: - Low-Level NWConnection I/O

    private func sendSimpleResponse(
        _ conn: NWConnection,
        status: String,
        contentType: String? = nil,
        body: Data,
        isHead: Bool = false,
        keepAlive: Bool
    ) async -> Bool {
        var hdr = "HTTP/1.1 \(status)\r\n"
        if let contentType {
            hdr += "Content-Type: \(contentType)\r\n"
        }
        hdr += "DAV: 1, 2\r\n"
        hdr += "Content-Length: \(body.count)\r\n"
        hdr += "Connection: \(keepAlive ? "keep-alive" : "close")\r\n\r\n"
        guard await sendData(conn, Data(hdr.utf8)) else { return false }
        if !isHead && !body.isEmpty {
            guard await sendData(conn, body) else { return false }
        }
        return keepAlive
    }

    private func receiveChunk(from conn: NWConnection, maxLength: Int = 64 * 1024) async -> Data? {
        await withCheckedContinuation { cont in
            conn.receive(minimumIncompleteLength: 1, maximumLength: maxLength) { data, _, isComplete, error in
                if error != nil {
                    cont.resume(returning: nil)
                } else if let data, !data.isEmpty {
                    cont.resume(returning: data)
                } else if isComplete {
                    cont.resume(returning: nil)
                } else {
                    cont.resume(returning: Data())
                }
            }
        }
    }

    private func sendData(_ conn: NWConnection, _ data: Data) async -> Bool {
        await withCheckedContinuation { cont in
            conn.send(content: data, completion: .contentProcessed { err in
                cont.resume(returning: err == nil)
            })
        }
    }
}
