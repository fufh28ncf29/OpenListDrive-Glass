using System.Text;
using OpenListDrive.App.State;
using OpenListDrive.Core.Interop;
using OpenListDrive.Core.Models;
using OpenListDrive.Core.Paths;
using OpenListDrive.SDK;
using Windows.Media;
using Windows.Media.Core;
using Windows.Media.Playback;

namespace OpenListDrive.App.Services;

public enum AudioRepeatMode
{
    Off,
    All,
    One
}

public sealed record AudioQueueItem(
    string EntryId,
    Guid SiteId,
    RemoteFileItem File,
    string DisplayTitle,
    string FolderSubtitle);

/// <summary>
/// App-level continuous folder audio streaming engine for Windows.
/// - Streams directly through `LocalMediaStreamProxy` (compatible with Crypt & authenticated OpenList mounts).
/// - Survives page navigation (Files -> Photos -> Settings) with a floating Apple Liquid Glass mini-player.
/// - Hooks Windows SMTC (`SystemMediaTransportControls`) for hardware media keys & OS flyout.
/// - Loads sibling `.lrc` synced lyrics via KMP `SharedCoreNativeBridge.ParseLrc`.
/// </summary>
public sealed class AudioPlaybackService : IDisposable
{
    public static AudioPlaybackService Shared { get; } = new();

    private readonly MediaPlayer _player;
    private readonly List<AudioQueueItem> _queue = new();
    private readonly List<string> _shuffleOrder = new();
    private readonly object _gate = new();
    private readonly HttpClient _lrcHttp = new() { Timeout = TimeSpan.FromSeconds(12) };

    private Guid _siteId;
    private OpenListClient? _client;
    private IReadOnlyList<RemoteFileItem> _folderSiblings = Array.Empty<RemoteFileItem>();
    private string? _currentEntryId;
    private long _generation;
    private CancellationTokenSource? _lrcCts;

    public IReadOnlyList<AudioQueueItem> Queue { get { lock (_gate) return _queue.ToList(); } }
    public AudioQueueItem? CurrentTrack { get { lock (_gate) return _queue.FirstOrDefault(q => q.EntryId == _currentEntryId); } }
    public int CurrentIndex { get { lock (_gate) return _queue.FindIndex(q => q.EntryId == _currentEntryId); } }
    public bool HasActiveTrack => CurrentTrack is not null;
    public bool IsPlaying { get; private set; }
    public bool IsShuffle { get; private set; }
    public AudioRepeatMode RepeatMode { get; private set; } = AudioRepeatMode.All;
    public double Volume
    {
        get => _player.Volume;
        set { _player.Volume = Math.Clamp(value, 0.0, 1.0); StateChanged?.Invoke(); }
    }

    public TimeSpan Position => _player.PlaybackSession?.Position ?? TimeSpan.Zero;
    public TimeSpan Duration => _player.PlaybackSession?.NaturalDuration ?? TimeSpan.Zero;
    public IReadOnlyList<SharedCoreNativeBridge.LrcLineVm> Lyrics { get; private set; } = Array.Empty<SharedCoreNativeBridge.LrcLineVm>();
    public int ActiveLyricIndex => SharedCoreNativeBridge.FindActiveLrcLineIndex(Lyrics, (long)Position.TotalMilliseconds);

    public event Action? StateChanged;

    private AudioPlaybackService()
    {
        _player = new MediaPlayer
        {
            AudioCategory = MediaPlayerAudioCategory.Media,
            AutoPlay = true,
            Volume = 0.9
        };
        _player.MediaEnded += OnMediaEnded;
        _player.MediaFailed += OnMediaFailed;
        _player.PlaybackSession.PlaybackStateChanged += (_, _) =>
        {
            IsPlaying = _player.PlaybackSession.PlaybackState == MediaPlaybackState.Playing;
            UpdateSmtc();
            StateChanged?.Invoke();
        };

        try
        {
            var smtc = _player.SystemMediaTransportControls;
            smtc.IsEnabled = true;
            smtc.IsPlayEnabled = true;
            smtc.IsPauseEnabled = true;
            smtc.IsNextEnabled = true;
            smtc.IsPreviousEnabled = true;
            smtc.ButtonPressed += OnSmtcButtonPressed;
        }
        catch { }
    }

