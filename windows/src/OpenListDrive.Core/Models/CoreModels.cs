using System.Text.Json.Serialization;
using OpenListDrive.Core.Paths;

namespace OpenListDrive.Core.Models;

public enum OperationMode { LocalServer, RemoteClient, Hybrid }
public enum SiteKind { LocalOpenList, RemoteOpenList, StandaloneWebDav }
public enum SiteAuthState { Authenticated, Unauthenticated, Expired, Unreachable }
public enum ProxyMode { System, None, CustomHttp, CustomSocks5 }
public enum AppThemePreference { System, Light, Dark }

public sealed class SiteProfile
{
    public Guid Id { get; set; } = Guid.NewGuid();
    public string Name { get; set; } = "本机 OpenList";
    public SiteKind Kind { get; set; } = SiteKind.LocalOpenList;
    public string BaseUrl { get; set; } = "http://127.0.0.1:5244";
    public string Username { get; set; } = "admin";
    public string RootPath { get; set; } = "/";
    public bool Enabled { get; set; } = true;
    public int LocalPort { get; set; } = 5244;
    public bool AllowLanAccess { get; set; } = false;
    public SiteAuthState AuthState { get; set; } = SiteAuthState.Unauthenticated;
    public DateTimeOffset? LastConnectedAt { get; set; }
    public DateTimeOffset CreatedAt { get; set; } = DateTimeOffset.UtcNow;
    public List<string> ReadOnlyStoragePaths { get; set; } = [];

    [JsonIgnore] public bool IsLocal => Kind == SiteKind.LocalOpenList;
    [JsonIgnore] public bool IsWebDav => Kind == SiteKind.StandaloneWebDav;
    [JsonIgnore] public bool BlocksSync => AuthState is SiteAuthState.Expired or SiteAuthState.Unauthenticated;

    [JsonIgnore]
    public Uri? WebDavEndpointUri
    {
        get
        {
            if (!Uri.TryCreate(BaseUrl, UriKind.Absolute, out var uri)) return null;
            if (IsWebDav)
                return uri.AbsoluteUri.EndsWith('/') ? uri : new Uri(uri.AbsoluteUri + "/");
            return new Uri(uri, "/dav/");
        }
    }

    public bool IsPathProtectedReadOnly(string remotePath)
    {
        var norm = OpenListPath.Normalize(remotePath);
        foreach (var raw in ReadOnlyStoragePaths)
        {
            var p = OpenListPath.Normalize(raw);
            if (p == "/" || norm == p || norm.StartsWith(p + "/", StringComparison.Ordinal))
                return true;
        }
        return false;
    }

    public static SiteProfile DefaultLocal(int port = 5244) => new()
    {
        Name = "本机 OpenList",
        Kind = SiteKind.LocalOpenList,
        BaseUrl = $"http://127.0.0.1:{port}",
        Username = "admin",
        RootPath = "/",
        LocalPort = port,
        Enabled = true
    };
}

public sealed record RemoteFileItem(
    string Name,
    string Path,
    string ParentPath,
    long Size,
    bool IsDir,
    DateTimeOffset? Modified,
    DateTimeOffset? Created,
    string Sign = "",
    string Thumb = "",
    int FileType = 0,
    Dictionary<string, string>? HashInfo = null,
    string? Provider = null,
    string? RawUrl = null,
    bool CanWrite = true)
{
    public (string Algorithm, string Value)? PreferredHash
    {
        get
        {
            if (HashInfo is null) return null;
            foreach (var algo in new[] { "sha256", "sha1", "md5", "quickxor" })
            {
                if (HashInfo.TryGetValue(algo, out var v) && !string.IsNullOrWhiteSpace(v))
                    return (algo, v.ToLowerInvariant());
            }
            return null;
        }
    }

    public string ContentVersionFingerprint
    {
        get
        {
            var h = PreferredHash;
            if (h is not null)
                return $"h:{h.Value.Algorithm}:{h.Value.Value}:{Size}";
            var mtimeMs = Modified?.ToUnixTimeMilliseconds() ?? 0;
            return $"m:{Size}:{mtimeMs}:{Sign}";
        }
    }
}

