using Microsoft.UI.Xaml.Media.Imaging;
using Windows.ApplicationModel.DataTransfer;
using Windows.Storage.Pickers;
using Windows.Storage.Streams;
using WinRT.Interop;

namespace OpenListDrive.App.Views;

internal static class UiHelpers
{
    public static string FormatBytes(long bytes)
    {
        if (bytes < 0) return "0 B";
        string[] units = ["B", "KB", "MB", "GB", "TB"];
        double value = bytes;
        var idx = 0;
        while (value >= 1024 && idx < units.Length - 1)
        {
            value /= 1024;
            idx++;
        }
        return idx == 0 ? $"{bytes} B" : $"{value:F1} {units[idx]}";
    }

    public static string FormatSpeed(double bps)
        => bps <= 1 ? "0 B/s" : $"{FormatBytes((long)bps)}/s";

    public static string FormatEta(double? seconds)
    {
        if (seconds is null || double.IsNaN(seconds.Value) || double.IsInfinity(seconds.Value)) return "—";
        var ts = TimeSpan.FromSeconds(Math.Max(0, seconds.Value));
        return ts.TotalHours >= 1 ? $"{(int)ts.TotalHours}h {ts.Minutes}m" : ts.TotalMinutes >= 1 ? $"{ts.Minutes}m {ts.Seconds}s" : $"{ts.Seconds}s";
    }

    public static void CopyToClipboard(string text)
    {
        var pkg = new DataPackage();
        pkg.SetText(text);
        Clipboard.SetContent(pkg);
    }

    public static async Task<string?> PickFolderAsync()
    {
        if (App.MainAppWindow is null) return null;
        var picker = new FolderPicker();
        picker.FileTypeFilter.Add("*");
        InitializeWithWindow.Initialize(picker, WindowNative.GetWindowHandle(App.MainAppWindow));
        var folder = await picker.PickSingleFolderAsync();
        return folder?.Path;
    }

    public static async Task<IReadOnlyList<string>> PickFilesAsync()
    {
        if (App.MainAppWindow is null) return [];
        var picker = new FileOpenPicker();
        picker.FileTypeFilter.Add("*");
        InitializeWithWindow.Initialize(picker, WindowNative.GetWindowHandle(App.MainAppWindow));
        var files = await picker.PickMultipleFilesAsync();
        return files.Select(f => f.Path).ToList();
    }

    private static readonly SemaphoreSlim HeifSlot = new(1, 1);

    private static bool IsHeif(byte[] bytes)
    {
        if (bytes.Length < 12 || !bytes.AsSpan(4, 4).SequenceEqual("ftyp"u8)) return false;
        return System.Text.Encoding.ASCII.GetString(bytes, 8, 4) is "heic" or "heix" or "hevc" or "hevx" or "mif1" or "msf1";
    }

    // The system HEIF/HEVC extensions are optional. Fall back to the bundled
    // decoder with local pipes only; no cloud URL, credentials or temp originals.
    private static async Task<byte[]> ConvertHeifAsync(byte[] data, int edge, CancellationToken ct)
    {
        var tool = Path.Combine(AppContext.BaseDirectory, "Cinema", "ffmpeg", "ffmpeg.exe");
        if (!File.Exists(tool)) throw new IOException("缺少 HEIF 解码器");
        await HeifSlot.WaitAsync(ct);
        try
        {
            using var timeout = CancellationTokenSource.CreateLinkedTokenSource(ct);
            timeout.CancelAfter(TimeSpan.FromSeconds(20));
            var token = timeout.Token;
            var start = new System.Diagnostics.ProcessStartInfo(tool)
            {
                UseShellExecute = false, CreateNoWindow = true,
                RedirectStandardInput = true, RedirectStandardOutput = true, RedirectStandardError = true
            };
            foreach (var arg in new[] { "-v","error","-protocol_whitelist","pipe","-threads","2","-f","mov","-i","pipe:0",
                "-frames:v","1","-vf",$"scale=w='min(iw,{edge})':h='min(ih,{edge})':force_original_aspect_ratio=decrease",
                "-c:v","mjpeg","-q:v","2","-f","image2pipe","pipe:1" }) start.ArgumentList.Add(arg);
            using var process = System.Diagnostics.Process.Start(start) ?? throw new IOException("无法启动 HEIF 解码器");
            void Stop() { try { if (!process.HasExited) process.Kill(true); } catch { } }
            using var cancel = token.Register(Stop);
            try
            {
                async Task FeedAsync()
                {
                    await using var input = process.StandardInput.BaseStream;
                    try { await input.WriteAsync(data.AsMemory(), token); }
                    catch (IOException) { /* One decoded frame can close stdin early. */ }
                }
                var feed = FeedAsync();
                var drain = process.StandardError.BaseStream.CopyToAsync(Stream.Null, token);
                using var output = new MemoryStream();
                var chunk = new byte[65536];
                int count;
                while ((count = await process.StandardOutput.BaseStream.ReadAsync(chunk.AsMemory(), token)) > 0)
                {
                    if (output.Length + count > 24 * 1024 * 1024) throw new IOException("HEIF 预览过大");
                    output.Write(chunk, 0, count);
                }
                await Task.WhenAll(feed, drain, process.WaitForExitAsync(token));
                if (process.ExitCode != 0 || output.Length == 0) throw new IOException("无法解码此 HEIF 图片");
                return output.ToArray();
            }
            finally { Stop(); }
        }
        finally { HeifSlot.Release(); }
    }

    public static async Task<BitmapImage?> CreateBitmapFromBytesAsync(byte[] bytes, int decodePixelWidth = 0, CancellationToken ct = default)
    {
        if (bytes.Length == 0) return null;
        ct.ThrowIfCancellationRequested();
        try { return await DecodeBitmapAsync(bytes, decodePixelWidth); }
        catch (Exception) when (IsHeif(bytes) && !ct.IsCancellationRequested)
        {
            var jpeg = await ConvertHeifAsync(bytes, decodePixelWidth > 0 ? 800 : 4096, ct);
            return await DecodeBitmapAsync(jpeg, decodePixelWidth);
        }
    }

    private static async Task<BitmapImage> DecodeBitmapAsync(byte[] bytes, int decodePixelWidth)
    {
        using var stream = new InMemoryRandomAccessStream();
        using var writer = new DataWriter(stream.GetOutputStreamAt(0));
        writer.WriteBytes(bytes);
        await writer.StoreAsync();
        stream.Seek(0);
        var bmp = new BitmapImage();
        if (decodePixelWidth > 0)
        {
            bmp.DecodePixelWidth = decodePixelWidth;
            bmp.DecodePixelType = DecodePixelType.Logical;
        }
        await bmp.SetSourceAsync(stream);
        return bmp;
    }
}
