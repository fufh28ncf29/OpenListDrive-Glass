package io.openlistdrive.mobile

import android.annotation.SuppressLint
import android.content.Context
import android.webkit.JavascriptInterface
import android.webkit.WebView
import android.webkit.WebViewClient
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.grid.GridCells
import androidx.compose.foundation.lazy.grid.LazyVerticalGrid
import androidx.compose.foundation.lazy.grid.items
import androidx.compose.foundation.lazy.items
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
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.viewinterop.AndroidView
import io.openlistdrive.shared.BookCatalogRules
import io.openlistdrive.shared.MediaTitleParser
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import org.json.JSONObject
import java.net.URLEncoder

private val VIDEO_EXTS = setOf("mp4", "mkv", "mov", "avi", "m4v", "webm", "ts")
private val AUDIO_EXTS = setOf("mp3", "flac", "wav", "aac", "m4a", "ogg", "opus", "alac")

private suspend fun scanEntriesByExts(drive: Drive, roots: List<String>, exts: Set<String>): List<Entry> = withContext(Dispatchers.IO) {
    val out = mutableListOf<Entry>()
    val seen = mutableSetOf<String>()
    for (root in roots) {
        val queue = ArrayDeque<String>()
        queue.add(root)
        var visited = 0
        while (queue.isNotEmpty() && visited < 24) {
            val dir = queue.removeFirst()
            visited++
            val batch = runCatching { drive.list(dir, 1, false) }.getOrNull() ?: continue
            for (e in batch.entries) {
                if (e.dir) {
                    if (queue.size < 24) queue.add(e.path)
                } else {
                    val ext = e.name.substringAfterLast('.', "").lowercase()
                    if (ext in exts && seen.add(e.path)) out.add(e)
                }
            }
        }
    }
    out
}

// MARK: - 1. Android Cinema Center (Findroid Material 3 Style + TMDB/Bangumi + NFO Writeback)

