using System.Collections.Concurrent;
using System.Net;
using System.Net.Http.Headers;
using System.Text;
using System.Text.Encodings.Web;
using System.Text.Json;
using System.Text.Json.Nodes;
using OpenListDrive.Core.Logging;
using OpenListDrive.Core.Models;
using OpenListDrive.Core.Paths;
using OpenListDrive.Core.Security;

namespace OpenListDrive.SDK;

public delegate void TransferProgressCallback(long completedBytes, long totalBytes, double bytesPerSecond);

/// <summary>
/// Full-featured native OpenList v3/v4 HTTP API client (100% parity with macOS OpenListClient):
/// - Zero full-file RAM buffering (streaming PUT /api/fs/put & streaming Range GET)
/// - Post-upload verification with eventual-consistency refresh retry
/// - 180-second extended timeout + progressive streaming pagination for huge cloud folders
/// - Strict error classification & TLS validation enabled by default
/// </summary>
public sealed class OpenRangeStreamResult : IAsyncDisposable, IDisposable
{
    private readonly HttpResponseMessage _response;
    public Stream Stream { get; }
    public long? ContentLength => _response.Content.Headers.ContentLength;
    public HttpStatusCode StatusCode => _response.StatusCode;

    public OpenRangeStreamResult(HttpResponseMessage response, Stream stream)
    {
        _response = response;
        Stream = stream;
    }

    public void Dispose()
    {
        Stream.Dispose();
        _response.Dispose();
    }

    public async ValueTask DisposeAsync()
    {
        await Stream.DisposeAsync();
        _response.Dispose();
    }
}

public sealed class OpenListClient : IDisposable
{
    private readonly HttpClient _http;
    private readonly HttpClient _longListHttp;
    private readonly HttpClient _streamHttp;
    private readonly ConcurrentDictionary<string, bool> _proxyRequiredMounts = new(StringComparer.OrdinalIgnoreCase);
    private string? _authToken;
    private static readonly JsonSerializerOptions JsonOpts = new() { PropertyNameCaseInsensitive = true };
    // Never HTML-escape '+' as '\u002B' (Go jsoniter rejects "2026-12-18T02:34:19\u002B08:00" as invalid RFC3339!)
    public static readonly JsonSerializerOptions RelaxedJsonOpts = new()
    {
        Encoder = JavaScriptEncoder.UnsafeRelaxedJsonEscaping
    };

    public Uri BaseUri { get; }

    public OpenListClient(
        Uri baseUri,
        string? token = null,
        ProxyMode proxyMode = ProxyMode.System,
        string? proxyHost = null,
        int proxyPort = 7890,
        int timeoutSeconds = 30)
    {
        BaseUri = baseUri;
        _authToken = token;

        _http = new HttpClient(BuildHandler(proxyMode, proxyHost, proxyPort))
        {
            BaseAddress = baseUri,
            Timeout = TimeSpan.FromSeconds(Math.Max(10, timeoutSeconds))
        };
        _longListHttp = new HttpClient(BuildHandler(proxyMode, proxyHost, proxyPort))
        {
            BaseAddress = baseUri,
            Timeout = TimeSpan.FromSeconds(180) // Extended timeout for huge upstream cloud folders
        };
        _streamHttp = new HttpClient(BuildHandler(proxyMode, proxyHost, proxyPort))
        {
            BaseAddress = baseUri,
            Timeout = Timeout.InfiniteTimeSpan // Long-lived streaming downloads & CFAPI hydration pipelines
        };
    }

    private static SocketsHttpHandler BuildHandler(ProxyMode mode, string? host, int port)
    {
        var handler = new SocketsHttpHandler
        {
            AutomaticDecompression = DecompressionMethods.GZip | DecompressionMethods.Deflate,
            MaxConnectionsPerServer = 8,
            PooledConnectionLifetime = TimeSpan.FromMinutes(5)
        };
        switch (mode)
        {
            case ProxyMode.None:
                handler.UseProxy = false;
                break;
            case ProxyMode.CustomHttp when !string.IsNullOrWhiteSpace(host):
                handler.UseProxy = true;
                handler.Proxy = new WebProxy($"http://{host}:{port}");
                break;
            case ProxyMode.CustomSocks5 when !string.IsNullOrWhiteSpace(host):
                handler.UseProxy = true;
                handler.Proxy = new WebProxy($"socks5://{host}:{port}");
                break;
            default:
                handler.UseProxy = true;
                break;
        }
        return handler;
    }

    public void Dispose()
    {
        _http.Dispose();
        _longListHttp.Dispose();
        _streamHttp.Dispose();
    }

    public void SetToken(string? token) => _authToken = token;
    public string? CurrentToken => _authToken;

    // MARK: - Health & Auth

    public async Task<bool> PingAsync(CancellationToken ct = default)
    {
        try
        {
            using var cts = CancellationTokenSource.CreateLinkedTokenSource(ct);
            cts.CancelAfter(TimeSpan.FromSeconds(5));
            using var resp = await _http.GetAsync("/ping", cts.Token);
            if (!resp.IsSuccessStatusCode) return false;
            var txt = (await resp.Content.ReadAsStringAsync(cts.Token)).Trim();
            return txt.Equals("pong", StringComparison.OrdinalIgnoreCase);
        }
        catch
        {
            return false;
        }
    }

    public async Task<string> LoginAsync(string username, string password, string otpCode = "", CancellationToken ct = default)
    {
        var body = new Dictionary<string, object>
        {
            ["username"] = username,
            ["password"] = password,
            ["otp_code"] = otpCode
        };
        var data = await RequestJsonAsync<JsonElement>(HttpMethod.Post, "/api/auth/login", body, requiresAuth: false, ct: ct);
        var token = data.TryGetProperty("token", out var tokProp) ? tokProp.GetString() : null;
        if (string.IsNullOrWhiteSpace(token))
            throw new OpenListException(OpenListErrorKind.AuthExpired, "登录响应缺少有效 Token");
        _authToken = token;
        return token;
    }

    public const int FullWebDavPermissionMask = 0x3FF; // hidden..remove + webdav_read (1<<8) + webdav_manage (1<<9)

