package io.openlistdrive.shared

/**
 * Unified shared logic for OpenListDrive-Glass's three content centers:
 * 1. Cinema Center (non-TV/Movie direct reuse of global index + NFO + FFmpeg; opt-in Movie/TV/Anime TMDB + Bangumi scraping & NFO writeback)
 * 2. Music Center (filename tag heuristics + LRCLIB online synced lyrics matching)
 * 3. Books & Comics Center (EPUB/MOBI/AZW3/PDF/TXT/CBZ/CBR classification & foliate-js bridge contracts)
 *
 * Adapted from openlist_scraper, onelist, infuse-webdav-player, and NipaPlay-Reload parsing heuristics.
 */

enum class LibraryScopeKind(val wireName: String, val displayName: String) {
    MOVIE("movie", "电影（TMDB 刮削）"),
    TV("tv", "电视剧（TMDB 刮削）"),
    ANIME("anime", "番剧动漫（Bangumi + TMDB）"),
    PERSONAL_VIDEO("video_personal", "自摄/个人视频（不刮削，复用缩略图与 NFO）"),
    MUSIC("music", "音乐目录"),
    BOOKS("books", "图书与漫画目录");

    val shouldScrapeOnline: Boolean
        get() = this == MOVIE || this == TV || this == ANIME

    companion object {
        fun fromWire(value: String?): LibraryScopeKind =
            entries.firstOrNull { it.wireName.equals(value?.trim(), ignoreCase = true) } ?: PERSONAL_VIDEO
    }
}

data class ParsedMediaIdentity(
    val cleanTitle: String,
    val year: Int? = null,
    val season: Int? = null,
    val episode: Int? = null,
    val isEpisodic: Boolean = false,
    val resolutionTag: String? = null,
    val explicitTmdbId: Int? = null,
    val explicitBangumiId: Int? = null
)

object MediaTitleParser {
    // Use ASCII-alphanumeric boundary instead of \b so CJK-glued titles like `好想做一次S01E02.mp4` match cleanly!
    private val sxeRegex = Regex("""(?i)(?<![A-Za-z0-9])S(\d{1,2})[\s._-]*E(\d{1,4})(?![A-Za-z0-9])""")
    private val xFormatRegex = Regex("""(?i)(?<![A-Za-z0-9])(\d{1,2})x(\d{2,3})(?![A-Za-z0-9])""")
    private val cnEpisodeRegex = Regex("""第\s*(\d{1,3})\s*[集话話]""")
    private val cnSeasonRegex = Regex("""第\s*(\d{1,2})\s*季""")
    private val bracketEpRegex = Regex("""[\[\(【]\s*(?:EP?|OVA|SP)?\s*(\d{2,3})(?:v\d)?\s*[\]\)】]""", RegexOption.IGNORE_CASE)
    private val dashEpRegex = Regex("""\s-\s(\d{2,3})(?:\s|\[|$)""")
    private val yearRegex = Regex("""(?<!\d)(19\d{2}|20\d{2})(?!\d)""")
    private val tmdbTagRegex = Regex("""(?i)(?:\{|\[|\()tmdbid[=:-](\d+)(?:\}|\]|\))""")
    private val bgmTagRegex = Regex("""(?i)(?:\{|\[|\()(?:bgmid|bangumi|bgm)[=:-](\d+)(?:\}|\]|\))""")
    private val resRegex = Regex("""(?i)\b(2160p|4K|1080p|720p|480p|UHD|Remux|BluRay|WEB-DL|HDR10\+?|DV|DoVi)\b""")
    private val noiseRegex = Regex(
        """(?i)(\b(2160p|4k|1080p|720p|480p|uhd|remux|bluray|bdrip|web-dl|webrip|hdtv|x264|x265|h264|h265|hevc|av1|10bit|hdr10\+?|hdr|dv|dovi|aac|ac3|eac3|dts|dts-hd|truehd|atmos|flac|chs|cht|gb|big5|ass|srt|mp4|mkv|avi|mov|ts|m2ts)\b|\[[^\]]*\]|【[^】]*】|\([^\)]*\))"""
    )
    private val bracketTitleRegex = Regex("""(?:\[([^\]]+)\]|【([^】]+)】)""")
    private val bracketNoiseRegex = Regex("""(?i)^(全\d|第?\d+[-~]\d+季|中字|中英|双语|国语|英语|日语|韩语|蓝光|高码|内封|特效|字幕|1080p|2160p|4k|720p|\d+(\.\d+)?[gm]b?$|hdr|sdr|dv|remux|web-dl)""")

