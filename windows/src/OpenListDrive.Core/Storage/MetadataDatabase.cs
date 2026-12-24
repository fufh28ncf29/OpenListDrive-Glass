using System.Reflection;
using System.Text.Json;
using Microsoft.Data.Sqlite;
using OpenListDrive.Core.Media;
using OpenListDrive.Core.Models;
using OpenListDrive.Core.Paths;

namespace OpenListDrive.Core.Storage;

/// <summary>
/// Thread-safe ACID SQLite WAL metadata store sharing the canonical `shared/sqlite-schema-v1.sql` schema with macOS.
/// Stores site-isolated sync items, local directory index, transfer queue, folder sync tasks, conflicts,
/// favorites, recents, share records, CFAPI sync roots, WinFsp virtual drive mounts, and audit logs.
/// </summary>
public sealed class MetadataDatabase : IDisposable
{
    private readonly SqliteConnection _conn;
    private readonly SemaphoreSlim _gate = new(1, 1);

    public string DatabasePath { get; }

    public MetadataDatabase(string databasePath)
    {
        DatabasePath = databasePath;
        Directory.CreateDirectory(Path.GetDirectoryName(databasePath)!);

        var csb = new SqliteConnectionStringBuilder
        {
            DataSource = databasePath,
            Mode = SqliteOpenMode.ReadWriteCreate,
            Cache = SqliteCacheMode.Shared
        };
        _conn = new SqliteConnection(csb.ToString());
        _conn.Open();
        RunMigrations();
    }

    public void Dispose()
    {
        _gate.Dispose();
        _conn.Dispose();
    }

    private void RunMigrations()
    {
        var asm = Assembly.GetExecutingAssembly();
        using var stream = asm.GetManifestResourceStream("OpenListDrive.Shared.sqlite-schema-v1.sql")
            ?? throw new InvalidOperationException("Embedded sqlite-schema-v1.sql not found");
        using var reader = new StreamReader(stream);
        var sql = reader.ReadToEnd();
        using var cmd = _conn.CreateCommand();
        cmd.CommandText = sql;
        cmd.ExecuteNonQuery();
        cmd.CommandText = """
            CREATE TABLE IF NOT EXISTS gallery_settings(id INTEGER PRIMARY KEY CHECK(id=1), sources TEXT NOT NULL);
            CREATE TABLE IF NOT EXISTS gallery_metadata(
                site_id TEXT NOT NULL, remote_path TEXT NOT NULL, details TEXT NOT NULL,
                PRIMARY KEY(site_id, remote_path)
            ) WITHOUT ROWID;
            CREATE TABLE IF NOT EXISTS library_scopes(
                scope_id TEXT PRIMARY KEY,
                site_id TEXT NOT NULL,
                root_path TEXT NOT NULL,
                kind TEXT NOT NULL,
                scrape_provider TEXT NOT NULL DEFAULT 'tmdb',
                writeback_nfo INTEGER NOT NULL DEFAULT 1,
                label TEXT NOT NULL DEFAULT '',
                created_at REAL NOT NULL
            );
            CREATE TABLE IF NOT EXISTS media_enrichment(
                site_id TEXT NOT NULL,
                remote_path TEXT NOT NULL,
                kind TEXT NOT NULL,
                title TEXT NOT NULL,
                original_title TEXT NOT NULL DEFAULT '',
                year INTEGER,
                overview TEXT NOT NULL DEFAULT '',
                rating REAL,
                tmdb_id INTEGER,
                bangumi_id INTEGER,
                season_num INTEGER,
                episode_num INTEGER,
                poster_url TEXT NOT NULL DEFAULT '',
                backdrop_url TEXT NOT NULL DEFAULT '',
                genres TEXT NOT NULL DEFAULT '',
                cast_json TEXT NOT NULL DEFAULT '[]',
                source TEXT NOT NULL DEFAULT 'local',
                updated_at REAL NOT NULL,
                PRIMARY KEY(site_id, remote_path)
            ) WITHOUT ROWID;
            CREATE TABLE IF NOT EXISTS asset_tags(
                site_id TEXT NOT NULL,
                remote_path TEXT NOT NULL,
                kind TEXT NOT NULL,
                title TEXT NOT NULL DEFAULT '',
                artist TEXT NOT NULL DEFAULT '',
                album TEXT NOT NULL DEFAULT '',
                track_num INTEGER,
                duration_sec REAL,
                cover_ref TEXT NOT NULL DEFAULT '',
                extra_json TEXT NOT NULL DEFAULT '{}',
                updated_at REAL NOT NULL,
                PRIMARY KEY(site_id, remote_path)
            ) WITHOUT ROWID;
            CREATE TABLE IF NOT EXISTS playback_progress(
                site_id TEXT NOT NULL,
                remote_path TEXT NOT NULL,
                kind TEXT NOT NULL,
                position_sec REAL NOT NULL DEFAULT 0,
                duration_sec REAL NOT NULL DEFAULT 0,
                cfi_or_page TEXT NOT NULL DEFAULT '',
                bookmarks_json TEXT NOT NULL DEFAULT '[]',
                subtitle_pref TEXT NOT NULL DEFAULT '',
                audio_pref TEXT NOT NULL DEFAULT '',
                updated_at REAL NOT NULL,
                PRIMARY KEY(site_id, remote_path)
            ) WITHOUT ROWID;
            """;
        cmd.ExecuteNonQuery();
    }

    // Only album-specific state is persistent here. Links and provider fields
    // come from the existing site/path index. Evicting a listing keeps favorites.
    public sealed record GalleryRow(Guid Site, string Path, string Details,
        string Sign = "", string Thumb = "", string? Provider = null);

    public (string? Sources, List<GalleryRow> Rows) ReadGallery()
    {
        _gate.Wait();
        try
        {
            using var cmd = _conn.CreateCommand();
            cmd.CommandText = "SELECT sources FROM gallery_settings WHERE id=1";
            var sources = cmd.ExecuteScalar() as string;
            cmd.CommandText = """
                SELECT g.site_id,g.remote_path,g.details,COALESCE(d.sign,''),COALESCE(d.thumb,''),d.provider
                FROM gallery_metadata g LEFT JOIN dir_index_entries d
                ON g.site_id=d.site_id AND g.remote_path=d.remote_path
                """;
            using var reader = cmd.ExecuteReader();
            var rows = new List<GalleryRow>();
            while (reader.Read())
                rows.Add(new GalleryRow(Guid.Parse(reader.GetString(0)), reader.GetString(1), reader.GetString(2),
                    reader.GetString(3), reader.GetString(4), reader.IsDBNull(5) ? null : reader.GetString(5)));
            return (sources, rows);
        }
        finally { _gate.Release(); }
    }

    // A null sources value updates a single existing photo (favorite or EXIF).
    public void WriteGallery(string? sources, IEnumerable<GalleryRow> rows)
    {
        _gate.Wait();
        try
        {
            using var tx = _conn.BeginTransaction();
            using var cmd = _conn.CreateCommand();
            cmd.Transaction = tx;
            if (sources != null)
            {
                cmd.CommandText = "INSERT OR REPLACE INTO gallery_settings VALUES(1,$sources); DELETE FROM gallery_metadata;";
                cmd.Parameters.AddWithValue("$sources", sources);
                cmd.ExecuteNonQuery();
                cmd.Parameters.Clear();
            }
            cmd.CommandText = sources == null
                ? "UPDATE gallery_metadata SET details=$data WHERE site_id=$sid AND remote_path=$path"
                : "INSERT OR REPLACE INTO gallery_metadata(site_id,remote_path,details) VALUES($sid,$path,$data)";
            var site = cmd.Parameters.Add("$sid", SqliteType.Text);
            var path = cmd.Parameters.Add("$path", SqliteType.Text);
            var details = cmd.Parameters.Add("$data", SqliteType.Text);
            foreach (var row in rows)
            {
                site.Value = row.Site.ToString("D");
                path.Value = row.Path;
                details.Value = row.Details;
                cmd.ExecuteNonQuery();
            }
            tx.Commit();
        }
        finally { _gate.Release(); }
    }

    // MARK: - Anchor / Generation

    public async Task<long> NextGenerationAsync(Guid siteId, string scope = "working_set", CancellationToken ct = default)
    {
        await _gate.WaitAsync(ct);
        try
        {
            long current = 0;
            using (var sel = _conn.CreateCommand())
            {
                sel.CommandText = "SELECT generation FROM sync_anchors WHERE site_id = $s AND scope = $sc;";
                sel.Parameters.AddWithValue("$s", siteId.ToString("D"));
                sel.Parameters.AddWithValue("$sc", scope);
                var obj = sel.ExecuteScalar();
                if (obj is long l) current = l;
            }
            var next = current + 1;
            using var up = _conn.CreateCommand();
            up.CommandText = """
                INSERT INTO sync_anchors(site_id, scope, generation, updated_at)
                VALUES ($s, $sc, $g, $t)
                ON CONFLICT(site_id, scope) DO UPDATE SET generation = excluded.generation, updated_at = excluded.updated_at;
                """;
            up.Parameters.AddWithValue("$s", siteId.ToString("D"));
            up.Parameters.AddWithValue("$sc", scope);
            up.Parameters.AddWithValue("$g", next);
            up.Parameters.AddWithValue("$t", DateTimeOffset.UtcNow.ToUnixTimeSeconds());
            up.ExecuteNonQuery();
            return next;
        }
        finally { _gate.Release(); }
    }

    // MARK: - Indexed File Items (Sync Baseline)

