using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using OpenListDrive.App.State;
using OpenListDrive.Core.Models;
using OpenListDrive.Service;

namespace OpenListDrive.App.Views;

public sealed record ShareRowVm(ShareRecord Record, string Title, string Url, string Policy, string Status);

public sealed partial class SharesPage : Page
{
    private readonly AppCoordinator _coordinator = App.Coordinator;

    public SharesPage()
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
        SharesListView.ItemsSource = _coordinator.ShareHistory.Select(s =>
        {
            var status = s.Revoked ? "已撤销" : s.IsExpired ? "已过期" : s.IsDownloadLimitReached ? "次数已满" : "有效";
            var pwd = s.HasPassword ? "需密码" : "无密码";
            var exp = s.ExpiresAt.HasValue ? $"截止 {s.ExpiresAt.Value.ToLocalTime():MM-dd HH:mm}" : "永久有效";
            var cnt = s.MaxDownloads > 0 ? $"下载 {s.DownloadCount}/{s.MaxDownloads}" : $"已下载 {s.DownloadCount} 次";
            return new ShareRowVm(s, $"{s.ItemName}  ({s.ScopeDisplayName})", s.ShareUrl, $"{pwd} • {exp} • {cnt}", status);
        }).ToList();
    }

    private async void SharesListView_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (SharesListView.SelectedItem is not ShareRowVm row) return;
        SelectedScopeText.Text = row.Record.ScopeDisplayName;
        SelectedUrlText.Text = row.Record.ShareUrl;
        LocalhostWarningBar.IsOpen = row.Record.Scope == ShareLinkScope.LocalhostOnly;
        try
        {
            var png = ShareService.GenerateQrCodePng(row.Record.ShareUrl);
            QrCodeImage.Source = await UiHelpers.CreateBitmapFromBytesAsync(png);
        }
        catch { }
    }

    private void CopyLink_Click(object sender, RoutedEventArgs e)
    {
        if (SharesListView.SelectedItem is ShareRowVm row)
        {
            UiHelpers.CopyToClipboard(row.Record.ShareUrl);
            _coordinator.PostInfo("已复制分享链接到剪贴板");
        }
    }

    private async void RevokeShare_Click(object sender, RoutedEventArgs e)
    {
        if (SharesListView.SelectedItem is ShareRowVm row)
        {
            await _coordinator.ShareService.RevokeShareAsync(row.Record);
            await _coordinator.RefreshSnapshotsAsync();
            _coordinator.PostInfo($"已取消分享：{row.Record.ItemName}");
        }
    }
}
