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
