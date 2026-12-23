package io.openlistdrive.shared.nas

import io.openlistdrive.shared.OpenListPath

enum class ServiceKind {
    OPENLIST,
    DSM,
    QBITTORRENT,
    TAILSCALE
}

enum class EndpointKind(val defaultPriority: Int) {
    LAN(0),
    TAILSCALE(1),
    PUBLIC_HTTPS(2)
}

enum class RouteHealth {
    UNKNOWN,
    VERIFIED,
    UNREACHABLE,
    IDENTITY_MISMATCH,
    CERT_MISMATCH
}

data class ServiceEndpoint(
    val id: String,
    val kind: EndpointKind,
    val baseUrl: String,
    val basePathPrefix: String = "",
    val enabled: Boolean = true,
    val expectedIdentityFingerprint: String? = null,
    val pinnedCertSha256: String? = null
) {
    val normalizedBaseUrl: String
        get() {
            val trimmed = baseUrl.trim().trimEnd('/')
            val prefix = basePathPrefix.trim().trim('/')
            return if (prefix.isEmpty()) trimmed else "$trimmed/$prefix"
        }
}

/**
 * Independent service instance bound to a stable NAS `deviceId`.
 * Switching between LAN and Tailscale endpoints never creates a new site or breaks cache/task identity.
 */
data class NasServiceInstance(
    val instanceId: String,
    val deviceId: String,
    val kind: ServiceKind,
    val displayName: String,
    val linkedSiteId: String? = null,
    val accountRef: String = "",
    val endpoints: List<ServiceEndpoint> = emptyList(),
    val manualEndpointId: String? = null,
    val capabilities: Set<String> = emptySet(),
    val allowInsecureLocalCert: Boolean = false
)

data class NasDevice(
    val deviceId: String,
    val name: String,
    val hostHint: String = "",
    val tailscaleNodeName: String = "",
    val services: List<NasServiceInstance> = emptyList()
)

/**
 * Explicit cross-service path mapping between OpenList virtual paths, DSM shared folders, and Docker container paths.
 * Direct string concatenation across namespaces is strictly forbidden.
 */
data class PathMapping(
    val id: String,
    val deviceId: String,
    val openListSiteId: String,
    val openListVirtualPrefix: String,
    val dsmSharePrefix: String,
    val containerPathPrefix: String,
    val verifiedWritable: Boolean = false
) {
    fun mapContainerToOpenList(containerPath: String): String? {
        val normContainer = OpenListPath.normalize(containerPath)
        val normPrefix = OpenListPath.normalize(containerPathPrefix)
        val rel = OpenListPath.relativePath(normContainer, normPrefix) ?: return null
        return OpenListPath.join(openListVirtualPrefix, rel)
    }

    fun mapOpenListToDsmShare(openListPath: String): String? {
        val normOpenList = OpenListPath.normalize(openListPath)
        val normPrefix = OpenListPath.normalize(openListVirtualPrefix)
        val rel = OpenListPath.relativePath(normOpenList, normPrefix) ?: return null
        return OpenListPath.join(dsmSharePrefix, rel)
    }
}

enum class UnifiedTaskEngine {
    LOCAL_TRANSFER,
    OPENLIST_ARIA2,
    QBITTORRENT
}

enum class UnifiedTaskStage {
    SUBMITTED,
    PENDING_VERIFICATION,
    DOWNLOADING,
    TRANSFERRING,
    SEEDING,
    PAUSED,
    COMPLETED,
    TRANSFER_FAILED,
    REMOTE_MISSING,
    FAILED
}

data class UnifiedTask(
    val taskKey: String,
    val deviceId: String,
    val deviceName: String,
    val serviceInstanceId: String,
    val accountRef: String,
    val engine: UnifiedTaskEngine,
    val remoteTaskId: String,
    val name: String,
    val sourceUri: String = "",
    val targetPath: String = "",
    val stage: UnifiedTaskStage,
    val progressPercent: Double = 0.0,
    val speedBytesPerSec: Long? = null,
    val totalBytes: Long? = null,
    val ratio: Double? = null,
    val category: String = "",
    val errorMessage: String? = null,
    val statusDetail: String = "",
    val idempotencyKey: String? = null,
    val canPause: Boolean = false,
    val canResume: Boolean = false,
    val canCancel: Boolean = false,
    val canRetry: Boolean = false,
    val canRemove: Boolean = false
)

enum class OfflineDeletePolicy(val apiValue: String) {
    DELETE_ON_UPLOAD_SUCCEED("delete_on_upload_succeed"),
    DELETE_ON_UPLOAD_FAILED("delete_on_upload_failed"),
    DELETE_NEVER("delete_never"),
    DELETE_ALWAYS("delete_always")
}

/**
 * Prevents duplicate remote submissions on double-click, response timeout, or network switch.
 */
data class PendingSubmission(
    val idempotencyKey: String,
    val serviceInstanceId: String,
    val accountRef: String,
    val targetPath: String,
    val urls: List<String>,
    val createdAtEpochSec: Long,
    val confirmedRemoteIds: List<String> = emptyList(),
    val pendingVerification: Boolean = false
)

object SubmissionGuard {
    fun buildIdempotencyKey(serviceInstanceId: String, accountRef: String, targetPath: String, urls: List<String>): String {
        val normPath = OpenListPath.normalize(targetPath)
        val normUrls = urls.map { it.trim() }.filter { it.isNotEmpty() }.sorted().joinToString("|")
        return "$serviceInstanceId|$accountRef|$normPath|${normUrls.hashCode()}"
    }

    fun shouldBlockDuplicate(
        existing: List<PendingSubmission>,
        key: String,
        nowEpochSec: Long,
        windowSec: Long = 30L
    ): Boolean = existing.any { it.idempotencyKey == key && (nowEpochSec - it.createdAtEpochSec) <= windowSec }
}
