using System.Net;
using System.Net.Sockets;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using OpenListDrive.Core.Models;
using OpenListDrive.Core.Security;
using OpenListDrive.Core.Storage;
using OpenListDrive.SDK;
using OpenListDrive.Service;
using Xunit;

namespace OpenListDrive.SDK.Tests;

public sealed class LiveOpenListWindowsFixture : IAsyncLifetime
{
    public string TempRoot { get; } = Path.Combine(Path.GetTempPath(), $"old-sdk-live-{Guid.NewGuid():N}");
    public string LocalStorageRoot => Path.Combine(TempRoot, "storage-backing");
    public AppDataContainer Container { get; private set; } = null!;
    public OpenListProcessManager ProcessManager { get; private set; } = null!;
    public OpenListClient Client { get; private set; } = null!;
    public int Port { get; private set; }
    public string AdminPassword { get; } = "WinLivePass_2026!";

    public async Task InitializeAsync()
    {
        Directory.CreateDirectory(TempRoot);
        Directory.CreateDirectory(LocalStorageRoot);
        Container = new AppDataContainer(Path.Combine(TempRoot, "appdata"));

        var exePath = LocateOpenListExe();
        Assert.True(File.Exists(exePath), $"Real openlist.exe not found at {exePath}. Run scripts/build-windows.ps1 or CI download step first.");
        File.Copy(exePath, Path.Combine(Container.KernelDirectory, "openlist.exe"), overwrite: true);

        Port = FindFreePort();
        ProcessManager = new OpenListProcessManager(Container);
        await ProcessManager.StartAsync(Port, allowLan: false, initialAdminPassword: AdminPassword, autoRestartOnCrash: false);

        Client = new OpenListClient(new Uri($"http://127.0.0.1:{Port}"));
        await Client.LoginAsync("admin", AdminPassword);

        // Mount a real Local storage at /LiveDrive backed by LocalStorageRoot
        var payload = JsonSerializer.Serialize(new Dictionary<string, object?>
        {
            ["mount_path"] = "/LiveDrive",
            ["driver"] = "Local",
            ["cache_expiration"] = 0,
            ["addition"] = JsonSerializer.Serialize(new Dictionary<string, string>
            {
                ["root_folder_path"] = LocalStorageRoot
            })
        });
        await Client.SaveAdminRecordAsync("storage", payload, isCreating: true);
    }

    public async Task DisposeAsync()
    {
        if (ProcessManager is not null) await ProcessManager.StopAsync();
        Client?.Dispose();
        try { Directory.Delete(TempRoot, recursive: true); } catch { }
    }

    private static string LocateOpenListExe()
    {
        var env = Environment.GetEnvironmentVariable("OPENLIST_WIN_EXE");
        if (!string.IsNullOrWhiteSpace(env) && File.Exists(env)) return env;

        var dir = new DirectoryInfo(AppContext.BaseDirectory);
        while (dir is not null)
        {
            var candidate = Path.Combine(dir.FullName, "Vendor", "openlist-win", "openlist.exe");
            if (File.Exists(candidate)) return candidate;
            dir = dir.Parent;
        }
        return Path.Combine(AppContext.BaseDirectory, "openlist.exe");
    }

    private static int FindFreePort()
    {
        using var l = new TcpListener(IPAddress.Loopback, 0);
        l.Start();
        var port = ((IPEndPoint)l.LocalEndpoint).Port;
        l.Stop();
        return port;
    }
}

public sealed class LiveOpenListSdkTests : IClassFixture<LiveOpenListWindowsFixture>
{
    private readonly LiveOpenListWindowsFixture _fx;
    public LiveOpenListSdkTests(LiveOpenListWindowsFixture fx) => _fx = fx;

