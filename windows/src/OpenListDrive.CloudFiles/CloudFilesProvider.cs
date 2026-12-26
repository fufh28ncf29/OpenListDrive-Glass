using System.Buffers;
using System.Collections.Concurrent;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading.Channels;
using Microsoft.Win32.SafeHandles;
using OpenListDrive.Core.Logging;
using OpenListDrive.Core.Models;
using OpenListDrive.Core.Paths;
using OpenListDrive.Core.Rules;
using OpenListDrive.Core.Storage;
using OpenListDrive.SDK;

namespace OpenListDrive.CloudFiles;

/// <summary>
/// Live Windows Cloud Files API (CFAPI) Sync Provider handling real Explorer callbacks:
/// - `FETCH_PLACEHOLDERS`: Directly transfers placeholder array via `CfExecute(TRANSFER_PLACEHOLDERS)` with
///   `DISABLE_ON_DEMAND_POPULATION` and exact `ParamSize = 40` (zero `cldflt.sys` re-entrancy deadlock or 0x80070781!)
/// - `FETCH_DATA`: On-demand streaming hydration from OpenList with live Explorer progress (`CfReportProviderProgress`)
/// - `NOTIFY_FILE_CLOSE_COMPLETION` + `FileSystemWatcher`: Auto-uploads BOTH edits to existing placeholders AND
///   brand-new files/folders copied/dragged into the sync root, then marks them `IN_SYNC`!
/// - `NOTIFY_DELETE` / `NOTIFY_RENAME`: Propagates Explorer file operations cleanly with exact `ParamSize = 16`.
/// </summary>
public sealed class CloudFilesProvider : IDisposable
{
    private readonly MetadataDatabase _db;
    private readonly Func<Guid, OpenListClient?> _clientResolver;
    private readonly ConcurrentDictionary<Guid, ActiveConnection> _connections = new();
    private readonly ConcurrentDictionary<string, byte> _inFlightUploads = new(StringComparer.OrdinalIgnoreCase);
    private readonly ConcurrentDictionary<string, DateTimeOffset> _recentUploadEnqueues = new(StringComparer.OrdinalIgnoreCase);
    private readonly ConcurrentDictionary<string, byte> _inFlightHydrations = new(StringComparer.OrdinalIgnoreCase);
    private readonly ConcurrentDictionary<string, DateTimeOffset> _recentHydrationCooldowns = new(StringComparer.OrdinalIgnoreCase);
    private readonly ConcurrentDictionary<string, byte> _released = new(StringComparer.OrdinalIgnoreCase);
    private readonly ConcurrentDictionary<string, byte> _inFlightDehydrations = new(StringComparer.OrdinalIgnoreCase);
    private readonly ConcurrentDictionary<long, CancellationTokenSource> _activeFetchCts = new();
    private readonly ConcurrentDictionary<long, PendingRenameInfo> _pendingRenameIdentities = new();
    private readonly SemaphoreSlim _hydrationSemaphore = new(3, 3);

    private sealed record PendingRenameInfo(
        Guid SiteId,
        string OldRemotePath,
        string NewRemotePath,
        string TargetLocalPath,
        bool IsDirectory);

    // Keep delegates pinned for the lifetime of the provider so GC never collects native callback thunks!
    private readonly CfApiNative.CF_CALLBACK _fetchDataDelegate;
    private readonly CfApiNative.CF_CALLBACK _cancelFetchDataDelegate;
    private readonly CfApiNative.CF_CALLBACK _fetchPlaceholdersDelegate;
    private readonly CfApiNative.CF_CALLBACK _dehydrated;
    private readonly CfApiNative.CF_CALLBACK _notifyCloseDelegate;
    private readonly CfApiNative.CF_CALLBACK _notifyDeleteDelegate;
    private readonly CfApiNative.CF_CALLBACK _notifyRenameDelegate;
    private readonly CfApiNative.CF_CALLBACK _notifyRenameCompletionDelegate;

    public event Action<string>? ActivityOccurred;
    public event Action<CloudActivityEvent>? ActivityRecorded;
    public event Action<Guid, string>? RemoteDirectoryInvalidated;

    /// <summary>
    /// Hooks wired by AppCoordinator to route ALL CFAPI uploads & on-demand hydrations into the unified TransferEngine Task Center!
    /// </summary>
    public Func<string, Guid, string, TransferOrigin, string?, Func<RemoteFileItem?, Task>?, Task>? EnqueueUploadTaskAsync { get; set; }
    public Func<Guid, string, bool>? IsRemoteUploadActive { get; set; }
    public Func<string, Task>? CancelUploadsForLocalPathAsync { get; set; }
    public Func<TransferKind, TransferOrigin, string?, string, Guid?, string, Guid?, string, long, Guid>? BeginTrackedTransfer { get; set; }
    public Action<Guid, long, long, double>? UpdateTrackedTransfer { get; set; }
    public Func<Guid, bool, string?, Task>? CompleteTrackedTransferAsync { get; set; }

    private sealed class ActiveConnection
    {
        public required CloudSyncRootConfig Config { get; init; }
        public required long ConnectionKey { get; init; }
        public required GCHandle ContextHandle { get; init; }
        public FileSystemWatcher? Watcher { get; init; }
        public CancellationTokenSource? ScannerCts { get; init; }
    }

    public CloudFilesProvider(MetadataDatabase db, Func<Guid, OpenListClient?> clientResolver)
    {
        _db = db;
        _clientResolver = clientResolver;

        _fetchDataDelegate = OnFetchData;
        _cancelFetchDataDelegate = OnCancelFetchData;
        _fetchPlaceholdersDelegate = OnFetchPlaceholders;
        _notifyCloseDelegate = OnFileCloseCompletion;
        _dehydrated = OnDehydrated;
        _notifyDeleteDelegate = OnNotifyDelete;
        _notifyRenameDelegate = OnNotifyRename;
        _notifyRenameCompletionDelegate = OnNotifyRenameCompletion;
    }

    public bool IsConnected(Guid syncRootId) => _connections.ContainsKey(syncRootId);
    public IReadOnlyCollection<Guid> ConnectedRootIds => _connections.Keys.ToList();

    public void ConnectSyncRoot(CloudSyncRootConfig config)
    {
        if (!OperatingSystem.IsWindows())
            throw new PlatformNotSupportedException("Cloud Files API 仅在 Windows 10/11 上可用");

        DisconnectSyncRoot(config.Id);
        Directory.CreateDirectory(config.LocalRootPath);

        var handle = GCHandle.Alloc(config);
        var callbacks = new[]
        {
            new CfApiNative.CF_CALLBACK_REGISTRATION { Type = CfApiNative.CF_CALLBACK_TYPE.FETCH_DATA, Callback = Marshal.GetFunctionPointerForDelegate(_fetchDataDelegate) },
            new CfApiNative.CF_CALLBACK_REGISTRATION { Type = CfApiNative.CF_CALLBACK_TYPE.CANCEL_FETCH_DATA, Callback = Marshal.GetFunctionPointerForDelegate(_cancelFetchDataDelegate) },
            new CfApiNative.CF_CALLBACK_REGISTRATION { Type = CfApiNative.CF_CALLBACK_TYPE.FETCH_PLACEHOLDERS, Callback = Marshal.GetFunctionPointerForDelegate(_fetchPlaceholdersDelegate) },
            new CfApiNative.CF_CALLBACK_REGISTRATION { Type = CfApiNative.CF_CALLBACK_TYPE.NOTIFY_DEHYDRATE_COMPLETION, Callback = Marshal.GetFunctionPointerForDelegate(_dehydrated) },
            new CfApiNative.CF_CALLBACK_REGISTRATION { Type = CfApiNative.CF_CALLBACK_TYPE.NOTIFY_FILE_CLOSE_COMPLETION, Callback = Marshal.GetFunctionPointerForDelegate(_notifyCloseDelegate) },
            new CfApiNative.CF_CALLBACK_REGISTRATION { Type = CfApiNative.CF_CALLBACK_TYPE.NOTIFY_DELETE, Callback = Marshal.GetFunctionPointerForDelegate(_notifyDeleteDelegate) },
            new CfApiNative.CF_CALLBACK_REGISTRATION { Type = CfApiNative.CF_CALLBACK_TYPE.NOTIFY_RENAME, Callback = Marshal.GetFunctionPointerForDelegate(_notifyRenameDelegate) },
            new CfApiNative.CF_CALLBACK_REGISTRATION { Type = CfApiNative.CF_CALLBACK_TYPE.NOTIFY_RENAME_COMPLETION, Callback = Marshal.GetFunctionPointerForDelegate(_notifyRenameCompletionDelegate) },
            new CfApiNative.CF_CALLBACK_REGISTRATION { Type = CfApiNative.CF_CALLBACK_TYPE.NONE, Callback = IntPtr.Zero }
        };

        var hr = CfApiNative.CfConnectSyncRoot(
            config.LocalRootPath,
            callbacks,
            GCHandle.ToIntPtr(handle),
            CfApiNative.CF_CONNECT_FLAGS.REQUIRE_PROCESS_INFO
                | CfApiNative.CF_CONNECT_FLAGS.REQUIRE_FULL_FILE_PATH
                | CfApiNative.CF_CONNECT_FLAGS.BLOCK_SELF_IMPLICIT_HYDRATION,
            out var key);

        if (hr != CfApiNative.S_OK)
        {
            handle.Free();
            Marshal.ThrowExceptionForHR(hr);
        }

        // 1. Instant detection via FileSystemWatcher (512KB buffer + Created/Changed/Renamed + Error auto-scan)
        FileSystemWatcher? watcher = null;
        try
        {
            watcher = new FileSystemWatcher(config.LocalRootPath)
            {
                IncludeSubdirectories = true,
                NotifyFilter = NotifyFilters.FileName | NotifyFilters.DirectoryName | NotifyFilters.LastWrite | NotifyFilters.Size | NotifyFilters.Attributes,
                InternalBufferSize = 512 * 1024,
                EnableRaisingEvents = true
            };
            watcher.Created += (_, e) => ScheduleNewLocalItemUpload(config, e.FullPath);
            watcher.Changed += (_, e) => HandleLocalItemChanged(config, e.FullPath);
            watcher.Renamed += (sender, e) =>
            {
                _recentUploadEnqueues.TryRemove(e.OldFullPath, out _);
                if (CancelUploadsForLocalPathAsync is not null)
                    _ = Task.Run(() => CancelUploadsForLocalPathAsync(e.OldFullPath));
                ScheduleNewLocalItemUpload(config, e.FullPath);
            };
            watcher.Deleted += (sender, e) =>
            {
                _recentUploadEnqueues.TryRemove(e.FullPath, out _);
                if (CancelUploadsForLocalPathAsync is not null)
                    _ = Task.Run(() => CancelUploadsForLocalPathAsync(e.FullPath));
            };
            watcher.Error += (_, e) =>
            {
                DiagnosticLogger.Shared.Warn("CloudFiles", $"FileSystemWatcher overflow/error for '{config.LocalRootPath}': {e.GetException().Message}; running reconciliation scan.");
                _ = Task.Run(() => ScanDirtyLocalItems(config));
            };
        }
        catch (Exception ex)
        {
            DiagnosticLogger.Shared.Warn("CloudFiles", $"Watcher init skipped for {config.LocalRootPath}: {ex.Message}");
        }

        // 2. Periodic non-hydrating reconciliation scanner (every 4s) so NO dropped file/software/folder can EVER be missed
        //    even on same-volume NTFS moves, FSW buffer overflow during 981-placeholder bursts, or pre-existing local files!
        var scannerCts = new CancellationTokenSource();
        StartDirtyScannerLoop(config, scannerCts.Token);

        _connections[config.Id] = new ActiveConnection
        {
            Config = config,
            ConnectionKey = key,
            ContextHandle = handle,
            Watcher = watcher,
            ScannerCts = scannerCts
        };
        DiagnosticLogger.Shared.Info("CloudFiles", $"Connected CFAPI provider for '{config.DisplayName}' at '{config.LocalRootPath}' (key={key})");
    }

