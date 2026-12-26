package io.openlistdrive.mobile

import android.content.Context
import org.json.JSONArray
import org.json.JSONObject

// Read only. /v1/app/bootstrap records a transactional receipt for each legacy
// scope. An unchanged preference must never restore a deleted engine scope.
internal fun legacyLibrarySnapshot(context: Context, site: String): JSONObject {
    val scopes = JSONArray()
    fun add(path: String, kind: String) {
        if (path.isBlank() || kind.isBlank()) return
        scopes.put(JSONObject()
            .put("site_id", site).put("root_path", path).put("kind", kind)
            .put("label", path.substringAfterLast('/').ifEmpty { "/" })
            .put("writeback_nfo", kind in setOf("movie", "tv", "anime")))
    }
    for ((name, fixedKind) in mapOf("android_cinema_v2" to "", "android_music_v2" to "music", "android_books_v1" to "books")) {
        val prefs = context.getSharedPreferences(name, Context.MODE_PRIVATE)
        val rows = runCatching { JSONArray(prefs.getString("scopes_$site", "[]") ?: "[]") }.getOrNull() ?: continue
        for (i in 0 until rows.length()) {
            val row = rows.optJSONObject(i) ?: continue
            add(row.optString("rootPath").trim(), fixedKind.ifBlank { row.optString("kind").trim() })
        }
    }
    val album = context.getSharedPreferences("drive", Context.MODE_PRIVATE).getString("source", "").orEmpty().trim()
    if (album != "/") add(album, "photos")
    val cinema = context.getSharedPreferences("android_cinema_v2", Context.MODE_PRIVATE)
    val result = JSONObject().put("scopes", scopes)
    if (cinema.contains("tmdbKey") || cinema.contains("tmdbBase")) {
        result.put("scraper_config", JSONObject()
            .put("tmdb_api_key", cinema.getString("tmdbKey", "").orEmpty())
            .put("tmdb_api_base", cinema.getString("tmdbBase", "").orEmpty().ifBlank { "https://api.themoviedb.org/3" })
            .put("tmdb_image_base", "https://image.tmdb.org/t/p/w500")
            .put("bangumi_api_base", "https://api.bgm.tv")
            .put("default_writeback", true))
    }
    return result
}
