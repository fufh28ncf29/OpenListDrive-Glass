using System.Text.Json;
using OpenListDrive.Core.Models;

namespace OpenListDrive.Core.Storage;

/// <summary>
/// Site-isolated Windows application data directory layout (`%LOCALAPPDATA%\OpenListDrive`).
/// Guarantees strict isolation of credentials, caches, OpenList data, logs, and backups.
/// </summary>
public sealed class AppDataContainer
{
    public string RootDirectory { get; }
    public string ConfigDirectory => Path.Combine(RootDirectory, "Config");
    public string VaultDirectory => Path.Combine(ConfigDirectory, "Vault");
    public string DatabaseDirectory => Path.Combine(RootDirectory, "Database");
    public string DatabasePath => Path.Combine(DatabaseDirectory, "metadata.sqlite");
    public string LogsDirectory => Path.Combine(RootDirectory, "Logs");
    public string LocalOpenListDirectory => Path.Combine(RootDirectory, "LocalOpenList");
    public string LocalOpenListDataDirectory => Path.Combine(LocalOpenListDirectory, "data");
    public string BackupsDirectory => Path.Combine(LocalOpenListDirectory, "Backups");
    public string KernelDirectory => Path.Combine(RootDirectory, "Kernel");
    public string SitesDirectory => Path.Combine(RootDirectory, "Sites");
    public string DefaultCloudRootsDirectory =>
        Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), "OpenList Drive");

    public AppDataContainer(string? customRoot = null)
    {
        RootDirectory = string.IsNullOrWhiteSpace(customRoot)
            ? Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "OpenListDrive")
            : customRoot;
        EnsureBaseDirectories();
    }

    public void EnsureBaseDirectories()
    {
        Directory.CreateDirectory(RootDirectory);
        Directory.CreateDirectory(ConfigDirectory);
        Directory.CreateDirectory(VaultDirectory);
        Directory.CreateDirectory(DatabaseDirectory);
        Directory.CreateDirectory(LogsDirectory);
        Directory.CreateDirectory(LocalOpenListDirectory);
        Directory.CreateDirectory(LocalOpenListDataDirectory);
        Directory.CreateDirectory(BackupsDirectory);
        Directory.CreateDirectory(KernelDirectory);
        Directory.CreateDirectory(SitesDirectory);
    }

    public string SiteCacheDirectory(Guid siteId)
    {
        var dir = Path.Combine(SitesDirectory, siteId.ToString("D"), "Cache");
        Directory.CreateDirectory(dir);
        return dir;
    }

    public string VirtualDriveCacheDirectory(Guid mountId)
    {
        var dir = Path.Combine(SitesDirectory, "VirtualDrives", mountId.ToString("D"), "Cache");
        Directory.CreateDirectory(dir);
        return dir;
    }
}

/// <summary>
/// Atomic JSON configuration store for AppSettings and SiteProfiles.
/// </summary>
public sealed class ConfigurationStore
{
    private static readonly JsonSerializerOptions JsonOpts = new()
    {
        WriteIndented = true,
        PropertyNameCaseInsensitive = true
    };

    private readonly AppDataContainer _container;
    private readonly SemaphoreSlim _lock = new(1, 1);

    private string SettingsPath => Path.Combine(_container.ConfigDirectory, "settings.json");
    private string SitesPath => Path.Combine(_container.ConfigDirectory, "sites.json");

    public ConfigurationStore(AppDataContainer container) => _container = container;

    public async Task<AppSettings> LoadSettingsAsync(CancellationToken ct = default)
    {
        await _lock.WaitAsync(ct);
        try
        {
            if (!File.Exists(SettingsPath)) return new AppSettings();
            var json = await File.ReadAllTextAsync(SettingsPath, ct);
            return JsonSerializer.Deserialize<AppSettings>(json, JsonOpts) ?? new AppSettings();
        }
        catch
        {
            return new AppSettings();
        }
        finally
        {
            _lock.Release();
        }
    }

    public async Task SaveSettingsAsync(AppSettings settings, CancellationToken ct = default)
    {
        await _lock.WaitAsync(ct);
        try
        {
            var json = JsonSerializer.Serialize(settings, JsonOpts);
            await AtomicWriteAsync(SettingsPath, json, ct);
        }
        finally
        {
            _lock.Release();
        }
    }

    public async Task<List<SiteProfile>> LoadSitesAsync(CancellationToken ct = default)
    {
        await _lock.WaitAsync(ct);
        try
        {
            if (!File.Exists(SitesPath)) return [];
            var json = await File.ReadAllTextAsync(SitesPath, ct);
            return JsonSerializer.Deserialize<List<SiteProfile>>(json, JsonOpts) ?? [];
        }
        catch
        {
            return [];
        }
        finally
        {
            _lock.Release();
        }
    }

    public async Task SaveSitesAsync(IEnumerable<SiteProfile> sites, CancellationToken ct = default)
    {
        await _lock.WaitAsync(ct);
        try
        {
            var json = JsonSerializer.Serialize(sites.ToList(), JsonOpts);
            await AtomicWriteAsync(SitesPath, json, ct);
        }
        finally
        {
            _lock.Release();
        }
    }

    private static async Task AtomicWriteAsync(string path, string content, CancellationToken ct)
    {
        Directory.CreateDirectory(Path.GetDirectoryName(path)!);
        var tmp = path + ".tmp";
        await File.WriteAllTextAsync(tmp, content, ct);
        File.Move(tmp, path, overwrite: true);
    }
}
