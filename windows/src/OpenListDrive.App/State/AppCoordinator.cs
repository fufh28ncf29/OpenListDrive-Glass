using System.Collections.Concurrent;
using System.Diagnostics;
using OpenListDrive.CloudFiles;
using OpenListDrive.Core.Logging;
using OpenListDrive.Core.Media;
using OpenListDrive.Core.Models;
using OpenListDrive.Core.Paths;
using OpenListDrive.Core.Security;
using OpenListDrive.Core.Storage;
using OpenListDrive.SDK;
using OpenListDrive.Service;
using OpenListDrive.Shell;
using OpenListDrive.SyncEngine;
using OpenListDrive.VirtualDisk;

namespace OpenListDrive.App.State;

/// <summary>
/// Central Windows AppCoordinator (full parity with macOS AppCoordinator + Windows CFAPI Sync Roots,
/// WinFsp Virtual Disk mounts, Native Share Center, and Explorer Shell IPC!).
/// </summary>
public sealed class AppCoordinator
{
    public AppDataContainer Container { get; }
    public ConfigurationStore ConfigStore { get; }
    public ICredentialVault CredentialVault { get; }
    public MetadataDatabase Database { get; }
    public OpenListProcessManager ProcessManager { get; }
    public KernelUpdateManager KernelUpdateManager { get; }
    public AppUpdateManager AppUpdateManager { get; }
    public OpenListDrive.SyncEngine.SyncEngine SyncEngine { get; }
    public TransferEngine TransferEngine { get; }
    public CloudSyncRootManager CloudSyncRootManager { get; }
    public CloudFilesProvider CloudFilesProvider { get; }
    public VirtualDriveManager VirtualDriveManager { get; }
    public ShareService ShareService { get; }
    public LocalMediaStreamProxy MediaStreamProxy { get; }
    public GlassEngineClient GlassEngine { get; }
    public ShellIpcBridge ShellIpcBridge { get; }
    public Views.PhotoLibraryService PhotoLibrary { get; }

    // Observable state
    public AppSettings Settings { get; set; } = new();
    public List<SiteProfile> Sites { get; private set; } = [];
    public Guid? SelectedSiteId { get; set; }
    public SiteProfile? SelectedSite => Sites.FirstOrDefault(s => s.Id == SelectedSiteId) ?? Sites.FirstOrDefault();

    public LocalServiceState LocalServiceState { get; private set; } = LocalServiceState.Stopped;
    public List<string> LocalServiceLogs { get; } = [];
    public string InstalledKernelVersion { get; private set; } = "检测中...";
    public List<DatabaseBackupInfo> DatabaseBackups { get; private set; } = [];

    // File browser + Local Index + Progressive loading
    public string CurrentPath { get; private set; } = "/";
    public Stack<string> BackStack { get; } = new();
    public Stack<string> ForwardStack { get; } = new();
    public IReadOnlyList<RemoteFileItem> DirectoryItems { get; private set; } = [];
    public string CurrentProvider { get; private set; } = "";
    public bool CurrentDirectoryCanWrite { get; private set; }
    public bool IsLoadingDirectory { get; private set; }
    public string? DirectoryLoadProgressText { get; private set; }
    public Dictionary<Guid, List<StorageMountInfo>> StoragesBySite { get; } = new();
    public Dictionary<Guid, UserAccountInfo> UserInfoBySite { get; } = new();
    public HashSet<string> Favorites { get; private set; } = new(StringComparer.Ordinal);
    public List<RecentAccessItem> RecentItems { get; private set; } = [];

    public int LocalIndexDirectoryCount { get; private set; }
    public int LocalIndexItemCount { get; private set; }
    public bool IsBuildingLocalIndex { get; private set; }
    public string LocalIndexProgressText { get; private set; } = "";

    // Sync, Transfer, Cloud Roots, Virtual Disks, Shares
    public SyncEngineStatus SyncStatus { get; private set; } = SyncEngineStatus.Idle;
    public List<FolderSyncTask> FolderSyncTasks { get; private set; } = [];
    public HashSet<Guid> RunningSyncTaskIds { get; } = [];
    public List<SyncConflictRecord> Conflicts { get; private set; } = [];
    public List<TransferTaskRecord> Transfers { get; private set; } = [];
    public double UploadSpeedBps { get; private set; }
    public double DownloadSpeedBps { get; private set; }
    public long CacheUsageBytes { get; private set; }

    public List<CloudSyncRootConfig> CloudSyncRoots { get; private set; } = [];
    public List<VirtualDriveMountConfig> VirtualDriveMounts { get; private set; } = [];
    public List<ShareRecord> ShareHistory { get; private set; } = [];
    public List<AuditLogEntry> AuditLogs { get; private set; } = [];
    public List<CloudActivityEvent> RecentCloudActivities { get; } = [];

    public int ActiveTransferCount => Transfers.Count(t => t.State is TransferState.Queued or TransferState.Running or TransferState.Verifying);

    public string? BannerInfo { get; set; }
    public string? BannerError { get; set; }

    public long DirectoryRevision { get; private set; }
    public event Action? StateChanged;
    public event Action? DirectoryChanged;
    public event Action? LogsChanged;
    public event Action<string, bool>? BannerNotification;

    private long _lastLogNotifyTicks;

    private readonly ConcurrentDictionary<Guid, OpenListClient> _clients = new();
    private readonly ConcurrentDictionary<Guid, WebDavClient> _webdavClients = new();
    private readonly ConcurrentDictionary<string, (DirectoryListing Listing, DateTimeOffset At)> _memDirCache = new();
    private CancellationTokenSource? _dirLoadCts;
    private CancellationTokenSource? _localIndexCts;
    private CancellationTokenSource? _periodicSyncCts;

