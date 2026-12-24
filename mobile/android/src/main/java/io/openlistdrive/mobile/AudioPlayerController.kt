package io.openlistdrive.mobile

import android.content.Context
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import android.content.Intent
import androidx.core.content.ContextCompat
import androidx.media3.common.AudioAttributes
import androidx.media3.common.MediaItem
import androidx.media3.common.MediaMetadata
import androidx.media3.common.PlaybackException
import androidx.media3.common.Player
import androidx.media3.datasource.okhttp.OkHttpDataSource
import androidx.media3.exoplayer.DefaultRenderersFactory
import androidx.media3.exoplayer.ExoPlayer
import androidx.media3.exoplayer.source.DefaultMediaSourceFactory
import io.openlistdrive.shared.AudioQueueReducer
import io.openlistdrive.shared.AudioQueueState
import io.openlistdrive.shared.LrcLine
import io.openlistdrive.shared.LrcParser
import io.openlistdrive.shared.LrclibProtocol
import io.openlistdrive.shared.MediaRef
import io.openlistdrive.shared.RepeatMode
import org.json.JSONArray
import org.json.JSONObject
import java.net.URLEncoder
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import okhttp3.Request

/**
 * App-level Android continuous folder audio controller directly driven by KMP `AudioQueueReducer` & `LrcParser`
 * and backed by AndroidX Media3 `ExoPlayer` + authenticated `OkHttpDataSource` (Crypt-safe).
 */
