import SwiftUI
import UIKit
import UniformTypeIdentifiers
import WebKit

// MARK: - Root Navigation Section & Session Manager

enum AppTab: String, CaseIterable, Identifiable {
    case files = "文件"
    case photos = "时光相册"
    case cinema = "媒体中心"
    case music = "音乐中心"
    case books = "图书中心"
    case devices = "设备"
    case settings = "设置"
    var id: String { rawValue }
    var icon: String {
        switch self {
        case .files: return "folder.fill"
        case .photos: return "photo.on.rectangle.angled"
        case .cinema: return "film.stack.fill"
        case .music: return "music.note.list"
        case .books: return "books.vertical.fill"
        case .devices: return "server.rack"
        case .settings: return "gearshape.fill"
        }
    }
}

@MainActor
final class SessionManager: ObservableObject {
    @Published var sites: [SiteConfig]
    @Published var activeSiteID: String
    @Published var activeDrive: Drive?
    @Published var isConnecting = false
    @Published var errorMessage: String?

    private var connectTask: Task<Void, Never>?

    init() {
        let loaded = SiteStore.loadSites()
        let initialSites = loaded.contains(where: { $0.isLocal }) ? loaded : [SiteConfig.localDefault] + loaded
        let savedID = UserDefaults.standard.string(forKey: "activeSiteID") ?? initialSites.first?.id ?? SiteConfig.localDefault.id
        self.sites = initialSites
        self.activeSiteID = initialSites.contains(where: { $0.id == savedID }) ? savedID : (initialSites.first?.id ?? "")
    }

    var activeSite: SiteConfig {
        sites.first(where: { $0.id == activeSiteID }) ?? sites.first ?? .localDefault
    }

    private var healthTask: Task<Void, Never>?

    func checkLocalListener() {
        guard let drive = activeDrive, drive.isLocal, drive.base.host == "127.0.0.1",
              !isConnecting, healthTask == nil else { return }
        healthTask = Task {
            defer { healthTask = nil }
            // An HTTP response, including 401, proves the listener is alive.
            func reachable(_ base: URL) async -> Bool {
                var request = URLRequest(url: base.appendingPathComponent("api/public/settings"))
                request.timeoutInterval = 3
                request.cachePolicy = .reloadIgnoringLocalCacheData
                do { return try await Drive.session.data(for: request).1 is HTTPURLResponse }
                catch { return false }
            }
            for _ in 0..<2 {
                if await reachable(drive.base) { return }
                try? await Task.sleep(nanoseconds: 600_000_000)
                guard !Task.isCancelled, activeSite.isLocal, activeDrive?.base == drive.base,
                      UIApplication.shared.applicationState == .active else { return }
            }
            MobileDiagnostics.shared.warn("Session", "回环监听失效，尝试恢复一次")
            do {
                let recovered = try await Server.shared.connectLocal(restart: true)
                guard !Task.isCancelled, activeSite.isLocal else { return }
                guard await reachable(recovered.base) else { throw DriveError("本机监听恢复失败，请重新启动本机服务") }
                guard !Task.isCancelled else { return }
                activeDrive = recovered
                MobileDiagnostics.shared.info("Session", "已恢复本机监听")
            } catch {
                guard !Task.isCancelled else { return }
                activeDrive = nil
                errorMessage = error.localizedDescription
                MobileDiagnostics.shared.error("Session", error.localizedDescription)
            }
        }
    }

    func connectCurrent() {
        healthTask?.cancel()
        connectTask?.cancel()
        let site = activeSite
        isConnecting = true
        errorMessage = nil
        activeDrive = nil

        connectTask = Task {
            do {
                let (drive, updatedToken) = try await Server.shared.connectSite(site)
                try Task.checkCancellation()
                if let tok = updatedToken, let idx = sites.firstIndex(where: { $0.id == site.id }) {
                    sites[idx].token = tok
                    SiteStore.saveSites(sites)
                }
                activeDrive = drive
                isConnecting = false
                MobileDiagnostics.shared.info("Session", "Connected to '\(site.name)' (isLocal=\(site.isLocal))")
            } catch {
                if !Task.isCancelled {
                    isConnecting = false
                    errorMessage = error.localizedDescription
                    MobileDiagnostics.shared.error("Session", "Connection failed for '\(site.name)': \(error.localizedDescription)")
                }
            }
        }
    }

    func selectSite(_ id: String) {
        activeSiteID = id
        UserDefaults.standard.set(id, forKey: "activeSiteID")
        connectCurrent()
    }

