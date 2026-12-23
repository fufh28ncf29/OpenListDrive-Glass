import Foundation
import OSLog

/// Unified structured logger backed by Apple OSLog + rotating persistent log file in the shared container.
public final class DiagnosticLogger: @unchecked Sendable {
    public static let shared = DiagnosticLogger()

    private let osLogger = Logger(subsystem: "io.openlistdrive.app", category: "General")
    private let queue = DispatchQueue(label: "io.openlistdrive.logger", qos: .utility)
    private let logFileURL: URL
    private let dateFormatter: ISO8601DateFormatter

    public init(container: SharedContainer = SharedContainer()) {
        self.logFileURL = container.logsDirectoryURL.appendingPathComponent("openlistdrive.log")
        let df = ISO8601DateFormatter()
        df.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        self.dateFormatter = df
    }

    public func info(_ category: String, _ message: String) {
        osLogger.info("[\(category, privacy: .public)] \(message, privacy: .public)")
        appendLine("INFO", category, message)
    }

    public func warning(_ category: String, _ message: String) {
        osLogger.warning("[\(category, privacy: .public)] \(message, privacy: .public)")
        appendLine("WARN", category, message)
    }

    public func error(_ category: String, _ message: String) {
        osLogger.error("[\(category, privacy: .public)] \(message, privacy: .public)")
        appendLine("ERROR", category, message)
    }

    public func readRecentLines(maxLines: Int = 300) -> [String] {
        queue.sync {
            guard let text = try? String(contentsOf: logFileURL, encoding: .utf8) else { return [] }
            let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
            return Array(lines.suffix(maxLines))
        }
    }

    private func appendLine(_ level: String, _ category: String, _ message: String) {
        let line = "\(dateFormatter.string(from: Date())) [\(level)] [\(category)] \(message)\n"
        queue.async { [logFileURL] in
            if let attrs = try? FileManager.default.attributesOfItem(atPath: logFileURL.path),
               let size = attrs[.size] as? Int64, size > 10 * 1024 * 1024 {
                let rotated = logFileURL.deletingLastPathComponent().appendingPathComponent("openlistdrive.prev.log")
                try? FileManager.default.removeItem(at: rotated)
                try? FileManager.default.moveItem(at: logFileURL, to: rotated)
            }
            if let data = line.data(using: .utf8) {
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
