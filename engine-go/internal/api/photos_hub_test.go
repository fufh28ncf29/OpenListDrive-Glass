package api

import (
	"bytes"
	"context"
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

// makeTestJpegWithExif creates a real WxH JPEG with an embedded APP1 Exif header (Make, Model, Orientation).
func makeTestJpegWithExif(t *testing.T, w, h int, orient uint16, makeStr, modelStr string) []byte {
	t.Helper()
	img := image.NewRGBA(image.Rect(0, 0, w, h))
	for y := 0; y < h; y++ {
		for x := 0; x < w; x++ {
			img.SetRGBA(x, y, color.RGBA{R: uint8(x % 256), G: uint8(y % 256), B: 180, A: 255})
		}
	}
	var raw bytes.Buffer
	if err := jpeg.Encode(&raw, img, &jpeg.Options{Quality: 90}); err != nil {
		t.Fatalf("jpeg encode: %v", err)
	}
	jb := raw.Bytes()

	// Build minimal little-endian TIFF with 3 IFD0 entries: Make (0x010F), Model (0x0110), Orientation (0x0112)
	makeBytes := append([]byte(makeStr), 0)
	modelBytes := append([]byte(modelStr), 0)
	var tiff bytes.Buffer
	tiff.Write([]byte{'I', 'I'})
	_ = binary.Write(&tiff, binary.LittleEndian, uint16(42))
	_ = binary.Write(&tiff, binary.LittleEndian, uint32(8)) // IFD0 offset

	// IFD0 at offset 8: 2 bytes count + 3*12 bytes entries + 4 bytes nextIFD = 42 bytes -> data starts at 50
	makeOff := uint32(50)
	modelOff := makeOff + uint32(len(makeBytes))
	_ = binary.Write(&tiff, binary.LittleEndian, uint16(3))
	// Make
	_ = binary.Write(&tiff, binary.LittleEndian, uint16(0x010F))
	_ = binary.Write(&tiff, binary.LittleEndian, uint16(2))
	_ = binary.Write(&tiff, binary.LittleEndian, uint32(len(makeBytes)))
	_ = binary.Write(&tiff, binary.LittleEndian, makeOff)
	// Model
	_ = binary.Write(&tiff, binary.LittleEndian, uint16(0x0110))
	_ = binary.Write(&tiff, binary.LittleEndian, uint16(2))
	_ = binary.Write(&tiff, binary.LittleEndian, uint32(len(modelBytes)))
	_ = binary.Write(&tiff, binary.LittleEndian, modelOff)
	// Orientation
	_ = binary.Write(&tiff, binary.LittleEndian, uint16(0x0112))
	_ = binary.Write(&tiff, binary.LittleEndian, uint16(3))
	_ = binary.Write(&tiff, binary.LittleEndian, uint32(1))
	_ = binary.Write(&tiff, binary.LittleEndian, uint16(orient))
	_ = binary.Write(&tiff, binary.LittleEndian, uint16(0))
	// Next IFD = 0
	_ = binary.Write(&tiff, binary.LittleEndian, uint32(0))
	tiff.Write(makeBytes)
	tiff.Write(modelBytes)

	var app1 bytes.Buffer
	app1.Write([]byte("Exif\x00\x00"))
	app1.Write(tiff.Bytes())

	var out bytes.Buffer
	out.Write(jb[:2]) // SOI 0xFFD8
	out.Write([]byte{0xFF, 0xE1})
	_ = binary.Write(&out, binary.BigEndian, uint16(app1.Len()+2))
	out.Write(app1.Bytes())
	out.Write(jb[2:])
	return out.Bytes()
}

func TestPhotosHubEndToEndThumbExifAndHygiene(t *testing.T) {
	testImg := makeTestJpegWithExif(t, 1000, 600, 6, "Apple", "iPhone 17 Pro Max")
	var upstreamHits atomic.Int32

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
							{"name": "Photos", "is_dir": true, "size": 0},
						},
					},
				})
				return
			}
			_ = json.NewEncoder(w).Encode(map[string]any{
				"code": 200,
				"data": map[string]any{
					"content": []map[string]any{
						{"name": "IMG_20251224_180000.jpg", "is_dir": false, "size": int64(len(testImg)), "modified": "2025-12-24T18:00:00Z", "sign": "sig1"},
						{"name": "IMG_20251224_180000.MOV", "is_dir": false, "size": int64(2048000), "modified": "2025-12-24T18:00:00Z", "sign": "sig2"},
						{"name": "IMG_20261224_120000.jpg", "is_dir": false, "size": int64(len(testImg)), "modified": "2026-12-24T12:00:00Z", "sign": "sig3"},
					},
				},
			})
		case "/api/fs/get":
			_ = json.NewEncoder(w).Encode(map[string]any{
				"code": 200,
				"data": map[string]any{
					"raw_url": "http://" + r.Host + "/raw/photo.jpg",
					"thumb":   "",
					"sign":    "sig1",
				},
			})
		case "/raw/photo.jpg":
			upstreamHits.Add(1)
			w.Header().Set("Content-Type", "image/jpeg")
			if r.Header.Get("Range") != "" {
				w.WriteHeader(http.StatusPartialContent)
			}
			_, _ = w.Write(testImg)
		default:
			http.NotFound(w, r)
		}
	}))
	defer olMock.Close()

	store, err := db.Open(filepath.Join(t.TempDir(), "glass.db"))
	if err != nil {
		t.Fatalf("open db: %v", err)
	}
	defer store.Close()

	srv := New(store, "secret-tok")
	handler := srv.authMiddleware(srv.mux)
	pKey := srv.photosKey()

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

	// 1. Verify UI HTML hygiene (zero stopPropagation, zero scrollIntoView, zero external CDN scripts)
	uiResp := doReq(http.MethodGet, "/v1/photos-ui", nil, "")
	if uiResp.Code != http.StatusOK {
		t.Fatalf("expected 200 for /v1/photos-ui, got %d", uiResp.Code)
	}
	uiHTML := uiResp.Body.String()
	if strings.Contains(uiHTML, ".stopPropagation(") {
		t.Fatalf("photos_ui.html must not contain .stopPropagation(")
	}
	if strings.Contains(uiHTML, "scrollIntoView(") {
		t.Fatalf("photos_ui.html must not contain scrollIntoView(")
	}
	if strings.Contains(uiHTML, "<script src=\"http") {
		t.Fatalf("photos_ui.html must be 100%% self-contained with zero external CDN scripts")
	}

	// 2. Verify unauthorized thumb request is rejected
	unauth := doReq(http.MethodGet, "/v1/photos/thumb?site_id=s1&path=/Photos/IMG_20251224_180000.jpg", nil, "")
	if unauth.Code != http.StatusUnauthorized {
		t.Fatalf("expected 401 for unauthorized thumb, got %d", unauth.Code)
	}

	// 3. Bootstrap OpenList session & sync explicit /Photos scope
	boot := doReq(http.MethodPost, "/v1/photos/bootstrap", map[string]any{
		"site_id":        "s1",
		"openlist_url":   olMock.URL,
		"openlist_token": "ol-tok",
	}, "secret-tok")
	if boot.Code != http.StatusOK {
		t.Fatalf("bootstrap failed: %d %s", boot.Code, boot.Body.String())
	}

	ls := doReq(http.MethodPost, "/v1/photos/openlist/ls", map[string]any{
		"site_id":  "s1",
		"dir_path": "/",
	}, pKey)
	if ls.Code != http.StatusOK || !strings.Contains(ls.Body.String(), `"Photos"`) {
		t.Fatalf("openlist/ls failed: %d %s", ls.Code, ls.Body.String())
	}

	syncResp := doReq(http.MethodPost, "/v1/photos/sync-scope", map[string]any{
		"site_id":   "s1",
		"root_path": "/Photos",
		"label":     "我的相册",
	}, pKey)
	if syncResp.Code != http.StatusOK {
		t.Fatalf("sync-scope failed: %d %s", syncResp.Code, syncResp.Body.String())
	}

	// 4. Verify feed pairs Live Photo (.MOV hidden & attached to .jpg) and honors favorites
	feedResp := doReq(http.MethodGet, "/v1/photos/feed?site_id=s1", nil, pKey)
	if feedResp.Code != http.StatusOK {
		t.Fatalf("feed failed: %d %s", feedResp.Code, feedResp.Body.String())
	}
	var feed struct {
		TotalCount int             `json:"total_count"`
		Items      []PhotoFeedItem `json:"items"`
	}
	if err := json.Unmarshal(feedResp.Body.Bytes(), &feed); err != nil {
		t.Fatalf("decode feed: %v", err)
	}
	if feed.TotalCount != 2 {
		t.Fatalf("expected 2 items after Live Photo pairing, got %d", feed.TotalCount)
	}
	foundLive := false
	for _, it := range feed.Items {
		if it.IsLivePhoto && strings.HasSuffix(it.PairedVideoPath, ".MOV") {
			foundLive = true
		}
	}
	if !foundLive {
		t.Fatalf("expected paired Live Photo item in feed: %+v", feed.Items)
	}

	// 5. Verify server-side resized thumbnail applies EXIF Orientation 6 (1000x600 -> portrait height > width!) & caches on disk
	thumbURL := "/v1/photos/thumb?site_id=s1&path=/Photos/IMG_20251224_180000.jpg&w=300&k=" + pKey
	t1 := doReq(http.MethodGet, thumbURL, nil, "")
	if t1.Code != http.StatusOK {
		t.Fatalf("thumb miss request failed: %d %s", t1.Code, t1.Body.String())
	}
	if t1.Header().Get("X-Glass-Thumb-Cache") != "MISS" {
		t.Fatalf("expected MISS on first thumb fetch, got %q", t1.Header().Get("X-Glass-Thumb-Cache"))
	}
	decoded, err := jpeg.Decode(bytes.NewReader(t1.Body.Bytes()))
	if err != nil {
		t.Fatalf("decode returned jpeg thumb: %v", err)
	}
	if decoded.Bounds().Dy() <= decoded.Bounds().Dx() {
		t.Fatalf("expected Orientation 6 rotation to produce portrait thumbnail, got %dx%d", decoded.Bounds().Dx(), decoded.Bounds().Dy())
	}
	if decoded.Bounds().Dx() > 300 {
		t.Fatalf("expected resized width <= 300, got %d", decoded.Bounds().Dx())
	}

	hitsBefore := upstreamHits.Load()
	t2 := doReq(http.MethodGet, thumbURL, nil, "")
	if t2.Code != http.StatusOK || t2.Header().Get("X-Glass-Thumb-Cache") != "HIT" {
		t.Fatalf("expected disk cache HIT on second thumb fetch, got %d %q", t2.Code, t2.Header().Get("X-Glass-Thumb-Cache"))
	}
	if upstreamHits.Load() != hitsBefore {
		t.Fatalf("disk cache HIT should not hit upstream server")
	}

	// 6. Verify 64 KiB EXIF Range extraction
	exifResp := doReq(http.MethodGet, "/v1/photos/exif?site_id=s1&path=/Photos/IMG_20251224_180000.jpg", nil, pKey)
	if exifResp.Code != http.StatusOK {
		t.Fatalf("exif failed: %d %s", exifResp.Code, exifResp.Body.String())
	}
	var ex PhotoExifInfo
	if err := json.Unmarshal(exifResp.Body.Bytes(), &ex); err != nil {
		t.Fatalf("decode exif: %v", err)
	}
	if ex.CameraSummary != "Apple iPhone 17 Pro Max" || ex.Orientation != 6 {
		t.Fatalf("unexpected exif summary=%q orient=%d", ex.CameraSummary, ex.Orientation)
	}

	// 7. Verify favorite toggle persists (SetFavorite Deleted = !Favorited) and reflects in /v1/photos/feed
	favOn := doReq(http.MethodPost, "/v1/photos/favorite", map[string]any{
		"site_id":     "s1",
		"remote_path": "/Photos/IMG_20251224_180000.jpg",
		"favorited":   true,
	}, pKey)
	if favOn.Code != http.StatusOK {
		t.Fatalf("favorite on failed: %d %s", favOn.Code, favOn.Body.String())
	}
	favFeed := doReq(http.MethodGet, "/v1/photos/feed?site_id=s1&kind=favorites", nil, pKey)
	if favFeed.Code != http.StatusOK || !strings.Contains(favFeed.Body.String(), `"total_count":1`) {
		t.Fatalf("expected 1 favorited photo, got %d %s", favFeed.Code, favFeed.Body.String())
	}
	favOff := doReq(http.MethodPost, "/v1/photos/favorite", map[string]any{
		"site_id":     "s1",
		"remote_path": "/Photos/IMG_20251224_180000.jpg",
		"favorited":   false,
	}, pKey)
	if favOff.Code != http.StatusOK {
		t.Fatalf("favorite off failed: %d %s", favOff.Code, favOff.Body.String())
	}
	favFeed2 := doReq(http.MethodGet, "/v1/photos/feed?site_id=s1&kind=favorites", nil, pKey)
	if favFeed2.Code != http.StatusOK || !strings.Contains(favFeed2.Body.String(), `"total_count":0`) {
		t.Fatalf("expected 0 favorited photos after unfavorite, got %d %s", favFeed2.Code, favFeed2.Body.String())
	}
}

