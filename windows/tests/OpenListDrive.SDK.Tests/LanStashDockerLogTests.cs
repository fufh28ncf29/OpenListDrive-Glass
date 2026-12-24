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
}
