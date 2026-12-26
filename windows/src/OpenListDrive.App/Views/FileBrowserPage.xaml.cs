using System.ComponentModel;
using System.Diagnostics;
using System.Runtime.CompilerServices;
using Microsoft.UI;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Imaging;
using OpenListDrive.App.Services;
using OpenListDrive.App.State;
using OpenListDrive.App.Views.Dialogs;
using OpenListDrive.Core.Media;
using OpenListDrive.Core.Models;
using OpenListDrive.Core.Paths;
using OpenListDrive.SDK;
using OpenListDrive.Service;
using Windows.ApplicationModel.DataTransfer;
using Windows.UI;

namespace OpenListDrive.App.Views;

public sealed class FileTileViewModel : INotifyPropertyChanged
{
    public RemoteFileItem Item { get; }
    public RemoteFileItem? MatchedPosterItem { get; }
    public string Name { get; }
    public string Subtitle { get; }
    public string IconGlyph { get; }
    public string TypePill { get; }
    public string SizeDisplay { get; }
    public string ModifiedDisplay { get; }
    public string ProviderDisplay { get; }
    public SolidColorBrush BadgeBrush { get; }
    public SolidColorBrush CardBackgroundBrush { get; }
    public bool IsVideo { get; }
    public bool IsAudio { get; }
    public bool IsImage { get; }

    private string? _durationText;
    public string? DurationText
    {
        get => _durationText;
        set
        {
            _durationText = value;
            OnPropertyChanged();
            OnPropertyChanged(nameof(VideoBadgeText));
        }
    }

    private string? _resolutionText;
    public string? ResolutionText
    {
        get => _resolutionText;
        set
        {
            _resolutionText = value;
            OnPropertyChanged();
            OnPropertyChanged(nameof(CompactMeta));
        }
    }

    public string VideoBadgeText => !string.IsNullOrWhiteSpace(_durationText) ? _durationText! : TypePill;

    public string CompactMeta
    {
        get
        {
            if (Item.IsDir)
                return Item.Modified.HasValue ? $"文件夹 · {Item.Modified.Value.ToLocalTime():yyyy-MM-dd}" : "云端文件夹";

            var parts = new List<string>(3);
            if (Item.Modified.HasValue)
                parts.Add(Item.Modified.Value.ToLocalTime().ToString("yyyy-MM-dd"));
            if (!string.IsNullOrWhiteSpace(_resolutionText))
                parts.Add(_resolutionText!);
            parts.Add(SizeDisplay);
            return string.Join(" · ", parts);
        }
    }

    private BitmapImage? _thumbnailSource;
    public BitmapImage? ThumbnailSource
    {
        get => _thumbnailSource;
        set
        {
            _thumbnailSource = value;
            OnPropertyChanged();
            OnPropertyChanged(nameof(ThumbnailVisibility));
            OnPropertyChanged(nameof(FolderPlaceholderVisibility));
            OnPropertyChanged(nameof(FilePlaceholderVisibility));
            OnPropertyChanged(nameof(FolderCoverBadgeVisibility));
            OnPropertyChanged(nameof(ListFallbackIconVisibility));
        }
    }

    public Visibility ThumbnailVisibility => _thumbnailSource is not null ? Visibility.Visible : Visibility.Collapsed;
    public Visibility FolderPlaceholderVisibility => (Item.IsDir && _thumbnailSource is null) ? Visibility.Visible : Visibility.Collapsed;
    public Visibility FilePlaceholderVisibility => (!Item.IsDir && _thumbnailSource is null) ? Visibility.Visible : Visibility.Collapsed;
    public Visibility FolderCoverBadgeVisibility => (Item.IsDir && _thumbnailSource is not null) ? Visibility.Visible : Visibility.Collapsed;
    public Visibility VideoBadgeVisibility => IsVideo ? Visibility.Visible : Visibility.Collapsed;
    public Visibility ListFallbackIconVisibility => _thumbnailSource is null ? Visibility.Visible : Visibility.Collapsed;

    public bool ThumbnailLoadRequested { get; set; }
    public event PropertyChangedEventHandler? PropertyChanged;
    private void OnPropertyChanged([CallerMemberName] string? name = null)
        => PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(name));

    private static readonly SolidColorBrush VideoBackground = new(Color.FromArgb(255, 22, 23, 28));
    private static readonly Dictionary<uint, (SolidColorBrush Badge, SolidColorBrush CardBg)> BrushCache = new();

    private static (SolidColorBrush Badge, SolidColorBrush CardBg) GetBrushes(Color c)
    {
        var key = ((uint)c.R << 16) | ((uint)c.G << 8) | c.B;
        if (!BrushCache.TryGetValue(key, out var pair))
        {
            pair = (new SolidColorBrush(c), new SolidColorBrush(Color.FromArgb(22, c.R, c.G, c.B)));
            BrushCache[key] = pair;
        }
        return pair;
    }

    private static readonly HashSet<string> AudioExts = new(StringComparer.OrdinalIgnoreCase)
    {
        "mp3", "flac", "wav", "m4a", "aac", "ogg", "wma", "opus"
    };

    public FileTileViewModel(RemoteFileItem item, MediaSidecarPairing? pairing, string fallbackProvider)
    {
        Item = item;
        MatchedPosterItem = pairing?.PosterItem;
        Name = item.Name;
        var ext = OpenListPath.Extension(item.Name);
        IsVideo = !item.IsDir && MediaSidecarMatcher.IsVideoFileName(item.Name);
        IsImage = !item.IsDir && MediaSidecarMatcher.IsPosterImageFileName(item.Name);
        IsAudio = !item.IsDir && AudioExts.Contains(ext);

        SizeDisplay = item.IsDir ? "—" : UiHelpers.FormatBytes(item.Size);
        ModifiedDisplay = item.Modified?.ToLocalTime().ToString("yyyy-MM-dd HH:mm") ?? "—";
        ProviderDisplay = item.Provider ?? fallbackProvider;

        TypePill = item.IsDir ? "FOLDER" : (string.IsNullOrEmpty(ext) ? "FILE" : ext.ToUpperInvariant());
        Subtitle = pairing is not null
            ? $"智能海报封面 ({pairing.PosterItem.Name})"
            : (item.IsDir ? "云端文件夹" : $"{TypePill} • {SizeDisplay}");

        IconGlyph = item.IsDir ? "\uE8B7"
            : IsImage ? "\uE91B"
            : IsVideo ? "\uE714"
            : IsAudio ? "\uE8D6"
            : ext is "zip" or "rar" or "7z" or "tar" or "gz" ? "\uF012"
            : ext is "pdf" ? "\uEA90"
            : ext is "exe" or "msi" ? "\uE756"
            : "\uE8A5";

        var accentColor = item.IsDir ? Color.FromArgb(255, 59, 130, 246)
            : IsVideo ? Color.FromArgb(255, 99, 102, 241)
            : IsImage ? Color.FromArgb(255, 16, 185, 129)
            : IsAudio ? Color.FromArgb(255, 168, 85, 247)
            : ext is "pdf" ? Color.FromArgb(255, 239, 68, 68)
            : ext is "zip" or "rar" or "7z" ? Color.FromArgb(255, 245, 158, 11)
            : ext is "doc" or "docx" ? Color.FromArgb(255, 37, 99, 235)
            : ext is "xls" or "xlsx" ? Color.FromArgb(255, 22, 163, 74)
            : Color.FromArgb(255, 100, 116, 139);

        var (badge, cardBg) = GetBrushes(accentColor);
        BadgeBrush = badge;
        CardBackgroundBrush = IsVideo
            ? VideoBackground
            : cardBg;
    }
}

