using System.Collections.Concurrent;
using System.Diagnostics;
using System.Globalization;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using OpenListDrive.Core.Models;
using OpenListDrive.SDK;

namespace OpenListDrive.App.Views;

internal sealed record VideoSnapshotResult(
    byte[] ImageBytes,
    string? DurationText,
    string? ResolutionText,
    double? DurationSeconds = null,
    int? Width = null,
    int? Height = null,
    string? VideoCodec = null,
    string? AudioCodec = null,
    int? AudioChannels = null);

internal sealed record VideoMetaSidecar(
    string? DurationText,
    string? ResolutionText,
    double? DurationSeconds = null,
    int? Width = null,
    int? Height = null,
    string? VideoCodec = null,
    string? AudioCodec = null,
    int? AudioChannels = null);

/// <summary>
/// Concurrency-limited, disk-cached async thumbnail, poster & FFmpeg video frame fetcher for Windows Grid/List/Photos views.
/// Supports:
/// 1. Matched video `.jpg` / `-poster` / `-cover` / `-thumb` high-res cover loading (zero video frame decode!)
/// 2. Image thumbnails via OpenList `thumb` URL or authenticated direct fallback
/// 3. Real 16:9 widescreen video frame + duration + resolution + codec extraction via bundled `Cinema\ffmpeg` (ffprobe + ffmpeg)
/// </summary>
internal sealed class ThumbnailLoaderService
{
    public static ThumbnailLoaderService Shared { get; } = new();

    private readonly SemaphoreSlim _concurrency = new(4, 4);
    private readonly SemaphoreSlim _detail = new(2, 2);
    private readonly SemaphoreSlim[] _keys = Enumerable.Range(0, 128).Select(_ => new SemaphoreSlim(1, 1)).ToArray();

    private sealed class Lease(SemaphoreSlim gate) : IDisposable
    {
        public void Dispose() => gate.Release();
    }

    private async Task<Lease> AcquireAsync(string key, CancellationToken ct)
    {
        var gate = _keys[key.GetHashCode(StringComparison.Ordinal) & 127];
        await gate.WaitAsync(ct);
        return new Lease(gate);
    }
    private readonly SemaphoreSlim _videoProbeConcurrency = new(2, 2);
    private readonly MemoryBudget<byte[]> _ramCache = new(96 * 1024 * 1024, 240);
    private readonly MemoryBudget<VideoSnapshotResult> _videoRamCache = new(32 * 1024 * 1024, 200);
    private readonly ConcurrentDictionary<string, DateTimeOffset> _videoFailCooldown = new(StringComparer.Ordinal);
    private readonly HttpClient _http = new(new SocketsHttpHandler
    {
        AutomaticDecompression = System.Net.DecompressionMethods.All,
        PooledConnectionLifetime = TimeSpan.FromMinutes(5),
        MaxConnectionsPerServer = 12
    }) { Timeout = TimeSpan.FromSeconds(20) };

    public void SeedVideoSnapshot(Guid siteId, RemoteFileItem item, VideoSnapshotResult snap)
    {
        var cacheKey = VideoCacheKey(siteId, item);
        PutVideoRamCache(cacheKey, snap);
        try
        {
            var jpgPath = GetDiskCachePath(siteId, cacheKey, ".jpg");
            var metaPath = GetDiskCachePath(siteId, cacheKey, ".meta.json");
            Directory.CreateDirectory(Path.GetDirectoryName(jpgPath)!);
            File.WriteAllBytes(jpgPath, snap.ImageBytes);
            var sidecar = new VideoMetaSidecar(
                snap.DurationText, snap.ResolutionText, snap.DurationSeconds,
                snap.Width, snap.Height, snap.VideoCodec, snap.AudioCodec, snap.AudioChannels);
            File.WriteAllText(metaPath, JsonSerializer.Serialize(sidecar));
        }
        catch { }
    }

