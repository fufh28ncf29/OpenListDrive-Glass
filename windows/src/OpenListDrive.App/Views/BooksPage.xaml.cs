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
        Loaded += (_, _) => LoadBookshelf();
    }

    private void LoadBookshelf()
    {
        var site = _coordinator.SelectedSite;
        if (site is null) return;

        try
        {
            var db = _coordinator.Database;
            var bookExts = new[] { "epub", "mobi", "azw3", "azw", "kf8", "fb2", "pdf", "txt", "md", "markdown", "cbz", "cbr" };
            var scopes = db.ListLibraryScopes("books").Where(s => s.SiteId == site.Id).ToList();
            var progressMap = db.ListRecentProgress(site.Id, "book", 500).ToDictionary(r => r.RemotePath, StringComparer.Ordinal);

            // Zero duplicate DB: directly query existing `dir_index_entries`!
            var files = scopes.Count > 0
                ? scopes.SelectMany(s => db.QueryIndexedFilesByExtensions(site.Id, s.RootPath, bookExts, 5000)).DistinctBy(f => f.Path).ToList()
                : db.QueryIndexedFilesByExtensions(site.Id, "/", bookExts, 5000);

            _allBooks = files.Select(f =>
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
                var color = SpinePalette[Math.Abs(f.Name.GetHashCode()) % SpinePalette.Length];
                return new BookTileVm(f, kind, ext.ToUpperInvariant(), (prog?.PositionSec ?? 0) * 100.0, prog?.CfiOrPage ?? "", new SolidColorBrush(color));
            }).OrderByDescending(b => b.ProgressPercent > 0).ThenBy(b => b.DisplayTitle).ToList();

            BooksCountBadge.Text = $"{_allBooks.Count} 本图书";
            ApplyFilter();
        }
        catch (Exception ex)
        {
            _coordinator.PostError($"加载图书中心失败：{ex.Message}");
        }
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
    private void RefreshBooks_Click(object sender, RoutedEventArgs e) => LoadBookshelf();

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
        LoadBookshelf();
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
        LoadBookshelf();
    }
}
