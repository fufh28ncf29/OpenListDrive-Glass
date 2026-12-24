using System.Globalization;
using OpenListDrive.Core.Interop;

namespace OpenListDrive.Core.Media;

public enum TimelineGranularity
{
    Day = 0,
    Month = 1,
    Year = 2
}

public sealed record TimelineGroupSlice(
    string GroupKey,
    string Title,
    int StartIndex,
    int Count,
    IReadOnlyList<SharedCoreNativeBridge.JustifiedRowSpec> Rows);

/// <summary>
/// Shared Apple Photos / Immich style chronological timeline section engine.
/// Groups consecutive items by Day / Month / Year FIRST, then computes Flickr justified rows
/// independently inside each date group so photos from different days or months NEVER mix
/// into the same horizontal row.
/// </summary>
public static class TimelineSectionBuilder
{
    private static readonly string[] ChineseWeekdays = ["周日", "周一", "周二", "周三", "周四", "周五", "周六"];

    public static string FormatGroupKey(DateTimeOffset? takenAt, TimelineGranularity granularity)
    {
        if (takenAt is null || takenAt.Value.ToUnixTimeSeconds() <= 0)
            return "unknown";
        var local = takenAt.Value.ToLocalTime();
        return granularity switch
        {
            TimelineGranularity.Month => local.ToString("yyyy-MM", CultureInfo.InvariantCulture),
            TimelineGranularity.Year => local.ToString("yyyy", CultureInfo.InvariantCulture),
            _ => local.ToString("yyyy-MM-dd", CultureInfo.InvariantCulture)
        };
    }

    public static string FormatGroupTitle(DateTimeOffset? takenAt, TimelineGranularity granularity)
    {
        if (takenAt is null || takenAt.Value.ToUnixTimeSeconds() <= 0)
            return "未知日期";
        var local = takenAt.Value.ToLocalTime();
        return granularity switch
        {
            TimelineGranularity.Month => $"{local.Year}年{local.Month}月",
            TimelineGranularity.Year => $"{local.Year}年",
            _ => $"{local.Year}年{local.Month}月{local.Day}日 · {ChineseWeekdays[(int)local.DayOfWeek]}"
        };
    }

    public static string FormatScrubberLabel(DateTimeOffset? takenAt, TimelineGranularity granularity)
    {
        if (takenAt is null || takenAt.Value.ToUnixTimeSeconds() <= 0)
            return "未知日期";
        var local = takenAt.Value.ToLocalTime();
        return granularity switch
        {
            TimelineGranularity.Year => $"{local.Year}年",
            TimelineGranularity.Month => $"{local.Year}年{local.Month}月",
            _ => $"{local.Year}年{local.Month}月{local.Day}日"
        };
    }

    public static IReadOnlyList<TimelineGroupSlice> BuildGroupedRows(
        IReadOnlyList<DateTimeOffset?> dates,
        IReadOnlyList<double> aspects,
        TimelineGranularity granularity,
        double containerWidth,
        double targetRowHeight,
        double spacing = 3.0)
    {
        int n = Math.Min(dates.Count, aspects.Count);
        if (n <= 0) return Array.Empty<TimelineGroupSlice>();

        var result = new List<TimelineGroupSlice>();
        int start = 0;
        while (start < n)
        {
            var key = FormatGroupKey(dates[start], granularity);
            var title = FormatGroupTitle(dates[start], granularity);
            int end = start + 1;
            while (end < n && FormatGroupKey(dates[end], granularity) == key)
                end++;

            int count = end - start;
            var groupAspects = new double[count];
            for (int i = 0; i < count; i++)
                groupAspects[i] = aspects[start + i];

            var rows = SharedCoreNativeBridge.ComputeJustifiedRows(groupAspects, containerWidth, targetRowHeight, spacing);
            result.Add(new TimelineGroupSlice(key, title, start, count, rows));
            start = end;
        }
        return result;
    }
}
