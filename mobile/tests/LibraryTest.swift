import Foundation
import ImageIO

@main struct Tests {
    static func main() throws {
        let base = URL(string: "http://127.0.0.1:5244")!
        func make(_ name: String, _ dir: Bool = false, size: Int64 = 123, mod: String = "2026-12-12T12:00:00Z") -> Entry {
            Entry(name: name, is_dir: dir, size: size, modified: mod, sign: "a+:b", folder: "/中文 #&%")
        }

        // Synthetic 128x96 HEVC still with a primary image, no camera metadata.
        let heic = Data(base64Encoded: "AAAAGGZ0eXBoZWljAAAAAG1pZjFoZWljAAABPW1ldGEAAAAAAAAAIWhkbHIAAAAAAAAAAHBpY3QAAAAAAAAAAAAAAAAAAAAADnBpdG0AAAAAAAEAAAAeaWxvYwAAAABEAAABAAEAAAABAAABXQAAAG8AAAAmaWluZgAAAAAAAQAAABhpbmZlAgAAAAABAABodmMxaW1nAAAAAL5pcHJwAAAAoGlwY28AAAB0aHZjQwEECAAAAJ+oAAAAAB7wAPz9+PgAAA8DoAABABdAAQwB//8ECAAAAwCfqAAAAwAAHroCQKEAAQAoQgEBBAgAAAMAn6gAAAMAAB6gECBhZbqSTK8BaAgAAAMACAAAAwDIQKIAAQAHRAHBcrAiQAAAABRpc3BlAAAAAAAAAIAAAABgAAAAEHBpeGkAAAAAAwgICAAAABZpcG1hAAAAAAAAAAEAAQOBAgMAAAB3bWRhdAAAABdAAQwB//8ECAAAAwCfqAAAAwAAHroCQAAAAChCAQEECAAAAwCfqAAAAwAAHqAQIGFlupJMrwFoCAAAAwAIAAADAMhAAAAAB0QBwXKwIkAAAAAZKAGveOsCAYXd4f/cKqXcJ1RUYR7klybHEg==")!
        let decoded = DriveImage.decode(heic, edge: 2800, whole: true, large: true)
        precondition(decoded?.width == 128 && decoded?.height == 96)
        print("HEIC primary image decoded at 128x96")
        let entry = make("IMG_20231215_123456.HEIC")
        precondition(entry.day == "2023-12-15")
        let motion = make("img_20231215_123456.MOV", size: 22*1024*1024)
        precondition(motion.liveMotion && entry.photo && entry.stem == motion.stem)
        var foreignMotion = motion
        foreignMotion.folder = "/other"
        precondition(entry.stem != foreignMotion.stem)
        let url = entry.proxy(base)
        precondition(url.path == "/p" + entry.id && url.absoluteString.contains("a%2B:b"))

        var thumb = entry
        thumb.thumb = "/d/album/.thumbnails/photo.webp"
        precondition(thumb.thumbnail(base)?.host == "127.0.0.1")
        for untrusted in ["//example.net/d/x", "http://127.0.0.1:80/d/x", "/api/me", "data:text/plain,x"] {
            thumb.thumb = untrusted
            precondition(thumb.thumbnail(base) == nil)
        }

        let matches = (0..<101).map { make("image-\($0).jpg") }
        let later = [make("000", true), make("aaa.jpg")]
        for option in FileSortOption.allCases {
            for desc in [true, false] {
                let ordered = MobileSidecarAnalysis.ordered(matches + later, visible: matches + later,
                    ends: [101,103], by: option, descending: desc)
                precondition(Array(ordered.prefix(101)) == MobileSidecarAnalysis.sort(matches, by: option, descending: desc))
                precondition(Array(ordered.suffix(2)) == later)
            }
        }
        print("Stable file pagination in both sort directions passed")
        let firstPage = SearchResults(previous: [], page: 1, received: Array(matches.prefix(100)), total: 101)
        precondition(firstPage.nextPage == 2 && firstPage.items.count == 100)
        let lastPage = SearchResults(previous: firstPage.items, page: 2, received: Array(matches.suffix(2)), total: 101)
        precondition(lastPage.items == matches && lastPage.nextPage == nil)
        let repeated = SearchResults(previous: matches, page: 3, received: matches, total: nil)
        precondition(repeated.nextPage == nil && repeated.items == matches)
        let newQuery = SearchResults(previous: matches, page: 1, received: [entry], total: 1)
        precondition(newQuery.items == [entry] && newQuery.nextPage == nil)
        print("Search pagination, overlapping results, repeated page and query reset passed")

        // Cursor & Live Photo grouping
        var state = Cursor(root: "/中文 #&%")
        state.accept(Page(content: [make("dir", true), entry, make("@eaDir", true)], total: 101))
        precondition(state.page == 2 && state.queue.count == 2)
        state.accept(Page(content: [make("IMG_20231215_123456.mov"), make("holiday.mp4")], total: 101))
        precondition(state.page == 1 && state.queue == ["/中文 #&%/dir"])
        precondition(state.movies[entry.stem] != nil && state.sections.count == 2 && state.sections[0].1.count == 1)
        state.accept(Page(content: nil, total: 0))
        precondition(state.queue.isEmpty)

        // Sidecar pairing (video + NFO + poster + -thumb) & sorting tests
        let vid = make("Movie.2026.mp4", false, size: 5000, mod: "2026-12-10T10:00:00Z")
        let nfo = make("Movie.2026.nfo", false, size: 120)
        let poster = make("Movie.2026-poster.jpg", false, size: 800)
        let thumbImg = make("Movie.2026-thumb.jpg", false, size: 300)
        let clip = make("Clip.mkv", false, size: 2000, mod: "2026-12-18T10:00:00Z")
        let clipThumb = make("Clip-thumb.jpg", false, size: 250)
        let folder = make("ZFolder", true, size: 0)

        let analyzed = MobileSidecarAnalysis.analyze([vid, nfo, poster, thumbImg, clip, clipThumb, folder])
        precondition(analyzed.posterByVideoID[vid.id]?.name == "Movie.2026-poster.jpg")
        precondition(analyzed.posterByVideoID[clip.id]?.name == "Clip-thumb.jpg")
        precondition(analyzed.hiddenCount == 4)
        precondition(analyzed.visibleItems.count == 3)

        let sortedBySize = MobileSidecarAnalysis.sort(analyzed.visibleItems, by: .size, descending: true)
        precondition(sortedBySize[0].is_dir && sortedBySize[1].name == "Movie.2026.mp4" && sortedBySize[2].name == "Clip.mkv")

        let sortedByMod = MobileSidecarAnalysis.sort(analyzed.visibleItems, by: .modified, descending: true)
        precondition(sortedByMod[0].is_dir && sortedByMod[1].name == "Clip.mkv" && sortedByMod[2].name == "Movie.2026.mp4")

        print("Library paging, dates, Live Photo grouping, sidecar pairing, sorting and signed URLs passed")
    }
}
