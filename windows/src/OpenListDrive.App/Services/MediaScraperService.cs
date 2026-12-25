using System.Globalization;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Text.RegularExpressions;
using OpenListDrive.Core.Logging;
using OpenListDrive.Core.Media;
using OpenListDrive.Core.Models;
using OpenListDrive.Core.Paths;
using OpenListDrive.Core.Storage;
using OpenListDrive.SDK;

namespace OpenListDrive.App.Services;

public sealed class MediaScraperSettings
{
    public string TmdbApiKey { get; set; } = "";
    public string TmdbApiBaseUrl { get; set; } = "https://api.themoviedb.org/3";
    public string TmdbImageBaseUrl { get; set; } = "https://image.tmdb.org/t/p/w500";
    public string BangumiApiBaseUrl { get; set; } = "https://api.bgm.tv";
    public bool DefaultWritebackToCloud { get; set; } = true;
}

/// <summary>
/// Dual-track Cinema enrichment engine:
/// 1. Non-movie/TV/self-shot folders: NEVER calls TMDB/Bangumi; reuses existing global index, sibling .nfo/poster, and FFmpeg metadata.
/// 2. User-selected Movie / TV / Anime scopes: parses existing .nfo first, else scrapes TMDB and/or Bangumi (no API key needed for Bangumi!),
///    stores results in unified SQLite `media_enrichment`, and writes standard Kodi/Emby `.nfo` + `poster.jpg` back to the OpenList folder by default!
/// </summary>
public sealed class MediaScraperService
{
    public static MediaScraperService Shared { get; } = new();

    private readonly HttpClient _http;
    private readonly string _settingsPath;

    public MediaScraperSettings Settings { get; private set; } = new();
    public string LastScrapeDiagnostic { get; private set; } = "";

