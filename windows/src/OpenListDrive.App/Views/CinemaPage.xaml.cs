using System.ComponentModel;
using System.Text.RegularExpressions;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media.Imaging;
using OpenListDrive.App.Services;
using OpenListDrive.App.State;
using OpenListDrive.App.Views.Dialogs;
using OpenListDrive.Core.Media;
using OpenListDrive.Core.Models;
using OpenListDrive.Core.Paths;
using OpenListDrive.Core.Storage;

namespace OpenListDrive.App.Views;

public sealed class CinemaTileVm : INotifyPropertyChanged
{
    public RemoteFileItem File { get; }
    public MetadataDatabase.MediaEnrichmentRow? Enrichment { get; }
    public MetadataDatabase.PlaybackProgressRow? Progress { get; }
    public string Kind { get; }
    public string DisplayTitle => !string.IsNullOrWhiteSpace(Enrichment?.Title)
        ? Enrichment.Title
        : MediaScraperService.ParseFileName(File.Name).CleanTitle;

    public string Subtitle
    {
        get
        {
            var parts = new List<string>();
            if (Enrichment?.Year is > 0) parts.Add(Enrichment.Year.Value.ToString());
            if (Enrichment?.SeasonNum is > 0 && Enrichment?.EpisodeNum is > 0) parts.Add($"S{Enrichment.SeasonNum:00}E{Enrichment.EpisodeNum:00}");
            else if (Enrichment?.EpisodeNum is > 0) parts.Add($"第{Enrichment.EpisodeNum}集");
            parts.Add(UiHelpers.FormatBytes(File.Size));
            return string.Join(" · ", parts);
        }
    }

    public string TopBadge => Enrichment?.Rating is > 0
        ? $"★ {Enrichment.Rating.Value:0.0}"
        : Kind switch { "movie" => "电影", "tv" => "剧集", "anime" => "番剧", _ => "自摄" };

    public IReadOnlyList<string> TechPills { get; }
    public string TechBadge => TechPills.Count > 0 ? string.Join(" · ", TechPills.Take(2)) : "";
    public string TechPillsSummary => TechPills.Count > 0 ? string.Join(" · ", TechPills) : "";
    public Visibility TechBadgeVisibility => TechPills.Count > 0 ? Visibility.Visible : Visibility.Collapsed;

    private bool _isFavorited;
    public bool IsFavorited
    {
        get => _isFavorited;
        set
        {
            if (_isFavorited == value) return;
            _isFavorited = value;
            PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(nameof(IsFavorited)));
            PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(nameof(FavoriteVisibility)));
        }
    }
    public Visibility FavoriteVisibility => _isFavorited ? Visibility.Visible : Visibility.Collapsed;

    public static List<string> ExtractNeoMediaBadges(string fileName)
    {
        var s = fileName ?? "";
        var pills = new List<string>();
        if (Regex.IsMatch(s, @"\b(2160p|4k|uhd)\b", RegexOptions.IgnoreCase)) pills.Add("4K");
        else if (Regex.IsMatch(s, @"\b(1080[pi])\b", RegexOptions.IgnoreCase)) pills.Add("1080p");
        else if (Regex.IsMatch(s, @"\b(720p)\b", RegexOptions.IgnoreCase)) pills.Add("720p");

        if (Regex.IsMatch(s, @"\b(dv|dovi|dolby[ ._-]?vision)\b", RegexOptions.IgnoreCase)) pills.Add("DV");
        else if (Regex.IsMatch(s, @"\b(hdr10\+|hdr10plus)\b", RegexOptions.IgnoreCase)) pills.Add("HDR10+");
        else if (Regex.IsMatch(s, @"\b(hdr10|hdr)\b", RegexOptions.IgnoreCase)) pills.Add("HDR10");
        else if (Regex.IsMatch(s, @"\b(10bit|hi10p)\b", RegexOptions.IgnoreCase)) pills.Add("10bit");

        if (Regex.IsMatch(s, @"\b(av1)\b", RegexOptions.IgnoreCase)) pills.Add("AV1");
        else if (Regex.IsMatch(s, @"\b(hevc|x265|h\.?265)\b", RegexOptions.IgnoreCase)) pills.Add("HEVC");
        else if (Regex.IsMatch(s, @"\b(x264|h\.?264|avc)\b", RegexOptions.IgnoreCase)) pills.Add("H.264");

        if (Regex.IsMatch(s, @"\b(atmos)\b", RegexOptions.IgnoreCase)) pills.Add("Atmos");
        else if (Regex.IsMatch(s, @"\b(truehd)\b", RegexOptions.IgnoreCase)) pills.Add("TrueHD");
        else if (Regex.IsMatch(s, @"\b(dts-?hd|dts:x|dtsx)\b", RegexOptions.IgnoreCase)) pills.Add("DTS-HD");
        else if (Regex.IsMatch(s, @"\b(ddp5\.?1|eac3)\b", RegexOptions.IgnoreCase)) pills.Add("DDP5.1");

        if (Regex.IsMatch(s, @"\b(remux)\b", RegexOptions.IgnoreCase)) pills.Add("REMUX");
        else if (Regex.IsMatch(s, @"\b(blu-?ray|bdrip)\b", RegexOptions.IgnoreCase)) pills.Add("BluRay");
        else if (Regex.IsMatch(s, @"\b(web-?dl|webrip)\b", RegexOptions.IgnoreCase)) pills.Add("WEB-DL");
        return pills;
    }

    public double ProgressPercent => Progress is { DurationSec: > 1 }
        ? Math.Clamp(Progress.PositionSec * 100.0 / Progress.DurationSec, 0, 100)
        : 0;

    public string ProgressLabel => Progress is not null
        ? $"已观看 {TimeSpan.FromSeconds(Progress.PositionSec):hh\\:mm\\:ss}"
        : Subtitle;

    private BitmapImage? _posterImage;
    public BitmapImage? PosterImage
    {
        get => _posterImage;
        set { _posterImage = value; PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(nameof(PosterImage))); }
    }

    public event PropertyChangedEventHandler? PropertyChanged;

    public CinemaTileVm(RemoteFileItem file, MetadataDatabase.MediaEnrichmentRow? enrichment, MetadataDatabase.PlaybackProgressRow? progress, string kind)
    {
        File = file;
        Enrichment = enrichment;
        Progress = progress;
        Kind = kind;
        TechPills = ExtractNeoMediaBadges(file.Name);
    }
}

