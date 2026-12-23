using System.Text;
using OpenListDrive.Core.Models;
using OpenListDrive.Core.Paths;

namespace OpenListDrive.VirtualDisk;

public sealed record RcloneHardwareProfile(
    long TotalRamBytes,
    long CacheDriveFreeBytes,
    int CpuCount)
{
    public static RcloneHardwareProfile Detect(string cacheDir)
    {
        long totalRam = 16L * 1024 * 1024 * 1024;
        try
        {
            var mem = GC.GetGCMemoryInfo().TotalAvailableMemoryBytes;
            if (mem > 512L * 1024 * 1024)
                totalRam = mem;
        }
        catch { }

        long freeDisk = 50L * 1024 * 1024 * 1024;
        try
        {
            var root = Path.GetPathRoot(Path.GetFullPath(cacheDir));
            if (!string.IsNullOrEmpty(root))
            {
                var di = new DriveInfo(root);
                if (di.IsReady)
                    freeDisk = di.AvailableFreeSpace;
            }
        }
        catch { }

        return new RcloneHardwareProfile(totalRam, freeDisk, Math.Max(2, Environment.ProcessorCount));
    }
}

public sealed record RcloneTunedPlan(
    RcloneMountPreset Preset,
    string VfsCacheMode,
    long VfsCacheMaxSizeMB,
    int VfsReadChunkSizeMB,
    int VfsReadChunkSizeLimitMB,
    int VfsReadAheadMB,
    int BufferSizeMB,
    int MultiThreadStreams,
    int MultiThreadCutoffMB,
    int Transfers,
    string DirCacheTime,
    string AttrTimeout,
    string VfsWriteBack,
    bool NetworkMode,
    string SummaryLine);

/// <summary>
/// Hardware-aware auto-tuner for rclone VFS mount parameters.
/// Inspects host RAM, cache volume free space, and selected preset to produce
/// optimal chunking, read-ahead, buffer, and concurrency settings with zero manual tuning.
/// </summary>
public static class RcloneAutoTuner
{
    public const string RemoteName = "openlist";

    public static RcloneTunedPlan ComputePlan(VirtualDriveMountConfig config, RcloneHardwareProfile hw)
    {
        var ramGb = hw.TotalRamBytes / (1024.0 * 1024.0 * 1024.0);
        var freeDiskMB = Math.Max(0L, hw.CacheDriveFreeBytes / (1024L * 1024L));
        var safeDiskCapMB = Math.Max(2048L, (long)(freeDiskMB * 0.20));

        string cacheMode;
        long presetDiskCapMB;
        int chunkMB;
        int chunkLimitMB;
        int readAheadMB;
        int bufferMB;
        int multiThreadStreams;
        int multiThreadCutoffMB;
        int transfers;
        string dirCacheTime;

        switch (config.RclonePreset)
        {
            case RcloneMountPreset.LightCache:
                cacheMode = "writes";
                presetDiskCapMB = 5120; // 5 GB
                chunkMB = 16;
                chunkLimitMB = 256;
                readAheadMB = ramGb <= 8 ? 32 : (ramGb <= 16 ? 64 : 128);
                bufferMB = ramGb <= 8 ? 16 : 32;
                multiThreadStreams = 2;
                multiThreadCutoffMB = 128;
                transfers = 2;
                dirCacheTime = "24h";
                break;

            case RcloneMountPreset.HighThroughput:
                cacheMode = "full";
                presetDiskCapMB = 51200; // 50 GB
                chunkMB = 32;
                chunkLimitMB = 1024;
                readAheadMB = ramGb <= 8 ? 128 : (ramGb <= 16 ? 256 : 512);
                bufferMB = ramGb <= 8 ? 32 : 64;
                multiThreadStreams = ramGb > 16 && hw.CpuCount >= 8 ? 6 : 4;
                multiThreadCutoffMB = 32;
                transfers = 6;
                dirCacheTime = "72h";
                break;

            case RcloneMountPreset.Streaming:
            default:
                cacheMode = "full";
                presetDiskCapMB = 20480; // 20 GB
                chunkMB = 16;
                chunkLimitMB = 512;
                readAheadMB = ramGb <= 8 ? 64 : (ramGb <= 16 ? 128 : 256);
                bufferMB = ramGb <= 8 ? 16 : (ramGb <= 16 ? 32 : 64);
                multiThreadStreams = ramGb <= 8 ? 2 : 4;
                multiThreadCutoffMB = 64;
                transfers = 4;
                dirCacheTime = "72h";
                break;
        }

        if (!config.EnableWriteCache && cacheMode == "writes")
            cacheMode = "minimal";

        var maxCacheMB = Math.Min(presetDiskCapMB, safeDiskCapMB);
        // Honor explicit non-default user cache limit when set below hardware cap
        if (config.MaxCacheMegabytes >= 512 && config.MaxCacheMegabytes != 4096)
            maxCacheMB = Math.Min(config.MaxCacheMegabytes, safeDiskCapMB);
        maxCacheMB = Math.Max(1024L, maxCacheMB);

        var presetLabel = config.RclonePreset switch
        {
            RcloneMountPreset.LightCache => "轻量省空间",
            RcloneMountPreset.HighThroughput => "高速大文件",
            _ => "影音流畅"
        };
        var cacheGb = maxCacheMB / 1024.0;
        var summary = $"{presetLabel} · cache={cacheMode}({cacheGb:0.#}G) · chunk={chunkMB}M→{chunkLimitMB}M · ahead={readAheadMB}M · {multiThreadStreams}线程";

        return new RcloneTunedPlan(
            Preset: config.RclonePreset,
            VfsCacheMode: cacheMode,
            VfsCacheMaxSizeMB: maxCacheMB,
            VfsReadChunkSizeMB: chunkMB,
            VfsReadChunkSizeLimitMB: chunkLimitMB,
            VfsReadAheadMB: readAheadMB,
            BufferSizeMB: bufferMB,
            MultiThreadStreams: multiThreadStreams,
            MultiThreadCutoffMB: multiThreadCutoffMB,
            Transfers: transfers,
            DirCacheTime: dirCacheTime,
            AttrTimeout: "30s",
            VfsWriteBack: "5s",
            NetworkMode: config.UseNetworkMode,
            SummaryLine: summary);
    }

