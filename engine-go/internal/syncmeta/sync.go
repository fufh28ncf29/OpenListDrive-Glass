package syncmeta

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"strings"
	"time"

	"github.com/fufh28ncf29/OpenListDrive-Glass/engine-go/internal/db"
)

// Serverless cross-device metadata sync via cloud `/.glass/` directory.
// Design invariants:
// 1. Each device keeps its OWN local SQLite database (`glass-engine.db`); NEVER shares a writable SQLite file!
// 2. Append-only per-device JSONL delta logs (`/.glass/changes/<device_id>/<seq>.jsonl`) eliminate cloud write collisions.
// 3. Conflict resolution:
//    - Playback/reading progress: deterministic LWW by (updated_at, device_id)
//    - Book highlights / favorites / playlists: CRDT set-union with soft-delete tombstones
//    - Manual-locked cinema enrichments always win over automatic scrape updates
// 4. Existing sibling `.nfo`, `-poster.jpg`, `.lrc` in original folders are always preferred first.

const FormatVersion = 1

type ScopeToggles struct {
	MediaIndex           bool `json:"media_index"`
	PhotoIndex           bool `json:"photo_index"`
	Thumbnails           bool `json:"thumbnails"`
	PlaybackProgress     bool `json:"playback_progress"`
	MusicPlaylists       bool `json:"music_playlists"`
	Favorites            bool `json:"favorites"`
	BookProgressAndNotes bool `json:"book_progress_and_notes"`
}

type SyncConfig struct {
	IntervalSeconds int `json:"interval_seconds,omitempty"`
	SiteID string `json:"site_id,omitempty"`
	Enabled   bool         `json:"enabled"`
	DeviceID  string       `json:"device_id"`
	CloudRoot string       `json:"cloud_root"` // default "/.glass"
	Scopes    ScopeToggles `json:"scopes"`
}

type Manifest struct {
	FormatVersion int     `json:"format_version"`
	SchemaVersion int     `json:"schema_version"`
	UpdatedAt     float64 `json:"updated_at"`
}

type DeltaRecord struct {
	SourceSite string          `json:"source_site_id,omitempty"`
	Seq        int64           `json:"seq"`
	DeviceID   string          `json:"device_id"`
	EntityType string          `json:"entity_type"` // progress | highlight | enrichment | scope | favorite | playlist
	EntityKey  string          `json:"entity_key"`
	StableID   string          `json:"stable_id,omitempty"`
	Deleted    bool            `json:"deleted,omitempty"`
	UpdatedAt  float64         `json:"updated_at"`
	Data       json.RawMessage `json:"data"`
}

type PullReport struct {
	PeerDeviceID      string `json:"peer_device_id"`
	Applied           int    `json:"applied"`
	SkippedOlder      int    `json:"skipped_older"`
	SkippedScope      int    `json:"skipped_scope"`
	ConflictsResolved int    `json:"conflicts_resolved"`
	NewLastSeq        int64  `json:"new_last_seq"`
}

func DefaultConfig(deviceID string) SyncConfig {
	return SyncConfig{
		Enabled:   false,
		IntervalSeconds: 120,
		DeviceID:  deviceID,
		CloudRoot: "/.glass",
		Scopes: ScopeToggles{
			MediaIndex:           true,
			PhotoIndex:           true,
			Thumbnails:           true,
			PlaybackProgress:     true,
			MusicPlaylists:       true,
			Favorites:            true,
			BookProgressAndNotes: true,
		},
	}
}

func DeltaCloudPath(cloudRoot, deviceID string, endSeq int64) string {
	root := db.NormalizePath(cloudRoot)
	if root == "/" {
		root = "/.glass"
	}
	return fmt.Sprintf("%s/changes/%s/%012d.jsonl", root, sanitizeSegment(deviceID), endSeq)
}

func ThumbCloudPath(cloudRoot, stableID string) string {
	root := db.NormalizePath(cloudRoot)
	if root == "/" {
		root = "/.glass"
	}
	return fmt.Sprintf("%s/thumbs/%s.webp", root, sanitizeSegment(stableID))
}

func sanitizeSegment(s string) string {
	s = strings.TrimSpace(s)
	if s == "" {
		return "unknown"
	}
	var b strings.Builder
	for _, r := range s {
		if (r >= 'a' && r <= 'z') || (r >= 'A' && r <= 'Z') || (r >= '0' && r <= '9') || r == '-' || r == '_' {
			b.WriteRune(r)
		}
	}
	if b.Len() == 0 {
		return "device"
	}
	return b.String()
}

