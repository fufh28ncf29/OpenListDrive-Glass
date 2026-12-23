import AppKit
import AVKit
import OpenListCore
import OpenListSDK
import SwiftUI

/// Native Synology Photos-inspired Cloud Photos & Videos Timeline ("时光相册"):
/// ① Year / Month / Day Timeline with Right-Side Quick Year Scrubber
/// ② Folder Hierarchy View with Cover Tiles & Breadcrumbs
/// ③ Full EXIF & GPS Inspector Panel (64KB HTTP Range extracted, zero full-file scan downloads)
/// ④ Seamless Left/Right Lightbox Photo Gallery & Native Streaming Video Player (works over OpenList `crypt`!)
struct PhotosView: View {
    @Bindable var coordinator: AppCoordinator

    @ViewState private var albumWidth: CGFloat = 800
    @ViewState private var browseMode: PhotoBrowseMode = .timeline
    @ViewState private var granularity: PhotoTimelineGranularity = .day
    @ViewState private var mediaFilter: PhotoMediaFilter = .all
    @ViewState private var searchQuery: String = ""
    @ViewState private var currentFolderDir: String? = nil
    @ViewState private var showManageSourcesSheet: Bool = false
    @ViewState private var lightboxIndex: Int? = nil
    @ViewState private var lightboxList: [PhotoAsset] = []

    private var photoService: PhotoLibraryService { coordinator.photoLibrary }

    private var filteredAssets: [PhotoAsset] {
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if q.isEmpty && mediaFilter == .all { return photoService.assets }
        return photoService.assets.filter { a in
            switch mediaFilter {
            case .all: break
            case .photos: if a.mediaType != .photo && a.mediaType != .livePhoto { return false }
            case .videos: if a.mediaType != .video { return false }
            case .livePhotos: if a.mediaType != .livePhoto { return false }
            case .favorites: if !a.isFavorite { return false }
            }
            if !q.isEmpty {
                let hay = "\(a.name) \(a.parentDir) \(a.cameraSummary ?? "") \(a.lensModel ?? "") \(Self.yearString(a.takenAt))".lowercased()
                if !hay.contains(q) { return false }
            }
            return true
        }
    }

    private struct TimelineBucket: Identifiable {
        let id: String
        let title: String
        var indices: [Int]
    }

    private func timelineBuckets(_ assets: [PhotoAsset]) -> [TimelineBucket] {
        let cal = Calendar.current
        let unit: Calendar.Component
        switch granularity {
        case .day: unit = .day
        case .month: unit = .month
        case .year: unit = .year
        }
        var result: [TimelineBucket] = []
        var positions: [String: Int] = [:]
        var previous: DateInterval?
        var position = 0
        for (i, asset) in assets.enumerated() {
            // Consecutive shots share a calendar interval, even across DST.
            let date = asset.takenAt
            if let span = previous, date >= span.start && date < span.end {
                result[position].indices.append(i)
                continue
            }
            previous = cal.dateInterval(of: unit, for: date)
            let comps = cal.dateComponents([.year, .month, .day], from: date)
            let y = comps.year ?? 1970, m = comps.month ?? 1, d = comps.day ?? 1
            let key: String
            let title: String
            switch granularity {
            case .day:
                key = String(format: "%04d-%02d-%02d", y, m, d)
                title = "\(y)年\(m)月\(d)日"
            case .month:
                key = String(format: "%04d-%02d", y, m)
                title = "\(y)年\(m)月"
            case .year:
                key = String(y)
                title = "\(y)年"
            }
            if let existing = positions[key] {
                position = existing
            } else {
                position = result.count
                positions[key] = position
                result.append(TimelineBucket(id: key, title: title, indices: []))
            }
            result[position].indices.append(i)
        }
        return result
    }

    private struct FolderGroup: Identifiable {
        let id: String
        let title: String
        let path: String
        let cover: PhotoAsset?
        var count: Int
        var videoCount: Int
    }

    private func folderGroups(_ assets: [PhotoAsset]) -> [FolderGroup] {
        var groups: [String: FolderGroup] = [:]
        for a in assets {
            let dir = a.parentDir
            if groups[dir] == nil {
                groups[dir] = FolderGroup(id: dir,
                    title: dir == "/" ? "根目录" : OpenListPath.basename(of: dir),
                    path: dir, cover: a, count: 0, videoCount: 0)
            }
            groups[dir]?.count += 1
            if a.mediaType == .video { groups[dir]?.videoCount += 1 }
        }
        return groups.values.sorted { $0.path < $1.path }
    }

