using System.Runtime.InteropServices;
using System.Text;
using Microsoft.Win32;
using OpenListDrive.Core.Logging;
using OpenListDrive.Core.Models;
using OpenListDrive.Core.Paths;
using Windows.Storage;
using Windows.Storage.Provider;

namespace OpenListDrive.CloudFiles;

/// <summary>
/// Registers and unregisters genuine Windows Cloud Files API Sync Roots:
/// - Automatically uses `StorageProviderSyncRootManager` when running with Package Identity (MSIX / Sparse Package)
/// - Seamlessly falls back to direct `CfRegisterSyncRoot` + HKCU Explorer Navigation Pane CLSID pinning
///   when running as an unpackaged EXE (NO paid code-signing certificate or admin privileges required!)
/// - Cleanly unregisters everything on uninstall without ever deleting user files.
/// </summary>
public sealed class CloudSyncRootManager
{
    public static readonly Guid ProviderGuid = new("A4C7B831-9E12-4F55-B2D8-7C3F92A1E042");

    public async Task RegisterSyncRootAsync(
        CloudSyncRootConfig config,
        IEnumerable<string>? existingFolderSyncPaths = null,
        IEnumerable<char>? mountedVirtualDriveLetters = null)
    {
        if (!OperatingSystem.IsWindows())
            throw new PlatformNotSupportedException("Cloud Files API 仅在 Windows 10/11 上可用");

        var pathCheck = WindowsNtfsPathGuard.ValidateLocalSyncDirectory(
            config.LocalRootPath,
            existingSyncTaskPaths: existingFolderSyncPaths,
            mountedVirtualDriveLetters: mountedVirtualDriveLetters);
        if (!pathCheck.Valid)
            throw new InvalidOperationException(pathCheck.Reason ?? "云盘同步根目录路径无效");

        Directory.CreateDirectory(config.LocalRootPath);

        // 1. Try WinRT StorageProviderSyncRootManager first (gives native OneDrive-grade Explorer sidebar integration when packaged/sparse-packaged)
        if (await TryRegisterViaStorageProviderAsync(config))
        {
            DiagnosticLogger.Shared.Info("CloudFiles", $"Registered StorageProviderSyncRoot '{config.DisplayName}' at {config.LocalRootPath}");
            return;
        }

        // 2. Unpackaged EXE path: register genuine CFAPI sync root via cldapi.dll + pin to Explorer Navigation Pane via HKCU CLSID!
        RegisterViaCfApi(config);
        RegisterExplorerSidebarEntry(config);
        DiagnosticLogger.Shared.Info("CloudFiles", $"Registered unpackaged CFAPI SyncRoot '{config.DisplayName}' at {config.LocalRootPath}");
    }

    public void UnregisterSyncRoot(CloudSyncRootConfig config)
    {
        if (!OperatingSystem.IsWindows()) return;
        try { StorageProviderSyncRootManager.Unregister(config.SyncRootIdentifier); } catch { }
        try { _ = CfApiNative.CfUnregisterSyncRoot(config.LocalRootPath); } catch { }
        UnregisterExplorerSidebarEntry(config.Id);
        DiagnosticLogger.Shared.Info("CloudFiles", $"Unregistered CFAPI SyncRoot '{config.DisplayName}' at {config.LocalRootPath}");
    }

    private static async Task<bool> TryRegisterViaStorageProviderAsync(CloudSyncRootConfig config)
    {
        try
        {
            var folder = await StorageFolder.GetFolderFromPathAsync(config.LocalRootPath);
            var info = new StorageProviderSyncRootInfo
            {
                Id = config.SyncRootIdentifier,
                Path = folder,
                DisplayNameResource = config.DisplayName,
                IconResource = $"{Environment.ProcessPath},0",
                HydrationPolicy = StorageProviderHydrationPolicy.Full,
                HydrationPolicyModifier = StorageProviderHydrationPolicyModifier.StreamingAllowed
                    | StorageProviderHydrationPolicyModifier.AutoDehydrationAllowed,
                PopulationPolicy = StorageProviderPopulationPolicy.Full,
                InSyncPolicy = StorageProviderInSyncPolicy.FileCreationTime
                    | StorageProviderInSyncPolicy.DirectoryCreationTime
                    | StorageProviderInSyncPolicy.FileLastWriteTime,
                HardlinkPolicy = StorageProviderHardlinkPolicy.None,
                ShowSiblingsAsGroup = false,
                Version = "1.0.0",
                Context = Windows.Security.Cryptography.CryptographicBuffer.ConvertStringToBinary(
                    $"{config.SiteId:D}|{config.RemoteRootPath}",
                    Windows.Security.Cryptography.BinaryStringEncoding.Utf8)
            };
            StorageProviderSyncRootManager.Register(info);
            return true;
        }
        catch
        {
            // Expected on unpackaged EXE without sparse package identity; fall through to direct CfRegisterSyncRoot!
            return false;
        }
    }

