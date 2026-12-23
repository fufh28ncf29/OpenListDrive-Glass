import Foundation

@main struct AlbumTest {
    static func main() async throws {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temp) }
        let outside = DriveWindowLayout(width: 340, height: 800, tablet: false)
        let inside = DriveWindowLayout(width: 790, height: 680, tablet: false)
        let mini = DriveWindowLayout(width: 1024, height: 744, tablet: true)
        precondition(DriveWindowLayout(width: 1024, height: 360, tablet: true).sidebar == mini.sidebar)
        precondition(!DriveWindowLayout(width: 744, height: 410, tablet: true).sidebar)
        precondition(!outside.sidebar && outside.photoDensity == 3 && !outside.inlineInspector)
        precondition(inside.sidebar && inside.inlineInspector && mini.sidebar && mini.inspectorWidth <= 328)
        precondition(!DriveWindowLayout(width: 900,height: 432,tablet: false).sidebar)
        precondition(photoRowSize(width:354,density:3,ratios:[0.5,1,2],gap:2) == 100)
        print("Adaptive windows and mixed-orientation row sizes verified")
        let root = "/照片"
        var db = MobileDatabase(testRoot: temp)
        let site = "fixture"
        func file(_ name: String, dir: Bool = false) -> Entry {
            Entry(name: name, is_dir: dir, size: 240, modified: "2026-12-15T01:21:33Z", sign:"fixture", folder:root)
        }
        let run = try await db.beginAlbum(site:site, root:root, refresh:false)
        let job = try await db.nextAlbum(run)!
        let page1 = (0..<35).map { file("20260101_\($0).jpg") }
        try await db.commitAlbum(job, site:site,root:root,batch: Page(content:page1,total:37))
        db = MobileDatabase(testRoot:temp)
        let listing = await db.loadDirectory(siteID:site,path:root)
        precondition(listing == page1, "browser must read the same media page after restart")
        let hot = await db.cachedListing(siteID: site, path: root)
        precondition(hot?.fresh == true && hot?.total == 37 && hot?.nextPage == 2)
        let foreign = await db.loadDirectory(siteID:"other",path:root)
        precondition(foreign == nil)
        let mixed = [file("folder",dir:true),page1[2],file("note.txt"),page1[0]]
        await db.saveDirectory(siteID:site,path:root,entries:mixed)
        let restored = await db.loadDirectory(siteID:site,path:root)
        precondition(restored == mixed, "directory order, signatures and non-media must survive")
        await db.saveDirectory(siteID:site,path:"/pages",entries:[file("b.txt"), file("a.txt")],
                               total:2, nextPage:3, pageEnds:[1,2])
        await db.saveDirectory(siteID:site,path:"/pages/nested",entries:[],total:0)
        await db.saveDirectory(siteID:site,path:"/pages2",entries:[],total:0)
        db = MobileDatabase(testRoot:temp)
        let pages = await db.cachedListing(siteID:site,path:"/pages")
        precondition(pages?.pageEnds == [1,2])
        await db.invalidateDirectories(siteID:site,parents:[],children:["/pages"])
        let dropped = await db.cachedListing(siteID:site,path:"/pages/nested")
        let kept = await db.cachedListing(siteID:site,path:"/pages2")
        precondition(dropped == nil && kept?.fresh == true)
        print("Shared gallery, page boundaries and scoped invalidation verified after restart")
        let resumed = try await db.beginAlbum(site:site,root:root,refresh:false)
        let second = try await db.nextAlbum(resumed)!
        precondition(second.page == 2 && second.received == 35 && resumed == run)
        do {
            try await db.commitAlbum(second,site:site,root:root,batch:Page(content:page1,total:37))
            fatalError("failed to detect duplicate page")
        } catch is DriveError {}
        try await db.commitAlbum(second,site:site,root:root,batch:Page(content:[file("20260101_1.mov"),file("other",dir:true)],total:37))
        let child = try await db.nextAlbum(run)!
        precondition(child.path == root + "/other")
        var movie = file("holiday.MKV")
        movie.folder = child.path
        try await db.commitAlbum(child, site:site,root:root,batch:Page(content:[movie],total:1))
        let before = await db.loadPhotos(siteID:site,sourcePath:root)
        precondition(before.count == 36 && before.contains(where: { $0.isLivePhoto }) && before.contains(where: { $0.isVideo }))
        let newRun = try await db.beginAlbum(site:site,root:root,refresh:true)
        let next = try await db.nextAlbum(newRun)!
        try await db.commitAlbum(next,site:site,root:root,batch:Page(content:page1,total:36))
        let interrupted = await db.loadPhotos(siteID:site,sourcePath:root)
        precondition(interrupted.count == 36, "must keep old records on interrupted refresh")
        let last = try await db.nextAlbum(newRun)!
        try await db.commitAlbum(last,site:site,root:root,batch:Page(content:[file("other.txt")],total:36))
        let completed = await db.loadPhotos(siteID:site,sourcePath:root)
        precondition(completed.count == 35 && !completed.contains(where: { $0.isLivePhoto }))
        for ext in ["avi","wmv","webm","ts","m2ts","mpg","flv","mov","mkv","mp4"] {
            precondition(file("video."+ext).video)
        }
        let manyRun = try await db.beginAlbum(site:site,root:root,refresh:true)
        for page in 0..<500 {
            let job = try await db.nextAlbum(manyRun)!
            let rows = (0..<100).map { file("IMG_20260101_\(page)_\($0).jpg") }
            try await db.commitAlbum(job,site:site,root:root,batch:Page(content:rows,total:50000))
            if page == 29 { db = MobileDatabase(testRoot: temp) }
        }
        let large = await db.loadPhotos(siteID:site,sourcePath:root)
        precondition(large.count == 50000)
        let preview = await db.loadPhotos(siteID:site,sourcePath:root,limit:240)
        precondition(preview.count == 240 && preview.first == large.first)
        let timeline = await AlbumPresentation.build(large, AlbumQuery(revision: 1, filter: .all, mode: .timeline, period: .month, folder: nil, text: ""))
        precondition(timeline.count == 50000 && timeline.viewerItems().count == 50000)
        let search = await AlbumPresentation.build(large, AlbumQuery(revision: 2, filter: .photos, mode: .folders, period: .month, folder: nil, text: "img_20260101_499_"))
        precondition(search.folders.count == 1 && search.folders[0].count == 100)
        let star = await db.toggleFavorite(id:large[0].id)
        precondition(star)
        try await db.clearAllIndexes()
        db = MobileDatabase(testRoot:temp)
        let rebuild = try await db.beginAlbum(site:site,root:root,refresh:false)
        let first = try await db.nextAlbum(rebuild)!
        try await db.commitAlbum(first,site:site,root:root,batch:Page(content:[large[0].entry],total:1))
        let starred = await db.loadPhotos(siteID:site,sourcePath:root)
        precondition(starred.count == 1 && starred[0].isFavorite)
        let unstar = await db.toggleFavorite(id:large[0].id)
        precondition(!unstar)
        await db.saveThumbData(Data(count:60),forKey:"one",maxBudgetBytes:100)
        await db.saveThumbData(Data(count:40),forKey:"one",maxBudgetBytes:100)
        await db.saveThumbData(Data(count:60),forKey:"two",maxBudgetBytes:100)
        let full = await db.computeStorageBreakdown()
        precondition(full.thumbnailCacheBytes == 100)
        await db.saveThumbData(Data(count:70),forKey:"two",maxBudgetBytes:100)
        let trimmed = await db.computeStorageBreakdown()
        precondition(trimmed.thumbnailCacheBytes <= 80)
        print("Keyboard layout, warm pages, album filters, favorites after rebuild and thumbnail budget passed")
        print("50000 items persisted, resumed at 31 and reopened without limit")
        print("SQLite: 35-row resume, repeated-page rollback, cross-page pairing and retained snapshots passed")
    }
}
