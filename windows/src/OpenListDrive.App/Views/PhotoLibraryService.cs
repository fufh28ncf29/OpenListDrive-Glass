using OpenListDrive.Core.Storage;
using OpenListDrive.Core.Logging;
using System.Text.Json;
using System.Text.RegularExpressions;
using OpenListDrive.Core.Media;
using OpenListDrive.Core.Models;
using OpenListDrive.Core.Paths;
using OpenListDrive.SDK;

namespace OpenListDrive.App.Views;

public sealed class PhotoAlbumSource
{
    public string Id { get; set; } = Guid.NewGuid().ToString("N");
    public Guid SiteId { get; set; }
    public string RemotePath { get; set; } = "/";
    public string Title { get; set; } = "";
    public DateTimeOffset? LastScannedAt { get; set; }
}

public sealed class PhotoAssetItem
{
    public string Id { get; set; } = "";
    public Guid SiteId { get; set; }
    public string SourceId { get; set; } = "";
    public string RemotePath { get; set; } = "";
    public string ParentDir { get; set; } = "/";
    public string Name { get; set; } = "";
    public long Size { get; set; }
    public bool IsVideo { get; set; }
    public bool IsLivePhoto { get; set; }
    public string? PairedVideoPath { get; set; }
    public DateTimeOffset TakenAt { get; set; }
    public DateTimeOffset? Modified { get; set; }
    public string Sign { get; set; } = "";
    public string Thumb { get; set; } = "";
    public string? Provider { get; set; }
    public bool IsFavorite { get; set; }
    public int PixelWidth { get; set; }
    public int PixelHeight { get; set; }
    public string? CameraSummary { get; set; }
    public string? LensModel { get; set; }
    public string? ExposureSummary { get; set; }
    public double? GpsLatitude { get; set; }
    public double? GpsLongitude { get; set; }
    public bool ExifChecked { get; set; }

    public RemoteFileItem ToRemoteFileItem() => new(
        Name: Name,
        Path: RemotePath,
        ParentPath: ParentDir,
        Size: Size,
        IsDir: false,
        Modified: Modified,
        Created: Modified,
        Sign: Sign,
        Thumb: Thumb,
        Provider: Provider);
}

internal sealed class PhotoLibrarySnapshot
{
    public List<PhotoAlbumSource> Sources { get; set; } = [];
    public List<PhotoAssetItem> Assets { get; set; } = [];
}

/// <summary>
/// Native Windows Cloud Photos Library Engine (feature parity with macOS PhotoLibraryService):
/// manages multiple album roots, incremental scanning, Live Photo pairing, 64 KiB Range EXIF extraction, and the shared directory index.
/// </summary>
public sealed class PhotoLibraryService
{
    private static readonly Regex FilenameDateRegex = new(
        @"(?:^|[^0-9])((?:19|20)[0-9]{2})[-_.]?([01][0-9])[-_.]?([0-3][0-9])(?:[ T_.-]+([0-2][0-9])[-_.]?([0-5][0-9])[-_.]?([0-5][0-9]))?(?:[^0-9]|$)",
        RegexOptions.Compiled);

    private readonly MetadataDatabase _db;
    private readonly SemaphoreSlim _ioLock = new(1, 1);
    private CancellationTokenSource? _scanCts;

    public List<PhotoAlbumSource> Sources { get; private set; } = [];
    public List<PhotoAssetItem> Assets { get; private set; } = [];
    public bool IsScanning { get; private set; }
    public string ScanStatus { get; private set; } = "";

    public event Action? Changed;

    private static readonly JsonSerializerOptions Compact = new()
    {
        DefaultIgnoreCondition = System.Text.Json.Serialization.JsonIgnoreCondition.WhenWritingDefault
    };

    // Size and modification time identify the exact revision EXIF was extracted from.
    private static MetadataDatabase.GalleryRow ToRow(PhotoAssetItem a) => new(a.SiteId, a.RemotePath,
        JsonSerializer.Serialize(new {
            a.SourceId, a.Size, a.Modified, a.IsVideo, a.IsLivePhoto, a.PairedVideoPath, a.TakenAt,
            a.IsFavorite, a.PixelWidth, a.PixelHeight, a.CameraSummary, a.LensModel,
            a.ExposureSummary, a.GpsLatitude, a.GpsLongitude, a.ExifChecked
        }, Compact));

