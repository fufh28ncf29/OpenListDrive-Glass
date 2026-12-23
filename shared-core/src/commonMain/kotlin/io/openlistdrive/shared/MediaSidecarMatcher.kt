package io.openlistdrive.shared

import kotlinx.serialization.Serializable

@Serializable
data class MediaSidecarMatch(
    val primaryPath: String,
    val posterPath: String? = null,
    val thumbPath: String? = null,
    val nfoPath: String? = null,
    val subtitlePaths: List<String> = emptyList(),
    val hiddenSidecarPaths: Set<String> = emptySet()
)

@Serializable
data class LivePhotoPair(
    val stillImagePath: String,
    val motionVideoPath: String
)

/**
 * Pure, platform-agnostic media sidecar matcher (NFO/Poster/Thumb/Subtitles)
 * and Apple Live Photo (HEIC/HEIF/JPG + paired MOV) matcher.
 */
object MediaSidecarMatcher {
    private val videoExtensions = setOf("mp4", "mkv", "mov", "avi", "webm", "m4v", "ts", "m2ts", "flv", "wmv")
    private val stillPhotoExtensions = setOf("heic", "heif", "jpg", "jpeg", "png", "webp", "dng")
    private val imageExtensions = setOf("jpg", "jpeg", "png", "webp")
    private val subtitleExtensions = setOf("srt", "ass", "ssa", "vtt", "sub")

    fun isVideo(name: String): Boolean = extensionOf(name) in videoExtensions
    fun isStillPhoto(name: String): Boolean = extensionOf(name) in stillPhotoExtensions

    fun stemOf(name: String): String {
        val dot = name.lastIndexOf('.')
        return if (dot > 0) name.substring(0, dot) else name
    }

    fun extensionOf(name: String): String {
        val dot = name.lastIndexOf('.')
        return if (dot > 0 && dot < name.length - 1) name.substring(dot + 1).lowercase() else ""
    }

    /**
     * Pairs same-directory still photos (HEIC/HEIF/JPG/JPEG) with matching-stem `.mov` Live Photo companions.
     */
    fun pairLivePhotos(filePaths: List<String>): List<LivePhotoPair> {
        val byDirAndStem = mutableMapOf<String, MutableList<String>>()
        for (raw in filePaths) {
            val norm = OpenListPath.normalize(raw)
            val dir = OpenListPath.parent(norm)
            val stem = stemOf(OpenListPath.basename(norm)).lowercase()
            byDirAndStem.getOrPut("$dir::$stem") { mutableListOf() }.add(norm)
        }
        val pairs = mutableListOf<LivePhotoPair>()
        for ((_, group) in byDirAndStem) {
            val still = group.firstOrNull { isStillPhoto(OpenListPath.basename(it)) } ?: continue
            val mov = group.firstOrNull { extensionOf(OpenListPath.basename(it)) == "mov" } ?: continue
            pairs.add(LivePhotoPair(stillImagePath = still, motionVideoPath = mov))
        }
        return pairs
    }

    /**
     * Matches videos in a directory with same-stem `.nfo`, `-poster.*`, `-thumb.*`, and subtitle sidecars.
     */
    fun matchVideoSidecars(filePaths: List<String>): Map<String, MediaSidecarMatch> {
        val normalized = filePaths.map { OpenListPath.normalize(it) }
        val videos = normalized.filter { isVideo(OpenListPath.basename(it)) }
        val result = mutableMapOf<String, MediaSidecarMatch>()

        for (videoPath in videos) {
            val dir = OpenListPath.parent(videoPath)
            val stem = stemOf(OpenListPath.basename(videoPath)).lowercase()
            var poster: String? = null
            var thumb: String? = null
            var nfo: String? = null
            val subs = mutableListOf<String>()
            val hidden = mutableSetOf<String>()

            for (cand in normalized) {
                if (cand == videoPath || OpenListPath.parent(cand) != dir) continue
                val base = OpenListPath.basename(cand)
                val lower = base.lowercase()
                val ext = extensionOf(base)

                if (ext == "nfo" && stemOf(base).lowercase() == stem) {
                    nfo = cand
                    hidden.add(cand)
                } else if (ext in imageExtensions) {
                    val cStem = stemOf(base).lowercase()
                    when {
                        cStem == "$stem-poster" || cStem == "poster" -> {
                            poster = cand
                            hidden.add(cand)
                        }
                        cStem == "$stem-thumb" || cStem == stem || cStem == "$stem-fanart" -> {
                            if (thumb == null) thumb = cand
                            hidden.add(cand)
                        }
                    }
                } else if (ext in subtitleExtensions && lower.startsWith(stem)) {
                    subs.add(cand)
                    hidden.add(cand)
                }
            }

            result[videoPath] = MediaSidecarMatch(
                primaryPath = videoPath,
                posterPath = poster,
                thumbPath = thumb,
                nfoPath = nfo,
                subtitlePaths = subs,
                hiddenSidecarPaths = hidden
            )
        }
        return result
    }
}
