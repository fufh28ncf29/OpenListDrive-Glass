using System.Diagnostics;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using OpenListDrive.App.Services;
using OpenListDrive.App.State;
using OpenListDrive.App.Views.Dialogs;
using OpenListDrive.Core.Models;
using OpenListDrive.SDK;
using OpenListDrive.SDK.LanStash;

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

public sealed record FsRowVm(DsmFileItem Raw)
{
    public string Name => Raw.Name;
    public string Path => Raw.Path;
    public string Glyph => Raw.IsDir ? "\uE8B7" : "\uE8A5";
    public string SizeDisplay => Raw.IsDir ? "目录" : UiHelpers.FormatBytes(Raw.Size);
    public Visibility DownloadBtnVisibility => Raw.IsDir ? Visibility.Collapsed : Visibility.Visible;
}

public sealed partial class DevicesPage : Page
{
    private readonly AppCoordinator _coordinator = App.Coordinator;
    private readonly NasMultiServiceClient _nasClient = new();
    private readonly LanStashDsmClient _dsmClient = new();
    private List<NasDeviceConfig> _devices = new();
    private NasDeviceConfig? _activeDevice;
    private string _activeQbBaseUrl = "";
    private string _fsCurrentPath = "";
    private string _dockerSubTab = "containers";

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
        DockerPanel.Visibility = tag == "docker" ? Visibility.Visible : Visibility.Collapsed;
        FileStationPanel.Visibility = tag == "filestation" ? Visibility.Visible : Visibility.Collapsed;
        SynoPhotosPanel.Visibility = tag == "synophotos" ? Visibility.Visible : Visibility.Collapsed;
        TailscalePanel.Visibility = tag == "tailscale" ? Visibility.Visible : Visibility.Collapsed;

        if (tag == "docker" && _dsmClient.Session is not null) _ = RefreshDockerAsync();
        if (tag == "filestation" && _dsmClient.Session is not null) _ = RefreshFileStationAsync();
        if (tag == "synophotos" && _dsmClient.Session is not null) _ = RefreshSynoPhotosAsync();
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
        else if (!string.IsNullOrWhiteSpace(_activeDevice.DsmQuickConnectId))
        {
            RouteStatusBadge.Text = $"QuickConnect ID: {_activeDevice.DsmQuickConnectId}";
        }
        else
        {
            RouteStatusBadge.Text = "请在「配置 NAS」填写地址或 QuickConnect ID";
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
        var qbPass = new PasswordBox { Header = "qBittorrent 密码（DPAPI 加密）", Password = NasDeviceStore.UnprotectSecret(cfg.QbPasswordProtected) };
        var dsmLan = new TextBox { Header = "群晖 DSM 局域网地址", Text = cfg.DsmLanUrl, PlaceholderText = "https://192.168.x.x:5001" };
        var dsmTs = new TextBox { Header = "群晖 DSM Tailscale 地址", Text = cfg.DsmTailscaleUrl };
        var dsmQc = new TextBox { Header = "群晖 QuickConnect ID（支持直连/中继回退）", Text = cfg.DsmQuickConnectId, PlaceholderText = "如 my-home-nas" };
        var dsmUser = new TextBox { Header = "DSM 用户名", Text = cfg.DsmUsername };
        var dsmPass = new PasswordBox { Header = "DSM 密码（DPAPI 加密）", Password = NasDeviceStore.UnprotectSecret(cfg.DsmPasswordProtected) };
        var tsTailnet = new TextBox { Header = "Tailscale Tailnet（留空默认 -）", Text = cfg.TailscaleTailnet };
        var tsToken = new PasswordBox { Header = "Tailscale 只读 API Token（可选）", Password = NasDeviceStore.UnprotectSecret(cfg.TailscaleApiTokenProtected) };

        var stack = new StackPanel { Spacing = 8 };
        foreach (UIElement el in new UIElement[] { nameBox, olLan, olTs, olPub, qbLan, qbTs, qbUser, qbPass, dsmLan, dsmTs, dsmQc, dsmUser, dsmPass, tsTailnet, tsToken })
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
        cfg.DsmQuickConnectId = dsmQc.Text.Trim();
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
            var tasks = await _nasClient.FetchOfflineTasksAsync(site.BaseUrl, token);
            Aria2TasksList.ItemsSource = tasks.Select(t => new Aria2TaskRowVm(t)).ToList();
        }
        catch (Exception ex) { Aria2StatusText.Text = $"查询远程离线任务失败：{ex.Message}"; }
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

