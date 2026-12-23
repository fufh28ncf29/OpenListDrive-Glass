import AppKit
import OpenListCore
import OpenListSDK
import SwiftUI

enum NativeAdminTab: String, CaseIterable, Identifiable {
    case storage = "存储挂载 (94+驱动)"
    case user = "用户与权限"
    case meta = "元信息规则"
    case setting = "站点设置"

    var id: String { rawValue }

    var route: String {
        switch self {
        case .storage: return "storage"
        case .user: return "user"
        case .meta: return "meta"
        case .setting: return "setting"
        }
    }

    var primaryKey: String {
        switch self {
        case .storage: return "mount_path"
        case .user: return "username"
        case .meta: return "path"
        case .setting: return "key"
        }
    }
}

private let openListSettingGroups = [
    "其他", "站点", "样式", "预览", "全局", "离线下载", "索引",
    "单点登录", "LDAP", "S3", "FTP", "流量", "媒体", "转码"
]

private let openListUserRights = [
    "查看隐藏文件", "免密访问", "离线下载", "新建与上传",
    "重命名", "移动", "复制", "删除",
    "WebDAV 读取", "WebDAV 管理", "FTP 读取", "FTP 管理",
    "读取压缩包", "解压", "分享", "自定义分享 ID"
]

private let openListFieldLabels: [String: String] = [
    "mount_path": "挂载路径", "remark": "备注", "order": "排序",
    "root_folder_path": "本地根目录", "root_folder_id": "根目录 ID",
    "cache_expiration": "缓存时间(分钟)", "web_proxy": "使用 Web 代理",
    "disable_index": "禁止索引", "enable_sign": "启用签名",
    "site_title": "站点标题", "logo": "站点图标", "favicon": "标签页图标",
    "username": "用户名", "password": "密码", "base_path": "起始目录",
    "disabled": "禁用账号", "path": "目录路径", "hide": "隐藏规则",
    "readme": "目录说明", "header": "页头内容",
    "p_sub": "密码应用于子目录", "h_sub": "隐藏应用于子目录",
    "r_sub": "说明应用于子目录", "header_sub": "页头应用于子目录",
    "write": "允许写入", "w_sub": "写入应用于子目录",
    "refresh_token": "刷新令牌", "access_token": "访问令牌",
    "cookie": "Cookie", "endpoint": "服务端点",
    "client_id": "Client ID", "client_secret": "Client Secret"
]

private func isSensitiveField(_ key: String) -> Bool {
    ["password", "token", "secret", "cookie", "credential", "passcode", "session"].contains {
        key.lowercased().contains($0)
    }
}

/// Complete Native macOS OpenList Admin Console (zero WebView):
/// Supports all 94+ storage drivers, user permission bitmasks, meta rules, and site settings.
struct NativeAdminView: View {
    @Bindable var coordinator: AppCoordinator

    @ViewState private var selectedTab: NativeAdminTab = .storage
    @ViewState private var records: [AdminJSONRecord] = []
    @ViewState private var driverSchemas: [String: AdminDriverSchema] = [:]
    @ViewState private var searchText = ""
    @ViewState private var selectedSettingGroup = 1
    @ViewState private var isLoading = false
    @ViewState private var errorMessage: String?
    @ViewState private var editorContext: AdminEditorContext?
    @ViewState private var pendingDeleteRecord: AdminJSONRecord?

    private var filteredRecords: [AdminJSONRecord] {
        records.filter { rec in
            let key = rec.string(selectedTab.primaryKey)
            if searchText.isEmpty {
                return selectedTab != .setting || rec.int("group") == selectedSettingGroup
            }
            return [key, openListFieldLabels[key] ?? "", rec.string("driver"), rec.string("remark")]
                .joined(separator: " ")
                .localizedCaseInsensitiveContains(searchText)
        }
    }

