package db

import (
	"context"
	"crypto/sha256"
	"database/sql"
	"encoding/hex"
	"fmt"
	"io"
	"os"
	"path"
	"path/filepath"
	"strings"
	"sync"
	"time"
)

// Store is the single authoritative SQLite WAL backend for engine-go.
// IMPORTANT: engine-go owns its dedicated `glass-engine.db` file so legacy native
// SQLite writers (`metadata.db`) can NEVER collide or corrupt schema/WAL state.
// On first boot, Store can import existing data read-only from legacy `metadata.db`.
type Store struct {
	mu   sync.RWMutex
	db   *sql.DB
	path string
}

const CurrentSchemaVersion = 7

type IndexedFile struct {
	SiteID     string  `json:"site_id"`
	DirPath    string  `json:"dir_path"`
	RemotePath string  `json:"remote_path"`
	Name       string  `json:"name"`
	IsDir      bool    `json:"is_dir"`
	Size       int64   `json:"size"`
	Modified   float64 `json:"modified,omitempty"`
	Sign       string  `json:"sign"`
	Thumb      string  `json:"thumb"`
	FileType   int     `json:"file_type"`
	Provider   string  `json:"provider"`
	CanWrite   bool    `json:"can_write"`
	StableID   string  `json:"stable_id"`
}

type PagedFiles struct {
	Items      []IndexedFile `json:"items"`
	TotalCount int           `json:"total_count"`
	HasMore    bool          `json:"has_more"`
	NextCursor string        `json:"next_cursor,omitempty"`
}

type LibraryScope struct {
	ScopeID        string  `json:"scope_id"`
	SiteID         string  `json:"site_id"`
	RootPath       string  `json:"root_path"`
	Kind           string  `json:"kind"` // movie | tv | anime | video_personal | music | books
	ScrapeProvider string  `json:"scrape_provider"`
	WritebackNfo   bool    `json:"writeback_nfo"`
	Label          string  `json:"label"`
	CreatedAt      float64 `json:"created_at"`
}

type MediaEnrichment struct {
	SiteID        string   `json:"site_id"`
	RemotePath    string   `json:"remote_path"`
	Kind          string   `json:"kind"`
	Title         string   `json:"title"`
	OriginalTitle string   `json:"original_title"`
	Year          *int     `json:"year,omitempty"`
	Overview      string   `json:"overview"`
	Rating        *float64 `json:"rating,omitempty"`
	TmdbID        *int     `json:"tmdb_id,omitempty"`
	BangumiID     *int     `json:"bangumi_id,omitempty"`
	SeasonNum     *int     `json:"season_num,omitempty"`
	EpisodeNum    *int     `json:"episode_num,omitempty"`
	PosterURL     string   `json:"poster_url"`
	BackdropURL   string   `json:"backdrop_url"`
	Genres        string   `json:"genres"`
	CastJSON      string   `json:"cast_json"`
	Source        string   `json:"source"`
	ManualLocked  bool     `json:"manual_locked"`
	UpdatedAt     float64  `json:"updated_at"`
}

type AssetTag struct {
	SiteID      string   `json:"site_id"`
	RemotePath  string   `json:"remote_path"`
	Kind        string   `json:"kind"`
	Title       string   `json:"title"`
	Artist      string   `json:"artist"`
	Album       string   `json:"album"`
	TrackNum    *int     `json:"track_num,omitempty"`
	DurationSec *float64 `json:"duration_sec,omitempty"`
	CoverRef    string   `json:"cover_ref"`
	ExtraJSON   string   `json:"extra_json"`
	UpdatedAt   float64  `json:"updated_at"`
}

type PlaybackProgress struct {
	SiteID        string  `json:"site_id"`
	RemotePath    string  `json:"remote_path"`
	Kind          string  `json:"kind"` // video | music | book
	PositionSec   float64 `json:"position_sec"`
	DurationSec   float64 `json:"duration_sec"`
	CfiOrPage     string  `json:"cfi_or_page"`
	BookmarksJSON string  `json:"bookmarks_json"`
	SubtitlePref  string  `json:"subtitle_pref"`
	AudioPref     string  `json:"audio_pref"`
	DeviceID      string  `json:"device_id"`
	UpdatedAt     float64 `json:"updated_at"`
}

type BookHighlight struct {
	ID         string  `json:"id"`
	SiteID     string  `json:"site_id"`
	RemotePath string  `json:"remote_path"`
	CFI        string  `json:"cfi"`
	Color      string  `json:"color"` // yellow | green | blue | pink
	Quote      string  `json:"quote"`
	Note       string  `json:"note"`
	Chapter    string  `json:"chapter"`
	Deleted    bool    `json:"deleted"`
	CreatedAt  float64 `json:"created_at"`
	UpdatedAt  float64 `json:"updated_at"`
}

type SyncOutboxRow struct {
	Seq        int64   `json:"seq"`
	EntityType string  `json:"entity_type"` // progress | highlight | favorite | playlist | enrichment | scope
	EntityKey  string  `json:"entity_key"`
	Payload    string  `json:"payload"`
	Deleted    bool    `json:"deleted"`
	DeviceID   string  `json:"device_id"`
	UpdatedAt  float64 `json:"updated_at"`
}

// ComputeStableFileID builds a deterministic cross-device file identifier that survives re-indexing.
func ComputeStableFileID(remotePath string, size int64, contentHashOrMtime string) string {
	raw := fmt.Sprintf("%s|%d|%s", NormalizePath(remotePath), size, strings.TrimSpace(contentHashOrMtime))
	sum := sha256.Sum256([]byte(raw))
	return hex.EncodeToString(sum[:16])
}

func NormalizePath(p string) string {
	p = strings.TrimSpace(strings.ReplaceAll(p, "\\", "/"))
	if p == "" || p == "/" {
		return "/"
	}
	if !strings.HasPrefix(p, "/") {
		p = "/" + p
	}
	for strings.Contains(p, "//") {
		p = strings.ReplaceAll(p, "//", "/")
	}
	return strings.TrimRight(p, "/")
}

func Open(dbPath string) (*Store, error) {
	if err := os.MkdirAll(filepath.Dir(dbPath), 0o755); err != nil {
		return nil, err
	}
	conn, err := sql.Open(resolveSQLiteDriver(), dbPath)
	if err != nil {
		return nil, err
	}
	conn.SetMaxOpenConns(1)
	if _, err := conn.Exec(`PRAGMA journal_mode = WAL; PRAGMA synchronous = NORMAL; PRAGMA busy_timeout = 5000;`); err != nil {
		_ = conn.Close()
		return nil, fmt.Errorf("configure sqlite pragmas: %w", err)
	}
	st := &Store{db: conn, path: dbPath}
	if err := st.RunMigrations(); err != nil {
		_ = conn.Close()
		return nil, err
	}
	return st, nil
}

func (s *Store) Close() error {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.db.Close()
}

func (s *Store) DataDir() string {
	return filepath.Dir(s.path)
}

func (s *Store) SchemaVersion() (int, error) {
	s.mu.RLock()
	defer s.mu.RUnlock()
	return s.currentSchemaVersionLocked()
}

func (s *Store) currentSchemaVersionLocked() (int, error) {
	if _, err := s.db.Exec(`CREATE TABLE IF NOT EXISTS engine_schema_migrations (
		version INTEGER PRIMARY KEY,
		description TEXT NOT NULL,
		applied_at REAL NOT NULL
	);`); err != nil {
		return 0, err
	}
	var v sql.NullInt64
	if err := s.db.QueryRow(`SELECT MAX(version) FROM engine_schema_migrations`).Scan(&v); err != nil {
		return 0, err
	}
	if !v.Valid {
		return 0, nil
	}
	return int(v.Int64), nil
}

