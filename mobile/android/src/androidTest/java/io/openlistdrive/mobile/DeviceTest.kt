package io.openlistdrive.mobile

import android.graphics.Bitmap
import android.graphics.Color
import android.view.View
import android.view.ViewGroup
import android.view.WindowInsets
import android.view.WindowManager
import androidx.media3.ui.PlayerView
import androidx.test.core.app.ActivityScenario
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import androidx.test.runner.lifecycle.ActivityLifecycleMonitorRegistry
import androidx.test.runner.lifecycle.Stage
import androidx.test.uiautomator.By
import androidx.test.uiautomator.UiDevice
import androidx.test.uiautomator.Until
import java.io.ByteArrayOutputStream
import java.net.InetAddress
import java.util.concurrent.atomic.AtomicInteger
import okhttp3.mockwebserver.Dispatcher
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.MockWebServer
import okhttp3.mockwebserver.RecordedRequest
import okio.Buffer
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith

@RunWith(AndroidJUnit4::class)
@androidx.annotation.OptIn(androidx.media3.common.util.UnstableApi::class)
class DeviceTest {
    private val instrumentation = InstrumentationRegistry.getInstrumentation()
    private val device = UiDevice.getInstance(instrumentation)
    private val context = instrumentation.targetContext
    private val requests = AtomicInteger()
    private val movie by lazy { instrumentation.context.assets.open("fixture.mp4").use { it.readBytes() } }
    private val mkv by lazy { instrumentation.context.assets.open("fixture.mkv").use { it.readBytes() } }
    // Synthetic 128x96 HEVC still in a HEIF container, no photo metadata.
    private val heic = java.util.Base64.getDecoder().decode("AAAAGGZ0eXBoZWljAAAAAG1pZjFoZWljAAABPW1ldGEAAAAAAAAAIWhkbHIAAAAAAAAAAHBpY3QAAAAAAAAAAAAAAAAAAAAADnBpdG0AAAAAAAEAAAAeaWxvYwAAAABEAAABAAEAAAABAAABXQAAAG8AAAAmaWluZgAAAAAAAQAAABhpbmZlAgAAAAABAABodmMxaW1nAAAAAL5pcHJwAAAAoGlwY28AAAB0aHZjQwEECAAAAJ+oAAAAAB7wAPz9+PgAAA8DoAABABdAAQwB//8ECAAAAwCfqAAAAwAAHroCQKEAAQAoQgEBBAgAAAMAn6gAAAMAAB6gECBhZbqSTK8BaAgAAAMACAAAAwDIQKIAAQAHRAHBcrAiQAAAABRpc3BlAAAAAAAAAIAAAABgAAAAEHBpeGkAAAAAAwgICAAAABZpcG1hAAAAAAAAAAEAAQOBAgMAAAB3bWRhdAAAABdAAQwB//8ECAAAAwCfqAAAAwAAHroCQAAAAChCAQEECAAAAwCfqAAAAwAAHqAQIGFlupJMrwFoCAAAAwAIAAADAMhAAAAAB0QBwXKwIkAAAAAZKAGveOsCAYXd4f/cKqXcJ1RUYR7klybHEg==")
    private val image by lazy {
        ByteArrayOutputStream().also { output ->
            Bitmap.createBitmap(120, 120, Bitmap.Config.ARGB_8888).apply {
                eraseColor(Color.BLUE)
                compress(Bitmap.CompressFormat.JPEG, 80, output)
            }
        }.toByteArray()
    }

    private fun file(name: String, folder: Boolean = false) = JSONObject()
        .put("name", name).put("is_dir", folder).put("size", if (folder) 0 else image.size)
        .put("modified", "2026-12-01T12:00:00Z")

