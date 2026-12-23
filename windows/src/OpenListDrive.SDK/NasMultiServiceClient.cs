using System.Collections.Concurrent;
using System.Diagnostics;
using System.Net;
using System.Net.Http.Headers;
using System.Text;
using System.Text.Json;
using OpenListDrive.Core.Paths;

namespace OpenListDrive.SDK;

public enum NasEndpointKind
{
    Lan = 0,
    Tailscale = 1,
    PublicHttps = 2
}

public sealed record NasEndpointConfig(
    string Id,
    NasEndpointKind Kind,
    string BaseUrl,
    string BasePathPrefix = "",
    bool Enabled = true,
    string? ExpectedIdentityFingerprint = null)
{
    public string NormalizedBaseUrl
    {
        get
        {
            var b = (BaseUrl ?? "").Trim().TrimEnd('/');
            var p = (BasePathPrefix ?? "").Trim().Trim('/');
            return string.IsNullOrEmpty(p) ? b : $"{b}/{p}";
        }
    }
}

public sealed record NasRouteProbeResult(
    NasEndpointConfig? Endpoint,
    bool IsVerified,
    bool AllowCredentials,
    string RouteLabel,
    long LatencyMs,
    string StatusMessage);

public sealed record OpenListOfflineTaskItem(
    string Id,
    string Name,
    string Creator,
    int State,
    string StageLabel,
    bool IsTransferStage,
    string Status,
    double Progress,
    long TotalBytes,
    string Error);

public sealed record QbTorrentItem(
    string Hash,
    string Name,
    string State,
    string StageLabel,
    double Progress,
    long DlSpeed,
    long UpSpeed,
    long Size,
    double Ratio,
    string Category,
    string SavePath);

public sealed record DsmHealthSnapshot(
    double CpuPercent,
    double MemoryPercent,
    IReadOnlyList<string> VolumesSummary,
    IReadOnlyList<string> DisksSummary);

public sealed record DsmContainerItem(
    string Name,
    string Image,
    string Status,
    bool IsRunning,
    string? ImpactWarning);

public sealed record TailscaleDeviceItem(
    string Id,
    string Name,
    string Hostname,
    string Os,
    string AddressesDisplay,
    string StatusLabel,
    string LastSeen);

/// <summary>
/// Clean-room multi-service NAS HTTP client for Windows:
/// - Remote OpenList v3/v4 Aria2 offline download (verified against upstream `server/handles/offline_download.go` & `task.go`)
/// - qBittorrent 4.x / 5.x direct WebUI API (auto-adapts `pause/resume` vs `stop/start`)
/// - Synology DSM Web API (Auth + OTP + Utilization + Storage + Docker Container Manager)
/// - Tailscale LAN -> Tailscale -> Public HTTPS route probing + read-only Device API
/// </summary>
public sealed class NasMultiServiceClient : IDisposable
{
    private readonly HttpClient _http;
    private readonly ConcurrentDictionary<string, DateTimeOffset> _submissionLedger = new(StringComparer.Ordinal);
    private readonly ConcurrentDictionary<string, (CookieContainer Cookies, string WebApiVersion)> _qbSessions = new(StringComparer.OrdinalIgnoreCase);

    public NasMultiServiceClient()
    {
        var handler = new HttpClientHandler
        {
            AllowAutoRedirect = false // Strictly block cross-origin auth redirects!
        };
        _http = new HttpClient(handler) { Timeout = TimeSpan.FromSeconds(20) };
    }

    // MARK: - 1. Tailscale / LAN / Public HTTPS Smart Route Probing

    public static bool IsSafeAuthenticatedRedirect(Uri original, Uri redirect)
    {
        if (original.Scheme.Equals("https", StringComparison.OrdinalIgnoreCase) &&
            !redirect.Scheme.Equals("https", StringComparison.OrdinalIgnoreCase))
            return false;
        return original.Host.Equals(redirect.Host, StringComparison.OrdinalIgnoreCase) && original.Port == redirect.Port;
    }

