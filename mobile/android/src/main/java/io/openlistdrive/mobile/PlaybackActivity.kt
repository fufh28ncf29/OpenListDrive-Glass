package io.openlistdrive.mobile

import android.content.Context
import android.content.Intent
import android.content.res.Configuration
import android.os.Bundle
import android.view.WindowManager
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.darkColorScheme
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.staticCompositionLocalOf
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.core.view.WindowCompat
import androidx.core.view.WindowInsetsCompat
import androidx.core.view.WindowInsetsControllerCompat
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap

internal val LocalPlayerWide = staticCompositionLocalOf { false }

// A separate, opaque, non-floating window owns the video surface and its insets.
// Keep the drive, signed paths and potentially large album cursor out of Binder.
class PlaybackActivity : ComponentActivity() {
    private data class Session(
        val drive: Drive, val video: Entry? = null, val gallery: Gallery? = null,
        val start: Int = 0, val full: Boolean = false, val budget: Int = 0,
        val book: Entry? = null, val bookSources: Boolean = false
    )
    companion object {
        private val sessions = ConcurrentHashMap<String, Session>()
        internal fun hasGallery(drive: Drive) = sessions.values.any { it.drive === drive && it.gallery != null }
        private fun open(ctx: Context, session: Session) {
            val key = UUID.randomUUID().toString()
            session.drive.clearMemCache(keepHeaders = session.gallery != null)
            sessions[key] = session
            try {
                ctx.startActivity(Intent(ctx, PlaybackActivity::class.java).putExtra("session", key))
            } catch (e: Exception) {
                sessions.remove(key)
                throw e
            }
        }
        internal fun video(ctx: Context, drive: Drive, entry: Entry) = open(ctx, Session(drive, video = entry))
        internal fun gallery(ctx: Context, drive: Drive, items: Gallery, index: Int, full: Boolean, budget: Int) =
            open(ctx, Session(drive, gallery = items, start = index, full = full, budget = budget))
        internal fun book(ctx: Context, drive: Drive, entry: Entry) = open(ctx, Session(drive, book = entry))
        internal fun bookSources(ctx: Context, drive: Drive) = open(ctx, Session(drive, bookSources = true))
    }

    private val sessionId by lazy { intent.getStringExtra("session").orEmpty() }
    internal var onVolumePageTurn: ((Int) -> Unit)? = null

    override fun onKeyDown(keyCode: Int, event: android.view.KeyEvent?): Boolean {
        val turn = onVolumePageTurn
        if (turn != null) {
            if (keyCode == android.view.KeyEvent.KEYCODE_VOLUME_UP) { turn(-1); return true }
            if (keyCode == android.view.KeyEvent.KEYCODE_VOLUME_DOWN) { turn(1); return true }
        }
        return super.onKeyDown(keyCode, event)
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        val session = sessions[sessionId] ?: return finish()
        WindowCompat.setDecorFitsSystemWindows(window, false)
        window.attributes = window.attributes.apply {
            layoutInDisplayCutoutMode = WindowManager.LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_ALWAYS
        }
        window.isNavigationBarContrastEnforced = false
        window.isStatusBarContrastEnforced = false
        window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        setContent {
            MaterialTheme(colorScheme = darkColorScheme()) {
                BoxWithConstraints(Modifier.fillMaxSize().background(Color.Black)) {
                    CompositionLocalProvider(LocalPlayerWide provides (maxWidth > maxHeight)) {
                        if (session.video != null) VideoPlayerOverlay(session.drive, session.video) { finish() }
                        else if (session.book != null) ImmersiveBookReaderStage(session.drive, session.book) { finish() }
                        else if (session.bookSources) ImmersiveBookSourcesStage { finish() }
                        else if (session.gallery != null) PhotoPagerOverlay(session.drive, session.gallery,
                            session.start, session.full, session.budget) { finish() }
                    }
                }
            }
        }
        immersive()
    }

    private fun immersive() {
        WindowCompat.getInsetsController(window, window.decorView).apply {
            systemBarsBehavior = WindowInsetsControllerCompat.BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE
            hide(WindowInsetsCompat.Type.systemBars())
        }
    }

    override fun onWindowFocusChanged(hasFocus: Boolean) {
        super.onWindowFocusChanged(hasFocus)
        if (hasFocus) immersive()
    }

    override fun onConfigurationChanged(newConfig: Configuration) {
        super.onConfigurationChanged(newConfig)
        immersive()
        window.decorView.post {
            if (isFinishing || isDestroyed) return@post
            immersive()
            val decor = window.decorView
            Diagnostics.info("Player", "window=${decor.width}x${decor.height}, cutout=${window.attributes.layoutInDisplayCutoutMode}")
        }
    }

    override fun onDestroy() {
        if (!isChangingConfigurations) sessions.remove(sessionId)
        super.onDestroy()
    }
}
