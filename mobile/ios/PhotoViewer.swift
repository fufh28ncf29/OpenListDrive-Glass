import SwiftUI
import UIKit
import AVKit
import AVFoundation

/// Helper to create an authenticated AVPlayer for both Local and Remote OpenList streaming URLs.
func makeAuthenticatedAVPlayer(entry: Entry, drive: Drive) -> AVPlayer {
    let url = entry.proxy(drive.base)
    var options: [String: Any] = [:]
    if !drive.token.isEmpty {
        options["AVURLAssetHTTPHeaderFieldsKey"] = ["Authorization": drive.token]
    }
    let asset = AVURLAsset(url: url, options: options)
    let item = AVPlayerItem(asset: asset)
    item.preferredForwardBufferDuration = 6
    return AVPlayer(playerItem: item)
}

/// Non-overlapping full-screen native video player:
/// - Close, title, and Download live in a dedicated top chrome bar ABOVE AVPlayerViewController,
///   so native iOS AirPlay / PiP / Mute / Volume controls NEVER collide in portrait or landscape!
/// - Survives portrait <-> landscape rotation cleanly without dismissing.
struct DirectVideoPlayerSheet: View {
    let entry: Entry
    let drive: Drive
    @Environment(\.dismiss) private var dismiss
    @State private var shareItem: ShareItem?
    @State private var downloadProgress: Double?
    @State private var downloadTask: Task<Void, Never>?
    @State private var errorToast: String?

