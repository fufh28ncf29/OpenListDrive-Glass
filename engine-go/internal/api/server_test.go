package api

import (
	"bytes"
	"encoding/json"
	"fmt"
	"net/http"
	"path/filepath"
	"testing"

	"github.com/fufh28ncf29/OpenListDrive-Glass/engine-go/internal/db"
)

func TestLoopbackRestEndpoints(t *testing.T) {
	st, err := db.Open(filepath.Join(t.TempDir(), "metadata.db"))
	if err != nil {
		t.Fatalf("open store: %v", err)
	}
	defer st.Close()

	srv := New(st, "test-secret")
	port, err := srv.Start(0)
	if err != nil {
		t.Fatalf("start server: %v", err)
	}
	defer srv.Close()
	base := fmt.Sprintf("http://127.0.0.1:%d", port)

	// 1. Health check works without auth
	resp, err := http.Get(base + "/v1/health")
	if err != nil || resp.StatusCode != 200 {
		t.Fatalf("health failed: %v %v", resp, err)
	}
	resp.Body.Close()

	// 2. Auth rejects missing token
	resp2, _ := http.Get(base + "/v1/cinema/items?site_id=s1")
	if resp2.StatusCode != 401 {
		t.Fatalf("expected 401 without token, got %d", resp2.StatusCode)
	}
	resp2.Body.Close()

	// 3. Upsert index + query Cinema/Music/Books unified endpoints
	payload, _ := json.Marshal(map[string]any{
		"files": []db.IndexedFile{
			{SiteID: "s1", DirPath: "/Movies", RemotePath: "/Movies/Dune.2021.mkv", Name: "Dune.2021.mkv", Size: 1000, CanWrite: true},
			{SiteID: "s1", DirPath: "/Music", RemotePath: "/Music/Track.flac", Name: "Track.flac", Size: 500, CanWrite: true},
			{SiteID: "s1", DirPath: "/Books", RemotePath: "/Books/Novel.epub", Name: "Novel.epub", Size: 200, CanWrite: true},
		},
	})
	req, _ := http.NewRequest(http.MethodPost, base+"/v1/index/upsert", bytes.NewReader(payload))
	req.Header.Set("Authorization", "Bearer test-secret")
	r3, err := http.DefaultClient.Do(req)
	if err != nil || r3.StatusCode != 200 {
		t.Fatalf("upsert failed: %v %v", r3, err)
	}
	r3.Body.Close()

	for _, ep := range []string{"/v1/cinema/items?site_id=s1", "/v1/music/items?site_id=s1", "/v1/books/items?site_id=s1"} {
		greq, _ := http.NewRequest(http.MethodGet, base+ep, nil)
		greq.Header.Set("Authorization", "Bearer test-secret")
		gr, err := http.DefaultClient.Do(greq)
		if err != nil || gr.StatusCode != 200 {
			t.Fatalf("GET %s failed: %v", ep, err)
		}
		var body struct {
			Files []db.IndexedFile `json:"files"`
		}
		_ = json.NewDecoder(gr.Body).Decode(&body)
		gr.Body.Close()
		if len(body.Files) != 1 {
			t.Fatalf("GET %s expected 1 file, got %d", ep, len(body.Files))
		}
	}
}
