using System.Collections.Concurrent;
using OpenListDrive.Core.Logging;
using OpenListDrive.Core.Models;
using OpenListDrive.Core.Paths;
using OpenListDrive.Core.Rules;
using OpenListDrive.Core.Security;
using OpenListDrive.Core.Storage;
using OpenListDrive.SDK;

namespace OpenListDrive.SyncEngine;

public sealed record SyncCycleSummary(
    int UploadedCount,
    int DownloadedCount,
    int DeletedLocalCount,
    int DeletedRemoteCount,
    int ConflictCount,
    int SkippedErrorCount,
    bool BlockedByMassDeleteGuard,
    bool BlockedByAuthExpiry,
    DateTimeOffset CompletedAt)
{
    public bool IsFullyClean => SkippedErrorCount == 0 && !BlockedByMassDeleteGuard && !BlockedByAuthExpiry;
}

/// <summary>
/// Windows-adapted bidirectional SyncEngine (full feature & data-safety parity with macOS):
/// - Strict mutual exclusion against CFAPI Sync Roots & WinFsp Virtual Drives
/// - NTFS reserved-name / illegal-char / long-path (\\?\) / locked-file retry support
/// - Auto-creates missing remote sync root directories
/// - Per-task re-entrancy locking + FSEvents/FileSystemWatcher self-write suppression
/// - Mass-delete guard, conflict copy preservation, and network/auth failure safety
/// </summary>
public sealed class SyncEngine : IDisposable
{
    public MetadataDatabase Database { get; }
    public AppDataContainer Container { get; }
    public CacheManager CacheManager { get; }

    private readonly ConcurrentDictionary<Guid, OpenListClient> _clients = new();
    private readonly ConcurrentDictionary<Guid, LocalDirectoryWatcher> _watchers = new();
    private readonly ConcurrentDictionary<Guid, byte> _runningTasks = new();
    private readonly ConcurrentDictionary<Guid, byte> _pendingReruns = new();
    private readonly ConcurrentDictionary<string, DateTimeOffset> _recentSelfWrites = new(StringComparer.OrdinalIgnoreCase);
    private readonly ConcurrentDictionary<Guid, byte> _approvedMassDeletes = new();

    private AppSettings _settings = new();
    private volatile SyncEngineStatus _status = SyncEngineStatus.Idle;
    private volatile bool _pausedByUser;

    public Func<IEnumerable<string>>? CloudSyncRootPathsProvider { get; set; }
    public Func<IEnumerable<char>>? MountedVirtualDriveLettersProvider { get; set; }
    public event Action<SyncEngineStatus>? StatusChanged;
    public event Action<FolderSyncTask, bool>? TaskUpdated;

    public SyncEngine(MetadataDatabase database, AppDataContainer container)
    {
        Database = database;
        Container = container;
        CacheManager = new CacheManager(container, database);
    }

    public SyncEngineStatus CurrentStatus => _status;
    public void UpdateSettings(AppSettings settings) => _settings = settings;
    public void RegisterClient(Guid siteId, OpenListClient client) => _clients[siteId] = client;

    public void Pause()
    {
        _pausedByUser = true;
        SetStatus(SyncEngineStatus.PausedByUser);
    }

    public void Resume()
    {
        _pausedByUser = false;
        SetStatus(SyncEngineStatus.Idle);
    }

    public void ApprovePendingMassDeletion(Guid taskId)
    {
        _approvedMassDeletes[taskId] = 1;
        if (_status == SyncEngineStatus.PausedMassDeleteGuard)
            SetStatus(SyncEngineStatus.Idle);
    }

    public async Task AddFolderSyncTaskAsync(FolderSyncTask task, CancellationToken ct = default)
    {
        var existing = await Database.FetchFolderSyncTasksAsync(ct);
        var otherPaths = existing.Where(t => t.Id != task.Id).Select(t => t.LocalFolderPath);
        var check = WindowsNtfsPathGuard.ValidateLocalSyncDirectory(
            task.LocalFolderPath,
            otherPaths,
            CloudSyncRootPathsProvider?.Invoke(),
            MountedVirtualDriveLettersProvider?.Invoke());
        if (!check.Valid)
            throw new InvalidOperationException(check.Reason ?? "同步目录路径无效");

        Directory.CreateDirectory(WindowsNtfsPathGuard.ToExtendedPath(task.LocalFolderPath));
        await Database.SaveFolderSyncTaskAsync(task, ct);
        if (task.Enabled)
            StartWatcher(task);
    }

