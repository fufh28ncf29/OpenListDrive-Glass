using System.Runtime.InteropServices;

namespace OpenListDrive.CloudFiles;

/// <summary>
/// Direct P/Invoke bindings to Windows Cloud Filter API (`cldapi.dll`, Windows 10 1709+ / Windows 11).
/// Covers sync root registration, callback connection, placeholder creation, streaming hydration,
/// safe dehydration, pin states, in-sync badges, and live Explorer progress reporting.
/// </summary>
public static unsafe class CfApiNative
{
    public const int S_OK = 0;
    public const int STATUS_SUCCESS = 0x00000000;
    public const int STATUS_ACCESS_DENIED = unchecked((int)0xC0000022);
    public const int STATUS_CLOUD_FILE_UNSUCCESSFUL = unchecked((int)0xC000CF04);

    [Flags]
    public enum CF_CALLBACK_RENAME_FLAGS : uint
    {
        NONE = 0x00000000,
        IS_DIRECTORY = 0x00000001,
        SOURCE_IN_SCOPE = 0x00000002,
        TARGET_IN_SCOPE = 0x00000004
    }

    [Flags]
    public enum CF_UPDATE_FLAGS : uint
    {
        NONE = 0x00000000,
        VERIFY_IN_SYNC = 0x00000001,
        MARK_IN_SYNC = 0x00000002,
        DEHYDRATE = 0x00000004,
        ENABLE_ON_DEMAND_POPULATION = 0x00000008,
        DISABLE_ON_DEMAND_POPULATION = 0x00000010,
        REMOVE_FILE_IDENTITY = 0x00000020,
        CLEAR_IN_SYNC = 0x00000040,
        REMOVE_PROPERTY = 0x00000080,
        PASSTHROUGH_FS_METADATA = 0x00000100,
        ALWAYS_FULL = 0x00000200,
        ALLOW_PARTIAL = 0x00000400
    }

    [Flags]
    public enum CF_REGISTER_FLAGS : uint
    {
        NONE = 0x00000000,
        UPDATE = 0x00000001,
        DISABLE_ON_DEMAND_POPULATION_ON_ROOT = 0x00000002,
        MARK_IN_SYNC_ON_ROOT = 0x00000004
    }

    public enum CF_HYDRATION_POLICY_PRIMARY : ushort
    {
        PARTIAL = 0,
        PROGRESSIVE = 1,
        FULL = 2,
        ALWAYS_FULL = 3
    }

    [Flags]
    public enum CF_HYDRATION_POLICY_MODIFIER : ushort
    {
        NONE = 0x0000,
        VALIDATION_REQUIRED = 0x0001,
        STREAMING_ALLOWED = 0x0002,
        AUTO_DEHYDRATION_ALLOWED = 0x0004,
        ALLOW_FULL_RESTART_HYDRATION = 0x0008
    }

    [StructLayout(LayoutKind.Sequential)]
    public struct CF_HYDRATION_POLICY
    {
        public CF_HYDRATION_POLICY_PRIMARY Primary;
        public CF_HYDRATION_POLICY_MODIFIER Modifier;
    }

    public enum CF_POPULATION_POLICY_PRIMARY : ushort
    {
        PARTIAL = 0,
        FULL = 2,
        ALWAYS_FULL = 3
    }

    [StructLayout(LayoutKind.Sequential)]
    public struct CF_POPULATION_POLICY
    {
        public CF_POPULATION_POLICY_PRIMARY Primary;
        public ushort Modifier;
    }

    [Flags]
    public enum CF_INSYNC_POLICY : uint
    {
        NONE = 0x00000000,
        TRACK_FILE_CREATION_TIME = 0x00000001,
        TRACK_FILE_READONLY_ATTRIBUTE = 0x00000002,
        TRACK_FILE_HIDDEN_ATTRIBUTE = 0x00000004,
        TRACK_FILE_SYSTEM_ATTRIBUTE = 0x00000008,
        TRACK_DIRECTORY_CREATION_TIME = 0x00000010,
        TRACK_DIRECTORY_READONLY_ATTRIBUTE = 0x00000020,
        TRACK_DIRECTORY_HIDDEN_ATTRIBUTE = 0x00000040,
        TRACK_DIRECTORY_SYSTEM_ATTRIBUTE = 0x00000080,
        TRACK_FILE_LAST_WRITE_TIME = 0x00000100,
        TRACK_DIRECTORY_LAST_WRITE_TIME = 0x00000200,
        TRACK_FILE_ALL = 0x0055550F,
        TRACK_DIRECTORY_ALL = 0x00AAAAF0,
        TRACK_ALL = 0x00FFFFFF,
        PRESERVE_INSYNC_FOR_SYNC_ENGINE = 0x80000000
    }

