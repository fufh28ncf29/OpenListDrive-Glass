package db

import (
	"context"
	"database/sql"
	"strings"
	"time"
)

type CinemaSeriesMeta struct {
	SiteID        string   `json:"site_id"`
	SeriesKey     string   `json:"series_key"`
	Kind          string   `json:"kind"` // movie | tv | anime | video_personal
	Title         string   `json:"title"`
	OriginalTitle string   `json:"original_title"`
	Tagline       string   `json:"tagline"`
	Year          *int     `json:"year,omitempty"`
	Overview      string   `json:"overview"`
	Rating        *float64 `json:"rating,omitempty"`
	RuntimeMin    int      `json:"runtime_min"`
	TmdbID        *int     `json:"tmdb_id,omitempty"`
	BangumiID     *int     `json:"bangumi_id,omitempty"`
	PosterURL     string   `json:"poster_url"`
	BackdropURL   string   `json:"backdrop_url"`
	LogoURL       string   `json:"logo_url"`
	Genres        string   `json:"genres"`
	CastJSON      string   `json:"cast_json"`
	SeasonsCount  int      `json:"seasons_count"`
	Source        string   `json:"source"`
	ManualLocked  bool     `json:"manual_locked"`
	UpdatedAt     float64  `json:"updated_at"`
}

type CinemaEpisodeMeta struct {
	SeriesKey  string   `json:"series_key"`
	SeasonNum  int      `json:"season_num"`
	EpisodeNum int      `json:"episode_num"`
	Title      string   `json:"title"`
	Overview   string   `json:"overview"`
	StillURL   string   `json:"still_url"`
	AirDate    string   `json:"air_date"`
	RuntimeMin int      `json:"runtime_min"`
	Rating     *float64 `json:"rating,omitempty"`
	UpdatedAt  float64  `json:"updated_at"`
}

type CinemaSettingsRow struct {
	TmdbAPIKey       string  `json:"tmdb_api_key"`
	TmdbAPIBase      string  `json:"tmdb_api_base"`
	TmdbImageBase    string  `json:"tmdb_image_base"`
	BangumiAPIBase   string  `json:"bangumi_api_base"`
	DefaultWriteback bool    `json:"default_writeback"`
	UpdatedAt        float64 `json:"updated_at"`
}

func (s *Store) GetCinemaSettings(ctx context.Context) (CinemaSettingsRow, error) {
	s.mu.RLock()
	defer s.mu.RUnlock()
	def := CinemaSettingsRow{
		TmdbAPIBase:      "https://api.themoviedb.org/3",
		TmdbImageBase:    "https://image.tmdb.org/t/p/w500",
		BangumiAPIBase:   "https://api.bgm.tv",
		DefaultWriteback: true,
	}
	var wb int
	err := s.db.QueryRowContext(ctx, `
		SELECT tmdb_api_key, tmdb_api_base, tmdb_image_base, bangumi_api_base, default_writeback, updated_at
		FROM cinema_settings WHERE id = 1`).Scan(
		&def.TmdbAPIKey, &def.TmdbAPIBase, &def.TmdbImageBase, &def.BangumiAPIBase, &wb, &def.UpdatedAt,
	)
	if err == sql.ErrNoRows {
		return def, nil
	}
	if err != nil {
		return def, err
	}
	def.DefaultWriteback = wb != 0
	if strings.TrimSpace(def.TmdbAPIBase) == "" {
		def.TmdbAPIBase = "https://api.themoviedb.org/3"
	}
	if strings.TrimSpace(def.TmdbImageBase) == "" {
		def.TmdbImageBase = "https://image.tmdb.org/t/p/w500"
	}
	if strings.TrimSpace(def.BangumiAPIBase) == "" {
		def.BangumiAPIBase = "https://api.bgm.tv"
	}
	return def, nil
}

func (s *Store) SaveCinemaSettings(ctx context.Context, cfg CinemaSettingsRow) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	return writeSaveCinemaSettings(ctx, s.db, cfg)
}

