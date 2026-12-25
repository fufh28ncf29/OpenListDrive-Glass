using System.Runtime.InteropServices;
using OpenListDrive.App.State;
using OpenListDrive.Core.Models;
using OpenListDrive.Service;

namespace OpenListDrive.App.Tray;

/// <summary>
/// Pure Win32 native System Tray Control Center (`Shell_NotifyIconW` + `TrackPopupMenu`)
/// requiring zero third-party tray packages. Keeps OpenList Drive accessible when the main window is closed.
/// </summary>
public sealed class SystemTrayController : IDisposable
{
    private const uint WM_APP_TRAY = 0x8000 + 1;
    private const uint WM_LBUTTONDBLCLK = 0x0203;
    private const uint WM_RBUTTONUP = 0x0205;
    private const uint NIM_ADD = 0x00000000;
    private const uint NIM_MODIFY = 0x00000001;
    private const uint NIM_DELETE = 0x00000002;
    private const uint NIF_MESSAGE = 0x00000001;
    private const uint NIF_ICON = 0x00000002;
    private const uint NIF_TIP = 0x00000004;
    private const uint TPM_RIGHTBUTTON = 0x0002;
    private const uint TPM_RETURNCMD = 0x0100;
    private const uint MF_STRING = 0x0000;
    private const uint MF_SEPARATOR = 0x0800;
    private const uint MF_DISABLED = 0x0002;
    private const uint MF_GRAYED = 0x0001;

    private const uint CMD_OPEN = 1001;
    private const uint CMD_OPEN_CLOUD = 1002;
    private const uint CMD_TOGGLE_SYNC = 1003;
    private const uint CMD_SYNC_NOW = 1004;
    private const uint CMD_TOGGLE_LOCAL_SVC = 1005;
    private const uint CMD_OPEN_ADMIN = 1006;
    private const uint CMD_SETTINGS = 1007;
    private const uint CMD_EXIT = 1008;
    private const uint CMD_EXPORT_LOGS = 1009;
    private const uint CMD_OPEN_TASKS = 1010;

    private readonly AppCoordinator _coordinator;
    private readonly Action _onShowWindow;
    private readonly Action _onOpenSettings;
    private readonly Action _onExitCompletely;
    private readonly Action? _onOpenTaskCenter;

    private IntPtr _hwnd;
    private IntPtr _trayIcon;
    private bool _ownsTrayIcon;
    private WndProcDelegate? _wndProc;
    private bool _iconAdded;

    [UnmanagedFunctionPointer(CallingConvention.StdCall)]
    private delegate IntPtr WndProcDelegate(IntPtr hwnd, uint msg, IntPtr wParam, IntPtr lParam);

    public SystemTrayController(
        AppCoordinator coordinator,
        Action onShowWindow,
        Action onOpenSettings,
        Action onExitCompletely,
        Action? onOpenTaskCenter = null)
    {
        _coordinator = coordinator;
        _onShowWindow = onShowWindow;
        _onOpenSettings = onOpenSettings;
        _onExitCompletely = onExitCompletely;
        _onOpenTaskCenter = onOpenTaskCenter;
    }

    public void Initialize()
    {
        if (!OperatingSystem.IsWindows()) return;
        _wndProc = WindowProc;
        var cls = new WNDCLASSW
        {
            lpfnWndProc = Marshal.GetFunctionPointerForDelegate(_wndProc),
            lpszClassName = "OpenListDriveTrayHostWnd"
        };
        RegisterClassW(ref cls);
        _hwnd = CreateWindowExW(0, cls.lpszClassName, "OpenListDriveTray", 0, 0, 0, 0, 0, IntPtr.Zero, IntPtr.Zero, IntPtr.Zero, IntPtr.Zero);
        if (_hwnd == IntPtr.Zero) return;

        var nid = BuildNotifyIconData("OpenList Drive — 就绪");
        _iconAdded = Shell_NotifyIconW(NIM_ADD, ref nid);

        _coordinator.StateChanged += () => UpdateTooltip();
    }

    public void UpdateTooltip()
    {
        if (!_iconAdded || _hwnd == IntPtr.Zero) return;
        var active = _coordinator.ActiveTransferCount;
        var tip = active > 0
            ? $"OpenList Drive · 执行中 {active} 项任务 · ↑ {FormatBytes((long)_coordinator.UploadSpeedBps)}/s"
            : $"OpenList Drive · {_coordinator.SyncStatusDisplay} · 挂载 {_coordinator.VirtualDriveManager.ActiveMounts.Count} 盘";
        var nid = BuildNotifyIconData(tip);
        Shell_NotifyIconW(NIM_MODIFY, ref nid);
    }

