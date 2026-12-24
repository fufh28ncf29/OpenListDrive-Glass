package main

import (
	"flag"
	"fmt"
	"log"
	"os"
	"os/signal"
	"path/filepath"
	"syscall"

	"github.com/fufh28ncf29/OpenListDrive-Glass/engine-go/internal/api"
	"github.com/fufh28ncf29/OpenListDrive-Glass/engine-go/internal/db"
)

func main() {
	dataDir := flag.String("data", ".", "Directory containing OpenListDrive metadata.db")
	port := flag.Int("port", 0, "Loopback TCP port (0 = ephemeral)")
	token := flag.String("token", "", "Bearer auth token (auto-generated if empty)")
	flag.Parse()

	dbPath := filepath.Join(*dataDir, "metadata.db")
	store, err := db.Open(dbPath)
	if err != nil {
		log.Fatalf("open sqlite db %s: %v", dbPath, err)
	}
	defer store.Close()

	srv := api.New(store, *token)
	boundPort, err := srv.Start(*port)
	if err != nil {
		log.Fatalf("start engine server: %v", err)
	}
	defer srv.Close()

	// Emit machine-readable handshake on stdout for desktop parent process (Windows/macOS)
	fmt.Printf("READY port=%d token=%s\n", boundPort, srv.Token)

	sigCh := make(chan os.Signal, 1)
	signal.Notify(sigCh, syscall.SIGINT, syscall.SIGTERM)
	<-sigCh
}
