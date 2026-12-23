using System.Diagnostics;
using System.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using OpenListDrive.App.State;
using OpenListDrive.Core.Models;
using OpenListDrive.VirtualDisk;

namespace OpenListDrive.App.Views;

public sealed record CloudRootRowVm(CloudSyncRootConfig Config, string Title, string Detail, string Status);
public sealed record VirtualDriveRowVm(VirtualDriveMountConfig Config, string Title, string Detail, string Status);

public sealed partial class CloudDrivesPage : Page
{
    private readonly AppCoordinator _coordinator = App.Coordinator;
    private readonly DispatcherTimer _statsTimer;

    public CloudDrivesPage()
    {
        InitializeComponent();
        _statsTimer = new DispatcherTimer { Interval = TimeSpan.FromSeconds(3) };
        _statsTimer.Tick += async (_, _) => await RefreshRcloneLiveStatsAsync();

        Loaded += (_, _) =>
        {
            _coordinator.StateChanged += OnStateChanged;
            RefreshUi();
            _statsTimer.Start();
            _ = RefreshRcloneLiveStatsAsync();
        };
        Unloaded += (_, _) =>
        {
            _statsTimer.Stop();
            _coordinator.StateChanged -= OnStateChanged;
        };
    }

    private void OnStateChanged() => DispatcherQueue.TryEnqueue(RefreshUi);

    private void RefreshUi()
    {
        _coordinator.VirtualDriveManager.RefreshWinFspDetection();
        _coordinator.VirtualDriveManager.RefreshRcloneDetection();

        var winFspOk = _coordinator.VirtualDriveManager.IsWinFspAvailable;
        var rcloneOk = _coordinator.VirtualDriveManager.IsRcloneAvailable;
        var rcloneDesc = rcloneOk
            ? $"内置 {_coordinator.VirtualDriveManager.RcloneVersion ?? "rclone"} 极速引擎已就绪（按内存与磁盘空间自动调优）"
            : "未检测到 rclone.exe（将自动回退至内置 WinFsp 原生引擎）";

        WinFspStatusText.Text = winFspOk
            ? $"WinFsp 驱动 ({_coordinator.VirtualDriveManager.WinFspVersion ?? "已安装"}) · {rcloneDesc}"
            : $"尚未检测到官方已签名 WinFsp 驱动 — 请先点击右侧「一键安装官方 WinFsp (winget)」安装后即可挂载独立虚拟盘符 · {rcloneDesc}";
        InstallWinFspBtn.Visibility = winFspOk ? Visibility.Collapsed : Visibility.Visible;

        var prevCloudId = (CloudRootsList.SelectedItem as CloudRootRowVm)?.Config.Id;
        var cloudRows = _coordinator.CloudSyncRoots.Select(r =>
        {
            var connected = _coordinator.CloudFilesProvider.IsConnected(r.Id);
            return new CloudRootRowVm(
                r,
                r.DisplayName,
                $"本地：{r.LocalRootPath}  ⇄  云端：{r.RemoteRootPath}",
                connected ? "已连接（CFAPI 2 MB 流水线运行中）" : "未连接");
        }).ToList();
        CloudRootsList.ItemsSource = cloudRows;
        if (cloudRows.Count > 0)
            CloudRootsList.SelectedItem = cloudRows.FirstOrDefault(r => r.Config.Id == prevCloudId) ?? cloudRows[0];

        var prevMountId = (VirtualDrivesList.SelectedItem as VirtualDriveRowVm)?.Config.Id;
        var mountRows = _coordinator.VirtualDriveMounts.Select(m =>
        {
            var mounted = _coordinator.VirtualDriveManager.IsMounted(m.Id);
            var active = _coordinator.VirtualDriveManager.ActiveMounts.FirstOrDefault(a => a.Config.Id == m.Id);
            var mode = m.ReadOnly ? "只读" : "读写缓存";
            var presetLabel = FormatPresetLabel(m.RclonePreset);
            var detail = active?.RclonePlan is { } plan
                ? $"云端：{m.RemoteRootPath}  •  模式：{mode}  •  {plan.SummaryLine}"
                : $"云端：{m.RemoteRootPath}  •  模式：{mode}  •  预设：{presetLabel}";
            return new VirtualDriveRowVm(
                m,
                $"{m.DriveLetter}:\\  ({m.VolumeLabel})",
                detail,
                mounted ? (active?.StatusMessage ?? "已挂载") : "未挂载");
        }).ToList();
        VirtualDrivesList.ItemsSource = mountRows;
        if (mountRows.Count > 0)
            VirtualDrivesList.SelectedItem = mountRows.FirstOrDefault(r => r.Config.Id == prevMountId) ?? mountRows[0];

        WarmIndexBtn.Content = _coordinator.IsBuildingLocalIndex ? "停止本地索引" : "建立本地完整索引（极速提速虚拟盘）";
        IndexWarmStatusText.Text = _coordinator.IsBuildingLocalIndex
            ? _coordinator.LocalIndexProgressText
            : $"当前本地 SQLite 完整索引：{_coordinator.LocalIndexDirectoryCount} 个目录 / {_coordinator.LocalIndexItemCount} 个文件";
    }