    public async Task<NasRouteProbeResult> ProbeBestEndpointAsync(
        IReadOnlyList<NasEndpointConfig> endpoints,
        string probeRelativePath,
        string? manualEndpointId = null,
        CancellationToken ct = default)
    {
        var enabled = endpoints.Where(e => e.Enabled && !string.IsNullOrWhiteSpace(e.BaseUrl)).ToList();
        if (enabled.Count == 0)
            return new NasRouteProbeResult(null, false, false, "未配置线路", -1, "尚未配置任何可用地址");

        IEnumerable<NasEndpointConfig> ordered = enabled.OrderBy(e => (int)e.Kind);
        if (!string.IsNullOrWhiteSpace(manualEndpointId) && enabled.FirstOrDefault(e => e.Id == manualEndpointId) is { } manual)
            ordered = [manual];

        NasRouteProbeResult? securityBlocked = null;
        string lastError = "所有线路均不可达";

        foreach (var ep in ordered)
        {
            var label = ep.Kind switch
            {
                NasEndpointKind.Lan => "局域网",
                NasEndpointKind.Tailscale => "Tailscale",
                _ => "公网 HTTPS"
            };
            var sw = Stopwatch.StartNew();
            try
            {
                var target = new Uri(ep.NormalizedBaseUrl.TrimEnd('/') + "/" + probeRelativePath.TrimStart('/'));
                using var cts = CancellationTokenSource.CreateLinkedTokenSource(ct);
                cts.CancelAfter(TimeSpan.FromSeconds(4));
                using var req = new HttpRequestMessage(HttpMethod.Get, target);
                using var resp = await _http.SendAsync(req, cts.Token);
                sw.Stop();

                if ((int)resp.StatusCode is >= 300 and < 400 && resp.Headers.Location is { } loc)
                {
                    var absLoc = loc.IsAbsoluteUri ? loc : new Uri(target, loc);
                    if (!IsSafeAuthenticatedRedirect(target, absLoc))
                    {
                        securityBlocked = new NasRouteProbeResult(ep, false, false, $"{label}（安全拦截）", sw.ElapsedMilliseconds,
                            $"检测到跨源或降级重定向 ({absLoc.Host})，已禁止发送凭据");
                        continue;
                    }
                }

                var body = await resp.Content.ReadAsStringAsync(cts.Token);
                if (!string.IsNullOrWhiteSpace(ep.ExpectedIdentityFingerprint) &&
                    !body.Contains(ep.ExpectedIdentityFingerprint, StringComparison.OrdinalIgnoreCase))
                {
                    securityBlocked = new NasRouteProbeResult(ep, false, false, $"{label}（身份不匹配）", sw.ElapsedMilliseconds,
                        "同地址响应身份与已绑定的 NAS 服务不符，已禁止发送已有凭据");
                    continue;
                }

                if ((int)resp.StatusCode < 500)
                {
                    return new NasRouteProbeResult(ep, true, true, label, sw.ElapsedMilliseconds, $"已连接 {label} ({sw.ElapsedMilliseconds} ms)");
                }
                lastError = $"{label} 返回 HTTP {(int)resp.StatusCode}";
            }
            catch (Exception ex)
            {
                lastError = $"{label}: {ex.Message}";
            }
        }

        return securityBlocked ?? new NasRouteProbeResult(enabled[0], false, false, "离线", -1, lastError);
    }

    // MARK: - 2. Remote OpenList Aria2 Offline Download

    public async Task<IReadOnlyList<string>> FetchOfflineDownloadToolsAsync(string baseUrl, string? token, string targetPath = "/", CancellationToken ct = default)
    {
        var normPath = OpenListPath.Normalize(targetPath);
        var url = $"{baseUrl.TrimEnd('/')}/api/public/offline_download_tools?path={Uri.EscapeDataString(normPath)}";
        using var req = new HttpRequestMessage(HttpMethod.Get, url);
        if (!string.IsNullOrWhiteSpace(token)) req.Headers.TryAddWithoutValidation("Authorization", token);
        using var resp = await _http.SendAsync(req, ct);
        var json = await resp.Content.ReadAsStringAsync(ct);
        using var doc = JsonDocument.Parse(json);
        if (doc.RootElement.TryGetProperty("data", out var data) && data.ValueKind == JsonValueKind.Array)
            return data.EnumerateArray().Select(e => e.GetString() ?? "").Where(s => !string.IsNullOrWhiteSpace(s)).ToList();
        return Array.Empty<string>();
    }