    public static string BuildRemoteSpec(string remoteRootPath)
    {
        var norm = OpenListPath.Normalize(remoteRootPath);
        if (norm == "/")
            return $"{RemoteName}:";
        return $"{RemoteName}:{norm.TrimStart('/')}";
    }

    public static string SanitizeVolumeName(string? label)
    {
        if (string.IsNullOrWhiteSpace(label))
            return "OpenList Drive";
        var sb = new StringBuilder(32);
        foreach (var ch in label.Trim())
        {
            if (ch is '<' or '>' or ':' or '"' or '/' or '\\' or '|' or '?' or '*' || char.IsControl(ch))
                continue;
            sb.Append(ch);
            if (sb.Length >= 32) break;
        }
        var cleaned = sb.ToString().Trim();
        return string.IsNullOrEmpty(cleaned) ? "OpenList Drive" : cleaned;
    }

    /// <summary>
    /// Builds the full `rclone mount` argument vector (zero secrets in argv — WebDAV &amp; RC credentials
    /// are passed strictly through process environment variables).
    /// </summary>
    public static IReadOnlyList<string> BuildWindowsMountArguments(
        VirtualDriveMountConfig config,
        RcloneTunedPlan plan,
        string cacheDir,
        string logFilePath,
        int rcPort)
    {
        var letter = char.ToUpperInvariant(config.DriveLetter);
        var args = new List<string>
        {
            "mount",
            BuildRemoteSpec(config.RemoteRootPath),
            $"{letter}:",
            "--config", "NUL",
            "--volname", SanitizeVolumeName(config.VolumeLabel),
            "--cache-dir", cacheDir,
            "--vfs-cache-mode", plan.VfsCacheMode,
            "--vfs-cache-max-size", $"{plan.VfsCacheMaxSizeMB}M",
            "--vfs-cache-max-age", "24h",
            "--vfs-cache-poll-interval", "1m",
            "--vfs-read-chunk-size", $"{plan.VfsReadChunkSizeMB}M",
            "--vfs-read-chunk-size-limit", $"{plan.VfsReadChunkSizeLimitMB}M",
            "--vfs-read-ahead", $"{plan.VfsReadAheadMB}M",
            "--buffer-size", $"{plan.BufferSizeMB}M",
            "--multi-thread-streams", plan.MultiThreadStreams.ToString(),
            "--multi-thread-cutoff", $"{plan.MultiThreadCutoffMB}M",
            "--transfers", plan.Transfers.ToString(),
            "--dir-cache-time", plan.DirCacheTime,
            "--attr-timeout", plan.AttrTimeout,
            "--vfs-write-back", plan.VfsWriteBack,
            "--vfs-read-wait", "10ms",
            "--no-modtime",
            "--no-console",
            "--rc",
            "--rc-addr", $"127.0.0.1:{rcPort}",
            "--log-level", "INFO",
            "--log-file", logFilePath
        };

        if (plan.NetworkMode)
            args.Add("--network-mode");

        if (config.ReadOnly)
            args.Add("--read-only");

        return args;
    }
}
