package api

import (
	"bytes"
	"encoding/json"
	"fmt"
	"image"
	"image/color"
	"image/jpeg"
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

func TestCinemaHubSeriesCollapseMultiVersionIsolationAndRichScrape(t *testing.T) {
	store, err := db.Open(filepath.Join(t.TempDir(), "cinema-hub.db"))
	if err != nil {
		t.Fatal(err)
	}
	defer store.Close()

	const siteID = "site-1"

	// 1. Mock TMDB server verifying:
	//    - TV search -> Rich Details (ClearLogo + Backdrop + Credits) -> Season 1 & 2 Stills
	//    - Self-shot video NEVER triggers any TMDB query!
	tmdbHits := 0
	mockTMDB := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		tmdbHits++
		q := r.URL.Query().Get("query")
		if strings.Contains(q, "IMG_2026") || strings.Contains(q, "自摄") {
			t.Errorf("self-shot video MUST NEVER query TMDB, got query=%q", q)
		}
		w.Header().Set("Content-Type", "application/json")
		switch {
		case r.URL.Path == "/configuration":
			_ = json.NewEncoder(w).Encode(map[string]any{"images": map[string]any{"base_url": "https://image.tmdb.org/t/p/"}})
		case r.URL.Path == "/search/tv":
			_ = json.NewEncoder(w).Encode(map[string]any{
				"results": []map[string]any{{
					"id": 100757, "name": "好想做一次", "original_name": "Never Have I Ever",
					"first_air_date": "2020-04-27", "vote_average": 8.1,
					"overview": "美剧校园喜剧", "poster_path": "/nhie_poster.jpg", "backdrop_path": "/nhie_bg.jpg",
				}},
			})
		case r.URL.Path == "/tv/100757":
			_ = json.NewEncoder(w).Encode(map[string]any{
				"id": 100757, "name": "好想做一次", "original_name": "Never Have I Ever",
				"tagline": "青春不设限", "overview": "印度裔美国少女迪薇的高中成长喜剧。",
				"vote_average": 8.1, "first_air_date": "2020-04-27",
				"episode_run_time": []int{30}, "number_of_seasons": 4,
				"poster_path": "/nhie_poster.jpg", "backdrop_path": "/nhie_bg.jpg",
				"genres": []map[string]any{{"name": "喜剧"}, {"name": "剧情"}},
				"credits": map[string]any{
					"cast": []map[string]any{
						{"name": "麦特里伊·拉玛克里斯南", "character": "Devi", "profile_path": "/cast1.jpg"},
						{"name": "普娜·贾甘纳坦", "character": "Nalini", "profile_path": "/cast2.jpg"},
					},
				},
				"images": map[string]any{
					"logos": []map[string]any{
						{"file_path": "/nhie_logo_zh.png", "iso_639_1": "zh", "width": 500},
					},
				},
			})
		case r.URL.Path == "/tv/100757/season/1":
			_ = json.NewEncoder(w).Encode(map[string]any{
				"episodes": []map[string]any{
					{"season_number": 1, "episode_number": 1, "name": "试播集", "overview": "新学年开始了。", "still_path": "/s1e1_still.jpg", "air_date": "2020-04-27", "runtime": 30, "vote_average": 7.8},
					{"season_number": 1, "episode_number": 2, "name": "和帕克斯顿约会", "overview": "迪薇制定了大胆计划。", "still_path": "/s1e2_still.jpg", "air_date": "2020-04-27", "runtime": 29, "vote_average": 8.0},
				},
			})
		case r.URL.Path == "/tv/100757/season/2":
			_ = json.NewEncoder(w).Encode(map[string]any{
				"episodes": []map[string]any{
					{"season_number": 2, "episode_number": 1, "name": "第二季序幕", "overview": "三角恋情升级。", "still_path": "/s2e1_still.jpg", "air_date": "2021-07-15", "runtime": 31, "vote_average": 8.2},
					{"season_number": 2, "episode_number": 2, "name": "秘密派对", "overview": "意外的派对风波。", "still_path": "/s2e2_still.jpg", "air_date": "2021-07-15", "runtime": 28, "vote_average": 7.9},
				},
			})
		case r.URL.Path == "/search/movie":
			_ = json.NewEncoder(w).Encode(map[string]any{
				"results": []map[string]any{{
					"id": 157336, "title": "星际穿越", "original_title": "Interstellar",
					"release_date": "2014-11-05", "vote_average": 8.6,
					"overview": "穿越虫洞拯救人类。", "poster_path": "/inter_poster.jpg", "backdrop_path": "/inter_bg.jpg",
				}},
			})
		case r.URL.Path == "/movie/157336":
			_ = json.NewEncoder(w).Encode(map[string]any{
				"id": 157336, "title": "星际穿越", "original_title": "Interstellar",
				"tagline": "人类生于地球，但绝不应止步于此。", "overview": "穿越虫洞拯救人类。",
				"vote_average": 8.6, "release_date": "2014-11-05", "runtime": 169,
				"poster_path": "/inter_poster.jpg", "backdrop_path": "/inter_bg.jpg",
				"genres": []map[string]any{{"name": "科幻"}, {"name": "冒险"}},
				"credits": map[string]any{
					"cast": []map[string]any{{"name": "马修·麦康纳", "character": "Cooper", "profile_path": "/matt.jpg"}},
				},
				"images": map[string]any{"logos": []map[string]any{{"file_path": "/inter_logo.png", "iso_639_1": "en"}}},
			})
		default:
			w.WriteHeader(404)
		}
	}))
	defer mockTMDB.Close()

	srv := New(store, "master-secret-token")
	port, err := srv.Start(0)
	if err != nil {
		t.Fatal(err)
	}
	defer srv.Close()
	base := fmt.Sprintf("http://127.0.0.1:%d", port)
	cKey := srv.cinemaKey()

	doReq := func(method, p, auth string, body any) *http.Response {
		t.Helper()
		var rdr *bytes.Reader
		if body != nil {
			b, _ := json.Marshal(body)
			rdr = bytes.NewReader(b)
		} else {
			rdr = bytes.NewReader(nil)
		}
		req, _ := http.NewRequest(method, base+p, rdr)
		if body != nil {
			req.Header.Set("Content-Type", "application/json")
		}
		if auth != "" {
			req.Header.Set("Authorization", "Bearer "+auth)
		}
		resp, err := http.DefaultClient.Do(req)
		if err != nil {
			t.Fatal(err)
		}
		return resp
	}

	// 2. Verify /v1/cinema-ui serves HTML & auth middleware enforces cinemaKey
	uiResp := doReq(http.MethodGet, "/v1/cinema-ui", "", nil)
	if uiResp.StatusCode != 200 {
		t.Fatalf("expected 200 for /v1/cinema-ui, got %d", uiResp.StatusCode)
	}
	if strings.Contains(string(cinemaPage), `onclick="event.stopPropagation()"`) {
		t.Fatalf("cinema_ui.html must NOT attach inline stopPropagation on .modal (breaks document click delegation!)")
	}
	uiResp.Body.Close()

	unauth := doReq(http.MethodGet, "/v1/cinema/home?site_id="+siteID, "wrong-key", nil)
	if unauth.StatusCode != 401 {
		t.Fatalf("expected 401 for wrong cinema key, got %d", unauth.StatusCode)
	}
	unauth.Body.Close()

	// 3. Seed 3 scopes + 20 TV episodes (2 seasons) + 2 movie versions + 1 self-shot video with sidecar poster!
	var files []db.IndexedFile
	for s := 1; s <= 2; s++ {
		dir := fmt.Sprintf("/TV/[好想做一次][全1-4季]/好想做一次S%02d", s)
		for ep := 1; ep <= 10; ep++ {
			name := fmt.Sprintf("好想做一次S%02dE%02d.mp4", s, ep)
			files = append(files, db.IndexedFile{
				SiteID: siteID, DirPath: dir, RemotePath: dir + "/" + name, Name: name, Size: 800 * 1024 * 1024,
			})
		}
	}
	files = append(files,
		db.IndexedFile{SiteID: siteID, DirPath: "/Movies", RemotePath: "/Movies/Interstellar.2014.2160p.UHD.BluRay.REMUX.DV.Atmos.mkv", Name: "Interstellar.2014.2160p.UHD.BluRay.REMUX.DV.Atmos.mkv", Size: 78 * 1024 * 1024 * 1024},
		db.IndexedFile{SiteID: siteID, DirPath: "/Movies", RemotePath: "/Movies/Interstellar.2014.1080p.WEB-DL.mkv", Name: "Interstellar.2014.1080p.WEB-DL.mkv", Size: 8 * 1024 * 1024 * 1024},
		db.IndexedFile{SiteID: siteID, DirPath: "/Camera/2026", RemotePath: "/Camera/2026/IMG_20261225_Trip.MOV", Name: "IMG_20261225_Trip.MOV", Size: 500 * 1024 * 1024},
		db.IndexedFile{SiteID: siteID, DirPath: "/Camera/2026", RemotePath: "/Camera/2026/IMG_20261225_Trip-poster.jpg", Name: "IMG_20261225_Trip-poster.jpg", Size: 120 * 1024},
	)

	bootResp := doReq(http.MethodPost, "/v1/cinema/bootstrap", srv.Token, map[string]any{
		"site_id":      siteID,
		"openlist_url": "http://127.0.0.1:5244",
		"scopes": []map[string]any{
			{"root_path": "/TV", "kind": "tv", "label": "美剧"},
			{"root_path": "/Movies", "kind": "movie", "label": "电影"},
			{"root_path": "/Camera", "kind": "video_personal", "label": "自摄相册"},
		},
		"scraper_config": map[string]any{
			"tmdb_api_key":      "test-v3-key",
			"tmdb_api_base":     mockTMDB.URL,
			"tmdb_image_base":   "https://image.tmdb.org/t/p/w500",
			"default_writeback": false,
		},
		"files": files,
	})
	if bootResp.StatusCode != 200 {
		t.Fatalf("bootstrap failed: %d", bootResp.StatusCode)
	}
	bootResp.Body.Close()

	// 4. Verify BEFORE scraping: 20 TV episodes ALREADY collapse into 1 SINGLE TV poster card, 2 movie files collapse into 1 movie card, and personal video stays isolated!
	homeResp := doReq(http.MethodGet, "/v1/cinema/home?site_id="+siteID, cKey, nil)
	var homeBefore struct {
		Shows    []CinemaCard `json:"shows"`
		Movies   []CinemaCard `json:"movies"`
		Personal []CinemaCard `json:"personal"`
		UHDHDR   []CinemaCard `json:"uhd_hdr"`
	}
	if err := json.NewDecoder(homeResp.Body).Decode(&homeBefore); err != nil {
		t.Fatal(err)
	}
	homeResp.Body.Close()
	if len(homeBefore.Shows) != 1 || homeBefore.Shows[0].SeasonsCount != 2 || homeBefore.Shows[0].EpisodesCount != 20 {
		t.Fatalf("expected 1 collapsed TV series with 2 seasons & 20 episodes, got: %+v", homeBefore.Shows)
	}
	if len(homeBefore.Movies) != 1 || homeBefore.Movies[0].VersionsCount != 2 || !homeBefore.Movies[0].IsUHDHDR {
		t.Fatalf("expected 1 collapsed movie with 2 versions & UHD/HDR flag, got: %+v", homeBefore.Movies)
	}
	if len(homeBefore.Personal) != 1 || homeBefore.Personal[0].SidecarPoster != "/Camera/2026/IMG_20261225_Trip-poster.jpg" {
		t.Fatalf("expected 1 isolated self-shot video with paired sidecar poster, got: %+v", homeBefore.Personal)
	}

	// 5. Run series-deduplicated Rich Scrape (populates ClearLogo, Backdrop, Cast, and Season Episode 16:9 Stills!)
	scrapeResp := doReq(http.MethodPost, "/v1/cinema/scrape-rich", cKey, map[string]any{
		"site_id":   siteID,
		"writeback": false,
	})
	var scrapeOut struct {
		ScrapedSeries   int `json:"scraped_series"`
		ScrapedEpisodes int `json:"scraped_episodes"`
		SkippedPersonal int `json:"skipped_personal"`
	}
	if err := json.NewDecoder(scrapeResp.Body).Decode(&scrapeOut); err != nil {
		t.Fatal(err)
	}
	scrapeResp.Body.Close()
	if scrapeOut.ScrapedSeries != 2 || scrapeOut.ScrapedEpisodes != 4 || scrapeOut.SkippedPersonal != 1 {
		t.Fatalf("unexpected scrape-rich result: %+v (tmdbHits=%d)", scrapeOut, tmdbHits)
	}

	// 6. Verify Infuse Series Detail returns ClearLogo, Cast & Crew, Season Tabs, and merged 16:9 Episode Stills!
	detResp := doReq(http.MethodGet, "/v1/cinema/detail?site_id="+siteID+"&series_key=tmdb:tv:100757", cKey, nil)
	if detResp.StatusCode != 200 {
		t.Fatalf("expected 200 for scraped series detail, got %d", detResp.StatusCode)
	}
	var detOut struct {
		Detail CinemaCard `json:"detail"`
	}
	if err := json.NewDecoder(detResp.Body).Decode(&detOut); err != nil {
		t.Fatal(err)
	}
	detResp.Body.Close()
	d := detOut.Detail
	if d.Title != "好想做一次" || !strings.HasSuffix(d.LogoURL, "/nhie_logo_zh.png") || len(d.Cast) != 2 {
		t.Fatalf("missing ClearLogo or Cast on series detail: title=%q logo=%q cast=%d", d.Title, d.LogoURL, len(d.Cast))
	}
	if len(d.Seasons) != 2 || len(d.Seasons[0].Episodes) != 10 {
		t.Fatalf("expected 2 seasons with 10 episodes each, got %d seasons", len(d.Seasons))
	}
	ep1 := d.Seasons[0].Episodes[0]
	if ep1.Title != "试播集" || !strings.HasSuffix(ep1.StillURL, "/s1e1_still.jpg") {
		t.Fatalf("expected merged TMDB episode still & title on S01E01, got: %+v", ep1)
	}
	if d.NextUp == nil || d.NextUp.EpisodeNum != 1 {
		t.Fatalf("expected initial NextUp = S01E01, got: %+v", d.NextUp)
	}

	// 7. Mark S01E01 watched -> verify Infuse NextUp advances to S01E02 and UnwatchedCount drops 20 -> 19!
	wResp := doReq(http.MethodPost, "/v1/cinema/watched", cKey, map[string]any{
		"site_id":     siteID,
		"remote_path": ep1.RemotePath,
		"watched":     true,
	})
	wResp.Body.Close()

	detResp2 := doReq(http.MethodGet, "/v1/cinema/detail?site_id="+siteID+"&series_key=tmdb:tv:100757", cKey, nil)
	var detOut2 struct {
		Detail CinemaCard `json:"detail"`
	}
	_ = json.NewDecoder(detResp2.Body).Decode(&detOut2)
	detResp2.Body.Close()
	if detOut2.Detail.UnwatchedCount != 19 || detOut2.Detail.NextUp == nil || detOut2.Detail.NextUp.EpisodeNum != 2 {
		t.Fatalf("expected UnwatchedCount=19 & NextUp=E02 after watching E01, got unwatched=%d nextUp=%+v",
			detOut2.Detail.UnwatchedCount, detOut2.Detail.NextUp)
	}
}

