package api

import (
	"bytes"
	"encoding/binary"
	"encoding/json"
	"image"
	"image/color"
	"image/jpeg"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"

	"github.com/fufh28ncf29/OpenListDrive-Glass/engine-go/internal/db"
)

func makeTestID3v2MP3WithCover(t *testing.T, title, artist, album string) []byte {
	t.Helper()
	img := image.NewRGBA(image.Rect(0, 0, 120, 120))
	for y := 0; y < 120; y++ {
		for x := 0; x < 120; x++ {
			img.SetRGBA(x, y, color.RGBA{R: 250, G: 45, B: 72, A: 255})
		}
	}
	var jpg bytes.Buffer
	if err := jpeg.Encode(&jpg, img, &jpeg.Options{Quality: 85}); err != nil {
		t.Fatalf("encode cover jpeg: %v", err)
	}

	writeFrame := func(buf *bytes.Buffer, id string, payload []byte) {
		buf.WriteString(id)
		_ = binary.Write(buf, binary.BigEndian, uint32(len(payload)))
		buf.Write([]byte{0, 0})
		buf.Write(payload)
	}
	textPayload := func(s string) []byte {
		return append([]byte{3}, []byte(s)...) // UTF-8 encoding byte = 3
	}

	var frames bytes.Buffer
	writeFrame(&frames, "TIT2", textPayload(title))
	writeFrame(&frames, "TPE1", textPayload(artist))
	writeFrame(&frames, "TALB", textPayload(album))

	var apic bytes.Buffer
	apic.WriteByte(0) // ISO-8859-1
	apic.WriteString("image/jpeg")
	apic.WriteByte(0)
	apic.WriteByte(3) // front cover
	apic.WriteByte(0) // empty description
	apic.Write(jpg.Bytes())
	writeFrame(&frames, "APIC", apic.Bytes())

	sz := frames.Len()
	syncsafe := []byte{
		byte((sz >> 21) & 0x7F),
		byte((sz >> 14) & 0x7F),
		byte((sz >> 7) & 0x7F),
		byte(sz & 0x7F),
	}
	var out bytes.Buffer
	out.WriteString("ID3")
	out.Write([]byte{3, 0, 0}) // ID3v2.3
	out.Write(syncsafe)
	out.Write(frames.Bytes())
	out.Write(make([]byte, 256))
	return out.Bytes()
}

