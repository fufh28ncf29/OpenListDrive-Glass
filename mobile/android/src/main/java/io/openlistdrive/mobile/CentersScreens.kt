package io.openlistdrive.mobile

import android.content.Context
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.os.Handler
import android.os.Looper
import android.util.LruCache
import android.webkit.JavascriptInterface
import android.webkit.WebView
import android.webkit.WebViewClient
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.grid.GridCells
import androidx.compose.foundation.lazy.grid.GridItemSpan
import androidx.compose.foundation.lazy.grid.LazyVerticalGrid
import androidx.compose.foundation.lazy.grid.items
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.viewinterop.AndroidView
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner
import io.openlistdrive.shared.BookCatalogRules
import io.openlistdrive.shared.MediaTitleParser
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import org.json.JSONArray
import org.json.JSONObject
import java.net.URLEncoder
import java.security.MessageDigest
import java.util.concurrent.TimeUnit

private val VIDEO_EXTS = setOf("mp4", "mkv", "mov", "avi", "m4v", "webm", "ts", "m2ts")
private val AUDIO_EXTS = setOf("mp3", "flac", "wav", "aac", "m4a", "ogg", "opus", "alac")
private val BOOK_EXTS = setOf("epub", "mobi", "azw3", "fb2", "pdf", "txt", "md", "markdown", "cbz", "cbr")

private data class AndroidCenterScope(
    val rootPath: String,
    val kind: String // movie | tv | anime | video_personal | music | books
)

private data class AndroidMediaMeta(
    val title: String,
    val overview: String,
    val posterUrl: String,
    val rating: Double,
    val year: String,
    val kind: String
)

private object PosterBitmapCache {
    private val http = OkHttpClient.Builder().connectTimeout(8, TimeUnit.SECONDS).readTimeout(12, TimeUnit.SECONDS).build()
    private val cache = object : LruCache<String, Bitmap>(24 * 1024 * 1024) {
        override fun sizeOf(key: String, value: Bitmap): Int = value.allocationByteCount
    }

    suspend fun load(url: String): Bitmap? {
        if (url.isBlank()) return null
        cache.get(url)?.let { return it }
        return withContext(Dispatchers.IO) {
            runCatching {
                val req = Request.Builder().url(url).header("User-Agent", "OpenListDrive-Glass/1.0").build()
                http.newCall(req).execute().use { resp ->
                    if (!resp.isSuccessful) return@use null
                    val bytes = resp.body?.bytes() ?: return@use null
                    val opts = BitmapFactory.Options().apply { inJustDecodeBounds = true }
                    BitmapFactory.decodeByteArray(bytes, 0, bytes.size, opts)
                    var sample = 1
                    while (opts.outWidth / sample > 640 || opts.outHeight / sample > 960) sample *= 2
                    val bmp = BitmapFactory.decodeByteArray(bytes, 0, bytes.size, BitmapFactory.Options().apply { inSampleSize = sample })
                    if (bmp != null) cache.put(url, bmp)
                    bmp
                }
            }.getOrNull()
        }
    }
}

private fun loadScopes(prefs: android.content.SharedPreferences, key: String): List<AndroidCenterScope> {
    val raw = prefs.getString(key, null) ?: return emptyList()
    return runCatching {
        val arr = JSONArray(raw)
        buildList {
            for (i in 0 until arr.length()) {
                val o = arr.getJSONObject(i)
                val p = o.optString("rootPath").trim()
                val k = o.optString("kind").trim()
                if (p.isNotEmpty() && k.isNotEmpty()) add(AndroidCenterScope(p, k))
            }
        }
    }.getOrDefault(emptyList())
}

private fun saveScopes(prefs: android.content.SharedPreferences, key: String, scopes: List<AndroidCenterScope>) {
    val arr = JSONArray()
    scopes.forEach { arr.put(JSONObject().put("rootPath", it.rootPath).put("kind", it.kind)) }
    prefs.edit().putString(key, arr.toString()).apply()
}

private fun loadMeta(prefs: android.content.SharedPreferences, path: String): AndroidMediaMeta? {
    val raw = prefs.getString("meta_$path", null) ?: return null
    return runCatching {
        val o = JSONObject(raw)
        AndroidMediaMeta(
            title = o.optString("title"),
            overview = o.optString("overview"),
            posterUrl = o.optString("posterUrl"),
            rating = o.optDouble("rating", 0.0),
            year = o.optString("year"),
            kind = o.optString("kind")
        )
    }.getOrNull()
}

private fun saveMeta(prefs: android.content.SharedPreferences, path: String, meta: AndroidMediaMeta) {
    val o = JSONObject()
        .put("title", meta.title)
        .put("overview", meta.overview)
        .put("posterUrl", meta.posterUrl)
        .put("rating", meta.rating)
        .put("year", meta.year)
        .put("kind", meta.kind)
    prefs.edit().putString("meta_$path", o.toString()).apply()
}

private data class CinemaScanResult(
    val videos: List<Entry>,
    val sidecarPosters: Map<String, Entry>
)

