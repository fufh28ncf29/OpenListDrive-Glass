import AppKit
import OpenListCore
import OpenListSDK
import Security
import SwiftUI

struct MacNasDeviceConfig: Identifiable, Codable, Hashable {
    var id: String = UUID().uuidString
    var name: String = "家庭群晖 NAS"
    var openListLanURL: String = ""
    var openListTailscaleURL: String = ""
    var openListPublicURL: String = ""
    var qbLanURL: String = ""
    var qbTailscaleURL: String = ""
    var qbUsername: String = ""
    var dsmLanURL: String = ""
    var dsmTailscaleURL: String = ""
    var dsmUsername: String = ""
    var dsmDeviceID: String = ""
    var tailscaleTailnet: String = "-"
}

enum MacNasSecretVault {
    private static let service = "io.openlistdrive.glass.nas.secrets"

    static func save(_ value: String, account: String) {
        let data = Data(value.utf8)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
        guard !value.isEmpty else { return }
        var item = query
        item[kSecValueData as String] = data
        SecItemAdd(item as CFDictionary, nil)
    }

    static func load(account: String) -> String {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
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

struct DevicesAndNasView: View {
    @Bindable var coordinator: AppCoordinator

    @State private var devices: [MacNasDeviceConfig] = []
    @State private var selectedDeviceID: String = ""
    @State private var activeTab = 0 // 0=Aria2, 1=qBittorrent, 2=DSM, 3=Tailscale
    @State private var routeBadge = "未配置 NAS"
    @State private var showEditor = false

    // Remote OpenList Aria2 state
    @State private var selectedSiteID: UUID?
    @State private var availableTools: [String] = ["aria2"]
    @State private var selectedTool = "aria2"
    @State private var targetPath = "/"
    @State private var urlsInput = ""
    @State private var aria2Status = ""
    @State private var aria2Tasks: [OpenListOfflineTaskItem] = []

    // qBittorrent state
    @State private var activeQbBaseURL = ""
    @State private var qbStatus = "未连接 qBittorrent"
    @State private var qbMagnetInput = ""
    @State private var qbCategoryInput = ""
    @State private var qbTorrents: [QbTorrentItem] = []
    @State private var pendingRemoveTorrent: QbTorrentItem?
    @State private var removeDeleteFiles = false

    // DSM state
    @State private var activeDsmBaseURL = ""
    @State private var activeDsmSid = ""
    @State private var dsmOtpCode = ""
    @State private var dsmStatus = "未登录 DSM（不影响 OpenList 与 qBittorrent）"
    @State private var dsmHealth: DsmHealthSnapshot?
    @State private var dsmContainers: [DsmContainerItem] = []
    @State private var pendingContainerAction: (container: DsmContainerItem, method: String)?

    // Tailscale state
    @State private var tailscaleDevices: [TailscaleDeviceItem] = []
    @State private var tailscaleStatus = "优先局域网 → Tailscale → 公网 HTTPS；保留系统 Tailscale 客户端"

    private let nasClient = NasMultiServiceClient()
    private static let storeKey = "io.openlistdrive.glass.nas.devices.v1"

    private var activeDevice: MacNasDeviceConfig? {
        devices.first { $0.id == selectedDeviceID } ?? devices.first
    }

    private var selectedSite: SiteProfile? {
        coordinator.sites.first { $0.id == selectedSiteID }
            ?? coordinator.sites.first { $0.kind != .localOpenList }
            ?? coordinator.sites.first
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                headerBar

                Picker("", selection: $activeTab) {
                    Text("远程 Aria2 离线下载").tag(0)
                    Text("qBittorrent 种子").tag(1)
                    Text("群晖 DSM 与 Docker").tag(2)
                    Text("Tailscale 网络").tag(3)
                }
                .pickerStyle(.segmented)

                switch activeTab {
                case 0: aria2Section
                case 1: qbSection
                case 2: dsmSection
                default: tailscaleSection
                }
            }
            .padding(20)
            .padding(.bottom, 84)
        }
        .onAppear {
            loadDevices()
            if selectedSiteID == nil {
                selectedSiteID = coordinator.sites.first(where: { $0.kind != .localOpenList })?.id ?? coordinator.sites.first?.id
            }
            Task {
                await probeActiveRoutes()
                await refreshAria2()
            }
        }
        .sheet(isPresented: $showEditor) {
            if let dev = activeDevice {
                NasDeviceEditorSheet(config: dev) { updated, qbPwd, dsmPwd, tsTok in
                    if let idx = devices.firstIndex(where: { $0.id == updated.id }) {
                        devices[idx] = updated
                    } else {
                        devices.append(updated)
                    }
                    selectedDeviceID = updated.id
                    saveDevices()
                    MacNasSecretVault.save(qbPwd, account: "\(updated.id).qb")
                    MacNasSecretVault.save(dsmPwd, account: "\(updated.id).dsm")
                    MacNasSecretVault.save(tsTok, account: "\(updated.id).ts")
                    coordinator.bannerInfo = "已保存 NAS「\(updated.name)」配置（凭据已存入系统 Keychain）"
                    Task { await probeActiveRoutes() }
                }
            }
        }
        .alert("移除 BT 任务", isPresented: Binding(get: { pendingRemoveTorrent != nil }, set: { if !$0 { pendingRemoveTorrent = nil } })) {
            Button("仅移除任务（保留文件）") {
                if let t = pendingRemoveTorrent {
                    Task {
                        _ = await nasClient.deleteQbTorrent(baseURL: activeQbBaseURL, hash: t.hash, deleteFiles: false, explicitlyConfirmed: false)
                        await refreshQb()
                    }
                }
                pendingRemoveTorrent = nil
            }
            Button("移除并删除磁盘文件", role: .destructive) {
                if let t = pendingRemoveTorrent {
                    Task {
                        _ = await nasClient.deleteQbTorrent(baseURL: activeQbBaseURL, hash: t.hash, deleteFiles: true, explicitlyConfirmed: true)
                        await refreshQb()
                    }
                }
                pendingRemoveTorrent = nil
            }
            Button("取消", role: .cancel) { pendingRemoveTorrent = nil }
        } message: {
            Text("确认从「\(activeDevice?.name ?? "NAS")」的 qBittorrent 移除「\(pendingRemoveTorrent?.name ?? "")」？默认仅移除任务，不会删除文件。")
        }
        .alert("关键容器操作确认", isPresented: Binding(get: { pendingContainerAction != nil }, set: { if !$0 { pendingContainerAction = nil } })) {
            Button("确认执行", role: .destructive) {
                if let act = pendingContainerAction {
                    Task { await executeContainer(act.container, method: act.method) }
                }
                pendingContainerAction = nil
            }
            Button("取消", role: .cancel) { pendingContainerAction = nil }
        } message: {
            Text(pendingContainerAction?.container.impactWarning ?? "确认执行容器操作？")
        }
    }

