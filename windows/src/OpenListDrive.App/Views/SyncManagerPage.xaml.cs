using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using OpenListDrive.App.State;
using OpenListDrive.App.Views.Dialogs;
using OpenListDrive.Core.Models;
using OpenListDrive.Core.Paths;

namespace OpenListDrive.App.Views;

public sealed record SyncTaskRowVm(FolderSyncTask Task, string Title, string Mapping, string LastStatus, string DirectionBadge);
public sealed record ConflictRowVm(SyncConflictRecord Record, string OriginalPath, string Detail);

public sealed partial class SyncManagerPage : Page
{
    private readonly AppCoordinator _coordinator = App.Coordinator;

    public SyncManagerPage()
    {
        InitializeComponent();
        Loaded += (_, _) =>
        {
            _coordinator.StateChanged += OnStateChanged;
            RefreshUi();
        };
        Unloaded += (_, _) => _coordinator.StateChanged -= OnStateChanged;
    }

    private void OnStateChanged() => DispatcherQueue.TryEnqueue(RefreshUi);

    private void RefreshUi()
    {
        SyncStatusSummaryText.Text = $"引擎状态：{_coordinator.SyncStatusDisplay}  •  共 {_coordinator.FolderSyncTasks.Count} 个任务  •  {_coordinator.Conflicts.Count} 项未处理冲突";
        PauseResumeBtn.Content = _coordinator.SyncStatus == SyncEngineStatus.PausedByUser ? "恢复同步" : "暂停同步";

        TasksListView.ItemsSource = _coordinator.FolderSyncTasks.Select(t =>
        {
            var running = _coordinator.RunningSyncTaskIds.Contains(t.Id);
            var dirLabel = t.Direction switch
            {
                SyncDirection.Bidirectional => "双向同步",
                SyncDirection.UploadOnly => "单向上传",
                SyncDirection.AutoBackup => "自动备份",
                SyncDirection.DownloadOnly => "单向下载",
                _ => "同步"
            };
            return new SyncTaskRowVm(
                t,
                running ? $"{t.Name}（同步中…）" : t.Name,
                $"{t.LocalFolderPath}  ⇄  {t.RemoteFolderPath}",
                $"{t.LastStatus}" + (t.LastSyncAt.HasValue ? $"  •  上次：{t.LastSyncAt.Value.ToLocalTime():HH:mm:ss}" : ""),
                dirLabel);
        }).ToList();

        ConflictsListView.ItemsSource = _coordinator.Conflicts.Select(c =>
            new ConflictRowVm(c, c.OriginalPath, $"冲突副本：{c.ConflictCopyPath}  •  原因：{c.Reason}")).ToList();
    }

    private void PauseResume_Click(object sender, RoutedEventArgs e) => _coordinator.TogglePauseSync();

    private void SyncAllNow_Click(object sender, RoutedEventArgs e) => _ = _coordinator.TriggerManualSyncAllAsync(showEmptyHint: true);

