package io.openlistdrive.shared

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertTrue

class CentersEngineTests {
    @Test
    fun parsesMovieTvAndAnimeFilenamesCleanly() {
        val movie = MediaTitleParser.parse("Interstellar.2014.2160p.UHD.Remux.HDR10.mkv")
        assertEquals("Interstellar", movie.cleanTitle)
        assertEquals(2014, movie.year)
        assertFalse(movie.isEpisodic)
        assertTrue(movie.resolutionTag?.contains("2160P") == true)

        val tv = MediaTitleParser.parse("三体.S01E05.1080p.WEB-DL.mkv")
        assertEquals("三体", tv.cleanTitle)
        assertTrue(tv.isEpisodic)
        assertEquals(1, tv.season)
        assertEquals(5, tv.episode)

        val anime = MediaTitleParser.parse("[Sakurato] 葬送的芙莉莲 [08][1080p][CHS].mkv")
        assertTrue(anime.isEpisodic)
        assertEquals(8, anime.episode)
        assertTrue(anime.cleanTitle.contains("葬送的芙莉莲"))

        val tagged = MediaTitleParser.parse("Movie.Name.2023.[tmdbid=157336].mkv")
        assertEquals(157336, tagged.explicitTmdbId)

        val cjkGlued = MediaTitleParser.parse("好想做一次S01E02.mp4", "好想做一次S01")
        assertEquals("好想做一次", cjkGlued.cleanTitle)
        assertTrue(cjkGlued.isEpisodic)
        assertEquals(1, cjkGlued.season)
        assertEquals(2, cjkGlued.episode)
    }

    @Test
    fun nfoCodecRoundTripsMovieAndBangumiMetadata() {
        val meta = NfoMetadata(
            title = "葬送的芙莉莲",
            originalTitle = "葬送のフリーレン",
            plot = "勇者一行打倒魔王之后的旅程。",
            year = 2023,
            rating = 9.2,
            tmdbId = 209867,
            bangumiId = 400602,
            genres = listOf("奇幻", "冒险"),
            actors = listOf("种崎敦美", "市之濑加那")
        )
        val xml = NfoCodec.generateXml("tvshow", meta)
        val parsed = NfoCodec.parse(xml)
        assertEquals("葬送的芙莉莲", parsed.title)
        assertEquals(2023, parsed.year)
        assertEquals(209867, parsed.tmdbId)
        assertEquals(400602, parsed.bangumiId)
        assertEquals(listOf("奇幻", "冒险"), parsed.genres)
        assertEquals(listOf("种崎敦美", "市之濑加那"), parsed.actors)
    }

    @Test
    fun classifiesBooksAndGuessesMusicTags() {
        assertEquals(BookFormatKind.EBOOK, BookCatalogRules.classify("三体.epub"))
        assertEquals(BookFormatKind.EBOOK, BookCatalogRules.classify("百年孤独.azw3"))
        assertEquals(BookFormatKind.PDF, BookCatalogRules.classify("设计模式.pdf"))
        assertEquals(BookFormatKind.COMIC, BookCatalogRules.classify("海贼王_01.cbz"))
        assertEquals(BookFormatKind.TEXT, BookCatalogRules.classify("笔记.txt"))
        assertFalse(BookCatalogRules.isBookFile("movie.mkv"))

        val g = LrclibProtocol.guessArtistAndTitle("03. 周杰伦 - 晴天.flac")
        assertEquals("周杰伦", g.artist)
        assertEquals("晴天", g.title)
    }
}
