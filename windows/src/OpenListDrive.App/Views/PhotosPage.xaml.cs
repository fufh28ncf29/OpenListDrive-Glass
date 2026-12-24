using System.ComponentModel;
using System.Runtime.CompilerServices;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media.Imaging;
using OpenListDrive.App.State;
using OpenListDrive.App.Views.Dialogs;
using OpenListDrive.Core.Interop;
using OpenListDrive.Core.Media;
using OpenListDrive.Core.Paths;
using Windows.System;

namespace OpenListDrive.App.Views;

public sealed class PhotoTileViewModel : INotifyPropertyChanged
{
    public PhotoAssetItem Asset { get; }
    public string DateTag { get; }
    public Visibility DateVisibility => DateTag.Length == 0 ? Visibility.Collapsed : Visibility.Visible;
    public string PlaceholderGlyph => Asset.IsVideo ? "\uE714" : "\uE91B";
    public string MediaBadgeText => Asset.IsLivePhoto ? "实况" : "视频";
    public Visibility VideoBadgeVisibility => (Asset.IsVideo || Asset.IsLivePhoto) ? Visibility.Visible : Visibility.Collapsed;
    public Visibility FavoriteVisibility => Asset.IsFavorite ? Visibility.Visible : Visibility.Collapsed;

    public double TileWidth { get; private set; }
    public double TileHeight { get; private set; }
    private double? _measuredAspect;
    public double Aspect
    {
        get
        {
            if (ThumbnailSource is { PixelWidth: > 0, PixelHeight: > 0 } image)
                _measuredAspect = (double)image.PixelWidth / image.PixelHeight;
            var ratio = _measuredAspect ?? (Asset.PixelWidth > 0 && Asset.PixelHeight > 0
                ? (double)Asset.PixelWidth / Asset.PixelHeight : 1);
            return Math.Clamp(ratio, 0.42, 2.5);
        }
    }

    public void Resize(double width, double height)
    {
        if (TileWidth != width) { TileWidth = width; OnPropertyChanged(nameof(TileWidth)); }
        if (TileHeight != height) { TileHeight = height; OnPropertyChanged(nameof(TileHeight)); }
    }

    private BitmapImage? _thumbnailSource;
    public BitmapImage? ThumbnailSource
    {
        get => _thumbnailSource;
        set { _thumbnailSource = value; OnPropertyChanged(); }
    }

    public int Position { get; init; }
    public event PropertyChangedEventHandler? PropertyChanged;
    private void OnPropertyChanged([CallerMemberName] string? n = null) => PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(n));

    public PhotoTileViewModel(PhotoAssetItem asset, string dateTag)
    {
        Asset = asset;
        DateTag = dateTag;
    }
}

public sealed class AlbumRow(PhotoTileViewModel[] tiles, int startIndex = 0)
{
    public PhotoTileViewModel[] Tiles { get; } = tiles;
    public int StartIndex { get; } = startIndex;

    public void ApplyJustifiedSizes(double height, double[] widths)
    {
        for (int i = 0; i < Tiles.Length && i < widths.Length; i++)
            Tiles[i].Resize(widths[i], height);
    }

    public void Layout(double width, int density)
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

public sealed class PhotoFolderViewModel : INotifyPropertyChanged
{
    public string FolderPath { get; }
    public string FolderName { get; }
    public string CountText { get; }
    public PhotoAssetItem CoverAsset { get; }

    private BitmapImage? _coverSource;
    public BitmapImage? CoverSource
    {
        get => _coverSource;
        set { _coverSource = value; PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(nameof(CoverSource))); }
    }

    public event PropertyChangedEventHandler? PropertyChanged;

    public PhotoFolderViewModel(string path, int count, PhotoAssetItem cover)
    {
        FolderPath = path;
        FolderName = OpenListPath.Basename(path);
        if (string.IsNullOrWhiteSpace(FolderName)) FolderName = "根目录";
        CountText = $"{count} 项";
        CoverAsset = cover;
    }
}

public sealed class PhotoMemoryCardVm : INotifyPropertyChanged
{
    public string Title { get; }
    public string Subtitle { get; }
    public List<PhotoAssetItem> Assets { get; }
    public PhotoAssetItem CoverAsset => Assets[0];

    private BitmapImage? _coverSource;
    public BitmapImage? CoverSource
    {
        get => _coverSource;
        set { _coverSource = value; PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(nameof(CoverSource))); }
    }
    public event PropertyChangedEventHandler? PropertyChanged;

    public PhotoMemoryCardVm(string title, List<PhotoAssetItem> assets)
    {
        Title = title;
        Assets = assets;
        Subtitle = $"{assets.Count} 张回忆";
    }
}

public sealed partial class PhotosPage : Page
{
    private readonly AppCoordinator _coordinator = App.Coordinator;
    private List<PhotoTileViewModel> _tiles = [];
    private List<object> _timelineItems = [];
    private AlbumRow[] _rows = [];
    private int[] _itemToTimelineIndex = [];
    private int _density = 1;
    private double _targetRowHeight = 180;
    private double _albumWidth;
    private TimelineGranularity _activeGranularity = TimelineGranularity.Day;
    private List<PhotoAssetItem> _lightboxItems = [];
    private int _lightboxIndex = -1;
    private string? _selectedFolder;
    private readonly Dictionary<DependencyObject, (object Item, CancellationTokenSource Lifetime)> _realized = new();
    private readonly SemaphoreSlim _thumbnailSlots = new(4);
    private int _searchRevision;
    private CancellationTokenSource? _lightboxCts;
    private DispatcherTimer? _datePillHideTimer;

