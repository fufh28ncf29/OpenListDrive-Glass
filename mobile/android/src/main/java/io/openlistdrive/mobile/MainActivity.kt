package io.openlistdrive.mobile

import android.annotation.SuppressLint
import android.content.Intent
import android.graphics.Bitmap
import android.net.Uri
import android.os.Bundle
import android.webkit.*
import androidx.activity.ComponentActivity
import androidx.activity.compose.BackHandler
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.compose.setContent
import androidx.activity.result.contract.ActivityResultContracts
import androidx.core.view.WindowCompat
import androidx.compose.foundation.*
import androidx.compose.foundation.gestures.*
import androidx.compose.ui.geometry.Offset
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.*
import androidx.compose.foundation.lazy.grid.*
import androidx.compose.foundation.pager.HorizontalPager
import androidx.compose.foundation.pager.rememberPagerState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.ArrowBack
import androidx.compose.material.icons.filled.*
import androidx.compose.material.icons.outlined.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.*
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.clipToBounds
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.layout.onSizeChanged
import androidx.compose.ui.unit.IntSize
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.viewinterop.AndroidView
import androidx.lifecycle.Lifecycle
import kotlinx.coroutines.*
import androidx.compose.ui.text.input.PasswordVisualTransformation

class MainActivity : ComponentActivity() {
    private var activeDrive: Drive? = null
    private val incomingUrisState = mutableStateOf<List<Uri>>(emptyList())

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        Diagnostics.init(applicationContext)
        handleIncomingIntent(intent)

        setContent {
            val isDark = isSystemInDarkTheme()
            SideEffect {
                WindowCompat.getInsetsController(window, window.decorView).isAppearanceLightStatusBars = !isDark
                WindowCompat.getInsetsController(window, window.decorView).isAppearanceLightNavigationBars = !isDark
            }
            val scheme = LiquidGlassDesign.colorScheme(isDark)

            MaterialTheme(colorScheme = scheme) {
                Surface(Modifier.fillMaxSize(), color = MaterialTheme.colorScheme.background) {
                    val sharedUris by incomingUrisState
                    AppRoot(
                        sharedUris = sharedUris,
                        onClearShared = { incomingUrisState.value = emptyList() },
                        onDriveReady = { activeDrive = it }
                    )
                }
            }
        }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        handleIncomingIntent(intent)
    }

    private fun handleIncomingIntent(intent: Intent?) {
        if (intent == null) return
        when (intent.action) {
            Intent.ACTION_SEND -> {
                @Suppress("DEPRECATION")
                val uri = intent.getParcelableExtra<Uri>(Intent.EXTRA_STREAM)
                if (uri != null) {
                    Diagnostics.info("ShareIn", "Received ACTION_SEND uri=$uri")
                    incomingUrisState.value = listOf(uri)
                }
            }
            Intent.ACTION_SEND_MULTIPLE -> {
                @Suppress("DEPRECATION")
                val list = intent.getParcelableArrayListExtra<Uri>(Intent.EXTRA_STREAM)
                if (!list.isNullOrEmpty()) {
                    Diagnostics.info("ShareIn", "Received ACTION_SEND_MULTIPLE count=${list.size}")
                    incomingUrisState.value = list
                }
            }
        }
    }

    override fun onStop() {
        super.onStop()
        activeDrive?.let { it.clearMemCache(keepHeaders = PlaybackActivity.hasGallery(it)) }
        if (activeDrive?.isLocal == true) Thread { Core.flush() }.start()
    }
}

// MARK: - Root Session Manager & Adaptive Material 3 Shell

