// Ported & adapted from LanStash (yuangy1995/dsm-native-client @ 8f9a15cca87017a14b08fe8809e195097c491e20)
// Upstream:
// - windows/src/LanStash.Infrastructure/Authentication/DsmApiClient.Authentication.cs
// - windows/src/LanStash.Infrastructure/Discovery/DsmApiClient.Discovery.cs
// - windows/src/LanStash.Infrastructure/Features/Containers/PrivateApi/DsmRepository.ContainerManager.Private.cs
// - windows/src/LanStash.Infrastructure/Features/Files/DsmRepository.Files.cs
// - android/.../feature/nas/data/NasAdminRepository.kt & feature/photos/data/SynologyPhotosRepository.kt
// Copyright (c) 2026 yuangy1995
// Licensed under Apache License 2.0 and MIT + NO CLAUDE License (MITNC-1.0)
// See THIRD_PARTY_LICENSES/LanStash/LICENSE and THIRD_PARTY_LICENSES/LanStash/LICENSE-MITNC.

using System.Globalization;
using System.Net;
using System.Net.Security;
using System.Security.Cryptography;
using System.Security.Cryptography.X509Certificates;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;

namespace OpenListDrive.SDK.LanStash;

public sealed record DsmApiCapability(string Name, string Path, int MinVersion, int MaxVersion, string? RequestFormat)
{
    public bool UsesJsonParameters => string.Equals(RequestFormat, "JSON", StringComparison.OrdinalIgnoreCase);

    public string EncodeParameter(string value) =>
        UsesJsonParameters ? JsonSerializer.Serialize(value) : value;
}

public sealed record DsmSessionInfo(string BaseUrl, string Sid, string? SynoToken, string? DeviceId, string RouteNote);

public sealed record DsmSystemOverview(
    string Model,
    string FirmwareVersion,
    int RamSizeMb,
    int CpuCores,
    string CpuDisplay,
    int? TemperatureCelsius,
    string UptimeText,
    int? CpuUsagePercent,
    int? MemoryUsagePercent,
    int? SwapUsagePercent,
    long NetworkRxBps,
    long NetworkTxBps,
    long DiskReadBps,
    long DiskWriteBps);

public sealed record DsmStoragePool(string Id, string Name, string RaidType, string Status, long TotalBytes, long UsedBytes, bool IsScrubbing);
public sealed record DsmVolume(string Id, string Status, string FileSystem, long TotalBytes, long UsedBytes, bool IsEncrypted, string PoolId);
public sealed record DsmDisk(string Id, string Name, string Model, string Vendor, long SizeBytes, int? TemperatureCelsius, string Status, string SmartStatus, bool IsSsd, int? BadSectors);
public sealed record DsmStorageSnapshot(string OverallStatus, IReadOnlyList<DsmStoragePool> Pools, IReadOnlyList<DsmVolume> Volumes, IReadOnlyList<DsmDisk> Disks);

public sealed record DsmDockerContainer(string Id, string Name, string Image, string State, string Status, bool IsRunning, string? ImpactWarning);
public sealed record DsmDockerContainerDetail(
    string Name,
    string Image,
    string Status,
    string NetworkMode,
    string RestartPolicy,
    int MemoryLimitMb,
    int CpuPriority,
    IReadOnlyList<string> PortMappings,
    IReadOnlyList<string> VolumeMounts,
    IReadOnlyList<string> EnvKeys);
public sealed record DsmDockerImage(string Id, string Repository, string TagsDisplay, long SizeBytes, bool Upgradable);
public sealed record DsmDockerRegistryItem(string Name, string Registry, string Description, long Stars, bool IsOfficial);
public sealed record DsmDockerPullProgress(string TaskId, string Repository, string Tag, bool Finished, double? Percent);
public sealed record DsmDockerNetwork(string Id, string Name, string Driver, string Subnet, string Gateway);
public sealed record DsmDockerProject(string Id, string Name, string Status);
public sealed record DsmDockerLogEntry(string Time, string Level, string Container, string Message);

public sealed record DsmFileItem(string Path, string Name, bool IsDir, long Size, long ModifiedUnix, string Owner, string RealPath);
public sealed record DsmPhotosAvailability(bool PersonalAvailable, bool SharedAvailable, bool SharedDisabledByServer, string? UserDisplayName);
public sealed record DsmPhotoItem(int Id, string Filename, string Type, long FileSize, long TimeUnix, int Width, int Height, int? ThumbnailUnitId, string? CacheKey, bool IsSharedSpace);
public sealed record DsmPhotoAlbum(int Id, string Name, int ItemCount, string Type, bool Shared, int? CoverUnitId, string? CoverCacheKey);
public sealed record DsmPhotoPerson(int Id, string Name, int ItemCount, bool Visible, bool IsSharedSpace, int CoverUnitId, string? CoverCacheKey, string CoverType);
public sealed record DsmPhotoConcept(int Id, string Name, int ItemCount, bool IsSharedSpace);
public sealed record DsmPhotoPlace(int Id, string Name, int ItemCount, bool IsSharedSpace);

/// <summary>
/// Full LanStash-derived Synology DSM multi-module client for Windows:
/// QuickConnect + API Capability Discovery + Auth v7/v6 (SynoToken + OTP + Device Token) +
/// System Overview + Storage Pools/Volumes/Disks SMART + Container Manager (Containers/Logs/Images/Networks/Projects) +
/// File Station (Shares/Browse/Search/Mkdir/Rename/Download) + Synology Photos (Personal & Shared Space Timeline/Albums/Thumbnails).
/// </summary>
public sealed class LanStashDsmClient : IDisposable
{
    private readonly HttpClient _http;
    private readonly LanStashQuickConnectResolver _qc;
    private readonly Dictionary<string, DsmApiCapability> _capabilities = new(StringComparer.Ordinal);

    public DsmSessionInfo? Session { get; private set; }
    public IReadOnlyDictionary<string, DsmApiCapability> Capabilities => _capabilities;
    public string? PinnedTlsSha256 { get; set; }
    public string? LastObservedTlsSha256 { get; private set; }

    public LanStashDsmClient(bool allowInsecureLocalTls = true)
    {
        var handler = new HttpClientHandler
        {
            AllowAutoRedirect = false,
            ServerCertificateCustomValidationCallback = (req, cert, _, sslErrors) =>
                ValidateTlsCertificate(req?.RequestUri, cert, sslErrors, allowInsecureLocalTls)
        };
        _http = new HttpClient(handler) { Timeout = TimeSpan.FromSeconds(22) };
        _qc = new LanStashQuickConnectResolver(_http);
    }

    private bool ValidateTlsCertificate(Uri? uri, X509Certificate2? cert, SslPolicyErrors sslErrors, bool allowPrivateLanSelfSigned)
    {
        if (cert is not null)
            LastObservedTlsSha256 = cert.GetCertHashString(HashAlgorithmName.SHA256);

        if (sslErrors == SslPolicyErrors.None) return true;
        if (!string.IsNullOrWhiteSpace(PinnedTlsSha256) && cert is not null)
        {
            var expected = PinnedTlsSha256.Replace(":", "").Replace(" ", "").Trim();
            return string.Equals(LastObservedTlsSha256, expected, StringComparison.OrdinalIgnoreCase);
        }
        if (!allowPrivateLanSelfSigned || uri is null) return false;
        return IsPrivateLanOrLocalHost(uri.Host);
    }

    /// <summary>
    /// Returns true only for loopback, RFC1918 LAN, Tailscale CGNAT (100.64.0.0/10), or mDNS `.local` hosts.
    /// Public internet hosts must pass standard CA validation or explicit SHA-256 certificate pinning.
    /// </summary>
    public static bool IsPrivateLanOrLocalHost(string host)
    {
        if (string.IsNullOrWhiteSpace(host)) return false;
        if (host.EndsWith(".local", StringComparison.OrdinalIgnoreCase) || host.Equals("localhost", StringComparison.OrdinalIgnoreCase))
            return true;
        if (IPAddress.TryParse(host, out var ip))
        {
            if (IPAddress.IsLoopback(ip)) return true;
            var b = ip.GetAddressBytes();
            if (b.Length == 4)
            {
                if (b[0] == 10) return true;
                if (b[0] == 172 && b[1] >= 16 && b[1] <= 31) return true;
                if (b[0] == 192 && b[1] == 168) return true;
                if (b[0] == 100 && b[1] >= 64 && b[1] <= 127) return true; // Tailscale CGNAT
            }
        }
        return false;
    }

