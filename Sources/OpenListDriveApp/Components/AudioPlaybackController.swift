import AVFoundation
import MediaPlayer
import OpenListCore
import OpenListSDK
import SwiftUI

enum MacAudioRepeatMode: String, CaseIterable {
    case off, all, one
}

struct MacAudioQueueEntry: Identifiable, Hashable {
    let id: String
    let siteID: UUID
    let item: RemoteFileItem
    let title: String
    let folderPath: String
}

/// App-level continuous folder audio streaming controller for macOS.
/// Survives sidebar/folder navigation, hooks macOS media keys (`MPRemoteCommandCenter` & `MPNowPlayingInfoCenter`),
/// and loads sibling `.lrc` synced lyrics via `SharedCoreBridge.parseLrc`.
@MainActor
@Observable
final class AudioPlaybackController {
    static let shared = AudioPlaybackController()

    private(set) var queue: [MacAudioQueueEntry] = []
    private(set) var currentEntryID: String?
    private(set) var isPlaying: Bool = false
    private(set) var isShuffle: Bool = false
    private(set) var repeatMode: MacAudioRepeatMode = .all
    private(set) var currentTime: Double = 0
    private(set) var duration: Double = 0
    private(set) var volume: Float = 0.9
    private(set) var lyrics: [SharedCoreBridge.LyricLine] = []
    private(set) var activeLyricIndex: Int = -1
    var lrclibAutoFetchEnabled: Bool = true
    private(set) var lyricSourceLabel: String = ""
    var isQueuePopoverOpen: Bool = false

    private var player: AVPlayer?
    private var timeObserver: Any?
    private var endObserver: NSObjectProtocol?
    private var shuffleOrder: [String] = []
    private var generation: Int = 0
    private var folderSiblings: [RemoteFileItem] = []
    private weak var coordinator: AppCoordinator?
    private var loadTask: Task<Void, Never>?
    private var lrcTask: Task<Void, Never>?
    private var commandsInstalled = false

    var currentEntry: MacAudioQueueEntry? {
        guard let id = currentEntryID else { return nil }
        return queue.first { $0.id == id }
    }

    var currentIndex: Int {
        guard let id = currentEntryID else { return -1 }
        return queue.firstIndex { $0.id == id } ?? -1
    }

    var hasActiveTrack: Bool { currentEntry != nil }

    private init() {}

    func playFromFolder(coordinator: AppCoordinator, items: [RemoteFileItem], startItem: RemoteFileItem) {
        guard let siteID = coordinator.selectedSiteID else { return }
        self.coordinator = coordinator
        self.folderSiblings = coordinator.directoryItems
        installRemoteCommandsIfNeeded()

        var audioItems = items.filter { !$0.isDir && SharedCoreBridge.isAudioFileName($0.name) }
        if audioItems.isEmpty && !startItem.isDir {
            audioItems = [startItem]
        }
        generation += 1
        let gen = generation
        queue = audioItems.enumerated().map { idx, item in
            let title = (item.name as NSString).deletingPathExtension
            return MacAudioQueueEntry(
                id: "mac_\(gen)_\(idx)",
                siteID: siteID,
                item: item,
                title: title.isEmpty ? item.name : title,
                folderPath: OpenListPath.parent(of: item.path)
            )
        }
        let target = queue.first { $0.item.path == startItem.path } ?? queue.first
        currentEntryID = target?.id
        if isShuffle {
            rebuildShuffleOrder(keeping: currentEntryID)
        }
        if let target {
            startEntry(target, expectedGeneration: gen)
        }
    }

    func selectEntry(_ id: String) {
        guard let target = queue.first(where: { $0.id == id }) else { return }
        generation += 1
        currentEntryID = id
        startEntry(target, expectedGeneration: generation)
    }

    func togglePlayPause() {
        guard let player else { return }
        if isPlaying {
            player.pause()
            isPlaying = false
        } else {
            player.play()
            isPlaying = true
        }
        updateNowPlaying()
    }

    func next(userInitiated: Bool = true) {
        guard !queue.isEmpty else { return }
        if !userInitiated && repeatMode == .one {
            seek(to: 0)
            player?.play()
            isPlaying = true
            updateNowPlaying()
            return
        }
        let order = activeOrder()
        let idx = currentEntryID.flatMap { order.firstIndex(of: $0) } ?? -1
        let nextIdx = idx + 1
        if nextIdx < order.count {
            selectEntry(order[nextIdx])
        } else if repeatMode == .all || (userInitiated && repeatMode == .one) {
            if let first = order.first { selectEntry(first) }
        } else {
            player?.pause()
            isPlaying = false
            updateNowPlaying()
        }
    }