    public PhotoLibraryService(string rootDir, MetadataDatabase db)
    {
        _db = db;
        var legacy = Path.Combine(rootDir, "photos-library.json");
        try
        {
            var catalog = db.ReadGallery();
            if (catalog.Sources != null)
            {
                Sources = JsonSerializer.Deserialize<List<PhotoAlbumSource>>(catalog.Sources) ?? [];
                foreach (var row in catalog.Rows)
                {
                    var a = JsonSerializer.Deserialize<PhotoAssetItem>(row.Details)!;
                    a.SiteId = row.Site;
                    a.RemotePath = row.Path;
                    a.Name = OpenListPath.Basename(row.Path);
                    a.ParentDir = OpenListPath.Parent(row.Path);
                    a.Id = $"{row.Site:N}::{row.Path}";
                    a.Sign = row.Sign;
                    a.Thumb = row.Thumb;
                    a.Provider = row.Provider;
                    Assets.Add(a);
                }
            }
            else if (File.Exists(legacy))
            {
                var snapshot = JsonSerializer.Deserialize<PhotoLibrarySnapshot>(File.ReadAllText(legacy));
                if (snapshot == null) return;
                Sources = snapshot.Sources;
                Assets = snapshot.Assets;
                db.WriteGallery(JsonSerializer.Serialize(Sources), Assets.Select(ToRow));
                // Remove only after a successful commit and a complete round-trip.
                var check = db.ReadGallery();
                if (check.Sources == JsonSerializer.Serialize(Sources) && check.Rows.Count == Assets.Count &&
                    check.Rows.All(r => JsonSerializer.Deserialize<PhotoAssetItem>(r.Details) != null))
                    File.Delete(legacy);
            }
            Assets = Assets.OrderByDescending(a => a.TakenAt).ToList();
        }
        catch (Exception ex) { DiagnosticLogger.Shared.Error("Photos", $"加载相册索引失败：{ex.Message}"); }
    }

    private async Task SaveToDiskAsync(PhotoAssetItem? changed = null)
    {
        await _ioLock.WaitAsync();
        try
        {
            if (changed != null)
            {
                if (Assets.Contains(changed))
                    await Task.Run(() => _db.WriteGallery(null, new[] { ToRow(changed) }));
                return;
            }
            var sources = JsonSerializer.Serialize(Sources);
            var assets = Assets.ToArray();
            await Task.Run(() => _db.WriteGallery(sources, assets.Select(ToRow)));
        }
        finally { _ioLock.Release(); }
    }

    public async Task AddSourceAndScanAsync(Guid siteId, string remotePath, string title, OpenListClient client)
    {
        var norm = OpenListPath.Normalize(remotePath);
        var existing = Sources.FirstOrDefault(s => s.SiteId == siteId && s.RemotePath.Equals(norm, StringComparison.OrdinalIgnoreCase));
        if (existing is null)
        {
            existing = new PhotoAlbumSource
            {
                SiteId = siteId,
                RemotePath = norm,
                Title = string.IsNullOrWhiteSpace(title) ? OpenListPath.Basename(norm) : title
            };
            Sources.Add(existing);
            await SaveToDiskAsync();
            Changed?.Invoke();
        }
        await ScanSourceAsync(existing, client);
    }

    public async Task RemoveSourceAsync(string sourceId)
    {
        CancelScan();
        Sources.RemoveAll(s => s.Id == sourceId);
        Assets.RemoveAll(a => a.SourceId == sourceId);
        await SaveToDiskAsync();
        Changed?.Invoke();
    }

    public async Task ToggleFavoriteAsync(string assetId)
    {
        var item = Assets.FirstOrDefault(a => a.Id == assetId);
        if (item is null) return;
        item.IsFavorite = !item.IsFavorite;
        await SaveToDiskAsync(item);
        Changed?.Invoke();
    }

    public void CancelScan() => _scanCts?.Cancel();

