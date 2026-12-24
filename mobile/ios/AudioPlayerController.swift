import AVFoundation
import MediaPlayer
import SwiftUI

enum MobileAudioRepeatMode {
    case off, all, one
}

struct MobileAudioQueueEntry: Identifiable, Hashable {
    let id: String
    let entry: Entry
    let title: String
    let folderPath: String
}

/// App-level continuous folder audio streaming player for iOS & LiveContainer.
/// Streams directly via authenticated OpenList proxy (`entry.proxy(drive.base)`) so Crypt mounts stay encrypted
/// and audio plays immediately without downloading to Quick Look.
@MainActor
final class MobileAudioPlayerController: ObservableObject {
    static let shared = MobileAudioPlayerController()

    @Published private(set) var queue: [MobileAudioQueueEntry] = []
    @Published private(set) var currentEntryID: String?
    @Published private(set) var isPlaying: Bool = false
    @Published private(set) var isShuffle: Bool = false
    @Published private(set) var repeatMode: MobileAudioRepeatMode = .all
    @Published private(set) var currentTime: Double = 0
    @Published private(set) var duration: Double = 0
    @Published private(set) var lyrics: [SharedCoreBridge.LyricLine] = []
    @Published private(set) var activeLyricIndex: Int = -1
    @Published var lrclibAutoFetchEnabled: Bool = true
    @Published private(set) var lyricSourceLabel: String = ""
    @Published var showExpandedSheet: Bool = false

    private var drive: Drive?
    private var folderSiblings: [Entry] = []
    private var player: AVPlayer?
    private var timeObserver: Any?
    private var endObserver: NSObjectProtocol?
    private var shuffleOrder: [String] = []
    private var generation: Int = 0
    private var lrcTask: Task<Void, Never>?
    private var commandsInstalled = false

    var currentEntry: MobileAudioQueueEntry? {
        guard let id = currentEntryID else { return nil }
        return queue.first { $0.id == id }
    }

    var currentIndex: Int {
        guard let id = currentEntryID else { return -1 }
        return queue.firstIndex { $0.id == id } ?? -1
    }

    var hasActiveTrack: Bool { currentEntry != nil }

    private init() {}

    func playFromFolder(drive: Drive, folderPath: String, entries: [Entry], startEntry: Entry) {
        self.drive = drive
        self.folderSiblings = entries
        configureAudioSession()
        installRemoteCommandsIfNeeded()

        var audioItems = entries.filter { !$0.is_dir && SharedCoreBridge.isAudioFileName($0.name) }
        if audioItems.isEmpty && !startEntry.is_dir {
            audioItems = [startEntry]
        }
        generation += 1
        let gen = generation
        queue = audioItems.enumerated().map { idx, item in
            let title = (item.name as NSString).deletingPathExtension
            return MobileAudioQueueEntry(
                id: "ios_\(gen)_\(idx)",
                entry: item,
                title: title.isEmpty ? item.name : title,
                folderPath: folderPath
            )
        }
        let target = queue.first { $0.entry.id == startEntry.id } ?? queue.first
        currentEntryID = target?.id
        if isShuffle { rebuildShuffleOrder(keeping: currentEntryID) }
        if let target {
            startEntryPlayback(target, expectedGeneration: gen)
        }
    }

    func selectEntry(_ id: String) {
        guard let target = queue.first(where: { $0.id == id }) else { return }
        generation += 1
        currentEntryID = id
        startEntryPlayback(target, expectedGeneration: generation)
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
        player.seek(to: CMTime(seconds: clamped, preferredTimescale: 600))
        currentTime = clamped
        activeLyricIndex = SharedCoreBridge.activeLyricIndex(lines: lyrics, positionMs: Int64(clamped * 1000))
        updateNowPlaying()
    }

    func toggleShuffle() {
        isShuffle.toggle()
        if isShuffle { rebuildShuffleOrder(keeping: currentEntryID) }
        else { shuffleOrder = [] }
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
        showExpandedSheet = false
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
    }

    private func startEntryPlayback(_ item: MobileAudioQueueEntry, expectedGeneration: Int) {
        lrcTask?.cancel()
        teardownPlayer()
        currentTime = 0
        duration = 0
        lyrics = []
        activeLyricIndex = -1
        guard let drive else { return }

        let streamURL = item.entry.proxy(drive.base)
        var options: [String: Any] = [:]
        if !drive.token.isEmpty {
            options["AVURLAssetHTTPHeaderFieldsKey"] = ["Authorization": drive.token]
        }
        let asset = AVURLAsset(url: streamURL, options: options)
        let playerItem = AVPlayerItem(asset: asset)
        let p = AVPlayer(playerItem: playerItem)
        player = p
        attachObservers(to: p, item: playerItem, expectedGeneration: expectedGeneration)
        p.play()
        isPlaying = true
        updateNowPlaying()
        loadSiblingLyrics(for: item, drive: drive, expectedGeneration: expectedGeneration)
    }

