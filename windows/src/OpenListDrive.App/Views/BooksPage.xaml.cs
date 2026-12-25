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
    private Guid? _readerSite;
    public bool PreviewOnly { get; set; }
    public Action? ReturnToFiles { get; set; }
    public static bool SupportsInline(string name) => Path.GetExtension(name).ToLowerInvariant() is
        ".pdf" or ".epub" or ".txt" or ".md" or ".markdown" or ".mobi" or ".azw3" or ".fb2" or ".cbz";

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
        Loaded += (_, _) => { if (!PreviewOnly) _ = LoadBookshelfAsync(); else BookshelfView.Visibility = Visibility.Collapsed; };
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
                var files = db.ReadCenterFiles(site.Id, scList.Select(sc => sc.RootPath), bookExts, includeAllIndexed);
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
                    return (File: f, Kind: kind, Badge: ext.ToUpperInvariant(), Progress: (prog?.PositionSec ?? 0) * 100.0,
                        Cfi: prog?.CfiOrPage ?? "", PaletteIdx: (f.Name.GetHashCode() & int.MaxValue) % SpinePalette.Length);
                }).OrderByDescending(b => b.Progress > 0)
                  .ThenBy(b => Path.GetFileNameWithoutExtension(b.File.Name), MetadataDatabase.LibraryOrder).ToList();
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
        await OpenDocumentAsync(book.File, book.SavedCfi, book.ProgressPercent);
    }

    private static string BookCacheDir => Path.Combine(
        Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
        "OpenListDrive", "BookCache");

    public async Task OpenDocumentAsync(RemoteFileItem file, string cfi, double percent)
    {
        var site = _coordinator.SelectedSite;
        var client = site is null ? null : _coordinator.GetClient(site.Id);
        if (site is null || client is null) return;

        _activeBook = file;
        _readerSite = site.Id;
        if (PreviewOnly) ReaderBack.Content = "← 返回文件";
        ReaderBookTitleText.Text = file.Name;
        ReaderProgressBadge.Text = percent > 0 ? $"已读 {percent:0}%" : "正在准备阅读器…";
        // Immediately enter true full-screen immersive mode so the OpenList top exit bar NEVER flashes!
        var isPdf = file.Name.EndsWith(".pdf", StringComparison.OrdinalIgnoreCase);
        SetReaderImmersive(true, showExitPill: isPdf);
        MainWindow.Current?.SetImmersiveReaderMode(true);
        ReaderOverlay.Visibility = Visibility.Visible;

        try
        {
            Directory.CreateDirectory(BookCacheDir);
            if (!_webViewInitialized)
            {
                await ReaderWebView.EnsureCoreWebView2Async();
                var readerDir = Path.Combine(AppContext.BaseDirectory, "Assets", "BookReader");
                ReaderWebView.CoreWebView2.SetVirtualHostNameToFolderMapping(
                    "bookreader.openlistdrive.local",
                    readerDir,
                    CoreWebView2HostResourceAccessKind.Allow);
                ReaderWebView.CoreWebView2.SetVirtualHostNameToFolderMapping(
                    "bookcache.openlistdrive.local",
                    BookCacheDir,
                    CoreWebView2HostResourceAccessKind.Allow);
                ReaderWebView.WebMessageReceived += ReaderWebView_WebMessageReceived;
                _webViewInitialized = true;
            }

            // Stream through our Crypt-safe LocalMediaStreamProxy (with CORS enabled)!
            var proxyUri = _coordinator.MediaStreamProxy.RegisterPlaybackUri(client, file);
            if (file.Name.EndsWith(".pdf", StringComparison.OrdinalIgnoreCase))
            {
                // True full-window immersive reading for PDF (minimal corner back button, zero top exit bar!)
                ReaderProgressBadge.Text = "PDF";
                SetReaderImmersive(true, showExitPill: true);
                MainWindow.Current?.SetImmersiveReaderMode(true);
                ReaderWebView.Source = proxyUri;
                return;
            }

            // Cache non-PDF books locally once so re-opening is instant (< 120ms) instead of hanging on cloud stream!
            var hashHex = Convert.ToHexString(System.Security.Cryptography.SHA256.HashData(
                System.Text.Encoding.UTF8.GetBytes($"{site.Id}|{file.Path}|{file.Size}"))).ToLowerInvariant()[..24];
            var ext = Path.GetExtension(file.Name).ToLowerInvariant();
            if (string.IsNullOrWhiteSpace(ext)) ext = ".bin";
            var cachedFileName = hashHex + ext;
            var cachedPath = Path.Combine(BookCacheDir, cachedFileName);
            string bookStreamUrl;

            var fi = new FileInfo(cachedPath);
            if (fi.Exists && fi.Length > 0 && (file.Size <= 0 || fi.Length == file.Size))
            {
                bookStreamUrl = $"https://bookcache.openlistdrive.local/{cachedFileName}";
            }
            else
            {
                ReaderProgressBadge.Text = "正在缓存图书…";
                try
                {
                    var tmpPath = cachedPath + ".part";
                    using var http = new System.Net.Http.HttpClient { Timeout = TimeSpan.FromMinutes(10) };
                    using var resp = await http.GetAsync(proxyUri, System.Net.Http.HttpCompletionOption.ResponseHeadersRead);
                    resp.EnsureSuccessStatusCode();
                    var totalBytes = resp.Content.Headers.ContentLength ?? file.Size;
                    await using (var input = await resp.Content.ReadAsStreamAsync())
                    await using (var output = File.Create(tmpPath))
                    {
                        var buf = new byte[64 * 1024];
                        long written = 0;
                        int read;
                        long lastTick = Environment.TickCount64;
                        while ((read = await input.ReadAsync(buf)) > 0)
                        {
                            await output.WriteAsync(buf.AsMemory(0, read));
                            written += read;
                            var now = Environment.TickCount64;
                            if (now - lastTick > 140)
                            {
                                lastTick = now;
                                var pctText = totalBytes > 0
                                    ? $"正在缓存图书 {Math.Min(99, (int)(written * 100 / totalBytes))}%…"
                                    : $"正在缓存图书 {UiHelpers.FormatBytes(written)}…";
                                DispatcherQueue.TryEnqueue(() => ReaderProgressBadge.Text = pctText);
                            }
                        }
                    }
                    File.Move(tmpPath, cachedPath, overwrite: true);
                    bookStreamUrl = $"https://bookcache.openlistdrive.local/{cachedFileName}";
                }
                catch
                {
                    // Fallback gracefully to direct local stream proxy if caching fails
                    bookStreamUrl = proxyUri.ToString();
                }
            }

            ReaderProgressBadge.Text = percent > 0 ? $"已读 {percent:0}%" : "正在排版…";
            // True 100% edge-to-edge immersive reading: hide host exit bar & MainWindow sidebar; click center inside reader for auto-hiding "← 返回书架"!
            SetReaderImmersive(true, showExitPill: false);
            MainWindow.Current?.SetImmersiveReaderMode(true);
            var url = $"https://bookreader.openlistdrive.local/glass-reader.html?url={Uri.EscapeDataString(bookStreamUrl)}&name={Uri.EscapeDataString(file.Name)}&cfi={Uri.EscapeDataString(cfi)}&showBack=1";
            ReaderWebView.Source = new Uri(url);
        }
        catch (Exception ex)
        {
            _coordinator.PostError($"打开阅读器失败：{ex.Message}");
            SetReaderImmersive(false, showExitPill: false);
            MainWindow.Current?.SetImmersiveReaderMode(false);
            ReaderOverlay.Visibility = Visibility.Collapsed;
            ReturnToFiles?.Invoke();
        }
    }

    private void ReaderWebView_WebMessageReceived(WebView2 sender, CoreWebView2WebMessageReceivedEventArgs args)
    {
        var site = _coordinator.SelectedSite;
        if (site is null || site.Id != _readerSite || _activeBook is null ||
            !args.Source.StartsWith("https://bookreader.openlistdrive.local/glass-reader.html", StringComparison.OrdinalIgnoreCase)) return;
        try
        {
            var json = args.TryGetWebMessageAsString();
            using var doc = JsonDocument.Parse(json);
            var msgType = doc.RootElement.TryGetProperty("type", out var t) ? t.GetString() ?? "" : "";
            if (msgType == "close")
            {
                CloseReader_Click(sender, new RoutedEventArgs());
                return;
            }
            if (!string.Equals(msgType, "progress", StringComparison.OrdinalIgnoreCase)) return;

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

    private async void OpenSources_Click(object sender, RoutedEventArgs e)
    {
        try
        {
            var engine = _coordinator.GlassEngine;
            if (!await engine.EnsureStartedAsync()) { _coordinator.PostError("未能启动本机图书引擎"); return; }
            var bytes = System.Text.Encoding.UTF8.GetBytes("glass-books:" + engine.Token);
            var key = Convert.ToHexString(System.Security.Cryptography.SHA256.HashData(bytes)).ToLowerInvariant();
            _activeBook = null;
            _readerSite = null;
            ReaderBookTitleText.Text = "在线书源";
            ReaderProgressBadge.Text = "";
            ReaderOverlay.Visibility = Visibility.Visible;
            await ReaderWebView.EnsureCoreWebView2Async();
            ReaderWebView.Source = new Uri(engine.BaseUrl + "/v1/book-ui#" + key);
        }
        catch (Exception ex) { _coordinator.PostError(ex.Message); }
    }

    private bool _readerImmersive;

    private void ToggleReaderImmersive_Click(object sender, RoutedEventArgs e)
    {
        if (ExitImmersivePill.Visibility == Visibility.Visible)
        {
            CloseReader_Click(sender, e);
            return;
        }
        SetReaderImmersive(!_readerImmersive, showExitPill: true);
    }

    private void SetReaderImmersive(bool immersive, bool showExitPill = false)
    {
        _readerImmersive = immersive;
        ReaderTopBar.Visibility = immersive ? Visibility.Collapsed : Visibility.Visible;
        ReaderHeaderRowDef.Height = immersive ? new GridLength(0) : new GridLength(46);
        ExitImmersivePill.Visibility = (immersive && showExitPill) ? Visibility.Visible : Visibility.Collapsed;
    }

    private void CloseReader_Click(object sender, RoutedEventArgs e)
    {
        SetReaderImmersive(false, showExitPill: false);
        MainWindow.Current?.SetImmersiveReaderMode(false);
        ReaderOverlay.Visibility = Visibility.Collapsed;
        try { ReaderWebView.Source = new Uri("about:blank"); } catch { }
        _activeBook = null;
        _readerSite = null;
        if (PreviewOnly) ReturnToFiles?.Invoke();
        else _ = LoadBookshelfAsync();
    }
}
