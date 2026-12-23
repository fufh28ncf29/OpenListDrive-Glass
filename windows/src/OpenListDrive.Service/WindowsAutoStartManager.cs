using Microsoft.Win32;

namespace OpenListDrive.Service;

/// <summary>
/// Manages user-session Windows auto-start via HKCU\Software\Microsoft\Windows\CurrentVersion\Run.
/// Requires ZERO administrator privileges and cleanly removes the entry on disable/uninstall.
/// </summary>
public static class WindowsAutoStartManager
{
    private const string RunKeyPath = @"Software\Microsoft\Windows\CurrentVersion\Run";
    private const string ValueName = "OpenListDrive";

    public static bool IsEnabled()
    {
        if (!OperatingSystem.IsWindows()) return false;
        using var key = Registry.CurrentUser.OpenSubKey(RunKeyPath, writable: false);
        return key?.GetValue(ValueName) is string s && !string.IsNullOrWhiteSpace(s);
    }

    public static void SetEnabled(bool enabled, string? executablePath = null)
    {
        if (!OperatingSystem.IsWindows()) return;
        using var key = Registry.CurrentUser.CreateSubKey(RunKeyPath);
        if (enabled)
        {
            var exe = executablePath ?? Environment.ProcessPath ?? "";
            if (!string.IsNullOrWhiteSpace(exe))
                key.SetValue(ValueName, $"\"{exe}\" --background", RegistryValueKind.String);
        }
        else
        {
            key.DeleteValue(ValueName, throwOnMissingValue: false);
        }
    }
}
