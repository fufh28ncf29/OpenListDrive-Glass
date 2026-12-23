import AppKit
import OpenListCore
import OpenListService
import SwiftUI

enum SettingsPane: String, CaseIterable, Identifiable {
    case general = "通用"
    case servers = "服务器及账号"
    case storages = "存储与只读保护"
    case sync = "同步设置"
    case transfers = "传输设置"
    case cache = "本地缓存"
    case finder = "访达挂载与共享"
    case network = "网络及代理"
    case security = "安全与隐私"
    case kernel = "OpenList 内核"
    case notifications = "系统通知"
    case updates = "自动更新"
    case logs = "日志及诊断"
    case about = "关于与开源许可证"

    var id: String { rawValue }

    var symbol: String {
        switch self {
        case .general: return "gearshape"
        case .servers: return "person.2.circle"
        case .storages: return "externaldrive.connected.to.line.below"
        case .sync: return "arrow.triangle.2.circlepath"
        case .transfers: return "arrow.up.arrow.down.circle"
        case .cache: return "internaldrive"
        case .finder: return "externaldrive.badge.icloud"
        case .network: return "network"
        case .security: return "lock.shield"
        case .kernel: return "cpu"
        case .notifications: return "bell.badge"
        case .updates: return "arrow.down.app"
        case .logs: return "doc.text.magnifyingglass"
        case .about: return "info.circle"
        }
    }
}

/// Complete 14-pane native macOS Settings Center (100% free of Apple Developer-signing dependencies).
struct SettingsView: View {
    @Bindable var coordinator: AppCoordinator
    @ViewState private var selectedPane: SettingsPane = .general
    @ViewState private var editingSite: SiteProfile?
    @ViewState private var showAddSite = false
    @ViewState private var loginItemMessage: String = LoginItemManager.statusDescription

    var body: some View {
        NavigationSplitView {
            List(SettingsPane.allCases, selection: $selectedPane) { pane in
                Label(pane.rawValue, systemImage: pane.symbol)
                    .tag(pane)
            }
            .listStyle(.sidebar)
            .navigationSplitViewColumnWidth(min: 195, ideal: 215)
        } detail: {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text(selectedPane.rawValue)
                        .font(.title2.weight(.semibold))
                    paneBody
                }
                .padding(24)
                .frame(maxWidth: 740, alignment: .leading)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .frame(minWidth: 800, minHeight: 560)
        .sheet(isPresented: $showAddSite) {
            SiteEditorSheet(existingSite: nil) { profile, pwd, token in
                Task { await coordinator.addOrUpdateSite(profile, password: pwd, token: token) }
            }
        }
        .sheet(item: $editingSite) { site in
            SiteEditorSheet(existingSite: site) { profile, pwd, token in
                Task { await coordinator.addOrUpdateSite(profile, password: pwd, token: token) }
            }
        }
    }