    private IntPtr ResolveTrayIcon()
    {
        if (_trayIcon != IntPtr.Zero)
            return _trayIcon;

        var iconPath = Path.Combine(AppContext.BaseDirectory, "Assets", "OpenListDrive.ico");
        if (File.Exists(iconPath))
        {
            const uint IMAGE_ICON = 1;
            const uint LR_LOADFROMFILE = 0x0010;
            const uint LR_DEFAULTSIZE = 0x0040;
            var loaded = LoadImageW(IntPtr.Zero, iconPath, IMAGE_ICON, 0, 0, LR_LOADFROMFILE | LR_DEFAULTSIZE);
            if (loaded != IntPtr.Zero)
            {
                _trayIcon = loaded;
                _ownsTrayIcon = true;
                return _trayIcon;
            }
        }

        var exePath = Environment.ProcessPath;
        if (!string.IsNullOrEmpty(exePath))
        {
            var smallIcons = new IntPtr[1];
            if (ExtractIconExW(exePath, 0, null, smallIcons, 1) > 0 && smallIcons[0] != IntPtr.Zero)
            {
                _trayIcon = smallIcons[0];
                _ownsTrayIcon = true;
                return _trayIcon;
            }
        }

        _trayIcon = LoadIconW(IntPtr.Zero, new IntPtr(32512)); // IDI_APPLICATION fallback
        _ownsTrayIcon = false;
        return _trayIcon;
    }

    private NOTIFYICONDATAW BuildNotifyIconData(string tip)
    {
        var icon = ResolveTrayIcon();
        return new NOTIFYICONDATAW
        {
            cbSize = (uint)Marshal.SizeOf<NOTIFYICONDATAW>(),
            hWnd = _hwnd,
            uID = 1,
            uFlags = NIF_MESSAGE | NIF_ICON | NIF_TIP,
            uCallbackMessage = WM_APP_TRAY,
            hIcon = icon,
            szTip = tip.Length > 120 ? tip[..120] : tip
        };
    }

    private IntPtr WindowProc(IntPtr hwnd, uint msg, IntPtr wParam, IntPtr lParam)
    {
        if (msg == WM_APP_TRAY)
        {
            var ev = (uint)(lParam.ToInt64() & 0xFFFF);
            if (ev == WM_LBUTTONDBLCLK)
            {
                _onShowWindow();
                return IntPtr.Zero;
            }
            if (ev == WM_RBUTTONUP)
            {
                ShowContextMenu();
                return IntPtr.Zero;
            }
        }
        return DefWindowProcW(hwnd, msg, wParam, lParam);
    }

    private void ShowContextMenu()
    {
        var menu = CreatePopupMenu();
        if (menu == IntPtr.Zero) return;
        try
        {
            var svcText = _coordinator.LocalServiceState == LocalServiceState.Running ? "本地 OpenList：运行中" : "本地 OpenList：已停止";
            AppendMenuW(menu, MF_STRING | MF_DISABLED | MF_GRAYED, 0, $"状态：{_coordinator.SyncStatusDisplay} | {svcText}");
            var active = _coordinator.ActiveTransferCount;
            AppendMenuW(menu, MF_STRING | MF_DISABLED | MF_GRAYED, 0,
                $"任务：{active} 项进行中 | ↑ {FormatBytes((long)_coordinator.UploadSpeedBps)}/s  ↓ {FormatBytes((long)_coordinator.DownloadSpeedBps)}/s");
            AppendMenuW(menu, MF_SEPARATOR, 0, "");
            AppendMenuW(menu, MF_STRING, CMD_OPEN, "打开 OpenList Drive 主窗口");
            AppendMenuW(menu, MF_STRING, CMD_OPEN_TASKS, active > 0 ? $"查看统一任务中心 ({active} 项进行中)" : "查看统一任务中心");
            AppendMenuW(menu, MF_STRING, CMD_OPEN_CLOUD, "在资源管理器中打开云盘 / 同步目录");
            AppendMenuW(menu, MF_SEPARATOR, 0, "");
            AppendMenuW(menu, MF_STRING, CMD_TOGGLE_SYNC, _coordinator.SyncStatus == SyncEngineStatus.PausedByUser ? "恢复同步引擎" : "暂停同步引擎");
            AppendMenuW(menu, MF_STRING, CMD_SYNC_NOW, "立即同步全部目录任务");
            AppendMenuW(menu, MF_STRING, CMD_TOGGLE_LOCAL_SVC, _coordinator.LocalServiceState == LocalServiceState.Running ? "停止本地 OpenList 服务" : "启动本地 OpenList 服务");
            AppendMenuW(menu, MF_STRING, CMD_OPEN_ADMIN, "在浏览器打开 OpenList 管理后台");
            AppendMenuW(menu, MF_STRING, CMD_EXPORT_LOGS, "导出诊断运行日志包到桌面 (.zip)");
            AppendMenuW(menu, MF_SEPARATOR, 0, "");
            AppendMenuW(menu, MF_STRING, CMD_SETTINGS, "设置…");
            AppendMenuW(menu, MF_STRING, CMD_EXIT, "完全退出 OpenList Drive");

            GetCursorPos(out var pt);
            SetForegroundWindow(_hwnd);
            var cmd = TrackPopupMenu(menu, TPM_RIGHTBUTTON | TPM_RETURNCMD, pt.X, pt.Y, 0, _hwnd, IntPtr.Zero);
            switch (cmd)
            {
                case CMD_OPEN: _onShowWindow(); break;
                case CMD_OPEN_TASKS: (_onOpenTaskCenter ?? _onShowWindow)(); break;
                case CMD_OPEN_CLOUD: _coordinator.OpenPrimaryDriveInExplorer(); break;
                case CMD_TOGGLE_SYNC: _coordinator.TogglePauseSync(); break;
                case CMD_SYNC_NOW: _ = Task.Run(() => _coordinator.TriggerManualSyncAllAsync()); break;
                case CMD_TOGGLE_LOCAL_SVC:
                    _ = Task.Run(async () =>
                    {
                        if (_coordinator.LocalServiceState == LocalServiceState.Running) await _coordinator.StopLocalOpenListAsync();
                        else await _coordinator.StartLocalOpenListAsync();
                    });
                    break;
                case CMD_OPEN_ADMIN: _coordinator.OpenWebAdmin(); break;
                case CMD_EXPORT_LOGS:
                    _ = Task.Run(async () =>
                    {
                        try
                        {
                            var zip = await _coordinator.ExportDiagnosticBundleToDesktopAsync().ConfigureAwait(false);
                            System.Diagnostics.Process.Start(new System.Diagnostics.ProcessStartInfo("explorer.exe", $"/select,\"{zip}\"") { UseShellExecute = true });
                        }
                        catch (Exception ex)
                        {
                            OpenListDrive.Core.Logging.DiagnosticLogger.Shared.Warn("Diagnostics", $"Tray export failed: {ex.Message}");
                        }
                    });
                    break;
                case CMD_SETTINGS: _onOpenSettings(); break;
                case CMD_EXIT: _onExitCompletely(); break;
            }
        }
        finally
        {
            DestroyMenu(menu);
        }
    }

