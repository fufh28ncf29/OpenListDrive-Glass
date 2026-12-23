import Foundation
import Security

public enum NasEndpointKind: Int, Codable, CaseIterable, Sendable {
    case lan = 0
    case tailscale = 1
    case publicHttps = 2

    public var displayName: String {
        switch self {
        case .lan: return "局域网"
        case .tailscale: return "Tailscale"
        case .publicHttps: return "公网 HTTPS"
        }
    }
}

public struct NasEndpointConfig: Identifiable, Codable, Hashable, Sendable {
    public let id: String
    public let kind: NasEndpointKind
    public let baseURL: String
    public let basePathPrefix: String
    public let enabled: Bool
    public let expectedIdentityFingerprint: String?

    public init(id: String, kind: NasEndpointKind, baseURL: String, basePathPrefix: String = "", enabled: Bool = true, expectedIdentityFingerprint: String? = nil) {
        self.id = id
        self.kind = kind
        self.baseURL = baseURL
        self.basePathPrefix = basePathPrefix
        self.enabled = enabled
        self.expectedIdentityFingerprint = expectedIdentityFingerprint
    }

    public var normalizedBaseURL: String {
        let b = baseURL.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let p = basePathPrefix.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return p.isEmpty ? b : "\(b)/\(p)"
    }
}

public struct NasRouteProbeResult: Sendable {
    public let endpoint: NasEndpointConfig?
    public let isVerified: Bool
    public let allowCredentials: Bool
    public let routeLabel: String
    public let latencyMs: Int
    public let statusMessage: String
}

public struct OpenListOfflineTaskItem: Identifiable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let creator: String
    public let state: Int
    public let stageLabel: String
    public let isTransferStage: Bool
    public let status: String
    public let progress: Double
    public let totalBytes: Int64
    public let error: String
}

public struct QbTorrentItem: Identifiable, Hashable, Sendable {
    public var id: String { hash }
    public let hash: String
    public let name: String
    public let state: String
    public let stageLabel: String
    public let progress: Double
    public let dlSpeed: Int64
    public let upSpeed: Int64
    public let size: Int64
    public let ratio: Double
    public let category: String
    public let savePath: String
}

public struct DsmHealthSnapshot: Sendable {
    public let cpuPercent: Double
    public let memoryPercent: Double
    public let volumesSummary: [String]
    public let disksSummary: [String]
}

public struct DsmContainerItem: Identifiable, Hashable, Sendable {
    public var id: String { name }
    public let name: String
    public let image: String
    public let status: String
    public let isRunning: Bool
    public let impactWarning: String?
}

public struct TailscaleDeviceItem: Identifiable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let hostname: String
    public let os: String
    public let addressesDisplay: String
    public let statusLabel: String
    public let lastSeen: String
}

private final class SafeNoRedirectDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        // Strictly block cross-origin or HTTPS->HTTP redirects before sending credentials
        guard let orig = task.originalRequest?.url, let next = request.url,
              orig.host?.lowercased() == next.host?.lowercased(),
              orig.port == next.port,
              !(orig.scheme?.lowercased() == "https" && next.scheme?.lowercased() != "https") else {
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }
}