    func addRemoteSite(name: String, baseURL: String, username: String, password: String, token: String) {
        var cleanURL = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        while cleanURL.hasSuffix("/") { cleanURL.removeLast() }
        let newSite = SiteConfig(
            id: "remote-\(UUID().uuidString.prefix(8))",
            name: name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "远程 OpenList" : name.trimmingCharacters(in: .whitespacesAndNewlines),
            isLocal: false,
            baseURL: cleanURL,
            username: username.trimmingCharacters(in: .whitespacesAndNewlines),
            password: password,
            token: token.trimmingCharacters(in: .whitespacesAndNewlines)
        )
        sites.append(newSite)
        SiteStore.saveSites(sites)
        selectSite(newSite.id)
    }

    func removeSite(_ id: String) {
        guard id != SiteConfig.localDefault.id else { return }
        sites.removeAll { $0.id == id }
        SiteStore.saveSites(sites)
        if activeSiteID == id {
            selectSite(sites.first?.id ?? SiteConfig.localDefault.id)
        }
    }

    func importSites(_ incoming: [SiteConfig]) {
        for imp in incoming where !imp.isLocal {
            var cleanURL = imp.baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
            while cleanURL.hasSuffix("/") { cleanURL.removeLast() }
            guard !cleanURL.isEmpty else { continue }
            if let idx = sites.firstIndex(where: {
                !$0.isLocal && $0.baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/ ")).lowercased() == cleanURL.lowercased()
            }) {
                if !imp.name.isEmpty { sites[idx].name = imp.name }
                if !imp.username.isEmpty { sites[idx].username = imp.username }
                if !imp.password.isEmpty { sites[idx].password = imp.password }
                if !imp.token.isEmpty { sites[idx].token = imp.token }
            } else {
                sites.append(SiteConfig(
                    id: "remote-\(UUID().uuidString.prefix(8))",
                    name: imp.name.isEmpty ? "远程 OpenList" : imp.name,
                    isLocal: false,
                    baseURL: cleanURL,
                    username: imp.username.isEmpty ? "admin" : imp.username,
                    password: imp.password,
                    token: imp.token
                ))
            }
        }
        SiteStore.saveSites(sites)
    }
}

// MARK: - Main Application Entry

@main
struct OpenListDriveMobileApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var session = SessionManager()
    @AppStorage("albumRoot") private var albumRoot = ""

    init() {
        MobileDiagnostics.shared.installHandlersAndCheckPreviousSession()
    }

    var body: some Scene {
        WindowGroup {
            RootShellView(session: session, albumRoot: $albumRoot)
                .task {
                    #if LIVE_CONTAINER
                    if session.activeSite.isLocal {
                        let stage = MobileDiagnostics.shared.previousStage
                        session.errorMessage = stage.map { "上次会话最后记录：" + $0 } ?? "完整内核已随包安装，点击下方按钮在本机启动。"
                        return
                    }
                    #endif
                    session.connectCurrent()
                }
                .onChange(of: scenePhase) { _, phase in
                    switch phase {
                    case .background:
                        Server.shared.flush()
                        MobileDiagnostics.shared.markCleanBackground()
                    case .active:
                        MobileDiagnostics.shared.markForegroundActive()
                        session.checkLocalListener()
                    default:
                        break
                    }
                }
        }
    }
}

private struct RootShellView: View {
    @ObservedObject var session: SessionManager
    @Binding var albumRoot: String
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var selectedTab: AppTab = .files
    @State private var showAddRemote = false
    @State private var exportItem: ShareItem?
    @State private var incomingFileURL: URL?
    @State private var incomingUploadStatus: String?
    @State private var incomingToast: String?

