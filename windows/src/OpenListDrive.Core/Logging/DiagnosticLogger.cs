using System.Text.RegularExpressions;

namespace OpenListDrive.Core.Logging;

/// <summary>
/// Thread-safe runtime diagnostic logger:
/// - Automatically redacts tokens, passwords, cookies, and Authorization headers
/// - Persists structured timestamped logs to `%LOCALAPPDATA%\OpenListDrive\Logs\openlistdrive.log` with rotation
/// - Keeps a 1,500-line in-memory ring buffer for live UI display & instant export
/// - Writes dedicated `crash-yyyyMMdd-HHmmss.log` files on unhandled exceptions.
/// </summary>
public sealed class DiagnosticLogger
{
    public static DiagnosticLogger Shared { get; } = new();

    private readonly object _gate = new();
    private readonly Queue<string> _recentLines = new(3200);
    private string _logDirectory;
    private string _logFilePath;
    public volatile bool VerboseEnabled = true;

    public string LogDirectoryPath { get { lock (_gate) return _logDirectory; } }
    public string LogFilePath { get { lock (_gate) return _logFilePath; } }
    public event Action<string>? LogAppended;

    private static readonly Regex SecretPattern = new(
        @"(Authorization:\s*[^\s""]+|""(password|token|refresh_token|access_token|secret|cookie)""\s*:\s*""[^""]*""|eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,})",
        RegexOptions.IgnoreCase | RegexOptions.Compiled);

    private DiagnosticLogger()
    {
        _logDirectory = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "OpenListDrive", "Logs");
        Directory.CreateDirectory(_logDirectory);
        _logFilePath = Path.Combine(_logDirectory, "openlistdrive.log");
    }

    public void ConfigureLogDirectory(string directory)
    {
        lock (_gate)
        {
            _logDirectory = directory;
            Directory.CreateDirectory(directory);
            _logFilePath = Path.Combine(directory, "openlistdrive.log");
        }
    }

    public void Debug(string category, string message)
    {
        if (VerboseEnabled) Write("DEBUG", category, message);
    }
    public void Info(string category, string message) => Write("INFO", category, message);
    public void Warn(string category, string message) => Write("WARN", category, message);
    public void Error(string category, string message) => Write("ERROR", category, message);

    public string WriteCrashReport(string source, Exception? ex, string? extraContext = null)
    {
        var stamp = DateTimeOffset.Now.ToString("yyyyMMdd-HHmmss");
        var report = $"""
            === OpenList Drive Crash Report ===
            Time: {DateTimeOffset.Now:O}
            Source: {source}
            OS: {Environment.OSVersion} (64-bit: {Environment.Is64BitOperatingSystem})
            ProcessArch: {System.Runtime.InteropServices.RuntimeInformation.ProcessArchitecture}
            Extra: {extraContext ?? "(none)"}
            Exception:
            {RedactSecrets(ex?.ToString() ?? "(null)")}
            """;

        Error("Crash", $"[{source}] {ex?.GetType().Name}: {ex?.Message}");
        lock (_gate)
        {
            var path = Path.Combine(_logDirectory, $"crash-{stamp}.log");
            try { File.WriteAllText(path, report); } catch { }
            return path;
        }
    }

    public List<string> GetRecentLines(int maxCount = 500)
    {
        lock (_gate)
        {
            return _recentLines.TakeLast(maxCount).ToList();
        }
    }

    public static string RedactSecrets(string input)
        => SecretPattern.Replace(input, "[REDACTED]");

    private void Write(string level, string category, string message)
    {
        var tid = Environment.CurrentManagedThreadId;
        var clean = RedactSecrets(message);
        var line = $"{DateTimeOffset.Now:yyyy-MM-dd HH:mm:ss.fff} [{level}] [T{tid}] [{category}] {clean}";
        lock (_gate)
        {
            _recentLines.Enqueue(line);
            while (_recentLines.Count > 3000)
                _recentLines.Dequeue();

            try
            {
                if (File.Exists(_logFilePath) && new FileInfo(_logFilePath).Length > 10 * 1024 * 1024)
                {
                    var rotated = _logFilePath + ".1";
                    if (File.Exists(rotated)) File.Delete(rotated);
                    File.Move(_logFilePath, rotated);
                }
                File.AppendAllText(_logFilePath, line + Environment.NewLine);
            }
            catch { }
        }
        try { LogAppended?.Invoke(line); } catch { }
    }
}