    func previous() {
        if currentTime > 3.0 {
            seek(to: 0)
            player?.play()
            isPlaying = true
            return
        }
        let order = activeOrder()
        guard !order.isEmpty else { return }
        let idx = currentEntryID.flatMap { order.firstIndex(of: $0) } ?? 0
        let prevIdx = idx > 0 ? idx - 1 : (repeatMode == .all ? order.count - 1 : 0)
        selectEntry(order[prevIdx])
    }

    func seek(to seconds: Double) {
        guard let player else { return }
        let clamped = max(0, min(seconds, max(duration, seconds)))
        let cm = CMTime(seconds: clamped, preferredTimescale: 600)
        player.seek(to: cm)
        currentTime = clamped
        activeLyricIndex = SharedCoreBridge.activeLyricIndex(lines: lyrics, positionMs: Int64(clamped * 1000))
        updateNowPlaying()
    }

    func toggleShuffle() {
        isShuffle.toggle()
        if isShuffle {
            rebuildShuffleOrder(keeping: currentEntryID)
        } else {
            shuffleOrder = []
        }
    }

    func setVolume(_ value: Double) {
        let clamped = Float(max(0.0, min(1.0, value)))
        volume = clamped
        player?.volume = clamped
    }

    func cycleRepeat() {
        switch repeatMode {
        case .off: repeatMode = .all
        case .all: repeatMode = .one
        case .one: repeatMode = .off
        }
    }

    func stopAndClose() {
        generation += 1
        loadTask?.cancel()
        lrcTask?.cancel()
        teardownPlayer()
        queue = []
        shuffleOrder = []
        currentEntryID = nil
        isPlaying = false
        currentTime = 0
        duration = 0
        lyrics = []
        activeLyricIndex = -1
        isQueuePopoverOpen = false
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
    }

    private func startEntry(_ entry: MacAudioQueueEntry, expectedGeneration: Int) {
        loadTask?.cancel()
        lrcTask?.cancel()
        teardownPlayer()
        currentTime = 0
        duration = 0
        lyrics = []
        activeLyricIndex = -1

        guard let coordinator, let client = coordinator.client(for: entry.siteID) else { return }
        loadTask = Task {
            do {
                let url = try await resolveStreamURL(for: entry.item, client: client)
                guard !Task.isCancelled, expectedGeneration == self.generation else { return }
                let asset = AVURLAsset(url: url)
                let avItem = AVPlayerItem(asset: asset)
                let p = AVPlayer(playerItem: avItem)
                p.volume = self.volume
                self.player = p
                self.attachObservers(to: p, item: avItem, expectedGeneration: expectedGeneration)
                p.play()
                self.isPlaying = true
                self.updateNowPlaying()
                self.loadSiblingLyrics(for: entry, client: client, expectedGeneration: expectedGeneration)
            } catch {
                guard !Task.isCancelled, expectedGeneration == self.generation else { return }
                coordinator.bannerError = "音频流播放失败：\(error.localizedDescription)"
            }
        }
    }

    private func resolveStreamURL(for item: RemoteFileItem, client: OpenListClient) async throws -> URL {
        if !item.sign.isEmpty, let proxy = client.proxyStreamURL(for: item.path, sign: item.sign) {
            return proxy
        }
        let full = try await client.getItem(path: item.path)
        if let proxy = client.proxyStreamURL(for: item.path, sign: full.sign) {
            return proxy
        }
        if let raw = full.rawURL, let url = URL(string: raw) {
            return url
        }
        throw OpenListError.driverUnsupported("无法获取音频流地址")
    }

