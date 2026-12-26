package syncmeta

import (
	"context"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"net/url"
	"path"
	"path/filepath"
	"strings"
	"sync"
	"testing"

	"github.com/fufh28ncf29/OpenListDrive-Glass/engine-go/internal/db"
)

func TestCloudRunnerEndToEndMockOpenListTwoDevices(t *testing.T) {
	// In-memory mock OpenList server implementing /api/fs/mkdir, /api/fs/put, /api/fs/list, /p/<path>
	var mu sync.Mutex
	files := map[string][]byte{}
	dirs := map[string]bool{"/": true}

	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		mu.Lock()
		defer mu.Unlock()
		switch {
		case r.URL.Path == "/api/fs/mkdir":
			var req struct{ Path string }
			_ = json.NewDecoder(r.Body).Decode(&req)
			dirs[db.NormalizePath(req.Path)] = true
			_ = json.NewEncoder(w).Encode(map[string]any{"code": 200})
		case r.URL.Path == "/api/fs/put":
			fp, _ := url.PathUnescape(r.Header.Get("File-Path"))
			fp = db.NormalizePath(fp)
			b, _ := io.ReadAll(r.Body)
			files[fp] = b
			dirs[path.Dir(fp)] = true
			_ = json.NewEncoder(w).Encode(map[string]any{"code": 200})
		case r.URL.Path == "/api/fs/list":
			var req struct{ Path string }
			_ = json.NewDecoder(r.Body).Decode(&req)
			target := db.NormalizePath(req.Path)
			var content []openlistEntry
			seen := map[string]bool{}
			for d := range dirs {
				if d != target && path.Dir(d) == target {
					nm := path.Base(d)
					if !seen[nm] {
						seen[nm] = true
						content = append(content, openlistEntry{Name: nm, IsDir: true})
					}
				}
			}
			for f := range files {
				if path.Dir(f) == target {
					content = append(content, openlistEntry{Name: path.Base(f), IsDir: false})
				}
			}
			_ = json.NewEncoder(w).Encode(map[string]any{"code": 200, "data": map[string]any{"content": content}})
		case strings.HasPrefix(r.URL.Path, "/p/"):
			fp := db.NormalizePath(strings.TrimPrefix(r.URL.Path, "/p"))
			b, ok := files[fp]
			if !ok {
				w.WriteHeader(404)
				return
			}
			_, _ = w.Write(b)
		default:
			w.WriteHeader(404)
		}
	}))
	defer srv.Close()

	ctx := context.Background()
	stWin, _ := db.Open(filepath.Join(t.TempDir(), "win.db"))
	defer stWin.Close()
	stIOS, _ := db.Open(filepath.Join(t.TempDir(), "ios.db"))
	defer stIOS.Close()

	// Windows device saves book progress + highlight into local DB + outbox
	prog := db.PlaybackProgress{SiteID: "s1", RemotePath: "/Books/Sapiens.epub", Kind: "book", PositionSec: 0.72, DurationSec: 1.0, CfiOrPage: "epubcfi(/6/18)", DeviceID: "win-z13", UpdatedAt: 500}
	_ = stWin.UpsertProgress(ctx, prog)
	rawP, _ := json.Marshal(prog)
	_, _ = stWin.AppendSyncOutbox(ctx, db.SyncOutboxRow{EntityType: "progress", EntityKey: "s1|/Books/Sapiens.epub", Payload: string(rawP), DeviceID: "win-z13", UpdatedAt: 500})

	runnerWin := NewCloudRunner()
	cfgWin := DefaultConfig("win-z13")
	cfgWin.Enabled = true
	cfgWin.SiteID = "s1"
	if err := stWin.Local(cfgWin.DeviceID).SetFavorite(ctx, db.FavoriteRow{
		SiteID: "private", RemotePath: "/private",
	}); err != nil {
		t.Fatal(err)
	}
	sumWin, err := runnerWin.RunOnce(ctx, stWin, CloudSyncRequest{OpenListBaseURL: srv.URL, OpenListToken: "tok", Config: cfgWin})
	if err != nil || sumWin.PushedCount != 1 {
		t.Fatalf("win sync failed: %+v err=%v", sumWin, err)
	}

	// iOS device runs sync against SAME mock OpenList `/.glass/` — receives progress with zero shared SQLite file!
	runnerIOS := NewCloudRunner()
	cfgIOS := DefaultConfig("iphone-duo")
	cfgIOS.Enabled = true
	cfgIOS.SiteID = "ios-local"
	sumIOS, err := runnerIOS.RunOnce(ctx, stIOS, CloudSyncRequest{OpenListBaseURL: srv.URL, OpenListToken: "tok", Config: cfgIOS})
	if err != nil || len(sumIOS.PeerReports) != 1 || sumIOS.PeerReports[0].Applied != 1 {
		t.Fatalf("ios pull failed: %+v err=%v", sumIOS, err)
	}

	got, _ := stIOS.GetProgress(ctx, "ios-local", "/Books/Sapiens.epub")
	if got == nil || got.CfiOrPage != "epubcfi(/6/18)" || got.PositionSec != 0.72 {
		t.Fatalf("iOS did not receive synced progress: %+v", got)
	}
	if rows, err := stIOS.ListFavorites(ctx, "", ""); err != nil || len(rows) != 0 {
		t.Fatal("another site's favorite was published", rows, err)
	}
	cfgWin.SiteID = "private"
	cfgWin.CloudRoot = "/separate"
	other, err := runnerWin.RunOnce(ctx, stWin, CloudSyncRequest{OpenListBaseURL: srv.URL, Config: cfgWin})
	if err != nil || other.PushedCount != 1 {
		t.Fatal("second destination lost its pending edit", other, err)
	}
}

func TestFailedUploadDoesNotCommitCursor(t *testing.T) {
	ctx := context.Background()
	st, err := db.Open(filepath.Join(t.TempDir(), "outbox.db"))
	if err != nil { t.Fatal(err) }
	defer st.Close()
	_, err = st.AppendSyncOutbox(ctx, db.SyncOutboxRow{EntityType:"progress", EntityKey:"key", Payload:"{}", DeviceID:"test"})
	if err != nil { t.Fatal(err) }
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, req *http.Request) {
		_, _ = w.Write([]byte("invalid upload receipt"))
	}))
	defer srv.Close()
	runner := NewCloudRunner()
	_, err = runner.RunOnce(ctx, st, CloudSyncRequest{OpenListBaseURL:srv.URL, Config:DefaultConfig("test")})
	if err == nil { t.Fatal("accepted upload without a receipt") }
	if n, err := st.GetPeerSeq(ctx, "__self_pushed__:test"); err != nil || n != 0 { t.Fatal(n, err) }
	if _, lastErr, _ := runner.Status(); lastErr == "" { t.Fatal("manual sync failure not visible") }
}

func TestPeerListingFetchesAllPages(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, req *http.Request) {
		var body struct{ Page int }
		_ = json.NewDecoder(req.Body).Decode(&body)
		name := "one"
		if body.Page == 2 { name = "two" }
		_ = json.NewEncoder(w).Encode(map[string]any{"code":200, "data":map[string]any{"total":2, "content":[]openlistEntry{{Name:name}}}})
	}))
	defer srv.Close()
	got, err := NewCloudRunner().openlistList(context.Background(), srv.URL, "", "/changes")
	if err != nil || len(got) != 2 || got[1].Name != "two" { t.Fatal(got, err) }
}
