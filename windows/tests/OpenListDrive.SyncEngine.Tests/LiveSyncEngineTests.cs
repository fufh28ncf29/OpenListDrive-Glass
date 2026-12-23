using System.Net;
using System.Net.Sockets;
using System.Text;
using System.Text.Json;
using OpenListDrive.Core.Models;
using OpenListDrive.Core.Storage;
using OpenListDrive.SDK;
using OpenListDrive.Service;
using OpenListDrive.SyncEngine;
using Xunit;

namespace OpenListDrive.SyncEngine.Tests;

public sealed class LiveSyncEngineTests : IAsyncLifetime
{
    private readonly string _tempRoot = Path.Combine(Path.GetTempPath(), $"old-sync-live-{Guid.NewGuid():N}");
    private AppDataContainer _container = null!;
    private MetadataDatabase _db = null!;
    private OpenListProcessManager _proc = null!;
    private OpenListClient _client = null!;
    private OpenListDrive.SyncEngine.SyncEngine _sync = null!;
    private TransferEngine _transfer = null!;
    private readonly Guid _siteId = Guid.NewGuid();
    private string _backingDir = null!;

    public async Task InitializeAsync()
    {
        Directory.CreateDirectory(_tempRoot);
        _backingDir = Path.Combine(_tempRoot, "openlist-local-backing");
        Directory.CreateDirectory(_backingDir);
        _container = new AppDataContainer(Path.Combine(_tempRoot, "appdata"));
        _db = new MetadataDatabase(_container.DatabasePath);

        var exePath = LocateOpenListExe();
        Assert.True(File.Exists(exePath), $"Real openlist.exe not found at {exePath}");
        File.Copy(exePath, Path.Combine(_container.KernelDirectory, "openlist.exe"), overwrite: true);

        var port = FindFreePort();
        _proc = new OpenListProcessManager(_container);
        await _proc.StartAsync(port, allowLan: false, initialAdminPassword: "SyncLivePass_2026!", autoRestartOnCrash: false);

        _client = new OpenListClient(new Uri($"http://127.0.0.1:{port}"));
        await _client.LoginAsync("admin", "SyncLivePass_2026!");

        var payload = JsonSerializer.Serialize(new Dictionary<string, object?>
        {
            ["mount_path"] = "/SyncDrive",
            ["driver"] = "Local",
            ["cache_expiration"] = 0,
            ["addition"] = JsonSerializer.Serialize(new Dictionary<string, string> { ["root_folder_path"] = _backingDir })
        });
        await _client.SaveAdminRecordAsync("storage", payload, isCreating: true);

        _sync = new OpenListDrive.SyncEngine.SyncEngine(_db, _container);
        _sync.RegisterClient(_siteId, _client);

        _transfer = new TransferEngine(_db, _container);
        _transfer.RegisterClient(_siteId, _client);
    }

    public async Task DisposeAsync()
    {
        _sync?.StopAllWatchers();
        if (_proc is not null) await _proc.StopAsync();
        _client?.Dispose();
        _db?.Dispose();
        try { Directory.Delete(_tempRoot, recursive: true); } catch { }
    }