public sealed record DirectoryListing(
    string Path,
    IReadOnlyList<RemoteFileItem> Items,
    int Total,
    string Provider,
    bool CanWrite,
    string Readme = "");

public sealed record StorageMountInfo(
    int Id,
    string MountPath,
    string Driver,
    string Status,
    string Remark = "",
    bool Disabled = false,
    int Order = 0,
    int CacheExpiration = 30,
    bool WebProxy = false,
    bool EnableSign = false,
    long? TotalSpaceBytes = null,
    long? FreeSpaceBytes = null,
    string WebDavPolicy = "")
{
    public bool IsHealthy => !Disabled && string.Equals(Status, "work", StringComparison.OrdinalIgnoreCase);
    public long? UsedSpaceBytes => (TotalSpaceBytes is long t && FreeSpaceBytes is long f && t >= f) ? t - f : null;

    /// <summary>
    /// Drivers whose direct CDN 302 URLs reject WebDAV clients (like rclone) missing Cookie/Referer/UA headers
    /// unless OpenList proxies WebDAV traffic via `native_proxy`.
    /// </summary>
    public bool RequiresWebDavNativeProxy
    {
        get
        {
            if (Disabled) return false;
            var d = Driver ?? "";
            var needsProxy = d.Equals("Quark", StringComparison.OrdinalIgnoreCase)
                || d.Equals("QuarkOrUC", StringComparison.OrdinalIgnoreCase)
                || d.Equals("UC", StringComparison.OrdinalIgnoreCase)
                || d.StartsWith("BaiduNetdisk", StringComparison.OrdinalIgnoreCase)
                || d.StartsWith("115", StringComparison.OrdinalIgnoreCase);
            return needsProxy && !string.Equals(WebDavPolicy, "native_proxy", StringComparison.OrdinalIgnoreCase);
        }
    }
}

public sealed record UserAccountInfo(
    int Id,
    string Username,
    string BasePath,
    int Role,
    int PermissionMask,
    bool Disabled)
{
    public bool IsAdmin => Role == 2;
    public bool CanWrite => IsAdmin || (PermissionMask & (1 << 3)) != 0;
    public bool CanRename => IsAdmin || (PermissionMask & (1 << 4)) != 0;
    public bool CanMove => IsAdmin || (PermissionMask & (1 << 5)) != 0;
    public bool CanCopy => IsAdmin || (PermissionMask & (1 << 6)) != 0;
    public bool CanRemove => IsAdmin || (PermissionMask & (1 << 7)) != 0;
    public bool CanShare => IsAdmin || (PermissionMask & (1 << 14)) != 0;
}

public sealed class AppSettings
{
    // 1. General
    public OperationMode OperationMode { get; set; } = OperationMode.Hybrid;
    public bool LaunchAtLogin { get; set; } = false;
    public bool ShowSystemTrayIcon { get; set; } = true;
    public bool KeepRunningWhenWindowClosed { get; set; } = true;
    public AppThemePreference Theme { get; set; } = AppThemePreference.System;
    public bool HasCompletedOnboarding { get; set; } = false;

    // 2. Sync
    public int SyncIntervalSeconds { get; set; } = 30;
    public int MassDeleteThresholdCount { get; set; } = 20;
    public double MassDeleteThresholdRatio { get; set; } = 0.35;
    public bool AutoPauseOnAuthFailure { get; set; } = true;
    public bool PreserveConflictCopies { get; set; } = true;
    public bool VerifyChecksumWhenSupported { get; set; } = true;
    public List<string> DefaultIgnorePatterns { get; set; } = Rules.IgnoreRuleMatcher.DefaultPatterns.ToList();

