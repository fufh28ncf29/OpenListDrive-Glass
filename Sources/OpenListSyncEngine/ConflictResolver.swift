import Foundation
import OpenListCore

/// Generates deterministic, human-readable conflict copy names so user edits are NEVER silently overwritten.
public enum ConflictResolver {
    public static func makeConflictFileName(originalName: String, hostName: String = Host.current().localizedName ?? "Mac", date: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH-mm-ss"
        let stamp = formatter.string(from: date)
        let cleanHost = hostName
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        let url = URL(fileURLWithPath: originalName)
        let ext = url.pathExtension
        let stem = ext.isEmpty ? originalName : url.deletingPathExtension().lastPathComponent

        if ext.isEmpty {
            return "\(stem) (冲突副本 \(cleanHost) \(stamp))"
        } else {
            return "\(stem) (冲突副本 \(cleanHost) \(stamp)).\(ext)"
        }
    }

    /// Creates an atomic local conflict copy next to `localURL` and returns the new URL.
    public static func preserveLocalConflictCopy(at localURL: URL) throws -> URL {
        let dir = localURL.deletingLastPathComponent()
        let conflictName = makeConflictFileName(originalName: localURL.lastPathComponent)
        var conflictURL = dir.appendingPathComponent(conflictName)
        if FileManager.default.fileExists(atPath: conflictURL.path) {
            conflictURL = dir.appendingPathComponent(UUID().uuidString + "-" + conflictName)
        }
        try FileManager.default.copyItem(at: localURL, to: conflictURL)
        return conflictURL
    }
}
