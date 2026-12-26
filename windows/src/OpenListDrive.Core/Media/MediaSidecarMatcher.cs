using OpenListDrive.Core.Models;

namespace OpenListDrive.Core.Media;

public sealed record MediaSidecarPairing(
    string VideoPath,
    RemoteFileItem PosterItem,
    RemoteFileItem? NfoItem,
    IReadOnlyList<RemoteFileItem> HiddenItems);

public sealed class MediaSidecarAnalysis
{
    public IReadOnlyList<RemoteFileItem> VisibleItems { get; }
    public IReadOnlyDictionary<string, MediaSidecarPairing> PairingsByVideoPath { get; }
    public IReadOnlySet<string> HiddenSidecarPaths { get; }
    public int HiddenCount => HiddenSidecarPaths.Count;

    public MediaSidecarAnalysis(
        IReadOnlyList<RemoteFileItem> visibleItems,
        IReadOnlyDictionary<string, MediaSidecarPairing> pairingsByVideoPath,
        IReadOnlySet<string> hiddenSidecarPaths)
    {
        VisibleItems = visibleItems;
        PairingsByVideoPath = pairingsByVideoPath;
        HiddenSidecarPaths = hiddenSidecarPaths;
    }

    public RemoteFileItem? PosterForVideo(string videoPath)
        => PairingsByVideoPath.TryGetValue(videoPath, out var p) ? p.PosterItem : null;

    public RemoteFileItem? NfoForVideo(string videoPath)
        => PairingsByVideoPath.TryGetValue(videoPath, out var p) ? p.NfoItem : null;
}

/// <summary>
/// 100% parity with macOS MediaSidecarMatcher:
/// Pairs videos with same-stem `.nfo`, `-poster`, `-cover`, and `-thumb` sidecars so:
/// 1. Videos render the lightweight poster/thumb image directly (skipping expensive frame extraction)
/// 2. Paired `.nfo`, poster, and `-thumb` sidecars are automatically hidden for a clean library view
/// 3. Camera roll safety: plain IMG_001.MOV + IMG_001.JPG without `.nfo` or `-thumb` stays visible!
/// </summary>
public static class MediaSidecarMatcher
{
    public static readonly HashSet<string> VideoExtensions = new(StringComparer.OrdinalIgnoreCase)
    {
        "mp4", "mov", "m4v", "mkv", "avi", "ts", "webm", "m3u8",
        "mpg", "mpeg", "flv", "mts", "m2ts", "3gp", "wmv", "rmvb", "strm"
    };

    public static readonly HashSet<string> ImageExtensions = new(StringComparer.OrdinalIgnoreCase)
    {
        "jpg", "jpeg", "png", "webp", "avif", "heic", "heif", "bmp", "tif", "tiff"
    };

    private static readonly string[] ImagePriority = ["jpg", "jpeg", "webp", "png", "avif", "heic"];

    public static bool IsLiveMotion(RemoteFileItem item) =>
        !item.IsDir && item.Size is > 0 and <= 64 * 1024 * 1024 &&
        Path.GetExtension(item.Name).Equals(".mov", StringComparison.OrdinalIgnoreCase);

    public static bool IsLivePair(RemoteFileItem image, RemoteFileItem other) =>
        !image.IsDir && IsPosterImageFileName(image.Name) && IsLiveMotion(other) &&
        string.Equals(image.ParentPath, other.ParentPath, StringComparison.Ordinal) &&
        string.Equals(Path.GetFileNameWithoutExtension(image.Name),
                      Path.GetFileNameWithoutExtension(other.Name), StringComparison.OrdinalIgnoreCase);

    public static bool IsVideoFileName(string name)
        => VideoExtensions.Contains(GetExtensionWithoutDot(name));

    public static bool IsPosterImageFileName(string name)
        => ImageExtensions.Contains(GetExtensionWithoutDot(name));

