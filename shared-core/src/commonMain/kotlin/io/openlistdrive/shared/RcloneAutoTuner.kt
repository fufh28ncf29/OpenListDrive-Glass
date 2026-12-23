package io.openlistdrive.shared

import kotlinx.serialization.Serializable
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json
import kotlin.math.max
import kotlin.math.min

@Serializable
enum class RcloneMountPreset {
    STREAMING,
    LIGHT_CACHE,
    HIGH_THROUGHPUT
}

@Serializable
data class RcloneHardwareProfile(
    val totalRamBytes: Long,
    val cacheDriveFreeBytes: Long,
    val cpuCount: Int
)

@Serializable
data class RcloneTunedPlan(
    val preset: RcloneMountPreset,
    val vfsCacheMode: String,
    val vfsCacheMaxSizeMB: Long,
    val vfsReadChunkSizeMB: Int,
    val vfsReadChunkSizeLimitMB: Int,
    val vfsReadAheadMB: Int,
    val bufferSizeMB: Int,
    val multiThreadStreams: Int,
    val multiThreadCutoffMB: Int,
    val transfers: Int,
    val dirCacheTime: String,
    val attrTimeout: String,
    val vfsWriteBack: String,
    val summaryLine: String
)

/**
 * Single cross-platform rclone VFS auto-tuner shared by Windows (WinFsp) and macOS (nfsmount / FUSE-T).
 */
object RcloneAutoTuner {
    private val json = Json { encodeDefaults = true }

    fun computePlan(
        preset: RcloneMountPreset,
        hw: RcloneHardwareProfile,
        explicitMaxCacheMB: Long = 0L
    ): RcloneTunedPlan {
        val ramGb = hw.totalRamBytes / (1024.0 * 1024.0 * 1024.0)
        val freeDiskMB = max(0L, hw.cacheDriveFreeBytes / (1024L * 1024L))
        val safeDiskCapMB = max(2048L, (freeDiskMB * 0.20).toLong())

        val cacheMode: String
        val presetDiskCapMB: Long
        val chunkMB: Int
        val chunkLimitMB: Int
        val readAheadMB: Int
        val bufferMB: Int
        val multiThreadStreams: Int
        val multiThreadCutoffMB: Int
        val transfers: Int
        val dirCacheTime: String
        val presetLabel: String

        when (preset) {
            RcloneMountPreset.LIGHT_CACHE -> {
                cacheMode = "writes"
                presetDiskCapMB = 5120L
                chunkMB = 16
                chunkLimitMB = 256
                readAheadMB = if (ramGb <= 8) 32 else if (ramGb <= 16) 64 else 128
                bufferMB = if (ramGb <= 8) 16 else 32
                multiThreadStreams = 2
                multiThreadCutoffMB = 128
                transfers = 2
                dirCacheTime = "24h"
                presetLabel = "轻量省空间"
            }
            RcloneMountPreset.HIGH_THROUGHPUT -> {
                cacheMode = "full"
                presetDiskCapMB = 51200L
                chunkMB = 32
                chunkLimitMB = 1024
                readAheadMB = if (ramGb <= 8) 128 else if (ramGb <= 16) 256 else 512
                bufferMB = if (ramGb <= 8) 32 else 64
                multiThreadStreams = if (ramGb > 16 && hw.cpuCount >= 8) 6 else 4
                multiThreadCutoffMB = 32
                transfers = 6
                dirCacheTime = "72h"
                presetLabel = "高速大文件"
            }
            RcloneMountPreset.STREAMING -> {
                cacheMode = "full"
                presetDiskCapMB = 20480L
                chunkMB = 16
                chunkLimitMB = 512
                readAheadMB = if (ramGb <= 8) 64 else if (ramGb <= 16) 128 else 256
                bufferMB = if (ramGb <= 8) 16 else if (ramGb <= 16) 32 else 64
                multiThreadStreams = if (ramGb <= 8) 2 else 4
                multiThreadCutoffMB = 64
                transfers = 4
                dirCacheTime = "72h"
                presetLabel = "影音流畅"
            }
        }

        var maxCacheMB = min(presetDiskCapMB, safeDiskCapMB)
        if (explicitMaxCacheMB >= 512L && explicitMaxCacheMB != 4096L) {
            maxCacheMB = min(explicitMaxCacheMB, safeDiskCapMB)
        }
        maxCacheMB = max(1024L, maxCacheMB)

        val cacheGbTenths = ((maxCacheMB * 10L) / 1024L)
        val cacheGbText = if (cacheGbTenths % 10L == 0L) "${cacheGbTenths / 10L}" else "${cacheGbTenths / 10L}.${cacheGbTenths % 10L}"
        val summary = "$presetLabel · cache=$cacheMode(${cacheGbText}G) · chunk=${chunkMB}M→${chunkLimitMB}M · ahead=${readAheadMB}M · ${multiThreadStreams}线程"

        return RcloneTunedPlan(
            preset = preset,
            vfsCacheMode = cacheMode,
            vfsCacheMaxSizeMB = maxCacheMB,
            vfsReadChunkSizeMB = chunkMB,
            vfsReadChunkSizeLimitMB = chunkLimitMB,
            vfsReadAheadMB = readAheadMB,
            bufferSizeMB = bufferMB,
            multiThreadStreams = multiThreadStreams,
            multiThreadCutoffMB = multiThreadCutoffMB,
            transfers = transfers,
            dirCacheTime = dirCacheTime,
            attrTimeout = "30s",
            vfsWriteBack = "5s",
            summaryLine = summary
        )
    }

    fun computePlanJson(preset: RcloneMountPreset, hw: RcloneHardwareProfile, explicitMaxCacheMB: Long = 0L): String =
        json.encodeToString(computePlan(preset, hw, explicitMaxCacheMB))
}
