using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;

namespace OpenListDrive.Core.Security;

public sealed record SiteCredentials(
    string Password,
    string? Token = null,
    DateTimeOffset? TokenUpdatedAt = null);

public interface ICredentialVault
{
    void Save(Guid siteId, SiteCredentials credentials);
    SiteCredentials? Load(Guid siteId);
    void Delete(Guid siteId);
}

/// <summary>
/// Secure Windows credential storage backed by Windows Credential Manager (`advapi32.dll` CredWriteW/CredReadW)
/// with automatic Windows DPAPI (`ProtectedData` CurrentUser) encrypted local vault fallback.
/// Never stores passwords or JWT tokens in plaintext on disk or in logs.
/// </summary>
public sealed class WindowsCredentialVault : ICredentialVault
{
    private readonly string _vaultDir;
    private readonly string _targetPrefix;
    private readonly bool _preferWindowsCredMan;
    private readonly object _gate = new();

    public WindowsCredentialVault(string vaultDirectory, string targetPrefix = "OpenListDrive:Site:", bool preferWindowsCredMan = true)
    {
        _vaultDir = vaultDirectory;
        _targetPrefix = targetPrefix;
        _preferWindowsCredMan = preferWindowsCredMan;
        Directory.CreateDirectory(_vaultDir);
    }

    public void Save(Guid siteId, SiteCredentials credentials)
    {
        var jsonBytes = JsonSerializer.SerializeToUtf8Bytes(credentials);
        lock (_gate)
        {
            if (OperatingSystem.IsWindows() && _preferWindowsCredMan && TryWriteWindowsCredential(TargetName(siteId), jsonBytes))
            {
                // Clean any legacy fallback file if Credential Manager succeeded
                TryDeleteFile(VaultFilePath(siteId));
                return;
            }

            // Fallback: DPAPI CurrentUser encrypted file (Windows) or AES-256-GCM (non-Windows test host)
            var protectedBytes = ProtectBytes(jsonBytes);
            var tmp = VaultFilePath(siteId) + ".tmp";
            File.WriteAllBytes(tmp, protectedBytes);
            File.Move(tmp, VaultFilePath(siteId), overwrite: true);
        }
    }

    public SiteCredentials? Load(Guid siteId)
    {
        lock (_gate)
        {
            if (OperatingSystem.IsWindows() && _preferWindowsCredMan && TryReadWindowsCredential(TargetName(siteId), out var credBytes))
            {
                return JsonSerializer.Deserialize<SiteCredentials>(credBytes);
            }

            var path = VaultFilePath(siteId);
            if (!File.Exists(path)) return null;
            try
            {
                var raw = File.ReadAllBytes(path);
                var plain = UnprotectBytes(raw);
                return JsonSerializer.Deserialize<SiteCredentials>(plain);
            }
            catch
            {
                return null;
            }
        }
    }

    public void Delete(Guid siteId)
    {
        lock (_gate)
        {
            if (OperatingSystem.IsWindows() && _preferWindowsCredMan)
            {
                CredDeleteW(TargetName(siteId), CredTypeGeneric, 0);
            }
            TryDeleteFile(VaultFilePath(siteId));
        }
    }

    private string TargetName(Guid siteId) => $"{_targetPrefix}{siteId:D}";
    private string VaultFilePath(Guid siteId) => Path.Combine(_vaultDir, $"cred-{siteId:N}.dpapi");

    private byte[] ProtectBytes(byte[] plain)
    {
        if (OperatingSystem.IsWindows())
        {
            return ProtectedData.Protect(plain, Encoding.UTF8.GetBytes(_targetPrefix), DataProtectionScope.CurrentUser);
        }
        // Fallback AES-256-GCM for non-Windows hosts
        var key = LoadOrCreateLocalKey();
        var nonce = RandomNumberGenerator.GetBytes(12);
        var cipher = new byte[plain.Length];
        var tag = new byte[16];
        using var aes = new AesGcm(key, 16);
        aes.Encrypt(nonce, plain, cipher, tag);
        var combined = new byte[12 + 16 + cipher.Length];
        Buffer.BlockCopy(nonce, 0, combined, 0, 12);
        Buffer.BlockCopy(tag, 0, combined, 12, 16);
        Buffer.BlockCopy(cipher, 0, combined, 28, cipher.Length);
        return combined;
    }