    public async Task UpsertItemAsync(IndexedFileRecord item, CancellationToken ct = default)
    {
        await _gate.WaitAsync(ct);
        try
        {
            using var cmd = _conn.CreateCommand();
            cmd.CommandText = """
                INSERT INTO indexed_items (
                    id, site_id, remote_path, parent_id, name, is_dir, size,
                    remote_modified, local_modified, content_version, metadata_version,
                    hash_algorithm, hash_value, provider, can_write, sync_state,
                    is_pinned_offline, local_cache_path, last_synced_at, last_error, generation
                ) VALUES (
                    $id, $sid, $rp, $pid, $name, $dir, $sz,
                    $rm, $lm, $cv, $mv,
                    $ha, $hv, $prov, $cw, $st,
                    $pin, $lcp, $lsa, $err, $gen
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
                """;
            cmd.Parameters.AddWithValue("$id", item.Id);
            cmd.Parameters.AddWithValue("$sid", item.SiteId.ToString("D"));
            cmd.Parameters.AddWithValue("$rp", OpenListPath.Normalize(item.RemotePath));
            cmd.Parameters.AddWithValue("$pid", item.ParentId);
            cmd.Parameters.AddWithValue("$name", item.Name);
            cmd.Parameters.AddWithValue("$dir", item.IsDir ? 1 : 0);
            cmd.Parameters.AddWithValue("$sz", item.Size);
            cmd.Parameters.AddWithValue("$rm", item.RemoteModified.HasValue ? item.RemoteModified.Value.ToUnixTimeMilliseconds() / 1000.0 : DBNull.Value);
            cmd.Parameters.AddWithValue("$lm", item.LocalModified.HasValue ? item.LocalModified.Value.ToUnixTimeMilliseconds() / 1000.0 : DBNull.Value);
            cmd.Parameters.AddWithValue("$cv", item.ContentVersion);
            cmd.Parameters.AddWithValue("$mv", item.MetadataVersion);
            cmd.Parameters.AddWithValue("$ha", (object?)item.HashAlgorithm ?? DBNull.Value);
            cmd.Parameters.AddWithValue("$hv", (object?)item.HashValue ?? DBNull.Value);
            cmd.Parameters.AddWithValue("$prov", (object?)item.Provider ?? DBNull.Value);
            cmd.Parameters.AddWithValue("$cw", item.CanWrite ? 1 : 0);
            cmd.Parameters.AddWithValue("$st", item.SyncState.ToString());
            cmd.Parameters.AddWithValue("$pin", item.IsPinnedOffline ? 1 : 0);
            cmd.Parameters.AddWithValue("$lcp", (object?)item.LocalCachePath ?? DBNull.Value);
            cmd.Parameters.AddWithValue("$lsa", item.LastSyncedAt.HasValue ? item.LastSyncedAt.Value.ToUnixTimeMilliseconds() / 1000.0 : DBNull.Value);
            cmd.Parameters.AddWithValue("$err", (object?)item.LastError ?? DBNull.Value);
            cmd.Parameters.AddWithValue("$gen", item.Generation);
            cmd.ExecuteNonQuery();
        }
        finally { _gate.Release(); }
    }

    // Do not replace rows belonging to the two-way sync engine, or race a newly queued edit.
    public async Task MarkPlaceholderReleasedAsync(Guid siteId, string remotePath, string filePath)
    {
        await _gate.WaitAsync();
        try
        {
            using var cmd = _conn.CreateCommand();
            cmd.CommandText = """
                UPDATE indexed_items SET sync_state='CloudOnly', is_pinned_offline=0, local_cache_path=NULL,
                    local_modified=NULL
                WHERE site_id=$sid AND remote_path=$rp AND parent_id='cfapi'
                AND local_cache_path=$file COLLATE NOCASE AND sync_state IN ('Synced','CloudOnly');
                """;
            cmd.Parameters.AddWithValue("$sid", siteId.ToString("D"));
            cmd.Parameters.AddWithValue("$rp", OpenListPath.Normalize(remotePath));
            cmd.Parameters.AddWithValue("$file", filePath);
            await cmd.ExecuteNonQueryAsync();
        }
        finally { _gate.Release(); }
    }

    public async Task<IndexedFileRecord?> FetchItemAsync(Guid siteId, string remotePath, CancellationToken ct = default)
    {
        await _gate.WaitAsync(ct);
        try
        {
            using var cmd = _conn.CreateCommand();
            cmd.CommandText = "SELECT * FROM indexed_items WHERE site_id = $sid AND remote_path = $rp LIMIT 1;";
            cmd.Parameters.AddWithValue("$sid", siteId.ToString("D"));
            cmd.Parameters.AddWithValue("$rp", OpenListPath.Normalize(remotePath));
            using var r = cmd.ExecuteReader();
            return r.Read() ? ReadIndexedItem(r) : null;
        }
        finally { _gate.Release(); }
    }

    public async Task<List<IndexedFileRecord>> FetchAllItemsAsync(Guid siteId, CancellationToken ct = default)
    {
        await _gate.WaitAsync(ct);
        try
        {
            using var cmd = _conn.CreateCommand();
            cmd.CommandText = "SELECT * FROM indexed_items WHERE site_id = $sid;";
            cmd.Parameters.AddWithValue("$sid", siteId.ToString("D"));
            using var r = cmd.ExecuteReader();
            var list = new List<IndexedFileRecord>();
            while (r.Read()) list.Add(ReadIndexedItem(r));
            return list;
        }
        finally { _gate.Release(); }
    }

    public async Task<List<IndexedFileRecord>> FetchUnuploadedItemsAsync(Guid siteId, CancellationToken ct = default)
    {
        await _gate.WaitAsync(ct);
        try
        {
            using var cmd = _conn.CreateCommand();
            cmd.CommandText = "SELECT * FROM indexed_items WHERE site_id = $sid AND sync_state IN ('LocalModified', 'Uploading', 'Conflict', 'Error');";
            cmd.Parameters.AddWithValue("$sid", siteId.ToString("D"));
            using var r = cmd.ExecuteReader();
            var list = new List<IndexedFileRecord>();
            while (r.Read()) list.Add(ReadIndexedItem(r));
            return list;
        }
        finally { _gate.Release(); }
    }

    public async Task DeleteItemAsync(string id, CancellationToken ct = default)
    {
        await _gate.WaitAsync(ct);
        try
        {
            using var cmd = _conn.CreateCommand();
            cmd.CommandText = "DELETE FROM indexed_items WHERE id = $id;";
            cmd.Parameters.AddWithValue("$id", id);
            cmd.ExecuteNonQuery();
        }
        finally { _gate.Release(); }
    }

    // MARK: - Local Directory Index (Instant Subfolder Navigation & Offline Search)

    public async Task SaveDirectoryListingAsync(Guid siteId, string dirPath, DirectoryListing listing, CancellationToken ct = default)
    {
        var normDir = OpenListPath.Normalize(dirPath);
        await _gate.WaitAsync(ct);
        try
        {
            using var tx = _conn.BeginTransaction();
            using (var del = _conn.CreateCommand())
            {
                del.Transaction = tx;
                del.CommandText = "DELETE FROM dir_index_entries WHERE site_id = $sid AND dir_path = $dp;";
                del.Parameters.AddWithValue("$sid", siteId.ToString("D"));
                del.Parameters.AddWithValue("$dp", normDir);
                del.ExecuteNonQuery();
            }

            using (var ins = _conn.CreateCommand())
            {
                ins.Transaction = tx;
                ins.CommandText = """
                    INSERT OR REPLACE INTO dir_index_entries (
                        site_id, dir_path, remote_path, name, is_dir, size,
                        modified, created, sign, thumb, file_type, provider, can_write
                    ) VALUES ($sid, $dp, $rp, $name, $dir, $sz, $mod, $cre, $sign, $th, $ft, $prov, $cw);
                    """;
                var pSid = ins.Parameters.Add("$sid", SqliteType.Text);
                var pDp = ins.Parameters.Add("$dp", SqliteType.Text);
                var pRp = ins.Parameters.Add("$rp", SqliteType.Text);
                var pName = ins.Parameters.Add("$name", SqliteType.Text);
                var pDir = ins.Parameters.Add("$dir", SqliteType.Integer);
                var pSz = ins.Parameters.Add("$sz", SqliteType.Integer);
                var pMod = ins.Parameters.Add("$mod", SqliteType.Real);
                var pCre = ins.Parameters.Add("$cre", SqliteType.Real);
                var pSign = ins.Parameters.Add("$sign", SqliteType.Text);
                var pTh = ins.Parameters.Add("$th", SqliteType.Text);
                var pFt = ins.Parameters.Add("$ft", SqliteType.Integer);
                var pProv = ins.Parameters.Add("$prov", SqliteType.Text);
                var pCw = ins.Parameters.Add("$cw", SqliteType.Integer);

                pSid.Value = siteId.ToString("D");
                pDp.Value = normDir;
                foreach (var item in listing.Items)
                {
                    pRp.Value = item.Path;
                    pName.Value = item.Name;
                    pDir.Value = item.IsDir ? 1 : 0;
                    pSz.Value = item.Size;
                    pMod.Value = item.Modified.HasValue ? item.Modified.Value.ToUnixTimeMilliseconds() / 1000.0 : DBNull.Value;
                    pCre.Value = item.Created.HasValue ? item.Created.Value.ToUnixTimeMilliseconds() / 1000.0 : DBNull.Value;
                    pSign.Value = item.Sign;
                    pTh.Value = item.Thumb;
                    pFt.Value = item.FileType;
                    pProv.Value = (object?)(item.Provider ?? listing.Provider) ?? DBNull.Value;
                    pCw.Value = item.CanWrite ? 1 : 0;
                    ins.ExecuteNonQuery();
                }
            }

            using (var meta = _conn.CreateCommand())
            {
                meta.Transaction = tx;
                meta.CommandText = """
                    INSERT INTO dir_index_meta(site_id, dir_path, provider, can_write, indexed_at, item_count)
                    VALUES ($sid, $dp, $prov, $cw, $ts, $cnt)
                    ON CONFLICT(site_id, dir_path) DO UPDATE SET
                        provider = excluded.provider,
                        can_write = excluded.can_write,
                        indexed_at = excluded.indexed_at,
                        item_count = excluded.item_count;
                    """;
                meta.Parameters.AddWithValue("$sid", siteId.ToString("D"));
                meta.Parameters.AddWithValue("$dp", normDir);
                meta.Parameters.AddWithValue("$prov", listing.Provider);
                meta.Parameters.AddWithValue("$cw", listing.CanWrite ? 1 : 0);
                meta.Parameters.AddWithValue("$ts", DateTimeOffset.UtcNow.ToUnixTimeMilliseconds() / 1000.0);
                meta.Parameters.AddWithValue("$cnt", listing.Items.Count);
                meta.ExecuteNonQuery();
            }

            tx.Commit();
        }
        finally { _gate.Release(); }
    }

