// Ported & adapted from LanStash (yuangy1995/dsm-native-client @ 8f9a15cca87017a14b08fe8809e195097c491e20)
// Upstream:
// - apple/Packages/DsmNetwork/Sources/DsmQuickConnectResolver.swift
// - apple/Packages/DsmNetwork/Sources/DsmAPIClient.swift & DsmAuthenticationService.swift
// - apple/Packages/DsmNetwork/Sources/DsmNasAdministrationRepository.swift
// - apple/Packages/DsmNetwork/Sources/DsmServiceManagementRepository.swift
// - apple/Packages/DsmNetwork/Sources/DsmFileRepository.swift & SynologyPhotosRepository.swift
// Copyright (c) 2026 yuangy1995
// Licensed under Apache License 2.0 and MIT + NO CLAUDE License (MITNC-1.0)
// See THIRD_PARTY_LICENSES/LanStash/LICENSE and THIRD_PARTY_LICENSES/LanStash/LICENSE-MITNC.

import CryptoKit
import Foundation

struct MobileLanStashStorageSummary {
    let modelLine: String
    let pools: [String]
    let volumes: [String]
    let disks: [String]
}

struct MobileLanStashDockerLog: Identifiable {
    let id: String
    let line: String
}

struct MobileLanStashFsItem: Identifiable, Hashable {
    var id: String { path }
    let path: String
    let name: String
    let isDir: Bool
    let size: Int64
}

struct MobileLanStashPhoto: Identifiable, Hashable {
    let id: Int
    let filename: String
    let type: String
    let size: Int64
    let dimensions: String
}

