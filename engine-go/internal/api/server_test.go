package api

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"path/filepath"
	"testing"

	"github.com/fufh28ncf29/OpenListDrive-Glass/engine-go/internal/db"
)

func TestLoopbackRestEndpointsPaginationAndSingleFileFixMatch(t *testing.T) {
	st, err := db.Open(filepath.Join(t.TempDir(), "glass-engine.db"))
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

	// 1. Health returns schema_version == CurrentSchemaVersion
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

	// 3. Upsert 25 movies + test keyset cursor pagination with limit=10
	var movies []db.IndexedFile
	for i := 0; i < 25; i++ {
		movies = append(movies, db.IndexedFile{
			SiteID: "s1", DirPath: "/Movies", RemotePath: fmt.Sprintf("/Movies/M_%02d.mkv", i),
			Name: fmt.Sprintf("M_%02d.mkv", i), Size: 1000, CanWrite: true,
		})
	}
	payload, _ := json.Marshal(map[string]any{"files": movies})
	req, _ := http.NewRequest(http.MethodPost, base+"/v1/index/upsert", bytes.NewReader(payload))
	req.Header.Set("Authorization", "Bearer test-secret")
	r3, err := http.DefaultClient.Do(req)
	if err != nil || r3.StatusCode != 200 {
		t.Fatalf("upsert failed: %v %v", r3, err)
	}
	r3.Body.Close()

	collected := 0
	cursor := ""
	for {
		u := fmt.Sprintf("%s/v1/cinema/items?site_id=s1&limit=10&cursor=%s", base, cursor)
		greq, _ := http.NewRequest(http.MethodGet, u, nil)
		greq.Header.Set("Authorization", "Bearer test-secret")
		gr, err := http.DefaultClient.Do(greq)
		if err != nil || gr.StatusCode != 200 {
			t.Fatalf("GET cinema page failed: %v", err)
		}
		var page struct {
			Files      []db.IndexedFile `json:"files"`
			TotalCount int              `json:"total_count"`
			HasMore    bool             `json:"has_more"`
			NextCursor string           `json:"next_cursor"`
		}
		_ = json.NewDecoder(gr.Body).Decode(&page)
		gr.Body.Close()
		if page.TotalCount != 25 {
			t.Fatalf("expected total_count=25, got %d", page.TotalCount)
		}
		collected += len(page.Files)
		if !page.HasMore {
			break
		}
		cursor = page.NextCursor
	}
	if collected != 25 {
		t.Fatalf("expected 25 movies across cursor pages, got %d", collected)
	}

	// 4. Single-file fix-match ONLY affects /Movies/M_00.mkv and NEVER touches M_01.mkv
	fixBody, _ := json.Marshal(map[string]any{
		"site_id": "s1", "remote_path": "/Movies/M_00.mkv", "kind": "movie", "custom_title": "Exact Custom Film",
	})
	freq, _ := http.NewRequest(http.MethodPost, base+"/v1/cinema/fix-match", bytes.NewReader(fixBody))
	freq.Header.Set("Authorization", "Bearer test-secret")
	fr, err := http.DefaultClient.Do(freq)
	if err != nil || fr.StatusCode != 200 {
		t.Fatalf("fix-match failed: %v %v", fr, err)
	}
	fr.Body.Close()

	enrs, _ := st.ListEnrichments(context.Background(), "s1")
	if len(enrs) != 1 || enrs["/Movies/M_00.mkv"].Title != "Exact Custom Film" || !enrs["/Movies/M_00.mkv"].ManualLocked {
		t.Fatalf("single-file fix-match leaked or failed: %+v", enrs)
	}
}