    private byte[] UnprotectBytes(byte[] data)
    {
        if (OperatingSystem.IsWindows())
        {
            return ProtectedData.Unprotect(data, Encoding.UTF8.GetBytes(_targetPrefix), DataProtectionScope.CurrentUser);
        }
        var key = LoadOrCreateLocalKey();
        var nonce = data[..12];
        var tag = data[12..28];
        var cipher = data[28..];
        var plain = new byte[cipher.Length];
        using var aes = new AesGcm(key, 16);
        aes.Decrypt(nonce, cipher, tag, plain);
        return plain;
    }

    private byte[] LoadOrCreateLocalKey()
    {
        var keyPath = Path.Combine(_vaultDir, ".vault.key");
        if (File.Exists(keyPath)) return File.ReadAllBytes(keyPath);
        var key = RandomNumberGenerator.GetBytes(32);
        File.WriteAllBytes(keyPath, key);
        return key;
    }

    private static void TryDeleteFile(string path)
    {
        try { if (File.Exists(path)) File.Delete(path); } catch { }
    }

    // MARK: - Win32 Credential Manager P/Invoke (advapi32.dll)

    private const uint CredTypeGeneric = 1;
    private const uint CredPersistLocalMachine = 2;

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct CREDENTIAL
    {
        public uint Flags;
        public uint Type;
        public string TargetName;
        public string? Comment;
        public System.Runtime.InteropServices.ComTypes.FILETIME LastWritten;
        public uint CredentialBlobSize;
        public IntPtr CredentialBlob;
        public uint Persist;
        public uint AttributeCount;
        public IntPtr Attributes;
        public string? TargetAlias;
        public string? UserName;
    }

    [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern bool CredWriteW([In] ref CREDENTIAL userCredential, [In] uint flags);

    [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern bool CredReadW(string target, uint type, uint reservedFlag, out IntPtr credentialPtr);

    [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern bool CredDeleteW(string target, uint type, uint flags);

    [DllImport("advapi32.dll", SetLastError = true)]
    private static extern void CredFree(IntPtr buffer);

    private static bool TryWriteWindowsCredential(string target, byte[] blob)
    {
        if (blob.Length > 2500) return false; // Windows CredMan generic blob cap is 2560 bytes; large tokens fall back to DPAPI
        var ptr = Marshal.AllocHGlobal(blob.Length);
        try
        {
            Marshal.Copy(blob, 0, ptr, blob.Length);
            var cred = new CREDENTIAL
            {
                Type = CredTypeGeneric,
                TargetName = target,
                UserName = Environment.UserName,
                CredentialBlobSize = (uint)blob.Length,
                CredentialBlob = ptr,
                Persist = CredPersistLocalMachine
            };
            return CredWriteW(ref cred, 0);
        }
        catch
        {
            return false;
        }
        finally
        {
            Marshal.FreeHGlobal(ptr);
        }
    }

    private static bool TryReadWindowsCredential(string target, out byte[] blob)
    {
        blob = [];
        try
        {
            if (!CredReadW(target, CredTypeGeneric, 0, out var credPtr) || credPtr == IntPtr.Zero)
                return false;
            try
            {
                var cred = Marshal.PtrToStructure<CREDENTIAL>(credPtr);
                if (cred.CredentialBlobSize == 0 || cred.CredentialBlob == IntPtr.Zero)
                    return false;
                blob = new byte[cred.CredentialBlobSize];
                Marshal.Copy(cred.CredentialBlob, blob, 0, (int)cred.CredentialBlobSize);
                return true;
            }
            finally
            {
                CredFree(credPtr);
            }
        }
        catch
        {
            return false;
        }
    }
}
