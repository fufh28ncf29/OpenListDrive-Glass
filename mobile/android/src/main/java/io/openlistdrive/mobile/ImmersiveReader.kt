package io.openlistdrive.mobile

import android.annotation.SuppressLint
import android.content.Context
import android.graphics.Bitmap
import android.graphics.Color as AndroidColor
import android.graphics.pdf.PdfRenderer
import android.os.ParcelFileDescriptor
import android.util.LruCache
import android.webkit.JavascriptInterface
import android.webkit.WebView
import android.webkit.WebViewClient
import androidx.activity.compose.BackHandler
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.gestures.detectTransformGestures
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.ArrowBack
import androidx.compose.material.icons.filled.DarkMode
import androidx.compose.material.icons.filled.LightMode
import androidx.compose.material.icons.filled.Share
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.ColorFilter
import androidx.compose.ui.graphics.ColorMatrix
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.viewinterop.AndroidView
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import org.json.JSONObject
import java.io.File
import java.net.URLEncoder

/**
 * Edge-to-edge immersive full-screen reader hosted inside PlaybackActivity:
 * 1) Native Android `PdfRenderer` for `.pdf` (high-DPI page cache, pinch-to-zoom, dark-mode invert, page scrubber & resume)
 * 2) Shared cross-platform `foliate-js` (`glass-reader.html`) for `.epub`, `.mobi`, `.azw3`, `.fb2`, `.txt`, `.md`, `.cbz`
 * 3) Unified `engine-go` Legado online book sources (`/v1/book-ui`)
 */
@Composable
internal fun ImmersiveBookReaderStage(drive: Drive, entry: Entry, onClose: () -> Unit) {
    BackHandler(onBack = onClose)
    if (entry.suffix == "pdf") {
        NativeImmersivePdfReader(drive = drive, entry = entry, onClose = onClose)
    } else {
        ImmersiveFoliateWebReader(drive = drive, entry = entry, onClose = onClose)
    }
}

private val PDF_INVERT_MATRIX = ColorMatrix(
    floatArrayOf(
        -0.92f, 0f, 0f, 0f, 238f,
        0f, -0.92f, 0f, 0f, 238f,
        0f, 0f, -0.92f, 0f, 238f,
        0f, 0f, 0f, 1f, 0f
    )
)

