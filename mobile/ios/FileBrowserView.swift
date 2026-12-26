import SwiftUI
import UIKit

enum BatchTransferMode: String, Identifiable {
    case copy = "复制"
    case move = "移动"
    var id: String { rawValue }
}

struct PendingTransfer: Identifiable {
    let id = UUID()
    let mode: BatchTransferMode
    let names: [String]
}

struct FileBrowserView: View {
    let drive: Drive
    let path: String
    @Binding var albumRoot: String

    @AppStorage("fileViewMode") private var viewMode: String = "grid"
    @AppStorage("fileSortOption") private var sortOptionRaw: String = FileSortOption.name.rawValue
    @AppStorage("fileSortDescending") private var sortDescending: Bool = false
    @AppStorage("hideSidecars") private var hideSidecars: Bool = true
    @AppStorage("autoVideoThumb") private var autoVideoThumb: Bool = true
    @AppStorage("thumbBudgetMB") private var thumbBudgetMB: Int = 256
    @AppStorage("allowFullThumb") private var allowFullThumb: Bool = true

    @State private var rawEntries: [Entry] = []
    @State private var pageEnds: [Int] = []
    @State private var total = 0
    @State private var nextPage = 1
    @State private var isLoading = false
    @State private var hasLoadedOnce = false
    @State private var errorMessage: String?

    @State private var searchText = ""
    @State private var serverSearchResults: [Entry]?
    @State private var isSearchingServer = false
    @State private var searchTask: Task<Void, Never>?
    @State private var nextSearchPage: Int?

    // Multi-select & cross-cloud Copy / Move / Delete state
    @State private var isSelecting = false
    @State private var selectedIDs: Set<String> = []
    @State private var pendingTransfer: PendingTransfer?
    @State private var showDeleteConfirm = false
    @State private var isMutating = false

    // Scroll restoration (remembers the exact folder/file tapped!)
    @State private var lastOpenedEntryID: String?

    @State private var playingVideo: Entry?
    @State private var photoLaunch: PhotoLaunch?
    @State private var quickLookItem: ShareItem?
    @State private var shareItem: ShareItem?
    @State private var detailEntry: Entry?

    @State private var downloadFileName = ""
    @State private var downloadProgress: Double?
    @State private var downloadTask: Task<Void, Never>?
    @State private var showUploadPicker = false
    @State private var uploadStatusText: String?
    @State private var toastMessage: String?

    struct PhotoLaunch: Identifiable {
        let id = UUID()
        let items: [PhotoAssetRecord]
        let index: Int
    }

    private var sortOption: FileSortOption {
        FileSortOption(rawValue: sortOptionRaw) ?? .name
    }

    private var activeSourceEntries: [Entry] {
        if let results = serverSearchResults, !searchText.isEmpty {
            return results
        }
        return rawEntries
    }

    private var analysis: MobileSidecarAnalysis {
        MobileSidecarAnalysis.analyze(activeSourceEntries, enabled: true, hideMatchedSidecars: hideSidecars)
    }

    private var displayedEntries: [Entry] {
        let base = analysis.visibleItems
        let filtered: [Entry]
        if searchText.isEmpty || serverSearchResults != nil {
            filtered = base
        } else {
            let q = searchText.lowercased()
            filtered = base.filter { $0.name.lowercased().contains(q) }
        }
        if serverSearchResults != nil {
            return MobileSidecarAnalysis.sort(filtered, by: sortOption, descending: sortDescending)
        }
        return MobileSidecarAnalysis.ordered(rawEntries, visible: filtered, ends: pageEnds,
                                              by: sortOption, descending: sortDescending)
    }

    private var folderTitle: String {
        if path == "/" { return drive.siteName }
        return (path as NSString).lastPathComponent
    }

    private var gridColumns: [GridItem] {
        let minWidth: CGFloat = UIDevice.current.userInterfaceIdiom == .pad ? 152 : 132
        return [GridItem(.adaptive(minimum: minWidth), spacing: 12)]
    }

    private var selectedEntries: [Entry] {
        displayedEntries.filter { selectedIDs.contains($0.id) }
    }

