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

public struct LanStashApiCapability: Sendable {
    public let name: String
    public let path: String
    public let minVersion: Int
    public let maxVersion: Int
    public let requestFormat: String?

    public func encodeParameter(_ value: String) -> String {
        guard requestFormat?.caseInsensitiveCompare("JSON") == .orderedSame else { return value }
        if let data = try? JSONEncoder().encode(value), let s = String(data: data, encoding: .utf8) { return s }
        return "\"\(value.replacingOccurrences(of: "\"", with: "\\\""))\""
    }
}

public struct LanStashDsmSession: Sendable {
    public let baseURL: String
    public let sid: String
    public let synoToken: String?
    public let deviceID: String?
    public let routeNote: String
}

public struct LanStashSystemOverview: Sendable {
    public let model: String
    public let firmwareVersion: String
    public let ramSizeMb: Int
    public let cpuCores: Int
    public let cpuDisplay: String
    public let temperatureCelsius: Int?
    public let cpuUsagePercent: Int
    public let memoryUsagePercent: Int
    public let networkRxBps: Int64
    public let networkTxBps: Int64
}

public struct LanStashStoragePool: Identifiable, Sendable {
    public let id: String
    public let name: String
    public let raidType: String
    public let status: String
    public let totalBytes: Int64
    public let usedBytes: Int64
}

public struct LanStashVolume: Identifiable, Sendable {
    public let id: String
    public let status: String
    public let fileSystem: String
    public let totalBytes: Int64
    public let usedBytes: Int64
    public let isEncrypted: Bool
}

public struct LanStashDisk: Identifiable, Sendable {
    public let id: String
    public let name: String
    public let model: String
    public let sizeBytes: Int64
    public let temperatureCelsius: Int?
    public let smartStatus: String
    public let isSsd: Bool
}

public struct LanStashStorageSnapshot: Sendable {
    public let overallStatus: String
    public let pools: [LanStashStoragePool]
    public let volumes: [LanStashVolume]
    public let disks: [LanStashDisk]
}

public struct LanStashDockerContainer: Identifiable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let image: String
    public let state: String
    public let status: String
    public let isRunning: Bool
    public let impactWarning: String?
}

public struct LanStashDockerResource: Identifiable, Hashable, Sendable {
    public let id: String
    public let title: String
    public let detail: String
}

public struct LanStashDockerLog: Identifiable, Hashable, Sendable {
    public let id: String
    public let time: String
    public let level: String
    public let container: String
    public let message: String
}

public struct LanStashFileItem: Identifiable, Hashable, Sendable {
    public var id: String { path }
    public let path: String
    public let name: String
    public let isDir: Bool
    public let size: Int64
    public let owner: String
}

public struct LanStashPhotoItem: Identifiable, Hashable, Sendable {
    public let id: Int
    public let filename: String
    public let type: String
    public let fileSize: Int64
    public let width: Int
    public let height: Int
    public let isSharedSpace: Bool
}

public struct LanStashPhotoPerson: Identifiable, Hashable, Sendable {
    public let id: Int
    public let name: String
    public let itemCount: Int
    public let isSharedSpace: Bool
    public let coverUnitId: Int
    public let coverCacheKey: String
}

public struct LanStashPhotoAlbum: Identifiable, Hashable, Sendable {
    public let id: Int
    public let name: String
    public let itemCount: Int
    public let shared: Bool
}

