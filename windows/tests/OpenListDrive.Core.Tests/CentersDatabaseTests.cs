using OpenListDrive.Core.Media;
using OpenListDrive.Core.Models;
using OpenListDrive.Core.Storage;
using Xunit;

namespace OpenListDrive.Core.Tests;

public sealed class CentersDatabaseTests : IDisposable
{
    private readonly string _dbPath = Path.Combine(Path.GetTempPath(), $"openlist-centers-test-{Guid.NewGuid():N}.db");

    [Theory]
    [InlineData("cfapi", SyncItemState.Synced, true)]
    [InlineData("cfapi", SyncItemState.LocalModified, false)]
    [InlineData("cfapi", SyncItemState.Uploading, false)]
    [InlineData("root", SyncItemState.Synced, false)]
    public async Task ReleaseOnlyChangesCleanMatchingPlaceholder(string parent, SyncItemState state, bool released)
    {
        using var db = new MetadataDatabase(_dbPath);
        var item = new IndexedFileRecord { SiteId = Guid.NewGuid(), Name = "test.pdf", RemotePath = "/test.pdf",
            ParentId = parent, SyncState = state, LocalCachePath = "D:/sync/test.pdf", IsPinnedOffline = true };
        await db.UpsertItemAsync(item);
        await db.MarkPlaceholderReleasedAsync(Guid.NewGuid(), item.RemotePath, item.LocalCachePath!);
        await db.MarkPlaceholderReleasedAsync(item.SiteId, item.RemotePath, "D:/other/test.pdf");
        Assert.True((await db.FetchItemAsync(item.SiteId, item.RemotePath))!.IsPinnedOffline);
        await db.MarkPlaceholderReleasedAsync(item.SiteId, item.RemotePath, "D:/SYNC/test.pdf");
        var result = (await db.FetchItemAsync(item.SiteId, item.RemotePath))!;
        Assert.Equal(released ? SyncItemState.CloudOnly : state, result.SyncState);
        Assert.Equal(!released, result.IsPinnedOffline);
        Assert.Equal(released ? null : item.LocalCachePath, result.LocalCachePath);
    }

    public void Dispose()
    {
        foreach (var suffix in new[] { "", "-wal", "-shm" })
        {
            try { if (File.Exists(_dbPath + suffix)) File.Delete(_dbPath + suffix); } catch { }
        }
    }

    [Fact]
    public async Task QueryIndexedFilesByExtensions_UsesDirPathAndFiltersInSqlBeforeLimit()
    {
        using var db = new MetadataDatabase(_dbPath);
        var siteId = Guid.NewGuid();

        // Populate 200 photos alphabetically BEFORE videos, music, and books to verify SQL extension filtering before LIMIT
        var photoItems = Enumerable.Range(1, 200).Select(i => new RemoteFileItem(
            Name: $"000_IMG_{i:D4}.jpg",
            Path: $"/Photos/000_IMG_{i:D4}.jpg",
            ParentPath: "/Photos",
            Size: 1024,
            IsDir: false,
            Modified: DateTimeOffset.UtcNow,
            Created: DateTimeOffset.UtcNow,
            Sign: "s",
            Thumb: "",
            FileType: 5,
            Provider: "Local",
            CanWrite: true)).ToList();
        await db.SaveDirectoryListingAsync(siteId, "/Photos", new DirectoryListing("/Photos", photoItems, photoItems.Count, "Local", true, ""));

        var movies = new List<RemoteFileItem>
        {
            new("Interstellar.2014.2160p.mkv", "/Movies/Interstellar.2014.2160p.mkv", "/Movies", 42_000_000_000, false, DateTimeOffset.UtcNow, null, "s1", "", 2, Provider: "Local", CanWrite: true),
            new("Interstellar.2014.nfo", "/Movies/Interstellar.2014.nfo", "/Movies", 2048, false, DateTimeOffset.UtcNow, null, "s2", "", 4, Provider: "Local", CanWrite: true),
        };
        await db.SaveDirectoryListingAsync(siteId, "/Movies", new DirectoryListing("/Movies", movies, movies.Count, "Local", true, ""));

        var music = new List<RemoteFileItem>
        {
            new("Jay Chou - Qi Li Xiang.flac", "/Music/Jay Chou - Qi Li Xiang.flac", "/Music", 38_000_000, false, DateTimeOffset.UtcNow, null, "s3", "", 3, Provider: "Local", CanWrite: true),
        };
        await db.SaveDirectoryListingAsync(siteId, "/Music", new DirectoryListing("/Music", music, music.Count, "Local", true, ""));

        var books = new List<RemoteFileItem>
        {
            new("ThreeBody.epub", "/Books/ThreeBody.epub", "/Books", 4_200_000, false, DateTimeOffset.UtcNow, null, "s4", "", 4, Provider: "Local", CanWrite: true),
        };
        await db.SaveDirectoryListingAsync(siteId, "/Books", new DirectoryListing("/Books", books, books.Count, "Local", true, ""));

        // Even with limit=10 (far smaller than the 200 photos!), each center MUST retrieve its matching files with zero SQL errors
        var foundVideos = db.QueryIndexedFilesByExtensions(siteId, "/", new[] { "mp4", "mkv" }, limit: 10);
        Assert.Single(foundVideos);
        Assert.Equal("/Movies/Interstellar.2014.2160p.mkv", foundVideos[0].Path);
        Assert.Equal("/Movies", foundVideos[0].ParentPath);

        var scopedVideos = db.QueryIndexedFilesByExtensions(siteId, "/Movies", new[] { "mkv" }, limit: 10);
        Assert.Single(scopedVideos);

        var foundMusic = db.QueryIndexedFilesByExtensions(siteId, "/", new[] { "mp3", "flac" }, limit: 10);
        Assert.Single(foundMusic);
        Assert.Equal("/Music/Jay Chou - Qi Li Xiang.flac", foundMusic[0].Path);

        var foundBooks = db.QueryIndexedFilesByExtensions(siteId, "/", new[] { "epub", "pdf" }, limit: 10);
        Assert.Single(foundBooks);
        Assert.Equal("/Books/ThreeBody.epub", foundBooks[0].Path);
    }

