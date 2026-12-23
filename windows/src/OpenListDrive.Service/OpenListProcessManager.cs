using System.Diagnostics;
using System.Net;
using System.Net.Sockets;
using System.Runtime.InteropServices;
using System.Text.Json;
using System.Text.Json.Nodes;
using OpenListDrive.Core.Logging;
using OpenListDrive.Core.Storage;

namespace OpenListDrive.Service;

public enum LocalServiceState { Stopped, Starting, Running, Stopping, Failed }

/// <summary>
/// Manages the bundled Windows `openlist.exe` child process independently of the UI window:
/// - Defaults strictly to 127.0.0.1 unless user explicitly enables LAN sharing
/// - Binds child `openlist.exe` to a Win32 Job Object (`KILL_ON_JOB_CLOSE`) so ZERO orphan processes can hold port 5244
/// - Cleans up stale managed `openlist.exe` PIDs from prior unclean shutdowns before port preflight
/// - Crash watchdog auto-recovery with exponential backoff
/// - Live stdout/stderr streaming & admin password init/reset
/// </summary>
public sealed class OpenListProcessManager : IDisposable
{
    private readonly AppDataContainer _container;
    private readonly string? _customBinaryPath;
    private readonly string _dataDir;
    private readonly string _pidFilePath;
    private readonly SemaphoreSlim _gate = new(1, 1);

    private Process? _process;
    private IntPtr _jobHandle = IntPtr.Zero;
    private volatile LocalServiceState _state = LocalServiceState.Stopped;
    private bool _intentionalStop;
    private int _crashRestartCount;
    private int _lastPort = 5244;
    private bool _lastAllowLan;
    private bool _autoRestartOnCrash = true;

    public OpenListConfigManager ConfigManager { get; }
    public LocalServiceState State => _state;
    public event Action<LocalServiceState>? StateChanged;
    public event Action<string>? LogLineReceived;

    public OpenListProcessManager(AppDataContainer container, string? customBinaryPath = null, string? customDataDir = null)
    {
        _container = container;
        _customBinaryPath = customBinaryPath;
        _dataDir = customDataDir ?? container.LocalOpenListDataDirectory;
        _pidFilePath = Path.Combine(container.LocalOpenListDirectory, "openlist.pid");
        Directory.CreateDirectory(_dataDir);
        ConfigManager = new OpenListConfigManager(_dataDir, container.BackupsDirectory);
    }

    public string ResolveBinaryPath()
    {
        if (!string.IsNullOrWhiteSpace(_customBinaryPath) && File.Exists(_customBinaryPath))
            return _customBinaryPath;

        var upgraded = Path.Combine(_container.KernelDirectory, "openlist.exe");
        if (File.Exists(upgraded)) return upgraded;

        var bundled = Path.Combine(AppContext.BaseDirectory, "Binaries", "openlist.exe");
        if (File.Exists(bundled)) return bundled;

        var rootBundled = Path.Combine(AppContext.BaseDirectory, "openlist.exe");
        if (File.Exists(rootBundled)) return rootBundled;

        var devVendor = Path.GetFullPath(Path.Combine(AppContext.BaseDirectory, "..", "..", "..", "..", "..", "Vendor", "openlist-win", "openlist.exe"));
        return devVendor;
    }

    public async Task<string> GetInstalledKernelVersionAsync(CancellationToken ct = default)
    {
        var bin = ResolveBinaryPath();
        if (!File.Exists(bin)) return "未安装";
        try
        {
            var psi = new ProcessStartInfo(bin, "version")
            {
                RedirectStandardOutput = true,
                RedirectStandardError = true,
                UseShellExecute = false,
                CreateNoWindow = true
            };
            using var p = Process.Start(psi);
            if (p is null) return "未知";
            var output = await p.StandardOutput.ReadToEndAsync(ct);
            await p.WaitForExitAsync(ct);
            foreach (var line in output.Split('\n'))
            {
                if (line.Trim().StartsWith("Version:", StringComparison.OrdinalIgnoreCase))
                    return line.Split(':', 2)[1].Trim();
            }
            return output.Trim().Split('\n').FirstOrDefault() ?? "未知";
        }
        catch { return "未知"; }
    }