    public enum CF_HARDLINK_POLICY : uint
    {
        NONE = 0x00000000,
        ALLOWED = 0x00000001
    }

    public enum CF_PLACEHOLDER_MANAGEMENT_POLICY : uint
    {
        DEFAULT = 0x00000000,
        CREATE_UNRESTRICTED = 0x00000001,
        CONVERT_TO_UNRESTRICTED = 0x00000002,
        UPDATE_UNRESTRICTED = 0x00000004
    }

    [StructLayout(LayoutKind.Sequential)]
    public struct CF_SYNC_POLICIES
    {
        public uint StructSize;
        public CF_HYDRATION_POLICY Hydration;
        public CF_POPULATION_POLICY Population;
        public CF_INSYNC_POLICY InSync;
        public CF_HARDLINK_POLICY HardLink;
        public CF_PLACEHOLDER_MANAGEMENT_POLICY PlaceholderManagement;
    }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    public struct CF_SYNC_REGISTRATION
    {
        public uint StructSize;
        public IntPtr ProviderName;
        public IntPtr ProviderVersion;
        public IntPtr SyncRootIdentity;
        public uint SyncRootIdentityLength;
        public IntPtr FileIdentity;
        public uint FileIdentityLength;
        public Guid ProviderId;
    }

    [Flags]
    public enum CF_CONNECT_FLAGS : uint
    {
        NONE = 0x00000000,
        REQUIRE_PROCESS_INFO = 0x00000002,
        REQUIRE_FULL_FILE_PATH = 0x00000004,
        BLOCK_SELF_IMPLICIT_HYDRATION = 0x00000008
    }

    public enum CF_CALLBACK_TYPE : uint
    {
        FETCH_DATA = 0,
        VALIDATE_DATA = 1,
        CANCEL_FETCH_DATA = 2,
        FETCH_PLACEHOLDERS = 3,
        CANCEL_FETCH_PLACEHOLDERS = 4,
        NOTIFY_FILE_OPEN_COMPLETION = 5,
        NOTIFY_FILE_CLOSE_COMPLETION = 6,
        NOTIFY_DEHYDRATE = 7,
        NOTIFY_DEHYDRATE_COMPLETION = 8,
        NOTIFY_DELETE = 9,
        NOTIFY_DELETE_COMPLETION = 10,
        NOTIFY_RENAME = 11,
        NOTIFY_RENAME_COMPLETION = 12,
        NONE = 0xFFFFFFFF
    }

    [UnmanagedFunctionPointer(CallingConvention.StdCall)]
    public delegate void CF_CALLBACK(in CF_CALLBACK_INFO callbackInfo, in CF_CALLBACK_PARAMETERS callbackParameters);

    [StructLayout(LayoutKind.Sequential)]
    public struct CF_CALLBACK_REGISTRATION
    {
        public CF_CALLBACK_TYPE Type;
        public IntPtr Callback;
    }

    [StructLayout(LayoutKind.Sequential)]
    public struct CF_CALLBACK_INFO
    {
        public uint StructSize;
        public long ConnectionKey;
        public IntPtr CallbackContext;
        public IntPtr VolumeGuidName;
        public IntPtr VolumeDosName;
        public uint VolumeSerialNumber;
        public long SyncRootFileId;
        public IntPtr SyncRootIdentity;
        public uint SyncRootIdentityLength;
        public long FileId;
        public long FileSize;
        public IntPtr FileIdentity;
        public uint FileIdentityLength;
        public IntPtr NormalizedPath;
        public long TransferKey;
        public byte PriorityHint;
        public IntPtr CorrelationVector;
        public IntPtr ProcessInfo;
        public long RequestKey;
    }