    private func loadSiblingLyrics(for entry: MacAudioQueueEntry, client: OpenListClient, expectedGeneration: Int) {
        let stem = (entry.item.name as NSString).deletingPathExtension
        guard !stem.isEmpty else { return }
        let stemLower = stem.lowercased()
        let lrcItem = folderSiblings.first(where: { candidate in
            guard !candidate.isDir else { return false }
            let lower = candidate.name.lowercased()
            return lower == "\(stemLower).lrc" || (lower.hasSuffix(".lrc") && lower.hasPrefix("\(stemLower)."))
        })
        let allowLrclib = self.lrclibAutoFetchEnabled

        lrcTask = Task {
            if let lrcItem {
                do {
                    let url = try await resolveStreamURL(for: lrcItem, client: client)
                    let (data, _) = try await URLSession.shared.data(from: url)
                    if data.count <= 512 * 1024, let raw = String(data: data, encoding: .utf8),
                       !Task.isCancelled, expectedGeneration == self.generation {
                        let parsed = SharedCoreBridge.parseLrc(raw)
                        if !parsed.isEmpty {
                            self.lyrics = parsed
                            self.lyricSourceLabel = "本地 .lrc"
                            self.activeLyricIndex = SharedCoreBridge.activeLyricIndex(lines: parsed, positionMs: Int64(self.currentTime * 1000))
                            return
                        }
                    }
                } catch {}
            }
            guard allowLrclib else { return }
            let cleaned = stem.replacingOccurrences(of: #"^\s*\d{1,3}[\s._-]+"#, with: "", options: .regularExpression)
            guard let q = cleaned.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
                  let url = URL(string: "https://lrclib.net/api/search?q=\(q)") else { return }
            var req = URLRequest(url: url)
            req.setValue("OpenListDrive-Glass/1.0", forHTTPHeaderField: "User-Agent")
            if let (data, resp) = try? await URLSession.shared.data(for: req),
               (resp as? HTTPURLResponse)?.statusCode == 200,
               let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
                for obj in arr {
                    if let synced = obj["syncedLyrics"] as? String, !synced.isEmpty,
                       !Task.isCancelled, expectedGeneration == self.generation {
                        let parsed = SharedCoreBridge.parseLrc(synced)
                        if !parsed.isEmpty {
                            self.lyrics = parsed
                            self.lyricSourceLabel = "LRCLIB 同步歌词"
                            self.activeLyricIndex = SharedCoreBridge.activeLyricIndex(lines: parsed, positionMs: Int64(self.currentTime * 1000))
                            return
                        }
                    }
                }
            }
        }
    }

    private func attachObservers(to player: AVPlayer, item: AVPlayerItem, expectedGeneration: Int) {
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.4, preferredTimescale: 600), queue: .main) { [weak self] time in
            Task { @MainActor [weak self] in
                guard let self, self.generation == expectedGeneration else { return }
                let secs = time.seconds
                if secs.isFinite && secs >= 0 { self.currentTime = secs }
                if let dur = item.duration.seconds as Double?, dur.isFinite && dur > 0 {
                    self.duration = dur
                }
                if !self.lyrics.isEmpty {
                    self.activeLyricIndex = SharedCoreBridge.activeLyricIndex(lines: self.lyrics, positionMs: Int64(self.currentTime * 1000))
                }
                self.isPlaying = player.rate > 0.01
            }
        }
        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.generation == expectedGeneration else { return }
                self.next(userInitiated: false)
            }
        }
    }

    private func teardownPlayer() {
        if let obs = timeObserver, let player {
            player.removeTimeObserver(obs)
        }
        timeObserver = nil
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
        }
        endObserver = nil
        player?.pause()
        player = nil
    }

    private func installRemoteCommandsIfNeeded() {
        guard !commandsInstalled else { return }
        commandsInstalled = true
        let center = MPRemoteCommandCenter.shared()
        center.playCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.player?.play(); self?.isPlaying = true; self?.updateNowPlaying() }
            return .success
        }
        center.pauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.player?.pause(); self?.isPlaying = false; self?.updateNowPlaying() }
            return .success
        }
        center.togglePlayPauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.togglePlayPause() }
            return .success
        }
        center.nextTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.next(userInitiated: true) }
            return .success
        }
        center.previousTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.previous() }
            return .success
        }
    }

    private func updateNowPlaying() {
        guard let entry = currentEntry else {
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
            return
        }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: entry.title,
            MPMediaItemPropertyAlbumTitle: entry.folderPath,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: currentTime,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? 1.0 : 0.0
        ]
        if duration > 0 {
            info[MPMediaItemPropertyPlaybackDuration] = duration
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    private func activeOrder() -> [String] {
        isShuffle && shuffleOrder.count == queue.count ? shuffleOrder : queue.map(\.id)
    }

    private func rebuildShuffleOrder(keeping currentID: String?) {
        var pool = queue.map(\.id).filter { $0 != currentID }
        pool.shuffle()
        if let currentID, queue.contains(where: { $0.id == currentID }) {
            shuffleOrder = [currentID] + pool
        } else {
            shuffleOrder = pool
        }
    }
}

/// Floating Apple Liquid Glass continuous audio mini-player bar for macOS.
struct LiquidGlassAudioMiniPlayer: View {
    @Bindable var controller = AudioPlaybackController.shared
    @State private var selectedTab = 0