    /// <summary>
    /// Verifies Basic Auth against the site's WebDAV endpoint (`/dav/`) and, when authenticated as an
    /// OpenList admin, ensures the user's permission bitmask includes `webdav_read` (256) and `webdav_manage` (512)
    /// (plus mkdir/rename/move/copy/remove) so `rclone mount` MKCOL / MOVE / PUT / DELETE never fail with 403 Forbidden.
    /// Returns the verified password (which may be refreshed on local OpenList if the vault drifted from `data.db`).
    /// </summary>
    public async Task<(bool Ready, string EffectivePassword, string Diagnostic)> EnsureWebDavWriteAccessAsync(
        Uri webDavUri,
        string username,
        string? password,
        bool allowLocalAdminPasswordSync,
        CancellationToken ct = default)
    {
        var effectiveUser = string.IsNullOrWhiteSpace(username) ? "admin" : username.Trim();
        var effectivePass = password ?? "";
        var normalizedDav = webDavUri.AbsoluteUri.EndsWith('/') ? webDavUri : new Uri(webDavUri.AbsoluteUri + "/");

        UserAccountInfo? me = null;
        try { me = await MeAsync(ct); } catch { }

        if (me is not null && !string.IsNullOrWhiteSpace(me.Username))
            effectiveUser = me.Username;

        // Step 1: Ensure admin user explicitly carries full WebDAV read + manage bits (0x3FF) in OpenList DB
        if (me is { IsAdmin: true } && (me.PermissionMask & FullWebDavPermissionMask) != FullWebDavPermissionMask)
        {
            try
            {
                var updatedMask = me.PermissionMask | FullWebDavPermissionMask;
                var body = new Dictionary<string, object>
                {
                    ["id"] = me.Id,
                    ["username"] = me.Username,
                    ["password"] = "",
                    ["base_path"] = me.BasePath,
                    ["role"] = me.Role,
                    ["permission"] = updatedMask,
                    ["disabled"] = me.Disabled
                };
                await RequestOptionalJsonAsync<JsonElement>(HttpMethod.Post, "/api/admin/user/update", body, requiresAuth: true, ct: ct);
                DiagnosticLogger.Shared.Info("VirtualDisk", $"Upgraded OpenList user '{me.Username}' permission mask {me.PermissionMask} -> {updatedMask} (webdav_manage enabled)");
            }
            catch (Exception ex)
            {
                DiagnosticLogger.Shared.Warn("VirtualDisk", $"Could not auto-upgrade WebDAV permission mask for '{me.Username}': {ex.Message}");
            }
        }

        // Step 2: Live Basic Auth PROPFIND preflight against /dav/
        var probeStatus = await ProbeWebDavAuthAsync(normalizedDav, effectiveUser, effectivePass, ct);
        if (probeStatus is HttpStatusCode.MultiStatus or HttpStatusCode.OK)
        {
            var canManage = me is null || me.IsAdmin || (me.PermissionMask & (1 << 9)) != 0;
            if (!canManage)
                return (false, effectivePass, $"账号 {effectiveUser} 缺少 OpenList「WebDAV 管理」权限，移动/写入将返回 403。请在管理后台勾选 WebDAV 管理。");
            return (true, effectivePass, $"WebDAV Basic Auth verified ({(int)probeStatus}) as {effectiveUser}");
        }

        // Step 3: On local OpenList, if JWT works as admin but Basic Auth failed (e.g. imported backup changed admin password
        // or vault password was empty), sync the vault password into local OpenList via /api/admin/user/update!
        if (allowLocalAdminPasswordSync && me is { IsAdmin: true })
        {
            if (string.IsNullOrWhiteSpace(effectivePass))
                effectivePass = $"OpenList-{Guid.NewGuid():N}"[..17];
            try
            {
                var body = new Dictionary<string, object>
                {
                    ["id"] = me.Id,
                    ["username"] = me.Username,
                    ["password"] = effectivePass,
                    ["base_path"] = me.BasePath,
                    ["role"] = me.Role,
                    ["permission"] = me.PermissionMask | FullWebDavPermissionMask,
                    ["disabled"] = false
                };
                await RequestOptionalJsonAsync<JsonElement>(HttpMethod.Post, "/api/admin/user/update", body, requiresAuth: true, ct: ct);
                await LoginAsync(me.Username, effectivePass, ct: ct);
                probeStatus = await ProbeWebDavAuthAsync(normalizedDav, effectiveUser, effectivePass, ct);
                if (probeStatus is HttpStatusCode.MultiStatus or HttpStatusCode.OK)
                {
                    DiagnosticLogger.Shared.Info("VirtualDisk", $"Resynced local OpenList WebDAV credentials for '{effectiveUser}' (PROPFIND={(int)probeStatus})");
                    return (true, effectivePass, $"Local WebDAV password resynced & verified ({(int)probeStatus})");
                }
            }
            catch (Exception ex)
            {
                DiagnosticLogger.Shared.Warn("VirtualDisk", $"Local OpenList WebDAV password sync failed: {ex.Message}");
            }
        }

        return (false, effectivePass, $"WebDAV 凭据预检返回 HTTP {(int)probeStatus}（user={effectiveUser}，hasPassword={!string.IsNullOrEmpty(effectivePass)}）；请确认密码与 WebDAV 管理权限");
    }

    private async Task<HttpStatusCode> ProbeWebDavAuthAsync(Uri webDavUri, string username, string password, CancellationToken ct)
    {
        try
        {
            using var req = new HttpRequestMessage(new HttpMethod("PROPFIND"), webDavUri);
            req.Headers.Add("Depth", "0");
            if (!string.IsNullOrEmpty(username) && !string.IsNullOrEmpty(password))
            {
                var token = Convert.ToBase64String(Encoding.UTF8.GetBytes($"{username}:{password}"));
                req.Headers.Authorization = new AuthenticationHeaderValue("Basic", token);
            }
            req.Content = new StringContent(
                """<?xml version="1.0" encoding="utf-8"?><d:propfind xmlns:d="DAV:"><d:prop><d:resourcetype/></d:prop></d:propfind>""",
                Encoding.UTF8, "application/xml");
            using var resp = await _http.SendAsync(req, HttpCompletionOption.ResponseHeadersRead, ct);
            return resp.StatusCode;
        }
        catch
        {
            return HttpStatusCode.ServiceUnavailable;
        }
    }

