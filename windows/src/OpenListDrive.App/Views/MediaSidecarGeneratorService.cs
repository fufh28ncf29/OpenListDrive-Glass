using System.Collections.Concurrent;
using System.Security;
using System.Text;
using OpenListDrive.Core.Models;
using OpenListDrive.Core.Paths;
using OpenListDrive.Core.Storage;
using OpenListDrive.SDK;

namespace OpenListDrive.App.Views;

/// <summary>
/// Unified Windows FFmpeg video frame / `.nfo` / `-poster.jpg` sidecar generator & cloud write-back service.
/// Reuses the shared SQLite Local Directory Index (`dir_index_entries` + `dir_index_meta`)
/// so both on-the-fly browsing and 1-click Full-Drive Video Backfill stay fast, visible, and deduplicated.
/// </summary>
internal sealed class MediaSidecarGeneratorService
{
    public static MediaSidecarGeneratorService Shared { get; } = new();

    public bool AutoWritebackEnabled { get; set; } = true;
    public bool IsBatchRunning { get; private set; }
    public int ActiveFFmpegCount => _activeFFmpegCount;
    public int ActiveUploadCount => _activeUploadCount;
    public string CurrentFileName { get; private set; } = "";
    public string CurrentStage { get; private set; } = "";
    public int TotalScannedVideos { get; private set; }
    public int TotalMissingVideos { get; private set; }
    public int ProcessedCount { get; private set; }
    public int UploadedPosterCount { get; private set; }
    public int UploadedNfoCount { get; private set; }
    public int FailedCount { get; private set; }
    public string LastSummary { get; private set; } = "";

    public bool IsBusy => IsBatchRunning || _activeFFmpegCount > 0 || _activeUploadCount > 0 || !_autoQueue.IsEmpty;

    public string LiveActivityLine
    {
        get
        {
            if (IsBatchRunning)
            {
                var head = TotalMissingVideos > 0 ? $"视频补全 {ProcessedCount}/{TotalMissingVideos}" : "正在扫描视频";
                var stage = string.IsNullOrEmpty(CurrentStage) ? "" : $" · {CurrentStage}";
                var name = string.IsNullOrEmpty(CurrentFileName) ? "" : $" {CurrentFileName}";
                return $"{head}{stage}{name}";
            }
            if (_activeUploadCount > 0 || !_autoQueue.IsEmpty)
            {
                var name = string.IsNullOrEmpty(CurrentFileName) ? "" : $" {CurrentFileName}";
                var q = _autoQueue.IsEmpty ? "" : $" (队列 {_autoQueue.Count})";
                return $"正在回传 NFO/海报{name}{q}";
            }
            if (_activeFFmpegCount > 0)
            {
                var name = string.IsNullOrEmpty(CurrentFileName) ? "" : $" {CurrentFileName}";
                return $"FFmpeg 正在抽帧 ({_activeFFmpegCount}){name}";
            }
            return LastSummary;
        }
    }

    public event Action? Changed;

    private int _activeFFmpegCount;
    private int _activeUploadCount;
    private CancellationTokenSource? _batchCts;
    private readonly ConcurrentDictionary<string, byte> _inFlightOrDoneKeys = new(StringComparer.Ordinal);
    private readonly ConcurrentQueue<AutoWritebackJob> _autoQueue = new();
    private int _autoWorkerRunning;

    private sealed record AutoWritebackJob(
        Guid SiteId,
        string DirPath,
        RemoteFileItem Video,
        bool MissingPoster,
        bool MissingNfo,
        VideoSnapshotResult Snapshot,
        OpenListClient Client,
        MetadataDatabase Database,
        Action<string>? OnDirectoryUpdated);

    public void BeginFFmpegProbe(string fileName)
    {
        Interlocked.Increment(ref _activeFFmpegCount);
        if (!IsBatchRunning)
        {
            CurrentFileName = fileName;
            CurrentStage = "FFmpeg 抽帧";
        }
        NotifyChanged();
    }

