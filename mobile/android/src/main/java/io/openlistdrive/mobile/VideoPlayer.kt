// Gesture controls, vertical brightness/volume sliders, double-tap seek, long-press 2x boost,
// Skip Intro/Outro, Continue Watching persistence, live DandanPlay danmaku overlay, and Wyzie subtitle search
// adapted from NextPlayerCloud/NeoPlayer (Apache 2.0) & user's NeoPlayer 1.7.3 (live.alist.mpv).

package io.openlistdrive.mobile

import android.content.Context
import android.content.pm.ActivityInfo
import android.media.AudioManager
import androidx.activity.compose.LocalActivity
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.detectDragGestures
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.VolumeDown
import androidx.compose.material.icons.automirrored.filled.VolumeOff
import androidx.compose.material.icons.automirrored.filled.VolumeUp
import androidx.compose.material.icons.filled.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.*
import androidx.compose.ui.draw.clip
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.Shadow
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.IntOffset
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.viewinterop.AndroidView
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.media3.common.*
import androidx.media3.exoplayer.DefaultLoadControl
import androidx.media3.exoplayer.ExoPlayer
import androidx.media3.ui.AspectRatioFrameLayout
import androidx.media3.ui.PlayerView
import io.openlistdrive.shared.MediaTitleParser
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import org.json.JSONObject
import java.util.Locale
import kotlin.math.abs
import kotlin.math.roundToInt

