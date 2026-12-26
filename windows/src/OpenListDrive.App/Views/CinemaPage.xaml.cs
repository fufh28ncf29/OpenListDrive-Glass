using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.Web.WebView2.Core;
using OpenListDrive.App.Services;
using OpenListDrive.App.State;
using OpenListDrive.Core.Media;
using OpenListDrive.Core.Models;
using OpenListDrive.Core.Storage;

namespace OpenListDrive.App.Views;

/// <summary>
/// Infuse / Tsukimi / 视界 Unified Cinema Hub hosted inside WinUI 3 WebView2,
/// backed by the single local Go engine (`engine-go`) and wired directly to
/// Windows native hardware playback (bundled mpv + uosc / VideoPlayerWindow).
/// </summary>
public sealed partial class CinemaPage : Page
{
    private readonly AppCoordinator _coordinator = App.Coordinator;
    private bool _webViewReady;
    private Guid? _bootstrappedSiteId;

    public CinemaPage()
    {
        InitializeComponent();
        Loaded += CinemaPage_Loaded;
        Unloaded += CinemaPage_Unloaded;
    }

    private void CinemaPage_Loaded(object sender, RoutedEventArgs e)
    {
        VideoPlayerWindow.PlaybackClosed += OnNativePlaybackClosed;
        _ = InitializeCinemaHubAsync();
    }

    private void CinemaPage_Unloaded(object sender, RoutedEventArgs e)
    {
        VideoPlayerWindow.PlaybackClosed -= OnNativePlaybackClosed;
    }

    private void OnNativePlaybackClosed()
    {
        DispatcherQueue.TryEnqueue(() =>
        {
            if (!_webViewReady || CinemaWebView.CoreWebView2 is null) return;
            _ = CinemaWebView.ExecuteScriptAsync("window.__glassCinemaRefresh && window.__glassCinemaRefresh();");
        });
    }

    private void RetryBoot_Click(object sender, RoutedEventArgs e) => _ = InitializeCinemaHubAsync(force: true);

    private async Task InitializeCinemaHubAsync(bool force = false)
    {
        var site = _coordinator.SelectedSite;
        var client = site is null ? null : _coordinator.GetClient(site.Id);
        if (site is null || client is null)
        {
            BootProgressRing.IsActive = false;
            BootStatusText.Text = "请先在左侧连接一个 OpenList 站点";
            RetryBootButton.Visibility = Visibility.Visible;
            CinemaBootOverlay.Visibility = Visibility.Visible;
            return;
        }

        if (!force && _webViewReady && _bootstrappedSiteId == site.Id)
        {
            CinemaBootOverlay.Visibility = Visibility.Collapsed;
            OnNativePlaybackClosed();
            return;
        }

        BootProgressRing.IsActive = true;
        BootStatusText.Text = "正在启动视界影院统一引擎…";
        RetryBootButton.Visibility = Visibility.Collapsed;
        CinemaBootOverlay.Visibility = Visibility.Visible;

        try
        {
            var engine = _coordinator.GlassEngine;
            if (!await engine.EnsureStartedAsync())
            {
                BootProgressRing.IsActive = false;
                BootStatusText.Text = "未能启动本机统一影院引擎（glass-engine.exe），请点击重试";
                RetryBootButton.Visibility = Visibility.Visible;
                return;
            }

            // Seamlessly bootstrap existing Windows scopes, TMDB settings & indexed files into engine-go!
            var siteIdStr = site.Id.ToString();
            var scraperSettings = MediaScraperService.Shared.Settings;
            var bootstrapPayload = await Task.Run(() =>
            {
                var db = _coordinator.Database;
                var scopes = db.ListLibraryScopes()
                    .Where(s => s.SiteId == site.Id && s.Kind is "movie" or "tv" or "anime" or "video_personal")
                    .ToList();
                var mediaExts = new[] { "mp4", "mkv", "mov", "avi", "m4v", "webm", "ts", "m2ts", "flv", "wmv", "jpg", "jpeg", "png", "webp", "nfo", "srt", "ass", "ssa", "vtt" };
                var files = scopes.Count > 0
                    ? db.ReadCenterFiles(site.Id, scopes.Select(s => s.RootPath), mediaExts, false)
                    : new List<RemoteFileItem>();

                return new
                {
                    site_id = siteIdStr,
                    openlist_url = client.BaseUri.ToString().TrimEnd('/'),
                    openlist_token = client.CurrentToken ?? "",
                    scopes = scopes.Select(sc => new
                    {
                        scope_id = sc.ScopeId,
                        site_id = siteIdStr,
                        root_path = sc.RootPath,
                        kind = sc.Kind,
                        scrape_provider = sc.ScrapeProvider,
                        writeback_nfo = sc.WritebackNfo,
                        label = sc.Label
                    }).ToList(),
                    scraper_config = new
                    {
                        tmdb_api_key = scraperSettings.TmdbApiKey,
                        tmdb_api_base = scraperSettings.TmdbApiBaseUrl,
                        tmdb_image_base = scraperSettings.TmdbImageBaseUrl,
                        bangumi_api_base = scraperSettings.BangumiApiBaseUrl,
                        default_writeback = scraperSettings.DefaultWritebackToCloud
                    },
                    files = files.Select(f => new
                    {
                        site_id = siteIdStr,
                        dir_path = f.ParentPath,
                        remote_path = f.Path,
                        name = f.Name,
                        is_dir = f.IsDir,
                        size = f.Size,
                        modified = f.Modified?.ToUnixTimeSeconds() ?? 0,
                        sign = f.Sign ?? "",
                        thumb = f.Thumb ?? "",
                        file_type = f.FileType,
                        provider = f.Provider ?? "",
                        can_write = f.CanWrite
                    }).ToList()
                };
            });

            await engine.BootstrapCinemaAsync(bootstrapPayload);

            await CinemaWebView.EnsureCoreWebView2Async();
            if (!_webViewReady)
            {
                CinemaWebView.CoreWebView2.Settings.IsStatusBarEnabled = false;
                CinemaWebView.CoreWebView2.Settings.AreDefaultContextMenusEnabled = false;
                CinemaWebView.WebMessageReceived += CinemaWebView_WebMessageReceived;
                _webViewReady = true;
            }

            var keyBytes = Encoding.UTF8.GetBytes("glass-cinema:" + engine.Token);
            var key = Convert.ToHexString(SHA256.HashData(keyBytes)).ToLowerInvariant();
            var hubUri = new Uri($"{engine.BaseUrl}/v1/cinema-ui#key={key}&site_id={Uri.EscapeDataString(siteIdStr)}&platform=windows");
            _bootstrappedSiteId = site.Id;
            CinemaWebView.Source = hubUri;
            CinemaBootOverlay.Visibility = Visibility.Collapsed;
        }
        catch (Exception ex)
        {
            BootProgressRing.IsActive = false;
            BootStatusText.Text = $"视界影院初始化失败：{ex.Message}";
            RetryBootButton.Visibility = Visibility.Visible;
        }
    }