    public void EndFFmpegProbe()
    {
        var rem = Interlocked.Decrement(ref _activeFFmpegCount);
        if (rem < 0) Interlocked.Exchange(ref _activeFFmpegCount, 0);
        if (_activeFFmpegCount == 0 && _activeUploadCount == 0 && !IsBatchRunning)
        {
            CurrentStage = "";
            CurrentFileName = "";
        }
        NotifyChanged();
    }

    public void ClearSummary()
    {
        LastSummary = "";
        NotifyChanged();
    }

    public void EnqueueAutoWriteback(
        Guid siteId,
        string dirPath,
        RemoteFileItem video,
        bool missingPoster,
        bool missingNfo,
        VideoSnapshotResult snapshot,
        OpenListClient client,
        MetadataDatabase database,
        bool canWrite,
        Action<string>? onDirectoryUpdated = null)
    {
        if (!AutoWritebackEnabled || !canWrite || (!missingPoster && !missingNfo) || snapshot.ImageBytes.Length == 0)
            return;

        var key = $"{siteId:N}|{video.Path}";
        if (!_inFlightOrDoneKeys.TryAdd(key, 1)) return;

        _autoQueue.Enqueue(new AutoWritebackJob(
            siteId, OpenListPath.Normalize(dirPath), video,
            missingPoster, missingNfo, snapshot, client, database, onDirectoryUpdated));

        if (Interlocked.CompareExchange(ref _autoWorkerRunning, 1, 0) == 0)
            _ = Task.Run(DrainAutoQueueAsync);
        else
            NotifyChanged();
    }

    private async Task DrainAutoQueueAsync()
    {
        try
        {
            while (_autoQueue.TryDequeue(out var job))
            {
                Interlocked.Increment(ref _activeUploadCount);
                CurrentFileName = job.Video.Name;
                CurrentStage = "生成并回传 NFO/海报";
                NotifyChanged();

                var (posterOk, nfoOk) = await UploadSidecarsAsync(
                    job.Video, job.DirPath, job.MissingPoster, job.MissingNfo,
                    job.Snapshot, job.Client, CancellationToken.None);

                Interlocked.Decrement(ref _activeUploadCount);
                if (posterOk) UploadedPosterCount++;
                if (nfoOk) UploadedNfoCount++;
                if (posterOk || nfoOk)
                {
                    LastSummary = $"已自动回传 {job.Video.Name} 的{UploadedLabel(posterOk, nfoOk)}";
                    try { await job.Database.InvalidateDirectoryCacheAsync(job.SiteId, job.DirPath); } catch { }
                    job.OnDirectoryUpdated?.Invoke(job.DirPath);
                }
                else
                {
                    FailedCount++;
                    _inFlightOrDoneKeys.TryRemove($"{job.SiteId:N}|{job.Video.Path}", out _);
                }
                NotifyChanged();
                await Task.Delay(250);
            }
        }
        finally
        {
            Interlocked.Exchange(ref _autoWorkerRunning, 0);
            if (_activeFFmpegCount == 0 && !IsBatchRunning)
            {
                CurrentStage = "";
                CurrentFileName = "";
            }
            NotifyChanged();
        }
    }