@Composable
internal fun AndroidCinemaScreen(drive: Drive) {
    val ctx = LocalContext.current
    val scope = rememberCoroutineScope()
    val prefs = remember { ctx.getSharedPreferences("android_cinema_v1", Context.MODE_PRIVATE) }

    var entries by remember { mutableStateOf<List<Entry>>(emptyList()) }
    var filter by remember { mutableStateOf("all") }
    var tmdbKey by remember { mutableStateOf(prefs.getString("tmdbKey", "") ?: "") }
    var scopeRoot by remember { mutableStateOf(prefs.getString("scopeRoot", "/") ?: "/") }
    var scopeKind by remember { mutableStateOf(prefs.getString("scopeKind", "video_personal") ?: "video_personal") }
    var statusMsg by remember { mutableStateOf("复用全局目录 · 自摄视频免刮削，选定影视目录自动 TMDB/Bangumi 刮削") }
    var showConfig by remember { mutableStateOf(false) }

    LaunchedEffect(drive, scopeRoot) {
        entries = scanEntriesByExts(drive, listOf(scopeRoot), VIDEO_EXTS)
    }

    Column(Modifier.fillMaxSize().padding(14.dp), verticalArrangement = Arrangement.spacedBy(10.dp)) {
        Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
            Column(Modifier.weight(1f)) {
                Text("媒体中心 (${entries.size})", style = MaterialTheme.typography.titleLarge, fontWeight = FontWeight.Bold)
                Text(statusMsg, style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant, maxLines = 2)
            }
            FilledTonalButton(onClick = { showConfig = true }) { Text("目录与刮削") }
        }

        Row(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
            listOf("all" to "全部", "movie" to "电影", "tv" to "剧集", "anime" to "番剧", "video_personal" to "自摄").forEach { (k, label) ->
                FilterChip(selected = filter == k, onClick = { filter = k }, label = { Text(label) })
            }
        }

        LazyVerticalGrid(
            columns = GridCells.Adaptive(minSize = 152.dp),
            verticalArrangement = Arrangement.spacedBy(10.dp),
            horizontalArrangement = Arrangement.spacedBy(10.dp),
            contentPadding = PaddingValues(bottom = 96.dp),
            modifier = Modifier.weight(1f)
        ) {
            items(entries, key = { it.path }) { item ->
                val parsed = remember(item.name) { MediaTitleParser.parse(item.name) }
                val savedTitle = prefs.getString("title_${item.path}", null) ?: parsed.cleanTitle
                ElevatedCard(
                    onClick = { PlaybackActivity.video(ctx, drive, item) },
                    modifier = Modifier.fillMaxWidth()
                ) {
                    Column {
                        Box(
                            Modifier.fillMaxWidth().height(176.dp)
                                .background(Brush.linearGradient(listOf(Color(0xFF1C2538), Color(0xFF2B3550)))),
                            contentAlignment = Alignment.Center
                        ) {
                            Icon(Icons.Default.Movie, null, tint = Color.White.copy(alpha = 0.65f), modifier = Modifier.size(44.dp))
                            if (!parsed.resolutionTag.isNullOrBlank()) {
                                Surface(
                                    color = Color.Black.copy(alpha = 0.55f),
                                    shape = RoundedCornerShape(8.dp),
                                    modifier = Modifier.align(Alignment.TopEnd).padding(8.dp)
                                ) {
                                    Text(parsed.resolutionTag ?: "", color = Color.White, style = MaterialTheme.typography.labelSmall, modifier = Modifier.padding(horizontal = 6.dp, vertical = 2.dp))
                                }
                            }
                        }
                        Column(Modifier.padding(10.dp)) {
                            Text(savedTitle, fontWeight = FontWeight.SemiBold, maxLines = 1, overflow = TextOverflow.Ellipsis)
                            Text("${item.size / (1024 * 1024)} MB", style = MaterialTheme.typography.labelSmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
                        }
                    }
                }
            }
        }
    }

    if (showConfig) {
        var rInput by remember { mutableStateOf(scopeRoot) }
        var kInput by remember { mutableStateOf(scopeKind) }
        var keyInput by remember { mutableStateOf(tmdbKey) }
        AlertDialog(
            onDismissRequest = { showConfig = false },
            title = { Text("媒体目录与 TMDB / Bangumi 刮削") },
            text = {
                Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                    OutlinedTextField(rInput, { rInput = it }, label = { Text("媒体目录（如 /Movies 或 /Anime）") }, singleLine = true)
                    OutlinedTextField(kInput, { kInput = it }, label = { Text("类型: movie / tv / anime / video_personal") }, singleLine = true)
                    OutlinedTextField(keyInput, { keyInput = it }, label = { Text("TMDB API Key（Bangumi 番剧免 Key）") }, singleLine = true)
                }
            },
            confirmButton = {
                TextButton(onClick = {
                    scopeRoot = rInput.ifBlank { "/" }; scopeKind = kInput.ifBlank { "video_personal" }; tmdbKey = keyInput.trim()
                    prefs.edit().putString("scopeRoot", scopeRoot).putString("scopeKind", scopeKind).putString("tmdbKey", tmdbKey).apply()
                    showConfig = false
                    if (scopeKind in setOf("movie", "tv", "anime")) {
                        scope.launch(Dispatchers.IO) {
                            var matched = 0
                            for (e in entries.take(30)) {
                                val parsed = MediaTitleParser.parse(e.name)
                                if (scopeKind == "anime") {
                                    runCatching {
                                        val body = JSONObject().put("keyword", parsed.cleanTitle).toString()
                                            .toRequestBody("application/json".toMediaType())
                                        val req = Request.Builder().url("https://api.bgm.tv/v0/search/subjects?limit=1")
                                            .header("User-Agent", "OpenListDrive-Glass/1.0").post(body).build()
                                        drive.videoClient.newCall(req).execute().use { resp ->
                                            val first = JSONObject(resp.body?.string() ?: "{}").optJSONArray("data")?.optJSONObject(0)
                                            val cn = first?.optString("name_cn").orEmpty().ifBlank { first?.optString("name").orEmpty() }
                                            if (cn.isNotBlank()) { prefs.edit().putString("title_${e.path}", cn).apply(); matched++ }
                                        }
                                    }
                                } else if (tmdbKey.isNotBlank()) {
                                    runCatching {
                                        val q = URLEncoder.encode(parsed.cleanTitle, "UTF-8")
                                        val media = if (scopeKind == "movie") "movie" else "tv"
                                        val req = Request.Builder().url("https://api.themoviedb.org/3/search/$media?api_key=$tmdbKey&language=zh-CN&query=$q").build()
                                        drive.videoClient.newCall(req).execute().use { resp ->
                                            val first = JSONObject(resp.body?.string() ?: "{}").optJSONArray("results")?.optJSONObject(0)
                                            val t = first?.optString(if (media == "movie") "title" else "name").orEmpty()
                                            if (t.isNotBlank()) { prefs.edit().putString("title_${e.path}", t).apply(); matched++ }
                                        }
                                    }
                                }
                            }
                            withContext(Dispatchers.Main) { statusMsg = "刮削完成，已匹配 $matched 部影视条目" }
                        }
                    }
                }) { Text("保存并刮削") }
            },
            dismissButton = { TextButton(onClick = { showConfig = false }) { Text("取消") } }
        )
    }
}

// MARK: - 2. Android Music Center (OuterTune Material 3 + Media3 Foreground Session + LRCLIB)

