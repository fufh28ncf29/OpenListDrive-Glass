package io.openlistdrive.mobile

import io.openlistdrive.shared.LrcLine
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import org.json.JSONArray
import org.json.JSONObject
import java.net.URLEncoder
import java.util.concurrent.TimeUnit

internal data class RenamePlanItemDto(
    val dirPath: String,
    val oldPath: String,
    val newPath: String,
    val srcName: String,
    val newName: String,
    val isSidecar: Boolean,
    val mediaType: String,
    val canonicalTitle: String,
    val year: String,
    val season: Int,
    val episode: Int
)

internal data class RenameApplyResultDto(
    val renamed: Int,
    val failed: Int,
    val scraped: Int,
    val errors: List<String>
)

internal data class WyzieSubtitleDto(
    val id: String,
    val url: String,
    val format: String,
    val language: String,
    val display: String,
    val source: String
)

internal data class DanmakuEpisodeDto(
    val animeId: Long,
    val animeTitle: String,
    val episodeId: Long,
    val episodeTitle: String,
    val type: String
)

internal data class DanmakuCommentDto(
    val timeSec: Double,
    val mode: Int,
    val color: Int,
    val text: String
)

internal data class SkipConfigDto(
    val scopeKey: String,
    val introSec: Int,
    val outroSec: Int
)

/**
 * Local zero-latency technical badge extraction mirroring engine-go `neoplayer.ExtractMediaBadges`
 * (adapted from user's NeoPlayer 1.7.3 VideoCardUiConfig).
 */
internal fun extractNeoMediaBadges(fileName: String): List<String> {
    val s = fileName.lowercase()
    val pills = mutableListOf<String>()
    when {
        Regex("""\b(2160p|4k|uhd)\b""").containsMatchIn(s) -> pills += "4K"
        Regex("""\b(1080[pi])\b""").containsMatchIn(s) -> pills += "1080p"
        Regex("""\b(720p)\b""").containsMatchIn(s) -> pills += "720p"
    }
    when {
        Regex("""\b(dv|dovi|dolby[ ._-]?vision)\b""").containsMatchIn(s) -> pills += "DV"
        Regex("""\b(hdr10\+|hdr10plus)\b""").containsMatchIn(s) -> pills += "HDR10+"
        Regex("""\b(hdr10|hdr)\b""").containsMatchIn(s) -> pills += "HDR10"
        Regex("""\b(10bit|hi10p)\b""").containsMatchIn(s) -> pills += "10bit"
    }
    when {
        Regex("""\b(av1)\b""").containsMatchIn(s) -> pills += "AV1"
        Regex("""\b(hevc|x265|h\.?265)\b""").containsMatchIn(s) -> pills += "HEVC"
        Regex("""\b(x264|h\.?264|avc)\b""").containsMatchIn(s) -> pills += "H.264"
    }
    when {
        Regex("""\b(atmos)\b""").containsMatchIn(s) -> pills += "Atmos"
        Regex("""\b(truehd)\b""").containsMatchIn(s) -> pills += "TrueHD"
        Regex("""\b(dts-?hd|dts:x|dtsx)\b""").containsMatchIn(s) -> pills += "DTS-HD"
        Regex("""\b(ddp5\.?1|eac3)\b""").containsMatchIn(s) -> pills += "DDP5.1"
    }
    when {
        Regex("""\b(remux)\b""").containsMatchIn(s) -> pills += "REMUX"
        Regex("""\b(blu-?ray|bdrip)\b""").containsMatchIn(s) -> pills += "BluRay"
        Regex("""\b(web-?dl|webrip)\b""").containsMatchIn(s) -> pills += "WEB-DL"
    }
    return pills
}

/**
 * Thin Android client for the unified Go backend (`engine-go/mobile`).
 * Keeps media renaming, scraping, lyrics, Wyzie subtitles, DandanPlay danmaku,
 * Skip Intro/Outro, Favorites, and book-source logic in ONE single Go backend across all 4 platforms.
 */
internal object AndroidGlassEngineClient {
    @Volatile var port: Int = 0
    @Volatile var token: String = ""
    val isConnected: Boolean get() = port > 0

    private val http = OkHttpClient.Builder()
        .connectTimeout(10, TimeUnit.SECONDS)
        .readTimeout(180, TimeUnit.SECONDS)
        .build()