    public async Task<(bool Accepted, bool PendingVerification, IReadOnlyList<string> TaskIds, string Message)> SubmitOfflineDownloadAsync(
        string serviceInstanceId,
        string baseUrl,
        string? token,
        string targetPath,
        IReadOnlyList<string> urls,
        string tool = "aria2",
        string deletePolicy = "delete_on_upload_succeed",
        CancellationToken ct = default)
    {
        var cleanUrls = urls.Select(u => u.Trim())
            .Where(u => u.StartsWith("http://", StringComparison.OrdinalIgnoreCase)
                     || u.StartsWith("https://", StringComparison.OrdinalIgnoreCase)
                     || u.StartsWith("magnet:?", StringComparison.OrdinalIgnoreCase))
            .Distinct(StringComparer.Ordinal)
            .ToList();
        if (cleanUrls.Count == 0)
            return (false, false, Array.Empty<string>(), "请输入至少一条有效的 HTTP / HTTPS / 磁力链接");

        var normPath = OpenListPath.Normalize(targetPath);
        var idempotencyKey = $"{serviceInstanceId}|{normPath}|{tool}|{string.Join('|', cleanUrls)}";
        var now = DateTimeOffset.UtcNow;
        if (_submissionLedger.TryGetValue(idempotencyKey, out var prevAt) && (now - prevAt).TotalSeconds < 30)
        {
            return (false, true, Array.Empty<string>(), "检测到 30 秒内重复提交，已拦截防重；请刷新远程任务列表核实是否已入队");
        }
        _submissionLedger[idempotencyKey] = now;

        var payload = JsonSerializer.Serialize(new
        {
            urls = cleanUrls,
            path = normPath,
            tool,
            delete_policy = deletePolicy
        });

        try
        {
            using var req = new HttpRequestMessage(HttpMethod.Post, $"{baseUrl.TrimEnd('/')}/api/fs/add_offline_download")
            {
                Content = new StringContent(payload, Encoding.UTF8, "application/json")
            };
            if (!string.IsNullOrWhiteSpace(token)) req.Headers.TryAddWithoutValidation("Authorization", token);
            using var resp = await _http.SendAsync(req, ct);
            var body = await resp.Content.ReadAsStringAsync(ct);
            using var doc = JsonDocument.Parse(body);
            var code = doc.RootElement.TryGetProperty("code", out var c) ? c.GetInt32() : (int)resp.StatusCode;
            var msg = doc.RootElement.TryGetProperty("message", out var m) ? m.GetString() ?? "" : "";
            if (code != 200)
            {
                _submissionLedger.TryRemove(idempotencyKey, out _);
                return (false, false, Array.Empty<string>(), $"远程提交失败 ({code})：{msg}");
            }

            var ids = new List<string>();
            if (doc.RootElement.TryGetProperty("data", out var data) &&
                data.ValueKind == JsonValueKind.Object &&
                data.TryGetProperty("tasks", out var tasksEl) &&
                tasksEl.ValueKind == JsonValueKind.Array)
            {
                foreach (var t in tasksEl.EnumerateArray())
                {
                    if (t.TryGetProperty("id", out var idEl) && idEl.GetString() is { Length: > 0 } tid)
                        ids.Add(tid);
                }
            }
            return (true, ids.Count == 0, ids,
                ids.Count > 0
                    ? $"NAS 已接收 {ids.Count} 个 {tool} 离线任务（目标：{normPath}），关闭客户端后 NAS 仍将继续执行"
                    : "NAS 已返回成功，但未回传任务 ID（待核实），请在任务列表确认");
        }
        catch (TaskCanceledException)
        {
            return (false, true, Array.Empty<string>(), "提交响应超时（待核实）：为防止重复下载，请先刷新远端任务确认是否已接收，切勿立即重试");
        }
        catch (Exception ex)
        {
            _submissionLedger.TryRemove(idempotencyKey, out _);
            return (false, false, Array.Empty<string>(), $"连接 NAS 失败：{ex.Message}（不会静默改为本机下载）");
        }
    }

    public async Task<IReadOnlyList<OpenListOfflineTaskItem>> FetchOfflineTasksAsync(string baseUrl, string? token, CancellationToken ct = default)
    {
        var results = new List<OpenListOfflineTaskItem>();
        await FetchTaskBucketAsync(baseUrl, token, "offline_download", "undone", isTransfer: false, results, ct);
        await FetchTaskBucketAsync(baseUrl, token, "offline_download", "done", isTransfer: false, results, ct);
        await FetchTaskBucketAsync(baseUrl, token, "offline_download_transfer", "undone", isTransfer: true, results, ct);
        await FetchTaskBucketAsync(baseUrl, token, "offline_download_transfer", "done", isTransfer: true, results, ct);
        return results;
    }

    public async Task<bool> OperateOfflineTaskAsync(string baseUrl, string? token, bool isTransfer, string action, string tid, CancellationToken ct = default)
    {
        var group = isTransfer ? "offline_download_transfer" : "offline_download";
        var url = $"{baseUrl.TrimEnd('/')}/api/task/{group}/{action}?tid={Uri.EscapeDataString(tid)}";
        using var req = new HttpRequestMessage(HttpMethod.Post, url);
        if (!string.IsNullOrWhiteSpace(token)) req.Headers.TryAddWithoutValidation("Authorization", token);
        using var resp = await _http.SendAsync(req, ct);
        return resp.IsSuccessStatusCode;
    }

    private async Task FetchTaskBucketAsync(string baseUrl, string? token, string group, string bucket, bool isTransfer, List<OpenListOfflineTaskItem> dest, CancellationToken ct)
    {
        var endpoints = new[]
        {
            $"{baseUrl.TrimEnd('/')}/api/task/{group}/{bucket}",
            $"{baseUrl.TrimEnd('/')}/api/admin/task/{group}/{bucket}"
        };
        foreach (var ep in endpoints)
        {
            try
            {
                using var req = new HttpRequestMessage(HttpMethod.Get, ep);
                if (!string.IsNullOrWhiteSpace(token)) req.Headers.TryAddWithoutValidation("Authorization", token);
                using var resp = await _http.SendAsync(req, ct);
                if (!resp.IsSuccessStatusCode) continue;
                var json = await resp.Content.ReadAsStringAsync(ct);
                using var doc = JsonDocument.Parse(json);
                if (!doc.RootElement.TryGetProperty("code", out var c) || c.GetInt32() != 200) continue;
                if (!doc.RootElement.TryGetProperty("data", out var data) || data.ValueKind != JsonValueKind.Array) return;
                foreach (var el in data.EnumerateArray())
                {
                    var state = el.TryGetProperty("state", out var st) ? st.GetInt32() : 0;
                    var stage = ClassifyOpenListStage(state, isTransfer);
                    dest.Add(new OpenListOfflineTaskItem(
                        Id: el.TryGetProperty("id", out var idEl) ? idEl.GetString() ?? "" : "",
                        Name: el.TryGetProperty("name", out var nEl) ? nEl.GetString() ?? "" : "",
                        Creator: el.TryGetProperty("creator", out var crEl) ? crEl.GetString() ?? "" : "",
                        State: state,
                        StageLabel: stage,
                        IsTransferStage: isTransfer,
                        Status: el.TryGetProperty("status", out var sEl) ? sEl.GetString() ?? "" : "",
                        Progress: el.TryGetProperty("progress", out var pEl) && pEl.ValueKind == JsonValueKind.Number ? pEl.GetDouble() : 0,
                        TotalBytes: el.TryGetProperty("total_bytes", out var bEl) && bEl.ValueKind == JsonValueKind.Number ? bEl.GetInt64() : 0,
                        Error: el.TryGetProperty("error", out var eEl) ? eEl.GetString() ?? "" : ""
                    ));
                }
                return;
            }
            catch { }
        }
    }