    @ViewBuilder
    private var paneBody: some View {
        switch selectedPane {
        case .general:
            Form {
                Picker("工作模式", selection: $coordinator.settings.operationMode) {
                    ForEach(OperationMode.allCases) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                Text(coordinator.settings.operationMode.subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Toggle("登录 macOS 时自动启动 (LaunchAgent，无需开发者签名)", isOn: Binding(
                    get: { LoginItemManager.isEnabled || coordinator.settings.launchAtLogin },
                    set: { enabled in
                        coordinator.settings.launchAtLogin = enabled
                        do {
                            try LoginItemManager.setEnabled(enabled)
                            loginItemMessage = LoginItemManager.statusDescription
                        } catch {
                            loginItemMessage = "配置 LaunchAgent 失败: \(error.localizedDescription)"
                        }
                        Task { await coordinator.saveSettings() }
                    }
                ))
                Text("开机自启状态：\(loginItemMessage)")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Toggle("关闭主窗口后保持菜单栏与后台同步运行", isOn: $coordinator.settings.keepRunningWhenWindowClosed)
                Picker("外观主题", selection: $coordinator.settings.theme) {
                    ForEach(AppThemePreference.allCases, id: \.self) { t in
                        Text(t.displayName).tag(t)
                    }
                }
            }
            .formStyle(.grouped)
            .onChange(of: coordinator.settings) { _, _ in
                Task { await coordinator.saveSettings() }
            }

        case .servers:
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("支持同时管理本机 OpenList、家庭 NAS / VPS / Docker 远程 OpenList 及独立 WebDAV 服务器，凭据与缓存严格隔离且重启自动保持登录。")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("添加服务器") { showAddSite = true }
                        .buttonStyle(.borderedProminent)
                }

                ForEach(coordinator.sites) { site in
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(site.name).font(.headline)
                                StatusBadge(site.kind.displayName, color: site.isLocal ? .blue : (site.isWebDAV ? .teal : .purple))
                                StatusBadge(site.authState.displayName, color: site.authState == .authenticated ? .green : .orange)
                            }
                            Text("\(site.baseURLString) · 账号: \(site.username) · 根路径: \(site.rootPath)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("rclone 极速挂载") { Task { await coordinator.mountSiteWithRclone(site) } }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                        Button("WebDAV") { Task { await coordinator.mountSiteInFinderWebDAV(site) } }
                            .controlSize(.small)
                        Button("重连") { Task { await coordinator.connectSite(site) } }
                            .controlSize(.small)
                        Button("编辑") { editingSite = site }
                            .controlSize(.small)
                        if !site.isLocal {
                            Button("删除", role: .destructive) { Task { await coordinator.removeSite(site) } }
                                .controlSize(.small)
                        }
                    }
                    .padding(12)
                    .adaptiveGlassSurface(cornerRadius: 10)
                }
            }

        case .storages:
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("可逐存储开启「只读保护」防止误删改，或在侧边栏「原生管理后台」添加全部 94+ OpenList 网盘驱动。")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("前往原生管理后台") {
                        coordinator.selectedSection = .nativeAdmin
                    }
                    .controlSize(.small)
                }

