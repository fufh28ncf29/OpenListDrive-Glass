package io.openlistdrive.mobile

import android.content.pm.ActivityInfo
import androidx.activity.compose.LocalActivity
import androidx.compose.foundation.background
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.layout.*
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.*
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.unit.dp
import androidx.compose.ui.viewinterop.AndroidView
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.media3.common.*
import androidx.media3.exoplayer.DefaultLoadControl
import androidx.media3.exoplayer.ExoPlayer
import androidx.media3.ui.AspectRatioFrameLayout
import androidx.media3.ui.PlayerView
import kotlinx.coroutines.delay
import java.util.Locale

internal fun videoTime(ms: Long): String {
    if (ms < 0) return "--:--"
    val seconds = ms / 1000
    return if (seconds >= 3600) String.format(Locale.ROOT, "%d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60)
    else String.format(Locale.ROOT, "%02d:%02d", seconds / 60, seconds % 60)
}

@androidx.annotation.OptIn(androidx.media3.common.util.UnstableApi::class)
@Composable
internal fun NativePlayerStage(drive: Drive, entry: Entry, onClose: () -> Unit, compatibility: () -> Unit) = key(drive, entry.path) {
    val context = LocalContext.current
    val owner = LocalLifecycleOwner.current
    val activity = LocalActivity.current
    val wide = LocalPlayerWide.current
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
    var zoom by remember { mutableStateOf(false) }
    var speed by remember { mutableFloatStateOf(1f) }
    var elapsed by remember { mutableLongStateOf(0L) }
    var length by remember { mutableLongStateOf(C.TIME_UNSET) }
    var scrub by remember { mutableStateOf<Float?>(null) }
    var seekable by remember { mutableStateOf(false) }
    var playing by remember { mutableStateOf(false) }
    var buffering by remember { mutableStateOf(true) }
    var failure by remember { mutableStateOf<String?>(null) }

    var interaction by remember { mutableIntStateOf(0) }
    LaunchedEffect(wide, playing, buffering, visible, scrub, interaction) {
        if (wide && playing && !buffering && visible && scrub == null) {
            delay(3500)
            visible = false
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
            if (event == Lifecycle.Event.ON_PAUSE) engine.pause()
            if (event == Lifecycle.Event.ON_RESUME && firstResume) {
                firstResume = false
                engine.play()
            }
        }
        engine.addListener(listener)
        engine.prepare()
        owner.lifecycle.addObserver(lifecycle)
        onDispose {
            owner.lifecycle.removeObserver(lifecycle)
            engine.removeListener(listener)
            engine.release()
        }
    }
    LaunchedEffect(engine, visible) {
        while (visible) {
            elapsed = engine.currentPosition.coerceAtLeast(0)
            delay(250)
        }
    }
    fun toggle() {
        if (playing) engine.pause() else {
            if (engine.playbackState == Player.STATE_ENDED) engine.seekTo(0)
            if (engine.playerError != null) engine.prepare()
            engine.play()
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
        // The touch surface is a sibling of the video, behind the controls.
        Box(Modifier.matchParentSize().pointerInput(engine) {
            detectTapGestures(onTap = { visible = !visible }, onDoubleTap = { toggle() })
        })
        if (buffering) CircularProgressIndicator(color = Color.White)
        failure?.let { code ->
            Column(horizontalAlignment = Alignment.CenterHorizontally) {
                val network = code.contains("NETWORK") || code.contains("HTTP")
                Text(if (network) "无法读取视频流，请检查网盘连接" else "视频播放失败", color=Color.White)
                Text(code, color=Color.White, style=MaterialTheme.typography.labelSmall)
                Row(horizontalArrangement=Arrangement.spacedBy(8.dp)) {
                    Button(onClick = { engine.prepare(); engine.play() }) { Text("重试") }
                    Button(onClick = compatibility) { Text("切换 VLC 兼容播放") }
                }
            }
        }
        CompositionLocalProvider(LocalContentColor provides Color.White) {
            if (visible && failure == null) TextButton(onClick = compatibility, modifier = Modifier.align(Alignment.TopEnd).displayCutoutPadding()) { Text("VLC") }
            if (wide && visible) {
                Row(Modifier.align(Alignment.TopStart).fillMaxWidth().padding(end = 70.dp)
                    .background(Brush.verticalGradient(listOf(Color.Black.copy(alpha = .7f), Color.Transparent)))
                    .displayCutoutPadding(), verticalAlignment = Alignment.CenterVertically) {
                    IconButton(onClick = onClose) { Icon(Icons.Default.Close, "关闭") }
                    Text(entry.name, maxLines = 1, style = MaterialTheme.typography.titleSmall)
                }
            }
            if (!visible && !wide) {
                IconButton(onClick = { visible = true }, modifier = Modifier.align(Alignment.BottomEnd)) {
                    Icon(Icons.Default.Tune, "显示播放控制栏")
                }
            } else if (visible) {
                Column(Modifier.align(Alignment.BottomCenter).fillMaxWidth().displayCutoutPadding()
                    .background(Brush.verticalGradient(listOf(Color.Transparent, Color.Black.copy(alpha = .86f))))
                    .padding(horizontal = 12.dp, vertical = 4.dp)) {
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
                            val speeds = listOf(1f, 1.25f, 1.5f, 2f, .75f)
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
}
