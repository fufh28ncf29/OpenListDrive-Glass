import AppKit
import OpenListCore
import OpenListSDK
import SwiftUI
import UniformTypeIdentifiers

enum BrowserViewMode: String, CaseIterable {
    case grid
    case list
}

enum FileSortOrder: String, CaseIterable, Identifiable {
    case name = "名称"
    case size = "大小"
    case modified = "修改时间"
    case kind = "类型"
    var id: String { rawValue }
}

struct MacFolderTransferRequest: Identifiable {
    let id = UUID()
    let move: Bool
    let items: [RemoteFileItem]
}

struct FileBrowserView: View {
    @Bindable var coordinator: AppCoordinator
    private var sidecarService: MediaSidecarGeneratorService { MediaSidecarGeneratorService.shared }
    @ViewState private var viewMode: BrowserViewMode = .grid
    @ViewState private var sortOrder: FileSortOrder = .name
    @ViewState private var sortDescending: Bool = false
    @ViewState private var showInspector: Bool = true
    @ViewState private var revealHiddenSidecars: Bool = false
    @ViewState private var showNewFolderAlert = false
    @ViewState private var newFolderName = ""
    @ViewState private var renameTarget: RemoteFileItem?
    @ViewState private var renameText = ""
    @ViewState private var folderTransferRequest: MacFolderTransferRequest?
    @ViewState private var lastSelectionAnchorPath: String?
    @ViewState private var migrateTarget: RemoteFileItem?
    @ViewState private var previewSession: MediaGallerySession?
    @ViewState private var isDropTargeted = false

    private var mediaSidecarAnalysis: MediaSidecarAnalysis {
        MediaSidecarMatcher.analyze(
            coordinator.directoryItems,
            enabled: coordinator.settings.enableSmartMediaSidecars,
            hideMatchedSidecars: !revealHiddenSidecars
        )
    }

    private var sortedItems: [RemoteFileItem] {
        let items = mediaSidecarAnalysis.visibleItems
        return items.sorted { a, b in
            if a.isDir != b.isDir { return a.isDir && !b.isDir }
            let asc: Bool
            switch sortOrder {
            case .name:
                asc = a.name.localizedStandardCompare(b.name) == .orderedAscending
            case .size:
                asc = a.size < b.size
            case .modified:
                asc = (a.modified ?? .distantPast) < (b.modified ?? .distantPast)
            case .kind:
                asc = MediaKind.classify(a).displayName < MediaKind.classify(b).displayName
            }
            return sortDescending ? !asc : asc
        }
    }

    private var pathComponents: [(title: String, fullPath: String)] {
        let norm = OpenListPath.normalize(coordinator.currentPath)
        var crumbs: [(String, String)] = [(coordinator.selectedSite?.name ?? "根目录", "/")]
        if norm != "/" {
            var acc = ""
            for part in norm.split(separator: "/") {
                acc += "/\(part)"
                crumbs.append((String(part), acc))
            }
        }
        return crumbs
    }

    private var selectedItems: [RemoteFileItem] {
        sortedItems.filter { coordinator.selectedItemPaths.contains($0.path) }
    }

