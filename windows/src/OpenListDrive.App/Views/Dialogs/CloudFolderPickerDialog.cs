using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using OpenListDrive.Core.Models;
using OpenListDrive.Core.Paths;
using OpenListDrive.SDK;

namespace OpenListDrive.App.Views.Dialogs;

/// <summary>
/// Interactive navigable OpenList cloud directory picker for Move / Copy operations.
/// Supports browsing into subfolders, going up, refreshing, creating a new subfolder in-place,
/// and guarding against moving a folder into itself or its own descendant.
/// </summary>
public sealed class CloudFolderPickerDialog : ContentDialog
{
    private readonly OpenListClient _client;
    private readonly HashSet<string> _blockedSourceDirs;
    private readonly TextBlock _pathText;
    private readonly Button _upButton;
    private readonly Button _refreshButton;
    private readonly Button _newFolderButton;
    private readonly StackPanel _newFolderBar;
    private readonly TextBox _newFolderBox;
    private readonly ProgressRing _loadingRing;
    private readonly TextBlock _statusText;
    private readonly ListView _foldersList;
    private readonly List<RemoteFileItem> _currentFolders = [];
    private CancellationTokenSource? _loadCts;

    public string SelectedFolderPath { get; private set; }

    public CloudFolderPickerDialog(
        OpenListClient client,
        string initialPath,
        string title,
        string primaryButtonText,
        IEnumerable<string>? blockedSourceDirs = null)
    {
        _client = client;
        SelectedFolderPath = OpenListPath.Normalize(initialPath);
        _blockedSourceDirs = new HashSet<string>(
            (blockedSourceDirs ?? []).Select(OpenListPath.Normalize),
            StringComparer.OrdinalIgnoreCase);

        Title = title;
        PrimaryButtonText = primaryButtonText;
        CloseButtonText = "取消";
        DefaultButton = ContentDialogButton.Primary;

        _upButton = new Button
        {
            Content = new FontIcon { Glyph = "\uE74A", FontSize = 14 },
            Padding = new Thickness(8, 6, 8, 6)
        };
        ToolTipService.SetToolTip(_upButton, "返回上级目录");
        _upButton.Click += (_, _) =>
        {
            if (SelectedFolderPath != "/")
                _ = LoadFolderAsync(OpenListPath.Parent(SelectedFolderPath), refresh: false);
        };

        _refreshButton = new Button
        {
            Content = new FontIcon { Glyph = "\uE72C", FontSize = 14 },
            Padding = new Thickness(8, 6, 8, 6)
        };
        ToolTipService.SetToolTip(_refreshButton, "刷新当前目录");
        _refreshButton.Click += (_, _) => _ = LoadFolderAsync(SelectedFolderPath, refresh: true);

        _newFolderButton = new Button
        {
            Content = "新建文件夹",
            Padding = new Thickness(10, 5, 10, 5)
        };
        _newFolderButton.Click += (_, _) =>
        {
            _newFolderBar.Visibility = _newFolderBar.Visibility == Visibility.Visible
                ? Visibility.Collapsed
                : Visibility.Visible;
            if (_newFolderBar.Visibility == Visibility.Visible)
                _newFolderBox.Focus(FocusState.Programmatic);
        };

        _pathText = new TextBlock
        {
            Text = SelectedFolderPath,
            VerticalAlignment = VerticalAlignment.Center,
            TextTrimming = TextTrimming.CharacterEllipsis,
            FontWeight = Microsoft.UI.Text.FontWeights.SemiBold
        };

        var navGrid = new Grid { ColumnSpacing = 8 };
        navGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        navGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        navGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        navGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

        Grid.SetColumn(_upButton, 0);
        Grid.SetColumn(_refreshButton, 1);
        var pathBorder = new Border
        {
            CornerRadius = new CornerRadius(8),
            Padding = new Thickness(10, 6, 10, 6),
            BorderThickness = new Thickness(1),
            Child = _pathText
        };
        Grid.SetColumn(pathBorder, 2);
        Grid.SetColumn(_newFolderButton, 3);
        navGrid.Children.Add(_upButton);
        navGrid.Children.Add(_refreshButton);
        navGrid.Children.Add(pathBorder);
        navGrid.Children.Add(_newFolderButton);

        _newFolderBox = new TextBox
        {
            PlaceholderText = "输入新文件夹名称，回车或点创建",
            Width = 280
        };
        var createBtn = new Button { Content = "创建" };
        createBtn.Click += async (_, _) => await CreateSubfolderAsync();
        _newFolderBox.KeyDown += async (_, args) =>
        {
            if (args.Key == Windows.System.VirtualKey.Enter)
            {
                args.Handled = true;
                await CreateSubfolderAsync();
            }
        };
        _newFolderBar = new StackPanel
        {
            Orientation = Orientation.Horizontal,
            Spacing = 8,
            Visibility = Visibility.Collapsed
        };
        _newFolderBar.Children.Add(_newFolderBox);
        _newFolderBar.Children.Add(createBtn);

        _loadingRing = new ProgressRing { Width = 18, Height = 18, IsActive = false };
        _statusText = new TextBlock
        {
            Text = "点击任意文件夹进入子目录，选定后点击底部确认按钮。",
            Opacity = 0.78,
            FontSize = 12,
            TextWrapping = TextWrapping.Wrap,
            VerticalAlignment = VerticalAlignment.Center
        };
        var statusRow = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
        statusRow.Children.Add(_loadingRing);
        statusRow.Children.Add(_statusText);

        _foldersList = new ListView
        {
            Height = 320,
            SelectionMode = ListViewSelectionMode.Single,
            IsItemClickEnabled = true
        };
        _foldersList.ItemClick += (_, args) =>
        {
            if (args.ClickedItem is RemoteFileItem dir && dir.IsDir)
                _ = LoadFolderAsync(dir.Path, refresh: false);
        };

        var root = new StackPanel { Spacing = 10, MinWidth = 460 };
        root.Children.Add(navGrid);
        root.Children.Add(_newFolderBar);
        root.Children.Add(statusRow);
        root.Children.Add(_foldersList);
        Content = root;

        Opened += (_, _) => _ = LoadFolderAsync(SelectedFolderPath, refresh: false);
        Closed += (_, _) => _loadCts?.Cancel();
    }