    var body: some View {
        VStack(spacing: 0) {
            // Dedicated non-overlapping top header bar (above AVPlayerViewController's AirPlay/Volume controls!)
            HStack(spacing: 12) {
                Button { dismiss() } label: {
                    Image(systemName: "xmark")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.white)
                        .frame(width: 36, height: 36)
                        .background(Color.white.opacity(0.14), in: Circle())
                }
                .buttonStyle(.plain)

                VStack(alignment: .leading, spacing: 1) {
                    Text(entry.name)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    Text(formatByteCount(entry.size))
                        .font(.caption2)
                        .foregroundStyle(.white.opacity(0.68))
                }

                Spacer(minLength: 8)

                Button { startDownload() } label: {
                    Image(systemName: "square.and.arrow.down")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.white)
                        .frame(width: 36, height: 36)
                        .background(Color.white.opacity(0.14), in: Circle())
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .background(Color.black.opacity(0.96))

            ZStack {
                Color.black

                VideoStage(entry: entry, drive: drive)

                VStack(spacing: 8) {
                    Spacer()
                    if let prog = downloadProgress {
                        DownloadProgressBanner(fileName: entry.name, progress: prog) {
                            downloadTask?.cancel()
                            downloadProgress = nil
                        }
                        .padding(.bottom, 14)
                    }
                    if let err = errorToast {
                        Text(err)
                            .font(.caption)
                            .foregroundStyle(.white)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .background(Color.black.opacity(0.75), in: Capsule())
                            .padding(.bottom, 14)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(Color.black.ignoresSafeArea())
        .onDisappear {
            downloadTask?.cancel()
        }
        .sheet(item: $shareItem) { item in
            ShareSheet(items: [item.url])
        }
    }

    private func startDownload() {
        downloadTask?.cancel()
        downloadProgress = 0.01
        errorToast = nil
        downloadTask = Task {
            do {
                let localURL = try await drive.downloadToFile(entry: entry) { p in
                    Task { @MainActor in downloadProgress = p }
                }
                await MainActor.run {
                    downloadProgress = nil
                    shareItem = ShareItem(url: localURL)
                }
            } catch {
                if !Task.isCancelled {
                    await MainActor.run {
                        downloadProgress = nil
                        errorToast = error.localizedDescription
                    }
                }
            }
        }
    }
}

// MARK: - OneDrive-Inspired Photo Viewer (Swipe Pager + Pinch Zoom + Bottom Thumbnail Filmstrip + Top-Right Actions)

struct PhotoPagerSheet: View {
    let items: [PhotoAssetRecord]
    let initialIndex: Int
    let drive: Drive
    var onToggleFavorite: ((String, Bool) -> Void)? = nil
    var onUpdateExif: ((String, ExifInfo) -> Void)? = nil

    @Environment(\.dismiss) private var dismiss

    @State private var currentIndex: Int
    @State private var showHUD = true
    @State private var showInspector = false
    @State private var playLivePhoto = false
    @State private var favOverrides: [String: Bool] = [:]
    @State private var exifOverrides: [String: ExifInfo] = [:]
    @State private var isFetchingExif = false
    @State private var downloadProgress: Double?
    @State private var downloadTask: Task<Void, Never>?
    @State private var shareItem: ShareItem?
    @State private var toastMessage: String?

    init(items: [PhotoAssetRecord], initialIndex: Int, drive: Drive,
         onToggleFavorite: ((String, Bool) -> Void)? = nil,
         onUpdateExif: ((String, ExifInfo) -> Void)? = nil) {
        self.items = items
        let clamped = max(0, min(initialIndex, max(0, items.count - 1)))
        self.initialIndex = clamped
        self.drive = drive
        self.onToggleFavorite = onToggleFavorite
        self.onUpdateExif = onUpdateExif
        _currentIndex = State(initialValue: clamped)
    }

    private var current: PhotoAssetRecord? {
        guard items.indices.contains(currentIndex) else { return nil }
        return items[currentIndex]
    }

    private var currentIsFavorite: Bool {
        guard let c = current else { return false }
        return favOverrides[c.id] ?? c.isFavorite
    }

    private var currentExif: ExifInfo {
        guard let c = current else { return ExifInfo() }
        return exifOverrides[c.id] ?? c.exif
    }

    @State private var viewerSize: CGSize = .zero
    private var layout: DriveWindowLayout {
        DriveWindowLayout(width: viewerSize.width, height: viewerSize.height, tablet: UIDevice.current.userInterfaceIdiom == .pad)
    }
    private var useSideInspector: Bool { layout.inlineInspector }

    var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                // OneDrive-style Clean Top Bar: Close | Date & Time | Download / Share / Info
                if showHUD, let current {
                    HStack(spacing: 10) {
                        Button { dismiss() } label: {
                            Image(systemName: "xmark")
                                .font(.body.weight(.semibold))
                                .foregroundStyle(.white)
                                .frame(width: 36, height: 36)
                        }
                        .buttonStyle(.plain)

                        Spacer(minLength: 4)

                        VStack(spacing: 1) {
                            Text(Self.headerDateText(currentExif.takenAt ?? current.takenAt))
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.white)
                                .lineLimit(1)
                            Text(Self.headerTimeText(currentExif.takenAt ?? current.takenAt, index: currentIndex, total: items.count))
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.white.opacity(0.68))
                        }

                        Spacer(minLength: 4)

                        // Balanced spacer so date/time stays dead-center; actions live cleanly in bottom bar (no duplicates!)
                        Color.clear.frame(width: 36, height: 36)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(Color.black.opacity(0.95))
                    .transition(.opacity)
                }

                // Main swipeable photo / video stage
                ZStack {
                    Color.black
                    if !items.isEmpty {
                        NativePhotoPager(
                            items: items,
                            currentIndex: $currentIndex,
                            drive: drive,
                            playLivePhoto: $playLivePhoto,
                            onSingleTap: {
                                withAnimation(.easeInOut(duration: 0.2)) { showHUD.toggle() }
                            },
                            onPullDownDismiss: { dismiss() }
                        )
                    }

                    VStack {
                        Spacer()
                        if let prog = downloadProgress, let current {
                            DownloadProgressBanner(fileName: current.name, progress: prog) {
                                downloadTask?.cancel()
                                downloadProgress = nil
                            }
                            .padding(.bottom, 10)
                        }
                        if let msg = toastMessage {
                            Text(msg)
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 7)
                                .background(Color.white.opacity(0.18), in: Capsule())
                                .padding(.bottom, 10)
                        }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                // OneDrive-style Bottom Thumbnail Filmstrip + Quick Action Icons
                if showHUD, let current {
                    VStack(spacing: 10) {
                        if items.count > 1 {
                            thumbnailFilmstrip
                        }

                        HStack(spacing: 0) {
                            Button { toggleFavorite(for: current) } label: {
                                Image(systemName: currentIsFavorite ? "heart.fill" : "heart")
                                    .font(.system(size: 19, weight: .regular))
                                    .foregroundStyle(currentIsFavorite ? Color.pink : Color.white.opacity(0.92))
                                    .frame(maxWidth: .infinity)
                                    .frame(height: 40)
                            }

                            if current.isLivePhoto && current.pairedVideoEntry != nil {
                                Button { playLivePhoto.toggle() } label: {
                                    Image(systemName: "livephoto")
                                        .font(.system(size: 19, weight: .regular))
                                        .foregroundStyle(playLivePhoto ? Color.yellow : Color.white.opacity(0.92))
                                        .frame(maxWidth: .infinity)
                                        .frame(height: 40)
                                }
                            }

                            Button { copyDirectLink(for: current) } label: {
                                Image(systemName: "link")
                                    .font(.system(size: 19, weight: .regular))
                                    .foregroundStyle(Color.white.opacity(0.92))
                                    .frame(maxWidth: .infinity)
                                    .frame(height: 40)
                            }

                            Button {
                                withAnimation(.spring(response: 0.30, dampingFraction: 0.86)) {
                                    showInspector.toggle()
                                }
                                loadExifIfNeeded(for: current)
                            } label: {
                                Image(systemName: showInspector ? "info.circle.fill" : "info.circle")
                                    .font(.system(size: 19, weight: .regular))
                                    .foregroundStyle(Color.white.opacity(0.92))
                                    .frame(maxWidth: .infinity)
                                    .frame(height: 40)
                            }

                            Button { startDownload(for: current) } label: {
                                Image(systemName: "square.and.arrow.down")
                                    .font(.system(size: 19, weight: .regular))
                                    .foregroundStyle(Color.white.opacity(0.92))
                                    .frame(maxWidth: .infinity)
                                    .frame(height: 40)
                            }
                        }
                        .padding(.horizontal, 8)
                        .padding(.bottom, 4)
                    }
                    .padding(.top, 8)
                    .background(Color.black.opacity(0.95))
                    .transition(.opacity)
                }
            }
            .onChange(of: currentIndex) { _, _ in
                playLivePhoto = false
                if showInspector, let c = current {
                    loadExifIfNeeded(for: c)
                }
            }

            if showInspector && useSideInspector, let current {
                PhotoInspectorContent(
                    record: current,
                    exif: currentExif,
                    isFavorite: currentIsFavorite,
                    isLoadingExif: isFetchingExif,
                    onToggleFavorite: { toggleFavorite(for: current) },
                    onCopyLink: { copyDirectLink(for: current) },
                    onDownload: { startDownload(for: current) },
                    onClose: { withAnimation { showInspector = false } }
                )
                .frame(width: layout.inspectorWidth)
                .background(Color(uiColor: .secondarySystemGroupedBackground))
                .transition(.move(edge: .trailing))
            }
        }
        .background(Color.black.ignoresSafeArea())
        .onGeometryChange(for: CGSize.self) { $0.size } action: { viewerSize = $0 }
        .sheet(isPresented: Binding(
            get: { showInspector && !useSideInspector },
            set: { showInspector = $0 }
        )) {
            if let current {
                PhotoInspectorContent(
                    record: current,
                    exif: currentExif,
                    isFavorite: currentIsFavorite,
                    isLoadingExif: isFetchingExif,
                    onToggleFavorite: { toggleFavorite(for: current) },
                    onCopyLink: { copyDirectLink(for: current) },
                    onDownload: {
                        showInspector = false
                        startDownload(for: current)
                    },
                    onClose: { showInspector = false }
                )
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
                .presentationBackground(Color(red: 0.13, green: 0.13, blue: 0.14))
            }
        }
        .sheet(item: $shareItem) { item in
            ShareSheet(items: [item.url])
        }
        .onDisappear {
            downloadTask?.cancel()
        }
    }

    private var thumbnailFilmstrip: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 4) {
                    ForEach(Array(items.enumerated()), id: \.element.id) { idx, rec in
                        let isSelected = idx == currentIndex
                        Button {
                            withAnimation(.easeInOut(duration: 0.18)) {
                                currentIndex = idx
                            }
                            UIImpactFeedbackGenerator(style: .soft).impactOccurred()
                        } label: {
                            ZStack(alignment: .bottomTrailing) {
                                RemoteThumbImage(item: rec.entry, drive: drive, allowFull: false, contentMode: .fill)
                                    .frame(width: isSelected ? 52 : 42, height: 48)
                                    .clipped()
                                    .opacity(isSelected ? 1.0 : 0.55)
                                if rec.isVideo {
                                    Image(systemName: "play.fill")
                                        .font(.system(size: 8))
                                        .foregroundStyle(.white)
                                        .padding(3)
                                }
                            }
                            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .strokeBorder(isSelected ? Color.white : Color.clear, lineWidth: 2)
                            )
                        }
                        .buttonStyle(.plain)
                        .id(idx)
                    }
                }
                .padding(.horizontal, 14)
            }
            .frame(height: 52)
            .onAppear {
                proxy.scrollTo(currentIndex, anchor: .center)
            }
            .onChange(of: currentIndex) { _, newIdx in
                withAnimation(.easeOut(duration: 0.2)) {
                    proxy.scrollTo(newIdx, anchor: .center)
                }
            }
        }
    }

    private func toggleFavorite(for record: PhotoAssetRecord) {
        Task {
            let next = await MobileDatabase.shared.toggleFavorite(id: record.id)
            await MainActor.run {
                favOverrides[record.id] = next
                onToggleFavorite?(record.id, next)
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
            }
        }
    }

    private func loadExifIfNeeded(for record: PhotoAssetRecord) {
        guard !record.isVideo else { return }
        let existing = exifOverrides[record.id] ?? record.exif
        guard existing.width == 0 && existing.cameraModel == nil && !existing.hasGPS else { return }
        isFetchingExif = true
        Task {
            let fetched = await Images.shared.fetchExif(record.entry, drive: drive)
            if let fetched {
                await MobileDatabase.shared.updatePhotoExif(id: record.id, exif: fetched)
                await MainActor.run {
                    exifOverrides[record.id] = fetched
                    onUpdateExif?(record.id, fetched)
                    isFetchingExif = false
                }
            } else {
                await MainActor.run { isFetchingExif = false }
            }
        }
    }

    private func startDownload(for record: PhotoAssetRecord) {
        downloadTask?.cancel()
        downloadProgress = 0.01
        toastMessage = nil
        downloadTask = Task {
            do {
                let url = try await drive.downloadToFile(entry: record.entry) { p in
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
                        toastMessage = "下载失败：\(error.localizedDescription)"
                    }
                }
            }
        }
    }

    private func copyDirectLink(for record: PhotoAssetRecord) {
        UIPasteboard.general.string = record.entry.proxy(drive.base).absoluteString
        toastMessage = "已复制访问直链"
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
            if toastMessage == "已复制访问直链" { toastMessage = nil }
        }
    }

    private static func headerDateText(_ date: Date) -> String {
        guard date.timeIntervalSince1970 > 0 else { return "未知日期" }
        let f = DateFormatter()
        f.dateFormat = "yyyy年M月d日"
        return f.string(from: date)
    }

    private static func headerTimeText(_ date: Date, index: Int, total: Int) -> String {
        guard date.timeIntervalSince1970 > 0 else { return "\(index + 1) / \(total)" }
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return "\(f.string(from: date)) · \(index + 1)/\(total)"
    }
}

