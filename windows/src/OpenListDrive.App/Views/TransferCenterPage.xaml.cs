using System.Collections.ObjectModel;
using System.ComponentModel;
using System.Diagnostics;
using System.Runtime.CompilerServices;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using OpenListDrive.App.State;
using OpenListDrive.Core.Models;
using OpenListDrive.Core.Paths;
using Windows.UI;

namespace OpenListDrive.App.Views;

/// <summary>
/// Observable in-place updatable row ViewModel so live progress/speed ticks NEVER replace `ListView.ItemsSource`,
/// eliminating UI flicker and preventing right-click context menus from closing mid-interaction!
/// </summary>
public sealed class TransferRowVm : INotifyPropertyChanged
{
    private TransferTaskRecord _task;
    private string _originLabel = "";
    private SolidColorBrush _originBrush = new(Color.FromArgb(255, 45, 125, 154));
    private string _title = "";
    private string _statusBadge = "";
    private double _percent;
    private bool _isCloudCommitting;
    private string _routeInfo = "";
    private string _speedAndEta = "";
    private Visibility _pauseVisibility = Visibility.Collapsed;
    private Visibility _resumeVisibility = Visibility.Collapsed;
    private Visibility _cancelVisibility = Visibility.Collapsed;

    public Guid TaskId => _task.Id;
    public TransferTaskRecord Task => _task;

    public string OriginLabel { get => _originLabel; private set => SetField(ref _originLabel, value); }
    public SolidColorBrush OriginBrush { get => _originBrush; private set => SetField(ref _originBrush, value); }
    public string Title { get => _title; private set => SetField(ref _title, value); }
    public string StatusBadge { get => _statusBadge; private set => SetField(ref _statusBadge, value); }
    public double Percent { get => _percent; private set => SetField(ref _percent, value); }
    public bool IsCloudCommitting { get => _isCloudCommitting; private set => SetField(ref _isCloudCommitting, value); }
    public string RouteInfo { get => _routeInfo; private set => SetField(ref _routeInfo, value); }
    public string SpeedAndEta { get => _speedAndEta; private set => SetField(ref _speedAndEta, value); }
    public Visibility PauseVisibility { get => _pauseVisibility; private set => SetField(ref _pauseVisibility, value); }
    public Visibility ResumeVisibility { get => _resumeVisibility; private set => SetField(ref _resumeVisibility, value); }
    public Visibility CancelVisibility { get => _cancelVisibility; private set => SetField(ref _cancelVisibility, value); }

    public event PropertyChangedEventHandler? PropertyChanged;

    public TransferRowVm(TransferTaskRecord task, SolidColorBrush originBrush)
    {
        _task = task;
        UpdateFrom(task, originBrush);
    }

    public void UpdateFrom(TransferTaskRecord t, SolidColorBrush originBrush)
    {
        _task = t;
        var kindText = t.Kind switch
        {
            TransferKind.Upload => "上传",
            TransferKind.Download => "下载",
            TransferKind.CrossDriveCopy => "跨盘复制",
            TransferKind.CrossDriveMove => "跨盘迁移",
            _ => "传输"
        };
        var pct = Math.Clamp(t.Progress * 100.0, 0, 100);
        var isCommitting = t.State == TransferState.Verifying;
        var stateText = t.State switch
        {
            TransferState.Queued => "排队中",
            TransferState.Running => $"传输中 · {pct:0}%",
            TransferState.Verifying => "已送达 OpenList，正写入目标云盘…",
            TransferState.Paused => "已暂停",
            TransferState.Completed => "已完成 ✓",
            TransferState.Failed => $"失败：{t.ErrorMessage}",
            TransferState.Cancelled => "已取消",
            _ => t.State.ToString()
        };
        var speedText = isCommitting
            ? $"{UiHelpers.FormatBytes(t.TotalBytes)}  •  OpenList 正在加密/上传至远程云盘（大文件可能需数分钟）"
            : $"{UiHelpers.FormatBytes(t.CompletedBytes)} / {UiHelpers.FormatBytes(t.TotalBytes)}  •  {UiHelpers.FormatSpeed(t.BytesPerSecond)}  •  剩余 {UiHelpers.FormatEta(t.EstimatedSecondsRemaining)}";

        OriginLabel = !string.IsNullOrWhiteSpace(t.OriginDetail) ? t.OriginDetail! : t.OriginDisplayName;
        OriginBrush = originBrush;
        Title = $"[{kindText}] {t.FileName}";
        StatusBadge = stateText;
        Percent = pct;
        IsCloudCommitting = isCommitting;
        RouteInfo = $"{t.SourcePath}  →  {t.DestinationPath}";
        SpeedAndEta = speedText;

        PauseVisibility = t.State is TransferState.Running or TransferState.Queued or TransferState.Verifying
            ? Visibility.Visible : Visibility.Collapsed;
        ResumeVisibility = t.State is TransferState.Paused or TransferState.Failed
            ? Visibility.Visible : Visibility.Collapsed;
        CancelVisibility = t.State is TransferState.Running or TransferState.Queued or TransferState.Verifying or TransferState.Paused
            ? Visibility.Visible : Visibility.Collapsed;
    }