    [Fact]
    public void UnifiedCenterTables_ScopesEnrichmentTagsAndProgressRoundTrip()
    {
        using var db = new MetadataDatabase(_dbPath);
        var siteId = Guid.NewGuid();
        var now = DateTimeOffset.UtcNow.ToUnixTimeSeconds();

        var scope = new MetadataDatabase.LibraryScopeRow("sc1", siteId, "/Anime", "anime", "bangumi", true, "Anime", now);
        db.UpsertLibraryScope(scope);
        var scopes = db.ListLibraryScopes("anime");
        Assert.Single(scopes);
        Assert.Equal("/Anime", scopes[0].RootPath);
        Assert.True(scopes[0].WritebackNfo);

        db.UpsertMediaEnrichment(new MetadataDatabase.MediaEnrichmentRow(
            siteId, "/Anime/Frieren S01E01.mkv", "anime", "Frieren", "Sousou no Frieren",
            2023, "After the hero party defeated the demon king", 9.1, null, 400602, 1, 1, "https://bgm.tv/poster.jpg", "", "Fantasy", "[]", "bangumi", now));
        var enrichments = db.ReadMediaEnrichments(siteId);
        Assert.Single(enrichments);
        Assert.Equal(400602, enrichments["/Anime/Frieren S01E01.mkv"].BangumiId);

        db.UpsertAssetTag(new MetadataDatabase.AssetTagRow(
            siteId, "/Music/song.flac", "music", "Qi Li Xiang", "Jay Chou", "Common Jasmin Orange", 2, 299.0, "embedded", "{}", now));
        var tags = db.ReadAssetTags(siteId, "music");
        Assert.Single(tags);
        Assert.Equal("Jay Chou", tags["/Music/song.flac"].Artist);

        db.UpsertPlaybackProgress(new MetadataDatabase.PlaybackProgressRow(
            siteId, "/Books/ThreeBody.epub", "book", 0.42, 1.0, "epubcfi(/6/8!/4/2)", "[]", "", "", now));
        var prog = db.ReadPlaybackProgress(siteId, "/Books/ThreeBody.epub");
        Assert.NotNull(prog);
        Assert.Equal("epubcfi(/6/8!/4/2)", prog!.CfiOrPage);

        db.DeleteLibraryScope("sc1");
        Assert.Empty(db.ListLibraryScopes("anime"));
    }

    [Fact]
    public void TimelineSectionBuilder_NeverMixesDifferentDaysOrMonthsInSameRow()
    {
        var day1 = new DateTimeOffset(2026, 12, 20, 15, 0, 0, TimeSpan.FromHours(8));
        var day2 = new DateTimeOffset(2026, 12, 19, 10, 0, 0, TimeSpan.FromHours(8));
        var prevMonth = new DateTimeOffset(2026, 11, 5, 9, 0, 0, TimeSpan.FromHours(8));

        var dates = new DateTimeOffset?[] { day1, day1, day2, prevMonth };
        var aspects = new[] { 1.5, 0.75, 1.33, 1.0 };

        var byDay = TimelineSectionBuilder.BuildGroupedRows(dates, aspects, TimelineGranularity.Day, 1000, 180);
        Assert.Equal(3, byDay.Count);
        Assert.Equal(2, byDay[0].Count);
        Assert.Equal(0, byDay[0].StartIndex);
        Assert.Equal(1, byDay[1].Count);
        Assert.Equal(2, byDay[1].StartIndex);
        Assert.Equal(1, byDay[2].Count);
        Assert.Equal(3, byDay[2].StartIndex);
        Assert.All(byDay, g => Assert.Equal(g.Count, g.Rows.Sum(r => r.Widths.Length)));

        var byMonth = TimelineSectionBuilder.BuildGroupedRows(dates, aspects, TimelineGranularity.Month, 1000, 180);
        Assert.Equal(2, byMonth.Count);
        Assert.Equal(3, byMonth[0].Count);
        Assert.Equal(1, byMonth[1].Count);
    }