actor MobileLanStashDsmClient {
    static let shared = MobileLanStashDsmClient()

    private let session: URLSession
    private var caps: [String: (path: String, minV: Int, maxV: Int, jsonFmt: Bool)] = [:]
    private(set) var baseURL: String = ""
    private(set) var sid: String = ""
    private(set) var synoToken: String = ""

    init() {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 18
        self.session = URLSession(configuration: cfg)
    }

    func resolveQuickConnect(id raw: String) async throws -> (url: String, note: String) {
        let id = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard id.count >= 2, id.count <= 63, !id.contains("/"), !id.contains(".") else { throw URLError(.badURL) }

        var pending = ["https://global.quickconnect.to/Serv.php", "https://global.quickconnect.cn/Serv.php"]
        var seen = Set(pending)
        var okResp: [String: Any]?
        while !pending.isEmpty {
            let cu = pending.removeFirst()
            if let arr = try? await sendQc("get_server_info", stop: false, id: id, url: cu) {
                if let hit = arr.first(where: { ($0["errno"] as? Int) == 0 }) { okResp = hit; break }
                for item in arr {
                    for host in (item["sites"] as? [String] ?? []) where host.hasSuffix(".quickconnect.to") || host.hasSuffix(".quickconnect.cn") {
                        let next = "https://\(host.lowercased())/Serv.php"
                        if seen.count < 8 && seen.insert(next).inserted { pending.append(next) }
                    }
                }
            }
        }
        guard let ok = okResp, ((ok["server"] as? [String: Any])?["ds_state"] as? String)?.uppercased() == "CONNECTED" else {
            throw URLError(.cannotConnectToHost)
        }
        let port = (ok["service"] as? [String: Any])?["port"] as? Int ?? 5001
        if let smart = ok["smartdns"] as? [String: Any] {
            for h in (smart["lan"] as? [String] ?? []) where h.contains(".direct.quickconnect.") {
                return (port == 443 ? "https://\(h)" : "https://\(h):\(port)", "QuickConnect 局域网直连")
            }
            if let ext = smart["host"] as? String, ext.contains(".direct.quickconnect.") {
                return (port == 443 ? "https://\(ext)" : "https://\(ext):\(port)", "QuickConnect 外网直连")
            }
        }
        guard let controlHost = ((ok["env"] as? [String: Any])?["control_host"] as? String)?.lowercased(),
              controlHost.hasSuffix(".quickconnect.to") || controlHost.hasSuffix(".quickconnect.cn") else {
            throw URLError(.cannotConnectToHost)
        }
        let tr = try await sendQc("request_tunnel", stop: true, id: id, url: "https://\(controlHost)/Serv.php")
        guard let tok = tr.first(where: { ($0["errno"] as? Int) == 0 }),
              let srv = tok["server"] as? [String: Any],
              let env = tok["env"] as? [String: Any],
              let serverID = srv["serverID"] as? String,
              let region = (env["relay_region"] as? String)?.lowercased() else {
            throw URLError(.cannotConnectToHost)
        }
        let top = controlHost.hasSuffix(".quickconnect.cn") ? "cn" : "to"
        let relayHost = "\(id.lowercased()).\(region).quickconnect.\(top)"
        let pingPath = (srv["pingpong_path"] as? String) ?? "/webman/pingpong.cgi?action=cors&quickconnect=true"
        let expected = Insecure.MD5.hash(data: Data(serverID.utf8)).map { String(format: "%02x", $0) }.joined()
        if let pu = URL(string: "https://\(relayHost)\(pingPath)") {
            for _ in 0..<4 {
                if let (pd, pr) = try? await session.data(from: pu), (pr as? HTTPURLResponse)?.statusCode == 200,
                   let pj = try? JSONSerialization.jsonObject(with: pd) as? [String: Any],
                   (pj["ezid"] as? String)?.caseInsensitiveCompare(expected) == .orderedSame {
                    return ("https://\(relayHost)", "QuickConnect 官方中继")
                }
                try? await Task.sleep(nanoseconds: 800_000_000)
            }
        }
        throw URLError(.cannotConnectToHost)
    }

    private func sendQc(_ cmd: String, stop: Bool, id: String, url: String) async throws -> [[String: Any]] {
        guard let u = URL(string: url) else { throw URLError(.badURL) }
        var req = URLRequest(url: u)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: [[
            "version": 1, "command": cmd, "stop_when_error": false, "stop_when_success": stop,
            "id": "mainapp_https", "serverID": id, "is_gofile": false, "path": ""
        ]])
        let (d, _) = try await session.data(for: req)
        return (try JSONSerialization.jsonObject(with: d) as? [[String: Any]]) ?? []
    }

    func connectAndLogin(lan: String, ts: String, qcID: String, user: String, pass: String, otp: String, did: String) async -> (ok: Bool, did: String, msg: String) {
        var candidates: [(String, String)] = []
        let l = lan.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let t = ts.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if !l.isEmpty { candidates.append((l, "局域网直连")) }
        if !t.isEmpty { candidates.append((t, "Tailscale")) }

        var chosen: (String, String)?
        for (b, n) in candidates {
            if (try? await discover(base: b)) != nil { chosen = (b, n); break }
        }
        if chosen == nil, !qcID.trimmingCharacters(in: .whitespaces).isEmpty {
            if let r = try? await resolveQuickConnect(id: qcID), (try? await discover(base: r.url)) != nil {
                chosen = (r.url, r.note)
            }
        }
        guard let (active, note) = chosen else { return (false, did, "DSM 不可达（局域网/Tailscale/QuickConnect 均失败）") }

        let authCap = caps["SYNO.API.Auth"]
        let ver = authCap.map { min(max($0.minV, 3), min($0.maxV, 7)) } ?? 7
        let path = authCap.map { normPath($0.path) } ?? "/webapi/auth.cgi"
        guard let u = URL(string: active + path) else { return (false, did, "无效认证地址") }
        var pairs = ["api=SYNO.API.Auth", "version=\(ver)", "method=login", "session=FileStation", "format=sid",
                     "account=\(qEnc(user))", "passwd=\(qEnc(pass))"]
        if ver >= 6 {
            pairs.append("enable_syno_token=yes"); pairs.append("enable_device_token=yes"); pairs.append("device_name=OpenListDrive%20iOS")
            if !did.isEmpty { pairs.append("device_id=\(qEnc(did))") }
        }
        if !otp.isEmpty { pairs.append("otp_code=\(qEnc(otp))") }
        var req = URLRequest(url: u)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.httpBody = pairs.joined(separator: "&").data(using: .utf8)
        guard let (d, _) = try? await session.data(for: req),
              let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return (false, did, "登录请求失败") }
        guard j["success"] as? Bool == true, let data = j["data"] as? [String: Any], let s = data["sid"] as? String else {
            let code = (j["error"] as? [String: Any])?["code"] as? Int ?? -1
            return (false, did, [403, 404, 406, 407].contains(code) ? "DSM 需要 OTP 验证码 (错误码 \(code))" : "DSM 登录失败 (\(code))")
        }
        baseURL = active; sid = s; synoToken = (data["synotoken"] as? String) ?? ""
        let newDid = (data["did"] as? String) ?? did
        return (true, newDid, "DSM 已连接（\(note) · \(caps.count) 个能力）")
    }

    private func discover(base: String) async throws {
        guard let u = URL(string: "\(base)/webapi/query.cgi?api=SYNO.API.Info&version=1&method=query&query=all") else { throw URLError(.badURL) }
        var req = URLRequest(url: u); req.timeoutInterval = 5
        let (d, _) = try await session.data(for: req)
        guard let root = try JSONSerialization.jsonObject(with: d) as? [String: Any], root["success"] as? Bool == true,
              let dict = root["data"] as? [String: [String: Any]] else { throw URLError(.cannotParseResponse) }
        var next: [String: (String, Int, Int, Bool)] = [:]
        for (k, v) in dict {
            next[k] = ((v["path"] as? String) ?? "entry.cgi", (v["minVersion"] as? Int) ?? 1, (v["maxVersion"] as? Int) ?? 1,
                       ((v["requestFormat"] as? String)?.caseInsensitiveCompare("JSON") == .orderedSame))
        }
        caps = next
    }

    private func call(_ api: String, method: String, ver: Int = 1, params: [String: String] = [:], post: Bool = false) async throws -> [String: Any] {
        guard !sid.isEmpty else { throw URLError(.userAuthenticationRequired) }
        let cap = caps[api]
        let v = cap.map { min(max(ver, $0.minV), $0.maxV) } ?? ver
        let path = cap.map { normPath($0.path) } ?? "/webapi/entry.cgi"
        var all = params
        all["api"] = api; all["version"] = "\(v)"; all["method"] = method; all["_sid"] = sid
        let qs = all.map { "\(qEnc($0.key))=\(qEnc($0.value))" }.joined(separator: "&")
        var req: URLRequest
        if post {
            req = URLRequest(url: URL(string: baseURL + path)!)
            req.httpMethod = "POST"; req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            req.httpBody = qs.data(using: .utf8)
        } else {
            req = URLRequest(url: URL(string: "\(baseURL)\(path)?\(qs)")!)
        }
        if !synoToken.isEmpty { req.setValue(synoToken, forHTTPHeaderField: "X-SYNO-TOKEN") }
        let (d, _) = try await session.data(for: req)
        guard let root = try JSONSerialization.jsonObject(with: d) as? [String: Any], root["success"] as? Bool == true else {
            throw URLError(.cannotParseResponse)
        }
        return (root["data"] as? [String: Any]) ?? [:]
    }

    private func enc(_ api: String, _ v: String) -> String {
        caps[api]?.jsonFmt == true ? "\"\(v.replacingOccurrences(of: "\"", with: "\\\""))\"" : v
    }

    func fetchStorageAndHealth() async throws -> MobileLanStashStorageSummary {
        let info = (try? await call("SYNO.Core.System", method: "info", ver: 3)) ?? [:]
        let util = (try? await call("SYNO.Core.System.Utilization", method: "get", ver: 1, params: [
            "type": enc("SYNO.Core.System.Utilization", "current"), "resource": enc("SYNO.Core.System.Utilization", "all")
        ])) ?? [:]
        let cpu = ((util["cpu"] as? [String: Any])?["user_load"] as? Int ?? 0) + ((util["cpu"] as? [String: Any])?["system_load"] as? Int ?? 0)
        let mem = (util["memory"] as? [String: Any])?["real_usage"] as? Int ?? 0
        let modelLine = "\((info["model"] as? String) ?? "Synology") · DSM \((info["firmware_ver"] as? String) ?? "") · CPU \(cpu)% · 内存 \(mem)%"

        let st = (try? await call("SYNO.Storage.CGI.Storage", method: "load_info", ver: 1)) ?? [:]
        let pools = (st["storagePools"] as? [[String: Any]] ?? []).map { o in
            "存储池 \((o["desc"] as? String) ?? (o["id"] as? String) ?? "") [\((o["raidType"] as? String) ?? "RAID")] · \((o["status"] as? String) ?? "")"
        }
        let vols = (st["volumes"] as? [[String: Any]] ?? []).map { o in
            "卷 \((o["id"] as? String) ?? "") (\((o["fs_type"] as? String) ?? "")) · \((o["status"] as? String) ?? "")"
        }
        let disks = (st["disks"] as? [[String: Any]] ?? []).map { o in
            "\((o["name"] as? String) ?? "Disk") · \((o["model"] as? String) ?? "") · SMART=\((o["smart_status"] as? String) ?? "") · \(o["temp"] as? Int ?? 0)°C"
        }
        return MobileLanStashStorageSummary(modelLine: modelLine, pools: pools, volumes: vols, disks: disks)
    }

    func listContainers() async throws -> [MobileDsmContainer] {
        let d = try await call("SYNO.Docker.Container", method: "list", ver: 1, params: ["offset": "0", "limit": "-1", "type": enc("SYNO.Docker.Container", "all")])
        return (d["containers"] as? [[String: Any]] ?? []).map { o in
            let stateObj = (o["State"] as? [String: Any]) ?? (o["state"] as? [String: Any])
            let st = (o["State"] as? String) ?? (o["state"] as? String) ?? (stateObj?["Status"] as? String) ?? (((stateObj?["Running"] as? Bool) == true) ? "running" : "stopped")
            let name = ((o["Name"] as? String) ?? (o["name"] as? String) ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            let img = (o["Image"] as? String) ?? (o["image"] as? String) ?? ""
            let lower = "\(name) \(img)".lowercased()
            let warn: String? = (lower.contains("openlist") || lower.contains("qbittorrent") || lower.contains("aria2") || lower.contains("tailscale"))
                ? "操作关键容器「\(name)」可能中断当前下载或远程连接，确认继续？" : nil
            return MobileDsmContainer(name: name, image: img, status: (o["Status"] as? String) ?? st, isRunning: st.lowercased() == "running", impactWarning: warn)
        }
    }

    func controlContainer(name: String, action: String) async throws {
        _ = try await call("SYNO.Docker.Container", method: action, ver: 1, params: ["name": enc("SYNO.Docker.Container", name)], post: true)
    }

    func fetchLogs() async throws -> [MobileLanStashDockerLog] {
        let api = "SYNO.Docker.Log"
        let d = try await call(api, method: "list", ver: 1, params: [
            "action": enc(api, "load"), "offset": "0", "limit": "80",
            "sort_by": enc(api, "time"), "sort_dir": enc(api, "DESC"),
            "loglevel": enc(api, ""), "filter_content": enc(api, ""),
            "datefrom": "0", "dateto": "0"
        ])
        let arr = (d["logs"] ?? d["events"] ?? d["data"] ?? d["list"]) as? [[String: Any]] ?? []
        return arr.enumerated().compactMap { i, o in
            let time = (o["time"] as? String) ?? (o["date"] as? String) ?? (o["timestamp"] as? String) ?? ""
            let lvl = (o["level"] as? String) ?? (o["loglevel"] as? String) ?? "INFO"
            let who = (o["container"] as? String) ?? (o["user"] as? String) ?? (o["name"] as? String) ?? "Docker"
            let msg = (o["event"] as? String) ?? (o["message"] as? String) ?? (o["description"] as? String) ?? (o["msg"] as? String) ?? (o["content"] as? String) ?? ""
            guard !msg.isEmpty else { return nil }
            return MobileLanStashDockerLog(id: "\(i)", line: "[\(time)] [\(lvl)] \(who): \(msg)")
        }
    }

    func listFileStation(path: String) async throws -> [MobileLanStashFsItem] {
        let api = "SYNO.FileStation.List"
        let isRoot = path.isEmpty || path == "/"
        var p = ["offset": "0", "limit": "200", "sort_by": enc(api, "name"), "sort_direction": enc(api, "asc"), "additional": "[\"size\"]"]
        if !isRoot { p["folder_path"] = enc(api, path) }
        let d = try await call(api, method: isRoot ? "list_share" : "list", ver: 2, params: p)
        let arr = (isRoot ? d["shares"] : d["files"]) as? [[String: Any]] ?? []
        return arr.map { o in
            let sz = ((o["additional"] as? [String: Any])?["size"] as? NSNumber)?.int64Value ?? 0
            return MobileLanStashFsItem(path: (o["path"] as? String) ?? "", name: (o["name"] as? String) ?? "", isDir: isRoot || (o["isdir"] as? Bool) == true, size: sz)
        }
    }

    func listPhotos(shared: Bool) async throws -> [MobileLanStashPhoto] {
        let api = shared ? "SYNO.FotoTeam.Browse.Item" : "SYNO.Foto.Browse.Item"
        let d = try await call(api, method: "list", ver: 4, params: ["offset": "0", "limit": "80", "additional": "[\"resolution\"]"])
        return (d["list"] as? [[String: Any]] ?? []).map { o in
            let res = (o["additional"] as? [String: Any])?["resolution"] as? [String: Any]
            let dims = "\(res?["width"] as? Int ?? 0)×\(res?["height"] as? Int ?? 0)"
            return MobileLanStashPhoto(id: o["id"] as? Int ?? 0, filename: (o["filename"] as? String) ?? "",
                                       type: (o["type"] as? String) ?? "photo", size: (o["filesize"] as? NSNumber)?.int64Value ?? 0, dimensions: dims)
        }
    }

    private func normPath(_ p: String) -> String {
        let t = p.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return t.lowercased().hasPrefix("webapi/") ? "/" + t : "/webapi/" + t
    }

    private func qEnc(_ s: String) -> String {
        s.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? s
    }
}
