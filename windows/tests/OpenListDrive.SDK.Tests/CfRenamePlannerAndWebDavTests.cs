using OpenListDrive.CloudFiles;
using OpenListDrive.Core.Models;
using OpenListDrive.VirtualDisk;
using Xunit;

namespace OpenListDrive.SDK.Tests;

public sealed class CfRenamePlannerAndWebDavTests
{
    private const string SyncRoot = @"C:\Users\wuyul\OpenList Drive";

    [Fact]
    public void VolumeRelativeTargetInsideSyncRoot_PlansCloudMove_NeverDeletes()
    {
        // Exact regression test for the 2026-12-26 CFAPI data-loss bug:
        // Windows CFAPI passes `Rename.TargetPath` WITHOUT a drive letter (`\Users\...`),
        // which previously caused `!normTarget.Contains("C:\Users\...")` to evaluate TRUE and call RemoveAsync!
        var plan = CfRenamePlanner.Plan(
            syncRootLocalPath: SyncRoot,
            remoteRootPath: "/",
            sourceRemotePath: "/yidong/我的视频/【美剧】疑犯zhui踪1-5季",
            volumeDosName: "C:",
            rawTargetPath: @"\Users\wuyul\OpenList Drive\yidong\我的视频\电视剧\【美剧】疑犯zhui踪1-5季",
            renameFlags: CfApiNative.CF_CALLBACK_RENAME_FLAGS.IS_DIRECTORY
                | CfApiNative.CF_CALLBACK_RENAME_FLAGS.SOURCE_IN_SCOPE
                | CfApiNative.CF_CALLBACK_RENAME_FLAGS.TARGET_IN_SCOPE,
            isFullyHydratedOnDisk: false);

        Assert.Equal(CfRenameAction.MoveWithinCloud, plan.Action);
        Assert.Equal("/yidong/我的视频", plan.SourceParent);
        Assert.Equal("/yidong/我的视频/电视剧", plan.TargetParent);
        Assert.Equal("【美剧】疑犯zhui踪1-5季", plan.SourceName);
        Assert.Equal("/yidong/我的视频/电视剧/【美剧】疑犯zhui踪1-5季", plan.TargetRemotePath);
        Assert.True(plan.IsDirectory);
    }

    [Fact]
    public void SameDirectoryRenameInsideSyncRoot_PlansRenameInPlace()
    {
        var plan = CfRenamePlanner.Plan(
            syncRootLocalPath: SyncRoot,
            remoteRootPath: "/",
            sourceRemotePath: "/yidong/我的视频/旧名",
            volumeDosName: "C:",
            rawTargetPath: @"\Users\wuyul\OpenList Drive\yidong\我的视频\新名",
            renameFlags: CfApiNative.CF_CALLBACK_RENAME_FLAGS.IS_DIRECTORY
                | CfApiNative.CF_CALLBACK_RENAME_FLAGS.SOURCE_IN_SCOPE
                | CfApiNative.CF_CALLBACK_RENAME_FLAGS.TARGET_IN_SCOPE,
            isFullyHydratedOnDisk: false);

        Assert.Equal(CfRenameAction.RenameInPlace, plan.Action);
        Assert.Equal("/yidong/我的视频/新名", plan.TargetRemotePath);
        Assert.Equal("新名", plan.TargetName);
    }

    [Fact]
    public void MoveAndRenameAcrossFolders_PlansMoveAndRenameWithinCloud()
    {
        var plan = CfRenamePlanner.Plan(
            syncRootLocalPath: SyncRoot,
            remoteRootPath: "/",
            sourceRemotePath: "/yidong/我的视频/a.mkv",
            volumeDosName: "C:",
            rawTargetPath: @"\Users\wuyul\OpenList Drive\yidong\我的视频\电影\b.mkv",
            renameFlags: CfApiNative.CF_CALLBACK_RENAME_FLAGS.SOURCE_IN_SCOPE
                | CfApiNative.CF_CALLBACK_RENAME_FLAGS.TARGET_IN_SCOPE,
            isFullyHydratedOnDisk: false);

        Assert.Equal(CfRenameAction.MoveAndRenameWithinCloud, plan.Action);
        Assert.Equal("/yidong/我的视频", plan.SourceParent);
        Assert.Equal("/yidong/我的视频/电影", plan.TargetParent);
        Assert.Equal("a.mkv", plan.SourceName);
        Assert.Equal("b.mkv", plan.TargetName);
    }