    private val jsonType = "application/json; charset=utf-8".toMediaType()

    private fun reqBuilder(path: String): Request.Builder {
        val b = Request.Builder().url("http://127.0.0.1:$port$path")
        if (token.isNotEmpty()) b.header("Authorization", "Bearer $token")
        return b
    }

    private fun enc(v: String): String = URLEncoder.encode(v, "UTF-8")

    fun fetchOnlineLyrics(artist: String, title: String, fileName: String): Pair<List<LrcLine>, String>? {
        val p = port
        if (p <= 0) return null
        return runCatching {
            val url = "/v1/music/lyrics?artist=${enc(artist)}&title=${enc(title)}&filename=${enc(fileName)}&netease=1"
            http.newCall(reqBuilder(url).build()).execute().use { resp ->
                if (!resp.isSuccessful) return@use null
                val obj = JSONObject(resp.body?.string() ?: return@use null)
                val src = obj.optString("source", "none")
                val arr = obj.optJSONArray("lines") ?: return@use null
                val lines = buildList {
                    for (i in 0 until arr.length()) {
                        val o = arr.optJSONObject(i) ?: continue
                        val txt = o.optString("text")
                        if (txt.isNotBlank()) {
                            add(LrcLine(o.optLong("time_ms"), txt, o.optString("translation").ifBlank { null }))
                        }
                    }
                }
                if (lines.isEmpty()) null else lines to when (src) {
                    "netease_yrc" -> "网易云逐字双语"
                    "netease" -> "网易云双语歌词"
                    "qqmusic" -> "QQ 音乐双语歌词"
                    "lrclib" -> "LRCLIB 同步歌词"
                    else -> src
                }
            }
        }.getOrNull()
    }

    fun previewCinemaRename(
        openListUrl: String,
        openListToken: String,
        dirPath: String,
        kind: String,
        resolveOnline: Boolean,
        tmdbApiKey: String,
        tmdbApiBase: String = ""
    ): Result<List<RenamePlanItemDto>> = runCatching {
        check(port > 0) { "统一 Go 后端尚未就绪" }
        val body = JSONObject()
            .put("openlist_url", openListUrl)
            .put("openlist_token", openListToken)
            .put("dir_path", dirPath)
            .put("kind", kind)
            .put("resolve_online", resolveOnline)
            .put("tmdb_api_key", tmdbApiKey)
            .put("tmdb_api_base", tmdbApiBase)
            .toString().toRequestBody(jsonType)
        http.newCall(reqBuilder("/v1/cinema/rename/preview").post(body).build()).execute().use { resp ->
            val raw = resp.body?.string().orEmpty()
            check(resp.isSuccessful) { "预览失败 (${resp.code}): $raw" }
            val arr = JSONObject(raw).optJSONArray("items") ?: JSONArray()
            buildList {
                for (i in 0 until arr.length()) {
                    val o = arr.getJSONObject(i)
                    add(RenamePlanItemDto(
                        dirPath = o.optString("dir_path"),
                        oldPath = o.optString("old_path"),
                        newPath = o.optString("new_path"),
                        srcName = o.optString("src_name"),
                        newName = o.optString("new_name"),
                        isSidecar = o.optBoolean("is_sidecar", false),
                        mediaType = o.optString("media_type"),
                        canonicalTitle = o.optString("canonical_title"),
                        year = o.optString("year"),
                        season = o.optInt("season", 0),
                        episode = o.optInt("episode", 0)
                    ))
                }
            }
        }
    }

