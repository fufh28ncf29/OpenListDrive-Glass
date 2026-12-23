import Foundation

/// Delivers native macOS system notifications without requiring paid Apple Developer signing
/// or `UserNotifications` entitlement provisioning.
public enum SystemNotificationManager {
    public static func notify(title: String, subtitle: String? = nil, body: String) {
        let escTitle = escapeAppleScript(title)
        let escBody = escapeAppleScript(body)
        var script = "display notification \"\(escBody)\" with title \"\(escTitle)\""
        if let subtitle, !subtitle.isEmpty {
            script += " subtitle \"\(escapeAppleScript(subtitle))\""
        }
        let finalScript = script
        DispatchQueue.global(qos: .utility).async {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            proc.arguments = ["-e", finalScript]
            proc.standardOutput = Pipe()
            proc.standardError = Pipe()
            try? proc.run()
        }
    }

    private static func escapeAppleScript(_ s: String) -> String {
        s.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: " ")
    }
}
