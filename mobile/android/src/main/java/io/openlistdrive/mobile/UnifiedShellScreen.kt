package io.openlistdrive.mobile

import android.annotation.SuppressLint
import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.webkit.JavascriptInterface
import android.webkit.WebChromeClient
import android.webkit.WebView
import android.webkit.WebViewClient
import androidx.activity.compose.BackHandler
import androidx.compose.foundation.background
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.foundation.layout.*
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Cloud
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.unit.dp
import androidx.compose.ui.viewinterop.AndroidView
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner
import io.openlistdrive.shared.RepeatMode
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import org.json.JSONArray
import org.json.JSONObject
import java.net.URLEncoder
import java.security.MessageDigest

private class AndroidUnifiedAppBridge(
    private val onMessage: (JSONObject) -> Unit
) {
    private val main = Handler(Looper.getMainLooper())

    @JavascriptInterface
    fun postMessage(rawJson: String) {
        runCatching {
            val obj = JSONObject(rawJson)
            main.post { onMessage(obj) }
        }
    }
}

/**
 * Thin Android Jetpack Compose WebView host for the unified cross-platform
 * Apple Liquid Glass 2.0 shell (`/v1/app-ui`), bridging Android native ExoPlayer,
 * AndroidAudioController (MediaSession), PdfRenderer/Foliate book reader, and diagnostics.
 */