    [Fact]
    public async Task BidirectionalSync_AutoCreatesRemoteRootUploadsDownloadsAndPreservesConflictCopies()
    {
        var localFolder = Path.Combine(_tempRoot, "MySyncFolder");
        Directory.CreateDirectory(localFolder);
        await File.WriteAllTextAsync(Path.Combine(localFolder, "中文笔记.txt"), "v1 local", Encoding.UTF8);

        var task = new FolderSyncTask
        {
            SiteId = _siteId,
            Name = "Live Bidir",
            LocalFolderPath = localFolder,
            RemoteFolderPath = "/SyncDrive/AutoCreatedRemote",
            Direction = SyncDirection.Bidirectional
        };
        await _sync.AddFolderSyncTaskAsync(task);

        // Pass 1: Auto-create remote root and upload local file
        var r1 = await _sync.RunFolderSyncAsync(task, forceRemoteRefresh: true);
        Assert.Equal(1, r1.UploadedCount);

        var remoteList = await _client.ListAllEntriesAsync("/SyncDrive/AutoCreatedRemote", refresh: true);
        Assert.Contains(remoteList.Items, i => i.Name == "中文笔记.txt");

        // Pass 2: Add a remote-only file -> must download to local
        var seedFile = Path.Combine(_tempRoot, "remote-seed.txt");
        await File.WriteAllTextAsync(seedFile, "from cloud", Encoding.UTF8);
        await _client.UploadFileStreamAsync(seedFile, "/SyncDrive/AutoCreatedRemote/cloud-note.txt");

        var r2 = await _sync.RunFolderSyncAsync(task, forceRemoteRefresh: true);
        Assert.Equal(1, r2.DownloadedCount);
        Assert.Equal("from cloud", await File.ReadAllTextAsync(Path.Combine(localFolder, "cloud-note.txt")));

        // Pass 3: Divergent edit on both sides -> MUST preserve conflict copy, NEVER silently overwrite!
        await Task.Delay(1100);
        await File.WriteAllTextAsync(Path.Combine(localFolder, "中文笔记.txt"), "local divergent edit v2", Encoding.UTF8);
        var remoteDivergent = Path.Combine(_tempRoot, "remote-v2.txt");
        await File.WriteAllTextAsync(remoteDivergent, "remote divergent edit v2 — longer content", Encoding.UTF8);
        await _client.UploadFileStreamAsync(remoteDivergent, "/SyncDrive/AutoCreatedRemote/中文笔记.txt");

        var r3 = await _sync.RunFolderSyncAsync(task, forceRemoteRefresh: true);
        Assert.True(r3.ConflictCount >= 1);
        Assert.Contains(Directory.GetFiles(localFolder), f => f.Contains("冲突副本"));
    }

    [Fact]
    public async Task Recovery_ArchivesRemoteDeletesAndBlocksMissingRoot()
    {
        var local = Path.Combine(_tempRoot, "Recovery");
        Directory.CreateDirectory(local);
        await File.WriteAllTextAsync(Path.Combine(local, "keep.txt"), "keep");
        await File.WriteAllTextAsync(Path.Combine(local, "restore.txt"), "original");
        var task = new FolderSyncTask
        {
            SiteId = _siteId, Name = "Recovery", LocalFolderPath = local,
            RemoteFolderPath = "/SyncDrive/Recovery", Direction = SyncDirection.Bidirectional, Enabled = false
        };
        await _sync.AddFolderSyncTaskAsync(task);
        Assert.Equal(2, (await _sync.RunFolderSyncAsync(task, forceRemoteRefresh: true)).UploadedCount);
        var remote = Path.Combine(_backingDir,"Recovery");
        File.Delete(Path.Combine(remote,"restore.txt"));
        var r = await _sync.RunFolderSyncAsync(task, forceRemoteRefresh: true);
        Assert.Equal(1, r.DeletedLocalCount);
        var saved = Directory.GetFiles(Path.Combine(_container.RootDirectory,"Recovered"), "restore.txt",SearchOption.AllDirectories);
        Assert.Equal("original", await File.ReadAllTextAsync(Assert.Single(saved)));
        Directory.Move(local, local+"-offline");
        Assert.False((await _sync.RunFolderSyncAsync(task, forceRemoteRefresh: true)).IsFullyClean);
        Assert.True(File.Exists(Path.Combine(remote,"keep.txt")));
    }

    [Fact]
    public async Task MassDeleteGuard_BlocksUnexpectedMassDeletion()
    {
        var localFolder = Path.Combine(_tempRoot, "MassDeleteFolder");
        Directory.CreateDirectory(localFolder);
        for (var i = 0; i < 6; i++)
            await File.WriteAllTextAsync(Path.Combine(localFolder, $"doc-{i}.txt"), $"content-{i}");

        _sync.UpdateSettings(new AppSettings { MassDeleteThresholdCount = 3, MassDeleteThresholdRatio = 0.35 });
        var task = new FolderSyncTask
        {
            SiteId = _siteId,
            Name = "Mass Guard Test",
            LocalFolderPath = localFolder,
            RemoteFolderPath = "/SyncDrive/MassGuard",
            Direction = SyncDirection.Bidirectional
        };
        await _sync.AddFolderSyncTaskAsync(task);
        await _sync.RunFolderSyncAsync(task, forceRemoteRefresh: true);

        // Delete 5 out of 6 local files suddenly -> MassDeleteGuard MUST fire and preserve remote copies!
        for (var i = 0; i < 5; i++)
            File.Delete(Path.Combine(localFolder, $"doc-{i}.txt"));

        var report = await _sync.RunFolderSyncAsync(task, forceRemoteRefresh: true);
        Assert.True(report.BlockedByMassDeleteGuard);
        var stillOnRemote = await _client.ListAllEntriesAsync("/SyncDrive/MassGuard", refresh: true);
        Assert.Equal(6, stillOnRemote.Items.Count);
    }

