package io.openlistdrive.mobile

import org.junit.Assert.*
import org.junit.Test

class BrowserTest {
    @Test fun albumTicksPreserveLargeSnapshotsUntilEnoughPagesChange() {
        assertTrue(shouldRefreshTimeline(0, 1, 35))
        assertFalse(shouldRefreshTimeline(10, 34, 50000))
        assertTrue(shouldRefreshTimeline(10, 135, 50000))
        assertTrue(shouldRefreshTimeline(101, 1, 50000))
    }

    @Test fun sharedThumbnailBudgetCountsReplacementsAndEvictsOldest() {
        val dir = java.nio.file.Files.createTempDirectory("thumb-test").toFile()
        try {
            val a = dir.resolve("a")
            val b = dir.resolve("b")
            ThumbnailBudget.write(a, 100) { it.write(ByteArray(60)) }
            ThumbnailBudget.write(a, 100) { it.write(ByteArray(40)) }
            a.setLastModified(1000)
            ThumbnailBudget.write(b, 100) { it.write(ByteArray(60)) }
            assertTrue(a.exists() && b.exists())
            ThumbnailBudget.write(b, 100) { it.write(ByteArray(70)) }
            assertFalse(a.exists())
            assertEquals(70L, b.length())
            ThumbnailBudget.clear(dir)
            assertEquals(0, dir.listFiles()!!.size)
        } finally { dir.deleteRecursively() }
    }

    @Test fun mixedOrientationKeepsAspectAndFillsRow() {
        val ratios = listOf(.5f, 1f, 2f)
        val h = photoRowHeight(354f, 3, ratios)
        assertEquals(100f, h, .01f)
        assertEquals(354f, ratios.sum()*h + 4f, .01f)
        assertTrue(photoRowHeight(354f, 3, listOf(.5f)) < 160f)
    }
    @Test fun dnsFailureIsTransientButNotAnAuthFailure() {
        assertTrue(isNameResolutionFailure("dial tcp: lookup api.cloud.189.cn: no such host"))
        assertTrue(isNameResolutionFailure("Unable to resolve host"))
        assertFalse(isNameResolutionFailure("token expired"))
    }

    private fun entry(name: String) = Entry(name, false, 1, "", "", "")
    private val first = Folder(Batch(listOf(entry("a")), 2, 2), 1, 1000)
    @Test fun pagesAppendWithoutReorderingEvenWhenLaterFoldersSortFirst() {
        val p1 = List(100) { entry("/Z-$it.txt").copy(size = (it+10).toLong()) }
        val p2 = listOf(entry("/A").copy(dir = true)) + List(99) { entry("/A-$it.txt") }
        val p3 = listOf(p2.last(), entry("/0.txt"), entry("/0.txt"))
        val start = Folder(Batch(p1, 2, 201), 1)
        val joined = start.append(Batch(p2, 3, 201)).append(Batch(p3, 0, 201))
        assertEquals(listOf(100, 200, 201), joined.pageEnds)
        val history = FolderHistory()
        history.put("/", joined)
        history.position("/", 98 to 7, 99 to 6)
        val restored = history["/"]!!
        for (by in SortOption.entries) for (desc in listOf(false, true)) {
            val rows = restored.ordered(restored.batch.entries, by, desc)
            assertEquals(SidecarAnalyzer.sort(p1, by, desc), rows.take(100))
            assertEquals(SidecarAnalyzer.sort(p2, by, desc), rows.drop(100).take(100))
            assertEquals("/0.txt", rows.last().path)
        }
        assertEquals("/A", restored.ordered(restored.batch.entries.drop(1), SortOption.NAME, false)[99].path)
        assertTrue(runCatching { start.append(Batch(p1, 3, 201)) }.isFailure)
        history.put("/other", start)
        history.remove(setOf("/"))
        assertNull(history["/"])
        assertEquals(start, history["/other"])
    }

    @Test fun appleMotionIsFolderScoped() {
        val still = entry("/a/IMG_1001.HEIC")
        val mov = entry("/a/img_1001.MOV").copy(size = 20L * 1024 * 1024)
        assertTrue(still.heif && still.photo && mov.liveMotion)
        assertEquals(still.motionKey, mov.motionKey)
        assertNotEquals(still.motionKey, entry("/b/IMG_1001.mov").motionKey)
        assertFalse(mov.copy(size = 80L * 1024 * 1024).liveMotion)
    }
    @Test fun returnToParentRestoresPagesAndPositions() {
        val h = FolderHistory()
        val merged = first.append(Batch(listOf(entry("a"), entry("b")), 0, 2))
        h.put("/", merged)
        h.position("/", 4 to 7, 5 to 9)
        h.put("/child", first)
        val parent = h["/"]!!
        assertEquals(listOf("a", "b"), parent.batch.entries.map { it.path })
        assertEquals(2, parent.pages)
        assertEquals(0, parent.batch.next)
        assertEquals(4 to 7, parent.grid)
        assertEquals(5 to 9, parent.list)
        assertTrue(parent.fresh(120999))
        assertFalse(parent.fresh(121000))
        assertFalse(parent.fresh(999))
    }
    @Test fun emptyDirectoryIsAHitAndLruIsBounded() {
        val h = FolderHistory()
        repeat(24) { h.put("$it", first) }
        assertNotNull(h["0"])
        h.put("empty", Folder(Batch(emptyList(), 0, 0), 1))
        assertNull(h["1"])
        assertNotNull(h["0"])
        assertNotNull(h["empty"])
        h.clear()
        assertNull(h["empty"])
    }
    @Test fun limitsTotalItems() {
        val h = FolderHistory()
        h.put("large", Folder(Batch(List(4000) { entry("$it") }, 0, 4000), 40))
        h.put("small", first)
        assertNull(h["large"])
        assertNotNull(h["small"])
    }
    @Test fun unknownAndLongMediaTimes() {
        assertEquals("--:--", videoTime(-1))
        assertEquals("01:02", videoTime(62001))
        assertEquals("1:02:03", videoTime(3723000))
    }
    @Test fun encryptedRestartAndInvalidation() {
        val root = java.nio.file.Files.createTempDirectory("drive-cache").toFile()
        try {
            val key = javax.crypto.KeyGenerator.getInstance("AES").generateKey()
            fun cache(site: String) = DirectoryCache(root, site) { key }
            val firstDrive = cache("site")
            val epoch = firstDrive.generation
            val batch = Folder(Batch(listOf(entry("/private-name.jpg").copy(sign = "private-signature")), 0, 1), 1)
            firstDrive.save("/", batch, epoch)
            val file = root.walkTopDown().single { it.isFile }
            assertFalse(file.readBytes().decodeToString().contains("private-"))
            kotlinx.coroutines.runBlocking {
                assertEquals(batch, cache("site").read("/"))
                assertNull(cache("site").read("/other"))
                assertNull(cache("other").read("/"))
                file.writeBytes(file.readBytes().dropLast(1).toByteArray())
                assertNull(cache("site").read("/"))
                firstDrive.invalidate()
                assertFalse(firstDrive.rememberFolder("/", batch, epoch))
                firstDrive.save("/", batch, epoch)
                assertNull(cache("site").read("/"))
                firstDrive.save("/", batch.copy(time = 1L), firstDrive.generation)
                assertNull(cache("site").read("/"))
            }
        } finally {
            root.deleteRecursively()
        }
    }
}
