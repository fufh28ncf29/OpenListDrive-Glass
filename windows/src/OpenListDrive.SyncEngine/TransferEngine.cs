using System.Collections.Concurrent;
using OpenListDrive.Core.Logging;
using OpenListDrive.Core.Models;
using OpenListDrive.Core.Paths;
using OpenListDrive.Core.Rules;
using OpenListDrive.Core.Storage;
using OpenListDrive.SDK;

namespace OpenListDrive.SyncEngine;

/// <summary>
/// Full persistent parallel Transfer Engine:
/// - Upload, Download, Cross-Drive Copy, and Verified Cross-Drive Move (delete source ONLY after copy verification!)
/// - Recursive folder upload & download
/// - Priority queue, concurrency caps, bandwidth throttling, pause/resume/cancel/retry, and SQLite restart recovery!
/// </summary>
public sealed class TransferEngine
{
    private readonly MetadataDatabase _db;
    private readonly AppDataContainer _container;
    private readonly ConcurrentDictionary<Guid, OpenListClient> _clients = new();
    private readonly ConcurrentDictionary<Guid, WebDavClient> _webdavClients = new();
    private readonly ConcurrentDictionary<Guid, CancellationTokenSource> _activeCts = new();
    private readonly ConcurrentDictionary<Guid, TransferTaskRecord> _tasks = new();
    private readonly ConcurrentDictionary<Guid, Func<RemoteFileItem?, Task>> _completionCallbacks = new();
    private readonly ConcurrentDictionary<Guid, string> _cleanupFilesOnComplete = new();
    private readonly SemaphoreSlim _schedulerGate = new(1, 1);
    private readonly object _enqueueUploadLock = new();

    private readonly BandwidthThrottle _uploadThrottle = new(0);
    private readonly BandwidthThrottle _downloadThrottle = new(0);
    private int _maxConcurrent = 4;
    private bool _verifyChecksums = true;
    private long _lastProgressNotifyTicks;

    public event Action<IReadOnlyList<TransferTaskRecord>>? TransfersUpdated;
    public event Action<TransferTaskRecord>? TransferCompleted;
    public event Action<TransferTaskRecord, string>? TransferFailed;

    public TransferEngine(MetadataDatabase db, AppDataContainer container)
    {
        _db = db;
        _container = container;
    }

    public void RegisterClient(Guid siteId, OpenListClient client) => _clients[siteId] = client;
    public void RegisterWebDavClient(Guid siteId, WebDavClient client) => _webdavClients[siteId] = client;

    public void Configure(int maxConcurrent, int uploadLimitKBps, int downloadLimitKBps, bool verifyChecksums)
    {
        _maxConcurrent = Math.Clamp(maxConcurrent, 1, 12);
        _uploadThrottle.SetLimit(uploadLimitKBps > 0 ? uploadLimitKBps * 1024L : 0);
        _downloadThrottle.SetLimit(downloadLimitKBps > 0 ? downloadLimitKBps * 1024L : 0);
        _verifyChecksums = verifyChecksums;
        _ = PumpQueueAsync();
    }

    public async Task RestorePersistedTasksAsync(CancellationToken ct = default)
    {
        var saved = await _db.FetchTransfersAsync(200, ct);
        foreach (var t in saved)
        {
            if (t.State is TransferState.Running or TransferState.Verifying)
                t.State = TransferState.Queued; // Recover interrupted tasks cleanly after app restart!
            _tasks[t.Id] = t;
            await _db.UpsertTransferAsync(t, ct);
        }
        NotifyUpdated();
        _ = PumpQueueAsync();
    }

    public (double UploadBps, double DownloadBps) GetCurrentSpeeds()
    {
        double up = 0, down = 0;
        foreach (var t in _tasks.Values.Where(x => x.State == TransferState.Running))
        {
            if (t.Kind == TransferKind.Upload) up += t.BytesPerSecond;
            else if (t.Kind == TransferKind.Download) down += t.BytesPerSecond;
            else { up += t.BytesPerSecond / 2; down += t.BytesPerSecond / 2; }
        }
        return (up, down);
    }

