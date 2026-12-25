using System.Text.Json;
using System.Text.Json.Nodes;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using OpenListDrive.App.Services;
using OpenListDrive.App.State;
using OpenListDrive.Core.Models;
using OpenListDrive.Core.Paths;
using OpenListDrive.Core.Storage;
using Windows.Storage.Pickers;
using WinRT.Interop;

namespace OpenListDrive.App.Views;

public sealed record SiteRowVm(SiteProfile Site, string Title, string Detail, string Status);

public sealed partial class SettingsPage : Page
{
    private readonly AppCoordinator _coordinator = App.Coordinator;

    public SettingsPage()
    {
        InitializeComponent();
        Loaded += (_, _) => LoadFromSettings();
    }

    private void LoadFromSettings()
    {
        var s = _coordinator.Settings;
        LaunchAtLoginSwitch.IsOn = s.LaunchAtLogin;
        KeepRunningSwitch.IsOn = s.KeepRunningWhenWindowClosed;
        ThemeCombo.SelectedIndex = s.Theme switch
        {
            AppThemePreference.Light => 1,
            AppThemePreference.Dark => 2,
            _ => 0
        };
        MaxUpBox.Value = s.MaxConcurrentUploads;
        MaxDownBox.Value = s.MaxConcurrentDownloads;
        UpLimitBox.Value = s.UploadSpeedLimitKBps;
        DownLimitBox.Value = s.DownloadSpeedLimitKBps;
        LocalIndexSwitch.IsOn = s.EnableLocalDirectoryIndex;
        SmartMediaSwitch.IsOn = s.EnableSmartMediaSidecars;
        ExplorerMenuSwitch.IsOn = s.EnableExplorerContextMenu;
        LanShareSwitch.IsOn = s.EnableLanSharing;
        PublicShareUrlBox.Text = s.PublicShareBaseUrl;
        RefreshSitesList();
    }

    private void RefreshSitesList()
    {
        SitesListView.ItemsSource = _coordinator.Sites.Select(site =>
        {
            var kind = site.Kind switch
            {
                SiteKind.LocalOpenList => "本机内置 OpenList",
                SiteKind.StandaloneWebDav => "独立 WebDAV",
                _ => "远程 OpenList (NAS/VPS/Docker)"
            };
            var status = site.AuthState switch
            {
                SiteAuthState.Authenticated => "已连接",
                SiteAuthState.Expired => "认证失效",
                SiteAuthState.Unreachable => "无法连接",
                _ => "未登录"
            };
            return new SiteRowVm(site, $"{site.Name}  [{kind}]", $"{site.BaseUrl}  •  账号：{site.Username}", status);
        }).ToList();
    }

    private async void SaveSettings_Click(object sender, RoutedEventArgs e)
    {
        var s = _coordinator.Settings;
        s.LaunchAtLogin = LaunchAtLoginSwitch.IsOn;
        s.KeepRunningWhenWindowClosed = KeepRunningSwitch.IsOn;
        s.Theme = ThemeCombo.SelectedIndex switch
        {
            1 => AppThemePreference.Light,
            2 => AppThemePreference.Dark,
            _ => AppThemePreference.System
        };
        s.MaxConcurrentUploads = (int)Math.Clamp(MaxUpBox.Value, 1, 12);
        s.MaxConcurrentDownloads = (int)Math.Clamp(MaxDownBox.Value, 1, 12);
        s.UploadSpeedLimitKBps = (int)Math.Max(0, UpLimitBox.Value);
        s.DownloadSpeedLimitKBps = (int)Math.Max(0, DownLimitBox.Value);
        s.EnableLocalDirectoryIndex = LocalIndexSwitch.IsOn;
        s.EnableSmartMediaSidecars = SmartMediaSwitch.IsOn;
        s.EnableExplorerContextMenu = ExplorerMenuSwitch.IsOn;
        s.EnableLanSharing = LanShareSwitch.IsOn;
        s.LocalOpenListAllowLan = LanShareSwitch.IsOn;
        s.PublicShareBaseUrl = PublicShareUrlBox.Text.Trim();

        await _coordinator.SaveSettingsAsync();
        _coordinator.PostInfo("设置已保存并立即生效");
    }