    fun applyCinemaRename(
        siteId: String,
        openListUrl: String,
        openListToken: String,
        items: List<RenamePlanItemDto>,
        scrapeAfter: Boolean,
        writebackNfo: Boolean,
        tmdbApiKey: String,
        tmdbApiBase: String = ""
    ): Result<RenameApplyResultDto> = runCatching {
        check(port > 0) { "统一 Go 后端尚未就绪" }
        val arr = JSONArray()
        items.forEach {
            arr.put(JSONObject()
                .put("dir_path", it.dirPath)
                .put("old_path", it.oldPath)
                .put("new_path", it.newPath)
                .put("src_name", it.srcName)
                .put("new_name", it.newName)
                .put("is_sidecar", it.isSidecar)
                .put("media_type", it.mediaType)
                .put("canonical_title", it.canonicalTitle)
                .put("year", it.year)
                .put("season", it.season)
                .put("episode", it.episode))
        }
        val body = JSONObject()
            .put("site_id", siteId)
            .put("openlist_url", openListUrl)
            .put("openlist_token", openListToken)
            .put("items", arr)
            .put("scrape_after", scrapeAfter)
            .put("writeback_nfo", writebackNfo)
            .put("tmdb_api_key", tmdbApiKey)
            .put("tmdb_api_base", tmdbApiBase)
            .toString().toRequestBody(jsonType)
        http.newCall(reqBuilder("/v1/cinema/rename/apply").post(body).build()).execute().use { resp ->
            val raw = resp.body?.string().orEmpty()
            check(resp.isSuccessful) { "执行失败 (${resp.code}): $raw" }
            val o = JSONObject(raw)
            val errArr = o.optJSONArray("errors")
            val errs = buildList {
                if (errArr != null) for (i in 0 until errArr.length()) add(errArr.optString(i))
            }
            RenameApplyResultDto(
                renamed = o.optInt("renamed", 0),
                failed = o.optInt("failed", 0),
                scraped = o.optInt("scraped", 0),
                errors = errs
            )
        }
    }

    fun searchWyzieSubtitles(query: String, season: Int = 0, episode: Int = 0, lang: String = "zh"): Result<List<WyzieSubtitleDto>> = runCatching {
        check(port > 0) { "统一 Go 后端尚未就绪" }
        val url = "/v1/cinema/subtitles/search?query=${enc(query)}&season=$season&episode=$episode&lang=${enc(lang)}"
        http.newCall(reqBuilder(url).build()).execute().use { resp ->
            val raw = resp.body?.string().orEmpty()
            check(resp.isSuccessful) { "字幕检索失败 (${resp.code})" }
            val arr = JSONObject(raw).optJSONArray("subtitles") ?: JSONArray()
            buildList {
                for (i in 0 until arr.length()) {
                    val o = arr.getJSONObject(i)
                    add(WyzieSubtitleDto(
                        id = o.optString("id"),
                        url = o.optString("url"),
                        format = o.optString("format", "srt"),
                        language = o.optString("language", lang),
                        display = o.optString("display").ifBlank { o.optString("file_name", "字幕") },
                        source = o.optString("source")
                    ))
                }
            }
        }
    }

    fun downloadSubtitleToCloud(
        subtitleUrl: String,
        videoRemotePath: String,
        lang: String,
        format: String,
        openListUrl: String,
        openListToken: String
    ): Result<String> = runCatching {
        check(port > 0) { "统一 Go 后端尚未就绪" }
        val body = JSONObject()
            .put("subtitle_url", subtitleUrl)
            .put("video_remote_path", videoRemotePath)
            .put("lang", lang)
            .put("format", format)
            .put("openlist_url", openListUrl)
            .put("openlist_token", openListToken)
            .toString().toRequestBody(jsonType)
        http.newCall(reqBuilder("/v1/cinema/subtitles/download-to-cloud").post(body).build()).execute().use { resp ->
            val raw = resp.body?.string().orEmpty()
            check(resp.isSuccessful) { "字幕写回云盘失败 (${resp.code}): $raw" }
            JSONObject(raw).optString("saved_path", "已保存")
        }
    }

    fun searchDanmakuEpisodes(anime: String, episode: String = ""): Result<List<DanmakuEpisodeDto>> = runCatching {
        check(port > 0) { "统一 Go 后端尚未就绪" }
        val url = "/v1/cinema/danmaku/search?anime=${enc(anime)}&episode=${enc(episode)}"
        http.newCall(reqBuilder(url).build()).execute().use { resp ->
            val raw = resp.body?.string().orEmpty()
            check(resp.isSuccessful) { "弹幕搜索失败 (${resp.code})" }
            val arr = JSONObject(raw).optJSONArray("episodes") ?: JSONArray()
            buildList {
                for (i in 0 until arr.length()) {
                    val o = arr.getJSONObject(i)
                    add(DanmakuEpisodeDto(
                        animeId = o.optLong("anime_id"),
                        animeTitle = o.optString("anime_title"),
                        episodeId = o.optLong("episode_id"),
                        episodeTitle = o.optString("episode_title"),
                        type = o.optString("type")
                    ))
                }
            }
        }
    }