    public async Task<(DirectoryListing Listing, DateTimeOffset IndexedAt)?> FetchCachedDirectoryListingAsync(
        Guid siteId, string dirPath, CancellationToken ct = default)
    {
        var normDir = OpenListPath.Normalize(dirPath);
        await _gate.WaitAsync(ct);
        try
        {
            string provider;
            bool canWrite;
            DateTimeOffset indexedAt;
            using (var mCmd = _conn.CreateCommand())
            {
                mCmd.CommandText = "SELECT provider, can_write, indexed_at FROM dir_index_meta WHERE site_id = $sid AND dir_path = $dp LIMIT 1;";
                mCmd.Parameters.AddWithValue("$sid", siteId.ToString("D"));
                mCmd.Parameters.AddWithValue("$dp", normDir);
                using var r = mCmd.ExecuteReader();
                if (!r.Read()) return null;
                provider = r.GetString(0);
                canWrite = r.GetInt32(1) != 0;
                indexedAt = DateTimeOffset.FromUnixTimeMilliseconds((long)(r.GetDouble(2) * 1000.0));
            }

            var items = new List<RemoteFileItem>();
            using (var eCmd = _conn.CreateCommand())
            {
                eCmd.CommandText = """
                    SELECT remote_path, name, is_dir, size, modified, created, sign, thumb, file_type, provider, can_write, dir_path
                    FROM dir_index_entries
                    WHERE site_id = $sid AND dir_path = $dp
                    ORDER BY is_dir DESC, name COLLATE NOCASE ASC;
                    """;
                eCmd.Parameters.AddWithValue("$sid", siteId.ToString("D"));
                eCmd.Parameters.AddWithValue("$dp", normDir);
                using var r = eCmd.ExecuteReader();
                while (r.Read()) items.Add(ReadDirIndexEntry(r));
            }

            return (new DirectoryListing(normDir, items, items.Count, provider, canWrite), indexedAt);
        }
        finally { _gate.Release(); }
    }

    public async Task<List<RemoteFileItem>> SearchLocalIndexAsync(
        Guid siteId, string parentPath, string keywords, int limit = 200, CancellationToken ct = default)
    {
        var trimmed = keywords.Trim();
        if (string.IsNullOrEmpty(trimmed)) return [];
        var normParent = OpenListPath.Normalize(parentPath);
        await _gate.WaitAsync(ct);
        try
        {
            using var cmd = _conn.CreateCommand();
            if (normParent == "/")
            {
                cmd.CommandText = """
                    SELECT remote_path, name, is_dir, size, modified, created, sign, thumb, file_type, provider, can_write, dir_path
                    FROM dir_index_entries
                    WHERE site_id = $sid AND name LIKE $kw
                    ORDER BY is_dir DESC, name COLLATE NOCASE ASC
                    LIMIT $lim;
                    """;
                cmd.Parameters.AddWithValue("$sid", siteId.ToString("D"));
                cmd.Parameters.AddWithValue("$kw", $"%{trimmed}%");
                cmd.Parameters.AddWithValue("$lim", limit);
            }
            else
            {
                cmd.CommandText = """
                    SELECT remote_path, name, is_dir, size, modified, created, sign, thumb, file_type, provider, can_write, dir_path
                    FROM dir_index_entries
                    WHERE site_id = $sid AND (dir_path = $dp OR dir_path LIKE $dpSub) AND name LIKE $kw
                    ORDER BY is_dir DESC, name COLLATE NOCASE ASC
                    LIMIT $lim;
                    """;
                cmd.Parameters.AddWithValue("$sid", siteId.ToString("D"));
                cmd.Parameters.AddWithValue("$dp", normParent);
                cmd.Parameters.AddWithValue("$dpSub", normParent + "/%");
                cmd.Parameters.AddWithValue("$kw", $"%{trimmed}%");
                cmd.Parameters.AddWithValue("$lim", limit);
            }
            using var r = cmd.ExecuteReader();
            var list = new List<RemoteFileItem>();
            while (r.Read()) list.Add(ReadDirIndexEntry(r));
            return list;
        }
        finally { _gate.Release(); }
    }

    public sealed record IndexedVideoMissingSidecar(
        string DirPath,
        RemoteFileItem Video,
        bool MissingPoster,
        bool MissingNfo,
        bool CanWrite);

    public async Task<RemoteFileItem?> FindFolderPosterInIndexAsync(Guid siteId, string folderPath, CancellationToken ct = default)
    {
        var normDir = OpenListPath.Normalize(folderPath);
        var depth = normDir == "/" ? 0 : normDir.Split('/', StringSplitOptions.RemoveEmptyEntries).Length;
        await _gate.WaitAsync(ct);
        try
        {
            using var cmd = _conn.CreateCommand();
            cmd.CommandText = """
                SELECT remote_path, name, is_dir, size, modified, created, sign, thumb, file_type, provider, can_write, dir_path
                FROM dir_index_entries
                WHERE site_id = $sid AND dir_path = $dp AND is_dir = 0
                LIMIT 64;
                """;
            cmd.Parameters.AddWithValue("$sid", siteId.ToString("D"));
            cmd.Parameters.AddWithValue("$dp", normDir);
            var images = new List<RemoteFileItem>();
            using var r = cmd.ExecuteReader();
            while (r.Read())
            {
                var entry = ReadDirIndexEntry(r);
                if (MediaSidecarMatcher.IsPosterImageFileName(entry.Name))
                    images.Add(entry);
            }
            if (images.Count == 0) return null;
            var exact = images.FirstOrDefault(i =>
            {
                var stem = Path.GetFileNameWithoutExtension(i.Name).ToLowerInvariant();
                return stem is "poster" or "folder" or "cover"
                    || stem.EndsWith("-poster") || stem.EndsWith("_poster")
                    || stem.EndsWith("-thumb") || stem.EndsWith("_thumb");
            });
            if (exact is not null) return exact;
            return depth <= 1 ? null : images[0];
        }
        finally { _gate.Release(); }
    }

    /// <summary>
    /// Scans the shared SQLite Local Directory Index (`dir_index_entries` + `dir_index_meta`)
    /// to locate every video missing a sibling poster/thumb or `.nfo` metadata file.
    /// </summary>
    public async Task<(int TotalVideos, List<IndexedVideoMissingSidecar> Missing)> FindIndexedVideosMissingSidecarsAsync(
        Guid siteId,
        string rootPath = "/",
        CancellationToken ct = default)
    {
        var normRoot = OpenListPath.Normalize(rootPath);
        await _gate.WaitAsync(ct);
        try
        {
            var canWriteByDir = new Dictionary<string, bool>(StringComparer.OrdinalIgnoreCase);
            using (var mCmd = _conn.CreateCommand())
            {
                if (normRoot == "/")
                {
                    mCmd.CommandText = "SELECT dir_path, can_write FROM dir_index_meta WHERE site_id = $sid;";
                    mCmd.Parameters.AddWithValue("$sid", siteId.ToString("D"));
                }
                else
                {
                    mCmd.CommandText = "SELECT dir_path, can_write FROM dir_index_meta WHERE site_id = $sid AND (dir_path = $dp OR dir_path LIKE $dpSub);";
                    mCmd.Parameters.AddWithValue("$sid", siteId.ToString("D"));
                    mCmd.Parameters.AddWithValue("$dp", normRoot);
                    mCmd.Parameters.AddWithValue("$dpSub", normRoot + "/%");
                }
                using var r = mCmd.ExecuteReader();
                while (r.Read())
                    canWriteByDir[r.GetString(0)] = r.GetInt32(1) != 0;
            }

            var byDir = new Dictionary<string, List<RemoteFileItem>>(StringComparer.OrdinalIgnoreCase);
            using (var eCmd = _conn.CreateCommand())
            {
                if (normRoot == "/")
                {
                    eCmd.CommandText = """
                        SELECT remote_path, name, is_dir, size, modified, created, sign, thumb, file_type, provider, can_write, dir_path
                        FROM dir_index_entries
                        WHERE site_id = $sid AND is_dir = 0
                        ORDER BY dir_path ASC;
                        """;
                    eCmd.Parameters.AddWithValue("$sid", siteId.ToString("D"));
                }
                else
                {
                    eCmd.CommandText = """
                        SELECT remote_path, name, is_dir, size, modified, created, sign, thumb, file_type, provider, can_write, dir_path
                        FROM dir_index_entries
                        WHERE site_id = $sid AND is_dir = 0 AND (dir_path = $dp OR dir_path LIKE $dpSub)
                        ORDER BY dir_path ASC;
                        """;
                    eCmd.Parameters.AddWithValue("$sid", siteId.ToString("D"));
                    eCmd.Parameters.AddWithValue("$dp", normRoot);
                    eCmd.Parameters.AddWithValue("$dpSub", normRoot + "/%");
                }
                using var r = eCmd.ExecuteReader();
                while (r.Read())
                {
                    var item = ReadDirIndexEntry(r);
                    if (!byDir.TryGetValue(item.ParentPath, out var list))
                    {
                        list = [];
                        byDir[item.ParentPath] = list;
                    }
                    list.Add(item);
                }
            }

            int totalVideos = 0;
            var missing = new List<IndexedVideoMissingSidecar>();
            foreach (var (dirPath, files) in byDir.OrderBy(kv => kv.Key, StringComparer.OrdinalIgnoreCase))
            {
                var videos = files.Where(f => MediaSidecarMatcher.IsVideoFileName(f.Name)).ToList();
                if (videos.Count == 0) continue;
                totalVideos += videos.Count;

                var analysis = MediaSidecarMatcher.Analyze(files, enabled: true, hideMatchedSidecars: false);
                var nfoStems = new HashSet<string>(
                    files.Where(f => Path.GetExtension(f.Name).Equals(".nfo", StringComparison.OrdinalIgnoreCase))
                         .Select(f => Path.GetFileNameWithoutExtension(f.Name)),
                    StringComparer.OrdinalIgnoreCase);
                var dirWritable = !canWriteByDir.TryGetValue(dirPath, out var cw) || cw;

                foreach (var video in videos)
                {
                    var stem = Path.GetFileNameWithoutExtension(video.Name);
                    analysis.PairingsByVideoPath.TryGetValue(video.Path, out var pairing);
                    var hasPoster = pairing is not null;
                    var hasNfo = pairing?.NfoItem is not null || nfoStems.Contains(stem);
                    if (!hasPoster || !hasNfo)
                    {
                        missing.Add(new IndexedVideoMissingSidecar(
                            dirPath,
                            video,
                            MissingPoster: !hasPoster,
                            MissingNfo: !hasNfo,
                            CanWrite: dirWritable && video.CanWrite));
                    }
                }
            }

            return (totalVideos, missing);
        }
        finally { _gate.Release(); }
    }

