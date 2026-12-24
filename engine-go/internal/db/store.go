package db

import (
	"context"
	"database/sql"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"

	_ "modernc.org/sqlite"
)

// Store is the single authoritative SQLite WAL backend for all 4 platforms
// (Windows, macOS, iOS/LiveContainer, Android). It reuses the canonical
// `dir_index_entries` table with zero duplicate file databases.
type Store struct {
	mu   sync.RWMutex
	db   *sql.DB
	path string
}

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
	UpdatedAt     float64  `json:"updated_at"`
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
	CreatedAt  float64 `json:"created_at"`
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

const schemaSQL = `
PRAGMA journal_mode = WAL;
PRAGMA synchronous = NORMAL;
PRAGMA busy_timeout = 5000;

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
`

func Open(dbPath string) (*Store, error) {
	if err := os.MkdirAll(filepath.Dir(dbPath), 0o755); err != nil {
		return nil, err
	}
	conn, err := sql.Open("sqlite", dbPath)
	if err != nil {
		return nil, err
	}
	conn.SetMaxOpenConns(1)
	if _, err := conn.Exec(schemaSQL); err != nil {
		_ = conn.Close()
		return nil, fmt.Errorf("migrate sqlite schema: %w", err)
	}
	return &Store{db: conn, path: dbPath}, nil
}

func (s *Store) Close() error {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.db.Close()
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

func (s *Store) UpsertIndexedFiles(ctx context.Context, files []IndexedFile) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return err
	}
	defer func() { _ = tx.Rollback() }()

	stmt, err := tx.PrepareContext(ctx, `
		INSERT OR REPLACE INTO dir_index_entries
		(site_id, dir_path, remote_path, name, is_dir, size, modified, created, sign, thumb, file_type, provider, can_write)
		VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`)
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
		if _, err := stmt.ExecContext(ctx,
			f.SiteID, NormalizePath(f.DirPath), NormalizePath(f.RemotePath), f.Name,
			isDir, f.Size, f.Modified, f.Modified, f.Sign, f.Thumb, f.FileType, f.Provider, canWrite,
		); err != nil {
			return err
		}
	}
	return tx.Commit()
}

// QueryIndexedByExtensions filters directly in SQL BEFORE LIMIT using the canonical `dir_path` column.
func (s *Store) QueryIndexedByExtensions(ctx context.Context, siteID, prefix string, exts []string, limit int) ([]IndexedFile, error) {
	s.mu.RLock()
	defer s.mu.RUnlock()

	if limit <= 0 {
		limit = 3000
	}
	norm := NormalizePath(prefix)
	where := []string{"site_id = ?", "is_dir = 0"}
	args := []any{siteID}

	if norm != "/" {
		where = append(where, "(remote_path = ? OR remote_path LIKE ?)")
		args = append(args, norm, norm+"/%")
	}

	var extClauses []string
	for _, raw := range exts {
		e := strings.ToLower(strings.TrimPrefix(strings.TrimSpace(raw), "."))
		if e == "" {
			continue
		}
		extClauses = append(extClauses, "LOWER(name) LIKE ?")
		args = append(args, "%."+e)
	}
	if len(extClauses) > 0 {
		where = append(where, "("+strings.Join(extClauses, " OR ")+")")
	}
	args = append(args, limit)

	q := fmt.Sprintf(`
		SELECT site_id, dir_path, remote_path, name, is_dir, size, COALESCE(modified,0),
		       sign, thumb, file_type, COALESCE(provider,''), can_write
		FROM dir_index_entries
		WHERE %s
		ORDER BY remote_path ASC
		LIMIT ?`, strings.Join(where, " AND "))

	rows, err := s.db.QueryContext(ctx, q, args...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()

	var out []IndexedFile
	for rows.Next() {
		var f IndexedFile
		var isDir, canWrite int
		if err := rows.Scan(&f.SiteID, &f.DirPath, &f.RemotePath, &f.Name, &isDir, &f.Size,
			&f.Modified, &f.Sign, &f.Thumb, &f.FileType, &f.Provider, &canWrite); err != nil {
			return nil, err
		}
		f.IsDir = isDir != 0
		f.CanWrite = canWrite != 0
		out = append(out, f)
	}
	return out, rows.Err()
}

func (s *Store) UpsertScope(ctx context.Context, sc LibraryScope) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	if sc.CreatedAt == 0 {
		sc.CreatedAt = float64(time.Now().Unix())
	}
	wb := 0
	if sc.WritebackNfo {
		wb = 1
	}
	_, err := s.db.ExecContext(ctx, `
		INSERT OR REPLACE INTO library_scopes
		(scope_id, site_id, root_path, kind, scrape_provider, writeback_nfo, label, created_at)
		VALUES (?, ?, ?, ?, ?, ?, ?, ?)`,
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

func (s *Store) DeleteScope(ctx context.Context, scopeID string) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	_, err := s.db.ExecContext(ctx, "DELETE FROM library_scopes WHERE scope_id = ?", scopeID)
	return err
}

func (s *Store) UpsertEnrichment(ctx context.Context, row MediaEnrichment) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	if row.UpdatedAt == 0 {
		row.UpdatedAt = float64(time.Now().Unix())
	}
	if row.CastJSON == "" {
		row.CastJSON = "[]"
	}
	_, err := s.db.ExecContext(ctx, `
		INSERT OR REPLACE INTO media_enrichment
		(site_id, remote_path, kind, title, original_title, year, overview, rating,
		 tmdb_id, bangumi_id, season_num, episode_num, poster_url, backdrop_url, genres, cast_json, source, updated_at)
		VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
		row.SiteID, NormalizePath(row.RemotePath), row.Kind, row.Title, row.OriginalTitle, row.Year,
		row.Overview, row.Rating, row.TmdbID, row.BangumiID, row.SeasonNum, row.EpisodeNum,
		row.PosterURL, row.BackdropURL, row.Genres, row.CastJSON, row.Source, row.UpdatedAt)
	return err
}

func (s *Store) UpsertProgress(ctx context.Context, p PlaybackProgress) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	if p.UpdatedAt == 0 {
		p.UpdatedAt = float64(time.Now().Unix())
	}
	if p.BookmarksJSON == "" {
		p.BookmarksJSON = "[]"
	}
	_, err := s.db.ExecContext(ctx, `
		INSERT OR REPLACE INTO playback_progress
		(site_id, remote_path, kind, position_sec, duration_sec, cfi_or_page, bookmarks_json, subtitle_pref, audio_pref, updated_at)
		VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
		p.SiteID, NormalizePath(p.RemotePath), p.Kind, p.PositionSec, p.DurationSec,
		p.CfiOrPage, p.BookmarksJSON, p.SubtitlePref, p.AudioPref, p.UpdatedAt)
	return err
}