    public static MediaSidecarAnalysis Analyze(
        IReadOnlyList<RemoteFileItem> items,
        bool enabled = true,
        bool hideMatchedSidecars = true)
    {
        if (!enabled || items.Count == 0)
        {
            return new MediaSidecarAnalysis(items, new Dictionary<string, MediaSidecarPairing>(), new HashSet<string>());
        }

        var files = items.Where(i => !i.IsDir).ToList();
        var videos = files.Where(i => IsVideoFileName(i.Name)).ToList();

        var nfoByStem = new Dictionary<string, RemoteFileItem>(StringComparer.OrdinalIgnoreCase);
        var imagesByStem = new Dictionary<string, List<RemoteFileItem>>(StringComparer.OrdinalIgnoreCase);

        foreach (var file in files)
        {
            var ext = GetExtensionWithoutDot(file.Name);
            var stem = Path.GetFileNameWithoutExtension(file.Name);
            if (ext.Equals("nfo", StringComparison.OrdinalIgnoreCase))
            {
                nfoByStem[stem] = file;
            }
            else if (ImageExtensions.Contains(ext))
            {
                if (!imagesByStem.TryGetValue(stem, out var list))
                {
                    list = [];
                    imagesByStem[stem] = list;
                }
                list.Add(file);
            }
        }

        var pairings = new Dictionary<string, MediaSidecarPairing>(StringComparer.Ordinal);
        var hiddenPaths = new HashSet<string>(StringComparer.Ordinal);

        // Hide Kodi/Emby/Jellyfin show-root metadata files (`tvshow.nfo`, `poster.*`, `fanart.*`, `backdrop.*`, `clearlogo.*`)
        // when Cinema Hub wrote them back to a TV series or movie folder so File Management stays spotless!
        var hasSeriesRootNfo = nfoByStem.ContainsKey("tvshow") || nfoByStem.ContainsKey("movie");
        if (hasSeriesRootNfo && (videos.Count > 0 || items.Any(i => i.IsDir)))
        {
            if (nfoByStem.TryGetValue("tvshow", out var tvNfo)) hiddenPaths.Add(tvNfo.Path);
            if (nfoByStem.TryGetValue("movie", out var mvNfo)) hiddenPaths.Add(mvNfo.Path);
            foreach (var img in CollectImages(imagesByStem, ["poster", "folder", "cover", "fanart", "backdrop", "clearlogo", "logo", "banner"]))
                hiddenPaths.Add(img.Path);
            foreach (var kv in imagesByStem)
            {
                if (kv.Key.StartsWith("season", StringComparison.OrdinalIgnoreCase) &&
                    kv.Key.EndsWith("-poster", StringComparison.OrdinalIgnoreCase))
                {
                    foreach (var img in kv.Value) hiddenPaths.Add(img.Path);
                }
            }
        }

        if (videos.Count == 0)
        {
            IReadOnlyList<RemoteFileItem> rootVisible = (hideMatchedSidecars && hiddenPaths.Count > 0)
                ? items.Where(i => !hiddenPaths.Contains(i.Path)).ToList()
                : items;
            return new MediaSidecarAnalysis(rootVisible, pairings, hiddenPaths);
        }

        var singleVideoDir = videos.Count == 1;

        foreach (var video in videos)
        {
            var stem = Path.GetFileNameWithoutExtension(video.Name);
            nfoByStem.TryGetValue(stem, out var matchedNfo);
            if (matchedNfo is null && singleVideoDir)
            {
                if (!nfoByStem.TryGetValue("movie", out matchedNfo))
                    nfoByStem.TryGetValue("tvshow", out matchedNfo);
            }

            string[] explicitPosterStems = [$"{stem}-poster", $"{stem}_poster", $"{stem}.poster"];
            string[] explicitCoverStems = [$"{stem}-cover", $"{stem}_cover", $"{stem}.cover"];
            string[] explicitThumbStems = [$"{stem}-thumb", $"{stem}_thumb", $"{stem}.thumb"];
            var explicitAllStems = explicitPosterStems.Concat(explicitCoverStems).Concat(explicitThumbStems).ToArray();

            var explicitPosters = CollectImages(imagesByStem, explicitPosterStems);
            var explicitCovers = CollectImages(imagesByStem, explicitCoverStems);
            var explicitThumbs = CollectImages(imagesByStem, explicitThumbStems);
            var sameStemImages = imagesByStem.TryGetValue(stem, out var ss) ? ss : [];
            var singleFolderImages = singleVideoDir ? CollectImages(imagesByStem, ["poster", "folder", "cover"]) : [];

            RemoteFileItem? chosen =
                PreferredImage(explicitPosters)
                ?? (matchedNfo is not null ? PreferredImage(sameStemImages) : null)
                ?? PreferredImage(explicitCovers)
                ?? PreferredImage(explicitThumbs)
                ?? (matchedNfo is not null ? PreferredImage(singleFolderImages) : null);

            if (chosen is null) continue;

            var sidecars = new List<RemoteFileItem> { chosen };
            if (matchedNfo is not null) sidecars.Add(matchedNfo);
            sidecars.AddRange(CollectImages(imagesByStem, explicitAllStems));
            if (matchedNfo is not null)
            {
                sidecars.AddRange(sameStemImages);
                sidecars.AddRange(singleFolderImages);
            }

            var seen = new HashSet<string>(StringComparer.Ordinal);
            var uniqueHidden = sidecars.Where(s => seen.Add(s.Path)).ToList();

            pairings[video.Path] = new MediaSidecarPairing(video.Path, chosen, matchedNfo, uniqueHidden);
            foreach (var h in uniqueHidden) hiddenPaths.Add(h.Path);
        }

        IReadOnlyList<RemoteFileItem> visible = (hideMatchedSidecars && hiddenPaths.Count > 0)
            ? items.Where(i => !hiddenPaths.Contains(i.Path)).ToList()
            : items;

        return new MediaSidecarAnalysis(visible, pairings, hiddenPaths);
    }

    private static List<RemoteFileItem> CollectImages(Dictionary<string, List<RemoteFileItem>> map, IEnumerable<string> stems)
    {
        var result = new List<RemoteFileItem>();
        foreach (var s in stems)
        {
            if (map.TryGetValue(s, out var list))
                result.AddRange(list);
        }
        return result;
    }

    private static RemoteFileItem? PreferredImage(IReadOnlyList<RemoteFileItem> candidates)
    {
        if (candidates.Count == 0) return null;
        return candidates.MinBy(c =>
        {
            var ext = GetExtensionWithoutDot(c.Name).ToLowerInvariant();
            var idx = Array.IndexOf(ImagePriority, ext);
            return idx >= 0 ? idx : int.MaxValue;
        });
    }

    private static string GetExtensionWithoutDot(string name)
    {
        var ext = Path.GetExtension(name);
        return ext.StartsWith('.') ? ext[1..] : ext;
    }
}
