import Foundation
import OpenListCore

public struct MountedWebDAVVolume: Identifiable, Hashable, Sendable {
    public var id: String { mountPoint }
    public let name: String
    public let mountPoint: String
    public let sourceURL: String
}

/// Native macOS Finder WebDAV mounting manager — requires ZERO Apple Developer signing and ZERO macFUSE.
/// Uses macOS's built-in Finder WebDAV filesystem (`mount volume` / `diskutil unmount`).
public enum WebDAVMountManager {
    /// Mounts an OpenList `/dav` endpoint or standalone WebDAV URL directly in macOS Finder.
    public static func mountInFinder(webDAVURL: URL, username: String, password: String) async throws {
        var components = URLComponents(url: webDAVURL, resolvingAgainstBaseURL: false)
        if !username.isEmpty {
            components?.user = username
            if !password.isEmpty {
                components?.password = password
            }
        }
        guard let authenticatedURL = components?.url else {
            throw NSError(domain: "OpenListDrive.WebDAVMount", code: -1, userInfo: [
                NSLocalizedDescriptionKey: "无效的 WebDAV 地址: \(webDAVURL.absoluteString)"
            ])
        }

        let escaped = authenticatedURL.absoluteString
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let script = "tell application \"Finder\" to mount volume \"\(escaped)\""

        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            DispatchQueue.global(qos: .userInitiated).async {
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
                proc.arguments = ["-e", script]
                let errPipe = Pipe()
                proc.standardError = errPipe
                proc.standardOutput = Pipe()
                do {
                    try proc.run()
                    proc.waitUntilExit()
                    if proc.terminationStatus == 0 {
                        cont.resume(returning: ())
                    } else {
                        let msg = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
                            .trimmingCharacters(in: .whitespacesAndNewlines) ?? "挂载失败"
                        cont.resume(throwing: NSError(
                            domain: "OpenListDrive.WebDAVMount",
                            code: Int(proc.terminationStatus),
                            userInfo: [NSLocalizedDescriptionKey: "访达挂载 WebDAV 失败: \(msg)"]
                        ))
                    }
                } catch {
                    cont.resume(throwing: error)
                }
            }
        }
    }

    /// Unmounts a mounted WebDAV volume cleanly via `diskutil unmount`.
    public static func unmountVolume(at mountPoint: String) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            DispatchQueue.global(qos: .userInitiated).async {
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: "/usr/sbin/diskutil")
                proc.arguments = ["unmount", mountPoint]
                let errPipe = Pipe()
                proc.standardError = errPipe
                do {
                    try proc.run()
                    proc.waitUntilExit()
                    if proc.terminationStatus == 0 {
                        cont.resume(returning: ())
                    } else {
                        let msg = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? "卸载失败"
                        cont.resume(throwing: NSError(
                            domain: "OpenListDrive.WebDAVMount",
                            code: Int(proc.terminationStatus),
                            userInfo: [NSLocalizedDescriptionKey: msg]
                        ))
                    }
                } catch {
                    cont.resume(throwing: error)
                }
            }
        }
    }

    /// Lists currently mounted WebDAV volumes in `/Volumes`.
    public static func listMountedWebDAVVolumes() -> [MountedWebDAVVolume] {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/sbin/mount")
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = Pipe()
        guard (try? proc.run()) != nil else { return [] }
        proc.waitUntilExit()
        let out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        var results: [MountedWebDAVVolume] = []
        for line in out.split(separator: "\n") {
            let s = String(line)
            guard s.contains("webdav") else { continue }
            // Format: http://127.0.0.1:5244/dav/ on /Volumes/dav (webdav, ...)
            let parts = s.components(separatedBy: " on ")
            guard parts.count == 2 else { continue }
            let source = parts[0].trimmingCharacters(in: .whitespaces)
            let right = parts[1]
            let mountPoint = right.components(separatedBy: " (").first?.trimmingCharacters(in: .whitespaces) ?? ""
            guard !mountPoint.isEmpty else { continue }
            let name = URL(fileURLWithPath: mountPoint).lastPathComponent
            results.append(MountedWebDAVVolume(name: name, mountPoint: mountPoint, sourceURL: source))
        }
        return results
    }

    /// Detects the Mac's primary IPv4 LAN address for LAN WebDAV sharing display.
    public static func localLANIPAddress() -> String? {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }

        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let current = ptr {
            let iface = current.pointee
            let family = iface.ifa_addr.pointee.sa_family
            if family == UInt8(AF_INET) {
                let name = String(cString: iface.ifa_name)
                if name == "en0" || name == "en1" || name.hasPrefix("en") {
                    var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                    if getnameinfo(
                        iface.ifa_addr,
                        socklen_t(iface.ifa_addr.pointee.sa_len),
                        &hostname,
                        socklen_t(hostname.count),
                        nil,
                        0,
                        NI_NUMERICHOST
                    ) == 0 {
                        let ip = String(decoding: hostname.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }, as: UTF8.self)
                        if !ip.hasPrefix("127.") && !ip.hasPrefix("169.254.") {
                            return ip
                        }
                    }
                }
            }
            ptr = iface.ifa_next
        }
        return nil
    }
}
