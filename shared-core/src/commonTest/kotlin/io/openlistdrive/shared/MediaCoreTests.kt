package io.openlistdrive.shared

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNotEquals
import kotlin.test.assertNull
import kotlin.test.assertTrue

class MediaCoreTests {
    @Test
    fun audioQueueSupports237TrackMultiPageOutOfOrderAppendWithoutDisruptingCurrentTrack() {
        val page1 = (1..100).map { i ->
            MediaRef(siteId = "local", path = "/Music/Track_${i.toString().padStart(3, '0')}.flac", name = "Track_${i.toString().padStart(3, '0')}.flac")
        }
        val page2 = (101..200).map { i ->
            MediaRef(siteId = "local", path = "/Music/Track_${i.toString().padStart(3, '0')}.mp3", name = "Track_${i.toString().padStart(3, '0')}.mp3")
        }
        val page3 = (201..237).map { i ->
            MediaRef(siteId = "local", path = "/Music/Track_${i.toString().padStart(3, '0')}.m4a", name = "Track_${i.toString().padStart(3, '0')}.m4a")
        }

        // Start playing track #98 in page 1
        var state = AudioQueueReducer.startFromFolder(
            siteId = "local",
            folderPath = "/Music",
            items = page1,
            startPath = "/Music/Track_098.flac",
            page = 1
        )
        assertEquals(100, state.entries.size)
        assertEquals("/Music/Track_098.flac", state.currentEntry?.ref?.normalizedPath)
        val genStart = state.generation

        // Page 3 arrives BEFORE Page 2 (out-of-order network response)
        state = AudioQueueReducer.appendFolderPage(state, "local", "/Music", page = 3, items = page3)
        assertEquals(137, state.entries.size)
        assertEquals("/Music/Track_098.flac", state.currentEntry?.ref?.normalizedPath)
        assertEquals(genStart, state.generation)

        // Page 2 arrives later — appends cleanly, no duplicates, current song untouched
        state = AudioQueueReducer.appendFolderPage(state, "local", "/Music", page = 2, items = page2)
        assertEquals(237, state.entries.size)
        assertEquals("/Music/Track_098.flac", state.currentEntry?.ref?.normalizedPath)
        assertEquals(genStart, state.generation)

        // Duplicate page 2 arrival is a strict no-op
        state = AudioQueueReducer.appendFolderPage(state, "local", "/Music", page = 2, items = page2)
        assertEquals(237, state.entries.size)

        // Manual duplicate enqueue is preserved with distinct entryId
        val manualRef = page1[97]
        state = AudioQueueReducer.enqueueManual(state, manualRef)
        assertEquals(238, state.entries.size)
        assertNotEquals(state.currentEntryId, state.entries.last().entryId)

        // Next steps to Track 99 and bumps generation (rejecting stale callbacks from genStart)
        val afterNext = AudioQueueReducer.next(state, userInitiated = true)
        assertEquals("/Music/Track_099.flac", afterNext.currentEntry?.ref?.normalizedPath)
        assertFalse(AudioQueueReducer.acceptPlayerEvent(afterNext, genStart))
        assertTrue(AudioQueueReducer.acceptPlayerEvent(afterNext, afterNext.generation))

        // Previous when > 3s restarts current track instead of jumping backward
        val restarted = AudioQueueReducer.previous(afterNext, positionMs = 5_000L)
        assertTrue(restarted.restartRequested)
        assertEquals("/Music/Track_099.flac", restarted.currentEntry?.ref?.normalizedPath)
    }

