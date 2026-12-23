package io.openlistdrive.shared

import kotlinx.serialization.Serializable

@Serializable
data class DriverCapabilities(
    val driver: String,
    val supportsHash: Boolean,
    val hashAlgorithms: List<String>,
    val hasReliableMtime: Boolean,
    val requiresProxyStream: Boolean
)

/**
 * Unified OpenList storage driver capability & proxy-routing matrix.
 * Centralizes Quark/UC/Baidu/115 header-locked CDN detection so all 4 platforms behave identically.
 */
object DriverCapabilityMatrix {
    fun requiresProxyStream(driver: String?): Boolean {
        val d = driver?.trim()?.lowercase() ?: return false
        return d == "quark" ||
            d == "quarkoruc" ||
            d == "uc" ||
            d.startsWith("baidunetdisk") ||
            d.startsWith("115")
    }

    fun requiresWebDavNativeProxy(driver: String?, webDavPolicy: String?, disabled: Boolean): Boolean {
        if (disabled) return false
        if (!requiresProxyStream(driver)) return false
        return !webDavPolicy.equals("native_proxy", ignoreCase = true)
    }

    fun capabilitiesFor(driver: String): DriverCapabilities {
        val d = driver.trim().lowercase()
        return when {
            d == "local" -> DriverCapabilities(driver, true, listOf("sha256", "md5"), true, false)
            d.contains("alipan") || d.contains("aliyun") -> DriverCapabilities(driver, true, listOf("sha1"), true, false)
            d.contains("onedrive") -> DriverCapabilities(driver, true, listOf("quickxor", "sha1"), true, false)
            d.contains("115") -> DriverCapabilities(driver, true, listOf("sha1"), true, true)
            d == "quark" || d == "quarkoruc" || d == "uc" -> DriverCapabilities(driver, true, listOf("md5", "sha1"), true, true)
            d.startsWith("baidunetdisk") -> DriverCapabilities(driver, true, listOf("md5"), true, true)
            d.contains("pikpak") -> DriverCapabilities(driver, true, listOf("sha1"), true, false)
            d.contains("crypt") -> DriverCapabilities(driver, false, emptyList(), true, false)
            d.contains("webdav") || d.contains("sftp") || d.contains("smb") -> DriverCapabilities(driver, false, emptyList(), true, false)
            else -> DriverCapabilities(driver, false, emptyList(), false, requiresProxyStream(driver))
        }
    }
}