public enum LanStashQuickConnectResolver {
    public static func isPotentialID(_ raw: String) -> Bool {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard s.count >= 2, s.count <= 63, !s.contains("://"), !s.contains("/"), !s.contains(":"), !s.contains(".") else { return false }
        guard s.first != "-", s.last != "-" else { return false }
        return s.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }
    }

    public static func isTrustedControlHost(_ host: String) -> Bool {
        let h = host.lowercased()
        guard h.hasSuffix(".quickconnect.to") || h.hasSuffix(".quickconnect.cn") else { return false }
        return h.split(separator: ".").allSatisfy { isValidLabel(String($0)) }
    }

    public static func isTrustedDirectHost(_ host: String) -> Bool {
        let labels = host.lowercased().split(separator: ".").map(String.init)
        guard labels.count >= 4 else { return false }
        let n = labels.count
        return labels[n - 3] == "direct" && labels[n - 2] == "quickconnect" && (labels[n - 1] == "to" || labels[n - 1] == "cn")
            && labels.allSatisfy(isValidLabel)
    }

    public static func isTrustedRelayHost(_ host: String) -> Bool {
        let labels = host.lowercased().split(separator: ".").map(String.init)
        return labels.count == 4 && labels[2] == "quickconnect" && (labels[3] == "to" || labels[3] == "cn")
            && isValidLabel(labels[0]) && isValidLabel(labels[1])
    }

    private static func isValidLabel(_ value: String) -> Bool {
        guard !value.isEmpty, value.count <= 63, value.first != "-", value.last != "-" else { return false }
        return value.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
    }

    public static func resolveBestURL(id rawID: String, session: URLSession) async throws -> (baseURL: String, routeNote: String) {
        let id = rawID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isPotentialID(id) else { throw URLError(.badURL) }

        let responses = try await queryServerInfo(id: id, session: session)
        guard let ok = responses.first(where: { ($0["errno"] as? Int) == 0 }) else { throw URLError(.cannotFindHost) }
        guard ((ok["server"] as? [String: Any])?["ds_state"] as? String)?.uppercased() == "CONNECTED" else {
            throw URLError(.cannotConnectToHost)
        }
        let port = (ok["service"] as? [String: Any])?["port"] as? Int ?? 5001
        if let smart = ok["smartdns"] as? [String: Any] {
            if let lans = smart["lan"] as? [String] {
                for h in lans where isTrustedDirectHost(h) {
                    return (port == 443 ? "https://\(h)" : "https://\(h):\(port)", "QuickConnect 局域网直连")
                }
            }
            if let ext = smart["host"] as? String, isTrustedDirectHost(ext) {
                return (port == 443 ? "https://\(ext)" : "https://\(ext):\(port)", "QuickConnect 外网直连")
            }
        }

        // Request official relay tunnel + verify MD5(serverID) == ezid
        guard let controlHost = ((ok["env"] as? [String: Any])?["control_host"] as? String)?.lowercased(),
              isTrustedControlHost(controlHost) else { throw URLError(.cannotConnectToHost) }
        let tunnelResps = try await sendCommand("request_tunnel", stopWhenSuccess: true, id: id, controlURL: "https://\(controlHost)/Serv.php", session: session)
        guard let tok = tunnelResps.first(where: { ($0["errno"] as? Int) == 0 }),
              let server = tok["server"] as? [String: Any],
              let env = tok["env"] as? [String: Any],
              let serverID = server["serverID"] as? String,
              let region = (env["relay_region"] as? String)?.lowercased() else {
            throw URLError(.cannotConnectToHost)
        }
        let top = controlHost.hasSuffix(".quickconnect.cn") ? "cn" : "to"
        let relayHost = "\(id.lowercased()).\(region).quickconnect.\(top)"
        guard isTrustedRelayHost(relayHost) else { throw URLError(.serverCertificateUntrusted) }

        let pingPath = (server["pingpong_path"] as? String) ?? "/webman/pingpong.cgi?action=cors&quickconnect=true"
        let expectedEzid = Insecure.MD5.hash(data: Data(serverID.utf8)).map { String(format: "%02x", $0) }.joined()
        if let pingURL = URL(string: "https://\(relayHost)\(pingPath)") {
            for _ in 0..<4 {
                if let (pdata, presp) = try? await session.data(from: pingURL),
                   (presp as? HTTPURLResponse)?.statusCode == 200,
                   let pj = try? JSONSerialization.jsonObject(with: pdata) as? [String: Any],
                   let ezid = pj["ezid"] as? String {
                    guard ezid.caseInsensitiveCompare(expectedEzid) == .orderedSame else {
                        throw URLError(.serverCertificateUntrusted)
                    }
                    return ("https://\(relayHost)", "QuickConnect 官方中继")
                }
                try? await Task.sleep(nanoseconds: 800_000_000)
            }
        }
        throw URLError(.cannotConnectToHost)
    }

    private static func queryServerInfo(id: String, session: URLSession) async throws -> [[String: Any]] {
        var pending = ["https://global.quickconnect.to/Serv.php", "https://global.quickconnect.cn/Serv.php"]
        var visited = Set(pending)
        while !pending.isEmpty {
            let url = pending.removeFirst()
            if let arr = try? await sendCommand("get_server_info", stopWhenSuccess: false, id: id, controlURL: url, session: session) {
                if arr.contains(where: { ($0["errno"] as? Int) == 0 }) { return arr }
                for item in arr {
                    if let sites = item["sites"] as? [String] {
                        for host in sites where isTrustedControlHost(host) {
                            let next = "https://\(host.lowercased())/Serv.php"
                            if visited.count < 8 && visited.insert(next).inserted { pending.append(next) }
                        }
                    }
                }
            }
        }
        throw URLError(.cannotFindHost)
    }

    private static func sendCommand(_ command: String, stopWhenSuccess: Bool, id: String, controlURL: String, session: URLSession) async throws -> [[String: Any]] {
        guard let url = URL(string: controlURL) else { throw URLError(.badURL) }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.timeoutInterval = command == "request_tunnel" ? 25 : 12
        let payload: [[String: Any]] = [[
            "version": 1, "command": command, "stop_when_error": false, "stop_when_success": stopWhenSuccess,
            "id": "mainapp_https", "serverID": id, "is_gofile": false, "path": ""
        ]]
        req.httpBody = try JSONSerialization.data(withJSONObject: payload)
        let (data, _) = try await session.data(for: req)
        return (try JSONSerialization.jsonObject(with: data) as? [[String: Any]]) ?? []
    }
}