@Composable
private fun AppRoot(
    sharedUris: List<Uri>,
    onClearShared: () -> Unit,
    onDriveReady: (Drive) -> Unit
) {
    val ctx = LocalContext.current
    val scope = rememberCoroutineScope()
    var sites by remember { mutableStateOf(SiteStore.loadSites(ctx)) }
    var activeSiteId by remember { mutableStateOf(SiteStore.activeId(ctx)) }
    var drive by remember { mutableStateOf<Drive?>(null) }
    var connecting by remember { mutableStateOf(true) }
    var errorMsg by remember { mutableStateOf("") }
    var showAddSite by remember { mutableStateOf(false) }

    val activeSite = sites.firstOrNull { it.id == activeSiteId } ?: sites.first()

    fun connect(site: SiteConfig) {
        connecting = true
        errorMsg = ""
        drive = null
        scope.launch {
            try {
                val (d, newToken) = Core.connectSite(ctx, site)
                if (newToken != null) {
                    val updated = sites.map { if (it.id == site.id) it.copy(token = newToken) else it }
                    sites = updated
                    SiteStore.saveSites(ctx, updated)
                }
                drive = d
                onDriveReady(d)
                connecting = false
                Diagnostics.info("Session", "Connected to ${site.name} (isLocal=${site.isLocal})")
            } catch (e: Exception) {
                connecting = false
                errorMsg = e.message ?: "连接失败"
                Diagnostics.error("Session", "Connect failed: $errorMsg")
            }
        }
    }

    LaunchedEffect(activeSiteId) {
        connect(activeSite)
    }

    if (showAddSite) {
        AddRemoteSiteDialog(
            onDismiss = { showAddSite = false },
            onAdd = { name, url, user, pass, tok ->
                val newSite = SiteConfig(
                    id = "remote-${java.util.UUID.randomUUID().toString().take(8)}",
                    name = name.ifBlank { "远程 OpenList" },
                    isLocal = false,
                    baseURL = url.trim().trimEnd('/'),
                    username = user.trim(),
                    password = pass,
                    token = tok.trim()
                )
                val updated = sites + newSite
                sites = updated
                SiteStore.saveSites(ctx, updated)
                activeSiteId = newSite.id
                SiteStore.setActiveId(ctx, newSite.id)
                showAddSite = false
            }
        )
    }

    val currentDrive = drive
    if (currentDrive != null) {
        HomeScaffold(
            drive = currentDrive,
            reconnectLocal = { connect(activeSite) },
            sites = sites,
            activeSiteId = activeSiteId,
            sharedUris = sharedUris,
            onClearShared = onClearShared,
            onSelectSite = { id ->
                activeSiteId = id
                SiteStore.setActiveId(ctx, id)
            },
            onAddSite = { showAddSite = true },
            onImportSites = { incoming ->
                val merged = sites.toMutableList()
                incoming.forEach { imp ->
                    if (imp.isLocal || imp.baseURL.isBlank()) return@forEach
                    val cleanUrl = imp.baseURL.trim().trimEnd('/')
                    val idx = merged.indexOfFirst { !it.isLocal && it.baseURL.trim().trimEnd('/').equals(cleanUrl, ignoreCase = true) }
                    if (idx >= 0) {
                        val old = merged[idx]
                        merged[idx] = old.copy(
                            name = imp.name.ifBlank { old.name },
                            username = imp.username.ifBlank { old.username },
                            password = imp.password.ifEmpty { old.password },
                            token = imp.token.ifEmpty { old.token }
                        )
                    } else {
                        merged.add(imp.copy(id = "remote-${java.util.UUID.randomUUID().toString().take(8)}", isLocal = false, baseURL = cleanUrl))
                    }
                }
                sites = merged
                SiteStore.saveSites(ctx, merged)
            },
            onRemoveSite = { id ->
                if (id != SiteConfig.localDefault.id) {
                    val updated = sites.filterNot { it.id == id }
                    sites = updated
                    SiteStore.saveSites(ctx, updated)
                    if (activeSiteId == id) {
                        val fallback = updated.first().id
                        activeSiteId = fallback
                        SiteStore.setActiveId(ctx, fallback)
                    }
                }
            }
        )
    } else {
        Box(Modifier.fillMaxSize().safeDrawingPadding().padding(24.dp), contentAlignment = Alignment.Center) {
            ElevatedCard(shape = RoundedCornerShape(24.dp), modifier = Modifier.fillMaxWidth()) {
                Column(
                    Modifier.padding(24.dp),
                    horizontalAlignment = Alignment.CenterHorizontally,
                    verticalArrangement = Arrangement.spacedBy(14.dp)
                ) {
                    Icon(
                        if (connecting) Icons.Default.Cloud else Icons.Default.Warning,
                        contentDescription = null,
                        tint = if (connecting) MaterialTheme.colorScheme.primary else Color(0xFFFF9800),
                        modifier = Modifier.size(48.dp)
                    )
                    Text(
                        if (connecting) "正在连接 ${activeSite.name}…" else "连接未就绪",
                        style = MaterialTheme.typography.titleLarge,
                        fontWeight = FontWeight.SemiBold
                    )
                    if (connecting) {
                        CircularProgressIndicator()
                    } else {
                        Text(errorMsg, color = MaterialTheme.colorScheme.onSurfaceVariant, style = MaterialTheme.typography.bodySmall)
                        Button(onClick = { connect(activeSite) }, modifier = Modifier.fillMaxWidth()) {
                            Icon(Icons.Default.Refresh, null, modifier = Modifier.size(18.dp))
                            Spacer(Modifier.width(6.dp))
                            Text("重试连接")
                        }
                        OutlinedButton(onClick = { showAddSite = true }, modifier = Modifier.fillMaxWidth()) {
                            Icon(Icons.Default.Dns, null, modifier = Modifier.size(18.dp))
                            Spacer(Modifier.width(6.dp))
                            Text("连接远程 OpenList 站点")
                        }
                        TextButton(onClick = {
                            val file = Diagnostics.exportReportFile(ctx, "Site=${activeSite.name} | Error=$errorMsg")
                            val tempDrive = Drive(ctx, "http://127.0.0.1:5244", "", "diag", "diag", true)
                            tempDrive.shareFile(ctx, file)
                        }) {
                            Text("导出诊断日志")
                        }
                    }
                }
            }
        }
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun HomeScaffold(
    drive: Drive,
    reconnectLocal: () -> Unit,
    sites: List<SiteConfig>,
    activeSiteId: String,
    sharedUris: List<Uri>,
    onClearShared: () -> Unit,
    onSelectSite: (String) -> Unit,
    onAddSite: () -> Unit,
    onImportSites: (List<SiteConfig>) -> Unit,
    onRemoveSite: (String) -> Unit
) {
    val ctx = LocalContext.current
    val prefs = remember { ctx.getSharedPreferences("drive", 0) }
    val scope = rememberCoroutineScope()

    var albumRoot by remember { mutableStateOf(prefs.getString("source", "").orEmpty()) }
    var thumbBudgetMB by remember { mutableIntStateOf(prefs.getInt("thumbBudgetMB", 256)) }
    var allowFullThumb by remember { mutableStateOf(prefs.getBoolean("fill", true)) }
    var showAdmin by remember { mutableStateOf(false) }

    DisposableEffect(drive) {
        onDispose { drive.index.close() }
    }
    var shareUploadStatus by remember { mutableStateOf<String?>(null) }

    // Incoming shared files upload destination picker
    if (sharedUris.isNotEmpty()) {
        FolderPickerDialog(
            drive = drive,
            title = "上传 ${sharedUris.size} 个分享文件到",
            onDismiss = onClearShared,
            onSelect = { dstDir ->
                val toUpload = sharedUris.toList()
                onClearShared()
                shareUploadStatus = "准备上传 ${toUpload.size} 个文件…"
                scope.launch {
                    var ok = 0
                    for ((i, uri) in toUpload.withIndex()) {
                        shareUploadStatus = "正在上传 (${i + 1}/${toUpload.size})…"
                        runCatching { drive.uploadUri(ctx, uri, dstDir) {} }
                            .onSuccess { ok++ }
                            .onFailure { Diagnostics.error("ShareIn", "Upload failed: ${it.message}") }
                    }
                    shareUploadStatus = if (ok > 0) "已成功上传 $ok 个文件到 $dstDir" else "上传失败，请检查权限或存储"
                    delay(2600)
                    shareUploadStatus = null
                }
            }
        )
    }

    if (showAdmin) {
        AdminScreen(
            drive = drive,
            onClose = {
                scope.launch {
                    withContext(Dispatchers.IO) {
                        drive.invalidateListings(clear = true)
                        Core.flush()
                    }
                    showAdmin = false
                    if (drive.isLocal) reconnectLocal()
                }
            }
        )
        return
    }

    val audioController = remember(ctx) { AndroidAudioController(ctx.applicationContext) }
    DisposableEffect(audioController) {
        onDispose { audioController.stopAndClose() }
    }

    var showNativeSettings by remember { mutableStateOf(false) }

    if (showNativeSettings) {
        Scaffold(
            topBar = {
                TopAppBar(
                    title = { Text("本机设置与配置互导") },
                    navigationIcon = {
                        IconButton(onClick = { showNativeSettings = false }) {
                            Icon(Icons.AutoMirrored.Filled.ArrowBack, contentDescription = "返回统一界面")
                        }
                    }
                )
            }
        ) { pad ->
            Box(Modifier.fillMaxSize().padding(pad)) {
                SettingsScreen(
                    drive = drive,
                    sites = sites,
                    activeSiteId = activeSiteId,
                    albumRoot = albumRoot,
                    thumbBudgetMB = thumbBudgetMB,
                    allowFullThumb = allowFullThumb,
                    audioController = audioController,
                    onSelectSite = onSelectSite,
                    onAddSite = onAddSite,
                    onImportSites = onImportSites,
                    onRemoveSite = onRemoveSite,
                    onUpdateAlbumRoot = { dir ->
                        albumRoot = dir
                        prefs.edit().putString("source", dir).apply()
                    },
                    onOpenAdmin = { showAdmin = true },
                    onChangeBudget = { thumbBudgetMB = it; prefs.edit().putInt("thumbBudgetMB", it).apply() },
                    onToggleFull = { allowFullThumb = it; prefs.edit().putBoolean("fill", it).apply() }
                )
            }
        }
        return
    }

    Box(Modifier.fillMaxSize()) {
        Column(Modifier.fillMaxSize()) {
            Box(Modifier.weight(1f).fillMaxWidth()) {
                AndroidUnifiedShellScreen(
                    drive = drive,
                    sites = sites,
                    activeSiteId = activeSiteId,
                    audioController = audioController,
                    onSelectSite = onSelectSite,
                    onAddSite = onAddSite,
                    onReconnectLocal = reconnectLocal,
                    onOpenNativeSettings = { showNativeSettings = true }
                )
            }
            AndroidLiquidGlassMiniPlayer(controller = audioController)
        }

        shareUploadStatus?.let { status ->
            Surface(
                shape = RoundedCornerShape(999.dp),
                tonalElevation = 6.dp,
                shadowElevation = 6.dp,
                modifier = Modifier.align(Alignment.BottomCenter).padding(bottom = 16.dp)
            ) {
                Row(Modifier.padding(horizontal = 18.dp, vertical = 10.dp), verticalAlignment = Alignment.CenterVertically) {
                    CircularProgressIndicator(Modifier.size(16.dp), strokeWidth = 2.dp)
                    Spacer(Modifier.width(10.dp))
                    Text(status, style = MaterialTheme.typography.labelMedium)
                }
            }
        }
    }
}

internal class Gallery(val local: List<Entry>? = null, val slots: LongArray = LongArray(0),
                       val motions: Map<String, Entry> = emptyMap()) {
    val size get() = local?.size ?: slots.size
    @Composable fun at(drive: Drive, idx: Int): Entry? {
        if (local != null) return local.getOrNull(idx)
        val pos = slots.getOrNull(idx) ?: return null
        return key(drive, pos) {
            val entry by produceState<Entry?>(null, drive, pos) {
                try { value = drive.index.media(pos) }
                catch (e: CancellationException) { throw e }
                catch (_: Exception) { Diagnostics.warn("Index", "Cannot decode album page") }
            }
            entry
        }
    }
}

// MARK: - OneDrive-Style Photo Viewer (HorizontalPager + Pinch Zoom + Bottom Filmstrip + Top Actions)

@Composable
internal fun PhotoPagerOverlay(
    drive: Drive,
    items: Gallery,
    initialIndex: Int,
    allowFull: Boolean,
    budgetMB: Int,
    onClose: () -> Unit
) {
    val ctx = LocalContext.current
    val scope = rememberCoroutineScope()
    val pagerState = rememberPagerState(initialPage = initialIndex.coerceIn(0, maxOf(0, items.size - 1))) { items.size }
    val stripState = rememberLazyListState()
    var showInfo by remember { mutableStateOf(false) }
    var statusMsg by remember { mutableStateOf<String?>(null) }

    val current = items.at(drive, pagerState.currentPage)
    val motion = key(current?.key) {
        val candidate by produceState<Entry?>(null, current, drive) {
            if (current?.photo == true) {
                value = items.motions[current.motionKey] ?: runCatching { drive.index.motionFor(current) }.getOrNull()
            }
        }
        candidate
    }
    var playingMotion by remember(current?.key) { mutableStateOf(false) }
    BackHandler(enabled = playingMotion) { playingMotion = false }
    val wide = LocalPlayerWide.current && (current?.video == true || playingMotion)

    LaunchedEffect(pagerState.currentPage) {
        stripState.animateScrollToItem(pagerState.currentPage)
    }

    Column(Modifier.fillMaxSize().background(Color.Black).then(if (wide) Modifier else Modifier.safeDrawingPadding())) {
        // Uniform Top Header Bar
        if (!wide) Row(
            Modifier.fillMaxWidth().height(52.dp).padding(horizontal = 8.dp),
            verticalAlignment = Alignment.CenterVertically
        ) {
            IconButton(onClick = onClose, modifier = Modifier.size(40.dp)) {
                Icon(Icons.Default.Close, "关闭", tint = Color.White)
            }
            Column(Modifier.weight(1f), horizontalAlignment = Alignment.CenterHorizontally) {
                Text(current?.day.orEmpty(), color = Color.White, style = MaterialTheme.typography.titleSmall, fontWeight = FontWeight.SemiBold)
                Text("${pagerState.currentPage + 1} / ${items.size}", color = Color.White.copy(alpha = 0.65f), style = MaterialTheme.typography.labelSmall)
            }
            if (motion != null) {
                TextButton(onClick = { playingMotion = !playingMotion }) {
                    Text(if (playingMotion) "静态" else "实况", color = if (playingMotion) Color.Yellow else Color.White)
                }
            }
            IconButton(onClick = {
                val cur = current ?: return@IconButton
                statusMsg = "正在下载…"
                scope.launch {
                    runCatching { drive.downloadToFile(cur) {} }
                        .onSuccess { file -> statusMsg = null; drive.shareFile(ctx, file) }
                        .onFailure { statusMsg = "下载失败：${it.message}" }
                }
            }, modifier = Modifier.size(40.dp)) {
                Icon(Icons.Default.Download, "下载/分享", tint = Color.White)
            }
            IconButton(onClick = { showInfo = true }, modifier = Modifier.size(40.dp)) {
                Icon(Icons.Default.Info, "详情", tint = Color.White)
            }
        }

        // Swipeable Stage
        Box(Modifier.weight(1f).fillMaxWidth(), contentAlignment = Alignment.Center) {
            HorizontalPager(state = pagerState, key = { it }, modifier = Modifier.fillMaxSize()) { idx ->
                val e = items.at(drive, idx) ?: return@HorizontalPager
                val active = pagerState.settledPage == idx
                if (active && playingMotion && motion != null && e.key == current?.key) {
                    VideoPlayerStage(drive, motion, { playingMotion = false })
                } else if (e.video) {
                    if (active) VideoPlayerStage(drive, e, onClose)
                    else Box(Modifier.fillMaxSize(), contentAlignment = Alignment.Center) {
                        Icon(Icons.Default.PlayCircleOutline, "视频", tint = Color.White, modifier = Modifier.size(48.dp))
                    }
                } else {
                    var scale by remember(e.path, active) { mutableFloatStateOf(1f) }
                    var offset by remember(e.path, active) { mutableStateOf(Offset.Zero) }
                    var viewport by remember { mutableStateOf(IntSize.Zero) }
                    val transform = rememberTransformableState { zoom, pan, _ ->
                        scale = (scale * zoom).coerceIn(1f, 5f)
                        if (scale <= 1.01f) { scale = 1f; offset = Offset.Zero }
                        else {
                            val dx = viewport.width * (scale - 1f) / 2
                            val dy = viewport.height * (scale - 1f) / 2
                            offset = Offset((offset.x + pan.x).coerceIn(-dx, dx), (offset.y + pan.y).coerceIn(-dy, dy))
                        }
                    }
                    Box(
                        Modifier.fillMaxSize().clipToBounds().onSizeChanged { viewport = it }
                            .pointerInput(e.path, active) {
                                detectTapGestures(onDoubleTap = {
                                    scale = if (scale > 1f) 1f else 2.5f
                                    offset = Offset.Zero
                                })
                            }
                            .transformable(state = transform, canPan = { scale > 1f }),
                        contentAlignment = Alignment.Center
                    ) {
                        Box(Modifier.fillMaxSize().graphicsLayer {
                            scaleX = scale
                            scaleY = scale
                            val dx = size.width * (scale - 1) / 2
                            val dy = size.height * (scale - 1) / 2
                            translationX = offset.x.coerceIn(-dx, dx)
                            translationY = offset.y.coerceIn(-dy, dy)
                        }) {
                            ThumbImage(drive, e, allowFull = active, budgetMB = budgetMB, large = active, contentScale = ContentScale.Fit)
                        }
                    }
                }
            }
            statusMsg?.let { msg ->
                Surface(shape = RoundedCornerShape(999.dp), color = Color.White.copy(alpha = 0.18f), modifier = Modifier.align(Alignment.BottomCenter).padding(12.dp)) {
                    Text(msg, color = Color.White, modifier = Modifier.padding(horizontal = 14.dp, vertical = 6.dp), style = MaterialTheme.typography.labelMedium)
                }
            }
        }

        // OneDrive-style Bottom Scrollable Thumbnail Filmstrip
        if (!wide && items.size > 1) {
            LazyRow(
                state = stripState,
                contentPadding = PaddingValues(horizontal = 12.dp, vertical = 8.dp),
                horizontalArrangement = Arrangement.spacedBy(4.dp),
                modifier = Modifier.fillMaxWidth().height(68.dp).background(Color.Black)
            ) {
                items(count = items.size, key = { it }) { idx ->
                    val e = items.at(drive, idx)
                    val selected = idx == pagerState.currentPage
                    Box(
                        Modifier.size(width = if (selected) 52.dp else 44.dp, height = 48.dp)
                            .clip(RoundedCornerShape(6.dp))
                            .border(if (selected) 2.dp else 0.dp, Color.White, RoundedCornerShape(6.dp))
                            .clickable { scope.launch { pagerState.scrollToPage(idx) } }
                    ) {
                        if (e == null) Spacer(Modifier.fillMaxSize())
                        else if (e.photo) ThumbImage(drive, e, allowFull = allowFull, budgetMB = budgetMB)
                        else Box(Modifier.fillMaxSize().background(Color(0xFF281F3D)), contentAlignment = Alignment.Center) {
                            Icon(Icons.Default.PlayArrow, null, tint = Color.White, modifier = Modifier.size(16.dp))
                        }
                    }
                }
            }
        }
    }

    if (showInfo && current != null) {
        var exif by remember(current.path) { mutableStateOf<ExifMeta?>(null) }
        LaunchedEffect(current.path) { exif = drive.fetchExif(current) }
        AlertDialog(
            onDismissRequest = { showInfo = false },
            title = { Text("文件详细信息") },
            text = {
                Column(verticalArrangement = Arrangement.spacedBy(6.dp)) {
                    Text("名称：${current.name}", style = MaterialTheme.typography.bodySmall)
                    Text("大小：${formatBytes(current.size)}", style = MaterialTheme.typography.bodySmall)
                    Text("日期：${current.day}", style = MaterialTheme.typography.bodySmall)
                    Text("路径：${current.path}", style = MaterialTheme.typography.bodySmall)
                    exif?.let { ex ->
                        if (ex.width > 0) Text("分辨率：${ex.width} × ${ex.height}", style = MaterialTheme.typography.bodySmall)
                        if (ex.camera.isNotBlank()) Text("相机：${ex.camera}", style = MaterialTheme.typography.bodySmall)
                        if (ex.exposure.isNotBlank()) Text("参数：${ex.exposure}", style = MaterialTheme.typography.bodySmall)
                        if (ex.gpsLat != null && ex.gpsLon != null) Text("GPS：${"%.5f".format(ex.gpsLat)}, ${"%.5f".format(ex.gpsLon)}", style = MaterialTheme.typography.bodySmall)
                    }
                }
            },
            confirmButton = { TextButton(onClick = { showInfo = false }) { Text("完成") } }
        )
    }
}

// MARK: - Non-Overlapping Video Player

@Composable
internal fun VideoPlayerOverlay(drive: Drive, entry: Entry, onClose: () -> Unit) {
    val ctx = LocalContext.current
    val scope = rememberCoroutineScope()
    var msg by remember { mutableStateOf<String?>(null) }
    val wide = LocalPlayerWide.current
    Column(Modifier.fillMaxSize().background(Color.Black).then(if (wide) Modifier else Modifier.safeDrawingPadding())) {
        if (!wide) Row(
            Modifier.fillMaxWidth().height(52.dp).padding(horizontal = 8.dp),
            verticalAlignment = Alignment.CenterVertically
        ) {
            IconButton(onClick = onClose, modifier = Modifier.size(40.dp)) {
                Icon(Icons.Default.Close, "关闭", tint = Color.White)
            }
            Column(Modifier.weight(1f).padding(horizontal = 6.dp)) {
                Text(entry.name, color = Color.White, maxLines = 1, overflow = TextOverflow.Ellipsis, style = MaterialTheme.typography.bodyMedium, fontWeight = FontWeight.Medium)
                Text(formatBytes(entry.size), color = Color.White.copy(alpha = 0.65f), style = MaterialTheme.typography.labelSmall)
            }
            IconButton(onClick = {
                msg = "正在下载…"
                scope.launch {
                    runCatching { drive.downloadToFile(entry) {} }
                        .onSuccess { f -> msg = null; drive.shareFile(ctx, f) }
                        .onFailure { msg = "下载失败：${it.message}" }
                }
            }, modifier = Modifier.size(40.dp)) {
                Icon(Icons.Default.Download, "下载/分享", tint = Color.White)
            }
        }
        Box(Modifier.weight(1f).fillMaxWidth(), contentAlignment = Alignment.Center) {
            VideoPlayerStage(drive, entry, onClose)
            msg?.let {
                Surface(shape = RoundedCornerShape(999.dp), color = Color.White.copy(alpha = 0.2f), modifier = Modifier.align(Alignment.BottomCenter).padding(16.dp)) {
                    Text(it, color = Color.White, modifier = Modifier.padding(horizontal = 14.dp, vertical = 6.dp))
                }
            }
        }
    }
}

// MARK: - Settings, Storage Breakdown & Diagnostics Export

@Composable
private fun SettingsScreen(
    drive: Drive,
    sites: List<SiteConfig>,
    activeSiteId: String,
    albumRoot: String,
    thumbBudgetMB: Int,
    allowFullThumb: Boolean,
    audioController: AndroidAudioController,
    onSelectSite: (String) -> Unit,
    onAddSite: () -> Unit,
    onImportSites: (List<SiteConfig>) -> Unit,
    onRemoveSite: (String) -> Unit,
    onUpdateAlbumRoot: (String) -> Unit,
    onOpenAdmin: () -> Unit,
    onChangeBudget: (Int) -> Unit,
    onToggleFull: (Boolean) -> Unit
) {
    val ctx = LocalContext.current
    val scope = rememberCoroutineScope()
    var thumbBytes by remember { mutableLongStateOf(drive.thumbCacheBytes()) }
    fun indexBytes() = drive.index.databaseName?.let { ctx.getDatabasePath(it).length() } ?: 0L
    var indexSize by remember(drive) { mutableLongStateOf(indexBytes()) }
    var dlBytes by remember { mutableLongStateOf(drive.downloadsCacheBytes()) }
    val coreBytes = remember { drive.coreDataBytes() }
    var toast by remember { mutableStateOf<String?>(null) }

    val importConfigLauncher = rememberLauncherForActivityResult(ActivityResultContracts.OpenDocument()) { uri ->
        if (uri == null) return@rememberLauncherForActivityResult
        scope.launch {
            toast = "正在解析并导入跨端配置…"
            val resultMsg = withContext(Dispatchers.IO) {
                runCatching {
                    val raw = ctx.contentResolver.openInputStream(uri)?.bufferedReader(Charsets.UTF_8)?.use { it.readText() }
                        ?: error("无法读取配置文件")
                    val root = org.json.JSONObject(raw)
                    var siteCount = 0
                    var scopeCount = 0

                    // 1. Remote sites
                    val incomingSites = mutableListOf<SiteConfig>()
                    val sitesArr = root.optJSONArray("sites")
                    if (sitesArr != null) {
                        for (i in 0 until sitesArr.length()) {
                            val o = sitesArr.optJSONObject(i) ?: continue
                            val isLocal = o.optBoolean("is_local", false)
                            val baseUrl = o.optString("base_url").trim().trimEnd('/')
                            if (isLocal || baseUrl.isEmpty()) continue
                            incomingSites.add(
                                SiteConfig(
                                    id = o.optString("id").ifBlank { "remote-${java.util.UUID.randomUUID().toString().take(8)}" },
                                    name = o.optString("name").ifBlank { "远程 OpenList" },
                                    isLocal = false,
                                    baseURL = baseUrl,
                                    username = o.optString("username", "admin"),
                                    password = o.optString("password", ""),
                                    token = o.optString("token", "")
                                )
                            )
                            siteCount++
                        }
                    }

                    // 2. Scopes (Cinema / Music / Books)
                    val allScopeObjs = mutableListOf<org.json.JSONObject>()
                    root.optJSONArray("scopes")?.let { arr ->
                        for (i in 0 until arr.length()) arr.optJSONObject(i)?.let { allScopeObjs.add(it) }
                    }
                    root.optJSONObject("engine_data")?.optJSONArray("scopes")?.let { arr ->
                        for (i in 0 until arr.length()) arr.optJSONObject(i)?.let { allScopeObjs.add(it) }
                    }
                    fun mergeScopesInto(prefName: String, allowedKinds: Set<String>): Int {
                        val sp = ctx.getSharedPreferences(prefName, android.content.Context.MODE_PRIVATE)
                        val key = "scopes_${drive.siteId}"
                        val existingArr = runCatching { org.json.JSONArray(sp.getString(key, "[]") ?: "[]") }.getOrDefault(org.json.JSONArray())
                        val seen = mutableSetOf<String>()
                        val merged = org.json.JSONArray()
                        for (i in 0 until existingArr.length()) {
                            val o = existingArr.optJSONObject(i) ?: continue
                            val p = o.optString("rootPath").trim()
                            val k = o.optString("kind").trim()
                            if (p.isNotEmpty() && k.isNotEmpty() && seen.add("$k|$p")) merged.put(o)
                        }
                        var added = 0
                        allScopeObjs.forEach { o ->
                            val k = o.optString("kind").trim()
                            var p = o.optString("root_path").ifBlank { o.optString("rootPath") }.trim()
                            if (p.isNotEmpty() && !p.startsWith("/")) p = "/$p"
                            if (p.length > 1) p = p.trimEnd('/')
                            if (k in allowedKinds && p.isNotEmpty() && seen.add("$k|$p")) {
                                merged.put(org.json.JSONObject().put("rootPath", p).put("kind", k))
                                added++
                            }
                        }
                        if (added > 0) sp.edit().putString(key, merged.toString()).apply()
                        return added
                    }
                    scopeCount += mergeScopesInto("android_cinema_v2", setOf("movie", "tv", "anime", "video_personal"))
                    scopeCount += mergeScopesInto("android_music_v2", setOf("music"))
                    scopeCount += mergeScopesInto("android_books_v1", setOf("books"))

                    // 3. Scraper TMDB Key
                    root.optJSONObject("scraper")?.let { sc ->
                        val key = sc.optString("tmdb_api_key").trim()
                        if (key.isNotEmpty()) {
                            ctx.getSharedPreferences("android_cinema_v2", android.content.Context.MODE_PRIVATE)
                                .edit().putString("tmdbKey", key).apply()
                        }
                    }

                    // 4. Photos album root
                    var newAlbumRoot = ""
                    root.optJSONObject("photos")?.let { ph ->
                        newAlbumRoot = ph.optString("album_root").trim()
                        if (newAlbumRoot.isEmpty()) {
                            val srcs = ph.optJSONArray("sources")
                            if (srcs != null && srcs.length() > 0) {
                                newAlbumRoot = srcs.optJSONObject(0)?.optString("remote_path").orEmpty().trim()
                            }
                        }
                    }

                    // 5. Music LRCLIB toggle
                    val lrclibOpt = root.optJSONObject("music")?.let { m ->
                        if (m.has("lrclib_enabled")) m.optBoolean("lrclib_enabled", true) else null
                    }

                    // 6. Forward unified engine_data to local engine-go
                    val engPort = AndroidGlassEngineClient.port
                    val engToken = AndroidGlassEngineClient.token
                    if (engPort > 0) {
                        runCatching {
                            val reqBody = org.json.JSONObject().put("target_site_id", drive.siteId)
                            root.optJSONObject("engine_data")?.let { reqBody.put("engine_data", it) }
                            root.optJSONArray("scopes")?.let { reqBody.put("scopes", it) }
                            val conn = (java.net.URL("http://127.0.0.1:$engPort/v1/config/import").openConnection() as java.net.HttpURLConnection).apply {
                                requestMethod = "POST"
                                connectTimeout = 4000
                                readTimeout = 6000
                                doOutput = true
                                setRequestProperty("Content-Type", "application/json")
                                if (engToken.isNotBlank()) setRequestProperty("Authorization", "Bearer $engToken")
                            }
                            conn.outputStream.use { it.write(reqBody.toString().toByteArray(Charsets.UTF_8)) }
                            conn.responseCode
                            conn.disconnect()
                        }
                    }

                    withContext(Dispatchers.Main) {
                        if (incomingSites.isNotEmpty()) onImportSites(incomingSites)
                        if (newAlbumRoot.isNotEmpty()) onUpdateAlbumRoot(newAlbumRoot)
                        if (lrclibOpt != null) audioController.lrclibEnabled = lrclibOpt
                    }
                    "导入完成：远程站点 $siteCount 个、中心目录 $scopeCount 个（已同步刮削、相册、歌词与统一引擎数据）"
                }.getOrElse { "导入失败：${it.message}" }
            }
            toast = resultMsg
        }
    }

    Column(Modifier.fillMaxSize()) {
        Surface(color = MaterialTheme.colorScheme.surface, tonalElevation = 2.dp) {
            Row(Modifier.fillMaxWidth().height(56.dp).padding(horizontal = 16.dp), verticalAlignment = Alignment.CenterVertically) {
                Text("设置", style = MaterialTheme.typography.titleMedium, fontWeight = FontWeight.SemiBold)
                Spacer(Modifier.weight(1f))
                Text("v${BuildConfig.VERSION_NAME} · b${BuildConfig.VERSION_CODE}", style = MaterialTheme.typography.labelMedium)
            }
        }
        Column(
            Modifier.fillMaxSize().verticalScroll(rememberScrollState()).padding(14.dp),
            verticalArrangement = Arrangement.spacedBy(12.dp)
        ) {
            ElevatedCard(shape = RoundedCornerShape(18.dp), modifier = Modifier.fillMaxWidth()) {
                Column(Modifier.padding(14.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                    Text("OpenList 站点管理", style = MaterialTheme.typography.titleSmall, fontWeight = FontWeight.SemiBold)
                    sites.forEach { s ->
                        Row(
                            Modifier.fillMaxWidth().clip(RoundedCornerShape(12.dp))
                                .clickable { onSelectSite(s.id) }
                                .padding(vertical = 8.dp, horizontal = 6.dp),
                            verticalAlignment = Alignment.CenterVertically
                        ) {
                            Icon(if (s.isLocal) Icons.Default.PhoneAndroid else Icons.Default.Dns, null, tint = if (s.id == activeSiteId) MaterialTheme.colorScheme.primary else MaterialTheme.colorScheme.onSurfaceVariant)
                            Spacer(Modifier.width(10.dp))
                            Column(Modifier.weight(1f)) {
                                Text(s.name, fontWeight = FontWeight.Medium)
                                Text(if (s.isLocal) "本机内置 OpenList v4.2.10" else s.baseURL, style = MaterialTheme.typography.labelSmall, color = MaterialTheme.colorScheme.onSurfaceVariant, maxLines = 1, overflow = TextOverflow.Ellipsis)
                            }
                            if (s.id == activeSiteId) Icon(Icons.Default.CheckCircle, null, tint = Color(0xFF4CAF50))
                            if (!s.isLocal) {
                                IconButton(onClick = { onRemoveSite(s.id) }, modifier = Modifier.size(32.dp)) {
                                    Icon(Icons.Default.DeleteOutline, "删除", modifier = Modifier.size(18.dp))
                                }
                            }
                        }
                    }
                    Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        OutlinedButton(onClick = onAddSite, modifier = Modifier.weight(1f)) { Text("添加远程站点") }
                        if (drive.isLocal) Button(onClick = onOpenAdmin, modifier = Modifier.weight(1f)) { Text("管理存储/Crypt") }
                    }
                }
            }

            ElevatedCard(shape = RoundedCornerShape(18.dp), modifier = Modifier.fillMaxWidth()) {
                Column(Modifier.padding(14.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                    Text("时光相册与缓存", style = MaterialTheme.typography.titleSmall, fontWeight = FontWeight.SemiBold)
                    Text("相册目录：${albumRoot.ifEmpty { "未设置" }}", style = MaterialTheme.typography.bodySmall)
                    Row(verticalAlignment = Alignment.CenterVertically) {
                        Text("允许无缩略图时补载小图 (≤12MB)", Modifier.weight(1f), style = MaterialTheme.typography.bodySmall)
                        Switch(checked = allowFullThumb, onCheckedChange = onToggleFull)
                    }
                    Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        listOf(128, 256, 512).forEach { mb ->
                            FilterChip(selected = thumbBudgetMB == mb, onClick = { onChangeBudget(mb) }, label = { Text("${mb}MB") })
                        }
                    }
                }
            }

            ElevatedCard(shape = RoundedCornerShape(18.dp), modifier = Modifier.fillMaxWidth()) {
                Column(Modifier.padding(14.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
                    Text("本地存储占用", style = MaterialTheme.typography.titleSmall, fontWeight = FontWeight.SemiBold)
                    Text("本机索引：${formatBytes(indexSize)} / 256 MiB", style = MaterialTheme.typography.bodySmall)
                    Text("缩略图缓存：${formatBytes(thumbBytes)}", style = MaterialTheme.typography.bodySmall)
                    Text("临时下载文件：${formatBytes(dlBytes)}", style = MaterialTheme.typography.bodySmall)
                    TextButton(onClick = {
                        scope.launch {
                            val done = withContext(Dispatchers.IO) { drive.invalidateListings(clear = true) }
                            indexSize = indexBytes()
                            toast = if (done) "已清理当前站点目录与相册索引" else "索引清理失败，请重试"
                        }
                    }) { Text("清理当前站点目录与相册索引") }
                    Text("本机内核数据：${formatBytes(coreBytes)}", style = MaterialTheme.typography.bodySmall)
                    Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        OutlinedButton(onClick = { drive.clearDiskThumbCache(); thumbBytes = drive.thumbCacheBytes(); toast = "已清理缩略图缓存" }, modifier = Modifier.weight(1f)) { Text("清缩略图") }
                        OutlinedButton(onClick = { drive.clearDownloadsCache(); dlBytes = drive.downloadsCacheBytes(); toast = "已清理临时下载" }, modifier = Modifier.weight(1f)) { Text("清下载") }
                    }
                }
            }

            ElevatedCard(shape = RoundedCornerShape(18.dp), modifier = Modifier.fillMaxWidth()) {
                Column(Modifier.padding(14.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                    Text("跨端配置导出与导入（四端通用）", style = MaterialTheme.typography.titleSmall, fontWeight = FontWeight.SemiBold)
                    Text(
                        "导出一份标准 JSON 配置文件（包含远程站点与凭据、三大中心目录、TMDB 刮削密钥、时光相册目录、歌词开关及统一引擎收藏/跳过片头片尾/歌单/在线书源），任意一端导出后均可直接导入其余三端。",
                        style = MaterialTheme.typography.labelSmall,
                        color = MaterialTheme.colorScheme.onSurfaceVariant
                    )
                    Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        Button(
                            onClick = {
                                scope.launch {
                                    toast = "正在生成四端通用配置文件…"
                                    val exportedFile = withContext(Dispatchers.IO) {
                                        runCatching {
                                            val root = org.json.JSONObject()
                                                .put("schema_version", 1)
                                                .put("format", "openlistdrive_glass_config")
                                                .put("exported_at", java.text.SimpleDateFormat("yyyy-MM-dd'T'HH:mm:ss'Z'", java.util.Locale.US).apply {
                                                    timeZone = java.util.TimeZone.getTimeZone("UTC")
                                                }.format(java.util.Date()))
                                                .put("source_platform", "android")

                                            val sitesArr = org.json.JSONArray()
                                            sites.forEach { s ->
                                                sitesArr.put(
                                                    org.json.JSONObject()
                                                        .put("id", s.id)
                                                        .put("name", s.name)
                                                        .put("kind", if (s.isLocal) "local_openlist" else "remote_openlist")
                                                        .put("is_local", s.isLocal)
                                                        .put("base_url", s.baseURL)
                                                        .put("username", s.username)
                                                        .put("password", s.password)
                                                        .put("token", s.token)
                                                        .put("root_path", "/")
                                                )
                                            }
                                            root.put("sites", sitesArr)

                                            val scopesArr = org.json.JSONArray()
                                            listOf("android_cinema_v2", "android_music_v2", "android_books_v1").forEach { prefName ->
                                                val sp = ctx.getSharedPreferences(prefName, android.content.Context.MODE_PRIVATE)
                                                val arr = runCatching { org.json.JSONArray(sp.getString("scopes_${drive.siteId}", "[]") ?: "[]") }.getOrDefault(org.json.JSONArray())
                                                for (i in 0 until arr.length()) {
                                                    val o = arr.optJSONObject(i) ?: continue
                                                    val rp = o.optString("rootPath").trim()
                                                    val k = o.optString("kind").trim()
                                                    if (rp.isNotEmpty() && k.isNotEmpty()) {
                                                        scopesArr.put(
                                                            org.json.JSONObject()
                                                                .put("site_id", drive.siteId)
                                                                .put("root_path", rp)
                                                                .put("kind", k)
                                                                .put("writeback_nfo", k in setOf("movie", "tv", "anime"))
                                                                .put("label", rp.substringAfterLast('/').ifEmpty { "/" })
                                                        )
                                                    }
                                                }
                                            }
                                            root.put("scopes", scopesArr)

                                            val tmdbKey = ctx.getSharedPreferences("android_cinema_v2", android.content.Context.MODE_PRIVATE)
                                                .getString("tmdbKey", "").orEmpty()
                                            root.put("scraper", org.json.JSONObject()
                                                .put("tmdb_api_key", tmdbKey)
                                                .put("tmdb_api_base", "https://api.themoviedb.org/3")
                                                .put("bangumi_api_base", "https://api.bgm.tv")
                                                .put("default_writeback", true))

                                            val photoSrcs = org.json.JSONArray()
                                            if (albumRoot.isNotBlank()) {
                                                photoSrcs.put(org.json.JSONObject()
                                                    .put("remote_path", albumRoot)
                                                    .put("title", albumRoot.substringAfterLast('/').ifEmpty { "时光相册" }))
                                            }
                                            root.put("photos", org.json.JSONObject()
                                                .put("album_root", albumRoot)
                                                .put("sources", photoSrcs))

                                            root.put("music", org.json.JSONObject()
                                                .put("lrclib_enabled", audioController.lrclibEnabled))

                                            val engPort = AndroidGlassEngineClient.port
                                            val engToken = AndroidGlassEngineClient.token
                                            if (engPort > 0) {
                                                runCatching {
                                                    val conn = (java.net.URL("http://127.0.0.1:$engPort/v1/config/export").openConnection() as java.net.HttpURLConnection).apply {
                                                        requestMethod = "GET"
                                                        connectTimeout = 4000
                                                        readTimeout = 6000
                                                        if (engToken.isNotBlank()) setRequestProperty("Authorization", "Bearer $engToken")
                                                    }
                                                    if (conn.responseCode in 200..299) {
                                                        val txt = conn.inputStream.bufferedReader(Charsets.UTF_8).use { it.readText() }
                                                        root.put("engine_data", org.json.JSONObject(txt))
                                                    }
                                                    conn.disconnect()
                                                }
                                            }

                                            val outFile = java.io.File(ctx.cacheDir, "OpenListDrive-Glass-Config.json")
                                            outFile.writeText(root.toString(2), Charsets.UTF_8)
                                            outFile
                                        }.getOrNull()
                                    }
                                    if (exportedFile != null) {
                                        drive.shareFile(ctx, exportedFile)
                                        toast = "已生成配置文件，可通过系统面板保存或分享至其他设备"
                                    } else {
                                        toast = "导出配置文件失败"
                                    }
                                }
                            },
                            modifier = Modifier.weight(1f)
                        ) {
                            Icon(Icons.Default.UploadFile, null, modifier = Modifier.size(18.dp))
                            Spacer(Modifier.width(6.dp))
                            Text("导出配置 (.json)")
                        }
                        OutlinedButton(
                            onClick = { importConfigLauncher.launch(arrayOf("application/json", "text/*", "*/*")) },
                            modifier = Modifier.weight(1f)
                        ) {
                            Icon(Icons.Default.Download, null, modifier = Modifier.size(18.dp))
                            Spacer(Modifier.width(6.dp))
                            Text("导入配置 (.json)")
                        }
                    }
                }
            }

            ElevatedCard(shape = RoundedCornerShape(18.dp), modifier = Modifier.fillMaxWidth()) {
                Column(Modifier.padding(14.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                    Text("详细调试日志与诊断导出", style = MaterialTheme.typography.titleSmall, fontWeight = FontWeight.SemiBold)
                    var verboseLogs by remember { mutableStateOf(Diagnostics.verboseEnabled) }
                    var showLiveLogs by remember { mutableStateOf(false) }
                    Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                        Column(Modifier.weight(1f)) {
                            Text("详细调试日志（Verbose）", style = MaterialTheme.typography.bodyMedium)
                            Text("记录目录扫描、缩略图来源、播放器与 Go 引擎请求（自动脱敏）", style = MaterialTheme.typography.labelSmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
                        }
                        Switch(checked = verboseLogs, onCheckedChange = {
                            verboseLogs = it
                            Diagnostics.setVerbose(ctx, it)
                        })
                    }
                    if (Diagnostics.previousCrashSummary != null) {
                        Text("检测到上次异常退出记录，可立即导出分析报告。", color = Color(0xFFFF9800), style = MaterialTheme.typography.bodySmall)
                    }
                    Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        OutlinedButton(onClick = { showLiveLogs = true }, modifier = Modifier.weight(1f)) {
                            Icon(Icons.Default.Article, null, modifier = Modifier.size(18.dp))
                            Spacer(Modifier.width(6.dp))
                            Text("查看实时日志")
                        }
                        Button(onClick = {
                            val file = Diagnostics.exportReportFile(ctx, "ActiveSite=${drive.siteName}\nAlbumRoot=$albumRoot\nThumbBudgetMB=$thumbBudgetMB")
                            drive.shareFile(ctx, file)
                        }, modifier = Modifier.weight(1f)) {
                            Icon(Icons.Default.Share, null, modifier = Modifier.size(18.dp))
                            Spacer(Modifier.width(6.dp))
                            Text("导出诊断包")
                        }
                    }
                    if (showLiveLogs) {
                        val lines = remember(showLiveLogs) { Diagnostics.recentLines(250) }
                        AlertDialog(
                            onDismissRequest = { showLiveLogs = false },
                            title = { Text("实时运行与调试日志（最近 ${lines.size} 条）") },
                            text = {
                                LazyColumn(Modifier.heightIn(max = 380.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) {
                                    items(lines) { ln ->
                                        Text(ln, fontSize = 11.sp, lineHeight = 14.sp, color = MaterialTheme.colorScheme.onSurfaceVariant)
                                    }
                                }
                            },
                            confirmButton = {
                                Button(onClick = {
                                    showLiveLogs = false
                                    val file = Diagnostics.exportReportFile(ctx, "ActiveSite=${drive.siteName}\nAlbumRoot=$albumRoot\nThumbBudgetMB=$thumbBudgetMB")
                                    drive.shareFile(ctx, file)
                                }) { Text("导出完整包") }
                            },
                            dismissButton = { TextButton(onClick = { showLiveLogs = false }) { Text("关闭") } }
                        )
                    }
                }
            }

            toast?.let { Text(it, style = MaterialTheme.typography.labelSmall, color = MaterialTheme.colorScheme.primary) }
            Text("OpenList Drive ${BuildConfig.VERSION_NAME} (b${BuildConfig.VERSION_CODE})", style = MaterialTheme.typography.labelSmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
        }
    }
}

// MARK: - Shared Helpers (ThumbImage, FolderPickerDialog, AddRemoteSiteDialog, AdminWebView)

@Composable
private fun ThumbImage(
    drive: Drive,
    entry: Entry,
    allowFull: Boolean,
    budgetMB: Int,
    large: Boolean = false,
    contentScale: ContentScale = ContentScale.Crop,
    onRatio: ((Float) -> Unit)? = null
) {
    var bmp by remember(entry.key, large) { mutableStateOf<Bitmap?>(null) }
    var failed by remember(entry.key, large) { mutableStateOf(false) }

    LaunchedEffect(entry.key, allowFull, large) {
        failed = false
        bmp = runCatching { drive.bitmap(entry, large, allowFull, budgetMB) }.getOrNull()
        if (bmp == null) failed = true
    }

    val b = bmp
    if (b != null) {
        if (onRatio != null) SideEffect { onRatio((b.width.toFloat() / b.height.coerceAtLeast(1)).coerceIn(.42f, 2.5f)) }
        Image(b.asImageBitmap(), entry.name, Modifier.fillMaxSize(), contentScale = contentScale)
    } else {
        Box(Modifier.fillMaxSize().background(MaterialTheme.colorScheme.surfaceVariant), contentAlignment = Alignment.Center) {
            if (failed) Icon(Icons.Default.BrokenImage, null, tint = MaterialTheme.colorScheme.onSurfaceVariant.copy(alpha = 0.5f))
            else CircularProgressIndicator(Modifier.size(18.dp), strokeWidth = 2.dp)
        }
    }
}

@Composable
internal fun FolderPickerDialog(
    drive: Drive,
    title: String,
    initialPath: String = "/",
    blockedSourceDirs: Set<String> = emptySet(),
    onDismiss: () -> Unit,
    onSelect: (String) -> Unit
) {
    val scope = rememberCoroutineScope()
    var current by remember { mutableStateOf(initialPath.ifBlank { "/" }) }
    var dirs by remember { mutableStateOf<List<Entry>>(emptyList()) }
    var loading by remember { mutableStateOf(false) }
    var showNewFolder by remember { mutableStateOf(false) }
    var newFolderName by remember { mutableStateOf("") }
    var errText by remember { mutableStateOf<String?>(null) }

    fun isBlocked(candidate: String): Boolean =
        blockedSourceDirs.any { b -> candidate == b || candidate.startsWith("$b/") }

    LaunchedEffect(current) {
        loading = true
        errText = null
        dirs = runCatching {
            val batch = drive.directories.memory[current]?.takeIf { it.fresh() }?.batch ?: drive.list(current, 1, false)
            batch.entries.filter { it.dir }
        }.getOrDefault(emptyList())
        loading = false
    }

    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text(title, style = MaterialTheme.typography.titleMedium) },
        text = {
            Column(Modifier.fillMaxWidth().heightIn(max = 360.dp)) {
                Text("当前：$current", style = MaterialTheme.typography.labelSmall, color = MaterialTheme.colorScheme.primary)
                Row(horizontalArrangement = Arrangement.spacedBy(4.dp)) {
                    if (current != "/") {
                        TextButton(onClick = { current = current.substringBeforeLast('/').ifEmpty { "/" } }) {
                            Icon(Icons.AutoMirrored.Filled.ArrowBack, null, modifier = Modifier.size(16.dp))
                            Spacer(Modifier.width(4.dp))
                            Text("上一级")
                        }
                    }
                    TextButton(onClick = { showNewFolder = !showNewFolder }) {
                        Icon(Icons.Default.AddCircleOutline, null, modifier = Modifier.size(16.dp))
                        Spacer(Modifier.width(4.dp))
                        Text("新建文件夹")
                    }
                }
                if (showNewFolder) {
                    Row(
                        Modifier.fillMaxWidth().padding(bottom = 6.dp),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(6.dp)
                    ) {
                        OutlinedTextField(
                            value = newFolderName,
                            onValueChange = { newFolderName = it },
                            placeholder = { Text("文件夹名称") },
                            singleLine = true,
                            modifier = Modifier.weight(1f)
                        )
                        Button(
                            enabled = newFolderName.isNotBlank(),
                            onClick = {
                                val trimmed = newFolderName.trim()
                                val target = if (current == "/") "/$trimmed" else "$current/$trimmed"
                                scope.launch {
                                    runCatching { drive.makeDirectory(target) }
                                        .onSuccess {
                                            drive.directories.memory.remove(setOf(current))
                                            newFolderName = ""
                                            showNewFolder = false
                                            current = target
                                        }
                                        .onFailure { err -> errText = "新建失败：${err.message}" }
                                }
                            }
                        ) { Text("创建") }
                    }
                }
                errText?.let { Text(it, style = MaterialTheme.typography.labelSmall, color = MaterialTheme.colorScheme.error) }
                if (loading) LinearProgressIndicator(Modifier.fillMaxWidth())
                LazyColumn(Modifier.weight(1f, fill = false)) {
                    items(dirs, key = { it.path }) { d ->
                        val blocked = isBlocked(d.path)
                        Row(
                            Modifier.fillMaxWidth()
                                .clickable(enabled = !blocked) { current = d.path }
                                .padding(vertical = 10.dp, horizontal = 4.dp),
                            verticalAlignment = Alignment.CenterVertically
                        ) {
                            Icon(
                                Icons.Default.Folder,
                                null,
                                tint = if (blocked) MaterialTheme.colorScheme.outline else MaterialTheme.colorScheme.primary
                            )
                            Spacer(Modifier.width(10.dp))
                            Text(
                                if (blocked) "${d.name}（不可移入）" else d.name,
                                color = if (blocked) MaterialTheme.colorScheme.outline else MaterialTheme.colorScheme.onSurface,
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis
                            )
                        }
                    }
                }
            }
        },
        confirmButton = {
            Button(enabled = !isBlocked(current), onClick = { onSelect(current) }) { Text("选定此处") }
        },
        dismissButton = { TextButton(onClick = onDismiss) { Text("取消") } }
    )
}

@Composable
private fun AddRemoteSiteDialog(onDismiss: () -> Unit, onAdd: (String, String, String, String, String) -> Unit) {
    var name by remember { mutableStateOf("") }
    var url by remember { mutableStateOf("") }
    var user by remember { mutableStateOf("admin") }
    var pass by remember { mutableStateOf("") }
    var tok by remember { mutableStateOf("") }
    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text("添加远程 OpenList 站点") },
        text = {
            Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                OutlinedTextField(name, { name = it }, label = { Text("名称（如 群晖 NAS）") }, singleLine = true)
                OutlinedTextField(url, { url = it }, label = { Text("http(s)://地址:5244") }, singleLine = true)
                OutlinedTextField(user, { user = it }, label = { Text("用户名") }, singleLine = true)
                OutlinedTextField(pass, { pass = it }, label = { Text("密码") }, singleLine = true)
                OutlinedTextField(tok, { tok = it }, label = { Text("或直接填 Token（可选）") }, singleLine = true)
            }
        },
        confirmButton = { Button(enabled = url.isNotBlank(), onClick = { onAdd(name, url, user, pass, tok) }) { Text("连接") } },
        dismissButton = { TextButton(onClick = onDismiss) { Text("取消") } }
    )
}

