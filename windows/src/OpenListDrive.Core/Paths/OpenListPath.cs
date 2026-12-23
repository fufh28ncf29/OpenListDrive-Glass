using System.Text;

namespace OpenListDrive.Core.Paths;

/// <summary>
/// Canonical POSIX-style OpenList virtual path utilities (100% parity with macOS OpenListPath).
/// </summary>
public static class OpenListPath
{
    public static string Normalize(string? raw)
    {
        if (string.IsNullOrWhiteSpace(raw))
            return "/";

        var p = raw.Trim().Replace('\\', '/');
        if (!p.StartsWith('/'))
            p = "/" + p;

        while (p.Contains("//", StringComparison.Ordinal))
            p = p.Replace("//", "/", StringComparison.Ordinal);

        if (p.Length > 1 && p.EndsWith('/'))
            p = p[..^1];

        return p;
    }

    public static string Parent(string path)
    {
        var norm = Normalize(path);
        if (norm == "/") return "/";
        var idx = norm.LastIndexOf('/');
        return idx <= 0 ? "/" : norm[..idx];
    }

    public static string Basename(string path)
    {
        var norm = Normalize(path);
        if (norm == "/") return "/";
        var idx = norm.LastIndexOf('/');
        return idx < 0 ? norm : norm[(idx + 1)..];
    }

    public static string Join(string parent, string child)
    {
        var normParent = Normalize(parent);
        var cleanChild = (child ?? string.Empty).Replace('\\', '/').Trim('/');
        if (string.IsNullOrEmpty(cleanChild))
            return normParent;
        return normParent == "/" ? "/" + cleanChild : normParent + "/" + cleanChild;
    }

    /// <summary>
    /// Percent-encodes a normalized OpenList path for the `File-Path` upload HTTP header.
    /// </summary>
    public static string HeaderEncode(string path)
    {
        var norm = Normalize(path);
        var sb = new StringBuilder(norm.Length * 2);
        foreach (var b in Encoding.UTF8.GetBytes(norm))
        {
            if ((b >= 'A' && b <= 'Z') || (b >= 'a' && b <= 'z') || (b >= '0' && b <= '9')
                || b == '-' || b == '.' || b == '_' || b == '~')
            {
                sb.Append((char)b);
            }
            else
            {
                sb.Append('%').Append(b.ToString("X2"));
            }
        }
        return sb.ToString();
    }

    public static string Extension(string name)
    {
        var ext = Path.GetExtension(name);
        return ext.StartsWith('.') ? ext[1..].ToLowerInvariant() : ext.ToLowerInvariant();
    }

    public static string? RelativePath(string fullPath, string underRoot)
    {
        var normFull = Normalize(fullPath);
        var normRoot = Normalize(underRoot);
        if (normRoot == "/")
        {
            var trimmed = normFull.TrimStart('/');
            return string.IsNullOrEmpty(trimmed) ? null : trimmed;
        }
        if (!normFull.StartsWith(normRoot + "/", StringComparison.Ordinal))
            return null;
        return normFull[(normRoot.Length + 1)..];
    }
}