    public async Task ScanSourceAsync(PhotoAlbumSource source, OpenListClient client)
    {
        _scanCts?.Cancel();
        _scanCts = new CancellationTokenSource();
        var ct = _scanCts.Token;

        IsScanning = true;
        ScanStatus = $"正在扫描 {source.Title}…";
        Changed?.Invoke();

        var existingById = Assets.DistinctBy(a => a.Id).ToDictionary(a => a.Id, StringComparer.Ordinal);
        var discovered = new Dictionary<string, PhotoAssetItem>(StringComparer.Ordinal);
        var movByStem = new Dictionary<string, RemoteFileItem>(StringComparer.OrdinalIgnoreCase);
        var queue = new Queue<string>();
        var visited = new HashSet<string>(StringComparer.OrdinalIgnoreCase) { source.RemotePath };
        queue.Enqueue(source.RemotePath);

        try
        {
            int scannedDirs = 0;
            while (queue.Count > 0 && !ct.IsCancellationRequested)
            {
                var dir = queue.Dequeue();
                scannedDirs++;
                var cached = await Task.Run(() => _db.FetchCachedDirectoryListingAsync(source.SiteId, dir, ct), ct);
                DirectoryListing listing;
                if (cached is { } hit && hit.Listing.Items.Count >= hit.Listing.Total &&
                    DateTimeOffset.UtcNow - hit.IndexedAt < TimeSpan.FromMinutes(5))
                    listing = hit.Listing;
                else
                {
                    listing = await client.ListAllEntriesAsync(dir, perPage: 250, ct: ct);
                    if (listing.Items.Count < listing.Total) throw new IOException("目录分页不完整，保留上次相册");
                    await Task.Run(() => _db.SaveDirectoryListingAsync(source.SiteId, dir, listing, ct), ct);
                }
                {
                    foreach (var item in listing.Items)
                    {
                        if (item.IsDir)
                        {
                            if (!item.Name.StartsWith('.') && !item.Name.StartsWith('@') && visited.Add(item.Path))
                                queue.Enqueue(item.Path);
                            continue;
                        }

                        var isPhoto = MediaSidecarMatcher.IsPosterImageFileName(item.Name);
                        var isVideo = MediaSidecarMatcher.IsVideoFileName(item.Name);
                        if (!isPhoto && !isVideo) continue;

                        if (MediaSidecarMatcher.IsLiveMotion(item))
                        {
                            var stemKey = $"{dir}|{Path.GetFileNameWithoutExtension(item.Name)}";
                            movByStem[stemKey] = item;
                        }

                        var id = $"{source.SiteId:N}::{item.Path}";
                        existingById.TryGetValue(id, out var prev);
                        var favorite = prev?.IsFavorite ?? false;
                        if (prev?.Modified != item.Modified || prev?.Size != item.Size) prev = null;
                        var taken = (prev?.ExifChecked == true ? prev.TakenAt : (DateTimeOffset?)null)
                            ?? ParseDateFromFilename(item.Name)
                            ?? item.Modified
                            ?? DateTimeOffset.UtcNow;

                        discovered[id] = new PhotoAssetItem
                        {
                            Id = id,
                            SiteId = source.SiteId,
                            SourceId = source.Id,
                            RemotePath = item.Path,
                            ParentDir = dir,
                            Name = item.Name,
                            Size = item.Size,
                            IsVideo = isVideo,
                            TakenAt = taken,
                            Modified = item.Modified,
                            Sign = item.Sign,
                            Thumb = item.Thumb,
                            Provider = item.Provider ?? listing.Provider,
                            IsFavorite = favorite,
                            PixelWidth = prev?.PixelWidth ?? 0,
                            PixelHeight = prev?.PixelHeight ?? 0,
                            CameraSummary = prev?.CameraSummary,
                            LensModel = prev?.LensModel,
                            ExposureSummary = prev?.ExposureSummary,
                            GpsLatitude = prev?.GpsLatitude,
                            GpsLongitude = prev?.GpsLongitude,
                            ExifChecked = prev?.ExifChecked ?? false
                        };
                    }

                }

                if (scannedDirs % 3 == 0 || queue.Count == 0)
                {
                    ScanStatus = $"已扫描 {scannedDirs} 个目录 · 发现 {discovered.Count} 项媒体…";
                    Changed?.Invoke();
                }
            }

            ct.ThrowIfCancellationRequested();
            // Pair Live Photos (same folder & stem .mov <= 64 MiB)
            var pairedMovIds = new HashSet<string>(StringComparer.Ordinal);
            foreach (var asset in discovered.Values.Where(a => !a.IsVideo))
            {
                var stemKey = $"{asset.ParentDir}|{Path.GetFileNameWithoutExtension(asset.Name)}";
                if (movByStem.TryGetValue(stemKey, out var mov) && MediaSidecarMatcher.IsLivePair(asset.ToRemoteFileItem(), mov))
                {
                    asset.IsLivePhoto = true;
                    asset.PairedVideoPath = mov.Path;
                    pairedMovIds.Add($"{source.SiteId:N}::{mov.Path}");
                }
            }

            var keepOthers = Assets.Where(a => a.SourceId != source.Id).ToList();
            var freshList = discovered.Values.Where(a => !pairedMovIds.Contains(a.Id)).ToList();
            Assets = freshList.Concat(keepOthers).DistinctBy(a => a.Id).OrderByDescending(a => a.TakenAt).ToList();
            source.LastScannedAt = DateTimeOffset.UtcNow;
            await SaveToDiskAsync();
            ScanStatus = $"扫描完成：共 {Assets.Count} 项";
        }
        catch (OperationCanceledException)
        {
            ScanStatus = "扫描已暂停";
        }
        catch (Exception ex)
        {
            ScanStatus = $"扫描中断：{ex.Message}";
        }
        finally
        {
            if (_scanCts?.Token == ct) { IsScanning = false; Changed?.Invoke(); }
        }
    }

