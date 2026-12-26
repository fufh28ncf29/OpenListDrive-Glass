using System.Collections.Concurrent;
using System.Net;
using System.Net.Sockets;
using OpenListDrive.Core.Models;
using OpenListDrive.Core.Paths;
using OpenListDrive.SDK;

namespace OpenListDrive.Service;

/// <summary>
/// Loopback-only (`127.0.0.1`) authenticated HTTP Range streaming proxy for native video & audio preview.
/// Allows WinUI 3 MediaPlayerElement and external players (VLC/PotPlayer/Windows Media Player) to
/// stream private/authenticated OpenList videos with instant seek-bar scrubbing without downloading the file!
/// </summary>
public sealed class LocalMediaStreamProxy : IDisposable
{
    private sealed record ExternalStreamSpec(Uri UpstreamUri, IReadOnlyDictionary<string, string> Headers, string FileName, bool AllowInsecureTls);

    private readonly ConcurrentDictionary<string, (OpenListClient Client, RemoteFileItem Item)> _entries = new();
    private readonly ConcurrentDictionary<string, ExternalStreamSpec> _externalEntries = new();
    private HttpListener? _listener;
    private CancellationTokenSource? _cts;
    private int _port;

    public void EnsureStarted()
    {
        if (_listener?.IsListening == true) return;
        _port = FindFreePort();
        _cts = new CancellationTokenSource();
        var l = new HttpListener();
        l.Prefixes.Add($"http://127.0.0.1:{_port}/stream/");
        l.Start();
        _listener = l;
        _ = Task.Run(() => AcceptLoopAsync(l, _cts.Token));
    }

    public Uri RegisterPlaybackUri(OpenListClient client, RemoteFileItem item)
    {
        EnsureStarted();
        var id = Guid.NewGuid().ToString("N");
        _entries[id] = (client, item);
        // Keep dictionary bounded
        if (_entries.Count > 64)
        {
            foreach (var oldKey in _entries.Keys.Take(_entries.Count - 32))
                _entries.TryRemove(oldKey, out _);
        }
        var safeFileName = Uri.EscapeDataString(item.Name);
        return new Uri($"http://127.0.0.1:{_port}/stream/{id}/{safeFileName}");
    }