    private func loadSiblingLyrics(for item: MobileAudioQueueEntry, drive: Drive, expectedGeneration: Int) {
        let stem = (item.entry.name as NSString).deletingPathExtension
        guard !stem.isEmpty else { return }
        let stemLower = stem.lowercased()
        let lrcEntry = folderSiblings.first(where: { c in
            guard !c.is_dir else { return false }
            let lower = c.name.lowercased()
            return lower == "\(stemLower).lrc" || (lower.hasSuffix(".lrc") && lower.hasPrefix("\(stemLower)."))
        })
        let allowLrclib = self.lrclibAutoFetchEnabled

        lrcTask = Task {
            if let lrcEntry {
                var req = URLRequest(url: lrcEntry.proxy(drive.base))
                if !drive.token.isEmpty { req.setValue(drive.token, forHTTPHeaderField: "Authorization") }
                req.timeoutInterval = 12
                if let (data, _) = try? await Drive.session.data(for: req),
                   data.count <= 512 * 1024, let raw = String(data: data, encoding: .utf8),
                   !Task.isCancelled, expectedGeneration == self.generation {
                    let parsed = SharedCoreBridge.parseLrc(raw)
                    if !parsed.isEmpty {
                        self.lyrics = parsed
                        self.lyricSourceLabel = "本地 .lrc"
                        self.activeLyricIndex = SharedCoreBridge.activeLyricIndex(lines: parsed, positionMs: Int64(self.currentTime * 1000))
                        return
                    }
                }
            }
            guard allowLrclib else { return }
            let cleaned = stem.replacingOccurrences(of: #"^\s*\d{1,3}[\s._-]+"#, with: "", options: .regularExpression)
            if let eng = await MobileGlassEngineClient.shared.fetchOnlineLyrics(artist: "", title: cleaned, fileName: item.entry.name),
               let lines = eng.lines, !lines.isEmpty,
               !Task.isCancelled, expectedGeneration == self.generation {
                let parsed = lines.enumerated().map { idx, l in
                    SharedCoreBridge.LyricLine(id: idx, timeMs: l.time_ms, text: l.text, translation: l.translation)
                }
                self.lyrics = parsed
                self.lyricSourceLabel = eng.source == "netease" ? "网易云双语歌词" : (eng.source == "qqmusic" ? "QQ 音乐双语歌词" : "LRCLIB 同步歌词")
                self.activeLyricIndex = SharedCoreBridge.activeLyricIndex(lines: parsed, positionMs: Int64(self.currentTime * 1000))
                return
            }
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
            // NetEase Cloud Music fallback with bilingual translation (inspired by BetterLyrics / SPlayer)
            if let surl = URL(string: "https://music.163.com/api/search/get?type=1&limit=3&s=\(q)") {
                var sreq = URLRequest(url: surl)
                sreq.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
                sreq.setValue("https://music.163.com/", forHTTPHeaderField: "Referer")
                if let (sd, _) = try? await URLSession.shared.data(for: sreq),
                   let sroot = try? JSONSerialization.jsonObject(with: sd) as? [String: Any],
                   let songs = (sroot["result"] as? [String: Any])?["songs"] as? [[String: Any]],
                   let songId = songs.first?["id"] as? Int64,
                   let lurl = URL(string: "https://music.163.com/api/song/lyric?id=\(songId)&lv=1&tv=1") {
                    var lreq = URLRequest(url: lurl)
                    lreq.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
                    lreq.setValue("https://music.163.com/", forHTTPHeaderField: "Referer")
                    if let (ld, _) = try? await URLSession.shared.data(for: lreq),
                       let lroot = try? JSONSerialization.jsonObject(with: ld) as? [String: Any],
                       let mainLrc = (lroot["lrc"] as? [String: Any])?["lyric"] as? String,
                       !Task.isCancelled, expectedGeneration == self.generation {
                        let parsed = SharedCoreBridge.parseLrc(mainLrc)
                        if !parsed.isEmpty {
                            self.lyrics = parsed
                            self.lyricSourceLabel = "网易云同步歌词"
                            self.activeLyricIndex = SharedCoreBridge.activeLyricIndex(lines: parsed, positionMs: Int64(self.currentTime * 1000))
                        }
                    }
                }
            }
        }
    }

    private func configureAudioSession() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .default)
        try? session.setActive(true)
    }

    private func attachObservers(to player: AVPlayer, item: AVPlayerItem, expectedGeneration: Int) {
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.4, preferredTimescale: 600), queue: .main) { [weak self] time in
            Task { @MainActor [weak self] in
                guard let self, self.generation == expectedGeneration else { return }
                let secs = time.seconds
                if secs.isFinite && secs >= 0 { self.currentTime = secs }
                let dur = item.duration.seconds
                if dur.isFinite && dur > 0 { self.duration = dur }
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
        guard let current = currentEntry else {
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
            return
        }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: current.title,
            MPMediaItemPropertyAlbumTitle: current.folderPath,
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

/// Floating Apple Liquid Glass mini-player capsule for iOS & LiveContainer.
struct MobileLiquidGlassMiniPlayer: View {
    @ObservedObject var controller = MobileAudioPlayerController.shared
    @State private var sheetTab = 0

    var body: some View {
        if let track = controller.currentEntry {
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Color.accentColor.gradient)
                        .frame(width: 36, height: 36)
                    Image(systemName: "music.note")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.white)
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text(track.title)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                    if controller.activeLyricIndex >= 0 && controller.activeLyricIndex < controller.lyrics.count {
                        Text(controller.lyrics[controller.activeLyricIndex].text)
                            .font(.caption2)
                            .foregroundStyle(Color.accentColor)
                            .lineLimit(1)
                    } else {
                        Text("\(max(controller.currentIndex + 1, 0))/\(controller.queue.count) · \(track.folderPath)")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                .contentShape(Rectangle())
                .onTapGesture { controller.showExpandedSheet = true }

                Spacer(minLength: 4)

                Button { controller.togglePlayPause() } label: {
                    Image(systemName: controller.isPlaying ? "pause.fill" : "play.fill")
                        .font(.body.weight(.semibold))
                        .frame(width: 32, height: 32)
                }
                .buttonStyle(.plain)

                Button { controller.next(userInitiated: true) } label: {
                    Image(systemName: "forward.fill")
                        .font(.subheadline)
                        .frame(width: 28, height: 32)
                }
                .buttonStyle(.plain)

                Button { controller.stopAndClose() } label: {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 26, height: 32)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .liquidGlassCapsule(interactive: true)
            .shadow(color: .black.opacity(0.16), radius: 14, x: 0, y: 6)
            .padding(.horizontal, 14)
            .sheet(isPresented: $controller.showExpandedSheet) {
                expandedPlayerSheet(track: track)
            }
        }
    }

    private func expandedPlayerSheet(track: MobileAudioQueueEntry) -> some View {
        NavigationStack {
            VStack(spacing: 16) {
                VStack(spacing: 4) {
                    Text(track.title)
                        .font(.title3.weight(.bold))
                        .multilineTextAlignment(.center)
                        .lineLimit(2)
                    Text(track.folderPath)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(.top, 8)

                VStack(spacing: 4) {
                    Slider(
                        value: Binding(get: { controller.currentTime }, set: { controller.seek(to: $0) }),
                        in: 0...max(controller.duration, 1)
                    )
                    HStack {
                        Text(formatClock(controller.currentTime))
                        Spacer()
                        Text(formatClock(controller.duration))
                    }
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                }

                HStack(spacing: 28) {
                    Button { controller.toggleShuffle() } label: {
                        Image(systemName: "shuffle")
                            .foregroundStyle(controller.isShuffle ? Color.accentColor : .secondary)
                    }
                    Button { controller.previous() } label: {
                        Image(systemName: "backward.fill").font(.title3)
                    }
                    Button { controller.togglePlayPause() } label: {
                        Image(systemName: controller.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                            .font(.system(size: 46))
                            .foregroundStyle(Color.accentColor)
                    }
                    Button { controller.next(userInitiated: true) } label: {
                        Image(systemName: "forward.fill").font(.title3)
                    }
                    Button { controller.cycleRepeat() } label: {
                        Image(systemName: controller.repeatMode == .one ? "repeat.1" : "repeat")
                            .foregroundStyle(controller.repeatMode == .off ? .secondary : Color.accentColor)
                    }
                }
                .buttonStyle(.plain)

                Picker("", selection: $sheetTab) {
                    Text("播放队列 (\(controller.queue.count))").tag(0)
                    Text("歌词").tag(1)
                }
                .pickerStyle(.segmented)

                if sheetTab == 0 {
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
                            }
                        }
                        .buttonStyle(.plain)
                    }
                    .listStyle(.plain)
                } else if controller.lyrics.isEmpty {
                    Spacer()
                    Text("同目录未找到同名 .lrc 歌词文件")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Spacer()
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 12) {
                            ForEach(controller.lyrics) { line in
                                let active = line.id == controller.activeLyricIndex
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(line.text)
                                        .font(active ? .body.weight(.semibold) : .callout)
                                        .foregroundStyle(active ? Color.accentColor : .secondary)
                                    if let tr = line.translation {
                                        Text(tr).font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                        .padding(.vertical, 8)
                    }
                }
            }
            .padding(.horizontal, 18)
            .navigationTitle("正在播放")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { controller.showExpandedSheet = false }
                }
            }
        }
    }

    private func formatClock(_ seconds: Double) -> String {
        guard seconds.isFinite && seconds >= 0 else { return "0:00" }
        let s = Int(seconds)
        return String(format: "%d:%02d", s / 60, s % 60)
    }
}