    public bool HasActiveUpload(Guid destinationSiteId, string remotePath)
    {
        var normRemote = OpenListPath.Normalize(remotePath);
        return _tasks.Values.Any(t =>
            t.Kind == TransferKind.Upload
            && t.DestinationSiteId == destinationSiteId
            && t.DestinationPath.Equals(normRemote, StringComparison.Ordinal)
            && t.State is TransferState.Queued or TransferState.Running or TransferState.Verifying);
    }

    public async Task<TransferTaskRecord> EnqueueUploadAsync(
        string localPath,
        Guid destinationSiteId,
        string remotePath,
        int priority = 0,
        TransferOrigin origin = TransferOrigin.FileBrowser,
        string? originDetail = null,
        bool deleteLocalSourceOnComplete = false,
        Func<RemoteFileItem?, Task>? onCompleted = null)
    {
        var normRemote = OpenListPath.Normalize(remotePath);
        TransferTaskRecord task;
        lock (_enqueueUploadLock)
        {
            // Atomically deduplicate active/queued uploads to the exact same remote destination (prevents double-upload on CFAPI / FileSystemWatcher bursts)
            var existing = _tasks.Values.FirstOrDefault(t =>
                t.Kind == TransferKind.Upload
                && t.DestinationSiteId == destinationSiteId
                && t.DestinationPath.Equals(normRemote, StringComparison.Ordinal)
                && t.State is TransferState.Queued or TransferState.Running or TransferState.Verifying);
            if (existing is not null) return existing;

            var size = File.Exists(localPath) ? new FileInfo(localPath).Length : 0;
            task = new TransferTaskRecord
            {
                Kind = TransferKind.Upload,
                Origin = origin,
                OriginDetail = originDetail,
                FileName = OpenListPath.Basename(normRemote),
                SourcePath = localPath,
                DestinationSiteId = destinationSiteId,
                DestinationPath = normRemote,
                TotalBytes = size,
                Priority = priority
            };
            _tasks[task.Id] = task;
            if (deleteLocalSourceOnComplete) _cleanupFilesOnComplete[task.Id] = localPath;
            if (onCompleted is not null) _completionCallbacks[task.Id] = onCompleted;
        }
        DiagnosticLogger.Shared.Info("Transfer", $"Enqueued upload [{origin}] '{localPath}' -> '{normRemote}' ({task.TotalBytes} bytes)");
        await AddAndPumpAsync(task);
        return task;
    }

    /// <summary>
    /// Registers an externally-driven transfer (e.g. CFAPI on-demand hydration download) so it is 100% visible
    /// in the unified Task Center, title bar status pill, and system tray speed meter!
    /// </summary>
    public TransferTaskRecord BeginExternalTrackedTask(
        TransferKind kind,
        TransferOrigin origin,
        string? originDetail,
        string fileName,
        Guid? sourceSiteId,
        string sourcePath,
        Guid? destinationSiteId,
        string destinationPath,
        long totalBytes)
    {
        var task = new TransferTaskRecord
        {
            Kind = kind,
            Origin = origin,
            OriginDetail = originDetail,
            FileName = fileName,
            SourceSiteId = sourceSiteId,
            SourcePath = sourcePath,
            DestinationSiteId = destinationSiteId,
            DestinationPath = destinationPath,
            TotalBytes = totalBytes,
            State = TransferState.Running
        };
        _tasks[task.Id] = task;
        NotifyUpdated();
        return task;
    }

    public void UpdateExternalTrackedTask(Guid taskId, long completedBytes, long totalBytes, double bps)
    {
        if (!_tasks.TryGetValue(taskId, out var task)) return;
        task.CompletedBytes = completedBytes;
        if (totalBytes > 0) task.TotalBytes = totalBytes;
        task.BytesPerSecond = bps;
        task.UpdatedAt = DateTimeOffset.UtcNow;
        NotifyUpdatedThrottled();
    }

