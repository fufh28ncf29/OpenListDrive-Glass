package io.openlistdrive.mobile

import kotlinx.coroutines.runBlocking
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import org.robolectric.annotation.SQLiteMode
import javax.crypto.KeyGenerator

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], manifest = Config.NONE)
@SQLiteMode(SQLiteMode.Mode.NATIVE)
class IndexTest {
    private val key = KeyGenerator.getInstance("AES").generateKey()
    private fun open() = LocalIndex.open(RuntimeEnvironment.getApplication(), "test") { key }
    private fun file(path: String, dir: Boolean = false) =
        Entry(path, dir, 120, "signed", "2026-12-15T10:11:12Z", "")

    @Test fun fiftyThousandItemsResumeAndFilter() {
        var db = open()
        db.begin("/album", false, false)
        val root = db.next()!!
        db.accept(root, Batch(listOf(file("/album/2026", true), file("/album/@eaDir", true)), 0, 2))
        for (page in 1..500) {
            if (page == 31) {
                db.close()
                db = open()
                db.begin("/album", false, false)
            }
            val job = db.next()!!
            assertEquals("/album/2026", job.path)
            assertEquals(page, job.page)
            val entries = List(100) { i ->
                file("/album/2026/IMG_20261218_"+page+"_"+i+(if (i == 0) ".mov" else ".jpg"))
            }
            db.accept(job, Batch(entries, if (page < 500) page + 1 else 0, 50000))
        }
        assertNull(db.next())
        db.finish()
        db.close()
        db = open()
        db.begin("/album", false, false)
        assertNull(db.next())
        val all = db.timeline(0)
        assertEquals(50000, all.slots.size)
        assertEquals(501, all.pages)
        assertEquals(50000, all.days.single().count)
        assertEquals(49500, db.timeline(1).slots.size)
        assertEquals(500, db.timeline(2).slots.size)
        runBlocking {
            assertEquals("/album/2026/IMG_20261218_500_99.jpg", db.media(all.slots.last())?.path)
            assertEquals(100, db.cached("/album/2026", 35)?.batch?.entries?.size)
        }
        db.begin("/album", true, false)
        db.accept(db.next()!!, null)
        db.finish()
        assertEquals(1, db.timeline(0).failed)
        assertEquals(50000, db.timeline(0).slots.size)
        db.begin("/album", false, true)
        db.accept(db.next()!!, Batch(listOf(file("/album/only.jpg")), 0, 1))
        db.finish()
        assertEquals(1, db.timeline(0).slots.size)
        db.clear()
        assertEquals(0, db.timeline(0).slots.size)
        db.close()
    }

    @Test fun cappedPagesAndInterruptedScan() {
        var db = open()
        db.begin("/album", false, false)
        repeat(35) { n ->
            val job = db.next()!!
            assertEquals(n*47, job.received)
            val rows = List(47) { file("/album/${n}_$it.jpg") }
            val next = nextAlbumPage(job.page, job.received, rows.size, 35*47)
            db.accept(job, Batch(rows, next, 35*47))
            if (n == 29) {
                db.close()
                db = open()
                db.begin("/album", false, false)
            }
        }
        assertNull(db.next())
        db.finish()
        assertEquals(35*47, db.timeline(0).slots.size)
        assertEquals(2, nextAlbumPage(1, 0, 47, -1))
        assertEquals(0, nextAlbumPage(2, 47, 0, -1))
        assertTrue(runCatching { nextAlbumPage(2, 47, 0, 100) }.isFailure)
        db.close()
    }

    @Test fun failingSiblingsAndRepeatedPagesDoNotBlockOtherFolders() {
        val db = open()
        db.begin("/album", false, false)
        runBlocking {
            AlbumScanner(db) { job ->
                when (job.path) {
                    "/album" -> Batch(listOf("ok","repeat","bad1","bad2","bad3").map { file("/album/$it", true) }, 0, 5)
                    "/album/ok" -> Batch(listOf(file("/album/ok/test.jpg")), 0, 1)
                    "/album/repeat" -> {
                        check(job.page <= 2)
                        Batch(listOf(file("/album/repeat/1.jpg")), job.page+1, 3)
                    }
                    else -> error("inaccessible")
                }
            }.scan({ false }) {}
        }
        assertEquals(4, db.timeline(0).failed)
        assertEquals(2, db.timeline(0).slots.size)
        db.begin("/album", false, true)
        repeat(4) {
            val job = db.next()!!
            if (job.path.endsWith("repeat")) assertEquals(2, job.page)
            db.accept(job, Batch(listOf(file(job.path + "/2.jpg")), 0, 1))
        }
        db.finish()
        assertEquals(0, db.timeline(0).failed)
        assertEquals(6, db.timeline(0).slots.size)
        db.close()
    }

    @Test fun timelineBoundaries() {
        val days = listOf(DayGroup("2026-02-04",0,5), DayGroup("2026-02-03",5,8), DayGroup("2026-01-02",13,2), DayGroup("2025-01-01",15,1))
        assertEquals(4,dateGroups(days,0).size)
        assertEquals(DayGroup("2026-02",0,13),dateGroups(days,1).first())
        assertEquals(DayGroup("2025",15,1),dateGroups(days,2).last())
    }

    @Test fun timeoutResumesOnSamePageWithoutLosingEarlierRows() {
        var db = open()
        db.begin("/album", false, false)
        db.accept(db.next()!!, Batch(List(35) { file("/album/$it.jpg") }, 2, 36))
        var attempts = 0
        runBlocking {
            val result = runCatching {
                AlbumScanner(db) { attempts++; throw java.net.SocketTimeoutException() }.scan({false}) {}
            }
            assertTrue(result.exceptionOrNull() is java.net.SocketTimeoutException)
        }
        assertEquals(3, attempts)
        db.close()
        db = open()
        db.begin("/album",false,false)
        assertEquals(2,db.next()!!.page)
        assertEquals(35,db.timeline(0).slots.size)
        db.accept(db.next()!!, Batch(listOf(file("/album/another.mkv")),0,36))
        db.finish()
        assertEquals(36,db.timeline(0).slots.size)
        db.close()
    }
}
