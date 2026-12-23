import Foundation
#if canImport(OpenListSharedCore)
import OpenListSharedCore
#endif

/// Bridge to the shared Kotlin Multiplatform `OpenListSharedCore.xcframework` on macOS.
/// Uses the KMP static framework when linked and falls back cleanly for standalone SwiftPM builds.
public enum SharedCoreBridge {
    public static var coreVersion: String {
        #if canImport(OpenListSharedCore)
        return LiquidGlassTokens.shared.CORE_VERSION
        #else
        return "1.0.0-glass"
        #endif
    }

    public static func normalizePath(_ raw: String?) -> String {
        #if canImport(OpenListSharedCore)
        return OpenListSharedCore.OpenListPath.shared.normalize(raw: raw)
        #else
        return OpenListPath.normalize(raw ?? "/")
        #endif
    }

    public static func requiresWebDAVNativeProxy(driver: String, webdavPolicy: String, disabled: Bool) -> Bool {
        #if canImport(OpenListSharedCore)
        return DriverCapabilityMatrix.shared.requiresWebDavNativeProxy(
            driver: driver,
            webDavPolicy: webdavPolicy,
            disabled: disabled
        )
        #else
        if disabled { return false }
        let d = driver.lowercased()
        let needs = d == "quark" || d == "quarkoruc" || d == "uc" || d.hasPrefix("baidunetdisk") || d.hasPrefix("115")
        return needs && webdavPolicy.lowercased() != "native_proxy"
        #endif
    }

    public static func isAudioFileName(_ name: String) -> Bool {
        #if canImport(OpenListSharedCore)
        return AudioQueueReducer.shared.isAudioFileName(name: name)
        #else
        let ext = (name as NSString).pathExtension.lowercased()
        return ["mp3", "flac", "m4a", "aac", "wav", "ogg", "opus", "alac", "wma", "aiff", "aif", "ape", "dsf", "dff", "mka"].contains(ext)
        #endif
    }

    public struct LyricLine: Identifiable, Hashable, Sendable {
        public let id: Int
        public let timeMs: Int64
        public let text: String
        public let translation: String?
    }

    public static func parseLrc(_ raw: String) -> [LyricLine] {
        #if canImport(OpenListSharedCore)
        let doc = LrcParser.shared.parse(raw: raw)
        return doc.lines.enumerated().map { idx, line in
            LyricLine(id: idx, timeMs: line.timeMs, text: line.text, translation: line.translation)
        }
        #else
        return parseLrcFallback(raw)
        #endif
    }

    public static func activeLyricIndex(lines: [LyricLine], positionMs: Int64) -> Int {
        guard !lines.isEmpty, positionMs >= lines[0].timeMs else { return -1 }
        var lo = 0, hi = lines.count - 1, ans = 0
        while lo <= hi {
            let mid = (lo + hi) >> 1
            if lines[mid].timeMs <= positionMs { ans = mid; lo = mid + 1 }
            else { hi = mid - 1 }
        }
        return ans
    }

    private static func parseLrcFallback(_ raw: String) -> [LyricLine] {
        guard !raw.isEmpty else { return [] }
        var offsetMs: Int64 = 0
        var entries: [(Int64, String)] = []
        let regex = try? NSRegularExpression(pattern: #"\[(\d{1,3}):(\d{2})(?:[.:](\d{1,3}))?\]"#)
        for rawLine in raw.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n") {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { continue }
            if trimmed.lowercased().hasPrefix("[offset:"), trimmed.hasSuffix("]") {
                let val = String(trimmed.dropFirst(8).dropLast()).trimmingCharacters(in: .whitespaces)
                if let o = Int64(val) { offsetMs = o }
                continue
            }
            guard let regex else { continue }
            let ns = trimmed as NSString
            let matches = regex.matches(in: trimmed, range: NSRange(location: 0, length: ns.length))
            if matches.isEmpty { continue }
            let text = regex.stringByReplacingMatches(in: trimmed, range: NSRange(location: 0, length: ns.length), withTemplate: "")
                .trimmingCharacters(in: .whitespaces)
            if text.isEmpty { continue }
            for m in matches {
                let mins = Int64(ns.substring(with: m.range(at: 1))) ?? 0
                let secs = Int64(ns.substring(with: m.range(at: 2))) ?? 0
                var ms: Int64 = 0
                if m.range(at: 3).location != NSNotFound {
                    let frac = ns.substring(with: m.range(at: 3))
                    if frac.count == 1 { ms = (Int64(frac) ?? 0) * 100 }
                    else if frac.count == 2 { ms = (Int64(frac) ?? 0) * 10 }
                    else { ms = Int64(frac.prefix(3)) ?? 0 }
                }
                entries.append((mins * 60_000 + secs * 1_000 + ms, text))
            }
        }
        let sorted = entries.map { (max(0, $0.0 - offsetMs), $0.1) }.sorted { $0.0 < $1.0 }
        var out: [LyricLine] = []
        for (ts, text) in sorted {
            if let last = out.last, last.timeMs == ts, last.translation == nil, last.text != text {
                out[out.count - 1] = LyricLine(id: last.id, timeMs: last.timeMs, text: last.text, translation: text)
            } else {
                out.append(LyricLine(id: out.count, timeMs: ts, text: text, translation: nil))
            }
        }
        return out
    }
}
