import OpenListCore
import SwiftUI

struct MainWindowView: View {
    @Bindable var coordinator: AppCoordinator
    let onOpenSettings: () -> Void
    @ViewState private var showAddSiteSheet = false
    @ViewState private var showStoragePopover = false

    var body: some View {
        ZStack {
            NavigationSplitView {
                sidebar
            } detail: {
                ZStack(alignment: .bottom) {
                    detailContent
                        .frame(maxWidth: .infinity, maxHeight: .infinity)

                    VStack(spacing: 8) {
                        // Floating Apple Liquid Glass Toast Pill (replaces rigid full-width bar)
                        if let err = coordinator.bannerError {
                            floatingToast(
                                message: err,
                                icon: "exclamationmark.triangle.fill",
                                color: .red,
                                onDismiss: { coordinator.bannerError = nil }
                            )
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                        } else if let info = coordinator.bannerInfo {
                            floatingToast(
                                message: info,
                                icon: "checkmark.circle.fill",
                                color: .accentColor,
                                onDismiss: { coordinator.bannerInfo = nil }
                            )
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                        }

                        if coordinator.selectedSection != .music {
                            LiquidGlassAudioMiniPlayer()
                        }
                    }
                    .padding(.bottom, AudioPlaybackController.shared.hasActiveTrack ? 4 : 18)
                }
                .animation(.spring(response: 0.30, dampingFraction: 0.84), value: coordinator.bannerError)
                .animation(.spring(response: 0.30, dampingFraction: 0.84), value: coordinator.bannerInfo)
                .animation(.spring(response: 0.30, dampingFraction: 0.84), value: AudioPlaybackController.shared.hasActiveTrack)
            }
            .navigationSplitViewStyle(.balanced)

            // True Full-Window Immersive Book Reader (covers sidebar, toolbar & mini-player — ZERO OpenList exit bar!)
            if MacCentersStore.shared.isImmersiveBookOpen {
                MacGlobalImmersiveBookReaderOverlay()
                    .zIndex(999)
                    .transition(.opacity)
            }
        }
        .frame(minWidth: 1040, minHeight: 660)
        .sheet(isPresented: $showAddSiteSheet) {
            SiteEditorSheet(existingSite: nil) { profile, password, token in
                Task { await coordinator.addOrUpdateSite(profile, password: password, token: token) }
            }
        }
        .sheet(isPresented: $coordinator.showOnboarding) {
            OnboardingWizardView(coordinator: coordinator)
        }
    }