// Checkpoints belong to a destination. A scan for A must not acknowledge
// unsent changes for B or a different cloud folder on the same site.
func checkpoint(cfg SyncConfig, peer string) string {
	if cfg.SiteID == "" && (cfg.CloudRoot == "" || cfg.CloudRoot == "/.glass") {
		return peer
	}
	return fmt.Sprintf("scoped:%q:%q:%q", cfg.SiteID, db.NormalizePath(cfg.CloudRoot), peer)
}

func siteOf(data []byte) (string, error) {
	var owner struct {
		SiteID string `json:"site_id"`
	}
	err := json.Unmarshal(data, &owner)
	return owner.SiteID, err
}

// ExportDeltaJSONL serializes pending local outbox rows after `lastPushedSeq` into an append-only JSONL chunk.
func ExportDeltaJSONL(ctx context.Context, st *db.Store, cfg SyncConfig, lastPushedSeq int64, limit int) (jsonl []byte, newEndSeq int64, count int, err error) {
	rows, err := st.ReadSyncOutboxSince(ctx, lastPushedSeq, limit)
	if err != nil {
		return nil, lastPushedSeq, 0, err
	}
	var buf bytes.Buffer
	newEndSeq = lastPushedSeq
	for _, r := range rows {
		if cfg.SiteID != "" {
			owner, err := siteOf([]byte(r.Payload))
			if err != nil {
				return nil, lastPushedSeq, 0, err
			}
			if owner != cfg.SiteID {
				newEndSeq = r.Seq
				continue
			}
		}
		if !isEntityEnabled(r.EntityType, cfg.Scopes) {
			if r.Seq > newEndSeq {
				newEndSeq = r.Seq
			}
			continue
		}
		rec := DeltaRecord{
			SourceSite: cfg.SiteID,
			Seq:        r.Seq,
			DeviceID:   r.DeviceID,
			EntityType: r.EntityType,
			EntityKey:  r.EntityKey,
			Deleted:    r.Deleted,
			UpdatedAt:  r.UpdatedAt,
			Data:       json.RawMessage(r.Payload),
		}
		line, e := json.Marshal(rec)
		if e != nil {
			return nil, lastPushedSeq, 0, fmt.Errorf("encode outbox %d: %w", r.Seq, e)
		}
		buf.Write(line)
		buf.WriteByte('\n')
		count++
		if r.Seq > newEndSeq {
			newEndSeq = r.Seq
		}
	}
	return buf.Bytes(), newEndSeq, count, nil
}

