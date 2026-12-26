import Foundation
import OpenListCore

/// Progress callback reporting `(completedBytes, totalBytes, bytesPerSecond)`.
public typealias TransferProgressHandler = @Sendable (Int64, Int64, Double) -> Void

/// Token-bucket rate limiter for bandwidth-capped uploads and downloads.
public actor BandwidthThrottle {
    private var bytesPerSecondLimit: Int64
    private var availableTokens: Double
    private var lastRefillTime: Date

    public init(bytesPerSecondLimit: Int64) {
        self.bytesPerSecondLimit = max(0, bytesPerSecondLimit)
        self.availableTokens = Double(max(0, bytesPerSecondLimit))
        self.lastRefillTime = Date()
    }

    public func updateLimit(_ newLimit: Int64) {
        self.bytesPerSecondLimit = max(0, newLimit)
        self.availableTokens = Double(self.bytesPerSecondLimit)
        self.lastRefillTime = Date()
    }

    public func consume(bytes: Int) async throws {
        guard bytesPerSecondLimit > 0 else { return }
        let needed = Double(bytes)
        while true {
            try Task.checkCancellation()
            let now = Date()
            let elapsed = now.timeIntervalSince(lastRefillTime)
            if elapsed > 0 {
                availableTokens = min(
                    Double(bytesPerSecondLimit),
                    availableTokens + elapsed * Double(bytesPerSecondLimit)
                )
                lastRefillTime = now
            }
            if availableTokens >= needed {
                availableTokens -= needed
                return
            }
            let deficit = needed - availableTokens
            let waitSeconds = min(0.5, deficit / Double(bytesPerSecondLimit))
            try await Task.sleep(nanoseconds: UInt64(max(0.01, waitSeconds) * 1_000_000_000))
        }
    }
}

