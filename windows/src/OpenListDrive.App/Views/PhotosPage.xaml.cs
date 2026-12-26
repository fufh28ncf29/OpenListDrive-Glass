using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.Web.WebView2.Core;
using OpenListDrive.App.State;
using OpenListDrive.Core.Logging;
using OpenListDrive.Core.Models;

namespace OpenListDrive.App.Views;

/// <summary>
/// Unified Apple Liquid Glass × Immich Time Photos Hub hosted inside WinUI 3 WebView2,
/// backed by the local Go resized-thumbnail engine (`engine-go` `/v1/photos/thumb` + `/v1/photos-ui`),
/// optimized for ROG Flow Z13 (幻 X 2025) touch/stylus/keyboard and wired directly to
/// Windows native mpv/VideoPlayerWindow and TransferEngine downloads.
/// </summary>
public sealed partial class PhotosPage : Page
{
    private readonly AppCoordinator _coordinator = App.Coordinator;
    private bool _webViewReady;
    private Guid? _bootstrappedSiteId;

    public PhotosPage()
    {
        InitializeComponent();
        Loaded += PhotosPage_Loaded;
        Unloaded += PhotosPage_Unloaded;
        ActualThemeChanged += PhotosPage_ActualThemeChanged;
    }

    private void PhotosPage_Loaded(object sender, RoutedEventArgs e)
    {
        VideoPlayerWindow.PlaybackClosed += OnNativePlaybackClosed;
        _coordinator.StateChanged += OnCoordinatorStateChanged;
        _ = InitializePhotosHubAsync();
    }

    private void PhotosPage_Unloaded(object sender, RoutedEventArgs e)
    {
        VideoPlayerWindow.PlaybackClosed -= OnNativePlaybackClosed;
        _coordinator.StateChanged -= OnCoordinatorStateChanged;
    }

    private void OnCoordinatorStateChanged()
    {
        DispatcherQueue.TryEnqueue(() =>
        {
            var curSiteId = _coordinator.SelectedSite?.Id;
            if (curSiteId is not null && curSiteId != _bootstrappedSiteId)
                _ = InitializePhotosHubAsync(force: true);
        });
    }

    private void PhotosPage_ActualThemeChanged(FrameworkElement sender, object args)
    {
        if (!_webViewReady || PhotosWebView.CoreWebView2 is null) return;
        var theme = ActualTheme == ElementTheme.Light ? "light" : "dark";
        _ = PhotosWebView.ExecuteScriptAsync($"window.__glassPhotosSetTheme && window.__glassPhotosSetTheme('{theme}');");
    }

    private void OnNativePlaybackClosed()
    {
        DispatcherQueue.TryEnqueue(() =>
        {
            if (!_webViewReady || PhotosWebView.CoreWebView2 is null) return;
            _ = PhotosWebView.ExecuteScriptAsync("window.__glassPhotosRefresh && window.__glassPhotosRefresh();");
        });
    }

    private void RetryBoot_Click(object sender, RoutedEventArgs e) => _ = InitializePhotosHubAsync(force: true);