@Composable
private fun NativeImmersivePdfReader(drive: Drive, entry: Entry, onClose: () -> Unit) {
    val ctx = LocalContext.current
    val scope = rememberCoroutineScope()
    val prefs = remember { ctx.getSharedPreferences("android_books_v1", Context.MODE_PRIVATE) }
    val density = LocalDensity.current
    val screenWidthPx = with(density) { LocalConfiguration.current.screenWidthDp.dp.roundToPx() }.coerceAtLeast(720)

    var progress by remember { mutableFloatStateOf(0f) }
    var errorMsg by remember { mutableStateOf<String?>(null) }
    var localFile by remember { mutableStateOf<File?>(null) }
    var pageCount by remember { mutableIntStateOf(0) }
    var renderer by remember { mutableStateOf<PdfRenderer?>(null) }
    var pfd by remember { mutableStateOf<ParcelFileDescriptor?>(null) }
    val renderMutex = remember { Mutex() }
    val pageCache = remember {
        object : LruCache<Int, Bitmap>(36 * 1024 * 1024) {
            override fun sizeOf(key: Int, value: Bitmap): Int = value.allocationByteCount
        }
    }

    var darkInvert by remember { mutableStateOf(prefs.getBoolean("pdf_dark_invert", false)) }
    var chromeVisible by remember { mutableStateOf(true) }
    LaunchedEffect(pageCount) {
        if (pageCount > 0 && chromeVisible) {
            kotlinx.coroutines.delay(1600)
            chromeVisible = false
        }
    }
    var zoomScale by remember { mutableFloatStateOf(1f) }
    var panOffset by remember { mutableStateOf(Offset.Zero) }

    val savedPage = remember(entry.path) { prefs.getInt("pdf_page_${entry.path}", 0).coerceAtLeast(0) }
    val listState = rememberLazyListState(initialFirstVisibleItemIndex = savedPage)

    LaunchedEffect(entry.path) {
        errorMsg = null
        runCatching {
            val file = drive.downloadToFile(entry) { progress = it }
            val fd = ParcelFileDescriptor.open(file, ParcelFileDescriptor.MODE_READ_ONLY)
            val r = PdfRenderer(fd)
            localFile = file
            pfd = fd
            renderer = r
            pageCount = r.pageCount
            if (savedPage in 0 until r.pageCount) {
                listState.scrollToItem(savedPage)
            }
        }.onFailure {
            errorMsg = it.message ?: "无法打开 PDF 文件"
        }
    }

    DisposableEffect(Unit) {
        onDispose {
            runCatching { renderer?.close() }
            runCatching { pfd?.close() }
            pageCache.evictAll()
        }
    }

    val currentPage by remember { derivedStateOf { listState.firstVisibleItemIndex } }
    LaunchedEffect(currentPage, pageCount) {
        if (pageCount > 0) {
            val frac = ((currentPage + 1).toFloat() / pageCount.toFloat()).coerceIn(0f, 1f)
            prefs.edit()
                .putInt("pdf_page_${entry.path}", currentPage)
                .putFloat("frac_${entry.path}", frac)
                .apply()
        }
    }

    val bgColor = if (darkInvert) Color(0xFF101218) else Color(0xFF1A1D24)

    Box(
        Modifier
            .fillMaxSize()
            .background(bgColor)
            .pointerInput(Unit) {
                detectTapGestures(
                    onTap = { chromeVisible = !chromeVisible },
                    onDoubleTap = {
                        if (zoomScale > 1.1f) {
                            zoomScale = 1f
                            panOffset = Offset.Zero
                        } else {
                            zoomScale = 2.1f
                        }
                    }
                )
            }
            .pointerInput(zoomScale) {
                if (zoomScale > 1.02f) {
                    detectTransformGestures { _, pan, zoom, _ ->
                        val next = (zoomScale * zoom).coerceIn(1f, 3.5f)
                        zoomScale = next
                        panOffset = if (next <= 1.02f) Offset.Zero else panOffset + pan
                    }
                }
            }
    ) {
        val activeRenderer = renderer
        if (errorMsg != null) {
            Column(
                Modifier.align(Alignment.Center).padding(24.dp),
                horizontalAlignment = Alignment.CenterHorizontally,
                verticalArrangement = Arrangement.spacedBy(12.dp)
            ) {
                Text("PDF 加载失败", color = Color.White, style = MaterialTheme.typography.titleMedium, fontWeight = FontWeight.Bold)
                Text(errorMsg ?: "", color = Color.White.copy(alpha = 0.72f), style = MaterialTheme.typography.bodySmall)
                Row(horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                    Button(onClick = onClose) { Text("返回") }
                    localFile?.let { f ->
                        OutlinedButton(onClick = { drive.shareFile(ctx, f) }) { Text("外部应用打开") }
                    }
                }
            }
        } else if (activeRenderer == null || pageCount == 0) {
            Column(
                Modifier.align(Alignment.Center).padding(28.dp),
                horizontalAlignment = Alignment.CenterHorizontally,
                verticalArrangement = Arrangement.spacedBy(12.dp)
            ) {
                CircularProgressIndicator(color = Color(0xFF56CCF2))
                Text(
                    if (progress > 0f && progress < 1f) "正在载入 PDF（${(progress * 100).toInt()}%）…" else "正在渲染 PDF 页面…",
                    color = Color.White,
                    style = MaterialTheme.typography.bodyMedium
                )
            }
        } else {
            LazyColumn(
                state = listState,
                modifier = Modifier
                    .fillMaxSize()
                    .graphicsLayer(
                        scaleX = zoomScale,
                        scaleY = zoomScale,
                        translationX = panOffset.x,
                        translationY = panOffset.y
                    ),
                contentPadding = PaddingValues(vertical = 8.dp, horizontal = 4.dp),
                verticalArrangement = Arrangement.spacedBy(8.dp)
            ) {
                items(pageCount, key = { it }) { pageIdx ->
                    var pageBmp by remember(pageIdx) { mutableStateOf(pageCache.get(pageIdx)) }
                    LaunchedEffect(pageIdx, activeRenderer) {
                        if (pageBmp != null) return@LaunchedEffect
                        val rendered = withContext(Dispatchers.IO) {
                            renderMutex.withLock {
                                pageCache.get(pageIdx)?.let { return@withLock it }
                                runCatching {
                                    activeRenderer.openPage(pageIdx).use { page ->
                                        val targetW = (screenWidthPx * 1.45f).toInt().coerceIn(720, 2200)
                                        val scale = targetW.toFloat() / page.width.coerceAtLeast(1)
                                        val targetH = (page.height * scale).toInt().coerceAtLeast(1)
                                        val bmp = Bitmap.createBitmap(targetW, targetH, Bitmap.Config.ARGB_8888)
                                        bmp.eraseColor(AndroidColor.WHITE)
                                        page.render(bmp, null, null, PdfRenderer.Page.RENDER_MODE_FOR_DISPLAY)
                                        pageCache.put(pageIdx, bmp)
                                        bmp
                                    }
                                }.getOrNull()
                            }
                        }
                        if (rendered != null) pageBmp = rendered
                    }

                    val bmp = pageBmp
                    if (bmp != null) {
                        Image(
                            bitmap = bmp.asImageBitmap(),
                            contentDescription = "第 ${pageIdx + 1} 页",
                            contentScale = ContentScale.FillWidth,
                            colorFilter = if (darkInvert) ColorFilter.colorMatrix(PDF_INVERT_MATRIX) else null,
                            modifier = Modifier
                                .fillMaxWidth()
                                .clip(RoundedCornerShape(4.dp))
                        )
                    } else {
                        Box(
                            Modifier
                                .fillMaxWidth()
                                .aspectRatio(0.72f)
                                .clip(RoundedCornerShape(6.dp))
                                .background(Color.White.copy(alpha = 0.08f)),
                            contentAlignment = Alignment.Center
                        ) {
                            CircularProgressIndicator(Modifier.size(24.dp), strokeWidth = 2.dp, color = Color.White.copy(alpha = 0.6f))
                        }
                    }
                }
            }
        }

        // Translucent Top Immersive HUD
        AnimatedVisibility(
            visible = chromeVisible,
            enter = fadeIn(),
            exit = fadeOut(),
            modifier = Modifier.align(Alignment.TopCenter)
        ) {
            Row(
                Modifier
                    .fillMaxWidth()
                    .background(Brush.verticalGradient(listOf(Color.Black.copy(alpha = 0.78f), Color.Transparent)))
                    .statusBarsPadding()
                    .padding(horizontal = 8.dp, vertical = 6.dp),
                verticalAlignment = Alignment.CenterVertically
            ) {
                IconButton(onClick = onClose) {
                    Icon(Icons.AutoMirrored.Filled.ArrowBack, "返回", tint = Color.White)
                }
                Text(
                    entry.name.substringBeforeLast('.'),
                    color = Color.White,
                    fontWeight = FontWeight.SemiBold,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                    modifier = Modifier.weight(1f)
                )
                IconButton(onClick = {
                    darkInvert = !darkInvert
                    prefs.edit().putBoolean("pdf_dark_invert", darkInvert).apply()
                }) {
                    Icon(if (darkInvert) Icons.Default.LightMode else Icons.Default.DarkMode, "切换护眼暗色反色", tint = Color.White)
                }
                localFile?.let { f ->
                    IconButton(onClick = { drive.shareFile(ctx, f) }) {
                        Icon(Icons.Default.Share, "外部打开或分享", tint = Color.White)
                    }
                }
            }
        }

        // Translucent Bottom Page Scrubber HUD
        AnimatedVisibility(
            visible = chromeVisible && pageCount > 0,
            enter = fadeIn(),
            exit = fadeOut(),
            modifier = Modifier.align(Alignment.BottomCenter)
        ) {
            Column(
                Modifier
                    .fillMaxWidth()
                    .background(Brush.verticalGradient(listOf(Color.Transparent, Color.Black.copy(alpha = 0.84f))))
                    .navigationBarsPadding()
                    .padding(horizontal = 18.dp, vertical = 10.dp)
            ) {
                Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween) {
                    Text("第 ${currentPage + 1} / $pageCount 页", color = Color.White, style = MaterialTheme.typography.labelMedium)
                    Text(
                        if (zoomScale > 1.05f) "缩放 ${String.format("%.1f", zoomScale)}×（双击复位）" else "轻触中间隐藏工具栏 · 双击放大",
                        color = Color.White.copy(alpha = 0.7f),
                        style = MaterialTheme.typography.labelSmall
                    )
                }
                if (pageCount > 1) {
                    Slider(
                        value = currentPage.toFloat(),
                        onValueChange = { target ->
                            val idx = target.toInt().coerceIn(0, pageCount - 1)
                            scope.launch { listState.scrollToItem(idx) }
                        },
                        valueRange = 0f..(pageCount - 1).toFloat(),
                        colors = SliderDefaults.colors(thumbColor = Color.White, activeTrackColor = Color(0xFF56CCF2))
                    )
                }
            }
        }
    }
}

