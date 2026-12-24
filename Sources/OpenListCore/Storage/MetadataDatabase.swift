import Foundation
import SQLite3

public enum DatabaseError: Error, LocalizedError, Sendable {
    case openFailed(String)
    case prepareFailed(String)
    case stepFailed(String)

    public var errorDescription: String? {
        switch self {
        case .openFailed(let msg): return "无法打开元数据数据库: \(msg)"
        case .prepareFailed(let msg): return "SQL 语句编译失败: \(msg)"
        case .stepFailed(let msg): return "SQL 执行失败: \(msg)"
        }
    }
}

private let SQLITE_TRANSIENT_PTR = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// Real ACID SQLite3 (WAL mode) metadata, anchor, transfer queue, sync task, conflict, and audit store.
/// Isolated inside a Swift Actor for strict concurrency safety across App and File Provider Extension.
public actor MetadataDatabase {
    nonisolated(unsafe) private var db: OpaquePointer?
    public let databaseURL: URL

    public init(databaseURL: URL) throws {
        self.databaseURL = databaseURL
        try FileManager.default.createDirectory(
            at: databaseURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX
        let rc = sqlite3_open_v2(databaseURL.path, &handle, flags, nil)
        guard rc == SQLITE_OK, let opened = handle else {
            let err = handle.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "code \(rc)"
            if let handle { sqlite3_close(handle) }
            throw DatabaseError.openFailed(err)
        }
        self.db = opened
        try Self.configurePragmas(opened)
        try Self.runMigrations(opened)
    }

    deinit {
        if let db {
            sqlite3_close(db)
        }
    }

    private static func configurePragmas(_ db: OpaquePointer) throws {
        try execRaw(db, "PRAGMA journal_mode = WAL;")
        try execRaw(db, "PRAGMA synchronous = NORMAL;")
        try execRaw(db, "PRAGMA foreign_keys = ON;")
        try execRaw(db, "PRAGMA busy_timeout = 5000;")
    }

    private static func runMigrations(_ db: OpaquePointer) throws {
        try execRaw(db, """
        CREATE TABLE IF NOT EXISTS schema_migrations (
            version INTEGER PRIMARY KEY,
            applied_at REAL NOT NULL
        );

        CREATE TABLE IF NOT EXISTS indexed_items (
            id TEXT PRIMARY KEY,
            site_id TEXT NOT NULL,
            remote_path TEXT NOT NULL,
            parent_id TEXT NOT NULL,
            name TEXT NOT NULL,
            is_dir INTEGER NOT NULL,
            size INTEGER NOT NULL,
            remote_modified REAL,
            local_modified REAL,
            content_version TEXT NOT NULL,
            metadata_version TEXT NOT NULL,
            hash_algorithm TEXT,
            hash_value TEXT,
            provider TEXT,
            can_write INTEGER NOT NULL DEFAULT 1,
            sync_state TEXT NOT NULL,
            is_pinned_offline INTEGER NOT NULL DEFAULT 0,
            local_cache_path TEXT,
            last_synced_at REAL,
            last_error TEXT,
            generation INTEGER NOT NULL DEFAULT 1,
            UNIQUE(site_id, remote_path)
        );
        CREATE INDEX IF NOT EXISTS idx_items_site_parent ON indexed_items(site_id, parent_id);
        CREATE INDEX IF NOT EXISTS idx_items_site_gen ON indexed_items(site_id, generation);
        CREATE INDEX IF NOT EXISTS idx_items_site_state ON indexed_items(site_id, sync_state);

        CREATE TABLE IF NOT EXISTS sync_anchors (
            site_id TEXT NOT NULL,
            scope TEXT NOT NULL,
            generation INTEGER NOT NULL DEFAULT 0,
            updated_at REAL NOT NULL,
            PRIMARY KEY(site_id, scope)
        );

        CREATE TABLE IF NOT EXISTS transfer_tasks (
            id TEXT PRIMARY KEY,
            kind TEXT NOT NULL,
            file_name TEXT NOT NULL,
            source_site_id TEXT,
            source_path TEXT NOT NULL,
            destination_site_id TEXT,
            destination_path TEXT NOT NULL,
            total_bytes INTEGER NOT NULL,
            completed_bytes INTEGER NOT NULL,
            bytes_per_second REAL NOT NULL,
            state TEXT NOT NULL,
            retry_count INTEGER NOT NULL,
            max_retries INTEGER NOT NULL,
            expected_hash_algorithm TEXT,
            expected_hash_value TEXT,
            error_message TEXT,
            created_at REAL NOT NULL,
            updated_at REAL NOT NULL
        );
        CREATE INDEX IF NOT EXISTS idx_transfers_state ON transfer_tasks(state, updated_at DESC);

        CREATE TABLE IF NOT EXISTS folder_sync_tasks (
            id TEXT PRIMARY KEY,
            payload TEXT NOT NULL
        );

        CREATE TABLE IF NOT EXISTS sync_conflicts (
            id TEXT PRIMARY KEY,
            site_id TEXT NOT NULL,
            original_path TEXT NOT NULL,
            conflict_copy_path TEXT NOT NULL,
            reason TEXT NOT NULL,
            detected_at REAL NOT NULL,
            resolved INTEGER NOT NULL DEFAULT 0
        );

        CREATE TABLE IF NOT EXISTS favorites (
            site_id TEXT NOT NULL,
            remote_path TEXT NOT NULL,
            added_at REAL NOT NULL,
            PRIMARY KEY(site_id, remote_path)
        );

        CREATE TABLE IF NOT EXISTS recent_items (
            site_id TEXT NOT NULL,
            remote_path TEXT NOT NULL,
            name TEXT NOT NULL,
            is_dir INTEGER NOT NULL,
            accessed_at REAL NOT NULL,
            PRIMARY KEY(site_id, remote_path)
        );

        CREATE TABLE IF NOT EXISTS audit_logs (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            timestamp REAL NOT NULL,
            site_id TEXT,
            category TEXT NOT NULL,
            action TEXT NOT NULL,
            target_path TEXT NOT NULL,
            outcome TEXT NOT NULL,
            detail TEXT NOT NULL
        );
        CREATE INDEX IF NOT EXISTS idx_audit_ts ON audit_logs(timestamp DESC);

        CREATE TABLE IF NOT EXISTS dir_index_meta (
            site_id TEXT NOT NULL,
            dir_path TEXT NOT NULL,
            provider TEXT NOT NULL,
            can_write INTEGER NOT NULL DEFAULT 1,
            indexed_at REAL NOT NULL,
            item_count INTEGER NOT NULL DEFAULT 0,
            PRIMARY KEY(site_id, dir_path)
        );

        CREATE TABLE IF NOT EXISTS dir_index_entries (
            site_id TEXT NOT NULL,
            dir_path TEXT NOT NULL,
            remote_path TEXT NOT NULL,
            name TEXT NOT NULL,
            is_dir INTEGER NOT NULL,
            size INTEGER NOT NULL,
            modified REAL,
            created REAL,
            sign TEXT NOT NULL DEFAULT '',
            thumb TEXT NOT NULL DEFAULT '',
            file_type INTEGER NOT NULL DEFAULT 0,
            provider TEXT,
            can_write INTEGER NOT NULL DEFAULT 1,
            PRIMARY KEY(site_id, remote_path)
        );
        CREATE INDEX IF NOT EXISTS idx_dir_entries_parent
            ON dir_index_entries(site_id, dir_path, is_dir DESC, name COLLATE NOCASE ASC);
        CREATE INDEX IF NOT EXISTS idx_dir_entries_name
            ON dir_index_entries(site_id, name COLLATE NOCASE);

        CREATE TABLE IF NOT EXISTS photo_sources (
            id TEXT PRIMARY KEY,
            site_id TEXT NOT NULL,
            remote_path TEXT NOT NULL,
            title TEXT NOT NULL,
            added_at REAL NOT NULL,
            last_scanned_at REAL,
            asset_count INTEGER NOT NULL DEFAULT 0,
            UNIQUE(site_id, remote_path)
        );

        CREATE TABLE IF NOT EXISTS photo_assets (
            id TEXT PRIMARY KEY,
            site_id TEXT NOT NULL,
            source_id TEXT NOT NULL,
            remote_path TEXT NOT NULL,
            parent_dir TEXT NOT NULL,
            name TEXT NOT NULL,
            size INTEGER NOT NULL,
            media_type TEXT NOT NULL,
            taken_at REAL NOT NULL,
            remote_modified REAL,
            width INTEGER NOT NULL DEFAULT 0,
            height INTEGER NOT NULL DEFAULT 0,
            duration_seconds REAL NOT NULL DEFAULT 0,
            camera_make TEXT,
            camera_model TEXT,
            lens_model TEXT,
            focal_length TEXT,
            aperture TEXT,
            iso INTEGER,
            shutter_speed TEXT,
            gps_lat REAL,
            gps_lon REAL,
            paired_video_path TEXT,
            thumb_cache_key TEXT NOT NULL,
            remote_thumb_url TEXT,
            is_favorite INTEGER NOT NULL DEFAULT 0,
            provider TEXT,
            UNIQUE(site_id, remote_path)
        );
        CREATE INDEX IF NOT EXISTS idx_photo_assets_timeline
            ON photo_assets(site_id, taken_at DESC);
        CREATE INDEX IF NOT EXISTS idx_photo_assets_folder
            ON photo_assets(site_id, parent_dir, taken_at DESC);
        CREATE INDEX IF NOT EXISTS idx_photo_assets_source
            ON photo_assets(source_id);
        UPDATE photo_assets AS p SET remote_thumb_url=NULL, provider=NULL
          WHERE NOT EXISTS (SELECT 1 FROM schema_migrations WHERE version=20261220)
            AND EXISTS (SELECT 1 FROM dir_index_entries AS d WHERE d.site_id=p.site_id
                AND d.remote_path=p.remote_path AND d.thumb=p.remote_thumb_url AND d.provider IS p.provider);
        INSERT OR IGNORE INTO schema_migrations VALUES(20261220, strftime('%s','now'));
        """)
    }

    private static func execRaw(_ db: OpaquePointer, _ sql: String) throws {
        var errMsg: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(db, sql, nil, nil, &errMsg)
        if rc != SQLITE_OK {
            let message = errMsg.map { String(cString: $0) } ?? "code \(rc)"
            sqlite3_free(errMsg)
            throw DatabaseError.stepFailed(message)
        }
    }

    private func prepare(_ sql: String) throws -> OpaquePointer {
        guard let db else { throw DatabaseError.openFailed("数据库已关闭") }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let prepared = stmt else {
            throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
        }
        return prepared
    }

    // MARK: - Anchor / Generation Counter

    public func nextGeneration(for siteID: UUID, scope: String = "working_set") throws -> Int64 {
        let current = try currentGeneration(for: siteID, scope: scope)
        let next = current + 1
        let stmt = try prepare("""
            INSERT INTO sync_anchors(site_id, scope, generation, updated_at)
            VALUES (?1, ?2, ?3, ?4)
            ON CONFLICT(site_id, scope) DO UPDATE SET generation = ?3, updated_at = ?4;
        """)
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, siteID.uuidString)
        bindText(stmt, 2, scope)
        sqlite3_bind_int64(stmt, 3, next)
        sqlite3_bind_double(stmt, 4, Date().timeIntervalSince1970)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw DatabaseError.stepFailed(lastErrorMessage())
        }
        return next
    }

    public func currentGeneration(for siteID: UUID, scope: String = "working_set") throws -> Int64 {
        let stmt = try prepare("SELECT generation FROM sync_anchors WHERE site_id = ?1 AND scope = ?2;")
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, siteID.uuidString)
        bindText(stmt, 2, scope)
        if sqlite3_step(stmt) == SQLITE_ROW {
            return sqlite3_column_int64(stmt, 0)
        }
        return 0
    }

    // MARK: - Indexed File Items

    public func upsertItem(_ item: IndexedFileRecord) throws {
        let stmt = try prepare("""
            INSERT INTO indexed_items (
                id, site_id, remote_path, parent_id, name, is_dir, size,
                remote_modified, local_modified, content_version, metadata_version,
                hash_algorithm, hash_value, provider, can_write, sync_state,
                is_pinned_offline, local_cache_path, last_synced_at, last_error, generation
            ) VALUES (
                ?1, ?2, ?3, ?4, ?5, ?6, ?7,
                ?8, ?9, ?10, ?11,
                ?12, ?13, ?14, ?15, ?16,
                ?17, ?18, ?19, ?20, ?21
            )
            ON CONFLICT(id) DO UPDATE SET
                remote_path = excluded.remote_path,
                parent_id = excluded.parent_id,
                name = excluded.name,
                is_dir = excluded.is_dir,
                size = excluded.size,
                remote_modified = excluded.remote_modified,
                local_modified = excluded.local_modified,
                content_version = excluded.content_version,
                metadata_version = excluded.metadata_version,
                hash_algorithm = excluded.hash_algorithm,
                hash_value = excluded.hash_value,
                provider = excluded.provider,
                can_write = excluded.can_write,
                sync_state = excluded.sync_state,
                is_pinned_offline = excluded.is_pinned_offline,
                local_cache_path = excluded.local_cache_path,
                last_synced_at = excluded.last_synced_at,
                last_error = excluded.last_error,
                generation = excluded.generation;
        """)
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, item.id)
        bindText(stmt, 2, item.siteID.uuidString)
        bindText(stmt, 3, item.remotePath)
        bindText(stmt, 4, item.parentID)
        bindText(stmt, 5, item.name)
        sqlite3_bind_int(stmt, 6, item.isDir ? 1 : 0)
        sqlite3_bind_int64(stmt, 7, item.size)
        bindOptionalDate(stmt, 8, item.remoteModified)
        bindOptionalDate(stmt, 9, item.localModified)
        bindText(stmt, 10, item.contentVersion)
        bindText(stmt, 11, item.metadataVersion)
        bindOptionalText(stmt, 12, item.hashAlgorithm)
        bindOptionalText(stmt, 13, item.hashValue)
        bindOptionalText(stmt, 14, item.provider)
        sqlite3_bind_int(stmt, 15, item.canWrite ? 1 : 0)
        bindText(stmt, 16, item.syncState.rawValue)
        sqlite3_bind_int(stmt, 17, item.isPinnedOffline ? 1 : 0)
        bindOptionalText(stmt, 18, item.localCachePath)
        bindOptionalDate(stmt, 19, item.lastSyncedAt)
        bindOptionalText(stmt, 20, item.lastError)
        sqlite3_bind_int64(stmt, 21, item.generation)

        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw DatabaseError.stepFailed(lastErrorMessage())
        }
    }

    public func fetchItem(id: String) throws -> IndexedFileRecord? {
        let stmt = try prepare("SELECT * FROM indexed_items WHERE id = ?1 LIMIT 1;")
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, id)
        if sqlite3_step(stmt) == SQLITE_ROW {
            return readItemRow(stmt)
        }
        return nil
    }

    public func fetchItem(siteID: UUID, remotePath: String) throws -> IndexedFileRecord? {
        let stmt = try prepare("SELECT * FROM indexed_items WHERE site_id = ?1 AND remote_path = ?2 LIMIT 1;")
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, siteID.uuidString)
        bindText(stmt, 2, OpenListPath.normalize(remotePath))
        if sqlite3_step(stmt) == SQLITE_ROW {
            return readItemRow(stmt)
        }
        return nil
    }

    public func fetchChildren(siteID: UUID, parentID: String) throws -> [IndexedFileRecord] {
        let stmt = try prepare("""
            SELECT * FROM indexed_items
            WHERE site_id = ?1 AND parent_id = ?2 AND sync_state NOT IN ('deleted_locally', 'deleted_remotely')
            ORDER BY is_dir DESC, name COLLATE NOCASE ASC;
        """)
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, siteID.uuidString)
        bindText(stmt, 2, parentID)
        var items: [IndexedFileRecord] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let rec = readItemRow(stmt) { items.append(rec) }
        }
        return items
    }

    public func fetchAllItems(siteID: UUID) throws -> [IndexedFileRecord] {
        let stmt = try prepare("SELECT * FROM indexed_items WHERE site_id = ?1;")
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, siteID.uuidString)
        var items: [IndexedFileRecord] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let rec = readItemRow(stmt) { items.append(rec) }
        }
        return items
    }

    public func fetchChangedItems(siteID: UUID, sinceGeneration: Int64) throws -> [IndexedFileRecord] {
        let stmt = try prepare("""
            SELECT * FROM indexed_items
            WHERE site_id = ?1 AND generation > ?2
            ORDER BY generation ASC;
        """)
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, siteID.uuidString)
        sqlite3_bind_int64(stmt, 2, sinceGeneration)
        var items: [IndexedFileRecord] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let rec = readItemRow(stmt) { items.append(rec) }
        }
        return items
    }

    public func fetchItemsWithUnuploadedChanges(siteID: UUID? = nil) throws -> [IndexedFileRecord] {
        let sql: String
        if siteID != nil {
            sql = "SELECT * FROM indexed_items WHERE site_id = ?1 AND sync_state IN ('local_modified', 'uploading', 'conflict', 'error');"
        } else {
            sql = "SELECT * FROM indexed_items WHERE sync_state IN ('local_modified', 'uploading', 'conflict', 'error');"
        }
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        if let siteID {
            bindText(stmt, 1, siteID.uuidString)
        }
        var items: [IndexedFileRecord] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let rec = readItemRow(stmt) { items.append(rec) }
        }
        return items
    }

    public func deleteItem(id: String) throws {
        let stmt = try prepare("DELETE FROM indexed_items WHERE id = ?1;")
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, id)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw DatabaseError.stepFailed(lastErrorMessage())
        }
    }

    public func deleteItemsForSite(_ siteID: UUID) throws {
        let stmt = try prepare("DELETE FROM indexed_items WHERE site_id = ?1;")
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, siteID.uuidString)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw DatabaseError.stepFailed(lastErrorMessage())
        }
    }

    // MARK: - Transfer Tasks

    public func upsertTransfer(_ task: TransferTaskRecord) throws {
        let stmt = try prepare("""
            INSERT INTO transfer_tasks (
                id, kind, file_name, source_site_id, source_path, destination_site_id,
                destination_path, total_bytes, completed_bytes, bytes_per_second,
                state, retry_count, max_retries, expected_hash_algorithm, expected_hash_value,
                error_message, created_at, updated_at
            ) VALUES (
                ?1, ?2, ?3, ?4, ?5, ?6,
                ?7, ?8, ?9, ?10,
                ?11, ?12, ?13, ?14, ?15,
                ?16, ?17, ?18
            )
            ON CONFLICT(id) DO UPDATE SET
                total_bytes = excluded.total_bytes,
                completed_bytes = excluded.completed_bytes,
                bytes_per_second = excluded.bytes_per_second,
                state = excluded.state,
                retry_count = excluded.retry_count,
                error_message = excluded.error_message,
                updated_at = excluded.updated_at;
        """)
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, task.id.uuidString)
        bindText(stmt, 2, task.kind.rawValue)
        bindText(stmt, 3, task.fileName)
        bindOptionalText(stmt, 4, task.sourceSiteID?.uuidString)
        bindText(stmt, 5, task.sourcePath)
        bindOptionalText(stmt, 6, task.destinationSiteID?.uuidString)
        bindText(stmt, 7, task.destinationPath)
        sqlite3_bind_int64(stmt, 8, task.totalBytes)
        sqlite3_bind_int64(stmt, 9, task.completedBytes)
        sqlite3_bind_double(stmt, 10, task.bytesPerSecond)
        bindText(stmt, 11, task.state.rawValue)
        sqlite3_bind_int(stmt, 12, Int32(task.retryCount))
        sqlite3_bind_int(stmt, 13, Int32(task.maxRetries))
        bindOptionalText(stmt, 14, task.expectedHashAlgorithm)
        bindOptionalText(stmt, 15, task.expectedHashValue)
        bindOptionalText(stmt, 16, task.errorMessage)
        sqlite3_bind_double(stmt, 17, task.createdAt.timeIntervalSince1970)
        sqlite3_bind_double(stmt, 18, task.updatedAt.timeIntervalSince1970)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw DatabaseError.stepFailed(lastErrorMessage())
        }
    }

    public func fetchTransfers(limit: Int = 200) throws -> [TransferTaskRecord] {
        let stmt = try prepare("SELECT * FROM transfer_tasks ORDER BY updated_at DESC LIMIT ?1;")
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int(stmt, 1, Int32(limit))
        var rows: [TransferTaskRecord] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let r = readTransferRow(stmt) { rows.append(r) }
        }
        return rows
    }

    public func clearCompletedTransfers() throws {
        let stmt = try prepare("DELETE FROM transfer_tasks WHERE state IN ('completed', 'cancelled');")
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw DatabaseError.stepFailed(lastErrorMessage())
        }
    }

    // MARK: - Folder Sync Tasks

    public func saveFolderSyncTask(_ task: FolderSyncTask) throws {
        let data = try JSONEncoder().encode(task)
        let json = String(data: data, encoding: .utf8) ?? "{}"
        let stmt = try prepare("""
            INSERT INTO folder_sync_tasks(id, payload) VALUES (?1, ?2)
            ON CONFLICT(id) DO UPDATE SET payload = excluded.payload;
        """)
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, task.id.uuidString)
        bindText(stmt, 2, json)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw DatabaseError.stepFailed(lastErrorMessage())
        }
    }

    public func fetchFolderSyncTasks() throws -> [FolderSyncTask] {
        let stmt = try prepare("SELECT payload FROM folder_sync_tasks;")
        defer { sqlite3_finalize(stmt) }
        var tasks: [FolderSyncTask] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let text = readText(stmt, 0),
               let data = text.data(using: .utf8),
               let task = try? JSONDecoder().decode(FolderSyncTask.self, from: data) {
                tasks.append(task)
            }
        }
        return tasks
    }

    public func deleteFolderSyncTask(id: UUID) throws {
        let stmt = try prepare("DELETE FROM folder_sync_tasks WHERE id = ?1;")
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, id.uuidString)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw DatabaseError.stepFailed(lastErrorMessage())
        }
    }

    // MARK: - Conflicts

    public func saveConflict(_ conflict: SyncConflictRecord) throws {
        let stmt = try prepare("""
            INSERT INTO sync_conflicts(id, site_id, original_path, conflict_copy_path, reason, detected_at, resolved)
            VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)
            ON CONFLICT(id) DO UPDATE SET resolved = excluded.resolved;
        """)
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, conflict.id.uuidString)
        bindText(stmt, 2, conflict.siteID.uuidString)
        bindText(stmt, 3, conflict.originalPath)
        bindText(stmt, 4, conflict.conflictCopyPath)
        bindText(stmt, 5, conflict.reason)
        sqlite3_bind_double(stmt, 6, conflict.detectedAt.timeIntervalSince1970)
        sqlite3_bind_int(stmt, 7, conflict.resolved ? 1 : 0)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw DatabaseError.stepFailed(lastErrorMessage())
        }
    }

    public func fetchConflicts(includeResolved: Bool = false) throws -> [SyncConflictRecord] {
        let sql = includeResolved
            ? "SELECT id, site_id, original_path, conflict_copy_path, reason, detected_at, resolved FROM sync_conflicts ORDER BY detected_at DESC;"
            : "SELECT id, site_id, original_path, conflict_copy_path, reason, detected_at, resolved FROM sync_conflicts WHERE resolved = 0 ORDER BY detected_at DESC;"
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        var result: [SyncConflictRecord] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let idStr = readText(stmt, 0), let id = UUID(uuidString: idStr),
                  let siteStr = readText(stmt, 1), let siteID = UUID(uuidString: siteStr),
                  let orig = readText(stmt, 2),
                  let copy = readText(stmt, 3),
                  let reason = readText(stmt, 4) else { continue }
            result.append(SyncConflictRecord(
                id: id,
                siteID: siteID,
                originalPath: orig,
                conflictCopyPath: copy,
                reason: reason,
                detectedAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 5)),
                resolved: sqlite3_column_int(stmt, 6) != 0
            ))
        }
        return result
    }

    // MARK: - Favorites & Recents

    public func setFavorite(siteID: UUID, remotePath: String, isFavorite: Bool) throws {
        let norm = OpenListPath.normalize(remotePath)
        if isFavorite {
            let stmt = try prepare("""
                INSERT INTO favorites(site_id, remote_path, added_at) VALUES (?1, ?2, ?3)
                ON CONFLICT(site_id, remote_path) DO UPDATE SET added_at = excluded.added_at;
            """)
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, siteID.uuidString)
            bindText(stmt, 2, norm)
            sqlite3_bind_double(stmt, 3, Date().timeIntervalSince1970)
            guard sqlite3_step(stmt) == SQLITE_DONE else { throw DatabaseError.stepFailed(lastErrorMessage()) }
        } else {
            let stmt = try prepare("DELETE FROM favorites WHERE site_id = ?1 AND remote_path = ?2;")
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, siteID.uuidString)
            bindText(stmt, 2, norm)
            guard sqlite3_step(stmt) == SQLITE_DONE else { throw DatabaseError.stepFailed(lastErrorMessage()) }
        }
    }

    public func fetchFavorites(siteID: UUID) throws -> [String] {
        let stmt = try prepare("SELECT remote_path FROM favorites WHERE site_id = ?1 ORDER BY added_at DESC;")
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, siteID.uuidString)
        var paths: [String] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let p = readText(stmt, 0) { paths.append(p) }
        }
        return paths
    }

    public func recordRecentAccess(siteID: UUID, remotePath: String, name: String, isDir: Bool) throws {
        let stmt = try prepare("""
            INSERT INTO recent_items(site_id, remote_path, name, is_dir, accessed_at)
            VALUES (?1, ?2, ?3, ?4, ?5)
            ON CONFLICT(site_id, remote_path) DO UPDATE SET accessed_at = excluded.accessed_at;
        """)
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, siteID.uuidString)
        bindText(stmt, 2, OpenListPath.normalize(remotePath))
        bindText(stmt, 3, name)
        sqlite3_bind_int(stmt, 4, isDir ? 1 : 0)
        sqlite3_bind_double(stmt, 5, Date().timeIntervalSince1970)
        guard sqlite3_step(stmt) == SQLITE_DONE else { throw DatabaseError.stepFailed(lastErrorMessage()) }
    }

    public func fetchRecentItems(siteID: UUID, limit: Int = 50) throws -> [(path: String, name: String, isDir: Bool, accessedAt: Date)] {
        let stmt = try prepare("SELECT remote_path, name, is_dir, accessed_at FROM recent_items WHERE site_id = ?1 ORDER BY accessed_at DESC LIMIT ?2;")
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, siteID.uuidString)
        sqlite3_bind_int(stmt, 2, Int32(limit))
        var rows: [(String, String, Bool, Date)] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let p = readText(stmt, 0), let n = readText(stmt, 1) else { continue }
            rows.append((p, n, sqlite3_column_int(stmt, 2) != 0, Date(timeIntervalSince1970: sqlite3_column_double(stmt, 3))))
        }
        return rows
    }

    // MARK: - Audit Logs

    public func appendAuditLog(
        siteID: UUID? = nil,
        category: String,
        action: String,
        targetPath: String,
        outcome: String,
        detail: String
    ) throws {
        let stmt = try prepare("""
            INSERT INTO audit_logs(timestamp, site_id, category, action, target_path, outcome, detail)
            VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7);
        """)
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_double(stmt, 1, Date().timeIntervalSince1970)
        bindOptionalText(stmt, 2, siteID?.uuidString)
        bindText(stmt, 3, category)
        bindText(stmt, 4, action)
        bindText(stmt, 5, targetPath)
        bindText(stmt, 6, outcome)
        bindText(stmt, 7, detail)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw DatabaseError.stepFailed(lastErrorMessage())
        }
    }

    public func fetchAuditLogs(limit: Int = 200) throws -> [AuditLogEntry] {
        let stmt = try prepare("""
            SELECT id, timestamp, site_id, category, action, target_path, outcome, detail
            FROM audit_logs ORDER BY id DESC LIMIT ?1;
        """)
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int(stmt, 1, Int32(limit))
        var entries: [AuditLogEntry] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let id = sqlite3_column_int64(stmt, 0)
            let ts = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 1))
            let siteID = readText(stmt, 2).flatMap(UUID.init(uuidString:))
            entries.append(AuditLogEntry(
                id: id,
                timestamp: ts,
                siteID: siteID,
                category: readText(stmt, 3) ?? "",
                action: readText(stmt, 4) ?? "",
                targetPath: readText(stmt, 5) ?? "",
                outcome: readText(stmt, 6) ?? "",
                detail: readText(stmt, 7) ?? ""
            ))
        }
        return entries
    }

    // MARK: - Local Directory Index (Instant Subfolder Navigation & Offline Search)

    public func saveDirectoryListing(siteID: UUID, dirPath: String, listing: DirectoryListing) throws {
        guard let db else { throw DatabaseError.openFailed("数据库已关闭") }
        let normDir = OpenListPath.normalize(dirPath)
        try Self.execRaw(db, "BEGIN IMMEDIATE;")
        do {
            let delStmt = try prepare("DELETE FROM dir_index_entries WHERE site_id = ?1 AND dir_path = ?2;")
            defer { sqlite3_finalize(delStmt) }
            bindText(delStmt, 1, siteID.uuidString)
            bindText(delStmt, 2, normDir)
            guard sqlite3_step(delStmt) == SQLITE_DONE else {
                throw DatabaseError.stepFailed(lastErrorMessage())
            }

            let insStmt = try prepare("""
                INSERT OR REPLACE INTO dir_index_entries (
                    site_id, dir_path, remote_path, name, is_dir, size,
                    modified, created, sign, thumb, file_type, provider, can_write
                ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13);
            """)
            defer { sqlite3_finalize(insStmt) }

            for item in listing.items {
                sqlite3_reset(insStmt)
                sqlite3_clear_bindings(insStmt)
                bindText(insStmt, 1, siteID.uuidString)
                bindText(insStmt, 2, normDir)
                bindText(insStmt, 3, item.path)
                bindText(insStmt, 4, item.name)
                sqlite3_bind_int(insStmt, 5, item.isDir ? 1 : 0)
                sqlite3_bind_int64(insStmt, 6, item.size)
                bindOptionalDate(insStmt, 7, item.modified)
                bindOptionalDate(insStmt, 8, item.created)
                bindText(insStmt, 9, item.sign)
                bindText(insStmt, 10, item.thumb)
                sqlite3_bind_int(insStmt, 11, Int32(item.fileType))
                bindOptionalText(insStmt, 12, item.provider ?? listing.provider)
                sqlite3_bind_int(insStmt, 13, item.canWrite ? 1 : 0)
                guard sqlite3_step(insStmt) == SQLITE_DONE else {
                    throw DatabaseError.stepFailed(lastErrorMessage())
                }
            }

            let metaStmt = try prepare("""
                INSERT INTO dir_index_meta(site_id, dir_path, provider, can_write, indexed_at, item_count)
                VALUES (?1, ?2, ?3, ?4, ?5, ?6)
                ON CONFLICT(site_id, dir_path) DO UPDATE SET
                    provider = excluded.provider,
                    can_write = excluded.can_write,
                    indexed_at = excluded.indexed_at,
                    item_count = excluded.item_count;
            """)
            defer { sqlite3_finalize(metaStmt) }
            bindText(metaStmt, 1, siteID.uuidString)
            bindText(metaStmt, 2, normDir)
            bindText(metaStmt, 3, listing.provider)
            sqlite3_bind_int(metaStmt, 4, listing.canWrite ? 1 : 0)
            sqlite3_bind_double(metaStmt, 5, Date().timeIntervalSince1970)
            sqlite3_bind_int(metaStmt, 6, Int32(listing.items.count))
            guard sqlite3_step(metaStmt) == SQLITE_DONE else {
                throw DatabaseError.stepFailed(lastErrorMessage())
            }

            try Self.execRaw(db, "COMMIT;")
        } catch {
            try? Self.execRaw(db, "ROLLBACK;")
            throw error
        }
    }

    public func fetchCachedDirectoryListing(
        siteID: UUID,
        dirPath: String
    ) throws -> (listing: DirectoryListing, indexedAt: Date)? {
        let normDir = OpenListPath.normalize(dirPath)
        let metaStmt = try prepare("""
            SELECT provider, can_write, indexed_at
            FROM dir_index_meta
            WHERE site_id = ?1 AND dir_path = ?2
            LIMIT 1;
        """)
        defer { sqlite3_finalize(metaStmt) }
        bindText(metaStmt, 1, siteID.uuidString)
        bindText(metaStmt, 2, normDir)
        guard sqlite3_step(metaStmt) == SQLITE_ROW else {
            return nil
        }
        let provider = readText(metaStmt, 0) ?? ""
        let canWrite = sqlite3_column_int(metaStmt, 1) != 0
        let indexedAt = Date(timeIntervalSince1970: sqlite3_column_double(metaStmt, 2))

        let rowsStmt = try prepare("""
            SELECT remote_path, name, is_dir, size, modified, created, sign, thumb, file_type, provider, can_write, dir_path
            FROM dir_index_entries
            WHERE site_id = ?1 AND dir_path = ?2
            ORDER BY is_dir DESC, name COLLATE NOCASE ASC;
        """)
        defer { sqlite3_finalize(rowsStmt) }
        bindText(rowsStmt, 1, siteID.uuidString)
        bindText(rowsStmt, 2, normDir)

        var items: [RemoteFileItem] = []
        while sqlite3_step(rowsStmt) == SQLITE_ROW {
            if let item = readDirIndexEntry(rowsStmt) {
                items.append(item)
            }
        }
        let listing = DirectoryListing(
            path: normDir,
            items: items,
            total: items.count,
            provider: provider,
            canWrite: canWrite
        )
        return (listing, indexedAt)
    }

    public func searchLocalIndex(
        siteID: UUID,
        parentPath: String = "/",
        keywords: String,
        limit: Int = 200
    ) throws -> [RemoteFileItem] {
        let trimmed = keywords.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        let normParent = OpenListPath.normalize(parentPath)
        let likePattern = "%\(trimmed)%"

        let stmt: OpaquePointer
        if normParent == "/" {
            stmt = try prepare("""
                SELECT remote_path, name, is_dir, size, modified, created, sign, thumb, file_type, provider, can_write, dir_path
                FROM dir_index_entries
                WHERE site_id = ?1 AND name LIKE ?2 ESCAPE '\\'
                ORDER BY is_dir DESC, name COLLATE NOCASE ASC
                LIMIT ?3;
            """)
            bindText(stmt, 1, siteID.uuidString)
            bindText(stmt, 2, likePattern)
            sqlite3_bind_int(stmt, 3, Int32(limit))
        } else {
            stmt = try prepare("""
                SELECT remote_path, name, is_dir, size, modified, created, sign, thumb, file_type, provider, can_write, dir_path
                FROM dir_index_entries
                WHERE site_id = ?1 AND (dir_path = ?2 OR dir_path LIKE ?3) AND name LIKE ?4 ESCAPE '\\'
                ORDER BY is_dir DESC, name COLLATE NOCASE ASC
                LIMIT ?5;
            """)
            bindText(stmt, 1, siteID.uuidString)
            bindText(stmt, 2, normParent)
            bindText(stmt, 3, normParent + "/%")
            bindText(stmt, 4, likePattern)
            sqlite3_bind_int(stmt, 5, Int32(limit))
        }
        defer { sqlite3_finalize(stmt) }

        var results: [RemoteFileItem] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let item = readDirIndexEntry(stmt) {
                results.append(item)
            }
        }
        return results
    }

    /// Queries the existing global `dir_index_entries` table by lowercase file extensions — zero duplicate database.
    /// Filters by extension directly in SQL before `LIMIT` so large photo libraries never starve video/music/book results.
    public func queryIndexedFilesByExtensions(
        siteID: UUID,
        parentPath: String = "/",
        extensions: Set<String>,
        limit: Int = 5000
    ) throws -> [RemoteFileItem] {
        let cleanExts = extensions
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty && $0.allSatisfy { $0.isLetter || $0.isNumber } }
            .sorted()
        guard !cleanExts.isEmpty else { return [] }
        let normParent = OpenListPath.normalize(parentPath)
        let extSql = cleanExts.map { "LOWER(name) LIKE '%.\($0)'" }.joined(separator: " OR ")

        let stmt: OpaquePointer
        if normParent == "/" {
            stmt = try prepare("""
                SELECT remote_path, name, is_dir, size, modified, created, sign, thumb, file_type, provider, can_write, dir_path
                FROM dir_index_entries
                WHERE site_id = ?1 AND is_dir = 0 AND (\(extSql))
                ORDER BY modified DESC, name COLLATE NOCASE ASC
                LIMIT ?2;
            """)
            bindText(stmt, 1, siteID.uuidString)
            sqlite3_bind_int(stmt, 2, Int32(max(1, limit)))
        } else {
            stmt = try prepare("""
                SELECT remote_path, name, is_dir, size, modified, created, sign, thumb, file_type, provider, can_write, dir_path
                FROM dir_index_entries
                WHERE site_id = ?1 AND is_dir = 0 AND (dir_path = ?2 OR dir_path LIKE ?3) AND (\(extSql))
                ORDER BY modified DESC, name COLLATE NOCASE ASC
                LIMIT ?4;
            """)
            bindText(stmt, 1, siteID.uuidString)
            bindText(stmt, 2, normParent)
            bindText(stmt, 3, normParent + "/%")
            sqlite3_bind_int(stmt, 4, Int32(max(1, limit)))
        }
        defer { sqlite3_finalize(stmt) }

        var results: [RemoteFileItem] = []
        results.reserveCapacity(min(limit, 256))
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let item = readDirIndexEntry(stmt) {
                results.append(item)
            }
        }
        return results
    }

    /// Zero-network-call lookup of a folder's poster/cover image from the local SQLite directory index.
    /// Avoids turning top-level cloud drive root folders (e.g. `/夸克`, `/tianyi2`) into unrelated promo banners
    /// unless an explicit `poster`/`folder`/`cover` image exists.
    public func findFolderPosterInIndex(siteID: UUID, folderPath: String) throws -> RemoteFileItem? {
        let normDir = OpenListPath.normalize(folderPath)
        let depth = normDir == "/" ? 0 : normDir.split(separator: "/").count
        let stmt = try prepare("""
            SELECT remote_path, name, is_dir, size, modified, created, sign, thumb, file_type, provider, can_write, dir_path
            FROM dir_index_entries
            WHERE site_id = ?1 AND dir_path = ?2 AND is_dir = 0
            LIMIT 64;
        """)
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, siteID.uuidString)
        bindText(stmt, 2, normDir)

        var images: [RemoteFileItem] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let item = readDirIndexEntry(stmt), MediaSidecarMatcher.isPosterImageFileName(item.name) {
                images.append(item)
            }
        }
        guard !images.isEmpty else { return nil }
        // Priority: explicit poster / cover / folder / *-poster / *-thumb
        if let exact = images.first(where: {
            let stem = ($0.name as NSString).deletingPathExtension.lowercased()
            return stem == "poster" || stem == "folder" || stem == "cover"
                || stem.hasSuffix("-poster") || stem.hasSuffix("_poster")
                || stem.hasSuffix("-thumb") || stem.hasSuffix("_thumb")
        }) {
            return exact
        }
        // For top-level storage mount roots (depth <= 1, like `/夸克`, `/tianyi2`), keep crisp folder icon
        // instead of picking an arbitrary ad/promo screenshot sitting in the drive root.
        if depth <= 1 {
            return nil
        }
        return images.first
    }

    public struct IndexedVideoMissingSidecar: Sendable, Hashable {
        public let dirPath: String
        public let video: RemoteFileItem
        public let missingPoster: Bool
        public let missingNfo: Bool
        public let canWrite: Bool

        public init(dirPath: String, video: RemoteFileItem, missingPoster: Bool, missingNfo: Bool, canWrite: Bool) {
            self.dirPath = dirPath
            self.video = video
            self.missingPoster = missingPoster
            self.missingNfo = missingNfo
            self.canWrite = canWrite
        }
    }

    /// Scans the shared local SQLite directory index (`dir_index_entries` + `dir_index_meta`)
    /// to find every video missing a sibling poster/thumb image or `.nfo` metadata file.
    public func findIndexedVideosMissingSidecars(
        siteID: UUID,
        rootPath: String = "/"
    ) throws -> (totalVideos: Int, missing: [IndexedVideoMissingSidecar]) {
        let normRoot = OpenListPath.normalize(rootPath)
        // 1. Load writable flags per indexed directory
        var canWriteByDir: [String: Bool] = [:]
        let metaStmt: OpaquePointer
        if normRoot == "/" {
            metaStmt = try prepare("SELECT dir_path, can_write FROM dir_index_meta WHERE site_id = ?1;")
            bindText(metaStmt, 1, siteID.uuidString)
        } else {
            metaStmt = try prepare("SELECT dir_path, can_write FROM dir_index_meta WHERE site_id = ?1 AND (dir_path = ?2 OR dir_path LIKE ?3);")
            bindText(metaStmt, 1, siteID.uuidString)
            bindText(metaStmt, 2, normRoot)
            bindText(metaStmt, 3, normRoot + "/%")
        }
        defer { sqlite3_finalize(metaStmt) }
        while sqlite3_step(metaStmt) == SQLITE_ROW {
            if let raw = sqlite3_column_text(metaStmt, 0) {
                canWriteByDir[String(cString: raw)] = sqlite3_column_int(metaStmt, 1) != 0
            }
        }

        // 2. Load indexed non-directory entries grouped by dir_path
        let entryStmt: OpaquePointer
        if normRoot == "/" {
            entryStmt = try prepare("""
                SELECT remote_path, name, is_dir, size, modified, created, sign, thumb, file_type, provider, can_write, dir_path
                FROM dir_index_entries
                WHERE site_id = ?1 AND is_dir = 0
                ORDER BY dir_path ASC;
            """)
            bindText(entryStmt, 1, siteID.uuidString)
        } else {
            entryStmt = try prepare("""
                SELECT remote_path, name, is_dir, size, modified, created, sign, thumb, file_type, provider, can_write, dir_path
                FROM dir_index_entries
                WHERE site_id = ?1 AND is_dir = 0 AND (dir_path = ?2 OR dir_path LIKE ?3)
                ORDER BY dir_path ASC;
            """)
            bindText(entryStmt, 1, siteID.uuidString)
            bindText(entryStmt, 2, normRoot)
            bindText(entryStmt, 3, normRoot + "/%")
        }
        defer { sqlite3_finalize(entryStmt) }

        var byDir: [String: [RemoteFileItem]] = [:]
        while sqlite3_step(entryStmt) == SQLITE_ROW {
            if let item = readDirIndexEntry(entryStmt) {
                byDir[item.parentPath, default: []].append(item)
            }
        }

        var totalVideos = 0
        var missing: [IndexedVideoMissingSidecar] = []

        for (dirPath, files) in byDir.sorted(by: { $0.key < $1.key }) {
            let videos = files.filter { MediaSidecarMatcher.isVideoFileName($0.name) }
            guard !videos.isEmpty else { continue }
            totalVideos += videos.count

            let analysis = MediaSidecarMatcher.analyze(files, enabled: true, hideMatchedSidecars: false)
            let nfoStems = Set(files.compactMap { file -> String? in
                let ext = (file.name as NSString).pathExtension.lowercased()
                return ext == "nfo" ? (file.name as NSString).deletingPathExtension.lowercased() : nil
            })
            let dirWritable = canWriteByDir[dirPath] ?? true

            for video in videos {
                let stem = (video.name as NSString).deletingPathExtension.lowercased()
                let pairing = analysis.pairingsByVideoPath[video.path]
                let hasPoster = pairing != nil
                let hasNfo = pairing?.nfoItem != nil || nfoStems.contains(stem)
                if !hasPoster || !hasNfo {
                    missing.append(IndexedVideoMissingSidecar(
                        dirPath: dirPath,
                        video: video,
                        missingPoster: !hasPoster,
                        missingNfo: !hasNfo,
                        canWrite: dirWritable && video.canWrite
                    ))
                }
            }
        }

        return (totalVideos, missing)
    }

    public func localIndexStats(siteID: UUID) throws -> (directoryCount: Int, itemCount: Int) {
        let dStmt = try prepare("SELECT COUNT(*) FROM dir_index_meta WHERE site_id = ?1;")
        defer { sqlite3_finalize(dStmt) }
        bindText(dStmt, 1, siteID.uuidString)
        let dirs = sqlite3_step(dStmt) == SQLITE_ROW ? Int(sqlite3_column_int64(dStmt, 0)) : 0

        let iStmt = try prepare("SELECT COUNT(*) FROM dir_index_entries WHERE site_id = ?1;")
        defer { sqlite3_finalize(iStmt) }
        bindText(iStmt, 1, siteID.uuidString)
        let items = sqlite3_step(iStmt) == SQLITE_ROW ? Int(sqlite3_column_int64(iStmt, 0)) : 0
        return (dirs, items)
    }

    public func clearLocalIndex(siteID: UUID? = nil) throws {
        if let siteID {
            let s1 = try prepare("DELETE FROM dir_index_entries WHERE site_id = ?1;")
            defer { sqlite3_finalize(s1) }
            bindText(s1, 1, siteID.uuidString)
            _ = sqlite3_step(s1)

            let s2 = try prepare("DELETE FROM dir_index_meta WHERE site_id = ?1;")
            defer { sqlite3_finalize(s2) }
            bindText(s2, 1, siteID.uuidString)
            _ = sqlite3_step(s2)
        } else if let db {
            try Self.execRaw(db, "DELETE FROM dir_index_entries; DELETE FROM dir_index_meta;")
        }
    }

    public func invalidateDirectoryCache(siteID: UUID, dirPath: String) throws {
        let norm = OpenListPath.normalize(dirPath)
        let s1 = try prepare("DELETE FROM dir_index_meta WHERE site_id = ?1 AND dir_path = ?2;")
        defer { sqlite3_finalize(s1) }
        bindText(s1, 1, siteID.uuidString)
        bindText(s1, 2, norm)
        _ = sqlite3_step(s1)
    }

    // MARK: - Cloud Photos Library Persistence (Synology Photos-grade Timeline & Folder Store)

    public func savePhotoSource(_ source: PhotoSourceConfig) throws {
        let sql = """
        INSERT INTO photo_sources (id, site_id, remote_path, title, added_at, last_scanned_at, asset_count)
        VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)
        ON CONFLICT(site_id, remote_path) DO UPDATE SET
            title = excluded.title,
            last_scanned_at = COALESCE(excluded.last_scanned_at, photo_sources.last_scanned_at),
            asset_count = excluded.asset_count;
        """
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, source.id.uuidString)
        bindText(stmt, 2, source.siteID.uuidString)
        bindText(stmt, 3, OpenListPath.normalize(source.remotePath))
        bindText(stmt, 4, source.title)
        sqlite3_bind_double(stmt, 5, source.addedAt.timeIntervalSince1970)
        bindOptionalDate(stmt, 6, source.lastScannedAt)
        sqlite3_bind_int64(stmt, 7, Int64(source.assetCount))
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw DatabaseError.stepFailed(lastErrorMessage())
        }
    }

    public func fetchPhotoSources(siteID: UUID? = nil) throws -> [PhotoSourceConfig] {
        let sql = siteID != nil
            ? "SELECT id, site_id, remote_path, title, added_at, last_scanned_at, asset_count FROM photo_sources WHERE site_id = ?1 ORDER BY added_at ASC;"
            : "SELECT id, site_id, remote_path, title, added_at, last_scanned_at, asset_count FROM photo_sources ORDER BY added_at ASC;"
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        if let siteID { bindText(stmt, 1, siteID.uuidString) }
        var result: [PhotoSourceConfig] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let idStr = readText(stmt, 0), let id = UUID(uuidString: idStr),
                  let siteStr = readText(stmt, 1), let sID = UUID(uuidString: siteStr),
                  let path = readText(stmt, 2),
                  let title = readText(stmt, 3) else { continue }
            result.append(PhotoSourceConfig(
                id: id,
                siteID: sID,
                remotePath: path,
                title: title,
                addedAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 4)),
                lastScannedAt: readOptionalDate(stmt, 5),
                assetCount: Int(sqlite3_column_int64(stmt, 6))
            ))
        }
        return result
    }

    public func deletePhotoSource(id: UUID) throws {
        let s1 = try prepare("DELETE FROM photo_assets WHERE source_id = ?1;")
        defer { sqlite3_finalize(s1) }
        bindText(s1, 1, id.uuidString)
        _ = sqlite3_step(s1)

        let s2 = try prepare("DELETE FROM photo_sources WHERE id = ?1;")
        defer { sqlite3_finalize(s2) }
        bindText(s2, 1, id.uuidString)
        _ = sqlite3_step(s2)
    }

    public func upsertPhotoAssets(_ assets: [PhotoAsset]) throws {
        guard let db, !assets.isEmpty else { return }
        try Self.execRaw(db, "BEGIN IMMEDIATE TRANSACTION;")
        do {
            let sql = """
            INSERT INTO photo_assets (
                id, site_id, source_id, remote_path, parent_dir, name, size, media_type,
                taken_at, remote_modified, width, height, duration_seconds,
                camera_make, camera_model, lens_model, focal_length, aperture, iso, shutter_speed,
                gps_lat, gps_lon, paired_video_path, thumb_cache_key, remote_thumb_url, is_favorite, provider
            ) VALUES (
                ?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8,
                ?9, ?10, ?11, ?12, ?13,
                ?14, ?15, ?16, ?17, ?18, ?19, ?20,
                ?21, ?22, ?23, ?24,
                CASE WHEN EXISTS (SELECT 1 FROM dir_index_entries WHERE site_id=?2 AND remote_path=?4 AND thumb<>'')
                     THEN NULL ELSE ?25 END, ?26,
                CASE WHEN EXISTS (SELECT 1 FROM dir_index_entries WHERE site_id=?2 AND remote_path=?4 AND provider IS NOT NULL)
                     THEN NULL ELSE ?27 END
            )
            ON CONFLICT(site_id, remote_path) DO UPDATE SET
                source_id = excluded.source_id,
                parent_dir = excluded.parent_dir,
                name = excluded.name,
                size = excluded.size,
                media_type = excluded.media_type,
                taken_at = excluded.taken_at,
                remote_modified = excluded.remote_modified,
                width = CASE WHEN excluded.width > 0 THEN excluded.width ELSE photo_assets.width END,
                height = CASE WHEN excluded.height > 0 THEN excluded.height ELSE photo_assets.height END,
                duration_seconds = CASE WHEN excluded.duration_seconds > 0 THEN excluded.duration_seconds ELSE photo_assets.duration_seconds END,
                camera_make = COALESCE(excluded.camera_make, photo_assets.camera_make),
                camera_model = COALESCE(excluded.camera_model, photo_assets.camera_model),
                lens_model = COALESCE(excluded.lens_model, photo_assets.lens_model),
                focal_length = COALESCE(excluded.focal_length, photo_assets.focal_length),
                aperture = COALESCE(excluded.aperture, photo_assets.aperture),
                iso = COALESCE(excluded.iso, photo_assets.iso),
                shutter_speed = COALESCE(excluded.shutter_speed, photo_assets.shutter_speed),
                gps_lat = COALESCE(excluded.gps_lat, photo_assets.gps_lat),
                gps_lon = COALESCE(excluded.gps_lon, photo_assets.gps_lon),
                paired_video_path = COALESCE(excluded.paired_video_path, photo_assets.paired_video_path),
                thumb_cache_key = excluded.thumb_cache_key,
                remote_thumb_url = excluded.remote_thumb_url,
                provider = excluded.provider;
            """
            let stmt = try prepare(sql)
            defer { sqlite3_finalize(stmt) }

            for a in assets {
                sqlite3_reset(stmt)
                sqlite3_clear_bindings(stmt)
                bindText(stmt, 1, a.id)
                bindText(stmt, 2, a.siteID.uuidString)
                bindText(stmt, 3, a.sourceID.uuidString)
                bindText(stmt, 4, a.remotePath)
                bindText(stmt, 5, a.parentDir)
                bindText(stmt, 6, a.name)
                sqlite3_bind_int64(stmt, 7, a.size)
                bindText(stmt, 8, a.mediaType.rawValue)
                sqlite3_bind_double(stmt, 9, a.takenAt.timeIntervalSince1970)
                bindOptionalDate(stmt, 10, a.remoteModified)
                sqlite3_bind_int(stmt, 11, Int32(a.width))
                sqlite3_bind_int(stmt, 12, Int32(a.height))
                sqlite3_bind_double(stmt, 13, a.durationSeconds)
                bindOptionalText(stmt, 14, a.cameraMake)
                bindOptionalText(stmt, 15, a.cameraModel)
                bindOptionalText(stmt, 16, a.lensModel)
                bindOptionalText(stmt, 17, a.focalLength)
                bindOptionalText(stmt, 18, a.aperture)
                if let iso = a.iso { sqlite3_bind_int(stmt, 19, Int32(iso)) } else { sqlite3_bind_null(stmt, 19) }
                bindOptionalText(stmt, 20, a.shutterSpeed)
                if let lat = a.gpsLatitude { sqlite3_bind_double(stmt, 21, lat) } else { sqlite3_bind_null(stmt, 21) }
                if let lon = a.gpsLongitude { sqlite3_bind_double(stmt, 22, lon) } else { sqlite3_bind_null(stmt, 22) }
                bindOptionalText(stmt, 23, a.pairedVideoPath)
                bindText(stmt, 24, a.thumbCacheKey)
                bindOptionalText(stmt, 25, a.remoteThumbURL)
                sqlite3_bind_int(stmt, 26, a.isFavorite ? 1 : 0)
                bindOptionalText(stmt, 27, a.provider)
                guard sqlite3_step(stmt) == SQLITE_DONE else {
                    throw DatabaseError.stepFailed(lastErrorMessage())
                }
            }
            try Self.execRaw(db, "COMMIT;")
        } catch {
            try? Self.execRaw(db, "ROLLBACK;")
            throw error
        }
    }

    public func fetchPhotoAssets(
        siteID: UUID,
        sourceID: UUID? = nil,
        limit: Int = -1
    ) throws -> [PhotoAsset] {
        let scope = sourceID == nil ? "" : "AND p.source_id = ?2"
        let limitParam = sourceID == nil ? "?2" : "?3"
        let sql = """
            SELECT p.id, p.site_id, p.source_id, p.remote_path, p.parent_dir, p.name, p.size, p.media_type,
                   p.taken_at, p.remote_modified, p.width, p.height, p.duration_seconds,
                   p.camera_make, p.camera_model, p.lens_model, p.focal_length, p.aperture, p.iso, p.shutter_speed,
                   p.gps_lat, p.gps_lon, p.paired_video_path, p.thumb_cache_key,
                   COALESCE(NULLIF(d.thumb,''), p.remote_thumb_url), p.is_favorite, COALESCE(d.provider,p.provider)
            FROM photo_assets p LEFT JOIN dir_index_entries d
              ON d.site_id=p.site_id AND d.remote_path=p.remote_path
            WHERE p.site_id = ?1 \(scope)
            ORDER BY p.taken_at DESC
            LIMIT \(limitParam);
            """
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, siteID.uuidString)
        if let sourceID {
            bindText(stmt, 2, sourceID.uuidString)
            sqlite3_bind_int(stmt, 3, Int32(limit))
        } else {
            sqlite3_bind_int(stmt, 2, Int32(limit))
        }
        var results: [PhotoAsset] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let asset = readPhotoAssetRow(stmt) {
                results.append(asset)
            }
        }
        return results
    }

    public func fetchExistingPhotoSignatures(sourceID: UUID) throws -> [String: (size: Int64, modified: TimeInterval?)] {
        let stmt = try prepare("SELECT remote_path, size, remote_modified FROM photo_assets WHERE source_id = ?1;")
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, sourceID.uuidString)
        var map: [String: (size: Int64, modified: TimeInterval?)] = [:]
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let path = readText(stmt, 0) else { continue }
            let sz = sqlite3_column_int64(stmt, 1)
            let mod = sqlite3_column_type(stmt, 2) == SQLITE_NULL ? nil : sqlite3_column_double(stmt, 2)
            map[path] = (sz, mod)
        }
        return map
    }

    public func togglePhotoFavorite(id: String) throws -> Bool {
        let sel = try prepare("SELECT is_favorite FROM photo_assets WHERE id = ?1;")
        defer { sqlite3_finalize(sel) }
        bindText(sel, 1, id)
        let current = sqlite3_step(sel) == SQLITE_ROW ? sqlite3_column_int(sel, 0) != 0 : false
        let next = !current
        let upd = try prepare("UPDATE photo_assets SET is_favorite = ?1 WHERE id = ?2;")
        defer { sqlite3_finalize(upd) }
        sqlite3_bind_int(upd, 1, next ? 1 : 0)
        bindText(upd, 2, id)
        _ = sqlite3_step(upd)
        return next
    }

    public func updatePhotoSourceScanStats(sourceID: UUID, scannedAt: Date) throws -> Int {
        let cntStmt = try prepare("SELECT COUNT(*) FROM photo_assets WHERE source_id = ?1;")
        defer { sqlite3_finalize(cntStmt) }
        bindText(cntStmt, 1, sourceID.uuidString)
        let count = sqlite3_step(cntStmt) == SQLITE_ROW ? Int(sqlite3_column_int64(cntStmt, 0)) : 0

        let upd = try prepare("UPDATE photo_sources SET last_scanned_at = ?1, asset_count = ?2 WHERE id = ?3;")
        defer { sqlite3_finalize(upd) }
        sqlite3_bind_double(upd, 1, scannedAt.timeIntervalSince1970)
        sqlite3_bind_int64(upd, 2, Int64(count))
        bindText(upd, 3, sourceID.uuidString)
        _ = sqlite3_step(upd)
        return count
    }

    private func readPhotoAssetRow(_ stmt: OpaquePointer) -> PhotoAsset? {
        guard let siteStr = readText(stmt, 1), let siteID = UUID(uuidString: siteStr),
              let srcStr = readText(stmt, 2), let sourceID = UUID(uuidString: srcStr),
              let remotePath = readText(stmt, 3),
              let parentDir = readText(stmt, 4),
              let name = readText(stmt, 5),
              let typeRaw = readText(stmt, 7), let mediaType = PhotoMediaType(rawValue: typeRaw),
              let thumbKey = readText(stmt, 23) else {
            return nil
        }
        let iso: Int? = sqlite3_column_type(stmt, 18) == SQLITE_NULL ? nil : Int(sqlite3_column_int(stmt, 18))
        let lat: Double? = sqlite3_column_type(stmt, 20) == SQLITE_NULL ? nil : sqlite3_column_double(stmt, 20)
        let lon: Double? = sqlite3_column_type(stmt, 21) == SQLITE_NULL ? nil : sqlite3_column_double(stmt, 21)
        return PhotoAsset(
            siteID: siteID,
            sourceID: sourceID,
            remotePath: remotePath,
            parentDir: parentDir,
            name: name,
            size: sqlite3_column_int64(stmt, 6),
            mediaType: mediaType,
            takenAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 8)),
            remoteModified: readOptionalDate(stmt, 9),
            width: Int(sqlite3_column_int(stmt, 10)),
            height: Int(sqlite3_column_int(stmt, 11)),
            durationSeconds: sqlite3_column_double(stmt, 12),
            cameraMake: readText(stmt, 13),
            cameraModel: readText(stmt, 14),
            lensModel: readText(stmt, 15),
            focalLength: readText(stmt, 16),
            aperture: readText(stmt, 17),
            iso: iso,
            shutterSpeed: readText(stmt, 19),
            gpsLatitude: lat,
            gpsLongitude: lon,
            pairedVideoPath: readText(stmt, 22),
            thumbCacheKey: thumbKey,
            remoteThumbURL: readText(stmt, 24),
            isFavorite: sqlite3_column_int(stmt, 25) != 0,
            provider: readText(stmt, 26)
        )
    }

    private func readDirIndexEntry(_ stmt: OpaquePointer) -> RemoteFileItem? {
        guard let remotePath = readText(stmt, 0),
              let name = readText(stmt, 1) else { return nil }
        return RemoteFileItem(
            name: name,
            path: remotePath,
            parentPath: readText(stmt, 11),
            size: sqlite3_column_int64(stmt, 3),
            isDir: sqlite3_column_int(stmt, 2) != 0,
            modified: readOptionalDate(stmt, 4),
            created: readOptionalDate(stmt, 5),
            sign: readText(stmt, 6) ?? "",
            thumb: readText(stmt, 7) ?? "",
            fileType: Int(sqlite3_column_int(stmt, 8)),
            hashInfo: [:],
            provider: readText(stmt, 9),
            rawURL: nil,
            canWrite: sqlite3_column_int(stmt, 10) != 0
        )
    }

    // MARK: - Helpers

    private func lastErrorMessage() -> String {
        db.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "unknown sqlite error"
    }

    private func bindText(_ stmt: OpaquePointer, _ idx: Int32, _ value: String) {
        sqlite3_bind_text(stmt, idx, value, -1, SQLITE_TRANSIENT_PTR)
    }

    private func bindOptionalText(_ stmt: OpaquePointer, _ idx: Int32, _ value: String?) {
        if let value {
            sqlite3_bind_text(stmt, idx, value, -1, SQLITE_TRANSIENT_PTR)
        } else {
            sqlite3_bind_null(stmt, idx)
        }
    }

    private func bindOptionalDate(_ stmt: OpaquePointer, _ idx: Int32, _ value: Date?) {
        if let value {
            sqlite3_bind_double(stmt, idx, value.timeIntervalSince1970)
        } else {
            sqlite3_bind_null(stmt, idx)
        }
    }

    private func readText(_ stmt: OpaquePointer, _ idx: Int32) -> String? {
        guard sqlite3_column_type(stmt, idx) != SQLITE_NULL,
              let ptr = sqlite3_column_text(stmt, idx) else { return nil }
        return String(cString: ptr)
    }

    private func readOptionalDate(_ stmt: OpaquePointer, _ idx: Int32) -> Date? {
        guard sqlite3_column_type(stmt, idx) != SQLITE_NULL else { return nil }
        return Date(timeIntervalSince1970: sqlite3_column_double(stmt, idx))
    }

    private func readItemRow(_ stmt: OpaquePointer) -> IndexedFileRecord? {
        guard let id = readText(stmt, 0),
              let siteStr = readText(stmt, 1), let siteID = UUID(uuidString: siteStr),
              let remotePath = readText(stmt, 2),
              let parentID = readText(stmt, 3),
              let name = readText(stmt, 4),
              let contentVersion = readText(stmt, 9),
              let metadataVersion = readText(stmt, 10),
              let stateRaw = readText(stmt, 15),
              let syncState = SyncItemState(rawValue: stateRaw) else {
            return nil
        }
        return IndexedFileRecord(
            id: id,
            siteID: siteID,
            remotePath: remotePath,
            parentID: parentID,
            name: name,
            isDir: sqlite3_column_int(stmt, 5) != 0,
            size: sqlite3_column_int64(stmt, 6),
            remoteModified: readOptionalDate(stmt, 7),
            localModified: readOptionalDate(stmt, 8),
            contentVersion: contentVersion,
            metadataVersion: metadataVersion,
            hashAlgorithm: readText(stmt, 11),
            hashValue: readText(stmt, 12),
            provider: readText(stmt, 13),
            canWrite: sqlite3_column_int(stmt, 14) != 0,
            syncState: syncState,
            isPinnedOffline: sqlite3_column_int(stmt, 16) != 0,
            localCachePath: readText(stmt, 17),
            lastSyncedAt: readOptionalDate(stmt, 18),
            lastError: readText(stmt, 19),
            generation: sqlite3_column_int64(stmt, 20)
        )
    }

    private func readTransferRow(_ stmt: OpaquePointer) -> TransferTaskRecord? {
        guard let idStr = readText(stmt, 0), let id = UUID(uuidString: idStr),
              let kindRaw = readText(stmt, 1), let kind = TransferKind(rawValue: kindRaw),
              let fileName = readText(stmt, 2),
              let sourcePath = readText(stmt, 4),
              let destPath = readText(stmt, 6),
              let stateRaw = readText(stmt, 10), let state = TransferState(rawValue: stateRaw) else {
            return nil
        }
        return TransferTaskRecord(
            id: id,
            kind: kind,
            fileName: fileName,
            sourceSiteID: readText(stmt, 3).flatMap(UUID.init(uuidString:)),
            sourcePath: sourcePath,
            destinationSiteID: readText(stmt, 5).flatMap(UUID.init(uuidString:)),
            destinationPath: destPath,
            totalBytes: sqlite3_column_int64(stmt, 7),
            completedBytes: sqlite3_column_int64(stmt, 8),
            bytesPerSecond: sqlite3_column_double(stmt, 9),
            state: state,
            retryCount: Int(sqlite3_column_int(stmt, 11)),
            maxRetries: Int(sqlite3_column_int(stmt, 12)),
            expectedHashAlgorithm: readText(stmt, 13),
            expectedHashValue: readText(stmt, 14),
            errorMessage: readText(stmt, 15),
            createdAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 16)),
            updatedAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 17))
        )
    }
}
