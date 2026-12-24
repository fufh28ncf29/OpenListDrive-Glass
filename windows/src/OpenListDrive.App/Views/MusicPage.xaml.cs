using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using OpenListDrive.App.Services;
using OpenListDrive.App.State;
using OpenListDrive.App.Views.Dialogs;
using OpenListDrive.Core.Media;
using OpenListDrive.Core.Models;
using OpenListDrive.Core.Paths;
using OpenListDrive.Core.Storage;

namespace OpenListDrive.App.Views;

public sealed record MusicSongRowVm(RemoteFileItem File, string Title, string Artist, string Album, string FolderName, int? TrackNumber)
{
    public string SizeDisplay => UiHelpers.FormatBytes(File.Size);
}

public sealed record MusicGroupVm(string Name, string FilterKind, List<MusicSongRowVm> Songs)
{
    public string CountText => $"{Songs.Count} 首歌曲";
}

public sealed class LyricRow(RichLyricLine rich) : System.ComponentModel.INotifyPropertyChanged
{
    public RichLyricLine Rich { get; } = rich;
    public string Text => rich.Text;
    public string Translation => rich.Translation ?? "";
    public long TimeMs => rich.TimeMs;
    public Visibility TranslationVisibility => string.IsNullOrWhiteSpace(rich.Translation) ? Visibility.Collapsed : Visibility.Visible;

    private bool _active;
    private int _spokenChars;
    public double Opacity => _active ? 1.0 : 0.48;
    public double Size => _active ? 29.0 : 19.0;
    public string SpokenText => _active ? (rich.HasKaraoke ? Text[..Math.Clamp(_spokenChars, 0, Text.Length)] : Text) : Text;
    public string RemainingText => _active && rich.HasKaraoke ? Text[Math.Clamp(_spokenChars, 0, Text.Length)..] : "";

    public event System.ComponentModel.PropertyChangedEventHandler? PropertyChanged;

    public void Activate(bool value)
    {
        if (_active == value) return;
        _active = value;
        if (!value) _spokenChars = 0;
        PropertyChanged?.Invoke(this, new(nameof(Size)));
        PropertyChanged?.Invoke(this, new(nameof(Opacity)));
        PropertyChanged?.Invoke(this, new(nameof(SpokenText)));
        PropertyChanged?.Invoke(this, new(nameof(RemainingText)));
    }

    public void UpdateKaraoke(long positionMs)
    {
        if (!_active || !rich.HasKaraoke) return;
        int next = rich.GetHighlightedCharCount(positionMs);
        if (next == _spokenChars) return;
        _spokenChars = next;
        PropertyChanged?.Invoke(this, new(nameof(SpokenText)));
        PropertyChanged?.Invoke(this, new(nameof(RemainingText)));
    }
}

public sealed partial class MusicPage : Page
{
    private readonly AppCoordinator _coordinator = App.Coordinator;
    private readonly AudioPlaybackService _audio = AudioPlaybackService.Shared;
    private List<MusicSongRowVm> _allSongs = new();
    private string _activeTab = "immersive";
    private readonly OpenListDrive.Core.Media.LyricScrollMotion _motion = new();
    private ScrollViewer? _scroll;
    private long _lastFrame;
    private object? _lastLyrics;
    private LyricRow[] _rows = [];
    private int _lastActiveLyricIdx = -2;
    private byte[]? _lastCoverBytes;
    private DispatcherTimer? _progressTimer;
    private bool _updatingSlider;
    private bool _fullscreenStage;
    private double _fluidPhase;
    private bool _fluidRunning;
    private long _lastFluidTick;

