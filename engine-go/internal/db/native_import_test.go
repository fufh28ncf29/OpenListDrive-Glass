package db

import (
	"context"
	"path/filepath"
	"testing"
)

func TestNativeSnapshotCannotUndoEngineEdits(t *testing.T) {
	ctx := context.Background()
	filename := filepath.Join(t.TempDir(), "engine.db")
	s, err := Open(filename)
	if err != nil { t.Fatal(err) }
	seed := func() error {
		return s.ImportNativeSnapshot(ctx, []NasDeviceRow{{DeviceID:"a", Name:"old"}},
			[]LibraryScope{{ScopeID:"1", SiteID:"site", RootPath:"/Music", Kind:"music"}},
			&CinemaSettingsRow{TmdbAPIKey:"old"})
	}
	if err := seed(); err != nil { t.Fatal(err) }
	if err := s.UpsertNasDevice(ctx, NasDeviceRow{DeviceID:"a", Name:"new", Aria2URL:"local"}); err != nil { t.Fatal(err) }
	if err := s.DeleteScope(ctx, "1"); err != nil { t.Fatal(err) }
	if err := s.SaveCinemaSettings(ctx, CinemaSettingsRow{TmdbAPIKey:"new"}); err != nil { t.Fatal(err) }
	s.Close()
	s, err = Open(filename)
	if err != nil { t.Fatal(err) }
	defer s.Close()
	if err := seed(); err != nil { t.Fatal(err) }
	devices, err := s.ListNasDevices(ctx)
	if err != nil || len(devices) != 1 || devices[0].Aria2URL != "local" { t.Fatal("stale NAS overwrite", err) }
	scopes, err := s.ListScopes(ctx, "site", "")
	if err != nil || len(scopes) != 0 { t.Fatal("deleted scope resurrected", err) }
	cfg, err := s.GetCinemaSettings(ctx)
	if err != nil || cfg.TmdbAPIKey != "new" { t.Fatal("stale scraper overwrite", err) }
}

func TestIndexImportAndSnapshotOwnership(t *testing.T) {
	ctx := context.Background()
	dir := t.TempDir()
	oldPath := filepath.Join(dir, "Database", "metadata.sqlite")
	old, err := Open(oldPath)
	if err != nil { t.Fatal(err) }
	defer old.Close()
	book := IndexedFile{SiteID:"s", DirPath:"/", RemotePath:"/a.epub", Name:"a.epub"}
	if err := old.UpsertIndexedFiles(ctx, []IndexedFile{book}); err != nil { t.Fatal(err) }
	s, err := Open(filepath.Join(dir, "glass-engine.db"))
	if err != nil { t.Fatal(err) }
	defer s.Close()
	if n, err := s.ImportFromLegacyDatabaseReadOnly(ctx, oldPath); err != nil || n != 1 { t.Fatal(n, err) }
	movie := IndexedFile{SiteID:"s", DirPath:"/", RemotePath:"/b.mp4", Name:"b.mp4"}
	if err := s.UpsertIndexedFiles(ctx, []IndexedFile{movie}); err != nil { t.Fatal(err) }
	count := func(st *Store, want int) {
		t.Helper()
		var n int
		if err := st.db.QueryRow("SELECT count(*) FROM dir_index_entries").Scan(&n); err != nil || n != want { t.Fatalf("want %d rows got %d: %v", want, n, err) }
	}
	count(s, 2)
	if err := s.ReplaceDirIndexedFiles(ctx, "s", "/", nil); err != nil { t.Fatal(err) }
	if n, err := s.ImportFromLegacyDatabaseReadOnly(ctx, oldPath); err != nil || n != 0 { t.Fatal(n, err) }
	count(s, 0)
	count(old, 1)
}