    var body: some View {
        let matches = filteredAssets
        VStack(spacing: 0) {
            headerBar(count: matches.count)
                .padding(.horizontal, 18)
                .padding(.top, 14)
                .padding(.bottom, 10)

            if photoService.isScanning {
                scanBanner
                    .padding(.horizontal, 18)
                    .padding(.bottom, 8)
            }

            Divider().opacity(0.4)

            if photoService.sources.isEmpty {
                emptyOnboardingView
            } else if matches.isEmpty {
                emptyFilteredView
            } else if browseMode == .timeline {
                timelineContent(matches)
            } else {
                folderContent(matches)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width in
            albumWidth = max(1, width - 36)
        }
        .task(id: coordinator.selectedSiteID) {
            await photoService.reload(siteID: coordinator.selectedSiteID)
        }
        .sheet(isPresented: $showManageSourcesSheet) {
            PhotoSourcesSheet(coordinator: coordinator)
        }
        .sheet(isPresented: Binding(
            get: { lightboxIndex != nil },
            set: { if !$0 { lightboxIndex = nil; lightboxList = [] } }
        )) {
            if let idx = lightboxIndex, !lightboxList.isEmpty {
                PhotoLightboxSheet(
                    coordinator: coordinator,
                    assets: lightboxList,
                    initialIndex: min(max(0, idx), lightboxList.count - 1)
                )
            }
        }
    }

    // MARK: - Top Header & Filters

    private func headerBar(count: Int) -> some View {
        VStack(spacing: 10) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 8) {
                        Text("时光相册")
                            .font(.title2.weight(.bold))
                        StatusBadge("\(count) 项", color: .accentColor)
                        if !photoService.sources.isEmpty {
                            Text("· \(photoService.sources.count) 个相册目录")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Text("直连 OpenList 加密/普通网盘 · 64KB Range 省流解析 EXIF · 本地缩略图缓存")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                Picker("模式", selection: $browseMode) {
                    ForEach(PhotoBrowseMode.allCases) { m in
                        Text(m.rawValue).tag(m)
                    }
                }
                .pickerStyle(.segmented)
                .frame(width: 152)

                if browseMode == .timeline {
                    Picker("粒度", selection: $granularity) {
                        ForEach(PhotoTimelineGranularity.allCases) { g in
                            Text(g.rawValue).tag(g)
                        }
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 156)
                }

                Button {
                    if photoService.isScanning {
                        photoService.stopScanning()
                    } else if let siteID = coordinator.selectedSiteID, let client = coordinator.activeOpenListClient(for: siteID) {
                        photoService.startScanAll(siteID: siteID, client: client)
                    }
                } label: {
                    Label(photoService.isScanning ? "停止扫描" : "增量扫描", systemImage: photoService.isScanning ? "stop.circle.fill" : "arrow.triangle.2.circlepath")
                }
                .disabled(photoService.sources.isEmpty && !photoService.isScanning)

                Button {
                    showManageSourcesSheet = true
                } label: {
                    Label("管理相册目录", systemImage: "folder.badge.plus")
                }
                .buttonStyle(.borderedProminent)
            }

            HStack(spacing: 8) {
                ForEach(PhotoMediaFilter.allCases) { f in
                    Button {
                        mediaFilter = f
                    } label: {
                        Text(f.rawValue)
                            .font(.callout.weight(mediaFilter == f ? .semibold : .regular))
                            .padding(.horizontal, 14)
                            .padding(.vertical, 7)
                            .background(
                                mediaFilter == f ? Color.accentColor.opacity(0.18) : Color.secondary.opacity(0.08),
                                in: Capsule()
                            )
                            .contentShape(Capsule())
                            .foregroundStyle(mediaFilter == f ? Color.accentColor : Color.primary)
                    }
                    .buttonStyle(.plain)
                }

                Spacer()

                AlbumSearchField(query: $searchQuery)
            }
        }
    }

    private var scanBanner: some View {
        HStack(spacing: 10) {
            ProgressView().controlSize(.small)
            Text(photoService.scanProgressText)
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
            Spacer()
            if photoService.totalCandidateCount > 0 {
                ProgressView(value: Double(photoService.scannedCount), total: Double(max(1, photoService.totalCandidateCount)))
                    .frame(width: 160)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .adaptiveGlassSurface(cornerRadius: 10)
    }

    // MARK: - ① Timeline View with Right-Side Year Scrubber

    private func photoRows(_ assets: [PhotoAsset], indices: [Int]? = nil, open: @escaping (PhotoAsset) -> Void) -> some View {
        let density = max(1, Int((albumWidth / 172).rounded()))
        let size = indices?.count ?? assets.count
        let count = (size + density - 1) / density
        return LazyVStack(alignment: .leading, spacing: 3) {
            ForEach(0..<count, id: \.self) { row in
                let start = row * density
                let items = (start..<min(size, start + density)).map { assets[indices?[$0] ?? $0] }
                PhotoStrip(items: items, width: albumWidth, density: density, coordinator: coordinator, open: open)
                    .id(items.first?.id)
            }
        }
    }

    private func timelineContent(_ matches: [PhotoAsset]) -> some View {
        let buckets = timelineBuckets(matches)
        return ScrollViewReader { proxy in
            ZStack(alignment: .trailing) {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 18, pinnedViews: [.sectionHeaders]) {
                        ForEach(buckets) { bucket in
                            Section {
                                photoRows(matches, indices: bucket.indices) { asset in
                                    openLightbox(asset: asset, in: matches)
                                }
                                .padding(.horizontal, 18)

                            } header: {
                                HStack(spacing: 8) {
                                    Text(bucket.title)
                                        .font(.headline.weight(.semibold))
                                    Text("\(bucket.indices.count) 项")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                    Spacer()
                                }
                                .padding(.horizontal, 18)
                                .padding(.vertical, 7)
                                .background(.regularMaterial)
                                .anchorPreference(key: PhotoSectionBounds.self, value: .bounds) { [bucket.id: $0] }
                            }
                            .id(bucket.id)
                        }
                    }
                    .padding(.vertical, 12)
                }

                .overlayPreferenceValue(PhotoSectionBounds.self) { anchors in
                    if buckets.count > 1 {
                        PhotoDateRail(dates: buckets.map(\.id), bounds: anchors, proxy: proxy)
                            .padding(.vertical, 12).padding(.trailing, 8)
                    }
                }
            }
        }
    }