func TestPhotosHEICGuardEmbeddedThumbAndLivePhotoStrictPairing(t *testing.T) {
	// 1. Raw HEIC (`ftypheic`/`ftypmif1`) MUST NOT pass isLikelyBrowserImage (prevents Windows/Android broken tiles!)
	rawHeic := append([]byte{0x00, 0x00, 0x00, 0x18, 'f', 't', 'y', 'p', 'h', 'e', 'i', 'c', 0, 0, 0, 0}, make([]byte, 64)...)
	if isLikelyBrowserImage(rawHeic) {
		t.Fatalf("isLikelyBrowserImage must reject raw HEIC bytes so they are never cached raw for Chromium WebViews")
	}
	rawAvif := append([]byte{0x00, 0x00, 0x00, 0x18, 'f', 't', 'y', 'p', 'a', 'v', 'i', 'f', 0, 0, 0, 0}, make([]byte, 64)...)
	if !isLikelyBrowserImage(rawAvif) {
		t.Fatalf("isLikelyBrowserImage should still allow AVIF")
	}

	// 2. Pure-Go embedded EXIF JPEG extraction inside ISO BMFF HEIC container (zero-FFmpeg fallback!)
	embedded := makeTestJpegWithExif(t, 400, 300, 1, "Apple", "iPhone 16 Pro")
	syntheticHeic := append(append([]byte{0x00, 0x00, 0x00, 0x18, 'f', 't', 'y', 'p', 'h', 'e', 'i', 'c'}, make([]byte, 32)...), embedded...)
	thumb, ok := extractEmbeddedExifJpeg(syntheticHeic, 300)
	if !ok || len(thumb) < 128 {
		t.Fatalf("expected extractEmbeddedExifJpeg to recover embedded preview from HEIC container")
	}
	if _, err := jpeg.Decode(bytes.NewReader(thumb)); err != nil {
		t.Fatalf("extracted embedded HEIC thumb must be valid JPEG: %v", err)
	}
	ex := parseJpegExifHeader(syntheticHeic)
	if ex.CameraSummary != "Apple iPhone 16 Pro" {
		t.Fatalf("expected HEIC EXIF parser to read Apple iPhone 16 Pro, got %+v", ex)
	}

	// 3. Strict Live Photo pairing: exact paired_video_name/sign/size, NO cross-day or >20MiB false video pairing!
	store, err := db.Open(filepath.Join(t.TempDir(), "glass-lp.db"))
	if err != nil {
		t.Fatalf("open db: %v", err)
	}
	defer store.Close()

	ctx := context.Background()
	_ = store.UpsertScope(ctx, db.LibraryScope{
		ScopeID: "ph1", SiteID: "s1", RootPath: "/Album", Kind: "photos", Label: "Album",
	})
	_ = store.UpsertIndexedFiles(ctx, []db.IndexedFile{
		// True Live Photo pair (same dir, same stem, <=20MiB, same timestamp)
		{SiteID: "s1", DirPath: "/", RemotePath: "/Album/2025/IMG_1001.HEIC", Name: "IMG_1001.HEIC", Size: 2_000_000, Modified: 1735000000, Sign: "sig_heic"},
		{SiteID: "s1", DirPath: "/", RemotePath: "/Album/2025/IMG_1001.MOV", Name: "IMG_1001.MOV", Size: 3_500_000, Modified: 1735000002, Sign: "sig_mov"},
		// Same stem IMG_1001 in a DIFFERENT folder -> must NOT cross-pair even though stale DirPath="/"!
		{SiteID: "s1", DirPath: "/", RemotePath: "/Album/2024/IMG_1001.JPG", Name: "IMG_1001.JPG", Size: 1_500_000, Modified: 1735000000, Sign: "sig_other"},
		// Unrelated standalone 35 MiB video sharing a stem -> must stay a separate video!
		{SiteID: "s1", DirPath: "/Album/2025", RemotePath: "/Album/2025/IMG_2002.JPG", Name: "IMG_2002.JPG", Size: 1_000_000, Modified: 1735000000, Sign: "sig_j2"},
		{SiteID: "s1", DirPath: "/Album/2025", RemotePath: "/Album/2025/IMG_2002.MOV", Name: "IMG_2002.MOV", Size: 35_000_000, Modified: 1735000000, Sign: "sig_bigvid"},
	})

	srv := New(store, "tok")
	handler := srv.authMiddleware(srv.mux)
	req := httptest.NewRequest(http.MethodGet, "/v1/photos/feed?site_id=s1", nil)
	req.Header.Set("Authorization", "Bearer "+srv.photosKey())
	rr := httptest.NewRecorder()
	handler.ServeHTTP(rr, req)
	if rr.Code != http.StatusOK {
		t.Fatalf("feed failed: %d %s", rr.Code, rr.Body.String())
	}
	var feed struct {
		Items []PhotoFeedItem `json:"items"`
	}
	if err := json.Unmarshal(rr.Body.Bytes(), &feed); err != nil {
		t.Fatalf("decode feed: %v", err)
	}
	if len(feed.Items) != 4 {
		t.Fatalf("expected 4 items (1 paired Live Photo + 1 other-dir JPG + 1 JPG + 1 standalone 35MB MOV), got %d: %+v", len(feed.Items), feed.Items)
	}
	for _, it := range feed.Items {
		switch it.RemotePath {
		case "/Album/2025/IMG_1001.HEIC":
			if !it.IsLivePhoto || it.PairedVideoPath != "/Album/2025/IMG_1001.MOV" || it.PairedVideoName != "IMG_1001.MOV" || it.PairedVideoSign != "sig_mov" || it.PairedVideoSize != 3_500_000 {
				t.Fatalf("Live Photo missing exact paired video metadata: %+v", it)
			}
		case "/Album/2024/IMG_1001.JPG":
			if it.IsLivePhoto {
				t.Fatalf("other-directory JPG must NOT cross-pair with 2025 MOV even when stale DirPath='/': %+v", it)
			}
		case "/Album/2025/IMG_2002.JPG":
			if it.IsLivePhoto {
				t.Fatalf("35 MiB standalone MOV must NOT be mis-paired as Live Photo: %+v", it)
			}
		}
	}
}