    public static string ClassifyOpenListStage(int tacheState, bool isTransfer)
    {
        if (isTransfer)
        {
            return tacheState switch
            {
                0 or 1 or 8 or 9 => "转存中",
                2 => "已完成",
                4 or 3 => "已取消",
                5 or 6 or 7 => "转存失败（可重试）",
                _ => "待核实"
            };
        }
        return tacheState switch
        {
            0 or 8 or 9 => "已提交",
            1 or 3 => "下载中",
            2 => "下载完成 · 等待转存",
            4 => "已取消",
            5 or 6 or 7 => "下载失败",
            _ => "待核实"
        };
    }

    // MARK: - 3. qBittorrent 4.x / 5.x Direct WebUI API

    public static bool QbUsesV5Actions(string webApiVersion)
    {
        var parts = (webApiVersion ?? "").Trim().Split('.');
        if (parts.Length == 0 || !int.TryParse(parts[0], out var major)) return false;
        int minor = parts.Length > 1 && int.TryParse(parts[1], out var m) ? m : 0;
        return major > 2 || (major == 2 && minor >= 11);
    }

    public static string QbPausePath(string webApiVersion) => QbUsesV5Actions(webApiVersion) ? "/api/v2/torrents/stop" : "/api/v2/torrents/pause";
    public static string QbResumePath(string webApiVersion) => QbUsesV5Actions(webApiVersion) ? "/api/v2/torrents/start" : "/api/v2/torrents/resume";

    private HttpClient CreateQbClient(CookieContainer cookies, string? normBase = null)
    {
        var handler = new HttpClientHandler
        {
            CookieContainer = cookies,
            UseCookies = true,
            AllowAutoRedirect = false,
            ServerCertificateCustomValidationCallback = HttpClientHandler.DangerousAcceptAnyServerCertificateValidator
        };
        var client = new HttpClient(handler) { Timeout = TimeSpan.FromSeconds(15) };
        if (!string.IsNullOrWhiteSpace(normBase))
        {
            client.DefaultRequestHeaders.TryAddWithoutValidation("Referer", normBase + "/");
            client.DefaultRequestHeaders.TryAddWithoutValidation("Origin", normBase);
        }
        return client;
    }

    public async Task<(bool Ok, string AppVersion, string WebApiVersion, string Message)> LoginQbittorrentAsync(
        string baseUrl, string username, string password, CancellationToken ct = default)
    {
        var normBase = baseUrl.Trim().TrimEnd('/');
        if (!normBase.Contains("://", StringComparison.Ordinal)) normBase = "http://" + normBase;
        var cookies = new CookieContainer();
        using var client = CreateQbClient(cookies, normBase);
        try
        {
            // Step 1: Support LAN subnet auth bypass (no password required, e.g. http://192.168.0.2:8080)!
            using (var directResp = await client.GetAsync($"{normBase}/api/v2/app/webapiVersion", ct))
            {
                if (directResp.IsSuccessStatusCode)
                {
                    var directApiVer = (await directResp.Content.ReadAsStringAsync(ct)).Trim();
                    if (!string.IsNullOrWhiteSpace(directApiVer) && !directApiVer.Contains('<') && directApiVer.Length <= 24)
                    {
                        var directAppVer = "";
                        try { directAppVer = (await client.GetStringAsync($"{normBase}/api/v2/app/version", ct)).Trim(); } catch { }
                        _qbSessions[normBase] = (cookies, directApiVer);
                        return (true, directAppVer, directApiVer, $"已免密直连 qBittorrent {directAppVer} (WebAPI {directApiVer})");
                    }
                }
            }

            // Step 2: Auth required -> login with credentials + Referer/Origin headers
            var form = new FormUrlEncodedContent(new Dictionary<string, string>
            {
                ["username"] = username ?? "",
                ["password"] = password ?? ""
            });
            using var req = new HttpRequestMessage(HttpMethod.Post, $"{normBase}/api/v2/auth/login") { Content = form };
            req.Headers.TryAddWithoutValidation("Referer", normBase + "/");
            req.Headers.TryAddWithoutValidation("Origin", normBase);
            using var resp = await client.SendAsync(req, ct);
            var txt = (await resp.Content.ReadAsStringAsync(ct)).Trim();
            if (!resp.IsSuccessStatusCode || !txt.Equals("Ok.", StringComparison.OrdinalIgnoreCase))
                return (false, "", "", $"qBittorrent 登录失败 ({(int)resp.StatusCode}): {txt}");

            var appVer = (await client.GetStringAsync($"{normBase}/api/v2/app/version", ct)).Trim();
            var apiVer = (await client.GetStringAsync($"{normBase}/api/v2/app/webapiVersion", ct)).Trim();
            _qbSessions[normBase] = (cookies, apiVer);
            return (true, appVer, apiVer, $"已连接 qBittorrent {appVer} (WebAPI {apiVer})");
        }
        catch (Exception ex)
        {
            return (false, "", "", $"连接 qBittorrent 失败：{ex.Message}");
        }
    }