    // MARK: - ② Folder View with Cover Tiles & Drill-Down

    private func folderContent(_ matches: [PhotoAsset]) -> some View {
        VStack(spacing: 0) {
            if let dir = currentFolderDir {
                HStack(spacing: 8) {
                    Button {
                        currentFolderDir = nil
                    } label: {
                        Label("全部相册文件夹", systemImage: "chevron.left")
                    }
                    Text("/")
                        .foregroundStyle(.secondary)
                    Text(dir)
                        .font(.callout.weight(.medium))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 8)
                .background(.quaternary.opacity(0.25))

                let items = matches.filter { $0.parentDir == dir }
                ScrollView {
                    photoRows(items) { asset in
                        openLightbox(asset: asset, in: items)
                    }
                    .padding(18)
                }
            } else {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 210, maximum: 260), spacing: 14)], spacing: 14) {
                        ForEach(folderGroups(matches)) { group in
                            Button {
                                currentFolderDir = group.path
                            } label: {
                                VStack(alignment: .leading, spacing: 8) {
                                    ZStack(alignment: .bottomTrailing) {
                                        if let cover = group.cover {
                                            PhotoThumbImageView(
                                                asset: cover,
                                                photoService: photoService,
                                                client: coordinator.activeOpenListClient(for: cover.siteID)
                                            )
                                            .frame(height: 146)
                                            .clipped()
                                        } else {
                                            Rectangle()
                                                .fill(Color.secondary.opacity(0.14))
                                                .frame(height: 146)
                                                .overlay { Image(systemName: "folder.fill").font(.largeTitle).foregroundStyle(.secondary) }
                                        }

                                        HStack(spacing: 4) {
                                            Image(systemName: "photo.stack")
                                            Text("\(group.count)")
                                            if group.videoCount > 0 {
                                                Text("· \(group.videoCount) 视频")
                                            }
                                        }
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(.white)
                                        .padding(.horizontal, 7)
                                        .padding(.vertical, 3)
                                        .background(.black.opacity(0.65), in: Capsule())
                                        .padding(8)
                                    }
                                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))

                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(group.title)
                                            .font(.callout.weight(.semibold))
                                            .lineLimit(1)
                                        Text(group.path)
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                    }
                                }
                                .padding(10)
                                .adaptiveGlassSurface(cornerRadius: 14)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(18)
                }
            }
        }
    }

    private var emptyOnboardingView: some View {
        VStack(spacing: 14) {
            Image(systemName: "photo.on.rectangle.angled")
                .font(.system(size: 52))
                .foregroundStyle(Color.accentColor.opacity(0.85))
            Text("欢迎使用 OpenList Drive 时光相册")
                .font(.title2.weight(.semibold))
            Text("添加你在 OpenList 中挂载的加密（crypt）或普通网盘照片目录（例如群晖 Cloud Sync 同步至移动云盘的目录），即可按年/月/日时间轴、文件夹与 EXIF 信息流畅浏览全部照片与视频。")
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 520)
            Button {
                showManageSourcesSheet = true
            } label: {
                Label("添加第一个相册目录", systemImage: "folder.badge.plus")
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(32)
    }

    private var emptyFilteredView: some View {
        ContentUnavailableView(
            "没有匹配的照片或视频",
            systemImage: "photo.badge.magnifyingglass",
            description: Text("请调整筛选条件、清空搜索关键词，或点击右上角「增量扫描」同步最新上传的媒体。")
        )
    }

    private func openLightbox(asset: PhotoAsset, in list: [PhotoAsset]) {
        lightboxList = list
        lightboxIndex = list.firstIndex(where: { $0.id == asset.id }) ?? 0
    }

    private static func yearString(_ date: Date) -> String {
        String(Calendar.current.component(.year, from: date))
    }
}