func (s *Store) createPreMigrationBackupLocked(fromVersion int) (string, error) {
	info, err := os.Stat(s.path)
	if err != nil || info.Size() == 0 {
		return "", nil
	}
	// Flush WAL so backup file is self-contained
	_, _ = s.db.Exec(`PRAGMA wal_checkpoint(TRUNCATE);`)
	bakPath := fmt.Sprintf("%s.bak-v%d-%d", s.path, fromVersion, time.Now().Unix())
	src, err := os.Open(s.path)
	if err != nil {
		return "", err
	}
	defer src.Close()
	dst, err := os.Create(bakPath)
	if err != nil {
		return "", err
	}
	defer dst.Close()
	if _, err := io.Copy(dst, src); err != nil {
		return "", err
	}
	return bakPath, nil
}

func (s *Store) columnExistsTx(tx *sql.Tx, table, column string) (bool, error) {
	rows, err := tx.Query(fmt.Sprintf(`PRAGMA table_info(%s);`, table))
	if err != nil {
		return false, err
	}
	defer rows.Close()
	for rows.Next() {
		var cid int
		var name, ctype string
		var notnull, pk int
		var dflt sql.NullString
		if err := rows.Scan(&cid, &name, &ctype, &notnull, &dflt, &pk); err != nil {
			return false, err
		}
		if strings.EqualFold(name, column) {
			return true, nil
		}
	}
	return false, rows.Err()
}

func (s *Store) ensureColumnTx(tx *sql.Tx, table, column, alterDDL string) error {
	exists, err := s.columnExistsTx(tx, table, column)
	if err != nil {
		return err
	}
	if exists {
		return nil
	}
	_, err = tx.Exec(alterDDL)
	return err
}

