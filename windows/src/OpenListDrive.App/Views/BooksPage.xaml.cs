using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.Web.WebView2.Core;
using OpenListDrive.App.State;
using OpenListDrive.Core.Logging;
using OpenListDrive.Core.Models;
using OpenListDrive.Core.Storage;

namespace OpenListDrive.App.Views;

/// <summary>
/// Unified Legado-iOS × Apple Books Liquid Glass Books Hub + Zero-Top-Bar Full-Screen
/// foliate-js & PDF Immersive Reader for Windows (including ROG Flow Z13 touch/stylus).
/// Preserves <see cref="PreviewOnly"/>, <see cref="ReturnToFiles"/>, <see cref="SupportsInline"/>,
/// and <see cref="OpenDocumentAsync"/> for direct FileBrowserPage & DevicesPage document reading.
/// </summary>
public sealed partial class BooksPage : Page
{
    private readonly AppCoordinator _coordinator = App.Coordinator;
    private RemoteFileItem? _activeBook;
    private bool _hubWebViewReady;
    private bool _readerWebViewReady;
    private Guid? _bootstrappedSiteId;
    private Guid? _readerSite;
    private bool _readerImmersive;

    public bool PreviewOnly { get; set; }
    public Action? ReturnToFiles { get; set; }

    public static bool SupportsInline(string name) => Path.GetExtension(name).ToLowerInvariant() is
        ".pdf" or ".epub" or ".txt" or ".md" or ".markdown" or ".mobi" or ".azw3" or ".fb2" or ".cbz";

    public BooksPage()
    {
        InitializeComponent();
        Loaded += BooksPage_Loaded;
        Unloaded += BooksPage_Unloaded;
        ActualThemeChanged += BooksPage_ActualThemeChanged;
    }

    private void BooksPage_Loaded(object sender, RoutedEventArgs e)
    {
        if (PreviewOnly)
        {
            BookshelfView.Visibility = Visibility.Collapsed;
            return;
        }
        _coordinator.StateChanged += OnCoordinatorStateChanged;
        _ = InitializeBooksHubAsync();
    }

    private void BooksPage_Unloaded(object sender, RoutedEventArgs e)
    {
        _coordinator.StateChanged -= OnCoordinatorStateChanged;
    }

    private void OnCoordinatorStateChanged()
    {
        DispatcherQueue.TryEnqueue(() =>
        {
            var curSiteId = _coordinator.SelectedSite?.Id;
            if (!PreviewOnly && curSiteId is not null && curSiteId != _bootstrappedSiteId)
                _ = InitializeBooksHubAsync(force: true);
        });
    }

    private void BooksPage_ActualThemeChanged(FrameworkElement sender, object args)
    {
        if (!_hubWebViewReady || BooksHubWebView.CoreWebView2 is null) return;
        var theme = ActualTheme == ElementTheme.Dark ? "dark" : "light";
        _ = BooksHubWebView.ExecuteScriptAsync($"window.__glassBooksSetTheme && window.__glassBooksSetTheme('{theme}');");
    }

    private void RetryBoot_Click(object sender, RoutedEventArgs e) => _ = InitializeBooksHubAsync(force: true);