    // MARK: - 2. qBittorrent

    private async void RefreshQb_Click(object sender, RoutedEventArgs e) => await RefreshQbAsync();

    private async Task RefreshQbAsync()
    {
        if (_activeDevice is null) return;
        var eps = NasDeviceStore.BuildEndpoints("qb", _activeDevice.QbLanUrl, _activeDevice.QbTailscaleUrl);
        if (eps.Count == 0) { QbVersionText.Text = "请先在「配置 NAS」中填写 qBittorrent 地址"; return; }
        var route = await _nasClient.ProbeBestEndpointAsync(eps, "/api/v2/app/version");
        if (!route.AllowCredentials || route.Endpoint is null) { QbVersionText.Text = $"不可达：{route.StatusMessage}"; return; }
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
        if (await _nasClient.AddQbMagnetOrUrlsAsync(_activeQbBaseUrl, QbMagnetBox.Text.Trim(), QbCategoryBox.Text.Trim()))
        {
            QbMagnetBox.Text = "";
            _coordinator.PostInfo("已提交磁力/链接到 qBittorrent");
            await RefreshQbAsync();
        }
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
        var delDataCheck = new CheckBox { Content = "同时删除 NAS 磁盘上的已下载数据（谨慎勾选）", IsChecked = false };
        var panel = new StackPanel { Spacing = 8 };
        panel.Children.Add(new TextBlock { Text = $"确认从「{_activeDevice?.Name}」的 qBittorrent 移除任务：{vm.Name}？", TextWrapping = TextWrapping.Wrap });
        panel.Children.Add(delDataCheck);
        var dlg = new ContentDialog { Title = "移除 BT 任务", Content = panel, PrimaryButtonText = "确认移除", CloseButtonText = "取消", XamlRoot = XamlRoot };
        if (await dlg.ShowAsync() != ContentDialogResult.Primary) return;
        var delFiles = delDataCheck.IsChecked == true;
        await _nasClient.DeleteQbTorrentsAsync(_activeQbBaseUrl, [vm.Hash], deleteFiles: delFiles, explicitlyConfirmed: delFiles);
        await RefreshQbAsync();
    }

    // MARK: - 3. LanStash DSM System Overview & Storage Manager

    private async Task<bool> EnsureDsmLoggedInAsync()
    {
        if (_dsmClient.Session is not null) return true;
        if (_activeDevice is null) return false;
        var pass = NasDeviceStore.UnprotectSecret(_activeDevice.DsmPasswordProtected);
        var res = await _dsmClient.ConnectAndLoginAsync(
            _activeDevice.DsmLanUrl, _activeDevice.DsmTailscaleUrl, _activeDevice.DsmQuickConnectId,
            _activeDevice.DsmUsername, pass, DsmOtpBox.Text, _activeDevice.DsmDeviceId);
        DsmStatusText.Text = res.Message;
        if (res.Ok && !string.IsNullOrWhiteSpace(_dsmClient.Session?.DeviceId) && _dsmClient.Session.DeviceId != _activeDevice.DsmDeviceId)
        {
            _activeDevice.DsmDeviceId = _dsmClient.Session.DeviceId;
            NasDeviceStore.Shared.Upsert(_activeDevice);
        }
        return res.Ok;
    }