// RunMigrations applies ordered, transactional schema migrations (v1 -> v2 -> v3)
// with automatic pre-migration backups and rollback on failure.
func (s *Store) RunMigrations() error {
	s.mu.Lock()
	defer s.mu.Unlock()

	cur, err := s.currentSchemaVersionLocked()
	if err != nil {
		return err
	}
	if cur >= CurrentSchemaVersion {
		return nil
	}
	if cur > 0 {
		if _, err := s.createPreMigrationBackupLocked(cur); err != nil {
			return fmt.Errorf("backup before migration v%d: %w", cur, err)
		}
	}

	type migration struct {
		version int
		desc    string
		apply   func(tx *sql.Tx) error
	}
	migrations := []migration{
		{
			version: 1,
			desc:    "Baseline dir_index_entries and 3-center tables",
			apply: func(tx *sql.Tx) error {
				_, err := tx.Exec(`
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
					CREATE TABLE IF NOT EXISTS library_scopes (
						scope_id TEXT PRIMARY KEY,
						site_id TEXT NOT NULL,
						root_path TEXT NOT NULL,
						kind TEXT NOT NULL,
						scrape_provider TEXT NOT NULL DEFAULT 'tmdb',
						writeback_nfo INTEGER NOT NULL DEFAULT 1,
						label TEXT NOT NULL DEFAULT '',
						created_at REAL NOT NULL
					);
					CREATE TABLE IF NOT EXISTS media_enrichment (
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
					CREATE TABLE IF NOT EXISTS asset_tags (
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
					CREATE TABLE IF NOT EXISTS playback_progress (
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
					CREATE TABLE IF NOT EXISTS book_highlights (
						id TEXT PRIMARY KEY,
						site_id TEXT NOT NULL,
						remote_path TEXT NOT NULL,
						cfi TEXT NOT NULL,
						color TEXT NOT NULL DEFAULT 'yellow',
						quote TEXT NOT NULL DEFAULT '',
						note TEXT NOT NULL DEFAULT '',
						chapter TEXT NOT NULL DEFAULT '',
						created_at REAL NOT NULL
					);
					CREATE INDEX IF NOT EXISTS idx_book_highlights_file
						ON book_highlights(site_id, remote_path, created_at DESC);
				`)
				return err
			},
		},
		{
			version: 2,
			desc:    "Add manual_locked, device_id, highlight tombstones, stable_id via safe ALTER TABLE",
			apply: func(tx *sql.Tx) error {
				if err := s.ensureColumnTx(tx, "dir_index_entries", "stable_id",
					`ALTER TABLE dir_index_entries ADD COLUMN stable_id TEXT NOT NULL DEFAULT '';`); err != nil {
					return err
				}
				if err := s.ensureColumnTx(tx, "media_enrichment", "manual_locked",
					`ALTER TABLE media_enrichment ADD COLUMN manual_locked INTEGER NOT NULL DEFAULT 0;`); err != nil {
					return err
				}
				if err := s.ensureColumnTx(tx, "playback_progress", "device_id",
					`ALTER TABLE playback_progress ADD COLUMN device_id TEXT NOT NULL DEFAULT '';`); err != nil {
					return err
				}
				if err := s.ensureColumnTx(tx, "book_highlights", "deleted",
					`ALTER TABLE book_highlights ADD COLUMN deleted INTEGER NOT NULL DEFAULT 0;`); err != nil {
					return err
				}
				if err := s.ensureColumnTx(tx, "book_highlights", "updated_at",
					`ALTER TABLE book_highlights ADD COLUMN updated_at REAL NOT NULL DEFAULT 0;`); err != nil {
					return err
				}
				return nil
			},
		},
		{
			version: 3,
			desc:    "Add serverless .glass/ cloud metadata sync outbox, peers, config, playlists & favorites",
			apply: func(tx *sql.Tx) error {
				_, err := tx.Exec(`
					CREATE TABLE IF NOT EXISTS favorites (
						site_id TEXT NOT NULL,
						remote_path TEXT NOT NULL,
						deleted INTEGER NOT NULL DEFAULT 0,
						updated_at REAL NOT NULL,
						PRIMARY KEY(site_id, remote_path)
					) WITHOUT ROWID;
					CREATE TABLE IF NOT EXISTS music_playlists (
						playlist_id TEXT PRIMARY KEY,
						site_id TEXT NOT NULL,
						name TEXT NOT NULL,
						tracks_json TEXT NOT NULL DEFAULT '[]',
						deleted INTEGER NOT NULL DEFAULT 0,
						updated_at REAL NOT NULL
					);
					CREATE TABLE IF NOT EXISTS sync_outbox (
						seq INTEGER PRIMARY KEY AUTOINCREMENT,
						entity_type TEXT NOT NULL,
						entity_key TEXT NOT NULL,
						payload TEXT NOT NULL,
						deleted INTEGER NOT NULL DEFAULT 0,
						device_id TEXT NOT NULL,
						updated_at REAL NOT NULL
					);
					CREATE TABLE IF NOT EXISTS sync_peers (
						device_id TEXT PRIMARY KEY,
						last_pulled_seq INTEGER NOT NULL DEFAULT 0,
						last_seen_at REAL NOT NULL
					);
					CREATE TABLE IF NOT EXISTS sync_config (
						id INTEGER PRIMARY KEY CHECK(id = 1),
						enabled INTEGER NOT NULL DEFAULT 0,
						device_id TEXT NOT NULL,
						cloud_root TEXT NOT NULL DEFAULT '/.glass',
						scopes_json TEXT NOT NULL DEFAULT '{"media_index":true,"photo_index":true,"thumbnails":true,"playback_progress":true,"music_playlists":true,"favorites":true,"book_progress_and_notes":true}',
						last_pushed_seq INTEGER NOT NULL DEFAULT 0,
						updated_at REAL NOT NULL
					);
					CREATE INDEX IF NOT EXISTS idx_dir_entries_site_remote
						ON dir_index_entries(site_id, is_dir, remote_path);
				`)
				return err
			},
		},
		{
			version: 4,
			desc:    "Add NeoPlayer skip_configs and kind columns on favorites & playlists",
			apply: func(tx *sql.Tx) error {
				if _, err := tx.Exec(`
					CREATE TABLE IF NOT EXISTS skip_configs (
						scope_key TEXT PRIMARY KEY,
						intro_sec INTEGER NOT NULL DEFAULT 0,
						outro_sec INTEGER NOT NULL DEFAULT 0,
						updated_at REAL NOT NULL
					);
				`); err != nil {
					return err
				}
				if err := s.ensureColumnTx(tx, "favorites", "kind",
					`ALTER TABLE favorites ADD COLUMN kind TEXT NOT NULL DEFAULT 'video';`); err != nil {
					return err
				}
				if err := s.ensureColumnTx(tx, "music_playlists", "kind",
					`ALTER TABLE music_playlists ADD COLUMN kind TEXT NOT NULL DEFAULT 'music';`); err != nil {
					return err
				}
				return nil
			},
		},
		{
			version: 5,
			desc:    "Add Infuse/Tsukimi Cinema series_meta, episodes_meta, watched state & unified scraper settings",
			apply: func(tx *sql.Tx) error {
				_, err := tx.Exec(`
					CREATE TABLE IF NOT EXISTS cinema_series_meta (
						site_id TEXT NOT NULL,
						series_key TEXT NOT NULL,
						kind TEXT NOT NULL,
						title TEXT NOT NULL,
						original_title TEXT NOT NULL DEFAULT '',
						tagline TEXT NOT NULL DEFAULT '',
						year INTEGER,
						overview TEXT NOT NULL DEFAULT '',
						rating REAL,
						runtime_min INTEGER NOT NULL DEFAULT 0,
						tmdb_id INTEGER,
						bangumi_id INTEGER,
						poster_url TEXT NOT NULL DEFAULT '',
						backdrop_url TEXT NOT NULL DEFAULT '',
						logo_url TEXT NOT NULL DEFAULT '',
						genres TEXT NOT NULL DEFAULT '',
						cast_json TEXT NOT NULL DEFAULT '[]',
						seasons_count INTEGER NOT NULL DEFAULT 0,
						source TEXT NOT NULL DEFAULT 'local',
						manual_locked INTEGER NOT NULL DEFAULT 0,
						updated_at REAL NOT NULL,
						PRIMARY KEY(site_id, series_key)
					) WITHOUT ROWID;
					CREATE TABLE IF NOT EXISTS cinema_episodes_meta (
						series_key TEXT NOT NULL,
						season_num INTEGER NOT NULL,
						episode_num INTEGER NOT NULL,
						title TEXT NOT NULL DEFAULT '',
						overview TEXT NOT NULL DEFAULT '',
						still_url TEXT NOT NULL DEFAULT '',
						air_date TEXT NOT NULL DEFAULT '',
						runtime_min INTEGER NOT NULL DEFAULT 0,
						rating REAL,
						updated_at REAL NOT NULL,
						PRIMARY KEY(series_key, season_num, episode_num)
					) WITHOUT ROWID;
					CREATE TABLE IF NOT EXISTS cinema_watched (
						site_id TEXT NOT NULL,
						remote_path TEXT NOT NULL,
						watched INTEGER NOT NULL DEFAULT 1,
						updated_at REAL NOT NULL,
						PRIMARY KEY(site_id, remote_path)
					) WITHOUT ROWID;
					CREATE TABLE IF NOT EXISTS cinema_settings (
						id INTEGER PRIMARY KEY CHECK(id = 1),
						tmdb_api_key TEXT NOT NULL DEFAULT '',
						tmdb_api_base TEXT NOT NULL DEFAULT 'https://api.themoviedb.org/3',
						tmdb_image_base TEXT NOT NULL DEFAULT 'https://image.tmdb.org/t/p/w500',
						bangumi_api_base TEXT NOT NULL DEFAULT 'https://api.bgm.tv',
						default_writeback INTEGER NOT NULL DEFAULT 1,
						updated_at REAL NOT NULL
					);
				`)
				return err
			},
		},
		{
			version: 6,
			desc:    "Add unified app_preferences and nas_devices tables for 4-platform shared Liquid Glass shell",
			apply: func(tx *sql.Tx) error {
				_, err := tx.Exec(`
					CREATE TABLE IF NOT EXISTS nas_devices (
						device_id TEXT PRIMARY KEY,
						name TEXT NOT NULL,
						linked_site_id TEXT NOT NULL DEFAULT '',
						dsm_lan_url TEXT NOT NULL DEFAULT '',
						dsm_tailscale_url TEXT NOT NULL DEFAULT '',
						dsm_quickconnect_id TEXT NOT NULL DEFAULT '',
						dsm_username TEXT NOT NULL DEFAULT '',
						dsm_password TEXT NOT NULL DEFAULT '',
						qb_lan_url TEXT NOT NULL DEFAULT '',
						qb_tailscale_url TEXT NOT NULL DEFAULT '',
						qb_username TEXT NOT NULL DEFAULT '',
						qb_password TEXT NOT NULL DEFAULT '',
						aria2_url TEXT NOT NULL DEFAULT '',
						aria2_secret TEXT NOT NULL DEFAULT '',
						updated_at REAL NOT NULL
					);
					CREATE TABLE IF NOT EXISTS app_preferences (
						pref_key TEXT PRIMARY KEY,
						pref_value TEXT NOT NULL,
						updated_at REAL NOT NULL
					) WITHOUT ROWID;
				`)
				return err
			},
		},
		{
			version: 7,
			desc:    "Durable receipts for one-time native imports",
			apply: func(tx *sql.Tx) error {
				_, err := tx.Exec(`CREATE TABLE IF NOT EXISTS native_imports (
					kind TEXT NOT NULL, identity TEXT NOT NULL,
					PRIMARY KEY(kind, identity)
				) WITHOUT ROWID`)
				return err
			},
		},
	}

	for _, m := range migrations {
		if m.version <= cur {
			continue
		}
		tx, err := s.db.Begin()
		if err != nil {
			return fmt.Errorf("begin migration v%d: %w", m.version, err)
		}
		if err := m.apply(tx); err != nil {
			_ = tx.Rollback()
			return fmt.Errorf("apply migration v%d (%s) rolled back: %w", m.version, m.desc, err)
		}
		if _, err := tx.Exec(
			`INSERT INTO engine_schema_migrations(version, description, applied_at) VALUES (?, ?, ?)`,
			m.version, m.desc, float64(time.Now().Unix()),
		); err != nil {
			_ = tx.Rollback()
			return fmt.Errorf("record migration v%d rolled back: %w", m.version, err)
		}
		if err := tx.Commit(); err != nil {
			return fmt.Errorf("commit migration v%d: %w", m.version, err)
		}
	}
	return nil
}