    private async void AddSite_Click(object sender, RoutedEventArgs e)
    {
        var nameBox = new TextBox { Header = "站点名称", PlaceholderText = "例如：家庭 NAS OpenList" };
        var kindCombo = new ComboBox
        {
            Header = "协议类型",
            ItemsSource = new[] { "远程 OpenList (NAS / VPS / Docker)", "独立 WebDAV 服务器" },
            SelectedIndex = 0
        };
        var urlBox = new TextBox { Header = "服务器地址", PlaceholderText = "https://nas.example.com:5244" };
        var userBox = new TextBox { Header = "用户名", Text = "admin" };
        var pwdBox = new PasswordBox { Header = "密码（加密保存于 Windows 凭据管理器）" };

        var panel = new StackPanel { Spacing = 10 };
        panel.Children.Add(nameBox);
        panel.Children.Add(kindCombo);
        panel.Children.Add(urlBox);
        panel.Children.Add(userBox);
        panel.Children.Add(pwdBox);

        var dlg = new ContentDialog
        {
            Title = "添加远程服务器",
            Content = panel,
            PrimaryButtonText = "保存并连接",
            CloseButtonText = "取消",
            DefaultButton = ContentDialogButton.Primary,
            XamlRoot = XamlRoot
        };
        if (await dlg.ShowAsync() != ContentDialogResult.Primary) return;

        var profile = new SiteProfile
        {
            Name = string.IsNullOrWhiteSpace(nameBox.Text) ? "远程 OpenList" : nameBox.Text.Trim(),
            Kind = kindCombo.SelectedIndex == 1 ? SiteKind.StandaloneWebDav : SiteKind.RemoteOpenList,
            BaseUrl = urlBox.Text.Trim(),
            Username = userBox.Text.Trim()
        };
        await _coordinator.AddOrUpdateSiteAsync(profile, password: pwdBox.Password);
        RefreshSitesList();
    }

    private async void ReconnectSite_Click(object sender, RoutedEventArgs e)
    {
        if (SitesListView.SelectedItem is SiteRowVm row)
        {
            await _coordinator.ConnectSiteAsync(row.Site);
            RefreshSitesList();
        }
    }

    private async void RemoveSite_Click(object sender, RoutedEventArgs e)
    {
        if (SitesListView.SelectedItem is SiteRowVm row)
        {
            if (row.Site.IsLocal)
            {
                _coordinator.PostError("内置本机站点不可删除，可在设置中切换为纯远程模式");
                return;
            }
            await _coordinator.RemoveSiteAsync(row.Site);
            RefreshSitesList();
        }
    }

    private async void CheckAppUpdate_Click(object sender, RoutedEventArgs e)
    {
        try
        {
            var upd = await _coordinator.AppUpdateManager.CheckForUpdatesAsync(_coordinator.Settings.AppUpdateFeedUrl);
            if (upd is null)
            {
                _coordinator.PostInfo("当前已是最新版本 OpenList Drive for Windows");
                return;
            }
            _coordinator.PostInfo($"发现新版本 {upd.Version}：{upd.ReleaseNotesUrl}");
        }
        catch (Exception ex) { _coordinator.PostError($"检查更新失败：{ex.Message}"); }
    }