/// <summary>
/// Concrete non-generic VM for sibling episode selection (avoids WinUI 3 CsWinRT KeyValuePair projection crash).
/// </summary>
public sealed class CinemaEpisodeOptionVm(string label, CinemaTileVm tile)
{
    public string Label { get; } = label;
    public CinemaTileVm Tile { get; } = tile;
    public override string ToString() => Label;
}

public sealed partial class CinemaPage : Page
{
    private readonly AppCoordinator _coordinator = App.Coordinator;
    private static readonly HttpClient PosterHttp = new() { Timeout = TimeSpan.FromSeconds(12) };
    private List<CinemaTileVm> _allTiles = new();
    private HashSet<string> _favorites = new(StringComparer.Ordinal);
    private CinemaTileVm? _heroTile;
    private string _filter = "all";
    private CancellationTokenSource? _thumbCts;
    private readonly SemaphoreSlim _posterSlots = new(4, 4);
    private readonly Dictionary<DependencyObject, CancellationTokenSource> _realizedPosterTiles = new();

    public CinemaPage()
    {
        InitializeComponent();
        Loaded += (_, _) => _ = LoadCinemaAsync();
        Unloaded += (_, _) =>
        {
            _thumbCts?.Cancel();
            ClearRealizedPosters();
        };
    }

    private void ClearRealizedPosters()
    {
        foreach (var cts in _realizedPosterTiles.Values)
            try { cts.Cancel(); cts.Dispose(); } catch { }
        _realizedPosterTiles.Clear();
    }

    private void ShowAllToggle_Click(object sender, RoutedEventArgs e) => _ = LoadCinemaAsync();

    private void EnableShowAll_Click(object sender, RoutedEventArgs e)
    {
        CinemaShowAllToggle.IsChecked = true;
        _ = LoadCinemaAsync();
    }

    private async Task LoadCinemaAsync()
    {
        var site = _coordinator.SelectedSite;
        if (site is null) return;
        _thumbCts?.Cancel();
        _thumbCts = new CancellationTokenSource();
        ClearRealizedPosters();
        var ct = _thumbCts.Token;
        bool includeAllIndexed = CinemaShowAllToggle.IsChecked == true;

        try
        {
            // Move ALL SQLite queries off the UI thread so opening CinemaPage NEVER blocks UI!
            var (scopes, tiles) = await Task.Run(() =>
            {
                var db = _coordinator.Database;
                var scList = db.ListLibraryScopes().Where(s => s.SiteId == site.Id && s.Kind is "movie" or "tv" or "anime" or "video_personal").ToList();
                if (scList.Count == 0 && !includeAllIndexed)
                    return (scList, new List<CinemaTileVm>());

                var enrichments = db.ReadMediaEnrichments(site.Id);
                var recents = db.ListRecentProgress(site.Id, "video", 40).ToDictionary(r => r.RemotePath, StringComparer.Ordinal);
                var videoExts = new[] { "mp4", "mkv", "mov", "avi", "m4v", "webm", "ts", "m2ts", "flv", "wmv" };

                var files = db.ReadCenterFiles(site.Id, scList.Select(sc => sc.RootPath), videoExts, includeAllIndexed, ct);
                var result = new List<CinemaTileVm>(files.Count);
                foreach (var file in files)
                {
                    enrichments.TryGetValue(file.Path, out var enr);
                    recents.TryGetValue(file.Path, out var prog);
                    var matchedScope = scList.Where(s => file.Path.StartsWith(s.RootPath.TrimEnd('/') + "/", StringComparison.Ordinal)).MaxBy(s => s.RootPath.Length);
                    var kind = enr?.Kind ?? matchedScope?.Kind ?? "video_personal";
                    result.Add(new CinemaTileVm(file, enr, prog, kind));
                }
                return (scList, result);
            }, ct);

            if (ct.IsCancellationRequested) return;
            _favorites = await _coordinator.GlassEngine.ListFavoritesAsync(site.Id.ToString(), "video", ct);
            foreach (var t in tiles) t.IsFavorited = _favorites.Contains(t.File.Path);
            _allTiles = tiles;
            OpenListDrive.Core.Logging.DiagnosticLogger.Shared.Info("Cinema", $"Loaded {tiles.Count} videos from {scopes.Count} scope(s) (showAll={includeAllIndexed}, favorites={_favorites.Count})");
            CinemaCountBadge.Text = $"{tiles.Count} 部影片";

            bool showEmpty = scopes.Count == 0 && !includeAllIndexed;
            CinemaEmptyPanel.Visibility = showEmpty ? Visibility.Visible : Visibility.Collapsed;
            CinemaGrid.Visibility = showEmpty ? Visibility.Collapsed : Visibility.Visible;
            if (showEmpty)
            {
                HeroBanner.Visibility = Visibility.Collapsed;
                ContinueSection.Visibility = Visibility.Collapsed;
                CinemaGrid.ItemsSource = null;
                return;
            }

            // Continue watching strip
            var watching = tiles.Where(t => t.Progress is { PositionSec: > 10 }).OrderByDescending(t => t.Progress!.UpdatedAt).Take(12).ToList();
            ContinueSection.Visibility = watching.Count > 0 ? Visibility.Visible : Visibility.Collapsed;
            ContinueList.ItemsSource = watching;
            foreach (var w in watching) _ = LoadSinglePosterAsync(w, ct);

            // Hero Spotlight (prefer enriched movie/anime with poster/backdrop)
            _heroTile = tiles.FirstOrDefault(t => !string.IsNullOrWhiteSpace(t.Enrichment?.BackdropUrl) || !string.IsNullOrWhiteSpace(t.Enrichment?.PosterUrl))
                        ?? tiles.FirstOrDefault();
            if (_heroTile is not null)
            {
                HeroBanner.Visibility = Visibility.Visible;
                HeroTitleText.Text = _heroTile.DisplayTitle;
                HeroBadgeText.Text = _heroTile.TopBadge;
                HeroTechBadge.Visibility = _heroTile.TechBadgeVisibility;
                HeroTechBadgeText.Text = _heroTile.TechPillsSummary;
                HeroMetaText.Text = _heroTile.Subtitle;
                HeroOverviewText.Text = string.IsNullOrWhiteSpace(_heroTile.Enrichment?.Overview)
                    ? $"路径：{_heroTile.File.Path}（自摄视频直接复用本地 NFO/海报；影视目录可点「扫描与刮削」）"
                    : _heroTile.Enrichment.Overview;
                _ = LoadHeroBackdropAsync(_heroTile, ct);
            }
            else
            {
                HeroBanner.Visibility = Visibility.Collapsed;
            }

            ApplyFilter();
        }
        catch (OperationCanceledException) { }
        catch (Exception ex) when (!ct.IsCancellationRequested)
        {
            _coordinator.PostError($"加载媒体中心失败：{ex.Message}");
        }
    }