    public async Task<(bool Ok, bool OtpRequired, string Message)> ConnectAndLoginAsync(
        string? lanUrl,
        string? tailscaleUrl,
        string? quickConnectId,
        string username,
        string password,
        string? otpCode = null,
        string? deviceId = null,
        CancellationToken ct = default)
    {
        var candidates = new List<(string BaseUrl, string RouteNote)>();
        if (!string.IsNullOrWhiteSpace(lanUrl)) candidates.Add((lanUrl.Trim().TrimEnd('/'), "局域网直连"));
        if (!string.IsNullOrWhiteSpace(tailscaleUrl)) candidates.Add((tailscaleUrl.Trim().TrimEnd('/'), "Tailscale 组网"));

        string? activeBase = null;
        string routeNote = "";
        string lastErr = "未配置可用 DSM 地址或 QuickConnect ID";

        // 1. Try direct LAN -> Tailscale first via SYNO.API.Info capability discovery
        foreach (var (baseUrl, note) in candidates)
        {
            try
            {
                await DiscoverCapabilitiesAsync(baseUrl, ct).ConfigureAwait(false);
                activeBase = baseUrl;
                routeNote = note;
                break;
            }
            catch (Exception ex) { lastErr = $"{note}: {ex.Message}"; }
        }

        // 2. Fallback to LanStash QuickConnect Resolver if configured
        if (activeBase is null && !string.IsNullOrWhiteSpace(quickConnectId))
        {
            try
            {
                var (ep, qcNote) = await _qc.ResolveBestOrRelayAsync(quickConnectId.Trim(), ct).ConfigureAwait(false);
                await DiscoverCapabilitiesAsync(ep.BaseUrl, ct).ConfigureAwait(false);
                activeBase = ep.BaseUrl;
                routeNote = qcNote;
            }
            catch (Exception ex) { lastErr = $"QuickConnect: {ex.Message}"; }
        }

        if (activeBase is null)
            return (false, false, $"DSM 不可达：{lastErr}（不影响本地及 OpenList/qBittorrent）");

        // 3. Authenticate with SYNO.API.Auth v7/v6 (exact LanStash DsmApiClient.Authentication logic)
        _capabilities.TryGetValue("SYNO.API.Auth", out var authCap);
        var version = authCap is null ? 7 : Math.Clamp(Math.Min(authCap.MaxVersion, 7), Math.Max(authCap.MinVersion, 3), 7);
        var authPath = authCap is null ? "/webapi/auth.cgi" : NormalizeApiPath(authCap.Path);

        var parameters = new Dictionary<string, string>
        {
            ["api"] = "SYNO.API.Auth",
            ["version"] = version.ToString(CultureInfo.InvariantCulture),
            ["method"] = "login",
            ["account"] = username.Trim(),
            ["passwd"] = password,
            ["session"] = "FileStation",
            ["format"] = "sid",
        };
        if (version >= 6)
        {
            parameters["enable_syno_token"] = "yes";
            parameters["enable_device_token"] = "yes";
            parameters["device_name"] = "OpenListDrive Windows";
            if (!string.IsNullOrWhiteSpace(deviceId)) parameters["device_id"] = deviceId.Trim();
        }
        if (!string.IsNullOrWhiteSpace(otpCode)) parameters["otp_code"] = otpCode.Trim();

        try
        {
            using var content = new FormUrlEncodedContent(parameters);
            using var resp = await _http.PostAsync(activeBase + authPath, content, ct).ConfigureAwait(false);
            var raw = await resp.Content.ReadAsStringAsync(ct).ConfigureAwait(false);
            var root = JsonNode.Parse(raw) as JsonObject;
            if (root?["success"]?.GetValue<bool>() == true && root["data"] is JsonObject data)
            {
                var sid = data["sid"]?.GetValue<string>() ?? "";
                var synoToken = data["synotoken"]?.GetValue<string>();
                var did = data["did"]?.GetValue<string>() ?? deviceId;
                Session = new DsmSessionInfo(activeBase, sid, synoToken, did, routeNote);
                return (true, false, $"DSM 已连接（{routeNote} · 发现 {_capabilities.Count} 个 API 能力）");
            }
            var code = root?["error"]?["code"]?.GetValue<int>() ?? -1;
            if (code is 403 or 404 or 406 or 407)
                return (false, true, $"DSM 需要二次验证（OTP 错误码 {code}），请输入 6 位动态验证码");
            return (false, false, $"DSM 登录失败（错误码 {code}）");
        }
        catch (Exception ex)
        {
            return (false, false, $"DSM 登录异常：{ex.Message}");
        }
    }

    public async Task DiscoverCapabilitiesAsync(string baseUrl, CancellationToken ct = default)
    {
        using var cts = CancellationTokenSource.CreateLinkedTokenSource(ct);
        cts.CancelAfter(TimeSpan.FromSeconds(6));
        var url = $"{baseUrl.TrimEnd('/')}/webapi/query.cgi?api=SYNO.API.Info&version=1&method=query&query=all";
        var json = await _http.GetStringAsync(url, cts.Token).ConfigureAwait(false);
        var root = JsonNode.Parse(json) as JsonObject;
        if (root?["success"]?.GetValue<bool>() != true || root["data"] is not JsonObject data)
            throw new InvalidOperationException("SYNO.API.Info 返回无效响应");

        _capabilities.Clear();
        foreach (var kv in data)
        {
            if (kv.Value is not JsonObject obj) continue;
            var path = obj["path"]?.GetValue<string>() ?? "entry.cgi";
            var minV = obj["minVersion"]?.GetValue<int>() ?? 1;
            var maxV = obj["maxVersion"]?.GetValue<int>() ?? 1;
            var fmt = obj["requestFormat"]?.GetValue<string>();
            _capabilities[kv.Key] = new DsmApiCapability(kv.Key, path, minV, maxV, fmt);
        }
    }

    public async Task<JsonObject> CallApiAsync(
        string apiName,
        string method,
        int preferredVersion = 1,
        Dictionary<string, string>? parameters = null,
        bool usePost = false,
        CancellationToken ct = default)
    {
        var sess = Session ?? throw new InvalidOperationException("尚未登录 DSM");
        _capabilities.TryGetValue(apiName, out var cap);
        var ver = cap is null ? preferredVersion : Math.Clamp(preferredVersion, cap.MinVersion, cap.MaxVersion);
        var path = cap is null ? "/webapi/entry.cgi" : NormalizeApiPath(cap.Path);

        var allParams = new Dictionary<string, string>
        {
            ["api"] = apiName,
            ["version"] = ver.ToString(CultureInfo.InvariantCulture),
            ["method"] = method,
            ["_sid"] = sess.Sid
        };
        if (parameters is not null)
        {
            foreach (var kv in parameters) allParams[kv.Key] = kv.Value;
        }

        HttpRequestMessage req;
        if (usePost)
        {
            req = new HttpRequestMessage(HttpMethod.Post, sess.BaseUrl + path)
            {
                Content = new FormUrlEncodedContent(allParams)
            };
        }
        else
        {
            var qs = string.Join("&", allParams.Select(kv => $"{Uri.EscapeDataString(kv.Key)}={Uri.EscapeDataString(kv.Value)}"));
            req = new HttpRequestMessage(HttpMethod.Get, $"{sess.BaseUrl}{path}?{qs}");
        }
        req.Headers.TryAddWithoutValidation("Cookie", $"id={sess.Sid}");
        if (!string.IsNullOrWhiteSpace(sess.SynoToken))
            req.Headers.TryAddWithoutValidation("X-SYNO-TOKEN", sess.SynoToken);

        using (req)
        using (var resp = await _http.SendAsync(req, ct).ConfigureAwait(false))
        {
            var raw = await resp.Content.ReadAsStringAsync(ct).ConfigureAwait(false);
            var root = JsonNode.Parse(raw) as JsonObject ?? throw new InvalidDataException($"DSM {apiName} 响应不是合法 JSON");
            if (root["success"]?.GetValue<bool>() != true)
            {
                var errCode = root["error"]?["code"]?.GetValue<int>() ?? -1;
                throw new InvalidOperationException($"DSM {apiName}.{method} 返回错误码 {errCode}");
            }
            return root["data"] as JsonObject ?? new JsonObject();
        }
    }

    public string EncodeParam(string apiName, string value) =>
        _capabilities.TryGetValue(apiName, out var cap) ? cap.EncodeParameter(value) : value;

    // MARK: - 1. System Overview & Storage Manager (Ported from LanStash NasAdminRepository)