    public async Task StartAsync(int port = 5244, bool allowLan = false, string? initialAdminPassword = null, bool autoRestartOnCrash = true, CancellationToken ct = default)
    {
        await _gate.WaitAsync(ct);
        try
        {
            if (_process is { HasExited: false } && _state == LocalServiceState.Running)
                return;

            var bin = ResolveBinaryPath();
            if (!File.Exists(bin))
                throw new FileNotFoundException($"找不到内置 OpenList 内核：{bin}");

            // Clean up any stale openlist.exe left over from an earlier unclean shutdown before checking port
            CleanupStaleManagedOpenListProcess();

            if (IsPortInUse(port))
                throw new InvalidOperationException($"端口 {port} 已被其他进程占用，请在设置中更换端口或停止占用进程");

            _intentionalStop = false;
            _lastPort = port;
            _lastAllowLan = allowLan;
            _autoRestartOnCrash = autoRestartOnCrash;
            SetState(LocalServiceState.Starting);

            EnsureConfigAddress(bin, port, allowLan, initialAdminPassword);

            var proc = SpawnOpenListServer(bin, initialAdminPassword);
            _process = proc;

            var ready = await WaitForHealthAsync(port, TimeSpan.FromSeconds(20), ct);
            if (!ready)
            {
                await KillProcessInternalAsync();
                SetState(LocalServiceState.Failed);
                throw new TimeoutException($"本地 OpenList 服务在端口 {port} 启动超时");
            }

            _crashRestartCount = 0;
            SetState(LocalServiceState.Running);
            DiagnosticLogger.Shared.Info("OpenListService", $"Started local openlist.exe PID={proc.Id} on {(allowLan ? "0.0.0.0" : "127.0.0.1")}:{port}");
        }
        finally { _gate.Release(); }
    }

    public async Task SetAdminPasswordAsync(string newPassword, CancellationToken ct = default)
    {
        await _gate.WaitAsync(ct);
        try
        {
            var bin = ResolveBinaryPath();
            await SetAdminPasswordInternalAsync(bin, newPassword, ct);
        }
        finally { _gate.Release(); }
    }

    public async Task StopAsync()
    {
        await _gate.WaitAsync();
        try
        {
            _intentionalStop = true;
            SetState(LocalServiceState.Stopping);
            await KillProcessInternalAsync();
            SetState(LocalServiceState.Stopped);
            DiagnosticLogger.Shared.Info("OpenListService", "Stopped local openlist.exe");
        }
        finally { _gate.Release(); }
    }

    public async Task RestartAsync(int port, bool allowLan, CancellationToken ct = default)
    {
        await StopAsync();
        await Task.Delay(300, ct);
        await StartAsync(port, allowLan, autoRestartOnCrash: _autoRestartOnCrash, ct: ct);
    }

    public void Dispose()
    {
        _intentionalStop = true;
        try { if (_process is { HasExited: false }) _process.Kill(entireProcessTree: true); } catch { }
        _process?.Dispose();
        if (_jobHandle != IntPtr.Zero)
        {
            CloseHandle(_jobHandle);
            _jobHandle = IntPtr.Zero;
        }
        try { if (File.Exists(_pidFilePath)) File.Delete(_pidFilePath); } catch { }
        _gate.Dispose();
    }

    private Process SpawnOpenListServer(string bin, string? initialAdminPassword = null)
    {
        var psi = new ProcessStartInfo(bin)
        {
            Arguments = $"server --data \"{_dataDir}\" --log-std",
            WorkingDirectory = Path.GetDirectoryName(bin)!,
            RedirectStandardOutput = true,
            RedirectStandardError = true,
            UseShellExecute = false,
            CreateNoWindow = true
        };
        if (!string.IsNullOrWhiteSpace(initialAdminPassword))
        {
            psi.Environment["OPENLIST_ADMIN_PASSWORD"] = initialAdminPassword;
        }
        var proc = new Process { StartInfo = psi, EnableRaisingEvents = true };
        proc.OutputDataReceived += (_, e) => { if (e.Data is not null) LogLineReceived?.Invoke(e.Data); };
        proc.ErrorDataReceived += (_, e) => { if (e.Data is not null) LogLineReceived?.Invoke(e.Data); };
        proc.Exited += (_, _) => OnProcessExited(proc);
        proc.Start();
        AssignToKillOnCloseJob(proc);
        try { File.WriteAllText(_pidFilePath, proc.Id.ToString()); } catch { }
        proc.BeginOutputReadLine();
        proc.BeginErrorReadLine();
        return proc;
    }