@SuppressLint("SetJavaScriptEnabled")
@Composable
private fun ImmersiveFoliateWebReader(drive: Drive, entry: Entry, onClose: () -> Unit) {
    val ctx = LocalContext.current
    val activity = androidx.activity.compose.LocalActivity.current
    val density = LocalDensity.current
    val statusTopDp = with(density) { WindowInsets.statusBars.getTop(density).toDp().value.toInt() }.coerceAtLeast(28)
    val navBottomDp = with(density) { WindowInsets.navigationBars.getBottom(density).toDp().value.toInt() }.coerceAtLeast(22)
    val prefs = remember { ctx.getSharedPreferences("android_books_v1", Context.MODE_PRIVATE) }
    val savedCfi = remember(entry.path) { prefs.getString("cfi_${entry.path}", "") ?: "" }

    var stageBg by remember { mutableStateOf(Color(0xFFF5EEDC)) }
    var webViewRef by remember { mutableStateOf<WebView?>(null) }
    var cachedFile by remember(entry.path) { mutableStateOf<File?>(null) }
    var dlProgress by remember(entry.path) { mutableFloatStateOf(0f) }
    var dlError by remember(entry.path) { mutableStateOf<String?>(null) }

    // Local disk cache keyed by path + size: first open shows live progress, every re-open is < 120ms instant!
    LaunchedEffect(entry.path, entry.size) {
        dlError = null
        val cacheDir = File(ctx.cacheDir, "books_cache").apply { mkdirs() }
        val keyHash = java.security.MessageDigest.getInstance("SHA-256")
            .digest("${drive.siteId}|${entry.path}|${entry.size}".toByteArray())
            .joinToString("") { "%02x".format(it) }.take(24)
        val ext = entry.suffix.ifBlank { "bin" }
        val target = File(cacheDir, "$keyHash.$ext")
        if (target.exists() && target.length() > 0 && (entry.size <= 0L || target.length() == entry.size)) {
            Diagnostics.info("Reader", "Cache HIT for ${entry.name} (${target.length()} bytes)")
            dlProgress = 1f
            cachedFile = target
            return@LaunchedEffect
        }
        runCatching {
            Diagnostics.info("Reader", "Downloading ${entry.name} (${formatBytes(entry.size)}) to local book cache…")
            val downloaded = drive.downloadToFile(entry) { p -> dlProgress = p }
            withContext(Dispatchers.IO) {
                downloaded.inputStream().use { inp -> target.outputStream().use { out -> inp.copyTo(out) } }
            }
            dlProgress = 1f
            cachedFile = target
            Diagnostics.info("Reader", "Cached ${entry.name} ready (${target.length()} bytes)")
        }.onFailure { err ->
            Diagnostics.error("Reader", "Book download failed for ${entry.name}: ${err.message}")
            dlError = err.message ?: "下载图书失败"
        }
    }

    DisposableEffect(activity) {
        val pa = activity as? PlaybackActivity
        pa?.onVolumePageTurn = { dir ->
            webViewRef?.evaluateJavascript("window.glassReaderTurnPage && window.glassReaderTurnPage($dir);", null)
        }
        onDispose {
            pa?.onVolumePageTurn = null
        }
    }

    val readyFile = cachedFile
    val readerHost = "bookreader.openlistdrive.local"
    val readerUrl = remember(readyFile?.absolutePath, entry.name, savedCfi, statusTopDp, navBottomDp) {
        "https://$readerHost/glass-reader.html" +
            "?url=${URLEncoder.encode("https://$readerHost/book", "UTF-8")}" +
            "&name=${URLEncoder.encode(entry.name, "UTF-8")}" +
            "&cfi=${URLEncoder.encode(savedCfi, "UTF-8")}" +
            "&showBack=1&safeTop=$statusTopDp&safeBottom=$navBottomDp"
    }

    Box(Modifier.fillMaxSize().background(stageBg)) {
        if (dlError != null) {
            Column(
                Modifier.align(Alignment.Center).padding(28.dp),
                horizontalAlignment = Alignment.CenterHorizontally,
                verticalArrangement = Arrangement.spacedBy(12.dp)
            ) {
                Text("图书加载失败", color = Color(0xFF3C3123), style = MaterialTheme.typography.titleMedium, fontWeight = FontWeight.Bold)
                Text(dlError ?: "", color = Color(0xFF7A6852), style = MaterialTheme.typography.bodySmall)
                Button(onClick = onClose) { Text("返回书架") }
            }
        } else if (readyFile == null) {
            Column(
                Modifier.align(Alignment.Center).padding(28.dp),
                horizontalAlignment = Alignment.CenterHorizontally,
                verticalArrangement = Arrangement.spacedBy(12.dp)
            ) {
                CircularProgressIndicator(color = Color(0xFF9A5B13))
                Text(entry.name.substringBeforeLast('.'), color = Color(0xFF3C3123), style = MaterialTheme.typography.titleSmall, fontWeight = FontWeight.SemiBold, maxLines = 2, overflow = TextOverflow.Ellipsis)
                if (dlProgress > 0f && dlProgress < 1f) {
                    LinearProgressIndicator(progress = { dlProgress }, modifier = Modifier.width(220.dp), color = Color(0xFF9A5B13))
                    Text("正在缓存图书（${(dlProgress * 100).toInt()}% · ${formatBytes(entry.size)}）…", color = Color(0xFF7A6852), style = MaterialTheme.typography.labelMedium)
                } else {
                    Text("正在准备本地图书缓存…", color = Color(0xFF7A6852), style = MaterialTheme.typography.labelMedium)
                }
                TextButton(onClick = onClose) { Text("取消") }
            }
        } else {
            AndroidView(
                modifier = Modifier.fillMaxSize(),
                factory = { c ->
                    WebView(c).apply {
                        webViewRef = this
                        setBackgroundColor(AndroidColor.parseColor("#F5EEDC"))
                        settings.javaScriptEnabled = true
                        settings.domStorageEnabled = true
                        settings.allowFileAccess = true
                        settings.allowFileAccessFromFileURLs = true
                        settings.allowUniversalAccessFromFileURLs = true
                        // CRITICAL: Prevent Android system dark mode from sabotaging light/paper eye-care themes!
                        if (android.os.Build.VERSION.SDK_INT >= android.os.Build.VERSION_CODES.TIRAMISU) {
                            settings.isAlgorithmicDarkeningAllowed = false
                        }
                        // Serve book-reader assets + cached local book file over a real HTTPS Secure Context!
                        webViewClient = object : WebViewClient() {
                            override fun shouldInterceptRequest(
                                view: WebView,
                                request: android.webkit.WebResourceRequest
                            ): android.webkit.WebResourceResponse? {
                                val u = request.url ?: return super.shouldInterceptRequest(view, request)
                                if (u.host != readerHost) return super.shouldInterceptRequest(view, request)
                                val path = (u.path ?: "/").trimStart('/')
                                if (path == "book") {
                                    return runCatching {
                                        val mime = when (entry.suffix) {
                                            "epub" -> "application/epub+zip"
                                            "txt", "md", "markdown" -> "text/plain"
                                            "cbz" -> "application/vnd.comicbook+zip"
                                            else -> "application/octet-stream"
                                        }
                                        val headers = mapOf(
                                            "Access-Control-Allow-Origin" to "*",
                                            "Content-Length" to readyFile.length().toString(),
                                            "Cache-Control" to "no-store"
                                        )
                                        android.webkit.WebResourceResponse(mime, null, 200, "OK", headers, readyFile.inputStream())
                                    }.getOrNull()
                                }
                                val assetName = path.ifBlank { "glass-reader.html" }
                                return runCatching {
                                    val stream = c.assets.open("book-reader/$assetName")
                                    val mime = when {
                                        assetName.endsWith(".html") -> "text/html"
                                        assetName.endsWith(".js") || assetName.endsWith(".mjs") -> "application/javascript"
                                        assetName.endsWith(".css") -> "text/css"
                                        assetName.endsWith(".json") -> "application/json"
                                        else -> "application/octet-stream"
                                    }
                                    val encoding = if (mime.startsWith("text/") || mime.contains("javascript") || mime.contains("json")) "utf-8" else null
                                    android.webkit.WebResourceResponse(mime, encoding, 200, "OK", mapOf("Access-Control-Allow-Origin" to "*"), stream)
                                }.getOrNull()
                            }
                        }
                        webChromeClient = object : android.webkit.WebChromeClient() {
                            override fun onConsoleMessage(msg: android.webkit.ConsoleMessage): Boolean {
                                Diagnostics.warn("ReaderJS", "[${msg.messageLevel()}] ${msg.message()} (${msg.lineNumber()})")
                                return true
                            }
                        }
                        addJavascriptInterface(object {
                            @JavascriptInterface
                            fun onProgress(cfi: String, fraction: Double, label: String) {
                                prefs.edit()
                                    .putString("cfi_${entry.path}", cfi)
                                    .putFloat("frac_${entry.path}", fraction.toFloat().coerceIn(0f, 1f))
                                    .apply()
                                Thread {
                                    AndroidGlassEngineClient.postBookProgress(drive.siteId, entry.path, fraction, cfi)
                                }.start()
                                Diagnostics.debug("Reader", "Progress ${entry.name}: ${(fraction * 100).toInt()}% ($label)")
                            }

                            @JavascriptInterface
                            fun close() {
                                post { onClose() }
                            }

                            @JavascriptInterface
                            fun onTheme(bgHex: String, isDark: Boolean) {
                                post {
                                    runCatching {
                                        val parsed = AndroidColor.parseColor(bgHex)
                                        setBackgroundColor(parsed)
                                        stageBg = Color(parsed)
                                    }
                                    activity?.window?.let { win ->
                                        androidx.core.view.WindowCompat.getInsetsController(win, win.decorView)
                                            .isAppearanceLightStatusBars = !isDark
                                    }
                                }
                            }

                            @JavascriptInterface
                            fun onChromeToggle(visible: Boolean) {
                                Diagnostics.debug("ReaderUI", "Chrome toggle visible=$visible")
                                post {
                                    activity?.window?.let { win ->
                                        val ctrl = androidx.core.view.WindowCompat.getInsetsController(win, win.decorView)
                                        if (visible) ctrl.show(androidx.core.view.WindowInsetsCompat.Type.statusBars())
                                        else ctrl.hide(androidx.core.view.WindowInsetsCompat.Type.systemBars())
                                    }
                                }
                            }

                            @JavascriptInterface
                            fun onLog(msg: String) {
                                Diagnostics.debug("ReaderUI", msg)
                            }
                        }, "AndroidBookBridge")
                        Diagnostics.info("Reader", "Opening cached book ${entry.name} via https://$readerHost/ (safeTop=$statusTopDp, safeBottom=$navBottomDp)")
                        loadUrl(readerUrl)
                    }
                },
                onRelease = {
                    webViewRef = null
                    it.destroy()
                }
            )
        }
    }
}