    public async Task<DsmSystemOverview> FetchSystemOverviewAsync(CancellationToken ct = default)
    {
        var info = await CallApiAsync("SYNO.Core.System", "info", preferredVersion: 3, ct: ct).ConfigureAwait(false);
        JsonObject? util = null;
        try
        {
            util = await CallApiAsync("SYNO.Core.System.Utilization", "get", preferredVersion: 1,
                new Dictionary<string, string>
                {
                    ["type"] = EncodeParam("SYNO.Core.System.Utilization", "current"),
                    ["resource"] = EncodeParam("SYNO.Core.System.Utilization", "all")
                }, ct: ct).ConfigureAwait(false);
        }
        catch { }

        int? cpuUsage = null;
        if (util?["cpu"] is JsonObject cpuObj)
        {
            var total = (ReadInt(cpuObj, "user_load") ?? 0) + (ReadInt(cpuObj, "system_load") ?? 0) + (ReadInt(cpuObj, "other_load") ?? 0);
            cpuUsage = Math.Clamp(total, 0, 100);
        }
        int? memUsage = util?["memory"] is JsonObject memObj ? ReadInt(memObj, "real_usage") : null;
        int? swapUsage = util?["memory"] is JsonObject memObj2 ? ReadInt(memObj2, "swap_usage") : null;

        long netRx = 0, netTx = 0;
        if (util?["network"] is JsonArray netArr)
        {
            var totalNet = netArr.OfType<JsonObject>().FirstOrDefault(n => string.Equals(ReadStr(n, "device"), "total", StringComparison.OrdinalIgnoreCase))
                           ?? netArr.OfType<JsonObject>().FirstOrDefault();
            if (totalNet is not null) { netRx = ReadLong(totalNet, "rx"); netTx = ReadLong(totalNet, "tx"); }
        }
        long diskRead = 0, diskWrite = 0;
        if (util?["disk"]?["total"] is JsonObject diskTot)
        {
            diskRead = ReadLong(diskTot, "read_byte");
            diskWrite = ReadLong(diskTot, "write_byte");
        }

        var cpuParts = new[] { ReadStr(info, "cpu_family"), ReadStr(info, "cpu_series") }.Where(s => !string.IsNullOrWhiteSpace(s)).Distinct();
        return new DsmSystemOverview(
            Model: ReadStr(info, "model"),
            FirmwareVersion: ReadStr(info, "firmware_ver"),
            RamSizeMb: ReadInt(info, "ram_size") ?? 0,
            CpuCores: ReadInt(info, "cpu_cores") ?? 0,
            CpuDisplay: string.Join(" ", cpuParts),
            TemperatureCelsius: ReadInt(info, "sys_temp"),
            UptimeText: ReadStr(info, "up_time"),
            CpuUsagePercent: cpuUsage,
            MemoryUsagePercent: memUsage,
            SwapUsagePercent: swapUsage,
            NetworkRxBps: netRx,
            NetworkTxBps: netTx,
            DiskReadBps: diskRead,
            DiskWriteBps: diskWrite);
    }

    public async Task<DsmStorageSnapshot> FetchStorageSnapshotAsync(CancellationToken ct = default)
    {
        var data = await CallApiAsync("SYNO.Storage.CGI.Storage", "load_info", preferredVersion: 1, ct: ct).ConfigureAwait(false);
        return ParseStorageSnapshot(data);
    }

    public static DsmStorageSnapshot ParseStorageSnapshot(JsonObject data)
    {
        var overall = ReadStr(data["overview_data"] as JsonObject, "status_level");
        if (string.IsNullOrEmpty(overall)) overall = ReadStr(data["env"] as JsonObject, "status");

        var pools = new List<DsmStoragePool>();
        if (data["storagePools"] is JsonArray poolArr)
        {
            int idx = 0;
            foreach (var obj in poolArr.OfType<JsonObject>())
            {
                idx++;
                var id = ReadStr(obj, "id");
                if (string.IsNullOrEmpty(id)) id = $"pool_{idx}";
                var size = obj["size"] as JsonObject;
                pools.Add(new DsmStoragePool(
                    Id: id,
                    Name: FirstNonEmpty(ReadStr(obj, "desc"), ReadStr(obj, "vol_desc"), id),
                    RaidType: FirstNonEmpty(ReadStr(obj, "raidType"), ReadStr(obj, "device_type"), "RAID"),
                    Status: ReadStr(obj, "status"),
                    TotalBytes: ReadLong(size, "total"),
                    UsedBytes: ReadLong(size, "used"),
                    IsScrubbing: ReadStr(obj, "scrubbingStatus").Equals("running", StringComparison.OrdinalIgnoreCase)));
            }
        }

        var volumes = new List<DsmVolume>();
        if (data["volumes"] is JsonArray volArr)
        {
            foreach (var obj in volArr.OfType<JsonObject>())
            {
                var size = obj["size"] as JsonObject;
                volumes.Add(new DsmVolume(
                    Id: FirstNonEmpty(ReadStr(obj, "id"), ReadStr(obj, "volume_path"), "volume"),
                    Status: ReadStr(obj, "status"),
                    FileSystem: FirstNonEmpty(ReadStr(obj, "fs_type"), ReadStr(obj, "file_system"), ""),
                    TotalBytes: ReadLong(size, "total"),
                    UsedBytes: ReadLong(size, "used"),
                    IsEncrypted: obj["is_encrypted"]?.GetValue<bool>() == true,
                    PoolId: ReadStr(obj, "pool_path")));
            }
        }

        var disks = new List<DsmDisk>();
        if (data["disks"] is JsonArray diskArr)
        {
            foreach (var obj in diskArr.OfType<JsonObject>())
            {
                disks.Add(new DsmDisk(
                    Id: ReadStr(obj, "id"),
                    Name: FirstNonEmpty(ReadStr(obj, "name"), ReadStr(obj, "longName"), "Disk"),
                    Model: ReadStr(obj, "model"),
                    Vendor: ReadStr(obj, "vendor"),
                    SizeBytes: ReadLong(obj, "size_total"),
                    TemperatureCelsius: ReadInt(obj, "temp"),
                    Status: ReadStr(obj, "status"),
                    SmartStatus: ReadStr(obj, "smart_status"),
                    IsSsd: obj["isSsd"]?.GetValue<bool>() == true,
                    BadSectors: ReadInt(obj, "num_id_sector")));
            }
        }
        return new DsmStorageSnapshot(overall, pools, volumes, disks);
    }

    // MARK: - 2. Container Manager (Ported from LanStash ContainerManager.Private & ContainerRepository)

    public async Task<IReadOnlyList<DsmDockerContainer>> ListContainersAsync(CancellationToken ct = default)
    {
        var data = await CallApiAsync("SYNO.Docker.Container", "list", preferredVersion: 1,
            new Dictionary<string, string>
            {
                ["offset"] = "0",
                ["limit"] = "-1",
                ["type"] = EncodeParam("SYNO.Docker.Container", "all")
            }, ct: ct).ConfigureAwait(false);
        return ParseContainers(data);
    }

    public static IReadOnlyList<DsmDockerContainer> ParseContainers(JsonObject data)
    {
        var list = new List<DsmDockerContainer>();
        if (data["containers"] is not JsonArray arr) return list;
        foreach (var obj in arr.OfType<JsonObject>())
        {
            var stateObj = obj["State"] as JsonObject ?? obj["state"] as JsonObject;
            var resolvedState = FirstNonEmpty(
                ReadStr(obj, "State"),
                ReadStr(obj, "state"),
                ReadStr(stateObj, "Status"),
                ReadStr(stateObj, "status"),
                (stateObj?["Running"]?.GetValue<bool>() == true || obj["running"]?.GetValue<bool>() == true) ? "running" : "stopped");
            var status = FirstNonEmpty(ReadStr(obj, "Status"), ReadStr(obj, "status"), resolvedState);
            var name = FirstNonEmpty(ReadStr(obj, "Name"), ReadStr(obj, "name"), "").TrimStart('/');
            var image = FirstNonEmpty(ReadStr(obj, "Image"), ReadStr(obj, "image"), "");
            var id = FirstNonEmpty(ReadStr(obj, "Id"), ReadStr(obj, "id"), name);
            var running = resolvedState.Equals("running", StringComparison.OrdinalIgnoreCase);
            list.Add(new DsmDockerContainer(id, name, image, resolvedState, status, running,
                NasMultiServiceClient.GetContainerRestartImpactWarning(name, image)));
        }
        return list;
    }

    public async Task ControlContainerAsync(string name, string action, CancellationToken ct = default)
    {
        const string api = "SYNO.Docker.Container";
        var p = new Dictionary<string, string> { ["name"] = EncodeParam(api, name) };
        if (string.Equals(action, "delete", StringComparison.OrdinalIgnoreCase))
        {
            p["force"] = "false";
            p["preserve_profile"] = "false";
        }
        await CallApiAsync(api, action, preferredVersion: 1, p, usePost: true, ct: ct).ConfigureAwait(false);
    }