    public void PlayFromFolder(
        Guid siteId,
        OpenListClient client,
        IReadOnlyList<RemoteFileItem> folderItems,
        RemoteFileItem startTrack)
    {
        var audioFiles = folderItems
            .Where(i => !i.IsDir && SharedCoreNativeBridge.IsAudioFileName(i.Name))
            .ToList();
        if (audioFiles.Count == 0 && !startTrack.IsDir)
            audioFiles.Add(startTrack);

        long gen;
        AudioQueueItem? target;
        lock (_gate)
        {
            _siteId = siteId;
            _client = client;
            _folderSiblings = folderItems.ToList();
            _queue.Clear();
            _generation++;
            gen = _generation;

            int seq = 0;
            foreach (var f in audioFiles)
            {
                seq++;
                var title = Path.GetFileNameWithoutExtension(f.Name);
                if (string.IsNullOrWhiteSpace(title)) title = f.Name;
                _queue.Add(new AudioQueueItem(
                    $"win_{gen}_{seq}",
                    siteId,
                    f,
                    title,
                    OpenListPath.Parent(f.Path)));
            }

            target = _queue.FirstOrDefault(q => q.File.Path.Equals(startTrack.Path, StringComparison.Ordinal))
                ?? _queue.FirstOrDefault();
            _currentEntryId = target?.EntryId;
            if (IsShuffle && target is not null)
                RebuildShuffleLocked(target.EntryId);
        }

        if (target is not null)
            StartEntry(target, gen);
    }

    public void SelectEntry(string entryId)
    {
        AudioQueueItem? target;
        long gen;
        lock (_gate)
        {
            target = _queue.FirstOrDefault(q => q.EntryId == entryId);
            if (target is null) return;
            _currentEntryId = entryId;
            _generation++;
            gen = _generation;
        }
        StartEntry(target, gen);
    }

    public void TogglePlayPause()
    {
        if (!HasActiveTrack) return;
        if (_player.PlaybackSession.PlaybackState == MediaPlaybackState.Playing)
            _player.Pause();
        else
            _player.Play();
        StateChanged?.Invoke();
    }

    public void Next(bool userInitiated = true)
    {
        AudioQueueItem? target = null;
        long gen = 0;
        bool restart = false;

        lock (_gate)
        {
            if (_queue.Count == 0) return;
            if (!userInitiated && RepeatMode == AudioRepeatMode.One && _currentEntryId is not null)
            {
                restart = true;
            }
            else
            {
                var order = ActiveOrderLocked();
                var idx = _currentEntryId is not null ? order.IndexOf(_currentEntryId) : -1;
                var nextIdx = idx + 1;
                if (nextIdx < order.Count)
                {
                    _currentEntryId = order[nextIdx];
                    _generation++;
                    gen = _generation;
                    target = _queue.FirstOrDefault(q => q.EntryId == _currentEntryId);
                }
                else if (RepeatMode is AudioRepeatMode.All || (userInitiated && RepeatMode == AudioRepeatMode.One))
                {
                    _currentEntryId = order[0];
                    _generation++;
                    gen = _generation;
                    target = _queue.FirstOrDefault(q => q.EntryId == _currentEntryId);
                }
                else
                {
                    IsPlaying = false;
                }
            }
        }

        if (restart)
        {
            Seek(TimeSpan.Zero);
            _player.Play();
            StateChanged?.Invoke();
            return;
        }

        if (target is not null)
            StartEntry(target, gen);
        else
            StateChanged?.Invoke();
    }

