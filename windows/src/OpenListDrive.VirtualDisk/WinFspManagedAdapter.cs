using System.Runtime.InteropServices;
using Fsp;
using OpenListDrive.Core.Logging;
using OpenListDrive.Core.Models;
using FspFileInfo = Fsp.Interop.FileInfo;
using FspVolumeInfo = Fsp.Interop.VolumeInfo;

namespace OpenListDrive.VirtualDisk;

/// <summary>
/// Genuine WinFsp kernel-backed virtual filesystem adapter (`Fsp.FileSystemBase`)!
/// Mounts a real Windows drive letter (O:, P:, Q:, R:, X:) visible in "此电脑" (This PC)
/// backed directly by `OpenListVirtualFileSystem` (1MB Range chunk cache for smooth video seeking,
/// SQLite directory listing cache, write-back staging, rename, mkdir, delete, and real cloud capacity!).
/// </summary>
internal sealed class OpenListWinFspAdapter : FileSystemBase
{
    private new const uint FILE_DIRECTORY_FILE = 0x00000001;
    private new const uint CleanupDelete = 0x01;
    private const int StatusMediaWriteProtected = unchecked((int)0xC00000A2);
    private const int StatusIoDeviceError = unchecked((int)0xC0000185);

    private readonly OpenListVirtualFileSystem _vfs;
    private readonly byte[] _defaultSd;

    private sealed class OpenHandle
    {
        public string RelativePath { get; set; } = "";
        public bool IsDir { get; set; }
        public bool IsDirtyWrite { get; set; }
        public RemoteFileItem? CachedItem { get; set; }
    }

    private sealed class DirEnumCursor
    {
        public List<RemoteFileItem> Entries { get; }
        public int Index { get; set; }
        public DirEnumCursor(List<RemoteFileItem> entries) => Entries = entries;
    }

    public OpenListWinFspAdapter(OpenListVirtualFileSystem vfs)
    {
        _vfs = vfs;
        // Standard world-readable/owner-full NTFS security descriptor for user-mode virtual volume
        var sd = new System.Security.AccessControl.RawSecurityDescriptor("O:BAG:BAD:P(A;;FA;;;SY)(A;;FA;;;BA)(A;;FA;;;WD)");
        _defaultSd = new byte[sd.BinaryLength];
        sd.GetBinaryForm(_defaultSd, 0);
    }

    public override int Init(object Host)
    {
        if (Host is FileSystemHost h)
        {
            h.SectorSize = 4096;
            h.SectorsPerAllocationUnit = 1;
            h.MaxComponentLength = 255;
            h.FileInfoTimeout = 10000;
            h.DirInfoTimeout = 10000;
            h.VolumeInfoTimeout = 30000;
            h.CaseSensitiveSearch = false;
            h.CasePreservedNames = true;
            h.UnicodeOnDisk = true;
            h.PersistentAcls = false;
            h.PostCleanupWhenModifiedOnly = true;
            h.FileSystemName = "OpenListDrive";
        }
        return STATUS_SUCCESS;
    }

    public override int GetVolumeInfo(out FspVolumeInfo VolumeInfo)
    {
        var info = _vfs.GetVolumeInfoAsync().GetAwaiter().GetResult();
        VolumeInfo = new FspVolumeInfo
        {
            TotalSize = (ulong)Math.Max(0, info.TotalBytes),
            FreeSize = (ulong)Math.Max(0, info.FreeBytes)
        };
        VolumeInfo.SetVolumeLabel(string.IsNullOrWhiteSpace(info.VolumeLabel) ? "OpenList Drive" : info.VolumeLabel);
        return STATUS_SUCCESS;
    }

    public override int GetSecurityByName(string FileName, out uint FileAttributes, ref byte[] SecurityDescriptor)
    {
        var rel = NormalizeWinPath(FileName);
        if (string.IsNullOrEmpty(rel))
        {
            FileAttributes = (uint)System.IO.FileAttributes.Directory;
            if (SecurityDescriptor is not null) SecurityDescriptor = _defaultSd;
            return STATUS_SUCCESS;
        }

        var item = _vfs.TryGetItemAsync(rel).GetAwaiter().GetResult();
        if (item is null)
        {
            FileAttributes = 0;
            return STATUS_OBJECT_NAME_NOT_FOUND;
        }

        FileAttributes = BuildAttributes(item.IsDir);
        if (SecurityDescriptor is not null) SecurityDescriptor = _defaultSd;
        return STATUS_SUCCESS;
    }

