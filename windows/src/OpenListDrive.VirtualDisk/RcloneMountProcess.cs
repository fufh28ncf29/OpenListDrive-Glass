using System.Diagnostics;
using System.Net;
using System.Net.Http.Headers;
using System.Net.Sockets;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using OpenListDrive.Core.Logging;
using OpenListDrive.Core.Models;
using OpenListDrive.Core.Paths;

namespace OpenListDrive.VirtualDisk;

public sealed record RcloneLiveStats(
    double SpeedBytesPerSec,
    long TotalBytesTransferred,
    int ActiveTransfers,
    int VfsPendingUploads,
    int Errors);

/// <summary>
/// Manages a single live `rclone.exe mount` child process backed by WinFsp 2.2,
/// passing all WebDAV &amp; RC credentials strictly via environment variables (zero plaintext secrets on disk or argv)
/// and providing live RC API stats, VFS refresh, and graceful shutdown.
/// </summary>
public sealed class RcloneMountProcess : IAsyncDisposable, IDisposable
{
    private readonly Process _process;
    private readonly HttpClient _rcHttp;
    private readonly int _rcPort;
    private readonly string _remoteRootPath;
    private readonly string _logFilePath;
    private bool _disposed;

    public VirtualDriveMountConfig Config { get; }
    public RcloneTunedPlan Plan { get; }
    public int ProcessId => _process.Id;
    public bool HasExited
    {
        get
        {
            try { return _process.HasExited; }
            catch { return true; }
        }
    }

    private RcloneMountProcess(
        VirtualDriveMountConfig config,
        RcloneTunedPlan plan,
        Process process,
        HttpClient rcHttp,
        int rcPort,
        string logFilePath)
    {
        Config = config;
        Plan = plan;
        _process = process;
        _rcHttp = rcHttp;
        _rcPort = rcPort;
        _remoteRootPath = OpenListPath.Normalize(config.RemoteRootPath);
        _logFilePath = logFilePath;
    }

    public static string? LocateRcloneExecutable()
    {
        var baseDir = AppContext.BaseDirectory;
        var candidates = new[]
        {
            Path.Combine(baseDir, "rclone.exe"),
            Path.Combine(baseDir, "rclone", "rclone.exe"),
            Path.Combine(baseDir, "bin", "rclone.exe")
        };
        foreach (var path in candidates)
        {
            if (File.Exists(path))
                return path;
        }

        // Fallback: search PATH
        var envPath = Environment.GetEnvironmentVariable("PATH") ?? "";
        foreach (var rawDir in envPath.Split(Path.PathSeparator, StringSplitOptions.RemoveEmptyEntries))
        {
            try
            {
                var p = Path.Combine(rawDir.Trim(), "rclone.exe");
                if (File.Exists(p))
                    return p;
            }
            catch { }
        }
        return null;
    }

    public static string? DetectVersion(string rcloneExePath)
    {
        try
        {
            var psi = new ProcessStartInfo(rcloneExePath)
            {
                UseShellExecute = false,
                CreateNoWindow = true,
                RedirectStandardOutput = true,
                RedirectStandardError = true
            };
            psi.ArgumentList.Add("version");
            using var proc = Process.Start(psi);
            if (proc is null) return null;
            var firstLine = proc.StandardOutput.ReadLine()?.Trim();
            proc.WaitForExit(3000);
            return string.IsNullOrWhiteSpace(firstLine) ? null : firstLine;
        }
        catch
        {
            return null;
        }
    }

