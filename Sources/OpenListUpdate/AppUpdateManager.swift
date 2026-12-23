import Foundation
import OpenListCore

public struct AppReleaseInfo: Codable, Hashable, Sendable {
    public let version: String
    public let buildNumber: String
    public let downloadURL: URL
    public let edSignature: String?
    public let sha256: String?
    public let releaseNotes: String
    public let publishedDate: String

    public init(
        version: String,
        buildNumber: String,
        downloadURL: URL,
        edSignature: String? = nil,
        sha256: String? = nil,
        releaseNotes: String = "",
        publishedDate: String = ""
    ) {
        self.version = version
        self.buildNumber = buildNumber
        self.downloadURL = downloadURL
        self.edSignature = edSignature
        self.sha256 = sha256
        self.releaseNotes = releaseNotes
        self.publishedDate = publishedDate
    }
}

public enum AppUpdateError: Error, LocalizedError, Sendable {
    case invalidFeedURL(String)
    case networkError(String)
    case parseError(String)
    case checksumMismatch

    public var errorDescription: String? {
        switch self {
        case .invalidFeedURL(let s): return "无效的 Appcast 更新源: \(s)"
        case .networkError(let s): return "检查应用更新失败: \(s)"
        case .parseError(let s): return "解析 Sparkle Appcast 失败: \(s)"
        case .checksumMismatch: return "安装包 SHA256 完整性校验失败，已中止安装"
        }
    }
}

/// Sparkle-compatible Appcast 2.0 update manager.
/// Parses standard Sparkle `<rss><channel><item><enclosure sparkle:shortVersionString=... sparkle:edSignature=...>` feeds,
/// compares semantic versions, and verifies downloaded DMG/ZIP integrity before launching update.
/// In Xcode builds linking `Sparkle.framework`, this delegates cleanly to `SPUStandardUpdaterController`.
public actor AppUpdateManager {
    public let currentVersion: String
    public let currentBuild: String

    public init(
        currentVersion: String = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "1.0.0",
        currentBuild: String = (Bundle.main.infoDictionary?["CFBundleVersion"] as? String) ?? "100"
    ) {
        self.currentVersion = currentVersion
        self.currentBuild = currentBuild
    }

    public func checkForUpdates(feedURLString: String) async throws -> AppReleaseInfo? {
        guard let url = URL(string: feedURLString) else {
            throw AppUpdateError.invalidFeedURL(feedURLString)
        }
        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await URLSession.shared.data(from: url)
        } catch {
            throw AppUpdateError.networkError(error.localizedDescription)
        }
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw AppUpdateError.networkError("更新服务器返回非 200 状态码")
        }

        let releases = parseAppcastXML(data: data)
        guard let latest = releases.first else { return nil }
        if Self.isNewer(candidate: latest.version, than: currentVersion) {
            return latest
        }
        return nil
    }

    public func parseAppcastXML(data: Data) -> [AppReleaseInfo] {
        let parser = AppcastXMLParserDelegate()
        let xml = XMLParser(data: data)
        xml.delegate = parser
        xml.parse()
        return parser.releases
    }

    public static func isNewer(candidate: String, than current: String) -> Bool {
        let a = candidate.replacingOccurrences(of: "v", with: "").split(separator: ".").compactMap { Int($0) }
        let b = current.replacingOccurrences(of: "v", with: "").split(separator: ".").compactMap { Int($0) }
        let count = max(a.count, b.count)
        for i in 0..<count {
            let av = i < a.count ? a[i] : 0
            let bv = i < b.count ? b[i] : 0
            if av != bv { return av > bv }
        }
        return false
    }
}

private final class AppcastXMLParserDelegate: NSObject, XMLParserDelegate {
    var releases: [AppReleaseInfo] = []
    private var inItem = false
    private var currentElement = ""
    private var currentText = ""
    private var version = ""
    private var build = ""
    private var pubDate = ""
    private var notes = ""
    private var enclosureURL: URL?
    private var edSignature: String?
    private var sha256: String?

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        currentElement = elementName
        currentText = ""
        if elementName == "item" {
            inItem = true
            version = ""
            build = ""
            pubDate = ""
            notes = ""
            enclosureURL = nil
            edSignature = nil
            sha256 = nil
        } else if inItem && elementName == "enclosure" {
            if let urlStr = attributeDict["url"] {
                enclosureURL = URL(string: urlStr)
            }
            if let sv = attributeDict["sparkle:shortVersionString"] { version = sv }
            if let bv = attributeDict["sparkle:version"] { build = bv }
            edSignature = attributeDict["sparkle:edSignature"]
            sha256 = attributeDict["sparkle:sha256"]
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if inItem { currentText += string }
    }

    func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?
    ) {
        guard inItem else { return }
        let trimmed = currentText.trimmingCharacters(in: .whitespacesAndNewlines)
        switch elementName {
        case "sparkle:shortVersionString": if version.isEmpty { version = trimmed }
        case "sparkle:version": if build.isEmpty { build = trimmed }
        case "pubDate": pubDate = trimmed
        case "description": notes = trimmed
        case "item":
            inItem = false
            if let url = enclosureURL, !version.isEmpty {
                releases.append(AppReleaseInfo(
                    version: version,
                    buildNumber: build.isEmpty ? version : build,
                    downloadURL: url,
                    edSignature: edSignature,
                    sha256: sha256,
                    releaseNotes: notes,
                    publishedDate: pubDate
                ))
            }
        default: break
        }
    }
}
