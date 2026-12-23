using System.Runtime.InteropServices;
using System.Diagnostics;
using OpenListDrive.Core.Models;
using OpenListDrive.SDK;

namespace OpenListDrive.App.Views;

/// <summary>
/// Launches the bundled standalone mpv + uosc + thumbfast cinema player directly
/// against a local authenticated OpenList stream URI (with optional sidecar subtitles).
/// </summary>
internal static class CinemaPlayerLauncher
{
    private static readonly HashSet<string> MpvPreferredExtensions = new(StringComparer.OrdinalIgnoreCase)
    {
        ".mkv", ".ts", ".m2ts", ".mts", ".flv", ".rmvb", ".wmv", ".avi", ".mxf", ".vob", ".ogv", ".webm"
    };

    private static readonly HashSet<string> SubtitleExtensions = new(StringComparer.OrdinalIgnoreCase)
    {
        ".srt", ".ass", ".ssa", ".vtt"
    };

    public static bool IsBundledMpvAvailable => ResolveMpvExecutable() is not null;

    public static bool ShouldPreferMpv(string fileName)
        => MpvPreferredExtensions.Contains(Path.GetExtension(fileName));

    public static string? ResolveMpvExecutable()
    {
        try
        {
            var cinemaDir = Path.Combine(AppContext.BaseDirectory, "Cinema");
            var pathFile = Path.Combine(cinemaDir, "player-path.txt");
            if (!File.Exists(pathFile)) return null;
            var rel = File.ReadAllText(pathFile).Trim();
            if (string.IsNullOrWhiteSpace(rel)) return null;
            var exe = Path.GetFullPath(Path.Combine(cinemaDir, rel));
            return File.Exists(exe) ? exe : null;
        }
        catch
        {
            return null;
        }
    }

    public static IReadOnlyList<Uri> CollectSiblingSubtitleUris(
        OpenListClient client,
        RemoteFileItem videoItem,
        IEnumerable<RemoteFileItem>? siblingItems)
    {
        if (siblingItems is null) return [];
        var stem = Path.GetFileNameWithoutExtension(videoItem.Name);
        if (string.IsNullOrWhiteSpace(stem)) return [];

        var uris = new List<Uri>();
        foreach (var sibling in siblingItems)
        {
            if (sibling.IsDir) continue;
            if (!SubtitleExtensions.Contains(Path.GetExtension(sibling.Name))) continue;
            if (!sibling.Name.StartsWith(stem + ".", StringComparison.OrdinalIgnoreCase)) continue;
            uris.Add(App.Coordinator.MediaStreamProxy.RegisterPlaybackUri(client, sibling));
            if (uris.Count >= 16) break;
        }
        return uris;
    }

    public const string BrowserUserAgent = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36";

    public static bool TryLaunchMpv(Uri streamUri, string title, IEnumerable<Uri>? subtitleUris = null)
    {
        var exe = ResolveMpvExecutable();
        if (exe is null) return false;

        try
        {
            var cinemaDir = Path.Combine(AppContext.BaseDirectory, "Cinema");
            var uiDir = Path.Combine(cinemaDir, "ui");
            var safeTitle = (title ?? "").Replace('\r', ' ').Replace('\n', ' ').Trim();
            if (safeTitle.Length > 200) safeTitle = safeTitle[..200];

            var psi = new ProcessStartInfo(exe)
            {
                UseShellExecute = false,
                WorkingDirectory = cinemaDir,
                CreateNoWindow = true
            };

            if (Directory.Exists(uiDir))
                psi.ArgumentList.Add("--config-dir=" + uiDir);
            else
                psi.ArgumentList.Add("--no-config");

            psi.ArgumentList.Add("--no-terminal");
            psi.ArgumentList.Add("--osc=no");
            psi.ArgumentList.Add("--border=no");
            psi.ArgumentList.Add("--snap-window=yes");
            psi.ArgumentList.Add("--force-media-title=" + safeTitle);
            psi.ArgumentList.Add("--autofit=85%x85%");
            psi.ArgumentList.Add("--force-window=immediate");
            psi.ArgumentList.Add("--hwdec=auto-safe");
            psi.ArgumentList.Add("--input-default-bindings=yes");
            psi.ArgumentList.Add("--sub-auto=no");
            psi.ArgumentList.Add("--ytdl=no");
            psi.ArgumentList.Add("--slang=zh,chi,zho,chs,eng");
            psi.ArgumentList.Add("--alang=zh,chi,zho,jpn,eng");
            psi.ArgumentList.Add("--cache=yes");
            psi.ArgumentList.Add("--cache-secs=20");
            psi.ArgumentList.Add("--demuxer-readahead-secs=15");
            psi.ArgumentList.Add("--demuxer-max-bytes=64MiB");
            psi.ArgumentList.Add("--demuxer-lavf-probesize=1048576");
            psi.ArgumentList.Add("--demuxer-lavf-analyzeduration=1.5");
            psi.ArgumentList.Add("--network-timeout=15");
            psi.ArgumentList.Add("--user-agent=" + BrowserUserAgent);
            psi.ArgumentList.Add("--stream-lavf-o=reconnect=1,reconnect_streamed=1,reconnect_delay_max=2");

            if (subtitleUris is not null)
            {
                foreach (var sub in subtitleUris)
                    psi.ArgumentList.Add("--sub-file=" + sub.AbsoluteUri);
            }

            psi.ArgumentList.Add("--");
            psi.ArgumentList.Add(streamUri.AbsoluteUri);

            var previous = GetForegroundWindow();
            var process = Process.Start(psi);
            if (process == null) return false;
            GetWindowThreadProcessId(previous, out uint foregroundPid);
            if (foregroundPid == Environment.ProcessId)
            {
                AllowSetForegroundWindow((uint)process.Id);
                _ = FocusOnStartupAsync(process, previous);
            }
            else process.Dispose();
            return true;
        }
        catch
        {
            return false;
        }
    }

    [DllImport("user32.dll")]
    private static extern nint GetForegroundWindow();
    [DllImport("user32.dll")]
    private static extern uint GetWindowThreadProcessId(nint hwnd, out uint pid);
    [DllImport("user32.dll")]
    private static extern bool AllowSetForegroundWindow(uint pid);
    [DllImport("user32.dll")]
    private static extern bool SetForegroundWindow(nint hwnd);

    private static async Task FocusOnStartupAsync(Process process, nint previous)
    {
        using (process)
        {
            try
            {
                for (int attempt = 0; attempt < 50; attempt++)
                {
                    await Task.Delay(100).ConfigureAwait(false);
                    process.Refresh();
                    if (process.HasExited || GetForegroundWindow() != previous) return;
                    var window = process.MainWindowHandle;
                    if (window == 0) continue;
                    SetForegroundWindow(window);
                    return;
                }
            }
            catch (InvalidOperationException) { } // Closed before the window appeared.
            catch (System.ComponentModel.Win32Exception) { }
        }
    }
}
