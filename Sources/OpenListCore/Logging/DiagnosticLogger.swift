import Foundation
import OSLog

/// Unified structured, auto-redacting logger backed by Apple OSLog + rotating persistent log file in the shared container.
public final class DiagnosticLogger: @unchecked Sendable {
    public static let shared = DiagnosticLogger()

    private let osLogger = Logger(subsystem: "io.openlistdrive.app", category: "General")
    private let queue = DispatchQueue(label: "io.openlistdrive.logger", qos: .utility)
    public let logFileURL: URL
    private let dateFormatter: ISO8601DateFormatter
    private var ring: [String] = []

    public var verboseEnabled: Bool {
        get {
            if UserDefaults.standard.object(forKey: "openlist.mac.verbose_logs") == nil { return true }
            return UserDefaults.standard.bool(forKey: "openlist.mac.verbose_logs")
        }
        set {
            UserDefaults.standard.set(newValue, forKey: "openlist.mac.verbose_logs")
            info("Diagnostics", "Verbose debug logging \(newValue ? "ENABLED" : "DISABLED")")
        }
    }

    public init(container: SharedContainer = SharedContainer()) {
        self.logFileURL = container.logsDirectoryURL.appendingPathComponent("openlistdrive.log")
        let df = ISO8601DateFormatter()
        df.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        self.dateFormatter = df
    }

    public func debug(_ category: String, _ message: String) {
        guard verboseEnabled else { return }
        let safe = Self.redact(message)
        osLogger.debug("[\(category, privacy: .public)] \(safe, privacy: .public)")
        appendLine("DEBUG", category, safe)
    }

    public func info(_ category: String, _ message: String) {
        let safe = Self.redact(message)
        osLogger.info("[\(category, privacy: .public)] \(safe, privacy: .public)")
        appendLine("INFO", category, safe)
    }

    public func warning(_ category: String, _ message: String) {
        let safe = Self.redact(message)
        osLogger.warning("[\(category, privacy: .public)] \(safe, privacy: .public)")
        appendLine("WARN", category, safe)
    }

    public func error(_ category: String, _ message: String) {
        let safe = Self.redact(message)
        osLogger.error("[\(category, privacy: .public)] \(safe, privacy: .public)")
        appendLine("ERROR", category, safe)
    }

    public func readRecentLines(maxLines: Int = 500) -> [String] {
        queue.sync {
            if !ring.isEmpty { return Array(ring.suffix(maxLines)) }
            guard let text = try? String(contentsOf: logFileURL, encoding: .utf8) else { return [] }
            let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
            return Array(lines.suffix(maxLines))
        }
    }

    public func exportDiagnosticReport(extraContext: String = "") -> URL? {
        let desktop = FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let df = DateFormatter()
        df.dateFormat = "yyyyMMdd-HHmmss"
        let outURL = desktop.appendingPathComponent("OpenListDrive-macOS-Diagnostics-\(df.string(from: Date())).log")
        let lines = readRecentLines(maxLines: 1500)
        var body = """
        ========================================================
        OpenList Drive macOS 详细诊断日志包（敏感凭据已自动脱敏）
        ========================================================
        导出时间: \(dateFormatter.string(from: Date()))
        macOS: \(ProcessInfo.processInfo.operatingSystemVersionString)
        Verbose: \(verboseEnabled)
        日志文件: \(logFileURL.path)
        \(extraContext.isEmpty ? "" : "\n--- 运行上下文 ---\n\(extraContext)\n")
        === 最近运行与调试日志 (\(lines.count) 条) ===
        \(lines.joined(separator: "\n"))
        """
        body = Self.redact(body)
        do {
            try body.write(to: outURL, atomically: true, encoding: .utf8)
            info("Diagnostics", "Exported macOS diagnostic log to \(outURL.lastPathComponent)")
            return outURL
        } catch {
            return nil
        }
    }

    public static func redact(_ text: String) -> String {
        var out = text
        let patterns = [
            #"(?i)(authorization\s*[:=]\s*)(?:bearer\s+)?[A-Za-z0-9._\-]+"#,
            #"(?i)(token["']?\s*[:=]\s*["']?)[A-Za-z0-9._\-]{8,}"#,
            #"(?i)(password["']?\s*[:=]\s*["']?)[^"'\s,&}]+"#,
            #"(?i)(sign=)[^&\s"']+"#
        ]
        for p in patterns {
            out = out.replacingOccurrences(of: p, with: "$1[REDACTED]", options: .regularExpression)
        }
        return out
    }

    private func appendLine(_ level: String, _ category: String, _ message: String) {
        let line = "\(dateFormatter.string(from: Date())) [\(level)] [\(category)] \(message)"
        queue.async { [logFileURL] in
            self.ring.append(line)
            if self.ring.count > 2500 { self.ring.removeFirst(self.ring.count - 2500) }
            if let attrs = try? FileManager.default.attributesOfItem(atPath: logFileURL.path),
               let size = attrs[.size] as? Int64, size > 10 * 1024 * 1024 {
                let rotated = logFileURL.deletingLastPathComponent().appendingPathComponent("openlistdrive.prev.log")
                try? FileManager.default.removeItem(at: rotated)
                try? FileManager.default.moveItem(at: logFileURL, to: rotated)
            }
            if let data = (line + "\n").data(using: .utf8) {
                if FileManager.default.fileExists(atPath: logFileURL.path),
                   let handle = try? FileHandle(forWritingTo: logFileURL) {
                    _ = try? handle.seekToEnd()
                    try? handle.write(contentsOf: data)
                    try? handle.close()
                } else {
                    try? data.write(to: logFileURL, options: .atomic)
                }
            }
        }
    }
}