    public AppCoordinator(string? customRoot = null)
    {
        Container = new AppDataContainer(customRoot);
        DiagnosticLogger.Shared.ConfigureLogDirectory(Container.LogsDirectory);
        ConfigStore = new ConfigurationStore(Container);
        CredentialVault = new WindowsCredentialVault(Container.VaultDirectory);
        Database = new MetadataDatabase(Container.DatabasePath);
        ProcessManager = new OpenListProcessManager(Container);
        KernelUpdateManager = new KernelUpdateManager(Container, ProcessManager);
        AppUpdateManager = new AppUpdateManager();
        SyncEngine = new OpenListDrive.SyncEngine.SyncEngine(Database, Container);
        TransferEngine = new TransferEngine(Database, Container);
        CloudSyncRootManager = new CloudSyncRootManager();
        CloudFilesProvider = new CloudFilesProvider(Database, GetClient);
        VirtualDriveManager = new VirtualDriveManager(
            Database,
            Container,
            GetClient,
            id => Sites.FirstOrDefault(s => s.Id == id),
            id => CredentialVault.Load(id)?.Password);
        ShareService = new ShareService(Database, GetClient);
        MediaStreamProxy = new LocalMediaStreamProxy();
        GlassEngine = new GlassEngineClient(Container);
        ShellIpcBridge = new ShellIpcBridge();
        PhotoLibrary = new Views.PhotoLibraryService(Container.RootDirectory, Database);

        // Wire mutual-exclusion providers so FolderSync NEVER overlaps CFAPI Sync Roots or WinFsp Virtual Drives!
        SyncEngine.CloudSyncRootPathsProvider = () => CloudSyncRoots.Where(r => r.Enabled).Select(r => r.LocalRootPath);
        SyncEngine.MountedVirtualDriveLettersProvider = () => VirtualDriveManager.MountedDriveLetters;

        // Wire ALL Cloud Files API (CFAPI) & WinFsp Virtual Disk mutations directly into the Unified TransferEngine Task Center!
        CloudFilesProvider.EnqueueUploadTaskAsync = async (localPath, siteId, remotePath, origin, detail, onDone) =>
        {
            await TransferEngine.EnqueueUploadAsync(
                localPath,
                siteId,
                remotePath,
                priority: 1,
                origin: origin,
                originDetail: detail,
                deleteLocalSourceOnComplete: false,
                onCompleted: onDone);
        };
        CloudFilesProvider.IsRemoteUploadActive = (siteId, remotePath)
            => TransferEngine.HasActiveUpload(siteId, remotePath);
        CloudFilesProvider.CancelUploadsForLocalPathAsync = localPath
            => TransferEngine.CancelTasksForLocalPathAsync(localPath);
        CloudFilesProvider.BeginTrackedTransfer = (kind, origin, detail, fileName, srcSite, srcPath, dstSite, dstPath, totalBytes)
            => TransferEngine.BeginExternalTrackedTask(kind, origin, detail, fileName, srcSite, srcPath, dstSite, dstPath, totalBytes).Id;
        CloudFilesProvider.UpdateTrackedTransfer = (taskId, done, total, bps)
            => TransferEngine.UpdateExternalTrackedTask(taskId, done, total, bps);
        CloudFilesProvider.CompleteTrackedTransferAsync = (taskId, ok, err)
            => TransferEngine.CompleteExternalTrackedTaskAsync(taskId, ok, err);
        CloudFilesProvider.ActivityRecorded += RecordCloudActivity;
        CloudFilesProvider.RemoteDirectoryInvalidated += (siteId, dirPath) =>
        {
            var normDir = OpenListPath.Normalize(dirPath);
            _memDirCache.TryRemove($"{siteId:D}::{normDir}", out _);
            VirtualDriveManager.NotifyRemotePathChanged(siteId, normDir == "/" ? "/_" : normDir + "/_");
            if (SelectedSiteId == siteId && OpenListPath.Normalize(CurrentPath) == normDir)
                _ = LoadDirectoryAsync(CurrentPath, recordHistory: false, refresh: true);
        };

        VirtualDriveManager.CredentialsResynced = (siteId, newPass, newToken) =>
        {
            var prev = CredentialVault.Load(siteId);
            CredentialVault.Save(siteId, new SiteCredentials(
                newPass,
                string.IsNullOrEmpty(newToken) ? prev?.Token : newToken,
                !string.IsNullOrEmpty(newToken) ? DateTimeOffset.UtcNow : prev?.TokenUpdatedAt));
        };
        VirtualDriveManager.EnqueueUploadTaskAsync = async (localPath, siteId, remotePath, origin, detail, deleteSrcAfter, onDone) =>
        {
            await TransferEngine.EnqueueUploadAsync(
                localPath,
                siteId,
                remotePath,
                priority: 1,
                origin: origin,
                originDetail: detail,
                deleteLocalSourceOnComplete: deleteSrcAfter,
                onCompleted: onDone);
        };
        VirtualDriveManager.ActivityRecorded += RecordCloudActivity;
    }

    public void RecordCloudActivity(CloudActivityEvent ev)
    {
        lock (RecentCloudActivities)
        {
            RecentCloudActivities.Insert(0, ev);
            if (RecentCloudActivities.Count > 150)
                RecentCloudActivities.RemoveRange(150, RecentCloudActivities.Count - 150);
        }
        RaiseStateChanged();
    }

    public IReadOnlyList<CloudActivityEvent> GetRecentCloudActivitiesSnapshot()
    {
        lock (RecentCloudActivities) return RecentCloudActivities.ToList();
    }

    public void InvalidateRemoteDirectoryCache(Guid siteId, string dirPath)
    {
        var normDir = OpenListPath.Normalize(dirPath);
        _memDirCache.TryRemove($"{siteId:D}::{normDir}", out _);
        VirtualDriveManager.NotifyRemotePathChanged(siteId, normDir == "/" ? "/_" : normDir + "/_");
    }

    private void OnTransferCompleted(TransferTaskRecord task)
    {
        try
        {
            if (task.DestinationSiteId is { } dstSiteId && !string.IsNullOrEmpty(task.DestinationPath))
            {
                var dstParent = OpenListPath.Parent(task.DestinationPath);
                _memDirCache.TryRemove($"{dstSiteId:D}::{dstParent}", out _);
                VirtualDriveManager.NotifyRemotePathChanged(dstSiteId, task.DestinationPath);

                if (SelectedSiteId == dstSiteId && OpenListPath.Normalize(CurrentPath) == dstParent)
                    _ = LoadDirectoryAsync(CurrentPath, recordHistory: false, refresh: true);
            }

            if (task.Kind == TransferKind.CrossDriveMove && task.SourceSiteId is { } srcSiteId && !string.IsNullOrEmpty(task.SourcePath))
            {
                var srcParent = OpenListPath.Parent(task.SourcePath);
                _memDirCache.TryRemove($"{srcSiteId:D}::{srcParent}", out _);
                VirtualDriveManager.NotifyRemotePathChanged(srcSiteId, task.SourcePath);

                if (SelectedSiteId == srcSiteId && OpenListPath.Normalize(CurrentPath) == srcParent)
                    _ = LoadDirectoryAsync(CurrentPath, recordHistory: false, refresh: true);
            }

            if (task.Origin is TransferOrigin.FileBrowser or TransferOrigin.ShellMenu or TransferOrigin.FolderSync)
            {
                var actionText = task.Kind switch
                {
                    TransferKind.Upload => "上传完成",
                    TransferKind.Download => "下载完成",
                    TransferKind.CrossDriveCopy => "跨盘复制完成",
                    TransferKind.CrossDriveMove => "跨盘迁移完成",
                    _ => "任务完成"
                };
                RecordCloudActivity(new CloudActivityEvent(DateTimeOffset.Now, task.Origin, actionText, $"{task.FileName} → {task.DestinationPath}"));
            }
        }
        catch (Exception ex)
        {
            DiagnosticLogger.Shared.Warn("Transfer", $"Post-completion refresh warning: {ex.Message}");
        }
    }

    public string SyncStatusDisplay => SyncStatus switch
    {
        SyncEngineStatus.Idle => "已同步",
        SyncEngineStatus.Syncing => "正在同步",
        SyncEngineStatus.PausedByUser => "已暂停",
        SyncEngineStatus.PausedAuthExpired => "认证失效，已暂停",
        SyncEngineStatus.PausedMassDeleteGuard => "批量删除保护等待确认",
        SyncEngineStatus.Offline => "网络已断开",
        SyncEngineStatus.Error => "同步异常",
        _ => "就绪"
    };

    public OpenListClient? GetClient(Guid siteId) => _clients.TryGetValue(siteId, out var c) ? c : null;

    /// <summary>
    /// Returns all configured cloud drive mount paths for a site (from OpenList admin storages + live root directories)
    /// so users can pick a configured cloud drive directly instead of typing remote paths by hand!
    /// </summary>
    public async Task<List<(string DisplayName, string MountPath)>> GetConfiguredCloudDrivesAsync(Guid siteId, CancellationToken ct = default)
    {
        var results = new List<(string DisplayName, string MountPath)>();
        var seen = new HashSet<string>(StringComparer.OrdinalIgnoreCase);

        if (StoragesBySite.TryGetValue(siteId, out var cachedStorages))
        {
            foreach (var st in cachedStorages.Where(s => !s.Disabled))
            {
                var mp = OpenListPath.Normalize(st.MountPath);
                if (seen.Add(mp))
                    results.Add(($"{mp}  [{st.Driver}]", mp));
            }
        }

        if (_clients.TryGetValue(siteId, out var client))
        {
            try
            {
                if (results.Count == 0)
                {
                    var storages = await client.ListStoragesAsync(ct);
                    StoragesBySite[siteId] = storages;
                    foreach (var st in storages.Where(s => !s.Disabled))
                    {
                        var mp = OpenListPath.Normalize(st.MountPath);
                        if (seen.Add(mp))
                            results.Add(($"{mp}  [{st.Driver}]", mp));
                    }
                }
            }
            catch { }

            try
            {
                var rootListing = await client.ListAllEntriesAsync("/", refresh: false, ct: ct);
                foreach (var dir in rootListing.Items.Where(i => i.IsDir))
                {
                    var mp = OpenListPath.Normalize(dir.Path);
                    if (seen.Add(mp))
                        results.Add(($"{mp}  (云盘目录)", mp));
                }
            }
            catch { }
        }

        if (seen.Add("/"))
            results.Insert(0, ("/  (全部云盘根目录)", "/"));
        return results;
    }