public sealed partial class FileBrowserPage : Page
{
    private readonly AppCoordinator _coordinator = App.Coordinator;
    private List<RemoteFileItem> _visibleItems = [];
    private HashSet<string> _nfoStems = new(StringComparer.OrdinalIgnoreCase);
    private readonly SemaphoreSlim _uiDecodeGate = new(2, 2);
    private List<FileTileViewModel> _tiles = [];
    private readonly Dictionary<(Guid, string), string> _folderAnchors = new();
    private Guid? _renderedSite;
    private string _renderedPath = "";
    private IReadOnlyList<RemoteFileItem>? _renderedItems;

    private void ResizeTiles(object sender, SizeChangedEventArgs args) => UpdateColumns();
    private void TilesLoaded(object sender, RoutedEventArgs args) => UpdateColumns();

    private void UpdateColumns()
    {
        if (FilesGridView.ItemsPanelRoot is not ItemsWrapGrid panel) return;
        var width = FilesGridView.ActualWidth - FilesGridView.Padding.Left - FilesGridView.Padding.Right - 16;
        if (width < 1) return;
        var columns = Math.Max(1, (int)Math.Round(width / 248));
        panel.ItemWidth = Math.Floor(width / columns);
    }

    private bool _isGridMode = true; // Default to macOS-inspired large-card GridView!
    private long _lastRenderedDirectoryRevision = -1;
    private bool _lastRenderedShowSidecars;
    private CancellationTokenSource? _thumbCts;

    public FileBrowserPage()
    {
        InitializeComponent();
        KeyDown += Page_KeyDown;
        Loaded += (_, _) =>
        {
            _coordinator.DirectoryChanged += OnDirectoryChanged;
            MediaSidecarGeneratorService.Shared.Changed += OnSidecarServiceChanged;
            RefreshUi(forceRebuild: true);
            RefreshSidecarBanner();
        };
        Unloaded += (_, _) =>
        {
            _coordinator.DirectoryChanged -= OnDirectoryChanged;
            MediaSidecarGeneratorService.Shared.Changed -= OnSidecarServiceChanged;
            _thumbCts?.Cancel();
        };
    }

    private void Page_KeyDown(object sender, KeyRoutedEventArgs e)
    {
        if (FocusManager.GetFocusedElement(XamlRoot) is TextBox or AutoSuggestBox or PasswordBox)
            return;

        var ctrl = Microsoft.UI.Input.InputKeyboardSource.GetKeyStateForCurrentThread(Windows.System.VirtualKey.Control)
            .HasFlag(Windows.UI.Core.CoreVirtualKeyStates.Down);

        if (ctrl && e.Key == Windows.System.VirtualKey.A)
        {
            SelectAllItems();
            e.Handled = true;
        }
        else if (e.Key == Windows.System.VirtualKey.Escape && GetSelectedItems().Count > 0)
        {
            ClearSelection();
            e.Handled = true;
        }
        else if (e.Key == Windows.System.VirtualKey.Delete && GetSelectedItems().Count > 0)
        {
            DeleteSelected_Click(this, new RoutedEventArgs());
            e.Handled = true;
        }
        else if (e.Key == Windows.System.VirtualKey.F2 && GetSelectedItems().Count == 1)
        {
            RenameSelected_Click(this, new RoutedEventArgs());
            e.Handled = true;
        }
    }

    private ListViewBase ActiveView => _isGridMode ? FilesGridView : FilesListView;

    private void SelectAllItems()
    {
        ActiveView.SelectAll();
        UpdateMultiSelectBar();
    }

    private void ClearSelection()
    {
        FilesGridView.SelectedItems.Clear();
        FilesListView.SelectedItems.Clear();
        if (MultiSelectToggleBtn is not null && MultiSelectToggleBtn.IsChecked == true)
        {
            MultiSelectToggleBtn.IsChecked = false;
            ApplySelectionMode(multiple: false);
        }
        UpdateMultiSelectBar();
    }

    private void ApplySelectionMode(bool multiple)
    {
        var mode = multiple ? ListViewSelectionMode.Multiple : ListViewSelectionMode.Extended;
        FilesGridView.SelectionMode = mode;
        FilesListView.SelectionMode = mode;
    }

    private void MultiSelectToggle_Click(object sender, RoutedEventArgs e)
    {
        var multiple = MultiSelectToggleBtn.IsChecked == true;
        ApplySelectionMode(multiple);
        UpdateMultiSelectBar();
    }

    private void FilesContainer_SelectionChanged(object sender, SelectionChangedEventArgs e)
        => UpdateMultiSelectBar();

    private void SelectAll_Click(object sender, RoutedEventArgs e) => SelectAllItems();
    private void ClearSelection_Click(object sender, RoutedEventArgs e) => ClearSelection();

    private void UpdateMultiSelectBar()
    {
        if (MultiSelectActionBar is null || MultiSelectCountText is null) return;
        var items = GetSelectedItems();
        var multipleOn = MultiSelectToggleBtn?.IsChecked == true;
        if (items.Count == 0 && !multipleOn)
        {
            MultiSelectActionBar.Visibility = Visibility.Collapsed;
            return;
        }
        MultiSelectActionBar.Visibility = Visibility.Visible;
        var dirCount = items.Count(i => i.IsDir);
        var fileCount = items.Count - dirCount;
        MultiSelectCountText.Text = items.Count == 0
            ? "多选模式已开启 · 点击项目勾选（桌面端亦可直接按住 Ctrl / Shift 点击多选）"
            : dirCount > 0 && fileCount > 0
                ? $"已选 {items.Count} 项（{dirCount} 个文件夹 · {fileCount} 个文件）· 按住 Ctrl / Shift 可继续增减"
                : dirCount > 0
                    ? $"已选 {dirCount} 个文件夹 · 可一键移动 / 复制到目标目录"
                    : $"已选 {fileCount} 个文件 · 按住 Ctrl / Shift 可继续增减";
    }

    private void OnSidecarServiceChanged() => DispatcherQueue.TryEnqueue(RefreshSidecarBanner);

    private void RefreshSidecarBanner()
    {
        if (SidecarStatusBar is null) return;
        var svc = MediaSidecarGeneratorService.Shared;
        BackfillSidecarsBtn.Content = svc.IsBatchRunning ? "停止补全" : "补全 NFO/海报";
        if (!svc.IsBusy && string.IsNullOrEmpty(svc.LastSummary))
        {
            SidecarStatusBar.Visibility = Visibility.Collapsed;
            return;
        }
        SidecarStatusBar.Visibility = Visibility.Visible;
        SidecarBusyRing.IsActive = svc.IsBusy;
        SidecarStatusText.Text = svc.LiveActivityLine;
        SidecarCountsText.Text = (svc.UploadedPosterCount > 0 || svc.UploadedNfoCount > 0)
            ? $"已回传 海报 {svc.UploadedPosterCount} · NFO {svc.UploadedNfoCount}"
            : "";
        StopSidecarBtn.Visibility = svc.IsBatchRunning ? Visibility.Visible : Visibility.Collapsed;
        CloseSidecarBannerBtn.Visibility = !svc.IsBusy ? Visibility.Visible : Visibility.Collapsed;
    }

    private void OnDirectoryChanged() => DispatcherQueue.TryEnqueue(() => RefreshUi(forceRebuild: false));

