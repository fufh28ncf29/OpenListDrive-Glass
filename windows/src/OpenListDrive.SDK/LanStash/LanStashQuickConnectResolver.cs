// Ported & adapted from LanStash (yuangy1995/dsm-native-client @ 8f9a15cca87017a14b08fe8809e195097c491e20)
// Upstream: windows/src/LanStash.Infrastructure/DsmQuickConnectResolver.cs & NasAddressParser.cs
// Copyright (c) 2026 yuangy1995
// Licensed under Apache License 2.0 and MIT + NO CLAUDE License (MITNC-1.0)
// See THIRD_PARTY_LICENSES/LanStash/LICENSE and THIRD_PARTY_LICENSES/LanStash/LICENSE-MITNC.

using System.Security.Cryptography;
using System.Text;
using System.Text.Json.Nodes;

namespace OpenListDrive.SDK.LanStash;

public enum QuickConnectEndpointKind
{
    Local,
    External,
    Relay,
}

public sealed record QuickConnectEndpoint(string Host, int Port, QuickConnectEndpointKind Kind)
{
    public string BaseUrl => Port == 443 ? $"https://{Host}" : $"https://{Host}:{Port}";
}

public sealed class QuickConnectResolutionException(string message, string code) : Exception(message)
{
    public string Code { get; } = code;
}

/// <summary>
/// Direct port of LanStash's Synology QuickConnect resolver (`get_server_info`, regional `sites`,
/// `request_tunnel`, trusted QuickConnect domain validation, and `pingpong.cgi` `ezid` MD5 identity verification).
/// </summary>
public sealed class LanStashQuickConnectResolver(HttpClient httpClient)
{
    private const int MaximumResponseBytes = 1024 * 1024;
    private readonly HttpClient _http = httpClient;
    private static readonly string[] ControlUrls =
    [
        "https://global.quickconnect.to/Serv.php",
        "https://global.quickconnect.cn/Serv.php",
    ];

    public static bool IsPotentialQuickConnectId(string? raw)
    {
        if (string.IsNullOrWhiteSpace(raw)) return false;
        var s = raw.Trim();
        if (s.Length is < 2 or > 63) return false;
        if (s.Contains("://") || s.Contains('/') || s.Contains(':') || s.Contains('.')) return false;
        if (s[0] == '-' || s[^1] == '-') return false;
        return s.All(c => c is (>= 'a' and <= 'z') or (>= 'A' and <= 'Z') or (>= '0' and <= '9') or '-' or '_');
    }

    public async Task<IReadOnlyList<QuickConnectEndpoint>> ResolveAsync(string id, CancellationToken ct = default)
    {
        ValidateId(id);
        return DecodeEndpoints(await QueryServerInfoAsync(id.Trim(), ct).ConfigureAwait(false));
    }

    public async Task<QuickConnectEndpoint> RequestRelayAsync(string id, CancellationToken ct = default)
    {
        ValidateId(id);
        var cleanId = id.Trim();
        var controlUrl = await ResolveControlUrlAsync(cleanId, ct).ConfigureAwait(false);
        QuickConnectResolutionException? lastError = null;
        for (var attempt = 0; attempt < 3; attempt++)
        {
            try
            {
                var descriptor = DecodeRelayDescriptor(
                    await SendAsync("request_tunnel", true, cleanId, controlUrl, ct).ConfigureAwait(false),
                    cleanId);
                await VerifyRelayAsync(descriptor, ct).ConfigureAwait(false);
                return descriptor.Endpoint;
            }
            catch (QuickConnectResolutionException ex) when (ex.Code is not ("relay_disabled" or "identity_mismatch"))
            {
                lastError = ex;
                if (attempt < 2) await Task.Delay((attempt + 1) * 1000, ct).ConfigureAwait(false);
            }
        }
        throw lastError ?? new QuickConnectResolutionException("QuickConnect 中继暂不可用", "relay_unavailable");
    }

    public async Task<(QuickConnectEndpoint Endpoint, string RouteNote)> ResolveBestOrRelayAsync(string id, CancellationToken ct = default)
    {
        try
        {
            var direct = await ResolveAsync(id, ct).ConfigureAwait(false);
            var local = direct.FirstOrDefault(e => e.Kind == QuickConnectEndpointKind.Local);
            if (local is not null) return (local, "QuickConnect 局域网直连");
            if (direct.Count > 0) return (direct[0], "QuickConnect 外网直连");
        }
        catch (QuickConnectResolutionException ex) when (ex.Code is "no_direct_route")
        {
            // Fall through to official relay tunnel
        }
        var relay = await RequestRelayAsync(id, ct).ConfigureAwait(false);
        return (relay, "QuickConnect 官方中继");
    }