    public override int GetSecurity(object FileNode, object FileDesc, ref byte[] SecurityDescriptor)
    {
        SecurityDescriptor = _defaultSd;
        return STATUS_SUCCESS;
    }

    public override int Open(
        string FileName,
        uint CreateOptions,
        uint GrantedAccess,
        out object FileNode,
        out object FileDesc,
        out FspFileInfo FileInfo,
        out string NormalizedName)
    {
        var rel = NormalizeWinPath(FileName);
        var item = _vfs.TryGetItemAsync(rel).GetAwaiter().GetResult();
        if (item is null)
        {
            FileNode = null!;
            FileDesc = null!;
            FileInfo = default;
            NormalizedName = null!;
            return STATUS_OBJECT_NAME_NOT_FOUND;
        }

        var handle = new OpenHandle
        {
            RelativePath = rel,
            IsDir = item.IsDir,
            CachedItem = item
        };
        FileNode = handle;
        FileDesc = handle;
        FileInfo = ToFspFileInfo(item);
        NormalizedName = FileName;
        return STATUS_SUCCESS;
    }

    public override int Create(
        string FileName,
        uint CreateOptions,
        uint GrantedAccess,
        uint FileAttributes,
        byte[] SecurityDescriptor,
        ulong AllocationSize,
        out object FileNode,
        out object FileDesc,
        out FspFileInfo FileInfo,
        out string NormalizedName)
    {
        FileNode = null!;
        FileDesc = null!;
        FileInfo = default;
        NormalizedName = null!;

        if (_vfs.Config.ReadOnly) return StatusMediaWriteProtected;

        var rel = NormalizeWinPath(FileName);
        var isDir = (CreateOptions & FILE_DIRECTORY_FILE) != 0;
        try
        {
            if (isDir)
            {
                _vfs.CreateDirectoryAsync(rel).GetAwaiter().GetResult();
            }
            else
            {
                _vfs.WriteFileAsync(rel, 0, ReadOnlyMemory<byte>.Empty).GetAwaiter().GetResult();
            }

            var now = DateTimeOffset.UtcNow;
            var synthetic = new RemoteFileItem(Path.GetFileName(rel), _vfs.MapWindowsPathToRemote(rel), "", 0, isDir, now, now);
            var handle = new OpenHandle
            {
                RelativePath = rel,
                IsDir = isDir,
                IsDirtyWrite = !isDir,
                CachedItem = synthetic
            };
            FileNode = handle;
            FileDesc = handle;
            FileInfo = ToFspFileInfo(synthetic);
            NormalizedName = FileName;
            return STATUS_SUCCESS;
        }
        catch (Exception ex)
        {
            DiagnosticLogger.Shared.Warn("WinFsp", $"Create failed for {rel}: {ex.Message}");
            return STATUS_ACCESS_DENIED;
        }
    }

    public override int GetFileInfo(object FileNode, object FileDesc, out FspFileInfo FileInfo)
    {
        if (FileDesc is OpenHandle h)
        {
            var fresh = _vfs.TryGetItemAsync(h.RelativePath).GetAwaiter().GetResult() ?? h.CachedItem;
            if (fresh is not null)
            {
                h.CachedItem = fresh;
                FileInfo = ToFspFileInfo(fresh);
                return STATUS_SUCCESS;
            }
        }
        FileInfo = default;
        return STATUS_OBJECT_NAME_NOT_FOUND;
    }

