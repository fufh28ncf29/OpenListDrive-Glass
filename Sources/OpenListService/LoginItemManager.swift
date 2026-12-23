import Foundation

/// Manages macOS Launch-at-Login via standard user `~/Library/LaunchAgents/io.openlistdrive.app.plist`.
/// Works reliably on macOS 14–27 WITHOUT requiring Apple Developer signing or `SMAppService` entitlements.
public enum LoginItemManager {
    public static let label = "io.openlistdrive.app.login"

    public static var plistURL: URL {
        URL(fileURLWithPath: NSHomeDirectory())
            .appendingPathComponent("Library/LaunchAgents/\(label).plist")
    }

    public static var isEnabled: Bool {
        FileManager.default.fileExists(atPath: plistURL.path)
    }

    public static var statusDescription: String {
        isEnabled ? "已启用（通过 LaunchAgent 登录后自动启动）" : "未启用"
    }

    public static func setEnabled(_ enabled: Bool) throws {
        let fm = FileManager.default
        if enabled {
            let dir = plistURL.deletingLastPathComponent()
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)

            let appBundlePath = Bundle.main.bundlePath
            let programArguments: [String]
            if appBundlePath.hasSuffix(".app") {
                programArguments = ["/usr/bin/open", "-a", appBundlePath]
            } else {
                programArguments = [ProcessInfo.processInfo.arguments.first ?? "/Applications/OpenListDrive.app/Contents/MacOS/OpenListDrive"]
            }

            let plist: [String: Any] = [
                "Label": label,
                "ProgramArguments": programArguments,
                "RunAtLoad": true,
                "KeepAlive": false
            ]
            let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            try data.write(to: plistURL, options: .atomic)
        } else {
            if fm.fileExists(atPath: plistURL.path) {
                try fm.removeItem(at: plistURL)
            }
        }
    }
}
