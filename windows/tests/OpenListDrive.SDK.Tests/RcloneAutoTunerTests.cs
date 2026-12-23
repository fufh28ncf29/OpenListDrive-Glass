using OpenListDrive.Core.Models;
using OpenListDrive.VirtualDisk;
using Xunit;

namespace OpenListDrive.SDK.Tests;

public sealed class RcloneAutoTunerTests
{
    [Fact]
    public void ComputePlan_AdaptsToRamAndFreeDisk_AcrossPresets()
    {
        var lowHw = new RcloneHardwareProfile(
            TotalRamBytes: 8L * 1024 * 1024 * 1024,
            CacheDriveFreeBytes: 20L * 1024 * 1024 * 1024,
            CpuCount: 4);

        var highHw = new RcloneHardwareProfile(
            TotalRamBytes: 32L * 1024 * 1024 * 1024,
            CacheDriveFreeBytes: 500L * 1024 * 1024 * 1024,
            CpuCount: 16);

        var cfgStream = new VirtualDriveMountConfig { DriveLetter = 'O', RclonePreset = RcloneMountPreset.Streaming };
        var lowStream = RcloneAutoTuner.ComputePlan(cfgStream, lowHw);
        var highStream = RcloneAutoTuner.ComputePlan(cfgStream, highHw);

        Assert.Equal("full", lowStream.VfsCacheMode);
        Assert.Equal(64, lowStream.VfsReadAheadMB);
        Assert.Equal(16, lowStream.BufferSizeMB);
        Assert.Equal(4096, lowStream.VfsCacheMaxSizeMB); // 20% of 20 GB = 4 GB

        Assert.Equal(256, highStream.VfsReadAheadMB);
        Assert.Equal(64, highStream.BufferSizeMB);
        Assert.Equal(20480, highStream.VfsCacheMaxSizeMB); // capped at 20 GB for Streaming preset

        var cfgLight = new VirtualDriveMountConfig { DriveLetter = 'P', RclonePreset = RcloneMountPreset.LightCache };
        var lightPlan = RcloneAutoTuner.ComputePlan(cfgLight, highHw);
        Assert.Equal("writes", lightPlan.VfsCacheMode);
        Assert.Equal(5120, lightPlan.VfsCacheMaxSizeMB);

        var cfgHigh = new VirtualDriveMountConfig { DriveLetter = 'Q', RclonePreset = RcloneMountPreset.HighThroughput };
        var highPlan = RcloneAutoTuner.ComputePlan(cfgHigh, highHw);
        Assert.Equal("full", highPlan.VfsCacheMode);
        Assert.Equal(512, highPlan.VfsReadAheadMB);
        Assert.Equal(6, highPlan.MultiThreadStreams);
        Assert.Equal(51200, highPlan.VfsCacheMaxSizeMB);
    }

    [Fact]
    public void BuildWindowsMountArguments_NeverContainsCredentialsAndIncludesCoreFlags()
    {
        var cfg = new VirtualDriveMountConfig
        {
            DriveLetter = 'x',
            VolumeLabel = "OpenList: Test/Drive",
            RemoteRootPath = "/Quark/Videos",
            ReadOnly = true,
            UseNetworkMode = true,
            RclonePreset = RcloneMountPreset.Streaming
        };
        var hw = new RcloneHardwareProfile(16L * 1024 * 1024 * 1024, 100L * 1024 * 1024 * 1024, 8);
        var plan = RcloneAutoTuner.ComputePlan(cfg, hw);
        var args = RcloneAutoTuner.BuildWindowsMountArguments(cfg, plan, @"C:\cache", @"C:\logs\mount.log", 55721);

        Assert.Equal("mount", args[0]);
        Assert.Equal("openlist:Quark/Videos", args[1]);
        Assert.Equal("X:", args[2]);
        Assert.Contains("--config", args);
        Assert.Contains("NUL", args);
        Assert.Contains("--network-mode", args);
        Assert.Contains("--read-only", args);
        Assert.Contains("--rc", args);
        Assert.Contains("127.0.0.1:55721", args);
        // Zero credentials leaked into argv
        Assert.DoesNotContain("--rc-pass", args);
        Assert.DoesNotContain("--rc-user", args);
        Assert.Equal("OpenList TestDrive", RcloneAutoTuner.SanitizeVolumeName(cfg.VolumeLabel));
    }

    [Fact]
    public void StorageMountInfo_FlagsQuarkUcBaidu115WhenNotNativeProxy()
    {
        var quark302 = new StorageMountInfo(1, "/Quark", "Quark", "work", WebDavPolicy: "302_redirect");
        var quarkProxy = new StorageMountInfo(2, "/Quark2", "Quark", "work", WebDavPolicy: "native_proxy");
        var quarkDisabled = new StorageMountInfo(3, "/QuarkOff", "Quark", "disabled", Disabled: true, WebDavPolicy: "302_redirect");
        var baidu302 = new StorageMountInfo(4, "/Baidu", "BaiduNetdisk", "work", WebDavPolicy: "302_redirect");
        var local302 = new StorageMountInfo(5, "/Local", "Local", "work", WebDavPolicy: "302_redirect");

        Assert.True(quark302.RequiresWebDavNativeProxy);
        Assert.False(quarkProxy.RequiresWebDavNativeProxy);
        Assert.False(quarkDisabled.RequiresWebDavNativeProxy);
        Assert.True(baidu302.RequiresWebDavNativeProxy);
        Assert.False(local302.RequiresWebDavNativeProxy);
    }

    [Fact]
    public void RelaxedJsonOpts_PreservesPlusTimezoneOffsetWithoutUnicodeEscaping()
    {
        var raw = "{\"id\":1,\"modified\":\"2026-12-18T02:34:19.2633476+08:00\",\"webdav_policy\":\"302_redirect\"}";
        var obj = System.Text.Json.Nodes.JsonNode.Parse(raw)!.AsObject();
        obj["webdav_policy"] = "native_proxy";
        var serialized = obj.ToJsonString(OpenListClient.RelaxedJsonOpts);

        Assert.Contains("+08:00", serialized);
        Assert.DoesNotContain("\\u002B", serialized, StringComparison.OrdinalIgnoreCase);
        Assert.Contains("\"native_proxy\"", serialized);
    }
}