    [Fact]
    public async Task LocalService_BindsLoopbackAndAdminFetchesAll94PlusDrivers()
    {
        Assert.Equal(LocalServiceState.Running, _fx.ProcessManager.State);
        Assert.True(await _fx.Client.PingAsync());

        var me = await _fx.Client.MeAsync();
        Assert.True(me.IsAdmin);

        var drivers = await _fx.Client.FetchDriverSchemasAsync();
        Assert.True(drivers.Count >= 90, $"Expected >= 90 OpenList storage drivers, got {drivers.Count}");
        Assert.Contains("Local", drivers.Keys);
    }

    [Fact]
    public async Task StreamingUploadDownloadRangeReadAndCrud_WorkLiveAgainstWindowsOpenList()
    {
        // 1. Create Chinese folder
        await _fx.Client.MkdirAsync("/LiveDrive/测试目录");

        // 2. Upload 2 MiB binary file with streaming PUT + SHA-256 verification
        var payload = new byte[2 * 1024 * 1024];
        RandomNumberGenerator.Fill(payload);
        var srcFile = Path.Combine(_fx.TempRoot, "大文件测试.bin");
        await File.WriteAllBytesAsync(srcFile, payload);
        var expectedSha = await ChecksumVerifier.ComputeHexAsync(srcFile, "sha256");

        var uploaded = await _fx.Client.UploadFileStreamAsync(srcFile, "/LiveDrive/测试目录/大文件测试.bin");

        var listing = await _fx.Client.ListAllEntriesProgressiveAsync("/LiveDrive/测试目录", perPage: 50, refresh: true);
        Assert.Contains(listing.Items, i => i.Name == "大文件测试.bin" && i.Size == payload.Length);

        // 3. Random-access Range read (used by WinFsp virtual disk video seeking!)
        var chunk = new byte[4096];
        var readBytes = await _fx.Client.ReadRangeAsync(uploaded, offset: 65536, chunk);
        Assert.Equal(4096, readBytes);
        Assert.Equal(payload.AsSpan(65536, 4096).ToArray(), chunk);

        // 4. Full streaming download + SHA-256 verification
        var dlFile = Path.Combine(_fx.TempRoot, "downloaded.bin");
        await _fx.Client.DownloadFileStreamAsync("/LiveDrive/测试目录/大文件测试.bin", dlFile);
        var actualSha = await ChecksumVerifier.ComputeHexAsync(dlFile, "sha256");
        Assert.Equal(expectedSha, actualSha);

        // 5. Rename & Delete
        await _fx.Client.RenameAsync("/LiveDrive/测试目录/大文件测试.bin", "已重命名.bin");
        var renamedListing = await _fx.Client.ListAllEntriesAsync("/LiveDrive/测试目录", refresh: true);
        Assert.Contains(renamedListing.Items, i => i.Name == "已重命名.bin");

        await _fx.Client.RemoveAsync("/LiveDrive/测试目录", ["已重命名.bin"]);
        var emptyListing = await _fx.Client.ListAllEntriesAsync("/LiveDrive/测试目录", refresh: true);
        Assert.DoesNotContain(emptyListing.Items, i => i.Name == "已重命名.bin");
    }

