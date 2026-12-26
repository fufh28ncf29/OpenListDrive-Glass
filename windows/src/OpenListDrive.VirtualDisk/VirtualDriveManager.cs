using System.Collections.Concurrent;
using Fsp;
using OpenListDrive.Core.Logging;
using OpenListDrive.Core.Models;
using OpenListDrive.Core.Storage;
using OpenListDrive.SDK;

namespace OpenListDrive.VirtualDisk;

public enum VirtualMountBackend { WinFspNative, RcloneWinFsp }

public sealed record ActiveVirtualMount(
    VirtualDriveMountConfig Config,
    VirtualMountBackend Backend,
    OpenListVirtualFileSystem? FileSystem,
    DateTimeOffset MountedAt,
    string StatusMessage,
    RcloneTunedPlan? RclonePlan = null);

/// <summary>
/// Manages multiple concurrent REAL Windows Virtual Disk drive letters (O:, P:, Q:, R:, X:) via official Microsoft-signed WinFsp.
/// - Prefers the integrated auto-tuned `rclone mount` engine (`RcloneWinFsp`) for full-speed multi-threaded VFS streaming,
///   read-ahead, sparse disk cache, and write-back uploads.
/// - Retains the built-in `OpenListWinFspAdapter` (`WinFspNative`) as an automatic fallback when `rclone.exe` is unavailable.
/// - Verifies `Directory.Exists($"{letter}:\\")` before reporting mount success and cleanly unmounts on exit.
/// </summary>
public sealed class VirtualDriveManager : IDisposable
{
    private readonly MetadataDatabase _db;
    private readonly AppDataContainer _container;
    private readonly Func<Guid, OpenListClient?> _clientResolver;
    private readonly Func<Guid, SiteProfile?> _siteResolver;
    private readonly Func<Guid, string?>? _passwordResolver;
    private readonly ConcurrentDictionary<Guid, MountEntry> _mounts = new();
    private WinFspRuntime? _winFsp;

    private sealed record MountEntry(
        ActiveVirtualMount Mount,
        FileSystemHost? WinFspHost,
        RcloneMountProcess? RcloneProcess);

    public bool IsWinFspAvailable => _winFsp is not null || WinFspLocator.IsWinFspInstalled();
    public string? WinFspVersion { get; private set; }
    public string? RcloneExecutablePath { get; private set; }
    public string? RcloneVersion { get; private set; }
    public bool IsRcloneAvailable => !string.IsNullOrEmpty(RcloneExecutablePath) && File.Exists(RcloneExecutablePath);

    public event Action? MountsChanged;
    public event Action<CloudActivityEvent>? ActivityRecorded;
    public Action<Guid, string, string?>? CredentialsResynced { get; set; }
    public Func<string, Guid, string, TransferOrigin, string?, bool, Func<RemoteFileItem?, Task>?, Task>? EnqueueUploadTaskAsync { get; set; }

    public VirtualDriveManager(
        MetadataDatabase db,
        AppDataContainer container,
        Func<Guid, OpenListClient?> clientResolver,
        Func<Guid, SiteProfile?> siteResolver,
        Func<Guid, string?>? passwordResolver = null)
    {
        _db = db;
        _container = container;
        _clientResolver = clientResolver;
        _siteResolver = siteResolver;
        _passwordResolver = passwordResolver;
        RefreshWinFspDetection();
        RefreshRcloneDetection();
    }

    public void RefreshWinFspDetection()
    {
        if (_winFsp is not null) return;
        _winFsp = WinFspRuntime.TryLoad(out var ver);
        WinFspVersion = ver;
    }

    public void RefreshRcloneDetection()
    {
        var exe = RcloneMountProcess.LocateRcloneExecutable();
        if (!string.Equals(exe, RcloneExecutablePath, StringComparison.OrdinalIgnoreCase))
        {
            RcloneExecutablePath = exe;
            RcloneVersion = exe is not null ? RcloneMountProcess.DetectVersion(exe) : null;
        }
    }

    public IReadOnlyList<ActiveVirtualMount> ActiveMounts => _mounts.Values
        .Where(x => x.RcloneProcess is null || !x.RcloneProcess.HasExited)
        .Select(x => x.Mount)
        .OrderBy(m => m.Config.DriveLetter)
        .ToList();

    public IEnumerable<char> MountedDriveLetters => ActiveMounts.Select(m => m.Config.DriveLetter);