    private async Task InitializePhotosHubAsync(bool force = false)
    {
        var site = _coordinator.SelectedSite;
        var client = site is null ? null : _coordinator.GetClient(site.Id);
        if (site is null || client is null)
        {
            BootProgressRing.IsActive = false;
            BootStatusText.Text = "请先在左侧连接一个 OpenList 站点";
            RetryBootButton.Visibility = Visibility.Visible;
            PhotosBootOverlay.Visibility = Visibility.Visible;
            return;
        }

        if (!force && _webViewReady && _bootstrappedSiteId == site.Id)
        {
            PhotosBootOverlay.Visibility = Visibility.Collapsed;
            OnNativePlaybackClosed();
            return;
        }

        BootProgressRing.IsActive = true;
        BootStatusText.Text = "正在启动时光相册统一缩略图引擎…";
        RetryBootButton.Visibility = Visibility.Collapsed;
        PhotosBootOverlay.Visibility = Visibility.Visible;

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

            // Seamlessly migrate existing Windows PhotoLibrary sources & already-indexed photos into engine-go!
            var bootstrapPayload = await Task.Run(() =>
            {
                var photoLib = _coordinator.PhotoLibrary;
                var db = _coordinator.Database;

                var scopes = new List<object>();
                var seenRoots = new HashSet<string>(StringComparer.OrdinalIgnoreCase);

                foreach (var src in photoLib.Sources.Where(s => s.SiteId == site.Id).ToArray())
                {
                    if (seenRoots.Add(src.RemotePath))
                    {
                        scopes.Add(new
                        {
                            scope_id = src.Id,
                            site_id = siteIdStr,
                            root_path = src.RemotePath,
                            kind = "photos",
                            label = src.Title
                        });
                    }
                }
                foreach (var sc in db.ListLibraryScopes().Where(s => s.SiteId == site.Id && s.Kind == "photos"))
                {
                    if (seenRoots.Add(sc.RootPath))
                    {
                        scopes.Add(new
                        {
                            scope_id = sc.ScopeId,
                            site_id = siteIdStr,
                            root_path = sc.RootPath,
                            kind = "photos",
                            label = sc.Label
                        });
                    }
                }

                var files = new List<object>();
                var seenPaths = new HashSet<string>(StringComparer.OrdinalIgnoreCase);

                foreach (var asset in photoLib.Assets.Where(a => a.SiteId == site.Id).ToArray())
                {
                    if (!seenPaths.Add(asset.RemotePath)) continue;
                    files.Add(new
                    {
                        site_id = siteIdStr,
                        dir_path = asset.ParentDir,
                        remote_path = asset.RemotePath,
                        name = asset.Name,
                        is_dir = false,
                        size = asset.Size,
                        modified = (asset.Modified ?? asset.TakenAt).ToUnixTimeSeconds(),
                        sign = asset.Sign ?? "",
                        thumb = asset.Thumb ?? "",
                        file_type = asset.IsVideo ? 2 : 5,
                        provider = asset.Provider ?? "",
                        can_write = false
                    });
                }

                if (seenRoots.Count > 0)
                {
                    var photoExts = new[] { "jpg", "jpeg", "png", "heic", "heif", "webp", "gif", "bmp", "avif", "dng", "mp4", "mov", "m4v", "mkv", "webm" };
                    foreach (var f in db.ReadCenterFiles(site.Id, seenRoots, photoExts, false))
                    {
                        if (!seenPaths.Add(f.Path)) continue;
                        files.Add(new
                        {
                            site_id = siteIdStr,
                            dir_path = f.ParentPath,
                            remote_path = f.Path,
                            name = f.Name,
                            is_dir = false,
                            size = f.Size,
                            modified = f.Modified?.ToUnixTimeSeconds() ?? 0,
                            sign = f.Sign ?? "",
                            thumb = f.Thumb ?? "",
                            file_type = f.FileType,
                            provider = f.Provider ?? "",
                            can_write = f.CanWrite
                        });
                    }
                }

                return new
                {
                    site_id = siteIdStr,
                    openlist_url = olBaseUrl,
                    openlist_token = olToken,
                    scopes,
                    files
                };
            });

            await engine.BootstrapPhotosAsync(bootstrapPayload);

            await PhotosWebView.EnsureCoreWebView2Async();
            if (!_webViewReady)
            {
                PhotosWebView.CoreWebView2.Settings.IsStatusBarEnabled = false;
                PhotosWebView.CoreWebView2.Settings.AreDefaultContextMenusEnabled = false;
                PhotosWebView.WebMessageReceived += PhotosWebView_WebMessageReceived;
                _webViewReady = true;
            }

            var keyBytes = Encoding.UTF8.GetBytes("glass-photos:" + engine.Token);
            var key = Convert.ToHexString(SHA256.HashData(keyBytes)).ToLowerInvariant();
            var theme = ActualTheme == ElementTheme.Light ? "light" : "dark";
            var hubUri = new Uri($"{engine.BaseUrl}/v1/photos-ui#key={key}&site_id={Uri.EscapeDataString(siteIdStr)}&platform=windows&theme={theme}");
            _bootstrappedSiteId = site.Id;
            PhotosWebView.Source = hubUri;
            PhotosBootOverlay.Visibility = Visibility.Collapsed;
            DiagnosticLogger.Shared.Info("Photos", $"Loaded unified Photos Hub for site={site.Name}");
        }
        catch (Exception ex)
        {
            DiagnosticLogger.Shared.Error("Photos", $"InitializePhotosHubAsync failed: {ex.Message}");
            BootProgressRing.IsActive = false;
            BootStatusText.Text = $"时光相册初始化失败：{ex.Message}";
            RetryBootButton.Visibility = Visibility.Visible;
        }
    }

    private void PhotosWebView_WebMessageReceived(WebView2 sender, CoreWebView2WebMessageReceivedEventArgs args)
    {
        var baseUrl = _coordinator.GlassEngine.BaseUrl;
        if (string.IsNullOrEmpty(baseUrl) || !args.Source.StartsWith(baseUrl, StringComparison.OrdinalIgnoreCase))
            return;

        try
        {
            using var doc = JsonDocument.Parse(args.WebMessageAsJson);
            var root = doc.RootElement;
            var msgType = root.TryGetProperty("type", out var t) ? t.GetString() ?? "" : "";

            if (msgType == "play_video")
            {
                var remotePath = root.TryGetProperty("remote_path", out var rp) ? rp.GetString() ?? "" : "";
                var name = root.TryGetProperty("name", out var nm) ? nm.GetString() ?? "" : "";
                var sign = root.TryGetProperty("sign", out var sg) ? sg.GetString() ?? "" : "";
                var size = root.TryGetProperty("size", out var sz) && sz.TryGetInt64(out var lsz) ? lsz : 0L;
                if (string.IsNullOrWhiteSpace(remotePath)) return;

                var pathFileName = remotePath.Replace('\\', '/').Split('/').LastOrDefault() ?? "";
                if (string.IsNullOrWhiteSpace(name) ||
                    (!string.IsNullOrWhiteSpace(pathFileName) &&
                     !string.Equals(Path.GetExtension(name), Path.GetExtension(pathFileName), StringComparison.OrdinalIgnoreCase)))
                {
                    name = pathFileName;
                }
                DiagnosticLogger.Shared.Info("Photos", $"play_video remote_path='{remotePath}' name='{name}' size={size}");
                var item = MakeRemoteItem(remotePath, name, size, sign, fileType: 2);
                LaunchNativeVideoPlayer(item);
            }
            else if (msgType == "download")
            {
                var remotePath = root.TryGetProperty("remote_path", out var rp) ? rp.GetString() ?? "" : "";
                var name = root.TryGetProperty("name", out var nm) ? nm.GetString() ?? "" : "";
                var size = root.TryGetProperty("size", out var sz) && sz.TryGetInt64(out var lsz) ? lsz : 0L;
                if (string.IsNullOrWhiteSpace(remotePath) || _coordinator.SelectedSite is not { } site) return;
                var fileName = string.IsNullOrWhiteSpace(name) ? Path.GetFileName(remotePath) : name;
                _ = EnqueuePhotoDownloadAsync(site.Id, remotePath, fileName, size);
            }
            else if (msgType == "open_synology")
            {
                App.MainAppWindow?.NavigateToTag("devices");
                _coordinator.PostInfo("已切换到「设备与 NAS」— 点击顶部「Synology Photos」浏览群晖相册与 AI 人物");
            }
            else if (msgType == "scope_deleted")
            {
                var sid = root.TryGetProperty("scope_id", out var se) ? se.GetString() ?? "" : "";
                var rp = root.TryGetProperty("root_path", out var rpe) ? rpe.GetString() ?? "" : "";
                if (!string.IsNullOrWhiteSpace(sid))
                {
                    _coordinator.Database.DeleteLibraryScope(sid);
                    _ = _coordinator.PhotoLibrary.RemoveSourceAsync(sid);
                }
                if (!string.IsNullOrWhiteSpace(rp) && _coordinator.SelectedSite is { } curSite)
                {
                    foreach (var sc in _coordinator.Database.ListLibraryScopes().Where(s => s.SiteId == curSite.Id && string.Equals(s.RootPath, rp, StringComparison.OrdinalIgnoreCase)))
                        _coordinator.Database.DeleteLibraryScope(sc.ScopeId);
                    foreach (var src in _coordinator.PhotoLibrary.Sources.Where(s => s.SiteId == curSite.Id && string.Equals(s.RemotePath, rp, StringComparison.OrdinalIgnoreCase)).ToArray())
                        _ = _coordinator.PhotoLibrary.RemoveSourceAsync(src.Id);
                }
            }
        }
        catch (Exception ex)
        {
            DiagnosticLogger.Shared.Error("Photos", $"WebMessage handling failed: {ex.Message}");
            _coordinator.PostError($"相册操作失败：{ex.Message}");
        }
    }

    private async Task EnqueuePhotoDownloadAsync(Guid siteId, string remotePath, string fileName, long size)
    {
        try
        {
            var destDir = _coordinator.Settings.DefaultDownloadDirectory;
            Directory.CreateDirectory(destDir);
            var dest = Path.Combine(destDir, fileName);
            await _coordinator.TransferEngine.EnqueueDownloadAsync(siteId, remotePath, dest, size);
            _coordinator.PostInfo($"已加入下载队列：{fileName}");
        }
        catch (Exception ex)
        {
            _coordinator.PostError($"下载失败：{ex.Message}");
        }
    }

    private static RemoteFileItem MakeRemoteItem(string remotePath, string name, long size, string sign, int fileType)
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
            FileType: fileType);
    }

    private void LaunchNativeVideoPlayer(RemoteFileItem item)
    {
        var site = _coordinator.SelectedSite;
        var client = site is null ? null : _coordinator.GetClient(site.Id);
        if (client is null) return;

        if (CinemaPlayerLauncher.ShouldPreferMpv(item.Name) && CinemaPlayerLauncher.IsBundledMpvAvailable)
        {
            var uri = _coordinator.MediaStreamProxy.RegisterPlaybackUri(client, item);
            if (CinemaPlayerLauncher.TryLaunchMpv(uri, item.Name)) return;
        }
        new VideoPlayerWindow(client, item).ShowForOwner();
    }
}