    private async Task RefreshRcloneLiveStatsAsync()
    {
        try
        {
            var rcloneMounts = _coordinator.VirtualDriveManager.ActiveMounts
                .Where(m => m.Backend == VirtualMountBackend.RcloneWinFsp)
                .ToList();
            if (rcloneMounts.Count == 0)
            {
                RcloneLiveStatsText.Visibility = Visibility.Collapsed;
                return;
            }

            var parts = new List<string>();
            foreach (var m in rcloneMounts)
            {
                var stats = await _coordinator.VirtualDriveManager.GetLiveStatsAsync(m.Config.Id);
                if (stats is null) continue;
                var speed = UiHelpers.FormatSpeed(stats.SpeedBytesPerSec);
                var queueText = stats.VfsPendingUploads > 0 ? $" · 待写回 {stats.VfsPendingUploads} 项" : "";
                parts.Add($"{m.Config.DriveLetter}: 实时 {speed} · 活动流 {stats.ActiveTransfers}{queueText}");
            }

            if (parts.Count > 0)
            {
                RcloneLiveStatsText.Text = "rclone 实时状态：" + string.Join("   |   ", parts);
                RcloneLiveStatsText.Visibility = Visibility.Visible;
            }
            else
            {
                RcloneLiveStatsText.Visibility = Visibility.Collapsed;
            }
        }
        catch { }
    }

    private static string FormatPresetLabel(RcloneMountPreset preset) => preset switch
    {
        RcloneMountPreset.LightCache => "轻量省空间",
        RcloneMountPreset.HighThroughput => "高速大文件",
        _ => "影音流畅（默认）"
    };

    private async Task<bool> ConfirmAndFixWebDavPolicyIfNeededAsync(VirtualDriveMountConfig config)
    {
        if (!_coordinator.VirtualDriveManager.IsRcloneAvailable || !config.PreferRclone)
            return true;

        var flagged = await _coordinator.GetStoragesRequiringWebDavProxyAsync(config.SiteId, config.RemoteRootPath);
        if (flagged.Count == 0)
            return true;

        var sb = new StringBuilder();
        sb.AppendLine("检测到以下已启用网盘的 OpenList WebDAV 策略仍为直链重定向（302_redirect）：");
        sb.AppendLine();
        foreach (var s in flagged)
        {
            var cur = string.IsNullOrWhiteSpace(s.WebDavPolicy) ? "302_redirect" : s.WebDavPolicy;
            sb.AppendLine($"• {s.MountPath}（{s.Driver}，当前：{cur}）");
        }
        sb.AppendLine();
        sb.Append("夸克 / UC / 百度 / 115 网盘直链要求附带 Cookie / Referer 请求头，rclone 通过 WebDAV 跟随 302 跳转会触发 HTTP 412 / 403 报错。建议一键将其切换为「本地代理（native_proxy）」，确保虚拟磁盘读写与视频播放稳定满速。");

        var dlg = new ContentDialog
        {
            Title = "建议优化网盘 WebDAV 代理策略",
            Content = new TextBlock { Text = sb.ToString(), TextWrapping = TextWrapping.Wrap, MaxWidth = 440 },
            PrimaryButtonText = "一键切换为本地代理并挂载",
            SecondaryButtonText = "保持原配置继续挂载",
            CloseButtonText = "取消",
            DefaultButton = ContentDialogButton.Primary,
            XamlRoot = XamlRoot
        };

        var result = await dlg.ShowAsync();
        if (result == ContentDialogResult.None)
            return false;

        if (result == ContentDialogResult.Primary)
        {
            try
            {
                var updated = await _coordinator.SwitchStoragesToWebDavNativeProxyAsync(config.SiteId, flagged);
                _coordinator.PostInfo($"已将 {updated} 个网盘的 WebDAV 策略自动切换为本地代理 (native_proxy)，正在挂载虚拟磁盘…");
            }
            catch (Exception ex)
            {
                _coordinator.PostError($"自动切换 WebDAV 策略失败（仍可继续尝试挂载）：{ex.Message}");
            }
        }

        return true;
    }