    var body: some View {
        HSplitView {
            ZStack(alignment: .bottom) {
                VStack(spacing: 0) {
                    floatingPathBar
                        .padding(.horizontal, 16)
                        .padding(.top, 12)
                        .padding(.bottom, sidecarService.isBusy || !sidecarService.lastSummary.isEmpty ? 6 : 8)

                    if sidecarService.isBusy || !sidecarService.lastSummary.isEmpty {
                        sidecarActivityStrip
                            .padding(.horizontal, 16)
                            .padding(.bottom, 8)
                    }

                    ZStack {
                        if coordinator.isLoadingDirectory && sortedItems.isEmpty {
                            VStack(spacing: 12) {
                                ProgressView()
                                    .controlSize(.large)
                                Text(coordinator.directoryLoadProgressText ?? "正在读取云端目录…")
                                    .font(.callout)
                                    .foregroundStyle(.secondary)
                            }
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                        } else if sortedItems.isEmpty {
                            emptyFolderCanvas
                        } else {
                            if viewMode == .grid {
                                gridContent
                            } else {
                                listContent
                            }
                        }

                        if isDropTargeted {
                            RoundedRectangle(cornerRadius: 20, style: .continuous)
                                .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 2.5, dash: [8, 6]))
                                .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                                .overlay {
                                    VStack(spacing: 10) {
                                        Image(systemName: "arrow.up.doc.on.clipboard")
                                            .font(.system(size: 38, weight: .medium))
                                            .foregroundStyle(Color.accentColor)
                                        Text("松开以递归上传到 \(coordinator.currentPath)")
                                            .font(.title3.weight(.semibold))
                                            .foregroundStyle(Color.accentColor)
                                    }
                                    .padding(24)
                                    .adaptiveGlassSurface(cornerRadius: 18)
                                }
                                .padding(16)
                                .transition(.opacity.combined(with: .scale(scale: 0.98)))
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
                        handleDrop(providers: providers)
                    }
                    .onKeyPress(.space) {
                        if let item = coordinator.inspectedItem ?? selectedItems.first, !item.isDir {
                            Task { await coordinator.quickLookItem(item) }
                            return .handled
                        }
                        return .ignored
                    }
                    .onKeyPress(.escape) {
                        if !coordinator.selectedItemPaths.isEmpty {
                            coordinator.selectedItemPaths.removeAll()
                            return .handled
                        }
                        return .ignored
                    }
                }

                // Floating Apple Liquid Glass Batch Action Dock (visible whenever 1+ items selected!)
                if !selectedItems.isEmpty {
                    floatingMultiSelectDock
                        .padding(.bottom, 18)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .animation(.spring(response: 0.28, dampingFraction: 0.84), value: selectedItems.count)
            .animation(.easeInOut(duration: 0.18), value: isDropTargeted)
            .frame(minWidth: 560)

            if showInspector {
                FileInspectorPane(
                    coordinator: coordinator,
                    mediaSidecarAnalysis: mediaSidecarAnalysis
                ) { item in
                    openMediaGallery(startingAt: item)
                }
                .frame(minWidth: 256, idealWidth: 286, maxWidth: 340)
            }
        }
        .toolbar {
            ToolbarItemGroup(placement: .navigation) {
                Button {
                    Task { await coordinator.goBack() }
                } label: {
                    Image(systemName: "chevron.left")
                }
                .disabled(coordinator.backStack.isEmpty)
                .keyboardShortcut("[", modifiers: .command)
                .help("后退 (⌘[)")

                Button {
                    Task { await coordinator.goForward() }
                } label: {
                    Image(systemName: "chevron.right")
                }
                .disabled(coordinator.forwardStack.isEmpty)
                .keyboardShortcut("]", modifiers: .command)
                .help("前进 (⌘])")

                Button {
                    let parent = OpenListPath.parent(of: coordinator.currentPath)
                    Task { await coordinator.loadDirectory(path: parent, recordHistory: true, refresh: false) }
                } label: {
                    Image(systemName: "arrow.up")
                }
                .disabled(coordinator.currentPath == "/")
                .help("上一级目录")
            }

            ToolbarItemGroup(placement: .primaryAction) {
                Picker("视图", selection: $viewMode) {
                    Image(systemName: "square.grid.2x2").tag(BrowserViewMode.grid)
                    Image(systemName: "list.bullet").tag(BrowserViewMode.list)
                }
                .pickerStyle(.segmented)
                .frame(width: 78)

                Button {
                    showNewFolderAlert = true
                } label: {
                    Label("新建目录", systemImage: "folder.badge.plus")
                }
                .disabled(!coordinator.canModifyCurrentDirectory)

                Menu {
                    Button("上传文件…") { pickAndUpload(directories: false) }
                    Button("上传整个文件夹（递归）…") { pickAndUpload(directories: true) }
                } label: {
                    Label("上传", systemImage: "square.and.arrow.up")
                }
                .disabled(!coordinator.canModifyCurrentDirectory)

                Button {
                    Task { await coordinator.loadDirectory(path: coordinator.currentPath, recordHistory: false, refresh: true) }
                } label: {
                    Label("刷新", systemImage: "arrow.clockwise")
                }

                if coordinator.settings.enableLocalDirectoryIndex, coordinator.selectedSite?.isWebDAV != true {
                    Button {
                        if coordinator.isBuildingLocalIndex {
                            coordinator.stopLocalDirectoryIndexing()
                        } else {
                            coordinator.startLocalDirectoryIndexing(fromPath: coordinator.currentPath)
                        }
                    } label: {
                        Label(
                            coordinator.isBuildingLocalIndex ? "停止索引" : "本地索引",
                            systemImage: coordinator.isBuildingLocalIndex ? "stop.circle.fill" : "bolt.horizontal.circle"
                        )
                    }
                    .help(coordinator.isBuildingLocalIndex
                        ? "停止后台建立本地目录索引"
                        : "在后台为当前目录树建立 SQLite 本地索引，大幅加速子文件夹切换与离线搜索")

                    Button {
                        if sidecarService.isBatchRunning {
                            sidecarService.stopBatch()
                        } else {
                            startVideoSidecarBackfill(rootPath: coordinator.currentPath)
                        }
                    } label: {
                        Label(
                            sidecarService.isBatchRunning ? "停止补全" : "补全 NFO/海报",
                            systemImage: sidecarService.isBatchRunning ? "stop.circle.fill" : "wand.and.stars"
                        )
                    }
                    .help("基于本地索引数据库扫描当前目录树中缺失 NFO 与海报的视频，使用 FFmpeg 自动抽帧、生成 NFO 与 -poster.jpg 并回传云盘")
                }

                if let site = coordinator.selectedSite {
                    Button {
                        Task { await coordinator.mountSiteInFinderWebDAV(site) }
                    } label: {
                        Label("挂载到访达", systemImage: "externaldrive.badge.plus")
                    }
                    .help("通过原生 WebDAV 挂载到 macOS 访达")
                }

                Button {
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) {
                        showInspector.toggle()
                    }
                } label: {
                    Label("检查器", systemImage: "sidebar.right")
                }
            }
        }
        .searchable(text: $coordinator.searchQuery, prompt: coordinator.searchScopeGlobal ? "搜索全站文件" : "搜索当前目录及子目录")
        .onSubmit(of: .search) {
            Task { await coordinator.performSearch() }
        }
        .onChange(of: coordinator.searchQuery) { _, newValue in
            if newValue.isEmpty {
                Task { await coordinator.loadDirectory(path: coordinator.currentPath, recordHistory: false, refresh: false) }
            }
        }
        .alert("新建目录", isPresented: $showNewFolderAlert) {
            TextField("目录名称", text: $newFolderName)
            Button("取消", role: .cancel) { newFolderName = "" }
            Button("创建") {
                let name = newFolderName.trimmingCharacters(in: .whitespacesAndNewlines)
                newFolderName = ""
                guard !name.isEmpty else { return }
                Task { await coordinator.createFolder(named: name) }
            }
        }
        .alert("重命名", isPresented: Binding(
            get: { renameTarget != nil },
            set: { if !$0 { renameTarget = nil } }
        )) {
            TextField("新名称", text: $renameText)
            Button("取消", role: .cancel) { renameTarget = nil }
            Button("确定") {
                if let target = renameTarget {
                    let next = renameText.trimmingCharacters(in: .whitespacesAndNewlines)
                    renameTarget = nil
                    if !next.isEmpty {
                        Task { await coordinator.renameItem(target, to: next) }
                    }
                }
            }
        }
        .sheet(item: $folderTransferRequest) { req in
            MacCloudFolderPickerSheet(
                coordinator: coordinator,
                initialPath: coordinator.currentPath,
                title: req.move ? "移动已选的 \(req.items.count) 项到目录…" : "复制已选的 \(req.items.count) 项到目录…",
                confirmLabel: req.move ? "移动到此目录" : "复制到此目录",
                blockedSourceDirs: req.move ? req.items.filter(\.isDir).map(\.path) : []
            ) { dstDir in
                let items = req.items
                let isMove = req.move
                Task {
                    if isMove {
                        await coordinator.moveItems(items, toDestinationDir: dstDir)
                    } else {
                        await coordinator.copyItems(items, toDestinationDir: dstDir)
                    }
                }
            }
        }
        .sheet(item: $migrateTarget) { item in
            CrossDriveMigrateSheet(coordinator: coordinator, item: item)
        }
    }

    // MARK: - Floating Liquid Glass Path & Filter Bar