                ForEach(coordinator.sites.filter { !$0.isWebDAV }) { site in
                    let mounts = coordinator.storagesBySite[site.id] ?? []
                    GroupBox(site.name) {
                        if mounts.isEmpty {
                            HStack {
                                Text("暂无存储信息（请先登录管理员账号或在原生管理后台添加存储）。")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                Spacer()
                            }
                            .padding(8)
                        } else {
                            VStack(spacing: 8) {
                                ForEach(mounts) { mount in
                                    let caps = DriverCapabilityMatrix.capabilities(for: mount.driver)
                                    let isRO = site.isPathProtectedReadOnly(mount.mountPath)
                                    HStack {
                                        VStack(alignment: .leading, spacing: 2) {
                                            HStack(spacing: 6) {
                                                Text("\(mount.mountPath) (\(mount.driver))")
                                                    .font(.callout.weight(.medium))
                                                if isRO { StatusBadge("只读保护", color: .orange, systemImage: "lock.fill") }
                                            }
                                            Text("Hash: \(caps.supportsHash ? caps.hashAlgorithms.joined(separator: ",") : "无") · 可靠mtime: \(caps.hasReliableMtime ? "是" : "否") · 容量: \(mount.totalSpaceBytes.map { Formatters.byteCount($0) } ?? "未上报")")
                                                .font(.caption2)
                                                .foregroundStyle(.secondary)
                                        }
                                        Spacer()
                                        StatusBadge(mount.status, color: mount.isHealthy ? .green : .orange)
                                        Button(isRO ? "解除只读" : "开启只读保护") {
                                            Task { await coordinator.toggleReadOnlyStorage(siteID: site.id, mountPath: mount.mountPath) }
                                        }
                                        .controlSize(.small)
                                    }
                                    Divider()
                                }
                            }
                            .padding(6)
                        }
                    }
                }
            }

        case .sync:
            Form {
                Stepper("远程变更扫描间隔：\(Int(coordinator.settings.syncIntervalSeconds)) 秒", value: $coordinator.settings.syncIntervalSeconds, in: 10...600, step: 10)
                Stepper("批量删除保护阈值：\(coordinator.settings.massDeleteThresholdCount) 个文件", value: $coordinator.settings.massDeleteThresholdCount, in: 5...500, step: 5)
                Toggle("认证失效后自动暂停同步", isOn: $coordinator.settings.autoPauseOnAuthFailure)
                Toggle("发生冲突时始终保留冲突副本", isOn: $coordinator.settings.preserveConflictCopies)
                Toggle("后端支持时启用文件完整性 Hash 校验", isOn: $coordinator.settings.verifyChecksumWhenSupported)
            }
            .formStyle(.grouped)
            .onChange(of: coordinator.settings) { _, _ in
                Task { await coordinator.saveSettings() }
            }

        case .transfers:
            Form {
                HStack {
                    TextField("默认下载目录", text: $coordinator.settings.defaultDownloadDirectory)
                    Button("选择…") {
                        let panel = NSOpenPanel()
                        panel.canChooseDirectories = true
                        panel.canChooseFiles = false
                        panel.canCreateDirectories = true
                        if panel.runModal() == .OK, let url = panel.url {
                            coordinator.settings.defaultDownloadDirectory = url.path
                            Task { await coordinator.saveSettings() }
                        }
                    }
                }
                Stepper("最大并发上传任务数：\(coordinator.settings.maxConcurrentUploads)", value: $coordinator.settings.maxConcurrentUploads, in: 1...10)
                Stepper("最大并发下载任务数：\(coordinator.settings.maxConcurrentDownloads)", value: $coordinator.settings.maxConcurrentDownloads, in: 1...10)
                TextField("上传限速 (KB/s，0 表示不限速)", value: $coordinator.settings.uploadSpeedLimitKBps, format: .number)
                TextField("下载限速 (KB/s，0 表示不限速)", value: $coordinator.settings.downloadSpeedLimitKBps, format: .number)
                Stepper("失败自动重试次数：\(coordinator.settings.maxRetryCount)", value: $coordinator.settings.maxRetryCount, in: 0...10)
                Toggle("支持 HTTP Range 时启用下载断点续传", isOn: $coordinator.settings.enableResumableDownloads)
            }
            .formStyle(.grouped)
            .onChange(of: coordinator.settings) { _, _ in
                Task { await coordinator.saveSettings() }
            }

        case .cache:
            let breakdown = coordinator.storageBreakdown
            Form {
                Section("本地高速目录索引（同时加速「全部文件」、时光相册与 rclone 访达挂载）") {
                    Toggle("启用 SQLite 本地目录索引（秒开已访问/已索引子文件夹与本地秒搜）", isOn: $coordinator.settings.enableLocalDirectoryIndex)
                    Stepper("索引后台自动刷新周期：\(Int(coordinator.settings.localIndexTTLSeconds)) 秒", value: $coordinator.settings.localIndexTTLSeconds, in: 30...3600, step: 30)
                    LabeledContent("当前站点已索引", value: "\(coordinator.localIndexDirectoryCount) 个目录 · \(coordinator.localIndexItemCount) 个项目")
                    LabeledContent("SQLite 索引库磁盘占用", value: Formatters.byteCount(breakdown.indexDatabaseBytes))
                    HStack(spacing: 10) {
                        Button(coordinator.isBuildingLocalIndex ? "停止建立索引" : "立即索引当前站点") {
                            if coordinator.isBuildingLocalIndex {
                                coordinator.stopLocalDirectoryIndexing()
                            } else {
                                coordinator.startLocalDirectoryIndexing(fromPath: "/")
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        Button("清空本地索引", role: .destructive) {
                            Task { await coordinator.clearLocalDirectoryIndex() }
                        }
                    }
                }

                Section("智能媒体库与海报缩略图") {
                    Toggle("视频存在同名 .nfo / 海报 / -thumb 缩略图时自动加载封面并隐藏附属文件", isOn: $coordinator.settings.enableSmartMediaSidecars)
                    Toggle("无同名海报/缩略图的视频自动提取视频首帧缩略图", isOn: $coordinator.settings.enableVideoFrameThumbnails)
                }

                Section("本地存储分项透明占用（总计 \(Formatters.byteCount(breakdown.totalBytes))）") {
                    HStack {
                        LabeledContent("1. SQLite 目录与相册索引库", value: Formatters.byteCount(breakdown.indexDatabaseBytes))
                        Button("清空") { Task { await coordinator.clearLocalDirectoryIndex() } }
                            .controlSize(.small)
                    }
                    HStack {
                        LabeledContent("2. rclone 挂载 VFS 磁盘缓存", value: Formatters.byteCount(breakdown.rcloneVfsCacheBytes))
                        Button("清理") { Task { await coordinator.clearRcloneVfsCache() } }
                            .controlSize(.small)
                    }
                    HStack {
                        LabeledContent("3. 相册与媒体缩略图缓存", value: Formatters.byteCount(breakdown.mediaAndPhotoThumbBytes))
                        Button("清理") { Task { await coordinator.clearMediaAndPhotoThumbCache() } }
                            .controlSize(.small)
                    }
                    HStack {
                        LabeledContent("4. 离线文件与同步缓存", value: Formatters.byteCount(breakdown.syncFileCacheBytes))
                        Button("安全清理") { Task { await coordinator.clearSafeCacheForAllSites() } }
                            .controlSize(.small)
                    }
                    Slider(value: $coordinator.settings.cacheLimitGB, in: 1...200, step: 1) {
                        Text("缓存上限：\(Int(coordinator.settings.cacheLimitGB)) GB")
                    }
                    Stepper("自动释放未固定缓存天数：\(coordinator.settings.autoEvictUnpinnedDays) 天", value: $coordinator.settings.autoEvictUnpinnedDays, in: 1...90)
                    HStack {
                        Button("刷新磁盘占用统计") {
                            Task { await coordinator.refreshStorageBreakdown() }
                        }
                        Button("在访达打开本地数据目录") {
                            NSWorkspace.shared.open(coordinator.container.rootURL)
                        }
                        Text("安全清理始终跳过未上传文件及离线固定文件")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .formStyle(.grouped)
            .onAppear { Task { await coordinator.refreshStorageBreakdown() } }
            .onChange(of: coordinator.settings) { _, _ in
                Task { await coordinator.saveSettings() }
            }

        case .finder:
            VStack(alignment: .leading, spacing: 14) {
                Text("零内核扩展方案：内置访达专调 rclone 挂载引擎 + 薄本地 WebDAV 索引/防垃圾过滤桥（自动内存吞掉 .DS_Store / ._* / Spotlight 噪声、直接从 SQLite 本地索引毫秒响应目录、1M 起步自适应分片 + 零预读彻底杜绝打开文件夹跑满带宽）。若需更佳 POSIX 兼容性，可安装零内核扩展的 FUSE-T。")
                    .font(.callout)
                    .foregroundStyle(.secondary)

                Form {
                    Section("rclone 自动调优极速挂载（推荐）") {
                        LabeledContent(
                            "rclone 引擎状态",
                            value: coordinator.isRcloneAvailable
                                ? "\(coordinator.rcloneVersion ?? "rclone") 已就绪（按内存与磁盘空间自动调优）"
                                : "未检测到内置或系统 rclone"
                        )
                        Picker("挂载模式", selection: $coordinator.settings.rcloneMacEngine) {
                            Text(RcloneMacMountEngine.nfsmount.displayName).tag(RcloneMacMountEngine.nfsmount)
                            Text(
                                coordinator.isFUSETAvailable
                                    ? RcloneMacMountEngine.fuseT.displayName
                                    : "FUSE-T 挂载（未检测到 FUSE-T，将自动回退至 nfsmount）"
                            ).tag(RcloneMacMountEngine.fuseT)
                        }
                        Picker("性能调优预设", selection: $coordinator.settings.rcloneMountPreset) {
                            ForEach(RcloneMountPreset.allCases) { preset in
                                Text(preset.displayName).tag(preset)
                            }
                        }
                    }

                    Section("原生 WebDAV 与局域网共享") {
                        Toggle("启动本机 OpenList 后自动挂载 WebDAV 到访达", isOn: $coordinator.settings.autoMountLocalWebDAV)
                        Toggle("开启局域网 WebDAV / HTTP 共享 (监听 0.0.0.0)", isOn: $coordinator.settings.enableLANWebDAVSharing)
                        if coordinator.settings.enableLANWebDAVSharing || coordinator.settings.localOpenListAllowLAN {
                            let ip = coordinator.lanIPAddress ?? "本机局域网IP"
                            LabeledContent("局域网 WebDAV 地址", value: "http://\(ip):\(coordinator.settings.localOpenListPort)/dav")
                            Text("修改局域网共享开关后，请重启本地 OpenList 服务使其生效。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        } else {
                            LabeledContent("本机 WebDAV 地址", value: "http://127.0.0.1:\(coordinator.settings.localOpenListPort)/dav")
                        }
                    }
                }
                .formStyle(.grouped)
                .onChange(of: coordinator.settings) { _, _ in
                    Task { await coordinator.saveSettings() }
                }

                HStack {
                    if let site = coordinator.selectedSite {
                        Button("使用 rclone 极速挂载「\(site.name)」") {
                            Task { await coordinator.mountSiteWithRclone(site) }
                        }
                        .buttonStyle(.borderedProminent)
                        Button("原生 WebDAV 挂载") {
                            Task { await coordinator.mountSiteInFinderWebDAV(site) }
                        }
                    }
                    Button("刷新已挂载卷") { coordinator.refreshMountedWebDAVVolumes() }
                    Button("打开访达卷目录") { coordinator.openPrimaryDriveInFinder() }
                }

                GroupBox("当前运行中的 rclone 极速挂载 (\(coordinator.activeRcloneMounts.count))") {
                    if coordinator.activeRcloneMounts.isEmpty {
                        Text("当前没有运行中的 rclone 挂载卷。点击上方「使用 rclone 极速挂载」即可按本机内存与磁盘自动调优挂载。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .padding(8)
                    } else {
                        VStack(spacing: 8) {
                            ForEach(coordinator.activeRcloneMounts) { m in
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text("\(m.siteName) (\(m.remoteRootPath))").font(.callout.weight(.medium))
                                        Text("\(m.mountPoint) · \(m.plan.summaryLine)")
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Button("在访达打开") {
                                        NSWorkspace.shared.open(URL(fileURLWithPath: m.mountPoint))
                                    }
                                    .controlSize(.small)
                                    Button("安全卸载", role: .destructive) {
                                        Task { await coordinator.unmountRcloneMount(m) }
                                    }
                                    .controlSize(.small)
                                }
                            }
                        }
                        .padding(6)
                    }
                }

                GroupBox("当前已挂载的原生 WebDAV 访达卷 (\(coordinator.mountedWebDAVVolumes.count))") {
                    if coordinator.mountedWebDAVVolumes.isEmpty {
                        Text("当前没有已挂载的 WebDAV 网络卷。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .padding(8)
                    } else {
                        VStack(spacing: 8) {
                            ForEach(coordinator.mountedWebDAVVolumes) { vol in
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(vol.name).font(.callout.weight(.medium))
                                        Text("\(vol.mountPoint) ← \(vol.sourceURL)")
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Button("在访达打开") {
                                        NSWorkspace.shared.open(URL(fileURLWithPath: vol.mountPoint))
                                    }
                                    .controlSize(.small)
                                    Button("卸载", role: .destructive) {
                                        Task { await coordinator.unmountWebDAVVolume(vol) }
                                    }
                                    .controlSize(.small)
                                }
                            }
                        }
                        .padding(6)
                    }
                }
            }

        case .network:
            Form {
                Picker("代理模式", selection: $coordinator.settings.proxyMode) {
                    ForEach(ProxyMode.allCases, id: \.self) { m in
                        Text(m.displayName).tag(m)
                    }
                }
                if coordinator.settings.proxyMode == .customHTTP || coordinator.settings.proxyMode == .customSOCKS5 {
                    TextField("代理主机（如 127.0.0.1）", text: $coordinator.settings.proxyHost)
                    TextField("代理端口", value: $coordinator.settings.proxyPort, format: .number)
                }
                Stepper("单次请求超时：\(Int(coordinator.settings.requestTimeoutSeconds)) 秒", value: $coordinator.settings.requestTimeoutSeconds, in: 10...120, step: 5)
            }
            .formStyle(.grouped)
            .onChange(of: coordinator.settings) { _, _ in
                Task { await coordinator.saveSettings() }
            }

        case .security:
            Form {
                LabeledContent("凭据持久化方案", value: "AES-256-GCM 本地加密保险库 (0600 权限，零钥匙串弹窗)")
                Toggle("开启本地 OpenList 局域网访问 (0.0.0.0)", isOn: $coordinator.settings.localOpenListAllowLAN)
                Text("默认仅监听 127.0.0.1；开启局域网访问后需重启本地 OpenList 服务生效。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Toggle("完全退出时清理临时下载碎片文件", isOn: $coordinator.settings.clearTempFilesOnExit)
            }
            .formStyle(.grouped)
            .onChange(of: coordinator.settings) { _, _ in
                Task { await coordinator.saveSettings() }
            }

        case .kernel:
            Form {
                LabeledContent("当前 OpenList 内核版本", value: coordinator.installedKernelVersion)
                TextField("本地服务监听端口", value: $coordinator.settings.localOpenListPort, format: .number)
                Toggle("应用启动时自动启动本地 OpenList 服务", isOn: $coordinator.settings.localOpenListAutoStart)
                Toggle("升级内核前自动备份数据库 (data.db & config.json)", isOn: $coordinator.settings.autoBackupDatabaseBeforeKernelUpgrade)
                HStack {
                    Button("检查 OpenList 内核更新") {
                        Task { await coordinator.checkKernelUpdate() }
                    }
                    Button("立即备份数据库") {
                        coordinator.createLocalDatabaseBackup(reason: "settings")
                    }
                }
                if let rel = coordinator.availableKernelUpdate {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("发现版本 \(rel.version)\(rel.isMajorUpgrade ? "（跨大版本，需显式授权）" : "（兼容版本）")")
                            .font(.callout.weight(.semibold))
                        Button("下载校验并安全升级（失败自动回滚）") {
                            Task {
                                do {
                                    try await coordinator.kernelUpdateManager.installRelease(rel, userAuthorizedMajorUpgrade: true)
                                    coordinator.installedKernelVersion = await coordinator.processManager.installedKernelVersion()
                                    coordinator.bannerInfo = "OpenList 内核已升级至 \(rel.version)"
                                } catch {
                                    coordinator.bannerError = error.localizedDescription
                                }
                            }
                        }
                    }
                }
            }
            .formStyle(.grouped)
            .onChange(of: coordinator.settings) { _, _ in
                Task { await coordinator.saveSettings() }
            }

        case .notifications:
            Form {
                Toggle("同步失败或异常时发送 macOS 通知", isOn: $coordinator.settings.notifyOnSyncError)
                Toggle("检测到文件冲突副本时通知", isOn: $coordinator.settings.notifyOnConflict)
                Toggle("站点认证过期导致同步暂停时通知", isOn: $coordinator.settings.notifyOnAuthExpired)
                Toggle("文件传输完成时通知", isOn: $coordinator.settings.notifyOnTransferComplete)
                Button("发送测试系统通知") {
                    SystemNotificationManager.notify(title: "OpenList Drive", subtitle: "系统通知正常", body: "无需苹果开发者签名即可收到同步与传输提醒。")
                }
            }
            .formStyle(.grouped)
            .onChange(of: coordinator.settings) { _, _ in
                Task { await coordinator.saveSettings() }
            }

        case .updates:
            Form {
                LabeledContent("主应用版本", value: "1.0.0 (Build 100)")
                Toggle("自动检查主应用更新 (Sparkle Appcast 2.0)", isOn: $coordinator.settings.autoCheckAppUpdates)
                TextField("Appcast 更新源 URL", text: $coordinator.settings.appUpdateFeedURL)
                Button("立即检查主应用更新") {
                    Task { await coordinator.checkAppUpdate() }
                }
                Text("主应用版本与 OpenList 内核版本独立管理，所有下载组件均强制校验来源与完整性。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .formStyle(.grouped)
            .onChange(of: coordinator.settings) { _, _ in
                Task { await coordinator.saveSettings() }
            }

        case .logs:
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Toggle("启用详细调试日志", isOn: $coordinator.settings.enableVerboseLogging)
                    Spacer()
                    Button("打开数据与日志目录") {
                        NSWorkspace.shared.open(coordinator.container.rootURL)
                    }
                }
                Text("数据目录：\(coordinator.container.rootURL.path)")
                    .font(.caption.monospaced())
                    .textSelection(.enabled)
                GroupBox("最近客户端诊断日志") {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 2) {
                            ForEach(Array(DiagnosticLogger.shared.readRecentLines(maxLines: 80).enumerated()), id: \.offset) { _, line in
                                Text(line)
                                    .font(.system(.caption2, design: .monospaced))
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                        .padding(6)
                    }
                    .frame(height: 240)
                }
            }

        case .about:
            VStack(alignment: .leading, spacing: 12) {
                Text("OpenList Drive for macOS")
                    .font(.title3.weight(.bold))
                Text("版本 1.0.0 · 零开发者签名依赖的 macOS 原生云存储与同步客户端")
                    .foregroundStyle(.secondary)
                Divider()
                Text("开源许可证合规声明")
                    .font(.headline)
                Text("""
                • OpenList Core (OpenListTeam/OpenList): GNU AGPL-3.0 — 作为独立后台子进程运行，未经修改直接分发官方发行版并提供源码获取地址 (https://github.com/OpenListTeam/OpenList)。
                • Sparkle Appcast 2.0 Architecture: MIT License — 兼容标准 Appcast 更新流与校验规范。
                • 本应用已移除全部依赖付费 Apple 开发者签名的组件（无 File Provider 扩展、无 App Groups 沙盒限制），通过原生 WebDAV 访达挂载、FSEvents 本地目录双向同步与 LaunchAgent 实现完整开箱即用体验。
                """)
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
    }
}

struct SiteEditorSheet: View {
    let existingSite: SiteProfile?
    let onSave: (SiteProfile, String?, String?) -> Void
    @Environment(\.dismiss) private var dismiss

    @ViewState private var name = ""
    @ViewState private var kind: SiteKind = .remoteOpenList
    @ViewState private var baseURL = "https://"
    @ViewState private var username = "admin"
    @ViewState private var password = ""
    @ViewState private var token = ""
    @ViewState private var rootPath = "/"

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(existingSite == nil ? "添加服务器 / WebDAV" : "编辑服务器配置")
                .font(.title3.weight(.semibold))

            Form {
                Picker("服务器类型", selection: $kind) {
                    ForEach(SiteKind.allCases) { k in
                        Text(k.displayName).tag(k)
                    }
                }
                TextField("显示名称（如 家庭 NAS / VPS OpenList / 坚果云 WebDAV）", text: $name)
                TextField("服务器地址 (http(s)://host:port 或 WebDAV URL)", text: $baseURL)
                TextField("用户名", text: $username)
                SecureField("密码（持久化加密保存，留空保持不变）", text: $password)
                if kind != .webdav {
                    SecureField("可选：直接提供 OpenList JWT Token", text: $token)
                }
                TextField("起始根路径", text: $rootPath)
            }
            .formStyle(.grouped)

            HStack {
                Spacer()
                Button("取消") { dismiss() }
                Button("保存并连接") {
                    var profile = existingSite ?? SiteProfile(name: name.isEmpty ? kind.displayName : name, kind: kind, baseURLString: baseURL)
                    profile.name = name.isEmpty ? kind.displayName : name
                    profile.kind = kind
                    profile.baseURLString = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
                    profile.username = username.trimmingCharacters(in: .whitespacesAndNewlines)
                    profile.rootPath = OpenListPath.normalize(rootPath)
                    onSave(profile, password.isEmpty ? nil : password, token.isEmpty ? nil : token)
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(20)
        .frame(width: 500)
        .onAppear {
            if let s = existingSite {
                name = s.name
                kind = s.kind
                baseURL = s.baseURLString
                username = s.username
                rootPath = s.rootPath
            }
        }
    }
}