    public async Task<byte[]?> LoadImageBytesAsync(
        Guid siteId,
        OpenListClient client,
        RemoteFileItem item,
        bool preferFullImageOverSmallThumb,
        CancellationToken ct)
    {
        var cacheKey = $"{siteId:N}|{item.Path}|{item.Size}|{item.Modified?.ToUnixTimeSeconds() ?? 0}|{(preferFullImageOverSmallThumb ? "full" : "thumb")}";
        if (_ramCache.TryGetValue(cacheKey, out var cachedRam))
            return cachedRam;

        using var lease = await AcquireAsync(cacheKey, ct);
        if (_ramCache.TryGetValue(cacheKey, out cachedRam)) return cachedRam;
        var diskPath = GetDiskCachePath(siteId, cacheKey, ".img");
        if (File.Exists(diskPath))
        {
            try
            {
                var diskBytes = await File.ReadAllBytesAsync(diskPath, ct);
                if (diskBytes.Length > 0)
                {
                    PutRamCache(cacheKey, diskBytes);
                    return diskBytes;
                }
            }
            catch { }
        }

        var lane = preferFullImageOverSmallThumb ? _detail : _concurrency;
        await lane.WaitAsync(ct);
        try
        {
            if (_ramCache.TryGetValue(cacheKey, out cachedRam))
                return cachedRam;

            byte[]? bytes = null;

            if (!preferFullImageOverSmallThumb && !string.IsNullOrWhiteSpace(item.Thumb) && Uri.TryCreate(item.Thumb, UriKind.Absolute, out var thumbUri))
            {
                bytes = await TryDownloadBytesAsync(client, thumbUri, maxBytes: 8 * 1024 * 1024, ct);
            }

            if (bytes is null || bytes.Length < 64)
            {
                var heif = Path.GetExtension(item.Name).ToLowerInvariant() is ".heic" or ".heif";
                var maxDirect = (preferFullImageOverSmallThumb ? 64 : heif ? 24 : 12) * 1024 * 1024;
                if (item.Size <= maxDirect)
                {
                    var full = string.IsNullOrWhiteSpace(item.RawUrl)
                        ? await client.GetItemAsync(item.Path, ct: ct)
                        : item;
                    var dlUri = client.ResolveDownloadUri(full);
                    bytes = await TryDownloadBytesAsync(client, dlUri, maxBytes: maxDirect, ct);
                    if (bytes is null || bytes.Length < 64)
                    {
                        var proxyUri = client.BuildProxyStreamUri(full.Path, full.Sign);
                        if (proxyUri != dlUri)
                            bytes = await TryDownloadBytesAsync(client, proxyUri, maxBytes: maxDirect, ct);
                    }
                }
                else if (!string.IsNullOrWhiteSpace(item.Thumb) && Uri.TryCreate(item.Thumb, UriKind.Absolute, out var fallbackThumb))
                {
                    bytes = await TryDownloadBytesAsync(client, fallbackThumb, maxBytes: 8 * 1024 * 1024, ct);
                }
            }

            if (bytes is { Length: > 32 })
            {
                PutRamCache(cacheKey, bytes);
                try
                {
                    Directory.CreateDirectory(Path.GetDirectoryName(diskPath)!);
                    // A recycled row can cancel a write mid-stream. Never publish that prefix.
                    var temp = diskPath + "." + Guid.NewGuid().ToString("N") + ".tmp";
                    try
                    {
                        await File.WriteAllBytesAsync(temp, bytes, ct);
                        File.Move(temp, diskPath, overwrite: true);
                    }
                    finally { File.Delete(temp); }
                }
                catch { }
            }
            return bytes;
        }
        catch
        {
            return null;
        }
        finally
        {
            lane.Release();
        }
    }