func (s *Store) GetProgress(ctx context.Context, siteID, remotePath string) (*PlaybackProgress, error) {
	s.mu.RLock()
	defer s.mu.RUnlock()
	var p PlaybackProgress
	err := s.db.QueryRowContext(ctx, `
		SELECT site_id, remote_path, kind, position_sec, duration_sec, cfi_or_page, bookmarks_json, subtitle_pref, audio_pref, updated_at
		FROM playback_progress WHERE site_id = ? AND remote_path = ?`,
		siteID, NormalizePath(remotePath)).Scan(
		&p.SiteID, &p.RemotePath, &p.Kind, &p.PositionSec, &p.DurationSec,
		&p.CfiOrPage, &p.BookmarksJSON, &p.SubtitlePref, &p.AudioPref, &p.UpdatedAt)
	if err == sql.ErrNoRows {
		return nil, nil
	}
	return &p, err
}

func (s *Store) UpsertHighlight(ctx context.Context, h BookHighlight) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	if h.CreatedAt == 0 {
		h.CreatedAt = float64(time.Now().Unix())
	}
	if h.Color == "" {
		h.Color = "yellow"
	}
	_, err := s.db.ExecContext(ctx, `
		INSERT OR REPLACE INTO book_highlights
		(id, site_id, remote_path, cfi, color, quote, note, chapter, created_at)
		VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)`,
		h.ID, h.SiteID, NormalizePath(h.RemotePath), h.CFI, h.Color, h.Quote, h.Note, h.Chapter, h.CreatedAt)
	return err
}

func (s *Store) ListHighlights(ctx context.Context, siteID, remotePath string) ([]BookHighlight, error) {
	s.mu.RLock()
	defer s.mu.RUnlock()
	rows, err := s.db.QueryContext(ctx, `
		SELECT id, site_id, remote_path, cfi, color, quote, note, chapter, created_at
		FROM book_highlights WHERE site_id = ? AND remote_path = ? ORDER BY created_at DESC`,
		siteID, NormalizePath(remotePath))
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []BookHighlight
	for rows.Next() {
		var h BookHighlight
		if err := rows.Scan(&h.ID, &h.SiteID, &h.RemotePath, &h.CFI, &h.Color, &h.Quote, &h.Note, &h.Chapter, &h.CreatedAt); err != nil {
			return nil, err
		}
		out = append(out, h)
	}
	return out, rows.Err()
}

func (s *Store) DeleteHighlight(ctx context.Context, id string) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	_, err := s.db.ExecContext(ctx, "DELETE FROM book_highlights WHERE id = ?", id)
	return err
}

func (s *Store) ListEnrichments(ctx context.Context, siteID string) (map[string]MediaEnrichment, error) {
	s.mu.RLock()
	defer s.mu.RUnlock()
	rows, err := s.db.QueryContext(ctx, `
		SELECT site_id, remote_path, kind, title, original_title, year, overview, rating,
		       tmdb_id, bangumi_id, season_num, episode_num, poster_url, backdrop_url, genres, cast_json, source, updated_at
		FROM media_enrichment WHERE site_id = ?`, siteID)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := map[string]MediaEnrichment{}
	for rows.Next() {
		var m MediaEnrichment
		if err := rows.Scan(&m.SiteID, &m.RemotePath, &m.Kind, &m.Title, &m.OriginalTitle, &m.Year,
			&m.Overview, &m.Rating, &m.TmdbID, &m.BangumiID, &m.SeasonNum, &m.EpisodeNum,
			&m.PosterURL, &m.BackdropURL, &m.Genres, &m.CastJSON, &m.Source, &m.UpdatedAt); err != nil {
			return nil, err
		}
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

func (s *Store) ListRecentProgress(ctx context.Context, siteID, kind string, limit int) ([]PlaybackProgress, error) {
	s.mu.RLock()
	defer s.mu.RUnlock()
	if limit <= 0 {
		limit = 100
	}
	rows, err := s.db.QueryContext(ctx, `
		SELECT site_id, remote_path, kind, position_sec, duration_sec, cfi_or_page, bookmarks_json, subtitle_pref, audio_pref, updated_at
		FROM playback_progress WHERE site_id = ? AND kind = ? ORDER BY updated_at DESC LIMIT ?`, siteID, kind, limit)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []PlaybackProgress
	for rows.Next() {
		var p PlaybackProgress
		if err := rows.Scan(&p.SiteID, &p.RemotePath, &p.Kind, &p.PositionSec, &p.DurationSec,
			&p.CfiOrPage, &p.BookmarksJSON, &p.SubtitlePref, &p.AudioPref, &p.UpdatedAt); err != nil {
			return nil, err
		}
		out = append(out, p)
	}
	return out, rows.Err()
}