    private fun fixture() = object : Dispatcher() {
        override fun dispatch(request: RecordedRequest): MockResponse {
            val url = request.path.orEmpty()
            if (url.startsWith("/p/")) {
                if (".HEIC" in url) return MockResponse().setHeader("Content-Type", "image/heic")
                    .setBody(Buffer().write(heic))
                if (".mkv" in url) {
                    val offset = request.getHeader("Range")?.substringAfter("bytes=")?.substringBefore("-")?.toIntOrNull() ?: 0
                    if (offset !in mkv.indices) return MockResponse().setResponseCode(416)
                    val reply = MockResponse().setHeader("Content-Type","video/x-matroska").setHeader("Accept-Ranges","bytes")
                    if (request.getHeader("Range") != null) reply.setResponseCode(206).setHeader("Content-Range","bytes $offset-${mkv.size-1}/${mkv.size}")
                    return reply.setBody(Buffer().write(mkv,offset,mkv.size-offset))
                }
                val video = ".mp4" in url || ".MOV" in url
                return MockResponse().setHeader("Content-Type", if (video) "video/mp4" else "image/jpeg")
                    .setBody(Buffer().write(if (video) movie else image))
            }
            if (url != "/api/fs/list") return MockResponse().setResponseCode(404)
            val input = JSONObject(request.body.readUtf8())
            val path = input.getString("path")
            val page = input.getInt("page")
            val entries = JSONArray()
            var total = 0
            if (path != "/") requests.incrementAndGet()
            when (path) {
                "/" -> {
                    total = 4
                    if (page == 1) entries.put(file("demo.mp4")).put(file("other.mkv"))
                    else entries.put(file("aaa.HEIC").put("size", heic.size)).put(file("aaa.MOV").put("size", movie.size))
                }
                "/album" -> {
                    repeat(35) { entries.put(file("folder-$it", true)) }
                    entries.put(file("large", true))
                    repeat(47) { entries.put(file("photo-$it.jpg")) }
                }
                "/album/large" -> {
                    // Deliberately return a smaller page than requested.
                    total = 105
                    val start = (page - 1) * 25
                    for (i in start until minOf(105, start + 25)) entries.put(file("large-$i.jpg"))
                }
                else -> entries.put(file("item.jpg"))
            }
            val data = JSONObject().put("content", entries).put("total", maxOf(total, entries.length()))
            return MockResponse().setHeader("Content-Type", "application/json")
                .setBody(JSONObject().put("code", 200).put("data", data).toString())
        }
    }

    private fun player(view: View): PlayerView? {
        if (view is PlayerView) return view
        if (view is ViewGroup) for (i in 0 until view.childCount) player(view.getChildAt(i))?.let { return it }
        return null
    }

    private fun checkFullscreen() {
        var last = "activity never resumed"
        repeat(100) {
            var passed = false
            instrumentation.runOnMainSync {
                val activity = ActivityLifecycleMonitorRegistry.getInstance().getActivitiesInStage(Stage.RESUMED)
                    .filterIsInstance<PlaybackActivity>().firstOrNull() ?: return@runOnMainSync
                val window = activity.window
                val bounds = activity.windowManager.currentWindowMetrics.bounds
                val view = player(window.decorView) ?: return@runOnMainSync
                val loc = IntArray(2)
                view.getLocationOnScreen(loc)
                val insets = window.decorView.rootWindowInsets ?: return@runOnMainSync
                val bars = insets.isVisible(WindowInsets.Type.statusBars()) || insets.isVisible(WindowInsets.Type.navigationBars())
                val cutout = window.attributes.layoutInDisplayCutoutMode
                val playing = view.player?.isPlaying == true
                last = "window=$bounds surface=${view.width}x${view.height} x=${loc[0]} y=${loc[1]} bars=$bars cutout=$cutout playing=$playing"
                passed = bounds.width() > bounds.height() && !bars && playing && loc.all { it == 0 } &&
                    cutout == WindowManager.LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_ALWAYS &&
                    view.width == bounds.width() && view.height == bounds.height()
            }
            if (passed) {
                android.util.Log.i("DriveCheck", last)
                return
            }
            Thread.sleep(200)
        }
        fail(last)
    }

    private fun hasPlayingSurface(view: View): Boolean {
        if (view.contentDescription == "VLC 视频播放中") return true
        if (view is ViewGroup) for (i in 0 until view.childCount) if (hasPlayingSurface(view.getChildAt(i))) return true
        return false
    }