    public async Task<(int DirectoryCount, int ItemCount)> GetLocalIndexStatsAsync(Guid siteId, CancellationToken ct = default)
    {
        await _gate.WaitAsync(ct);
        try
        {
            using var dCmd = _conn.CreateCommand();
            dCmd.CommandText = "SELECT COUNT(*) FROM dir_index_meta WHERE site_id = $sid;";
            dCmd.Parameters.AddWithValue("$sid", siteId.ToString("D"));
            var dirs = Convert.ToInt32(dCmd.ExecuteScalar() ?? 0);

            using var iCmd = _conn.CreateCommand();
            iCmd.CommandText = "SELECT COUNT(*) FROM dir_index_entries WHERE site_id = $sid;";
            iCmd.Parameters.AddWithValue("$sid", siteId.ToString("D"));
            var items = Convert.ToInt32(iCmd.ExecuteScalar() ?? 0);
            return (dirs, items);
        }
        finally { _gate.Release(); }
    }

    public async Task ClearLocalIndexAsync(Guid siteId, CancellationToken ct = default)
    {
        await _gate.WaitAsync(ct);
        try
        {
            using var c1 = _conn.CreateCommand();
            c1.CommandText = "DELETE FROM dir_index_entries WHERE site_id = $sid; DELETE FROM dir_index_meta WHERE site_id = $sid;";
            c1.Parameters.AddWithValue("$sid", siteId.ToString("D"));
            c1.ExecuteNonQuery();
        }
        finally { _gate.Release(); }
    }

    public async Task InvalidateDirectoryCacheAsync(Guid siteId, string dirPath, CancellationToken ct = default)
    {
        var normDir = OpenListPath.Normalize(dirPath);
        await _gate.WaitAsync(ct);
        try
        {
            using var c1 = _conn.CreateCommand();
            c1.CommandText = "DELETE FROM dir_index_entries WHERE site_id = $sid AND dir_path = $dp; DELETE FROM dir_index_meta WHERE site_id = $sid AND dir_path = $dp;";
            c1.Parameters.AddWithValue("$sid", siteId.ToString("D"));
            c1.Parameters.AddWithValue("$dp", normDir);
            c1.ExecuteNonQuery();
        }
        finally { _gate.Release(); }
    }

    // MARK: - Transfers

    public async Task UpsertTransferAsync(TransferTaskRecord task, CancellationToken ct = default)
    {
        await _gate.WaitAsync(ct);
        try
        {
            using var cmd = _conn.CreateCommand();
            cmd.CommandText = """
                INSERT INTO transfer_tasks (
                    id, kind, file_name, source_site_id, source_path, destination_site_id, destination_path,
                    total_bytes, completed_bytes, bytes_per_second, state, priority, retry_count, max_retries,
                    expected_hash_algorithm, expected_hash_value, error_message, created_at, updated_at
                ) VALUES (
                    $id, $k, $fn, $ss, $sp, $ds, $dp,
                    $tb, $cb, $bps, $st, $pri, $rc, $mr,
                    $ha, $hv, $err, $ca, $ua
                )
                ON CONFLICT(id) DO UPDATE SET
                    total_bytes = excluded.total_bytes,
                    completed_bytes = excluded.completed_bytes,
                    bytes_per_second = excluded.bytes_per_second,
                    state = excluded.state,
                    priority = excluded.priority,
                    retry_count = excluded.retry_count,
                    error_message = excluded.error_message,
                    updated_at = excluded.updated_at;
                """;
            cmd.Parameters.AddWithValue("$id", task.Id.ToString("D"));
            cmd.Parameters.AddWithValue("$k", task.Kind.ToString());
            cmd.Parameters.AddWithValue("$fn", task.FileName);
            cmd.Parameters.AddWithValue("$ss", (object?)task.SourceSiteId?.ToString("D") ?? DBNull.Value);
            cmd.Parameters.AddWithValue("$sp", task.SourcePath);
            cmd.Parameters.AddWithValue("$ds", (object?)task.DestinationSiteId?.ToString("D") ?? DBNull.Value);
            cmd.Parameters.AddWithValue("$dp", task.DestinationPath);
            cmd.Parameters.AddWithValue("$tb", task.TotalBytes);
            cmd.Parameters.AddWithValue("$cb", task.CompletedBytes);
            cmd.Parameters.AddWithValue("$bps", task.BytesPerSecond);
            cmd.Parameters.AddWithValue("$st", task.State.ToString());
            cmd.Parameters.AddWithValue("$pri", task.Priority);
            cmd.Parameters.AddWithValue("$rc", task.RetryCount);
            cmd.Parameters.AddWithValue("$mr", task.MaxRetries);
            cmd.Parameters.AddWithValue("$ha", (object?)task.ExpectedHashAlgorithm ?? DBNull.Value);
            cmd.Parameters.AddWithValue("$hv", (object?)task.ExpectedHashValue ?? DBNull.Value);
            cmd.Parameters.AddWithValue("$err", (object?)task.ErrorMessage ?? DBNull.Value);
            cmd.Parameters.AddWithValue("$ca", task.CreatedAt.ToUnixTimeMilliseconds() / 1000.0);
            cmd.Parameters.AddWithValue("$ua", task.UpdatedAt.ToUnixTimeMilliseconds() / 1000.0);
            cmd.ExecuteNonQuery();
        }
        finally { _gate.Release(); }
    }

    public async Task<List<TransferTaskRecord>> FetchTransfersAsync(int limit = 200, CancellationToken ct = default)
    {
        await _gate.WaitAsync(ct);
        try
        {
            using var cmd = _conn.CreateCommand();
            cmd.CommandText = "SELECT * FROM transfer_tasks ORDER BY priority DESC, updated_at DESC LIMIT $lim;";
            cmd.Parameters.AddWithValue("$lim", limit);
            using var r = cmd.ExecuteReader();
            var list = new List<TransferTaskRecord>();
            while (r.Read())
            {
                list.Add(new TransferTaskRecord
                {
                    Id = Guid.Parse(r.GetString(0)),
                    Kind = Enum.Parse<TransferKind>(r.GetString(1)),
                    FileName = r.GetString(2),
                    SourceSiteId = r.IsDBNull(3) ? null : Guid.Parse(r.GetString(3)),
                    SourcePath = r.GetString(4),
                    DestinationSiteId = r.IsDBNull(5) ? null : Guid.Parse(r.GetString(5)),
                    DestinationPath = r.GetString(6),
                    TotalBytes = r.GetInt64(7),
                    CompletedBytes = r.GetInt64(8),
                    BytesPerSecond = r.GetDouble(9),
                    State = Enum.Parse<TransferState>(r.GetString(10)),
                    Priority = r.GetInt32(11),
                    RetryCount = r.GetInt32(12),
                    MaxRetries = r.GetInt32(13),
                    ExpectedHashAlgorithm = r.IsDBNull(14) ? null : r.GetString(14),
                    ExpectedHashValue = r.IsDBNull(15) ? null : r.GetString(15),
                    ErrorMessage = r.IsDBNull(16) ? null : r.GetString(16),
                    CreatedAt = DateTimeOffset.FromUnixTimeMilliseconds((long)(r.GetDouble(17) * 1000.0)),
                    UpdatedAt = DateTimeOffset.FromUnixTimeMilliseconds((long)(r.GetDouble(18) * 1000.0))
                });
            }
            return list;
        }
        finally { _gate.Release(); }
    }

