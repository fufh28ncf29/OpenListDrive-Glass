using System.Diagnostics;
using System.Net.Http.Headers;
using System.Text;
using System.Text.Json;
using OpenListDrive.Core.Logging;
using OpenListDrive.Core.Media;
using OpenListDrive.Core.Storage;

namespace OpenListDrive.Service;

/// <summary>
/// Windows client & watchdog supervisor for the unified local Go backend (`engine-go` / `glass-engine.exe`).
/// Guarantees independent local execution alongside OpenList, ephemeral bearer-token auth,
/// exponential-backoff crash recovery, keyset-paginated queries, and `.glass/` serverless sync APIs.
/// </summary>
public sealed class GlassEngineClient : IDisposable
{
    private readonly AppDataContainer _container;
    private readonly HttpClient _http = new(new SocketsHttpHandler { UseProxy = false, PooledConnectionLifetime = TimeSpan.FromMinutes(5) }) { Timeout = TimeSpan.FromSeconds(15) };
    private readonly HttpClient _longHttp = new(new SocketsHttpHandler { UseProxy = false, PooledConnectionLifetime = TimeSpan.FromMinutes(5) }) { Timeout = TimeSpan.FromMinutes(3) };
    private readonly SemaphoreSlim _startGate = new(1, 1);
    private Process? _process;
    private volatile bool _stopping;
    private int _restartAttempts;
    private const int MaxAutoRestarts = 5;

    public int Port { get; private set; }
    public string Token { get; private set; } = "";
    public int SchemaVersion { get; private set; }
    public string DeviceId { get; }
    public bool IsRunning => _process is { HasExited: false } && Port > 0;
    public string BaseUrl => Port > 0 ? $"http://127.0.0.1:{Port}" : "";

    public sealed record LyricsLineDto(long TimeMs, long EndTimeMs, string Text, string Translation, IReadOnlyList<LyricSyllable> Syllables);
    public sealed record LyricsResultDto(string Source, bool HasKaraoke, List<LyricsLineDto> Lines);
    public sealed record BookHighlightDto(string Id, string SiteId, string RemotePath, string Cfi, string Color, string Quote, string Note, string Chapter, double CreatedAt);
    public sealed record PagedIndexDto(List<JsonElement> Items, int TotalCount, bool HasMore, string NextCursor);
    public sealed record SyncDeltaExportDto(string CloudPath, long EndSeq, int Count, string Jsonl);
    public sealed record RenamePlanItemDto(string DirPath, string OldPath, string NewPath, string SrcName, string NewName, bool IsSidecar, string MediaType, string CanonicalTitle, string Year, int Season, int Episode);
    public sealed record RenameApplyResultDto(int Renamed, int Failed, int Scraped, List<string> Errors);
    public sealed record WyzieSubtitleDto(string Id, string Url, string Format, string Language, string Display, string Source);
    public sealed record DanmakuEpisodeDto(long AnimeId, string AnimeTitle, long EpisodeId, string EpisodeTitle, string Type);
    public sealed record SkipConfigDto(string ScopeKey, int IntroSec, int OutroSec);

    public GlassEngineClient(AppDataContainer container)
    {
        _container = container;
        DeviceId = $"win-{Environment.MachineName.ToLowerInvariant()}";
    }

