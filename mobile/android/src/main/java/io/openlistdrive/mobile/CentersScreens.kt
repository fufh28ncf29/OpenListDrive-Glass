package io.openlistdrive.mobile

import android.content.Context
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.util.LruCache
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
import io.openlistdrive.shared.BookCatalogRules
import io.openlistdrive.shared.MediaTitleParser
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import org.json.JSONArray
import org.json.JSONObject
import java.net.URLEncoder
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

// MARK: - 1. Android Cinema Center (Poster Wall: 2:3 Portrait for Movie/TV/Anime + 16:9 Landscape for Self-Shot + Unified Auto-Rename Before Scrape)

@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun AndroidCinemaScreen(drive: Drive) {
    val ctx = LocalContext.current
    val scope = rememberCoroutineScope()
    val prefs = remember { ctx.getSharedPreferences("android_cinema_v2", Context.MODE_PRIVATE) }
    val scopeKey = "scopes_${drive.siteId}"

    var scopes by remember(drive.siteId) { mutableStateOf(loadScopes(prefs, scopeKey)) }
    var browseRootTemp by remember(drive.siteId) { mutableStateOf(false) }
    var entries by remember { mutableStateOf<List<Entry>>(emptyList()) }
    var sidecarPosters by remember { mutableStateOf<Map<String, Entry>>(emptyMap()) }
    var loading by remember { mutableStateOf(false) }
    var filter by remember { mutableStateOf("all") }
    var tmdbKey by remember { mutableStateOf(prefs.getString("tmdbKey", "") ?: "") }
    var statusMsg by remember { mutableStateOf("按目录加载 · 电影/剧集 2:3 竖版海报墙 · 自摄视频 16:9 横版免刮削") }
    var metaVersion by remember { mutableIntStateOf(0) }

    var showFolderPicker by remember { mutableStateOf(false) }
    var pickedPathForKind by remember { mutableStateOf<String?>(null) }
    var showScraperSettings by remember { mutableStateOf(false) }
    var selectedDetailEntry by remember { mutableStateOf<Entry?>(null) }

    // NeoPlayer 1.7.3 Favorites & Continue Watching state
    var favorites by remember(drive.siteId) { mutableStateOf<Set<String>>(emptySet()) }
    var recentProgress by remember(drive.siteId) { mutableStateOf<Map<String, VideoProgressRecord>>(emptyMap()) }
    LaunchedEffect(drive.siteId, metaVersion) {
        recentProgress = NeoProgressStore.listRecent(ctx, drive.siteId)
        withContext(Dispatchers.IO) {
            val favs = AndroidGlassEngineClient.listFavorites(drive.siteId, "video")
            withContext(Dispatchers.Main) { favorites = favs }
        }
    }

    // Unified engine-go Auto-Rename preview dialog state
    var renamePreviewItems by remember { mutableStateOf<List<RenamePlanItemDto>?>(null) }
    var renameBusy by remember { mutableStateOf(false) }

    fun resolveKind(entry: Entry): String {
        val m = loadMeta(prefs, entry.path)
        if (m != null && m.kind.isNotBlank()) return m.kind
        val best = scopes.filter { entry.path == it.rootPath || entry.path.startsWith(it.rootPath.trimEnd('/') + "/") }
            .maxByOrNull { it.rootPath.length }
        return best?.kind ?: "video_personal"
    }

    suspend fun reloadEntries() {
        val roots = if (scopes.isNotEmpty()) scopes.map { it.rootPath } else if (browseRootTemp) listOf("/") else emptyList()
        if (roots.isEmpty()) {
            entries = emptyList()
            sidecarPosters = emptyMap()
            return
        }
        loading = true
        val scanned = scanCinemaWithSidecars(drive, roots)
        entries = scanned.videos
        sidecarPosters = scanned.sidecarPosters
        loading = false
    }

    LaunchedEffect(drive.siteId, scopes, browseRootTemp) {
        reloadEntries()
    }

    suspend fun runScrapeForMovieTvScopes() {
        val onlineScopes = scopes.filter { it.kind in setOf("movie", "tv", "anime") }
        if (onlineScopes.isEmpty()) {
            statusMsg = "当前仅有自摄视频目录（免刮削，直接显示横版缩略图）"
            return
        }
        statusMsg = "正在刮削电影 / 剧集 / 番剧海报与简介…"
        var matched = 0
        var lastErr = ""
        val seriesCache = HashMap<String, AndroidMediaMeta?>()
        val tmdbBase = prefs.getString("tmdbBase", "https://api.themoviedb.org/3").orEmpty().trim().trimEnd('/').ifEmpty { "https://api.themoviedb.org/3" }
        withContext(Dispatchers.IO) {
            for (sc in onlineScopes) {
                val scopedFiles = entries.filter { it.path.startsWith(sc.rootPath.trimEnd('/') + "/") }
                for (e in scopedFiles.take(120)) {
                    val parentFolder = e.path.substringBeforeLast('/', "").substringAfterLast('/')
                    val parsed = MediaTitleParser.parse(e.name, parentFolder)
                    val cacheKey = "${sc.kind}|${parsed.cleanTitle.lowercase()}"
                    if (seriesCache.containsKey(cacheKey)) {
                        seriesCache[cacheKey]?.let { cached ->
                            saveMeta(prefs, e.path, cached)
                            matched++
                        }
                        continue
                    }
                    var found: AndroidMediaMeta? = null
                    if (sc.kind == "anime") {
                        runCatching {
                            val body = JSONObject().put("keyword", parsed.cleanTitle)
                                .put("filter", JSONObject().put("type", JSONArray().put(2)))
                                .toString().toRequestBody("application/json".toMediaType())
                            val req = Request.Builder().url("https://api.bgm.tv/v0/search/subjects?limit=1")
                                .header("User-Agent", "OpenListDrive-Glass/1.0").post(body).build()
                            drive.videoClient.newCall(req).execute().use { resp ->
                                val first = JSONObject(resp.body?.string() ?: "{}").optJSONArray("data")?.optJSONObject(0)
                                val cn = first?.optString("name_cn").orEmpty().ifBlank { first?.optString("name").orEmpty() }
                                val poster = first?.optJSONObject("images")?.optString("large").orEmpty()
                                val score = first?.optJSONObject("rating")?.optDouble("score", 0.0) ?: 0.0
                                val summary = first?.optString("summary").orEmpty()
                                val yr = first?.optString("date").orEmpty().take(4)
                                if (cn.isNotBlank()) found = AndroidMediaMeta(cn, summary, poster, score, yr, "anime")
                            }
                        }.onFailure { lastErr = "Bangumi 失败：${it.message}" }
                    }
                    if (found == null && tmdbKey.isNotBlank()) {
                        runCatching {
                            val cleanKey = tmdbKey.trim().removePrefix("Bearer ").removePrefix("bearer ").trim()
                            val isBearer = cleanKey.length > 45 || cleanKey.contains('.')
                            val q = URLEncoder.encode(parsed.cleanTitle, "UTF-8")
                            val media = if (sc.kind == "movie") "movie" else "tv"
                            val urlStr = if (isBearer) "$tmdbBase/search/$media?language=zh-CN&query=$q"
                            else "$tmdbBase/search/$media?api_key=${URLEncoder.encode(cleanKey, "UTF-8")}&language=zh-CN&query=$q"
                            val reqB = Request.Builder().url(urlStr).header("Accept", "application/json")
                            if (isBearer) reqB.header("Authorization", "Bearer $cleanKey")
                            drive.videoClient.newCall(reqB.build()).execute().use { resp ->
                                if (!resp.isSuccessful) {
                                    lastErr = if (resp.code == 401) "TMDB 密钥无效 (HTTP 401)" else "TMDB 返回 HTTP ${resp.code}"
                                    Diagnostics.warn("CinemaScrape", "$lastErr for '${parsed.cleanTitle}'")
                                } else {
                                    val first = JSONObject(resp.body?.string() ?: "{}").optJSONArray("results")?.optJSONObject(0)
                                    val t = first?.optString(if (media == "movie") "title" else "name").orEmpty()
                                    val pp = first?.optString("poster_path").orEmpty()
                                    val poster = if (pp.isNotBlank()) "https://image.tmdb.org/t/p/w500$pp" else ""
                                    val ov = first?.optString("overview").orEmpty()
                                    val rating = first?.optDouble("vote_average", 0.0) ?: 0.0
                                    val yr = first?.optString(if (media == "movie") "release_date" else "first_air_date").orEmpty().take(4)
                                    if (t.isNotBlank()) found = AndroidMediaMeta(t, ov, poster, rating, yr, sc.kind)
                                }
                            }
                        }.onFailure {
                            lastErr = "连接 TMDB 失败：${it.message}"
                            Diagnostics.warn("CinemaScrape", "$lastErr for '${parsed.cleanTitle}'")
                        }
                    } else if (found == null && sc.kind != "anime" && tmdbKey.isBlank()) {
                        lastErr = "未填写 TMDB API Key / Read Access Token"
                    }
                    seriesCache[cacheKey] = found
                    if (found != null) {
                        saveMeta(prefs, e.path, found)
                        matched++
                    }
                }
            }
        }
        metaVersion++
        statusMsg = if (matched == 0 && lastErr.isNotBlank()) "刮削未命中：$lastErr" else "刮削完成，已更新 $matched 部影视海报与元数据"
    }

    val filtered = remember(entries, filter, metaVersion, scopes, favorites) {
        when (filter) {
            "all" -> entries
            "favorites" -> entries.filter { it.path in favorites }
            else -> entries.filter { resolveKind(it) == filter }
        }
    }
    val continueWatching = remember(entries, recentProgress) {
        entries.mapNotNull { e -> recentProgress[e.path]?.let { r -> if (r.posMs > 5_000L && r.fraction < 0.95f) e to r else null } }
            .sortedByDescending { it.second.updatedAt }
            .take(10)
    }
    val cinemaPortraits = remember(filtered, metaVersion, scopes) {
        filtered.filter { resolveKind(it) in setOf("movie", "tv", "anime") }
    }
    val personalLandscapes = remember(filtered, metaVersion, scopes) {
        filtered.filter { resolveKind(it) !in setOf("movie", "tv", "anime") }
    }
    val heroItem = remember(cinemaPortraits, metaVersion) {
        cinemaPortraits.firstOrNull { !loadMeta(prefs, it.path)?.posterUrl.isNullOrBlank() } ?: cinemaPortraits.firstOrNull()
    }

    Column(Modifier.fillMaxSize().padding(horizontal = 14.dp, vertical = 10.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
        Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
            Column(Modifier.weight(1f)) {
                Text("媒体中心 (${filtered.size})", style = MaterialTheme.typography.titleLarge, fontWeight = FontWeight.Bold)
                Text(statusMsg, style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant, maxLines = 1, overflow = TextOverflow.Ellipsis)
            }
            IconButton(onClick = { showFolderPicker = true }) { Icon(Icons.Default.CreateNewFolder, "添加媒体目录") }
            IconButton(onClick = { showScraperSettings = true }) { Icon(Icons.Default.Tune, "TMDB/刮削设置") }
        }

        // Active Scope Chips + Auto-Rename-Before-Scrape Action
        if (scopes.isNotEmpty()) {
            Row(
                Modifier.fillMaxWidth().horizontalScroll(rememberScrollState()),
                horizontalArrangement = Arrangement.spacedBy(6.dp),
                verticalAlignment = Alignment.CenterVertically
            ) {
                scopes.forEach { sc ->
                    val kindTag = when (sc.kind) { "movie" -> "电影"; "tv" -> "剧集"; "anime" -> "番剧"; else -> "自摄" }
                    InputChip(
                        selected = true,
                        onClick = {},
                        label = { Text("$kindTag · ${sc.rootPath.substringAfterLast('/').ifEmpty { "/" }}") },
                        trailingIcon = {
                            Icon(Icons.Default.Close, "移除", modifier = Modifier.size(16.dp).clickable {
                                scopes = scopes.filterNot { it == sc }
                                saveScopes(prefs, scopeKey, scopes)
                            })
                        }
                    )
                }
                val hasMovieTv = scopes.any { it.kind in setOf("movie", "tv", "anime") }
                if (hasMovieTv) {
                    AssistChip(
                        onClick = {
                            if (renameBusy) return@AssistChip
                            renameBusy = true
                            statusMsg = "正在调用统一 Go 后端分析规范命名…"
                            scope.launch(Dispatchers.IO) {
                                val allItems = mutableListOf<RenamePlanItemDto>()
                                var err: String? = null
                                for (sc in scopes.filter { it.kind in setOf("movie", "tv", "anime") }) {
                                    val r = AndroidGlassEngineClient.previewCinemaRename(
                                        openListUrl = drive.base,
                                        openListToken = drive.token,
                                        dirPath = sc.rootPath,
                                        kind = sc.kind,
                                        resolveOnline = true,
                                        tmdbApiKey = tmdbKey,
                                        tmdbApiBase = prefs.getString("tmdbBase", "https://api.themoviedb.org/3").orEmpty()
                                    )
                                    r.onSuccess { allItems.addAll(it) }.onFailure { err = it.message }
                                }
                                withContext(Dispatchers.Main) {
                                    renameBusy = false
                                    if (err != null && allItems.isEmpty()) {
                                        statusMsg = "命名分析失败：$err"
                                    } else if (allItems.isEmpty()) {
                                        statusMsg = "所有影视文件名已符合规范，直接开始刮削…"
                                        scope.launch { runScrapeForMovieTvScopes() }
                                    } else {
                                        renamePreviewItems = allItems
                                        statusMsg = "发现 ${allItems.size} 个可规范重命名的文件，请确认"
                                    }
                                }
                            }
                        },
                        leadingIcon = { Icon(Icons.Default.DriveFileRenameOutline, null, modifier = Modifier.size(16.dp)) },
                        label = { Text(if (renameBusy) "分析中…" else "先规范重命名再刮削") }
                    )
                    AssistChip(
                        onClick = { scope.launch { runScrapeForMovieTvScopes() } },
                        leadingIcon = { Icon(Icons.Default.AutoFixHigh, null, modifier = Modifier.size(16.dp)) },
                        label = { Text("仅刮削") }
                    )
                }
            }
        }

        Row(Modifier.horizontalScroll(rememberScrollState()), horizontalArrangement = Arrangement.spacedBy(6.dp)) {
            listOf("all" to "全部", "favorites" to "❤️ 收藏 (${favorites.size})", "movie" to "🎬 电影", "tv" to "📺 剧集", "anime" to "🌸 番剧", "video_personal" to "🎥 自摄").forEach { (k, label) ->
                FilterChip(selected = filter == k, onClick = { filter = k }, label = { Text(label) })
            }
        }

        if (loading) LinearProgressIndicator(Modifier.fillMaxWidth())

        if (scopes.isEmpty() && !browseRootTemp) {
            EmptyScopesCard(
                icon = Icons.Default.Movie,
                title = "请添加媒体中心目录",
                subtitle = "已停止默认扫全盘。你可以分别添加「电影 / 剧集 / 番剧」（2:3 竖版海报墙 + 自动规范重命名刮削）与「自摄视频」（16:9 横版缩略图，绝不联网刮削）。",
                onAddFolder = { showFolderPicker = true },
                onBrowseRootTemp = { browseRootTemp = true }
            )
        } else {
            // Two-tier responsive wall: 2:3 Portrait Posters for Movie/TV/Anime + 16:9 Landscape Thumbs for Self-Shot!
            LazyVerticalGrid(
                columns = GridCells.Fixed(6),
                verticalArrangement = Arrangement.spacedBy(10.dp),
                horizontalArrangement = Arrangement.spacedBy(10.dp),
                contentPadding = PaddingValues(bottom = 96.dp),
                modifier = Modifier.weight(1f)
            ) {
                // Hero Spotlight Banner
                if (heroItem != null && filter != "video_personal") {
                    item(span = { GridItemSpan(6) }) {
                        val meta = loadMeta(prefs, heroItem.path)
                        val heroSidecar = sidecarPosters[heroItem.path]
                        var posterBmp by remember(meta?.posterUrl, heroItem.path, heroSidecar?.path) { mutableStateOf<Bitmap?>(null) }
                        LaunchedEffect(meta?.posterUrl, heroItem.path, heroSidecar?.path) {
                            posterBmp = loadCinemaArtwork(drive, heroItem, meta?.posterUrl, heroSidecar)
                        }
                        Card(
                            onClick = { selectedDetailEntry = heroItem },
                            shape = RoundedCornerShape(20.dp),
                            modifier = Modifier.fillMaxWidth().height(196.dp)
                        ) {
                            Box(Modifier.fillMaxSize().background(Color(0xFF141B2D))) {
                                posterBmp?.let {
                                    Image(it.asImageBitmap(), null, contentScale = ContentScale.Crop, modifier = Modifier.fillMaxSize())
                                }
                                Box(Modifier.fillMaxSize().background(Brush.verticalGradient(listOf(Color.Transparent, Color.Black.copy(alpha = 0.86f)))))
                                Column(Modifier.align(Alignment.BottomStart).padding(16.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
                                    val heroBadges = remember(heroItem.name) { extractNeoMediaBadges(heroItem.name) }
                                    if (heroBadges.isNotEmpty()) {
                                        Row(horizontalArrangement = Arrangement.spacedBy(5.dp)) {
                                            heroBadges.take(4).forEach { pill ->
                                                Surface(color = Color.White.copy(alpha = 0.22f), shape = RoundedCornerShape(6.dp)) {
                                                    Text(pill, color = Color.White, style = MaterialTheme.typography.labelSmall, fontWeight = FontWeight.SemiBold, modifier = Modifier.padding(horizontal = 6.dp, vertical = 2.dp))
                                                }
                                            }
                                        }
                                    }
                                    Text(
                                        meta?.title?.ifBlank { MediaTitleParser.parse(heroItem.name).cleanTitle } ?: MediaTitleParser.parse(heroItem.name).cleanTitle,
                                        color = Color.White, style = MaterialTheme.typography.titleLarge, fontWeight = FontWeight.Bold, maxLines = 1, overflow = TextOverflow.Ellipsis
                                    )
                                    if (!meta?.overview.isNullOrBlank()) {
                                        Text(meta!!.overview, color = Color.White.copy(alpha = 0.82f), style = MaterialTheme.typography.bodySmall, maxLines = 2, overflow = TextOverflow.Ellipsis)
                                    }
                                    Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                                        Button(onClick = { PlaybackActivity.video(ctx, drive, heroItem) }, contentPadding = PaddingValues(horizontal = 14.dp, vertical = 4.dp)) {
                                            Icon(Icons.Default.PlayArrow, null, modifier = Modifier.size(16.dp))
                                            Spacer(Modifier.width(4.dp))
                                            Text("立即播放")
                                        }
                                        FilledTonalButton(onClick = { selectedDetailEntry = heroItem }, contentPadding = PaddingValues(horizontal = 12.dp, vertical = 4.dp)) {
                                            Text("详情 / 字幕 / 弹幕")
                                        }
                                    }
                                }
                            }
                        }
                    }
                }

                // NeoPlayer Continue Watching 16:9 Lane with Progress Bars
                if (continueWatching.isNotEmpty() && filter == "all") {
                    item(span = { GridItemSpan(6) }) {
                        Column(verticalArrangement = Arrangement.spacedBy(6.dp)) {
                            Text("▶ 继续观看（${continueWatching.size}）", style = MaterialTheme.typography.titleSmall, fontWeight = FontWeight.Bold, modifier = Modifier.padding(top = 4.dp))
                            Row(
                                Modifier.fillMaxWidth().horizontalScroll(rememberScrollState()),
                                horizontalArrangement = Arrangement.spacedBy(10.dp)
                            ) {
                                continueWatching.forEach { (item, prog) ->
                                    val meta = loadMeta(prefs, item.path)
                                    val sidecar = sidecarPosters[item.path]
                                    var thumbBmp by remember(item.path, meta?.posterUrl, sidecar?.path) { mutableStateOf<Bitmap?>(null) }
                                    LaunchedEffect(item.path, meta?.posterUrl, sidecar?.path) {
                                        thumbBmp = loadCinemaArtwork(drive, item, meta?.posterUrl, sidecar)
                                    }
                                    ElevatedCard(
                                        onClick = { PlaybackActivity.video(ctx, drive, item) },
                                        shape = RoundedCornerShape(14.dp),
                                        modifier = Modifier.width(188.dp)
                                    ) {
                                        Column {
                                            Box(Modifier.fillMaxWidth().aspectRatio(16f / 9f).background(Color(0xFF1A2236))) {
                                                thumbBmp?.let { Image(it.asImageBitmap(), null, contentScale = ContentScale.Crop, modifier = Modifier.fillMaxSize()) }
                                                Surface(color = Color.Black.copy(alpha = 0.65f), shape = RoundedCornerShape(6.dp), modifier = Modifier.align(Alignment.TopEnd).padding(6.dp)) {
                                                    Text("${(prog.fraction * 100).toInt()}%", color = Color.White, style = MaterialTheme.typography.labelSmall, modifier = Modifier.padding(horizontal = 5.dp, vertical = 1.dp))
                                                }
                                                LinearProgressIndicator(
                                                    progress = { prog.fraction },
                                                    modifier = Modifier.align(Alignment.BottomCenter).fillMaxWidth().height(3.dp),
                                                    color = Color(0xFF0A84FF),
                                                    trackColor = Color.White.copy(alpha = 0.25f)
                                                )
                                            }
                                            Text(
                                                meta?.title?.ifBlank { MediaTitleParser.parse(item.name).cleanTitle } ?: MediaTitleParser.parse(item.name).cleanTitle,
                                                style = MaterialTheme.typography.labelMedium,
                                                fontWeight = FontWeight.SemiBold,
                                                maxLines = 1, overflow = TextOverflow.Ellipsis,
                                                modifier = Modifier.padding(horizontal = 8.dp, vertical = 6.dp)
                                            )
                                        }
                                    }
                                }
                            }
                        }
                    }
                }

                // Section 1: Movies / TV / Anime -> 2:3 Portrait Poster Wall (3 columns on phone -> span 2 of 6)
                if (cinemaPortraits.isNotEmpty()) {
                    item(span = { GridItemSpan(6) }) {
                        Text("🎬 影视海报墙（2:3 竖版 · ${cinemaPortraits.size}）", style = MaterialTheme.typography.titleSmall, fontWeight = FontWeight.Bold, modifier = Modifier.padding(top = 4.dp))
                    }
                    items(cinemaPortraits, key = { "p_${it.path}" }, span = { GridItemSpan(2) }) { item ->
                        val parsed = remember(item.name) { MediaTitleParser.parse(item.name) }
                        val meta = loadMeta(prefs, item.path)
                        val sidecar = sidecarPosters[item.path]
                        var posterBmp by remember(meta?.posterUrl, item.path, sidecar?.path) { mutableStateOf<Bitmap?>(null) }
                        LaunchedEffect(meta?.posterUrl, item.path, sidecar?.path) {
                            posterBmp = loadCinemaArtwork(drive, item, meta?.posterUrl, sidecar)
                        }
                        ElevatedCard(onClick = { selectedDetailEntry = item }, shape = RoundedCornerShape(14.dp)) {
                            Column {
                                Box(
                                    Modifier.fillMaxWidth().aspectRatio(2f / 3f)
                                        .background(Brush.linearGradient(listOf(Color(0xFF1A2236), Color(0xFF283454)))),
                                    contentAlignment = Alignment.Center
                                ) {
                                    if (posterBmp != null) {
                                        Image(posterBmp!!.asImageBitmap(), null, contentScale = ContentScale.Crop, modifier = Modifier.fillMaxSize())
                                    } else {
                                        Icon(Icons.Default.Movie, null, tint = Color.White.copy(alpha = 0.55f), modifier = Modifier.size(34.dp))
                                    }
                                    val badges = remember(item.name) { extractNeoMediaBadges(item.name) }
                                    val badge = if ((meta?.rating ?: 0.0) > 0.0) "★ ${String.format("%.1f", meta!!.rating)}"
                                        else badges.firstOrNull() ?: ""
                                    if (badge.isNotBlank()) {
                                        Surface(color = Color.Black.copy(alpha = 0.65f), shape = RoundedCornerShape(8.dp), modifier = Modifier.align(Alignment.TopEnd).padding(6.dp)) {
                                            Text(badge, color = Color.White, style = MaterialTheme.typography.labelSmall, modifier = Modifier.padding(horizontal = 6.dp, vertical = 2.dp))
                                        }
                                    }
                                    if (badges.isNotEmpty() && (meta?.rating ?: 0.0) > 0.0) {
                                        Surface(color = Color(0xCC0A84FF), shape = RoundedCornerShape(6.dp), modifier = Modifier.align(Alignment.BottomStart).padding(6.dp)) {
                                            Text(badges.first(), color = Color.White, style = MaterialTheme.typography.labelSmall, modifier = Modifier.padding(horizontal = 5.dp, vertical = 1.dp))
                                        }
                                    }
                                    if (item.path in favorites) {
                                        Icon(Icons.Default.Favorite, null, tint = Color(0xFFFF375F), modifier = Modifier.align(Alignment.TopStart).padding(6.dp).size(16.dp))
                                    }
                                }
                                Column(Modifier.padding(8.dp)) {
                                    Text(meta?.title?.ifBlank { parsed.cleanTitle } ?: parsed.cleanTitle, style = MaterialTheme.typography.labelLarge, fontWeight = FontWeight.SemiBold, maxLines = 1, overflow = TextOverflow.Ellipsis)
                                    Text(meta?.year?.ifBlank { formatBytes(item.size) } ?: formatBytes(item.size), style = MaterialTheme.typography.labelSmall, color = MaterialTheme.colorScheme.onSurfaceVariant, maxLines = 1)
                                }
                            }
                        }
                    }
                }

                // Section 2: Personal / Self-Shot Videos -> 16:9 Landscape Thumbnail Cards (2 columns on phone -> span 3 of 6)
                if (personalLandscapes.isNotEmpty()) {
                    item(span = { GridItemSpan(6) }) {
                        Text("🎥 自摄与个人视频（16:9 横版 · ${personalLandscapes.size}）", style = MaterialTheme.typography.titleSmall, fontWeight = FontWeight.Bold, modifier = Modifier.padding(top = 6.dp))
                    }
                    items(personalLandscapes, key = { "l_${it.path}" }, span = { GridItemSpan(3) }) { item ->
                        val sidecar = sidecarPosters[item.path]
                        var thumbBmp by remember(item.path, sidecar?.path) { mutableStateOf<Bitmap?>(null) }
                        LaunchedEffect(item.path, sidecar?.path) {
                            thumbBmp = loadCinemaArtwork(drive, item, null, sidecar)
                        }
                        ElevatedCard(onClick = { PlaybackActivity.video(ctx, drive, item) }, shape = RoundedCornerShape(14.dp)) {
                            Column {
                                Box(
                                    Modifier.fillMaxWidth().aspectRatio(16f / 9f)
                                        .background(Brush.linearGradient(listOf(Color(0xFF1E2634), Color(0xFF2B384C)))),
                                    contentAlignment = Alignment.Center
                                ) {
                                    if (thumbBmp != null) {
                                        Image(thumbBmp!!.asImageBitmap(), null, contentScale = ContentScale.Crop, modifier = Modifier.fillMaxSize())
                                    } else {
                                        Icon(Icons.Default.Videocam, null, tint = Color.White.copy(alpha = 0.6f), modifier = Modifier.size(34.dp))
                                    }
                                    Surface(color = Color.Black.copy(alpha = 0.58f), shape = RoundedCornerShape(8.dp), modifier = Modifier.align(Alignment.BottomEnd).padding(6.dp)) {
                                        Text(formatBytes(item.size), color = Color.White, style = MaterialTheme.typography.labelSmall, modifier = Modifier.padding(horizontal = 6.dp, vertical = 2.dp))
                                    }
                                }
                                Column(Modifier.padding(8.dp)) {
                                    Text(item.name.substringBeforeLast('.'), style = MaterialTheme.typography.labelLarge, fontWeight = FontWeight.Medium, maxLines = 1, overflow = TextOverflow.Ellipsis)
                                    Text(item.day, style = MaterialTheme.typography.labelSmall, color = MaterialTheme.colorScheme.onSurfaceVariant, maxLines = 1)
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    // Step 1: Pick Cloud Folder
    if (showFolderPicker) {
        FolderPickerDialog(
            drive = drive,
            title = "选择要加入媒体中心的目录",
            onDismiss = { showFolderPicker = false },
            onSelect = { path ->
                showFolderPicker = false
                pickedPathForKind = path
            }
        )
    }

    // Step 2: Choose Scope Kind (Movie / TV / Anime / Self-Shot)
    pickedPathForKind?.let { chosenPath ->
        var chosenKind by remember { mutableStateOf("movie") }
        AlertDialog(
            onDismissRequest = { pickedPathForKind = null },
            title = { Text("设置目录媒体类型") },
            text = {
                Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                    Text("目录：$chosenPath", style = MaterialTheme.typography.labelMedium, color = MaterialTheme.colorScheme.primary)
                    listOf(
                        "movie" to "🎬 电影（2:3 竖版海报 + 规范重命名 + TMDB）",
                        "tv" to "📺 电视剧（2:3 竖版海报 + 规范重命名 + TMDB）",
                        "anime" to "🌸 番剧动漫（2:3 竖版海报 + Bangumi 免 Key）",
                        "video_personal" to "🎥 自摄/个人视频（16:9 横版缩略图，绝不联网）"
                    ).forEach { (k, lbl) ->
                        Row(Modifier.fillMaxWidth().clickable { chosenKind = k }.padding(vertical = 4.dp), verticalAlignment = Alignment.CenterVertically) {
                            RadioButton(selected = chosenKind == k, onClick = { chosenKind = k })
                            Spacer(Modifier.width(6.dp))
                            Text(lbl, style = MaterialTheme.typography.bodySmall)
                        }
                    }
                }
            },
            confirmButton = {
                Button(onClick = {
                    val next = (scopes.filterNot { it.rootPath == chosenPath } + AndroidCenterScope(chosenPath, chosenKind))
                    scopes = next
                    saveScopes(prefs, scopeKey, next)
                    browseRootTemp = false
                    pickedPathForKind = null
                }) { Text("添加目录") }
            },
            dismissButton = { TextButton(onClick = { pickedPathForKind = null }) { Text("取消") } }
        )
    }

    // Rename-Before-Scrape Preview & Confirm Dialog (Powered by engine-go openlist_scraper renamer!)
    renamePreviewItems?.let { plan ->
        AlertDialog(
            onDismissRequest = { if (!renameBusy) renamePreviewItems = null },
            title = { Text("规范重命名预览（共 ${plan.size} 项）") },
            text = {
                LazyColumn(Modifier.heightIn(max = 320.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
                    items(plan.take(60)) { item ->
                        Column {
                            Text(
                                (if (item.isSidecar) "[附属] " else "[视频] ") + item.srcName,
                                style = MaterialTheme.typography.labelSmall,
                                color = MaterialTheme.colorScheme.onSurfaceVariant,
                                maxLines = 1, overflow = TextOverflow.Ellipsis
                            )
                            Text(
                                "→ ${item.newName}",
                                style = MaterialTheme.typography.bodySmall,
                                fontWeight = FontWeight.SemiBold,
                                color = MaterialTheme.colorScheme.primary,
                                maxLines = 1, overflow = TextOverflow.Ellipsis
                            )
                            HorizontalDivider(Modifier.padding(top = 4.dp))
                        }
                    }
                }
            },
            confirmButton = {
                Button(enabled = !renameBusy, onClick = {
                    renameBusy = true
                    scope.launch(Dispatchers.IO) {
                        val res = AndroidGlassEngineClient.applyCinemaRename(
                            siteId = drive.siteId,
                            openListUrl = drive.base,
                            openListToken = drive.token,
                            items = plan,
                            scrapeAfter = true,
                            writebackNfo = true,
                            tmdbApiKey = tmdbKey,
                            tmdbApiBase = prefs.getString("tmdbBase", "https://api.themoviedb.org/3").orEmpty()
                        )
                        drive.invalidateListings(clear = true)
                        withContext(Dispatchers.Main) {
                            renameBusy = false
                            renamePreviewItems = null
                            res.onSuccess { r ->
                                statusMsg = "规范重命名 ${r.renamed} 项，刮削 ${r.scraped} 项（失败 ${r.failed}）"
                                scope.launch {
                                    reloadEntries()
                                    runScrapeForMovieTvScopes()
                                }
                            }.onFailure {
                                statusMsg = "重命名失败：${it.message}"
                            }
                        }
                    }
                }) { Text(if (renameBusy) "执行中…" else "确认重命名并刮削") }
            },
            dismissButton = { TextButton(enabled = !renameBusy, onClick = { renamePreviewItems = null }) { Text("取消") } }
        )
    }

    // TMDB API Key & Reverse Proxy Settings Dialog
    if (showScraperSettings) {
        var keyInput by remember { mutableStateOf(tmdbKey) }
        var baseInput by remember { mutableStateOf(prefs.getString("tmdbBase", "https://api.themoviedb.org/3") ?: "https://api.themoviedb.org/3") }
        AlertDialog(
            onDismissRequest = { showScraperSettings = false },
            title = { Text("刮削数据源设置") },
            text = {
                Column(verticalArrangement = Arrangement.spacedBy(10.dp)) {
                    OutlinedTextField(
                        keyInput, { keyInput = it },
                        label = { Text("TMDB API Key (v3) 或 Read Access Token (v4)") },
                        singleLine = true
                    )
                    OutlinedTextField(
                        baseInput, { baseInput = it },
                        label = { Text("TMDB API 地址（国内超时可填反代）") },
                        singleLine = true
                    )
                }
            },
            confirmButton = {
                Button(onClick = {
                    tmdbKey = keyInput.trim()
                    val cleanBase = baseInput.trim().ifEmpty { "https://api.themoviedb.org/3" }
                    prefs.edit().putString("tmdbKey", tmdbKey).putString("tmdbBase", cleanBase).apply()
                    showScraperSettings = false
                }) { Text("保存") }
            },
            dismissButton = { TextButton(onClick = { showScraperSettings = false }) { Text("取消") } }
        )
    }

    // NeoPlayer Enhanced Item Detail Sheet (MediaInfo Pills, Favorite, Wyzie Subtitles, DandanPlay Danmaku, Skip Intro/Outro & Episodes)
    selectedDetailEntry?.let { entry ->
        val meta = loadMeta(prefs, entry.path)
        val parsed = remember(entry.name) { MediaTitleParser.parse(entry.name) }
        val badges = remember(entry.name) { extractNeoMediaBadges(entry.name) }
        val parent = entry.path.substringBeforeLast('/', "/")
        val siblings = entries.filter { it.path.substringBeforeLast('/', "/") == parent }
            .sortedBy { it.name.lowercase() }
        val isFav = entry.path in favorites

        var detailStatus by remember(entry.path) { mutableStateOf<String?>(null) }
        var subResults by remember(entry.path) { mutableStateOf<List<WyzieSubtitleDto>>(emptyList()) }
        var danmuResults by remember(entry.path) { mutableStateOf<List<DanmakuEpisodeDto>>(emptyList()) }
        var showSkipEditor by remember(entry.path) { mutableStateOf(false) }
        var introInput by remember(entry.path) { mutableStateOf("0") }
        var outroInput by remember(entry.path) { mutableStateOf("0") }

        LaunchedEffect(entry.path) {
            withContext(Dispatchers.IO) {
                val cfg = AndroidGlassEngineClient.getSkipConfig(parent)
                withContext(Dispatchers.Main) {
                    introInput = (cfg?.introSec ?: 0).toString()
                    outroInput = (cfg?.outroSec ?: 0).toString()
                }
            }
        }

        ModalBottomSheet(onDismissRequest = { selectedDetailEntry = null }) {
            Column(Modifier.fillMaxWidth().padding(horizontal = 20.dp, vertical = 8.dp), verticalArrangement = Arrangement.spacedBy(10.dp)) {
                Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                    Text(
                        meta?.title?.ifBlank { parsed.cleanTitle } ?: parsed.cleanTitle,
                        style = MaterialTheme.typography.titleLarge, fontWeight = FontWeight.Bold,
                        modifier = Modifier.weight(1f), maxLines = 2, overflow = TextOverflow.Ellipsis
                    )
                    IconButton(onClick = {
                        val nextFav = !isFav
                        favorites = if (nextFav) favorites + entry.path else favorites - entry.path
                        scope.launch(Dispatchers.IO) { AndroidGlassEngineClient.setFavorite(drive.siteId, entry.path, "video", nextFav) }
                    }) {
                        Icon(
                            if (isFav) Icons.Default.Favorite else Icons.Default.FavoriteBorder,
                            "收藏", tint = if (isFav) Color(0xFFFF375F) else MaterialTheme.colorScheme.onSurfaceVariant
                        )
                    }
                }
                if (badges.isNotEmpty()) {
                    Row(Modifier.horizontalScroll(rememberScrollState()), horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                        badges.forEach { pill ->
                            AssistChip(onClick = {}, label = { Text(pill, style = MaterialTheme.typography.labelSmall) })
                        }
                    }
                }
                Text("${meta?.year.orEmpty()} · ${formatBytes(entry.size)} · ${entry.path}", style = MaterialTheme.typography.labelSmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
                if (!meta?.overview.isNullOrBlank()) {
                    Text(meta!!.overview, style = MaterialTheme.typography.bodySmall, maxLines = 4, overflow = TextOverflow.Ellipsis)
                }
                Button(onClick = {
                    selectedDetailEntry = null
                    PlaybackActivity.video(ctx, drive, entry)
                }, modifier = Modifier.fillMaxWidth()) {
                    Icon(Icons.Default.PlayArrow, null)
                    Spacer(Modifier.width(6.dp))
                    Text("立即播放")
                }

                // NeoPlayer Action Strip: Wyzie Online Subtitles | DandanPlay Danmaku | Skip Intro/Outro
                Row(Modifier.fillMaxWidth().horizontalScroll(rememberScrollState()), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    FilledTonalButton(onClick = {
                        detailStatus = "正在从 Wyzie 检索中文字幕…"
                        danmuResults = emptyList()
                        scope.launch(Dispatchers.IO) {
                            val r = AndroidGlassEngineClient.searchWyzieSubtitles(
                                meta?.title?.ifBlank { parsed.cleanTitle } ?: parsed.cleanTitle,
                                parsed.season ?: 0, parsed.episode ?: 0, "zh"
                            )
                            withContext(Dispatchers.Main) {
                                r.onSuccess {
                                    subResults = it
                                    detailStatus = if (it.isEmpty()) "未找到在线中文字幕" else "找到 ${it.size} 条字幕，点击直接写入云盘同目录"
                                }.onFailure { detailStatus = "字幕检索失败：${it.message}" }
                            }
                        }
                    }) { Text("🔍 在线搜字幕") }

                    FilledTonalButton(onClick = {
                        detailStatus = "正在从弹弹play检索番剧弹幕…"
                        subResults = emptyList()
                        scope.launch(Dispatchers.IO) {
                            val r = AndroidGlassEngineClient.searchDanmakuEpisodes(
                                meta?.title?.ifBlank { parsed.cleanTitle } ?: parsed.cleanTitle,
                                parsed.episode?.toString().orEmpty()
                            )
                            withContext(Dispatchers.Main) {
                                r.onSuccess {
                                    danmuResults = it
                                    detailStatus = if (it.isEmpty()) "未找到弹弹play匹配" else "找到 ${it.size} 集弹幕，点击绑定后播放即加载"
                                }.onFailure { detailStatus = "弹幕检索失败：${it.message}" }
                            }
                        }
                    }) { Text("💬 弹幕匹配") }

                    FilledTonalButton(onClick = { showSkipEditor = !showSkipEditor }) {
                        Text("⏭ 片头片尾 (${introInput}s/${outroInput}s)")
                    }
                }

                detailStatus?.let { Text(it, style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.primary) }

                if (showSkipEditor) {
                    Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(8.dp), verticalAlignment = Alignment.CenterVertically) {
                        OutlinedTextField(introInput, { introInput = it.filter(Char::isDigit) }, label = { Text("片头(秒)") }, singleLine = true, modifier = Modifier.weight(1f))
                        OutlinedTextField(outroInput, { outroInput = it.filter(Char::isDigit) }, label = { Text("片尾(秒)") }, singleLine = true, modifier = Modifier.weight(1f))
                        Button(onClick = {
                            val iSec = introInput.toIntOrNull() ?: 0
                            val oSec = outroInput.toIntOrNull() ?: 0
                            scope.launch(Dispatchers.IO) {
                                val ok = AndroidGlassEngineClient.saveSkipConfig(parent, iSec, oSec)
                                withContext(Dispatchers.Main) {
                                    showSkipEditor = false
                                    detailStatus = if (ok) "已保存目录片头 ${iSec}s / 片尾 ${oSec}s 自动跳过" else "保存失败（引擎未就绪）"
                                }
                            }
                        }) { Text("保存") }
                    }
                }

                if (subResults.isNotEmpty()) {
                    LazyColumn(Modifier.heightIn(max = 140.dp)) {
                        items(subResults.take(10)) { sub ->
                            Row(
                                Modifier.fillMaxWidth().clickable {
                                    detailStatus = "正在下载并写回云盘…"
                                    scope.launch(Dispatchers.IO) {
                                        val res = AndroidGlassEngineClient.downloadSubtitleToCloud(sub.url, entry.path, sub.language, sub.format, drive.base, drive.token)
                                        withContext(Dispatchers.Main) {
                                            detailStatus = res.fold({ "已保存到云盘：$it" }, { "保存失败：${it.message}" })
                                        }
                                    }
                                }.padding(vertical = 6.dp),
                                verticalAlignment = Alignment.CenterVertically
                            ) {
                                Icon(Icons.Default.CloudDownload, null, modifier = Modifier.size(16.dp))
                                Spacer(Modifier.width(8.dp))
                                Text("[${sub.format.uppercase()}] ${sub.display}", maxLines = 1, overflow = TextOverflow.Ellipsis, style = MaterialTheme.typography.bodySmall)
                            }
                        }
                    }
                }

                if (danmuResults.isNotEmpty()) {
                    LazyColumn(Modifier.heightIn(max = 140.dp)) {
                        items(danmuResults.take(12)) { ep ->
                            Row(
                                Modifier.fillMaxWidth().clickable {
                                    NeoProgressStore.saveMatchedDanmakuEpisode(ctx, entry.path, ep.episodeId)
                                    detailStatus = "已绑定弹幕：${ep.animeTitle} · ${ep.episodeTitle}（播放时点「弹幕」即可开启）"
                                    danmuResults = emptyList()
                                }.padding(vertical = 6.dp),
                                verticalAlignment = Alignment.CenterVertically
                            ) {
                                Icon(Icons.Default.Subtitles, null, modifier = Modifier.size(16.dp))
                                Spacer(Modifier.width(8.dp))
                                Text("${ep.animeTitle} · ${ep.episodeTitle}", maxLines = 1, overflow = TextOverflow.Ellipsis, style = MaterialTheme.typography.bodySmall)
                            }
                        }
                    }
                }

                if (siblings.size > 1) {
                    Text("同目录选集（共 ${siblings.size} 集）", style = MaterialTheme.typography.titleSmall, fontWeight = FontWeight.SemiBold)
                    LazyColumn(Modifier.heightIn(max = 180.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) {
                        items(siblings, key = { it.path }) { ep ->
                            Row(
                                Modifier.fillMaxWidth().clip(RoundedCornerShape(10.dp))
                                    .background(if (ep.path == entry.path) MaterialTheme.colorScheme.primaryContainer else Color.Transparent)
                                    .clickable {
                                        selectedDetailEntry = null
                                        PlaybackActivity.video(ctx, drive, ep)
                                    }.padding(horizontal = 10.dp, vertical = 8.dp),
                                verticalAlignment = Alignment.CenterVertically
                            ) {
                                Icon(Icons.Default.PlayCircleOutline, null, modifier = Modifier.size(18.dp))
                                Spacer(Modifier.width(8.dp))
                                Text(ep.name, maxLines = 1, overflow = TextOverflow.Ellipsis, style = MaterialTheme.typography.bodySmall)
                            }
                        }
                    }
                }
                Spacer(Modifier.height(16.dp))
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