    public static async Task<string> ObscurePasswordAsync(string rcloneExePath, string plainPassword, CancellationToken ct)
    {
        if (string.IsNullOrEmpty(plainPassword))
            return "";

        var psi = new ProcessStartInfo(rcloneExePath)
        {
            UseShellExecute = false,
            CreateNoWindow = true,
            RedirectStandardInput = true,
            RedirectStandardOutput = true,
            RedirectStandardError = true
        };
        psi.ArgumentList.Add("obscure");
        psi.ArgumentList.Add("-");

        using var proc = Process.Start(psi)
            ?? throw new InvalidOperationException("无法启动 rclone.exe obscure");

        // Write raw UTF-8 WITHOUT BOM and WITHOUT Windows CRLF (`\r\n`)!
        // `WriteLineAsync` appends `\r\n` on Windows, which caused `rclone obscure -` to embed `\r`
        // inside the obscured WebDAV password — triggering silent guest fallback & 403 on MKCOL/MOVE!
        await using (var writer = new StreamWriter(proc.StandardInput.BaseStream, new UTF8Encoding(encoderShouldEmitUTF8Identifier: false), leaveOpen: false))
        {
            await writer.WriteAsync(plainPassword);
            await writer.FlushAsync();
        }

        var output = (await proc.StandardOutput.ReadToEndAsync(ct)).Trim();
        var err = (await proc.StandardError.ReadToEndAsync(ct)).Trim();
        await proc.WaitForExitAsync(ct);

        if (proc.ExitCode != 0 || string.IsNullOrEmpty(output))
            throw new InvalidOperationException($"rclone obscure 失败 (exit={proc.ExitCode}): {err}");

        return output;
    }

    public static Uri NormalizeWebDavUrl(Uri rawUri)
    {
        var text = rawUri.AbsoluteUri;
        return text.EndsWith('/') ? rawUri : new Uri(text + "/");
    }

    public static async Task<RcloneMountProcess> StartAsync(
        string rcloneExePath,
        VirtualDriveMountConfig config,
        SiteProfile site,
        string? password,
        string cacheBaseDir,
        string logsDir,
        CancellationToken ct = default)
    {
        var rawWebDavUri = site.WebDavEndpointUri
            ?? throw new InvalidOperationException("站点缺少有效的 WebDAV 端点地址");
        var webDavUri = NormalizeWebDavUrl(rawWebDavUri);

        var cacheDir = !string.IsNullOrWhiteSpace(config.CustomCacheDir)
            ? config.CustomCacheDir!
            : Path.Combine(cacheBaseDir, "rclone-vfs");
        Directory.CreateDirectory(cacheDir);
        Directory.CreateDirectory(logsDir);

        var logFile = Path.Combine(logsDir, $"rclone-mount-{char.ToUpperInvariant(config.DriveLetter)}.log");
        var hw = RcloneHardwareProfile.Detect(cacheDir);
        var plan = RcloneAutoTuner.ComputePlan(config, hw);
        var rcPort = AllocateLoopbackPort();
        var rcUser = "oldrive";
        var rcPass = GenerateRandomSecret();

        var effectiveUser = string.IsNullOrWhiteSpace(site.Username) ? "admin" : site.Username.Trim();
        var obscuredPass = string.IsNullOrEmpty(password)
            ? ""
            : await ObscurePasswordAsync(rcloneExePath, password, ct);

        var args = RcloneAutoTuner.BuildWindowsMountArguments(config, plan, cacheDir, logFile, rcPort);

        var psi = new ProcessStartInfo(rcloneExePath)
        {
            UseShellExecute = false,
            CreateNoWindow = true,
            RedirectStandardOutput = false,
            RedirectStandardError = false
        };
        foreach (var arg in args)
            psi.ArgumentList.Add(arg);

        // Inject WebDAV and RC credentials strictly via environment variables (never in argv or on disk!)
        psi.Environment["RCLONE_CONFIG_OPENLIST_TYPE"] = "webdav";
        psi.Environment["RCLONE_CONFIG_OPENLIST_URL"] = webDavUri.AbsoluteUri;
        psi.Environment["RCLONE_CONFIG_OPENLIST_VENDOR"] = "other";
        if (!string.IsNullOrEmpty(effectiveUser))
            psi.Environment["RCLONE_CONFIG_OPENLIST_USER"] = effectiveUser;
        if (!string.IsNullOrEmpty(obscuredPass))
            psi.Environment["RCLONE_CONFIG_OPENLIST_PASS"] = obscuredPass;
        psi.Environment["RCLONE_RC_USER"] = rcUser;
        psi.Environment["RCLONE_RC_PASS"] = rcPass;

        DiagnosticLogger.Shared.Info("VirtualDisk",
            $"Launching rclone mount {char.ToUpperInvariant(config.DriveLetter)}: -> {webDavUri.AbsoluteUri} (user='{effectiveUser}', hasPass={!string.IsNullOrEmpty(obscuredPass)}, root='{config.RemoteRootPath}')");

        var proc = Process.Start(psi)
            ?? throw new InvalidOperationException("无法启动 rclone.exe 虚拟磁盘挂载进程");

        var rcHttp = new HttpClient
        {
            BaseAddress = new Uri($"http://127.0.0.1:{rcPort}"),
            Timeout = TimeSpan.FromSeconds(4)
        };
        var basicAuth = Convert.ToBase64String(Encoding.UTF8.GetBytes($"{rcUser}:{rcPass}"));
        rcHttp.DefaultRequestHeaders.Authorization = new AuthenticationHeaderValue("Basic", basicAuth);

        var instance = new RcloneMountProcess(config, plan, proc, rcHttp, rcPort, logFile);

        // Wait for the OS drive letter to materialize (up to 15 seconds)
        var letter = char.ToUpperInvariant(config.DriveLetter);
        var rootPath = $"{letter}:\\";
        var materialized = false;
        for (var i = 0; i < 75; i++)
        {
            if (proc.HasExited)
            {
                var exitCode = proc.ExitCode;
                var tail = ReadLogTail(logFile);
                await instance.DisposeAsync();
                throw new InvalidOperationException(
                    $"rclone 挂载盘符 {letter}: 启动后异常退出 (exit={exitCode})。{(string.IsNullOrWhiteSpace(tail) ? "" : $"日志：{tail}")}");
            }
            if (Directory.Exists(rootPath))
            {
                materialized = true;
                break;
            }
            await Task.Delay(200, ct);
        }

        if (!materialized)
        {
            var tail = ReadLogTail(logFile);
            await instance.QuitAsync(CancellationToken.None);
            instance.Dispose();
            throw new InvalidOperationException(
                $"rclone 挂载盘符 {letter}: 超时未就绪，已自动停止。{(string.IsNullOrWhiteSpace(tail) ? "" : $"日志：{tail}")}");
        }

        DiagnosticLogger.Shared.Info("VirtualDisk",
            $"Started rclone mount {letter}:\\ -> {config.RemoteRootPath} (pid={proc.Id}, rc=127.0.0.1:{rcPort}, {plan.SummaryLine})");
        return instance;
    }