@SuppressLint("SetJavaScriptEnabled")
@Composable
internal fun AndroidUnifiedShellScreen(
    drive: Drive,
    sites: List<SiteConfig>,
    activeSiteId: String,
    audioController: AndroidAudioController,
    onSelectSite: (String) -> Unit,
    onAddSite: () -> Unit,
    onReconnectLocal: () -> Unit,
    onOpenNativeSettings: () -> Unit
) {
    val ctx = LocalContext.current
    val scope = rememberCoroutineScope()
    val lifecycleOwner = LocalLifecycleOwner.current
    val darkTheme = isSystemInDarkTheme()
    val themeStr = if (darkTheme) "dark" else "light"

    var shellUrl by remember(drive.siteId) { mutableStateOf<String?>(null) }
    var bootFailed by remember(drive.siteId) { mutableStateOf(false) }
    var statusMessage by remember(drive.siteId) { mutableStateOf("正在启动 OpenList Drive Glass 统一界面…") }
    var retryTick by remember(drive.siteId) { mutableIntStateOf(0) }
    var webViewRef by remember { mutableStateOf<WebView?>(null) }

    fun pushAudioState(wv: WebView?) {
        if (wv == null) return
        val curPath = audioController.queueState.currentEntry?.ref?.normalizedPath ?: ""
        if (curPath.isEmpty()) return
        val rep = when (audioController.queueState.repeatMode) {
            RepeatMode.ONE -> "one"
            RepeatMode.ALL -> "all"
            else -> "off"
        }
        val jsObj = JSONObject()
            .put("path", curPath)
            .put("is_playing", audioController.isPlaying)
            .put("position_ms", audioController.positionMs)
            .put("duration_ms", audioController.durationMs)
            .put("shuffle", audioController.queueState.shuffleEnabled)
            .put("repeat", rep)
            .put("volume", audioController.volume.toDouble())
        wv.evaluateJavascript("window.__glassAppMusicState && window.__glassAppMusicState($jsObj)", null)
    }

    BackHandler(enabled = webViewRef?.canGoBack() == true) {
        webViewRef?.goBack()
    }

    DisposableEffect(lifecycleOwner) {
        val obs = LifecycleEventObserver { _, event ->
            if (event == Lifecycle.Event.ON_RESUME) {
                webViewRef?.evaluateJavascript("window.__glassAppRefresh && window.__glassAppRefresh()", null)
            }
        }
        lifecycleOwner.lifecycle.addObserver(obs)
        onDispose { lifecycleOwner.lifecycle.removeObserver(obs) }
    }

    LaunchedEffect(webViewRef, audioController.isPlaying, audioController.queueState.currentEntryId) {
        while (true) {
            pushAudioState(webViewRef)
            delay(if (audioController.isPlaying) 200L else 700L)
        }
    }

    LaunchedEffect(drive.siteId, sites, retryTick) {
        bootFailed = false
        shellUrl = null
        statusMessage = "正在启动 OpenList Drive Glass 统一界面…"

        val engine = AndroidGlassEngineClient
        var tries = 0
        while ((engine.port <= 0 || engine.token.isBlank()) && tries < 28) {
            delay(150)
            tries++
        }
        if (engine.port <= 0 || engine.token.isBlank()) {
            bootFailed = true
            statusMessage = "本机统一引擎尚未就绪，请点击重试"
            return@LaunchedEffect
        }

        val bootstrapped = withContext(Dispatchers.IO) {
            val sitesArr = JSONArray()
            sites.forEach { s ->
                sitesArr.put(
                    JSONObject()
                        .put("id", s.id)
                        .put("name", s.name)
                        .put("kind", if (s.isLocal) "local" else "remote")
                        .put("base_url", s.baseURL)
                        .put("is_local", s.isLocal)
                        .put("auth_state", if (s.id == activeSiteId) "online" else "offline")
                )
            }
            val payload = legacyLibrarySnapshot(ctx, drive.siteId)
                .put("site_id", drive.siteId)
                .put("openlist_url", drive.base)
                .put("openlist_token", drive.token)
                .put("platform", "android")
                .put("app_version", "glass-unified-2.0")
                .put("sites", sitesArr)
                .put("capabilities", JSONObject().put("local_service", true))
                .put(
                    "local_service",
                    JSONObject()
                        .put("running", true)
                        .put("label", if (drive.isLocal) "Android 本机 OpenList 内核运行中" else "远程直连模式")
                        .put("detail", "四端统一 Liquid Glass 2.0 引擎")
                )
            engine.bootstrapApp(payload.toString())
        }
        if (!bootstrapped) {
            bootFailed = true
            statusMessage = "本机引擎初始化失败，请重试"
            return@LaunchedEffect
        }

        val key = MessageDigest.getInstance("SHA-256")
            .digest(("glass-app:" + engine.token).toByteArray())
            .joinToString("") { "%02x".format(it) }
        val encodedSite = URLEncoder.encode(drive.siteId, "UTF-8")
        shellUrl = "http://127.0.0.1:${engine.port}/v1/app-ui#key=$key&site_id=$encodedSite&platform=android&theme=$themeStr"
    }

    LaunchedEffect(themeStr) {
        webViewRef?.evaluateJavascript("window.__glassAppSetTheme && window.__glassAppSetTheme('$themeStr')", null)
    }

    fun handleBridge(obj: JSONObject) {
        if (obj.has("bridge_version") && (obj.opt("bridge_version") as? Number)?.toDouble() != 1.0) return
        when (obj.optString("type")) {
            "play", "open_video" -> {
                val p = obj.optString("remote_path").trim()
                if (p.isNotEmpty()) {
                    val entry = Entry(path = p, dir = false, size = obj.optLong("size", 0L), sign = obj.optString("sign"), modified = "", thumb = "")
                    PlaybackActivity.video(ctx, drive, entry)
                }
            }
            "open_stream_url", "open_external_url" -> {
                val u = obj.optString("url").trim()
                if (u.isNotEmpty()) {
                    runCatching { ctx.startActivity(Intent(Intent.ACTION_VIEW, Uri.parse(u))) }
                }
            }
            "play_audio", "play_queue" -> {
                val startPath = obj.optString("start_path").ifBlank { obj.optString("remote_path") }.trim()
                val shuffle = obj.optBoolean("shuffle", false)
                val entries = mutableListOf<Entry>()
                val arr = obj.optJSONArray("tracks")
                if (arr != null) {
                    for (i in 0 until arr.length()) {
                        val t = arr.optJSONObject(i) ?: continue
                        val rp = t.optString("remote_path").trim()
                        if (rp.isNotEmpty()) {
                            entries += Entry(path = rp, dir = false, size = t.optLong("size", 0L), sign = t.optString("sign"), modified = "", thumb = "")
                        }
                    }
                }
                val start = entries.firstOrNull { it.path.equals(startPath, ignoreCase = true) }
                    ?: if (startPath.isNotEmpty()) Entry(path = startPath, dir = false, size = obj.optLong("size", 0L), sign = obj.optString("sign"), modified = "", thumb = "")
                    else entries.firstOrNull()
                if (start != null) {
                    if (entries.isEmpty()) entries += start
                    if (shuffle && !audioController.queueState.shuffleEnabled) audioController.toggleShuffle()
                    audioController.playFromFolder(drive, start.path.substringBeforeLast('/', "/"), entries, start)
                    pushAudioState(webViewRef)
                }
            }
            "toggle_play" -> { audioController.togglePlayPause(); pushAudioState(webViewRef) }
            "next" -> { audioController.next(userInitiated = true); pushAudioState(webViewRef) }
            "prev" -> { audioController.previous(); pushAudioState(webViewRef) }
            "seek" -> { audioController.seekTo((obj.optDouble("position_sec", 0.0) * 1000.0).toLong()); pushAudioState(webViewRef) }
            "set_volume" -> { audioController.updateVolume(obj.optDouble("volume", 0.9).toFloat()); pushAudioState(webViewRef) }
            "toggle_shuffle" -> { audioController.toggleShuffle(); pushAudioState(webViewRef) }
            "cycle_repeat" -> { audioController.cycleRepeat(); pushAudioState(webViewRef) }
            "apply_melox_audio" -> {
                obj.optJSONObject("config")?.let { cfg ->
                    audioController.lrclibEnabled = cfg.optBoolean("lyrics_auto_fetch", true)
                }
            }
            "open_book", "open_cloud_book" -> {
                val p = obj.optString("remote_path").trim()
                if (p.isNotEmpty()) {
                    val entry = Entry(path = p, dir = false, size = obj.optLong("size", 0L), sign = obj.optString("sign"), modified = "", thumb = "")
                    PlaybackActivity.book(ctx, drive, entry)
                }
            }
            "open_sources" -> PlaybackActivity.bookSources(ctx, drive)
            "download", "download_file" -> {
                val p = obj.optString("remote_path").trim()
                val nm = obj.optString("name").ifBlank { p.substringAfterLast('/') }
                if (p.isNotEmpty()) {
                    val entry = Entry(path = p, dir = false, size = obj.optLong("size", 0L), sign = obj.optString("sign"), modified = "", thumb = "")
                    scope.launch {
                        runCatching { drive.downloadToFile(entry) {} }
                            .onSuccess { f -> android.widget.Toast.makeText(ctx, "已下载：${f.name}", android.widget.Toast.LENGTH_SHORT).show() }
                            .onFailure { e -> android.widget.Toast.makeText(ctx, "下载失败：${e.message ?: nm}", android.widget.Toast.LENGTH_SHORT).show() }
                    }
                }
            }
            "select_site" -> {
                val sid = obj.optString("site_id").trim()
                if (sid.isNotEmpty()) onSelectSite(sid)
            }
            "add_site" -> onAddSite()
            "copy_text" -> {
                val txt = obj.optString("text")
                if (txt.isNotEmpty()) {
                    val cm = ctx.getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager
                    cm?.setPrimaryClip(ClipData.newPlainText("OpenListDrive", txt))
                }
            }
            "host_action" -> {
                when (obj.optString("action")) {
                    "export_diagnostics" -> {
                        val file = Diagnostics.exportReportFile(ctx, "Site=${drive.siteId} | isLocal=${drive.isLocal}")
                        drive.shareFile(ctx, file)
                    }
                    "restart_service" -> onReconnectLocal()
                    "export_config", "import_config", "open_native_settings" -> onOpenNativeSettings()
                }
            }
        }
    }

    Box(Modifier.fillMaxSize().background(MaterialTheme.colorScheme.background).systemBarsPadding()) {
        val url = shellUrl
        if (url != null) {
            AndroidView(
                modifier = Modifier.fillMaxSize(),
                factory = { context ->
                    WebView(context).apply {
                        setBackgroundColor(android.graphics.Color.TRANSPARENT)
                        settings.javaScriptEnabled = true
                        settings.domStorageEnabled = true
                        settings.allowFileAccess = false
                        webViewClient = WebViewClient()
                        webChromeClient = WebChromeClient()
                        addJavascriptInterface(AndroidUnifiedAppBridge(::handleBridge), "AndroidAppBridge")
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
                if (!bootFailed) CircularProgressIndicator()
                else Icon(Icons.Default.Cloud, null, modifier = Modifier.size(44.dp))
                Text(statusMessage, style = MaterialTheme.typography.bodyMedium)
                if (bootFailed) {
                    Button(onClick = { retryTick++ }) { Text("重新连接统一界面") }
                    OutlinedButton(onClick = onOpenNativeSettings) { Text("打开原生设置与诊断") }
                }
            }
        }
    }
}
