namespace OpenListDrive.Core.Models;

/// <summary>
/// Strictly distinguishes link reachability scopes so localhost-only links are NEVER misrepresented as public shares.
/// </summary>
public enum ShareLinkScope
{
    LocalhostOnly,
    LanNetwork,
    PublicInternet,
    DriverNative,
    DirectTempDownload
}

public sealed class ShareRecord
{
    public Guid Id { get; set; } = Guid.NewGuid();
    public Guid SiteId { get; set; }
    public string RemotePath { get; set; } = "/";
    public string ItemName { get; set; } = "";
    public bool IsDir { get; set; }
    public ShareLinkScope Scope { get; set; } = ShareLinkScope.LocalhostOnly;
    public string ShareUrl { get; set; } = "";
    public string? PasswordHash { get; set; }
    public bool HasPassword { get; set; }
    public DateTimeOffset? ExpiresAt { get; set; }
    public int MaxDownloads { get; set; } = 0; // 0 = unlimited
    public int DownloadCount { get; set; } = 0;
    public bool AllowDownload { get; set; } = true;
    public bool Revoked { get; set; } = false;
    public string? BackendRef { get; set; }
    public DateTimeOffset CreatedAt { get; set; } = DateTimeOffset.UtcNow;

    public bool IsExpired => ExpiresAt.HasValue && DateTimeOffset.UtcNow >= ExpiresAt.Value;
    public bool IsDownloadLimitReached => MaxDownloads > 0 && DownloadCount >= MaxDownloads;
    public bool IsActive => !Revoked && !IsExpired && !IsDownloadLimitReached;

    public string ScopeDisplayName => Scope switch
    {
        ShareLinkScope.LocalhostOnly => "仅本机可访问 (localhost)",
        ShareLinkScope.LanNetwork => "局域网分享 (LAN)",
        ShareLinkScope.PublicInternet => "公网可访问链接",
        ShareLinkScope.DriverNative => "网盘原生分享链接",
        ShareLinkScope.DirectTempDownload => "临时下载直链",
        _ => "未知"
    };
}

/// <summary>
/// Configuration for a Windows Cloud Files API (CFAPI) Sync Root in File Explorer's navigation pane.
/// </summary>
public sealed class CloudSyncRootConfig
{
    public Guid Id { get; set; } = Guid.NewGuid();
    public Guid SiteId { get; set; }
    public string DisplayName { get; set; } = "OpenList Drive";
    public string LocalRootPath { get; set; } = "";
    public string RemoteRootPath { get; set; } = "/";
    public bool Enabled { get; set; } = true;
    public bool AutoConnectOnLaunch { get; set; } = true;
    public bool DehydrateUnpinnedAfterDays { get; set; } = true;
    public string SyncRootIdentifier => $"OpenListDrive!{Environment.UserName}!{Id:N}";
}

/// <summary>
/// Auto-tuning performance preset for the integrated rclone VFS virtual disk engine.
/// </summary>
public enum RcloneMountPreset
{
    /// <summary>Balanced full VFS cache with adaptive read-ahead and multi-thread streaming (recommended default).</summary>
    Streaming,
    /// <summary>Minimal local disk usage (`vfs-cache-mode writes`) for small SSDs.</summary>
    LightCache,
    /// <summary>Aggressive read-ahead, larger chunks, and higher concurrency for 4K remux / bulk transfers.</summary>
    HighThroughput
}

/// <summary>
/// Configuration for an independent WinFsp / rclone virtual disk mount (e.g. O:, P:, Q:, R:, X:).
/// Strictly mutually exclusive with CFAPI sync roots and folder sync tasks on the same path.
/// </summary>
public sealed class VirtualDriveMountConfig
{
    public Guid Id { get; set; } = Guid.NewGuid();
    public Guid SiteId { get; set; }
    public char DriveLetter { get; set; } = 'O';
    public string VolumeLabel { get; set; } = "OpenList Drive";
    public string RemoteRootPath { get; set; } = "/";
    public bool ReadOnly { get; set; } = false;
    public bool AutoMountOnLaunch { get; set; } = false;
    public bool EnableWriteCache { get; set; } = true;
    public long MaxCacheMegabytes { get; set; } = 4096;
    public bool AutoReconnect { get; set; } = true;
    public RcloneMountPreset RclonePreset { get; set; } = RcloneMountPreset.Streaming;
    public bool UseNetworkMode { get; set; } = true;
    public bool PreferRclone { get; set; } = true;
    public string? CustomCacheDir { get; set; }
}