    [StructLayout(LayoutKind.Explicit)]
    public struct CF_CALLBACK_PARAMETERS
    {
        [FieldOffset(0)] public uint ParamSize;
        // FetchData fields
        [FieldOffset(8)] public uint FetchDataFlags;
        [FieldOffset(16)] public long RequiredFileOffset;
        [FieldOffset(24)] public long RequiredLength;
        [FieldOffset(32)] public long OptionalFileOffset;
        [FieldOffset(40)] public long OptionalLength;
        [FieldOffset(48)] public long LastDehydrationTime;
        [FieldOffset(56)] public uint LastDehydrationReason;
        // FetchPlaceholders fields
        [FieldOffset(8)] public uint FetchPlaceholdersFlags;
        [FieldOffset(16)] public IntPtr Pattern;
        // CloseCompletion fields
        [FieldOffset(8)] public uint CloseCompletionFlags;
        // Delete / Rename fields
        [FieldOffset(8)] public uint DeleteOrRenameFlags;
        [FieldOffset(16)] public IntPtr RenameTargetPath;
    }

    [StructLayout(LayoutKind.Sequential)]
    public struct CF_FS_METADATA
    {
        public long CreationTime;
        public long LastAccessTime;
        public long LastWriteTime;
        public long ChangeTime;
        public uint FileAttributes;
        public long FileSize;
    }

    [Flags]
    public enum CF_PLACEHOLDER_CREATE_FLAGS : uint
    {
        NONE = 0x00000000,
        DISABLE_ON_DEMAND_POPULATION = 0x00000001,
        MARK_IN_SYNC = 0x00000002,
        SUPERSEDE = 0x00000004,
        ALWAYS_FULL = 0x00000008
    }

    [StructLayout(LayoutKind.Sequential)]
    public struct CF_PLACEHOLDER_CREATE_INFO
    {
        public IntPtr RelativeFileName;
        public CF_FS_METADATA FsMetadata;
        public IntPtr FileIdentity;
        public uint FileIdentityLength;
        public CF_PLACEHOLDER_CREATE_FLAGS Flags;
        public int Result;
        public long CreateUsn;
    }

    public enum CF_OPERATION_TYPE : uint
    {
        TRANSFER_DATA = 0,
        RETRIEVE_DATA = 1,
        ACK_DATA = 2,
        RESTART_HYDRATION = 3,
        TRANSFER_PLACEHOLDERS = 4,
        ACK_DEHYDRATE = 5,
        ACK_DELETE = 6,
        ACK_RENAME = 7
    }

    [StructLayout(LayoutKind.Sequential)]
    public struct CF_OPERATION_INFO
    {
        public uint StructSize;
        public CF_OPERATION_TYPE Type;
        public long ConnectionKey;
        public long TransferKey;
        public IntPtr CorrelationVector;
        public IntPtr SyncStatus;
        public long RequestKey;
    }

    [Flags]
    public enum CF_OPERATION_TRANSFER_PLACEHOLDERS_FLAGS : uint
    {
        NONE = 0x00000000,
        STOP_ON_ERROR = 0x00000001,
        DISABLE_ON_DEMAND_POPULATION = 0x00000002
    }

    [Flags]
    public enum CF_CONVERT_FLAGS : uint
    {
        NONE = 0x00000000,
        MARK_IN_SYNC = 0x00000001,
        DEHYDRATE = 0x00000002,
        ENABLE_ON_DEMAND_POPULATION = 0x00000004,
        ALWAYS_FULL = 0x00000008
    }

    public const uint TransferDataParamSize = 40;
    public const uint TransferPlaceholdersParamSize = 40;
    public const uint AckDeleteParamSize = 16;
    public const uint AckRenameParamSize = 16;