    public async Task<bool> EnsureStartedAsync(CancellationToken ct = default)
    {
        if (IsRunning) return true;
        if (_stopping) return false;

        await _startGate.WaitAsync(ct);
        try
        {
            if (IsRunning) return true;
            var exe = FindEngineExecutable();
            if (exe is null) return false;

            var psi = new ProcessStartInfo(exe)
            {
                Arguments = $"--data \"{_container.RootDirectory}\" --port 0 --device \"{DeviceId}\"",
                UseShellExecute = false,
                CreateNoWindow = true,
                RedirectStandardOutput = true,
                RedirectStandardError = true
            };
            // Forward Windows WinINET system proxy (Clash/v2rayN/etc.) to Go engine so TMDB/Bangumi/LRCLIB work seamlessly!
            try
            {
                var probeTarget = new Uri("https://api.themoviedb.org/3/configuration");
                var sysProxy = System.Net.WebRequest.GetSystemWebProxy();
                if (sysProxy is not null && !sysProxy.IsBypassed(probeTarget))
                {
                    var proxyUri = sysProxy.GetProxy(probeTarget);
                    if (proxyUri is not null && !string.Equals(proxyUri.Host, probeTarget.Host, StringComparison.OrdinalIgnoreCase))
                    {
                        var pStr = proxyUri.AbsoluteUri.TrimEnd('/');
                        psi.Environment["HTTPS_PROXY"] = pStr;
                        psi.Environment["HTTP_PROXY"] = pStr;
                        psi.Environment["NO_PROXY"] = "127.0.0.1,localhost,::1,10.0.0.0/8,172.16.0.0/12,192.168.0.0/16";
                        DiagnosticLogger.Shared.Info("GlassEngine", $"Inherited Windows system proxy for engine-go: {pStr}");
                    }
                }
            }
            catch { }
            var proc = Process.Start(psi);
            if (proc is null) return false;
            proc.EnableRaisingEvents = true;

            using var timeoutCts = CancellationTokenSource.CreateLinkedTokenSource(ct);
            timeoutCts.CancelAfter(TimeSpan.FromSeconds(6));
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
                    _restartAttempts = 0;
                    proc.Exited += OnEngineExitedUnexpectedly;
                    DiagnosticLogger.Shared.Info("GlassEngine", $"Started local engine-go on 127.0.0.1:{Port}");
                    _ = ProbeHealthAsync(CancellationToken.None);
                    return Port > 0;
                }
            }
            try { proc.Kill(entireProcessTree: true); } catch { }
            return false;
        }
        catch (Exception ex)
        {
            DiagnosticLogger.Shared.Warn("GlassEngine", $"Start failed: {ex.Message}");
            return false;
        }
        finally { _startGate.Release(); }
    }

    private void OnEngineExitedUnexpectedly(object? sender, EventArgs e)
    {
        if (_stopping) return;
        Port = 0;
        var attempt = Interlocked.Increment(ref _restartAttempts);
        if (attempt > MaxAutoRestarts)
        {
            DiagnosticLogger.Shared.Error("GlassEngine", $"Engine crashed {attempt} times; halting auto-restart.");
            return;
        }
        var backoffMs = Math.Min(15000, 500 * (1 << (attempt - 1)));
        DiagnosticLogger.Shared.Warn("GlassEngine", $"Engine exited unexpectedly; auto-restarting in {backoffMs}ms (attempt {attempt}/{MaxAutoRestarts})");
        _ = Task.Run(async () =>
        {
            await Task.Delay(backoffMs);
            if (!_stopping) await EnsureStartedAsync();
        });
    }

    public async Task<bool> ProbeHealthAsync(CancellationToken ct = default)
    {
        if (!IsRunning) return false;
        try
        {
            using var resp = await _http.GetAsync(BaseUrl + "/v1/health", ct);
            if (!resp.IsSuccessStatusCode) return false;
            using var doc = JsonDocument.Parse(await resp.Content.ReadAsStringAsync(ct));
            if (doc.RootElement.TryGetProperty("schema_version", out var sv))
                SchemaVersion = sv.GetInt32();
            return true;
        }
        catch { return false; }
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

    public async Task<PagedIndexDto?> QueryIndexPageAsync(string siteId, string prefix, IEnumerable<string> exts, string cursor = "", int limit = 200, CancellationToken ct = default)
    {
        if (!await EnsureStartedAsync(ct)) return null;
        try
        {
            var extCsv = string.Join(",", exts);
            var q = $"/v1/index/query?site_id={Uri.EscapeDataString(siteId)}&prefix={Uri.EscapeDataString(prefix)}&exts={Uri.EscapeDataString(extCsv)}&cursor={Uri.EscapeDataString(cursor)}&limit={limit}";
            using var req = CreateRequest(HttpMethod.Get, q);
            using var resp = await _http.SendAsync(req, ct);
            if (!resp.IsSuccessStatusCode) return null;
            using var doc = JsonDocument.Parse(await resp.Content.ReadAsStringAsync(ct));
            var root = doc.RootElement;
            var items = root.TryGetProperty("items", out var arr) && arr.ValueKind == JsonValueKind.Array
                ? arr.EnumerateArray().Select(e => e.Clone()).ToList()
                : new List<JsonElement>();
            var total = root.TryGetProperty("total_count", out var tc) ? tc.GetInt32() : items.Count;
            var hasMore = root.TryGetProperty("has_more", out var hm) && hm.GetBoolean();
            var next = root.TryGetProperty("next_cursor", out var nc) ? nc.GetString() ?? "" : "";
            return new PagedIndexDto(items, total, hasMore, next);
        }
        catch { return null; }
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
            var hasKaraoke = doc.RootElement.TryGetProperty("has_karaoke", out var hk) && hk.GetBoolean();
            var lines = new List<LyricsLineDto>();
            if (doc.RootElement.TryGetProperty("lines", out var arr) && arr.ValueKind == JsonValueKind.Array)
            {
                foreach (var el in arr.EnumerateArray())
                {
                    var t = el.TryGetProperty("time_ms", out var tm) ? tm.GetInt64() : 0;
                    var endT = el.TryGetProperty("end_time_ms", out var et) ? et.GetInt64() : t + 3000;
                    var tx = el.TryGetProperty("text", out var txt) ? txt.GetString() ?? "" : "";
                    var tr = el.TryGetProperty("translation", out var trl) ? trl.GetString() ?? "" : "";
                    var syls = new List<LyricSyllable>();
                    if (el.TryGetProperty("syllables", out var sArr) && sArr.ValueKind == JsonValueKind.Array)
                    {
                        foreach (var sy in sArr.EnumerateArray())
                        {
                            var ss = sy.TryGetProperty("start_ms", out var sm) ? sm.GetInt64() : t;
                            var se = sy.TryGetProperty("end_ms", out var em) ? em.GetInt64() : ss + 200;
                            var st = sy.TryGetProperty("text", out var stx) ? stx.GetString() ?? "" : "";
                            if (st.Length > 0) syls.Add(new LyricSyllable(ss, se, st));
                        }
                    }
                    if (!string.IsNullOrWhiteSpace(tx)) lines.Add(new LyricsLineDto(t, endT, tx, tr, syls));
                }
            }
            return new LyricsResultDto(src, hasKaraoke, lines);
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
                id = highlight.Id, site_id = highlight.SiteId, remote_path = highlight.RemotePath,
                cfi = highlight.Cfi, color = highlight.Color, quote = highlight.Quote,
                note = highlight.Note, chapter = highlight.Chapter, created_at = highlight.CreatedAt
            });
            using var _ = await _http.SendAsync(req, ct);
        }
        catch { }
    }

    public async Task<SyncDeltaExportDto?> ExportSyncDeltaAsync(long afterSeq, CancellationToken ct = default)
    {
        if (!await EnsureStartedAsync(ct)) return null;
        try
        {
            using var req = CreateRequest(HttpMethod.Get, $"/v1/sync/export-delta?after_seq={afterSeq}");
            using var resp = await _http.SendAsync(req, ct);
            if (!resp.IsSuccessStatusCode) return null;
            using var doc = JsonDocument.Parse(await resp.Content.ReadAsStringAsync(ct));
            var r = doc.RootElement;
            return new SyncDeltaExportDto(
                r.GetProperty("cloud_path").GetString() ?? "",
                r.GetProperty("end_seq").GetInt64(),
                r.GetProperty("count").GetInt32(),
                r.GetProperty("jsonl").GetString() ?? "");
        }
        catch { return null; }
    }

    public async Task<bool> ApplyPeerSyncDeltaAsync(string peerDeviceId, string jsonl, CancellationToken ct = default)
    {
        if (!await EnsureStartedAsync(ct)) return false;
        try
        {
            using var req = CreateRequest(HttpMethod.Post, "/v1/sync/apply-delta", new { peer_device_id = peerDeviceId, jsonl });
            using var resp = await _http.SendAsync(req, ct);
            return resp.IsSuccessStatusCode;
        }
        catch { return false; }
    }

    public async Task<bool> RunCloudSyncOnceAsync(string openlistBaseUrl, string openlistToken, string cloudRoot = "/.glass", CancellationToken ct = default)
    {
        if (!await EnsureStartedAsync(ct)) return false;
        try
        {
            using var req = CreateRequest(HttpMethod.Post, "/v1/sync/run", new
            {
                openlist_base_url = openlistBaseUrl,
                openlist_token = openlistToken,
                config = new { enabled = true, device_id = DeviceId, cloud_root = cloudRoot }
            });
            using var resp = await _http.SendAsync(req, ct);
            return resp.IsSuccessStatusCode;
        }
        catch { return false; }
    }

    public async Task<bool> SetPeriodicCloudSyncAsync(bool enable, string openlistBaseUrl, string openlistToken, int intervalSeconds = 180, string cloudRoot = "/.glass", CancellationToken ct = default)
    {
        if (!await EnsureStartedAsync(ct)) return false;
        try
        {
            using var req = CreateRequest(HttpMethod.Post, "/v1/sync/schedule", new
            {
                enable,
                interval_seconds = intervalSeconds,
                sync_request = new
                {
                    openlist_base_url = openlistBaseUrl,
                    openlist_token = openlistToken,
                    config = new { enabled = enable, device_id = DeviceId, cloud_root = cloudRoot }
                }
            });
            using var resp = await _http.SendAsync(req, ct);
            return resp.IsSuccessStatusCode;
        }
        catch { return false; }
    }

    public async Task<List<RenamePlanItemDto>> PreviewCinemaRenameAsync(
        string openListUrl, string openListToken, string dirPath, string kind, bool resolveOnline,
        string tmdbApiKey = "", string tmdbApiBase = "", CancellationToken ct = default)
    {
        if (!await EnsureStartedAsync(ct)) return new();
        using var req = CreateRequest(HttpMethod.Post, "/v1/cinema/rename/preview", new
        {
            openlist_url = openListUrl,
            openlist_token = openListToken,
            dir_path = dirPath,
            kind,
            resolve_online = resolveOnline,
            tmdb_api_key = tmdbApiKey,
            tmdb_api_base = tmdbApiBase
        });
        using var resp = await _longHttp.SendAsync(req, ct);
        resp.EnsureSuccessStatusCode();
        using var doc = JsonDocument.Parse(await resp.Content.ReadAsStringAsync(ct));
        var list = new List<RenamePlanItemDto>();
        if (doc.RootElement.TryGetProperty("items", out var arr) && arr.ValueKind == JsonValueKind.Array)
        {
            foreach (var el in arr.EnumerateArray())
            {
                list.Add(new RenamePlanItemDto(
                    el.TryGetProperty("dir_path", out var dp) ? dp.GetString() ?? "" : "",
                    el.TryGetProperty("old_path", out var op) ? op.GetString() ?? "" : "",
                    el.TryGetProperty("new_path", out var np) ? np.GetString() ?? "" : "",
                    el.TryGetProperty("src_name", out var sn) ? sn.GetString() ?? "" : "",
                    el.TryGetProperty("new_name", out var nn) ? nn.GetString() ?? "" : "",
                    el.TryGetProperty("is_sidecar", out var sc) && sc.GetBoolean(),
                    el.TryGetProperty("media_type", out var mt) ? mt.GetString() ?? "" : "",
                    el.TryGetProperty("canonical_title", out var ctTitle) ? ctTitle.GetString() ?? "" : "",
                    el.TryGetProperty("year", out var yr) ? yr.GetString() ?? "" : "",
                    el.TryGetProperty("season", out var s) ? s.GetInt32() : 0,
                    el.TryGetProperty("episode", out var ep) ? ep.GetInt32() : 0));
            }
        }
        return list;
    }

    public async Task<RenameApplyResultDto> ApplyCinemaRenameAsync(
        string siteId, string openListUrl, string openListToken, List<RenamePlanItemDto> items,
        bool scrapeAfter, bool writebackNfo, string tmdbApiKey = "", string tmdbApiBase = "", CancellationToken ct = default)
    {
        if (!await EnsureStartedAsync(ct)) return new(0, items.Count, 0, new() { "glass-engine 未启动" });
        var payloadItems = items.Select(i => new
        {
            dir_path = i.DirPath, old_path = i.OldPath, new_path = i.NewPath,
            src_name = i.SrcName, new_name = i.NewName, is_sidecar = i.IsSidecar,
            media_type = i.MediaType, canonical_title = i.CanonicalTitle,
            year = i.Year, season = i.Season, episode = i.Episode
        }).ToList();
        using var req = CreateRequest(HttpMethod.Post, "/v1/cinema/rename/apply", new
        {
            site_id = siteId,
            openlist_url = openListUrl,
            openlist_token = openListToken,
            items = payloadItems,
            scrape_after = scrapeAfter,
            writeback_nfo = writebackNfo,
            tmdb_api_key = tmdbApiKey,
            tmdb_api_base = tmdbApiBase
        });
        using var resp = await _longHttp.SendAsync(req, ct);
        resp.EnsureSuccessStatusCode();
        using var doc = JsonDocument.Parse(await resp.Content.ReadAsStringAsync(ct));
        var r = doc.RootElement;
        var errs = new List<string>();
        if (r.TryGetProperty("errors", out var eArr) && eArr.ValueKind == JsonValueKind.Array)
            foreach (var e in eArr.EnumerateArray()) errs.Add(e.GetString() ?? "");
        return new RenameApplyResultDto(
            r.TryGetProperty("renamed", out var rn) ? rn.GetInt32() : 0,
            r.TryGetProperty("failed", out var fl) ? fl.GetInt32() : 0,
            r.TryGetProperty("scraped", out var sc) ? sc.GetInt32() : 0,
            errs);
    }

    public async Task<List<WyzieSubtitleDto>> SearchWyzieSubtitlesAsync(string query, int season = 0, int episode = 0, string lang = "zh", CancellationToken ct = default)
    {
        if (!await EnsureStartedAsync(ct)) return new();
        var q = $"/v1/cinema/subtitles/search?query={Uri.EscapeDataString(query ?? "")}&season={season}&episode={episode}&lang={Uri.EscapeDataString(lang)}";
        using var req = CreateRequest(HttpMethod.Get, q);
        using var resp = await _http.SendAsync(req, ct);
        resp.EnsureSuccessStatusCode();
        using var doc = JsonDocument.Parse(await resp.Content.ReadAsStringAsync(ct));
        var outList = new List<WyzieSubtitleDto>();
        if (doc.RootElement.TryGetProperty("subtitles", out var arr) && arr.ValueKind == JsonValueKind.Array)
        {
            foreach (var el in arr.EnumerateArray())
            {
                var display = el.TryGetProperty("display", out var d) ? d.GetString() ?? "" : "";
                if (string.IsNullOrWhiteSpace(display) && el.TryGetProperty("file_name", out var fn)) display = fn.GetString() ?? "字幕";
                outList.Add(new WyzieSubtitleDto(
                    el.TryGetProperty("id", out var id) ? id.GetString() ?? "" : "",
                    el.TryGetProperty("url", out var u) ? u.GetString() ?? "" : "",
                    el.TryGetProperty("format", out var f) ? f.GetString() ?? "srt" : "srt",
                    el.TryGetProperty("language", out var l) ? l.GetString() ?? lang : lang,
                    display,
                    el.TryGetProperty("source", out var s) ? s.GetString() ?? "" : ""));
            }
        }
        return outList;
    }

    public async Task<string> DownloadSubtitleToCloudAsync(string subtitleUrl, string videoRemotePath, string lang, string format, string openListUrl, string openListToken, CancellationToken ct = default)
    {
        if (!await EnsureStartedAsync(ct)) throw new InvalidOperationException("glass-engine 未启动");
        using var req = CreateRequest(HttpMethod.Post, "/v1/cinema/subtitles/download-to-cloud", new
        {
            subtitle_url = subtitleUrl,
            video_remote_path = videoRemotePath,
            lang,
            format,
            openlist_url = openListUrl,
            openlist_token = openListToken
        });
        using var resp = await _longHttp.SendAsync(req, ct);
        resp.EnsureSuccessStatusCode();
        using var doc = JsonDocument.Parse(await resp.Content.ReadAsStringAsync(ct));
        return doc.RootElement.TryGetProperty("saved_path", out var sp) ? sp.GetString() ?? "已保存" : "已保存";
    }

    public async Task<List<DanmakuEpisodeDto>> SearchDanmakuEpisodesAsync(string anime, string episode = "", CancellationToken ct = default)
    {
        if (!await EnsureStartedAsync(ct)) return new();
        var q = $"/v1/cinema/danmaku/search?anime={Uri.EscapeDataString(anime ?? "")}&episode={Uri.EscapeDataString(episode ?? "")}";
        using var req = CreateRequest(HttpMethod.Get, q);
        using var resp = await _http.SendAsync(req, ct);
        resp.EnsureSuccessStatusCode();
        using var doc = JsonDocument.Parse(await resp.Content.ReadAsStringAsync(ct));
        var list = new List<DanmakuEpisodeDto>();
        if (doc.RootElement.TryGetProperty("episodes", out var arr) && arr.ValueKind == JsonValueKind.Array)
        {
            foreach (var el in arr.EnumerateArray())
            {
                list.Add(new DanmakuEpisodeDto(
                    el.TryGetProperty("anime_id", out var aid) ? aid.GetInt64() : 0,
                    el.TryGetProperty("anime_title", out var at) ? at.GetString() ?? "" : "",
                    el.TryGetProperty("episode_id", out var eid) ? eid.GetInt64() : 0,
                    el.TryGetProperty("episode_title", out var et) ? et.GetString() ?? "" : "",
                    el.TryGetProperty("type", out var tp) ? tp.GetString() ?? "" : ""));
            }
        }
        return list;
    }

    public async Task<SkipConfigDto> GetSkipConfigAsync(string scopeKey, CancellationToken ct = default)
    {
        if (!await EnsureStartedAsync(ct)) return new(scopeKey, 0, 0);
        try
        {
            using var req = CreateRequest(HttpMethod.Get, $"/v1/cinema/skip-config?scope_key={Uri.EscapeDataString(scopeKey)}");
            using var resp = await _http.SendAsync(req, ct);
            if (!resp.IsSuccessStatusCode) return new(scopeKey, 0, 0);
            using var doc = JsonDocument.Parse(await resp.Content.ReadAsStringAsync(ct));
            if (doc.RootElement.TryGetProperty("config", out var cfg))
            {
                return new SkipConfigDto(
                    cfg.TryGetProperty("scope_key", out var sk) ? sk.GetString() ?? scopeKey : scopeKey,
                    cfg.TryGetProperty("intro_sec", out var i) ? i.GetInt32() : 0,
                    cfg.TryGetProperty("outro_sec", out var o) ? o.GetInt32() : 0);
            }
        }
        catch { }
        return new(scopeKey, 0, 0);
    }

    public async Task<bool> SaveSkipConfigAsync(string scopeKey, int introSec, int outroSec, CancellationToken ct = default)
    {
        if (!await EnsureStartedAsync(ct)) return false;
        try
        {
            using var req = CreateRequest(HttpMethod.Post, "/v1/cinema/skip-config", new { scope_key = scopeKey, intro_sec = introSec, outro_sec = outroSec });
            using var resp = await _http.SendAsync(req, ct);
            return resp.IsSuccessStatusCode;
        }
        catch { return false; }
    }

    public async Task<HashSet<string>> ListFavoritesAsync(string siteId, string kind, CancellationToken ct = default)
    {
        var set = new HashSet<string>(StringComparer.Ordinal);
        if (!await EnsureStartedAsync(ct)) return set;
        try
        {
            using var req = CreateRequest(HttpMethod.Get, $"/v1/favorites?site_id={Uri.EscapeDataString(siteId)}&kind={Uri.EscapeDataString(kind)}");
            using var resp = await _http.SendAsync(req, ct);
            if (!resp.IsSuccessStatusCode) return set;
            using var doc = JsonDocument.Parse(await resp.Content.ReadAsStringAsync(ct));
            if (doc.RootElement.TryGetProperty("favorites", out var arr) && arr.ValueKind == JsonValueKind.Array)
                foreach (var el in arr.EnumerateArray())
                    if (el.TryGetProperty("remote_path", out var rp) && !string.IsNullOrWhiteSpace(rp.GetString()))
                        set.Add(rp.GetString()!);
        }
        catch { }
        return set;
    }

    public async Task<bool> SetFavoriteAsync(string siteId, string remotePath, string kind, bool favorited, CancellationToken ct = default)
    {
        if (!await EnsureStartedAsync(ct)) return false;
        try
        {
            using var req = CreateRequest(HttpMethod.Post, "/v1/favorites", new { site_id = siteId, remote_path = remotePath, kind, deleted = !favorited });
            using var resp = await _http.SendAsync(req, ct);
            return resp.IsSuccessStatusCode;
        }
        catch { return false; }
    }

    public async Task<List<string>> FetchEngineLogsAsync(int limit = 300, CancellationToken ct = default)
    {
        var outList = new List<string>();
        if (!IsRunning) return outList;
        try
        {
            using var timeoutCts = CancellationTokenSource.CreateLinkedTokenSource(ct);
            timeoutCts.CancelAfter(TimeSpan.FromSeconds(4));
            using var req = CreateRequest(HttpMethod.Get, $"/v1/diagnostics/logs?limit={limit}");
            using var resp = await _http.SendAsync(req, timeoutCts.Token).ConfigureAwait(false);
            if (!resp.IsSuccessStatusCode) return outList;
            var json = await resp.Content.ReadAsStringAsync(timeoutCts.Token).ConfigureAwait(false);
            using var doc = JsonDocument.Parse(json);
            if (doc.RootElement.TryGetProperty("lines", out var arr) && arr.ValueKind == JsonValueKind.Array)
                foreach (var el in arr.EnumerateArray())
                    if (el.GetString() is { Length: > 0 } line) outList.Add(line);
        }
        catch (Exception ex)
        {
            DiagnosticLogger.Shared.Debug("GlassEngine", $"FetchEngineLogsAsync skipped: {ex.Message}");
        }
        return outList;
    }

    public async Task<string?> ExportConfigBundleJsonAsync(CancellationToken ct = default)
    {
        if (!await EnsureStartedAsync(ct).ConfigureAwait(false)) return null;
        try
        {
            using var req = CreateRequest(HttpMethod.Get, "/v1/config/export");
            using var resp = await _http.SendAsync(req, ct).ConfigureAwait(false);
            if (!resp.IsSuccessStatusCode) return null;
            return await resp.Content.ReadAsStringAsync(ct).ConfigureAwait(false);
        }
        catch { return null; }
    }

    public async Task<bool> BootstrapCinemaAsync(object payload, CancellationToken ct = default)
    {
        if (!await EnsureStartedAsync(ct).ConfigureAwait(false)) return false;
        try
        {
            using var req = CreateRequest(HttpMethod.Post, "/v1/cinema/bootstrap", payload);
            using var resp = await _longHttp.SendAsync(req, ct).ConfigureAwait(false);
            return resp.IsSuccessStatusCode;
        }
        catch (Exception ex)
        {
            DiagnosticLogger.Shared.Warn("GlassEngine", $"BootstrapCinemaAsync failed: {ex.Message}");
            return false;
        }
    }

    public async Task<bool> BootstrapPhotosAsync(object payload, CancellationToken ct = default)
    {
        if (!await EnsureStartedAsync(ct).ConfigureAwait(false)) return false;
        try
        {
            using var req = CreateRequest(HttpMethod.Post, "/v1/photos/bootstrap", payload);
            using var resp = await _longHttp.SendAsync(req, ct).ConfigureAwait(false);
            return resp.IsSuccessStatusCode;
        }
        catch (Exception ex)
        {
            DiagnosticLogger.Shared.Warn("GlassEngine", $"BootstrapPhotosAsync failed: {ex.Message}");
            return false;
        }
    }

    public async Task<bool> BootstrapMusicAsync(object payload, CancellationToken ct = default)
    {
        if (!await EnsureStartedAsync(ct).ConfigureAwait(false)) return false;
        try
        {
            using var req = CreateRequest(HttpMethod.Post, "/v1/music/bootstrap", payload);
            using var resp = await _longHttp.SendAsync(req, ct).ConfigureAwait(false);
            return resp.IsSuccessStatusCode;
        }
        catch (Exception ex)
        {
            DiagnosticLogger.Shared.Warn("GlassEngine", $"BootstrapMusicAsync failed: {ex.Message}");
            return false;
        }
    }

    public async Task<bool> BootstrapBooksAsync(object payload, CancellationToken ct = default)
    {
        if (!await EnsureStartedAsync(ct).ConfigureAwait(false)) return false;
        try
        {
            using var req = CreateRequest(HttpMethod.Post, "/v1/books/bootstrap", payload);
            using var resp = await _longHttp.SendAsync(req, ct).ConfigureAwait(false);
            return resp.IsSuccessStatusCode;
        }
        catch (Exception ex)
        {
            DiagnosticLogger.Shared.Warn("GlassEngine", $"BootstrapBooksAsync failed: {ex.Message}");
            return false;
        }
    }

    public async Task PostBookProgressAsync(string siteId, string remotePath, double fraction, string cfi, CancellationToken ct = default)
    {
        if (!IsRunning) return;
        try
        {
            using var req = CreateRequest(HttpMethod.Post, "/v1/books/progress", new
            {
                site_id = siteId,
                remote_path = remotePath,
                fraction,
                cfi
            });
            using var _ = await _http.SendAsync(req, ct).ConfigureAwait(false);
        }
        catch { }
    }

    public async Task PostVideoProgressAsync(string siteId, string remotePath, double positionSec, double durationSec, CancellationToken ct = default)
    {
        if (!IsRunning) return;
        try
        {
            using var req = CreateRequest(HttpMethod.Post, "/v1/progress", new
            {
                site_id = siteId,
                remote_path = remotePath,
                kind = "video",
                position_sec = positionSec,
                duration_sec = durationSec,
                updated_at = DateTimeOffset.UtcNow.ToUnixTimeSeconds()
            });
            using var _ = await _http.SendAsync(req, ct);
        }
        catch { }
    }

    public async Task<bool> BootstrapAppAsync(object payload, CancellationToken ct = default)
    {
        if (!await EnsureStartedAsync(ct).ConfigureAwait(false)) return false;
        try
        {
            using var req = CreateRequest(HttpMethod.Post, "/v1/app/bootstrap", payload);
            using var resp = await _longHttp.SendAsync(req, ct).ConfigureAwait(false);
            return resp.IsSuccessStatusCode;
        }
        catch (Exception ex)
        {
            DiagnosticLogger.Shared.Warn("GlassEngine", $"BootstrapAppAsync failed: {ex.Message}");
            return false;
        }
    }

    public async Task PushAppHostStateAsync(object payload, CancellationToken ct = default)
    {
        if (!IsRunning) return;
        try
        {
            using var req = CreateRequest(HttpMethod.Post, "/v1/app/host-state", payload);
            using var _ = await _http.SendAsync(req, ct).ConfigureAwait(false);
        }
        catch { }
    }

    public async Task<bool> ImportConfigBundleJsonAsync(string jsonBody, CancellationToken ct = default)
    {
        if (!await EnsureStartedAsync(ct)) return false;
        try
        {
            var req = new HttpRequestMessage(HttpMethod.Post, BaseUrl + "/v1/config/import");
            if (!string.IsNullOrEmpty(Token))
                req.Headers.Authorization = new AuthenticationHeaderValue("Bearer", Token);
            req.Content = new StringContent(jsonBody, Encoding.UTF8, "application/json");
            using var resp = await _longHttp.SendAsync(req, ct);
            return resp.IsSuccessStatusCode;
        }
        catch { return false; }
    }

    public void Stop()
    {
        _stopping = true;
        try
        {
            if (_process is { HasExited: false })
            {
                _process.Exited -= OnEngineExitedUnexpectedly;
                _process.Kill(entireProcessTree: true);
            }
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
        _longHttp.Dispose();
        _startGate.Dispose();
    }
}
