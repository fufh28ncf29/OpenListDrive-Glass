import Foundation

/// Pairing information for a video file that has matching poster/thumbnail artwork
/// (and optionally `.nfo` metadata) in the same directory (Kodi / Jellyfin / Emby / Plex / yt-dlp conventions).
public struct MediaSidecarPairing: Sendable, Hashable {
    public let videoPath: String
    public let posterItem: RemoteFileItem
    public let nfoItem: RemoteFileItem?
    public let hiddenItems: [RemoteFileItem]

    public init(
        videoPath: String,
        posterItem: RemoteFileItem,
        nfoItem: RemoteFileItem?,
        hiddenItems: [RemoteFileItem] = []
    ) {
        self.videoPath = videoPath
        self.posterItem = posterItem
        self.nfoItem = nfoItem
        self.hiddenItems = hiddenItems
    }
}

/// Result of analyzing a directory listing for paired video + `.nfo` + poster/thumb sidecar files.
public struct MediaSidecarAnalysis: Sendable {
    public let visibleItems: [RemoteFileItem]
    public let pairingsByVideoPath: [String: MediaSidecarPairing]
    public let hiddenSidecarPaths: Set<String>

    public var hiddenCount: Int { hiddenSidecarPaths.count }

    public func poster(forVideoPath path: String) -> RemoteFileItem? {
        pairingsByVideoPath[path]?.posterItem
    }

    public func nfo(forVideoPath path: String) -> RemoteFileItem? {
        pairingsByVideoPath[path]?.nfoItem
    }
}

/// Matches videos with same-stem `.nfo`, poster, and `-thumb` sidecar files so the UI can:
/// 1. Render the crisp poster/thumb image directly (skipping expensive video frame extraction)
/// 2. Automatically hide all paired `.nfo`, poster, and `-thumb` sidecar files for a clean media view.
public enum MediaSidecarMatcher {
    public static let videoExtensions: Set<String> = [
        "mp4", "mov", "m4v", "mkv", "avi", "ts", "webm", "m3u8",
        "mpg", "mpeg", "flv", "mts", "m2ts", "3gp", "wmv", "rmvb", "strm"
    ]

    public static let imageExtensions: Set<String> = [
        "jpg", "jpeg", "png", "webp", "avif", "heic", "bmp", "tif", "tiff"
    ]

    public static func isVideoFileName(_ name: String) -> Bool {
        let ext = (name as NSString).pathExtension.lowercased()
        return videoExtensions.contains(ext)
    }

    public static func isPosterImageFileName(_ name: String) -> Bool {
        let ext = (name as NSString).pathExtension.lowercased()
        return imageExtensions.contains(ext)
    }

    public static func isNFOFileName(_ name: String) -> Bool {
        (name as NSString).pathExtension.lowercased() == "nfo"
    }