    public async Task<IReadOnlyList<QbTorrentItem>> FetchQbTorrentsAsync(string baseUrl, string? category = null, CancellationToken ct = default)
    {
        var normBase = baseUrl.Trim().TrimEnd('/');
        if (!normBase.Contains("://", StringComparison.Ordinal)) normBase = "http://" + normBase;
        var cookies = _qbSessions.TryGetValue(normBase, out var sess) ? sess.Cookies : new CookieContainer();
        using var client = CreateQbClient(cookies, normBase);
        var url = $"{normBase}/api/v2/torrents/info" + (string.IsNullOrWhiteSpace(category) ? "" : $"?category={Uri.EscapeDataString(category)}");
        var json = await client.GetStringAsync(url, ct);
        using var doc = JsonDocument.Parse(json);
        var list = new List<QbTorrentItem>();
        foreach (var el in doc.RootElement.EnumerateArray())
        {
            var rawState = el.TryGetProperty("state", out var st) ? st.GetString() ?? "" : "";
            list.Add(new QbTorrentItem(
                Hash: el.TryGetProperty("hash", out var h) ? h.GetString() ?? "" : "",
                Name: el.TryGetProperty("name", out var n) ? n.GetString() ?? "" : "",
                State: rawState,
                StageLabel: ClassifyQbStage(rawState),
                Progress: el.TryGetProperty("progress", out var p) ? p.GetDouble() * 100.0 : 0,
                DlSpeed: el.TryGetProperty("dlspeed", out var d) ? d.GetInt64() : 0,
                UpSpeed: el.TryGetProperty("upspeed", out var u) ? u.GetInt64() : 0,
                Size: el.TryGetProperty("size", out var s) ? s.GetInt64() : 0,
                Ratio: el.TryGetProperty("ratio", out var r) ? r.GetDouble() : 0,
                Category: el.TryGetProperty("category", out var c) ? c.GetString() ?? "" : "",
                SavePath: el.TryGetProperty("save_path", out var sp) ? sp.GetString() ?? "" : ""
            ));
        }
        return list;
    }

    private static string NormalizeQbBase(string baseUrl)
    {
        var s = (baseUrl ?? "").Trim().TrimEnd('/');
        if (!s.Contains("://", StringComparison.Ordinal)) s = "http://" + s;
        return s;
    }

    public async Task<bool> AddQbMagnetOrUrlsAsync(string baseUrl, string urlsNewlineSeparated, string? category = null, string? savePath = null, CancellationToken ct = default)
    {
        var normBase = NormalizeQbBase(baseUrl);
        var cookies = _qbSessions.TryGetValue(normBase, out var sess) ? sess.Cookies : new CookieContainer();
        using var client = CreateQbClient(cookies, normBase);
        using var content = new MultipartFormDataContent();
        content.Add(new StringContent(urlsNewlineSeparated), "urls");
        if (!string.IsNullOrWhiteSpace(category)) content.Add(new StringContent(category), "category");
        if (!string.IsNullOrWhiteSpace(savePath)) content.Add(new StringContent(savePath), "savepath");
        using var resp = await client.PostAsync($"{normBase}/api/v2/torrents/add", content, ct);
        return resp.IsSuccessStatusCode;
    }

    public async Task<bool> AddQbTorrentFileAsync(string baseUrl, string localTorrentPath, string? category = null, CancellationToken ct = default)
    {
        var normBase = NormalizeQbBase(baseUrl);
        if (!File.Exists(localTorrentPath)) return false;
        var cookies = _qbSessions.TryGetValue(normBase, out var sess) ? sess.Cookies : new CookieContainer();
        using var client = CreateQbClient(cookies, normBase);
        using var content = new MultipartFormDataContent();
        var bytes = await File.ReadAllBytesAsync(localTorrentPath, ct);
        var fileContent = new ByteArrayContent(bytes);
        fileContent.Headers.ContentType = new MediaTypeHeaderValue("application/x-bittorrent");
        content.Add(fileContent, "torrents", Path.GetFileName(localTorrentPath));
        if (!string.IsNullOrWhiteSpace(category)) content.Add(new StringContent(category), "category");
        using var resp = await client.PostAsync($"{normBase}/api/v2/torrents/add", content, ct);
        return resp.IsSuccessStatusCode;
    }