// Import once, atomically. A restart must not bring back a deleted or renamed file.
func (s *Store) ImportFromLegacyDatabaseReadOnly(ctx context.Context, legacyPath string) (int, error) {
	if _, err := os.Stat(legacyPath); os.IsNotExist(err) {
		return 0, nil
	} else if err != nil {
		return 0, err
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	key := filepath.Clean(legacyPath)
	var seen bool
	if err := s.db.QueryRowContext(ctx, "SELECT EXISTS(SELECT 1 FROM native_imports WHERE kind='index' AND identity=?)", key).Scan(&seen); err != nil || seen {
		return 0, err
	}
	legacyConn, err := sql.Open(resolveSQLiteDriver(), "file:"+filepath.ToSlash(key)+"?mode=ro")
	if err != nil {
		return 0, err
	}
	defer legacyConn.Close()
	rows, err := legacyConn.QueryContext(ctx, `
		SELECT site_id, dir_path, remote_path, name, is_dir, size, COALESCE(modified,0),
		       COALESCE(sign,''), COALESCE(thumb,''), COALESCE(file_type,0), COALESCE(provider,''), COALESCE(can_write,1)
		FROM dir_index_entries`)
	if err != nil {
		return 0, err
	}
	defer rows.Close()
	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return 0, err
	}
	defer tx.Rollback()
	stmt, err := tx.PrepareContext(ctx, `
		INSERT OR IGNORE INTO dir_index_entries
		(site_id, dir_path, remote_path, name, is_dir, size, modified, created, sign, thumb, file_type, provider, can_write, stable_id)
		VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`)
	if err != nil {
		return 0, err
	}
	defer stmt.Close()
	imported := 0
	for rows.Next() {
		var sid, dp, rp, nm, sg, th, prov string
		var isDir, ft, cw int
		var sz int64
		var mod float64
		if err := rows.Scan(&sid, &dp, &rp, &nm, &isDir, &sz, &mod, &sg, &th, &ft, &prov, &cw); err != nil {
			return 0, err
		}
		stableID := ComputeStableFileID(rp, sz, fmt.Sprintf("%.0f", mod))
		res, err := stmt.ExecContext(ctx, sid, NormalizePath(dp), NormalizePath(rp), nm, isDir, sz, mod, mod, sg, th, ft, prov, cw, stableID)
		if err != nil {
			return 0, err
		}
		n, err := res.RowsAffected()
		if err != nil {
			return 0, err
		}
		imported += int(n)
	}
	if err := rows.Err(); err != nil {
		return 0, err
	}
	if _, err := tx.ExecContext(ctx, "INSERT INTO native_imports VALUES ('index',?)", key); err != nil {
		return 0, err
	}
	if err := tx.Commit(); err != nil {
		return 0, err
	}
	return imported, nil
}

func (s *Store) UpsertIndexedFiles(ctx context.Context, files []IndexedFile) error {
	return s.writeIndex(ctx, "", "", files)
}

// ReplaceDirIndexedFiles is only for a complete, unfiltered directory listing.
func (s *Store) ReplaceDirIndexedFiles(ctx context.Context, siteID, dirPath string, files []IndexedFile) error {
	if siteID == "" {
		return fmt.Errorf("missing site for directory snapshot")
	}
	dir := NormalizePath(dirPath)
	for _, f := range files {
		if f.SiteID != siteID || NormalizePath(f.DirPath) != dir || path.Dir(f.RemotePath) != dir {
			return fmt.Errorf("inconsistent directory snapshot")
		}
	}
	return s.writeIndex(ctx, siteID, dir, files)
}

func (s *Store) writeIndex(ctx context.Context, siteID, dir string, files []IndexedFile) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return err
	}
	defer func() { _ = tx.Rollback() }()

	if siteID != "" {
		if _, err := tx.ExecContext(ctx, "DELETE FROM dir_index_entries WHERE site_id=? AND dir_path=?", siteID, dir); err != nil {
			return err
		}
	}
	stmt, err := tx.PrepareContext(ctx, `
		INSERT OR REPLACE INTO dir_index_entries
		(site_id, dir_path, remote_path, name, is_dir, size, modified, created, sign, thumb, file_type, provider, can_write, stable_id)
		VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`)
	if err != nil {
		return err
	}
	defer stmt.Close()

	for _, f := range files {
		isDir, canWrite := 0, 0
		if f.IsDir {
			isDir = 1
		}
		if f.CanWrite {
			canWrite = 1
		}
		sid := f.StableID
		if sid == "" {
			sid = ComputeStableFileID(f.RemotePath, f.Size, fmt.Sprintf("%.0f", f.Modified))
		}
		if _, err := stmt.ExecContext(ctx,
			f.SiteID, NormalizePath(f.DirPath), NormalizePath(f.RemotePath), f.Name,
			isDir, f.Size, f.Modified, f.Modified, f.Sign, f.Thumb, f.FileType, f.Provider, canWrite, sid,
		); err != nil {
			return err
		}
	}
	return tx.Commit()
}

// MigrateRenamedPath atomically moves an indexed file (and preserves its enrichment, watch progress,
// watched state, and favorites) from oldPath -> newPath after an OpenList cloud rename so ZERO
// ghost old paths remain in SQLite.
func (s *Store) MigrateRenamedPath(ctx context.Context, siteID, oldPath, newPath, newName string) error {
	oldNorm := NormalizePath(oldPath)
	newNorm := NormalizePath(newPath)
	if strings.TrimSpace(siteID) == "" || oldNorm == newNorm {
		return nil
	}
	newDir := NormalizePath(path.Dir(newNorm))
	s.mu.Lock()
	defer s.mu.Unlock()
	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return err
	}
	defer func() { _ = tx.Rollback() }()

	_, _ = tx.ExecContext(ctx, `DELETE FROM dir_index_entries WHERE site_id = ? AND remote_path = ?`, siteID, newNorm)
	res, err := tx.ExecContext(ctx, `
		UPDATE dir_index_entries SET dir_path = ?, remote_path = ?, name = ?
		WHERE site_id = ? AND remote_path = ?`,
		newDir, newNorm, newName, siteID, oldNorm)
	if err != nil {
		return err
	}
	if n, _ := res.RowsAffected(); n == 0 {
		sid := ComputeStableFileID(newNorm, 0, "")
		_, _ = tx.ExecContext(ctx, `
			INSERT OR REPLACE INTO dir_index_entries
			(site_id, dir_path, remote_path, name, is_dir, size, modified, created, sign, thumb, file_type, provider, can_write, stable_id)
			VALUES (?, ?, ?, ?, 0, 0, 0, 0, '', '', 2, '', 1, ?)`,
			siteID, newDir, newNorm, newName, sid)
	}

	// Preserve user metadata across standardized renames
	_, _ = tx.ExecContext(ctx, `DELETE FROM media_enrichment WHERE site_id = ? AND remote_path = ?`, siteID, newNorm)
	_, _ = tx.ExecContext(ctx, `UPDATE media_enrichment SET remote_path = ? WHERE site_id = ? AND remote_path = ?`, newNorm, siteID, oldNorm)
	_, _ = tx.ExecContext(ctx, `DELETE FROM playback_progress WHERE site_id = ? AND remote_path = ?`, siteID, newNorm)
	_, _ = tx.ExecContext(ctx, `UPDATE playback_progress SET remote_path = ? WHERE site_id = ? AND remote_path = ?`, newNorm, siteID, oldNorm)
	_, _ = tx.ExecContext(ctx, `DELETE FROM cinema_watched WHERE site_id = ? AND remote_path = ?`, siteID, newNorm)
	_, _ = tx.ExecContext(ctx, `UPDATE cinema_watched SET remote_path = ? WHERE site_id = ? AND remote_path = ?`, newNorm, siteID, oldNorm)
	_, _ = tx.ExecContext(ctx, `DELETE FROM favorites WHERE site_id = ? AND remote_path = ?`, siteID, newNorm)
	_, _ = tx.ExecContext(ctx, `UPDATE favorites SET remote_path = ? WHERE site_id = ? AND remote_path = ?`, newNorm, siteID, oldNorm)

	return tx.Commit()
}

