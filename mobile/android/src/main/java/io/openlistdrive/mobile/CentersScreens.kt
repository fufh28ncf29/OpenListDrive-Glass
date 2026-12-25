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
    private val onScraperSaved: (tmdbKey: String, tmdbBase: String) -> Unit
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

// MARK: - 2. Android Music Center (Explicit Scopes via FolderPicker + Media3 Foreground Session + LRCLIB/NetEase)

@Composable
internal fun AndroidMusicScreen(drive: Drive, audioController: AndroidAudioController) {
    val ctx = LocalContext.current
    val prefs = remember { ctx.getSharedPreferences("android_music_v2", Context.MODE_PRIVATE) }
    val scopeKey = "scopes_${drive.siteId}"
    var scopes by remember(drive.siteId) { mutableStateOf(loadScopes(prefs, scopeKey)) }
    var browseRootTemp by remember(drive.siteId) { mutableStateOf(false) }
    var showFolderPicker by remember { mutableStateOf(false) }
    var songs by remember { mutableStateOf<List<Entry>>(emptyList()) }
    var loading by remember { mutableStateOf(false) }
    var tab by remember { mutableIntStateOf(0) }

    LaunchedEffect(drive.siteId, scopes, browseRootTemp) {
        val roots = if (scopes.isNotEmpty()) scopes.map { it.rootPath } else if (browseRootTemp) listOf("/") else emptyList()
        if (roots.isEmpty()) {
            songs = emptyList()
            return@LaunchedEffect
        }
        loading = true
        songs = scanEntriesByExts(drive, roots, AUDIO_EXTS)
        loading = false
    }

    Column(Modifier.fillMaxSize().padding(horizontal = 14.dp, vertical = 10.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
        Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
            Column(Modifier.weight(1f)) {
                Text("音乐中心 (${songs.size})", style = MaterialTheme.typography.titleLarge, fontWeight = FontWeight.Bold)
                Text("按目录加载 · Media3 后台播放 · 网易云逐字/LRCLIB 歌词", style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
            }
            IconButton(onClick = { showFolderPicker = true }) { Icon(Icons.Default.CreateNewFolder, "添加音乐目录") }
            Switch(checked = audioController.lrclibEnabled, onCheckedChange = { audioController.lrclibEnabled = it })
        }

        if (scopes.isNotEmpty()) {
            Row(Modifier.fillMaxWidth().horizontalScroll(rememberScrollState()), horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                scopes.forEach { sc ->
                    InputChip(
                        selected = true,
                        onClick = {},
                        label = { Text(sc.rootPath.substringAfterLast('/').ifEmpty { "/" }) },
                        trailingIcon = {
                            Icon(Icons.Default.Close, "移除", modifier = Modifier.size(16.dp).clickable {
                                scopes = scopes.filterNot { it == sc }
                                saveScopes(prefs, scopeKey, scopes)
                            })
                        }
                    )
                }
            }
        }

        val groupedAlbums = remember(songs) {
            songs.groupBy { it.path.substringBeforeLast('/', "/").substringAfterLast('/').ifBlank { "未分类专辑" } }
                .entries.sortedByDescending { it.value.size }
        }
        val groupedArtists = remember(songs) {
            songs.groupBy {
                val base = it.name.substringBeforeLast('.')
                if (base.contains(" - ")) base.substringBefore(" - ").trim().ifBlank { "未知歌手" } else "未知歌手"
            }.entries.sortedByDescending { it.value.size }
        }

        TabRow(selectedTabIndex = tab) {
            Tab(selected = tab == 0, onClick = { tab = 0 }, text = { Text("歌曲", maxLines = 1) })
            Tab(selected = tab == 1, onClick = { tab = 1 }, text = { Text("💿 专辑", maxLines = 1) })
            Tab(selected = tab == 2, onClick = { tab = 2 }, text = { Text("🎤 歌手", maxLines = 1) })
            Tab(selected = tab == 3, onClick = { tab = 3 }, text = { Text("✨ 歌词", maxLines = 1) })
        }

        if (loading) LinearProgressIndicator(Modifier.fillMaxWidth())

        if (tab == 3) {
            OuterTuneEmbeddedMusicStage(
                controller = audioController,
                modifier = Modifier.weight(1f).padding(bottom = 86.dp)
            )
        } else if (scopes.isEmpty() && !browseRootTemp) {
            EmptyScopesCard(
                icon = Icons.Default.MusicNote,
                title = "请添加音乐目录",
                subtitle = "已停止默认扫全盘，请选择你的无损/音乐文件夹（如 /Music）。",
                onAddFolder = { showFolderPicker = true },
                onBrowseRootTemp = { browseRootTemp = true }
            )
        } else if (tab == 1) {
            LazyVerticalGrid(
                columns = GridCells.Adaptive(minSize = 148.dp),
                verticalArrangement = Arrangement.spacedBy(10.dp),
                horizontalArrangement = Arrangement.spacedBy(10.dp),
                contentPadding = PaddingValues(bottom = 96.dp),
                modifier = Modifier.weight(1f)
            ) {
                items(groupedAlbums, key = { it.key }) { (albumName, tracks) ->
                    ElevatedCard(
                        onClick = {
                            val first = tracks.first()
                            audioController.playFromFolder(drive, first.path.substringBeforeLast('/', "/"), tracks, first, openImmersive = true)
                        },
                        shape = RoundedCornerShape(16.dp)
                    ) {
                        Column(Modifier.padding(12.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
                            Box(
                                Modifier.fillMaxWidth().aspectRatio(1f).clip(RoundedCornerShape(12.dp))
                                    .background(Brush.linearGradient(listOf(Color(0xFF283A5E), Color(0xFF5A2B68)))),
                                contentAlignment = Alignment.Center
                            ) {
                                Icon(Icons.Default.Album, null, tint = Color.White.copy(alpha = 0.85f), modifier = Modifier.size(44.dp))
                            }
                            Text(albumName, style = MaterialTheme.typography.titleSmall, fontWeight = FontWeight.SemiBold, maxLines = 1, overflow = TextOverflow.Ellipsis)
                            Text("${tracks.size} 首歌曲", style = MaterialTheme.typography.labelSmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
                        }
                    }
                }
            }
        } else if (tab == 2) {
            LazyColumn(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(8.dp), contentPadding = PaddingValues(bottom = 96.dp)) {
                items(groupedArtists, key = { it.key }) { (artistName, tracks) ->
                    ElevatedCard(
                        onClick = {
                            val first = tracks.first()
                            audioController.playFromFolder(drive, first.path.substringBeforeLast('/', "/"), tracks, first, openImmersive = true)
                        },
                        modifier = Modifier.fillMaxWidth()
                    ) {
                        Row(Modifier.padding(14.dp), verticalAlignment = Alignment.CenterVertically) {
                            Icon(Icons.Default.Person, null, tint = MaterialTheme.colorScheme.primary)
                            Spacer(Modifier.width(12.dp))
                            Column(Modifier.weight(1f)) {
                                Text(artistName, fontWeight = FontWeight.SemiBold, maxLines = 1, overflow = TextOverflow.Ellipsis)
                                Text("${tracks.size} 首歌曲 · 点击立即连播", style = MaterialTheme.typography.labelSmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
                            }
                            Icon(Icons.Default.PlayArrow, null)
                        }
                    }
                }
            }
        } else {
            LazyColumn(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(6.dp), contentPadding = PaddingValues(bottom = 96.dp)) {
                items(songs, key = { it.path }) { item ->
                    ElevatedCard(
                        onClick = {
                            val folder = item.path.substringBeforeLast('/', "/")
                            audioController.playFromFolder(drive, folder, songs, item, openImmersive = true)
                        },
                        modifier = Modifier.fillMaxWidth()
                    ) {
                        Row(Modifier.padding(12.dp), verticalAlignment = Alignment.CenterVertically) {
                            Icon(Icons.Default.MusicNote, null, tint = MaterialTheme.colorScheme.primary)
                            Spacer(Modifier.width(10.dp))
                            Column(Modifier.weight(1f)) {
                                Text(item.name.substringBeforeLast('.'), fontWeight = FontWeight.Medium, maxLines = 1, overflow = TextOverflow.Ellipsis)
                                Text(item.path.substringBeforeLast('/', "/"), style = MaterialTheme.typography.labelSmall, color = MaterialTheme.colorScheme.onSurfaceVariant, maxLines = 1)
                            }
                        }
                    }
                }
            }
        }
    }

    if (showFolderPicker) {
        FolderPickerDialog(
            drive = drive,
            title = "选择要加入音乐中心的目录",
            onDismiss = { showFolderPicker = false },
            onSelect = { path ->
                val next = scopes.filterNot { it.rootPath == path } + AndroidCenterScope(path, "music")
                scopes = next
                saveScopes(prefs, scopeKey, next)
                browseRootTemp = false
                showFolderPicker = false
            }
        )
    }
}

// MARK: - 3. Android Books & Comics Center (Explicit Scopes + Native Immersive PDF + Foliate-js + Legado Book Sources)

@Composable
internal fun AndroidBooksScreen(drive: Drive) {
    val ctx = LocalContext.current
    val prefs = remember { ctx.getSharedPreferences("android_books_v1", Context.MODE_PRIVATE) }
    val scopeKey = "scopes_${drive.siteId}"
    var scopes by remember(drive.siteId) { mutableStateOf(loadScopes(prefs, scopeKey)) }
    var browseRootTemp by remember(drive.siteId) { mutableStateOf(false) }
    var showFolderPicker by remember { mutableStateOf(false) }
    var books by remember { mutableStateOf<List<Entry>>(emptyList()) }
    var loading by remember { mutableStateOf(false) }

    LaunchedEffect(drive.siteId, scopes, browseRootTemp) {
        val roots = if (scopes.isNotEmpty()) scopes.map { it.rootPath } else if (browseRootTemp) listOf("/") else emptyList()
        if (roots.isEmpty()) {
            books = emptyList()
            return@LaunchedEffect
        }
        loading = true
        val all = scanEntriesByExts(drive, roots, BOOK_EXTS)
        books = all.filter { it.suffix == "pdf" || BookCatalogRules.isBookFile(it.name) }
        loading = false
    }

    Column(Modifier.fillMaxSize().padding(horizontal = 14.dp, vertical = 10.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
        Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
            Column(Modifier.weight(1f)) {
                Text("图书中心 (${books.size})", style = MaterialTheme.typography.titleLarge, fontWeight = FontWeight.Bold)
                Text("全屏沉浸阅读 · 原生 PDF 引擎 + foliate-js + Legado 书源", style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
            }
            FilledTonalButton(onClick = { PlaybackActivity.bookSources(ctx, drive) }) { Text("在线书源") }
            IconButton(onClick = { showFolderPicker = true }) { Icon(Icons.Default.CreateNewFolder, "添加图书目录") }
        }

        if (scopes.isNotEmpty()) {
            Row(Modifier.fillMaxWidth().horizontalScroll(rememberScrollState()), horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                scopes.forEach { sc ->
                    InputChip(
                        selected = true,
                        onClick = {},
                        label = { Text(sc.rootPath.substringAfterLast('/').ifEmpty { "/" }) },
                        trailingIcon = {
                            Icon(Icons.Default.Close, "移除", modifier = Modifier.size(16.dp).clickable {
                                scopes = scopes.filterNot { it == sc }
                                saveScopes(prefs, scopeKey, scopes)
                            })
                        }
                    )
                }
            }
        }

        if (loading) LinearProgressIndicator(Modifier.fillMaxWidth())

        if (scopes.isEmpty() && !browseRootTemp) {
            EmptyScopesCard(
                icon = Icons.Default.MenuBook,
                title = "请添加电子书 / PDF 目录",
                subtitle = "已停止默认扫全盘。支持原生高清 PDF 沉浸阅读、EPUB / MOBI / TXT / CBZ 漫画，以及右上角 Legado 在线书源。",
                onAddFolder = { showFolderPicker = true },
                onBrowseRootTemp = { browseRootTemp = true }
            )
        } else {
            LazyVerticalGrid(
                columns = GridCells.Adaptive(minSize = 116.dp),
                verticalArrangement = Arrangement.spacedBy(10.dp),
                horizontalArrangement = Arrangement.spacedBy(10.dp),
                contentPadding = PaddingValues(bottom = 96.dp),
                modifier = Modifier.weight(1f)
            ) {
                items(books, key = { it.path }) { book ->
                    val ext = book.suffix.uppercase()
                    val pct = (prefs.getFloat("frac_${book.path}", 0f) * 100f).toInt()
                    ElevatedCard(
                        onClick = { PlaybackActivity.book(ctx, drive, book) },
                        shape = RoundedCornerShape(14.dp),
                        modifier = Modifier.fillMaxWidth()
                    ) {
                        Column {
                            Box(
                                Modifier.fillMaxWidth().aspectRatio(2f / 3f)
                                    .background(
                                        if (ext == "PDF") Brush.linearGradient(listOf(Color(0xFF7B1F2E), Color(0xFF3E1929)))
                                        else Brush.linearGradient(listOf(Color(0xFF1F4B8E), Color(0xFF3A2D6E)))
                                    )
                                    .padding(10.dp)
                            ) {
                                Surface(color = Color.Black.copy(alpha = 0.45f), shape = RoundedCornerShape(6.dp)) {
                                    Text(ext, color = Color.White, style = MaterialTheme.typography.labelSmall, modifier = Modifier.padding(horizontal = 6.dp, vertical = 2.dp))
                                }
                                Text(
                                    book.name.substringBeforeLast('.'),
                                    color = Color.White,
                                    fontWeight = FontWeight.Bold,
                                    style = MaterialTheme.typography.bodySmall,
                                    maxLines = 4,
                                    overflow = TextOverflow.Ellipsis,
                                    modifier = Modifier.align(Alignment.BottomStart)
                                )
                            }
                            Text(
                                if (pct > 0) "已读 $pct%" else formatBytes(book.size),
                                style = MaterialTheme.typography.labelSmall,
                                color = MaterialTheme.colorScheme.onSurfaceVariant,
                                modifier = Modifier.padding(8.dp)
                            )
                        }
                    }
                }
            }
        }
    }

    if (showFolderPicker) {
        FolderPickerDialog(
            drive = drive,
            title = "选择要加入图书中心的目录",
            onDismiss = { showFolderPicker = false },
            onSelect = { path ->
                val next = scopes.filterNot { it.rootPath == path } + AndroidCenterScope(path, "books")
                scopes = next
                saveScopes(prefs, scopeKey, next)
                browseRootTemp = false
                showFolderPicker = false
            }
        )
    }
}