    private void CleanupStaleManagedOpenListProcess()
    {
        if (!File.Exists(_pidFilePath)) return;
        try
        {
            var text = File.ReadAllText(_pidFilePath).Trim();
            if (int.TryParse(text, out var pid) && pid > 0)
            {
                try
                {
                    using var existing = Process.GetProcessById(pid);
                    if (!existing.HasExited && existing.ProcessName.Equals("openlist", StringComparison.OrdinalIgnoreCase))
                    {
                        DiagnosticLogger.Shared.Warn("OpenListService", $"Cleaning up stale openlist.exe PID={pid}");
                        existing.Kill(entireProcessTree: true);
                        existing.WaitForExit(3000);
                    }
                }
                catch { }
            }
            File.Delete(_pidFilePath);
        }
        catch { }
    }

    private void AssignToKillOnCloseJob(Process proc)
    {
        if (!OperatingSystem.IsWindows()) return;
        try
        {
            if (_jobHandle == IntPtr.Zero)
            {
                _jobHandle = CreateJobObjectW(IntPtr.Zero, null);
                if (_jobHandle != IntPtr.Zero)
                {
                    var info = new JOBOBJECT_EXTENDED_LIMIT_INFORMATION();
                    info.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
                    var len = Marshal.SizeOf<JOBOBJECT_EXTENDED_LIMIT_INFORMATION>();
                    var ptr = Marshal.AllocHGlobal(len);
                    try
                    {
                        Marshal.StructureToPtr(info, ptr, false);
                        SetInformationJobObject(_jobHandle, JobObjectExtendedLimitInformation, ptr, (uint)len);
                    }
                    finally { Marshal.FreeHGlobal(ptr); }
                }
            }
            if (_jobHandle != IntPtr.Zero)
                AssignProcessToJobObject(_jobHandle, proc.Handle);
        }
        catch { }
    }

    private const int JobObjectExtendedLimitInformation = 9;
    private const uint JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE = 0x2000;

    [StructLayout(LayoutKind.Sequential)]
    private struct JOBOBJECT_BASIC_LIMIT_INFORMATION
    {
        public long PerProcessUserTimeLimit;
        public long PerJobUserTimeLimit;
        public uint LimitFlags;
        public UIntPtr MinimumWorkingSetSize;
        public UIntPtr MaximumWorkingSetSize;
        public uint ActiveProcessLimit;
        public UIntPtr Affinity;
        public uint PriorityClass;
        public uint SchedulingClass;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct IO_COUNTERS
    {
        public ulong ReadOperationCount;
        public ulong WriteOperationCount;
        public ulong OtherOperationCount;
        public ulong ReadTransferCount;
        public ulong WriteTransferCount;
        public ulong OtherTransferCount;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct JOBOBJECT_EXTENDED_LIMIT_INFORMATION
    {
        public JOBOBJECT_BASIC_LIMIT_INFORMATION BasicLimitInformation;
        public IO_COUNTERS IoInfo;
        public UIntPtr ProcessMemoryLimit;
        public UIntPtr JobMemoryLimit;
        public UIntPtr PeakProcessMemoryUsed;
        public UIntPtr PeakJobMemoryUsed;
    }

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode)] private static extern IntPtr CreateJobObjectW(IntPtr lpJobAttributes, string? lpName);
    [DllImport("kernel32.dll")] private static extern bool SetInformationJobObject(IntPtr hJob, int infoClass, IntPtr lpJobObjectInfo, uint cbJobObjectInfoLength);
    [DllImport("kernel32.dll")] private static extern bool AssignProcessToJobObject(IntPtr hJob, IntPtr hProcess);
    [DllImport("kernel32.dll")] private static extern bool CloseHandle(IntPtr hObject);

    private void OnProcessExited(Process exitedProc)
    {
        if (_intentionalStop) return;
        SetState(LocalServiceState.Failed);
        DiagnosticLogger.Shared.Warn("OpenListService", $"Local openlist.exe exited unexpectedly with code {exitedProc.ExitCode}");

        if (_autoRestartOnCrash && _crashRestartCount < 5)
        {
            _crashRestartCount++;
            var backoffSec = Math.Min(30, _crashRestartCount * 3);
            LogLineReceived?.Invoke($"[Watchdog] 本地 OpenList 进程异常退出，将在 {backoffSec} 秒后自动重启（第 {_crashRestartCount}/5 次）…");
            _ = Task.Run(async () =>
            {
                await Task.Delay(TimeSpan.FromSeconds(backoffSec));
                if (!_intentionalStop)
                {
                    try { await StartAsync(_lastPort, _lastAllowLan, autoRestartOnCrash: _autoRestartOnCrash); }
                    catch (Exception ex) { LogLineReceived?.Invoke($"[Watchdog] 自动重启失败：{ex.Message}"); }
                }
            });
        }
    }