    public async Task ClearFinishedTransfersAsync(CancellationToken ct = default)
    {
        await _gate.WaitAsync(ct);
        try
        {
            using var cmd = _conn.CreateCommand();
            cmd.CommandText = "DELETE FROM transfer_tasks WHERE state IN ('Completed', 'Cancelled');";
            cmd.ExecuteNonQuery();
        }
        finally { _gate.Release(); }
    }

    // MARK: - JSON Entity Tables (FolderSyncTasks, CloudSyncRoots, VirtualDriveMounts)

    public Task SaveFolderSyncTaskAsync(FolderSyncTask task, CancellationToken ct = default)
        => SaveJsonEntityAsync("folder_sync_tasks", task.Id, task, ct);

    public Task<List<FolderSyncTask>> FetchFolderSyncTasksAsync(CancellationToken ct = default)
        => FetchJsonEntitiesAsync<FolderSyncTask>("folder_sync_tasks", ct);

    public Task DeleteFolderSyncTaskAsync(Guid id, CancellationToken ct = default)
        => DeleteByIdAsync("folder_sync_tasks", id, ct);

    public Task SaveCloudSyncRootAsync(CloudSyncRootConfig root, CancellationToken ct = default)
        => SaveJsonEntityAsync("cloud_sync_roots", root.Id, root, ct);

    public Task<List<CloudSyncRootConfig>> FetchCloudSyncRootsAsync(CancellationToken ct = default)
        => FetchJsonEntitiesAsync<CloudSyncRootConfig>("cloud_sync_roots", ct);

    public Task DeleteCloudSyncRootAsync(Guid id, CancellationToken ct = default)
        => DeleteByIdAsync("cloud_sync_roots", id, ct);

    public Task SaveVirtualDriveMountAsync(VirtualDriveMountConfig mount, CancellationToken ct = default)
        => SaveJsonEntityAsync("virtual_drive_mounts", mount.Id, mount, ct);

    public Task<List<VirtualDriveMountConfig>> FetchVirtualDriveMountsAsync(CancellationToken ct = default)
        => FetchJsonEntitiesAsync<VirtualDriveMountConfig>("virtual_drive_mounts", ct);

    public Task DeleteVirtualDriveMountAsync(Guid id, CancellationToken ct = default)
        => DeleteByIdAsync("virtual_drive_mounts", id, ct);

    // MARK: - Conflicts

    public async Task SaveConflictAsync(SyncConflictRecord conflict, CancellationToken ct = default)
    {
        await _gate.WaitAsync(ct);
        try
        {
            using var cmd = _conn.CreateCommand();
            cmd.CommandText = """
                INSERT INTO sync_conflicts(id, site_id, original_path, conflict_copy_path, reason, detected_at, resolved)
                VALUES ($id, $sid, $op, $cp, $r, $dt, $res)
                ON CONFLICT(id) DO UPDATE SET resolved = excluded.resolved;
                """;
            cmd.Parameters.AddWithValue("$id", conflict.Id.ToString("D"));
            cmd.Parameters.AddWithValue("$sid", conflict.SiteId.ToString("D"));
            cmd.Parameters.AddWithValue("$op", conflict.OriginalPath);
            cmd.Parameters.AddWithValue("$cp", conflict.ConflictCopyPath);
            cmd.Parameters.AddWithValue("$r", conflict.Reason);
            cmd.Parameters.AddWithValue("$dt", conflict.DetectedAt.ToUnixTimeMilliseconds() / 1000.0);
            cmd.Parameters.AddWithValue("$res", conflict.Resolved ? 1 : 0);
            cmd.ExecuteNonQuery();
        }
        finally { _gate.Release(); }
    }

    public async Task<List<SyncConflictRecord>> FetchConflictsAsync(bool includeResolved = false, CancellationToken ct = default)
    {
        await _gate.WaitAsync(ct);
        try
        {
            using var cmd = _conn.CreateCommand();
            cmd.CommandText = includeResolved
                ? "SELECT id, site_id, original_path, conflict_copy_path, reason, detected_at, resolved FROM sync_conflicts ORDER BY detected_at DESC;"
                : "SELECT id, site_id, original_path, conflict_copy_path, reason, detected_at, resolved FROM sync_conflicts WHERE resolved = 0 ORDER BY detected_at DESC;";
            using var r = cmd.ExecuteReader();
            var list = new List<SyncConflictRecord>();
            while (r.Read())
            {
                list.Add(new SyncConflictRecord
                {
                    Id = Guid.Parse(r.GetString(0)),
                    SiteId = Guid.Parse(r.GetString(1)),
                    OriginalPath = r.GetString(2),
                    ConflictCopyPath = r.GetString(3),
                    Reason = r.GetString(4),
                    DetectedAt = DateTimeOffset.FromUnixTimeMilliseconds((long)(r.GetDouble(5) * 1000.0)),
                    Resolved = r.GetInt32(6) != 0
                });
            }
            return list;
        }
        finally { _gate.Release(); }
    }

    public async Task MarkConflictResolvedAsync(Guid conflictId, CancellationToken ct = default)
    {
        await _gate.WaitAsync(ct);
        try
        {
            using var cmd = _conn.CreateCommand();
            cmd.CommandText = "UPDATE sync_conflicts SET resolved = 1 WHERE id = $id;";
            cmd.Parameters.AddWithValue("$id", conflictId.ToString("D"));
            cmd.ExecuteNonQuery();
        }
        finally { _gate.Release(); }
    }

    // MARK: - Shares

    public async Task UpsertShareAsync(ShareRecord share, CancellationToken ct = default)
    {
        await _gate.WaitAsync(ct);
        try
        {
            using var cmd = _conn.CreateCommand();
            cmd.CommandText = """
                INSERT INTO share_records (
                    id, site_id, remote_path, item_name, is_dir, scope, share_url,
                    password_hash, has_password, expires_at, max_downloads, download_count,
                    allow_download, revoked, backend_ref, created_at
                ) VALUES (
                    $id, $sid, $rp, $nm, $dir, $sc, $url,
                    $ph, $hp, $exp, $md, $dc,
                    $ad, $rev, $br, $ca
                )
                ON CONFLICT(id) DO UPDATE SET
                    download_count = excluded.download_count,
                    revoked = excluded.revoked,
                    expires_at = excluded.expires_at,
                    max_downloads = excluded.max_downloads;
                """;
            cmd.Parameters.AddWithValue("$id", share.Id.ToString("D"));
            cmd.Parameters.AddWithValue("$sid", share.SiteId.ToString("D"));
            cmd.Parameters.AddWithValue("$rp", OpenListPath.Normalize(share.RemotePath));
            cmd.Parameters.AddWithValue("$nm", share.ItemName);
            cmd.Parameters.AddWithValue("$dir", share.IsDir ? 1 : 0);
            cmd.Parameters.AddWithValue("$sc", share.Scope.ToString());
            cmd.Parameters.AddWithValue("$url", share.ShareUrl);
            cmd.Parameters.AddWithValue("$ph", (object?)share.PasswordHash ?? DBNull.Value);
            cmd.Parameters.AddWithValue("$hp", share.HasPassword ? 1 : 0);
            cmd.Parameters.AddWithValue("$exp", share.ExpiresAt.HasValue ? share.ExpiresAt.Value.ToUnixTimeMilliseconds() / 1000.0 : DBNull.Value);
            cmd.Parameters.AddWithValue("$md", share.MaxDownloads);
            cmd.Parameters.AddWithValue("$dc", share.DownloadCount);
            cmd.Parameters.AddWithValue("$ad", share.AllowDownload ? 1 : 0);
            cmd.Parameters.AddWithValue("$rev", share.Revoked ? 1 : 0);
            cmd.Parameters.AddWithValue("$br", (object?)share.BackendRef ?? DBNull.Value);
            cmd.Parameters.AddWithValue("$ca", share.CreatedAt.ToUnixTimeMilliseconds() / 1000.0);
            cmd.ExecuteNonQuery();
        }
        finally { _gate.Release(); }
    }

    public async Task<List<ShareRecord>> FetchSharesAsync(Guid? siteId = null, CancellationToken ct = default)
    {
        await _gate.WaitAsync(ct);
        try
        {
            using var cmd = _conn.CreateCommand();
            if (siteId.HasValue)
            {
                cmd.CommandText = "SELECT * FROM share_records WHERE site_id = $sid ORDER BY created_at DESC;";
                cmd.Parameters.AddWithValue("$sid", siteId.Value.ToString("D"));
            }
            else
            {
                cmd.CommandText = "SELECT * FROM share_records ORDER BY created_at DESC;";
            }
            using var r = cmd.ExecuteReader();
            var list = new List<ShareRecord>();
            while (r.Read())
            {
                list.Add(new ShareRecord
                {
                    Id = Guid.Parse(r.GetString(0)),
                    SiteId = Guid.Parse(r.GetString(1)),
                    RemotePath = r.GetString(2),
                    ItemName = r.GetString(3),
                    IsDir = r.GetInt32(4) != 0,
                    Scope = Enum.Parse<ShareLinkScope>(r.GetString(5)),
                    ShareUrl = r.GetString(6),
                    PasswordHash = r.IsDBNull(7) ? null : r.GetString(7),
                    HasPassword = r.GetInt32(8) != 0,
                    ExpiresAt = r.IsDBNull(9) ? null : DateTimeOffset.FromUnixTimeMilliseconds((long)(r.GetDouble(9) * 1000.0)),
                    MaxDownloads = r.GetInt32(10),
                    DownloadCount = r.GetInt32(11),
                    AllowDownload = r.GetInt32(12) != 0,
                    Revoked = r.GetInt32(13) != 0,
                    BackendRef = r.IsDBNull(14) ? null : r.GetString(14),
                    CreatedAt = DateTimeOffset.FromUnixTimeMilliseconds((long)(r.GetDouble(15) * 1000.0))
                });
            }
            return list;
        }
        finally { _gate.Release(); }
    }