    private bool IsBlockedDestination(string candidatePath)
    {
        var norm = OpenListPath.Normalize(candidatePath);
        foreach (var blocked in _blockedSourceDirs)
        {
            if (norm.Equals(blocked, StringComparison.OrdinalIgnoreCase)
                || norm.StartsWith(blocked + "/", StringComparison.OrdinalIgnoreCase))
                return true;
        }
        return false;
    }

    private void UpdatePrimaryButtonGuard()
    {
        var blocked = IsBlockedDestination(SelectedFolderPath);
        IsPrimaryButtonEnabled = !blocked;
        if (blocked)
            _statusText.Text = "不能将文件夹移动到自身或其子目录中，请选择其他目标目录。";
    }

    private async Task CreateSubfolderAsync()
    {
        var name = _newFolderBox.Text.Trim();
        if (string.IsNullOrEmpty(name)) return;
        try
        {
            _loadingRing.IsActive = true;
            var newPath = OpenListPath.Join(SelectedFolderPath, name);
            await _client.MkdirAsync(newPath);
            _newFolderBox.Text = "";
            _newFolderBar.Visibility = Visibility.Collapsed;
            await LoadFolderAsync(newPath, refresh: true);
        }
        catch (Exception ex)
        {
            _statusText.Text = $"新建文件夹失败：{ex.Message}";
            _loadingRing.IsActive = false;
        }
    }

    private async Task LoadFolderAsync(string path, bool refresh)
    {
        _loadCts?.Cancel();
        _loadCts = new CancellationTokenSource();
        var ct = _loadCts.Token;

        SelectedFolderPath = OpenListPath.Normalize(path);
        _pathText.Text = SelectedFolderPath;
        _upButton.IsEnabled = SelectedFolderPath != "/";
        _loadingRing.IsActive = true;
        _statusText.Text = "正在读取云端目录…";
        UpdatePrimaryButtonGuard();

        try
        {
            var listing = await _client.ListAllEntriesAsync(SelectedFolderPath, refresh: refresh, ct: ct);
            if (ct.IsCancellationRequested) return;

            _currentFolders.Clear();
            foreach (var item in listing.Items.Where(i => i.IsDir).OrderBy(i => i.Name, StringComparer.OrdinalIgnoreCase))
                _currentFolders.Add(item);

            _foldersList.Items.Clear();
            foreach (var dir in _currentFolders)
            {
                var isBlocked = IsBlockedDestination(dir.Path);
                var row = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 10, Padding = new Thickness(4, 6, 4, 6) };
                row.Children.Add(new FontIcon { Glyph = "\uE8B7", FontSize = 16, Opacity = isBlocked ? 0.35 : 0.9 });
                row.Children.Add(new TextBlock
                {
                    Text = isBlocked ? $"{dir.Name}（当前选中项，不可移入）" : dir.Name,
                    VerticalAlignment = VerticalAlignment.Center,
                    Opacity = isBlocked ? 0.45 : 1.0
                });
                var lvi = new ListViewItem
                {
                    Content = row,
                    Tag = dir,
                    IsEnabled = !isBlocked
                };
                // Support direct click via Tapped on item since we wrapped in ListViewItem
                lvi.Tapped += (_, _) =>
                {
                    if (!isBlocked) _ = LoadFolderAsync(dir.Path, refresh: false);
                };
                _foldersList.Items.Add(lvi);
            }

            _statusText.Text = _currentFolders.Count == 0
                ? $"当前目录「{SelectedFolderPath}」下无子文件夹，可直接点确认选定此处。"
                : $"共 {_currentFolders.Count} 个子文件夹，点击可进入；选定后点击底部按钮。";
            UpdatePrimaryButtonGuard();
        }
        catch (OperationCanceledException) { }
        catch (Exception ex)
        {
            _statusText.Text = $"读取目录失败：{ex.Message}";
        }
        finally
        {
            if (!ct.IsCancellationRequested)
                _loadingRing.IsActive = false;
        }
    }
}
