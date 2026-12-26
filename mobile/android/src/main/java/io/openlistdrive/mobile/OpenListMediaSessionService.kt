package io.openlistdrive.mobile

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import androidx.annotation.OptIn
import androidx.core.app.NotificationCompat
import androidx.core.app.ServiceCompat
import androidx.media3.common.AudioAttributes
import androidx.media3.common.C
import androidx.media3.common.util.UnstableApi
import androidx.media3.exoplayer.ExoPlayer
import androidx.media3.session.MediaSession
import androidx.media3.session.MediaSessionService
import androidx.media3.session.MediaStyleNotificationHelper

/**
 * AndroidX Media3 foreground MediaSessionService for OpenList Drive Music Center.
 * Keeps audio streaming alive across screen lock, app switching, foldable posture changes,
 * and exposes native lockscreen / notification / Bluetooth headset media controls.
 *
 * Critically overrides [onStartCommand] to ALWAYS satisfy Android 12–17's 5-second
 * foreground-service contract immediately, preventing ForegroundServiceDidNotStartInTimeException.
 */
class OpenListMediaSessionService : MediaSessionService() {
    companion object {
        const val CHANNEL_ID = "openlistdrive_music_playback"
        const val NOTIFICATION_ID = 4102
        const val ACTION_STOP = "io.openlistdrive.mobile.ACTION_STOP_AUDIO"
        const val EXTRA_TITLE = "title"
        const val EXTRA_ARTIST = "artist"
    }

    private var mediaSession: MediaSession? = null

    @OptIn(UnstableApi::class)
    override fun onCreate() {
        super.onCreate()
        ensureNotificationChannel()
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
        Diagnostics.info("AudioService", "OpenListMediaSessionService created")
    }

    @OptIn(UnstableApi::class)
    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.action == ACTION_STOP) {
            runCatching {
                ServiceCompat.stopForeground(this, ServiceCompat.STOP_FOREGROUND_REMOVE)
                stopSelf()
            }
            return START_NOT_STICKY
        }
        val title = intent?.getStringExtra(EXTRA_TITLE)?.takeIf { it.isNotBlank() }
            ?: mediaSession?.player?.mediaMetadata?.title?.toString()?.takeIf { it.isNotBlank() }
            ?: "OpenList Drive 音乐"
        val artist = intent?.getStringExtra(EXTRA_ARTIST)?.takeIf { it.isNotBlank() }
            ?: mediaSession?.player?.mediaMetadata?.artist?.toString()?.takeIf { it.isNotBlank() }
            ?: "正在播放云盘音频"
        promoteToForegroundSafely(title, artist)
        return super.onStartCommand(intent, flags, startId)
    }

    @OptIn(UnstableApi::class)
    private fun promoteToForegroundSafely(title: String, artist: String) {
        runCatching {
            ensureNotificationChannel()
            val notif = buildMediaNotification(title, artist)
            val fgType = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PLAYBACK
            } else 0
            ServiceCompat.startForeground(this, NOTIFICATION_ID, notif, fgType)
        }.onFailure { err ->
            Diagnostics.warn("AudioService", "startForeground skipped: ${err.message}")
        }
    }

    private fun ensureNotificationChannel() {
        val nm = getSystemService(NotificationManager::class.java) ?: return
        if (nm.getNotificationChannel(CHANNEL_ID) == null) {
            val ch = NotificationChannel(
                CHANNEL_ID,
                "音乐后台播放",
                NotificationManager.IMPORTANCE_LOW
            ).apply {
                description = "用于保持 OpenList Drive 音乐在锁屏与后台持续播放"
                setShowBadge(false)
            }
            nm.createNotificationChannel(ch)
        }
    }

    @OptIn(UnstableApi::class)
    private fun buildMediaNotification(title: String, artist: String): Notification {
        val launchIntent = Intent(this, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
        }
        val contentIntent = PendingIntent.getActivity(
            this,
            1,
            launchIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )
        val builder = NotificationCompat.Builder(this, CHANNEL_ID)
            .setSmallIcon(R.drawable.drive)
            .setContentTitle(title)
            .setContentText(artist)
            .setContentIntent(contentIntent)
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .setSilent(true)
            .setVisibility(NotificationCompat.VISIBILITY_PUBLIC)
        mediaSession?.let { session ->
            builder.setStyle(MediaStyleNotificationHelper.MediaStyle(session))
        }
        return builder.build()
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
