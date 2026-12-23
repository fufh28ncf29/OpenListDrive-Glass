using OpenListDrive.Core.Matrix;
using OpenListDrive.Core.Media;
using OpenListDrive.Core.Models;
using OpenListDrive.Core.Paths;
using OpenListDrive.Core.Rules;
using OpenListDrive.Core.Security;
using OpenListDrive.Core.Storage;
using OpenListDrive.Service;
using OpenListDrive.Shell;
using Xunit;

namespace OpenListDrive.Core.Tests;

public sealed class CoreAndWindowsFeatureTests
{
    [Fact]
    public void OpenListPath_NormalizesAndJoinsConsistentlyWithMacOS()
    {
        Assert.Equal("/", OpenListPath.Normalize(""));
        Assert.Equal("/docs/report.pdf", OpenListPath.Normalize("\\docs\\\\report.pdf/"));
        Assert.Equal("/docs", OpenListPath.Parent("/docs/report.pdf"));
        Assert.Equal("/", OpenListPath.Parent("/docs"));
        Assert.Equal("report.pdf", OpenListPath.Basename("/docs/report.pdf"));
        Assert.Equal("/a/b/c.txt", OpenListPath.Join("/a", "b/c.txt"));
        Assert.Equal("pdf", OpenListPath.Extension("report.PDF"));
    }

    [Fact]
    public void WindowsNtfsPathGuard_SanitizesReservedNamesAndEnforcesMutualExclusion()
    {
        Assert.False(WindowsNtfsPathGuard.ValidateNtfsSegment("CON.txt").Valid);
        Assert.False(WindowsNtfsPathGuard.ValidateNtfsSegment("video:4k.mp4").Valid);
        Assert.False(WindowsNtfsPathGuard.ValidateNtfsSegment("trailing.").Valid);
        Assert.True(WindowsNtfsPathGuard.ValidateNtfsSegment("中文报告_2026.docx").Valid);

        Assert.StartsWith("_CON", WindowsNtfsPathGuard.SanitizeForNtfs("CON.txt"));
        Assert.DoesNotContain(":", WindowsNtfsPathGuard.SanitizeForNtfs("a:b*c?.txt"));

        // Case-insensitive collision detection
        var collisions = WindowsNtfsPathGuard.FindCaseCollisions(["Readme.md", "README.md", "other.txt"]);
        Assert.Single(collisions);
        Assert.Equal("Readme.md", collisions[0].FirstPath);
        Assert.Equal("README.md", collisions[0].SecondPath);

        // Mutual exclusion between FolderSync, CFAPI Sync Root, and WinFsp drive letter!
        var overlap = WindowsNtfsPathGuard.ValidateLocalSyncDirectory(
            @"C:\Users\Demo\OpenList Drive\Sub",
            cloudSyncRootPaths: [@"C:\Users\Demo\OpenList Drive"]);
        Assert.False(overlap.Valid);

        var vfsOverlap = WindowsNtfsPathGuard.ValidateLocalSyncDirectory(
            @"O:\Movies",
            mountedVirtualDriveLetters: ['O']);
        Assert.False(vfsOverlap.Valid);
    }