    private func floatingToast(message: String, icon: String, color: Color, onDismiss: @escaping () -> Void) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon)
                .font(.callout.weight(.semibold))
                .foregroundStyle(color)
            Text(message)
                .font(.callout)
                .lineLimit(2)
            Button {
                onDismiss()
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help("关闭提示")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .frame(maxWidth: 620)
        .liquidGlassCapsule(interactive: true, tint: color.opacity(0.14))
        .shadow(color: .black.opacity(0.14), radius: 16, x: 0, y: 8)
    }

    private var sidebar: some View {
        List(selection: Binding(
            get: { coordinator.selectedSection },
            set: { if let val = $0 { coordinator.selectedSection = val } }
        )) {
            Section("云盘空间") {
                Label("全部文件", systemImage: "folder.fill")
                    .tag(SidebarSection.files)
                HStack {
                    Label("时光相册", systemImage: "photo.on.rectangle.angled")
                    Spacer()
                    if !coordinator.photoLibrary.assets.isEmpty {
                        Text("\(coordinator.photoLibrary.assets.count)")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
                .tag(SidebarSection.photos)
                Label("媒体中心", systemImage: "film.stack.fill")
                    .tag(SidebarSection.cinema)
                Label("音乐中心", systemImage: "music.note.list")
                    .tag(SidebarSection.music)
                Label("图书中心", systemImage: "books.vertical.fill")
                    .tag(SidebarSection.books)
                Label("收藏夹", systemImage: "star.fill")
                    .tag(SidebarSection.favorites)
                Label("最近使用", systemImage: "clock.fill")
                    .tag(SidebarSection.recents)
            }

            Section("同步与传输") {
                HStack {
                    Label("传输中心", systemImage: "arrow.up.arrow.down.circle.fill")
                    Spacer()
                    if coordinator.activeTransferCount > 0 {
                        Text("\(coordinator.activeTransferCount)")
                            .font(.caption2.monospacedDigit().weight(.semibold))
                            .foregroundStyle(Color.accentColor)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 1.5)
                            .background(Color.accentColor.opacity(0.16), in: Capsule())
                    }
                }
                .tag(SidebarSection.transfers)

                HStack {
                    Label("本地目录同步", systemImage: "arrow.triangle.2.circlepath")
                    Spacer()
                    if coordinator.unresolvedConflictCount > 0 {
                        Text("\(coordinator.unresolvedConflictCount)")
                            .font(.caption2.monospacedDigit().weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 1.5)
                            .background(Color.orange, in: Capsule())
                    }
                }
                .tag(SidebarSection.syncAndConflicts)
            }

            Section("服务端与管理") {
                Label("设备与 NAS", systemImage: "server.rack")
                    .tag(SidebarSection.devices)
                Label("原生管理后台", systemImage: "slider.horizontal.3")
                    .tag(SidebarSection.nativeAdmin)
                Label("本地 OpenList 服务", systemImage: "desktopcomputer")
                    .tag(SidebarSection.localService)
            }

            Section("已连接服务器") {
                ForEach(coordinator.sites) { site in
                    let isCurrent = coordinator.selectedSiteID == site.id
                    Button {
                        coordinator.selectedSection = .files
                        Task { await coordinator.selectSite(site) }
                    } label: {
                        HStack(spacing: 9) {
                            Circle()
                                .fill(site.authState == .authenticated ? Color.green : (site.authState.blocksSync ? Color.orange : Color.secondary))
                                .frame(width: 8, height: 8)
                                .shadow(color: (site.authState == .authenticated ? Color.green : Color.clear).opacity(0.5), radius: 3)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(site.name)
                                    .font(.callout.weight(isCurrent ? .semibold : .regular))
                                    .lineLimit(1)
                                Text(site.kind.displayName)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer()
                            if isCurrent {
                                Image(systemName: "checkmark")
                                    .font(.caption2.weight(.bold))
                                    .foregroundStyle(Color.accentColor)
                            }
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(
                            isCurrent ? Color.accentColor.opacity(0.12) : Color.clear,
                            in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                        )
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }

                Button {
                    showAddSiteSheet = true
                } label: {
                    Label("添加服务器 / WebDAV", systemImage: "plus.circle.fill")
                        .font(.callout)
                        .foregroundStyle(Color.accentColor)
                }
                .buttonStyle(.plain)
                .padding(.top, 2)
            }

            if let site = coordinator.selectedSite, let mounts = coordinator.storagesBySite[site.id], !mounts.isEmpty {
                Section("当前站点存储") {
                    ForEach(mounts) { mount in
                        Button {
                            coordinator.selectedSection = .files
                            Task { await coordinator.loadDirectory(path: mount.mountPath, recordHistory: true, refresh: false) }
                        } label: {
                            HStack(spacing: 7) {
                                Image(systemName: site.isPathProtectedReadOnly(mount.mountPath) ? "lock.fill" : "externaldrive.fill")
                                    .font(.caption)
                                    .foregroundStyle(mount.isHealthy ? Color.accentColor : Color.orange)
                                Text(mount.mountPath)
                                    .lineLimit(1)
                                Spacer()
                                Text(mount.driver)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            .padding(.vertical, 2)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .listStyle(.sidebar)
        .safeAreaInset(edge: .bottom) {
            VStack(spacing: 8) {
                // Always-visible Local Index & Transparent 4-Part Storage Footprint Card
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Image(systemName: coordinator.isBuildingLocalIndex ? "bolt.horizontal.circle.fill" : "internaldrive.fill")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Color.accentColor)
                        Text("本地索引与存储")
                            .font(.caption.weight(.semibold))
                        Spacer()
                        Button {
                            showStoragePopover.toggle()
                            Task { await coordinator.refreshStorageBreakdown() }
                        } label: {
                            Text(Formatters.byteCount(coordinator.storageBreakdown.totalBytes))
                                .font(.caption2.monospacedDigit().weight(.semibold))
                                .foregroundStyle(Color.accentColor)
                        }
                        .buttonStyle(.plain)
                        .help("点击查看 4 项本地存储明细并按项清理")
                    }

                    if coordinator.isBuildingLocalIndex {
                        Text(coordinator.localIndexProgressText.isEmpty ? "正在后台建立全站 SQLite 索引…" : coordinator.localIndexProgressText)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        ProgressView()
                            .progressViewStyle(.linear)
                            .controlSize(.small)
                    } else if MediaSidecarGeneratorService.shared.isBusy {
                        Text(MediaSidecarGeneratorService.shared.liveActivityLine)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        ProgressView()
                            .progressViewStyle(.linear)
                            .controlSize(.small)
                    } else {
                        Text("已索引 \(coordinator.localIndexDirectoryCount) 目录 · \(coordinator.localIndexItemCount) 项")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }

                    HStack(spacing: 6) {
                        Button {
                            if coordinator.isBuildingLocalIndex {
                                coordinator.stopLocalDirectoryIndexing()
                            } else {
                                coordinator.startLocalDirectoryIndexing(fromPath: "/")
                            }
                        } label: {
                            Label(
                                coordinator.isBuildingLocalIndex ? "停止" : "全站索引",
                                systemImage: coordinator.isBuildingLocalIndex ? "stop.fill" : "bolt.fill"
                            )
                            .font(.caption2.weight(.medium))
                            .frame(maxWidth: .infinity)
                        }
                        .controlSize(.small)
                        .buttonStyle(.bordered)
                        .disabled(coordinator.selectedSite?.isWebDAV == true)

                        Button {
                            let svc = MediaSidecarGeneratorService.shared
                            if svc.isBatchRunning {
                                svc.stopBatch()
                            } else if let site = coordinator.selectedSite, !site.isWebDAV,
                                      let client = coordinator.client(for: site.id),
                                      let db = coordinator.database {
                                svc.startFullDriveBackfill(site: site, client: client, database: db, rootPath: "/")
                            }
                        } label: {
                            Label(
                                MediaSidecarGeneratorService.shared.isBatchRunning ? "停止" : "视频补全",
                                systemImage: MediaSidecarGeneratorService.shared.isBatchRunning ? "stop.fill" : "wand.and.stars"
                            )
                            .font(.caption2.weight(.medium))
                            .frame(maxWidth: .infinity)
                        }
                        .controlSize(.small)
                        .buttonStyle(.bordered)
                        .disabled(coordinator.selectedSite?.isWebDAV == true)
                        .help("复用本地索引 SQLite 数据库全盘扫描视频，自动用 FFmpeg 生成并回传缺失的 .nfo 与 -poster.jpg")
                    }
                }
                .padding(10)
                .adaptiveGlassSurface(cornerRadius: 12)
                .popover(isPresented: $showStoragePopover, arrowEdge: .trailing) {
                    storageBreakdownPopover
                }

                let cap = coordinator.aggregatedCloudCapacity
                if cap.total > 0 {
                    VStack(alignment: .leading, spacing: 5) {
                        HStack {
                            Text("云端空间 (\(cap.reportedCount) 盘)")
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(.secondary)
                            Spacer()
                            Text("\(Formatters.byteCount(cap.used)) / \(Formatters.byteCount(cap.total))")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        ProgressView(value: min(1.0, Double(cap.used) / Double(max(1, cap.total))))
                            .progressViewStyle(.linear)
                            .tint(.accentColor)
                    }
                    .padding(10)
                    .adaptiveGlassSurface(cornerRadius: 12)
                }

                HStack(spacing: 8) {
                    Image(systemName: coordinator.syncStatus.symbolName)
                        .foregroundStyle(coordinator.syncStatus.statusColor)
                    Text(coordinator.syncStatus.displayName)
                        .font(.caption.weight(.medium))
                        .lineLimit(1)
                    Spacer()

                    if coordinator.syncStatus == .pausedAuthExpired {
                        Button {
                            Task { await coordinator.reconnectAllSitesAndResumeSync() }
                        } label: {
                            Image(systemName: "arrow.clockwise")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.orange)
                        }
                        .buttonStyle(.borderless)
                        .help("重新连接站点并恢复同步")
                    }

                    Button {
                        coordinator.openPrimaryDriveInFinder()
                    } label: {
                        Image(systemName: "folder")
                    }
                    .buttonStyle(.borderless)
                    .help("在访达中打开已挂载卷或同步目录")

                    Button {
                        onOpenSettings()
                    } label: {
                        Image(systemName: "gearshape")
                    }
                    .buttonStyle(.borderless)
                    .help("设置 (⌘,)")
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .liquidGlassCapsule()
            }
            .padding(.horizontal, 10)
            .padding(.bottom, 10)
        }
    }

    private var storageBreakdownPopover: some View {
        let b = coordinator.storageBreakdown
        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("本地存储与索引明细")
                    .font(.headline)
                Spacer()
                Text("合计 \(Formatters.byteCount(b.totalBytes))")
                    .font(.caption.monospacedDigit().weight(.semibold))
                    .foregroundStyle(Color.accentColor)
            }

            storageRow(
                title: "SQLite 目录与相册索引库",
                subtitle: "已索引 \(coordinator.localIndexDirectoryCount) 目录 · \(coordinator.localIndexItemCount) 项（加速访达与搜索）",
                bytes: b.indexDatabaseBytes,
                buttonTitle: "清空索引"
            ) {
                Task { await coordinator.clearLocalDirectoryIndex() }
            }

            storageRow(
                title: "rclone 挂载 VFS 磁盘缓存",
                subtitle: "仅缓存已访问分片（已限制上限并防缩略图跑满带宽）",
                bytes: b.rcloneVfsCacheBytes,
                buttonTitle: "清理 VFS"
            ) {
                Task { await coordinator.clearRcloneVfsCache() }
            }

            storageRow(
                title: "相册与视频缩略图缓存",
                subtitle: "轻量缩略图、视频封面与海报本地缓存（毫秒开图）",
                bytes: b.mediaAndPhotoThumbBytes,
                buttonTitle: "清理缩略图"
            ) {
                Task { await coordinator.clearMediaAndPhotoThumbCache() }
            }

            storageRow(
                title: "离线文件与同步缓存",
                subtitle: "清理时自动跳过未上传与离线固定文件",
                bytes: b.syncFileCacheBytes,
                buttonTitle: "安全清理"
            ) {
                Task { await coordinator.clearSafeCacheForAllSites() }
            }

            HStack {
                Button("刷新统计") {
                    Task { await coordinator.refreshStorageBreakdown() }
                }
                .controlSize(.small)
                Spacer()
                Button("在访达中打开数据目录") {
                    NSWorkspace.shared.open(coordinator.container.rootURL)
                }
                .controlSize(.small)
            }
        }
        .padding(16)
        .frame(width: 380)
    }

    private func storageRow(
        title: String,
        subtitle: String,
        bytes: Int64,
        buttonTitle: String,
        action: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(title).font(.callout.weight(.medium))
                    Text(Formatters.byteCount(bytes))
                        .font(.caption.monospacedDigit().weight(.semibold))
                        .foregroundStyle(.secondary)
                }
                Text(subtitle)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            Spacer()
            Button(buttonTitle, action: action)
                .controlSize(.small)
        }
        .padding(8)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    @ViewBuilder
    private var detailContent: some View {
        switch coordinator.selectedSection {
        case .photos:
            PhotosView(coordinator: coordinator)
        case .cinema:
            MacCinemaCenterView(coordinator: coordinator)
        case .music:
            MacMusicCenterView(coordinator: coordinator)
        case .books:
            MacBooksCenterView(coordinator: coordinator)
        case .files:
            FileBrowserView(coordinator: coordinator)
        case .favorites:
            FavoritesAndRecentsView(coordinator: coordinator, mode: .favorites)
        case .recents:
            FavoritesAndRecentsView(coordinator: coordinator, mode: .recents)
        case .transfers:
            TransferCenterView(coordinator: coordinator)
        case .syncAndConflicts:
            SyncManagerView(coordinator: coordinator)
        case .devices:
            DevicesAndNasView(coordinator: coordinator)
        case .nativeAdmin:
            NativeAdminView(coordinator: coordinator)
        case .localService:
            ServiceAndLogsView(coordinator: coordinator)
        }
    }
}