    /// <summary>
    /// Inspects detailed Container Manager profile via SYNO.Docker.Container.get (ports, mounts, env keys, network, resource limits).
    /// </summary>
    public async Task<DsmDockerContainerDetail> FetchContainerDetailAsync(string name, CancellationToken ct = default)
    {
        const string api = "SYNO.Docker.Container";
        var data = await CallApiAsync(api, "get", preferredVersion: 1,
            new Dictionary<string, string> { ["name"] = EncodeParam(api, name) }, ct: ct).ConfigureAwait(false);
        return ParseContainerDetail(data, name);
    }

    public static DsmDockerContainerDetail ParseContainerDetail(JsonObject data, string fallbackName)
    {
        var profile = data["profile"] as JsonObject ?? data["details"] as JsonObject ?? data;
        var ports = new List<string>();
        if (profile["port_bindings"] is JsonArray pArr)
        {
            foreach (var p in pArr.OfType<JsonObject>())
            {
                var lp = ReadStr(p, "host_port");
                var cp = ReadStr(p, "container_port");
                var proto = FirstNonEmpty(ReadStr(p, "type"), "tcp");
                if (!string.IsNullOrEmpty(cp)) ports.Add($"{(string.IsNullOrEmpty(lp) ? "auto" : lp)} -> {cp}/{proto}");
            }
        }
        var mounts = new List<string>();
        if (profile["volume_bindings"] is JsonArray vArr)
        {
            foreach (var v in vArr.OfType<JsonObject>())
            {
                var host = ReadStr(v, "host_volume_file");
                var mnt = ReadStr(v, "mount_point");
                var mode = FirstNonEmpty(ReadStr(v, "type"), "rw");
                if (!string.IsNullOrEmpty(mnt)) mounts.Add($"{host} -> {mnt} ({mode})");
            }
        }
        var envKeys = new List<string>();
        if (profile["env_variables"] is JsonArray eArr)
        {
            foreach (var e in eArr.OfType<JsonObject>())
            {
                var k = ReadStr(e, "key");
                if (!string.IsNullOrWhiteSpace(k)) envKeys.Add(k); // Redact values by default for safety
            }
        }
        var nets = profile["network"] is JsonArray nArr
            ? string.Join(", ", nArr.OfType<JsonObject>().Select(n => ReadStr(n, "name")).Where(s => !string.IsNullOrWhiteSpace(s)))
            : FirstNonEmpty(ReadStr(profile, "network_mode"), "bridge");
        var restart = profile["enable_restart_policy"]?.GetValue<bool>() == true
            ? "always"
            : FirstNonEmpty(ReadStr(profile, "restart_policy"), "no");
        return new DsmDockerContainerDetail(
            Name: FirstNonEmpty(ReadStr(profile, "name"), fallbackName),
            Image: FirstNonEmpty(ReadStr(profile, "image"), ReadStr(data, "image"), ""),
            Status: FirstNonEmpty(ReadStr(data, "status"), ReadStr(profile, "status"), ""),
            NetworkMode: string.IsNullOrWhiteSpace(nets) ? "bridge" : nets,
            RestartPolicy: restart,
            MemoryLimitMb: (int)(ReadLong(profile, "memory_limit") / (1024 * 1024)),
            CpuPriority: ReadInt(profile, "cpu_priority") ?? 0,
            PortMappings: ports,
            VolumeMounts: mounts,
            EnvKeys: envKeys);
    }

    public IReadOnlyDictionary<string, string> GetDsmAuthHeaders()
    {
        var headers = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
        if (Session is null) return headers;
        if (!string.IsNullOrWhiteSpace(Session.Sid))
            headers["Cookie"] = $"id={Session.Sid}";
        if (!string.IsNullOrWhiteSpace(Session.SynoToken))
            headers["X-SYNO-TOKEN"] = Session.SynoToken;
        return headers;
    }

    public async Task<IReadOnlyList<DsmDockerLogEntry>> FetchContainerLogsAsync(int limit = 150, string? containerFilter = null, CancellationToken ct = default)
    {
        // 1. When a specific container is requested, first try SYNO.Docker.Container.Log (real container stdout/stderr!)
        if (!string.IsNullOrWhiteSpace(containerFilter))
        {
            var containerLogs = await TryFetchContainerStdoutLogsAsync(containerFilter.Trim(), limit, ct).ConfigureAwait(false);
            if (containerLogs.Count > 0) return containerLogs;
        }

        // 2. Exact LanStash DsmRepository.ContainerManager.Private.cs + ContainerRepository.kt contract:
        // offset/limit/datefrom/dateto stay raw numbers; string fields are JSON-encoded when requestFormat=="JSON".
        const string api = "SYNO.Docker.Log";
        var data = await CallApiAsync(api, "list", preferredVersion: 1,
            new Dictionary<string, string>
            {
                ["action"] = EncodeParam(api, "load"),
                ["offset"] = "0",
                ["limit"] = limit.ToString(CultureInfo.InvariantCulture),
                ["sort_by"] = EncodeParam(api, "time"),
                ["sort_dir"] = EncodeParam(api, "DESC"),
                ["loglevel"] = EncodeParam(api, ""),
                ["filter_content"] = EncodeParam(api, containerFilter ?? ""),
                ["datefrom"] = "0",
                ["dateto"] = "0"
            }, ct: ct).ConfigureAwait(false);
        var entries = ParseDockerLogs(data, containerFilter);
        if (entries.Count == 0 && !string.IsNullOrWhiteSpace(containerFilter))
        {
            // Fallback: fetch unfiltered activity logs and filter locally (some DSM builds reject filter_content)
            var allData = await CallApiAsync(api, "list", preferredVersion: 1,
                new Dictionary<string, string>
                {
                    ["action"] = EncodeParam(api, "load"),
                    ["offset"] = "0",
                    ["limit"] = limit.ToString(CultureInfo.InvariantCulture),
                    ["sort_by"] = EncodeParam(api, "time"),
                    ["sort_dir"] = EncodeParam(api, "DESC"),
                    ["loglevel"] = EncodeParam(api, ""),
                    ["filter_content"] = EncodeParam(api, ""),
                    ["datefrom"] = "0",
                    ["dateto"] = "0"
                }, ct: ct).ConfigureAwait(false);
            var all = ParseDockerLogs(allData, null);
            var matched = all.Where(e =>
                e.Container.Contains(containerFilter, StringComparison.OrdinalIgnoreCase) ||
                e.Message.Contains(containerFilter, StringComparison.OrdinalIgnoreCase)).ToList();
            return matched.Count > 0 ? matched : all.Take(50).ToList();
        }
        return entries;
    }

    private async Task<IReadOnlyList<DsmDockerLogEntry>> TryFetchContainerStdoutLogsAsync(string containerName, int limit, CancellationToken ct)
    {
        const string api = "SYNO.Docker.Container.Log";
        if (!_capabilities.ContainsKey(api)) return Array.Empty<DsmDockerLogEntry>();

        // Try DSM Container Manager's container stdout log list/get methods gracefully
        try
        {
            var data = await CallApiAsync(api, "list", preferredVersion: 1,
                new Dictionary<string, string>
                {
                    ["name"] = EncodeParam(api, containerName),
                    ["offset"] = "0",
                    ["limit"] = Math.Clamp(limit, 50, 500).ToString(CultureInfo.InvariantCulture),
                    ["sort_dir"] = EncodeParam(api, "DESC")
                }, ct: ct).ConfigureAwait(false);
            var parsed = ParseDockerLogs(data, containerName);
            if (parsed.Count > 0) return parsed;
        }
        catch { }

        try
        {
            // Some DSM 7.2 builds require date_list -> get(name, date)
            var dateList = await CallApiAsync(api, "get_date_list", preferredVersion: 1,
                new Dictionary<string, string> { ["name"] = EncodeParam(api, containerName) }, ct: ct).ConfigureAwait(false);
            string? latestDate = null;
            if ((dateList["date"] ?? dateList["dates"] ?? dateList["list"]) is JsonArray dArr && dArr.Count > 0)
            {
                latestDate = dArr.Select(x => x?.ToString()?.Trim('"')).Where(s => !string.IsNullOrWhiteSpace(s)).OrderDescending().FirstOrDefault();
            }
            if (!string.IsNullOrWhiteSpace(latestDate))
            {
                var data = await CallApiAsync(api, "get", preferredVersion: 1,
                    new Dictionary<string, string>
                    {
                        ["name"] = EncodeParam(api, containerName),
                        ["date"] = EncodeParam(api, latestDate),
                        ["offset"] = "0",
                        ["limit"] = Math.Clamp(limit, 50, 500).ToString(CultureInfo.InvariantCulture)
                    }, ct: ct).ConfigureAwait(false);
                var parsed = ParseDockerLogs(data, containerName);
                if (parsed.Count > 0) return parsed;
            }
        }
        catch { }

        return Array.Empty<DsmDockerLogEntry>();
    }