    public PhotosPage()
    {
        InitializeComponent();
        FoldersGridView.ContainerContentChanging += PhotosGridView_ContainerContentChanging;
        _datePillHideTimer = new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(1400) };
        _datePillHideTimer.Tick += (_, _) =>
        {
            _datePillHideTimer?.Stop();
            if (!_draggingDate && DatePill is not null) DatePill.Visibility = Visibility.Collapsed;
        };
        Loaded += (_, _) =>
        {
            _coordinator.PhotoLibrary.Changed += OnLibraryChanged;
            RefreshUi();
        };
        Unloaded += (_, _) =>
        {
            _datePillHideTimer?.Stop();
            if (_dateScroll != null) _dateScroll.ViewChanged -= DateScrolled;
            _coordinator.PhotoLibrary.Changed -= OnLibraryChanged;
            ++_searchRevision;
            ResetRealized();
            _lightboxCts?.Cancel();
        };
    }

    private void OnLibraryChanged() => DispatcherQueue.TryEnqueue(() =>
    {
        var lib = _coordinator.PhotoLibrary;
        if (!lib.IsScanning) { RefreshUi(); return; }
        ScanRing.IsActive = true;
        ScanStatusText.Text = lib.ScanStatus;
        RescanBtnText.Text = "停止扫描";
    });

    private double _dateRatio;
    private bool _draggingDate;
    private ScrollViewer? _dateScroll;

    private static ScrollViewer? FindScroll(DependencyObject root)
    {
        if (root is ScrollViewer scroll) return scroll;
        for (int i = 0; i < Microsoft.UI.Xaml.Media.VisualTreeHelper.GetChildrenCount(root); ++i)
            if (FindScroll(Microsoft.UI.Xaml.Media.VisualTreeHelper.GetChild(root, i)) is { } child) return child;
        return null;
    }

    private void BindDateScroll()
    {
        if (_dateScroll != null) _dateScroll.ViewChanged -= DateScrolled;
        _dateScroll = FindScroll(PhotosGridView);
        if (_dateScroll != null) _dateScroll.ViewChanged += DateScrolled;
        UpdateDate(0, showPill: false);
    }

    private void DateScrolled(object? sender, ScrollViewerViewChangedEventArgs args)
    {
        if (!_draggingDate && _dateScroll is { ScrollableHeight: > 0 } sv)
            UpdateDate(sv.VerticalOffset / sv.ScrollableHeight, showPill: true);
    }

    private void DateRailResized(object sender, SizeChangedEventArgs args) => UpdateDate(_dateRatio, showPill: false);

    private void UpdateDate(double ratio, bool showPill)
    {
        if (_tiles.Count == 0 || DatePill is null || DateHandle is null) return;
        _dateRatio = Math.Clamp(ratio, 0, 1);
        double trackHeight = Math.Max(1, DateRail.ActualHeight - 44);
        var top = _dateRatio * trackHeight;
        DateHandle.Margin = new Thickness(0, top, 0, 0);
        DatePill.Margin = new Thickness(0, top + 12, 54, 0);

        int index;
        if (!_draggingDate && PhotosGridView.ItemsPanelRoot is ItemsStackPanel isp && isp.FirstVisibleIndex >= 0 && isp.FirstVisibleIndex < _timelineItems.Count)
        {
            index = _timelineItems[isp.FirstVisibleIndex] switch
            {
                TimelineSectionHeaderItem hdr => hdr.FirstItemIndex,
                AlbumRow row => row.StartIndex,
                _ => (int)Math.Round(_dateRatio * (_tiles.Count - 1))
            };
        }
        else
        {
            index = (int)Math.Round(_dateRatio * (_tiles.Count - 1));
        }
        index = Math.Clamp(index, 0, _tiles.Count - 1);
        DateLabel.Text = TimelineSectionBuilder.FormatScrubberLabel(_tiles[index].Asset.TakenAt, _activeGranularity);

        if (showPill)
        {
            DatePill.Visibility = Visibility.Visible;
            if (!_draggingDate)
            {
                _datePillHideTimer?.Stop();
                _datePillHideTimer?.Start();
            }
        }

        if (_draggingDate && index < _itemToTimelineIndex.Length)
        {
            var targetIdx = _itemToTimelineIndex[index];
            if (targetIdx >= 0 && targetIdx < _timelineItems.Count)
                PhotosGridView.ScrollIntoView(_timelineItems[targetIdx], ScrollIntoViewAlignment.Leading);
        }
    }

    private void ScrubToPointerY(double y)
    {
        double trackHeight = Math.Max(1, DateRail.ActualHeight - 44);
        double ratio = Math.Clamp((y - 22) / trackHeight, 0, 1);
        UpdateDate(ratio, showPill: true);
    }

    private void DateRail_PointerPressed(object sender, PointerRoutedEventArgs e)
    {
        _draggingDate = true;
        _datePillHideTimer?.Stop();
        DateRail.CapturePointer(e.Pointer);
        ScrubToPointerY(e.GetCurrentPoint(DateRail).Position.Y);
        e.Handled = true;
    }

    private void DateRail_PointerMoved(object sender, PointerRoutedEventArgs e)
    {
        if (!_draggingDate) return;
        ScrubToPointerY(e.GetCurrentPoint(DateRail).Position.Y);
        e.Handled = true;
    }

    private void DateRail_PointerReleased(object sender, PointerRoutedEventArgs e)
    {
        if (!_draggingDate) return;
        _draggingDate = false;
        DateRail.ReleasePointerCapture(e.Pointer);
        _datePillHideTimer?.Stop();
        _datePillHideTimer?.Start();
        e.Handled = true;
    }

    private void DateRail_PointerCaptureLost(object sender, PointerRoutedEventArgs e)
    {
        _draggingDate = false;
        _datePillHideTimer?.Stop();
        _datePillHideTimer?.Start();
    }

    private void FitPhoto(object sender, SizeChangedEventArgs e)
        => FitLightboxStageToViewport(e.NewSize.Width, e.NewSize.Height);

    private void FitLightboxStageToViewport(double width, double height)
    {
        if (LightboxStage == null || LightboxImage == null || width <= 0 || height <= 0) return;
        LightboxStage.Width = width;
        LightboxStage.Height = height;
        LightboxImage.MaxWidth = Math.Max(1, width - 32);
        LightboxImage.MaxHeight = Math.Max(1, height - 24);
        LightboxZoomViewer.ChangeView(0, 0, 1f, true);
    }

    private void RefreshUi()
    {
        if (CountBadgeText is null || PhotosGridView is null || BrowseModeCombo is null) return;
        ++_searchRevision;
        ResetRealized();
        var lib = _coordinator.PhotoLibrary;
        ScanRing.IsActive = lib.IsScanning;
        ScanStatusText.Text = lib.ScanStatus;
        RescanBtnText.Text = lib.IsScanning ? "停止扫描" : "增量扫描";

        if (lib.Sources.Count == 0)
        {
            CountBadgeText.Text = "0 项";
            EmptyStatePanel.Visibility = Visibility.Visible;
            DateRail.Visibility = Visibility.Collapsed;
            PhotosGridView.Visibility = Visibility.Collapsed;
            FoldersGridView.Visibility = Visibility.Collapsed;
            return;
        }

        EmptyStatePanel.Visibility = Visibility.Collapsed;

        var mode = BrowseModeCombo.SelectedIndex; // 0=timeline, 1=folders
        var granularity = (TimelineGranularity)Math.Clamp(GranularityCombo.SelectedIndex, 0, 2);
        _activeGranularity = granularity;
        var kind = FilterKindCombo.SelectedIndex; // 0=all, 1=photo, 2=video, 3=fav
        var q = SearchBox.Text?.Trim() ?? "";

        GranularityCombo.Visibility = mode == 0 ? Visibility.Visible : Visibility.Collapsed;

        var filtered = lib.Assets.Where(a =>
        {
            if (mode == 1 && !string.IsNullOrEmpty(_selectedFolder) && !a.ParentDir.Equals(_selectedFolder, StringComparison.OrdinalIgnoreCase))
                return false;
            if (kind == 1 && a.IsVideo) return false;
            if (kind == 2 && !a.IsVideo) return false;
            if (kind == 3 && !a.IsFavorite) return false;
            if (kind == 4 && !a.IsLivePhoto) return false;
            if (kind == 5 && (!a.GpsLatitude.HasValue || !a.GpsLongitude.HasValue)) return false;
            if (!string.IsNullOrEmpty(q))
            {
                bool hit = a.Name.Contains(q, StringComparison.OrdinalIgnoreCase)
                    || a.ParentDir.Contains(q, StringComparison.OrdinalIgnoreCase)
                    || (a.CameraSummary?.Contains(q, StringComparison.OrdinalIgnoreCase) == true);
                if (!hit) return false;
            }
            return true;
        }).ToList();

        CountBadgeText.Text = $"{filtered.Count} 项";

        if (mode == 1 && string.IsNullOrEmpty(_selectedFolder))
        {
            BackFolderBtn.Visibility = Visibility.Collapsed;
            ActiveFolderText.Visibility = Visibility.Collapsed;
            DateRail.Visibility = Visibility.Collapsed;
            PhotosGridView.Visibility = Visibility.Collapsed;
            FoldersGridView.Visibility = Visibility.Visible;

            var groups = filtered.GroupBy(a => a.ParentDir)
                .OrderBy(g => g.Key, StringComparer.OrdinalIgnoreCase)
                .Select(g => new PhotoFolderViewModel(g.Key, g.Count(), g.First()))
                .ToList();
            FoldersGridView.ItemsSource = groups;
            return;
        }

        BackFolderBtn.Visibility = mode == 1 ? Visibility.Visible : Visibility.Collapsed;
        ActiveFolderText.Visibility = mode == 1 ? Visibility.Visible : Visibility.Collapsed;
        ActiveFolderText.Text = _selectedFolder ?? "";

        FoldersGridView.Visibility = Visibility.Collapsed;
        PhotosGridView.Visibility = Visibility.Visible;

        _tiles = filtered.OrderByDescending(a => a.TakenAt).Select((a, index) =>
            new PhotoTileViewModel(a, "") { Position = index }).ToList();

        LayoutAlbum(true);
        BuildImmichMemories(mode == 0 && kind == 0 && string.IsNullOrEmpty(q) ? filtered : null);
        DateRail.Visibility = mode == 0 && _tiles.Count > 1 ? Visibility.Visible : Visibility.Collapsed;
        DispatcherQueue.TryEnqueue(BindDateScroll);
    }

    private void BuildImmichMemories(List<PhotoAssetItem>? source)
    {
        if (MemoriesPanel is null || MemoriesList is null) return;
        if (source is null || source.Count < 4)
        {
            MemoriesPanel.Visibility = Visibility.Collapsed;
            return;
        }
        var now = DateTimeOffset.Now;
        var cards = new List<PhotoMemoryCardVm>();

        // 1. Immich "On This Day" memories across prior years
        var onThisDay = source
            .Where(a => a.TakenAt.ToLocalTime().Month == now.Month && a.TakenAt.ToLocalTime().Day == now.Day && a.TakenAt.ToLocalTime().Year < now.Year)
            .GroupBy(a => a.TakenAt.ToLocalTime().Year)
            .OrderByDescending(g => g.Key);
        foreach (var g in onThisDay.Take(6))
            cards.Add(new PhotoMemoryCardVm($"{g.Key} 年今日", g.ToList()));

        // 2. Fallback: Same-month memories or top recent highlights by month
        if (cards.Count < 3)
        {
            var monthly = source
                .GroupBy(a => new { a.TakenAt.ToLocalTime().Year, a.TakenAt.ToLocalTime().Month })
                .OrderByDescending(g => g.Key.Year).ThenByDescending(g => g.Key.Month)
                .Take(6);
            foreach (var g in monthly)
            {
                var title = $"{g.Key.Year}年{g.Key.Month}月精选";
                if (cards.All(c => c.Title != title))
                    cards.Add(new PhotoMemoryCardVm(title, g.Take(40).ToList()));
            }
        }

        if (cards.Count == 0)
        {
            MemoriesPanel.Visibility = Visibility.Collapsed;
            return;
        }
        MemoriesPanel.Visibility = Visibility.Visible;
        MemoriesList.ItemsSource = cards;
        foreach (var card in cards)
        {
            var captured = card;
            _ = LoadVisibleAsync(captured.CoverAsset, CancellationToken.None, img => captured.CoverSource = img);
        }
    }

    private void MemoryCard_Click(object sender, ItemClickEventArgs e)
    {
        if (e.ClickedItem is not PhotoMemoryCardVm card || card.Assets.Count == 0) return;
        _lightboxItems = card.Assets;
        _lightboxIndex = 0;
        LightboxOverlay.Visibility = Visibility.Visible;
        _ = LoadLightboxCurrentAsync();
    }

    private void OpenSynoPhotos_Click(object sender, RoutedEventArgs e)
    {
        App.MainAppWindow?.NavigateToTag("devices");
        _coordinator.PostInfo("已切换到「设备与 NAS」— 点击顶部「Synology Photos」查看同款等高时间轴与 AI 人物分类");
    }

    private void ReleaseContainer(DependencyObject container)
    {
        // Recycle notifications can have a null Item. Keep the original mapping.
        if (!_realized.Remove(container, out var active)) return;
        active.Lifetime.Cancel();
        active.Lifetime.Dispose();
        if (active.Item is PhotoFolderViewModel folder) folder.CoverSource = null;
        if (active.Item is AlbumRow row)
            foreach (var tile in row.Tiles) tile.ThumbnailSource = null;
    }

    private void ResetRealized()
    {
        foreach (var container in _realized.Keys.ToArray()) ReleaseContainer(container);
    }

    private void PhotosGridView_ContainerContentChanging(ListViewBase sender, ContainerContentChangingEventArgs args)
    {
        var container = args.ItemContainer;
        if (container is null) return;
        ReleaseContainer(container);
        if (args.InRecycleQueue || args.Item is not (AlbumRow or PhotoFolderViewModel)) return;
        var lifetime = new CancellationTokenSource();
        _realized[container] = (args.Item, lifetime);
        if (args.Item is PhotoFolderViewModel folder)
            _ = LoadVisibleAsync(folder.CoverAsset, lifetime.Token, image => folder.CoverSource = image);
        else if (args.Item is AlbumRow row)
            foreach (var tile in row.Tiles)
                _ = LoadVisibleAsync(tile.Asset, lifetime.Token, image =>
                {
                    tile.ThumbnailSource = image;
                    row.Layout(_albumWidth, _density);
                });
    }

    private async Task LoadVisibleAsync(PhotoAssetItem asset, CancellationToken ct, Action<BitmapImage> display)
    {
        try
        {
            await _thumbnailSlots.WaitAsync(ct);
            try
            {
                var client = _coordinator.GetClient(asset.SiteId);
                if (client is null) return;
                for (int attempt = 0; attempt < 2; attempt++)
                {
                    try
                    {
                        ct.ThrowIfCancellationRequested();
                        var bytes = asset.IsVideo
                            ? (await ThumbnailLoaderService.Shared.LoadVideoSnapshotAsync(asset.SiteId, client, asset.ToRemoteFileItem(), ct))?.ImageBytes
                            : await ThumbnailLoaderService.Shared.LoadImageBytesAsync(asset.SiteId, client, asset.ToRemoteFileItem(), preferFullImageOverSmallThumb: false, ct);
                        if (bytes is null || ct.IsCancellationRequested) return;
                        var image = await UiHelpers.CreateBitmapFromBytesAsync(bytes, decodePixelWidth: 320, ct: ct);
                        if (!ct.IsCancellationRequested && image is not null) display(image);
                        return;
                    }
                    catch (Exception) when (attempt == 0 && !ct.IsCancellationRequested)
                    {
                        await Task.Delay(350, ct);
                    }
                }
            }
            finally { _thumbnailSlots.Release(); }
        }
        catch (OperationCanceledException) { }
        catch (Exception ex) { System.Diagnostics.Debug.WriteLine(ex.GetType().Name); }
    }

    private void Filter_Changed(object sender, SelectionChangedEventArgs e)
    {
        if (BrowseModeCombo is null || GranularityCombo is null || FilterKindCombo is null) return;
        if (BrowseModeCombo.SelectedIndex == 0) _selectedFolder = null;
        RefreshUi();
    }

    private async void SearchBox_TextChanged(AutoSuggestBox sender, AutoSuggestBoxTextChangedEventArgs args)
    {
        var revision = ++_searchRevision;
        if (!string.IsNullOrEmpty(sender.Text)) await Task.Delay(180);
        if (revision == _searchRevision && IsLoaded) RefreshUi();
    }

    private void TileSizeSlider_ValueChanged(object sender, Microsoft.UI.Xaml.Controls.Primitives.RangeBaseValueChangedEventArgs e)
    {
        LayoutAlbum(false);
    }

    private void AlbumSizeChanged(object sender, SizeChangedEventArgs e)
    {
        if (e.NewSize.Width != e.PreviousSize.Width) LayoutAlbum(false);
    }

    private void LayoutAlbum(bool reset)
    {
        if (PhotosGridView == null || TileSizeSlider == null) return;
        _albumWidth = Math.Max(220, Math.Floor(PhotosGridView.ActualWidth) - 54);
        double targetHeight = Math.Clamp(TileSizeSlider.Value, 96, 360);
        int density = Math.Max(1, (int)Math.Round(_albumWidth / targetHeight));

        int firstVisibleIdx = Math.Max(0, (PhotosGridView.ItemsPanelRoot as ItemsStackPanel)?.FirstVisibleIndex ?? 0);
        int anchorItem = 0;
        if (!reset && firstVisibleIdx < _timelineItems.Count)
        {
            anchorItem = _timelineItems[firstVisibleIdx] switch
            {
                TimelineSectionHeaderItem hdr => hdr.FirstItemIndex,
                AlbumRow r => r.StartIndex,
                _ => 0
            };
        }

        bool regroup = reset || Math.Abs(targetHeight - _targetRowHeight) > 0.5 || _timelineItems.Count == 0 || density != _density;
        _density = density;
        _targetRowHeight = targetHeight;

        if (_tiles.Count == 0)
        {
            _rows = [];
            _timelineItems = [];
            _itemToTimelineIndex = [];
            PhotosGridView.ItemsSource = _timelineItems;
            return;
        }

        if (regroup)
        {
            // Shared Apple Photos / Immich grouped timeline engine:
            // Groups by Day / Month / Year FIRST, then computes Flickr justified rows per date group.
            var dates = new DateTimeOffset?[_tiles.Count];
            var aspects = new double[_tiles.Count];
            for (int i = 0; i < _tiles.Count; i++)
            {
                dates[i] = _tiles[i].Asset.TakenAt;
                aspects[i] = _tiles[i].Aspect;
            }

            var groups = TimelineSectionBuilder.BuildGroupedRows(dates, aspects, _activeGranularity, _albumWidth, targetHeight, spacing: 3.0);
            var items = new List<object>(groups.Count * 2);
            var allRows = new List<AlbumRow>();
            var map = new int[_tiles.Count];

            foreach (var grp in groups)
            {
                items.Add(new TimelineSectionHeaderItem(grp.GroupKey, grp.Title, grp.StartIndex, grp.Count));
                int cursor = grp.StartIndex;
                foreach (var spec in grp.Rows)
                {
                    int count = Math.Min(spec.Widths.Length, grp.StartIndex + grp.Count - cursor);
                    if (count <= 0) break;
                    var slice = new PhotoTileViewModel[count];
                    int timelinePos = items.Count;
                    for (int k = 0; k < count; k++)
                    {
                        slice[k] = _tiles[cursor + k];
                        map[cursor + k] = timelinePos;
                    }
                    var row = new AlbumRow(slice, startIndex: cursor);
                    row.ApplyJustifiedSizes(spec.Height, spec.Widths);
                    allRows.Add(row);
                    items.Add(row);
                    cursor += count;
                }
            }

            _rows = allRows.ToArray();
            _timelineItems = items;
            _itemToTimelineIndex = map;
            PhotosGridView.ItemsSource = _timelineItems;
            if (!reset && anchorItem > 0 && anchorItem < _itemToTimelineIndex.Length)
            {
                var targetIdx = _itemToTimelineIndex[anchorItem];
                if (targetIdx >= 0 && targetIdx < _timelineItems.Count)
                    PhotosGridView.ScrollIntoView(_timelineItems[targetIdx], ScrollIntoViewAlignment.Leading);
            }
        }
        else
        {
            foreach (var row in _rows) row.Layout(_albumWidth, _density);
        }
    }

    private void BackFolder_Click(object sender, RoutedEventArgs e)
    {
        _selectedFolder = null;
        RefreshUi();
    }

    private void FoldersGridView_ItemClick(object sender, ItemClickEventArgs e)
    {
        if (e.ClickedItem is PhotoFolderViewModel folder)
        {
            _selectedFolder = folder.FolderPath;
            RefreshUi();
        }
    }

    private async void AddSource_Click(object sender, RoutedEventArgs e)
    {
        if (_coordinator.SelectedSite is not { } site || _coordinator.GetClient(site.Id) is not { } client)
        {
            _coordinator.PostError("请先连接一个 OpenList 站点");
            return;
        }
        var picker = new RemoteFolderPickerDialog(client, "/")
        {
            Title = "选择要加入时光相册的云端目录",
            XamlRoot = XamlRoot
        };
        if (await picker.ShowAsync() == ContentDialogResult.Primary)
        {
            var path = picker.SelectedPath;
            _ = _coordinator.PhotoLibrary.AddSourceAndScanAsync(site.Id, path, OpenListPath.Basename(path), client);
        }
    }

    private async void ManageSources_Click(object sender, RoutedEventArgs e)
    {
        var lib = _coordinator.PhotoLibrary;
        var panel = new StackPanel { Spacing = 8, MinWidth = 420 };
        if (lib.Sources.Count == 0)
        {
            panel.Children.Add(new TextBlock { Text = "尚未添加任何相册目录。", Opacity = 0.7 });
        }
        else
        {
            foreach (var src in lib.Sources.ToList())
            {
                var row = new Grid();
                row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
                row.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
                var info = new StackPanel();
                info.Children.Add(new TextBlock { Text = src.Title, FontWeight = Microsoft.UI.Text.FontWeights.SemiBold });
                info.Children.Add(new TextBlock { Text = src.RemotePath, FontSize = 11, Opacity = 0.7 });
                row.Children.Add(info);
                var rmBtn = new Button { Content = "移除" };
                Grid.SetColumn(rmBtn, 1);
                var capturedId = src.Id;
                rmBtn.Click += async (_, _) =>
                {
                    await lib.RemoveSourceAsync(capturedId);
                    rmBtn.IsEnabled = false;
                    rmBtn.Content = "已移除";
                };
                row.Children.Add(rmBtn);
                panel.Children.Add(row);
            }
        }
        var dlg = new ContentDialog
        {
            Title = "管理相册来源目录",
            Content = panel,
            CloseButtonText = "完成",
            XamlRoot = XamlRoot
        };
        await dlg.ShowAsync();
    }

    private void Rescan_Click(object sender, RoutedEventArgs e)
    {
        var lib = _coordinator.PhotoLibrary;
        if (lib.IsScanning)
        {
            lib.CancelScan();
            return;
        }
        _ = Task.Run(async () =>
        {
            foreach (var src in lib.Sources.ToList())
            {
                var client = _coordinator.GetClient(src.SiteId);
                if (client is not null)
                    await lib.ScanSourceAsync(src, client);
            }
        });
    }

    // MARK: - Lightbox Overlay (Zoomable Image + EXIF Inspector + Instant Video Player)

    private void PhotosGridView_ItemClick(object sender, RoutedEventArgs e)
    {
        if ((sender as FrameworkElement)?.DataContext is not PhotoTileViewModel vm) return;
        _lightboxItems = _tiles.Select(t => t.Asset).ToList();
        _lightboxIndex = _lightboxItems.FindIndex(a => a.Id == vm.Asset.Id);
        if (_lightboxIndex < 0) return;

        // If tapped item is a video -> open built-in fullscreen theater / mpv immediately!
        if (vm.Asset.IsVideo)
        {
            LaunchVideoForAsset(vm.Asset);
            return;
        }

        LightboxOverlay.Visibility = Visibility.Visible;
        if (LightboxZoomViewer.ActualWidth > 0 && LightboxZoomViewer.ActualHeight > 0)
            FitLightboxStageToViewport(LightboxZoomViewer.ActualWidth, LightboxZoomViewer.ActualHeight);
        _ = LoadLightboxCurrentAsync();
    }

    private void LaunchVideoForAsset(PhotoAssetItem asset)
    {
        var client = _coordinator.GetClient(asset.SiteId);
        if (client is null) return;
        var remote = asset.ToRemoteFileItem();
        if (CinemaPlayerLauncher.ShouldPreferMpv(remote.Name) && CinemaPlayerLauncher.IsBundledMpvAvailable)
        {
            // Instant 0ms mpv launch: LocalMediaStreamProxy resolves RawUrl/Sign lazily on HTTP connect!
            var uri = _coordinator.MediaStreamProxy.RegisterPlaybackUri(client, remote);
            if (CinemaPlayerLauncher.TryLaunchMpv(uri, remote.Name)) return;
        }
        new VideoPlayerWindow(client, remote, onDownloadRequested: item => _ = DownloadPhotoAsync(asset)).ShowForOwner();
    }

    private async Task LoadLightboxCurrentAsync()
    {
        if (_lightboxIndex < 0 || _lightboxIndex >= _lightboxItems.Count) return;
        _lightboxCts?.Cancel();
        _lightboxCts = new CancellationTokenSource();
        var ct = _lightboxCts.Token;

        var asset = _lightboxItems[_lightboxIndex];
        LightboxCounterText.Text = $"{_lightboxIndex + 1} / {_lightboxItems.Count}";
        LightboxTitleText.Text = asset.Name;
        FavIcon.Glyph = asset.IsFavorite ? "\uEB52" : "\uEB51";
        PlayVideoBtn.Visibility = asset.IsVideo || asset.PairedVideoPath != null ? Visibility.Visible : Visibility.Collapsed;
        PlayVideoBtn.Content = asset.IsVideo ? "播放" : "实况";
        LightboxPrevBtn.IsEnabled = _lightboxIndex > 0;
        LightboxNextBtn.IsEnabled = _lightboxIndex < _lightboxItems.Count - 1;

        LightboxZoomViewer.ChangeView(0, 0, 1.0f, true);
        ZoomResetBtn.Content = "适应";
        UpdateExifPanel(asset);

        LightboxImage.Source = null;
        LightboxLoadingRing.IsActive = true;

        var client = _coordinator.GetClient(asset.SiteId);
        if (client is null)
        {
            LightboxLoadingRing.IsActive = false;
            return;
        }

        try
        {
            // Load EXIF lazily in background
            _ = Task.Run(async () =>
            {
                var enriched = await _coordinator.PhotoLibrary.EnsureExifLoadedAsync(asset, client, ct);
                if (!ct.IsCancellationRequested)
                    DispatcherQueue.TryEnqueue(() => { if (!ct.IsCancellationRequested) UpdateExifPanel(enriched); });
            }, ct);

            byte[]? bytes = asset.IsVideo
                ? (await ThumbnailLoaderService.Shared.LoadVideoSnapshotAsync(asset.SiteId, client, asset.ToRemoteFileItem(), ct))?.ImageBytes
                : await ThumbnailLoaderService.Shared.LoadImageBytesAsync(asset.SiteId, client, asset.ToRemoteFileItem(), preferFullImageOverSmallThumb: true, ct);
            if (bytes is not null && !ct.IsCancellationRequested)
            {
                var bitmap = await UiHelpers.CreateBitmapFromBytesAsync(bytes, ct: ct);
                if (!ct.IsCancellationRequested) LightboxImage.Source = bitmap;
            }
        }
        catch (Exception ex) when (!ct.IsCancellationRequested)
        {
            _coordinator.PostError($"照片预览失败：{ex.Message}");
        }
        catch (Exception) when (ct.IsCancellationRequested) { }
        finally
        {
            if (!ct.IsCancellationRequested) LightboxLoadingRing.IsActive = false;
        }
    }

    private void UpdateExifPanel(PhotoAssetItem asset)
    {
        ExifDateText.Text = $"拍摄时间：{asset.TakenAt.ToLocalTime():yyyy-MM-dd HH:mm:ss}";
        ExifTypeSizeText.Text = $"类型：{(asset.IsVideo ? "视频" : asset.IsLivePhoto ? "实况照片" : "照片")} · {UiHelpers.FormatBytes(asset.Size)}";
        ExifResolutionText.Text = asset.PixelWidth > 0 ? $"分辨率：{asset.PixelWidth} × {asset.PixelHeight}" : "分辨率：—";
        ExifCameraText.Text = !string.IsNullOrWhiteSpace(asset.CameraSummary) ? $"相机：{asset.CameraSummary}" : "相机：—";
        ExifExposureText.Text = !string.IsNullOrWhiteSpace(asset.ExposureSummary) ? $"曝光参数：{asset.ExposureSummary}" : "曝光参数：—";
        ExifGpsText.Text = (asset.GpsLatitude.HasValue && asset.GpsLongitude.HasValue)
            ? $"GPS：{asset.GpsLatitude:F5}, {asset.GpsLongitude:F5}"
            : "GPS：无位置信息";
        ExifOpenMapBtn.Visibility = (asset.GpsLatitude.HasValue && asset.GpsLongitude.HasValue) ? Visibility.Visible : Visibility.Collapsed;
        ExifPathText.Text = $"云端路径：{asset.RemotePath}";
    }

    private void ExifOpenMap_Click(object sender, RoutedEventArgs e)
    {
        if (_lightboxIndex < 0 || _lightboxIndex >= _lightboxItems.Count) return;
        var a = _lightboxItems[_lightboxIndex];
        if (!a.GpsLatitude.HasValue || !a.GpsLongitude.HasValue) return;
        var url = $"https://www.openstreetmap.org/?mlat={a.GpsLatitude.Value:F6}&mlon={a.GpsLongitude.Value:F6}#map=15/{a.GpsLatitude.Value:F6}/{a.GpsLongitude.Value:F6}";
        try { System.Diagnostics.Process.Start(new System.Diagnostics.ProcessStartInfo(url) { UseShellExecute = true }); } catch { }
    }

    private void ZoomLightboxAroundPoint(float nextZoom, double? anchorX = null, double? anchorY = null, bool disableAnimation = false)
    {
        nextZoom = Math.Clamp(nextZoom, 1.0f, 6.0f);
        if (nextZoom <= 1.001f)
        {
            LightboxZoomViewer.ChangeView(0, 0, 1.0f, disableAnimation);
            return;
        }
        var oldZoom = Math.Max(0.01, LightboxZoomViewer.ZoomFactor);
        var vw = LightboxZoomViewer.ViewportWidth > 0 ? LightboxZoomViewer.ViewportWidth : LightboxZoomViewer.ActualWidth;
        var vh = LightboxZoomViewer.ViewportHeight > 0 ? LightboxZoomViewer.ViewportHeight : LightboxZoomViewer.ActualHeight;
        if (vw <= 0 || vh <= 0)
        {
            LightboxZoomViewer.ChangeView(null, null, nextZoom, disableAnimation);
            return;
        }
        var ax = anchorX ?? (vw / 2.0);
        var ay = anchorY ?? (vh / 2.0);
        var contentX = (LightboxZoomViewer.HorizontalOffset + ax) / oldZoom;
        var contentY = (LightboxZoomViewer.VerticalOffset + ay) / oldZoom;
        var targetX = Math.Max(0, contentX * nextZoom - ax);
        var targetY = Math.Max(0, contentY * nextZoom - ay);
        LightboxZoomViewer.ChangeView(targetX, targetY, nextZoom, disableAnimation);
    }

    private void ZoomIn_Click(object sender, RoutedEventArgs e)
        => ZoomLightboxAroundPoint(LightboxZoomViewer.ZoomFactor + 0.5f);

    private void ZoomOut_Click(object sender, RoutedEventArgs e)
        => ZoomLightboxAroundPoint(LightboxZoomViewer.ZoomFactor - 0.5f);

    private void ZoomReset_Click(object sender, RoutedEventArgs e)
        => LightboxZoomViewer.ChangeView(0, 0, 1.0f);

    private void LightboxZoomViewer_ViewChanged(object sender, ScrollViewerViewChangedEventArgs e)
        => ZoomResetBtn.Content = LightboxZoomViewer.ZoomFactor <= 1.001f ? "适应" : $"{Math.Round(LightboxZoomViewer.ZoomFactor * 100)}%";

    private void LightboxZoomViewer_DoubleTapped(object sender, DoubleTappedRoutedEventArgs e)
    {
        if (LightboxZoomViewer.ZoomFactor > 1.05f)
        {
            LightboxZoomViewer.ChangeView(0, 0, 1.0f);
        }
        else
        {
            var pt = e.GetPosition(LightboxZoomViewer);
            ZoomLightboxAroundPoint(2.5f, pt.X, pt.Y);
        }
    }

    private void LightboxStage_ManipulationCompleted(object sender, ManipulationCompletedRoutedEventArgs e)
    {
        // Touch horizontal swipe left/right at 1x zoom flips photos naturally on ROG Flow Z13 / 幻X 2025.
        if (LightboxZoomViewer.ZoomFactor > 1.05f || _lightboxItems.Count <= 1) return;
        var dx = e.Cumulative.Translation.X;
        var dy = e.Cumulative.Translation.Y;
        if (Math.Abs(dx) > 56 && Math.Abs(dx) > Math.Abs(dy) * 1.4)
        {
            StepLightbox(dx < 0 ? 1 : -1);
            e.Handled = true;
        }
    }

    private void LightboxPrev_Click(object sender, RoutedEventArgs e) => StepLightbox(-1);
    private void LightboxNext_Click(object sender, RoutedEventArgs e) => StepLightbox(1);

    private void StepLightbox(int delta)
    {
        int next = _lightboxIndex + delta;
        if (next < 0 || next >= _lightboxItems.Count) return;
        _lightboxIndex = next;
        _ = LoadLightboxCurrentAsync();
    }

    private async void LightboxPlayVideo_Click(object sender, RoutedEventArgs e)
    {
        if (_lightboxIndex < 0 || _lightboxIndex >= _lightboxItems.Count) return;
        var asset = _lightboxItems[_lightboxIndex];
        if (asset.IsVideo) { LaunchVideoForAsset(asset); return; }
        if (asset.PairedVideoPath is not { } path || _coordinator.GetClient(asset.SiteId) is not { } client) return;
        var ct = _lightboxCts?.Token ?? CancellationToken.None;
        try
        {
            var movie = await client.GetItemAsync(path, ct: ct);
            if (ct.IsCancellationRequested) return;
            new VideoPlayerWindow(client, movie, onDownloadRequested: item => _ = DownloadPhotoAsync(new PhotoAssetItem
            {
                SiteId = asset.SiteId, RemotePath = item.Path, Size = item.Size, Name = item.Name
            })).ShowForOwner();
        }
        catch (OperationCanceledException) when (ct.IsCancellationRequested) { }
        catch (Exception ex) { _coordinator.PostError($"实况视频无法播放：{ex.Message}"); }
    }

    private async void LightboxFav_Click(object sender, RoutedEventArgs e)
    {
        if (_lightboxIndex < 0 || _lightboxIndex >= _lightboxItems.Count) return;
        var asset = _lightboxItems[_lightboxIndex];
        await _coordinator.PhotoLibrary.ToggleFavoriteAsync(asset.Id);
        FavIcon.Glyph = asset.IsFavorite ? "\uEB52" : "\uEB51";
    }

    private void LightboxDownload_Click(object sender, RoutedEventArgs e)
    {
        if (_lightboxIndex >= 0 && _lightboxIndex < _lightboxItems.Count)
            _ = DownloadPhotoAsync(_lightboxItems[_lightboxIndex]);
    }

    private async Task DownloadPhotoAsync(PhotoAssetItem asset)
    {
        try
        {
            var destDir = _coordinator.Settings.DefaultDownloadDirectory;
            Directory.CreateDirectory(destDir);
            var dest = Path.Combine(destDir, asset.Name);
            await _coordinator.TransferEngine.EnqueueDownloadAsync(asset.SiteId, asset.RemotePath, dest, asset.Size);
            _coordinator.PostInfo($"已加入下载队列：{asset.Name}");
        }
        catch (Exception ex) { _coordinator.PostError($"下载失败：{ex.Message}"); }
    }

    private void ToggleInspector_Click(object sender, RoutedEventArgs e)
        => InspectorPane.Visibility = InspectorPane.Visibility == Visibility.Visible ? Visibility.Collapsed : Visibility.Visible;

    private void CloseLightbox_Click(object sender, RoutedEventArgs e)
    {
        _lightboxCts?.Cancel();
        LightboxOverlay.Visibility = Visibility.Collapsed;
    }

    private void Page_KeyDown(object sender, KeyRoutedEventArgs e)
    {
        if (LightboxOverlay.Visibility != Visibility.Visible) return;
        switch (e.Key)
        {
            case VirtualKey.Left: StepLightbox(-1); e.Handled = true; break;
            case VirtualKey.Right: StepLightbox(1); e.Handled = true; break;
            case VirtualKey.Escape: CloseLightbox_Click(this, new RoutedEventArgs()); e.Handled = true; break;
            case VirtualKey.Add: ZoomIn_Click(this, new RoutedEventArgs()); e.Handled = true; break;
            case VirtualKey.Subtract: ZoomOut_Click(this, new RoutedEventArgs()); e.Handled = true; break;
            case VirtualKey.Number0: ZoomReset_Click(this, new RoutedEventArgs()); e.Handled = true; break;
        }
    }
}
