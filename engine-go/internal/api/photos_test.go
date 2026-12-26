package api

import (
	"context"
	"encoding/json"
	"net/http/httptest"
	"path/filepath"
	"testing"
	"time"

	"github.com/fufh28ncf29/OpenListDrive-Glass/engine-go/internal/db"
)

func TestImmichPhotoBucketsAndMemories(t *testing.T) {
	store, err := db.Open(filepath.Join(t.TempDir(), "photos.db"))
	if err != nil {
		t.Fatal(err)
	}
	defer store.Close()

	y1 := time.Now().Year() - 1
	y2 := time.Now().Year() - 2
	d1 := float64(time.Date(y1, 12, 24, 15, 0, 0, 0, time.Local).Unix())
	d2 := float64(time.Date(y2, 12, 24, 11, 0, 0, 0, time.Local).Unix())
	d3 := float64(time.Date(y2, 11, 10, 9, 0, 0, 0, time.Local).Unix())

	if err := store.UpsertIndexedFiles(context.Background(), []db.IndexedFile{
		{SiteID: "s1", RemotePath: "/Photos/a.jpg", DirPath: "/Photos", Name: "a.jpg", Modified: d1},
		{SiteID: "s1", RemotePath: "/Photos/b.jpg", DirPath: "/Photos", Name: "b.jpg", Modified: d1},
		{SiteID: "s1", RemotePath: "/Photos/c.jpg", DirPath: "/Photos", Name: "c.jpg", Modified: d2},
		{SiteID: "s1", RemotePath: "/Photos/d.jpg", DirPath: "/Photos", Name: "d.jpg", Modified: d3},
	}); err != nil {
		t.Fatal(err)
	}

	srv := New(store, "tok")
	req := httptest.NewRequest("GET", "/v1/photos/buckets?site_id=s1&granularity=day", nil)
	req.Header.Set("Authorization", "Bearer tok")
	w := httptest.NewRecorder()
	srv.authMiddleware(srv.mux).ServeHTTP(w, req)
	if w.Code != 200 {
		t.Fatalf("buckets status %d: %s", w.Code, w.Body.String())
	}
	var resp struct {
		TotalItems int               `json:"total_items"`
		Buckets    []PhotoTimeBucket `json:"buckets"`
	}
	if err := json.Unmarshal(w.Body.Bytes(), &resp); err != nil {
		t.Fatal(err)
	}
	if resp.TotalItems != 4 || len(resp.Buckets) != 3 || resp.Buckets[0].Count != 2 {
		t.Fatalf("unexpected buckets: %+v", resp)
	}

	mreq := httptest.NewRequest("GET", "/v1/photos/memories?site_id=s1&month=12&day=24", nil)
	mreq.Header.Set("Authorization", "Bearer tok")
	mw := httptest.NewRecorder()
	srv.authMiddleware(srv.mux).ServeHTTP(mw, mreq)
	if mw.Code != 200 {
		t.Fatalf("memories status %d", mw.Code)
	}
	var mresp struct {
		Memories []PhotoMemoryLane `json:"memories"`
	}
	if err := json.Unmarshal(mw.Body.Bytes(), &mresp); err != nil {
		t.Fatal(err)
	}
	if len(mresp.Memories) != 2 || mresp.Memories[0].Year != y1 || mresp.Memories[1].Year != y2 {
		t.Fatalf("unexpected memories: %+v", mresp.Memories)
	}
}
