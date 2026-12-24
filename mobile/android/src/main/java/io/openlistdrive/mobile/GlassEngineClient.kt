package io.openlistdrive.mobile

import io.openlistdrive.shared.LrcLine
import okhttp3.OkHttpClient
import okhttp3.Request
import org.json.JSONObject
import java.net.URLEncoder
import java.util.concurrent.TimeUnit

/**
 * Thin Android client for the unified Go backend (`engine-go/mobile`).
 * Connects to the in-process loopback server when bound; transparently falls back to direct LRCLIB + NetEase.
 */
internal object AndroidGlassEngineClient {
    @Volatile var port: Int = 0
    @Volatile var token: String = ""
    val isConnected: Boolean get() = port > 0

    private val http = OkHttpClient.Builder()
        .connectTimeout(6, TimeUnit.SECONDS)
        .readTimeout(10, TimeUnit.SECONDS)
        .build()

    fun fetchOnlineLyrics(artist: String, title: String, fileName: String): Pair<List<LrcLine>, String>? {
        val p = port
        if (p <= 0) return null
        return runCatching {
            val url = "http://127.0.0.1:$p/v1/music/lyrics" +
                "?artist=${URLEncoder.encode(artist, "UTF-8")}" +
                "&title=${URLEncoder.encode(title, "UTF-8")}" +
                "&filename=${URLEncoder.encode(fileName, "UTF-8")}&netease=1"
            val req = Request.Builder().url(url).apply {
                if (token.isNotEmpty()) header("Authorization", "Bearer $token")
            }.build()
            http.newCall(req).execute().use { resp ->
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
                    "netease" -> "网易云双语歌词"
                    "qqmusic" -> "QQ 音乐双语歌词"
                    "lrclib" -> "LRCLIB 同步歌词"
                    else -> src
                }
            }
        }.getOrNull()
    }
}