    /// <summary>
    /// Parses both SYNO.Docker.Log (where DSM puts text in "event"!) and SYNO.Docker.Container.Log
    /// (where DSM puts console lines in "text"/"log"/"msg"/"created"), matching upstream LanStash
    /// DsmRepository.ContainerManager.Private.cs &amp; ContainerRepository.kt.
    /// </summary>
    public static IReadOnlyList<DsmDockerLogEntry> ParseDockerLogs(JsonObject data, string? fallbackContainer = null)
    {
        var arr = (data["logs"] ?? data["events"] ?? data["data"] ?? data["list"] ?? data["items"]) as JsonArray;
        var list = new List<DsmDockerLogEntry>();
        if (arr is null)
        {
            // Handle single string log blob if returned
            var rawBlob = FirstNonEmpty(ReadStr(data, "logs"), ReadStr(data, "log"), ReadStr(data, "content"));
            if (!string.IsNullOrWhiteSpace(rawBlob))
            {
                foreach (var line in rawBlob.Split('\n', StringSplitOptions.RemoveEmptyEntries))
                    list.Add(new DsmDockerLogEntry("", "INFO", fallbackContainer ?? "container", line.TrimEnd('\r')));
            }
            return list;
        }
        foreach (var node in arr)
        {
            if (node is JsonValue val)
            {
                var line = val.ToString().Trim('"');
                if (!string.IsNullOrWhiteSpace(line))
                    list.Add(new DsmDockerLogEntry("", "INFO", fallbackContainer ?? "container", line));
                continue;
            }
            if (node is not JsonObject obj) continue;
            var time = FirstContainerString(obj, "time", "timestamp", "date", "event_time", "create_time", "created_at", "created") ?? "";
            var level = ParseServiceEventLevel(FirstContainerString(obj, "level", "severity", "type", "priority", "loglevel", "stream"));
            var container = FirstContainerString(obj, "container", "name") ??
                ActivityText(obj, "user", "username", "owner", "account", "user_name") ?? fallbackContainer ?? "Docker";
            var msg = ActivityText(obj, "event", "message", "description", "msg", "content", "detail", "text", "log");
            if (string.IsNullOrWhiteSpace(msg)) continue;
            list.Add(new DsmDockerLogEntry(time, level, container, msg));
        }
        return list;
    }

    // Source: LanStash @8f9a15cca, DsmRepository.ContainerManager.Private.cs.
    // Adaptations: keep malformed rows local, expose levels as text and preserve stdout/stderr.
    private static string? FirstContainerString(JsonObject item, params string[] keys)
    {
        foreach (var key in keys)
        {
            if (item[key] is not JsonValue value)
            {
                continue;
            }
            if (value.TryGetValue<string>(out var text) && !string.IsNullOrWhiteSpace(text))
            {
                return text.Trim();
            }
            if (value.TryGetValue<long>(out var number))
            {
                return number.ToString(CultureInfo.InvariantCulture);
            }
        }
        return null;
    }

    private static string? ActivityText(JsonObject row, params string[] keys)
    {
        foreach (var key in keys)
        {
            if (row[key] is null) continue;
            if (row[key] is JsonValue value && value.TryGetValue<string>(out var text)) {
                if (!string.IsNullOrWhiteSpace(text)) return text;
            }
            // A single malformed DSM event should not hide the remaining console lines.
        }
        return null;
    }

    private static string ParseServiceEventLevel(string? level) =>
        level?.Trim().ToLowerInvariant() switch
        {
            "info" or "information" or "0" => "INFO",
            "warning" or "warn" or "1" => "WARNING",
            "error" or "err" or "2" => "ERROR",
            _ => level ?? "INFO",
        };

    public async Task<IReadOnlyList<DsmDockerImage>> ListDockerImagesAsync(CancellationToken ct = default)
    {
        var data = await CallApiAsync("SYNO.Docker.Image", "list", preferredVersion: 1,
            new Dictionary<string, string> { ["offset"] = "0", ["limit"] = "-1", ["show_dsm"] = "false" }, ct: ct).ConfigureAwait(false);
        var arr = (data["images"] ?? data["image"] ?? data["data"] ?? data["list"]) as JsonArray;
        var list = new List<DsmDockerImage>();
        if (arr is null) return list;
        foreach (var obj in arr.OfType<JsonObject>())
        {
            var tags = obj["tags"] is JsonArray tArr ? string.Join(", ", tArr.Select(x => x?.GetValue<string>()).Where(s => !string.IsNullOrEmpty(s))) : "";
            list.Add(new DsmDockerImage(
                Id: FirstNonEmpty(ReadStr(obj, "id"), ReadStr(obj, "Id"), ""),
                Repository: FirstNonEmpty(ReadStr(obj, "repository"), ReadStr(obj, "name"), ""),
                TagsDisplay: tags,
                SizeBytes: ReadLong(obj, "size") > 0 ? ReadLong(obj, "size") : ReadLong(obj, "virtual_size"),
                Upgradable: obj["upgradable"]?.GetValue<bool>() == true));
        }
        return list;
    }

    public async Task<IReadOnlyList<DsmDockerRegistryItem>> SearchDockerRegistryAsync(string query, CancellationToken ct = default)
    {
        const string api = "SYNO.Docker.Registry";
        var data = await CallApiAsync(api, "search", preferredVersion: 1,
            new Dictionary<string, string>
            {
                ["offset"] = "0",
                ["limit"] = "30",
                ["page_size"] = "30",
                ["q"] = EncodeParam(api, query.Trim())
            }, ct: ct).ConfigureAwait(false);
        var arr = (data["data"] ?? data["items"] ?? data["results"]) as JsonArray;
        var list = new List<DsmDockerRegistryItem>();
        if (arr is null) return list;
        foreach (var obj in arr.OfType<JsonObject>())
        {
            list.Add(new DsmDockerRegistryItem(
                Name: FirstNonEmpty(ReadStr(obj, "name"), ReadStr(obj, "repository"), ReadStr(obj, "repo"), ""),
                Registry: FirstNonEmpty(ReadStr(obj, "registry"), "docker.io"),
                Description: ReadStr(obj, "description"),
                Stars: ReadLong(obj, "star_count") > 0 ? ReadLong(obj, "star_count") : ReadLong(obj, "stars"),
                IsOfficial: obj["is_official"]?.GetValue<bool>() == true || obj["official"]?.GetValue<bool>() == true));
        }
        return list;
    }

    public async Task<string> StartPullDockerImageAsync(string repository, string tag = "latest", CancellationToken ct = default)
    {
        const string api = "SYNO.Docker.Image";
        var data = await CallApiAsync(api, "pull_start", preferredVersion: 1,
            new Dictionary<string, string>
            {
                ["repository"] = EncodeParam(api, repository.Trim()),
                ["tag"] = EncodeParam(api, string.IsNullOrWhiteSpace(tag) ? "latest" : tag.Trim())
            }, usePost: true, ct: ct).ConfigureAwait(false);
        return ReadStr(data, "task_id");
    }

    public async Task<DsmDockerPullProgress> GetPullDockerImageStatusAsync(string taskId, CancellationToken ct = default)
    {
        const string api = "SYNO.Docker.Image";
        var data = await CallApiAsync(api, "pull_status", preferredVersion: 1,
            new Dictionary<string, string> { ["task_id"] = EncodeParam(api, taskId) }, ct: ct).ConfigureAwait(false);
        var finished = data["finished"]?.GetValue<bool>() == true;
        var cur = ReadLong(data, "current");
        var tot = ReadLong(data, "total");
        double? pct = tot > 0 ? Math.Clamp(cur * 100.0 / tot, 0, 100) : (finished ? 100 : null);
        return new DsmDockerPullProgress(taskId, ReadStr(data, "repository"), ReadStr(data, "tag"), finished, pct);
    }

    public async Task DeleteDockerImageAsync(DsmDockerImage image, CancellationToken ct = default)
    {
        const string api = "SYNO.Docker.Image";
        var tags = image.TagsDisplay.Split(',', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries);
        object entry = tags.Length > 0 && !string.IsNullOrWhiteSpace(image.Repository)
            ? new Dictionary<string, object> { ["repository"] = image.Repository, ["tags"] = tags }
            : new Dictionary<string, object> { ["identity"] = image.Id };
        await CallApiAsync(api, "delete", preferredVersion: 1,
            new Dictionary<string, string> { ["images"] = JsonSerializer.Serialize(new[] { entry }) },
            usePost: true, ct: ct).ConfigureAwait(false);
    }