private struct AlbumSearchField: View {
    @Binding var query: String
    @ViewState private var draft = ""

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
            TextField("搜索文件名、相机型号、年份、目录…", text: $draft)
                .textFieldStyle(.plain)
            if !draft.isEmpty {
                Button { draft = "" } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .frame(width: 260)
        .background(.quaternary.opacity(0.5), in: Capsule())
        .onAppear { draft = query }
        .task(id: draft) {
            if !draft.isEmpty { try? await Task.sleep(for: .milliseconds(160)) }
            if !Task.isCancelled && query != draft { query = draft }
        }
    }
}

// MARK: - Thumbnail Tile & Image Loader

private struct PhotoStrip: View {
    let items: [PhotoAsset]
    let width: CGFloat
    let density: Int
    let coordinator: AppCoordinator
    let open: (PhotoAsset) -> Void
    @ViewState private var measured: [String: CGFloat] = [:]

    private func aspect(_ asset: PhotoAsset) -> CGFloat {
        let fallback = asset.width > 0 && asset.height > 0 ? CGFloat(asset.width) / CGFloat(asset.height) : 1
        return min(2.5, max(0.42, measured[asset.thumbCacheKey] ?? fallback))
    }

    var body: some View {
        let available = max(1, width - 3 * CGFloat(items.count - 1))
        let fitted = available / max(0.1, items.map(aspect).reduce(0, +))
        let height = items.count < density ? min(fitted, width * 1.28 / CGFloat(density)) : fitted
        HStack(spacing: 3) {
            ForEach(items) { asset in
                PhotoGridTile(
                    asset: asset,
                    photoService: coordinator.photoLibrary,
                    client: coordinator.activeOpenListClient(for: asset.siteID),
                    onRatio: { ratio in
                        if abs(ratio - 1) > 0.02 || asset.width == 0 {
                            measured[asset.thumbCacheKey] = ratio
                        }
                    },
                    onOpen: { open(asset) },
                    onToggleFavorite: { Task { await coordinator.photoLibrary.toggleFavorite(asset) } }
                )
                .frame(width: height * aspect(asset), height: height)
                .clipped()
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct PhotoThumbImageView: View {
    let asset: PhotoAsset
    let photoService: PhotoLibraryService
    let client: OpenListClient?
    var onRatio: ((CGFloat) -> Void)? = nil
    @ViewState private var image: NSImage?

    var body: some View {
        ZStack {
            Rectangle().fill(Color.secondary.opacity(0.12))
            if let image {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                Image(systemName: asset.mediaType.symbolName)
                    .font(.title2)
                    .foregroundStyle(.secondary.opacity(0.7))
            }
        }
        .task(id: asset.thumbCacheKey) {
            image = nil
            if let hit = photoService.cachedThumbnail(for: asset) {
                image = hit
            } else {
                let thumb = await photoService.loadThumbnail(for: asset, client: client)
                guard !Task.isCancelled else { return }
                image = thumb
            }
            if let size = image?.size, size.width > 0, size.height > 0 {
                onRatio?(size.width / size.height)
            }
        }
    }
}

private struct PhotoGridTile: View {
    let asset: PhotoAsset
    let photoService: PhotoLibraryService
    let client: OpenListClient?
    let onRatio: (CGFloat) -> Void
    let onOpen: () -> Void
    let onToggleFavorite: () -> Void
    @ViewState private var hovering = false

    var body: some View {
        ZStack(alignment: .bottomLeading) {
            PhotoThumbImageView(asset: asset, photoService: photoService, client: client, onRatio: onRatio)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipped()

            // Top-right Favorite & Media Type Badges
            VStack {
                HStack {
                    if asset.mediaType == .livePhoto {
                        Label("实况", systemImage: "livephoto")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(.black.opacity(0.6), in: Capsule())
                    } else if asset.mediaType == .video {
                        Label("视频", systemImage: "play.fill")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(.black.opacity(0.65), in: Capsule())
                    }
                    Spacer()
                    if asset.isFavorite || hovering {
                        Button(action: onToggleFavorite) {
                            Image(systemName: asset.isFavorite ? "heart.fill" : "heart")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(asset.isFavorite ? .red : .white)
                                .padding(5)
                                .background(.black.opacity(0.45), in: Circle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(7)
                Spacer()
            }

            if hovering {
                HStack {
                    Text(asset.name)
                        .font(.caption2)
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    Spacer()
                }
                .padding(.horizontal, 7)
                .padding(.vertical, 4)
                .background(.linearGradient(colors: [.clear, .black.opacity(0.75)], startPoint: .top, endPoint: .bottom))
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 2, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 2, style: .continuous)
                .strokeBorder(hovering ? Color.accentColor : Color.primary.opacity(0.08), lineWidth: hovering ? 2 : 0.7)
        }
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .onTapGesture(perform: onOpen)
    }
}

// MARK: - ③ & ④ Immersive Lightbox (Left/Right Gallery + Streaming Video + Full EXIF Inspector)

private struct PhotoLightboxSheet: View {
    @Bindable var coordinator: AppCoordinator
    let assets: [PhotoAsset]
    @ViewState private var currentIndex: Int
    @ViewState private var showInspector: Bool = true
    @ViewState private var fullImage: NSImage?
    @ViewState private var isLoadingMedia: Bool = false
    @ViewState private var player: AVPlayer?
    @ViewState private var zoomScale: CGFloat = 1.0
    @ViewState private var panOffset: CGSize = .zero
    @Environment(\.dismiss) private var dismiss

    init(coordinator: AppCoordinator, assets: [PhotoAsset], initialIndex: Int) {
        self.coordinator = coordinator
        self.assets = assets
        self._currentIndex = ViewState(initialValue: initialIndex)
    }

    private var current: PhotoAsset {
        assets[min(max(0, currentIndex), assets.count - 1)]
    }

    private func darkOverlayButton(_ symbol: String, tint: Color = .white, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 30, height: 28)
                .background(Color.white.opacity(0.18), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
        .buttonStyle(.plain)
        .help(help)
    }

    var body: some View {
        HStack(spacing: 0) {
            // Left: Dark Theater Canvas
            ZStack {
                Color.black.ignoresSafeArea()

                if current.mediaType == .video || player != nil {
                    if let player {
                        NativeFullscreenAVPlayerView(player: player)
                    } else {
                        ProgressView("正在缓冲加密云端视频流…").tint(.white).foregroundStyle(.white)
                    }
                } else {
                    if let img = fullImage ?? coordinator.photoLibrary.cachedThumbnail(for: current) {
                        ZoomableMacImageView(
                            image: img,
                            zoomScale: $zoomScale,
                            panOffset: $panOffset,
                            onSwipePrevious: currentIndex > 0 ? { step(-1) } : nil,
                            onSwipeNext: currentIndex + 1 < assets.count ? { step(1) } : nil
                        )
                            .padding(16)
                    } else {
                        ProgressView("正在从云端解密加载原图…").tint(.white).foregroundStyle(.white)
                    }
                    if isLoadingMedia {
                        VStack {
                            Spacer()
                            HStack(spacing: 6) {
                                ProgressView().controlSize(.small).tint(.white)
                                Text("正在加载高清原图…").font(.caption).foregroundStyle(.white)
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(.black.opacity(0.65), in: Capsule())
                            .padding(.bottom, 16)
                        }
                    }
                }

                // Top Overlay Controls (Fixed white-on-white blank buttons: crisp dark translucent controls!)
                VStack {
                    HStack(spacing: 8) {
                        Text("\(currentIndex + 1) / \(assets.count)")
                            .font(.caption.monospacedDigit().weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(Color.white.opacity(0.15), in: Capsule())
                        Text(current.name)
                            .font(.callout.weight(.medium))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                        Spacer()

                        if let paired = current.pairedVideoPath {
                            darkOverlayButton("livephoto", tint: player == nil ? .white : .yellow, help: "播放或停止实况照片") {
                                Task { await playPairedLiveVideo(path: paired) }
                            }
                        }
                        if current.mediaType != .video {
                            darkOverlayButton("minus.magnifyingglass", help: "缩小图片") {
                                withAnimation(.easeOut(duration: 0.15)) {
                                    zoomScale = max(1.0, zoomScale - 0.5)
                                    if zoomScale <= 1.01 { panOffset = .zero }
                                }
                            }
                            .disabled(zoomScale <= 1.01)
                            .opacity(zoomScale <= 1.01 ? 0.4 : 1.0)

                            Button {
                                withAnimation(.easeOut(duration: 0.15)) {
                                    zoomScale = 1.0
                                    panOffset = .zero
                                }
                            } label: {
                                Text("\(Int((zoomScale * 100).rounded()))%")
                                    .font(.caption.monospacedDigit().weight(.semibold))
                                    .foregroundStyle(.white)
                                    .frame(minWidth: 44, minHeight: 28)
                                    .background(Color.white.opacity(0.18), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                            }
                            .buttonStyle(.plain)
                            .help("重置缩放为 100%")

                            darkOverlayButton("plus.magnifyingglass", help: "放大图片") {
                                withAnimation(.easeOut(duration: 0.15)) {
                                    zoomScale = min(6.0, zoomScale + 0.5)
                                }
                            }
                        } else if BundledMediaTools.mpvURL != nil {
                            Button {
                                guard let client = coordinator.activeOpenListClient(for: current.siteID) else { return }
                                let itemPath = current.remotePath
                                let itemName = current.name
                                player?.pause()
                                Task {
                                    let sign = (try? await client.getItem(path: itemPath))?.sign ?? ""
                                    if let url = client.proxyStreamURL(for: itemPath, sign: sign) {
                                        BundledMediaTools.launchMpv(streamURL: url, title: itemName)
                                    }
                                }
                            } label: {
                                Label("mpv 全屏播放", systemImage: "film.stack")
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 10)
                                    .frame(height: 28)
                                    .background(Color.white.opacity(0.18), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                            }
                            .buttonStyle(.plain)
                        }

                        let isFav = coordinator.photoLibrary.assets.first(where: { $0.id == current.id })?.isFavorite ?? current.isFavorite
                        darkOverlayButton(isFav ? "heart.fill" : "heart", tint: isFav ? .red : .white, help: isFav ? "取消收藏" : "收藏") {
                            Task { await coordinator.photoLibrary.toggleFavorite(current) }
                        }

                        Button {
                            Task { await coordinator.downloadItemsBatch([current.toRemoteFileItem()]) }
                        } label: {
                            Label("下载原文件", systemImage: "arrow.down.circle")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 10)
                                .frame(height: 28)
                                .background(Color.white.opacity(0.18), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .help("下载原文件到默认下载目录")

                        darkOverlayButton(showInspector ? "info.circle.fill" : "info.circle", help: "显示/隐藏 EXIF 信息面板") {
                            showInspector.toggle()
                        }

                        darkOverlayButton("xmark", help: "关闭预览 (Esc)") {
                            dismiss()
                        }
                        .keyboardShortcut(.cancelAction)
                    }
                    .padding(14)
                    .background(.linearGradient(colors: [.black.opacity(0.82), .clear], startPoint: .top, endPoint: .bottom))
                    Spacer()
                }

                // Prev / Next Navigation Chevrons
                HStack {
                    Button { step(-1) } label: {
                        Image(systemName: "chevron.left")
                            .font(.title2.weight(.bold))
                            .foregroundStyle(.white)
                            .padding(12)
                            .background(.black.opacity(0.55), in: Circle())
                    }
                    .buttonStyle(.plain)
                    .disabled(currentIndex <= 0)
                    .opacity(currentIndex > 0 ? 1 : 0.25)
                    .padding(.leading, 14)

                    Spacer()

                    Button { step(1) } label: {
                        Image(systemName: "chevron.right")
                            .font(.title2.weight(.bold))
                            .foregroundStyle(.white)
                            .padding(12)
                            .background(.black.opacity(0.55), in: Circle())
                    }
                    .buttonStyle(.plain)
                    .disabled(currentIndex >= assets.count - 1)
                    .opacity(currentIndex < assets.count - 1 ? 1 : 0.25)
                    .padding(.trailing, 14)
                }
            }
            .frame(minWidth: 680, minHeight: 560)

            // Right: EXIF & GPS Inspector Panel
            if showInspector {
                Divider()
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        Text("媒体与 EXIF 信息")
                            .font(.headline)

                        GroupBox("拍摄与文件") {
                            VStack(alignment: .leading, spacing: 6) {
                                exifRow("拍摄时间", Formatters.dateTime(current.takenAt))
                                exifRow("类型", current.mediaType.displayName)
                                exifRow("大小", Formatters.byteCount(current.size))
                                if let res = current.resolutionText { exifRow("分辨率", res) }
                                exifRow("云盘路径", current.remotePath)
                                if let prov = current.provider, !prov.isEmpty { exifRow("存储驱动", prov) }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(4)
                        }

                        if current.cameraSummary != nil || current.lensModel != nil || current.exposureSummary != nil {
                            GroupBox("相机与拍摄参数") {
                                VStack(alignment: .leading, spacing: 6) {
                                    if let cam = current.cameraSummary { exifRow("设备", cam) }
                                    if let lens = current.lensModel { exifRow("镜头", lens) }
                                    if let exp = current.exposureSummary { exifRow("参数", exp) }
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(4)
                            }
                        }

                        if let lat = current.gpsLatitude, let lon = current.gpsLongitude {
                            GroupBox("拍摄地点 (GPS)") {
                                VStack(alignment: .leading, spacing: 8) {
                                    exifRow("坐标", String(format: "%.5f, %.5f", lat, lon))
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(4)
                            }
                        }

                        if let paired = current.pairedVideoPath {
                            GroupBox("实况照片 (Live Photo)") {
                                VStack(alignment: .leading, spacing: 6) {
                                    Text("已自动配对动态视频：\(OpenListPath.basename(of: paired))")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                    Button {
                                        Task { await playPairedLiveVideo(path: paired) }
                                    } label: {
                                        Label("播放实况动态", systemImage: "livephoto.play")
                                    }
                                    .controlSize(.small)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(4)
                            }
                        }
                    }
                    .padding(16)
                }
                .frame(width: 280)
                .background(.windowBackground)
            }
        }
        .frame(minWidth: 980, minHeight: 640)
        .onKeyPress(.leftArrow) { step(-1); return .handled }
        .onKeyPress(.rightArrow) { step(1); return .handled }
        .onKeyPress("+") { if current.mediaType != .video { zoomScale = min(6.0, zoomScale + 0.5) }; return .handled }
        .onKeyPress("=") { if current.mediaType != .video { zoomScale = min(6.0, zoomScale + 0.5) }; return .handled }
        .onKeyPress("-") { if current.mediaType != .video { zoomScale = max(1.0, zoomScale - 0.5); if zoomScale <= 1.01 { panOffset = .zero } }; return .handled }
        .onKeyPress("0") { if current.mediaType != .video { zoomScale = 1.0; panOffset = .zero }; return .handled }
        .onKeyPress(.escape) { dismiss(); return .handled }
        .onReceive(NotificationCenter.default.publisher(for: AVPlayerItem.didPlayToEndTimeNotification)) { event in
            if let ended = event.object as? AVPlayerItem, ended === player?.currentItem, current.mediaType != .video {
                player = nil
            }
        }
        .task(id: currentIndex) {
            await loadCurrentMedia()
        }
        .onDisappear {
            player?.pause()
            player = nil
        }
    }

    private func exifRow(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(label).font(.caption2).foregroundStyle(.secondary)
            Text(value).font(.caption).textSelection(.enabled)
        }
    }

    private func step(_ delta: Int) {
        let next = currentIndex + delta
        guard next >= 0 && next < assets.count else { return }
        player?.pause()
        player = nil
        fullImage = nil
        zoomScale = 1.0
        panOffset = .zero
        currentIndex = next
    }

    private func loadCurrentMedia() async {
        player?.pause()
        player = nil
        fullImage = nil
        zoomScale = 1.0
        guard let client = coordinator.activeOpenListClient(for: current.siteID) else { return }

        if current.mediaType == .video {
            if let item = try? await client.getItem(path: current.remotePath),
               let url = try? await client.buildProxyStreamURL(remotePath: item.path, sign: item.sign) {
                let p = AVPlayer(url: url)
                player = p
                p.play()
            }
            return
        }

        isLoadingMedia = true
        defer { isLoadingMedia = false }
        let target = current
        if let item = try? await client.getItem(path: target.remotePath),
           let url = try? await client.buildProxyStreamURL(remotePath: item.path, sign: item.sign),
           let cg = try? await MediaCoverCache.loadImageThumbnail(from: url, maxPixels: 4096, maxBytes: 64 * 1024 * 1024),
           !Task.isCancelled, current.id == target.id {
            fullImage = NSImage(cgImage: cg, size: .zero)
        } else if !Task.isCancelled, current.id == target.id {
            let thumb = await coordinator.photoLibrary.loadThumbnail(for: target, client: client)
            if !Task.isCancelled, current.id == target.id { fullImage = thumb }
        }
    }

    private func playPairedLiveVideo(path: String) async {
        if let playing = player { playing.pause(); player = nil; return }
        let id = current.id
        guard let client = coordinator.activeOpenListClient(for: current.siteID),
              let item = try? await client.getItem(path: path),
              let url = try? await client.buildProxyStreamURL(remotePath: item.path, sign: item.sign),
              current.id == id, current.pairedVideoPath == path, !Task.isCancelled else { return }
        let p = AVPlayer(url: url)
        player = p
        p.play()
    }
}

// MARK: - Manage Photo Sources Sheet (Pick Configured Cloud Drives / Subdirectories)

private struct PhotoSourcesSheet: View {
    @Bindable var coordinator: AppCoordinator
    @ViewState private var selectedDriveMount: String = "/"
    @ViewState private var subPath: String = ""
    @ViewState private var customTitle: String = ""
    @Environment(\.dismiss) private var dismiss

    private var availableMounts: [String] {
        guard let siteID = coordinator.selectedSiteID else { return ["/"] }
        let mounts = (coordinator.storagesBySite[siteID] ?? []).filter { !$0.disabled }.map(\.mountPath)
        return mounts.isEmpty ? ["/"] : mounts
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("管理云端相册目录")
                .font(.title2.weight(.bold))
            Text("选择一个或多个 OpenList 网盘目录（支持 OpenList 原生 crypt 加密挂载目录）。扫描过程仅按 64KB Range 读取照片 EXIF，不下载完整原图。")
                .font(.callout)
                .foregroundStyle(.secondary)

            GroupBox("添加新相册源") {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("网盘挂载点").frame(width: 82, alignment: .leading)
                        Picker("", selection: $selectedDriveMount) {
                            ForEach(availableMounts, id: \.self) { m in
                                Text(m).tag(m)
                            }
                        }
                        .labelsHidden()
                    }
                    HStack {
                        Text("子目录路径").frame(width: 82, alignment: .leading)
                        TextField("可选，如 Photos/2026 或 留空表示整个挂载点", text: $subPath)
                    }
                    HStack {
                        Text("相册名称").frame(width: 82, alignment: .leading)
                        TextField("可选显示名称（如 群晖备份相册）", text: $customTitle)
                    }
                    HStack {
                        Spacer()
                        Button("添加并立即扫描") {
                            guard let siteID = coordinator.selectedSiteID else { return }
                            let trimmedSub = subPath.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
                            let full = trimmedSub.isEmpty ? selectedDriveMount : OpenListPath.joining(selectedDriveMount, trimmedSub)
                            let title = customTitle.trimmingCharacters(in: .whitespacesAndNewlines)
                            let client = coordinator.activeOpenListClient(for: siteID)
                            Task {
                                await coordinator.photoLibrary.addSource(
                                    siteID: siteID,
                                    remotePath: full,
                                    title: title.isEmpty ? nil : title,
                                    client: client
                                )
                                subPath = ""
                                customTitle = ""
                            }
                        }
                        .buttonStyle(.borderedProminent)
                    }
                }
                .padding(6)
            }

            GroupBox("已配置的相册源 (\(coordinator.photoLibrary.sources.count))") {
                if coordinator.photoLibrary.sources.isEmpty {
                    Text("尚未添加任何相册目录。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    ScrollView {
                        VStack(spacing: 8) {
                            ForEach(coordinator.photoLibrary.sources) { src in
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(src.title).font(.callout.weight(.semibold))
                                        Text("\(src.remotePath) · \(src.assetCount) 项\(src.lastScannedAt.map { " · 上次扫描 " + Formatters.dateTime($0) } ?? "")")
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Button("扫描") {
                                        if let client = coordinator.activeOpenListClient(for: src.siteID) {
                                            coordinator.photoLibrary.startIncrementalScan(source: src, client: client)
                                        }
                                    }
                                    .controlSize(.small)
                                    Button("移除", role: .destructive) {
                                        Task { await coordinator.photoLibrary.removeSource(src) }
                                    }
                                    .controlSize(.small)
                                }
                                Divider()
                            }
                        }
                        .padding(6)
                    }
                    .frame(maxHeight: 180)
                }
            }

            HStack {
                Spacer()
                Button("完成") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(22)
        .frame(width: 580)
        .onAppear {
            if let first = availableMounts.first { selectedDriveMount = first }
        }
    }
}

private struct PhotoSectionBounds: PreferenceKey {
    static var defaultValue: [String: Anchor<CGRect>] { [:] }
    static func reduce(value: inout [String: Anchor<CGRect>], nextValue: () -> [String: Anchor<CGRect>]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}

private struct PhotoDateRail: View {
    let dates: [String]
    let bounds: [String: Anchor<CGRect>]
    let proxy: ScrollViewProxy
    @SwiftUI.State private var start: Int?
    @SwiftUI.State private var focus: Int?

    private func label(_ date: String) -> String {
        let parts = date.split(separator: "-")
        if date.hasPrefix("0000") { return "未知日期" }
        guard parts.count > 1 else { return date + "年" }
        return "\(parts[0])年\(Int(parts[1]) ?? 1)月"
    }

    private func ticks(_ travel: CGFloat) -> [Int] {
        var result: [Int] = []
        for i in dates.indices {
            if let last = result.last, dates[i].prefix(4) == dates[last].prefix(4) ||
                CGFloat(i - last) * travel < 34 * CGFloat(dates.count - 1) { continue }
            result.append(i)
        }
        return result
    }

    var body: some View {
        GeometryReader { geo in
            let travel = max(1, geo.size.height - 44)
            let first = bounds.filter { geo[$0.value].maxY > 0 }.max { $0.key < $1.key }?.key
            let current = first.flatMap { dates.firstIndex(of: $0) } ?? 0
            let index = min(focus ?? current, dates.count - 1)
            let unit = travel / CGFloat(max(1, dates.count - 1))
            let y = CGFloat(index) * unit + 22
            ZStack {
                if focus != nil {
                    ForEach(ticks(travel), id: \.self) { i in
                        if abs(i - index) > 0 && CGFloat(abs(i-index))*unit > 36 {
                            Text(String(dates[i].prefix(4))).font(.caption.monospacedDigit())
                                .padding(.horizontal, 9).padding(.vertical, 4)
                                .background(.regularMaterial, in: Capsule())
                                .position(x: geo.size.width - 76, y: CGFloat(i)*unit+22)
                        }
                    }
                    Text(label(dates[index])).font(.subheadline.weight(.semibold)).fixedSize()
                        .padding(.horizontal, 14).padding(.vertical, 9)
                        .background(.thickMaterial, in: Capsule()).shadow(color: .black.opacity(0.12), radius: 3)
                        .position(x: geo.size.width - 104, y: y)
                }
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 13, weight: .semibold))
                    .frame(width: 32, height: 42).background(.regularMaterial, in: Capsule())
                    .shadow(color: .black.opacity(0.16), radius: 3, y: 1)
                    .frame(width: 44, height: 44).contentShape(Rectangle())
                    .accessibilityLabel("时间轴").accessibilityValue(label(dates[index]))
                    .accessibilityAdjustableAction { direction in
                        let i = min(dates.count - 1, max(0, index + (direction == .increment ? 1 : -1)))
                        proxy.scrollTo(dates[i], anchor: .top)
                    }
                    .highPriorityGesture(DragGesture(minimumDistance: 0, coordinateSpace: .global)
                        .onChanged { value in
                            if start == nil { start = current }
                            let offset = Int((value.translation.height / unit).rounded())
                            let i = min(dates.count - 1, max(0, (start ?? current) + offset))
                            if focus != i {
                                focus = i
                                proxy.scrollTo(dates[i], anchor: .top)
                            }
                        }.onEnded { _ in start = nil; focus = nil })
                    .position(x: geo.size.width - 22, y: y)
            }
        }
    }
}
