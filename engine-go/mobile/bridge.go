package mobile

import (
	"context"
	"path/filepath"
	"sync"
	"time"

	"github.com/fufh28ncf29/OpenListDrive-Glass/engine-go/internal/api"
	"github.com/fufh28ncf29/OpenListDrive-Glass/engine-go/internal/db"
)

// In-process bridge for iOS/LiveContainer & Android (`gomobile bind`).
// Uses dedicated `glass-engine.db` to prevent dual-writer conflicts with legacy DB files.

var (
	mu      sync.Mutex
	store   *db.Store
	server  *api.Server
	runPort int
)

func StartEmbedded(dataDir, token, deviceID string) (int, error) {
	mu.Lock()
	defer mu.Unlock()
	if server != nil {
		return runPort, nil
	}
	s, err := db.Open(filepath.Join(dataDir, "glass-engine.db"))
	if err != nil {
		return 0, err
	}
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	_, _ = s.ImportFromLegacyDatabaseReadOnly(ctx, filepath.Join(dataDir, "metadata.db"))
	cancel()

	srv := api.New(s, token)
	if deviceID != "" {
		srv.SyncCfg.DeviceID = deviceID
	}
	p, err := srv.Start(0)
	if err != nil {
		_ = s.Close()
		return 0, err
	}
	store, server, runPort = s, srv, p
	return p, nil
}

func StopEmbedded() {
	mu.Lock()
	defer mu.Unlock()
	if server != nil {
		_ = server.Close()
		server = nil
	}
	if store != nil {
		_ = store.Close()
		store = nil
	}
	runPort = 0
}
