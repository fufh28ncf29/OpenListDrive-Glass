using System.Runtime.InteropServices;
using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using OpenListDrive.App.Services;
using OpenListDrive.App.State;
using OpenListDrive.App.Views;
using OpenListDrive.Core.Models;
using WinRT.Interop;

namespace OpenListDrive.App;

public sealed partial class MainWindow : Window
{
    public new static MainWindow? Current { get; private set; }
    private readonly AppCoordinator _coordinator;
    private bool _immersiveReaderActive;
    private bool _enteredFullScreenForReader;
    private readonly DispatcherTimer _audioTimer = new() { Interval = TimeSpan.FromMilliseconds(450) };
    private bool _showingLyricsTab;
    private int _lastRenderedLyricIndex = -2;
    private string? _lastRenderedTrackId;

    public MainWindow(AppCoordinator coordinator)
    {
        Current = this;
        _coordinator = coordinator;
        InitializeComponent();

        ExtendsContentIntoTitleBar = true;
        SetTitleBar(AppTitleBar);
        AppWindow.Resize(new Windows.Graphics.SizeInt32(1280, 800));
        TryApplyWindowIcon();

        _coordinator.StateChanged += () => DispatcherQueue.TryEnqueue(RefreshChromeState);
        _coordinator.BannerNotification += (msg, isError) => DispatcherQueue.TryEnqueue(() =>
        {
            ToastInfoBar.Title = isError ? "操作提示" : "OpenList Drive";
            ToastInfoBar.Message = msg;
            ToastInfoBar.Severity = isError ? InfoBarSeverity.Error : InfoBarSeverity.Informational;
            ToastInfoBar.IsOpen = true;
        });

        AudioPlaybackService.Shared.StateChanged += () => DispatcherQueue.TryEnqueue(RefreshAudioMiniPlayer);
        _audioTimer.Tick += (_, _) => RefreshAudioProgress();

        // Launch directly into the single unified cross-platform Apple Liquid Glass 2.0 shell!
        UnifiedShellFrame.Navigate(typeof(UnifiedShellPage));
    }

    private void TryApplyWindowIcon()
    {
        try
        {
            var iconPath = Path.Combine(AppContext.BaseDirectory, "Assets", "OpenListDrive.ico");
            if (File.Exists(iconPath))
                AppWindow.SetIcon(iconPath);
        }
        catch { }
    }

    public void NavigateToTag(string tag)
    {
        if (UnifiedShellFrame.Content is UnifiedShellPage shell)
        {
            CloseNativeUtility();
            var mapped = tag switch
            {
                "clouddrives" or "sync" or "service" => "mount",
                "devices" => "nas",
                "admin" or "shares" => "cloud",
                _ => tag
            };
            shell.SwitchTab(mapped);
        }
        RefreshAudioMiniPlayer();
    }

    public void OpenNativeUtilityPage(Type pageType, string title)
    {
        NativeUtilityTitleText.Text = title;
        NativeUtilityHeader.Visibility = Visibility.Visible;
        NativeUtilityOverlay.Visibility = Visibility.Visible;
        NativeUtilityFrame.Navigate(pageType);
    }

    public void OpenImmersiveBook(RemoteFileItem item, string cfi = "", double progress = 0)
    {
        NativeUtilityTitleText.Text = item.Name;
        NativeUtilityHeader.Visibility = Visibility.Collapsed;
        NativeUtilityOverlay.Visibility = Visibility.Visible;
        var page = new BooksPage
        {
            PreviewOnly = true,
            ReturnToFiles = () => DispatcherQueue.TryEnqueue(CloseNativeUtility)
        };
        NativeUtilityFrame.Content = page;
        _ = page.OpenDocumentAsync(item, cfi, progress);
    }

    public void CloseNativeUtility()
    {
        SetImmersiveReaderMode(false);
        NativeUtilityOverlay.Visibility = Visibility.Collapsed;
        NativeUtilityFrame.Content = null;
        if (UnifiedShellFrame.Content is UnifiedShellPage shell)
            shell.NotifyRefresh();
    }

    private void CloseNativeUtility_Click(object sender, RoutedEventArgs e) => CloseNativeUtility();

    public void SetImmersiveReaderMode(bool active)
    {
        _immersiveReaderActive = active;
        AppTitleBar.Visibility = active ? Visibility.Collapsed : Visibility.Visible;
        NativeUtilityHeader.Visibility = active ? Visibility.Collapsed : Visibility.Visible;
        try
        {
            if (active)
            {
                if (AppWindow.Presenter.Kind != AppWindowPresenterKind.FullScreen)
                {
                    _enteredFullScreenForReader = true;
                    AppWindow.SetPresenter(AppWindowPresenterKind.FullScreen);
                }
            }
            else if (_enteredFullScreenForReader)
            {
                _enteredFullScreenForReader = false;
                if (AppWindow.Presenter.Kind == AppWindowPresenterKind.FullScreen)
                    AppWindow.SetPresenter(AppWindowPresenterKind.Overlapped);
            }
        }
        catch { }

        if (active)
        {
            AudioMiniPlayerBar.Visibility = Visibility.Collapsed;
            AudioQueueDrawer.Visibility = Visibility.Collapsed;
        }
        else
        {
            RefreshAudioMiniPlayer();
        }
    }

