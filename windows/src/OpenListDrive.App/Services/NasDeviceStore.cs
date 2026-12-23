using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using OpenListDrive.SDK;

namespace OpenListDrive.App.Services;

public sealed class NasDeviceConfig
{
    public string DeviceId { get; set; } = Guid.NewGuid().ToString("N");
    public string Name { get; set; } = "家庭群晖 NAS";
    public Guid? LinkedOpenListSiteId { get; set; }

    // Candidate endpoints (LAN -> Tailscale -> Public HTTPS)
    public string OpenListLanUrl { get; set; } = "";
    public string OpenListTailscaleUrl { get; set; } = "";
    public string OpenListPublicUrl { get; set; } = "";
    public string? ManualRouteKind { get; set; } // null=auto, "Lan", "Tailscale", "PublicHttps"

    // DSM (independent session & encrypted credential + LanStash QuickConnect ID)
    public string DsmLanUrl { get; set; } = "";
    public string DsmTailscaleUrl { get; set; } = "";
    public string DsmQuickConnectId { get; set; } = "";
    public string DsmUsername { get; set; } = "";
    public string DsmPasswordProtected { get; set; } = "";
    public string DsmDeviceId { get; set; } = "";

    // qBittorrent (independent session & encrypted credential)
    public string QbLanUrl { get; set; } = "";
    public string QbTailscaleUrl { get; set; } = "";
    public string QbUsername { get; set; } = "";
    public string QbPasswordProtected { get; set; } = "";

    // Tailscale optional read-only API token (DPAPI encrypted; never bundled!)
    public string TailscaleTailnet { get; set; } = "-";
    public string TailscaleApiTokenProtected { get; set; } = "";
}

/// <summary>
/// Additive NAS device & multi-service store with Windows DPAPI credential isolation and automatic backup.
/// Preserves all existing OpenList site IDs and supports clean rollback by deleting `nas-devices.json`.
/// </summary>
public sealed class NasDeviceStore
{
    public static NasDeviceStore Shared { get; } = new();

    private readonly string _filePath;
    private readonly List<NasDeviceConfig> _devices = new();
    private readonly object _lock = new();

    private NasDeviceStore()
    {
        var dir = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "OpenListDrive");
        Directory.CreateDirectory(dir);
        _filePath = Path.Combine(dir, "nas-devices.json");
        Load();
    }

    public IReadOnlyList<NasDeviceConfig> Devices { get { lock (_lock) return _devices.ToList(); } }

    public void Upsert(NasDeviceConfig config)
    {
        lock (_lock)
        {
            var idx = _devices.FindIndex(d => d.DeviceId == config.DeviceId);
            if (idx >= 0) _devices[idx] = config;
            else _devices.Add(config);
            SaveLocked();
        }
    }

    public void Remove(string deviceId)
    {
        lock (_lock)
        {
            _devices.RemoveAll(d => d.DeviceId == deviceId);
            SaveLocked();
        }
    }

    public static string ProtectSecret(string plain)
    {
        if (string.IsNullOrEmpty(plain)) return "";
        try
        {
            var raw = Encoding.UTF8.GetBytes(plain);
            var enc = ProtectedData.Protect(raw, null, DataProtectionScope.CurrentUser);
            return Convert.ToBase64String(enc);
        }
        catch { return ""; }
    }

    public static string UnprotectSecret(string cipher)
    {
        if (string.IsNullOrWhiteSpace(cipher)) return "";
        try
        {
            var raw = Convert.FromBase64String(cipher);
            var dec = ProtectedData.Unprotect(raw, null, DataProtectionScope.CurrentUser);
            return Encoding.UTF8.GetString(dec);
        }
        catch { return ""; }
    }

    public static string NormalizeUrl(string raw, bool preferHttps = false)
    {
        var s = (raw ?? "").Trim().TrimEnd('/');
        if (string.IsNullOrEmpty(s)) return "";
        if (!s.Contains("://", StringComparison.Ordinal))
            s = (preferHttps ? "https://" : "http://") + s;
        return s;
    }

    public static List<NasEndpointConfig> BuildEndpoints(string prefix, string lan, string ts, string pub = "")
    {
        var list = new List<NasEndpointConfig>();
        var nLan = NormalizeUrl(lan);
        var nTs = NormalizeUrl(ts);
        var nPub = NormalizeUrl(pub, preferHttps: true);
        if (!string.IsNullOrWhiteSpace(nLan)) list.Add(new NasEndpointConfig($"{prefix}-lan", NasEndpointKind.Lan, nLan));
        if (!string.IsNullOrWhiteSpace(nTs)) list.Add(new NasEndpointConfig($"{prefix}-ts", NasEndpointKind.Tailscale, nTs));
        if (!string.IsNullOrWhiteSpace(nPub)) list.Add(new NasEndpointConfig($"{prefix}-pub", NasEndpointKind.PublicHttps, nPub));
        return list;
    }

    private void Load()
    {
        lock (_lock)
        {
            _devices.Clear();
            if (!File.Exists(_filePath)) return;
            try
            {
                var json = File.ReadAllText(_filePath);
                var parsed = JsonSerializer.Deserialize<List<NasDeviceConfig>>(json);
                if (parsed is not null) _devices.AddRange(parsed);
            }
            catch { }
        }
    }

    private void SaveLocked()
    {
        try
        {
            if (File.Exists(_filePath))
                File.Copy(_filePath, _filePath + ".bak", overwrite: true);
            var tmp = _filePath + ".tmp";
            File.WriteAllText(tmp, JsonSerializer.Serialize(_devices, new JsonSerializerOptions { WriteIndented = true }));
            File.Move(tmp, _filePath, overwrite: true);
        }
        catch { }
    }
}
