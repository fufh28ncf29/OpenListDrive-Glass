package io.openlistdrive.shared

/**
 * Synced lyrics line (supports primary lyric plus optional bilingual translation merged at same timestamp).
 */
data class LrcLine(
    val timeMs: Long,
    val text: String,
    val translation: String? = null
)

data class LrcDocument(
    val title: String? = null,
    val artist: String? = null,
    val album: String? = null,
    val offsetMs: Long = 0L,
    val lines: List<LrcLine> = emptyList()
)

/**
 * Pure Kotlin Multiplatform LRC synced lyrics parser.
 * Supports:
 * - Standard `[mm:ss.xx]`, `[mm:ss.xxx]`, `[mm:ss:xx]`, and `[mm:ss]` timestamps
 * - Multiple timestamps on a single line (chorus expansion)
 * - Global `[offset:+/-ms]` shift (positive offset makes lyrics appear earlier per LRC spec)
 * - Metadata tags (`[ti:]`, `[ar:]`, `[al:]`)
 * - Bilingual same-timestamp merging (e.g., original line + translated line at identical timestamp)
 */
object LrcParser {
    private val timestampRegex = Regex("""\[(\d{1,3}):(\d{2})(?:[.:](\d{1,3}))?]""")
    private val metaRegex = Regex("""^\[(ti|ar|al|offset):(.*)]$""", RegexOption.IGNORE_CASE)

    fun parse(raw: String): LrcDocument {
        if (raw.isBlank()) return LrcDocument()
        var title: String? = null
        var artist: String? = null
        var album: String? = null
        var offsetMs = 0L
        val rawEntries = ArrayList<Pair<Long, String>>()

        for (rawLine in raw.replace("\r\n", "\n").replace('\r', '\n').split('\n')) {
            val trimmed = rawLine.trim()
            if (trimmed.isEmpty()) continue

            val metaMatch = metaRegex.matchEntire(trimmed)
            if (metaMatch != null) {
                val key = metaMatch.groupValues[1].lowercase()
                val value = metaMatch.groupValues[2].trim()
                when (key) {
                    "ti" -> if (value.isNotEmpty()) title = value
                    "ar" -> if (value.isNotEmpty()) artist = value
                    "al" -> if (value.isNotEmpty()) album = value
                    "offset" -> offsetMs = value.toLongOrNull() ?: 0L
                }
                continue
            }

            val matches = timestampRegex.findAll(trimmed).toList()
            if (matches.isEmpty()) continue
            val lyricText = timestampRegex.replace(trimmed, "").trim()
            if (lyricText.isEmpty()) continue

            for (m in matches) {
                val mins = m.groupValues[1].toLongOrNull() ?: continue
                val secs = m.groupValues[2].toLongOrNull() ?: continue
                val fracRaw = m.groupValues[3]
                val millis = when (fracRaw.length) {
                    0 -> 0L
                    1 -> (fracRaw.toLongOrNull() ?: 0L) * 100L
                    2 -> (fracRaw.toLongOrNull() ?: 0L) * 10L
                    else -> fracRaw.take(3).toLongOrNull() ?: 0L
                }
                val ts = (mins * 60_000L) + (secs * 1_000L) + millis
                rawEntries.add(ts to lyricText)
            }
        }

        if (rawEntries.isEmpty()) {
            return LrcDocument(title = title, artist = artist, album = album, offsetMs = offsetMs)
        }

        val shifted = rawEntries
            .map { (ts, text) -> (ts - offsetMs).coerceAtLeast(0L) to text }
            .sortedBy { it.first }

        val merged = ArrayList<LrcLine>(shifted.size)
        for ((ts, text) in shifted) {
            val last = merged.lastOrNull()
            if (last != null && last.timeMs == ts && last.translation == null && last.text != text) {
                merged[merged.lastIndex] = last.copy(translation = text)
            } else {
                merged.add(LrcLine(timeMs = ts, text = text))
            }
        }

        return LrcDocument(
            title = title,
            artist = artist,
            album = album,
            offsetMs = offsetMs,
            lines = merged
        )
    }

    /**
     * O(log N) binary search for the active lyric line at `positionMs`. Returns -1 before the first line.
     */
    fun activeLineIndex(lines: List<LrcLine>, positionMs: Long): Int {
        if (lines.isEmpty() || positionMs < lines.first().timeMs) return -1
        var lo = 0
        var hi = lines.lastIndex
        var ans = 0
        while (lo <= hi) {
            val mid = (lo + hi) ushr 1
            if (lines[mid].timeMs <= positionMs) {
                ans = mid
                lo = mid + 1
            } else {
                hi = mid - 1
            }
        }
        return ans
    }

    /**
     * Locates a sibling `.lrc` sidecar file in the same directory matching the audio stem.
     */
    fun findSiblingLrcName(audioFileName: String, siblingNames: List<String>): String? {
        val stem = stemWithoutExt(audioFileName).lowercase()
        if (stem.isEmpty()) return null
        val exact = "$stem.lrc"
        siblingNames.firstOrNull { it.lowercase() == exact }?.let { return it }
        return siblingNames.firstOrNull { candidate ->
            val lower = candidate.lowercase()
            lower.endsWith(".lrc") && lower.startsWith("$stem.")
        }
    }

    fun toJson(doc: LrcDocument): String {
        fun esc(s: String): String = buildString(s.length + 8) {
            for (ch in s) {
                when (ch) {
                    '\\' -> append("\\\\")
                    '"' -> append("\\\"")
                    '\n' -> append("\\n")
                    '\r' -> append("\\r")
                    '\t' -> append("\\t")
                    else -> append(ch)
                }
            }
        }
        return buildString {
            append('{')
            append("\"offsetMs\":").append(doc.offsetMs).append(',')
            append("\"lines\":[")
            doc.lines.forEachIndexed { i, line ->
                if (i > 0) append(',')
                append("{\"t\":").append(line.timeMs)
                append(",\"text\":\"").append(esc(line.text)).append('"')
                if (line.translation != null) {
                    append(",\"tr\":\"").append(esc(line.translation)).append('"')
                }
                append('}')
            }
            append("]}")
        }
    }

    private fun stemWithoutExt(name: String): String {
        val base = OpenListPath.basename(name)
        val dot = base.lastIndexOf('.')
        return if (dot > 0) base.substring(0, dot) else base
    }
}
