namespace OpenListDrive.Core.Paths;

public sealed record PathValidationResult(bool Valid, string? Reason = null);

/// <summary>
/// Windows NTFS filename, long-path (\\?\), reserved device name, case-collision, and
/// mutual-exclusion validator preventing overlap between CFAPI Sync Roots, WinFsp Virtual Drives,
/// and Standalone Folder Sync tasks.
/// </summary>
public static class WindowsNtfsPathGuard
{
    private static readonly HashSet<string> ReservedDeviceNames = new(StringComparer.OrdinalIgnoreCase)
    {
        "CON", "PRN", "AUX", "NUL",
        "COM1", "COM2", "COM3", "COM4", "COM5", "COM6", "COM7", "COM8", "COM9",
        "LPT1", "LPT2", "LPT3", "LPT4", "LPT5", "LPT6", "LPT7", "LPT8", "LPT9"
    };

    private static readonly char[] IllegalNtfsChars = ['<', '>', ':', '"', '/', '\\', '|', '?', '*'];

    /// <summary>
    /// Checks whether a single file/directory name is valid on NTFS.
    /// </summary>
    public static PathValidationResult ValidateNtfsSegment(string segment)
    {
        if (string.IsNullOrWhiteSpace(segment))
            return new(false, "文件名不能为空");

        if (segment.EndsWith(' ') || segment.EndsWith('.'))
            return new(false, $"NTFS 不允许文件名以空格或句点结尾：{segment}");

        foreach (var ch in segment)
        {
            if (ch < 32 || IllegalNtfsChars.Contains(ch))
                return new(false, $"NTFS 不允许包含非法字符 '{ch}'：{segment}");
        }

        var stem = segment.Contains('.') ? segment[..segment.IndexOf('.')] : segment;
        if (ReservedDeviceNames.Contains(stem))
            return new(false, $"文件名命中 Windows 保留设备名：{segment}");

        return new(true);
    }

    /// <summary>
    /// Sanitizes an OpenList filename into a safe Windows NTFS segment when needed.
    /// </summary>
    public static string SanitizeForNtfs(string name)
    {
        var chars = name.Select(c => (c < 32 || IllegalNtfsChars.Contains(c)) ? '_' : c).ToArray();
        var cleaned = new string(chars).TrimEnd(' ', '.');
        if (string.IsNullOrEmpty(cleaned))
            cleaned = "_unnamed_";

        var stem = cleaned.Contains('.') ? cleaned[..cleaned.IndexOf('.')] : cleaned;
        if (ReservedDeviceNames.Contains(stem))
            cleaned = "_" + cleaned;

        return cleaned;
    }

    /// <summary>
    /// Converts paths exceeding 240 characters into Windows extended-length \\?\ form so deep trees never fail MAX_PATH.
    /// </summary>
    public static string ToExtendedPath(string path)
    {
        if (string.IsNullOrEmpty(path)) return path;
        if (!OperatingSystem.IsWindows()) return path;
        if (path.StartsWith(@"\\?\", StringComparison.Ordinal)) return path;

        var full = Path.GetFullPath(path);
        if (full.Length < 240) return full;

        if (full.StartsWith(@"\\", StringComparison.Ordinal))
            return @"\\?\UNC\" + full[2..];

        return @"\\?\" + full;
    }

    /// <summary>
    /// Detects NTFS case-insensitive filename collisions in a remote directory listing
    /// (e.g. `Readme.md` vs `README.md` from Linux/S3/GoogleDrive).
    /// </summary>
    public static IReadOnlyList<(string FirstPath, string SecondPath)> FindCaseCollisions(IEnumerable<string> remoteNames)
    {
        var seen = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
        var collisions = new List<(string, string)>();
        foreach (var name in remoteNames)
        {
            if (seen.TryGetValue(name, out var existing) && !string.Equals(existing, name, StringComparison.Ordinal))
            {
                collisions.Add((existing, name));
            }
            else
            {
                seen[name] = name;
            }
        }
        return collisions;
    }

    /// <summary>
    /// Enforces strict mutual exclusion between:
    /// - Standalone Folder Sync tasks
    /// - Cloud Files API (CFAPI) Sync Roots
    /// - WinFsp Virtual Disk drive roots (e.g. O:\, P:\)
    /// - System directories (Windows, Program Files)
    /// </summary>
    public static PathValidationResult ValidateLocalSyncDirectory(
        string candidatePath,
        IEnumerable<string>? existingSyncTaskPaths = null,
        IEnumerable<string>? cloudSyncRootPaths = null,
        IEnumerable<char>? mountedVirtualDriveLetters = null)
    {
        if (string.IsNullOrWhiteSpace(candidatePath))
            return new(false, "本地同步目录路径不能为空");

        string normalized;
        try
        {
            normalized = NormalizeLocalDir(candidatePath);
        }
        catch (Exception ex)
        {
            return new(false, $"路径格式无效：{ex.Message}");
        }

        // Prevent syncing root of a mounted WinFsp virtual drive!
        if (mountedVirtualDriveLetters is not null && normalized.Length >= 2 && normalized[1] == ':')
        {
            var driveChar = char.ToUpperInvariant(normalized[0]);
            if (mountedVirtualDriveLetters.Any(d => char.ToUpperInvariant(d) == driveChar))
            {
                return new(false, $"禁止对已挂载的 OpenList 虚拟磁盘 ({driveChar}:\\) 创建本地同步任务，防止循环同步与死锁");
            }
        }

        // Prevent syncing OS critical folders
        var winDir = Environment.GetFolderPath(Environment.SpecialFolder.Windows);
        if (!string.IsNullOrEmpty(winDir) && PathsOverlap(normalized, NormalizeLocalDir(winDir)))
            return new(false, "禁止同步 Windows 系统目录");

        if (cloudSyncRootPaths is not null)
        {
            foreach (var cfRoot in cloudSyncRootPaths)
            {
                if (!string.IsNullOrWhiteSpace(cfRoot) && PathsOverlap(normalized, NormalizeLocalDir(cfRoot)))
                {
                    return new(false, $"该目录与 Cloud Files API 云盘根目录 ({cfRoot}) 重叠，禁止重复运行两套同步引擎");
                }
            }
        }

        if (existingSyncTaskPaths is not null)
        {
            foreach (var existing in existingSyncTaskPaths)
            {
                if (!string.IsNullOrWhiteSpace(existing) && PathsOverlap(normalized, NormalizeLocalDir(existing)))
                {
                    return new(false, $"该目录与已有同步任务 ({existing}) 存在嵌套或重叠");
                }
            }
        }

        return new(true);
    }

    public static bool PathsOverlap(string a, string b)
    {
        var na = NormalizeLocalDir(a);
        var nb = NormalizeLocalDir(b);
        var cmp = StringComparison.OrdinalIgnoreCase;
        return string.Equals(na, nb, cmp)
            || na.StartsWith(nb + Path.DirectorySeparatorChar, cmp)
            || nb.StartsWith(na + Path.DirectorySeparatorChar, cmp);
    }

    public static string NormalizeLocalDir(string path)
    {
        var full = Path.GetFullPath(path.Trim());
        if (full.Length > 3 && (full.EndsWith('\\') || full.EndsWith('/')))
            full = full.TrimEnd('\\', '/');
        return full;
    }
}