private suspend fun scanCinemaWithSidecars(drive: Drive, roots: List<String>): CinemaScanResult = withContext(Dispatchers.IO) {
    if (roots.isEmpty()) return@withContext CinemaScanResult(emptyList(), emptyMap())
    val videos = mutableListOf<Entry>()
    val posters = mutableMapOf<String, Entry>()
    val seen = mutableSetOf<String>()
    for (root in roots.distinct()) {
        val queue = ArrayDeque<String>()
        queue.add(root)
        var visited = 0
        while (queue.isNotEmpty() && visited < 80) {
            val dir = queue.removeFirst()
            visited++
            val dirEntries = mutableListOf<Entry>()
            var page = 1
            var pagesLoaded = 0
            while (page > 0 && pagesLoaded < 12) {
                val batch = runCatching { drive.list(dir, page, false) }
                    .onFailure { Diagnostics.warn("Cinema", "List failed dir=$dir page=$page: ${it.message}") }
                    .getOrNull() ?: break
                dirEntries.addAll(batch.entries)
                page = batch.next
                pagesLoaded++
            }
            // Run the EXACT SAME SidecarAnalyzer as FileBrowserScreen so -poster/-thumb/same-stem images ALWAYS pair!
            val sidecar = SidecarAnalyzer.analyze(dirEntries, hideSidecars = true)
            posters.putAll(sidecar.posterByVideo)
            for (e in dirEntries) {
                if (e.dir) {
                    if (queue.size < 80) queue.add(e.path)
                } else {
                    val ext = e.name.substringAfterLast('.', "").lowercase()
                    if (ext in VIDEO_EXTS && seen.add(e.path)) videos.add(e)
                }
            }
        }
    }
    Diagnostics.info("Cinema", "Scanned ${roots.size} scope(s): ${videos.size} videos, ${posters.size} paired sidecar posters")
    CinemaScanResult(videos.sortedWith(compareBy { it.name.lowercase() }), posters)
}

/**
 * 4-tier artwork resolver matching File Browser reliability:
 * 1. Online scraped TMDB/Bangumi posterUrl (if present)
 * 2. Same-directory sidecar poster/thumb image (-poster/-thumb/same-stem .jpg/.png/.webp)
 * 3. OpenList cloud thumbnail URL (supports 302 CDN redirects)
 * 4. Android MediaMetadataRetriever video frame extraction (cached to disk)
 */
private suspend fun loadCinemaArtwork(
    drive: Drive,
    item: Entry,
    scrapedPosterUrl: String?,
    sidecarPoster: Entry?
): Bitmap? {
    if (!scrapedPosterUrl.isNullOrBlank()) {
        PosterBitmapCache.load(scrapedPosterUrl)?.let { return it }
    }
    if (sidecarPoster != null) {
        drive.bitmap(sidecarPoster, large = false, fill = true)?.let { return it }
        Diagnostics.debug("CinemaThumb", "Sidecar poster decode failed: ${sidecarPoster.path}")
    }
    val direct = drive.bitmap(item, large = false, fill = true)
    if (direct == null) {
        Diagnostics.debug("CinemaThumb", "All artwork tiers returned null for ${item.path} (hasSidecar=${sidecarPoster != null}, thumbBlank=${item.thumb.isBlank()})")
    }
    return direct
}

private suspend fun scanEntriesByExts(drive: Drive, roots: List<String>, exts: Set<String>): List<Entry> = withContext(Dispatchers.IO) {
    if (roots.isEmpty()) return@withContext emptyList()
    val out = mutableListOf<Entry>()
    val seen = mutableSetOf<String>()
    for (root in roots.distinct()) {
        val queue = ArrayDeque<String>()
        queue.add(root)
        var visited = 0
        while (queue.isNotEmpty() && visited < 60) {
            val dir = queue.removeFirst()
            visited++
            var page = 1
            var pagesLoaded = 0
            while (page > 0 && pagesLoaded < 10) {
                val batch = runCatching { drive.list(dir, page, false) }
                    .onFailure { Diagnostics.warn("Centers", "List failed dir=$dir page=$page: ${it.message}") }
                    .getOrNull() ?: break
                for (e in batch.entries) {
                    if (e.dir) {
                        if (queue.size < 60) queue.add(e.path)
                    } else {
                        val ext = e.name.substringAfterLast('.', "").lowercase()
                        if (ext in exts && seen.add(e.path)) out.add(e)
                    }
                }
                page = batch.next
                pagesLoaded++
            }
        }
    }
    out.sortedWith(compareBy { it.name.lowercase() })
}