    [Fact]
    public void MediaSidecarMatcher_HidesNfoPosterAndThumbButPreservesStandalonePhotos()
    {
        var items = new List<RemoteFileItem>
        {
            new("Movie.2026.mkv", "/Movie.2026.mkv", "/", 1024, false, null, null),
            new("Movie.2026.nfo", "/Movie.2026.nfo", "/", 120, false, null, null),
            new("Movie.2026-poster.jpg", "/Movie.2026-poster.jpg", "/", 200, false, null, null),
            new("Movie.2026-thumb.jpg", "/Movie.2026-thumb.jpg", "/", 180, false, null, null),
            new("Holiday.jpg", "/Holiday.jpg", "/", 300, false, null, null), // Standalone photo MUST remain visible!
            new("Clip.mp4", "/Clip.mp4", "/", 500, false, null, null),
            new("Clip-thumb.png", "/Clip-thumb.png", "/", 80, false, null, null) // Video + -thumb without nfo MUST pair & hide!
        };

        var analysis = MediaSidecarMatcher.Analyze(items, enabled: true, hideMatchedSidecars: true);
        var visibleNames = analysis.VisibleItems.Select(i => i.Name).ToHashSet();

        Assert.Contains("Movie.2026.mkv", visibleNames);
        Assert.Contains("Holiday.jpg", visibleNames);
        Assert.Contains("Clip.mp4", visibleNames);

        Assert.DoesNotContain("Movie.2026.nfo", visibleNames);
        Assert.DoesNotContain("Movie.2026-poster.jpg", visibleNames);
        Assert.DoesNotContain("Movie.2026-thumb.jpg", visibleNames);
        Assert.DoesNotContain("Clip-thumb.png", visibleNames);

        Assert.Equal("Movie.2026-poster.jpg", analysis.PairingsByVideoPath["/Movie.2026.mkv"].PosterItem.Name);
        Assert.Equal("Clip-thumb.png", analysis.PairingsByVideoPath["/Clip.mp4"].PosterItem.Name);
    }

    [Fact]
    public void DriverCapabilityMatrix_LoadsEmbeddedSharedJson()
    {
        var local = DriverCapabilityMatrix.GetCapabilities("Local");
        Assert.True(local.SupportsRename);
        Assert.True(local.SupportsRangeDownload);

        var tianyi = DriverCapabilityMatrix.GetCapabilities("189CloudPC");
        Assert.True(tianyi.SupportsRename);
        Assert.True(tianyi.SupportsWrite);

        var unknown = DriverCapabilityMatrix.GetCapabilities("FutureCloudDriverX");
        Assert.False(unknown.HasStableServerID);
    }

    [Fact]
    public void IgnoreRuleMatcher_MatchesMacAndWindowsJunkFiles()
    {
        Assert.True(IgnoreRuleMatcher.ShouldIgnore("folder/Thumbs.db", IgnoreRuleMatcher.DefaultPatterns));
        Assert.True(IgnoreRuleMatcher.ShouldIgnore("desktop.ini", IgnoreRuleMatcher.DefaultPatterns));
        Assert.True(IgnoreRuleMatcher.ShouldIgnore("~$Budget.xlsx", IgnoreRuleMatcher.DefaultPatterns));
        Assert.True(IgnoreRuleMatcher.ShouldIgnore(".DS_Store", IgnoreRuleMatcher.DefaultPatterns));
        Assert.False(IgnoreRuleMatcher.ShouldIgnore("Documents/FinalReport.docx", IgnoreRuleMatcher.DefaultPatterns));
    }

    [Fact]
    public async Task MetadataDatabase_WalLocalIndexAndWindowsTablesWorkEndToEnd()
    {
        var tmpDir = Path.Combine(Path.GetTempPath(), $"old-core-test-{Guid.NewGuid():N}");
        Directory.CreateDirectory(tmpDir);
        try
        {
            using var db = new MetadataDatabase(Path.Combine(tmpDir, "meta.sqlite"));
            var siteId = Guid.NewGuid();
            var listing = new DirectoryListing("/Movies", [
                new RemoteFileItem("Interstellar.mkv", "/Movies/Interstellar.mkv", "/Movies", 4096, false, DateTimeOffset.UtcNow, null, Provider: "Local")
            ], 1, "Local", true);

            await db.SaveDirectoryListingAsync(siteId, "/Movies", listing);
            var cached = await db.FetchCachedDirectoryListingAsync(siteId, "/Movies");
            Assert.NotNull(cached);
            Assert.Single(cached!.Value.Listing.Items);

            var hits = await db.SearchLocalIndexAsync(siteId, "/", "interstellar");
            Assert.Single(hits);

            var rootCfg = new CloudSyncRootConfig { SiteId = siteId, DisplayName = "Test Root", LocalRootPath = @"C:\Demo\Root" };
            await db.SaveCloudSyncRootAsync(rootCfg);
            Assert.Single(await db.FetchCloudSyncRootsAsync());

            var mountCfg = new VirtualDriveMountConfig { SiteId = siteId, DriveLetter = 'O', VolumeLabel = "OpenList" };
            await db.SaveVirtualDriveMountAsync(mountCfg);
            Assert.Single(await db.FetchVirtualDriveMountsAsync());
        }
        finally
        {
            try { Directory.Delete(tmpDir, recursive: true); } catch { }
        }
    }

