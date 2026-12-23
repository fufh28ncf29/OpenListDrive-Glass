import Foundation
import Security
import SwiftUI
import UIKit

struct MobileNasDeviceConfig: Identifiable, Codable, Hashable {
    var id: String = "home-nas-1"
    var name: String = "家庭群晖 NAS"
    var openListLanURL: String = ""
    var openListTailscaleURL: String = ""
    var openListPublicURL: String = ""
    var qbLanURL: String = ""
    var qbTailscaleURL: String = ""
    var qbUsername: String = ""
    var dsmLanURL: String = ""
    var dsmTailscaleURL: String = ""
    var dsmQuickConnectID: String = ""
    var dsmUsername: String = ""
    var dsmDeviceID: String = ""
    var tailscaleTailnet: String = "-"
}

struct MobileOfflineTask: Identifiable, Hashable {
    let id: String
    let name: String
    let stage: String
    let isTransfer: Bool
    let progress: Double
    let error: String
}

struct MobileQbTorrent: Identifiable, Hashable {
    var id: String { hash }
    let hash: String
    let name: String
    let stage: String
    let progress: Double
    let ratio: Double
    let category: String
}

struct MobileDsmContainer: Identifiable, Hashable {
    var id: String { name }
    let name: String
    let image: String
    let status: String
    let isRunning: Bool
    let impactWarning: String?
}

struct MobileTsDevice: Identifiable, Hashable {
    let id: String
    let name: String
    let os: String
    let addresses: String
    let status: String
}

enum MobileNasKeychain {
    private static let service = "io.openlistdrive.mobile.nas.secrets"

    static func save(_ value: String, key: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key
        ]
        SecItemDelete(query as CFDictionary)
        guard !value.isEmpty else { return }
        var item = query
        item[kSecValueData as String] = Data(value.utf8)
        SecItemAdd(item as CFDictionary, nil)
    }

    static func load(key: String) -> String {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data,
              let str = String(data: data, encoding: .utf8) else { return "" }
        return str
    }
}

private final class MobileNoRedirectDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        guard let o = task.originalRequest?.url, let n = request.url,
              o.host?.lowercased() == n.host?.lowercased(), o.port == n.port,
              !(o.scheme?.lowercased() == "https" && n.scheme?.lowercased() != "https") else {
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }
}