    fun fetchDanmakuComments(episodeId: Long): Result<List<DanmakuCommentDto>> = runCatching {
        check(port > 0) { "统一 Go 后端尚未就绪" }
        http.newCall(reqBuilder("/v1/cinema/danmaku/comments?episode_id=$episodeId").build()).execute().use { resp ->
            val raw = resp.body?.string().orEmpty()
            check(resp.isSuccessful) { "弹幕拉取失败 (${resp.code})" }
            val arr = JSONObject(raw).optJSONArray("comments") ?: JSONArray()
            buildList {
                for (i in 0 until arr.length()) {
                    val o = arr.getJSONObject(i)
                    add(DanmakuCommentDto(
                        timeSec = o.optDouble("time_sec", 0.0),
                        mode = o.optInt("mode", 1),
                        color = o.optInt("color", 0xFFFFFF),
                        text = o.optString("text")
                    ))
                }
            }
        }
    }

    fun getSkipConfig(scopeKey: String): SkipConfigDto? {
        if (port <= 0) return null
        return runCatching {
            http.newCall(reqBuilder("/v1/cinema/skip-config?scope_key=${enc(scopeKey)}").build()).execute().use { resp ->
                if (!resp.isSuccessful) return@use null
                val o = JSONObject(resp.body?.string() ?: return@use null).optJSONObject("config") ?: return@use null
                SkipConfigDto(o.optString("scope_key", scopeKey), o.optInt("intro_sec", 0), o.optInt("outro_sec", 0))
            }
        }.getOrNull()
    }

    fun saveSkipConfig(scopeKey: String, introSec: Int, outroSec: Int): Boolean {
        if (port <= 0) return false
        return runCatching {
            val body = JSONObject()
                .put("scope_key", scopeKey)
                .put("intro_sec", introSec)
                .put("outro_sec", outroSec)
                .toString().toRequestBody(jsonType)
            http.newCall(reqBuilder("/v1/cinema/skip-config").post(body).build()).execute().use { it.isSuccessful }
        }.getOrDefault(false)
    }

    fun listFavorites(siteId: String, kind: String): Set<String> {
        if (port <= 0) return emptySet()
        return runCatching {
            http.newCall(reqBuilder("/v1/favorites?site_id=${enc(siteId)}&kind=${enc(kind)}").build()).execute().use { resp ->
                if (!resp.isSuccessful) return@use emptySet()
                val arr = JSONObject(resp.body?.string() ?: return@use emptySet()).optJSONArray("favorites") ?: return@use emptySet()
                buildSet {
                    for (i in 0 until arr.length()) add(arr.getJSONObject(i).optString("remote_path"))
                }
            }
        }.getOrDefault(emptySet())
    }

    fun setFavorite(siteId: String, remotePath: String, kind: String, favorited: Boolean): Boolean {
        if (port <= 0) return false
        return runCatching {
            val body = JSONObject()
                .put("site_id", siteId)
                .put("remote_path", remotePath)
                .put("kind", kind)
                .put("deleted", !favorited)
                .toString().toRequestBody(jsonType)
            http.newCall(reqBuilder("/v1/favorites").post(body).build()).execute().use { it.isSuccessful }
        }.getOrDefault(false)
    }

    fun bootstrapCinema(payloadJson: String): Boolean {
        if (port <= 0) return false
        return runCatching {
            val body = payloadJson.toRequestBody(jsonType)
            http.newCall(reqBuilder("/v1/cinema/bootstrap").post(body).build()).execute().use { it.isSuccessful }
        }.getOrDefault(false)
    }

    fun bootstrapPhotos(payloadJson: String): Boolean {
        if (port <= 0) return false
        return runCatching {
            val body = payloadJson.toRequestBody(jsonType)
            http.newCall(reqBuilder("/v1/photos/bootstrap").post(body).build()).execute().use { it.isSuccessful }
        }.getOrDefault(false)
    }