    public async Task<IReadOnlyList<DsmDockerNetwork>> ListDockerNetworksAsync(CancellationToken ct = default)
    {
        var data = await CallApiAsync("SYNO.Docker.Network", "list", preferredVersion: 1,
            new Dictionary<string, string> { ["offset"] = "0", ["limit"] = "-1" }, ct: ct).ConfigureAwait(false);
        var arr = (data["networks"] ?? data["network"] ?? data["data"] ?? data["list"]) as JsonArray;
        var list = new List<DsmDockerNetwork>();
        if (arr is null) return list;
        foreach (var obj in arr.OfType<JsonObject>())
        {
            list.Add(new DsmDockerNetwork(
                Id: FirstNonEmpty(ReadStr(obj, "id"), ReadStr(obj, "Id"), ""),
                Name: FirstNonEmpty(ReadStr(obj, "name"), ReadStr(obj, "Name"), ""),
                Driver: ReadStr(obj, "driver"),
                Subnet: ReadStr(obj, "subnet"),
                Gateway: ReadStr(obj, "gateway")));
        }
        return list;
    }

    public async Task CreateDockerNetworkAsync(string name, string? subnet = null, string? gateway = null, CancellationToken ct = default)
    {
        const string api = "SYNO.Docker.Network";
        var p = new Dictionary<string, string>
        {
            ["name"] = EncodeParam(api, name.Trim()),
            ["enable_ipv6"] = "false",
            ["disable_masquerade"] = "false"
        };
        if (!string.IsNullOrWhiteSpace(subnet)) p["subnet"] = EncodeParam(api, subnet.Trim());
        if (!string.IsNullOrWhiteSpace(gateway)) p["gateway"] = EncodeParam(api, gateway.Trim());
        await CallApiAsync(api, "create", preferredVersion: 1, p, usePost: true, ct: ct).ConfigureAwait(false);
    }

    public async Task DeleteDockerNetworkAsync(DsmDockerNetwork network, CancellationToken ct = default)
    {
        const string api = "SYNO.Docker.Network";
        var payload = new[] { new Dictionary<string, object> { ["id"] = network.Id, ["name"] = network.Name, ["driver"] = network.Driver } };
        await CallApiAsync(api, "remove", preferredVersion: 1,
            new Dictionary<string, string> { ["networks"] = JsonSerializer.Serialize(payload) },
            usePost: true, ct: ct).ConfigureAwait(false);
    }

    public async Task<IReadOnlyList<DsmDockerProject>> ListDockerProjectsAsync(CancellationToken ct = default)
    {
        var data = await CallApiAsync("SYNO.Docker.Project", "list", preferredVersion: 1,
            new Dictionary<string, string> { ["offset"] = "0", ["limit"] = "-1" }, ct: ct).ConfigureAwait(false);
        var arr = (data["projects"] ?? data["project"] ?? data["data"] ?? data["list"]) as JsonArray;
        var list = new List<DsmDockerProject>();
        if (arr is null)
        {
            // DSM 7.2 Container Manager often returns projects keyed by ID object map!
            foreach (var kv in data)
            {
                if (kv.Value is JsonObject obj && (!string.IsNullOrEmpty(ReadStr(obj, "name")) || !string.IsNullOrEmpty(ReadStr(obj, "id"))))
                {
                    list.Add(new DsmDockerProject(
                        Id: FirstNonEmpty(ReadStr(obj, "id"), kv.Key),
                        Name: FirstNonEmpty(ReadStr(obj, "name"), ReadStr(obj, "project_name"), kv.Key),
                        Status: ReadStr(obj, "status")));
                }
            }
            return list;
        }
        foreach (var obj in arr.OfType<JsonObject>())
        {
            list.Add(new DsmDockerProject(
                Id: FirstNonEmpty(ReadStr(obj, "id"), ReadStr(obj, "project_id"), ""),
                Name: FirstNonEmpty(ReadStr(obj, "name"), ReadStr(obj, "project_name"), ""),
                Status: ReadStr(obj, "status")));
        }
        return list;
    }

    public async Task ControlDockerProjectAsync(string projectId, string action, CancellationToken ct = default)
    {
        const string api = "SYNO.Docker.Project";
        await CallApiAsync(api, action, preferredVersion: 1,
            new Dictionary<string, string> { ["id"] = EncodeParam(api, projectId) },
            usePost: true, ct: ct).ConfigureAwait(false);
    }

    // MARK: - 3. File Station (Ported from LanStash DsmRepository.Files.cs)

    public async Task<IReadOnlyList<DsmFileItem>> ListFileStationAsync(string folderPath = "", int offset = 0, int limit = 500, CancellationToken ct = default)
    {
        const string api = "SYNO.FileStation.List";
        var isRoot = string.IsNullOrWhiteSpace(folderPath) || folderPath == "/";
        var method = isRoot ? "list_share" : "list";
        var parameters = new Dictionary<string, string>
        {
            ["offset"] = offset.ToString(CultureInfo.InvariantCulture),
            ["limit"] = Math.Min(limit, 1000).ToString(CultureInfo.InvariantCulture),
            ["sort_by"] = EncodeParam(api, "name"),
            ["sort_direction"] = EncodeParam(api, "asc"),
            ["additional"] = "[\"real_path\",\"size\",\"owner\",\"time\",\"perm\"]"
        };
        if (!isRoot) parameters["folder_path"] = EncodeParam(api, folderPath);

        var data = await CallApiAsync(api, method, preferredVersion: 2, parameters, ct: ct).ConfigureAwait(false);
        var arr = (isRoot ? data["shares"] : data["files"]) as JsonArray;
        var list = new List<DsmFileItem>();
        if (arr is null) return list;
        foreach (var obj in arr.OfType<JsonObject>())
        {
            var add = obj["additional"] as JsonObject;
            var ownerObj = add?["owner"] as JsonObject;
            var timeObj = add?["time"] as JsonObject;
            list.Add(new DsmFileItem(
                Path: ReadStr(obj, "path"),
                Name: ReadStr(obj, "name"),
                IsDir: isRoot || obj["isdir"]?.GetValue<bool>() == true,
                Size: ReadLong(add, "size"),
                ModifiedUnix: ReadLong(timeObj, "mtime"),
                Owner: ReadStr(ownerObj, "user"),
                RealPath: ReadStr(add, "real_path")));
        }
        return list;
    }

    public async Task CreateFileStationFolderAsync(string parentPath, string folderName, CancellationToken ct = default)
    {
        const string api = "SYNO.FileStation.CreateFolder";
        await CallApiAsync(api, "create", preferredVersion: 2,
            new Dictionary<string, string>
            {
                ["folder_path"] = JsonSerializer.Serialize(new[] { parentPath }),
                ["name"] = JsonSerializer.Serialize(new[] { folderName.Trim() })
            }, usePost: true, ct: ct).ConfigureAwait(false);
    }

    public async Task RenameFileStationItemAsync(string remotePath, string newName, CancellationToken ct = default)
    {
        const string api = "SYNO.FileStation.Rename";
        await CallApiAsync(api, "rename", preferredVersion: 2,
            new Dictionary<string, string>
            {
                ["path"] = JsonSerializer.Serialize(new[] { remotePath }),
                ["name"] = JsonSerializer.Serialize(new[] { newName.Trim() })
            }, usePost: true, ct: ct).ConfigureAwait(false);
    }

    public async Task DeleteFileStationItemAsync(string remotePath, CancellationToken ct = default)
    {
        const string api = "SYNO.FileStation.Delete";
        await CallApiAsync(api, "delete", preferredVersion: 2,
            new Dictionary<string, string>
            {
                ["path"] = JsonSerializer.Serialize(new[] { remotePath })
            }, usePost: true, ct: ct).ConfigureAwait(false);
    }

