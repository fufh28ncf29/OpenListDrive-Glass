using System.Text.Json;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using OpenListDrive.App.State;
using OpenListDrive.SDK;

namespace OpenListDrive.App.Views;

public sealed record AdminRowVm(AdminJsonRecord Record, string Title, string Detail, string Status);

public sealed partial class NativeAdminPage : Page
{
    private readonly AppCoordinator _coordinator = App.Coordinator;
    private Dictionary<string, AdminDriverSchema> _drivers = new();
    private string _route = "storage";

    public NativeAdminPage()
    {
        InitializeComponent();
        Loaded += (_, _) => _ = ReloadAdminAsync();
    }

    private void SectionCombo_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (!IsLoaded || AdminRecordsList is null) return;
        if (SectionCombo?.SelectedItem is ComboBoxItem item && item.Tag is string tag)
        {
            _route = tag;
            _ = ReloadAdminAsync();
        }
    }

    private void RefreshAdmin_Click(object sender, RoutedEventArgs e) => _ = ReloadAdminAsync();
    private void OpenWebAdmin_Click(object sender, RoutedEventArgs e) => _coordinator.OpenWebAdmin();

    private async Task ReloadAdminAsync()
    {
        if (!IsLoaded || AdminRecordsList is null || DriverCountText is null) return;
        if (_coordinator.SelectedSite is not { } site || _coordinator.GetClient(site.Id) is not { } client)
        {
            AdminRecordsList.ItemsSource = Array.Empty<AdminRowVm>();
            return;
        }
        try
        {
            if (_drivers.Count == 0)
            {
                _drivers = await client.FetchDriverSchemasAsync();
                if (!IsLoaded || DriverCountText is null) return;
                DriverCountText.Text = $"已从当前 OpenList 服务端动态读取 {_drivers.Count} 种网盘存储驱动（原生界面管理，零 WebView）";
            }
            var records = await client.FetchAdminRecordsAsync(_route);
            if (!IsLoaded || AdminRecordsList is null) return;
            AdminRecordsList.ItemsSource = records.Select(r => _route switch
            {
                "storage" => new AdminRowVm(r,
                    $"{r.GetString("mount_path")}  [{r.GetString("driver")}]",
                    $"备注：{r.GetString("remark")}  •  缓存：{r.GetInt("cache_expiration")}分钟",
                    r.GetBool("disabled") ? "已禁用" : r.GetString("status")),
                "user" => new AdminRowVm(r,
                    r.GetString("username"),
                    $"根目录：{r.GetString("base_path")}  •  权限掩码：{r.GetInt("permission")}",
                    r.GetInt("role") == 2 ? "管理员" : "普通用户"),
                "meta" => new AdminRowVm(r,
                    r.GetString("path"),
                    $"密码保护：{(!string.IsNullOrEmpty(r.GetString("password")) ? "是" : "否")}  •  隐藏：{r.GetString("hide")}",
                    $"ID #{r.NumericId}"),
                _ => new AdminRowVm(r,
                    r.GetString("key"),
                    r.GetString("value"),
                    r.GetString("type"))
            }).ToList();
        }
        catch (Exception ex)
        {
            _coordinator.PostError($"加载管理数据失败：{ex.Message}");
        }
    }

    private async void AddStorage_Click(object sender, RoutedEventArgs e)
    {
        if (_coordinator.SelectedSite is not { } site || _coordinator.GetClient(site.Id) is not { } client) return;
        if (_drivers.Count == 0)
        {
            try { _drivers = await client.FetchDriverSchemasAsync(); }
            catch (Exception ex) { _coordinator.PostError(ex.Message); return; }
        }

        var driverCombo = new ComboBox
        {
            Header = "选择网盘驱动",
            ItemsSource = _drivers.Keys.OrderBy(k => k).ToList(),
            SelectedItem = _drivers.ContainsKey("Local") ? "Local" : _drivers.Keys.FirstOrDefault()
        };
        var mountBox = new TextBox { Header = "挂载路径", Text = "/LocalDrive" };
        var additionBox = new TextBox
        {
            Header = "附加参数 JSON (addition)",
            Text = "{\"root_folder_path\":\"C:\\\\Users\"}",
            AcceptsReturn = true,
            Height = 96
        };

        var panel = new StackPanel { Spacing = 10 };
        panel.Children.Add(driverCombo);
        panel.Children.Add(mountBox);
        panel.Children.Add(additionBox);

        var dlg = new ContentDialog
        {
            Title = "挂载新云盘存储",
            Content = panel,
            PrimaryButtonText = "保存挂载",
            CloseButtonText = "取消",
            DefaultButton = ContentDialogButton.Primary,
            XamlRoot = XamlRoot
        };
        if (await dlg.ShowAsync() != ContentDialogResult.Primary) return;

        try
        {
            var payload = new Dictionary<string, object?>
            {
                ["mount_path"] = mountBox.Text.Trim(),
                ["driver"] = driverCombo.SelectedItem?.ToString() ?? "Local",
                ["cache_expiration"] = 30,
                ["addition"] = additionBox.Text.Trim()
            };
            await client.SaveAdminRecordAsync("storage", JsonSerializer.Serialize(payload), isCreating: true);
            _coordinator.PostInfo($"已挂载存储：{mountBox.Text.Trim()}");
            await ReloadAdminAsync();
        }
        catch (Exception ex) { _coordinator.PostError($"挂载存储失败：{ex.Message}"); }
    }

    private async void EnableSelected_Click(object sender, RoutedEventArgs e) => await PerformStorageActionAsync("enable");
    private async void DisableSelected_Click(object sender, RoutedEventArgs e) => await PerformStorageActionAsync("disable");
    private async void DeleteSelected_Click(object sender, RoutedEventArgs e) => await PerformStorageActionAsync("delete");

    private async Task PerformStorageActionAsync(string action)
    {
        if (_coordinator.SelectedSite is not { } site || _coordinator.GetClient(site.Id) is not { } client) return;
        if (AdminRecordsList.SelectedItem is not AdminRowVm row || row.Record.NumericId <= 0) return;
        try
        {
            await client.PerformAdminActionAsync(_route, action, row.Record.NumericId);
            await ReloadAdminAsync();
        }
        catch (Exception ex) { _coordinator.PostError($"操作失败：{ex.Message}"); }
    }
}
