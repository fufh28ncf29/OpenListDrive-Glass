import SwiftUI
import AVKit
#if canImport(MobileVLCKit)
import MobileVLCKit

@MainActor
final class VLCSession: ObservableObject {
    let player = VLCMediaPlayer()
    let surface = UIView()
    @Published var playing = false
    @Published var position: Double = 0
    @Published var length: Double = 0
    @Published var failed = false
    @Published var seekable = false

    func start(_ url: URL) {
        surface.backgroundColor = .black
        player.drawable = surface
        let media = VLCMedia(url: url)
        media.addOption(":network-caching=1500")
        player.media = media
        player.play()
    }

    func update() {
        playing = player.isPlaying
        seekable = player.isSeekable
        position = max(0, Double(player.time.intValue)/1000)
        length = max(0, Double(player.media?.length.intValue ?? 0)/1000)
        failed = player.state == .error
    }

    func stop() {
        player.stop()
        player.drawable = nil
        player.media = nil
    }
}

struct VLCSurface: UIViewRepresentable {
    let surface: UIView
    func makeUIView(context: Context) -> UIView { surface }
    func updateUIView(_ uiView: UIView, context: Context) {}
}

private struct CompatibleVideo: View {
    let url: URL
    let switchEngine: () -> Void
    @StateObject private var session = VLCSession()
    @State private var drag: Double?
    @State private var show = true
    @State private var lastTap = Date()
    @Environment(\.scenePhase) private var scene

    private func clock(_ value: Double) -> String {
        let n = max(0, Int(value))
        return String(format: "%02d:%02d:%02d", n / 3600, n / 60 % 60, n % 60)
    }

    var body: some View {
        ZStack {
            VLCSurface(surface: session.surface).allowsHitTesting(false)
            Color.clear.contentShape(Rectangle()).onTapGesture { lastTap = Date(); show.toggle() }
            if session.failed {
                Button("兼容播放失败 · 改用系统播放器", action: switchEngine).buttonStyle(.borderedProminent)
            }
            if show || !session.playing {
                VStack {
                    HStack {
                        Text("VLC").font(.caption.bold())
                        Spacer()
                        Button("系统解码", action: switchEngine)
                    }.padding(12).background(.black.opacity(0.48))
                    Spacer()
                    VStack {
                        Slider(value: Binding(get: { min(drag ?? session.position, max(1, session.length)) },
                                              set: { drag = $0; lastTap = Date() }),
                               in: 0...max(1, session.length), onEditingChanged: { editing in
                            if !editing, let target = drag {
                                session.player.position = Float(target / max(1, session.length))
                                drag = nil
                            }
                        }).disabled(!session.seekable || session.length <= 0)
                        HStack(spacing: 20) {
                            Text(clock(drag ?? session.position)).font(.caption.monospacedDigit())
                            Spacer()
                            Button { session.player.jumpBackward(10); lastTap = Date() } label: { Image(systemName:"gobackward.10") }
                            Button {
                                lastTap = Date()
                                if session.playing { session.player.pause() } else { session.player.play() }
                            } label: { Image(systemName: session.playing ? "pause.fill" : "play.fill") }
                            Button { session.player.jumpForward(10); lastTap = Date() } label: { Image(systemName:"goforward.10") }
                            Spacer()
                            Text(clock(session.length)).font(.caption.monospacedDigit())
                        }
                    }.padding(14).background(.black.opacity(0.62))
                }.foregroundStyle(.white).tint(.white)
            }
        }
        .background(Color.black)
        .task {
            session.start(url)
            while !Task.isCancelled {
                session.update()
                if session.playing && drag == nil && Date().timeIntervalSince(lastTap) > 4 { show = false }
                do { try await Task.sleep(for: .milliseconds(350)) } catch { break }
            }
        }
        .onChange(of: scene) { _, phase in if phase != .active { session.player.pause() } }
        .onDisappear { session.stop() }
    }
}
#endif

struct VideoStage: View {
    let entry: Entry
    let drive: Drive
    @State private var native: AVPlayer?
    @State private var compatible: Bool
    @State private var failed = false

    init(entry: Entry, drive: Drive) {
        self.entry = entry
        self.drive = drive
        _compatible = State(initialValue: !["mp4","mov","m4v","3gp"].contains(entry.ext))
    }

    private var useVLC: Bool {
        #if canImport(MobileVLCKit)
        return compatible
        #else
        return false
        #endif
    }

    var body: some View {
        ZStack {
            Color.black
            if useVLC {
                #if canImport(MobileVLCKit)
                CompatibleVideo(url: entry.proxy(drive.base)) { compatible = false }
                #endif
            } else {
                if let native, let item = native.currentItem {
                    VideoPlayer(player: native)
                        .onReceive(native.publisher(for: \.status)) { if $0 == .failed { failed = true } }
                        .onReceive(item.publisher(for: \.status)) { if $0 == .failed { failed = true } }
                }
                #if canImport(MobileVLCKit)
                Button(failed ? "播放失败 · 切换 VLC 兼容播放" : "VLC") {
                    native?.pause()
                    native = nil
                    compatible = true
                }
                .font(.caption.bold()).padding(9).background(.black.opacity(0.6), in: Capsule())
                .foregroundStyle(.white).padding(8)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: failed ? .center : .trailing)
                #endif
            }
        }
        .task(id: useVLC) {
            if !useVLC && native == nil {
                failed = false
                let p = makeAuthenticatedAVPlayer(entry: entry, drive: drive)
                native = p
                p.play()
            }
        }
        .onDisappear { native?.pause(); native = nil }
    }
}
