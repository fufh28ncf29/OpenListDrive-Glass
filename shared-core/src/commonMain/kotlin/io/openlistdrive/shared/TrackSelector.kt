package io.openlistdrive.shared

/**
 * Audio & subtitle track preference model adapted from NipaPlay-Reload (MIT License).
 * Distinguishes `FOLLOW_DEFAULT`, `FORCE_OFF` (never auto-enable subtitles), and `MANUAL_SELECT`.
 */
enum class TrackIntent {
    FOLLOW_DEFAULT,
    FORCE_OFF,
    MANUAL_SELECT
}

data class MediaTrackInfo(
    val id: String,
    val language: String? = null,
    val title: String? = null,
    val isDefault: Boolean = false,
    val isForced: Boolean = false,
    val isExternal: Boolean = false
)

data class TrackSelectionPref(
    val intent: TrackIntent = TrackIntent.FOLLOW_DEFAULT,
    val preferredLanguages: List<String> = listOf("zh", "zh-hans", "zh-cn", "chi", "zho", "chs", "en", "eng"),
    val manualTrackId: String? = null,
    val manualLanguage: String? = null,
    val manualTitle: String? = null
)

object TrackSelector {
    private val subtitleExtensions: Set<String> = setOf("srt", "ass", "ssa", "vtt", "sub", "sup", "lrc")

    fun selectTrack(tracks: List<MediaTrackInfo>, pref: TrackSelectionPref): MediaTrackInfo? {
        if (tracks.isEmpty()) return null
        if (pref.intent == TrackIntent.FORCE_OFF) return null

        if (pref.intent == TrackIntent.MANUAL_SELECT) {
            pref.manualTrackId?.let { wantedId ->
                tracks.firstOrNull { it.id == wantedId }?.let { return it }
            }
            if (!pref.manualLanguage.isNullOrBlank() || !pref.manualTitle.isNullOrBlank()) {
                val wantedLang = normalizeLang(pref.manualLanguage)
                val wantedTitle = pref.manualTitle?.trim()?.lowercase()
                tracks.firstOrNull { t ->
                    (wantedLang.isNotEmpty() && normalizeLang(t.language) == wantedLang) &&
                        (wantedTitle.isNullOrEmpty() || t.title?.trim()?.lowercase() == wantedTitle)
                }?.let { return it }
                if (wantedLang.isNotEmpty()) {
                    tracks.firstOrNull { normalizeLang(it.language) == wantedLang }?.let { return it }
                }
            }
        }

        // External sidecar subtitles in preferred language rank highest in FOLLOW_DEFAULT.
        val normalizedPrefs = pref.preferredLanguages.map { normalizeLang(it) }.filter { it.isNotEmpty() }
        for (lang in normalizedPrefs) {
            tracks.firstOrNull { it.isExternal && matchesLang(it, lang) }?.let { return it }
            tracks.firstOrNull { !it.isExternal && matchesLang(it, lang) }?.let { return it }
        }
        return tracks.firstOrNull { it.isDefault } ?: tracks.firstOrNull()
    }

    /**
     * Discovers sibling external subtitle files matching a video's filename stem
     * (e.g., `movie.srt`, `movie.zh-Hans.ass`, `movie.chs.srt`), ranked by language preference.
     */
    fun findSiblingSubtitles(videoFileName: String, siblingNames: List<String>): List<String> {
        val base = OpenListPath.basename(videoFileName)
        val dot = base.lastIndexOf('.')
        val stem = (if (dot > 0) base.substring(0, dot) else base).lowercase()
        if (stem.isEmpty()) return emptyList()

        return siblingNames
            .filter { name ->
                val ext = OpenListPath.extension(name)
                if (!subtitleExtensions.contains(ext) || ext == "lrc") return@filter false
                val lower = name.lowercase()
                lower == "$stem.$ext" || lower.startsWith("$stem.")
            }
            .sortedWith(compareBy<String>({ subtitleRank(it) }, { it.lowercase() }))
    }

    private fun subtitleRank(name: String): Int {
        val lower = name.lowercase()
        return when {
            lower.contains(".zh-hans") || lower.contains(".chs") || lower.contains(".sc") || lower.contains(".zh-cn") -> 0
            lower.contains(".zh") || lower.contains(".chi") || lower.contains(".cht") || lower.contains(".tc") -> 1
            lower.contains(".en") || lower.contains(".eng") -> 2
            else -> 3
        }
    }

    private fun normalizeLang(raw: String?): String =
        (raw ?: "").trim().lowercase().replace('_', '-')

    private fun matchesLang(track: MediaTrackInfo, target: String): Boolean {
        val lang = normalizeLang(track.language)
        if (lang == target || lang.startsWith("$target-")) return true
        val title = (track.title ?: "").lowercase()
        return when (target) {
            "zh", "zh-hans", "zh-cn", "chi", "zho", "chs" ->
                title.contains("简体") || title.contains("中文") || title.contains("chinese") || title.contains("chs")
            "en", "eng" -> title.contains("english") || title.contains("英文")
            else -> false
        }
    }
}
