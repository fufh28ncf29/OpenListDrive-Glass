package io.openlistdrive.mobile

import android.content.Context
import android.content.Intent
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.media.MediaMetadataRetriever
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableLongStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.media3.common.MediaItem
import androidx.media3.common.MediaMetadata
import androidx.media3.common.PlaybackException
import androidx.media3.common.Player
import androidx.media3.exoplayer.ExoPlayer
import io.openlistdrive.shared.AudioQueueReducer
import io.openlistdrive.shared.AudioQueueState
import io.openlistdrive.shared.LrcLine
import io.openlistdrive.shared.LrcParser
import io.openlistdrive.shared.LrclibProtocol
import io.openlistdrive.shared.MediaRef
import io.openlistdrive.shared.RepeatMode
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import okhttp3.Request
import org.json.JSONArray
import org.json.JSONObject
import java.net.URLEncoder

/**
 * App-level Android continuous folder audio controller directly driven by KMP `AudioQueueReducer` & `LrcParser`
 * and backed by AndroidX Media3 `ExoPlayer` + authenticated `OkHttpDataSource` (Crypt-safe).
 *
 * Uses safe `startService` + foreground notification promotion in [OpenListMediaSessionService] so
 * Android 12–17 NEVER hits ForegroundServiceDidNotStartInTimeException.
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
    var volume by mutableStateOf(0.9f)
        private set
    var lyrics by mutableStateOf<List<LrcLine>>(emptyList())
        private set
    var activeLyricIndex by mutableIntStateOf(-1)
        private set
    var lrclibEnabled by mutableStateOf(true)
    var lyricSourceLabel by mutableStateOf("")
        private set
    var currentArtist by mutableStateOf("")
        private set
    var coverBitmap by mutableStateOf<Bitmap?>(null)
        private set
    var isFavorite by mutableStateOf(false)
        private set
    var showFullPlayer by mutableStateOf(false)

    private var drive: Drive? = null
    private var entriesByPath: Map<String, Entry> = emptyMap()
    private var folderSiblings: List<Entry> = emptyList()
    private var player: ExoPlayer? = null
    private var listenerAttached = false
    private var progressJob: Job? = null
    private var lrcJob: Job? = null
    private var coverJob: Job? = null

    val hasActiveTrack: Boolean get() = queueState.currentEntry != null

    fun playFromFolder(drive: Drive, folderPath: String, entries: List<Entry>, startEntry: Entry, openImmersive: Boolean = false) {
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
        if (openImmersive) showFullPlayer = true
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

    fun updateVolume(v: Float) {
        val clamped = v.coerceIn(0f, 1f)
        volume = clamped
        player?.volume = clamped
    }

    fun toggleShuffle() {
        queueState = AudioQueueReducer.toggleShuffle(queueState, System.currentTimeMillis())
    }

    fun cycleRepeat() {
        queueState = AudioQueueReducer.cycleRepeat(queueState)
    }

    fun toggleFavorite() {
        val cur = queueState.currentEntry ?: return
        val d = drive ?: return
        val nextFav = !isFavorite
        isFavorite = nextFav
        scope.launch(Dispatchers.IO) {
            runCatching { AndroidGlassEngineClient.setFavorite(d.siteId, cur.ref.normalizedPath, "audio", nextFav) }
        }
    }

    fun stopAndClose() {
        progressJob?.cancel()
        lrcJob?.cancel()
        coverJob?.cancel()
        runCatching { player?.stop() }
        runCatching { player?.clearMediaItems() }
        queueState = AudioQueueState(repeatMode = queueState.repeatMode, generation = queueState.generation + 1)
        isPlaying = false
        positionMs = 0L
        durationMs = 0L
        lyrics = emptyList()
        activeLyricIndex = -1
        coverBitmap = null
        currentArtist = ""
        isFavorite = false
        showFullPlayer = false
        runCatching {
            appContext.startService(
                Intent(appContext, OpenListMediaSessionService::class.java).setAction(OpenListMediaSessionService.ACTION_STOP)
            )
        }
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
        coverBitmap = null
        isFavorite = false

        val guess = LrclibProtocol.guessArtistAndTitle(entry.name)
        val displayTitle = guess.title.ifBlank { entry.name.substringBeforeLast('.') }
        val displayArtist = guess.artist.ifBlank {
            entry.path.substringBeforeLast('/', "/").substringAfterLast('/').ifBlank { "OpenList Drive" }
        }
        currentArtist = displayArtist

        val mediaUrl = d.link(entry).toString()
        val mediaItem = MediaItem.Builder()
            .setUri(mediaUrl)
            .setMediaMetadata(
                MediaMetadata.Builder()
                    .setTitle(displayTitle)
                    .setArtist(displayArtist)
                    .build()
            )
            .build()
        exo.setMediaItem(mediaItem)
        exo.volume = volume
        exo.prepare()
        exo.play()
        isPlaying = true
        Diagnostics.info("Audio", "Playing track: $displayTitle ($displayArtist)")

        // Safe non-crashing service start: OpenListMediaSessionService promotes itself immediately in onStartCommand
        runCatching {
            val svcIntent = Intent(appContext, OpenListMediaSessionService::class.java).apply {
                putExtra(OpenListMediaSessionService.EXTRA_TITLE, displayTitle)
                putExtra(OpenListMediaSessionService.EXTRA_ARTIST, displayArtist)
            }
            appContext.startService(svcIntent)
        }.onFailure { err ->
            Diagnostics.warn("Audio", "Background service start deferred: ${err.message}")
        }

        startProgressLoop()
        loadSiblingOrLrclibLyrics(d, entry, expectedGen)
        loadTrackArtwork(d, entry, mediaUrl, expectedGen)
        checkFavoriteState(d, entry, expectedGen)
    }

    private fun checkFavoriteState(d: Drive, entry: Entry, expectedGen: Long) {
        scope.launch(Dispatchers.IO) {
            val favs = runCatching { AndroidGlassEngineClient.listFavorites(d.siteId, "audio") }.getOrDefault(emptySet())
            withContext(Dispatchers.Main) {
                if (AudioQueueReducer.acceptPlayerEvent(queueState, expectedGen)) {
                    isFavorite = entry.path in favs
                }
            }
        }
    }

    private fun loadTrackArtwork(d: Drive, entry: Entry, mediaUrl: String, expectedGen: Long) {
        coverJob?.cancel()
        coverJob = scope.launch {
            val bmp = withContext(Dispatchers.IO) {
                // 1. Check sibling cover art in the same directory (cover.jpg, folder.jpg, front.jpg, <song>.jpg)
                val stem = entry.name.substringBeforeLast('.').lowercase()
                val dir = entry.path.substringBeforeLast('/', "/")
                val coverCandidate = folderSiblings.firstOrNull { sib ->
                    !sib.dir && sib.path.substringBeforeLast('/', "/") == dir && sib.suffix in setOf("jpg", "jpeg", "png", "webp") && (
                        sib.name.substringBeforeLast('.').lowercase() in setOf("cover", "folder", "front", "album", "poster", stem)
                    )
                }
                if (coverCandidate != null) {
                    val siblingBmp = runCatching {
                        val req = Request.Builder().url(d.link(coverCandidate)).build()
                        d.thumbClient.newCall(req).execute().use { resp ->
                            if (!resp.isSuccessful) return@use null
                            val bytes = resp.body?.bytes() ?: return@use null
                            if (bytes.size > 4 * 1024 * 1024) return@use null
                            decodeSampledBitmap(bytes, 720)
                        }
                    }.getOrNull()
                    if (siblingBmp != null) return@withContext siblingBmp
                }

                // 2. Check OpenList provided thumbnail URL
                if (entry.thumb.isNotBlank()) {
                    val thumbBmp = runCatching {
                        val req = Request.Builder().url(entry.thumb).build()
                        d.thumbClient.newCall(req).execute().use { resp ->
                            if (!resp.isSuccessful) return@use null
                            val bytes = resp.body?.bytes() ?: return@use null
                            decodeSampledBitmap(bytes, 720)
                        }
                    }.getOrNull()
                    if (thumbBmp != null) return@withContext thumbBmp
                }

                // 3. Extract embedded ID3 / FLAC / M4A artwork directly via MediaMetadataRetriever
                runCatching {
                    val mmr = MediaMetadataRetriever()
                    try {
                        val headers = buildMap {
                            if (d.token.isNotBlank()) put("Authorization", d.token)
                        }
                        mmr.setDataSource(mediaUrl, headers)
                        val pic = mmr.embeddedPicture ?: return@runCatching null
                        decodeSampledBitmap(pic, 720)
                    } finally {
                        runCatching { mmr.release() }
                    }
                }.getOrNull()
            }
            if (bmp != null && AudioQueueReducer.acceptPlayerEvent(queueState, expectedGen)) {
                coverBitmap = bmp
            }
        }
    }

    private fun decodeSampledBitmap(bytes: ByteArray, maxDim: Int): Bitmap? {
        val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        BitmapFactory.decodeByteArray(bytes, 0, bytes.size, bounds)
        if (bounds.outWidth <= 0 || bounds.outHeight <= 0) return null
        var sample = 1
        while (bounds.outWidth / sample > maxDim * 2 || bounds.outHeight / sample > maxDim * 2) {
            sample *= 2
        }
        return BitmapFactory.decodeByteArray(bytes, 0, bytes.size, BitmapFactory.Options().apply { inSampleSize = sample })
    }

    private fun ensurePlayer(d: Drive): ExoPlayer {
        val shared = player ?: SharedAudioPlayerHolder.getOrCreate(appContext, d.videoClient).also { player = it }
        if (!listenerAttached) {
            listenerAttached = true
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
                    Diagnostics.warn("Audio", "Playback failed: ${error.errorCodeName} (${error.message})")
                    next(userInitiated = false)
                }
            })
        }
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
                delay(250)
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
