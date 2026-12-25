import CryptoKit
import SwiftUI
import UIKit
import WebKit

/// Unified Apple Liquid Glass × Immich Cloud Photos Hub for iOS (iPhone Duo Foldable & iPad mini 8):
/// Powered by the local unified Go resized-thumbnail engine (`/v1/photos/thumb` + `/v1/photos-ui`),
/// with dynamic safe-area adaptation, two-finger pinch zoom, native video playback, and system share/save.
struct PhotosView: View {
    let drive: Drive
    @Binding var albumRoot: String
    var hasBottomTabBar: Bool = true
    var onOpenSynology: (() -> Void)? = nil

    @State private var hubURL: URL?
    @State private var statusMessage = "正在启动时光相册统一缩略图引擎…"
    @State private var bootFailed = false
    @State private var playingEntry: Entry?
    @State private var shareItem: PhotosSharePayload?
    @State private var refreshNonce = 0
    @Environment(\.colorScheme) private var colorScheme

    private struct PhotosSharePayload: Identifiable {
        let id = UUID()
        let url: URL
    }

    var body: some View {
        GeometryReader { geo in
            let safeTop = Int(geo.safeAreaInsets.top)
            let safeBottom = Int(geo.safeAreaInsets.bottom) + (hasBottomTabBar ? 68 : 12)
            let theme = colorScheme == .light ? "light" : "dark"
            ZStack {
                Color(red: colorScheme == .light ? 0.949 : 0.031,
                      green: colorScheme == .light ? 0.961 : 0.043,
                      blue: colorScheme == .light ? 0.980 : 0.071)
                    .ignoresSafeArea()

                if let hubURL {
                    IOSPhotosHubWebView(
                        address: hubURL,
                        refreshNonce: refreshNonce,
                        safeTop: safeTop,
                        safeBottom: safeBottom,
                        theme: theme,
                        onMessage: { payload in handlePhotosBridgeMessage(payload) }
                    )
                    .ignoresSafeArea()
                } else {
                    VStack(spacing: 14) {
                        if !bootFailed {
                            ProgressView().tint(.white)
                        } else {
                            Image(systemName: "photo.on.rectangle.angled")
                                .font(.system(size: 38))
                                .foregroundStyle(.secondary)
                        }
                        Text(statusMessage)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                        if bootFailed {
                            Button("重新连接时光相册") {
                                Task {
                                    await bootstrapAndLoad(safeTop: safeTop, safeBottom: safeBottom)
                                }
                            }
                            .buttonStyle(.borderedProminent)
                        }
                    }
                    .padding(28)
                }
            }
            .task(id: drive.siteID) {
                await bootstrapAndLoad(safeTop: safeTop, safeBottom: safeBottom)
            }
        }
        .fullScreenCover(item: $playingEntry, onDismiss: { refreshNonce += 1 }) { entry in
            DirectVideoPlayerSheet(entry: entry, drive: drive)
        }
        .sheet(item: $shareItem) { item in
            ShareSheet(items: [item.url])
        }
    }

    private func bootstrapAndLoad(safeTop: Int, safeBottom: Int) async {
        bootFailed = false
        hubURL = nil
        statusMessage = "正在启动时光相册统一缩略图引擎…"

        let engine = MobileGlassEngineClient.shared
        for _ in 0..<20 {
            if engine.port > 0 && !engine.token.isEmpty { break }
            try? await Task.sleep(nanoseconds: 150_000_000)
        }
        let port = engine.port
        let token = engine.token
        guard port > 0, !token.isEmpty else {
            bootFailed = true
            statusMessage = "本机统一引擎尚未就绪，请稍候点击重试"
            return
        }

        var scopePayloads: [[String: Any]] = []
        let trimmedRoot = albumRoot.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedRoot.isEmpty && trimmedRoot != "/" {
            scopePayloads.append([
                "site_id": drive.siteID,
                "root_path": trimmedRoot,
                "kind": "photos",
                "label": (trimmedRoot as NSString).lastPathComponent
            ])
        }

        let body: [String: Any] = [
            "site_id": drive.siteID,
            "openlist_url": drive.base.absoluteString,
            "openlist_token": drive.token,
            "scopes": scopePayloads
        ]

        if let bootURL = URL(string: "http://127.0.0.1:\(port)/v1/photos/bootstrap"),
           let data = try? JSONSerialization.data(withJSONObject: body) {
            var req = URLRequest(url: bootURL)
            req.httpMethod = "POST"
            req.timeoutInterval = 25
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            req.httpBody = data
            _ = try? await URLSession.shared.data(for: req)
        }

        let key = SHA256.hash(data: Data(("glass-photos:" + token).utf8))
            .map { String(format: "%02x", $0) }.joined()
        let encodedSite = drive.siteID.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? drive.siteID
        let theme = colorScheme == .light ? "light" : "dark"
        hubURL = URL(string: "http://127.0.0.1:\(port)/v1/photos-ui#key=\(key)&site_id=\(encodedSite)&platform=ios&safe_top=\(safeTop)&safe_bottom=\(safeBottom)&theme=\(theme)")
    }