    private async void RefreshDsm_Click(object sender, RoutedEventArgs e)
    {
        if (_activeDevice is null) return;
        var pass = NasDeviceStore.UnprotectSecret(_activeDevice.DsmPasswordProtected);
        var res = await _dsmClient.ConnectAndLoginAsync(
            _activeDevice.DsmLanUrl, _activeDevice.DsmTailscaleUrl, _activeDevice.DsmQuickConnectId,
            _activeDevice.DsmUsername, pass, DsmOtpBox.Text, _activeDevice.DsmDeviceId);
        DsmStatusText.Text = res.Message;
        if (!res.Ok) return;
        if (!string.IsNullOrWhiteSpace(_dsmClient.Session?.DeviceId) && _dsmClient.Session.DeviceId != _activeDevice.DsmDeviceId)
        {
            _activeDevice.DsmDeviceId = _dsmClient.Session.DeviceId;
            NasDeviceStore.Shared.Upsert(_activeDevice);
        }

        try
        {
            var ov = await _dsmClient.FetchSystemOverviewAsync();
            DsmSystemInfoText.Text =
                $"机型：{ov.Model} · DSM {ov.FirmwareVersion}\n" +
                $"CPU：{ov.CpuDisplay} ({ov.CpuCores} 核) · 负载 {ov.CpuUsagePercent ?? 0}% · 温度 {ov.TemperatureCelsius?.ToString() ?? "—"}°C\n" +
                $"内存：{ov.RamSizeMb / 1024.0:0.0} GB · 使用率 {ov.MemoryUsagePercent ?? 0}%\n" +
                $"网络：↓ {UiHelpers.FormatSpeed(ov.NetworkRxBps)}  ↑ {UiHelpers.FormatSpeed(ov.NetworkTxBps)} · 磁盘 R {UiHelpers.FormatSpeed(ov.DiskReadBps)} / W {UiHelpers.FormatSpeed(ov.DiskWriteBps)}";
        }
        catch (Exception ex) { DsmSystemInfoText.Text = $"读取系统概览失败：{ex.Message}"; }

        try
        {
            var st = await _dsmClient.FetchStorageSnapshotAsync();
            var poolLines = st.Pools.Select(p => $"存储池 {p.Name} [{p.RaidType}] · {p.Status} · {UiHelpers.FormatBytes(p.UsedBytes)} / {UiHelpers.FormatBytes(p.TotalBytes)}");
            var volLines = st.Volumes.Select(v => $"卷 {v.Id} ({v.FileSystem}{(v.IsEncrypted ? " · 加密" : "")}) · {v.Status} · {UiHelpers.FormatBytes(v.UsedBytes)} / {UiHelpers.FormatBytes(v.TotalBytes)}");
            DsmStorageSummaryText.Text = string.Join("\n", poolLines.Concat(volLines));
            DsmDisksSummaryText.Text = st.Disks.Count > 0
                ? string.Join("\n", st.Disks.Select(d => $"{d.Name} ({d.Model}) · {UiHelpers.FormatBytes(d.SizeBytes)} · SMART={d.SmartStatus} · {d.TemperatureCelsius?.ToString() ?? "—"}°C{(d.IsSsd ? " · SSD" : "")}"))
                : "未读取到硬盘信息";
        }
        catch (Exception ex) { DsmStorageSummaryText.Text = $"读取存储信息失败：{ex.Message}"; }
    }

    // MARK: - 4. LanStash Container Manager (Containers + Logs + Images + Networks + Projects)

    private async void RefreshDocker_Click(object sender, RoutedEventArgs e) => await RefreshDockerAsync();

    private void SwitchDockerSub_Click(object sender, RoutedEventArgs e)
    {
        _dockerSubTab = (sender as FrameworkElement)?.Tag as string ?? "containers";
        DsmContainersList.Visibility = _dockerSubTab == "containers" ? Visibility.Visible : Visibility.Collapsed;
        DsmDockerResourcesList.Visibility = _dockerSubTab == "containers" ? Visibility.Collapsed : Visibility.Visible;
        _ = RefreshDockerAsync();
    }

    private async Task RefreshDockerAsync()
    {
        if (!await EnsureDsmLoggedInAsync()) { DockerStatusText.Text = DsmStatusText.Text; return; }
        try
        {
            if (_dockerSubTab == "containers")
            {
                var items = await _dsmClient.ListContainersAsync();
                DsmContainersList.ItemsSource = items;
                DockerStatusText.Text = $"已加载 {items.Count} 个容器（运行中 {items.Count(c => c.IsRunning)} 个）";
            }
            else if (_dockerSubTab == "images")
            {
                var imgs = await _dsmClient.ListDockerImagesAsync();
                DsmDockerResourcesList.ItemsSource = imgs.Select(i => $"{i.Repository} [{i.TagsDisplay}] · {UiHelpers.FormatBytes(i.SizeBytes)}{(i.Upgradable ? " · 可更新" : "")}").ToList();
                DockerStatusText.Text = $"已加载 {imgs.Count} 个 Docker 镜像";
            }
            else if (_dockerSubTab == "networks")
            {
                var nets = await _dsmClient.ListDockerNetworksAsync();
                DsmDockerResourcesList.ItemsSource = nets.Select(n => $"{n.Name} ({n.Driver}) · Subnet={n.Subnet} · GW={n.Gateway}").ToList();
                DockerStatusText.Text = $"已加载 {nets.Count} 个 Docker 网络";
            }
            else
            {
                var projs = await _dsmClient.ListDockerProjectsAsync();
                DsmDockerResourcesList.ItemsSource = projs.Select(p => $"{p.Name} · 状态：{p.Status}").ToList();
                DockerStatusText.Text = $"已加载 {projs.Count} 个 Compose 项目";
            }
        }
        catch (Exception ex) { DockerStatusText.Text = $"读取 Container Manager 失败（可能缺少权限）：{ex.Message}"; }
    }