actor MobileNasClient {
    private let session: URLSession
    private var submissionLedger: [String: Date] = [:]
    private var qbApiVersionByBase: [String: String] = [:]

    init() {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 16
        cfg.httpCookieAcceptPolicy = .always
        cfg.httpShouldSetCookies = true
        self.session = URLSession(configuration: cfg, delegate: MobileNoRedirectDelegate(), delegateQueue: nil)
    }

    func probeBest(lan: String, ts: String, pub: String = "", probePath: String) async -> (url: String?, label: String, detail: String) {
        let candidates: [(String, String)] = [("局域网", lan), ("Tailscale", ts), ("公网 HTTPS", pub)]
            .map { ($0.0, $0.1.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "/"))) }
            .filter { !$0.1.isEmpty }
        guard !candidates.isEmpty else { return (nil, "未配置", "请点击右上角配置 NAS 地址") }
        var lastErr = "所有线路不可达"
        for (label, base) in candidates {
            guard let u = URL(string: base + "/" + probePath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))) else { continue }
            var req = URLRequest(url: u)
            req.timeoutInterval = 3.5
            let t0 = Date()
            do {
                let (_, resp) = try await session.data(for: req)
                let ms = Int(Date().timeIntervalSince(t0) * 1000)
                if let h = resp as? HTTPURLResponse, h.statusCode < 500, !(300..<400).contains(h.statusCode) {
                    return (base, label, "已验证 \(label) (\(ms)ms)")
                }
            } catch {
                lastErr = "\(label): \(error.localizedDescription)"
            }
        }
        return (nil, "离线", lastErr)
    }

    func fetchTools(baseURL: String, token: String, path: String) async -> [String] {
        let base = baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let enc = path.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? "/"
        guard let u = URL(string: "\(base)/api/public/offline_download_tools?path=\(enc)") else { return [] }
        var req = URLRequest(url: u)
        if !token.isEmpty { req.setValue(token, forHTTPHeaderField: "Authorization") }
        guard let (data, _) = try? await session.data(for: req),
              let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let arr = j["data"] as? [String] else { return [] }
        return arr
    }

    func submitAria2(siteID: String, baseURL: String, token: String, targetPath: String, rawUrls: String, tool: String) async -> (ok: Bool, msg: String) {
        let urls = Array(Set(rawUrls.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }.filter {
            let l = $0.lowercased()
            return l.hasPrefix("http://") || l.hasPrefix("https://") || l.hasPrefix("magnet:?")
        })).sorted()
        guard !urls.isEmpty else { return (false, "请输入有效的 HTTP / HTTPS / 磁力链接") }
        let normPath = targetPath.hasPrefix("/") ? targetPath : "/" + targetPath
        let key = "\(siteID)|\(normPath)|\(tool)|\(urls.joined(separator: "|"))"
        if let prev = submissionLedger[key], Date().timeIntervalSince(prev) < 30 {
            return (false, "30 秒内重复提交已拦截，请刷新远程任务列表核实")
        }
        submissionLedger[key] = Date()

        let base = baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let u = URL(string: "\(base)/api/fs/add_offline_download") else { return (false, "远程地址无效") }
        var req = URLRequest(url: u)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if !token.isEmpty { req.setValue(token, forHTTPHeaderField: "Authorization") }
        req.httpBody = try? JSONSerialization.data(withJSONObject: [
            "urls": urls, "path": normPath, "tool": tool, "delete_policy": "delete_on_upload_succeed"
        ] as [String: Any])
        do {
            let (data, resp) = try await session.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 500
            let j = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
            let apiCode = j["code"] as? Int ?? code
            guard apiCode == 200 else {
                submissionLedger.removeValue(forKey: key)
                return (false, "提交失败 (\(apiCode))：\(j["message"] as? String ?? "")")
            }
            return (true, "NAS 已接收 \(urls.count) 条 \(tool) 离线任务（目标：\(normPath)），可安全关闭手机应用")
        } catch let e as URLError where e.code == .timedOut {
            return (false, "提交响应超时（待核实），已开启防重锁，请先刷新远端任务列表")
        } catch {
            submissionLedger.removeValue(forKey: key)
            return (false, "连接 NAS 失败：\(error.localizedDescription)（不会改为本机下载）")
        }
    }

    func fetchOfflineTasks(baseURL: String, token: String) async -> [MobileOfflineTask] {
        let base = baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        var out: [MobileOfflineTask] = []
        for (group, bucket, isTransfer) in [
            ("offline_download", "undone", false), ("offline_download", "done", false),
            ("offline_download_transfer", "undone", true), ("offline_download_transfer", "done", true)
        ] {
            for ep in ["\(base)/api/task/\(group)/\(bucket)", "\(base)/api/admin/task/\(group)/\(bucket)"] {
                guard let u = URL(string: ep) else { continue }
                var req = URLRequest(url: u)
                if !token.isEmpty { req.setValue(token, forHTTPHeaderField: "Authorization") }
                guard let (data, resp) = try? await session.data(for: req),
                      (resp as? HTTPURLResponse)?.statusCode == 200,
                      let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      (j["code"] as? Int) == 200,
                      let arr = j["data"] as? [[String: Any]] else { continue }
                out.append(contentsOf: arr.map { el in
                    let st = el["state"] as? Int ?? 0
                    let label: String = isTransfer
                        ? (st == 2 ? "已完成" : ([5, 6, 7].contains(st) ? "转存失败" : "转存中"))
                        : (st == 1 ? "下载中" : (st == 2 ? "待转存" : ([5, 6, 7].contains(st) ? "下载失败" : "已提交")))
                    return MobileOfflineTask(
                        id: el["id"] as? String ?? UUID().uuidString,
                        name: el["name"] as? String ?? "",
                        stage: label,
                        isTransfer: isTransfer,
                        progress: el["progress"] as? Double ?? 0,
                        error: el["error"] as? String ?? ""
                    )
                })
                break
            }
        }
        return out
    }

    func loginQb(baseURL: String, user: String, pass: String) async -> (ok: Bool, msg: String) {
        let trimmed = baseURL.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let base = trimmed.contains("://") ? trimmed : "http://\(trimmed)"
        // Support qBittorrent LAN no-password auth bypass first!
        if let vu = URL(string: "\(base)/api/v2/app/webapiVersion") {
            var vr = URLRequest(url: vu)
            vr.setValue("\(base)/", forHTTPHeaderField: "Referer")
            vr.setValue(base, forHTTPHeaderField: "Origin")
            if let (vd, resp) = try? await session.data(for: vr),
               (resp as? HTTPURLResponse)?.statusCode == 200,
               let apiVer = String(data: vd, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !apiVer.isEmpty, !apiVer.contains("<"), apiVer.count <= 24 {
                qbApiVersionByBase[base] = apiVer
                return (true, "已免密直连 qBittorrent (WebAPI \(apiVer))")
            }
        }
        guard let u = URL(string: "\(base)/api/v2/auth/login") else { return (false, "无效地址") }
        var req = URLRequest(url: u)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.setValue("\(base)/", forHTTPHeaderField: "Referer")
        req.setValue(base, forHTTPHeaderField: "Origin")
        let uE = user.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? user
        let pE = pass.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? pass
        req.httpBody = "username=\(uE)&password=\(pE)".data(using: .utf8)
        do {
            let (d, r) = try await session.data(for: req)
            let txt = String(data: d, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard (r as? HTTPURLResponse)?.statusCode == 200, txt.caseInsensitiveCompare("Ok.") == .orderedSame else {
                return (false, "登录失败：\(txt)")
            }
            let apiVer = (try? String(data: await session.data(from: URL(string: "\(base)/api/v2/app/webapiVersion")!).0, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "2.9.0"
            qbApiVersionByBase[base] = apiVer
            return (true, "已连接 qBittorrent (WebAPI \(apiVer))")
        } catch {
            return (false, "连接失败：\(error.localizedDescription)")
        }
    }

    func fetchQbTorrents(baseURL: String) async -> [MobileQbTorrent] {
        let base = baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let u = URL(string: "\(base)/api/v2/torrents/info"),
              let (data, _) = try? await session.data(from: u),
              let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return [] }
        return arr.map { el in
            let st = el["state"] as? String ?? ""
            let label = ["uploading", "stalledUP", "queuedUP", "forcedUP"].contains(st) ? "做种中" :
                        (["downloading", "metaDL", "stalledDL", "forcedDL"].contains(st) ? "下载中" :
                        (["pausedUP", "stoppedUP"].contains(st) ? "已完成" : (["pausedDL", "stoppedDL"].contains(st) ? "已暂停" : st)))
            return MobileQbTorrent(
                hash: el["hash"] as? String ?? "",
                name: el["name"] as? String ?? "",
                stage: label,
                progress: (el["progress"] as? Double ?? 0) * 100.0,
                ratio: el["ratio"] as? Double ?? 0,
                category: el["category"] as? String ?? ""
            )
        }
    }

    func qbAction(baseURL: String, hash: String, kind: String, deleteFiles: Bool = false) async -> Bool {
        let base = baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let apiVer = qbApiVersionByBase[base] ?? "2.9.0"
        let parts = apiVer.split(separator: ".")
        let isV5 = (Int(parts.first ?? "2") ?? 2) > 2 || ((Int(parts.first ?? "2") ?? 2) == 2 && (Int(parts.dropFirst().first ?? "9") ?? 9) >= 11)
        let path: String
        let body: String
        switch kind {
        case "pause": path = isV5 ? "/api/v2/torrents/stop" : "/api/v2/torrents/pause"; body = "hashes=\(hash)"
        case "resume": path = isV5 ? "/api/v2/torrents/start" : "/api/v2/torrents/resume"; body = "hashes=\(hash)"
        default: path = "/api/v2/torrents/delete"; body = "hashes=\(hash)&deleteFiles=\(deleteFiles ? "true" : "false")"
        }
        guard let u = URL(string: base + path) else { return false }
        var req = URLRequest(url: u)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.httpBody = body.data(using: .utf8)
        guard let (_, r) = try? await session.data(for: req), let h = r as? HTTPURLResponse else { return false }
        return (200..<300).contains(h.statusCode)
    }

    func addQbMagnet(baseURL: String, urls: String) async -> Bool {
        let base = baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let u = URL(string: "\(base)/api/v2/torrents/add") else { return false }
        var req = URLRequest(url: u)
        req.httpMethod = "POST"
        let b = "Boundary-\(UUID().uuidString)"
        req.setValue("multipart/form-data; boundary=\(b)", forHTTPHeaderField: "Content-Type")
        req.httpBody = "--\(b)\r\nContent-Disposition: form-data; name=\"urls\"\r\n\r\n\(urls)\r\n--\(b)--\r\n".data(using: .utf8)
        guard let (_, r) = try? await session.data(for: req), let h = r as? HTTPURLResponse else { return false }
        return (200..<300).contains(h.statusCode)
    }

    func loginAndFetchDsm(baseURL: String, user: String, pass: String, otp: String, did: String) async -> (ok: Bool, sid: String, did: String, health: String, containers: [MobileDsmContainer], msg: String) {
        let base = baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let u = URL(string: "\(base)/webapi/entry.cgi") else { return (false, "", did, "", [], "无效 DSM 地址") }
        var req = URLRequest(url: u)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        var params = [
            "api=SYNO.API.Auth", "version=6", "method=login", "session=OpenListDrive", "format=sid", "enable_device_token=yes",
            "account=\(user.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? user)",
            "passwd=\(pass.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? pass)"
        ]
        if !otp.isEmpty { params.append("otp_code=\(otp)") }
        if !did.isEmpty { params.append("device_id=\(did)") }
        req.httpBody = params.joined(separator: "&").data(using: .utf8)
        guard let (d, _) = try? await session.data(for: req),
              let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else {
            return (false, "", did, "", [], "DSM 不可达（不影响本机与 OpenList/qB）")
        }
        guard j["success"] as? Bool == true, let data = j["data"] as? [String: Any], let sid = data["sid"] as? String else {
            let code = (j["error"] as? [String: Any])?["code"] as? Int ?? -1
            let m = [403, 404, 406, 407].contains(code) ? "DSM 需要 OTP 二次验证码（错误码 \(code)）" : "DSM 登录失败（错误码 \(code)）"
            return (false, "", did, "", [], m)
        }
        let newDid = data["did"] as? String ?? did
        let encSid = sid.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? sid
        var healthText = "已登录 DSM"
        if let hu = URL(string: "\(base)/webapi/entry.cgi?api=SYNO.Core.System.Utilization&version=1&method=get&_sid=\(encSid)"),
           let (hd, _) = try? await session.data(from: hu),
           let hj = try? JSONSerialization.jsonObject(with: hd) as? [String: Any],
           let hdata = hj["data"] as? [String: Any] {
            let cpu = ((hdata["cpu"] as? [String: Any])?["user_load"] as? Double ?? 0) + ((hdata["cpu"] as? [String: Any])?["system_load"] as? Double ?? 0)
            let mem = (hdata["memory"] as? [String: Any])?["real_usage"] as? Double ?? 0
            healthText = "CPU \(Int(cpu))% · 内存 \(Int(mem))%"
        }
        var containers: [MobileDsmContainer] = []
        if let cu = URL(string: "\(base)/webapi/entry.cgi?api=SYNO.Docker.Container&version=1&method=list&limit=100&offset=0&_sid=\(encSid)"),
           let (cd, _) = try? await session.data(from: cu),
           let cj = try? JSONSerialization.jsonObject(with: cd) as? [String: Any],
           cj["success"] as? Bool == true,
           let arr = (cj["data"] as? [String: Any])?["containers"] as? [[String: Any]] {
            containers = arr.map { c in
                let name = c["name"] as? String ?? ""
                let img = c["image"] as? String ?? ""
                let st = c["status"] as? String ?? ""
                let lower = "\(name) \(img)".lowercased()
                let warn: String? = (lower.contains("openlist") || lower.contains("qbittorrent") || lower.contains("aria2") || lower.contains("tailscale"))
                    ? "操作关键容器「\(name)」可能中断当前下载或远程连接，确认继续？" : nil
                return MobileDsmContainer(name: name, image: img, status: st, isRunning: st.lowercased() == "running", impactWarning: warn)
            }
        }
        return (true, sid, newDid, healthText, containers, "DSM 状态已刷新")
    }

    func operateContainer(baseURL: String, sid: String, name: String, method: String) async -> Bool {
        let base = baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let u = URL(string: "\(base)/webapi/entry.cgi") else { return false }
        var req = URLRequest(url: u)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        let nE = name.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? name
        let sE = sid.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? sid
        req.httpBody = "api=SYNO.Docker.Container&version=1&method=\(method)&name=\(nE)&_sid=\(sE)".data(using: .utf8)
        guard let (d, _) = try? await session.data(for: req),
              let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return false }
        return j["success"] as? Bool == true
    }

    func fetchTailscale(tailnet: String, token: String) async -> (devices: [MobileTsDevice], msg: String) {
        let tok = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !tok.isEmpty else { return ([], "未配置 Tailscale 只读 API Token（可直接使用系统 Tailscale 客户端）") }
        let tn = tailnet.isEmpty ? "-" : tailnet
        guard let u = URL(string: "https://api.tailscale.com/api/v2/tailnet/\(tn)/devices") else { return ([], "无效 Tailnet") }
        var req = URLRequest(url: u)
        req.setValue("Bearer \(tok)", forHTTPHeaderField: "Authorization")
        guard let (d, r) = try? await session.data(for: req),
              (r as? HTTPURLResponse)?.statusCode == 200,
              let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              let arr = j["devices"] as? [[String: Any]] else {
            return ([], "Tailscale API 访问失败（授权可能过期）")
        }
        let devs = arr.map { el in
            let conn = el["connectedToControl"] as? Bool
            return MobileTsDevice(
                id: el["id"] as? String ?? UUID().uuidString,
                name: el["name"] as? String ?? "",
                os: el["os"] as? String ?? "",
                addresses: (el["addresses"] as? [String] ?? []).joined(separator: ", "),
                status: conn == true ? "在线" : (conn == false ? "离线" : "未知")
            )
        }
        return (devs, "已读取 \(devs.count) 台设备")
    }
}

struct MobileNasDevicesView: View {
    @ObservedObject var session: SessionManager
    @State private var config = MobileNasDeviceConfig()
    @State private var tab = 0
    @State private var routeSummary = "未探测线路"
    @State private var showConfigSheet = false

    // Aria2 state (targets remote NAS OpenList while keeping local OpenList untouched!)
    @State private var selectedRemoteSiteID: String = ""
    @State private var tools: [String] = ["aria2"]
    @State private var selectedTool = "aria2"
    @State private var targetPath = "/"
    @State private var urlsText = ""
    @State private var aria2Status = ""
    @State private var aria2Tasks: [MobileOfflineTask] = []

    // qBittorrent state
    @State private var activeQbURL = ""
    @State private var qbStatus = "未连接 qBittorrent"
    @State private var qbMagnet = ""
    @State private var qbTorrents: [MobileQbTorrent] = []

    // LanStash DSM state (QuickConnect, Storage, Containers/Logs, File Station, Synology Photos)
    @State private var dsmOtp = ""
    @State private var dsmStorage: MobileLanStashStorageSummary?
    @State private var dsmStatus = "未登录 DSM（支持局域网 / Tailscale / QuickConnect）"
    @State private var dsmContainers: [MobileDsmContainer] = []
    @State private var dsmLogs: [MobileLanStashDockerLog] = []
    @State private var fsPath = ""
    @State private var fsItems: [MobileLanStashFsItem] = []
    @State private var synoPhotos: [MobileLanStashPhoto] = []
    @State private var synoPhotosShared = false
    @State private var pendingContainer: (MobileDsmContainer, String)?

    // Tailscale state
    @State private var tsDevices: [MobileTsDevice] = []
    @State private var tsStatus = "保留系统 Tailscale 客户端，优先局域网 → Tailscale"

    private let client = MobileNasClient()
    private let dsmClient = MobileLanStashDsmClient.shared
    private static let storeKey = "mobile.nas.config.v1"

    private var remoteTargetSite: SiteConfig? {
        session.sites.first { $0.id == selectedRemoteSiteID }
            ?? session.sites.first { !$0.isLocal }
            ?? session.sites.first
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(config.name).font(.headline)
                            Text(routeSummary).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("探测") { Task { await probeRoute() } }
                            .buttonStyle(.bordered)
                    }
                    Picker("模块", selection: $tab) {
                        Text("Aria2").tag(0)
                        Text("qB").tag(1)
                        Text("DSM").tag(2)
                        Text("文件/相册").tag(3)
                        Text("Tailscale").tag(4)
                    }
                    .pickerStyle(.segmented)
                }

                if tab == 0 { aria2Section }
                else if tab == 1 { qbSection }
                else if tab == 2 { dsmSection }
                else if tab == 3 { dsmFilesAndPhotosSection }
                else { tailscaleSection }
            }
            .navigationTitle("设备与 NAS")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("配置 NAS") { showConfigSheet = true }
                }
            }
            .onAppear {
                loadConfig()
                if selectedRemoteSiteID.isEmpty {
                    selectedRemoteSiteID = session.sites.first(where: { !$0.isLocal })?.id ?? session.sites.first?.id ?? ""
                }
                Task {
                    await probeRoute()
                    await refreshAria2()
                    await refreshDsm()
                }
            }
            .onChange(of: tab) { _, next in
                Task {
                    if next == 1 { await refreshQb() }
                    else if next == 2 { await refreshDsm() }
                    else if next == 3 {
                        if await dsmClient.sid.isEmpty { await refreshDsm() }
                        fsItems = (try? await dsmClient.listFileStation(path: fsPath)) ?? []
                        synoPhotos = (try? await dsmClient.listPhotos(shared: synoPhotosShared)) ?? []
                    } else if next == 4 { await refreshTailscale() }
                }
            }
            .sheet(isPresented: $showConfigSheet) {
                MobileNasConfigSheet(config: config) { updated, qbPwd, dsmPwd, tsTok in
                    config = updated
                    saveConfig()
                    MobileNasKeychain.save(qbPwd, key: "\(updated.id).qb")
                    MobileNasKeychain.save(dsmPwd, key: "\(updated.id).dsm")
                    MobileNasKeychain.save(tsTok, key: "\(updated.id).ts")
                    Task { await probeRoute() }
                }
            }
            .alert("关键容器操作确认", isPresented: Binding(get: { pendingContainer != nil }, set: { if !$0 { pendingContainer = nil } })) {
                Button("确认执行", role: .destructive) {
                    if let p = pendingContainer {
                        Task {
                            try? await dsmClient.controlContainer(name: p.0.name, action: p.1)
                            await refreshDsm()
                        }
                    }
                    pendingContainer = nil
                }
                Button("取消", role: .cancel) { pendingContainer = nil }
            } message: {
                Text(pendingContainer?.0.impactWarning ?? "")
            }
        }
    }

    @ViewBuilder
    private var aria2Section: some View {
        Section("提交远程 NAS Aria2 离线任务（不影响本机 OpenList）") {
            Picker("执行站点", selection: $selectedRemoteSiteID) {
                ForEach(session.sites) { s in
                    Text("\(s.name) (\(s.isLocal ? "本机" : "远程 NAS"))").tag(s.id)
                }
            }
            .onChange(of: selectedRemoteSiteID) { _, _ in Task { await refreshAria2() } }

            Picker("引擎", selection: $selectedTool) {
                ForEach(tools, id: \.self) { t in Text(t).tag(t) }
            }
            TextField("目标云盘目录（如 /Crypt/Movies）", text: $targetPath)
            TextField("粘贴 HTTP/HTTPS/磁力链接（可多行）", text: $urlsText, axis: .vertical).lineLimit(3...6)
            Text("执行路径：\(remoteTargetSite?.name ?? "未选") → \(selectedTool) → \(targetPath.isEmpty ? "/" : targetPath)")
                .font(.caption).foregroundStyle(.secondary)

            HStack {
                Button("刷新任务") { Task { await refreshAria2() } }.buttonStyle(.bordered)
                Spacer()
                Button("提交到 NAS") { Task { await submitAria2() } }.buttonStyle(.borderedProminent)
            }
            if !aria2Status.isEmpty { Text(aria2Status).font(.caption).foregroundStyle(.secondary) }
        }
        Section("远程任务列表 (\(aria2Tasks.count))") {
            ForEach(aria2Tasks) { t in
                VStack(alignment: .leading, spacing: 3) {
                    HStack {
                        Text(t.name.isEmpty ? t.id : t.name).font(.subheadline.weight(.medium)).lineLimit(1)
                        Spacer()
                        Text("\(t.stage) \(Int(t.progress))%").font(.caption).foregroundStyle(t.isTransfer ? Color.accentColor : .secondary)
                    }
                    if !t.error.isEmpty { Text(t.error).font(.caption2).foregroundStyle(.red) }
                }
            }
        }
    }

    @ViewBuilder
    private var qbSection: some View {
        Section("qBittorrent 原生控制与 WebUI") {
            Text(qbStatus).font(.caption).foregroundStyle(.secondary)
            HStack {
                Button("连接 / 刷新") { Task { await refreshQb() } }.buttonStyle(.bordered)
                Spacer()
                Button("打开完整 WebUI") {
                    let raw = !activeQbURL.isEmpty ? activeQbURL : (config.qbLanURL.isEmpty ? config.qbTailscaleURL : config.qbLanURL)
                    if let u = URL(string: raw) { UIApplication.shared.open(u) }
                }.buttonStyle(.borderedProminent)
            }
            HStack {
                TextField("粘贴磁力链接…", text: $qbMagnet)
                Button("添加") {
                    Task {
                        if activeQbURL.isEmpty { await refreshQb() }
                        if !activeQbURL.isEmpty, !qbMagnet.isEmpty, await client.addQbMagnet(baseURL: activeQbURL, urls: qbMagnet) {
                            qbMagnet = ""
                            await refreshQb()
                        }
                    }
                }.buttonStyle(.bordered)
            }
        }
        Section("任务列表 (\(qbTorrents.count))") {
            ForEach(qbTorrents) { t in
                VStack(alignment: .leading, spacing: 6) {
                    Text(t.name).font(.subheadline.weight(.medium)).lineLimit(2)
                    Text("\(t.stage) · \(Int(t.progress))% · 分享率 \(String(format: "%.2f", t.ratio))").font(.caption).foregroundStyle(.secondary)
                    HStack(spacing: 12) {
                        Button("暂停") { Task { _ = await client.qbAction(baseURL: activeQbURL, hash: t.hash, kind: "pause"); await refreshQb() } }
                        Button("继续") { Task { _ = await client.qbAction(baseURL: activeQbURL, hash: t.hash, kind: "resume"); await refreshQb() } }
                        Button("仅移除", role: .destructive) { Task { _ = await client.qbAction(baseURL: activeQbURL, hash: t.hash, kind: "delete", deleteFiles: false); await refreshQb() } }
                    }.font(.caption)
                }
            }
        }
    }

    @ViewBuilder
    private var dsmSection: some View {
        Section("群晖 DSM 概览与存储（LanStash QuickConnect + SMART）") {
            Text(dsmStatus).font(.caption).foregroundStyle(.secondary)
            if let st = dsmStorage {
                Text(st.modelLine).font(.subheadline.weight(.semibold))
                ForEach(st.pools, id: \.self) { Text($0).font(.caption).foregroundStyle(.secondary) }
                ForEach(st.volumes, id: \.self) { Text($0).font(.caption).foregroundStyle(.secondary) }
                ForEach(st.disks, id: \.self) { Text($0).font(.caption2).foregroundStyle(.secondary) }
            }
            HStack {
                TextField("OTP 验证码（按需）", text: $dsmOtp)
                Button("登录 / 刷新") { Task { await refreshDsm() } }.buttonStyle(.borderedProminent)
            }
        }
        Section("Container Manager (\(dsmContainers.count))") {
            ForEach(dsmContainers) { c in
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(c.name).font(.subheadline.weight(.medium))
                        Text(c.status).font(.caption).foregroundStyle(c.isRunning ? .green : .secondary)
                    }
                    Spacer()
                    Button("重启") {
                        if c.impactWarning != nil { pendingContainer = (c, "restart") }
                        else { Task { try? await dsmClient.controlContainer(name: c.name, action: "restart"); await refreshDsm() } }
                    }.buttonStyle(.bordered)
                }
            }
        }
        if !dsmLogs.isEmpty {
            Section("Docker 最近日志") {
                ForEach(dsmLogs.prefix(20)) { Text($0.line).font(.caption2.monospaced()) }
            }
        }
    }

    @ViewBuilder
    private var dsmFilesAndPhotosSection: some View {
        Section("DSM File Station：\(fsPath.isEmpty ? "共享根目录" : fsPath)") {
            HStack {
                Button("上级") {
                    if let idx = fsPath.lastIndex(of: "/"), idx > fsPath.startIndex { fsPath = String(fsPath[..<idx]) }
                    else { fsPath = "" }
                    Task { fsItems = (try? await dsmClient.listFileStation(path: fsPath)) ?? [] }
                }.buttonStyle(.bordered)
                Spacer()
                Button("加载文件与相册") {
                    Task {
                        if await dsmClient.sid.isEmpty { await refreshDsm() }
                        fsItems = (try? await dsmClient.listFileStation(path: fsPath)) ?? []
                        synoPhotos = (try? await dsmClient.listPhotos(shared: synoPhotosShared)) ?? []
                    }
                }.buttonStyle(.borderedProminent)
            }
            ForEach(fsItems) { item in
                Button {
                    if item.isDir {
                        fsPath = item.path
                        Task { fsItems = (try? await dsmClient.listFileStation(path: fsPath)) ?? [] }
                    }
                } label: {
                    HStack {
                        Image(systemName: item.isDir ? "folder.fill" : "doc.fill")
                        Text(item.name).lineLimit(1)
                        Spacer()
                        Text(item.isDir ? "目录" : "\(item.size / 1024) KB").font(.caption2).foregroundStyle(.secondary)
                    }
                }
            }
        }
        Section("Synology Photos (\(synoPhotos.count))") {
            Toggle("共享空间", isOn: $synoPhotosShared)
                .onChange(of: synoPhotosShared) { _, v in Task { synoPhotos = (try? await dsmClient.listPhotos(shared: v)) ?? [] } }
            ForEach(synoPhotos.prefix(40)) { p in
                HStack {
                    Image(systemName: p.type == "video" ? "video.fill" : "photo.fill")
                    Text(p.filename).lineLimit(1)
                    Spacer()
                    Text(p.dimensions).font(.caption2).foregroundStyle(.secondary)
                }
            }
        }
    }

    @ViewBuilder
    private var tailscaleSection: some View {
        Section("Tailscale 组网与只读设备") {
            Text(tsStatus).font(.caption).foregroundStyle(.secondary)
            HStack {
                Button("刷新设备") { Task { await refreshTailscale() } }.buttonStyle(.bordered)
                Spacer()
                Button("官方控制台") {
                    if let u = URL(string: "https://login.tailscale.com/admin/machines") { UIApplication.shared.open(u) }
                }.buttonStyle(.borderedProminent)
            }
            ForEach(tsDevices) { d in
                VStack(alignment: .leading, spacing: 2) {
                    HStack { Text(d.name).font(.subheadline.weight(.medium)); Spacer(); Text(d.status).font(.caption) }
                    Text("\(d.os) · \(d.addresses)").font(.caption2).foregroundStyle(.secondary)
                }
            }
        }
    }

    private func loadConfig() {
        if let d = UserDefaults.standard.data(forKey: Self.storeKey),
           let decoded = try? JSONDecoder().decode(MobileNasDeviceConfig.self, from: d) {
            config = decoded
        }
    }

    private func saveConfig() {
        if let d = try? JSONEncoder().encode(config) { UserDefaults.standard.set(d, forKey: Self.storeKey) }
    }

    private func probeRoute() async {
        let r = await client.probeBest(lan: config.openListLanURL, ts: config.openListTailscaleURL, pub: config.openListPublicURL, probePath: "/api/public/settings")
        routeSummary = "\(r.label) · \(r.detail)"
    }

    private func refreshAria2() async {
        guard let site = remoteTargetSite, !site.baseURL.isEmpty else { return }
        let found = await client.fetchTools(baseURL: site.baseURL, token: site.token, path: targetPath)
        if !found.isEmpty { tools = found; if !found.contains(selectedTool) { selectedTool = found[0] } }
        aria2Tasks = await client.fetchOfflineTasks(baseURL: site.baseURL, token: site.token)
    }

    private func submitAria2() async {
        guard let site = remoteTargetSite, !site.baseURL.isEmpty else { aria2Status = "请先在设置添加远程 NAS OpenList 站点"; return }
        let res = await client.submitAria2(siteID: site.id, baseURL: site.baseURL, token: site.token, targetPath: targetPath, rawUrls: urlsText, tool: selectedTool)
        aria2Status = res.msg
        if res.ok { urlsText = ""; await refreshAria2() }
    }

    private func refreshQb() async {
        let r = await client.probeBest(lan: config.qbLanURL, ts: config.qbTailscaleURL, probePath: "/api/v2/app/version")
        guard let u = r.url else { qbStatus = "不可达：\(r.detail)"; return }
        activeQbURL = u
        let pwd = MobileNasKeychain.load(key: "\(config.id).qb")
        let login = await client.loginQb(baseURL: u, user: config.qbUsername, pass: pwd)
        qbStatus = "\(login.msg) · \(r.label)"
        if login.ok { qbTorrents = await client.fetchQbTorrents(baseURL: u) }
    }

    private func refreshDsm() async {
        let pwd = MobileNasKeychain.load(key: "\(config.id).dsm")
        let res = await dsmClient.connectAndLogin(
            lan: config.dsmLanURL, ts: config.dsmTailscaleURL, qcID: config.dsmQuickConnectID,
            user: config.dsmUsername, pass: pwd, otp: dsmOtp, did: config.dsmDeviceID
        )
        dsmStatus = res.msg
        if res.ok {
            if !res.did.isEmpty && res.did != config.dsmDeviceID { config.dsmDeviceID = res.did; saveConfig() }
            dsmStorage = try? await dsmClient.fetchStorageAndHealth()
            dsmContainers = (try? await dsmClient.listContainers()) ?? []
            dsmLogs = (try? await dsmClient.fetchLogs()) ?? []
        }
    }

    private func refreshTailscale() async {
        let tok = MobileNasKeychain.load(key: "\(config.id).ts")
        let res = await client.fetchTailscale(tailnet: config.tailscaleTailnet, token: tok)
        tsDevices = res.devices
        tsStatus = res.msg
    }
}