// MARK: - Native UIPageViewController Pager + UIScrollView Continuous Pinch Zoom

private struct NativePhotoPager: UIViewControllerRepresentable {
    let items: [PhotoAssetRecord]
    @Binding var currentIndex: Int
    let drive: Drive
    @Binding var playLivePhoto: Bool
    let onSingleTap: () -> Void
    let onPullDownDismiss: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIViewController(context: Context) -> UIPageViewController {
        let pager = UIPageViewController(
            transitionStyle: .scroll,
            navigationOrientation: .horizontal,
            options: [.interPageSpacing: 16]
        )
        pager.view.backgroundColor = .black
        pager.dataSource = context.coordinator
        pager.delegate = context.coordinator
        if items.indices.contains(currentIndex) {
            let vc = context.coordinator.makePage(at: currentIndex)
            pager.setViewControllers([vc], direction: .forward, animated: false)
        }
        return pager
    }

    func updateUIViewController(_ pager: UIPageViewController, context: Context) {
        context.coordinator.parent = self
        if let active = pager.viewControllers?.first as? PhotoSlideViewController {
            if active.index == currentIndex {
                active.setLivePhotoPlaying(playLivePhoto) { [weak active] in
                    if active?.index == currentIndex { playLivePhoto = false }
                }
            } else if items.indices.contains(currentIndex) {
                let dir: UIPageViewController.NavigationDirection = currentIndex > active.index ? .forward : .reverse
                let vc = context.coordinator.makePage(at: currentIndex)
                pager.setViewControllers([vc], direction: dir, animated: false)
            }
        }
    }