    private async Task InitializeBooksHubAsync(bool force = false)
    {
        if (PreviewOnly) return;
        var site = _coordinator.SelectedSite;
        var client = site is null ? null : _coordinator.GetClient(site.Id);
        if (site is null || client is null)
        {
            BootProgressRing.IsActive = false;
            BootStatusText.Text = "请先在左侧连接一个 OpenList 站点";
            RetryBootButton.Visibility = Visibility.Visible;
            BooksBootOverlay.Visibility = Visibility.Visible;
            return;
        }

        if (!force && _hubWebViewReady && _bootstrappedSiteId == site.Id)
        {
            BooksBootOverlay.Visibility = Visibility.Collapsed;
            _ = BooksHubWebView.ExecuteScriptAsync("window.__glassBooksRefresh && window.__glassBooksRefresh();");
            return;
        }

        BootProgressRing.IsActive = true;
        BootStatusText.Text = "正在启动 Legado 统一图书中心…";
        RetryBootButton.Visibility = Visibility.Collapsed;
        BooksBootOverlay.Visibility = Visibility.Visible;

        try
        {
            var engine = _coordinator.GlassEngine;
            if (!await engine.EnsureStartedAsync())
            {
                BootProgressRing.IsActive = false;
                BootStatusText.Text = "未能启动本机统一引擎（glass-engine.exe），请点击重试";
                RetryBootButton.Visibility = Visibility.Visible;
                return;
            }

            var siteIdStr = site.Id.ToString();
            var olBaseUrl = client.BaseUri.ToString().TrimEnd('/');
            var olToken = client.CurrentToken ?? "";

            var bootstrapPayload = await Task.Run(() =>
            {
                var db = _coordinator.Database;
                var scopes = db.ListLibraryScopes("books")
                    .Where(s => s.SiteId == site.Id)
                    .ToList();
                var exts = new[] { "epub", "mobi", "azw3", "azw", "kf8", "fb2", "pdf", "txt", "md", "markdown", "cbz", "cbr", "jpg", "jpeg", "png", "webp" };
                var files = scopes.Count > 0
                    ? db.ReadCenterFiles(site.Id, scopes.Select(s => s.RootPath), exts, false)
                    : new List<RemoteFileItem>();

                return new
                {
                    site_id = siteIdStr,
                    openlist_url = olBaseUrl,
                    openlist_token = olToken,
                    scopes = scopes.Select(sc => new
                    {
                        scope_id = sc.ScopeId,
                        site_id = siteIdStr,
                        root_path = sc.RootPath,
                        kind = "books",
                        label = sc.Label
                    }).ToList(),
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

            await engine.BootstrapBooksAsync(bootstrapPayload);

            await BooksHubWebView.EnsureCoreWebView2Async();
            if (!_hubWebViewReady)
            {
                BooksHubWebView.CoreWebView2.Settings.IsStatusBarEnabled = false;
                BooksHubWebView.CoreWebView2.Settings.AreDefaultContextMenusEnabled = false;
                BooksHubWebView.WebMessageReceived += BooksHubWebView_WebMessageReceived;
                _hubWebViewReady = true;
            }

            var keyBytes = Encoding.UTF8.GetBytes("glass-books:" + engine.Token);
            var key = Convert.ToHexString(SHA256.HashData(keyBytes)).ToLowerInvariant();
            var theme = ActualTheme == ElementTheme.Dark ? "dark" : "light";
            var hubUri = new Uri($"{engine.BaseUrl}/v1/books-ui#key={key}&site_id={Uri.EscapeDataString(siteIdStr)}&platform=windows&theme={theme}");
            _bootstrappedSiteId = site.Id;
            BooksHubWebView.Source = hubUri;
            BooksBootOverlay.Visibility = Visibility.Collapsed;
            DiagnosticLogger.Shared.Info("Books", $"Loaded unified Legado Books Hub for site={site.Name}");
        }
        catch (Exception ex)
        {
            DiagnosticLogger.Shared.Error("Books", $"InitializeBooksHubAsync failed: {ex.Message}");
            BootProgressRing.IsActive = false;
            BootStatusText.Text = $"图书中心初始化失败：{ex.Message}";
            RetryBootButton.Visibility = Visibility.Visible;
        }
    }

    private void BooksHubWebView_WebMessageReceived(WebView2 sender, CoreWebView2WebMessageReceivedEventArgs args)
    {
        var baseUrl = _coordinator.GlassEngine.BaseUrl;
        if (string.IsNullOrEmpty(baseUrl) || !args.Source.StartsWith(baseUrl, StringComparison.OrdinalIgnoreCase))
            return;

        try
        {
            using var doc = JsonDocument.Parse(args.WebMessageAsJson);
            var root = doc.RootElement;
            var msgType = root.TryGetProperty("type", out var t) ? t.GetString() ?? "" : "";

            if (msgType == "open_cloud_book")
            {
                var remotePath = root.TryGetProperty("remote_path", out var rp) ? rp.GetString() ?? "" : "";
                if (string.IsNullOrWhiteSpace(remotePath)) return;
                var name = root.TryGetProperty("name", out var nm) ? nm.GetString() ?? "" : "";
                var sign = root.TryGetProperty("sign", out var sg) ? sg.GetString() ?? "" : "";
                var size = root.TryGetProperty("size", out var sz) && sz.TryGetInt64(out var lsz) ? lsz : 0L;
                var cfi = root.TryGetProperty("cfi", out var ce) ? ce.GetString() ?? "" : "";
                var pct = root.TryGetProperty("percent", out var pe) && pe.TryGetDouble(out var dp) ? dp : 0.0;

                var item = MakeBookItem(remotePath, name, size, sign);
                _ = OpenDocumentAsync(item, cfi, pct);
            }
            else if (msgType == "scope_deleted")
            {
                var sid = root.TryGetProperty("scope_id", out var se) ? se.GetString() ?? "" : "";
                var rp = root.TryGetProperty("root_path", out var rpe) ? rpe.GetString() ?? "" : "";
                if (!string.IsNullOrWhiteSpace(sid))
                    _coordinator.Database.DeleteLibraryScope(sid);
                if (!string.IsNullOrWhiteSpace(rp) && _coordinator.SelectedSite is { } curSite)
                {
                    foreach (var sc in _coordinator.Database.ListLibraryScopes("books").Where(s => s.SiteId == curSite.Id && string.Equals(s.RootPath, rp, StringComparison.OrdinalIgnoreCase)))
                        _coordinator.Database.DeleteLibraryScope(sc.ScopeId);
                }
            }
        }
        catch (Exception ex)
        {
            DiagnosticLogger.Shared.Error("Books", $"WebMessage failed: {ex.Message}");
            _coordinator.PostError($"图书操作失败：{ex.Message}");
        }
    }

    private static RemoteFileItem MakeBookItem(string remotePath, string name, long size, string sign)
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
            FileType: 4);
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

        var isPdf = file.Name.EndsWith(".pdf", StringComparison.OrdinalIgnoreCase);
        SetReaderImmersive(true, showExitPill: isPdf);
        MainWindow.Current?.SetImmersiveReaderMode(true);
        ReaderOverlay.Visibility = Visibility.Visible;

        try
        {
            Directory.CreateDirectory(BookCacheDir);
            if (!_readerWebViewReady)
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
                _readerWebViewReady = true;
            }

            var proxyUri = _coordinator.MediaStreamProxy.RegisterPlaybackUri(client, file);
            if (isPdf)
            {
                ReaderProgressBadge.Text = "PDF";
                SetReaderImmersive(true, showExitPill: true);
                MainWindow.Current?.SetImmersiveReaderMode(true);
                ReaderWebView.Source = proxyUri;
                return;
            }

            var hashHex = Convert.ToHexString(SHA256.HashData(
                Encoding.UTF8.GetBytes($"{site.Id}|{file.Path}|{file.Size}"))).ToLowerInvariant()[..24];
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
                    using var http = new HttpClient(new SocketsHttpHandler { UseProxy = false }) { Timeout = TimeSpan.FromMinutes(10) };
                    using var resp = await http.GetAsync(proxyUri, HttpCompletionOption.ResponseHeadersRead);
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
                    bookStreamUrl = proxyUri.ToString();
                }
            }

