using Microsoft.UI.Xaml;
using OpenListDrive.App.State;
using OpenListDrive.App.Tray;
using OpenListDrive.Core.Logging;
using OpenListDrive.Shell;

namespace OpenListDrive.App;

public partial class App : Application
{
    public static ShellCommandMessage? PendingInitialShellAction { get; set; }
    public static AppCoordinator Coordinator { get; private set; } = null!;
    public static MainWindow? MainAppWindow { get; private set; }

    private SystemTrayController? _tray;
    private CancellationTokenSource? _hangWatchdogCts;
    private bool _isExiting;
    private bool _closePromptOpen;

    public App()
    {
        InitializeComponent();
        InstallGlobalCrashHandlers();
        DiagnosticLogger.Shared.Info("Lifecycle", "OpenList Drive application starting");
        Coordinator = new AppCoordinator();
    }

    private void InstallGlobalCrashHandlers()
    {
        UnhandledException += (_, e) =>
        {
            DiagnosticLogger.Shared.WriteCrashReport("WinUI.UnhandledException", e.Exception, e.Message);
            e.Handled = true; // Prevent silent crash without writing diagnostics; keep logging alive!
        };
        AppDomain.CurrentDomain.UnhandledException += (_, e) =>
        {
            DiagnosticLogger.Shared.WriteCrashReport("AppDomain.UnhandledException", e.ExceptionObject as Exception, $"IsTerminating={e.IsTerminating}");
        };
        TaskScheduler.UnobservedTaskException += (_, e) =>
        {
            DiagnosticLogger.Shared.WriteCrashReport("TaskScheduler.UnobservedTaskException", e.Exception);
            e.SetObserved();
        };
    }

    private void StartUiHangWatchdog(MainWindow window)
    {
        _hangWatchdogCts?.Cancel();
        _hangWatchdogCts = new CancellationTokenSource();
        var ct = _hangWatchdogCts.Token;
        _ = Task.Run(async () =>
        {
            while (!ct.IsCancellationRequested)
            {
                await Task.Delay(4000, ct);
                if (ct.IsCancellationRequested) break;
                var pong = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);
                var enqueued = window.DispatcherQueue.TryEnqueue(() => pong.TrySetResult(true));
                if (!enqueued) continue;
                var completed = await Task.WhenAny(pong.Task, Task.Delay(5000, ct));
                if (completed != pong.Task && !ct.IsCancellationRequested)
                {
                    DiagnosticLogger.Shared.Warn("Watchdog", "UI thread did not respond within 5000ms (possible UI stall detected)");
                }
            }
        }, ct);
    }

    protected override void OnLaunched(LaunchActivatedEventArgs args)
    {
        MainAppWindow = new MainWindow(Coordinator);
        MainAppWindow.AppWindow.Closing += OnMainWindowClosing;
        StartUiHangWatchdog(MainAppWindow);

        _tray = new SystemTrayController(
            Coordinator,
            onShowWindow: ShowMainWindow,
            onOpenSettings: () =>
            {
                ShowMainWindow();
                MainAppWindow?.DispatcherQueue.TryEnqueue(() => MainAppWindow?.NavigateToTag("settings"));
            },
            onExitCompletely: ExitApplicationCompletely,
            onOpenTaskCenter: () =>
            {
                ShowMainWindow();
                MainAppWindow?.DispatcherQueue.TryEnqueue(() => MainAppWindow?.NavigateToTag("transfers"));
            });
        _tray.Initialize();

        if (!Program.StartMinimizedToTray)
        {
            MainAppWindow.Activate();
        }

        _ = Task.Run(async () =>
        {
            await Coordinator.BootstrapAsync();
            if (PendingInitialShellAction is { } pending)
            {
                PendingInitialShellAction = null;
                await Coordinator.HandleShellCommandAsync(pending);
            }
            // Silently warm persistent NAS connections (DSM + qBittorrent) in background without blocking local OpenList!
            var firstNas = Services.NasDeviceStore.Shared.Devices.FirstOrDefault();
            if (firstNas is not null)
            {
                _ = Services.NasSessionHub.Shared.EnsureDsmConnectedAsync(firstNas);
                _ = Services.NasSessionHub.Shared.EnsureQbConnectedAsync(firstNas);
            }
        });
    }

    public void ShowMainWindow()
    {
        MainAppWindow?.DispatcherQueue.TryEnqueue(() =>
        {
            MainAppWindow.ShowAndFocus();
        });
    }

    private void OnMainWindowClosing(Microsoft.UI.Windowing.AppWindow sender, Microsoft.UI.Windowing.AppWindowClosingEventArgs args)
    {
        if (_isExiting) return;
        args.Cancel = true;

        if (_closePromptOpen || MainAppWindow is null) return;
        _closePromptOpen = true;

        MainAppWindow.DispatcherQueue.TryEnqueue(async () =>
        {
            try
            {
                var dlg = new Microsoft.UI.Xaml.Controls.ContentDialog
                {
                    Title = "关闭 OpenList Drive",
                    Content = "请选择关闭方式：\n• 后台运行：最小化到系统托盘，保持云盘、虚拟磁盘、同步与本地 OpenList 服务运行（再次点击应用图标会直接唤起此窗口，不会发生端口冲突）。\n• 完全关闭：立即停止同步、安全卸载虚拟磁盘并彻底结束本地 OpenList 进程（释放 5244 端口）。",
                    PrimaryButtonText = "后台运行（最小化到托盘）",
                    SecondaryButtonText = "完全关闭全部进程",
                    CloseButtonText = "取消",
                    DefaultButton = Microsoft.UI.Xaml.Controls.ContentDialogButton.Primary,
                    XamlRoot = MainAppWindow.Content.XamlRoot
                };
                var res = await dlg.ShowAsync();
                if (res == Microsoft.UI.Xaml.Controls.ContentDialogResult.Primary)
                {
                    MainAppWindow.HideToTray();
                }
                else if (res == Microsoft.UI.Xaml.Controls.ContentDialogResult.Secondary)
                {
                    ExitApplicationCompletely();
                }
            }
            catch
            {
                MainAppWindow?.HideToTray();
            }
            finally
            {
                _closePromptOpen = false;
            }
        });
    }

    public void ExitApplicationCompletely()
    {
        if (_isExiting) return;
        _isExiting = true;
        _ = Task.Run(async () =>
        {
            _hangWatchdogCts?.Cancel();
            DiagnosticLogger.Shared.Info("Lifecycle", "User requested full exit; stopping all services and child processes");
            try { _tray?.Dispose(); } catch { }
            try { await Coordinator.ShutdownAsync(); } catch { }
            MainAppWindow?.DispatcherQueue.TryEnqueue(() =>
            {
                try { MainAppWindow.Close(); } catch { }
                Exit();
                Environment.Exit(0);
            });
            await Task.Delay(1500);
            Environment.Exit(0);
        });
    }
}