    public void Previous()
    {
        if (Position.TotalSeconds > 3.0)
        {
            Seek(TimeSpan.Zero);
            _player.Play();
            StateChanged?.Invoke();
            return;
        }

        AudioQueueItem? target;
        long gen;
        lock (_gate)
        {
            if (_queue.Count == 0) return;
            var order = ActiveOrderLocked();
            var idx = _currentEntryId is not null ? order.IndexOf(_currentEntryId) : 0;
            var prevIdx = idx > 0 ? idx - 1 : (RepeatMode == AudioRepeatMode.All ? order.Count - 1 : 0);
            _currentEntryId = order[prevIdx];
            _generation++;
            gen = _generation;
            target = _queue.FirstOrDefault(q => q.EntryId == _currentEntryId);
        }

        if (target is not null)
            StartEntry(target, gen);
    }

    public void Seek(TimeSpan target)
    {
        try
        {
            if (_player.PlaybackSession.CanSeek)
                _player.PlaybackSession.Position = target < TimeSpan.Zero ? TimeSpan.Zero : target;
        }
        catch { }
    }

    public void ToggleShuffle()
    {
        lock (_gate)
        {
            IsShuffle = !IsShuffle;
            if (IsShuffle) RebuildShuffleLocked(_currentEntryId);
            else _shuffleOrder.Clear();
        }
        StateChanged?.Invoke();
    }

    public void CycleRepeatMode()
    {
        RepeatMode = RepeatMode switch
        {
            AudioRepeatMode.Off => AudioRepeatMode.All,
            AudioRepeatMode.All => AudioRepeatMode.One,
            _ => AudioRepeatMode.Off
        };
        StateChanged?.Invoke();
    }

    public void StopAndClose()
    {
        lock (_gate)
        {
            _generation++;
            _currentEntryId = null;
            _queue.Clear();
            _shuffleOrder.Clear();
        }
        _lrcCts?.Cancel();
        Lyrics = Array.Empty<SharedCoreNativeBridge.LrcLineVm>();
        try
        {
            _player.Pause();
            _player.Source = null;
        }
        catch { }
        IsPlaying = false;
        UpdateSmtc();
        StateChanged?.Invoke();
    }

    private void StartEntry(AudioQueueItem entry, long expectedGen)
    {
        if (_client is null) return;
        try
        {
            var streamUri = App.Coordinator.MediaStreamProxy.RegisterPlaybackUri(_client, entry.File);
            _player.Source = MediaSource.CreateFromUri(streamUri);
            _player.Play();
            IsPlaying = true;
            UpdateSmtc(entry);
            _ = LoadSiblingLyricsAsync(entry, expectedGen);
            StateChanged?.Invoke();
        }
        catch (Exception ex)
        {
            App.Coordinator.PostError($"音频播放失败：{ex.Message}");
        }
    }