    private void RefreshUi(bool forceRebuild = false)
    {
        var showSidecars = ShowSidecarsCheck.IsChecked == true;
        if (!forceRebuild && _lastRenderedDirectoryRevision == _coordinator.DirectoryRevision && _lastRenderedShowSidecars == showSidecars)
            return;

        _lastRenderedDirectoryRevision = _coordinator.DirectoryRevision;
        _lastRenderedShowSidecars = showSidecars;

        CurrentPathText.Text = _coordinator.CurrentPath;
        BackBtn.IsEnabled = _coordinator.BackStack.Count > 0;
        ForwardBtn.IsEnabled = _coordinator.ForwardStack.Count > 0;
        UpBtn.IsEnabled = _coordinator.CurrentPath != "/";
        LoadingRing.IsActive = _coordinator.IsLoadingDirectory;
        ProgressStatusText.Text = _coordinator.DirectoryLoadProgressText ?? _coordinator.LocalIndexProgressText;
        BuildIndexBtn.Content = _coordinator.IsBuildingLocalIndex ? "停止索引" : "本地索引";

        var site = _coordinator.SelectedSite?.Id;
        var sameFolder = site == _renderedSite && _renderedPath == _coordinator.CurrentPath;
        var incoming = _coordinator.DirectoryItems;
        // Leave the previous surface painted while awaiting the first complete listing.
        // Block stale row actions until the new path is bound.
        var waiting = _coordinator.IsLoadingDirectory && incoming.Count == 0 && site == _renderedSite && _tiles.Count > 0;
        FilesGridView.IsHitTestVisible = FilesListView.IsHitTestVisible = !waiting;
        if (waiting)
        {
            FilesGridView.SelectedItem = FilesListView.SelectedItem = null;
            return;
        }
        if (!forceRebuild && sameFolder && _renderedItems != null &&
            (ReferenceEquals(incoming, _renderedItems) || incoming.SequenceEqual(_renderedItems)))
            return;
        var selected = sameFolder ? GetPrimarySelectedTile()?.Item.Path : null;
        _renderedItems = incoming;
        _renderedSite = site;
        _renderedPath = _coordinator.CurrentPath;
        _nfoStems = new HashSet<string>(
            incoming.Where(i => !i.IsDir && Path.GetExtension(i.Name).Equals(".nfo", StringComparison.OrdinalIgnoreCase))
                .Select(i => Path.GetFileNameWithoutExtension(i.Name)),
            StringComparer.OrdinalIgnoreCase);
        var analysis = _coordinator.AnalyzeCurrentDirectoryMedia(revealHiddenSidecars: showSidecars);
        _visibleItems = analysis.VisibleItems.ToList();

        var existingThumbs = (sameFolder ? _tiles : new List<FileTileViewModel>())
            .Where(t => t.ThumbnailSource is not null)
            .GroupBy(t => t.Item.Path)
            .ToDictionary(g => g.Key, g => g.First());

        var newTiles = _visibleItems.Select(item =>
        {
            analysis.PairingsByVideoPath.TryGetValue(item.Path, out var pairing);
            var vm = new FileTileViewModel(item, pairing, _coordinator.CurrentProvider);
            if (existingThumbs.TryGetValue(item.Path, out var prevTile) && prevTile.Item.Size == item.Size && prevTile.Item.Modified == item.Modified)
            {
                vm.ThumbnailSource = prevTile.ThumbnailSource;
                vm.DurationText = prevTile.DurationText;
                vm.ResolutionText = prevTile.ResolutionText;
                vm.ThumbnailLoadRequested = true;
            }
            return vm;
        }).ToList();

        _thumbCts?.Cancel();
        _thumbCts = new CancellationTokenSource();
        _tiles = newTiles;

        ApplyActiveViewBinding();
        var anchor = selected ?? (!sameFolder && site.HasValue
            ? _folderAnchors.GetValueOrDefault((site.Value, _renderedPath)) : null);
        if (anchor != null && _tiles.FirstOrDefault(t => t.Item.Path == anchor) is { } match)
        {
            ListViewBase view = _isGridMode ? FilesGridView : FilesListView;
            view.SelectedItem = match;
            view.ScrollIntoView(match);
            DispatcherQueue.TryEnqueue(() =>
            {
                if (ReferenceEquals(view.ItemsSource, newTiles) && view.SelectedItem == match)
                    view.ScrollIntoView(match);
            });
        }

        EmptyStatePanel.Visibility = !_coordinator.IsLoadingDirectory && _tiles.Count == 0
            ? Visibility.Visible : Visibility.Collapsed;

        var hiddenNote = analysis.HiddenSidecarPaths.Count > 0
            ? $"  •  已智能隐藏 {analysis.HiddenSidecarPaths.Count} 个 .nfo / -poster / -thumb 附属文件并加载海报大图"
            : "";
        StatusMetaText.Text = $"{_tiles.Count} 项{hiddenNote}";
        FooterIndexText.Text = $"本地目录索引：{_coordinator.LocalIndexDirectoryCount} 目录 / {_coordinator.LocalIndexItemCount} 项  •  Ctrl/Shift 点击多选移动或复制，双击预览，拖入文件直接上传";
        UpdateMultiSelectBar();
    }

    private void ApplyActiveViewBinding()
    {
        if (_isGridMode)
        {
            FilesListView.Visibility = Visibility.Collapsed;
            FilesListView.ItemsSource = null;
            FilesGridView.Visibility = Visibility.Visible;
            FilesGridView.ItemsSource = _tiles;
        }
        else
        {
            FilesGridView.Visibility = Visibility.Collapsed;
            FilesGridView.ItemsSource = null;
            FilesListView.Visibility = Visibility.Visible;
            FilesListView.ItemsSource = _tiles;
        }
    }

    /// <summary>
    /// WinUI 3 virtualization hook: loads thumbnails & folder covers strictly on-demand ONLY for cards
    /// entering the visible viewport (prevents UI freeze even in folders with 10,000+ videos/images!).
    /// </summary>
    private void FilesContainer_ContainerContentChanging(ListViewBase sender, ContainerContentChangingEventArgs args)
    {
        if (args.InRecycleQueue || args.Item is not FileTileViewModel tile) return;
        if (tile.ThumbnailLoadRequested || tile.ThumbnailSource is not null) return;
        if (_coordinator.SelectedSite is not { } site || _coordinator.GetClient(site.Id) is not { } client) return;

        var ct = _thumbCts?.Token ?? CancellationToken.None;
        if (ct.IsCancellationRequested) return;

        tile.ThumbnailLoadRequested = true;
        var siteId = site.Id;

        if (tile.MatchedPosterItem is { } poster)
        {
            _ = Task.Run(() => LoadTileImageAsync(tile, siteId, client, poster, preferFull: true, ct), ct);
        }
        else if (tile.IsVideo)
        {
            _ = Task.Run(() => LoadTileVideoSnapshotAsync(tile, siteId, client, ct), ct);
        }
        else if (tile.IsImage)
        {
            _ = Task.Run(() => LoadTileImageAsync(tile, siteId, client, tile.Item, preferFull: false, ct), ct);
        }
        else if (tile.Item.IsDir)
        {
            _ = Task.Run(() => LoadFolderCoverAsync(tile, siteId, client, ct), ct);
        }
    }

