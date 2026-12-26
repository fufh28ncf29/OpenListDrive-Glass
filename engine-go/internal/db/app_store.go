package db

import (
	"context"
	"database/sql"
	"strings"
	"time"
)

type NasDeviceRow struct {
	DeviceID          string  `json:"device_id"`
	Name              string  `json:"name"`
	LinkedSiteID      string  `json:"linked_site_id,omitempty"`
	DsmLanURL         string  `json:"dsm_lan_url,omitempty"`
	DsmTailscaleURL   string  `json:"dsm_tailscale_url,omitempty"`
	DsmQuickConnectID string  `json:"dsm_quickconnect_id,omitempty"`
	DsmUsername       string  `json:"dsm_username,omitempty"`
	DsmPassword       string  `json:"dsm_password,omitempty"`
	QbLanURL          string  `json:"qb_lan_url,omitempty"`
	QbTailscaleURL    string  `json:"qb_tailscale_url,omitempty"`
	QbUsername        string  `json:"qb_username,omitempty"`
	QbPassword        string  `json:"qb_password,omitempty"`
	Aria2URL          string  `json:"aria2_url,omitempty"`
	Aria2Secret       string  `json:"aria2_secret,omitempty"`
	UpdatedAt         float64 `json:"updated_at,omitempty"`
}

func (s *Store) ListNasDevices(ctx context.Context) ([]NasDeviceRow, error) {
	s.mu.RLock()
	defer s.mu.RUnlock()

	rows, err := s.db.QueryContext(ctx, `
		SELECT device_id, name, linked_site_id, dsm_lan_url, dsm_tailscale_url, dsm_quickconnect_id,
		       dsm_username, dsm_password, qb_lan_url, qb_tailscale_url, qb_username, qb_password,
		       aria2_url, aria2_secret, updated_at
		FROM nas_devices
		ORDER BY updated_at DESC, name COLLATE NOCASE ASC
	`)
	if err != nil {
		return nil, err
	}
	defer rows.Close()

	var out []NasDeviceRow
	for rows.Next() {
		var r NasDeviceRow
		if err := rows.Scan(
			&r.DeviceID, &r.Name, &r.LinkedSiteID, &r.DsmLanURL, &r.DsmTailscaleURL, &r.DsmQuickConnectID,
			&r.DsmUsername, &r.DsmPassword, &r.QbLanURL, &r.QbTailscaleURL, &r.QbUsername, &r.QbPassword,
			&r.Aria2URL, &r.Aria2Secret, &r.UpdatedAt,
		); err != nil {
			return nil, err
		}
		out = append(out, r)
	}
	if out == nil {
		out = []NasDeviceRow{}
	}
	return out, rows.Err()
}

func (s *Store) GetNasDevice(ctx context.Context, deviceID string) (*NasDeviceRow, error) {
	s.mu.RLock()
	defer s.mu.RUnlock()

	var r NasDeviceRow
	err := s.db.QueryRowContext(ctx, `
		SELECT device_id, name, linked_site_id, dsm_lan_url, dsm_tailscale_url, dsm_quickconnect_id,
		       dsm_username, dsm_password, qb_lan_url, qb_tailscale_url, qb_username, qb_password,
		       aria2_url, aria2_secret, updated_at
		FROM nas_devices WHERE device_id = ?
	`, strings.TrimSpace(deviceID)).Scan(
		&r.DeviceID, &r.Name, &r.LinkedSiteID, &r.DsmLanURL, &r.DsmTailscaleURL, &r.DsmQuickConnectID,
		&r.DsmUsername, &r.DsmPassword, &r.QbLanURL, &r.QbTailscaleURL, &r.QbUsername, &r.QbPassword,
		&r.Aria2URL, &r.Aria2Secret, &r.UpdatedAt,
	)
	if err != nil {
		return nil, err
	}
	return &r, nil
}

func (s *Store) UpsertNasDevice(ctx context.Context, d NasDeviceRow) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	return writeUpsertNasDevice(ctx, s.db, d)
}

func writeUpsertNasDevice(ctx context.Context, dst sqlWriter, d NasDeviceRow) error {

	if strings.TrimSpace(d.DeviceID) == "" {
		d.DeviceID = "nas-default"
	}
	if strings.TrimSpace(d.Name) == "" {
		d.Name = "家庭群晖 NAS"
	}
	if d.UpdatedAt <= 0 {
		d.UpdatedAt = float64(time.Now().Unix())
	}
	_, err := dst.ExecContext(ctx, `
		INSERT INTO nas_devices(
			device_id, name, linked_site_id, dsm_lan_url, dsm_tailscale_url, dsm_quickconnect_id,
			dsm_username, dsm_password, qb_lan_url, qb_tailscale_url, qb_username, qb_password,
			aria2_url, aria2_secret, updated_at
		) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
		ON CONFLICT(device_id) DO UPDATE SET
			name=excluded.name,
			linked_site_id=excluded.linked_site_id,
			dsm_lan_url=excluded.dsm_lan_url,
			dsm_tailscale_url=excluded.dsm_tailscale_url,
			dsm_quickconnect_id=excluded.dsm_quickconnect_id,
			dsm_username=excluded.dsm_username,
			dsm_password=CASE WHEN excluded.dsm_password = '' THEN nas_devices.dsm_password ELSE excluded.dsm_password END,
			qb_lan_url=excluded.qb_lan_url,
			qb_tailscale_url=excluded.qb_tailscale_url,
			qb_username=excluded.qb_username,
			qb_password=CASE WHEN excluded.qb_password = '' THEN nas_devices.qb_password ELSE excluded.qb_password END,
			aria2_url=excluded.aria2_url,
			aria2_secret=CASE WHEN excluded.aria2_secret = '' THEN nas_devices.aria2_secret ELSE excluded.aria2_secret END,
			updated_at=excluded.updated_at
	`, d.DeviceID, d.Name, d.LinkedSiteID, d.DsmLanURL, d.DsmTailscaleURL, d.DsmQuickConnectID,
		d.DsmUsername, d.DsmPassword, d.QbLanURL, d.QbTailscaleURL, d.QbUsername, d.QbPassword,
		d.Aria2URL, d.Aria2Secret, d.UpdatedAt)
	return err
}