    public async Task CompleteExternalTrackedTaskAsync(Guid taskId, bool succeeded, string? errorMessage = null)
    {
        if (!_tasks.TryGetValue(taskId, out var task)) return;
        task.BytesPerSecond = 0;
        task.State = succeeded ? TransferState.Completed : TransferState.Failed;
        if (succeeded) task.CompletedBytes = task.TotalBytes;
        task.ErrorMessage = errorMessage;
        task.UpdatedAt = DateTimeOffset.UtcNow;
        await _db.UpsertTransferAsync(task);
        NotifyUpdated();
        if (succeeded) TransferCompleted?.Invoke(task);
    }

    public async Task<int> EnqueueFolderUploadAsync(
        string localFolder,
        Guid destinationSiteId,
        string remoteParentDir,
        IEnumerable<string> ignorePatterns,
        TransferOrigin origin = TransferOrigin.FileBrowser,
        string? originDetail = null)
    {
        var folderName = Path.GetFileName(localFolder.TrimEnd('\\', '/'));
        var remoteRoot = OpenListPath.Join(remoteParentDir, folderName);
        var count = 0;
        var rootFull = Path.GetFullPath(localFolder).TrimEnd('\\', '/');
        foreach (var file in Directory.EnumerateFiles(localFolder, "*", SearchOption.AllDirectories))
        {
            var rel = Path.GetFullPath(file)[rootFull.Length..].TrimStart('\\', '/').Replace('\\', '/');
            if (IgnoreRuleMatcher.ShouldIgnore(rel, ignorePatterns)) continue;
            await EnqueueUploadAsync(file, destinationSiteId, OpenListPath.Join(remoteRoot, rel), origin: origin, originDetail: originDetail);
            count++;
        }
        return count;
    }

    public async Task<TransferTaskRecord> EnqueueDownloadAsync(Guid sourceSiteId, string remotePath, string destinationLocalPath, long totalBytes, int priority = 0)
    {
        var task = new TransferTaskRecord
        {
            Kind = TransferKind.Download,
            FileName = OpenListPath.Basename(remotePath),
            SourceSiteId = sourceSiteId,
            SourcePath = OpenListPath.Normalize(remotePath),
            DestinationPath = destinationLocalPath,
            TotalBytes = totalBytes,
            Priority = priority
        };
        await AddAndPumpAsync(task);
        return task;
    }

    public async Task<int> EnqueueFolderDownloadAsync(Guid sourceSiteId, string remoteDir, string destinationLocalParent, CancellationToken ct = default)
    {
        var normRoot = OpenListPath.Normalize(remoteDir);
        var folderName = OpenListPath.Basename(normRoot);
        var localBase = Path.Combine(destinationLocalParent, WindowsNtfsPathGuard.SanitizeForNtfs(string.IsNullOrEmpty(folderName) ? "OpenListDownload" : folderName));
        Directory.CreateDirectory(localBase);

        var count = 0;
        var hasOpenList = _clients.TryGetValue(sourceSiteId, out var client);
        var hasWebDav = !hasOpenList && _webdavClients.TryGetValue(sourceSiteId, out var webdav);
        if (!hasOpenList && !hasWebDav)
            throw new InvalidOperationException("目标站点尚未连接，无法扫描远程目录");

        var queue = new Queue<string>();
        var visited = new HashSet<string>(StringComparer.Ordinal);
        queue.Enqueue(normRoot);
        visited.Add(normRoot);

        while (queue.Count > 0)
        {
            ct.ThrowIfCancellationRequested();
            var dir = queue.Dequeue();
            var listing = hasOpenList
                ? await client!.ListAllEntriesAsync(dir, ct: ct)
                : await _webdavClients[sourceSiteId].ListDirectoryAsync(dir, ct: ct);

            foreach (var item in listing.Items)
            {
                var rel = OpenListPath.RelativePath(item.Path, normRoot) ?? item.Name;
                var safeParts = rel
                    .Split('/', StringSplitOptions.RemoveEmptyEntries)
                    .Select(WindowsNtfsPathGuard.SanitizeForNtfs)
                    .ToArray();
                var dest = safeParts.Length > 0
                    ? Path.Combine(new[] { localBase }.Concat(safeParts).ToArray())
                    : Path.Combine(localBase, WindowsNtfsPathGuard.SanitizeForNtfs(item.Name));

                if (item.IsDir)
                {
                    Directory.CreateDirectory(dest);
                    var normChild = OpenListPath.Normalize(item.Path);
                    if (visited.Add(normChild))
                        queue.Enqueue(normChild);
                    continue;
                }

                await EnqueueDownloadAsync(sourceSiteId, item.Path, dest, item.Size);
                count++;
            }
        }
        return count;
    }