@androidx.annotation.OptIn(androidx.media3.common.util.UnstableApi::class)
internal class AndroidAudioController(private val appContext: Context) {
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)

    var queueState by mutableStateOf(AudioQueueState(repeatMode = RepeatMode.ALL))
        private set
    var isPlaying by mutableStateOf(false)
        private set
    var positionMs by mutableLongStateOf(0L)
        private set
    var durationMs by mutableLongStateOf(0L)
        private set
    var lyrics by mutableStateOf<List<LrcLine>>(emptyList())
        private set
    var activeLyricIndex by mutableIntStateOf(-1)
        private set
    var lrclibEnabled by mutableStateOf(true)
    var lyricSourceLabel by mutableStateOf("")
        private set

    private var drive: Drive? = null
    private var entriesByPath: Map<String, Entry> = emptyMap()
    private var folderSiblings: List<Entry> = emptyList()
    private var player: ExoPlayer? = null
    private var progressJob: Job? = null
    private var lrcJob: Job? = null

    val hasActiveTrack: Boolean get() = queueState.currentEntry != null

    fun playFromFolder(drive: Drive, folderPath: String, entries: List<Entry>, startEntry: Entry) {
        this.drive = drive
        this.folderSiblings = entries
        this.entriesByPath = entries.associateBy { it.path }

        val refs = entries.filter { !it.dir && AudioQueueReducer.isAudioFileName(it.name) }.map { e ->
            MediaRef(siteId = drive.siteId, path = e.path, size = e.size, name = e.name)
        }
        val next = AudioQueueReducer.startFromFolder(
            siteId = drive.siteId,
            folderPath = folderPath,
            items = refs,
            startPath = startEntry.path,
            previousGeneration = queueState.generation,
            repeatMode = queueState.repeatMode,
            shuffleEnabled = queueState.shuffleEnabled,
            shuffleSeed = System.currentTimeMillis()
        )
        queueState = next
        startCurrentTrack()
    }

    fun selectEntry(entryId: String) {
        queueState = AudioQueueReducer.selectEntry(queueState, entryId)
        startCurrentTrack()
    }

    fun togglePlayPause() {
        val p = player ?: return
        if (p.isPlaying) {
            p.pause()
            isPlaying = false
        } else {
            p.play()
            isPlaying = true
        }
    }

    fun next(userInitiated: Boolean = true) {
        val prevGen = queueState.generation
        val next = AudioQueueReducer.next(queueState, userInitiated)
        queueState = next
        if (next.restartRequested) {
            player?.seekTo(0L)
            player?.play()
            isPlaying = true
        } else if (next.generation != prevGen && next.isPlaying) {
            startCurrentTrack()
        } else if (!next.isPlaying) {
            player?.pause()
            isPlaying = false
        }
    }

    fun previous() {
        val prevGen = queueState.generation
        val next = AudioQueueReducer.previous(queueState, positionMs)
        queueState = next
        if (next.restartRequested) {
            player?.seekTo(0L)
            player?.play()
            isPlaying = true
        } else if (next.generation != prevGen) {
            startCurrentTrack()
        }
    }

    fun seekTo(ms: Long) {
        val clamped = ms.coerceAtLeast(0L)
        player?.seekTo(clamped)
        positionMs = clamped
        activeLyricIndex = LrcParser.activeLineIndex(lyrics, clamped)
    }

    fun toggleShuffle() {
        queueState = AudioQueueReducer.toggleShuffle(queueState, System.currentTimeMillis())
    }

    fun cycleRepeat() {
        queueState = AudioQueueReducer.cycleRepeat(queueState)
    }

    fun stopAndClose() {
        progressJob?.cancel()
        lrcJob?.cancel()
        player?.stop()
        player?.release()
        player = null
        queueState = AudioQueueState(repeatMode = queueState.repeatMode, generation = queueState.generation + 1)
        isPlaying = false
        positionMs = 0L
        durationMs = 0L
        lyrics = emptyList()
        activeLyricIndex = -1
    }

    private fun startCurrentTrack() {
        val current = queueState.currentEntry ?: return
        val d = drive ?: return
        val entry = entriesByPath[current.ref.normalizedPath] ?: return
        val expectedGen = queueState.generation

        val exo = ensurePlayer(d)
        positionMs = 0L
        durationMs = 0L
        lyrics = emptyList()
        activeLyricIndex = -1
        lyricSourceLabel = ""

        val guess = LrclibProtocol.guessArtistAndTitle(entry.name)
        val mediaItem = MediaItem.Builder()
            .setUri(d.link(entry).toString())
            .setMediaMetadata(
                MediaMetadata.Builder()
                    .setTitle(guess.title.ifBlank { entry.name })
                    .setArtist(guess.artist.ifBlank { "OpenList Drive" })
                    .build()
            )
            .build()
        exo.setMediaItem(mediaItem)
        exo.prepare()
        exo.play()
        isPlaying = true
        runCatching {
            ContextCompat.startForegroundService(appContext, Intent(appContext, OpenListMediaSessionService::class.java))
        }
        startProgressLoop()
        loadSiblingOrLrclibLyrics(d, entry, expectedGen)
    }

    private fun ensurePlayer(d: Drive): ExoPlayer {
        player?.let { return it }
        val shared = SharedAudioPlayerHolder.getOrCreate(appContext, d.videoClient)
        shared.addListener(object : Player.Listener {
            override fun onPlaybackStateChanged(playbackState: Int) {
                if (playbackState == Player.STATE_ENDED) {
                    next(userInitiated = false)
                }
            }
            override fun onIsPlayingChanged(playing: Boolean) {
                this@AndroidAudioController.isPlaying = playing
            }
            override fun onPlayerError(error: PlaybackException) {
                Diagnostics.warn("Audio", "Playback failed: ${error.errorCodeName}")
                next(userInitiated = false)
            }
        })
        player = shared
        return shared
    }

    private fun startProgressLoop() {
        progressJob?.cancel()
        progressJob = scope.launch {
            while (true) {
                val p = player
                if (p != null) {
                    positionMs = p.currentPosition.coerceAtLeast(0L)
                    if (p.duration > 0L) durationMs = p.duration
                    if (lyrics.isNotEmpty()) {
                        activeLyricIndex = LrcParser.activeLineIndex(lyrics, positionMs)
                    }
                }
                delay(400)
            }
        }
    }

    private fun loadSiblingOrLrclibLyrics(d: Drive, entry: Entry, expectedGen: Long) {
        lrcJob?.cancel()
        lrcJob = scope.launch {
            val result: Pair<List<LrcLine>, String>? = withContext(Dispatchers.IO) {
                // 1. Prefer sibling .lrc file in same OpenList directory
                val lrcName = LrcParser.findSiblingLrcName(entry.name, folderSiblings.filter { !it.dir }.map { it.name })
                val lrcEntry = if (lrcName != null) folderSiblings.firstOrNull { !it.dir && it.name == lrcName } else null
                if (lrcEntry != null) {
                    val sibling = runCatching {
                        val req = Request.Builder().url(d.link(lrcEntry)).build()
                        d.videoClient.newCall(req).execute().use { resp ->
                            if (!resp.isSuccessful) return@use null
                            val bytes = resp.body?.bytes() ?: return@use null
                            if (bytes.size > 512 * 1024) return@use null
                            LrcParser.parse(bytes.toString(Charsets.UTF_8)).lines
                        }
                    }.getOrNull()
                    if (!sibling.isNullOrEmpty()) return@withContext sibling to "本地 .lrc"
                }

                // 2. Fallback: Unified Go Engine -> LRCLIB -> NetEase Cloud Music bilingual lyrics (enabled by default, toggleable)
                if (!lrclibEnabled) return@withContext null
                val guess = LrclibProtocol.guessArtistAndTitle(entry.name)
                if (guess.title.isBlank()) return@withContext null

                AndroidGlassEngineClient.fetchOnlineLyrics(guess.artist, guess.title, entry.name)?.let { return@withContext it }

                val q = URLEncoder.encode(if (guess.artist.isNotBlank()) "${guess.artist} ${guess.title}" else guess.title, "UTF-8")
                val lrclibHit = runCatching {
                    val req = Request.Builder()
                        .url("${LrclibProtocol.BASE_URL}/api/search?q=$q")
                        .header("User-Agent", "OpenListDrive-Glass/1.0")
                        .build()
                    d.videoClient.newCall(req).execute().use { resp ->
                        if (!resp.isSuccessful) return@use null
                        val arr = JSONArray(resp.body?.string() ?: "[]")
                        for (i in 0 until arr.length()) {
                            val obj = arr.optJSONObject(i) ?: continue
                            val synced = obj.optString("syncedLyrics")
                            if (synced.isNotBlank()) {
                                val lines = LrcParser.parse(synced).lines
                                if (lines.isNotEmpty()) return@use lines to "LRCLIB 同步歌词"
                            }
                        }
                        null
                    }
                }.getOrNull()
                if (lrclibHit != null) return@withContext lrclibHit

                // 3. NetEase Cloud Music fallback with bilingual translation (inspired by BetterLyrics / SPlayer / OuterTune)
                runCatching {
                    val sreq = Request.Builder()
                        .url("https://music.163.com/api/search/get?type=1&limit=3&s=$q")
                        .header("User-Agent", "Mozilla/5.0")
                        .header("Referer", "https://music.163.com/")
                        .build()
                    val songId = d.videoClient.newCall(sreq).execute().use { resp ->
                        if (!resp.isSuccessful) return@use 0L
                        val root = JSONObject(resp.body?.string() ?: "{}")
                        root.optJSONObject("result")?.optJSONArray("songs")?.optJSONObject(0)?.optLong("id", 0L) ?: 0L
                    }
                    if (songId <= 0L) return@runCatching null
                    val lreq = Request.Builder()
                        .url("https://music.163.com/api/song/lyric?id=$songId&lv=1&tv=1")
                        .header("User-Agent", "Mozilla/5.0")
                        .header("Referer", "https://music.163.com/")
                        .build()
                    d.videoClient.newCall(lreq).execute().use { resp ->
                        if (!resp.isSuccessful) return@use null
                        val root = JSONObject(resp.body?.string() ?: "{}")
                        val mainLrc = root.optJSONObject("lrc")?.optString("lyric").orEmpty()
                        val transLrc = root.optJSONObject("tlyric")?.optString("lyric").orEmpty()
                        val mainLines = LrcParser.parse(mainLrc).lines
                        if (mainLines.isEmpty()) return@use null
                        val transMap = LrcParser.parse(transLrc).lines.associate { it.timeMs to it.text }
                        val merged = mainLines.map { l ->
                            val tr = transMap[l.timeMs]
                            if (!tr.isNullOrBlank() && tr != l.text) LrcLine(l.timeMs, l.text, tr) else l
                        }
                        merged to (if (transMap.isNotEmpty()) "网易云双语歌词" else "网易云同步歌词")
                    }
                }.getOrNull()
            }
            if (result != null && AudioQueueReducer.acceptPlayerEvent(queueState, expectedGen)) {
                lyrics = result.first
                lyricSourceLabel = result.second
                activeLyricIndex = LrcParser.activeLineIndex(result.first, positionMs)
            }
        }
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun AndroidLiquidGlassMiniPlayer(controller: AndroidAudioController, modifier: Modifier = Modifier) {
    val track = controller.queueState.currentEntry ?: return
    val isDark = isSystemInDarkTheme()
    var showSheet by remember { mutableStateOf(false) }
    var sheetTab by remember { mutableIntStateOf(0) }

    Box(
        modifier = modifier
            .fillMaxWidth()
            .padding(horizontal = 12.dp, vertical = 6.dp)
            .liquidGlassCard(isDark = isDark, cornerRadius = 20.dp)
            .clickable { showSheet = true }
            .padding(horizontal = 12.dp, vertical = 8.dp)
    ) {
        Row(verticalAlignment = Alignment.CenterVertically) {
            Box(
                modifier = Modifier
                    .size(38.dp)
                    .clip(RoundedCornerShape(10.dp))
                    .background(MaterialTheme.colorScheme.primary),
                contentAlignment = Alignment.Center
            ) {
                Icon(Icons.Default.MusicNote, null, tint = Color.White, modifier = Modifier.size(20.dp))
            }
            Spacer(Modifier.width(10.dp))
            Column(Modifier.weight(1f)) {
                Text(track.title, style = MaterialTheme.typography.titleSmall, maxLines = 1, overflow = TextOverflow.Ellipsis)
                val activeLine = controller.lyrics.getOrNull(controller.activeLyricIndex)?.text
                Text(
                    text = activeLine ?: "${(controller.queueState.currentIndex + 1).coerceAtLeast(0)}/${controller.queueState.entries.size} · ${track.subtitle}",
                    style = MaterialTheme.typography.bodySmall,
                    color = if (activeLine != null) MaterialTheme.colorScheme.primary else MaterialTheme.colorScheme.onSurfaceVariant,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis
                )
            }
            IconButton(onClick = { controller.togglePlayPause() }) {
                Icon(if (controller.isPlaying) Icons.Default.Pause else Icons.Default.PlayArrow, "播放/暂停")
            }
            IconButton(onClick = { controller.next(userInitiated = true) }) {
                Icon(Icons.Default.SkipNext, "下一首")
            }
            IconButton(onClick = { controller.stopAndClose() }) {
                Icon(Icons.Default.Close, "关闭")
            }
        }
    }

    if (showSheet) {
        ModalBottomSheet(onDismissRequest = { showSheet = false }) {
            Column(Modifier.fillMaxWidth().padding(horizontal = 18.dp).padding(bottom = 24.dp)) {
                Text(track.title, style = MaterialTheme.typography.titleMedium, fontWeight = FontWeight.Bold, maxLines = 2, overflow = TextOverflow.Ellipsis)
                Text(track.subtitle, style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
                Spacer(Modifier.height(10.dp))
                val maxDur = controller.durationMs.coerceAtLeast(1L).toFloat()
                Slider(
                    value = controller.positionMs.toFloat().coerceIn(0f, maxDur),
                    onValueChange = { controller.seekTo(it.toLong()) },
                    valueRange = 0f..maxDur
                )
                Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween) {
                    Text(videoTime(controller.positionMs), style = MaterialTheme.typography.labelSmall)
                    Text(videoTime(controller.durationMs), style = MaterialTheme.typography.labelSmall)
                }
                Row(
                    Modifier.fillMaxWidth().padding(vertical = 8.dp),
                    horizontalArrangement = Arrangement.SpaceEvenly,
                    verticalAlignment = Alignment.CenterVertically
                ) {
                    IconButton(onClick = { controller.toggleShuffle() }) {
                        Icon(
                            Icons.Default.Shuffle, "随机",
                            tint = if (controller.queueState.shuffleEnabled) MaterialTheme.colorScheme.primary else MaterialTheme.colorScheme.onSurfaceVariant
                        )
                    }
                    IconButton(onClick = { controller.previous() }) { Icon(Icons.Default.SkipPrevious, "上一首") }
                    FilledIconButton(onClick = { controller.togglePlayPause() }, modifier = Modifier.size(48.dp)) {
                        Icon(if (controller.isPlaying) Icons.Default.Pause else Icons.Default.PlayArrow, "播放/暂停")
                    }
                    IconButton(onClick = { controller.next(userInitiated = true) }) { Icon(Icons.Default.SkipNext, "下一首") }
                    IconButton(onClick = { controller.cycleRepeat() }) {
                        Icon(
                            if (controller.queueState.repeatMode == RepeatMode.ONE) Icons.Default.RepeatOne else Icons.Default.Repeat,
                            "循环",
                            tint = if (controller.queueState.repeatMode == RepeatMode.OFF) MaterialTheme.colorScheme.onSurfaceVariant else MaterialTheme.colorScheme.primary
                        )
                    }
                }
                TabRow(selectedTabIndex = sheetTab) {
                    Tab(selected = sheetTab == 0, onClick = { sheetTab = 0 }, text = { Text("队列 (${controller.queueState.entries.size})") })
                    Tab(selected = sheetTab == 1, onClick = { sheetTab = 1 }, text = { Text("歌词") })
                }
                Spacer(Modifier.height(8.dp))
                if (sheetTab == 0) {
                    LazyColumn(Modifier.heightIn(max = 260.dp)) {
                        items(controller.queueState.entries, key = { it.entryId }) { item ->
                            val isCurrent = item.entryId == controller.queueState.currentEntryId
                            ListItem(
                                headlineContent = {
                                    Text(
                                        item.title,
                                        fontWeight = if (isCurrent) FontWeight.SemiBold else FontWeight.Normal,
                                        color = if (isCurrent) MaterialTheme.colorScheme.primary else MaterialTheme.colorScheme.onSurface,
                                        maxLines = 1,
                                        overflow = TextOverflow.Ellipsis
                                    )
                                },
                                leadingContent = {
                                    Icon(
                                        if (isCurrent) Icons.Default.GraphicEq else Icons.Default.MusicNote,
                                        null,
                                        tint = if (isCurrent) MaterialTheme.colorScheme.primary else MaterialTheme.colorScheme.onSurfaceVariant
                                    )
                                },
                                modifier = Modifier.clickable { controller.selectEntry(item.entryId) }
                            )
                        }
                    }
                } else if (controller.lyrics.isEmpty()) {
                    Box(Modifier.fillMaxWidth().height(160.dp), contentAlignment = Alignment.Center) {
                        Text("同目录未找到同名 .lrc 歌词文件", color = MaterialTheme.colorScheme.onSurfaceVariant)
                    }
                } else {
                    LazyColumn(Modifier.heightIn(max = 260.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                        items(controller.lyrics.indices.toList()) { idx ->
                            val line = controller.lyrics[idx]
                            val isActive = idx == controller.activeLyricIndex
                            Column {
                                Text(
                                    line.text,
                                    style = if (isActive) MaterialTheme.typography.bodyLarge else MaterialTheme.typography.bodyMedium,
                                    fontWeight = if (isActive) FontWeight.SemiBold else FontWeight.Normal,
                                    color = if (isActive) MaterialTheme.colorScheme.primary else MaterialTheme.colorScheme.onSurfaceVariant
                                )
                                line.translation?.let { tr ->
                                    Text(tr, style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}
