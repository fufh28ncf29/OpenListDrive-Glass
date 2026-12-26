using System.Text;
using OpenListDrive.App.State;
using OpenListDrive.Core.Interop;
using OpenListDrive.Core.Media;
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
    public IReadOnlyList<RichLyricLine> RichLyrics { get; private set; } = Array.Empty<RichLyricLine>();
    public bool HasKaraokeLyrics => RichLyrics.Any(l => l.HasKaraoke);
    public int ActiveLyricIndex => SharedCoreNativeBridge.FindActiveLrcLineIndex(Lyrics, (long)Position.TotalMilliseconds);
    public bool LrclibAutoFetchEnabled { get; set; } = true;
    public string LyricSourceLabel { get; private set; } = "";
    public string CurrentArtist { get; private set; } = "";
    public string CurrentAlbum { get; private set; } = "";
    public byte[]? CurrentEmbeddedCoverBytes { get; private set; }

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
            _ = LoadSiblingOrLrclibLyricsAsync(entry, expectedGen);
            _ = LoadAtlAudioTagsAsync(entry, streamUri, expectedGen);
            StateChanged?.Invoke();
        }
        catch (Exception ex)
        {
            App.Coordinator.PostError($"音频播放失败：{ex.Message}");
        }
    }

    private async Task LoadAtlAudioTagsAsync(AudioQueueItem entry, Uri streamUri, long expectedGen)
    {
        CurrentArtist = "";
        CurrentAlbum = "";
        CurrentEmbeddedCoverBytes = null;
        try
        {
            var siteId = App.Coordinator.SelectedSite?.Id;
            // Bounded read (first 1.5 MB) for ATL.NET ID3/FLAC/M4A tag & embedded artwork extraction — never downloads whole lossless song!
            using var req = new HttpRequestMessage(HttpMethod.Get, streamUri);
            req.Headers.Range = new System.Net.Http.Headers.RangeHeaderValue(0, 1536 * 1024 - 1);
            using var resp = await _lrcHttp.SendAsync(req, HttpCompletionOption.ResponseHeadersRead);
            if (!resp.IsSuccessStatusCode) return;
            using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(12));
            await using var input = await resp.Content.ReadAsStreamAsync(timeout.Token);
            var buffer = new byte[1536 * 1024];
            var read = await input.ReadAtLeastAsync(buffer, buffer.Length, throwOnEndOfStream: false, cancellationToken: timeout.Token);
            if (read < 128) return;
            using var ms = new MemoryStream(buffer, 0, read, writable: false);
            var ext = Path.GetExtension(entry.File.Name).TrimStart('.').ToLowerInvariant();
            var mime = ext switch
            {
                "flac" => "audio/flac",
                "m4a" or "aac" or "alac" or "mp4" => "audio/mp4",
                "ogg" or "opus" => "audio/ogg",
                "wav" => "audio/wav",
                "wma" => "audio/x-ms-wma",
                _ => "audio/mpeg"
            };
            var track = await Task.Run(() => new ATL.Track(ms, mime));
            lock (_gate) { if (expectedGen != _generation) return; }
            if (!string.IsNullOrWhiteSpace(track.Artist)) CurrentArtist = track.Artist.Trim();
            if (!string.IsNullOrWhiteSpace(track.Album)) CurrentAlbum = track.Album.Trim();
            if (track.EmbeddedPictures is { Count: > 0 })
                CurrentEmbeddedCoverBytes = track.EmbeddedPictures[0].PictureData;

            if (siteId.HasValue)
            {
                App.Coordinator.Database.UpsertAssetTag(new OpenListDrive.Core.Storage.MetadataDatabase.AssetTagRow(
                    SiteId: siteId.Value,
                    RemotePath: entry.File.Path,
                    Kind: "music",
                    Title: string.IsNullOrWhiteSpace(track.Title) ? entry.DisplayTitle : track.Title.Trim(),
                    Artist: CurrentArtist,
                    Album: CurrentAlbum,
                    TrackNum: track.TrackNumber > 0 ? track.TrackNumber : null,
                    DurationSec: track.Duration > 0 ? track.Duration : null,
                    CoverRef: CurrentEmbeddedCoverBytes is { Length: > 0 } ? "embedded" : "",
                    ExtraJson: "{}",
                    UpdatedAt: DateTimeOffset.UtcNow.ToUnixTimeSeconds()));
            }
            UpdateSmtc(entry);
            StateChanged?.Invoke();
        }
        catch { }
    }

    private void ApplyRichLyrics(IReadOnlyList<RichLyricLine> rich, string label)
    {
        RichLyrics = rich;
        Lyrics = rich.Select(r => new SharedCoreNativeBridge.LrcLineVm(r.TimeMs, r.Text, r.Translation)).ToList();
        LyricSourceLabel = label;
        StateChanged?.Invoke();
    }

    private async Task LoadSiblingOrLrclibLyricsAsync(AudioQueueItem entry, long expectedGen)
    {
        _lrcCts?.Cancel();
        var cts = new CancellationTokenSource();
        _lrcCts = cts;
        RichLyrics = Array.Empty<RichLyricLine>();
        Lyrics = Array.Empty<SharedCoreNativeBridge.LrcLineVm>();
        LyricSourceLabel = "";
        StateChanged?.Invoke();

        var client = _client;
        if (client is null) return;
        var stem = Path.GetFileNameWithoutExtension(entry.File.Name);
        if (string.IsNullOrWhiteSpace(stem)) return;

        // 1. Prefer sibling .ttml / .yrc / .lrc in same OpenList folder (BetterLyrics format priority)
        var lyricExts = new[] { ".ttml", ".yrc", ".lrc" };
        var lrcItem = lyricExts
            .Select(ext => _folderSiblings.FirstOrDefault(i =>
                !i.IsDir
                && i.Name.EndsWith(ext, StringComparison.OrdinalIgnoreCase)
                && (Path.GetFileNameWithoutExtension(i.Name).Equals(stem, StringComparison.OrdinalIgnoreCase)
                    || i.Name.StartsWith(stem + ".", StringComparison.OrdinalIgnoreCase))))
            .FirstOrDefault(i => i is not null);
        if (lrcItem is not null)
        {
            try
            {
                var proxyUri = App.Coordinator.MediaStreamProxy.RegisterPlaybackUri(client, lrcItem);
                using var resp = await _lrcHttp.GetAsync(proxyUri, cts.Token);
                if (resp.IsSuccessStatusCode)
                {
                    var rawBytes = await resp.Content.ReadAsByteArrayAsync(cts.Token);
                    if (rawBytes.Length > 0 && rawBytes.Length <= 768 * 1024)
                    {
                        var rich = BetterLyricsParser.ParseAny(Encoding.UTF8.GetString(rawBytes));
                        if (rich.Count > 0)
                        {
                            lock (_gate) { if (expectedGen != _generation) return; }
                            var extLabel = Path.GetExtension(lrcItem.Name).ToLowerInvariant();
                            ApplyRichLyrics(rich, rich.Any(r => r.HasKaraoke) ? $"同目录 {extLabel} · 逐字卡拉OK" : $"同目录 {extLabel}");
                            return;
                        }
                    }
                }
            }
            catch { }
        }

        // 2. Auto-fetch multi-source synced / verbatim karaoke lyrics when enabled (default ON, toggleable):
        //    Priority: Unified Go Engine (NetEase YRC verbatim + LRCLIB + QQ) -> Direct NetEase YRC/LRC -> Direct LRCLIB
        if (!LrclibAutoFetchEnabled) return;
        var cleanStem = System.Text.RegularExpressions.Regex.Replace(stem, @"^\s*\d{1,3}[\s._-]+", "").Trim();
        var query = !string.IsNullOrWhiteSpace(CurrentArtist) ? $"{CurrentArtist} {cleanStem}" : cleanStem;
        if (string.IsNullOrWhiteSpace(query)) return;

        // 2a. Prefer unified Go engine (`engine-go`) when running
        try
        {
            var eng = await App.Coordinator.GlassEngine.FetchOnlineLyricsAsync(CurrentArtist, cleanStem, entry.File.Name, true, cts.Token);
            if (eng is { Lines.Count: > 0 })
            {
                lock (_gate) { if (expectedGen != _generation) return; }
                var rich = eng.Lines.Select(l => new RichLyricLine(l.TimeMs, l.EndTimeMs, l.Text, string.IsNullOrWhiteSpace(l.Translation) ? null : l.Translation, l.Syllables)).ToList();
                var label = eng.Source switch
                {
                    "netease_yrc" => "网易云 · 逐字卡拉OK + 双语",
                    "netease" => "网易云双语歌词",
                    "qqmusic" => "QQ 音乐双语歌词",
                    _ => eng.HasKaraoke ? "LRCLIB · 逐字歌词" : "LRCLIB 同步歌词"
                };
                ApplyRichLyrics(rich, label);
                return;
            }
        }
        catch { }

        // 2b. Direct NetEase Cloud Music fallback with YRC verbatim karaoke + bilingual translation!
        try
        {
            using var sreq = new HttpRequestMessage(HttpMethod.Get, $"https://music.163.com/api/search/get?type=1&limit=3&s={Uri.EscapeDataString(query)}");
            sreq.Headers.TryAddWithoutValidation("User-Agent", "Mozilla/5.0");
            sreq.Headers.TryAddWithoutValidation("Referer", "https://music.163.com/");
            using var sresp = await _lrcHttp.SendAsync(sreq, cts.Token);
            if (sresp.IsSuccessStatusCode)
            {
                using var sdoc = System.Text.Json.JsonDocument.Parse(await sresp.Content.ReadAsStringAsync(cts.Token));
                if (sdoc.RootElement.TryGetProperty("result", out var rObj) && rObj.TryGetProperty("songs", out var songsArr) && songsArr.GetArrayLength() > 0)
                {
                    var songId = songsArr[0].GetProperty("id").GetInt64();
                    using var lreq = new HttpRequestMessage(HttpMethod.Get, $"https://music.163.com/api/song/lyric?id={songId}&lv=1&tv=1&yv=1");
                    lreq.Headers.TryAddWithoutValidation("User-Agent", "Mozilla/5.0");
                    lreq.Headers.TryAddWithoutValidation("Referer", "https://music.163.com/");
                    using var lresp = await _lrcHttp.SendAsync(lreq, cts.Token);
                    if (lresp.IsSuccessStatusCode)
                    {
                        using var ldoc = System.Text.Json.JsonDocument.Parse(await lresp.Content.ReadAsStringAsync(cts.Token));
                        var yrc = ldoc.RootElement.TryGetProperty("yrc", out var yObj) && yObj.TryGetProperty("lyric", out var yt) ? yt.GetString() ?? "" : "";
                        var ytr = ldoc.RootElement.TryGetProperty("ytlrc", out var ytObj) && ytObj.TryGetProperty("lyric", out var ytt) ? ytt.GetString() ?? "" : "";
                        var mainLrc = ldoc.RootElement.TryGetProperty("lrc", out var lObj) && lObj.TryGetProperty("lyric", out var lt) ? lt.GetString() ?? "" : "";
                        var transLrc = ldoc.RootElement.TryGetProperty("tlyric", out var tObj) && tObj.TryGetProperty("lyric", out var tt) ? tt.GetString() ?? "" : "";
                        var tr = !string.IsNullOrWhiteSpace(ytr) ? ytr : transLrc;
                        var parsed = !string.IsNullOrWhiteSpace(yrc)
                            ? BetterLyricsParser.ParseYrc(yrc, tr)
                            : BetterLyricsParser.ParseAny(mainLrc, tr);
                        if (parsed.Count > 0)
                        {
                            lock (_gate) { if (expectedGen != _generation) return; }
                            var lbl = parsed.Any(p => p.HasKaraoke) ? "网易云 · 逐字卡拉OK" : (parsed.Any(p => !string.IsNullOrWhiteSpace(p.Translation)) ? "网易云双语歌词" : "网易云同步歌词");
                            ApplyRichLyrics(parsed, lbl);
                            return;
                        }
                    }
                }
            }
        }
        catch { }

        // 2c. Direct LRCLIB fallback
        try
        {
            using var req = new HttpRequestMessage(HttpMethod.Get, $"https://lrclib.net/api/search?q={Uri.EscapeDataString(query)}");
            req.Headers.TryAddWithoutValidation("User-Agent", "OpenListDrive-Glass/1.0");
            using var resp = await _lrcHttp.SendAsync(req, cts.Token);
            if (resp.IsSuccessStatusCode)
            {
                var json = await resp.Content.ReadAsStringAsync(cts.Token);
                using var doc = System.Text.Json.JsonDocument.Parse(json);
                if (doc.RootElement.ValueKind == System.Text.Json.JsonValueKind.Array)
                {
                    foreach (var el in doc.RootElement.EnumerateArray())
                    {
                        if (el.TryGetProperty("syncedLyrics", out var sl) && sl.GetString() is { Length: > 0 } synced)
                        {
                            var parsed = BetterLyricsParser.ParseAny(synced);
                            if (parsed.Count > 0)
                            {
                                lock (_gate) { if (expectedGen != _generation) return; }
                                ApplyRichLyrics(parsed, parsed.Any(p => p.HasKaraoke) ? "LRCLIB · 逐字歌词" : "LRCLIB 同步歌词");
                                return;
                            }
                        }
                    }
                }
            }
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
