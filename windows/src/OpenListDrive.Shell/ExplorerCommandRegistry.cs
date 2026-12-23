using Microsoft.Win32;

namespace OpenListDrive.Shell;

/// <summary>
/// Registers a clean, cascading OpenList Drive context menu in Windows File Explorer under HKCU\Software\Classes
/// (zero administrator privileges required, works immediately on Windows 10 & Windows 11 without paid signing!).
/// Every verb invokes `OpenListDrive.exe --shell-action <verb> "<path>"`, which forwards via Named Pipe IPC
/// in <5ms and exits immediately — ZERO blocking network calls inside explorer.exe!
/// </summary>
public static class ExplorerCommandRegistry
{
    private const string RootMenuName = "OpenListDrive.Menu";
    private const string SubCommandsRoot = @"Software\Microsoft\Windows\CurrentVersion\Explorer\CommandStore\shell";

    private static readonly (string Key, string Label, ShellVerbAction Action)[] FileVerbs =
    [
        ("OpenListDrive.SyncNow", "立即同步", ShellVerbAction.SyncNow),
        ("OpenListDrive.OpenCloud", "在 OpenList Drive 中打开云端位置", ShellVerbAction.OpenCloudLocation),
        ("OpenListDrive.OpenWeb", "在 OpenList 网页后台查看", ShellVerbAction.OpenInOpenListWeb),
        ("OpenListDrive.CopyShare", "复制分享链接", ShellVerbAction.CopyShareLink),
        ("OpenListDrive.CreateShare", "创建分享（密码 / 有效期 / 二维码）…", ShellVerbAction.CreateShare),
        ("OpenListDrive.PinOffline", "始终保留在此设备", ShellVerbAction.PinAlwaysKeepOffline),
        ("OpenListDrive.FreeSpace", "释放本地空间（转为在线占位符）", ShellVerbAction.FreeLocalSpace),
        ("OpenListDrive.RetryFailed", "重试失败任务", ShellVerbAction.RetryFailedTransfer),
        ("OpenListDrive.Upload", "上传到 OpenList 云盘", ShellVerbAction.UploadToOpenList),
        ("OpenListDrive.UploadShare", "上传并创建分享链接…", ShellVerbAction.UploadAndShare),
        ("OpenListDrive.AddSync", "添加到本地目录同步任务…", ShellVerbAction.AddToSyncTask),
        ("OpenListDrive.Props", "查看云端文件属性与同步状态", ShellVerbAction.ShowProperties)
    ];

    public static void RegisterForCurrentUser(string? executablePath = null)
    {
        if (!OperatingSystem.IsWindows()) return;
        var exe = executablePath ?? Environment.ProcessPath ?? "";
        if (string.IsNullOrWhiteSpace(exe)) return;

        // Register cascading menu for Files (*), Folders (Directory), and Folder Background
        var targets = new[]
        {
            @"Software\Classes\*\shell\" + RootMenuName,
            @"Software\Classes\Directory\shell\" + RootMenuName,
            @"Software\Classes\Directory\Background\shell\" + RootMenuName
        };

        foreach (var target in targets)
        {
            using var rootKey = Registry.CurrentUser.CreateSubKey(target);
            rootKey.SetValue("MUIVerb", "OpenList Drive");
            rootKey.SetValue("Icon", $"\"{exe}\",0");
            rootKey.SetValue("SubCommands", "");

            var shellSub = rootKey.CreateSubKey("shell");
            var argToken = target.Contains("Background", StringComparison.Ordinal) ? "%V" : "%1";

            foreach (var (verbKey, label, action) in FileVerbs)
            {
                using var item = shellSub.CreateSubKey(verbKey);
                item.SetValue("MUIVerb", label);
                using var cmd = item.CreateSubKey("command");
                cmd.SetValue("", $"\"{exe}\" --shell-action {action} \"{argToken}\"");
            }
        }
    }

    public static void UnregisterForCurrentUser()
    {
        if (!OperatingSystem.IsWindows()) return;
        foreach (var target in new[]
        {
            @"Software\Classes\*\shell\" + RootMenuName,
            @"Software\Classes\Directory\shell\" + RootMenuName,
            @"Software\Classes\Directory\Background\shell\" + RootMenuName
        })
        {
            try { Registry.CurrentUser.DeleteSubKeyTree(target, throwOnMissingSubKey: false); } catch { }
        }
        _ = SubCommandsRoot;
    }
}
