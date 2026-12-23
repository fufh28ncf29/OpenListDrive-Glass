using System.Diagnostics;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using OpenListDrive.App.Services;
using OpenListDrive.App.State;
using OpenListDrive.App.Views.Dialogs;
using OpenListDrive.Core.Models;
using OpenListDrive.SDK;

namespace OpenListDrive.App.Views;

public sealed record Aria2TaskRowVm(OpenListOfflineTaskItem Raw)
{
    public string Id => Raw.Id;
    public string Name => string.IsNullOrWhiteSpace(Raw.Name) ? Raw.Id : Raw.Name;
    public string StageLabel => Raw.StageLabel;
    public string ProgressText => $"{Raw.Progress:0.0}%";
    public string Error => Raw.Error;
    public bool IsTransferStage => Raw.IsTransferStage;
}

public sealed record QbTorrentRowVm(QbTorrentItem Raw)
{
    public string Hash => Raw.Hash;
    public string Name => Raw.Name;
    public string StageLabel => Raw.StageLabel;
    public string MetaText => $"{Raw.Progress:0.0}% · {UiHelpers.FormatBytes(Raw.Size)}{(string.IsNullOrWhiteSpace(Raw.Category) ? "" : $" · 分类：{Raw.Category}")}";
    public string SpeedRatioText => $"↓ {UiHelpers.FormatSpeed(Raw.DlSpeed)}  ↑ {UiHelpers.FormatSpeed(Raw.UpSpeed)}  分享率 {Raw.Ratio:0.00}";
}

public sealed partial class DevicesPage : Page
{
    private readonly AppCoordinator _coordinator = App.Coordinator;
    private readonly NasMultiServiceClient _nasClient = new();
    private List<NasDeviceConfig> _devices = new();
    private NasDeviceConfig? _activeDevice;
    private string _activeQbBaseUrl = "";
    private string _activeDsmBaseUrl = "";
    private string _activeDsmSid = "";

    public DevicesPage()
    {
        InitializeComponent();
        Loaded += (_, _) => ReloadDevicesAndSites();
    }

    private void ReloadDevicesAndSites()
    {
        _devices = NasDeviceStore.Shared.Devices.ToList();
        if (_devices.Count == 0)
        {
            var remoteSite = _coordinator.Sites.FirstOrDefault(s => s.Kind != SiteKind.LocalOpenList);
            var initial = new NasDeviceConfig
            {
                Name = "家庭群晖 NAS",
                LinkedOpenListSiteId = remoteSite?.Id,
                OpenListLanUrl = remoteSite?.BaseUrl ?? ""
            };
            NasDeviceStore.Shared.Upsert(initial);
            _devices = NasDeviceStore.Shared.Devices.ToList();
        }
        DeviceCombo.ItemsSource = _devices.Select(d => d.Name).ToList();
        DeviceCombo.SelectedIndex = 0;
        _activeDevice = _devices[0];

        var siteNames = _coordinator.Sites.Select(s => $"{s.Name} ({(s.Kind == SiteKind.LocalOpenList ? "本机" : "远程 NAS")})").ToList();
        Aria2SiteCombo.ItemsSource = siteNames;
        var preferredIdx = _coordinator.Sites.FindIndex(s => s.Id == _activeDevice.LinkedOpenListSiteId);
        if (preferredIdx < 0) preferredIdx = _coordinator.Sites.FindIndex(s => s.Kind != SiteKind.LocalOpenList);
        if (preferredIdx < 0 && _coordinator.Sites.Count > 0) preferredIdx = 0;
        if (preferredIdx >= 0) Aria2SiteCombo.SelectedIndex = preferredIdx;

        UpdateAria2Preview();
        _ = ProbeActiveDeviceRoutesAsync();
    }