    public async Task<RcloneLiveStats?> GetLiveStatsAsync(CancellationToken ct = default)
    {
        if (_disposed || HasExited) return null;
        try
        {
            using var statsContent = new StringContent("{}", Encoding.UTF8, "application/json");
            using var statsResp = await _rcHttp.PostAsync("/core/stats", statsContent, ct);
            if (!statsResp.IsSuccessStatusCode) return null;
            var statsJson = await statsResp.Content.ReadAsStringAsync(ct);
            using var doc = JsonDocument.Parse(statsJson);
            var root = doc.RootElement;

            var speed = root.TryGetProperty("speed", out var sp) && sp.ValueKind == JsonValueKind.Number ? sp.GetDouble() : 0;
            var bytes = root.TryGetProperty("bytes", out var by) && by.ValueKind == JsonValueKind.Number ? by.GetInt64() : 0;
            var transfers = root.TryGetProperty("transferring", out var tr) && tr.ValueKind == JsonValueKind.Array ? tr.GetArrayLength() : 0;
            var errors = root.TryGetProperty("errors", out var er) && er.ValueKind == JsonValueKind.Number ? er.GetInt32() : 0;

            var pending = 0;
            try
            {
                using var qContent = new StringContent("{}", Encoding.UTF8, "application/json");
                using var qResp = await _rcHttp.PostAsync("/vfs/queue", qContent, ct);
                if (qResp.IsSuccessStatusCode)
                {
                    var qJson = await qResp.Content.ReadAsStringAsync(ct);
                    using var qDoc = JsonDocument.Parse(qJson);
                    if (qDoc.RootElement.TryGetProperty("queue", out var qArr) && qArr.ValueKind == JsonValueKind.Array)
                        pending = qArr.GetArrayLength();
                }
            }
            catch { }

            return new RcloneLiveStats(speed, bytes, transfers, pending, errors);
        }
        catch
        {
            return null;
        }
    }