    var body: some View {
        GeometryReader { proxy in
            let layout = DriveWindowLayout(width: proxy.size.width, height: proxy.size.height,
                                           tablet: UIDevice.current.userInterfaceIdiom == .pad)
            if let drive = session.activeDrive {
                if layout.sidebar {
                    // Adaptive Split View for iPad mini & unfolded iPhone Duo!
                    NavigationSplitView {
                        List(AppTab.allCases, selection: Binding<AppTab?>(
                            get: { selectedTab },
                            set: { if let v = $0 { selectedTab = v } }
                        )) { tab in
                            Label(tab.rawValue, systemImage: tab.icon).tag(tab)
                        }
                        .navigationTitle("OpenList Drive")
                        .navigationSplitViewColumnWidth(min: 175, ideal: layout.tablet ? 216 : 184, max: 248)
                        .safeAreaInset(edge: .bottom) {
                            siteStatusPill(drive: drive)
                                .padding(12)
                        }
                    } detail: {
                        tabContent(for: selectedTab, drive: drive, hasBottomTabBar: false)
                    }
                } else {
                    TabView(selection: $selectedTab) {
                        tabContent(for: .files, drive: drive, hasBottomTabBar: true)
                            .tabItem { Label(AppTab.files.rawValue, systemImage: AppTab.files.icon) }
                            .tag(AppTab.files)

                        tabContent(for: .photos, drive: drive, hasBottomTabBar: true)
                            .tabItem { Label(AppTab.photos.rawValue, systemImage: AppTab.photos.icon) }
                            .tag(AppTab.photos)

                        tabContent(for: .cinema, drive: drive, hasBottomTabBar: true)
                            .tabItem { Label(AppTab.cinema.rawValue, systemImage: AppTab.cinema.icon) }
                            .tag(AppTab.cinema)

                        tabContent(for: .music, drive: drive, hasBottomTabBar: true)
                            .tabItem { Label(AppTab.music.rawValue, systemImage: AppTab.music.icon) }
                            .tag(AppTab.music)

                        tabContent(for: .books, drive: drive, hasBottomTabBar: true)
                            .tabItem { Label(AppTab.books.rawValue, systemImage: AppTab.books.icon) }
                            .tag(AppTab.books)

                        tabContent(for: .devices, drive: drive, hasBottomTabBar: true)
                            .tabItem { Label(AppTab.devices.rawValue, systemImage: AppTab.devices.icon) }
                            .tag(AppTab.devices)

                        tabContent(for: .settings, drive: drive, hasBottomTabBar: true)
                            .tabItem { Label(AppTab.settings.rawValue, systemImage: AppTab.settings.icon) }
                            .tag(AppTab.settings)
                    }
                }
            } else {
                startupView
            }
        }
        .sheet(isPresented: $showAddRemote) {
            AddRemoteSiteSheet { name, url, user, pass, tok in
                session.addRemoteSite(name: name, baseURL: url, username: user, password: pass, token: tok)
            }
        }
        .sheet(item: $exportItem) { item in
            ShareSheet(items: [item.url])
        }
        .sheet(isPresented: Binding(
            get: { incomingFileURL != nil && session.activeDrive != nil },
            set: { if !$0 { incomingFileURL = nil } }
        )) {
            if let url = incomingFileURL, let drive = session.activeDrive {
                CloudFolderPickerSheet(
                    drive: drive,
                    title: "上传「\(url.lastPathComponent)」到",
                    initialPath: "/"
                ) { dstDir in
                    incomingFileURL = nil
                    uploadSharedFile(url, drive: drive, toDir: dstDir)
                }
            }
        }
        .onOpenURL { url in
            guard url.isFileURL else { return }
            MobileDiagnostics.shared.info("ShareIn", "Received file via OpenIn/Share: \(url.lastPathComponent)")
            incomingFileURL = url
        }
        .overlay(alignment: .bottom) {
            VStack(spacing: 8) {
                if let status = incomingUploadStatus {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(status).font(.caption.weight(.medium)).lineLimit(1)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .liquidGlassCapsule(interactive: false)
                }
                if let toast = incomingToast {
                    Text(toast)
                        .font(.caption.weight(.medium))
                        .padding(.horizontal, 16)
                        .padding(.vertical, 9)
                        .liquidGlassCapsule(interactive: false)
                }
                if selectedTab != .music {
                    MobileLiquidGlassMiniPlayer()
                }
            }
            .padding(.bottom, 62)
        }
    }

