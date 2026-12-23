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
public sealed record DsmDockerImage(string Id, string Repository, string TagsDisplay, long SizeBytes, bool Upgradable);
public sealed record DsmDockerNetwork(string Id, string Name, string Driver, string Subnet, string Gateway);
public sealed record DsmDockerProject(string Id, string Name, string Status);
public sealed record DsmDockerLogEntry(string Time, string Level, string Container, string Message);

public sealed record DsmFileItem(string Path, string Name, bool IsDir, long Size, long ModifiedUnix, string Owner, string RealPath);
public sealed record DsmPhotosAvailability(bool PersonalAvailable, bool SharedAvailable, bool SharedDisabledByServer, string? UserDisplayName);
public sealed record DsmPhotoItem(int Id, string Filename, string Type, long FileSize, long TimeUnix, int Width, int Height, int? ThumbnailUnitId, string? CacheKey, bool IsSharedSpace);
public sealed record DsmPhotoAlbum(int Id, string Name, int ItemCount, string Type, bool Shared, int? CoverUnitId, string? CoverCacheKey);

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

    public LanStashDsmClient(bool allowInsecureLocalTls = true)
    {
        var handler = new HttpClientHandler
        {
            AllowAutoRedirect = false,
            ServerCertificateCustomValidationCallback = allowInsecureLocalTls
                ? HttpClientHandler.DangerousAcceptAnyServerCertificateValidator
                : null
        };
        _http = new HttpClient(handler) { Timeout = TimeSpan.FromSeconds(22) };
        _qc = new LanStashQuickConnectResolver(_http);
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
        await CallApiAsync("SYNO.Docker.Container", action, preferredVersion: 1,
            new Dictionary<string, string> { ["name"] = EncodeParam("SYNO.Docker.Container", name) },
            usePost: true, ct: ct).ConfigureAwait(false);
    }

    public async Task<IReadOnlyList<DsmDockerLogEntry>> FetchContainerLogsAsync(int limit = 150, CancellationToken ct = default)
    {
        var data = await CallApiAsync("SYNO.Docker.Log", "list", preferredVersion: 1,
            new Dictionary<string, string>
            {
                ["action"] = "load",
                ["offset"] = "0",
                ["limit"] = limit.ToString(CultureInfo.InvariantCulture),
                ["sort_by"] = "time",
                ["sort_dir"] = "DESC",
                ["loglevel"] = "",
                ["filter_content"] = "",
                ["datefrom"] = "0",
                ["dateto"] = "0"
            }, ct: ct).ConfigureAwait(false);
        var arr = (data["logs"] ?? data["events"] ?? data["data"] ?? data["list"]) as JsonArray;
        var list = new List<DsmDockerLogEntry>();
        if (arr is null) return list;
        foreach (var obj in arr.OfType<JsonObject>())
        {
            list.Add(new DsmDockerLogEntry(
                Time: FirstNonEmpty(ReadStr(obj, "time"), ReadStr(obj, "timestamp"), ""),
                Level: FirstNonEmpty(ReadStr(obj, "level"), ReadStr(obj, "loglevel"), "INFO"),
                Container: FirstNonEmpty(ReadStr(obj, "container"), ReadStr(obj, "name"), ""),
                Message: FirstNonEmpty(ReadStr(obj, "msg"), ReadStr(obj, "message"), ReadStr(obj, "content"), "")));
        }
        return list;
    }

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

    public async Task<IReadOnlyList<DsmDockerProject>> ListDockerProjectsAsync(CancellationToken ct = default)
    {
        var data = await CallApiAsync("SYNO.Docker.Project", "list", preferredVersion: 1,
            new Dictionary<string, string> { ["offset"] = "0", ["limit"] = "-1" }, ct: ct).ConfigureAwait(false);
        var arr = (data["projects"] ?? data["project"] ?? data["data"] ?? data["list"]) as JsonArray;
        var list = new List<DsmDockerProject>();
        if (arr is null) return list;
        foreach (var obj in arr.OfType<JsonObject>())
        {
            list.Add(new DsmDockerProject(
                Id: FirstNonEmpty(ReadStr(obj, "id"), ReadStr(obj, "project_id"), ""),
                Name: FirstNonEmpty(ReadStr(obj, "name"), ReadStr(obj, "project_name"), ""),
                Status: ReadStr(obj, "status")));
        }
        return list;
    }

    // MARK: - 3. File Station (Ported from LanStash DsmRepository.Files.cs)

    public async Task<IReadOnlyList<DsmFileItem>> ListFileStationAsync(string folderPath = "", int offset = 0, int limit = 200, CancellationToken ct = default)
    {
        const string api = "SYNO.FileStation.List";
        var isRoot = string.IsNullOrWhiteSpace(folderPath) || folderPath == "/";
        var method = isRoot ? "list_share" : "list";
        var parameters = new Dictionary<string, string>
        {
            ["offset"] = offset.ToString(CultureInfo.InvariantCulture),
            ["limit"] = Math.Min(limit, 500).ToString(CultureInfo.InvariantCulture),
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

    public string BuildFileStationDownloadUrl(string remotePath)
    {
        var sess = Session ?? throw new InvalidOperationException("尚未登录 DSM");
        var p = Uri.EscapeDataString($"[\"{remotePath.Replace("\\", "\\\\").Replace("\"", "\\\"")}\"]");
        return $"{sess.BaseUrl}/webapi/entry.cgi?api=SYNO.FileStation.Download&version=2&method=download&path={p}&mode=download&_sid={Uri.EscapeDataString(sess.Sid)}";
    }

    // MARK: - 4. Synology Photos Dual-Space (Ported from LanStash SynologyPhotosRepository)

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

    public async Task<IReadOnlyList<DsmPhotoItem>> ListPhotosAsync(bool sharedSpace = false, int offset = 0, int limit = 80, int? albumId = null, string? keyword = null, CancellationToken ct = default)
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

    public async Task<IReadOnlyList<DsmPhotoAlbum>> ListPhotoAlbumsAsync(int offset = 0, int limit = 100, CancellationToken ct = default)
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

    public async Task<byte[]?> FetchPhotoThumbnailAsync(DsmPhotoItem item, string size = "sm", CancellationToken ct = default)
    {
        if (Session is null || !item.ThumbnailUnitId.HasValue || string.IsNullOrWhiteSpace(item.CacheKey)) return null;
        var api = item.IsSharedSpace ? "SYNO.FotoTeam.Thumbnail" : "SYNO.Foto.Thumbnail";
        var url = $"{Session.BaseUrl}/webapi/entry.cgi?api={api}&version=2&method=get&id={item.ThumbnailUnitId.Value}&type=unit&size={size}&cache_key={Uri.EscapeDataString(item.CacheKey)}&_sid={Uri.EscapeDataString(Session.Sid)}";
        using var req = new HttpRequestMessage(HttpMethod.Get, url);
        if (!string.IsNullOrWhiteSpace(Session.SynoToken)) req.Headers.TryAddWithoutValidation("X-SYNO-TOKEN", Session.SynoToken);
        using var resp = await _http.SendAsync(req, ct).ConfigureAwait(false);
        return resp.IsSuccessStatusCode ? await resp.Content.ReadAsByteArrayAsync(ct).ConfigureAwait(false) : null;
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