    // MARK: - Favorites, Recents & Audit Logs

    public async Task SetFavoriteAsync(Guid siteId, string remotePath, bool isFavorite, CancellationToken ct = default)
    {
        await _gate.WaitAsync(ct);
        try
        {
            using var cmd = _conn.CreateCommand();
            if (isFavorite)
            {
                cmd.CommandText = """
                    INSERT INTO favorites(site_id, remote_path, added_at) VALUES ($sid, $rp, $ts)
                    ON CONFLICT(site_id, remote_path) DO UPDATE SET added_at = excluded.added_at;
                    """;
                cmd.Parameters.AddWithValue("$ts", DateTimeOffset.UtcNow.ToUnixTimeSeconds());
            }
            else
            {
                cmd.CommandText = "DELETE FROM favorites WHERE site_id = $sid AND remote_path = $rp;";
            }
            cmd.Parameters.AddWithValue("$sid", siteId.ToString("D"));
            cmd.Parameters.AddWithValue("$rp", OpenListPath.Normalize(remotePath));
            cmd.ExecuteNonQuery();
        }
        finally { _gate.Release(); }
    }

    public async Task<List<string>> FetchFavoritesAsync(Guid siteId, CancellationToken ct = default)
    {
        await _gate.WaitAsync(ct);
        try
        {
            using var cmd = _conn.CreateCommand();
            cmd.CommandText = "SELECT remote_path FROM favorites WHERE site_id = $sid ORDER BY added_at DESC;";
            cmd.Parameters.AddWithValue("$sid", siteId.ToString("D"));
            using var r = cmd.ExecuteReader();
            var list = new List<string>();
            while (r.Read()) list.Add(r.GetString(0));
            return list;
        }
        finally { _gate.Release(); }
    }

    public async Task RecordRecentAccessAsync(Guid siteId, string remotePath, string name, bool isDir, CancellationToken ct = default)
    {
        await _gate.WaitAsync(ct);
        try
        {
            using var cmd = _conn.CreateCommand();
            cmd.CommandText = """
                INSERT INTO recent_items(site_id, remote_path, name, is_dir, accessed_at)
                VALUES ($sid, $rp, $nm, $dir, $ts)
                ON CONFLICT(site_id, remote_path) DO UPDATE SET accessed_at = excluded.accessed_at;
                """;
            cmd.Parameters.AddWithValue("$sid", siteId.ToString("D"));
            cmd.Parameters.AddWithValue("$rp", OpenListPath.Normalize(remotePath));
            cmd.Parameters.AddWithValue("$nm", name);
            cmd.Parameters.AddWithValue("$dir", isDir ? 1 : 0);
            cmd.Parameters.AddWithValue("$ts", DateTimeOffset.UtcNow.ToUnixTimeMilliseconds() / 1000.0);
            cmd.ExecuteNonQuery();
        }
        finally { _gate.Release(); }
    }

    public async Task<List<RecentAccessItem>> FetchRecentsAsync(Guid siteId, int limit = 50, CancellationToken ct = default)
    {
        await _gate.WaitAsync(ct);
        try
        {
            using var cmd = _conn.CreateCommand();
            cmd.CommandText = "SELECT remote_path, name, is_dir, accessed_at FROM recent_items WHERE site_id = $sid ORDER BY accessed_at DESC LIMIT $lim;";
            cmd.Parameters.AddWithValue("$sid", siteId.ToString("D"));
            cmd.Parameters.AddWithValue("$lim", limit);
            using var r = cmd.ExecuteReader();
            var list = new List<RecentAccessItem>();
            while (r.Read())
            {
                list.Add(new RecentAccessItem(
                    r.GetString(0),
                    r.GetString(1),
                    r.GetInt32(2) != 0,
                    DateTimeOffset.FromUnixTimeMilliseconds((long)(r.GetDouble(3) * 1000.0))));
            }
            return list;
        }
        finally { _gate.Release(); }
    }

    public async Task AppendAuditLogAsync(Guid? siteId, string category, string action, string targetPath, string outcome, string detail, CancellationToken ct = default)
    {
        await _gate.WaitAsync(ct);
        try
        {
            using var cmd = _conn.CreateCommand();
            cmd.CommandText = """
                INSERT INTO audit_logs(timestamp, site_id, category, action, target_path, outcome, detail)
                VALUES ($ts, $sid, $cat, $act, $tp, $out, $det);
                """;
            cmd.Parameters.AddWithValue("$ts", DateTimeOffset.UtcNow.ToUnixTimeMilliseconds() / 1000.0);
            cmd.Parameters.AddWithValue("$sid", (object?)siteId?.ToString("D") ?? DBNull.Value);
            cmd.Parameters.AddWithValue("$cat", category);
            cmd.Parameters.AddWithValue("$act", action);
            cmd.Parameters.AddWithValue("$tp", targetPath);
            cmd.Parameters.AddWithValue("$out", outcome);
            cmd.Parameters.AddWithValue("$det", detail);
            cmd.ExecuteNonQuery();
        }
        finally { _gate.Release(); }
    }

    public async Task<List<AuditLogEntry>> FetchAuditLogsAsync(int limit = 200, CancellationToken ct = default)
    {
        await _gate.WaitAsync(ct);
        try
        {
            using var cmd = _conn.CreateCommand();
            cmd.CommandText = "SELECT id, timestamp, site_id, category, action, target_path, outcome, detail FROM audit_logs ORDER BY id DESC LIMIT $lim;";
            cmd.Parameters.AddWithValue("$lim", limit);
            using var r = cmd.ExecuteReader();
            var list = new List<AuditLogEntry>();
            while (r.Read())
            {
                list.Add(new AuditLogEntry(
                    r.GetInt64(0),
                    DateTimeOffset.FromUnixTimeMilliseconds((long)(r.GetDouble(1) * 1000.0)),
                    r.IsDBNull(2) ? null : Guid.Parse(r.GetString(2)),
                    r.GetString(3),
                    r.GetString(4),
                    r.GetString(5),
                    r.GetString(6),
                    r.GetString(7)));
            }
            return list;
        }
        finally { _gate.Release(); }
    }

    // MARK: - Helpers

    private async Task SaveJsonEntityAsync<T>(string table, Guid id, T value, CancellationToken ct)
    {
        var json = JsonSerializer.Serialize(value);
        await _gate.WaitAsync(ct);
        try
        {
            using var cmd = _conn.CreateCommand();
            cmd.CommandText = $"INSERT INTO {table}(id, payload) VALUES ($id, $p) ON CONFLICT(id) DO UPDATE SET payload = excluded.payload;";
            cmd.Parameters.AddWithValue("$id", id.ToString("D"));
            cmd.Parameters.AddWithValue("$p", json);
            cmd.ExecuteNonQuery();
        }
        finally { _gate.Release(); }
    }

    private async Task<List<T>> FetchJsonEntitiesAsync<T>(string table, CancellationToken ct)
    {
        await _gate.WaitAsync(ct);
        try
        {
            using var cmd = _conn.CreateCommand();
            cmd.CommandText = $"SELECT payload FROM {table};";
            using var r = cmd.ExecuteReader();
            var list = new List<T>();
            while (r.Read())
            {
                var item = JsonSerializer.Deserialize<T>(r.GetString(0));
                if (item is not null) list.Add(item);
            }
            return list;
        }
        finally { _gate.Release(); }
    }

    private async Task DeleteByIdAsync(string table, Guid id, CancellationToken ct)
    {
        await _gate.WaitAsync(ct);
        try
        {
            using var cmd = _conn.CreateCommand();
            cmd.CommandText = $"DELETE FROM {table} WHERE id = $id;";
            cmd.Parameters.AddWithValue("$id", id.ToString("D"));
            cmd.ExecuteNonQuery();
        }
        finally { _gate.Release(); }
    }

    private static IndexedFileRecord ReadIndexedItem(SqliteDataReader r) => new()
    {
        Id = r.GetString(0),
        SiteId = Guid.Parse(r.GetString(1)),
        RemotePath = r.GetString(2),
        ParentId = r.GetString(3),
        Name = r.GetString(4),
        IsDir = r.GetInt32(5) != 0,
        Size = r.GetInt64(6),
        RemoteModified = r.IsDBNull(7) ? null : DateTimeOffset.FromUnixTimeMilliseconds((long)(r.GetDouble(7) * 1000.0)),
        LocalModified = r.IsDBNull(8) ? null : DateTimeOffset.FromUnixTimeMilliseconds((long)(r.GetDouble(8) * 1000.0)),
        ContentVersion = r.GetString(9),
        MetadataVersion = r.GetString(10),
        HashAlgorithm = r.IsDBNull(11) ? null : r.GetString(11),
        HashValue = r.IsDBNull(12) ? null : r.GetString(12),
        Provider = r.IsDBNull(13) ? null : r.GetString(13),
        CanWrite = r.GetInt32(14) != 0,
        SyncState = Enum.TryParse<SyncItemState>(r.GetString(15), out var st) ? st : SyncItemState.CloudOnly,
        IsPinnedOffline = r.GetInt32(16) != 0,
        LocalCachePath = r.IsDBNull(17) ? null : r.GetString(17),
        LastSyncedAt = r.IsDBNull(18) ? null : DateTimeOffset.FromUnixTimeMilliseconds((long)(r.GetDouble(18) * 1000.0)),
        LastError = r.IsDBNull(19) ? null : r.GetString(19),
        Generation = r.GetInt64(20)
    };