    [StructLayout(LayoutKind.Explicit)]
    public struct CF_OPERATION_PARAMETERS
    {
        [FieldOffset(0)] public uint ParamSize;
        // TransferData (offset 8..40 -> ParamSize = 40)
        [FieldOffset(8)] public uint TransferDataFlags;
        [FieldOffset(12)] public int CompletionStatus;
        [FieldOffset(16)] public IntPtr Buffer;
        [FieldOffset(24)] public long Offset;
        [FieldOffset(32)] public long Length;
        // TransferPlaceholders (offset 8..40 -> ParamSize = 40)
        [FieldOffset(8)] public CF_OPERATION_TRANSFER_PLACEHOLDERS_FLAGS TransferPlaceholdersFlags;
        [FieldOffset(12)] public int PlaceholdersCompletionStatus;
        [FieldOffset(16)] public long PlaceholderTotalCount;
        [FieldOffset(24)] public IntPtr PlaceholderArray;
        [FieldOffset(32)] public uint PlaceholderCount;
        [FieldOffset(36)] public uint EntriesProcessed;
        // AckDelete / AckRename (offset 8..16 -> ParamSize = 16)
        [FieldOffset(8)] public uint AckFlags;
        [FieldOffset(12)] public int AckCompletionStatus;
    }

    public enum CF_IN_SYNC_STATE : uint
    {
        NOT_IN_SYNC = 0,
        IN_SYNC = 1
    }

    public enum CF_SET_IN_SYNC_FLAGS : uint
    {
        NONE = 0
    }

    public enum CF_PIN_STATE : uint
    {
        UNSPECIFIED = 0,
        PINNED = 1,
        UNPINNED = 2,
        EXCLUDED = 3,
        INHERIT = 4
    }

    public enum CF_SET_PIN_FLAGS : uint
    {
        NONE = 0,
        RECURSE = 1,
        RECURSE_ONLY = 2,
        RECURSE_STOP_ON_ERROR = 4
    }

    [Flags]
    public enum CF_PLACEHOLDER_STATE : uint
    {
        NO_STATES = 0x00000000,
        PLACEHOLDER = 0x00000001,
        SYNC_ROOT = 0x00000002,
        ESSENTIAL_PROP_PRESENT = 0x00000004,
        IN_SYNC = 0x00000008,
        PARTIAL = 0x00000010,
        PARTIALLY_ON_DISK = 0x00000020,
        INVALID = 0xFFFFFFFF
    }

    [DllImport("cldapi.dll", CharSet = CharSet.Unicode)]
    public static extern int CfRegisterSyncRoot(
        string syncRootPath,
        in CF_SYNC_REGISTRATION registration,
        in CF_SYNC_POLICIES policies,
        CF_REGISTER_FLAGS registerFlags);

    [DllImport("cldapi.dll", CharSet = CharSet.Unicode)]
    public static extern int CfUnregisterSyncRoot(string syncRootPath);

    [DllImport("cldapi.dll", CharSet = CharSet.Unicode)]
    public static extern int CfConnectSyncRoot(
        string syncRootPath,
        [In] CF_CALLBACK_REGISTRATION[] callbackTable,
        IntPtr callbackContext,
        CF_CONNECT_FLAGS connectFlags,
        out long connectionKey);

    [DllImport("cldapi.dll")]
    public static extern int CfDisconnectSyncRoot(long connectionKey);

    [DllImport("cldapi.dll", CharSet = CharSet.Unicode)]
    public static extern int CfCreatePlaceholders(
        string baseDirectoryPath,
        [In, Out] CF_PLACEHOLDER_CREATE_INFO[] placeholderArray,
        uint placeholderCount,
        uint createFlags,
        out uint entriesProcessed);

    [DllImport("cldapi.dll")]
    public static extern int CfExecute(
        in CF_OPERATION_INFO opInfo,
        ref CF_OPERATION_PARAMETERS opParams);

    [DllImport("cldapi.dll")]
    public static extern int CfHydratePlaceholder(
        IntPtr fileHandle,
        long startingOffset,
        long length,
        uint hydrateFlags,
        IntPtr overlapped);

    [DllImport("cldapi.dll")]
    public static extern int CfDehydratePlaceholder(
        IntPtr fileHandle,
        long startingOffset,
        long length,
        uint dehydrateFlags,
        IntPtr overlapped);

    [DllImport("cldapi.dll")]
    public static extern int CfConvertToPlaceholder(
        IntPtr fileHandle,
        IntPtr fileIdentity,
        uint fileIdentityLength,
        CF_CONVERT_FLAGS convertFlags,
        out long convertUsn,
        IntPtr overlapped);

    [DllImport("cldapi.dll")]
    public static extern int CfUpdatePlaceholder(
        IntPtr fileHandle,
        IntPtr fsMetadata,
        IntPtr fileIdentity,
        uint fileIdentityLength,
        IntPtr dehydrateRangeArray,
        uint dehydrateRangeCount,
        CF_UPDATE_FLAGS updateFlags,
        out long updateUsn,
        IntPtr overlapped);