    public void StartFullDriveBackfill(
        SiteProfile site,
        OpenListClient client,
        MetadataDatabase database,
        string rootPath = "/",
        Action<string>? onDirectoryUpdated = null)
    {
        StopBatch();
        _batchCts = new CancellationTokenSource();
        var ct = _batchCts.Token;
        var normRoot = OpenListPath.Normalize(rootPath);

        IsBatchRunning = true;
        CurrentFileName = "";
        CurrentStage = "查询本地索引数据库…";
        TotalScannedVideos = 0;
        TotalMissingVideos = 0;
        ProcessedCount = 0;
        UploadedPosterCount = 0;
        UploadedNfoCount = 0;
        FailedCount = 0;
        LastSummary = "";
        NotifyChanged();

        _ = Task.Run(async () =>
        {
            try
            {
                var stats = await database.GetLocalIndexStatsAsync(site.Id, ct);
                if (stats.DirectoryCount == 0)
                {
                    CurrentStage = "本地索引为空，正在快速扫描目录树…";
                    NotifyChanged();
                    await QuickPopulateIndexAsync(site.Id, normRoot, client, database, ct);
                }
                if (ct.IsCancellationRequested)
                {
                    LastSummary = "已停止视频补全扫描";
                    return;
                }

                var (totalVideos, missingAll) = await database.FindIndexedVideosMissingSidecarsAsync(site.Id, normRoot, ct);
                var writableMissing = missingAll
                    .Where(m => m.CanWrite && !site.IsPathProtectedReadOnly(m.DirPath))
                    .ToList();

                TotalScannedVideos = totalVideos;
                TotalMissingVideos = writableMissing.Count;
                NotifyChanged();

                if (writableMissing.Count == 0)
                {
                    LastSummary = totalVideos == 0
                        ? "本地索引中暂无视频（请先点击「本地索引」建立索引）"
                        : $"已核查 {totalVideos} 个视频，全部已具备 NFO 与海报！";
                    return;
                }

                foreach (var entry in writableMissing)
                {
                    if (ct.IsCancellationRequested) break;
                    CurrentFileName = entry.Video.Name;
                    CurrentStage = "FFmpeg 抽帧与探测";
                    NotifyChanged();

                    var snap = await ThumbnailLoaderService.Shared.LoadVideoSnapshotAsync(site.Id, client, entry.Video, ct);
                    if (ct.IsCancellationRequested) break;
                    if (snap is null || snap.ImageBytes.Length == 0)
                    {
                        FailedCount++;
                        ProcessedCount++;
                        NotifyChanged();
                        continue;
                    }

                    CurrentStage = "生成并回传 NFO/海报";
                    Interlocked.Increment(ref _activeUploadCount);
                    NotifyChanged();

                    var (posterOk, nfoOk) = await UploadSidecarsAsync(
                        entry.Video, entry.DirPath, entry.MissingPoster, entry.MissingNfo,
                        snap, client, ct);

                    Interlocked.Decrement(ref _activeUploadCount);

                    if (posterOk) UploadedPosterCount++;
                    if (nfoOk) UploadedNfoCount++;
                    if (!posterOk && !nfoOk)
                    {
                        FailedCount++;
                    }
                    else
                    {
                        try
                        {
                            var fresh = await client.ListAllEntriesAsync(entry.DirPath, refresh: true, ct: ct);
                            await database.SaveDirectoryListingAsync(site.Id, entry.DirPath, fresh, ct);
                        }
                        catch
                        {
                            try { await database.InvalidateDirectoryCacheAsync(site.Id, entry.DirPath, ct); } catch { }
                        }
                        onDirectoryUpdated?.Invoke(entry.DirPath);
                    }

                    ProcessedCount++;
                    NotifyChanged();
                    await Task.Delay(180, ct);
                }

                LastSummary = ct.IsCancellationRequested
                    ? $"已暂停补全：已处理 {ProcessedCount}/{TotalMissingVideos}（回传海报 {UploadedPosterCount} · NFO {UploadedNfoCount}）"
                    : $"全盘视频补全完成：检查 {TotalScannedVideos} 视频，回传海报 {UploadedPosterCount} · NFO {UploadedNfoCount}" + (FailedCount > 0 ? $" · 失败 {FailedCount}" : "");
            }
            catch (OperationCanceledException)
            {
                LastSummary = $"已停止补全：已处理 {ProcessedCount}/{TotalMissingVideos}";
            }
            catch (Exception ex)
            {
                LastSummary = $"视频补全中断：{ex.Message}";
            }
            finally
            {
                IsBatchRunning = false;
                CurrentStage = "";
                CurrentFileName = "";
                NotifyChanged();
            }
        }, ct);
    }