    public async Task<UserAccountInfo> MeAsync(CancellationToken ct = default)
    {
        var data = await RequestJsonAsync<JsonElement>(HttpMethod.Get, "/api/me", null, requiresAuth: true, ct: ct);
        return new UserAccountInfo(
            Id: data.TryGetProperty("id", out var id) ? id.GetInt32() : 0,
            Username: data.TryGetProperty("username", out var u) ? u.GetString() ?? "" : "",
            BasePath: data.TryGetProperty("base_path", out var bp) ? OpenListPath.Normalize(bp.GetString()) : "/",
            Role: data.TryGetProperty("role", out var r) ? r.GetInt32() : 0,
            PermissionMask: data.TryGetProperty("permission", out var pm) ? pm.GetInt32() : 0,
            Disabled: data.TryGetProperty("disabled", out var d) && d.ValueKind == JsonValueKind.True);
    }

    // MARK: - Directory Listing (with 180s Timeout & Progressive Pagination)

    public async Task<DirectoryListing> ListDirectoryAsync(
        string path,
        string password = "",
        int page = 1,
        int perPage = 250,
        bool refresh = false,
        CancellationToken ct = default)
    {
        var normPath = OpenListPath.Normalize(path);
        var body = new Dictionary<string, object>
        {
            ["path"] = normPath,
            ["password"] = password,
            ["page"] = page,
            ["per_page"] = perPage,
            ["refresh"] = refresh
        };
        var data = await RequestJsonAsync<JsonElement>(HttpMethod.Post, "/api/fs/list", body, requiresAuth: true, useLongTimeout: true, ct: ct);
        var provider = data.TryGetProperty("provider", out var pr) ? pr.GetString() ?? "" : "";
        var canWrite = data.TryGetProperty("write", out var wr) && wr.ValueKind == JsonValueKind.True;
        var total = data.TryGetProperty("total", out var tot) && tot.ValueKind == JsonValueKind.Number ? tot.GetInt32() : 0;
        var readme = data.TryGetProperty("readme", out var rd) ? rd.GetString() ?? "" : "";

        var items = new List<RemoteFileItem>();
        if (data.TryGetProperty("content", out var content) && content.ValueKind == JsonValueKind.Array)
        {
            foreach (var elem in content.EnumerateArray())
            {
                items.Add(ParseFileItem(elem, normPath, provider, canWrite));
            }
        }
        return new DirectoryListing(normPath, items, Math.Max(total, items.Count), provider, canWrite, readme);
    }

    public Task<DirectoryListing> ListAllEntriesAsync(
        string path,
        string password = "",
        int perPage = 250,
        bool refresh = false,
        CancellationToken ct = default)
        => ListAllEntriesProgressiveAsync(path, password, perPage, refresh, null, ct);

    public async Task<DirectoryListing> ListAllEntriesProgressiveAsync(
        string path,
        string password = "",
        int perPage = 250,
        bool refresh = false,
        Action<DirectoryListing, int>? onBatch = null,
        CancellationToken ct = default)
    {
        var page = 1;
        var allItems = new List<RemoteFileItem>();
        var seen = new HashSet<string>(StringComparer.Ordinal);
        var provider = "";
        var canWrite = false;
        var readme = "";
        var total = 0;

        while (true)
        {
            ct.ThrowIfCancellationRequested();
            DirectoryListing batch;
            try
            {
                batch = await ListDirectoryAsync(path, password, page, perPage, page == 1 && refresh, ct);
            }
            catch (OpenListException ex) when (ex.Kind == OpenListErrorKind.NetworkError)
            {
                await Task.Delay(800, ct);
                batch = await ListDirectoryAsync(path, password, page, perPage, false, ct);
            }

            provider = batch.Provider;
            canWrite = batch.CanWrite;
            if (page == 1) readme = batch.Readme;
            total = Math.Max(total, batch.Total);
            var previous = allItems.Count;
            foreach (var entry in batch.Items)
                if (seen.Add(entry.Path)) allItems.Add(entry);
            total = Math.Max(total, allItems.Count);
            if (allItems.Count == previous && previous < total)
                throw new IOException("目录分页为空或重复，已保留原索引");

            onBatch?.Invoke(new DirectoryListing(path, allItems.ToList(), total, provider, canWrite, readme), page);

            if (allItems.Count >= total)
                break;
            page++;
        }

        return new DirectoryListing(path, allItems, total, provider, canWrite, readme);
    }

    public async Task<RemoteFileItem> GetItemAsync(string path, string password = "", CancellationToken ct = default)
    {
        var normPath = OpenListPath.Normalize(path);
        var body = new Dictionary<string, object> { ["path"] = normPath, ["password"] = password };
        var data = await RequestJsonAsync<JsonElement>(HttpMethod.Post, "/api/fs/get", body, requiresAuth: true, ct: ct);
        return ParseFileItem(data, OpenListPath.Parent(normPath), null, true, explicitFullPath: normPath);
    }

    public async Task MkdirAsync(string path, CancellationToken ct = default)
    {
        await RequestOptionalJsonAsync<JsonElement>(
            HttpMethod.Post, "/api/fs/mkdir",
            new Dictionary<string, object> { ["path"] = OpenListPath.Normalize(path) },
            requiresAuth: true, ct: ct);
    }

    public async Task RenameAsync(string path, string newName, CancellationToken ct = default)
    {
        await RequestOptionalJsonAsync<JsonElement>(
            HttpMethod.Post, "/api/fs/rename",
            new Dictionary<string, object> { ["path"] = OpenListPath.Normalize(path), ["name"] = newName },
            requiresAuth: true, ct: ct);
    }

    public async Task MoveAsync(string srcDir, string dstDir, IEnumerable<string> names, CancellationToken ct = default)
    {
        await RequestOptionalJsonAsync<JsonElement>(
            HttpMethod.Post, "/api/fs/move",
            new Dictionary<string, object>
            {
                ["src_dir"] = OpenListPath.Normalize(srcDir),
                ["dst_dir"] = OpenListPath.Normalize(dstDir),
                ["names"] = names.ToList()
            },
            requiresAuth: true, ct: ct);
    }

    public async Task CopyAsync(string srcDir, string dstDir, IEnumerable<string> names, CancellationToken ct = default)
    {
        await RequestOptionalJsonAsync<JsonElement>(
            HttpMethod.Post, "/api/fs/copy",
            new Dictionary<string, object>
            {
                ["src_dir"] = OpenListPath.Normalize(srcDir),
                ["dst_dir"] = OpenListPath.Normalize(dstDir),
                ["names"] = names.ToList()
            },
            requiresAuth: true, ct: ct);
    }

    public async Task RemoveAsync(string dir, IEnumerable<string> names, CancellationToken ct = default)
    {
        await RequestOptionalJsonAsync<JsonElement>(
            HttpMethod.Post, "/api/fs/remove",
            new Dictionary<string, object>
            {
                ["dir"] = OpenListPath.Normalize(dir),
                ["names"] = names.ToList()
            },
            requiresAuth: true, ct: ct);
    }

