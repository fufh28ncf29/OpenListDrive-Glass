using System.Net;
using System.Text;
using System.Text.Json.Nodes;
using OpenListDrive.SDK.LanStash;
using Xunit;

namespace OpenListDrive.Core.Tests;

public sealed class LanStashDsmTests
{
    [Fact]
    public void QuickConnectResolver_DecodesDirectLanExternalAndRelayHostsWithValidation()
    {
        Assert.True(LanStashQuickConnectResolver.IsPotentialQuickConnectId("my-home-nas"));
        Assert.False(LanStashQuickConnectResolver.IsPotentialQuickConnectId("https://evil.com"));
        Assert.True(LanStashQuickConnectResolver.IsTrustedDirectHost("192-168-1-50.my-nas.direct.quickconnect.to"));
        Assert.False(LanStashQuickConnectResolver.IsTrustedDirectHost("evil.example.com"));
        Assert.True(LanStashQuickConnectResolver.IsTrustedRelayHost("mynas.cn2.quickconnect.cn"));
        Assert.False(LanStashQuickConnectResolver.IsTrustedRelayHost("mynas.evil.com"));

        var responses = JsonNode.Parse("""
            [{
              "errno": 0,
              "server": {"ds_state": "CONNECTED", "serverID": "srv-123"},
              "service": {"port": 5001, "relay_ip": "1.2.3.4", "relay_port": 443},
              "env": {"control_host": "global.quickconnect.cn", "relay_region": "cn2"},
              "smartdns": {
                "host": "wan.mynas.direct.quickconnect.cn",
                "lan": ["192-168-1-50.mynas.direct.quickconnect.cn"]
              }
            }]
            """)!.AsArray();

        var eps = LanStashQuickConnectResolver.DecodeEndpoints(responses);
        Assert.Equal(2, eps.Count);
        Assert.Equal(QuickConnectEndpointKind.Local, eps[0].Kind);
        Assert.Equal(QuickConnectEndpointKind.External, eps[1].Kind);

        var relay = LanStashQuickConnectResolver.DecodeRelayDescriptor(responses, "mynas");
        Assert.Equal("mynas.cn2.quickconnect.cn", relay.Endpoint.Host);
        Assert.Equal(QuickConnectEndpointKind.Relay, relay.Endpoint.Kind);
    }

    [Fact]
    public void LanStashDsmClient_ParsesDsm72ContainersAndStoragePoolsVolumesDisks()
    {
        var containersJson = JsonNode.Parse("""
            {
              "containers": [
                {"Id":"c1","Name":"/openlist","Image":"openlistteam/openlist:latest","State":{"Status":"running","Running":true},"Status":"Up 3 days"},
                {"Id":"c2","Name":"qbittorrent","Image":"linuxserver/qbittorrent","state":"stopped","status":"Exited"}
              ]
            }
            """)!.AsObject();
        var containers = LanStashDsmClient.ParseContainers(containersJson);
        Assert.Equal(2, containers.Count);
        Assert.Equal("openlist", containers[0].Name);
        Assert.True(containers[0].IsRunning);
        Assert.NotNull(containers[0].ImpactWarning);
        Assert.False(containers[1].IsRunning);

        var storageJson = JsonNode.Parse("""
            {
              "overview_data": {"status_level": "normal"},
              "storagePools": [{"id":"reuse_1","desc":"Pool 1","raidType":"shr_1","status":"normal","size":{"total":"8000000000000","used":"2000000000000"}}],
              "volumes": [{"id":"volume_1","status":"normal","fs_type":"btrfs","is_encrypted":true,"size":{"total":"7500000000000","used":"1800000000000"}}],
              "disks": [{"id":"sda","name":"Drive 1","model":"ST8000VN004","vendor":"Seagate","size_total":"8001563222016","temp":34,"status":"normal","smart_status":"normal","isSsd":false}]
            }
            """)!.AsObject();
        var snap = LanStashDsmClient.ParseStorageSnapshot(storageJson);
        Assert.Equal("normal", snap.OverallStatus);
        Assert.Single(snap.Pools);
        Assert.Equal("shr_1", snap.Pools[0].RaidType);
        Assert.Single(snap.Volumes);
        Assert.True(snap.Volumes[0].IsEncrypted);
        Assert.Single(snap.Disks);
        Assert.Equal(34, snap.Disks[0].TemperatureCelsius);
    }