    private fun waitForMotion() {
        repeat(100) {
            var running = false
            instrumentation.runOnMainSync {
                val activity = ActivityLifecycleMonitorRegistry.getInstance().getActivitiesInStage(Stage.RESUMED)
                    .filterIsInstance<PlaybackActivity>().firstOrNull()
                val view = activity?.window?.decorView
                running = view != null && (player(view)?.player?.isPlaying == true || hasPlayingSurface(view))
            }
            if (running) return
            Thread.sleep(150)
        }
        fail("paired MOV did not start")
    }

    private fun waitForVlc() {
        repeat(150) {
            var advanced = false
            instrumentation.runOnMainSync {
                val player = ActivityLifecycleMonitorRegistry.getInstance().getActivitiesInStage(Stage.RESUMED)
                    .filterIsInstance<PlaybackActivity>().firstOrNull()
                advanced = player != null && hasPlayingSurface(player.window.decorView)
            }
            if (advanced) return
            Thread.sleep(200)
        }
        fail("VLC did not advance MKV")
    }

    // A fresh emulator may show the Android full-screen tutorial over the app.
    private fun dismissTutorial() {
        if (device.hasObject(By.textContains("Viewing full screen"))) {
            device.findObject(By.text(java.util.regex.Pattern.compile("(?i)got it")))?.click()
            device.waitForIdle(1000)
        }
    }

    private fun leavePlayback() {
        repeat(6) {
            dismissTutorial()
            var stillPlaying = false
            instrumentation.runOnMainSync {
                stillPlaying = ActivityLifecycleMonitorRegistry.getInstance().getActivitiesInStage(Stage.RESUMED)
                    .any { it is PlaybackActivity }
            }
            if (!stillPlaying) return
            device.pressBack()
            device.waitForIdle(1200)
            Thread.sleep(450)
        }
        fail("playback did not close")
    }

    private fun waitForFilePage() {
        repeat(100) {
            var ready = false
            instrumentation.runOnMainSync {
                val activity = ActivityLifecycleMonitorRegistry.getInstance().getActivitiesInStage(Stage.RESUMED)
                    .filterIsInstance<MainActivity>().firstOrNull()
                val decor = activity?.window?.decorView
                ready = decor != null && decor.hasWindowFocus() && decor.height > decor.width
            }
            if (ready && device.hasObject(By.textContains("other.mkv"))) {
                device.waitForIdle(1200)
                instrumentation.waitForIdleSync()
                return
            }
            Thread.sleep(180)
        }
        fail("drive not focused in portrait")
    }

    private fun openPlayback(text: String) {
        repeat(3) {
            waitForFilePage()
            device.findObject(By.textContains(text))?.click()
            if (device.wait(Until.gone(By.textContains("Fixture")), 3500)) return
        }
        fail("file card did not open: $text")
    }