    private func uploadSharedFile(_ url: URL, drive: Drive, toDir: String) {
        incomingUploadStatus = "正在上传 \(url.lastPathComponent) 至 \(toDir)..."
        Task {
            do {
                try await drive.uploadFile(localURL: url, toDir: toDir) { _ in }
                await MainActor.run {
                    incomingUploadStatus = nil
                    incomingToast = "已成功上传 \(url.lastPathComponent)"
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2.8) { incomingToast = nil }
                }
            } catch {
                await MainActor.run {
                    incomingUploadStatus = nil
                    incomingToast = "上传失败：\(error.localizedDescription)"
                    DispatchQueue.main.asyncAfter(deadline: .now() + 3.5) { incomingToast = nil }
                }
            }
        }
    }

    @ViewBuilder
    private func tabContent(for tab: AppTab, drive: Drive, hasBottomTabBar: Bool) -> some View {
        switch tab {
        case .files:
            NavigationStack {
                FileBrowserView(drive: drive, path: "/", albumRoot: $albumRoot)
            }
        case .photos:
            PhotosView(drive: drive, albumRoot: $albumRoot, hasBottomTabBar: hasBottomTabBar) {
                selectedTab = .devices
            }
        case .cinema:
            MobileCinemaCenterView(drive: drive)
        case .music:
            MobileMusicCenterView(drive: drive, hasBottomTabBar: hasBottomTabBar)
        case .books:
            MobileBooksCenterView(drive: drive, hasBottomTabBar: hasBottomTabBar)
        case .devices:
            MobileNasDevicesView(session: session)
        case .settings:
            SettingsView(session: session, drive: drive, albumRoot: $albumRoot)
        }
    }

    private func siteStatusPill(drive: Drive) -> some View {
        HStack(spacing: 8) {
            Circle().fill(Color.green).frame(width: 8, height: 8)
            VStack(alignment: .leading, spacing: 1) {
                Text(drive.siteName).font(.caption.weight(.semibold)).lineLimit(1)
                Text(drive.isLocal ? "本机内核运行中" : "远程直连模式").font(.caption2).foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .liquidGlassCard(cornerRadius: 14)
    }

    private var waitingForCore: Bool {
        #if LIVE_CONTAINER
        session.activeSite.isLocal && !session.isConnecting
        #else
        false
        #endif
    }

    private var startupView: some View {
        ZStack {
            AmbientGlassBackdrop()
            VStack(spacing: 20) {
                Image(systemName: session.isConnecting || waitingForCore ? "cloud.fill" : "exclamationmark.triangle.fill")
                    .font(.system(size: 54))
                    .foregroundStyle(session.isConnecting ? Color.accentColor : Color.orange)

                Text(session.isConnecting ? "正在连接 \(session.activeSite.name)..." : waitingForCore ? "本机 OpenList" : "连接未就绪")
                    .font(.title3.weight(.semibold))

                if session.isConnecting {
                    ProgressView()
                        .controlSize(.large)
                    Text(session.activeSite.isLocal
                         ? "首次启动本机 OpenList 核心可能需要 1–3 秒初始化..."
                         : "正在验证远程 OpenList 站点会话...")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                } else if let err = session.errorMessage {
                    Text(err)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)

                    VStack(spacing: 10) {
                        Button {
                            session.connectCurrent()
                        } label: {
                            Label(waitingForCore ? "启动本机服务" : "重试连接", systemImage: waitingForCore ? "power" : "arrow.clockwise")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)

                        Button {
                            showAddRemote = true
                        } label: {
                            Label("连接远程 OpenList 站点（免本机内核）", systemImage: "server.rack")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.large)

                        if session.sites.count > 1 {
                            Menu {
                                ForEach(session.sites) { s in
                                    Button(s.name) { session.selectSite(s.id) }
                                }
                            } label: {
                                Label("切换已保存的站点", systemImage: "arrow.triangle.2.circlepath")
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.bordered)
                        }

                        Button {
                            let ctx = "ActiveSite=\(session.activeSite.name) | isLocal=\(session.activeSite.isLocal) | Error=\(err)"
                            exportItem = ShareItem(url: MobileDiagnostics.shared.buildExportableReportURL(extraContext: ctx))
                        } label: {
                            Label("导出错误诊断日志", systemImage: "doc.text.magnifyingglass")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderless)
                        .padding(.top, 4)
                    }
                }
            }
            .padding(26)
            .liquidGlassCard(cornerRadius: 26)
            .padding(.horizontal, 24)
            .frame(maxWidth: 460)
        }
    }
}

// MARK: - Settings, Storage Breakdown & Diagnostics Export

private struct SettingsView: View {
    @ObservedObject var session: SessionManager
    let drive: Drive
    @Binding var albumRoot: String

    @AppStorage("thumbBudgetMB") private var thumbBudgetMB = 256
    @AppStorage("allowFullThumb") private var allowFullThumb = true

    @State private var breakdown = MobileStorageBreakdown()
    @State private var showWebAdmin = false
    @State private var showAddRemote = false
    @State private var showLogViewer = false
    @State private var showImportConfig = false
    @State private var exportItem: ShareItem?
    @State private var statusBanner: String?
    @State private var crashCount = 0

