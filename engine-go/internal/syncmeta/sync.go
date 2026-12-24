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

// ExportDeltaJSONL serializes pending local outbox rows after `lastPushedSeq` into an append-only JSONL chunk.
func ExportDeltaJSONL(ctx context.Context, st *db.Store, cfg SyncConfig, lastPushedSeq int64, limit int) (jsonl []byte, newEndSeq int64, count int, err error) {
	rows, err := st.ReadSyncOutboxSince(ctx, lastPushedSeq, limit)
	if err != nil {
		return nil, lastPushedSeq, 0, err
	}
	var buf bytes.Buffer
	newEndSeq = lastPushedSeq
	for _, r := range rows {
		if !isEntityEnabled(r.EntityType, cfg.Scopes) {
			if r.Seq > newEndSeq {
				newEndSeq = r.Seq
			}
			continue
		}
		rec := DeltaRecord{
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
			continue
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
	lastSeq, err := st.GetPeerSeq(ctx, peerDeviceID)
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
			continue
		}
		if rec.Seq <= lastSeq {
			rep.SkippedOlder++
			continue
		}
		if !isEntityEnabled(rec.EntityType, cfg.Scopes) {
			rep.SkippedScope++
			if rec.Seq > rep.NewLastSeq {
				rep.NewLastSeq = rec.Seq
			}
			continue
		}

		switch rec.EntityType {
		case "progress":
			var incoming db.PlaybackProgress
			if err := json.Unmarshal(rec.Data, &incoming); err == nil {
				existing, _ := st.GetProgress(ctx, incoming.SiteID, incoming.RemotePath)
				if existing != nil {
					if existing.UpdatedAt > incoming.UpdatedAt || (existing.UpdatedAt == incoming.UpdatedAt && existing.DeviceID >= incoming.DeviceID) {
						rep.SkippedOlder++
						rep.ConflictsResolved++
						break
					}
					rep.ConflictsResolved++
				}
				if err := st.UpsertProgress(ctx, incoming); err == nil {
					rep.Applied++
				}
			}
		case "highlight":
			var incoming db.BookHighlight
			if err := json.Unmarshal(rec.Data, &incoming); err == nil {
				incoming.Deleted = rec.Deleted || incoming.Deleted
				if err := st.UpsertHighlight(ctx, incoming); err == nil {
					rep.Applied++
				}
			}
		case "enrichment":
			var incoming db.MediaEnrichment
			if err := json.Unmarshal(rec.Data, &incoming); err == nil {
				existingMap, _ := st.ListEnrichments(ctx, incoming.SiteID)
				if ex, ok := existingMap[db.NormalizePath(incoming.RemotePath)]; ok {
					// Manual user-corrected matches ALWAYS win over automated scrapes!
					if ex.ManualLocked && !incoming.ManualLocked {
						rep.SkippedOlder++
						rep.ConflictsResolved++
						break
					}
					if ex.UpdatedAt > incoming.UpdatedAt {
						rep.SkippedOlder++
						rep.ConflictsResolved++
						break
					}
					rep.ConflictsResolved++
				}
				if err := st.UpsertEnrichment(ctx, incoming); err == nil {
					rep.Applied++
				}
			}
		case "scope":
			var incoming db.LibraryScope
			if err := json.Unmarshal(rec.Data, &incoming); err == nil {
				if rec.Deleted {
					_ = st.DeleteScope(ctx, incoming.ScopeID)
				} else {
					_ = st.UpsertScope(ctx, incoming)
				}
				rep.Applied++
			}
		}

		if rec.Seq > rep.NewLastSeq {
			rep.NewLastSeq = rec.Seq
		}
	}

	if rep.NewLastSeq > lastSeq {
		_ = st.SetPeerSeq(ctx, peerDeviceID, rep.NewLastSeq)
	}
	return rep, sc.Err()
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