@SuppressLint("SetJavaScriptEnabled")
@Composable
internal fun ImmersiveBookSourcesStage(onClose: () -> Unit) {
    BackHandler(onBack = onClose)
    val engine = AndroidGlassEngineClient
    Box(Modifier.fillMaxSize().background(Color(0xFF111319))) {
        if (engine.port <= 0 || engine.token.isBlank()) {
            Column(Modifier.align(Alignment.Center).padding(24.dp), horizontalAlignment = Alignment.CenterHorizontally) {
                Text("本机图书引擎尚未启动，请稍后重试", color = Color.White)
                Spacer(Modifier.height(12.dp))
                Button(onClick = onClose) { Text("返回") }
            }
        } else {
            AndroidView(
                modifier = Modifier.fillMaxSize().statusBarsPadding(),
                factory = { context ->
                    WebView(context).apply {
                        settings.javaScriptEnabled = true
                        settings.allowFileAccess = false
                        webViewClient = WebViewClient()
                        val key = java.security.MessageDigest.getInstance("SHA-256")
                            .digest(("glass-books:" + engine.token).toByteArray())
                            .joinToString("") { "%02x".format(it) }
                        loadUrl("http://127.0.0.1:" + engine.port + "/v1/book-ui#" + key)
                    }
                }
            )
        }
        FilledTonalIconButton(
            onClick = onClose,
            shape = CircleShape,
            colors = IconButtonDefaults.filledTonalIconButtonColors(
                containerColor = Color.Black.copy(alpha = 0.5f),
                contentColor = Color.White
            ),
            modifier = Modifier
                .align(Alignment.TopEnd)
                .statusBarsPadding()
                .padding(10.dp)
                .size(36.dp)
        ) {
            Icon(Icons.AutoMirrored.Filled.ArrowBack, "退出书源阅读", modifier = Modifier.size(18.dp))
        }
    }
}
