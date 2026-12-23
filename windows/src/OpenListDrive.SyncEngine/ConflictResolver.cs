namespace OpenListDrive.SyncEngine;

/// <summary>
/// Preserves local edits in a deterministic conflict copy filename without overwriting user data.
/// Example: `Report.docx` -> `Report (冲突副本 DESKTOP-WIN 2026-12-16 14-30-05).docx`
/// </summary>
public static class ConflictResolver
{
    public static string MakeConflictFileName(string originalName, string? hostName = null, DateTimeOffset? date = null)
    {
        var host = (hostName ?? Environment.MachineName).Replace(" ", "-");
        var ts = (date ?? DateTimeOffset.Now).ToString("yyyy-MM-dd HH-mm-ss");
        var ext = Path.GetExtension(originalName);
        var stem = Path.GetFileNameWithoutExtension(originalName);
        return $"{stem} (冲突副本 {host} {ts}){ext}";
    }

    public static string PreserveLocalConflictCopy(string localFilePath)
    {
        var dir = Path.GetDirectoryName(localFilePath)!;
        var conflictName = MakeConflictFileName(Path.GetFileName(localFilePath));
        var dest = Path.Combine(dir, conflictName);
        var counter = 1;
        while (File.Exists(dest))
        {
            var ext = Path.GetExtension(conflictName);
            var stem = Path.GetFileNameWithoutExtension(conflictName);
            dest = Path.Combine(dir, $"{stem}-{counter}{ext}");
            counter++;
        }
        File.Copy(localFilePath, dest, overwrite: false);
        return dest;
    }
}