    public bool CanModifyCurrentDirectory
        => CurrentDirectoryCanWrite && !(SelectedSite?.IsPathProtectedReadOnly(CurrentPath) ?? false);

    public MediaSidecarAnalysis AnalyzeCurrentDirectoryMedia(bool revealHiddenSidecars = false)
        => MediaSidecarMatcher.Analyze(DirectoryItems, Settings.EnableSmartMediaSidecars, !revealHiddenSidecars);

    // MARK: - Bootstrap

    public async Task BootstrapAsync()
    {
        Settings = await ConfigStore.LoadSettingsAsync();
        Sites = await ConfigStore.LoadSitesAsync();
        InstalledKernelVersion = await ProcessManager.GetInstalledKernelVersionAsync();
        DatabaseBackups = ProcessManager.ConfigManager.ListBackups();
        _ = GlassEngine.EnsureStartedAsync();

        ProcessManager.StateChanged += s => { LocalServiceState = s; RaiseStateChanged(); };
        ProcessManager.LogLineReceived += line =>
        {
            lock (LocalServiceLogs)
            {
                LocalServiceLogs.Add(line);
                if (LocalServiceLogs.Count > 1500) LocalServiceLogs.RemoveRange(0, LocalServiceLogs.Count - 1500);
            }
            RaiseLogsChangedThrottled();
        };
        DiagnosticLogger.Shared.LogAppended += _ => RaiseLogsChangedThrottled();

        TransferEngine.TransfersUpdated += list =>
        {
            Transfers = list.ToList();
            var speeds = TransferEngine.GetCurrentSpeeds();
            UploadSpeedBps = speeds.UploadBps;
            DownloadSpeedBps = speeds.DownloadBps;
            RaiseStateChanged();
        };
        TransferEngine.TransferCompleted += OnTransferCompleted;
        TransferEngine.TransferFailed += (task, err) =>
        {
            RecordCloudActivity(new CloudActivityEvent(DateTimeOffset.Now, task.Origin, "上传/传输失败", $"{task.FileName}：{err}"));
            PostError($"[{task.OriginDisplayName}] {task.FileName} 传输失败：{err}");
        };
        TransferEngine.Configure(
            Math.Max(Settings.MaxConcurrentUploads, Settings.MaxConcurrentDownloads),
            Settings.UploadSpeedLimitKBps,
            Settings.DownloadSpeedLimitKBps,
            Settings.VerifyChecksumWhenSupported);
        await TransferEngine.RestorePersistedTasksAsync();

        SyncEngine.UpdateSettings(Settings);
        SyncEngine.StatusChanged += s => { SyncStatus = s; RaiseStateChanged(); };
        SyncEngine.TaskUpdated += (task, running) =>
        {
            if (running) RunningSyncTaskIds.Add(task.Id);
            else RunningSyncTaskIds.Remove(task.Id);
            var idx = FolderSyncTasks.FindIndex(t => t.Id == task.Id);
            if (idx >= 0) FolderSyncTasks[idx] = task;
            RaiseStateChanged();
        };

        ShellIpcBridge.CommandReceived += cmd => _ = Task.Run(() => HandleShellCommandAsync(cmd));
        ShellIpcBridge.StartServer();
        if (Settings.EnableExplorerContextMenu)
        {
            try { ExplorerCommandRegistry.RegisterForCurrentUser(); } catch { }
        }

        if (Sites.Count == 0)
        {
            var local = SiteProfile.DefaultLocal(Settings.LocalOpenListPort);
            Sites.Add(local);
            await ConfigStore.SaveSitesAsync(Sites);
        }
        SelectedSiteId = Sites[0].Id;

        if ((Settings.OperationMode is OperationMode.LocalServer or OperationMode.Hybrid) && Settings.LocalOpenListAutoStart)
        {
            await StartLocalOpenListAsync();
        }

        foreach (var site in Sites.Where(s => s.Enabled))
            await ConnectSiteAsync(site);

        await RefreshSnapshotsAsync();
        await SyncEngine.StartAllWatchersAsync();
        StartPeriodicSyncLoop();

        if (Settings.AutoConnectCloudSyncRoots)
        {
            foreach (var root in CloudSyncRoots.Where(r => r.Enabled && r.AutoConnectOnLaunch))
            {
                try { CloudFilesProvider.ConnectSyncRoot(root); } catch (Exception ex) { DiagnosticLogger.Shared.Warn("CloudFiles", ex.Message); }
            }
        }

        if (Settings.AutoMountVirtualDrives)
        {
            foreach (var mount in VirtualDriveMounts.Where(m => m.AutoMountOnLaunch))
            {
                try { await VirtualDriveManager.MountAsync(mount); } catch (Exception ex) { DiagnosticLogger.Shared.Warn("VirtualDisk", ex.Message); }
            }
        }

        if (FolderSyncTasks.Any(t => t.Enabled))
            _ = Task.Run(() => TriggerManualSyncAllAsync(showEmptyHint: false));

        if (SelectedSite is { } s0)
        {
            await RefreshLocalIndexStatsAsync(s0.Id);
            await LoadDirectoryAsync(s0.RootPath, recordHistory: false, refresh: false);
        }
        RaiseStateChanged();
    }

    public async Task ShutdownAsync()
    {
        _periodicSyncCts?.Cancel();
        _dirLoadCts?.Cancel();
        _localIndexCts?.Cancel();
        SyncEngine.StopAllWatchers();
        CloudFilesProvider.Dispose();
        VirtualDriveManager.Dispose();
        ShareService.Dispose();
        MediaStreamProxy.Dispose();
        GlassEngine.Dispose();
        ShellIpcBridge.Dispose();
        await ProcessManager.StopAsync();
        Database.Dispose();
    }

    // MARK: - Local OpenList Service

    public async Task StartLocalOpenListAsync(string? initialPassword = null)
    {
        try
        {
            var local = Sites.FirstOrDefault(s => s.IsLocal);
            var pwd = initialPassword;
            if (local is not null)
            {
                var creds = CredentialVault.Load(local.Id);
                if (string.IsNullOrEmpty(pwd))
                {
                    pwd = !string.IsNullOrEmpty(creds?.Password) ? creds.Password : $"OpenList-{Guid.NewGuid():N}"[..17];
                    CredentialVault.Save(local.Id, new SiteCredentials(pwd, creds?.Token, creds?.TokenUpdatedAt));
                }
                else
                {
                    CredentialVault.Save(local.Id, new SiteCredentials(pwd));
                }
            }

            await ProcessManager.StartAsync(
                Settings.LocalOpenListPort,
                Settings.LocalOpenListAllowLan || Settings.EnableLanSharing,
                pwd,
                Settings.AutoRestartOnCrash);
            InstalledKernelVersion = await ProcessManager.GetInstalledKernelVersionAsync();

            if (local is not null)
            {
                await ConnectSiteAsync(local);
                if (local.BlocksSync && !string.IsNullOrEmpty(pwd))
                {
                    await ProcessManager.SetAdminPasswordAsync(pwd);
                    await ProcessManager.RestartAsync(Settings.LocalOpenListPort, Settings.LocalOpenListAllowLan || Settings.EnableLanSharing);
                    await ConnectSiteAsync(local);
                }
            }
            PostInfo($"本地 OpenList 服务已启动（端口 {Settings.LocalOpenListPort}）");
        }
        catch (Exception ex)
        {
            PostError($"启动本地 OpenList 失败：{ex.Message}");
        }
    }

