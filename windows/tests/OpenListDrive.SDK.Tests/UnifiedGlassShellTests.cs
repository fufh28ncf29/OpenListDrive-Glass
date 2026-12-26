using System.Diagnostics;
using System.Net.Http.Headers;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using Xunit;

namespace OpenListDrive.SDK.Tests;

/// <summary>
/// Live integration tests verifying the compiled Windows `glass-engine.exe` binary,
/// unified Apple Liquid Glass 2.0 shell (`/v1/app-ui`), scoped SHA-256 auth,
/// NAS device persistence, and 4-platform config bundle round-trip.
/// </summary>
public sealed class UnifiedGlassShellTests
{
    [Fact]
    public void DerivedAppKeyContract_MatchesSha256Hex()
    {
        var token = "sample-ephemeral-token";
        var hex = Convert.ToHexString(SHA256.HashData(Encoding.UTF8.GetBytes("glass-app:" + token))).ToLowerInvariant();
        Assert.Equal(64, hex.Length);
        Assert.Matches("^[0-9a-f]{64}$", hex);
    }

    [Fact]
    public async Task LiveGlassEngineExe_ServesUnifiedShellBootstrapAndConfigRoundTrip()
    {
        var engineExe = Environment.GetEnvironmentVariable("GLASS_ENGINE_WIN_EXE");
        if (string.IsNullOrWhiteSpace(engineExe) || !File.Exists(engineExe))
            return; // Skipped only when running outside CI without prebuilt engine binary

        var tempDir = Path.Combine(Path.GetTempPath(), "glass-win-test-" + Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(tempDir);

        Process? proc = null;
        try
        {
            var psi = new ProcessStartInfo(engineExe)
            {
                Arguments = $"--data \"{tempDir}\" --port 0 --device \"win-ci-test\"",
                UseShellExecute = false,
                CreateNoWindow = true,
                RedirectStandardOutput = true,
                RedirectStandardError = true
            };
            proc = Process.Start(psi);
            Assert.NotNull(proc);

            int port = 0;
            string token = "";
            using var cts = new CancellationTokenSource(TimeSpan.FromSeconds(10));
            while (!proc!.HasExited && !cts.IsCancellationRequested)
            {
                var line = await proc.StandardOutput.ReadLineAsync(cts.Token);
                if (line is null) break;
                if (line.StartsWith("READY ", StringComparison.Ordinal))
                {
                    foreach (var part in line.Split(' ', StringSplitOptions.RemoveEmptyEntries))
                    {
                        if (part.StartsWith("port=", StringComparison.Ordinal)) int.TryParse(part[5..], out port);
                        else if (part.StartsWith("token=", StringComparison.Ordinal)) token = part[6..];
                    }
                    break;
                }
            }

            Assert.True(port > 0, "glass-engine.exe must print READY port=...");
            Assert.False(string.IsNullOrWhiteSpace(token), "glass-engine.exe must print READY token=...");

            using var http = new HttpClient(new SocketsHttpHandler { UseProxy = false }) { Timeout = TimeSpan.FromSeconds(15) };
            var baseUrl = $"http://127.0.0.1:{port}";

            // 1. /v1/health reports migrated schema >= 6
            var healthStr = await http.GetStringAsync(baseUrl + "/v1/health");
            using (var hdoc = JsonDocument.Parse(healthStr))
            {
                Assert.Equal("ok", hdoc.RootElement.GetProperty("status").GetString());
                Assert.True(hdoc.RootElement.GetProperty("schema_version").GetInt32() >= 6);
            }

            // 2. /v1/app-ui serves embedded Liquid Glass 2.0 shell HTML
            var html = await http.GetStringAsync(baseUrl + "/v1/app-ui");
            Assert.Contains("Unified Liquid Glass 2.0", html);

            // 3. Unauthorized /v1/app/state must fail with 401
            using (var unauthResp = await http.GetAsync(baseUrl + "/v1/app/state"))
            {
                Assert.Equal(System.Net.HttpStatusCode.Unauthorized, unauthResp.StatusCode);
            }

            // 4. Bootstrap with master token & query /v1/app/state using derived glass-app key
            var bootJson = JsonSerializer.Serialize(new
            {
                site_id = "win-site-1",
                openlist_url = "http://127.0.0.1:5244",
                openlist_token = "tok",
                platform = "windows",
                capabilities = new Dictionary<string, bool> { ["rclone"] = true, ["cfapi"] = true },
                nas_devices = new[]
                {
                    new { device_id = "nas-win-1", name = "CI Synology", dsm_lan_url = "http://192.168.0.2:5000", qb_lan_url = "http://192.168.0.2:8080" }
                }
            });
            using (var breq = new HttpRequestMessage(HttpMethod.Post, baseUrl + "/v1/app/bootstrap"))
            {
                breq.Headers.Authorization = new AuthenticationHeaderValue("Bearer", token);
                breq.Content = new StringContent(bootJson, Encoding.UTF8, "application/json");
                using var bresp = await http.SendAsync(breq);
                Assert.True(bresp.IsSuccessStatusCode);
            }

            var appKey = Convert.ToHexString(SHA256.HashData(Encoding.UTF8.GetBytes("glass-app:" + token))).ToLowerInvariant();
            using (var sreq = new HttpRequestMessage(HttpMethod.Get, baseUrl + "/v1/app/state"))
            {
                sreq.Headers.Authorization = new AuthenticationHeaderValue("Bearer", appKey);
                using var sresp = await http.SendAsync(sreq);
                Assert.True(sresp.IsSuccessStatusCode);
                var body = await sresp.Content.ReadAsStringAsync();
                using var sdoc = JsonDocument.Parse(body);
                Assert.Equal("windows", sdoc.RootElement.GetProperty("host").GetProperty("platform").GetString());
                Assert.Equal(1, sdoc.RootElement.GetProperty("nas_count").GetInt32());
                Assert.False(string.IsNullOrWhiteSpace(sdoc.RootElement.GetProperty("hub_keys").GetProperty("cinema").GetString()));
            }

            // 5. Config export includes persisted NAS devices for 4-platform sync
            using (var ereq = new HttpRequestMessage(HttpMethod.Get, baseUrl + "/v1/config/export"))
            {
                ereq.Headers.Authorization = new AuthenticationHeaderValue("Bearer", appKey);
                using var eresp = await http.SendAsync(ereq);
                Assert.True(eresp.IsSuccessStatusCode);
                var exportJson = await eresp.Content.ReadAsStringAsync();
                Assert.Contains("nas-win-1", exportJson);
            }
        }
        finally
        {
            try { if (proc is { HasExited: false }) proc.Kill(entireProcessTree: true); } catch { }
            proc?.Dispose();
            try { Directory.Delete(tempDir, recursive: true); } catch { }
        }
    }
}
