package io.openlistdrive.shared.nas

import io.openlistdrive.shared.OpenListPath

/**
 * Exact protocol rules for OpenList v3/v4 Aria2 offline download, qBittorrent 4.x/5.x WebUI API,
 * Synology DSM Web API (clean-room public specification), and Tailscale read-only Device API.
 */
object OpenListOfflineProtocol {
    // OpenListTeam/tache State enum values
    const val TACHE_PENDING = 0
    const val TACHE_RUNNING = 1
    const val TACHE_SUCCEEDED = 2
    const val TACHE_CANCELING = 3
    const val TACHE_CANCELED = 4
    const val TACHE_ERRORED = 5
    const val TACHE_FAILING = 6
    const val TACHE_FAILED = 7
    const val TACHE_WAITING_RETRY = 8
    const val TACHE_BEFORE_RETRY = 9

    fun classifyDownloadTaskStage(tacheState: Int): UnifiedTaskStage = when (tacheState) {
        TACHE_PENDING, TACHE_WAITING_RETRY, TACHE_BEFORE_RETRY -> UnifiedTaskStage.SUBMITTED
        TACHE_RUNNING, TACHE_CANCELING -> UnifiedTaskStage.DOWNLOADING
        TACHE_SUCCEEDED -> UnifiedTaskStage.TRANSFERRING
        TACHE_CANCELED -> UnifiedTaskStage.PAUSED
        TACHE_ERRORED, TACHE_FAILING, TACHE_FAILED -> UnifiedTaskStage.FAILED
        else -> UnifiedTaskStage.PENDING_VERIFICATION
    }

    fun classifyTransferTaskStage(tacheState: Int): UnifiedTaskStage = when (tacheState) {
        TACHE_PENDING, TACHE_RUNNING, TACHE_WAITING_RETRY, TACHE_BEFORE_RETRY -> UnifiedTaskStage.TRANSFERRING
        TACHE_SUCCEEDED -> UnifiedTaskStage.COMPLETED
        TACHE_ERRORED, TACHE_FAILING, TACHE_FAILED -> UnifiedTaskStage.TRANSFER_FAILED
        TACHE_CANCELED, TACHE_CANCELING -> UnifiedTaskStage.PAUSED
        else -> UnifiedTaskStage.PENDING_VERIFICATION
    }

    fun validateUrls(rawInput: String): List<String> =
        rawInput.replace("\r\n", "\n")
            .split('\n')
            .map { it.trim() }
            .filter { url ->
                url.startsWith("http://", ignoreCase = true) ||
                    url.startsWith("https://", ignoreCase = true) ||
                    url.startsWith("magnet:?", ignoreCase = true)
            }
            .distinct()

    fun buildSummaryPreview(deviceName: String, toolName: String, targetPath: String): String =
        "$deviceName → $toolName → ${OpenListPath.normalize(targetPath)}"

    fun reconcileMissingRemoteTask(previous: UnifiedTask, remoteIdsPresent: Set<String>): UnifiedTask {
        if (remoteIdsPresent.contains(previous.remoteTaskId)) return previous
        return if (previous.stage == UnifiedTaskStage.COMPLETED) {
            previous
        } else {
            previous.copy(
                stage = UnifiedTaskStage.REMOTE_MISSING,
                statusDetail = "远端任务记录已被清理或不存在，请检查目标目录确认结果",
                canCancel = false,
                canPause = false
            )
        }
    }

    fun buildUnavailableChecklist(toolName: String): List<String> = listOf(
        "检查 NAS OpenList 管理后台是否已启用「$toolName」并配置可达 RPC 地址与密钥",
        "检查 OpenList 容器临时目录（temp_dir）与宿主机卷挂载是否存在且具备写入权限",
        "检查当前远程账号是否拥有「添加离线下载任务」权限（CanAddOfflineDownloadTasks）",
        "为防止误用本地带宽，客户端不会静默切换为本机下载"
    )
}

object QbittorrentProtocol {
    /**
     * qBittorrent 5.0+ (WebAPI >= 2.11.0) renamed `pause`/`resume` to `stop`/`start`.
     */
    fun usesV5Actions(webApiVersion: String): Boolean {
        val parts = webApiVersion.trim().split('.')
        val major = parts.getOrNull(0)?.toIntOrNull() ?: return false
        val minor = parts.getOrNull(1)?.toIntOrNull() ?: 0
        return major > 2 || (major == 2 && minor >= 11)
    }