    public override int Read(object FileNode, object FileDesc, IntPtr Buffer, ulong Offset, uint Length, out uint BytesTransferred)
    {
        BytesTransferred = 0;
        if (FileDesc is not OpenHandle h || h.IsDir) return STATUS_INVALID_DEVICE_REQUEST;
        if (Length == 0) return STATUS_SUCCESS;

        try
        {
            var managed = new byte[Length];
            var read = _vfs.ReadFileAsync(h.RelativePath, (long)Offset, managed).GetAwaiter().GetResult();
            if (read <= 0) return STATUS_END_OF_FILE;
            Marshal.Copy(managed, 0, Buffer, read);
            BytesTransferred = (uint)read;
            return STATUS_SUCCESS;
        }
        catch (Exception ex)
        {
            DiagnosticLogger.Shared.Warn("WinFsp", $"Read failed for {h.RelativePath}@{Offset}: {ex.Message}");
            return StatusIoDeviceError;
        }
    }

    public override int Write(
        object FileNode,
        object FileDesc,
        IntPtr Buffer,
        ulong Offset,
        uint Length,
        bool WriteToEndOfFile,
        bool ConstrainedIo,
        out uint BytesTransferred,
        out FspFileInfo FileInfo)
    {
        BytesTransferred = 0;
        FileInfo = default;
        if (_vfs.Config.ReadOnly) return StatusMediaWriteProtected;
        if (FileDesc is not OpenHandle h || h.IsDir) return STATUS_INVALID_DEVICE_REQUEST;

        try
        {
            var data = new byte[Length];
            if (Length > 0) Marshal.Copy(Buffer, data, 0, (int)Length);
            var targetOffset = WriteToEndOfFile ? (h.CachedItem?.Size ?? 0) : (long)Offset;
            _vfs.WriteFileAsync(h.RelativePath, targetOffset, data).GetAwaiter().GetResult();
            h.IsDirtyWrite = true;
            BytesTransferred = Length;

            var newSize = Math.Max(h.CachedItem?.Size ?? 0, targetOffset + Length);
            var now = DateTimeOffset.UtcNow;
            h.CachedItem = (h.CachedItem ?? new RemoteFileItem(Path.GetFileName(h.RelativePath), _vfs.MapWindowsPathToRemote(h.RelativePath), "", newSize, false, now, now))
                with { Size = newSize, Modified = now };
            FileInfo = ToFspFileInfo(h.CachedItem);
            return STATUS_SUCCESS;
        }
        catch (Exception ex)
        {
            DiagnosticLogger.Shared.Warn("WinFsp", $"Write failed for {h.RelativePath}: {ex.Message}");
            return StatusIoDeviceError;
        }
    }

    public override int Flush(object FileNode, object FileDesc, out FspFileInfo FileInfo)
    {
        FileInfo = default;
        if (FileDesc is OpenHandle h)
        {
            if (h.IsDirtyWrite)
            {
                try { _vfs.FlushAndCommitWriteAsync(h.RelativePath).GetAwaiter().GetResult(); h.IsDirtyWrite = false; }
                catch { }
            }
            if (h.CachedItem is not null) FileInfo = ToFspFileInfo(h.CachedItem);
        }
        return STATUS_SUCCESS;
    }

    public override void Cleanup(object FileNode, object FileDesc, string FileName, uint Flags)
    {
        if (FileDesc is not OpenHandle h) return;
        if ((Flags & CleanupDelete) != 0 && !_vfs.Config.ReadOnly)
        {
            try { _vfs.DeleteAsync(h.RelativePath).GetAwaiter().GetResult(); } catch { }
            return;
        }
        if (h.IsDirtyWrite)
        {
            try { _vfs.FlushAndCommitWriteAsync(h.RelativePath).GetAwaiter().GetResult(); h.IsDirtyWrite = false; }
            catch (Exception ex) { DiagnosticLogger.Shared.Warn("WinFsp", $"Write commit failed on cleanup for {h.RelativePath}: {ex.Message}"); }
        }
    }

    public override void Close(object FileNode, object FileDesc)
    {
        if (FileDesc is OpenHandle h && h.IsDirtyWrite)
        {
            try { _vfs.FlushAndCommitWriteAsync(h.RelativePath).GetAwaiter().GetResult(); h.IsDirtyWrite = false; } catch { }
        }
    }