    public async Task<List<RemoteFileItem>> SearchAsync(string parent, string keywords, int page = 1, int perPage = 100, CancellationToken ct = default)
    {
        var body = new Dictionary<string, object>
        {
            ["parent"] = OpenListPath.Normalize(parent),
            ["keywords"] = keywords,
            ["scope"] = 0,
            ["page"] = page,
            ["per_page"] = perPage,
            ["password"] = ""
        };
        var data = await RequestJsonAsync<JsonElement>(HttpMethod.Post, "/api/fs/search", body, requiresAuth: true, ct: ct);
        var list = new List<RemoteFileItem>();
        if (data.TryGetProperty("content", out var content) && content.ValueKind == JsonValueKind.Array)
        {
            foreach (var elem in content.EnumerateArray())
            {
                var p = elem.TryGetProperty("parent", out var pp) ? OpenListPath.Normalize(pp.GetString()) : OpenListPath.Normalize(parent);
                list.Add(ParseFileItem(elem, p, null, true));
            }
        }
        return list;
    }

    // MARK: - Streaming Upload with Mandatory Upload Confirmation

    public async Task<RemoteFileItem> UploadFileStreamAsync(
        string localFilePath,
        string remotePath,
        bool asTask = false,
        bool verifyChecksum = true,
        BandwidthThrottle? throttle = null,
        TransferProgressCallback? progress = null,
        CancellationToken ct = default,
        Action? onStreamSentToServer = null)
    {
        var normPath = OpenListPath.Normalize(remotePath);
        var fileInfo = new FileInfo(localFilePath);
        var fileSize = fileInfo.Length;

        using var uploadStream = new FileStream(localFilePath, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete, 256 * 1024, useAsync: true);
        using var content = new ThrottledStreamContent(uploadStream, fileSize, throttle, progress, onStreamSentToServer);
        content.Headers.ContentType = new MediaTypeHeaderValue("application/octet-stream");
        content.Headers.ContentLength = fileSize;

        using var req = new HttpRequestMessage(HttpMethod.Put, "/api/fs/put") { Content = content };
        if (!string.IsNullOrEmpty(_authToken))
            req.Headers.TryAddWithoutValidation("Authorization", _authToken);
        req.Headers.TryAddWithoutValidation("File-Path", OpenListPath.HeaderEncode(normPath));
        req.Headers.TryAddWithoutValidation("As-Task", asTask ? "true" : "false");

        using var uploadClient = new HttpClient { BaseAddress = BaseUri, Timeout = Timeout.InfiniteTimeSpan };
        HttpResponseMessage resp;
        try
        {
            resp = await uploadClient.SendAsync(req, HttpCompletionOption.ResponseContentRead, ct);
        }
        catch (OperationCanceledException) when (ct.IsCancellationRequested)
        {
            throw new OpenListException(OpenListErrorKind.Cancelled, "上传已取消");
        }
        catch (Exception ex)
        {
            throw new OpenListException(OpenListErrorKind.NetworkError, $"上传网络异常: {ex.Message}", inner: ex);
        }

        using (resp)
        {
            var respText = await resp.Content.ReadAsStringAsync(ct);
            DiagnosticLogger.Shared.Info("OpenListSDK", $"PUT /api/fs/put '{normPath}' ({fileSize} bytes) -> HTTP {(int)resp.StatusCode}");
            ValidateEnvelope(resp.StatusCode, respText);
        }

        // Mandatory Upload Confirmation (with up to 3 eventual-consistency refresh retries for remote/crypt drives!)
        RemoteFileItem? confirmed = null;
        Exception? lastVerifyErr = null;
        int[] retryDelaysMs = [0, 600, 1500, 3000];
        for (var attempt = 0; attempt < retryDelaysMs.Length; attempt++)
        {
            if (retryDelaysMs[attempt] > 0)
            {
                await Task.Delay(retryDelaysMs[attempt], ct);
                _ = await SafeListRefreshAsync(OpenListPath.Parent(normPath), ct);
            }
            try
            {
                confirmed = await GetItemAsync(normPath, ct: ct);
                break;
            }
            catch (OpenListException ex) when (ex.IsConfirmedNotFound || ex.Kind == OpenListErrorKind.ServerError)
            {
                lastVerifyErr = ex;
                if (attempt == 0)
                    _ = await SafeListRefreshAsync(OpenListPath.Parent(normPath), ct);
            }
        }

        if (confirmed is null)
        {
            throw new OpenListException(OpenListErrorKind.UploadVerificationFailed,
                $"上传返回成功，但云端确认读取失败: {lastVerifyErr?.Message}", inner: lastVerifyErr);
        }

        if (confirmed.Size >= 0 && confirmed.Size != fileSize)
        {
            var isCrypt = (confirmed.Provider ?? "").Contains("crypt", StringComparison.OrdinalIgnoreCase);
            if (isCrypt && confirmed.Size > 0)
            {
                DiagnosticLogger.Shared.Warn("OpenListSDK", $"Crypt drive size note for '{normPath}': local={fileSize}, remote={confirmed.Size}");
            }
            else
            {
                throw new OpenListException(OpenListErrorKind.UploadVerificationFailed,
                    $"云端文件大小不匹配（本地 {fileSize} 字节，云端 {confirmed.Size} 字节）");
            }
        }

        if (verifyChecksum && confirmed.PreferredHash is { } hash)
        {
            var ok = await ChecksumVerifier.VerifyAsync(localFilePath, hash.Algorithm, hash.Value, ct);
            if (!ok)
            {
                throw new OpenListException(OpenListErrorKind.ChecksumMismatch,
                    $"校验和不匹配 ({hash.Algorithm})");
            }
        }

        return confirmed;
    }

    // MARK: - Streaming Download with HTTP Range Resume & Atomic Local Write

