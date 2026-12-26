import AVKit
import SwiftUI
import UIKit
import WebKit
import CryptoKit

// Legacy preferences for migration and native configuration exchange only.

struct MobileCenterScope: Identifiable, Codable, Hashable {
    var id: String = UUID().uuidString
    var rootPath: String
    var kind: String // movie | tv | anime | video_personal | music | books
    var writebackNfo: Bool = true
}

@MainActor
final class MobileCentersStore: ObservableObject {
    static let shared = MobileCentersStore()
    @Published var scopes: [MobileCenterScope] = []
    @Published var tmdbApiKey: String = ""
    @Published var tmdbApiBase: String = "https://api.themoviedb.org/3"
    @Published var defaultWriteback: Bool = true

    private init() {
        if let d = UserDefaults.standard.data(forKey: "mob.centers.scopes.v1"), let v = try? JSONDecoder().decode([MobileCenterScope].self, from: d) { scopes = v }
        tmdbApiKey = UserDefaults.standard.string(forKey: "mob.centers.tmdb.key") ?? ""
        tmdbApiBase = UserDefaults.standard.string(forKey: "mob.centers.tmdb.base") ?? "https://api.themoviedb.org/3"
        if UserDefaults.standard.object(forKey: "mob.centers.wb") != nil {
            defaultWriteback = UserDefaults.standard.bool(forKey: "mob.centers.wb")
        }
    }

    func save() {
        if let d = try? JSONEncoder().encode(scopes) { UserDefaults.standard.set(d, forKey: "mob.centers.scopes.v1") }
        UserDefaults.standard.set(tmdbApiKey, forKey: "mob.centers.tmdb.key")
        UserDefaults.standard.set(tmdbApiBase, forKey: "mob.centers.tmdb.base")
        UserDefaults.standard.set(defaultWriteback, forKey: "mob.centers.wb")
    }
}

// MARK: - 3. iOS / iPhone Duo / iPad mini 8 Books & Comics Center (Unified WKURLSchemeHandler + Local Disk Cache — ZERO private WebKit KVC!)

private final class GlassIOSBookSchemeHandler: NSObject, WKURLSchemeHandler {
    let readerDir: URL
    let bookFileURL: URL
    let bookMime: String

    init(readerDir: URL, bookFileURL: URL, bookMime: String) {
        self.readerDir = readerDir
        self.bookFileURL = bookFileURL
        self.bookMime = bookMime
    }

    func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
        guard let reqURL = urlSchemeTask.request.url else {
            urlSchemeTask.didFailWithError(URLError(.badURL))
            return
        }
        let path = reqURL.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let targetURL: URL
        let mime: String
        if path == "book" {
            targetURL = bookFileURL
            mime = bookMime
        } else {
            let fileName = path.isEmpty ? "glass-reader.html" : path
            targetURL = readerDir.appendingPathComponent(fileName)
            if fileName.hasSuffix(".html") { mime = "text/html; charset=utf-8" }
            else if fileName.hasSuffix(".js") || fileName.hasSuffix(".mjs") { mime = "application/javascript; charset=utf-8" }
            else if fileName.hasSuffix(".css") { mime = "text/css; charset=utf-8" }
            else if fileName.hasSuffix(".json") { mime = "application/json; charset=utf-8" }
            else { mime = "application/octet-stream" }
        }
        guard let data = try? Data(contentsOf: targetURL) else {
            if let notFound = HTTPURLResponse(url: reqURL, statusCode: 404, httpVersion: "HTTP/1.1", headerFields: ["Access-Control-Allow-Origin": "*"]) {
                urlSchemeTask.didReceive(notFound)
            }
            urlSchemeTask.didFinish()
            return
        }
        let headers: [String: String] = [
            "Content-Type": mime,
            "Content-Length": "\(data.count)",
            "Access-Control-Allow-Origin": "*",
            "Cache-Control": "no-store"
        ]
        if let resp = HTTPURLResponse(url: reqURL, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers) {
            urlSchemeTask.didReceive(resp)
            urlSchemeTask.didReceive(data)
            urlSchemeTask.didFinish()
        } else {
            urlSchemeTask.didFailWithError(URLError(.cannotDecodeContentData))
        }
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {}
}

private struct MobileBookWebView: UIViewRepresentable {
    let bookLocalURL: URL?
    let bookStreamURL: URL
    let fileName: String
    let savedCfi: String
    let onProgress: (String, Double) -> Void
    let onClose: () -> Void

    final class Coordinator: NSObject, WKScriptMessageHandler {
        let onProgress: (String, Double) -> Void
        let onClose: () -> Void
        weak var webView: WKWebView?
        var schemeHandler: GlassIOSBookSchemeHandler?
        init(onProgress: @escaping (String, Double) -> Void, onClose: @escaping () -> Void) {
            self.onProgress = onProgress
            self.onClose = onClose
        }
        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            guard let text = message.body as? String,
                  let data = text.data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
            let type = json["type"] as? String ?? "progress"
            if type == "close" {
                DispatchQueue.main.async { self.onClose() }
                return
            }
            if type == "progress" {
                onProgress(json["cfi"] as? String ?? "", json["fraction"] as? Double ?? 0)
            }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(onProgress: onProgress, onClose: onClose) }