public actor LanStashDsmClient {
    public static let shared = LanStashDsmClient()

    private let session: URLSession
    private var capabilities: [String: LanStashApiCapability] = [:]
    public private(set) var dsmSession: LanStashDsmSession?

    public init() {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 20
        self.session = URLSession(configuration: cfg)
    }

    public func connectAndLogin(
        lanURL: String,
        tailscaleURL: String,
        quickConnectID: String,
        username: String,
        password: String,
        otpCode: String = "",
        deviceID: String = ""
    ) async -> (ok: Bool, otpRequired: Bool, deviceID: String, message: String) {
        var candidates: [(String, String)] = []
        let lan = lanURL.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let ts = tailscaleURL.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if !lan.isEmpty { candidates.append((lan, "局域网直连")) }
        if !ts.isEmpty { candidates.append((ts, "Tailscale 组网")) }

        var activeBase: String?
        var routeNote = ""
        var lastErr = "未配置 DSM 地址或 QuickConnect ID"

        for (base, note) in candidates {
            do {
                try await discoverCapabilities(baseURL: base)
                activeBase = base
                routeNote = note
                break
            } catch { lastErr = "\(note): \(error.localizedDescription)" }
        }

        if activeBase == nil, !quickConnectID.trimmingCharacters(in: .whitespaces).isEmpty {
            do {
                let resolved = try await LanStashQuickConnectResolver.resolveBestURL(id: quickConnectID, session: session)
                try await discoverCapabilities(baseURL: resolved.baseURL)
                activeBase = resolved.baseURL
                routeNote = resolved.routeNote
            } catch { lastErr = "QuickConnect: \(error.localizedDescription)" }
        }

        guard let base = activeBase else {
            return (false, false, deviceID, "DSM 不可达：\(lastErr)")
        }

        let authCap = capabilities["SYNO.API.Auth"]
        let ver = authCap.map { min(max($0.minVersion, 3), min($0.maxVersion, 7)) } ?? 7
        let path = authCap.map { Self.normalizePath($0.path) } ?? "/webapi/auth.cgi"
        guard let url = URL(string: base + path) else { return (false, false, deviceID, "无效 DSM 认证地址") }

        var pairs = [
            "api=SYNO.API.Auth", "version=\(ver)", "method=login", "session=FileStation", "format=sid",
            "account=\(Self.qEnc(username))", "passwd=\(Self.qEnc(password))"
        ]
        if ver >= 6 {
            pairs.append("enable_syno_token=yes")
            pairs.append("enable_device_token=yes")
            pairs.append("device_name=OpenListDrive%20Apple")
            if !deviceID.isEmpty { pairs.append("device_id=\(Self.qEnc(deviceID))") }
        }
        if !otpCode.trimmingCharacters(in: .whitespaces).isEmpty {
            pairs.append("otp_code=\(Self.qEnc(otpCode.trimmingCharacters(in: .whitespaces)))")
        }

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.httpBody = pairs.joined(separator: "&").data(using: .utf8)

        do {
            let (data, _) = try await session.data(for: req)
            let json = (try JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
            if json["success"] as? Bool == true, let d = json["data"] as? [String: Any], let sid = d["sid"] as? String {
                let synoTok = d["synotoken"] as? String
                let did = (d["did"] as? String) ?? deviceID
                dsmSession = LanStashDsmSession(baseURL: base, sid: sid, synoToken: synoTok, deviceID: did, routeNote: routeNote)
                return (true, false, did, "DSM 已连接（\(routeNote) · 发现 \(capabilities.count) 个能力）")
            }
            let code = (json["error"] as? [String: Any])?["code"] as? Int ?? -1
            if [403, 404, 406, 407].contains(code) {
                return (false, true, deviceID, "DSM 需要 OTP 二次验证码（错误码 \(code)）")
            }
            return (false, false, deviceID, "DSM 登录失败（错误码 \(code)）")
        } catch {
            return (false, false, deviceID, "DSM 登录异常：\(error.localizedDescription)")
        }
    }

    public func isLoggedIn() -> Bool { dsmSession != nil }

    private func discoverCapabilities(baseURL: String) async throws {
        guard let url = URL(string: "\(baseURL)/webapi/query.cgi?api=SYNO.API.Info&version=1&method=query&query=all") else {
            throw URLError(.badURL)
        }
        var req = URLRequest(url: url)
        req.timeoutInterval = 5
        let (data, _) = try await session.data(for: req)
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              root["success"] as? Bool == true,
              let dict = root["data"] as? [String: [String: Any]] else {
            throw URLError(.cannotParseResponse)
        }
        var next: [String: LanStashApiCapability] = [:]
        for (k, v) in dict {
            next[k] = LanStashApiCapability(
                name: k,
                path: (v["path"] as? String) ?? "entry.cgi",
                minVersion: (v["minVersion"] as? Int) ?? 1,
                maxVersion: (v["maxVersion"] as? Int) ?? 1,
                requestFormat: v["requestFormat"] as? String
            )
        }
        capabilities = next
    }

    private func encodeParam(_ api: String, _ value: String) -> String {
        capabilities[api]?.encodeParameter(value) ?? value
    }

    private func callApi(_ api: String, method: String, preferredVersion: Int = 1, params: [String: String] = [:], post: Bool = false) async throws -> [String: Any] {
        guard let sess = dsmSession else { throw URLError(.userAuthenticationRequired) }
        let cap = capabilities[api]
        let ver = cap.map { min(max(preferredVersion, $0.minVersion), $0.maxVersion) } ?? preferredVersion
        let path = cap.map { Self.normalizePath($0.path) } ?? "/webapi/entry.cgi"

        var all = params
        all["api"] = api
        all["version"] = "\(ver)"
        all["method"] = method
        all["_sid"] = sess.sid
        let query = all.map { "\(Self.qEnc($0.key))=\(Self.qEnc($0.value))" }.joined(separator: "&")

        var req: URLRequest
        if post {
            guard let u = URL(string: sess.baseURL + path) else { throw URLError(.badURL) }
            req = URLRequest(url: u)
            req.httpMethod = "POST"
            req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            req.httpBody = query.data(using: .utf8)
        } else {
            guard let u = URL(string: "\(sess.baseURL)\(path)?\(query)") else { throw URLError(.badURL) }
            req = URLRequest(url: u)
        }
        req.setValue("id=\(sess.sid)", forHTTPHeaderField: "Cookie")
        if let tok = sess.synoToken, !tok.isEmpty { req.setValue(tok, forHTTPHeaderField: "X-SYNO-TOKEN") }

        let (data, _) = try await session.data(for: req)
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              root["success"] as? Bool == true else {
            let code = ((try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["error"] as? [String: Any])?["code"] as? Int ?? -1
            throw NSError(domain: "LanStashDSM", code: code, userInfo: [NSLocalizedDescriptionKey: "DSM \(api).\(method) 错误码 \(code)"])
        }
        return (root["data"] as? [String: Any]) ?? [:]
    }

    public func fetchSystemOverview() async throws -> LanStashSystemOverview {
        let info = try await callApi("SYNO.Core.System", method: "info", preferredVersion: 3)
        let util = try? await callApi("SYNO.Core.System.Utilization", method: "get", preferredVersion: 1, params: [
            "type": encodeParam("SYNO.Core.System.Utilization", "current"),
            "resource": encodeParam("SYNO.Core.System.Utilization", "all")
        ])
        let cpuObj = util?["cpu"] as? [String: Any]
        let cpuPct = min(100, (cpuObj?["user_load"] as? Int ?? 0) + (cpuObj?["system_load"] as? Int ?? 0) + (cpuObj?["other_load"] as? Int ?? 0))
        let memPct = (util?["memory"] as? [String: Any])?["real_usage"] as? Int ?? 0
        let netArr = util?["network"] as? [[String: Any]] ?? []
        let totalNet = netArr.first(where: { ($0["device"] as? String)?.lowercased() == "total" }) ?? netArr.first
        let cpuStr = [info["cpu_family"] as? String, info["cpu_series"] as? String].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " ")
        return LanStashSystemOverview(
            model: info["model"] as? String ?? "",
            firmwareVersion: info["firmware_ver"] as? String ?? "",
            ramSizeMb: info["ram_size"] as? Int ?? 0,
            cpuCores: info["cpu_cores"] as? Int ?? 0,
            cpuDisplay: cpuStr,
            temperatureCelsius: info["sys_temp"] as? Int,
            cpuUsagePercent: cpuPct,
            memoryUsagePercent: memPct,
            networkRxBps: (totalNet?["rx"] as? NSNumber)?.int64Value ?? 0,
            networkTxBps: (totalNet?["tx"] as? NSNumber)?.int64Value ?? 0
        )
    }

    public func fetchStorageSnapshot() async throws -> LanStashStorageSnapshot {
        let d = try await callApi("SYNO.Storage.CGI.Storage", method: "load_info", preferredVersion: 1)
        let overall = ((d["overview_data"] as? [String: Any])?["status_level"] as? String) ?? ""
        let pools: [LanStashStoragePool] = (d["storagePools"] as? [[String: Any]] ?? []).enumerated().map { idx, o in
            let sz = o["size"] as? [String: Any]
            let id = (o["id"] as? String) ?? "pool_\(idx + 1)"
            return LanStashStoragePool(
                id: id,
                name: (o["desc"] as? String)?.isEmpty == false ? (o["desc"] as! String) : id,
                raidType: (o["raidType"] as? String) ?? (o["device_type"] as? String) ?? "RAID",
                status: (o["status"] as? String) ?? "",
                totalBytes: Self.parseInt64(sz?["total"]),
                usedBytes: Self.parseInt64(sz?["used"])
            )
        }
        let volumes: [LanStashVolume] = (d["volumes"] as? [[String: Any]] ?? []).map { o in
            let sz = o["size"] as? [String: Any]
            return LanStashVolume(
                id: (o["id"] as? String) ?? "volume",
                status: (o["status"] as? String) ?? "",
                fileSystem: (o["fs_type"] as? String) ?? "",
                totalBytes: Self.parseInt64(sz?["total"]),
                usedBytes: Self.parseInt64(sz?["used"]),
                isEncrypted: (o["is_encrypted"] as? Bool) == true
            )
        }
        let disks: [LanStashDisk] = (d["disks"] as? [[String: Any]] ?? []).map { o in
            LanStashDisk(
                id: (o["id"] as? String) ?? UUID().uuidString,
                name: (o["name"] as? String) ?? "Disk",
                model: (o["model"] as? String) ?? "",
                sizeBytes: Self.parseInt64(o["size_total"]),
                temperatureCelsius: o["temp"] as? Int,
                smartStatus: (o["smart_status"] as? String) ?? "",
                isSsd: (o["isSsd"] as? Bool) == true
            )
        }
        return LanStashStorageSnapshot(overallStatus: overall, pools: pools, volumes: volumes, disks: disks)
    }

    public func listContainers() async throws -> [LanStashDockerContainer] {
        let d = try await callApi("SYNO.Docker.Container", method: "list", preferredVersion: 1, params: [
            "offset": "0", "limit": "-1", "type": encodeParam("SYNO.Docker.Container", "all")
        ])
        return (d["containers"] as? [[String: Any]] ?? []).map { o in
            let stateObj = (o["State"] as? [String: Any]) ?? (o["state"] as? [String: Any])
            let resolvedState = (o["State"] as? String) ?? (o["state"] as? String)
                ?? (stateObj?["Status"] as? String) ?? (stateObj?["status"] as? String)
                ?? (((stateObj?["Running"] as? Bool) == true || (o["running"] as? Bool) == true) ? "running" : "stopped")
            let status = (o["Status"] as? String) ?? (o["status"] as? String) ?? resolvedState
            let name = ((o["Name"] as? String) ?? (o["name"] as? String) ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            let image = (o["Image"] as? String) ?? (o["image"] as? String) ?? ""
            let id = (o["Id"] as? String) ?? (o["id"] as? String) ?? name
            return LanStashDockerContainer(
                id: id, name: name, image: image, state: resolvedState, status: status,
                isRunning: resolvedState.lowercased() == "running",
                impactWarning: NasMultiServiceClient.containerRestartImpactWarning(name: name, image: image)
            )
        }
    }

    public func controlContainer(name: String, action: String) async throws {
        var params = ["name": encodeParam("SYNO.Docker.Container", name)]
        if action.lowercased() == "delete" {
            params["force"] = "false"
            params["preserve_profile"] = "false"
        }
        _ = try await callApi("SYNO.Docker.Container", method: action, preferredVersion: 1, params: params, post: true)
    }

    public func fetchContainerLogs(limit: Int = 120, containerFilter: String = "") async throws -> [LanStashDockerLog] {
        let trimmed = containerFilter.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty, capabilities["SYNO.Docker.Container.Log"] != nil {
            if let d = try? await callApi("SYNO.Docker.Container.Log", method: "list", preferredVersion: 1, params: [
                "name": encodeParam("SYNO.Docker.Container.Log", trimmed),
                "offset": "0",
                "limit": "\(min(max(limit, 50), 500))",
                "sort_dir": encodeParam("SYNO.Docker.Container.Log", "DESC")
            ]) {
                let parsed = Self.parseDockerLogs(d, fallbackContainer: trimmed)
                if !parsed.isEmpty { return parsed }
            }
        }
        let api = "SYNO.Docker.Log"
        let d = try await callApi(api, method: "list", preferredVersion: 1, params: [
            "action": encodeParam(api, "load"),
            "offset": "0",
            "limit": "\(limit)",
            "sort_by": encodeParam(api, "time"),
            "sort_dir": encodeParam(api, "DESC"),
            "loglevel": encodeParam(api, ""),
            "filter_content": encodeParam(api, trimmed),
            "datefrom": "0",
            "dateto": "0"
        ])
        let parsed = Self.parseDockerLogs(d, fallbackContainer: trimmed.isEmpty ? "Docker" : trimmed)
        if !parsed.isEmpty || trimmed.isEmpty { return parsed }
        let allData = try await callApi(api, method: "list", preferredVersion: 1, params: [
            "action": encodeParam(api, "load"),
            "offset": "0",
            "limit": "\(limit)",
            "sort_by": encodeParam(api, "time"),
            "sort_dir": encodeParam(api, "DESC"),
            "loglevel": encodeParam(api, ""),
            "filter_content": encodeParam(api, ""),
            "datefrom": "0",
            "dateto": "0"
        ])
        let all = Self.parseDockerLogs(allData, fallbackContainer: "Docker")
        let filtered = all.filter { $0.container.localizedCaseInsensitiveContains(trimmed) || $0.message.localizedCaseInsensitiveContains(trimmed) }
        return filtered.isEmpty ? Array(all.prefix(50)) : filtered
    }

    private static func parseDockerLogs(_ d: [String: Any], fallbackContainer: String) -> [LanStashDockerLog] {
        let arr = (d["logs"] ?? d["events"] ?? d["data"] ?? d["list"]) as? [[String: Any]] ?? []
        return arr.enumerated().compactMap { idx, o in
            let msg = (o["event"] as? String) ?? (o["text"] as? String) ?? (o["log"] as? String)
                ?? (o["message"] as? String) ?? (o["description"] as? String) ?? (o["msg"] as? String) ?? (o["content"] as? String) ?? ""
            guard !msg.isEmpty else { return nil }
            let time = (o["time"] as? String) ?? (o["created"] as? String) ?? (o["date"] as? String) ?? (o["timestamp"] as? String) ?? ""
            let level = (o["level"] as? String) ?? (o["loglevel"] as? String) ?? (o["stream"] as? String) ?? "INFO"
            let container = (o["container"] as? String) ?? (o["name"] as? String) ?? (o["user"] as? String) ?? fallbackContainer
            return LanStashDockerLog(id: "\(idx)", time: time, level: level, container: container, message: msg)
        }
    }

    public func pullDockerImage(repository: String, tag: String = "latest") async throws -> String {
        let api = "SYNO.Docker.Image"
        let d = try await callApi(api, method: "pull_start", preferredVersion: 1, params: [
            "repository": encodeParam(api, repository.trimmingCharacters(in: .whitespaces)),
            "tag": encodeParam(api, tag.isEmpty ? "latest" : tag.trimmingCharacters(in: .whitespaces))
        ], post: true)
        return (d["task_id"] as? String) ?? ""
    }

    public func deleteDockerImage(repository: String, tag: String, id: String) async throws {
        let obj: [String: Any] = (!repository.isEmpty && !tag.isEmpty)
            ? ["repository": repository, "tags": [tag]]
            : ["identity": id]
        let raw = (try? String(data: JSONSerialization.data(withJSONObject: [obj]), encoding: .utf8)) ?? "[]"
        _ = try await callApi("SYNO.Docker.Image", method: "delete", preferredVersion: 1, params: ["images": raw], post: true)
    }

    public func controlDockerProject(id: String, action: String) async throws {
        _ = try await callApi("SYNO.Docker.Project", method: action, preferredVersion: 1,
                              params: ["id": encodeParam("SYNO.Docker.Project", id)], post: true)
    }

    public func listDockerImages() async throws -> [LanStashDockerResource] {
        let d = try await callApi("SYNO.Docker.Image", method: "list", preferredVersion: 1, params: ["offset": "0", "limit": "-1", "show_dsm": "false"])
        let arr = (d["images"] ?? d["image"] ?? d["data"] ?? d["list"]) as? [[String: Any]] ?? []
        return arr.map { o in
            let tags = (o["tags"] as? [String] ?? []).joined(separator: ", ")
            return LanStashDockerResource(id: (o["id"] as? String) ?? UUID().uuidString,
                                          title: (o["repository"] as? String) ?? (o["name"] as? String) ?? "",
                                          detail: "Tags: \(tags) · \(ByteCountFormatter.string(fromByteCount: Self.parseInt64(o["size"]), countStyle: .file))")
        }
    }

    public func listDockerNetworks() async throws -> [LanStashDockerResource] {
        let d = try await callApi("SYNO.Docker.Network", method: "list", preferredVersion: 1, params: ["offset": "0", "limit": "-1"])
        let arr = (d["networks"] ?? d["network"] ?? d["data"] ?? d["list"]) as? [[String: Any]] ?? []
        return arr.map { o in
            LanStashDockerResource(id: (o["id"] as? String) ?? UUID().uuidString,
                                   title: (o["name"] as? String) ?? (o["Name"] as? String) ?? "",
                                   detail: "\((o["driver"] as? String) ?? "") · \((o["subnet"] as? String) ?? "")")
        }
    }

    public func listDockerProjects() async throws -> [LanStashDockerResource] {
        let d = try await callApi("SYNO.Docker.Project", method: "list", preferredVersion: 1, params: ["offset": "0", "limit": "-1"])
        let arr = (d["projects"] ?? d["project"] ?? d["data"] ?? d["list"]) as? [[String: Any]] ?? []
        return arr.map { o in
            LanStashDockerResource(id: (o["id"] as? String) ?? (o["project_id"] as? String) ?? UUID().uuidString,
                                   title: (o["name"] as? String) ?? (o["project_name"] as? String) ?? "",
                                   detail: (o["status"] as? String) ?? "")
        }
    }

    public func listFileStation(path: String = "") async throws -> [LanStashFileItem] {
        let api = "SYNO.FileStation.List"
        let isRoot = path.isEmpty || path == "/"
        var p: [String: String] = [
            "offset": "0", "limit": "250",
            "sort_by": encodeParam(api, "name"), "sort_direction": encodeParam(api, "asc"),
            "additional": "[\"real_path\",\"size\",\"owner\",\"time\"]"
        ]
        if !isRoot { p["folder_path"] = encodeParam(api, path) }
        let d = try await callApi(api, method: isRoot ? "list_share" : "list", preferredVersion: 2, params: p)
        let arr = (isRoot ? d["shares"] : d["files"]) as? [[String: Any]] ?? []
        return arr.map { o in
            let add = o["additional"] as? [String: Any]
            return LanStashFileItem(
                path: (o["path"] as? String) ?? "",
                name: (o["name"] as? String) ?? "",
                isDir: isRoot || (o["isdir"] as? Bool) == true,
                size: Self.parseInt64(add?["size"]),
                owner: ((add?["owner"] as? [String: Any])?["user"] as? String) ?? ""
            )
        }
    }

    public func createFileStationFolder(parentPath: String, name: String) async throws {
        let pJson = String(data: try JSONEncoder().encode([parentPath]), encoding: .utf8) ?? "[]"
        let nJson = String(data: try JSONEncoder().encode([name]), encoding: .utf8) ?? "[]"
        _ = try await callApi("SYNO.FileStation.CreateFolder", method: "create", preferredVersion: 2,
                              params: ["folder_path": pJson, "name": nJson], post: true)
    }

    public func listPhotos(sharedSpace: Bool = false, offset: Int = 0, limit: Int = 120, personId: Int? = nil, albumId: Int? = nil) async throws -> [LanStashPhotoItem] {
        let api = sharedSpace ? "SYNO.FotoTeam.Browse.Item" : "SYNO.Foto.Browse.Item"
        var p: [String: String] = [
            "offset": "\(offset)", "limit": "\(limit)", "additional": "[\"thumbnail\",\"resolution\",\"orientation\"]"
        ]
        if let pid = personId { p["person_id"] = "\(pid)" }
        if let aid = albumId { p["album_id"] = "\(aid)" }
        let d = try await callApi(api, method: "list", preferredVersion: 4, params: p)
        let arr = d["list"] as? [[String: Any]] ?? []
        return arr.map { o in
            let res = (o["additional"] as? [String: Any])?["resolution"] as? [String: Any]
            return LanStashPhotoItem(
                id: o["id"] as? Int ?? 0,
                filename: (o["filename"] as? String) ?? "",
                type: (o["type"] as? String) ?? "photo",
                fileSize: Self.parseInt64(o["filesize"]),
                width: res?["width"] as? Int ?? 0,
                height: res?["height"] as? Int ?? 0,
                isSharedSpace: sharedSpace
            )
        }
    }

    public func listPhotoPeople(sharedSpace: Bool = false) async throws -> [LanStashPhotoPerson] {
        let api = sharedSpace ? "SYNO.FotoTeam.Browse.Person" : "SYNO.Foto.Browse.Person"
        let d = try await callApi(api, method: "list", preferredVersion: 1, params: [
            "offset": "0", "limit": "200", "show_more": "true", "additional": "[\"thumbnail\"]"
        ])
        let arr = d["list"] as? [[String: Any]] ?? []
        return arr.compactMap { o in
            guard let id = o["id"] as? Int, id > 0 else { return nil }
            let thumb = (o["additional"] as? [String: Any])?["thumbnail"] as? [String: Any]
            return LanStashPhotoPerson(
                id: id,
                name: (o["name"] as? String) ?? "",
                itemCount: o["item_count"] as? Int ?? 0,
                isSharedSpace: sharedSpace,
                coverUnitId: (thumb?["unit_id"] as? Int) ?? id,
                coverCacheKey: (thumb?["cache_key"] as? String) ?? ""
            )
        }
    }

    public func listPhotoAlbums() async throws -> [LanStashPhotoAlbum] {
        let d = try await callApi("SYNO.Foto.Browse.Album", method: "list", preferredVersion: 4, params: ["offset": "0", "limit": "100"])
        let arr = d["list"] as? [[String: Any]] ?? []
        return arr.map { o in
            LanStashPhotoAlbum(
                id: o["id"] as? Int ?? 0,
                name: (o["name"] as? String) ?? "",
                itemCount: o["item_count"] as? Int ?? 0,
                shared: (o["shared"] as? Bool) == true
            )
        }
    }

    private static func normalizePath(_ raw: String) -> String {
        let p = raw.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return p.lowercased().hasPrefix("webapi/") ? "/" + p : "/webapi/" + p
    }

    private static func qEnc(_ s: String) -> String {
        s.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? s
    }

    private static func parseInt64(_ val: Any?) -> Int64 {
        if let n = val as? NSNumber { return n.int64Value }
        if let s = val as? String, let i = Int64(s) { return i }
        return 0
    }
}