    private static unsafe void RegisterViaCfApi(CloudSyncRootConfig config)
    {
        var providerNamePtr = Marshal.StringToHGlobalUni("OpenList Drive");
        var versionPtr = Marshal.StringToHGlobalUni("1.0.0");
        var identityBytes = Encoding.UTF8.GetBytes($"{config.SiteId:D}|{config.RemoteRootPath}");
        var identityPtr = Marshal.AllocHGlobal(identityBytes.Length);
        try
        {
            Marshal.Copy(identityBytes, 0, identityPtr, identityBytes.Length);
            var reg = new CfApiNative.CF_SYNC_REGISTRATION
            {
                StructSize = (uint)Marshal.SizeOf<CfApiNative.CF_SYNC_REGISTRATION>(),
                ProviderName = providerNamePtr,
                ProviderVersion = versionPtr,
                SyncRootIdentity = identityPtr,
                SyncRootIdentityLength = (uint)identityBytes.Length,
                ProviderId = ProviderGuid
            };
            var policies = new CfApiNative.CF_SYNC_POLICIES
            {
                StructSize = (uint)Marshal.SizeOf<CfApiNative.CF_SYNC_POLICIES>(),
                Hydration = new CfApiNative.CF_HYDRATION_POLICY
                {
                    Primary = CfApiNative.CF_HYDRATION_POLICY_PRIMARY.FULL,
                    Modifier = CfApiNative.CF_HYDRATION_POLICY_MODIFIER.STREAMING_ALLOWED
                        | CfApiNative.CF_HYDRATION_POLICY_MODIFIER.AUTO_DEHYDRATION_ALLOWED
                },
                Population = new CfApiNative.CF_POPULATION_POLICY
                {
                    Primary = CfApiNative.CF_POPULATION_POLICY_PRIMARY.FULL
                },
                InSync = CfApiNative.CF_INSYNC_POLICY.TRACK_FILE_LAST_WRITE_TIME
                    | CfApiNative.CF_INSYNC_POLICY.PRESERVE_INSYNC_FOR_SYNC_ENGINE,
                HardLink = CfApiNative.CF_HARDLINK_POLICY.NONE,
                PlaceholderManagement = CfApiNative.CF_PLACEHOLDER_MANAGEMENT_POLICY.DEFAULT
            };

            var hr = CfApiNative.CfRegisterSyncRoot(
                config.LocalRootPath,
                in reg,
                in policies,
                CfApiNative.CF_REGISTER_FLAGS.UPDATE | CfApiNative.CF_REGISTER_FLAGS.MARK_IN_SYNC_ON_ROOT);
            if (hr != CfApiNative.S_OK)
                Marshal.ThrowExceptionForHR(hr);
        }
        finally
        {
            Marshal.FreeHGlobal(providerNamePtr);
            Marshal.FreeHGlobal(versionPtr);
            Marshal.FreeHGlobal(identityPtr);
        }
    }

    /// <summary>
    /// Pins the registered CFAPI Sync Root into Windows File Explorer's left Navigation Pane under HKCU
    /// (zero admin privileges required; mirrors OneDrive / Dropbox sidebar integration for unpackaged EXEs).
    /// </summary>
    private static void RegisterExplorerSidebarEntry(CloudSyncRootConfig config)
    {
        var clsid = $"{{{config.Id:D}}}";
        var clsidPath = $@"Software\Classes\CLSID\{clsid}";
        using (var k = Registry.CurrentUser.CreateSubKey(clsidPath))
        {
            k.SetValue("", config.DisplayName);
            k.SetValue("System.IsPinnedToNameSpaceTree", 1, RegistryValueKind.DWord);
            k.SetValue("SortOrderIndex", 0x42, RegistryValueKind.DWord);
        }
        using (var icon = Registry.CurrentUser.CreateSubKey($@"{clsidPath}\DefaultIcon"))
            icon.SetValue("", $"{Environment.ProcessPath},0");
        using (var ip = Registry.CurrentUser.CreateSubKey($@"{clsidPath}\InProcServer32"))
            ip.SetValue("", @"%SystemRoot%\system32\shell32.dll", RegistryValueKind.ExpandString);
        using (var inst = Registry.CurrentUser.CreateSubKey($@"{clsidPath}\Instance"))
            inst.SetValue("CLSID", "{0E5AAE11-A475-4c5b-AB00-C66DE400274E}");
        using (var bag = Registry.CurrentUser.CreateSubKey($@"{clsidPath}\Instance\InitPropertyBag"))
        {
            bag.SetValue("Attributes", 0x11, RegistryValueKind.DWord);
            bag.SetValue("TargetFolderPath", config.LocalRootPath);
        }
        using (var sf = Registry.CurrentUser.CreateSubKey($@"{clsidPath}\ShellFolder"))
        {
            sf.SetValue("FolderValueFlags", 0x28, RegistryValueKind.DWord);
            sf.SetValue("Attributes", unchecked((int)0xF080004D), RegistryValueKind.DWord);
        }
        using (var ns = Registry.CurrentUser.CreateSubKey($@"Software\Microsoft\Windows\CurrentVersion\Explorer\Desktop\NameSpace\{clsid}"))
            ns.SetValue("", config.DisplayName);
        using (var hide = Registry.CurrentUser.CreateSubKey(@"Software\Microsoft\Windows\CurrentVersion\Explorer\HideDesktopIcons\NewStartPanel"))
            hide.SetValue(clsid, 1, RegistryValueKind.DWord);
    }

    private static void UnregisterExplorerSidebarEntry(Guid id)
    {
        var clsid = $"{{{id:D}}}";
        try { Registry.CurrentUser.DeleteSubKeyTree($@"Software\Classes\CLSID\{clsid}", throwOnMissingSubKey: false); } catch { }
        try { Registry.CurrentUser.DeleteSubKeyTree($@"Software\Microsoft\Windows\CurrentVersion\Explorer\Desktop\NameSpace\{clsid}", throwOnMissingSubKey: false); } catch { }
        try
        {
            using var hide = Registry.CurrentUser.OpenSubKey(@"Software\Microsoft\Windows\CurrentVersion\Explorer\HideDesktopIcons\NewStartPanel", writable: true);
            hide?.DeleteValue(clsid, throwOnMissingValue: false);
        }
        catch { }
    }
}
