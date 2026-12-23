package io.openlistdrive.shared

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertTrue

class SharedCoreTests {
    @Test
    fun testOpenListPathNormalizationAndNtfsSanitization() {
        assertEquals("/", OpenListPath.normalize(""))
        assertEquals("/Quark/Photos", OpenListPath.normalize("\\Quark\\Sub\\..\\Photos/"))
        assertEquals("/Quark", OpenListPath.parent("/Quark/Photos"))
        assertEquals("Photos", OpenListPath.basename("/Quark/Photos"))
        assertEquals("Sub/a.mkv", OpenListPath.relativePath("/Quark/Sub/a.mkv", "/Quark"))
        assertEquals("来自_分享", OpenListPath.sanitizeForNtfs("来自:分享"))
        assertEquals("_CON.txt", OpenListPath.sanitizeForNtfs("CON.txt"))
    }

    @Test
    fun testIgnoreRuleMatcher() {
        assertTrue(IgnoreRuleMatcher.shouldIgnore("folder/.DS_Store"))
        assertTrue(IgnoreRuleMatcher.shouldIgnore("work/download.openlistdrive.tmp"))
        assertTrue(IgnoreRuleMatcher.shouldIgnore("nas/@eaDir/thumb.jpg"))
        assertFalse(IgnoreRuleMatcher.shouldIgnore("movies/sample.mkv"))
    }

    @Test
    fun testDriverCapabilityMatrixQuarkProxyRules() {
        assertTrue(DriverCapabilityMatrix.requiresWebDavNativeProxy("Quark", "302_redirect", false))
        assertTrue(DriverCapabilityMatrix.requiresWebDavNativeProxy("BaiduNetdisk", "", false))
        assertFalse(DriverCapabilityMatrix.requiresWebDavNativeProxy("Quark", "native_proxy", false))
        assertFalse(DriverCapabilityMatrix.requiresWebDavNativeProxy("Quark", "302_redirect", true))
        assertFalse(DriverCapabilityMatrix.requiresWebDavNativeProxy("Local", "302_redirect", false))
    }

    @Test
    fun testLivePhotoAndVideoSidecarMatching() {
        val files = listOf(
            "/Photos/IMG_0001.HEIC",
            "/Photos/IMG_0001.MOV",
            "/Videos/Trip.mkv",
            "/Videos/Trip.nfo",
            "/Videos/Trip-poster.jpg",
            "/Videos/Trip.zh.srt"
        )
        val livePairs = MediaSidecarMatcher.pairLivePhotos(files)
        assertEquals(1, livePairs.size)
        assertEquals("/Photos/IMG_0001.HEIC", livePairs[0].stillImagePath)
        assertEquals("/Photos/IMG_0001.MOV", livePairs[0].motionVideoPath)

        val sidecars = MediaSidecarMatcher.matchVideoSidecars(files)
        val trip = sidecars["/Videos/Trip.mkv"]!!
        assertEquals("/Videos/Trip.nfo", trip.nfoPath)
        assertEquals("/Videos/Trip-poster.jpg", trip.posterPath)
        assertEquals(listOf("/Videos/Trip.zh.srt"), trip.subtitlePaths)
    }

    @Test
    fun testConflictResolverAndRcloneAutoTuner() {
        assertEquals(
            ConflictAction.KEEP_BOTH_WITH_CONFLICT_COPY,
            ConflictResolver.evaluate(localModifiedAfterSync = true, remoteModifiedAfterSync = true)
        )
        assertEquals(
            "notes (conflict-MacBook-20261223).md",
            ConflictResolver.buildConflictCopyName("notes.md", "MacBook", "20261223")
        )

        val hw32 = RcloneHardwareProfile(
            totalRamBytes = 32L * 1024 * 1024 * 1024,
            cacheDriveFreeBytes = 500L * 1024 * 1024 * 1024,
            cpuCount = 12
        )
        val plan = RcloneAutoTuner.computePlan(RcloneMountPreset.STREAMING, hw32)
        assertEquals("full", plan.vfsCacheMode)
        assertEquals(20480L, plan.vfsCacheMaxSizeMB)
        assertEquals(256, plan.vfsReadAheadMB)
        assertEquals(4, plan.multiThreadStreams)
        assertTrue(LiquidGlassTokens.toJson().contains("Apple Liquid Glass"))
    }
}