    // MARK: - Unified 3-Center Extension Tables (Zero Duplicate Index — Queries Shared dir_index_entries!)

    public sealed record LibraryScopeRow(
        string ScopeId, Guid SiteId, string RootPath, string Kind,
        string ScrapeProvider, bool WritebackNfo, string Label, double CreatedAt);

    public sealed record MediaEnrichmentRow(
        Guid SiteId, string RemotePath, string Kind, string Title, string OriginalTitle,
        int? Year, string Overview, double? Rating, int? TmdbId, int? BangumiId,
        int? SeasonNum, int? EpisodeNum, string PosterUrl, string BackdropUrl,
        string Genres, string CastJson, string Source, double UpdatedAt);

    public sealed record AssetTagRow(
        Guid SiteId, string RemotePath, string Kind, string Title, string Artist,
        string Album, int? TrackNum, double? DurationSec, string CoverRef, string ExtraJson, double UpdatedAt);

    public sealed record PlaybackProgressRow(
        Guid SiteId, string RemotePath, string Kind, double PositionSec, double DurationSec,
        string CfiOrPage, string BookmarksJson, string SubtitlePref, string AudioPref, double UpdatedAt);

    public List<LibraryScopeRow> ListLibraryScopes(string? kind = null)
    {
        _gate.Wait();
        try
        {
            using var cmd = _conn.CreateCommand();
            cmd.CommandText = string.IsNullOrWhiteSpace(kind)
                ? "SELECT scope_id,site_id,root_path,kind,scrape_provider,writeback_nfo,label,created_at FROM library_scopes ORDER BY created_at DESC"
                : "SELECT scope_id,site_id,root_path,kind,scrape_provider,writeback_nfo,label,created_at FROM library_scopes WHERE kind=$k ORDER BY created_at DESC";
            if (!string.IsNullOrWhiteSpace(kind)) cmd.Parameters.AddWithValue("$k", kind);
            using var r = cmd.ExecuteReader();
            var list = new List<LibraryScopeRow>();
            while (r.Read())
                list.Add(new LibraryScopeRow(r.GetString(0), Guid.Parse(r.GetString(1)), r.GetString(2), r.GetString(3),
                    r.GetString(4), r.GetInt32(5) != 0, r.GetString(6), r.GetDouble(7)));
            return list;
        }
        finally { _gate.Release(); }
    }

    public void UpsertLibraryScope(LibraryScopeRow scope)
    {
        _gate.Wait();
        try
        {
            using var cmd = _conn.CreateCommand();
            cmd.CommandText = """
                INSERT OR REPLACE INTO library_scopes(scope_id,site_id,root_path,kind,scrape_provider,writeback_nfo,label,created_at)
                VALUES($id,$sid,$rp,$kind,$prov,$wb,$lbl,$ts)
                """;
            cmd.Parameters.AddWithValue("$id", scope.ScopeId);
            cmd.Parameters.AddWithValue("$sid", scope.SiteId.ToString("D"));
            cmd.Parameters.AddWithValue("$rp", OpenListPath.Normalize(scope.RootPath));
            cmd.Parameters.AddWithValue("$kind", scope.Kind);
            cmd.Parameters.AddWithValue("$prov", scope.ScrapeProvider);
            cmd.Parameters.AddWithValue("$wb", scope.WritebackNfo ? 1 : 0);
            cmd.Parameters.AddWithValue("$lbl", scope.Label);
            cmd.Parameters.AddWithValue("$ts", scope.CreatedAt);
            cmd.ExecuteNonQuery();
        }
        finally { _gate.Release(); }
    }

    public void DeleteLibraryScope(string scopeId)
    {
        _gate.Wait();
        try
        {
            using var cmd = _conn.CreateCommand();
            cmd.CommandText = "DELETE FROM library_scopes WHERE scope_id=$id";
            cmd.Parameters.AddWithValue("$id", scopeId);
            cmd.ExecuteNonQuery();
        }
        finally { _gate.Release(); }
    }

    public static readonly IComparer<string> LibraryOrder =
        new NaturalSort.Extension.NaturalSortComparer(StringComparison.OrdinalIgnoreCase);

    // Read the live native index until the Go engine also owns directory updates.
    public List<RemoteFileItem> ReadCenterFiles(Guid siteId, IEnumerable<string> roots,
        IReadOnlyCollection<string> extensions, bool allIndexed, CancellationToken ct = default)
    {
        const int batch = 512;
        var result = new List<RemoteFileItem>();
        var covered = new List<string>();
        IEnumerable<string> selected = allIndexed ? new[] { "/" } : roots;
        foreach (var root in selected.Select(p => OpenListPath.Normalize(p)).Distinct(StringComparer.Ordinal).OrderBy(p => p.Length))
        {
            if (covered.Any(parent => parent == "/" || root.StartsWith(parent + "/", StringComparison.Ordinal))) continue;
            covered.Add(root);
            string? cursor = null;
            while (true)
            {
                ct.ThrowIfCancellationRequested();
                var page = QueryIndexedFilesByExtensions(siteId, root, extensions, batch, cursor);
                result.AddRange(page);
                if (page.Count < batch) break;
                cursor = page[^1].Path;
            }
        }
        result.Sort((a, b) => LibraryOrder.Compare(a.Path, b.Path));
        return result;
    }

    /// <summary>
    /// Queries files directly from the existing global `dir_index_entries` table under a given site & folder prefix — ZERO redundant cloud rescans!
    /// Filters by file extension directly in SQL BEFORE `LIMIT` so large photo libraries never crowd out videos, music, or books.
    /// </summary>
    public List<RemoteFileItem> QueryIndexedFilesByExtensions(Guid siteId, string? pathPrefix, IReadOnlyCollection<string> extensions, int limit = 5000, string? after = null)
    {
        _gate.Wait();
        try
        {
            var normPrefix = string.IsNullOrWhiteSpace(pathPrefix) ? "/" : OpenListPath.Normalize(pathPrefix);
            var cleanExts = extensions
                .Select(e => e.Trim().TrimStart('.').ToLowerInvariant())
                .Where(e => e.Length > 0 && e.All(char.IsLetterOrDigit))
                .Distinct()
                .ToList();

            using var cmd = _conn.CreateCommand();
            var whereParts = new List<string> { "site_id = $sid", "is_dir = 0" };
            cmd.Parameters.AddWithValue("$sid", siteId.ToString("D"));

            if (normPrefix != "/")
            {
                // Binary path range: '_' and '%' are literal folder characters.
                whereParts.Add("(remote_path = $p OR (remote_path >= $lo AND remote_path < $hi))");
                cmd.Parameters.AddWithValue("$p", normPrefix);
                cmd.Parameters.AddWithValue("$lo", normPrefix + "/");
                cmd.Parameters.AddWithValue("$hi", normPrefix + "0");
            }
            if (after is not null)
            {
                whereParts.Add("remote_path > $after");
                cmd.Parameters.AddWithValue("$after", after);
            }

            if (cleanExts.Count > 0)
            {
                var extClauses = new List<string>(cleanExts.Count);
                for (int i = 0; i < cleanExts.Count; i++)
                {
                    var paramName = $"$ext{i}";
                    extClauses.Add($"LOWER(name) LIKE {paramName}");
                    cmd.Parameters.AddWithValue(paramName, "%." + cleanExts[i]);
                }
                whereParts.Add("(" + string.Join(" OR ", extClauses) + ")");
            }

            cmd.CommandText = $"""
                SELECT remote_path,name,is_dir,size,modified,created,sign,thumb,file_type,provider,can_write,dir_path
                FROM dir_index_entries
                WHERE {string.Join(" AND ", whereParts)}
                ORDER BY remote_path ASC
                LIMIT $lim
                """;
            cmd.Parameters.AddWithValue("$lim", Math.Max(1, limit));

            using var r = cmd.ExecuteReader();
            var outList = new List<RemoteFileItem>();
            while (r.Read())
                outList.Add(ReadDirIndexEntry(r));
            return outList;
        }
        finally { _gate.Release(); }
    }

    public Dictionary<string, MediaEnrichmentRow> ReadMediaEnrichments(Guid siteId)
    {
        _gate.Wait();
        try
        {
            using var cmd = _conn.CreateCommand();
            cmd.CommandText = """
                SELECT site_id,remote_path,kind,title,original_title,year,overview,rating,tmdb_id,bangumi_id,
                       season_num,episode_num,poster_url,backdrop_url,genres,cast_json,source,updated_at
                FROM media_enrichment WHERE site_id=$sid
                """;
            cmd.Parameters.AddWithValue("$sid", siteId.ToString("D"));
            using var r = cmd.ExecuteReader();
            var dict = new Dictionary<string, MediaEnrichmentRow>(StringComparer.Ordinal);
            while (r.Read())
            {
                var row = new MediaEnrichmentRow(
                    Guid.Parse(r.GetString(0)), r.GetString(1), r.GetString(2), r.GetString(3), r.GetString(4),
                    r.IsDBNull(5) ? null : r.GetInt32(5), r.GetString(6), r.IsDBNull(7) ? null : r.GetDouble(7),
                    r.IsDBNull(8) ? null : r.GetInt32(8), r.IsDBNull(9) ? null : r.GetInt32(9),
                    r.IsDBNull(10) ? null : r.GetInt32(10), r.IsDBNull(11) ? null : r.GetInt32(11),
                    r.GetString(12), r.GetString(13), r.GetString(14), r.GetString(15), r.GetString(16), r.GetDouble(17));
                dict[row.RemotePath] = row;
            }
            return dict;
        }
        finally { _gate.Release(); }
    }

