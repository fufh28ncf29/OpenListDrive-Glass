using OpenListDrive.Core.Paths;

namespace OpenListDrive.CloudFiles;

public enum CfRenameAction
{
    NoOp,
    RenameInPlace,
    MoveWithinCloud,
    MoveAndRenameWithinCloud,
    DeleteToRecycleBin,
    DeleteMovedOutHydratedFile,
    BlockUnsafeMoveOut
}

public sealed record CfRenamePlan(
    CfRenameAction Action,
    string FullTargetLocalPath,
    string SourceRemotePath,
    string TargetRemotePath,
    string SourceParent,
    string TargetParent,
    string SourceName,
    string TargetName,
    bool IsDirectory,
    string? BlockReason = null);

/// <summary>
/// Pure, deterministic planner for Windows Cloud Filter API `NOTIFY_RENAME` callbacks.
/// Crucially handles Windows CFAPI's volume-relative `Rename.TargetPath` (which starts with `\`
/// WITHOUT a drive letter like `C:`), preventing in-root moves/renames from EVER being mistaken
/// for out-of-scope deletions!
/// </summary>
public static class CfRenamePlanner
{
    public static string ResolveFullTargetPath(string? volumeDosName, string? rawTargetPath)
    {
        if (string.IsNullOrWhiteSpace(rawTargetPath))
            return "";

        var target = rawTargetPath.Trim();

        // Strip Win32 device namespace prefixes if ever supplied by kernel filter
        if (target.StartsWith(@"\\?\", StringComparison.Ordinal) || target.StartsWith(@"\??\", StringComparison.Ordinal))
            target = target[4..];

        // Standard Windows CFAPI TargetPath is volume-relative (e.g. `\Users\alice\OpenList Drive\yidong\...`)
        if (target.StartsWith('\\') && !target.StartsWith(@"\\", StringComparison.Ordinal))
        {
            var dos = (volumeDosName ?? "").Trim().TrimEnd('\\');
            if (!string.IsNullOrEmpty(dos))
                target = dos + target;
        }

        try
        {
            return Path.GetFullPath(target).TrimEnd('\\');
        }
        catch
        {
            return target.TrimEnd('\\');
        }
    }

    public static CfRenamePlan Plan(
        string syncRootLocalPath,
        string remoteRootPath,
        string sourceRemotePath,
        string? volumeDosName,
        string? rawTargetPath,
        CfApiNative.CF_CALLBACK_RENAME_FLAGS renameFlags,
        bool isFullyHydratedOnDisk)
    {
        var normSourceRemote = OpenListPath.Normalize(sourceRemotePath);
        var srcParent = OpenListPath.Parent(normSourceRemote);
        var srcName = OpenListPath.Basename(normSourceRemote);
        var isDirectory = renameFlags.HasFlag(CfApiNative.CF_CALLBACK_RENAME_FLAGS.IS_DIRECTORY);

        var rootFull = Path.GetFullPath(syncRootLocalPath).TrimEnd('\\');
        var targetFull = ResolveFullTargetPath(volumeDosName, rawTargetPath);

        if (string.IsNullOrEmpty(targetFull) || normSourceRemote == "/")
        {
            return new CfRenamePlan(
                CfRenameAction.NoOp,
                targetFull,
                normSourceRemote,
                normSourceRemote,
                srcParent,
                srcParent,
                srcName,
                srcName,
                isDirectory);
        }

        var isRecycleBin = targetFull.Contains(@"\$Recycle.Bin\", StringComparison.OrdinalIgnoreCase)
            || targetFull.EndsWith(@"\$Recycle.Bin", StringComparison.OrdinalIgnoreCase);

        if (isRecycleBin)
        {
            return new CfRenamePlan(
                CfRenameAction.DeleteToRecycleBin,
                targetFull,
                normSourceRemote,
                "",
                srcParent,
                "",
                srcName,
                "",
                isDirectory);
        }

        var pathInsideSyncRoot = targetFull.Equals(rootFull, StringComparison.OrdinalIgnoreCase)
            || targetFull.StartsWith(rootFull + @"\", StringComparison.OrdinalIgnoreCase);

        // Trust BOTH Windows kernel flag TARGET_IN_SCOPE AND resolved full-path prefix check!
        var targetInScope = pathInsideSyncRoot || renameFlags.HasFlag(CfApiNative.CF_CALLBACK_RENAME_FLAGS.TARGET_IN_SCOPE);

        if (targetInScope && pathInsideSyncRoot)
        {
            var rel = targetFull.Length > rootFull.Length
                ? targetFull[rootFull.Length..].TrimStart('\\').Replace('\\', '/')
                : "";
            var targetRemote = OpenListPath.Join(remoteRootPath, rel);
            var dstParent = OpenListPath.Parent(targetRemote);
            var dstName = OpenListPath.Basename(targetRemote);

            if (string.Equals(normSourceRemote, targetRemote, StringComparison.Ordinal))
            {
                return new CfRenamePlan(
                    CfRenameAction.NoOp,
                    targetFull,
                    normSourceRemote,
                    targetRemote,
                    srcParent,
                    dstParent,
                    srcName,
                    dstName,
                    isDirectory);
            }

            if (string.Equals(srcParent, dstParent, StringComparison.Ordinal))
            {
                return new CfRenamePlan(
                    CfRenameAction.RenameInPlace,
                    targetFull,
                    normSourceRemote,
                    targetRemote,
                    srcParent,
                    dstParent,
                    srcName,
                    dstName,
                    isDirectory);
            }

            var action = string.Equals(srcName, dstName, StringComparison.Ordinal)
                ? CfRenameAction.MoveWithinCloud
                : CfRenameAction.MoveAndRenameWithinCloud;

            return new CfRenamePlan(
                action,
                targetFull,
                normSourceRemote,
                targetRemote,
                srcParent,
                dstParent,
                srcName,
                dstName,
                isDirectory);
        }

        // Target is genuinely OUTSIDE the sync root (e.g. user dragged item out to Desktop or another folder).
        // DATA SAFETY RULE: NEVER delete cloud directories or unhydrated cloud-only placeholders on out-of-scope move!
        // Rejecting the move with ACCESS_DENIED prevents permanent cloud data loss and lets the user Copy safely instead.
        if (isDirectory || !isFullyHydratedOnDisk)
        {
            return new CfRenamePlan(
                CfRenameAction.BlockUnsafeMoveOut,
                targetFull,
                normSourceRemote,
                "",
                srcParent,
                "",
                srcName,
                "",
                isDirectory,
                isDirectory
                    ? "为防止未下载的云端目录丢失，禁止直接剪切移出同步根目录；请改用复制或客户端内下载。"
                    : "该文件尚未完整下载到本地，已拦截移出同步根目录以保护云端数据；请先复制或下载。");
        }

        return new CfRenamePlan(
            CfRenameAction.DeleteMovedOutHydratedFile,
            targetFull,
            normSourceRemote,
            "",
            srcParent,
            "",
            srcName,
            "",
            isDirectory);
    }
}
