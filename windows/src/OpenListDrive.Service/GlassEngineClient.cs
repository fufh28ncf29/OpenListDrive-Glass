using System.Diagnostics;
using System.Net.Http.Headers;
using System.Text;
using System.Text.Json;
using OpenListDrive.Core.Storage;

namespace OpenListDrive.Service;

/// <summary>
/// Thin Windows client & lifecycle supervisor for the unified Go backend (`engine-go` / `glass-engine.exe`).
/// Launches bundled `glass-engine.exe` on localhost loopback with an ephemeral bearer token and provides
/// unified multi-source lyrics (LRCLIB + NetEase + QQ), book highlights, progress, and scraper APIs.
/// </summary>
public sealed class GlassEngineClient : IDisposable
{
    private readonly AppDataContainer _container;
    private readonly HttpClient _http = new() { Timeout = TimeSpan.FromSeconds(12) };
    private readonly SemaphoreSlim _startGate = new(1, 1);
    private Process? _process;

    public int Port { get; private set; }
    public string Token { get; private set; } = "";
    public bool IsRunning => _process is { HasExited: false } && Port > 0;
    public string BaseUrl => Port > 0 ? $"http://127.0.0.1:{Port}" : "";

    public sealed record LyricsLineDto(long TimeMs, string Text, string Translation);
    public sealed record LyricsResultDto(string Source, List<LyricsLineDto> Lines);
    public sealed record BookHighlightDto(string Id, string SiteId, string RemotePath, string Cfi, string Color, string Quote, string Note, string Chapter, double CreatedAt);

    public GlassEngineClient(AppDataContainer container) => _container = container;

    public async Task<bool> EnsureStartedAsync(CancellationToken ct = default)
    {
        if (IsRunning) return true;
        await _startGate.WaitAsync(ct);
        try
        {
            if (IsRunning) return true;
            var exe = FindEngineExecutable();
            if (exe is null) return false;

            var psi = new ProcessStartInfo(exe)
            {
                Arguments = $"--data \"{_container.RootDirectory}\" --port 0",
                UseShellExecute = false,
                CreateNoWindow = true,
                RedirectStandardOutput = true,
                RedirectStandardError = true
            };
            var proc = Process.Start(psi);
            if (proc is null) return false;

            using var timeoutCts = CancellationTokenSource.CreateLinkedTokenSource(ct);
            timeoutCts.CancelAfter(TimeSpan.FromSeconds(5));
            while (!proc.HasExited && !timeoutCts.IsCancellationRequested)
            {
                var line = await proc.StandardOutput.ReadLineAsync(timeoutCts.Token);
                if (line is null) break;
                if (line.StartsWith("READY ", StringComparison.Ordinal))
                {
                    foreach (var part in line.Split(' ', StringSplitOptions.RemoveEmptyEntries))
                    {
                        if (part.StartsWith("port=", StringComparison.Ordinal) && int.TryParse(part[5..], out var p)) Port = p;
                        else if (part.StartsWith("token=", StringComparison.Ordinal)) Token = part[6..];
                    }
                    _process = proc;
                    return Port > 0;
                }
            }
            try { proc.Kill(entireProcessTree: true); } catch { }
            return false;
        }
        catch { return false; }
        finally { _startGate.Release(); }
    }

    private string? FindEngineExecutable()
    {
        var candidates = new[]
        {
            Path.Combine(AppContext.BaseDirectory, "Binaries", "glass-engine.exe"),
            Path.Combine(AppContext.BaseDirectory, "glass-engine.exe"),
            Path.Combine(_container.RootDirectory, "bin", "glass-engine.exe")
        };
        return candidates.FirstOrDefault(File.Exists);
    }

    private HttpRequestMessage CreateRequest(HttpMethod method, string pathAndQuery, object? jsonBody = null)
    {
        var req = new HttpRequestMessage(method, BaseUrl + pathAndQuery);
        if (!string.IsNullOrEmpty(Token))
            req.Headers.Authorization = new AuthenticationHeaderValue("Bearer", Token);
        if (jsonBody is not null)
            req.Content = new StringContent(JsonSerializer.Serialize(jsonBody), Encoding.UTF8, "application/json");
        return req;
    }

    public async Task<LyricsResultDto?> FetchOnlineLyricsAsync(string artist, string title, string fileName, bool enableChineseSources = true, CancellationToken ct = default)
    {
        if (!await EnsureStartedAsync(ct)) return null;
        try
        {
            var q = $"/v1/music/lyrics?artist={Uri.EscapeDataString(artist ?? "")}&title={Uri.EscapeDataString(title ?? "")}&filename={Uri.EscapeDataString(fileName ?? "")}&netease={(enableChineseSources ? "1" : "0")}";
            using var req = CreateRequest(HttpMethod.Get, q);
            using var resp = await _http.SendAsync(req, ct);
            if (!resp.IsSuccessStatusCode) return null;
            using var doc = JsonDocument.Parse(await resp.Content.ReadAsStringAsync(ct));
            var src = doc.RootElement.TryGetProperty("source", out var s) ? s.GetString() ?? "none" : "none";
            var lines = new List<LyricsLineDto>();
            if (doc.RootElement.TryGetProperty("lines", out var arr) && arr.ValueKind == JsonValueKind.Array)
            {
                foreach (var el in arr.EnumerateArray())
                {
                    var t = el.TryGetProperty("time_ms", out var tm) ? tm.GetInt64() : 0;
                    var tx = el.TryGetProperty("text", out var txt) ? txt.GetString() ?? "" : "";
                    var tr = el.TryGetProperty("translation", out var trl) ? trl.GetString() ?? "" : "";
                    if (!string.IsNullOrWhiteSpace(tx)) lines.Add(new LyricsLineDto(t, tx, tr));
                }
            }
            return new LyricsResultDto(src, lines);
        }
        catch { return null; }
    }

    public async Task SaveBookHighlightAsync(BookHighlightDto highlight, CancellationToken ct = default)
    {
        if (!await EnsureStartedAsync(ct)) return;
        try
        {
            using var req = CreateRequest(HttpMethod.Post, "/v1/books/highlights", new
            {
                id = highlight.Id,
                site_id = highlight.SiteId,
                remote_path = highlight.RemotePath,
                cfi = highlight.Cfi,
                color = highlight.Color,
                quote = highlight.Quote,
                note = highlight.Note,
                chapter = highlight.Chapter,
                created_at = highlight.CreatedAt
            });
            using var _ = await _http.SendAsync(req, ct);
        }
        catch { }
    }

    public void Stop()
    {
        try
        {
            if (_process is { HasExited: false })
                _process.Kill(entireProcessTree: true);
        }
        catch { }
        _process?.Dispose();
        _process = null;
        Port = 0;
    }

    public void Dispose()
    {
        Stop();
        _http.Dispose();
        _startGate.Dispose();
    }
}