    public static IReadOnlyList<QuickConnectEndpoint> DecodeEndpoints(JsonArray responses)
    {
        var response = SuccessfulResponse(responses);
        if (!string.Equals(response["server"]?["ds_state"]?.GetValue<string>(), "CONNECTED", StringComparison.OrdinalIgnoreCase))
            throw new QuickConnectResolutionException("群晖 NAS 当前在 QuickConnect 中显示为离线", "offline");

        var port = response["service"]?["port"]?.GetValue<int>() ?? 0;
        var smartDns = response["smartdns"] as JsonObject;
        if (port is < 1 or > 65535 || smartDns is null)
            throw new QuickConnectResolutionException("QuickConnect 无可用直连路线", "no_direct_route");

        var endpoints = new List<QuickConnectEndpoint>();
        var seen = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        if (smartDns["lan"] is JsonArray lan)
        {
            foreach (var value in lan)
            {
                var host = value is JsonObject item ? item["host"]?.GetValue<string>() : value?.GetValue<string>();
                AddTrustedDirect(endpoints, seen, host, port, QuickConnectEndpointKind.Local);
            }
        }
        AddTrustedDirect(endpoints, seen, smartDns["host"]?.GetValue<string>(), port, QuickConnectEndpointKind.External);
        return endpoints.Count > 0
            ? endpoints
            : throw new QuickConnectResolutionException("QuickConnect 无可用直连路线", "no_direct_route");
    }

    private async Task<string> ResolveControlUrlAsync(string id, CancellationToken ct)
    {
        var response = SuccessfulResponse(await QueryServerInfoAsync(id, ct).ConfigureAwait(false));
        var host = response["env"]?["control_host"]?.GetValue<string>()?.ToLowerInvariant();
        if (host is null || !IsTrustedControlHost(host))
            throw new QuickConnectResolutionException("QuickConnect 控制节点响应无效", "invalid_response");
        return $"https://{host}/Serv.php";
    }

    private async Task<JsonArray> QueryServerInfoAsync(string id, CancellationToken ct)
    {
        QuickConnectResolutionException? lastError = null;
        var pending = new Queue<string>(ControlUrls);
        var scheduled = new HashSet<string>(ControlUrls, StringComparer.OrdinalIgnoreCase);
        while (pending.TryDequeue(out var controlUrl))
        {
            ct.ThrowIfCancellationRequested();
            try
            {
                var responses = await SendAsync("get_server_info", false, id, controlUrl, ct).ConfigureAwait(false);
                if (responses.OfType<JsonObject>().Any(item => item["errno"]?.GetValue<int>() == 0)) return responses;
                foreach (var response in responses.OfType<JsonObject>())
                {
                    if (response["sites"] is not JsonArray sites) continue;
                    foreach (var site in sites)
                    {
                        if (site is not JsonValue value || !value.TryGetValue<string>(out var host) || !IsTrustedControlHost(host))
                            throw new QuickConnectResolutionException("QuickConnect 返回了不受信任的站点域名", "invalid_response");
                        var url = $"https://{host.ToLowerInvariant()}/Serv.php";
                        if (scheduled.Count < 8 && scheduled.Add(url)) pending.Enqueue(url);
                    }
                }
                _ = SuccessfulResponse(responses);
            }
            catch (QuickConnectResolutionException ex)
            {
                lastError = ex;
            }
        }
        throw lastError ?? new QuickConnectResolutionException("QuickConnect 服务暂不可用", "service_unavailable");
    }