            ReaderProgressBadge.Text = percent > 0 ? $"已读 {percent:0}%" : "正在排版…";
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
            var frac = Math.Clamp(doc.RootElement.TryGetProperty("fraction", out var f) ? f.GetDouble() : 0, 0, 1);
            var label = doc.RootElement.TryGetProperty("label", out var l) ? l.GetString() ?? "" : "";
            ReaderProgressBadge.Text = string.IsNullOrWhiteSpace(label) ? $"{Math.Round(frac * 100)}%" : $"{label} · {Math.Round(frac * 100)}%";

            _coordinator.Database.UpsertPlaybackProgress(new MetadataDatabase.PlaybackProgressRow(
                SiteId: site.Id,
                RemotePath: _activeBook.Path,
                Kind: "book",
                PositionSec: frac,
                DurationSec: 1.0,
                CfiOrPage: cfi,
                BookmarksJson: "[]",
                SubtitlePref: "",
                AudioPref: "",
                UpdatedAt: DateTimeOffset.UtcNow.ToUnixTimeSeconds()));
            _ = _coordinator.GlassEngine.PostBookProgressAsync(site.Id.ToString(), _activeBook.Path, frac, cfi);
        }
        catch { }
    }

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
        else if (_hubWebViewReady && BooksHubWebView.CoreWebView2 is not null)
            _ = BooksHubWebView.ExecuteScriptAsync("window.__glassBooksRefresh && window.__glassBooksRefresh();");
    }
}