    public bool IsMounted(Guid mountId)
    {
        if (!_mounts.TryGetValue(mountId, out var entry))
            return false;
        if (entry.RcloneProcess is { HasExited: true })
        {
            _mounts.TryRemove(mountId, out _);
            entry.RcloneProcess.Dispose();
            MountsChanged?.Invoke();
            return false;
        }
        return true;
    }

    public static IReadOnlyList<char> GetAvailableDriveLetters()
    {
        var used = DriveInfo.GetDrives().Select(d => char.ToUpperInvariant(d.Name[0])).ToHashSet();
        var preferred = "OPQRSTUVWXYZNMKJIHGFE";
        return preferred.Where(c => !used.Contains(c)).ToList();
    }

    public async Task<ActiveVirtualMount> MountAsync(VirtualDriveMountConfig config, CancellationToken ct = default)
    {
        RefreshWinFspDetection();
        RefreshRcloneDetection();

        if (!IsWinFspAvailable)
        {
            throw new InvalidOperationException(
                "尚未检测到官方已签名 WinFsp 虚拟磁盘驱动。请先点击页面右上角「一键安装官方 WinFsp」或运行 `winget install WinFsp.WinFsp`，安装完成后即可挂载真实盘符。");
        }

        var letter = char.ToUpperInvariant(config.DriveLetter);
        if (letter < 'D' || letter > 'Z')
            throw new ArgumentException($"盘符 {letter}: 不受支持，请选择 D: 至 Z:");

        if (_mounts.Values.Any(m => char.ToUpperInvariant(m.Mount.Config.DriveLetter) == letter && m.Mount.Config.Id != config.Id))
            throw new InvalidOperationException($"盘符 {letter}: 已被另一个 OpenList 虚拟磁盘挂载");

        if (OperatingSystem.IsWindows() && Directory.Exists($"{letter}:\\"))
            throw new InvalidOperationException($"系统盘符 {letter}: 已被占用，请选择其他空闲盘符");

        var site = _siteResolver(config.SiteId);
        if (config.PreferRclone && IsRcloneAvailable && site?.WebDavEndpointUri is not null)
        {
            return await MountViaRcloneAsync(config, site, ct);
        }

        return await MountViaNativeWinFspAsync(config, ct);
    }

    private async Task<ActiveVirtualMount> MountViaRcloneAsync(
        VirtualDriveMountConfig config,
        SiteProfile site,
        CancellationToken ct)
    {
        var letter = char.ToUpperInvariant(config.DriveLetter);
        var password = _passwordResolver?.Invoke(config.SiteId);

        // Preflight WebDAV auth + `webdav_manage` permission bit before launching rclone so MKCOL/MOVE never hit 403!
        if (!site.IsWebDav && site.WebDavEndpointUri is { } davUri && _clientResolver(config.SiteId) is { } client)
        {
            var (ready, effectivePass, diag) = await client.EnsureWebDavWriteAccessAsync(
                davUri,
                site.Username,
                password,
                allowLocalAdminPasswordSync: site.IsLocal,
                ct);
            if (!string.IsNullOrEmpty(effectivePass) && !string.Equals(effectivePass, password, StringComparison.Ordinal))
            {
                password = effectivePass;
                CredentialsResynced?.Invoke(site.Id, effectivePass, client.CurrentToken);
            }
            if (ready)
                DiagnosticLogger.Shared.Info("VirtualDisk", $"WebDAV preflight OK for {letter}: -> {diag}");
            else
                DiagnosticLogger.Shared.Warn("VirtualDisk", $"WebDAV preflight warning for {letter}: -> {diag}");
        }

        var rcloneProc = await RcloneMountProcess.StartAsync(
            RcloneExecutablePath!,
            config,
            site,
            password,
            _container.VirtualDriveCacheDirectory(config.Id),
            _container.LogsDirectory,
            ct);

        var active = new ActiveVirtualMount(
            config,
            VirtualMountBackend.RcloneWinFsp,
            FileSystem: null,
            MountedAt: DateTimeOffset.UtcNow,
            StatusMessage: $"rclone + WinFsp 极速挂载中 ({letter}:\\ · {rcloneProc.Plan.SummaryLine})",
            RclonePlan: rcloneProc.Plan);

        _mounts[config.Id] = new MountEntry(active, null, rcloneProc);
        await _db.SaveVirtualDriveMountAsync(config, ct);
        MountsChanged?.Invoke();
        ActivityRecorded?.Invoke(new CloudActivityEvent(
            DateTimeOffset.Now,
            TransferOrigin.WinFspVirtualDisk,
            "rclone 虚拟磁盘已挂载",
            $"{letter}:\\ → {config.RemoteRootPath} ({rcloneProc.Plan.SummaryLine})"));
        return active;
    }