    private async Task LoadTileVideoSnapshotAsync(FileTileViewModel tile, Guid siteId, OpenListClient client, CancellationToken ct)
    {
        try
        {
            var snap = await ThumbnailLoaderService.Shared.LoadVideoSnapshotAsync(siteId, client, tile.Item, ct);
            if (ct.IsCancellationRequested || snap is null || snap.ImageBytes.Length == 0) return;

            // Auto-generate & upload `<stem>-poster.jpg` + `<stem>.nfo` back to cloud when writable!
            if (_coordinator.CanModifyCurrentDirectory)
            {
                var stem = Path.GetFileNameWithoutExtension(tile.Item.Name);
                var hasNfo = _nfoStems.Contains(stem);
                MediaSidecarGeneratorService.Shared.EnqueueAutoWriteback(
                    siteId,
                    tile.Item.ParentPath,
                    tile.Item,
                    missingPoster: true,
                    missingNfo: !hasNfo,
                    snap,
                    client,
                    _coordinator.Database,
                    canWrite: true);
            }

            DispatcherQueue.TryEnqueue(async () =>
            {
                if (ct.IsCancellationRequested) return;
                try
                {
                    var bmp = await UiHelpers.CreateBitmapFromBytesAsync(snap.ImageBytes, decodePixelWidth: 480);
                    if (bmp is not null && !ct.IsCancellationRequested)
                    {
                        tile.ThumbnailSource = bmp;
                        if (!string.IsNullOrWhiteSpace(snap.DurationText))
                            tile.DurationText = snap.DurationText;
                        if (!string.IsNullOrWhiteSpace(snap.ResolutionText))
                            tile.ResolutionText = snap.ResolutionText;
                    }
                }
                catch { }
            });
        }
        catch { }
    }

    private async Task LoadTileImageAsync(FileTileViewModel tile, Guid siteId, OpenListClient client, RemoteFileItem sourceItem, bool preferFull, CancellationToken ct)
    {
        try
        {
            var bytes = await ThumbnailLoaderService.Shared.LoadImageBytesAsync(siteId, client, sourceItem, preferFull, ct);
            if (ct.IsCancellationRequested || bytes is null || bytes.Length == 0) return;

            await _uiDecodeGate.WaitAsync(ct);
            var enqueued = DispatcherQueue.TryEnqueue(async () =>
            {
                try
                {
                    if (ct.IsCancellationRequested) return;
                    var bmp = await UiHelpers.CreateBitmapFromBytesAsync(bytes, decodePixelWidth: 360, ct: ct);
                    if (bmp is not null && !ct.IsCancellationRequested)
                        tile.ThumbnailSource = bmp;
                }
                catch { }
                finally { _uiDecodeGate.Release(); }
            });
            if (!enqueued) _uiDecodeGate.Release();
        }
        catch { }
    }

    private async Task LoadFolderCoverAsync(FileTileViewModel folderTile, Guid siteId, OpenListClient client, CancellationToken ct)
    {
        try
        {
            var cached = await _coordinator.Database.FetchCachedDirectoryListingAsync(siteId, folderTile.Item.Path, ct);
            if (ct.IsCancellationRequested || cached is null || cached.Value.Listing.Items.Count == 0) return;

            var childItems = cached.Value.Listing.Items;
            var normDir = OpenListPath.Normalize(folderTile.Item.Path);
            var depth = normDir == "/" ? 0 : normDir.Split('/', StringSplitOptions.RemoveEmptyEntries).Length;
            // Priority: explicit folder poster (`poster.jpg` / `folder.jpg` / `cover.jpg` / `*-poster` / `*-thumb`) -> first paired video poster -> first image (for depth > 1 only)
            var coverItem =
                childItems.FirstOrDefault(i => !i.IsDir && MediaSidecarMatcher.IsPosterImageFileName(i.Name)
                    && (Path.GetFileNameWithoutExtension(i.Name).ToLowerInvariant() is "poster" or "folder" or "cover"
                        || Path.GetFileNameWithoutExtension(i.Name).EndsWith("-poster", StringComparison.OrdinalIgnoreCase)
                        || Path.GetFileNameWithoutExtension(i.Name).EndsWith("-thumb", StringComparison.OrdinalIgnoreCase)))
                ?? MediaSidecarMatcher.Analyze(childItems, true, false).PairingsByVideoPath.Values.FirstOrDefault()?.PosterItem
                ?? (depth > 1 ? childItems.FirstOrDefault(i => !i.IsDir && MediaSidecarMatcher.IsPosterImageFileName(i.Name)) : null);

            if (coverItem is not null)
                await LoadTileImageAsync(folderTile, siteId, client, coverItem, preferFull: false, ct);
        }
        catch { }
    }

    private List<RemoteFileItem> GetSelectedItems()
    {
        var active = _isGridMode ? FilesGridView.SelectedItems : FilesListView.SelectedItems;
        return active.OfType<FileTileViewModel>().Select(t => t.Item).ToList();
    }

    private FileTileViewModel? GetPrimarySelectedTile()
        => (_isGridMode ? FilesGridView.SelectedItem : FilesListView.SelectedItem) as FileTileViewModel;

    private void SwitchToGridView_Click(object sender, RoutedEventArgs e)
    {
        if (_isGridMode) return;
        _isGridMode = true;
        ApplyActiveViewBinding();
    }

    private void SwitchToListView_Click(object sender, RoutedEventArgs e)
    {
        if (!_isGridMode) return;
        _isGridMode = false;
        ApplyActiveViewBinding();
    }

    private void Back_Click(object sender, RoutedEventArgs e)
    {
        if (_coordinator.BackStack.Count == 0) return;
        _coordinator.ForwardStack.Push(_coordinator.CurrentPath);
        var prev = _coordinator.BackStack.Pop();
        _ = _coordinator.LoadDirectoryAsync(prev, recordHistory: false, refresh: false);
    }

    private void Forward_Click(object sender, RoutedEventArgs e)
    {
        if (_coordinator.ForwardStack.Count == 0) return;
        _coordinator.BackStack.Push(_coordinator.CurrentPath);
        var next = _coordinator.ForwardStack.Pop();
        _ = _coordinator.LoadDirectoryAsync(next, recordHistory: false, refresh: false);
    }

    private void Up_Click(object sender, RoutedEventArgs e)
        => _ = _coordinator.LoadDirectoryAsync(OpenListPath.Parent(_coordinator.CurrentPath), recordHistory: true, refresh: false);

    private void Refresh_Click(object sender, RoutedEventArgs e)
        => _ = _coordinator.LoadDirectoryAsync(_coordinator.CurrentPath, recordHistory: false, refresh: true);

    private void SearchBox_QuerySubmitted(AutoSuggestBox sender, AutoSuggestBoxQuerySubmittedEventArgs args)
        => _ = _coordinator.SearchAsync(args.QueryText, globalScope: true);

    private void ShowSidecarsCheck_Changed(object sender, RoutedEventArgs e) => RefreshUi(forceRebuild: true);

    private void AddToPhotos_Click(object sender, RoutedEventArgs e)
    {
        var items = GetSelectedItems();
        if (_coordinator.SelectedSite is not { } site || _coordinator.GetClient(site.Id) is not { } client || items.Count != 1 || !items[0].IsDir)
        {
            _coordinator.PostError("请选择一个云端相册文件夹");
            return;
        }
        var dir = items[0];
        _ = _coordinator.PhotoLibrary.AddSourceAndScanAsync(site.Id, dir.Path, dir.Name, client);
        App.MainAppWindow?.NavigateToTag("photos");
    }

    private void BuildLocalIndex_Click(object sender, RoutedEventArgs e)
    {
        if (_coordinator.IsBuildingLocalIndex) _coordinator.StopLocalDirectoryIndexing();
        else _coordinator.StartLocalDirectoryIndexing(_coordinator.CurrentPath);
    }

    private void BackfillSidecars_Click(object sender, RoutedEventArgs e)
    {
        var svc = MediaSidecarGeneratorService.Shared;
        if (svc.IsBatchRunning)
        {
            svc.StopBatch();
            return;
        }
        StartSidecarBackfillForPath(_coordinator.CurrentPath);
    }