    public void DisconnectSyncRoot(Guid syncRootId)
    {
        if (_connections.TryRemove(syncRootId, out var conn))
        {
            try { conn.ScannerCts?.Cancel(); conn.ScannerCts?.Dispose(); } catch { }
            try { conn.Watcher?.Dispose(); } catch { }
            try { _ = CfApiNative.CfDisconnectSyncRoot(conn.ConnectionKey); } catch { }
            if (conn.ContextHandle.IsAllocated) conn.ContextHandle.Free();
        }
    }

    private void StartDirtyScannerLoop(CloudSyncRootConfig config, CancellationToken ct)
    {
        _ = Task.Run(async () =>
        {
            try
            {
                await Task.Delay(2000, ct);
                while (!ct.IsCancellationRequested)
                {
                    try { ScanDirtyLocalItems(config); }
                    catch (Exception ex) { DiagnosticLogger.Shared.Warn("CloudFiles", $"Dirty scanner warning: {ex.Message}"); }
                    await Task.Delay(4000, ct);
                }
            }
            catch (OperationCanceledException) { }
        }, ct);
    }

    /// <summary>
    /// Fast, ZERO-hydration Win32 directory walk using `FindFirstFileW` / `FindNextFileW`.
    /// NEVER opens or triggers `FETCH_PLACEHOLDERS` / `FETCH_DATA` on cloud-only directories or files!
    /// Detects every brand-new normal file/folder or modified (NOT_IN_SYNC) local placeholder and enqueues it for upload.
    /// </summary>
    private void ScanDirtyLocalItems(CloudSyncRootConfig config)
    {
        if (!OperatingSystem.IsWindows() || !Directory.Exists(config.LocalRootPath)) return;
        var rootFull = Path.GetFullPath(config.LocalRootPath).TrimEnd('\\');
        var queue = new Queue<string>();
        queue.Enqueue(rootFull);

        var visitedDirs = 0;
        while (queue.Count > 0 && visitedDirs < 4000)
        {
            var currentDir = queue.Dequeue();
            visitedDirs++;

            var searchPattern = currentDir + @"\*";
            var handle = CfApiNative.FindFirstFileW(searchPattern, out var data);
            if (handle == CfApiNative.INVALID_HANDLE_VALUE) continue;
            try
            {
                do
                {
                    var name = data.cFileName;
                    if (string.IsNullOrEmpty(name) || name == "." || name == "..") continue;

                    var fullPath = Path.Combine(currentDir, name);
                    var rel = fullPath[rootFull.Length..].TrimStart('\\').Replace('\\', '/');
                    if (IgnoreRuleMatcher.ShouldIgnore(rel, IgnoreRuleMatcher.DefaultPatterns)) continue;

                    var attrs = data.dwFileAttributes;
                    var isDir = (attrs & CfApiNative.FILE_ATTRIBUTE_DIRECTORY) != 0;
                    var isPinned = (attrs & CfApiNative.FILE_ATTRIBUTE_PINNED) != 0;
                    var isUnpinned = (attrs & CfApiNative.FILE_ATTRIBUTE_UNPINNED) != 0;
                    if (isPinned) _released.TryRemove(fullPath, out _);
                    var isCloudOnlyAttr = (attrs & (CfApiNative.FILE_ATTRIBUTE_RECALL_ON_DATA_ACCESS | CfApiNative.FILE_ATTRIBUTE_RECALL_ON_OPEN | CfApiNative.FILE_ATTRIBUTE_OFFLINE)) != 0;
                    var state = CfApiNative.GetPlaceholderStateSafe(attrs, data.dwReserved0);
                    var isPlaceholder = (state & CfApiNative.CF_PLACEHOLDER_STATE.PLACEHOLDER) != 0;
                    var isPartial = (state & CfApiNative.CF_PLACEHOLDER_STATE.PARTIAL) != 0;
                    var isInSync = (state & CfApiNative.CF_PLACEHOLDER_STATE.IN_SYNC) != 0;

                    if (isDir)
                    {
                        if (!isPlaceholder)
                        {
                            // Brand-new local folder dragged/created by the user!
                            ScheduleNewLocalItemUpload(config, fullPath);
                            queue.Enqueue(fullPath);
                        }
                        else if (isPinned && (isPartial || isCloudOnlyAttr))
                        {
                            // User chose "始终在此设备上保留" on an unpopulated cloud folder -> populate & hydrate recursively!
                            SchedulePinnedFolderHydration(config, fullPath);
                        }
                        else if (isUnpinned && !isPinned && isPlaceholder && !isPartial && !isCloudOnlyAttr)
                        {
                            // User chose "释放空间" on a folder -> dehydrate all hydrated in-sync files inside without triggering FETCH_PLACEHOLDERS!
                            ScheduleUnpinnedFolderDehydration(config, fullPath);
                            queue.Enqueue(fullPath);
                        }
                        else if (!isPartial && !isCloudOnlyAttr)
                        {
                            // Already locally populated cloud folder -> safe to scan inside WITHOUT triggering FETCH_PLACEHOLDERS!
                            queue.Enqueue(fullPath);
                        }
                    }
                    else
                    {
                        if (isPinned && isPlaceholder && (isCloudOnlyAttr || isPartial))
                        {
                            // User chose "始终在此设备上保留" (Always keep on this device) -> explicitly hydrate!
                            SchedulePinnedFileHydration(config, fullPath);
                            continue;
                        }
                        if (isUnpinned && !isPinned && isPlaceholder && isInSync)
                        {
                            // User chose "释放空间" (Free up space) -> safely dehydrate in-sync file!
                            if (!isPartial || !_released.ContainsKey(fullPath)) ScheduleUnpinnedDehydration(config, fullPath);
                            continue;
                        }
                        if (isCloudOnlyAttr || isPartial) continue; // Unpinned cloud-only placeholder -> NEVER touch!
                        if (!isPlaceholder || !isInSync)
                        {
                            // Normal dragged-in file OR locally modified placeholder -> MUST upload!
                            ScheduleNewLocalItemUpload(config, fullPath);
                        }
                    }
                }
                while (CfApiNative.FindNextFileW(handle, out data));
            }
            finally
            {
                CfApiNative.FindClose(handle);
            }
        }
    }

    public void Dispose()
    {
        foreach (var id in _connections.Keys.ToList())
            DisconnectSyncRoot(id);
        foreach (var kv in _activeFetchCts)
        {
            try { kv.Value.Cancel(); } catch { }
        }
        _activeFetchCts.Clear();
        _hydrationSemaphore.Dispose();
    }

    /// <summary>
    /// Handles `FileSystemWatcher.Changed` (including `NotifyFilters.Attributes`):
    /// - Detects Explorer's "始终在此设备上保留" (`FILE_ATTRIBUTE_PINNED`) on files &amp; folders and triggers explicit hydration.
    /// - Detects Explorer's "释放空间" (`FILE_ATTRIBUTE_UNPINNED`) on in-sync hydrated files and safely dehydrates them.
    /// - Routes genuine local edits / newly created files into the upload pipeline.
    /// </summary>
    private void HandleLocalItemChanged(CloudSyncRootConfig config, string fullLocalPath)
    {
        if (string.IsNullOrWhiteSpace(fullLocalPath)) return;
        if (!CfApiNative.TryGetPlaceholderInfo(fullLocalPath, out var attrs, out var state))
            return;

        var isDir = (attrs & CfApiNative.FILE_ATTRIBUTE_DIRECTORY) != 0;
        var isPinned = (attrs & CfApiNative.FILE_ATTRIBUTE_PINNED) != 0;
        var isUnpinned = (attrs & CfApiNative.FILE_ATTRIBUTE_UNPINNED) != 0;
        var isCloudOnlyAttr = (attrs & (CfApiNative.FILE_ATTRIBUTE_RECALL_ON_DATA_ACCESS | CfApiNative.FILE_ATTRIBUTE_RECALL_ON_OPEN | CfApiNative.FILE_ATTRIBUTE_OFFLINE)) != 0;
        var isPlaceholder = (state & CfApiNative.CF_PLACEHOLDER_STATE.PLACEHOLDER) != 0;
        var isPartial = (state & CfApiNative.CF_PLACEHOLDER_STATE.PARTIAL) != 0;
        var isInSync = (state & CfApiNative.CF_PLACEHOLDER_STATE.IN_SYNC) != 0;

        if (isDir)
        {
            if (isPinned && isPlaceholder)
            {
                SchedulePinnedFolderHydration(config, fullLocalPath);
                return;
            }
            if (isUnpinned && !isPinned && isPlaceholder)
            {
                ScheduleUnpinnedFolderDehydration(config, fullLocalPath);
                return;
            }
            if (!isPlaceholder)
                ScheduleNewLocalItemUpload(config, fullLocalPath);
            return;
        }

        if (isPinned) _released.TryRemove(fullLocalPath, out _);
        if (isPinned && isPlaceholder && (isCloudOnlyAttr || isPartial))
        {
            SchedulePinnedFileHydration(config, fullLocalPath);
            return;
        }

        if (isUnpinned && !isPinned && isPlaceholder && isInSync)
        {
            ScheduleUnpinnedDehydration(config, fullLocalPath);
            return;
        }

        if (isCloudOnlyAttr || isPartial)
            return;

        if (!isPlaceholder || !isInSync)
            ScheduleNewLocalItemUpload(config, fullLocalPath);
    }

