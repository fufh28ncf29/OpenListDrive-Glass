using System.Reflection;
using System.Text.Json;
using System.Text.Json.Serialization;
using OpenListDrive.Core.Models;

namespace OpenListDrive.Core.Matrix;

public sealed record DriverCapabilities(
    string DriverName,
    string Category,
    bool SupportsWrite,
    bool SupportsMkdir,
    bool SupportsRename,
    bool SupportsAtomicMove,
    bool SupportsServerCopy,
    bool SupportsDelete,
    bool SupportsHash,
    IReadOnlyList<string> HashAlgorithms,
    bool HasReliableMtime,
    bool HasStableServerID,
    bool SupportsRangeDownload,
    bool SupportsResumableUpload,
    bool SupportsRecycleBin,
    bool SupportsFileHistory,
    int RecommendedPollIntervalSeconds,
    string Notes)
{
    public bool SupportsRead => true;
}

public sealed record EffectiveFileCapabilities(
    bool CanRead,
    bool CanWrite,
    bool CanAddChildren,
    bool CanRename,
    bool CanReparent,
    bool CanDelete,
    bool CanCopy,
    bool CanVerifyChecksum,
    bool CanUseRecycleBin);

/// <summary>
/// Loads the canonical cross-platform `shared/driver-capabilities.json` matrix shared with macOS.
/// Unknown drivers always fall back to a conservative policy (never assuming hashes or atomic moves).
/// </summary>
public static class DriverCapabilityMatrix
{
    private sealed class ManifestDto
    {
        [JsonPropertyName("drivers")]
        public List<DriverCapabilities> Drivers { get; set; } = [];
    }

    private static readonly Lazy<IReadOnlyList<DriverCapabilities>> KnownProfilesLazy = new(LoadProfiles);

    public static IReadOnlyList<DriverCapabilities> AllKnownProfiles => KnownProfilesLazy.Value;

    private static IReadOnlyList<DriverCapabilities> LoadProfiles()
    {
        var asm = Assembly.GetExecutingAssembly();
        using var stream = asm.GetManifestResourceStream("OpenListDrive.Shared.driver-capabilities.json");
        if (stream is null) return [];
        var opts = new JsonSerializerOptions { PropertyNameCaseInsensitive = true };
        var dto = JsonSerializer.Deserialize<ManifestDto>(stream, opts);
        return dto?.Drivers ?? [];
    }

    public static DriverCapabilities GetCapabilities(string? driverName)
    {
        var raw = driverName?.Trim() ?? string.Empty;
        if (string.IsNullOrEmpty(raw))
            return ConservativeUnknown("Unknown");

        var lower = raw.ToLowerInvariant();
        var exact = AllKnownProfiles.FirstOrDefault(p => p.DriverName.Equals(raw, StringComparison.OrdinalIgnoreCase));
        if (exact is not null) return exact;

        if (lower.Contains("local")) return FindByName("Local", raw);
        if (lower.Contains("s3") || lower.Contains("oss") || lower.Contains("cos") || lower.Contains("r2") || lower.Contains("minio"))
            return FindByName("S3", raw);
        if (lower.Contains("webdav") || lower.Contains("nextcloud") || lower.Contains("owncloud"))
            return FindByName("WebDav", raw);
        if (lower.Contains("smb")) return FindByName("SMB", raw);
        if (lower.Contains("sftp")) return FindByName("SFTP", raw);
        if (lower.Contains("ftp")) return FindByName("FTP", raw);
        if (lower.Contains("onedrive") || lower.Contains("sharepoint")) return FindByName("Onedrive", raw);
        if (lower.Contains("google")) return FindByName("GoogleDrive", raw);
        if (lower.Contains("dropbox")) return FindByName("Dropbox", raw);
        if (lower.Contains("aliyun")) return FindByName("AliyundriveOpen", raw);
        if (lower.Contains("baidu")) return FindByName("BaiduNetdisk", raw);
        if (lower.Contains("quark") || lower.Contains("uc")) return FindByName("Quark", raw);
        if (lower.Contains("115")) return FindByName("115 Cloud", raw);
        if (lower.Contains("123")) return FindByName("123Pan", raw);
        if (lower.Contains("189")) return FindByName("189CloudPC", raw);
        if (lower.Contains("139")) return FindByName("139Yun", raw);
        if (lower.Contains("pikpak")) return FindByName("PikPak", raw);
        if (lower.Contains("alias")) return FindByName("Alias", raw);
        if (lower.Contains("crypt")) return FindByName("Crypt", raw);
        if (lower.Contains("url") || lower.Contains("github") || lower.Contains("emby") || lower.Contains("strm") || lower.Contains("share"))
        {
            return new DriverCapabilities(
                raw, "readOnlyMedia", false, false, false, false, false, false, false, [],
                false, false, true, false, false, false, 300, "只读或分享类驱动，禁用写入和删除操作。");
        }

        return ConservativeUnknown(raw);
    }

    private static DriverCapabilities FindByName(string canonical, string fallbackRaw)
        => AllKnownProfiles.FirstOrDefault(p => p.DriverName.Equals(canonical, StringComparison.OrdinalIgnoreCase))
           ?? ConservativeUnknown(fallbackRaw);

    public static DriverCapabilities ConservativeUnknown(string name) => new(
        name, "unknown", true, true, true, false, false, true, false, [],
        false, false, true, false, false, false, 60,
        "未知 OpenList 驱动：采用保守策略（不假设稳定 ID、Hash、可靠 mtime 或原语移动）。");

    public static EffectiveFileCapabilities Effective(string? driverName, UserAccountInfo? user, bool directoryCanWrite)
    {
        var d = GetCapabilities(driverName);
        var uWrite = user?.CanWrite ?? true;
        var uRename = user?.CanRename ?? true;
        var uMove = user?.CanMove ?? true;
        var uCopy = user?.CanCopy ?? true;
        var uDel = user?.CanRemove ?? true;

        var canWrite = d.SupportsWrite && directoryCanWrite && uWrite;
        return new EffectiveFileCapabilities(
            CanRead: d.SupportsRead,
            CanWrite: canWrite,
            CanAddChildren: d.SupportsMkdir && directoryCanWrite && uWrite,
            CanRename: d.SupportsRename && directoryCanWrite && uRename,
            CanReparent: (d.SupportsAtomicMove || d.SupportsWrite) && directoryCanWrite && uMove,
            CanDelete: d.SupportsDelete && directoryCanWrite && uDel,
            CanCopy: uCopy,
            CanVerifyChecksum: d.SupportsHash,
            CanUseRecycleBin: d.SupportsRecycleBin);
    }
}
