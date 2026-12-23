package io.openlistdrive.shared

import io.openlistdrive.shared.nas.*
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue

class NasCoreTests {
    @Test
    fun routeSelectorPrefersVerifiedLanThenTailscaleThenPublicAndBlocksMismatchCredentials() {
        val lan = ServiceEndpoint("ep-lan", EndpointKind.LAN, "http://192.168.1.50:5244", expectedIdentityFingerprint = "nas-home-openlist")
        val ts = ServiceEndpoint("ep-ts", EndpointKind.TAILSCALE, "http://100.88.1.50:5244", expectedIdentityFingerprint = "nas-home-openlist")
        val pub = ServiceEndpoint("ep-pub", EndpointKind.PUBLIC_HTTPS, "https://nas.example.com", basePathPrefix = "/openlist", expectedIdentityFingerprint = "nas-home-openlist")
        val instance = NasServiceInstance(
            instanceId = "svc-nas-openlist",
            deviceId = "nas-home",
            kind = ServiceKind.OPENLIST,
            displayName = "家庭 NAS OpenList",
            endpoints = listOf(pub, ts, lan)
        )

        // 1. At home: LAN & Tailscale both verified -> LAN wins
        val homeRoute = EndpointRouter.selectRoute(
            instance,
            mapOf(
                "ep-lan" to EndpointProbeResult("ep-lan", RouteHealth.VERIFIED, latencyMs = 4, observedFingerprint = "nas-home-openlist", checkedAtEpochSec = 100),
                "ep-ts" to EndpointProbeResult("ep-ts", RouteHealth.VERIFIED, latencyMs = 28, observedFingerprint = "nas-home-openlist", checkedAtEpochSec = 100)
            )
        )
        assertEquals("ep-lan", homeRoute.selectedEndpoint?.id)
        assertTrue(homeRoute.allowCredentials)
        assertEquals("局域网", homeRoute.routeLabel)

        // 2. Away on mobile network: LAN unreachable -> falls over to Tailscale seamlessly without new site
        val awayRoute = EndpointRouter.selectRoute(
            instance,
            mapOf(
                "ep-lan" to EndpointProbeResult("ep-lan", RouteHealth.UNREACHABLE, error = "timeout"),
                "ep-ts" to EndpointProbeResult("ep-ts", RouteHealth.VERIFIED, latencyMs = 35, observedFingerprint = "nas-home-openlist", checkedAtEpochSec = 200)
            )
        )
        assertEquals("ep-ts", awayRoute.selectedEndpoint?.id)
        assertTrue(awayRoute.allowCredentials)
        assertEquals("Tailscale", awayRoute.routeLabel)

        // 3. Coffee-shop LAN IP collision with stranger service -> blocks credential sending!
        val spoofRoute = EndpointRouter.selectRoute(
            instance,
            mapOf(
                "ep-lan" to EndpointProbeResult("ep-lan", RouteHealth.VERIFIED, latencyMs = 2, observedFingerprint = "stranger-router"),
                "ep-ts" to EndpointProbeResult("ep-ts", RouteHealth.UNREACHABLE)
            )
        )
        assertEquals(RouteHealth.IDENTITY_MISMATCH, spoofRoute.health)
        assertFalse(spoofRoute.allowCredentials)

        // 4. Redirect guard blocks cross-origin & HTTPS downgrade
        assertTrue(EndpointRouter.isSafeAuthenticatedRedirect("https://nas.example.com/a", "https://nas.example.com/b"))
        assertFalse(EndpointRouter.isSafeAuthenticatedRedirect("https://nas.example.com/a", "http://nas.example.com/b"))
        assertFalse(EndpointRouter.isSafeAuthenticatedRedirect("https://nas.example.com/a", "https://evil.example.com/b"))
    }

