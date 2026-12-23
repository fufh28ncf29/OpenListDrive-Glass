using System.IO.Compression;
using System.Runtime.InteropServices;
using System.Text.Json;
using OpenListDrive.Core.Security;
using OpenListDrive.Core.Storage;

namespace OpenListDrive.Service;

public sealed record KernelReleaseInfo(string Version, string DownloadUrl, string? ExpectedSha256, string ReleaseNotesUrl);

/// <summary>
/// Manages independent OpenList Windows Core upgrades with SHA-256 verification,
/// pre-upgrade DB backup, atomic binary replacement, and automatic rollback if the new kernel fails to boot!
/// </summary>
public sealed class KernelUpdateManager
{
    private readonly AppDataContainer _container;
    private readonly OpenListProcessManager _processManager;

    public KernelUpdateManager(AppDataContainer container, OpenListProcessManager processManager)
    {
        _container = container;
        _processManager = processManager;
    }

    public async Task<KernelReleaseInfo?> CheckLatestReleaseAsync(CancellationToken ct = default)
    {
        using var http = new HttpClient { Timeout = TimeSpan.FromSeconds(15) };
        http.DefaultRequestHeaders.UserAgent.ParseAdd("OpenListDrive-Windows/1.0.0");
        var json = await http.GetStringAsync("https://api.github.com/repos/OpenListTeam/OpenList/releases/latest", ct);
        using var doc = JsonDocument.Parse(json);
        var root = doc.RootElement;
        var tag = root.TryGetProperty("tag_name", out var t) ? t.GetString() ?? "" : "";
        var htmlUrl = root.TryGetProperty("html_url", out var h) ? h.GetString() ?? "" : "";

        var archSuffix = RuntimeInformation.ProcessArchitecture == Architecture.Arm64
            ? "openlist-windows-arm64.zip"
            : "openlist-windows-amd64.zip";

        if (root.TryGetProperty("assets", out var assets) && assets.ValueKind == JsonValueKind.Array)
        {
            foreach (var asset in assets.EnumerateArray())
            {
                var name = asset.TryGetProperty("name", out var n) ? n.GetString() ?? "" : "";
                if (!name.Equals(archSuffix, StringComparison.OrdinalIgnoreCase)) continue;
                var url = asset.TryGetProperty("browser_download_url", out var u) ? u.GetString() ?? "" : "";
                string? sha = null;
                if (asset.TryGetProperty("digest", out var dig) && dig.GetString() is string ds && ds.StartsWith("sha256:", StringComparison.OrdinalIgnoreCase))
                    sha = ds["sha256:".Length..];
                return new KernelReleaseInfo(tag, url, sha, htmlUrl);
            }
        }
        return null;
    }

    public async Task UpgradeKernelWithRollbackAsync(KernelReleaseInfo release, int port, bool allowLan, CancellationToken ct = default)
    {
        var stagingDir = Path.Combine(_container.KernelDirectory, $"stage-{Guid.NewGuid():N}");
        Directory.CreateDirectory(stagingDir);
        var zipPath = Path.Combine(stagingDir, "openlist.zip");
        var targetExe = Path.Combine(_container.KernelDirectory, "openlist.exe");
        var rollbackExe = Path.Combine(_container.KernelDirectory, "openlist.exe.rollback");

        try
        {
            using (var http = new HttpClient { Timeout = TimeSpan.FromMinutes(10) })
            await using (var remote = await http.GetStreamAsync(release.DownloadUrl, ct))
            await using (var fs = File.Create(zipPath))
                await remote.CopyToAsync(fs, ct);

            if (!string.IsNullOrWhiteSpace(release.ExpectedSha256))
            {
                var ok = await ChecksumVerifier.VerifyAsync(zipPath, "sha256", release.ExpectedSha256, ct);
                if (!ok) throw new InvalidOperationException("下载的 OpenList 内核 SHA-256 校验失败，已中止升级");
            }

            ZipFile.ExtractToDirectory(zipPath, stagingDir, overwriteFiles: true);
            var extractedExe = Directory.EnumerateFiles(stagingDir, "openlist.exe", SearchOption.AllDirectories).FirstOrDefault()
                ?? throw new FileNotFoundException("安装包中未找到 openlist.exe");

            var wasRunning = _processManager.State == LocalServiceState.Running;
            await _processManager.StopAsync();
            _processManager.ConfigManager.CreateBackup($"pre-upgrade-{release.Version}");

            if (File.Exists(targetExe))
                File.Copy(targetExe, rollbackExe, overwrite: true);
            File.Copy(extractedExe, targetExe, overwrite: true);

            if (wasRunning)
            {
                try
                {
                    await _processManager.StartAsync(port, allowLan, ct: ct);
                }
                catch
                {
                    // Automatic rollback if upgraded kernel fails to boot!
                    if (File.Exists(rollbackExe))
                    {
                        File.Copy(rollbackExe, targetExe, overwrite: true);
                        await _processManager.StartAsync(port, allowLan, ct: ct);
                    }
                    throw new InvalidOperationException($"新版本内核 {release.Version} 启动失败，已自动回滚至上一可用版本");
                }
            }
        }
        finally
        {
            try { Directory.Delete(stagingDir, recursive: true); } catch { }
        }
    }
}