/// Complete, real OpenList HTTP API v3/v4 client using URLSession + Swift Concurrency.
/// Implements streaming uploads/downloads (zero full-file RAM buffering), HTTP Range resume,
/// post-upload confirmation, and strict error classification.
public actor OpenListClient {
    public nonisolated let baseURL: URL
    private var authToken: String?
    private let session: URLSession
    private let decoder = JSONDecoder()

    public init(
        baseURL: URL,
        token: String? = nil,
        proxyMode: ProxyMode = .system,
        proxyHost: String = "",
        proxyPort: Int = 7890,
        timeoutSeconds: TimeInterval = 30
    ) {
        self.baseURL = baseURL
        self.authToken = token

        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = timeoutSeconds
        config.timeoutIntervalForResource = 60 * 60 * 6 // 6 hours for huge streaming transfers
        config.waitsForConnectivity = false
        config.httpMaximumConnectionsPerHost = 8

        switch proxyMode {
        case .system:
            break
        case .none:
            config.connectionProxyDictionary = [:]
        case .customHTTP where !proxyHost.isEmpty:
            config.connectionProxyDictionary = [
                kCFNetworkProxiesHTTPEnable as String: true,
                kCFNetworkProxiesHTTPProxy as String: proxyHost,
                kCFNetworkProxiesHTTPPort as String: proxyPort,
                kCFNetworkProxiesHTTPSEnable as String: true,
                kCFNetworkProxiesHTTPSProxy as String: proxyHost,
                kCFNetworkProxiesHTTPSPort as String: proxyPort
            ]
        case .customSOCKS5 where !proxyHost.isEmpty:
            config.connectionProxyDictionary = [
                kCFNetworkProxiesSOCKSEnable as String: true,
                kCFNetworkProxiesSOCKSProxy as String: proxyHost,
                kCFNetworkProxiesSOCKSPort as String: proxyPort
            ]
        default:
            break
        }

        self.session = URLSession(configuration: config)
    }

    public func setToken(_ token: String?) {
        self.authToken = token
    }

    public func currentToken() -> String? {
        authToken
    }

    // MARK: - Health & Authentication

    public func ping() async -> Bool {
        guard let url = URL(string: "/ping", relativeTo: baseURL) else { return false }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 5
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else { return false }
            let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return text.lowercased() == "pong" || http.statusCode == 200
        } catch {
            return false
        }
    }

    public func login(username: String, password: String, otpCode: String = "") async throws -> String {
        var payload: [String: Any] = [
            "username": username,
            "password": password
        ]
        if !otpCode.isEmpty {
            payload["otp_code"] = otpCode
        }
        let data: LoginResponseData = try await requestJSON(
            method: "POST",
            path: "/api/auth/login",
            bodyObject: payload,
            requiresAuth: false
        )
        self.authToken = data.token
        return data.token
    }

    public func me() async throws -> UserAccountInfo {
        let data: MeResponseData = try await requestJSON(
            method: "GET",
            path: "/api/me",
            bodyObject: nil,
            requiresAuth: true
        )
        return data.toDomain()
    }

    public static let fullWebDAVPermissionMask = 0x3FF

    /// Verifies Basic Auth against `/dav/` and ensures admin users carry `webdav_read` (256) + `webdav_manage` (512)
    /// so rclone `MKCOL` / `MOVE` / `PUT` / `DELETE` never fail with `403 Forbidden`.
    public func ensureWebDAVWriteAccess(
        webDAVURL: URL,
        username: String,
        password: String,
        allowLocalAdminPasswordSync: Bool
    ) async -> (ready: Bool, effectivePassword: String, diagnostic: String) {
        let normalizedDAV = webDAVURL.absoluteString.hasSuffix("/")
            ? webDAVURL
            : (URL(string: webDAVURL.absoluteString + "/") ?? webDAVURL)
        var effectiveUser = username.trimmingCharacters(in: .whitespacesAndNewlines)
        if effectiveUser.isEmpty { effectiveUser = "admin" }
        var effectivePass = password

        let meInfo = try? await me()
        if let me = meInfo, !me.username.isEmpty {
            effectiveUser = me.username
        }

        if let me = meInfo, me.isAdmin, (me.permission & Self.fullWebDAVPermissionMask) != Self.fullWebDAVPermissionMask {
            let body: [String: Any] = [
                "id": me.id,
                "username": me.username,
                "password": "",
                "base_path": me.basePath,
                "role": me.role,
                "permission": me.permission | Self.fullWebDAVPermissionMask,
                "disabled": me.disabled
            ]
            let _: EmptyResponseData? = try? await requestOptionalJSON(method: "POST", path: "/api/admin/user/update", bodyObject: body, requiresAuth: true)
        }

        var status = await probeWebDAVAuth(url: normalizedDAV, username: effectiveUser, password: effectivePass)
        if status == 207 || status == 200 {
            let canManage = meInfo.map { $0.isAdmin || ($0.permission & (1 << 9)) != 0 } ?? true
            if !canManage {
                return (false, effectivePass, "账号 \(effectiveUser) 缺少 OpenList「WebDAV 管理」权限，请在后台开启 WebDAV 管理。")
            }
            return (true, effectivePass, "WebDAV Basic Auth verified (\(status)) as \(effectiveUser)")
        }

        if allowLocalAdminPasswordSync, let me = meInfo, me.isAdmin {
            if effectivePass.isEmpty {
                effectivePass = "OpenList-" + String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8))
            }
            let body: [String: Any] = [
                "id": me.id,
                "username": me.username,
                "password": effectivePass,
                "base_path": me.basePath,
                "role": me.role,
                "permission": me.permission | Self.fullWebDAVPermissionMask,
                "disabled": false
            ]
            let updated: EmptyResponseData?? = try? await requestOptionalJSON(method: "POST", path: "/api/admin/user/update", bodyObject: body, requiresAuth: true)
            if updated != nil {
                _ = try? await login(username: me.username, password: effectivePass)
                status = await probeWebDAVAuth(url: normalizedDAV, username: effectiveUser, password: effectivePass)
                if status == 207 || status == 200 {
                    return (true, effectivePass, "Local WebDAV password resynced & verified (\(status))")
                }
            }
        }
        return (false, effectivePass, "WebDAV 凭据预检返回 HTTP \(status)（user=\(effectiveUser)）")
    }

    private func probeWebDAVAuth(url: URL, username: String, password: String) async -> Int {
        var req = URLRequest(url: url)
        req.httpMethod = "PROPFIND"
        req.timeoutInterval = 8
        req.setValue("0", forHTTPHeaderField: "Depth")
        req.setValue("application/xml", forHTTPHeaderField: "Content-Type")
        if !username.isEmpty && !password.isEmpty {
            let b64 = Data("\(username):\(password)".utf8).base64EncodedString()
            req.setValue("Basic \(b64)", forHTTPHeaderField: "Authorization")
        }
        req.httpBody = Data("""
        <?xml version="1.0" encoding="utf-8"?><d:propfind xmlns:d="DAV:"><d:prop><d:resourcetype/></d:prop></d:propfind>
        """.utf8)
        do {
            let (_, resp) = try await session.data(for: req)
            return (resp as? HTTPURLResponse)?.statusCode ?? 503
        } catch {
            return 503
        }
    }

    // MARK: - File System APIs

    public func listDirectory(
        path: String,
        password: String = "",
        page: Int = 1,
        perPage: Int = 100,
        refresh: Bool = false
    ) async throws -> DirectoryListing {
        let normPath = OpenListPath.normalize(path)
        let body: [String: Any] = [
            "path": normPath,
            "password": password,
            "page": page,
            "per_page": perPage,
            "refresh": refresh
        ]
        let data: FSListResponseData = try await requestJSON(
            method: "POST",
            path: "/api/fs/list",
            bodyObject: body,
            requiresAuth: true,
            timeoutInterval: 180
        )
        let provider = data.provider ?? ""
        let canWrite = data.write ?? false
        let items = (data.content ?? []).map {
            $0.toDomain(parentPath: normPath, provider: provider, canWrite: canWrite)
        }
        return DirectoryListing(
            path: normPath,
            items: items,
            total: data.total ?? items.count,
            provider: provider,
            canWrite: canWrite,
            readme: data.readme ?? ""
        )
    }

    /// Auto-paginated listing fetching all entries in a directory cleanly without truncation.
    public func listAllEntries(
        path: String,
        password: String = "",
        perPage: Int = 250,
        refresh: Bool = false
    ) async throws -> DirectoryListing {
        try await listAllEntriesProgressive(
            path: path,
            password: password,
            perPage: perPage,
            refresh: refresh,
            onBatch: nil
        )
    }

    /// Progressive paginated listing optimized for huge cloud folders (thousands of items):
    /// - Uses extended 180s request timeout for OpenList upstream cloud-drive pagination
    /// - Retries a transient timeout on any page once before failing
    /// - Emits partial batches immediately via `onBatch` so the UI displays Page 1 right away!
    public func listAllEntriesProgressive(
        path: String,
        password: String = "",
        perPage: Int = 250,
        refresh: Bool = false,
        onBatch: (@Sendable (DirectoryListing, Int) -> Void)? = nil
    ) async throws -> DirectoryListing {
        var page = 1
        var allItems: [RemoteFileItem] = []
        var provider = ""
        var canWrite = false
        var readme = ""
        var total = 0

        while true {
            try Task.checkCancellation()
            let batch: DirectoryListing
            do {
                batch = try await listDirectory(
                    path: path,
                    password: password,
                    page: page,
                    perPage: perPage,
                    refresh: page == 1 ? refresh : false
                )
            } catch OpenListError.networkError {
                // Retry once on transient timeout/reset for huge upstream cloud directories
                try Task.checkCancellation()
                try? await Task.sleep(nanoseconds: 800_000_000)
                try Task.checkCancellation()
                batch = try await listDirectory(
                    path: path,
                    password: password,
                    page: page,
                    perPage: perPage,
                    refresh: false
                )
            }

            provider = batch.provider
            canWrite = batch.canWrite
            if page == 1 { readme = batch.readme }
            total = max(batch.total, allItems.count + batch.items.count)
            allItems.append(contentsOf: batch.items)

            let partial = DirectoryListing(
                path: path,
                items: allItems,
                total: total,
                provider: provider,
                canWrite: canWrite,
                readme: readme
            )
            onBatch?(partial, page)

            if batch.items.isEmpty || allItems.count >= batch.total || batch.items.count < perPage {
                break
            }
            page += 1
        }

        return DirectoryListing(
            path: path,
            items: allItems,
            total: total,
            provider: provider,
            canWrite: canWrite,
            readme: readme
        )
    }

    public func getItem(path: String, password: String = "") async throws -> RemoteFileItem {
        let normPath = OpenListPath.normalize(path)
        let body: [String: Any] = [
            "path": normPath,
            "password": password
        ]
        let data: FSGetResponseData = try await requestJSON(
            method: "POST",
            path: "/api/fs/get",
            bodyObject: body,
            requiresAuth: true
        )
        return data.toDomain(path: normPath)
    }

    public func mkdir(path: String) async throws {
        let normPath = OpenListPath.normalize(path)
        let _: EmptyResponseData? = try await requestOptionalJSON(
            method: "POST",
            path: "/api/fs/mkdir",
            bodyObject: ["path": normPath],
            requiresAuth: true
        )
    }

    public func rename(path: String, newName: String) async throws {
        let normPath = OpenListPath.normalize(path)
        let _: EmptyResponseData? = try await requestOptionalJSON(
            method: "POST",
            path: "/api/fs/rename",
            bodyObject: ["path": normPath, "name": newName],
            requiresAuth: true
        )
    }

    public func move(srcDir: String, dstDir: String, names: [String]) async throws {
        let _: EmptyResponseData? = try await requestOptionalJSON(
            method: "POST",
            path: "/api/fs/move",
            bodyObject: [
                "src_dir": OpenListPath.normalize(srcDir),
                "dst_dir": OpenListPath.normalize(dstDir),
                "names": names
            ],
            requiresAuth: true
        )
    }

    public func copy(srcDir: String, dstDir: String, names: [String]) async throws -> [OpenListServerTask] {
        let data: FSCopyResponseData? = try await requestOptionalJSON(
            method: "POST",
            path: "/api/fs/copy",
            bodyObject: [
                "src_dir": OpenListPath.normalize(srcDir),
                "dst_dir": OpenListPath.normalize(dstDir),
                "names": names
            ],
            requiresAuth: true
        )
        return data?.tasks ?? []
    }

    public func getCopyTaskInfo(taskID: String) async throws -> OpenListServerTask {
        let encodedID = taskID.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? taskID
        return try await requestJSON(
            method: "POST",
            path: "/api/task/copy/info?tid=\(encodedID)",
            bodyObject: nil,
            requiresAuth: true
        )
    }

    public func remove(dir: String, names: [String]) async throws {
        let _: EmptyResponseData? = try await requestOptionalJSON(
            method: "POST",
            path: "/api/fs/remove",
            bodyObject: [
                "dir": OpenListPath.normalize(dir),
                "names": names
            ],
            requiresAuth: true
        )
    }

    public func search(
        parent: String = "/",
        keywords: String,
        scope: Int = 0, // 0=all, 1=folders, 2=files
        page: Int = 1,
        perPage: Int = 100
    ) async throws -> [RemoteFileItem] {
        let data: FSSearchResponseData = try await requestJSON(
            method: "POST",
            path: "/api/fs/search",
            bodyObject: [
                "parent": OpenListPath.normalize(parent),
                "keywords": keywords,
                "scope": scope,
                "page": page,
                "per_page": perPage,
                "password": ""
            ],
            requiresAuth: true
        )
        return (data.content ?? []).map { $0.toDomain() }
    }

    // MARK: - Admin Storage APIs

    public func listStorages() async throws -> [StorageMountInfo] {
        let data: StorageListResponseData = try await requestJSON(
            method: "GET",
            path: "/api/admin/storage/list",
            bodyObject: nil,
            requiresAuth: true
        )
        return (data.content ?? []).map { $0.toDomain() }
    }

    public func createLocalStorage(
        mountPath: String,
        rootFolderPath: String,
        remark: String = ""
    ) async throws -> Int {
        let additionObj: [String: Any] = [
            "root_folder_path": rootFolderPath,
            "thumbnail": false,
            "thumb_cache_folder": "",
            "show_hidden": true,
            "mkdir_perm": "777",
            "recycle_bin_path": ""
        ]
        let additionData = try JSONSerialization.data(withJSONObject: additionObj)
        let additionJSON = String(data: additionData, encoding: .utf8) ?? "{}"

        let payload: [String: Any] = [
            "mount_path": OpenListPath.normalize(mountPath),
            "order": 0,
            "remark": remark,
            "cache_expiration": 30,
            "web_proxy": false,
            "webdav_policy": "302_redirect",
            "down_proxy_url": "",
            "order_by": "",
            "order_direction": "",
            "extract_folder": "",
            "enable_sign": false,
            "driver": "Local",
            "addition": additionJSON
        ]
        let res: StorageCreateResponseData = try await requestJSON(
            method: "POST",
            path: "/api/admin/storage/create",
            bodyObject: payload,
            requiresAuth: true
        )
        return res.id
    }

    public func deleteStorage(id: Int) async throws {
        let _: EmptyResponseData? = try await requestOptionalJSON(
            method: "POST",
            path: "/api/admin/storage/delete?id=\(id)",
            bodyObject: nil,
            requiresAuth: true
        )
    }

    public func setStorageEnabled(id: Int, enabled: Bool) async throws {
        let endpoint = enabled ? "/api/admin/storage/enable?id=\(id)" : "/api/admin/storage/disable?id=\(id)"
        let _: EmptyResponseData? = try await requestOptionalJSON(
            method: "POST",
            path: endpoint,
            bodyObject: nil,
            requiresAuth: true
        )
    }

    // MARK: - Streaming Upload with Mandatory Upload Confirmation

    /// Streams `localFileURL` directly to `PUT /api/fs/put` without loading the file into RAM.
    /// After HTTP 200, explicitly confirms upload success by querying `POST /api/fs/get` and validating size
    /// (and checksum if the backend driver provides one).
    public func uploadFileStream(
        localFileURL: URL,
        remotePath: String,
        asTask: Bool = false,
        verifyChecksum: Bool = true,
        progressHandler: TransferProgressHandler? = nil
    ) async throws -> RemoteFileItem {
        let normPath = OpenListPath.normalize(remotePath)
        guard let url = URL(string: "/api/fs/put", relativeTo: baseURL) else {
            throw OpenListError.invalidURL(baseURL.absoluteString)
        }
        let attrs = try FileManager.default.attributesOfItem(atPath: localFileURL.path)
        let fileSize = (attrs[.size] as? NSNumber)?.int64Value ?? 0

        var request = URLRequest(url: url)
        request.httpMethod = "PUT"
        if let token = authToken, !token.isEmpty {
            request.setValue(token, forHTTPHeaderField: "Authorization")
        }
        request.setValue(OpenListPath.headerEncoded(normPath), forHTTPHeaderField: "File-Path")
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        request.setValue("\(fileSize)", forHTTPHeaderField: "Content-Length")
        request.setValue(asTask ? "true" : "false", forHTTPHeaderField: "As-Task")

        let startTime = Date()
        let delegate = UploadProgressDelegate(totalBytes: fileSize, startTime: startTime, handler: progressHandler)

        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await session.upload(for: request, fromFile: localFileURL, delegate: delegate)
        } catch is CancellationError {
            throw OpenListError.cancelled
        } catch {
            throw OpenListError.networkError(error.localizedDescription)
        }

        try validateHTTPAndEnvelope(data: data, response: response)
        progressHandler?(fileSize, fileSize, Double(fileSize) / max(0.001, Date().timeIntervalSince(startTime)))

        // Upload Confirmation: re-read metadata from OpenList to prove persistence before marking synced.
        // Cloud drives with eventual consistency or cached listings may need one refresh retry.
        let confirmed: RemoteFileItem
        do {
            confirmed = try await getItem(path: normPath)
        } catch OpenListError.notFound {
            _ = try? await listDirectory(path: OpenListPath.parent(of: normPath), page: 1, perPage: 1, refresh: true)
            do {
                confirmed = try await getItem(path: normPath)
            } catch {
                throw OpenListError.uploadVerificationFailed("上传返回成功，但云端确认读取失败: \(error.localizedDescription)")
            }
        } catch {
            throw OpenListError.uploadVerificationFailed("上传返回成功，但云端确认读取失败: \(error.localizedDescription)")
        }

        if confirmed.size != fileSize && confirmed.size >= 0 {
            throw OpenListError.uploadVerificationFailed(
                "云端文件大小不匹配（本地 \(fileSize) 字节，云端 \(confirmed.size) 字节）"
            )
        }

        if verifyChecksum, let remoteHash = confirmed.preferredHash {
            let valid = (try? ChecksumVerifier.verify(
                fileURL: localFileURL,
                algorithm: remoteHash.algorithm,
                expectedHex: remoteHash.value
            )) ?? true
            if !valid {
                let actual = (try? ChecksumVerifier.hash(of: localFileURL, algorithm: remoteHash.algorithm)) ?? "unknown"
                throw OpenListError.checksumMismatch(
                    algorithm: remoteHash.algorithm,
                    expected: remoteHash.value,
                    actual: actual
                )
            }
        }

        return confirmed
    }

    // MARK: - Streaming Download with Range Resume & Atomic Local Write

    /// Lightweight HTTP Range byte reader (e.g., 64KB header fetch for EXIF & embedded thumbnail extraction
    /// without downloading full 10MB+ images over OpenList `crypt` or cloud mounts).
    public func downloadRange(
        item: RemoteFileItem,
        offset: Int64 = 0,
        length: Int64 = 65536
    ) async throws -> Data {
        guard length > 0 else { return Data() }
        let proxyURL = try buildProxyStreamURL(remotePath: item.path, sign: item.sign)
        let preferProxy = Self.requiresDriverProxy(provider: item.provider)
            || (item.provider?.lowercased().contains("crypt") == true)
        let primaryURL: URL
        if !preferProxy, let raw = item.rawURL, !raw.isEmpty, let u = URL(string: raw) {
            primaryURL = u
        } else {
            primaryURL = proxyURL
        }

        let endByte = item.size > 0 ? min(item.size - 1, offset + length - 1) : (offset + length - 1)
        func fetch(url: URL) async throws -> (Data, HTTPURLResponse) {
            var req = URLRequest(url: url)
            req.httpMethod = "GET"
            req.timeoutInterval = 20
            req.setValue("bytes=\(offset)-\(max(offset, endByte))", forHTTPHeaderField: "Range")
            if url.host == baseURL.host, let token = authToken, !token.isEmpty {
                req.setValue(token, forHTTPHeaderField: "Authorization")
            }
            let (data, resp) = try await session.data(for: req)
            guard let http = resp as? HTTPURLResponse else {
                throw OpenListError.networkError("无效的 HTTP 响应")
            }
            return (data, http)
        }

        var (data, http) = try await fetch(url: primaryURL)
        if [401, 403, 410, 412, 416].contains(http.statusCode), primaryURL != proxyURL {
            (data, http) = try await fetch(url: proxyURL)
        }
        guard http.statusCode == 200 || http.statusCode == 206 else {
            throw OpenListError.serverError(code: http.statusCode, message: "Range 读取失败 HTTP \(http.statusCode)")
        }
        if data.count > Int(length) {
            return data.prefix(Int(length))
        }
        return data
    }

    /// Streams a remote file to a temporary `.openlistdrive.tmp` file (supporting HTTP Range resume when available),
    /// verifies size & backend checksum, and atomically replaces `destinationURL`.
    public func downloadFileStream(
        remotePath: String,
        destinationURL: URL,
        resumeTempURL: URL? = nil,
        verifyChecksum: Bool = true,
        throttle: BandwidthThrottle? = nil,
        progressHandler: TransferProgressHandler? = nil
    ) async throws -> RemoteFileItem {
        let item = try await getItem(path: remotePath)
        guard !item.isDir else {
            throw OpenListError.serverError(code: 400, message: "不能直接下载目录: \(remotePath)")
        }

        let proxyURL = try buildProxyStreamURL(remotePath: remotePath, sign: item.sign)
        let preferProxy = Self.requiresDriverProxy(provider: item.provider)

        let downloadURL: URL
        if !preferProxy, let raw = item.rawURL, !raw.isEmpty, let u = URL(string: raw) {
            downloadURL = u
        } else {
            downloadURL = proxyURL
        }

        let fm = FileManager.default
        try fm.createDirectory(at: destinationURL.deletingLastPathComponent(), withIntermediateDirectories: true)

        let tempURL = resumeTempURL ?? destinationURL
            .deletingLastPathComponent()
            .appendingPathComponent(".\(destinationURL.lastPathComponent).\(UUID().uuidString).openlistdrive.tmp")

        var existingOffset: Int64 = 0
        if fm.fileExists(atPath: tempURL.path),
           let attrs = try? fm.attributesOfItem(atPath: tempURL.path),
           let sz = (attrs[.size] as? NSNumber)?.int64Value,
           sz > 0, (item.size <= 0 || sz < item.size) {
            existingOffset = sz
        }

        func makeDownloadRequest(url: URL) -> URLRequest {
            var req = URLRequest(url: url)
            req.httpMethod = "GET"
            if url.host == baseURL.host, let token = authToken, !token.isEmpty {
                req.setValue(token, forHTTPHeaderField: "Authorization")
            }
            if existingOffset > 0 {
                req.setValue("bytes=\(existingOffset)-", forHTTPHeaderField: "Range")
            }
            return req
        }

        var bytesStream: URLSession.AsyncBytes
        var response: URLResponse
        do {
            (bytesStream, response) = try await session.bytes(for: makeDownloadRequest(url: downloadURL))
        } catch is CancellationError {
            throw OpenListError.cancelled
        } catch {
            throw OpenListError.networkError(error.localizedDescription)
        }

        // Automatic fallback to OpenList's /p/<path>?force=1&d=1 proxy when direct CDN rejects
        // missing driver headers (e.g., Quark/UC HTTP 412 Precondition Failed, Baidu/115 HTTP 403).
        if let initialHTTP = response as? HTTPURLResponse,
           [401, 403, 410, 412].contains(initialHTTP.statusCode),
           downloadURL != proxyURL {
            do {
                (bytesStream, response) = try await session.bytes(for: makeDownloadRequest(url: proxyURL))
            } catch is CancellationError {
                throw OpenListError.cancelled
            } catch {
                throw OpenListError.networkError(error.localizedDescription)
            }
        }

        guard let http = response as? HTTPURLResponse else {
            throw OpenListError.networkError("无效的 HTTP 响应")
        }
        if http.statusCode == 401 {
            throw OpenListError.authExpired("下载链接鉴权失败 (HTTP 401)")
        }
        if http.statusCode == 404 {
            throw OpenListError.notFound("下载资源不存在 (HTTP 404)")
        }
        guard http.statusCode == 200 || http.statusCode == 206 else {
            throw OpenListError.serverError(code: http.statusCode, message: "下载失败 HTTP \(http.statusCode)")
        }

        let isResumed = (http.statusCode == 206 && existingOffset > 0)
        if !isResumed {
            existingOffset = 0
            fm.createFile(atPath: tempURL.path, contents: nil)
        }

        let fileHandle = try FileHandle(forWritingTo: tempURL)
        defer { try? fileHandle.close() }
        if isResumed {
            try fileHandle.seekToEnd()
        } else {
            try fileHandle.truncate(atOffset: 0)
        }

        let totalExpected = item.size > 0 ? item.size : max(0, http.expectedContentLength + existingOffset)
        var writtenBytes: Int64 = existingOffset
        let startTime = Date()
        var buffer = Data()
        buffer.reserveCapacity(256 * 1024)
        var lastProgressEmit = Date()

        do {
            for try await byte in bytesStream {
                try Task.checkCancellation()
                buffer.append(byte)
                if buffer.count >= 128 * 1024 {
                    if let throttle {
                        try await throttle.consume(bytes: buffer.count)
                    }
                    try fileHandle.write(contentsOf: buffer)
                    writtenBytes += Int64(buffer.count)
                    buffer.removeAll(keepingCapacity: true)

                    let now = Date()
                    if now.timeIntervalSince(lastProgressEmit) >= 0.15 {
                        let elapsed = max(0.001, now.timeIntervalSince(startTime))
                        let speed = Double(writtenBytes - existingOffset) / elapsed
                        progressHandler?(writtenBytes, totalExpected, speed)
                        lastProgressEmit = now
                    }
                }
            }
            if !buffer.isEmpty {
                if let throttle {
                    try await throttle.consume(bytes: buffer.count)
                }
                try fileHandle.write(contentsOf: buffer)
                writtenBytes += Int64(buffer.count)
                buffer.removeAll()
            }
            try fileHandle.synchronize()
            try fileHandle.close()
        } catch is CancellationError {
            throw OpenListError.cancelled
        } catch {
            throw OpenListError.networkError("下载流中断: \(error.localizedDescription)")
        }

        if item.size > 0 && writtenBytes != item.size {
            throw OpenListError.networkError("下载不完整：期望 \(item.size) 字节，实际接收 \(writtenBytes) 字节")
        }

        if verifyChecksum, let remoteHash = item.preferredHash {
            let valid = try ChecksumVerifier.verify(
                fileURL: tempURL,
                algorithm: remoteHash.algorithm,
                expectedHex: remoteHash.value
            )
            if !valid {
                let actual = (try? ChecksumVerifier.hash(of: tempURL, algorithm: remoteHash.algorithm)) ?? "unknown"
                try? fm.removeItem(at: tempURL)
                throw OpenListError.checksumMismatch(
                    algorithm: remoteHash.algorithm,
                    expected: remoteHash.value,
                    actual: actual
                )
            }
        }

        // Atomic replace into final destination
        if fm.fileExists(atPath: destinationURL.path) {
            _ = try fm.replaceItemAt(destinationURL, withItemAt: tempURL)
        } else {
            try fm.moveItem(at: tempURL, to: destinationURL)
        }

        let elapsed = max(0.001, Date().timeIntervalSince(startTime))
        progressHandler?(writtenBytes, totalExpected, Double(writtenBytes - existingOffset) / elapsed)
        return item
    }

    public func buildProxyStreamURL(remotePath: String, sign: String = "") throws -> URL {
        let norm = OpenListPath.normalize(remotePath)
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
            throw OpenListError.invalidURL(remotePath)
        }
        components.path = "/p" + norm
        var items = [
            URLQueryItem(name: "force", value: "1"),
            URLQueryItem(name: "d", value: "1")
        ]
        if !sign.isEmpty {
            items.append(URLQueryItem(name: "sign", value: sign))
        }
        components.queryItems = items
        components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        guard let url = components.url else {
            throw OpenListError.invalidURL(remotePath)
        }
        return url
    }

    private static func requiresDriverProxy(provider: String?) -> Bool {
        guard let p = provider?.lowercased(), !p.isEmpty else { return false }
        return p == "quark" || p == "quarkoruc" || p == "uc"
            || p.hasPrefix("baidunetdisk") || p.hasPrefix("115")
    }

    // MARK: - Internal HTTP Helpers

    private func requestJSON<T: Decodable>(
        method: String,
        path: String,
        bodyObject: [String: Any]?,
        requiresAuth: Bool,
        timeoutInterval: TimeInterval? = nil
    ) async throws -> T {
        let result: T? = try await requestOptionalJSON(
            method: method,
            path: path,
            bodyObject: bodyObject,
            requiresAuth: requiresAuth,
            timeoutInterval: timeoutInterval
        )
        guard let value = result else {
            throw OpenListError.decodingError("接口 \(path) 返回了空的 data 字段")
        }
        return value
    }

    private func requestOptionalJSON<T: Decodable>(
        method: String,
        path: String,
        bodyObject: [String: Any]?,
        requiresAuth: Bool,
        timeoutInterval: TimeInterval? = nil
    ) async throws -> T? {
        guard let url = URL(string: path, relativeTo: baseURL) else {
            throw OpenListError.invalidURL(baseURL.absoluteString + path)
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        if let timeoutInterval {
            request.timeoutInterval = timeoutInterval
        }
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if requiresAuth, let token = authToken, !token.isEmpty {
            request.setValue(token, forHTTPHeaderField: "Authorization")
        }
        if let bodyObject {
            request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: bodyObject)
        }

        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await session.data(for: request)
        } catch is CancellationError {
            throw OpenListError.cancelled
        } catch {
            throw OpenListError.networkError(error.localizedDescription)
        }

        guard let http = response as? HTTPURLResponse else {
            throw OpenListError.networkError("无效的 HTTP 响应")
        }
        if http.statusCode == 401 {
            throw OpenListError.authExpired("HTTP 401 Unauthorized")
        }
        if http.statusCode >= 500 {
            throw OpenListError.serverError(code: http.statusCode, message: "HTTP \(http.statusCode)")
        }

        let envelope: OpenListEnvelope<T>
        do {
            envelope = try decoder.decode(OpenListEnvelope<T>.self, from: data)
        } catch {
            let snippet = String(data: data.prefix(300), encoding: .utf8) ?? ""
            throw OpenListError.decodingError("\(error.localizedDescription) | 原始响应: \(snippet)")
        }

        guard envelope.code == 200 else {
            throw OpenListError.fromAPIResponse(code: envelope.code, message: envelope.message)
        }
        return envelope.data
    }

    private func validateHTTPAndEnvelope(data: Data, response: URLResponse) throws {
        guard let http = response as? HTTPURLResponse else {
            throw OpenListError.networkError("无效的 HTTP 响应")
        }
        if http.statusCode == 401 {
            throw OpenListError.authExpired("HTTP 401")
        }
        let envelope: OpenListEnvelope<EmptyResponseData>
        do {
            envelope = try decoder.decode(OpenListEnvelope<EmptyResponseData>.self, from: data)
        } catch {
            if http.statusCode == 200 { return }
            throw OpenListError.serverError(code: http.statusCode, message: "上传响应解析失败")
        }
        guard envelope.code == 200 else {
            throw OpenListError.fromAPIResponse(code: envelope.code, message: envelope.message)
        }
    }
}

private final class UploadProgressDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let totalBytes: Int64
    private let startTime: Date
    private let handler: TransferProgressHandler?

    init(totalBytes: Int64, startTime: Date, handler: TransferProgressHandler?) {
        self.totalBytes = totalBytes
        self.startTime = startTime
        self.handler = handler
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didSendBodyData bytesSent: Int64,
        totalBytesSent: Int64,
        totalBytesExpectedToSend: Int64
    ) {
        let elapsed = max(0.001, Date().timeIntervalSince(startTime))
        let expected = totalBytesExpectedToSend > 0 ? totalBytesExpectedToSend : totalBytes
        handler?(totalBytesSent, expected, Double(totalBytesSent) / elapsed)
    }
}
