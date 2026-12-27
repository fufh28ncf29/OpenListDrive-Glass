using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.Web.WebView2.Core;
using OpenListDrive.App.Services;
using OpenListDrive.App.State;
using OpenListDrive.Core.Logging;
using OpenListDrive.Core.Media;
using OpenListDrive.Core.Models;
using OpenListDrive.Service;
using Windows.ApplicationModel.DataTransfer;
using Windows.System;

namespace OpenListDrive.App.Views;

/// <summary>
/// Thin Windows WinUI 3 WebView2 host for the unified cross-platform Apple Liquid Glass 2.0 shell (`/v1/app-ui`).
/// Eliminates duplicated 4-platform native UI pages while bridging OS-level capabilities:
/// mpv / VideoPlayerWindow, AudioPlaybackService (SMTC), BooksPage foliate-js/PDF reader,
/// rclone Virtual Disk, Windows CFAPI On-Demand Sync, local OpenList service & diagnostics.
/// </summary>
public sealed partial class UnifiedShellPage : Page
{
    private readonly AppCoordinator _coordinator = App.Coordinator;
    private readonly AudioPlaybackService _audio = AudioPlaybackService.Shared;
    private bool _webViewReady;
    private Guid? _bootstrappedSiteId;
    private DispatcherTimer? _telemetryTimer;
    private long _lastHostPushTicks;

    public UnifiedShellPage()
    {
        InitializeComponent();
        Loaded += UnifiedShellPage_Loaded;
        Unloaded += UnifiedShellPage_Unloaded;
        ActualThemeChanged += UnifiedShellPage_ActualThemeChanged;
    }

