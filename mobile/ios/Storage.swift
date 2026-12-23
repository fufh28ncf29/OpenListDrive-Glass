import Foundation
import SQLite3
import CryptoKit

private let SQLITE_TRANSIENT_IOS = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

struct MobileStorageBreakdown: Sendable, Hashable {
    var sqliteIndexBytes: Int64 = 0
    var thumbnailCacheBytes: Int64 = 0
    var tempDownloadsBytes: Int64 = 0
    var openListCoreBytes: Int64 = 0
    var totalBytes: Int64 { sqliteIndexBytes + thumbnailCacheBytes + tempDownloadsBytes + openListCoreBytes }
}

/// Lightweight SQLite3 (WAL mode) metadata store + Bounded LRU Disk Thumbnail Cache for iOS.
/// Persists directory listings and photo EXIF/timeline records (NEVER full plaintext originals!)
/// so cold launches open the timeline instantaneously with strict storage budgets.
actor MobileDatabase {
    static let shared = MobileDatabase()

    private var db: OpaquePointer?
    private var thumbBytes: Int64?
    let dbURL: URL
    let thumbsDir: URL
    let openListDir: URL
    let tempDownloadsDir: URL

    init(testRoot: URL? = nil) {
        let appSupport = (try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true))
            ?? FileManager.default.temporaryDirectory
        let caches = (try? FileManager.default.url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true))
            ?? FileManager.default.temporaryDirectory

        let dbDir = (testRoot ?? appSupport).appendingPathComponent("OpenListDrive/Database", isDirectory: true)
        try? FileManager.default.createDirectory(at: dbDir, withIntermediateDirectories: true)
        self.dbURL = dbDir.appendingPathComponent("mobile.sqlite")
        self.thumbsDir = (testRoot ?? caches).appendingPathComponent("OpenListDrive/Thumbnails", isDirectory: true)
        self.openListDir = appSupport.appendingPathComponent("OpenList", isDirectory: true)
        self.tempDownloadsDir = FileManager.default.temporaryDirectory.appendingPathComponent("OpenListDriveDownloads", isDirectory: true)

        try? FileManager.default.createDirectory(at: thumbsDir, withIntermediateDirectories: true)
        var priv = dbDir
        var rv = URLResourceValues()
        rv.isExcludedFromBackup = true
        try? priv.setResourceValues(rv)

        var handle: OpaquePointer?
        if sqlite3_open_v2(dbURL.path, &handle, SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK, let h = handle {
            self.db = h
            Self.exec(h, "PRAGMA journal_mode = WAL; PRAGMA synchronous = NORMAL; PRAGMA busy_timeout = 4000;")
            Self.exec(h, """
            CREATE TABLE IF NOT EXISTS dir_cache (
                site_id TEXT NOT NULL,
                dir_path TEXT NOT NULL,
                payload BLOB NOT NULL,
                updated_at REAL NOT NULL,
                PRIMARY KEY(site_id, dir_path)
            );
            CREATE TABLE IF NOT EXISTS photo_runs(site TEXT,root TEXT,run TEXT UNIQUE,finished REAL,pages INTEGER,PRIMARY KEY(site,root));
            CREATE TABLE IF NOT EXISTS photo_queue(run TEXT,path TEXT,page INTEGER DEFAULT 1,received INTEGER DEFAULT 0,PRIMARY KEY(run,path));
            CREATE INDEX IF NOT EXISTS photo_pending ON photo_queue(run) WHERE page>0;
            CREATE TABLE IF NOT EXISTS photo_pages(run TEXT,path TEXT,sig TEXT,PRIMARY KEY(run,path,sig));
            CREATE TABLE IF NOT EXISTS photo_seen(run TEXT,id TEXT,stem TEXT,kind TEXT,PRIMARY KEY(run,id));
            CREATE INDEX IF NOT EXISTS photo_pair ON photo_seen(run,stem,kind);
            CREATE TABLE IF NOT EXISTS photo_assets (
                id TEXT PRIMARY KEY,
                site_id TEXT NOT NULL,
                source_path TEXT NOT NULL,
                remote_path TEXT NOT NULL,
                parent_dir TEXT NOT NULL,
                name TEXT NOT NULL,
                size INTEGER NOT NULL,
                is_video INTEGER NOT NULL,
                is_live INTEGER NOT NULL,
                taken_at REAL NOT NULL,
                modified TEXT,
                sign TEXT,
                thumb TEXT,
                paired_video_path TEXT,
                paired_video_sign TEXT,
                is_favorite INTEGER NOT NULL DEFAULT 0,
                exif_json BLOB
            );
            -- CTAS migrates favorites exactly once. IDs already include the site.
            CREATE TABLE IF NOT EXISTS photo_favorites AS SELECT id FROM photo_assets WHERE is_favorite=1;
            CREATE UNIQUE INDEX IF NOT EXISTS favorite_key ON photo_favorites(id);
            CREATE INDEX IF NOT EXISTS photos_by_date ON photo_assets(site_id,source_path,taken_at DESC,id);
            DROP INDEX IF EXISTS idx_mobile_photos_timeline;
            """)
        }
    }

    private static func exec(_ db: OpaquePointer, _ sql: String) {
        sqlite3_exec(db, sql, nil, nil, nil)
    }

    // MARK: - Directory Cache

    // The file browser keeps ordering, folders and non-media. Indexed photos
    // resolve by primary key so refreshed links are shared with the viewer.
    private struct DirectoryRow: Codable {
        let photo: String?
        let provider: String?
        let entry: Entry?
    }

    private struct Listing: Codable {
        let rows: [DirectoryRow]
        let pageEnds: [Int]?
        let total: Int
        let nextPage: Int
    }

    struct CachedListing: Sendable {
        let entries: [Entry]
        let total: Int
        let nextPage: Int
        let fresh: Bool
        var pageEnds: [Int] = []
    }

    private func directoryPayload(site: String, entries: [Entry], total: Int, nextPage: Int, pageEnds: [Int]) throws -> Data {
        let query = try statement("SELECT size,modified FROM photo_assets WHERE id=? AND site_id=?")
        defer { sqlite3_finalize(query) }
        let rows = entries.map { item -> DirectoryRow in
            if !item.is_dir && (item.photo || item.video) && item.raw_url == nil {
                let id = "\(site)::\(item.id)"
                sqlite3_reset(query)
                sqlite3_bind_text(query, 1, id, -1, SQLITE_TRANSIENT_IOS)
                sqlite3_bind_text(query, 2, site, -1, SQLITE_TRANSIENT_IOS)
                if sqlite3_step(query) == SQLITE_ROW, sqlite3_column_int64(query,0) == item.size,
                   readStr(query,1) == item.modified {
                    return DirectoryRow(photo: item.name, provider: item.provider, entry: nil)
                }
            }
            return DirectoryRow(photo: nil, provider: nil, entry: item)
        }
        return try JSONEncoder().encode(Listing(rows: rows, pageEnds: pageEnds, total: total, nextPage: nextPage))
    }

    func saveDirectory(siteID: String, path: String, entries: [Entry], total: Int = -1, nextPage: Int = 2, pageEnds: [Int] = []) {
        guard let db, let blob = try? directoryPayload(site: siteID, entries: entries, total: total, nextPage: nextPage, pageEnds: pageEnds) else { return }
        let sql = "INSERT INTO dir_cache (site_id, dir_path, payload, updated_at) VALUES (?1,?2,?3,?4) ON CONFLICT(site_id, dir_path) DO UPDATE SET payload=excluded.payload, updated_at=excluded.updated_at;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let s = stmt else { return }
        defer { sqlite3_finalize(s) }
        sqlite3_bind_text(s, 1, siteID, -1, SQLITE_TRANSIENT_IOS)
        sqlite3_bind_text(s, 2, path, -1, SQLITE_TRANSIENT_IOS)
        blob.withUnsafeBytes { raw in
            sqlite3_bind_blob(s, 3, raw.baseAddress, Int32(blob.count), SQLITE_TRANSIENT_IOS)
        }
        sqlite3_bind_double(s, 4, Date().timeIntervalSince1970)
        sqlite3_step(s)
    }

    func invalidateDirectories(siteID: String, parents: [String], children: [String] = []) {
        for path in Set(parents) {
            try? execute("DELETE FROM dir_cache WHERE site_id=? AND dir_path=?", [siteID, path])
        }
        // Literal path components, including SQL wildcards, must match exactly.
        for child in Set(children) {
            try? execute("DELETE FROM dir_cache WHERE site_id=? AND (dir_path=? OR instr(dir_path,?)=1)",
                         [siteID, child, child + "/"])
        }
    }

    func loadDirectory(siteID: String, path: String) -> [Entry]? {
        cachedListing(siteID: siteID, path: path)?.entries
    }

    func cachedListing(siteID: String, path: String) -> CachedListing? {
        guard let db else { return nil }
        let sql = "SELECT payload,updated_at FROM dir_cache WHERE site_id=?1 AND dir_path=?2;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let s = stmt else { return nil }
        defer { sqlite3_finalize(s) }
        sqlite3_bind_text(s, 1, siteID, -1, SQLITE_TRANSIENT_IOS)
        sqlite3_bind_text(s, 2, path, -1, SQLITE_TRANSIENT_IOS)
        guard sqlite3_step(s) == SQLITE_ROW, let ptr = sqlite3_column_blob(s, 0) else { return nil }
        let len = Int(sqlite3_column_bytes(s, 0))
        let data = Data(bytes: ptr, count: len)
        let age = Date().timeIntervalSince1970 - sqlite3_column_double(s, 1)
        let listing = try? JSONDecoder().decode(Listing.self, from: data)
        if let rows = listing?.rows ?? (try? JSONDecoder().decode([DirectoryRow].self, from: data)),
           let query = try? statement("SELECT size,modified,sign,thumb FROM photo_assets WHERE id=? AND site_id=?") {
            defer { sqlite3_finalize(query) }
            var entries: [Entry] = []
            for row in rows {
                if var item = row.entry {
                    item.folder = path
                    entries.append(item)
                } else if let name = row.photo {
                    let id = siteID + "::" + (path == "/" ? "/" : path + "/") + name
                    sqlite3_reset(query)
                    sqlite3_bind_text(query, 1, id, -1, SQLITE_TRANSIENT_IOS)
                    sqlite3_bind_text(query, 2, siteID, -1, SQLITE_TRANSIENT_IOS)
                    guard sqlite3_step(query) == SQLITE_ROW else { return nil }
                    entries.append(Entry(name: name, is_dir: false, size: sqlite3_column_int64(query,0),
                                         modified: readStr(query,1), sign: readStr(query,2), thumb: readStr(query,3),
                                         raw_url: nil, folder: path, provider: row.provider))
                } else { break }
            }
            if entries.count == rows.count {
                let total = listing?.total ?? -1
                return CachedListing(entries: entries, total: max(total, entries.count),
                                     nextPage: listing?.nextPage ?? 2,
                                     fresh: age >= 0 && age < 120 && total >= 0 && (total == 0 || !entries.isEmpty),
                                     pageEnds: listing?.pageEnds ?? [])
            }
        }
        guard var list = try? JSONDecoder().decode([Entry].self, from: data) else { return nil }
        for i in list.indices { list[i].folder = path }
        return CachedListing(entries: list, total: list.count, nextPage: 2, fresh: false)
    }

    // MARK: - Photo Timeline Persistence

    // The queue and the page contents commit together. Only a drained queue
    // can mark a snapshot complete or retire photos from a prior snapshot.
    private func statement(_ sql: String, _ values: [String] = []) throws -> OpaquePointer {
        var ptr: OpaquePointer?
        guard let db, sqlite3_prepare_v2(db, sql, -1, &ptr, nil) == SQLITE_OK, let s = ptr else {
            throw DriveError("相册数据库不可用")
        }
        for (i, value) in values.enumerated() {
            sqlite3_bind_text(s, Int32(i+1), value, -1, SQLITE_TRANSIENT_IOS)
        }
        return s
    }

    private func execute(_ sql: String, _ values: [String] = []) throws {
        let s = try statement(sql, values)
        defer { sqlite3_finalize(s) }
        guard sqlite3_step(s) == SQLITE_DONE else { throw DriveError("相册索引写入失败，请检查可用空间") }
    }

    private func atomic(_ body: () throws -> Void) throws {
        try execute("BEGIN IMMEDIATE")
        do {
            try body()
            try Task.checkCancellation()
            try execute("COMMIT")
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    func beginAlbum(site: String, root: String, refresh: Bool) throws -> String {
        let query = try statement("SELECT run,finished FROM photo_runs WHERE site=? AND root=?", [site, root])
        let state = sqlite3_step(query)
        let run = readStr(query, 0)
        let done = sqlite3_column_double(query, 1)
        sqlite3_finalize(query)
        guard state == SQLITE_ROW || state == SQLITE_DONE else { throw DriveError("无法读取相册进度") }
        if let run, !refresh, done == 0 || Date().timeIntervalSince1970 - done < 86400 { return run }
        let next = UUID().uuidString
        try atomic {
            if let run { try clearRun(run) }
            try execute("INSERT OR REPLACE INTO photo_runs VALUES(?,?,?,0,0)", [site, root, next])
            try execute("INSERT INTO photo_queue(run,path) VALUES(?,?)", [next,root])
        }
        return next
    }

    private func clearRun(_ run: String) throws {
        for table in ["photo_queue","photo_seen","photo_pages"] {
            try execute("DELETE FROM \(table) WHERE run=?", [run])
        }
    }

    struct Job: Sendable {
        let run: String
        let path: String
        let page: Int
        let received: Int
        let pages: Int
    }

    func nextAlbum(_ run: String) throws -> Job? {
        let q = try statement("""
        SELECT q.path,q.page,q.received,r.pages FROM photo_queue q JOIN photo_runs r ON q.run=r.run
        WHERE q.run=? AND q.page>0 ORDER BY q.rowid LIMIT 1
        """, [run])
        defer { sqlite3_finalize(q) }
        let status = sqlite3_step(q)
        if status == SQLITE_DONE { return nil }
        guard status == SQLITE_ROW, let path = readStr(q, 0) else { throw DriveError("读取相册任务失败") }
        return Job(run:run, path:path, page:Int(sqlite3_column_int(q,1)),
                   received:Int(sqlite3_column_int(q,2)), pages:Int(sqlite3_column_int(q,3)))
    }

    func commitAlbum(_ job: Job, site: String, root: String, batch: Page) throws {
        let items = batch.content ?? []
        let count = batch.rawCount ?? items.count
        let received = job.received + count
        if count == 0 && received < batch.total { throw DriveError("云端返回了不完整的目录页") }
        let more = count > 0 && (batch.total <= 0 || received < batch.total)
        let signature = Data(SHA256.hash(data: Data(items.map(\.id).joined(separator: "\u{0}").utf8))).base64EncodedString()
        try atomic {
            try execute("UPDATE photo_queue SET page=?,received=? WHERE run=? AND path=? AND page=?",
                        [String(more ? job.page+1 : 0),String(received),job.run,job.path,String(job.page)])
            guard sqlite3_changes(db) == 1 else { throw CancellationError() }
            try execute("INSERT OR IGNORE INTO photo_pages VALUES(?,?,?)", [job.run,job.path,signature])
            guard sqlite3_changes(db) == 1 else { throw DriveError("云端重复返回同一页，已保留进度") }
            var records: [PhotoAssetRecord] = []
            for entry in items {
                if entry.is_dir {
                    if !entry.name.hasPrefix(".") && !["@eadir","#recycle"].contains(entry.name.lowercased()) {
                        try execute("INSERT OR IGNORE INTO photo_queue(run,path) VALUES(?,?)", [job.run,entry.id])
                    }
                } else if entry.photo || entry.video {
                    let id = "\(site)::\(entry.id)"
                    let kind = entry.photo ? "photo" : (entry.liveMotion ? "motion" : "video")
                    try execute("INSERT OR REPLACE INTO photo_seen VALUES(?,?,?,?)",[job.run,id,entry.stem,kind])
                    records.append(PhotoAssetRecord(id:id,siteID:site,sourcePath:root,remotePath:entry.id,
                        parentDir:entry.folder,name:entry.name,size:entry.size,isVideo:entry.video,isLivePhoto:false,
                        takenAt:entry.bestCaptureDate,modified:entry.modified,sign:entry.sign,thumb:entry.thumb,
                        pairedVideoPath:nil,pairedVideoSign:nil,isFavorite:false,exif:ExifInfo()))
                }
            }
            try upsertPhotos(records)
            if job.page == 1 {
                saveDirectory(siteID: site, path: job.path, entries: items, total: batch.total)
            }
            try execute("UPDATE photo_runs SET pages=pages+1 WHERE run=?", [job.run])
            if try nextAlbum(job.run) == nil {
                // Pair Live Photos even when the two halves arrived on different pages.
                try execute("""
                UPDATE photo_assets AS a SET (is_live,paired_video_path,paired_video_sign)=
                  (SELECT 1,v.remote_path,v.sign FROM photo_seen p JOIN photo_seen m
                    ON m.run=p.run AND m.stem=p.stem AND m.kind='motion'
                    JOIN photo_assets v ON v.id=m.id
                    WHERE p.run=? AND p.id=a.id LIMIT 1)
                WHERE a.id IN (SELECT p.id FROM photo_seen p JOIN photo_seen m
                    ON p.run=m.run AND p.stem=m.stem AND m.kind='motion' WHERE p.run=? AND p.kind='photo')
                """,[job.run,job.run])
                try execute("""
                DELETE FROM photo_assets WHERE site_id=? AND source_path=? AND (id NOT IN
                  (SELECT id FROM photo_seen WHERE run=?) OR id IN
                  (SELECT m.id FROM photo_seen m JOIN photo_seen p ON p.run=m.run AND p.stem=m.stem AND p.kind='photo'
                     WHERE m.run=? AND m.kind='motion'))
                """,[site,root,job.run,job.run])
                try execute("UPDATE photo_runs SET finished=? WHERE run=?", [String(Date().timeIntervalSince1970),job.run])
                try clearRun(job.run)
            }
        }
    }

    private func upsertPhotos(_ records: [PhotoAssetRecord]) throws {
        guard let db, !records.isEmpty else { return }

        let sql = """
        INSERT INTO photo_assets (
            id, site_id, source_path, remote_path, parent_dir, name, size,
            is_video, is_live, taken_at, modified, sign, thumb,
            paired_video_path, paired_video_sign, is_favorite, exif_json
        ) VALUES (?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,?11,?12,?13,?14,?15,?16,?17)
        ON CONFLICT(id) DO UPDATE SET
            source_path = excluded.source_path,
            size = excluded.size,
            is_video = excluded.is_video,
            is_live = excluded.is_live,
            taken_at = CASE WHEN photo_assets.modified IS excluded.modified AND photo_assets.size = excluded.size THEN photo_assets.taken_at ELSE excluded.taken_at END,
            modified = excluded.modified,
            sign = COALESCE(excluded.sign, photo_assets.sign),
            thumb = COALESCE(excluded.thumb, photo_assets.thumb),
            paired_video_path = excluded.paired_video_path,
            paired_video_sign = excluded.paired_video_sign,
            exif_json = CASE WHEN photo_assets.modified IS excluded.modified AND photo_assets.size = excluded.size THEN photo_assets.exif_json ELSE excluded.exif_json END;
        """
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let s = stmt {
            defer { sqlite3_finalize(s) }
            let encoder = JSONEncoder()
            for r in records {
                sqlite3_reset(s); sqlite3_clear_bindings(s)
                sqlite3_bind_text(s, 1, r.id, -1, SQLITE_TRANSIENT_IOS)
                sqlite3_bind_text(s, 2, r.siteID, -1, SQLITE_TRANSIENT_IOS)
                sqlite3_bind_text(s, 3, r.sourcePath, -1, SQLITE_TRANSIENT_IOS)
                sqlite3_bind_text(s, 4, r.remotePath, -1, SQLITE_TRANSIENT_IOS)
                sqlite3_bind_text(s, 5, r.parentDir, -1, SQLITE_TRANSIENT_IOS)
                sqlite3_bind_text(s, 6, r.name, -1, SQLITE_TRANSIENT_IOS)
                sqlite3_bind_int64(s, 7, r.size)
                sqlite3_bind_int(s, 8, r.isVideo ? 1 : 0)
                sqlite3_bind_int(s, 9, r.isLivePhoto ? 1 : 0)
                sqlite3_bind_double(s, 10, r.takenAt.timeIntervalSince1970)
                bindOpt(s, 11, r.modified)
                bindOpt(s, 12, r.sign)
                bindOpt(s, 13, r.thumb)
                bindOpt(s, 14, r.pairedVideoPath)
                bindOpt(s, 15, r.pairedVideoSign)
                sqlite3_bind_int(s, 16, r.isFavorite ? 1 : 0)
                if let blob = try? encoder.encode(r.exif) {
                    blob.withUnsafeBytes { raw in sqlite3_bind_blob(s, 17, raw.baseAddress, Int32(blob.count), SQLITE_TRANSIENT_IOS) }
                } else {
                    sqlite3_bind_null(s, 17)
                }
                guard sqlite3_step(s) == SQLITE_DONE else { throw DriveError("相册记录写入失败") }
            }
        } else { throw DriveError("无法准备相册索引") }
    }

    func updatePhotoExif(id: String, exif: ExifInfo) {
        guard let db, let blob = try? JSONEncoder().encode(exif) else { return }
        let sql = exif.takenAt != nil
            ? "UPDATE photo_assets SET exif_json=?1, taken_at=?2 WHERE id=?3;"
            : "UPDATE photo_assets SET exif_json=?1 WHERE id=?2;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let s = stmt else { return }
        defer { sqlite3_finalize(s) }
        blob.withUnsafeBytes { raw in sqlite3_bind_blob(s, 1, raw.baseAddress, Int32(blob.count), SQLITE_TRANSIENT_IOS) }
        if let taken = exif.takenAt {
            sqlite3_bind_double(s, 2, taken.timeIntervalSince1970)
            sqlite3_bind_text(s, 3, id, -1, SQLITE_TRANSIENT_IOS)
        } else {
            sqlite3_bind_text(s, 2, id, -1, SQLITE_TRANSIENT_IOS)
        }
        sqlite3_step(s)
    }

    func loadPhotos(siteID: String, sourcePath: String, limit: Int = -1) -> [PhotoAssetRecord] {
        guard let db else { return [] }
        let sql = """
        SELECT id, site_id, source_path, remote_path, parent_dir, name, size,
               is_video, is_live, taken_at, modified, sign, thumb,
               paired_video_path, paired_video_sign,
               EXISTS(SELECT 1 FROM photo_favorites f WHERE f.id=photo_assets.id), exif_json
        FROM photo_assets
        WHERE site_id=?1 AND source_path=?2
        ORDER BY taken_at DESC,id
        LIMIT ?3;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let s = stmt else { return [] }
        defer { sqlite3_finalize(s) }
        sqlite3_bind_text(s, 1, siteID, -1, SQLITE_TRANSIENT_IOS)
        sqlite3_bind_text(s, 2, sourcePath, -1, SQLITE_TRANSIENT_IOS)
        sqlite3_bind_int(s, 3, Int32(limit))
        let decoder = JSONDecoder()
        var out: [PhotoAssetRecord] = []
        while sqlite3_step(s) == SQLITE_ROW {
            if Task.isCancelled { return [] }
            guard let id = readStr(s, 0), let sID = readStr(s, 1), let src = readStr(s, 2),
                  let rPath = readStr(s, 3), let pDir = readStr(s, 4), let name = readStr(s, 5) else { continue }
            var exif = ExifInfo()
            if let ptr = sqlite3_column_blob(s, 16) {
                let len = Int(sqlite3_column_bytes(s, 16))
                if let decoded = try? decoder.decode(ExifInfo.self, from: Data(bytes: ptr, count: len)) {
                    exif = decoded
                }
            }
            out.append(PhotoAssetRecord(
                id: id,
                siteID: sID,
                sourcePath: src,
                remotePath: rPath,
                parentDir: pDir,
                name: name,
                size: sqlite3_column_int64(s, 6),
                isVideo: sqlite3_column_int(s, 7) != 0,
                isLivePhoto: sqlite3_column_int(s, 8) != 0,
                takenAt: Date(timeIntervalSince1970: sqlite3_column_double(s, 9)),
                modified: readStr(s, 10),
                sign: readStr(s, 11),
                thumb: readStr(s, 12),
                pairedVideoPath: readStr(s, 13),
                pairedVideoSign: readStr(s, 14),
                isFavorite: sqlite3_column_int(s, 15) != 0,
                exif: exif
            ))
        }
        return out
    }

    func toggleFavorite(id: String) -> Bool {
        guard let db else { return false }
        do {
            // A single actor serializes toggles and rebuilds.
            try execute("DELETE FROM photo_favorites WHERE id=?", [id])
            if sqlite3_changes(db) == 1 { return false }
            try execute("INSERT INTO photo_favorites SELECT id FROM photo_assets WHERE id=?", [id])
            return sqlite3_changes(db) == 1
        } catch { return false }
    }

    func clearAllIndexes() throws {
        try atomic {
            // Never remove the old index if migration failed (e.g. disk full).
            try execute("CREATE TABLE IF NOT EXISTS photo_favorites AS SELECT id FROM photo_assets WHERE is_favorite=1")
            for table in ["dir_cache","photo_assets","photo_runs","photo_queue","photo_pages","photo_seen"] {
                try execute("DELETE FROM " + table)
            }
        }
        try? execute("VACUUM")
    }

    // MARK: - Bounded LRU Disk Thumbnail Cache

    func thumbFileURL(forKey key: String) -> URL {
        let digest = SHA256.hash(data: Data(key.utf8))
        let hex = digest.prefix(16).map { String(format: "%02x", $0) }.joined()
        return thumbsDir.appendingPathComponent("\(hex).jpg")
    }

    func saveThumbData(_ jpegData: Data, forKey key: String, maxBudgetBytes: Int64) {
        let url = thumbFileURL(forKey: key)
        let oldSize = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        do { try jpegData.write(to: url, options: .atomic) } catch { return }
        if let bytes = thumbBytes {
            thumbBytes = max(0, bytes + Int64(jpegData.count - oldSize))
            if (thumbBytes ?? 0) <= maxBudgetBytes { return }
        }
        enforceThumbBudget(maxBudgetBytes: maxBudgetBytes)
    }

    func loadThumbData(forKey key: String) -> Data? {
        let url = thumbFileURL(forKey: key)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
        return try? Data(contentsOf: url)
    }

    private func enforceThumbBudget(maxBudgetBytes: Int64) {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: thumbsDir, includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey]) else { return }
        var total: Int64 = 0
        var entries: [(url: URL, size: Int64, date: Date)] = []
        for f in files {
            let v = try? f.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            let sz = Int64(v?.fileSize ?? 0)
            total += sz
            entries.append((f, sz, v?.contentModificationDate ?? .distantPast))
        }
        defer { thumbBytes = total }
        guard total > maxBudgetBytes else { return }
        let target = Int64(Double(maxBudgetBytes) * 0.80)
        for item in entries.sorted(by: { $0.date < $1.date }) {
            do { try fm.removeItem(at: item.url); total -= item.size } catch { continue }
            if total <= target { break }
        }
    }

    func clearThumbnailCache() {
        thumbBytes = nil
        try? FileManager.default.removeItem(at: thumbsDir)
        try? FileManager.default.createDirectory(at: thumbsDir, withIntermediateDirectories: true)
    }

    func clearTempDownloads() {
        try? FileManager.default.removeItem(at: tempDownloadsDir)
    }

    func computeStorageBreakdown() -> MobileStorageBreakdown {
        MobileStorageBreakdown(
            sqliteIndexBytes: Self.dirSize(dbURL.deletingLastPathComponent()),
            thumbnailCacheBytes: Self.dirSize(thumbsDir),
            tempDownloadsBytes: Self.dirSize(tempDownloadsDir),
            openListCoreBytes: Self.dirSize(openListDir)
        )
    }

    private static func dirSize(_ url: URL) -> Int64 {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return 0 }
        guard let en = fm.enumerator(at: url, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey]) else { return 0 }
        var sum: Int64 = 0
        for case let f as URL in en {
            let v = try? f.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            if v?.isRegularFile == true { sum += Int64(v?.fileSize ?? 0) }
        }
        return sum
    }

    private func bindOpt(_ stmt: OpaquePointer, _ idx: Int32, _ text: String?) {
        if let text { sqlite3_bind_text(stmt, idx, text, -1, SQLITE_TRANSIENT_IOS) }
        else { sqlite3_bind_null(stmt, idx) }
    }

    private func readStr(_ stmt: OpaquePointer, _ idx: Int32) -> String? {
        guard sqlite3_column_type(stmt, idx) != SQLITE_NULL, let p = sqlite3_column_text(stmt, idx) else { return nil }
        return String(cString: p)
    }
}