    var body: some View {
        ZStack {
            AmbientGlassBackdrop()

            ScrollViewReader { scrollProxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        headerStrip

                        if let err = errorMessage, serverSearchResults == nil {
                            errorCard(err)
                        } else if displayedEntries.isEmpty && !isLoading {
                            emptyFolderCard
                        } else if viewMode == "grid" {
                            gridContent
                        } else {
                            listContent
                        }

                        if let page = nextSearchPage {
                            Button(isSearchingServer ? "正在搜索…" : "加载更多搜索结果") {
                                runServerSearch(page: page)
                            }
                            .disabled(isSearchingServer)
                            .frame(maxWidth: .infinity, minHeight: 44)
                        }

                        if rawEntries.count < total && serverSearchResults == nil {
                            Button {
                                Task { await loadPage(refresh: false) }
                            } label: {
                                HStack(spacing: 8) {
                                    if isLoading { ProgressView().controlSize(.small) }
                                    Text("加载更多（已显示 \(rawEntries.count) / \(total)）")
                                        .font(.subheadline.weight(.medium))
                                }
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 12)
                                .liquidGlassCapsule()
                            }
                            .buttonStyle(.plain)
                            .padding(.horizontal, 16)
                            .padding(.top, 4)
                        }
                    }
                    .padding(.vertical, 10)
                    .padding(.bottom, isSelecting ? 116 : 84)
                }
                .refreshable {
                    if serverSearchResults != nil { runServerSearch() }
                    else { await loadPage(refresh: true) }
                }
                .onAppear {
                    if let targetID = lastOpenedEntryID {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                            scrollProxy.scrollTo(targetID, anchor: .center)
                        }
                    }
                }
            }

            // Floating HUDs: Multi-select action dock, download progress, toast
            VStack(spacing: 10) {
                Spacer()
                if isSelecting {
                    multiSelectActionBar
                }
                if let prog = downloadProgress {
                    DownloadProgressBanner(fileName: downloadFileName, progress: prog) {
                        downloadTask?.cancel()
                        downloadProgress = nil
                    }
                }
                if let msg = toastMessage {
                    Text(msg)
                        .font(.caption.weight(.medium))
                        .padding(.horizontal, 16)
                        .padding(.vertical, 9)
                        .liquidGlassCapsule(interactive: false)
                }
                if let msg = uploadStatusText {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(msg)
                            .font(.caption.weight(.medium))
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 9)
                    .liquidGlassCapsule(interactive: false)
                }
                if isMutating {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("正在提交云端操作...")
                            .font(.caption.weight(.medium))
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 9)
                    .liquidGlassCapsule(interactive: false)
                }
            }
            .padding(.bottom, 14)
        }
        .navigationTitle(isSelecting ? "已选 \(selectedIDs.count) 项" : folderTitle)
        .navigationBarTitleDisplayMode(path == "/" ? .large : .inline)
        .safeAreaInset(edge: .top, spacing: 0) {
            DriveSearchField(text: $searchText, prompt: "筛选文件名，回车全盘搜索") {
                runServerSearch()
            }
        }
        .onChange(of: searchText) { _, _ in
            searchTask?.cancel()
            isSearchingServer = false
            nextSearchPage = nil
            serverSearchResults = nil
            isSelecting = false
            selectedIDs.removeAll()
        }
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button {
                    showUploadPicker = true
                } label: {
                    Image(systemName: "plus.circle")
                        .frame(width: 28, height: 28)
                }
                .accessibilityLabel("上传本地文件")

                Button(isSelecting ? "完成" : "选择") {
                    withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) {
                        isSelecting.toggle()
                        if !isSelecting { selectedIDs.removeAll() }
                    }
                }
                .frame(height: 28)
                .disabled(serverSearchResults != nil || isSearchingServer)

                if !isSelecting {
                    Button {
                        withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) {
                            viewMode = (viewMode == "grid") ? "list" : "grid"
                        }
                    } label: {
                        Image(systemName: viewMode == "grid" ? "list.bullet" : "square.grid.2x2")
                            .frame(width: 28, height: 28)
                    }

                    Menu {
                        Section("排序方式") {
                            ForEach(FileSortOption.allCases) { opt in
                                Button {
                                    pageEnds = [rawEntries.count]
                                    if sortOption == opt {
                                        sortDescending.toggle()
                                    } else {
                                        sortOptionRaw = opt.rawValue
                                        sortDescending = (opt == .modified || opt == .size)
                                    }
                                } label: {
                                    let suffix = sortOption == opt ? (sortDescending ? " ↓" : " ↑") : ""
                                    Label(opt.rawValue + suffix, systemImage: sortOption == opt ? "checkmark" : "arrow.up.arrow.down")
                                }
                            }
                        }

                        Section("缩略图与附属文件") {
                            Toggle(isOn: $hideSidecars) {
                                Label("自动隐藏视频 NFO / 海报 / Thumb", systemImage: "eye.slash")
                            }
                            Toggle(isOn: $autoVideoThumb) {
                                Label("无海报时自动提取视频帧缩略图", systemImage: "film")
                            }
                        }

                        Section("当前目录操作") {
                            if path != "/" {
                                Button { setAsPhotoAlbum(path) } label: {
                                    Label(albumRoot == path ? "已是时光相册目录" : "将当前目录设为时光相册", systemImage: "photo.on.rectangle")
                                }
                            }
                            Button { Task { await loadPage(refresh: true) } } label: {
                                Label("强制刷新云端列表", systemImage: "arrow.clockwise")
                            }
                        }
                    } label: {
                        Image(systemName: "arrow.up.arrow.down.circle")
                    }
                }
            }
        }
        .task(id: "\(drive.siteID)|\(path)") {
            // Only perform initial load once per view lifetime so popping back from a subfolder NEVER wipes & resets scroll!
            guard !hasLoadedOnce else { return }
            hasLoadedOnce = true
            await initialLoad()
        }
        .onDisappear {
            downloadTask?.cancel()
            searchTask?.cancel()
            isSearchingServer = false
        }
        .fullScreenCover(item: $playingVideo) { video in
            DirectVideoPlayerSheet(entry: video, drive: drive)
        }
        .fullScreenCover(item: $photoLaunch) { launch in
            PhotoPagerSheet(items: launch.items, initialIndex: launch.index, drive: drive)
        }
        .sheet(item: $quickLookItem) { item in
            QuickLookSheet(url: item.url)
                .ignoresSafeArea()
        }
        .sheet(item: $shareItem) { item in
            ShareSheet(items: [item.url])
        }
        .sheet(isPresented: $showUploadPicker) {
            DocumentUploadPicker(allowsMultiple: true) { urls in
                uploadLocalFiles(urls)
            }
        }
        .sheet(item: $pendingTransfer) { req in
            let blocked = req.mode == .move
                ? displayedEntries.filter { $0.is_dir && req.names.contains($0.name) }.map(\.id)
                : []
            CloudFolderPickerSheet(
                drive: drive,
                title: "选择\(req.mode.rawValue)目标目录",
                initialPath: path,
                blockedSourceDirs: blocked
            ) { dstDir in
                executeTransfer(mode: req.mode, names: req.names, dstDir: dstDir)
            }
        }
        .confirmationDialog(
            "确认删除已选的 \(selectedIDs.count) 项？",
            isPresented: $showDeleteConfirm,
            titleVisibility: .visible
        ) {
            Button("永久删除", role: .destructive) {
                let names = selectedEntries.map(\.name)
                executeDelete(names: names)
            }
            Button("取消", role: .cancel) {}
        }
        .sheet(item: $detailEntry) { entry in
            FileDetailSheet(
                entry: entry,
                drive: drive,
                onDownload: {
                    detailEntry = nil
                    downloadAndShare(entry)
                },
                onCopyLink: {
                    UIPasteboard.general.string = entry.proxy(drive.base).absoluteString
                    showToast("已复制访问直链")
                }
            )
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
            .presentationBackground(.ultraThinMaterial)
        }
    }

    // MARK: - Multi-Select Bottom Bar

    private var multiSelectActionBar: some View {
        HStack(spacing: 10) {
            Button {
                if selectedIDs.count == displayedEntries.count {
                    selectedIDs.removeAll()
                } else {
                    selectedIDs = Set(displayedEntries.map(\.id))
                }
            } label: {
                Text(selectedIDs.count == displayedEntries.count ? "全不选" : "全选")
                    .font(.caption.weight(.semibold))
            }
            .buttonStyle(.plain)

            Spacer()

            Button {
                let names = selectedEntries.map(\.name)
                if !names.isEmpty { pendingTransfer = PendingTransfer(mode: .copy, names: names) }
            } label: {
                Label("复制", systemImage: "doc.on.doc")
                    .font(.caption.weight(.semibold))
            }
            .disabled(selectedIDs.isEmpty)

            Button {
                let names = selectedEntries.map(\.name)
                if !names.isEmpty { pendingTransfer = PendingTransfer(mode: .move, names: names) }
            } label: {
                Label("移动", systemImage: "folder.badge.gearshape")
                    .font(.caption.weight(.semibold))
            }
            .disabled(selectedIDs.isEmpty)

            Button(role: .destructive) {
                if !selectedIDs.isEmpty { showDeleteConfirm = true }
            } label: {
                Label("删除", systemImage: "trash")
                    .font(.caption.weight(.semibold))
            }
            .disabled(selectedIDs.isEmpty)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .liquidGlassCapsule()
        .padding(.horizontal, 18)
    }

    // MARK: - Subviews

    private var headerStrip: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Label("\(displayedEntries.count) 项 · \(sortOption.rawValue)\(sortDescending ? "↓" : "↑")", systemImage: drive.isLocal ? "iphone" : "server.rack")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)

                Spacer()

                if serverSearchResults != nil {
                    Text("全盘结果").font(.caption)
                } else if !searchText.isEmpty {
                    Button {
                        runServerSearch()
                    } label: {
                        if isSearchingServer {
                            ProgressView().controlSize(.mini)
                        } else {
                            Label("全盘搜索", systemImage: "magnifyingglass")
                                .font(.caption.weight(.semibold))
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }

                if albumRoot == path && path != "/" {
                    Label("时光相册", systemImage: "photo.stack.fill")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.tint)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.accentColor.opacity(0.14), in: Capsule())
                }
            }
            .padding(.horizontal, 16)

            if analysis.hiddenCount > 0 {
                HStack(spacing: 6) {
                    Image(systemName: "sparkles")
                        .font(.caption2)
                        .foregroundStyle(.tint)
                    Text(hideSidecars
                         ? "已用海报作为视频封面并隐藏 \(analysis.hiddenCount) 个 NFO/Poster/Thumb 文件"
                         : "当前已显示全部 \(analysis.hiddenCount) 个附属文件")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button(hideSidecars ? "显示" : "隐藏") {
                        withAnimation { hideSidecars.toggle() }
                    }
                    .font(.caption2.weight(.semibold))
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .liquidGlassCard(cornerRadius: 12)
                .padding(.horizontal, 14)
            }
        }
    }

    private var gridContent: some View {
        LazyVGrid(columns: gridColumns, spacing: 12) {
            let posters = analysis.posterByVideoID
            ForEach(displayedEntries) { entry in
                let isChecked = selectedIDs.contains(entry.id)
                Group {
                    if isSelecting {
                        Button { toggleSelection(entry) } label: {
                            FileGridCard(
                                entry: entry,
                                posterEntry: posters[entry.id],
                                drive: drive,
                                isAlbumRoot: albumRoot == entry.id,
                                allowFull: allowFullThumb,
                                autoVideoThumb: autoVideoThumb,
                                budgetMB: thumbBudgetMB,
                                isSelecting: true,
                                isSelected: isChecked
                            )
                        }
                        .buttonStyle(.plain)
                    } else if entry.is_dir {
                        NavigationLink {
                            FileBrowserView(drive: drive, path: entry.id, albumRoot: $albumRoot)
                        } label: {
                            FileGridCard(
                                entry: entry,
                                posterEntry: nil,
                                drive: drive,
                                isAlbumRoot: albumRoot == entry.id,
                                allowFull: allowFullThumb,
                                autoVideoThumb: autoVideoThumb,
                                budgetMB: thumbBudgetMB,
                                isSelecting: false,
                                isSelected: false
                            )
                        }
                        .buttonStyle(.plain)
                        .simultaneousGesture(TapGesture().onEnded { lastOpenedEntryID = entry.id })
                        .contextMenu { folderContextMenu(for: entry) }
                    } else {
                        Button {
                            lastOpenedEntryID = entry.id
                            openFile(entry)
                        } label: {
                            FileGridCard(
                                entry: entry,
                                posterEntry: posters[entry.id],
                                drive: drive,
                                isAlbumRoot: false,
                                allowFull: allowFullThumb,
                                autoVideoThumb: autoVideoThumb,
                                budgetMB: thumbBudgetMB,
                                isSelecting: false,
                                isSelected: false
                            )
                        }
                        .buttonStyle(.plain)
                        .contextMenu { fileContextMenu(for: entry) }
                    }
                }
                .id(entry.id)
            }
        }
        .padding(.horizontal, 14)
    }

    private var listContent: some View {
        LazyVStack(spacing: 8) {
            let posters = analysis.posterByVideoID
            ForEach(displayedEntries) { entry in
                let isChecked = selectedIDs.contains(entry.id)
                Group {
                    if isSelecting {
                        Button { toggleSelection(entry) } label: {
                            FileListRow(
                                entry: entry,
                                posterEntry: posters[entry.id],
                                drive: drive,
                                isAlbumRoot: albumRoot == entry.id,
                                allowFull: allowFullThumb,
                                autoVideoThumb: autoVideoThumb,
                                budgetMB: thumbBudgetMB,
                                isSelecting: true,
                                isSelected: isChecked
                            )
                        }
                        .buttonStyle(.plain)
                    } else if entry.is_dir {
                        NavigationLink {
                            FileBrowserView(drive: drive, path: entry.id, albumRoot: $albumRoot)
                        } label: {
                            FileListRow(
                                entry: entry,
                                posterEntry: nil,
                                drive: drive,
                                isAlbumRoot: albumRoot == entry.id,
                                allowFull: allowFullThumb,
                                autoVideoThumb: autoVideoThumb,
                                budgetMB: thumbBudgetMB,
                                isSelecting: false,
                                isSelected: false
                            )
                        }
                        .buttonStyle(.plain)
                        .simultaneousGesture(TapGesture().onEnded { lastOpenedEntryID = entry.id })
                        .contextMenu { folderContextMenu(for: entry) }
                    } else {
                        Button {
                            lastOpenedEntryID = entry.id
                            openFile(entry)
                        } label: {
                            FileListRow(
                                entry: entry,
                                posterEntry: posters[entry.id],
                                drive: drive,
                                isAlbumRoot: false,
                                allowFull: allowFullThumb,
                                autoVideoThumb: autoVideoThumb,
                                budgetMB: thumbBudgetMB,
                                isSelecting: false,
                                isSelected: false
                            )
                        }
                        .buttonStyle(.plain)
                        .contextMenu { fileContextMenu(for: entry) }
                    }
                }
                .id(entry.id)
            }
        }
        .padding(.horizontal, 14)
    }

    @ViewBuilder
    private func fileContextMenu(for entry: Entry) -> some View {
        Button { openFile(entry) } label: {
            Label(entry.video ? "立即在线播放" : (entry.photo ? "查看大图" : "快速预览 (Quick Look)"),
                  systemImage: entry.video ? "play.fill" : (entry.photo ? "photo" : "eye"))
        }
        Button { downloadAndShare(entry) } label: {
            Label("下载并保存 / 共享", systemImage: "square.and.arrow.down")
        }
        if serverSearchResults == nil {
            Button {
                pendingTransfer = PendingTransfer(mode: .copy, names: [entry.name])
            } label: {
                Label("复制到其他云盘 / 目录...", systemImage: "doc.on.doc")
            }
            Button {
                pendingTransfer = PendingTransfer(mode: .move, names: [entry.name])
            } label: {
                Label("移动到其他云盘 / 目录...", systemImage: "folder.badge.gearshape")
            }
            Button {
                isSelecting = true
                selectedIDs = [entry.id]
            } label: {
                Label("多选操作", systemImage: "checkmark.circle")
            }
        }
        Button { detailEntry = entry } label: {
            Label("查看文件详情", systemImage: "info.circle")
        }
        Button {
            UIPasteboard.general.string = entry.proxy(drive.base).absoluteString
            showToast("已复制直链")
        } label: {
            Label("复制访问直链", systemImage: "link")
        }
        if serverSearchResults == nil {
            Button(role: .destructive) {
                executeDelete(names: [entry.name])
            } label: {
                Label("删除", systemImage: "trash")
            }
        }
    }

    @ViewBuilder
    private func folderContextMenu(for entry: Entry) -> some View {
        Button { setAsPhotoAlbum(entry.id) } label: {
            Label("设为时光相册目录", systemImage: "photo.stack")
        }
        if serverSearchResults == nil {
            Button {
                pendingTransfer = PendingTransfer(mode: .copy, names: [entry.name])
            } label: {
                Label("复制到其他云盘 / 目录...", systemImage: "doc.on.doc")
            }
            Button {
                pendingTransfer = PendingTransfer(mode: .move, names: [entry.name])
            } label: {
                Label("移动到其他云盘 / 目录...", systemImage: "folder.badge.gearshape")
            }
            Button {
                withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) {
                    isSelecting = true
                    selectedIDs = [entry.id]
                }
            } label: {
                Label("多选操作", systemImage: "checkmark.circle")
            }
            Button(role: .destructive) {
                executeDelete(names: [entry.name])
            } label: {
                Label("删除文件夹", systemImage: "trash")
            }
        }
        Button { detailEntry = entry } label: {
            Label("查看目录详情", systemImage: "info.circle")
        }
    }

    private func errorCard(_ err: String) -> some View {
        VStack(spacing: 12) {
            Image(systemName: "wifi.exclamationmark")
                .font(.largeTitle)
                .foregroundStyle(.orange)
            Text("读取目录失败")
                .font(.headline)
            Text(err)
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Button("重新加载") { Task { await loadPage(refresh: true) } }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
        }
        .frame(maxWidth: .infinity)
        .padding(24)
        .liquidGlassCard(cornerRadius: 20)
        .padding(.horizontal, 16)
    }

    private var emptyFolderCard: some View {
        VStack(spacing: 10) {
            Image(systemName: path == "/" ? "externaldrive.badge.plus" : "folder")
                .font(.system(size: 42))
                .foregroundStyle(.secondary)
            Text(!searchText.isEmpty ? "没有匹配的文件" : (path == "/" ? "暂无已挂载的存储" : "此文件夹为空"))
                .font(.headline)
            if path == "/" && drive.isLocal && searchText.isEmpty {
                Text("请前往「设置」→「管理存储与 Crypt」添加网盘或加密存储后下拉刷新。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(28)
        .liquidGlassCard(cornerRadius: 20)
        .padding(.horizontal, 16)
    }

    // MARK: - Actions

    private func toggleSelection(_ entry: Entry) {
        if selectedIDs.contains(entry.id) { selectedIDs.remove(entry.id) }
        else { selectedIDs.insert(entry.id) }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }

    private func invalidate(_ parents: [String], names: [String]) async {
        let folders = Set(rawEntries.filter(\.is_dir).map(\.name)).intersection(names)
        let children = parents.flatMap { parent in folders.map { (parent == "/" ? "" : parent) + "/" + $0 } }
        await MobileDatabase.shared.invalidateDirectories(siteID: drive.siteID, parents: parents, children: children)
    }

    private func executeTransfer(mode: BatchTransferMode, names: [String], dstDir: String) {
        guard dstDir != path else {
            showToast("目标目录与当前目录相同")
            return
        }
        isMutating = true
        Task {
            do {
                if mode == .copy {
                    try await drive.copy(srcDir: path, dstDir: dstDir, names: names)
                } else {
                    try await drive.move(srcDir: path, dstDir: dstDir, names: names)
                }
                await invalidate(mode == .move ? [path, dstDir] : [dstDir], names: names)
                await MainActor.run {
                    isMutating = false
                    isSelecting = false
                    selectedIDs.removeAll()
                    showToast("已提交\(mode.rawValue) \(names.count) 项至 \(dstDir)")
                }
                if mode == .move {
                    await loadPage(refresh: true)
                }
            } catch {
                await MainActor.run {
                    isMutating = false
                    showToast("\(mode.rawValue)失败：\(error.localizedDescription)")
                }
            }
        }
    }

    private func executeDelete(names: [String]) {
        guard !names.isEmpty else { return }
        isMutating = true
        Task {
            do {
                try await drive.remove(dir: path, names: names)
                await invalidate([path], names: names)
                await MainActor.run {
                    isMutating = false
                    isSelecting = false
                    selectedIDs.removeAll()
                    showToast("已删除 \(names.count) 项")
                }
                await loadPage(refresh: true)
            } catch {
                await MainActor.run {
                    isMutating = false
                    showToast("删除失败：\(error.localizedDescription)")
                }
            }
        }
    }

    private func initialLoad() async {
        if let cached = await MobileDatabase.shared.cachedListing(siteID: drive.siteID, path: path) {
            rawEntries = cached.entries
            pageEnds = cached.pageEnds.last == rawEntries.count ? cached.pageEnds : [rawEntries.count]
            total = cached.total
            nextPage = cached.nextPage
            if cached.fresh && path != "/" { return }
        }
        await loadPage(refresh: true)
    }

    private func loadPage(refresh: Bool) async {
        guard !isLoading else { return }
        isLoading = true
        errorMessage = nil
        let targetPage = refresh ? 1 : nextPage
        do {
            let page = try await drive.list(path, page: targetPage, refresh: refresh)
            let items = page.content ?? []
            try Task.checkCancellation()
            var seen = refresh ? Set<String>() : Set(rawEntries.map(\.id))
            let added = items.filter { seen.insert($0.id).inserted }
            if refresh {
                rawEntries = added
                pageEnds = [added.count]
            } else {
                guard !added.isEmpty else {
                    total = rawEntries.count
                    throw DriveError("服务端未返回新项目，请刷新目录")
                }
                rawEntries.append(contentsOf: added)
                pageEnds.append(rawEntries.count)
            }
            total = page.total
            nextPage = targetPage + 1
            await MobileDatabase.shared.saveDirectory(siteID: drive.siteID, path: path, entries: rawEntries, total: total, nextPage: nextPage, pageEnds: pageEnds)
        } catch {
            if !Task.isCancelled {
                MobileDiagnostics.shared.error("Files", "List failed for \(path): \(error.localizedDescription)")
                if rawEntries.isEmpty { errorMessage = error.localizedDescription }
                else { showToast("刷新失败：\(error.localizedDescription)") }
            }
        }
        isLoading = false
    }

    private func runServerSearch(page: Int = 1) {
        let kw = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !kw.isEmpty, !isSearchingServer else { return }
        isSelecting = false
        selectedIDs.removeAll()
        isSearchingServer = true
        searchTask = Task { @MainActor in
            defer { if !Task.isCancelled { isSearchingServer = false } }
            do {
                let result = try await drive.search(parent: "/", keywords: kw, page: page)
                try Task.checkCancellation()
                guard kw == searchText.trimmingCharacters(in: .whitespacesAndNewlines) else { return }
                let merged = SearchResults(previous: serverSearchResults ?? [], page: page,
                                           received: result.items, total: result.total)
                nextSearchPage = merged.nextPage
                serverSearchResults = merged.items
            } catch {
                if !Task.isCancelled { showToast("云端搜索失败：\(error.localizedDescription)") }
            }
        }
    }

    private func openFile(_ entry: Entry) {
        if SharedCoreBridge.isAudioFileName(entry.name) {
            MobileAudioPlayerController.shared.playFromFolder(
                drive: drive,
                folderPath: path,
                entries: displayedEntries,
                startEntry: entry
            )
            return
        }
        if entry.video {
            playingVideo = entry
            return
        }
        if entry.photo {
            let folderPhotos = displayedEntries.filter { !$0.is_dir && $0.photo }
            var motion: [String: Entry] = [:]
            for candidate in rawEntries + (serverSearchResults ?? []) where candidate.liveMotion {
                motion[candidate.stem] = candidate
            }
            let records = folderPhotos.map { e in
                let mov = motion[e.stem]
                return PhotoAssetRecord(
                    id: "\(drive.siteID)::\(e.id)",
                    siteID: drive.siteID,
                    sourcePath: path,
                    remotePath: e.id,
                    parentDir: e.folder,
                    name: e.name,
                    size: e.size,
                    isVideo: false,
                    isLivePhoto: mov != nil,
                    takenAt: e.bestCaptureDate,
                    modified: e.modified,
                    sign: e.sign,
                    thumb: e.thumb,
                    pairedVideoPath: mov?.id,
                    pairedVideoSign: mov?.sign,
                    isFavorite: false,
                    exif: ExifInfo()
                )
            }
            let idx = folderPhotos.firstIndex(where: { $0.id == entry.id }) ?? 0
            photoLaunch = PhotoLaunch(items: records, index: idx)
            return
        }
        downloadForQuickLook(entry)
    }

    private func downloadForQuickLook(_ entry: Entry) {
        downloadTask?.cancel()
        downloadFileName = entry.name
        downloadProgress = 0.01
        downloadTask = Task {
            do {
                let url = try await drive.downloadToFile(entry: entry) { p in
                    Task { @MainActor in downloadProgress = p }
                }
                await MainActor.run {
                    downloadProgress = nil
                    quickLookItem = ShareItem(url: url)
                }
            } catch {
                if !Task.isCancelled {
                    await MainActor.run {
                        downloadProgress = nil
                        showToast("预览下载失败：\(error.localizedDescription)")
                    }
                }
            }
        }
    }

    private func downloadAndShare(_ entry: Entry) {
        downloadTask?.cancel()
        downloadFileName = entry.name
        downloadProgress = 0.01
        downloadTask = Task {
            do {
                let url = try await drive.downloadToFile(entry: entry) { p in
                    Task { @MainActor in downloadProgress = p }
                }
                await MainActor.run {
                    downloadProgress = nil
                    shareItem = ShareItem(url: url)
                }
            } catch {
                if !Task.isCancelled {
                    await MainActor.run {
                        downloadProgress = nil
                        showToast("下载失败：\(error.localizedDescription)")
                    }
                }
            }
        }
    }

    private func uploadLocalFiles(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        uploadStatusText = "准备上传 \(urls.count) 个文件..."
        Task {
            var ok = 0
            var failMsg: String?
            for (idx, url) in urls.enumerated() {
                await MainActor.run {
                    uploadStatusText = "正在上传 (\(idx + 1)/\(urls.count)) \(url.lastPathComponent)"
                }
                do {
                    try await drive.uploadFile(localURL: url, toDir: path) { _ in }
                    ok += 1
                } catch {
                    failMsg = error.localizedDescription
                    MobileDiagnostics.shared.error("Upload", "Failed uploading \(url.lastPathComponent): \(error.localizedDescription)")
                }
            }
            if ok > 0 { await invalidate([path], names: []) }
            await MainActor.run {
                uploadStatusText = nil
                if ok > 0 {
                    showToast(failMsg == nil ? "已上传 \(ok) 个文件" : "成功 \(ok) 个，部分失败：\(failMsg!)")
                } else if let failMsg {
                    showToast("上传失败：\(failMsg)")
                }
            }
            if ok > 0 {
                await loadPage(refresh: true)
            }
        }
    }

    private func setAsPhotoAlbum(_ dirPath: String) {
        albumRoot = dirPath
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        showToast("已将「\((dirPath as NSString).lastPathComponent)」设为时光相册")
    }

    private func showToast(_ msg: String) {
        toastMessage = msg
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.8) {
            if toastMessage == msg { toastMessage = nil }
        }
    }
}

// MARK: - Cloud Destination Folder Picker Sheet (for Copy / Move across drives!)

struct CloudFolderPickerSheet: View {
    let drive: Drive
    let title: String
    let initialPath: String
    let blockedSourceDirs: [String]
    let onSelect: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var currentPath: String
    @State private var folders: [Entry] = []
    @State private var isLoading = false
    @State private var errorText: String?
    @State private var showNewFolderAlert = false
    @State private var newFolderName = ""

    init(
        drive: Drive,
        title: String,
        initialPath: String,
        blockedSourceDirs: [String] = [],
        onSelect: @escaping (String) -> Void
    ) {
        self.drive = drive
        self.title = title
        self.initialPath = initialPath
        self.blockedSourceDirs = blockedSourceDirs
        self.onSelect = onSelect
        _currentPath = State(initialValue: initialPath)
    }

    private func isBlocked(_ candidate: String) -> Bool {
        blockedSourceDirs.contains { blocked in
            candidate == blocked || candidate.hasPrefix(blocked + "/")
        }
    }

    var body: some View {
        NavigationStack {
            List {
                Section("当前位置") {
                    Text(currentPath).font(.caption.monospaced())
                    if currentPath != "/" {
                        Button {
                            let parent = (currentPath as NSString).deletingLastPathComponent
                            currentPath = parent.isEmpty ? "/" : parent
                        } label: {
                            Label("返回上一级", systemImage: "arrow.up.left")
                        }
                    }
                    Button {
                        showNewFolderAlert = true
                    } label: {
                        Label("在此新建文件夹", systemImage: "folder.badge.plus")
                    }
                }
                Section("选择子目录或网盘") {
                    if isLoading {
                        HStack { ProgressView(); Text("正在加载目录...").foregroundStyle(.secondary) }
                    } else if let errorText {
                        Text(errorText).font(.caption).foregroundStyle(.red)
                    } else if folders.isEmpty {
                        Text("此目录下无子文件夹").font(.caption).foregroundStyle(.secondary)
                    } else {
                        ForEach(folders) { dir in
                            let blocked = isBlocked(dir.id)
                            Button {
                                if !blocked { currentPath = dir.id }
                            } label: {
                                Label(blocked ? "\(dir.name)（不可移入）" : dir.name, systemImage: "folder.fill")
                                    .foregroundStyle(blocked ? .secondary : .primary)
                            }
                            .disabled(blocked)
                        }
                    }
                }
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("选定此处") {
                        onSelect(currentPath)
                        dismiss()
                    }
                    .disabled(isBlocked(currentPath))
                }
            }
            .alert("新建文件夹", isPresented: $showNewFolderAlert) {
                TextField("文件夹名称", text: $newFolderName)
                Button("取消", role: .cancel) { newFolderName = "" }
                Button("创建") {
                    let name = newFolderName.trimmingCharacters(in: .whitespacesAndNewlines)
                    newFolderName = ""
                    guard !name.isEmpty else { return }
                    let target = currentPath == "/" ? "/\(name)" : "\(currentPath)/\(name)"
                    Task {
                        do {
                            try await drive.makeDirectory(path: target)
                            currentPath = target
                        } catch {
                            errorText = "新建文件夹失败：\(error.localizedDescription)"
                        }
                    }
                }
            }
            .task(id: currentPath) {
                isLoading = true
                errorText = nil
                do {
                    let page = try await drive.list(currentPath, page: 1, refresh: false)
                    folders = (page.content ?? []).filter(\.is_dir).sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
                } catch {
                    errorText = error.localizedDescription
                }
                isLoading = false
            }
        }
    }
}