    public async Task SetTaskEnabledAsync(Guid taskId, bool enabled, CancellationToken ct = default)
    {
        var tasks = await Database.FetchFolderSyncTasksAsync(ct);
        var task = tasks.FirstOrDefault(t => t.Id == taskId);
        if (task is null) return;

        task.Enabled = enabled;
        task.LastStatus = enabled ? "已启用，等待同步" : "已停用";
        await Database.SaveFolderSyncTaskAsync(task, ct);
        TaskUpdated?.Invoke(task, false);
        if (enabled) StartWatcher(task);
        else StopWatcher(taskId);
    }

    public async Task RemoveFolderSyncTaskAsync(Guid taskId, CancellationToken ct = default)
    {
        StopWatcher(taskId);
        _pendingReruns.TryRemove(taskId, out _);
        await Database.DeleteFolderSyncTaskAsync(taskId, ct);
    }

    public async Task StartAllWatchersAsync(CancellationToken ct = default)
    {
        var tasks = await Database.FetchFolderSyncTasksAsync(ct);
        foreach (var t in tasks.Where(x => x.Enabled))
            StartWatcher(t);
    }

    public void StopAllWatchers()
    {
        foreach (var w in _watchers.Values) w.Dispose();
        _watchers.Clear();
    }

    public void Dispose() => StopAllWatchers();

    private void StartWatcher(FolderSyncTask task)
    {
        StopWatcher(task.Id);
        var taskId = task.Id;
        var watcher = new LocalDirectoryWatcher(task.LocalFolderPath, paths =>
        {
            _ = Task.Run(() => HandleFsEventsAsync(taskId, paths));
        });
        watcher.Start();
        _watchers[task.Id] = watcher;
    }

    private void StopWatcher(Guid taskId)
    {
        if (_watchers.TryRemove(taskId, out var w)) w.Dispose();
    }

    private async Task HandleFsEventsAsync(Guid taskId, IReadOnlyList<string> changedPaths)
    {
        if (_pausedByUser) return;
        PruneSelfWrites();

        var meaningful = changedPaths.Any(p =>
        {
            if (p.Contains(".openlistdrive.tmp", StringComparison.OrdinalIgnoreCase)) return false;
            var norm = Path.GetFullPath(p);
            if (_recentSelfWrites.TryGetValue(norm, out var ts) && (DateTimeOffset.UtcNow - ts).TotalSeconds < 3.0)
                return false;
            return true;
        });
        if (!meaningful) return;

        var tasks = await Database.FetchFolderSyncTasksAsync();
        var latest = tasks.FirstOrDefault(t => t.Id == taskId && t.Enabled);
        if (latest is null) return;
        try { await RunFolderSyncAsync(latest, forceRemoteRefresh: false); } catch { }
    }

