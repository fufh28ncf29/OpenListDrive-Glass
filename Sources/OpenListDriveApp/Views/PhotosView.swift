import AppKit
import CryptoKit
import OpenListCore
import OpenListSDK
import OpenListService
import SwiftUI
import WebKit

/// Unified Apple Liquid Glass × Immich Cloud Photos Hub for macOS (including Touch MacBook Pro 2026):
/// Powered by the local unified Go resized-thumbnail engine (`/v1/photos/thumb` + `/v1/photos-ui`),
/// wired directly to native MediaTheaterWindowController video playback, batch downloads, and Synology Photos.
struct PhotosView: View {
    @Bindable var coordinator: AppCoordinator

    @State private var hubURL: URL?
    @State private var statusMessage = "正在启动时光相册统一缩略图引擎…"
    @State private var bootFailed = false
    @State private var refreshNonce = 0
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        ZStack {
            Color(nsColor: colorScheme == .dark ? NSColor(red: 0.031, green: 0.043, blue: 0.071, alpha: 1) : NSColor(red: 0.949, green: 0.961, blue: 0.980, alpha: 1))
                .ignoresSafeArea()

            if let hubURL {
                MacPhotosHubWebView(
                    address: hubURL,
                    refreshNonce: refreshNonce,
                    theme: colorScheme == .light ? "light" : "dark",
                    onMessage: { payload in handlePhotosBridgeMessage(payload) }
                )
            } else {
                VStack(spacing: 14) {
                    if !bootFailed {
                        ProgressView()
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
                            Task { await bootstrapAndLoad() }
                        }
                        .buttonStyle(.borderedProminent)
                    }
                }
                .padding(28)
            }
        }
        .task(id: coordinator.selectedSiteID) {
            await bootstrapAndLoad()
        }
    }

    private func bootstrapAndLoad() async {
        bootFailed = false
        hubURL = nil
        statusMessage = "正在启动时光相册统一缩略图引擎…"

        guard let site = coordinator.selectedSite,
              let client = coordinator.client(for: site.id) else {
            bootFailed = true
            statusMessage = "请先在左侧连接一个 OpenList 站点"
            return
        }

        await coordinator.photoLibrary.reload(siteID: site.id)

        let engine = GlassEngineClient.shared
        var port = await engine.port
        var token = await engine.token
        if port <= 0 {
            let root = (FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory)
                .appendingPathComponent("OpenListDriveGlass", isDirectory: true)
            _ = await engine.ensureStarted(dataDirectory: root)
            for _ in 0..<15 {
                port = await engine.port
                token = await engine.token
                if port > 0 && !token.isEmpty { break }
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
        }
        guard port > 0, !token.isEmpty else {
            bootFailed = true
            statusMessage = "未能启动本机统一引擎（glass-engine），请点击重试"
            return
        }

        let siteIDStr = site.id.uuidString
        let olToken = await client.currentToken() ?? ""
        let photoSources = coordinator.photoLibrary.sources.filter { $0.siteID == site.id }

        var scopePayloads: [[String: Any]] = []
        var seenRoots = Set<String>()
        for src in photoSources {
            if seenRoots.insert(src.remotePath.lowercased()).inserted {
                scopePayloads.append([
                    "scope_id": src.id.uuidString,
                    "site_id": siteIDStr,
                    "root_path": src.remotePath,
                    "kind": "photos",
                    "label": src.title
                ])
            }
        }

        var indexedFiles: [[String: Any]] = []
        var seenPaths = Set<String>()
        for asset in coordinator.photoLibrary.assets where asset.siteID == site.id {
            if seenPaths.insert(asset.remotePath.lowercased()).inserted {
                indexedFiles.append([
                    "site_id": siteIDStr,
                    "dir_path": asset.parentDir,
                    "remote_path": asset.remotePath,
                    "name": asset.name,
                    "is_dir": false,
                    "size": asset.size,
                    "modified": (asset.remoteModified ?? asset.takenAt).timeIntervalSince1970,
                    "sign": "",
                    "thumb": asset.remoteThumbURL ?? "",
                    "file_type": asset.mediaType == .video ? 2 : 5,
                    "provider": asset.provider ?? "",
                    "can_write": false
                ])
            }
        }

        if let db = coordinator.database, !photoSources.isEmpty {
            let exts: Set<String> = ["jpg", "jpeg", "png", "heic", "heif", "webp", "gif", "bmp", "avif", "dng", "mp4", "mov", "m4v", "mkv", "webm"]
            for sc in photoSources {
                if let hits = try? await db.queryIndexedFilesByExtensions(siteID: site.id, parentPath: sc.remotePath, extensions: exts) {
                    for h in hits where seenPaths.insert(h.path.lowercased()).inserted {
                        indexedFiles.append([
                            "site_id": siteIDStr,
                            "dir_path": h.parentPath,
                            "remote_path": h.path,
                            "name": h.name,
                            "is_dir": false,
                            "size": h.size,
                            "modified": h.modified?.timeIntervalSince1970 ?? 0,
                            "sign": h.sign,
                            "thumb": h.thumb,
                            "file_type": h.fileType,
                            "provider": h.provider ?? "",
                            "can_write": h.canWrite
                        ])
                    }
                }
            }
        }

        let body: [String: Any] = [
            "site_id": siteIDStr,
            "openlist_url": client.baseURL.absoluteString,
            "openlist_token": olToken,
            "scopes": scopePayloads,
            "files": indexedFiles
        ]

        if let bootURL = URL(string: "http://127.0.0.1:\(port)/v1/photos/bootstrap"),
           let data = try? JSONSerialization.data(withJSONObject: body) {
            var req = URLRequest(url: bootURL)
            req.httpMethod = "POST"
            req.timeoutInterval = 30
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            req.httpBody = data
            _ = try? await URLSession.shared.data(for: req)
        }

        let key = SHA256.hash(data: Data(("glass-photos:" + token).utf8))
            .map { String(format: "%02x", $0) }.joined()
        let encodedSite = siteIDStr.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? siteIDStr
        let theme = colorScheme == .light ? "light" : "dark"
        hubURL = URL(string: "http://127.0.0.1:\(port)/v1/photos-ui#key=\(key)&site_id=\(encodedSite)&platform=macos&theme=\(theme)")
    }

    private func handlePhotosBridgeMessage(_ payload: [String: Any]) {
        guard let msgType = payload["type"] as? String else { return }
        if msgType == "play_video" {
            guard let remotePath = payload["remote_path"] as? String, !remotePath.isEmpty else { return }
            let name = (payload["name"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                ?? (remotePath as NSString).lastPathComponent
            let sign = payload["sign"] as? String ?? ""
            let size = (payload["size"] as? NSNumber)?.int64Value ?? 0
            let target = RemoteFileItem(
                name: name,
                path: remotePath,
                size: size,
                isDir: false,
                modified: nil,
                created: nil,
                sign: sign,
                fileType: 2
            )
            MediaTheaterWindowController.shared.open(
                coordinator: coordinator,
                items: [target],
                initialItem: target,
                allDirectoryItems: [target]
            )
        } else if msgType == "download" {
            guard let remotePath = payload["remote_path"] as? String, !remotePath.isEmpty else { return }
            let name = (payload["name"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                ?? (remotePath as NSString).lastPathComponent
            let sign = payload["sign"] as? String ?? ""
            let size = (payload["size"] as? NSNumber)?.int64Value ?? 0
            let item = RemoteFileItem(
                name: name,
                path: remotePath,
                size: size,
                isDir: false,
                modified: nil,
                created: nil,
                sign: sign,
                fileType: 5
            )
            Task { await coordinator.downloadItemsBatch([item]) }
        } else if msgType == "open_synology" {
            coordinator.selectedSection = .devices
        } else if msgType == "scope_deleted", let rp = payload["root_path"] as? String, !rp.isEmpty {
            let matching = coordinator.photoLibrary.sources.filter { $0.remotePath.caseInsensitiveCompare(rp) == .orderedSame }
            for src in matching {
                Task { await coordinator.photoLibrary.removeSource(src) }
            }
        }
    }
}

private struct MacPhotosHubWebView: NSViewRepresentable {
    let address: URL
    let refreshNonce: Int
    let theme: String
    let onMessage: @MainActor ([String: Any]) -> Void

    @MainActor
    final class Coordinator: NSObject, WKScriptMessageHandler {
        var loadedURL: URL?
        var lastRefreshNonce: Int = 0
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

    func makeNSView(context: Context) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        cfg.userContentController.add(context.coordinator, name: "photosBridge")
        let wv = WKWebView(frame: .zero, configuration: cfg)
        wv.setValue(false, forKey: "drawsBackground")
        context.coordinator.loadedURL = address
        context.coordinator.lastTheme = theme
        wv.load(URLRequest(url: address))
        return wv
    }

    func updateNSView(_ nsView: WKWebView, context: Context) {
        context.coordinator.onMessage = onMessage
        if context.coordinator.loadedURL != address {
            context.coordinator.loadedURL = address
            context.coordinator.lastTheme = theme
            nsView.load(URLRequest(url: address))
            return
        }
        if context.coordinator.lastTheme != theme {
            context.coordinator.lastTheme = theme
            nsView.evaluateJavaScript("window.__glassPhotosSetTheme && window.__glassPhotosSetTheme('\(theme)')", completionHandler: nil)
        }
        if context.coordinator.lastRefreshNonce != refreshNonce {
            context.coordinator.lastRefreshNonce = refreshNonce
            nsView.evaluateJavaScript("window.__glassPhotosRefresh && window.__glassPhotosRefresh()", completionHandler: nil)
        }
    }

    static func dismantleNSView(_ nsView: WKWebView, coordinator: Coordinator) {
        nsView.configuration.userContentController.removeScriptMessageHandler(forName: "photosBridge")
    }
}