    public void StopBatch()
    {
        _batchCts?.Cancel();
        _batchCts = null;
        IsBatchRunning = false;
        CurrentStage = "";
        CurrentFileName = "";
        NotifyChanged();
    }

    public void GenerateForSingleVideo(
        SiteProfile site,
        string dirPath,
        RemoteFileItem video,
        OpenListClient client,
        MetadataDatabase database,
        Action<string>? onDirectoryUpdated = null)
    {
        _ = Task.Run(async () =>
        {
            CurrentFileName = video.Name;
            CurrentStage = "FFmpeg 抽帧与探测";
            NotifyChanged();

            var snap = await ThumbnailLoaderService.Shared.LoadVideoSnapshotAsync(site.Id, client, video, CancellationToken.None);
            if (snap is null || snap.ImageBytes.Length == 0)
            {
                LastSummary = $"FFmpeg 抽帧失败：{video.Name}";
                CurrentStage = "";
                CurrentFileName = "";
                NotifyChanged();
                return;
            }

            Interlocked.Increment(ref _activeUploadCount);
            CurrentStage = "回传海报与 NFO";
            NotifyChanged();

            var (posterOk, nfoOk) = await UploadSidecarsAsync(video, dirPath, true, true, snap, client, CancellationToken.None);

            Interlocked.Decrement(ref _activeUploadCount);
            CurrentStage = "";
            CurrentFileName = "";

            if (posterOk) UploadedPosterCount++;
            if (nfoOk) UploadedNfoCount++;
            LastSummary = (posterOk || nfoOk)
                ? $"已生成并回传 {video.Name} 的{UploadedLabel(posterOk, nfoOk)}"
                : $"回传 {video.Name} 失败（请检查目录写入权限）";

            try
            {
                var fresh = await client.ListAllEntriesAsync(dirPath, refresh: true);
                await database.SaveDirectoryListingAsync(site.Id, dirPath, fresh);
            }
            catch
            {
                try { await database.InvalidateDirectoryCacheAsync(site.Id, dirPath); } catch { }
            }
            onDirectoryUpdated?.Invoke(dirPath);
            NotifyChanged();
        });
    }

    private async Task QuickPopulateIndexAsync(
        Guid siteId,
        string rootPath,
        OpenListClient client,
        MetadataDatabase database,
        CancellationToken ct)
    {
        var queue = new Queue<string>();
        var visited = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        queue.Enqueue(rootPath);
        int count = 0;

        while (queue.Count > 0 && count < 400 && !ct.IsCancellationRequested)
        {
            var dir = queue.Dequeue();
            if (!visited.Add(dir)) continue;
            CurrentFileName = dir;
            NotifyChanged();
            try
            {
                var listing = await client.ListAllEntriesAsync(dir, refresh: false, ct: ct);
                await database.SaveDirectoryListingAsync(siteId, dir, listing, ct);
                count++;
                foreach (var item in listing.Items)
                {
                    if (item.IsDir && !visited.Contains(item.Path))
                        queue.Enqueue(item.Path);
                }
                await Task.Delay(50, ct);
            }
            catch { }
        }
    }