// MigrateRenamedDirPrefix atomically updates all indexed paths, metadata, watch progress, favorites,
// and matching library_scopes after a cloud source-folder or season-folder rename (e.g. `超人(2025)` -> `超人 (2025)`).
func (s *Store) MigrateRenamedDirPrefix(ctx context.Context, siteID, oldDir, newDir string) error {
	oldNorm := NormalizePath(oldDir)
	newNorm := NormalizePath(newDir)
	if strings.TrimSpace(siteID) == "" || oldNorm == "/" || newNorm == "/" || oldNorm == newNorm {
		return nil
	}
	oldPrefix := oldNorm + "/"
	oldLen := len(oldNorm)

	s.mu.Lock()
	defer s.mu.Unlock()
	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return err
	}
	defer func() { _ = tx.Rollback() }()

	// Update dir_index_entries rows under oldNorm
	_, _ = tx.ExecContext(ctx, `
		UPDATE OR REPLACE dir_index_entries
		SET dir_path = CASE
		      WHEN dir_path = ? THEN ?
		      WHEN SUBSTR(dir_path, 1, ?) = ? THEN ? || SUBSTR(dir_path, ?)
		      ELSE dir_path
		    END,
		    remote_path = CASE
		      WHEN remote_path = ? THEN ?
		      WHEN SUBSTR(remote_path, 1, ?) = ? THEN ? || SUBSTR(remote_path, ?)
		      ELSE remote_path
		    END
		WHERE site_id = ? AND (dir_path = ? OR SUBSTR(dir_path, 1, ?) = ? OR remote_path = ? OR SUBSTR(remote_path, 1, ?) = ?)`,
		oldNorm, newNorm, len(oldPrefix), oldPrefix, newNorm, oldLen+1,
		oldNorm, newNorm, len(oldPrefix), oldPrefix, newNorm, oldLen+1,
		siteID, oldNorm, len(oldPrefix), oldPrefix, oldNorm, len(oldPrefix), oldPrefix,
	)

	for _, tbl := range []string{"media_enrichment", "playback_progress", "cinema_watched", "favorites"} {
		q := fmt.Sprintf(`
			UPDATE OR REPLACE %s
			SET remote_path = ? || SUBSTR(remote_path, ?)
			WHERE site_id = ? AND (remote_path = ? OR SUBSTR(remote_path, 1, ?) = ?)`, tbl)
		_, _ = tx.ExecContext(ctx, q, newNorm, oldLen+1, siteID, oldNorm, len(oldPrefix), oldPrefix)
	}

	// Keep library_scopes pointing at the renamed folder if the user directly added that folder as a scope!
	newLabel := path.Base(newNorm)
	_, _ = tx.ExecContext(ctx, `
		UPDATE library_scopes
		SET root_path = CASE
		      WHEN root_path = ? THEN ?
		      WHEN SUBSTR(root_path, 1, ?) = ? THEN ? || SUBSTR(root_path, ?)
		      ELSE root_path
		    END,
		    label = CASE WHEN root_path = ? THEN ? ELSE label END
		WHERE site_id = ? AND (root_path = ? OR SUBSTR(root_path, 1, ?) = ?)`,
		oldNorm, newNorm, len(oldPrefix), oldPrefix, newNorm, oldLen+1,
		oldNorm, newLabel,
		siteID, oldNorm, len(oldPrefix), oldPrefix,
	)

	return tx.Commit()
}

// QueryIndexedPaged executes full keyset cursor pagination + exact TotalCount — ZERO silent truncation!
func (s *Store) QueryIndexedPaged(ctx context.Context, siteID, prefix string, exts []string, afterPath string, limit int) (PagedFiles, error) {
	s.mu.RLock()
	defer s.mu.RUnlock()

	if limit <= 0 {
		limit = 200
	}
	if limit > 1000 {
		limit = 1000
	}
	norm := NormalizePath(prefix)
	baseWhere := []string{"site_id = ?", "is_dir = 0"}
	baseArgs := []any{siteID}

	if norm != "/" {
		baseWhere = append(baseWhere, "(remote_path = ? OR remote_path LIKE ?)")
		baseArgs = append(baseArgs, norm, norm+"/%")
	}

	var extClauses []string
	for _, raw := range exts {
		e := strings.ToLower(strings.TrimPrefix(strings.TrimSpace(raw), "."))
		if e == "" {
			continue
		}
		extClauses = append(extClauses, "LOWER(name) LIKE ?")
		baseArgs = append(baseArgs, "%."+e)
	}
	if len(extClauses) > 0 {
		baseWhere = append(baseWhere, "("+strings.Join(extClauses, " OR ")+")")
	}

	var totalCount int
	countQ := fmt.Sprintf(`SELECT COUNT(*) FROM dir_index_entries WHERE %s`, strings.Join(baseWhere, " AND "))
	if err := s.db.QueryRowContext(ctx, countQ, baseArgs...).Scan(&totalCount); err != nil {
		return PagedFiles{}, err
	}

	pageWhere := append([]string{}, baseWhere...)
	pageArgs := append([]any{}, baseArgs...)
	if strings.TrimSpace(afterPath) != "" {
		pageWhere = append(pageWhere, "remote_path > ?")
		pageArgs = append(pageArgs, NormalizePath(afterPath))
	}
	// Fetch limit+1 rows to determine exact HasMore cleanly
	pageArgs = append(pageArgs, limit+1)

	q := fmt.Sprintf(`
		SELECT site_id, dir_path, remote_path, name, is_dir, size, COALESCE(modified,0),
		       sign, thumb, file_type, COALESCE(provider,''), can_write, COALESCE(stable_id,'')
		FROM dir_index_entries
		WHERE %s
		ORDER BY remote_path ASC
		LIMIT ?`, strings.Join(pageWhere, " AND "))

	rows, err := s.db.QueryContext(ctx, q, pageArgs...)
	if err != nil {
		return PagedFiles{}, err
	}
	defer rows.Close()

	items := make([]IndexedFile, 0, limit)
	for rows.Next() {
		var f IndexedFile
		var isDir, canWrite int
		if err := rows.Scan(&f.SiteID, &f.DirPath, &f.RemotePath, &f.Name, &isDir, &f.Size,
			&f.Modified, &f.Sign, &f.Thumb, &f.FileType, &f.Provider, &canWrite, &f.StableID); err != nil {
			return PagedFiles{}, err
		}
		f.IsDir = isDir != 0
		f.CanWrite = canWrite != 0
		items = append(items, f)
	}
	if err := rows.Err(); err != nil {
		return PagedFiles{}, err
	}

	hasMore := len(items) > limit
	if hasMore {
		items = items[:limit]
	}
	nextCursor := ""
	if hasMore && len(items) > 0 {
		nextCursor = items[len(items)-1].RemotePath
	}
	return PagedFiles{
		Items:      items,
		TotalCount: totalCount,
		HasMore:    hasMore,
		NextCursor: nextCursor,
	}, nil
}

func (s *Store) UpsertScope(ctx context.Context, sc LibraryScope) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	return writeUpsertScope(ctx, s.db, sc)
}

func writeUpsertScope(ctx context.Context, dst sqlWriter, sc LibraryScope) error {
	if sc.CreatedAt == 0 {
		sc.CreatedAt = float64(time.Now().Unix())
	}
	wb := 0
	if sc.WritebackNfo {
		wb = 1
	}
	_, err := dst.ExecContext(ctx, `
		INSERT INTO library_scopes
		(scope_id, site_id, root_path, kind, scrape_provider, writeback_nfo, label, created_at)
		VALUES (?, ?, ?, ?, ?, ?, ?, ?)
		ON CONFLICT(scope_id) DO UPDATE SET
			root_path=excluded.root_path, kind=excluded.kind, scrape_provider=excluded.scrape_provider,
			writeback_nfo=excluded.writeback_nfo, label=excluded.label, created_at=excluded.created_at
		WHERE library_scopes.site_id=excluded.site_id`,
		sc.ScopeID, sc.SiteID, NormalizePath(sc.RootPath), sc.Kind, sc.ScrapeProvider, wb, sc.Label, sc.CreatedAt)
	return err
}