    final class Coordinator: NSObject, UIPageViewControllerDataSource, UIPageViewControllerDelegate {
        var parent: NativePhotoPager
        init(_ parent: NativePhotoPager) { self.parent = parent }

        func makePage(at index: Int) -> PhotoSlideViewController {
            PhotoSlideViewController(
                index: index,
                record: parent.items[index],
                drive: parent.drive,
                onSingleTap: parent.onSingleTap,
                onPullDownDismiss: parent.onPullDownDismiss
            )
        }

        func pageViewController(_ pageViewController: UIPageViewController, viewControllerBefore viewController: UIViewController) -> UIViewController? {
            guard let cur = viewController as? PhotoSlideViewController, cur.index > 0 else { return nil }
            return makePage(at: cur.index - 1)
        }

        func pageViewController(_ pageViewController: UIPageViewController, viewControllerAfter viewController: UIViewController) -> UIViewController? {
            guard let cur = viewController as? PhotoSlideViewController, cur.index + 1 < parent.items.count else { return nil }
            return makePage(at: cur.index + 1)
        }

        func pageViewController(_ pageViewController: UIPageViewController, didFinishAnimating finished: Bool,
                                previousViewControllers: [UIViewController], transitionCompleted completed: Bool) {
            if completed, let cur = pageViewController.viewControllers?.first as? PhotoSlideViewController {
                parent.currentIndex = cur.index
            }
        }
    }
}