    private static async Task<(bool PosterOk, bool NfoOk)> UploadSidecarsAsync(
        RemoteFileItem video,
        string dirPath,
        bool missingPoster,
        bool missingNfo,
        VideoSnapshotResult snap,
        OpenListClient client,
        CancellationToken ct)
    {
        var stem = Path.GetFileNameWithoutExtension(video.Name);
        if (string.IsNullOrWhiteSpace(stem)) return (false, false);

        var tempDir = Path.Combine(Path.GetTempPath(), $"OpenListDriveSidecars-{Guid.NewGuid():N}");
        Directory.CreateDirectory(tempDir);
        try
        {
            bool posterOk = false, nfoOk = false;

            if (missingPoster && snap.ImageBytes.Length > 0)
            {
                var fileName = $"{stem}-poster.jpg";
                var localPoster = Path.Combine(tempDir, fileName);
                var remotePoster = OpenListPath.Join(dirPath, fileName);
                try
                {
                    await File.WriteAllBytesAsync(localPoster, snap.ImageBytes, ct);
                    await client.UploadFileStreamAsync(localPoster, remotePoster, verifyChecksum: false, ct: ct);
                    posterOk = true;
                }
                catch { posterOk = false; }
            }

            if (missingNfo)
            {
                var fileName = $"{stem}.nfo";
                var localNfo = Path.Combine(tempDir, fileName);
                var remoteNfo = OpenListPath.Join(dirPath, fileName);
                try
                {
                    var xml = BuildNfoXml(video, snap);
                    await File.WriteAllTextAsync(localNfo, xml, new UTF8Encoding(encoderShouldEmitUTF8Identifier: false), ct);
                    await client.UploadFileStreamAsync(localNfo, remoteNfo, verifyChecksum: false, ct: ct);
                    nfoOk = true;
                }
                catch { nfoOk = false; }
            }

            return (posterOk, nfoOk);
        }
        finally
        {
            try { Directory.Delete(tempDir, recursive: true); } catch { }
        }
    }

    private static string BuildNfoXml(RemoteFileItem video, VideoSnapshotResult snap)
    {
        var stem = Path.GetFileNameWithoutExtension(video.Name);
        var title = SecurityElement.Escape(stem) ?? stem;
        var durationSec = (int)Math.Round(snap.DurationSeconds ?? 0);
        var runtimeMin = Math.Max(1, (int)Math.Round((snap.DurationSeconds ?? 0) / 60.0));
        var dateAdded = (video.Modified ?? DateTimeOffset.Now).ToLocalTime().ToString("yyyy-MM-dd HH:mm:ss");

        var sb = new StringBuilder();
        sb.AppendLine("<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>");
        sb.AppendLine("<movie>");
        sb.AppendLine($"  <title>{title}</title>");
        sb.AppendLine($"  <originaltitle>{title}</originaltitle>");
        if (durationSec > 0) sb.AppendLine($"  <runtime>{runtimeMin}</runtime>");
        sb.AppendLine($"  <dateadded>{SecurityElement.Escape(dateAdded)}</dateadded>");
        sb.AppendLine($"  <thumb aspect=\"poster\">{title}-poster.jpg</thumb>");
        sb.AppendLine("  <fileinfo>");
        sb.AppendLine("    <streamdetails>");
        sb.AppendLine("      <video>");
        if (!string.IsNullOrEmpty(snap.VideoCodec)) sb.AppendLine($"        <codec>{SecurityElement.Escape(snap.VideoCodec)}</codec>");
        if (snap.Width is > 0) sb.AppendLine($"        <width>{snap.Width}</width>");
        if (snap.Height is > 0) sb.AppendLine($"        <height>{snap.Height}</height>");
        if (durationSec > 0) sb.AppendLine($"        <durationinseconds>{durationSec}</durationinseconds>");
        sb.AppendLine("      </video>");
        if (!string.IsNullOrEmpty(snap.AudioCodec))
        {
            sb.AppendLine("      <audio>");
            sb.AppendLine($"        <codec>{SecurityElement.Escape(snap.AudioCodec)}</codec>");
            if (snap.AudioChannels is > 0) sb.AppendLine($"        <channels>{snap.AudioChannels}</channels>");
            sb.AppendLine("      </audio>");
        }
        sb.AppendLine("    </streamdetails>");
        sb.AppendLine("  </fileinfo>");
        sb.AppendLine("</movie>");
        return sb.ToString();
    }

    private static string UploadedLabel(bool poster, bool nfo) => (poster, nfo) switch
    {
        (true, true) => "海报与 NFO",
        (true, false) => "海报",
        (false, true) => "NFO",
        _ => ""
    };

    private void NotifyChanged() => Changed?.Invoke();
}
