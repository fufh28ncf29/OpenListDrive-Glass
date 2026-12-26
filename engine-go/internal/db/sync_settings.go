package db

import (
	"context"
	"database/sql"
	"time"
)

// Sync settings are local preferences. Never persist the live session or token.
func (s *Store) ReadSyncSettings(ctx context.Context) (enabled bool, device, root, scopes string, err error) {
	s.mu.RLock()
	defer s.mu.RUnlock()
	err = s.db.QueryRowContext(ctx, "SELECT enabled,device_id,cloud_root,scopes_json FROM sync_config WHERE id=1").Scan(&enabled, &device, &root, &scopes)
	if err == sql.ErrNoRows { err = nil }
	return
}

func (s *Store) SaveSyncSettings(ctx context.Context, enabled bool, device, root, scopes string) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	_, err := s.db.ExecContext(ctx, `
		INSERT INTO sync_config(id, enabled, device_id, cloud_root, scopes_json, updated_at)
		VALUES(1,?,?,?,?,?) ON CONFLICT(id) DO UPDATE SET
		enabled=excluded.enabled, device_id=excluded.device_id, cloud_root=excluded.cloud_root,
		scopes_json=excluded.scopes_json, updated_at=excluded.updated_at`,
		enabled, device, root, scopes, time.Now().Unix())
	return err
}
