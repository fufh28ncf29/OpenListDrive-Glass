package main

import (
	"context"
	"flag"
	"fmt"
	"log"
	"os"
	"os/signal"
	"path/filepath"
	"syscall"
	"time"

	"github.com/fufh28ncf29/OpenListDrive-Glass/engine-go/internal/api"
	"github.com/fufh28ncf29/OpenListDrive-Glass/engine-go/internal/db"
)

func main() {
	dataDir := flag.String("data", ".", "Directory containing OpenListDrive data")
	port := flag.Int("port", 0, "Loopback TCP port (0 = ephemeral)")
	token := flag.String("token", "", "Bearer auth token (auto-generated if empty)")
	deviceID := flag.String("device", "", "Stable device identifier for .glass/ sync")
	flag.Parse()

	// Dedicated DB file prevents dual-writer conflicts with legacy native `metadata.db`.
	dbPath := filepath.Join(*dataDir, "glass-engine.db")
	store, err := db.Open(dbPath)
	if err != nil {
		log.Fatalf("open sqlite db %s: %v", dbPath, err)
	}
	defer store.Close()

	// One-time safe read-only import from legacy `metadata.db` if present (never writes to legacy DB).
	legacyPath := filepath.Join(*dataDir, "metadata.db")
	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	_, _ = store.ImportFromLegacyDatabaseReadOnly(ctx, legacyPath)
	cancel()

	srv := api.New(store, *token)
	if *deviceID != "" {
		srv.SyncCfg.DeviceID = *deviceID
	}
	boundPort, err := srv.Start(*port)
	if err != nil {
		log.Fatalf("start engine server: %v", err)
	}
	defer srv.Close()

	fmt.Printf("READY port=%d token=%s db=%s\n", boundPort, srv.Token, dbPath)

	sigCh := make(chan os.Signal, 1)
	signal.Notify(sigCh, syscall.SIGINT, syscall.SIGTERM)
	<-sigCh
}
