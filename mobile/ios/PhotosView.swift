import SwiftUI
import UIKit

/// Synology Photos / Apple Photos inspired Cloud Timeline for iOS:
/// - True pinch-to-zoom column density (1 / 2 / 3 / 4 / 5 columns) with haptics
/// - Day / Month / Year granularity + Timeline / Folder mode toggle
/// - Floating right-side Year/Month quick scrubber
/// - SQLite instant warm load + incremental background scanner + 96 KiB Range EXIF enrichment
/// - Real video thumbnails via AVAssetImageGenerator
struct PhotosView: View {
    let drive: Drive
    @Binding var albumRoot: String
    @AppStorage("thumbBudgetMB") private var thumbBudgetMB = 256
    @AppStorage("allowFullThumb") private var allowFullThumb = true
    @State private var contentWidth: CGFloat = 380

    @Environment(\.horizontalSizeClass) private var sizeClass

    @State private var assets: [PhotoAssetRecord] = []
    @State private var densityOverride: Int?
    private var columnCount: Int {
        densityOverride ?? DriveWindowLayout(width: contentWidth, height: 0, tablet: UIDevice.current.userInterfaceIdiom == .pad).photoDensity
    }
    @State private var browseMode: PhotoBrowseMode = .timeline
    @State private var granularity: PhotoTimelineGranularity = .day
    @State private var filterKind: PhotoFilterKind = .all
    @State private var searchText = ""

    @State private var isScanning = false
    @State private var scanProgressText = ""
    @State private var scanError: String?
    @State private var scanTask: Task<Void, Never>?

    @State private var viewerSelection: ViewerLaunch?
    @State private var activeFolderPath: String?

    struct ViewerLaunch: Identifiable {
        let id = UUID()
        let items: [PhotoAssetRecord]
        let index: Int
    }

    @State private var revision = 0
    @State private var presentation = AlbumPresentation()
    private var query: AlbumQuery {
        AlbumQuery(revision: revision, filter: filterKind, mode: browseMode,
                   period: granularity, folder: activeFolderPath, text: searchText)
    }

