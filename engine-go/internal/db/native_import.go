package db

import (
	"context"
	"database/sql"
	"strings"
)

type sqlWriter interface {
	ExecContext(context.Context, string, ...any) (sql.Result, error)
}

// A host snapshot seeds missing records once. Later edits, including deletions,
// belong to the engine. No credentials or payloads are kept in the receipts.
func (s *Store) ImportNativeSnapshot(ctx context.Context, devices []NasDeviceRow, scopes []LibraryScope, settings *CinemaSettingsRow) error {
	if len(devices) == 0 && len(scopes) == 0 && settings == nil {
		return nil
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return err
	}
	defer tx.Rollback()
	seed := func(kind, id, exists string, args []any, write func() error) error {
		res, err := tx.ExecContext(ctx, "INSERT OR IGNORE INTO native_imports VALUES (?,?)", kind, id)
		if err != nil {
			return err
		}
		n, err := res.RowsAffected()
		if err != nil || n == 0 {
			return err
		}
		var found bool
		if err := tx.QueryRowContext(ctx, "SELECT EXISTS("+exists+")", args...).Scan(&found); err != nil || found {
			return err
		}
		return write()
	}
	for _, d := range devices {
		if strings.TrimSpace(d.DeviceID) == "" {
			continue
		}
		if err := seed("nas", d.DeviceID, "SELECT 1 FROM nas_devices WHERE device_id=?", []any{d.DeviceID},
			func() error { return writeUpsertNasDevice(ctx, tx, d) }); err != nil {
			return err
		}
	}
	for _, sc := range scopes {
		if sc.SiteID == "" || sc.ScopeID == "" || sc.RootPath == "" || sc.Kind == "" {
			continue
		}
		if err := seed("scope", sc.ScopeID,
			"SELECT 1 FROM library_scopes WHERE scope_id=? OR (site_id=? AND kind=? AND root_path=?)",
			[]any{sc.ScopeID, sc.SiteID, sc.Kind, NormalizePath(sc.RootPath)},
			func() error { return writeUpsertScope(ctx, tx, sc) }); err != nil {
			return err
		}
	}
	if settings != nil && (settings.TmdbAPIKey != "" || settings.TmdbAPIBase != "") {
		if err := seed("scraper", "global", "SELECT 1 FROM cinema_settings WHERE id=1", nil,
			func() error { return writeSaveCinemaSettings(ctx, tx, *settings) }); err != nil {
			return err
		}
	}
	return tx.Commit()
}