    @Test
    fun offlineDownloadProtocolAndIdempotencyGuardHandleLostResponsesAndTransferFailures() {
        val urls = OpenListOfflineProtocol.validateUrls("https://a.com/1.mkv\nmagnet:?xt=urn:btih:ABC\ninvalid://foo\nhttps://a.com/1.mkv")
        assertEquals(2, urls.size)
        assertEquals("家庭 NAS → aria2 → /Crypt/Movies", OpenListOfflineProtocol.buildSummaryPreview("家庭 NAS", "aria2", "/Crypt/Movies/"))

        assertEquals(UnifiedTaskStage.DOWNLOADING, OpenListOfflineProtocol.classifyDownloadTaskStage(OpenListOfflineProtocol.TACHE_RUNNING))
        assertEquals(UnifiedTaskStage.TRANSFERRING, OpenListOfflineProtocol.classifyDownloadTaskStage(OpenListOfflineProtocol.TACHE_SUCCEEDED))
        assertEquals(UnifiedTaskStage.TRANSFER_FAILED, OpenListOfflineProtocol.classifyTransferTaskStage(OpenListOfflineProtocol.TACHE_FAILED))
        assertEquals(UnifiedTaskStage.COMPLETED, OpenListOfflineProtocol.classifyTransferTaskStage(OpenListOfflineProtocol.TACHE_SUCCEEDED))

        // Duplicate click / lost response within 30s window is blocked
        val key = SubmissionGuard.buildIdempotencyKey("svc-nas", "admin", "/Crypt/Movies", urls)
        val pending = listOf(PendingSubmission(key, "svc-nas", "admin", "/Crypt/Movies", urls, createdAtEpochSec = 1000, pendingVerification = true))
        assertTrue(SubmissionGuard.shouldBlockDuplicate(pending, key, nowEpochSec = 1010))
        assertFalse(SubmissionGuard.shouldBlockDuplicate(pending, key, nowEpochSec = 1045))

        // Server cleared history -> distinguishes REMOTE_MISSING vs COMPLETED
        val activeTask = UnifiedTask("k1", "nas", "家庭 NAS", "svc-nas", "admin", UnifiedTaskEngine.OPENLIST_ARIA2, "tid-9", "movie.mkv", stage = UnifiedTaskStage.DOWNLOADING)
        val reconciled = OpenListOfflineProtocol.reconcileMissingRemoteTask(activeTask, emptySet())
        assertEquals(UnifiedTaskStage.REMOTE_MISSING, reconciled.stage)
    }

    @Test
    fun qbittorrentAndDsmProtocolsAdaptVersionsSeedingSafetyAndContainerImpact() {
        // qBittorrent v4 vs v5 action adaptation
        assertFalse(QbittorrentProtocol.usesV5Actions("2.9.3"))
        assertEquals("/api/v2/torrents/pause", QbittorrentProtocol.pauseActionPath("2.9.3"))
        assertTrue(QbittorrentProtocol.usesV5Actions("2.11.2"))
        assertEquals("/api/v2/torrents/stop", QbittorrentProtocol.pauseActionPath("2.11.2"))
        assertEquals("/api/v2/torrents/start", QbittorrentProtocol.resumeActionPath("2.11.2"))

        // Seeding vs downloading vs safe delete
        assertEquals(UnifiedTaskStage.SEEDING, QbittorrentProtocol.classifyTorrentState("stalledUP"))
        assertEquals(UnifiedTaskStage.DOWNLOADING, QbittorrentProtocol.classifyTorrentState("downloading"))
        assertTrue(QbittorrentProtocol.isSafeDeleteRequest(deleteFiles = false, explicitlyConfirmed = false))
        assertFalse(QbittorrentProtocol.isSafeDeleteRequest(deleteFiles = true, explicitlyConfirmed = false))
        assertTrue(QbittorrentProtocol.isSafeDeleteRequest(deleteFiles = true, explicitlyConfirmed = true))

        // Explicit path mapping (no blind concatenation)
        val mapping = PathMapping("m1", "nas", "site-nas", "/NAS/Downloads", "/downloads", "/data/downloads", verifiedWritable = true)
        assertEquals("/NAS/Downloads/Movies/a.mkv", mapping.mapContainerToOpenList("/data/downloads/Movies/a.mkv"))
        assertNull(mapping.mapContainerToOpenList("/other/secret.txt"))
        assertEquals("/downloads/Movies/a.mkv", mapping.mapOpenListToDsmShare("/NAS/Downloads/Movies/a.mkv"))

        // DSM OTP + critical container warning
        assertEquals(DsmAuthOutcome.OTP_REQUIRED, DsmProtocol.classifyAuthErrorCode(403))
        assertNotNull(DsmProtocol.containerRestartImpactWarning("openlist", "openlistteam/openlist:latest"))
        assertNotNull(DsmProtocol.containerRestartImpactWarning("qbittorrent", "linuxserver/qbittorrent"))
        assertNull(DsmProtocol.containerRestartImpactWarning("homepage", "ghcr.io/gethomepage/homepage"))
    }
}
