package mobile

import (
	"path/filepath"
	"sync"

	"github.com/fufh28ncf29/OpenListDrive-Glass/engine-go/internal/api"
	"github.com/fufh28ncf29/OpenListDrive-Glass/engine-go/internal/db"
)

// In-process bridge for iOS/LiveContainer & Android (gomobile bind).
// Runs inside the existing Go Openlistlib binary — zero extra dynamic frameworks!

var (
	mu      sync.Mutex
	store   *db.Store
	server  *api.Server
	runPort int
)

func StartEmbedded(dataDir, token string) (int, error) {
	mu.Lock()
	defer mu.Unlock()
	if server != nil {
		return runPort, nil
	}
	s, err := db.Open(filepath.Join(dataDir, "metadata.db"))
	if err != nil {
		return 0, err
	}
	srv := api.New(s, token)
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
