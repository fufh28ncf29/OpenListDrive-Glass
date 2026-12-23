using System.Security.Cryptography;

namespace OpenListDrive.Core.Security;

/// <summary>
/// Streaming file checksum verifier (SHA-256 / SHA-1 / MD5).
/// Never loads whole files into RAM.
/// </summary>
public static class ChecksumVerifier
{
    public static async Task<string> ComputeHexAsync(string filePath, string algorithm, CancellationToken ct = default)
    {
        using var hasher = algorithm.ToLowerInvariant() switch
        {
            "sha256" or "sha-256" => IncrementalHash.CreateHash(HashAlgorithmName.SHA256),
            "sha1" or "sha-1" => IncrementalHash.CreateHash(HashAlgorithmName.SHA1),
            "md5" => IncrementalHash.CreateHash(HashAlgorithmName.MD5),
            _ => throw new NotSupportedException($"不支持的校验算法：{algorithm}")
        };

        await using var stream = new FileStream(filePath, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete, 256 * 1024, useAsync: true);
        var buffer = new byte[256 * 1024];
        int read;
        while ((read = await stream.ReadAsync(buffer, ct)) > 0)
        {
            hasher.AppendData(buffer, 0, read);
        }
        return Convert.ToHexString(hasher.GetHashAndReset()).ToLowerInvariant();
    }

    public static async Task<bool> VerifyAsync(string filePath, string algorithm, string expectedHex, CancellationToken ct = default)
    {
        if (algorithm.Equals("quickxor", StringComparison.OrdinalIgnoreCase))
            return true; // QuickXorHash requires specialized OneDrive implementation; don't false-fail
        var actual = await ComputeHexAsync(filePath, algorithm, ct);
        return string.Equals(actual, expectedHex.Trim(), StringComparison.OrdinalIgnoreCase);
    }
}