    private async void ShowDockerLogs_Click(object sender, RoutedEventArgs e)
    {
        if (!await EnsureDsmLoggedInAsync()) return;
        try
        {
            var logs = await _dsmClient.FetchContainerLogsAsync(100);
            var text = logs.Count > 0
                ? string.Join("\n", logs.Select(l => $"[{l.Time}] [{l.Level}] {l.Container}: {l.Message}"))
                : "暂无容器日志记录";
            var dlg = new ContentDialog
            {
                Title = "Container Manager 活动日志",
                Content = new ScrollViewer { Content = new TextBlock { Text = text, TextWrapping = TextWrapping.Wrap, IsTextSelectionEnabled = true }, MaxHeight = 460 },
                CloseButtonText = "关闭",
                XamlRoot = XamlRoot
            };
            await dlg.ShowAsync();
        }
        catch (Exception ex) { _coordinator.PostError($"读取容器日志失败：{ex.Message}"); }
    }

    private async void StartContainer_Click(object sender, RoutedEventArgs e) => await OperateContainerAsync(sender, "start");
    private async void StopContainer_Click(object sender, RoutedEventArgs e) => await OperateContainerAsync(sender, "stop");
    private async void RestartContainer_Click(object sender, RoutedEventArgs e) => await OperateContainerAsync(sender, "restart");

    private async Task OperateContainerAsync(object sender, string method)
    {
        if ((sender as FrameworkElement)?.Tag is not DsmDockerContainer c) return;
        if (method is "stop" or "restart" && !string.IsNullOrWhiteSpace(c.ImpactWarning))
        {
            var warn = new ContentDialog { Title = "关键容器操作确认", Content = c.ImpactWarning, PrimaryButtonText = "确认执行", CloseButtonText = "取消", XamlRoot = XamlRoot };
            if (await warn.ShowAsync() != ContentDialogResult.Primary) return;
        }
        try
        {
            await _dsmClient.ControlContainerAsync(c.Name, method);
            _coordinator.PostInfo($"已对容器 {c.Name} 执行 {method}");
            await RefreshDockerAsync();
        }
        catch (Exception ex) { _coordinator.PostError($"容器操作失败：{ex.Message}"); }
    }

    // MARK: - 5. LanStash File Station Native Browser

    private async void FsRefresh_Click(object sender, RoutedEventArgs e) => await RefreshFileStationAsync();

    private async void FsUp_Click(object sender, RoutedEventArgs e)
    {
        if (string.IsNullOrEmpty(_fsCurrentPath)) return;
        var idx = _fsCurrentPath.LastIndexOf('/');
        _fsCurrentPath = idx <= 0 ? "" : _fsCurrentPath[..idx];
        await RefreshFileStationAsync();
    }

    private async Task RefreshFileStationAsync()
    {
        if (!await EnsureDsmLoggedInAsync()) { FsPathText.Text = DsmStatusText.Text; return; }
        try
        {
            FsPathText.Text = string.IsNullOrEmpty(_fsCurrentPath) ? "群晖共享文件夹根目录" : _fsCurrentPath;
            var items = await _dsmClient.ListFileStationAsync(_fsCurrentPath);
            FileStationList.ItemsSource = items.Select(i => new FsRowVm(i)).ToList();
        }
        catch (Exception ex) { _coordinator.PostError($"读取 File Station 失败：{ex.Message}"); }
    }

    private async void FileStationList_ItemClick(object sender, ItemClickEventArgs e)
    {
        if (e.ClickedItem is FsRowVm vm && vm.Raw.IsDir)
        {
            _fsCurrentPath = vm.Raw.Path;
            await RefreshFileStationAsync();
        }
    }

