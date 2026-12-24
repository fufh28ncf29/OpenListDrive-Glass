using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using OpenListDrive.App.Services;
using OpenListDrive.App.State;
using OpenListDrive.App.Views.Dialogs;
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

public sealed class LyricRow(string text, string? translation, long timeMs) : System.ComponentModel.INotifyPropertyChanged
{
    public string Text => text;
    public string Translation => translation ?? "";
    public long TimeMs => timeMs;
    public Visibility TranslationVisibility => string.IsNullOrWhiteSpace(translation) ? Visibility.Collapsed : Visibility.Visible;
    private bool _active;
    public double Opacity => _active ? 1.0 : 0.55;
    public double Size => _active ? 28.0 : 19.0;
    public event System.ComponentModel.PropertyChangedEventHandler? PropertyChanged;
    public void Activate(bool value)
    {
        _active = value;
        PropertyChanged?.Invoke(this, new(nameof(Size)));
        PropertyChanged?.Invoke(this, new(nameof(Opacity)));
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
            _progressTimer = new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(250) };
            _progressTimer.Tick += (_, _) => SyncTimelineClock();
            _progressTimer.Start();
            _ = LoadMusicIndexAsync();
            SyncNowPlayingUi();
        };
        Unloaded += (_, _) =>
        {
            StopMotion();
            _scroll = null;
            _audio.StateChanged -= OnAudioStateChanged;
            _progressTimer?.Stop();
            _progressTimer = null;
        };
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
        if (_audio.ActiveLyricIndex != _lastActiveLyricIdx)
            SyncNowPlayingUi();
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
                }
                catch { }
            }
            else
            {
                NowPlayingCover.Source = null;
                LuminousBackdrop.Source = null;
            }
        }

        var lyrics = _audio.Lyrics;
        var activeIdx = _audio.ActiveLyricIndex;
        if (!ReferenceEquals(lyrics, _lastLyrics))
        {
            StopMotion();
            _lastLyrics = lyrics;
            _rows = lyrics.Select(l => new LyricRow(l.Text, l.Translation, l.TimeMs)).ToArray();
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
