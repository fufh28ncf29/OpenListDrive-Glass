using System.Collections.ObjectModel;
using System.ComponentModel;
using System.Diagnostics;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media.Imaging;
using OpenListDrive.App.Services;
using OpenListDrive.App.State;
using OpenListDrive.App.Views.Dialogs;
using OpenListDrive.Core.Interop;
using OpenListDrive.Core.Media;
using OpenListDrive.Core.Models;
using OpenListDrive.SDK;
using OpenListDrive.SDK.LanStash;
using Windows.System;

namespace OpenListDrive.App.Views;

public sealed record Aria2TaskRowVm(OpenListOfflineTaskItem Raw)
{
    public string Id => Raw.Id;
    public string Name => string.IsNullOrWhiteSpace(Raw.Name) ? Raw.Id : Raw.Name;
    public string StageLabel => Raw.StageLabel;
    public string ProgressText => $"{Raw.Progress:0.0}%";
    public string Error => Raw.Error;
    public bool IsTransferStage => Raw.IsTransferStage;
}

public sealed record QbTorrentRowVm(QbTorrentItem Raw)
{
    public string Hash => Raw.Hash;
    public string Name => Raw.Name;
    public string StageLabel => Raw.StageLabel;
    public string MetaText => $"{Raw.Progress:0.0}% · {UiHelpers.FormatBytes(Raw.Size)}{(string.IsNullOrWhiteSpace(Raw.Category) ? "" : $" · 分类：{Raw.Category}")}";
    public string SpeedRatioText => $"↓ {UiHelpers.FormatSpeed(Raw.DlSpeed)}  ↑ {UiHelpers.FormatSpeed(Raw.UpSpeed)}  分享率 {Raw.Ratio:0.00}";
}

public sealed record DockerImageRowVm(DsmDockerImage Raw)
{
    public string Title => string.IsNullOrWhiteSpace(Raw.Repository) ? Raw.Id : $"{Raw.Repository}:{(string.IsNullOrWhiteSpace(Raw.TagsDisplay) ? "latest" : Raw.TagsDisplay)}";
    public string Subtitle => $"{Raw.Id}{(Raw.Upgradable ? " · ⬆ 有新版本可更新" : "")}";
    public string SizeDisplay => UiHelpers.FormatBytes(Raw.SizeBytes);
}

public sealed record DockerNetworkRowVm(DsmDockerNetwork Raw)
{
    public string Title => $"{Raw.Name} ({Raw.Driver})";
    public string Subtitle => $"Subnet: {(string.IsNullOrWhiteSpace(Raw.Subnet) ? "—" : Raw.Subnet)}  ·  Gateway: {(string.IsNullOrWhiteSpace(Raw.Gateway) ? "—" : Raw.Gateway)}";
}

public sealed class FsTileVm : INotifyPropertyChanged
{
    public DsmFileItem Raw { get; }
    public string DisplayName { get; }
    public string Path => Raw.Path;
    public bool IsVideo { get; }
    public bool IsImage { get; }
    public string? MatchedPosterPath { get; }
    public IReadOnlyList<string> SiblingSubtitlePaths { get; }
    public string Glyph => Raw.IsDir ? "\uE8B7" : IsVideo ? "\uE714" : IsImage ? "\uEB9F" : "\uE8A5";
    public string SizeDisplay => Raw.IsDir ? "文件夹" : UiHelpers.FormatBytes(Raw.Size);
    public string TypeBadge => IsVideo ? "视频" : IsImage ? "图片" : "";
    public Visibility BadgeVisibility => (IsVideo || IsImage) ? Visibility.Visible : Visibility.Collapsed;
    public Visibility DownloadBtnVisibility => Raw.IsDir ? Visibility.Collapsed : Visibility.Visible;
    public Visibility FileActionVisibility => Raw.Path.Count(c => c == '/') > 1 ? Visibility.Visible : Visibility.Collapsed;

    private BitmapImage? _thumbnail;
    public BitmapImage? Thumbnail
    {
        get => _thumbnail;
        set
        {
            _thumbnail = value;
            PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(nameof(Thumbnail)));
            PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(nameof(FallbackIconVisibility)));
            PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(nameof(FolderPlaceholderVisibility)));
            PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(nameof(FilePlaceholderVisibility)));
            PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(nameof(ThumbnailVisibility)));
        }
    }

    public Visibility FallbackIconVisibility => _thumbnail is null ? Visibility.Visible : Visibility.Collapsed;
    public Visibility FolderPlaceholderVisibility => (_thumbnail is null && Raw.IsDir) ? Visibility.Visible : Visibility.Collapsed;
    public Visibility FilePlaceholderVisibility => (_thumbnail is null && !Raw.IsDir) ? Visibility.Visible : Visibility.Collapsed;
    public Visibility ThumbnailVisibility => _thumbnail is not null ? Visibility.Visible : Visibility.Collapsed;
    public event PropertyChangedEventHandler? PropertyChanged;

    public FsTileVm(DsmFileItem raw, string? displayTitle = null, string? matchedPosterPath = null, IReadOnlyList<string>? siblingSubs = null)
    {
        Raw = raw;
        DisplayName = string.IsNullOrWhiteSpace(displayTitle) ? raw.Name : displayTitle;
        IsVideo = !raw.IsDir && MediaSidecarMatcher.IsVideoFileName(raw.Name);
        IsImage = !raw.IsDir && MediaSidecarMatcher.IsPosterImageFileName(raw.Name);
        MatchedPosterPath = matchedPosterPath;
        SiblingSubtitlePaths = siblingSubs ?? Array.Empty<string>();
    }
}

public sealed class SynoPersonVm : INotifyPropertyChanged
{
    public DsmPhotoPerson Raw { get; }
    public string DisplayName => string.IsNullOrWhiteSpace(Raw.Name) ? $"未命名人物 #{Raw.Id}" : Raw.Name;
    public string CountText => $"{Raw.ItemCount} 张照片";

    private BitmapImage? _avatar;
    public BitmapImage? Avatar
    {
        get => _avatar;
        set { _avatar = value; PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(nameof(Avatar))); }
    }
    public event PropertyChangedEventHandler? PropertyChanged;
    public SynoPersonVm(DsmPhotoPerson raw) => Raw = raw;
}

public sealed class SynoCategoryVm : INotifyPropertyChanged
{
    public string Kind { get; } // "album" | "place" | "concept"
    public int Id { get; }
    public string Title { get; }
    public string Subtitle { get; }
    public string Glyph => Kind == "album" ? "\uE8B7" : Kind == "place" ? "\uE707" : "\uE8EC";
    public DsmPhotoAlbum? RawAlbum { get; }

    private BitmapImage? _cover;
    public BitmapImage? Cover
    {
        get => _cover;
        set { _cover = value; PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(nameof(Cover))); }
    }
    public event PropertyChangedEventHandler? PropertyChanged;
    public SynoCategoryVm(string kind, int id, string title, string subtitle, DsmPhotoAlbum? album = null)
    {
        Kind = kind; Id = id; Title = title; Subtitle = subtitle; RawAlbum = album;
    }
}

public sealed class SynoPhotoTileVm : INotifyPropertyChanged
{
    public DsmPhotoItem Raw { get; }
    public bool IsVideo => string.Equals(Raw.Type, "video", StringComparison.OrdinalIgnoreCase);
    public string PlaceholderGlyph => IsVideo ? "\uE714" : "\uE91B";
    public Visibility VideoBadgeVisibility => IsVideo ? Visibility.Visible : Visibility.Collapsed;
    public string DateCaption => Raw.TimeUnix > 0
        ? DateTimeOffset.FromUnixTimeSeconds(Raw.TimeUnix).ToLocalTime().ToString("yyyy-MM-dd")
        : Raw.Filename;
    public string DateTag { get; set; } = "";
    public Visibility DateVisibility => string.IsNullOrEmpty(DateTag) ? Visibility.Collapsed : Visibility.Visible;

    public double TileWidth { get; private set; } = 176;
    public double TileHeight { get; private set; } = 176;
    private double? _measuredAspect;

    public double Aspect
    {
        get
        {
            if (_thumbnail is { PixelWidth: > 0, PixelHeight: > 0 } bmp)
                _measuredAspect = (double)bmp.PixelWidth / bmp.PixelHeight;
            var ratio = _measuredAspect ?? (Raw.Width > 0 && Raw.Height > 0
                ? (double)Raw.Width / Raw.Height
                : 1.0);
            return Math.Clamp(ratio, 0.42, 2.5);
        }
    }

    public void Resize(double width, double height)
    {
        if (Math.Abs(TileWidth - width) > 0.2) { TileWidth = width; PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(nameof(TileWidth))); }
        if (Math.Abs(TileHeight - height) > 0.2) { TileHeight = height; PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(nameof(TileHeight))); }
    }

    private BitmapImage? _thumbnail;
    public BitmapImage? Thumbnail
    {
        get => _thumbnail;
        set { _thumbnail = value; PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(nameof(Thumbnail))); }
    }
    public event PropertyChangedEventHandler? PropertyChanged;
    public SynoPhotoTileVm(DsmPhotoItem raw, string dateTag = "") { Raw = raw; DateTag = dateTag; }
}

public sealed class SynoPhotoRow(SynoPhotoTileVm[] tiles, int rowIndex, int startItemIndex, string groupKey)
{
    public SynoPhotoTileVm[] Tiles { get; } = tiles;
    public int RowIndex { get; set; } = rowIndex;
    public int StartItemIndex { get; } = startItemIndex;
    public string GroupKey { get; } = groupKey;

    public void ApplyJustifiedSizes(double height, double[] widths)
    {
        for (int i = 0; i < Tiles.Length && i < widths.Length; i++)
            Tiles[i].Resize(widths[i], height);
    }

    public void Relayout(double width, int density)
    {
        double available = Math.Max(1, width - (Tiles.Length - 1) * 3);
        double height = available / Math.Max(0.1, Tiles.Sum(t => t.Aspect));
        if (Tiles.Length < density) height = Math.Min(height, 1.28 * width / Math.Max(1, density));
        double x = 0;
        foreach (var tile in Tiles)
        {
            double next = x + height * tile.Aspect;
            tile.Resize(Math.Max(1, Math.Floor(next) - Math.Floor(x)), Math.Max(1, Math.Floor(height)));
            x = next;
        }
    }
}

public sealed partial class DevicesPage : Page
{
    private readonly AppCoordinator _coordinator = App.Coordinator;
    private readonly NasSessionHub _hub = NasSessionHub.Shared;
    private NasMultiServiceClient NasClient => _hub.NasClient;
    private LanStashDsmClient DsmClient => _hub.DsmClient;

    private List<NasDeviceConfig> _devices = new();
    private NasDeviceConfig? _activeDevice;
    private string _activeSection = "aria2";
    private string _dockerSubTab = "containers";

    // File Station state
    private string _fsCurrentPath = "";
    private List<DsmFileItem> _fsRawItems = new();
    private List<FsTileVm> _fsVisibleTiles = new();
    private CancellationTokenSource? _fsThumbCts;

    // Synology Photos state (Unified 时光相册 Grouped Timeline + True Incremental Infinite Scroll + AI people/places/concepts/albums)
    private string _photoMode = "timeline"; // timeline | people | places | concepts | albums
    private int? _photoFilterAlbumId;
    private int? _photoFilterPersonId;
    private int? _photoFilterPlaceId;
    private int? _photoFilterConceptId;
    private string _photoFilterLabel = "";
    private TimelineGranularity _synoGranularity = TimelineGranularity.Day;
    private readonly List<SynoPhotoTileVm> _photoTiles = new();
    private readonly ObservableCollection<object> _synoTimelineItems = new();
    private readonly List<int> _synoItemToTimelineIndex = new();
    private int _synoTotalRowCount;
    private double _photoAlbumWidth = 960;
    private int _photoDensity = 5;
    private int _photoNextOffset;
    private bool _photoHasMore;
    private bool _photoIsLoadingMore;
    private CancellationTokenSource? _photoThumbCts;
    private readonly Dictionary<DependencyObject, CancellationTokenSource> _realizedPhotoRows = new();
    private readonly SemaphoreSlim _photoThumbSlots = new(4, 4);
    private bool _isGalleryDialogOpen;
    private double _synoDateRatio;
    private bool _synoDraggingDate;
    private ScrollViewer? _synoDateScroll;
    private DispatcherTimer? _synoDatePillHideTimer;