    [Fact]
    public void MovingDirectoryOrUnhydratedFileOutOfSyncRoot_IsBlockedForDataSafety()
    {
        var dirOut = CfRenamePlanner.Plan(
            syncRootLocalPath: SyncRoot,
            remoteRootPath: "/",
            sourceRemotePath: "/yidong/我的视频/重要文件夹",
            volumeDosName: "C:",
            rawTargetPath: @"\Users\wuyul\Desktop\重要文件夹",
            renameFlags: CfApiNative.CF_CALLBACK_RENAME_FLAGS.IS_DIRECTORY
                | CfApiNative.CF_CALLBACK_RENAME_FLAGS.SOURCE_IN_SCOPE,
            isFullyHydratedOnDisk: false);

        Assert.Equal(CfRenameAction.BlockUnsafeMoveOut, dirOut.Action);

        var unhydratedOut = CfRenamePlanner.Plan(
            syncRootLocalPath: SyncRoot,
            remoteRootPath: "/",
            sourceRemotePath: "/yidong/我的视频/4K.mkv",
            volumeDosName: "C:",
            rawTargetPath: @"\Users\wuyul\Desktop\4K.mkv",
            renameFlags: CfApiNative.CF_CALLBACK_RENAME_FLAGS.SOURCE_IN_SCOPE,
            isFullyHydratedOnDisk: false);

        Assert.Equal(CfRenameAction.BlockUnsafeMoveOut, unhydratedOut.Action);

        var hydratedOut = CfRenamePlanner.Plan(
            syncRootLocalPath: SyncRoot,
            remoteRootPath: "/",
            sourceRemotePath: "/yidong/我的视频/doc.pdf",
            volumeDosName: "C:",
            rawTargetPath: @"\Users\wuyul\Desktop\doc.pdf",
            renameFlags: CfApiNative.CF_CALLBACK_RENAME_FLAGS.SOURCE_IN_SCOPE,
            isFullyHydratedOnDisk: true);

        Assert.Equal(CfRenameAction.DeleteMovedOutHydratedFile, hydratedOut.Action);
    }

    [Fact]
    public void MovingToRecycleBin_PlansDeleteToRecycleBin()
    {
        var plan = CfRenamePlanner.Plan(
            syncRootLocalPath: SyncRoot,
            remoteRootPath: "/",
            sourceRemotePath: "/yidong/我的视频/temp.txt",
            volumeDosName: "C:",
            rawTargetPath: @"\$Recycle.Bin\S-1-5-21-12345\$RABCDEF.txt",
            renameFlags: CfApiNative.CF_CALLBACK_RENAME_FLAGS.SOURCE_IN_SCOPE,
            isFullyHydratedOnDisk: false);

        Assert.Equal(CfRenameAction.DeleteToRecycleBin, plan.Action);
    }

    [Fact]
    public void SiteProfileWebDavEndpoint_AlwaysHasTrailingSlashForMoveAndMkcol()
    {
        var site = SiteProfile.DefaultLocal(5244);
        Assert.NotNull(site.WebDavEndpointUri);
        Assert.EndsWith("/dav/", site.WebDavEndpointUri!.AbsoluteUri);
        Assert.EndsWith("/", RcloneMountProcess.NormalizeWebDavUrl(new Uri("http://127.0.0.1:5244/dav")).AbsoluteUri);
    }
}
