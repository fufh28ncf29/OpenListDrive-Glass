using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.Web.WebView2.Core;
using OpenListDrive.App.Services;
using OpenListDrive.App.State;
using OpenListDrive.Core.Logging;
using OpenListDrive.Core.Models;

namespace OpenListDrive.App.Views;

/// <summary>
/// Unified Apple Music × MeloX-Android v0.8.1 Liquid Glass Music Hub hosted in WinUI 3 WebView2,
/// backed by the local Go engine (`engine-go` `/v1/music/*`) and locked in real time to
/// Windows native <see cref="AudioPlaybackService"/> (SMTC lock-screen media keys + Crypt streaming).
/// </summary>
public sealed partial class MusicPage : Page
{
    private readonly AppCoordinator _coordinator = App.Coordinator;
    private readonly AudioPlaybackService _audio = AudioPlaybackService.Shared;
    private bool _webViewReady;
    private Guid? _bootstrappedSiteId;
    private DispatcherTimer? _clockTimer;

    public MusicPage()
    {
        InitializeComponent();
        Loaded += MusicPage_Loaded;
        Unloaded += MusicPage_Unloaded;
        ActualThemeChanged += MusicPage_ActualThemeChanged;
    }

    private void MusicPage_Loaded(object sender, RoutedEventArgs e)
    {
        _audio.StateChanged += OnAudioStateChanged;
        _coordinator.StateChanged += OnCoordinatorStateChanged;
        _clockTimer = new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(160) };
        _clockTimer.Tick += (_, _) => PushPlaybackStateToWebView();
        _clockTimer.Start();
        _ = InitializeMusicHubAsync();
    }

    private void MusicPage_Unloaded(object sender, RoutedEventArgs e)
    {
        _audio.StateChanged -= OnAudioStateChanged;
        _coordinator.StateChanged -= OnCoordinatorStateChanged;
        _clockTimer?.Stop();
        _clockTimer = null;
    }

    private void OnAudioStateChanged() => DispatcherQueue.TryEnqueue(PushPlaybackStateToWebView);

    private void OnCoordinatorStateChanged()
    {
        DispatcherQueue.TryEnqueue(() =>
        {
            var curSiteId = _coordinator.SelectedSite?.Id;
            if (curSiteId is not null && curSiteId != _bootstrappedSiteId)
                _ = InitializeMusicHubAsync(force: true);
        });
    }

    private void MusicPage_ActualThemeChanged(FrameworkElement sender, object args)
    {
        if (!_webViewReady || MusicWebView.CoreWebView2 is null) return;
        var theme = ActualTheme == ElementTheme.Light ? "light" : "dark";
        _ = MusicWebView.ExecuteScriptAsync($"window.__glassMusicSetTheme && window.__glassMusicSetTheme('{theme}');");
    }

    private void RetryBoot_Click(object sender, RoutedEventArgs e) => _ = InitializeMusicHubAsync(force: true);

    private void PushPlaybackStateToWebView()
    {
        if (!_webViewReady || MusicWebView.CoreWebView2 is null) return;
        var track = _audio.CurrentTrack;
        var repeatStr = _audio.RepeatMode switch
        {
            AudioRepeatMode.One => "one",
            AudioRepeatMode.All => "all",
            _ => "off"
        };
        var payload = JsonSerializer.Serialize(new
        {
            path = track?.File.Path ?? "",
            is_playing = _audio.IsPlaying,
            position_ms = (long)_audio.Position.TotalMilliseconds,
            duration_ms = (long)_audio.Duration.TotalMilliseconds,
            shuffle = _audio.IsShuffle,
            repeat = repeatStr,
            volume = _audio.Volume
        });
        _ = MusicWebView.ExecuteScriptAsync($"window.__glassMusicPlaybackState && window.__glassMusicPlaybackState({payload});");
    }

    private async Task InitializeMusicHubAsync(bool force = false)
    {
        var site = _coordinator.SelectedSite;
        var client = site is null ? null : _coordinator.GetClient(site.Id);
        if (site is null || client is null)
        {
            BootProgressRing.IsActive = false;
            BootStatusText.Text = "请先在左侧连接一个 OpenList 站点";
            RetryBootButton.Visibility = Visibility.Visible;
            MusicBootOverlay.Visibility = Visibility.Visible;
            return;
        }

        if (!force && _webViewReady && _bootstrappedSiteId == site.Id)
        {
            MusicBootOverlay.Visibility = Visibility.Collapsed;
            PushPlaybackStateToWebView();
            return;
        }

        BootProgressRing.IsActive = true;
        BootStatusText.Text = "正在启动 MeloX 统一音乐引擎…";
        RetryBootButton.Visibility = Visibility.Collapsed;
        MusicBootOverlay.Visibility = Visibility.Visible;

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
                var scopes = db.ListLibraryScopes()
                    .Where(s => s.SiteId == site.Id && s.Kind == "music")
                    .ToList();
                var exts = new[] { "mp3", "flac", "wav", "aac", "m4a", "ogg", "opus", "wma", "aiff", "alac", "lrc", "ttml", "yrc", "jpg", "jpeg", "png", "webp" };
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
                        kind = "music",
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

            await engine.BootstrapMusicAsync(bootstrapPayload);

            await MusicWebView.EnsureCoreWebView2Async();
            if (!_webViewReady)
            {
                MusicWebView.CoreWebView2.Settings.IsStatusBarEnabled = false;
                MusicWebView.CoreWebView2.Settings.AreDefaultContextMenusEnabled = false;
                MusicWebView.WebMessageReceived += MusicWebView_WebMessageReceived;
                MusicWebView.NavigationCompleted += (_, _) => PushPlaybackStateToWebView();
                _webViewReady = true;
            }

            var keyBytes = Encoding.UTF8.GetBytes("glass-music:" + engine.Token);
            var key = Convert.ToHexString(SHA256.HashData(keyBytes)).ToLowerInvariant();
            var theme = ActualTheme == ElementTheme.Light ? "light" : "dark";
            var hubUri = new Uri($"{engine.BaseUrl}/v1/music-ui#key={key}&site_id={Uri.EscapeDataString(siteIdStr)}&platform=windows&theme={theme}");
            _bootstrappedSiteId = site.Id;
            MusicWebView.Source = hubUri;
            MusicBootOverlay.Visibility = Visibility.Collapsed;
            DiagnosticLogger.Shared.Info("Music", $"Loaded unified MeloX Music Hub for site={site.Name}");
        }
        catch (Exception ex)
        {
            DiagnosticLogger.Shared.Error("Music", $"InitializeMusicHubAsync failed: {ex.Message}");
            BootProgressRing.IsActive = false;
            BootStatusText.Text = $"音乐中心初始化失败：{ex.Message}";
            RetryBootButton.Visibility = Visibility.Visible;
        }
    }

    private void MusicWebView_WebMessageReceived(WebView2 sender, CoreWebView2WebMessageReceivedEventArgs args)
    {
        var baseUrl = _coordinator.GlassEngine.BaseUrl;
        if (string.IsNullOrEmpty(baseUrl) || !args.Source.StartsWith(baseUrl, StringComparison.OrdinalIgnoreCase))
            return;

        try
        {
            using var doc = JsonDocument.Parse(args.WebMessageAsJson);
            var root = doc.RootElement;
            var msgType = root.TryGetProperty("type", out var t) ? t.GetString() ?? "" : "";

            switch (msgType)
            {
                case "play_queue":
                {
                    var site = _coordinator.SelectedSite;
                    var client = site is null ? null : _coordinator.GetClient(site.Id);
                    if (site is null || client is null) return;

                    var startPath = root.TryGetProperty("start_path", out var sp) ? sp.GetString() ?? "" : "";
                    var wantShuffle = root.TryGetProperty("shuffle", out var sh) && sh.GetBoolean();
                    var items = new List<RemoteFileItem>();
                    if (root.TryGetProperty("tracks", out var arr) && arr.ValueKind == JsonValueKind.Array)
                    {
                        foreach (var el in arr.EnumerateArray())
                        {
                            var rp = el.TryGetProperty("remote_path", out var rpe) ? rpe.GetString() ?? "" : "";
                            if (string.IsNullOrWhiteSpace(rp)) continue;
                            var nm = el.TryGetProperty("name", out var nme) ? nme.GetString() ?? "" : "";
                            var sg = el.TryGetProperty("sign", out var sge) ? sge.GetString() ?? "" : "";
                            var sz = el.TryGetProperty("size", out var sze) && sze.TryGetInt64(out var lsz) ? lsz : 0L;
                            items.Add(MakeAudioItem(rp, nm, sz, sg));
                        }
                    }
                    var start = items.FirstOrDefault(x => string.Equals(x.Path, startPath, StringComparison.OrdinalIgnoreCase))
                        ?? (string.IsNullOrWhiteSpace(startPath) ? items.FirstOrDefault() : MakeAudioItem(startPath, "", 0, ""));
                    if (start is null) return;
                    if (items.Count == 0) items.Add(start);
                    if (wantShuffle && !_audio.IsShuffle) _audio.ToggleShuffle();
                    _audio.PlayFromFolder(site.Id, client, items, start);
                    PushPlaybackStateToWebView();
                    break;
                }
                case "toggle_play":
                    _audio.TogglePlayPause();
                    break;
                case "next":
                    _audio.Next(userInitiated: true);
                    break;
                case "prev":
                    _audio.Previous();
                    break;
                case "seek":
                    if (root.TryGetProperty("position_sec", out var ps) && ps.TryGetDouble(out var sec))
                        _audio.Seek(TimeSpan.FromSeconds(Math.Max(0, sec)));
                    break;
                case "set_volume":
                    if (root.TryGetProperty("volume", out var vol) && vol.TryGetDouble(out var v))
                        _audio.Volume = Math.Clamp(v, 0.0, 1.0);
                    break;
                case "toggle_shuffle":
                    _audio.ToggleShuffle();
                    break;
                case "cycle_repeat":
                    _audio.CycleRepeatMode();
                    break;
                case "apply_melox_audio":
                    if (root.TryGetProperty("config", out var cfg) && cfg.TryGetProperty("lyrics_auto_fetch", out var laf))
                        _audio.LrclibAutoFetchEnabled = laf.GetBoolean();
                    break;
                case "download":
                {
                    var rp = root.TryGetProperty("remote_path", out var rpe) ? rpe.GetString() ?? "" : "";
                    var nm = root.TryGetProperty("name", out var nme) ? nme.GetString() ?? "" : "";
                    var sz = root.TryGetProperty("size", out var sze) && sze.TryGetInt64(out var lsz) ? lsz : 0L;
                    if (!string.IsNullOrWhiteSpace(rp) && _coordinator.SelectedSite is { } site)
                        _ = EnqueueAudioDownloadAsync(site.Id, rp, string.IsNullOrWhiteSpace(nm) ? Path.GetFileName(rp) : nm, sz);
                    break;
                }
                case "scope_deleted":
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
                    break;
                }
            }
        }
        catch (Exception ex)
        {
            DiagnosticLogger.Shared.Error("Music", $"WebMessage handling failed: {ex.Message}");
            _coordinator.PostError($"音乐操作失败：{ex.Message}");
        }
    }

    private async Task EnqueueAudioDownloadAsync(Guid siteId, string remotePath, string fileName, long size)
    {
        try
        {
            var destDir = _coordinator.Settings.DefaultDownloadDirectory;
            Directory.CreateDirectory(destDir);
            await _coordinator.TransferEngine.EnqueueDownloadAsync(siteId, remotePath, Path.Combine(destDir, fileName), size);
            _coordinator.PostInfo($"已加入下载队列：{fileName}");
        }
        catch (Exception ex)
        {
            _coordinator.PostError($"下载失败：{ex.Message}");
        }
    }

    private static RemoteFileItem MakeAudioItem(string remotePath, string name, long size, string sign)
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
            FileType: 3);
    }
}