    fun bootstrapMusic(payloadJson: String): Boolean {
        if (port <= 0) return false
        return runCatching {
            val body = payloadJson.toRequestBody(jsonType)
            http.newCall(reqBuilder("/v1/music/bootstrap").post(body).build()).execute().use { it.isSuccessful }
        }.getOrDefault(false)
    }

    fun exportLibraryBundle(site: String): JSONObject {
        val req = reqBuilder("/v1/config/export?format=bundle&site_id=" + enc(site)).build()
        return http.newCall(req).execute().use { response ->
            check(response.isSuccessful) { "读取媒体库失败" }
            JSONObject(response.body!!.string()).also { it.getJSONObject("engine_data").getJSONArray("scopes") }
        }
    }

    fun importLibraryBundle(site: String, root: JSONObject): Int {
        val body = JSONObject().put("target_site_id", site)
        // Keep remote site credentials and native preferences in the shell.
        for (key in listOf("engine_data", "scopes", "scraper", "photos")) {
            if (root.has(key)) body.put(key, root.get(key))
        }
        if (!body.has("engine_data") && root.optInt("schema_version") == 2) body.put("engine_data", root)
        val req = reqBuilder("/v1/config/import").post(body.toString().toRequestBody(jsonType)).build()
        return http.newCall(req).execute().use { response ->
            check(response.isSuccessful) { "媒体库导入未完成" }
            val result = JSONObject(response.body!!.string())
            check(result.getBoolean("ok")) { "媒体库导入未完成" }
            result.getInt("imported_scopes")
        }
    }

    fun bootstrapApp(payloadJson: String): Boolean {
        val p = port
        if (p <= 0) return false
        return runCatching {
            val req = reqBuilder("/v1/app/bootstrap")
                .post(payloadJson.toRequestBody(jsonType))
                .build()
            http.newCall(req).execute().use { it.isSuccessful }
        }.getOrDefault(false)
    }

    fun pushAppHostState(payloadJson: String): Boolean {
        val p = port
        if (p <= 0) return false
        return runCatching {
            val req = reqBuilder("/v1/app/host-state")
                .post(payloadJson.toRequestBody(jsonType))
                .build()
            http.newCall(req).execute().use { it.isSuccessful }
        }.getOrDefault(false)
    }

    fun bootstrapBooks(payloadJson: String): Boolean {
        if (port <= 0) return false
        return runCatching {
            val body = payloadJson.toRequestBody(jsonType)
            http.newCall(reqBuilder("/v1/books/bootstrap").post(body).build()).execute().use { it.isSuccessful }
        }.getOrDefault(false)
    }

    fun postBookProgress(siteId: String, remotePath: String, fraction: Double, cfi: String): Boolean {
        if (port <= 0) return false
        return runCatching {
            val body = JSONObject()
                .put("site_id", siteId)
                .put("remote_path", remotePath)
                .put("fraction", fraction.coerceIn(0.0, 1.0))
                .put("cfi", cfi)
                .toString().toRequestBody(jsonType)
            http.newCall(reqBuilder("/v1/books/progress").post(body).build()).execute().use { it.isSuccessful }
        }.getOrDefault(false)
    }

    fun postVideoProgress(siteId: String, remotePath: String, posSec: Double, durSec: Double): Boolean {
        if (port <= 0) return false
        return runCatching {
            val body = JSONObject()
                .put("site_id", siteId)
                .put("remote_path", remotePath)
                .put("kind", "video")
                .put("position_sec", posSec)
                .put("duration_sec", durSec)
                .put("updated_at", System.currentTimeMillis() / 1000.0)
                .toString().toRequestBody(jsonType)
            http.newCall(reqBuilder("/v1/progress").post(body).build()).execute().use { it.isSuccessful }
        }.getOrDefault(false)
    }

    fun fetchEngineLogs(limit: Int = 300): List<String> {
        if (port <= 0) return emptyList()
        return runCatching {
            http.newCall(reqBuilder("/v1/diagnostics/logs?limit=$limit").build()).execute().use { resp ->
                if (!resp.isSuccessful) return@use emptyList()
                val arr = JSONObject(resp.body?.string() ?: return@use emptyList()).optJSONArray("lines") ?: return@use emptyList()
                buildList {
                    for (i in 0 until arr.length()) add(arr.optString(i))
                }
            }
        }.getOrDefault(emptyList())
    }
}