    [Fact]
    public async Task LanStashDsmClient_EndToEndMockDsmCapabilityDiscoveryAuthFilesAndPhotos()
    {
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
                var q = ctx.Request.QueryString;
                var api = q["api"] ?? "";
                var method = q["method"] ?? "";
                if (ctx.Request.HttpMethod == "POST")
                {
                    using var sr = new StreamReader(ctx.Request.InputStream);
                    var form = await sr.ReadToEndAsync();
                    if (form.Contains("SYNO.API.Auth")) { api = "SYNO.API.Auth"; method = "login"; }
                }

                string body = api switch
                {
                    "SYNO.API.Info" => """{"success":true,"data":{"SYNO.API.Auth":{"path":"entry.cgi","minVersion":3,"maxVersion":7},"SYNO.Docker.Log":{"path":"entry.cgi","minVersion":1,"maxVersion":1,"requestFormat":"JSON"},"SYNO.Docker.Image":{"path":"entry.cgi","minVersion":1,"maxVersion":1,"requestFormat":"JSON"},"SYNO.FileStation.List":{"path":"entry.cgi","minVersion":1,"maxVersion":2,"requestFormat":"JSON"},"SYNO.Foto.Browse.Item":{"path":"entry.cgi","minVersion":1,"maxVersion":4},"SYNO.Foto.Browse.Person":{"path":"entry.cgi","minVersion":1,"maxVersion":1},"SYNO.FotoTeam.Browse.Item":{"path":"entry.cgi","minVersion":1,"maxVersion":4},"SYNO.Foto.Setting.TeamSpace":{"path":"entry.cgi","minVersion":1,"maxVersion":1}}}""",
                    "SYNO.API.Auth" => """{"success":true,"data":{"sid":"sid-ok","synotoken":"csrf-ok","did":"did-1"}}""",
                    "SYNO.Docker.Log" when q["action"] == "\"load\"" && q["offset"] == "0" => """{"success":true,"data":{"logs":[{"time":"2026-12-24 01:00:00","level":"INFO","container":"openlist","msg":"started"}]}}""",
                    "SYNO.Docker.Log" => """{"success":false,"error":{"code":114}}""",
                    "SYNO.FileStation.List" when method == "list_share" => """{"success":true,"data":{"shares":[{"path":"/homes","name":"homes","isdir":true}]}}""",
                    "SYNO.Foto.Setting.TeamSpace" => """{"success":false,"error":{"code":801}}""",
                    "SYNO.Foto.Browse.Person" => """{"success":true,"data":{"list":[{"id":7,"name":"Alice","item_count":128,"show":true,"additional":{"thumbnail":{"unit_id":701,"cache_key":"ck_p"}}}]}}""",
                    "SYNO.Foto.Browse.Item" => """{"success":true,"data":{"list":[{"id":42,"filename":"IMG_001.HEIC","type":"photo","filesize":2048,"time":1700000000,"additional":{"thumbnail":{"unit_id":42,"cache_key":"ck"},"resolution":{"width":4032,"height":3024}}}]}}""",
                    _ => """{"success":true,"data":{}}"""
                };
                var bytes = Encoding.UTF8.GetBytes(body);
                ctx.Response.StatusCode = 200;
                ctx.Response.ContentType = "application/json";
                await ctx.Response.OutputStream.WriteAsync(bytes);
                ctx.Response.Close();
            }
        });

        try
        {
            using var client = new LanStashDsmClient();
            var login = await client.ConnectAndLoginAsync($"http://127.0.0.1:{port}", null, null, "admin", "secret");
            Assert.True(login.Ok);
            Assert.Equal("csrf-ok", client.Session?.SynoToken);
            Assert.Equal("\"name\"", client.EncodeParam("SYNO.FileStation.List", "name"));

            // Verify SYNO.Docker.Log.list encodes string params as JSON (no DSM Error 114!)
            var logs = await client.FetchContainerLogsAsync(50);
            Assert.Single(logs);
            Assert.Equal("openlist", logs[0].Container);

            var shares = await client.ListFileStationAsync("");
            Assert.Single(shares);
            Assert.Equal("/homes", shares[0].Path);

            var avail = await client.ProbePhotosAvailabilityAsync();
            Assert.True(avail.PersonalAvailable);
            Assert.True(avail.SharedDisabledByServer);

            var people = await client.ListPhotoPeopleAsync(sharedSpace: false);
            Assert.Single(people);
            Assert.Equal("Alice", people[0].Name);
            Assert.Equal(128, people[0].ItemCount);

            var photos = await client.ListPhotosAsync(sharedSpace: false);
            Assert.Single(photos);
            Assert.Equal("IMG_001.HEIC", photos[0].Filename);
        }
        finally
        {
            cts.Cancel();
            listener.Stop();
            await serverTask;
        }
    }

    [Fact]
    public async Task Qbittorrent_SupportsLanNoPasswordAuthBypass()
    {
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
                var path = ctx.Request.Url?.AbsolutePath ?? "";
                string body = path switch
                {
                    "/api/v2/app/webapiVersion" => "2.11.2",
                    "/api/v2/app/version" => "v5.0.3",
                    "/api/v2/torrents/info" => """[{"hash":"abc123","name":"Ubuntu.iso","state":"uploading","progress":1.0,"dlspeed":0,"upspeed":1024,"size":4096,"ratio":2.5,"category":"linux","save_path":"/downloads"}]""",
                    "/api/v2/auth/login" => "Fails.",
                    _ => ""
                };
                ctx.Response.StatusCode = 200;
                var bytes = Encoding.UTF8.GetBytes(body);
                await ctx.Response.OutputStream.WriteAsync(bytes);
                ctx.Response.Close();
            }
        });

        try
        {
            using var nas = new OpenListDrive.SDK.NasMultiServiceClient();
            var (ok, appVer, apiVer, msg) = await nas.LoginQbittorrentAsync($"http://127.0.0.1:{port}", "", "");
            Assert.True(ok, msg);
            Assert.Equal("v5.0.3", appVer);
            Assert.Equal("2.11.2", apiVer);
            var torrents = await nas.FetchQbTorrentsAsync($"http://127.0.0.1:{port}");
            Assert.Single(torrents);
            Assert.Equal("Ubuntu.iso", torrents[0].Name);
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