    private void StartSidecarBackfillForPath(string rootPath)
    {
        if (_coordinator.SelectedSite is not { } site || site.IsWebDav || _coordinator.GetClient(site.Id) is not { } client)
        {
            _coordinator.PostError("请先连接一个 OpenList 站点再执行视频 NFO/海报补全");
            return;
        }
        MediaSidecarGeneratorService.Shared.StartFullDriveBackfill(
            site, client, _coordinator.Database, rootPath,
            updatedDir =>
            {
                if (OpenListPath.Normalize(_coordinator.CurrentPath).Equals(OpenListPath.Normalize(updatedDir), StringComparison.OrdinalIgnoreCase))
                    DispatcherQueue.TryEnqueue(() => _ = _coordinator.LoadDirectoryAsync(_coordinator.CurrentPath, recordHistory: false, refresh: true));
            });
    }

    private void GenerateSidecarsContext_Click(object sender, RoutedEventArgs e)
    {
        var tile = GetPrimarySelectedTile();
        if (tile is null) return;
        if (tile.Item.IsDir)
        {
            StartSidecarBackfillForPath(tile.Item.Path);
            return;
        }
        if (!tile.IsVideo)
        {
            _coordinator.PostError("请选择一个视频文件或包含视频的文件夹");
            return;
        }
        if (_coordinator.SelectedSite is not { } site || site.IsWebDav || _coordinator.GetClient(site.Id) is not { } client)
        {
            _coordinator.PostError("请先连接一个 OpenList 站点");
            return;
        }
        MediaSidecarGeneratorService.Shared.GenerateForSingleVideo(
            site, _coordinator.CurrentPath, tile.Item, client, _coordinator.Database,
            updatedDir => DispatcherQueue.TryEnqueue(() => _ = _coordinator.LoadDirectoryAsync(_coordinator.CurrentPath, recordHistory: false, refresh: true)));
    }

    private void SidecarAutoCheck_Changed(object sender, RoutedEventArgs e)
    {
        if (SidecarAutoCheck is not null)
            MediaSidecarGeneratorService.Shared.AutoWritebackEnabled = SidecarAutoCheck.IsChecked == true;
    }

    private void StopSidecarBtn_Click(object sender, RoutedEventArgs e)
        => MediaSidecarGeneratorService.Shared.StopBatch();

    private void CloseSidecarBanner_Click(object sender, RoutedEventArgs e)
        => MediaSidecarGeneratorService.Shared.ClearSummary();

    private void FilesContainer_RightTapped(object sender, RightTappedRoutedEventArgs e)
    {
        if ((e.OriginalSource as FrameworkElement)?.DataContext is FileTileViewModel tile)
        {
            var view = ActiveView;
            // CRITICAL Windows Explorer behavior: if the right-clicked item is ALREADY part of
            // a Ctrl/Shift multi-selection, KEEP the entire selection intact instead of wiping it!
            if (!view.SelectedItems.Contains(tile))
            {
                view.SelectedItems.Clear();
                view.SelectedItem = tile;
            }
            UpdateMultiSelectBar();
        }
    }

    private async void FilesContainer_Tapped(object sender, TappedRoutedEventArgs e)
    {
        // When touch multi-select checkbox mode is enabled, let ListView/GridView handle checkbox toggle!
        if (MultiSelectToggleBtn?.IsChecked == true)
            return;
        // Touch & Pen devices (e.g., ROG Flow Z13 / 幻X 2025 tablet mode): single tap opens directly!
        // Mouse/trackpad keeps classic desktop selection (Ctrl+Click / Shift+Click) + double-click behavior.
        if (e.PointerDeviceType is not (Microsoft.UI.Input.PointerDeviceType.Touch or Microsoft.UI.Input.PointerDeviceType.Pen))
            return;
        if ((e.OriginalSource as FrameworkElement)?.DataContext is not FileTileViewModel tile)
            return;
        if (_isGridMode) FilesGridView.SelectedItem = tile;
        else FilesListView.SelectedItem = tile;
        e.Handled = true;
        await OpenSelectedTileAsync();
    }

    private async void FilesContainer_DoubleTapped(object sender, DoubleTappedRoutedEventArgs e)
        => await OpenSelectedTileAsync();

    private async void OpenSelectedContext_Click(object sender, RoutedEventArgs e)
        => await OpenSelectedTileAsync();

    private void PlayWithMpvContext_Click(object sender, RoutedEventArgs e)
    {
        var tile = GetPrimarySelectedTile();
        if (tile is null || tile.Item.IsDir || (!tile.IsVideo && !tile.IsAudio))
        {
            _coordinator.PostError("请选择一个视频或音频文件");
            return;
        }
        if (_coordinator.SelectedSite is not { } site || _coordinator.GetClient(site.Id) is not { } client)
        {
            _coordinator.PostError("请先连接 OpenList 站点");
            return;
        }
        try
        {
            // Instant 0ms launch: LocalMediaStreamProxy resolves RawUrl/Sign lazily on HTTP connect!
            var streamUri = _coordinator.MediaStreamProxy.RegisterPlaybackUri(client, tile.Item);
            var subs = CinemaPlayerLauncher.CollectSiblingSubtitleUris(client, tile.Item, _coordinator.DirectoryItems);
            if (!CinemaPlayerLauncher.TryLaunchMpv(streamUri, tile.Item.Name, subs))
            {
                var win = new VideoPlayerWindow(client, tile.Item, _coordinator.DirectoryItems, item => _ = DownloadItemsAsync([item]));
                win.ShowForOwner();
            }
        }
        catch (Exception ex)
        {
            _coordinator.PostError($"启动影院播放失败：{ex.Message}");
        }
    }

