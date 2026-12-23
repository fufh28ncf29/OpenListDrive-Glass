using System.Runtime.InteropServices;
using OpenListDrive.Core.Paths;
using OpenListDrive.Core.Rules;

namespace OpenListDrive.Core.Interop;

/// <summary>
/// Native P/Invoke bridge to the Kotlin Multiplatform `shared-core` Windows DLL (`openlist_shared_core.dll`).
/// Automatically falls back to pure C# implementations when running in bare environments without the native DLL.
/// </summary>
public static class SharedCoreNativeBridge
{
    private const string DllName = "openlist_shared_core.dll";
    private static readonly Lazy<bool> NativeLoaded = new(() =>
    {
        if (!OperatingSystem.IsWindows()) return false;
        var candidates = new[]
        {
            Path.Combine(AppContext.BaseDirectory, DllName),
            DllName
        };
        foreach (var path in candidates)
        {
            if (NativeLibrary.TryLoad(path, out _))
                return true;
        }
        return false;
    });

    public static bool IsNativeLibraryLoaded => NativeLoaded.Value;

    public static string CoreVersion
    {
        get
        {
            if (!IsNativeLibraryLoaded) return "1.0.0-glass (managed-fallback)";
            try
            {
                return ReadAndFreeUtf8(oldrive_core_version());
            }
            catch
            {
                return "1.0.0-glass (managed-fallback)";
            }
        }
    }

    public static string NormalizePath(string? raw)
    {
        if (!IsNativeLibraryLoaded) return OpenListPath.Normalize(raw);
        try
        {
            return ReadAndFreeUtf8(oldrive_normalize_path(raw ?? ""));
        }
        catch
        {
            return OpenListPath.Normalize(raw);
        }
    }

    public static string SanitizeForNtfs(string raw)
    {
        if (!IsNativeLibraryLoaded) return WindowsNtfsPathGuard.SanitizeForNtfs(raw);
        try
        {
            return ReadAndFreeUtf8(oldrive_sanitize_ntfs(raw));
        }
        catch
        {
            return WindowsNtfsPathGuard.SanitizeForNtfs(raw);
        }
    }

    public static bool RequiresWebDavNativeProxy(string? driver, string? webDavPolicy, bool disabled)
    {
        if (IsNativeLibraryLoaded)
        {
            try
            {
                return oldrive_requires_webdav_proxy(driver ?? "", webDavPolicy ?? "", disabled ? 1 : 0) != 0;
            }
            catch { }
        }
        if (disabled) return false;
        var d = (driver ?? "").Trim();
        var needs = d.Equals("Quark", StringComparison.OrdinalIgnoreCase)
            || d.Equals("QuarkOrUC", StringComparison.OrdinalIgnoreCase)
            || d.Equals("UC", StringComparison.OrdinalIgnoreCase)
            || d.StartsWith("BaiduNetdisk", StringComparison.OrdinalIgnoreCase)
            || d.StartsWith("115", StringComparison.OrdinalIgnoreCase);
        return needs && !string.Equals(webDavPolicy, "native_proxy", StringComparison.OrdinalIgnoreCase);
    }

    public static bool ShouldIgnore(string relativePath)
    {
        if (IsNativeLibraryLoaded)
        {
            try
            {
                return oldrive_should_ignore(relativePath) != 0;
            }
            catch { }
        }
        return IgnoreRuleMatcher.ShouldIgnore(relativePath, IgnoreRuleMatcher.DefaultPatterns);
    }

    public static string? ComputeRclonePlanJson(int presetCode, long totalRamBytes, long cacheFreeBytes, int cpuCount, long explicitMaxCacheMB = 0)
    {
        if (!IsNativeLibraryLoaded) return null;
        try
        {
            return ReadAndFreeUtf8(oldrive_compute_rclone_plan_json(presetCode, totalRamBytes, cacheFreeBytes, cpuCount, explicitMaxCacheMB));
        }
        catch
        {
            return null;
        }
    }

    private static string ReadAndFreeUtf8(IntPtr ptr)
    {
        if (ptr == IntPtr.Zero) return "";
        try
        {
            return Marshal.PtrToStringUTF8(ptr) ?? "";
        }
        finally
        {
            oldrive_free_string(ptr);
        }
    }

    [DllImport(DllName, CallingConvention = CallingConvention.Cdecl)]
    private static extern void oldrive_free_string(IntPtr ptr);

    [DllImport(DllName, CallingConvention = CallingConvention.Cdecl)]
    private static extern IntPtr oldrive_core_version();

    [DllImport(DllName, CallingConvention = CallingConvention.Cdecl)]
    private static extern IntPtr oldrive_normalize_path([MarshalAs(UnmanagedType.LPUTF8Str)] string raw);

    [DllImport(DllName, CallingConvention = CallingConvention.Cdecl)]
    private static extern IntPtr oldrive_sanitize_ntfs([MarshalAs(UnmanagedType.LPUTF8Str)] string raw);

    [DllImport(DllName, CallingConvention = CallingConvention.Cdecl)]
    private static extern int oldrive_requires_webdav_proxy(
        [MarshalAs(UnmanagedType.LPUTF8Str)] string driver,
        [MarshalAs(UnmanagedType.LPUTF8Str)] string webDavPolicy,
        int disabled);

    [DllImport(DllName, CallingConvention = CallingConvention.Cdecl)]
    private static extern int oldrive_should_ignore([MarshalAs(UnmanagedType.LPUTF8Str)] string relativePath);

    [DllImport(DllName, CallingConvention = CallingConvention.Cdecl)]
    private static extern IntPtr oldrive_compute_rclone_plan_json(
        int presetCode,
        long totalRamBytes,
        long cacheFreeBytes,
        int cpuCount,
        long explicitMaxCacheMB);
}
