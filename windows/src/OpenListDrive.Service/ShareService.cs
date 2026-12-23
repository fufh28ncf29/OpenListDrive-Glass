using System.Net;
using System.Net.NetworkInformation;
using System.Net.Sockets;
using System.Security.Cryptography;
using System.Text;
using OpenListDrive.Core.Models;
using OpenListDrive.Core.Paths;
using OpenListDrive.Core.Storage;
using OpenListDrive.SDK;
using QRCoder;

namespace OpenListDrive.Service;

public sealed record ShareCreationRequest(
    SiteProfile Site,
    RemoteFileItem Item,
    string? Password = null,
    TimeSpan? ExpiresIn = null,
    int MaxDownloads = 0,
    bool AllowDownload = true,
    bool PreferDirectDownloadLink = false);

public sealed record ShareCreationResult(
    ShareRecord Record,
    byte[] QrCodePngBytes,
    string? ReachabilityWarning);

/// <summary>
/// Real, security-hardened Windows Native File Sharing Engine:
/// - Strictly distinguishes LocalhostOnly / LanNetwork / PublicInternet / DirectTempDownload links
/// - Explicitly warns users when service runs on localhost only (NEVER pretends a localhost link is public!)
/// - Enforces real password, expiration, max-download count, and instant revocation via an embedded
///   token-isolated Share Gateway (or OpenList signed URLs) that NEVER exposes admin JWT or site credentials!
/// - Generates crisp PNG QR codes for instant mobile/LAN handoff.
/// </summary>
public sealed class ShareService : IDisposable
{
    private readonly MetadataDatabase _db;
    private HttpListener? _gatewayListener;
    private CancellationTokenSource? _gatewayCts;
    private readonly Func<Guid, OpenListClient?> _clientResolver;
    private int _gatewayPort = 15246;

    public ShareService(MetadataDatabase db, Func<Guid, OpenListClient?> clientResolver)
    {
        _db = db;
        _clientResolver = clientResolver;
    }

    public int GatewayPort => _gatewayPort;
    public bool IsGatewayRunning => _gatewayListener?.IsListening == true;

    /// <summary>
    /// Starts the local Share Gateway enforcing password, expiry, max-download, and instant revocation
    /// without exposing OpenList admin tokens. Binds localhost by default; binds LAN only if user opts in.
    /// </summary>
    public void StartGateway(int port = 15246, bool allowLan = false)
    {
        StopGateway();
        _gatewayPort = port;
        _gatewayCts = new CancellationTokenSource();
        var listener = new HttpListener();
        listener.Prefixes.Add($"http://127.0.0.1:{port}/s/");
        if (allowLan)
        {
            var lanIp = GetLocalLanIPv4();
            if (!string.IsNullOrEmpty(lanIp))
            {
                try { listener.Prefixes.Add($"http://{lanIp}:{port}/s/"); } catch { }
            }
        }
        try
        {
            listener.Start();
            _gatewayListener = listener;
            _ = Task.Run(() => GatewayLoopAsync(listener, _gatewayCts.Token));
        }
        catch
        {
            listener.Close();
        }
    }

    public void StopGateway()
    {
        _gatewayCts?.Cancel();
        try { _gatewayListener?.Stop(); _gatewayListener?.Close(); } catch { }
        _gatewayListener = null;
    }

    public void Dispose() => StopGateway();