    private async void ExportConfig_Click(object sender, RoutedEventArgs e)
    {
        try
        {
            ConfigTransferStatusText.Text = "正在打包四端通用配置文件…";
            var root = new JsonObject
            {
                ["schema_version"] = 1,
                ["format"] = "openlistdrive_glass_config",
                ["exported_at"] = DateTimeOffset.UtcNow.ToString("O"),
                ["source_platform"] = "windows"
            };

            var sitesArr = new JsonArray();
            foreach (var site in _coordinator.Sites)
            {
                var creds = _coordinator.CredentialVault.Load(site.Id);
                var kindStr = site.Kind switch
                {
                    SiteKind.LocalOpenList => "local_openlist",
                    SiteKind.StandaloneWebDav => "webdav",
                    _ => "remote_openlist"
                };
                sitesArr.Add(new JsonObject
                {
                    ["id"] = site.Id.ToString("D"),
                    ["name"] = site.Name,
                    ["kind"] = kindStr,
                    ["is_local"] = site.IsLocal,
                    ["base_url"] = site.BaseUrl,
                    ["username"] = site.Username,
                    ["password"] = creds?.Password ?? "",
                    ["token"] = creds?.Token ?? "",
                    ["root_path"] = site.RootPath
                });
            }
            root["sites"] = sitesArr;

            var scopesArr = new JsonArray();
            foreach (var sc in _coordinator.Database.ListLibraryScopes())
            {
                scopesArr.Add(new JsonObject
                {
                    ["scope_id"] = sc.ScopeId,
                    ["site_id"] = sc.SiteId.ToString("D"),
                    ["root_path"] = sc.RootPath,
                    ["kind"] = sc.Kind,
                    ["scrape_provider"] = sc.ScrapeProvider,
                    ["writeback_nfo"] = sc.WritebackNfo,
                    ["label"] = sc.Label
                });
            }
            root["scopes"] = scopesArr;

            var scraper = MediaScraperService.Shared.Settings;
            root["scraper"] = new JsonObject
            {
                ["tmdb_api_key"] = scraper.TmdbApiKey,
                ["tmdb_api_base"] = scraper.TmdbApiBaseUrl,
                ["bangumi_api_base"] = scraper.BangumiApiBaseUrl,
                ["default_writeback"] = scraper.DefaultWritebackToCloud
            };

            var photoSources = new JsonArray();
            var firstAlbumRoot = "";
            foreach (var src in _coordinator.PhotoLibrary.Sources)
            {
                if (string.IsNullOrEmpty(firstAlbumRoot)) firstAlbumRoot = src.RemotePath;
                photoSources.Add(new JsonObject
                {
                    ["remote_path"] = src.RemotePath,
                    ["title"] = src.Title
                });
            }
            root["photos"] = new JsonObject
            {
                ["album_root"] = firstAlbumRoot,
                ["sources"] = photoSources
            };

            root["music"] = new JsonObject
            {
                ["lrclib_enabled"] = AudioPlaybackService.Shared.LrclibAutoFetchEnabled
            };

            var engineJson = await _coordinator.GlassEngine.ExportConfigBundleJsonAsync();
            if (!string.IsNullOrWhiteSpace(engineJson))
            {
                try { root["engine_data"] = JsonNode.Parse(engineJson); } catch { }
            }

            var picker = new FileSavePicker
            {
                SuggestedStartLocation = PickerLocationId.DocumentsLibrary,
                SuggestedFileName = $"OpenListDrive-Glass-Config-{DateTime.Now:yyyyMMdd}"
            };
            picker.FileTypeChoices.Add("OpenList Drive 配置文件", new List<string> { ".json" });
            if (MainWindow.Current is not null)
                InitializeWithWindow.Initialize(picker, WindowNative.GetWindowHandle(MainWindow.Current));

            var file = await picker.PickSaveFileAsync();
            if (file is null)
            {
                ConfigTransferStatusText.Text = "";
                return;
            }

            var serialized = root.ToJsonString(new JsonSerializerOptions { WriteIndented = true });
            await File.WriteAllTextAsync(file.Path, serialized);
            ConfigTransferStatusText.Text = $"已成功导出至：{file.Path}（共 {sitesArr.Count} 个站点、{scopesArr.Count} 个中心目录）";
            _coordinator.PostInfo("跨端配置文件已导出，可直接导入 macOS / Android / iOS");
        }
        catch (Exception ex)
        {
            ConfigTransferStatusText.Text = $"导出失败：{ex.Message}";
            _coordinator.PostError($"导出配置文件失败：{ex.Message}");
        }
    }