    private void CinemaWebView_WebMessageReceived(WebView2 sender, CoreWebView2WebMessageReceivedEventArgs args)
    {
        var baseUrl = _coordinator.GlassEngine.BaseUrl;
        if (string.IsNullOrEmpty(baseUrl) || !args.Source.StartsWith(baseUrl, StringComparison.OrdinalIgnoreCase))
            return;

        try
        {
            using var doc = JsonDocument.Parse(args.WebMessageAsJson);
            var root = doc.RootElement;
            var msgType = root.TryGetProperty("type", out var t) ? t.GetString() ?? "" : "";

            if (msgType == "play")
            {
                var remotePath = root.TryGetProperty("remote_path", out var rp) ? rp.GetString() ?? "" : "";
                var name = root.TryGetProperty("name", out var nm) ? nm.GetString() ?? "" : "";
                var title = root.TryGetProperty("title", out var tl) ? tl.GetString() ?? name : name;
                var sign = root.TryGetProperty("sign", out var sg) ? sg.GetString() ?? "" : "";
                var size = root.TryGetProperty("size", out var sz) && sz.TryGetInt64(out var lsz) ? lsz : 0L;
                if (string.IsNullOrWhiteSpace(remotePath)) return;

                var item = MakeRemoteItem(remotePath, name, size, sign);
                var siblings = new List<RemoteFileItem>();
                if (root.TryGetProperty("queue", out var qEl) && qEl.ValueKind == JsonValueKind.Array)
                {
                    foreach (var q in qEl.EnumerateArray())
                    {
                        var qp = q.TryGetProperty("remote_path", out var qrp) ? qrp.GetString() ?? "" : "";
                        var qn = q.TryGetProperty("name", out var qnm) ? qnm.GetString() ?? "" : "";
                        var qsg = q.TryGetProperty("sign", out var qsn) ? qsn.GetString() ?? "" : "";
                        var qsz = q.TryGetProperty("size", out var qs) && qs.TryGetInt64(out var ql) ? ql : 0L;
                        if (!string.IsNullOrWhiteSpace(qp))
                            siblings.Add(MakeRemoteItem(qp, qn, qsz, qsg));
                    }
                }
                LaunchNativePlayer(item, string.IsNullOrWhiteSpace(title) ? item.Name : title, siblings.Count > 0 ? siblings : null);
            }
            else if (msgType == "scope_deleted")
            {
                var sid = root.TryGetProperty("scope_id", out var se) ? se.GetString() ?? "" : "";
                var rp = root.TryGetProperty("root_path", out var rpe) ? rpe.GetString() ?? "" : "";
                if (!string.IsNullOrWhiteSpace(sid))
                    _coordinator.Database.DeleteLibraryScope(sid);
                if (!string.IsNullOrWhiteSpace(rp) && _coordinator.SelectedSite is { } curSite)
                {
                    foreach (var sc in _coordinator.Database.ListLibraryScopes().Where(s => s.SiteId == curSite.Id && string.Equals(s.RootPath, rp, StringComparison.OrdinalIgnoreCase)))
                        _coordinator.Database.DeleteLibraryScope(sc.ScopeId);
                }
            }
            else if (msgType == "scraper_saved" && root.TryGetProperty("config", out var cfgEl))
            {
                var cur = MediaScraperService.Shared.Settings;
                var next = new MediaScraperSettings
                {
                    TmdbApiKey = cfgEl.TryGetProperty("tmdb_api_key", out var k) ? k.GetString() ?? cur.TmdbApiKey : cur.TmdbApiKey,
                    TmdbApiBaseUrl = cfgEl.TryGetProperty("tmdb_api_base", out var ab) ? ab.GetString() ?? cur.TmdbApiBaseUrl : cur.TmdbApiBaseUrl,
                    TmdbImageBaseUrl = cfgEl.TryGetProperty("tmdb_image_base", out var ib) ? ib.GetString() ?? cur.TmdbImageBaseUrl : cur.TmdbImageBaseUrl,
                    BangumiApiBaseUrl = cfgEl.TryGetProperty("bangumi_api_base", out var bg) ? bg.GetString() ?? cur.BangumiApiBaseUrl : cur.BangumiApiBaseUrl,
                    DefaultWritebackToCloud = cfgEl.TryGetProperty("default_writeback", out var wb) ? wb.GetBoolean() : cur.DefaultWritebackToCloud
                };
                MediaScraperService.Shared.SaveSettings(next);
            }
            else if (msgType == "cloud_files_updated" && root.TryGetProperty("dirs", out var dirsEl) && dirsEl.ValueKind == JsonValueKind.Array && _coordinator.SelectedSite is { } activeSite)
            {
                var dirs = new List<string>();
                foreach (var d in dirsEl.EnumerateArray())
                {
                    var s = d.GetString();
                    if (!string.IsNullOrWhiteSpace(s)) dirs.Add(s);
                }
                if (dirs.Count > 0)
                    _coordinator.InvalidateDirectories(activeSite.Id, dirs);
            }
        }
        catch (Exception ex)
        {
            _coordinator.PostError($"影院操作失败：{ex.Message}");
        }
    }