    private void SetField<T>(ref T field, T value, [CallerMemberName] string? prop = null)
    {
        if (EqualityComparer<T>.Default.Equals(field, value)) return;
        field = value;
        PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(prop));
    }
}

public sealed record CloudActivityRowVm(
    string OriginShort,
    SolidColorBrush OriginBrush,
    string Action,
    string Detail,
    string TimeText);

public sealed partial class TransferCenterPage : Page
{
    private readonly AppCoordinator _coordinator = App.Coordinator;
    private readonly ObservableCollection<TransferRowVm> _rows = new();
    private readonly Dictionary<Guid, TransferRowVm> _rowById = new();
    private readonly ObservableCollection<CloudActivityRowVm> _activityRows = new();
    private int _lastActivityCount = -1;
    private DateTimeOffset _lastTopActivityAt;

    private static readonly SolidColorBrush CfApiBrush = new(Color.FromArgb(255, 0, 120, 212));
    private static readonly SolidColorBrush WinFspBrush = new(Color.FromArgb(255, 116, 77, 169));
    private static readonly SolidColorBrush BrowserBrush = new(Color.FromArgb(255, 45, 125, 154));
    private static readonly SolidColorBrush SyncBrush = new(Color.FromArgb(255, 16, 124, 16));
    private static readonly SolidColorBrush ShellBrush = new(Color.FromArgb(255, 196, 108, 22));

    public TransferCenterPage()
    {
        InitializeComponent();
        TransfersListView.ItemsSource = _rows;
        ActivitiesListView.ItemsSource = _activityRows;

        Loaded += (_, _) =>
        {
            _coordinator.StateChanged += OnStateChanged;
            RefreshUi();
        };
        Unloaded += (_, _) => _coordinator.StateChanged -= OnStateChanged;
    }

    private void OnStateChanged() => DispatcherQueue.TryEnqueue(RefreshUi);