@SuppressLint("SetJavaScriptEnabled")
@Composable
private fun AdminScreen(drive: Drive, onClose: () -> Unit) {
    val ctx = LocalContext.current
    val scope = rememberCoroutineScope()
    var setup by remember { mutableStateOf<Boolean?>(null) }
    LaunchedEffect(drive) {
        setup = withContext(Dispatchers.IO) { drive.isLocal && runCatching { Core.needsInitialPassword() }.getOrDefault(false) }
    }
    if (setup == null) {
        Box(Modifier.fillMaxSize(), contentAlignment = Alignment.Center) { CircularProgressIndicator() }
        return
    }
    if (setup == true) {
        var password by remember { mutableStateOf("") }
        var confirmation by remember { mutableStateOf("") }
        var busy by remember { mutableStateOf(false) }
        var failed by remember { mutableStateOf(false) }
        AlertDialog(
            onDismissRequest = { if (!busy) onClose() },
            title = { Text("首次管理本机 OpenList") },
            text = {
                Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                    Text("本机服务仍使用随机密码。请设置管理密码，随后用 admin 和新密码登录管理页。")
                    OutlinedTextField(password, { password = it }, singleLine = true, enabled = !busy,
                        visualTransformation = PasswordVisualTransformation(), label = { Text("新密码") })
                    OutlinedTextField(confirmation, { confirmation = it }, singleLine = true, enabled = !busy,
                        visualTransformation = PasswordVisualTransformation(), label = { Text("确认密码") })
                    if (failed) Text("设置未完成，请重新打开管理页。")
                }
            },
            confirmButton = {
                Button(enabled = !busy && password.isNotBlank() && password == confirmation, onClick = {
                    busy = true
                    scope.launch {
                        val success = withContext(Dispatchers.IO) { runCatching { Core.setInitialPassword(password) }.isSuccess }
                        password = ""
                        confirmation = ""
                        busy = false
                        failed = !success
                        if (success) setup = false
                    }
                }) { Text("设置并打开登录页") }
            },
            dismissButton = { TextButton(enabled = !busy, onClick = onClose) { Text("取消") } }
        )
        return
    }
    var webViewRef by remember { mutableStateOf<WebView?>(null) }
    var filePathCallback by remember { mutableStateOf<ValueCallback<Array<Uri>>?>(null) }
    var pageProgress by remember { mutableIntStateOf(0) }
    var toastMsg by remember { mutableStateOf<String?>(null) }

    val fileChooserLauncher = rememberLauncherForActivityResult(ActivityResultContracts.OpenMultipleDocuments()) { uris ->
        filePathCallback?.onReceiveValue(if (uris.isEmpty()) null else uris.toTypedArray())
        filePathCallback = null
    }

    BackHandler {
        val wv = webViewRef
        if (wv != null && wv.canGoBack()) {
            wv.goBack()
        } else {
            onClose()
        }
    }

    Column(Modifier.fillMaxSize().safeDrawingPadding().imePadding()) {
        Surface(color = MaterialTheme.colorScheme.surface, tonalElevation = 2.dp) {
            Row(
                Modifier.fillMaxWidth().height(54.dp).padding(horizontal = 6.dp),
                verticalAlignment = Alignment.CenterVertically
            ) {
                IconButton(onClick = onClose, modifier = Modifier.size(40.dp)) {
                    Icon(Icons.AutoMirrored.Filled.ArrowBack, "完成并返回")
                }
                Text(
                    "存储与配置管理",
                    style = MaterialTheme.typography.titleMedium,
                    fontWeight = FontWeight.SemiBold,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                    modifier = Modifier.weight(1f).padding(horizontal = 4.dp)
                )
                IconButton(onClick = { webViewRef?.reload() }, modifier = Modifier.size(40.dp)) {
                    Icon(Icons.Default.Refresh, "刷新")
                }
                IconButton(onClick = {
                    toastMsg = runCatching {
                        ctx.startActivity(Intent(Intent.ACTION_VIEW, Uri.parse(drive.base + "/@manage/storages")))
                        "请在浏览器中登录本机管理账号"
                    }.getOrDefault("无法打开系统浏览器")
                }, modifier = Modifier.size(40.dp)) {
                    Icon(Icons.Default.OpenInBrowser, "在系统浏览器打开")
                }
                TextButton(onClick = onClose) { Text("完成") }
            }
        }

        if (pageProgress in 1..99) {
            LinearProgressIndicator(progress = { pageProgress / 100f }, modifier = Modifier.fillMaxWidth())
        }

        toastMsg?.let { msg ->
            LaunchedEffect(msg) {
                delay(2400)
                toastMsg = null
            }
            Text(
                msg,
                style = MaterialTheme.typography.labelSmall,
                color = MaterialTheme.colorScheme.primary,
                modifier = Modifier.fillMaxWidth().background(MaterialTheme.colorScheme.surfaceVariant).padding(horizontal = 14.dp, vertical = 6.dp)
            )
        }

        Box(Modifier.weight(1f).fillMaxWidth()) {
            AndroidView(
                factory = { context ->
                    WebView(context).apply {
                        // CRITICAL: Without explicit MATCH_PARENT layoutParams, Compose AndroidView lets WebView
                        // measure as WRAP_CONTENT (~90px tall), slicing the OpenList admin page right below the header!
                        layoutParams = android.view.ViewGroup.LayoutParams(
                            android.view.ViewGroup.LayoutParams.MATCH_PARENT,
                            android.view.ViewGroup.LayoutParams.MATCH_PARENT
                        )
                        webViewRef = this
                        settings.javaScriptEnabled = true
                        settings.domStorageEnabled = true
                        settings.databaseEnabled = true
                        settings.allowFileAccess = false
                        settings.allowContentAccess = true
                        settings.useWideViewPort = true
                        settings.loadWithOverviewMode = true
                        settings.setSupportZoom(true)
                        settings.builtInZoomControls = true
                        settings.displayZoomControls = false
                        settings.cacheMode = WebSettings.LOAD_DEFAULT
                        settings.mixedContentMode = WebSettings.MIXED_CONTENT_COMPATIBILITY_MODE

                        webChromeClient = object : WebChromeClient() {
                            override fun onProgressChanged(view: WebView?, newProgress: Int) {
                                pageProgress = newProgress
                            }

                            override fun onShowFileChooser(
                                webView: WebView?,
                                callback: ValueCallback<Array<Uri>>?,
                                fileChooserParams: FileChooserParams?
                            ): Boolean {
                                filePathCallback?.onReceiveValue(null)
                                filePathCallback = callback
                                return try {
                                    fileChooserLauncher.launch(arrayOf("*/*"))
                                    true
                                } catch (e: Exception) {
                                    filePathCallback = null
                                    Diagnostics.error("AdminWebView", "File chooser failed: ${e.message}")
                                    false
                                }
                            }
                        }

                        webViewClient = object : WebViewClient() {
                            override fun shouldOverrideUrlLoading(view: WebView, request: WebResourceRequest): Boolean {
                                val origin = Uri.parse(drive.base)
                                val target = request.url
                                if (target.scheme == origin.scheme && target.host == origin.host && target.port == origin.port) return false
                                if (request.isForMainFrame && target.scheme == "https") {
                                    runCatching { ctx.startActivity(Intent(Intent.ACTION_VIEW, target)) }
                                }
                                return true
                            }
                        }

                        // Use the web application's own login. Never export the native session.
                        loadUrl(drive.base + "/@manage/storages")
                    }
                },
                modifier = Modifier.fillMaxSize(),
                onRelease = {
                    filePathCallback?.onReceiveValue(null)
                    filePathCallback = null
                    it.stopLoading()
                    it.destroy()
                }
            )
        }
    }
}