    @Test
    fun lrcParserHandlesMultiTimestampOffsetAndBilingualLines() {
        val sample = """
            [ti:Starlight]
            [ar:OpenList]
            [offset:500]
            [00:10.00][00:30.50]Chorus line
            [00:10.00]副歌翻译
            [00:15.250]Second line
        """.trimIndent()

        val doc = LrcParser.parse(sample)
        assertEquals("Starlight", doc.title)
        assertEquals("OpenList", doc.artist)
        assertEquals(500L, doc.offsetMs)
        assertEquals(3, doc.lines.size)

        // 10_000 - 500 offset = 9_500ms, bilingual translation merged at identical timestamp
        assertEquals(9_500L, doc.lines[0].timeMs)
        assertEquals("Chorus line", doc.lines[0].text)
        assertEquals("副歌翻译", doc.lines[0].translation)

        assertEquals(14_750L, doc.lines[1].timeMs)
        assertEquals(30_000L, doc.lines[2].timeMs)

        assertEquals(-1, LrcParser.activeLineIndex(doc.lines, 1_000L))
        assertEquals(0, LrcParser.activeLineIndex(doc.lines, 10_000L))
        assertEquals(1, LrcParser.activeLineIndex(doc.lines, 15_000L))
        assertEquals(2, LrcParser.activeLineIndex(doc.lines, 40_000L))

        assertEquals(
            "Starlight.lrc",
            LrcParser.findSiblingLrcName("Starlight.flac", listOf("cover.jpg", "Starlight.lrc", "other.lrc"))
        )
    }

    @Test
    fun trackSelectorFollowsNipaPlayIntentRules() {
        val tracks = listOf(
            MediaTrackInfo(id = "1", language = "eng", title = "English", isDefault = true),
            MediaTrackInfo(id = "2", language = "zh-Hans", title = "简体中文", isDefault = false, isExternal = true),
            MediaTrackInfo(id = "3", language = "jpn", title = "Japanese", isDefault = false)
        )

        // FORCE_OFF returns null
        assertNull(TrackSelector.selectTrack(tracks, TrackSelectionPref(intent = TrackIntent.FORCE_OFF)))

        // FOLLOW_DEFAULT picks preferred Chinese external subtitle over default English
        val auto = TrackSelector.selectTrack(tracks, TrackSelectionPref(intent = TrackIntent.FOLLOW_DEFAULT))
        assertEquals("2", auto?.id)

        // MANUAL_SELECT honors explicit id
        val manual = TrackSelector.selectTrack(
            tracks,
            TrackSelectionPref(intent = TrackIntent.MANUAL_SELECT, manualTrackId = "3")
        )
        assertEquals("3", manual?.id)

        // Sibling subtitle discovery ranks Simplified Chinese before English
        val subs = TrackSelector.findSiblingSubtitles(
            "Interstellar.mkv",
            listOf("Interstellar.en.srt", "Interstellar.zh-Hans.ass", "Other.srt", "Interstellar.lrc")
        )
        assertEquals(listOf("Interstellar.zh-Hans.ass", "Interstellar.en.srt"), subs)
    }

    @Test
    fun justifiedPhotoLayoutPacksMixedPortraitAndLandscapeRowsWithStableAnchors() {
        // 4 portrait (0.67) + 2 landscape (1.77) + 1 portrait (0.75)
        val ratios = listOf(0.67, 0.67, 0.67, 0.67, 1.77, 1.77, 0.75)
        val result = JustifiedPhotoLayout.compute(
            aspectRatios = ratios,
            containerWidth = 900.0,
            targetRowHeight = 200.0,
            spacing = 3.0
        )
        assertEquals(ratios.size, result.itemToRow.size)
        assertTrue(result.rows.size >= 2)
        assertTrue(result.containerHeight > 0.0)
        // Row 0 of portraits should pack more tiles than a landscape-only row
        val portraitRowCount = result.rows.first().boxes.size
        assertTrue(portraitRowCount >= 4)
        // Every box index maps back to its exact row
        for (row in result.rows) {
            for (box in row.boxes) {
                assertEquals(row.rowIndex, result.itemToRow[box.index])
                assertTrue(box.width > 10.0 && box.height > 10.0)
            }
        }
    }
}