    private async Task<JsonArray> SendAsync(string command, bool stopWhenSuccess, string serverId, string controlUrl, CancellationToken ct)
    {
        var payload = new JsonArray
        {
            new JsonObject
            {
                ["version"] = 1,
                ["command"] = command,
                ["stop_when_error"] = false,
                ["stop_when_success"] = stopWhenSuccess,
                ["id"] = "mainapp_https",
                ["serverID"] = serverId,
                ["is_gofile"] = false,
                ["path"] = "",
            },
        };
        using var request = new HttpRequestMessage(HttpMethod.Post, controlUrl)
        {
            Content = new StringContent(payload.ToJsonString(), Encoding.UTF8, "application/json"),
        };
        request.Headers.Accept.ParseAdd("application/json");
        request.Headers.UserAgent.ParseAdd("OpenListDrive-LanStash/1.0");
        using var timeout = CancellationTokenSource.CreateLinkedTokenSource(ct);
        timeout.CancelAfter(command == "request_tunnel" ? TimeSpan.FromSeconds(30) : TimeSpan.FromSeconds(15));
        try
        {
            using var response = await _http.SendAsync(request, HttpCompletionOption.ResponseHeadersRead, timeout.Token).ConfigureAwait(false);
            if (!response.IsSuccessStatusCode)
                throw new QuickConnectResolutionException($"QuickConnect 控制服务器返回 HTTP {(int)response.StatusCode}", "service_unavailable");
            var node = await ReadJsonAsync(response, timeout.Token).ConfigureAwait(false);
            return node as JsonArray ?? throw new QuickConnectResolutionException("QuickConnect 响应格式异常", "invalid_response");
        }
        catch (OperationCanceledException) when (!ct.IsCancellationRequested)
        {
            throw new QuickConnectResolutionException("QuickConnect 解析超时", "service_unavailable");
        }
        catch (HttpRequestException ex)
        {
            throw new QuickConnectResolutionException($"QuickConnect 网络不可达：{ex.Message}", "service_unavailable");
        }
    }

    private async Task VerifyRelayAsync(RelayDescriptor descriptor, CancellationToken ct)
    {
        if (!descriptor.PingPongPath.StartsWith('/') || descriptor.PingPongPath.Length > 2048 ||
            descriptor.PingPongPath.Contains("://", StringComparison.Ordinal) || descriptor.PingPongPath.Contains('#'))
            throw new QuickConnectResolutionException("QuickConnect 中继校验路径异常", "invalid_response");

        var expectedId = Convert.ToHexString(MD5.HashData(Encoding.UTF8.GetBytes(descriptor.ServerId))).ToLowerInvariant();
        var uri = new Uri($"https://{descriptor.Endpoint.Host}{descriptor.PingPongPath}");
        for (var attempt = 0; attempt < 6; attempt++)
        {
            try
            {
                using var request = new HttpRequestMessage(HttpMethod.Get, uri);
                request.Headers.Accept.ParseAdd("application/json");
                using var response = await _http.SendAsync(request, HttpCompletionOption.ResponseHeadersRead, ct).ConfigureAwait(false);
                if (!response.IsSuccessStatusCode)
                    throw new QuickConnectResolutionException("QuickConnect 中继握手失败", "relay_unavailable");
                var node = await ReadJsonAsync(response, ct).ConfigureAwait(false) as JsonObject
                    ?? throw new QuickConnectResolutionException("QuickConnect 中继响应无效", "relay_unavailable");
                if (!string.Equals(node["ezid"]?.GetValue<string>(), expectedId, StringComparison.OrdinalIgnoreCase))
                    throw new QuickConnectResolutionException("QuickConnect 中继服务器身份校验失败，已禁止发送凭据", "identity_mismatch");
                return;
            }
            catch (QuickConnectResolutionException ex) when (ex.Code != "identity_mismatch" && attempt < 5)
            {
                await Task.Delay(1000, ct).ConfigureAwait(false);
            }
            catch (HttpRequestException) when (attempt < 5)
            {
                await Task.Delay(1000, ct).ConfigureAwait(false);
            }
        }
        throw new QuickConnectResolutionException("QuickConnect 中继超时未就绪", "relay_unavailable");
    }