    [Fact]
    public async Task ShareGateway_EnforcesPasswordMaxDownloadsAndRevocationWithoutLeakingAdminToken()
    {
        var txtPath = Path.Combine(_fx.TempRoot, "share-doc.txt");
        await File.WriteAllTextAsync(txtPath, "OpenList Drive Share Secret Payload", Encoding.UTF8);
        await _fx.Client.UploadFileStreamAsync(txtPath, "/LiveDrive/share-doc.txt");

        using var db = new MetadataDatabase(Path.Combine(_fx.TempRoot, "share-live.sqlite"));
        var site = SiteProfile.DefaultLocal(_fx.Port);
        using var shareSvc = new ShareService(db, id => id == site.Id ? _fx.Client : null);
        shareSvc.StartGateway(FindFreeGatewayPort(), allowLan: false);

        var item = await _fx.Client.GetItemAsync("/LiveDrive/share-doc.txt");
        var created = await shareSvc.CreateShareAsync(
            new ShareCreationRequest(site, item, Password: "pass123", ExpiresIn: TimeSpan.FromHours(1), MaxDownloads: 1),
            new AppSettings());

        using var http = new HttpClient();
        // Wrong / missing password MUST return 401
        var unauth = await http.GetAsync(created.Record.ShareUrl);
        Assert.Equal(HttpStatusCode.Unauthorized, unauth.StatusCode);

        // Correct password MUST return file content and NOT leak admin token!
        var okResp = await http.GetAsync($"{created.Record.ShareUrl}?pwd=pass123");
        Assert.Equal(HttpStatusCode.OK, okResp.StatusCode);
        var body = await okResp.Content.ReadAsStringAsync();
        Assert.Equal("OpenList Drive Share Secret Payload", body);
        Assert.False(okResp.Headers.Contains("Authorization"));

        // Second download MUST be blocked (MaxDownloads = 1)
        var exceeded = await http.GetAsync($"{created.Record.ShareUrl}?pwd=pass123");
        Assert.Equal(HttpStatusCode.Forbidden, exceeded.StatusCode);

        // Revocation MUST immediately return 410 Gone
        await shareSvc.RevokeShareAsync(created.Record);
        var revoked = await http.GetAsync($"{created.Record.ShareUrl}?pwd=pass123");
        Assert.Equal(HttpStatusCode.Gone, revoked.StatusCode);
    }

    [Fact]
    public async Task LocalMediaStreamProxy_StreamsRangePartialContentLiveAgainstWindowsOpenList()
    {
        var samplePath = Path.Combine(_fx.TempRoot, "sample-video.mp4");
        var bytes = Encoding.UTF8.GetBytes("0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz");
        await File.WriteAllBytesAsync(samplePath, bytes);
        var uploaded = await _fx.Client.UploadFileStreamAsync(samplePath, "/LiveDrive/sample-video.mp4");

        using var proxy = new LocalMediaStreamProxy();
        var streamUri = proxy.RegisterPlaybackUri(_fx.Client, uploaded);

        using var http = new HttpClient();
        using var req = new HttpRequestMessage(HttpMethod.Get, streamUri);
        req.Headers.Range = new System.Net.Http.Headers.RangeHeaderValue(10, 19);
        using var resp = await http.SendAsync(req);
        Assert.Equal(HttpStatusCode.PartialContent, resp.StatusCode);
        var slice = await resp.Content.ReadAsStringAsync();
        Assert.Equal("ABCDEFGHIJ", slice);
    }