    private async void FsMkdir_Click(object sender, RoutedEventArgs e)
    {
        if (string.IsNullOrEmpty(_fsCurrentPath)) { _coordinator.PostError("请先进入一个共享文件夹"); return; }
        var box = new TextBox { Header = "新文件夹名称", PlaceholderText = "新建文件夹" };
        var dlg = new ContentDialog { Title = "在群晖 File Station 创建目录", Content = box, PrimaryButtonText = "创建", CloseButtonText = "取消", XamlRoot = XamlRoot };
        if (await dlg.ShowAsync() != ContentDialogResult.Primary || string.IsNullOrWhiteSpace(box.Text)) return;
        try
        {
            await _dsmClient.CreateFileStationFolderAsync(_fsCurrentPath, box.Text.Trim());
            await RefreshFileStationAsync();
        }
        catch (Exception ex) { _coordinator.PostError($"创建目录失败：{ex.Message}"); }
    }

    private void FsDownload_Click(object sender, RoutedEventArgs e)
    {
        if ((sender as FrameworkElement)?.Tag is not DsmFileItem item) return;
        try
        {
            var url = _dsmClient.BuildFileStationDownloadUrl(item.Path);
            Process.Start(new ProcessStartInfo(url) { UseShellExecute = true });
        }
        catch (Exception ex) { _coordinator.PostError($"打开下载失败：{ex.Message}"); }
    }

    // MARK: - 6. LanStash Synology Photos Dual-Space Browser

    private async void RefreshSynoPhotos_Click(object sender, RoutedEventArgs e) => await RefreshSynoPhotosAsync();
    private void SynoPhotosFilter_Changed(object sender, SelectionChangedEventArgs e)
    {
        if (IsLoaded && _dsmClient.Session is not null) _ = RefreshSynoPhotosAsync();
    }

    private async Task RefreshSynoPhotosAsync()
    {
        if (!await EnsureDsmLoggedInAsync()) { SynoPhotosStatusText.Text = DsmStatusText.Text; return; }
        try
        {
            var avail = await _dsmClient.ProbePhotosAvailabilityAsync();
            var shared = SynoPhotoSpaceCombo.SelectedIndex == 1;
            if (shared && avail.SharedDisabledByServer)
            {
                SynoPhotosStatusText.Text = "群晖 NAS 未开启 Synology Photos 共享空间（DSM 801）";
                SynoPhotosList.ItemsSource = Array.Empty<string>();
                return;
            }
            if (SynoPhotoViewCombo.SelectedIndex == 1)
            {
                var albums = await _dsmClient.ListPhotoAlbumsAsync();
                SynoPhotosStatusText.Text = $"已加载 {albums.Count} 个 Synology Photos 相册（账号：{avail.UserDisplayName ?? "当前用户"}）";
                SynoPhotosList.ItemsSource = albums.Select(a => $"📁 {a.Name} · {a.ItemCount} 项{(a.Shared ? " · 已分享" : "")}").ToList();
            }
            else
            {
                var photos = await _dsmClient.ListPhotosAsync(sharedSpace: shared, limit: 100);
                SynoPhotosStatusText.Text = $"已加载 {(shared ? "共享空间" : "个人空间")} {photos.Count} 项照片/视频";
                SynoPhotosList.ItemsSource = photos.Select(p =>
                    $"{(p.Type == "video" ? "🎬" : "🖼️")} {p.Filename} · {p.Width}×{p.Height} · {UiHelpers.FormatBytes(p.FileSize)}").ToList();
            }
        }
        catch (Exception ex) { SynoPhotosStatusText.Text = $"读取 Synology Photos 失败：{ex.Message}"; }
    }

    // MARK: - 7. Tailscale

    private async void RefreshTailscale_Click(object sender, RoutedEventArgs e)
    {
        if (_activeDevice is null) return;
        var token = NasDeviceStore.UnprotectSecret(_activeDevice.TailscaleApiTokenProtected);
        var (devices, err) = await _nasClient.FetchTailscaleDevicesAsync(_activeDevice.TailscaleTailnet, token);
        TailscaleDevicesList.ItemsSource = devices;
        TailscaleSummaryText.Text = !string.IsNullOrWhiteSpace(err) ? err : $"已读取 {devices.Count} 台 Tailscale 设备（只读模式）";
    }

    private void OpenTailscaleConsole_Click(object sender, RoutedEventArgs e)
        => Process.Start(new ProcessStartInfo("https://login.tailscale.com/admin/machines") { UseShellExecute = true });
}