    private async Task<ActiveVirtualMount> MountViaNativeWinFspAsync(VirtualDriveMountConfig config, CancellationToken ct)
    {
        var letter = char.ToUpperInvariant(config.DriveLetter);
        var client = _clientResolver(config.SiteId)
            ?? throw new InvalidOperationException("目标 OpenList 站点尚未连接");

        var vfs = new OpenListVirtualFileSystem(config, client, _db, _container)
        {
            EnqueueUploadTaskAsync = EnqueueUploadTaskAsync
        };
        vfs.ActivityRecorded += ev => ActivityRecorded?.Invoke(ev);
        var adapter = new OpenListWinFspAdapter(vfs);
        var host = new FileSystemHost(adapter);

        var mountPoint = $"{letter}:";
        var status = host.Mount(mountPoint, Synchronized: true);
        if (status != 0)
        {
            host.Dispose();
            vfs.Dispose();
            throw new InvalidOperationException($"WinFsp 挂载盘符 {letter}: 失败（NTSTATUS = 0x{status:X8}）。请确认官方 WinFsp 服务已正常运行且盘符未被占用。");
        }

        // Verify the OS drive actually materialized before reporting success!
        var materialized = false;
        for (var i = 0; i < 15; i++)
        {
            if (Directory.Exists($"{letter}:\\")) { materialized = true; break; }
            await Task.Delay(120, ct);
        }

        if (!materialized)
        {
            try { host.Unmount(); host.Dispose(); } catch { }
            vfs.Dispose();
            throw new InvalidOperationException($"WinFsp 挂载返回成功，但系统未能检测到盘符 {letter}:\\，已自动回滚挂载。");
        }

        var active = new ActiveVirtualMount(
            config,
            VirtualMountBackend.WinFspNative,
            vfs,
            DateTimeOffset.UtcNow,
            $"WinFsp {WinFspVersion ?? ""} 虚拟磁盘运行中 ({letter}:\\ → {config.RemoteRootPath})");

        _mounts[config.Id] = new MountEntry(active, host, null);
        await _db.SaveVirtualDriveMountAsync(config, ct);
        MountsChanged?.Invoke();
        DiagnosticLogger.Shared.Info("VirtualDisk", $"Mounted native WinFsp virtual drive {letter}:\\ -> {config.RemoteRootPath}");
        return active;
    }

    /// <summary>
    /// Notifies all active virtual mounts for a site that a remote path changed (upload/rename/mkdir/delete),
    /// invalidating either the native VFS directory cache or rclone's VFS cache via RC `/vfs/refresh`.
    /// </summary>
    public void NotifyRemotePathChanged(Guid siteId, string remotePath)
    {
        foreach (var entry in _mounts.Values)
        {
            if (entry.Mount.Config.SiteId != siteId)
                continue;
            if (entry.Mount.FileSystem is { } fs)
            {
                fs.InvalidateRemoteParent(remotePath);
            }
            else if (entry.RcloneProcess is { HasExited: false } rc)
            {
                _ = Task.Run(() => rc.RefreshRemoteParentAsync(remotePath));
            }
        }
    }

    public async Task<RcloneLiveStats?> GetLiveStatsAsync(Guid mountId, CancellationToken ct = default)
    {
        if (_mounts.TryGetValue(mountId, out var entry) && entry.RcloneProcess is { HasExited: false } rc)
            return await rc.GetLiveStatsAsync(ct);
        return null;
    }

    public async Task UnmountAsync(Guid mountId, CancellationToken ct = default)
    {
        if (!_mounts.TryRemove(mountId, out var entry)) return;
        try
        {
            if (entry.RcloneProcess is { } rc)
            {
                await rc.QuitAsync(ct);
                rc.Dispose();
            }
            else if (entry.WinFspHost is { } host)
            {
                await Task.Run(() =>
                {
                    try { host.Unmount(); } catch { }
                    try { host.Dispose(); } catch { }
                }, ct);
            }
        }
        finally
        {
            entry.Mount.FileSystem?.Dispose();
            MountsChanged?.Invoke();
            DiagnosticLogger.Shared.Info("VirtualDisk",
                $"Unmounted {entry.Mount.Backend} virtual drive {entry.Mount.Config.DriveLetter}:\\");
        }
    }

    public void Dispose()
    {
        foreach (var id in _mounts.Keys.ToList())
            UnmountAsync(id).GetAwaiter().GetResult();
        _winFsp?.Dispose();
    }
}
