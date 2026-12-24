package db

import (
	"context"
	"database/sql"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestVersionedMigrationsBackupAndLegacyUpgrade(t *testing.T) {
	dir := t.TempDir()
	dbPath := filepath.Join(dir, "glass-engine.db")

	// Simulate a real v1 database missing v2/v3 columns (no manual_locked, no stable_id, no sync_outbox)
	raw, err := sql.Open(resolveSQLiteDriver(), dbPath)
	if err != nil {
		t.Fatalf("open raw v1 db: %v", err)
	}
	_, err = raw.Exec(`
		CREATE TABLE engine_schema_migrations(version INTEGER PRIMARY KEY, description TEXT NOT NULL, applied_at REAL NOT NULL);
		INSERT INTO engine_schema_migrations VALUES (1, 'v1', 100);
		CREATE TABLE dir_index_entries(site_id TEXT NOT NULL, dir_path TEXT NOT NULL, remote_path TEXT NOT NULL, name TEXT NOT NULL, is_dir INTEGER NOT NULL, size INTEGER NOT NULL, modified REAL, created REAL, sign TEXT NOT NULL DEFAULT '', thumb TEXT NOT NULL DEFAULT '', file_type INTEGER NOT NULL DEFAULT 0, provider TEXT, can_write INTEGER NOT NULL DEFAULT 1, PRIMARY KEY(site_id, remote_path));
		INSERT INTO dir_index_entries(site_id,dir_path,remote_path,name,is_dir,size) VALUES ('s1','/Movies','/Movies/Old.mkv','Old.mkv',0,1234);
		CREATE TABLE media_enrichment(site_id TEXT NOT NULL, remote_path TEXT NOT NULL, kind TEXT NOT NULL, title TEXT NOT NULL, original_title TEXT NOT NULL DEFAULT '', year INTEGER, overview TEXT NOT NULL DEFAULT '', rating REAL, tmdb_id INTEGER, bangumi_id INTEGER, season_num INTEGER, episode_num INTEGER, poster_url TEXT NOT NULL DEFAULT '', backdrop_url TEXT NOT NULL DEFAULT '', genres TEXT NOT NULL DEFAULT '', cast_json TEXT NOT NULL DEFAULT '[]', source TEXT NOT NULL DEFAULT 'local', updated_at REAL NOT NULL, PRIMARY KEY(site_id, remote_path)) WITHOUT ROWID;
		CREATE TABLE playback_progress(site_id TEXT NOT NULL, remote_path TEXT NOT NULL, kind TEXT NOT NULL, position_sec REAL NOT NULL DEFAULT 0, duration_sec REAL NOT NULL DEFAULT 0, cfi_or_page TEXT NOT NULL DEFAULT '', bookmarks_json TEXT NOT NULL DEFAULT '[]', subtitle_pref TEXT NOT NULL DEFAULT '', audio_pref TEXT NOT NULL DEFAULT '', updated_at REAL NOT NULL, PRIMARY KEY(site_id, remote_path)) WITHOUT ROWID;
		CREATE TABLE book_highlights(id TEXT PRIMARY KEY, site_id TEXT NOT NULL, remote_path TEXT NOT NULL, cfi TEXT NOT NULL, color TEXT NOT NULL DEFAULT 'yellow', quote TEXT NOT NULL DEFAULT '', note TEXT NOT NULL DEFAULT '', chapter TEXT NOT NULL DEFAULT '', created_at REAL NOT NULL);
	`)
	if err != nil {
		t.Fatalf("seed v1: %v", err)
	}
	_ = raw.Close()

	// Opening with Store must back up v1 DB and upgrade cleanly to CurrentSchemaVersion preserving existing rows!
	st, err := Open(dbPath)
	if err != nil {
		t.Fatalf("migrate v1 -> v%d failed: %v", CurrentSchemaVersion, err)
	}
	defer st.Close()

	ver, err := st.SchemaVersion()
	if err != nil || ver != CurrentSchemaVersion {
		t.Fatalf("expected version %d, got %d (%v)", CurrentSchemaVersion, ver, err)
	}

	entries, _ := os.ReadDir(dir)
	foundBackup := false
	for _, e := range entries {
		if strings.Contains(e.Name(), ".bak-v1-") {
			foundBackup = true
		}
	}
	if !foundBackup {
		t.Fatalf("expected automatic pre-migration backup file in %s", dir)
	}

	page, err := st.QueryIndexedPaged(context.Background(), "s1", "/", []string{"mkv"}, "", 50)
	if err != nil || page.TotalCount != 1 || page.Items[0].Name != "Old.mkv" {
		t.Fatalf("existing v1 row lost after migration: %+v err=%v", page, err)
	}
}

func TestKeysetCursorPaginationNoSilentTruncation(t *testing.T) {
	ctx := context.Background()
	st, err := Open(filepath.Join(t.TempDir(), "glass-engine.db"))
	if err != nil {
		t.Fatalf("open: %v", err)
	}
	defer st.Close()

	// Insert 625 videos — iterate with pageSize=100 and verify ALL 625 returned with zero drops or duplicates
	const totalVideos = 625
	var batch []IndexedFile
	for i := 0; i < totalVideos; i++ {
		rp := fmt.Sprintf("/Movies/Video_%04d.mkv", i)
		batch = append(batch, IndexedFile{
			SiteID: "s1", DirPath: "/Movies", RemotePath: rp, Name: fmt.Sprintf("Video_%04d.mkv", i), Size: 4096, CanWrite: true,
		})
	}
	if err := st.UpsertIndexedFiles(ctx, batch); err != nil {
		t.Fatalf("upsert: %v", err)
	}

	seen := map[string]bool{}
	cursor := ""
	pages := 0
	for {
		p, err := st.QueryIndexedPaged(ctx, "s1", "/", []string{"mkv"}, cursor, 100)
		if err != nil {
			t.Fatalf("page %d failed: %v", pages, err)
		}
		if p.TotalCount != totalVideos {
			t.Fatalf("expected TotalCount=%d, got %d", totalVideos, p.TotalCount)
		}
		for _, it := range p.Items {
			if seen[it.RemotePath] {
				t.Fatalf("duplicate item %s across pages", it.RemotePath)
			}
			seen[it.RemotePath] = true
		}
		pages++
		if !p.HasMore {
			break
		}
		cursor = p.NextCursor
	}
	if len(seen) != totalVideos || pages != 7 {
		t.Fatalf("expected %d unique items in 7 pages, got %d in %d pages", totalVideos, len(seen), pages)
	}
}
