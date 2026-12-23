namespace OpenListDrive.SyncEngine;

/// <summary>
/// Windows FileSystemWatcher with 64KB internal buffer, overflow recovery,
/// burst debouncing (500ms), and clean disposal for standalone folder sync tasks.
/// </summary>
public sealed class LocalDirectoryWatcher : IDisposable
{
    public string WatchedPath { get; }
    private readonly Action<IReadOnlyList<string>> _onPathsChanged;
    private readonly object _gate = new();
    private readonly HashSet<string> _pending = new(StringComparer.OrdinalIgnoreCase);
    private FileSystemWatcher? _watcher;
    private Timer? _debounceTimer;
    private bool _disposed;

    public LocalDirectoryWatcher(string path, Action<IReadOnlyList<string>> onPathsChanged)
    {
        WatchedPath = path;
        _onPathsChanged = onPathsChanged;
    }

    public void Start()
    {
        Stop();
        if (!Directory.Exists(WatchedPath)) return;

        var fsw = new FileSystemWatcher(WatchedPath)
        {
            IncludeSubdirectories = true,
            InternalBufferSize = 64 * 1024,
            NotifyFilter = NotifyFilters.FileName | NotifyFilters.DirectoryName | NotifyFilters.LastWrite | NotifyFilters.Size
        };
        fsw.Created += (_, e) => Enqueue(e.FullPath);
        fsw.Changed += (_, e) => Enqueue(e.FullPath);
        fsw.Deleted += (_, e) => Enqueue(e.FullPath);
        fsw.Renamed += (_, e) => { Enqueue(e.OldFullPath); Enqueue(e.FullPath); };
        fsw.Error += (_, _) => Enqueue(WatchedPath); // Trigger full scan on buffer overflow
        fsw.EnableRaisingEvents = true;
        _watcher = fsw;
    }

    private void Enqueue(string fullPath)
    {
        lock (_gate)
        {
            if (_disposed) return;
            _pending.Add(fullPath);
            _debounceTimer?.Dispose();
            _debounceTimer = new Timer(_ => Flush(), null, 500, Timeout.Infinite);
        }
    }

    private void Flush()
    {
        List<string> batch;
        lock (_gate)
        {
            if (_pending.Count == 0 || _disposed) return;
            batch = _pending.ToList();
            _pending.Clear();
        }
        _onPathsChanged(batch);
    }

    public void Stop()
    {
        lock (_gate)
        {
            _debounceTimer?.Dispose();
            _debounceTimer = null;
            if (_watcher is not null)
            {
                _watcher.EnableRaisingEvents = false;
                _watcher.Dispose();
                _watcher = null;
            }
            _pending.Clear();
        }
    }

    public void Dispose()
    {
        _disposed = true;
        Stop();
    }
}