    private void CinemaGrid_ContainerContentChanging(ListViewBase sender, ContainerContentChangingEventArgs args)
    {
        if (_realizedPosterTiles.Remove(args.ItemContainer, out var oldCts))
            try { oldCts.Cancel(); oldCts.Dispose(); } catch { }
        if (args.InRecycleQueue || args.Item is not CinemaTileVm tile || tile.PosterImage is not null) return;
        var tileCts = CancellationTokenSource.CreateLinkedTokenSource(_thumbCts?.Token ?? CancellationToken.None);
        _realizedPosterTiles[args.ItemContainer] = tileCts;
        _ = LoadSinglePosterAsync(tile, tileCts.Token);
    }

    private async Task LoadSinglePosterAsync(CinemaTileVm tile, CancellationToken ct)
    {
        var site = _coordinator.SelectedSite;
        var client = site is null ? null : _coordinator.GetClient(site.Id);
        if (site is null || client is null || tile.PosterImage is not null) return;
        try
        {
            await _posterSlots.WaitAsync(ct);
            try
            {
                byte[]? bytes = null;
                if (!string.IsNullOrWhiteSpace(tile.Enrichment?.PosterUrl))
                    bytes = await PosterHttp.GetByteArrayAsync(tile.Enrichment.PosterUrl, ct);
                else
                    bytes = (await ThumbnailLoaderService.Shared.LoadVideoSnapshotAsync(site.Id, client, tile.File, ct))?.ImageBytes;
                if (bytes is null || ct.IsCancellationRequested)
                {
                    if (!ct.IsCancellationRequested)
                        OpenListDrive.Core.Logging.DiagnosticLogger.Shared.Debug("CinemaThumb", $"No poster/snapshot bytes for {tile.File.Path}");
                    return;
                }
                DispatcherQueue.TryEnqueue(async () =>
                {
                    if (ct.IsCancellationRequested) return;
                    try { tile.PosterImage = await UiHelpers.CreateBitmapFromBytesAsync(bytes, decodePixelWidth: 320, ct: ct); }
                    catch { }
                });
            }
            finally { _posterSlots.Release(); }
        }
        catch (OperationCanceledException) { }
        catch { }
    }

    private void ApplyFilter()
    {
        var q = SearchBox.Text.Trim();
        var filtered = _allTiles.Where(t =>
            (_filter == "all" || (_filter == "favorites" ? t.IsFavorited : t.Kind == _filter)) &&
            (string.IsNullOrWhiteSpace(q) || t.DisplayTitle.Contains(q, StringComparison.OrdinalIgnoreCase) || t.File.Name.Contains(q, StringComparison.OrdinalIgnoreCase))
        ).ToList();

        if (_filter == "video_personal")
        {
            CinemaGrid.Visibility = Visibility.Collapsed;
            PersonalVideoGrid.Visibility = Visibility.Visible;
            PersonalVideoGrid.ItemsSource = filtered;
            return;
        }

        PersonalVideoGrid.Visibility = Visibility.Collapsed;
        bool hasEmpty = CinemaEmptyPanel.Visibility == Visibility.Visible;
        CinemaGrid.Visibility = hasEmpty ? Visibility.Collapsed : Visibility.Visible;

        var portraits = filtered.Where(t => t.Kind is "movie" or "tv" or "anime").ToList();
        var personal = filtered.Where(t => t.Kind is not ("movie" or "tv" or "anime")).ToList();

        // If user only has personal videos in "all" view, show the full 16:9 virtualized PersonalVideoGrid directly!
        if (_filter == "all" && portraits.Count == 0 && personal.Count > 0)
        {
            CinemaGrid.Visibility = Visibility.Collapsed;
            PersonalVideoGrid.Visibility = Visibility.Visible;
            PersonalVideoGrid.ItemsSource = personal;
            return;
        }

        CinemaGrid.ItemsSource = portraits;
        PersonalFooterSection.Visibility = personal.Count > 0 ? Visibility.Visible : Visibility.Collapsed;
        PersonalFooterHeader.Text = $"🎥 自摄与个人视频（16:9 横版缩略图 · {personal.Count} 部）";
        PersonalFooterRepeater.ItemsSource = personal;
        var ct = _thumbCts?.Token ?? CancellationToken.None;
        foreach (var p in personal.Take(24)) _ = LoadSinglePosterAsync(p, ct);
    }

    private async void PersonalCard_Click(object sender, RoutedEventArgs e)
    {
        if ((sender as FrameworkElement)?.Tag is CinemaTileVm tile)
            await ShowDetailDialogAsync(tile);
    }

