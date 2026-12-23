import Foundation
#if canImport(OpenListSharedCore)
import OpenListSharedCore
#endif

/// Bridge to the static Kotlin Multiplatform `OpenListSharedCore.xcframework` on iOS & LiveContainer.
/// Because `OpenListSharedCore` is linked statically, it adds zero dynamic `@rpath` dependencies
/// and remains 100% compatible with LiveContainer guest loading.
enum SharedCoreBridge {
    static var coreVersion: String {
        #if canImport(OpenListSharedCore)
        return LiquidGlassTokens.shared.CORE_VERSION
        #else
        return "1.0.0-glass"
        #endif
    }

    static func normalizePath(_ raw: String?) -> String {
        #if canImport(OpenListSharedCore)
        return OpenListSharedCore.OpenListPath.shared.normalize(raw: raw)
        #else
        let trimmed = (raw ?? "/").trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "/" : (trimmed.hasPrefix("/") ? trimmed : "/" + trimmed)
        #endif
    }

    static func requiresWebDAVNativeProxy(driver: String, webdavPolicy: String, disabled: Bool) -> Bool {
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