    [Fact]
    public void WindowsCredentialVault_EncryptsRoundTripAndNeverStoresPlaintext()
    {
        var tmpDir = Path.Combine(Path.GetTempPath(), $"old-vault-test-{Guid.NewGuid():N}");
        Directory.CreateDirectory(tmpDir);
        try
        {
            var vault = new WindowsCredentialVault(tmpDir);
            var siteId = Guid.NewGuid();
            const string secret = "SuperSecretPwd_2026!@#";
            vault.Save(siteId, new SiteCredentials(secret, "jwt_token_value_12345", DateTimeOffset.UtcNow));

            // Ensure no file on disk contains plaintext password or token
            foreach (var file in Directory.EnumerateFiles(tmpDir, "*", SearchOption.AllDirectories))
            {
                var content = File.ReadAllText(file);
                Assert.DoesNotContain(secret, content);
                Assert.DoesNotContain("jwt_token_value_12345", content);
            }

            var loaded = vault.Load(siteId);
            Assert.NotNull(loaded);
            Assert.Equal(secret, loaded!.Password);
            Assert.Equal("jwt_token_value_12345", loaded.Token);

            vault.Delete(siteId);
            Assert.Null(vault.Load(siteId));
        }
        finally
        {
            try { Directory.Delete(tmpDir, recursive: true); } catch { }
        }
    }

    [Fact]
    public async Task ShareService_ExplicitlyWarnsOnLocalhostAndGeneratesValidQrPng()
    {
        var tmpDir = Path.Combine(Path.GetTempPath(), $"old-share-test-{Guid.NewGuid():N}");
        Directory.CreateDirectory(tmpDir);
        try
        {
            using var db = new MetadataDatabase(Path.Combine(tmpDir, "share.sqlite"));
            using var svc = new ShareService(db, _ => null);
            var site = SiteProfile.DefaultLocal(5244);
            var settings = new AppSettings { EnableLanSharing = false, LocalOpenListAllowLan = false, PublicShareBaseUrl = "" };
            var item = new RemoteFileItem("Contract.pdf", "/Docs/Contract.pdf", "/Docs", 1024, false, DateTimeOffset.UtcNow, null);

            var res = await svc.CreateShareAsync(new ShareCreationRequest(site, item), settings);
            Assert.Equal(ShareLinkScope.LocalhostOnly, res.Record.Scope);
            Assert.NotNull(res.ReachabilityWarning);
            Assert.Contains("127.0.0.1", res.ReachabilityWarning);
            // Valid PNG header (89 50 4E 47)
            Assert.True(res.QrCodePngBytes.Length > 100);
            Assert.Equal(0x89, res.QrCodePngBytes[0]);
            Assert.Equal(0x50, res.QrCodePngBytes[1]);
        }
        finally
        {
            try { Directory.Delete(tmpDir, recursive: true); } catch { }
        }
    }

    [Fact]
    public async Task ShellIpcBridge_TransfersVerbOverNamedPipeInMilliseconds()
    {
        using var bridge = new ShellIpcBridge($"OpenListDrive.TestPipe.{Guid.NewGuid():N}");
        var tcs = new TaskCompletionSource<ShellCommandMessage>();
        bridge.CommandReceived += msg => tcs.TrySetResult(msg);
        bridge.StartServer();

        var sent = await bridge.TrySendToRunningInstanceAsync(new ShellCommandMessage(ShellVerbAction.UploadToOpenList, @"C:\Demo\report.pdf", DateTimeOffset.UtcNow));
        Assert.True(sent);
        var received = await tcs.Task.WaitAsync(TimeSpan.FromSeconds(3));
        Assert.Equal(ShellVerbAction.UploadToOpenList, received.Action);
        Assert.Equal(@"C:\Demo\report.pdf", received.TargetPath);
    }
}