    @Test fun playAndScan() {
        // Only run in a disposable emulator with a new app installation.
        check(android.os.Build.FINGERPRINT.contains("generic") || android.os.Build.MODEL.contains("sdk") || android.os.Build.HARDWARE == "ranchu")
        check(context.getSharedPreferences("openlist_sites", 0).all.isEmpty())
        val server = MockWebServer()
        server.dispatcher = fixture()
        server.start(InetAddress.getByName("127.0.0.1"), 0)
        try {
            kotlinx.coroutines.runBlocking {
                val drive = Drive(context, "http://127.0.0.1:${server.port}", "", "probe", "Probe", false)
                val item = Entry("/probe.jpg", false, image.size.toLong(), "", "v1", "")
                val before = server.requestCount
                assertNotNull(drive.bitmap(item, false, false))
                drive.fetchExif(item)
                assertNotNull(drive.bitmap(item, true, false))
                assertEquals(before + 1, server.requestCount)
                drive.fetchExif(item.copy(modified = "v2"))
                assertEquals(before + 2, server.requestCount)
                val still = item.copy(path = "/aaa.HEIC", size = heic.size.toLong())
                val decoded = checkNotNull(drive.bitmap(still, true, false)) { "HEIC decode failed" }
                assertEquals(128, decoded.width)
                assertEquals(96, decoded.height)
                android.util.Log.i("DriveCheck", "HEIC preview decoded at 128x96")
                android.util.Log.i("DriveCheck", "One HTTP request for small preview, EXIF and original, invalidated on change")
            }
            val site = SiteConfig("fixture", "Fixture", false, "http://127.0.0.1:${server.port}")
            SiteStore.saveSites(context, listOf(site))
            assertEquals(site, SiteStore.loadSites(context).single())
            assertFalse(context.getSharedPreferences("openlist_sites", 0).all.toString().contains(site.baseURL))
            SiteStore.setActiveId(context, site.id)
            context.getSharedPreferences("drive", 0).edit().putString("source", "/album").commit()
            device.setOrientationNatural()
            ActivityScenario.launch(MainActivity::class.java).use {
              try {
                waitForFilePage()
                device.wait(Until.findObject(By.textContains("2/4")), 8000)?.click() ?: fail("short page stopped early")
                val added = device.wait(Until.findObject(By.textContains("aaa.HEIC")), 8000)
                val first = device.findObject(By.textContains("demo.mp4"))
                assertTrue("appended files displaced originals", first != null && added != null &&
                    first.visibleBounds.top < added.visibleBounds.top)
                android.util.Log.i("DriveCheck", "Short page appended below existing grid rows")
                added!!.click()
                device.wait(Until.findObject(By.text("实况")), 10000)?.click() ?: fail("no paired MOV")
                assertTrue("cannot switch back to still", device.wait(Until.hasObject(By.text("静态")), 10000))
                waitForMotion()
                device.findObject(By.text("静态"))?.click()
                assertTrue(device.wait(Until.hasObject(By.text("实况")), 10000))
                android.util.Log.i("DriveCheck", "HEIC and MOV switched in the gallery")
                leavePlayback()
                openPlayback("demo.mp4")
                device.wait(Until.findObject(By.desc("横屏全屏")), 20000)?.click() ?: fail("fullscreen control absent")
                checkFullscreen()
                leavePlayback()
                openPlayback("other.mkv")
                waitForVlc()
                android.util.Log.i("DriveCheck","MKV advanced on VLC")
                leavePlayback()
                waitForFilePage()
                for (attempt in 1..3) {
                    val tab = device.findObject(By.descContains("时光")) ?: device.findObject(By.textContains("时光"))
                    tab?.click()
                    if (device.wait(Until.hasObject(By.text("时光相册")), 3000)) break
                }
                val finished = device.wait(Until.hasObject(By.textContains("索引完成 · 187 项")), 45000)
                assertTrue("requests=${requests.get()}", finished)
                assertEquals(41, requests.get())
                android.util.Log.i("DriveCheck", "Read 41 pages, 187 images in actual album UI")
                device.waitForIdle(1200)
                device.wait(Until.findObject(By.descContains("photo-0.jpg")), 10000)?.click() ?: fail("no album preview")
                assertTrue(device.wait(Until.hasObject(By.textContains(" / 187")), 8000))
                device.waitForIdle(1200)
                val w = device.displayWidth
                val y = device.displayHeight / 2
                dismissTutorial()
                device.swipe(w * 9 / 10, y, w / 10, y, 20)
                assertTrue("swipe failed", device.wait(Until.hasObject(By.text("2 / 187")), 10000))
                android.util.Log.i("DriveCheck", "Horizontal swipe reached 2 / 187")
                device.pressBack()
              } catch (error: Throwable) {
                val xml = ByteArrayOutputStream()
                device.dumpWindowHierarchy(xml)
                val fields = Regex("""(?:text|content-desc)="([^"]+)"""").findAll(xml.toString()).map { it.groupValues[1] }.take(45).toList()
                android.util.Log.i("DriveCheck", "Screen at failure: $fields")
                throw error
              }
            }
        } finally {
            device.unfreezeRotation()
            server.shutdown()
        }
    }
}
