using System.Runtime.InteropServices;
using System.Diagnostics;
using System.Globalization;
using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using OpenListDrive.Core.Models;
using OpenListDrive.SDK;
using Windows.Media.Core;
using Windows.Media.Playback;
using Windows.System;

namespace OpenListDrive.App.Views;

/// <summary>
/// Sleek standalone borderless dark-theater WinUI 3 video player window with
/// auto-hiding floating glass controls, keyboard shortcuts, fullscreen support,
/// and 1-click handoff to the bundled mpv + uosc + thumbfast cinema engine.
/// </summary>
public sealed partial class VideoPlayerWindow : Window
{
    public static event Action? PlaybackClosed;
    private readonly OpenListClient? _client;
    private readonly Uri? _direct;
    private readonly Guid? _playbackSite;
    private EmbeddedMpv? _mpv;
    private bool _muted;
    private long _waitingSince;
    private double _resume;
    private double _lastPosition;
    private long _lastMotion;
    private long _ignoreProgressUntil;
    private readonly RemoteFileItem _item;
    private readonly IReadOnlyList<RemoteFileItem>? _siblings;
    private readonly Action<RemoteFileItem>? _onDownloadRequested;
    private readonly DispatcherTimer _progressTimer;
    private readonly DispatcherTimer _chromeHideTimer;
    private readonly DispatcherTimer _hudTimer;

    private Uri? _streamUri;
    private MediaPlayer? _player;
    private bool _closed;
    private bool _isDraggingSeek;
    private bool _updatingSlider;
    private bool _isFullscreen;

    [DllImport("user32.dll", EntryPoint = "SetWindowLongPtrW", ExactSpelling = true)]
    private static extern nint SetWindowLongPtr(nint hwnd, int index, nint value);

    [DllImport("user32.dll")]
    private static extern bool SetForegroundWindow(nint hwnd);

    public void ShowForOwner()
    {
        var hwnd = WinRT.Interop.WindowNative.GetWindowHandle(this);
        if (App.MainAppWindow is { } owner)
        {
            // GWLP_HWNDPARENT establishes ownership, keeping playback above this app only.
            SetWindowLongPtr(hwnd, -8, WinRT.Interop.WindowNative.GetWindowHandle(owner));
            var parent = owner.AppWindow;
            var area = DisplayArea.GetFromWindowId(parent.Id, DisplayAreaFallback.Primary).WorkArea;
            int w = Math.Min(AppWindow.Size.Width, area.Width);
            int h = Math.Min(AppWindow.Size.Height, area.Height);
            int x = Math.Clamp(parent.Position.X + (parent.Size.Width - w) / 2, area.X, area.X + area.Width - w);
            int y = Math.Clamp(parent.Position.Y + (parent.Size.Height - h) / 2, area.Y, area.Y + area.Height - h);
            AppWindow.MoveAndResize(new Windows.Graphics.RectInt32(x, y, w, h));
        }
        Activate();
        SetForegroundWindow(hwnd);
    }

    public VideoPlayerWindow(
        OpenListClient? client,
        RemoteFileItem item,
        IReadOnlyList<RemoteFileItem>? siblings = null,
        Action<RemoteFileItem>? onDownloadRequested = null,
        Uri? direct = null, string? displayName = null)
    {
        _client = client;
        _direct = direct;
        _playbackSite = direct is null ? App.Coordinator.SelectedSite?.Id : null;
        _item = item;
        _siblings = siblings;
        _onDownloadRequested = onDownloadRequested;

        InitializeComponent();

        Title = $"{item.Name} - OpenList Drive";
        TitleText.Text = string.IsNullOrWhiteSpace(displayName) ? item.Name : displayName;
        MetaText.Text = $"{UiHelpers.FormatBytes(item.Size)}  ·  {item.Path}";
        DownloadBtn.Visibility = _onDownloadRequested is null ? Visibility.Collapsed : Visibility.Visible;
        MpvBtn.Visibility = CinemaPlayerLauncher.IsBundledMpvAvailable ? Visibility.Visible : Visibility.Collapsed;
        ErrorMpvBtn.Visibility = CinemaPlayerLauncher.IsBundledMpvAvailable ? Visibility.Visible : Visibility.Collapsed;

        ExtendsContentIntoTitleBar = true;
        SetTitleBar(PlayerTitleBar);
        AppWindow.Resize(new Windows.Graphics.SizeInt32(1180, 720));
        TryApplyWindowIcon();
        StyleTitleBarButtons();

        SeekSlider.AddHandler(UIElement.PointerPressedEvent, new PointerEventHandler((_, _) => _isDraggingSeek = true), true);
        SeekSlider.AddHandler(UIElement.PointerReleasedEvent, new PointerEventHandler((_, _) => CommitSeek()), true);
        SeekSlider.AddHandler(UIElement.PointerCaptureLostEvent, new PointerEventHandler((_, _) => CommitSeek()), true);

        _progressTimer = new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(250) };
        _progressTimer.Tick += ProgressTimer_Tick;