    private func handlePhotosBridgeMessage(_ payload: [String: Any]) {
        guard let msgType = payload["type"] as? String else { return }
        if msgType == "play_video" {
            guard let remotePath = payload["remote_path"] as? String, !remotePath.isEmpty else { return }
            let dir = (remotePath as NSString).deletingLastPathComponent
            let name = (payload["name"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                ?? (remotePath as NSString).lastPathComponent
            let sign = payload["sign"] as? String ?? ""
            let size = (payload["size"] as? NSNumber)?.int64Value ?? 0
            playingEntry = Entry(
                name: name,
                is_dir: false,
                size: size,
                modified: nil,
                sign: sign,
                thumb: nil,
                raw_url: nil,
                folder: dir.isEmpty ? "/" : dir,
                provider: nil
            )
        } else if msgType == "download" {
            guard let remotePath = payload["remote_path"] as? String, !remotePath.isEmpty else { return }
            let dir = (remotePath as NSString).deletingLastPathComponent
            let name = (payload["name"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                ?? (remotePath as NSString).lastPathComponent
            let sign = payload["sign"] as? String ?? ""
            let size = (payload["size"] as? NSNumber)?.int64Value ?? 0
            let entry = Entry(
                name: name,
                is_dir: false,
                size: size,
                modified: nil,
                sign: sign,
                thumb: nil,
                raw_url: nil,
                folder: dir.isEmpty ? "/" : dir,
                provider: nil
            )
            Task {
                if let fileURL = try? await drive.downloadToFile(entry: entry, progress: { _ in }) {
                    await MainActor.run { shareItem = PhotosSharePayload(url: fileURL) }
                }
            }
        } else if msgType == "open_synology" {
            onOpenSynology?()
        }
    }
}

private struct IOSPhotosHubWebView: UIViewRepresentable {
    let address: URL
    let refreshNonce: Int
    let safeTop: Int
    let safeBottom: Int
    let theme: String
    let onMessage: @MainActor ([String: Any]) -> Void

    @MainActor
    final class Coordinator: NSObject, WKScriptMessageHandler {
        var loadedURL: URL?
        var lastRefreshNonce: Int = 0
        var lastSafeTop: Int = -1
        var lastSafeBottom: Int = -1
        var lastTheme: String = ""
        var onMessage: @MainActor ([String: Any]) -> Void

        init(onMessage: @escaping @MainActor ([String: Any]) -> Void) {
            self.onMessage = onMessage
        }

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            guard message.name == "photosBridge" else { return }
            if let dict = message.body as? [String: Any] {
                onMessage(dict)
            } else if let str = message.body as? String,
                      let data = str.data(using: .utf8),
                      let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                onMessage(dict)
            }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(onMessage: onMessage) }

    func makeUIView(context: Context) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        cfg.allowsInlineMediaPlayback = true
        cfg.userContentController.add(context.coordinator, name: "photosBridge")
        let wv = WKWebView(frame: .zero, configuration: cfg)
        let bg = UIColor(red: 8.0 / 255.0, green: 11.0 / 255.0, blue: 18.0 / 255.0, alpha: 1.0)
        wv.isOpaque = false
        wv.backgroundColor = bg
        wv.scrollView.backgroundColor = bg
        wv.scrollView.contentInsetAdjustmentBehavior = .never
        context.coordinator.loadedURL = address
        context.coordinator.lastSafeTop = safeTop
        context.coordinator.lastSafeBottom = safeBottom
        context.coordinator.lastTheme = theme
        wv.load(URLRequest(url: address))
        return wv
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {
        context.coordinator.onMessage = onMessage
        if context.coordinator.loadedURL != address {
            context.coordinator.loadedURL = address
            context.coordinator.lastSafeTop = safeTop
            context.coordinator.lastSafeBottom = safeBottom
            context.coordinator.lastTheme = theme
            uiView.load(URLRequest(url: address))
            return
        }
        if context.coordinator.lastSafeTop != safeTop || context.coordinator.lastSafeBottom != safeBottom {
            context.coordinator.lastSafeTop = safeTop
            context.coordinator.lastSafeBottom = safeBottom
            uiView.evaluateJavaScript("window.__glassPhotosSetSafeArea && window.__glassPhotosSetSafeArea(\(safeTop), \(safeBottom))", completionHandler: nil)
        }
        if context.coordinator.lastTheme != theme {
            context.coordinator.lastTheme = theme
            uiView.evaluateJavaScript("window.__glassPhotosSetTheme && window.__glassPhotosSetTheme('\(theme)')", completionHandler: nil)
        }
        if context.coordinator.lastRefreshNonce != refreshNonce {
            context.coordinator.lastRefreshNonce = refreshNonce
            uiView.evaluateJavaScript("window.__glassPhotosRefresh && window.__glassPhotosRefresh()", completionHandler: nil)
        }
    }

    static func dismantleUIView(_ uiView: WKWebView, coordinator: Coordinator) {
        uiView.configuration.userContentController.removeScriptMessageHandler(forName: "photosBridge")
    }
}
