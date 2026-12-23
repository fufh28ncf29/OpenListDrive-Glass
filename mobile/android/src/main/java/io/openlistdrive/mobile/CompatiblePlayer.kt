package io.openlistdrive.mobile

import android.content.pm.ActivityInfo
import android.net.Uri
import androidx.activity.compose.LocalActivity
import androidx.compose.foundation.background
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.layout.*
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.unit.dp
import androidx.compose.ui.viewinterop.AndroidView
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner
import kotlinx.coroutines.delay
import org.videolan.libvlc.LibVLC
import org.videolan.libvlc.Media
import org.videolan.libvlc.MediaPlayer
import org.videolan.libvlc.util.VLCVideoLayout

@Composable
internal fun VideoPlayerStage(drive: Drive, entry: Entry, onClose: () -> Unit) = key(drive, entry.path) {
    var compat by remember { mutableStateOf(entry.suffix !in setOf("mp4","m4v","mov","3gp")) }
    if (compat) CompatiblePlayer(drive, entry, onClose) { compat = false }
    else NativePlayerStage(drive, entry, onClose) { compat = true }
}

@Composable
private fun CompatiblePlayer(drive: Drive, entry: Entry, close: () -> Unit, native: () -> Unit) {
    val context = LocalContext.current
    val activity = LocalActivity.current
    val owner = LocalLifecycleOwner.current
    val wide = LocalPlayerWide.current
    val layout = remember { VLCVideoLayout(context) }
    val library = remember { LibVLC(context.applicationContext, arrayListOf("--network-caching=1400", "--no-video-title-show", "--no-spu")) }
    val player = remember { MediaPlayer(library) }
    var playing by remember { mutableStateOf(false) }
    var failed by remember { mutableStateOf(false) }
    var visible by remember { mutableStateOf(true) }
    var position by remember { mutableLongStateOf(0L) }
    var duration by remember { mutableLongStateOf(0L) }
    var drag by remember { mutableStateOf<Float?>(null) }
    var ended by remember { mutableStateOf(false) }
    val speed = remember { listOf(1f, 1.25f, 1.5f, 2f, 0.75f) }
    var speedIdx by remember { mutableIntStateOf(0) }

    DisposableEffect(player, owner) {
        player.attachViews(layout, null, false, false)
        val media = Media(library, Uri.parse(drive.link(entry).toString()))
        media.setHWDecoderEnabled(true, false)
        player.media = media
        media.release()
        player.setEventListener { event ->
            when (event.type) {
                MediaPlayer.Event.TimeChanged -> if (event.timeChanged > 500 && layout.contentDescription == null) {
                    layout.contentDescription = "VLC 视频播放中"
                    layout.importantForAccessibility = android.view.View.IMPORTANT_FOR_ACCESSIBILITY_YES
                }
                MediaPlayer.Event.Playing -> { playing = true; ended = false; failed = false }
                MediaPlayer.Event.Paused -> { playing = false; visible = true }
                MediaPlayer.Event.EndReached -> { ended = true; playing = false; visible = true }
                MediaPlayer.Event.EncounteredError -> {
                    failed = true; playing = false; visible = true
                    Diagnostics.warn("Player", "VLC playback error")
                }
            }
        }
        var first = true
        val observer = LifecycleEventObserver { _, event ->
            if (event == Lifecycle.Event.ON_RESUME && first) { first = false; player.play() }
            if (event == Lifecycle.Event.ON_PAUSE) player.pause()
        }
        owner.lifecycle.addObserver(observer)
        onDispose {
            owner.lifecycle.removeObserver(observer)
            player.setEventListener(null)
            player.stop()
            player.detachViews()
            player.release()
            library.release()
        }
    }
    LaunchedEffect(visible, playing) {
        while (visible) {
            position = player.time.coerceAtLeast(0L)
            duration = player.length.coerceAtLeast(0L)
            delay(350)
        }
    }
    LaunchedEffect(visible, playing, drag) {
        if (visible && playing && drag == null) { delay(4000); visible = false }
    }
    fun toggle() {
        if (playing) player.pause() else {
            if (ended || failed) player.stop()
            player.play()
        }
    }
    Box(Modifier.fillMaxSize().background(Color.Black), contentAlignment = Alignment.Center) {
        AndroidView(factory = { layout }, modifier = Modifier.fillMaxSize())
        Box(Modifier.matchParentSize().pointerInput(player, playing, failed, ended) {
            detectTapGestures(onTap = { visible = !visible }, onDoubleTap = { toggle() })
        })
        if (failed) Button(onClick = native) { Text("播放失败，切换系统解码") }
        if (visible) {
            Row(Modifier.align(Alignment.TopCenter).fillMaxWidth().displayCutoutPadding().background(Color.Black.copy(alpha=.55f)),
                verticalAlignment = Alignment.CenterVertically) {
                IconButton(onClick = close) { Icon(Icons.Default.Close,"关闭") }
                Text("VLC · ${entry.suffix.uppercase()}", Modifier.weight(1f))
                TextButton(onClick = native) { Text("系统解码") }
            }
            Column(Modifier.align(Alignment.BottomCenter).fillMaxWidth().background(Color.Black.copy(alpha=.66f))
                .displayCutoutPadding().padding(horizontal=14.dp)) {
                Row(verticalAlignment = Alignment.CenterVertically) {
                    Text(videoTime(drag?.let { (it * duration).toLong() } ?: position))
                    Slider(value = drag ?: if (duration > 0) (position.toFloat()/duration).coerceIn(0f,1f) else 0f,
                        onValueChange = { drag = it }, enabled = duration > 0 && player.isSeekable,
                        onValueChangeFinished = { drag?.let { player.setPosition(it) }; drag = null }, modifier = Modifier.weight(1f))
                    Text(videoTime(duration))
                }
                Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceEvenly) {
                    IconButton(onClick = { player.setTime((position-10000).coerceAtLeast(0)) }) { Icon(Icons.Default.Replay10,"后退") }
                    IconButton(onClick = { toggle() }) { Icon(if (playing) Icons.Default.Pause else Icons.Default.PlayArrow,"播放暂停") }
                    IconButton(onClick = { player.setTime((position+10000).coerceAtMost(duration)) }) { Icon(Icons.Default.Forward10,"前进") }
                    TextButton(onClick = { speedIdx = (speedIdx+1)%speed.size; player.setRate(speed[speedIdx]) }) { Text("${speed[speedIdx]}×") }
                    IconButton(onClick = { activity?.requestedOrientation = if (wide) ActivityInfo.SCREEN_ORIENTATION_PORTRAIT else ActivityInfo.SCREEN_ORIENTATION_SENSOR_LANDSCAPE }) {
                        Icon(if (wide) Icons.Default.FullscreenExit else Icons.Default.Fullscreen, if (wide) "退出横屏" else "横屏全屏")
                    }
                }
            }
        }
    }
}