    private void SchedulePinnedFileHydration(CloudSyncRootConfig config, string fullLocalPath)
    {
        if (_recentHydrationCooldowns.TryGetValue(fullLocalPath, out var lastAt)
            && (DateTimeOffset.UtcNow - lastAt).TotalSeconds < 20)
            return;
        if (!_inFlightHydrations.TryAdd(fullLocalPath, 1))
            return;

        _ = Task.Run(async () =>
        {
            var acquired = false;
            try
            {
                await _hydrationSemaphore.WaitAsync();
                acquired = true;

                // Re-check placeholder state right before hydrating (user may have unpinned/deleted while queued)
                if (!CfApiNative.TryGetPlaceholderInfo(fullLocalPath, out var attrs, out var state))
                    return;
                var isPinned = (attrs & CfApiNative.FILE_ATTRIBUTE_PINNED) != 0;
                var needsHydration = (attrs & (CfApiNative.FILE_ATTRIBUTE_RECALL_ON_DATA_ACCESS | CfApiNative.FILE_ATTRIBUTE_OFFLINE)) != 0
                    || (state & CfApiNative.CF_PLACEHOLDER_STATE.PARTIAL) != 0;
                if (!isPinned || !needsHydration)
                    return;

                DiagnosticLogger.Shared.Info("CloudFiles", $"Pin-triggered hydration starting for '{fullLocalPath}'");
                ActivityRecorded?.Invoke(new CloudActivityEvent(
                    DateTimeOffset.Now,
                    TransferOrigin.CloudFilesApi,
                    "始终保留离线下载",
                    Path.GetFileName(fullLocalPath)));

                using var handle = OpenPlaceholderHandle(fullLocalPath, includeWriteData: false);
                if (handle.IsInvalid)
                {
                    var err = Marshal.GetLastWin32Error();
                    DiagnosticLogger.Shared.Warn("CloudFiles", $"OpenPlaceholderHandle failed for pinned file '{fullLocalPath}' (Win32={err})");
                    _recentHydrationCooldowns[fullLocalPath] = DateTimeOffset.UtcNow;
                    return;
                }

                var hr = CfApiNative.CfHydratePlaceholder(handle.DangerousGetHandle(), 0, -1, 0, IntPtr.Zero);
                if (hr == CfApiNative.S_OK)
                {
                    DiagnosticLogger.Shared.Info("CloudFiles", $"Pin-triggered hydration completed for '{fullLocalPath}'");
                }
                else if (hr is CfApiNative.HRESULT_CLOUD_FILE_REQUEST_CANCELED or CfApiNative.HRESULT_CLOUD_FILE_REQUEST_ABORTED)
                {
                    DiagnosticLogger.Shared.Info("CloudFiles", $"Pin-triggered hydration canceled for '{fullLocalPath}' (HR=0x{hr:X8})");
                    _recentHydrationCooldowns[fullLocalPath] = DateTimeOffset.UtcNow;
                }
                else
                {
                    DiagnosticLogger.Shared.Warn("CloudFiles", $"CfHydratePlaceholder failed for '{fullLocalPath}' (HR=0x{hr:X8})");
                    _recentHydrationCooldowns[fullLocalPath] = DateTimeOffset.UtcNow;
                }
            }
            catch (ObjectDisposedException) { }
            catch (Exception ex)
            {
                DiagnosticLogger.Shared.Warn("CloudFiles", $"Pinned hydration exception for '{fullLocalPath}': {ex.Message}");
                _recentHydrationCooldowns[fullLocalPath] = DateTimeOffset.UtcNow;
            }
            finally
            {
                if (acquired)
                {
                    try { _hydrationSemaphore.Release(); } catch { }
                }
                _inFlightHydrations.TryRemove(fullLocalPath, out _);
            }
        });
    }

    private void SchedulePinnedFolderHydration(CloudSyncRootConfig config, string folderLocalPath)
    {
        var key = "DIR::" + folderLocalPath;
        if (_recentHydrationCooldowns.TryGetValue(key, out var lastAt)
            && (DateTimeOffset.UtcNow - lastAt).TotalSeconds < 10)
            return;
        if (!_inFlightHydrations.TryAdd(key, 1))
            return;

        _ = Task.Run(() =>
        {
            try
            {
                var stack = new Stack<string>();
                stack.Push(folderLocalPath);
                var visited = 0;
                while (stack.Count > 0 && visited < 2000)
                {
                    var dir = stack.Pop();
                    visited++;
                    if (!Directory.Exists(dir)) continue;

                    // Enumerating triggers FETCH_PLACEHOLDERS on unpopulated cloud folders so children materialize
                    IEnumerable<string> entries;
                    try { entries = Directory.EnumerateFileSystemEntries(dir); }
                    catch (Exception ex)
                    {
                        DiagnosticLogger.Shared.Warn("CloudFiles", $"Failed enumerating pinned folder '{dir}': {ex.Message}");
                        continue;
                    }

                    foreach (var entry in entries)
                    {
                        if (!CfApiNative.TryGetPlaceholderInfo(entry, out var attrs, out var state))
                            continue;
                        var isDir = (attrs & CfApiNative.FILE_ATTRIBUTE_DIRECTORY) != 0;
                        var isPlaceholder = (state & CfApiNative.CF_PLACEHOLDER_STATE.PLACEHOLDER) != 0;
                        if (!isPlaceholder) continue;

                        // Ensure newly populated children inherit PINNED state
                        if ((attrs & CfApiNative.FILE_ATTRIBUTE_PINNED) == 0 && (attrs & CfApiNative.FILE_ATTRIBUTE_UNPINNED) == 0)
                        {
                            try
                            {
                                using var h = isDir
                                    ? CfApiNative.OpenDirectoryHandle(entry)
                                    : OpenPlaceholderHandle(entry, includeWriteData: false);
                                if (!h.IsInvalid)
                                    _ = CfApiNative.CfSetPinState(h.DangerousGetHandle(), CfApiNative.CF_PIN_STATE.PINNED, CfApiNative.CF_SET_PIN_FLAGS.NONE, IntPtr.Zero);
                            }
                            catch { }
                        }

                        if (isDir)
                        {
                            stack.Push(entry);
                        }
                        else
                        {
                            var needsHydration = (attrs & (CfApiNative.FILE_ATTRIBUTE_RECALL_ON_DATA_ACCESS | CfApiNative.FILE_ATTRIBUTE_OFFLINE)) != 0
                                || (state & CfApiNative.CF_PLACEHOLDER_STATE.PARTIAL) != 0;
                            if (needsHydration)
                                SchedulePinnedFileHydration(config, entry);
                        }
                    }
                }
            }
            catch (Exception ex)
            {
                DiagnosticLogger.Shared.Warn("CloudFiles", $"Pinned folder hydration error for '{folderLocalPath}': {ex.Message}");
            }
            finally
            {
                _recentHydrationCooldowns[key] = DateTimeOffset.UtcNow;
                _inFlightHydrations.TryRemove(key, out _);
            }
        });
    }

    private void OnDehydrated(in CfApiNative.CF_CALLBACK_INFO info, in CfApiNative.CF_CALLBACK_PARAMETERS parameters)
    {
        // The callback can arrive while Explorer still has the file open. Recheck off the callback thread.
        if (TryResolveContext(info, out var config, out var path, out _) && !_released.ContainsKey(path))
            ScheduleUnpinnedDehydration(config, path);
    }

    private void ScheduleUnpinnedDehydration(CloudSyncRootConfig config, string path)
    {
        if (!_inFlightDehydrations.TryAdd(path, 1)) return;
        _ = Task.Run(async () =>
        {
            try { await ReleaseFileAsync(config, path, false); }
            catch (Exception ex)
            {
                DiagnosticLogger.Shared.Warn("CloudFiles", $"释放空间未完成：{Path.GetFileName(path)} (0x{ex.HResult:X8}) {ex.Message}");
            }
            finally { _inFlightDehydrations.TryRemove(path, out _); }
        });
    }

    private void ScheduleUnpinnedFolderDehydration(CloudSyncRootConfig config, string folderLocalPath)
    {
        var key = "DEHYDRATE_DIR::" + folderLocalPath;
        if (!_inFlightDehydrations.TryAdd(key, 1)) return;
        _ = Task.Run(async () =>
        {
            try
            {
                var stack = new Stack<string>();
                stack.Push(folderLocalPath);
                int visited = 0;
                while (stack.Count > 0 && visited < 2000)
                {
                    var dir = stack.Pop();
                    visited++;
                    var handle = CfApiNative.FindFirstFileW(dir.TrimEnd('\\') + @"\*", out var data);
                    if (handle == CfApiNative.INVALID_HANDLE_VALUE) continue;
                    var childDirs = new List<string>();
                    var childFiles = new List<string>();
                    try
                    {
                        do
                        {
                            var name = data.cFileName;
                            if (string.IsNullOrEmpty(name) || name == "." || name == "..") continue;
                            var full = Path.Combine(dir, name);
                            var attrs = data.dwFileAttributes;
                            var isDir = (attrs & CfApiNative.FILE_ATTRIBUTE_DIRECTORY) != 0;
                            var isCloudOnly = (attrs & (CfApiNative.FILE_ATTRIBUTE_RECALL_ON_DATA_ACCESS | CfApiNative.FILE_ATTRIBUTE_RECALL_ON_OPEN | CfApiNative.FILE_ATTRIBUTE_OFFLINE)) != 0;
                            var state = CfApiNative.GetPlaceholderStateSafe(attrs, data.dwReserved0);
                            var isPlaceholder = (state & CfApiNative.CF_PLACEHOLDER_STATE.PLACEHOLDER) != 0;
                            var isPartial = (state & CfApiNative.CF_PLACEHOLDER_STATE.PARTIAL) != 0;
                            var isInSync = (state & CfApiNative.CF_PLACEHOLDER_STATE.IN_SYNC) != 0;

                            if (isDir)
                            {
                                // Only walk already-populated directories so we NEVER trigger FETCH_PLACEHOLDERS!
                                if (isPlaceholder && !isPartial && !isCloudOnly)
                                    childDirs.Add(full);
                            }
                            else if (isPlaceholder && isInSync && !isPartial && !isCloudOnly && (attrs & CfApiNative.FILE_ATTRIBUTE_PINNED) == 0)
                            {
                                childFiles.Add(full);
                            }
                        }
                        while (CfApiNative.FindNextFileW(handle, out data));
                    }
                    finally { CfApiNative.FindClose(handle); }

                    foreach (var sub in childDirs) stack.Push(sub);
                    foreach (var file in childFiles)
                    {
                        try { await ReleaseFileAsync(config, file, explicitRequest: true); }
                        catch (Exception ex)
                        {
                            DiagnosticLogger.Shared.Warn("CloudFiles", $"文件夹释放空间跳过 {Path.GetFileName(file)}: {ex.Message}");
                        }
                    }
                }
            }
            catch (Exception ex)
            {
                DiagnosticLogger.Shared.Warn("CloudFiles", $"文件夹释放空间异常 '{folderLocalPath}': {ex.Message}");
            }
            finally { _inFlightDehydrations.TryRemove(key, out _); }
        });
    }

