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
}
