package api

import (
	"bytes"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/fufh28ncf29/OpenListDrive-Glass/engine-go/internal/db"
)

func TestBatchDestinationGuards(t *testing.T) {
	for _, tc := range []struct{ src, dst, name string }{
		{"/a", "/a", "x"}, {"/", "/Movies", "Movies"}, {"/", "/movies/Season", "Movies"},
		{"/src", "/dst", "../name"}, {"/src", "/dst", ".."}, {"/src", "/dst", "a/b"},
		{"/src", "/src/../dst", "ok"},
	} {
		if validateBatchPaths(tc.src, tc.dst, []string{tc.name}) == nil {
			t.Errorf("unsafe batch accepted: %+v", tc)
		}
	}
	if err := validateBatchPaths("/", "/Movies2", []string{"Movies"}); err != nil {
		t.Fatal(err)
	}
}

func TestUnifiedAppShellEndpointsCrossDriveFallbackAndNasIntegration(t *testing.T) {
	// 1. Mock OpenList server (supports fs/list, fs/get, /d download, fs/put upload, and simulated cross-drive move failure)
	var removed atomic.Int32
	var uploadedMu sync.Mutex
	uploaded := map[string]string{}
	mockOpenList := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		switch r.URL.Path {
		case "/api/fs/list":
			_ = json.NewEncoder(w).Encode(map[string]any{
				"code": 200,
				"data": map[string]any{
					"provider": "QuarkTV",
					"write":    true,
					"total":    2,
					"content": []map[string]any{
						{"name": "demo.mp4", "is_dir": false, "size": 11, "modified": "2026-12-26T10:00:00Z", "sign": "s1", "type": 2},
						{"name": "demo.nfo", "is_dir": false, "size": 20, "modified": "2026-12-26T10:00:00Z", "sign": "s2", "type": 4},
					},
				},
			})
		case "/api/fs/move":
			var request struct{ Names []string }
			_ = json.NewDecoder(r.Body).Decode(&request)
			if len(request.Names) == 1 && request.Names[0] == "denied" {
				_ = json.NewEncoder(w).Encode(map[string]any{"code": 403, "message": "permission denied"})
				return
			}
			// Force cross-storage error so engine-go triggers automatic streaming fallback!
			_ = json.NewEncoder(w).Encode(map[string]any{"code": 500, "message": "cannot move across different storages"})
		case "/api/fs/get":
			var request struct{ Path string }
			_ = json.NewDecoder(r.Body).Decode(&request)
			if request.Path == "/short/demo.mp4" {
				_, _ = io.WriteString(w, `{"code":200,"data":{"name":"demo.mp4","is_dir":false,"size":1}}`)
				return
			}
			_ = json.NewEncoder(w).Encode(map[string]any{
				"code": 200,
				"data": map[string]any{
					"name": "demo.mp4", "is_dir": false, "size": 11, "sign": "s1",
				},
			})
		case "/d/src/demo.mp4":
			w.Header().Set("Content-Type", "application/octet-stream")
			_, _ = w.Write([]byte("hello-video"))
		case "/api/fs/put":
			fp := r.Header.Get("File-Path")
			b, _ := io.ReadAll(r.Body)
			uploadedMu.Lock()
			uploaded[fp] = string(b)
			uploadedMu.Unlock()
			if strings.Contains(strings.ToLower(fp), "invalid") {
				_, _ = io.WriteString(w, "not a valid upload receipt")
				return
			}
			_ = json.NewEncoder(w).Encode(map[string]any{"code": 200, "message": "success"})
		case "/api/fs/remove":
			removed.Add(1)
			_ = json.NewEncoder(w).Encode(map[string]any{"code": 200, "message": "success"})
		default:
			_ = json.NewEncoder(w).Encode(map[string]any{"code": 200, "data": map[string]any{}})
		}
	}))
	defer mockOpenList.Close()

	// 2. Mock Synology DSM server (Auth + Docker Logs + File Station Range video stream)
	mockDSM := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		apiName := r.URL.Query().Get("api")
		method := r.URL.Query().Get("method")
		switch {
		case apiName == "SYNO.API.Auth" && method == "login":
			_ = json.NewEncoder(w).Encode(map[string]any{
				"success": true,
				"data":    map[string]any{"sid": "mock-sid-123", "synotoken": "mock-tok"},
			})
		case apiName == "SYNO.Docker.Container.Log" && method == "get_date_list":
			_ = json.NewEncoder(w).Encode(map[string]any{
				"success": true,
				"data":    map[string]any{"dates": []string{"2026-12-26"}},
			})
		case apiName == "SYNO.Docker.Container.Log" && method == "get":
			_ = json.NewEncoder(w).Encode(map[string]any{
				"success": true,
				"data": map[string]any{
					"logs": []map[string]any{
						{"created": "2026-12-26 21:00:00", "stream": "stdout", "text": "openlist-core ready on 5244"},
						{"created": "2026-12-26 21:00:05", "stream": "stderr", "message": "warn sample"},
					},
				},
			})
		case apiName == "SYNO.FileStation.Download":
			payload := []byte("0123456789ABCDEF")
			if r.Header.Get("Range") == "bytes=4-7" {
				w.Header().Set("Content-Range", "bytes 4-7/16")
				w.Header().Set("Content-Type", "video/mp4")
				w.WriteHeader(http.StatusPartialContent)
				_, _ = w.Write(payload[4:8])
				return
			}
			w.WriteHeader(http.StatusOK)
			_, _ = w.Write(payload)
		default:
			_ = json.NewEncoder(w).Encode(map[string]any{"success": true, "data": map[string]any{}})
		}
	}))
	defer mockDSM.Close()

	// 3. Mock passwordless LAN qBittorrent server (200 OK on /api/v2/app/version without login!)
	mockQB := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/api/v2/app/version" {
			_, _ = w.Write([]byte("v5.0.0"))
			return
		}
		if r.URL.Path == "/api/v2/torrents/info" {
			_ = json.NewEncoder(w).Encode([]map[string]any{
				{"hash": "abc123", "name": "Ubuntu-24.04.iso", "progress": 0.85, "state": "downloading", "dlspeed": 10485760},
			})
			return
		}
		w.WriteHeader(http.StatusNotFound)
	}))
	defer mockQB.Close()

	// Start real engine-go server
	st, err := db.Open(filepath.Join(t.TempDir(), "glass-engine.db"))
	if err != nil {
		t.Fatalf("open db: %v", err)
	}
	defer st.Close()
	srv := New(st, "master-secret")
	port, err := srv.Start(0)
	if err != nil {
		t.Fatalf("start server: %v", err)
	}
	defer srv.Close()
	base := fmt.Sprintf("http://127.0.0.1:%d", port)

	// Verify /v1/app-ui serves embedded Liquid Glass HTML
	uiResp, err := http.Get(base + "/v1/app-ui")
	if err != nil || uiResp.StatusCode != 200 {
		t.Fatalf("GET /v1/app-ui failed: %v", err)
	}
	uiHTML, _ := io.ReadAll(uiResp.Body)
	uiResp.Body.Close()
	if !strings.Contains(string(uiHTML), "Unified Liquid Glass 2.0") {
		t.Fatalf("expected embedded Liquid Glass 2.0 shell HTML")
	}

	// Bootstrap with master token -> retrieve scoped app_key
	bootBody, _ := json.Marshal(map[string]any{
		"site_id":        "site-1",
		"openlist_url":   mockOpenList.URL,
		"openlist_token": "ol-tok",
		"platform":       "windows",
		"sites":          []map[string]any{{"id": "site-1", "name": "本机 OpenList", "is_local": true}},
		"capabilities":   map[string]bool{"rclone": true, "cfapi": true},
	})
	breq, _ := http.NewRequest(http.MethodPost, base+"/v1/app/bootstrap", bytes.NewReader(bootBody))
	breq.Header.Set("Authorization", "Bearer master-secret")
	bresp, err := http.DefaultClient.Do(breq)
	if err != nil || bresp.StatusCode != 200 {
		t.Fatalf("bootstrap failed: %v %v", bresp, err)
	}
	var bootOut struct {
		OK     bool   `json:"ok"`
		AppKey string `json:"app_key"`
	}
	_ = json.NewDecoder(bresp.Body).Decode(&bootOut)
	bresp.Body.Close()
	if !bootOut.OK || bootOut.AppKey == "" {
		t.Fatalf("expected app_key from bootstrap, got %+v", bootOut)
	}

	doApp := func(method, p string, body any) map[string]any {
		var rdr io.Reader
		if body != nil {
			b, _ := json.Marshal(body)
			rdr = bytes.NewReader(b)
		}
		req, _ := http.NewRequest(method, base+p, rdr)
		req.Header.Set("Authorization", "Bearer "+bootOut.AppKey)
		resp, err := http.DefaultClient.Do(req)
		if err != nil {
			t.Fatalf("%s %s err: %v", method, p, err)
		}
		defer resp.Body.Close()
		if resp.StatusCode != 200 {
			raw, _ := io.ReadAll(resp.Body)
			t.Fatalf("%s %s status=%d body=%s", method, p, resp.StatusCode, string(raw))
		}
		var out map[string]any
		_ = json.NewDecoder(resp.Body).Decode(&out)
		return out
	}

	// Verify /v1/app/fs/list returns sidecar detection (demo.mp4 has_nfo=true, demo.nfo is_sidecar=true)
	listOut := doApp(http.MethodPost, "/v1/app/fs/list", map[string]any{"site_id": "site-1", "path": "/src"})
	items := listOut["items"].([]any)
	if len(items) != 2 {
		t.Fatalf("expected 2 items, got %d", len(items))
	}
	first := items[0].(map[string]any)
	if first["has_nfo"] != true {
		t.Fatalf("expected demo.mp4 has_nfo=true, got %+v", first)
	}

	// Verify cross-drive move fallback streams bytes into destination /api/fs/put
	mvOut := doApp(http.MethodPost, "/v1/app/fs/move", map[string]any{
		"site_id": "site-1", "src_dir": "/src", "dst_dir": "/dst", "names": []string{"demo.mp4"},
	})
	if mvOut["mode"] != "cross_drive_stream" {
		t.Fatalf("expected cross_drive_stream fallback, got %+v", mvOut)
	}
	waitForJob := func(id any, expected string) {
		t.Helper()
		deadline := time.Now().Add(5 * time.Second)
		for time.Now().Before(deadline) {
			state := doApp(http.MethodGet, "/v1/app/state", nil)
			for _, job := range state["engine_transfers"].([]any) {
				row := job.(map[string]any)
				if row["id"] == id && row["state"] != "running" {
					if row["state"] != expected {
						t.Fatalf("expected %s, got %+v", expected, row)
					}
					return
				}
			}
			time.Sleep(20 * time.Millisecond)
		}
		t.Fatalf("transfer %v timed out", id)
	}
	waitForJob(mvOut["transfer_id"], "completed")
	uploadedMu.Lock()
	count := len(uploaded)
	uploadedMu.Unlock()
	if count != 1 || removed.Load() != 1 {
		t.Fatal("expected one successful upload followed by one source removal")
	}
	for _, dst := range []string{"/short", "/invalid"} {
		bad := doApp(http.MethodPost, "/v1/app/fs/move", map[string]any{
			"site_id": "site-1", "src_dir": "/src", "dst_dir": dst, "names": []string{"demo.mp4"},
		})
		waitForJob(bad["transfer_id"], "failed")
		if removed.Load() != 1 {
			t.Fatalf("source was removed after an unverified upload to %s", dst)
		}
	}
	denied := doApp(http.MethodPost, "/v1/app/fs/move", map[string]any{
		"site_id": "site-1", "src_dir": "/src", "dst_dir": "/dst", "names": []string{"denied"},
	})
	if denied["ok"] != false || denied["transfer_id"] != nil {
		t.Fatalf("must not relay a permission error: %+v", denied)
	}

	// Save NAS device pointing to mock DSM + passwordless mock qBittorrent
	nasSave := doApp(http.MethodPost, "/v1/app/nas/devices", map[string]any{
		"device_id":    "nas-home",
		"name":         "Test DSM",
		"dsm_lan_url":  mockDSM.URL,
		"dsm_username": "admin",
		"dsm_password": "secret",
		"qb_lan_url":   mockQB.URL,
	})
	if nasSave["ok"] != true {
		t.Fatalf("save nas failed: %+v", nasSave)
	}

	// Verify LanStash Docker Log parsing
	logsOut := doApp(http.MethodGet, "/v1/app/nas/docker/logs?device_id=nas-home&name=openlist-core", nil)
	lines := logsOut["lines"].([]any)
	if len(lines) != 2 {
		t.Fatalf("expected 2 parsed docker log lines, got %+v", logsOut)
	}

	// Verify passwordless LAN qBittorrent
	qbOut := doApp(http.MethodGet, "/v1/app/nas/qb/list?device_id=nas-home", nil)
	torrents := qbOut["torrents"].([]any)
	if len(torrents) != 1 {
		t.Fatalf("expected 1 torrent from passwordless LAN qB, got %+v", qbOut)
	}

	// Verify DSM File Station Range 206 video stream proxy
	streamReq, _ := http.NewRequest(http.MethodGet, base+"/v1/app/nas/files/stream?device_id=nas-home&path=/video/test.mp4&k="+bootOut.AppKey, nil)
	streamReq.Header.Set("Range", "bytes=4-7")
	streamResp, err := http.DefaultClient.Do(streamReq)
	if err != nil {
		t.Fatalf("nas stream err: %v", err)
	}
	chunk, _ := io.ReadAll(streamResp.Body)
	streamResp.Body.Close()
	if streamResp.StatusCode != http.StatusPartialContent || string(chunk) != "4567" {
		t.Fatalf("expected 206 '4567', got %d %q", streamResp.StatusCode, string(chunk))
	}

	// Verify config export includes nas_devices & app_prefs
	doApp(http.MethodPost, "/v1/app/prefs", map[string]string{"hide_sidecar": "true"})
	expOut := doApp(http.MethodGet, "/v1/config/export", nil)
	if len(expOut["nas_devices"].([]any)) != 1 {
		t.Fatalf("expected nas_devices in unified config export, got %+v", expOut)
	}
}