    public async Task<RemoteFileItem> DownloadFileStreamAsync(
        string remotePath,
        string destinationFilePath,
        string? resumeTempPath = null,
        bool verifyChecksum = true,
        BandwidthThrottle? throttle = null,
        TransferProgressCallback? progress = null,
        CancellationToken ct = default)
    {
        var item = await GetItemAsync(remotePath, ct: ct);
        if (item.IsDir)
            throw new OpenListException(OpenListErrorKind.ServerError, $"不能直接下载目录: {remotePath}", 400);

        var downloadUri = ResolveDownloadUri(item);
        Directory.CreateDirectory(Path.GetDirectoryName(destinationFilePath)!);

        var tempPath = resumeTempPath ?? Path.Combine(
            Path.GetDirectoryName(destinationFilePath)!,
            $".{Path.GetFileName(destinationFilePath)}.{Guid.NewGuid():N}.openlistdrive.tmp");

        long existingOffset = 0;
        if (File.Exists(tempPath))
        {
            var len = new FileInfo(tempPath).Length;
            if (len > 0 && (item.Size <= 0 || len < item.Size))
                existingOffset = len;
        }

        using var dlClient = new HttpClient { Timeout = Timeout.InfiniteTimeSpan };
        HttpResponseMessage resp = await SendDownloadRequestAsync(dlClient, downloadUri, existingOffset, null, ct);

        // Automatic fallback to OpenList's /p/<path>?force=1&d=1 proxy when direct CDN URLs reject
        // missing driver headers (e.g., Quark/UC HTTP 412 Precondition Failed, Baidu/115 HTTP 403).
        if (ShouldFallbackToProxy(downloadUri, resp.StatusCode))
        {
            var originalCode = (int)resp.StatusCode;
            resp.Dispose();
            RememberMountRequiresProxy(item.Path);
            var proxyUri = BuildProxyStreamUri(item.Path, item.Sign);
            DiagnosticLogger.Shared.Info("OpenListSDK",
                $"Direct download returned HTTP {originalCode} for '{item.Path}' (provider='{item.Provider}'); retrying via OpenList /p/ proxy");
            resp = await SendDownloadRequestAsync(dlClient, proxyUri, existingOffset, null, ct);
        }

        using (resp)
        {
            if (resp.StatusCode == HttpStatusCode.Unauthorized)
                throw new OpenListException(OpenListErrorKind.AuthExpired, "下载鉴权失败 (HTTP 401)", 401);
            if (resp.StatusCode == HttpStatusCode.NotFound)
                throw new OpenListException(OpenListErrorKind.NotFound, "下载对象不存在 (HTTP 404)", 404);
            if (resp.StatusCode is not HttpStatusCode.OK and not HttpStatusCode.PartialContent)
                throw new OpenListException(OpenListErrorKind.ServerError, $"下载失败 HTTP {(int)resp.StatusCode}", (int)resp.StatusCode);

            var isResumed = resp.StatusCode == HttpStatusCode.PartialContent && existingOffset > 0;
            var mode = isResumed ? FileMode.OpenOrCreate : FileMode.Create;
            long written = isResumed ? existingOffset : 0;
            var totalExpected = item.Size > 0 ? item.Size : Math.Max(0, (resp.Content.Headers.ContentLength ?? 0) + written);

            await using (var remoteStream = await resp.Content.ReadAsStreamAsync(ct))
            await using (var fs = new FileStream(tempPath, mode, FileAccess.Write, FileShare.None, 256 * 1024, useAsync: true))
            {
                if (isResumed) fs.Seek(0, SeekOrigin.End);
                var buffer = new byte[256 * 1024];
                var start = DateTimeOffset.UtcNow;
                var lastEmit = start;
                int read;
                while ((read = await remoteStream.ReadAsync(buffer, ct)) > 0)
                {
                    if (throttle is not null)
                        await throttle.ConsumeAsync(read, ct);
                    await fs.WriteAsync(buffer.AsMemory(0, read), ct);
                    written += read;

                    var now = DateTimeOffset.UtcNow;
                    if ((now - lastEmit).TotalMilliseconds >= 150)
                    {
                        var elapsed = Math.Max(0.01, (now - start).TotalSeconds);
                        progress?.Invoke(written, totalExpected, (written - (isResumed ? existingOffset : 0)) / elapsed);
                        lastEmit = now;
                    }
                }
                await fs.FlushAsync(ct);
            }

            if (verifyChecksum && item.PreferredHash is { } hash)
            {
                var ok = await ChecksumVerifier.VerifyAsync(tempPath, hash.Algorithm, hash.Value, ct);
                if (!ok)
                {
                    try { File.Delete(tempPath); } catch { }
                    throw new OpenListException(OpenListErrorKind.ChecksumMismatch, $"下载校验失败 ({hash.Algorithm})");
                }
            }

            File.Move(tempPath, destinationFilePath, overwrite: true);
            progress?.Invoke(written, totalExpected, 0);
            return item;
        }
    }

    /// <summary>
    /// Streaming HTTP Range read directly into a buffer — used by WinFsp Virtual Disk for instant random-access video seeking!
    /// </summary>
    public async Task<int> ReadRangeAsync(RemoteFileItem item, long offset, Memory<byte> destination, CancellationToken ct = default)
    {
        if (destination.Length == 0 || (item.Size > 0 && offset >= item.Size))
            return 0;

        var end = item.Size > 0
            ? Math.Min(item.Size - 1, offset + destination.Length - 1)
            : offset + destination.Length - 1;

        var uri = ResolveDownloadUri(item);
        var resp = await SendDownloadRequestAsync(_http, uri, offset, end, ct);
        if (ShouldFallbackToProxy(uri, resp.StatusCode))
        {
            var originalCode = (int)resp.StatusCode;
            resp.Dispose();
            RememberMountRequiresProxy(item.Path);
            var proxyUri = BuildProxyStreamUri(item.Path, item.Sign);
            DiagnosticLogger.Shared.Info("OpenListSDK",
                $"Range read returned HTTP {originalCode} for '{item.Path}' (provider='{item.Provider}'); retrying via OpenList /p/ proxy");
            resp = await SendDownloadRequestAsync(_http, proxyUri, offset, end, ct);
        }

        using (resp)
        {
            if (!resp.IsSuccessStatusCode)
                throw new OpenListException(OpenListErrorKind.ServerError, $"分片读取失败 HTTP {(int)resp.StatusCode}", (int)resp.StatusCode);

            await using var stream = await resp.Content.ReadAsStreamAsync(ct);
            var totalRead = 0;
            while (totalRead < destination.Length)
            {
                var n = await stream.ReadAsync(destination[totalRead..], ct);
                if (n == 0) break;
                totalRead += n;
            }
            return totalRead;
        }
    }