    private var headerBar: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 10) {
                    Image(systemName: "server.rack")
                        .font(.title2)
                        .foregroundStyle(Color.accentColor)
                    Text("设备与 NAS 多服务中心")
                        .font(.title2.weight(.bold))
                    Text(routeBadge)
                        .font(.caption.weight(.medium))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .liquidGlassCapsule(interactive: false)
                }
                Text("本机 OpenList 独立运行 · 远程 NAS Aria2、qBittorrent、群晖 DSM 监控/Docker 与 Tailscale 智能选路隔离管理")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("探测线路") { Task { await probeActiveRoutes() } }
                .buttonStyle(.bordered)
            Button("配置 NAS") { showEditor = true }
                .buttonStyle(.borderedProminent)
        }
    }

    // MARK: - 1. Remote Aria2 Offline Download

    private var aria2Section: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("远程 OpenList 离线下载（Aria2 / SimpleHttp）").font(.headline)

            HStack(spacing: 10) {
                Picker("执行站点", selection: Binding(
                    get: { selectedSite?.id ?? UUID() },
                    set: { selectedSiteID = $0; Task { await refreshAria2() } }
                )) {
                    ForEach(coordinator.sites) { s in
                        Text("\(s.name) (\(s.kind == .localOpenList ? "本机" : "远程 NAS"))").tag(s.id)
                    }
                }
                .frame(maxWidth: 260)

                Picker("离线引擎", selection: $selectedTool) {
                    ForEach(availableTools, id: \.self) { t in Text(t).tag(t) }
                }
                .frame(maxWidth: 160)

                TextField("目标云盘目录（如 /Crypt/Downloads）", text: $targetPath)
                    .textFieldStyle(.roundedBorder)
            }

            TextEditor(text: $urlsInput)
                .font(.callout.monospaced())
                .frame(height: 82)
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.secondary.opacity(0.25), lineWidth: 1))

            HStack {
                Text("执行链路：\(selectedSite?.name ?? "未选择") → \(selectedTool) → \(targetPath.isEmpty ? "/" : targetPath)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("刷新远程任务") { Task { await refreshAria2() } }
                Button("提交到 NAS 执行") { Task { await submitAria2() } }
                    .buttonStyle(.borderedProminent)
            }

            if !aria2Status.isEmpty {
                Text(aria2Status).font(.caption).foregroundStyle(.secondary)
            }

            ForEach(aria2Tasks) { task in
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(task.name.isEmpty ? task.id : task.name).font(.callout.weight(.medium)).lineLimit(1)
                        if !task.error.isEmpty {
                            Text(task.error).font(.caption2).foregroundStyle(.red).lineLimit(1)
                        }
                    }
                    Spacer()
                    Text(task.stageLabel).font(.caption).foregroundStyle(task.isTransferStage ? Color.accentColor : .secondary)
                    Text(String(format: "%.1f%%", task.progress)).font(.caption.monospacedDigit()).frame(width: 52, alignment: .trailing)
                    Button("重试") { Task { await operateAria2(task, action: "retry") } }.controlSize(.small)
                    Button("删除") { Task { await operateAria2(task, action: "delete") } }.controlSize(.small)
                }
                .padding(8)
                .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 10))
            }
        }
        .padding(16)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    // MARK: - 2. qBittorrent

    private var qbSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("qBittorrent BT 下载与做种管理").font(.headline)
                    Text(qbStatus).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button("连接 / 刷新") { Task { await refreshQb() } }
                Button("打开完整 WebUI") { openQbWebUI() }.buttonStyle(.borderedProminent)
            }

            HStack(spacing: 8) {
                TextField("粘贴磁力链接或种子直链…", text: $qbMagnetInput).textFieldStyle(.roundedBorder)
                TextField("分类（可选）", text: $qbCategoryInput).textFieldStyle(.roundedBorder).frame(width: 140)
                Button("添加到 qB") { Task { await addQbMagnet() } }.buttonStyle(.bordered)
            }

            ForEach(qbTorrents) { t in
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(t.name).font(.callout.weight(.medium)).lineLimit(1)
                        Text("\(String(format: "%.1f%%", t.progress)) · \(Formatters.byteCount(t.size)) · 分享率 \(String(format: "%.2f", t.ratio))\(t.category.isEmpty ? "" : " · \(t.category)")")
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Text(t.stageLabel).font(.caption)
                    Button("暂停") { Task { _ = await nasClient.pauseQbTorrent(baseURL: activeQbBaseURL, hash: t.hash); await refreshQb() } }.controlSize(.small)
                    Button("继续") { Task { _ = await nasClient.resumeQbTorrent(baseURL: activeQbBaseURL, hash: t.hash); await refreshQb() } }.controlSize(.small)
                    Button("移除") { pendingRemoveTorrent = t }.controlSize(.small)
                }
                .padding(8)
                .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 10))
            }
        }
        .padding(16)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    // MARK: - 3. Synology DSM & Docker

    private var dsmSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("群晖 DSM 监控与 Container Manager").font(.headline)
                    Text(dsmStatus).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                TextField("OTP 验证码", text: $dsmOtpCode).textFieldStyle(.roundedBorder).frame(width: 120)
                Button("登录 / 刷新 DSM") { Task { await refreshDsm() } }.buttonStyle(.borderedProminent)
            }

            if let h = dsmHealth {
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("系统负载与存储卷").font(.subheadline.weight(.semibold))
                        Text("CPU \(Int(h.cpuPercent))% · 内存 \(Int(h.memoryPercent))%").font(.callout)
                        ForEach(h.volumesSummary, id: \.self) { v in Text(v).font(.caption).foregroundStyle(.secondary) }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
                    .background(.quaternary.opacity(0.3), in: RoundedRectangle(cornerRadius: 12))

                    VStack(alignment: .leading, spacing: 4) {
                        Text("硬盘 SMART 与温度").font(.subheadline.weight(.semibold))
                        ForEach(h.disksSummary, id: \.self) { d in Text(d).font(.caption).foregroundStyle(.secondary) }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
                    .background(.quaternary.opacity(0.3), in: RoundedRectangle(cornerRadius: 12))
                }
            }

            ForEach(dsmContainers) { c in
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(c.name).font(.callout.weight(.medium))
                        Text(c.image).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer()
                    Text(c.status).font(.caption).foregroundStyle(c.isRunning ? .green : .secondary)
                    Button("启动") { Task { await executeContainer(c, method: "start") } }.controlSize(.small)
                    Button("停止") { requestContainerOp(c, method: "stop") }.controlSize(.small)
                    Button("重启") { requestContainerOp(c, method: "restart") }.controlSize(.small)
                }
                .padding(8)
                .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 10))
            }
        }
        .padding(16)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    // MARK: - 4. Tailscale

    private var tailscaleSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Tailscale 组网选路与设备只读列表").font(.headline)
                    Text(tailscaleStatus).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button("刷新设备") { Task { await refreshTailscale() } }
                Button("官方控制台") {
                    if let url = URL(string: "https://login.tailscale.com/admin/machines") { NSWorkspace.shared.open(url) }
                }.buttonStyle(.borderedProminent)
            }

            ForEach(tailscaleDevices) { d in
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(d.name).font(.callout.weight(.medium))
                        Text("\(d.os) · \(d.addressesDisplay)").font(.caption2).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Text(d.statusLabel).font(.caption).foregroundStyle(d.statusLabel == "在线" ? .green : .secondary)
                    Text(d.lastSeen).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                }
                .padding(8)
                .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 10))
            }
        }
        .padding(16)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    // MARK: - Actions

    private func loadDevices() {
        if let data = UserDefaults.standard.data(forKey: Self.storeKey),
           let decoded = try? JSONDecoder().decode([MacNasDeviceConfig].self, from: data),
           !decoded.isEmpty {
            devices = decoded
            selectedDeviceID = decoded[0].id
        } else {
            let def = MacNasDeviceConfig()
            devices = [def]
            selectedDeviceID = def.id
        }
    }

    private func saveDevices() {
        if let data = try? JSONEncoder().encode(devices) {
            UserDefaults.standard.set(data, forKey: Self.storeKey)
        }
    }

    private func endpoints(_ prefix: String, lan: String, ts: String, pub: String = "") -> [NasEndpointConfig] {
        var list: [NasEndpointConfig] = []
        if !lan.isEmpty { list.append(NasEndpointConfig(id: "\(prefix)-lan", kind: .lan, baseURL: lan)) }
        if !ts.isEmpty { list.append(NasEndpointConfig(id: "\(prefix)-ts", kind: .tailscale, baseURL: ts)) }
        if !pub.isEmpty { list.append(NasEndpointConfig(id: "\(prefix)-pub", kind: .publicHttps, baseURL: pub)) }
        return list
    }

    private func probeActiveRoutes() async {
        guard let dev = activeDevice else { return }
        let eps = endpoints("ol", lan: dev.openListLanURL, ts: dev.openListTailscaleURL, pub: dev.openListPublicURL)
        if eps.isEmpty { routeBadge = "请在「配置 NAS」填写局域网/Tailscale 地址"; return }
        let r = await nasClient.probeBestEndpoint(endpoints: eps, probePath: "/api/public/settings")
        routeBadge = "\(r.routeLabel) · \(r.statusMessage)"
    }

    private func refreshAria2() async {
        guard let site = selectedSite else { return }
        let tok = try? coordinator.credentialStore.load(for: site.id)?.token
        if let tools = try? await nasClient.fetchOfflineDownloadTools(baseURL: site.baseURL, token: tok, targetPath: targetPath), !tools.isEmpty {
            availableTools = tools
            if !tools.contains(selectedTool) { selectedTool = tools[0] }
        }
        aria2Tasks = await nasClient.fetchOfflineTasks(baseURL: site.baseURL, token: tok)
    }

    private func submitAria2() async {
        guard let site = selectedSite else { return }
        let tok = try? coordinator.credentialStore.load(for: site.id)?.token
        let lines = urlsInput.components(separatedBy: .newlines)
        let res = await nasClient.submitOfflineDownload(serviceInstanceID: site.id.uuidString, baseURL: site.baseURL, token: tok, targetPath: targetPath, urls: lines, tool: selectedTool)
        aria2Status = res.message
        if res.accepted {
            urlsInput = ""
            coordinator.bannerInfo = res.message
            await refreshAria2()
        } else {
            coordinator.bannerError = res.message
        }
    }

    private func operateAria2(_ task: OpenListOfflineTaskItem, action: String) async {
        guard let site = selectedSite else { return }
        let tok = try? coordinator.credentialStore.load(for: site.id)?.token
        _ = await nasClient.operateOfflineTask(baseURL: site.baseURL, token: tok, isTransfer: task.isTransferStage, action: action, tid: task.id)
        await refreshAria2()
    }

    private func refreshQb() async {
        guard let dev = activeDevice else { return }
        let eps = endpoints("qb", lan: dev.qbLanURL, ts: dev.qbTailscaleURL)
        guard !eps.isEmpty else { qbStatus = "请先在「配置 NAS」填写 qBittorrent 地址"; return }
        let r = await nasClient.probeBestEndpoint(endpoints: eps, probePath: "/api/v2/app/version")
        guard r.allowCredentials, let ep = r.endpoint else { qbStatus = "不可达：\(r.statusMessage)"; return }
        activeQbBaseURL = ep.normalizedBaseURL
        let pwd = MacNasSecretVault.load(account: "\(dev.id).qb")
        let login = await nasClient.loginQbittorrent(baseURL: activeQbBaseURL, username: dev.qbUsername, password: pwd)
        qbStatus = "\(login.message) · 线路：\(r.routeLabel)"
        if login.ok { qbTorrents = await nasClient.fetchQbTorrents(baseURL: activeQbBaseURL) }
    }

    private func addQbMagnet() async {
        if activeQbBaseURL.isEmpty { await refreshQb() }
        guard !activeQbBaseURL.isEmpty, !qbMagnetInput.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        if await nasClient.addQbMagnet(baseURL: activeQbBaseURL, urls: qbMagnetInput, category: qbCategoryInput) {
            qbMagnetInput = ""
            coordinator.bannerInfo = "已添加到 qBittorrent"
            await refreshQb()
        }
    }

    private func openQbWebUI() {
        let candidate = !activeQbBaseURL.isEmpty ? activeQbBaseURL : (activeDevice?.qbLanURL.isEmpty == false ? activeDevice!.qbLanURL : activeDevice?.qbTailscaleURL ?? "")
        guard let url = URL(string: candidate) else { coordinator.bannerError = "请先配置 qBittorrent 地址"; return }
        NSWorkspace.shared.open(url)
    }

    private func refreshDsm() async {
        guard let dev = activeDevice else { return }
        let eps = endpoints("dsm", lan: dev.dsmLanURL, ts: dev.dsmTailscaleURL)
        guard !eps.isEmpty else { dsmStatus = "请先在「配置 NAS」填写 DSM 地址"; return }
        let r = await nasClient.probeBestEndpoint(endpoints: eps, probePath: "/webapi/query.cgi?api=SYNO.API.Info&version=1&method=query")
        guard r.allowCredentials, let ep = r.endpoint else { dsmStatus = "DSM 不可达：\(r.statusMessage)"; return }
        activeDsmBaseURL = ep.normalizedBaseURL
        let pwd = MacNasSecretVault.load(account: "\(dev.id).dsm")
        let login = await nasClient.loginDsm(baseURL: activeDsmBaseURL, username: dev.dsmUsername, password: pwd, otpCode: dsmOtpCode, deviceID: dev.dsmDeviceID)
        dsmStatus = "\(login.message) · 线路：\(r.routeLabel)"
        guard login.ok else { return }
        activeDsmSid = login.sid
        if !login.did.isEmpty, let idx = devices.firstIndex(where: { $0.id == dev.id }), devices[idx].dsmDeviceID != login.did {
            devices[idx].dsmDeviceID = login.did
            saveDevices()
        }
        dsmHealth = await nasClient.fetchDsmHealth(baseURL: activeDsmBaseURL, sid: activeDsmSid)
        let cont = await nasClient.fetchDsmContainers(baseURL: activeDsmBaseURL, sid: activeDsmSid)
        dsmContainers = cont.containers
        if let err = cont.permissionError { dsmStatus += " · \(err)" }
    }

    private func requestContainerOp(_ c: DsmContainerItem, method: String) {
        if c.impactWarning != nil { pendingContainerAction = (c, method) }
        else { Task { await executeContainer(c, method: method) } }
    }

    private func executeContainer(_ c: DsmContainerItem, method: String) async {
        let ok = await nasClient.operateDsmContainer(baseURL: activeDsmBaseURL, sid: activeDsmSid, name: c.name, method: method)
        coordinator.bannerInfo = ok ? "已对容器 \(c.name) 执行 \(method)" : "容器操作失败"
        dsmContainers = (await nasClient.fetchDsmContainers(baseURL: activeDsmBaseURL, sid: activeDsmSid)).containers
    }

    private func refreshTailscale() async {
        guard let dev = activeDevice else { return }
        let tok = MacNasSecretVault.load(account: "\(dev.id).ts")
        let res = await nasClient.fetchTailscaleDevices(tailnet: dev.tailscaleTailnet, apiToken: tok)
        tailscaleDevices = res.devices
        tailscaleStatus = res.error ?? "已读取 \(res.devices.count) 台 Tailscale 设备（只读模式）"
    }
}