    public async Task<TransferTaskRecord> EnqueueCrossDriveAsync(
        Guid sourceSiteId,
        string sourcePath,
        Guid destinationSiteId,
        string destinationPath,
        bool deleteSourceAfterVerifiedCopy,
        long totalBytes,
        TransferOrigin origin = TransferOrigin.FileBrowser,
        string? originDetail = null)
    {
        var task = new TransferTaskRecord
        {
            Kind = deleteSourceAfterVerifiedCopy ? TransferKind.CrossDriveMove : TransferKind.CrossDriveCopy,
            Origin = origin,
            OriginDetail = originDetail,
            FileName = OpenListPath.Basename(sourcePath),
            SourceSiteId = sourceSiteId,
            SourcePath = OpenListPath.Normalize(sourcePath),
            DestinationSiteId = destinationSiteId,
            DestinationPath = OpenListPath.Normalize(destinationPath),
            TotalBytes = totalBytes
        };
        await AddAndPumpAsync(task);
        return task;
    }

    /// <summary>
    /// Recursively enqueues all files inside a cloud directory for cross-drive copy/move,
    /// creating matching folders on the destination drive and displaying every file live in the Task Center.
    /// </summary>
    public async Task<int> EnqueueCrossDriveFolderAsync(
        Guid sourceSiteId,
        string sourceRemoteDir,
        Guid destinationSiteId,
        string destinationParentDir,
        bool deleteSourceAfterVerifiedCopy,
        TransferOrigin origin = TransferOrigin.FileBrowser,
        string? originDetail = null,
        CancellationToken ct = default)
    {
        if (!_clients.TryGetValue(sourceSiteId, out var srcClient) || !_clients.TryGetValue(destinationSiteId, out var dstClient))
            throw new InvalidOperationException("跨网盘复制/迁移需要源站点和目标站点均已连接");

        var normSrcRoot = OpenListPath.Normalize(sourceRemoteDir);
        var folderName = OpenListPath.Basename(normSrcRoot);
        var dstRoot = OpenListPath.Join(OpenListPath.Normalize(destinationParentDir), folderName);
        try { await dstClient.MkdirAsync(dstRoot, ct); } catch { }

        var count = 0;
        var queue = new Queue<string>();
        queue.Enqueue(normSrcRoot);
        while (queue.Count > 0 && !ct.IsCancellationRequested)
        {
            var dir = queue.Dequeue();
            var listing = await srcClient.ListAllEntriesAsync(dir, ct: ct);
            foreach (var item in listing.Items)
            {
                var rel = OpenListPath.RelativePath(item.Path, normSrcRoot) ?? item.Name;
                var dstPath = OpenListPath.Join(dstRoot, rel);
                if (item.IsDir)
                {
                    try { await dstClient.MkdirAsync(dstPath, ct); } catch { }
                    queue.Enqueue(item.Path);
                }
                else
                {
                    await EnqueueCrossDriveAsync(sourceSiteId, item.Path, destinationSiteId, dstPath, deleteSourceAfterVerifiedCopy, item.Size, origin, originDetail);
                    count++;
                }
            }
        }
        return count;
    }

    public async Task PauseTaskAsync(Guid id)
    {
        if (_activeCts.TryRemove(id, out var cts)) cts.Cancel();
        if (_tasks.TryGetValue(id, out var t))
        {
            t.State = TransferState.Paused;
            t.BytesPerSecond = 0;
            t.UpdatedAt = DateTimeOffset.UtcNow;
            await _db.UpsertTransferAsync(t);
            NotifyUpdated();
        }
    }