    public async Task<ShareCreationResult> CreateShareAsync(
        ShareCreationRequest req,
        AppSettings settings,
        CancellationToken ct = default)
    {
        var shareId = Guid.NewGuid();
        var requiresGatewayEnforcement = !string.IsNullOrEmpty(req.Password) || req.ExpiresIn.HasValue || req.MaxDownloads > 0 || !req.AllowDownload;
        var lanIp = GetLocalLanIPv4();

        ShareLinkScope scope;
        string url;
        string? warning = null;

        if (req.PreferDirectDownloadLink && !req.Item.IsDir && !requiresGatewayEnforcement)
        {
            var client = _clientResolver(req.Site.Id);
            if (client is null) throw new InvalidOperationException("站点尚未连接");
            var full = await client.GetItemAsync(req.Item.Path, ct: ct);
            var resolved = client.ResolveDownloadUri(full);
            url = resolved.AbsoluteUri;
            scope = ClassifyUriScope(resolved, req.Site);
            if (scope == ShareLinkScope.LocalhostOnly)
                warning = "当前服务仅监听本机 (127.0.0.1)，此链接仅限本机访问，外部设备无法打开。";
        }
        else if (requiresGatewayEnforcement)
        {
            // Real backend-enforced share link (password + expiry + max downloads + instant revocation!)
            if (!IsGatewayRunning)
                StartGateway(_gatewayPort, settings.EnableLanSharing || settings.LocalOpenListAllowLan);

            if (!string.IsNullOrWhiteSpace(settings.PublicShareBaseUrl) && Uri.TryCreate(settings.PublicShareBaseUrl, UriKind.Absolute, out var pubBase))
            {
                url = new Uri(pubBase, $"/s/{shareId:N}").AbsoluteUri;
                scope = ShareLinkScope.PublicInternet;
            }
            else if ((settings.EnableLanSharing || settings.LocalOpenListAllowLan) && !string.IsNullOrEmpty(lanIp))
            {
                url = $"http://{lanIp}:{_gatewayPort}/s/{shareId:N}";
                scope = ShareLinkScope.LanNetwork;
            }
            else
            {
                url = $"http://127.0.0.1:{_gatewayPort}/s/{shareId:N}";
                scope = ShareLinkScope.LocalhostOnly;
                warning = "当前服务仅在本机 localhost 运行，外部设备无法访问此链接；如需局域网共享请在设置中开启局域网共享，或配置公网反向代理地址。";
            }
        }
        else
        {
            // Standard OpenList browse/file link (never includes admin Authorization JWT!)
            var baseUri = ResolveReachableSiteUri(req.Site, settings, lanIp, out scope, out warning);
            var norm = OpenListPath.Normalize(req.Item.Path);
            var ub = new UriBuilder(baseUri) { Path = norm };
            url = ub.Uri.AbsoluteUri;
        }

        var record = new ShareRecord
        {
            Id = shareId,
            SiteId = req.Site.Id,
            RemotePath = OpenListPath.Normalize(req.Item.Path),
            ItemName = req.Item.Name,
            IsDir = req.Item.IsDir,
            Scope = scope,
            ShareUrl = url,
            PasswordHash = string.IsNullOrEmpty(req.Password) ? null : HashPassword(req.Password),
            HasPassword = !string.IsNullOrEmpty(req.Password),
            ExpiresAt = req.ExpiresIn.HasValue ? DateTimeOffset.UtcNow + req.ExpiresIn.Value : null,
            MaxDownloads = Math.Max(0, req.MaxDownloads),
            AllowDownload = req.AllowDownload,
            Revoked = false,
            CreatedAt = DateTimeOffset.UtcNow
        };

        await _db.UpsertShareAsync(record, ct);
        await _db.AppendAuditLogAsync(req.Site.Id, "Share", "CreateShare", req.Item.Path, "success",
            $"创建分享 ({record.ScopeDisplayName}) 密码:{record.HasPassword} 限次:{record.MaxDownloads}", ct);

        var qr = GenerateQrCodePng(url);
        return new ShareCreationResult(record, qr, warning);
    }

    public async Task RevokeShareAsync(ShareRecord record, CancellationToken ct = default)
    {
        record.Revoked = true;
        await _db.UpsertShareAsync(record, ct);
        await _db.AppendAuditLogAsync(record.SiteId, "Share", "RevokeShare", record.RemotePath, "success", $"已取消分享 {record.Id:N}", ct);
    }

    public static byte[] GenerateQrCodePng(string text)
    {
        using var generator = new QRCodeGenerator();
        using var data = generator.CreateQrCode(text, QRCodeGenerator.ECCLevel.M);
        using var pngQr = new PngByteQRCode(data);
        return pngQr.GetGraphic(8);
    }

    public static ShareLinkScope ClassifyUriScope(Uri uri, SiteProfile site)
    {
        var host = uri.Host.ToLowerInvariant();
        if (host is "127.0.0.1" or "localhost" or "::1")
            return ShareLinkScope.LocalhostOnly;
        if (host.StartsWith("192.168.") || host.StartsWith("10.") || host.StartsWith("172.16.") || host.EndsWith(".local"))
            return ShareLinkScope.LanNetwork;
        if (!string.Equals(uri.Host, new Uri(site.BaseUrl).Host, StringComparison.OrdinalIgnoreCase))
            return ShareLinkScope.DirectTempDownload;
        return ShareLinkScope.PublicInternet;
    }

    private static Uri ResolveReachableSiteUri(SiteProfile site, AppSettings settings, string? lanIp, out ShareLinkScope scope, out string? warning)
    {
        warning = null;
        if (!string.IsNullOrWhiteSpace(settings.PublicShareBaseUrl) && Uri.TryCreate(settings.PublicShareBaseUrl, UriKind.Absolute, out var pub))
        {
            scope = ShareLinkScope.PublicInternet;
            return pub;
        }
        var raw = new Uri(site.BaseUrl);
        if (site.IsLocal)
        {
            if ((settings.EnableLanSharing || settings.LocalOpenListAllowLan) && !string.IsNullOrEmpty(lanIp))
            {
                scope = ShareLinkScope.LanNetwork;
                return new Uri($"http://{lanIp}:{site.LocalPort}");
            }
            scope = ShareLinkScope.LocalhostOnly;
            warning = "本地 OpenList 默认仅监听 127.0.0.1，该分享链接无法被外部设备访问。";
            return raw;
        }
        scope = ClassifyUriScope(raw, site);
        return raw;
    }