    private static string FormatBytes(long b)
    {
        if (b < 1024) return $"{b} B";
        if (b < 1024 * 1024) return $"{b / 1024.0:F1} KB";
        return $"{b / (1024.0 * 1024.0):F1} MB";
    }

    public void Dispose()
    {
        if (_iconAdded && _hwnd != IntPtr.Zero)
        {
            var nid = BuildNotifyIconData("");
            Shell_NotifyIconW(NIM_DELETE, ref nid);
            _iconAdded = false;
        }
        if (_hwnd != IntPtr.Zero)
        {
            DestroyWindow(_hwnd);
            _hwnd = IntPtr.Zero;
        }
        if (_ownsTrayIcon && _trayIcon != IntPtr.Zero)
        {
            DestroyIcon(_trayIcon);
            _trayIcon = IntPtr.Zero;
            _ownsTrayIcon = false;
        }
    }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct NOTIFYICONDATAW
    {
        public uint cbSize;
        public IntPtr hWnd;
        public uint uID;
        public uint uFlags;
        public uint uCallbackMessage;
        public IntPtr hIcon;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)]
        public string szTip;
    }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct WNDCLASSW
    {
        public uint style;
        public IntPtr lpfnWndProc;
        public int cbClsExtra;
        public int cbWndExtra;
        public IntPtr hInstance;
        public IntPtr hIcon;
        public IntPtr hCursor;
        public IntPtr hbrBackground;
        public string? lpszMenuName;
        public string lpszClassName;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct POINT { public int X; public int Y; }

    [DllImport("shell32.dll", CharSet = CharSet.Unicode)] private static extern bool Shell_NotifyIconW(uint dwMessage, ref NOTIFYICONDATAW lpData);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] private static extern ushort RegisterClassW(ref WNDCLASSW lpWndClass);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] private static extern IntPtr CreateWindowExW(uint exStyle, string className, string windowName, uint style, int x, int y, int w, int h, IntPtr parent, IntPtr menu, IntPtr inst, IntPtr param);
    [DllImport("user32.dll")] private static extern bool DestroyWindow(IntPtr hwnd);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] private static extern IntPtr DefWindowProcW(IntPtr hwnd, uint msg, IntPtr wParam, IntPtr lParam);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] private static extern IntPtr LoadIconW(IntPtr hInstance, IntPtr lpIconName);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] private static extern IntPtr LoadImageW(IntPtr hInst, string name, uint type, int cx, int cy, uint fuLoad);
    [DllImport("user32.dll")] private static extern bool DestroyIcon(IntPtr hIcon);
    [DllImport("shell32.dll", CharSet = CharSet.Unicode)] private static extern uint ExtractIconExW(string lpszFile, int nIconIndex, IntPtr[]? phiconLarge, IntPtr[]? phiconSmall, uint nIcons);
    [DllImport("user32.dll")] private static extern IntPtr CreatePopupMenu();
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] private static extern bool AppendMenuW(IntPtr hMenu, uint uFlags, uint uIDNewItem, string lpNewItem);
    [DllImport("user32.dll")] private static extern bool DestroyMenu(IntPtr hMenu);
    [DllImport("user32.dll")] private static extern bool GetCursorPos(out POINT lpPoint);
    [DllImport("user32.dll")] private static extern bool SetForegroundWindow(IntPtr hWnd);
    [DllImport("user32.dll")] private static extern uint TrackPopupMenu(IntPtr hMenu, uint uFlags, int x, int y, int nReserved, IntPtr hWnd, IntPtr prcRect);
}