    private void DeviceCombo_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (DeviceCombo.SelectedIndex >= 0 && DeviceCombo.SelectedIndex < _devices.Count)
        {
            _activeDevice = _devices[DeviceCombo.SelectedIndex];
            _ = ProbeActiveDeviceRoutesAsync();
        }
    }

    private void SwitchSection_Click(object sender, RoutedEventArgs e)
    {
        var tag = (sender as FrameworkElement)?.Tag as string ?? "aria2";
        Aria2Panel.Visibility = tag == "aria2" ? Visibility.Visible : Visibility.Collapsed;
        QbPanel.Visibility = tag == "qb" ? Visibility.Visible : Visibility.Collapsed;
        DsmPanel.Visibility = tag == "dsm" ? Visibility.Visible : Visibility.Collapsed;
        TailscalePanel.Visibility = tag == "tailscale" ? Visibility.Visible : Visibility.Collapsed;
    }

    private async void ProbeRoutes_Click(object sender, RoutedEventArgs e) => await ProbeActiveDeviceRoutesAsync();

    private async Task ProbeActiveDeviceRoutesAsync()
    {
        if (_activeDevice is null) return;
        RouteStatusBadge.Text = "正在探测局域网 / Tailscale…";
        var openlistEps = NasDeviceStore.BuildEndpoints("ol", _activeDevice.OpenListLanUrl, _activeDevice.OpenListTailscaleUrl, _activeDevice.OpenListPublicUrl);
        if (openlistEps.Count > 0)
        {
            var r = await _nasClient.ProbeBestEndpointAsync(openlistEps, "/api/public/settings");
            RouteStatusBadge.Text = $"{r.RouteLabel} · {r.StatusMessage}";
        }
        else
        {
            RouteStatusBadge.Text = "请在「配置 NAS」填写局域网 / Tailscale 地址";
        }
    }

    private async void EditDevice_Click(object sender, RoutedEventArgs e)
    {
        var cfg = _activeDevice ?? new NasDeviceConfig();
        var nameBox = new TextBox { Header = "NAS 设备名称", Text = cfg.Name };
        var olLan = new TextBox { Header = "NAS OpenList 局域网地址", Text = cfg.OpenListLanUrl, PlaceholderText = "http://192.168.x.x:5244" };
        var olTs = new TextBox { Header = "NAS OpenList Tailscale 地址", Text = cfg.OpenListTailscaleUrl, PlaceholderText = "http://100.x.x.x:5244" };
        var olPub = new TextBox { Header = "NAS OpenList 公网 HTTPS（可选）", Text = cfg.OpenListPublicUrl };
        var qbLan = new TextBox { Header = "qBittorrent 局域网地址", Text = cfg.QbLanUrl, PlaceholderText = "http://192.168.x.x:8080" };
        var qbTs = new TextBox { Header = "qBittorrent Tailscale 地址", Text = cfg.QbTailscaleUrl };
        var qbUser = new TextBox { Header = "qBittorrent 用户名", Text = cfg.QbUsername };
        var qbPass = new PasswordBox { Header = "qBittorrent 密码（DPAPI 加密保存）", Password = NasDeviceStore.UnprotectSecret(cfg.QbPasswordProtected) };
        var dsmLan = new TextBox { Header = "群晖 DSM 局域网地址", Text = cfg.DsmLanUrl, PlaceholderText = "https://192.168.x.x:5001" };
        var dsmTs = new TextBox { Header = "群晖 DSM Tailscale 地址", Text = cfg.DsmTailscaleUrl };
        var dsmUser = new TextBox { Header = "DSM 用户名", Text = cfg.DsmUsername };
        var dsmPass = new PasswordBox { Header = "DSM 密码（DPAPI 加密保存）", Password = NasDeviceStore.UnprotectSecret(cfg.DsmPasswordProtected) };
        var tsTailnet = new TextBox { Header = "Tailscale Tailnet（留空默认 -）", Text = cfg.TailscaleTailnet };
        var tsToken = new PasswordBox { Header = "Tailscale 只读 API Token（可选）", Password = NasDeviceStore.UnprotectSecret(cfg.TailscaleApiTokenProtected) };

        var stack = new StackPanel { Spacing = 8 };
        foreach (UIElement el in new UIElement[] { nameBox, olLan, olTs, olPub, qbLan, qbTs, qbUser, qbPass, dsmLan, dsmTs, dsmUser, dsmPass, tsTailnet, tsToken })
            stack.Children.Add(el);

        var dlg = new ContentDialog
        {
            Title = "配置家庭 NAS 多服务实例",
            Content = new ScrollViewer { Content = stack, MaxHeight = 520 },
            PrimaryButtonText = "保存配置",
            CloseButtonText = "取消",
            XamlRoot = XamlRoot
        };
        if (await dlg.ShowAsync() != ContentDialogResult.Primary) return;

        cfg.Name = string.IsNullOrWhiteSpace(nameBox.Text) ? "家庭群晖 NAS" : nameBox.Text.Trim();
        cfg.OpenListLanUrl = olLan.Text.Trim();
        cfg.OpenListTailscaleUrl = olTs.Text.Trim();
        cfg.OpenListPublicUrl = olPub.Text.Trim();
        cfg.QbLanUrl = qbLan.Text.Trim();
        cfg.QbTailscaleUrl = qbTs.Text.Trim();
        cfg.QbUsername = qbUser.Text.Trim();
        cfg.QbPasswordProtected = NasDeviceStore.ProtectSecret(qbPass.Password);
        cfg.DsmLanUrl = dsmLan.Text.Trim();
        cfg.DsmTailscaleUrl = dsmTs.Text.Trim();
        cfg.DsmUsername = dsmUser.Text.Trim();
        cfg.DsmPasswordProtected = NasDeviceStore.ProtectSecret(dsmPass.Password);
        cfg.TailscaleTailnet = string.IsNullOrWhiteSpace(tsTailnet.Text) ? "-" : tsTailnet.Text.Trim();
        cfg.TailscaleApiTokenProtected = NasDeviceStore.ProtectSecret(tsToken.Password);

        NasDeviceStore.Shared.Upsert(cfg);
        ReloadDevicesAndSites();
        _coordinator.PostInfo($"已保存 NAS「{cfg.Name}」配置（凭据已通过 Windows DPAPI 隔离加密）");
    }

    // MARK: - 1. Remote OpenList Aria2 Offline Download

    private SiteProfile? SelectedAria2Site =>
        Aria2SiteCombo.SelectedIndex >= 0 && Aria2SiteCombo.SelectedIndex < _coordinator.Sites.Count
            ? _coordinator.Sites[Aria2SiteCombo.SelectedIndex] : null;

    private void Aria2SiteCombo_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        UpdateAria2Preview();
        _ = RefreshAria2ToolsAndTasksAsync();
    }

    private void UpdateAria2Preview()
    {
        var site = SelectedAria2Site;
        var tool = Aria2ToolCombo.SelectedItem as string ?? "aria2";
        var path = string.IsNullOrWhiteSpace(Aria2TargetPathBox.Text) ? "/" : Aria2TargetPathBox.Text.Trim();
        Aria2PreviewText.Text = site is null
            ? "提交预览：请先选择一个远程 OpenList 站点"
            : $"执行链路：{site.Name} → {tool} → {path}（提交后关闭本客户端，NAS 仍将继续完成下载与转存）";
    }

    private async Task RefreshAria2ToolsAndTasksAsync()
    {
        if (SelectedAria2Site is not { } site) return;
        var token = _coordinator.CredentialVault.Load(site.Id)?.Token;
        try
        {
            var tools = await _nasClient.FetchOfflineDownloadToolsAsync(site.BaseUrl, token, Aria2TargetPathBox.Text);
            Aria2ToolCombo.ItemsSource = tools.Count > 0 ? tools : new[] { "aria2" };
            Aria2ToolCombo.SelectedIndex = 0;
            UpdateAria2Preview();
            if (tools.Count == 0)
                Aria2StatusText.Text = "未探测到可用离线下载工具：请检查 NAS OpenList 的 Aria2 RPC 地址/密钥、临时目录权限及账号权限（不会静默改为本机下载）。";

            var tasks = await _nasClient.FetchOfflineTasksAsync(site.BaseUrl, token);
            Aria2TasksList.ItemsSource = tasks.Select(t => new Aria2TaskRowVm(t)).ToList();
        }
        catch (Exception ex)
        {
            Aria2StatusText.Text = $"查询远程离线任务失败：{ex.Message}";
        }
    }

    private async void PickAria2RemoteFolder_Click(object sender, RoutedEventArgs e)
    {
        if (SelectedAria2Site is not { } site || _coordinator.GetClient(site.Id) is not { } client)
        {
            _coordinator.PostError("请先连接选定的远程 OpenList 站点");
            return;
        }
        var picker = new RemoteFolderPickerDialog(client, Aria2TargetPathBox.Text)
        {
            Title = $"选择「{site.Name}」的离线下载目标目录",
            XamlRoot = XamlRoot
        };
        if (await picker.ShowAsync() == ContentDialogResult.Primary && !string.IsNullOrWhiteSpace(picker.SelectedPath))
        {
            Aria2TargetPathBox.Text = picker.SelectedPath;
            UpdateAria2Preview();
        }
    }

    private async void RefreshAria2Tasks_Click(object sender, RoutedEventArgs e) => await RefreshAria2ToolsAndTasksAsync();

    private async void SubmitAria2_Click(object sender, RoutedEventArgs e)
    {
        if (SelectedAria2Site is not { } site) { _coordinator.PostError("请选择执行站点"); return; }
        var token = _coordinator.CredentialVault.Load(site.Id)?.Token;
        var urls = (Aria2UrlsBox.Text ?? "").Split(['\r', '\n'], StringSplitOptions.RemoveEmptyEntries);
        var tool = Aria2ToolCombo.SelectedItem as string ?? "aria2";
        var res = await _nasClient.SubmitOfflineDownloadAsync(site.Id.ToString("N"), site.BaseUrl, token, Aria2TargetPathBox.Text, urls, tool);
        Aria2StatusText.Text = res.Message;
        if (res.Accepted)
        {
            Aria2UrlsBox.Text = "";
            _coordinator.PostInfo(res.Message);
            await RefreshAria2ToolsAndTasksAsync();
        }
        else _coordinator.PostError(res.Message);
    }

    private async void RetryAria2Task_Click(object sender, RoutedEventArgs e)
    {
        if (SelectedAria2Site is not { } site || (sender as FrameworkElement)?.Tag is not Aria2TaskRowVm vm) return;
        var token = _coordinator.CredentialVault.Load(site.Id)?.Token;
        await _nasClient.OperateOfflineTaskAsync(site.BaseUrl, token, vm.IsTransferStage, "retry", vm.Id);
        await RefreshAria2ToolsAndTasksAsync();
    }

    private async void DeleteAria2Task_Click(object sender, RoutedEventArgs e)
    {
        if (SelectedAria2Site is not { } site || (sender as FrameworkElement)?.Tag is not Aria2TaskRowVm vm) return;
        var token = _coordinator.CredentialVault.Load(site.Id)?.Token;
        await _nasClient.OperateOfflineTaskAsync(site.BaseUrl, token, vm.IsTransferStage, "delete", vm.Id);
        await RefreshAria2ToolsAndTasksAsync();
    }

    // MARK: - 2. qBittorrent Native Control & Full WebUI

    private async void RefreshQb_Click(object sender, RoutedEventArgs e) => await RefreshQbAsync();

    private async Task RefreshQbAsync()
    {
        if (_activeDevice is null) return;
        var eps = NasDeviceStore.BuildEndpoints("qb", _activeDevice.QbLanUrl, _activeDevice.QbTailscaleUrl);
        if (eps.Count == 0) { QbVersionText.Text = "请先在「配置 NAS」中填写 qBittorrent 地址"; return; }

        var route = await _nasClient.ProbeBestEndpointAsync(eps, "/api/v2/app/version");
        if (!route.AllowCredentials || route.Endpoint is null)
        {
            QbVersionText.Text = $"qBittorrent 不可达或安全拦截：{route.StatusMessage}";
            return;
        }
        _activeQbBaseUrl = route.Endpoint.NormalizedBaseUrl;
        var pass = NasDeviceStore.UnprotectSecret(_activeDevice.QbPasswordProtected);
        var login = await _nasClient.LoginQbittorrentAsync(_activeQbBaseUrl, _activeDevice.QbUsername, pass);
        QbVersionText.Text = $"{login.Message} · 线路：{route.RouteLabel}";
        if (!login.Ok) return;
        var torrents = await _nasClient.FetchQbTorrentsAsync(_activeQbBaseUrl);
        QbTorrentsList.ItemsSource = torrents.Select(t => new QbTorrentRowVm(t)).ToList();
    }

    private async void AddQbMagnet_Click(object sender, RoutedEventArgs e)
    {
        if (string.IsNullOrWhiteSpace(_activeQbBaseUrl)) await RefreshQbAsync();
        if (string.IsNullOrWhiteSpace(_activeQbBaseUrl) || string.IsNullOrWhiteSpace(QbMagnetBox.Text)) return;
        var ok = await _nasClient.AddQbMagnetOrUrlsAsync(_activeQbBaseUrl, QbMagnetBox.Text.Trim(), QbCategoryBox.Text.Trim());
        if (ok) { QbMagnetBox.Text = ""; _coordinator.PostInfo("已提交磁力/链接到 qBittorrent"); await RefreshQbAsync(); }
        else _coordinator.PostError("添加种子失败，请确认 qBittorrent 已连接");
    }

    private async void AddQbTorrentFile_Click(object sender, RoutedEventArgs e)
    {
        if (string.IsNullOrWhiteSpace(_activeQbBaseUrl)) await RefreshQbAsync();
        if (string.IsNullOrWhiteSpace(_activeQbBaseUrl)) return;
        var files = await UiHelpers.PickFilesAsync();
        foreach (var f in files.Where(x => x.EndsWith(".torrent", StringComparison.OrdinalIgnoreCase)))
            await _nasClient.AddQbTorrentFileAsync(_activeQbBaseUrl, f, QbCategoryBox.Text.Trim());
        await RefreshQbAsync();
    }

    private void OpenQbWebUi_Click(object sender, RoutedEventArgs e)
    {
        var url = !string.IsNullOrWhiteSpace(_activeQbBaseUrl) ? _activeQbBaseUrl
            : !string.IsNullOrWhiteSpace(_activeDevice?.QbLanUrl) ? _activeDevice!.QbLanUrl
            : _activeDevice?.QbTailscaleUrl;
        if (string.IsNullOrWhiteSpace(url)) { _coordinator.PostError("请先配置 qBittorrent 地址"); return; }
        // Never embed credentials in URL; open verified WebUI in isolated browser session.
        Process.Start(new ProcessStartInfo(url) { UseShellExecute = true });
    }

    private async void PauseQb_Click(object sender, RoutedEventArgs e)
    {
        if ((sender as FrameworkElement)?.Tag is string hash && !string.IsNullOrWhiteSpace(_activeQbBaseUrl))
        {
            await _nasClient.PauseQbTorrentsAsync(_activeQbBaseUrl, [hash]);
            await RefreshQbAsync();
        }
    }

    private async void ResumeQb_Click(object sender, RoutedEventArgs e)
    {
        if ((sender as FrameworkElement)?.Tag is string hash && !string.IsNullOrWhiteSpace(_activeQbBaseUrl))
        {
            await _nasClient.ResumeQbTorrentsAsync(_activeQbBaseUrl, [hash]);
            await RefreshQbAsync();
        }
    }

    private async void RemoveQb_Click(object sender, RoutedEventArgs e)
    {
        if ((sender as FrameworkElement)?.Tag is not QbTorrentRowVm vm || string.IsNullOrWhiteSpace(_activeQbBaseUrl)) return;
        var delDataCheck = new CheckBox { Content = "同时删除 NAS 容器磁盘上的已下载数据（谨慎勾选）", IsChecked = false };
        var panel = new StackPanel { Spacing = 8 };
        panel.Children.Add(new TextBlock { Text = $"确认从「{_activeDevice?.Name}」的 qBittorrent 移除任务：{vm.Name}？", TextWrapping = TextWrapping.Wrap });
        panel.Children.Add(delDataCheck);
        var dlg = new ContentDialog
        {
            Title = "移除 BT 任务",
            Content = panel,
            PrimaryButtonText = "确认移除",
            CloseButtonText = "取消",
            XamlRoot = XamlRoot
        };
        if (await dlg.ShowAsync() != ContentDialogResult.Primary) return;
        var delFiles = delDataCheck.IsChecked == true;
        await _nasClient.DeleteQbTorrentsAsync(_activeQbBaseUrl, [vm.Hash], deleteFiles: delFiles, explicitlyConfirmed: delFiles);
        await RefreshQbAsync();
    }

    // MARK: - 3. Synology DSM Monitoring & Docker Container Manager

    private async void RefreshDsm_Click(object sender, RoutedEventArgs e)
    {
        if (_activeDevice is null) return;
        var eps = NasDeviceStore.BuildEndpoints("dsm", _activeDevice.DsmLanUrl, _activeDevice.DsmTailscaleUrl);
        if (eps.Count == 0) { DsmStatusText.Text = "请先在「配置 NAS」中填写 DSM 地址"; return; }

        var route = await _nasClient.ProbeBestEndpointAsync(eps, "/webapi/query.cgi?api=SYNO.API.Info&version=1&method=query");
        if (!route.AllowCredentials || route.Endpoint is null)
        {
            DsmStatusText.Text = $"DSM 不可达：{route.StatusMessage}（不影响本地及 OpenList/qBittorrent）";
            return;
        }
        _activeDsmBaseUrl = route.Endpoint.NormalizedBaseUrl;
        var pass = NasDeviceStore.UnprotectSecret(_activeDevice.DsmPasswordProtected);
        var login = await _nasClient.LoginDsmAsync(_activeDsmBaseUrl, _activeDevice.DsmUsername, pass, DsmOtpBox.Text, _activeDevice.DsmDeviceId);
        DsmStatusText.Text = $"{login.Message} · 线路：{route.RouteLabel}";
        if (!login.Ok) return;

        _activeDsmSid = login.Sid;
        if (!string.IsNullOrWhiteSpace(login.Did) && login.Did != _activeDevice.DsmDeviceId)
        {
            _activeDevice.DsmDeviceId = login.Did;
            NasDeviceStore.Shared.Upsert(_activeDevice);
        }

        var health = await _nasClient.FetchDsmHealthAsync(_activeDsmBaseUrl, _activeDsmSid);
        if (health is not null)
        {
            DsmHealthSummaryText.Text = $"CPU: {health.CpuPercent:0}%  •  内存: {health.MemoryPercent:0}%\n" +
                                        (health.VolumesSummary.Count > 0 ? string.Join("\n", health.VolumesSummary) : "未读取到卷状态");
            DsmDisksSummaryText.Text = health.DisksSummary.Count > 0 ? string.Join("\n", health.DisksSummary) : "未读取到硬盘 SMART 信息";
        }
        var (containers, permErr) = await _nasClient.FetchDsmContainersAsync(_activeDsmBaseUrl, _activeDsmSid);
        DsmContainersList.ItemsSource = containers;
        if (!string.IsNullOrWhiteSpace(permErr)) DsmStatusText.Text += $" · {permErr}";
    }

    private async void StartContainer_Click(object sender, RoutedEventArgs e) => await OperateContainerAsync(sender, "start");
    private async void StopContainer_Click(object sender, RoutedEventArgs e) => await OperateContainerAsync(sender, "stop");
    private async void RestartContainer_Click(object sender, RoutedEventArgs e) => await OperateContainerAsync(sender, "restart");

    private async Task OperateContainerAsync(object sender, string method)
    {
        if ((sender as FrameworkElement)?.Tag is not DsmContainerItem c || string.IsNullOrWhiteSpace(_activeDsmSid)) return;
        if (method is "stop" or "restart" && !string.IsNullOrWhiteSpace(c.ImpactWarning))
        {
            var warn = new ContentDialog
            {
                Title = "关键容器操作确认",
                Content = c.ImpactWarning,
                PrimaryButtonText = "确认执行",
                CloseButtonText = "取消",
                XamlRoot = XamlRoot
            };
            if (await warn.ShowAsync() != ContentDialogResult.Primary) return;
        }
        var ok = await _nasClient.OperateDsmContainerAsync(_activeDsmBaseUrl, _activeDsmSid, c.Name, method);
        _coordinator.PostInfo(ok ? $"已对容器 {c.Name} 执行 {method}，正在回读状态…" : $"容器 {c.Name} 执行 {method} 失败");
        var (containers, _) = await _nasClient.FetchDsmContainersAsync(_activeDsmBaseUrl, _activeDsmSid);
        DsmContainersList.ItemsSource = containers;
    }

    // MARK: - 4. Tailscale Devices & Console

    private async void RefreshTailscale_Click(object sender, RoutedEventArgs e)
    {
        if (_activeDevice is null) return;
        var token = NasDeviceStore.UnprotectSecret(_activeDevice.TailscaleApiTokenProtected);
        var (devices, err) = await _nasClient.FetchTailscaleDevicesAsync(_activeDevice.TailscaleTailnet, token);
        TailscaleDevicesList.ItemsSource = devices;
        if (!string.IsNullOrWhiteSpace(err)) TailscaleSummaryText.Text = err;
        else TailscaleSummaryText.Text = $"已读取 {devices.Count} 台 Tailscale 组网设备（只读模式，保留系统 Tailscale 客户端）";
    }

    private void OpenTailscaleConsole_Click(object sender, RoutedEventArgs e)
        => Process.Start(new ProcessStartInfo("https://login.tailscale.com/admin/machines") { UseShellExecute = true });
}