func writeSaveCinemaSettings(ctx context.Context, dst sqlWriter, cfg CinemaSettingsRow) error {
	if strings.TrimSpace(cfg.TmdbAPIBase) == "" {
		cfg.TmdbAPIBase = "https://api.themoviedb.org/3"
	}
	if strings.TrimSpace(cfg.TmdbImageBase) == "" {
		cfg.TmdbImageBase = "https://image.tmdb.org/t/p/w500"
	}
	if strings.TrimSpace(cfg.BangumiAPIBase) == "" {
		cfg.BangumiAPIBase = "https://api.bgm.tv"
	}
	wb := 0
	if cfg.DefaultWriteback {
		wb = 1
	}
	_, err := dst.ExecContext(ctx, `
		INSERT OR REPLACE INTO cinema_settings
		(id, tmdb_api_key, tmdb_api_base, tmdb_image_base, bangumi_api_base, default_writeback, updated_at)
		VALUES (1, ?, ?, ?, ?, ?, ?)`,
		strings.TrimSpace(cfg.TmdbAPIKey),
		strings.TrimRight(strings.TrimSpace(cfg.TmdbAPIBase), "/"),
		strings.TrimRight(strings.TrimSpace(cfg.TmdbImageBase), "/"),
		strings.TrimRight(strings.TrimSpace(cfg.BangumiAPIBase), "/"),
		wb, float64(time.Now().Unix()),
	)
	return err
}

func (s *Store) UpsertSeriesMeta(ctx context.Context, row CinemaSeriesMeta) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	if row.UpdatedAt == 0 {
		row.UpdatedAt = float64(time.Now().Unix())
	}
	if strings.TrimSpace(row.CastJSON) == "" {
		row.CastJSON = "[]"
	}
	locked := 0
	if row.ManualLocked {
		locked = 1
	}
	_, err := s.db.ExecContext(ctx, `
		INSERT OR REPLACE INTO cinema_series_meta
		(site_id, series_key, kind, title, original_title, tagline, year, overview, rating, runtime_min,
		 tmdb_id, bangumi_id, poster_url, backdrop_url, logo_url, genres, cast_json, seasons_count,
		 source, manual_locked, updated_at)
		VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
		row.SiteID, row.SeriesKey, row.Kind, row.Title, row.OriginalTitle, row.Tagline,
		row.Year, row.Overview, row.Rating, row.RuntimeMin, row.TmdbID, row.BangumiID,
		row.PosterURL, row.BackdropURL, row.LogoURL, row.Genres, row.CastJSON, row.SeasonsCount,
		row.Source, locked, row.UpdatedAt,
	)
	return err
}

func (s *Store) ListSeriesMeta(ctx context.Context, siteID string) (map[string]CinemaSeriesMeta, error) {
	s.mu.RLock()
	defer s.mu.RUnlock()
	rows, err := s.db.QueryContext(ctx, `
		SELECT site_id, series_key, kind, title, original_title, tagline, year, overview, rating, runtime_min,
		       tmdb_id, bangumi_id, poster_url, backdrop_url, logo_url, genres, cast_json, seasons_count,
		       source, manual_locked, updated_at
		FROM cinema_series_meta WHERE site_id = ?`, siteID)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := map[string]CinemaSeriesMeta{}
	for rows.Next() {
		var m CinemaSeriesMeta
		var locked int
		if err := rows.Scan(
			&m.SiteID, &m.SeriesKey, &m.Kind, &m.Title, &m.OriginalTitle, &m.Tagline,
			&m.Year, &m.Overview, &m.Rating, &m.RuntimeMin, &m.TmdbID, &m.BangumiID,
			&m.PosterURL, &m.BackdropURL, &m.LogoURL, &m.Genres, &m.CastJSON, &m.SeasonsCount,
			&m.Source, &locked, &m.UpdatedAt,
		); err != nil {
			return nil, err
		}
		m.ManualLocked = locked != 0
		out[m.SeriesKey] = m
	}
	return out, rows.Err()
}

func (s *Store) UpsertEpisodeMeta(ctx context.Context, ep CinemaEpisodeMeta) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	if ep.UpdatedAt == 0 {
		ep.UpdatedAt = float64(time.Now().Unix())
	}
	_, err := s.db.ExecContext(ctx, `
		INSERT OR REPLACE INTO cinema_episodes_meta
		(series_key, season_num, episode_num, title, overview, still_url, air_date, runtime_min, rating, updated_at)
		VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
		ep.SeriesKey, ep.SeasonNum, ep.EpisodeNum, ep.Title, ep.Overview,
		ep.StillURL, ep.AirDate, ep.RuntimeMin, ep.Rating, ep.UpdatedAt,
	)
	return err
}