    /// Analyzes a single directory's items.
    ///
    /// Pairing triggers for a video file `VideoName.<ext>` (stem = `S`):
    /// 1. Explicit sidecar artwork exists (`S-poster.*`, `S_poster.*`, `S.poster.*`,
    ///    `S-thumb.*`, `S_thumb.*`, `S.thumb.*`, `S-cover.*`) — pairs & hides even without `.nfo`.
    /// 2. Matching `.nfo` (`S.nfo`, or `movie.nfo`/`tvshow.nfo` in a single-video folder) AND
    ///    a matching poster/thumb (`S.*`, `S-poster.*`, `S-thumb.*`, or single-video `poster.*`/`folder.*`/`cover.*`).
    ///
    /// Priority for choosing the displayed thumbnail:
    /// `S-poster` > `S` (when NFO present) > `S-cover` > `S-thumb` > single-video `poster`/`folder`/`cover`.
    /// All matched sidecars (`.nfo`, `-poster`, `-cover`, `-thumb`, and paired poster) for that video are hidden together.
    public static func analyze(
        _ items: [RemoteFileItem],
        enabled: Bool = true,
        hideMatchedSidecars: Bool = true
    ) -> MediaSidecarAnalysis {
        guard enabled, !items.isEmpty else {
            return MediaSidecarAnalysis(
                visibleItems: items,
                pairingsByVideoPath: [:],
                hiddenSidecarPaths: []
            )
        }

        let files = items.filter { !$0.isDir }
        let videos = files.filter { isVideoFileName($0.name) }

        var nfoByStem: [String: RemoteFileItem] = [:]
        var imagesByStem: [String: [RemoteFileItem]] = [:]

        for file in files {
            let ns = file.name as NSString
            let ext = ns.pathExtension.lowercased()
            let stem = ns.deletingPathExtension.lowercased()
            if ext == "nfo" {
                nfoByStem[stem] = file
            } else if imageExtensions.contains(ext) {
                imagesByStem[stem, default: []].append(file)
            }
        }

        var pairings: [String: MediaSidecarPairing] = [:]
        var hiddenPaths: Set<String> = []

        // Hide Kodi/Emby/Jellyfin series-root sidecars (`tvshow.nfo`, `poster.*`, `fanart.*`, `clearlogo.*`, `season*-poster.*`)
        let hasSeriesRootNfo = nfoByStem["tvshow"] != nil || nfoByStem["movie"] != nil
        if hasSeriesRootNfo && (!videos.isEmpty || items.contains(where: { $0.isDir })) {
            if let tvNfo = nfoByStem["tvshow"] { hiddenPaths.insert(tvNfo.path) }
            if let mvNfo = nfoByStem["movie"] { hiddenPaths.insert(mvNfo.path) }
            for key in ["poster", "folder", "cover", "fanart", "backdrop", "clearlogo", "logo", "banner"] {
                for img in imagesByStem[key] ?? [] { hiddenPaths.insert(img.path) }
            }
            for (k, list) in imagesByStem where k.hasPrefix("season") && k.hasSuffix("-poster") {
                for img in list { hiddenPaths.insert(img.path) }
            }
        }

        guard !videos.isEmpty else {
            let rootVisible = (hideMatchedSidecars && !hiddenPaths.isEmpty)
                ? items.filter { !hiddenPaths.contains($0.path) }
                : items
            return MediaSidecarAnalysis(
                visibleItems: rootVisible,
                pairingsByVideoPath: pairings,
                hiddenSidecarPaths: hiddenPaths
            )
        }

        let singleVideoDir = videos.count == 1

        for video in videos {
            let stem = (video.name as NSString).deletingPathExtension.lowercased()

            let matchedNFO: RemoteFileItem? =
                nfoByStem[stem]
                ?? (singleVideoDir ? (nfoByStem["movie"] ?? nfoByStem["tvshow"]) : nil)

            // Explicit media-library sidecar stems (safe to pair & hide even without .nfo)
            let explicitPosterStems = ["\(stem)-poster", "\(stem)_poster", "\(stem).poster"]
            let explicitCoverStems = ["\(stem)-cover", "\(stem)_cover", "\(stem).cover"]
            let explicitThumbStems = ["\(stem)-thumb", "\(stem)_thumb", "\(stem).thumb"]
            let explicitAllStems = explicitPosterStems + explicitCoverStems + explicitThumbStems

            let explicitPosters = explicitPosterStems.flatMap { imagesByStem[$0] ?? [] }
            let explicitCovers = explicitCoverStems.flatMap { imagesByStem[$0] ?? [] }
            let explicitThumbs = explicitThumbStems.flatMap { imagesByStem[$0] ?? [] }
            let sameStemImages = imagesByStem[stem] ?? []
            let singleFolderImages = singleVideoDir
                ? (["poster", "folder", "cover"].flatMap { imagesByStem[$0] ?? [] })
                : []

            // Determine best display thumbnail in strict priority order
            var chosenThumb: RemoteFileItem?
            if let p = preferredImage(from: explicitPosters) {
                chosenThumb = p
            } else if matchedNFO != nil, let same = preferredImage(from: sameStemImages) {
                chosenThumb = same
            } else if let c = preferredImage(from: explicitCovers) {
                chosenThumb = c
            } else if let t = preferredImage(from: explicitThumbs) {
                chosenThumb = t
            } else if matchedNFO != nil, let folderImg = preferredImage(from: singleFolderImages) {
                chosenThumb = folderImg
            }

            guard let displayArtwork = chosenThumb else { continue }

            // Collect ALL sidecar files belonging to this video so nothing stray (like an extra -thumb) remains visible
            var sidecarsToHide: [RemoteFileItem] = [displayArtwork]
            if let nfo = matchedNFO {
                sidecarsToHide.append(nfo)
            }
            for s in explicitAllStems {
                if let list = imagesByStem[s] {
                    sidecarsToHide.append(contentsOf: list)
                }
            }
            if matchedNFO != nil {
                sidecarsToHide.append(contentsOf: sameStemImages)
                sidecarsToHide.append(contentsOf: singleFolderImages)
            }

            var seen = Set<String>()
            let uniqueHidden = sidecarsToHide.filter { seen.insert($0.path).inserted }

            pairings[video.path] = MediaSidecarPairing(
                videoPath: video.path,
                posterItem: displayArtwork,
                nfoItem: matchedNFO,
                hiddenItems: uniqueHidden
            )
            for h in uniqueHidden {
                hiddenPaths.insert(h.path)
            }
        }

        let visible: [RemoteFileItem]
        if hideMatchedSidecars && !hiddenPaths.isEmpty {
            visible = items.filter { !hiddenPaths.contains($0.path) }
        } else {
            visible = items
        }

        return MediaSidecarAnalysis(
            visibleItems: visible,
            pairingsByVideoPath: pairings,
            hiddenSidecarPaths: hiddenPaths
        )
    }

    private static func preferredImage(from candidates: [RemoteFileItem]) -> RemoteFileItem? {
        let priority = ["jpg", "jpeg", "webp", "png", "avif", "heic"]
        return candidates.min { a, b in
            let ea = (a.name as NSString).pathExtension.lowercased()
            let eb = (b.name as NSString).pathExtension.lowercased()
            let ia = priority.firstIndex(of: ea) ?? Int.max
            let ib = priority.firstIndex(of: eb) ?? Int.max
            return ia < ib
        }
    }
}
