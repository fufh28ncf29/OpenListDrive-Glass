using System.Runtime.InteropServices;

namespace OpenListDrive.Shell;

/// <summary>
/// Windows 11 Modern Context Menu (`IExplorerCommand`) COM interface definition for
/// Sparse Package / MSIX deployment (packaged identity enables top-level Windows 11 menu placement).
/// Unpackaged EXE builds automatically use <see cref="ExplorerCommandRegistry"/> under HKCU with zero signing required.
/// </summary>
[ComImport]
[InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
[Guid("A08CE4D0-FA25-44AB-B57C-C7B1C323E0B9")]
public interface IExplorerCommand
{
    [PreserveSig] int GetTitle(IntPtr psiItemArray, [MarshalAs(UnmanagedType.LPWStr)] out string? ppszName);
    [PreserveSig] int GetIcon(IntPtr psiItemArray, [MarshalAs(UnmanagedType.LPWStr)] out string? ppszIcon);
    [PreserveSig] int GetToolTip(IntPtr psiItemArray, [MarshalAs(UnmanagedType.LPWStr)] out string? ppszInfotip);
    [PreserveSig] int GetCanonicalName(out Guid pguidCommandName);
    [PreserveSig] int GetState(IntPtr psiItemArray, bool fOkToBeSlow, out uint pCmdState);
    [PreserveSig] int Invoke(IntPtr psiItemArray, IntPtr pbc);
    [PreserveSig] int GetFlags(out uint pFlags);
    [PreserveSig] int EnumSubCommands(out IntPtr ppEnum);
}

[ComVisible(true)]
[Guid("B9E51F22-8C43-4D6A-A14E-9D71E4C52001")]
public sealed class OpenListModernExplorerCommand : IExplorerCommand
{
    private const uint ECS_ENABLED = 0x0;
    private const uint ECF_HASSUBCOMMANDS = 0x1;

    public int GetTitle(IntPtr psiItemArray, out string? ppszName)
    {
        ppszName = "OpenList Drive";
        return 0;
    }

    public int GetIcon(IntPtr psiItemArray, out string? ppszIcon)
    {
        ppszIcon = $"{Environment.ProcessPath},0";
        return 0;
    }

    public int GetToolTip(IntPtr psiItemArray, out string? ppszInfotip)
    {
        ppszInfotip = "同步、分享或上传到 OpenList 云盘";
        return 0;
    }

    public int GetCanonicalName(out Guid pguidCommandName)
    {
        pguidCommandName = new Guid("B9E51F22-8C43-4D6A-A14E-9D71E4C52001");
        return 0;
    }

    public int GetState(IntPtr psiItemArray, bool fOkToBeSlow, out uint pCmdState)
    {
        // Strictly O(1) non-blocking check — NEVER performs network I/O inside Explorer!
        pCmdState = ECS_ENABLED;
        return 0;
    }

    public int Invoke(IntPtr psiItemArray, IntPtr pbc)
    {
        _ = ShellIpcBridge.SendCommandAsync(new ShellCommandMessage(
            ShellVerbAction.OpenCloudLocation, "", DateTimeOffset.UtcNow));
        return 0;
    }

    public int GetFlags(out uint pFlags)
    {
        pFlags = ECF_HASSUBCOMMANDS;
        return 0;
    }

    public int EnumSubCommands(out IntPtr ppEnum)
    {
        ppEnum = IntPtr.Zero;
        return 1; // S_FALSE until Sparse Package subcommand enumerator is registered
    }
}
