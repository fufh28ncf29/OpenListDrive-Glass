using System.Text.Json;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Microsoft.Web.WebView2.Core;
using OpenListDrive.App.State;
using OpenListDrive.App.Views.Dialogs;
using OpenListDrive.Core.Models;
using OpenListDrive.Core.Storage;

namespace OpenListDrive.App.Views;

public sealed record BookTileVm(RemoteFileItem File, string Kind, string FormatBadge, double ProgressPercent, string SavedCfi, SolidColorBrush SpineBrush)
{
    public string DisplayTitle => Path.GetFileNameWithoutExtension(File.Name);
    public string Subtitle => ProgressPercent > 0.5
        ? $"已读 {ProgressPercent:0}% · {UiHelpers.FormatBytes(File.Size)}"
        : UiHelpers.FormatBytes(File.Size);
}

public sealed partial class BooksPage : Page
{
    private readonly AppCoordinator _coordinator = App.Coordinator;
    private List<BookTileVm> _allBooks = new();
    private string _filter = "all";
    private RemoteFileItem? _activeBook;
    private bool _webViewInitialized;

    private static readonly Windows.UI.Color[] SpinePalette =
    {
        Windows.UI.Color.FromArgb(255, 32, 74, 135),
        Windows.UI.Color.FromArgb(255, 92, 53, 102),
        Windows.UI.Color.FromArgb(255, 29, 107, 89),
        Windows.UI.Color.FromArgb(255, 138, 62, 43),
        Windows.UI.Color.FromArgb(255, 45, 62, 86),
        Windows.UI.Color.FromArgb(255, 118, 82, 34)
    };

    public BooksPage()
    {
        InitializeComponent();
        Loaded += (_, _) => _ = LoadBookshelfAsync();
    }

    private void ShowAllBooksToggle_Click(object sender, RoutedEventArgs e) => _ = LoadBookshelfAsync();

    private void EnableShowAllBooks_Click(object sender, RoutedEventArgs e)
    {
        BooksShowAllToggle.IsChecked = true;
        _ = LoadBookshelfAsync();
    }

    private async Task LoadBookshelfAsync()
    {
        var site = _coordinator.SelectedSite;
        if (site is null) return;
        bool includeAllIndexed = BooksShowAllToggle.IsChecked == true;

        try
        {
            var (scopes, rawRows) = await Task.Run(() =>
            {
                var db = _coordinator.Database;
                var bookExts = new[] { "epub", "mobi", "azw3", "azw", "kf8", "fb2", "pdf", "txt", "md", "markdown", "cbz", "cbr" };
                var scList = db.ListLibraryScopes("books").Where(s => s.SiteId == site.Id).ToList();
                if (scList.Count == 0 && !includeAllIndexed)
                    return (scList, new List<(RemoteFileItem File, string Kind, string Badge, double Progress, string Cfi, int PaletteIdx)>());

                var progressMap = db.ListRecentProgress(site.Id, "book", 500).ToDictionary(r => r.RemotePath, StringComparer.Ordinal);
                var fileList = new List<RemoteFileItem>();
                foreach (var sc in scList)
                    fileList.AddRange(db.QueryIndexedFilesByExtensions(site.Id, sc.RootPath, bookExts, 5000));
                if (includeAllIndexed)
                    fileList.AddRange(db.QueryIndexedFilesByExtensions(site.Id, "/", bookExts, 5000));

                var files = fileList.DistinctBy(f => f.Path, StringComparer.Ordinal).ToList();
                var rows = files.Select(f =>
                {
                    var ext = Path.GetExtension(f.Name).TrimStart('.').ToLowerInvariant();
                    var kind = ext switch
                    {
                        "pdf" => "pdf",
                        "cbz" or "cbr" => "comic",
                        "txt" or "md" or "markdown" => "text",
                        _ => "ebook"
                    };
                    progressMap.TryGetValue(f.Path, out var prog);
                    return (File: f, Kind: kind, Badge: ext.ToUpperInvariant(), Progress: (prog?.PositionSec ?? 0) * 100.0, Cfi: prog?.CfiOrPage ?? "", PaletteIdx: Math.Abs(f.Name.GetHashCode()) % SpinePalette.Length);
                }).OrderByDescending(b => b.Progress > 0).ThenBy(b => Path.GetFileNameWithoutExtension(b.File.Name)).ToList();
                return (scList, rows);
            });

            // Reuse 6 cached SolidColorBrushes instead of allocating thousands on UI thread!
            var cachedBrushes = SpinePalette.Select(c => new SolidColorBrush(c)).ToArray();
            _allBooks = rawRows.Select(r => new BookTileVm(r.File, r.Kind, r.Badge, r.Progress, r.Cfi, cachedBrushes[r.PaletteIdx])).ToList();

            BooksCountBadge.Text = $"{_allBooks.Count} 本图书";
            bool showEmpty = scopes.Count == 0 && !includeAllIndexed;
            BooksEmptyPanel.Visibility = showEmpty ? Visibility.Visible : Visibility.Collapsed;
            BooksGrid.Visibility = showEmpty ? Visibility.Collapsed : Visibility.Visible;
            if (!showEmpty) ApplyFilter();
            else BooksGrid.ItemsSource = null;
        }
        catch (Exception ex)
        {
            _coordinator.PostError($"加载图书中心失败：{ex.Message}");
        }
    }

