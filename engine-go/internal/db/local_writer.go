package db

import (
	"context"
	"database/sql"
	"encoding/json"
	"time"
)

// LocalWriter is for user edits. Peer replay, bootstrap and config restore use
// Store directly so that applying a change cannot publish it again.
type LocalWriter struct {
	store  *Store
	device string
}

func (s *Store) Local(device string) LocalWriter {
	return LocalWriter{store: s, device: device}
}

type localTx struct {
	*sql.Tx
	changed bool
}

// All mutation helpers below issue one statement. A losing timestamp comparison
// is a no-op and must not be advertised as a new local change.
func (tx *localTx) ExecContext(ctx context.Context, query string, args ...any) (sql.Result, error) {
	result, err := tx.Tx.ExecContext(ctx, query, args...)
	if err != nil {
		return nil, err
	}
	n, err := result.RowsAffected()
	tx.changed = n > 0
	return result, err
}

func (w LocalWriter) commit(ctx context.Context, change SyncOutboxRow, payload any, write func(*localTx) error) error {
	w.store.mu.Lock()
	defer w.store.mu.Unlock()
	tx, err := w.store.db.BeginTx(ctx, nil)
	if err != nil {
		return err
	}
	defer tx.Rollback()
	dst := &localTx{Tx: tx}
	if err := write(dst); err != nil {
		return err
	}
	if dst.changed {
		raw, err := json.Marshal(payload)
		if err != nil {
			return err
		}
		change.DeviceID = w.device
		change.Payload = string(raw)
		if _, err := writeAppendSyncOutbox(ctx, tx, change); err != nil {
			return err
		}
	}
	return tx.Commit()
}

func (w LocalWriter) UpsertScope(ctx context.Context, sc LibraryScope) error {
	if sc.CreatedAt == 0 {
		sc.CreatedAt = float64(time.Now().Unix())
	}
	change := SyncOutboxRow{
		EntityType: "scope", EntityKey: sc.ScopeID,
		UpdatedAt: sc.CreatedAt,
	}
	return w.commit(ctx, change, sc, func(tx *localTx) error {
		return writeUpsertScope(ctx, tx, sc)
	})
}

func (w LocalWriter) UpsertProgress(ctx context.Context, p PlaybackProgress) error {
	if p.UpdatedAt == 0 {
		p.UpdatedAt = float64(time.Now().Unix())
	}
	if p.DeviceID == "" {
		p.DeviceID = w.device
	}
	change := SyncOutboxRow{
		EntityType: "progress", EntityKey: p.SiteID + "|" + NormalizePath(p.RemotePath),
		UpdatedAt: p.UpdatedAt,
	}
	return w.commit(ctx, change, p, func(tx *localTx) error {
		return writeUpsertProgress(ctx, tx, p)
	})
}

func (w LocalWriter) UpsertHighlight(ctx context.Context, h BookHighlight) error {
	if h.UpdatedAt == 0 {
		h.UpdatedAt = float64(time.Now().Unix())
	}
	change := SyncOutboxRow{
		EntityType: "highlight", EntityKey: h.ID,
		Deleted: h.Deleted, UpdatedAt: h.UpdatedAt,
	}
	return w.commit(ctx, change, h, func(tx *localTx) error {
		return writeUpsertHighlight(ctx, tx, h)
	})
}

func (w LocalWriter) SetFavorite(ctx context.Context, fav FavoriteRow) error {
	if fav.UpdatedAt == 0 {
		fav.UpdatedAt = float64(time.Now().Unix())
	}
	change := SyncOutboxRow{
		EntityType: "favorite", EntityKey: fav.SiteID + "|" + NormalizePath(fav.RemotePath),
		Deleted: fav.Deleted, UpdatedAt: fav.UpdatedAt,
	}
	return w.commit(ctx, change, fav, func(tx *localTx) error {
		return writeSetFavorite(ctx, tx, fav)
	})
}

func (w LocalWriter) UpsertPlaylist(ctx context.Context, pl PlaylistRow) error {
	if pl.UpdatedAt == 0 {
		pl.UpdatedAt = float64(time.Now().Unix())
	}
	change := SyncOutboxRow{
		EntityType: "playlist", EntityKey: pl.PlaylistID,
		Deleted: pl.Deleted, UpdatedAt: pl.UpdatedAt,
	}
	return w.commit(ctx, change, pl, func(tx *localTx) error {
		return writeUpsertPlaylist(ctx, tx, pl)
	})
}

func (w LocalWriter) UpsertEnrichment(ctx context.Context, row MediaEnrichment) error {
	if row.UpdatedAt == 0 {
		row.UpdatedAt = float64(time.Now().Unix())
	}
	change := SyncOutboxRow{
		EntityType: "enrichment", EntityKey: row.SiteID + "|" + NormalizePath(row.RemotePath),
		UpdatedAt: row.UpdatedAt,
	}
	return w.commit(ctx, change, row, func(tx *localTx) error {
		return writeUpsertEnrichment(ctx, tx, row)
	})
}

func (w LocalWriter) DeleteScope(ctx context.Context, id string) error {
	payload := LibraryScope{ScopeID: id}
	change := SyncOutboxRow{EntityType: "scope", EntityKey: id, Deleted: true}
	return w.commit(ctx, change, &payload, func(tx *localTx) error {
		err := tx.QueryRowContext(ctx, "SELECT site_id FROM library_scopes WHERE scope_id=?", id).Scan(&payload.SiteID)
		if err == sql.ErrNoRows {
			return nil
		}
		if err != nil {
			return err
		}
		return writeDeleteScope(ctx, tx, id)
	})
}

func (w LocalWriter) DeleteHighlight(ctx context.Context, id string) error {
	payload := BookHighlight{ID: id, Deleted: true}
	change := SyncOutboxRow{EntityType: "highlight", EntityKey: id, Deleted: true}
	return w.commit(ctx, change, &payload, func(tx *localTx) error {
		err := tx.QueryRowContext(ctx, "SELECT site_id FROM book_highlights WHERE id=?", id).Scan(&payload.SiteID)
		if err == sql.ErrNoRows {
			return nil
		}
		if err != nil {
			return err
		}
		return writeDeleteHighlight(ctx, tx, id)
	})
}

func (w LocalWriter) DeletePlaylist(ctx context.Context, id string) error {
	payload := PlaylistRow{PlaylistID: id, Deleted: true}
	change := SyncOutboxRow{EntityType: "playlist", EntityKey: id, Deleted: true}
	return w.commit(ctx, change, &payload, func(tx *localTx) error {
		err := tx.QueryRowContext(ctx, "SELECT site_id FROM music_playlists WHERE playlist_id=?", id).Scan(&payload.SiteID)
		if err == sql.ErrNoRows {
			return nil
		}
		if err != nil {
			return err
		}
		return writeDeletePlaylist(ctx, tx, id)
	})
}