    private var floatingPathBar: some View {
        HStack(spacing: 10) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    ForEach(Array(pathComponents.enumerated()), id: \.offset) { idx, crumb in
                        if idx > 0 {
                            Image(systemName: "chevron.right")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(.tertiary)
                        }
                        Button {
                            Task { await coordinator.loadDirectory(path: crumb.fullPath, recordHistory: true, refresh: false) }
                        } label: {
                            HStack(spacing: 5) {
                                if idx == 0 {
                                    Image(systemName: coordinator.selectedSite?.isLocal == true ? "macmini.fill" : "icloud.fill")
                                        .font(.caption)
                                        .foregroundStyle(Color.accentColor)
                                }
                                Text(crumb.title)
                                    .font(.callout.weight(idx == pathComponents.count - 1 ? .semibold : .regular))
                                    .foregroundStyle(idx == pathComponents.count - 1 ? .primary : .secondary)
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(
                                idx == pathComponents.count - 1 ? Color.primary.opacity(0.07) : Color.clear,
                                in: Capsule()
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            Spacer(minLength: 8)

            if !coordinator.searchQuery.isEmpty {
                Toggle("全盘搜索", isOn: $coordinator.searchScopeGlobal)
                    .toggleStyle(.checkbox)
                    .font(.caption)
                    .onChange(of: coordinator.searchScopeGlobal) { _, _ in
                        Task { await coordinator.performSearch() }
                    }
            }

            if let progress = coordinator.directoryLoadProgressText, !sortedItems.isEmpty {
                HStack(spacing: 5) {
                    ProgressView().controlSize(.mini)
                    Text(progress)
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 3.5)
                .background(Color.accentColor.opacity(0.10), in: Capsule())
            } else if coordinator.isRefreshingDirectoryInBackground {
                ProgressView()
                    .controlSize(.mini)
                    .help("正在后台刷新目录最新变更")
            }

            if coordinator.isBuildingLocalIndex {
                HStack(spacing: 5) {
                    ProgressView().controlSize(.mini)
                    Text(coordinator.localIndexProgressText)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 3.5)
                .background(Color.accentColor.opacity(0.10), in: Capsule())
            } else if coordinator.settings.enableLocalDirectoryIndex && coordinator.localIndexDirectoryCount > 0 {
                Text("本地索引 \(coordinator.localIndexItemCount) 项")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3.5)
                    .background(Color.primary.opacity(0.05), in: Capsule())
                    .help("已本地缓存 \(coordinator.localIndexDirectoryCount) 个目录，切换瞬间响应")
            }

            if mediaSidecarAnalysis.hiddenCount > 0 {
                Button {
                    withAnimation(.easeInOut(duration: 0.16)) {
                        revealHiddenSidecars.toggle()
                    }
                } label: {
                    StatusBadge(
                        revealHiddenSidecars
                            ? "显示中 (\(mediaSidecarAnalysis.hiddenCount) 附属图/NFO)"
                            : "已隐藏 \(mediaSidecarAnalysis.hiddenCount) 附属图/NFO",
                        color: .purple,
                        systemImage: revealHiddenSidecars ? "eye.fill" : "sparkles"
                    )
                }
                .buttonStyle(.plain)
                .help("视频已自动使用同名海报或 -thumb 缩略图；点击可临时显示或隐藏配对的 NFO、海报与缩略图文件")
            }

            Text("\(sortedItems.count) 项")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)

            Menu {
                ForEach(FileSortOrder.allCases) { order in
                    Button {
                        if sortOrder == order { sortDescending.toggle() }
                        else { sortOrder = order; sortDescending = false }
                    } label: {
                        if sortOrder == order {
                            Label(order.rawValue, systemImage: sortDescending ? "arrow.down" : "arrow.up")
                        } else {
                            Text(order.rawValue)
                        }
                    }
                }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: sortDescending ? "arrow.down" : "arrow.up")
                        .font(.caption2.weight(.semibold))
                    Text(sortOrder.rawValue)
                        .font(.caption.weight(.medium))
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(Color.primary.opacity(0.06), in: Capsule())
            }
            .menuStyle(.borderlessButton)
            .fixedSize()

            if coordinator.currentPathIsReadOnlyProtected {
                StatusBadge("只读保护", color: .orange, systemImage: "lock.fill")
            } else if !coordinator.currentProvider.isEmpty {
                StatusBadge(
                    coordinator.currentProvider,
                    color: coordinator.canModifyCurrentDirectory ? .accentColor : .secondary,
                    systemImage: coordinator.canModifyCurrentDirectory ? "checkmark.seal.fill" : "lock.fill"
                )
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .adaptiveGlassSurface(cornerRadius: 14)
    }

    private var sidecarActivityStrip: some View {
        HStack(spacing: 10) {
            if sidecarService.isBusy {
                ProgressView()
                    .controlSize(.small)
            } else {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                    .font(.callout)
            }

            Text(sidecarService.liveActivityLine)
                .font(.caption.weight(.medium))
                .lineLimit(1)
                .truncationMode(.middle)

            if sidecarService.uploadedPosterCount > 0 || sidecarService.uploadedNfoCount > 0 {
                Text("已回传 海报 \(sidecarService.uploadedPosterCount) · NFO \(sidecarService.uploadedNfoCount)")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 8)

            Toggle("自动生成并回传", isOn: Binding(
                get: { sidecarService.autoWritebackEnabled },
                set: { sidecarService.autoWritebackEnabled = $0 }
            ))
            .toggleStyle(.checkbox)
            .font(.caption2)

            if sidecarService.isBatchRunning {
                Button("停止") {
                    sidecarService.stopBatch()
                }
                .controlSize(.mini)
                .buttonStyle(.bordered)
            } else if !sidecarService.isBusy {
                Button {
                    sidecarService.lastSummary = ""
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Color.accentColor.opacity(sidecarService.isBusy ? 0.10 : 0.06), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private func startVideoSidecarBackfill(rootPath: String) {
        guard let site = coordinator.selectedSite, !site.isWebDAV,
              let client = coordinator.client(for: site.id),
              let database = coordinator.database else {
            coordinator.bannerError = "请先连接一个 OpenList 站点再执行视频 NFO/海报扫描"
            return
        }
        sidecarService.startFullDriveBackfill(
            site: site,
            client: client,
            database: database,
            rootPath: rootPath
        ) { [weak coordinator] updatedDir in
            guard let coordinator else { return }
            if OpenListPath.normalize(coordinator.currentPath) == OpenListPath.normalize(updatedDir) {
                Task { await coordinator.loadDirectory(path: coordinator.currentPath, recordHistory: false, refresh: true) }
            }
        }
    }

    // MARK: - Empty Folder Canvas (Lush Native macOS 3D Folder)

    private var emptyFolderCanvas: some View {
        VStack(spacing: 16) {
            ZStack {
                Circle()
                    .fill(
                        RadialGradient(
                            colors: [Color.accentColor.opacity(0.18), Color.clear],
                            center: .center,
                            startRadius: 12,
                            endRadius: 72
                        )
                    )
                    .frame(width: 140, height: 140)

                Image(nsImage: NativeFinderIconProvider.folderIcon())
                    .resizable()
                    .interpolation(.high)
                    .scaledToFit()
                    .frame(width: 88, height: 88)
                    .shadow(color: .black.opacity(0.14), radius: 12, x: 0, y: 6)
            }

            VStack(spacing: 5) {
                Text("此目录为空")
                    .font(.title3.weight(.semibold))
                Text("拖放本地文件或文件夹到此区域上传，或挂载到 macOS 访达直接访问。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 400)
            }

            AdaptiveGlassCluster(spacing: 10) {
                HStack(spacing: 10) {
                    if coordinator.canModifyCurrentDirectory {
                        Button {
                            pickAndUpload(directories: false)
                        } label: {
                            Label("上传文件", systemImage: "square.and.arrow.up")
                        }
                        .buttonStyle(.borderedProminent)

                        Button {
                            showNewFolderAlert = true
                        } label: {
                            Label("新建目录", systemImage: "folder.badge.plus")
                        }
                        .buttonStyle(.bordered)
                    }

                    if let site = coordinator.selectedSite {
                        Button {
                            Task { await coordinator.mountSiteInFinderWebDAV(site) }
                        } label: {
                            Label("挂载到访达", systemImage: "externaldrive.badge.plus")
                        }
                        .buttonStyle(.bordered)
                    }
                }
            }
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Floating Multi-Select Glass Dock

    private var floatingMultiSelectDock: some View {
        AdaptiveGlassCluster(spacing: 10) {
            HStack(spacing: 10) {
                Text("已选 \(selectedItems.count) 项")
                    .font(.callout.weight(.semibold))
                    .padding(.horizontal, 6)

                Divider().frame(height: 16)

                Button {
                    if coordinator.selectedItemPaths.count == sortedItems.count {
                        coordinator.selectedItemPaths.removeAll()
                    } else {
                        coordinator.selectedItemPaths = Set(sortedItems.map(\.path))
                    }
                } label: {
                    Label(coordinator.selectedItemPaths.count == sortedItems.count ? "全不选" : "全选", systemImage: "checkmark.circle")
                }
                .buttonStyle(.borderless)
                .keyboardShortcut("a", modifiers: .command)

                Button {
                    Task { await coordinator.downloadItemsBatch(selectedItems) }
                } label: {
                    Label("下载", systemImage: "arrow.down.circle")
                }
                .buttonStyle(.borderless)

                if coordinator.canModifyCurrentDirectory {
                    Button {
                        folderTransferRequest = MacFolderTransferRequest(move: true, items: selectedItems)
                    } label: {
                        Label("移动到…", systemImage: "folder")
                    }
                    .buttonStyle(.borderless)

                    Button {
                        folderTransferRequest = MacFolderTransferRequest(move: false, items: selectedItems)
                    } label: {
                        Label("复制到…", systemImage: "doc.on.doc")
                    }
                    .buttonStyle(.borderless)

                    Button(role: .destructive) {
                        Task { await coordinator.deleteItems(selectedItems) }
                    } label: {
                        Label("删除", systemImage: "trash")
                    }
                    .buttonStyle(.borderless)
                }

                Divider().frame(height: 16)

                Button {
                    coordinator.selectedItemPaths.removeAll()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("取消选择 (Esc)")
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .liquidGlassCapsule(interactive: true)
            .shadow(color: .black.opacity(0.14), radius: 16, x: 0, y: 8)
        }
    }

    // MARK: - Grid & List Content

    private var currentDirScrollKey: String {
        "\(coordinator.selectedSite?.id.uuidString ?? "none")|\(OpenListPath.normalize(coordinator.currentPath))|\(viewMode.rawValue)"
    }

    private var gridContent: some View {
        let activeClient = coordinator.selectedSite.flatMap { coordinator.client(for: $0.id) }
        let siteID = coordinator.selectedSite?.id
        let analysis = mediaSidecarAnalysis
        let allowVideoFrames = coordinator.settings.enableVideoFrameThumbnails
        let canWriteDir = coordinator.canModifyCurrentDirectory
        let dirKey = currentDirScrollKey
        let normalizedDir = OpenListPath.normalize(coordinator.currentPath)
        let nfoStems = Set(coordinator.directoryItems.compactMap { entry -> String? in
            guard !entry.isDir else { return nil }
            let ext = (entry.name as NSString).pathExtension.lowercased()
            return ext == "nfo" ? (entry.name as NSString).deletingPathExtension.lowercased() : nil
        })
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVGrid(
                    columns: [GridItem(.adaptive(minimum: 206, maximum: 268), spacing: 16)],
                    spacing: 20
                ) {
                    ForEach(sortedItems) { item in
                        let stem = (item.name as NSString).deletingPathExtension.lowercased()
                        FileGridItemCard(
                            item: item,
                            overridePoster: analysis.poster(forVideoPath: item.path),
                            hasSiblingNfo: analysis.nfo(forVideoPath: item.path) != nil || nfoStems.contains(stem),
                            canWriteDirectory: canWriteDir,
                            isSelected: coordinator.selectedItemPaths.contains(item.path),
                            isFavorite: coordinator.favorites.contains(item.path),
                            client: activeClient,
                            database: coordinator.database,
                            siteID: siteID,
                            allowVideoFrameFallback: allowVideoFrames,
                            onSelect: {
                                let flags = NSEvent.modifierFlags
                                if flags.contains(.shift),
                                   let anchor = lastSelectionAnchorPath,
                                   let startIdx = sortedItems.firstIndex(where: { $0.path == anchor }),
                                   let endIdx = sortedItems.firstIndex(where: { $0.path == item.path }) {
                                    let lo = min(startIdx, endIdx)
                                    let hi = max(startIdx, endIdx)
                                    let rangePaths = Set(sortedItems[lo...hi].map(\.path))
                                    if flags.contains(.command) {
                                        coordinator.selectedItemPaths.formUnion(rangePaths)
                                    } else {
                                        coordinator.selectedItemPaths = rangePaths
                                    }
                                } else if flags.contains(.command) {
                                    if coordinator.selectedItemPaths.contains(item.path) {
                                        coordinator.selectedItemPaths.remove(item.path)
                                    } else {
                                        coordinator.selectedItemPaths.insert(item.path)
                                    }
                                    lastSelectionAnchorPath = item.path
                                } else {
                                    coordinator.selectedItemPaths = [item.path]
                                    lastSelectionAnchorPath = item.path
                                }
                                coordinator.inspectedItem = item
                            },
                            onOpen: { openItem(item) }
                        )
                        .id(item.path)
                        .contextMenu { itemContextMenu(item) }
                    }
                }
                .padding(.horizontal, 18)
                .padding(.top, 8)
                .padding(.bottom, selectedItems.count > 1 ? 82 : 24)
                .background(
                    DirectoryScrollPositionBridge(
                        dirKey: dirKey,
                        itemCount: sortedItems.count,
                        savedOffsetY: coordinator.directoryScrollOffsetsY[dirKey],
                        onOffsetChange: { key, y in
                            coordinator.directoryScrollOffsetsY[key] = y
                        }
                    )
                )
            }
            .onChange(of: sortedItems.count) { _, count in
                guard count > 0, coordinator.directoryScrollOffsetsY[dirKey] == nil,
                      let child = coordinator.directoryLastOpenedChild[normalizedDir],
                      sortedItems.contains(where: { $0.path == child }) else { return }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                    proxy.scrollTo(child, anchor: .center)
                }
            }
            .onAppear {
                guard !sortedItems.isEmpty, coordinator.directoryScrollOffsetsY[dirKey] == nil,
                      let child = coordinator.directoryLastOpenedChild[normalizedDir],
                      sortedItems.contains(where: { $0.path == child }) else { return }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                    proxy.scrollTo(child, anchor: .center)
                }
            }
        }
    }

    private var listContent: some View {
        let activeClient = coordinator.selectedSite.flatMap { coordinator.client(for: $0.id) }
        let siteID = coordinator.selectedSite?.id
        let analysis = mediaSidecarAnalysis
        let allowVideoFrames = coordinator.settings.enableVideoFrameThumbnails
        let dirKey = currentDirScrollKey
        return Table(sortedItems, selection: $coordinator.selectedItemPaths) {
            TableColumn("名称") { item in
                HStack(spacing: 12) {
                    MediaThumbnailView(
                        item: item,
                        overridePoster: analysis.poster(forVideoPath: item.path),
                        client: activeClient,
                        database: coordinator.database,
                        siteID: siteID,
                        allowVideoFrameFallback: allowVideoFrames,
                        large: false
                    )
                    Text(item.name)
                        .font(.body)
                        .lineLimit(1)
                    if coordinator.favorites.contains(item.path) {
                        Image(systemName: "star.fill")
                            .font(.caption2)
                            .foregroundStyle(.yellow)
                    }
                }
                .padding(.vertical, 3)
                .contentShape(Rectangle())
                .onTapGesture(count: 2) { openItem(item) }
                .contextMenu { itemContextMenu(item) }
            }
            .width(min: 250, ideal: 360)

            TableColumn("类型") { item in
                Text(MediaKind.classify(item).displayName)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .width(78)

            TableColumn("大小") { item in
                Text(item.isDir ? "—" : Formatters.byteCount(item.size))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            .width(92)

            TableColumn("修改时间") { item in
                Text(Formatters.dateTime(item.modified))
                    .foregroundStyle(.secondary)
            }
            .width(148)
        }
        .background(
            DirectoryScrollPositionBridge(
                dirKey: dirKey,
                itemCount: sortedItems.count,
                savedOffsetY: coordinator.directoryScrollOffsetsY[dirKey],
                onOffsetChange: { key, y in
                    coordinator.directoryScrollOffsetsY[key] = y
                }
            )
        )
        .onChange(of: coordinator.selectedItemPaths) { _, paths in
            if let first = paths.first {
                coordinator.inspectedItem = sortedItems.first { $0.path == first }
            }
        }
    }

    @ViewBuilder
    private func itemContextMenu(_ item: RemoteFileItem) -> some View {
        if item.isDir {
            Button("打开目录") { openItem(item) }
            if coordinator.selectedSite?.isWebDAV == false {
                Button("添加到时光相册并扫描") {
                    guard let siteID = coordinator.selectedSiteID else { return }
                    let client = coordinator.activeOpenListClient(for: siteID)
                    coordinator.selectedSection = .photos
                    Task {
                        await coordinator.photoLibrary.addSource(siteID: siteID, remotePath: item.path, title: item.name, client: client)
                    }
                }
                Button("扫描此目录补全视频 NFO 与海报") {
                    startVideoSidecarBackfill(rootPath: item.path)
                }
            }
            Button("递归下载整个文件夹到…") { pickSaveAndDownload(item) }
            Button("递归下载到默认下载目录") { Task { await coordinator.downloadItemToDefaultFolder(item) } }
        } else {
            if MediaKind.classify(item).supportsInlineStreamPreview {
                Button("在线预览 / 播放") { openMediaGallery(startingAt: item) }
            }
            if MediaKind.classify(item) == .video,
               coordinator.canModifyCurrentDirectory,
               let site = coordinator.selectedSite, !site.isWebDAV,
               let client = coordinator.client(for: site.id) {
                Button("FFmpeg 生成并回传 NFO 与海报") {
                    sidecarService.generateForSingleVideo(
                        site: site,
                        dirPath: coordinator.currentPath,
                        video: item,
                        client: client,
                        database: coordinator.database
                    ) {
                        Task { await coordinator.loadDirectory(path: coordinator.currentPath, recordHistory: false, refresh: true) }
                    }
                }
            }
            Button("系统快速查看 (空格 Quick Look)") { Task { await coordinator.quickLookItem(item) } }
            Button("下载到默认目录") { Task { await coordinator.downloadItemToDefaultFolder(item) } }
            Button("另存为…") { pickSaveAndDownload(item) }
            Button("复制分享直链") { Task { await coordinator.copyShareLink(for: item) } }
        }
        Divider()
        Button(coordinator.favorites.contains(item.path) ? "取消收藏" : "添加到收藏夹") {
            Task { await coordinator.toggleFavorite(item) }
        }
        if !item.isDir {
            Button("跨网盘复制 / 安全迁移…") { migrateTarget = item }
        }
        if coordinator.canModifyCurrentDirectory {
            let batchTargets = coordinator.selectedItemPaths.contains(item.path) && !selectedItems.isEmpty
                ? selectedItems
                : [item]
            Divider()
            Button("重命名…") {
                renameTarget = item
                renameText = item.name
            }
            Button(batchTargets.count > 1 ? "移动选中的 \(batchTargets.count) 项到…" : "移动到…") {
                folderTransferRequest = MacFolderTransferRequest(move: true, items: batchTargets)
            }
            Button(batchTargets.count > 1 ? "复制选中的 \(batchTargets.count) 项到…" : "复制到…") {
                folderTransferRequest = MacFolderTransferRequest(move: false, items: batchTargets)
            }
            Button(batchTargets.count > 1 ? "删除选中的 \(batchTargets.count) 项" : "删除", role: .destructive) {
                Task { await coordinator.deleteItems(batchTargets) }
            }
        }
    }

    private func openItem(_ item: RemoteFileItem) {
        if item.isDir {
            let parentKey = OpenListPath.normalize(coordinator.currentPath)
            coordinator.directoryLastOpenedChild[parentKey] = item.path
            Task { await coordinator.loadDirectory(path: item.path, recordHistory: true, refresh: false) }
        } else if SharedCoreBridge.isAudioFileName(item.name) && coordinator.selectedSite?.isWebDAV != true {
            AudioPlaybackController.shared.playFromFolder(coordinator: coordinator, items: sortedItems, startItem: item)
        } else if MediaKind.classify(item).supportsInlineStreamPreview && coordinator.selectedSite?.isWebDAV != true {
            openMediaGallery(startingAt: item)
        } else {
            Task { await coordinator.quickLookItem(item) }
        }
    }

    private func openMediaGallery(startingAt item: RemoteFileItem) {
        let targetKind = MediaKind.classify(item)
        let siblings: [RemoteFileItem]
        if targetKind == .photo {
            siblings = sortedItems.filter { MediaKind.classify($0) == .photo }
        } else {
            siblings = sortedItems.filter {
                let k = MediaKind.classify($0)
                return k == .video || k == .audio
            }
        }
        let gallery = siblings.contains(where: { $0.path == item.path }) ? siblings : [item]
        MediaTheaterWindowController.shared.open(
            coordinator: coordinator,
            items: gallery,
            initialItem: item,
            allDirectoryItems: coordinator.directoryItems
        )
    }

    private func pickAndUpload(directories: Bool) {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseFiles = !directories
        panel.canChooseDirectories = directories
        if panel.runModal() == .OK {
            Task { await coordinator.uploadLocalURLs(panel.urls) }
        }
    }

    private func pickSaveAndDownload(_ item: RemoteFileItem) {
        if item.isDir {
            let panel = NSOpenPanel()
            panel.canChooseDirectories = true
            panel.canChooseFiles = false
            panel.canCreateDirectories = true
            panel.prompt = "选择下载目标文件夹"
            if panel.runModal() == .OK, let url = panel.url {
                Task { await coordinator.downloadItem(item, to: url) }
            }
        } else {
            let panel = NSSavePanel()
            panel.nameFieldStringValue = item.name
            if panel.runModal() == .OK, let url = panel.url {
                Task { await coordinator.downloadItem(item, to: url) }
            }
        }
    }

    private func handleDrop(providers: [NSItemProvider]) -> Bool {
        guard coordinator.canModifyCurrentDirectory else { return false }
        for provider in providers {
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                if let data = item as? Data, let url = URL(dataRepresentation: data, relativeTo: nil) {
                    Task { @MainActor in
                        await coordinator.uploadLocalURLs([url])
                    }
                }
            }
        }
        return true
    }
}

struct FileInspectorPane: View {
    @Bindable var coordinator: AppCoordinator
    let mediaSidecarAnalysis: MediaSidecarAnalysis
    let onInlinePreview: (RemoteFileItem) -> Void

    var body: some View {
        let activeClient = coordinator.selectedSite.flatMap { coordinator.client(for: $0.id) }
        let siteID = coordinator.selectedSite?.id
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if let item = coordinator.inspectedItem {
                    let pairedPoster = mediaSidecarAnalysis.poster(forVideoPath: item.path)
                    let pairedNFO = mediaSidecarAnalysis.nfo(forVideoPath: item.path)
                    // Hero Preview Card
                    VStack(spacing: 12) {
                        MediaThumbnailView(
                            item: item,
                            overridePoster: pairedPoster,
                            client: activeClient,
                            database: coordinator.database,
                            siteID: siteID,
                            allowVideoFrameFallback: coordinator.settings.enableVideoFrameThumbnails,
                            large: true
                        )

                        VStack(spacing: 4) {
                            Text(item.name)
                                .font(.headline)
                                .multilineTextAlignment(.center)
                                .lineLimit(3)
                            StatusBadge(
                                "\(MediaKind.classify(item).displayName) · \(item.isDir ? "目录" : Formatters.byteCount(item.size))",
                                color: .accentColor
                            )
                            if let pairedPoster {
                                StatusBadge(
                                    "封面 · \(pairedPoster.name)",
                                    color: .purple,
                                    systemImage: "sparkles"
                                )
                                .help(pairedNFO != nil
                                    ? "已匹配同名元数据 \(pairedNFO!.name) 与封面 \(pairedPoster.name)，跳过视频抽帧以降低负载"
                                    : "已匹配同名缩略图 \(pairedPoster.name)，跳过视频抽帧以降低负载")
                            }
                        }

                        if !item.isDir {
                            HStack(spacing: 8) {
                                if MediaKind.classify(item).supportsInlineStreamPreview && coordinator.selectedSite?.isWebDAV != true {
                                    Button {
                                        onInlinePreview(item)
                                    } label: {
                                        Label("预览", systemImage: "play.fill")
                                    }
                                    .buttonStyle(.borderedProminent)
                                    .controlSize(.small)
                                } else {
                                    Button {
                                        Task { await coordinator.quickLookItem(item) }
                                    } label: {
                                        Label("快速查看", systemImage: "eye")
                                    }
                                    .buttonStyle(.borderedProminent)
                                    .controlSize(.small)
                                }

                                Button {
                                    Task { await coordinator.downloadItemToDefaultFolder(item) }
                                } label: {
                                    Label("下载", systemImage: "arrow.down.circle")
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)

                                Button {
                                    Task { await coordinator.copyShareLink(for: item) }
                                } label: {
                                    Image(systemName: "link")
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                .help("复制分享直链")
                            }
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .padding(14)
                    .adaptiveGlassSurface(cornerRadius: 16)

                    // Metadata Card
                    VStack(alignment: .leading, spacing: 10) {
                        Text("文件信息")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        labeledRow("路径", item.path)
                        labeledRow("修改时间", Formatters.dateTime(item.modified))
                        labeledRow("创建时间", Formatters.dateTime(item.created))
                        labeledRow("存储驱动", item.provider ?? coordinator.currentProvider)
                        if let hash = item.preferredHash {
                            labeledRow("校验和 (\(hash.algorithm.uppercased()))", hash.value)
                        } else {
                            labeledRow("校验和", "当前驱动未提供")
                        }
                    }
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .adaptiveGlassSurface(cornerRadius: 14)

                    // Capabilities Card
                    let driverCaps = DriverCapabilityMatrix.capabilities(for: item.provider ?? coordinator.currentProvider)
                    let user = coordinator.selectedSite.flatMap { coordinator.userInfoBySite[$0.id] }
                    let eff = DriverCapabilityMatrix.effectiveCapabilities(
                        driverName: item.provider ?? coordinator.currentProvider,
                        user: user,
                        directoryCanWrite: coordinator.canModifyCurrentDirectory
                    )

                    VStack(alignment: .leading, spacing: 7) {
                        Text("驱动能力与权限")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        capabilityFlag("读取", eff.canRead)
                        capabilityFlag("写入 / 上传", eff.canWrite)
                        capabilityFlag("重命名", eff.canRename)
                        capabilityFlag("移动", eff.canReparent)
                        capabilityFlag("删除", eff.canDelete)
                        capabilityFlag("内容校验和", driverCaps.supportsHash)
                        capabilityFlag("可靠修改时间", driverCaps.hasReliableMtime)
                        Text(driverCaps.notes)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .padding(.top, 4)
                    }
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .adaptiveGlassSurface(cornerRadius: 14)
                } else {
                    VStack(spacing: 12) {
                        Image(systemName: "info.circle")
                            .font(.system(size: 34))
                            .foregroundStyle(.tertiary)
                        Text("未选择文件")
                            .font(.headline)
                        Text("单击选中项目查看详情，按空格键 Quick Look，双击图片或视频即可在线流畅预览。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 48)
                    .padding(.horizontal, 12)
                }
            }
            .padding(14)
        }
    }

    private func labeledRow(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.caption2)
                .foregroundStyle(.secondary)
            Text(value.isEmpty ? "—" : value)
                .font(.caption)
                .textSelection(.enabled)
        }
    }

    private func capabilityFlag(_ title: String, _ supported: Bool) -> some View {
        HStack {
            Image(systemName: supported ? "checkmark.circle.fill" : "minus.circle")
                .font(.caption)
                .foregroundStyle(supported ? .green : .secondary)
            Text(title).font(.caption)
            Spacer()
        }
    }
}

struct CrossDriveMigrateSheet: View {
    @Bindable var coordinator: AppCoordinator
    let item: RemoteFileItem
    @Environment(\.dismiss) private var dismiss

    @ViewState private var targetSiteID: UUID?
    @ViewState private var targetDir: String = "/"
    @ViewState private var deleteSourceAfterVerifiedCopy: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("跨网盘复制 / 迁移")
                .font(.title3.weight(.semibold))

            Form {
                LabeledContent("源文件", value: item.path)
                Picker("目标站点", selection: $targetSiteID) {
                    ForEach(coordinator.sites) { site in
                        Text(site.name).tag(Optional(site.id))
                    }
                }
                TextField("目标目录路径（如 /aliyun/backup）", text: $targetDir)
                Toggle("复制并校验成功后删除源文件（安全迁移）", isOn: $deleteSourceAfterVerifiedCopy)
                Text("数据安全保证：系统将先完成复制并对目标文件大小与校验和进行确认，只有完全确认成功后才会删除源文件。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .formStyle(.grouped)

            HStack {
                Spacer()
                Button("取消") { dismiss() }
                Button(deleteSourceAfterVerifiedCopy ? "开始安全迁移" : "开始复制") {
                    guard let dstID = targetSiteID ?? coordinator.selectedSiteID else { return }
                    Task {
                        await coordinator.migrateItemCrossDrive(
                            item,
                            toSiteID: dstID,
                            destinationDir: targetDir,
                            deleteSourceAfterVerifiedCopy: deleteSourceAfterVerifiedCopy
                        )
                    }
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(20)
        .frame(width: 480)
        .onAppear { targetSiteID = coordinator.selectedSiteID }
    }
}

struct FavoritesAndRecentsView: View {
    enum Mode { case favorites, recents }
    @Bindable var coordinator: AppCoordinator
    let mode: Mode

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                GlassHeroHeader(
                    icon: mode == .favorites ? "star.fill" : "clock.fill",
                    iconColor: mode == .favorites ? .yellow : .accentColor,
                    title: mode == .favorites ? "收藏夹" : "最近使用",
                    subtitle: mode == .favorites ? "快速访问常用云端目录与重要文档" : "记录近期在线预览、Quick Look 或下载过的文件"
                ) {
                    EmptyView()
                }

                if mode == .favorites {
                    let paths = Array(coordinator.favorites).sorted()
                    if paths.isEmpty {
                        ContentUnavailableView("暂无收藏", systemImage: "star", description: Text("在文件浏览器中右键文件或文件夹即可添加到收藏夹。"))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 48)
                    } else {
                        LazyVStack(spacing: 10) {
                            ForEach(paths, id: \.self) { path in
                                HStack(spacing: 12) {
                                    Image(nsImage: NativeFinderIconProvider.icon(forName: OpenListPath.basename(of: path), isDir: !OpenListPath.basename(of: path).contains(".")))
                                        .resizable()
                                        .scaledToFit()
                                        .frame(width: 34, height: 34)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(OpenListPath.basename(of: path)).font(.body.weight(.medium))
                                        Text(path).font(.caption).foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Button("在云盘中定位") {
                                        coordinator.selectedSection = .files
                                        Task { await coordinator.loadDirectory(path: OpenListPath.parent(of: path), recordHistory: true, refresh: false) }
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                }
                                .padding(12)
                                .adaptiveGlassSurface(cornerRadius: 14)
                            }
                        }
                    }
                } else {
                    if coordinator.recentItems.isEmpty {
                        ContentUnavailableView("暂无最近使用记录", systemImage: "clock", description: Text("预览或下载云端文件后将自动记录在此。"))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 48)
                    } else {
                        LazyVStack(spacing: 10) {
                            ForEach(coordinator.recentItems, id: \.path) { item in
                                HStack(spacing: 12) {
                                    Image(nsImage: NativeFinderIconProvider.icon(forName: item.name, isDir: item.isDir))
                                        .resizable()
                                        .scaledToFit()
                                        .frame(width: 34, height: 34)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(item.name).font(.body.weight(.medium))
                                        Text(item.path).font(.caption).foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Text(Formatters.dateTime(item.accessedAt))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                .padding(12)
                                .adaptiveGlassSurface(cornerRadius: 14)
                            }
                        }
                    }
                }
            }
            .padding(20)
        }
        .navigationTitle(mode == .favorites ? "收藏夹" : "最近使用")
    }
}

/// Isolated grid cell styled like the clean 16:9 widescreen media card (Figure 1):
/// crisp 16:9 rounded cover + duration badge + bold title + date/resolution/size metadata subline.
private struct FileGridItemCard: View {
    let item: RemoteFileItem
    let overridePoster: RemoteFileItem?
    let hasSiblingNfo: Bool
    let canWriteDirectory: Bool
    let isSelected: Bool
    let isFavorite: Bool
    let client: OpenListClient?
    let database: MetadataDatabase?
    let siteID: UUID?
    let allowVideoFrameFallback: Bool
    let onSelect: () -> Void
    let onOpen: () -> Void

    @ViewState private var isHovered = false
    @ViewState private var videoMeta: MediaCoverMeta = MediaCoverMeta()

    private var metaLine: String {
        if item.isDir {
            if let m = item.modified { return "文件夹 · \(Self.dayText(m))" }
            return "文件夹"
        }
        var parts: [String] = []
        if let m = item.modified { parts.append(Self.dayText(m)) }
        if let res = videoMeta.resolutionText, !res.isEmpty { parts.append(res) }
        parts.append(Formatters.byteCount(item.size))
        return parts.joined(separator: " · ")
    }

    private static func dayText(_ date: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: date)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            ZStack(alignment: .topTrailing) {
                MediaThumbnailView(
                    item: item,
                    overridePoster: overridePoster,
                    hasSiblingNfo: hasSiblingNfo,
                    canWriteDirectory: canWriteDirectory,
                    client: client,
                    database: database,
                    siteID: siteID,
                    allowVideoFrameFallback: allowVideoFrameFallback,
                    large: true,
                    onMetaLoaded: { meta in
                        videoMeta = meta
                    }
                )
                .scaleEffect(isHovered ? 1.02 : 1.0)
                .animation(.spring(response: 0.22, dampingFraction: 0.82), value: isHovered)

                if isFavorite {
                    Image(systemName: "star.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(.yellow)
                        .padding(5)
                        .background(Color.black.opacity(0.55), in: Circle())
                        .padding(7)
                }
            }

            VStack(alignment: .leading, spacing: 2.5) {
                Text(item.name)
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(isSelected ? Color.accentColor : .primary)
                    .lineLimit(1)
                    .truncationMode(.tail)

                Text(metaLine)
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .padding(.horizontal, 2)
        }
        .padding(7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(
                    isSelected
                        ? Color.accentColor.opacity(0.11)
                        : (isHovered ? Color.primary.opacity(0.045) : Color.clear)
                )
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(
                    isSelected
                        ? Color.accentColor.opacity(0.45)
                        : (isHovered ? Color.primary.opacity(0.10) : Color.clear),
                    lineWidth: 1
                )
        )
        .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .onHover { isHovered = $0 }
        .onTapGesture(count: 2) { onOpen() }
        .onTapGesture { onSelect() }
    }
}

/// AppKit bridge that preserves and restores exact vertical scroll position per (site, directory, viewMode)
/// across both SwiftUI `ScrollView` (Grid mode) and SwiftUI `Table` (List mode) when navigating into subfolders
/// and returning to the parent directory.
private struct DirectoryScrollPositionBridge: NSViewRepresentable {
    let dirKey: String
    let itemCount: Int
    let savedOffsetY: CGFloat?
    let onOffsetChange: (String, CGFloat) -> Void

    @MainActor
    final class Coordinator: NSObject {
        var dirKey: String = ""
        var itemCount: Int = 0
        var onOffsetChange: (String, CGFloat) -> Void
        weak var observedClipView: NSClipView?
        weak var scrollView: NSScrollView?
        var isRestoring = false
        var lastRestoredKey: String?
        var lastItemCount: Int = 0
        nonisolated(unsafe) private var observer: NSObjectProtocol?

        init(onOffsetChange: @escaping (String, CGFloat) -> Void) {
            self.onOffsetChange = onOffsetChange
        }

        deinit {
            if let obs = observer {
                NotificationCenter.default.removeObserver(obs)
                observer = nil
            }
        }

        func detach() {
            if let obs = observer {
                NotificationCenter.default.removeObserver(obs)
                observer = nil
            }
            observedClipView = nil
            scrollView = nil
        }

        func attachIfNeeded(from anchorView: NSView) {
            guard let sv = findScrollView(from: anchorView) else { return }
            let clip = sv.contentView
            if observedClipView === clip { return }
            detach()
            scrollView = sv
            observedClipView = clip
            clip.postsBoundsChangedNotifications = true
            observer = NotificationCenter.default.addObserver(
                forName: NSView.boundsDidChangeNotification,
                object: clip,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, !self.isRestoring, self.itemCount > 0,
                          let cv = self.observedClipView else { return }
                    let y = max(0, cv.bounds.origin.y)
                    self.onOffsetChange(self.dirKey, y)
                }
            }
        }

        private func applyOffset(_ targetY: CGFloat, forKey key: String) {
            guard dirKey == key, let sv = scrollView else { return }
            let clip = sv.contentView
            let docH = sv.documentView?.frame.height ?? 0
            let clipH = clip.bounds.height
            let maxY = max(0, docH - clipH)
            let clamped = maxY > 0 ? min(max(0, targetY), maxY) : max(0, targetY)
            if abs(clip.bounds.origin.y - clamped) > 1 {
                clip.scroll(to: NSPoint(x: clip.bounds.origin.x, y: clamped))
                sv.reflectScrolledClipView(clip)
            }
        }

        func restoreOffset(_ targetY: CGFloat, forKey key: String) {
            guard scrollView != nil else { return }
            isRestoring = true
            // Apply across two layout ticks so LazyVGrid / NSTableView finishes measuring documentView height.
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 30_000_000)
                self?.applyOffset(targetY, forKey: key)
                try? await Task.sleep(nanoseconds: 110_000_000)
                self?.applyOffset(targetY, forKey: key)
                self?.isRestoring = false
            }
        }

        private func findScrollView(from view: NSView) -> NSScrollView? {
            if let sv = view.enclosingScrollView { return sv }
            var cur: NSView? = view.superview
            var depth = 0
            while let parent = cur, depth < 6 {
                if let sv = parent as? NSScrollView { return sv }
                if let sv = firstDescendantScrollView(in: parent, maxDepth: 4) { return sv }
                cur = parent.superview
                depth += 1
            }
            return nil
        }

        private func firstDescendantScrollView(in root: NSView, maxDepth: Int) -> NSScrollView? {
            guard maxDepth > 0 else { return nil }
            for sub in root.subviews {
                if let sv = sub as? NSScrollView { return sv }
                if let nested = firstDescendantScrollView(in: sub, maxDepth: maxDepth - 1) { return nested }
            }
            return nil
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(onOffsetChange: onOffsetChange)
    }

    func makeNSView(context: Context) -> NSView {
        let v = NSView(frame: .zero)
        v.isHidden = true
        return v
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        let c = context.coordinator
        c.onOffsetChange = onOffsetChange
        let keyChanged = c.dirKey != dirKey
        let populatedNow = c.lastItemCount == 0 && itemCount > 0
        c.dirKey = dirKey
        c.itemCount = itemCount
        c.lastItemCount = itemCount

        let targetKey = dirKey
        let countNow = itemCount
        let savedYNow = savedOffsetY
        Task { @MainActor in
            c.attachIfNeeded(from: nsView)
            if (keyChanged || populatedNow || c.lastRestoredKey != targetKey),
               countNow > 0,
               let savedY = savedYNow,
               savedY > 1 {
                c.lastRestoredKey = targetKey
                c.restoreOffset(savedY, forKey: targetKey)
            } else if keyChanged {
                c.lastRestoredKey = nil
            }
        }
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        coordinator.detach()
    }
}

// MARK: - Navigable Cloud Folder Picker Sheet (macOS Move / Copy)

private struct MacCloudFolderPickerSheet: View {
    @Bindable var coordinator: AppCoordinator
    let initialPath: String
    let title: String
    let confirmLabel: String
    let blockedSourceDirs: [String]
    let onConfirm: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var currentPath: String
    @State private var folders: [RemoteFileItem] = []
    @State private var isLoading = false
    @State private var errorMessage: String?
    @State private var showNewFolderField = false
    @State private var newFolderName = ""

    init(
        coordinator: AppCoordinator,
        initialPath: String,
        title: String,
        confirmLabel: String,
        blockedSourceDirs: [String],
        onConfirm: @escaping (String) -> Void
    ) {
        self.coordinator = coordinator
        self.initialPath = OpenListPath.normalize(initialPath)
        self.title = title
        self.confirmLabel = confirmLabel
        self.blockedSourceDirs = blockedSourceDirs.map { OpenListPath.normalize($0) }
        self.onConfirm = onConfirm
        _currentPath = State(initialValue: OpenListPath.normalize(initialPath))
    }

    private func isBlocked(_ path: String) -> Bool {
        let norm = OpenListPath.normalize(path)
        return blockedSourceDirs.contains { blocked in
            norm == blocked || norm.hasPrefix(blocked + "/")
        }
    }

    var body: some View {
        VStack(spacing: 12) {
            HStack {
                Text(title)
                    .font(.headline)
                Spacer()
                Button("取消") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }

            HStack(spacing: 8) {
                Button {
                    if currentPath != "/" {
                        currentPath = OpenListPath.parent(of: currentPath)
                    }
                } label: {
                    Image(systemName: "arrow.up")
                }
                .disabled(currentPath == "/")
                .help("返回上一级目录")

                Button {
                    Task { await loadFolders(refresh: true) }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .help("刷新目录")

                Text(currentPath)
                    .font(.callout.monospaced())
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8, style: .continuous))

                Button {
                    showNewFolderField.toggle()
                } label: {
                    Label("新建", systemImage: "folder.badge.plus")
                }
            }

            if showNewFolderField {
                HStack(spacing: 8) {
                    TextField("输入新文件夹名称", text: $newFolderName)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { Task { await createSubfolder() } }
                    Button("创建") {
                        Task { await createSubfolder() }
                    }
                    .disabled(newFolderName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }

            Group {
                if isLoading {
                    VStack(spacing: 8) {
                        ProgressView()
                        Text("正在读取云端目录…")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let errorMessage {
                    VStack(spacing: 8) {
                        Text(errorMessage)
                            .font(.caption)
                            .foregroundStyle(.red)
                        Button("重试") { Task { await loadFolders(refresh: true) } }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if folders.isEmpty {
                    VStack(spacing: 6) {
                        Image(systemName: "folder")
                            .font(.title2)
                            .foregroundStyle(.secondary)
                        Text("此目录下无子文件夹，可直接点右下角确认选定此处")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List(folders) { dir in
                        let blocked = isBlocked(dir.path)
                        Button {
                            if !blocked { currentPath = dir.path }
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: "folder.fill")
                                    .foregroundStyle(blocked ? Color.secondary : Color.accentColor)
                                Text(blocked ? "\(dir.name)（当前选中项，不可移入）" : dir.name)
                                    .foregroundStyle(blocked ? .secondary : .primary)
                                    .lineLimit(1)
                                Spacer()
                                if !blocked {
                                    Image(systemName: "chevron.right")
                                        .font(.caption2)
                                        .foregroundStyle(.tertiary)
                                }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(blocked)
                    }
                    .listStyle(.inset)
                }
            }
            .frame(height: 300)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
            )

            HStack {
                if isBlocked(currentPath) {
                    Text("不能移动到自身或其子目录")
                        .font(.caption)
                        .foregroundStyle(.orange)
                } else {
                    Text("目标：\(currentPath)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer()
                Button(confirmLabel) {
                    onConfirm(currentPath)
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .disabled(isBlocked(currentPath))
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(18)
        .frame(width: 480)
        .task(id: currentPath) {
            await loadFolders(refresh: false)
        }
    }

    private func loadFolders(refresh: Bool) async {
        guard let site = coordinator.selectedSite, let client = coordinator.client(for: site.id) else {
            errorMessage = "当前站点未连接"
            return
        }
        isLoading = true
        errorMessage = nil
        do {
            let listing = try await client.listAllEntries(path: currentPath, refresh: refresh)
            folders = listing.items
                .filter(\.isDir)
                .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        } catch {
            errorMessage = error.localizedDescription
        }
        isLoading = false
    }

    private func createSubfolder() async {
        let name = newFolderName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, let site = coordinator.selectedSite, let client = coordinator.client(for: site.id) else { return }
        let newPath = OpenListPath.joining(currentPath, name)
        do {
            try await client.mkdir(path: newPath)
            newFolderName = ""
            showNewFolderField = false
            currentPath = newPath
        } catch {
            errorMessage = "新建文件夹失败：\(error.localizedDescription)"
        }
    }
}