    public async Task StopLocalOpenListAsync()
    {
        await ProcessManager.StopAsync();
        PostInfo("本地 OpenList 服务已停止");
    }

    public async Task RestartLocalOpenListAsync()
    {
        try
        {
            await ProcessManager.RestartAsync(Settings.LocalOpenListPort, Settings.LocalOpenListAllowLan || Settings.EnableLanSharing);
            PostInfo("本地 OpenList 服务已重启");
        }
        catch (Exception ex) { PostError($"重启失败：{ex.Message}"); }
    }

    public string? GetLocalAdminPassword()
    {
        var local = Sites.FirstOrDefault(s => s.IsLocal);
        return local is null ? null : CredentialVault.Load(local.Id)?.Password;
    }

    public async Task ResetLocalAdminPasswordAsync(string newPassword)
    {
        var pwd = newPassword.Trim();
        if (string.IsNullOrEmpty(pwd)) return;
        try
        {
            await ProcessManager.SetAdminPasswordAsync(pwd);
            if (Sites.FirstOrDefault(s => s.IsLocal) is { } local)
            {
                CredentialVault.Save(local.Id, new SiteCredentials(pwd));
                await ConnectSiteAsync(local);
            }
            PostInfo("本地管理员密码已重设并重新登录");
        }
        catch (Exception ex) { PostError($"重设密码失败：{ex.Message}"); }
    }

    // MARK: - Multi-Site Connection

    public async Task AddOrUpdateSiteAsync(SiteProfile site, string? password = null, string? token = null)
    {
        var idx = Sites.FindIndex(s => s.Id == site.Id);
        if (idx >= 0) Sites[idx] = site; else Sites.Add(site);
        await ConfigStore.SaveSitesAsync(Sites);

        if (!string.IsNullOrEmpty(password) || !string.IsNullOrEmpty(token))
        {
            var prev = CredentialVault.Load(site.Id);
            CredentialVault.Save(site.Id, new SiteCredentials(
                string.IsNullOrEmpty(password) ? (prev?.Password ?? "") : password,
                token ?? prev?.Token,
                token is not null ? DateTimeOffset.UtcNow : prev?.TokenUpdatedAt));
        }
        SelectedSiteId ??= site.Id;
        await ConnectSiteAsync(site);
        RaiseStateChanged();
    }

    public async Task RemoveSiteAsync(SiteProfile site)
    {
        Sites.RemoveAll(s => s.Id == site.Id);
        await ConfigStore.SaveSitesAsync(Sites);
        CredentialVault.Delete(site.Id);
        _clients.TryRemove(site.Id, out _);
        _webdavClients.TryRemove(site.Id, out _);
        if (SelectedSiteId == site.Id) SelectedSiteId = Sites.FirstOrDefault()?.Id;
        RaiseStateChanged();
    }

    public async Task ConnectSiteAsync(SiteProfile site)
    {
        if (!Uri.TryCreate(site.BaseUrl, UriKind.Absolute, out var uri))
        {
            UpdateSiteAuthState(site.Id, SiteAuthState.Unreachable);
            return;
        }
        var creds = CredentialVault.Load(site.Id);

        if (site.IsWebDav)
        {
            var dav = new WebDavClient(uri, site.Username, creds?.Password ?? "", Settings.RequestTimeoutSeconds);
            _webdavClients[site.Id] = dav;
            TransferEngine.RegisterWebDavClient(site.Id, dav);
            UpdateSiteAuthState(site.Id, await dav.PingAsync() ? SiteAuthState.Authenticated : SiteAuthState.Unreachable);
            return;
        }

        var client = new OpenListClient(uri, creds?.Token, Settings.ProxyMode, Settings.ProxyHost, Settings.ProxyPort, Settings.RequestTimeoutSeconds);
        _clients[site.Id] = client;
        SyncEngine.RegisterClient(site.Id, client);
        TransferEngine.RegisterClient(site.Id, client);

        if (!await client.PingAsync())
        {
            UpdateSiteAuthState(site.Id, SiteAuthState.Unreachable);
            return;
        }

        try
        {
            if (!string.IsNullOrEmpty(creds?.Token)) client.SetToken(creds.Token);
            else if (!string.IsNullOrEmpty(creds?.Password))
            {
                var tok = await client.LoginAsync(site.Username, creds.Password);
                CredentialVault.Save(site.Id, new SiteCredentials(creds.Password, tok, DateTimeOffset.UtcNow));
            }
            var user = await client.MeAsync();
            UserInfoBySite[site.Id] = user;
            UpdateSiteAuthState(site.Id, SiteAuthState.Authenticated, DateTimeOffset.UtcNow);
            if (user.IsAdmin) StoragesBySite[site.Id] = await client.ListStoragesAsync();
        }
        catch (OpenListException ex) when (ex.IsAuthFailure)
        {
            if (!string.IsNullOrEmpty(creds?.Password))
            {
                try
                {
                    var tok = await client.LoginAsync(site.Username, creds.Password);
                    CredentialVault.Save(site.Id, new SiteCredentials(creds.Password, tok, DateTimeOffset.UtcNow));
                    var user = await client.MeAsync();
                    UserInfoBySite[site.Id] = user;
                    UpdateSiteAuthState(site.Id, SiteAuthState.Authenticated, DateTimeOffset.UtcNow);
                    if (user.IsAdmin) StoragesBySite[site.Id] = await client.ListStoragesAsync();
                    return;
                }
                catch { }
            }
            UpdateSiteAuthState(site.Id, SiteAuthState.Expired);
            if (Settings.AutoPauseOnAuthFailure)
            {
                SyncEngine.Pause();
                SyncStatus = SyncEngineStatus.PausedAuthExpired;
            }
        }
        catch
        {
            UpdateSiteAuthState(site.Id, SiteAuthState.Unreachable);
        }
    }

    private void UpdateSiteAuthState(Guid siteId, SiteAuthState state, DateTimeOffset? connectedAt = null)
    {
        var site = Sites.FirstOrDefault(s => s.Id == siteId);
        if (site is not null)
        {
            site.AuthState = state;
            if (connectedAt.HasValue) site.LastConnectedAt = connectedAt;
            _ = ConfigStore.SaveSitesAsync(Sites);
        }
        if (!Sites.Any(s => s.Enabled && s.BlocksSync) && SyncStatus == SyncEngineStatus.PausedAuthExpired)
        {
            SyncEngine.Resume();
            SyncStatus = SyncEngineStatus.Idle;
        }
        RaiseStateChanged();
    }

    // MARK: - Instant Local Directory Index + Progressive Huge-Folder Navigation

    private void RememberDirectory(string key, DirectoryListing listing, DateTimeOffset at)
    {
        // SQLite owns the full index. Bound the hot navigation set by both rows and folders.
        _memDirCache.TryRemove(key, out _);
        if (listing.Items.Count > 20000) return;
        _memDirCache[key] = (listing, at);
        var snapshot = _memDirCache.ToArray();
        var count = snapshot.Length;
        long rows = snapshot.Sum(x => (long)x.Value.Listing.Items.Count);
        foreach (var old in snapshot.OrderBy(x => x.Value.At))
        {
            if (count <= 40 && rows <= 20000) break;
            if (_memDirCache.TryRemove(old.Key, out var evicted))
            {
                rows -= evicted.Listing.Items.Count;
                count--;
            }
        }
    }