    /// <summary>
    /// Extracts a real 16:9 widescreen video frame + full technical metadata (duration, resolution, codecs)
    /// using bundled `Cinema\ffmpeg`, backed by RAM + persistent disk cache and 60-second failure cooldown.
    /// </summary>
    public async Task<VideoSnapshotResult?> LoadVideoSnapshotAsync(
        Guid siteId,
        OpenListClient client,
        RemoteFileItem item,
        CancellationToken ct)
    {
        var cacheKey = VideoCacheKey(siteId, item);
        if (_videoRamCache.TryGetValue(cacheKey, out var cached))
            return cached;

        using var lease = await AcquireAsync(cacheKey, ct);
        if (_videoRamCache.TryGetValue(cacheKey, out cached)) return cached;
        if (_videoFailCooldown.TryGetValue(cacheKey, out var failedAt) && (DateTimeOffset.UtcNow - failedAt).TotalSeconds < 60)
            return null;

        var jpgPath = GetDiskCachePath(siteId, cacheKey, ".jpg");
        var metaPath = GetDiskCachePath(siteId, cacheKey, ".meta.json");
        if (File.Exists(jpgPath))
        {
            try
            {
                var jpgBytes = await File.ReadAllBytesAsync(jpgPath, ct);
                if (jpgBytes.Length > 64)
                {
                    VideoMetaSidecar? meta = null;
                    if (File.Exists(metaPath))
                    {
                        try { meta = JsonSerializer.Deserialize<VideoMetaSidecar>(await File.ReadAllTextAsync(metaPath, ct)); }
                        catch { }
                    }
                    var hit = new VideoSnapshotResult(
                        jpgBytes, meta?.DurationText, meta?.ResolutionText,
                        meta?.DurationSeconds, meta?.Width, meta?.Height,
                        meta?.VideoCodec, meta?.AudioCodec, meta?.AudioChannels);
                    PutVideoRamCache(cacheKey, hit);
                    return hit;
                }
            }
            catch { }
        }

        await _videoProbeConcurrency.WaitAsync(ct);
        MediaSidecarGeneratorService.Shared.BeginFFmpegProbe(item.Name);
        try
        {
            if (_videoRamCache.TryGetValue(cacheKey, out cached))
                return cached;

            var ffmpegExe = ResolveBundledTool("ffmpeg.exe");
            var ffprobeExe = ResolveBundledTool("ffprobe.exe");

            byte[]? frameBytes = null;
            string? durationText = null;
            string? resolutionText = null;
            double? durationSec = null;
            int? width = null;
            int? height = null;
            string? videoCodec = null;
            string? audioCodec = null;
            int? audioChannels = null;

            if (ffmpegExe is not null || ffprobeExe is not null)
            {
                var streamUri = App.Coordinator.MediaStreamProxy.RegisterPlaybackUri(client, item);

                if (ffprobeExe is not null)
                {
                    var probe = await ProbeVideoMetaAsync(ffprobeExe, streamUri, ct);
                    durationSec = probe.DurationSeconds;
                    durationText = probe.DurationText;
                    resolutionText = probe.ResolutionText;
                    width = probe.Width;
                    height = probe.Height;
                    videoCodec = probe.VideoCodec;
                    audioCodec = probe.AudioCodec;
                    audioChannels = probe.AudioChannels;
                }

                if (ffmpegExe is not null)
                {
                    var seekSec = durationSec is > 10 ? Math.Min(Math.Max(durationSec.Value * 0.12, 3.0), 25.0) : 4.0;
                    frameBytes = await ExtractFrameWithFfmpegAsync(ffmpegExe, streamUri, seekSec, postSeek: false, ct);
                    if ((frameBytes is null || frameBytes.Length < 128) && seekSec > 1.2)
                        frameBytes = await ExtractFrameWithFfmpegAsync(ffmpegExe, streamUri, 1.0, postSeek: false, ct);
                    if (frameBytes is null || frameBytes.Length < 128)
                        frameBytes = await ExtractFrameWithFfmpegAsync(ffmpegExe, streamUri, 0.5, postSeek: true, ct);
                }
            }

            // Fallback to upstream server thumb if FFmpeg could not decode
            if ((frameBytes is null || frameBytes.Length < 128) && !string.IsNullOrWhiteSpace(item.Thumb) && Uri.TryCreate(item.Thumb, UriKind.Absolute, out var thumbUri))
            {
                frameBytes = await TryDownloadBytesAsync(client, thumbUri, maxBytes: 4 * 1024 * 1024, ct);
            }

            if (frameBytes is { Length: > 128 })
            {
                var res = new VideoSnapshotResult(
                    frameBytes, durationText, resolutionText,
                    durationSec, width, height, videoCodec, audioCodec, audioChannels);
                SeedVideoSnapshot(siteId, item, res);
                return res;
            }

            if (!ct.IsCancellationRequested) _videoFailCooldown[cacheKey] = DateTimeOffset.UtcNow;
            return null;
        }
        catch
        {
            if (!ct.IsCancellationRequested) _videoFailCooldown[cacheKey] = DateTimeOffset.UtcNow;
            return null;
        }
        finally
        {
            MediaSidecarGeneratorService.Shared.EndFFmpegProbe();
            _videoProbeConcurrency.Release();
        }
    }

