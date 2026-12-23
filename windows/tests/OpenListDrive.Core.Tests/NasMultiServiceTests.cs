using System.Net;
using System.Text;
using OpenListDrive.SDK;
using Xunit;

namespace OpenListDrive.Core.Tests;

public sealed class NasMultiServiceTests
{
    [Fact]
    public async Task OfflineDownload_SubmitsIdempotently_AndClassifiesDownloadVsTransferStages()
    {
        int port = FindFreePort();
        using var listener = new HttpListener();
        listener.Prefixes.Add($"http://127.0.0.1:{port}/");
        listener.Start();

        int addCalls = 0;
        var cts = new CancellationTokenSource();
        var serverTask = Task.Run(async () =>
        {
            while (!cts.IsCancellationRequested)
            {
                HttpListenerContext ctx;
                try { ctx = await listener.GetContextAsync(); }
                catch { break; }

                var path = ctx.Request.Url?.AbsolutePath ?? "";
                string body = "{}";
                if (path == "/api/public/offline_download_tools")
                {
                    body = """{"code":200,"message":"success","data":["aria2","SimpleHttp"]}""";
                }
                else if (path == "/api/fs/add_offline_download")
                {
                    Interlocked.Increment(ref addCalls);
                    body = """{"code":200,"message":"success","data":{"tasks":[{"id":"dl-101","name":"movie.mkv"}]}}""";
                }
                else if (path == "/api/task/offline_download/undone")
                {
                    body = """{"code":200,"data":[{"id":"dl-101","name":"movie.mkv","creator":"admin","state":1,"status":"downloading","progress":42.5,"total_bytes":1000,"error":""}]}""";
                }
                else if (path == "/api/task/offline_download_transfer/done")
                {
                    body = """{"code":200,"data":[{"id":"tr-202","name":"movie.mkv","creator":"admin","state":7,"status":"transfer","progress":0,"total_bytes":1000,"error":"quota exceeded"}]}""";
                }
                else
                {
                    body = """{"code":200,"data":[]}""";
                }

                var bytes = Encoding.UTF8.GetBytes(body);
                ctx.Response.StatusCode = 200;
                ctx.Response.ContentType = "application/json";
                await ctx.Response.OutputStream.WriteAsync(bytes);
                ctx.Response.Close();
            }
        });

        try
        {
            using var client = new NasMultiServiceClient();
            var baseUrl = $"http://127.0.0.1:{port}";

            var tools = await client.FetchOfflineDownloadToolsAsync(baseUrl, "tok-test", "/Crypt/Movies");
            Assert.Contains("aria2", tools);

            // First submission succeeds
            var first = await client.SubmitOfflineDownloadAsync("nas-1", baseUrl, "tok-test", "/Crypt/Movies", ["https://example.com/movie.mkv"], "aria2");
            Assert.True(first.Accepted);
            Assert.Single(first.TaskIds);
            Assert.Equal("dl-101", first.TaskIds[0]);

            // Rapid duplicate click within 30s is blocked by idempotency guard -> server only called ONCE!
            var dup = await client.SubmitOfflineDownloadAsync("nas-1", baseUrl, "tok-test", "/Crypt/Movies", ["https://example.com/movie.mkv"], "aria2");
            Assert.False(dup.Accepted);
            Assert.True(dup.PendingVerification);
            Assert.Equal(1, addCalls);

            // Tasks reflect download vs transfer failure accurately
            var tasks = await client.FetchOfflineTasksAsync(baseUrl, "tok-test");
            Assert.Contains(tasks, t => t.Id == "dl-101" && !t.IsTransferStage && t.StageLabel == "下载中");
            Assert.Contains(tasks, t => t.Id == "tr-202" && t.IsTransferStage && t.StageLabel.Contains("转存失败"));
        }
        finally
        {
            cts.Cancel();
            listener.Stop();
            await serverTask;
        }
    }

    [Fact]
    public async Task Qbittorrent_AdaptsV5StopStart_AndGuardsDeleteFiles_AndRouteBlocksIdentityMismatch()
    {
        Assert.Equal("/api/v2/torrents/pause", NasMultiServiceClient.QbPausePath("2.9.3"));
        Assert.Equal("/api/v2/torrents/stop", NasMultiServiceClient.QbPausePath("2.11.2"));
        Assert.Equal("/api/v2/torrents/start", NasMultiServiceClient.QbResumePath("2.11.2"));
        Assert.Equal("做种中", NasMultiServiceClient.ClassifyQbStage("stalledUP"));
        Assert.NotNull(NasMultiServiceClient.GetContainerRestartImpactWarning("openlist", "openlistteam/openlist"));
        Assert.Null(NasMultiServiceClient.GetContainerRestartImpactWarning("uptime-kuma", "louislam/uptime-kuma"));

        using var client = new NasMultiServiceClient();
        await Assert.ThrowsAsync<InvalidOperationException>(() =>
            client.DeleteQbTorrentsAsync("http://127.0.0.1:8080", ["abc"], deleteFiles: true, explicitlyConfirmed: false));

        // Mock server returns wrong service identity -> ProbeBestEndpointAsync MUST block credentials!
        int port = FindFreePort();
        using var listener = new HttpListener();
        listener.Prefixes.Add($"http://127.0.0.1:{port}/");
        listener.Start();
        var cts = new CancellationTokenSource();
        var serverTask = Task.Run(async () =>
        {
            while (!cts.IsCancellationRequested)
            {
                HttpListenerContext ctx;
                try { ctx = await listener.GetContextAsync(); }
                catch { break; }
                var bytes = Encoding.UTF8.GetBytes("{\"service\":\"stranger-portal\"}");
                ctx.Response.StatusCode = 200;
                await ctx.Response.OutputStream.WriteAsync(bytes);
                ctx.Response.Close();
            }
        });
        try
        {
            var probe = await client.ProbeBestEndpointAsync(
                [new NasEndpointConfig("lan", NasEndpointKind.Lan, $"http://127.0.0.1:{port}", ExpectedIdentityFingerprint: "openlist-home-nas")],
                "/api/public/settings");
            Assert.False(probe.IsVerified);
            Assert.False(probe.AllowCredentials);
        }
        finally
        {
            cts.Cancel();
            listener.Stop();
            await serverTask;
        }
    }

    private static int FindFreePort()
    {
        using var sock = new System.Net.Sockets.TcpListener(IPAddress.Loopback, 0);
        sock.Start();
        var p = ((IPEndPoint)sock.LocalEndpoint).Port;
        sock.Stop();
        return p;
    }
}