    [Fact]
    public async Task CacheEviction_NeverDeletesUnuploadedLocalChanges()
    {
        var rec = new IndexedFileRecord
        {
            SiteId = _siteId,
            RemotePath = "/SyncDrive/dirty.txt",
            Name = "dirty.txt",
            SyncState = SyncItemState.LocalModified
        };
        var cachedFile = Path.Combine(_container.SiteCacheDirectory(_siteId), "dirty.txt");
        await File.WriteAllTextAsync(cachedFile, "unsaved user work");
        rec.LocalCachePath = cachedFile;
        await _db.UpsertItemAsync(rec);

        var evictRes = await _sync.CacheManager.ClearSafeCacheAsync(_siteId);
        Assert.True(evictRes.ProtectedCount >= 1);
        Assert.True(File.Exists(cachedFile));
    }

    [Fact]
    public async Task TransferEngine_VerifiedCrossDriveMove_CopiesAndVerifiesBeforeDeletingSource()
    {
        await _client.MkdirAsync("/SyncDrive/MoveSrc");
        await _client.MkdirAsync("/SyncDrive/MoveDst");
        var srcLocal = Path.Combine(_tempRoot, "move-me.txt");
        await File.WriteAllTextAsync(srcLocal, "verified move payload 2026");
        await _client.UploadFileStreamAsync(srcLocal, "/SyncDrive/MoveSrc/move-me.txt");

        var tcs = new TaskCompletionSource<TransferTaskRecord>();
        _transfer.TransferCompleted += t =>
        {
            if (t.Kind == TransferKind.CrossDriveMove) tcs.TrySetResult(t);
        };

        await _transfer.EnqueueCrossDriveAsync(_siteId, "/SyncDrive/MoveSrc/move-me.txt", _siteId, "/SyncDrive/MoveDst/move-me.txt", deleteSourceAfterVerifiedCopy: true, totalBytes: 26);
        var done = await tcs.Task.WaitAsync(TimeSpan.FromSeconds(20));
        Assert.Equal(TransferState.Completed, done.State);

        var dstItems = await _client.ListAllEntriesAsync("/SyncDrive/MoveDst", refresh: true);
        var srcItems = await _client.ListAllEntriesAsync("/SyncDrive/MoveSrc", refresh: true);
        Assert.Contains(dstItems.Items, i => i.Name == "move-me.txt");
        Assert.DoesNotContain(srcItems.Items, i => i.Name == "move-me.txt");
    }