func (s *Store) ListEpisodesMeta(ctx context.Context, seriesKey string) ([]CinemaEpisodeMeta, error) {
	s.mu.RLock()
	defer s.mu.RUnlock()
	rows, err := s.db.QueryContext(ctx, `
		SELECT series_key, season_num, episode_num, title, overview, still_url, air_date, runtime_min, rating, updated_at
		FROM cinema_episodes_meta WHERE series_key = ? ORDER BY season_num ASC, episode_num ASC`, seriesKey)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []CinemaEpisodeMeta
	for rows.Next() {
		var ep CinemaEpisodeMeta
		if err := rows.Scan(&ep.SeriesKey, &ep.SeasonNum, &ep.EpisodeNum, &ep.Title, &ep.Overview,
			&ep.StillURL, &ep.AirDate, &ep.RuntimeMin, &ep.Rating, &ep.UpdatedAt); err != nil {
			return nil, err
		}
		out = append(out, ep)
	}
	return out, rows.Err()
}

func (s *Store) SetWatched(ctx context.Context, siteID, remotePath string, watched bool) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	w := 0
	if watched {
		w = 1
	}
	_, err := s.db.ExecContext(ctx, `
		INSERT OR REPLACE INTO cinema_watched(site_id, remote_path, watched, updated_at)
		VALUES (?, ?, ?, ?)`, siteID, NormalizePath(remotePath), w, float64(time.Now().Unix()))
	return err
}

func (s *Store) ListWatched(ctx context.Context, siteID string) (map[string]bool, error) {
	s.mu.RLock()
	defer s.mu.RUnlock()
	rows, err := s.db.QueryContext(ctx, `SELECT remote_path, watched FROM cinema_watched WHERE site_id = ?`, siteID)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := map[string]bool{}
	for rows.Next() {
		var rp string
		var w int
		if err := rows.Scan(&rp, &w); err != nil {
			return nil, err
		}
		out[rp] = w != 0
	}
	return out, rows.Err()
}

// QueryAllNonDirFilesUnderPrefix returns all files (videos + sidecar posters/thumbs/NFO) under a scope prefix.
func (s *Store) QueryAllNonDirFilesUnderPrefix(ctx context.Context, siteID, prefix string) ([]IndexedFile, error) {
	s.mu.RLock()
	defer s.mu.RUnlock()
	norm := NormalizePath(prefix)
	var rows *sql.Rows
	var err error
	if norm == "/" {
		rows, err = s.db.QueryContext(ctx, `
			SELECT site_id, dir_path, remote_path, name, is_dir, size, COALESCE(modified,0),
			       sign, thumb, file_type, COALESCE(provider,''), can_write, COALESCE(stable_id,'')
			FROM dir_index_entries WHERE site_id = ? AND is_dir = 0 ORDER BY remote_path ASC`, siteID)
	} else {
		rows, err = s.db.QueryContext(ctx, `
			SELECT site_id, dir_path, remote_path, name, is_dir, size, COALESCE(modified,0),
			       sign, thumb, file_type, COALESCE(provider,''), can_write, COALESCE(stable_id,'')
			FROM dir_index_entries WHERE site_id = ? AND is_dir = 0 AND (remote_path = ? OR remote_path LIKE ?)
			ORDER BY remote_path ASC`, siteID, norm, norm+"/%")
	}
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []IndexedFile
	for rows.Next() {
		var f IndexedFile
		var isDir, cw int
		if err := rows.Scan(&f.SiteID, &f.DirPath, &f.RemotePath, &f.Name, &isDir, &f.Size,
			&f.Modified, &f.Sign, &f.Thumb, &f.FileType, &f.Provider, &cw, &f.StableID); err != nil {
			return nil, err
		}
		f.IsDir = isDir != 0
		f.CanWrite = cw != 0
		out = append(out, f)
	}
	return out, rows.Err()
}