// ApplyPeerDeltaJSONL merges a peer device's JSONL delta chunk into the local SQLite database
// using deterministic LWW & tombstone conflict resolution, supporting offline catch-up and retries.
func ApplyPeerDeltaJSONL(ctx context.Context, st *db.Store, cfg SyncConfig, peerDeviceID string, jsonl []byte) (PullReport, error) {
	lastSeq, err := st.GetPeerSeq(ctx, checkpoint(cfg, peerDeviceID))
	if err != nil {
		return PullReport{}, err
	}
	rep := PullReport{PeerDeviceID: peerDeviceID, NewLastSeq: lastSeq}

	sc := bufio.NewScanner(bytes.NewReader(jsonl))
	sc.Buffer(make([]byte, 0, 64*1024), 4*1024*1024)
	for sc.Scan() {
		line := strings.TrimSpace(sc.Text())
		if line == "" {
			continue
		}
		var rec DeltaRecord
		if err := json.Unmarshal([]byte(line), &rec); err != nil {
			return rep, fmt.Errorf("invalid peer delta: %w", err)
		}
		if rec.Seq <= 0 || len(rec.Data) == 0 || string(rec.Data) == "null" {
			return rep, fmt.Errorf("incomplete peer delta")
		}
		if rec.Seq <= rep.NewLastSeq {
			rep.SkippedOlder++
			continue
		}
		// New scoped files belong to the shared folder. The destination
		// installation can have a different local identifier for that folder.
		// Legacy files may mix sites, so only replay exact matches.
		if cfg.SiteID != "" {
			owner, err := siteOf(rec.Data)
			if err != nil {
				return rep, err
			}
			if rec.SourceSite != "" && rec.SourceSite != owner {
				return rep, fmt.Errorf("mismatched delta site at %d", rec.Seq)
			}
			if rec.SourceSite == "" && owner != cfg.SiteID {
				rep.SkippedScope++
				rep.NewLastSeq = rec.Seq
				continue
			}
		}
		if !isEntityEnabled(rec.EntityType, cfg.Scopes) {
			rep.SkippedScope++
			if rec.Seq > rep.NewLastSeq {
				rep.NewLastSeq = rec.Seq
			}
			continue
		}

		var applyErr error
		switch rec.EntityType {
		case "progress":
			var p db.PlaybackProgress
			if err := json.Unmarshal(rec.Data, &p); err != nil { return rep, err }
			if cfg.SiteID != "" {
				p.SiteID = cfg.SiteID
			}
			if p.UpdatedAt == 0 { p.UpdatedAt = rec.UpdatedAt }
			if p.DeviceID == "" { p.DeviceID = rec.DeviceID }
			ex, err := st.GetProgress(ctx, p.SiteID, p.RemotePath)
			if err != nil { return rep, err }
			if ex != nil {
				rep.ConflictsResolved++
				if ex.UpdatedAt > p.UpdatedAt || (ex.UpdatedAt == p.UpdatedAt && ex.DeviceID >= p.DeviceID) {
					rep.SkippedOlder++
					rep.NewLastSeq = rec.Seq
					continue
				}
			}
			applyErr = st.UpsertProgress(ctx, p)
		case "highlight":
			var h db.BookHighlight
			if err := json.Unmarshal(rec.Data, &h); err != nil { return rep, err }
			if cfg.SiteID != "" {
				h.SiteID = cfg.SiteID
			}
			h.Deleted = rec.Deleted || h.Deleted
			if h.UpdatedAt == 0 { h.UpdatedAt = rec.UpdatedAt }
			applyErr = st.UpsertHighlight(ctx, h)
		case "enrichment":
			var e db.MediaEnrichment
			if err := json.Unmarshal(rec.Data, &e); err != nil { return rep, err }
			if cfg.SiteID != "" {
				e.SiteID = cfg.SiteID
			}
			existing, err := st.ListEnrichments(ctx, e.SiteID)
			if err != nil { return rep, err }
			if ex, ok := existing[db.NormalizePath(e.RemotePath)]; ok {
				rep.ConflictsResolved++
				if (ex.ManualLocked && !e.ManualLocked) || (ex.ManualLocked == e.ManualLocked && ex.UpdatedAt > e.UpdatedAt) {
					rep.SkippedOlder++
					rep.NewLastSeq = rec.Seq
					continue
				}
			}
			applyErr = st.UpsertEnrichment(ctx, e)
		case "scope":
			var sc db.LibraryScope
			if err := json.Unmarshal(rec.Data, &sc); err != nil { return rep, err }
			if cfg.SiteID != "" {
				sc.SiteID = cfg.SiteID
			}
			if rec.Deleted {
				applyErr = st.DeletePeerScope(ctx, sc.ScopeID, sc.SiteID)
			} else {
				applyErr = st.UpsertScope(ctx, sc)
			}
		case "favorite":
			var fav db.FavoriteRow
			if err := json.Unmarshal(rec.Data, &fav); err != nil { return rep, err }
			if cfg.SiteID != "" {
				fav.SiteID = cfg.SiteID
			}
			if fav.SiteID == "" || fav.RemotePath == "" { return rep, fmt.Errorf("invalid favorite") }
			fav.Deleted = rec.Deleted || fav.Deleted
			if fav.UpdatedAt == 0 { fav.UpdatedAt = rec.UpdatedAt }
			applyErr = st.SetFavorite(ctx, fav)
		case "playlist":
			var pl db.PlaylistRow
			if err := json.Unmarshal(rec.Data, &pl); err != nil { return rep, err }
			if cfg.SiteID != "" {
				pl.SiteID = cfg.SiteID
			}
			if pl.PlaylistID == "" { return rep, fmt.Errorf("invalid playlist") }
			pl.Deleted = rec.Deleted || pl.Deleted
			if pl.UpdatedAt == 0 { pl.UpdatedAt = rec.UpdatedAt }
			applyErr = st.UpsertPlaylist(ctx, pl)
		default:
			return rep, fmt.Errorf("unsupported sync entity %q", rec.EntityType)
		}
		if applyErr != nil {
			return rep, fmt.Errorf("apply %s at %d: %w", rec.EntityType, rec.Seq, applyErr)
		}
		rep.Applied++

		if rec.Seq > rep.NewLastSeq {
			rep.NewLastSeq = rec.Seq
		}
	}

	if err := sc.Err(); err != nil {
		return rep, err
	}
	if rep.NewLastSeq > lastSeq {
		return rep, st.SetPeerSeq(ctx, checkpoint(cfg, peerDeviceID), rep.NewLastSeq)
	}
	return rep, nil
}

func isEntityEnabled(entityType string, s ScopeToggles) bool {
	switch entityType {
	case "progress":
		return s.PlaybackProgress || s.BookProgressAndNotes
	case "highlight":
		return s.BookProgressAndNotes
	case "enrichment", "scope":
		return s.MediaIndex
	case "favorite":
		return s.Favorites
	case "playlist":
		return s.MusicPlaylists
	default:
		return true
	}
}

func BuildManifest() Manifest {
	return Manifest{
		FormatVersion: FormatVersion,
		SchemaVersion: db.CurrentSchemaVersion,
		UpdatedAt:     float64(time.Now().Unix()),
	}
}
