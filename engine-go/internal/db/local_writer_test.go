package db

import (
	"context"
	"encoding/json"
	"path/filepath"
	"testing"
)

func TestLocalLibraryCommitsExactlyOneChange(t *testing.T) {
	ctx := context.Background()
	s, err := Open(filepath.Join(t.TempDir(), "local.db"))
	if err != nil {
		t.Fatal(err)
	}
	defer s.Close()
	w := s.Local("phone")
	must := func(err error) {
		t.Helper()
		if err != nil {
			t.Fatal(err)
		}
	}
	f := FavoriteRow{SiteID: "one", RemotePath: "/book", Kind: "book", UpdatedAt: 10}
	must(w.SetFavorite(ctx, f))
	f.UpdatedAt = 1
	must(w.SetFavorite(ctx, f)) // older than the committed edit
	must(w.UpsertProgress(ctx, PlaybackProgress{SiteID: "one", RemotePath: "/book", Kind: "book"}))
	must(w.UpsertScope(ctx, LibraryScope{SiteID: "one", ScopeID: "dir", RootPath: "/books", Kind: "books"}))
	must(w.DeleteScope(ctx, "dir"))
	must(w.DeleteScope(ctx, "dir")) // already gone
	must(w.UpsertPlaylist(ctx, PlaylistRow{PlaylistID: "p", SiteID: "one", Name: "playlist"}))
	must(w.DeletePlaylist(ctx, "p"))
	must(w.UpsertHighlight(ctx, BookHighlight{ID: "h", SiteID: "one", RemotePath: "/book"}))
	must(w.DeleteHighlight(ctx, "h"))
	must(w.UpsertEnrichment(ctx, MediaEnrichment{SiteID: "one", RemotePath: "/video"}))
	must(s.SetFavorite(ctx, FavoriteRow{SiteID: "peer", RemotePath: "/other"})) // replay
	rows, err := s.ReadSyncOutboxSince(ctx, 0, 20)
	must(err)
	if len(rows) != 9 {
		t.Fatalf("expected 9 user changes, got %+v", rows)
	}
	for i, row := range rows {
		var data struct {
			Site string `json:"site_id"`
		}
		must(json.Unmarshal([]byte(row.Payload), &data))
		if data.Site != "one" || row.DeviceID != "phone" || row.Deleted != (i == 3 || i == 5 || i == 7) {
			t.Fatalf("unexpected edit %d: %+v", i, row)
		}
	}
}

func TestOutboxFailureRollsBackLocalMutation(t *testing.T) {
	ctx := context.Background()
	s, err := Open(filepath.Join(t.TempDir(), "rollback.db"))
	if err != nil {
		t.Fatal(err)
	}
	defer s.Close()
	if _, err := s.db.Exec("CREATE TRIGGER fail_queue BEFORE INSERT ON sync_outbox BEGIN SELECT RAISE(ABORT, 'queue unavailable'); END"); err != nil {
		t.Fatal(err)
	}
	if err := s.Local("desktop").SetFavorite(ctx, FavoriteRow{SiteID: "one", RemotePath: "/photo"}); err == nil {
		t.Fatal("missing enqueue error")
	}
	if rows, err := s.ListFavorites(ctx, "one", ""); err != nil || len(rows) != 0 {
		t.Fatalf("partial write survived rollback: %+v %v", rows, err)
	}
}