    [DllImport("cldapi.dll")]
    public static extern int CfSetInSyncState(
        IntPtr fileHandle,
        CF_IN_SYNC_STATE inSyncState,
        CF_SET_IN_SYNC_FLAGS inSyncFlags,
        IntPtr inSyncUsn);

    [DllImport("cldapi.dll", CharSet = CharSet.Unicode, ExactSpelling = true)]
    public static extern int CfOpenFileWithOplock(string filePath, uint flags, out IntPtr protectedHandle);

    [DllImport("cldapi.dll")]
    public static extern void CfCloseHandle(IntPtr protectedHandle);

    [DllImport("cldapi.dll")]
    private static extern int CfGetPlaceholderInfo(IntPtr handle, uint infoClass,
        [Out] byte[] buffer, uint length, out uint returned);

    // CF_PLACEHOLDER_STANDARD_INFO has a variable-length FileIdentity after its fixed prefix.
    public static (long OnDisk, long Dirty, CF_PIN_STATE Pin, bool Synced) ReadStorage(IntPtr handle)
    {
        var buffer = new byte[8192];
        var hr = CfGetPlaceholderInfo(handle, 1, buffer, (uint)buffer.Length, out var size);
        if (hr < 0) Marshal.ThrowExceptionForHR(hr);
        if (size < 40) throw new IOException("Windows 返回的占位符信息不完整");
        return (BitConverter.ToInt64(buffer, 0), BitConverter.ToInt64(buffer, 16),
            (CF_PIN_STATE)BitConverter.ToUInt32(buffer, 32), BitConverter.ToUInt32(buffer, 36) == 1);
    }

    [DllImport("cldapi.dll")]
    public static extern int CfSetPinState(
        IntPtr fileHandle,
        CF_PIN_STATE pinState,
        CF_SET_PIN_FLAGS pinFlags,
        IntPtr overlapped);

    [DllImport("cldapi.dll")]
    public static extern int CfReportProviderProgress(
        long connectionKey,
        long transferKey,
        long providerProgressTotal,
        long providerProgressCompleted);

    [DllImport("cldapi.dll")]
    public static extern CF_PLACEHOLDER_STATE CfGetPlaceholderStateFromAttributeTag(
        uint fileAttributes,
        uint reparseTag);

