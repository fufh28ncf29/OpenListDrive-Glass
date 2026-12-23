using System.Text.Json;

namespace OpenListDrive.Service;

public sealed record AppReleaseInfo(string Version, string ReleaseNotesUrl, string? InstallerDownloadUrl, string? ExpectedSha256);

/// <summary>
/// Independent Windows client update checker querying GitHub Releases (never silently upgrades OpenList kernel).
/// </summary>
public sealed class AppUpdateManager
{
    public const string CurrentVersion = "1.0.0";

    public async Task<AppReleaseInfo?> CheckForUpdatesAsync(string feedUrl, CancellationToken ct = default)
    {
        using var http = new HttpClient { Timeout = TimeSpan.FromSeconds(15) };
        http.DefaultRequestHeaders.UserAgent.ParseAdd("OpenListDrive-Windows/1.0.0");
        using var resp = await http.GetAsync(feedUrl, ct);
        if (resp.StatusCode == System.Net.HttpStatusCode.NotFound)
            return null; // No formal GitHub Release published yet -> up to date on current build
        resp.EnsureSuccessStatusCode();
        var json = await resp.Content.ReadAsStringAsync(ct);
        using var doc = JsonDocument.Parse(json);
        var root = doc.RootElement;
        var tag = (root.TryGetProperty("tag_name", out var t) ? t.GetString() ?? "" : "").TrimStart('v', 'V');
        if (string.IsNullOrEmpty(tag) || tag == CurrentVersion)
            return null;

        var htmlUrl = root.TryGetProperty("html_url", out var h) ? h.GetString() ?? "" : "";
        string? setupUrl = null;
        string? sha = null;
        if (root.TryGetProperty("assets", out var assets) && assets.ValueKind == JsonValueKind.Array)
        {
            foreach (var a in assets.EnumerateArray())
            {
                var name = a.TryGetProperty("name", out var n) ? n.GetString() ?? "" : "";
                if (name.EndsWith("Setup.exe", StringComparison.OrdinalIgnoreCase))
                {
                    setupUrl = a.TryGetProperty("browser_download_url", out var u) ? u.GetString() : null;
                    if (a.TryGetProperty("digest", out var dig) && dig.GetString() is string ds && ds.StartsWith("sha256:"))
                        sha = ds[7..];
                    break;
                }
            }
        }
        return new AppReleaseInfo(tag, htmlUrl, setupUrl, sha);
    }
}