    private async void ManageBookScopes_Click(object sender, RoutedEventArgs e)
    {
        var site = _coordinator.SelectedSite;
        if (site is null) return;
        var scopes = _coordinator.Database.ListLibraryScopes("books").Where(s => s.SiteId == site.Id).ToList();
        var p = new StackPanel { Spacing = 8, MinWidth = 420 };
        if (scopes.Count == 0) p.Children.Add(new TextBlock { Text = "尚未添加任何书库目录。", Opacity = 0.72 });
        foreach (var sc in scopes)
        {
            var row = new Grid();
            row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
            row.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
            row.Children.Add(new TextBlock { Text = $"{sc.Label}（{sc.RootPath}）", VerticalAlignment = VerticalAlignment.Center, TextTrimming = TextTrimming.CharacterEllipsis });
            var rm = new Button { Content = "移除" };
            Grid.SetColumn(rm, 1);
            var id = sc.ScopeId;
            rm.Click += (_, _) => { _coordinator.Database.DeleteLibraryScope(id); rm.IsEnabled = false; rm.Content = "已移除"; };
            row.Children.Add(rm);
            p.Children.Add(row);
        }
        var dlg = new ContentDialog { Title = "管理图书中心目录", Content = p, CloseButtonText = "完成", XamlRoot = XamlRoot };
        await dlg.ShowAsync();
        await LoadBookshelfAsync();
    }

    private void ApplyFilter()
    {
        var q = BookSearchBox.Text.Trim();
        BooksGrid.ItemsSource = _allBooks.Where(b =>
            (_filter == "all" || b.Kind == _filter) &&
            (string.IsNullOrWhiteSpace(q) || b.DisplayTitle.Contains(q, StringComparison.OrdinalIgnoreCase))
        ).ToList();
    }

    private void BookFilter_Click(object sender, RoutedEventArgs e)
    {
        _filter = (sender as FrameworkElement)?.Tag as string ?? "all";
        ApplyFilter();
    }

    private void BookSearchBox_TextChanged(object sender, TextChangedEventArgs e) => ApplyFilter();
    private void RefreshBooks_Click(object sender, RoutedEventArgs e) => _ = LoadBookshelfAsync();

    private async void AddBookScope_Click(object sender, RoutedEventArgs e)
    {
        var site = _coordinator.SelectedSite;
        var client = site is null ? null : _coordinator.GetClient(site.Id);
        if (site is null || client is null) { _coordinator.PostError("请先连接 OpenList 站点"); return; }
        var picker = new RemoteFolderPickerDialog(client, "/") { XamlRoot = XamlRoot };
        if (await picker.ShowAsync() != ContentDialogResult.Primary || string.IsNullOrWhiteSpace(picker.SelectedPath)) return;
        _coordinator.Database.UpsertLibraryScope(new MetadataDatabase.LibraryScopeRow(
            Guid.NewGuid().ToString("N"), site.Id, picker.SelectedPath, "books", "local", false,
            picker.SelectedPath.TrimEnd('/').Split('/').LastOrDefault() ?? "书库",
            DateTimeOffset.UtcNow.ToUnixTimeSeconds()));
        _coordinator.PostInfo($"正在索引「{picker.SelectedPath}」到共享目录库…");
        await OpenListDrive.App.Services.MediaScraperService.EnsureScopeIndexedAsync(_coordinator.Database, site.Id, client, picker.SelectedPath);
        _coordinator.PostInfo($"已将「{picker.SelectedPath}」添加到图书中心");
        await LoadBookshelfAsync();
    }

