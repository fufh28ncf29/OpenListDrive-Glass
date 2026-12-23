using System.Text.Json;

namespace OpenListDrive.SDK;

public sealed record AdminFieldSpec(
    string Name,
    string Type,
    string DefaultValue = "",
    IReadOnlyList<string>? Options = null,
    bool Required = false,
    string Help = "");

public sealed record AdminDriverSchema(
    string DriverName,
    IReadOnlyList<AdminFieldSpec> CommonFields,
    IReadOnlyList<AdminFieldSpec> AdditionalFields)
{
    public IReadOnlyList<AdminFieldSpec> AllFields => CommonFields.Concat(AdditionalFields).ToList();
    public HashSet<string> AdditionalKeySet => AdditionalFields.Select(f => f.Name).ToHashSet(StringComparer.Ordinal);
}

public sealed record AdminJsonRecord(string Id, int NumericId, JsonElement Raw)
{
    public string GetString(string key)
        => Raw.TryGetProperty(key, out var p) && p.ValueKind != JsonValueKind.Null ? p.ToString() : "";

    public int GetInt(string key)
        => Raw.TryGetProperty(key, out var p) && p.ValueKind == JsonValueKind.Number ? p.GetInt32() : 0;

    public bool GetBool(string key)
        => Raw.TryGetProperty(key, out var p) && p.ValueKind == JsonValueKind.True;
}

/// <summary>
/// Full native OpenList Admin API covering 94+ storage drivers, user permission bitmasks,
/// meta rules (including password-protected share meta rules!), and site settings. Zero WebView.
/// </summary>
public static class OpenListAdminExtensions
{
    public static async Task<Dictionary<string, AdminDriverSchema>> FetchDriverSchemasAsync(this OpenListClient client, CancellationToken ct = default)
    {
        var data = await client.RequestJsonAsync<JsonElement>(HttpMethod.Get, "/api/admin/driver/list", null, requiresAuth: true, ct: ct);
        var result = new Dictionary<string, AdminDriverSchema>(StringComparer.Ordinal);
        if (data.ValueKind != JsonValueKind.Object) return result;

        foreach (var prop in data.EnumerateObject())
        {
            if (prop.Value.ValueKind != JsonValueKind.Object) continue;
            var common = ParseFields(prop.Value, "common");
            var additional = ParseFields(prop.Value, "additional");
            result[prop.Name] = new AdminDriverSchema(prop.Name, common, additional);
        }
        return result;
    }

    public static async Task<List<AdminJsonRecord>> FetchAdminRecordsAsync(this OpenListClient client, string route, CancellationToken ct = default)
    {
        if (route == "setting")
        {
            var arr = await client.RequestJsonAsync<JsonElement>(HttpMethod.Get, "/api/admin/setting/list", null, requiresAuth: true, ct: ct);
            var list = new List<AdminJsonRecord>();
            if (arr.ValueKind == JsonValueKind.Array)
            {
                foreach (var elem in arr.EnumerateArray())
                {
                    var key = elem.TryGetProperty("key", out var k) ? k.GetString() ?? "" : "";
                    var flag = elem.TryGetProperty("flag", out var f) && f.ValueKind == JsonValueKind.Number ? f.GetInt32() : 0;
                    if (flag >= 3 || key == "token") continue;
                    list.Add(new AdminJsonRecord(key, 0, elem.Clone()));
                }
            }
            return list;
        }

        var collected = new List<AdminJsonRecord>();
        for (var page = 1; page <= 50; page++)
        {
            var data = await client.RequestJsonAsync<JsonElement>(
                HttpMethod.Get, $"/api/admin/{route}/list?page={page}&per_page=100", null, requiresAuth: true, ct: ct);
            var total = data.TryGetProperty("total", out var t) && t.ValueKind == JsonValueKind.Number ? t.GetInt32() : 0;
            if (!data.TryGetProperty("content", out var arr) || arr.ValueKind != JsonValueKind.Array) break;
            var count = 0;
            foreach (var elem in arr.EnumerateArray())
            {
                var id = elem.TryGetProperty("id", out var idProp) && idProp.ValueKind == JsonValueKind.Number ? idProp.GetInt32() : 0;
                collected.Add(new AdminJsonRecord($"{route}-{id}", id, elem.Clone()));
                count++;
            }
            if (count == 0 || collected.Count >= total) break;
        }
        return collected;
    }

    public static async Task SaveAdminRecordAsync(this OpenListClient client, string route, string rawJsonBody, bool isCreating, CancellationToken ct = default)
    {
        var path = route == "setting"
            ? "/api/admin/setting/save"
            : $"/api/admin/{route}/{(isCreating ? "create" : "update")}";
        await client.RequestOptionalJsonAsync<JsonElement>(HttpMethod.Post, path, rawJsonBody, requiresAuth: true, ct: ct);
    }

    public static async Task PerformAdminActionAsync(this OpenListClient client, string route, string action, int id, CancellationToken ct = default)
    {
        await client.RequestOptionalJsonAsync<JsonElement>(
            HttpMethod.Post, $"/api/admin/{route}/{action}?id={id}", "{}", requiresAuth: true, ct: ct);
    }

    private static List<AdminFieldSpec> ParseFields(JsonElement parent, string propertyName)
    {
        var list = new List<AdminFieldSpec>();
        if (!parent.TryGetProperty(propertyName, out var arr) || arr.ValueKind != JsonValueKind.Array)
            return list;

        foreach (var row in arr.EnumerateArray())
        {
            var name = row.TryGetProperty("name", out var n) ? n.GetString() : null;
            if (string.IsNullOrEmpty(name)) continue;
            var type = row.TryGetProperty("type", out var t) ? t.GetString() ?? "string" : "string";
            var def = row.TryGetProperty("default", out var d) ? d.GetString() ?? "" : "";
            var optStr = row.TryGetProperty("options", out var o) ? o.GetString() ?? "" : "";
            var opts = optStr.Split(',', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries);
            var req = row.TryGetProperty("required", out var r) && r.ValueKind == JsonValueKind.True;
            var help = row.TryGetProperty("help", out var h) ? h.GetString() ?? "" : "";
            list.Add(new AdminFieldSpec(name, type, def, opts, req, help));
        }
        return list;
    }
}