    public MusicPage()
    {
        InitializeComponent();
        LyricsList.AddHandler(UIElement.PointerWheelChangedEvent,
            new Microsoft.UI.Xaml.Input.PointerEventHandler((_, _) => StopMotion()), true);
        LyricsList.AddHandler(UIElement.PointerPressedEvent,
            new Microsoft.UI.Xaml.Input.PointerEventHandler((_, _) => StopMotion()), true);
        Loaded += (_, _) =>
        {
            LrclibToggle.IsChecked = _audio.LrclibAutoFetchEnabled;
            _audio.StateChanged += OnAudioStateChanged;
            _progressTimer = new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(55) };
            _progressTimer.Tick += (_, _) => SyncTimelineClock();
            _progressTimer.Start();
            StartFluidAnimation();
            _ = LoadMusicIndexAsync();
            SyncNowPlayingUi();
        };
        Unloaded += (_, _) =>
        {
            StopMotion();
            StopFluidAnimation();
            _scroll = null;
            _audio.StateChanged -= OnAudioStateChanged;
            _progressTimer?.Stop();
            _progressTimer = null;
        };
    }

    private void StartFluidAnimation()
    {
        if (_fluidRunning) return;
        _fluidRunning = true;
        _lastFluidTick = System.Diagnostics.Stopwatch.GetTimestamp();
        CompositionTarget.Rendering += RenderFluidBackdrop;
    }

    private void StopFluidAnimation()
    {
        if (!_fluidRunning) return;
        _fluidRunning = false;
        CompositionTarget.Rendering -= RenderFluidBackdrop;
    }

    private void RenderFluidBackdrop(object? sender, object args)
    {
        if (!IsLoaded || ImmersiveStage.Visibility != Visibility.Visible || FluidMeshCanvas is null) return;
        var now = System.Diagnostics.Stopwatch.GetTimestamp();
        double dt = Math.Min(0.05, System.Diagnostics.Stopwatch.GetElapsedTime(_lastFluidTick, now).TotalSeconds);
        _lastFluidTick = now;
        _fluidPhase += dt * (_audio.IsPlaying ? 0.52 : 0.14);

        double w = Math.Max(400, ImmersiveStage.ActualWidth);
        double h = Math.Max(320, ImmersiveStage.ActualHeight);
        Canvas.SetLeft(FluidOrb1, w * (0.16 + 0.18 * Math.Sin(_fluidPhase * 0.71)) - 270);
        Canvas.SetTop(FluidOrb1, h * (0.24 + 0.18 * Math.Cos(_fluidPhase * 0.53)) - 270);

        Canvas.SetLeft(FluidOrb2, w * (0.76 + 0.16 * Math.Cos(_fluidPhase * 0.61 + 1.4)) - 240);
        Canvas.SetTop(FluidOrb2, h * (0.28 + 0.20 * Math.Sin(_fluidPhase * 0.49 + 0.8)) - 240);

        Canvas.SetLeft(FluidOrb3, w * (0.58 + 0.22 * Math.Sin(_fluidPhase * 0.43 + 2.6)) - 260);
        Canvas.SetTop(FluidOrb3, h * (0.76 + 0.15 * Math.Cos(_fluidPhase * 0.67 + 2.1)) - 260);

        Canvas.SetLeft(FluidOrb4, w * (0.24 + 0.16 * Math.Cos(_fluidPhase * 0.57 + 4.0)) - 220);
        Canvas.SetTop(FluidOrb4, h * (0.74 + 0.16 * Math.Sin(_fluidPhase * 0.41 + 3.1)) - 220);
    }

    private void ApplyFluidColors(Windows.UI.Color c1, Windows.UI.Color c2, Windows.UI.Color c3, Windows.UI.Color c4)
    {
        if (Orb1Core is null) return;
        Orb1Core.Color = c1;
        Orb2Core.Color = c2;
        Orb3Core.Color = c3;
        Orb4Core.Color = c4;
    }

    private async Task UpdateFluidPaletteFromCoverAsync(byte[] coverBytes)
    {
        try
        {
            using var ras = new Windows.Storage.Streams.InMemoryRandomAccessStream();
            using (var writer = new Windows.Storage.Streams.DataWriter(ras.GetOutputStreamAt(0)))
            {
                writer.WriteBytes(coverBytes);
                await writer.StoreAsync();
                writer.DetachStream();
            }
            ras.Seek(0);
            var decoder = await Windows.Graphics.Imaging.BitmapDecoder.CreateAsync(ras);
            var transform = new Windows.Graphics.Imaging.BitmapTransform { ScaledWidth = 16, ScaledHeight = 16 };
            var px = (await decoder.GetPixelDataAsync(
                Windows.Graphics.Imaging.BitmapPixelFormat.Bgra8,
                Windows.Graphics.Imaging.BitmapAlphaMode.Premultiplied,
                transform,
                Windows.Graphics.Imaging.ExifOrientationMode.RespectExifOrientation,
                Windows.Graphics.Imaging.ColorManagementMode.ColorManageToSRgb)).DetachPixelData();

            // Sample 4 quadrant averages matching BetterLyrics FluidBackgroundRenderer c1..c4
            Windows.UI.Color SampleQuadrant(int qx, int qy, byte alpha)
            {
                long r = 0, g = 0, b = 0, count = 0;
                for (int y = qy * 8; y < (qy + 1) * 8; y++)
                {
                    for (int x = qx * 8; x < (qx + 1) * 8; x++)
                    {
                        int off = (y * 16 + x) * 4;
                        if (off + 2 >= px.Length) continue;
                        b += px[off]; g += px[off + 1]; r += px[off + 2]; count++;
                    }
                }
                if (count == 0) return Windows.UI.Color.FromArgb(alpha, 76, 154, 255);
                byte rr = (byte)Math.Clamp(r / count + 26, 35, 245);
                byte gg = (byte)Math.Clamp(g / count + 22, 35, 245);
                byte bb = (byte)Math.Clamp(b / count + 26, 35, 245);
                return Windows.UI.Color.FromArgb(alpha, rr, gg, bb);
            }

            var c1 = SampleQuadrant(0, 0, 180);
            var c2 = SampleQuadrant(1, 0, 165);
            var c3 = SampleQuadrant(1, 1, 155);
            var c4 = SampleQuadrant(0, 1, 140);
            DispatcherQueue.TryEnqueue(() => ApplyFluidColors(c1, c2, c3, c4));
        }
        catch { }
    }

    private void ToggleFullscreenStage_Click(object sender, RoutedEventArgs e)
    {
        _fullscreenStage = !_fullscreenStage;
        MusicHeaderRow.Visibility = _fullscreenStage ? Visibility.Collapsed : Visibility.Visible;
        MusicFilterRow.Visibility = _fullscreenStage ? Visibility.Collapsed : Visibility.Visible;
        MusicRootGrid.Padding = _fullscreenStage ? new Thickness(8, 8, 8, 86) : new Thickness(22, 16, 22, 102);
        FullscreenStageIcon.Glyph = _fullscreenStage ? "\uE73F" : "\uE740";
        FullscreenStageLabel.Text = _fullscreenStage ? "退出沉浸" : "全屏沉浸";
    }

    private void SyncTimelineClock()
    {
        if (!_audio.HasActiveTrack) return;
        var pos = _audio.Position;
        var dur = _audio.Duration;
        ElapsedTimeText.Text = $"{(int)pos.TotalMinutes:D2}:{pos.Seconds:D2}";
        TotalTimeText.Text = $"{(int)dur.TotalMinutes:D2}:{dur.Seconds:D2}";
        if (dur.TotalSeconds > 0.5)
        {
            _updatingSlider = true;
            TrackProgressSlider.Maximum = dur.TotalSeconds;
            TrackProgressSlider.Value = Math.Clamp(pos.TotalSeconds, 0, dur.TotalSeconds);
            _updatingSlider = false;
        }
        int activeIdx = _audio.ActiveLyricIndex;
        if (activeIdx != _lastActiveLyricIdx)
            SyncNowPlayingUi();
        else if (activeIdx >= 0 && activeIdx < _rows.Length)
            _rows[activeIdx].UpdateKaraoke((long)pos.TotalMilliseconds);
    }

    private void ShowAllMusicToggle_Click(object sender, RoutedEventArgs e) => _ = LoadMusicIndexAsync();

    private void EnableShowAllMusic_Click(object sender, RoutedEventArgs e)
    {
        MusicShowAllToggle.IsChecked = true;
        _ = LoadMusicIndexAsync();
    }

    private async Task LoadMusicIndexAsync()
    {
        var site = _coordinator.SelectedSite;
        if (site is null) return;
        bool includeAllIndexed = MusicShowAllToggle.IsChecked == true;

        try
        {
            var (scopes, songs) = await Task.Run(() =>
            {
                var db = _coordinator.Database;
                var audioExts = new[] { "mp3", "flac", "wav", "aac", "m4a", "ogg", "opus", "wma", "aiff", "alac" };
                var scList = db.ListLibraryScopes("music").Where(s => s.SiteId == site.Id).ToList();
                if (scList.Count == 0 && !includeAllIndexed)
                    return (scList, new List<MusicSongRowVm>());

                var tags = db.ReadAssetTags(site.Id, "music");
                var files = db.ReadCenterFiles(site.Id, scList.Select(sc => sc.RootPath), audioExts, includeAllIndexed);
                var list = files.Select(f =>
                {
                    tags.TryGetValue(f.Path, out var tag);
                    var stem = Path.GetFileNameWithoutExtension(f.Name);
                    var guessedParts = stem.Split(" - ", 2, StringSplitOptions.TrimEntries);
                    var title = !string.IsNullOrWhiteSpace(tag?.Title) ? tag.Title : (guessedParts.Length == 2 ? guessedParts[1] : stem);
                    var artist = !string.IsNullOrWhiteSpace(tag?.Artist) ? tag.Artist : (guessedParts.Length == 2 ? guessedParts[0] : "未知歌手");
                    var album = !string.IsNullOrWhiteSpace(tag?.Album) ? tag.Album : (OpenListPath.Parent(f.Path).TrimEnd('/').Split('/').LastOrDefault() ?? "默认专辑");
                    var folder = OpenListPath.Parent(f.Path);
                    return new MusicSongRowVm(f, title, artist, album, folder, tag?.TrackNum);
                }).ToList();
                return (scList, list);
            });

            _allSongs = songs;
            MusicCountBadge.Text = $"{_allSongs.Count} 首歌曲";

            bool showEmpty = scopes.Count == 0 && !includeAllIndexed && !_audio.HasActiveTrack;
            MusicEmptyPanel.Visibility = showEmpty ? Visibility.Visible : Visibility.Collapsed;
            if (showEmpty)
            {
                ImmersiveStage.Visibility = Visibility.Collapsed;
                SongsPanel.Visibility = Visibility.Collapsed;
                GroupsPanel.Visibility = Visibility.Collapsed;
                return;
            }

            if (!_audio.HasActiveTrack && _allSongs.Count > 0 && _activeTab == "immersive")
                SwitchTab("songs");
            else
                SwitchTab(_activeTab);
        }
        catch (Exception ex)
        {
            _coordinator.PostError($"加载音乐中心失败：{ex.Message}");
        }
    }

    private async void ManageMusicScopes_Click(object sender, RoutedEventArgs e)
    {
        var site = _coordinator.SelectedSite;
        if (site is null) return;
        var scopes = _coordinator.Database.ListLibraryScopes("music").Where(s => s.SiteId == site.Id).ToList();
        var p = new StackPanel { Spacing = 8, MinWidth = 420 };
        if (scopes.Count == 0) p.Children.Add(new TextBlock { Text = "尚未添加任何音乐目录。", Opacity = 0.72 });
        foreach (var sc in scopes)
        {
            var row = new Grid();
            row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
            row.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
            row.Children.Add(new TextBlock { Text = $"{sc.Label}（{sc.RootPath}）", VerticalAlignment = VerticalAlignment.Center, TextTrimming = TextTrimming.CharacterEllipsis });
            var rm = new Button { Content = "移除" };
            Grid.SetColumn(rm, 1);
            var id = sc.ScopeId;
            rm.Click += (_, _) => { _coordinator.Database.DeleteLibraryScope(id); rm.IsEnabled = false; rm.Content = "已移除"; };
            row.Children.Add(rm);
            p.Children.Add(row);
        }
        var dlg = new ContentDialog { Title = "管理音乐中心目录", Content = p, CloseButtonText = "完成", XamlRoot = XamlRoot };
        await dlg.ShowAsync();
        await LoadMusicIndexAsync();
    }

    private void MusicTab_Click(object sender, RoutedEventArgs e)
        => SwitchTab((sender as FrameworkElement)?.Tag as string ?? "songs");

    private void SwitchTab(string tab)
    {
        _activeTab = tab;
        if (MusicEmptyPanel.Visibility == Visibility.Visible && !_audio.HasActiveTrack && _allSongs.Count == 0)
            return;
        MusicEmptyPanel.Visibility = Visibility.Collapsed;
        ImmersiveStage.Visibility = tab == "immersive" ? Visibility.Visible : Visibility.Collapsed;
        SongsPanel.Visibility = tab == "songs" ? Visibility.Visible : Visibility.Collapsed;
        GroupsPanel.Visibility = tab is "albums" or "artists" or "folders" ? Visibility.Visible : Visibility.Collapsed;
        RefreshCurrentView();
    }

    private void MusicSearchBox_TextChanged(object sender, TextChangedEventArgs e) => RefreshCurrentView();

    private void RefreshCurrentView()
    {
        var q = MusicSearchBox.Text.Trim();
        var filtered = string.IsNullOrWhiteSpace(q)
            ? _allSongs
            : _allSongs.Where(s =>
                s.Title.Contains(q, StringComparison.OrdinalIgnoreCase) ||
                s.Artist.Contains(q, StringComparison.OrdinalIgnoreCase) ||
                s.Album.Contains(q, StringComparison.OrdinalIgnoreCase)).ToList();

        if (_activeTab == "songs")
        {
            SongsList.ItemsSource = filtered;
        }
        else if (_activeTab == "albums")
        {
            MusicGroupsGrid.ItemsSource = filtered
                .GroupBy(s => (s.Album, s.FolderName))
                .Select(g => new MusicGroupVm(g.Key.Album, "album",
                    g.OrderBy(song => song.TrackNumber ?? int.MaxValue)
                     .ThenBy(song => song.File.Name, MetadataDatabase.LibraryOrder).ToList()))
                .OrderBy(g => g.Name, MetadataDatabase.LibraryOrder).ToList();
        }
        else if (_activeTab == "artists")
        {
            MusicGroupsGrid.ItemsSource = filtered.GroupBy(s => s.Artist).Select(g => new MusicGroupVm(g.Key, "artist", g.ToList())).OrderByDescending(g => g.Songs.Count).ToList();
        }
        else if (_activeTab == "folders")
        {
            MusicGroupsGrid.ItemsSource = filtered.GroupBy(s => s.FolderName).Select(g => new MusicGroupVm(g.Key, "folder", g.ToList())).OrderBy(g => g.Name, MetadataDatabase.LibraryOrder).ToList();
        }
    }

    private void SongItem_Click(object sender, ItemClickEventArgs e)
    {
        if (e.ClickedItem is not MusicSongRowVm song) return;
        var site = _coordinator.SelectedSite;
        var client = site is null ? null : _coordinator.GetClient(site.Id);
        if (client is null) return;

        var visible = (SongsList.ItemsSource as IEnumerable<MusicSongRowVm>)?.Select(s => s.File).ToList() ?? _allSongs.Select(s => s.File).ToList();
        _audio.PlayFromFolder(site!.Id, client, visible, song.File);
        SwitchTab("immersive");
        SyncNowPlayingUi();
    }

    private void MusicGroup_Click(object sender, ItemClickEventArgs e)
    {
        if (e.ClickedItem is not MusicGroupVm group) return;
        SongsList.ItemsSource = group.Songs;
        _activeTab = "songs";
        ImmersiveStage.Visibility = Visibility.Collapsed;
        GroupsPanel.Visibility = Visibility.Collapsed;
        SongsPanel.Visibility = Visibility.Visible;
    }

    private void OnAudioStateChanged() => DispatcherQueue.TryEnqueue(SyncNowPlayingUi);

    private async void SyncNowPlayingUi()
    {
        var track = _audio.CurrentTrack;
        if (track is null) return;
        NowPlayingTitle.Text = track.DisplayTitle;
        var sub = string.Join(" · ", new[] { _audio.CurrentArtist, _audio.CurrentAlbum }.Where(s => !string.IsNullOrWhiteSpace(s)));
        NowPlayingArtistAlbum.Text = string.IsNullOrWhiteSpace(sub) ? track.FolderSubtitle : sub;
        NowPlayingLyricSource.Text = _audio.LyricSourceLabel;
        CenterPlayIcon.Glyph = _audio.IsPlaying ? "\uE769" : "\uE768";

        if (!ReferenceEquals(_lastCoverBytes, _audio.CurrentEmbeddedCoverBytes))
        {
            _lastCoverBytes = _audio.CurrentEmbeddedCoverBytes;
            if (_lastCoverBytes is { Length: > 0 })
            {
                try
                {
                    var bmp = await UiHelpers.CreateBitmapFromBytesAsync(_lastCoverBytes, decodePixelWidth: 512);
                    NowPlayingCover.Source = bmp;
                    LuminousBackdrop.Source = bmp;
                    _ = UpdateFluidPaletteFromCoverAsync(_lastCoverBytes);
                }
                catch { }
            }
            else
            {
                NowPlayingCover.Source = null;
                LuminousBackdrop.Source = null;
                ApplyFluidColors(
                    Windows.UI.Color.FromArgb(170, 59, 130, 246),
                    Windows.UI.Color.FromArgb(153, 139, 92, 246),
                    Windows.UI.Color.FromArgb(136, 236, 72, 153),
                    Windows.UI.Color.FromArgb(119, 6, 182, 212));
            }
        }

        var lyrics = _audio.RichLyrics;
        var activeIdx = _audio.ActiveLyricIndex;
        if (!ReferenceEquals(lyrics, _lastLyrics))
        {
            StopMotion();
            _lastLyrics = lyrics;
            _rows = lyrics.Select(l => new LyricRow(l)).ToArray();
            LyricsList.ItemsSource = _rows;
            LyricsEmpty.Visibility = _rows.Length == 0 ? Visibility.Visible : Visibility.Collapsed;
            _lastActiveLyricIdx = -2;
        }
        if (activeIdx == _lastActiveLyricIdx) return;
        if (_lastActiveLyricIdx >= 0 && _lastActiveLyricIdx < _rows.Length)
            _rows[_lastActiveLyricIdx].Activate(false);
        _lastActiveLyricIdx = activeIdx;
        if (activeIdx < 0 || activeIdx >= _rows.Length) return;
        var current = _rows[activeIdx];
        current.Activate(true);
        current.UpdateKaraoke((long)_audio.Position.TotalMilliseconds);
        if (LyricsList.ContainerFromItem(current) is null)
        {
            StopMotion();
            LyricsList.ScrollIntoView(current);
        }
        DispatcherQueue.TryEnqueue(() =>
        {
            if (activeIdx == _lastActiveLyricIdx && ReferenceEquals(lyrics, _lastLyrics)
                && LyricsList.ContainerFromItem(current) is FrameworkElement row)
                FollowLine(row);
        });
    }

    private static ScrollViewer? FindScrollViewer(DependencyObject root)
    {
        for (int i = 0; i < VisualTreeHelper.GetChildrenCount(root); i++)
        {
            var child = VisualTreeHelper.GetChild(root, i);
            if (child is ScrollViewer v) return v;
            if (FindScrollViewer(child) is { } nested) return nested;
        }
        return null;
    }

    private void FollowLine(FrameworkElement row)
    {
        if (!IsLoaded || !row.IsLoaded || LyricsList.ActualHeight <= 0) return;
        _scroll ??= FindScrollViewer(LyricsList);
        if (_scroll is null || _scroll.ScrollableHeight <= 0) return;
        var y = row.TransformToVisual(_scroll).TransformPoint(new Windows.Foundation.Point(0, 0)).Y;
        var target = Math.Clamp(_scroll.VerticalOffset + y - (_scroll.ViewportHeight - row.ActualHeight) * 0.42,
            0, _scroll.ScrollableHeight);
        if (!new Windows.UI.ViewManagement.UISettings().AnimationsEnabled)
        {
            StopMotion();
            _scroll.ChangeView(null, target, null, true);
            return;
        }
        if (!_motion.IsTransitioning)
        {
            _lastFrame = System.Diagnostics.Stopwatch.GetTimestamp();
            CompositionTarget.Rendering += RenderMotion;
        }
        _motion.Move(_scroll.VerticalOffset, target);
    }

    private void RenderMotion(object? sender, object args)
    {
        if (!IsLoaded || _scroll is null || !_scroll.IsLoaded || ImmersiveStage.Visibility != Visibility.Visible)
        {
            StopMotion();
            return;
        }
        var now = System.Diagnostics.Stopwatch.GetTimestamp();
        _motion.Update(System.Diagnostics.Stopwatch.GetElapsedTime(_lastFrame, now).TotalSeconds);
        _lastFrame = now;
        _scroll.ChangeView(null, Math.Clamp(_motion.Value, 0, _scroll.ScrollableHeight), null, true);
        if (!_motion.IsTransitioning) StopMotion();
    }

    private void StopMotion()
    {
        CompositionTarget.Rendering -= RenderMotion;
        _motion.Stop();
    }

    private void Lyric_Click(object sender, ItemClickEventArgs e)
    {
        if (e.ClickedItem is LyricRow row) _audio.Seek(TimeSpan.FromMilliseconds(row.TimeMs));
    }

    private void TrackProgressSlider_ValueChanged(object sender, Microsoft.UI.Xaml.Controls.Primitives.RangeBaseValueChangedEventArgs e)
    {
        if (!_updatingSlider && _audio.HasActiveTrack)
            _audio.Seek(TimeSpan.FromSeconds(e.NewValue));
    }

    private void Shuffle_Click(object sender, RoutedEventArgs e)
    {
        _audio.ToggleShuffle();
        ShuffleBtn.Background = new SolidColorBrush(_audio.IsShuffle ? Windows.UI.Color.FromArgb(120, 76, 154, 255) : Windows.UI.Color.FromArgb(28, 255, 255, 255));
    }

    private void Repeat_Click(object sender, RoutedEventArgs e)
    {
        _audio.CycleRepeatMode();
        RepeatIcon.Glyph = _audio.RepeatMode == AudioRepeatMode.One ? "\uE8ED" : "\uE8EE";
        RepeatBtn.Background = new SolidColorBrush(_audio.RepeatMode != AudioRepeatMode.Off ? Windows.UI.Color.FromArgb(120, 76, 154, 255) : Windows.UI.Color.FromArgb(28, 255, 255, 255));
    }

    private void PrevTrack_Click(object sender, RoutedEventArgs e) => _audio.Previous();
    private void PlayPause_Click(object sender, RoutedEventArgs e) => _audio.TogglePlayPause();
    private void NextTrack_Click(object sender, RoutedEventArgs e) => _audio.Next(userInitiated: true);

    private void LrclibToggle_Click(object sender, RoutedEventArgs e)
    {
        _audio.LrclibAutoFetchEnabled = LrclibToggle.IsChecked == true;
        _coordinator.PostInfo(_audio.LrclibAutoFetchEnabled ? "已开启 LRCLIB 在线同步歌词自动补齐" : "已关闭 LRCLIB 在线歌词");
    }

    private async void AddMusicScope_Click(object sender, RoutedEventArgs e)
    {
        var site = _coordinator.SelectedSite;
        var client = site is null ? null : _coordinator.GetClient(site.Id);
        if (site is null || client is null) { _coordinator.PostError("请先连接 OpenList 站点"); return; }
        var picker = new RemoteFolderPickerDialog(client, "/") { XamlRoot = XamlRoot };
        if (await picker.ShowAsync() != ContentDialogResult.Primary || string.IsNullOrWhiteSpace(picker.SelectedPath)) return;
        _coordinator.Database.UpsertLibraryScope(new MetadataDatabase.LibraryScopeRow(
            Guid.NewGuid().ToString("N"), site.Id, picker.SelectedPath, "music", "local", false,
            picker.SelectedPath.TrimEnd('/').Split('/').LastOrDefault() ?? "音乐库",
            DateTimeOffset.UtcNow.ToUnixTimeSeconds()));
        _coordinator.PostInfo($"正在索引「{picker.SelectedPath}」到共享目录库…");
        await MediaScraperService.EnsureScopeIndexedAsync(_coordinator.Database, site.Id, client, picker.SelectedPath);
        _coordinator.PostInfo($"已将「{picker.SelectedPath}」添加到音乐中心");
        await LoadMusicIndexAsync();
    }
}