    /// <summary>
    /// Opens a single persistent streaming HTTP Range connection (`[offset, offset + length - 1]`)
    /// with automatic `/p/?force=1&amp;d=1` fallback on 412/403/401/410.
    /// Used by the upgraded Windows CFAPI 2 MB double-buffered hydration pipeline so large files
    /// stream at full network speed instead of serial 256 KB round-trips.
    /// </summary>
    public async Task<OpenRangeStreamResult> OpenRangeStreamAsync(
        RemoteFileItem item,
        long offset,
        long length,
        CancellationToken ct = default)
    {
        long? rangeEnd = null;
        if (length > 0)
        {
            var requestedEnd = offset + length - 1;
            rangeEnd = item.Size > 0 ? Math.Min(item.Size - 1, requestedEnd) : requestedEnd;
        }

        var uri = ResolveDownloadUri(item);
        var resp = await SendDownloadRequestAsync(_streamHttp, uri, offset, rangeEnd, ct);
        if (ShouldFallbackToProxy(uri, resp.StatusCode))
        {
            var originalCode = (int)resp.StatusCode;
            resp.Dispose();
            RememberMountRequiresProxy(item.Path);
            var proxyUri = BuildProxyStreamUri(item.Path, item.Sign);
            DiagnosticLogger.Shared.Info("OpenListSDK",
                $"Streaming range returned HTTP {originalCode} for '{item.Path}' (provider='{item.Provider}'); retrying via OpenList /p/ proxy");
            resp = await SendDownloadRequestAsync(_streamHttp, proxyUri, offset, rangeEnd, ct);
        }

        if (!resp.IsSuccessStatusCode)
        {
            var code = (int)resp.StatusCode;
            resp.Dispose();
            if (code == 401)
                throw new OpenListException(OpenListErrorKind.AuthExpired, "流式读取鉴权失败 (HTTP 401)", 401);
            if (code == 404)
                throw new OpenListException(OpenListErrorKind.NotFound, "流式读取对象不存在 (HTTP 404)", 404);
            throw new OpenListException(OpenListErrorKind.ServerError, $"流式分片读取失败 HTTP {code}", code);
        }

        try
        {
            var stream = await resp.Content.ReadAsStreamAsync(ct);
            return new OpenRangeStreamResult(resp, stream);
        }
        catch
        {
            resp.Dispose();
            throw;
        }
    }

    private async Task<HttpResponseMessage> SendDownloadRequestAsync(
        HttpClient client,
        Uri uri,
        long rangeStart,
        long? rangeEnd,
        CancellationToken ct)
    {
        using var req = new HttpRequestMessage(HttpMethod.Get, uri);
        if (uri.Host.Equals(BaseUri.Host, StringComparison.OrdinalIgnoreCase) && !string.IsNullOrEmpty(_authToken))
            req.Headers.TryAddWithoutValidation("Authorization", _authToken);
        if (rangeStart > 0 || rangeEnd.HasValue)
            req.Headers.Range = new RangeHeaderValue(rangeStart, rangeEnd);
        return await client.SendAsync(req, HttpCompletionOption.ResponseHeadersRead, ct);
    }

    public bool ShouldPreferProxyStream(RemoteFileItem item)
    {
        if (MountRequiresProxy(item.Path))
            return true;
        var provider = item.Provider ?? "";
        if (provider.Equals("Quark", StringComparison.OrdinalIgnoreCase)
            || provider.Equals("QuarkOrUC", StringComparison.OrdinalIgnoreCase)
            || provider.Equals("UC", StringComparison.OrdinalIgnoreCase)
            || provider.StartsWith("BaiduNetdisk", StringComparison.OrdinalIgnoreCase)
            || provider.StartsWith("115", StringComparison.OrdinalIgnoreCase))
        {
            return true;
        }
        return false;
    }

    public bool ShouldFallbackToProxy(Uri attemptedUri, HttpStatusCode statusCode)
    {
        if (statusCode is not (HttpStatusCode.PreconditionFailed or HttpStatusCode.Forbidden or HttpStatusCode.Unauthorized or HttpStatusCode.Gone))
            return false;
        // Only fall back if we haven't already hit this OpenList server's /p/ proxy endpoint
        var isAlreadyLocalProxy = attemptedUri.Host.Equals(BaseUri.Host, StringComparison.OrdinalIgnoreCase)
            && attemptedUri.Port == BaseUri.Port
            && attemptedUri.AbsolutePath.StartsWith("/p/", StringComparison.Ordinal);
        return !isAlreadyLocalProxy;
    }

    public void RememberMountRequiresProxy(string remotePath)
    {
        var mount = ExtractTopMount(remotePath);
        if (!string.IsNullOrEmpty(mount) && _proxyRequiredMounts.Count < 128)
            _proxyRequiredMounts[mount] = true;
    }

    private bool MountRequiresProxy(string remotePath)
    {
        var mount = ExtractTopMount(remotePath);
        return !string.IsNullOrEmpty(mount) && _proxyRequiredMounts.ContainsKey(mount);
    }

    private static string ExtractTopMount(string remotePath)
    {
        var norm = OpenListPath.Normalize(remotePath);
        var idx = norm.IndexOf('/', 1);
        return idx > 1 ? norm[..idx] : norm;
    }

    private static string EncodeUrlPath(string normPath)
        => string.Join("/", normPath.Split('/').Select(Uri.EscapeDataString));

    public Uri ResolveDownloadUri(RemoteFileItem item)
    {
        if (ShouldPreferProxyStream(item))
            return BuildProxyStreamUri(item.Path, item.Sign);

        if (!string.IsNullOrWhiteSpace(item.RawUrl) && Uri.TryCreate(item.RawUrl, UriKind.Absolute, out var rawUri))
            return rawUri;

        var norm = OpenListPath.Normalize(item.Path);
        var rel = "/d" + EncodeUrlPath(norm);
        if (!string.IsNullOrEmpty(item.Sign))
            rel += "?sign=" + Uri.EscapeDataString(item.Sign);
        return new Uri(BaseUri, rel);
    }

    public Uri BuildProxyStreamUri(string remotePath, string? sign = null)
    {
        var norm = OpenListPath.Normalize(remotePath);
        var rel = "/p" + EncodeUrlPath(norm) + "?force=1&d=1";
        if (!string.IsNullOrEmpty(sign))
            rel += "&sign=" + Uri.EscapeDataString(sign);
        return new Uri(BaseUri, rel);
    }

    // MARK: - Admin Storage Convenience