    private async Task LoadSiblingLyricsAsync(AudioQueueItem entry, long expectedGen)
    {
        _lrcCts?.Cancel();
        var cts = new CancellationTokenSource();
        _lrcCts = cts;
        Lyrics = Array.Empty<SharedCoreNativeBridge.LrcLineVm>();
        StateChanged?.Invoke();

        var client = _client;
        if (client is null) return;
        var stem = Path.GetFileNameWithoutExtension(entry.File.Name);
        if (string.IsNullOrWhiteSpace(stem)) return;

        var lrcItem = _folderSiblings.FirstOrDefault(i =>
            !i.IsDir
            && i.Name.EndsWith(".lrc", StringComparison.OrdinalIgnoreCase)
            && (Path.GetFileNameWithoutExtension(i.Name).Equals(stem, StringComparison.OrdinalIgnoreCase)
                || i.Name.StartsWith(stem + ".", StringComparison.OrdinalIgnoreCase)));
        if (lrcItem is null) return;

        try
        {
            var full = string.IsNullOrWhiteSpace(lrcItem.RawUrl)
                ? await client.GetItemAsync(lrcItem.Path, ct: cts.Token)
                : lrcItem;
            var uri = client.ResolveDownloadUri(full);
            using var req = new HttpRequestMessage(HttpMethod.Get, uri);
            if (!string.IsNullOrWhiteSpace(client.AuthToken) && uri.IsLoopback)
                req.Headers.TryAddWithoutValidation("Authorization", client.AuthToken);
            using var resp = await _lrcHttp.SendAsync(req, cts.Token);
            if (!resp.IsSuccessStatusCode) return;
            var rawBytes = await resp.Content.ReadAsByteArrayAsync(cts.Token);
            if (rawBytes.Length == 0 || rawBytes.Length > 512 * 1024) return;
            var text = Encoding.UTF8.GetString(rawBytes);
            var parsed = SharedCoreNativeBridge.ParseLrc(text);
            lock (_gate)
            {
                if (expectedGen != _generation) return;
            }
            Lyrics = parsed;
            StateChanged?.Invoke();
        }
        catch { }
    }

    private void OnMediaEnded(MediaPlayer sender, object args)
    {
        long gen;
        lock (_gate) gen = _generation;
        if (gen == _generation)
            Next(userInitiated: false);
    }

    private void OnMediaFailed(MediaPlayer sender, MediaPlayerFailedEventArgs args)
    {
        OpenListDrive.Core.Logging.DiagnosticLogger.Shared.Warn("AudioPlayer", $"Playback error: {args.Error} ({args.ErrorMessage})");
        Next(userInitiated: false);
    }

    private void OnSmtcButtonPressed(SystemMediaTransportControls sender, SystemMediaTransportControlsButtonPressedEventArgs args)
    {
        switch (args.Button)
        {
            case SystemMediaTransportControlsButton.Play:
                _player.Play();
                break;
            case SystemMediaTransportControlsButton.Pause:
                _player.Pause();
                break;
            case SystemMediaTransportControlsButton.Next:
                Next(userInitiated: true);
                break;
            case SystemMediaTransportControlsButton.Previous:
                Previous();
                break;
        }
    }

    private void UpdateSmtc(AudioQueueItem? overrideTrack = null)
    {
        try
        {
            var smtc = _player.SystemMediaTransportControls;
            var track = overrideTrack ?? CurrentTrack;
            if (track is null)
            {
                smtc.PlaybackStatus = MediaPlaybackStatus.Stopped;
                return;
            }
            smtc.PlaybackStatus = IsPlaying ? MediaPlaybackStatus.Playing : MediaPlaybackStatus.Paused;
            var updater = smtc.DisplayUpdater;
            updater.Type = MediaPlaybackType.Music;
            updater.MusicProperties.Title = track.DisplayTitle;
            updater.MusicProperties.AlbumTitle = track.FolderSubtitle;
            updater.Update();
        }
        catch { }
    }

    private List<string> ActiveOrderLocked()
        => IsShuffle && _shuffleOrder.Count == _queue.Count
            ? _shuffleOrder
            : _queue.Select(q => q.EntryId).ToList();

    private void RebuildShuffleLocked(string? currentId)
    {
        _shuffleOrder.Clear();
        var pool = _queue.Select(q => q.EntryId).Where(id => id != currentId).ToList();
        var rng = Random.Shared;
        for (int i = pool.Count - 1; i > 0; i--)
        {
            int j = rng.Next(i + 1);
            (pool[i], pool[j]) = (pool[j], pool[i]);
        }
        if (currentId is not null && _queue.Any(q => q.EntryId == currentId))
            _shuffleOrder.Add(currentId);
        _shuffleOrder.AddRange(pool);
    }

    public void Dispose()
    {
        _lrcCts?.Cancel();
        _player.Dispose();
        _lrcHttp.Dispose();
    }
}