    private async void RenameAndScrape_Click(object sender, RoutedEventArgs e)
    {
        var site = _coordinator.SelectedSite;
        var client = site is null ? null : _coordinator.GetClient(site.Id);
        if (site is null || client is null) { _coordinator.PostError("请先连接 OpenList 站点"); return; }

        var scopes = _coordinator.Database.ListLibraryScopes()
            .Where(s => s.SiteId == site.Id && s.Kind is "movie" or "tv" or "anime")
            .ToList();
        if (scopes.Count == 0)
        {
            _coordinator.PostInfo("请先添加「电影 / 电视剧 / 番剧」目录（自摄视频目录受保护，不会被重命名）");
            return;
        }

        ScrapeProgressText.Visibility = Visibility.Visible;
        ScrapeProgressText.Text = "正在通过统一 Go 引擎分析规范文件名（移植自 openlist_scraper）…";
        try
        {
            var settings = MediaScraperService.Shared.Settings;
            var allPlan = new List<OpenListDrive.Service.GlassEngineClient.RenamePlanItemDto>();
            foreach (var sc in scopes)
            {
                var part = await _coordinator.GlassEngine.PreviewCinemaRenameAsync(
                    client.BaseUri.AbsoluteUri,
                    client.CurrentToken ?? "",
                    sc.RootPath,
                    sc.Kind,
                    resolveOnline: true,
                    tmdbApiKey: settings.TmdbApiKey,
                    tmdbApiBase: settings.TmdbApiBaseUrl);
                allPlan.AddRange(part);
            }

            if (allPlan.Count == 0)
            {
                _coordinator.PostInfo("所有电影/剧集文件名已符合 Emby/Jellyfin 规范，直接开始刮削…");
                await RunScrapeScopesAsync(scopes);
                return;
            }

            var previewLines = allPlan.Take(80).Select(x =>
                $"{(x.IsSidecar ? "[附属]" : "[视频]")} {x.SrcName}\n   → {x.NewName}").ToList();
            if (allPlan.Count > 80) previewLines.Add($"… 以及另外 {allPlan.Count - 80} 项");

            var list = new ListView { ItemsSource = previewLines, MaxHeight = 360, SelectionMode = ListViewSelectionMode.None };
            var dlg = new ContentDialog
            {
                Title = $"先规范重命名再刮削（共 {allPlan.Count} 项变更）",
                Content = new StackPanel
                {
                    Spacing = 8,
                    MinWidth = 540,
                    Children =
                    {
                        new TextBlock { Text = "已自动配对同名字幕与 NFO 附属文件；自摄目录不会改动。确认后先批量规范重命名，再自动执行 TMDB / Bangumi 刮削：", TextWrapping = TextWrapping.Wrap, Opacity = 0.8 },
                        list
                    }
                },
                PrimaryButtonText = "确认重命名并刮削",
                CloseButtonText = "取消",
                XamlRoot = XamlRoot
            };
            if (await dlg.ShowAsync() != ContentDialogResult.Primary) return;

            ScrapeProgressText.Text = $"正在云端批量规范重命名 {allPlan.Count} 项文件…";
            var res = await _coordinator.GlassEngine.ApplyCinemaRenameAsync(
                site.Id.ToString(),
                client.BaseUri.AbsoluteUri,
                client.CurrentToken ?? "",
                allPlan,
                scrapeAfter: true,
                writebackNfo: settings.DefaultWritebackToCloud,
                tmdbApiKey: settings.TmdbApiKey,
                tmdbApiBase: settings.TmdbApiBaseUrl);

            _coordinator.PostInfo($"规范重命名完成：成功 {res.Renamed} 项（失败 {res.Failed} 项），正在同步新文件名并完成刮削…");
            foreach (var sc in scopes)
                await MediaScraperService.EnsureScopeIndexedAsync(_coordinator.Database, site.Id, client, sc.RootPath);
            await RunScrapeScopesAsync(scopes);
        }
        catch (Exception ex)
        {
            _coordinator.PostError($"自动规范重命名失败：{ex.Message}");
        }
        finally
        {
            ScrapeProgressText.Visibility = Visibility.Collapsed;
        }
    }

    private void Filter_Click(object sender, RoutedEventArgs e)
    {
        _filter = (sender as FrameworkElement)?.Tag as string ?? "all";
        ApplyFilter();
    }

    private void SearchBox_TextChanged(object sender, TextChangedEventArgs e) => ApplyFilter();

    private async Task LoadHeroBackdropAsync(CinemaTileVm tile, CancellationToken ct)
    {
        var url = !string.IsNullOrWhiteSpace(tile.Enrichment?.BackdropUrl) ? tile.Enrichment.BackdropUrl : tile.Enrichment?.PosterUrl;
        if (string.IsNullOrWhiteSpace(url)) return;
        try
        {
            var bytes = await PosterHttp.GetByteArrayAsync(url, ct);
            if (ct.IsCancellationRequested) return;
            HeroBackdropImage.Source = await UiHelpers.CreateBitmapFromBytesAsync(bytes, decodePixelWidth: 1200, ct: ct);
        }
        catch { }
    }

    private void HeroPlay_Click(object sender, RoutedEventArgs e)
    {
        if (_heroTile is not null) LaunchPlayback(_heroTile);
    }

    private async void HeroDetail_Click(object sender, RoutedEventArgs e)
    {
        if (_heroTile is not null) await ShowDetailDialogAsync(_heroTile);
    }

    private async void MediaTile_Click(object sender, ItemClickEventArgs e)
    {
        if (e.ClickedItem is CinemaTileVm tile)
            await ShowDetailDialogAsync(tile);
    }

    private async Task ShowDetailDialogAsync(CinemaTileVm tile)
    {
        var enr = tile.Enrichment;
        var site = _coordinator.SelectedSite;
        var client = site is null ? null : _coordinator.GetClient(site.Id);
        var parentDir = OpenListPath.Parent(tile.File.Path);
        var parsed = MediaScraperService.ParseFileName(tile.File.Name);

        var panel = new StackPanel { Spacing = 10, MinWidth = 520 };
        if (!string.IsNullOrWhiteSpace(tile.TechPillsSummary))
        {
            var pillsRow = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6 };
            foreach (var p in tile.TechPills)
            {
                pillsRow.Children.Add(new Border
                {
                    Padding = new Thickness(8, 3, 8, 3),
                    CornerRadius = new CornerRadius(8),
                    Background = new Microsoft.UI.Xaml.Media.SolidColorBrush(Windows.UI.Color.FromArgb(64, 10, 132, 255)),
                    Child = new TextBlock { Text = p, FontSize = 11, FontWeight = Microsoft.UI.Text.FontWeights.SemiBold }
                });
            }
            panel.Children.Add(pillsRow);
        }
        panel.Children.Add(new TextBlock { Text = tile.Subtitle + (string.IsNullOrWhiteSpace(enr?.Genres) ? "" : $" · {enr.Genres}"), Opacity = 0.78 });
        if (!string.IsNullOrWhiteSpace(enr?.Overview))
            panel.Children.Add(new TextBlock { Text = enr.Overview, TextWrapping = TextWrapping.Wrap });
        panel.Children.Add(new TextBlock { Text = $"云端文件：{tile.File.Path}", FontSize = 11, Opacity = 0.65, TextWrapping = TextWrapping.Wrap });
        if (enr?.TmdbId is > 0 || enr?.BangumiId is > 0)
            panel.Children.Add(new TextBlock { Text = $"数据源：{enr.Source}  TMDB={enr.TmdbId?.ToString() ?? "—"}  Bangumi={enr.BangumiId?.ToString() ?? "—"}", FontSize = 11, Opacity = 0.65 });