    // 3. Transfers
    public string DefaultDownloadDirectory { get; set; } =
        System.IO.Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), "Downloads");
    public int MaxConcurrentUploads { get; set; } = 3;
    public int MaxConcurrentDownloads { get; set; } = 4;
    public int UploadSpeedLimitKBps { get; set; } = 0;
    public int DownloadSpeedLimitKBps { get; set; } = 0;
    public int MaxRetryCount { get; set; } = 3;
    public bool EnableResumableDownloads { get; set; } = true;

    // 4. Local Cache, Local Directory Index & Smart Media
    public double CacheLimitGB { get; set; } = 20.0;
    public int AutoEvictUnpinnedDays { get; set; } = 14;
    public bool EnableLocalDirectoryIndex { get; set; } = true;
    public int LocalIndexTtlSeconds { get; set; } = 180;
    public bool EnableSmartMediaSidecars { get; set; } = true;
    public bool EnableVideoFrameThumbnails { get; set; } = true;

    // 5. Windows Shell, Cloud Files & Virtual Disk
    public bool EnableExplorerContextMenu { get; set; } = true;
    public bool AutoConnectCloudSyncRoots { get; set; } = true;
    public bool AutoMountVirtualDrives { get; set; } = true;
    public bool EnableLanSharing { get; set; } = false;
    public string PublicShareBaseUrl { get; set; } = "";

    // 6. Network & Proxy
    public ProxyMode ProxyMode { get; set; } = ProxyMode.System;
    public string ProxyHost { get; set; } = "";
    public int ProxyPort { get; set; } = 7890;
    public int RequestTimeoutSeconds { get; set; } = 30;

    // 7. OpenList Kernel
    public bool LocalOpenListAutoStart { get; set; } = true;
    public int LocalOpenListPort { get; set; } = 5244;
    public bool LocalOpenListAllowLan { get; set; } = false;
    public bool AutoRestartOnCrash { get; set; } = true;
    public bool AutoBackupDatabaseBeforeKernelUpgrade { get; set; } = true;
    public string KernelReleaseChannel { get; set; } = "stable";

    // 8. Updates & Diagnostics
    public bool AutoCheckAppUpdates { get; set; } = true;
    public string AppUpdateFeedUrl { get; set; } = "https://api.github.com/repos/fufh28ncf29/OpenListDrive/releases/latest";
    public bool AutoCheckKernelUpdates { get; set; } = true;
    public bool EnableVerboseLogging { get; set; } = false;
}

public enum SyncItemState
{
    CloudOnly, Downloading, Synced, LocalModified, Uploading, Conflict, Error, DeletedLocally, DeletedRemotely
}

public enum SyncDirection
{
    Bidirectional, UploadOnly, AutoBackup, DownloadOnly
}

public enum SyncEngineStatus
{
    Idle, Syncing, PausedByUser, PausedAuthExpired, PausedMassDeleteGuard, Offline, Error
}

public sealed class IndexedFileRecord
{
    public string Id { get; set; } = Guid.NewGuid().ToString();
    public Guid SiteId { get; set; }
    public string RemotePath { get; set; } = "/";
    public string ParentId { get; set; } = "root";
    public string Name { get; set; } = "";
    public bool IsDir { get; set; }
    public long Size { get; set; }
    public DateTimeOffset? RemoteModified { get; set; }
    public DateTimeOffset? LocalModified { get; set; }
    public string ContentVersion { get; set; } = "";
    public string MetadataVersion { get; set; } = "1";
    public string? HashAlgorithm { get; set; }
    public string? HashValue { get; set; }
    public string? Provider { get; set; }
    public bool CanWrite { get; set; } = true;
    public SyncItemState SyncState { get; set; } = SyncItemState.CloudOnly;
    public bool IsPinnedOffline { get; set; }
    public string? LocalCachePath { get; set; }
    public DateTimeOffset? LastSyncedAt { get; set; }
    public string? LastError { get; set; }
    public long Generation { get; set; } = 1;

    public bool HasUnuploadedLocalData => SyncState is SyncItemState.LocalModified or SyncItemState.Uploading or SyncItemState.Conflict or SyncItemState.Error;
}