private struct MobileNasConfigSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State var config: MobileNasDeviceConfig
    @State private var qbPwd: String
    @State private var dsmPwd: String
    @State private var tsTok: String
    let onSave: (MobileNasDeviceConfig, String, String, String) -> Void

    init(config: MobileNasDeviceConfig, onSave: @escaping (MobileNasDeviceConfig, String, String, String) -> Void) {
        self._config = State(initialValue: config)
        self._qbPwd = State(initialValue: MobileNasKeychain.load(key: "\(config.id).qb"))
        self._dsmPwd = State(initialValue: MobileNasKeychain.load(key: "\(config.id).dsm"))
        self._tsTok = State(initialValue: MobileNasKeychain.load(key: "\(config.id).ts"))
        self.onSave = onSave
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("OpenList 候选线路") {
                    TextField("设备名", text: $config.name)
                    TextField("局域网地址", text: $config.openListLanURL).textInputAutocapitalization(.never)
                    TextField("Tailscale 地址", text: $config.openListTailscaleURL).textInputAutocapitalization(.never)
                    TextField("公网 HTTPS（可选）", text: $config.openListPublicURL).textInputAutocapitalization(.never)
                }
                Section("qBittorrent") {
                    TextField("局域网地址", text: $config.qbLanURL).textInputAutocapitalization(.never)
                    TextField("Tailscale 地址", text: $config.qbTailscaleURL).textInputAutocapitalization(.never)
                    TextField("用户名", text: $config.qbUsername).textInputAutocapitalization(.never)
                    SecureField("密码（Keychain）", text: $qbPwd)
                }
                Section("群晖 DSM（支持 QuickConnect）") {
                    TextField("局域网地址", text: $config.dsmLanURL).textInputAutocapitalization(.never)
                    TextField("Tailscale 地址", text: $config.dsmTailscaleURL).textInputAutocapitalization(.never)
                    TextField("QuickConnect ID（可选）", text: $config.dsmQuickConnectID).textInputAutocapitalization(.never)
                    TextField("用户名", text: $config.dsmUsername).textInputAutocapitalization(.never)
                    SecureField("密码（Keychain）", text: $dsmPwd)
                }
                Section("Tailscale 只读 API（可选）") {
                    TextField("Tailnet（默认 -）", text: $config.tailscaleTailnet).textInputAutocapitalization(.never)
                    SecureField("只读 API Token", text: $tsTok)
                }
            }
            .navigationTitle("配置 NAS 服务")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("保存") { onSave(config, qbPwd, dsmPwd, tsTok); dismiss() }.bold()
                }
            }
        }
    }
}
