package io.openlistdrive.mobile

import android.app.PendingIntent
import android.content.Intent
import androidx.annotation.OptIn
import androidx.media3.common.AudioAttributes
import androidx.media3.common.C
import androidx.media3.common.util.UnstableApi
import androidx.media3.exoplayer.ExoPlayer
import androidx.media3.session.MediaSession
import androidx.media3.session.MediaSessionService

/**
 * AndroidX Media3 foreground MediaSessionService for OpenList Drive Music Center.
 * Keeps audio streaming alive across screen lock, app switching, foldable posture changes,
 * and exposes native lockscreen / notification / Bluetooth headset media controls.
 */
class OpenListMediaSessionService : MediaSessionService() {
    private var mediaSession: MediaSession? = null

    @OptIn(UnstableApi::class)
    override fun onCreate() {
        super.onCreate()
        val player = SharedAudioPlayerHolder.getOrCreate(applicationContext)
        val launchIntent = Intent(this, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
        }
        val sessionActivity = PendingIntent.getActivity(
            this,
            0,
            launchIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )
        mediaSession = MediaSession.Builder(this, player)
            .setId("openlistdrive_music_session")
            .setSessionActivity(sessionActivity)
            .build()
    }

    override fun onGetSession(controllerInfo: MediaSession.ControllerInfo): MediaSession? = mediaSession

    override fun onTaskRemoved(rootIntent: Intent?) {
        val player = mediaSession?.player
        if (player == null || !player.playWhenReady || player.mediaItemCount == 0) {
            stopSelf()
        }
    }

    override fun onDestroy() {
        mediaSession?.release()
        mediaSession = null
        super.onDestroy()
    }
}

/**
 * Process-scoped ExoPlayer holder shared between OpenListMediaSessionService and AndroidAudioController,
 * ensuring zero duplicate players and seamless transition between foreground UI and background service.
 */
internal object SharedAudioPlayerHolder {
    @Volatile
    private var instance: ExoPlayer? = null

    @OptIn(UnstableApi::class)
    fun getOrCreate(appContext: android.content.Context, httpClient: okhttp3.OkHttpClient? = null): ExoPlayer {
        instance?.let { return it }
        return synchronized(this) {
            instance ?: ExoPlayer.Builder(appContext.applicationContext)
                .apply {
                    if (httpClient != null) {
                        setMediaSourceFactory(
                            androidx.media3.exoplayer.source.DefaultMediaSourceFactory(
                                androidx.media3.datasource.okhttp.OkHttpDataSource.Factory(httpClient)
                            )
                        )
                    }
                }
                .setRenderersFactory(
                    androidx.media3.exoplayer.DefaultRenderersFactory(appContext.applicationContext)
                        .setEnableDecoderFallback(true)
                )
                .setAudioAttributes(
                    AudioAttributes.Builder()
                        .setUsage(C.USAGE_MEDIA)
                        .setContentType(C.AUDIO_CONTENT_TYPE_MUSIC)
                        .build(),
                    true
                )
                .setHandleAudioBecomingNoisy(true)
                .build()
                .also { instance = it }
        }
    }
}