    public void UpsertMediaEnrichment(MediaEnrichmentRow row)
    {
        _gate.Wait();
        try
        {
            using var cmd = _conn.CreateCommand();
            cmd.CommandText = """
                INSERT OR REPLACE INTO media_enrichment(
                    site_id,remote_path,kind,title,original_title,year,overview,rating,tmdb_id,bangumi_id,
                    season_num,episode_num,poster_url,backdrop_url,genres,cast_json,source,updated_at)
                VALUES($sid,$rp,$kind,$title,$ot,$yr,$ov,$rat,$tmdb,$bgm,$s,$e,$pos,$bd,$gen,$cast,$src,$ts)
                """;
            cmd.Parameters.AddWithValue("$sid", row.SiteId.ToString("D"));
            cmd.Parameters.AddWithValue("$rp", OpenListPath.Normalize(row.RemotePath));
            cmd.Parameters.AddWithValue("$kind", row.Kind);
            cmd.Parameters.AddWithValue("$title", row.Title);
            cmd.Parameters.AddWithValue("$ot", row.OriginalTitle);
            cmd.Parameters.AddWithValue("$yr", (object?)row.Year ?? DBNull.Value);
            cmd.Parameters.AddWithValue("$ov", row.Overview);
            cmd.Parameters.AddWithValue("$rat", (object?)row.Rating ?? DBNull.Value);
            cmd.Parameters.AddWithValue("$tmdb", (object?)row.TmdbId ?? DBNull.Value);
            cmd.Parameters.AddWithValue("$bgm", (object?)row.BangumiId ?? DBNull.Value);
            cmd.Parameters.AddWithValue("$s", (object?)row.SeasonNum ?? DBNull.Value);
            cmd.Parameters.AddWithValue("$e", (object?)row.EpisodeNum ?? DBNull.Value);
            cmd.Parameters.AddWithValue("$pos", row.PosterUrl);
            cmd.Parameters.AddWithValue("$bd", row.BackdropUrl);
            cmd.Parameters.AddWithValue("$gen", row.Genres);
            cmd.Parameters.AddWithValue("$cast", row.CastJson);
            cmd.Parameters.AddWithValue("$src", row.Source);
            cmd.Parameters.AddWithValue("$ts", row.UpdatedAt);
            cmd.ExecuteNonQuery();
        }
        finally { _gate.Release(); }
    }

    public Dictionary<string, AssetTagRow> ReadAssetTags(Guid siteId, string kind)
    {
        _gate.Wait();
        try
        {
            using var cmd = _conn.CreateCommand();
            cmd.CommandText = "SELECT site_id,remote_path,kind,title,artist,album,track_num,duration_sec,cover_ref,extra_json,updated_at FROM asset_tags WHERE site_id=$sid AND kind=$k";
            cmd.Parameters.AddWithValue("$sid", siteId.ToString("D"));
            cmd.Parameters.AddWithValue("$k", kind);
            using var r = cmd.ExecuteReader();
            var dict = new Dictionary<string, AssetTagRow>(StringComparer.Ordinal);
            while (r.Read())
            {
                var row = new AssetTagRow(
                    Guid.Parse(r.GetString(0)), r.GetString(1), r.GetString(2), r.GetString(3), r.GetString(4), r.GetString(5),
                    r.IsDBNull(6) ? null : r.GetInt32(6), r.IsDBNull(7) ? null : r.GetDouble(7),
                    r.GetString(8), r.GetString(9), r.GetDouble(10));
                dict[row.RemotePath] = row;
            }
            return dict;
        }
        finally { _gate.Release(); }
    }

    public void UpsertAssetTag(AssetTagRow row)
    {
        _gate.Wait();
        try
        {
            using var cmd = _conn.CreateCommand();
            cmd.CommandText = """
                INSERT OR REPLACE INTO asset_tags(site_id,remote_path,kind,title,artist,album,track_num,duration_sec,cover_ref,extra_json,updated_at)
                VALUES($sid,$rp,$k,$t,$ar,$al,$tn,$dur,$cov,$ex,$ts)
                """;
            cmd.Parameters.AddWithValue("$sid", row.SiteId.ToString("D"));
            cmd.Parameters.AddWithValue("$rp", OpenListPath.Normalize(row.RemotePath));
            cmd.Parameters.AddWithValue("$k", row.Kind);
            cmd.Parameters.AddWithValue("$t", row.Title);
            cmd.Parameters.AddWithValue("$ar", row.Artist);
            cmd.Parameters.AddWithValue("$al", row.Album);
            cmd.Parameters.AddWithValue("$tn", (object?)row.TrackNum ?? DBNull.Value);
            cmd.Parameters.AddWithValue("$dur", (object?)row.DurationSec ?? DBNull.Value);
            cmd.Parameters.AddWithValue("$cov", row.CoverRef);
            cmd.Parameters.AddWithValue("$ex", row.ExtraJson);
            cmd.Parameters.AddWithValue("$ts", row.UpdatedAt);
            cmd.ExecuteNonQuery();
        }
        finally { _gate.Release(); }
    }

    public PlaybackProgressRow? ReadPlaybackProgress(Guid siteId, string remotePath)
    {
        _gate.Wait();
        try
        {
            using var cmd = _conn.CreateCommand();
            cmd.CommandText = "SELECT site_id,remote_path,kind,position_sec,duration_sec,cfi_or_page,bookmarks_json,subtitle_pref,audio_pref,updated_at FROM playback_progress WHERE site_id=$sid AND remote_path=$rp";
            cmd.Parameters.AddWithValue("$sid", siteId.ToString("D"));
            cmd.Parameters.AddWithValue("$rp", OpenListPath.Normalize(remotePath));
            using var r = cmd.ExecuteReader();
            if (!r.Read()) return null;
            return new PlaybackProgressRow(Guid.Parse(r.GetString(0)), r.GetString(1), r.GetString(2), r.GetDouble(3), r.GetDouble(4),
                r.GetString(5), r.GetString(6), r.GetString(7), r.GetString(8), r.GetDouble(9));
        }
        finally { _gate.Release(); }
    }

    public List<PlaybackProgressRow> ListRecentProgress(Guid siteId, string kind, int limit = 30)
    {
        _gate.Wait();
        try
        {
            using var cmd = _conn.CreateCommand();
            cmd.CommandText = "SELECT site_id,remote_path,kind,position_sec,duration_sec,cfi_or_page,bookmarks_json,subtitle_pref,audio_pref,updated_at FROM playback_progress WHERE site_id=$sid AND kind=$k ORDER BY updated_at DESC LIMIT $lim";
            cmd.Parameters.AddWithValue("$sid", siteId.ToString("D"));
            cmd.Parameters.AddWithValue("$k", kind);
            cmd.Parameters.AddWithValue("$lim", limit);
            using var r = cmd.ExecuteReader();
            var list = new List<PlaybackProgressRow>();
            while (r.Read())
                list.Add(new PlaybackProgressRow(Guid.Parse(r.GetString(0)), r.GetString(1), r.GetString(2), r.GetDouble(3), r.GetDouble(4),
                    r.GetString(5), r.GetString(6), r.GetString(7), r.GetString(8), r.GetDouble(9)));
            return list;
        }
        finally { _gate.Release(); }
    }

    public void UpsertPlaybackProgress(PlaybackProgressRow row)
    {
        _gate.Wait();
        try
        {
            using var cmd = _conn.CreateCommand();
            cmd.CommandText = """
                INSERT OR REPLACE INTO playback_progress(site_id,remote_path,kind,position_sec,duration_sec,cfi_or_page,bookmarks_json,subtitle_pref,audio_pref,updated_at)
                VALUES($sid,$rp,$k,$pos,$dur,$cfi,$bm,$sp,$ap,$ts)
                """;
            cmd.Parameters.AddWithValue("$sid", row.SiteId.ToString("D"));
            cmd.Parameters.AddWithValue("$rp", OpenListPath.Normalize(row.RemotePath));
            cmd.Parameters.AddWithValue("$k", row.Kind);
            cmd.Parameters.AddWithValue("$pos", row.PositionSec);
            cmd.Parameters.AddWithValue("$dur", row.DurationSec);
            cmd.Parameters.AddWithValue("$cfi", row.CfiOrPage);
            cmd.Parameters.AddWithValue("$bm", row.BookmarksJson);
            cmd.Parameters.AddWithValue("$sp", row.SubtitlePref);
            cmd.Parameters.AddWithValue("$ap", row.AudioPref);
            cmd.Parameters.AddWithValue("$ts", row.UpdatedAt);
            cmd.ExecuteNonQuery();
        }
        finally { _gate.Release(); }
    }

    private static RemoteFileItem ReadDirIndexEntry(SqliteDataReader r) => new(
        Name: r.GetString(1),
        Path: r.GetString(0),
        ParentPath: r.GetString(11),
        Size: r.GetInt64(3),
        IsDir: r.GetInt32(2) != 0,
        Modified: r.IsDBNull(4) ? null : DateTimeOffset.FromUnixTimeMilliseconds((long)(r.GetDouble(4) * 1000.0)),
        Created: r.IsDBNull(5) ? null : DateTimeOffset.FromUnixTimeMilliseconds((long)(r.GetDouble(5) * 1000.0)),
        Sign: r.GetString(6),
        Thumb: r.GetString(7),
        FileType: r.GetInt32(8),
        Provider: r.IsDBNull(9) ? null : r.GetString(9),
        CanWrite: r.GetInt32(10) != 0);
}
