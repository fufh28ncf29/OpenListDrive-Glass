using System.Runtime.InteropServices;
using Microsoft.Win32;

namespace OpenListDrive.VirtualDisk;

/// <summary>
/// Dynamic loader for the official Microsoft-signed WinFsp runtime DLL (`winfsp-x64.dll` / `winfsp-a64.dll`).
/// Never ships unsigned kernel drivers or asks users to disable Windows Driver Signature Enforcement.
/// </summary>
public static class WinFspLocator
{
    public const string OfficialDownloadUrl = "https://winfsp.dev/rel/";
    public const string WingetCommand = "winget install WinFsp.WinFsp";

    public static string? LocateWinFspDll()
    {
        if (!OperatingSystem.IsWindows()) return null;

        var dllName = RuntimeInformation.ProcessArchitecture == Architecture.Arm64
            ? "winfsp-a64.dll"
            : "winfsp-x64.dll";

        // 1. Official WinFsp registry install directory (HKLM\SOFTWARE\WOW6432Node\WinFsp or HKLM\SOFTWARE\WinFsp)
        foreach (var regPath in new[] { @"SOFTWARE\WinFsp", @"SOFTWARE\WOW6432Node\WinFsp" })
        {
            try
            {
                using var key = Registry.LocalMachine.OpenSubKey(regPath, writable: false);
                if (key?.GetValue("InstallDir") is string dir)
                {
                    var candidate = Path.Combine(dir, "bin", dllName);
                    if (File.Exists(candidate)) return candidate;
                }
            }
            catch { }
        }

        // 2. Standard Program Files paths
        foreach (var root in new[]
        {
            Environment.GetFolderPath(Environment.SpecialFolder.ProgramFilesX86),
            Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles)
        })
        {
            if (string.IsNullOrEmpty(root)) continue;
            var candidate = Path.Combine(root, "WinFsp", "bin", dllName);
            if (File.Exists(candidate)) return candidate;
        }

        return null;
    }

    public static bool IsWinFspInstalled() => LocateWinFspDll() is not null;
}

/// <summary>
/// Minimal, verified native FSP_FSCTL structs and entrypoints dynamically resolved from the official signed WinFsp DLL.
/// </summary>
public sealed class WinFspRuntime : IDisposable
{
    public const int STATUS_SUCCESS = 0x00000000;
    public const int STATUS_OBJECT_NAME_NOT_FOUND = unchecked((int)0xC0000034);
    public const int STATUS_ACCESS_DENIED = unchecked((int)0xC0000022);
    public const int STATUS_MEDIA_WRITE_PROTECTED = unchecked((int)0xC00000A2);
    public const int STATUS_END_OF_FILE = unchecked((int)0xC0000011);

    private IntPtr _dllHandle;

    [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
    public delegate int FspVersionDelegate(out uint version);

    [UnmanagedFunctionPointer(CallingConvention.Cdecl, CharSet = CharSet.Unicode)]
    public delegate int FspFileSystemCreateDelegate(
        string devicePath,
        IntPtr volumeParams,
        IntPtr fsInterface,
        out IntPtr fileSystem);

    [UnmanagedFunctionPointer(CallingConvention.Cdecl, CharSet = CharSet.Unicode)]
    public delegate int FspFileSystemSetMountPointDelegate(IntPtr fileSystem, string? mountPoint);

    [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
    public delegate int FspFileSystemStartDispatcherDelegate(IntPtr fileSystem, uint threadCount);

    [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
    public delegate void FspFileSystemStopDispatcherDelegate(IntPtr fileSystem);

    [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
    public delegate void FspFileSystemDeleteDelegate(IntPtr fileSystem);

    public FspVersionDelegate FspVersion { get; }
    public FspFileSystemCreateDelegate FspFileSystemCreate { get; }
    public FspFileSystemSetMountPointDelegate FspFileSystemSetMountPoint { get; }
    public FspFileSystemStartDispatcherDelegate FspFileSystemStartDispatcher { get; }
    public FspFileSystemStopDispatcherDelegate FspFileSystemStopDispatcher { get; }
    public FspFileSystemDeleteDelegate FspFileSystemDelete { get; }

    private WinFspRuntime(IntPtr handle)
    {
        _dllHandle = handle;
        FspVersion = Resolve<FspVersionDelegate>("FspVersion");
        FspFileSystemCreate = Resolve<FspFileSystemCreateDelegate>("FspFileSystemCreate");
        FspFileSystemSetMountPoint = Resolve<FspFileSystemSetMountPointDelegate>("FspFileSystemSetMountPoint");
        FspFileSystemStartDispatcher = Resolve<FspFileSystemStartDispatcherDelegate>("FspFileSystemStartDispatcher");
        FspFileSystemStopDispatcher = Resolve<FspFileSystemStopDispatcherDelegate>("FspFileSystemStopDispatcher");
        FspFileSystemDelete = Resolve<FspFileSystemDeleteDelegate>("FspFileSystemDelete");
    }

    public static WinFspRuntime? TryLoad(out string? versionString)
    {
        versionString = null;
        var dll = WinFspLocator.LocateWinFspDll();
        if (dll is null) return null;
        if (!NativeLibrary.TryLoad(dll, out var handle)) return null;
        try
        {
            var rt = new WinFspRuntime(handle);
            if (rt.FspVersion(out var ver) == STATUS_SUCCESS)
            {
                var major = ver >> 16;
                var minor = ver & 0xFFFF;
                versionString = $"{major}.{minor}";
            }
            return rt;
        }
        catch
        {
            NativeLibrary.Free(handle);
            return null;
        }
    }

    private T Resolve<T>(string exportName) where T : Delegate
    {
        var ptr = NativeLibrary.GetExport(_dllHandle, exportName);
        return Marshal.GetDelegateForFunctionPointer<T>(ptr);
    }

    public void Dispose()
    {
        if (_dllHandle != IntPtr.Zero)
        {
            NativeLibrary.Free(_dllHandle);
            _dllHandle = IntPtr.Zero;
        }
    }
}