        _chromeHideTimer = new DispatcherTimer { Interval = TimeSpan.FromSeconds(3.2) };
        _chromeHideTimer.Tick += (_, _) =>
        {
            _chromeHideTimer.Stop();
            if (_player?.PlaybackSession.PlaybackState == MediaPlaybackState.Playing && !_isDraggingSeek)
                SetChromeVisible(false);
        };

        _hudTimer = new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(850) };
        _hudTimer.Tick += (_, _) =>
        {
            _hudTimer.Stop();
            HudBadge.Visibility = Visibility.Collapsed;
        };

        Closed += VideoPlayerWindow_Closed;
        RootGrid.Loaded += (_, _) => PlayPauseBtn.Focus(FocusState.Programmatic);
        RootGrid.SizeChanged += (_, _) => LayoutVideo();
        _ = StartStreamingAsync();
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

    private void StyleTitleBarButtons()
    {
        try
        {
            var tb = AppWindow.TitleBar;
            tb.ButtonForegroundColor = Microsoft.UI.Colors.White;
            tb.ButtonBackgroundColor = Microsoft.UI.Colors.Transparent;
            tb.ButtonHoverForegroundColor = Microsoft.UI.Colors.White;
            tb.ButtonHoverBackgroundColor = Windows.UI.Color.FromArgb(44, 255, 255, 255);
            tb.ButtonPressedForegroundColor = Microsoft.UI.Colors.White;
            tb.ButtonPressedBackgroundColor = Windows.UI.Color.FromArgb(72, 255, 255, 255);
            tb.ButtonInactiveForegroundColor = Windows.UI.Color.FromArgb(160, 255, 255, 255);
            tb.ButtonInactiveBackgroundColor = Microsoft.UI.Colors.Transparent;
        }
        catch { }
    }

    private async Task StartStreamingAsync()
    {
        try
        {
            if (_direct is not null) _streamUri = _direct;
            else
            {
                var client = _client ?? throw new InvalidOperationException("未连接站点");
                var full = await client.GetItemAsync(_item.Path);
                if (_closed) return;
                _streamUri = App.Coordinator.MediaStreamProxy.RegisterPlaybackUri(client, full);
            }
            if (_playbackSite.HasValue)
            {
                var saved = App.Coordinator.Database.ReadPlaybackProgress(_playbackSite.Value, _item.Path);
                if (saved is not null && saved.PositionSec>10 && (saved.DurationSec<=0 || saved.PositionSec<saved.DurationSec-15))
                    _resume=saved.PositionSec;
            }
            if (File.Exists(Path.Combine(AppContext.BaseDirectory,"libmpv-2.dll")))
            {
                try
                {
                    _mpv = new EmbeddedMpv(WinRT.Interop.WindowNative.GetWindowHandle(this), _streamUri,
                        _resume, VolumeSlider.Value, Subtitles());
                    _waitingSince = _lastMotion = Environment.TickCount64;
                    FooterHintText.Text="正在连接视频流…";
                    _progressTimer.Start();
                    return;
                }
                catch (Exception ex) { Debug.WriteLine(ex.Message); }
            }
            StartSystemPlayer();
        }
        catch (Exception ex) { ShowFailure(ex.Message); }
    }

    private IReadOnlyList<Uri> Subtitles() => _client is null ? [] :
        CinemaPlayerLauncher.CollectSiblingSubtitleUris(_client, _item, _siblings);

    private void ShowFailure(string reason)
    {
        if (_closed) return;
        BufferingRing.IsActive=false;
        BufferingPanel.Visibility=Visibility.Collapsed;
        ErrorText.Text=reason;
        ErrorCard.Visibility=Visibility.Visible;
        SetChromeVisible(true);
    }

    private void LayoutVideo()
    {
        if (_mpv is null || _closed || RootGrid.XamlRoot is null) return;
        var scale=RootGrid.XamlRoot.RasterizationScale;
        var top=(int)Math.Ceiling(TopChrome.ActualHeight*scale);
        var bottom=(int)Math.Floor((RootGrid.ActualHeight-BottomChrome.ActualHeight)*scale);
        var width=(int)Math.Floor(RootGrid.ActualWidth*scale);
        _mpv.Arrange(0,top,width,bottom-top,_mpv.State.Loaded && top>0 && bottom>top && width>0);
    }

    private void StartSystemPlayer()
    {
        if (_closed || _streamUri is null) return;
        try
        {
            FooterHintText.Text="系统兼容播放 · 空格暂停";
            _player = new MediaPlayer { AutoPlay=true, Volume=VolumeSlider.Value/100.0 };
            _player.MediaOpened += (_, _) => DispatcherQueue.TryEnqueue(() =>
            {
                if (_closed) return;
                if (_resume>0 && _player?.PlaybackSession.CanSeek==true)
                    _player.PlaybackSession.Position=TimeSpan.FromSeconds(_resume);
                BufferingRing.IsActive = false;
                BufferingPanel.Visibility = Visibility.Collapsed;
                ErrorCard.Visibility = Visibility.Collapsed;
                PlayPauseIcon.Glyph = "\uE769";
                _progressTimer.Start();
                ResetChromeAutoHide();
            });

            _player.MediaEnded += (_, _) => DispatcherQueue.TryEnqueue(() =>
            {
                if (_closed) return;
                PlayPauseIcon.Glyph = "\uE768";
                SetChromeVisible(true);
            });

            _player.MediaFailed += (_, args) => DispatcherQueue.TryEnqueue(() =>
            {
                if (_closed) return;
                // Never open a second playback window without a user action.
                BufferingRing.IsActive = false;
                BufferingPanel.Visibility = Visibility.Collapsed;
                ErrorText.Text = $"错误类型：{args.Error}。建议使用内置 mpv 播放器，原生支持 MKV / HEVC / HDR / 多音轨与外挂字幕。";
                ErrorCard.Visibility = Visibility.Visible;
                SetChromeVisible(true);
            });

            PlayerElement.SetMediaPlayer(_player);
            _player.Source=MediaSource.CreateFromUri(_streamUri);
        }
        catch (Exception ex)
        {
            if (_closed) return;
            BufferingRing.IsActive = false;
            BufferingPanel.Visibility = Visibility.Collapsed;
            ErrorText.Text = $"无法建立视频流：{ex.Message}";
            ErrorCard.Visibility = Visibility.Visible;
        }
    }

    private void ProgressTimer_Tick(object? sender, object e)
    {
        if (_closed) return;
        if (_mpv is not null)
        {
            var s=_mpv.State;
            long now=Environment.TickCount64;
            if (!s.Loaded || s.Paused || s.Ended || Math.Abs(s.Position-_lastPosition)>0.02)
                _lastMotion=now;
            _lastPosition=s.Position;
            if (s.Failure is not null || now-s.Heartbeat>12000 || (!s.Loaded && now-_waitingSince>30000)
                || now-_lastMotion>26000)
            {
                _progressTimer.Stop();
                if (s.Position>0) _resume=s.Position;
                _mpv.Dispose();
                _mpv=null;
                StartSystemPlayer();
                return;
            }
            LayoutVideo();
            if (!s.Loaded) return;
            BufferingRing.IsActive=false;
            BufferingPanel.Visibility=Visibility.Collapsed;
            PlayPauseIcon.Glyph=s.Paused||s.Ended?"\uE768":"\uE769";
            FooterHintText.Text=s.Buffering?"正在缓冲…":s.Ended?"播放结束":s.Paused?"已暂停":"内嵌 mpv · 空格暂停 · F 全屏";
            if (!_isDraggingSeek && now>=_ignoreProgressUntil && s.Duration>0)
            {
                _updatingSlider=true;
                try
                {
                    SeekSlider.Maximum=s.Duration;
                    SeekSlider.Value=Math.Clamp(s.Position,0,s.Duration);
                    PositionText.Text=FormatClock(TimeSpan.FromSeconds(s.Position));
                    DurationText.Text=FormatClock(TimeSpan.FromSeconds(s.Duration));
                }
                finally { _updatingSlider=false; }
            }
            return;
        }
        if (_player is null) return;
        var session = _player.PlaybackSession;
        var duration = session.NaturalDuration;
        var pos = session.Position;

        var isPlaying = session.PlaybackState == MediaPlaybackState.Playing;
        PlayPauseIcon.Glyph = isPlaying ? "\uE769" : "\uE768";

        if (duration.TotalSeconds > 0 && !_isDraggingSeek)
        {
            _updatingSlider = true;
            try
            {
                SeekSlider.Maximum = duration.TotalSeconds;
                SeekSlider.Value = Math.Clamp(pos.TotalSeconds, 0, duration.TotalSeconds);
            }
            finally
            {
                _updatingSlider = false;
            }
            PositionText.Text = FormatClock(pos);
            DurationText.Text = FormatClock(duration);
        }
    }

    private void SeekSlider_ValueChanged(object sender, RangeBaseValueChangedEventArgs e)
    {
        if (_updatingSlider || (_player is null && _mpv is null)) return;
        PositionText.Text = FormatClock(TimeSpan.FromSeconds(e.NewValue));
        if (!_isDraggingSeek) SeekTo(e.NewValue);
    }

    private void SeekTo(double seconds)
    {
        _ignoreProgressUntil=Environment.TickCount64+440;
        if (_mpv is not null) _mpv.Seek(seconds);
        else if (_player?.PlaybackSession.CanSeek==true)
            _player.PlaybackSession.Position=TimeSpan.FromSeconds(seconds);
    }

    private void CommitSeek()
    {
        if (!_isDraggingSeek) return;
        _isDraggingSeek = false;
        SeekTo(SeekSlider.Value);
        ResetChromeAutoHide();
    }

    private void PlayPause_Click(object sender, RoutedEventArgs e) => TogglePlayPause();
    private void VideoHitArea_Tapped(object sender, TappedRoutedEventArgs e) => TogglePlayPause();
    private void VideoHitArea_DoubleTapped(object sender, DoubleTappedRoutedEventArgs e) => ToggleFullscreen();

    private void TogglePlayPause()
    {
        if (_mpv is not null)
        {
            if (_mpv.State.Ended) { _mpv.Seek(0); _mpv.Command("set","pause","no"); }
            else _mpv.Command("cycle","pause");
            return;
        }
        if (_player is null) return;
        if (_player.PlaybackSession.PlaybackState == MediaPlaybackState.Playing)
        {
            _player.Pause();
            PlayPauseIcon.Glyph = "\uE768";
            ShowHud("\uE769", "已暂停");
            SetChromeVisible(true);
        }
        else
        {
            _player.Play();
            PlayPauseIcon.Glyph = "\uE769";
            ShowHud("\uE768", "继续播放");
            ResetChromeAutoHide();
        }
    }

    private void SkipBack_Click(object sender, RoutedEventArgs e) => SeekRelative(-10);
    private void SkipForward_Click(object sender, RoutedEventArgs e) => SeekRelative(10);

    private void SeekRelative(double deltaSeconds)
    {
        if (_mpv is not null)
        {
            var s=_mpv.State;
            if (s.Duration>0) SeekTo(Math.Clamp(s.Position+deltaSeconds,0,s.Duration));
            return;
        }
        if (_player is null) return;
        var session = _player.PlaybackSession;
        var max = session.NaturalDuration.TotalSeconds;
        var target = Math.Clamp(session.Position.TotalSeconds + deltaSeconds, 0, max > 0 ? max : double.MaxValue);
        session.Position = TimeSpan.FromSeconds(target);
        ShowHud(deltaSeconds < 0 ? "\uED3C" : "\uED3D", deltaSeconds < 0 ? $"{deltaSeconds:0} 秒" : $"+{deltaSeconds:0} 秒");
        ResetChromeAutoHide();
    }

    private void Mute_Click(object sender, RoutedEventArgs e)
    {
        if (_mpv is not null)
        {
            _muted=!_muted;
            _mpv.Command("set","mute",_muted?"yes":"no");
            UpdateVolumeIcon();
            return;
        }
        if (_player is null) return;
        _player.IsMuted = !_player.IsMuted;
        UpdateVolumeIcon();
        ShowHud(_player.IsMuted ? "\uE74F" : "\uE767", _player.IsMuted ? "已静音" : $"音量 {(int)VolumeSlider.Value}%");
    }

    private void VolumeSlider_ValueChanged(object sender, RangeBaseValueChangedEventArgs e)
    {
        if (_mpv is not null)
        {
            _mpv.Command("set","volume",e.NewValue.ToString(CultureInfo.InvariantCulture));
            if (_muted && e.NewValue>0) { _muted=false; _mpv.Command("set","mute","no"); }
            UpdateVolumeIcon();
            return;
        }
        if (_player is null) return;
        _player.Volume = Math.Clamp(e.NewValue / 100.0, 0, 1);
        if (e.NewValue > 0 && _player.IsMuted) _player.IsMuted = false;
        UpdateVolumeIcon();
    }

    private void UpdateVolumeIcon()
    {
        if ((_mpv is not null ? _muted : _player?.IsMuted != false) || VolumeSlider.Value <= 0)
            VolumeIcon.Glyph = "\uE74F";
        else if (VolumeSlider.Value < 40)
            VolumeIcon.Glyph = "\uE993";
        else
            VolumeIcon.Glyph = "\uE767";
    }

    private void Speed_Click(object sender, RoutedEventArgs e)
    {
        if ((_player is null && _mpv is null) || sender is not MenuFlyoutItem { Tag: string raw }) return;
        if (double.TryParse(raw, CultureInfo.InvariantCulture, out var rate))
        {
            if (_mpv is not null) _mpv.Command("set","speed",raw);
            else if (_player is not null) _player.PlaybackSession.PlaybackRate = rate;
            SpeedBtn.Content = $"{rate:0.##}x";
            ShowHud("\uEC4A", $"倍速 {rate:0.##}x");
        }
    }

    private void ToggleStretch_Click(object sender, RoutedEventArgs e)
    {
        PlayerElement.Stretch = PlayerElement.Stretch == Stretch.Uniform
            ? Stretch.UniformToFill
            : Stretch.Uniform;
        _mpv?.Command("set","panscan",PlayerElement.Stretch == Stretch.Uniform ? "0" : "1");
        ShowHud("\uE799", PlayerElement.Stretch == Stretch.Uniform ? "画面：适应窗口" : "画面：铺满裁剪");
    }

    private void ToggleFullscreen_Click(object sender, RoutedEventArgs e) => ToggleFullscreen();

    private void ToggleFullscreen()
    {
        _isFullscreen = !_isFullscreen;
        AppWindow.SetPresenter(_isFullscreen ? AppWindowPresenterKind.FullScreen : AppWindowPresenterKind.Overlapped);
        FullscreenIcon.Glyph = _isFullscreen ? "\uE73F" : "\uE740";
        TopActions.Margin = _isFullscreen ? new Thickness(12, 12, 20, 0) : new Thickness(12, 12, 152, 0);
        ResetChromeAutoHide();
    }

    private void SwitchToMpv_Click(object sender, RoutedEventArgs e)
    {
        if (_streamUri is null) return;
        var subs = Subtitles();
        if (CinemaPlayerLauncher.TryLaunchMpv(_streamUri, _item.Name, subs))
        {
            Close();
        }
        else
        {
            App.Coordinator.PostError("未找到随包内置的 mpv 播放器，请使用正式发布版安装包或外部播放器。");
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
    }

    private void RootGrid_PointerMoved(object sender, PointerRoutedEventArgs e)
    {
        SetChromeVisible(true);
        ResetChromeAutoHide();
    }

    private void RootGrid_KeyDown(object sender, KeyRoutedEventArgs e)
    {
        switch (e.Key)
        {
            case VirtualKey.Space:
                TogglePlayPause();
                e.Handled = true;
                break;
            case VirtualKey.Left:
                SeekRelative(-10);
                e.Handled = true;
                break;
            case VirtualKey.Right:
                SeekRelative(10);
                e.Handled = true;
                break;
            case VirtualKey.Up:
                VolumeSlider.Value = Math.Min(100, VolumeSlider.Value + 5);
                ShowHud("\uE767", $"音量 {(int)VolumeSlider.Value}%");
                e.Handled = true;
                break;
            case VirtualKey.Down:
                VolumeSlider.Value = Math.Max(0, VolumeSlider.Value - 5);
                ShowHud("\uE767", $"音量 {(int)VolumeSlider.Value}%");
                e.Handled = true;
                break;
            case VirtualKey.M:
                Mute_Click(sender, e);
                e.Handled = true;
                break;
            case VirtualKey.F:
            case VirtualKey.F11:
                ToggleFullscreen();
                e.Handled = true;
                break;
            case VirtualKey.Escape:
                if (_isFullscreen) ToggleFullscreen();
                else Close();
                e.Handled = true;
                break;
        }
    }

    private void SetChromeVisible(bool visible)
    {
        var v = visible || _mpv is not null ? Visibility.Visible : Visibility.Collapsed;
        TopChrome.Visibility = v;
        BottomChrome.Visibility = v;
    }

    private void ResetChromeAutoHide()
    {
        _chromeHideTimer.Stop();
        _chromeHideTimer.Start();
    }

    private void ShowHud(string glyph, string text)
    {
        HudIcon.Glyph = glyph;
        HudText.Text = text;
        HudBadge.Visibility = Visibility.Visible;
        _hudTimer.Stop();
        _hudTimer.Start();
    }

    private static string FormatClock(TimeSpan t)
    {
        if (t < TimeSpan.Zero) t = TimeSpan.Zero;
        return t.TotalHours >= 1
            ? $"{(int)t.TotalHours:D2}:{t.Minutes:D2}:{t.Seconds:D2}"
            : $"{t.Minutes:D2}:{t.Seconds:D2}";
    }

    private void VideoPlayerWindow_Closed(object sender, WindowEventArgs args)
    {
        _closed = true;
        _progressTimer.Stop();
        _chromeHideTimer.Stop();
        _hudTimer.Stop();
        try
        {
            var siteId = _playbackSite;
            if (siteId.HasValue && (_player is not null || _mpv is not null))
            {
                var pos = _mpv?.State.Position ?? _player!.PlaybackSession.Position.TotalSeconds;
                var dur = _mpv?.State.Duration ?? _player!.PlaybackSession.NaturalDuration.TotalSeconds;
                if (pos > 3 && double.IsFinite(pos))
                {
                    var safeDur = double.IsFinite(dur) ? dur : 0;
                    App.Coordinator.Database.UpsertPlaybackProgress(new OpenListDrive.Core.Storage.MetadataDatabase.PlaybackProgressRow(
                        SiteId: siteId.Value,
                        RemotePath: _item.Path,
                        Kind: "video",
                        PositionSec: pos,
                        DurationSec: safeDur,
                        CfiOrPage: "",
                        BookmarksJson: "[]",
                        SubtitlePref: "",
                        AudioPref: "",
                        UpdatedAt: DateTimeOffset.UtcNow.ToUnixTimeSeconds()));
                    _ = App.Coordinator.GlassEngine.PostVideoProgressAsync(siteId.Value.ToString(), _item.Path, pos, safeDur);
                }
            }
            _player?.Pause();
            PlayerElement.SetMediaPlayer(null);
            _player?.Dispose();
            _player = null;
        }
        catch { }
        _mpv?.Dispose();
        _mpv=null;
        try { PlaybackClosed?.Invoke(); } catch { }
    }
}
