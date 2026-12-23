using System.Reflection;
using System.Text.Json;
using System.Text.Json.Serialization;
using System.Text.RegularExpressions;

namespace OpenListDrive.Core.Rules;

/// <summary>
/// Cross-platform glob ignore rule evaluator loaded from `shared/ignore-rules.json`
/// covering macOS, Windows Explorer/NTFS (`Thumbs.db`, `desktop.ini`, `$RECYCLE.BIN`),
/// and Office/browser temporary files (`~$*`, `*.tmp`, `*.part`, `.openlistdrive.tmp*`).
/// </summary>
public static class IgnoreRuleMatcher
{
    private sealed class IgnoreRulesDto
    {
        [JsonPropertyName("defaultPatterns")]
        public List<string> DefaultPatterns { get; set; } = [];
    }

    private static readonly Lazy<IReadOnlyList<string>> DefaultPatternsLazy = new(() =>
    {
        var asm = Assembly.GetExecutingAssembly();
        using var stream = asm.GetManifestResourceStream("OpenListDrive.Shared.ignore-rules.json");
        if (stream is not null)
        {
            var dto = JsonSerializer.Deserialize<IgnoreRulesDto>(stream);
            if (dto is not null && dto.DefaultPatterns.Count > 0)
                return dto.DefaultPatterns;
        }
        return
        [
            ".DS_Store", "._*", "Thumbs.db", "desktop.ini", "$RECYCLE.BIN",
            "~$*", "*.tmp", "*.part", "*.crdownload", ".openlistdrive.tmp*"
        ];
    });

    public static IReadOnlyList<string> DefaultPatterns => DefaultPatternsLazy.Value;

    public static bool ShouldIgnore(string relativePath, IEnumerable<string> patterns)
    {
        var normalized = relativePath.Replace('\\', '/').Trim('/');
        if (string.IsNullOrEmpty(normalized)) return false;

        var parts = normalized.Split('/', StringSplitOptions.RemoveEmptyEntries);
        var fileName = parts[^1];

        foreach (var raw in patterns)
        {
            var pat = raw.Trim();
            if (string.IsNullOrEmpty(pat) || pat.StartsWith('#')) continue;

            if (WildcardMatch(pat, fileName) || WildcardMatch(pat, normalized))
                return true;

            foreach (var part in parts)
            {
                if (WildcardMatch(pat, part))
                    return true;
            }
        }
        return false;
    }

    private static bool WildcardMatch(string pattern, string text)
    {
        var regex = "^" + Regex.Escape(pattern)
            .Replace("\\*", ".*")
            .Replace("\\?", ".") + "$";
        return Regex.IsMatch(text, regex, RegexOptions.IgnoreCase | RegexOptions.CultureInvariant);
    }
}