    public async Task<List<StorageMountInfo>> ListStoragesAsync(CancellationToken ct = default)
    {
        var data = await RequestJsonAsync<JsonElement>(HttpMethod.Get, "/api/admin/storage/list?page=1&per_page=200", null, requiresAuth: true, ct: ct);
        var list = new List<StorageMountInfo>();
        if (data.TryGetProperty("content", out var arr) && arr.ValueKind == JsonValueKind.Array)
        {
            foreach (var elem in arr.EnumerateArray())
            {
                long? totalSpace = null, freeSpace = null;
                if (elem.TryGetProperty("mount_details", out var md) && md.ValueKind == JsonValueKind.Object)
                {
                    if (md.TryGetProperty("total_space", out var ts) && ts.ValueKind == JsonValueKind.Number) totalSpace = ts.GetInt64();
                    if (md.TryGetProperty("free_space", out var fs) && fs.ValueKind == JsonValueKind.Number) freeSpace = fs.GetInt64();
                }
                list.Add(new StorageMountInfo(
                    Id: elem.TryGetProperty("id", out var id) ? id.GetInt32() : 0,
                    MountPath: OpenListPath.Normalize(elem.TryGetProperty("mount_path", out var mp) ? mp.GetString() : "/"),
                    Driver: elem.TryGetProperty("driver", out var dr) ? dr.GetString() ?? "" : "",
                    Status: elem.TryGetProperty("status", out var st) ? st.GetString() ?? "" : "",
                    Remark: elem.TryGetProperty("remark", out var rm) ? rm.GetString() ?? "" : "",
                    Disabled: elem.TryGetProperty("disabled", out var dis) && dis.ValueKind == JsonValueKind.True,
                    Order: elem.TryGetProperty("order", out var ord) ? ord.GetInt32() : 0,
                    CacheExpiration: elem.TryGetProperty("cache_expiration", out var ce) ? ce.GetInt32() : 30,
                    WebProxy: elem.TryGetProperty("web_proxy", out var wp) && wp.ValueKind == JsonValueKind.True,
                    EnableSign: elem.TryGetProperty("enable_sign", out var es) && es.ValueKind == JsonValueKind.True,
                    TotalSpaceBytes: totalSpace,
                    FreeSpaceBytes: freeSpace,
                    WebDavPolicy: elem.TryGetProperty("webdav_policy", out var wdp) ? wdp.GetString() ?? "" : ""));
            }
        }
        return list;
    }

    /// <summary>
    /// Updates an existing OpenList storage's `webdav_policy` (e.g. from `302_redirect` to `native_proxy`)
    /// without disturbing any other driver/addition fields.
    /// </summary>
    public async Task UpdateStorageWebDavPolicyAsync(
        int storageId,
        string webDavPolicy,
        bool? enableWebProxy = null,
        CancellationToken ct = default)
    {
        var raw = await RequestJsonAsync<JsonElement>(
            HttpMethod.Get,
            $"/api/admin/storage/get?id={storageId}",
            null,
            requiresAuth: true,
            ct: ct);

        var obj = JsonNode.Parse(raw.GetRawText()) as JsonObject
            ?? throw new OpenListException(OpenListErrorKind.DecodingError, $"无法解析存储 #{storageId} 的配置对象");

        obj["webdav_policy"] = webDavPolicy;
        if (enableWebProxy.HasValue)
            obj["web_proxy"] = enableWebProxy.Value;

        await RequestOptionalJsonAsync<JsonElement>(
            HttpMethod.Post,
            "/api/admin/storage/update",
            obj.ToJsonString(RelaxedJsonOpts),
            requiresAuth: true,
            ct: ct);

        DiagnosticLogger.Shared.Info("OpenListSDK",
            $"Updated storage #{storageId} webdav_policy -> '{webDavPolicy}' (web_proxy={enableWebProxy?.ToString() ?? "unchanged"})");
    }

    public async Task<int> CreateLocalStorageAsync(string mountPath, string rootFolderPath, CancellationToken ct = default)
    {
        var addition = JsonSerializer.Serialize(new Dictionary<string, object>
        {
            ["root_folder_path"] = rootFolderPath,
            ["thumbnail"] = false,
            ["thumb_cache_folder"] = "",
            ["show_hidden"] = true,
            ["mkdir_perm"] = "777"
        });
        var payload = new Dictionary<string, object>
        {
            ["mount_path"] = OpenListPath.Normalize(mountPath),
            ["order"] = 0,
            ["remark"] = "OpenList Drive Local",
            ["cache_expiration"] = 30,
            ["web_proxy"] = false,
            ["webdav_policy"] = "302_redirect",
            ["down_proxy_url"] = "",
            ["order_by"] = "",
            ["order_direction"] = "",
            ["extract_folder"] = "",
            ["enable_sign"] = false,
            ["driver"] = "Local",
            ["addition"] = addition
        };
        var data = await RequestJsonAsync<JsonElement>(HttpMethod.Post, "/api/admin/storage/create", payload, requiresAuth: true, ct: ct);
        return data.TryGetProperty("id", out var id) ? id.GetInt32() : 0;
    }

    // MARK: - Internal HTTP Envelope Helpers

    internal async Task<T> RequestJsonAsync<T>(
        HttpMethod method,
        string path,
        object? body,
        bool requiresAuth,
        bool useLongTimeout = false,
        CancellationToken ct = default)
    {
        var res = await RequestOptionalJsonAsync<T>(method, path, body, requiresAuth, useLongTimeout, ct);
        if (res is null)
            throw new OpenListException(OpenListErrorKind.DecodingError, $"接口 {path} 返回空 data");
        return res;
    }

    internal async Task<T?> RequestOptionalJsonAsync<T>(
        HttpMethod method,
        string path,
        object? body,
        bool requiresAuth,
        bool useLongTimeout = false,
        CancellationToken ct = default)
    {
        using var req = new HttpRequestMessage(method, path);
        req.Headers.Accept.Add(new MediaTypeWithQualityHeaderValue("application/json"));
        if (requiresAuth && !string.IsNullOrEmpty(_authToken))
            req.Headers.TryAddWithoutValidation("Authorization", _authToken);
        if (body is not null)
        {
            var json = body is string rawJson ? rawJson : JsonSerializer.Serialize(body, RelaxedJsonOpts);
            req.Content = new StringContent(json, Encoding.UTF8, "application/json");
        }

        HttpResponseMessage resp;
        try
        {
            var client = useLongTimeout ? _longListHttp : _http;
            resp = await client.SendAsync(req, ct);
        }
        catch (OperationCanceledException) when (ct.IsCancellationRequested)
        {
            throw new OpenListException(OpenListErrorKind.Cancelled, "请求已取消");
        }
        catch (Exception ex)
        {
            throw new OpenListException(OpenListErrorKind.NetworkError, $"网络请求失败: {ex.Message}", inner: ex);
        }

        using (resp)
        {
            var text = await resp.Content.ReadAsStringAsync(ct);
            var dataElem = ValidateEnvelope(resp.StatusCode, text);
            if (dataElem.ValueKind is JsonValueKind.Null or JsonValueKind.Undefined)
                return default;
            if (typeof(T) == typeof(JsonElement))
                return (T)(object)dataElem.Clone();
            return JsonSerializer.Deserialize<T>(dataElem.GetRawText(), JsonOpts);
        }
    }

