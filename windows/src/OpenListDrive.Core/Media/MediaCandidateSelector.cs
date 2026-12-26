using System.Text.Json.Nodes;
using System.Text;
using FuzzySharp;

namespace OpenListDrive.Core.Media;

/// Rank declared titles, not plot summaries or provider popularity.
/// Explicit IDs bypass ranking. Unknown translations stay available in manual search.
public static class MediaCandidateSelector
{
    private static string Key(string value) =>
        string.Concat(value.Normalize(NormalizationForm.FormKC).Where(char.IsLetterOrDigit)).ToUpperInvariant();

    public static JsonObject? Best(JsonArray? hits, string query, int? year)
    {
        if (hits == null || string.IsNullOrWhiteSpace(query)) return null;
        string wanted = Key(query);
        if (wanted.Length == 0) return null;
        JsonObject? best = null;
        int highest = -1;
        foreach (var hit in hits.OfType<JsonObject>())
        {
            var score = 0;
            foreach (var field in new[] { "name_cn", "name", "original_name", "title", "original_title" })
            {
                if (hit[field] is not JsonValue v || !v.TryGetValue<string>(out var title) || string.IsNullOrWhiteSpace(title)) continue;
                var candidate = Key(title);
                if (candidate.Length == 0) continue;
                var ratio = Fuzz.Ratio(wanted, candidate);
                if (wanted == candidate)
                    ratio = 100;
                else if (wanted.Length >= 2 && (candidate.Contains(wanted, StringComparison.Ordinal) || wanted.Contains(candidate, StringComparison.Ordinal)))
                {
                    var shorter = Math.Min(wanted.Length, candidate.Length);
                    var longer = Math.Max(wanted.Length, candidate.Length);
                    if (shorter * 2 >= longer)
                        ratio = Math.Max(ratio, 88);
                }
                score = Math.Max(score, ratio);
            }
            // Avoid automatically writing a different show to the user's library.
            if (score < (wanted.Length <= 3 ? 88 : 74)) continue;
            var date = (hit["release_date"] ?? hit["first_air_date"] ?? hit["date"])?.ToString();
            if (year.HasValue && date?.Length >= 4 && int.TryParse(date[..4], out var actual))
            {
                if (Math.Abs(actual - (long)year.Value) > 1) continue;
                score += actual == year.Value ? 15 : -5;
            }
            if (score > highest) { highest = score; best = hit; }
        }
        return best;
    }
}