    [Fact]
    public async Task CenterFilesPagePastOldCapsWithoutCrossingScope()
    {
        using var db = new MetadataDatabase(_dbPath);
        var site = Guid.NewGuid();
        foreach (var root in new[] { "/A_1", "/Ax1", "/A_1/live" })
        {
            var files = Enumerable.Range(1, root == "/A_1" ? 5100 : 1)
                .Select(i => new RemoteFileItem($"track{i}.flac", $"{root}/track{i}.flac", root, 42, false, null, null)).ToList();
            await db.SaveDirectoryListingAsync(site, root, new DirectoryListing(root, files, files.Count, "Local", true, ""));
        }
        var rows = db.ReadCenterFiles(site, ["/A_1/live", "/A_1"], ["flac"], false);
        Assert.Equal(5101, rows.Count);
        Assert.Equal(5101, rows.Select(f => f.Path).Distinct().Count());
        Assert.DoesNotContain(rows, r => r.ParentPath == "/Ax1");
        Assert.True(rows.FindIndex(f => f.Name == "track2.flac") < rows.FindIndex(f => f.Name == "track10.flac"));
        Assert.Empty(db.ReadCenterFiles(site, [], ["flac"], false));
        Assert.Equal(5102, db.ReadCenterFiles(site, [], ["flac"], true).Count);
    }

    [Fact]
    public void PhotoReaderAcceptsTiffAndIncompleteInput()
    {
        // Little-endian IFD, width=640, height=480, no image data.
        var data = Convert.FromHexString("49492A000800000002000001040001000000800200000101040001000000E001000000000000");
        var info = PhotoExifReader.ParseFromHeaderBytes(data);
        Assert.Equal(640, info.PixelWidth);
        Assert.Equal(480, info.PixelHeight);
        Assert.Null(info.GpsLatitude);
        Assert.Null(PhotoExifReader.ParseFromHeaderBytes(data.AsSpan(0, 6)).TakenAt);
    }

    [Fact]
    public void AutomaticMatchUsesAliasesYearAndConfidence()
    {
        var hits = System.Text.Json.Nodes.JsonNode.Parse("""
            [{"title":"Solaris","release_date":"2002-11-27"},
             {"title":"Солярис","original_title":"Solaris","release_date":"1972-01-01"},
             {"name_cn":"星际穿越","name":"Interstellar"}]
            """)!.AsArray();
        Assert.Same(hits[1], MediaCandidateSelector.Best(hits, "SOLARIS", 1972));
        Assert.Same(hits[2], MediaCandidateSelector.Best(hits, "星际穿越", null));
        Assert.Null(MediaCandidateSelector.Best(hits, "Family trip", null));

        var cnHits = System.Text.Json.Nodes.JsonNode.Parse("""
            [{"name":"好想做一次","original_name":"Never Have I Ever","first_air_date":"2020-04-27"},
             {"name":"黄石","original_name":"Yellowstone","first_air_date":"2018-06-20"}]
            """)!.AsArray();
        Assert.Same(cnHits[0], MediaCandidateSelector.Best(cnHits, "好想做一次", null));
        Assert.Same(cnHits[1], MediaCandidateSelector.Best(cnHits, "黄石", null));
    }

    [Theory]
    [InlineData(30)]
    [InlineData(60)]
    [InlineData(120)]
    public void BetterLyricsScrollSettlesAndAllowsManualInterruption(int fps)
    {
        var motion = new LyricScrollMotion();
        motion.Move(0, 500);
        for (int i = 0; i < fps * 2; i++) motion.Update(1.0 / fps);
        Assert.False(motion.IsTransitioning);
        Assert.Equal(500d, motion.Value);
        motion.Move(500, 100);
        motion.Update(1d / fps);
        motion.Move(motion.Value, 200);
        motion.Stop();
        double stopped = motion.Value;
        motion.Update(1d);
        Assert.Equal(stopped, motion.Value);
    }
}