    public void HideToTray()
    {
        var hwnd = WindowNative.GetWindowHandle(this);
        ShowWindow(hwnd, 0);
    }

    public void ShowAndFocus()
    {
        var hwnd = WindowNative.GetWindowHandle(this);
        ShowWindow(hwnd, 5);
        SetForegroundWindow(hwnd);
        Activate();
    }

    private void RefreshChromeState()
    {
        var activeTasks = _coordinator.Transfers
            .Where(t => t.State is TransferState.Running or TransferState.Queued or TransferState.Verifying)
            .ToList();

        if (activeTasks.Count > 0)
        {
            var up = UiHelpers.FormatSpeed(_coordinator.UploadSpeedBps);
            var dn = UiHelpers.FormatSpeed(_coordinator.DownloadSpeedBps);
            TitleSyncStatusText.Text = $"执行中 {activeTasks.Count} 项 · ↑ {up} ↓ {dn}";
        }
        else
        {
            TitleSyncStatusText.Text = _coordinator.SyncStatusDisplay;
        }

        ApplyRequestedTheme(_coordinator.Settings.Theme);
    }

    public void ApplyRequestedTheme(AppThemePreference pref)
    {
        if (Content is FrameworkElement fe)
        {
            fe.RequestedTheme = pref switch
            {
                AppThemePreference.Light => ElementTheme.Light,
                AppThemePreference.Dark => ElementTheme.Dark,
                _ => ElementTheme.Default
            };
        }
    }

    // MARK: - Floating Liquid Glass Continuous Audio Mini-Player

    private bool _musicHubVisible;
    internal void SetMusicHubVisible(bool visible)
    {
        _musicHubVisible = visible;
        RefreshAudioMiniPlayer();
    }

    private void RefreshAudioMiniPlayer()
    {
        var svc = AudioPlaybackService.Shared;
        var track = svc.CurrentTrack;
        if (track is null)
        {
            AudioMiniPlayerBar.Visibility = Visibility.Collapsed;
            AudioQueueDrawer.Visibility = Visibility.Collapsed;
            ToastInfoBar.Margin = new Thickness(0, 0, 0, 18);
            _audioTimer.Stop();
            _lastRenderedTrackId = null;
            return;
        }

        if (_immersiveReaderActive || _musicHubVisible)
        {
            _audioTimer.Stop();
            AudioMiniPlayerBar.Visibility = Visibility.Collapsed;
            AudioQueueDrawer.Visibility = Visibility.Collapsed;
            return;
        }
        AudioMiniPlayerBar.Visibility = Visibility.Visible;
        ToastInfoBar.Margin = new Thickness(0, 0, 0, 18);
        if (!_audioTimer.IsEnabled) _audioTimer.Start();

        MiniPlayerTitleText.Text = track.DisplayTitle;
        MiniPlayPauseIcon.Glyph = svc.IsPlaying ? "\uE769" : "\uE768";
        MiniShuffleBtn.Opacity = svc.IsShuffle ? 1.0 : 0.55;
        MiniRepeatBtn.Opacity = svc.RepeatMode == AudioRepeatMode.Off ? 0.55 : 1.0;
        MiniRepeatIcon.Glyph = svc.RepeatMode == AudioRepeatMode.One ? "\uE8ED" : "\uE8EE";
        var idx = svc.CurrentIndex;
        MiniQueueCountText.Text = $"{(idx >= 0 ? idx + 1 : 0)} / {svc.Queue.Count}";

        if (_lastRenderedTrackId != track.EntryId)
        {
            _lastRenderedTrackId = track.EntryId;
            _lastRenderedLyricIndex = -2;
            AudioQueueListView.ItemsSource = svc.Queue;
            AudioQueueListView.SelectedItem = track;
        }
        RefreshAudioProgress();
    }

