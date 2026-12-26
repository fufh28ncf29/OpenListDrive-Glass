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
import androidx.compose.material.icons.automirrored.filled.DriveFileMove
import androidx.compose.material.icons.filled.*
import androidx.compose.material.icons.outlined.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.*
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.clipToBounds
import androidx.compose.ui.graphics.Brush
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
import androidx.compose.runtime.saveable.rememberSaveableStateHolder
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.repeatOnLifecycle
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
    var tab by rememberSaveable { mutableIntStateOf(0) }
    var currentPath by rememberSaveable { mutableStateOf("/") }
    var showAdmin by remember { mutableStateOf(false) }

    val galleryState = rememberSaveableStateHolder()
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

    BackHandler(enabled = tab == 0 && currentPath != "/") {
        currentPath = currentPath.substringBeforeLast('/').ifEmpty { "/" }
    }

    val isWideScreen = androidx.compose.ui.platform.LocalConfiguration.current.screenWidthDp >= 600
    val navTabs = listOf(
        Triple(0, "文件", Icons.Filled.Folder),
        Triple(1, "时光", Icons.Filled.PhotoLibrary),
        Triple(2, "媒体", Icons.Filled.Movie),
        Triple(3, "音乐", Icons.Filled.MusicNote),
        Triple(4, "图书", Icons.Filled.MenuBook),
        Triple(5, "设备", Icons.Filled.Dns),
        Triple(6, "设置", Icons.Filled.Settings)
    )

    Row(Modifier.fillMaxSize()) {
        if (isWideScreen) {
            NavigationRail(containerColor = MaterialTheme.colorScheme.surface) {
                navTabs.forEach { (idx, title, icon) ->
                    NavigationRailItem(
                        selected = tab == idx,
                        onClick = { tab = idx },
                        icon = { Icon(icon, title) },
                        label = { Text(title, maxLines = 1) }
                    )
                }
            }
        }

        Scaffold(
            modifier = Modifier.weight(1f),
            bottomBar = {
                Column {
                    if (tab != 3) {
                        AndroidLiquidGlassMiniPlayer(controller = audioController)
                    }
                    if (!isWideScreen) {
                        GlassPillNavigationBar(
                            tabs = navTabs,
                            selectedTab = tab,
                            onTabSelected = { tab = it }
                        )
                    }
                }
            }
        ) { padding ->
            Box(Modifier.fillMaxSize().padding(padding)) {
                when (tab) {
                    0 -> key(drive, currentPath) { FileBrowserScreen(
                        drive = drive,
                        path = currentPath,
                        albumRoot = albumRoot,
                        allowFull = allowFullThumb,
                        budgetMB = thumbBudgetMB,
                        onNavigate = { currentPath = it },
                        onSetAlbum = { dir ->
                            albumRoot = dir
                            prefs.edit().putString("source", dir).apply()
                        },
                        onPlayVideo = { PlaybackActivity.video(ctx, drive, it) },
                        onPlayAudio = { dir, list, entry -> audioController.playFromFolder(drive, dir, list, entry) },
                        onOpenBook = { PlaybackActivity.book(ctx, drive, it) },
                        onOpenPhotos = { gallery, idx -> PlaybackActivity.gallery(ctx, drive, gallery, idx, allowFullThumb, thumbBudgetMB) }
                    ) }
                    1 -> galleryState.SaveableStateProvider("album") { AndroidPhotosScreen(
                        drive = drive,
                        albumRoot = albumRoot,
                        onOpenSynology = { tab = 5 }
                    ) }
                    2 -> AndroidCinemaScreen(drive = drive)
                    3 -> AndroidMusicScreen(drive = drive, audioController = audioController)
                    4 -> AndroidBooksScreen(drive = drive)
                    5 -> NasDevicesScreen(sites = sites)
                    6 -> SettingsScreen(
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
    }
}

// MARK: - File Browser Screen (Grid/List, Sidecar Pairing, Sort, Search, Upload, Multi-Select Copy/Move/Delete, Share-Out)

@OptIn(ExperimentalMaterial3Api::class, ExperimentalFoundationApi::class)
@Composable
private fun FileBrowserScreen(
    drive: Drive,
    path: String,
    albumRoot: String,
    allowFull: Boolean,
    budgetMB: Int,
    onNavigate: (String) -> Unit,
    onSetAlbum: (String) -> Unit,
    onPlayVideo: (Entry) -> Unit,
    onPlayAudio: (String, List<Entry>, Entry) -> Unit,
    onOpenBook: (Entry) -> Unit,
    onOpenPhotos: (Gallery, Int) -> Unit
) {
    val ctx = LocalContext.current
    val scope = rememberCoroutineScope()

    val cache = drive.directories
    val saved = remember { cache.memory[path] }
    var folder by remember { mutableStateOf(saved) }
    val entries = folder?.batch?.entries.orEmpty()
    val nextPage = folder?.batch?.next ?: 0
    val total = folder?.batch?.total ?: 0
    var loading by remember { mutableStateOf(false) }
    var errorMsg by remember { mutableStateOf("") }
    var request by remember { mutableStateOf<Job?>(null) }

    val prefs = remember { ctx.getSharedPreferences("browser", 0) }
    var isGrid by remember { mutableStateOf(prefs.getBoolean("grid", true)) }
    var hideSidecars by remember { mutableStateOf(prefs.getBoolean("hide", true)) }
    var sortOption by remember { mutableStateOf(SortOption.entries.getOrNull(prefs.getInt("sort", 0)) ?: SortOption.NAME) }
    var sortDesc by remember { mutableStateOf(prefs.getBoolean("desc", false)) }
    LaunchedEffect(isGrid, hideSidecars, sortOption, sortDesc) {
        prefs.edit().putBoolean("grid", isGrid).putBoolean("hide", hideSidecars)
            .putInt("sort", sortOption.ordinal).putBoolean("desc", sortDesc).apply()
    }
    var showSortMenu by remember { mutableStateOf(false) }
    var searchQuery by remember { mutableStateOf("") }
    var showSearch by remember { mutableStateOf(false) }

    var isSelecting by remember { mutableStateOf(false) }
    var selectedPaths by remember { mutableStateOf<Set<String>>(emptySet()) }
    var pendingTransfer by remember { mutableStateOf<Pair<String, List<String>>?>(null) }
    var statusToast by remember { mutableStateOf<String?>(null) }
    var actionMenuEntry by remember { mutableStateOf<Entry?>(null) }

    val gridState = rememberLazyGridState(saved?.grid?.first ?: 0, saved?.grid?.second ?: 0)
    val listState = rememberLazyListState(saved?.list?.first ?: 0, saved?.list?.second ?: 0)
    DisposableEffect(Unit) {
        onDispose {
            cache.memory.position(path,
                gridState.firstVisibleItemIndex to gridState.firstVisibleItemScrollOffset,
                listState.firstVisibleItemIndex to listState.firstVisibleItemScrollOffset)
        }
    }

    fun load(refresh: Boolean, opening: Boolean = false) {
        if (loading && !refresh) return
        if (refresh) request?.cancel()
        loading = true
        errorMsg = ""
        val epoch = cache.generation
        request = scope.launch {
            try {
                if (opening && folder == null) {
                    val local = drive.index.cached(path, 1)
                    if (local != null && cache.rememberFolder(path, local, epoch)) {
                        folder = local
                        if (local.fresh()) return@launch
                    }
                }
                val old = folder
                val append = !refresh && !opening && old != null && old.batch.next > 0
                val result = if (append && old != null) {
                    val local = drive.index.cached(path, old.batch.next)
                    if (local != null && local.fresh()) old.append(local.batch)
                    else old.append(drive.list(path, old.batch.next, false, received = old.received))
                } else {
                    // Keep the visible page set and scroll position until revalidation completes.
                    var updated = Folder(drive.list(path, 1, refresh), 1)
                    while (updated.pages < (old?.pages ?: 1) && updated.batch.next > 0) {
                        updated = updated.append(drive.list(path, updated.batch.next, false, received = updated.received))
                    }
                    updated
                }
                ensureActive()
                if (cache.rememberFolder(path, result, epoch)) {
                    folder = result
                }
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                errorMsg = e.message ?: "读取目录失败"
            } finally {
                if (isActive) loading = false
            }
        }
    }

    LaunchedEffect(Unit) {
        if (saved?.fresh() != true) load(false, opening = true)
    }

    val uploadLauncher = rememberLauncherForActivityResult(ActivityResultContracts.OpenMultipleDocuments()) { uris ->
        if (uris.isEmpty()) return@rememberLauncherForActivityResult
        scope.launch {
            var ok = 0
            for ((i, uri) in uris.withIndex()) {
                statusToast = "正在上传 (${i + 1}/${uris.size})…"
                runCatching { drive.uploadUri(ctx, uri, path) {} }
                    .onSuccess { ok++ }
                    .onFailure { statusToast = "上传失败：${it.message}" }
            }
            if (ok > 0) {
                statusToast = "已上传 $ok 个文件"
                load(true)
            }
            delay(2400)
            statusToast = null
        }
    }

    val analysis = remember(entries, hideSidecars) { SidecarAnalyzer.analyze(entries, hideSidecars) }
    val ordered = remember(folder, analysis, sortOption, sortDesc) {
        folder?.ordered(analysis.visible, sortOption, sortDesc).orEmpty()
    }
    val displayed = remember(ordered, searchQuery) {
        if (searchQuery.isBlank()) ordered else ordered.filter { it.name.contains(searchQuery, ignoreCase = true) }
    }

    val title = if (path == "/") drive.siteName else path.substringAfterLast('/')

    Column(Modifier.fillMaxSize()) {
        // Uniform aligned Top Bar (every icon button 40x40dp, identical baseline!)
        Surface(color = MaterialTheme.colorScheme.surface, tonalElevation = 2.dp) {
            Column {
                Row(
                    Modifier.fillMaxWidth().height(56.dp).padding(horizontal = 8.dp),
                    verticalAlignment = Alignment.CenterVertically
                ) {
                    if (path != "/" && !isSelecting) {
                        IconButton(onClick = { onNavigate(path.substringBeforeLast('/').ifEmpty { "/" }) }, modifier = Modifier.size(40.dp)) {
                            Icon(Icons.AutoMirrored.Filled.ArrowBack, "返回上级")
                        }
                    } else {
                        Spacer(Modifier.width(8.dp))
                    }
                    Text(
                        if (isSelecting) "已选 ${selectedPaths.size} 项" else title,
                        style = MaterialTheme.typography.titleMedium,
                        fontWeight = FontWeight.SemiBold,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                        modifier = Modifier.weight(1f).padding(horizontal = 4.dp)
                    )
                    Row(verticalAlignment = Alignment.CenterVertically) {
                        IconButton(
                            onClick = { isSelecting = !isSelecting; selectedPaths = emptySet() },
                            modifier = Modifier.size(40.dp)
                        ) {
                            Icon(
                                if (isSelecting) Icons.Default.Close else Icons.Default.CheckCircleOutline,
                                if (isSelecting) "退出多选" else "多选操作",
                                tint = if (isSelecting) MaterialTheme.colorScheme.primary else LocalContentColor.current
                            )
                        }
                        IconButton(onClick = { uploadLauncher.launch(arrayOf("*/*")) }, modifier = Modifier.size(40.dp)) {
                            Icon(Icons.Default.AddCircleOutline, "上传文件")
                        }
                        IconButton(onClick = { showSearch = !showSearch }, modifier = Modifier.size(40.dp)) {
                            Icon(Icons.Default.Search, "搜索")
                        }
                        IconButton(onClick = { isGrid = !isGrid }, modifier = Modifier.size(40.dp)) {
                            Icon(if (isGrid) Icons.Default.ViewList else Icons.Default.GridView, "切换视图")
                        }
                        Box {
                            IconButton(onClick = { showSortMenu = true }, modifier = Modifier.size(40.dp)) {
                                Icon(Icons.Default.MoreVert, "更多")
                            }
                            DropdownMenu(expanded = showSortMenu, onDismissRequest = { showSortMenu = false }) {
                                DropdownMenuItem(
                                    text = { Text(if (isSelecting) "退出多选" else "多选操作") },
                                    leadingIcon = { Icon(Icons.Default.CheckCircleOutline, null) },
                                    onClick = { isSelecting = !isSelecting; selectedPaths = emptySet(); showSortMenu = false }
                                )
                                DropdownMenuItem(
                                    text = { Text(if (hideSidecars) "显示附属文件(NFO/Poster)" else "隐藏附属文件") },
                                    leadingIcon = { Icon(Icons.Default.VisibilityOff, null) },
                                    onClick = { hideSidecars = !hideSidecars; showSortMenu = false }
                                )
                                if (path != "/") {
                                    DropdownMenuItem(
                                        text = { Text("设为时光相册目录") },
                                        leadingIcon = { Icon(Icons.Default.PhotoLibrary, null) },
                                        onClick = { onSetAlbum(path); statusToast = "已设为时光相册"; showSortMenu = false }
                                    )
                                }
                                HorizontalDivider()
                                SortOption.entries.forEach { opt ->
                                    DropdownMenuItem(
                                        text = { Text("排序：${opt.label}${if (sortOption == opt) (if (sortDesc) " ↓" else " ↑") else ""}") },
                                        onClick = {
                                            // An explicit sort regroups all loaded rows once.
                                            folder?.let { current ->
                                                val regrouped = current.copy(pageEnds = listOf(current.batch.entries.size))
                                                folder = regrouped
                                                cache.memory.put(path, regrouped)
                                            }
                                            if (sortOption == opt) sortDesc = !sortDesc else { sortOption = opt; sortDesc = opt == SortOption.SIZE || opt == SortOption.MODIFIED }
                                            showSortMenu = false
                                        }
                                    )
                                }
                                HorizontalDivider()
                                DropdownMenuItem(
                                    text = { Text("强制刷新") },
                                    leadingIcon = { Icon(Icons.Default.Refresh, null) },
                                    onClick = { load(true); showSortMenu = false }
                                )
                            }
                        }
                    }
                }

                if (showSearch) {
                    OutlinedTextField(
                        value = searchQuery,
                        onValueChange = { searchQuery = it },
                        placeholder = { Text("筛选当前目录文件名…") },
                        singleLine = true,
                        modifier = Modifier.fillMaxWidth().padding(horizontal = 12.dp, vertical = 6.dp)
                    )
                }
            }
        }

        if (analysis.hiddenCount > 0) {
            Row(
                Modifier.fillMaxWidth().background(MaterialTheme.colorScheme.surfaceVariant.copy(alpha = 0.55f))
                    .padding(horizontal = 14.dp, vertical = 6.dp),
                verticalAlignment = Alignment.CenterVertically
            ) {
                Icon(Icons.Default.AutoAwesome, null, tint = MaterialTheme.colorScheme.primary, modifier = Modifier.size(15.dp))
                Spacer(Modifier.width(6.dp))
                Text(
                    if (hideSidecars) "已用海报作为封面并隐藏 ${analysis.hiddenCount} 个 NFO/Thumb" else "已显示 ${analysis.hiddenCount} 个附属文件",
                    style = MaterialTheme.typography.labelSmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                    modifier = Modifier.weight(1f)
                )
            }
        }

        if (loading && folder == null) LinearProgressIndicator(Modifier.fillMaxWidth())
        if (errorMsg.isNotEmpty() && entries.isNotEmpty()) {
            TextButton(onClick = { load(true) }) { Text("目录未能更新，正在显示旧内容 · 点此重试") }
        }

        Box(Modifier.weight(1f)) {
            if (errorMsg.isNotEmpty() && entries.isEmpty()) {
                Column(Modifier.align(Alignment.Center).padding(24.dp), horizontalAlignment = Alignment.CenterHorizontally) {
                    Text(errorMsg, color = MaterialTheme.colorScheme.error)
                    Spacer(Modifier.height(10.dp))
                    Button(onClick = { load(true) }) { Text("重试") }
                }
            } else if (isGrid) {
                LazyVerticalGrid(
                    state = gridState,
                    columns = GridCells.Adaptive(152.dp),
                    contentPadding = PaddingValues(12.dp),
                    horizontalArrangement = Arrangement.spacedBy(10.dp),
                    verticalArrangement = Arrangement.spacedBy(10.dp)
                ) {
                    items(displayed, key = { it.path }) { e ->
                        val poster = analysis.posterByVideo[e.path]
                        val selected = e.path in selectedPaths
                        FileCard(
                            drive = drive,
                            entry = e,
                            poster = poster,
                            isAlbum = albumRoot == e.path,
                            isSelecting = isSelecting,
                            isSelected = selected,
                            allowFull = allowFull,
                            budgetMB = budgetMB,
                            onClick = {
                                if (isSelecting) {
                                    selectedPaths = if (selected) selectedPaths - e.path else selectedPaths + e.path
                                } else if (e.dir) {
                                    onNavigate(e.path)
                                } else if (io.openlistdrive.shared.AudioQueueReducer.isAudioFileName(e.name)) {
                                    onPlayAudio(path, displayed, e)
                                } else if (e.video) {
                                    onPlayVideo(e)
                                } else if (e.suffix == "pdf" || io.openlistdrive.shared.BookCatalogRules.isBookFile(e.name)) {
                                    onOpenBook(e)
                                } else if (e.photo) {
                                    val photos = displayed.filter { !it.dir && it.photo }
                                    onOpenPhotos(Gallery(photos, motions = entries.filter { it.liveMotion }.associateBy { it.motionKey }), photos.indexOfFirst { it.path == e.path }.coerceAtLeast(0))
                                } else {
                                    actionMenuEntry = e
                                }
                            },
                            onLongClick = { actionMenuEntry = e }
                        )
                    }
                    if (nextPage > 0) {
                        item(span = { GridItemSpan(maxLineSpan) }) {
                            OutlinedButton(onClick = { load(false) }, enabled = !loading, modifier = Modifier.fillMaxWidth().padding(vertical = 8.dp)) {
                                Text(if (loading) "加载中…" else "加载更多（${entries.size}/$total）")
                            }
                        }
                    }
                }
            } else {
                LazyColumn(
                    state = listState,
                    contentPadding = PaddingValues(horizontal = 12.dp, vertical = 8.dp),
                    verticalArrangement = Arrangement.spacedBy(8.dp)
                ) {
                    items(displayed, key = { it.path }) { e ->
                        val poster = analysis.posterByVideo[e.path]
                        val selected = e.path in selectedPaths
                        ElevatedCard(
                            shape = RoundedCornerShape(14.dp),
                            modifier = Modifier.fillMaxWidth().combinedClickable(
                                onClick = {
                                    if (isSelecting) selectedPaths = if (selected) selectedPaths - e.path else selectedPaths + e.path
                                    else if (e.dir) onNavigate(e.path)
                                    else if (io.openlistdrive.shared.AudioQueueReducer.isAudioFileName(e.name)) onPlayAudio(path, displayed, e)
                                    else if (e.video) onPlayVideo(e)
                                    else if (e.suffix == "pdf" || io.openlistdrive.shared.BookCatalogRules.isBookFile(e.name)) onOpenBook(e)
                                    else if (e.photo) {
                                        val photos = displayed.filter { !it.dir && it.photo }
                                        onOpenPhotos(Gallery(photos, motions = entries.filter { it.liveMotion }.associateBy { it.motionKey }), photos.indexOfFirst { it.path == e.path }.coerceAtLeast(0))
                                    } else actionMenuEntry = e
                                },
                                onLongClick = { actionMenuEntry = e }
                            )
                        ) {
                            Row(Modifier.padding(10.dp), verticalAlignment = Alignment.CenterVertically) {
                                if (isSelecting) {
                                    Icon(
                                        if (selected) Icons.Default.CheckCircle else Icons.Outlined.Circle,
                                        null,
                                        tint = if (selected) MaterialTheme.colorScheme.primary else MaterialTheme.colorScheme.outline,
                                        modifier = Modifier.padding(end = 8.dp)
                                    )
                                }
                                Box(Modifier.size(48.dp).clip(RoundedCornerShape(10.dp))) {
                                    EntryVisual(drive, e, poster, isAlbum = albumRoot == e.path, allowFull = allowFull, budgetMB = budgetMB)
                                }
                                Spacer(Modifier.width(12.dp))
                                Column(Modifier.weight(1f)) {
                                    Text(e.name, maxLines = 1, overflow = TextOverflow.Ellipsis, style = MaterialTheme.typography.bodyMedium, fontWeight = FontWeight.Medium)
                                    Text(
                                        if (e.dir) "文件夹" else "${formatBytes(e.size)} · ${e.modified.take(10)}",
                                        style = MaterialTheme.typography.labelSmall,
                                        color = MaterialTheme.colorScheme.onSurfaceVariant
                                    )
                                }
                                IconButton(onClick = { actionMenuEntry = e }, modifier = Modifier.size(36.dp)) {
                                    Icon(Icons.Default.MoreHoriz, "操作")
                                }
                            }
                        }
                    }
                    if (nextPage > 0) item {
                        OutlinedButton(onClick = { load(false) }, enabled = !loading, modifier = Modifier.fillMaxWidth()) {
                            Text(if (loading) "加载中…" else "加载更多（${entries.size}/$total）")
                        }
                    }
                }
            }

            // Multi-select Bottom Dock
            if (isSelecting) {
                Surface(
                    shape = RoundedCornerShape(999.dp),
                    tonalElevation = 8.dp,
                    shadowElevation = 8.dp,
                    modifier = Modifier.align(Alignment.BottomCenter).padding(16.dp)
                ) {
                    Row(
                        Modifier.padding(horizontal = 12.dp, vertical = 4.dp),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(4.dp)
                    ) {
                        TextButton(onClick = {
                            selectedPaths = if (selectedPaths.size == displayed.size) emptySet() else displayed.map { it.path }.toSet()
                        }) { Text(if (selectedPaths.size == displayed.size) "全不选" else "全选") }
                        TextButton(
                            enabled = selectedPaths.isNotEmpty(),
                            onClick = {
                                val names = displayed.filter { it.path in selectedPaths }.map { it.name }
                                pendingTransfer = "复制" to names
                            }
                        ) { Text("复制") }
                        TextButton(
                            enabled = selectedPaths.isNotEmpty(),
                            onClick = {
                                val names = displayed.filter { it.path in selectedPaths }.map { it.name }
                                pendingTransfer = "移动" to names
                            }
                        ) { Text("移动") }
                        TextButton(
                            enabled = selectedPaths.isNotEmpty(),
                            onClick = {
                                val names = displayed.filter { it.path in selectedPaths }.map { it.name }
                                scope.launch {
                                    runCatching { drive.remove(path, names) }
                                        .onSuccess { statusToast = "已删除 ${names.size} 项"; isSelecting = false; selectedPaths = emptySet(); load(true) }
                                        .onFailure { statusToast = "删除失败：${it.message}" }
                                }
                            }
                        ) { Text("删除", color = MaterialTheme.colorScheme.error) }
                    }
                }
            }

            statusToast?.let { msg ->
                Surface(
                    shape = RoundedCornerShape(999.dp),
                    tonalElevation = 6.dp,
                    modifier = Modifier.align(Alignment.BottomCenter).padding(bottom = if (isSelecting) 72.dp else 16.dp)
                ) {
                    Text(msg, Modifier.padding(horizontal = 16.dp, vertical = 8.dp), style = MaterialTheme.typography.labelMedium)
                }
            }
        }
    }

    // Long-press / overflow action sheet
    actionMenuEntry?.let { entry ->
        AlertDialog(
            onDismissRequest = { actionMenuEntry = null },
            title = { Text(entry.name, maxLines = 2, overflow = TextOverflow.Ellipsis, style = MaterialTheme.typography.titleMedium) },
            text = {
                Column(verticalArrangement = Arrangement.spacedBy(2.dp)) {
                    if (!entry.dir) {
                        TextButton(onClick = {
                            actionMenuEntry = null
                            statusToast = "正在下载 ${entry.name}…"
                            scope.launch {
                                runCatching { drive.downloadToFile(entry) {} }
                                    .onSuccess { file -> statusToast = null; drive.shareFile(ctx, file) }
                                    .onFailure { statusToast = "下载失败：${it.message}" }
                            }
                        }, modifier = Modifier.fillMaxWidth()) {
                            Icon(Icons.Default.Share, null); Spacer(Modifier.width(10.dp)); Text("下载并分享 / 用其他应用打开", Modifier.weight(1f))
                        }
                    } else {
                        TextButton(onClick = { actionMenuEntry = null; onSetAlbum(entry.path); statusToast = "已设为时光相册" }, modifier = Modifier.fillMaxWidth()) {
                            Icon(Icons.Default.PhotoLibrary, null); Spacer(Modifier.width(10.dp)); Text("设为时光相册目录", Modifier.weight(1f))
                        }
                    }
                    TextButton(onClick = {
                        actionMenuEntry = null
                        isSelecting = true
                        selectedPaths = selectedPaths + entry.path
                    }, modifier = Modifier.fillMaxWidth()) {
                        Icon(Icons.Default.CheckCircleOutline, null); Spacer(Modifier.width(10.dp)); Text("多选此项（进入多选模式）", Modifier.weight(1f))
                    }
                    TextButton(onClick = { actionMenuEntry = null; pendingTransfer = "复制" to listOf(entry.name) }, modifier = Modifier.fillMaxWidth()) {
                        Icon(Icons.Default.ContentCopy, null); Spacer(Modifier.width(10.dp)); Text("复制到其他云盘 / 目录", Modifier.weight(1f))
                    }
                    TextButton(onClick = { actionMenuEntry = null; pendingTransfer = "移动" to listOf(entry.name) }, modifier = Modifier.fillMaxWidth()) {
                        Icon(Icons.AutoMirrored.Filled.DriveFileMove, null); Spacer(Modifier.width(10.dp)); Text("移动到其他云盘 / 目录", Modifier.weight(1f))
                    }
                    TextButton(onClick = {
                        actionMenuEntry = null
                        scope.launch {
                            runCatching { drive.remove(path, listOf(entry.name)) }
                                .onSuccess { statusToast = "已删除"; load(true) }
                                .onFailure { statusToast = "删除失败：${it.message}" }
                        }
                    }, modifier = Modifier.fillMaxWidth()) {
                        Icon(Icons.Default.DeleteOutline, null, tint = MaterialTheme.colorScheme.error)
                        Spacer(Modifier.width(10.dp))
                        Text("删除", Modifier.weight(1f), color = MaterialTheme.colorScheme.error)
                    }
                }
            },
            confirmButton = { TextButton(onClick = { actionMenuEntry = null }) { Text("关闭") } }
        )
    }

    pendingTransfer?.let { (mode, names) ->
        val blockedDirs = if (mode == "移动") {
            displayed.filter { it.dir && it.name in names }.map { it.path }.toSet()
        } else {
            emptySet()
        }
        FolderPickerDialog(
            drive = drive,
            title = "选择${mode}目标目录",
            initialPath = path,
            blockedSourceDirs = blockedDirs,
            onDismiss = { pendingTransfer = null },
            onSelect = { dstDir ->
                pendingTransfer = null
                if (mode == "移动" && dstDir == path) {
                    statusToast = "目标目录与当前目录相同"
                    return@FolderPickerDialog
                }
                scope.launch {
                    runCatching {
                        if (mode == "复制") drive.copy(path, dstDir, names) else drive.move(path, dstDir, names)
                    }.onSuccess {
                        cache.memory.remove(setOf(path, dstDir))
                        statusToast = "已提交$mode ${names.size} 项至 $dstDir"
                        isSelecting = false; selectedPaths = emptySet()
                        if (mode == "移动") load(true)
                    }.onFailure { statusToast = "${mode}失败：${it.message}" }
                }
            }
        )
    }
}

@OptIn(ExperimentalFoundationApi::class)
@Composable
private fun FileCard(
    drive: Drive,
    entry: Entry,
    poster: Entry?,
    isAlbum: Boolean,
    isSelecting: Boolean,
    isSelected: Boolean,
    allowFull: Boolean,
    budgetMB: Int,
    onClick: () -> Unit,
    onLongClick: () -> Unit
) {
    ElevatedCard(
        shape = RoundedCornerShape(16.dp),
        modifier = Modifier.fillMaxWidth()
            .then(if (isSelected) Modifier.border(2.dp, MaterialTheme.colorScheme.primary, RoundedCornerShape(16.dp)) else Modifier)
            .combinedClickable(onClick = onClick, onLongClick = onLongClick)
    ) {
        Column(Modifier.padding(8.dp)) {
            Box(Modifier.fillMaxWidth().aspectRatio(1.36f).clip(RoundedCornerShape(11.dp))) {
                EntryVisual(drive, entry, poster, isAlbum, allowFull, budgetMB)
                if (isSelecting) {
                    Icon(
                        if (isSelected) Icons.Default.CheckCircle else Icons.Outlined.Circle,
                        null,
                        tint = if (isSelected) MaterialTheme.colorScheme.primary else Color.White,
                        modifier = Modifier.align(Alignment.TopEnd).padding(6.dp)
                            .background(Color.Black.copy(alpha = 0.35f), CircleShape)
                    )
                }
            }
            Spacer(Modifier.height(7.dp))
            Text(
                entry.name,
                style = MaterialTheme.typography.bodySmall,
                fontWeight = FontWeight.Medium,
                maxLines = 2,
                overflow = TextOverflow.Ellipsis,
                modifier = Modifier.padding(horizontal = 2.dp)
            )
            Spacer(Modifier.height(2.dp))
            Text(
                if (entry.dir) (if (isAlbum) "时光相册目录" else "文件夹") else "${formatBytes(entry.size)} · ${entry.suffix.uppercase()}",
                style = MaterialTheme.typography.labelSmall,
                color = if (isAlbum) MaterialTheme.colorScheme.primary else MaterialTheme.colorScheme.onSurfaceVariant,
                modifier = Modifier.padding(horizontal = 2.dp)
            )
        }
    }
}

@Composable
private fun EntryVisual(drive: Drive, entry: Entry, poster: Entry?, isAlbum: Boolean, allowFull: Boolean, budgetMB: Int) {
    when {
        entry.dir -> Box(
            Modifier.fillMaxSize().background(
                Brush.linearGradient(listOf(MaterialTheme.colorScheme.primary.copy(alpha = 0.18f), MaterialTheme.colorScheme.secondary.copy(alpha = 0.10f)))
            ),
            contentAlignment = Alignment.Center
        ) {
            Icon(
                if (isAlbum) Icons.Default.PhotoLibrary else Icons.Default.Folder,
                null,
                tint = MaterialTheme.colorScheme.primary,
                modifier = Modifier.size(38.dp)
            )
        }
        poster != null -> Box(Modifier.fillMaxSize()) {
            // Strictly uses paired poster image — skips video stream completely!
            ThumbImage(drive, poster, allowFull = true, budgetMB = budgetMB)
            PlayBadge(Modifier.align(Alignment.BottomEnd).padding(6.dp))
        }
        entry.photo -> ThumbImage(drive, entry, allowFull = allowFull, budgetMB = budgetMB)
        entry.video -> Box(Modifier.fillMaxSize().background(Color(0xFF281F3D)), contentAlignment = Alignment.Center) {
            Icon(Icons.Default.Movie, null, tint = Color(0xFFD0BCFF), modifier = Modifier.size(34.dp))
            PlayBadge(Modifier.align(Alignment.BottomEnd).padding(6.dp))
        }
        else -> Box(Modifier.fillMaxSize().background(MaterialTheme.colorScheme.surfaceVariant), contentAlignment = Alignment.Center) {
            Icon(
                when {
                    entry.audio -> Icons.Default.MusicNote
                    entry.archive -> Icons.Default.FolderZip
                    entry.document -> Icons.Default.Description
                    else -> Icons.Default.InsertDriveFile
                },
                null,
                tint = MaterialTheme.colorScheme.onSurfaceVariant,
                modifier = Modifier.size(30.dp)
            )
        }
    }
}

@Composable
private fun PlayBadge(modifier: Modifier = Modifier) {
    Row(
        modifier.background(Color.Black.copy(alpha = 0.65f), RoundedCornerShape(999.dp)).padding(horizontal = 7.dp, vertical = 3.dp),
        verticalAlignment = Alignment.CenterVertically
    ) {
        Icon(Icons.Default.PlayArrow, null, tint = Color.White, modifier = Modifier.size(12.dp))
        Text("播放", color = Color.White, fontSize = 10.sp, fontWeight = FontWeight.SemiBold)
    }
}

// MARK: - Cloud Photos (River / Masonry Layout + Filters)

@Composable
private fun PhotosScreen(
    drive: Drive,
    albumRoot: String,
    allowFull: Boolean,
    budgetMB: Int,
    onGoFiles: () -> Unit,
    onOpenViewer: (Gallery, Int) -> Unit
) {
    if (albumRoot.isEmpty()) {
        Box(Modifier.fillMaxSize().padding(28.dp), contentAlignment = Alignment.Center) {
            ElevatedCard(shape = RoundedCornerShape(22.dp)) {
                Column(Modifier.padding(24.dp), horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(12.dp)) {
                    Icon(Icons.Default.PhotoLibrary, null, tint = MaterialTheme.colorScheme.primary, modifier = Modifier.size(48.dp))
                    Text("尚未设置时光相册目录", style = MaterialTheme.typography.titleMedium, fontWeight = FontWeight.SemiBold)
                    Text("前往「文件」页长按或点击菜单将任意照片目录设为时光相册。", style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
                    Button(onClick = onGoFiles) { Text("前往文件选择") }
                }
            }
        }
        return
    }

    var timeline by remember(drive, albumRoot) { mutableStateOf<Timeline?>(null) }
    var problem by remember { mutableStateOf<String?>(null) }
    var busy by remember { mutableStateOf(false) }
    var columns by rememberSaveable { mutableIntStateOf(4) }
    var filterMode by rememberSaveable { mutableIntStateOf(0) }
    var paused by rememberSaveable { mutableStateOf(false) }
    var restart by remember { mutableIntStateOf(0) }
    var refreshRequested by remember { mutableStateOf(false) }
    var retryRequested by remember { mutableStateOf(false) }
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    val db = drive.index
    val grid = rememberLazyListState()
    var revision by remember { mutableIntStateOf(0) }
    var loaded by remember { mutableStateOf(false) }

    var snapshotPage by remember(drive, albumRoot, filterMode) { mutableIntStateOf(-1) }
    LaunchedEffect(drive, albumRoot, filterMode, revision, loaded, busy) {
        if (loaded) try {
            val prior = timeline
            val start = snapshotPage
            val scanning = busy
            val mode = filterMode
            val next = withContext(Dispatchers.IO) {
                if (!scanning || prior == null || start < 0 || prior.slots.isEmpty()) db.timeline(mode)
                else {
                    val status = db.progress(prior)
                    if (shouldRefreshTimeline(start, status.pages, prior.slots.size)) db.timeline(mode)
                    else status
                }
            }
            if (next.slots !== prior?.slots) snapshotPage = next.pages
            timeline = next
        } catch (e: CancellationException) { throw e }
        catch (_: Exception) { problem = "索引读取失败，可在设置中清理后重建" }
    }
    LaunchedEffect(drive, albumRoot, paused, restart, lifecycle) {
        lifecycle.repeatOnLifecycle(Lifecycle.State.RESUMED) {
            problem = null
            snapshotPage = -1
            try {
                val forceRefresh = refreshRequested
                val retry = retryRequested
                withContext(Dispatchers.IO) { db.begin(albumRoot, forceRefresh, retry) }
                refreshRequested = false
                retryRequested = false
                loaded = true
                revision++
                if (paused) return@repeatOnLifecycle
                busy = true
                AlbumScanner(db) { job ->
                    drive.list(job.path, job.page, forceRefresh && job.page == 1, indexing = true, received = job.received)
                }.scan({ grid.isScrollInProgress }) { revision++ }
            } catch (e: CancellationException) { throw e }
            catch (e: Exception) {
                problem = when (e) {
                    is java.io.IOException -> "网络读取中断，已保留进度，请重试"
                    is android.database.sqlite.SQLiteFullException -> "本机索引空间不足，请检查存储空间"
                    else -> "索引读取失败（${e.javaClass.simpleName}），请重试"
                }
                Diagnostics.warn("Index", e.javaClass.simpleName)
            } finally {
                busy = false
                revision++
            }
        }
    }

    val data = timeline
    var period by rememberSaveable { mutableIntStateOf(0) }
    val groups = remember(data, period) { dateGroups(data?.days.orEmpty(), period) }
    val scrollScope = rememberCoroutineScope()
    val gallery = remember(data) { Gallery(slots = data?.slots ?: LongArray(0)) }
    Column(Modifier.fillMaxSize()) {
        Row(Modifier.fillMaxWidth().height(52.dp).padding(horizontal = 12.dp), verticalAlignment = Alignment.CenterVertically) {
            Column(Modifier.weight(1f)) {
                    Text("时光相册", style = MaterialTheme.typography.titleMedium, fontWeight = FontWeight.SemiBold)
                    Text(albumRoot, style = MaterialTheme.typography.labelSmall, maxLines = 1, overflow = TextOverflow.Ellipsis)
                }
            TextButton(onClick = { columns = if (columns >= 5) 2 else columns + 1 }) { Text("${columns}列") }
            if (busy || paused) {
                TextButton(onClick = { paused = !paused }) { Text(if (paused) "继续" else "暂停") }
            }
            IconButton(onClick = { paused = false; refreshRequested = true; restart++ }) {
                Icon(Icons.Default.Refresh, "重新扫描")
            }
        }
        Row(Modifier.fillMaxWidth().padding(horizontal = 12.dp), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            var choosing by remember { mutableStateOf(false) }
            Box {
                TextButton(onClick = { choosing = true }) { Text("按${listOf("日","月","年")[period]} ▾") }
                DropdownMenu(expanded = choosing, onDismissRequest = { choosing = false }) {
                    listOf("按日","按月","按年").forEachIndexed { i, label ->
                        DropdownMenuItem(text = { Text(label) }, onClick = { choosing = false; period = i; scrollScope.launch { grid.scrollToItem(0) } })
                    }
                }
            }
            listOf("全部", "照片", "视频").forEachIndexed { idx, label ->
                FilterChip(selected = filterMode == idx, onClick = { filterMode = idx }, label = { Text(label) })
            }
        }
        if (busy) LinearProgressIndicator(Modifier.fillMaxWidth())
        val status = when {
            paused -> "已暂停"
            busy -> "正在索引"
            data == null -> "读取本地索引"
            problem != null || data.failed > 0 || data.more -> "尚未读完"
            else -> "索引完成"
        }
        Row(Modifier.padding(horizontal = 12.dp, vertical = 5.dp), verticalAlignment = Alignment.CenterVertically) {
            Text("$status · ${gallery.size} 项 · ${data?.pages ?: 0} 页", Modifier.weight(1f), style = MaterialTheme.typography.labelMedium)
            if ((data?.failed ?: 0) > 0 || problem != null) TextButton(onClick = {
                paused = false; retryRequested = true; restart++
            }) { Text("重试 ${data?.failed ?: 0} 个目录") }
        }
        if (data != null && (data.more || data.failed > 0)) {
            Text("待扫 ${data.waiting} 个目录 · 失败 ${data.failed} 个目录", Modifier.padding(horizontal = 12.dp), style = MaterialTheme.typography.labelSmall)
        }
        problem?.let { Text(it, Modifier.padding(horizontal = 12.dp), style = MaterialTheme.typography.labelMedium) }
        Box(Modifier.fillMaxSize()) {
        BoxWithConstraints(Modifier.fillMaxSize()) {
            val rowWidth = maxWidth.value
            val density = if (maxWidth >= 580.dp) (columns * 1.5f).toInt() else columns
            val starts = remember(groups, density) {
                var n = 0
                IntArray(groups.size) { g ->
                    val header = n
                    n += 1 + (groups[g].count + density - 1) / density
                    header
                }
            }
            LazyColumn(
                state = grid, modifier = Modifier.fillMaxSize(),
                verticalArrangement = Arrangement.spacedBy(2.dp)
            ) {
                if (data != null) groups.forEach { group ->
                    item(key = "hdr_${group.date}") {
                        Text("${group.date} · ${group.count} 项", Modifier.padding(horizontal = 10.dp, vertical = 8.dp),
                            style = MaterialTheme.typography.titleSmall, fontWeight = FontWeight.SemiBold)
                    }
                    items(count = (group.count + density - 1) / density,
                        key = { data.slots[group.start + it * density] }) { row ->
                        val start = group.start + row * density
                        val count = minOf(density, group.count - row * density)
                        val ratios = remember(gallery, start, count) { mutableStateListOf<Float>().apply { repeat(count) { add(1f) } } }
                        val height = photoRowHeight(rowWidth, density, ratios)
                        Row(Modifier.fillMaxWidth().height(height.dp), horizontalArrangement = Arrangement.spacedBy(2.dp)) {
                            repeat(count) { n ->
                                val idx = start + n
                                val entry = gallery.at(drive, idx)
                                Box(Modifier.width((height * ratios[n]).dp).fillMaxHeight().clipToBounds()
                                    .background(MaterialTheme.colorScheme.surfaceVariant)
                                    .clickable(enabled = entry != null) { onOpenViewer(gallery, idx) },
                                    contentAlignment = Alignment.Center) {
                                    if (entry != null && (entry.photo || entry.thumb.isNotBlank())) {
                                        ThumbImage(drive, entry, allowFull, budgetMB, onRatio = { if (ratios[n] != it) ratios[n] = it })
                                    }
                                    if (entry?.video == true) Icon(Icons.Default.PlayCircleOutline, "视频", Modifier.size(26.dp))
                                }
                            }
                        }
                    }
                }
            }
            if (groups.size > 1) {
                var target by remember(groups) { mutableIntStateOf(-1) }
                val current by remember(groups, starts) { derivedStateOf {
                    val found = run {
                        var low = 0
                        var high = groups.lastIndex
                        while (low <= high) {
                            val m = (low + high) ushr 1
                            if (starts[m] <= grid.firstVisibleItemIndex) low = m+1 else high = m-1
                        }
                        high.coerceAtLeast(0)
                    }
                    found
                } }
                val active = if (target in groups.indices) target else current
                val date = groups[active].date
                val label = if (date.length >= 7) date.take(4)+"年"+date.substring(5,7)+"月" else date
                val years = remember(groups) { groups.indices.filter { it == 0 || groups[it].date.take(4) != groups[it-1].date.take(4) } }
                BoxWithConstraints(Modifier.align(Alignment.CenterEnd).fillMaxHeight().width(44.dp)) {
                    val travel = (maxHeight - 44.dp).coerceAtLeast(0.dp)
                    val y = travel * (active.toFloat() / groups.lastIndex)
                    if (target >= 0) {
                        var last = -40.dp
                        for (i in years) {
                            val top = travel * (i.toFloat() / groups.lastIndex)
                            if (top - last >= 32.dp && (top < y - 36.dp || top > y + 36.dp)) {
                                last = top
                                Text(groups[i].date.take(4), Modifier.offset(x=(-51).dp, y=top+10.dp)
                                    .background(MaterialTheme.colorScheme.surface.copy(alpha=.90f), CircleShape)
                                    .padding(horizontal=7.dp, vertical=3.dp), fontSize=11.sp, maxLines=1)
                            }
                        }
                    }
                    if (target >= 0 || grid.isScrollInProgress) {
                        Box(Modifier.align(Alignment.TopEnd).offset(x=(-46).dp, y=y+4.dp).wrapContentWidth(Alignment.End, unbounded=true)) {
                            Surface(shape=CircleShape, color=MaterialTheme.colorScheme.surface.copy(alpha=.96f), shadowElevation=3.dp) {
                                Text(label, Modifier.padding(horizontal=14.dp, vertical=8.dp), style=MaterialTheme.typography.labelLarge, maxLines=1)
                            }
                        }
                    }
                    // Capture only the handle, leaving the last photo column tappable.
                    Box(Modifier.offset(y=y).size(44.dp).pointerInput(groups, travel, starts) {
                        awaitEachGesture {
                            val down = awaitFirstDown()
                            down.consume()
                            val start = current
                            target = start
                            var delta = 0f
                            try {
                                do {
                                    val change = awaitPointerEvent().changes.firstOrNull { it.id == down.id } ?: break
                                    delta += change.position.y - change.previousPosition.y
                                    change.consume()
                                    val fraction = start.toFloat()/groups.lastIndex + delta/travel.toPx().coerceAtLeast(1f)
                                    val i = (fraction.coerceIn(0f,1f)*groups.lastIndex + .5f).toInt()
                                    if (i != target) {
                                        target = i
                                        grid.requestScrollToItem(starts[i])
                                    }
                                } while (change.pressed)
                            } finally { target = -1 }
                        }
                    }, contentAlignment=Alignment.CenterEnd) {
                        Surface(shape=CircleShape, shadowElevation=3.dp, color=MaterialTheme.colorScheme.surface.copy(alpha=.94f)) {
                            Column(Modifier.padding(horizontal=6.dp, vertical=4.dp)) {
                                Icon(Icons.Default.KeyboardArrowUp, "拖动浏览日期", Modifier.size(16.dp))
                                Icon(Icons.Default.KeyboardArrowDown, null, Modifier.size(16.dp))
                            }
                        }
                    }
                }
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
                                    runCatching { drive.mkdir(target) }
                                        .onSuccess {
                                            drive.directories.memory.remove(setOf(current))
                                            newFolderName = ""
                                            showNewFolder = false
                                            current = target
                                        }
                                        .onFailure { errText = "新建失败：${it.message}" }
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