private final class PhotoSlideViewController: UIViewController, UIScrollViewDelegate, UIGestureRecognizerDelegate {
    let index: Int
    let record: PhotoAssetRecord
    let drive: Drive
    let onSingleTap: () -> Void
    let onPullDownDismiss: () -> Void

    private let scrollView = UIScrollView()
    private let imageView = UIImageView()
    private let spinner = UIActivityIndicatorView(style: .large)
    private let errorLabel = UILabel()
    private var loadTask: Task<Void, Never>?
    private var livePlayerLayer: AVPlayerLayer?
    private var livePlayer: AVPlayer?
    private var motionEnd: NSObjectProtocol?
    private var motionFailure: NSKeyValueObservation?

    init(index: Int, record: PhotoAssetRecord, drive: Drive,
         onSingleTap: @escaping () -> Void, onPullDownDismiss: @escaping () -> Void) {
        self.index = index
        self.record = record
        self.drive = drive
        self.onSingleTap = onSingleTap
        self.onPullDownDismiss = onPullDownDismiss
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        if record.isVideo { setupVideoSlide() } else { setupPhotoSlide() }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        stopLivePhoto()
    }

    deinit {
        loadTask?.cancel()
        if let motionEnd { NotificationCenter.default.removeObserver(motionEnd) }
        livePlayer?.pause()
    }

    private func setupVideoSlide() {
        let vc = UIHostingController(rootView: VideoStage(entry: record.entry, drive: drive))
        addChild(vc)
        vc.view.frame = view.bounds
        vc.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(vc.view)
        vc.didMove(toParent: self)
    }

    private func setupPhotoSlide() {
        scrollView.frame = view.bounds
        scrollView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        scrollView.delegate = self
        scrollView.minimumZoomScale = 1.0
        scrollView.maximumZoomScale = 5.0
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.showsVerticalScrollIndicator = false
        scrollView.bouncesZoom = true
        scrollView.contentInsetAdjustmentBehavior = .never
        view.addSubview(scrollView)

        imageView.contentMode = .scaleAspectFit
        imageView.frame = scrollView.bounds
        imageView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        scrollView.addSubview(imageView)

        spinner.color = .white
        spinner.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(spinner)
        NSLayoutConstraint.activate([
            spinner.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            spinner.centerYAnchor.constraint(equalTo: view.centerYAnchor)
        ])

        errorLabel.textColor = .secondaryLabel
        errorLabel.font = .preferredFont(forTextStyle: .footnote)
        errorLabel.textAlignment = .center
        errorLabel.numberOfLines = 0
        errorLabel.isHidden = true
        errorLabel.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(errorLabel)
        NSLayoutConstraint.activate([
            errorLabel.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            errorLabel.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            errorLabel.leadingAnchor.constraint(greaterThanOrEqualTo: view.leadingAnchor, constant: 24),
            errorLabel.trailingAnchor.constraint(lessThanOrEqualTo: view.trailingAnchor, constant: -24)
        ])

        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(handleDoubleTap(_:)))
        doubleTap.numberOfTapsRequired = 2
        scrollView.addGestureRecognizer(doubleTap)

