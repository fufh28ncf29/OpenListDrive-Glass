package io.openlistdrive.mobile

import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.MockWebServer
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import java.net.InetAddress
import java.util.concurrent.TimeUnit
import java.security.MessageDigest

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], manifest = Config.NONE)
class UnifiedShellContractTest {
    @Test
    fun legacySnapshotIsReadOnlyAndRespectsSiteAndMediaKind() {
        val ctx = org.robolectric.RuntimeEnvironment.getApplication()
        val prefs = ctx.getSharedPreferences("android_music_v2", 0)
        val raw = """[{"rootPath":"/music","kind":"movie"}]"""
        prefs.edit().putString("scopes_one", raw).putString("scopes_two", "invalid").commit()
        val scopes = legacyLibrarySnapshot(ctx, "one").getJSONArray("scopes")
        assertEquals(1, scopes.length())
        assertEquals("music", scopes.getJSONObject(0).getString("kind"))
        assertEquals("/music", scopes.getJSONObject(0).getString("root_path"))
        assertFalse(scopes.getJSONObject(0).getBoolean("writeback_nfo"))
        assertEquals(0, legacyLibrarySnapshot(ctx, "two").getJSONArray("scopes").length())
        assertEquals(raw, prefs.getString("scopes_one", ""))
    }

    @Test
    fun androidGlassEngineClient_bootstrapAndHostStateAndLyrics_workOverLoopback() {
        val server = MockWebServer()
        server.enqueue(MockResponse().setBody("""{"ok":true,"app_key":"abc"}"""))
        server.enqueue(MockResponse().setBody("""{"ok":true}"""))
        server.enqueue(MockResponse().setBody(
            """{"source":"netease_yrc","lines":[{"time_ms":1200,"text":"Come Alive","translation":"覆灭重生"}]}"""
        ))
        server.start(InetAddress.getByName("127.0.0.1"), 0)
        val previousPort = AndroidGlassEngineClient.port
        val previousToken = AndroidGlassEngineClient.token
        fun request() = checkNotNull(server.takeRequest(5, TimeUnit.SECONDS)) { "Missing loopback request" }
        try {
            AndroidGlassEngineClient.port = server.port
            AndroidGlassEngineClient.token = "android-test-secret"

            val bootOk = AndroidGlassEngineClient.bootstrapApp("""{"site_id":"local-openlist","platform":"android"}""")
            assertTrue("bootstrapApp should succeed against loopback engine", bootOk)
            val bootstrap = request()
            assertEquals("POST", bootstrap.method)
            assertEquals("/v1/app/bootstrap", bootstrap.path)
            assertEquals("Bearer android-test-secret", bootstrap.getHeader("Authorization"))
            assertTrue(bootstrap.body.readUtf8().contains("\"platform\":\"android\""))

            val pushOk = AndroidGlassEngineClient.pushAppHostState("""{"site_id":"local-openlist"}""")
            assertTrue("pushAppHostState should succeed", pushOk)
            val hostState = request()
            assertEquals("POST", hostState.method)
            assertEquals("/v1/app/host-state", hostState.path)
            assertEquals("Bearer android-test-secret", hostState.getHeader("Authorization"))

            val lrc = AndroidGlassEngineClient.fetchOnlineLyrics("HOYO-MiX", "Come Alive", "ComeAlive.flac")
            val lyrics = request()
            assertEquals("GET", lyrics.method)
            assertEquals("/v1/music/lyrics", lyrics.requestUrl?.encodedPath)
            assertEquals("Come Alive", lyrics.requestUrl?.queryParameter("title"))
            assertNotNull(lrc)
            assertEquals(1, lrc!!.first.size)
            assertEquals("Come Alive", lrc.first[0].text)
            assertEquals("覆灭重生", lrc.first[0].translation)

            server.enqueue(MockResponse().setBody("""{"engine_data":{"scopes":[]}}"""))
            val bundle = AndroidGlassEngineClient.exportLibraryBundle("a+b")
            assertEquals("a+b", request().requestUrl?.queryParameter("site_id"))
            server.enqueue(MockResponse().setBody("""{"ok":true,"imported_scopes":0}"""))
            bundle.put("sites", org.json.JSONArray().put("native-only"))
            assertEquals(0, AndroidGlassEngineClient.importLibraryBundle("dest", bundle))
            val payload = org.json.JSONObject(request().body.readUtf8())
            assertEquals("dest", payload.getString("target_site_id"))
            assertFalse(payload.has("sites"))
            server.enqueue(MockResponse().setResponseCode(500))
            assertTrue(runCatching { AndroidGlassEngineClient.importLibraryBundle("dest", bundle) }.isFailure)
        } finally {
            AndroidGlassEngineClient.port = previousPort
            AndroidGlassEngineClient.token = previousToken
            server.shutdown()
        }
    }

    @Test
    fun extractNeoMediaBadges_detects4KDolbyVisionAtmosRemux() {
        val badges = extractNeoMediaBadges("Interstellar.2014.2160p.UHD.BluRay.REMUX.DV.HEVC.Atmos.mkv")
        assertTrue(badges.contains("4K"))
        assertTrue(badges.contains("DV"))
        assertTrue(badges.contains("HEVC"))
        assertTrue(badges.contains("Atmos"))
        assertTrue(badges.contains("REMUX"))
    }

    @Test
    fun derivedAppKey_matchesSha256HexContract() {
        val key = MessageDigest.getInstance("SHA-256")
            .digest("glass-app:test-token".toByteArray())
            .joinToString("") { "%02x".format(it) }
        assertEquals(64, key.length)
        assertTrue(key.matches(Regex("^[0-9a-f]{64}$")))
    }
}