    fun parse(fileName: String, parentFolderName: String = ""): ParsedMediaIdentity {
        val stem = fileName.substringBeforeLast('.')
        val combined = if (parentFolderName.isNotBlank()) "$parentFolderName $stem" else stem

        val tmdbId = tmdbTagRegex.find(combined)?.groupValues?.get(1)?.toIntOrNull()
        val bgmId = bgmTagRegex.find(combined)?.groupValues?.get(1)?.toIntOrNull()
        val resTags = resRegex.findAll(stem).map { it.value.uppercase() }.distinct().take(2).joinToString(" · ").ifBlank { null }

        var season: Int? = null
        var episode: Int? = null
        var isEpisodic = false
        var cutIndex = stem.length

        sxeRegex.find(stem)?.let { m ->
            season = m.groupValues[1].toIntOrNull()
            episode = m.groupValues[2].toIntOrNull()
            isEpisodic = true
            cutIndex = minOf(cutIndex, m.range.first)
        } ?: xFormatRegex.find(stem)?.let { m ->
            season = m.groupValues[1].toIntOrNull()
            episode = m.groupValues[2].toIntOrNull()
            isEpisodic = true
            cutIndex = minOf(cutIndex, m.range.first)
        } ?: cnEpisodeRegex.find(stem)?.let { m ->
            season = cnSeasonRegex.find(combined)?.groupValues?.get(1)?.toIntOrNull() ?: 1
            episode = m.groupValues[1].toIntOrNull()
            isEpisodic = true
            cutIndex = minOf(cutIndex, m.range.first)
        } ?: bracketEpRegex.find(stem)?.let { m ->
            season = cnSeasonRegex.find(combined)?.groupValues?.get(1)?.toIntOrNull() ?: 1
            episode = m.groupValues[1].toIntOrNull()
            isEpisodic = true
        } ?: dashEpRegex.find(stem)?.let { m ->
            season = cnSeasonRegex.find(combined)?.groupValues?.get(1)?.toIntOrNull() ?: 1
            episode = m.groupValues[1].toIntOrNull()
            isEpisodic = true
            cutIndex = minOf(cutIndex, m.range.first)
        }

        val yearMatch = yearRegex.findAll(stem).lastOrNull()
        val year = yearMatch?.groupValues?.get(1)?.toIntOrNull()
            ?: yearRegex.findAll(parentFolderName).lastOrNull()?.groupValues?.get(1)?.toIntOrNull()
        if (yearMatch != null && !isEpisodic) {
            cutIndex = minOf(cutIndex, yearMatch.range.first)
        }

        var rawTitle = stem.substring(0, cutIndex)
        rawTitle = noiseRegex.replace(rawTitle, " ")
            .replace('.', ' ')
            .replace('_', ' ')
            .replace(Regex("""\s+"""), " ")
            .trim(' ', '-', '—', '·')

        if (rawTitle.isBlank() && parentFolderName.isNotBlank()) {
            rawTitle = noiseRegex.replace(parentFolderName, " ")
                .replace(yearRegex, " ")
                .replace('.', ' ')
                .replace('_', ' ')
                .replace(Regex("""\s+"""), " ")
                .trim(' ', '-', '—', '·')
            if (rawTitle.isBlank()) {
                rawTitle = bracketTitleRegex.findAll(parentFolderName)
                    .map { (it.groupValues[1].ifBlank { it.groupValues[2] }).trim() }
                    .firstOrNull { it.isNotBlank() && !bracketNoiseRegex.containsMatchIn(it) }
                    .orEmpty()
            }
        }
        if (rawTitle.isBlank()) rawTitle = stem

        return ParsedMediaIdentity(
            cleanTitle = rawTitle,
            year = year,
            season = season,
            episode = episode,
            isEpisodic = isEpisodic,
            resolutionTag = resTags,
            explicitTmdbId = tmdbId,
            explicitBangumiId = bgmId
        )
    }
}

data class NfoMetadata(
    val title: String = "",
    val originalTitle: String = "",
    val plot: String = "",
    val year: Int? = null,
    val rating: Double? = null,
    val tmdbId: Int? = null,
    val bangumiId: Int? = null,
    val season: Int? = null,
    val episode: Int? = null,
    val genres: List<String> = emptyList(),
    val actors: List<String> = emptyList()
)

object NfoCodec {
    private fun extractTag(xml: String, tag: String): String {
        val m = Regex("""<$tag[^>]*>(.*?)</$tag>""", setOf(RegexOption.IGNORE_CASE, RegexOption.DOT_MATCHES_ALL)).find(xml)
        return m?.groupValues?.get(1)?.let(::unescapeXml)?.trim().orEmpty()
    }

    private fun extractAllTags(xml: String, tag: String): List<String> =
        Regex("""<$tag[^>]*>(.*?)</$tag>""", setOf(RegexOption.IGNORE_CASE, RegexOption.DOT_MATCHES_ALL))
            .findAll(xml).map { unescapeXml(it.groupValues[1]).trim() }.filter { it.isNotEmpty() }.distinct().toList()