    private async void ImportConfig_Click(object sender, RoutedEventArgs e)
    {
        try
        {
            var picker = new FileOpenPicker
            {
                SuggestedStartLocation = PickerLocationId.DocumentsLibrary,
                ViewMode = PickerViewMode.List
            };
            picker.FileTypeFilter.Add(".json");
            if (MainWindow.Current is not null)
                InitializeWithWindow.Initialize(picker, WindowNative.GetWindowHandle(MainWindow.Current));

            var file = await picker.PickSingleFileAsync();
            if (file is null) return;

            ConfigTransferStatusText.Text = "正在解析并合并跨端配置…";
            var text = await File.ReadAllTextAsync(file.Path);
            var root = JsonNode.Parse(text)?.AsObject();
            if (root is null)
            {
                ConfigTransferStatusText.Text = "配置文件格式无效（非 JSON 对象）";
                return;
            }

            int importedSites = 0, importedScopes = 0, importedPhotos = 0;

            // 1. Merge remote sites (preserve local OpenList intact)
            if (root["sites"] is JsonArray sitesArr)
            {
                foreach (var node in sitesArr)
                {
                    if (node is not JsonObject obj) continue;
                    var isLocal = obj["is_local"]?.GetValue<bool>() ?? false;
                    var baseUrl = (obj["base_url"]?.GetValue<string>() ?? "").Trim().TrimEnd('/');
                    if (isLocal || string.IsNullOrWhiteSpace(baseUrl)) continue;

                    var name = (obj["name"]?.GetValue<string>() ?? "").Trim();
                    var kindStr = (obj["kind"]?.GetValue<string>() ?? "remote_openlist").Trim().ToLowerInvariant();
                    var username = (obj["username"]?.GetValue<string>() ?? "admin").Trim();
                    var password = obj["password"]?.GetValue<string>() ?? "";
                    var token = obj["token"]?.GetValue<string>() ?? "";
                    var rootPath = OpenListPath.Normalize(obj["root_path"]?.GetValue<string>() ?? "/");

                    var existing = _coordinator.Sites.FirstOrDefault(s =>
                        !s.IsLocal && s.BaseUrl.Trim().TrimEnd('/').Equals(baseUrl, StringComparison.OrdinalIgnoreCase));
                    var profile = existing ?? new SiteProfile
                    {
                        Id = Guid.NewGuid(),
                        Kind = kindStr == "webdav" ? SiteKind.StandaloneWebDav : SiteKind.RemoteOpenList
                    };
                    profile.Name = string.IsNullOrWhiteSpace(name) ? (existing?.Name ?? "远程 OpenList") : name;
                    profile.BaseUrl = baseUrl;
                    profile.Username = username;
                    profile.RootPath = rootPath;
                    await _coordinator.AddOrUpdateSiteAsync(
                        profile,
                        password: string.IsNullOrEmpty(password) ? null : password,
                        token: string.IsNullOrEmpty(token) ? null : token);
                    importedSites++;
                }
            }

            // 2. Merge 3-center library scopes onto active site
            var activeSite = _coordinator.SelectedSite;
            var activeSiteId = activeSite?.Id ?? Guid.Empty;
            var existingScopes = _coordinator.Database.ListLibraryScopes();
            var scopeNodes = new List<JsonObject>();
            if (root["scopes"] is JsonArray topScopes)
                foreach (var n in topScopes) if (n is JsonObject o) scopeNodes.Add(o);
            if (root["engine_data"]?["scopes"] is JsonArray engScopes)
                foreach (var n in engScopes) if (n is JsonObject o) scopeNodes.Add(o);

            if (activeSiteId != Guid.Empty)
            {
                var seenKeys = new HashSet<string>(
                    existingScopes.Select(s => $"{s.SiteId:D}|{s.Kind}|{OpenListPath.Normalize(s.RootPath)}"),
                    StringComparer.OrdinalIgnoreCase);
                foreach (var obj in scopeNodes)
                {
                    var rp = OpenListPath.Normalize(obj["root_path"]?.GetValue<string>() ?? "");
                    var kind = (obj["kind"]?.GetValue<string>() ?? "").Trim();
                    if (string.IsNullOrWhiteSpace(rp) || string.IsNullOrWhiteSpace(kind)) continue;
                    var dedupeKey = $"{activeSiteId:D}|{kind}|{rp}";
                    if (!seenKeys.Add(dedupeKey)) continue;
                    var wb = obj["writeback_nfo"]?.GetValue<bool>() ?? (kind is "movie" or "tv" or "anime");
                    var lbl = (obj["label"]?.GetValue<string>() ?? "").Trim();
                    if (string.IsNullOrWhiteSpace(lbl)) lbl = OpenListPath.Basename(rp);
                    var prov = (obj["scrape_provider"]?.GetValue<string>() ?? "").Trim();
                    if (string.IsNullOrWhiteSpace(prov)) prov = kind == "anime" ? "bangumi" : (kind is "movie" or "tv" ? "tmdb" : "local");
                    _coordinator.Database.UpsertLibraryScope(new MetadataDatabase.LibraryScopeRow(
                        Guid.NewGuid().ToString("N"), activeSiteId, rp, kind, prov, wb, lbl,
                        DateTimeOffset.UtcNow.ToUnixTimeSeconds()));
                    importedScopes++;
                }
            }

            // 3. Scraper config
            if (root["scraper"] is JsonObject scObj)
            {
                var cur = MediaScraperService.Shared.Settings;
                var key = (scObj["tmdb_api_key"]?.GetValue<string>() ?? "").Trim();
                var tmdbBase = (scObj["tmdb_api_base"]?.GetValue<string>() ?? "").Trim();
                var bgmBase = (scObj["bangumi_api_base"]?.GetValue<string>() ?? "").Trim();
                MediaScraperService.Shared.SaveSettings(new MediaScraperSettings
                {
                    TmdbApiKey = string.IsNullOrEmpty(key) ? cur.TmdbApiKey : key,
                    TmdbApiBaseUrl = string.IsNullOrEmpty(tmdbBase) ? cur.TmdbApiBaseUrl : tmdbBase,
                    TmdbImageBaseUrl = cur.TmdbImageBaseUrl,
                    BangumiApiBaseUrl = string.IsNullOrEmpty(bgmBase) ? cur.BangumiApiBaseUrl : bgmBase,
                    DefaultWritebackToCloud = scObj["default_writeback"]?.GetValue<bool>() ?? cur.DefaultWritebackToCloud
                });
            }

            // 4. Photo album sources
            if (root["photos"] is JsonObject phObj && activeSite is not null)
            {
                var client = _coordinator.GetClient(activeSite.Id);
                var photoPaths = new List<(string Path, string Title)>();
                if (phObj["sources"] is JsonArray srcArr)
                {
                    foreach (var n in srcArr)
                    {
                        if (n is not JsonObject o) continue;
                        var rp = OpenListPath.Normalize(o["remote_path"]?.GetValue<string>() ?? "");
                        if (!string.IsNullOrWhiteSpace(rp) && rp != "/")
                            photoPaths.Add((rp, o["title"]?.GetValue<string>() ?? OpenListPath.Basename(rp)));
                    }
                }
                var albumRoot = OpenListPath.Normalize(phObj["album_root"]?.GetValue<string>() ?? "");
                if (photoPaths.Count == 0 && !string.IsNullOrWhiteSpace(albumRoot) && albumRoot != "/")
                    photoPaths.Add((albumRoot, OpenListPath.Basename(albumRoot)));

                foreach (var (rp, title) in photoPaths)
                {
                    if (_coordinator.PhotoLibrary.Sources.Any(s =>
                            s.SiteId == activeSite.Id && s.RemotePath.Equals(rp, StringComparison.OrdinalIgnoreCase)))
                        continue;
                    if (client is not null)
                        _ = _coordinator.PhotoLibrary.AddSourceAndScanAsync(activeSite.Id, rp, title, client);
                    importedPhotos++;
                }
            }

            // 5. Music LRCLIB toggle
            if (root["music"]?["lrclib_enabled"] is JsonValue lrVal && lrVal.TryGetValue<bool>(out var lrEnabled))
                AudioPlaybackService.Shared.LrclibAutoFetchEnabled = lrEnabled;

            // 6. Forward unified engine_data (favorites, skip configs, playlists, book sources) to engine-go
            var enginePayload = new JsonObject
            {
                ["target_site_id"] = activeSiteId == Guid.Empty ? "" : activeSiteId.ToString("D")
            };
            if (root["engine_data"] is not null)
                enginePayload["engine_data"] = root["engine_data"]!.DeepClone();
            if (root["scopes"] is not null)
                enginePayload["scopes"] = root["scopes"]!.DeepClone();
            _ = await _coordinator.GlassEngine.ImportConfigBundleJsonAsync(enginePayload.ToJsonString());

            RefreshSitesList();
            var summary = $"导入完成：远程站点 {importedSites} 个、中心目录 {importedScopes} 个、相册目录 {importedPhotos} 个（已同步刮削设置、歌词与统一引擎数据）";
            ConfigTransferStatusText.Text = summary;
            _coordinator.PostInfo(summary);
        }
        catch (Exception ex)
        {
            ConfigTransferStatusText.Text = $"导入失败：{ex.Message}";
            _coordinator.PostError($"导入配置文件失败：{ex.Message}");
        }
    }
}
