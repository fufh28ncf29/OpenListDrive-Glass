using System.Text.Json.Nodes;
using OpenListDrive.SDK.LanStash;
using Xunit;

namespace OpenListDrive.SDK.Tests;

public sealed class LanStashDockerLogTests
{
    [Fact]
    public void ParseDockerLogs_ReadsSynologyEventFieldAndContainerStdout()
    {
        // Real SYNO.Docker.Log payload uses "event" (as in upstream LanStash ContainerRepository.kt)
        var dsmActivityJson = JsonNode.Parse("""
        {
          "logs": [
            { "time": "2026-12-24 22:30:01", "level": "info", "user": "admin", "event": "Container qbittorrent started successfully." },
            { "time": "2026-12-24 22:29:50", "level": "warning", "container": "openlist", "msg": "Restart requested" }
          ]
        }
        """)!.AsObject();

        var activity = LanStashDsmClient.ParseDockerLogs(dsmActivityJson);
        Assert.Equal(2, activity.Count);
        Assert.Equal("Container qbittorrent started successfully.", activity[0].Message);
        Assert.Equal("2026-12-24 22:30:01", activity[0].Time);
        Assert.Equal("admin", activity[0].Container);
        Assert.Equal("Restart requested", activity[1].Message);

        // Real SYNO.Docker.Container.Log stdout/stderr payload
        var stdoutJson = JsonNode.Parse("""
        {
          "logs": [
            { "created": "2026-12-24T22:30:05Z", "stream": "stdout", "text": "Server listening on :5244" }
          ]
        }
        """)!.AsObject();

        var stdout = LanStashDsmClient.ParseDockerLogs(stdoutJson, fallbackContainer: "openlist");
        Assert.Single(stdout);
        Assert.Equal("openlist", stdout[0].Container);
        Assert.Equal("Server listening on :5244", stdout[0].Message);
    }

    [Fact]
    public void PreservesConsoleAndMapsLanStashActivityAliases()
    {
        var json = JsonNode.Parse("""
            {"logs":[{"event":{}},{"event":"","message":"backup", "priority":2, "user_name":"alex", "time":1710000000},
            {"text":"ready","stream":"stdout"}]}
            """)!.AsObject();
        var rows = LanStashDsmClient.ParseDockerLogs(json, "db");
        Assert.Equal(2, rows.Count);
        Assert.Equal(new DsmDockerLogEntry("1710000000", "ERROR", "alex", "backup"), rows[0]);
        Assert.Equal(new DsmDockerLogEntry("", "stdout", "db", "ready"), rows[1]);
    }

    [Fact]
    public void ParseContainerDetail_ExtractsPortsMountsAndRedactedEnvKeys()
    {
        var json = JsonNode.Parse("""
        {
          "status": "running",
          "profile": {
            "name": "openlist",
            "image": "openlistteam/openlist:latest",
            "network": [{ "name": "bridge" }],
            "enable_restart_policy": true,
            "memory_limit": 536870912,
            "cpu_priority": 50,
            "port_bindings": [{ "host_port": 5244, "container_port": 5244, "type": "tcp" }],
            "volume_bindings": [{ "host_volume_file": "/docker/openlist", "mount_point": "/opt/openlist/data", "type": "rw" }],
            "env_variables": [{ "key": "TZ", "value": "Asia/Shanghai" }, { "key": "SECRET_TOKEN", "value": "do-not-leak" }]
          }
        }
        """)!.AsObject();

        var det = LanStashDsmClient.ParseContainerDetail(json, "openlist");
        Assert.Equal("openlist", det.Name);
        Assert.Equal("openlistteam/openlist:latest", det.Image);
        Assert.Equal("always", det.RestartPolicy);
        Assert.Equal(512, det.MemoryLimitMb);
        Assert.Single(det.PortMappings);
        Assert.Contains("5244 -> 5244/tcp", det.PortMappings[0]);
        Assert.Single(det.VolumeMounts);
        Assert.Contains("/docker/openlist -> /opt/openlist/data (rw)", det.VolumeMounts[0]);
        Assert.Equal(new[] { "TZ", "SECRET_TOKEN" }, det.EnvKeys);
    }

    [Fact]
    public void IsPrivateLanOrLocalHost_AllowsPrivateNetworksAndRejectsPublicInternet()
    {
        Assert.True(LanStashDsmClient.IsPrivateLanOrLocalHost("192.168.0.2"));
        Assert.True(LanStashDsmClient.IsPrivateLanOrLocalHost("10.0.0.5"));
        Assert.True(LanStashDsmClient.IsPrivateLanOrLocalHost("172.16.10.2"));
        Assert.True(LanStashDsmClient.IsPrivateLanOrLocalHost("100.88.12.34")); // Tailscale CGNAT
        Assert.True(LanStashDsmClient.IsPrivateLanOrLocalHost("nas.local"));
        Assert.True(LanStashDsmClient.IsPrivateLanOrLocalHost("localhost"));
        Assert.False(LanStashDsmClient.IsPrivateLanOrLocalHost("8.8.8.8"));
        Assert.False(LanStashDsmClient.IsPrivateLanOrLocalHost("1.1.1.1"));
        Assert.False(LanStashDsmClient.IsPrivateLanOrLocalHost("example.com"));
    }
}