@Composable
private fun EmptyScopesCard(
    icon: androidx.compose.ui.graphics.vector.ImageVector,
    title: String,
    subtitle: String,
    onAddFolder: () -> Unit,
    onBrowseRootTemp: () -> Unit
) {
    Box(Modifier.fillMaxSize().padding(18.dp), contentAlignment = Alignment.Center) {
        ElevatedCard(shape = RoundedCornerShape(24.dp), modifier = Modifier.fillMaxWidth()) {
            Column(
                Modifier.padding(24.dp),
                horizontalAlignment = Alignment.CenterHorizontally,
                verticalArrangement = Arrangement.spacedBy(12.dp)
            ) {
                Icon(icon, null, tint = MaterialTheme.colorScheme.primary, modifier = Modifier.size(46.dp))
                Text(title, style = MaterialTheme.typography.titleMedium, fontWeight = FontWeight.Bold)
                Text(subtitle, style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
                Row(horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                    Button(onClick = onAddFolder) {
                        Icon(Icons.Default.CreateNewFolder, null, modifier = Modifier.size(18.dp))
                        Spacer(Modifier.width(6.dp))
                        Text("添加目录")
                    }
                    OutlinedButton(onClick = onBrowseRootTemp) {
                        Text("临时浏览根目录")
                    }
                }
            }
        }
    }
}

// MARK: - 0. Android Unified Time Photos Hub (Apple Liquid Glass × Immich + Go 380px Thumbnail Engine)

private class AndroidPhotosJsBridge(
    private val onPlayVideo: (path: String, name: String, sign: String, size: Long) -> Unit,
    private val onDownload: (path: String, name: String, sign: String, size: Long) -> Unit,
    private val onOpenSynology: () -> Unit
) {
    @JavascriptInterface
    fun postMessage(rawJson: String) {
        runCatching {
            val obj = JSONObject(rawJson)
            when (obj.optString("type")) {
                "play_video" -> {
                    val path = obj.optString("remote_path").trim()
                    if (path.isNotEmpty()) {
                        val name = obj.optString("name").ifBlank { path.substringAfterLast('/') }
                        val sign = obj.optString("sign")
                        val size = obj.optLong("size", 0L)
                        Handler(Looper.getMainLooper()).post { onPlayVideo(path, name, sign, size) }
                    }
                }
                "download" -> {
                    val path = obj.optString("remote_path").trim()
                    if (path.isNotEmpty()) {
                        val name = obj.optString("name").ifBlank { path.substringAfterLast('/') }
                        val sign = obj.optString("sign")
                        val size = obj.optLong("size", 0L)
                        Handler(Looper.getMainLooper()).post { onDownload(path, name, sign, size) }
                    }
                }
                "open_synology" -> {
                    Handler(Looper.getMainLooper()).post { onOpenSynology() }
                }
            }
        }
    }
}

@Composable
internal fun AndroidPhotosScreen(
    drive: Drive,
    albumRoot: String,
    onOpenSynology: () -> Unit
) {
    val ctx = LocalContext.current
    val scope = rememberCoroutineScope()
    val lifecycleOwner = LocalLifecycleOwner.current
    val darkTheme = androidx.compose.foundation.isSystemInDarkTheme()
    val themeStr = if (darkTheme) "dark" else "light"

    var hubUrl by remember(drive.siteId) { mutableStateOf<String?>(null) }
    var bootFailed by remember(drive.siteId) { mutableStateOf(false) }
    var statusMessage by remember(drive.siteId) { mutableStateOf("正在启动时光相册统一缩略图引擎…") }
    var retryTick by remember(drive.siteId) { mutableIntStateOf(0) }
    var webViewRef by remember { mutableStateOf<WebView?>(null) }

    DisposableEffect(lifecycleOwner) {
        val observer = LifecycleEventObserver { _, event ->
            if (event == Lifecycle.Event.ON_RESUME) {
                webViewRef?.evaluateJavascript("window.__glassPhotosRefresh && window.__glassPhotosRefresh()", null)
            }
        }
        lifecycleOwner.lifecycle.addObserver(observer)
        onDispose { lifecycleOwner.lifecycle.removeObserver(observer) }
    }

    LaunchedEffect(drive.siteId, retryTick) {
        bootFailed = false
        hubUrl = null
        statusMessage = "正在启动时光相册统一缩略图引擎…"

        val engine = AndroidGlassEngineClient
        var tries = 0
        while ((engine.port <= 0 || engine.token.isBlank()) && tries < 24) {
            delay(150)
            tries++
        }
        if (engine.port <= 0 || engine.token.isBlank()) {
            bootFailed = true
            statusMessage = "本机统一引擎尚未就绪，请点击重试"
            return@LaunchedEffect
        }

        withContext(Dispatchers.IO) {
            val scopeArr = JSONArray()
            val trimmedRoot = albumRoot.trim()
            if (trimmedRoot.isNotEmpty() && trimmedRoot != "/") {
                scopeArr.put(
                    JSONObject()
                        .put("site_id", drive.siteId)
                        .put("root_path", trimmedRoot)
                        .put("kind", "photos")
                        .put("label", trimmedRoot.substringAfterLast('/').ifEmpty { "云端相册" })
                )
            }
            val payload = JSONObject()
                .put("site_id", drive.siteId)
                .put("openlist_url", drive.base)
                .put("openlist_token", drive.token)
                .put("scopes", scopeArr)
            engine.bootstrapPhotos(payload.toString())
        }

        val key = MessageDigest.getInstance("SHA-256")
            .digest(("glass-photos:" + engine.token).toByteArray())
            .joinToString("") { "%02x".format(it) }
        val encodedSite = URLEncoder.encode(drive.siteId, "UTF-8")
        hubUrl = "http://127.0.0.1:${engine.port}/v1/photos-ui#key=$key&site_id=$encodedSite&platform=android&safe_bottom=16&theme=$themeStr"
    }

    LaunchedEffect(themeStr) {
        webViewRef?.evaluateJavascript("window.__glassPhotosSetTheme && window.__glassPhotosSetTheme('$themeStr')", null)
    }

    Box(Modifier.fillMaxSize().background(Color(0xFF080B12))) {
        val url = hubUrl
        if (url != null) {
            AndroidView(
                modifier = Modifier.fillMaxSize().statusBarsPadding(),
                factory = { context ->
                    WebView(context).apply {
                        setBackgroundColor(android.graphics.Color.parseColor("#080B12"))
                        settings.javaScriptEnabled = true
                        settings.domStorageEnabled = true
                        settings.allowFileAccess = false
                        webViewClient = WebViewClient()
                        addJavascriptInterface(
                            AndroidPhotosJsBridge(
                                onPlayVideo = { path, _, sign, size ->
                                    val entry = Entry(path = path, dir = false, size = size, sign = sign, modified = "", thumb = "")
                                    PlaybackActivity.video(ctx, drive, entry)
                                },
                                onDownload = { path, name, sign, size ->
                                    val entry = Entry(path = path, dir = false, size = size, sign = sign, modified = "", thumb = "")
                                    scope.launch {
                                        runCatching { drive.downloadToFile(entry) {} }
                                            .onSuccess { file ->
                                                android.widget.Toast.makeText(ctx, "已下载：${file.name}", android.widget.Toast.LENGTH_SHORT).show()
                                            }
                                            .onFailure { err ->
                                                android.widget.Toast.makeText(ctx, "下载失败：${err.message ?: name}", android.widget.Toast.LENGTH_SHORT).show()
                                            }
                                    }
                                },
                                onOpenSynology = onOpenSynology
                            ),
                            "AndroidPhotosBridge"
                        )
                        loadUrl(url)
                        webViewRef = this
                    }
                },
                update = { wv ->
                    if (wv.url != url) wv.loadUrl(url)
                }
            )
        } else {
            Column(
                Modifier.align(Alignment.Center).padding(28.dp),
                horizontalAlignment = Alignment.CenterHorizontally,
                verticalArrangement = Arrangement.spacedBy(12.dp)
            ) {
                if (!bootFailed) {
                    CircularProgressIndicator(color = Color(0xFF4C9AFF))
                } else {
                    Icon(Icons.Default.PhotoLibrary, null, tint = Color(0xFF4C9AFF), modifier = Modifier.size(44.dp))
                }
                Text(statusMessage, color = Color.White, style = MaterialTheme.typography.bodyMedium)
                if (bootFailed) {
                    Button(onClick = { retryTick++ }) { Text("重新连接时光相册") }
                }
            }
        }
    }
}

// MARK: - 1. Android Cinema Center (Unified Infuse / Tsukimi / 视界 Hub + Native ExoPlayer PlaybackActivity)

private class AndroidCinemaJsBridge(
    private val onPlay: (path: String, name: String, sign: String, size: Long) -> Unit,
    private val onScraperSaved: (tmdbKey: String, tmdbBase: String) -> Unit,
    private val onCloudFilesUpdated: (dirs: Set<String>) -> Unit = {}
) {
    @JavascriptInterface
    fun postMessage(rawJson: String) {
        runCatching {
            val obj = JSONObject(rawJson)
            when (obj.optString("type")) {
                "play" -> {
                    val path = obj.optString("remote_path").trim()
                    if (path.isNotEmpty()) {
                        val name = obj.optString("name").ifBlank { path.substringAfterLast('/') }
                        val sign = obj.optString("sign")
                        val size = obj.optLong("size", 0L)
                        Handler(Looper.getMainLooper()).post { onPlay(path, name, sign, size) }
                    }
                }
                "scraper_saved" -> {
                    val cfg = obj.optJSONObject("config") ?: return
                    val key = cfg.optString("tmdb_api_key")
                    val base = cfg.optString("tmdb_api_base", "https://api.themoviedb.org/3")
                    Handler(Looper.getMainLooper()).post { onScraperSaved(key, base) }
                }
                "cloud_files_updated" -> {
                    val arr = obj.optJSONArray("dirs") ?: return
                    val dirs = mutableSetOf<String>()
                    for (i in 0 until arr.length()) {
                        val d = arr.optString(i).trim()
                        if (d.isNotEmpty()) dirs.add(d)
                    }
                    if (dirs.isNotEmpty()) {
                        onCloudFilesUpdated(dirs)
                    }
                }
            }
        }
    }
}

@Composable
internal fun AndroidCinemaScreen(drive: Drive) {
    val ctx = LocalContext.current
    val lifecycleOwner = LocalLifecycleOwner.current
    val prefs = remember { ctx.getSharedPreferences("android_cinema_v2", Context.MODE_PRIVATE) }

    var hubUrl by remember(drive.siteId) { mutableStateOf<String?>(null) }
    var bootFailed by remember(drive.siteId) { mutableStateOf(false) }
    var statusMessage by remember(drive.siteId) { mutableStateOf("正在启动视界影院统一引擎…") }
    var retryTick by remember(drive.siteId) { mutableIntStateOf(0) }
    var webViewRef by remember { mutableStateOf<WebView?>(null) }

    DisposableEffect(lifecycleOwner) {
        val observer = LifecycleEventObserver { _, event ->
            if (event == Lifecycle.Event.ON_RESUME) {
                webViewRef?.evaluateJavascript("window.__glassCinemaRefresh && window.__glassCinemaRefresh()", null)
            }
        }
        lifecycleOwner.lifecycle.addObserver(observer)
        onDispose { lifecycleOwner.lifecycle.removeObserver(observer) }
    }

    LaunchedEffect(drive.siteId, retryTick) {
        bootFailed = false
        hubUrl = null
        statusMessage = "正在启动视界影院统一引擎…"

        val engine = AndroidGlassEngineClient
        var tries = 0
        while ((engine.port <= 0 || engine.token.isBlank()) && tries < 24) {
            delay(150)
            tries++
        }
        if (engine.port <= 0 || engine.token.isBlank()) {
            bootFailed = true
            statusMessage = "本机统一影院引擎尚未就绪，请点击重试"
            return@LaunchedEffect
        }

        val existingScopes = loadScopes(prefs, "scopes_${drive.siteId}")
        val tmdbKey = prefs.getString("tmdbKey", "") ?: ""
        val tmdbBase = prefs.getString("tmdbBase", "https://api.themoviedb.org/3") ?: "https://api.themoviedb.org/3"

        withContext(Dispatchers.IO) {
            val scopeArr = JSONArray()
            existingScopes.forEach { sc ->
                scopeArr.put(
                    JSONObject()
                        .put("site_id", drive.siteId)
                        .put("root_path", sc.rootPath)
                        .put("kind", sc.kind)
                        .put("writeback_nfo", sc.kind != "video_personal")
                        .put("label", sc.rootPath.substringAfterLast('/').ifEmpty { "根目录" })
                )
            }
            val payload = JSONObject()
                .put("site_id", drive.siteId)
                .put("openlist_url", drive.base)
                .put("openlist_token", drive.token)
                .put("scopes", scopeArr)
                .put(
                    "scraper_config",
                    JSONObject()
                        .put("tmdb_api_key", tmdbKey)
                        .put("tmdb_api_base", tmdbBase)
                        .put("tmdb_image_base", "https://image.tmdb.org/t/p/w500")
                        .put("bangumi_api_base", "https://api.bgm.tv")
                        .put("default_writeback", true)
                )
            engine.bootstrapCinema(payload.toString())
        }

        val key = MessageDigest.getInstance("SHA-256")
            .digest(("glass-cinema:" + engine.token).toByteArray())
            .joinToString("") { "%02x".format(it) }
        val encodedSite = URLEncoder.encode(drive.siteId, "UTF-8")
        hubUrl = "http://127.0.0.1:${engine.port}/v1/cinema-ui#key=$key&site_id=$encodedSite&platform=android&safe_bottom=76"
    }

    Box(Modifier.fillMaxSize().background(Color(0xFF07090F))) {
        val url = hubUrl
        if (url != null) {
            AndroidView(
                modifier = Modifier.fillMaxSize().statusBarsPadding(),
                factory = { context ->
                    WebView(context).apply {
                        setBackgroundColor(android.graphics.Color.parseColor("#07090F"))
                        settings.javaScriptEnabled = true
                        settings.domStorageEnabled = true
                        settings.allowFileAccess = false
                        webViewClient = WebViewClient()
                        addJavascriptInterface(
                            AndroidCinemaJsBridge(
                                onPlay = { path, _, sign, size ->
                                    val entry = Entry(path = path, dir = false, size = size, sign = sign, modified = "", thumb = "")
                                    PlaybackActivity.video(ctx, drive, entry)
                                },
                                onScraperSaved = { k, b ->
                                    prefs.edit()
                                        .putString("tmdbKey", k.trim())
                                        .putString("tmdbBase", b.trim().ifEmpty { "https://api.themoviedb.org/3" })
                                        .apply()
                                },
                                onCloudFilesUpdated = { dirs ->
                                    Thread {
                                        drive.invalidateListings(paths = dirs)
                                    }.start()
                                }
                            ),
                            "AndroidCinemaBridge"
                        )
                        loadUrl(url)
                        webViewRef = this
                    }
                },
                update = { wv ->
                    if (wv.url != url) wv.loadUrl(url)
                }
            )
        } else {
            Column(
                Modifier.align(Alignment.Center).padding(28.dp),
                horizontalAlignment = Alignment.CenterHorizontally,
                verticalArrangement = Arrangement.spacedBy(12.dp)
            ) {
                if (!bootFailed) {
                    CircularProgressIndicator(color = Color(0xFFF5C451))
                } else {
                    Icon(Icons.Default.Movie, null, tint = Color(0xFFF5C451), modifier = Modifier.size(44.dp))
                }
                Text(statusMessage, color = Color.White, style = MaterialTheme.typography.bodyMedium)
                if (bootFailed) {
                    Button(onClick = { retryTick++ }) { Text("重新连接影院引擎") }
                }
            }
        }
    }
}

// MARK: - 2. Android Unified MeloX × Apple Music Liquid Glass Hub + Native Media3 ExoPlayer Bridge

private class AndroidMusicJsBridge(
    private val onPlayQueue: (tracks: List<Entry>, startPath: String, shuffle: Boolean) -> Unit,
    private val onTogglePlay: () -> Unit,
    private val onNext: () -> Unit,
    private val onPrev: () -> Unit,
    private val onSeek: (sec: Double) -> Unit,
    private val onVolume: (vol: Float) -> Unit,
    private val onToggleShuffle: () -> Unit,
    private val onCycleRepeat: () -> Unit,
    private val onDownload: (path: String, name: String, sign: String, size: Long) -> Unit,
    private val onApplyConfig: (lyricsAutoFetch: Boolean) -> Unit,
    private val onScopeDeleted: (rootPath: String) -> Unit
) {
    @JavascriptInterface
    fun postMessage(rawJson: String) {
        runCatching {
            val obj = JSONObject(rawJson)
            val main = Handler(Looper.getMainLooper())
            when (obj.optString("type")) {
                "play_queue" -> {
                    val startPath = obj.optString("start_path").trim()
                    val shuffle = obj.optBoolean("shuffle", false)
                    val arr = obj.optJSONArray("tracks")
                    val list = buildList {
                        if (arr != null) {
                            for (i in 0 until arr.length()) {
                                val row = arr.optJSONObject(i) ?: continue
                                val rp = row.optString("remote_path").trim()
                                if (rp.isNotEmpty()) {
                                    add(Entry(path = rp, dir = false, size = row.optLong("size", 0L), sign = row.optString("sign"), modified = "", thumb = ""))
                                }
                            }
                        }
                    }
                    if (list.isNotEmpty()) {
                        main.post { onPlayQueue(list, startPath, shuffle) }
                    }
                }
                "toggle_play" -> main.post { onTogglePlay() }
                "next" -> main.post { onNext() }
                "prev" -> main.post { onPrev() }
                "seek" -> {
                    val sec = obj.optDouble("position_sec", 0.0)
                    main.post { onSeek(sec) }
                }
                "set_volume" -> {
                    val v = obj.optDouble("volume", 0.9).toFloat()
                    main.post { onVolume(v) }
                }
                "toggle_shuffle" -> main.post { onToggleShuffle() }
                "cycle_repeat" -> main.post { onCycleRepeat() }
                "apply_melox_audio" -> {
                    val cfg = obj.optJSONObject("config")
                    if (cfg != null && cfg.has("lyrics_auto_fetch")) {
                        val on = cfg.optBoolean("lyrics_auto_fetch", true)
                        main.post { onApplyConfig(on) }
                    }
                }
                "download" -> {
                    val path = obj.optString("remote_path").trim()
                    if (path.isNotEmpty()) {
                        val name = obj.optString("name").ifBlank { path.substringAfterLast('/') }
                        val sign = obj.optString("sign")
                        val size = obj.optLong("size", 0L)
                        main.post { onDownload(path, name, sign, size) }
                    }
                }
                "scope_deleted" -> {
                    val rp = obj.optString("root_path").trim()
                    if (rp.isNotEmpty()) main.post { onScopeDeleted(rp) }
                }
            }
        }
    }
}

@Composable
internal fun AndroidMusicScreen(drive: Drive, audioController: AndroidAudioController) {
    val ctx = LocalContext.current
    val scope = rememberCoroutineScope()
    val lifecycleOwner = LocalLifecycleOwner.current
    val prefs = remember { ctx.getSharedPreferences("android_music_v2", Context.MODE_PRIVATE) }
    val scopeKey = "scopes_${drive.siteId}"
    val darkTheme = androidx.compose.foundation.isSystemInDarkTheme()
    val themeStr = if (darkTheme) "dark" else "light"

    var hubUrl by remember(drive.siteId) { mutableStateOf<String?>(null) }
    var bootFailed by remember(drive.siteId) { mutableStateOf(false) }
    var statusMessage by remember(drive.siteId) { mutableStateOf("正在启动 MeloX 统一音乐引擎…") }
    var retryTick by remember(drive.siteId) { mutableIntStateOf(0) }
    var webViewRef by remember { mutableStateOf<WebView?>(null) }

    fun pushPlaybackState(wv: WebView?) {
        wv ?: return
        val curPath = audioController.queueState.currentEntry?.ref?.normalizedPath ?: ""
        val rep = when (audioController.queueState.repeatMode) {
            io.openlistdrive.shared.RepeatMode.ONE -> "one"
            io.openlistdrive.shared.RepeatMode.ALL -> "all"
            else -> "off"
        }
        val stateJson = JSONObject()
            .put("path", curPath)
            .put("is_playing", audioController.isPlaying)
            .put("position_ms", audioController.positionMs)
            .put("duration_ms", audioController.durationMs)
            .put("shuffle", audioController.queueState.shuffleEnabled)
            .put("repeat", rep)
            .put("volume", audioController.volume.toDouble())
            .toString()
        wv.evaluateJavascript("window.__glassMusicPlaybackState && window.__glassMusicPlaybackState($stateJson)", null)
    }

    DisposableEffect(lifecycleOwner) {
        val observer = LifecycleEventObserver { _, event ->
            if (event == Lifecycle.Event.ON_RESUME) {
                webViewRef?.evaluateJavascript("window.__glassMusicRefresh && window.__glassMusicRefresh()", null)
                pushPlaybackState(webViewRef)
            }
        }
        lifecycleOwner.lifecycle.addObserver(observer)
        onDispose { lifecycleOwner.lifecycle.removeObserver(observer) }
    }

    LaunchedEffect(drive.siteId, retryTick) {
        bootFailed = false
        hubUrl = null
        statusMessage = "正在启动 MeloX 统一音乐引擎…"

        val engine = AndroidGlassEngineClient
        var tries = 0
        while ((engine.port <= 0 || engine.token.isBlank()) && tries < 24) {
            delay(150)
            tries++
        }
        if (engine.port <= 0 || engine.token.isBlank()) {
            bootFailed = true
            statusMessage = "本机统一引擎尚未就绪，请点击重试"
            return@LaunchedEffect
        }

        withContext(Dispatchers.IO) {
            val existing = loadScopes(prefs, scopeKey)
            val scopeArr = JSONArray()
            existing.forEach { sc ->
                scopeArr.put(
                    JSONObject()
                        .put("site_id", drive.siteId)
                        .put("root_path", sc.rootPath)
                        .put("kind", "music")
                        .put("label", sc.rootPath.substringAfterLast('/').ifEmpty { "云端曲库" })
                )
            }
            val payload = JSONObject()
                .put("site_id", drive.siteId)
                .put("openlist_url", drive.base)
                .put("openlist_token", drive.token)
                .put("scopes", scopeArr)
            engine.bootstrapMusic(payload.toString())
        }

        val key = MessageDigest.getInstance("SHA-256")
            .digest(("glass-music:" + engine.token).toByteArray())
            .joinToString("") { "%02x".format(it) }
        val encodedSite = URLEncoder.encode(drive.siteId, "UTF-8")
        hubUrl = "http://127.0.0.1:${engine.port}/v1/music-ui#key=$key&site_id=$encodedSite&platform=android&safe_bottom=12&theme=$themeStr"
    }

    LaunchedEffect(themeStr) {
        webViewRef?.evaluateJavascript("window.__glassMusicSetTheme && window.__glassMusicSetTheme('$themeStr')", null)
    }

    LaunchedEffect(webViewRef, audioController.isPlaying, audioController.queueState.currentEntryId) {
        while (true) {
            pushPlaybackState(webViewRef)
            delay(if (audioController.isPlaying) 180L else 550L)
        }
    }

    Box(Modifier.fillMaxSize().background(Color(0xFF050507))) {
        val url = hubUrl
        if (url != null) {
            AndroidView(
                modifier = Modifier.fillMaxSize().statusBarsPadding(),
                factory = { context ->
                    WebView(context).apply {
                        setBackgroundColor(android.graphics.Color.parseColor("#050507"))
                        settings.javaScriptEnabled = true
                        settings.domStorageEnabled = true
                        settings.allowFileAccess = false
                        webViewClient = object : WebViewClient() {
                            override fun onPageFinished(view: WebView?, url: String?) {
                                pushPlaybackState(view)
                            }
                        }
                        addJavascriptInterface(
                            AndroidMusicJsBridge(
                                onPlayQueue = { tracks, startPath, shuffle ->
                                    val target = tracks.firstOrNull { it.path.equals(startPath, ignoreCase = true) } ?: tracks.first()
                                    if (shuffle && !audioController.queueState.shuffleEnabled) audioController.toggleShuffle()
                                    audioController.playFromFolder(
                                        drive = drive,
                                        folderPath = target.path.substringBeforeLast('/', "/"),
                                        entries = tracks,
                                        startEntry = target,
                                        openImmersive = false
                                    )
                                    pushPlaybackState(webViewRef)
                                },
                                onTogglePlay = { audioController.togglePlayPause(); pushPlaybackState(webViewRef) },
                                onNext = { audioController.next(userInitiated = true); pushPlaybackState(webViewRef) },
                                onPrev = { audioController.previous(); pushPlaybackState(webViewRef) },
                                onSeek = { sec -> audioController.seekTo((sec * 1000.0).toLong()); pushPlaybackState(webViewRef) },
                                onVolume = { v -> audioController.updateVolume(v); pushPlaybackState(webViewRef) },
                                onToggleShuffle = { audioController.toggleShuffle(); pushPlaybackState(webViewRef) },
                                onCycleRepeat = { audioController.cycleRepeat(); pushPlaybackState(webViewRef) },
                                onDownload = { path, name, sign, size ->
                                    val entry = Entry(path = path, dir = false, size = size, sign = sign, modified = "", thumb = "")
                                    scope.launch {
                                        runCatching { drive.downloadToFile(entry) {} }
                                            .onSuccess { f -> android.widget.Toast.makeText(ctx, "已下载：${f.name}", android.widget.Toast.LENGTH_SHORT).show() }
                                            .onFailure { err -> android.widget.Toast.makeText(ctx, "下载失败：${err.message ?: name}", android.widget.Toast.LENGTH_SHORT).show() }
                                    }
                                },
                                onApplyConfig = { on -> audioController.lrclibEnabled = on },
                                onScopeDeleted = { rp ->
                                    val next = loadScopes(prefs, scopeKey).filterNot { it.rootPath.equals(rp, ignoreCase = true) }
                                    saveScopes(prefs, scopeKey, next)
                                }
                            ),
                            "AndroidMusicBridge"
                        )
                        loadUrl(url)
                        webViewRef = this
                    }
                },
                update = { wv ->
                    if (wv.url != url) wv.loadUrl(url)
                }
            )
        } else {
            Column(
                Modifier.align(Alignment.Center).padding(28.dp),
                horizontalAlignment = Alignment.CenterHorizontally,
                verticalArrangement = Arrangement.spacedBy(12.dp)
            ) {
                if (!bootFailed) {
                    CircularProgressIndicator(color = Color(0xFFFA2D48))
                } else {
                    Icon(Icons.Default.MusicNote, null, tint = Color(0xFFFA2D48), modifier = Modifier.size(44.dp))
                }
                Text(statusMessage, color = Color.White, style = MaterialTheme.typography.bodyMedium)
                if (bootFailed) {
                    Button(onClick = { retryTick++ }) { Text("重新连接音乐中心") }
                }
            }
        }
    }
}

// MARK: - 3. Android Unified Legado-iOS Books Hub + Native PdfRenderer & Foliate-js Immersive Reader

private class AndroidBooksJsBridge(
    private val onOpenCloudBook: (entry: Entry) -> Unit,
    private val onOpenSources: () -> Unit,
    private val onScopeDeleted: (rootPath: String) -> Unit
) {
    @JavascriptInterface
    fun postMessage(rawJson: String) {
        runCatching {
            val obj = JSONObject(rawJson)
            val main = Handler(Looper.getMainLooper())
            when (obj.optString("type")) {
                "open_cloud_book" -> {
                    val path = obj.optString("remote_path").trim()
                    if (path.isNotEmpty()) {
                        val sign = obj.optString("sign")
                        val size = obj.optLong("size", 0L)
                        val entry = Entry(path = path, dir = false, size = size, sign = sign, modified = "", thumb = "")
                        main.post { onOpenCloudBook(entry) }
                    }
                }
                "open_sources" -> main.post { onOpenSources() }
                "scope_deleted" -> {
                    val rp = obj.optString("root_path").trim()
                    if (rp.isNotEmpty()) main.post { onScopeDeleted(rp) }
                }
            }
        }
    }
}

@Composable
internal fun AndroidBooksScreen(drive: Drive) {
    val ctx = LocalContext.current
    val lifecycleOwner = LocalLifecycleOwner.current
    val prefs = remember { ctx.getSharedPreferences("android_books_v1", Context.MODE_PRIVATE) }
    val scopeKey = "scopes_${drive.siteId}"
    val darkTheme = androidx.compose.foundation.isSystemInDarkTheme()
    val themeStr = if (darkTheme) "dark" else "light"

    var hubUrl by remember(drive.siteId) { mutableStateOf<String?>(null) }
    var bootFailed by remember(drive.siteId) { mutableStateOf(false) }
    var statusMessage by remember(drive.siteId) { mutableStateOf("正在启动 Legado 统一图书中心…") }
    var retryTick by remember(drive.siteId) { mutableIntStateOf(0) }
    var webViewRef by remember { mutableStateOf<WebView?>(null) }

    DisposableEffect(lifecycleOwner) {
        val observer = LifecycleEventObserver { _, event ->
            if (event == Lifecycle.Event.ON_RESUME) {
                webViewRef?.evaluateJavascript("window.__glassBooksRefresh && window.__glassBooksRefresh()", null)
            }
        }
        lifecycleOwner.lifecycle.addObserver(observer)
        onDispose { lifecycleOwner.lifecycle.removeObserver(observer) }
    }

    LaunchedEffect(drive.siteId, retryTick) {
        bootFailed = false
        hubUrl = null
        statusMessage = "正在启动 Legado 统一图书中心…"

        val engine = AndroidGlassEngineClient
        var tries = 0
        while ((engine.port <= 0 || engine.token.isBlank()) && tries < 24) {
            delay(150)
            tries++
        }
        if (engine.port <= 0 || engine.token.isBlank()) {
            bootFailed = true
            statusMessage = "本机统一引擎尚未就绪，请点击重试"
            return@LaunchedEffect
        }

        withContext(Dispatchers.IO) {
            val existing = loadScopes(prefs, scopeKey)
            val scopeArr = JSONArray()
            existing.forEach { sc ->
                scopeArr.put(
                    JSONObject()
                        .put("site_id", drive.siteId)
                        .put("root_path", sc.rootPath)
                        .put("kind", "books")
                        .put("label", sc.rootPath.substringAfterLast('/').ifEmpty { "云端书库" })
                )
            }
            val payload = JSONObject()
                .put("site_id", drive.siteId)
                .put("openlist_url", drive.base)
                .put("openlist_token", drive.token)
                .put("scopes", scopeArr)
            engine.bootstrapBooks(payload.toString())
        }

        val key = MessageDigest.getInstance("SHA-256")
            .digest(("glass-books:" + engine.token).toByteArray())
            .joinToString("") { "%02x".format(it) }
        val encodedSite = URLEncoder.encode(drive.siteId, "UTF-8")
        hubUrl = "http://127.0.0.1:${engine.port}/v1/books-ui#key=$key&site_id=$encodedSite&platform=android&safe_bottom=12&theme=$themeStr"
    }

    LaunchedEffect(themeStr) {
        webViewRef?.evaluateJavascript("window.__glassBooksSetTheme && window.__glassBooksSetTheme('$themeStr')", null)
    }

    Box(Modifier.fillMaxSize().background(if (darkTheme) Color(0xFF0C0D10) else Color.White)) {
        val url = hubUrl
        if (url != null) {
            AndroidView(
                modifier = Modifier.fillMaxSize().statusBarsPadding(),
                factory = { context ->
                    WebView(context).apply {
                        setBackgroundColor(android.graphics.Color.parseColor(if (darkTheme) "#0C0D10" else "#FFFFFF"))
                        settings.javaScriptEnabled = true
                        settings.domStorageEnabled = true
                        settings.allowFileAccess = false
                        webViewClient = WebViewClient()
                        addJavascriptInterface(
                            AndroidBooksJsBridge(
                                onOpenCloudBook = { entry -> PlaybackActivity.book(ctx, drive, entry) },
                                onOpenSources = { PlaybackActivity.bookSources(ctx, drive) },
                                onScopeDeleted = { rp ->
                                    val next = loadScopes(prefs, scopeKey).filterNot { it.rootPath.equals(rp, ignoreCase = true) }
                                    saveScopes(prefs, scopeKey, next)
                                }
                            ),
                            "AndroidBooksBridge"
                        )
                        loadUrl(url)
                        webViewRef = this
                    }
                },
                update = { wv ->
                    if (wv.url != url) wv.loadUrl(url)
                }
            )
        } else {
            Column(
                Modifier.align(Alignment.Center).padding(28.dp),
                horizontalAlignment = Alignment.CenterHorizontally,
                verticalArrangement = Arrangement.spacedBy(12.dp)
            ) {
                if (!bootFailed) {
                    CircularProgressIndicator()
                } else {
                    Icon(Icons.Default.MenuBook, null, modifier = Modifier.size(44.dp))
                }
                Text(statusMessage, style = MaterialTheme.typography.bodyMedium)
                if (bootFailed) {
                    Button(onClick = { retryTick++ }) { Text("重新连接图书中心") }
                }
            }
        }
    }
}
