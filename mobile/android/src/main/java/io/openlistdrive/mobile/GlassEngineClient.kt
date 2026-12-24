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

/**
 * Thin Android client for the unified Go backend (`engine-go/mobile`).
 * Keeps media renaming, scraping, lyrics, and book-source logic in ONE single Go backend across all 4 platforms.
 */
internal object AndroidGlassEngineClient {
    @Volatile var port: Int = 0
    @Volatile var token: String = ""
    val isConnected: Boolean get() = port > 0

    private val http = OkHttpClient.Builder()
        .connectTimeout(8, TimeUnit.SECONDS)
        .readTimeout(45, TimeUnit.SECONDS)
        .build()

    private val jsonType = "application/json; charset=utf-8".toMediaType()

    private fun reqBuilder(path: String): Request.Builder {
        val b = Request.Builder().url("http://127.0.0.1:$port$path")
        if (token.isNotEmpty()) b.header("Authorization", "Bearer $token")
        return b
    }

    fun fetchOnlineLyrics(artist: String, title: String, fileName: String): Pair<List<LrcLine>, String>? {
        val p = port
        if (p <= 0) return null
        return runCatching {
            val url = "/v1/music/lyrics" +
                "?artist=${URLEncoder.encode(artist, "UTF-8")}" +
                "&title=${URLEncoder.encode(title, "UTF-8")}" +
                "&filename=${URLEncoder.encode(fileName, "UTF-8")}&netease=1"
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
        tmdbApiKey: String
    ): Result<List<RenamePlanItemDto>> = runCatching {
        check(port > 0) { "统一 Go 后端尚未就绪" }
        val body = JSONObject()
            .put("openlist_url", openListUrl)
            .put("openlist_token", openListToken)
            .put("dir_path", dirPath)
            .put("kind", kind)
            .put("resolve_online", resolveOnline)
            .put("tmdb_api_key", tmdbApiKey)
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
        tmdbApiKey: String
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
}