internal fun videoTime(ms: Long): String {
    if (ms < 0) return "--:--"
    val seconds = ms / 1000
    return if (seconds >= 3600) String.format(Locale.ROOT, "%d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60)
    else String.format(Locale.ROOT, "%02d:%02d", seconds / 60, seconds % 60)
}

internal data class VideoProgressRecord(
    val path: String,
    val posMs: Long,
    val durMs: Long,
    val updatedAt: Long
) {
    val fraction: Float get() = if (durMs > 0) (posMs.toFloat() / durMs).coerceIn(0f, 1f) else 0f
}

internal object NeoProgressStore {
    private const val PREF_NAME = "neo_playback_progress_v1"

    fun save(ctx: Context, siteId: String, remotePath: String, posMs: Long, durMs: Long) {
        if (durMs <= 0L || posMs < 0L) return
        val prefs = ctx.getSharedPreferences(PREF_NAME, Context.MODE_PRIVATE)
        val obj = JSONObject()
            .put("path", remotePath)
            .put("posMs", posMs)
            .put("durMs", durMs)
            .put("updatedAt", System.currentTimeMillis())
        prefs.edit().putString("${siteId}|${remotePath}", obj.toString()).apply()
        val posSec = posMs / 1000.0
        val durSec = durMs / 1000.0
        if (posSec > 3.0) {
            Thread {
                runCatching { AndroidGlassEngineClient.postVideoProgress(siteId, remotePath, posSec, durSec) }
            }.start()
        }
    }

    fun load(ctx: Context, siteId: String, remotePath: String): VideoProgressRecord? {
        val prefs = ctx.getSharedPreferences(PREF_NAME, Context.MODE_PRIVATE)
        val raw = prefs.getString("${siteId}|${remotePath}", null) ?: return null
        return runCatching {
            val o = JSONObject(raw)
            VideoProgressRecord(o.optString("path", remotePath), o.optLong("posMs", 0L), o.optLong("durMs", 0L), o.optLong("updatedAt", 0L))
        }.getOrNull()
    }

    fun listRecent(ctx: Context, siteId: String): Map<String, VideoProgressRecord> {
        val prefs = ctx.getSharedPreferences(PREF_NAME, Context.MODE_PRIVATE)
        val prefix = "$siteId|"
        val out = mutableMapOf<String, VideoProgressRecord>()
        for ((k, v) in prefs.all) {
            if (!k.startsWith(prefix) || v !is String) continue
            runCatching {
                val o = JSONObject(v)
                val p = o.optString("path")
                if (p.isNotBlank()) {
                    out[p] = VideoProgressRecord(p, o.optLong("posMs", 0L), o.optLong("durMs", 0L), o.optLong("updatedAt", 0L))
                }
            }
        }
        return out
    }

    fun saveMatchedDanmakuEpisode(ctx: Context, remotePath: String, episodeId: Long) {
        ctx.getSharedPreferences(PREF_NAME, Context.MODE_PRIVATE)
            .edit().putLong("danmu_ep|$remotePath", episodeId).apply()
    }

    fun loadMatchedDanmakuEpisode(ctx: Context, remotePath: String): Long =
        ctx.getSharedPreferences(PREF_NAME, Context.MODE_PRIVATE).getLong("danmu_ep|$remotePath", 0L)
}

private enum class NeoGestureMode { NONE, BRIGHTNESS, VOLUME, SEEK }

@Composable
private fun NeoVerticalSliderHud(
    fraction: Float,
    percentText: String,
    icon: androidx.compose.ui.graphics.vector.ImageVector,
    modifier: Modifier = Modifier
) {
    val coerced = fraction.coerceIn(0f, 1f)
    val animatedHeight by animateFloatAsState(coerced, label = "neoVSlider")
    Surface(
        modifier = modifier,
        shape = RoundedCornerShape(20.dp),
        color = Color.Black.copy(alpha = 0.62f),
        contentColor = Color.White,
        border = BorderStroke(1.dp, Color.White.copy(alpha = 0.2f))
    ) {
        Column(
            modifier = Modifier.padding(horizontal = 12.dp, vertical = 14.dp),
            horizontalAlignment = Alignment.CenterHorizontally,
            verticalArrangement = Arrangement.spacedBy(8.dp)
        ) {
            Text(percentText, style = MaterialTheme.typography.labelSmall, fontWeight = FontWeight.SemiBold)
            Box(
                modifier = Modifier
                    .height(116.dp)
                    .width(22.dp)
                    .clip(RoundedCornerShape(11.dp))
                    .background(Color.White.copy(alpha = 0.16f))
                    .border(1.dp, Color.White.copy(alpha = 0.25f), RoundedCornerShape(11.dp)),
                contentAlignment = Alignment.BottomCenter
            ) {
                Box(
                    Modifier
                        .fillMaxWidth()
                        .fillMaxHeight(animatedHeight)
                        .background(Color(0xFF56CCF2))
                )
            }
            Icon(icon, contentDescription = null, modifier = Modifier.size(18.dp))
        }
    }
}

@Composable
private fun LiveDanmakuLayer(
    comments: List<DanmakuCommentDto>,
    positionMs: Long,
    modifier: Modifier = Modifier
) {
    if (comments.isEmpty()) return
    val posSec = positionMs / 1000.0
    val scrollWindowSec = 8.0
    // Only render comments active in the current 8-second window (max 24 simultaneous lines for silky 60fps)
    val active = remember(comments, positionMs / 100L) {
        comments.filter { posSec >= it.timeSec && posSec <= it.timeSec + scrollWindowSec }.take(24)
    }
    if (active.isEmpty()) return

    BoxWithConstraints(modifier = modifier.fillMaxSize()) {
        val wPx = constraints.maxWidth.toFloat().coerceAtLeast(1f)
        val hPx = constraints.maxHeight.toFloat().coerceAtLeast(1f)
        val laneCount = 7
        val laneHeight = (hPx * 0.56f) / laneCount

        active.forEachIndexed { idx, c ->
            val progress = ((posSec - c.timeSec) / scrollWindowSec).toFloat().coerceIn(0f, 1f)
            val lane = abs(c.text.hashCode() + idx) % laneCount
            val yPx = (24f + lane * laneHeight).roundToInt()
            val xPx = when (c.mode) {
                4, 5 -> (wPx * 0.25f).roundToInt()
                else -> (wPx * (1.02f - progress * 1.45f)).roundToInt()
            }
            val color = Color((0xFF000000L or (c.color.toLong() and 0xFFFFFFL)).toInt())
            Text(
                text = c.text,
                color = color,
                fontSize = 15.sp,
                fontWeight = FontWeight.SemiBold,
                maxLines = 1,
                softWrap = false,
                style = TextStyle(shadow = Shadow(Color.Black.copy(alpha = 0.85f), Offset(1.5f, 1.5f), 3f)),
                modifier = Modifier.offset { IntOffset(xPx, yPx) }
            )
        }
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@androidx.annotation.OptIn(androidx.media3.common.util.UnstableApi::class)
@Composable
internal fun NativePlayerStage(drive: Drive, entry: Entry, onClose: () -> Unit, compatibility: () -> Unit) = key(drive, entry.path) {
    val context = LocalContext.current
    val owner = LocalLifecycleOwner.current
    val activity = LocalActivity.current
    val wide = LocalPlayerWide.current
    val scope = rememberCoroutineScope()
    val audioManager = remember(context) { context.getSystemService(Context.AUDIO_SERVICE) as AudioManager }
    val maxVolume = remember(audioManager) { audioManager.getStreamMaxVolume(AudioManager.STREAM_MUSIC).coerceAtLeast(1) }
    val parentFolder = remember(entry.path) { entry.path.substringBeforeLast('/', "/") }
    val parsedTitle = remember(entry.name) { MediaTitleParser.parse(entry.name) }

    val engine = remember(owner) {
        val source = androidx.media3.datasource.okhttp.OkHttpDataSource.Factory(drive.videoClient)
        ExoPlayer.Builder(context)
            .setMediaSourceFactory(androidx.media3.exoplayer.source.DefaultMediaSourceFactory(source))
            .setRenderersFactory(androidx.media3.exoplayer.DefaultRenderersFactory(context).setEnableDecoderFallback(true))
            .setSeekBackIncrementMs(10_000)
            .setSeekForwardIncrementMs(10_000)
            .setLoadControl(DefaultLoadControl.Builder()
                .setBufferDurationsMs(2500, 12000, 700, 1300)
                .setTargetBufferBytes(10 * 1024 * 1024)
                .setPrioritizeTimeOverSizeThresholds(false).build())
            .build().apply {
                setAudioAttributes(AudioAttributes.DEFAULT, true)
                setHandleAudioBecomingNoisy(true)
                setMediaItem(MediaItem.fromUri(drive.link(entry).toString()))
            }
    }
    var visible by remember { mutableStateOf(true) }
    var locked by remember { mutableStateOf(false) }
    var zoom by remember { mutableStateOf(false) }
    var speed by remember { mutableFloatStateOf(1f) }
    var isSpeedBoosting by remember { mutableStateOf(false) }
    var elapsed by remember { mutableLongStateOf(0L) }
    var length by remember { mutableLongStateOf(C.TIME_UNSET) }
    var scrub by remember { mutableStateOf<Float?>(null) }
    var seekable by remember { mutableStateOf(false) }
    var playing by remember { mutableStateOf(false) }
    var buffering by remember { mutableStateOf(true) }
    var failure by remember { mutableStateOf<String?>(null) }
    var showTrackSheet by remember { mutableStateOf(false) }

    // NeoPlayer Skip Intro/Outro + Danmaku + Online Subtitles state
    var skipCfg by remember { mutableStateOf<SkipConfigDto?>(null) }
    var danmakuEnabled by remember { mutableStateOf(false) }
    var danmakuLoading by remember { mutableStateOf(false) }
    var danmakuComments by remember { mutableStateOf<List<DanmakuCommentDto>>(emptyList()) }
    var danmakuToast by remember { mutableStateOf<String?>(null) }
    var wyzieLoading by remember { mutableStateOf(false) }
    var wyzieSubs by remember { mutableStateOf<List<WyzieSubtitleDto>>(emptyList()) }
    var wyzieStatus by remember { mutableStateOf<String?>(null) }

    // Load Skip Intro/Outro config & auto-resume saved progress
    LaunchedEffect(entry.path) {
        withContext(Dispatchers.IO) {
            skipCfg = AndroidGlassEngineClient.getSkipConfig(parentFolder)
        }
        val saved = NeoProgressStore.load(context, drive.siteId, entry.path)
        if (saved != null && saved.posMs > 5_000L && saved.fraction < 0.95f) {
            engine.seekTo(saved.posMs)
            elapsed = saved.posMs
            danmakuToast = "已从上次观看位置 ${videoTime(saved.posMs)} 继续播放"
        }
    }

    LaunchedEffect(danmakuToast) {
        if (danmakuToast != null) {
            delay(2600)
            danmakuToast = null
        }
    }

    // NeoPlayer Gesture HUD states
    var brightnessHud by remember { mutableStateOf<Float?>(null) }
    var volumeHud by remember { mutableStateOf<Float?>(null) }
    var seekDeltaHud by remember { mutableStateOf<Pair<Long, Long>?>(null) }
    var doubleTapBadge by remember { mutableStateOf<String?>(null) }

    var interaction by remember { mutableIntStateOf(0) }
    LaunchedEffect(wide, playing, buffering, visible, scrub, interaction, locked) {
        if (playing && !buffering && visible && scrub == null && !showTrackSheet) {
            delay(3500)
            visible = false
        }
    }
    LaunchedEffect(doubleTapBadge) {
        if (doubleTapBadge != null) {
            delay(700)
            doubleTapBadge = null
        }
    }

    DisposableEffect(engine) {
        val listener = object : Player.Listener {
            override fun onPlayerError(error: PlaybackException) {
                val chain = generateSequence<Throwable>(error) { it.cause }.take(6).toList()
                val status = chain.filterIsInstance<androidx.media3.datasource.HttpDataSource.InvalidResponseCodeException>()
                    .firstOrNull()?.responseCode
                val causes = chain.joinToString(">") { it.javaClass.simpleName }
                Diagnostics.warn("Player", "Media3 ${error.errorCodeName} http=$status causes=$causes freeMiB=${Runtime.getRuntime().freeMemory()/1048576}")
            }
            override fun onEvents(player: Player, events: Player.Events) {
                playing = player.playWhenReady && player.playbackState != Player.STATE_ENDED && player.playerError == null
                buffering = player.playbackState == Player.STATE_BUFFERING
                length = player.duration
                seekable = player.isCurrentMediaItemSeekable && length > 0
                failure = player.playerError?.errorCodeName
                if (!playing) visible = true
            }
        }
        var firstResume = true
        val lifecycle = LifecycleEventObserver { _, event ->
            if (event == Lifecycle.Event.ON_PAUSE) {
                NeoProgressStore.save(context, drive.siteId, entry.path, engine.currentPosition, engine.duration)
                engine.pause()
            }
            if (event == Lifecycle.Event.ON_RESUME && firstResume) {
                firstResume = false
                engine.play()
            }
        }
        engine.addListener(listener)
        engine.prepare()
        owner.lifecycle.addObserver(lifecycle)
        onDispose {
            NeoProgressStore.save(context, drive.siteId, entry.path, engine.currentPosition, engine.duration)
            owner.lifecycle.removeObserver(lifecycle)
            engine.removeListener(listener)
            engine.release()
        }
    }
    LaunchedEffect(engine, visible, danmakuEnabled, skipCfg) {
        while (visible || danmakuEnabled || (skipCfg != null && ((skipCfg?.introSec ?: 0) > 0 || (skipCfg?.outroSec ?: 0) > 0))) {
            elapsed = engine.currentPosition.coerceAtLeast(0)
            delay(if (danmakuEnabled) 100 else 300)
        }
    }
    fun toggle() {
        if (playing) engine.pause() else {
            if (engine.playbackState == Player.STATE_ENDED) engine.seekTo(0)
            if (engine.playerError != null) engine.prepare()
            engine.play()
        }
    }

    fun toggleDanmaku() {
        if (danmakuEnabled) {
            danmakuEnabled = false
            return
        }
        if (danmakuComments.isNotEmpty()) {
            danmakuEnabled = true
            return
        }
        if (danmakuLoading) return
        danmakuLoading = true
        danmakuToast = "正在从弹弹play检索弹幕…"
        scope.launch(Dispatchers.IO) {
            val savedEp = NeoProgressStore.loadMatchedDanmakuEpisode(context, entry.path)
            val epId = if (savedEp > 0L) savedEp else {
                val eps = AndroidGlassEngineClient.searchDanmakuEpisodes(parsedTitle.cleanTitle, parsedTitle.episode?.toString().orEmpty()).getOrNull().orEmpty()
                eps.firstOrNull()?.episodeId ?: 0L
            }
            val comments = if (epId > 0L) AndroidGlassEngineClient.fetchDanmakuComments(epId).getOrNull().orEmpty() else emptyList()
            withContext(Dispatchers.Main) {
                danmakuLoading = false
                if (comments.isNotEmpty()) {
                    danmakuComments = comments
                    danmakuEnabled = true
                    danmakuToast = "已加载 ${comments.size} 条弹弹play弹幕"
                } else {
                    danmakuToast = "未自动匹配到弹幕，可在媒体详情页手动匹配番剧"
                }
            }
        }
    }

    Box(Modifier.fillMaxSize().background(Color.Black), contentAlignment = Alignment.Center) {
        AndroidView(
            factory = { PlayerView(it).apply {
                useController = false
                contentDescription = "全屏视频画面"
            } },
            update = {
                it.player = engine
                it.resizeMode = if (zoom) AspectRatioFrameLayout.RESIZE_MODE_ZOOM else AspectRatioFrameLayout.RESIZE_MODE_FIT
            },
            onRelease = { it.player = null },
            modifier = Modifier.fillMaxSize()
        )

        // Live Danmaku Overlay
        if (danmakuEnabled && danmakuComments.isNotEmpty()) {
            LiveDanmakuLayer(comments = danmakuComments, positionMs = elapsed)
        }

        // NeoPlayer-style Gesture Surface
        Box(
            Modifier
                .matchParentSize()
                .pointerInput(engine, locked) {
                    detectTapGestures(
                        onTap = { visible = !visible },
                        onDoubleTap = { offset ->
                            if (locked) return@detectTapGestures
                            val w = size.width.toFloat().coerceAtLeast(1f)
                            when {
                                offset.x < w * 0.30f && seekable -> {
                                    engine.seekBack()
                                    doubleTapBadge = "« -10 秒"
                                }
                                offset.x > w * 0.70f && seekable -> {
                                    engine.seekForward()
                                    doubleTapBadge = "+10 秒 »"
                                }
                                else -> toggle()
                            }
                        },
                        onLongPress = {
                            if (locked || !playing) return@detectTapGestures
                            isSpeedBoosting = true
                            engine.setPlaybackSpeed(2.0f)
                        },
                        onPress = {
                            tryAwaitRelease()
                            if (isSpeedBoosting) {
                                isSpeedBoosting = false
                                engine.setPlaybackSpeed(speed)
                            }
                        }
                    )
                }
                .pointerInput(engine, locked, seekable, length) {
                    if (locked) return@pointerInput
                    var mode = NeoGestureMode.NONE
                    var startBrightness = 0.5f
                    var startVolFrac = 0.5f
                    var startPosMs = 0L
                    var accumX = 0f
                    var accumY = 0f
                    detectDragGestures(
                        onDragStart = {
                            mode = NeoGestureMode.NONE
                            accumX = 0f; accumY = 0f
                            val lp = activity?.window?.attributes
                            startBrightness = (lp?.screenBrightness?.takeIf { it >= 0f } ?: 0.5f).coerceIn(0.02f, 1f)
                            startVolFrac = audioManager.getStreamVolume(AudioManager.STREAM_MUSIC).toFloat() / maxVolume
                            startPosMs = engine.currentPosition.coerceAtLeast(0L)
                        },
                        onDragEnd = {
                            seekDeltaHud?.let { (_, target) ->
                                if (seekable) {
                                    elapsed = target
                                    engine.seekTo(target)
                                }
                            }
                            brightnessHud = null; volumeHud = null; seekDeltaHud = null; mode = NeoGestureMode.NONE
                        },
                        onDragCancel = {
                            brightnessHud = null; volumeHud = null; seekDeltaHud = null; mode = NeoGestureMode.NONE
                        },
                        onDrag = { change, dragAmount ->
                            change.consume()
                            accumX += dragAmount.x
                            accumY += dragAmount.y
                            if (mode == NeoGestureMode.NONE && (abs(accumX) > 18f || abs(accumY) > 18f)) {
                                mode = if (abs(accumX) > abs(accumY)) NeoGestureMode.SEEK
                                else if (change.position.x < size.width * 0.5f) NeoGestureMode.BRIGHTNESS
                                else NeoGestureMode.VOLUME
                            }
                            when (mode) {
                                NeoGestureMode.BRIGHTNESS -> {
                                    val delta = -accumY / (size.height.toFloat().coerceAtLeast(400f) * 0.65f)
                                    val next = (startBrightness + delta).coerceIn(0.02f, 1f)
                                    activity?.window?.let { win -> win.attributes = win.attributes.apply { screenBrightness = next } }
                                    brightnessHud = next
                                }
                                NeoGestureMode.VOLUME -> {
                                    val delta = -accumY / (size.height.toFloat().coerceAtLeast(400f) * 0.65f)
                                    val next = (startVolFrac + delta).coerceIn(0f, 1f)
                                    audioManager.setStreamVolume(AudioManager.STREAM_MUSIC, (next * maxVolume).toInt().coerceIn(0, maxVolume), 0)
                                    volumeHud = next
                                }
                                NeoGestureMode.SEEK -> {
                                    if (seekable && length > 0) {
                                        val deltaMs = (accumX / size.width.toFloat().coerceAtLeast(400f) * 90_000f).toLong()
                                        seekDeltaHud = deltaMs to (startPosMs + deltaMs).coerceIn(0L, length)
                                    }
                                }
                                NeoGestureMode.NONE -> Unit
                            }
                        }
                    )
                }
        )

        // NeoPlayer Floating Skip Intro / Skip Outro Pill
        val introMs = (skipCfg?.introSec ?: 0) * 1000L
        val outroMs = (skipCfg?.outroSec ?: 0) * 1000L
        val showSkipIntro = seekable && introMs > 0L && elapsed in 1_000L until introMs
        val showSkipOutro = seekable && outroMs > 0L && length > outroMs + 5_000L && elapsed >= length - outroMs && elapsed < length - 2_000L
        AnimatedVisibility(
            visible = (showSkipIntro || showSkipOutro) && !locked,
            enter = fadeIn(), exit = fadeOut(),
            modifier = Modifier.align(Alignment.BottomEnd).padding(end = 20.dp, bottom = 92.dp)
        ) {
            FilledTonalButton(
                onClick = {
                    val target = if (showSkipIntro) introMs else (length - 1_000L).coerceAtLeast(elapsed)
                    engine.seekTo(target)
                    elapsed = target
                },
                colors = ButtonDefaults.filledTonalButtonColors(containerColor = Color(0xCC0A84FF), contentColor = Color.White),
                shape = RoundedCornerShape(999.dp)
            ) {
                Icon(Icons.Default.SkipNext, null, modifier = Modifier.size(18.dp))
                Spacer(Modifier.width(4.dp))
                Text(if (showSkipIntro) "跳过片头 (${skipCfg?.introSec}s)" else "跳过片尾")
            }
        }

        // NeoPlayer Floating Gesture HUDs
        brightnessHud?.let { b ->
            NeoVerticalSliderHud(
                fraction = b,
                percentText = "${(b * 100).toInt()}%",
                icon = when { b < 0.33f -> Icons.Default.BrightnessLow; b < 0.66f -> Icons.Default.BrightnessMedium; else -> Icons.Default.BrightnessHigh },
                modifier = Modifier.align(Alignment.CenterStart).padding(start = 24.dp)
            )
        }
        volumeHud?.let { v ->
            NeoVerticalSliderHud(
                fraction = v,
                percentText = "${(v * 100).toInt()}%",
                icon = when { v <= 0.01f -> Icons.AutoMirrored.Filled.VolumeOff; v < 0.5f -> Icons.AutoMirrored.Filled.VolumeDown; else -> Icons.AutoMirrored.Filled.VolumeUp },
                modifier = Modifier.align(Alignment.CenterEnd).padding(end = 24.dp)
            )
        }
        seekDeltaHud?.let { (deltaMs, targetMs) ->
            val sign = if (deltaMs >= 0) "+" else ""
            Surface(shape = RoundedCornerShape(18.dp), color = Color.Black.copy(alpha = 0.72f), border = BorderStroke(1.dp, Color.White.copy(alpha = 0.2f))) {
                Text(
                    "${videoTime(targetMs)}  ($sign${deltaMs / 1000}s)",
                    color = Color.White, style = MaterialTheme.typography.titleMedium, fontWeight = FontWeight.Bold,
                    modifier = Modifier.padding(horizontal = 18.dp, vertical = 10.dp)
                )
            }
        }
        AnimatedVisibility(
            visible = isSpeedBoosting || doubleTapBadge != null || danmakuToast != null,
            enter = fadeIn(), exit = fadeOut(),
            modifier = Modifier.align(Alignment.TopCenter).padding(top = 58.dp)
        ) {
            Surface(shape = RoundedCornerShape(20.dp), color = Color.Black.copy(alpha = 0.72f), border = BorderStroke(1.dp, Color.White.copy(alpha = 0.25f))) {
                Text(
                    when {
                        isSpeedBoosting -> "» 2.0× 倍速快进中"
                        doubleTapBadge != null -> doubleTapBadge!!
                        else -> danmakuToast.orEmpty()
                    },
                    color = Color.White, style = MaterialTheme.typography.labelLarge, fontWeight = FontWeight.SemiBold,
                    modifier = Modifier.padding(horizontal = 14.dp, vertical = 7.dp)
                )
            }
        }

        if (buffering) CircularProgressIndicator(color = Color.White)
        failure?.let { code ->
            Column(horizontalAlignment = Alignment.CenterHorizontally) {
                val network = code.contains("NETWORK") || code.contains("HTTP")
                Text(if (network) "无法读取视频流，请检查网盘连接" else "视频播放失败", color = Color.White)
                Text(code, color = Color.White, style = MaterialTheme.typography.labelSmall)
                Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    Button(onClick = { engine.prepare(); engine.play() }) { Text("重试") }
                    Button(onClick = compatibility) { Text("切换 VLC 兼容播放") }
                }
            }
        }

        CompositionLocalProvider(LocalContentColor provides Color.White) {
            if (visible && locked) {
                FilledTonalIconButton(
                    onClick = { locked = false; interaction++ },
                    colors = IconButtonDefaults.filledTonalIconButtonColors(containerColor = Color.Black.copy(alpha = 0.65f), contentColor = Color.White),
                    modifier = Modifier.align(Alignment.CenterStart).padding(start = 18.dp)
                ) {
                    Icon(Icons.Default.Lock, "解锁屏幕")
                }
            } else if (visible) {
                // Top Bar
                Row(
                    Modifier
                        .align(Alignment.TopCenter)
                        .fillMaxWidth()
                        .background(Brush.verticalGradient(listOf(Color.Black.copy(alpha = 0.76f), Color.Transparent)))
                        .displayCutoutPadding()
                        .padding(horizontal = 8.dp, vertical = 4.dp),
                    verticalAlignment = Alignment.CenterVertically
                ) {
                    IconButton(onClick = onClose) { Icon(Icons.Default.Close, "关闭") }
                    Text(entry.name, maxLines = 1, overflow = TextOverflow.Ellipsis, style = MaterialTheme.typography.titleSmall, modifier = Modifier.weight(1f))
                    TextButton(onClick = { toggleDanmaku(); interaction++ }) {
                        Text(if (danmakuLoading) "弹…" else if (danmakuEnabled) "弹幕开" else "弹幕", color = if (danmakuEnabled) Color(0xFF56CCF2) else Color.White)
                    }
                    IconButton(onClick = { showTrackSheet = true; interaction++ }) { Icon(Icons.Default.Subtitles, "音轨与字幕") }
                    IconButton(onClick = { locked = true }) { Icon(Icons.Default.LockOpen, "锁屏防误触") }
                    if (failure == null) TextButton(onClick = compatibility) { Text("VLC", color = Color.White) }
                }

                // Bottom Controls
                Column(
                    Modifier
                        .align(Alignment.BottomCenter)
                        .fillMaxWidth()
                        .displayCutoutPadding()
                        .background(Brush.verticalGradient(listOf(Color.Transparent, Color.Black.copy(alpha = 0.86f))))
                        .padding(horizontal = 12.dp, vertical = 4.dp)
                ) {
                    Row(verticalAlignment = Alignment.CenterVertically) {
                        Text(videoTime(scrub?.let { (it * length).toLong() } ?: elapsed), style = MaterialTheme.typography.labelMedium)
                        Slider(
                            value = scrub ?: if (length > 0) (elapsed.toFloat() / length).coerceIn(0f, 1f) else 0f,
                            enabled = seekable,
                            onValueChange = { scrub = it },
                            onValueChangeFinished = {
                                val fraction = scrub
                                if (fraction != null && seekable) {
                                    elapsed = (fraction * length).toLong().coerceIn(0L, length)
                                    engine.seekTo(elapsed)
                                }
                                scrub = null
                            },
                            modifier = Modifier.weight(1f).padding(horizontal = 8.dp),
                            colors = SliderDefaults.colors(thumbColor = Color.White, activeTrackColor = Color(0xFF56CCF2))
                        )
                        Text(videoTime(length), style = MaterialTheme.typography.labelMedium)
                    }
                    Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.SpaceEvenly) {
                        IconButton(enabled = seekable, onClick = { interaction++; engine.seekBack() }) { Icon(Icons.Default.Replay10, "后退十秒") }
                        IconButton(onClick = { toggle() }) {
                            Icon(if (playing) Icons.Default.Pause else Icons.Default.PlayArrow, if (playing) "暂停" else "播放", Modifier.size(34.dp))
                        }
                        IconButton(enabled = seekable, onClick = { interaction++; engine.seekForward() }) { Icon(Icons.Default.Forward10, "前进十秒") }
                        TextButton(onClick = {
                            val speeds = listOf(1f, 1.25f, 1.5f, 2f, 0.75f)
                            speed = speeds[(speeds.indexOf(speed) + 1) % speeds.size]
                            interaction++
                            engine.setPlaybackSpeed(speed)
                        }) { Text("${speed}×", color = Color.White) }
                        IconButton(onClick = { interaction++; zoom = !zoom }) {
                            Icon(if (zoom) Icons.Default.FitScreen else Icons.Default.CropFree, "适应画面或填满")
                        }
                        IconButton(onClick = {
                            activity?.requestedOrientation = if (wide) ActivityInfo.SCREEN_ORIENTATION_PORTRAIT else ActivityInfo.SCREEN_ORIENTATION_SENSOR_LANDSCAPE
                        }) {
                            Icon(if (wide) Icons.Default.FullscreenExit else Icons.Default.Fullscreen, if (wide) "退出横屏" else "横屏全屏")
                        }
                    }
                }
            }
        }
    }

    // NeoPlayer Audio, Subtitle & Wyzie Online Subtitle Sheet
    if (showTrackSheet) {
        val groups = engine.currentTracks.groups
        val audioGroups = groups.filter { it.type == C.TRACK_TYPE_AUDIO }
        val textGroups = groups.filter { it.type == C.TRACK_TYPE_TEXT }
        ModalBottomSheet(onDismissRequest = { showTrackSheet = false }) {
            Column(Modifier.fillMaxWidth().padding(horizontal = 20.dp, vertical = 8.dp), verticalArrangement = Arrangement.spacedBy(10.dp)) {
                Text("音轨、字幕与在线搜字幕", style = MaterialTheme.typography.titleMedium, fontWeight = FontWeight.Bold)
                Text("音轨（${audioGroups.size}）", style = MaterialTheme.typography.labelLarge, color = MaterialTheme.colorScheme.primary)
                if (audioGroups.isEmpty()) Text("默认单音轨", style = MaterialTheme.typography.bodySmall)
                LazyColumn(Modifier.heightIn(max = 120.dp)) {
                    items(audioGroups) { g ->
                        val fmt = g.getTrackFormat(0)
                        val lbl = listOfNotNull(fmt.label, fmt.language, fmt.sampleMimeType).joinToString(" · ").ifBlank { "音轨" }
                        Row(
                            Modifier.fillMaxWidth().clickable {
                                engine.trackSelectionParameters = engine.trackSelectionParameters.buildUpon()
                                    .setOverrideForType(TrackSelectionOverride(g.mediaTrackGroup, 0)).build()
                                showTrackSheet = false
                            }.padding(vertical = 8.dp),
                            verticalAlignment = Alignment.CenterVertically
                        ) {
                            RadioButton(selected = g.isSelected, onClick = null)
                            Spacer(Modifier.width(8.dp))
                            Text(lbl, style = MaterialTheme.typography.bodyMedium)
                        }
                    }
                }
                Text("内嵌字幕（${textGroups.size}）", style = MaterialTheme.typography.labelLarge, color = MaterialTheme.colorScheme.primary)
                Row(
                    Modifier.fillMaxWidth().clickable {
                        engine.trackSelectionParameters = engine.trackSelectionParameters.buildUpon()
                            .setTrackTypeDisabled(C.TRACK_TYPE_TEXT, true).build()
                        showTrackSheet = false
                    }.padding(vertical = 4.dp),
                    verticalAlignment = Alignment.CenterVertically
                ) {
                    RadioButton(selected = textGroups.none { it.isSelected }, onClick = null)
                    Spacer(Modifier.width(8.dp))
                    Text("关闭字幕", style = MaterialTheme.typography.bodyMedium)
                }
                LazyColumn(Modifier.heightIn(max = 110.dp)) {
                    items(textGroups) { g ->
                        val fmt = g.getTrackFormat(0)
                        val lbl = listOfNotNull(fmt.label, fmt.language, fmt.sampleMimeType).joinToString(" · ").ifBlank { "字幕轨" }
                        Row(
                            Modifier.fillMaxWidth().clickable {
                                engine.trackSelectionParameters = engine.trackSelectionParameters.buildUpon()
                                    .setTrackTypeDisabled(C.TRACK_TYPE_TEXT, false)
                                    .setOverrideForType(TrackSelectionOverride(g.mediaTrackGroup, 0)).build()
                                showTrackSheet = false
                            }.padding(vertical = 6.dp),
                            verticalAlignment = Alignment.CenterVertically
                        ) {
                            RadioButton(selected = g.isSelected, onClick = null)
                            Spacer(Modifier.width(8.dp))
                            Text(lbl, style = MaterialTheme.typography.bodyMedium)
                        }
                    }
                }
                HorizontalDivider()
                Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.SpaceBetween) {
                    Text("Wyzie 在线搜字幕（存云盘同目录）", style = MaterialTheme.typography.labelLarge, color = MaterialTheme.colorScheme.primary)
                    FilledTonalButton(enabled = !wyzieLoading, onClick = {
                        wyzieLoading = true
                        wyzieStatus = "正在检索「${parsedTitle.cleanTitle}」中文字幕…"
                        scope.launch(Dispatchers.IO) {
                            val r = AndroidGlassEngineClient.searchWyzieSubtitles(
                                parsedTitle.cleanTitle, parsedTitle.season ?: 0, parsedTitle.episode ?: 0, "zh"
                            )
                            withContext(Dispatchers.Main) {
                                wyzieLoading = false
                                r.onSuccess { list ->
                                    wyzieSubs = list
                                    wyzieStatus = if (list.isEmpty()) "未找到中文字幕" else "找到 ${list.size} 条字幕，点击保存到云盘"
                                }.onFailure { wyzieStatus = "检索失败：${it.message}" }
                            }
                        }
                    }) { Text(if (wyzieLoading) "搜索中…" else "在线搜索") }
                }
                wyzieStatus?.let { Text(it, style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant) }
                if (wyzieSubs.isNotEmpty()) {
                    LazyColumn(Modifier.heightIn(max = 140.dp)) {
                        items(wyzieSubs.take(12)) { sub ->
                            Row(
                                Modifier.fillMaxWidth().clickable {
                                    wyzieStatus = "正在下载并写入云盘…"
                                    scope.launch(Dispatchers.IO) {
                                        val saved = AndroidGlassEngineClient.downloadSubtitleToCloud(
                                            sub.url, entry.path, sub.language, sub.format, drive.base, drive.token
                                        )
                                        withContext(Dispatchers.Main) {
                                            wyzieStatus = saved.fold(
                                                onSuccess = { "已保存字幕到云盘：$it" },
                                                onFailure = { "保存失败：${it.message}" }
                                            )
                                        }
                                    }
                                }.padding(vertical = 6.dp),
                                verticalAlignment = Alignment.CenterVertically
                            ) {
                                Icon(Icons.Default.CloudDownload, null, modifier = Modifier.size(18.dp), tint = MaterialTheme.colorScheme.primary)
                                Spacer(Modifier.width(8.dp))
                                Text("[${sub.format.uppercase()}] ${sub.display}", maxLines = 1, overflow = TextOverflow.Ellipsis, style = MaterialTheme.typography.bodySmall)
                            }
                        }
                    }
                }
                Spacer(Modifier.height(16.dp))
            }
        }
    }
}