    private static string VideoCacheKey(Guid siteId, RemoteFileItem item)
        => $"vid2|{siteId:N}|{item.Path}|{item.Size}|{item.Modified?.ToUnixTimeSeconds() ?? 0}";

    private static string? ResolveBundledTool(string exeName)
    {
        try
        {
            var candidate = Path.Combine(AppContext.BaseDirectory, "Cinema", "ffmpeg", exeName);
            return File.Exists(candidate) ? candidate : null;
        }
        catch
        {
            return null;
        }
    }

    private static async Task<(double? DurationSeconds, string? DurationText, string? ResolutionText, int? Width, int? Height, string? VideoCodec, string? AudioCodec, int? AudioChannels)> ProbeVideoMetaAsync(
        string ffprobeExe,
        Uri streamUri,
        CancellationToken ct)
    {
        try
        {
            var psi = new ProcessStartInfo(ffprobeExe)
            {
                UseShellExecute = false,
                RedirectStandardOutput = true,
                RedirectStandardError = true,
                CreateNoWindow = true
            };
            psi.ArgumentList.Add("-v");
            psi.ArgumentList.Add("error");
            psi.ArgumentList.Add("-user_agent");
            psi.ArgumentList.Add(CinemaPlayerLauncher.BrowserUserAgent);
            psi.ArgumentList.Add("-rw_timeout");
            psi.ArgumentList.Add("12000000");
            psi.ArgumentList.Add("-show_entries");
            psi.ArgumentList.Add("stream=codec_type,codec_name,width,height,channels:format=duration");
            psi.ArgumentList.Add("-of");
            psi.ArgumentList.Add("json");
            psi.ArgumentList.Add(streamUri.AbsoluteUri);

            using var proc = Process.Start(psi);
            if (proc is null) return (null, null, null, null, null, null, null, null);
            using var timeoutCts = CancellationTokenSource.CreateLinkedTokenSource(ct);
            timeoutCts.CancelAfter(TimeSpan.FromSeconds(14));

            var stdout = await proc.StandardOutput.ReadToEndAsync(timeoutCts.Token);
            await proc.WaitForExitAsync(timeoutCts.Token);
            if (proc.ExitCode != 0 || string.IsNullOrWhiteSpace(stdout))
                return (null, null, null, null, null, null, null, null);

            using var doc = JsonDocument.Parse(stdout);
            string? resText = null, vcodec = null, acodec = null;
            int? width = null, height = null, achannels = null;
            if (doc.RootElement.TryGetProperty("streams", out var streams) && streams.ValueKind == JsonValueKind.Array)
            {
                foreach (var st in streams.EnumerateArray())
                {
                    var stype = st.TryGetProperty("codec_type", out var tp) ? tp.GetString()?.ToLowerInvariant() : null;
                    if (stype == "video" && width is null)
                    {
                        if (st.TryGetProperty("width", out var w) && st.TryGetProperty("height", out var h)
                            && w.TryGetInt32(out int wi) && h.TryGetInt32(out int hi) && wi > 0 && hi > 0)
                        {
                            width = wi;
                            height = hi;
                            resText = $"{wi} × {hi}";
                        }
                        if (st.TryGetProperty("codec_name", out var cn)) vcodec = cn.GetString();
                    }
                    else if (stype == "audio" && acodec is null)
                    {
                        if (st.TryGetProperty("codec_name", out var cn)) acodec = cn.GetString();
                        if (st.TryGetProperty("channels", out var ch) && ch.TryGetInt32(out int chi) && chi > 0) achannels = chi;
                    }
                }
            }

            double? durSec = null;
            string? durText = null;
            if (doc.RootElement.TryGetProperty("format", out var fmt) && fmt.TryGetProperty("duration", out var dProp))
            {
                var raw = dProp.ValueKind == JsonValueKind.String ? dProp.GetString() : dProp.GetRawText();
                if (double.TryParse(raw, NumberStyles.Float, CultureInfo.InvariantCulture, out double d) && d > 0)
                {
                    durSec = d;
                    var ts = TimeSpan.FromSeconds(d);
                    durText = ts.TotalHours >= 1
                        ? $"{(int)ts.TotalHours}:{ts.Minutes:D2}:{ts.Seconds:D2}"
                        : $"{ts.Minutes:D2}:{ts.Seconds:D2}";
                }
            }
            return (durSec, durText, resText, width, height, vcodec, acodec, achannels);
        }
        catch
        {
            return (null, null, null, null, null, null, null, null);
        }
    }