    public const uint FILE_ATTRIBUTE_DIRECTORY = 0x00000010;
    public const uint FILE_ATTRIBUTE_REPARSE_POINT = 0x00000400;
    public const uint FILE_ATTRIBUTE_OFFLINE = 0x00001000;
    public const uint FILE_ATTRIBUTE_RECALL_ON_OPEN = 0x00040000;
    public const uint FILE_ATTRIBUTE_PINNED = 0x00080000;
    public const uint FILE_ATTRIBUTE_UNPINNED = 0x00100000;
    public const uint FILE_ATTRIBUTE_RECALL_ON_DATA_ACCESS = 0x00400000;
    public const uint FILE_FLAG_OPEN_NO_RECALL = 0x00100000;
    public const int HRESULT_CLOUD_FILE_REQUEST_CANCELED = unchecked((int)0x8007018E);
    public const int HRESULT_CLOUD_FILE_REQUEST_ABORTED = unchecked((int)0x8007018C);
    public static readonly IntPtr INVALID_HANDLE_VALUE = new(-1);

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    public struct WIN32_FIND_DATAW
    {
        public uint dwFileAttributes;
        public uint ftCreationTimeLow;
        public uint ftCreationTimeHigh;
        public uint ftLastAccessTimeLow;
        public uint ftLastAccessTimeHigh;
        public uint ftLastWriteTimeLow;
        public uint ftLastWriteTimeHigh;
        public uint nFileSizeHigh;
        public uint nFileSizeLow;
        public uint dwReserved0; // ReparseTag when FILE_ATTRIBUTE_REPARSE_POINT is set!
        public uint dwReserved1;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 260)]
        public string cFileName;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 14)]
        public string cAlternateFileName;
    }

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    public static extern IntPtr FindFirstFileW(string lpFileName, out WIN32_FIND_DATAW lpFindFileData);

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    public static extern bool FindNextFileW(IntPtr hFindFile, out WIN32_FIND_DATAW lpFindFileData);

    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern bool FindClose(IntPtr hFindFile);

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern Microsoft.Win32.SafeHandles.SafeFileHandle CreateFileW(
        string lpFileName,
        uint dwDesiredAccess,
        uint dwShareMode,
        IntPtr lpSecurityAttributes,
        uint dwCreationDisposition,
        uint dwFlagsAndAttributes,
        IntPtr hTemplateFile);

    public static Microsoft.Win32.SafeHandles.SafeFileHandle OpenDirectoryHandle(string dirPath)
        => CreateFileW(
            dirPath,
            0x00100180, // FILE_READ_ATTRIBUTES | FILE_WRITE_ATTRIBUTES | SYNCHRONIZE
            0x00000007, // FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE
            IntPtr.Zero,
            3,          // OPEN_EXISTING
            0x02000000, // FILE_FLAG_BACKUP_SEMANTICS
            IntPtr.Zero);

    /// <summary>
    /// Opens a placeholder file handle with `FILE_FLAG_OPEN_NO_RECALL` so explicit CFAPI operations
    /// (`CfHydratePlaceholder`, `CfDehydratePlaceholder`, `CfSetPinState`) can run cleanly without
    /// triggering implicit recall or failing on read-only attributes.
    /// </summary>
    public static Microsoft.Win32.SafeHandles.SafeFileHandle OpenPlaceholderHandleNoRecall(string filePath, bool includeWriteData)
        => CreateFileW(
            filePath,
            includeWriteData
                ? 0x00100183u // FILE_READ_DATA | FILE_WRITE_DATA | FILE_READ_ATTRIBUTES | FILE_WRITE_ATTRIBUTES | SYNCHRONIZE
                : 0x00100181u, // FILE_READ_DATA | FILE_READ_ATTRIBUTES | FILE_WRITE_ATTRIBUTES | SYNCHRONIZE
            0x00000007, // FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE
            IntPtr.Zero,
            3,          // OPEN_EXISTING
            FILE_FLAG_OPEN_NO_RECALL,
            IntPtr.Zero);

    /// <summary>
    /// Accurately queries the Windows CFAPI placeholder state using real Win32 `dwFileAttributes` + `dwReserved0` (reparse tag)
    /// without hydrating the file or directory. Avoids the `INVALID (0xFFFFFFFF)` bitmask trap when `reparseTag == 0`.
    /// </summary>
    public static bool TryGetPlaceholderInfo(string fullPath, out uint fileAttributes, out CF_PLACEHOLDER_STATE placeholderState)
    {
        fileAttributes = 0;
        placeholderState = CF_PLACEHOLDER_STATE.NO_STATES;
        if (!OperatingSystem.IsWindows() || string.IsNullOrEmpty(fullPath)) return false;

        var trimmed = fullPath.TrimEnd('\\');
        var handle = FindFirstFileW(trimmed, out var data);
        if (handle == INVALID_HANDLE_VALUE) return false;
        FindClose(handle);

        fileAttributes = data.dwFileAttributes;
        placeholderState = GetPlaceholderStateSafe(data.dwFileAttributes, data.dwReserved0);
        return true;
    }

    public static CF_PLACEHOLDER_STATE GetPlaceholderStateSafe(uint fileAttributes, uint reparseTag)
    {
        if ((fileAttributes & FILE_ATTRIBUTE_REPARSE_POINT) == 0 || reparseTag == 0)
            return CF_PLACEHOLDER_STATE.NO_STATES;
        var st = CfGetPlaceholderStateFromAttributeTag(fileAttributes, reparseTag);
        return st == CF_PLACEHOLDER_STATE.INVALID ? CF_PLACEHOLDER_STATE.NO_STATES : st;
    }

    public static bool IsCloudFilterAvailable()
    {
        if (!OperatingSystem.IsWindows()) return false;
        return NativeLibrary.TryLoad("cldapi.dll", out var handle) && FreeAndTrue(handle);
    }

    private static bool FreeAndTrue(IntPtr h)
    {
        NativeLibrary.Free(h);
        return true;
    }
}