    public void InvalidateDirectories(Guid siteId, IEnumerable<string> dirs)
    {
        var hitCurrent = false;
        foreach (var raw in dirs)
        {
            if (string.IsNullOrWhiteSpace(raw)) continue;
            var norm = OpenListPath.Normalize(raw);
            _memDirCache.TryRemove($"{siteId:D}::{norm}", out _);
            _ = Task.Run(() => Database.InvalidateDirectoryCacheAsync(siteId, norm));
            if (SelectedSiteId == siteId && string.Equals(CurrentPath, norm, StringComparison.OrdinalIgnoreCase))
                hitCurrent = true;
        }
        if (hitCurrent)
            _ = LoadDirectoryAsync(CurrentPath, recordHistory: false, refresh: true);
    }

    public async Task LoadDirectoryAsync(string path, bool recordHistory = true, bool refresh = false)
    {
        var site = SelectedSite;
        if (site is null) { DirectoryItems = []; RaiseStateChanged(); return; }

        var normPath = OpenListPath.Normalize(path);
        if (recordHistory && normPath != CurrentPath)
        {
            BackStack.Push(CurrentPath);
            ForwardStack.Clear();
        }

        _dirLoadCts?.Cancel();
        _dirLoadCts = new CancellationTokenSource();
        var ct = _dirLoadCts.Token;

        CurrentPath = normPath;
        var cacheKey = $"{site.Id:D}::{normPath}";
        var ttl = Math.Max(15, Settings.LocalIndexTtlSeconds);
        var renderedFromCache = false;
        var needsRemoteRefresh = true;

        if (refresh) _memDirCache.TryRemove(cacheKey, out _);

        if (!refresh && _memDirCache.TryGetValue(cacheKey, out var mem))
        {
            DirectoryItems = mem.Listing.Items;
            CurrentProvider = mem.Listing.Provider;
            CurrentDirectoryCanWrite = mem.Listing.CanWrite;
            renderedFromCache = true;
            needsRemoteRefresh = (DateTimeOffset.UtcNow - mem.At).TotalSeconds >= ttl;
        }
        else if (!refresh && Settings.EnableLocalDirectoryIndex)
        {
            var disk = await Task.Run(() => Database.FetchCachedDirectoryListingAsync(site.Id, normPath));
            if (ct.IsCancellationRequested || SelectedSiteId != site.Id || CurrentPath != normPath) return;
            if (disk is not null)
            {
                RememberDirectory(cacheKey, disk.Value.Listing, disk.Value.IndexedAt);
                DirectoryItems = disk.Value.Listing.Items;
                CurrentProvider = disk.Value.Listing.Provider;
                CurrentDirectoryCanWrite = disk.Value.Listing.CanWrite;
                renderedFromCache = true;
                needsRemoteRefresh = (DateTimeOffset.UtcNow - disk.Value.IndexedAt).TotalSeconds >= ttl;
            }
        }

        if (renderedFromCache && !needsRemoteRefresh)
        {
            IsLoadingDirectory = false;
            DirectoryLoadProgressText = null;
            DiagnosticLogger.Shared.Info("FileBrowser", $"Cache hit '{normPath}' ({DirectoryItems.Count} items)");
            RaiseDirectoryChanged();
            return;
        }

        IsLoadingDirectory = !renderedFromCache;
        if (!renderedFromCache)
        {
            DirectoryItems = [];
            DirectoryLoadProgressText = "正在读取云端目录（大型云盘首次读取可能需稍候）…";
        }
        DiagnosticLogger.Shared.Info("FileBrowser", $"Loading remote directory '{normPath}' (refresh={refresh}, cacheRendered={renderedFromCache})");
        RaiseDirectoryChanged();

        var targetSiteId = site.Id;
        var fetchTask = Task.Run(async () =>
        {
            var sw = Stopwatch.StartNew();
            try
            {
                DirectoryListing listing;
                if (site.IsWebDav && _webdavClients.TryGetValue(targetSiteId, out var dav))
                {
                    listing = await dav.ListDirectoryAsync(normPath, ct);
                }
                else if (_clients.TryGetValue(targetSiteId, out var client))
                {
                    // Publish a single snapshot. Never replace a complete cached directory
                    // with page one, then re-create every tile again for each following page.
                    listing = await client.ListAllEntriesAsync(normPath, perPage: 250, refresh: refresh, ct: ct);
                }
                else return;

                if (ct.IsCancellationRequested) return;
                if (Settings.EnableLocalDirectoryIndex)
                    await Database.SaveDirectoryListingAsync(targetSiteId, normPath, listing, ct);

                RememberDirectory(cacheKey, listing, DateTimeOffset.UtcNow);
                if (!ct.IsCancellationRequested && SelectedSiteId == targetSiteId && CurrentPath == normPath)
                {
                    DirectoryItems = listing.Items;
                    CurrentProvider = listing.Provider;
                    CurrentDirectoryCanWrite = listing.CanWrite;
                    DirectoryLoadProgressText = null;
                    DiagnosticLogger.Shared.Info("FileBrowser", $"Loaded '{normPath}' ({listing.Items.Count} items) in {sw.ElapsedMilliseconds}ms");
                }
                await RefreshLocalIndexStatsAsync(targetSiteId);
            }
            catch (OperationCanceledException) { }
            catch (OpenListException ex) when (ex.IsAuthFailure)
            {
                DiagnosticLogger.Shared.Warn("FileBrowser", $"Auth expired loading '{normPath}': {ex.Message}");
                UpdateSiteAuthState(targetSiteId, SiteAuthState.Expired);
                PostError($"站点「{site.Name}」认证已失效，请重新登录");
            }
            catch (Exception ex)
            {
                DiagnosticLogger.Shared.Error("FileBrowser", $"Failed loading '{normPath}': {ex.Message}");
                if (!renderedFromCache && DirectoryItems.Count == 0)
                    PostError($"加载目录失败：{ex.Message}");
            }
            finally
            {
                if (!ct.IsCancellationRequested && SelectedSiteId == targetSiteId && CurrentPath == normPath)
                {
                    IsLoadingDirectory = false;
                    DirectoryLoadProgressText = null;
                    RaiseDirectoryChanged();
                }
            }
        }, ct);

        if (!renderedFromCache) await fetchTask;
    }

    public void StartLocalDirectoryIndexing(string? fromPath = null)
    {
        var site = SelectedSite;
        if (site is null || site.IsWebDav || !_clients.TryGetValue(site.Id, out var client))
        {
            PostError("请先连接一个 OpenList 站点再建立本地索引");
            return;
        }
        StopLocalDirectoryIndexing();
        _localIndexCts = new CancellationTokenSource();
        var ct = _localIndexCts.Token;
        var startRoot = OpenListPath.Normalize(fromPath ?? CurrentPath);
        var targetSiteId = site.Id;
        IsBuildingLocalIndex = true;
        LocalIndexProgressText = $"正在索引 {startRoot}…";
        RaiseStateChanged();

        _ = Task.Run(async () =>
        {
            var queue = new Queue<string>();
            var visited = new HashSet<string>(StringComparer.Ordinal);
            queue.Enqueue(startRoot);
            int dirs = 0, items = 0, failures = 0;

            while (queue.Count > 0 && !ct.IsCancellationRequested)
            {
                var dir = queue.Dequeue();
                if (!visited.Add(dir)) continue;
                try
                {
                    var listing = await client.ListAllEntriesAsync(dir, refresh: false, ct: ct);
                    await Database.SaveDirectoryListingAsync(targetSiteId, dir, listing, ct);
                    _memDirCache.TryRemove($"{targetSiteId:D}::{dir}", out _);
                    dirs++;
                    items += listing.Items.Count;
                    foreach (var child in listing.Items.Where(i => i.IsDir))
                        if (!visited.Contains(child.Path)) queue.Enqueue(child.Path);

                    LocalIndexProgressText = $"已索引 {dirs} 目录 / {items} 项";
                    if (dirs % 8 == 0)
                    {
                        await RefreshLocalIndexStatsAsync(targetSiteId);
                        RaiseStateChanged();
                    }
                    await Task.Delay(25, ct);
                }
                catch (OperationCanceledException) when (ct.IsCancellationRequested) { return; }
                catch (Exception ex)
                {
                    failures++;
                    DiagnosticLogger.Shared.Error("Index", $"Directory scan failed: {ex.GetType().Name}");
                }
            }
            if (ct.IsCancellationRequested) return;
            await RefreshLocalIndexStatsAsync(targetSiteId);
            IsBuildingLocalIndex = false;
            LocalIndexProgressText = "";
            if (!ct.IsCancellationRequested)
                PostInfo($"本地索引已缓存 {dirs} 个目录、{items} 个项目，失败 {failures} 个目录");
            RaiseStateChanged();
        }, ct);
    }