    private static RemoteFileItem MakeRemoteItem(string remotePath, string name, long size, string sign)
    {
        var norm = remotePath.Replace('\\', '/');
        if (!norm.StartsWith('/')) norm = "/" + norm;
        var lastSlash = norm.LastIndexOf('/');
        var parent = lastSlash <= 0 ? "/" : norm[..lastSlash];
        var fileName = string.IsNullOrWhiteSpace(name) ? norm[(lastSlash + 1)..] : name;
        return new RemoteFileItem(
            Name: fileName,
            Path: norm,
            ParentPath: parent,
            Size: size,
            IsDir: false,
            Modified: null,
            Created: null,
            Sign: sign,
            Thumb: "",
            FileType: 2);
    }

    private void LaunchNativePlayer(RemoteFileItem item, string displayTitle, IReadOnlyList<RemoteFileItem>? siblings)
    {
        var site = _coordinator.SelectedSite;
        var client = site is null ? null : _coordinator.GetClient(site.Id);
        if (client is null) return;

        if (CinemaPlayerLauncher.ShouldPreferMpv(item.Name) && CinemaPlayerLauncher.IsBundledMpvAvailable)
        {
            var uri = _coordinator.MediaStreamProxy.RegisterPlaybackUri(client, item);
            if (CinemaPlayerLauncher.TryLaunchMpv(uri, displayTitle)) return;
        }
        new VideoPlayerWindow(client, item, siblings).ShowForOwner();
    }
}