    private static async Task<byte[]?> ExtractFrameWithFfmpegAsync(
        string ffmpegExe,
        Uri streamUri,
        double seekSeconds,
        bool postSeek,
        CancellationToken ct)
    {
        try
        {
            var psi = new ProcessStartInfo(ffmpegExe)
            {
                UseShellExecute = false,
                RedirectStandardOutput = true,
                RedirectStandardError = true,
                CreateNoWindow = true
            };
            psi.ArgumentList.Add("-hide_banner");
            psi.ArgumentList.Add("-loglevel");
            psi.ArgumentList.Add("error");
            psi.ArgumentList.Add("-user_agent");
            psi.ArgumentList.Add(CinemaPlayerLauncher.BrowserUserAgent);
            psi.ArgumentList.Add("-reconnect");
            psi.ArgumentList.Add("1");
            psi.ArgumentList.Add("-reconnect_streamed");
            psi.ArgumentList.Add("1");
            psi.ArgumentList.Add("-reconnect_delay_max");
            psi.ArgumentList.Add("2");
            psi.ArgumentList.Add("-rw_timeout");
            psi.ArgumentList.Add("18000000");
            if (!postSeek)
            {
                psi.ArgumentList.Add("-ss");
                psi.ArgumentList.Add(seekSeconds.ToString("0.0", CultureInfo.InvariantCulture));
            }
            psi.ArgumentList.Add("-i");
            psi.ArgumentList.Add(streamUri.AbsoluteUri);
            if (postSeek)
            {
                psi.ArgumentList.Add("-ss");
                psi.ArgumentList.Add(seekSeconds.ToString("0.0", CultureInfo.InvariantCulture));
            }
            psi.ArgumentList.Add("-frames:v");
            psi.ArgumentList.Add("1");
            psi.ArgumentList.Add("-vf");
            psi.ArgumentList.Add("scale=640:-2:force_original_aspect_ratio=decrease");
            psi.ArgumentList.Add("-q:v");
            psi.ArgumentList.Add("3");
            psi.ArgumentList.Add("-f");
            psi.ArgumentList.Add("image2pipe");
            psi.ArgumentList.Add("-vcodec");
            psi.ArgumentList.Add("mjpeg");
            psi.ArgumentList.Add("pipe:1");

            using var proc = Process.Start(psi);
            if (proc is null) return null;

            using var timeoutCts = CancellationTokenSource.CreateLinkedTokenSource(ct);
            timeoutCts.CancelAfter(TimeSpan.FromSeconds(18));

            using var ms = new MemoryStream();
            var stderrDrain = proc.StandardError.ReadToEndAsync(timeoutCts.Token);
            await proc.StandardOutput.BaseStream.CopyToAsync(ms, timeoutCts.Token);
            await proc.WaitForExitAsync(timeoutCts.Token);
            try { await stderrDrain; } catch { }

            if (proc.ExitCode == 0 && ms.Length > 128)
                return ms.ToArray();
            return null;
        }
        catch
        {
            return null;
        }
    }