func (s *Store) ListScopes(ctx context.Context, siteID, kind string) ([]LibraryScope, error) {
	s.mu.RLock()
	defer s.mu.RUnlock()
	var where []string
	var args []any
	if siteID != "" {
		where = append(where, "site_id = ?")
		args = append(args, siteID)
	}
	if kind != "" {
		where = append(where, "kind = ?")
		args = append(args, kind)
	}
	q := "SELECT scope_id, site_id, root_path, kind, scrape_provider, writeback_nfo, label, created_at FROM library_scopes"
	if len(where) > 0 {
		q += " WHERE " + strings.Join(where, " AND ")
	}
	q += " ORDER BY created_at DESC"
	rows, err := s.db.QueryContext(ctx, q, args...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []LibraryScope
	for rows.Next() {
		var sc LibraryScope
		var wb int
		if err := rows.Scan(&sc.ScopeID, &sc.SiteID, &sc.RootPath, &sc.Kind, &sc.ScrapeProvider, &wb, &sc.Label, &sc.CreatedAt); err != nil {
			return nil, err
		}
		sc.WritebackNfo = wb != 0
		out = append(out, sc)
	}
	return out, rows.Err()
}

// A peer's scope ID must never remove a local scope on another site.
func (s *Store) DeletePeerScope(ctx context.Context, id, site string) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	_, err := s.db.ExecContext(ctx, "DELETE FROM library_scopes WHERE scope_id=? AND site_id=?", id, site)
	return err
}

func (s *Store) DeleteScope(ctx context.Context, scopeID string) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	return writeDeleteScope(ctx, s.db, scopeID)
}

func writeDeleteScope(ctx context.Context, dst sqlWriter, scopeID string) error {
	_, err := dst.ExecContext(ctx, "DELETE FROM library_scopes WHERE scope_id = ?", scopeID)
	return err
}

func (s *Store) UpsertEnrichment(ctx context.Context, row MediaEnrichment) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	return writeUpsertEnrichment(ctx, s.db, row)
}

func writeUpsertEnrichment(ctx context.Context, dst sqlWriter, row MediaEnrichment) error {
	if row.UpdatedAt == 0 {
		row.UpdatedAt = float64(time.Now().Unix())
	}
	if row.CastJSON == "" {
		row.CastJSON = "[]"
	}
	locked := 0
	if row.ManualLocked {
		locked = 1
	}
	_, err := dst.ExecContext(ctx, `
		INSERT OR REPLACE INTO media_enrichment
		(site_id, remote_path, kind, title, original_title, year, overview, rating,
		 tmdb_id, bangumi_id, season_num, episode_num, poster_url, backdrop_url, genres, cast_json, source, manual_locked, updated_at)
		VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
		row.SiteID, NormalizePath(row.RemotePath), row.Kind, row.Title, row.OriginalTitle, row.Year,
		row.Overview, row.Rating, row.TmdbID, row.BangumiID, row.SeasonNum, row.EpisodeNum,
		row.PosterURL, row.BackdropURL, row.Genres, row.CastJSON, row.Source, locked, row.UpdatedAt)
	return err
}

func (s *Store) ListEnrichments(ctx context.Context, siteID string) (map[string]MediaEnrichment, error) {
	s.mu.RLock()
	defer s.mu.RUnlock()
	rows, err := s.db.QueryContext(ctx, `
		SELECT site_id, remote_path, kind, title, original_title, year, overview, rating,
		       tmdb_id, bangumi_id, season_num, episode_num, poster_url, backdrop_url, genres, cast_json, source, manual_locked, updated_at
		FROM media_enrichment WHERE site_id = ?`, siteID)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := map[string]MediaEnrichment{}
	for rows.Next() {
		var m MediaEnrichment
		var locked int
		if err := rows.Scan(&m.SiteID, &m.RemotePath, &m.Kind, &m.Title, &m.OriginalTitle, &m.Year,
			&m.Overview, &m.Rating, &m.TmdbID, &m.BangumiID, &m.SeasonNum, &m.EpisodeNum,
			&m.PosterURL, &m.BackdropURL, &m.Genres, &m.CastJSON, &m.Source, &locked, &m.UpdatedAt); err != nil {
			return nil, err
		}
		m.ManualLocked = locked != 0
		out[m.RemotePath] = m
	}
	return out, rows.Err()
}

func (s *Store) UpsertAssetTag(ctx context.Context, t AssetTag) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	if t.UpdatedAt == 0 {
		t.UpdatedAt = float64(time.Now().Unix())
	}
	if t.ExtraJSON == "" {
		t.ExtraJSON = "{}"
	}
	_, err := s.db.ExecContext(ctx, `
		INSERT OR REPLACE INTO asset_tags
		(site_id, remote_path, kind, title, artist, album, track_num, duration_sec, cover_ref, extra_json, updated_at)
		VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
		t.SiteID, NormalizePath(t.RemotePath), t.Kind, t.Title, t.Artist, t.Album,
		t.TrackNum, t.DurationSec, t.CoverRef, t.ExtraJSON, t.UpdatedAt)
	return err
}

func (s *Store) ListAssetTags(ctx context.Context, siteID, kind string) (map[string]AssetTag, error) {
	s.mu.RLock()
	defer s.mu.RUnlock()
	rows, err := s.db.QueryContext(ctx, `
		SELECT site_id, remote_path, kind, title, artist, album, track_num, duration_sec, cover_ref, extra_json, updated_at
		FROM asset_tags WHERE site_id = ? AND kind = ?`, siteID, kind)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := map[string]AssetTag{}
	for rows.Next() {
		var t AssetTag
		if err := rows.Scan(&t.SiteID, &t.RemotePath, &t.Kind, &t.Title, &t.Artist, &t.Album,
			&t.TrackNum, &t.DurationSec, &t.CoverRef, &t.ExtraJSON, &t.UpdatedAt); err != nil {
			return nil, err
		}
		out[t.RemotePath] = t
	}
	return out, rows.Err()
}

func (s *Store) UpsertProgress(ctx context.Context, p PlaybackProgress) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	return writeUpsertProgress(ctx, s.db, p)
}