    public async Task<PhotoAssetItem> EnsureExifLoadedAsync(PhotoAssetItem asset, OpenListClient client, CancellationToken ct)
    {
        if (asset.IsVideo || asset.ExifChecked) return asset;
        try
        {
            var full = string.IsNullOrEmpty(asset.Sign)
                ? await client.GetItemAsync(asset.RemotePath, ct: ct)
                : asset.ToRemoteFileItem();
            var uri = client.BuildProxyStreamUri(full.Path, full.Sign);
            using var http = new HttpClient { Timeout = TimeSpan.FromSeconds(15) };
            using var req = new HttpRequestMessage(HttpMethod.Get, uri);
            req.Headers.Range = new System.Net.Http.Headers.RangeHeaderValue(0, 65535);
            if (!string.IsNullOrEmpty(client.CurrentToken))
                req.Headers.TryAddWithoutValidation("Authorization", client.CurrentToken);

            using var resp = await http.SendAsync(req, HttpCompletionOption.ResponseHeadersRead, ct);
            if (resp.IsSuccessStatusCode)
            {
                var buf = new byte[65536];
                await using var stream = await resp.Content.ReadAsStreamAsync(ct);
                int totalRead = 0;
                while (totalRead < buf.Length)
                {
                    int n = await stream.ReadAsync(buf.AsMemory(totalRead, buf.Length - totalRead), ct);
                    if (n <= 0) break;
                    totalRead += n;
                }
                var exif = PhotoExifReader.ParseFromHeaderBytes(buf.AsSpan(0, totalRead));
                asset.ExifChecked = true;
                if (exif.TakenAt.HasValue) asset.TakenAt = exif.TakenAt.Value;
                if (exif.PixelWidth > 0) { asset.PixelWidth = exif.PixelWidth; asset.PixelHeight = exif.PixelHeight; }
                asset.CameraSummary = exif.CameraSummary;
                asset.LensModel = exif.LensModel;
                asset.ExposureSummary = exif.ExposureSummary;
                asset.GpsLatitude = exif.GpsLatitude;
                asset.GpsLongitude = exif.GpsLongitude;
                await SaveToDiskAsync(asset);
            }
        }
        catch { }
        return asset;
    }

    private static DateTimeOffset? ParseDateFromFilename(string name)
    {
        var m = FilenameDateRegex.Match(name);
        if (!m.Success) return null;
        if (!int.TryParse(m.Groups[1].Value, out int y) ||
            !int.TryParse(m.Groups[2].Value, out int mo) || mo is < 1 or > 12 ||
            !int.TryParse(m.Groups[3].Value, out int d) || d is < 1 or > 31)
            return null;
        int hh = m.Groups[4].Success && int.TryParse(m.Groups[4].Value, out var h) && h <= 23 ? h : 12;
        int mm = m.Groups[5].Success && int.TryParse(m.Groups[5].Value, out var mn) && mn <= 59 ? mn : 0;
        int ss = m.Groups[6].Success && int.TryParse(m.Groups[6].Value, out var sc) && sc <= 59 ? sc : 0;
        try { return new DateTimeOffset(y, mo, d, hh, mm, ss, TimeZoneInfo.Local.GetUtcOffset(DateTime.Now)); }
        catch { return null; }
    }
}