    private async Task OpenSelectedTileAsync()
    {
        var tile = GetPrimarySelectedTile();
        if (tile is null) return;

        // 1. Folder -> open directory
        if (tile.Item.IsDir)
        {
            if (_renderedSite is Guid parentSite)
                _folderAnchors[(parentSite, _renderedPath)] = tile.Item.Path;
            await _coordinator.LoadDirectoryAsync(tile.Item.Path, recordHistory: true, refresh: false);
            return;
        }

        if (_coordinator.SelectedSite is { } site && _coordinator.GetClient(site.Id) is { } client)
        {
            // Use the same reader and progress store as the bookshelf. Explicit download stays separate.
            if (BooksPage.SupportsInline(tile.Item.Name))
            {
                if (ReaderHost.Children.Count > 0) return;
                var reader = new BooksPage { PreviewOnly = true };
                void Dismiss()
                {
                    ReaderHost.Children.Clear();
                    ReaderHost.Visibility = Visibility.Collapsed;
                }
                reader.ReturnToFiles = Dismiss;
                ReaderHost.Children.Add(reader);
                ReaderHost.Visibility = Visibility.Visible;
                try
                {
                    var progress = await Task.Run(() => _coordinator.Database.ListRecentProgress(site.Id, "book", 500)
                        .FirstOrDefault(p => p.RemotePath == tile.Item.Path));
                    if (_coordinator.SelectedSite?.Id != site.Id) { Dismiss(); return; }
                    await reader.OpenDocumentAsync(tile.Item, progress?.CfiOrPage ?? "", (progress?.PositionSec ?? 0) * 100);
                }
                catch (Exception ex) { Dismiss(); _coordinator.PostError($"预览失败：{ex.Message}"); }
                return;
            }
            // 2. Image -> Gallery with Left/Right prev/next navigation!
            if (tile.IsImage)
            {
                var images = _visibleItems.Where(i => !i.IsDir && MediaSidecarMatcher.IsPosterImageFileName(i.Name)).ToList();
                var idx = images.FindIndex(i => i.Path == tile.Item.Path);
                if (idx >= 0)
                {
                    var dlg = new MediaGalleryDialog(client, images, idx, site.Id, _coordinator.DirectoryItems.ToArray(),
                        movie => new VideoPlayerWindow(client, movie, _coordinator.DirectoryItems,
                            item => _ = DownloadItemsAsync([item])).ShowForOwner()) { XamlRoot = XamlRoot };
                    await dlg.ShowAsync();
                    return;
                }
            }

            // 3. Audio -> App-level continuous folder playback with floating Liquid Glass Mini-Player & SMTC!
            if (tile.IsAudio)
            {
                AudioPlaybackService.Shared.PlayFromFolder(site.Id, client, _visibleItems, tile.Item);
                return;
            }

            // 4. Video -> Sleek standalone Theater Window (or instant 0ms bundled mpv for MKV/HEVC/TS containers)
            if (tile.IsVideo)
            {
                if (CinemaPlayerLauncher.ShouldPreferMpv(tile.Item.Name) && CinemaPlayerLauncher.IsBundledMpvAvailable)
                {
                    var streamUri = _coordinator.MediaStreamProxy.RegisterPlaybackUri(client, tile.Item);
                    var subs = CinemaPlayerLauncher.CollectSiblingSubtitleUris(client, tile.Item, _coordinator.DirectoryItems);
                    if (CinemaPlayerLauncher.TryLaunchMpv(streamUri, tile.Item.Name, subs))
                        return;
                }

                var playerWindow = new VideoPlayerWindow(client, tile.Item, _coordinator.DirectoryItems, item => _ = DownloadItemsAsync([item]));
                playerWindow.ShowForOwner();
                return;
            }
        }

        // 4. Other files: if already downloaded in DefaultDownloadDirectory with matching size, open directly; else download!
        var localCandidate = Path.Combine(_coordinator.Settings.DefaultDownloadDirectory, tile.Item.Name);
        if (File.Exists(localCandidate) && new FileInfo(localCandidate).Length == tile.Item.Size)
        {
            try
            {
                Process.Start(new ProcessStartInfo(localCandidate) { UseShellExecute = true });
                return;
            }
            catch { }
        }
        await DownloadItemsAsync([tile.Item]);
    }

    private async void UploadFiles_Click(object sender, RoutedEventArgs e)
    {
        if (_coordinator.SelectedSite is not { } site) return;
        var files = await UiHelpers.PickFilesAsync();
        foreach (var file in files)
            await _coordinator.TransferEngine.EnqueueUploadAsync(file, site.Id, OpenListPath.Join(_coordinator.CurrentPath, Path.GetFileName(file)));
        if (files.Count > 0) _coordinator.PostInfo($"已将 {files.Count} 个文件加入上传队列");
    }

    private async void UploadFolder_Click(object sender, RoutedEventArgs e)
    {
        if (_coordinator.SelectedSite is not { } site) return;
        var folder = await UiHelpers.PickFolderAsync();
        if (string.IsNullOrEmpty(folder)) return;
        var count = await _coordinator.TransferEngine.EnqueueFolderUploadAsync(folder, site.Id, _coordinator.CurrentPath, _coordinator.Settings.DefaultIgnorePatterns);
        _coordinator.PostInfo($"已将文件夹内 {count} 个文件加入上传队列");
    }

    private async void NewFolder_Click(object sender, RoutedEventArgs e)
    {
        if (_coordinator.SelectedSite is not { } site || _coordinator.GetClient(site.Id) is not { } client) return;
        var box = new TextBox { PlaceholderText = "输入新文件夹名称" };
        var dlg = new ContentDialog
        {
            Title = "新建云端文件夹",
            Content = box,
            PrimaryButtonText = "创建",
            CloseButtonText = "取消",
            DefaultButton = ContentDialogButton.Primary,
            XamlRoot = XamlRoot
        };
        if (await dlg.ShowAsync() == ContentDialogResult.Primary && !string.IsNullOrWhiteSpace(box.Text))
        {
            try
            {
                await client.MkdirAsync(OpenListPath.Join(_coordinator.CurrentPath, box.Text.Trim()));
                await _coordinator.LoadDirectoryAsync(_coordinator.CurrentPath, recordHistory: false, refresh: true);
            }
            catch (Exception ex) { _coordinator.PostError($"新建文件夹失败：{ex.Message}"); }
        }
    }

    private async void DownloadSelected_Click(object sender, RoutedEventArgs e)
        => await DownloadItemsAsync(GetSelectedItems());

    private async Task DownloadItemsAsync(IReadOnlyList<RemoteFileItem> items)
    {
        if (_coordinator.SelectedSite is not { } site || items.Count == 0) return;
        Directory.CreateDirectory(_coordinator.Settings.DefaultDownloadDirectory);

        var fileCount = 0;
        var folderCount = 0;
        var folders = items.Where(i => i.IsDir).ToList();
        var files = items.Where(i => !i.IsDir).ToList();

        if (folders.Count > 0)
        {
            var label = folders.Count == 1 ? $"「{folders[0].Name}」" : $"{folders.Count} 个文件夹";
            _coordinator.PostInfo($"正在扫描文件夹 {label} 并加入递归下载队列…");
        }

        try
        {
            foreach (var item in files)
            {
                var dest = Path.Combine(
                    _coordinator.Settings.DefaultDownloadDirectory,
                    OpenListDrive.Core.Paths.WindowsNtfsPathGuard.SanitizeForNtfs(item.Name));
                await _coordinator.TransferEngine.EnqueueDownloadAsync(site.Id, item.Path, dest, item.Size);
                fileCount++;
            }

            foreach (var dir in folders)
            {
                var added = await _coordinator.TransferEngine.EnqueueFolderDownloadAsync(
                    site.Id,
                    dir.Path,
                    _coordinator.Settings.DefaultDownloadDirectory);
                fileCount += added;
                folderCount++;
            }

            if (fileCount > 0)
            {
                var scopeText = folderCount > 0 ? $"{folderCount} 个文件夹（共 {fileCount} 个文件）" : $"{fileCount} 个文件";
                _coordinator.PostInfo($"已将 {scopeText} 加入下载队列 → {_coordinator.Settings.DefaultDownloadDirectory}（完成后可在传输中心双击打开或右键定位目录）");
            }
            else if (folderCount > 0)
            {
                _coordinator.PostInfo($"所选文件夹为空，已在本地创建目录 → {_coordinator.Settings.DefaultDownloadDirectory}");
            }
        }
        catch (Exception ex)
        {
            _coordinator.PostError($"加入下载队列失败：{ex.Message}");
        }
    }