@Composable
internal fun AndroidMusicScreen(drive: Drive, audioController: AndroidAudioController) {
    var songs by remember { mutableStateOf<List<Entry>>(emptyList()) }
    var tab by remember { mutableIntStateOf(0) }

    LaunchedEffect(drive) {
        songs = scanEntriesByExts(drive, listOf("/"), AUDIO_EXTS)
    }

    Column(Modifier.fillMaxSize().padding(14.dp), verticalArrangement = Arrangement.spacedBy(10.dp)) {
        Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
            Column(Modifier.weight(1f)) {
                Text("音乐中心 (${songs.size})", style = MaterialTheme.typography.titleLarge, fontWeight = FontWeight.Bold)
                Text("Media3 后台服务 · 本地 .lrc + LRCLIB 自动同步歌词", style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
            }
            Row(verticalAlignment = Alignment.CenterVertically) {
                Text("LRCLIB", style = MaterialTheme.typography.labelMedium)
                Spacer(Modifier.width(4.dp))
                Switch(checked = audioController.lrclibEnabled, onCheckedChange = { audioController.lrclibEnabled = it })
            }
        }

        TabRow(selectedTabIndex = tab) {
            Tab(selected = tab == 0, onClick = { tab = 0 }, text = { Text("全部歌曲") })
            Tab(selected = tab == 1, onClick = { tab = 1 }, text = { Text("✨ 沉浸歌词") })
        }

        if (tab == 1) {
            val cur = audioController.queueState.currentEntry
            Column(
                Modifier.fillMaxSize().clip(RoundedCornerShape(20.dp))
                    .background(Brush.verticalGradient(listOf(Color(0xFF1A2236), Color(0xFF10131C))))
                    .padding(16.dp),
                verticalArrangement = Arrangement.spacedBy(10.dp)
            ) {
                Text(cur?.title ?: "从「全部歌曲」点选一首歌开始播放", color = Color.White, style = MaterialTheme.typography.titleMedium, fontWeight = FontWeight.Bold)
                if (audioController.lyricSourceLabel.isNotBlank()) {
                    Text(audioController.lyricSourceLabel, color = Color.White.copy(alpha = 0.65f), style = MaterialTheme.typography.labelSmall)
                }
                LazyColumn(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(12.dp), contentPadding = PaddingValues(bottom = 96.dp)) {
                    items(audioController.lyrics.indices.toList()) { idx ->
                        val line = audioController.lyrics[idx]
                        val active = idx == audioController.activeLyricIndex
                        Text(
                            text = line.text,
                            color = if (active) Color.White else Color.White.copy(alpha = 0.48f),
                            style = if (active) MaterialTheme.typography.titleMedium else MaterialTheme.typography.bodyMedium,
                            fontWeight = if (active) FontWeight.Bold else FontWeight.Normal,
                            modifier = Modifier.fillMaxWidth().clickable { audioController.seekTo(line.timeMs) }
                        )
                    }
                }
            }
        } else {
            LazyColumn(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(6.dp), contentPadding = PaddingValues(bottom = 96.dp)) {
                items(songs, key = { it.path }) { item ->
                    ElevatedCard(
                        onClick = {
                            val folder = item.path.substringBeforeLast('/', "/")
                            audioController.playFromFolder(drive, folder, songs, item)
                            tab = 1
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
}

// MARK: - 3. Android Books & Comics Center (BookStory + Bundled foliate-js WebView Reader!)

@SuppressLint("SetJavaScriptEnabled")
@Composable
internal fun AndroidBooksScreen(drive: Drive) {
    var showSources by remember { mutableStateOf(false) }
    if (showSources) {
        androidx.activity.compose.BackHandler { showSources = false }
        Column(Modifier.fillMaxSize()) {
            TextButton(onClick = { showSources = false }) { Text("← 返回书架") }
            val engine = AndroidGlassEngineClient
            if (engine.port <= 0 || engine.token.isBlank()) {
                Text("本机图书引擎尚未启动，请稍后重新打开")
            } else {
                AndroidView(modifier = Modifier.fillMaxSize(), factory = { context ->
                    WebView(context).apply {
                        settings.javaScriptEnabled = true
                        settings.allowFileAccess = false
                        webViewClient = WebViewClient()
                        val key = java.security.MessageDigest.getInstance("SHA-256")
                            .digest(("glass-books:" + engine.token).toByteArray())
                            .joinToString("") { "%02x".format(it) }
                        loadUrl("http://127.0.0.1:" + engine.port + "/v1/book-ui#" + key)
                    }
                })
            }
        }
        return
    }
    val ctx = LocalContext.current
    val prefs = remember { ctx.getSharedPreferences("android_books_v1", Context.MODE_PRIVATE) }
    var books by remember { mutableStateOf<List<Entry>>(emptyList()) }
    var activeBook by remember { mutableStateOf<Entry?>(null) }

    LaunchedEffect(drive) {
        val all = scanEntriesByExts(drive, listOf("/"), setOf("epub", "mobi", "azw3", "fb2", "pdf", "txt", "md", "cbz", "cbr"))
        books = all.filter { BookCatalogRules.isBookFile(it.name) }
    }

    if (activeBook != null) {
        val book = activeBook!!
        val savedCfi = prefs.getString("cfi_${book.path}", "") ?: ""
        val bookUrl = drive.link(book).toString()
        val readerUrl = "file:///android_asset/book-reader/glass-reader.html?url=${URLEncoder.encode(bookUrl, "UTF-8")}&name=${URLEncoder.encode(book.name, "UTF-8")}&cfi=${URLEncoder.encode(savedCfi, "UTF-8")}"

        Column(Modifier.fillMaxSize()) {
            Row(Modifier.fillMaxWidth().padding(horizontal = 12.dp, vertical = 8.dp), verticalAlignment = Alignment.CenterVertically) {
                FilledTonalButton(onClick = { activeBook = null }) { Text("← 书架") }
                Spacer(Modifier.width(10.dp))
                Text(book.name.substringBeforeLast('.'), fontWeight = FontWeight.SemiBold, maxLines = 1, overflow = TextOverflow.Ellipsis)
            }
            AndroidView(
                modifier = Modifier.fillMaxSize(),
                factory = { c ->
                    WebView(c).apply {
                        settings.javaScriptEnabled = true
                        settings.domStorageEnabled = true
                        settings.allowFileAccessFromFileURLs = true
                        settings.allowUniversalAccessFromFileURLs = true
                        webViewClient = WebViewClient()
                        addJavascriptInterface(object {
                            @JavascriptInterface
                            fun onProgress(json: String) {
                                runCatching {
                                    val o = JSONObject(json)
                                    val cfi = o.optString("cfi")
                                    val frac = o.optDouble("fraction", 0.0)
                                    prefs.edit().putString("cfi_${book.path}", cfi).putFloat("frac_${book.path}", frac.toFloat()).apply()
                                }
                            }
                        }, "AndroidBookBridge")
                        loadUrl(readerUrl)
                    }
                }
            )
        }
        return
    }

    Column(Modifier.fillMaxSize().padding(14.dp), verticalArrangement = Arrangement.spacedBy(10.dp)) {
        FilledTonalButton(onClick = { showSources = true }) { Text("在线书源") }
        Text("图书与漫画中心 (${books.size})", style = MaterialTheme.typography.titleLarge, fontWeight = FontWeight.Bold)
        Text("内置 foliate-js 引擎 · 支持 EPUB / MOBI / AZW3 / PDF / TXT / CBZ 漫画", style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)

        LazyVerticalGrid(
            columns = GridCells.Adaptive(minSize = 148.dp),
            verticalArrangement = Arrangement.spacedBy(10.dp),
            horizontalArrangement = Arrangement.spacedBy(10.dp),
            contentPadding = PaddingValues(bottom = 96.dp),
            modifier = Modifier.weight(1f)
        ) {
            items(books, key = { it.path }) { book ->
                val ext = book.name.substringAfterLast('.', "").uppercase()
                val pct = (prefs.getFloat("frac_${book.path}", 0f) * 100f).toInt()
                ElevatedCard(onClick = { activeBook = book }, modifier = Modifier.fillMaxWidth()) {
                    Column {
                        Box(
                            Modifier.fillMaxWidth().height(164.dp)
                                .background(Brush.linearGradient(listOf(Color(0xFF1F4B8E), Color(0xFF3A2D6E))))
                                .padding(10.dp)
                        ) {
                            Surface(color = Color.Black.copy(alpha = 0.4f), shape = RoundedCornerShape(6.dp)) {
                                Text(ext, color = Color.White, style = MaterialTheme.typography.labelSmall, modifier = Modifier.padding(horizontal = 6.dp, vertical = 2.dp))
                            }
                            Text(
                                book.name.substringBeforeLast('.'),
                                color = Color.White,
                                fontWeight = FontWeight.Bold,
                                maxLines = 3,
                                overflow = TextOverflow.Ellipsis,
                                modifier = Modifier.align(Alignment.BottomStart)
                            )
                        }
                        Text(
                            if (pct > 0) "已读 $pct%" else "${book.size / 1024} KB",
                            style = MaterialTheme.typography.labelSmall,
                            modifier = Modifier.padding(10.dp)
                        )
                    }
                }
            }
        }
    }
}
