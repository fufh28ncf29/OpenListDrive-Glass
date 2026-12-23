@file:OptIn(kotlinx.cinterop.ExperimentalForeignApi::class, kotlin.experimental.ExperimentalNativeApi::class)

package io.openlistdrive.shared

import kotlinx.cinterop.ByteVar
import kotlinx.cinterop.CPointer
import kotlinx.cinterop.allocArray
import kotlinx.cinterop.nativeHeap
import kotlinx.cinterop.set
import kotlinx.cinterop.toKString
import kotlin.native.CName

actual class PlatformCredentialBackend actual constructor() {
    actual val backendName: String = "Windows DPAPI / Credential Manager"
}

private fun allocUtf8CString(value: String): CPointer<ByteVar> {
    val bytes = value.encodeToByteArray()
    val buf = nativeHeap.allocArray<ByteVar>(bytes.size + 1)
    for (i in bytes.indices) {
        buf[i] = bytes[i]
    }
    buf[bytes.size] = 0
    return buf
}

@CName("oldrive_free_string")
fun oldriveFreeString(ptr: CPointer<ByteVar>?) {
    if (ptr != null) {
        nativeHeap.free(ptr.rawValue)
    }
}

@CName("oldrive_core_version")
fun oldriveCoreVersion(): CPointer<ByteVar> = allocUtf8CString(LiquidGlassTokens.CORE_VERSION)

@CName("oldrive_normalize_path")
fun oldriveNormalizePath(raw: CPointer<ByteVar>?): CPointer<ByteVar> =
    allocUtf8CString(OpenListPath.normalize(raw?.toKString()))

@CName("oldrive_sanitize_ntfs")
fun oldriveSanitizeNtfs(raw: CPointer<ByteVar>?): CPointer<ByteVar> =
    allocUtf8CString(OpenListPath.sanitizeForNtfs(raw?.toKString() ?: ""))

@CName("oldrive_requires_webdav_proxy")
fun oldriveRequiresWebDavProxy(
    driver: CPointer<ByteVar>?,
    webDavPolicy: CPointer<ByteVar>?,
    disabled: Int
): Int = if (DriverCapabilityMatrix.requiresWebDavNativeProxy(driver?.toKString(), webDavPolicy?.toKString(), disabled != 0)) 1 else 0

@CName("oldrive_should_ignore")
fun oldriveShouldIgnore(relativePath: CPointer<ByteVar>?): Int =
    if (IgnoreRuleMatcher.shouldIgnore(relativePath?.toKString() ?: "")) 1 else 0

@CName("oldrive_compute_rclone_plan_json")
fun oldriveComputeRclonePlanJson(
    presetCode: Int,
    totalRamBytes: Long,
    cacheFreeBytes: Long,
    cpuCount: Int,
    explicitMaxCacheMB: Long
): CPointer<ByteVar> {
    val preset = when (presetCode) {
        1 -> RcloneMountPreset.LIGHT_CACHE
        2 -> RcloneMountPreset.HIGH_THROUGHPUT
        else -> RcloneMountPreset.STREAMING
    }
    val hw = RcloneHardwareProfile(totalRamBytes, cacheFreeBytes, cpuCount)
    return allocUtf8CString(RcloneAutoTuner.computePlanJson(preset, hw, explicitMaxCacheMB))
}