    public async Task ResumeTaskAsync(Guid id)
    {
        if (_tasks.TryGetValue(id, out var t))
        {
            t.State = TransferState.Queued;
            t.ErrorMessage = null;
            t.UpdatedAt = DateTimeOffset.UtcNow;
            await _db.UpsertTransferAsync(t);
            NotifyUpdated();
            _ = PumpQueueAsync();
        }
    }

    public async Task CancelTaskAsync(Guid id)
    {
        if (_activeCts.TryRemove(id, out var cts)) cts.Cancel();
        if (_tasks.TryGetValue(id, out var t))
        {
            t.State = TransferState.Cancelled;
            t.BytesPerSecond = 0;
            t.UpdatedAt = DateTimeOffset.UtcNow;
            await _db.UpsertTransferAsync(t);
            NotifyUpdated();
        }
    }

    /// <summary>
    /// Immediately cancels any queued/running upload whose local source path equals or lives inside `localPath`,
    /// releasing all open file handles immediately so Windows Explorer can delete/move the file or folder cleanly!
    /// </summary>
    public async Task CancelTasksForLocalPathAsync(string localPath)
    {
        if (string.IsNullOrWhiteSpace(localPath)) return;
        var norm = Path.GetFullPath(localPath).TrimEnd('\\');
        var prefix = norm + "\\";
        var matches = _tasks.Values.Where(t =>
            t.Kind == TransferKind.Upload
            && t.State is TransferState.Queued or TransferState.Running or TransferState.Verifying
            && !string.IsNullOrEmpty(t.SourcePath)
            && (t.SourcePath.TrimEnd('\\').Equals(norm, StringComparison.OrdinalIgnoreCase)
                || t.SourcePath.StartsWith(prefix, StringComparison.OrdinalIgnoreCase)))
            .Select(t => t.Id)
            .ToList();

        foreach (var id in matches)
        {
            DiagnosticLogger.Shared.Info("Transfer", $"Cancelling upload {id} because local path was deleted/moved: '{norm}'");
            await CancelTaskAsync(id);
        }
    }

    public async Task PauseAllAsync()
    {
        foreach (var t in _tasks.Values.Where(x => x.State is TransferState.Running or TransferState.Queued))
            await PauseTaskAsync(t.Id);
    }

    public async Task ResumeAllAsync()
    {
        foreach (var t in _tasks.Values.Where(x => x.State == TransferState.Paused))
            await ResumeTaskAsync(t.Id);
    }

    public async Task RetryAllFailedAsync()
    {
        foreach (var t in _tasks.Values.Where(x => x.State == TransferState.Failed))
            await ResumeTaskAsync(t.Id);
    }

    public async Task ClearFinishedAsync()
    {
        await _db.ClearFinishedTransfersAsync();
        foreach (var k in _tasks.Values.Where(t => t.State is TransferState.Completed or TransferState.Cancelled).Select(t => t.Id).ToList())
            _tasks.TryRemove(k, out _);
        NotifyUpdated();
    }

    private async Task AddAndPumpAsync(TransferTaskRecord task)
    {
        _tasks[task.Id] = task;
        await _db.UpsertTransferAsync(task);
        NotifyUpdated();
        _ = PumpQueueAsync();
    }

    private async Task PumpQueueAsync()
    {
        await _schedulerGate.WaitAsync();
        try
        {
            var available = _maxConcurrent - _activeCts.Count;
            if (available <= 0) return;

            var candidates = _tasks.Values
                .Where(t => t.State == TransferState.Queued)
                .OrderByDescending(t => t.Priority)
                .ThenBy(t => t.CreatedAt)
                .Take(available)
                .ToList();

            foreach (var task in candidates)
            {
                var cts = new CancellationTokenSource();
                if (_activeCts.TryAdd(task.Id, cts))
                {
                    task.State = TransferState.Running;
                    task.UpdatedAt = DateTimeOffset.UtcNow;
                    _ = Task.Run(() => ExecuteTaskAsync(task, cts.Token));
                }
            }
            if (candidates.Count > 0) NotifyUpdated();
        }
        finally { _schedulerGate.Release(); }
    }