/// Clean-room Swift actor implementing Remote OpenList Aria2 offline downloads, qBittorrent 4.x/5.x WebUI API,
/// Synology DSM Web API (Auth + OTP + Health + Container Manager), and Tailscale smart routing & read-only devices.
public actor NasMultiServiceClient {
    private let session: URLSession
    private var submissionLedger: [String: Date] = [:]
    private var qbApiVersions: [String: String] = [:]

    public init() {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 18
        cfg.httpCookieAcceptPolicy = .always
        cfg.httpShouldSetCookies = true
        self.session = URLSession(configuration: cfg, delegate: SafeNoRedirectDelegate(), delegateQueue: nil)
    }

    // MARK: - 1. Tailscale / LAN / Public HTTPS Smart Route Probing

    public func probeBestEndpoint(endpoints: [NasEndpointConfig], probePath: String, manualID: String? = nil) async -> NasRouteProbeResult {
        let enabled = endpoints.filter { $0.enabled && !$0.baseURL.trimmingCharacters(in: .whitespaces).isEmpty }
        guard !enabled.isEmpty else {
            return NasRouteProbeResult(endpoint: nil, isVerified: false, allowCredentials: false, routeLabel: "未配置线路", latencyMs: -1, statusMessage: "尚未配置候选地址")
        }
        let ordered: [NasEndpointConfig]
        if let manualID, let manual = enabled.first(where: { $0.id == manualID }) {
            ordered = [manual]
        } else {
            ordered = enabled.sorted { $0.kind.rawValue < $1.kind.rawValue }
        }

        var securityBlocked: NasRouteProbeResult?
        var lastError = "所有线路均不可达"
        for ep in ordered {
            let urlStr = ep.normalizedBaseURL + "/" + probePath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            guard let url = URL(string: urlStr) else { continue }
            var req = URLRequest(url: url)
            req.timeoutInterval = 4
            let start = Date()
            do {
                let (data, resp) = try await session.data(for: req)
                let ms = Int(Date().timeIntervalSince(start) * 1000)
                guard let http = resp as? HTTPURLResponse else { continue }
                if (300..<400).contains(http.statusCode) {
                    securityBlocked = NasRouteProbeResult(endpoint: ep, isVerified: false, allowCredentials: false, routeLabel: "\(ep.kind.displayName)（安全拦截）", latencyMs: ms, statusMessage: "检测到未授权重定向，已禁止发送凭据")
                    continue
                }
                let text = String(data: data, encoding: .utf8) ?? ""
                if let expected = ep.expectedIdentityFingerprint, !expected.isEmpty,
                   !text.localizedCaseInsensitiveContains(expected) {
                    securityBlocked = NasRouteProbeResult(endpoint: ep, isVerified: false, allowCredentials: false, routeLabel: "\(ep.kind.displayName)（身份不匹配）", latencyMs: ms, statusMessage: "同地址响应身份不匹配，已禁止发送凭据")
                    continue
                }
                if http.statusCode < 500 {
                    return NasRouteProbeResult(endpoint: ep, isVerified: true, allowCredentials: true, routeLabel: ep.kind.displayName, latencyMs: ms, statusMessage: "已连接 \(ep.kind.displayName) (\(ms)ms)")
                }
                lastError = "\(ep.kind.displayName) HTTP \(http.statusCode)"
            } catch {
                lastError = "\(ep.kind.displayName): \(error.localizedDescription)"
            }
        }
        return securityBlocked ?? NasRouteProbeResult(endpoint: ordered.first, isVerified: false, allowCredentials: false, routeLabel: "离线", latencyMs: -1, statusMessage: lastError)
    }

    // MARK: - 2. Remote OpenList Aria2 Offline Download

    public func fetchOfflineDownloadTools(baseURL: String, token: String?, targetPath: String = "/") async throws -> [String] {
        let base = baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let encoded = targetPath.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? "/"
        guard let url = URL(string: "\(base)/api/public/offline_download_tools?path=\(encoded)") else { return [] }
        var req = URLRequest(url: url)
        if let token, !token.isEmpty { req.setValue(token, forHTTPHeaderField: "Authorization") }
        let (data, _) = try await session.data(for: req)
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tools = json["data"] as? [String] else { return [] }
        return tools
    }

    public func submitOfflineDownload(
        serviceInstanceID: String,
        baseURL: String,
        token: String?,
        targetPath: String,
        urls: [String],
        tool: String = "aria2",
        deletePolicy: String = "delete_on_upload_succeed"
    ) async -> (accepted: Bool, pendingVerification: Bool, taskIDs: [String], message: String) {
        let clean = Array(Set(urls.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter {
            let l = $0.lowercased()
            return l.hasPrefix("http://") || l.hasPrefix("https://") || l.hasPrefix("magnet:?")
        })).sorted()
        guard !clean.isEmpty else {
            return (false, false, [], "请输入至少一条有效的 HTTP / HTTPS / 磁力链接")
        }
        let normPath = targetPath.hasPrefix("/") ? targetPath : "/" + targetPath
        let key = "\(serviceInstanceID)|\(normPath)|\(tool)|\(clean.joined(separator: "|"))"
        if let prev = submissionLedger[key], Date().timeIntervalSince(prev) < 30 {
            return (false, true, [], "检测到 30 秒内重复提交，已拦截防重；请刷新远程任务核实")
        }
        submissionLedger[key] = Date()

        let base = baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let url = URL(string: "\(base)/api/fs/add_offline_download") else {
            return (false, false, [], "无效的远程 OpenList 地址")
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let token, !token.isEmpty { req.setValue(token, forHTTPHeaderField: "Authorization") }
        let bodyObj: [String: Any] = ["urls": clean, "path": normPath, "tool": tool, "delete_policy": deletePolicy]
        req.httpBody = try? JSONSerialization.data(withJSONObject: bodyObj)

        do {
            let (data, resp) = try await session.data(for: req)
            let httpCode = (resp as? HTTPURLResponse)?.statusCode ?? 500
            let json = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
            let code = json["code"] as? Int ?? httpCode
            let msg = json["message"] as? String ?? ""
            if code != 200 {
                submissionLedger.removeValue(forKey: key)
                return (false, false, [], "远程提交失败 (\(code))：\(msg)")
            }
            var ids: [String] = []
            if let d = json["data"] as? [String: Any], let tasks = d["tasks"] as? [[String: Any]] {
                ids = tasks.compactMap { $0["id"] as? String }
            }
            return (true, ids.isEmpty, ids, ids.isEmpty
                    ? "NAS 已接受请求但未返回任务 ID（待核实），请刷新任务列表确认"
                    : "NAS 已接收 \(ids.count) 个 \(tool) 离线任务（目标：\(normPath)），退出客户端后 NAS 仍将继续执行")
        } catch let urlErr as URLError where urlErr.code == .timedOut {
            return (false, true, [], "提交响应超时（待核实）：已保留防重锁，请刷新远程任务列表确认，避免重复下载")
        } catch {
            submissionLedger.removeValue(forKey: key)
            return (false, false, [], "连接 NAS 失败：\(error.localizedDescription)（不会静默改为本机下载）")
        }
    }

    public func fetchOfflineTasks(baseURL: String, token: String?) async -> [OpenListOfflineTaskItem] {
        var all: [OpenListOfflineTaskItem] = []
        for (group, bucket, isTransfer) in [
            ("offline_download", "undone", false),
            ("offline_download", "done", false),
            ("offline_download_transfer", "undone", true),
            ("offline_download_transfer", "done", true)
        ] {
            let rows = await fetchTaskBucket(baseURL: baseURL, token: token, group: group, bucket: bucket, isTransfer: isTransfer)
            all.append(contentsOf: rows)
        }
        return all
    }

    public func operateOfflineTask(baseURL: String, token: String?, isTransfer: Bool, action: String, tid: String) async -> Bool {
        let base = baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let group = isTransfer ? "offline_download_transfer" : "offline_download"
        let encTid = tid.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? tid
        guard let url = URL(string: "\(base)/api/task/\(group)/\(action)?tid=\(encTid)") else { return false }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        if let token, !token.isEmpty { req.setValue(token, forHTTPHeaderField: "Authorization") }
        guard let (_, resp) = try? await session.data(for: req), let http = resp as? HTTPURLResponse else { return false }
        return (200..<300).contains(http.statusCode)
    }

    private func fetchTaskBucket(baseURL: String, token: String?, group: String, bucket: String, isTransfer: Bool) async -> [OpenListOfflineTaskItem] {
        let base = baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        for ep in ["\(base)/api/task/\(group)/\(bucket)", "\(base)/api/admin/task/\(group)/\(bucket)"] {
            guard let url = URL(string: ep) else { continue }
            var req = URLRequest(url: url)
            if let token, !token.isEmpty { req.setValue(token, forHTTPHeaderField: "Authorization") }
            guard let (data, resp) = try? await session.data(for: req),
                  let http = resp as? HTTPURLResponse, http.statusCode == 200,
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  (json["code"] as? Int) == 200,
                  let arr = json["data"] as? [[String: Any]] else { continue }
            return arr.map { el in
                let st = el["state"] as? Int ?? 0
                return OpenListOfflineTaskItem(
                    id: el["id"] as? String ?? "",
                    name: el["name"] as? String ?? "",
                    creator: el["creator"] as? String ?? "",
                    state: st,
                    stageLabel: Self.classifyOpenListStage(st, isTransfer: isTransfer),
                    isTransferStage: isTransfer,
                    status: el["status"] as? String ?? "",
                    progress: el["progress"] as? Double ?? 0,
                    totalBytes: (el["total_bytes"] as? NSNumber)?.int64Value ?? 0,
                    error: el["error"] as? String ?? ""
                )
            }
        }
        return []
    }

    public static func classifyOpenListStage(_ state: Int, isTransfer: Bool) -> String {
        if isTransfer {
            switch state {
            case 0, 1, 8, 9: return "转存中"
            case 2: return "已完成"
            case 3, 4: return "已取消"
            case 5, 6, 7: return "转存失败（可重试）"
            default: return "待核实"
            }
        }
        switch state {
        case 0, 8, 9: return "已提交"
        case 1, 3: return "下载中"
        case 2: return "下载完成 · 等待转存"
        case 4: return "已取消"
        case 5, 6, 7: return "下载失败"
        default: return "待核实"
        }
    }

    // MARK: - 3. qBittorrent 4.x / 5.x WebUI API

    public static func qbUsesV5Actions(_ webApiVersion: String) -> Bool {
        let parts = webApiVersion.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ".")
        guard let major = parts.first.flatMap({ Int($0) }) else { return false }
        let minor = parts.count > 1 ? (Int(parts[1]) ?? 0) : 0
        return major > 2 || (major == 2 && minor >= 11)
    }

    public func loginQbittorrent(baseURL: String, username: String, password: String) async -> (ok: Bool, appVersion: String, webApiVersion: String, message: String) {
        let trimmed = baseURL.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let base = trimmed.contains("://") ? trimmed : "http://\(trimmed)"

        // Step 1: Support qBittorrent LAN subnet auth bypass (no password required!)
        if let verURL = URL(string: "\(base)/api/v2/app/webapiVersion") {
            var directReq = URLRequest(url: verURL)
            directReq.setValue("\(base)/", forHTTPHeaderField: "Referer")
            directReq.setValue(base, forHTTPHeaderField: "Origin")
            if let (vd, vr) = try? await session.data(for: directReq),
               (vr as? HTTPURLResponse)?.statusCode == 200,
               let directApiVer = String(data: vd, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !directApiVer.isEmpty, !directApiVer.contains("<"), directApiVer.count <= 24 {
                let appVer = (try? String(data: await session.data(from: URL(string: "\(base)/api/v2/app/version")!).0, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                qbApiVersions[base] = directApiVer
                return (true, appVer, directApiVer, "已免密直连 qBittorrent \(appVer) (WebAPI \(directApiVer))")
            }
        }

        // Step 2: Auth required -> login with credentials + Referer/Origin
        guard let url = URL(string: "\(base)/api/v2/auth/login") else {
            return (false, "", "", "无效的 qBittorrent 地址")
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.setValue("\(base)/", forHTTPHeaderField: "Referer")
        req.setValue(base, forHTTPHeaderField: "Origin")
        let uEnc = username.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? username
        let pEnc = password.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? password
        req.httpBody = "username=\(uEnc)&password=\(pEnc)".data(using: .utf8)

        do {
            let (data, resp) = try await session.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 500
            let txt = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard code == 200, txt.caseInsensitiveCompare("Ok.") == .orderedSame else {
                return (false, "", "", "qBittorrent 登录失败 (\(code))：\(txt)")
            }
            let appVer = (try? String(data: await session.data(from: URL(string: "\(base)/api/v2/app/version")!).0, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let apiVer = (try? String(data: await session.data(from: URL(string: "\(base)/api/v2/app/webapiVersion")!).0, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "2.9.0"
            qbApiVersions[base] = apiVer
            return (true, appVer, apiVer, "已连接 qBittorrent \(appVer) (WebAPI \(apiVer))")
        } catch {
            return (false, "", "", "连接 qBittorrent 失败：\(error.localizedDescription)")
        }
    }

    public func fetchQbTorrents(baseURL: String) async -> [QbTorrentItem] {
        let base = baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let url = URL(string: "\(base)/api/v2/torrents/info"),
              let (data, _) = try? await session.data(from: url),
              let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return [] }
        return arr.map { el in
            let st = el["state"] as? String ?? ""
            return QbTorrentItem(
                hash: el["hash"] as? String ?? "",
                name: el["name"] as? String ?? "",
                state: st,
                stageLabel: Self.classifyQbStage(st),
                progress: (el["progress"] as? Double ?? 0) * 100.0,
                dlSpeed: (el["dlspeed"] as? NSNumber)?.int64Value ?? 0,
                upSpeed: (el["upspeed"] as? NSNumber)?.int64Value ?? 0,
                size: (el["size"] as? NSNumber)?.int64Value ?? 0,
                ratio: el["ratio"] as? Double ?? 0,
                category: el["category"] as? String ?? "",
                savePath: el["save_path"] as? String ?? ""
            )
        }
    }

    public func addQbMagnet(baseURL: String, urls: String, category: String = "") async -> Bool {
        let base = baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let url = URL(string: "\(base)/api/v2/torrents/add") else { return false }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        let boundary = "Boundary-\(UUID().uuidString)"
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        var body = "--\(boundary)\r\nContent-Disposition: form-data; name=\"urls\"\r\n\r\n\(urls)\r\n"
        if !category.isEmpty {
            body += "--\(boundary)\r\nContent-Disposition: form-data; name=\"category\"\r\n\r\n\(category)\r\n"
        }
        body += "--\(boundary)--\r\n"
        req.httpBody = body.data(using: .utf8)
        guard let (_, resp) = try? await session.data(for: req), let http = resp as? HTTPURLResponse else { return false }
        return (200..<300).contains(http.statusCode)
    }

    public func pauseQbTorrent(baseURL: String, hash: String) async -> Bool {
        let base = baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let apiVer = qbApiVersions[base] ?? "2.9.0"
        let path = Self.qbUsesV5Actions(apiVer) ? "/api/v2/torrents/stop" : "/api/v2/torrents/pause"
        return await postQbForm(baseURL: base, path: path, body: "hashes=\(hash)")
    }

    public func resumeQbTorrent(baseURL: String, hash: String) async -> Bool {
        let base = baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let apiVer = qbApiVersions[base] ?? "2.9.0"
        let path = Self.qbUsesV5Actions(apiVer) ? "/api/v2/torrents/start" : "/api/v2/torrents/resume"
        return await postQbForm(baseURL: base, path: path, body: "hashes=\(hash)")
    }

    public func deleteQbTorrent(baseURL: String, hash: String, deleteFiles: Bool = false, explicitlyConfirmed: Bool = false) async -> Bool {
        if deleteFiles && !explicitlyConfirmed { return false }
        let base = baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return await postQbForm(baseURL: base, path: "/api/v2/torrents/delete", body: "hashes=\(hash)&deleteFiles=\(deleteFiles ? "true" : "false")")
    }

    private func postQbForm(baseURL: String, path: String, body: String) async -> Bool {
        guard let url = URL(string: baseURL + path) else { return false }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.httpBody = body.data(using: .utf8)
        guard let (_, resp) = try? await session.data(for: req), let http = resp as? HTTPURLResponse else { return false }
        return (200..<300).contains(http.statusCode)
    }

    public static func classifyQbStage(_ raw: String) -> String {
        switch raw.trimmingCharacters(in: .whitespaces) {
        case "uploading", "stalledUP", "queuedUP", "forcedUP", "checkingUP": return "做种中"
        case "downloading", "metaDL", "forcedDL", "stalledDL", "queuedDL", "allocating", "checkingDL", "moving": return "下载中"
        case "pausedUP", "stoppedUP": return "已完成（已停止做种）"
        case "pausedDL", "stoppedDL": return "已暂停"
        case "error", "missingFiles": return "错误"
        default: return raw
        }
    }

    // MARK: - 4. Synology DSM Clean-Room Web API

    public static func containerRestartImpactWarning(name: String, image: String) -> String? {
        let c = "\(name) \(image)".lowercased()
        if c.contains("openlist") || c.contains("alist") { return "重启「\(name)」会中断当前远程 OpenList 浏览、播放与离线转存任务，确认继续？" }
        if c.contains("qbittorrent") || c.contains("qbit") { return "重启「\(name)」会暂停当前所有 BT 下载与做种任务，确认继续？" }
        if c.contains("aria2") { return "重启「\(name)」会中断正在进行的 Aria2 离线下载，确认继续？" }
        if c.contains("tailscale") || c.contains("nginx") || c.contains("caddy") || c.contains("traefik") {
            return "重启网络/反代容器「\(name)」可能导致当前远程连接短暂断开，确认继续？"
        }
        return nil
    }

    public func loginDsm(baseURL: String, username: String, password: String, otpCode: String = "", deviceID: String = "") async -> (ok: Bool, otpRequired: Bool, sid: String, did: String, message: String) {
        let base = baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let url = URL(string: "\(base)/webapi/entry.cgi") else { return (false, false, "", "", "无效 DSM 地址") }
        var pairs = [
            "api=SYNO.API.Auth", "version=6", "method=login", "session=OpenListDrive", "format=sid", "enable_device_token=yes",
            "account=\(username.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? username)",
            "passwd=\(password.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? password)"
        ]
        if !otpCode.trimmingCharacters(in: .whitespaces).isEmpty { pairs.append("otp_code=\(otpCode.trimmingCharacters(in: .whitespaces))") }
        if !deviceID.trimmingCharacters(in: .whitespaces).isEmpty { pairs.append("device_id=\(deviceID.trimmingCharacters(in: .whitespaces))") }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.httpBody = pairs.joined(separator: "&").data(using: .utf8)
        do {
            let (data, _) = try await session.data(for: req)
            let json = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
            if json["success"] as? Bool == true, let d = json["data"] as? [String: Any] {
                return (true, false, d["sid"] as? String ?? "", d["did"] as? String ?? deviceID, "DSM 登录成功")
            }
            let code = (json["error"] as? [String: Any])?["code"] as? Int ?? -1
            if [403, 404, 406, 407].contains(code) {
                return (false, true, "", deviceID, "DSM 需要二次验证（OTP 错误码 \(code)），请输入 6 位动态验证码")
            }
            return (false, false, "", "", "DSM 登录失败（错误码 \(code)），不影响 OpenList 与 qBittorrent")
        } catch {
            return (false, false, "", "", "DSM 不可达：\(error.localizedDescription)")
        }
    }

    public func fetchDsmHealth(baseURL: String, sid: String) async -> DsmHealthSnapshot {
        let base = baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let encSid = sid.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? sid
        var cpu = 0.0, mem = 0.0
        var vols: [String] = [], disks: [String] = []
        if let u = URL(string: "\(base)/webapi/entry.cgi?api=SYNO.Core.System.Utilization&version=1&method=get&_sid=\(encSid)"),
           let (data, _) = try? await session.data(from: u),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let d = json["data"] as? [String: Any] {
            if let c = d["cpu"] as? [String: Any] {
                cpu = min(100, (c["user_load"] as? Double ?? 0) + (c["system_load"] as? Double ?? 0))
            }
            if let m = d["memory"] as? [String: Any] {
                mem = m["real_usage"] as? Double ?? 0
            }
        }
        if let u = URL(string: "\(base)/webapi/entry.cgi?api=SYNO.Storage.CGI.Storage&version=1&method=load_info&_sid=\(encSid)"),
           let (data, _) = try? await session.data(from: u),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let d = json["data"] as? [String: Any] {
            if let vs = d["volumes"] as? [[String: Any]] {
                vols = vs.map { "\($0["id"] as? String ?? "volume"): \($0["status"] as? String ?? "unknown")" }
            }
            if let ds = d["disks"] as? [[String: Any]] {
                disks = ds.map { "\($0["name"] as? String ?? "Disk") · SMART=\($0["smart_status"] as? String ?? "?") · \($0["temp"] as? Int ?? 0)°C" }
            }
        }
        return DsmHealthSnapshot(cpuPercent: cpu, memoryPercent: mem, volumesSummary: vols, disksSummary: disks)
    }

    public func fetchDsmContainers(baseURL: String, sid: String) async -> (containers: [DsmContainerItem], permissionError: String?) {
        let base = baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let encSid = sid.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? sid
        guard let u = URL(string: "\(base)/webapi/entry.cgi?api=SYNO.Docker.Container&version=1&method=list&limit=100&offset=0&_sid=\(encSid)"),
              let (data, _) = try? await session.data(from: u),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              json["success"] as? Bool == true,
              let d = json["data"] as? [String: Any],
              let arr = d["containers"] as? [[String: Any]] else {
            return ([], "当前 DSM 账号可能缺少 Container Manager 权限（已局部降级）")
        }
        let items = arr.map { c -> DsmContainerItem in
            let name = c["name"] as? String ?? ""
            let img = c["image"] as? String ?? ""
            let st = c["status"] as? String ?? ""
            return DsmContainerItem(name: name, image: img, status: st, isRunning: st.lowercased() == "running", impactWarning: Self.containerRestartImpactWarning(name: name, image: img))
        }
        return (items, nil)
    }

    public func operateDsmContainer(baseURL: String, sid: String, name: String, method: String) async -> Bool {
        let base = baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let url = URL(string: "\(base)/webapi/entry.cgi") else { return false }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        let nEnc = name.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? name
        let sEnc = sid.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? sid
        req.httpBody = "api=SYNO.Docker.Container&version=1&method=\(method)&name=\(nEnc)&_sid=\(sEnc)".data(using: .utf8)
        guard let (data, _) = try? await session.data(for: req),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
        return json["success"] as? Bool == true
    }

    // MARK: - 5. Tailscale Read-Only Device API

    public func fetchTailscaleDevices(tailnet: String, apiToken: String) async -> (devices: [TailscaleDeviceItem], error: String?) {
        let tok = apiToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !tok.isEmpty else {
            return ([], "未配置 Tailscale 只读 API Token（可直接使用系统 Tailscale 客户端连接 NAS，或前往官方控制台）")
        }
        let tn = tailnet.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "-" : tailnet.trimmingCharacters(in: .whitespacesAndNewlines)
        let encTn = tn.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? "-"
        guard let url = URL(string: "https://api.tailscale.com/api/v2/tailnet/\(encTn)/devices") else { return ([], "无效 Tailnet") }
        var req = URLRequest(url: url)
        req.setValue("Bearer \(tok)", forHTTPHeaderField: "Authorization")
        do {
            let (data, resp) = try await session.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 500
            guard code == 200 else { return ([], "Tailscale API 返回 HTTP \(code)（授权可能已过期）") }
            guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let arr = json["devices"] as? [[String: Any]] else { return ([], nil) }
            let list = arr.map { d -> TailscaleDeviceItem in
                let addrs = (d["addresses"] as? [String] ?? []).joined(separator: ", ")
                let conn = d["connectedToControl"] as? Bool
                let status = conn == true ? "在线" : (conn == false ? "离线" : "未知")
                return TailscaleDeviceItem(
                    id: d["id"] as? String ?? UUID().uuidString,
                    name: d["name"] as? String ?? "",
                    hostname: d["hostname"] as? String ?? "",
                    os: d["os"] as? String ?? "",
                    addressesDisplay: addrs,
                    statusLabel: status,
                    lastSeen: d["lastSeen"] as? String ?? "未知"
                )
            }
            return (list, nil)
        } catch {
            return ([], "读取 Tailscale 设备失败：\(error.localizedDescription)")
        }
    }
}