    private async Task ReleaseFileAsync(CloudSyncRootConfig config, string path, bool explicitRequest)
    {
        var relative = Path.GetRelativePath(config.LocalRootPath, path);
        if (Path.IsPathRooted(relative) || relative == ".." || relative.StartsWith(@"..\", StringComparison.Ordinal))
            throw new InvalidOperationException("路径不在此同步根内");
        var remotePath = OpenListPath.Join(config.RemoteRootPath, relative.Replace('\\', '/'));
        for (int attempt = 0; ; attempt++)
        {
            if (attempt != 0 || !explicitRequest) await Task.Delay(120 << attempt);
            if (!IsConnected(config.Id)) throw new InvalidOperationException("同步根未连接");
            if (!CfApiNative.TryGetPlaceholderInfo(path, out var attrs, out var state)
                || (attrs & CfApiNative.FILE_ATTRIBUTE_DIRECTORY) != 0
                || !state.HasFlag(CfApiNative.CF_PLACEHOLDER_STATE.PLACEHOLDER))
                throw new InvalidOperationException("只能释放云文件占位符");
            if (!explicitRequest && ((attrs & CfApiNative.FILE_ATTRIBUTE_UNPINNED) == 0 ||
                (attrs & CfApiNative.FILE_ATTRIBUTE_PINNED) != 0)) return;
            var record = await _db.FetchItemAsync(config.SiteId, remotePath);
            if (!state.HasFlag(CfApiNative.CF_PLACEHOLDER_STATE.IN_SYNC) || record?.HasUnuploadedLocalData == true ||
                _inFlightUploads.ContainsKey(path) || IsRemoteUploadActive?.Invoke(config.SiteId, remotePath) == true)
                throw new InvalidOperationException("文件仍有本地修改或正在上传，已保留本地内容");
            // Share-none RH oplock. A normal share-all handle is unsuitable for dehydration.
            int hr = CfApiNative.CfOpenFileWithOplock(path, 0x01 | 0x02, out var h);
            if (hr < 0)
            {
                if (attempt < 4 && (hr == unchecked((int)0x80070020) || hr == unchecked((int)0x80070021))) continue;
                Marshal.ThrowExceptionForHR(hr);
            }
            bool freed;
            try
            {
                var live = CfApiNative.ReadStorage(h);
                if (!live.Synced || live.Dirty != 0)
                    throw new InvalidOperationException("占位符尚未同步，无法安全释放");
                if (explicitRequest)
                    Marshal.ThrowExceptionForHR(CfApiNative.CfSetPinState(h, CfApiNative.CF_PIN_STATE.UNPINNED, CfApiNative.CF_SET_PIN_FLAGS.NONE, IntPtr.Zero));
                else if (live.Pin != CfApiNative.CF_PIN_STATE.UNPINNED) return;
                freed = live.OnDisk > 0;
                if (freed)
                    Marshal.ThrowExceptionForHR(CfApiNative.CfDehydratePlaceholder(h, 0, -1, 0, IntPtr.Zero));
                var final = CfApiNative.ReadStorage(h);
                if (final.OnDisk != 0 || final.Pin != CfApiNative.CF_PIN_STATE.UNPINNED)
                    throw new IOException("Windows 尚未完成空间回收，请关闭占用文件的程序后重试");
            }
            finally { CfApiNative.CfCloseHandle(h); }
            var first = _released.TryAdd(path, 0);
            if (first || freed || explicitRequest)
            {
                _recentHydrationCooldowns.TryRemove(path, out _);
                await _db.MarkPlaceholderReleasedAsync(config.SiteId, remotePath, path);
                ActivityRecorded?.Invoke(new CloudActivityEvent(DateTimeOffset.Now, TransferOrigin.CloudFilesApi,
                    "已释放本地空间", remotePath));
            }
            return;
        }
    }

    private void OnCancelFetchData(in CfApiNative.CF_CALLBACK_INFO info, in CfApiNative.CF_CALLBACK_PARAMETERS parameters)
    {
        if (_activeFetchCts.TryGetValue(info.TransferKey, out var cts))
        {
            DiagnosticLogger.Shared.Info("CloudFiles", $"CANCEL_FETCH_DATA received (txKey={info.TransferKey}); aborting stream");
            try { cts.Cancel(); } catch { }
        }
    }

    public static void PinAndHydrateFile(string localFilePath)
    {
        if (!OperatingSystem.IsWindows() || !File.Exists(localFilePath)) return;
        using var handle = OpenPlaceholderHandle(localFilePath);
        _ = CfApiNative.CfSetPinState(handle.DangerousGetHandle(), CfApiNative.CF_PIN_STATE.PINNED, CfApiNative.CF_SET_PIN_FLAGS.NONE, IntPtr.Zero);
        var hr = CfApiNative.CfHydratePlaceholder(handle.DangerousGetHandle(), 0, -1, 0, IntPtr.Zero);
        if (hr != CfApiNative.S_OK) Marshal.ThrowExceptionForHR(hr);
    }

    public async Task FreeLocalSpaceSafelyAsync(string localPath)
    {
        var path = Path.GetFullPath(localPath);
        var config = _connections.Values.Select(c => c.Config)
            .Where(c => path.Equals(Path.GetFullPath(c.LocalRootPath), StringComparison.OrdinalIgnoreCase)
                || path.StartsWith(Path.GetFullPath(c.LocalRootPath).TrimEnd('\\') + @"\", StringComparison.OrdinalIgnoreCase))
            .MaxBy(c => c.LocalRootPath.Length) ?? throw new InvalidOperationException("路径不在已连接的同步根内");
        if (Directory.Exists(path))
        {
            ScheduleUnpinnedFolderDehydration(config, path);
            return;
        }
        if (!_inFlightDehydrations.TryAdd(path, 1))
            throw new InvalidOperationException("该文件正在处理释放请求");
        try { await Task.Run(() => ReleaseFileAsync(config, path, true)); }
        finally { _inFlightDehydrations.TryRemove(path, out _); }
    }

    // MARK: - CFAPI Native Callback Implementations

    /// <summary>
    /// Handles Windows Explorer's on-demand directory enumeration callback (`FETCH_PLACEHOLDERS`).
    /// Builds the placeholder array in memory and completes it directly through `CfExecute(TRANSFER_PLACEHOLDERS)`
    /// with `DISABLE_ON_DEMAND_POPULATION` and exact `ParamSize = 40` (prevents Explorer hang & 0x80070781!).
    /// </summary>
    private void OnFetchPlaceholders(in CfApiNative.CF_CALLBACK_INFO info, in CfApiNative.CF_CALLBACK_PARAMETERS parameters)
    {
        if (!TryResolveContext(info, out var config, out var fullLocalPath, out var remotePath))
            return;

        var connKey = info.ConnectionKey;
        var txKey = info.TransferKey;
        var reqKey = info.RequestKey;

        _ = Task.Run(async () =>
        {
            DiagnosticLogger.Shared.Info("CloudFiles", $"FETCH_PLACEHOLDERS '{remotePath}' -> '{fullLocalPath}'");
            IReadOnlyList<RemoteFileItem> items = [];
            var client = _clientResolver(config.SiteId);
            if (client is not null)
            {
                try
                {
                    var cached = await _db.FetchCachedDirectoryListingAsync(config.SiteId, remotePath);
                    if (cached is not null)
                    {
                        items = cached.Value.Listing.Items;
                        // Background refresh if older than 120s
                        if ((DateTimeOffset.UtcNow - cached.Value.IndexedAt).TotalSeconds > 120)
                        {
                            _ = Task.Run(async () =>
                            {
                                try
                                {
                                    var fresh = await client.ListAllEntriesAsync(remotePath);
                                    await _db.SaveDirectoryListingAsync(config.SiteId, remotePath, fresh);
                                }
                                catch { }
                            });
                        }
                    }
                    else
                    {
                        var listing = await client.ListAllEntriesAsync(remotePath);
                        items = listing.Items;
                        await _db.SaveDirectoryListingAsync(config.SiteId, remotePath, listing);
                    }
                }
                catch (Exception ex)
                {
                    DiagnosticLogger.Shared.Warn("CloudFiles", $"FETCH_PLACEHOLDERS list failed for '{remotePath}': {ex.Message}");
                }
            }

            TransferPlaceholdersViaCfExecute(connKey, txKey, reqKey, items);
        });
    }

    private static void TransferPlaceholdersViaCfExecute(long connKey, long txKey, long reqKey, IReadOnlyList<RemoteFileItem> items)
    {
        var structSize = Marshal.SizeOf<CfApiNative.CF_PLACEHOLDER_CREATE_INFO>();
        var allocs = new List<IntPtr>(items.Count * 2 + 1);
        var arrayPtr = IntPtr.Zero;

        try
        {
            if (items.Count > 0)
            {
                arrayPtr = Marshal.AllocHGlobal(structSize * items.Count);
                allocs.Add(arrayPtr);

                var seenNames = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
                var validCount = 0;

                for (var i = 0; i < items.Count; i++)
                {
                    var item = items[i];
                    var safeName = WindowsNtfsPathGuard.SanitizeForNtfs(item.Name);
                    if (!seenNames.Add(safeName)) continue;

                    var namePtr = Marshal.StringToHGlobalUni(safeName);
                    var idBytes = Encoding.UTF8.GetBytes(item.Path);
                    var idPtr = Marshal.AllocHGlobal(idBytes.Length);
                    Marshal.Copy(idBytes, 0, idPtr, idBytes.Length);
                    allocs.Add(namePtr);
                    allocs.Add(idPtr);

                    var mtime = (item.Modified ?? DateTimeOffset.UtcNow).ToFileTime();
                    var ctime = (item.Created ?? item.Modified ?? DateTimeOffset.UtcNow).ToFileTime();
                    var entry = new CfApiNative.CF_PLACEHOLDER_CREATE_INFO
                    {
                        RelativeFileName = namePtr,
                        FileIdentity = idPtr,
                        FileIdentityLength = (uint)idBytes.Length,
                        Flags = CfApiNative.CF_PLACEHOLDER_CREATE_FLAGS.MARK_IN_SYNC,
                        FsMetadata = new CfApiNative.CF_FS_METADATA
                        {
                            CreationTime = ctime,
                            LastAccessTime = mtime,
                            LastWriteTime = mtime,
                            ChangeTime = mtime,
                            FileSize = item.IsDir ? 0 : item.Size,
                            FileAttributes = item.IsDir
                                ? (uint)FileAttributes.Directory
                                : (uint)FileAttributes.Normal
                        }
                    };
                    Marshal.StructureToPtr(entry, IntPtr.Add(arrayPtr, validCount * structSize), false);
                    validCount++;
                }

                ExecuteTransferPlaceholders(connKey, txKey, reqKey, arrayPtr, (uint)validCount);
            }
            else
            {
                ExecuteTransferPlaceholders(connKey, txKey, reqKey, IntPtr.Zero, 0);
            }
        }
        finally
        {
            foreach (var ptr in allocs) Marshal.FreeHGlobal(ptr);
        }
    }

    private static void ExecuteTransferPlaceholders(long connKey, long txKey, long reqKey, IntPtr arrayPtr, uint count)
    {
        var opInfo = new CfApiNative.CF_OPERATION_INFO
        {
            StructSize = (uint)Marshal.SizeOf<CfApiNative.CF_OPERATION_INFO>(),
            Type = CfApiNative.CF_OPERATION_TYPE.TRANSFER_PLACEHOLDERS,
            ConnectionKey = connKey,
            TransferKey = txKey,
            RequestKey = reqKey
        };
        var opParams = new CfApiNative.CF_OPERATION_PARAMETERS
        {
            ParamSize = CfApiNative.TransferPlaceholdersParamSize,
            TransferPlaceholdersFlags = CfApiNative.CF_OPERATION_TRANSFER_PLACEHOLDERS_FLAGS.DISABLE_ON_DEMAND_POPULATION,
            PlaceholdersCompletionStatus = CfApiNative.S_OK,
            PlaceholderTotalCount = count,
            PlaceholderArray = arrayPtr,
            PlaceholderCount = count,
            EntriesProcessed = 0
        };
        var hr = CfApiNative.CfExecute(in opInfo, ref opParams);
        if (hr != CfApiNative.S_OK)
        {
            DiagnosticLogger.Shared.Error("CloudFiles", $"CfExecute(TRANSFER_PLACEHOLDERS, count={count}) failed HR=0x{hr:X8}");
        }
        else
        {
            DiagnosticLogger.Shared.Info("CloudFiles", $"CfExecute(TRANSFER_PLACEHOLDERS) succeeded: {opParams.EntriesProcessed}/{count} entries");
        }
    }

    private void OnFetchData(in CfApiNative.CF_CALLBACK_INFO info, in CfApiNative.CF_CALLBACK_PARAMETERS parameters)
    {
        if (!TryResolveContext(info, out var config, out _, out var remotePath)) return;
        var connKey = info.ConnectionKey;
        var txKey = info.TransferKey;
        var reqKey = info.RequestKey;
        var reqOffset = parameters.RequiredFileOffset;
        var reqLength = parameters.RequiredLength;

        _ = Task.Run(async () =>
        {
            var client = _clientResolver(config.SiteId);
            if (client is null)
            {
                CompleteTransferDataWithError(connKey, txKey, reqKey, reqOffset, reqLength, unchecked((int)0x800704CF));
                return;
            }

            Guid trackedTaskId = Guid.Empty;
            try
            {
                var fileName = OpenListPath.Basename(remotePath);
                ActivityOccurred?.Invoke($"按需水合下载：{fileName}");
                ActivityRecorded?.Invoke(new CloudActivityEvent(DateTimeOffset.Now, TransferOrigin.CloudFilesApi, "按需下载", remotePath));
                var item = await client.GetItemAsync(remotePath);
                if (BeginTrackedTransfer is not null)
                {
                    trackedTaskId = BeginTrackedTransfer(
                        TransferKind.Download,
                        TransferOrigin.CloudFilesApi,
                        $"CFAPI · {config.DisplayName}",
                        fileName,
                        config.SiteId,
                        remotePath,
                        null,
                        config.LocalRootPath,
                        reqLength);
                }

                // High-throughput single persistent HTTP Range stream + 2 MB (4096-byte aligned)
                // double-buffered Producer-Consumer pipeline so CFAPI hydration saturates network bandwidth
                // without serial 256 KB round-trip stalls or per-chunk native allocations.
                const int chunkSize = 2 * 1024 * 1024; // 2 MB, exact multiple of 4096 bytes
                var channel = Channel.CreateBounded<(byte[] Buffer, int Length, long Offset)>(
                    new BoundedChannelOptions(4)
                    {
                        SingleWriter = true,
                        SingleReader = true,
                        FullMode = BoundedChannelFullMode.Wait
                    });

                using var pipelineCts = new CancellationTokenSource();
                _activeFetchCts[txKey] = pipelineCts;
                var ct = pipelineCts.Token;
                var producerTask = Task.Run(async () =>
                {
                    try
                    {
                        await using var rangeStream = await client.OpenRangeStreamAsync(item, reqOffset, reqLength, ct);
                        long produced = 0;
                        while (produced < reqLength && !ct.IsCancellationRequested)
                        {
                            var target = (int)Math.Min(chunkSize, reqLength - produced);
                            var rented = ArrayPool<byte>.Shared.Rent(target);
                            var filled = 0;
                            try
                            {
                                while (filled < target)
                                {
                                    var n = await rangeStream.Stream.ReadAsync(rented.AsMemory(filled, target - filled), ct);
                                    if (n <= 0) break;
                                    filled += n;
                                }
                                if (filled <= 0)
                                {
                                    ArrayPool<byte>.Shared.Return(rented);
                                    break;
                                }
                                await channel.Writer.WriteAsync((rented, filled, reqOffset + produced), ct);
                                produced += filled;
                            }
                            catch
                            {
                                ArrayPool<byte>.Shared.Return(rented);
                                throw;
                            }
                        }
                        channel.Writer.TryComplete();
                    }
                    catch (Exception ex)
                    {
                        channel.Writer.TryComplete(ex);
                    }
                }, ct);

                long transferred = 0;
                var startAt = DateTimeOffset.UtcNow;
                var lastProgressReportAt = DateTimeOffset.MinValue;
                var nativeBuf = Marshal.AllocHGlobal(chunkSize);
                try
                {
                    await foreach (var (chunkBuf, filled, chunkOffset) in channel.Reader.ReadAllAsync(ct))
                    {
                        try
                        {
                            Marshal.Copy(chunkBuf, 0, nativeBuf, filled);
                            var opInfo = new CfApiNative.CF_OPERATION_INFO
                            {
                                StructSize = (uint)Marshal.SizeOf<CfApiNative.CF_OPERATION_INFO>(),
                                Type = CfApiNative.CF_OPERATION_TYPE.TRANSFER_DATA,
                                ConnectionKey = connKey,
                                TransferKey = txKey,
                                RequestKey = reqKey
                            };
                            var opParams = new CfApiNative.CF_OPERATION_PARAMETERS
                            {
                                ParamSize = CfApiNative.TransferDataParamSize,
                                CompletionStatus = CfApiNative.S_OK,
                                Buffer = nativeBuf,
                                Offset = chunkOffset,
                                Length = filled
                            };
                            var hr = CfApiNative.CfExecute(in opInfo, ref opParams);
                            if (hr != CfApiNative.S_OK)
                            {
                                pipelineCts.Cancel();
                                if (hr is CfApiNative.HRESULT_CLOUD_FILE_REQUEST_CANCELED or CfApiNative.HRESULT_CLOUD_FILE_REQUEST_ABORTED)
                                {
                                    DiagnosticLogger.Shared.Info("CloudFiles", $"FETCH_DATA canceled by OS/client for '{remotePath}' (offset={chunkOffset}, HR=0x{hr:X8})");
                                    if (trackedTaskId != Guid.Empty && CompleteTrackedTransferAsync is not null)
                                        await CompleteTrackedTransferAsync(trackedTaskId, false, "用户或系统已取消下载");
                                }
                                else
                                {
                                    DiagnosticLogger.Shared.Error("CloudFiles", $"CfExecute(TRANSFER_DATA) HR=0x{hr:X8} for '{remotePath}' (offset={chunkOffset}, len={filled})");
                                    if (trackedTaskId != Guid.Empty && CompleteTrackedTransferAsync is not null)
                                        await CompleteTrackedTransferAsync(trackedTaskId, false, $"下载中断 (0x{hr:X8})");
                                }
                                return;
                            }
                        }
                        finally
                        {
                            ArrayPool<byte>.Shared.Return(chunkBuf);
                        }

                        transferred += filled;
                        var now = DateTimeOffset.UtcNow;
                        if (transferred >= reqLength || (now - lastProgressReportAt).TotalMilliseconds >= 180)
                        {
                            lastProgressReportAt = now;
                            var elapsed = Math.Max(0.05, (now - startAt).TotalSeconds);
                            if (trackedTaskId != Guid.Empty)
                                UpdateTrackedTransfer?.Invoke(trackedTaskId, transferred, reqLength, transferred / elapsed);
                            _ = CfApiNative.CfReportProviderProgress(connKey, txKey, reqLength, transferred);
                        }
                    }

                    await producerTask;
                }
                finally
                {
                    _activeFetchCts.TryRemove(txKey, out _);
                    pipelineCts.Cancel();
                    // Drain any buffered chunks still sitting in the channel so ArrayPool buffers never leak
                    while (channel.Reader.TryRead(out var leftover))
                        ArrayPool<byte>.Shared.Return(leftover.Buffer);
                    Marshal.FreeHGlobal(nativeBuf);
                    try { await producerTask; } catch { }
                }

                if (trackedTaskId != Guid.Empty && CompleteTrackedTransferAsync is not null)
                    await CompleteTrackedTransferAsync(trackedTaskId, true, null);
            }
            catch (OperationCanceledException)
            {
                DiagnosticLogger.Shared.Info("CloudFiles", $"FETCH_DATA canceled cleanly for '{remotePath}'");
                if (trackedTaskId != Guid.Empty && CompleteTrackedTransferAsync is not null)
                    await CompleteTrackedTransferAsync(trackedTaskId, false, "下载已取消");
            }
            catch (Exception ex)
            {
                DiagnosticLogger.Shared.Error("CloudFiles", $"FETCH_DATA failed for {remotePath}: {ex.Message}");
                if (trackedTaskId != Guid.Empty && CompleteTrackedTransferAsync is not null)
                    await CompleteTrackedTransferAsync(trackedTaskId, false, ex.Message);
                CompleteTransferDataWithError(connKey, txKey, reqKey, reqOffset, reqLength, unchecked((int)0x80070005));
            }
        });
    }

    private void OnFileCloseCompletion(in CfApiNative.CF_CALLBACK_INFO info, in CfApiNative.CF_CALLBACK_PARAMETERS parameters)
    {
        if (!TryResolveContext(info, out var config, out var fullLocalPath, out var remotePath)) return;
        _released.TryRemove(fullLocalPath, out _);
        if (!File.Exists(fullLocalPath) || _inFlightDehydrations.ContainsKey(fullLocalPath)) return;
        if (CfApiNative.TryGetPlaceholderInfo(fullLocalPath, out var attr, out var status)
            && status.HasFlag(CfApiNative.CF_PLACEHOLDER_STATE.IN_SYNC)
            && status.HasFlag(CfApiNative.CF_PLACEHOLDER_STATE.PLACEHOLDER))
        {
            if ((attr & CfApiNative.FILE_ATTRIBUTE_UNPINNED) != 0 && !_released.ContainsKey(fullLocalPath))
                ScheduleUnpinnedDehydration(config, fullLocalPath);
            return;
        }
        if (IsRemoteUploadActive?.Invoke(config.SiteId, remotePath) == true) return;
        if (_recentUploadEnqueues.TryGetValue(fullLocalPath, out var lastAt)
            && (DateTimeOffset.UtcNow - lastAt).TotalSeconds < 30)
            return;
        if (!_inFlightUploads.TryAdd(fullLocalPath, 0)) return;

        _ = Task.Run(async () =>
        {
            try
            {
                await UploadLocalFileAndMarkInSyncAsync(config, fullLocalPath, remotePath);
            }
            finally
            {
                _inFlightUploads.TryRemove(fullLocalPath, out _);
            }
        });
    }

    /// <summary>
    /// Detects brand-new normal files/folders dragged or copied into the CFAPI folder in Explorer,
    /// waits until Explorer finishes copying, routes into the unified TransferEngine, and converts to IN_SYNC placeholder!
    /// </summary>
    private void ScheduleNewLocalItemUpload(CloudSyncRootConfig config, string fullLocalPath)
    {
        if (string.IsNullOrWhiteSpace(fullLocalPath)) return;
        // Short cooldown (30s) so the 4-second dirty scanner doesn't re-enqueue a task already queued or just failed
        if (_recentUploadEnqueues.TryGetValue(fullLocalPath, out var lastAt)
            && (DateTimeOffset.UtcNow - lastAt).TotalSeconds < 30)
            return;

        if (!_inFlightUploads.TryAdd(fullLocalPath, 0)) return;
        _ = Task.Run(async () =>
        {
            try
            {
                await Task.Delay(500); // Brief debounce for Explorer write burst
                var rootFull = Path.GetFullPath(config.LocalRootPath).TrimEnd('\\');
                if (!fullLocalPath.StartsWith(rootFull, StringComparison.OrdinalIgnoreCase)) return;
                var rel = fullLocalPath[rootFull.Length..].TrimStart('\\').Replace('\\', '/');
                if (string.IsNullOrEmpty(rel) || IgnoreRuleMatcher.ShouldIgnore(rel, IgnoreRuleMatcher.DefaultPatterns))
                    return;

                var remotePath = OpenListPath.Join(config.RemoteRootPath, rel);
                if (IsRemoteUploadActive?.Invoke(config.SiteId, remotePath) == true) return;

                if (Directory.Exists(fullLocalPath))
                {
                    if (CfApiNative.TryGetPlaceholderInfo(fullLocalPath, out _, out var dirState)
                        && (dirState & CfApiNative.CF_PLACEHOLDER_STATE.PLACEHOLDER) != 0)
                        return;

                    var client = _clientResolver(config.SiteId);
                    if (client is null) return;
                    _recentUploadEnqueues[fullLocalPath] = DateTimeOffset.UtcNow;

                    if (OpenListPath.Parent(remotePath) != "/")
                    {
                        try
                        {
                            await client.MkdirAsync(remotePath);
                            DiagnosticLogger.Shared.Info("CloudFiles", $"Created remote folder for dragged CFAPI directory: '{remotePath}'");
                            ActivityRecorded?.Invoke(new CloudActivityEvent(DateTimeOffset.Now, TransferOrigin.CloudFilesApi, "新建云端目录", remotePath));
                            ConvertLocalPathToInSyncPlaceholder(fullLocalPath, remotePath, isDirectory: true);
                        }
                        catch (Exception ex)
                        {
                            DiagnosticLogger.Shared.Warn("CloudFiles", $"MkdirAsync failed for '{remotePath}': {ex.Message}");
                        }
                    }

                    // Enqueue any files already copied inside the dragged folder!
                    try
                    {
                        foreach (var childFile in Directory.EnumerateFiles(fullLocalPath, "*", SearchOption.AllDirectories))
                            ScheduleNewLocalItemUpload(config, childFile);
                    }
                    catch { }
                    return;
                }

                if (!File.Exists(fullLocalPath)) return;
                if (CfApiNative.TryGetPlaceholderInfo(fullLocalPath, out var fileAttr, out var fileState))
                {
                    // Ignore pure cloud-only unhydrated placeholders OR already-synced placeholders
                    if ((fileAttr & (CfApiNative.FILE_ATTRIBUTE_RECALL_ON_DATA_ACCESS | CfApiNative.FILE_ATTRIBUTE_OFFLINE)) != 0) return;
                    if ((fileState & CfApiNative.CF_PLACEHOLDER_STATE.PLACEHOLDER) != 0
                        && (fileState & CfApiNative.CF_PLACEHOLDER_STATE.IN_SYNC) != 0)
                        return;
                }

                DiagnosticLogger.Shared.Info("CloudFiles", $"Detected local file in CFAPI: '{fullLocalPath}' -> '{remotePath}', waiting for copy to complete…");
                ActivityRecorded?.Invoke(new CloudActivityEvent(DateTimeOffset.Now, TransferOrigin.CloudFilesApi, "检测到本地文件", $"{Path.GetFileName(fullLocalPath)}（等待写入完成）"));

                // Wait until Windows Explorer finishes copying ALL bytes (checks BOTH write-lock release AND 2 consecutive stable sizes; up to 30 min!)
                long lastLen = -1;
                var stableCount = 0;
                var waitStart = DateTimeOffset.UtcNow;
                while ((DateTimeOffset.UtcNow - waitStart) < TimeSpan.FromMinutes(30))
                {
                    if (!File.Exists(fullLocalPath)) return;
                    try
                    {
                        // Opening with FileShare.Read | FileShare.Delete fails while Explorer holds Write access,
                        // coexists with Windows Defender read-only scan, AND NEVER blocks user deletion/move!
                        long len;
                        using (var probe = new FileStream(fullLocalPath, FileMode.Open, FileAccess.Read, FileShare.Read | FileShare.Delete))
                        {
                            len = probe.Length;
                        }
                        if (len == lastLen)
                        {
                            stableCount++;
                            if (stableCount >= 2) break;
                        }
                        else
                        {
                            lastLen = len;
                            stableCount = 0;
                        }
                    }
                    catch (IOException)
                    {
                        stableCount = 0;
                    }
                    await Task.Delay(500);
                }

                if (OpenListPath.Parent(remotePath) == "/")
                {
                    // Only report root-drop error once per 10 minutes unless user moves/deletes the file
                    _recentUploadEnqueues[fullLocalPath] = DateTimeOffset.UtcNow.AddMinutes(10);
                }
                else
                {
                    _recentUploadEnqueues[fullLocalPath] = DateTimeOffset.UtcNow;
                }
                await UploadLocalFileAndMarkInSyncAsync(config, fullLocalPath, remotePath);
            }
            catch (Exception ex)
            {
                DiagnosticLogger.Shared.Warn("CloudFiles", $"New item upload skipped for '{fullLocalPath}': {ex.Message}");
            }
            finally
            {
                _inFlightUploads.TryRemove(fullLocalPath, out _);
            }
        });
    }

    private static void ConvertLocalPathToInSyncPlaceholder(string fullLocalPath, string remotePath, bool isDirectory)
    {
        try
        {
            using var h = isDirectory
                ? CfApiNative.OpenDirectoryHandle(fullLocalPath)
                : OpenPlaceholderHandle(fullLocalPath);
            if (h.IsInvalid) return;
            var idBytes = Encoding.UTF8.GetBytes(remotePath);
            var idPtr = Marshal.AllocHGlobal(idBytes.Length);
            try
            {
                Marshal.Copy(idBytes, 0, idPtr, idBytes.Length);
                var convertFlags = isDirectory
                    ? CfApiNative.CF_CONVERT_FLAGS.MARK_IN_SYNC
                    : CfApiNative.CF_CONVERT_FLAGS.MARK_IN_SYNC;
                _ = CfApiNative.CfConvertToPlaceholder(h.DangerousGetHandle(), idPtr, (uint)idBytes.Length, convertFlags, out _, IntPtr.Zero);
            }
            finally { Marshal.FreeHGlobal(idPtr); }
            _ = CfApiNative.CfSetInSyncState(h.DangerousGetHandle(), CfApiNative.CF_IN_SYNC_STATE.IN_SYNC, CfApiNative.CF_SET_IN_SYNC_FLAGS.NONE, IntPtr.Zero);
        }
        catch { }
    }

    private async Task UploadLocalFileAndMarkInSyncAsync(CloudSyncRootConfig config, string fullLocalPath, string remotePath)
    {
        var client = _clientResolver(config.SiteId);
        if (client is null || !File.Exists(fullLocalPath)) return;
        if (IsRemoteUploadActive?.Invoke(config.SiteId, remotePath) == true) return;
        try
        {
            var fi = new FileInfo(fullLocalPath);
            // ONLY skip if the local file is ALREADY an IN_SYNC CFAPI placeholder matching our DB!
            // NEVER skip a brand-new normal non-placeholder file dragged in by the user!
            var existing = await _db.FetchItemAsync(config.SiteId, remotePath);
            if (CfApiNative.TryGetPlaceholderInfo(fullLocalPath, out var curAttr, out var curState))
            {
                if ((curAttr & (CfApiNative.FILE_ATTRIBUTE_RECALL_ON_DATA_ACCESS | CfApiNative.FILE_ATTRIBUTE_OFFLINE)) != 0)
                    return;
                if ((curState & CfApiNative.CF_PLACEHOLDER_STATE.PLACEHOLDER) != 0
                    && (curState & CfApiNative.CF_PLACEHOLDER_STATE.IN_SYNC) != 0
                    && existing is not null && existing.Size == fi.Length && existing.LocalModified.HasValue
                    && Math.Abs((fi.LastWriteTimeUtc - existing.LocalModified.Value.UtcDateTime).TotalSeconds) < 1.5)
                    return;
            }

            if (IsRemoteUploadActive?.Invoke(config.SiteId, remotePath) == true) return;
            _recentUploadEnqueues[fullLocalPath] = DateTimeOffset.UtcNow;

            DiagnosticLogger.Shared.Info("CloudFiles", $"Enqueuing CFAPI upload '{fullLocalPath}' -> '{remotePath}' ({fi.Length} bytes)");
            ActivityOccurred?.Invoke($"已加入上传任务：{fi.Name}");
            ActivityRecorded?.Invoke(new CloudActivityEvent(DateTimeOffset.Now, TransferOrigin.CloudFilesApi, "加入上传队列", $"{fi.Name} → {remotePath}"));

            async Task OnUploadConfirmedAsync(RemoteFileItem? confirmed)
            {
                if (confirmed is null) return;
                ConvertLocalPathToInSyncPlaceholder(fullLocalPath, confirmed.Path, isDirectory: false);
                _recentUploadEnqueues.TryRemove(fullLocalPath, out _);

                await _db.UpsertItemAsync(new IndexedFileRecord
                {
                    Id = existing?.Id ?? Guid.NewGuid().ToString(),
                    SiteId = config.SiteId,
                    RemotePath = confirmed.Path,
                    ParentId = "cfapi",
                    Name = confirmed.Name,
                    IsDir = false,
                    Size = confirmed.Size,
                    RemoteModified = confirmed.Modified,
                    LocalModified = new DateTimeOffset(fi.LastWriteTimeUtc, TimeSpan.Zero),
                    ContentVersion = confirmed.ContentVersionFingerprint,
                    SyncState = SyncItemState.Synced,
                    LocalCachePath = fullLocalPath,
                    LastSyncedAt = DateTimeOffset.UtcNow
                });
                ActivityRecorded?.Invoke(new CloudActivityEvent(DateTimeOffset.Now, TransferOrigin.CloudFilesApi, "上传并同步完成", confirmed.Path));
                DiagnosticLogger.Shared.Info("CloudFiles", $"Upload & IN_SYNC complete: '{confirmed.Path}'");
            }

            if (EnqueueUploadTaskAsync is not null)
            {
                // Route through unified TransferEngine so user sees live progress %, MB/s speed, ETA, Pause/Retry!
                await EnqueueUploadTaskAsync(
                    fullLocalPath,
                    config.SiteId,
                    remotePath,
                    TransferOrigin.CloudFilesApi,
                    $"CFAPI · {config.DisplayName}",
                    OnUploadConfirmedAsync);
            }
            else
            {
                var confirmed = await client.UploadFileStreamAsync(fullLocalPath, remotePath);
                await OnUploadConfirmedAsync(confirmed);
            }
        }
        catch (Exception ex)
        {
            DiagnosticLogger.Shared.Error("CloudFiles", $"Upload enqueue failed for {remotePath}: {ex.Message}");
        }
    }

    private void OnNotifyDelete(in CfApiNative.CF_CALLBACK_INFO info, in CfApiNative.CF_CALLBACK_PARAMETERS parameters)
    {
        if (!TryResolveContext(info, out var config, out var fullLocalPath, out var remotePath)) return;
        var connKey = info.ConnectionKey;
        var txKey = info.TransferKey;
        var reqKey = info.RequestKey;

        _ = Task.Run(async () =>
        {
            // Immediately release any open upload handle on this file/folder before deleting!
            _recentUploadEnqueues.TryRemove(fullLocalPath, out _);
            if (CancelUploadsForLocalPathAsync is not null)
            {
                try { await CancelUploadsForLocalPathAsync(fullLocalPath); } catch { }
            }

            var status = CfApiNative.STATUS_SUCCESS;
            var client = _clientResolver(config.SiteId);
            if (client is not null && remotePath != "/")
            {
                try
                {
                    var parent = OpenListPath.Parent(remotePath);
                    var name = OpenListPath.Basename(remotePath);
                    DiagnosticLogger.Shared.Info("CloudFiles", $"NOTIFY_DELETE '{remotePath}' (local='{fullLocalPath}')");
                    await client.RemoveAsync(parent, [name]);
                    RemoteDirectoryInvalidated?.Invoke(config.SiteId, parent);
                    ActivityOccurred?.Invoke($"已同步删除云端：{name}");
                    ActivityRecorded?.Invoke(new CloudActivityEvent(DateTimeOffset.Now, TransferOrigin.CloudFilesApi, "删除云端项目", remotePath));
                }
                catch (OpenListException ex) when (ex.IsConfirmedNotFound)
                {
                    // File already absent on cloud (or never finished uploading) -> allow local delete cleanly!
                    DiagnosticLogger.Shared.Info("CloudFiles", $"NOTIFY_DELETE remote already absent '{remotePath}', allowing local delete");
                }
                catch (Exception ex)
                {
                    DiagnosticLogger.Shared.Warn("CloudFiles", $"NOTIFY_DELETE failed for '{remotePath}': {ex.Message}");
                    status = CfApiNative.STATUS_ACCESS_DENIED;
                }
            }
            var opInfo = new CfApiNative.CF_OPERATION_INFO
            {
                StructSize = (uint)Marshal.SizeOf<CfApiNative.CF_OPERATION_INFO>(),
                Type = CfApiNative.CF_OPERATION_TYPE.ACK_DELETE,
                ConnectionKey = connKey,
                TransferKey = txKey,
                RequestKey = reqKey
            };
            var opParams = new CfApiNative.CF_OPERATION_PARAMETERS
            {
                ParamSize = CfApiNative.AckDeleteParamSize,
                AckCompletionStatus = status
            };
            var hr = CfApiNative.CfExecute(in opInfo, ref opParams);
            if (hr != CfApiNative.S_OK)
                DiagnosticLogger.Shared.Error("CloudFiles", $"CfExecute(ACK_DELETE) HR=0x{hr:X8}");
        });
    }

    private void OnNotifyRename(in CfApiNative.CF_CALLBACK_INFO info, in CfApiNative.CF_CALLBACK_PARAMETERS parameters)
    {
        if (!TryResolveContext(info, out var config, out var fullLocalPath, out var remotePath)) return;
        var dosVol = info.VolumeDosName != IntPtr.Zero ? Marshal.PtrToStringUni(info.VolumeDosName) ?? "" : "";
        var rawTargetPath = parameters.RenameTargetPath != IntPtr.Zero ? Marshal.PtrToStringUni(parameters.RenameTargetPath) ?? "" : "";
        var renameFlags = (CfApiNative.CF_CALLBACK_RENAME_FLAGS)parameters.DeleteOrRenameFlags;
        var fileId = info.FileId;
        var connKey = info.ConnectionKey;
        var txKey = info.TransferKey;
        var reqKey = info.RequestKey;

        // Inspect placeholder hydration state synchronously before Explorer executes any move
        var isFullyHydrated = false;
        if (!renameFlags.HasFlag(CfApiNative.CF_CALLBACK_RENAME_FLAGS.IS_DIRECTORY)
            && CfApiNative.TryGetPlaceholderInfo(fullLocalPath, out var curAttr, out var curState))
        {
            isFullyHydrated = (curAttr & (CfApiNative.FILE_ATTRIBUTE_OFFLINE | CfApiNative.FILE_ATTRIBUTE_RECALL_ON_DATA_ACCESS)) == 0
                && !curState.HasFlag(CfApiNative.CF_PLACEHOLDER_STATE.PARTIAL);
        }

        _ = Task.Run(async () =>
        {
            // Immediately release any open upload handle on the source path!
            _recentUploadEnqueues.TryRemove(fullLocalPath, out _);
            if (CancelUploadsForLocalPathAsync is not null)
            {
                try { await CancelUploadsForLocalPathAsync(fullLocalPath); } catch { }
            }

            var plan = CfRenamePlanner.Plan(
                config.LocalRootPath,
                config.RemoteRootPath,
                remotePath,
                dosVol,
                rawTargetPath,
                renameFlags,
                isFullyHydrated);

            DiagnosticLogger.Shared.Info("CloudFiles",
                $"NOTIFY_RENAME action={plan.Action} flags={renameFlags} src='{plan.SourceRemotePath}' -> dst='{plan.TargetRemotePath}' (localTarget='{plan.FullTargetLocalPath}')");

            var status = CfApiNative.STATUS_SUCCESS;
            var client = _clientResolver(config.SiteId);
            if (client is not null && plan.Action != CfRenameAction.NoOp)
            {
                try
                {
                    switch (plan.Action)
                    {
                        case CfRenameAction.RenameInPlace:
                            await client.RenameAsync(plan.SourceRemotePath, plan.TargetName);
                            _pendingRenameIdentities[fileId] = new PendingRenameInfo(
                                config.SiteId, plan.SourceRemotePath, plan.TargetRemotePath, plan.FullTargetLocalPath, plan.IsDirectory);
                            RemoteDirectoryInvalidated?.Invoke(config.SiteId, plan.SourceParent);
                            ActivityOccurred?.Invoke($"已同步重命名：{plan.SourceName} → {plan.TargetName}");
                            ActivityRecorded?.Invoke(new CloudActivityEvent(DateTimeOffset.Now, TransferOrigin.CloudFilesApi, "重命名云端项目", $"{plan.SourceName} → {plan.TargetName}"));
                            break;

                        case CfRenameAction.MoveWithinCloud:
                            await client.MoveAsync(plan.SourceParent, plan.TargetParent, [plan.SourceName]);
                            _pendingRenameIdentities[fileId] = new PendingRenameInfo(
                                config.SiteId, plan.SourceRemotePath, plan.TargetRemotePath, plan.FullTargetLocalPath, plan.IsDirectory);
                            RemoteDirectoryInvalidated?.Invoke(config.SiteId, plan.SourceParent);
                            RemoteDirectoryInvalidated?.Invoke(config.SiteId, plan.TargetParent);
                            ActivityOccurred?.Invoke($"已同步移动：{plan.SourceName} → {plan.TargetParent}");
                            ActivityRecorded?.Invoke(new CloudActivityEvent(DateTimeOffset.Now, TransferOrigin.CloudFilesApi, "移动云端项目", $"{plan.SourceRemotePath} → {plan.TargetRemotePath}"));
                            break;

                        case CfRenameAction.MoveAndRenameWithinCloud:
                            await client.MoveAsync(plan.SourceParent, plan.TargetParent, [plan.SourceName]);
                            await client.RenameAsync(OpenListPath.Join(plan.TargetParent, plan.SourceName), plan.TargetName);
                            _pendingRenameIdentities[fileId] = new PendingRenameInfo(
                                config.SiteId, plan.SourceRemotePath, plan.TargetRemotePath, plan.FullTargetLocalPath, plan.IsDirectory);
                            RemoteDirectoryInvalidated?.Invoke(config.SiteId, plan.SourceParent);
                            RemoteDirectoryInvalidated?.Invoke(config.SiteId, plan.TargetParent);
                            ActivityOccurred?.Invoke($"已同步移动并重命名：{plan.SourceName} → {plan.TargetRemotePath}");
                            ActivityRecorded?.Invoke(new CloudActivityEvent(DateTimeOffset.Now, TransferOrigin.CloudFilesApi, "移动并重命名云端项目", $"{plan.SourceRemotePath} → {plan.TargetRemotePath}"));
                            break;

                        case CfRenameAction.DeleteToRecycleBin:
                            await client.RemoveAsync(plan.SourceParent, [plan.SourceName]);
                            RemoteDirectoryInvalidated?.Invoke(config.SiteId, plan.SourceParent);
                            ActivityOccurred?.Invoke($"已同步删除云端：{plan.SourceName}");
                            ActivityRecorded?.Invoke(new CloudActivityEvent(DateTimeOffset.Now, TransferOrigin.CloudFilesApi, "回收站删除云端项目", plan.SourceRemotePath));
                            break;

                        case CfRenameAction.DeleteMovedOutHydratedFile:
                            await client.RemoveAsync(plan.SourceParent, [plan.SourceName]);
                            RemoteDirectoryInvalidated?.Invoke(config.SiteId, plan.SourceParent);
                            ActivityRecorded?.Invoke(new CloudActivityEvent(DateTimeOffset.Now, TransferOrigin.CloudFilesApi, "已水合文件移出同步目录", plan.SourceRemotePath));
                            break;

                        case CfRenameAction.BlockUnsafeMoveOut:
                            DiagnosticLogger.Shared.Warn("CloudFiles", $"Blocked unsafe out-of-scope move for '{plan.SourceRemotePath}': {plan.BlockReason}");
                            ActivityOccurred?.Invoke(plan.BlockReason ?? "已拦截不安全的移出操作以保护云端数据");
                            status = CfApiNative.STATUS_ACCESS_DENIED;
                            break;
                    }
                }
                catch (OpenListException ex) when (ex.IsConfirmedNotFound && plan.Action is CfRenameAction.DeleteToRecycleBin or CfRenameAction.DeleteMovedOutHydratedFile)
                {
                    // File already absent on cloud during Recycle Bin delete -> allow local cleanup cleanly!
                    DiagnosticLogger.Shared.Info("CloudFiles", $"NOTIFY_RENAME remote already absent '{plan.SourceRemotePath}', allowing delete");
                }
                catch (Exception ex)
                {
                    // CRITICAL DATA SAFETY: Reject Explorer rename/move on ANY OpenList error (e.g. cross-storage move)
                    // so local placeholders stay in sync and ZERO cloud data is ever silently deleted!
                    DiagnosticLogger.Shared.Error("CloudFiles", $"NOTIFY_RENAME failed ({plan.Action}) '{plan.SourceRemotePath}' -> '{plan.TargetRemotePath}': {ex.Message}");
                    ActivityOccurred?.Invoke($"云端移动/重命名失败（已安全回滚）：{ex.Message}");
                    status = CfApiNative.STATUS_ACCESS_DENIED;
                }
            }

            var opInfo = new CfApiNative.CF_OPERATION_INFO
            {
                StructSize = (uint)Marshal.SizeOf<CfApiNative.CF_OPERATION_INFO>(),
                Type = CfApiNative.CF_OPERATION_TYPE.ACK_RENAME,
                ConnectionKey = connKey,
                TransferKey = txKey,
                RequestKey = reqKey
            };
            var opParams = new CfApiNative.CF_OPERATION_PARAMETERS
            {
                ParamSize = CfApiNative.AckRenameParamSize,
                AckCompletionStatus = status
            };
            var hr = CfApiNative.CfExecute(in opInfo, ref opParams);
            if (hr != CfApiNative.S_OK)
                DiagnosticLogger.Shared.Error("CloudFiles", $"CfExecute(ACK_RENAME) HR=0x{hr:X8}");
        });
    }

    private void OnNotifyRenameCompletion(in CfApiNative.CF_CALLBACK_INFO info, in CfApiNative.CF_CALLBACK_PARAMETERS parameters)
    {
        if (!TryResolveContext(info, out var config, out var fullLocalPath, out var currentIdentityPath)) return;
        var fileId = info.FileId;

        _pendingRenameIdentities.TryRemove(fileId, out var pending);
        var rootFull = Path.GetFullPath(config.LocalRootPath).TrimEnd('\\');
        var normLocal = "";
        try { normLocal = Path.GetFullPath(fullLocalPath).TrimEnd('\\'); } catch { normLocal = fullLocalPath.TrimEnd('\\'); }
        if (string.IsNullOrEmpty(normLocal) || !normLocal.StartsWith(rootFull + @"\", StringComparison.OrdinalIgnoreCase))
            return;

        var rel = normLocal[rootFull.Length..].TrimStart('\\').Replace('\\', '/');
        var newRemote = pending?.NewRemotePath ?? OpenListPath.Join(config.RemoteRootPath, rel);
        var oldRemote = pending?.OldRemotePath ?? currentIdentityPath;
        var isDir = pending?.IsDirectory ?? Directory.Exists(normLocal);

        if (string.Equals(oldRemote, newRemote, StringComparison.Ordinal))
            return;

        _ = Task.Run(() =>
        {
            try
            {
                UpdatePlaceholderIdentityRecursive(normLocal, rootFull, config.RemoteRootPath, isDir);
                DiagnosticLogger.Shared.Info("CloudFiles", $"NOTIFY_RENAME_COMPLETION updated FileIdentity '{oldRemote}' -> '{newRemote}' (isDir={isDir})");
            }
            catch (Exception ex)
            {
                DiagnosticLogger.Shared.Warn("CloudFiles", $"Failed updating FileIdentity after rename '{normLocal}': {ex.Message}");
            }
        });
    }

    private static void UpdatePlaceholderIdentityRecursive(string targetLocalPath, string rootFull, string remoteRootPath, bool isDirectory)
    {
        if (!OperatingSystem.IsWindows()) return;
        UpdateSinglePlaceholderIdentity(targetLocalPath, ComputeRemoteFromLocal(targetLocalPath, rootFull, remoteRootPath), isDirectory);
        if (!isDirectory || !Directory.Exists(targetLocalPath)) return;

        // Walk ONLY already-populated local NTFS child placeholders using FindFirstFileW (ZERO implicit hydration or FETCH_PLACEHOLDERS!)
        var queue = new Queue<string>();
        queue.Enqueue(targetLocalPath);
        var visited = 0;
        while (queue.Count > 0 && visited < 4000)
        {
            var curDir = queue.Dequeue();
            visited++;
            var handle = CfApiNative.FindFirstFileW(curDir + @"\*", out var data);
            if (handle == CfApiNative.INVALID_HANDLE_VALUE) continue;
            try
            {
                do
                {
                    var name = data.cFileName;
                    if (string.IsNullOrEmpty(name) || name == "." || name == "..") continue;
                    var childPath = Path.Combine(curDir, name);
                    var attrs = data.dwFileAttributes;
                    var childIsDir = (attrs & CfApiNative.FILE_ATTRIBUTE_DIRECTORY) != 0;
                    var state = CfApiNative.GetPlaceholderStateSafe(attrs, data.dwReserved0);
                    if (!state.HasFlag(CfApiNative.CF_PLACEHOLDER_STATE.PLACEHOLDER)) continue;

                    var childRemote = ComputeRemoteFromLocal(childPath, rootFull, remoteRootPath);
                    UpdateSinglePlaceholderIdentity(childPath, childRemote, childIsDir);

                    // Only recurse into child directories that are NOT unpopulated partial placeholders
                    if (childIsDir && !state.HasFlag(CfApiNative.CF_PLACEHOLDER_STATE.PARTIAL)
                        && (attrs & CfApiNative.FILE_ATTRIBUTE_RECALL_ON_OPEN) == 0)
                    {
                        queue.Enqueue(childPath);
                    }
                }
                while (CfApiNative.FindNextFileW(handle, out data));
            }
            finally
            {
                CfApiNative.FindClose(handle);
            }
        }
    }

    private static string ComputeRemoteFromLocal(string fullLocalPath, string rootFull, string remoteRootPath)
    {
        var rel = fullLocalPath.StartsWith(rootFull, StringComparison.OrdinalIgnoreCase)
            ? fullLocalPath[rootFull.Length..].TrimStart('\\').Replace('\\', '/')
            : "";
        return OpenListPath.Join(remoteRootPath, rel);
    }

    private static void UpdateSinglePlaceholderIdentity(string fullLocalPath, string newRemotePath, bool isDirectory)
    {
        try
        {
            using var h = isDirectory
                ? CfApiNative.OpenDirectoryHandle(fullLocalPath)
                : OpenPlaceholderHandle(fullLocalPath, includeWriteData: false);
            if (h.IsInvalid) return;
            var idBytes = Encoding.UTF8.GetBytes(newRemotePath);
            var idPtr = Marshal.AllocHGlobal(idBytes.Length);
            try
            {
                Marshal.Copy(idBytes, 0, idPtr, idBytes.Length);
                var hr = CfApiNative.CfUpdatePlaceholder(
                    h.DangerousGetHandle(),
                    IntPtr.Zero,
                    idPtr,
                    (uint)idBytes.Length,
                    IntPtr.Zero,
                    0,
                    CfApiNative.CF_UPDATE_FLAGS.MARK_IN_SYNC,
                    out _,
                    IntPtr.Zero);
                if (hr != CfApiNative.S_OK)
                    DiagnosticLogger.Shared.Warn("CloudFiles", $"CfUpdatePlaceholder('{fullLocalPath}' -> '{newRemotePath}') HR=0x{hr:X8}");
            }
            finally
            {
                Marshal.FreeHGlobal(idPtr);
            }
        }
        catch { }
    }

    private static bool TryResolveContext(in CfApiNative.CF_CALLBACK_INFO info, out CloudSyncRootConfig config, out string fullLocalPath, out string remotePath)
    {
        config = null!;
        fullLocalPath = "";
        remotePath = "/";
        if (info.CallbackContext == IntPtr.Zero) return false;
        var handle = GCHandle.FromIntPtr(info.CallbackContext);
        if (handle.Target is not CloudSyncRootConfig cfg) return false;
        config = cfg;

        var dosVol = info.VolumeDosName != IntPtr.Zero ? Marshal.PtrToStringUni(info.VolumeDosName) ?? "" : "";
        var normRel = info.NormalizedPath != IntPtr.Zero ? Marshal.PtrToStringUni(info.NormalizedPath) ?? "" : "";
        fullLocalPath = dosVol + normRel;

        if (info.FileIdentity != IntPtr.Zero && info.FileIdentityLength > 0)
        {
            var bytes = new byte[info.FileIdentityLength];
            Marshal.Copy(info.FileIdentity, bytes, 0, bytes.Length);
            remotePath = OpenListPath.Normalize(Encoding.UTF8.GetString(bytes));
        }
        else
        {
            var rootFull = Path.GetFullPath(cfg.LocalRootPath).TrimEnd('\\');
            var rel = fullLocalPath.StartsWith(rootFull, StringComparison.OrdinalIgnoreCase)
                ? fullLocalPath[rootFull.Length..].TrimStart('\\').Replace('\\', '/')
                : "";
            remotePath = OpenListPath.Join(cfg.RemoteRootPath, rel);
        }
        return true;
    }

    private static void CompleteTransferDataWithError(long connKey, long txKey, long reqKey, long offset, long length, int hr)
    {
        var opInfo = new CfApiNative.CF_OPERATION_INFO
        {
            StructSize = (uint)Marshal.SizeOf<CfApiNative.CF_OPERATION_INFO>(),
            Type = CfApiNative.CF_OPERATION_TYPE.TRANSFER_DATA,
            ConnectionKey = connKey,
            TransferKey = txKey,
            RequestKey = reqKey
        };
        var opParams = new CfApiNative.CF_OPERATION_PARAMETERS
        {
            ParamSize = CfApiNative.TransferDataParamSize,
            CompletionStatus = hr,
            Offset = offset,
            Length = length
        };
        _ = CfApiNative.CfExecute(in opInfo, ref opParams);
    }

    private static SafeFileHandle OpenPlaceholderHandle(string path, bool includeWriteData = true)
        => CfApiNative.OpenPlaceholderHandleNoRecall(path, includeWriteData);
}