    private void RefreshAudioProgress()
    {
        var svc = AudioPlaybackService.Shared;
        var track = svc.CurrentTrack;
        if (track is null) return;

        var pos = svc.Position;
        var dur = svc.Duration;
        MiniPositionText.Text = FormatClock(pos);
        MiniDurationText.Text = FormatClock(dur);
        if (dur.TotalSeconds > 0.5)
        {
            MiniSeekSlider.Maximum = dur.TotalSeconds;
            MiniSeekSlider.Value = Math.Clamp(pos.TotalSeconds, 0, dur.TotalSeconds);
        }

        var lyrics = svc.Lyrics;
        var activeIdx = svc.ActiveLyricIndex;
        if (lyrics.Count > 0 && activeIdx >= 0 && activeIdx < lyrics.Count)
            MiniPlayerSubtitleText.Text = lyrics[activeIdx].Text;
        else
            MiniPlayerSubtitleText.Text = track.FolderSubtitle;

        if (_showingLyricsTab && AudioQueueDrawer.Visibility == Visibility.Visible && activeIdx != _lastRenderedLyricIndex)
        {
            _lastRenderedLyricIndex = activeIdx;
            RebuildLyricsView(lyrics, activeIdx);
        }
    }

    private void RebuildLyricsView(IReadOnlyList<OpenListDrive.Core.Interop.SharedCoreNativeBridge.LrcLineVm> lyrics, int activeIdx)
    {
        AudioLyricsStack.Children.Clear();
        if (lyrics.Count == 0)
        {
            AudioLyricsStack.Children.Add(new TextBlock
            {
                Text = "同目录未找到同名 .lrc 歌词文件",
                Opacity = 0.65,
                HorizontalAlignment = HorizontalAlignment.Center,
                Margin = new Thickness(0, 32, 0, 0)
            });
            return;
        }
        for (int i = 0; i < lyrics.Count; i++)
        {
            var line = lyrics[i];
            var isCurrent = i == activeIdx;
            AudioLyricsStack.Children.Add(new TextBlock
            {
                Text = string.IsNullOrWhiteSpace(line.Translation) ? line.Text : $"{line.Text}\n{line.Translation}",
                FontSize = isCurrent ? 15 : 12.5,
                FontWeight = isCurrent ? Microsoft.UI.Text.FontWeights.SemiBold : Microsoft.UI.Text.FontWeights.Normal,
                Opacity = isCurrent ? 1.0 : 0.62,
                TextWrapping = TextWrapping.Wrap
            });
        }
    }

    private static string FormatClock(TimeSpan ts)
        => ts.TotalHours >= 1 ? $"{(int)ts.TotalHours}:{ts.Minutes:D2}:{ts.Seconds:D2}" : $"{ts.Minutes}:{ts.Seconds:D2}";

    private void MiniPlayPause_Click(object sender, RoutedEventArgs e) => AudioPlaybackService.Shared.TogglePlayPause();
    private void MiniPrev_Click(object sender, RoutedEventArgs e) => AudioPlaybackService.Shared.Previous();
    private void MiniNext_Click(object sender, RoutedEventArgs e) => AudioPlaybackService.Shared.Next(userInitiated: true);
    private void MiniShuffle_Click(object sender, RoutedEventArgs e) => AudioPlaybackService.Shared.ToggleShuffle();
    private void MiniRepeat_Click(object sender, RoutedEventArgs e) => AudioPlaybackService.Shared.CycleRepeatMode();
    private void MiniClose_Click(object sender, RoutedEventArgs e) => AudioPlaybackService.Shared.StopAndClose();

    private void MiniSeekSlider_PointerCaptureLost(object sender, PointerRoutedEventArgs e)
        => AudioPlaybackService.Shared.Seek(TimeSpan.FromSeconds(MiniSeekSlider.Value));

    private void ToggleAudioDrawer_Click(object sender, RoutedEventArgs e)
    {
        AudioQueueDrawer.Visibility = AudioQueueDrawer.Visibility == Visibility.Visible
            ? Visibility.Collapsed
            : Visibility.Visible;
        if (AudioQueueDrawer.Visibility == Visibility.Visible)
        {
            _lastRenderedLyricIndex = -2;
            RefreshAudioProgress();
        }
    }

    private void DrawerQueueTab_Click(object sender, RoutedEventArgs e)
    {
        _showingLyricsTab = false;
        AudioQueueListView.Visibility = Visibility.Visible;
        AudioLyricsPanel.Visibility = Visibility.Collapsed;
    }

    private void DrawerLyricsTab_Click(object sender, RoutedEventArgs e)
    {
        _showingLyricsTab = true;
        AudioQueueListView.Visibility = Visibility.Collapsed;
        AudioLyricsPanel.Visibility = Visibility.Visible;
        _lastRenderedLyricIndex = -2;
        RefreshAudioProgress();
    }

    private void AudioQueueList_ItemClick(object sender, ItemClickEventArgs e)
    {
        if (e.ClickedItem is AudioQueueItem item)
            AudioPlaybackService.Shared.SelectEntry(item.EntryId);
    }

    [DllImport("user32.dll")] private static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);
    [DllImport("user32.dll")] private static extern bool SetForegroundWindow(IntPtr hWnd);
}