    /// <summary>
    /// Registers an authenticated external stream (e.g., Synology DSM File Station / Synology Photos video)
    /// behind the local loopback HTTP Range proxy so mpv / MediaPlayerElement receive proper Cookie/X-SYNO-TOKEN
    /// headers and self-signed LAN HTTPS works transparently without TLS/auth failures.
    /// </summary>
    public Uri RegisterExternalStreamUri(
        Uri upstreamUri,
        IReadOnlyDictionary<string, string>? headers,
        string fileName,
        bool allowInsecureTls = false)
    {
        EnsureStarted();
        var id = "ext-" + Guid.NewGuid().ToString("N");
        var copiedHeaders = headers is null
            ? new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase)
            : new Dictionary<string, string>(headers, StringComparer.OrdinalIgnoreCase);
        _externalEntries[id] = new ExternalStreamSpec(upstreamUri, copiedHeaders, string.IsNullOrWhiteSpace(fileName) ? "media.bin" : fileName, allowInsecureTls);
        if (_externalEntries.Count > 64)
        {
            foreach (var oldKey in _externalEntries.Keys.Take(_externalEntries.Count - 32))
                _externalEntries.TryRemove(oldKey, out _);
        }
        var safeFileName = Uri.EscapeDataString(string.IsNullOrWhiteSpace(fileName) ? "media.bin" : fileName);
        return new Uri($"http://127.0.0.1:{_port}/stream/{id}/{safeFileName}");
    }

    private async Task AcceptLoopAsync(HttpListener listener, CancellationToken ct)
    {
        while (!ct.IsCancellationRequested && listener.IsListening)
        {
            HttpListenerContext ctx;
            try { ctx = await listener.GetContextAsync(); }
            catch { break; }
            _ = Task.Run(() => HandleRequestAsync(ctx, ct), ct);
        }
    }

    private async Task HandleRequestAsync(HttpListenerContext ctx, CancellationToken ct)
    {
        try
        {
            var segs = ctx.Request.Url?.AbsolutePath.Trim('/').Split('/') ?? [];
            if (segs.Length < 2)
            {
                ctx.Response.StatusCode = 404;
                ctx.Response.Close();
                return;
            }

            if (_externalEntries.TryGetValue(segs[1], out var extSpec))
            {
                await HandleExternalStreamAsync(ctx, extSpec, ct);
                return;
            }

            if (!_entries.TryGetValue(segs[1], out var entry))
            {
                ctx.Response.StatusCode = 404;
                ctx.Response.Close();
                return;
            }

            var (client, item) = entry;
            var fullItem = string.IsNullOrWhiteSpace(item.RawUrl) ? await client.GetItemAsync(item.Path, ct: ct) : item;
            var targetUri = client.ResolveDownloadUri(fullItem);

            using var http = new HttpClient { Timeout = TimeSpan.FromSeconds(25) };
            var method = ctx.Request.HttpMethod.Equals("HEAD", StringComparison.OrdinalIgnoreCase)
                ? HttpMethod.Head : HttpMethod.Get;
            var rangeHeader = ctx.Request.Headers["Range"];

            async Task<HttpResponseMessage> SendUpstreamAsync(Uri uri)
            {
                using var req = new HttpRequestMessage(method, uri);
                if (uri.Host.Equals(client.BaseUri.Host, StringComparison.OrdinalIgnoreCase) && !string.IsNullOrEmpty(client.CurrentToken))
                    req.Headers.TryAddWithoutValidation("Authorization", client.CurrentToken);
                if (!string.IsNullOrWhiteSpace(rangeHeader))
                    req.Headers.TryAddWithoutValidation("Range", rangeHeader);
                return await http.SendAsync(req, HttpCompletionOption.ResponseHeadersRead, ct);
            }

            var upstream = await SendUpstreamAsync(targetUri);
            if (client.ShouldFallbackToProxy(targetUri, upstream.StatusCode))
            {
                upstream.Dispose();
                client.RememberMountRequiresProxy(fullItem.Path);
                var proxyUri = client.BuildProxyStreamUri(fullItem.Path, fullItem.Sign);
                upstream = await SendUpstreamAsync(proxyUri);
            }

            using (upstream)
            {
                ctx.Response.StatusCode = (int)upstream.StatusCode;
                ctx.Response.ContentType = GuessMimeType(fullItem.Name);
                if (ctx.Response.ContentType == "application/pdf")
                {
                    ctx.Response.AddHeader("Content-Disposition", "inline");
                    ctx.Response.AddHeader("X-Content-Type-Options", "nosniff");
                }
                ctx.Response.AddHeader("Accept-Ranges", "bytes");
                ctx.Response.AddHeader("Access-Control-Allow-Origin", "*");
                ctx.Response.AddHeader("Access-Control-Expose-Headers", "Content-Length, Content-Range, Accept-Ranges");

                if (upstream.Content.Headers.ContentRange is { } cr)
                    ctx.Response.AddHeader("Content-Range", cr.ToString());
                if (upstream.Content.Headers.ContentLength is long cl)
                    ctx.Response.ContentLength64 = cl;

                if (method == HttpMethod.Get)
                {
                    await using var stream = await upstream.Content.ReadAsStreamAsync(ct);
                    await RelayAsync(stream, ctx.Response.OutputStream, ct);
                }
                ctx.Response.OutputStream.Close();
            }
        }
        catch
        {
            try { ctx.Response.Abort(); } catch { }
        }
    }

    private async Task HandleExternalStreamAsync(HttpListenerContext ctx, ExternalStreamSpec spec, CancellationToken ct)
    {
        try
        {
            using var handler = new HttpClientHandler
            {
                // Never forward a DSM session cookie or token to a Location supplied by the upstream.
                AllowAutoRedirect = false,
                UseCookies = false,
                ServerCertificateCustomValidationCallback = spec.AllowInsecureTls
                    ? HttpClientHandler.DangerousAcceptAnyServerCertificateValidator
                    : null
            };
            using var http = new HttpClient(handler) { Timeout = TimeSpan.FromSeconds(25) };
            var method = ctx.Request.HttpMethod.Equals("HEAD", StringComparison.OrdinalIgnoreCase)
                ? HttpMethod.Head : HttpMethod.Get;
            using var req = new HttpRequestMessage(method, spec.UpstreamUri);
            foreach (var kv in spec.Headers)
                req.Headers.TryAddWithoutValidation(kv.Key, kv.Value);
            var rangeHeader = ctx.Request.Headers["Range"];
            if (!string.IsNullOrWhiteSpace(rangeHeader))
                req.Headers.TryAddWithoutValidation("Range", rangeHeader);

            using var upstream = await http.SendAsync(req, HttpCompletionOption.ResponseHeadersRead, ct);
            if ((int)upstream.StatusCode is >= 300 and < 400)
            {
                ctx.Response.StatusCode = 502;
                ctx.Response.Close();
                return;
            }
            ctx.Response.StatusCode = (int)upstream.StatusCode;
            var upstreamCt = upstream.Content.Headers.ContentType?.MediaType;
            ctx.Response.ContentType = !string.IsNullOrWhiteSpace(upstreamCt) &&
                !upstreamCt.Equals("application/octet-stream", StringComparison.OrdinalIgnoreCase)
                ? upstreamCt
                : GuessMimeType(spec.FileName);
            if (spec.FileName.EndsWith(".pdf", StringComparison.OrdinalIgnoreCase))
            {
                ctx.Response.ContentType = "application/pdf";
                ctx.Response.AddHeader("Content-Disposition", "inline");
                ctx.Response.AddHeader("X-Content-Type-Options", "nosniff");
            }
            ctx.Response.AddHeader("Accept-Ranges", "bytes");
            ctx.Response.AddHeader("Access-Control-Allow-Origin", "*");
            ctx.Response.AddHeader("Access-Control-Expose-Headers", "Content-Length, Content-Range, Accept-Ranges");

            if (upstream.Content.Headers.ContentRange is { } cr)
                ctx.Response.AddHeader("Content-Range", cr.ToString());
            if (upstream.Content.Headers.ContentLength is long cl)
                ctx.Response.ContentLength64 = cl;

            if (method == HttpMethod.Get)
            {
                await using var stream = await upstream.Content.ReadAsStreamAsync(ct);
                await RelayAsync(stream, ctx.Response.OutputStream, ct);
            }
            ctx.Response.OutputStream.Close();
        }
        catch
        {
            try { ctx.Response.Abort(); } catch { }
        }
    }

    // Bound idle upstream reads, never total play time. A paused player can legitimately
    // back-pressure writes for minutes, so suspend the read deadline during those writes.
    private static async Task RelayAsync(Stream source, Stream target, CancellationToken ct)
    {
        using var idle = CancellationTokenSource.CreateLinkedTokenSource(ct);
        var buffer = System.Buffers.ArrayPool<byte>.Shared.Rent(128 * 1024);
        try
        {
            while (true)
            {
                idle.CancelAfter(TimeSpan.FromSeconds(20));
                var n = await source.ReadAsync(buffer.AsMemory(), idle.Token);
                idle.CancelAfter(Timeout.InfiniteTimeSpan);
                if (n == 0) break;
                await target.WriteAsync(buffer.AsMemory(0, n), ct);
            }
        }
        finally
        {
            System.Buffers.ArrayPool<byte>.Shared.Return(buffer, clearArray: true);
        }
    }

    private static string GuessMimeType(string name) => OpenListPath.Extension(name) switch
    {
        "pdf" => "application/pdf",
        "epub" => "application/epub+zip",
        "txt" or "md" or "markdown" => "text/plain",
        "mp4" or "m4v" => "video/mp4",
        "mkv" => "video/x-matroska",
        "webm" => "video/webm",
        "mov" => "video/quicktime",
        "avi" => "video/x-msvideo",
        "ts" or "m2ts" or "mts" => "video/mp2t",
        "flv" => "video/x-flv",
        "wmv" => "video/x-ms-wmv",
        "mp3" => "audio/mpeg",
        "flac" => "audio/flac",
        "wav" => "audio/wav",
        "m4a" or "aac" => "audio/mp4",
        "ogg" => "audio/ogg",
        _ => "application/octet-stream"
    };

    private static int FindFreePort()
    {
        using var l = new TcpListener(IPAddress.Loopback, 0);
        l.Start();
        var port = ((IPEndPoint)l.LocalEndpoint).Port;
        l.Stop();
        return port;
    }

    public void Dispose()
    {
        _cts?.Cancel();
        try { _listener?.Stop(); _listener?.Close(); } catch { }
        _listener = null;
    }
}