    [Fact]
    public async Task QuarkHttp412Fallback_ReadRangeAndMediaProxy_RecoverViaOpenListForceProxy()
    {
        var samplePath = Path.Combine(_fx.TempRoot, "quark-412-sample.bin");
        var bytes = Encoding.UTF8.GetBytes("0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz");
        await File.WriteAllBytesAsync(samplePath, bytes);
        var uploaded = await _fx.Client.UploadFileStreamAsync(samplePath, "/LiveDrive/quark-412-sample.bin");

        // 1. Quark driver items proactively resolve to OpenList /p/<path>?force=1&d=1
        using var testClient = new OpenListClient(_fx.Client.BaseUri, _fx.Client.CurrentToken);
        var quarkItem = uploaded with { Provider = "Quark", RawUrl = "https://dl-pc.quark.cn/fake-direct" };
        Assert.True(testClient.ShouldPreferProxyStream(quarkItem));
        var resolvedQuark = testClient.ResolveDownloadUri(quarkItem);
        Assert.StartsWith("/p/", resolvedQuark.AbsolutePath);
        Assert.Contains("force=1", resolvedQuark.Query);

        // 2. Any external raw_url returning HTTP 412 (simulating Quark/UC CDN rejecting missing Cookie/Referer/UA)
        //    MUST transparently fall back to live openlist.exe /p/?force=1&d=1 for both Range reads and media proxy!
        var stubPort = FindFreeGatewayPort();
        using var stub = new HttpListener();
        stub.Prefixes.Add($"http://127.0.0.1:{stubPort}/");
        stub.Start();
        using var cts = new CancellationTokenSource();
        var stubLoop = Task.Run(async () =>
        {
            while (!cts.IsCancellationRequested && stub.IsListening)
            {
                try
                {
                    var ctx = await stub.GetContextAsync();
                    ctx.Response.StatusCode = (int)HttpStatusCode.PreconditionFailed; // HTTP 412
                    ctx.Response.Close();
                }
                catch { break; }
            }
        });

        try
        {
            var failingRawItem = uploaded with
            {
                Provider = "ThirdPartyHeaderLockedCDN",
                RawUrl = $"http://127.0.0.1:{stubPort}/reject-412"
            };

            var buf = new byte[10];
            var read = await testClient.ReadRangeAsync(failingRawItem, offset: 10, buf);
            Assert.Equal(10, read);
            Assert.Equal("ABCDEFGHIJ", Encoding.UTF8.GetString(buf));

            // Verify OpenRangeStreamAsync (used by CFAPI 2 MB pipeline) also recovers cleanly on HTTP 412
            using var streamTestClient = new OpenListClient(_fx.Client.BaseUri, _fx.Client.CurrentToken);
            await using (var rangeStream = await streamTestClient.OpenRangeStreamAsync(failingRawItem, offset: 10, length: 26))
            {
                var streamBuf = new byte[26];
                var got = 0;
                while (got < streamBuf.Length)
                {
                    var n = await rangeStream.Stream.ReadAsync(streamBuf.AsMemory(got));
                    if (n == 0) break;
                    got += n;
                }
                Assert.Equal(26, got);
                Assert.Equal("ABCDEFGHIJKLMNOPQRSTUVWXYZ", Encoding.UTF8.GetString(streamBuf));
            }

            // Also verify LocalMediaStreamProxy recovers cleanly on HTTP 412
            using var freshClient = new OpenListClient(_fx.Client.BaseUri, _fx.Client.CurrentToken);
            using var mediaProxy = new LocalMediaStreamProxy();
            var streamUri = mediaProxy.RegisterPlaybackUri(freshClient, failingRawItem);
            using var http = new HttpClient();
            using var req = new HttpRequestMessage(HttpMethod.Get, streamUri);
            req.Headers.Range = new System.Net.Http.Headers.RangeHeaderValue(36, 45);
            using var resp = await http.SendAsync(req);
            Assert.Equal(HttpStatusCode.PartialContent, resp.StatusCode);
            Assert.Equal("abcdefghij", await resp.Content.ReadAsStringAsync());
        }
        finally
        {
            cts.Cancel();
            stub.Stop();
            try { await stubLoop; } catch { }
        }
    }

    [Fact]
    public async Task UpdateStorageWebDavPolicy_SwitchesLiveStorageToNativeProxyAndBack()
    {
        var storages = await _fx.Client.ListStoragesAsync();
        var liveDrive = storages.First(s => s.MountPath == "/LiveDrive");
        var originalPolicy = string.IsNullOrWhiteSpace(liveDrive.WebDavPolicy) ? "302_redirect" : liveDrive.WebDavPolicy;

        try
        {
            await _fx.Client.UpdateStorageWebDavPolicyAsync(liveDrive.Id, "native_proxy", enableWebProxy: true);
            var after = (await _fx.Client.ListStoragesAsync()).First(s => s.Id == liveDrive.Id);
            Assert.Equal("native_proxy", after.WebDavPolicy);
            Assert.True(after.WebProxy);
        }
        finally
        {
            await _fx.Client.UpdateStorageWebDavPolicyAsync(liveDrive.Id, originalPolicy, enableWebProxy: liveDrive.WebProxy);
        }
    }

    private static int FindFreeGatewayPort()
    {
        using var l = new TcpListener(IPAddress.Loopback, 0);
        l.Start();
        var port = ((IPEndPoint)l.LocalEndpoint).Port;
        l.Stop();
        return port;
    }
}