    public async Task<bool> PauseQbTorrentsAsync(string baseUrl, IReadOnlyList<string> hashes, CancellationToken ct = default)
        => await PostQbHashActionAsync(baseUrl, hashes, apiVer => QbPausePath(apiVer), ct);

    public async Task<bool> ResumeQbTorrentsAsync(string baseUrl, IReadOnlyList<string> hashes, CancellationToken ct = default)
        => await PostQbHashActionAsync(baseUrl, hashes, apiVer => QbResumePath(apiVer), ct);

    public async Task<bool> DeleteQbTorrentsAsync(string baseUrl, IReadOnlyList<string> hashes, bool deleteFiles = false, bool explicitlyConfirmed = false, CancellationToken ct = default)
    {
        if (deleteFiles && !explicitlyConfirmed)
            throw new InvalidOperationException("删除本地数据必须经过用户单独勾选并二次确认");
        var normBase = NormalizeQbBase(baseUrl);
        if (hashes.Count == 0) return false;
        var cookies = _qbSessions.TryGetValue(normBase, out var sess) ? sess.Cookies : new CookieContainer();
        using var client = CreateQbClient(cookies, normBase);
        var form = new FormUrlEncodedContent(new Dictionary<string, string>
        {
            ["hashes"] = string.Join('|', hashes),
            ["deleteFiles"] = deleteFiles ? "true" : "false"
        });
        using var resp = await client.PostAsync($"{normBase}/api/v2/torrents/delete", form, ct);
        return resp.IsSuccessStatusCode;
    }

    private async Task<bool> PostQbHashActionAsync(string baseUrl, IReadOnlyList<string> hashes, Func<string, string> pathResolver, CancellationToken ct)
    {
        var normBase = NormalizeQbBase(baseUrl);
        if (hashes.Count == 0) return false;
        var (cookies, apiVer) = _qbSessions.TryGetValue(normBase, out var sess) ? sess : (new CookieContainer(), "2.11.0");
        using var client = CreateQbClient(cookies, normBase);
        var form = new FormUrlEncodedContent(new Dictionary<string, string> { ["hashes"] = string.Join('|', hashes) });
        using var resp = await client.PostAsync(normBase + pathResolver(apiVer), form, ct);
        return resp.IsSuccessStatusCode;
    }

    public static string ClassifyQbStage(string rawState) => rawState.Trim() switch
    {
        "uploading" or "stalledUP" or "queuedUP" or "forcedUP" or "checkingUP" => "做种中",
        "downloading" or "metaDL" or "forcedDL" or "stalledDL" or "queuedDL" or "allocating" or "checkingDL" or "moving" => "下载中",
        "pausedUP" or "stoppedUP" => "已完成（已停止做种）",
        "pausedDL" or "stoppedDL" => "已暂停",
        "error" or "missingFiles" => "错误",
        _ => rawState
    };

    // MARK: - 4. Synology DSM Clean-Room Web API (Auth + OTP + Health + Docker Container Manager)

    public static string? GetContainerRestartImpactWarning(string containerName, string imageName)
    {
        var combined = $"{containerName} {imageName}".ToLowerInvariant();
        if (combined.Contains("openlist") || combined.Contains("alist"))
            return $"重启「{containerName}」会中断当前远程 OpenList 浏览、播放与离线转存任务，确认继续？";
        if (combined.Contains("qbittorrent") || combined.Contains("qbit"))
            return $"重启「{containerName}」会暂停当前所有 BT 下载与做种任务，确认继续？";
        if (combined.Contains("aria2"))
            return $"重启「{containerName}」会中断正在执行的 Aria2 离线下载，确认继续？";
        if (combined.Contains("tailscale") || combined.Contains("nginx") || combined.Contains("caddy") || combined.Contains("traefik"))
            return $"重启网络/反代容器「{containerName}」可能导致远程连接短暂中断，确认继续？";
        return null;
    }