func writeUpsertProgress(ctx context.Context, dst sqlWriter, p PlaybackProgress) error {
	if p.UpdatedAt == 0 {
		p.UpdatedAt = float64(time.Now().Unix())
	}
	if p.BookmarksJSON == "" {
		p.BookmarksJSON = "[]"
	}
	_, err := dst.ExecContext(ctx, `
		INSERT OR REPLACE INTO playback_progress
		(site_id, remote_path, kind, position_sec, duration_sec, cfi_or_page, bookmarks_json, subtitle_pref, audio_pref, device_id, updated_at)
		VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
		p.SiteID, NormalizePath(p.RemotePath), p.Kind, p.PositionSec, p.DurationSec,
		p.CfiOrPage, p.BookmarksJSON, p.SubtitlePref, p.AudioPref, p.DeviceID, p.UpdatedAt)
	return err
}

func (s *Store) GetProgress(ctx context.Context, siteID, remotePath string) (*PlaybackProgress, error) {
	s.mu.RLock()
	defer s.mu.RUnlock()
	var p PlaybackProgress
	err := s.db.QueryRowContext(ctx, `
		SELECT site_id, remote_path, kind, position_sec, duration_sec, cfi_or_page, bookmarks_json, subtitle_pref, audio_pref, device_id, updated_at
		FROM playback_progress WHERE site_id = ? AND remote_path = ?`,
		siteID, NormalizePath(remotePath)).Scan(
		&p.SiteID, &p.RemotePath, &p.Kind, &p.PositionSec, &p.DurationSec,
		&p.CfiOrPage, &p.BookmarksJSON, &p.SubtitlePref, &p.AudioPref, &p.DeviceID, &p.UpdatedAt)
	if err == sql.ErrNoRows {
		return nil, nil
	}
	return &p, err
}

func (s *Store) ListRecentProgress(ctx context.Context, siteID, kind string, limit int) ([]PlaybackProgress, error) {
	s.mu.RLock()
	defer s.mu.RUnlock()
	if limit <= 0 {
		limit = 200
	}
	rows, err := s.db.QueryContext(ctx, `
		SELECT site_id, remote_path, kind, position_sec, duration_sec, cfi_or_page, bookmarks_json, subtitle_pref, audio_pref, device_id, updated_at
		FROM playback_progress WHERE site_id = ? AND kind = ? ORDER BY updated_at DESC LIMIT ?`, siteID, kind, limit)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []PlaybackProgress
	for rows.Next() {
		var p PlaybackProgress
		if err := rows.Scan(&p.SiteID, &p.RemotePath, &p.Kind, &p.PositionSec, &p.DurationSec,
			&p.CfiOrPage, &p.BookmarksJSON, &p.SubtitlePref, &p.AudioPref, &p.DeviceID, &p.UpdatedAt); err != nil {
			return nil, err
		}
		out = append(out, p)
	}
	return out, rows.Err()
}

func (s *Store) UpsertHighlight(ctx context.Context, h BookHighlight) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	return writeUpsertHighlight(ctx, s.db, h)
}

func writeUpsertHighlight(ctx context.Context, dst sqlWriter, h BookHighlight) error {
	now := float64(time.Now().Unix())
	if h.CreatedAt == 0 {
		h.CreatedAt = now
	}
	if h.UpdatedAt == 0 {
		h.UpdatedAt = now
	}
	if h.Color == "" {
		h.Color = "yellow"
	}
	del := 0
	if h.Deleted {
		del = 1
	}
	_, err := dst.ExecContext(ctx, `
		INSERT INTO book_highlights
		(id, site_id, remote_path, cfi, color, quote, note, chapter, deleted, created_at, updated_at)
		VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?) ON CONFLICT(id) DO UPDATE SET
		site_id=CASE WHEN excluded.deleted=1 THEN book_highlights.site_id ELSE excluded.site_id END,
		remote_path=CASE WHEN excluded.deleted=1 THEN book_highlights.remote_path ELSE excluded.remote_path END,
		cfi=excluded.cfi, color=excluded.color, quote=excluded.quote, note=excluded.note,
		chapter=excluded.chapter, deleted=excluded.deleted, updated_at=excluded.updated_at
		WHERE excluded.updated_at >= book_highlights.updated_at
		AND (book_highlights.site_id=excluded.site_id OR book_highlights.site_id='' OR (excluded.site_id='' AND excluded.deleted=1))`,
		h.ID, h.SiteID, NormalizePath(h.RemotePath), h.CFI, h.Color, h.Quote, h.Note, h.Chapter, del, h.CreatedAt, h.UpdatedAt)
	return err
}

func (s *Store) ListHighlights(ctx context.Context, siteID, remotePath string) ([]BookHighlight, error) {
	s.mu.RLock()
	defer s.mu.RUnlock()
	rows, err := s.db.QueryContext(ctx, `
		SELECT id, site_id, remote_path, cfi, color, quote, note, chapter, deleted, created_at, updated_at
		FROM book_highlights WHERE site_id = ? AND remote_path = ? AND deleted = 0 ORDER BY created_at DESC`,
		siteID, NormalizePath(remotePath))
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []BookHighlight
	for rows.Next() {
		var h BookHighlight
		var del int
		if err := rows.Scan(&h.ID, &h.SiteID, &h.RemotePath, &h.CFI, &h.Color, &h.Quote, &h.Note, &h.Chapter, &del, &h.CreatedAt, &h.UpdatedAt); err != nil {
			return nil, err
		}
		h.Deleted = del != 0
		out = append(out, h)
	}
	return out, rows.Err()
}

func (s *Store) DeleteHighlight(ctx context.Context, id string) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	return writeDeleteHighlight(ctx, s.db, id)
}

func writeDeleteHighlight(ctx context.Context, dst sqlWriter, id string) error {
	// Tombstone soft-delete so cross-device .glass/ sync propagates deletions cleanly!
	_, err := dst.ExecContext(ctx, "UPDATE book_highlights SET deleted = 1, updated_at = ? WHERE id = ?", float64(time.Now().Unix()), id)
	return err
}

func (s *Store) AppendSyncOutbox(ctx context.Context, row SyncOutboxRow) (int64, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	return writeAppendSyncOutbox(ctx, s.db, row)
}

func writeAppendSyncOutbox(ctx context.Context, dst sqlWriter, row SyncOutboxRow) (int64, error) {
	if row.UpdatedAt == 0 {
		row.UpdatedAt = float64(time.Now().Unix())
	}
	del := 0
	if row.Deleted {
		del = 1
	}
	res, err := dst.ExecContext(ctx, `
		INSERT INTO sync_outbox(entity_type, entity_key, payload, deleted, device_id, updated_at)
		VALUES (?, ?, ?, ?, ?, ?)`,
		row.EntityType, row.EntityKey, row.Payload, del, row.DeviceID, row.UpdatedAt)
	if err != nil {
		return 0, err
	}
	return res.LastInsertId()
}

func (s *Store) ReadSyncOutboxSince(ctx context.Context, afterSeq int64, limit int) ([]SyncOutboxRow, error) {
	s.mu.RLock()
	defer s.mu.RUnlock()
	if limit <= 0 {
		limit = 500
	}
	rows, err := s.db.QueryContext(ctx, `
		SELECT seq, entity_type, entity_key, payload, deleted, device_id, updated_at
		FROM sync_outbox WHERE seq > ? ORDER BY seq ASC LIMIT ?`, afterSeq, limit)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []SyncOutboxRow
	for rows.Next() {
		var r SyncOutboxRow
		var del int
		if err := rows.Scan(&r.Seq, &r.EntityType, &r.EntityKey, &r.Payload, &del, &r.DeviceID, &r.UpdatedAt); err != nil {
			return nil, err
		}
		r.Deleted = del != 0
		out = append(out, r)
	}
	return out, rows.Err()
}

func (s *Store) GetPeerSeq(ctx context.Context, deviceID string) (int64, error) {
	s.mu.RLock()
	defer s.mu.RUnlock()
	var seq int64
	err := s.db.QueryRowContext(ctx, `SELECT last_pulled_seq FROM sync_peers WHERE device_id = ?`, deviceID).Scan(&seq)
	if err == sql.ErrNoRows {
		return 0, nil
	}
	return seq, err
}

func (s *Store) SetPeerSeq(ctx context.Context, deviceID string, seq int64) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	_, err := s.db.ExecContext(ctx, `
		INSERT INTO sync_peers(device_id, last_pulled_seq, last_seen_at)
		VALUES (?, ?, ?) ON CONFLICT(device_id) DO UPDATE SET
		last_pulled_seq=excluded.last_pulled_seq, last_seen_at=excluded.last_seen_at
		WHERE excluded.last_pulled_seq > sync_peers.last_pulled_seq`, deviceID, seq, float64(time.Now().Unix()))
	return err
}

// --- NeoPlayer & P1 unified persistence: Skip Intro/Outro, Favorites, Playlists ---

type SkipConfigRow struct {
	ScopeKey  string  `json:"scope_key"`
	IntroSec  int     `json:"intro_sec"`
	OutroSec  int     `json:"outro_sec"`
	UpdatedAt float64 `json:"updated_at"`
}

func (s *Store) UpsertSkipConfig(ctx context.Context, cfg SkipConfigRow) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	if cfg.UpdatedAt == 0 {
		cfg.UpdatedAt = float64(time.Now().Unix())
	}
	if cfg.IntroSec < 0 {
		cfg.IntroSec = 0
	}
	if cfg.OutroSec < 0 {
		cfg.OutroSec = 0
	}
	_, err := s.db.ExecContext(ctx, `
		INSERT OR REPLACE INTO skip_configs(scope_key, intro_sec, outro_sec, updated_at)
		VALUES (?, ?, ?, ?)`, NormalizePath(cfg.ScopeKey), cfg.IntroSec, cfg.OutroSec, cfg.UpdatedAt)
	return err
}

func (s *Store) GetSkipConfig(ctx context.Context, scopeKey string) (*SkipConfigRow, error) {
	s.mu.RLock()
	defer s.mu.RUnlock()
	var row SkipConfigRow
	err := s.db.QueryRowContext(ctx, `
		SELECT scope_key, intro_sec, outro_sec, updated_at
		FROM skip_configs WHERE scope_key = ?`, NormalizePath(scopeKey)).
		Scan(&row.ScopeKey, &row.IntroSec, &row.OutroSec, &row.UpdatedAt)
	if err == sql.ErrNoRows {
		return nil, nil
	}
	return &row, err
}

func (s *Store) ListSkipConfigs(ctx context.Context) ([]SkipConfigRow, error) {
	s.mu.RLock()
	defer s.mu.RUnlock()
	rows, err := s.db.QueryContext(ctx, `
		SELECT scope_key, intro_sec, outro_sec, updated_at
		FROM skip_configs ORDER BY updated_at DESC`)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := []SkipConfigRow{}
	for rows.Next() {
		var r SkipConfigRow
		if err := rows.Scan(&r.ScopeKey, &r.IntroSec, &r.OutroSec, &r.UpdatedAt); err != nil {
			return nil, err
		}
		out = append(out, r)
	}
	return out, rows.Err()
}

type FavoriteRow struct {
	SiteID     string  `json:"site_id"`
	RemotePath string  `json:"remote_path"`
	Kind       string  `json:"kind"` // video | music | book | photo
	Deleted    bool    `json:"deleted"`
	UpdatedAt  float64 `json:"updated_at"`
}

func (s *Store) SetFavorite(ctx context.Context, fav FavoriteRow) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	return writeSetFavorite(ctx, s.db, fav)
}

func writeSetFavorite(ctx context.Context, dst sqlWriter, fav FavoriteRow) error {
	if fav.UpdatedAt == 0 {
		fav.UpdatedAt = float64(time.Now().Unix())
	}
	if strings.TrimSpace(fav.Kind) == "" {
		fav.Kind = "video"
	}
	del := 0
	if fav.Deleted {
		del = 1
	}
	_, err := dst.ExecContext(ctx, `
		INSERT INTO favorites(site_id, remote_path, kind, deleted, updated_at)
		VALUES (?, ?, ?, ?, ?) ON CONFLICT(site_id,remote_path) DO UPDATE SET
		kind=excluded.kind, deleted=excluded.deleted, updated_at=excluded.updated_at
		WHERE excluded.updated_at >= favorites.updated_at`, fav.SiteID, NormalizePath(fav.RemotePath), fav.Kind, del, fav.UpdatedAt)
	return err
}

func (s *Store) ListFavorites(ctx context.Context, siteID, kind string) ([]FavoriteRow, error) {
	s.mu.RLock()
	defer s.mu.RUnlock()
	where := []string{"deleted = 0"}
	args := []any{}
	if strings.TrimSpace(siteID) != "" {
		where = append(where, "site_id = ?")
		args = append(args, siteID)
	}
	if strings.TrimSpace(kind) != "" {
		where = append(where, "kind = ?")
		args = append(args, kind)
	}
	q := fmt.Sprintf(`SELECT site_id, remote_path, COALESCE(kind,'video'), deleted, updated_at
		FROM favorites WHERE %s ORDER BY updated_at DESC`, strings.Join(where, " AND "))
	rows, err := s.db.QueryContext(ctx, q, args...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := []FavoriteRow{}
	for rows.Next() {
		var r FavoriteRow
		var del int
		if err := rows.Scan(&r.SiteID, &r.RemotePath, &r.Kind, &del, &r.UpdatedAt); err != nil {
			return nil, err
		}
		r.Deleted = del != 0
		out = append(out, r)
	}
	return out, rows.Err()
}

type PlaylistRow struct {
	PlaylistID string  `json:"playlist_id"`
	SiteID     string  `json:"site_id"`
	Name       string  `json:"name"`
	Kind       string  `json:"kind"` // video | music
	TracksJSON string  `json:"tracks_json"`
	Deleted    bool    `json:"deleted"`
	UpdatedAt  float64 `json:"updated_at"`
}

func (s *Store) UpsertPlaylist(ctx context.Context, pl PlaylistRow) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	return writeUpsertPlaylist(ctx, s.db, pl)
}

func writeUpsertPlaylist(ctx context.Context, dst sqlWriter, pl PlaylistRow) error {
	if pl.UpdatedAt == 0 {
		pl.UpdatedAt = float64(time.Now().Unix())
	}
	if strings.TrimSpace(pl.Kind) == "" {
		pl.Kind = "music"
	}
	if strings.TrimSpace(pl.TracksJSON) == "" {
		pl.TracksJSON = "[]"
	}
	del := 0
	if pl.Deleted {
		del = 1
	}
	_, err := dst.ExecContext(ctx, `
		INSERT INTO music_playlists(playlist_id, site_id, name, kind, tracks_json, deleted, updated_at)
		VALUES (?, ?, ?, ?, ?, ?, ?) ON CONFLICT(playlist_id) DO UPDATE SET
		site_id=CASE WHEN excluded.deleted=1 THEN music_playlists.site_id ELSE excluded.site_id END,
		name=excluded.name, kind=excluded.kind, tracks_json=excluded.tracks_json,
		deleted=excluded.deleted, updated_at=excluded.updated_at
		WHERE excluded.updated_at >= music_playlists.updated_at
		AND (music_playlists.site_id=excluded.site_id OR music_playlists.site_id='' OR (excluded.site_id='' AND excluded.deleted=1))`, pl.PlaylistID, pl.SiteID, pl.Name, pl.Kind, pl.TracksJSON, del, pl.UpdatedAt)
	return err
}

func (s *Store) ListPlaylists(ctx context.Context, siteID, kind string) ([]PlaylistRow, error) {
	s.mu.RLock()
	defer s.mu.RUnlock()
	where := []string{"deleted = 0"}
	args := []any{}
	if strings.TrimSpace(siteID) != "" {
		where = append(where, "site_id = ?")
		args = append(args, siteID)
	}
	if strings.TrimSpace(kind) != "" {
		where = append(where, "kind = ?")
		args = append(args, kind)
	}
	q := fmt.Sprintf(`SELECT playlist_id, site_id, name, COALESCE(kind,'music'), tracks_json, deleted, updated_at
		FROM music_playlists WHERE %s ORDER BY updated_at DESC`, strings.Join(where, " AND "))
	rows, err := s.db.QueryContext(ctx, q, args...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := []PlaylistRow{}
	for rows.Next() {
		var r PlaylistRow
		var del int
		if err := rows.Scan(&r.PlaylistID, &r.SiteID, &r.Name, &r.Kind, &r.TracksJSON, &del, &r.UpdatedAt); err != nil {
			return nil, err
		}
		r.Deleted = del != 0
		out = append(out, r)
	}
	return out, rows.Err()
}

func (s *Store) DeletePlaylist(ctx context.Context, playlistID string) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	return writeDeletePlaylist(ctx, s.db, playlistID)
}

func writeDeletePlaylist(ctx context.Context, dst sqlWriter, playlistID string) error {
	_, err := dst.ExecContext(ctx, `UPDATE music_playlists SET deleted = 1, updated_at = ? WHERE playlist_id = ?`,
		float64(time.Now().Unix()), playlistID)
	return err
}