    public override int CanDelete(object FileNode, object FileDesc, string FileName)
        => _vfs.Config.ReadOnly ? StatusMediaWriteProtected : STATUS_SUCCESS;

    public override int Rename(object FileNode, object FileDesc, string FileName, string NewFileName, bool ReplaceIfExists)
    {
        if (_vfs.Config.ReadOnly) return StatusMediaWriteProtected;
        try
        {
            var oldRel = NormalizeWinPath(FileName);
            var newRel = NormalizeWinPath(NewFileName);
            _vfs.RenameAsync(oldRel, newRel).GetAwaiter().GetResult();
            if (FileDesc is OpenHandle h) h.RelativePath = newRel;
            return STATUS_SUCCESS;
        }
        catch (Exception ex)
        {
            DiagnosticLogger.Shared.Warn("WinFsp", $"Rename failed {FileName} -> {NewFileName}: {ex.Message}");
            return STATUS_ACCESS_DENIED;
        }
    }

    public override int SetBasicInfo(
        object FileNode, object FileDesc, uint FileAttributes,
        ulong CreationTime, ulong LastAccessTime, ulong LastWriteTime, ulong ChangeTime,
        out FspFileInfo FileInfo)
        => GetFileInfo(FileNode, FileDesc, out FileInfo);

    public override int SetFileSize(object FileNode, object FileDesc, ulong NewSize, bool SetAllocationSize, out FspFileInfo FileInfo)
        => GetFileInfo(FileNode, FileDesc, out FileInfo);

    public override bool ReadDirectoryEntry(
        object FileNode,
        object FileDesc,
        string Pattern,
        string Marker,
        ref object Context,
        out string FileName,
        out FspFileInfo FileInfo)
    {
        FileName = null!;
        FileInfo = default;
        if (FileDesc is not OpenHandle h || !h.IsDir) return false;

        if (Context is not DirEnumCursor cursor)
        {
            var entries = new List<RemoteFileItem>();
            try
            {
                entries.AddRange(_vfs.ReadDirectoryAsync(h.RelativePath).GetAwaiter().GetResult()
                    .OrderBy(i => i.Name, StringComparer.OrdinalIgnoreCase));
            }
            catch (Exception ex)
            {
                DiagnosticLogger.Shared.Warn("WinFsp", $"ReadDirectory failed for {h.RelativePath}: {ex.Message}");
            }
            cursor = new DirEnumCursor(entries);
            if (!string.IsNullOrEmpty(Marker))
            {
                var idx = entries.FindIndex(e => e.Name.Equals(Marker, StringComparison.OrdinalIgnoreCase));
                cursor.Index = idx >= 0 ? idx + 1 : entries.Count;
            }
            Context = cursor;
        }

        if (cursor.Index >= cursor.Entries.Count)
            return false;

        var entry = cursor.Entries[cursor.Index++];
        FileName = entry.Name;
        FileInfo = ToFspFileInfo(entry);
        return true;
    }

    private uint BuildAttributes(bool isDir)
    {
        var attr = isDir ? System.IO.FileAttributes.Directory : System.IO.FileAttributes.Normal;
        if (_vfs.Config.ReadOnly) attr |= System.IO.FileAttributes.ReadOnly;
        return (uint)attr;
    }

    private FspFileInfo ToFspFileInfo(RemoteFileItem item)
    {
        var mtime = (ulong)(item.Modified ?? DateTimeOffset.UtcNow).ToFileTime();
        var ctime = (ulong)(item.Created ?? item.Modified ?? DateTimeOffset.UtcNow).ToFileTime();
        var size = item.IsDir ? 0UL : (ulong)Math.Max(0, item.Size);
        return new FspFileInfo
        {
            FileAttributes = BuildAttributes(item.IsDir),
            FileSize = size,
            AllocationSize = (size + 4095UL) & ~4095UL,
            CreationTime = ctime,
            LastAccessTime = mtime,
            LastWriteTime = mtime,
            ChangeTime = mtime
        };
    }

    private static string NormalizeWinPath(string? winPath)
        => (winPath ?? "").Replace('\\', '/').Trim('/');
}