    private static JsonElement ValidateEnvelope(HttpStatusCode statusCode, string bodyText)
    {
        if (statusCode == HttpStatusCode.Unauthorized)
            throw new OpenListException(OpenListErrorKind.AuthExpired, "HTTP 401 Unauthorized", 401);
        if ((int)statusCode >= 500)
            throw new OpenListException(OpenListErrorKind.ServerError, $"HTTP {(int)statusCode}", (int)statusCode);

        JsonDocument doc;
        try
        {
            doc = JsonDocument.Parse(bodyText);
        }
        catch (Exception ex)
        {
            throw new OpenListException(OpenListErrorKind.DecodingError, $"无法解析 JSON: {ex.Message}", inner: ex);
        }

        using (doc)
        {
            var root = doc.RootElement;
            var code = root.TryGetProperty("code", out var c) && c.ValueKind == JsonValueKind.Number ? c.GetInt32() : 500;
            var msg = root.TryGetProperty("message", out var m) ? m.GetString() : "error";
            if (code != 200)
                throw OpenListException.FromApiResponse(code, msg);

            return root.TryGetProperty("data", out var data) ? data.Clone() : default;
        }
    }

    private async Task<bool> SafeListRefreshAsync(string dirPath, CancellationToken ct)
    {
        try
        {
            _ = await ListDirectoryAsync(dirPath, page: 1, perPage: 1, refresh: true, ct: ct);
            return true;
        }
        catch { return false; }
    }

    private static RemoteFileItem ParseFileItem(
        JsonElement elem,
        string parentPath,
        string? defaultProvider,
        bool defaultCanWrite,
        string? explicitFullPath = null)
    {
        var name = elem.TryGetProperty("name", out var n) ? n.GetString() ?? "" : "";
        var fullPath = explicitFullPath ?? OpenListPath.Join(parentPath, name);
        var size = elem.TryGetProperty("size", out var s) && s.ValueKind == JsonValueKind.Number ? s.GetInt64() : 0;
        var isDir = elem.TryGetProperty("is_dir", out var d) && d.ValueKind == JsonValueKind.True;
        var mod = elem.TryGetProperty("modified", out var m) ? OpenListDateParser.Parse(m.GetString()) : null;
        var cre = elem.TryGetProperty("created", out var c) ? OpenListDateParser.Parse(c.GetString()) : null;
        var sign = elem.TryGetProperty("sign", out var sg) ? sg.GetString() ?? "" : "";
        var thumb = elem.TryGetProperty("thumb", out var th) ? th.GetString() ?? "" : "";
        var ft = elem.TryGetProperty("type", out var tp) && tp.ValueKind == JsonValueKind.Number ? tp.GetInt32() : 0;
        var prov = elem.TryGetProperty("provider", out var pr) ? pr.GetString() ?? defaultProvider : defaultProvider;
        var rawUrl = elem.TryGetProperty("raw_url", out var ru) ? ru.GetString() : null;

        var hashInfo = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
        if (elem.TryGetProperty("hash_info", out var hi) && hi.ValueKind == JsonValueKind.Object)
        {
            foreach (var prop in hi.EnumerateObject())
            {
                if (prop.Value.ValueKind == JsonValueKind.String && !string.IsNullOrEmpty(prop.Value.GetString()))
                    hashInfo[prop.Name] = prop.Value.GetString()!;
            }
        }

        return new RemoteFileItem(
            Name: name,
            Path: OpenListPath.Normalize(fullPath),
            ParentPath: OpenListPath.Normalize(parentPath),
            Size: size,
            IsDir: isDir,
            Modified: mod,
            Created: cre,
            Sign: sign,
            Thumb: thumb,
            FileType: ft,
            HashInfo: hashInfo.Count > 0 ? hashInfo : null,
            Provider: prov,
            RawUrl: rawUrl,
            CanWrite: defaultCanWrite);
    }

    private sealed class ThrottledStreamContent : HttpContent
    {
        private readonly Stream _source;
        private readonly long _totalBytes;
        private readonly BandwidthThrottle? _throttle;
        private readonly TransferProgressCallback? _progress;
        private readonly Action? _onStreamSent;

        public ThrottledStreamContent(Stream source, long totalBytes, BandwidthThrottle? throttle, TransferProgressCallback? progress, Action? onStreamSent = null)
        {
            _source = source;
            _totalBytes = totalBytes;
            _throttle = throttle;
            _progress = progress;
            _onStreamSent = onStreamSent;
        }

        protected override async Task SerializeToStreamAsync(Stream stream, TransportContext? context)
            => await SerializeToStreamAsync(stream, context, CancellationToken.None);

        protected override async Task SerializeToStreamAsync(Stream stream, TransportContext? context, CancellationToken ct)
        {
            var buffer = new byte[256 * 1024];
            long sent = 0;
            var start = DateTimeOffset.UtcNow;
            var lastEmit = start;
            int read;
            while ((read = await _source.ReadAsync(buffer, ct)) > 0)
            {
                if (_throttle is not null)
                    await _throttle.ConsumeAsync(read, ct);
                await stream.WriteAsync(buffer.AsMemory(0, read), ct);
                sent += read;
                var now = DateTimeOffset.UtcNow;
                if ((now - lastEmit).TotalMilliseconds >= 150)
                {
                    var elapsed = Math.Max(0.01, (now - start).TotalSeconds);
                    _progress?.Invoke(sent, _totalBytes, sent / elapsed);
                    lastEmit = now;
                }
            }
            _progress?.Invoke(sent, _totalBytes, 0);
            _onStreamSent?.Invoke();
        }

        protected override bool TryComputeLength(out long length)
        {
            length = _totalBytes;
            return true;
        }
    }
}