    private MediaScraperService()
    {
        _http = new HttpClient { Timeout = TimeSpan.FromSeconds(18) };
        _http.DefaultRequestHeaders.TryAddWithoutValidation("User-Agent", "OpenListDrive-Glass/1.0 (personal-media-center)");
        var dir = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "OpenListDrive");
        Directory.CreateDirectory(dir);
        _settingsPath = Path.Combine(dir, "media-scraper-settings.json");
        LoadSettings();
    }

    private void LoadSettings()
    {
        try
        {
            if (File.Exists(_settingsPath))
                Settings = JsonSerializer.Deserialize<MediaScraperSettings>(File.ReadAllText(_settingsPath)) ?? new();
        }
        catch { Settings = new(); }
    }

    public void SaveSettings(MediaScraperSettings updated)
    {
        Settings = updated;
        try { File.WriteAllText(_settingsPath, JsonSerializer.Serialize(updated, new JsonSerializerOptions { WriteIndented = true })); }
        catch { }
    }

    public sealed record ParsedVideoTitle(string CleanTitle, int? Year, int? Season, int? Episode, bool IsEpisodic, string ResolutionTag, int? ExplicitTmdbId, int? ExplicitBangumiId);

    // Use ASCII-alphanumeric boundary instead of \b so CJK-glued titles like `好想做一次S01E02.mp4` match cleanly!
    private static readonly Regex SxeRx = new(@"(?<![A-Za-z0-9])S(\d{1,2})[\s._-]*E(\d{1,4})(?![A-Za-z0-9])", RegexOptions.IgnoreCase | RegexOptions.Compiled);
    private static readonly Regex CnEpRx = new(@"第\s*(\d{1,4})\s*[集话話]", RegexOptions.Compiled);
    private static readonly Regex CnSeasonRx = new(@"第\s*(\d{1,2})\s*季", RegexOptions.Compiled);
    private static readonly Regex BracketEpRx = new(@"[\[\(【]\s*(?:EP?|OVA|SP)?\s*(\d{2,3})(?:v\d)?\s*[\]\)】]", RegexOptions.IgnoreCase | RegexOptions.Compiled);
    private static readonly Regex YearRx = new(@"(?<!\d)(19\d{2}|20\d{2})(?!\d)", RegexOptions.Compiled);
    private static readonly Regex TmdbRx = new(@"(?:\{|\[|\()tmdbid[=:-](\d+)(?:\}|\]|\))", RegexOptions.IgnoreCase | RegexOptions.Compiled);
    private static readonly Regex BgmRx = new(@"(?:\{|\[|\()(?:bgmid|bangumi|bgm)[=:-](\d+)(?:\}|\]|\))", RegexOptions.IgnoreCase | RegexOptions.Compiled);
    private static readonly Regex ResRx = new(@"\b(2160p|4K|1080p|720p|UHD|Remux|BluRay|WEB-DL|HDR10\+?|DV|DoVi)\b", RegexOptions.IgnoreCase | RegexOptions.Compiled);
    private static readonly Regex NoiseRx = new(@"(\b(2160p|4k|1080p|720p|480p|uhd|remux|bluray|blu-ray|bdrip|web-dl|webrip|x264|x265|h264|h265|hevc|av1|10bit|hdr10\+?|hdr|dv|dovi|aac|ac3|eac3|dts|truehd|atmos|flac|chs|cht|gb|big5)\b|\[[^\]]*\]|【[^】]*】|\([^\)]*\))", RegexOptions.IgnoreCase | RegexOptions.Compiled);
    private static readonly Regex BracketGroupRx = new(@"(?:\[([^\]]+)\]|【([^】]+)】)", RegexOptions.Compiled);
    private static readonly Regex BracketTagNoiseRx = new(@"^(全\d|第?\d+[-~]\d+季|中字|中英|双语|国语|英语|日语|韩语|蓝光|高码|内封|特效|字幕|1080p|2160p|4k|720p|\d+(\.\d+)?[gm]b?$|hdr|sdr|dv|remux|web-dl|nf版)", RegexOptions.IgnoreCase | RegexOptions.Compiled);

    private static string ExtractBracketTitleFallback(string raw)
    {
        foreach (Match m in BracketGroupRx.Matches(raw))
        {
            var cand = (!string.IsNullOrWhiteSpace(m.Groups[1].Value) ? m.Groups[1].Value : m.Groups[2].Value).Trim();
            if (!string.IsNullOrWhiteSpace(cand) && !BracketTagNoiseRx.IsMatch(cand))
                return cand;
        }
        return "";
    }

    public static ParsedVideoTitle ParseFileName(string fileName, string parentFolder = "")
    {
        var stem = Path.GetFileNameWithoutExtension(fileName);
        var combined = string.IsNullOrWhiteSpace(parentFolder) ? stem : $"{parentFolder} {stem}";
        int? tmdb = TmdbRx.Match(combined) is { Success: true } tm && int.TryParse(tm.Groups[1].Value, out var tid) ? tid : null;
        int? bgm = BgmRx.Match(combined) is { Success: true } bm && int.TryParse(bm.Groups[1].Value, out var bid) ? bid : null;
        var res = string.Join(" · ", ResRx.Matches(stem).Select(m => m.Value.ToUpperInvariant()).Distinct().Take(2));

        int? season = null, ep = null;
        bool isEp = false;
        int cut = stem.Length;

        if (SxeRx.Match(stem) is { Success: true } sxe)
        {
            season = int.Parse(sxe.Groups[1].Value);
            ep = int.Parse(sxe.Groups[2].Value);
            isEp = true;
            cut = Math.Min(cut, sxe.Index);
        }
        else if (CnEpRx.Match(stem) is { Success: true } cep)
        {
            season = CnSeasonRx.Match(combined) is { Success: true } cs ? int.Parse(cs.Groups[1].Value) : 1;
            ep = int.Parse(cep.Groups[1].Value);
            isEp = true;
            cut = Math.Min(cut, cep.Index);
        }
        else if (BracketEpRx.Match(stem) is { Success: true } bep)
        {
            season = CnSeasonRx.Match(combined) is { Success: true } cs ? int.Parse(cs.Groups[1].Value) : 1;
            ep = int.Parse(bep.Groups[1].Value);
            isEp = true;
        }

        var ym = YearRx.Matches(stem).LastOrDefault();
        int? year = ym is { Success: true } ? int.Parse(ym.Groups[1].Value)
            : (YearRx.Matches(parentFolder).LastOrDefault() is { Success: true } py ? int.Parse(py.Groups[1].Value) : null);
        if (ym is { Success: true } && !isEp) cut = Math.Min(cut, ym.Index);

        var prefix = stem[..cut];
        var title = NoiseRx.Replace(prefix, " ").Replace('.', ' ').Replace('_', ' ');
        title = Regex.Replace(title, @"\s+", " ").Trim(' ', '-', '—', '·');
        if (string.IsNullOrWhiteSpace(title))
            title = ExtractBracketTitleFallback(prefix);
        if (string.IsNullOrWhiteSpace(title) && !string.IsNullOrWhiteSpace(parentFolder))
        {
            title = NoiseRx.Replace(parentFolder, " ");
            title = YearRx.Replace(title, " ").Replace('.', ' ').Replace('_', ' ');
            title = Regex.Replace(title, @"\s+", " ").Trim(' ', '-', '—', '·');
            if (string.IsNullOrWhiteSpace(title))
                title = ExtractBracketTitleFallback(parentFolder);
        }
        if (string.IsNullOrWhiteSpace(title)) title = stem;
        return new ParsedVideoTitle(title, year, season, ep, isEp, res, tmdb, bgm);
    }

    /// <summary>
    /// Automatically supports BOTH TMDB v3 API Key (?api_key=...) AND TMDB v4 Read Access Token (Authorization: Bearer ...).
    /// </summary>
    public static HttpRequestMessage BuildTmdbRequest(string rawUrl, string rawKey)
    {
        var key = (rawKey ?? "").Trim();
        if (key.StartsWith("Bearer ", StringComparison.OrdinalIgnoreCase))
            key = key[7..].Trim();
        bool isBearer = key.Length > 45 || key.Contains('.');
        var finalUrl = rawUrl;
        if (!isBearer && !string.IsNullOrEmpty(key))
        {
            var sep = finalUrl.Contains('?') ? "&" : "?";
            finalUrl += $"{sep}api_key={Uri.EscapeDataString(key)}";
        }
        var req = new HttpRequestMessage(HttpMethod.Get, finalUrl);
        req.Headers.TryAddWithoutValidation("Accept", "application/json");
        if (isBearer && !string.IsNullOrEmpty(key))
            req.Headers.TryAddWithoutValidation("Authorization", "Bearer " + key);
        return req;
    }

    public async Task<(bool Ok, string Message)> TestTmdbConnectionAsync(MediaScraperSettings? overrideCfg = null, CancellationToken ct = default)
    {
        var cfg = overrideCfg ?? Settings;
        if (string.IsNullOrWhiteSpace(cfg.TmdbApiKey))
            return (false, "未填写 TMDB API Key / Read Access Token（番剧 Bangumi 免 Key，电影/电视剧需填写 TMDB Key）");
        try
        {
            var apiBase = (string.IsNullOrWhiteSpace(cfg.TmdbApiBaseUrl) ? "https://api.themoviedb.org/3" : cfg.TmdbApiBaseUrl).TrimEnd('/');
            using var req = BuildTmdbRequest($"{apiBase}/configuration", cfg.TmdbApiKey);
            using var cts = CancellationTokenSource.CreateLinkedTokenSource(ct);
            cts.CancelAfter(TimeSpan.FromSeconds(12));
            using var resp = await _http.SendAsync(req, cts.Token);
            if (resp.IsSuccessStatusCode)
            {
                var mode = (cfg.TmdbApiKey.Trim().Length > 45 || cfg.TmdbApiKey.Contains('.')) ? "v4 Read Access Token" : "v3 API Key";
                DiagnosticLogger.Shared.Info("MediaScraper", $"TMDB connection OK ({mode}) -> {apiBase}");
                return (true, $"TMDB 连接测试成功（{mode} 有效）");
            }
            var body = await resp.Content.ReadAsStringAsync(cts.Token);
            var snippet = body.Length > 120 ? body[..120] : body;
            var msg = (int)resp.StatusCode == 401
                ? "TMDB 认证失败 (HTTP 401)：请核对 API Key (v3) 或 Read Access Token (v4) 是否完整无误"
                : $"TMDB 返回 HTTP {(int)resp.StatusCode}：{snippet}";
            DiagnosticLogger.Shared.Warn("MediaScraper", msg);
            return (false, msg);
        }
        catch (TaskCanceledException)
        {
            var msg = $"连接 TMDB 超时 ({cfg.TmdbApiBaseUrl})：国内网络通常需要开启系统代理或在下方填写 TMDB 反代地址";
            DiagnosticLogger.Shared.Warn("MediaScraper", msg);
            return (false, msg);
        }
        catch (Exception ex)
        {
            var msg = $"连接 TMDB 失败：{ex.Message}";
            DiagnosticLogger.Shared.Warn("MediaScraper", msg);
            return (false, msg);
        }
    }

    /// <summary>
    /// Recursively walks a newly added library scope (up to maxDirs subdirectories) and saves every listing directly
    /// into the existing shared `dir_index_entries` table — ZERO duplicate database, immediately populates all 3 centers & global search!
    /// </summary>
    public static async Task<int> EnsureScopeIndexedAsync(
        MetadataDatabase db,
        Guid siteId,
        OpenListClient client,
        string rootPath,
        IProgress<string>? progress = null,
        int maxDirs = 80,
        CancellationToken ct = default)
    {
        var normRoot = OpenListPath.Normalize(rootPath);
        var queue = new Queue<string>();
        var visited = new HashSet<string>(StringComparer.Ordinal);
        queue.Enqueue(normRoot);
        visited.Add(normRoot);

        int indexedFiles = 0;
        int dirsWalked = 0;
        while (queue.Count > 0 && dirsWalked < maxDirs)
        {
            ct.ThrowIfCancellationRequested();
            var dir = queue.Dequeue();
            dirsWalked++;
            progress?.Report($"索引目录 ({dirsWalked})：{dir}");
            try
            {
                var listing = await client.ListAllEntriesProgressiveAsync(dir, refresh: false, ct: ct);
                await db.SaveDirectoryListingAsync(siteId, dir, listing, ct);
                foreach (var item in listing.Items)
                {
                    if (item.IsDir)
                    {
                        var child = OpenListPath.Normalize(item.Path);
                        if (visited.Add(child) && visited.Count < maxDirs * 2)
                            queue.Enqueue(child);
                    }
                    else
                    {
                        indexedFiles++;
                    }
                }
            }
            catch { }
        }
        return indexedFiles;
    }

    public async Task<int> ScrapeScopeAsync(
        MetadataDatabase db,
        Guid siteId,
        OpenListClient client,
        MetadataDatabase.LibraryScopeRow scope,
        IProgress<string>? progress = null,
        CancellationToken ct = default)
    {
        var videoExts = new[] { "mp4", "mkv", "mov", "avi", "m4v", "webm", "ts", "m2ts", "flv", "wmv" };
        var files = db.QueryIndexedFilesByExtensions(siteId, scope.RootPath, videoExts, limit: 3000);
        if (files.Count == 0)
        {
            // Walk & save into the shared `dir_index_entries` table if user hasn't browsed this folder yet
            await EnsureScopeIndexedAsync(db, siteId, client, scope.RootPath, progress, maxDirs: 80, ct: ct);
            files = db.QueryIndexedFilesByExtensions(siteId, scope.RootPath, videoExts, limit: 3000);
        }

        var existing = db.ReadMediaEnrichments(siteId);
        int updated = 0;
        LastScrapeDiagnostic = "";

        // Non-movie/TV personal video scope: NEVER hit TMDB/Bangumi! Reuse sibling NFO & existing index only.
        bool allowOnline = scope.Kind is "movie" or "tv" or "anime";
        if (allowOnline && scope.Kind is "movie" or "tv" && string.IsNullOrWhiteSpace(Settings.TmdbApiKey))
            LastScrapeDiagnostic = "未配置 TMDB API Key（请点击「TMDB/刮削设置」填写 v3 Key 或 v4 Read Access Token）";

        // Series-level cache within this scrape run so a 40-episode TV show hits TMDB ONCE instead of 40 times!
        var seriesCache = new Dictionary<string, MetadataDatabase.MediaEnrichmentRow?>(StringComparer.OrdinalIgnoreCase);

        foreach (var file in files)
        {
            ct.ThrowIfCancellationRequested();
            // Only skip entries that are ALREADY genuinely matched (TMDB / Bangumi / Cloud NFO / Manual).
            // NEVER permanently skip previously unmatched "filename" / "local" rows after the user adds a TMDB key!
            if (existing.TryGetValue(file.Path, out var prev))
            {
                bool alreadyMatched = prev.Source is "manual" or "cloud_nfo"
                    || (prev.Source is "tmdb" or "bangumi" && (!string.IsNullOrWhiteSpace(prev.PosterUrl) || prev.TmdbId is > 0 || prev.BangumiId is > 0))
                    || (!allowOnline && prev.Source == "local_index");
                if (alreadyMatched) continue;
            }

            var parentDir = OpenListPath.Parent(file.Path);
            var parentName = parentDir.TrimEnd('/').Split('/').LastOrDefault() ?? "";
            var parsed = ParseFileName(file.Name, parentName);
            progress?.Report($"处理 ({updated + 1}/{files.Count})：{parsed.CleanTitle}");

            // 1. ALWAYS check sibling `.nfo` first (including for self-shot / personal videos!)
            var nfoPath = OpenListPath.Join(parentDir, Path.GetFileNameWithoutExtension(file.Name) + ".nfo");
            var parsedNfo = await TryReadCloudNfoAsync(client, nfoPath, ct);
            if (parsedNfo is not null && !string.IsNullOrWhiteSpace(parsedNfo.Title))
            {
                db.UpsertMediaEnrichment(parsedNfo with
                {
                    SiteId = siteId,
                    RemotePath = file.Path,
                    Kind = allowOnline ? scope.Kind : "video_personal",
                    SeasonNum = parsed.Season ?? parsedNfo.SeasonNum,
                    EpisodeNum = parsed.Episode ?? parsedNfo.EpisodeNum
                });
                updated++;
                continue;
            }

            // 2. Strict Rule: Personal/self-shot videos NEVER call external TMDB/Bangumi APIs!
            if (!allowOnline)
            {
                db.UpsertMediaEnrichment(new MetadataDatabase.MediaEnrichmentRow(
                    siteId, file.Path, "video_personal", parsed.CleanTitle, "", parsed.Year, "", null, null, null,
                    parsed.Season, parsed.Episode, "", "", "", "[]", "local_index", DateTimeOffset.UtcNow.ToUnixTimeSeconds()));
                updated++;
                continue;
            }

            // 3. Scrape online with per-series cache: Anime -> Bangumi first, then TMDB; Movie/TV -> TMDB then Bangumi fallback
            var cacheKey = $"{scope.Kind}|{parsed.CleanTitle}|{parsed.Year?.ToString() ?? ""}|{parsed.ExplicitTmdbId?.ToString() ?? ""}|{parsed.ExplicitBangumiId?.ToString() ?? ""}";
            MetadataDatabase.MediaEnrichmentRow? enriched = null;
            if (seriesCache.TryGetValue(cacheKey, out var cachedRow))
            {
                if (cachedRow is not null)
                {
                    enriched = cachedRow with
                    {
                        SiteId = siteId,
                        RemotePath = file.Path,
                        SeasonNum = parsed.Season,
                        EpisodeNum = parsed.Episode,
                        UpdatedAt = DateTimeOffset.UtcNow.ToUnixTimeSeconds()
                    };
                }
            }
            else
            {
                if (scope.Kind == "anime" || scope.ScrapeProvider == "bangumi")
                {
                    enriched = await QueryBangumiAsync(siteId, file.Path, parsed, ct);
                    enriched ??= await QueryTmdbAsync(siteId, file.Path, scope.Kind, parsed, ct);
                }
                else
                {
                    enriched = await QueryTmdbAsync(siteId, file.Path, scope.Kind, parsed, ct);
                    if (enriched is null && scope.Kind == "tv")
                        enriched = await QueryBangumiAsync(siteId, file.Path, parsed, ct);
                }
                seriesCache[cacheKey] = enriched;
            }

            if (enriched is null)
            {
                db.UpsertMediaEnrichment(new MetadataDatabase.MediaEnrichmentRow(
                    siteId, file.Path, scope.Kind, parsed.CleanTitle, "", parsed.Year, "", null, parsed.ExplicitTmdbId, parsed.ExplicitBangumiId,
                    parsed.Season, parsed.Episode, "", "", "", "[]", "filename", DateTimeOffset.UtcNow.ToUnixTimeSeconds()));
                continue;
            }

            db.UpsertMediaEnrichment(enriched);
            updated++;

            // 4. Default write-back: write Kodi/Emby standard `.nfo` + `-poster.jpg` directly back to same OpenList folder!
            if (scope.WritebackNfo)
            {
                await TryWriteBackNfoAndPosterAsync(client, file, enriched, ct);
            }
        }

        return updated;
    }

    private async Task<MetadataDatabase.MediaEnrichmentRow?> TryReadCloudNfoAsync(OpenListClient client, string nfoPath, CancellationToken ct)
    {
        try
        {
            var item = await client.GetItemAsync(nfoPath, ct: ct);
            var proxyUri = App.Coordinator.MediaStreamProxy.RegisterPlaybackUri(client, item);
            var xml = await _http.GetStringAsync(proxyUri, ct);
            if (string.IsNullOrWhiteSpace(xml) || !xml.Contains('<')) return null;
            string Tag(string name)
            {
                var m = Regex.Match(xml, $"<{name}[^>]*>(.*?)</{name}>", RegexOptions.IgnoreCase | RegexOptions.Singleline);
                return m.Success ? System.Net.WebUtility.HtmlDecode(m.Groups[1].Value).Trim() : "";
            }
            var title = Tag("title");
            if (string.IsNullOrWhiteSpace(title)) return null;
            int? yr = int.TryParse(Tag("year"), out var y) ? y : null;
            double? rat = double.TryParse(Tag("rating"), CultureInfo.InvariantCulture, out var rt) ? rt : null;
            int? tmdb = int.TryParse(Tag("tmdbid"), out var t) ? t : null;
            int? bgm = int.TryParse(Tag("bangumiid"), out var b) ? b : null;
            var genres = string.Join(" · ", Regex.Matches(xml, @"<genre[^>]*>(.*?)</genre>", RegexOptions.IgnoreCase).Select(m => System.Net.WebUtility.HtmlDecode(m.Groups[1].Value).Trim()).Distinct());
            return new MetadataDatabase.MediaEnrichmentRow(
                Guid.Empty, "", "movie", title, Tag("originaltitle"), yr, Tag("plot"), rat, tmdb, bgm, null, null, "", "", genres, "[]", "cloud_nfo", DateTimeOffset.UtcNow.ToUnixTimeSeconds());
        }
        catch { return null; }
    }

    private async Task<MetadataDatabase.MediaEnrichmentRow?> QueryBangumiAsync(Guid siteId, string remotePath, ParsedVideoTitle parsed, CancellationToken ct)
    {
        try
        {
            var baseUrl = Settings.BangumiApiBaseUrl.TrimEnd('/');
            JsonObject? subject = null;
            if (parsed.ExplicitBangumiId is > 0)
            {
                var raw = await _http.GetStringAsync($"{baseUrl}/v0/subjects/{parsed.ExplicitBangumiId.Value}", ct);
                subject = JsonNode.Parse(raw) as JsonObject;
            }
            else
            {
                var payload = JsonSerializer.Serialize(new { keyword = parsed.CleanTitle, filter = new { type = new[] { 2 } } });
                using var req = new HttpRequestMessage(HttpMethod.Post, $"{baseUrl}/v0/search/subjects?limit=3")
                {
                    Content = new StringContent(payload, Encoding.UTF8, "application/json")
                };
                using var resp = await _http.SendAsync(req, ct);
                if (!resp.IsSuccessStatusCode) return null;
                var root = JsonNode.Parse(await resp.Content.ReadAsStringAsync(ct)) as JsonObject;
                subject = OpenListDrive.Core.Media.MediaCandidateSelector.Best(root?["data"] as JsonArray, parsed.CleanTitle, parsed.Year);
            }
            if (subject is null) return null;

            var id = subject["id"]?.GetValue<int>() ?? 0;
            var cnName = subject["name_cn"]?.GetValue<string>() ?? "";
            var origName = subject["name"]?.GetValue<string>() ?? "";
            var title = string.IsNullOrWhiteSpace(cnName) ? origName : cnName;
            var summary = subject["summary"]?.GetValue<string>() ?? "";
            var date = subject["date"]?.GetValue<string>() ?? "";
            int? year = date.Length >= 4 && int.TryParse(date[..4], out var dy) ? dy : parsed.Year;
            double? score = subject["rating"]?["score"]?.GetValue<double>();
            var poster = subject["images"]?["large"]?.GetValue<string>() ?? subject["images"]?["common"]?.GetValue<string>() ?? "";
            var tags = (subject["tags"] as JsonArray)?.OfType<JsonObject>().Select(t => t["name"]?.GetValue<string>()).Where(s => !string.IsNullOrWhiteSpace(s)).Take(4) ?? Enumerable.Empty<string?>();

            return new MetadataDatabase.MediaEnrichmentRow(
                siteId, remotePath, "anime", title, origName, year, summary, score, null, id > 0 ? id : null,
                parsed.Season, parsed.Episode, poster, poster, string.Join(" · ", tags), "[]", "bangumi", DateTimeOffset.UtcNow.ToUnixTimeSeconds());
        }
        catch { return null; }
    }

    private async Task<MetadataDatabase.MediaEnrichmentRow?> QueryTmdbAsync(Guid siteId, string remotePath, string kind, ParsedVideoTitle parsed, CancellationToken ct)
    {
        if (string.IsNullOrWhiteSpace(Settings.TmdbApiKey)) return null;
        try
        {
            var apiBase = Settings.TmdbApiBaseUrl.TrimEnd('/');
            var imgBase = Settings.TmdbImageBaseUrl.TrimEnd('/');
            var mediaType = (kind == "tv" || kind == "anime" || parsed.IsEpisodic) ? "tv" : "movie";

            JsonObject? item = null;
            if (parsed.ExplicitTmdbId is > 0)
            {
                using var req = BuildTmdbRequest($"{apiBase}/{mediaType}/{parsed.ExplicitTmdbId.Value}?language=zh-CN", Settings.TmdbApiKey);
                using var resp = await _http.SendAsync(req, ct);
                if (!resp.IsSuccessStatusCode)
                {
                    LastScrapeDiagnostic = (int)resp.StatusCode == 401
                        ? "TMDB 认证失败 (HTTP 401)，请检查 v3 API Key 或 v4 Read Access Token"
                        : $"TMDB 请求失败 (HTTP {(int)resp.StatusCode})";
                    DiagnosticLogger.Shared.Warn("MediaScraper", $"{LastScrapeDiagnostic} for id={parsed.ExplicitTmdbId}");
                    return null;
                }
                item = JsonNode.Parse(await resp.Content.ReadAsStringAsync(ct)) as JsonObject;
            }
            else
            {
                var q = Uri.EscapeDataString(parsed.CleanTitle);
                var yrParam = parsed.Year.HasValue ? (mediaType == "tv" ? $"&first_air_date_year={parsed.Year}" : $"&year={parsed.Year}") : "";
                using var req = BuildTmdbRequest($"{apiBase}/search/{mediaType}?language=zh-CN&query={q}{yrParam}", Settings.TmdbApiKey);
                using var resp = await _http.SendAsync(req, ct);
                if (!resp.IsSuccessStatusCode)
                {
                    LastScrapeDiagnostic = (int)resp.StatusCode == 401
                        ? "TMDB 认证失败 (HTTP 401)，请检查 v3 API Key 或 v4 Read Access Token"
                        : $"TMDB 搜索失败 (HTTP {(int)resp.StatusCode})";
                    DiagnosticLogger.Shared.Warn("MediaScraper", $"{LastScrapeDiagnostic} query='{parsed.CleanTitle}'");
                    return null;
                }
                var root = JsonNode.Parse(await resp.Content.ReadAsStringAsync(ct)) as JsonObject;
                var resultsArr = root?["results"] as JsonArray;
                item = OpenListDrive.Core.Media.MediaCandidateSelector.Best(resultsArr, parsed.CleanTitle, parsed.Year);
                if (item is null)
                    DiagnosticLogger.Shared.Info("MediaScraper", $"TMDB returned {resultsArr?.Count ?? 0} hit(s) for '{parsed.CleanTitle}' (type={mediaType}), no high-confidence match");
            }
            if (item is null) return null;

            var id = item["id"]?.GetValue<int>() ?? 0;
            var title = (mediaType == "tv" ? item["name"]?.GetValue<string>() : item["title"]?.GetValue<string>()) ?? parsed.CleanTitle;
            var orig = (mediaType == "tv" ? item["original_name"]?.GetValue<string>() : item["original_title"]?.GetValue<string>()) ?? "";
            var overview = item["overview"]?.GetValue<string>() ?? "";
            var dateStr = (mediaType == "tv" ? item["first_air_date"]?.GetValue<string>() : item["release_date"]?.GetValue<string>()) ?? "";
            int? year = dateStr.Length >= 4 && int.TryParse(dateStr[..4], out var dy) ? dy : parsed.Year;
            double? rating = item["vote_average"]?.GetValue<double>();
            var posterPath = item["poster_path"]?.GetValue<string>() ?? "";
            var backdropPath = item["backdrop_path"]?.GetValue<string>() ?? "";
            var posterUrl = string.IsNullOrWhiteSpace(posterPath) ? "" : imgBase + posterPath;
            var backdropUrl = string.IsNullOrWhiteSpace(backdropPath) ? posterUrl : imgBase.Replace("/w500", "/w1280") + backdropPath;

            DiagnosticLogger.Shared.Info("MediaScraper", $"TMDB matched '{parsed.CleanTitle}' -> '{title}' (id={id}, poster={!string.IsNullOrEmpty(posterUrl)})");
            return new MetadataDatabase.MediaEnrichmentRow(
                siteId, remotePath, kind, title, orig, year, overview, rating, id > 0 ? id : null, null,
                parsed.Season, parsed.Episode, posterUrl, backdropUrl, "", "[]", "tmdb", DateTimeOffset.UtcNow.ToUnixTimeSeconds());
        }
        catch (TaskCanceledException)
        {
            LastScrapeDiagnostic = $"连接 TMDB 超时 ({Settings.TmdbApiBaseUrl})，国内网络请在刮削设置中填写 TMDB 反代地址或开启系统代理";
            DiagnosticLogger.Shared.Warn("MediaScraper", LastScrapeDiagnostic);
            return null;
        }
        catch (Exception ex)
        {
            LastScrapeDiagnostic = $"TMDB 请求异常：{ex.Message}";
            DiagnosticLogger.Shared.Warn("MediaScraper", $"{LastScrapeDiagnostic} query='{parsed.CleanTitle}'");
            return null;
        }
    }

    public sealed record MediaMatchCandidate(
        string Source,
        int ExternalId,
        string Kind,
        string Title,
        string OriginalTitle,
        int? Year,
        double? Rating,
        string Overview,
        string PosterUrl,
        string BackdropUrl)
    {
        public string DisplayLabel => $"[{(Source == "bangumi" ? "Bangumi" : "TMDB")} #{ExternalId}] {Title}{(Year.HasValue ? $" ({Year})" : "")}{(Rating is > 0 ? $" ★{Rating:0.0}" : "")}";
    }

    public async Task<List<MediaMatchCandidate>> SearchCandidatesAsync(string kind, string query, int? year = null, CancellationToken ct = default)
    {
        var results = new List<MediaMatchCandidate>();
        if (string.IsNullOrWhiteSpace(query)) return results;

        // 1. TMDB candidates (when API key is configured)
        if (!string.IsNullOrWhiteSpace(Settings.TmdbApiKey))
        {
            try
            {
                var apiBase = Settings.TmdbApiBaseUrl.TrimEnd('/');
                var imgBase = Settings.TmdbImageBaseUrl.TrimEnd('/');
                var mediaType = kind == "movie" ? "movie" : "tv";
                var yrParam = year.HasValue ? (mediaType == "tv" ? $"&first_air_date_year={year}" : $"&year={year}") : "";
                using var req = BuildTmdbRequest($"{apiBase}/search/{mediaType}?language=zh-CN&query={Uri.EscapeDataString(query.Trim())}{yrParam}", Settings.TmdbApiKey);
                using var resp = await _http.SendAsync(req, ct);
                var raw = resp.IsSuccessStatusCode ? await resp.Content.ReadAsStringAsync(ct) : "{}";
                if (JsonNode.Parse(raw) is JsonObject root && root["results"] is JsonArray arr)
                {
                    foreach (var item in arr.OfType<JsonObject>().Take(8))
                    {
                        var id = item["id"]?.GetValue<int>() ?? 0;
                        var title = (mediaType == "tv" ? item["name"]?.GetValue<string>() : item["title"]?.GetValue<string>()) ?? query;
                        var orig = (mediaType == "tv" ? item["original_name"]?.GetValue<string>() : item["original_title"]?.GetValue<string>()) ?? "";
                        var dateStr = (mediaType == "tv" ? item["first_air_date"]?.GetValue<string>() : item["release_date"]?.GetValue<string>()) ?? "";
                        int? dy = dateStr.Length >= 4 && int.TryParse(dateStr[..4], out var y) ? y : null;
                        var pp = item["poster_path"]?.GetValue<string>() ?? "";
                        var bp = item["backdrop_path"]?.GetValue<string>() ?? pp;
                        results.Add(new MediaMatchCandidate(
                            "tmdb", id, kind, title, orig, dy, item["vote_average"]?.GetValue<double>(),
                            item["overview"]?.GetValue<string>() ?? "",
                            string.IsNullOrWhiteSpace(pp) ? "" : imgBase + pp,
                            string.IsNullOrWhiteSpace(bp) ? "" : imgBase.Replace("/w500", "/w1280") + bp));
                    }
                }
            }
            catch { }
        }

        // 2. Bangumi candidates (no API key needed; great for anime & Japanese/Chinese series)
        try
        {
            var baseUrl = Settings.BangumiApiBaseUrl.TrimEnd('/');
            var payload = JsonSerializer.Serialize(new { keyword = query.Trim(), filter = new { type = new[] { 2 } } });
            using var req = new HttpRequestMessage(HttpMethod.Post, $"{baseUrl}/v0/search/subjects?limit=6")
            {
                Content = new StringContent(payload, Encoding.UTF8, "application/json")
            };
            using var resp = await _http.SendAsync(req, ct);
            if (resp.IsSuccessStatusCode && JsonNode.Parse(await resp.Content.ReadAsStringAsync(ct)) is JsonObject root && root["data"] is JsonArray arr)
            {
                foreach (var subject in arr.OfType<JsonObject>())
                {
                    var id = subject["id"]?.GetValue<int>() ?? 0;
                    var cn = subject["name_cn"]?.GetValue<string>() ?? "";
                    var orig = subject["name"]?.GetValue<string>() ?? "";
                    var date = subject["date"]?.GetValue<string>() ?? "";
                    int? dy = date.Length >= 4 && int.TryParse(date[..4], out var y) ? y : null;
                    var poster = subject["images"]?["large"]?.GetValue<string>() ?? "";
                    results.Add(new MediaMatchCandidate(
                        "bangumi", id, "anime", string.IsNullOrWhiteSpace(cn) ? orig : cn, orig, dy,
                        subject["rating"]?["score"]?.GetValue<double>(),
                        subject["summary"]?.GetValue<string>() ?? "", poster, poster));
                }
            }
        }
        catch { }

        return results;
    }

    public async Task<MetadataDatabase.MediaEnrichmentRow?> FetchSingleByExplicitIdAsync(
        Guid siteId, RemoteFileItem file, string kind, int? tmdbId, int? bangumiId, CancellationToken ct = default)
    {
        var parsed = ParseFileName(file.Name, OpenListPath.Parent(file.Path).TrimEnd('/').Split('/').LastOrDefault() ?? "");
        var customParsed = parsed with { ExplicitTmdbId = tmdbId, ExplicitBangumiId = bangumiId };
        if (bangumiId is > 0)
            return await QueryBangumiAsync(siteId, file.Path, customParsed, ct);
        if (tmdbId is > 0)
            return await QueryTmdbAsync(siteId, file.Path, kind, customParsed, ct);
        return null;
    }

    /// <summary>
    /// Updates ONLY the single target file in SQLite (and optionally writes ONLY its sibling `.nfo` + `-poster.jpg`).
    /// Never touches any other file in the directory!
    /// </summary>
    public async Task ApplySingleFileMatchAsync(
        MetadataDatabase db,
        Guid siteId,
        OpenListClient client,
        RemoteFileItem file,
        MetadataDatabase.MediaEnrichmentRow match,
        bool writebackToCloud,
        CancellationToken ct = default)
    {
        var exact = match with { SiteId = siteId, RemotePath = file.Path, UpdatedAt = DateTimeOffset.UtcNow.ToUnixTimeSeconds() };
        db.UpsertMediaEnrichment(exact);
        if (writebackToCloud)
            await TryWriteBackNfoAndPosterAsync(client, file, exact, ct);
    }

    private async Task TryWriteBackNfoAndPosterAsync(OpenListClient client, RemoteFileItem videoFile, MetadataDatabase.MediaEnrichmentRow row, CancellationToken ct)
    {
        var parentDir = OpenListPath.Parent(videoFile.Path);
        var stem = Path.GetFileNameWithoutExtension(videoFile.Name);
        var tmpDir = Path.Combine(Path.GetTempPath(), "OpenListDrive-Scrape");
        Directory.CreateDirectory(tmpDir);

        try
        {
            // 1. Write Kodi/Emby standard XML `.nfo` back to cloud same directory
            var rootTag = row.Kind == "movie" ? "movie" : "episodedetails";
            static string Esc(string s) => System.Security.SecurityElement.Escape(s) ?? "";
            var sb = new StringBuilder();
            sb.AppendLine("<?xml version=\"1.0\" encoding=\"utf-8\" standalone=\"yes\"?>");
            sb.AppendLine($"<{rootTag}>");
            sb.AppendLine($"  <title>{Esc(row.Title)}</title>");
            if (!string.IsNullOrWhiteSpace(row.OriginalTitle)) sb.AppendLine($"  <originaltitle>{Esc(row.OriginalTitle)}</originaltitle>");
            if (row.Year.HasValue) sb.AppendLine($"  <year>{row.Year.Value}</year>");
            if (row.Rating.HasValue) sb.AppendLine($"  <rating>{row.Rating.Value.ToString("0.0", CultureInfo.InvariantCulture)}</rating>");
            if (!string.IsNullOrWhiteSpace(row.Overview)) sb.AppendLine($"  <plot>{Esc(row.Overview)}</plot>");
            if (row.TmdbId.HasValue) sb.AppendLine($"  <tmdbid>{row.TmdbId.Value}</tmdbid>");
            if (row.BangumiId.HasValue) sb.AppendLine($"  <bangumiid>{row.BangumiId.Value}</bangumiid>");
            if (row.SeasonNum.HasValue) sb.AppendLine($"  <season>{row.SeasonNum.Value}</season>");
            if (row.EpisodeNum.HasValue) sb.AppendLine($"  <episode>{row.EpisodeNum.Value}</episode>");
            sb.AppendLine($"</{rootTag}>");

            var tmpNfo = Path.Combine(tmpDir, Guid.NewGuid().ToString("N") + ".nfo");
            await File.WriteAllTextAsync(tmpNfo, sb.ToString(), Encoding.UTF8, ct);
            try { await client.UploadFileStreamAsync(tmpNfo, OpenListPath.Join(parentDir, stem + ".nfo"), ct: ct); }
            finally { try { File.Delete(tmpNfo); } catch { } }

            // 2. Download poster and upload `<stem>-poster.jpg` back to same cloud directory
            if (!string.IsNullOrWhiteSpace(row.PosterUrl))
            {
                var imgBytes = await _http.GetByteArrayAsync(row.PosterUrl, ct);
                if (imgBytes.Length > 1024)
                {
                    var tmpPoster = Path.Combine(tmpDir, Guid.NewGuid().ToString("N") + ".jpg");
                    await File.WriteAllBytesAsync(tmpPoster, imgBytes, ct);
                    try { await client.UploadFileStreamAsync(tmpPoster, OpenListPath.Join(parentDir, stem + "-poster.jpg"), ct: ct); }
                    finally { try { File.Delete(tmpPoster); } catch { } }
                }
            }
        }
        catch { /* Best-effort writeback; never fails local SQLite enrichment */ }
    }
}
