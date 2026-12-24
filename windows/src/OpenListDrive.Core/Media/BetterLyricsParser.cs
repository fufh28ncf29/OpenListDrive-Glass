// Ported & adapted from BetterLyrics (jayfunc/BetterLyrics)
// Upstream:
// - src/BetterLyrics.DotNet/BetterLyrics.Core/Helpers/Lyrics/ContentParser/LyricsContentParser.Lrc.cs
// - src/BetterLyrics.DotNet/BetterLyrics.Core/Helpers/Lyrics/ContentParser/LyricsContentParser.Ttml.cs
// - src/BetterLyrics.DotNet/BetterLyrics.Core/Helpers/Lyrics/ContentParser/LyricsContentParser.QrcKrc.cs
// Licensed under GPL-3.0.

using System.Globalization;
using System.Text;
using System.Text.RegularExpressions;
using System.Xml.Linq;

namespace OpenListDrive.Core.Media;

public sealed record LyricSyllable(long StartMs, long EndMs, string Text);

public sealed record RichLyricLine(
    long TimeMs,
    long EndTimeMs,
    string Text,
    string? Translation,
    IReadOnlyList<LyricSyllable> Syllables)
{
    public bool HasKaraoke => Syllables.Count > 1;

    /// <summary>
    /// Computes the exact character split index inside Text for word-by-word karaoke sweep highlighting.
    /// </summary>
    public int GetHighlightedCharCount(long positionMs)
    {
        if (Syllables.Count == 0) return positionMs >= TimeMs ? Text.Length : 0;
        int chars = 0;
        foreach (var syl in Syllables)
        {
            if (positionMs >= syl.EndMs)
            {
                chars += syl.Text.Length;
            }
            else if (positionMs > syl.StartMs && syl.EndMs > syl.StartMs)
            {
                double frac = Math.Clamp((double)(positionMs - syl.StartMs) / (syl.EndMs - syl.StartMs), 0.0, 1.0);
                chars += (int)Math.Ceiling(frac * syl.Text.Length);
                break;
            }
            else
            {
                break;
            }
        }
        return Math.Clamp(chars, 0, Text.Length);
    }
}

public static partial class BetterLyricsParser
{
    [GeneratedRegex(@"\[(\d{1,2}):(\d{2})(?:[.:](\d{1,3}))?\]")]
    private static partial Regex LrcTagRegex();

    [GeneratedRegex(@"(?:\[|<)(\d{1,2}):(\d{2})[.:](\d{1,3})(?:\]|>)([^\[\]<>]*)")]
    private static partial Regex SyllableTagRegex();

    [GeneratedRegex(@"^\[(\d+),(\d+)\](.*)$")]
    private static partial Regex YrcLineRegex();

    [GeneratedRegex(@"\((\d+),(\d+),\d+\)([^(]*)")]
    private static partial Regex YrcWordRegex();

    public static IReadOnlyList<RichLyricLine> ParseAny(string raw, string? rawTranslation = null)
    {
        if (string.IsNullOrWhiteSpace(raw)) return Array.Empty<RichLyricLine>();
        var trimmed = raw.Trim();
        if (trimmed.Contains("<tt", StringComparison.OrdinalIgnoreCase) || trimmed.Contains("<p begin=", StringComparison.OrdinalIgnoreCase))
        {
            var ttml = ParseTtml(trimmed);
            if (ttml.Count > 0) return MergeTranslations(ttml, rawTranslation);
        }
        if (trimmed.Contains("](", StringComparison.Ordinal) && YrcWordRegex().IsMatch(trimmed))
        {
            var yrc = ParseYrc(trimmed, rawTranslation);
            if (yrc.Count > 0) return yrc;
        }
        return MergeTranslations(ParseLrc(trimmed), rawTranslation);
    }