    private async void AddSyncTask_Click(object sender, RoutedEventArgs e)
    {
        if (_coordinator.Sites.Count == 0)
        {
            _coordinator.PostError("请先在设置中配置并连接一个 OpenList 站点");
            return;
        }

        var sites = _coordinator.Sites.ToList();
        var defaultSiteIndex = Math.Max(0, sites.FindIndex(s => s.Id == _coordinator.SelectedSiteId));
        var siteCombo = new ComboBox
        {
            Header = "选择 OpenList 站点",
            ItemsSource = sites.Select(s => $"{s.Name} ({s.BaseUrl})").ToList(),
            SelectedIndex = defaultSiteIndex,
            HorizontalAlignment = HorizontalAlignment.Stretch
        };

        var driveCombo = new ComboBox
        {
            Header = "选择已配置的云盘（自动读取挂载列表）",
            HorizontalAlignment = HorizontalAlignment.Stretch
        };
        var currentDrives = new List<(string DisplayName, string MountPath)>();

        var subPathBox = new TextBox
        {
            Header = "云盘内子目录（可选，留空即同步到所选云盘根目录）",
            PlaceholderText = "例如：Documents 或 Photos/2026"
        };
        var previewRemoteText = new TextBlock { FontSize = 12, Opacity = 0.75 };

        void UpdateRemotePreview()
        {
            var basePath = (driveCombo.SelectedIndex >= 0 && driveCombo.SelectedIndex < currentDrives.Count)
                ? currentDrives[driveCombo.SelectedIndex].MountPath
                : "/";
            var finalRemote = string.IsNullOrWhiteSpace(subPathBox.Text)
                ? basePath
                : OpenListPath.Join(basePath, subPathBox.Text.Trim());
            previewRemoteText.Text = $"最终云端同步路径：{finalRemote}";
        }

        async Task LoadDrivesForSelectedSiteAsync()
        {
            var idx = Math.Clamp(siteCombo.SelectedIndex, 0, sites.Count - 1);
            var targetSite = sites[idx];
            currentDrives = await _coordinator.GetConfiguredCloudDrivesAsync(targetSite.Id);
            driveCombo.ItemsSource = currentDrives.Select(d => d.DisplayName).ToList();
            driveCombo.SelectedIndex = currentDrives.Count > 1 ? 1 : 0; // Prefer first actual cloud mount over "/"
            UpdateRemotePreview();
        }

        siteCombo.SelectionChanged += (_, _) => _ = LoadDrivesForSelectedSiteAsync();
        driveCombo.SelectionChanged += (_, _) => UpdateRemotePreview();
        subPathBox.TextChanged += (_, _) => UpdateRemotePreview();

        await LoadDrivesForSelectedSiteAsync();

        var nameBox = new TextBox { Header = "任务名称", Text = "文稿同步" };
        var localBox = new TextBox
        {
            Header = "本地文件夹路径",
            Text = Environment.GetFolderPath(Environment.SpecialFolder.MyDocuments)
        };
        var pickBtn = new Button { Content = "浏览本地文件夹…" };
        pickBtn.Click += async (_, _) =>
        {
            var picked = await UiHelpers.PickFolderAsync();
            if (!string.IsNullOrEmpty(picked))
            {
                localBox.Text = picked;
                nameBox.Text = $"{Path.GetFileName(picked.TrimEnd('\\', '/'))} 同步";
            }
        };

        var dirCombo = new ComboBox
        {
            Header = "同步方向",
            ItemsSource = new[] { "双向同步", "单向上传", "自动备份（只增不删）", "单向下载" },
            SelectedIndex = 0,
            HorizontalAlignment = HorizontalAlignment.Stretch
        };

        var panel = new StackPanel { Spacing = 10, Width = 460 };
        panel.Children.Add(nameBox);
        panel.Children.Add(localBox);
        panel.Children.Add(pickBtn);
        panel.Children.Add(siteCombo);
        panel.Children.Add(driveCombo);
        panel.Children.Add(subPathBox);
        panel.Children.Add(previewRemoteText);
        panel.Children.Add(dirCombo);

        var dlg = new ContentDialog
        {
            Title = "新建本地目录同步任务",
            Content = new ScrollViewer { Content = panel, MaxHeight = 520 },
            PrimaryButtonText = "创建并立即同步",
            CloseButtonText = "取消",
            DefaultButton = ContentDialogButton.Primary,
            XamlRoot = XamlRoot
        };
        if (await dlg.ShowAsync() != ContentDialogResult.Primary) return;

        var chosenSite = sites[Math.Clamp(siteCombo.SelectedIndex, 0, sites.Count - 1)];
        var baseMount = (driveCombo.SelectedIndex >= 0 && driveCombo.SelectedIndex < currentDrives.Count)
            ? currentDrives[driveCombo.SelectedIndex].MountPath
            : "/";
        var finalRemotePath = string.IsNullOrWhiteSpace(subPathBox.Text)
            ? baseMount
            : OpenListPath.Join(baseMount, subPathBox.Text.Trim());

        var dir = dirCombo.SelectedIndex switch
        {
            1 => SyncDirection.UploadOnly,
            2 => SyncDirection.AutoBackup,
            3 => SyncDirection.DownloadOnly,
            _ => SyncDirection.Bidirectional
        };
        var task = new FolderSyncTask
        {
            SiteId = chosenSite.Id,
            Name = string.IsNullOrWhiteSpace(nameBox.Text) ? "目录同步" : nameBox.Text.Trim(),
            LocalFolderPath = localBox.Text.Trim(),
            RemoteFolderPath = finalRemotePath,
            Direction = dir,
            IgnorePatterns = _coordinator.Settings.DefaultIgnorePatterns.ToList()
        };
        await _coordinator.AddFolderSyncTaskAsync(task);
    }

    private void SyncSelected_Click(object sender, RoutedEventArgs e)
    {
        if (TasksListView.SelectedItem is SyncTaskRowVm row)
            _ = _coordinator.RunFolderSyncNowAsync(row.Task);
    }

    private void OpenLocalFolder_Click(object sender, RoutedEventArgs e)
    {
        if (TasksListView.SelectedItem is SyncTaskRowVm row)
            AppCoordinator.OpenPathInExplorer(row.Task.LocalFolderPath);
    }

    private async void DeleteSelectedTask_Click(object sender, RoutedEventArgs e)
    {
        if (TasksListView.SelectedItem is SyncTaskRowVm row)
        {
            await _coordinator.SyncEngine.RemoveFolderSyncTaskAsync(row.Task.Id);
            await _coordinator.RefreshSnapshotsAsync();
            _coordinator.PostInfo($"已移除同步任务「{row.Task.Name}」（本地与云端文件均已保留）");
        }
    }

    private async void ResolveConflict_Click(object sender, RoutedEventArgs e)
    {
        if (ConflictsListView.SelectedItem is ConflictRowVm row)
        {
            await _coordinator.Database.MarkConflictResolvedAsync(row.Record.Id);
            await _coordinator.RefreshSnapshotsAsync();
        }
    }
}