    private async Task GatewayLoopAsync(HttpListener listener, CancellationToken ct)
    {
        while (!ct.IsCancellationRequested && listener.IsListening)
        {
            HttpListenerContext ctx;
            try { ctx = await listener.GetContextAsync(); }
            catch { break; }
            _ = Task.Run(() => HandleGatewayRequestAsync(ctx, ct), ct);
        }
    }

    private async Task HandleGatewayRequestAsync(HttpListenerContext ctx, CancellationToken ct)
    {
        try
        {
            var segs = ctx.Request.Url?.AbsolutePath.Trim('/').Split('/') ?? [];
            if (segs.Length < 2 || !Guid.TryParse(segs[1], out var shareId))
            {
                await WriteTextAsync(ctx.Response, 404, "Share not found");
                return;
            }

            var shares = await _db.FetchSharesAsync(ct: ct);
            var share = shares.FirstOrDefault(s => s.Id == shareId);
            if (share is null || share.Revoked)
            {
                await WriteTextAsync(ctx.Response, 410, "该分享链接已被取消或不存在");
                return;
            }
            if (share.IsExpired)
            {
                await WriteTextAsync(ctx.Response, 410, "该分享链接已过期");
                return;
            }
            if (share.IsDownloadLimitReached)
            {
                await WriteTextAsync(ctx.Response, 403, "已达到该分享链接的最大下载次数限制");
                return;
            }
            if (!share.AllowDownload)
            {
                await WriteTextAsync(ctx.Response, 403, "该分享链接禁止下载");
                return;
            }
            if (share.HasPassword)
            {
                var supplied = ctx.Request.QueryString["pwd"] ?? ctx.Request.Headers["X-Share-Password"];
                if (string.IsNullOrEmpty(supplied) || !string.Equals(HashPassword(supplied), share.PasswordHash, StringComparison.Ordinal))
                {
                    await WriteTextAsync(ctx.Response, 401, "访问受密码保护，请提供正确的分享密码 (?pwd=...)");
                    return;
                }
            }

            var client = _clientResolver(share.SiteId);
            if (client is null)
            {
                await WriteTextAsync(ctx.Response, 503, "目标云盘站点当前离线");
                return;
            }

            var item = await client.GetItemAsync(share.RemotePath, ct: ct);
            share.DownloadCount++;
            await _db.UpsertShareAsync(share, ct);

            // Stream file directly through gateway so OpenList admin JWT is NEVER exposed to the recipient!
            var dlUri = client.ResolveDownloadUri(item);
            using var http = new HttpClient { Timeout = Timeout.InfiniteTimeSpan };
            using var req = new HttpRequestMessage(HttpMethod.Get, dlUri);
            if (dlUri.Host.Equals(client.BaseUri.Host, StringComparison.OrdinalIgnoreCase) && !string.IsNullOrEmpty(client.CurrentToken))
                req.Headers.TryAddWithoutValidation("Authorization", client.CurrentToken);

            using var upstream = await http.SendAsync(req, HttpCompletionOption.ResponseHeadersRead, ct);
            ctx.Response.StatusCode = (int)upstream.StatusCode;
            ctx.Response.ContentType = "application/octet-stream";
            ctx.Response.AddHeader("Content-Disposition", $"attachment; filename*=UTF-8''{Uri.EscapeDataString(item.Name)}");
            if (item.Size > 0) ctx.Response.ContentLength64 = item.Size;
            await using var s = await upstream.Content.ReadAsStreamAsync(ct);
            await s.CopyToAsync(ctx.Response.OutputStream, ct);
            ctx.Response.OutputStream.Close();
        }
        catch
        {
            try { ctx.Response.StatusCode = 500; ctx.Response.Close(); } catch { }
        }
    }

    private static async Task WriteTextAsync(HttpListenerResponse resp, int statusCode, string message)
    {
        resp.StatusCode = statusCode;
        resp.ContentType = "text/plain; charset=utf-8";
        var bytes = Encoding.UTF8.GetBytes(message);
        resp.ContentLength64 = bytes.Length;
        await resp.OutputStream.WriteAsync(bytes);
        resp.OutputStream.Close();
    }

    public static string HashPassword(string password)
        => Convert.ToHexString(SHA256.HashData(Encoding.UTF8.GetBytes("openlistdrive-share-v1:" + password))).ToLowerInvariant();

    public static string? GetLocalLanIPv4()
    {
        foreach (var ni in NetworkInterface.GetAllNetworkInterfaces())
        {
            if (ni.OperationalStatus != OperationalStatus.Up || ni.NetworkInterfaceType == NetworkInterfaceType.Loopback)
                continue;
            foreach (var addr in ni.GetIPProperties().UnicastAddresses)
            {
                if (addr.Address.AddressFamily == AddressFamily.InterNetwork)
                {
                    var s = addr.Address.ToString();
                    if (!s.StartsWith("127.") && !s.StartsWith("169.254."))
                        return s;
                }
            }
        }
        return null;
    }
}