public sealed class FolderSyncTask
{
    public Guid Id { get; set; } = Guid.NewGuid();
    public Guid SiteId { get; set; }
    public string Name { get; set; } = "";
    public string LocalFolderPath { get; set; } = "";
    public string RemoteFolderPath { get; set; } = "/";
    public SyncDirection Direction { get; set; } = SyncDirection.Bidirectional;
    public bool Enabled { get; set; } = true;
    public List<string> SelectiveSubpaths { get; set; } = [];
    public List<string> IgnorePatterns { get; set; } = Rules.IgnoreRuleMatcher.DefaultPatterns.ToList();
    public int PollIntervalSeconds { get; set; } = 30;
    public DateTimeOffset? LastSyncAt { get; set; }
    public string LastStatus { get; set; } = "等待首次同步";
}

public sealed class SyncConflictRecord
{
    public Guid Id { get; set; } = Guid.NewGuid();
    public Guid SiteId { get; set; }
    public string OriginalPath { get; set; } = "";
    public string ConflictCopyPath { get; set; } = "";
    public string Reason { get; set; } = "";
    public DateTimeOffset DetectedAt { get; set; } = DateTimeOffset.UtcNow;
    public bool Resolved { get; set; }
}

public enum TransferKind { Upload, Download, CrossDriveCopy, CrossDriveMove }
public enum TransferState { Queued, Running, Verifying, Paused, Completed, Failed, Cancelled }
public enum TransferOrigin { FileBrowser, CloudFilesApi, WinFspVirtualDisk, FolderSync, ShellMenu }

public sealed class TransferTaskRecord
{
    public Guid Id { get; set; } = Guid.NewGuid();
    public TransferKind Kind { get; set; }
    public TransferOrigin Origin { get; set; } = TransferOrigin.FileBrowser;
    public string? OriginDetail { get; set; }
    public string FileName { get; set; } = "";
    public Guid? SourceSiteId { get; set; }
    public string SourcePath { get; set; } = "";
    public Guid? DestinationSiteId { get; set; }
    public string DestinationPath { get; set; } = "";
    public long TotalBytes { get; set; }
    public long CompletedBytes { get; set; }
    public double BytesPerSecond { get; set; }
    public TransferState State { get; set; } = TransferState.Queued;
    public int Priority { get; set; } = 0; // Higher runs first
    public int RetryCount { get; set; }
    public int MaxRetries { get; set; } = 3;
    public string? ExpectedHashAlgorithm { get; set; }
    public string? ExpectedHashValue { get; set; }
    public string? ErrorMessage { get; set; }
    public DateTimeOffset CreatedAt { get; set; } = DateTimeOffset.UtcNow;
    public DateTimeOffset UpdatedAt { get; set; } = DateTimeOffset.UtcNow;

    [JsonIgnore]
    public string OriginDisplayName => Origin switch
    {
        TransferOrigin.CloudFilesApi => "资源管理器云盘 (CFAPI)",
        TransferOrigin.WinFspVirtualDisk => string.IsNullOrEmpty(OriginDetail) ? "虚拟磁盘 (WinFsp)" : OriginDetail,
        TransferOrigin.FolderSync => "本地目录同步",
        TransferOrigin.ShellMenu => "右键菜单",
        _ => "文件浏览器"
    };

    public double Progress => TotalBytes > 0 ? Math.Clamp((double)CompletedBytes / TotalBytes, 0.0, 1.0) : (State == TransferState.Completed ? 1.0 : 0.0);
    public double? EstimatedSecondsRemaining => (State == TransferState.Running && BytesPerSecond > 1 && TotalBytes > CompletedBytes)
        ? (TotalBytes - CompletedBytes) / BytesPerSecond
        : null;
}

public sealed record CloudActivityEvent(
    DateTimeOffset Timestamp,
    TransferOrigin Origin,
    string Action,
    string Detail);

public sealed record AuditLogEntry(
    long Id,
    DateTimeOffset Timestamp,
    Guid? SiteId,
    string Category,
    string Action,
    string TargetPath,
    string Outcome,
    string Detail);

public sealed record RecentAccessItem(
    string RemotePath,
    string Name,
    bool IsDir,
    DateTimeOffset AccessedAt);