        // NeoPlayer 1.7.3 Action Strip: Favorite | Wyzie Online Subtitles | DandanPlay Danmaku | Skip Intro/Outro
        var neoStatus = new TextBlock { FontSize = 12, Opacity = 0.85, TextWrapping = TextWrapping.Wrap, Visibility = Visibility.Collapsed };
        var neoResultsList = new ListView { MaxHeight = 150, SelectionMode = ListViewSelectionMode.None, IsItemClickEnabled = true, Visibility = Visibility.Collapsed };
        var skipRow = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8, Visibility = Visibility.Collapsed };
        var introBox = new TextBox { Header = "片头(秒)", Width = 90, Text = "0" };
        var outroBox = new TextBox { Header = "片尾(秒)", Width = 90, Text = "0" };
        var saveSkipBtn = new Button { Content = "保存跳过", VerticalAlignment = VerticalAlignment.Bottom };
        saveSkipBtn.Click += async (_, _) =>
        {
            int.TryParse(introBox.Text.Trim(), out var iSec);
            int.TryParse(outroBox.Text.Trim(), out var oSec);
            var ok = await _coordinator.GlassEngine.SaveSkipConfigAsync(parentDir, iSec, oSec);
            neoStatus.Visibility = Visibility.Visible;
            neoStatus.Text = ok ? $"已保存目录片头 {iSec}s / 片尾 {oSec}s 自动跳过配置" : "保存失败（请确认本地 Go 引擎运行中）";
            skipRow.Visibility = Visibility.Collapsed;
        };
        skipRow.Children.Add(introBox);
        skipRow.Children.Add(outroBox);
        skipRow.Children.Add(saveSkipBtn);

        var favBtn = new Button { Content = tile.IsFavorited ? "♥ 已收藏" : "♡ 收藏", CornerRadius = new CornerRadius(16) };
        favBtn.Click += async (_, _) =>
        {
            if (site is null) return;
            var next = !tile.IsFavorited;
            tile.IsFavorited = next;
            if (next) _favorites.Add(tile.File.Path); else _favorites.Remove(tile.File.Path);
            favBtn.Content = next ? "♥ 已收藏" : "♡ 收藏";
            await _coordinator.GlassEngine.SetFavoriteAsync(site.Id.ToString(), tile.File.Path, "video", next);
        };

        var loadedSubs = new List<OpenListDrive.Service.GlassEngineClient.WyzieSubtitleDto>();
        var subBtn = new Button { Content = "🔍 Wyzie 搜字幕存云盘", CornerRadius = new CornerRadius(16) };
        subBtn.Click += async (_, _) =>
        {
            neoStatus.Visibility = Visibility.Visible;
            neoStatus.Text = $"正在通过统一 Go 引擎检索「{tile.DisplayTitle}」中文字幕…";
            neoResultsList.Visibility = Visibility.Collapsed;
            try
            {
                loadedSubs = await _coordinator.GlassEngine.SearchWyzieSubtitlesAsync(tile.DisplayTitle, enr?.SeasonNum ?? parsed.Season ?? 0, enr?.EpisodeNum ?? parsed.Episode ?? 0, "zh");
                if (loadedSubs.Count == 0) { neoStatus.Text = "未找到在线中文字幕"; return; }
                neoResultsList.ItemsSource = loadedSubs.Take(12).Select(s => $"[{s.Format.ToUpperInvariant()}] {s.Display}").ToList();
                neoResultsList.Visibility = Visibility.Visible;
                neoStatus.Text = $"找到 {loadedSubs.Count} 条中文字幕，点击任意条目立即下载写回云盘同目录：";
            }
            catch (Exception ex) { neoStatus.Text = $"字幕检索失败：{ex.Message}"; }
        };
        neoResultsList.ItemClick += async (_, args) =>
        {
            if (client is null || loadedSubs.Count == 0) return;
            var idx = neoResultsList.Items.IndexOf(args.ClickedItem);
            if (idx < 0 || idx >= loadedSubs.Count) return;
            var sub = loadedSubs[idx];
            neoStatus.Text = "正在下载并写回 OpenList 云盘…";
            try
            {
                var saved = await _coordinator.GlassEngine.DownloadSubtitleToCloudAsync(sub.Url, tile.File.Path, sub.Language, sub.Format, client.BaseUri.AbsoluteUri, client.CurrentToken ?? "");
                neoStatus.Text = $"✅ 字幕已保存到云盘：{saved}";
            }
            catch (Exception ex) { neoStatus.Text = $"保存失败：{ex.Message}"; }
        };

        var danmuBtn = new Button { Content = "💬 弹弹play 弹幕匹配", CornerRadius = new CornerRadius(16) };
        danmuBtn.Click += async (_, _) =>
        {
            neoStatus.Visibility = Visibility.Visible;
            neoStatus.Text = $"正在检索「{tile.DisplayTitle}」弹弹play弹幕…";
            loadedSubs.Clear();
            neoResultsList.Visibility = Visibility.Collapsed;
            try
            {
                var eps = await _coordinator.GlassEngine.SearchDanmakuEpisodesAsync(tile.DisplayTitle, (enr?.EpisodeNum ?? parsed.Episode)?.ToString() ?? "");
                if (eps.Count == 0) { neoStatus.Text = "未在弹弹play找到匹配集数"; return; }
                neoResultsList.ItemsSource = eps.Take(12).Select(ep => $"[#{ep.EpisodeId}] {ep.AnimeTitle} · {ep.EpisodeTitle}").ToList();
                neoResultsList.Visibility = Visibility.Visible;
                neoStatus.Text = $"已匹配 {eps.Count} 条弹弹play弹幕资源：";
            }
            catch (Exception ex) { neoStatus.Text = $"弹幕检索失败：{ex.Message}"; }
        };

        var skipBtn = new Button { Content = "⏭ 片头片尾跳过", CornerRadius = new CornerRadius(16) };
        skipBtn.Click += async (_, _) =>
        {
            var cfg = await _coordinator.GlassEngine.GetSkipConfigAsync(parentDir);
            introBox.Text = cfg.IntroSec.ToString();
            outroBox.Text = cfg.OutroSec.ToString();
            skipRow.Visibility = skipRow.Visibility == Visibility.Visible ? Visibility.Collapsed : Visibility.Visible;
        };

        var actionBar = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
        actionBar.Children.Add(favBtn);
        actionBar.Children.Add(subBtn);
        actionBar.Children.Add(danmuBtn);
        actionBar.Children.Add(skipBtn);
        panel.Children.Add(actionBar);
        panel.Children.Add(skipRow);
        panel.Children.Add(neoStatus);
        panel.Children.Add(neoResultsList);

        // Swiftfin / NipaPlay / NeoPlayer Sibling Season & Episode Selector
        var siblingEpisodes = _allTiles
            .Where(t => OpenListPath.Parent(t.File.Path).Equals(parentDir, StringComparison.OrdinalIgnoreCase))
            .OrderBy(t => t.Enrichment?.SeasonNum ?? 0)
            .ThenBy(t => t.Enrichment?.EpisodeNum ?? 0)
            .ThenBy(t => t.File.Name, MetadataDatabase.LibraryOrder)
            .ToList();

        CinemaTileVm? pickedEpisode = null;
        ContentDialog? dlg = null;

        if (siblingEpisodes.Count > 1)
        {
            panel.Children.Add(new TextBlock
            {
                Text = $"同剧集 / 同目录选集（共 {siblingEpisodes.Count} 集，点击立即播放）",
                FontWeight = Microsoft.UI.Text.FontWeights.SemiBold,
                Margin = new Thickness(0, 6, 0, 0)
            });
            var epOptions = siblingEpisodes.Select(ep =>
            {
                var mark = ep.File.Path == tile.File.Path ? "▶ " : "";
                var epLabel = ep.Enrichment?.EpisodeNum is > 0 ? $"E{ep.Enrichment.EpisodeNum:00} · " : "";
                var prog = ep.Progress is { PositionSec: > 10 } ? $" [{ep.ProgressLabel}]" : "";
                return new CinemaEpisodeOptionVm($"{mark}{epLabel}{ep.File.Name}{prog}", ep);
            }).ToList();
            var epList = new ListView
            {
                MaxHeight = 210,
                SelectionMode = ListViewSelectionMode.None,
                IsItemClickEnabled = true,
                ItemsSource = epOptions,
                DisplayMemberPath = nameof(CinemaEpisodeOptionVm.Label)
            };
            epList.ItemClick += (_, args) =>
            {
                if (args.ClickedItem is CinemaEpisodeOptionVm opt)
                {
                    pickedEpisode = opt.Tile;
                    dlg?.Hide();
                }
            };
            panel.Children.Add(epList);
        }

        dlg = new ContentDialog
        {
            Title = tile.DisplayTitle,
            Content = new ScrollViewer { Content = panel, MaxHeight = 480 },
            PrimaryButtonText = "▶ 立即播放 (mpv / 内置影院)",
            SecondaryButtonText = "🔧 手动修正匹配并写回 NFO",
            CloseButtonText = "关闭",
            XamlRoot = XamlRoot
        };
        var res = await dlg.ShowAsync();
        if (pickedEpisode is not null)
        {
            LaunchPlayback(pickedEpisode);
            return;
        }
        if (res == ContentDialogResult.Primary)
        {
            LaunchPlayback(tile);
        }
        else if (res == ContentDialogResult.Secondary)
        {
            await ShowManualFixMatchDialogAsync(tile);
        }
    }

    private async Task ShowManualFixMatchDialogAsync(CinemaTileVm tile)
    {
        var site = _coordinator.SelectedSite;
        var client = site is null ? null : _coordinator.GetClient(site.Id);
        if (site is null || client is null) return;

        var titleBox = new TextBox { Header = "片名关键词（仅匹配当前单文件）", Text = tile.DisplayTitle };
        var yearBox = new TextBox { Header = "年份（可选）", Text = tile.Enrichment?.Year?.ToString() ?? "", Width = 120 };
        var tmdbBox = new TextBox { Header = "TMDB ID（可选直查）", Text = tile.Enrichment?.TmdbId?.ToString() ?? "", Width = 150 };
        var bgmBox = new TextBox { Header = "Bangumi ID（可选直查）", Text = tile.Enrichment?.BangumiId?.ToString() ?? "", Width = 150 };
        var kindCombo = new ComboBox { Header = "分类", SelectedIndex = tile.Kind == "anime" ? 2 : tile.Kind == "tv" ? 1 : 0, MinWidth = 140 };
        kindCombo.Items.Add(new ComboBoxItem { Content = "🎬 电影", Tag = "movie" });
        kindCombo.Items.Add(new ComboBoxItem { Content = "📺 剧集", Tag = "tv" });
        kindCombo.Items.Add(new ComboBoxItem { Content = "🌸 番剧", Tag = "anime" });

        var candidates = new List<MediaScraperService.MediaMatchCandidate>();
        var candidateList = new ListView { MaxHeight = 200, SelectionMode = ListViewSelectionMode.Single };
        var statusTxt = new TextBlock { Text = $"目标单文件：{tile.File.Path}（绝不影响同目录其他文件）", FontSize = 11, Opacity = 0.72, TextWrapping = TextWrapping.Wrap };
        var searchBtn = new Button { Content = "🔍 搜索候选结果", Style = (Style)Application.Current.Resources["AccentButtonStyle"], CornerRadius = new CornerRadius(18) };
        searchBtn.Click += async (_, _) =>
        {
            var kind = (kindCombo.SelectedItem as ComboBoxItem)?.Tag as string ?? "movie";
            int? yr = int.TryParse(yearBox.Text.Trim(), out var y) ? y : null;
            statusTxt.Text = "正在从 TMDB / Bangumi 检索候选条目…";
            candidates = await MediaScraperService.Shared.SearchCandidatesAsync(kind, titleBox.Text.Trim(), yr);
            candidateList.ItemsSource = candidates.Select(c => c.DisplayLabel).ToList();
            if (candidates.Count > 0) candidateList.SelectedIndex = 0;
            statusTxt.Text = candidates.Count > 0
                ? $"找到 {candidates.Count} 个候选条目（选中一项后点击「应用到当前文件」）"
                : "未找到在线候选；可直接填 TMDB/Bangumi ID 或直接保存自定义片名";
        };

        var wbCheck = new CheckBox { Content = "仅将当前文件的同名 .nfo 与海报写回云端目录", IsChecked = MediaScraperService.Shared.Settings.DefaultWritebackToCloud };

        var row1 = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
        row1.Children.Add(kindCombo);
        row1.Children.Add(yearBox);
        row1.Children.Add(searchBtn);

        var row2 = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
        row2.Children.Add(tmdbBox);
        row2.Children.Add(bgmBox);

        var p = new StackPanel { Spacing = 8, MinWidth = 480 };
        p.Children.Add(titleBox);
        p.Children.Add(row1);
        p.Children.Add(row2);
        p.Children.Add(statusTxt);
        p.Children.Add(candidateList);
        p.Children.Add(wbCheck);

        var dlg = new ContentDialog { Title = "单文件精确匹配", Content = p, PrimaryButtonText = "应用到当前文件", CloseButtonText = "取消", XamlRoot = XamlRoot };
        if (await dlg.ShowAsync() != ContentDialogResult.Primary) return;

        var newKind = (kindCombo.SelectedItem as ComboBoxItem)?.Tag as string ?? "movie";
        int? customYear = int.TryParse(yearBox.Text.Trim(), out var py) ? py : null;
        int? explicitTmdb = int.TryParse(tmdbBox.Text.Trim(), out var tid) ? tid : null;
        int? explicitBgm = int.TryParse(bgmBox.Text.Trim(), out var bid) ? bid : null;
        bool writeback = wbCheck.IsChecked == true;

        MetadataDatabase.MediaEnrichmentRow? resolved = null;
        if (candidateList.SelectedIndex >= 0 && candidateList.SelectedIndex < candidates.Count)
        {
            var c = candidates[candidateList.SelectedIndex];
            var parsed = MediaScraperService.ParseFileName(tile.File.Name);
            resolved = new MetadataDatabase.MediaEnrichmentRow(
                site.Id, tile.File.Path, c.Kind, c.Title, c.OriginalTitle, c.Year ?? customYear, c.Overview, c.Rating,
                c.Source == "tmdb" ? c.ExternalId : null, c.Source == "bangumi" ? c.ExternalId : null,
                parsed.Season, parsed.Episode, c.PosterUrl, c.BackdropUrl, "", "[]", c.Source, DateTimeOffset.UtcNow.ToUnixTimeSeconds());
        }
        else if (explicitTmdb is > 0 || explicitBgm is > 0)
        {
            resolved = await MediaScraperService.Shared.FetchSingleByExplicitIdAsync(site.Id, tile.File, newKind, explicitTmdb, explicitBgm);
        }

        if (resolved is null && !string.IsNullOrWhiteSpace(titleBox.Text))
        {
            var parsed = MediaScraperService.ParseFileName(tile.File.Name);
            resolved = new MetadataDatabase.MediaEnrichmentRow(
                site.Id, tile.File.Path, newKind, titleBox.Text.Trim(), "", customYear ?? parsed.Year,
                tile.Enrichment?.Overview ?? "", tile.Enrichment?.Rating, explicitTmdb, explicitBgm,
                parsed.Season, parsed.Episode, tile.Enrichment?.PosterUrl ?? "", tile.Enrichment?.BackdropUrl ?? "",
                tile.Enrichment?.Genres ?? "", "[]", "manual", DateTimeOffset.UtcNow.ToUnixTimeSeconds());
        }

        if (resolved is null) return;
        await MediaScraperService.Shared.ApplySingleFileMatchAsync(_coordinator.Database, site.Id, client, tile.File, resolved, writeback);
        _coordinator.PostInfo($"已精确更新单文件「{resolved.Title}」（未影响其他文件）");
        await LoadCinemaAsync();
    }

    private void LaunchPlayback(CinemaTileVm tile)
    {
        var site = _coordinator.SelectedSite;
        var client = site is null ? null : _coordinator.GetClient(site.Id);
        if (client is null) return;
        if (CinemaPlayerLauncher.ShouldPreferMpv(tile.File.Name) && CinemaPlayerLauncher.IsBundledMpvAvailable)
        {
            var uri = _coordinator.MediaStreamProxy.RegisterPlaybackUri(client, tile.File);
            if (CinemaPlayerLauncher.TryLaunchMpv(uri, tile.DisplayTitle)) return;
        }
        new VideoPlayerWindow(client, tile.File).ShowForOwner();
    }

    private async void AddScope_Click(object sender, RoutedEventArgs e)
    {
        var site = _coordinator.SelectedSite;
        var client = site is null ? null : _coordinator.GetClient(site.Id);
        if (site is null || client is null) { _coordinator.PostError("请先连接 OpenList 站点"); return; }

        var picker = new RemoteFolderPickerDialog(client, "/") { XamlRoot = XamlRoot };
        if (await picker.ShowAsync() != ContentDialogResult.Primary || string.IsNullOrWhiteSpace(picker.SelectedPath)) return;

        var kindCombo = new ComboBox { Header = "目录媒体类型", HorizontalAlignment = HorizontalAlignment.Stretch, SelectedIndex = 0 };
        kindCombo.Items.Add(new ComboBoxItem { Content = "🎬 电影目录（TMDB 自动刮削）", Tag = "movie" });
        kindCombo.Items.Add(new ComboBoxItem { Content = "📺 电视剧目录（TMDB 自动刮削分季分集）", Tag = "tv" });
        kindCombo.Items.Add(new ComboBoxItem { Content = "🌸 番剧动漫目录（Bangumi + TMDB 刮削）", Tag = "anime" });
        kindCombo.Items.Add(new ComboBoxItem { Content = "🎥 自摄 / 个人视频目录（不联网刮削，直接复用缩略图与 NFO）", Tag = "video_personal" });
        var writebackCheck = new CheckBox { Content = "刮削后默认直接将标准 .nfo 与海报写回云端同目录", IsChecked = MediaScraperService.Shared.Settings.DefaultWritebackToCloud };

        var p = new StackPanel { Spacing = 10 };
        p.Children.Add(new TextBlock { Text = $"选中目录：{picker.SelectedPath}", FontWeight = Microsoft.UI.Text.FontWeights.SemiBold });
        p.Children.Add(kindCombo);
        p.Children.Add(writebackCheck);

        var dlg = new ContentDialog { Title = "添加到媒体中心", Content = p, PrimaryButtonText = "保存并开始刮削", CloseButtonText = "取消", XamlRoot = XamlRoot };
        if (await dlg.ShowAsync() != ContentDialogResult.Primary) return;

        var kind = (kindCombo.SelectedItem as ComboBoxItem)?.Tag as string ?? "movie";
        var scope = new MetadataDatabase.LibraryScopeRow(
            Guid.NewGuid().ToString("N"), site.Id, picker.SelectedPath, kind,
            kind == "anime" ? "bangumi" : "tmdb",
            writebackCheck.IsChecked == true,
            picker.SelectedPath.TrimEnd('/').Split('/').LastOrDefault() ?? "媒体库",
            DateTimeOffset.UtcNow.ToUnixTimeSeconds());
        _coordinator.Database.UpsertLibraryScope(scope);
        await RunScrapeScopesAsync(new[] { scope });
    }

    private async void ManageScopes_Click(object sender, RoutedEventArgs e)
    {
        var site = _coordinator.SelectedSite;
        if (site is null) return;
        var scopes = _coordinator.Database.ListLibraryScopes().Where(s => s.SiteId == site.Id && s.Kind is "movie" or "tv" or "anime" or "video_personal").ToList();
        var list = new ListView
        {
            ItemsSource = scopes.Select(s => $"[{s.Kind}] {s.RootPath}  ({(s.WritebackNfo ? "写回 NFO/海报" : "仅本地入库")})").ToList(),
            MaxHeight = 320
        };
        var dlg = new ContentDialog
        {
            Title = $"已选媒体目录 ({scopes.Count})",
            Content = scopes.Count > 0 ? list : new TextBlock { Text = "尚未添加媒体目录，请点击「+ 添加媒体目录」选择需要刮削的电影/剧集/番剧文件夹。" },
            PrimaryButtonText = scopes.Count > 0 ? "移除选中目录" : "",
            CloseButtonText = "关闭",
            XamlRoot = XamlRoot
        };
        if (await dlg.ShowAsync() == ContentDialogResult.Primary && list.SelectedIndex >= 0 && list.SelectedIndex < scopes.Count)
        {
            _coordinator.Database.DeleteLibraryScope(scopes[list.SelectedIndex].ScopeId);
            await LoadCinemaAsync();
        }
    }

    private async void ScrapeAll_Click(object sender, RoutedEventArgs e)
    {
        var site = _coordinator.SelectedSite;
        if (site is null) return;
        var scopes = _coordinator.Database.ListLibraryScopes().Where(s => s.SiteId == site.Id && s.Kind is "movie" or "tv" or "anime" or "video_personal").ToList();
        if (scopes.Count == 0) { _coordinator.PostInfo("请先点击「+ 添加媒体目录」选中要刮削的电影/电视剧/番剧目录"); return; }
        await RunScrapeScopesAsync(scopes);
    }

    private async Task RunScrapeScopesAsync(IEnumerable<MetadataDatabase.LibraryScopeRow> scopes)
    {
        var site = _coordinator.SelectedSite;
        var client = site is null ? null : _coordinator.GetClient(site.Id);
        if (site is null || client is null) return;

        ScrapeProgressText.Visibility = Visibility.Visible;
        int total = 0;
        var progress = new Progress<string>(msg => ScrapeProgressText.Text = msg);
        try
        {
            foreach (var s in scopes)
                total += await MediaScraperService.Shared.ScrapeScopeAsync(_coordinator.Database, site.Id, client, s, progress);
            var diag = MediaScraperService.Shared.LastScrapeDiagnostic;
            if (total == 0 && !string.IsNullOrWhiteSpace(diag))
                _coordinator.PostError($"媒体刮削未命中（更新 0 项）：{diag}");
            else if (!string.IsNullOrWhiteSpace(diag))
                _coordinator.PostInfo($"媒体刮削完成，共更新 {total} 部条目（提示：{diag}）");
            else
                _coordinator.PostInfo($"媒体刮削完成，共更新 {total} 部条目（已复用现有索引与 NFO）");
        }
        catch (Exception ex) { _coordinator.PostError($"刮削失败：{ex.Message}"); }
        finally
        {
            ScrapeProgressText.Visibility = Visibility.Collapsed;
            await LoadCinemaAsync();
        }
    }

    private async void ScraperSettings_Click(object sender, RoutedEventArgs e)
    {
        var cur = MediaScraperService.Shared.Settings;
        var keyBox = new TextBox { Header = "TMDB API Key (v3) 或 Read Access Token (v4 均自动识别；番剧 Bangumi 免 Key)", Text = cur.TmdbApiKey };
        var apiBox = new TextBox { Header = "TMDB API 地址（国内直连超时可填反代，如 https://api.tmdb.org/3 或自建反代）", Text = cur.TmdbApiBaseUrl };
        var imgBox = new TextBox { Header = "TMDB 海报图片地址（可填反代）", Text = cur.TmdbImageBaseUrl };
        var bgmBox = new TextBox { Header = "Bangumi API 地址", Text = cur.BangumiApiBaseUrl };
        var wbCheck = new CheckBox { Content = "默认刮削后直接写回 .nfo 与海报到网盘同目录", IsChecked = cur.DefaultWritebackToCloud };
        var p = new StackPanel { Spacing = 8 };
        foreach (UIElement el in new UIElement[] { keyBox, apiBox, imgBox, bgmBox, wbCheck }) p.Children.Add(el);
        var dlg = new ContentDialog { Title = "TMDB / Bangumi 刮削设置", Content = p, PrimaryButtonText = "保存并测试 TMDB 连接", CloseButtonText = "取消", XamlRoot = XamlRoot };
        if (await dlg.ShowAsync() == ContentDialogResult.Primary)
        {
            var next = new MediaScraperSettings
            {
                TmdbApiKey = keyBox.Text.Trim(),
                TmdbApiBaseUrl = string.IsNullOrWhiteSpace(apiBox.Text) ? "https://api.themoviedb.org/3" : apiBox.Text.Trim(),
                TmdbImageBaseUrl = string.IsNullOrWhiteSpace(imgBox.Text) ? "https://image.tmdb.org/t/p/w500" : imgBox.Text.Trim(),
                BangumiApiBaseUrl = string.IsNullOrWhiteSpace(bgmBox.Text) ? "https://api.bgm.tv" : bgmBox.Text.Trim(),
                DefaultWritebackToCloud = wbCheck.IsChecked == true
            };
            MediaScraperService.Shared.SaveSettings(next);
            if (!string.IsNullOrWhiteSpace(next.TmdbApiKey))
            {
                var (ok, msg) = await MediaScraperService.Shared.TestTmdbConnectionAsync(next);
                if (ok) _coordinator.PostInfo($"已保存刮削设置 · {msg}");
                else _coordinator.PostError($"已保存设置，但 {msg}");
            }
            else
            {
                _coordinator.PostInfo("已保存 TMDB / Bangumi 刮削设置");
            }
        }
    }
}