    public string BuildFileStationDownloadUrl(string remotePath, bool inlineOpen = false)
    {
        var sess = Session ?? throw new InvalidOperationException("尚未登录 DSM");
        var p = Uri.EscapeDataString($"[\"{remotePath.Replace("\\", "\\\\").Replace("\"", "\\\"")}\"]");
        var mode = inlineOpen ? "open" : "download";
        var tokenQ = !string.IsNullOrWhiteSpace(sess.SynoToken) ? $"&SynoToken={Uri.EscapeDataString(sess.SynoToken)}" : "";
        return $"{sess.BaseUrl}/webapi/entry.cgi?api=SYNO.FileStation.Download&version=2&method=download&path={p}&mode={mode}&_sid={Uri.EscapeDataString(sess.Sid)}{tokenQ}";
    }

    public async Task<byte[]?> LoadFileStationBytesAsync(string remotePath, int maxBytes = 25 * 1024 * 1024, CancellationToken ct = default)
    {
        if (Session is null) return null;
        var url = BuildFileStationDownloadUrl(remotePath, inlineOpen: true);
        using var req = new HttpRequestMessage(HttpMethod.Get, url);
        req.Headers.TryAddWithoutValidation("Cookie", $"id={Session.Sid}");
        if (!string.IsNullOrWhiteSpace(Session.SynoToken)) req.Headers.TryAddWithoutValidation("X-SYNO-TOKEN", Session.SynoToken);
        using var resp = await _http.SendAsync(req, HttpCompletionOption.ResponseHeadersRead, ct).ConfigureAwait(false);
        if (!resp.IsSuccessStatusCode) return null;
        if (resp.Content.Headers.ContentLength is long len && len > maxBytes) return null;
        return await resp.Content.ReadAsByteArrayAsync(ct).ConfigureAwait(false);
    }

    // MARK: - 4. Synology Photos Dual-Space + AI People / Places / Concepts / Thumbnails / Originals (LanStash)

    public async Task<DsmPhotosAvailability> ProbePhotosAvailabilityAsync(CancellationToken ct = default)
    {
        string? displayName = null;
        bool personalOk = _capabilities.ContainsKey("SYNO.Foto.Browse.Item");
        try
        {
            var me = await CallApiAsync("SYNO.Foto.UserInfo", "me", preferredVersion: 1, ct: ct).ConfigureAwait(false);
            displayName = ReadStr(me, "name");
            if (me["enabled"]?.GetValue<bool>() == true) personalOk = true;
        }
        catch { }

        bool sharedOk = false, sharedDisabled = false;
        if (_capabilities.ContainsKey("SYNO.FotoTeam.Browse.Item"))
        {
            try
            {
                var ts = await CallApiAsync("SYNO.Foto.Setting.TeamSpace", "get", preferredVersion: 1, ct: ct).ConfigureAwait(false);
                sharedOk = ts["enabled"]?.GetValue<bool>() == true;
                sharedDisabled = !sharedOk;
            }
            catch (Exception ex)
            {
                if (ex.Message.Contains("801")) sharedDisabled = true;
            }
        }
        return new DsmPhotosAvailability(personalOk, sharedOk, sharedDisabled, displayName);
    }

    public async Task<IReadOnlyList<DsmPhotoItem>> ListPhotosAsync(
        bool sharedSpace = false,
        int offset = 0,
        int limit = 120,
        int? albumId = null,
        int? personId = null,
        int? geocodingId = null,
        int? conceptId = null,
        string? keyword = null,
        CancellationToken ct = default)
    {
        var prefix = sharedSpace ? "SYNO.FotoTeam" : "SYNO.Foto";
        JsonObject data;
        if (!string.IsNullOrWhiteSpace(keyword))
        {
            var api = $"{prefix}.Search.Search";
            data = await CallApiAsync(api, "list_item", preferredVersion: 1,
                new Dictionary<string, string>
                {
                    ["keyword"] = EncodeParam(api, keyword.Trim()),
                    ["offset"] = offset.ToString(CultureInfo.InvariantCulture),
                    ["limit"] = limit.ToString(CultureInfo.InvariantCulture),
                    ["additional"] = "[\"thumbnail\",\"resolution\",\"orientation\"]"
                }, ct: ct).ConfigureAwait(false);
        }
        else
        {
            var api = $"{prefix}.Browse.Item";
            var p = new Dictionary<string, string>
            {
                ["offset"] = offset.ToString(CultureInfo.InvariantCulture),
                ["limit"] = limit.ToString(CultureInfo.InvariantCulture),
                ["additional"] = "[\"thumbnail\",\"resolution\",\"orientation\"]"
            };
            if (albumId.HasValue) p["album_id"] = albumId.Value.ToString(CultureInfo.InvariantCulture);
            if (personId.HasValue) p["person_id"] = personId.Value.ToString(CultureInfo.InvariantCulture);
            if (geocodingId.HasValue) p["geocoding_id"] = geocodingId.Value.ToString(CultureInfo.InvariantCulture);
            if (conceptId.HasValue) p["concept_id"] = conceptId.Value.ToString(CultureInfo.InvariantCulture);
            data = await CallApiAsync(api, "list", preferredVersion: 4, p, ct: ct).ConfigureAwait(false);
        }

        var list = new List<DsmPhotoItem>();
        if (data["list"] is not JsonArray arr) return list;
        foreach (var obj in arr.OfType<JsonObject>())
        {
            var add = obj["additional"] as JsonObject;
            var thumb = add?["thumbnail"] as JsonObject;
            var res = add?["resolution"] as JsonObject;
            list.Add(new DsmPhotoItem(
                Id: ReadInt(obj, "id") ?? 0,
                Filename: ReadStr(obj, "filename"),
                Type: ReadStr(obj, "type"),
                FileSize: ReadLong(obj, "filesize"),
                TimeUnix: ReadLong(obj, "time"),
                Width: ReadInt(res, "width") ?? 0,
                Height: ReadInt(res, "height") ?? 0,
                ThumbnailUnitId: ReadInt(thumb, "unit_id"),
                CacheKey: ReadStr(thumb, "cache_key"),
                IsSharedSpace: sharedSpace));
        }
        return list;
    }

    public async Task<IReadOnlyList<DsmPhotoPerson>> ListPhotoPeopleAsync(bool sharedSpace = false, int offset = 0, int limit = 200, CancellationToken ct = default)
    {
        var api = sharedSpace ? "SYNO.FotoTeam.Browse.Person" : "SYNO.Foto.Browse.Person";
        var data = await CallApiAsync(api, "list", preferredVersion: 1,
            new Dictionary<string, string>
            {
                ["offset"] = offset.ToString(CultureInfo.InvariantCulture),
                ["limit"] = limit.ToString(CultureInfo.InvariantCulture),
                ["show_more"] = "true",
                ["additional"] = "[\"thumbnail\"]"
            }, ct: ct).ConfigureAwait(false);
        var list = new List<DsmPhotoPerson>();
        if (data["list"] is not JsonArray arr) return list;
        foreach (var obj in arr.OfType<JsonObject>())
        {
            var id = ReadInt(obj, "id") ?? 0;
            if (id <= 0) continue;
            var thumb = obj["additional"]?["thumbnail"] as JsonObject;
            var unitId = ReadInt(thumb, "unit_id");
            list.Add(new DsmPhotoPerson(
                Id: id,
                Name: ReadStr(obj, "name"),
                ItemCount: ReadInt(obj, "item_count") ?? 0,
                Visible: obj["show"]?.GetValue<bool>() != false,
                IsSharedSpace: sharedSpace,
                CoverUnitId: unitId is > 0 ? unitId.Value : id,
                CoverCacheKey: ReadStr(thumb, "cache_key"),
                CoverType: unitId is > 0 ? "unit" : "person"));
        }
        return list;
    }

    public async Task<IReadOnlyList<DsmPhotoConcept>> ListPhotoConceptsAsync(bool sharedSpace = false, CancellationToken ct = default)
    {
        var api = sharedSpace ? "SYNO.FotoTeam.Browse.Concept" : "SYNO.Foto.Browse.Concept";
        var data = await CallApiAsync(api, "list", preferredVersion: 2,
            new Dictionary<string, string> { ["offset"] = "0", ["limit"] = "200" }, ct: ct).ConfigureAwait(false);
        var list = new List<DsmPhotoConcept>();
        if (data["list"] is not JsonArray arr) return list;
        foreach (var obj in arr.OfType<JsonObject>())
        {
            var id = ReadInt(obj, "id") ?? 0;
            if (id <= 0) continue;
            list.Add(new DsmPhotoConcept(id, ReadStr(obj, "name"), ReadInt(obj, "item_count") ?? 0, sharedSpace));
        }
        return list;
    }

    public async Task<IReadOnlyList<DsmPhotoPlace>> ListPhotoPlacesAsync(bool sharedSpace = false, CancellationToken ct = default)
    {
        var api = sharedSpace ? "SYNO.FotoTeam.Browse.Geocoding" : "SYNO.Foto.Browse.Geocoding";
        var data = await CallApiAsync(api, "list", preferredVersion: 1,
            new Dictionary<string, string> { ["offset"] = "0", ["limit"] = "200" }, ct: ct).ConfigureAwait(false);
        var list = new List<DsmPhotoPlace>();
        if (data["list"] is not JsonArray arr) return list;
        foreach (var obj in arr.OfType<JsonObject>())
        {
            var id = ReadInt(obj, "id") ?? 0;
            if (id <= 0) continue;
            list.Add(new DsmPhotoPlace(id, ReadStr(obj, "name"), ReadInt(obj, "item_count") ?? 0, sharedSpace));
        }
        return list;
    }

    public async Task<IReadOnlyList<DsmPhotoAlbum>> ListPhotoAlbumsAsync(int offset = 0, int limit = 200, CancellationToken ct = default)
    {
        var data = await CallApiAsync("SYNO.Foto.Browse.Album", "list", preferredVersion: 4,
            new Dictionary<string, string>
            {
                ["offset"] = offset.ToString(CultureInfo.InvariantCulture),
                ["limit"] = limit.ToString(CultureInfo.InvariantCulture),
                ["additional"] = "[\"thumbnail\",\"sharing_info\"]"
            }, ct: ct).ConfigureAwait(false);
        var list = new List<DsmPhotoAlbum>();
        if (data["list"] is not JsonArray arr) return list;
        foreach (var obj in arr.OfType<JsonObject>())
        {
            var thumb = obj["additional"]?["thumbnail"] as JsonObject;
            list.Add(new DsmPhotoAlbum(
                Id: ReadInt(obj, "id") ?? 0,
                Name: ReadStr(obj, "name"),
                ItemCount: ReadInt(obj, "item_count") ?? 0,
                Type: FirstNonEmpty(ReadStr(obj, "type"), "normal"),
                Shared: obj["shared"]?.GetValue<bool>() == true,
                CoverUnitId: ReadInt(thumb, "unit_id"),
                CoverCacheKey: ReadStr(thumb, "cache_key")));
        }
        return list;
    }

    public async Task<byte[]?> FetchPhotoThumbnailAsync(DsmPhotoItem item, string size = "m", CancellationToken ct = default)
    {
        if (Session is null) return null;
        var unitId = item.ThumbnailUnitId ?? item.Id;
        var cacheKey = !string.IsNullOrWhiteSpace(item.CacheKey) ? item.CacheKey : $"{unitId}_{item.TimeUnix}";
        return await FetchSynologyThumbCoreAsync(item.IsSharedSpace, unitId, cacheKey, "unit", size, ct).ConfigureAwait(false);
    }

    public async Task<byte[]?> FetchPersonAvatarAsync(DsmPhotoPerson person, CancellationToken ct = default)
    {
        if (Session is null) return null;
        var cacheKey = !string.IsNullOrWhiteSpace(person.CoverCacheKey) ? person.CoverCacheKey : $"{person.CoverUnitId}_0";
        var bytes = await FetchSynologyThumbCoreAsync(person.IsSharedSpace, person.CoverUnitId, cacheKey, person.CoverType, "m", ct).ConfigureAwait(false);
        return bytes ?? await FetchSynologyThumbCoreAsync(person.IsSharedSpace, person.CoverUnitId, cacheKey, person.CoverType, "sm", ct).ConfigureAwait(false);
    }

    public async Task<byte[]?> FetchAlbumCoverAsync(DsmPhotoAlbum album, CancellationToken ct = default)
    {
        if (Session is null || album.CoverUnitId is not > 0 || string.IsNullOrWhiteSpace(album.CoverCacheKey)) return null;
        return await FetchSynologyThumbCoreAsync(false, album.CoverUnitId.Value, album.CoverCacheKey, "unit", "m", ct).ConfigureAwait(false);
    }

    private async Task<byte[]?> FetchSynologyThumbCoreAsync(bool sharedSpace, int unitId, string cacheKey, string type, string size, CancellationToken ct)
    {
        if (Session is null) return null;
        var api = sharedSpace ? "SYNO.FotoTeam.Thumbnail" : "SYNO.Foto.Thumbnail";
        var seg = sharedSpace ? "t" : "p";
        var qKey = Uri.EscapeDataString($"\"{cacheKey}\"");
        var qType = Uri.EscapeDataString($"\"{type}\"");
        var qSize = Uri.EscapeDataString($"\"{size}\"");
        var urls = new[]
        {
            $"{Session.BaseUrl}/synofoto/api/v2/{seg}/Thumbnail/get?api={api}&version=2&method=get&id={unitId}&cache_key={qKey}&type={qType}&size={qSize}&_sid={Uri.EscapeDataString(Session.Sid)}",
            $"{Session.BaseUrl}/webapi/entry.cgi?api={api}&version=2&method=get&id={unitId}&cache_key={Uri.EscapeDataString(cacheKey)}&type={Uri.EscapeDataString(type)}&size={Uri.EscapeDataString(size)}&_sid={Uri.EscapeDataString(Session.Sid)}"
        };
        foreach (var url in urls)
        {
            try
            {
                using var req = new HttpRequestMessage(HttpMethod.Get, url);
                req.Headers.TryAddWithoutValidation("Cookie", $"id={Session.Sid}");
                if (!string.IsNullOrWhiteSpace(Session.SynoToken)) req.Headers.TryAddWithoutValidation("X-SYNO-TOKEN", Session.SynoToken);
                using var resp = await _http.SendAsync(req, ct).ConfigureAwait(false);
                if (resp.IsSuccessStatusCode && resp.Content.Headers.ContentType?.MediaType?.StartsWith("image/", StringComparison.OrdinalIgnoreCase) == true)
                    return await resp.Content.ReadAsByteArrayAsync(ct).ConfigureAwait(false);
            }
            catch { }
        }
        return null;
    }

    public string BuildPhotoDownloadUrl(DsmPhotoItem item)
    {
        var sess = Session ?? throw new InvalidOperationException("尚未登录 DSM");
        var api = item.IsSharedSpace ? "SYNO.FotoTeam.Download" : "SYNO.Foto.Download";
        var idParam = item.ThumbnailUnitId is > 0 ? $"unit_id=[{item.ThumbnailUnitId.Value}]" : $"item_id=[{item.Id}]";
        var tokenQ = !string.IsNullOrWhiteSpace(sess.SynoToken) ? $"&SynoToken={Uri.EscapeDataString(sess.SynoToken)}" : "";
        return $"{sess.BaseUrl}/webapi/entry.cgi?api={api}&version=2&method=download&{idParam}&_sid={Uri.EscapeDataString(sess.Sid)}{tokenQ}";
    }

    public async Task<byte[]?> FetchPhotoOriginalOrXlAsync(DsmPhotoItem item, CancellationToken ct = default)
    {
        if (Session is null) return null;
        // Prefer fast XL thumbnail for huge photos, fallback to full original download
        var xl = await FetchPhotoThumbnailAsync(item, "xl", ct).ConfigureAwait(false);
        if (xl is { Length: > 1024 }) return xl;
        try
        {
            using var req = new HttpRequestMessage(HttpMethod.Get, BuildPhotoDownloadUrl(item));
            req.Headers.TryAddWithoutValidation("Cookie", $"id={Session.Sid}");
            if (!string.IsNullOrWhiteSpace(Session.SynoToken)) req.Headers.TryAddWithoutValidation("X-SYNO-TOKEN", Session.SynoToken);
            using var resp = await _http.SendAsync(req, ct).ConfigureAwait(false);
            if (resp.IsSuccessStatusCode) return await resp.Content.ReadAsByteArrayAsync(ct).ConfigureAwait(false);
        }
        catch { }
        return await FetchPhotoThumbnailAsync(item, "m", ct).ConfigureAwait(false);
    }

    private static string NormalizeApiPath(string raw)
    {
        var p = raw.Trim().TrimStart('/');
        return p.StartsWith("webapi/", StringComparison.OrdinalIgnoreCase) ? "/" + p : "/webapi/" + p;
    }

    private static string ReadStr(JsonObject? obj, string key)
    {
        if (obj is null || obj[key] is not JsonValue v) return "";
        if (v.TryGetValue<string>(out var s)) return s;
        return v.ToString();
    }

    private static int? ReadInt(JsonObject? obj, string key)
    {
        if (obj is null || obj[key] is not JsonValue v) return null;
        if (v.TryGetValue<int>(out var i)) return i;
        if (v.TryGetValue<double>(out var d)) return (int)Math.Round(d);
        return int.TryParse(v.ToString(), out var parsed) ? parsed : null;
    }

    private static long ReadLong(JsonObject? obj, string key)
    {
        if (obj is null || obj[key] is not JsonValue v) return 0;
        if (v.TryGetValue<long>(out var l)) return l;
        if (v.TryGetValue<double>(out var d)) return (long)d;
        return long.TryParse(v.ToString(), out var parsed) ? parsed : 0;
    }

    private static string FirstNonEmpty(params string[] values) =>
        values.FirstOrDefault(v => !string.IsNullOrWhiteSpace(v)) ?? "";

    public void Dispose() => _http.Dispose();
}