    public async Task<(bool Ok, bool OtpRequired, string Sid, string Did, string Message)> LoginDsmAsync(
        string baseUrl, string username, string password, string? otpCode = null, string? deviceId = null, CancellationToken ct = default)
    {
        var normBase = baseUrl.TrimEnd('/');
        var qs = new Dictionary<string, string>
        {
            ["api"] = "SYNO.API.Auth",
            ["version"] = "6",
            ["method"] = "login",
            ["account"] = username,
            ["passwd"] = password,
            ["session"] = "OpenListDrive",
            ["format"] = "sid",
            ["enable_device_token"] = "yes"
        };
        if (!string.IsNullOrWhiteSpace(otpCode)) qs["otp_code"] = otpCode.Trim();
        if (!string.IsNullOrWhiteSpace(deviceId)) qs["device_id"] = deviceId.Trim();

        try
        {
            using var content = new FormUrlEncodedContent(qs);
            using var resp = await _http.PostAsync($"{normBase}/webapi/entry.cgi", content, ct);
            var json = await resp.Content.ReadAsStringAsync(ct);
            using var doc = JsonDocument.Parse(json);
            if (doc.RootElement.TryGetProperty("success", out var okEl) && okEl.GetBoolean())
            {
                var data = doc.RootElement.GetProperty("data");
                var sid = data.TryGetProperty("sid", out var sEl) ? sEl.GetString() ?? "" : "";
                var did = data.TryGetProperty("did", out var dEl) ? dEl.GetString() ?? "" : (deviceId ?? "");
                return (true, false, sid, did, "DSM 登录成功");
            }
            var errCode = doc.RootElement.TryGetProperty("error", out var err) && err.TryGetProperty("code", out var cEl)
                ? cEl.GetInt32() : -1;
            if (errCode is 403 or 404 or 406 or 407)
                return (false, true, "", deviceId ?? "", $"DSM 需要二次验证（OTP 错误码 {errCode}），请输入 6 位动态验证码后重试");
            return (false, false, "", "", $"DSM 登录失败（错误码 {errCode}），其他服务（OpenList / qBittorrent）不受影响");
        }
        catch (Exception ex)
        {
            return (false, false, "", "", $"DSM 不可达：{ex.Message}（不影响本地及 OpenList/qBittorrent 服务）");
        }
    }

    public async Task<DsmHealthSnapshot?> FetchDsmHealthAsync(string baseUrl, string sid, CancellationToken ct = default)
    {
        var normBase = baseUrl.TrimEnd('/');
        double cpu = 0, mem = 0;
        var volumes = new List<string>();
        var disks = new List<string>();

        try
        {
            var utilUrl = $"{normBase}/webapi/entry.cgi?api=SYNO.Core.System.Utilization&version=1&method=get&_sid={Uri.EscapeDataString(sid)}";
            var utilJson = await _http.GetStringAsync(utilUrl, ct);
            using var doc = JsonDocument.Parse(utilJson);
            if (doc.RootElement.TryGetProperty("success", out var s) && s.GetBoolean() && doc.RootElement.TryGetProperty("data", out var data))
            {
                if (data.TryGetProperty("cpu", out var cpuEl))
                {
                    var user = cpuEl.TryGetProperty("user_load", out var u) ? u.GetDouble() : 0;
                    var sys = cpuEl.TryGetProperty("system_load", out var sy) ? sy.GetDouble() : 0;
                    cpu = Math.Clamp(user + sys, 0, 100);
                }
                if (data.TryGetProperty("memory", out var memEl) && memEl.TryGetProperty("real_usage", out var ru))
                    mem = ru.GetDouble();
            }
        }
        catch { }

        try
        {
            var stUrl = $"{normBase}/webapi/entry.cgi?api=SYNO.Storage.CGI.Storage&version=1&method=load_info&_sid={Uri.EscapeDataString(sid)}";
            var stJson = await _http.GetStringAsync(stUrl, ct);
            using var doc = JsonDocument.Parse(stJson);
            if (doc.RootElement.TryGetProperty("success", out var s) && s.GetBoolean() && doc.RootElement.TryGetProperty("data", out var data))
            {
                if (data.TryGetProperty("volumes", out var vols) && vols.ValueKind == JsonValueKind.Array)
                {
                    foreach (var v in vols.EnumerateArray())
                    {
                        var id = v.TryGetProperty("id", out var idEl) ? idEl.GetString() : "volume";
                        var status = v.TryGetProperty("status", out var stEl) ? stEl.GetString() : "unknown";
                        volumes.Add($"{id}: {status}");
                    }
                }
                if (data.TryGetProperty("disks", out var dks) && dks.ValueKind == JsonValueKind.Array)
                {
                    foreach (var d in dks.EnumerateArray())
                    {
                        var name = d.TryGetProperty("name", out var nEl) ? nEl.GetString() : "Disk";
                        var status = d.TryGetProperty("smart_status", out var stEl) ? stEl.GetString() : "unknown";
                        var temp = d.TryGetProperty("temp", out var tEl) ? $"{tEl.GetInt32()}°C" : "—";
                        disks.Add($"{name} · SMART={status} · {temp}");
                    }
                }
            }
        }
        catch { }

        return new DsmHealthSnapshot(cpu, mem, volumes, disks);
    }

