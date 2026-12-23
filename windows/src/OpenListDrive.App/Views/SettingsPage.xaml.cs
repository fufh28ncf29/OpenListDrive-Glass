using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using OpenListDrive.App.State;
using OpenListDrive.Core.Models;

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
}