    public DevicesPage()
    {
        InitializeComponent();
        SynoPhotosList.ItemsSource = _synoTimelineItems;
        _synoDatePillHideTimer = new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(1400) };
        _synoDatePillHideTimer.Tick += (_, _) =>
        {
            _synoDatePillHideTimer?.Stop();
            if (!_synoDraggingDate && SynoDatePill is not null) SynoDatePill.Visibility = Visibility.Collapsed;
        };
        Loaded += (_, _) => ReloadDevicesAndAutoConnect();
        Unloaded += (_, _) =>
        {
            _synoDatePillHideTimer?.Stop();
            if (_synoDateScroll is not null) _synoDateScroll.ViewChanged -= SynoDateScrolled;
            _fsThumbCts?.Cancel();
            _photoThumbCts?.Cancel();
            ClearRealizedPhotoRows();
        };
    }

    private void ReloadDevicesAndAutoConnect()
    {
        _devices = NasDeviceStore.Shared.Devices.ToList();
        if (_devices.Count == 0)
        {
            var remoteSite = _coordinator.Sites.FirstOrDefault(s => s.Kind != SiteKind.LocalOpenList);
            var initial = new NasDeviceConfig
            {
                Name = "家庭群晖 NAS",
                LinkedOpenListSiteId = remoteSite?.Id,
                OpenListLanUrl = remoteSite?.BaseUrl ?? ""
            };
            NasDeviceStore.Shared.Upsert(initial);
            _devices = NasDeviceStore.Shared.Devices.ToList();
        }
        DeviceCombo.ItemsSource = _devices.Select(d => d.Name).ToList();
        DeviceCombo.SelectedIndex = 0;
        _activeDevice = _devices[0];

        var siteNames = _coordinator.Sites.Select(s => $"{s.Name} ({(s.Kind == SiteKind.LocalOpenList ? "本机" : "远程 NAS")})").ToList();
        Aria2SiteCombo.ItemsSource = siteNames;
        var preferredIdx = _coordinator.Sites.FindIndex(s => s.Id == _activeDevice.LinkedOpenListSiteId);
        if (preferredIdx < 0) preferredIdx = _coordinator.Sites.FindIndex(s => s.Kind != SiteKind.LocalOpenList);
        if (preferredIdx < 0 && _coordinator.Sites.Count > 0) preferredIdx = 0;
        if (preferredIdx >= 0) Aria2SiteCombo.SelectedIndex = preferredIdx;

        UpdateAria2Preview();
        _ = AutoWarmAllNasConnectionsAsync();
    }

    private async Task AutoWarmAllNasConnectionsAsync()
    {
        if (_activeDevice is null) return;
        _ = ProbeActiveDeviceRoutesAsync();
        // Auto-connect DSM & qBittorrent silently in background so sessions stay persistently warm!
        _ = Task.Run(async () =>
        {
            var (dsmOk, _, dsmMsg) = await _hub.EnsureDsmConnectedAsync(_activeDevice);
            DispatcherQueue.TryEnqueue(() =>
            {
                DsmLiveBadge.Text = dsmOk ? $"DSM 在线 ({DsmClient.Session?.RouteNote})" : "DSM 未连接";
                DsmStatusText.Text = dsmMsg;
            });
        });
        _ = Task.Run(async () =>
        {
            var (_, _, qbMsg) = await _hub.EnsureQbConnectedAsync(_activeDevice);
            DispatcherQueue.TryEnqueue(() => QbVersionText.Text = qbMsg);
        });
        await Task.CompletedTask;
    }

    private void DeviceCombo_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (DeviceCombo.SelectedIndex >= 0 && DeviceCombo.SelectedIndex < _devices.Count)
        {
            _activeDevice = _devices[DeviceCombo.SelectedIndex];
            _ = AutoWarmAllNasConnectionsAsync();
        }
    }

    private void SwitchSection_Click(object sender, RoutedEventArgs e)
    {
        var tag = (sender as FrameworkElement)?.Tag as string ?? "aria2";
        _activeSection = tag;
        bool isFullHeightPanel = tag is "filestation" or "synophotos";
        StandardModulesScroller.Visibility = isFullHeightPanel ? Visibility.Collapsed : Visibility.Visible;
        Aria2Panel.Visibility = tag == "aria2" ? Visibility.Visible : Visibility.Collapsed;
        QbPanel.Visibility = tag == "qb" ? Visibility.Visible : Visibility.Collapsed;
        DsmPanel.Visibility = tag == "dsm" ? Visibility.Visible : Visibility.Collapsed;
        DockerPanel.Visibility = tag == "docker" ? Visibility.Visible : Visibility.Collapsed;
        FileStationPanel.Visibility = tag == "filestation" ? Visibility.Visible : Visibility.Collapsed;
        SynoPhotosPanel.Visibility = tag == "synophotos" ? Visibility.Visible : Visibility.Collapsed;
        TailscalePanel.Visibility = tag == "tailscale" ? Visibility.Visible : Visibility.Collapsed;

        // Auto-load immediately when switching tabs — zero manual "Click Login" friction!
        if (tag == "qb") _ = RefreshQbAsync();
        else if (tag == "dsm") _ = RefreshDsmOverviewAsync(forceReconnect: false);
        else if (tag == "docker") _ = RefreshDockerAsync();
        else if (tag == "filestation") _ = RefreshFileStationAsync();
        else if (tag == "synophotos") _ = LoadSynoPhotosViewAsync();
        else if (tag == "tailscale") _ = RefreshTailscaleAsync();
    }

    private async void ProbeRoutes_Click(object sender, RoutedEventArgs e)
    {
        if (_activeDevice is null) return;
        _hub.InvalidateForDevice(_activeDevice.DeviceId);
        await ProbeActiveDeviceRoutesAsync();
        await AutoWarmAllNasConnectionsAsync();
    }

    private async Task ProbeActiveDeviceRoutesAsync()
    {
        if (_activeDevice is null) return;
        RouteStatusBadge.Text = "探测局域网 / Tailscale…";
        var openlistEps = NasDeviceStore.BuildEndpoints("ol", _activeDevice.OpenListLanUrl, _activeDevice.OpenListTailscaleUrl, _activeDevice.OpenListPublicUrl);
        if (openlistEps.Count > 0)
        {
            var r = await NasClient.ProbeBestEndpointAsync(openlistEps, "/api/public/settings");
            RouteStatusBadge.Text = $"{r.RouteLabel} · {(r.IsVerified ? $"{r.LatencyMs}ms" : "离线")}";
        }
        else
        {
            RouteStatusBadge.Text = "已就绪";
        }
    }

    private async void EditDevice_Click(object sender, RoutedEventArgs e)
    {
        if (_activeDevice is null) return;
        var nameBox = new TextBox { Header = "NAS 设备名称", Text = _activeDevice.Name };
        var olLanBox = new TextBox { Header = "OpenList 局域网地址", Text = _activeDevice.OpenListLanUrl, PlaceholderText = "http://192.168.0.2:5244" };
        var olTsBox = new TextBox { Header = "OpenList Tailscale 地址", Text = _activeDevice.OpenListTailscaleUrl, PlaceholderText = "http://100.x.y.z:5244" };
        var olPubBox = new TextBox { Header = "OpenList 公网 HTTPS（可选）", Text = _activeDevice.OpenListPublicUrl, PlaceholderText = "https://nas.example.com" };

        var qbLanBox = new TextBox { Header = "qBittorrent 局域网地址（支持无密码免密直连）", Text = _activeDevice.QbLanUrl, PlaceholderText = "http://192.168.0.2:8080" };
        var qbTsBox = new TextBox { Header = "qBittorrent Tailscale 地址", Text = _activeDevice.QbTailscaleUrl, PlaceholderText = "http://100.x.y.z:8080" };
        var qbUserBox = new TextBox { Header = "qBittorrent 用户名（局域网免密可留空）", Text = _activeDevice.QbUsername };
        var qbPassBox = new PasswordBox { Header = "qBittorrent 密码（局域网免密可留空）", Password = NasDeviceStore.UnprotectSecret(_activeDevice.QbPasswordProtected) };

        var dsmLanBox = new TextBox { Header = "群晖 DSM 局域网地址", Text = _activeDevice.DsmLanUrl, PlaceholderText = "http://192.168.0.2:5000 或 https://...:5001" };
        var dsmTsBox = new TextBox { Header = "群晖 DSM Tailscale 地址", Text = _activeDevice.DsmTailscaleUrl };
        var dsmQcBox = new TextBox { Header = "群晖 QuickConnect ID（可选）", Text = _activeDevice.DsmQuickConnectId, PlaceholderText = "例如 mynas" };
        var dsmUserBox = new TextBox { Header = "DSM 用户名", Text = _activeDevice.DsmUsername };
        var dsmPassBox = new PasswordBox { Header = "DSM 密码（DPAPI 加密）", Password = NasDeviceStore.UnprotectSecret(_activeDevice.DsmPasswordProtected) };

        var tsNetBox = new TextBox { Header = "Tailscale Tailnet（默认 -）", Text = _activeDevice.TailscaleTailnet };
        var tsTokBox = new PasswordBox { Header = "Tailscale 只读 API Token（可选）", Password = NasDeviceStore.UnprotectSecret(_activeDevice.TailscaleApiTokenProtected) };

        var form = new StackPanel { Spacing = 8 };
        foreach (UIElement el in new UIElement[] { nameBox, olLanBox, olTsBox, olPubBox, qbLanBox, qbTsBox, qbUserBox, qbPassBox, dsmLanBox, dsmTsBox, dsmQcBox, dsmUserBox, dsmPassBox, tsNetBox, tsTokBox })
            form.Children.Add(el);

        var dialog = new ContentDialog
        {
            Title = "配置家庭 NAS 多服务实例",
            Content = new ScrollViewer { Content = form, MaxHeight = 520, Padding = new Thickness(0, 0, 12, 0) },
            PrimaryButtonText = "保存并自动连接",
            CloseButtonText = "取消",
            XamlRoot = XamlRoot
        };

        if (await dialog.ShowAsync() != ContentDialogResult.Primary) return;

        _activeDevice.Name = string.IsNullOrWhiteSpace(nameBox.Text) ? "家庭群晖 NAS" : nameBox.Text.Trim();
        _activeDevice.OpenListLanUrl = olLanBox.Text.Trim();
        _activeDevice.OpenListTailscaleUrl = olTsBox.Text.Trim();
        _activeDevice.OpenListPublicUrl = olPubBox.Text.Trim();
        _activeDevice.QbLanUrl = qbLanBox.Text.Trim();
        _activeDevice.QbTailscaleUrl = qbTsBox.Text.Trim();
        _activeDevice.QbUsername = qbUserBox.Text.Trim();
        _activeDevice.QbPasswordProtected = NasDeviceStore.ProtectSecret(qbPassBox.Password);
        _activeDevice.DsmLanUrl = dsmLanBox.Text.Trim();
        _activeDevice.DsmTailscaleUrl = dsmTsBox.Text.Trim();
        _activeDevice.DsmQuickConnectId = dsmQcBox.Text.Trim();
        _activeDevice.DsmUsername = dsmUserBox.Text.Trim();
        _activeDevice.DsmPasswordProtected = NasDeviceStore.ProtectSecret(dsmPassBox.Password);
        _activeDevice.TailscaleTailnet = string.IsNullOrWhiteSpace(tsNetBox.Text) ? "-" : tsNetBox.Text.Trim();
        _activeDevice.TailscaleApiTokenProtected = NasDeviceStore.ProtectSecret(tsTokBox.Password);

        NasDeviceStore.Shared.Upsert(_activeDevice);
        _hub.InvalidateForDevice(_activeDevice.DeviceId);
        _coordinator.PostInfo($"已保存 NAS「{_activeDevice.Name}」配置，正在后台自动建立长连接");
        ReloadDevicesAndAutoConnect();
    }

    // MARK: - 1. Remote OpenList Aria2 Offline Download

    private SiteProfile? GetSelectedAria2Site()
    {
        var idx = Aria2SiteCombo.SelectedIndex;
        return idx >= 0 && idx < _coordinator.Sites.Count ? _coordinator.Sites[idx] : _coordinator.SelectedSite;
    }

    private void Aria2SiteCombo_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        UpdateAria2Preview();
        _ = LoadAria2ToolsAndTasksAsync();
    }

    private void UpdateAria2Preview()
    {
        var site = GetSelectedAria2Site();
        if (site is null) { Aria2PreviewText.Text = "请先在设置中添远程 NAS OpenList 站点"; return; }
        var tool = Aria2ToolCombo.SelectedItem as string ?? "aria2";
        var path = string.IsNullOrWhiteSpace(Aria2TargetPathBox.Text) ? "/" : Aria2TargetPathBox.Text.Trim();
        Aria2PreviewText.Text = $"执行站点：{site.Name} ({site.BaseUrl}) → 引擎：{tool} → 目标：{path}";
    }

    private async Task LoadAria2ToolsAndTasksAsync()
    {
        var site = GetSelectedAria2Site();
        if (site is null) return;
        var client = _coordinator.GetClient(site.Id);
        var token = client?.CurrentToken;
        try
        {
            var tools = await NasClient.FetchOfflineDownloadToolsAsync(site.BaseUrl, token, Aria2TargetPathBox.Text);
            if (tools.Count > 0)
            {
                Aria2ToolCombo.ItemsSource = tools;
                var ariaIdx = tools.ToList().FindIndex(t => t.Contains("aria2", StringComparison.OrdinalIgnoreCase));
                Aria2ToolCombo.SelectedIndex = ariaIdx >= 0 ? ariaIdx : 0;
            }
            else
            {
                Aria2ToolCombo.ItemsSource = new[] { "aria2", "SimpleHttp" };
                Aria2ToolCombo.SelectedIndex = 0;
            }
            UpdateAria2Preview();
            var tasks = await NasClient.FetchOfflineTasksAsync(site.BaseUrl, token);
            Aria2TasksList.ItemsSource = tasks.Select(t => new Aria2TaskRowVm(t)).ToList();
        }
        catch (Exception ex) { Aria2StatusText.Text = $"读取远程离线状态失败：{ex.Message}"; }
    }

    private async void PickAria2RemoteFolder_Click(object sender, RoutedEventArgs e)
    {
        var site = GetSelectedAria2Site();
        var client = site is null ? null : _coordinator.GetClient(site.Id);
        if (client is null) { _coordinator.PostError("请先连接所选站点"); return; }
        var picker = new RemoteFolderPickerDialog(client, Aria2TargetPathBox.Text) { XamlRoot = XamlRoot };
        if (await picker.ShowAsync() == ContentDialogResult.Primary && !string.IsNullOrWhiteSpace(picker.SelectedPath))
        {
            Aria2TargetPathBox.Text = picker.SelectedPath;
            UpdateAria2Preview();
        }
    }

    private async void RefreshAria2Tasks_Click(object sender, RoutedEventArgs e) => await LoadAria2ToolsAndTasksAsync();

    private async void SubmitAria2_Click(object sender, RoutedEventArgs e)
    {
        var site = GetSelectedAria2Site();
        if (site is null) { _coordinator.PostError("请先选择执行站点"); return; }
        var urls = Aria2UrlsBox.Text.Split(new[] { '\r', '\n' }, StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries);
        var tool = Aria2ToolCombo.SelectedItem as string ?? "aria2";
        var token = _coordinator.GetClient(site.Id)?.CurrentToken;
        Aria2StatusText.Text = "正在向远程 NAS OpenList 提交离线任务…";
        var (accepted, _, _, msg) = await NasClient.SubmitOfflineDownloadAsync(site.Id.ToString("N"), site.BaseUrl, token, Aria2TargetPathBox.Text, urls, tool);
        Aria2StatusText.Text = msg;
        if (accepted) { Aria2UrlsBox.Text = ""; _coordinator.PostInfo(msg); await LoadAria2ToolsAndTasksAsync(); }
        else _coordinator.PostError(msg);
    }

    private async void RetryAria2Task_Click(object sender, RoutedEventArgs e)
    {
        if ((sender as FrameworkElement)?.Tag is not Aria2TaskRowVm vm || GetSelectedAria2Site() is not { } site) return;
        await NasClient.OperateOfflineTaskAsync(site.BaseUrl, _coordinator.GetClient(site.Id)?.CurrentToken, vm.IsTransferStage, "retry", vm.Id);
        await LoadAria2ToolsAndTasksAsync();
    }

    private async void DeleteAria2Task_Click(object sender, RoutedEventArgs e)
    {
        if ((sender as FrameworkElement)?.Tag is not Aria2TaskRowVm vm || GetSelectedAria2Site() is not { } site) return;
        await NasClient.OperateOfflineTaskAsync(site.BaseUrl, _coordinator.GetClient(site.Id)?.CurrentToken, vm.IsTransferStage, "delete", vm.Id);
        await LoadAria2ToolsAndTasksAsync();
    }

    // MARK: - 2. qBittorrent (Auto-Connect + LAN No-Password Bypass)

    private async void RefreshQb_Click(object sender, RoutedEventArgs e) => await RefreshQbAsync(forceReconnect: true);

    private async Task RefreshQbAsync(bool forceReconnect = false)
    {
        if (_activeDevice is null) return;
        var (ok, baseUrl, status) = await _hub.EnsureQbConnectedAsync(_activeDevice, forceReconnect);
        QbVersionText.Text = status;
        if (!ok) return;
        try
        {
            var torrents = await NasClient.FetchQbTorrentsAsync(baseUrl);
            QbTorrentsList.ItemsSource = torrents.Select(t => new QbTorrentRowVm(t)).ToList();
        }
        catch (Exception ex) { QbVersionText.Text = $"读取任务列表失败：{ex.Message}"; }
    }

    private async void AddQbMagnet_Click(object sender, RoutedEventArgs e)
    {
        if (_activeDevice is null || string.IsNullOrWhiteSpace(QbMagnetBox.Text)) return;
        var (ok, baseUrl, _) = await _hub.EnsureQbConnectedAsync(_activeDevice);
        if (!ok) { _coordinator.PostError(_hub.ActiveQbStatus); return; }
        if (await NasClient.AddQbMagnetOrUrlsAsync(baseUrl, QbMagnetBox.Text.Trim(), QbCategoryBox.Text.Trim()))
        {
            QbMagnetBox.Text = "";
            _coordinator.PostInfo("已提交磁力/直链到 NAS qBittorrent");
            await RefreshQbAsync();
        }
        else _coordinator.PostError("提交到 qBittorrent 失败");
    }

    private async void AddQbTorrentFile_Click(object sender, RoutedEventArgs e)
    {
        if (_activeDevice is null) return;
        var (ok, baseUrl, _) = await _hub.EnsureQbConnectedAsync(_activeDevice);
        if (!ok) { _coordinator.PostError(_hub.ActiveQbStatus); return; }
        var picker = new Windows.Storage.Pickers.FileOpenPicker();
        picker.FileTypeFilter.Add(".torrent");
        WinRT.Interop.InitializeWithWindow.Initialize(picker, WinRT.Interop.WindowNative.GetWindowHandle(App.MainAppWindow!));
        var file = await picker.PickSingleFileAsync();
        if (file is null) return;
        if (await NasClient.AddQbTorrentFileAsync(baseUrl, file.Path, QbCategoryBox.Text.Trim()))
        {
            _coordinator.PostInfo($"已上传种子「{file.Name}」到 NAS qBittorrent");
            await RefreshQbAsync();
        }
        else _coordinator.PostError("上传 .torrent 失败");
    }

    private async void PauseQb_Click(object sender, RoutedEventArgs e)
    {
        if ((sender as FrameworkElement)?.Tag is not string hash || string.IsNullOrWhiteSpace(_hub.ActiveQbBaseUrl)) return;
        await NasClient.PauseQbTorrentsAsync(_hub.ActiveQbBaseUrl, new[] { hash });
        await RefreshQbAsync();
    }

    private async void ResumeQb_Click(object sender, RoutedEventArgs e)
    {
        if ((sender as FrameworkElement)?.Tag is not string hash || string.IsNullOrWhiteSpace(_hub.ActiveQbBaseUrl)) return;
        await NasClient.ResumeQbTorrentsAsync(_hub.ActiveQbBaseUrl, new[] { hash });
        await RefreshQbAsync();
    }

    private async void RemoveQb_Click(object sender, RoutedEventArgs e)
    {
        if ((sender as FrameworkElement)?.Tag is not QbTorrentRowVm vm || string.IsNullOrWhiteSpace(_hub.ActiveQbBaseUrl)) return;
        var delCheck = new CheckBox { Content = "同时删除 NAS 磁盘上的本地数据（危险操作，默认不勾选）", IsChecked = false };
        var panel = new StackPanel { Spacing = 10 };
        panel.Children.Add(new TextBlock { Text = $"确认从「{_activeDevice?.Name}」的 qBittorrent 移除「{vm.Name}」？", TextWrapping = TextWrapping.Wrap });
        panel.Children.Add(delCheck);
        var dlg = new ContentDialog { Title = "移除 BT 任务", Content = panel, PrimaryButtonText = "确认移除", CloseButtonText = "取消", XamlRoot = XamlRoot };
        if (await dlg.ShowAsync() != ContentDialogResult.Primary) return;
        bool deleteFiles = delCheck.IsChecked == true;
        await NasClient.DeleteQbTorrentsAsync(_hub.ActiveQbBaseUrl, new[] { vm.Hash }, deleteFiles, explicitlyConfirmed: deleteFiles);
        await RefreshQbAsync();
    }

    private void OpenQbWebUi_Click(object sender, RoutedEventArgs e)
    {
        var url = !string.IsNullOrWhiteSpace(_hub.ActiveQbBaseUrl)
            ? _hub.ActiveQbBaseUrl
            : NasDeviceStore.NormalizeUrl(!string.IsNullOrWhiteSpace(_activeDevice?.QbLanUrl) ? _activeDevice.QbLanUrl : _activeDevice?.QbTailscaleUrl ?? "");
        if (string.IsNullOrWhiteSpace(url)) { _coordinator.PostError("请先配置 qBittorrent 地址"); return; }
        Process.Start(new ProcessStartInfo(url) { UseShellExecute = true });
    }

    // MARK: - 3. Persistent LanStash DSM System & Storage Manager

    private async Task<bool> EnsureDsmAsync(bool forceReconnect = false)
    {
        if (_activeDevice is null) return false;
        var (ok, otpReq, msg) = await _hub.EnsureDsmConnectedAsync(_activeDevice, DsmOtpBox.Text, forceReconnect);
        DsmStatusText.Text = msg;
        DsmLiveBadge.Text = ok ? $"DSM 在线 ({DsmClient.Session?.RouteNote})" : (otpReq ? "DSM 需 OTP" : "DSM 未连接");
        return ok;
    }

    private async void RefreshDsm_Click(object sender, RoutedEventArgs e) => await RefreshDsmOverviewAsync(forceReconnect: true);

    private async Task RefreshDsmOverviewAsync(bool forceReconnect)
    {
        if (!await EnsureDsmAsync(forceReconnect)) return;
        try
        {
            var ov = await DsmClient.FetchSystemOverviewAsync();
            DsmSystemInfoText.Text =
                $"机型：{ov.Model} · DSM {ov.FirmwareVersion}\n" +
                $"CPU：{ov.CpuDisplay} ({ov.CpuCores} 核) · 负载 {ov.CpuUsagePercent ?? 0}%\n" +
                $"内存：{ov.RamSizeMb} MB · 占用 {ov.MemoryUsagePercent ?? 0}% · 温度 {(ov.TemperatureCelsius.HasValue ? $"{ov.TemperatureCelsius}°C" : "—")}\n" +
                $"网络：↓ {UiHelpers.FormatSpeed(ov.NetworkRxBps)}  ↑ {UiHelpers.FormatSpeed(ov.NetworkTxBps)}  |  磁盘读写：R {UiHelpers.FormatSpeed(ov.DiskReadBps)} W {UiHelpers.FormatSpeed(ov.DiskWriteBps)}";
        }
        catch (Exception ex) { DsmSystemInfoText.Text = $"读取系统信息失败：{ex.Message}"; }

        try
        {
            var st = await DsmClient.FetchStorageSnapshotAsync();
            var poolLines = st.Pools.Select(p => $"存储池 {p.Name} [{p.RaidType}] · {p.Status} · {UiHelpers.FormatBytes(p.UsedBytes)} / {UiHelpers.FormatBytes(p.TotalBytes)}");
            var volLines = st.Volumes.Select(v => $"卷 {v.Id} ({v.FileSystem}{(v.IsEncrypted ? "·加密" : "")}) · {v.Status} · {UiHelpers.FormatBytes(v.UsedBytes)} / {UiHelpers.FormatBytes(v.TotalBytes)}");
            DsmStorageSummaryText.Text = string.Join("\n", poolLines.Concat(volLines));
            DsmDisksSummaryText.Text = st.Disks.Count > 0
                ? string.Join("\n", st.Disks.Select(d => $"{d.Name} ({d.Model}) · {UiHelpers.FormatBytes(d.SizeBytes)} · SMART={d.SmartStatus} · 温度 {(d.TemperatureCelsius.HasValue ? $"{d.TemperatureCelsius}°C" : "—")}{(d.IsSsd ? " · SSD" : "")}"))
                : "未返回硬盘明细";
        }
        catch (Exception ex) { DsmStorageSummaryText.Text = $"读取存储池失败：{ex.Message}"; }
    }

    // MARK: - 4. Full Interactive LanStash Container Manager

    private async void RefreshDocker_Click(object sender, RoutedEventArgs e) => await RefreshDockerAsync();

    private void SwitchDockerSub_Click(object sender, RoutedEventArgs e)
    {
        _dockerSubTab = (sender as FrameworkElement)?.Tag as string ?? "containers";
        DsmContainersList.Visibility = _dockerSubTab == "containers" ? Visibility.Visible : Visibility.Collapsed;
        DsmImagesList.Visibility = _dockerSubTab == "images" ? Visibility.Visible : Visibility.Collapsed;
        DockerImageToolbar.Visibility = _dockerSubTab == "images" ? Visibility.Visible : Visibility.Collapsed;
        DsmNetworksList.Visibility = _dockerSubTab == "networks" ? Visibility.Visible : Visibility.Collapsed;
        DockerNetworkToolbar.Visibility = _dockerSubTab == "networks" ? Visibility.Visible : Visibility.Collapsed;
        DsmProjectsList.Visibility = _dockerSubTab == "projects" ? Visibility.Visible : Visibility.Collapsed;
        _ = RefreshDockerAsync();
    }

    private async Task RefreshDockerAsync()
    {
        if (!await EnsureDsmAsync()) { DockerStatusText.Text = DsmStatusText.Text; return; }
        try
        {
            if (_dockerSubTab == "containers")
            {
                var items = await DsmClient.ListContainersAsync();
                DsmContainersList.ItemsSource = items;
                DockerStatusText.Text = $"已加载 {items.Count} 个容器（运行中 {items.Count(c => c.IsRunning)} 个）";
            }
            else if (_dockerSubTab == "images")
            {
                var imgs = await DsmClient.ListDockerImagesAsync();
                DsmImagesList.ItemsSource = imgs.Select(i => new DockerImageRowVm(i)).ToList();
                DockerStatusText.Text = $"已加载 {imgs.Count} 个本地镜像（支持拉取、更新与删除）";
            }
            else if (_dockerSubTab == "networks")
            {
                var nets = await DsmClient.ListDockerNetworksAsync();
                DsmNetworksList.ItemsSource = nets.Select(n => new DockerNetworkRowVm(n)).ToList();
                DockerStatusText.Text = $"已加载 {nets.Count} 个 Docker 网络（支持创建与删除）";
            }
            else
            {
                var projs = await DsmClient.ListDockerProjectsAsync();
                DsmProjectsList.ItemsSource = projs;
                DockerStatusText.Text = $"已加载 {projs.Count} 个 Compose 项目（支持启停、重启与构建）";
            }
        }
        catch (Exception ex) { DockerStatusText.Text = $"读取 Container Manager 失败：{ex.Message}"; }
    }

    private async void ShowDockerLogs_Click(object sender, RoutedEventArgs e) => await OpenDockerLogsDialogAsync(null);

    private async void ContainerLogs_Click(object sender, RoutedEventArgs e)
    {
        if ((sender as FrameworkElement)?.Tag is DsmDockerContainer c)
            await OpenDockerLogsDialogAsync(c.Name);
    }

    private async void ContainerDetail_Click(object sender, RoutedEventArgs e)
    {
        if ((sender as FrameworkElement)?.Tag is not DsmDockerContainer c) return;
        if (!await EnsureDsmAsync()) return;
        try
        {
            var det = await DsmClient.FetchContainerDetailAsync(c.Name);
            var sb = new System.Text.StringBuilder();
            sb.AppendLine($"镜像：{det.Image}");
            sb.AppendLine($"状态：{(string.IsNullOrWhiteSpace(det.Status) ? c.Status : det.Status)}");
            sb.AppendLine($"网络：{det.NetworkMode} · 重启策略：{det.RestartPolicy}");
            if (det.MemoryLimitMb > 0) sb.AppendLine($"内存上限：{det.MemoryLimitMb} MB · CPU 权重：{det.CpuPriority}");
            if (!string.IsNullOrWhiteSpace(DsmClient.LastObservedTlsSha256))
                sb.AppendLine($"DSM TLS SHA-256：{DsmClient.LastObservedTlsSha256[..Math.Min(24, DsmClient.LastObservedTlsSha256.Length)]}…");
            sb.AppendLine();
            sb.AppendLine($"端口映射（{det.PortMappings.Count}）：");
            sb.AppendLine(det.PortMappings.Count > 0 ? string.Join("\n", det.PortMappings.Select(x => "  • " + x)) : "  无");
            sb.AppendLine();
            sb.AppendLine($"卷挂载（{det.VolumeMounts.Count}）：");
            sb.AppendLine(det.VolumeMounts.Count > 0 ? string.Join("\n", det.VolumeMounts.Select(x => "  • " + x)) : "  无");
            sb.AppendLine();
            sb.AppendLine($"环境变量键（{det.EnvKeys.Count}，值已脱敏）：");
            sb.AppendLine(det.EnvKeys.Count > 0 ? "  " + string.Join(", ", det.EnvKeys) : "  无");

            var dlg = new ContentDialog
            {
                Title = $"容器详情 — {det.Name}",
                Content = new ScrollViewer
                {
                    Content = new TextBlock { Text = sb.ToString(), TextWrapping = TextWrapping.Wrap, IsTextSelectionEnabled = true, FontFamily = new Microsoft.UI.Xaml.Media.FontFamily("Consolas"), FontSize = 12 },
                    MaxHeight = 500,
                    MinWidth = 500
                },
                CloseButtonText = "关闭",
                XamlRoot = XamlRoot
            };
            await dlg.ShowAsync();
        }
        catch (Exception ex) { _coordinator.PostError($"读取容器详情失败：{ex.Message}"); }
    }

    private async Task OpenDockerLogsDialogAsync(string? containerFilter)
    {
        if (!await EnsureDsmAsync()) return;
        try
        {
            var logs = await DsmClient.FetchContainerLogsAsync(200, containerFilter);
            var text = logs.Count > 0
                ? string.Join("\n", logs.Select(l =>
                {
                    var ts = string.IsNullOrWhiteSpace(l.Time) ? "" : $"[{l.Time}] ";
                    var lvl = string.IsNullOrWhiteSpace(l.Level) ? "" : $"[{l.Level}] ";
                    var who = string.IsNullOrWhiteSpace(l.Container) ? "" : $"{l.Container}: ";
                    return $"{ts}{lvl}{who}{l.Message}";
                }))
                : "暂无匹配的容器日志记录（已查询 SYNO.Docker.Container.Log 与 SYNO.Docker.Log）";
            var dlg = new ContentDialog
            {
                Title = string.IsNullOrWhiteSpace(containerFilter) ? "Container Manager 活动日志" : $"容器日志 — {containerFilter}",
                Content = new ScrollViewer
                {
                    Content = new TextBlock
                    {
                        Text = text,
                        TextWrapping = TextWrapping.Wrap,
                        IsTextSelectionEnabled = true,
                        FontFamily = new Microsoft.UI.Xaml.Media.FontFamily("Consolas"),
                        FontSize = 12
                    },
                    MaxHeight = 520,
                    MinWidth = 540
                },
                CloseButtonText = "关闭",
                XamlRoot = XamlRoot
            };
            await dlg.ShowAsync();
        }
        catch (Exception ex) { _coordinator.PostError($"读取容器日志失败：{ex.Message}"); }
    }

    private async void StartContainer_Click(object sender, RoutedEventArgs e) => await OperateContainerAsync(sender, "start");
    private async void StopContainer_Click(object sender, RoutedEventArgs e) => await OperateContainerAsync(sender, "stop");
    private async void RestartContainer_Click(object sender, RoutedEventArgs e) => await OperateContainerAsync(sender, "restart");
    private async void DeleteContainer_Click(object sender, RoutedEventArgs e) => await OperateContainerAsync(sender, "delete");

    private async Task OperateContainerAsync(object sender, string method)
    {
        if ((sender as FrameworkElement)?.Tag is not DsmDockerContainer c) return;
        if (method == "delete" || (method is "stop" or "restart" && !string.IsNullOrWhiteSpace(c.ImpactWarning)))
        {
            var msg = method == "delete"
                ? $"确认删除容器「{c.Name}」？（请先停止容器；不会删除映射的宿主机卷文件）"
                : c.ImpactWarning!;
            var warn = new ContentDialog { Title = "容器操作确认", Content = msg, PrimaryButtonText = "确认执行", CloseButtonText = "取消", XamlRoot = XamlRoot };
            if (await warn.ShowAsync() != ContentDialogResult.Primary) return;
        }
        try
        {
            await DsmClient.ControlContainerAsync(c.Name, method);
            _coordinator.PostInfo($"已对容器 {c.Name} 执行 {method}");
            await RefreshDockerAsync();
        }
        catch (Exception ex) { _coordinator.PostError($"容器操作失败：{ex.Message}"); }
    }

    private async void SearchDockerRegistry_Click(object sender, RoutedEventArgs e)
    {
        if (!await EnsureDsmAsync() || string.IsNullOrWhiteSpace(DockerPullRepoBox.Text)) return;
        try
        {
            var hits = await DsmClient.SearchDockerRegistryAsync(DockerPullRepoBox.Text.Trim());
            var list = new ListView
            {
                ItemsSource = hits.Select(h => $"{h.Name}{(h.IsOfficial ? " [官方]" : "")} ★{h.Stars} — {h.Description}").ToList(),
                MaxHeight = 360
            };
            var dlg = new ContentDialog
            {
                Title = $"镜像仓库搜索：{DockerPullRepoBox.Text.Trim()} ({hits.Count})",
                Content = list,
                PrimaryButtonText = "填入选中仓库",
                CloseButtonText = "关闭",
                XamlRoot = XamlRoot
            };
            if (await dlg.ShowAsync() == ContentDialogResult.Primary && list.SelectedIndex >= 0 && list.SelectedIndex < hits.Count)
                DockerPullRepoBox.Text = hits[list.SelectedIndex].Name;
        }
        catch (Exception ex) { _coordinator.PostError($"搜索镜像仓库失败：{ex.Message}"); }
    }

    private async void PullDockerImage_Click(object sender, RoutedEventArgs e)
    {
        var raw = DockerPullRepoBox.Text.Trim();
        if (string.IsNullOrWhiteSpace(raw)) { _coordinator.PostError("请输入要拉取的镜像名称"); return; }
        var repo = raw;
        var tag = DockerPullTagBox.Text.Trim();
        var colonIdx = raw.LastIndexOf(':');
        if (colonIdx > 0 && !raw[(colonIdx + 1)..].Contains('/'))
        {
            repo = raw[..colonIdx];
            tag = raw[(colonIdx + 1)..];
        }
        await PullImageWithProgressAsync(repo, string.IsNullOrWhiteSpace(tag) ? "latest" : tag);
    }

    private async void RepullImage_Click(object sender, RoutedEventArgs e)
    {
        if ((sender as FrameworkElement)?.Tag is not DsmDockerImage img || string.IsNullOrWhiteSpace(img.Repository)) return;
        var firstTag = img.TagsDisplay.Split(',', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries).FirstOrDefault() ?? "latest";
        await PullImageWithProgressAsync(img.Repository, firstTag);
    }

    private async Task PullImageWithProgressAsync(string repo, string tag)
    {
        if (!await EnsureDsmAsync()) return;
        try
        {
            DockerPullProgress.Visibility = Visibility.Visible;
            DockerPullProgress.IsIndeterminate = true;
            DockerStatusText.Text = $"正在拉取镜像 {repo}:{tag}…";
            var taskId = await DsmClient.StartPullDockerImageAsync(repo, tag);
            if (!string.IsNullOrWhiteSpace(taskId))
            {
                for (int i = 0; i < 60; i++)
                {
                    await Task.Delay(1500);
                    var st = await DsmClient.GetPullDockerImageStatusAsync(taskId);
                    if (st.Percent.HasValue)
                    {
                        DockerPullProgress.IsIndeterminate = false;
                        DockerPullProgress.Value = st.Percent.Value;
                        DockerStatusText.Text = $"拉取 {repo}:{tag} — {st.Percent.Value:0.0}%";
                    }
                    if (st.Finished) break;
                }
            }
            _coordinator.PostInfo($"镜像 {repo}:{tag} 拉取完成");
            await RefreshDockerAsync();
        }
        catch (Exception ex) { _coordinator.PostError($"拉取镜像失败：{ex.Message}"); }
        finally { DockerPullProgress.Visibility = Visibility.Collapsed; DockerPullProgress.IsIndeterminate = false; }
    }

    private async void DeleteImage_Click(object sender, RoutedEventArgs e)
    {
        if ((sender as FrameworkElement)?.Tag is not DsmDockerImage img) return;
        var dlg = new ContentDialog
        {
            Title = "删除 Docker 镜像",
            Content = $"确认删除镜像「{img.Repository}:{img.TagsDisplay}」？（正被容器使用的镜像将被群晖拒绝删除）",
            PrimaryButtonText = "确认删除",
            CloseButtonText = "取消",
            XamlRoot = XamlRoot
        };
        if (await dlg.ShowAsync() != ContentDialogResult.Primary) return;
        try
        {
            await DsmClient.DeleteDockerImageAsync(img);
            _coordinator.PostInfo($"已删除镜像 {img.Repository}");
            await RefreshDockerAsync();
        }
        catch (Exception ex) { _coordinator.PostError($"删除镜像失败：{ex.Message}"); }
    }

    private async void CreateDockerNetwork_Click(object sender, RoutedEventArgs e)
    {
        if (!await EnsureDsmAsync()) return;
        var nameBox = new TextBox { Header = "网络名称", PlaceholderText = "例如 media-net" };
        var subBox = new TextBox { Header = "IPv4 子网（可选）", PlaceholderText = "例如 172.25.0.0/16" };
        var gwBox = new TextBox { Header = "IPv4 网关（可选）", PlaceholderText = "例如 172.25.0.1" };
        var p = new StackPanel { Spacing = 8 };
        p.Children.Add(nameBox); p.Children.Add(subBox); p.Children.Add(gwBox);
        var dlg = new ContentDialog { Title = "创建 Docker Bridge 网络", Content = p, PrimaryButtonText = "创建", CloseButtonText = "取消", XamlRoot = XamlRoot };
        if (await dlg.ShowAsync() != ContentDialogResult.Primary || string.IsNullOrWhiteSpace(nameBox.Text)) return;
        try
        {
            await DsmClient.CreateDockerNetworkAsync(nameBox.Text.Trim(), subBox.Text.Trim(), gwBox.Text.Trim());
            _coordinator.PostInfo($"已创建 Docker 网络 {nameBox.Text.Trim()}");
            await RefreshDockerAsync();
        }
        catch (Exception ex) { _coordinator.PostError($"创建网络失败：{ex.Message}"); }
    }

    private async void DeleteNetwork_Click(object sender, RoutedEventArgs e)
    {
        if ((sender as FrameworkElement)?.Tag is not DsmDockerNetwork net) return;
        if (net.Name is "bridge" or "host" or "none") { _coordinator.PostError($"系统内置网络「{net.Name}」不允许删除"); return; }
        var dlg = new ContentDialog { Title = "删除 Docker 网络", Content = $"确认删除网络「{net.Name}」？", PrimaryButtonText = "确认删除", CloseButtonText = "取消", XamlRoot = XamlRoot };
        if (await dlg.ShowAsync() != ContentDialogResult.Primary) return;
        try
        {
            await DsmClient.DeleteDockerNetworkAsync(net);
            _coordinator.PostInfo($"已删除网络 {net.Name}");
            await RefreshDockerAsync();
        }
        catch (Exception ex) { _coordinator.PostError($"删除网络失败：{ex.Message}"); }
    }

    private async void StartProject_Click(object sender, RoutedEventArgs e) => await OperateProjectAsync(sender, "start");
    private async void StopProject_Click(object sender, RoutedEventArgs e) => await OperateProjectAsync(sender, "stop");
    private async void RestartProject_Click(object sender, RoutedEventArgs e) => await OperateProjectAsync(sender, "restart");
    private async void BuildProject_Click(object sender, RoutedEventArgs e) => await OperateProjectAsync(sender, "build");

    private async Task OperateProjectAsync(object sender, string action)
    {
        if ((sender as FrameworkElement)?.Tag is not DsmDockerProject proj) return;
        try
        {
            await DsmClient.ControlDockerProjectAsync(proj.Id, action);
            _coordinator.PostInfo($"已对 Compose 项目「{proj.Name}」执行 {action}");
            await RefreshDockerAsync();
        }
        catch (Exception ex) { _coordinator.PostError($"Compose 项目操作失败：{ex.Message}"); }
    }

    // MARK: - 5. File Station (Reuses MediaSidecarMatcher NFO/Poster Auto-Hide + Grid/List + MediaGalleryDialog + mpv!)

    private async void FsRefresh_Click(object sender, RoutedEventArgs e) => await RefreshFileStationAsync();

    private void FsFilterChanged_Click(object sender, RoutedEventArgs e) => ApplyFileStationFilterAndRender();

    private void FsViewMode_Click(object sender, RoutedEventArgs e)
    {
        bool grid = FsGridToggle.IsChecked == true;
        FileStationGrid.Visibility = grid ? Visibility.Visible : Visibility.Collapsed;
        FileStationList.Visibility = grid ? Visibility.Collapsed : Visibility.Visible;
    }

    private async void FsUp_Click(object sender, RoutedEventArgs e)
    {
        if (string.IsNullOrEmpty(_fsCurrentPath)) return;
        var idx = _fsCurrentPath.LastIndexOf('/');
        _fsCurrentPath = idx <= 0 ? "" : _fsCurrentPath[..idx];
        await RefreshFileStationAsync();
    }

    private async Task RefreshFileStationAsync()
    {
        if (!await EnsureDsmAsync()) { FsPathText.Text = DsmStatusText.Text; return; }
        try
        {
            FsPathText.Text = string.IsNullOrEmpty(_fsCurrentPath) ? "群晖共享文件夹根目录" : _fsCurrentPath;
            _fsRawItems = (await DsmClient.ListFileStationAsync(_fsCurrentPath, 0, 1000)).ToList();
            ApplyFileStationFilterAndRender();
        }
        catch (Exception ex) { _coordinator.PostError($"读取 File Station 失败：{ex.Message}"); }
    }

    private void ApplyFileStationFilterAndRender()
    {
        _fsThumbCts?.Cancel();
        _fsThumbCts = new CancellationTokenSource();
        var ct = _fsThumbCts.Token;

        bool hideSidecars = FsHideSidecarsToggle.IsChecked == true;
        // Reuse our exact MediaSidecarMatcher so 同名 .nfo / -poster.jpg / -thumb.jpg / .srt/.ass auto-hide & pair to videos!
        var pseudoRemotes = _fsRawItems.Select(i => new RemoteFileItem(
            Name: i.Name,
            Path: i.Path,
            ParentPath: _fsCurrentPath,
            Size: i.Size,
            IsDir: i.IsDir,
            Modified: i.ModifiedUnix > 0 ? DateTimeOffset.FromUnixTimeSeconds(i.ModifiedUnix) : null,
            Created: null)).ToList();

        var analysis = MediaSidecarMatcher.Analyze(pseudoRemotes, enabled: true, hideMatchedSidecars: hideSidecars);
        var rawByPath = _fsRawItems.ToDictionary(i => i.Path, StringComparer.Ordinal);
        var subExts = new HashSet<string>(StringComparer.OrdinalIgnoreCase) { ".srt", ".ass", ".ssa", ".vtt" };
        var hiddenSubs = new HashSet<string>(StringComparer.Ordinal);

        var tiles = new List<FsTileVm>();
        foreach (var vis in analysis.VisibleItems)
        {
            if (!rawByPath.TryGetValue(vis.Path, out var raw)) continue;
            string? posterPath = null;
            List<string>? subs = null;
            if (!raw.IsDir && MediaSidecarMatcher.IsVideoFileName(raw.Name))
            {
                if (analysis.PairingsByVideoPath.TryGetValue(vis.Path, out var pairing))
                    posterPath = pairing.PosterItem?.Path;
                var stem = Path.GetFileNameWithoutExtension(raw.Name);
                subs = _fsRawItems.Where(other => !other.IsDir && subExts.Contains(Path.GetExtension(other.Name))
                        && Path.GetFileNameWithoutExtension(other.Name).StartsWith(stem, StringComparison.OrdinalIgnoreCase))
                    .Select(s => s.Path).ToList();
                if (hideSidecars) foreach (var sp in subs) hiddenSubs.Add(sp);
            }
            if (hideSidecars && !raw.IsDir && subExts.Contains(Path.GetExtension(raw.Name)) && hiddenSubs.Contains(raw.Path))
                continue;
            tiles.Add(new FsTileVm(raw, matchedPosterPath: posterPath, siblingSubs: subs));
        }
        if (hideSidecars && hiddenSubs.Count > 0)
            tiles.RemoveAll(t => hiddenSubs.Contains(t.Path));

        _fsVisibleTiles = tiles;
        FileStationGrid.ItemsSource = _fsVisibleTiles;
        FileStationList.ItemsSource = _fsVisibleTiles;
        int hiddenCount = _fsRawItems.Count - tiles.Count;
        FsStatsText.Text = hiddenCount > 0
            ? $"共 {tiles.Count} 项（已自动隐藏 {hiddenCount} 个 NFO / 海报 / 字幕附属文件）"
            : $"共 {tiles.Count} 项";

        _ = LoadFileStationThumbnailsAsync(tiles, ct);
    }

    private async Task LoadFileStationThumbnailsAsync(List<FsTileVm> tiles, CancellationToken ct)
    {
        using var sem = new SemaphoreSlim(4, 4);
        var targets = tiles.Where(t => t.IsImage || !string.IsNullOrWhiteSpace(t.MatchedPosterPath)).Take(80).ToList();
        var tasks = targets.Select(async tile =>
        {
            await sem.WaitAsync(ct);
            try
            {
                var path = tile.IsImage ? tile.Path : tile.MatchedPosterPath!;
                var bytes = await DsmClient.LoadFileStationBytesAsync(path, maxBytes: 8 * 1024 * 1024, ct);
                if (bytes is null || ct.IsCancellationRequested) return;
                DispatcherQueue.TryEnqueue(async () =>
                {
                    if (ct.IsCancellationRequested) return;
                    try { tile.Thumbnail = await UiHelpers.CreateBitmapFromBytesAsync(bytes, decodePixelWidth: 320, ct: ct); }
                    catch { }
                });
            }
            catch { }
            finally { sem.Release(); }
        });
        try { await Task.WhenAll(tasks); } catch { }
    }

    private async void FileStationItem_Click(object sender, ItemClickEventArgs e)
    {
        if (e.ClickedItem is not FsTileVm tile) return;
        if (tile.Raw.IsDir)
        {
            _fsCurrentPath = tile.Raw.Path;
            await RefreshFileStationAsync();
            return;
        }
        if (tile.IsImage)
        {
            if (_isGalleryDialogOpen) return;
            _isGalleryDialogOpen = true;
            try
            {
                // Reuse our full Apple Liquid Glass MediaGalleryDialog (with fixed centered zoom + swipe!)
                var imageTiles = _fsVisibleTiles.Where(t => t.IsImage).ToList();
                var idx = imageTiles.FindIndex(t => t.Path == tile.Path);
                var galleryItems = imageTiles.Select(t => new MediaGalleryCustomItem(t.DisplayName, t.Path, t.Raw.Size, "群晖 File Station")).ToList();
                var dlg = new MediaGalleryDialog(galleryItems, Math.Max(0, idx),
                    (item, ct) => DsmClient.LoadFileStationBytesAsync(item.Path, maxBytes: 30 * 1024 * 1024, ct))
                { XamlRoot = XamlRoot };
                await dlg.ShowAsync();
            }
            finally { _isGalleryDialogOpen = false; }
            return;
        }
        if (BooksPage.SupportsInline(tile.DisplayName))
        {
            if (_isGalleryDialogOpen) return;
            _isGalleryDialogOpen = true;
            var viewer = new WebView2 { Height = Math.Max(320, Math.Min(780, ActualHeight - 160)) };
            try
            {
                await viewer.EnsureCoreWebView2Async();
                var proxyUri = _coordinator.MediaStreamProxy.RegisterExternalStreamUri(
                    new Uri(DsmClient.BuildFileStationDownloadUrl(tile.Raw.Path, inlineOpen: true)),
                    DsmClient.GetDsmAuthHeaders(), tile.DisplayName, allowInsecureTls: true);
                if (tile.DisplayName.EndsWith(".pdf", StringComparison.OrdinalIgnoreCase))
                {
                    viewer.Source = proxyUri;
                }
                else
                {
                    var readerDir = Path.Combine(AppContext.BaseDirectory, "Assets", "BookReader");
                    viewer.CoreWebView2.SetVirtualHostNameToFolderMapping(
                        "bookreader.openlistdrive.local", readerDir, Microsoft.Web.WebView2.Core.CoreWebView2HostResourceAccessKind.Allow);
                    viewer.Source = new Uri($"https://bookreader.openlistdrive.local/glass-reader.html?url={Uri.EscapeDataString(proxyUri.ToString())}&name={Uri.EscapeDataString(tile.DisplayName)}");
                }
                var dialog = new ContentDialog { Title = tile.DisplayName, XamlRoot = XamlRoot, Content = viewer, CloseButtonText = "关闭" };
                dialog.Resources["ContentDialogMaxWidth"] = Math.Max(420d, Math.Min(1160d, ActualWidth - 48));
                await dialog.ShowAsync();
            }
            catch (Exception ex) { _coordinator.PostError(ex.Message); }
            finally { _isGalleryDialogOpen = false; viewer.Close(); }
            return;
        }
        if (tile.IsVideo)
        {
            // Route through our loopback LocalMediaStreamProxy with Cookie: id=<sid> + X-SYNO-TOKEN + LAN self-signed TLS support!
            // Passing raw https://...:5001 DSM URL directly to mpv fails auth/TLS and leaves mpv blank ("Drop files or URLs").
            var rawStreamUrl = DsmClient.BuildFileStationDownloadUrl(tile.Raw.Path, inlineOpen: true);
            var dsmHeaders = DsmClient.GetDsmAuthHeaders();
            var localStreamUri = _coordinator.MediaStreamProxy.RegisterExternalStreamUri(
                new Uri(rawStreamUrl), dsmHeaders, tile.DisplayName, allowInsecureTls: true);
            var subUris = tile.SiblingSubtitlePaths
                .Select(p => _coordinator.MediaStreamProxy.RegisterExternalStreamUri(
                    new Uri(DsmClient.BuildFileStationDownloadUrl(p, inlineOpen: true)),
                    dsmHeaders, Path.GetFileName(p), allowInsecureTls: true))
                .ToList();
            if (CinemaPlayerLauncher.IsBundledMpvAvailable && CinemaPlayerLauncher.TryLaunchMpv(localStreamUri, tile.DisplayName, subUris))
                return;
            Process.Start(new ProcessStartInfo(localStreamUri.ToString()) { UseShellExecute = true });
            return;
        }
        // Other files: direct download/open
        Process.Start(new ProcessStartInfo(DsmClient.BuildFileStationDownloadUrl(tile.Raw.Path)) { UseShellExecute = true });
    }

    private async void FsMkdir_Click(object sender, RoutedEventArgs e)
    {
        if (string.IsNullOrEmpty(_fsCurrentPath)) { _coordinator.PostError("请先进入一个共享文件夹"); return; }
        var box = new TextBox { Header = "新文件夹名称", PlaceholderText = "新建文件夹" };
        var dlg = new ContentDialog { Title = "在群晖 File Station 创建目录", Content = box, PrimaryButtonText = "创建", CloseButtonText = "取消", XamlRoot = XamlRoot };
        if (await dlg.ShowAsync() != ContentDialogResult.Primary || string.IsNullOrWhiteSpace(box.Text)) return;
        try
        {
            await DsmClient.CreateFileStationFolderAsync(_fsCurrentPath, box.Text.Trim());
            await RefreshFileStationAsync();
        }
        catch (Exception ex) { _coordinator.PostError($"创建目录失败：{ex.Message}"); }
    }

    private async void FsRename_Click(object sender, RoutedEventArgs e)
    {
        if ((sender as FrameworkElement)?.Tag is not DsmFileItem item) return;
        var box = new TextBox { Header = "新名称", Text = item.Name };
        var dlg = new ContentDialog { Title = "重命名群晖文件/文件夹", Content = box, PrimaryButtonText = "确定", CloseButtonText = "取消", XamlRoot = XamlRoot };
        if (await dlg.ShowAsync() != ContentDialogResult.Primary || string.IsNullOrWhiteSpace(box.Text)) return;
        try
        {
            await DsmClient.RenameFileStationItemAsync(item.Path, box.Text.Trim());
            await RefreshFileStationAsync();
        }
        catch (Exception ex) { _coordinator.PostError($"重命名失败：{ex.Message}"); }
    }

    private async void FsDelete_Click(object sender, RoutedEventArgs e)
    {
        if ((sender as FrameworkElement)?.Tag is not DsmFileItem item) return;
        var dlg = new ContentDialog { Title = "删除群晖文件", Content = $"确认从群晖 NAS 删除「{item.Name}」？", PrimaryButtonText = "确认删除", CloseButtonText = "取消", XamlRoot = XamlRoot };
        if (await dlg.ShowAsync() != ContentDialogResult.Primary) return;
        try
        {
            await DsmClient.DeleteFileStationItemAsync(item.Path);
            await RefreshFileStationAsync();
        }
        catch (Exception ex) { _coordinator.PostError($"删除失败：{ex.Message}"); }
    }

    private void FsDownload_Click(object sender, RoutedEventArgs e)
    {
        if ((sender as FrameworkElement)?.Tag is not DsmFileItem item) return;
        try { Process.Start(new ProcessStartInfo(DsmClient.BuildFileStationDownloadUrl(item.Path)) { UseShellExecute = true }); }
        catch (Exception ex) { _coordinator.PostError($"打开下载失败：{ex.Message}"); }
    }

    // MARK: - 6. Synology Photos (Real Thumbnails + AI People / Places / Concepts / Albums + Infinite Pagination + MediaGalleryDialog)

    private bool IsSharedPhotoSpace => SynoPhotoSpaceCombo.SelectedIndex == 1;

    private async void RefreshSynoPhotos_Click(object sender, RoutedEventArgs e) => await LoadSynoPhotosViewAsync();

    private void SynoPhotosSpace_Changed(object sender, SelectionChangedEventArgs e)
    {
        if (IsLoaded && _activeSection == "synophotos") _ = LoadSynoPhotosViewAsync();
    }

    private void SynoPhotoSearchBox_KeyDown(object sender, KeyRoutedEventArgs e)
    {
        if (e.Key == VirtualKey.Enter)
        {
            ClearPhotoCategoryFilter();
            _photoMode = "timeline";
            _ = LoadSynoPhotosViewAsync();
        }
    }

    private void SynoPhotoMode_Click(object sender, RoutedEventArgs e)
    {
        _photoMode = (sender as FrameworkElement)?.Tag as string ?? "timeline";
        ClearPhotoCategoryFilter();
        _ = LoadSynoPhotosViewAsync();
    }

    private void SynoPhotoClearFilter_Click(object sender, RoutedEventArgs e)
    {
        ClearPhotoCategoryFilter();
        _ = LoadSynoPhotosViewAsync();
    }

    private void ClearPhotoCategoryFilter()
    {
        _photoFilterAlbumId = null;
        _photoFilterPersonId = null;
        _photoFilterPlaceId = null;
        _photoFilterConceptId = null;
        _photoFilterLabel = "";
        SynoPhotoClearFilterBtn.Visibility = Visibility.Collapsed;
    }

    private void ClearRealizedPhotoRows()
    {
        foreach (var cts in _realizedPhotoRows.Values)
            try { cts.Cancel(); cts.Dispose(); } catch { }
        _realizedPhotoRows.Clear();
    }

    private async Task LoadSynoPhotosViewAsync()
    {
        if (!await EnsureDsmAsync()) { SynoPhotosStatusText.Text = DsmStatusText.Text; return; }
        _photoThumbCts?.Cancel();
        _photoThumbCts = new CancellationTokenSource();
        ClearRealizedPhotoRows();
        var ct = _photoThumbCts.Token;

        try
        {
            var avail = await DsmClient.ProbePhotosAvailabilityAsync(ct);
            if (IsSharedPhotoSpace && avail.SharedDisabledByServer)
            {
                SynoPhotosStatusText.Text = "群晖 NAS 未开启 Synology Photos 共享空间（DSM 801）";
                SynoPeopleGrid.Visibility = Visibility.Collapsed;
                SynoCategoryGrid.Visibility = Visibility.Collapsed;
                SynoPhotosList.Visibility = Visibility.Collapsed;
                SynoPhotoLoadMoreBar.Visibility = Visibility.Collapsed;
                return;
            }

            bool hasActiveFilter = _photoFilterAlbumId.HasValue || _photoFilterPersonId.HasValue || _photoFilterPlaceId.HasValue || _photoFilterConceptId.HasValue;

            if (_photoMode == "people" && !hasActiveFilter)
            {
                SynoPeopleGrid.Visibility = Visibility.Visible;
                SynoCategoryGrid.Visibility = Visibility.Collapsed;
                SynoPhotosList.Visibility = Visibility.Collapsed;
                SynoPhotoLoadMoreBar.Visibility = Visibility.Collapsed;

                var people = await DsmClient.ListPhotoPeopleAsync(IsSharedPhotoSpace, 0, 200, ct);
                var vms = people.Select(p => new SynoPersonVm(p)).ToList();
                SynoPeopleGrid.ItemsSource = vms;
                SynoPhotosStatusText.Text = $"Synology Photos AI 人脸识别：共 {vms.Count} 位人物（点击任意人物查看 TA 的全部照片）";
                _ = LoadPersonAvatarsAsync(vms, ct);
                return;
            }

            if (_photoMode is "albums" or "places" or "concepts" && !hasActiveFilter)
            {
                SynoPeopleGrid.Visibility = Visibility.Collapsed;
                SynoCategoryGrid.Visibility = Visibility.Visible;
                SynoPhotosList.Visibility = Visibility.Collapsed;
                SynoPhotoLoadMoreBar.Visibility = Visibility.Collapsed;

                var vms = new List<SynoCategoryVm>();
                if (_photoMode == "albums")
                {
                    var albums = await DsmClient.ListPhotoAlbumsAsync(0, 200, ct);
                    vms.AddRange(albums.Select(a => new SynoCategoryVm("album", a.Id, a.Name, $"{a.ItemCount} 项{(a.Shared ? " · 已分享" : "")}", a)));
                    SynoPhotosStatusText.Text = $"已加载 {vms.Count} 个 Synology Photos 相册";
                }
                else if (_photoMode == "places")
                {
                    var places = await DsmClient.ListPhotoPlacesAsync(IsSharedPhotoSpace, ct);
                    vms.AddRange(places.Select(p => new SynoCategoryVm("place", p.Id, p.Name, $"{p.ItemCount} 张照片")));
                    SynoPhotosStatusText.Text = $"Synology Photos 地点分类：共 {vms.Count} 个地点";
                }
                else
                {
                    var concepts = await DsmClient.ListPhotoConceptsAsync(IsSharedPhotoSpace, ct);
                    vms.AddRange(concepts.Select(c => new SynoCategoryVm("concept", c.Id, c.Name, $"{c.ItemCount} 张照片")));
                    SynoPhotosStatusText.Text = $"Synology Photos AI 主题分类：共 {vms.Count} 个主题";
                }
                SynoCategoryGrid.ItemsSource = vms;
                if (_photoMode == "albums") _ = LoadAlbumCoversAsync(vms, ct);
                return;
            }

            // Unified 时光相册 Virtualized Grouped Timeline (True Incremental Infinite Scroll, Zero Jump-to-Top!)
            SynoPeopleGrid.Visibility = Visibility.Collapsed;
            SynoCategoryGrid.Visibility = Visibility.Collapsed;
            SynoPhotosList.Visibility = Visibility.Visible;
            SynoPhotoClearFilterBtn.Visibility = hasActiveFilter ? Visibility.Visible : Visibility.Collapsed;

            _photoTiles.Clear();
            _synoTimelineItems.Clear();
            _synoItemToTimelineIndex.Clear();
            _synoTotalRowCount = 0;
            _photoNextOffset = 0;
            _photoHasMore = true;
            SynoDateRail.Visibility = Visibility.Collapsed;
            await AppendNextPhotoPageAsync(ct);
            DispatcherQueue.TryEnqueue(BindSynoDateScroll);
        }
        catch (Exception ex) when (!ct.IsCancellationRequested)
        {
            SynoPhotosStatusText.Text = $"读取 Synology Photos 失败：{ex.Message}";
        }
    }

    private async Task AppendNextPhotoPageAsync(CancellationToken ct)
    {
        if (_photoIsLoadingMore || !_photoHasMore) return;
        _photoIsLoadingMore = true;
        SynoPhotoLoadingMoreRing.IsActive = true;
        SynoPhotoLoadMoreBar.Visibility = Visibility.Visible;
        try
        {
            const int pageSize = 120;
            var kw = SynoPhotoSearchBox.Text.Trim();
            var batch = await DsmClient.ListPhotosAsync(
                sharedSpace: IsSharedPhotoSpace,
                offset: _photoNextOffset,
                limit: pageSize,
                albumId: _photoFilterAlbumId,
                personId: _photoFilterPersonId,
                geocodingId: _photoFilterPlaceId,
                conceptId: _photoFilterConceptId,
                keyword: string.IsNullOrWhiteSpace(kw) ? null : kw,
                ct: ct);

            int startIdx = _photoTiles.Count;
            foreach (var p in batch)
                _photoTiles.Add(new SynoPhotoTileVm(p));

            _photoNextOffset += batch.Count;
            _photoHasMore = batch.Count >= pageSize;
            SynoPhotoLoadMoreBar.Visibility = _photoHasMore ? Visibility.Visible : Visibility.Collapsed;

            var prefix = string.IsNullOrWhiteSpace(_photoFilterLabel) ? (IsSharedPhotoSpace ? "共享空间" : "个人空间") : _photoFilterLabel;
            SynoPhotosStatusText.Text = $"{prefix} · 已加载 {_photoTiles.Count} 项（按日期分组 · {(_photoHasMore ? "向下滚动自动无缝加载" : "已加载全部")}）";

            if (batch.Count > 0)
                AppendSynoPhotoBatchIncrementally(startIdx);
            SynoDateRail.Visibility = _photoTiles.Count > 1 ? Visibility.Visible : Visibility.Collapsed;
        }
        catch (Exception ex) when (!ct.IsCancellationRequested)
        {
            SynoPhotosStatusText.Text = $"加载照片分页失败：{ex.Message}";
        }
        finally
        {
            _photoIsLoadingMore = false;
            SynoPhotoLoadingMoreRing.IsActive = false;
        }
    }

    private void SynoGranularity_Changed(object sender, SelectionChangedEventArgs e)
    {
        if (!IsLoaded || SynoGranularityCombo is null) return;
        _synoGranularity = (TimelineGranularity)Math.Clamp(SynoGranularityCombo.SelectedIndex, 0, 2);
        RebuildFullSynoTimeline();
    }

    private void SynoPhotoSizeSlider_ValueChanged(object sender, Microsoft.UI.Xaml.Controls.Primitives.RangeBaseValueChangedEventArgs e)
    {
        if (IsLoaded && _photoTiles.Count > 0) RebuildFullSynoTimeline();
    }

    private void SynoPhotosList_SizeChanged(object sender, SizeChangedEventArgs e)
    {
        if (Math.Abs(e.NewSize.Width - e.PreviousSize.Width) > 4 && _photoTiles.Count > 0)
            RebuildFullSynoTimeline();
    }

    private double ResolveSynoAlbumWidth()
    {
        double width = SynoPhotosList.ActualWidth > 100 ? Math.Floor(SynoPhotosList.ActualWidth) - 54 : _photoAlbumWidth;
        _photoAlbumWidth = Math.Max(260, width);
        double targetHeight = Math.Clamp(SynoPhotoSizeSlider?.Value ?? 176, 110, 320);
        _photoDensity = Math.Max(1, (int)Math.Round(_photoAlbumWidth / targetHeight));
        return targetHeight;
    }

    private static DateTimeOffset? PhotoTimeOf(SynoPhotoTileVm tile)
        => tile.Raw.TimeUnix > 0 ? DateTimeOffset.FromUnixTimeSeconds(tile.Raw.TimeUnix) : null;

    /// <summary>
    /// True incremental append for infinite scroll: NEVER reassigns ListView.ItemsSource!
    /// Only updates the tail date group in-place and appends new headers &amp; justified rows to the ObservableCollection,
    /// keeping the user's scroll position 100% locked without jumping back to the top.
    /// </summary>
    private void AppendSynoPhotoBatchIncrementally(int batchStartIndex)
    {
        if (SynoPhotosList is null || batchStartIndex >= _photoTiles.Count) return;
        double targetHeight = ResolveSynoAlbumWidth();

        // Check if the first photo of the new page continues the last date group already in _synoTimelineItems
        int layoutStartIndex = batchStartIndex;
        TimelineSectionHeaderItem? tailHeader = null;
        if (_synoTimelineItems.Count > 0 && batchStartIndex > 0)
        {
            var newFirstKey = TimelineSectionBuilder.FormatGroupKey(PhotoTimeOf(_photoTiles[batchStartIndex]), _synoGranularity);
            // Find the last header in _synoTimelineItems
            int lastHeaderIdx = -1;
            for (int i = _synoTimelineItems.Count - 1; i >= 0; i--)
            {
                if (_synoTimelineItems[i] is TimelineSectionHeaderItem hdr)
                {
                    lastHeaderIdx = i;
                    tailHeader = hdr;
                    break;
                }
            }
            if (tailHeader is not null && tailHeader.GroupKey == newFirstKey && lastHeaderIdx >= 0)
            {
                // Re-layout only this last date group cleanly in-place without touching any earlier rows!
                layoutStartIndex = tailHeader.FirstItemIndex;
                while (_synoTimelineItems.Count > lastHeaderIdx + 1)
                {
                    if (_synoTimelineItems[^1] is SynoPhotoRow) _synoTotalRowCount = Math.Max(0, _synoTotalRowCount - 1);
                    _synoTimelineItems.RemoveAt(_synoTimelineItems.Count - 1);
                }
                while (_synoItemToTimelineIndex.Count > layoutStartIndex)
                    _synoItemToTimelineIndex.RemoveAt(_synoItemToTimelineIndex.Count - 1);
            }
            else
            {
                tailHeader = null;
            }
        }

        int sliceCount = _photoTiles.Count - layoutStartIndex;
        var dates = new DateTimeOffset?[sliceCount];
        var aspects = new double[sliceCount];
        for (int i = 0; i < sliceCount; i++)
        {
            var t = _photoTiles[layoutStartIndex + i];
            dates[i] = PhotoTimeOf(t);
            aspects[i] = t.Aspect;
        }

        var groups = TimelineSectionBuilder.BuildGroupedRows(dates, aspects, _synoGranularity, _photoAlbumWidth, targetHeight, spacing: 3.0);
        for (int gIdx = 0; gIdx < groups.Count; gIdx++)
        {
            var grp = groups[gIdx];
            int absStart = layoutStartIndex + grp.StartIndex;
            if (gIdx == 0 && tailHeader is not null)
            {
                tailHeader.ItemCount = grp.Count;
            }
            else
            {
                _synoTimelineItems.Add(new TimelineSectionHeaderItem(grp.GroupKey, grp.Title, absStart, grp.Count));
            }

            int cursor = absStart;
            foreach (var spec in grp.Rows)
            {
                int count = Math.Min(spec.Widths.Length, absStart + grp.Count - cursor);
                if (count <= 0) break;
                var slice = new SynoPhotoTileVm[count];
                int timelinePos = _synoTimelineItems.Count;
                for (int k = 0; k < count; k++)
                {
                    slice[k] = _photoTiles[cursor + k];
                    _synoItemToTimelineIndex.Add(timelinePos);
                }
                var row = new SynoPhotoRow(slice, _synoTotalRowCount++, cursor, grp.GroupKey);
                row.ApplyJustifiedSizes(spec.Height, spec.Widths);
                _synoTimelineItems.Add(row);
                cursor += count;
            }
        }
    }

    private void RebuildFullSynoTimeline()
    {
        if (SynoPhotosList is null) return;
        int firstVisibleIdx = Math.Max(0, (SynoPhotosList.ItemsPanelRoot as ItemsStackPanel)?.FirstVisibleIndex ?? 0);
        int anchorItem = 0;
        if (firstVisibleIdx < _synoTimelineItems.Count)
        {
            anchorItem = _synoTimelineItems[firstVisibleIdx] switch
            {
                TimelineSectionHeaderItem hdr => hdr.FirstItemIndex,
                SynoPhotoRow r => r.StartItemIndex,
                _ => 0
            };
        }

        ClearRealizedPhotoRows();
        _synoTimelineItems.Clear();
        _synoItemToTimelineIndex.Clear();
        _synoTotalRowCount = 0;
        if (_photoTiles.Count > 0)
        {
            AppendSynoPhotoBatchIncrementally(0);
            if (anchorItem > 0 && anchorItem < _synoItemToTimelineIndex.Count)
            {
                var target = _synoItemToTimelineIndex[anchorItem];
                if (target >= 0 && target < _synoTimelineItems.Count)
                    SynoPhotosList.ScrollIntoView(_synoTimelineItems[target], ScrollIntoViewAlignment.Leading);
            }
        }
    }

    private static ScrollViewer? FindChildScrollViewer(DependencyObject root)
    {
        if (root is ScrollViewer sv) return sv;
        for (int i = 0; i < Microsoft.UI.Xaml.Media.VisualTreeHelper.GetChildrenCount(root); i++)
            if (FindChildScrollViewer(Microsoft.UI.Xaml.Media.VisualTreeHelper.GetChild(root, i)) is { } found) return found;
        return null;
    }

    private void BindSynoDateScroll()
    {
        if (_synoDateScroll is not null) _synoDateScroll.ViewChanged -= SynoDateScrolled;
        _synoDateScroll = FindChildScrollViewer(SynoPhotosList);
        if (_synoDateScroll is not null) _synoDateScroll.ViewChanged += SynoDateScrolled;
        UpdateSynoDate(0, showPill: false);
    }

    private void SynoDateScrolled(object? sender, ScrollViewerViewChangedEventArgs e)
    {
        if (_synoDateScroll is not { ScrollableHeight: > 0 } sv) return;
        if (!_synoDraggingDate)
            UpdateSynoDate(sv.VerticalOffset / sv.ScrollableHeight, showPill: true);
        if (_photoHasMore && !_photoIsLoadingMore && sv.VerticalOffset >= sv.ScrollableHeight - 480)
            _ = AppendNextPhotoPageAsync(_photoThumbCts?.Token ?? CancellationToken.None);
    }

    private void SynoDateRail_Resized(object sender, SizeChangedEventArgs e) => UpdateSynoDate(_synoDateRatio, showPill: false);

    private void UpdateSynoDate(double ratio, bool showPill)
    {
        if (_photoTiles.Count == 0 || SynoDatePill is null || SynoDateHandle is null) return;
        _synoDateRatio = Math.Clamp(ratio, 0, 1);
        double trackHeight = Math.Max(1, SynoDateRail.ActualHeight - 44);
        double top = _synoDateRatio * trackHeight;
        SynoDateHandle.Margin = new Thickness(0, top, 0, 0);
        SynoDatePill.Margin = new Thickness(0, top + 12, 54, 0);

        int idx;
        if (!_synoDraggingDate && SynoPhotosList.ItemsPanelRoot is ItemsStackPanel isp && isp.FirstVisibleIndex >= 0 && isp.FirstVisibleIndex < _synoTimelineItems.Count)
        {
            idx = _synoTimelineItems[isp.FirstVisibleIndex] switch
            {
                TimelineSectionHeaderItem hdr => hdr.FirstItemIndex,
                SynoPhotoRow r => r.StartItemIndex,
                _ => (int)Math.Round(_synoDateRatio * (_photoTiles.Count - 1))
            };
        }
        else
        {
            idx = (int)Math.Round(_synoDateRatio * (_photoTiles.Count - 1));
        }
        idx = Math.Clamp(idx, 0, _photoTiles.Count - 1);
        SynoDateLabel.Text = TimelineSectionBuilder.FormatScrubberLabel(PhotoTimeOf(_photoTiles[idx]), _synoGranularity);

        if (showPill)
        {
            SynoDatePill.Visibility = Visibility.Visible;
            if (!_synoDraggingDate)
            {
                _synoDatePillHideTimer?.Stop();
                _synoDatePillHideTimer?.Start();
            }
        }
        if (_synoDraggingDate && idx < _synoItemToTimelineIndex.Count)
        {
            var targetIdx = _synoItemToTimelineIndex[idx];
            if (targetIdx >= 0 && targetIdx < _synoTimelineItems.Count)
                SynoPhotosList.ScrollIntoView(_synoTimelineItems[targetIdx], ScrollIntoViewAlignment.Leading);
        }
    }

    private void ScrubSynoToY(double y)
    {
        double trackHeight = Math.Max(1, SynoDateRail.ActualHeight - 44);
        UpdateSynoDate(Math.Clamp((y - 22) / trackHeight, 0, 1), showPill: true);
    }

    private void SynoDateRail_PointerPressed(object sender, PointerRoutedEventArgs e)
    {
        _synoDraggingDate = true;
        _synoDatePillHideTimer?.Stop();
        SynoDateRail.CapturePointer(e.Pointer);
        ScrubSynoToY(e.GetCurrentPoint(SynoDateRail).Position.Y);
        e.Handled = true;
    }

    private void SynoDateRail_PointerMoved(object sender, PointerRoutedEventArgs e)
    {
        if (!_synoDraggingDate) return;
        ScrubSynoToY(e.GetCurrentPoint(SynoDateRail).Position.Y);
        e.Handled = true;
    }

    private void SynoDateRail_PointerReleased(object sender, PointerRoutedEventArgs e)
    {
        if (!_synoDraggingDate) return;
        _synoDraggingDate = false;
        SynoDateRail.ReleasePointerCapture(e.Pointer);
        _synoDatePillHideTimer?.Stop();
        _synoDatePillHideTimer?.Start();
        e.Handled = true;
    }

    private void SynoDateRail_PointerCaptureLost(object sender, PointerRoutedEventArgs e)
    {
        _synoDraggingDate = false;
        _synoDatePillHideTimer?.Stop();
        _synoDatePillHideTimer?.Start();
    }

    private void SynoPhotosList_ContainerContentChanging(ListViewBase sender, ContainerContentChangingEventArgs args)
    {
        if (_realizedPhotoRows.Remove(args.ItemContainer, out var oldCts))
        {
            try { oldCts.Cancel(); oldCts.Dispose(); } catch { }
        }
        if (args.InRecycleQueue || args.Item is not SynoPhotoRow row) return;

        // Auto-load next page smoothly when realizing rows near the bottom of the virtualized ListView!
        if (_photoHasMore && !_photoIsLoadingMore && row.RowIndex >= _synoTotalRowCount - 4)
        {
            _ = AppendNextPhotoPageAsync(_photoThumbCts?.Token ?? CancellationToken.None);
        }

        var rowCts = CancellationTokenSource.CreateLinkedTokenSource(_photoThumbCts?.Token ?? CancellationToken.None);
        _realizedPhotoRows[args.ItemContainer] = rowCts;
        var ct = rowCts.Token;

        foreach (var tile in row.Tiles)
        {
            if (tile.Thumbnail is not null) continue;
            var captured = tile;
            _ = LoadSingleSynoThumbAsync(captured, row, ct);
        }
    }

    private async Task LoadSingleSynoThumbAsync(SynoPhotoTileVm tile, SynoPhotoRow row, CancellationToken ct)
    {
        try
        {
            await _photoThumbSlots.WaitAsync(ct);
            try
            {
                var bytes = await DsmClient.FetchPhotoThumbnailAsync(tile.Raw, "m", ct);
                if (bytes is null || ct.IsCancellationRequested) return;
                DispatcherQueue.TryEnqueue(async () =>
                {
                    if (ct.IsCancellationRequested) return;
                    try
                    {
                        var bmp = await UiHelpers.CreateBitmapFromBytesAsync(bytes, decodePixelWidth: 360, ct: ct);
                        if (bmp is not null && !ct.IsCancellationRequested)
                        {
                            bool hadMissingDims = tile.Raw.Width <= 0 || tile.Raw.Height <= 0;
                            tile.Thumbnail = bmp;
                            if (hadMissingDims) row.Relayout(_photoAlbumWidth, _photoDensity);
                        }
                    }
                    catch { }
                });
            }
            finally { _photoThumbSlots.Release(); }
        }
        catch (OperationCanceledException) { }
        catch { }
    }

    private async void SynoPhotoLoadMore_Click(object sender, RoutedEventArgs e)
        => await AppendNextPhotoPageAsync(_photoThumbCts?.Token ?? CancellationToken.None);

    private async Task LoadPersonAvatarsAsync(List<SynoPersonVm> people, CancellationToken ct)
    {
        using var sem = new SemaphoreSlim(6, 6);
        var tasks = people.Select(async vm =>
        {
            await sem.WaitAsync(ct);
            try
            {
                var bytes = await DsmClient.FetchPersonAvatarAsync(vm.Raw, ct);
                if (bytes is null || ct.IsCancellationRequested) return;
                DispatcherQueue.TryEnqueue(async () =>
                {
                    if (ct.IsCancellationRequested) return;
                    try { vm.Avatar = await UiHelpers.CreateBitmapFromBytesAsync(bytes, decodePixelWidth: 220, ct: ct); }
                    catch { }
                });
            }
            catch { }
            finally { sem.Release(); }
        });
        try { await Task.WhenAll(tasks); } catch { }
    }

    private async Task LoadAlbumCoversAsync(List<SynoCategoryVm> albums, CancellationToken ct)
    {
        using var sem = new SemaphoreSlim(5, 5);
        var tasks = albums.Where(a => a.RawAlbum is not null).Select(async vm =>
        {
            await sem.WaitAsync(ct);
            try
            {
                var bytes = await DsmClient.FetchAlbumCoverAsync(vm.RawAlbum!, ct);
                if (bytes is null || ct.IsCancellationRequested) return;
                DispatcherQueue.TryEnqueue(async () =>
                {
                    if (ct.IsCancellationRequested) return;
                    try { vm.Cover = await UiHelpers.CreateBitmapFromBytesAsync(bytes, decodePixelWidth: 320, ct: ct); }
                    catch { }
                });
            }
            catch { }
            finally { sem.Release(); }
        });
        try { await Task.WhenAll(tasks); } catch { }
    }

    private void SynoPerson_Click(object sender, ItemClickEventArgs e)
    {
        if (e.ClickedItem is not SynoPersonVm person) return;
        ClearPhotoCategoryFilter();
        _photoFilterPersonId = person.Raw.Id;
        _photoFilterLabel = $"人物：{person.DisplayName}";
        _ = LoadSynoPhotosViewAsync();
    }

    private void SynoCategory_Click(object sender, ItemClickEventArgs e)
    {
        if (e.ClickedItem is not SynoCategoryVm cat) return;
        ClearPhotoCategoryFilter();
        if (cat.Kind == "album") _photoFilterAlbumId = cat.Id;
        else if (cat.Kind == "place") _photoFilterPlaceId = cat.Id;
        else if (cat.Kind == "concept") _photoFilterConceptId = cat.Id;
        _photoFilterLabel = cat.Title;
        _ = LoadSynoPhotosViewAsync();
    }

    private async void SynoPhotoTile_Click(object sender, RoutedEventArgs e)
    {
        if ((sender as FrameworkElement)?.DataContext is not SynoPhotoTileVm clicked) return;
        if (clicked.IsVideo)
        {
            // Route Synology Photos video through loopback LocalMediaStreamProxy (Cookie + X-SYNO-TOKEN + LAN self-signed TLS)!
            var rawUrl = DsmClient.BuildPhotoDownloadUrl(clicked.Raw);
            var localUri = _coordinator.MediaStreamProxy.RegisterExternalStreamUri(
                new Uri(rawUrl), DsmClient.GetDsmAuthHeaders(), clicked.Raw.Filename, allowInsecureTls: true);
            if (CinemaPlayerLauncher.IsBundledMpvAvailable && CinemaPlayerLauncher.TryLaunchMpv(localUri, clicked.Raw.Filename))
                return;
            Process.Start(new ProcessStartInfo(localUri.ToString()) { UseShellExecute = true });
            return;
        }
        if (_isGalleryDialogOpen) return;
        _isGalleryDialogOpen = true;
        try
        {
            // Open in our reused Liquid Glass MediaGalleryDialog (fixed centered zoom + swipe + XL/Original photo!)
            var photoOnly = _photoTiles.Where(t => !t.IsVideo).ToList();
            var idx = photoOnly.FindIndex(t => t.Raw.Id == clicked.Raw.Id);
            var byId = photoOnly.ToDictionary(t => t.Raw.Id.ToString(), t => t.Raw);
            var items = photoOnly.Select(t => new MediaGalleryCustomItem(
                t.Raw.Filename,
                t.Raw.Id.ToString(),
                t.Raw.FileSize,
                $"{t.DateCaption} · {t.Raw.Width}×{t.Raw.Height} · Synology Photos")).ToList();
            var dlg = new MediaGalleryDialog(items, Math.Max(0, idx),
                (item, ct) => byId.TryGetValue(item.Path, out var raw) ? DsmClient.FetchPhotoOriginalOrXlAsync(raw, ct) : Task.FromResult<byte[]?>(null))
            { XamlRoot = XamlRoot };
            await dlg.ShowAsync();
        }
        finally
        {
            _isGalleryDialogOpen = false;
        }
    }

    // MARK: - 7. Tailscale

    private async void RefreshTailscale_Click(object sender, RoutedEventArgs e) => await RefreshTailscaleAsync();

    private async Task RefreshTailscaleAsync()
    {
        if (_activeDevice is null) return;
        var token = NasDeviceStore.UnprotectSecret(_activeDevice.TailscaleApiTokenProtected);
        var (devices, err) = await NasClient.FetchTailscaleDevicesAsync(_activeDevice.TailscaleTailnet, token);
        TailscaleDevicesList.ItemsSource = devices;
        TailscaleSummaryText.Text = !string.IsNullOrWhiteSpace(err) ? err : $"已读取 {devices.Count} 台 Tailscale 设备（只读模式）";
    }

    private void OpenTailscaleConsole_Click(object sender, RoutedEventArgs e)
        => Process.Start(new ProcessStartInfo("https://login.tailscale.com/admin/machines") { UseShellExecute = true });
}