    [Fact]
    public async Task TransferEngine_UnifiedOriginUploadsExternalHydrationAndRecursiveFolderCopy_ReflectInOpenList()
    {
        // 1. Simulated WinFsp staged upload with Origin=WinFspVirtualDisk + deleteLocalSourceOnComplete + completion callback
        var stagedFile = Path.Combine(_tempRoot, "winfsp-staged-copy.txt");
        await File.WriteAllTextAsync(stagedFile, "winfsp pasted cloud content 2026");

        var callbackFired = new TaskCompletionSource<RemoteFileItem?>(TaskCreationOptions.RunContinuationsAsynchronously);
        var uploadedTask = await _transfer.EnqueueUploadAsync(
            stagedFile,
            _siteId,
            "/SyncDrive/UnifiedSrc/Sub/copied.txt",
            origin: TransferOrigin.WinFspVirtualDisk,
            originDetail: "虚拟磁盘 O: 复制粘贴",
            deleteLocalSourceOnComplete: true,
            onCompleted: item => { callbackFired.TrySetResult(item); return Task.CompletedTask; });

        Assert.Equal(TransferOrigin.WinFspVirtualDisk, uploadedTask.Origin);
        var confirmed = await callbackFired.Task.WaitAsync(TimeSpan.FromSeconds(20));
        Assert.NotNull(confirmed);
        Assert.Equal("/SyncDrive/UnifiedSrc/Sub/copied.txt", confirmed!.Path);
        Assert.False(File.Exists(stagedFile)); // Staged file safely cleaned up ONLY after confirmed OpenList upload!

        // 2. External tracked task (e.g. CFAPI on-demand hydration)
        var tracked = _transfer.BeginExternalTrackedTask(
            TransferKind.Download,
            TransferOrigin.CloudFilesApi,
            "CFAPI · 按需下载",
            "copied.txt",
            _siteId,
            "/SyncDrive/UnifiedSrc/Sub/copied.txt",
            null,
            Path.Combine(_tempRoot, "hydrated.txt"),
            32);
        _transfer.UpdateExternalTrackedTask(tracked.Id, 16, 32, 1024);
        await _transfer.CompleteExternalTrackedTaskAsync(tracked.Id, succeeded: true);
        Assert.Equal(TransferState.Completed, tracked.State);

        // 3. Recursive cloud-to-cloud folder copy
        var copyDone = new TaskCompletionSource<TransferTaskRecord>(TaskCreationOptions.RunContinuationsAsynchronously);
        _transfer.TransferCompleted += t =>
        {
            if (t.Kind == TransferKind.CrossDriveCopy && t.DestinationPath.EndsWith("/copied.txt", StringComparison.Ordinal))
                copyDone.TrySetResult(t);
        };
        var count = await _transfer.EnqueueCrossDriveFolderAsync(
            _siteId,
            "/SyncDrive/UnifiedSrc",
            _siteId,
            "/SyncDrive/UnifiedDst",
            deleteSourceAfterVerifiedCopy: false,
            origin: TransferOrigin.FileBrowser,
            originDetail: "跨盘复制");
        Assert.Equal(1, count);
        var doneCopy = await copyDone.Task.WaitAsync(TimeSpan.FromSeconds(20));
        Assert.Equal(TransferState.Completed, doneCopy.State);

        var copiedSub = await _client.ListAllEntriesAsync("/SyncDrive/UnifiedDst/UnifiedSrc/Sub", refresh: true);
        Assert.Contains(copiedSub.Items, i => i.Name == "copied.txt");

        // 4. Recursive folder download to local disk (verifying nested subfolders & files download cleanly)
        var dlTargetRoot = Path.Combine(_tempRoot, "folder-dl-out");
        Directory.CreateDirectory(dlTargetRoot);
        var dlDone = new TaskCompletionSource<TransferTaskRecord>(TaskCreationOptions.RunContinuationsAsynchronously);
        _transfer.TransferCompleted += t =>
        {
            if (t.Kind == TransferKind.Download && t.SourcePath == "/SyncDrive/UnifiedSrc/Sub/copied.txt")
                dlDone.TrySetResult(t);
        };
        var queuedFiles = await _transfer.EnqueueFolderDownloadAsync(_siteId, "/SyncDrive/UnifiedSrc", dlTargetRoot);
        Assert.Equal(1, queuedFiles);
        var finishedDl = await dlDone.Task.WaitAsync(TimeSpan.FromSeconds(20));
        Assert.Equal(TransferState.Completed, finishedDl.State);
        var expectedLocalFile = Path.Combine(dlTargetRoot, "UnifiedSrc", "Sub", "copied.txt");
        Assert.True(File.Exists(expectedLocalFile));
        Assert.Equal("winfsp pasted cloud content 2026", await File.ReadAllTextAsync(expectedLocalFile));
    }

    private static string LocateOpenListExe()
    {
        var env = Environment.GetEnvironmentVariable("OPENLIST_WIN_EXE");
        if (!string.IsNullOrWhiteSpace(env) && File.Exists(env)) return env;
        var dir = new DirectoryInfo(AppContext.BaseDirectory);
        while (dir is not null)
        {
            var candidate = Path.Combine(dir.FullName, "Vendor", "openlist-win", "openlist.exe");
            if (File.Exists(candidate)) return candidate;
            dir = dir.Parent;
        }
        return Path.Combine(AppContext.BaseDirectory, "openlist.exe");
    }

    private static int FindFreePort()
    {
        using var l = new TcpListener(IPAddress.Loopback, 0);
        l.Start();
        var port = ((IPEndPoint)l.LocalEndpoint).Port;
        l.Stop();
        return port;
    }
}