    private async void ShareSelected_Click(object sender, RoutedEventArgs e)
    {
        if (_coordinator.SelectedSite is not { } site || GetPrimarySelectedTile() is not { } row) return;
        var pwdBox = new PasswordBox { PlaceholderText = "可选：设置分享提取密码" };
        var hoursBox = new NumberBox { Header = "有效期（小时，0 为永久）", Minimum = 0, Maximum = 8760, Value = 24 };
        var maxDlBox = new NumberBox { Header = "最大下载次数（0 为不限）", Minimum = 0, Maximum = 10000, Value = 0 };
        var directCheck = new CheckBox { Content = "优先使用网盘直链（无密码/过期限制时）" };

        var panel = new StackPanel { Spacing = 10 };
        panel.Children.Add(new TextBlock { Text = $"分享对象：{row.Item.Path}", TextWrapping = TextWrapping.Wrap });
        panel.Children.Add(pwdBox);
        panel.Children.Add(hoursBox);
        panel.Children.Add(maxDlBox);
        panel.Children.Add(directCheck);

        var dlg = new ContentDialog
        {
            Title = "创建文件分享链接",
            Content = panel,
            PrimaryButtonText = "生成链接与二维码",
            CloseButtonText = "取消",
            DefaultButton = ContentDialogButton.Primary,
            XamlRoot = XamlRoot
        };
        if (await dlg.ShowAsync() != ContentDialogResult.Primary) return;

        try
        {
            var expires = hoursBox.Value > 0 ? TimeSpan.FromHours(hoursBox.Value) : (TimeSpan?)null;
            var result = await _coordinator.ShareService.CreateShareAsync(
                new ShareCreationRequest(site, row.Item, pwdBox.Password, expires, (int)maxDlBox.Value, true, directCheck.IsChecked == true),
                _coordinator.Settings);
            await _coordinator.RefreshSnapshotsAsync();
            UiHelpers.CopyToClipboard(result.Record.ShareUrl);

            var msg = $"链接已复制：{result.Record.ShareUrl}\n范围：{result.Record.ScopeDisplayName}";
            if (!string.IsNullOrEmpty(result.ReachabilityWarning))
                msg += $"\n⚠️ {result.ReachabilityWarning}";
            _coordinator.PostInfo(msg);
        }
        catch (Exception ex) { _coordinator.PostError($"创建分享失败：{ex.Message}"); }
    }

    private async void MoveSelected_Click(object sender, RoutedEventArgs e)
        => await MoveOrCopySelectedToFolderAsync(move: true);

    private async void CopySelected_Click(object sender, RoutedEventArgs e)
        => await MoveOrCopySelectedToFolderAsync(move: false);

    private static string TopMountSegment(string remotePath)
    {
        var norm = OpenListPath.Normalize(remotePath).Trim('/');
        if (string.IsNullOrEmpty(norm)) return "";
        var slash = norm.IndexOf('/');
        return slash < 0 ? norm : norm[..slash];
    }

    private async Task MoveOrCopySelectedToFolderAsync(bool move)
    {
        if (_coordinator.SelectedSite is not { } site || _coordinator.GetClient(site.Id) is not { } client)
        {
            _coordinator.PostError("请先连接 OpenList 站点");
            return;
        }
        var items = GetSelectedItems();
        if (items.Count == 0)
        {
            _coordinator.PostInfo("请先按住 Ctrl / Shift 点击选择要操作的文件夹或文件（或点击顶部「多选」按钮）");
            return;
        }

        var blockedDirs = move
            ? items.Where(i => i.IsDir).Select(i => i.Path).ToList()
            : [];

        var picker = new CloudFolderPickerDialog(
            client,
            _coordinator.CurrentPath,
            title: move ? $"移动已选的 {items.Count} 项到目录…" : $"复制已选的 {items.Count} 项到目录…",
            primaryButtonText: move ? "移动到此目录" : "复制到此目录",
            blockedSourceDirs: blockedDirs)
        {
            XamlRoot = XamlRoot
        };

        if (await picker.ShowAsync() != ContentDialogResult.Primary)
            return;

        var dstDir = OpenListPath.Normalize(picker.SelectedFolderPath);
        if (site.IsPathProtectedReadOnly(dstDir))
        {
            _coordinator.PostError("目标目录已启用只读保护，禁止写入");
            return;
        }

        if (move && items.Any(i => i.IsDir && (dstDir.Equals(i.Path, StringComparison.OrdinalIgnoreCase)
            || dstDir.StartsWith(i.Path + "/", StringComparison.OrdinalIgnoreCase))))
        {
            _coordinator.PostError("不能将文件夹移动到自身或其子目录中");
            return;
        }

        var grouped = items.GroupBy(i => OpenListPath.Normalize(i.ParentPath)).ToList();
        var dstTop = TopMountSegment(dstDir);
        var serverDone = 0;
        var crossDriveQueued = 0;

        try
        {
            foreach (var group in grouped)
            {
                var srcDir = group.Key;
                var list = group.ToList();
                if (move && srcDir.Equals(dstDir, StringComparison.OrdinalIgnoreCase))
                    continue;

                var sameStorage = !string.IsNullOrEmpty(dstTop)
                    && string.Equals(TopMountSegment(srcDir), dstTop, StringComparison.OrdinalIgnoreCase);

                if (sameStorage)
                {
                    try
                    {
                        var names = list.Select(i => i.Name).ToList();
                        if (move)
                            await client.MoveAsync(srcDir, dstDir, names);
                        else
                            await client.CopyAsync(srcDir, dstDir, names);

                        serverDone += list.Count;
                        _coordinator.InvalidateRemoteDirectoryCache(site.Id, srcDir);
                        _coordinator.InvalidateRemoteDirectoryCache(site.Id, dstDir);
                        continue;
                    }
                    catch (Exception ex)
                    {
                        // If underlying driver rejects server-side move/copy, fall back cleanly to verified cross-drive pipeline!
                        OpenListDrive.Core.Logging.DiagnosticLogger.Shared.Warn("FileBrowser",
                            $"Server-side {(move ? "move" : "copy")} '{srcDir}' -> '{dstDir}' failed ({ex.Message}); falling back to TransferEngine.");
                    }
                }

                // Cross-storage or driver fallback -> verified TransferEngine copy / move!
                foreach (var item in list)
                {
                    if (item.IsDir)
                    {
                        crossDriveQueued += await _coordinator.TransferEngine.EnqueueCrossDriveFolderAsync(
                            site.Id, item.Path, site.Id, dstDir,
                            deleteSourceAfterVerifiedCopy: move,
                            origin: TransferOrigin.FileBrowser,
                            originDetail: move ? $"跨盘移动 → {dstDir}" : $"跨盘复制 → {dstDir}");
                    }
                    else
                    {
                        await _coordinator.TransferEngine.EnqueueCrossDriveAsync(
                            site.Id, item.Path, site.Id, OpenListPath.Join(dstDir, item.Name),
                            deleteSourceAfterVerifiedCopy: move,
                            totalBytes: item.Size,
                            origin: TransferOrigin.FileBrowser,
                            originDetail: move ? $"跨盘移动 → {dstDir}" : $"跨盘复制 → {dstDir}");
                        crossDriveQueued++;
                    }
                }
            }

            ClearSelection();
            if (serverDone > 0)
            {
                await _coordinator.LoadDirectoryAsync(_coordinator.CurrentPath, recordHistory: false, refresh: true);
                _coordinator.PostInfo($"已{(move ? "移动" : "复制")} {serverDone} 项到 {dstDir}");
            }
            if (crossDriveQueued > 0)
            {
                _coordinator.PostInfo($"检测到跨网盘操作，已将 {crossDriveQueued} 个文件加入「任务中心」安全{(move ? "迁移" : "复制")}队列 → {dstDir}");
            }
        }
        catch (Exception ex)
        {
            _coordinator.PostError($"{(move ? "移动" : "复制")}失败：{ex.Message}");
        }
    }

    private async void CopyToCloudDrive_Click(object sender, RoutedEventArgs e)
        => await TransferSelectedToCloudDriveAsync(move: false);

    private async void MoveToCloudDrive_Click(object sender, RoutedEventArgs e)
        => await TransferSelectedToCloudDriveAsync(move: true);