    public static RelayDescriptor DecodeRelayDescriptor(JsonArray responses, string id)
    {
        if (responses.OfType<JsonObject>().Any(item => item["errno"]?.GetValue<int>() == 19))
            throw new QuickConnectResolutionException("NAS 未开启 QuickConnect 中继服务", "relay_disabled");
        var response = SuccessfulResponse(responses);
        var service = response["service"] as JsonObject;
        var server = response["server"] as JsonObject;
        var env = response["env"] as JsonObject;
        var relayPort = service?["relay_port"]?.GetValue<int>() ?? 0;
        var serverId = server?["serverID"]?.GetValue<string>();
        var region = env?["relay_region"]?.GetValue<string>()?.ToLowerInvariant();
        var controlHost = env?["control_host"]?.GetValue<string>()?.ToLowerInvariant();
        if (string.IsNullOrWhiteSpace(service?["relay_ip"]?.GetValue<string>()) ||
            relayPort is < 1 or > 65535 || string.IsNullOrWhiteSpace(serverId) ||
            region is null || !IsValidHostLabel(region) || controlHost is null || !IsTrustedControlHost(controlHost))
            throw new QuickConnectResolutionException("QuickConnect 中继信息不完整", "relay_unavailable");

        var topDomain = controlHost.EndsWith(".quickconnect.cn", StringComparison.Ordinal) ? "cn" : "to";
        var host = $"{id.ToLowerInvariant()}.{region}.quickconnect.{topDomain}";
        if (!IsTrustedRelayHost(host))
            throw new QuickConnectResolutionException("QuickConnect 中继域名不受信任", "invalid_response");
        return new RelayDescriptor(
            new QuickConnectEndpoint(host, 443, QuickConnectEndpointKind.Relay),
            serverId,
            server?["pingpong_path"]?.GetValue<string>() ?? "/webman/pingpong.cgi?action=cors&quickconnect=true");
    }

    public static bool IsTrustedRelayHost(string host)
    {
        var labels = host.ToLowerInvariant().Split('.');
        return labels.Length == 4 && labels[2] == "quickconnect" && labels[3] is "to" or "cn"
               && IsValidHostLabel(labels[0]) && IsValidHostLabel(labels[1]);
    }

    private static JsonObject SuccessfulResponse(JsonArray responses) =>
        responses.OfType<JsonObject>().FirstOrDefault(item => item["errno"]?.GetValue<int>() == 0)
        ?? throw new QuickConnectResolutionException("未找到对应的 QuickConnect ID", "not_found");

    private static void AddTrustedDirect(ICollection<QuickConnectEndpoint> endpoints, ISet<string> seen, string? rawHost, int port, QuickConnectEndpointKind kind)
    {
        var host = rawHost?.ToLowerInvariant();
        if (host is not null && IsTrustedDirectHost(host) && seen.Add(host))
            endpoints.Add(new QuickConnectEndpoint(host, port, kind));
    }

    public static bool IsTrustedDirectHost(string host)
    {
        var labels = host.Split('.');
        return labels.Length >= 4 && labels[^3] == "direct" && labels[^2] == "quickconnect"
               && labels[^1] is "to" or "cn" && labels.All(IsValidHostLabel);
    }

    private static bool IsTrustedControlHost(string host) =>
        (host.EndsWith(".quickconnect.to", StringComparison.Ordinal) || host.EndsWith(".quickconnect.cn", StringComparison.Ordinal))
        && host.Split('.').All(IsValidHostLabel);

    private static bool IsValidHostLabel(string value) =>
        value.Length is >= 1 and <= 63 && value[0] != '-' && value[^1] != '-'
        && value.All(c => c is (>= 'a' and <= 'z') or (>= 'A' and <= 'Z') or (>= '0' and <= '9') or '-');

    private static void ValidateId(string id)
    {
        if (!IsPotentialQuickConnectId(id))
            throw new QuickConnectResolutionException($"无效的 QuickConnect ID：{id}", "invalid_id");
    }

    private static async Task<JsonNode?> ReadJsonAsync(HttpResponseMessage response, CancellationToken ct)
    {
        if (response.Content.Headers.ContentLength > MaximumResponseBytes)
            throw new QuickConnectResolutionException("QuickConnect 响应体过大", "invalid_response");
        await using var source = await response.Content.ReadAsStreamAsync(ct).ConfigureAwait(false);
        using var memory = new MemoryStream();
        var buffer = new byte[8192];
        int count;
        while ((count = await source.ReadAsync(buffer, ct).ConfigureAwait(false)) > 0)
        {
            if (memory.Length + count > MaximumResponseBytes)
                throw new QuickConnectResolutionException("QuickConnect 响应体过大", "invalid_response");
            await memory.WriteAsync(buffer.AsMemory(0, count), ct).ConfigureAwait(false);
        }
        memory.Position = 0;
        return await JsonNode.ParseAsync(memory, cancellationToken: ct).ConfigureAwait(false);
    }

    public sealed record RelayDescriptor(QuickConnectEndpoint Endpoint, string ServerId, string PingPongPath);
}