// MARK: - Liquid Glass Grid Card & List Row Components

private struct FileGridCard: View {
    let entry: Entry
    let posterEntry: Entry?
    let drive: Drive
    let isAlbumRoot: Bool
    let allowFull: Bool
    let autoVideoThumb: Bool
    let budgetMB: Int
    let isSelecting: Bool
    let isSelected: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ZStack(alignment: .topTrailing) {
                Color.clear
                    .aspectRatio(1.38, contentMode: .fit)
                    .overlay { coverMedia }
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))

                if isSelecting {
                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                        .font(.title3)
                        .foregroundStyle(isSelected ? Color.accentColor : Color.white)
                        .background(Circle().fill(Color.black.opacity(0.35)))
                        .padding(8)
                }
            }

            VStack(alignment: .leading, spacing: 3) {
                Text(entry.name)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)

                HStack(spacing: 4) {
                    if entry.is_dir {
                        Text(isAlbumRoot ? "时光相册目录" : "文件夹")
                            .foregroundStyle(isAlbumRoot ? Color.accentColor : Color.secondary)
                    } else {
                        Text(formatByteCount(entry.size))
                            .foregroundStyle(.secondary)
                        if !entry.ext.isEmpty {
                            Text("· \(entry.ext.uppercased())")
                                .foregroundStyle(.secondary)
                        }
                    }
                    Spacer(minLength: 0)
                }
                .font(.caption2)
            }
            .padding(.horizontal, 4)
            .padding(.bottom, 2)
        }
        .padding(8)
        .liquidGlassCard(cornerRadius: 18)
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(isSelected ? Color.accentColor : Color.clear, lineWidth: 2)
        )
        .contentShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    @ViewBuilder
    private var coverMedia: some View {
        if entry.is_dir {
            ZStack {
                LinearGradient(
                    colors: [Color.blue.opacity(0.18), Color.cyan.opacity(0.10)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
                Image(systemName: isAlbumRoot ? "photo.stack.fill" : "folder.fill")
                    .font(.system(size: 40))
                    .foregroundStyle(
                        LinearGradient(colors: [Color.blue, Color.cyan], startPoint: .topLeading, endPoint: .bottomTrailing)
                    )
            }
        } else if let poster = posterEntry {
            // Strictly uses paired poster/thumb image — NEVER touches video stream!
            ZStack(alignment: .bottomTrailing) {
                RemoteThumbImage(item: poster, drive: drive, allowFull: true, budgetMB: budgetMB, contentMode: .fill)
                videoPlayBadge
            }
        } else if entry.video {
            ZStack(alignment: .bottomTrailing) {
                if autoVideoThumb {
                    RemoteThumbImage(item: entry, drive: drive, allowFull: allowFull, budgetMB: budgetMB, contentMode: .fill)
                } else {
                    ZStack {
                        Color.purple.opacity(0.14)
                        Image(systemName: "film.fill")
                            .font(.system(size: 32))
                            .foregroundStyle(.purple.opacity(0.85))
                    }
                }
                videoPlayBadge
            }
        } else if entry.photo {
            RemoteThumbImage(item: entry, drive: drive, allowFull: allowFull, budgetMB: budgetMB, contentMode: .fill)
        } else {
            ZStack {
                fileCategoryColor(entry.category).opacity(0.12)
                VStack(spacing: 6) {
                    Image(systemName: fileCategoryIcon(entry.category))
                        .font(.system(size: 32))
                        .foregroundStyle(fileCategoryColor(entry.category))
                    if !entry.ext.isEmpty {
                        Text(entry.ext.uppercased())
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(fileCategoryColor(entry.category))
                    }
                }
            }
        }
    }

    private var videoPlayBadge: some View {
        HStack(spacing: 3) {
            Image(systemName: "play.fill").font(.system(size: 9))
            Text("播放").font(.system(size: 10, weight: .semibold))
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 7)
        .padding(.vertical, 3.5)
        .background(Color.black.opacity(0.62), in: Capsule())
        .padding(7)
    }
}

private struct FileListRow: View {
    let entry: Entry
    let posterEntry: Entry?
    let drive: Drive
    let isAlbumRoot: Bool
    let allowFull: Bool
    let autoVideoThumb: Bool
    let budgetMB: Int
    let isSelecting: Bool
    let isSelected: Bool

    var body: some View {
        HStack(spacing: 12) {
            if isSelecting {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
            }

            Group {
                if entry.is_dir {
                    ZStack {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(Color.blue.opacity(0.14))
                        Image(systemName: isAlbumRoot ? "photo.stack.fill" : "folder.fill")
                            .font(.title3)
                            .foregroundStyle(.blue)
                    }
                } else if let poster = posterEntry {
                    // Strictly uses paired poster image — NEVER touches video stream!
                    RemoteThumbImage(item: poster, drive: drive, allowFull: true, budgetMB: budgetMB)
                } else if entry.photo || (entry.video && autoVideoThumb) {
                    RemoteThumbImage(item: entry, drive: drive, allowFull: allowFull, budgetMB: budgetMB)
                } else {
                    ZStack {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(fileCategoryColor(entry.category).opacity(0.14))
                        Image(systemName: fileCategoryIcon(entry.category))
                            .font(.title3)
                            .foregroundStyle(fileCategoryColor(entry.category))
                    }
                }
            }
            .frame(width: 52, height: 52)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))

            VStack(alignment: .leading, spacing: 3) {
                Text(entry.name)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                HStack(spacing: 6) {
                    Text(entry.is_dir ? (isAlbumRoot ? "时光相册目录" : "文件夹") : formatByteCount(entry.size))
                    if let mod = entry.modified, mod.count >= 10 {
                        Text("· \(String(mod.prefix(10)))")
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            Spacer(minLength: 4)
            Image(systemName: entry.is_dir ? "chevron.right" : (entry.video ? "play.circle.fill" : "ellipsis"))
                .font(entry.video ? .title3 : .caption)
                .foregroundStyle(entry.video ? Color.accentColor : Color.secondary)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .liquidGlassCard(cornerRadius: 16)
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(isSelected ? Color.accentColor : Color.clear, lineWidth: 1.5)
        )
    }
}

private struct FileDetailSheet: View {
    let entry: Entry
    let drive: Drive
    let onDownload: () -> Void
    let onCopyLink: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section("基本属性") {
                    LabeledContent("名称", value: entry.name)
                    LabeledContent("类型", value: entry.category.rawValue)
                    if !entry.is_dir {
                        LabeledContent("大小", value: formatByteCount(entry.size))
                    }
                    if let mod = entry.modified, !mod.isEmpty {
                        LabeledContent("修改时间", value: String(mod.prefix(19)).replacingOccurrences(of: "T", with: " "))
                    }
                    if let p = entry.provider, !p.isEmpty {
                        LabeledContent("存储驱动", value: p)
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Text("完整路径").font(.caption).foregroundStyle(.secondary)
                        Text(entry.id).font(.caption.monospaced()).textSelection(.enabled)
                    }
                }
                if !entry.is_dir {
                    Section("快捷操作") {
                        Button(action: onDownload) {
                            Label("下载并保存 / 共享", systemImage: "square.and.arrow.down")
                        }
                        Button(action: onCopyLink) {
                            Label("复制访问直链", systemImage: "link")
                        }
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .navigationTitle("文件详情")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }
}

private func fileCategoryIcon(_ cat: MobileFileCategory) -> String {
    switch cat {
    case .folder: return "folder.fill"
    case .video: return "film.fill"
    case .photo: return "photo.fill"
    case .audio: return "music.note"
    case .document: return "doc.text.fill"
    case .archive: return "archivebox.fill"
    case .other: return "doc.fill"
    }
}

private func fileCategoryColor(_ cat: MobileFileCategory) -> Color {
    switch cat {
    case .folder: return .blue
    case .video: return .purple
    case .photo: return .pink
    case .audio: return .orange
    case .document: return .teal
    case .archive: return .brown
    case .other: return .gray
    }
}
