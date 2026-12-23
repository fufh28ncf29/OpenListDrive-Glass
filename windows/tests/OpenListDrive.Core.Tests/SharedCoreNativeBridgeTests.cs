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
