package api

import (
	"context"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strings"
	"sync"
	"testing"

	"github.com/fufh28ncf29/OpenListDrive-Glass/engine-go/internal/db"
)

func TestSyncSettingsPinnedToActiveSession(t *testing.T) {
	ctx := context.Background()
	st, err := db.Open(filepath.Join(t.TempDir(), "engine.db"))
	if err != nil { t.Fatal(err) }
	defer st.Close()
	ol := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		_, _ = w.Write([]byte(`{"code":200,"data":{"content":[]}}`))
	}))
	defer ol.Close()
	s := New(st, "test")
	s.SetDeviceID("win-test")
	cfg := s.syncConfig()
	cfg.Enabled = true
	cfg.Scopes.Favorites = false
	if s.configureSync(ctx, cfg) == nil { t.Fatal("enabled without active site") }
	connect := func(s *Server, site string) {
		s.setOpenListSession(site, ol.URL, "ephemeral-session")
		s.app.mu.Lock()
		s.app.host.ActiveSiteID = site
		s.app.mu.Unlock()
		s.reconcileSync()
	}
	check := func(s *Server, want bool) {
		t.Helper()
		if _, _, running := s.SyncRunner.Status(); running != want { t.Fatalf("running=%v, want %v", running, want) }
	}
	connect(s, "one")
	if err := s.configureSync(ctx, cfg); err != nil { t.Fatal(err) }
	check(s, true)
	s.Close()
	_, _, _, saved, err := st.ReadSyncSettings(ctx)
	if err != nil || strings.Contains(saved, "ephemeral-session") { t.Fatal("must not persist credentials", err) }
	s = New(st, "test")
	defer s.Close()
	check(s, false)
	if got := s.syncConfig(); !got.Enabled || got.SiteID != "one" || got.Scopes.Favorites || got.DeviceID != "win-test" { t.Fatalf("restore: %+v", got) }
	connect(s, "two")
	check(s, false)
	connect(s, "one")
	check(s, true)
	var wg sync.WaitGroup
	for i := 0; i < 5; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			s.reconcileSync()
			_ = s.syncConfig()
		}()
	}
	cfg.Enabled = false
	if err := s.configureSync(ctx, cfg); err != nil { t.Fatal(err) }
	wg.Wait()
	check(s, false)
}