    private async void AddCloudSyncRoot_Click(object sender, RoutedEventArgs e)
    {
        if (_coordinator.SelectedSite is not { } site)
        {
            _coordinator.PostError("请先连接一个 OpenList 站点");
            return;
        }
        var drives = await _coordinator.GetConfiguredCloudDrivesAsync(site.Id);
        var defaultPath = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), "OpenList Drive");
        var nameBox = new TextBox { Header = "显示名称", Text = $"OpenList Drive ({site.Name})" };
        var localBox = new TextBox { Header = "本地云盘根目录路径", Text = defaultPath };
        var driveCombo = new ComboBox
        {
            Header = "选择要挂载的云盘路径",
            ItemsSource = drives.Select(d => d.DisplayName).ToList(),
            SelectedIndex = 0,
            HorizontalAlignment = HorizontalAlignment.Stretch
        };

        var pickBtn = new Button { Content = "浏览本地目录…" };
        pickBtn.Click += async (_, _) =>
        {
            var picked = await UiHelpers.PickFolderAsync();
            if (!string.IsNullOrEmpty(picked)) localBox.Text = picked;
        };

        var panel = new StackPanel { Spacing = 10, Width = 440 };
        panel.Children.Add(nameBox);
        panel.Children.Add(localBox);
        panel.Children.Add(pickBtn);
        panel.Children.Add(driveCombo);

        var dlg = new ContentDialog
        {
            Title = "添加资源管理器云盘同步根目录 (CFAPI)",
            Content = panel,
            PrimaryButtonText = "注册并连接",
            CloseButtonText = "取消",
            DefaultButton = ContentDialogButton.Primary,
            XamlRoot = XamlRoot
        };
        if (await dlg.ShowAsync() != ContentDialogResult.Primary) return;

        var remotePath = (driveCombo.SelectedIndex >= 0 && driveCombo.SelectedIndex < drives.Count)
            ? drives[driveCombo.SelectedIndex].MountPath : "/";
        var cfg = new CloudSyncRootConfig
        {
            SiteId = site.Id,
            DisplayName = string.IsNullOrWhiteSpace(nameBox.Text) ? "OpenList Drive" : nameBox.Text.Trim(),
            LocalRootPath = localBox.Text.Trim(),
            RemoteRootPath = remotePath,
            Enabled = true,
            AutoConnectOnLaunch = true
        };
        await _coordinator.AddAndConnectCloudSyncRootAsync(cfg);
    }

    private void OpenSelectedCloudRoot_Click(object sender, RoutedEventArgs e)
    {
        var row = CloudRootsList.SelectedItem as CloudRootRowVm
            ?? (CloudRootsList.ItemsSource as IEnumerable<CloudRootRowVm>)?.FirstOrDefault();
        if (row is null)
        {
            _coordinator.PostError("请先添加一个云盘同步根目录");
            return;
        }
        if (Directory.Exists(row.Config.LocalRootPath))
            AppCoordinator.OpenPathInExplorer(row.Config.LocalRootPath);
        else
            _coordinator.PostError($"云盘根目录不存在：{row.Config.LocalRootPath}");
    }

    private async void RemoveSelectedCloudRoot_Click(object sender, RoutedEventArgs e)
    {
        var row = CloudRootsList.SelectedItem as CloudRootRowVm
            ?? (CloudRootsList.ItemsSource as IEnumerable<CloudRootRowVm>)?.FirstOrDefault();
        if (row is not null)
            await _coordinator.RemoveCloudSyncRootAsync(row.Config);
    }

    private async void AddVirtualDrive_Click(object sender, RoutedEventArgs e)
    {
        if (_coordinator.SelectedSite is not { } site)
        {
            _coordinator.PostError("请先连接一个 OpenList 站点");
            return;
        }
        var drives = await _coordinator.GetConfiguredCloudDrivesAsync(site.Id);
        var letters = VirtualDriveManager.GetAvailableDriveLetters();
        var letterCombo = new ComboBox
        {
            Header = "选择盘符",
            ItemsSource = letters.Select(c => $"{c}:").ToList(),
            SelectedIndex = 0,
            HorizontalAlignment = HorizontalAlignment.Stretch
        };
        var labelBox = new TextBox { Header = "卷标名称", Text = $"OpenList ({site.Name})" };
        var driveCombo = new ComboBox
        {
            Header = "选择已配置的云盘路径",
            ItemsSource = drives.Select(d => d.DisplayName).ToList(),
            SelectedIndex = drives.Count > 1 ? 1 : 0,
            HorizontalAlignment = HorizontalAlignment.Stretch
        };
        var presetCombo = new ComboBox
        {
            Header = "rclone 自动调优预设（按本机内存与磁盘剩余空间自适应）",
            ItemsSource = new[]
            {
                "影音流畅（默认 · Full VFS 缓存 + 多线程预读）",
                "轻量省空间（Writes 缓存 · 极低本地磁盘占用）",
                "高速大文件（激进预读 + 更大分片 · 适合 4K 原盘）"
            },
            SelectedIndex = 0,
            HorizontalAlignment = HorizontalAlignment.Stretch
        };
        var networkModeCheck = new CheckBox { Content = "启用网络驱动器模式 (--network-mode，兼容性更佳)", IsChecked = true };
        var readOnlyCheck = new CheckBox { Content = "只读挂载（保护云端重要资料）" };
        var autoMountCheck = new CheckBox { Content = "登录后自动挂载", IsChecked = true };

        var panel = new StackPanel { Spacing = 10, Width = 460 };
        panel.Children.Add(letterCombo);
        panel.Children.Add(labelBox);
        panel.Children.Add(driveCombo);
        panel.Children.Add(presetCombo);
        panel.Children.Add(networkModeCheck);
        panel.Children.Add(readOnlyCheck);
        panel.Children.Add(autoMountCheck);

        var dlg = new ContentDialog
        {
            Title = "挂载独立虚拟磁盘 (rclone + WinFsp)",
            Content = panel,
            PrimaryButtonText = "立即挂载",
            CloseButtonText = "取消",
            DefaultButton = ContentDialogButton.Primary,
            XamlRoot = XamlRoot
        };
        if (await dlg.ShowAsync() != ContentDialogResult.Primary) return;

        var chosenLetter = (letterCombo.SelectedItem as string)?[0] ?? 'O';
        var chosenRemote = (driveCombo.SelectedIndex >= 0 && driveCombo.SelectedIndex < drives.Count)
            ? drives[driveCombo.SelectedIndex].MountPath : "/";
        var chosenPreset = presetCombo.SelectedIndex switch
        {
            1 => RcloneMountPreset.LightCache,
            2 => RcloneMountPreset.HighThroughput,
            _ => RcloneMountPreset.Streaming
        };

        var cfg = new VirtualDriveMountConfig
        {
            SiteId = site.Id,
            DriveLetter = chosenLetter,
            VolumeLabel = string.IsNullOrWhiteSpace(labelBox.Text) ? "OpenList Drive" : labelBox.Text.Trim(),
            RemoteRootPath = chosenRemote,
            ReadOnly = readOnlyCheck.IsChecked == true,
            AutoMountOnLaunch = autoMountCheck.IsChecked == true,
            RclonePreset = chosenPreset,
            UseNetworkMode = networkModeCheck.IsChecked == true,
            PreferRclone = true
        };

        if (!await ConfirmAndFixWebDavPolicyIfNeededAsync(cfg))
            return;

        await _coordinator.MountVirtualDriveAsync(cfg);
        _ = RefreshRcloneLiveStatsAsync();
    }

    private void OpenSelectedVirtualDrive_Click(object sender, RoutedEventArgs e)
    {
        var row = VirtualDrivesList.SelectedItem as VirtualDriveRowVm
            ?? (VirtualDrivesList.ItemsSource as IEnumerable<VirtualDriveRowVm>)?.FirstOrDefault();
        if (row is null)
        {
            _coordinator.PostError("请先创建一个虚拟磁盘挂载");
            return;
        }
        var rootPath = $"{row.Config.DriveLetter}:\\";
        if (!_coordinator.VirtualDriveManager.IsMounted(row.Config.Id) || !Directory.Exists(rootPath))
        {
            _coordinator.PostError($"虚拟磁盘 {rootPath} 尚未成功挂载（请先确认已安装官方 WinFsp 并点击「挂载所选」）。");
            return;
        }
        AppCoordinator.OpenPathInExplorer(rootPath);
    }

    private async void MountSelectedVirtualDrive_Click(object sender, RoutedEventArgs e)
    {
        var row = VirtualDrivesList.SelectedItem as VirtualDriveRowVm
            ?? (VirtualDrivesList.ItemsSource as IEnumerable<VirtualDriveRowVm>)?.FirstOrDefault();
        if (row is null) return;
        if (!await ConfirmAndFixWebDavPolicyIfNeededAsync(row.Config))
            return;
        await _coordinator.MountVirtualDriveAsync(row.Config);
        _ = RefreshRcloneLiveStatsAsync();
    }

    private async void UnmountSelectedVirtualDrive_Click(object sender, RoutedEventArgs e)
    {
        var row = VirtualDrivesList.SelectedItem as VirtualDriveRowVm
            ?? (VirtualDrivesList.ItemsSource as IEnumerable<VirtualDriveRowVm>)?.FirstOrDefault();
        if (row is not null)
        {
            await _coordinator.UnmountVirtualDriveAsync(row.Config.Id);
            _ = RefreshRcloneLiveStatsAsync();
        }
    }

    private async void DeleteSelectedVirtualDrive_Click(object sender, RoutedEventArgs e)
    {
        var row = VirtualDrivesList.SelectedItem as VirtualDriveRowVm
            ?? (VirtualDrivesList.ItemsSource as IEnumerable<VirtualDriveRowVm>)?.FirstOrDefault();
        if (row is not null)
        {
            await _coordinator.DeleteVirtualDriveMountAsync(row.Config.Id);
            _ = RefreshRcloneLiveStatsAsync();
        }
    }

    private void BuildFullIndexForVirtualDrive_Click(object sender, RoutedEventArgs e)
    {
        if (_coordinator.IsBuildingLocalIndex)
        {
            _coordinator.StopLocalDirectoryIndexing();
            return;
        }
        var row = VirtualDrivesList.SelectedItem as VirtualDriveRowVm
            ?? (VirtualDrivesList.ItemsSource as IEnumerable<VirtualDriveRowVm>)?.FirstOrDefault();
        _coordinator.StartLocalDirectoryIndexing(row?.Config.RemoteRootPath ?? "/");
    }

    private void RefreshWinFsp_Click(object sender, RoutedEventArgs e)
    {
        _coordinator.VirtualDriveManager.RefreshWinFspDetection();
        _coordinator.VirtualDriveManager.RefreshRcloneDetection();
        RefreshUi();
        _coordinator.PostInfo(_coordinator.VirtualDriveManager.IsWinFspAvailable
            ? $"已检测到 WinFsp ({_coordinator.VirtualDriveManager.WinFspVersion ?? "可用"}) · {(_coordinator.VirtualDriveManager.IsRcloneAvailable ? _coordinator.VirtualDriveManager.RcloneVersion ?? "rclone 就绪" : "内置引擎")}"
            : "尚未检测到 WinFsp 驱动，安装完成后请再次点击刷新");
    }

    private void InstallWinFsp_Click(object sender, RoutedEventArgs e)
    {
        try
        {
            Process.Start(new ProcessStartInfo("cmd.exe", "/c winget install --id WinFsp.WinFsp -e --accept-source-agreements --accept-package-agreements & pause")
            {
                UseShellExecute = true
            });
            _coordinator.PostInfo("已启动官方 WinFsp 安装窗口，安装完成后点击「刷新驱动状态」即可挂载虚拟磁盘");
        }
        catch
        {
            try { Process.Start(new ProcessStartInfo("https://winfsp.dev/rel/") { UseShellExecute = true }); } catch { }
        }
    }
}