    public void StopLocalDirectoryIndexing()
    {
        _localIndexCts?.Cancel();
        _localIndexCts = null;
        IsBuildingLocalIndex = false;
        LocalIndexProgressText = "";
        RaiseStateChanged();
    }

    public async Task SearchAsync(string query, bool globalScope)
    {
        var site = SelectedSite;
        if (site is null) return;
        var q = query.Trim();
        if (string.IsNullOrEmpty(q)) { await LoadDirectoryAsync(CurrentPath, recordHistory: false, refresh: false); return; }

        var parent = globalScope ? "/" : CurrentPath;
        var localHits = Settings.EnableLocalDirectoryIndex
            ? await Database.SearchLocalIndexAsync(site.Id, parent, q)
            : [];
        if (localHits.Count > 0)
        {
            DirectoryItems = localHits;
            RaiseDirectoryChanged();
        }
        if (_clients.TryGetValue(site.Id, out var client))
        {
            try
            {
                var remote = await client.SearchAsync(parent, q);
                if (remote.Count > 0)
                {
                    var seen = localHits.Select(x => x.Path).ToHashSet(StringComparer.Ordinal);
                    var merged = localHits.Concat(remote.Where(r => !seen.Contains(r.Path))).ToList();
                    DirectoryItems = merged;
                    RaiseDirectoryChanged();
                }
            }
            catch
            {
                if (localHits.Count == 0)
                    PostError("搜索未命中（可点击「本地索引」建立高速本地搜索索引）");
            }
        }
    }

    // MARK: - Cloud Files Sync Roots & WinFsp Virtual Disk Actions

    public async Task AddAndConnectCloudSyncRootAsync(CloudSyncRootConfig config)
    {
        try
        {
            await CloudSyncRootManager.RegisterSyncRootAsync(
                config,
                FolderSyncTasks.Select(t => t.LocalFolderPath),
                VirtualDriveManager.MountedDriveLetters);
            await Database.SaveCloudSyncRootAsync(config);
            CloudFilesProvider.ConnectSyncRoot(config);
            await RefreshSnapshotsAsync();
            PostInfo($"已注册并连接资源管理器云盘根目录「{config.DisplayName}」");
        }
        catch (Exception ex) { PostError($"创建云盘同步根目录失败：{ex.Message}"); }
    }

    public async Task RemoveCloudSyncRootAsync(CloudSyncRootConfig config)
    {
        CloudFilesProvider.DisconnectSyncRoot(config.Id);
        CloudSyncRootManager.UnregisterSyncRoot(config);
        await Database.DeleteCloudSyncRootAsync(config.Id);
        await RefreshSnapshotsAsync();
        PostInfo($"已注销云盘同步根目录「{config.DisplayName}」（本地已下载文件已保留）");
    }

    /// <summary>
    /// Checks whether the target OpenList site has enabled Quark/UC/Baidu/115 storages covered by
    /// <paramref name="mountRemoteRoot"/> whose `webdav_policy` is not yet `native_proxy`.
    /// </summary>
    public async Task<List<StorageMountInfo>> GetStoragesRequiringWebDavProxyAsync(Guid siteId, string mountRemoteRoot, CancellationToken ct = default)
    {
        var site = Sites.FirstOrDefault(s => s.Id == siteId);
        if (site is null || site.IsWebDav)
            return [];

        List<StorageMountInfo> storages;
        if (_clients.TryGetValue(siteId, out var client))
        {
            try
            {
                storages = await client.ListStoragesAsync(ct);
                StoragesBySite[siteId] = storages;
            }
            catch
            {
                storages = StoragesBySite.TryGetValue(siteId, out var cached) ? cached : [];
            }
        }
        else
        {
            storages = StoragesBySite.TryGetValue(siteId, out var cached) ? cached : [];
        }

        var normRoot = OpenListPath.Normalize(mountRemoteRoot);
        return storages
            .Where(s => s.RequiresWebDavNativeProxy)
            .Where(s =>
            {
                if (normRoot == "/") return true;
                var mp = OpenListPath.Normalize(s.MountPath);
                return mp.Equals(normRoot, StringComparison.OrdinalIgnoreCase)
                    || mp.StartsWith(normRoot + "/", StringComparison.OrdinalIgnoreCase)
                    || normRoot.StartsWith(mp + "/", StringComparison.OrdinalIgnoreCase);
            })
            .ToList();
    }

    /// <summary>
    /// Switches the specified OpenList storages to `webdav_policy = native_proxy` (and enables `web_proxy`)
    /// so rclone WebDAV requests succeed without CDN HTTP 412/403 header errors.
    /// </summary>
    public async Task<int> SwitchStoragesToWebDavNativeProxyAsync(Guid siteId, IReadOnlyList<StorageMountInfo> storages, CancellationToken ct = default)
    {
        if (!_clients.TryGetValue(siteId, out var client))
            throw new InvalidOperationException("目标站点尚未连接");

        var updated = 0;
        foreach (var storage in storages)
        {
            await client.UpdateStorageWebDavPolicyAsync(storage.Id, "native_proxy", enableWebProxy: true, ct);
            updated++;
        }

        try
        {
            StoragesBySite[siteId] = await client.ListStoragesAsync(ct);
        }
        catch { }

        RaiseStateChanged();
        return updated;
    }

    public async Task MountVirtualDriveAsync(VirtualDriveMountConfig config)
    {
        try
        {
            var active = await VirtualDriveManager.MountAsync(config);
            await RefreshSnapshotsAsync();
            PostInfo(active.StatusMessage);
        }
        catch (Exception ex) { PostError($"挂载虚拟磁盘失败：{ex.Message}"); }
    }

    public async Task UnmountVirtualDriveAsync(Guid mountId)
    {
        await VirtualDriveManager.UnmountAsync(mountId);
        await RefreshSnapshotsAsync();
        PostInfo("已安全卸载虚拟磁盘");
    }

    public async Task DeleteVirtualDriveMountAsync(Guid mountId)
    {
        if (VirtualDriveManager.IsMounted(mountId))
            await VirtualDriveManager.UnmountAsync(mountId);
        await Database.DeleteVirtualDriveMountAsync(mountId);
        await RefreshSnapshotsAsync();
        PostInfo("已删除虚拟磁盘挂载配置");
    }

    // MARK: - Folder Sync & Shell IPC

    public async Task AddFolderSyncTaskAsync(FolderSyncTask task)
    {
        try
        {
            await SyncEngine.AddFolderSyncTaskAsync(task);
            await RefreshSnapshotsAsync();
            PostInfo($"已创建同步任务「{task.Name}」，正在启动首次同步…");
            _ = Task.Run(() => RunFolderSyncNowAsync(task));
        }
        catch (Exception ex) { PostError(ex.Message); }
    }