func TestCinemaAutoRenameFullWritebackAndCrossDeviceHydration(t *testing.T) {
	// Generate a tiny real JPEG for mock TMDB posters & episode stills
	img := image.NewRGBA(image.Rect(0, 0, 160, 90))
	for y := 0; y < 90; y++ {
		for x := 0; x < 160; x++ {
			img.SetRGBA(x, y, color.RGBA{R: 34, G: 96, B: 168, A: 255})
		}
	}
	var jpgBuf bytes.Buffer
	if err := jpeg.Encode(&jpgBuf, img, &jpeg.Options{Quality: 80}); err != nil {
		t.Fatal(err)
	}
	jpegBytes := jpgBuf.Bytes()

	// In-memory mock OpenList filesystem supporting list, batch_rename, put, get, /p/
	var fsMu sync.Mutex
	files := map[string][]byte{
		"/夸克/我的视频/无耻之徒11季全/S01/shameless.us.s01e01.2160p.mp4": []byte("fake-video-1"),
		"/夸克/我的视频/无耻之徒11季全/S01/shameless.us.s01e02.2160p.mp4": []byte("fake-video-2"),
	}

	var mockOL *httptest.Server
	mockOL = httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch {
		case r.URL.Path == "/api/fs/list":
			var req struct {
				Path string `json:"path"`
			}
			_ = json.NewDecoder(r.Body).Decode(&req)
			dir := path.Clean("/" + strings.TrimSpace(req.Path))
			prefix := dir + "/"
			if dir == "/" {
				prefix = "/"
			}
			fsMu.Lock()
			subDirs := map[string]bool{}
			var content []map[string]any
			for fp, data := range files {
				if !strings.HasPrefix(fp, prefix) {
					continue
				}
				rel := strings.TrimPrefix(fp, prefix)
				if idx := strings.Index(rel, "/"); idx >= 0 {
					subDirs[rel[:idx]] = true
				} else {
					content = append(content, map[string]any{
						"name": rel, "size": int64(len(data)), "is_dir": false, "modified": "2026-12-26T10:00:00Z",
					})
				}
			}
			fsMu.Unlock()
			for d := range subDirs {
				content = append(content, map[string]any{"name": d, "size": int64(0), "is_dir": true})
			}
			_ = json.NewEncoder(w).Encode(map[string]any{"code": 200, "data": map[string]any{"content": content}})
		case r.URL.Path == "/api/fs/batch_rename":
			var req struct {
				SrcDir        string              `json:"src_dir"`
				RenameObjects []map[string]string `json:"rename_objects"`
			}
			_ = json.NewDecoder(r.Body).Decode(&req)
			fsMu.Lock()
			for _, o := range req.RenameObjects {
				oldP := path.Join(req.SrcDir, o["src_name"])
				newP := path.Join(req.SrcDir, o["new_name"])
				if data, ok := files[oldP]; ok {
					files[newP] = data
					delete(files, oldP)
				}
			}
			fsMu.Unlock()
			_ = json.NewEncoder(w).Encode(map[string]any{"code": 200})
		case r.URL.Path == "/api/fs/rename":
			var req struct {
				Path string `json:"path"`
				Name string `json:"name"`
			}
			_ = json.NewDecoder(r.Body).Decode(&req)
			oldDir := path.Clean("/" + req.Path)
			newDir := path.Join(path.Dir(oldDir), req.Name)
			fsMu.Lock()
			updated := map[string][]byte{}
			for fp, data := range files {
				if fp == oldDir {
					updated[newDir] = data
				} else if strings.HasPrefix(fp, oldDir+"/") {
					updated[newDir+strings.TrimPrefix(fp, oldDir)] = data
				} else {
					updated[fp] = data
				}
			}
			files = updated
			fsMu.Unlock()
			_ = json.NewEncoder(w).Encode(map[string]any{"code": 200})
		case r.URL.Path == "/api/fs/put":
			target := r.URL.Query().Get("path")
			body, _ := io.ReadAll(r.Body)
			fsMu.Lock()
			files[path.Clean("/"+target)] = body
			fsMu.Unlock()
			_ = json.NewEncoder(w).Encode(map[string]any{"code": 200})
		case r.URL.Path == "/api/fs/get":
			var req struct {
				Path string `json:"path"`
			}
			_ = json.NewDecoder(r.Body).Decode(&req)
			p := path.Clean("/" + req.Path)
			_ = json.NewEncoder(w).Encode(map[string]any{
				"code": 200,
				"data": map[string]any{"raw_url": mockOL.URL + "/raw?p=" + url.QueryEscape(p)},
			})
		case r.URL.Path == "/raw":
			p := path.Clean("/" + r.URL.Query().Get("p"))
			fsMu.Lock()
			data, ok := files[p]
			fsMu.Unlock()
			if !ok {
				http.NotFound(w, r)
				return
			}
			_, _ = w.Write(data)
		default:
			http.NotFound(w, r)
		}
	}))
	defer mockOL.Close()

	// Mock TMDB API + Mock TMDB Image server
	var mockTMDB *httptest.Server
	mockTMDB = httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch {
		case strings.HasPrefix(r.URL.Path, "/t/p/"):
			w.Header().Set("Content-Type", "image/jpeg")
			_, _ = w.Write(jpegBytes)
		case r.URL.Path == "/search/tv":
			_ = json.NewEncoder(w).Encode(map[string]any{
				"results": []map[string]any{{
					"id": 34307, "name": "无耻之徒", "original_name": "Shameless",
					"first_air_date": "2011-01-09", "vote_average": 8.2,
					"overview": "芝加哥南区加拉格一家的荒诞生活。", "poster_path": "/sh_poster.jpg", "backdrop_path": "/sh_bg.jpg",
				}},
			})
		case r.URL.Path == "/tv/34307":
			_ = json.NewEncoder(w).Encode(map[string]any{
				"id": 34307, "name": "无耻之徒", "original_name": "Shameless",
				"tagline": "生活一团糟", "overview": "芝加哥南区加拉格一家的荒诞生活。",
				"vote_average": 8.2, "first_air_date": "2011-01-09",
				"episode_run_time": []int{55}, "number_of_seasons": 11,
				"poster_path": "/sh_poster.jpg", "backdrop_path": "/sh_bg.jpg",
				"genres":  []map[string]any{{"name": "剧情"}, {"name": "喜剧"}},
				"credits": map[string]any{"cast": []map[string]any{{"name": "威廉·H·梅西", "character": "Frank", "profile_path": "/frank.jpg"}}},
				"images":  map[string]any{"logos": []map[string]any{}},
			})
		case r.URL.Path == "/tv/34307/season/1":
			_ = json.NewEncoder(w).Encode(map[string]any{
				"episodes": []map[string]any{
					{"season_number": 1, "episode_number": 1, "name": "试播集", "overview": "加拉格一家登场。", "still_path": "/sh_s1e1.jpg", "air_date": "2011-01-09", "runtime": 58, "vote_average": 8.0},
					{"season_number": 1, "episode_number": 2, "name": "失踪的弗兰克", "overview": "弗兰克失踪了。", "still_path": "/sh_s1e2.jpg", "air_date": "2011-01-16", "runtime": 55, "vote_average": 8.1},
				},
			})
		default:
			http.NotFound(w, r)
		}
	}))
	defer mockTMDB.Close()

	// === DEVICE A: Add folder -> Auto-Rename -> Scrape -> Full Cloud Writeback (.nfo + poster.jpg + fanart.jpg + per-episode -poster.jpg) ===
	storeA, err := db.Open(filepath.Join(t.TempDir(), "devA.db"))
	if err != nil {
		t.Fatal(err)
	}
	defer storeA.Close()
	srvA := New(storeA, "tokA")
	hA := srvA.authMiddleware(srvA.mux)
	keyA := srvA.cinemaKey()

	call := func(h http.Handler, method, target, token string, body any) *httptest.ResponseRecorder {
		t.Helper()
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
		h.ServeHTTP(rr, req)
		return rr
	}

	call(hA, http.MethodPost, "/v1/cinema/bootstrap", "tokA", map[string]any{
		"site_id":      "s1",
		"openlist_url": mockOL.URL,
		"scraper_config": map[string]any{
			"tmdb_api_key":      "test-v3",
			"tmdb_api_base":     mockTMDB.URL,
			"tmdb_image_base":   mockTMDB.URL + "/t/p/w500",
			"default_writeback": true,
		},
	})

	// Add new TV scope (auto_rename omitted -> defaults to TRUE for TV!)
	// Verifies files (2) + season folder (`S01` -> `Season 01`) + source folder (`无耻之徒11季全` -> `无耻之徒 (2011)`) all rename cleanly!
	syncA := call(hA, http.MethodPost, "/v1/cinema/sync-scope", keyA, map[string]any{
		"site_id":   "s1",
		"root_path": "/夸克/我的视频/无耻之徒11季全",
		"kind":      "tv",
	})
	if syncA.Code != 200 || !strings.Contains(syncA.Body.String(), `"renamed_count":4`) {
		t.Fatalf("expected auto-rename of 2 episodes + Season 01 + source folder (4 total) on add-scope, got %d %s", syncA.Code, syncA.Body.String())
	}

	// Scrape -> writes back tvshow.nfo, poster.jpg, fanart.jpg, and per-episode .nfo + -poster.jpg into the renamed source folder!
	scrapeA := call(hA, http.MethodPost, "/v1/cinema/scrape-rich", keyA, map[string]any{"site_id": "s1"})
	if scrapeA.Code != 200 || !strings.Contains(scrapeA.Body.String(), `"scraped_series":1`) {
		t.Fatalf("scrapeA failed: %d %s", scrapeA.Code, scrapeA.Body.String())
	}

	fsMu.Lock()
	expectedCloudFiles := []string{
		"/夸克/我的视频/无耻之徒 (2011)/tvshow.nfo",
		"/夸克/我的视频/无耻之徒 (2011)/poster.jpg",
		"/夸克/我的视频/无耻之徒 (2011)/fanart.jpg",
		"/夸克/我的视频/无耻之徒 (2011)/Season 01/无耻之徒 - S01E01.mp4",
		"/夸克/我的视频/无耻之徒 (2011)/Season 01/无耻之徒 - S01E01.nfo",
		"/夸克/我的视频/无耻之徒 (2011)/Season 01/无耻之徒 - S01E01-poster.jpg",
		"/夸克/我的视频/无耻之徒 (2011)/Season 01/无耻之徒 - S01E02.mp4",
		"/夸克/我的视频/无耻之徒 (2011)/Season 01/无耻之徒 - S01E02.nfo",
		"/夸克/我的视频/无耻之徒 (2011)/Season 01/无耻之徒 - S01E02-poster.jpg",
	}
	for _, ef := range expectedCloudFiles {
		if len(files[ef]) == 0 {
			fsMu.Unlock()
			t.Fatalf("expected cloud writeback/renamed file missing: %s (have: %v)", ef, files)
		}
	}
	fsMu.Unlock()

	// === DEVICE B: Brand-new empty SQLite DB, NO TMDB key -> syncs SAME standardized cloud folder -> hydrates 100% from cloud NFO! ===
	storeB, err := db.Open(filepath.Join(t.TempDir(), "devB.db"))
	if err != nil {
		t.Fatal(err)
	}
	defer storeB.Close()
	srvB := New(storeB, "tokB")
	hB := srvB.authMiddleware(srvB.mux)
	keyB := srvB.cinemaKey()

	call(hB, http.MethodPost, "/v1/cinema/bootstrap", "tokB", map[string]any{
		"site_id":      "s1",
		"openlist_url": mockOL.URL,
	})
	syncB := call(hB, http.MethodPost, "/v1/cinema/sync-scope", keyB, map[string]any{
		"site_id":     "s1",
		"root_path":   "/夸克/我的视频/无耻之徒 (2011)",
		"kind":        "tv",
		"auto_rename": false,
	})
	if syncB.Code != 200 || !strings.Contains(syncB.Body.String(), `"renamed_count":0`) {
		t.Fatalf("expected 0 renames on already-standardized folder on Device B, got %d %s", syncB.Code, syncB.Body.String())
	}
	detB := call(hB, http.MethodGet, "/v1/cinema/detail?site_id=s1&series_key=tmdb:tv:34307", keyB, nil)
	if detB.Code != 200 {
		t.Fatalf("expected Device B to hydrate tmdb:tv:34307 directly from cloud tvshow.nfo with ZERO TMDB calls, got %d %s", detB.Code, detB.Body.String())
	}
	var outB struct {
		Detail CinemaCard `json:"detail"`
	}
	if err := json.NewDecoder(detB.Body).Decode(&outB); err != nil {
		t.Fatal(err)
	}
	if outB.Detail.Title != "无耻之徒" || outB.Detail.SidecarPoster != "/夸克/我的视频/无耻之徒 (2011)/poster.jpg" || len(outB.Detail.Seasons) != 1 || outB.Detail.Seasons[0].Episodes[0].Title != "试播集" || outB.Detail.Seasons[0].Episodes[0].SidecarImgPath != "/夸克/我的视频/无耻之徒 (2011)/Season 01/无耻之徒 - S01E01-poster.jpg" {
		t.Fatalf("Device B cloud hydration mismatch: %+v", outB.Detail)
	}
}
