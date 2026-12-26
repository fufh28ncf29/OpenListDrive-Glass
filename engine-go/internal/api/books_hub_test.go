package api

import (
	"archive/zip"
	"bytes"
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

func makeTestEpubWithCover(t *testing.T) []byte {
	t.Helper()
	img := image.NewRGBA(image.Rect(0, 0, 120, 180))
	for y := 0; y < 180; y++ {
		for x := 0; x < 120; x++ {
			img.SetRGBA(x, y, color.RGBA{R: 56, G: 89, B: 112, A: 255})
		}
	}
	var jpg bytes.Buffer
	if err := jpeg.Encode(&jpg, img, &jpeg.Options{Quality: 85}); err != nil {
		t.Fatalf("encode cover: %v", err)
	}

	var buf bytes.Buffer
	zw := zip.NewWriter(&buf)
	writeEntry := func(name string, data []byte) {
		f, err := zw.Create(name)
		if err != nil {
			t.Fatal(err)
		}
		_, _ = f.Write(data)
	}
	writeEntry("META-INF/container.xml", []byte(`<?xml version="1.0"?><container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container"><rootfiles><rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/></rootfiles></container>`))
	writeEntry("OEBPS/content.opf", []byte(`<?xml version="1.0"?><package xmlns="http://www.idpf.org/2007/opf"><metadata><meta name="cover" content="cov-img"/></metadata><manifest><item id="cov-img" href="images/cover.jpg" media-type="image/jpeg" properties="cover-image"/></manifest></package>`))
	writeEntry("OEBPS/images/cover.jpg", jpg.Bytes())
	_ = zw.Close()
	return buf.Bytes()
}

func TestBooksHubEndToEndEpubCoverLegadoArtworkAndHygiene(t *testing.T) {
	epubBytes := makeTestEpubWithCover(t)
	var epubHits atomic.Int32

	olMock := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/api/fs/list":
			var req map[string]any
			_ = json.NewDecoder(r.Body).Decode(&req)
			p, _ := req["path"].(string)
			if p == "/" {
				_ = json.NewEncoder(w).Encode(map[string]any{
					"code": 200,
					"data": map[string]any{"content": []map[string]any{{"name": "Books", "is_dir": true, "size": 0}}},
				})
				return
			}
			_ = json.NewEncoder(w).Encode(map[string]any{
				"code": 200,
				"data": map[string]any{
					"content": []map[string]any{
						{"name": "长夜里的灯 - 林深.epub", "is_dir": false, "size": int64(len(epubBytes)), "modified": "2026-12-20T10:00:00Z", "sign": "bs1"},
						{"name": "群星沉默时 - 沈清.pdf", "is_dir": false, "size": int64(5120000), "modified": "2026-12-21T10:00:00Z", "sign": "bs2"},
					},
				},
			})
		case "/api/fs/get":
			_ = json.NewEncoder(w).Encode(map[string]any{"code": 200, "data": map[string]any{"raw_url": "http://" + r.Host + "/raw/book.epub", "sign": "bs1"}})
		case "/raw/book.epub":
			epubHits.Add(1)
			w.Header().Set("Content-Type", "application/epub+zip")
			_, _ = w.Write(epubBytes)
		default:
			http.NotFound(w, r)
		}
	}))
	defer olMock.Close()

	store, err := db.Open(filepath.Join(t.TempDir(), "glass-books.db"))
	if err != nil {
		t.Fatalf("open db: %v", err)
	}
	defer store.Close()

	srv := New(store, "books-secret")
	handler := srv.authMiddleware(srv.mux)
	bKey := srv.booksKey()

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
	uiResp := doReq(http.MethodGet, "/v1/books-ui", nil, "")
	if uiResp.Code != http.StatusOK {
		t.Fatalf("expected 200 for /v1/books-ui, got %d", uiResp.Code)
	}
	uiHTML := uiResp.Body.String()
	if strings.Contains(uiHTML, ".stopPropagation(") {
		t.Fatalf("books_ui.html must not contain .stopPropagation(")
	}
	if strings.Contains(uiHTML, "scrollIntoView(") {
		t.Fatalf("books_ui.html must not contain scrollIntoView(")
	}
	if strings.Contains(uiHTML, "<script src=\"http") {
		t.Fatalf("books_ui.html must not reference external CDN scripts")
	}

	// 2. Unauthorized cover rejected
	unauth := doReq(http.MethodGet, "/v1/books/cover?site_id=s1&path=/Books/test.epub", nil, "")
	if unauth.Code != http.StatusUnauthorized {
		t.Fatalf("expected 401 for unauthorized cover, got %d", unauth.Code)
	}

	// 3. Bootstrap + sync-scope + feed
	boot := doReq(http.MethodPost, "/v1/books/bootstrap", map[string]any{
		"site_id":        "s1",
		"openlist_url":   olMock.URL + "/",
		"openlist_token": "tok",
	}, "books-secret")
	if boot.Code != http.StatusOK {
		t.Fatalf("bootstrap failed: %d %s", boot.Code, boot.Body.String())
	}

	syncResp := doReq(http.MethodPost, "/v1/books/sync-scope", map[string]any{
		"site_id":   "s1",
		"root_path": "/Books",
		"label":     "我的书库",
	}, bKey)
	if syncResp.Code != http.StatusOK {
		t.Fatalf("sync-scope failed: %d %s", syncResp.Code, syncResp.Body.String())
	}

	feedResp := doReq(http.MethodGet, "/v1/books/feed?site_id=s1", nil, bKey)
	if feedResp.Code != http.StatusOK || !strings.Contains(feedResp.Body.String(), `"total_count":2`) {
		t.Fatalf("feed expected 2 books, got %d %s", feedResp.Code, feedResp.Body.String())
	}

	// 4. Real EPUB embedded cover extraction + disk cache HIT
	epubCoverURL := "/v1/books/cover?site_id=s1&path=/Books/%E9%95%BF%E5%A4%9C%E9%87%8C%E7%9A%84%E7%81%AF%20-%20%E6%9E%97%E6%B7%B1.epub&k=" + bKey
	c1 := doReq(http.MethodGet, epubCoverURL, nil, "")
	if c1.Code != http.StatusOK || c1.Header().Get("X-Glass-Book-Cover") != "MISS" {
		t.Fatalf("expected EPUB cover MISS, got %d %q", c1.Code, c1.Header().Get("X-Glass-Book-Cover"))
	}
	if _, err := jpeg.Decode(bytes.NewReader(c1.Body.Bytes())); err != nil {
		t.Fatalf("expected decoded JPEG from EPUB cover, got %v", err)
	}
	hitsBefore := epubHits.Load()
	c2 := doReq(http.MethodGet, epubCoverURL, nil, "")
	if c2.Code != http.StatusOK || c2.Header().Get("X-Glass-Book-Cover") != "HIT" || epubHits.Load() != hitsBefore {
		t.Fatalf("expected disk cache HIT with zero upstream hits, got %d %q", c2.Code, c2.Header().Get("X-Glass-Book-Cover"))
	}

	// 5. Fallback Aminark/legado-ios procedural SVG cover for coverless PDF/TXT
	pdfCoverURL := "/v1/books/cover?site_id=s1&path=/Books/%E7%BE%A4%E6%98%9F%E6%B2%89%E9%BB%98%E6%97%B6%20-%20%E6%B2%88%E6%B8%85.pdf&k=" + bKey
	pc := doReq(http.MethodGet, pdfCoverURL, nil, "")
	if pc.Code != http.StatusOK || !strings.Contains(pc.Header().Get("Content-Type"), "image/svg+xml") || !strings.Contains(pc.Body.String(), "<svg") {
		t.Fatalf("expected legado-ios procedural SVG cover, got %d ct=%q", pc.Code, pc.Header().Get("Content-Type"))
	}

	// 6. Progress & favorite persistence
	prog := doReq(http.MethodPost, "/v1/books/progress", map[string]any{
		"site_id":     "s1",
		"remote_path": "/Books/长夜里的灯 - 林深.epub",
		"fraction":    0.42,
		"cfi":         "epubcfi(/6/4!/4/2/1:0)",
	}, bKey)
	if prog.Code != http.StatusOK {
		t.Fatalf("progress failed: %d", prog.Code)
	}
	fav := doReq(http.MethodPost, "/v1/books/favorite", map[string]any{
		"site_id":     "s1",
		"remote_path": "/Books/长夜里的灯 - 林深.epub",
		"favorited":   true,
	}, bKey)
	if fav.Code != http.StatusOK {
		t.Fatalf("favorite failed: %d", fav.Code)
	}
	feed2 := doReq(http.MethodGet, "/v1/books/feed?site_id=s1", nil, bKey)
	if !strings.Contains(feed2.Body.String(), `"reading_count":1`) || !strings.Contains(feed2.Body.String(), `"is_favorite":true`) {
		t.Fatalf("expected updated reading_count=1 & is_favorite=true in feed: %s", feed2.Body.String())
	}
}