    public async Task<(IReadOnlyList<DsmContainerItem> Containers, string? PermissionError)> FetchDsmContainersAsync(string baseUrl, string sid, CancellationToken ct = default)
    {
        var normBase = baseUrl.TrimEnd('/');
        try
        {
            var url = $"{normBase}/webapi/entry.cgi?api=SYNO.Docker.Container&version=1&method=list&limit=100&offset=0&_sid={Uri.EscapeDataString(sid)}";
            var json = await _http.GetStringAsync(url, ct);
            using var doc = JsonDocument.Parse(json);
            if (!doc.RootElement.TryGetProperty("success", out var okEl) || !okEl.GetBoolean())
                return (Array.Empty<DsmContainerItem>(), "当前 DSM 账号可能缺少 Container Manager 访问权限（已局部降级，不影响其他模块）");

            var list = new List<DsmContainerItem>();
            if (doc.RootElement.TryGetProperty("data", out var data) &&
                data.TryGetProperty("containers", out var arr) && arr.ValueKind == JsonValueKind.Array)
            {
                foreach (var c in arr.EnumerateArray())
                {
                    var name = c.TryGetProperty("name", out var nEl) ? nEl.GetString() ?? "" : "";
                    var image = c.TryGetProperty("image", out var iEl) ? iEl.GetString() ?? "" : "";
                    var status = c.TryGetProperty("status", out var sEl) ? sEl.GetString() ?? "" : "";
                    var running = status.Equals("running", StringComparison.OrdinalIgnoreCase)
                                  || (c.TryGetProperty("up", out var upEl) && upEl.ValueKind == JsonValueKind.True);
                    list.Add(new DsmContainerItem(name, image, status, running, GetContainerRestartImpactWarning(name, image)));
                }
            }
            return (list, null);
        }
        catch (Exception ex)
        {
            return (Array.Empty<DsmContainerItem>(), $"读取容器列表失败：{ex.Message}");
        }
    }

    public async Task<bool> OperateDsmContainerAsync(string baseUrl, string sid, string containerName, string method, CancellationToken ct = default)
    {
        var normBase = baseUrl.TrimEnd('/');
        var form = new FormUrlEncodedContent(new Dictionary<string, string>
        {
            ["api"] = "SYNO.Docker.Container",
            ["version"] = "1",
            ["method"] = method, // start | stop | restart
            ["name"] = containerName,
            ["_sid"] = sid
        });
        using var resp = await _http.PostAsync($"{normBase}/webapi/entry.cgi", form, ct);
        var json = await resp.Content.ReadAsStringAsync(ct);
        using var doc = JsonDocument.Parse(json);
        return doc.RootElement.TryGetProperty("success", out var ok) && ok.GetBoolean();
    }

    // MARK: - 5. Tailscale Read-Only Device API

    public async Task<(IReadOnlyList<TailscaleDeviceItem> Devices, string? Error)> FetchTailscaleDevicesAsync(string tailnet, string apiToken, CancellationToken ct = default)
    {
        if (string.IsNullOrWhiteSpace(apiToken))
            return (Array.Empty<TailscaleDeviceItem>(), "未配置 Tailscale 只读 API Token（可直接使用系统 Tailscale 客户端连接 NAS，或前往官方控制台管理）");
        try
        {
            var tn = string.IsNullOrWhiteSpace(tailnet) ? "-" : tailnet.Trim();
            using var req = new HttpRequestMessage(HttpMethod.Get, $"https://api.tailscale.com/api/v2/tailnet/{Uri.EscapeDataString(tn)}/devices");
            req.Headers.Authorization = new AuthenticationHeaderValue("Bearer", apiToken.Trim());
            using var resp = await _http.SendAsync(req, ct);
            if (!resp.IsSuccessStatusCode)
                return (Array.Empty<TailscaleDeviceItem>(), $"Tailscale API 返回 HTTP {(int)resp.StatusCode}（Token 可能已过期，可在设置中更新或使用官方控制台）");

            var json = await resp.Content.ReadAsStringAsync(ct);
            using var doc = JsonDocument.Parse(json);
            var list = new List<TailscaleDeviceItem>();
            if (doc.RootElement.TryGetProperty("devices", out var arr) && arr.ValueKind == JsonValueKind.Array)
            {
                foreach (var d in arr.EnumerateArray())
                {
                    var addrs = d.TryGetProperty("addresses", out var aEl) && aEl.ValueKind == JsonValueKind.Array
                        ? string.Join(", ", aEl.EnumerateArray().Select(x => x.GetString()).Where(s => !string.IsNullOrWhiteSpace(s)))
                        : "";
                    var connected = d.TryGetProperty("connectedToControl", out var cEl) && cEl.ValueKind is JsonValueKind.True or JsonValueKind.False
                        ? (bool?)cEl.GetBoolean() : null;
                    var lastSeen = d.TryGetProperty("lastSeen", out var lsEl) ? lsEl.GetString() ?? "未知" : "未知";
                    var statusLabel = connected == true ? "在线" : connected == false ? "离线" : "未知";
                    list.Add(new TailscaleDeviceItem(
                        Id: d.TryGetProperty("id", out var idEl) ? idEl.GetString() ?? "" : "",
                        Name: d.TryGetProperty("name", out var nEl) ? nEl.GetString() ?? "" : "",
                        Hostname: d.TryGetProperty("hostname", out var hEl) ? hEl.GetString() ?? "" : "",
                        Os: d.TryGetProperty("os", out var oEl) ? oEl.GetString() ?? "" : "",
                        AddressesDisplay: addrs,
                        StatusLabel: statusLabel,
                        LastSeen: lastSeen
                    ));
                }
            }
            return (list, null);
        }
        catch (Exception ex)
        {
            return (Array.Empty<TailscaleDeviceItem>(), $"读取 Tailscale 设备失败：{ex.Message}");
        }
    }

    public void Dispose() => _http.Dispose();
}