    public static List<RichLyricLine> ParseLrc(string raw)
    {
        var output = new List<RichLyricLine>();
        var rows = raw.Replace("\r\n", "\n").Split('\n', StringSplitOptions.RemoveEmptyEntries);
        foreach (var rawRow in rows)
        {
            var row = rawRow.Trim();
            if (row.Length == 0) continue;

            if (row.Contains('<'))
            {
                var sMatches = SyllableTagRegex().Matches(row);
                if (sMatches.Count > 1)
                {
                    var syls = new List<LyricSyllable>(sMatches.Count);
                    var sb = new StringBuilder();
                    foreach (Match m in sMatches)
                    {
                        var tMs = ParseMinSecMs(m.Groups[1].Value, m.Groups[2].Value, m.Groups[3].Value);
                        var txt = m.Groups[4].Value;
                        if (txt.Length == 0) continue;
                        syls.Add(new LyricSyllable(tMs, tMs + 400, txt));
                        sb.Append(txt);
                    }
                    if (syls.Count > 0)
                    {
                        for (int i = 0; i < syls.Count - 1; i++)
                            syls[i] = syls[i] with { EndMs = Math.Max(syls[i].StartMs + 50, syls[i + 1].StartMs) };
                        var full = sb.ToString().Trim();
                        if (full.Length > 0 && full != "//")
                            output.Add(new RichLyricLine(syls[0].StartMs, syls[^1].EndMs, full, null, syls));
                        continue;
                    }
                }
            }

            var matches = LrcTagRegex().Matches(row);
            if (matches.Count == 0) continue;
            var content = LrcTagRegex().Replace(row, "").Trim();
            if (content.Length == 0 || content == "//") continue;
            foreach (Match m in matches)
            {
                var ms = ParseMinSecMs(m.Groups[1].Value, m.Groups[2].Value, m.Groups[3].Value);
                output.Add(new RichLyricLine(ms, ms + 3000, content, null, Array.Empty<LyricSyllable>()));
            }
        }

        output.Sort((a, b) => a.TimeMs.CompareTo(b.TimeMs));
        var merged = new List<RichLyricLine>(output.Count);
        foreach (var cur in output)
        {
            if (merged.Count > 0 && merged[^1].TimeMs == cur.TimeMs && string.IsNullOrWhiteSpace(merged[^1].Translation) && merged[^1].Text != cur.Text)
                merged[^1] = merged[^1] with { Translation = cur.Text };
            else
                merged.Add(cur);
        }
        return merged;
    }

    public static List<RichLyricLine> ParseYrc(string raw, string? rawTranslation = null)
    {
        var output = new List<RichLyricLine>();
        foreach (var rawRow in raw.Replace("\r\n", "\n").Split('\n', StringSplitOptions.RemoveEmptyEntries))
        {
            var m = YrcLineRegex().Match(rawRow.Trim());
            if (!m.Success) continue;
            long start = long.Parse(m.Groups[1].Value, CultureInfo.InvariantCulture);
            long dur = long.Parse(m.Groups[2].Value, CultureInfo.InvariantCulture);
            var wMatches = YrcWordRegex().Matches(m.Groups[3].Value);
            if (wMatches.Count == 0) continue;

            var syls = new List<LyricSyllable>(wMatches.Count);
            var sb = new StringBuilder();
            foreach (Match wm in wMatches)
            {
                long st = long.Parse(wm.Groups[1].Value, CultureInfo.InvariantCulture);
                long du = long.Parse(wm.Groups[2].Value, CultureInfo.InvariantCulture);
                var txt = wm.Groups[3].Value;
                if (txt.Length == 0) continue;
                syls.Add(new LyricSyllable(st, st + Math.Max(40, du), txt));
                sb.Append(txt);
            }
            var full = sb.ToString().Trim();
            if (full.Length > 0)
                output.Add(new RichLyricLine(start, start + dur, full, null, syls));
        }
        output.Sort((a, b) => a.TimeMs.CompareTo(b.TimeMs));
        return MergeTranslations(output, rawTranslation);
    }