    private async Task ExecuteTaskAsync(TransferTaskRecord task, CancellationToken ct)
    {
        try
        {
            void OnProgress(long done, long total, double bps)
            {
                task.CompletedBytes = done;
                if (total > 0) task.TotalBytes = total;
                task.BytesPerSecond = bps;
                task.UpdatedAt = DateTimeOffset.UtcNow;
                NotifyUpdatedThrottled();
            }

            RemoteFileItem? confirmedUploadedItem = null;
            switch (task.Kind)
            {
                case TransferKind.Upload:
                {
                    var dstSite = task.DestinationSiteId ?? throw new InvalidOperationException("缺少目标站点");
                    if (_clients.TryGetValue(dstSite, out var client))
                    {
                        var parent = OpenListPath.Parent(task.DestinationPath);
                        if (parent == "/")
                            throw new InvalidOperationException("无法直接上传到 OpenList 根路径 /，请拖入具体的网盘子文件夹（例如 liantong、crypt_liantong2 等）中");
                        try { await client.MkdirAsync(parent, ct); } catch { }
                        DiagnosticLogger.Shared.Info("Transfer", $"Starting upload [{task.Origin}] '{task.SourcePath}' -> '{task.DestinationPath}' ({task.TotalBytes} bytes)");
                        confirmedUploadedItem = await client.UploadFileStreamAsync(
                            task.SourcePath,
                            task.DestinationPath,
                            verifyChecksum: _verifyChecksums,
                            throttle: _uploadThrottle,
                            progress: OnProgress,
                            ct: ct,
                            onStreamSentToServer: () =>
                            {
                                task.State = TransferState.Verifying;
                                task.BytesPerSecond = 0;
                                task.UpdatedAt = DateTimeOffset.UtcNow;
                                DiagnosticLogger.Shared.Info("Transfer", $"Stream delivered to OpenList; awaiting remote cloud commit for '{task.DestinationPath}'");
                                NotifyUpdated();
                            });
                    }
                    else if (_webdavClients.TryGetValue(dstSite, out var dav))
                    {
                        await dav.UploadFileAsync(task.SourcePath, task.DestinationPath, ct);
                    }
                    else throw new InvalidOperationException("目标站点未连接");
                    break;
                }

                case TransferKind.Download:
                {
                    var srcSite = task.SourceSiteId ?? throw new InvalidOperationException("缺少源站点");
                    var resumeTmp = Path.Combine(_container.SiteCacheDirectory(srcSite), $"resume-{task.Id:N}.openlistdrive.tmp");
                    if (_clients.TryGetValue(srcSite, out var client))
                    {
                        await client.DownloadFileStreamAsync(task.SourcePath, task.DestinationPath, resumeTmp, _verifyChecksums, _downloadThrottle, OnProgress, ct);
                    }
                    else if (_webdavClients.TryGetValue(srcSite, out var dav))
                    {
                        await dav.DownloadFileAsync(task.SourcePath, task.DestinationPath, ct);
                    }
                    else throw new InvalidOperationException("源站点未连接");
                    break;
                }

                case TransferKind.CrossDriveCopy:
                case TransferKind.CrossDriveMove:
                {
                    var srcSite = task.SourceSiteId ?? throw new InvalidOperationException("缺少源站点");
                    var dstSite = task.DestinationSiteId ?? throw new InvalidOperationException("缺少目标站点");
                    if (!_clients.TryGetValue(srcSite, out var srcClient) || !_clients.TryGetValue(dstSite, out var dstClient))
                        throw new InvalidOperationException("跨网盘迁移需要源站点和目标站点均已连接");

                    var stageFile = Path.Combine(_container.SiteCacheDirectory(srcSite), $"migrate-{task.Id:N}.tmp");
                    try
                    {
                        await srcClient.DownloadFileStreamAsync(task.SourcePath, stageFile, verifyChecksum: _verifyChecksums, throttle: _downloadThrottle, progress: OnProgress, ct: ct);
                        task.State = TransferState.Verifying;
                        NotifyUpdated();
                        var dstParent = OpenListPath.Parent(task.DestinationPath);
                        if (dstParent != "/") { try { await dstClient.MkdirAsync(dstParent, ct); } catch { } }
                        await dstClient.UploadFileStreamAsync(stageFile, task.DestinationPath, verifyChecksum: _verifyChecksums, throttle: _uploadThrottle, progress: OnProgress, ct: ct);

                        // Data-safety invariant: ONLY delete source AFTER destination copy is confirmed!
                        if (task.Kind == TransferKind.CrossDriveMove)
                        {
                            await srcClient.RemoveAsync(OpenListPath.Parent(task.SourcePath), [OpenListPath.Basename(task.SourcePath)], ct);
                        }
                    }
                    finally
                    {
                        try { if (File.Exists(stageFile)) File.Delete(stageFile); } catch { }
                    }
                    break;
                }
            }

            task.State = TransferState.Completed;
            task.CompletedBytes = task.TotalBytes;
            task.BytesPerSecond = 0;
            task.ErrorMessage = null;
            task.UpdatedAt = DateTimeOffset.UtcNow;
            await _db.UpsertTransferAsync(task);

            if (_cleanupFilesOnComplete.TryRemove(task.Id, out var tempSrc))
            {
                try { if (File.Exists(tempSrc)) File.Delete(tempSrc); } catch { }
            }
            if (_completionCallbacks.TryRemove(task.Id, out var cb))
            {
                try { await cb(confirmedUploadedItem); } catch { }
            }

            NotifyUpdated();
            DiagnosticLogger.Shared.Info("Transfer", $"Completed [{task.Origin}] {task.Kind}: '{task.FileName}' -> '{task.DestinationPath}'");
            TransferCompleted?.Invoke(task);
        }
        catch (OperationCanceledException) when (ct.IsCancellationRequested)
        {
            // State already updated by Pause/Cancel
        }
        catch (Exception ex)
        {
            task.BytesPerSecond = 0;
            task.ErrorMessage = ex.Message;
            task.RetryCount++;
            var nonRetryable = ex is InvalidOperationException || (ex is OpenListException ole && ole.Kind is OpenListErrorKind.PermissionDenied or OpenListErrorKind.DriverUnsupported);
            if (!nonRetryable && task.RetryCount <= task.MaxRetries)
            {
                DiagnosticLogger.Shared.Warn("Transfer", $"Retry {task.RetryCount}/{task.MaxRetries} [{task.Origin}] '{task.FileName}': {ex.Message}");
                task.State = TransferState.Queued;
                await Task.Delay(1500 * task.RetryCount);
            }
            else
            {
                DiagnosticLogger.Shared.Error("Transfer", $"Failed [{task.Origin}] '{task.FileName}' -> '{task.DestinationPath}': {ex.Message}");
                task.State = TransferState.Failed;
                TransferFailed?.Invoke(task, ex.Message);
            }
            task.UpdatedAt = DateTimeOffset.UtcNow;
            await _db.UpsertTransferAsync(task);
            NotifyUpdated();
        }
        finally
        {
            _activeCts.TryRemove(task.Id, out _);
            _ = PumpQueueAsync();
        }
    }

    private void NotifyUpdatedThrottled()
    {
        var now = Environment.TickCount64;
        var prev = Interlocked.Read(ref _lastProgressNotifyTicks);
        if (now - prev < 250) return;
        if (Interlocked.CompareExchange(ref _lastProgressNotifyTicks, now, prev) == prev)
            NotifyUpdated();
    }

    private void NotifyUpdated()
    {
        var snapshot = _tasks.Values.OrderByDescending(t => t.UpdatedAt).ToList();
        TransfersUpdated?.Invoke(snapshot);
    }
}