private struct NasDeviceEditorSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State var config: MacNasDeviceConfig
    @State private var qbPassword: String
    @State private var dsmPassword: String
    @State private var tsToken: String
    let onSave: (MacNasDeviceConfig, String, String, String) -> Void

    init(config: MacNasDeviceConfig, onSave: @escaping (MacNasDeviceConfig, String, String, String) -> Void) {
        self._config = State(initialValue: config)
        self._qbPassword = State(initialValue: MacNasSecretVault.load(account: "\(config.id).qb"))
        self._dsmPassword = State(initialValue: MacNasSecretVault.load(account: "\(config.id).dsm"))
        self._tsToken = State(initialValue: MacNasSecretVault.load(account: "\(config.id).ts"))
        self.onSave = onSave
    }

    var body: some View {
        VStack(spacing: 14) {
            Text("配置家庭 NAS 多服务实例").font(.headline)
            Form {
                Section("基础与 OpenList 线路") {
                    TextField("NAS 名称", text: $config.name)
                    TextField("OpenList 局域网地址", text: $config.openListLanURL)
                    TextField("OpenList Tailscale 地址", text: $config.openListTailscaleURL)
                    TextField("OpenList 公网 HTTPS（可选）", text: $config.openListPublicURL)
                }
                Section("qBittorrent（独立会话）") {
                    TextField("qBittorrent 局域网地址", text: $config.qbLanURL)
                    TextField("qBittorrent Tailscale 地址", text: $config.qbTailscaleURL)
                    TextField("用户名", text: $config.qbUsername)
                    SecureField("密码（Keychain 加密）", text: $qbPassword)
                }
                Section("群晖 DSM（独立会话，支持 OTP）") {
                    TextField("DSM 局域网地址", text: $config.dsmLanURL)
                    TextField("DSM Tailscale 地址", text: $config.dsmTailscaleURL)
                    TextField("用户名", text: $config.dsmUsername)
                    SecureField("密码（Keychain 加密）", text: $dsmPassword)
                }
                Section("Tailscale（可选只读设备列表）") {
                    TextField("Tailnet（默认 -）", text: $config.tailscaleTailnet)
                    SecureField("只读 API Token（Keychain 加密）", text: $tsToken)
                }
            }
            .formStyle(.grouped)

            HStack {
                Spacer()
                Button("取消") { dismiss() }
                Button("保存") {
                    onSave(config, qbPassword, dsmPassword, tsToken)
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(18)
        .frame(width: 520, height: 580)
    }
}