    public async Task<SyncCycleSummary> RunFolderSyncAsync(FolderSyncTask task, bool forceRemoteRefresh = true, CancellationToken ct = default)
    {
        if (!_runningTasks.TryAdd(task.Id, 1))
        {
            _pendingReruns[task.Id] = 1;
            return EmptySummary();
        }

        try
        {
            if (_pausedByUser)
            {
                await PersistTaskStatusAsync(task, "同步已暂停（点击恢复继续）", false, ct: ct);
                return EmptySummary();
            }

            var pathCheck = WindowsNtfsPathGuard.ValidateLocalSyncDirectory(
                task.LocalFolderPath,
                cloudSyncRootPaths: CloudSyncRootPathsProvider?.Invoke(),
                mountedVirtualDriveLetters: MountedVirtualDriveLettersProvider?.Invoke());
            if (!pathCheck.Valid)
            {
                await PersistTaskStatusAsync(task, $"配置无效：{pathCheck.Reason}", false, ct: ct);
                throw new InvalidOperationException(pathCheck.Reason);
            }

            if (!_clients.TryGetValue(task.SiteId, out var client))
            {
                await PersistTaskStatusAsync(task, "目标站点尚未连接，请检查服务器状态", false, ct: ct);
                throw new InvalidOperationException("目标站点尚未连接");
            }

            SetStatus(SyncEngineStatus.Syncing);
            await PersistTaskStatusAsync(task, "正在扫描本地与云端目录…", true, ct: ct);

            // 3. Load baseline from SQLite
            var trackedAll = await Database.FetchAllItemsAsync(task.SiteId, ct);
            var baselineByRel = new Dictionary<string, IndexedFileRecord>(StringComparer.OrdinalIgnoreCase);
            foreach (var rec in trackedAll.Where(r => !r.IsDir))
            {
                var rel = OpenListPath.RelativePath(rec.RemotePath, task.RemoteFolderPath);
                if (rel is not null && !IgnoreRuleMatcher.ShouldIgnore(rel, task.IgnorePatterns) && MatchesSelective(rel, task.SelectiveSubpaths)) baselineByRel[rel] = rec;
            }

            var localRoot = WindowsNtfsPathGuard.ToExtendedPath(task.LocalFolderPath);
            if (baselineByRel.Count > 0 && !Directory.Exists(localRoot))
            {
                await PersistTaskStatusAsync(task, "同步根目录已离线，已暂停同步以保护云端文件", false, ct: ct);
                SetStatus(SyncEngineStatus.Error);
                return new(0, 0, 0, 0, 0, 1, false, false, DateTimeOffset.UtcNow);
            }
            Directory.CreateDirectory(localRoot);

            // 1. Collect remote tree (auto-create missing remote root when not DownloadOnly!)
            Dictionary<string, RemoteFileItem> remoteEntries;
            try
            {
                remoteEntries = await CollectRemoteTreeAsync(client, task.RemoteFolderPath, task.SelectiveSubpaths, task.IgnorePatterns, forceRemoteRefresh, ct);
            }
            catch (OpenListException ex) when (ex.IsConfirmedNotFound)
            {
                if (task.Direction != SyncDirection.DownloadOnly && baselineByRel.Count == 0)
                {
                    try
                    {
                        await EnsureRemoteDirectoryChainAsync(client, task.RemoteFolderPath, ct);
                        remoteEntries = await CollectRemoteTreeAsync(client, task.RemoteFolderPath, task.SelectiveSubpaths, task.IgnorePatterns, true, ct);
                    }
                    catch (Exception mkEx)
                    {
                        var msg = $"云端目录「{task.RemoteFolderPath}」不存在且无法创建（请确认路径位于已挂载存储下）：{mkEx.Message}";
                        await PersistTaskStatusAsync(task, msg, false, ct: ct);
                        SetStatus(SyncEngineStatus.Error);
                        await Database.AppendAuditLogAsync(task.SiteId, "Sync", "RemoteRootCreateFailed", task.RemoteFolderPath, "error", msg, ct);
                        return new(0, 0, 0, 0, 0, 1, false, false, DateTimeOffset.UtcNow);
                    }
                }
                else
                {
                    var msg = $"云端目录「{task.RemoteFolderPath}」不可用，已中止本轮同步以保护本地文件";
                    await PersistTaskStatusAsync(task, msg, false, ct: ct);
                    SetStatus(SyncEngineStatus.Error);
                    return new(0, 0, 0, 0, 0, 1, false, false, DateTimeOffset.UtcNow);
                }
            }
            catch (OpenListException ex) when (ex.IsAuthFailure)
            {
                SetStatus(SyncEngineStatus.PausedAuthExpired);
                await PersistTaskStatusAsync(task, "站点认证已失效，请重新认证", false, ct: ct);
                await Database.AppendAuditLogAsync(task.SiteId, "Sync", "AuthPaused", task.RemoteFolderPath, "paused", ex.Message, ct);
                return new(0, 0, 0, 0, 0, 1, false, true, DateTimeOffset.UtcNow);
            }
            catch (Exception ex)
            {
                // Safety invariant: NEVER delete local files on remote error!
                var msg = $"云端读取失败（已保护本地文件）：{ex.Message}";
                await PersistTaskStatusAsync(task, msg, false, ct: ct);
                SetStatus(ex is OpenListException ? SyncEngineStatus.Offline : SyncEngineStatus.Error);
                await Database.AppendAuditLogAsync(task.SiteId, "Sync", "RemoteScanFailed", task.RemoteFolderPath, "error", msg, ct);
                return new(0, 0, 0, 0, 0, 1, false, false, DateTimeOffset.UtcNow);
            }

            // 2. Scan local NTFS tree
            Dictionary<string, LocalFileEntry> localFiles;
            try { localFiles = CollectLocalTree(localRoot, task.SelectiveSubpaths, task.IgnorePatterns); }
            catch (Exception ex) when (ex is IOException or UnauthorizedAccessException)
            {
                await PersistTaskStatusAsync(task, "本地扫描不完整，已停止同步：" + ex.Message, false, ct: ct);
                SetStatus(SyncEngineStatus.Error);
                return new(0, 0, 0, 0, 0, 1, false, false, DateTimeOffset.UtcNow);
            }

            // 4. Evaluate Mass-Delete Guard BEFORE any deletion!
            var allRels = new HashSet<string>(localFiles.Keys, StringComparer.OrdinalIgnoreCase);
            allRels.UnionWith(remoteEntries.Keys);
            allRels.UnionWith(baselineByRel.Keys);

            var pendingLocalDeletes = 0;
            var pendingRemoteDeletes = 0;
            foreach (var rel in allRels)
            {
                localFiles.TryGetValue(rel, out var loc);
                remoteEntries.TryGetValue(rel, out var rem);
                baselineByRel.TryGetValue(rel, out var bas);

                if (loc is not null && rem is null && bas is not null)
                {
                    if (!IsLocalModified(loc, bas) && task.Direction is SyncDirection.Bidirectional or SyncDirection.DownloadOnly)
                        pendingLocalDeletes++;
                }
                else if (loc is null && rem is not null && !rem.IsDir && bas is not null)
                {
                    if (rem.ContentVersionFingerprint != bas.ContentVersion && task.Direction is SyncDirection.Bidirectional or SyncDirection.UploadOnly)
                        continue;
                    if (task.Direction is SyncDirection.Bidirectional or SyncDirection.UploadOnly)
                        pendingRemoteDeletes++;
                }
            }

            var totalDeletes = pendingLocalDeletes + pendingRemoteDeletes;
            var trackedCount = Math.Max(1, baselineByRel.Count);
            var ratio = (double)totalDeletes / trackedCount;
            var exceedsGuard = totalDeletes >= _settings.MassDeleteThresholdCount
                || (trackedCount >= 10 && ratio >= _settings.MassDeleteThresholdRatio && totalDeletes >= 5);

            if (exceedsGuard && !_approvedMassDeletes.ContainsKey(task.Id))
            {
                SetStatus(SyncEngineStatus.PausedMassDeleteGuard);
                var msg = $"触发大规模删除保护：拦截 {totalDeletes}/{trackedCount} 个待删文件，等待人工确认";
                await PersistTaskStatusAsync(task, msg, false, ct: ct);
                await Database.AppendAuditLogAsync(task.SiteId, "SyncSafety", "MassDeleteGuard", task.RemoteFolderPath, "blocked", msg, ct);
                return new(0, 0, 0, 0, 0, 0, true, false, DateTimeOffset.UtcNow);
            }
            _approvedMassDeletes.TryRemove(task.Id, out _);

            // 5. Execute planned sync actions with NTFS locked-file retry
            int uploaded = 0, downloaded = 0, delLocal = 0, delRemote = 0, conflicts = 0, errors = 0;
            string? lastErr = null;
            var sortedRels = allRels.OrderBy(r => r, StringComparer.OrdinalIgnoreCase).ToList();

            for (var idx = 0; idx < sortedRels.Count; idx++)
            {
                ct.ThrowIfCancellationRequested();
                var rel = sortedRels[idx];
                localFiles.TryGetValue(rel, out var loc);
                remoteEntries.TryGetValue(rel, out var rem);
                baselineByRel.TryGetValue(rel, out var bas);

                var fullRemotePath = OpenListPath.Join(task.RemoteFolderPath, rel);
                var localPath = WindowsNtfsPathGuard.ToExtendedPath(
                    Path.Combine(task.LocalFolderPath, rel.Replace('/', Path.DirectorySeparatorChar)));

                try
                {
                    if (loc is not null && rem is null && bas is null)
                    {
                        if (task.Direction == SyncDirection.DownloadOnly) continue;
                        EmitLiveProgress(task, $"正在上传 ({idx + 1}/{sortedRels.Count})：{Path.GetFileName(loc.FullPath)}");
                        await EnsureRemoteParentDirsAsync(client, fullRemotePath, task.RemoteFolderPath, ct);
                        var confirmed = await RetryOnFileLockAsync(() => client.UploadFileStreamAsync(
                            loc.FullPath, fullRemotePath, verifyChecksum: _settings.VerifyChecksumWhenSupported, ct: ct), ct);
                        await RecordSyncedStateAsync(task.SiteId, confirmed, loc.FullPath, ct);
                        uploaded++;
                    }
                    else if (loc is null && rem is not null && bas is null)
                    {
                        if (rem.IsDir || task.Direction is not (SyncDirection.Bidirectional or SyncDirection.DownloadOnly)) continue;
                        EmitLiveProgress(task, $"正在下载 ({idx + 1}/{sortedRels.Count})：{rem.Name}");
                        MarkSelfWrite(localPath);
                        var meta = await client.DownloadFileStreamAsync(rem.Path, localPath, verifyChecksum: _settings.VerifyChecksumWhenSupported, ct: ct);
                        MarkSelfWrite(localPath);
                        await RecordSyncedStateAsync(task.SiteId, meta, localPath, ct);
                        downloaded++;
                    }
                    else if (loc is not null && rem is not null && bas is not null)
                    {
                        if (rem.IsDir) continue;
                        var localChanged = IsLocalModified(loc, bas);
                        var remoteChanged = rem.ContentVersionFingerprint != bas.ContentVersion;

                        if (localChanged && remoteChanged)
                        {
                            EmitLiveProgress(task, $"处理并发冲突：{Path.GetFileName(loc.FullPath)}");
                            var conflictPath = ConflictResolver.PreserveLocalConflictCopy(loc.FullPath);
                            MarkSelfWrite(conflictPath);
                            if (task.Direction != SyncDirection.DownloadOnly)
                            {
                                var conflictRemote = OpenListPath.Join(OpenListPath.Parent(fullRemotePath), Path.GetFileName(conflictPath));
                                try { await client.UploadFileStreamAsync(conflictPath, conflictRemote, verifyChecksum: _settings.VerifyChecksumWhenSupported, ct: ct); } catch { }
                            }
                            MarkSelfWrite(loc.FullPath);
                            var meta = await client.DownloadFileStreamAsync(rem.Path, loc.FullPath, verifyChecksum: _settings.VerifyChecksumWhenSupported, ct: ct);
                            MarkSelfWrite(loc.FullPath);
                            await RecordSyncedStateAsync(task.SiteId, meta, loc.FullPath, ct);
                            await Database.SaveConflictAsync(new SyncConflictRecord
                            {
                                SiteId = task.SiteId,
                                OriginalPath = fullRemotePath,
                                ConflictCopyPath = conflictPath,
                                Reason = "本地与云端同时修改，已自动保留本地冲突副本"
                            }, ct);
                            conflicts++;
                        }
                        else if (localChanged && task.Direction != SyncDirection.DownloadOnly)
                        {
                            var confirmed = await RetryOnFileLockAsync(() => client.UploadFileStreamAsync(
                                loc.FullPath, fullRemotePath, verifyChecksum: _settings.VerifyChecksumWhenSupported, ct: ct), ct);
                            await RecordSyncedStateAsync(task.SiteId, confirmed, loc.FullPath, ct);
                            uploaded++;
                        }
                        else if (remoteChanged && task.Direction is not (SyncDirection.UploadOnly or SyncDirection.AutoBackup))
                        {
                            MarkSelfWrite(loc.FullPath);
                            var meta = await client.DownloadFileStreamAsync(rem.Path, loc.FullPath, verifyChecksum: _settings.VerifyChecksumWhenSupported, ct: ct);
                            MarkSelfWrite(loc.FullPath);
                            await RecordSyncedStateAsync(task.SiteId, meta, loc.FullPath, ct);
                            downloaded++;
                        }
                    }
                    else if (loc is not null && rem is not null && bas is null)
                    {
                        if (rem.IsDir) continue;
                        if (loc.Size == rem.Size)
                        {
                            if (rem.PreferredHash is { } h)
                            {
                                if (await ChecksumVerifier.VerifyAsync(loc.FullPath, h.Algorithm, h.Value, ct))
                                {
                                    await RecordSyncedStateAsync(task.SiteId, rem, loc.FullPath, ct);
                                    continue;
                                }
                            }
                            else
                            {
                                await RecordSyncedStateAsync(task.SiteId, rem, loc.FullPath, ct);
                                continue;
                            }
                        }
                        var conflictPath = ConflictResolver.PreserveLocalConflictCopy(loc.FullPath);
                        MarkSelfWrite(conflictPath);
                        MarkSelfWrite(loc.FullPath);
                        var meta = await client.DownloadFileStreamAsync(rem.Path, loc.FullPath, verifyChecksum: _settings.VerifyChecksumWhenSupported, ct: ct);
                        MarkSelfWrite(loc.FullPath);
                        await RecordSyncedStateAsync(task.SiteId, meta, loc.FullPath, ct);
                        await Database.SaveConflictAsync(new SyncConflictRecord
                        {
                            SiteId = task.SiteId,
                            OriginalPath = fullRemotePath,
                            ConflictCopyPath = conflictPath,
                            Reason = "首次关联同步时同名文件内容不一致，已保留本地冲突副本"
                        }, ct);
                        conflicts++;
                    }
                    else if (loc is not null && rem is null && bas is not null)
                    {
                        if (IsLocalModified(loc, bas) || task.Direction == SyncDirection.AutoBackup)
                        {
                            if (task.Direction != SyncDirection.DownloadOnly)
                            {
                                await EnsureRemoteParentDirsAsync(client, fullRemotePath, task.RemoteFolderPath, ct);
                                var confirmed = await RetryOnFileLockAsync(() => client.UploadFileStreamAsync(
                                    loc.FullPath, fullRemotePath, verifyChecksum: _settings.VerifyChecksumWhenSupported, ct: ct), ct);
                                await RecordSyncedStateAsync(task.SiteId, confirmed, loc.FullPath, ct);
                                uploaded++;
                            }
                        }
                        else if (task.Direction is SyncDirection.Bidirectional or SyncDirection.DownloadOnly)
                        {
                            MarkSelfWrite(loc.FullPath);
                            var archive = Path.Combine(Container.RootDirectory, "Recovered", task.Id.ToString(), Guid.NewGuid().ToString());
                            Directory.CreateDirectory(archive);
                            File.Move(loc.FullPath, Path.Combine(archive, Path.GetFileName(loc.FullPath)));
                            await Database.DeleteItemAsync(bas.Id, ct);
                            delLocal++;
                        }
                    }
                    else if (loc is null && rem is not null && bas is not null)
                    {
                        if (rem.IsDir || task.Direction == SyncDirection.AutoBackup) continue;
                        if (rem.ContentVersionFingerprint != bas.ContentVersion)
                        {
                            if (task.Direction is SyncDirection.Bidirectional or SyncDirection.DownloadOnly)
                            {
                                MarkSelfWrite(localPath);
                                var meta = await client.DownloadFileStreamAsync(rem.Path, localPath, verifyChecksum: _settings.VerifyChecksumWhenSupported, ct: ct);
                                MarkSelfWrite(localPath);
                                await RecordSyncedStateAsync(task.SiteId, meta, localPath, ct);
                                downloaded++;
                            }
                        }
                        else if (task.Direction is SyncDirection.Bidirectional or SyncDirection.UploadOnly)
                        {
                            await client.RemoveAsync(OpenListPath.Parent(rem.Path), [OpenListPath.Basename(rem.Path)], ct);
                            await Database.DeleteItemAsync(bas.Id, ct);
                            delRemote++;
                        }
                    }
                    else if (loc is null && rem is null && bas is not null)
                    {
                        await Database.DeleteItemAsync(bas.Id, ct);
                    }
                }
                catch (OpenListException ex) when (ex.IsAuthFailure)
                {
                    SetStatus(SyncEngineStatus.PausedAuthExpired);
                    await PersistTaskStatusAsync(task, "同步中断：站点认证已失效", false, ct: ct);
                    return new(uploaded, downloaded, delLocal, delRemote, conflicts, errors + 1, false, true, DateTimeOffset.UtcNow);
                }
                catch (Exception ex)
                {
                    errors++;
                    lastErr = ex.Message;
                    DiagnosticLogger.Shared.Error("SyncEngine", $"Failed syncing {rel}: {ex.Message}");
                }
            }

            var timeStr = DateTimeOffset.Now.ToString("HH:mm");
            var finalStatus = errors == 0
                ? (uploaded + downloaded + delLocal + delRemote + conflicts == 0
                    ? $"已是最新（共 {localFiles.Count} 个本地文件 · {timeStr}）"
                    : $"已同步（↑{uploaded} ↓{downloaded} 删除{delLocal + delRemote} 冲突{conflicts} · {timeStr}）")
                : $"部分失败（{errors} 个错误：{lastErr}）";

            await PersistTaskStatusAsync(task, finalStatus, false, DateTimeOffset.UtcNow, ct);
            if (uploaded + downloaded + delLocal + delRemote + conflicts > 0)
            {
                await Database.AppendAuditLogAsync(task.SiteId, "Sync", "CycleCompleted", task.RemoteFolderPath,
                    errors == 0 ? "success" : "partial", $"任务「{task.Name}」{finalStatus}", ct);
            }

            var unuploaded = await Database.FetchUnuploadedItemsAsync(task.SiteId, ct);
            SetStatus(errors > 0 || unuploaded.Count > 0 ? SyncEngineStatus.Error : SyncEngineStatus.Idle);

            return new(uploaded, downloaded, delLocal, delRemote, conflicts, errors, false, false, DateTimeOffset.UtcNow);
        }
        finally
        {
            _runningTasks.TryRemove(task.Id, out _);
            if (_pendingReruns.TryRemove(task.Id, out _))
            {
                var rerunId = task.Id;
                _ = Task.Run(async () =>
                {
                    await Task.Delay(400);
                    var all = await Database.FetchFolderSyncTasksAsync();
                    var latest = all.FirstOrDefault(t => t.Id == rerunId && t.Enabled);
                    if (latest is not null) try { await RunFolderSyncAsync(latest, false); } catch { }
                });
            }
        }
    }