    private async Task TransferSelectedToCloudDriveAsync(bool move)
    {
        if (_coordinator.SelectedSite is not { } srcSite) return;
        var items = GetSelectedItems();
        if (items.Count == 0) return;

        var drives = await _coordinator.GetConfiguredCloudDrivesAsync(srcSite.Id);
        var driveCombo = new ComboBox
        {
            Header = "选择目标云盘（已自动读取配置好的存储挂载点）",
            HorizontalAlignment = HorizontalAlignment.Stretch,
            ItemsSource = drives.Select(d => d.DisplayName).ToList(),
            SelectedIndex = drives.Count > 1 ? 1 : 0
        };
        var subFolderBox = new TextBox
        {
            Header = "可选子目录（留空则直接放入所选云盘根目录）",
            PlaceholderText = "例如：备份/2026"
        };

        var panel = new StackPanel { Spacing = 10 };
        panel.Children.Add(new TextBlock
        {
            Text = $"已选择 {items.Count} 个项目（支持文件与整个文件夹递归{(move ? "迁移" : "复制")}，任务进度将在「任务中心」实时展示）。",
            TextWrapping = TextWrapping.Wrap,
            Opacity = 0.8
        });
        panel.Children.Add(driveCombo);
        panel.Children.Add(subFolderBox);

        var dlg = new ContentDialog
        {
            Title = move ? "移动到其他云盘" : "复制到其他云盘",
            Content = panel,
            PrimaryButtonText = move ? "开始迁移" : "开始复制",
            CloseButtonText = "取消",
            DefaultButton = ContentDialogButton.Primary,
            XamlRoot = XamlRoot
        };
        if (await dlg.ShowAsync() != ContentDialogResult.Primary || driveCombo.SelectedIndex < 0) return;

        var baseMount = drives[driveCombo.SelectedIndex].MountPath;
        var sub = subFolderBox.Text.Trim().Trim('/');
        var targetParent = string.IsNullOrEmpty(sub) ? baseMount : OpenListPath.Join(baseMount, sub);

        try
        {
            var queued = 0;
            foreach (var item in items)
            {
                if (item.IsDir)
                {
                    queued += await _coordinator.TransferEngine.EnqueueCrossDriveFolderAsync(
                        srcSite.Id, item.Path, srcSite.Id, targetParent, deleteSourceAfterVerifiedCopy: move,
                        origin: TransferOrigin.FileBrowser,
                        originDetail: move ? $"跨盘迁移 → {baseMount}" : $"跨盘复制 → {baseMount}");
                }
                else
                {
                    await _coordinator.TransferEngine.EnqueueCrossDriveAsync(
                        srcSite.Id, item.Path, srcSite.Id, OpenListPath.Join(targetParent, item.Name),
                        deleteSourceAfterVerifiedCopy: move, totalBytes: item.Size,
                        origin: TransferOrigin.FileBrowser,
                        originDetail: move ? $"跨盘迁移 → {baseMount}" : $"跨盘复制 → {baseMount}");
                    queued++;
                }
            }
            _coordinator.PostInfo($"已将 {queued} 个文件加入「任务中心」{(move ? "跨盘迁移" : "跨盘复制")}队列 → {targetParent}");
        }
        catch (Exception ex)
        {
            _coordinator.PostError($"创建跨盘任务失败：{ex.Message}");
        }
    }

    private async void RenameSelected_Click(object sender, RoutedEventArgs e)
    {
        if (_coordinator.SelectedSite is not { } site || _coordinator.GetClient(site.Id) is not { } client) return;
        if (GetPrimarySelectedTile() is not { } row) return;
        var box = new TextBox { Text = row.Item.Name };
        var dlg = new ContentDialog
        {
            Title = "重命名",
            Content = box,
            PrimaryButtonText = "确定",
            CloseButtonText = "取消",
            XamlRoot = XamlRoot
        };
        if (await dlg.ShowAsync() == ContentDialogResult.Primary && !string.IsNullOrWhiteSpace(box.Text))
        {
            try
            {
                await client.RenameAsync(row.Item.Path, box.Text.Trim());
                await _coordinator.LoadDirectoryAsync(_coordinator.CurrentPath, recordHistory: false, refresh: true);
            }
            catch (Exception ex) { _coordinator.PostError($"重命名失败：{ex.Message}"); }
        }
    }

    private async void DeleteSelected_Click(object sender, RoutedEventArgs e)
    {
        if (_coordinator.SelectedSite is not { } site || _coordinator.GetClient(site.Id) is not { } client) return;
        var items = GetSelectedItems();
        if (items.Count == 0) return;

        var dlg = new ContentDialog
        {
            Title = "确认删除云端文件",
            Content = $"确定要删除选中的 {items.Count} 个云端项目吗？此操作无法撤销。",
            PrimaryButtonText = "删除",
            CloseButtonText = "取消",
            XamlRoot = XamlRoot
        };
        if (await dlg.ShowAsync() == ContentDialogResult.Primary)
        {
            try
            {
                await client.RemoveAsync(_coordinator.CurrentPath, items.Select(i => i.Name));
                await _coordinator.LoadDirectoryAsync(_coordinator.CurrentPath, recordHistory: false, refresh: true);
            }
            catch (Exception ex) { _coordinator.PostError($"删除失败：{ex.Message}"); }
        }
    }

    private void Page_DragOver(object sender, DragEventArgs e)
    {
        if (e.DataView.Contains(StandardDataFormats.StorageItems))
            e.AcceptedOperation = DataPackageOperation.Copy;
    }

    private async void Page_Drop(object sender, DragEventArgs e)
    {
        if (_coordinator.SelectedSite is not { } site || !e.DataView.Contains(StandardDataFormats.StorageItems)) return;
        var storageItems = await e.DataView.GetStorageItemsAsync();
        var count = 0;
        foreach (var si in storageItems)
        {
            if (Directory.Exists(si.Path))
                count += await _coordinator.TransferEngine.EnqueueFolderUploadAsync(si.Path, site.Id, _coordinator.CurrentPath, _coordinator.Settings.DefaultIgnorePatterns);
            else if (File.Exists(si.Path))
            {
                await _coordinator.TransferEngine.EnqueueUploadAsync(si.Path, site.Id, OpenListPath.Join(_coordinator.CurrentPath, Path.GetFileName(si.Path)));
                count++;
            }
        }
        if (count > 0) _coordinator.PostInfo($"已通过拖拽加入 {count} 个上传任务");
    }
}

// Natural-width command rows wrap as the host window or DPI changes.
public sealed partial class CommandWrapPanel : Panel
{
    protected override Windows.Foundation.Size MeasureOverride(Windows.Foundation.Size available)
        => LayoutCommands(available.Width, false);
    protected override Windows.Foundation.Size ArrangeOverride(Windows.Foundation.Size finalSize)
    {
        LayoutCommands(finalSize.Width, true);
        return finalSize;
    }

    private Windows.Foundation.Size LayoutCommands(double width, bool arrange)
    {
        double x = 0, y = 0, height = 0, used = 0;
        foreach (var element in Children)
        {
            if (element.Visibility == Visibility.Collapsed) continue;
            if (!arrange) element.Measure(new Windows.Foundation.Size(width, double.PositiveInfinity));
            var size = element.DesiredSize;
            if (x > 0 && x + size.Width > width)
            {
                y += height + 6;
                x = height = 0;
            }
            if (arrange) element.Arrange(new Windows.Foundation.Rect(x, y, size.Width, size.Height));
            height = Math.Max(height, size.Height);
            used = Math.Max(used, x + size.Width);
            x += size.Width + 8;
        }
        return new Windows.Foundation.Size(used, y + height);
    }
}