    private void UnifiedShellPage_Loaded(object sender, RoutedEventArgs e)
    {
        _coordinator.StateChanged += OnCoordinatorStateChanged;
        _audio.StateChanged += OnAudioStateChanged;
        VideoPlayerWindow.PlaybackClosed += OnNativePlaybackClosed;
        _telemetryTimer = new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(900) };
        _telemetryTimer.Tick += (_, _) =>
        {
            PushAudioStateToWebView();
            if (_coordinator.ActiveTransferCount > 0)
                _ = PushHostStateThrottledAsync(force: false);
        };
        _telemetryTimer.Start();
        _ = InitializeUnifiedShellAsync();
    }

    private void UnifiedShellPage_Unloaded(object sender, RoutedEventArgs e)
    {
        _coordinator.StateChanged -= OnCoordinatorStateChanged;
        _audio.StateChanged -= OnAudioStateChanged;
        VideoPlayerWindow.PlaybackClosed -= OnNativePlaybackClosed;
        _telemetryTimer?.Stop();
        _telemetryTimer = null;
        MainWindow.Current?.SetMusicHubVisible(false);
    }

    public void SwitchTab(string tab)
    {
        if (!_webViewReady || AppShellWebView.CoreWebView2 is null) return;
        var safe = JsonSerializer.Serialize(tab);
        _ = AppShellWebView.ExecuteScriptAsync($"window.__glassAppSwitchTab && window.__glassAppSwitchTab({safe});");
    }

    public void NotifyRefresh()
    {
        if (!_webViewReady || AppShellWebView.CoreWebView2 is null) return;
        _ = AppShellWebView.ExecuteScriptAsync("window.__glassAppRefresh && window.__glassAppRefresh();");
    }

    private void OnNativePlaybackClosed() => DispatcherQueue.TryEnqueue(NotifyRefresh);
    private void OnAudioStateChanged() => DispatcherQueue.TryEnqueue(PushAudioStateToWebView);

    private void OnCoordinatorStateChanged()
    {
        DispatcherQueue.TryEnqueue(() =>
        {
            var curSiteId = _coordinator.SelectedSite?.Id;
            if (curSiteId is not null && curSiteId != _bootstrappedSiteId)
            {
                _ = InitializeUnifiedShellAsync(force: true);
                return;
            }
            _ = PushHostStateThrottledAsync(force: false);
        });
    }

    private void UnifiedShellPage_ActualThemeChanged(FrameworkElement sender, object args)
    {
        if (!_webViewReady || AppShellWebView.CoreWebView2 is null) return;
        var theme = ActualTheme == ElementTheme.Dark ? "dark" : "light";
        _ = AppShellWebView.ExecuteScriptAsync($"window.__glassAppSetTheme && window.__glassAppSetTheme('{theme}');");
    }

    private void RetryBoot_Click(object sender, RoutedEventArgs e) => _ = InitializeUnifiedShellAsync(force: true);

    private bool _lastTrackSent;
    private void PushAudioStateToWebView()
    {
        if (!_webViewReady || AppShellWebView.CoreWebView2 is null) return;
        var track = _audio.CurrentTrack;
        if (track is null)
        {
            if (_lastTrackSent)
                _ = AppShellWebView.ExecuteScriptAsync("window.__glassAppMusicState?.({path:'',is_playing:false,position_ms:0,duration_ms:0})");
            _lastTrackSent = false;
            return;
        }
        _lastTrackSent = true;
        var repeatStr = _audio.RepeatMode switch
        {
            AudioRepeatMode.One => "one",
            AudioRepeatMode.All => "all",
            _ => "off"
        };
        var payload = JsonSerializer.Serialize(new
        {
            path = track.File.Path,
            is_playing = _audio.IsPlaying,
            position_ms = (long)_audio.Position.TotalMilliseconds,
            duration_ms = (long)_audio.Duration.TotalMilliseconds,
            shuffle = _audio.IsShuffle,
            repeat = repeatStr,
            volume = _audio.Volume
        });
        _ = AppShellWebView.ExecuteScriptAsync($"window.__glassAppMusicState && window.__glassAppMusicState({payload});");
    }

    private object BuildHostSnapshotPayload(bool includeBootstrapExtras)
    {
        var site = _coordinator.SelectedSite;
        var client = site is null ? null : _coordinator.GetClient(site.Id);
        var siteIdStr = site?.Id.ToString() ?? "local-openlist";
        var olUrl = client?.BaseUri.ToString().TrimEnd('/') ?? "";
        var olTok = client?.CurrentToken ?? "";

        var sites = _coordinator.Sites.Select(s => new
        {
            id = s.Id.ToString(),
            name = s.Name,
            kind = s.Kind.ToString(),
            base_url = s.BaseUrl,
            is_local = s.Kind == SiteKind.LocalOpenList,
            auth_state = s.AuthState == SiteAuthState.Authenticated ? "online" : "offline"
        }).ToList();

        var activeMount = _coordinator.VirtualDriveMounts.FirstOrDefault(m => _coordinator.VirtualDriveManager.IsMounted(m.Id))
            ?? _coordinator.VirtualDriveMounts.FirstOrDefault();
        var isMounted = activeMount is not null && _coordinator.VirtualDriveManager.IsMounted(activeMount.Id);
        var mountStatus = new
        {
            mounted = isMounted,
            mount_point = activeMount is not null ? $"{activeMount.DriveLetter}:" : "",
            summary = isMounted && activeMount is not null ? $"虚拟磁盘 {activeMount.DriveLetter}: 已挂载" : "OpenList 本机在线",
            detail = isMounted && activeMount is not null
                ? $"rclone WebDAV 挂载于 {activeMount.DriveLetter}: ({activeMount.RemoteRootPath})"
                : "点击下方按钮可挂载 rclone 虚拟磁盘或打开 Windows 按需同步目录",
            cfapi_state = _coordinator.CloudSyncRoots.Count > 0 ? $"{_coordinator.CloudSyncRoots.Count} 个按需同步根" : "就绪"
        };

        var localSvc = new
        {
            running = _coordinator.LocalServiceState == LocalServiceState.Running,
            port = _coordinator.Settings.LocalOpenListPort,
            label = _coordinator.LocalServiceState == LocalServiceState.Running
                ? $"本机 OpenList ({_coordinator.Settings.LocalOpenListPort}) 运行中"
                : $"本机服务：{_coordinator.LocalServiceState}",
            detail = $"内核版本：{_coordinator.InstalledKernelVersion} · 已索引 {_coordinator.LocalIndexDirectoryCount} 目录 / {_coordinator.LocalIndexItemCount} 项"
        };

        var syncTasks = _coordinator.FolderSyncTasks.Select(t => new
        {
            id = t.Id.ToString(),
            name = string.IsNullOrWhiteSpace(t.Name) ? Path.GetFileName(t.LocalFolderPath.TrimEnd('\\', '/')) : t.Name,
            local_path = t.LocalFolderPath,
            remote_path = t.RemoteFolderPath
        }).ToList();

        var hostTransfers = _coordinator.Transfers.Take(60).Select(t => new
        {
            id = t.Id.ToString(),
            file_name = t.FileName,
            remote_path = string.IsNullOrWhiteSpace(t.DestinationPath) ? t.SourcePath : t.DestinationPath,
            direction = t.Kind.ToString().ToLowerInvariant(),
            origin = t.OriginDisplayName,
            state = t.State.ToString().ToLowerInvariant(),
            total_bytes = t.TotalBytes,
            completed_bytes = t.CompletedBytes,
            speed_bps = (long)t.BytesPerSecond,
            progress_pct = t.TotalBytes > 0 ? Math.Clamp((double)t.CompletedBytes / t.TotalBytes * 100.0, 0, 100) : (t.State == TransferState.Completed ? 100 : 0),
            error = t.ErrorMessage ?? "",
            can_cancel = t.State is TransferState.Running or TransferState.Queued,
            source = "host"
        }).ToList();

        var logs = _coordinator.LocalServiceLogs.TakeLast(60).ToList();

        if (!includeBootstrapExtras)
        {
            return new
            {
                site_id = siteIdStr,
                openlist_url = olUrl,
                openlist_token = olTok,
                sites,
                local_service = localSvc,
                mount_status = mountStatus,
                sync_tasks = syncTasks,
                host_transfers = hostTransfers,
                upload_speed_bps = (long)_coordinator.UploadSpeedBps,
                download_speed_bps = (long)_coordinator.DownloadSpeedBps,
                service_log_preview = logs
            };
        }

        var nasDevices = NasDeviceStore.Shared.Devices.Select(d => new
        {
            device_id = d.DeviceId,
            name = d.Name,
            linked_site_id = d.LinkedOpenListSiteId?.ToString() ?? "",
            dsm_lan_url = d.DsmLanUrl,
            dsm_tailscale_url = d.DsmTailscaleUrl,
            dsm_quickconnect_id = d.DsmQuickConnectId,
            dsm_username = d.DsmUsername,
            dsm_password = NasDeviceStore.UnprotectSecret(d.DsmPasswordProtected),
            qb_lan_url = d.QbLanUrl,
            qb_tailscale_url = d.QbTailscaleUrl,
            qb_username = d.QbUsername,
            qb_password = NasDeviceStore.UnprotectSecret(d.QbPasswordProtected)
        }).ToList();

        var scopes = site is null
            ? new List<object>()
            : _coordinator.Database.ListLibraryScopes()
                .Where(s => s.SiteId == site.Id)
                .Select(sc => (object)new
                {
                    scope_id = sc.ScopeId,
                    site_id = siteIdStr,
                    root_path = sc.RootPath,
                    kind = sc.Kind,
                    scrape_provider = sc.ScrapeProvider,
                    writeback_nfo = sc.WritebackNfo,
                    label = sc.Label
                }).ToList();

        var scraperSettings = MediaScraperService.Shared.Settings;
        return new
        {
            site_id = siteIdStr,
            openlist_url = olUrl,
            openlist_token = olTok,
            platform = "windows",
            app_version = "glass-unified-2.0",
            sites,
            capabilities = new Dictionary<string, bool>
            {
                ["rclone"] = true,
                ["cfapi"] = true,
                ["sync"] = true,
                ["local_service"] = true
            },
            local_service = localSvc,
            mount_status = mountStatus,
            sync_tasks = syncTasks,
            host_transfers = hostTransfers,
            nas_devices = nasDevices,
            scopes,
            scraper_config = new
            {
                tmdb_api_key = scraperSettings.TmdbApiKey,
                tmdb_api_base = scraperSettings.TmdbApiBaseUrl,
                tmdb_image_base = scraperSettings.TmdbImageBaseUrl,
                bangumi_api_base = scraperSettings.BangumiApiBaseUrl,
                default_writeback = scraperSettings.DefaultWritebackToCloud
            }
        };
    }

    private async Task PushHostStateThrottledAsync(bool force)
    {
        if (!_coordinator.GlassEngine.IsRunning) return;
        var now = Environment.TickCount64;
        if (!force && now - _lastHostPushTicks < 800) return;
        _lastHostPushTicks = now;
        try
        {
            var payload = BuildHostSnapshotPayload(includeBootstrapExtras: false);
            await _coordinator.GlassEngine.PushAppHostStateAsync(payload);
        }
        catch { }
    }

    private async Task InitializeUnifiedShellAsync(bool force = false)
    {
        var site = _coordinator.SelectedSite;
        if (!force && _webViewReady && site is not null && _bootstrappedSiteId == site.Id)
        {
            BootOverlay.Visibility = Visibility.Collapsed;
            await PushHostStateThrottledAsync(force: true);
            return;
        }

        BootProgressRing.IsActive = true;
        BootStatusText.Text = "正在启动 OpenList Drive Glass 统一引擎…";
        RetryBootButton.Visibility = Visibility.Collapsed;
        BootOverlay.Visibility = Visibility.Visible;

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

            var payload = await Task.Run(() => BuildHostSnapshotPayload(includeBootstrapExtras: true));
            await engine.BootstrapAppAsync(payload);

            await AppShellWebView.EnsureCoreWebView2Async();
            if (!_webViewReady)
            {
                AppShellWebView.CoreWebView2.Settings.IsStatusBarEnabled = false;
                AppShellWebView.CoreWebView2.Settings.AreDefaultContextMenusEnabled = false;
                AppShellWebView.WebMessageReceived += AppShellWebView_WebMessageReceived;
                _webViewReady = true;
            }

            var keyBytes = Encoding.UTF8.GetBytes("glass-app:" + engine.Token);
            var key = Convert.ToHexString(SHA256.HashData(keyBytes)).ToLowerInvariant();
            var siteIdStr = site?.Id.ToString() ?? "local-openlist";
            var theme = ActualTheme == ElementTheme.Dark ? "dark" : "light";
            var uri = new Uri($"{engine.BaseUrl}/v1/app-ui#key={key}&site_id={Uri.EscapeDataString(siteIdStr)}&platform=windows&theme={theme}");
            _bootstrappedSiteId = site?.Id;
            AppShellWebView.Source = uri;
            BootOverlay.Visibility = Visibility.Collapsed;
            DiagnosticLogger.Shared.Info("UnifiedShell", $"Loaded Liquid Glass 2.0 shell for site={site?.Name ?? "default"}");
        }
        catch (Exception ex)
        {
            DiagnosticLogger.Shared.Error("UnifiedShell", $"Init failed: {ex.Message}");
            BootProgressRing.IsActive = false;
            BootStatusText.Text = $"统一界面初始化失败：{ex.Message}";
            RetryBootButton.Visibility = Visibility.Visible;
        }
    }

    private void AppShellWebView_WebMessageReceived(WebView2 sender, CoreWebView2WebMessageReceivedEventArgs args)
    {
        var baseUrl = _coordinator.GlassEngine.BaseUrl;
        if (string.IsNullOrEmpty(baseUrl) || !args.Source.StartsWith(baseUrl, StringComparison.OrdinalIgnoreCase))
            return;

        try
        {
            using var doc = JsonDocument.Parse(args.WebMessageAsJson);
            var root = doc.RootElement;
            // Accept unversioned legacy pages, never guess how to handle another protocol.
            if (root.TryGetProperty("bridge_version", out var version) &&
                (version.ValueKind != JsonValueKind.Number || !version.TryGetInt32(out var major) || major != 1))
                return;
            var msgType = root.TryGetProperty("type", out var t) ? t.GetString() ?? "" : "";

            switch (msgType)
            {
                case "play":
                case "open_video":
                    HandleOpenVideo(root);
                    break;
                case "open_stream_url":
                    HandleOpenStreamUrl(root);
                    break;
                case "play_audio":
                case "play_queue":
                    HandlePlayAudio(root);
                    break;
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
                case "open_book":
                case "open_cloud_book":
                    HandleOpenBook(root);
                    break;
                case "download":
                case "download_file":
                    HandleDownload(root);
                    break;
                case "select_site":
                    if (root.TryGetProperty("site_id", out var sidEl) && Guid.TryParse(sidEl.GetString(), out var sid))
                    {
                        _coordinator.SelectedSiteId = sid;
                        _ = InitializeUnifiedShellAsync(force: true);
                    }
                    break;
                case "add_site":
                    MainWindow.Current?.OpenNativeUtilityPage(typeof(SettingsPage), "站点管理");
                    break;
                case "set_theme":
                    if (root.TryGetProperty("theme", out var thEl))
                    {
                        var th = thEl.GetString();
                        _coordinator.Settings.Theme = th == "dark" ? AppThemePreference.Dark : AppThemePreference.Light;
                        MainWindow.Current?.ApplyRequestedTheme(_coordinator.Settings.Theme);
                    }
                    break;
                case "copy_text":
                    if (root.TryGetProperty("text", out var txtEl))
                    {
                        var dp = new DataPackage();
                        dp.SetText(txtEl.GetString() ?? "");
                        Clipboard.SetContent(dp);
                    }
                    break;
                case "open_external_url":
                    if (root.TryGetProperty("url", out var uEl) && Uri.TryCreate(uEl.GetString(), UriKind.Absolute, out var uri))
                        _ = Launcher.LaunchUriAsync(uri);
                    break;
                case "host_action":
                    if (root.TryGetProperty("action", out var actEl))
                        HandleHostAction(actEl.GetString() ?? "");
                    break;
                case "scope_deleted":
                    HandleScopeDeleted(root);
                    break;
                case "scraper_saved":
                    HandleScraperSaved(root);
                    break;
                case "cloud_files_updated":
                    HandleCloudFilesUpdated(root);
                    break;
                case "clear_completed_transfers":
                    _ = _coordinator.TransferEngine.ClearFinishedAsync();
                    break;
                case "cancel_transfer":
                    if (root.TryGetProperty("id", out var tidEl) && Guid.TryParse(tidEl.GetString(), out var tid))
                        _ = _coordinator.TransferEngine.CancelTaskAsync(tid);
                    break;
            }
        }
        catch (Exception ex)
        {
            DiagnosticLogger.Shared.Error("UnifiedShell", $"Bridge message error: {ex.Message}");
            _coordinator.PostError($"操作失败：{ex.Message}");
        }
    }

    private void HandleHostAction(string action)
    {
        switch (action)
        {
            case "open_mount":
            case "open_cfapi":
                _coordinator.OpenPrimaryDriveInExplorer();
                break;
            case "mount_disk":
            {
                var cfg = _coordinator.VirtualDriveMounts.FirstOrDefault();
                if (cfg is not null) _ = _coordinator.MountVirtualDriveAsync(cfg);
                else MainWindow.Current?.OpenNativeUtilityPage(typeof(CloudDrivesPage), "资源管理器与虚拟磁盘");
                break;
            }
            case "unmount_disk":
            {
                var cfg = _coordinator.VirtualDriveMounts.FirstOrDefault(m => _coordinator.VirtualDriveManager.IsMounted(m.Id));
                if (cfg is not null) _ = _coordinator.UnmountVirtualDriveAsync(cfg.Id);
                break;
            }
            case "open_native_mount":
            case "refresh_cfapi":
                MainWindow.Current?.OpenNativeUtilityPage(typeof(CloudDrivesPage), "资源管理器与虚拟磁盘");
                break;
            case "manage_sync":
                MainWindow.Current?.OpenNativeUtilityPage(typeof(SyncManagerPage), "本地目录同步");
                break;
            case "restart_service":
                _ = _coordinator.RestartLocalOpenListAsync();
                break;
            case "rebuild_index":
                _coordinator.StartLocalDirectoryIndexing("/");
                _coordinator.PostInfo("已启动后台全站 SQLite 索引更新");
                break;
            case "music_hub_shown":
            case "music_hub_hidden":
                MainWindow.Current?.SetMusicHubVisible(action == "music_hub_shown");
                if (action == "music_hub_shown") PushAudioStateToWebView();
                break;
            case "export_diagnostics":
                _ = ExportDiagnosticsAsync();
                break;
            case "export_config":
            case "import_config":
            case "open_native_settings":
                MainWindow.Current?.OpenNativeUtilityPage(typeof(SettingsPage), "本机设置与配置互导");
                break;
        }
    }

    private bool _exportingDiagnostics;

    private async Task ExportDiagnosticsAsync()
    {
        if (_exportingDiagnostics) return;
        _exportingDiagnostics = true;
        try
        {
            var path = await _coordinator.ExportDiagnosticBundleToDesktopAsync();
            _coordinator.PostInfo($"诊断包已保存到桌面：{System.IO.Path.GetFileName(path)}");
        }
        catch (Exception ex)
        {
            _coordinator.PostError($"导出诊断包失败：{ex.Message}");
        }
        finally { _exportingDiagnostics = false; }
    }

    private void HandleOpenVideo(JsonElement root)
    {
        var remotePath = root.TryGetProperty("remote_path", out var rp) ? rp.GetString() ?? "" : "";
        var name = root.TryGetProperty("name", out var nm) ? nm.GetString() ?? "" : "";
        var title = root.TryGetProperty("title", out var tl) ? tl.GetString() ?? name : name;
        var sign = root.TryGetProperty("sign", out var sg) ? sg.GetString() ?? "" : "";
        var size = root.TryGetProperty("size", out var sz) && sz.TryGetInt64(out var lsz) ? lsz : 0L;
        if (string.IsNullOrWhiteSpace(remotePath)) return;

        var site = _coordinator.SelectedSite;
        var client = site is null ? null : _coordinator.GetClient(site.Id);
        if (client is null) return;

        var item = MakeRemoteItem(remotePath, name, size, sign, 2);
        var siblings = new List<RemoteFileItem>();
        if (root.TryGetProperty("queue", out var qEl) && qEl.ValueKind == JsonValueKind.Array)
        {
            foreach (var q in qEl.EnumerateArray())
            {
                var qp = q.TryGetProperty("remote_path", out var qrp) ? qrp.GetString() ?? "" : "";
                var qn = q.TryGetProperty("name", out var qnm) ? qnm.GetString() ?? "" : "";
                var qsg = q.TryGetProperty("sign", out var qsn) ? qsn.GetString() ?? "" : "";
                var qsz = q.TryGetProperty("size", out var qs) && qs.TryGetInt64(out var ql) ? ql : 0L;
                if (!string.IsNullOrWhiteSpace(qp))
                    siblings.Add(MakeRemoteItem(qp, qn, qsz, qsg, 2));
            }
        }
        new VideoPlayerWindow(client, item, siblings.Count > 0 ? siblings : null, displayName: title).ShowForOwner();
    }

    private void HandleOpenStreamUrl(JsonElement root)
    {
        var urlStr = root.TryGetProperty("url", out var u) ? u.GetString() ?? "" : "";
        var name = root.TryGetProperty("name", out var n) ? n.GetString() ?? "视频播放" : "视频播放";
        if (!Uri.TryCreate(urlStr, UriKind.Absolute, out var uri)) return;
        if (uri.Scheme != Uri.UriSchemeHttp && uri.Scheme != Uri.UriSchemeHttps) return;
        var client = _coordinator.SelectedSite is { } site ? _coordinator.GetClient(site.Id) : null;
        new VideoPlayerWindow(client, MakeRemoteItem("/"+name, name, 0, "", 2), direct: uri).ShowForOwner();
    }

    private void HandlePlayAudio(JsonElement root)
    {
        var site = _coordinator.SelectedSite;
        var client = site is null ? null : _coordinator.GetClient(site.Id);
        if (site is null || client is null) return;

        var startPath = root.TryGetProperty("start_path", out var sp) ? sp.GetString() ?? "" :
                        root.TryGetProperty("remote_path", out var rp0) ? rp0.GetString() ?? "" : "";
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
                items.Add(MakeRemoteItem(rp, nm, sz, sg, 3));
            }
        }
        var start = items.FirstOrDefault(x => string.Equals(x.Path, startPath, StringComparison.OrdinalIgnoreCase))
            ?? (string.IsNullOrWhiteSpace(startPath) ? items.FirstOrDefault() : MakeRemoteItem(startPath, "", 0, "", 3));
        if (start is null) return;
        if (items.Count == 0) items.Add(start);
        if (wantShuffle && !_audio.IsShuffle) _audio.ToggleShuffle();
        _audio.PlayFromFolder(site.Id, client, items, start);
        PushAudioStateToWebView();
    }

    private void HandleOpenBook(JsonElement root)
    {
        var rp = root.TryGetProperty("remote_path", out var rpe) ? rpe.GetString() ?? "" : "";
        if (string.IsNullOrWhiteSpace(rp)) return;
        var nm = root.TryGetProperty("name", out var nme) ? nme.GetString() ?? "" : "";
        var sg = root.TryGetProperty("sign", out var sge) ? sge.GetString() ?? "" : "";
        var sz = root.TryGetProperty("size", out var sze) && sze.TryGetInt64(out var lsz) ? lsz : 0L;
        var cfi = root.TryGetProperty("cfi", out var ce) ? ce.GetString() ?? "" : "";
        var pct = root.TryGetProperty("progress", out var pe) && pe.TryGetDouble(out var pd) ? pd : 0;
        var item = MakeRemoteItem(rp, nm, sz, sg, 4);
        MainWindow.Current?.OpenImmersiveBook(item, cfi, pct);
    }

    private void HandleDownload(JsonElement root)
    {
        var rp = root.TryGetProperty("remote_path", out var rpe) ? rpe.GetString() ?? "" : "";
        var nm = root.TryGetProperty("name", out var nme) ? nme.GetString() ?? "" : "";
        var sz = root.TryGetProperty("size", out var sze) && sze.TryGetInt64(out var lsz) ? lsz : 0L;
        if (string.IsNullOrWhiteSpace(rp) || _coordinator.SelectedSite is not { } site) return;
        var fileName = string.IsNullOrWhiteSpace(nm) ? Path.GetFileName(rp) : nm;
        _ = Task.Run(async () =>
        {
            var destDir = _coordinator.Settings.DefaultDownloadDirectory;
            Directory.CreateDirectory(destDir);
            await _coordinator.TransferEngine.EnqueueDownloadAsync(site.Id, rp, Path.Combine(destDir, fileName), sz);
            _coordinator.PostInfo($"已加入下载队列：{fileName}");
        });
    }

    private void HandleScopeDeleted(JsonElement root)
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
    }

    private void HandleScraperSaved(JsonElement root)
    {
        if (!root.TryGetProperty("config", out var cfgEl)) return;
        var cur = MediaScraperService.Shared.Settings;
        MediaScraperService.Shared.SaveSettings(new MediaScraperSettings
        {
            TmdbApiKey = cfgEl.TryGetProperty("tmdb_api_key", out var k) ? k.GetString() ?? cur.TmdbApiKey : cur.TmdbApiKey,
            TmdbApiBaseUrl = cfgEl.TryGetProperty("tmdb_api_base", out var ab) ? ab.GetString() ?? cur.TmdbApiBaseUrl : cur.TmdbApiBaseUrl,
            TmdbImageBaseUrl = cfgEl.TryGetProperty("tmdb_image_base", out var ib) ? ib.GetString() ?? cur.TmdbImageBaseUrl : cur.TmdbImageBaseUrl,
            BangumiApiBaseUrl = cfgEl.TryGetProperty("bangumi_api_base", out var bg) ? bg.GetString() ?? cur.BangumiApiBaseUrl : cur.BangumiApiBaseUrl,
            DefaultWritebackToCloud = cfgEl.TryGetProperty("default_writeback", out var wb) ? wb.GetBoolean() : cur.DefaultWritebackToCloud
        });
    }

    private void HandleCloudFilesUpdated(JsonElement root)
    {
        if (!root.TryGetProperty("dirs", out var dirsEl) || dirsEl.ValueKind != JsonValueKind.Array || _coordinator.SelectedSite is not { } activeSite)
            return;
        var dirs = new List<string>();
        foreach (var d in dirsEl.EnumerateArray())
        {
            var s = d.GetString();
            if (!string.IsNullOrWhiteSpace(s)) dirs.Add(s);
        }
        if (dirs.Count > 0)
            _coordinator.InvalidateDirectories(activeSite.Id, dirs);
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
}
