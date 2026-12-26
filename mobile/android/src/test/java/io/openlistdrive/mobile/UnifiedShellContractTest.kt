package io.openlistdrive.mobile

import com.sun.net.httpserver.HttpServer
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import java.net.InetSocketAddress
import java.security.MessageDigest

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], manifest = Config.NONE)
class UnifiedShellContractTest {
    @Test
    fun androidGlassEngineClient_bootstrapAndHostStateAndLyrics_workOverLoopback() {
        var receivedBootstrapAuth = ""
        var receivedBootstrapBody = ""
        var receivedHostStatePath = ""

        val server = HttpServer.create(InetSocketAddress("127.0.0.1", 0), 0)
        server.createContext("/v1/app/bootstrap") { ex ->
            receivedBootstrapAuth = ex.requestHeaders.getFirst("Authorization") ?: ""
            receivedBootstrapBody = ex.requestBody.bufferedReader().readText()
            val resp = """{"ok":true,"app_key":"abc"}""".toByteArray()
            ex.sendResponseHeaders(200, resp.size.toLong())
            ex.responseBody.use { it.write(resp) }
        }
        server.createContext("/v1/app/host-state") { ex ->
            receivedHostStatePath = ex.requestURI.path
            ex.requestBody.close()
            val resp = """{"ok":true}""".toByteArray()
            ex.sendResponseHeaders(200, resp.size.toLong())
            ex.responseBody.use { it.write(resp) }
        }
        server.createContext("/v1/music/lyrics") { ex ->
            val resp = """{"source":"netease_yrc","lines":[{"time_ms":1200,"text":"Come Alive","translation":"覆灭重生"}]}""".toByteArray()
            ex.sendResponseHeaders(200, resp.size.toLong())
            ex.responseBody.use { it.write(resp) }
        }
        server.start()

        try {
            AndroidGlassEngineClient.port = server.address.port
            AndroidGlassEngineClient.token = "android-test-secret"

            val bootOk = AndroidGlassEngineClient.bootstrapApp("""{"site_id":"local-openlist","platform":"android"}""")
            assertTrue("bootstrapApp should succeed against loopback engine", bootOk)
            assertEquals("Bearer android-test-secret", receivedBootstrapAuth)
            assertTrue(receivedBootstrapBody.contains("\"platform\":\"android\""))

            val pushOk = AndroidGlassEngineClient.pushAppHostState("""{"site_id":"local-openlist"}""")
            assertTrue("pushAppHostState should succeed", pushOk)
            assertEquals("/v1/app/host-state", receivedHostStatePath)

            val lrc = AndroidGlassEngineClient.fetchOnlineLyrics("HOYO-MiX", "Come Alive", "ComeAlive.flac")
            assertNotNull(lrc)
            assertEquals(1, lrc!!.first.size)
            assertEquals("Come Alive", lrc.first[0].text)
            assertEquals("覆灭重生", lrc.first[0].translation)
        } finally {
            AndroidGlassEngineClient.port = 0
            AndroidGlassEngineClient.token = ""
            server.stop(0)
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