    private void Filter_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (IsLoaded) RefreshUi();
    }

    private static SolidColorBrush GetOriginBrush(TransferOrigin origin) => origin switch
    {
        TransferOrigin.CloudFilesApi => CfApiBrush,
        TransferOrigin.WinFspVirtualDisk => WinFspBrush,
        TransferOrigin.FolderSync => SyncBrush,
        TransferOrigin.ShellMenu => ShellBrush,
        _ => BrowserBrush
    };

    private static string GetOriginShort(TransferOrigin origin) => origin switch
    {
        TransferOrigin.CloudFilesApi => "CFAPI",
        TransferOrigin.WinFspVirtualDisk => "WinFsp",
        TransferOrigin.FolderSync => "目录同步",
        TransferOrigin.ShellMenu => "右键",
        _ => "浏览器"
    };

    private void RefreshUi()
    {
        var all = _coordinator.Transfers;
        var activeCount = all.Count(t => t.State is TransferState.Running or TransferState.Queued or TransferState.Verifying);
        var cfapiCount = all.Count(t => t.Origin == TransferOrigin.CloudFilesApi && t.State is TransferState.Running or TransferState.Queued or TransferState.Verifying);
        var winfspCount = all.Count(t => t.Origin == TransferOrigin.WinFspVirtualDisk && t.State is TransferState.Running or TransferState.Queued or TransferState.Verifying);

        SpeedSummaryText.Text = $"活跃任务：{activeCount}（CFAPI：{cfapiCount} · 虚拟磁盘：{winfspCount}）  •  上传：{UiHelpers.FormatSpeed(_coordinator.UploadSpeedBps)}  •  下载：{UiHelpers.FormatSpeed(_coordinator.DownloadSpeedBps)}";

        var statusFilter = (StatusFilterBox.SelectedItem as ComboBoxItem)?.Tag as string ?? "all";
        var originFilter = (OriginFilterBox.SelectedItem as ComboBoxItem)?.Tag as string ?? "all";

        var filtered = all.Where(t =>
        {
            var statusOk = statusFilter switch
            {
                "active" => t.State is TransferState.Queued or TransferState.Running or TransferState.Verifying,
                "completed" => t.State == TransferState.Completed,
                "issues" => t.State is TransferState.Failed or TransferState.Paused or TransferState.Cancelled,
                _ => true
            };
            var originOk = originFilter switch
            {
                "cfapi" => t.Origin == TransferOrigin.CloudFilesApi,
                "winfsp" => t.Origin == TransferOrigin.WinFspVirtualDisk,
                "browser" => t.Origin == TransferOrigin.FileBrowser,
                "sync" => t.Origin is TransferOrigin.FolderSync or TransferOrigin.ShellMenu,
                _ => true
            };
            return statusOk && originOk;
        })
        // Stable ordering: active tasks first, then newest CreatedAt so rows NEVER jump around while updating!
        .OrderByDescending(t => t.State is TransferState.Running or TransferState.Verifying or TransferState.Queued ? 1 : 0)
        .ThenByDescending(t => t.CreatedAt)
        .ToList();

        // Diff-update ObservableCollection IN PLACE -> ZERO FLICKER, keeps MenuFlyout & selection 100% stable!
        var desiredIds = filtered.Select(t => t.Id).ToHashSet();
        for (var i = _rows.Count - 1; i >= 0; i--)
        {
            if (!desiredIds.Contains(_rows[i].TaskId))
            {
                _rowById.Remove(_rows[i].TaskId);
                _rows.RemoveAt(i);
            }
        }

        for (var i = 0; i < filtered.Count; i++)
        {
            var task = filtered[i];
            var brush = GetOriginBrush(task.Origin);
            if (_rowById.TryGetValue(task.Id, out var existing))
            {
                existing.UpdateFrom(task, brush);
                var curIdx = _rows.IndexOf(existing);
                if (curIdx >= 0 && curIdx != i)
                    _rows.Move(curIdx, i);
            }
            else
            {
                var vm = new TransferRowVm(task, brush);
                _rowById[task.Id] = vm;
                _rows.Insert(Math.Min(i, _rows.Count), vm);
            }
        }

        EmptyTasksPanel.Visibility = _rows.Count == 0 ? Visibility.Visible : Visibility.Collapsed;

        // Diff-update live cloud activity stream ONLY when a new event arrives!
        var activities = _coordinator.GetRecentCloudActivitiesSnapshot();
        var topAt = activities.Count > 0 ? activities[0].Timestamp : DateTimeOffset.MinValue;
        if (activities.Count != _lastActivityCount || topAt != _lastTopActivityAt)
        {
            _lastActivityCount = activities.Count;
            _lastTopActivityAt = topAt;
            _activityRows.Clear();
            foreach (var a in activities.Take(80))
            {
                _activityRows.Add(new CloudActivityRowVm(
                    GetOriginShort(a.Origin),
                    GetOriginBrush(a.Origin),
                    a.Action,
                    a.Detail,
                    a.Timestamp.ToLocalTime().ToString("HH:mm:ss")));
            }
            ActivityCountText.Text = $"{activities.Count} 条记录";
            EmptyActivitiesText.Visibility = _activityRows.Count == 0 ? Visibility.Visible : Visibility.Collapsed;
        }
    }

    private string? ResolveLocalFilePath(TransferTaskRecord task) => task.Kind switch
    {
        TransferKind.Download => task.DestinationPath,
        TransferKind.Upload => task.SourcePath,
        _ => null
    };

    private string? ResolveCloudFolderPath(TransferTaskRecord task) => task.Kind switch
    {
        TransferKind.Upload or TransferKind.CrossDriveCopy or TransferKind.CrossDriveMove => OpenListPath.Parent(task.DestinationPath),
        TransferKind.Download => OpenListPath.Parent(task.SourcePath),
        _ => null
    };

    private TransferTaskRecord? FindTaskByTag(object sender)
        => sender is FrameworkElement { Tag: Guid id } && _rowById.TryGetValue(id, out var vm) ? vm.Task : null;

    private void TransfersListView_DoubleTapped(object sender, DoubleTappedRoutedEventArgs e)
    {
        if (TransfersListView.SelectedItem is not TransferRowVm row) return;
        if (row.Task.Kind == TransferKind.Download && row.Task.State == TransferState.Completed)
            OpenDownloadedFile(row.Task);
        else
            OpenCloudFolder(row.Task);
    }

    private void TransfersListView_RightTapped(object sender, RightTappedRoutedEventArgs e)
    {
        if ((e.OriginalSource as FrameworkElement)?.DataContext is TransferRowVm row)
            TransfersListView.SelectedItem = row;
    }

    private void OpenCloudFolder_Click(object sender, RoutedEventArgs e)
    {
        if (TransfersListView.SelectedItem is TransferRowVm row)
            OpenCloudFolder(row.Task);
    }

    private void OpenCloudFolder(TransferTaskRecord task)
    {
        var remoteDir = ResolveCloudFolderPath(task);
        if (string.IsNullOrEmpty(remoteDir)) return;
        var targetSite = task.DestinationSiteId ?? task.SourceSiteId;
        if (targetSite.HasValue) _coordinator.SelectedSiteId = targetSite.Value;
        App.MainAppWindow?.NavigateToTag("files");
        _ = _coordinator.LoadDirectoryAsync(remoteDir, recordHistory: true, refresh: true);
    }

    private void OpenDownloadedFile_Click(object sender, RoutedEventArgs e)
    {
        if (TransfersListView.SelectedItem is TransferRowVm row)
            OpenDownloadedFile(row.Task);
    }

    private void OpenDownloadedFile(TransferTaskRecord task)
    {
        if (task.Kind != TransferKind.Download)
        {
            RevealInExplorer(task);
            return;
        }
        var localPath = task.DestinationPath;
        if (string.IsNullOrEmpty(localPath) || !File.Exists(localPath))
        {
            _coordinator.PostError("文件尚未下载完成或已被移动");
            return;
        }
        try
        {
            Process.Start(new ProcessStartInfo(localPath) { UseShellExecute = true });
        }
        catch (Exception ex)
        {
            _coordinator.PostError($"无法打开文件：{ex.Message}");
        }
    }

    private void ShowSelectedInExplorer_Click(object sender, RoutedEventArgs e)
    {
        if (TransfersListView.SelectedItem is TransferRowVm row)
            RevealInExplorer(row.Task);
    }

    private void InlineReveal_Click(object sender, RoutedEventArgs e)
    {
        if (FindTaskByTag(sender) is { } task)
            RevealInExplorer(task);
    }

    private void RevealInExplorer(TransferTaskRecord task)
    {
        var localPath = ResolveLocalFilePath(task);
        if (string.IsNullOrEmpty(localPath))
        {
            OpenCloudFolder(task);
            return;
        }
        try
        {
            if (File.Exists(localPath))
            {
                // `/select,` opens the PARENT folder with the file highlighted (NEVER enters inside a .zip!)
                Process.Start(new ProcessStartInfo("explorer.exe", $"/select,\"{localPath}\"") { UseShellExecute = true });
            }
            else
            {
                var dir = Path.GetDirectoryName(localPath);
                if (!string.IsNullOrEmpty(dir) && Directory.Exists(dir))
                    Process.Start(new ProcessStartInfo("explorer.exe", $"\"{dir}\"") { UseShellExecute = true });
                else
                    _coordinator.PostError("目标本地目录不存在或临时文件已自动清理");
            }
        }
        catch (Exception ex)
        {
            _coordinator.PostError($"打开资源管理器失败：{ex.Message}");
        }
    }

    private void InlinePause_Click(object sender, RoutedEventArgs e)
    {
        if (FindTaskByTag(sender) is { } task)
            _ = _coordinator.TransferEngine.PauseTaskAsync(task.Id);
    }

    private void InlineResume_Click(object sender, RoutedEventArgs e)
    {
        if (FindTaskByTag(sender) is { } task)
            _ = _coordinator.TransferEngine.ResumeTaskAsync(task.Id);
    }

    private void InlineCancel_Click(object sender, RoutedEventArgs e)
    {
        if (FindTaskByTag(sender) is { } task)
            _ = _coordinator.TransferEngine.CancelTaskAsync(task.Id);
    }

    private void PauseSelected_Click(object sender, RoutedEventArgs e)
    {
        if (TransfersListView.SelectedItem is TransferRowVm row)
            _ = _coordinator.TransferEngine.PauseTaskAsync(row.Task.Id);
    }

    private void ResumeSelected_Click(object sender, RoutedEventArgs e)
    {
        if (TransfersListView.SelectedItem is TransferRowVm row)
            _ = _coordinator.TransferEngine.ResumeTaskAsync(row.Task.Id);
    }

    private void CancelSelected_Click(object sender, RoutedEventArgs e)
    {
        if (TransfersListView.SelectedItem is TransferRowVm row)
            _ = _coordinator.TransferEngine.CancelTaskAsync(row.Task.Id);
    }

    private void PauseAll_Click(object sender, RoutedEventArgs e) => _ = _coordinator.TransferEngine.PauseAllAsync();
    private void ResumeAll_Click(object sender, RoutedEventArgs e) => _ = _coordinator.TransferEngine.ResumeAllAsync();
    private void RetryAllFailed_Click(object sender, RoutedEventArgs e) => _ = _coordinator.TransferEngine.RetryAllFailedAsync();
    private void ClearCompleted_Click(object sender, RoutedEventArgs e) => _ = _coordinator.TransferEngine.ClearFinishedAsync();
}
