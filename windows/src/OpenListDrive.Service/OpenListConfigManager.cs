namespace OpenListDrive.Service;

public sealed record DatabaseBackupInfo(string FolderPath, string FolderName, string Reason, long SizeBytes, DateTimeOffset CreatedAt);

/// <summary>
/// Creates and restores consistent snapshots of the local OpenList `data/` directory (`data.db`, `config.json`).
/// </summary>
public sealed class OpenListConfigManager
{
    private readonly string _dataDir;
    private readonly string _backupsDir;

    public OpenListConfigManager(string dataDir, string backupsDir)
    {
        _dataDir = dataDir;
        _backupsDir = backupsDir;
        Directory.CreateDirectory(_backupsDir);
    }

    public DatabaseBackupInfo CreateBackup(string reason = "manual")
    {
        var stamp = DateTimeOffset.Now.ToString("yyyyMMdd-HHmmss");
        var name = $"backup-{stamp}-{reason}";
        var targetDir = Path.Combine(_backupsDir, name);
        Directory.CreateDirectory(targetDir);

        long totalBytes = 0;
        foreach (var fileName in new[] { "config.json", "data.db", "data.db-wal", "data.db-shm" })
        {
            var src = Path.Combine(_dataDir, fileName);
            if (!File.Exists(src)) continue;
            var dst = Path.Combine(targetDir, fileName);
            File.Copy(src, dst, overwrite: true);
            totalBytes += new FileInfo(dst).Length;
        }
        return new DatabaseBackupInfo(targetDir, name, reason, totalBytes, DateTimeOffset.Now);
    }

    public List<DatabaseBackupInfo> ListBackups()
    {
        if (!Directory.Exists(_backupsDir)) return [];
        var list = new List<DatabaseBackupInfo>();
        foreach (var dir in Directory.EnumerateDirectories(_backupsDir).OrderByDescending(d => d))
        {
            var name = Path.GetFileName(dir);
            var parts = name.Split('-');
            var reason = parts.Length >= 4 ? parts[^1] : "backup";
            long size = Directory.EnumerateFiles(dir).Sum(f => new FileInfo(f).Length);
            list.Add(new DatabaseBackupInfo(dir, name, reason, size, Directory.GetCreationTimeUtc(dir)));
        }
        return list;
    }

    public void RestoreBackup(DatabaseBackupInfo backup)
    {
        Directory.CreateDirectory(_dataDir);
        foreach (var src in Directory.EnumerateFiles(backup.FolderPath))
        {
            var dst = Path.Combine(_dataDir, Path.GetFileName(src));
            File.Copy(src, dst, overwrite: true);
        }
    }
}