    public async Task RunFolderSyncNowAsync(FolderSyncTask task)
    {
        try
        {
            if (SyncStatus == SyncEngineStatus.PausedByUser) SyncEngine.Resume();
            await SyncEngine.RunFolderSyncAsync(task, forceRemoteRefresh: true);
            await RefreshSnapshotsAsync();
        }
        catch (Exception ex) { PostError($"同步「{task.Name}」失败：{ex.Message}"); }
    }

    public async Task TriggerManualSyncAllAsync(bool showEmptyHint = true)
    {
        var enabled = FolderSyncTasks.Where(t => t.Enabled).ToList();
        if (enabled.Count == 0)
        {
            if (showEmptyHint) PostInfo("当前没有启用的本地目录同步任务");
            return;
        }
        foreach (var t in enabled) await RunFolderSyncNowAsync(t);
    }

    public void TogglePauseSync()
    {
        if (SyncStatus == SyncEngineStatus.PausedByUser) SyncEngine.Resume();
        else SyncEngine.Pause();
    }

    public async Task HandleShellCommandAsync(ShellCommandMessage cmd)
    {
        DiagnosticLogger.Shared.Info("ShellIPC", $"Received {cmd.Action} for '{cmd.TargetPath}'");
        switch (cmd.Action)
        {
            case ShellVerbAction.ActivateMainWindow:
                App.MainAppWindow?.DispatcherQueue.TryEnqueue(() => App.MainAppWindow.ShowAndFocus());
                break;
            case ShellVerbAction.SyncNow:
                await TriggerManualSyncAllAsync();
                break;
            case ShellVerbAction.PinAlwaysKeepOffline when File.Exists(cmd.TargetPath):
                try { CloudFilesProvider.PinAndHydrateFile(cmd.TargetPath); PostInfo($"已设为始终保留离线：{Path.GetFileName(cmd.TargetPath)}"); }
                catch (Exception ex) { PostError($"离线固定失败：{ex.Message}"); }
                break;
            case ShellVerbAction.FreeLocalSpace when File.Exists(cmd.TargetPath) || Directory.Exists(cmd.TargetPath):
                try { await CloudFilesProvider.FreeLocalSpaceSafelyAsync(cmd.TargetPath); PostInfo($"已释放本地空间：{Path.GetFileName(cmd.TargetPath)}"); }
                catch (Exception ex) { PostError(ex.Message); }
                break;
            case ShellVerbAction.UploadToOpenList when SelectedSite is { } sUp && !string.IsNullOrEmpty(cmd.TargetPath):
                if (Directory.Exists(cmd.TargetPath))
                {
                    var cnt = await TransferEngine.EnqueueFolderUploadAsync(cmd.TargetPath, sUp.Id, CurrentPath, Settings.DefaultIgnorePatterns, TransferOrigin.ShellMenu, "资源管理器右键菜单");
                    PostInfo($"已将文件夹内 {cnt} 个文件加入上传队列");
                }
                else if (File.Exists(cmd.TargetPath))
                {
                    await TransferEngine.EnqueueUploadAsync(cmd.TargetPath, sUp.Id, OpenListPath.Join(CurrentPath, Path.GetFileName(cmd.TargetPath)), origin: TransferOrigin.ShellMenu, originDetail: "资源管理器右键菜单");
                    PostInfo($"已加入上传队列：{Path.GetFileName(cmd.TargetPath)}");
                }
                break;
            case ShellVerbAction.OpenInOpenListWeb:
                OpenWebAdmin();
                break;
            case ShellVerbAction.RetryFailedTransfer:
                await TransferEngine.RetryAllFailedAsync();
                break;
            default:
                App.MainAppWindow?.DispatcherQueue.TryEnqueue(() => App.MainAppWindow.ShowAndFocus());
                break;
        }
    }

    // MARK: - Helpers

    public void OpenPrimaryDriveInExplorer()
    {
        var activeMount = VirtualDriveManager.ActiveMounts.FirstOrDefault();
        if (activeMount is not null) { OpenPathInExplorer($"{activeMount.Config.DriveLetter}:\\"); return; }
        var cfRoot = CloudSyncRoots.FirstOrDefault(r => r.Enabled && Directory.Exists(r.LocalRootPath));
        if (cfRoot is not null) { OpenPathInExplorer(cfRoot.LocalRootPath); return; }
        var task = FolderSyncTasks.FirstOrDefault(t => Directory.Exists(t.LocalFolderPath));
        if (task is not null) { OpenPathInExplorer(task.LocalFolderPath); return; }
        OpenPathInExplorer(Settings.DefaultDownloadDirectory);
    }

    public static void OpenPathInExplorer(string path)
    {
        try { Process.Start(new ProcessStartInfo("explorer.exe", $"\"{path}\"") { UseShellExecute = true }); } catch { }
    }

    public void OpenWebAdmin()
    {
        var site = SelectedSite ?? Sites.FirstOrDefault(s => s.IsLocal);
        if (site is null) return;
        try { Process.Start(new ProcessStartInfo(site.BaseUrl) { UseShellExecute = true }); } catch { }
    }

    public async Task SaveSettingsAsync()
    {
        await ConfigStore.SaveSettingsAsync(Settings);
        SyncEngine.UpdateSettings(Settings);
        TransferEngine.Configure(
            Math.Max(Settings.MaxConcurrentUploads, Settings.MaxConcurrentDownloads),
            Settings.UploadSpeedLimitKBps,
            Settings.DownloadSpeedLimitKBps,
            Settings.VerifyChecksumWhenSupported);
        WindowsAutoStartManager.SetEnabled(Settings.LaunchAtLogin);
        if (Settings.EnableExplorerContextMenu) ExplorerCommandRegistry.RegisterForCurrentUser();
        else ExplorerCommandRegistry.UnregisterForCurrentUser();
        RaiseStateChanged();
    }

    public async Task RefreshSnapshotsAsync()
    {
        FolderSyncTasks = await Database.FetchFolderSyncTasksAsync();
        Conflicts = await Database.FetchConflictsAsync(includeResolved: false);
        CloudSyncRoots = await Database.FetchCloudSyncRootsAsync();
        VirtualDriveMounts = await Database.FetchVirtualDriveMountsAsync();
        ShareHistory = await Database.FetchSharesAsync();
        AuditLogs = await Database.FetchAuditLogsAsync(150);
        CacheUsageBytes = SyncEngine.CacheManager.CalculateTotalCacheBytes();
        DatabaseBackups = ProcessManager.ConfigManager.ListBackups();
        RaiseStateChanged();
    }

    public async Task RefreshLocalIndexStatsAsync(Guid siteId)
    {
        var stats = await Database.GetLocalIndexStatsAsync(siteId);
        LocalIndexDirectoryCount = stats.DirectoryCount;
        LocalIndexItemCount = stats.ItemCount;
    }

    private void StartPeriodicSyncLoop()
    {
        _periodicSyncCts?.Cancel();
        _periodicSyncCts = new CancellationTokenSource();
        var ct = _periodicSyncCts.Token;
        _ = Task.Run(async () =>
        {
            while (!ct.IsCancellationRequested)
            {
                await Task.Delay(TimeSpan.FromSeconds(Math.Max(10, Settings.SyncIntervalSeconds)), ct);
                if (SyncStatus is not (SyncEngineStatus.PausedByUser or SyncEngineStatus.PausedAuthExpired or SyncEngineStatus.PausedMassDeleteGuard))
                    await TriggerManualSyncAllAsync(showEmptyHint: false);
            }
        }, ct);
    }