func TestMusicHubEndToEndCoverLyricsPlaylistsAndHygiene(t *testing.T) {
	mp3Bytes := makeTestID3v2MP3WithCover(t, "Come Alive", "HOYO-MiX", "ZZZ OST")
	lrcBytes := []byte("[00:01.00]News report starts now\n[00:01.00]新闻开始播报\n[00:05.50]Lost inside the hollow maze\n")
	var coverHits atomic.Int32

	olMock := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/api/fs/list":
			var req map[string]any
			_ = json.NewDecoder(r.Body).Decode(&req)
			p, _ := req["path"].(string)
			if p == "/" {
				_ = json.NewEncoder(w).Encode(map[string]any{
					"code": 200,
					"data": map[string]any{
						"content": []map[string]any{
							{"name": "Music", "is_dir": true, "size": 0},
						},
					},
				})
				return
			}
			_ = json.NewEncoder(w).Encode(map[string]any{
				"code": 200,
				"data": map[string]any{
					"content": []map[string]any{
						{"name": "HOYO-MiX - Come Alive.mp3", "is_dir": false, "size": int64(len(mp3Bytes)), "modified": "2026-12-20T10:00:00Z", "sign": "ms1"},
						{"name": "HOYO-MiX - Come Alive.lrc", "is_dir": false, "size": int64(len(lrcBytes)), "modified": "2026-12-20T10:00:00Z", "sign": "ms2"},
						{"name": "02. Jay Chou - Nocturne.flac", "is_dir": false, "size": int64(42000000), "modified": "2026-12-21T10:00:00Z", "sign": "ms3"},
					},
				},
			})
		case "/api/fs/get":
			var req map[string]any
			_ = json.NewDecoder(r.Body).Decode(&req)
			p, _ := req["path"].(string)
			if strings.HasSuffix(p, ".lrc") {
				_ = json.NewEncoder(w).Encode(map[string]any{"code": 200, "data": map[string]any{"raw_url": "http://" + r.Host + "/raw/song.lrc", "sign": "ms2"}})
				return
			}
			_ = json.NewEncoder(w).Encode(map[string]any{"code": 200, "data": map[string]any{"raw_url": "http://" + r.Host + "/raw/song.mp3", "sign": "ms1"}})
		case "/raw/song.mp3":
			coverHits.Add(1)
			w.Header().Set("Content-Type", "audio/mpeg")
			if r.Header.Get("Range") != "" {
				w.WriteHeader(http.StatusPartialContent)
			}
			_, _ = w.Write(mp3Bytes)
		case "/raw/song.lrc":
			w.Header().Set("Content-Type", "text/plain; charset=utf-8")
			_, _ = w.Write(lrcBytes)
		default:
			http.NotFound(w, r)
		}
	}))
	defer olMock.Close()

	store, err := db.Open(filepath.Join(t.TempDir(), "glass-music.db"))
	if err != nil {
		t.Fatalf("open db: %v", err)
	}
	defer store.Close()

	srv := New(store, "music-secret")
	handler := srv.authMiddleware(srv.mux)
	mKey := srv.musicKey()

	doReq := func(method, target string, body any, token string) *httptest.ResponseRecorder {
		var rdr *bytes.Reader
		if body != nil {
			b, _ := json.Marshal(body)
			rdr = bytes.NewReader(b)
		} else {
			rdr = bytes.NewReader(nil)
		}
		req := httptest.NewRequest(method, target, rdr)
		if token != "" {
			req.Header.Set("Authorization", "Bearer "+token)
		}
		rr := httptest.NewRecorder()
		handler.ServeHTTP(rr, req)
		return rr
	}

	// 1. UI hygiene check
	uiResp := doReq(http.MethodGet, "/v1/music-ui", nil, "")
	if uiResp.Code != http.StatusOK {
		t.Fatalf("expected 200 for /v1/music-ui, got %d", uiResp.Code)
	}
	uiHTML := uiResp.Body.String()
	if strings.Contains(uiHTML, ".stopPropagation(") {
		t.Fatalf("music_ui.html must not contain .stopPropagation(")
	}
	if strings.Contains(uiHTML, "scrollIntoView(") {
		t.Fatalf("music_ui.html must not contain scrollIntoView(")
	}
	if strings.Contains(uiHTML, "<script src=\"http") {
		t.Fatalf("music_ui.html must not reference external CDN scripts")
	}

	// 2. Unauthorized cover rejected
	unauth := doReq(http.MethodGet, "/v1/music/cover?site_id=s1&path=/Music/HOYO-MiX%20-%20Come%20Alive.mp3", nil, "")
	if unauth.Code != http.StatusUnauthorized {
		t.Fatalf("expected 401 for unauthorized cover, got %d", unauth.Code)
	}

	// 3. Bootstrap + ls + sync-scope
	boot := doReq(http.MethodPost, "/v1/music/bootstrap", map[string]any{
		"site_id":        "s1",
		"openlist_url":   olMock.URL + "/",
		"openlist_token": "tok",
	}, "music-secret")
	if boot.Code != http.StatusOK {
		t.Fatalf("bootstrap failed: %d %s", boot.Code, boot.Body.String())
	}

	syncResp := doReq(http.MethodPost, "/v1/music/sync-scope", map[string]any{
		"site_id":   "s1",
		"root_path": "/Music",
		"label":     "我的曲库",
	}, mKey)
	if syncResp.Code != http.StatusOK {
		t.Fatalf("sync-scope failed: %d %s", syncResp.Code, syncResp.Body.String())
	}

	// 4. Feed verifies 2 audio tracks (1 lossless FLAC, 1 MP3) and excludes .lrc
	feedResp := doReq(http.MethodGet, "/v1/music/feed?site_id=s1", nil, mKey)
	if feedResp.Code != http.StatusOK {
		t.Fatalf("feed failed: %d %s", feedResp.Code, feedResp.Body.String())
	}
	var feed struct {
		TotalCount    int              `json:"total_count"`
		LosslessCount int              `json:"lossless_count"`
		Tracks        []MusicTrackItem `json:"tracks"`
	}
	if err := json.Unmarshal(feedResp.Body.Bytes(), &feed); err != nil {
		t.Fatalf("decode feed: %v", err)
	}
	if feed.TotalCount != 2 || feed.LosslessCount != 1 {
		t.Fatalf("expected 2 tracks (1 lossless), got total=%d lossless=%d", feed.TotalCount, feed.LosslessCount)
	}

	// 5. Embedded ID3v2 cover extraction + disk cache HIT
	covURL := "/v1/music/cover?site_id=s1&path=/Music/HOYO-MiX%20-%20Come%20Alive.mp3&k=" + mKey
	c1 := doReq(http.MethodGet, covURL, nil, "")
	if c1.Code != http.StatusOK || c1.Header().Get("X-Glass-Cover-Cache") != "MISS" {
		t.Fatalf("expected cover MISS, got %d %q", c1.Code, c1.Header().Get("X-Glass-Cover-Cache"))
	}
	if _, err := jpeg.Decode(bytes.NewReader(c1.Body.Bytes())); err != nil {
		t.Fatalf("expected valid JPEG from ID3v2 APIC, got err=%v", err)
	}
	hitsBefore := coverHits.Load()
	c2 := doReq(http.MethodGet, covURL, nil, "")
	if c2.Code != http.StatusOK || c2.Header().Get("X-Glass-Cover-Cache") != "HIT" || coverHits.Load() != hitsBefore {
		t.Fatalf("expected disk cache HIT with zero upstream hit, got %d %q", c2.Code, c2.Header().Get("X-Glass-Cover-Cache"))
	}

	// 6. Sibling .lrc priority & bilingual translation merge
	lrcResp := doReq(http.MethodGet, "/v1/music/lyrics/resolve?site_id=s1&path=/Music/HOYO-MiX%20-%20Come%20Alive.mp3", nil, mKey)
	if lrcResp.Code != http.StatusOK || !strings.Contains(lrcResp.Body.String(), `"sibling_lrc"`) || !strings.Contains(lrcResp.Body.String(), "新闻开始播报") {
		t.Fatalf("expected sibling_lrc with bilingual translation, got %d %s", lrcResp.Code, lrcResp.Body.String())
	}

	// 7. Favorite toggle & custom playlist persistence & MeloX config persistence
	favOn := doReq(http.MethodPost, "/v1/music/favorite", map[string]any{
		"site_id":     "s1",
		"remote_path": "/Music/HOYO-MiX - Come Alive.mp3",
		"favorited":   true,
	}, mKey)
	if favOn.Code != http.StatusOK {
		t.Fatalf("favorite on failed: %d", favOn.Code)
	}
	plCreate := doReq(http.MethodPost, "/v1/music/playlists", map[string]any{
		"site_id":     "s1",
		"name":        "绝区零 OST",
		"track_paths": []string{"/Music/HOYO-MiX - Come Alive.mp3"},
	}, mKey)
	if plCreate.Code != http.StatusOK {
		t.Fatalf("playlist create failed: %d %s", plCreate.Code, plCreate.Body.String())
	}
	cfgSave := doReq(http.MethodPost, "/v1/music/melox-config", map[string]any{
		"automix_enabled":       true,
		"automix_crossfade_sec": 8.0,
		"replaygain_enabled":    true,
		"eq_preset":             "acg",
		"eq_bands":              []float64{2, 1.5, 0, -0.5, 0.5, 1.5, 2.5, 3, 2, 1.5},
		"lyrics_auto_fetch":     true,
		"lyrics_prefer_yrc":     true,
		"lyrics_show_translation": true,
		"lyrics_blur_inactive":  true,
	}, mKey)
	if cfgSave.Code != http.StatusOK {
		t.Fatalf("melox-config save failed: %d %s", cfgSave.Code, cfgSave.Body.String())
	}
}
