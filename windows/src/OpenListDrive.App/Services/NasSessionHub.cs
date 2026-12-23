using OpenListDrive.SDK;
using OpenListDrive.SDK.LanStash;

namespace OpenListDrive.App.Services;

/// <summary>
/// App-lifetime persistent NAS connection hub so DSM, qBittorrent, and Tailscale sessions stay alive
/// across page switches, auto-connect silently on entry/tab switch, and auto-recover if SID expires.
/// Never blocks local OpenList startup or file browsing when NAS is offline.
/// </summary>
public sealed class NasSessionHub
{
    public static NasSessionHub Shared { get; } = new();

    public NasMultiServiceClient NasClient { get; } = new();
    public LanStashDsmClient DsmClient { get; } = new();

    private readonly SemaphoreSlim _dsmConnectGate = new(1, 1);
    private readonly SemaphoreSlim _qbConnectGate = new(1, 1);

    public string ActiveDeviceId { get; private set; } = "";
    public string ActiveQbBaseUrl { get; private set; } = "";
    public string ActiveQbStatus { get; private set; } = "未连接 qBittorrent";
    public string ActiveDsmStatus { get; private set; } = "等待自动连接 DSM…";
    public string ActiveRouteBadge { get; private set; } = "未配置 NAS";

    public void InvalidateForDevice(string deviceId)
    {
        if (ActiveDeviceId == deviceId)
        {
            ActiveQbBaseUrl = "";
            ActiveQbStatus = "配置已更新，正在重连…";
            ActiveDsmStatus = "配置已更新，正在重连…";
        }
    }

    public async Task<(bool Ok, bool OtpRequired, string Status)> EnsureDsmConnectedAsync(
        NasDeviceConfig device,
        string? otpCode = null,
        bool forceReconnect = false,
        CancellationToken ct = default)
    {
        if (!forceReconnect && ActiveDeviceId == device.DeviceId && DsmClient.Session is not null)
            return (true, false, ActiveDsmStatus);

        await _dsmConnectGate.WaitAsync(ct);
        try
        {
            if (!forceReconnect && ActiveDeviceId == device.DeviceId && DsmClient.Session is not null)
                return (true, false, ActiveDsmStatus);

            var hasAddr = !string.IsNullOrWhiteSpace(device.DsmLanUrl)
                       || !string.IsNullOrWhiteSpace(device.DsmTailscaleUrl)
                       || !string.IsNullOrWhiteSpace(device.DsmQuickConnectId);
            if (!hasAddr)
            {
                ActiveDsmStatus = "未配置 DSM 地址或 QuickConnect ID";
                return (false, false, ActiveDsmStatus);
            }

            var pwd = NasDeviceStore.UnprotectSecret(device.DsmPasswordProtected);
            var lan = NasDeviceStore.NormalizeUrl(device.DsmLanUrl);
            var ts = NasDeviceStore.NormalizeUrl(device.DsmTailscaleUrl);

            var (ok, otpRequired, msg) = await DsmClient.ConnectAndLoginAsync(
                lan, ts, device.DsmQuickConnectId, device.DsmUsername, pwd, otpCode, device.DsmDeviceId, ct);

            ActiveDeviceId = device.DeviceId;
            ActiveDsmStatus = msg;
            if (ok && !string.IsNullOrWhiteSpace(DsmClient.Session?.DeviceId) && DsmClient.Session.DeviceId != device.DsmDeviceId)
            {
                device.DsmDeviceId = DsmClient.Session.DeviceId;
                NasDeviceStore.Shared.Upsert(device);
            }
            return (ok, otpRequired, msg);
        }
        finally
        {
            _dsmConnectGate.Release();
        }
    }

    public async Task<(bool Ok, string BaseUrl, string Status)> EnsureQbConnectedAsync(
        NasDeviceConfig device,
        bool forceReconnect = false,
        CancellationToken ct = default)
    {
        if (!forceReconnect && ActiveDeviceId == device.DeviceId && !string.IsNullOrWhiteSpace(ActiveQbBaseUrl))
            return (true, ActiveQbBaseUrl, ActiveQbStatus);

        await _qbConnectGate.WaitAsync(ct);
        try
        {
            if (!forceReconnect && ActiveDeviceId == device.DeviceId && !string.IsNullOrWhiteSpace(ActiveQbBaseUrl))
                return (true, ActiveQbBaseUrl, ActiveQbStatus);

            var eps = NasDeviceStore.BuildEndpoints("qb", device.QbLanUrl, device.QbTailscaleUrl);
            if (eps.Count == 0)
            {
                ActiveQbStatus = "请先在「配置 NAS」填写 qBittorrent 地址（例如 http://192.168.0.2:8080）";
                return (false, "", ActiveQbStatus);
            }

            var pwd = NasDeviceStore.UnprotectSecret(device.QbPasswordProtected);
            string lastErr = "";
            foreach (var ep in eps)
            {
                var (ok, _, _, msg) = await NasClient.LoginQbittorrentAsync(ep.BaseUrl, device.QbUsername, pwd, ct);
                if (ok)
                {
                    ActiveDeviceId = device.DeviceId;
                    ActiveQbBaseUrl = ep.BaseUrl;
                    ActiveQbStatus = $"{msg} · 线路：{(ep.Kind == NasEndpointKind.Lan ? "局域网" : "Tailscale")}";
                    return (true, ep.BaseUrl, ActiveQbStatus);
                }
                lastErr = msg;
            }
            ActiveQbStatus = string.IsNullOrWhiteSpace(lastErr) ? "qBittorrent 不可达" : lastErr;
            return (false, "", ActiveQbStatus);
        }
        finally
        {
            _qbConnectGate.Release();
        }
    }
}