    private async Task<byte[]?> TryDownloadBytesAsync(OpenListClient client, Uri uri, int maxBytes, CancellationToken ct)
    {
        try
        {
            using var req = new HttpRequestMessage(HttpMethod.Get, uri);
            req.Headers.TryAddWithoutValidation("User-Agent", CinemaPlayerLauncher.BrowserUserAgent);
            if (uri.Scheme == client.BaseUri.Scheme && uri.Port == client.BaseUri.Port &&
                uri.Host.Equals(client.BaseUri.Host, StringComparison.OrdinalIgnoreCase) && !string.IsNullOrEmpty(client.CurrentToken))
                req.Headers.TryAddWithoutValidation("Authorization", client.CurrentToken);
            using var resp = await _http.SendAsync(req, HttpCompletionOption.ResponseHeadersRead, ct).ConfigureAwait(false);
            if (!resp.IsSuccessStatusCode)
            {
                OpenListDrive.Core.Logging.DiagnosticLogger.Shared.Debug("Thumb", $"HTTP {(int)resp.StatusCode} for {uri.Host}{uri.AbsolutePath}");
                return null;
            }
            if (resp.Content.Headers.ContentLength is long cl && cl > maxBytes)
            {
                OpenListDrive.Core.Logging.DiagnosticLogger.Shared.Debug("Thumb", $"Skipped oversized image ({cl} > {maxBytes} bytes) for {uri.Host}{uri.AbsolutePath}");
                return null;
            }
            // A chunked response may omit Content-Length.
            await using var stream = await resp.Content.ReadAsStreamAsync(ct).ConfigureAwait(false);
            using var output = new MemoryStream();
            var buffer = new byte[64 * 1024];
            while (true)
            {
                int n = await stream.ReadAsync(buffer.AsMemory(), ct).ConfigureAwait(false);
                if (n == 0) return output.ToArray();
                if (output.Length + n > maxBytes) return null;
                output.Write(buffer, 0, n);
            }
        }
        catch (OperationCanceledException)
        {
            return null;
        }
        catch (Exception ex)
        {
            OpenListDrive.Core.Logging.DiagnosticLogger.Shared.Debug("Thumb", $"Download error for {uri.Host}: {ex.Message}");
            return null;
        }
    }

    private void PutRamCache(string key, byte[] bytes) => _ramCache.Put(key, bytes, bytes.Length);

    private void PutVideoRamCache(string key, VideoSnapshotResult result) =>
        _videoRamCache.Put(key, result, result.ImageBytes.Length);

    // Count encoded payloads by size as full previews can be many MB each.
    private sealed class MemoryBudget<T>(int byteLimit, int countLimit) where T : class
    {
        private readonly LinkedList<string> _lru = new();
        private readonly Dictionary<string, (T Value, int Cost, LinkedListNode<string> Node)> _items = new(StringComparer.Ordinal);
        private int _bytes;

        public bool TryGetValue(string key, out T? value)
        {
            lock (_items)
            {
                if (!_items.TryGetValue(key, out var hit)) { value = null; return false; }
                _lru.Remove(hit.Node);
                _lru.AddLast(hit.Node);
                value = hit.Value;
                return true;
            }
        }

        private void Remove(string key)
        {
            if (!_items.Remove(key, out var old)) return;
            _lru.Remove(old.Node);
            _bytes -= old.Cost;
        }

        public void Put(string key, T value, int cost)
        {
            lock (_items)
            {
                Remove(key);
                if (cost > byteLimit) return;
                while (_lru.First is { } first && (_bytes + cost > byteLimit || _items.Count >= countLimit))
                    Remove(first.Value);
                _items.Add(key, (value, cost, _lru.AddLast(key)));
                _bytes += cost;
            }
        }
    }

    private static string GetDiskCachePath(Guid siteId, string cacheKey, string ext)
    {
        var hash = Convert.ToHexString(SHA256.HashData(Encoding.UTF8.GetBytes(cacheKey))).ToLowerInvariant();
        var dir = Path.Combine(App.Coordinator.Container.SiteCacheDirectory(siteId), "ThumbCache");
        return Path.Combine(dir, $"{hash}{ext}");
    }
}