    var body: some View {
        NavigationStack {
            ZStack {
                AmbientGlassBackdrop()

                if albumRoot.isEmpty {
                    emptyUnconfiguredView
                } else {
                    // Lazy row closures can outlive a scan/filter refresh. Capture the
                    // same snapshot for both their offsets and their backing array.
                    let snapshot = presentation
                    let sections = snapshot.sections
                    ScrollViewReader { proxy in
                        ZStack(alignment: .trailing) {
                            ScrollView {
                                LazyVStack(alignment: .leading, spacing: 14, pinnedViews: []) {
                                    // Top Liquid Glass Filter & Mode Control Strip
                                    controlHeader

                                    if browseMode == .folders && activeFolderPath == nil {
                                        folderGridView
                                    } else if sections.isEmpty {
                                        emptyResultView
                                    } else {
                                        if let folder = activeFolderPath, browseMode == .folders {
                                            HStack {
                                                Button {
                                                    withAnimation { activeFolderPath = nil }
                                                } label: {
                                                    Label("返回相册目录", systemImage: "chevron.left")
                                                        .font(.subheadline.weight(.medium))
                                                }
                                                Spacer()
                                                Text((folder as NSString).lastPathComponent)
                                                    .font(.subheadline.weight(.semibold))
                                                    .foregroundStyle(.secondary)
                                            }
                                            .padding(.horizontal, 16)
                                        }

                                        ForEach(sections, id: \.key) { section in
                                            VStack(alignment: .leading, spacing: 6) {
                                                HStack {
                                                    Text(section.title)
                                                        .font(.headline.weight(.semibold))
                                                    Spacer()
                                                    Text("\(section.indices.count) 项")
                                                        .font(.caption)
                                                        .foregroundStyle(.secondary)
                                                }
                                                .padding(.horizontal, 14)
                                                .padding(.top, 4)


                                                let perRow = columnCount
                                                LazyVStack(spacing: 2) {
                                                    ForEach(0..<((section.indices.count + perRow - 1) / perRow), id: \.self) { row in
                                                        let start = row * perRow
                                                        let end = min(start + perRow, section.indices.count)
                                                        AlbumStrip(records: section.indices[start..<end].map { snapshot.assets[$0] }, width: contentWidth,
                                                                   density: perRow, drive: drive, allowFull: allowFullThumb,
                                                                   budgetMB: thumbBudgetMB) { record in
                                                            let flat = snapshot.viewerItems()
                                                            if let idx = flat.firstIndex(where: { $0.id == record.id }) {
                                                                viewerSelection = ViewerLaunch(items: flat, index: idx)
                                                            }
                                                        }
                                                    }
                                                }
                                            }
                                            .anchorPreference(key: PhotoSectionBounds.self, value: .bounds) { [section.key: $0] }
                                            .id(section.key)
                                        }
                                    }
                                }

                                .padding(.bottom, 96)
                            }
                            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { w in
                                if w > 0 { contentWidth = w }
                            }
                            // Smooth, lag-free pinch gesture: commit column density change ONCE onEnded (no per-frame layout thrashing!)
                            .simultaneousGesture(
                                MagnifyGesture()
                                    .onEnded { value in
                                        if value.magnification > 1.28 && columnCount > 1 {
                                            withAnimation(.easeOut(duration: 0.2)) {
                                                densityOverride = columnCount - 1
                                            }
                                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                        } else if value.magnification < 0.76 && columnCount < 8 {
                                            withAnimation(.easeOut(duration: 0.2)) {
                                                densityOverride = columnCount + 1
                                            }
                                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                        }
                                    }
                            )
                            .refreshable {
                                startScan(forceRefresh: true)
                            }

                            .overlayPreferenceValue(PhotoSectionBounds.self) { anchors in
                                if sections.count > 1 && (browseMode == .timeline || activeFolderPath != nil) {
                                    PhotoDateRail(dates: sections.map(\.key), bounds: anchors, proxy: proxy)
                                        .padding(.vertical, 12)
                                }
                            }
                        }
                    }
                }

                // Floating Liquid Glass Scan Status Pill
                if isScanning {
                    VStack {
                        Spacer()
                        HStack(spacing: 10) {
                            ProgressView().controlSize(.small)
                            Text(scanProgressText.isEmpty ? "正在扫描云端相册..." : scanProgressText)
                                .font(.caption.weight(.medium))
                                .lineLimit(1)
                            Button("暂停") {
                                scanTask?.cancel()
                                isScanning = false
                                scanError = "已暂停，已保存当前进度"
                            }
                            .font(.caption.weight(.semibold))
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .liquidGlassCapsule()
                        .padding(.bottom, 16)
                    }
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .navigationTitle("时光相册")
            .safeAreaInset(edge: .top, spacing: 0) {
                DriveSearchField(text: $searchText, prompt: "搜索照片、相机或目录")
            }
            .toolbar {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    // Column density & River/Grid selector menu
                    Menu {
                        Section("照片密度") {
                            Button("自动适应屏幕") { densityOverride = nil }
                            ForEach([1, 2, 3, 4, 5, 6], id: \.self) { cols in
                                Button { densityOverride = cols } label: {
                                    Label("\(cols) 张一行", systemImage: densityOverride == cols ? "checkmark" : "rectangle.3.group")
                                }
                            }
                        }
                        Section("时间分组粒度") {
                            ForEach(PhotoTimelineGranularity.allCases) { g in
                                Button {
                                    withAnimation { granularity = g }
                                } label: {
                                    Label(g.rawValue, systemImage: granularity == g ? "checkmark" : "calendar")
                                }
                            }
                        }
                        Section("扫描与缓存") {
                            Button { startScan(forceRefresh: true) } label: {
                                Label("立即增量扫描云端相册", systemImage: "arrow.clockwise")
                            }
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                }
            }
            .task(id: query) {
                let key = query
                if !key.text.isEmpty { try? await Task.sleep(for: .milliseconds(160)) }
                guard !Task.isCancelled else { return }
                let result = await AlbumPresentation.build(assets, key)
                if !Task.isCancelled && query == key { presentation = result }
            }
            .onAppear {
                loadWarmCacheThenScan()
            }
            .onChange(of: albumRoot) { _, _ in
                activeFolderPath = nil
                loadWarmCacheThenScan()
            }
            .onChange(of: drive.siteID) { _, _ in
                activeFolderPath = nil
                loadWarmCacheThenScan()
            }
            .onDisappear {
                scanTask?.cancel()
                isScanning = false
            }
            .fullScreenCover(item: $viewerSelection) { launch in
                PhotoPagerSheet(
                    items: launch.items,
                    initialIndex: launch.index,
                    drive: drive,
                    onToggleFavorite: { id, fav in
                        if let i = assets.firstIndex(where: { $0.id == id }) {
                            assets[i].isFavorite = fav
                            revision += 1
                        }
                    },
                    onUpdateExif: { id, exif in
                        if let i = assets.firstIndex(where: { $0.id == id }) {
                            assets[i].exif = exif
                            revision += 1
                            if let t = exif.takenAt { assets[i].takenAt = t }
                        }
                    }
                )
            }
        }
    }

    private var controlHeader: some View {
        VStack(spacing: 10) {
            let pickerLayout = contentWidth < 375 ? AnyLayout(VStackLayout(spacing: 6)) : AnyLayout(HStackLayout(spacing: 10))
            pickerLayout {
                Picker("模式", selection: $browseMode) {
                    ForEach(PhotoBrowseMode.allCases) { m in Text(m.rawValue).tag(m) }
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 190)

                if contentWidth >= 375 { Spacer() }

                if browseMode == .timeline {
                    Picker("粒度", selection: $granularity) {
                        ForEach(PhotoTimelineGranularity.allCases) { g in Text(g.rawValue).tag(g) }
                    }
                    .pickerStyle(.segmented)
                    .frame(maxWidth: 185)
                }
            }
            .padding(.horizontal, 14)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(PhotoFilterKind.allCases) { kind in
                        Button {
                            withAnimation(.easeInOut(duration: 0.18)) { filterKind = kind }
                        } label: {
                            Text(kind.rawValue)
                                .font(.caption.weight(.semibold))
                                .padding(.horizontal, 13)
                                .padding(.vertical, 6)
                                .foregroundStyle(filterKind == kind ? Color.white : Color.primary)
                                .background(
                                    filterKind == kind ? Color.accentColor : Color(uiColor: .secondarySystemFill),
                                    in: Capsule()
                                )
                        }
                        .buttonStyle(.plain)
                    }
                    Text("· \(presentation.count) 项 · \(columnCount)列(双指缩放)")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .padding(.leading, 4)
                }
                .padding(.horizontal, 14)
            }

            if let err = scanError {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    Text(err).font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("继续扫描") { startScan(forceRefresh: false) }.font(.caption.weight(.semibold))
                }
                .padding(12)
                .liquidGlassCard(cornerRadius: 14)
                .padding(.horizontal, 14)
            }
        }
        .padding(.top, 4)
    }

    private var folderGridView: some View {
        let cols = [GridItem(.adaptive(minimum: sizeClass == .regular ? 170 : 148), spacing: 12)]
        return LazyVGrid(columns: cols, spacing: 14) {
            ForEach(presentation.folders, id: \.folder) { group in
                Button {
                    withAnimation { activeFolderPath = group.folder }
                } label: {
                    VStack(alignment: .leading, spacing: 6) {
                        ZStack(alignment: .bottomTrailing) {
                            RemoteThumbImage(item: group.cover.entry, drive: drive, allowFull: allowFullThumb, budgetMB: thumbBudgetMB)
                                .frame(height: 132)
                                .frame(maxWidth: .infinity)
                                .clipped()
                            Text("\(group.count)")
                                .font(.caption2.weight(.bold).monospacedDigit())
                                .foregroundStyle(.white)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(Color.black.opacity(0.55), in: Capsule())
                                .padding(8)
                        }
                        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))

                        Text((group.folder as NSString).lastPathComponent.isEmpty ? "根目录" : (group.folder as NSString).lastPathComponent)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        Text(group.folder)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    .padding(10)
                    .liquidGlassCard(cornerRadius: 18)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 14)
    }

    private var emptyUnconfiguredView: some View {
        VStack(spacing: 16) {
            Image(systemName: "photo.stack")
                .font(.system(size: 52))
                .foregroundStyle(.tint)
            Text("尚未选择时光相册目录")
                .font(.title3.weight(.semibold))
            Text("前往「文件」标签页，进入你的照片目录（含 Crypt 解密目录），长按文件夹或点击右上角菜单选择「设为时光相册」即可。")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 28)
        }
        .padding(28)
        .liquidGlassCard(cornerRadius: 24)
        .padding(24)
    }

    private var emptyResultView: some View {
        VStack(spacing: 10) {
            Image(systemName: isScanning ? "sparkles" : "photo.on.rectangle.angled")
                .font(.largeTitle)
                .foregroundStyle(.secondary)
            Text(isScanning ? "正在发现云端照片与视频..." : "当前筛选条件下暂无内容")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 64)
    }

    private func loadWarmCacheThenScan() {
        scanTask?.cancel()
        assets = []
        presentation = AlbumPresentation()
        revision += 1
        guard !albumRoot.isEmpty else { return }
        startScan(forceRefresh: false)
    }

    private func startScan(forceRefresh: Bool) {
        scanTask?.cancel()
        let site = drive.siteID
        let root = albumRoot
        guard !root.isEmpty else { return }
        isScanning = true
        scanError = nil
        scanProgressText = "读取本机索引"
        scanTask = Task { @MainActor in
            let db = MobileDatabase.shared
            @MainActor func publish(limit: Int = -1) async throws {
                let snapshot = await db.loadPhotos(siteID: site, sourcePath: root, limit: limit)
                try Task.checkCancellation()
                guard drive.siteID == site, albumRoot == root else { throw CancellationError() }
                assets = snapshot
                revision += 1
            }
            do {
                if assets.isEmpty {
                    try await publish(limit: 240)
                    if assets.count == 240 { try await publish() }
                }
                try Task.checkCancellation()
                let run = try await db.beginAlbum(site: site, root: root, refresh: forceRefresh)
                var lastUpdate = Date()
                var scanned = false
                var pendingMedia = 0
                while let job = try await db.nextAlbum(run) {
                    try Task.checkCancellation()
                    if !scanned || Date().timeIntervalSince(lastUpdate) > 4 {
                        // Refresh the visible snapshot geometrically, never on a progress tick alone.
                        if pendingMedia >= max(500, assets.count) {
                            try await publish()
                            pendingMedia = 0
                        }
                        lastUpdate = Date()
                        scanProgressText = "已显示 \(assets.count) 项 · 正在读第 \(job.pages+1) 页"
                    }
                    var retries = 0
                    while true {
                        do {
                            let page = try await drive.list(job.path, page: job.page,
                                refresh: forceRefresh && job.page == 1, indexing: true)
                            try Task.checkCancellation()
                            try await db.commitAlbum(job, site:site, root:root, batch:page)
                            pendingMedia += page.content?.filter { !$0.is_dir && ($0.photo || $0.video) }.count ?? 0
                            break
                        } catch let error as URLError where [.timedOut,.networkConnectionLost,.cannotConnectToHost].contains(error.code) && retries < 2 {
                            retries += 1
                            scanProgressText = "第 \(job.pages+1) 页重试 \(retries)/2 · 已保留索引"
                            try await Task.sleep(for: .seconds(retries * 2))
                        }
                    }
                    if assets.isEmpty && pendingMedia > 0 { try await publish(limit: 240); pendingMedia = 0 }
                    scanned = true
                    try await Task.sleep(for: .milliseconds(25))
                }
                if scanned { try await publish() }
                try Task.checkCancellation()
                isScanning = false
                scanProgressText = ""
                guard scanned else { return }
                MobileDiagnostics.shared.info("Photos", "scan complete count=\(assets.count)")
                // Only enrich the latest visible candidates, then publish once.
                var updates: [String: ExifInfo] = [:]
                for rec in assets.lazy.filter({ !$0.isVideo && $0.exif.width == 0 && $0.exif.cameraModel == nil }).prefix(60) {
                    try Task.checkCancellation()
                    if let exif = await Images.shared.fetchExif(rec.entry, drive: drive) {
                        await db.updatePhotoExif(id: rec.id, exif: exif)
                        updates[rec.id] = exif
                    }
                }
                try Task.checkCancellation()
                if !updates.isEmpty {
                    var updated = assets
                    for i in updated.indices {
                        guard let info = updates[updated[i].id] else { continue }
                        updated[i].exif = info
                        if let date = info.takenAt { updated[i].takenAt = date }
                    }
                    assets = updated
                    revision += 1
                }
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                try? await publish()
                guard !Task.isCancelled else { return }
                isScanning = false
                let reason = (error as? URLError)?.code == .timedOut ? "请求超时" : error.localizedDescription
                scanError = "\(reason) · 已保留索引，继续时从中断页读取"
                MobileDiagnostics.shared.warn("Photos", "paused code=\((error as NSError).code) count=\(assets.count)")
            }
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

// Measure only visible strips. A thumbnail that arrives late can change
// its own strip, without invalidating every day in the library.
private struct AlbumStrip: View {
    let records: [PhotoAssetRecord]
    let width: CGFloat
    let density: Int
    let drive: Drive
    let allowFull: Bool
    let budgetMB: Int
    let open: (PhotoAssetRecord) -> Void
    @State private var measured: [String: CGFloat] = [:]

    private func ratio(_ record: PhotoAssetRecord) -> CGFloat {
        let exif = record.exif
        let raw = exif.width > 0 && exif.height > 0
            ? CGFloat(exif.width) / CGFloat(exif.height) : 1
        return min(2.5, max(0.42, measured[record.id] ?? raw))
    }

    var body: some View {
        let ratios = records.map(ratio)
        let h = photoRowSize(width: width, density: density, ratios: ratios, gap: 2)
        HStack(spacing: 2) {
            ForEach(records) { record in
                Color.clear.frame(width: h * ratio(record), height: h)
                    .overlay {
                        RemoteThumbImage(item: record.entry, drive: drive, allowFull: allowFull, budgetMB: budgetMB,
                                         onRatio: { value in
                            if value > 0 && (abs(value-1) > 0.02 || record.exif.width == 0) { measured[record.id] = value }
                        })
                    }
                    .clipped()
                    .overlay(alignment: .bottomTrailing) {
                        HStack(spacing: 4) {
                            if record.isFavorite { Image(systemName: "heart.fill") }
                            if record.isLivePhoto { Image(systemName: "livephoto") }
                            if record.isVideo { Image(systemName: "play.fill") }
                        }.font(.caption2.bold()).foregroundStyle(.white).shadow(radius: 2).padding(6)
                    }
                    .contentShape(Rectangle())
                    .onTapGesture { open(record) }
                    .accessibilityLabel(record.name)
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}