    fun parse(xml: String): NfoMetadata {
        val actors = Regex("""<actor>.*?<name>(.*?)</name>.*?</actor>""", setOf(RegexOption.IGNORE_CASE, RegexOption.DOT_MATCHES_ALL))
            .findAll(xml).map { unescapeXml(it.groupValues[1]).trim() }.filter { it.isNotEmpty() }.distinct().toList()
        val tmdb = extractTag(xml, "tmdbid").toIntOrNull()
            ?: Regex("""<uniqueid[^>]*type=["']tmdb["'][^>]*>(\d+)</uniqueid>""", RegexOption.IGNORE_CASE).find(xml)?.groupValues?.get(1)?.toIntOrNull()
        val bgm = extractTag(xml, "bangumiid").toIntOrNull()
            ?: Regex("""<uniqueid[^>]*type=["']bangumi["'][^>]*>(\d+)</uniqueid>""", RegexOption.IGNORE_CASE).find(xml)?.groupValues?.get(1)?.toIntOrNull()
        return NfoMetadata(
            title = extractTag(xml, "title"),
            originalTitle = extractTag(xml, "originaltitle"),
            plot = extractTag(xml, "plot").ifBlank { extractTag(xml, "outline") },
            year = extractTag(xml, "year").toIntOrNull(),
            rating = extractTag(xml, "rating").toDoubleOrNull(),
            tmdbId = tmdb,
            bangumiId = bgm,
            season = extractTag(xml, "season").toIntOrNull(),
            episode = extractTag(xml, "episode").toIntOrNull(),
            genres = extractAllTags(xml, "genre"),
            actors = actors
        )
    }

    fun generateXml(rootTag: String, meta: NfoMetadata): String = buildString {
        append("<?xml version=\"1.0\" encoding=\"utf-8\" standalone=\"yes\"?>\n")
        append("<$rootTag>\n")
        if (meta.title.isNotBlank()) append("  <title>${escapeXml(meta.title)}</title>\n")
        if (meta.originalTitle.isNotBlank()) append("  <originaltitle>${escapeXml(meta.originalTitle)}</originaltitle>\n")
        if (meta.year != null) append("  <year>${meta.year}</year>\n")
        if (meta.rating != null) append("  <rating>${meta.rating}</rating>\n")
        if (meta.plot.isNotBlank()) append("  <plot>${escapeXml(meta.plot)}</plot>\n")
        if (meta.tmdbId != null) {
            append("  <tmdbid>${meta.tmdbId}</tmdbid>\n")
            append("  <uniqueid type=\"tmdb\" default=\"true\">${meta.tmdbId}</uniqueid>\n")
        }
        if (meta.bangumiId != null) {
            append("  <bangumiid>${meta.bangumiId}</bangumiid>\n")
            append("  <uniqueid type=\"bangumi\">${meta.bangumiId}</uniqueid>\n")
        }
        if (meta.season != null) append("  <season>${meta.season}</season>\n")
        if (meta.episode != null) append("  <episode>${meta.episode}</episode>\n")
        meta.genres.forEach { g -> append("  <genre>${escapeXml(g)}</genre>\n") }
        meta.actors.forEach { a -> append("  <actor><name>${escapeXml(a)}</name></actor>\n") }
        append("</$rootTag>\n")
    }

    private fun escapeXml(s: String): String =
        s.replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;").replace("\"", "&quot;")

    private fun unescapeXml(s: String): String =
        s.replace("&quot;", "\"").replace("&gt;", ">").replace("&lt;", "<").replace("&amp;", "&")
}

enum class BookFormatKind { EBOOK, PDF, COMIC, TEXT, UNKNOWN }

object BookCatalogRules {
    private val ebookExts = setOf("epub", "mobi", "azw3", "azw", "kf8", "fb2")
    private val comicExts = setOf("cbz", "cbr", "cb7")
    private val textExts = setOf("txt", "md", "markdown")

    fun classify(fileName: String): BookFormatKind {
        val ext = fileName.substringAfterLast('.', "").lowercase()
        return when {
            ext in ebookExts -> BookFormatKind.EBOOK
            ext == "pdf" -> BookFormatKind.PDF
            ext in comicExts -> BookFormatKind.COMIC
            ext in textExts -> BookFormatKind.TEXT
            else -> BookFormatKind.UNKNOWN
        }
    }

    fun isBookFile(fileName: String): Boolean = classify(fileName) != BookFormatKind.UNKNOWN
}

data class MusicFilenameGuess(val artist: String, val title: String)

object LrclibProtocol {
    const val BASE_URL = "https://lrclib.net"

    private val leadingTrackNum = Regex("""^\s*(?:\d{1,3}[\s._-]+)""")

    fun guessArtistAndTitle(fileName: String): MusicFilenameGuess {
        val stem = leadingTrackNum.replace(fileName.substringBeforeLast('.'), "").trim()
        val parts = stem.split(" - ", " – ", " — ", limit = 2)
        return if (parts.size == 2 && parts[0].isNotBlank() && parts[1].isNotBlank()) {
            MusicFilenameGuess(parts[0].trim(), parts[1].trim())
        } else {
            MusicFilenameGuess("", stem)
        }
    }
}