    public async Task RefreshRemoteParentAsync(string remotePath, CancellationToken ct = default)
    {
        if (_disposed || HasExited) return;
        try
        {
            var norm = OpenListPath.Normalize(remotePath);
            var parent = OpenListPath.Parent(norm);
            string relDir;
            if (_remoteRootPath == "/")
            {
                relDir = parent.TrimStart('/');
            }
            else if (parent.Equals(_remoteRootPath, StringComparison.OrdinalIgnoreCase))
            {
                relDir = "";
            }
            else if (parent.StartsWith(_remoteRootPath + "/", StringComparison.OrdinalIgnoreCase))
            {
                relDir = parent[(_remoteRootPath.Length + 1)..];
            }
            else
            {
                // Change happened outside this mount's subtree
                return;
            }

            var payload = JsonSerializer.Serialize(new Dictionary<string, object>
            {
                ["dir"] = relDir,
                ["_async"] = true
            });
            using var content = new StringContent(payload, Encoding.UTF8, "application/json");
            using var resp = await _rcHttp.PostAsync("/vfs/refresh", content, ct);
            if (resp.IsSuccessStatusCode)
                DiagnosticLogger.Shared.Info("VirtualDisk", $"Triggered rclone vfs/refresh dir='{relDir}' on {Config.DriveLetter}:");
        }
        catch { }
    }

    public async Task QuitAsync(CancellationToken ct = default)
    {
        if (HasExited) return;
        try
        {
            using var content = new StringContent("{}", Encoding.UTF8, "application/json");
            using var quitCts = CancellationTokenSource.CreateLinkedTokenSource(ct);
            quitCts.CancelAfter(TimeSpan.FromSeconds(3));
            _ = await _rcHttp.PostAsync("/core/quit", content, quitCts.Token);
        }
        catch { }

        try
        {
            using var waitCts = CancellationTokenSource.CreateLinkedTokenSource(ct);
            waitCts.CancelAfter(TimeSpan.FromSeconds(5));
            await _process.WaitForExitAsync(waitCts.Token);
        }
        catch { }

        if (!HasExited)
        {
            try { _process.Kill(entireProcessTree: true); } catch { }
            try { _process.WaitForExit(2000); } catch { }
        }
    }

    public void Dispose()
    {
        if (_disposed) return;
        _disposed = true;
        try { QuitAsync(CancellationToken.None).GetAwaiter().GetResult(); } catch { }
        _rcHttp.Dispose();
        _process.Dispose();
    }

    public async ValueTask DisposeAsync()
    {
        if (_disposed) return;
        _disposed = true;
        try { await QuitAsync(CancellationToken.None); } catch { }
        _rcHttp.Dispose();
        _process.Dispose();
    }

    private static int AllocateLoopbackPort()
    {
        using var listener = new TcpListener(IPAddress.Loopback, 0);
        listener.Start();
        var port = ((IPEndPoint)listener.LocalEndpoint).Port;
        listener.Stop();
        return port;
    }

    private static string GenerateRandomSecret()
    {
        var bytes = RandomNumberGenerator.GetBytes(24);
        return Convert.ToBase64String(bytes).Replace('+', '-').Replace('/', '_').TrimEnd('=');
    }

    private static string ReadLogTail(string logFilePath)
    {
        try
        {
            if (!File.Exists(logFilePath)) return "";
            using var fs = new FileStream(logFilePath, FileMode.Open, FileAccess.Read, FileShare.ReadWrite);
            using var sr = new StreamReader(fs, Encoding.UTF8);
            var all = sr.ReadToEnd();
            var lines = all.Split('\n', StringSplitOptions.RemoveEmptyEntries)
                .Select(l => l.Trim())
                .Where(l => !string.IsNullOrEmpty(l))
                .TakeLast(3);
            return string.Join(" | ", lines);
        }
        catch
        {
            return "";
        }
    }
}