    var body: some View {
        VStack(spacing: 14) {
            GlassHeroHeader(
                icon: "slider.horizontal.3",
                iconColor: .accentColor,
                title: "原生管理后台",
                subtitle: driverSchemas.isEmpty
                    ? "支持挂载云盘、用户权限、元信息规则与站点设置"
                    : "已加载 \(driverSchemas.count) 种云存储驱动 · 全原生配置，零 WebView"
            ) {
                AdaptiveGlassCluster(spacing: 8) {
                    HStack(spacing: 8) {
                        if isLoading {
                            ProgressView().controlSize(.small)
                        }
                        Button("在浏览器打开原版后台") {
                            coordinator.openWebAdmin()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)

                        Button {
                            Task { await reloadTab() }
                        } label: {
                            Image(systemName: "arrow.clockwise")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .help("刷新配置")
                    }
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 16)

            HStack(spacing: 12) {
                Picker("管理面板", selection: $selectedTab) {
                    ForEach(NativeAdminTab.allCases) { tab in
                        Text(tab.rawValue).tag(tab)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .frame(maxWidth: 440)

                if selectedTab == .setting {
                    let groups = Array(Set(records.map { $0.int("group") })).sorted()
                    Picker("设置分组", selection: $selectedSettingGroup) {
                        ForEach(groups, id: \.self) { g in
                            Text(openListSettingGroups.indices.contains(g) ? openListSettingGroups[g] : "分组 \(g)").tag(g)
                        }
                    }
                    .frame(width: 150)
                }

                TextField("搜索\(selectedTab.rawValue)…", text: $searchText)
                    .textFieldStyle(.roundedBorder)
                    .frame(maxWidth: 240)

                Spacer()

                if selectedTab != .setting {
                    Button {
                        Task { await openEditor(for: nil) }
                    } label: {
                        Label("添加", systemImage: "plus")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
            }
            .padding(.horizontal, 20)

            if let errorMessage {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red)
                    Text(errorMessage).font(.caption)
                    Spacer()
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .adaptiveGlassSurface(cornerRadius: 12, tint: .red.opacity(0.14))
                .padding(.horizontal, 20)
            }

            Group {
                if coordinator.selectedSite?.isWebDAV == true {
                    ContentUnavailableView(
                        "当前为独立 WebDAV 服务器",
                        systemImage: "externaldrive.badge.icloud",
                        description: Text("原生管理后台适用于本地或远程 OpenList 实例，请在侧边栏切换到 OpenList 站点。")
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if filteredRecords.isEmpty && !isLoading {
                    ContentUnavailableView(
                        "暂无配置项",
                        systemImage: "tray",
                        description: Text("点击右上角「添加」即可原生配置存储驱动、账号权限或目录元信息。")
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        LazyVStack(spacing: 10) {
                            ForEach(filteredRecords) { rec in
                                recordRow(rec)
                                    .padding(14)
                                    .adaptiveGlassSurface(cornerRadius: 14)
                            }
                        }
                        .padding(.horizontal, 20)
                        .padding(.bottom, 20)
                    }
                }
            }
        }
        .navigationTitle("原生管理后台")
        .task(id: "\(selectedTab.rawValue)-\(coordinator.selectedSiteID?.uuidString ?? "")") {
            await reloadTab()
        }
        .sheet(item: $editorContext) { ctx in
            NativeAdminEditorSheet(
                tab: ctx.tab,
                existing: ctx.existing,
                driverSchemas: ctx.driverSchemas
            ) { jsonData, isCreating in
                Task { await saveRecord(route: ctx.tab.route, jsonData: jsonData, isCreating: isCreating) }
            }
        }
        .confirmationDialog(
            "确认移除「\(pendingDeleteRecord?.string(selectedTab.primaryKey) ?? "")」？",
            isPresented: Binding(
                get: { pendingDeleteRecord != nil },
                set: { if !$0 { pendingDeleteRecord = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("确认移除", role: .destructive) {
                if let rec = pendingDeleteRecord {
                    Task { await performAction(rec, action: "delete") }
                }
            }
            Button("取消", role: .cancel) { pendingDeleteRecord = nil }
        }
    }

    @ViewBuilder
    private func recordRow(_ rec: AdminJSONRecord) -> some View {
        let key = rec.string(selectedTab.primaryKey)
        HStack(spacing: 12) {
            Image(systemName: iconForTab)
                .foregroundStyle(Color.accentColor)
                .frame(width: 22)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(selectedTab == .setting ? (openListFieldLabels[key] ?? key) : key)
                        .font(.body.weight(.medium))

                    if selectedTab == .storage, let site = coordinator.selectedSite, site.isPathProtectedReadOnly(key) {
                        StatusBadge("只读保护", color: .orange, systemImage: "lock.fill")
                    }
                }
                Text(subtitle(for: rec))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer()

            if selectedTab == .storage {
                let disabled = rec.bool("disabled")
                if let site = coordinator.selectedSite {
                    Button(site.isPathProtectedReadOnly(key) ? "解除只读" : "只读保护") {
                        Task { await coordinator.toggleReadOnlyStorage(siteID: site.id, mountPath: key) }
                    }
                    .controlSize(.small)
                }
                Button(disabled ? "启用" : "停用") {
                    Task { await performAction(rec, action: disabled ? "enable" : "disable") }
                }
                .controlSize(.small)
            }

            if selectedTab == .user && rec.int("role") == 2 {
                StatusBadge("管理员", color: .blue)
            } else {
                Button("编辑") {
                    Task { await openEditor(for: rec) }
                }
                .controlSize(.small)

                if selectedTab != .setting && !(selectedTab == .user && rec.int("role") != 0) {
                    Button(role: .destructive) {
                        pendingDeleteRecord = rec
                    } label: {
                        Image(systemName: "trash")
                    }
                    .controlSize(.small)
                }
            }
        }
        .padding(.vertical, 4)
    }

    private var iconForTab: String {
        switch selectedTab {
        case .storage: return "externaldrive.fill"
        case .user: return "person.crop.circle.fill"
        case .meta: return "folder.badge.gearshape"
        case .setting: return "slider.horizontal.3"
        }
    }

    private func subtitle(for rec: AdminJSONRecord) -> String {
        switch selectedTab {
        case .storage:
            let state = rec.bool("disabled") ? "已停用" : (rec.string("status") == "work" ? "运行正常" : rec.string("status"))
            return "\(rec.string("driver")) · \(state)\(rec.string("remark").isEmpty ? "" : " · \(rec.string("remark"))")"
        case .user:
            let roleName = rec.int("role") == 2 ? "管理员" : (rec.int("role") == 1 ? "访客" : "普通用户")
            return "\(roleName) · 起始目录 \(rec.string("base_path"))\(rec.bool("disabled") ? " · 已禁用" : "")"
        case .meta:
            let hasPwd = !rec.string("password").isEmpty
            return "\(hasPwd ? "密码保护" : "公开") · \(rec.bool("write") ? "允许写入" : "只读") · \(rec.string("hide").isEmpty ? "无隐藏规则" : "已设隐藏规则")"
        case .setting:
            let k = rec.string("key")
            return isSensitiveField(k) ? "••••••" : String(rec.string("value").prefix(100))
        }
    }

    private func reloadTab() async {
        guard let site = coordinator.selectedSite, !site.isWebDAV,
              let client = coordinator.client(for: site.id) else {
            records = []
            return
        }
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }
        do {
            records = try await client.fetchAdminRecords(route: selectedTab.route)
            if selectedTab == .storage {
                if driverSchemas.isEmpty {
                    driverSchemas = (try? await client.fetchDriverSchemas()) ?? [:]
                }
                if let mounts = try? await client.listStorages() {
                    coordinator.storagesBySite[site.id] = mounts
                }
            }
        } catch {
            errorMessage = "加载管理配置失败（请确认已使用管理员账号登录）: \(error.localizedDescription)"
        }
    }

    private func openEditor(for rec: AdminJSONRecord?) async {
        guard let site = coordinator.selectedSite, let client = coordinator.client(for: site.id) else { return }
        if selectedTab == .storage && driverSchemas.isEmpty {
            driverSchemas = (try? await client.fetchDriverSchemas()) ?? [:]
        }
        var targetRecord = rec
        if selectedTab == .storage, let rec, rec.numericID > 0 {
            targetRecord = (try? await client.fetchAdminStorageDetail(id: rec.numericID)) ?? rec
        }
        editorContext = AdminEditorContext(tab: selectedTab, existing: targetRecord, driverSchemas: driverSchemas)
    }

    private func saveRecord(route: String, jsonData: Data, isCreating: Bool) async {
        guard let site = coordinator.selectedSite, let client = coordinator.client(for: site.id) else { return }
        do {
            try await client.saveAdminRecord(route: route, jsonData: jsonData, isCreating: isCreating)
            coordinator.bannerInfo = "配置已保存并立即生效"
            await reloadTab()
        } catch {
            errorMessage = "保存失败: \(error.localizedDescription)"
        }
    }

    private func performAction(_ rec: AdminJSONRecord, action: String) async {
        guard let site = coordinator.selectedSite, let client = coordinator.client(for: site.id) else { return }
        do {
            try await client.performAdminAction(route: selectedTab.route, action: action, id: rec.numericID)
            coordinator.bannerInfo = "管理操作已执行"
            await reloadTab()
        } catch {
            errorMessage = "执行失败: \(error.localizedDescription)"
        }
    }
}

private struct AdminEditorContext: Identifiable {
    let id = UUID()
    let tab: NativeAdminTab
    let existing: AdminJSONRecord?
    let driverSchemas: [String: AdminDriverSchema]
}

private struct NativeAdminEditorSheet: View {
    let tab: NativeAdminTab
    let existing: AdminJSONRecord?
    let driverSchemas: [String: AdminDriverSchema]
    let onSave: (Data, Bool) -> Void
    @Environment(\.dismiss) private var dismiss

    @ViewState private var selectedDriver = "Local"
    @ViewState private var values: [String: String] = [:]
    @ViewState private var permissionsMask = 0
    @ViewState private var validationError: String?

    private var currentFields: [AdminFieldSpec] {
        switch tab {
        case .storage:
            return driverSchemas[selectedDriver]?.allFields ?? [
                AdminFieldSpec(name: "mount_path", type: "string", required: true),
                AdminFieldSpec(name: "root_folder_path", type: "string", required: true),
                AdminFieldSpec(name: "remark", type: "string")
            ]
        case .user:
            return [
                AdminFieldSpec(name: "username", type: "string", required: true),
                AdminFieldSpec(name: "password", type: "password", required: existing == nil),
                AdminFieldSpec(name: "base_path", type: "string", defaultValue: "/", required: true),
                AdminFieldSpec(name: "disabled", type: "bool", defaultValue: "false")
            ]
        case .meta:
            return [
                AdminFieldSpec(name: "path", type: "string", defaultValue: "/", required: true),
                AdminFieldSpec(name: "password", type: "password"),
                AdminFieldSpec(name: "p_sub", type: "bool", defaultValue: "false"),
                AdminFieldSpec(name: "write", type: "bool", defaultValue: "false"),
                AdminFieldSpec(name: "w_sub", type: "bool", defaultValue: "false"),
                AdminFieldSpec(name: "hide", type: "text"),
                AdminFieldSpec(name: "h_sub", type: "bool", defaultValue: "false"),
                AdminFieldSpec(name: "readme", type: "text"),
                AdminFieldSpec(name: "r_sub", type: "bool", defaultValue: "false")
            ]
        case .setting:
            let key = existing?.string("key") ?? ""
            let type = existing?.string("type") ?? "string"
            let options = (existing?.string("options") ?? "").split(separator: ",").map(String.init)
            return [AdminFieldSpec(name: key, type: type, defaultValue: existing?.string("value") ?? "", options: options, help: existing?.string("help") ?? "")]
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("\(existing == nil ? "添加" : "编辑")\(tab.rawValue)")
                    .font(.title3.weight(.semibold))
                Spacer()
                Button("取消") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("保存") { buildAndSubmit() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            }
            .padding(16)

            if let validationError {
                Text(validationError)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .padding(.bottom, 6)
            }

            Divider()

            Form {
                if tab == .storage {
                    Section("选择存储驱动（共 \(driverSchemas.count) 种）") {
                        Picker("驱动类型", selection: $selectedDriver) {
                            ForEach(driverSchemas.keys.sorted(), id: \.self) { name in
                                Text(name).tag(name)
                            }
                        }
                        .disabled(existing != nil)
                        .onChange(of: selectedDriver) { _, _ in
                            populateDefaults()
                        }
                    }
                }

                Section("参数配置") {
                    ForEach(currentFields) { spec in
                        fieldRow(spec)
                    }
                }

                if tab == .user {
                    Section("用户权限（16 项位掩码）") {
                        ForEach(Array(openListUserRights.enumerated()), id: \.offset) { bit, label in
                            Toggle(label, isOn: Binding(
                                get: { (permissionsMask & (1 << bit)) != 0 },
                                set: { enabled in
                                    if enabled { permissionsMask |= (1 << bit) }
                                    else { permissionsMask &= ~(1 << bit) }
                                }
                            ))
                        }
                    }
                }
            }
            .formStyle(.grouped)
        }
        .frame(width: 620, height: 540)
        .onAppear {
            if let existing {
                if tab == .storage {
                    let drv = existing.string("driver")
                    if !drv.isEmpty { selectedDriver = drv }
                }
                if tab == .user {
                    permissionsMask = existing.int("permission")
                }
            }
            populateDefaults()
        }
    }

    @ViewBuilder
    private func fieldRow(_ spec: AdminFieldSpec) -> some View {
        let title = (openListFieldLabels[spec.name] ?? spec.name) + (spec.required ? " *" : "")
        let binding = Binding<String>(
            get: { values[spec.name] ?? "" },
            set: { values[spec.name] = $0 }
        )

        VStack(alignment: .leading, spacing: 4) {
            if spec.type == "bool" {
                Toggle(title, isOn: Binding(
                    get: { binding.wrappedValue == "true" },
                    set: { binding.wrappedValue = $0 ? "true" : "false" }
                ))
            } else if spec.type == "password" || isSensitiveField(spec.name) {
                SecureField(title, text: binding)
            } else if spec.type == "select" && !spec.options.isEmpty {
                Picker(title, selection: binding) {
                    Text("默认").tag("")
                    ForEach(spec.options, id: \.self) { opt in
                        Text(opt).tag(opt)
                    }
                }
            } else if spec.type == "text" {
                Text(title).font(.caption.weight(.medium))
                TextEditor(text: binding)
                    .frame(minHeight: 70)
                    .font(.body)
            } else {
                HStack {
                    TextField(title, text: binding)
                    if spec.name == "root_folder_path" && selectedDriver == "Local" {
                        Button("选择文件夹…") {
                            let p = NSOpenPanel()
                            p.canChooseDirectories = true
                            p.canChooseFiles = false
                            if p.runModal() == .OK, let url = p.url {
                                binding.wrappedValue = url.path
                            }
                        }
                    }
                }
            }
            if !spec.help.isEmpty {
                Text(spec.help)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func populateDefaults() {
        let orig = existing?.dictionary() ?? [:]
        var additionDict: [String: Any] = [:]
        if let addStr = orig["addition"] as? String,
           let data = addStr.data(using: .utf8),
           let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            additionDict = parsed
        }
        var next: [String: String] = [:]
        for field in currentFields {
            let val: Any? = (tab == .setting) ? orig["value"] : (additionDict[field.name] ?? orig[field.name])
            if let b = val as? Bool {
                next[field.name] = b ? "true" : "false"
            } else if let val, !(val is NSNull) {
                next[field.name] = String(describing: val)
            } else {
                next[field.name] = field.defaultValue
            }
        }
        values = next
    }

    private func buildAndSubmit() {
        var result = existing?.dictionary() ?? [:]
        var addition: [String: Any] = [:]
        if let addStr = result["addition"] as? String,
           let data = addStr.data(using: .utf8),
           let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            addition = parsed
        }

        let additionalKeys = driverSchemas[selectedDriver]?.additionalKeySet ?? []
        if tab == .storage {
            guard (values["mount_path"] ?? "").hasPrefix("/") else {
                validationError = "挂载路径必须以 / 开头（例如 /aliyun 或 /local）"
                return
            }
            result["driver"] = selectedDriver
            result.removeValue(forKey: "mount_details")
        }
        if tab == .user {
            result["permission"] = permissionsMask
        }

        for field in currentFields {
            let raw = values[field.name] ?? ""
            if field.required && raw.isEmpty {
                validationError = "请填写必填项：\(openListFieldLabels[field.name] ?? field.name)"
                return
            }
            let encoded: Any
            if field.type == "bool" {
                encoded = (raw == "true")
            } else if ["number", "int", "int64", "uint", "uint64", "int32", "uint32"].contains(field.type) {
                encoded = Int(raw) ?? 0
            } else {
                encoded = raw
            }

            if tab == .setting {
                result["value"] = field.type == "bool" ? (raw == "true" ? "true" : "false") : raw
            } else if tab == .storage && additionalKeys.contains(field.name) {
                addition[field.name] = encoded
            } else {
                result[field.name] = encoded
            }
        }

        if tab == .storage {
            if let addData = try? JSONSerialization.data(withJSONObject: addition),
               let addStr = String(data: addData, encoding: .utf8) {
                result["addition"] = addStr
            }
        }

        let payloadObject: Any = (tab == .setting) ? [result] : result
        guard let data = try? JSONSerialization.data(withJSONObject: payloadObject) else {
            validationError = "JSON 序列化失败"
            return
        }
        onSave(data, existing == nil)
        dismiss()
    }
}
