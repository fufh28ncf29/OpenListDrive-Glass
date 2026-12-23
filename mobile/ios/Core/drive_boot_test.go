package openlistlib

import (
	"os"
	"encoding/json"
	"net/http"
	"time"
	"fmt"
	"path/filepath"
	"strings"
	"testing"

	log "github.com/sirupsen/logrus"
)

type driveTestSink struct{}

func (driveTestSink) OnLog(int16, int64, string) {}
func (driveTestSink) OnStartError(string, string) {}
func (driveTestSink) OnShutdown(string) {}
func (driveTestSink) OnProcessExit(int) {}

func TestDriveGuard(t *testing.T) {
	err := driveGuard(driveTestSink{}, func() error {
		log.Fatal("failed to connect database:fake-sensitive-value")
		return nil
	})
	if err == nil || !strings.Contains(err.Error(), "数据库") || strings.Contains(err.Error(), "sensitive") {
		t.Fatalf("unexpected guarded failure: %v", err)
	}
}

func TestDriveMove(t *testing.T) {
	dir := t.TempDir()
	cfg := filepath.Join(dir, "config.json")
	raw := []byte("{\"database\":{\"db_file\":\"/old/Library/Application Support/OpenList/data.db\"},\"bleve_dir\":\"/custom\",\"token\":\"example\"}")
	if err := os.WriteFile(cfg, raw, 0600); err != nil { t.Fatal(err) }
	if drivePrepare(dir) == nil { t.Fatal("should protect missing DB") }
	if err := os.WriteFile(filepath.Join(dir, "data.db"), nil, 0600); err != nil { t.Fatal(err) }
	if err := drivePrepare(dir); err != nil { t.Fatal(err) }
	after, err := os.ReadFile(cfg)
	if err != nil || strings.Contains(string(after), "/old/") || !strings.Contains(string(after), "/custom") || !strings.Contains(string(after), "example") {
		t.Fatal("migration lost configuration")
	}
}

func TestDriveBootstrap(t *testing.T) {
	dir := filepath.Join(t.TempDir(), "Data", "Application", "guest", "Library", "Application Support", "OpenList")
	if err := os.MkdirAll(dir, 0700); err != nil { t.Fatal(err) }
	SetConfigData(dir)
	if err := DriveInit(driveTestSink{}, driveTestSink{}); err != nil { t.Fatal(err) }
	if _, err := os.Stat(filepath.Join(dir, "data.db")); err != nil { t.Fatal(err) }
	if err := StartWithOptions("{\"mode\":\"local\"}"); err != nil { t.Fatal(err) }
	defer Shutdown(3000)
	var status struct {
		Address string
		Port int `json:"http_port"`
	}
	if json.Unmarshal([]byte(RuntimeStatus()), &status) != nil || status.Address != "127.0.0.1" || status.Port <= 0 {
		t.Fatal("missing local listener")
	}
	token, err := AdminToken()
	if err != nil || token == "" { t.Fatal("missing session after server start", err) }
	req, err := http.NewRequest("GET", fmt.Sprintf("http://127.0.0.1:%d/api/me", status.Port), nil)
	if err != nil { t.Fatal(err) }
	req.Header.Set("Authorization", token)
	client := &http.Client{Timeout: 5 * time.Second}
	resp, err := client.Do(req)
	if err != nil { t.Fatal(err) }
	defer resp.Body.Close()
	var result struct{ Code int }
	if resp.StatusCode != 200 || json.NewDecoder(resp.Body).Decode(&result) != nil || result.Code != 200 { t.Fatal("session rejected") }
}