    fun pauseActionPath(webApiVersion: String): String =
        if (usesV5Actions(webApiVersion)) "/api/v2/torrents/stop" else "/api/v2/torrents/pause"

    fun resumeActionPath(webApiVersion: String): String =
        if (usesV5Actions(webApiVersion)) "/api/v2/torrents/start" else "/api/v2/torrents/resume"

    fun classifyTorrentState(rawState: String): UnifiedTaskStage = when (rawState.trim()) {
        "uploading", "stalledUP", "queuedUP", "forcedUP", "checkingUP" -> UnifiedTaskStage.SEEDING
        "downloading", "metaDL", "forcedDL", "stalledDL", "queuedDL", "allocating", "checkingDL", "moving" -> UnifiedTaskStage.DOWNLOADING
        "pausedUP", "stoppedUP" -> UnifiedTaskStage.COMPLETED
        "pausedDL", "stoppedDL" -> UnifiedTaskStage.PAUSED
        "error", "missingFiles" -> UnifiedTaskStage.FAILED
        else -> UnifiedTaskStage.PENDING_VERIFICATION
    }

    fun isSafeDeleteRequest(deleteFiles: Boolean, explicitlyConfirmed: Boolean): Boolean =
        !deleteFiles || explicitlyConfirmed
}

enum class DsmAuthOutcome {
    SUCCESS,
    OTP_REQUIRED,
    INVALID_CREDENTIALS,
    ACCOUNT_LOCKED,
    PERMISSION_DENIED,
    NETWORK_ERROR
}

object DsmProtocol {
    fun classifyAuthErrorCode(code: Int): DsmAuthOutcome = when (code) {
        0 -> DsmAuthOutcome.SUCCESS
        400, 401 -> DsmAuthOutcome.INVALID_CREDENTIALS
        402 -> DsmAuthOutcome.PERMISSION_DENIED
        403, 404, 406, 407 -> DsmAuthOutcome.OTP_REQUIRED
        408, 409, 410 -> DsmAuthOutcome.ACCOUNT_LOCKED
        else -> DsmAuthOutcome.NETWORK_ERROR
    }

    /**
     * Detects critical infrastructure containers whose restart may interrupt active OpenList/qB/network tasks.
     */
    fun containerRestartImpactWarning(containerName: String, imageName: String): String? {
        val combined = "${containerName.lowercase()} ${imageName.lowercase()}"
        return when {
            combined.contains("openlist") || combined.contains("alist") ->
                "重启「$containerName」会中断当前远程 OpenList 浏览、播放与离线转存任务，确认继续？"
            combined.contains("qbittorrent") || combined.contains("qbit") ->
                "重启「$containerName」会暂停当前所有 BT 下载与做种会话，确认继续？"
            combined.contains("aria2") ->
                "重启「$containerName」会中断正在进行的 Aria2 离线下载，确认继续？"
            combined.contains("tailscale") || combined.contains("nginx") || combined.contains("caddy") || combined.contains("traefik") ->
                "重启网络/反代容器「$containerName」可能导致当前远程连接短暂断开，确认继续？"
            else -> null
        }
    }
}

enum class TailscaleOnlineStatus {
    ONLINE,
    OFFLINE,
    UNKNOWN
}

data class TailscalePeerInfo(
    val id: String,
    val name: String,
    val hostname: String,
    val os: String,
    val addresses: List<String>,
    val lastSeenIso: String?,
    val status: TailscaleOnlineStatus
)

object TailscaleProtocol {
    const val ADMIN_CONSOLE_URL = "https://login.tailscale.com/admin/machines"

    fun classifyPeerStatus(connectedToControl: Boolean?, lastSeenIso: String?): TailscaleOnlineStatus = when {
        connectedToControl == true -> TailscaleOnlineStatus.ONLINE
        connectedToControl == false -> TailscaleOnlineStatus.OFFLINE
        !lastSeenIso.isNullOrBlank() -> TailscaleOnlineStatus.UNKNOWN
        else -> TailscaleOnlineStatus.UNKNOWN
    }
}
