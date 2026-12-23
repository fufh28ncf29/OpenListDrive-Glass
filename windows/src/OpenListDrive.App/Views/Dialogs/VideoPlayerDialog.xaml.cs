using System.Diagnostics;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using OpenListDrive.Core.Models;
using OpenListDrive.SDK;
using Windows.Media.Core;
using Windows.Media.Playback;

namespace OpenListDrive.App.Views.Dialogs;

/// <summary>
/// Native streaming video & audio preview dialog (WinUI 3 MediaPlayerElement + HTTP Range loopback proxy).
/// Double-clicking a video streams directly with scrubbing instead of triggering a full download!
/// </summary>
public sealed partial class VideoPlayerDialog : ContentDialog
{
    private readonly OpenListClient _client;
    private readonly RemoteFileItem _item;
    private readonly Action<RemoteFileItem>? _onDownloadRequested;
    private Uri? _streamUri;
    private MediaPlayer? _player;
    private XamlRoot? _observedRoot;
    private bool _closed;

    public VideoPlayerDialog(OpenListClient client, RemoteFileItem item, Action<RemoteFileItem>? onDownloadRequested = null)
    {
        _client = client;
        _item = item;
        _onDownloadRequested = onDownloadRequested;
        InitializeComponent();
        TitleText.Text = item.Name;
        MetaText.Text = $"{UiHelpers.FormatBytes(item.Size)}  •  {item.Path}";
        Loaded += (_, _) =>
        {
            FitStage();
            _observedRoot = XamlRoot;
            _observedRoot.Changed += OnRootChanged;
            _ = StartStreamingAsync();
        };
    }

    private void OnRootChanged(XamlRoot sender, XamlRootChangedEventArgs args) => FitStage();

    private void FitStage()
    {
        if (XamlRoot == null) return;
        Stage.Width = Math.Clamp(XamlRoot.Size.Width - 124, 310, 1080);
        Stage.Height = Math.Clamp(Math.Min(XamlRoot.Size.Height - 190, Stage.Width * 9 / 16 + 94), 200, 720);
    }

    private async Task StartStreamingAsync()
    {
        try
        {
            var full = await _client.GetItemAsync(_item.Path);
            if (_closed) return;
            _streamUri = App.Coordinator.MediaStreamProxy.RegisterPlaybackUri(_client, full);

            _player = new MediaPlayer
            {
                AutoPlay = true,
                Source = MediaSource.CreateFromUri(_streamUri)
            };
            _player.MediaOpened += (_, _) => DispatcherQueue.TryEnqueue(() =>
            {
                BufferingRing.IsActive = false;
                StatusText.Visibility = Visibility.Collapsed;
            });
            _player.MediaFailed += (_, args) => DispatcherQueue.TryEnqueue(() =>
            {
                BufferingRing.IsActive = false;
                StatusText.Text = $"内置播放器暂不支持此视频封装/编码（{args.Error}）。请点击右上角「外部播放器」使用系统播放器 / PotPlayer / VLC 直接流式播放。";
                StatusText.Visibility = Visibility.Visible;
            });
            PlayerElement.SetMediaPlayer(_player);
        }
        catch (Exception ex)
        {
            BufferingRing.IsActive = false;
            StatusText.Text = $"无法开始流式播放：{ex.Message}";
            StatusText.Visibility = Visibility.Visible;
        }
    }

    private void OpenExternalPlayer_Click(object sender, RoutedEventArgs e)
    {
        if (_streamUri is null) return;
        try
        {
            Process.Start(new ProcessStartInfo(_streamUri.AbsoluteUri) { UseShellExecute = true });
        }
        catch (Exception ex)
        {
            App.Coordinator.PostError($"调用外部播放器失败：{ex.Message}");
        }
    }

    private void DownloadVideo_Click(object sender, RoutedEventArgs e)
    {
        _onDownloadRequested?.Invoke(_item);
        Hide();
    }

    private void Dialog_Closing(ContentDialog sender, ContentDialogClosingEventArgs args)
    {
        _closed = true;
        if (_observedRoot != null) _observedRoot.Changed -= OnRootChanged;
        try
        {
            _player?.Pause();
            PlayerElement.SetMediaPlayer(null);
            _player?.Dispose();
            _player = null;
        }
        catch { }
    }
}