    public static List<RichLyricLine> ParseTtml(string xmlText)
    {
        var output = new List<RichLyricLine>();
        try
        {
            var doc = XDocument.Parse(xmlText);
            foreach (var p in doc.Descendants().Where(e => e.Name.LocalName.Equals("p", StringComparison.OrdinalIgnoreCase)))
            {
                long pBegin = ParseTtmlTime(p.Attribute("begin")?.Value);
                long pEnd = ParseTtmlTime(p.Attribute("end")?.Value);
                var syls = new List<LyricSyllable>();
                var sb = new StringBuilder();
                string? trans = null;

                foreach (var node in p.Nodes())
                {
                    if (node is XElement span && span.Name.LocalName.Equals("span", StringComparison.OrdinalIgnoreCase))
                    {
                        var role = span.Attributes().FirstOrDefault(a => a.Name.LocalName.Equals("role", StringComparison.OrdinalIgnoreCase))?.Value ?? "";
                        if (role.Equals("x-translation", StringComparison.OrdinalIgnoreCase))
                        {
                            trans = span.Value.Trim();
                            continue;
                        }
                        if (role.Equals("x-roman", StringComparison.OrdinalIgnoreCase)) continue;
                        var txt = span.Value;
                        if (txt.Length == 0) continue;
                        long sBegin = ParseTtmlTime(span.Attribute("begin")?.Value);
                        long sEnd = ParseTtmlTime(span.Attribute("end")?.Value);
                        if (sEnd > sBegin || sBegin > 0)
                            syls.Add(new LyricSyllable(sBegin, Math.Max(sBegin + 50, sEnd), txt));
                        sb.Append(txt);
                    }
                    else if (node is XText xt)
                    {
                        sb.Append(xt.Value);
                    }
                }

                var full = sb.ToString().Trim();
                if (full.Length == 0) continue;
                if (pBegin == 0 && syls.Count > 0) pBegin = syls[0].StartMs;
                if (pEnd <= pBegin) pEnd = syls.Count > 0 ? syls[^1].EndMs : pBegin + 3000;
                output.Add(new RichLyricLine(pBegin, pEnd, full, trans, syls));
            }
        }
        catch { }
        output.Sort((a, b) => a.TimeMs.CompareTo(b.TimeMs));
        return output;
    }

    private static List<RichLyricLine> MergeTranslations(List<RichLyricLine> main, string? rawTranslation)
    {
        if (main.Count == 0 || string.IsNullOrWhiteSpace(rawTranslation)) return main;
        var trans = ParseLrc(rawTranslation);
        if (trans.Count == 0) return main;
        for (int i = 0; i < main.Count; i++)
        {
            int best = -1;
            long bestDiff = 450;
            for (int j = 0; j < trans.Count; j++)
            {
                long diff = Math.Abs(trans[j].TimeMs - main[i].TimeMs);
                if (diff <= bestDiff) { bestDiff = diff; best = j; }
            }
            if (best >= 0 && trans[best].Text != main[i].Text)
                main[i] = main[i] with { Translation = trans[best].Text };
        }
        return main;
    }

    private static long ParseMinSecMs(string minS, string secS, string fracS)
    {
        long min = long.TryParse(minS, out var m) ? m : 0;
        long sec = long.TryParse(secS, out var s) ? s : 0;
        long ms = 0;
        if (!string.IsNullOrEmpty(fracS))
        {
            var padded = fracS.PadRight(3, '0')[..3];
            ms = long.TryParse(padded, out var f) ? f : 0;
        }
        return (min * 60 + sec) * 1000 + ms;
    }

    private static long ParseTtmlTime(string? raw)
    {
        if (string.IsNullOrWhiteSpace(raw)) return 0;
        var s = raw.Trim();
        if (s.EndsWith("ms", StringComparison.OrdinalIgnoreCase) && double.TryParse(s[..^2], CultureInfo.InvariantCulture, out var msVal))
            return (long)msVal;
        if (s.EndsWith('s') && !s.Contains(':') && double.TryParse(s[..^1], CultureInfo.InvariantCulture, out var secVal))
            return (long)(secVal * 1000);
        var parts = s.Split(':');
        if (parts.Length == 2 && long.TryParse(parts[0], out var m) && double.TryParse(parts[1], CultureInfo.InvariantCulture, out var sc))
            return m * 60000 + (long)(sc * 1000);
        if (parts.Length == 3 && long.TryParse(parts[0], out var h) && long.TryParse(parts[1], out var m3) && double.TryParse(parts[2], CultureInfo.InvariantCulture, out var sc3))
            return h * 3600000 + m3 * 60000 + (long)(sc3 * 1000);
        return double.TryParse(s, CultureInfo.InvariantCulture, out var plain) ? (long)(plain * 1000) : 0;
    }
}