        let singleTap = UITapGestureRecognizer(target: self, action: #selector(handleSingleTap))
        singleTap.numberOfTapsRequired = 1
        singleTap.require(toFail: doubleTap)
        scrollView.addGestureRecognizer(singleTap)

        let panDown = UIPanGestureRecognizer(target: self, action: #selector(handleDismissPan(_:)))
        panDown.delegate = self
        view.addGestureRecognizer(panDown)

        loadImage()
    }

    private func loadImage() {
        spinner.startAnimating()
        loadTask = Task { [weak self] in
            guard let self else { return }
            if let thumb = try? await Images.shared.loadThumb(record.entry, drive: drive, allowFull: false) {
                await MainActor.run {
                    if self.imageView.image == nil { self.imageView.image = thumb }
                }
            }
            do {
                let full = try await Images.shared.loadFullImage(record.entry, drive: drive)
                await MainActor.run {
                    self.spinner.stopAnimating()
                    self.imageView.image = full
                    self.errorLabel.isHidden = true
                }
            } catch {
                if !Task.isCancelled {
                    await MainActor.run {
                        self.spinner.stopAnimating()
                        if self.imageView.image == nil {
                            self.errorLabel.text = "加载原图失败\n\(error.localizedDescription)"
                            self.errorLabel.isHidden = false
                        }
                    }
                }
            }
        }
    }

    func setLivePhotoPlaying(_ playing: Bool, finished: @escaping () -> Void) {
        guard !record.isVideo, let mov = record.pairedVideoEntry else { return }
        if playing {
            guard livePlayer == nil else { return }
            let p = makeAuthenticatedAVPlayer(entry: mov, drive: drive)
            let layer = AVPlayerLayer(player: p)
            layer.videoGravity = .resizeAspect
            layer.frame = view.bounds
            view.layer.addSublayer(layer)
            livePlayer = p
            livePlayerLayer = layer
            motionEnd = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime,
                                                               object: p.currentItem, queue: .main) { [weak self, weak p] _ in
                Task { @MainActor in
                    guard let self, let p, self.livePlayer === p else { return }
                    self.stopLivePhoto()
                    finished()
                }
            }
            motionFailure = p.currentItem?.observe(\.status, options: [.initial, .new]) { [weak self, weak p] item, _ in
                guard item.status == .failed else { return }
                Task { @MainActor in
                    guard let self, let p, self.livePlayer === p else { return }
                    self.stopLivePhoto()
                    finished()
                }
            }
            p.play()
        } else {
            stopLivePhoto()
        }
    }