    func makeUIView(context: Context) -> WKWebView {
        let ext = (fileName as NSString).pathExtension.lowercased()
        let cfg = WKWebViewConfiguration()
        cfg.userContentController.add(context.coordinator, name: "bookBridge")

        if ext != "pdf",
           let localBook = bookLocalURL,
           let readerDir = Bundle.main.resourceURL?.appendingPathComponent("BookReader"),
           FileManager.default.fileExists(atPath: readerDir.appendingPathComponent("glass-reader.html").path) {
            let mime: String = {
                switch ext {
                case "epub": return "application/epub+zip"
                case "txt", "md", "markdown": return "text/plain; charset=utf-8"
                case "cbz": return "application/vnd.comicbook+zip"
                default: return "application/octet-stream"
                }
            }()
            let handler = GlassIOSBookSchemeHandler(readerDir: readerDir, bookFileURL: localBook, bookMime: mime)
            context.coordinator.schemeHandler = handler
            cfg.setURLSchemeHandler(handler, forURLScheme: "glass-reader")
            let wv = WKWebView(frame: .zero, configuration: cfg)
            context.coordinator.webView = wv
            wv.scrollView.contentInsetAdjustmentBehavior = .never
            var comps = URLComponents(string: "glass-reader://app/glass-reader.html")
            comps?.queryItems = [
                URLQueryItem(name: "url", value: "glass-reader://app/book"),
                URLQueryItem(name: "name", value: fileName),
                URLQueryItem(name: "cfi", value: savedCfi),
                URLQueryItem(name: "showBack", value: "1")
            ]
            if let finalURL = comps?.url {
                wv.load(URLRequest(url: finalURL))
                return wv
            }
        }
        let wv = WKWebView(frame: .zero, configuration: cfg)
        context.coordinator.webView = wv
        wv.scrollView.contentInsetAdjustmentBehavior = .never
        wv.load(URLRequest(url: bookStreamURL))
        return wv
    }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
}

struct MobileBookReaderStage: View {
    let drive: Drive
    let book: Entry
    let onClose: () -> Void

    @State private var localURL: URL?
    @State private var errorText: String?

    private var ext: String { (book.name as NSString).pathExtension.lowercased() }
    private var savedKey: String { "mob.book.cfi.\(book.id)" }

    var body: some View {
        ZStack(alignment: .topLeading) {
            if ext == "pdf" {
                MobileBookWebView(
                    bookLocalURL: nil,
                    bookStreamURL: book.proxy(drive.base),
                    fileName: book.name,
                    savedCfi: "",
                    onProgress: { _, _ in },
                    onClose: onClose
                )
                .ignoresSafeArea()
                Button { onClose() } label: {
                    Image(systemName: "chevron.left").font(.callout.bold()).foregroundStyle(.white)
                        .padding(10).background(.black.opacity(0.45), in: Circle())
                }.padding(.leading, 14).padding(.top, 12)
            } else if let err = errorText {
                VStack(spacing: 12) {
                    Text("图书加载失败").font(.headline)
                    Text(err).font(.caption).foregroundStyle(.secondary)
                    Button("返回书架") { onClose() }.buttonStyle(.borderedProminent)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color(red: 0.96, green: 0.93, blue: 0.86))
            } else if let ready = localURL {
                MobileBookWebView(
                    bookLocalURL: ready,
                    bookStreamURL: book.proxy(drive.base),
                    fileName: book.name,
                    savedCfi: UserDefaults.standard.string(forKey: savedKey) ?? "",
                    onProgress: { cfi, frac in
                        if !cfi.isEmpty { UserDefaults.standard.set(cfi, forKey: savedKey) }
                        let siteID = drive.siteID
                        let remotePath = book.id
                        Task.detached {
                            let port = await MainActor.run { MobileGlassEngineClient.shared.port }
                            let token = await MainActor.run { MobileGlassEngineClient.shared.token }
                            guard port > 0, !token.isEmpty,
                                  let url = URL(string: "http://127.0.0.1:\(port)/v1/books/progress") else { return }
                            var req = URLRequest(url: url)
                            req.httpMethod = "POST"
                            req.timeoutInterval = 5
                            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
                            let payload: [String: Any] = [
                                "site_id": siteID,
                                "remote_path": remotePath,
                                "fraction": frac,
                                "cfi": cfi
                            ]
                            req.httpBody = try? JSONSerialization.data(withJSONObject: payload)
                            _ = try? await URLSession.shared.data(for: req)
                        }
                    },
                    onClose: onClose
                )
                .ignoresSafeArea()
            } else {
                VStack(spacing: 12) {
                    ProgressView()
                    Text("正在缓存「\((book.name as NSString).deletingPathExtension)」…")
                        .font(.subheadline.weight(.medium))
                    Button("取消") { onClose() }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color(red: 0.96, green: 0.93, blue: 0.86))
            }
        }
        .statusBarHidden(true)
        .task {
            guard ext != "pdf" else { return }
            let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            let dir = base.appendingPathComponent("OpenListBooks", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let hash = SHA256.hash(data: Data("\(book.id)|\(book.size)".utf8))
                .map { String(format: "%02x", $0) }.joined().prefix(24)
            let dest = dir.appendingPathComponent("\(hash).\(ext.isEmpty ? "bin" : ext)")
            let existing = (try? FileManager.default.attributesOfItem(atPath: dest.path)[.size] as? Int64) ?? 0
            if FileManager.default.fileExists(atPath: dest.path) && existing > 0 && (book.size <= 0 || existing == book.size) {
                localURL = dest
                return
            }
            var req = URLRequest(url: book.proxy(drive.base))
            if !drive.token.isEmpty { req.setValue(drive.token, forHTTPHeaderField: "Authorization") }
            do {
                let (tmp, resp) = try await Drive.session.download(for: req)
                if let http = resp as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                    errorText = "HTTP \(http.statusCode)"
                    return
                }
                try? FileManager.default.removeItem(at: dest)
                try FileManager.default.moveItem(at: tmp, to: dest)
                localURL = dest
            } catch {
                errorText = error.localizedDescription
            }
        }
    }
}