    private async Task SetAdminPasswordInternalAsync(string bin, string password, CancellationToken ct)
    {
        var psi = new ProcessStartInfo(bin)
        {
            Arguments = $"admin set \"{password.Replace("\"", "\\\"")}\" --data \"{_dataDir}\"",
            RedirectStandardOutput = true,
            RedirectStandardError = true,
            UseShellExecute = false,
            CreateNoWindow = true
        };
        using var p = Process.Start(psi) ?? throw new InvalidOperationException("无法启动 openlist admin set");
        await p.WaitForExitAsync(ct);
    }

    private void EnsureConfigAddress(string bin, int port, bool allowLan, string? initialAdminPassword)
    {
        Directory.CreateDirectory(_dataDir);
        var cfgPath = Path.Combine(_dataDir, "config.json");

        // Let openlist.exe bootstrap a complete config.json + data.db BEFORE patching bind address/port,
        // and apply initialAdminPassword while no server process holds an exclusive SQLite lock on Windows!
        if (!File.Exists(cfgPath))
        {
            var initArgs = !string.IsNullOrWhiteSpace(initialAdminPassword)
                ? $"admin set \"{initialAdminPassword.Replace("\"", "\\\"")}\" --data \"{_dataDir}\""
                : $"admin --data \"{_dataDir}\"";
            var initPsi = new ProcessStartInfo(bin, initArgs)
            {
                WorkingDirectory = Path.GetDirectoryName(bin)!,
                RedirectStandardOutput = true,
                RedirectStandardError = true,
                UseShellExecute = false,
                CreateNoWindow = true
            };
            if (!string.IsNullOrWhiteSpace(initialAdminPassword))
                initPsi.Environment["OPENLIST_ADMIN_PASSWORD"] = initialAdminPassword;
            using var p = Process.Start(initPsi);
            p?.WaitForExit(15000);
        }
        else if (!string.IsNullOrWhiteSpace(initialAdminPassword))
        {
            var setPsi = new ProcessStartInfo(bin, $"admin set \"{initialAdminPassword.Replace("\"", "\\\"")}\" --data \"{_dataDir}\"")
            {
                WorkingDirectory = Path.GetDirectoryName(bin)!,
                RedirectStandardOutput = true,
                RedirectStandardError = true,
                UseShellExecute = false,
                CreateNoWindow = true
            };
            using var p = Process.Start(setPsi);
            p?.WaitForExit(15000);
        }

        var bindAddr = allowLan ? "0.0.0.0" : "127.0.0.1";
        JsonObject root;
        if (File.Exists(cfgPath))
        {
            root = JsonNode.Parse(File.ReadAllText(cfgPath))?.AsObject() ?? new JsonObject();
        }
        else
        {
            root = new JsonObject
            {
                ["force"] = false,
                ["scheme"] = new JsonObject()
            };
        }
        var scheme = root["scheme"]?.AsObject() ?? new JsonObject();
        scheme["address"] = bindAddr;
        scheme["http_port"] = port;
        if (scheme["https_port"] is null) scheme["https_port"] = -1;
        root["scheme"] = scheme;
        File.WriteAllText(cfgPath, root.ToJsonString(new JsonSerializerOptions { WriteIndented = true }));
    }

    private static async Task<bool> WaitForHealthAsync(int port, TimeSpan timeout, CancellationToken ct)
    {
        using var http = new HttpClient { Timeout = TimeSpan.FromSeconds(2) };
        var deadline = DateTimeOffset.UtcNow + timeout;
        while (DateTimeOffset.UtcNow < deadline && !ct.IsCancellationRequested)
        {
            try
            {
                var resp = await http.GetStringAsync($"http://127.0.0.1:{port}/ping", ct);
                if (resp.Trim().Equals("pong", StringComparison.OrdinalIgnoreCase))
                    return true;
            }
            catch { }
            await Task.Delay(250, ct);
        }
        return false;
    }

    private async Task KillProcessInternalAsync()
    {
        if (_process is null) return;
        try
        {
            if (!_process.HasExited)
            {
                _process.Kill(entireProcessTree: true);
                using var cts = new CancellationTokenSource(TimeSpan.FromSeconds(5));
                await _process.WaitForExitAsync(cts.Token);
            }
        }
        catch { }
        finally
        {
            _process.Dispose();
            _process = null;
        }
    }

    public static bool IsPortInUse(int port)
    {
        try
        {
            using var listener = new TcpListener(IPAddress.Loopback, port);
            listener.Start();
            listener.Stop();
            return false;
        }
        catch { return true; }
    }

    private void SetState(LocalServiceState next)
    {
        _state = next;
        StateChanged?.Invoke(next);
    }
}