    private sealed record LocalFileEntry(string FullPath, long Size, DateTimeOffset Modified);

    private static Dictionary<string, LocalFileEntry> CollectLocalTree(string localRoot, List<string> selective, List<string> ignores)
    {
        var result = new Dictionary<string, LocalFileEntry>(StringComparer.OrdinalIgnoreCase);
        var rootFull = Path.GetFullPath(localRoot).TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar);
        foreach (var file in Directory.EnumerateFiles(localRoot, "*", SearchOption.AllDirectories))
        {
            try
            {
                var full = Path.GetFullPath(file);
                if (!full.StartsWith(rootFull, StringComparison.OrdinalIgnoreCase)) continue;
                var rel = full[rootFull.Length..].TrimStart(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar).Replace('\\', '/');
                if (string.IsNullOrEmpty(rel)) continue;
                if (IgnoreRuleMatcher.ShouldIgnore(rel, ignores)) continue;
                if (!MatchesSelective(rel, selective)) continue;
                var fi = new FileInfo(file);
                result[rel] = new LocalFileEntry(file, fi.Length, new DateTimeOffset(fi.LastWriteTimeUtc, TimeSpan.Zero));
            }
            catch (Exception ex) { throw new IOException("本地扫描不完整，拒绝传播删除", ex); }
        }
        return result;
    }

    private static async Task<Dictionary<string, RemoteFileItem>> CollectRemoteTreeAsync(
        OpenListClient client, string remoteRoot, List<string> selective, List<string> ignores, bool refresh, CancellationToken ct)
    {
        var result = new Dictionary<string, RemoteFileItem>(StringComparer.OrdinalIgnoreCase);
        var queue = new Queue<string>();
        queue.Enqueue(OpenListPath.Normalize(remoteRoot));

        while (queue.Count > 0)
        {
            var dir = queue.Dequeue();
            var listing = await client.ListAllEntriesAsync(dir, refresh: refresh, ct: ct);
            if (listing.Items.Count != listing.Total ||
                listing.Items.Select(i => i.Name).Distinct(StringComparer.OrdinalIgnoreCase).Count() != listing.Items.Count)
                throw new IOException("远程目录分页缺失或文件名冲突，已中止同步");
            foreach (var item in listing.Items)
            {
                var rel = OpenListPath.RelativePath(item.Path, remoteRoot);
                if (rel is null || IgnoreRuleMatcher.ShouldIgnore(rel, ignores)) continue;
                if (item.IsDir) queue.Enqueue(item.Path);
                else if (MatchesSelective(rel, selective)) result[rel] = item;
            }
        }
        return result;
    }

    private static async Task EnsureRemoteDirectoryChainAsync(OpenListClient client, string remoteDir, CancellationToken ct)
    {
        var norm = OpenListPath.Normalize(remoteDir);
        if (norm == "/") return;
        var current = "";
        foreach (var part in norm.Split('/', StringSplitOptions.RemoveEmptyEntries))
        {
            current += "/" + part;
            try { _ = await client.GetItemAsync(current, ct: ct); continue; } catch { }
            try { await client.MkdirAsync(current, ct); }
            catch (OpenListException ex) when (ex.Kind == OpenListErrorKind.AlreadyExists) { }
            catch { _ = await client.GetItemAsync(current, ct: ct); }
        }
    }

    private static async Task EnsureRemoteParentDirsAsync(OpenListClient client, string remotePath, string root, CancellationToken ct)
    {
        var parent = OpenListPath.Parent(remotePath);
        var normRoot = OpenListPath.Normalize(root);
        if (parent == normRoot || !parent.StartsWith(normRoot, StringComparison.Ordinal)) return;
        var suffix = parent[normRoot.Length..].Trim('/');
        var current = normRoot;
        foreach (var part in suffix.Split('/', StringSplitOptions.RemoveEmptyEntries))
        {
            current = OpenListPath.Join(current, part);
            try { await client.MkdirAsync(current, ct); }
            catch (OpenListException ex) when (ex.Kind == OpenListErrorKind.AlreadyExists) { }
            catch { _ = await client.GetItemAsync(current, ct: ct); }
        }
    }

    private async Task RecordSyncedStateAsync(Guid siteId, RemoteFileItem remote, string localPath, CancellationToken ct)
    {
        var fi = new FileInfo(localPath);
        var existing = await Database.FetchItemAsync(siteId, remote.Path, ct);
        var gen = await Database.NextGenerationAsync(siteId, ct: ct);
        var rec = new IndexedFileRecord
        {
            Id = existing?.Id ?? Guid.NewGuid().ToString(),
            SiteId = siteId,
            RemotePath = remote.Path,
            ParentId = existing?.ParentId ?? "folder_sync",
            Name = remote.Name,
            IsDir = remote.IsDir,
            Size = remote.Size,
            RemoteModified = remote.Modified,
            LocalModified = new DateTimeOffset(fi.LastWriteTimeUtc, TimeSpan.Zero),
            ContentVersion = remote.ContentVersionFingerprint,
            MetadataVersion = gen.ToString(),
            HashAlgorithm = remote.PreferredHash?.Algorithm,
            HashValue = remote.PreferredHash?.Value,
            Provider = remote.Provider,
            CanWrite = remote.CanWrite,
            SyncState = SyncItemState.Synced,
            IsPinnedOffline = true,
            LocalCachePath = localPath,
            LastSyncedAt = DateTimeOffset.UtcNow,
            Generation = gen
        };
        await Database.UpsertItemAsync(rec, ct);
    }

    private static async Task<T> RetryOnFileLockAsync<T>(Func<Task<T>> action, CancellationToken ct)
    {
        for (var attempt = 0; attempt < 4; attempt++)
        {
            try { return await action(); }
            catch (IOException) when (attempt < 3)
            {
                await Task.Delay(350 * (attempt + 1), ct);
            }
        }
        return await action();
    }

    private static bool IsLocalModified(LocalFileEntry loc, IndexedFileRecord baseline)
    {
        if (loc.Size != baseline.Size) return true;
        if (!baseline.LocalModified.HasValue) return true;
        return Math.Abs((loc.Modified - baseline.LocalModified.Value).TotalSeconds) > 1.5;
    }

    private static bool MatchesSelective(string rel, List<string> selective)
    {
        if (selective.Count == 0) return true;
        foreach (var raw in selective)
        {
            var clean = raw.Trim().Trim('/');
            if (string.IsNullOrEmpty(clean)) return true;
            if (rel.Equals(clean, StringComparison.OrdinalIgnoreCase)
                || rel.StartsWith(clean + "/", StringComparison.OrdinalIgnoreCase))
                return true;
        }
        return false;
    }

    private async Task PersistTaskStatusAsync(FolderSyncTask task, string statusText, bool isRunning, DateTimeOffset? syncedAt = null, CancellationToken ct = default)
    {
        task.LastStatus = statusText;
        if (syncedAt.HasValue) task.LastSyncAt = syncedAt;
        await Database.SaveFolderSyncTaskAsync(task, ct);
        TaskUpdated?.Invoke(task, isRunning);
    }

    private void EmitLiveProgress(FolderSyncTask task, string text)
    {
        task.LastStatus = text;
        TaskUpdated?.Invoke(task, true);
    }

    private void MarkSelfWrite(string localPath)
        => _recentSelfWrites[Path.GetFullPath(localPath)] = DateTimeOffset.UtcNow;

    private void PruneSelfWrites()
    {
        var now = DateTimeOffset.UtcNow;
        foreach (var kv in _recentSelfWrites)
            if ((now - kv.Value).TotalSeconds > 5.0)
                _recentSelfWrites.TryRemove(kv.Key, out _);
    }

    private void SetStatus(SyncEngineStatus next)
    {
        _status = next;
        StatusChanged?.Invoke(next);
    }

    private static SyncCycleSummary EmptySummary() => new(0, 0, 0, 0, 0, 0, false, false, DateTimeOffset.UtcNow);
}