    /// <summary>
    /// Exports a redacted diagnostic ZIP bundle (app logs, OpenList service logs, Go engine logs,
    /// crash reports, and runtime environment summary) directly to the user's Desktop asynchronously
    /// on a background thread so WinUI 3's UI thread NEVER deadlocks or stalls.
    /// </summary>
    public async Task<string> ExportDiagnosticBundleToDesktopAsync(CancellationToken ct = default)
    {
        // Snapshot in-memory state on caller thread in < 1 ms (zero I/O on UI thread).
        var sb = new System.Text.StringBuilder();
        sb.AppendLine($"OpenList Drive Diagnostics Exported: {DateTimeOffset.Now:O}");
        sb.AppendLine($"OS: {Environment.OSVersion} | 64-bit: {Environment.Is64BitOperatingSystem} | Arch: {System.Runtime.InteropServices.RuntimeInformation.ProcessArchitecture}");
        sb.AppendLine($"AppVersion: {AppUpdateManager.CurrentVersion} | KernelVersion: {InstalledKernelVersion} | VerboseLog: {DiagnosticLogger.Shared.VerboseEnabled}");
        sb.AppendLine($"GlassEngine: running={GlassEngine.IsRunning} port={GlassEngine.Port} schema=v{GlassEngine.SchemaVersion}");
        sb.AppendLine($"LocalServiceState: {LocalServiceState} | SyncStatus: {SyncStatus} | CurrentPath: {CurrentPath}");
        sb.AppendLine($"WinFspAvailable: {VirtualDriveManager.IsWinFspAvailable} ({VirtualDriveManager.WinFspVersion ?? "none"})");
        sb.AppendLine($"RcloneAvailable: {VirtualDriveManager.IsRcloneAvailable} ({VirtualDriveManager.RcloneVersion ?? "none"})");
        sb.AppendLine($"LocalIndex: {LocalIndexDirectoryCount} dirs / {LocalIndexItemCount} items");
        sb.AppendLine($"Sites ({Sites.Count}):");
        foreach (var s in Sites.ToArray())
            sb.AppendLine($"  - {s.Name} [{s.Kind}] url={s.BaseUrl} auth={s.AuthState} enabled={s.Enabled}");
        sb.AppendLine($"CloudSyncRoots ({CloudSyncRoots.Count}):");
        foreach (var r in CloudSyncRoots.ToArray())
            sb.AppendLine($"  - {r.DisplayName}: {r.LocalRootPath} <-> {r.RemoteRootPath} (connected={CloudFilesProvider.IsConnected(r.Id)})");
        sb.AppendLine($"VirtualDriveMounts ({VirtualDriveMounts.Count}):");
        foreach (var m in VirtualDriveMounts.ToArray())
            sb.AppendLine($"  - {m.DriveLetter}: ({m.VolumeLabel}) -> {m.RemoteRootPath} (mounted={VirtualDriveManager.IsMounted(m.Id)})");
        sb.AppendLine($"FolderSyncTasks ({FolderSyncTasks.Count}):");
        foreach (var t in FolderSyncTasks.ToArray())
            sb.AppendLine($"  - {t.Name}: {t.LocalFolderPath} <-> {t.RemoteFolderPath} [{t.Direction}] status={t.LastStatus}");
        var envSummary = sb.ToString();

        string svcLogs;
        lock (LocalServiceLogs) svcLogs = string.Join(Environment.NewLine, LocalServiceLogs);
        var appRecent = string.Join(Environment.NewLine, DiagnosticLogger.Shared.GetRecentLines(3000));
        var logsDir = Container.LogsDirectory;

        // Fetch Go engine logs + perform all disk I/O, regex redaction & ZIP compression off the UI thread.
        return await Task.Run(async () =>
        {
            var desktop = Environment.GetFolderPath(Environment.SpecialFolder.DesktopDirectory);
            Directory.CreateDirectory(desktop);
            var stamp = DateTimeOffset.Now.ToString("yyyyMMdd-HHmmss");
            var zipPath = Path.Combine(desktop, $"OpenListDrive-Diagnostics-{stamp}.zip");

            List<string> goLogs;
            try { goLogs = await GlassEngine.FetchEngineLogsAsync(400, ct).ConfigureAwait(false); }
            catch { goLogs = []; }

            using var archive = System.IO.Compression.ZipFile.Open(zipPath, System.IO.Compression.ZipArchiveMode.Create);
            WriteZipTextEntry(archive, "environment-summary.txt", DiagnosticLogger.RedactSecrets(envSummary));
            WriteZipTextEntry(archive, "openlist-service-live.log", DiagnosticLogger.RedactSecrets(svcLogs));
            WriteZipTextEntry(archive, "app-runtime-live.log", DiagnosticLogger.RedactSecrets(appRecent));

            if (goLogs.Count > 0)
                WriteZipTextEntry(archive, "glass-engine-live.log", DiagnosticLogger.RedactSecrets(string.Join(Environment.NewLine, goLogs)));

            // Read persisted log & crash files with FileShare.ReadWrite so actively-written logs never block or throw.
            if (Directory.Exists(logsDir))
            {
                foreach (var file in Directory.EnumerateFiles(logsDir, "*.log*").OrderByDescending(File.GetLastWriteTimeUtc).Take(10))
                {
                    ct.ThrowIfCancellationRequested();
                    try
                    {
                        var text = ReadLogFileTailShared(file, maxBytes: 4 * 1024 * 1024);
                        WriteZipTextEntry(archive, $"logs/{Path.GetFileName(file)}", DiagnosticLogger.RedactSecrets(text));
                    }
                    catch (Exception ex)
                    {
                        DiagnosticLogger.Shared.Warn("Diagnostics", $"Skipped log file '{Path.GetFileName(file)}': {ex.Message}");
                    }
                }
            }

            DiagnosticLogger.Shared.Info("Diagnostics", $"Exported diagnostic bundle to {zipPath}");
            return zipPath;
        }, ct).ConfigureAwait(false);
    }

    /// <summary>
    /// Safe non-deadlocking synchronous compatibility wrapper (offloads async work to ThreadPool).
    /// Prefer <see cref="ExportDiagnosticBundleToDesktopAsync"/> on UI threads.
    /// </summary>
    public string ExportDiagnosticBundleToDesktop()
        => Task.Run(() => ExportDiagnosticBundleToDesktopAsync()).GetAwaiter().GetResult();

    private static string ReadLogFileTailShared(string path, int maxBytes)
    {
        using var fs = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete);
        if (fs.Length > maxBytes)
            fs.Seek(-maxBytes, SeekOrigin.End);
        using var reader = new StreamReader(fs, System.Text.Encoding.UTF8, detectEncodingFromByteOrderMarks: true);
        var content = reader.ReadToEnd();
        return fs.Length > maxBytes ? $"[... truncated to last {maxBytes / (1024 * 1024)} MiB ...]\n" + content : content;
    }

    private static void WriteZipTextEntry(System.IO.Compression.ZipArchive archive, string entryName, string content)
    {
        var entry = archive.CreateEntry(entryName);
        using var writer = new StreamWriter(entry.Open(), System.Text.Encoding.UTF8);
        writer.Write(content);
    }

    public void PostInfo(string message)
    {
        DiagnosticLogger.Shared.Info("UI", message);
        BannerInfo = message;
        BannerError = null;
        BannerNotification?.Invoke(message, false);
        RaiseStateChanged();
    }

    public void PostError(string message)
    {
        DiagnosticLogger.Shared.Error("UI", message);
        BannerError = message;
        BannerNotification?.Invoke(message, true);
        RaiseStateChanged();
    }

    private void RaiseDirectoryChanged()
    {
        DirectoryRevision++;
        DirectoryChanged?.Invoke();
    }

    private void RaiseLogsChangedThrottled()
    {
        var now = Environment.TickCount64;
        var prev = Interlocked.Read(ref _lastLogNotifyTicks);
        if (now - prev < 250) return;
        if (Interlocked.CompareExchange(ref _lastLogNotifyTicks, now, prev) == prev)
            LogsChanged?.Invoke();
    }

    private void RaiseStateChanged() => StateChanged?.Invoke();
}