    private async void BookTile_Click(object sender, ItemClickEventArgs e)
    {
        if (e.ClickedItem is not BookTileVm book) return;
        var site = _coordinator.SelectedSite;
        var client = site is null ? null : _coordinator.GetClient(site.Id);
        if (site is null || client is null) return;

        _activeBook = book.File;
        ReaderBookTitleText.Text = book.DisplayTitle;
        ReaderProgressBadge.Text = book.ProgressPercent > 0 ? $"已读 {book.ProgressPercent:0}%" : "正在打开…";
        ReaderOverlay.Visibility = Visibility.Visible;

        try
        {
            if (!_webViewInitialized)
            {
                await ReaderWebView.EnsureCoreWebView2Async();
                var readerDir = Path.Combine(AppContext.BaseDirectory, "Assets", "BookReader");
                ReaderWebView.CoreWebView2.SetVirtualHostNameToFolderMapping(
                    "bookreader.openlistdrive.local",
                    readerDir,
                    CoreWebView2HostResourceAccessKind.Allow);
                ReaderWebView.WebMessageReceived += ReaderWebView_WebMessageReceived;
                _webViewInitialized = true;
            }

            // Stream through our Crypt-safe LocalMediaStreamProxy (with CORS enabled)!
            var proxyUri = _coordinator.MediaStreamProxy.RegisterPlaybackUri(client, book.File);
            var url = $"https://bookreader.openlistdrive.local/glass-reader.html?url={Uri.EscapeDataString(proxyUri.ToString())}&name={Uri.EscapeDataString(book.File.Name)}&cfi={Uri.EscapeDataString(book.SavedCfi)}";
            ReaderWebView.Source = new Uri(url);
        }
        catch (Exception ex)
        {
            _coordinator.PostError($"打开阅读器失败：{ex.Message}");
            ReaderOverlay.Visibility = Visibility.Collapsed;
        }
    }

    private void ReaderWebView_WebMessageReceived(WebView2 sender, CoreWebView2WebMessageReceivedEventArgs args)
    {
        var site = _coordinator.SelectedSite;
        if (site is null || _activeBook is null) return;
        try
        {
            var json = args.TryGetWebMessageAsString();
            using var doc = JsonDocument.Parse(json);
            var cfi = doc.RootElement.TryGetProperty("cfi", out var c) ? c.GetString() ?? "" : "";
            var frac = doc.RootElement.TryGetProperty("fraction", out var f) ? f.GetDouble() : 0;
            var label = doc.RootElement.TryGetProperty("label", out var l) ? l.GetString() ?? "" : "";
            ReaderProgressBadge.Text = string.IsNullOrWhiteSpace(label) ? $"{Math.Round(frac * 100)}%" : $"{label} · {Math.Round(frac * 100)}%";
            _coordinator.Database.UpsertPlaybackProgress(new MetadataDatabase.PlaybackProgressRow(
                SiteId: site.Id,
                RemotePath: _activeBook.Path,
                Kind: "book",
                PositionSec: Math.Clamp(frac, 0, 1),
                DurationSec: 1.0,
                CfiOrPage: cfi,
                BookmarksJson: "[]",
                SubtitlePref: "",
                AudioPref: "",
                UpdatedAt: DateTimeOffset.UtcNow.ToUnixTimeSeconds()));
        }
        catch { }
    }

    private void CloseReader_Click(object sender, RoutedEventArgs e)
    {
        ReaderOverlay.Visibility = Visibility.Collapsed;
        try { ReaderWebView.Source = new Uri("about:blank"); } catch { }
        _activeBook = null;
        _ = LoadBookshelfAsync();
    }
}
