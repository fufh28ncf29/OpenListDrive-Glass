using OpenListDrive.Core.Interop;
using Xunit;

namespace OpenListDrive.Core.Tests;

public sealed class SharedCoreNativeBridgeTests
{
    [Fact]
    public void SharedCoreBridge_NormalizesPathsAndDetectsQuarkProxy_Consistently()
    {
        Assert.False(string.IsNullOrWhiteSpace(SharedCoreNativeBridge.CoreVersion));
        Assert.Equal("/Quark/Photos", SharedCoreNativeBridge.NormalizePath("\\Quark\\Sub\\..\\Photos/"));
        Assert.Equal("来自_分享", SharedCoreNativeBridge.SanitizeForNtfs("来自:分享"));
        Assert.True(SharedCoreNativeBridge.RequiresWebDavNativeProxy("Quark", "302_redirect", disabled: false));
        Assert.False(SharedCoreNativeBridge.RequiresWebDavNativeProxy("Quark", "native_proxy", disabled: false));
        Assert.True(SharedCoreNativeBridge.ShouldIgnore("folder/.DS_Store"));
        Assert.False(SharedCoreNativeBridge.ShouldIgnore("movies/sample.mkv"));
        Assert.True(SharedCoreNativeBridge.IsAudioFileName("01. Symphony.flac"));
        Assert.False(SharedCoreNativeBridge.IsAudioFileName("poster.jpg"));

        var lrc = SharedCoreNativeBridge.ParseLrc("[offset:500]\n[00:10.00][00:30.50]Chorus\n[00:10.00]副歌");
        Assert.Equal(2, lrc.Count);
        Assert.Equal(9500, lrc[0].TimeMs);
        Assert.Equal("Chorus", lrc[0].Text);
        Assert.Equal("副歌", lrc[0].Translation);
        Assert.Equal(0, SharedCoreNativeBridge.FindActiveLrcLineIndex(lrc, 12000));
        Assert.Equal(1, SharedCoreNativeBridge.FindActiveLrcLineIndex(lrc, 31000));

        var rows = SharedCoreNativeBridge.ComputeJustifiedRows([0.67, 0.67, 0.67, 0.67, 1.77, 1.77, 0.75], 900, 200);
        Assert.True(rows.Count >= 2);
        Assert.True(rows[0].Widths.Length >= 4);

        if (SharedCoreNativeBridge.IsNativeLibraryLoaded)
        {
            Assert.Equal("1.0.0-glass", SharedCoreNativeBridge.CoreVersion);
            var json = SharedCoreNativeBridge.ComputeRclonePlanJson(
                presetCode: 0,
                totalRamBytes: 32L * 1024 * 1024 * 1024,
                cacheFreeBytes: 500L * 1024 * 1024 * 1024,
                cpuCount: 12);
            Assert.NotNull(json);
            Assert.Contains("\"vfsReadAheadMB\":256", json!);
        }
    }
}