    var body: some View {
        if let track = controller.currentEntry {
            HStack(spacing: 14) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Color.accentColor.gradient)
                        .frame(width: 38, height: 38)
                    Image(systemName: "music.note")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.white)
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text(track.title)
                        .font(.callout.weight(.semibold))
                        .lineLimit(1)
                    if controller.activeLyricIndex >= 0 && controller.activeLyricIndex < controller.lyrics.count {
                        Text(controller.lyrics[controller.activeLyricIndex].text)
                            .font(.caption)
                            .foregroundStyle(Color.accentColor)
                            .lineLimit(1)
                    } else {
                        Text(track.folderPath)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                .frame(width: 210, alignment: .leading)

                VStack(spacing: 3) {
                    HStack(spacing: 8) {
                        Button { controller.toggleShuffle() } label: {
                            Image(systemName: "shuffle")
                                .font(.callout)
                                .foregroundStyle(controller.isShuffle ? Color.accentColor : .secondary)
                                .frame(width: 36, height: 36)
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)

                        Button { controller.previous() } label: {
                            Image(systemName: "backward.fill")
                                .font(.callout)
                                .frame(width: 38, height: 38)
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)

                        Button { controller.togglePlayPause() } label: {
                            Image(systemName: controller.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                                .font(.system(size: 30))
                                .foregroundStyle(Color.accentColor)
                                .frame(width: 42, height: 42)
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)

                        Button { controller.next(userInitiated: true) } label: {
                            Image(systemName: "forward.fill")
                                .font(.callout)
                                .frame(width: 38, height: 38)
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)

                        Button { controller.cycleRepeat() } label: {
                            Image(systemName: controller.repeatMode == .one ? "repeat.1" : "repeat")
                                .font(.callout)
                                .foregroundStyle(controller.repeatMode == .off ? .secondary : Color.accentColor)
                                .frame(width: 36, height: 36)
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                    }

                    HStack(spacing: 8) {
                        Text(formatClock(controller.currentTime))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                        Slider(
                            value: Binding(
                                get: { controller.currentTime },
                                set: { controller.seek(to: $0) }
                            ),
                            in: 0...max(controller.duration, 1)
                        )
                        .controlSize(.mini)
                        Text(formatClock(controller.duration))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity)

                HStack(spacing: 10) {
                    Text("\(max(controller.currentIndex + 1, 0))/\(controller.queue.count)")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)

                    Button {
                        controller.isQueuePopoverOpen.toggle()
                    } label: {
                        Image(systemName: "list.bullet.rectangle")
                            .font(.callout)
                    }
                    .buttonStyle(.plain)
                    .popover(isPresented: $controller.isQueuePopoverOpen, arrowEdge: .top) {
                        queueAndLyricsPopover
                    }

                    Button {
                        controller.stopAndClose()
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.22), lineWidth: 1)
            )
            .shadow(color: .black.opacity(0.18), radius: 18, x: 0, y: 8)
            .padding(.horizontal, 18)
            .padding(.bottom, 12)
        }
    }

    private var queueAndLyricsPopover: some View {
        VStack(spacing: 10) {
            Picker("", selection: $selectedTab) {
                Text("播放队列 (\(controller.queue.count))").tag(0)
                Text("歌词").tag(1)
            }
            .pickerStyle(.segmented)

            if selectedTab == 0 {
                List(controller.queue) { entry in
                    Button {
                        controller.selectEntry(entry.id)
                    } label: {
                        HStack {
                            Image(systemName: entry.id == controller.currentEntryID ? "speaker.wave.2.fill" : "music.note")
                                .foregroundStyle(entry.id == controller.currentEntryID ? Color.accentColor : .secondary)
                            Text(entry.title)
                                .fontWeight(entry.id == controller.currentEntryID ? .semibold : .regular)
                                .lineLimit(1)
                            Spacer()
                        }
                    }
                    .buttonStyle(.plain)
                }
                .listStyle(.plain)
            } else if controller.lyrics.isEmpty {
                VStack(spacing: 8) {
                    Spacer()
                    Image(systemName: "quote.bubble")
                        .font(.title2)
                        .foregroundStyle(.secondary)
                    Text("同目录未找到同名 .lrc 歌词文件")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(controller.lyrics) { line in
                            let isActive = line.id == controller.activeLyricIndex
                            VStack(alignment: .leading, spacing: 2) {
                                Text(line.text)
                                    .font(isActive ? .body.weight(.semibold) : .callout)
                                    .foregroundStyle(isActive ? Color.accentColor : .secondary)
                                if let tr = line.translation {
                                    Text(tr)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    .padding(.vertical, 6)
                }
            }
        }
        .padding(14)
        .frame(width: 340, height: 380)
    }

    private func formatClock(_ seconds: Double) -> String {
        guard seconds.isFinite && seconds >= 0 else { return "0:00" }
        let s = Int(seconds)
        let mins = s / 60
        let rem = s % 60
        return String(format: "%d:%02d", mins, rem)
    }
}