    private func stopLivePhoto() {
        if let motionEnd { NotificationCenter.default.removeObserver(motionEnd) }
        motionEnd = nil
        motionFailure = nil
        livePlayer?.pause()
        livePlayer = nil
        livePlayerLayer?.removeFromSuperlayer()
        livePlayerLayer = nil
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        livePlayerLayer?.frame = view.bounds
        if scrollView.zoomScale <= 1.01 {
            imageView.frame = scrollView.bounds
        }
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { imageView }

    func scrollViewDidZoom(_ scrollView: UIScrollView) {
        let offsetX = max((scrollView.bounds.width - scrollView.contentSize.width) * 0.5, 0)
        let offsetY = max((scrollView.bounds.height - scrollView.contentSize.height) * 0.5, 0)
        imageView.center = CGPoint(
            x: scrollView.contentSize.width * 0.5 + offsetX,
            y: scrollView.contentSize.height * 0.5 + offsetY
        )
    }

    @objc private func handleSingleTap() { onSingleTap() }

    @objc private func handleDoubleTap(_ gesture: UITapGestureRecognizer) {
        if scrollView.zoomScale > 1.05 {
            scrollView.setZoomScale(1.0, animated: true)
        } else {
            let point = gesture.location(in: imageView)
            let targetScale: CGFloat = 2.6
            let w = scrollView.bounds.width / targetScale
            let h = scrollView.bounds.height / targetScale
            let rect = CGRect(x: point.x - w / 2, y: point.y - h / 2, width: w, height: h)
            scrollView.zoom(to: rect, animated: true)
        }
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard let pan = gestureRecognizer as? UIPanGestureRecognizer else { return true }
        guard scrollView.zoomScale <= 1.02 else { return false }
        let v = pan.velocity(in: view)
        return v.y > 0 && abs(v.y) > abs(v.x) * 1.4
    }

    @objc private func handleDismissPan(_ pan: UIPanGestureRecognizer) {
        let trans = pan.translation(in: view)
        switch pan.state {
        case .changed:
            let y = max(0, trans.y)
            scrollView.transform = CGAffineTransform(translationX: 0, y: y)
            view.backgroundColor = UIColor.black.withAlphaComponent(max(0.25, 1.0 - y / 380.0))
        case .ended, .cancelled:
            if trans.y > 110 || pan.velocity(in: view).y > 700 {
                onPullDownDismiss()
            } else {
                UIView.animate(withDuration: 0.25) {
                    self.scrollView.transform = .identity
                    self.view.backgroundColor = .black
                }
            }
        default: break
        }
    }
}

// MARK: - OneDrive-Style Quick Action + EXIF & GPS Details Sheet

private struct PhotoInspectorContent: View {
    let record: PhotoAssetRecord
    let exif: ExifInfo
    let isFavorite: Bool
    let isLoadingExif: Bool
    let onToggleFavorite: () -> Void
    let onCopyLink: () -> Void
    let onDownload: () -> Void
    let onClose: () -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                // OneDrive-style 4 quick action tiles row
                HStack(spacing: 10) {
                    quickTile(icon: isFavorite ? "heart.fill" : "heart", title: isFavorite ? "已收藏" : "收藏", tint: isFavorite ? .pink : .white, action: onToggleFavorite)
                    quickTile(icon: "square.and.arrow.down", title: "下载", tint: .white, action: onDownload)
                    quickTile(icon: "link", title: "复制直链", tint: .white, action: onCopyLink)
                    quickTile(icon: "xmark", title: "关闭", tint: .white.opacity(0.8), action: onClose)
                }

                // File & EXIF details
                VStack(alignment: .leading, spacing: 12) {
                    detailRow("文件名", record.name)
                    detailRow("类型", record.isLivePhoto ? "实况照片 (Live Photo)" : (record.isVideo ? "视频" : "照片"))
                    detailRow("文件大小", formatByteCount(record.size))
                    detailRow("拍摄时间", formatDate(exif.takenAt ?? record.takenAt))
                    if let res = exif.resolutionText { detailRow("分辨率", res) }
                    if isLoadingExif {
                        HStack(spacing: 8) {
                            ProgressView().tint(.white).controlSize(.small)
                            Text("正在按需读取 96 KB 头部 EXIF...")
                                .font(.caption)
                                .foregroundStyle(.white.opacity(0.7))
                        }
                    } else {
                        if let cam = exif.cameraSummary { detailRow("相机", cam) }
                        if let lens = exif.lensModel, !lens.isEmpty { detailRow("镜头", lens) }
                        if let exp = exif.exposureSummary { detailRow("曝光参数", exp) }
                    }
                    if let lat = exif.gpsLatitude, let lon = exif.gpsLongitude {
                        detailRow("GPS 坐标", String(format: "%.5f, %.5f", lat, lon))
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Text("云端路径").font(.caption).foregroundStyle(.white.opacity(0.55))
                        Text(record.remotePath)
                            .font(.caption.monospaced())
                            .foregroundStyle(.white.opacity(0.85))
                            .textSelection(.enabled)
                    }
                }
                .padding(14)
                .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            }
            .padding(16)
        }
        .preferredColorScheme(.dark)
    }

    private func quickTile(icon: String, title: String, tint: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.title3)
                    .foregroundStyle(tint)
                Text(title)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.white.opacity(0.9))
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 12)
            .background(Color.white.opacity(0.11), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    private func detailRow(_ title: String, _ value: String) -> some View {
        HStack(alignment: .top) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.white.opacity(0.55))
            Spacer(minLength: 12)
            Text(value)
                .font(.caption.weight(.medium))
                .foregroundStyle(.white)
                .multilineTextAlignment(.trailing)
        }
    }

    private func formatDate(_ date: Date) -> String {
        guard date.timeIntervalSince1970 > 0 else { return "未知" }
        let f = DateFormatter()
        f.dateFormat = "yyyy年MM月dd日 HH:mm:ss"
        return f.string(from: date)
    }
}