func (s *Store) DeleteNasDevice(ctx context.Context, deviceID string) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	_, err := s.db.ExecContext(ctx, `DELETE FROM nas_devices WHERE device_id = ?`, strings.TrimSpace(deviceID))
	return err
}

func (s *Store) GetAppPrefs(ctx context.Context) (map[string]string, error) {
	s.mu.RLock()
	defer s.mu.RUnlock()

	rows, err := s.db.QueryContext(ctx, `SELECT pref_key, pref_value FROM app_preferences`)
	if err != nil {
		return nil, err
	}
	defer rows.Close()

	out := map[string]string{}
	for rows.Next() {
		var k, v string
		if err := rows.Scan(&k, &v); err != nil {
			return nil, err
		}
		out[k] = v
	}
	return out, rows.Err()
}

func (s *Store) SetAppPrefsBulk(ctx context.Context, prefs map[string]string) error {
	if len(prefs) == 0 {
		return nil
	}
	s.mu.Lock()
	defer s.mu.Unlock()

	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return err
	}
	now := float64(time.Now().Unix())
	stmt, err := tx.PrepareContext(ctx, `
		INSERT INTO app_preferences(pref_key, pref_value, updated_at) VALUES (?, ?, ?)
		ON CONFLICT(pref_key) DO UPDATE SET pref_value=excluded.pref_value, updated_at=excluded.updated_at
	`)
	if err != nil {
		_ = tx.Rollback()
		return err
	}
	defer stmt.Close()
	for k, v := range prefs {
		k = strings.TrimSpace(k)
		if k == "" {
			continue
		}
		if _, err := stmt.ExecContext(ctx, k, v, now); err != nil {
			_ = tx.Rollback()
			return err
		}
	}
	return tx.Commit()
}

func (s *Store) SearchIndexedFiles(ctx context.Context, siteID, query string, limit int) ([]IndexedFile, error) {
	s.mu.RLock()
	defer s.mu.RUnlock()

	q := strings.TrimSpace(query)
	if q == "" {
		return []IndexedFile{}, nil
	}
	if limit <= 0 || limit > 300 {
		limit = 120
	}
	escaped := strings.NewReplacer(`\`, `\\`, `%`, `\%`, `_`, `\_`).Replace(q)
	pattern := "%" + escaped + "%"

	var (
		rows *sql.Rows
		err  error
	)
	if strings.TrimSpace(siteID) != "" {
		rows, err = s.db.QueryContext(ctx, `
			SELECT site_id, dir_path, remote_path, name, is_dir, size, COALESCE(modified,0), sign, thumb, file_type, COALESCE(provider,''), can_write, COALESCE(stable_id,'')
			FROM dir_index_entries
			WHERE site_id = ? AND name LIKE ? ESCAPE '\'
			ORDER BY is_dir DESC, name COLLATE NOCASE ASC
			LIMIT ?
		`, siteID, pattern, limit)
	} else {
		rows, err = s.db.QueryContext(ctx, `
			SELECT site_id, dir_path, remote_path, name, is_dir, size, COALESCE(modified,0), sign, thumb, file_type, COALESCE(provider,''), can_write, COALESCE(stable_id,'')
			FROM dir_index_entries
			WHERE name LIKE ? ESCAPE '\'
			ORDER BY is_dir DESC, name COLLATE NOCASE ASC
			LIMIT ?
		`, pattern, limit)
	}
	if err != nil {
		return nil, err
	}
	defer rows.Close()

	var out []IndexedFile
	for rows.Next() {
		var f IndexedFile
		var isDir, canWrite int
		if err := rows.Scan(&f.SiteID, &f.DirPath, &f.RemotePath, &f.Name, &isDir, &f.Size, &f.Modified, &f.Sign, &f.Thumb, &f.FileType, &f.Provider, &canWrite, &f.StableID); err != nil {
			return nil, err
		}
		f.IsDir = isDir != 0
		f.CanWrite = canWrite != 0
		out = append(out, f)
	}
	if out == nil {
		out = []IndexedFile{}
	}
	return out, rows.Err()
}