    var body: some View {
        NavigationStack {
            List {
                // Automatic Crash Analysis Alert Banner (if previous launch died unexpectedly!)
                if let crashName = MobileDiagnostics.shared.detectedPreviousCrashReport {
                    Section {
                        VStack(alignment: .leading, spacing: 8) {
                            Label("检测到上次运行异常退出", systemImage: "exclamationmark.octagon.fill")
                                .font(.headline)
                                .foregroundStyle(.orange)
                            Text("已自动生成系统分析报告（\(crashName)），包含崩溃前最近 80 条日志与运行环境信息。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            HStack(spacing: 12) {
                                Button("一键导出分析报告") { exportDiagnostics() }
                                    .buttonStyle(.borderedProminent)
                                    .controlSize(.small)
                                Button("查看日志") { showLogViewer = true }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                }

                // Section 1: Local & Remote OpenList Sites
                Section("OpenList 站点与服务端模式") {
                    ForEach(session.sites) { site in
                        Button {
                            if site.id != session.activeSiteID {
                                session.selectSite(site.id)
                            }
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: site.isLocal ? "iphone.gen3" : "server.rack")
                                    .font(.title3)
                                    .foregroundStyle(site.id == session.activeSiteID ? Color.accentColor : Color.secondary)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(site.name)
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(.primary)
                                    Text(site.isLocal ? "本机内置 OpenList v4.2.10（按需启动）" : site.baseURL)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                                Spacer()
                                if site.id == session.activeSiteID {
                                    Image(systemName: "checkmark.circle.fill")
                                        .foregroundStyle(.green)
                                }
                            }
                        }
                        .swipeActions(edge: .trailing) {
                            if !site.isLocal {
                                Button(role: .destructive) {
                                    session.removeSite(site.id)
                                } label: {
                                    Label("删除", systemImage: "trash")
                                }
                            }
                        }
                    }

                    Button {
                        showAddRemote = true
                    } label: {
                        Label("添加远程 OpenList 站点（群晖 / NAS / VPS）", systemImage: "plus.circle")
                    }

                    if drive.isLocal {
                        Button {
                            showWebAdmin = true
                        } label: {
                            Label("管理本机存储与 Crypt（Web 面板）", systemImage: "slider.horizontal.3")
                        }
                    }
                }

                // Section 2: Cloud Photos Preferences
                Section("时光相册配置") {
                    LabeledContent("当前相册目录", value: albumRoot.isEmpty ? "未设置" : albumRoot)
                    Picker("缩略图磁盘上限 (LRU)", selection: $thumbBudgetMB) {
                        Text("128 MB").tag(128)
                        Text("256 MB（推荐）").tag(256)
                        Text("512 MB").tag(512)
                    }
                    Toggle("无内嵌缩略图时允许补载小图（≤ 12 MiB）", isOn: $allowFullThumb)
                }

                // Section 3: Transparent 4-Part Local Storage Breakdown
                Section("本地存储与缓存明细（共 \(formatByteCount(breakdown.totalBytes))）") {
                    LabeledContent("SQLite 目录与相册索引", value: formatByteCount(breakdown.sqliteIndexBytes))
                    LabeledContent("缩略图 LRU 磁盘缓存", value: formatByteCount(breakdown.thumbnailCacheBytes))
                    LabeledContent("临时下载 / 预览文件", value: formatByteCount(breakdown.tempDownloadsBytes))
                    LabeledContent("本机 OpenList 核心数据", value: formatByteCount(breakdown.openListCoreBytes))

                    Button("清理缩略图缓存（不影响配置与索引）") {
                        Task {
                            await Images.shared.clear()
                            await MobileDatabase.shared.clearThumbnailCache()
                            await refreshStorage()
                            statusBanner = "已清理缩略图缓存"
                        }
                    }
                    Button("清理临时下载文件") {
                        Task {
                            await MobileDatabase.shared.clearTempDownloads()
                            await refreshStorage()
                            statusBanner = "已清理临时下载文件"
                        }
                    }
                    Button("重建本地索引（保留收藏）", role: .destructive) {
                        Task {
                            do {
                                try await MobileDatabase.shared.clearAllIndexes()
                                await refreshStorage()
                                statusBanner = "已保留收藏，返回相册后将重新索引"
                            } catch { statusBanner = error.localizedDescription }
                        }
                    }
                }

                // Section 4: Universal Cross-Platform Config Export & Import
                Section("跨端配置导出与导入（四端通用）") {
                    Text("导出一份标准 JSON 配置文件（包含远程站点与凭据、三大中心目录、TMDB 刮削设置、时光相册目录、歌词开关及统一引擎收藏/跳过片头片尾/歌单/在线书源），任意一端导出后均可直接导入其余三端。")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    Button {
                        Task { await exportCrossPlatformConfig() }
                    } label: {
                        Label("一键导出跨端配置文件 (.json)", systemImage: "square.and.arrow.up.on.square")
                    }

                    Button {
                        showImportConfig = true
                    } label: {
                        Label("导入跨端配置文件 (.json)", systemImage: "square.and.arrow.down.on.square")
                    }
                }

                // Section 5: Diagnostics, Crash Analysis & Log Export
                Section("错误诊断与详细日志") {
                    Toggle("详细调试日志（Verbose）", isOn: Binding(
                        get: { MobileDiagnostics.shared.verboseEnabled },
                        set: { MobileDiagnostics.shared.verboseEnabled = $0 }
                    ))
                    LabeledContent("运行环境", value: MobileDiagnostics.isLikelyLiveContainer() ? "LiveContainer 来宾容器" : "独立安装")
                    LabeledContent("当前内存占用", value: formatByteCount(MobileDiagnostics.currentResidentMemoryBytes()))
                    LabeledContent("历史崩溃/异常分析", value: crashCount == 0 ? "无" : "\(crashCount) 份报告")

                    Button {
                        showLogViewer = true
                    } label: {
                        Label("查看实时运行日志", systemImage: "terminal")
                    }

                    Button {
                        exportDiagnostics()
                    } label: {
                        Label("一键导出完整诊断日志包（已自动脱敏）", systemImage: "square.and.arrow.up")
                    }

                    if crashCount > 0 {
                        Button("清除历史崩溃记录", role: .destructive) {
                            MobileDiagnostics.shared.clearCrashReports()
                            crashCount = 0
                            statusBanner = "已清除历史崩溃分析记录"
                        }
                    }
                }

                if let banner = statusBanner {
                    Section {
                        Text(banner).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            .navigationTitle("设置")
            .task { await refreshStorage() }
            .sheet(isPresented: $showWebAdmin) {
                LocalWebAdminSheet(drive: drive)
            }
            .sheet(isPresented: $showAddRemote) {
                AddRemoteSiteSheet { name, url, user, pass, tok in
                    session.addRemoteSite(name: name, baseURL: url, username: user, password: pass, token: tok)
                }
            }
            .sheet(isPresented: $showLogViewer) {
                LogViewerSheet(onExport: { exportDiagnostics() })
            }
            .sheet(item: $exportItem) { item in
                ShareSheet(items: [item.url])
            }
            .fileImporter(isPresented: $showImportConfig, allowedContentTypes: [.json]) { result in
                switch result {
                case .success(let url):
                    Task { await importCrossPlatformConfig(from: url) }
                case .failure(let err):
                    statusBanner = "选择配置文件失败：\(err.localizedDescription)"
                }
            }
        }
    }

    private func exportCrossPlatformConfig() async {
        statusBanner = "正在打包四端通用配置文件…"
        let sitesList: [[String: Any]] = session.sites.map { s in
            [
                "id": s.id,
                "name": s.name,
                "kind": s.isLocal ? "local_openlist" : "remote_openlist",
                "is_local": s.isLocal,
                "base_url": s.baseURL,
                "username": s.username,
                "password": s.password,
                "token": s.token,
                "root_path": "/"
            ]
        }

        let store = MobileCentersStore.shared
        let scopesList: [[String: Any]] = store.scopes.map { sc in
            [
                "scope_id": sc.id,
                "site_id": session.activeSiteID,
                "root_path": sc.rootPath,
                "kind": sc.kind,
                "writeback_nfo": sc.writebackNfo,
                "label": (sc.rootPath as NSString).lastPathComponent
            ]
        }

        var photoSrcs: [[String: Any]] = []
        if !albumRoot.isEmpty {
            photoSrcs.append([
                "remote_path": albumRoot,
                "title": (albumRoot as NSString).lastPathComponent
            ])
        }

        var payload: [String: Any] = [
            "schema_version": 1,
            "format": "openlistdrive_glass_config",
            "exported_at": ISO8601DateFormatter().string(from: Date()),
            "source_platform": "ios",
            "sites": sitesList,
            "scopes": scopesList,
            "scraper": [
                "tmdb_api_key": store.tmdbApiKey,
                "tmdb_api_base": store.tmdbApiBase,
                "bangumi_api_base": "https://api.bgm.tv",
                "default_writeback": store.defaultWriteback
            ],
            "photos": [
                "album_root": albumRoot,
                "sources": photoSrcs
            ],
            "music": [
                "lrclib_enabled": MobileAudioPlayerController.shared.lrclibAutoFetchEnabled
            ]
        ]

        let engPort = MobileGlassEngineClient.shared.port
        let engToken = MobileGlassEngineClient.shared.token
        if engPort > 0, let url = URL(string: "http://127.0.0.1:\(engPort)/v1/config/export") {
            var req = URLRequest(url: url)
            if !engToken.isEmpty { req.setValue("Bearer \(engToken)", forHTTPHeaderField: "Authorization") }
            if let (data, resp) = try? await URLSession.shared.data(for: req),
               (resp as? HTTPURLResponse)?.statusCode == 200,
               let engObj = try? JSONSerialization.jsonObject(with: data) {
                payload["engine_data"] = engObj
            }
        }

        guard let jsonData = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys]) else {
            statusBanner = "导出配置文件失败"
            return
        }
        let dest = FileManager.default.temporaryDirectory.appendingPathComponent("OpenListDrive-Glass-Config.json")
        do {
            try jsonData.write(to: dest, options: .atomic)
            exportItem = ShareItem(url: dest)
            statusBanner = "已生成配置文件（共 \(sitesList.count) 个站点、\(scopesList.count) 个中心目录）"
        } catch {
            statusBanner = "导出失败：\(error.localizedDescription)"
        }
    }

    private func importCrossPlatformConfig(from url: URL) async {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }

        guard let data = try? Data(contentsOf: url),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            statusBanner = "配置文件格式无效（无法解析 JSON）"
            return
        }

        var importedSites = 0
        var importedScopes = 0

        if let sitesArr = root["sites"] as? [[String: Any]] {
            var incoming: [SiteConfig] = []
            for o in sitesArr {
                let isLocal = o["is_local"] as? Bool ?? false
                let baseURL = (o["base_url"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if isLocal || baseURL.isEmpty { continue }
                incoming.append(SiteConfig(
                    id: o["id"] as? String ?? "remote-\(UUID().uuidString.prefix(8))",
                    name: o["name"] as? String ?? "远程 OpenList",
                    isLocal: false,
                    baseURL: baseURL,
                    username: o["username"] as? String ?? "admin",
                    password: o["password"] as? String ?? "",
                    token: o["token"] as? String ?? ""
                ))
                importedSites += 1
            }
            if !incoming.isEmpty { session.importSites(incoming) }
        }

        let store = MobileCentersStore.shared
        var incomingScopes = (root["scopes"] as? [[String: Any]]) ?? []
        if let eng = root["engine_data"] as? [String: Any],
           let engScopes = eng["scopes"] as? [[String: Any]] {
            incomingScopes.append(contentsOf: engScopes)
        }
        var seen = Set(store.scopes.map { "\($0.kind)|\($0.rootPath)" })
        for o in incomingScopes {
            var rp = (o["root_path"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let kind = (o["kind"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if rp.isEmpty || kind.isEmpty { continue }
            if !rp.hasPrefix("/") { rp = "/" + rp }
            if rp.count > 1 && rp.hasSuffix("/") { rp.removeLast() }
            guard seen.insert("\(kind)|\(rp)").inserted else { continue }
            let wb = o["writeback_nfo"] as? Bool ?? ["movie", "tv", "anime"].contains(kind)
            store.scopes.append(MobileCenterScope(rootPath: rp, kind: kind, writebackNfo: wb))
            importedScopes += 1
        }
        if let scObj = root["scraper"] as? [String: Any] {
            let key = (scObj["tmdb_api_key"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !key.isEmpty { store.tmdbApiKey = key }
            if let base = scObj["tmdb_api_base"] as? String, !base.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                store.tmdbApiBase = base.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if let wb = scObj["default_writeback"] as? Bool {
                store.defaultWriteback = wb
            }
        }
        store.save()

        if let phObj = root["photos"] as? [String: Any] {
            var newRoot = (phObj["album_root"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if newRoot.isEmpty, let srcs = phObj["sources"] as? [[String: Any]], let first = srcs.first?["remote_path"] as? String {
                newRoot = first.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if !newRoot.isEmpty { albumRoot = newRoot }
        }

        if let mObj = root["music"] as? [String: Any], let lr = mObj["lrclib_enabled"] as? Bool {
            MobileAudioPlayerController.shared.lrclibAutoFetchEnabled = lr
        }

        let engPort = MobileGlassEngineClient.shared.port
        let engToken = MobileGlassEngineClient.shared.token
        if engPort > 0, let apiURL = URL(string: "http://127.0.0.1:\(engPort)/v1/config/import") {
            var reqBody: [String: Any] = ["target_site_id": session.activeSiteID]
            if let engData = root["engine_data"] { reqBody["engine_data"] = engData }
            if let scopesRaw = root["scopes"] { reqBody["scopes"] = scopesRaw }
            if let body = try? JSONSerialization.data(withJSONObject: reqBody) {
                var req = URLRequest(url: apiURL)
                req.httpMethod = "POST"
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                if !engToken.isEmpty { req.setValue("Bearer \(engToken)", forHTTPHeaderField: "Authorization") }
                req.httpBody = body
                _ = try? await URLSession.shared.data(for: req)
            }
        }

        statusBanner = "导入完成：远程站点 \(importedSites) 个、中心目录 \(importedScopes) 个（已同步刮削、相册、歌词与统一引擎数据）"
    }

    private func refreshStorage() async {
        breakdown = await MobileDatabase.shared.computeStorageBreakdown()
        crashCount = MobileDiagnostics.shared.listCrashReports().count
    }

    private func exportDiagnostics() {
        let ctx = """
        ActiveSite=\(session.activeSite.name) (isLocal=\(session.activeSite.isLocal))
        AlbumRoot=\(albumRoot)
        ThumbBudgetMB=\(thumbBudgetMB)
        StorageTotal=\(formatByteCount(breakdown.totalBytes))
        """
        exportItem = ShareItem(url: MobileDiagnostics.shared.buildExportableReportURL(extraContext: ctx))
    }
}

// MARK: - Add Remote Site Sheet, Log Viewer & Local Web Admin

private struct AddRemoteSiteSheet: View {
    let onAdd: (String, String, String, String, String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var baseURL = ""
    @State private var username = "admin"
    @State private var password = ""
    @State private var token = ""

    var body: some View {
        NavigationStack {
            Form {
                Section("服务器地址") {
                    TextField("站点名称（如：群晖 NAS）", text: $name)
                    TextField("http(s)://你的地址:5244", text: $baseURL)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }
                Section("身份认证（填写账号密码或直接粘贴 Token）") {
                    TextField("用户名", text: $username)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    SecureField("密码", text: $password)
                    TextField("或直接填写 OpenList Token（可选）", text: $token)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }
                Section {
                    Text("远程模式直接连接已部署的 OpenList 站点。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("添加远程站点")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("连接") {
                        onAdd(name, baseURL, username, password, token)
                        dismiss()
                    }
                    .disabled(baseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
    }
}

private struct LogViewerSheet: View {
    let onExport: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var lines: [String] = []
    @State private var filterText = ""

    private var filtered: [String] {
        guard !filterText.isEmpty else { return lines }
        return lines.filter { $0.localizedCaseInsensitiveContains(filterText) }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 4) {
                    ForEach(Array(filtered.enumerated()), id: \.offset) { _, line in
                        Text(line)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(line.contains("[ERROR]") ? Color.red : (line.contains("[WARN]") ? Color.orange : Color.primary))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(12)
            }
            .searchable(text: $filterText, prompt: "筛选日志关键词（如 ERROR / OpenListCore）")
            .navigationTitle("运行日志（最近 \(filtered.count) 条）")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button { lines = MobileDiagnostics.shared.recentLines(limit: 400).reversed() } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    Button {
                        dismiss()
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { onExport() }
                    } label: {
                        Image(systemName: "square.and.arrow.up")
                    }
                }
            }
            .onAppear {
                lines = MobileDiagnostics.shared.recentLines(limit: 400).reversed()
            }
        }
    }
}

private struct LocalWebAdminSheet: View {
    let drive: Drive
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            LocalAdminWebView(drive: drive)
                .navigationTitle("本机 OpenList 存储与 Crypt")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("完成") {
                            Server.shared.flush()
                            dismiss()
                        }
                    }
                }
        }
    }
}

private struct LocalAdminWebView: UIViewRepresentable {
    let drive: Drive
    func makeUIView(context: Context) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = .nonPersistent()
        let tokenJSON = String(data: try! JSONSerialization.data(withJSONObject: [drive.token]), encoding: .utf8)!
        let js = "localStorage.setItem('token', (\(tokenJSON))[0]);"
        cfg.userContentController.addUserScript(WKUserScript(source: js, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        let wv = WKWebView(frame: .zero, configuration: cfg)
        wv.load(URLRequest(url: drive.base.appendingPathComponent("@manage/storages")))
        return wv
    }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
}
