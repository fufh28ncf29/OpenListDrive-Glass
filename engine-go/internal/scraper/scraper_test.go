package scraper

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
)

func TestPersonalVideoPrefersExistingNFOAndNeverScrapesOnline(t *testing.T) {
	sc := New(Config{})
	nfo := `<?xml version="1.0" encoding="utf-8"?><movie><title>2026 北海道家庭游</title><year>2026</year><plot>全家自拍Vlog</plot></movie>`
	res := sc.ScrapeOne(context.Background(), "site1", "/Home/2026_trip.mp4", "2026_trip.mp4", "video_personal", nfo)
	if res.Source != "cloud_nfo" || res.Title != "2026 北海道家庭游" {
		t.Fatalf("personal video must prefer existing sibling NFO first, got %+v", res)
	}

	res2 := sc.ScrapeOne(context.Background(), "site1", "/Home/2026_trip2.mp4", "2026_trip2.mp4", "video_personal", "")
	if res2.Source != "local_index" || res2.Kind != "video_personal" {
		t.Fatalf("personal video without NFO must stay local_index without calling TMDB/Bangumi, got %+v", res2)
	}

	p := ParseVideoTitle("[SubGroup] Frieren S01E05 1080p HEVC.mkv")
	if p.CleanTitle != "Frieren" || p.Season == nil || *p.Season != 1 || p.Episode == nil || *p.Episode != 5 {
		t.Fatalf("unexpected parsed title: %+v", p)
	}

	p2 := ParseVideoTitle("好想做一次S01E02.mp4")
	if p2.CleanTitle != "好想做一次" || p2.Season == nil || *p2.Season != 1 || p2.Episode == nil || *p2.Episode != 2 {
		t.Fatalf("unexpected CJK-glued parsed title: %+v", p2)
	}

	// Verify BOTH TMDB v3 API Key (?api_key=) AND TMDB v4 Bearer JWT Token (Authorization: Bearer ...)
	reqV3, err := BuildTMDBRequest(context.Background(), "https://api.themoviedb.org/3/search/tv?language=zh-CN", "abc123v3key")
	if err != nil || !strings.Contains(reqV3.URL.RawQuery, "api_key=abc123v3key") || reqV3.Header.Get("Authorization") != "" {
		t.Fatalf("unexpected v3 TMDB request: url=%v auth=%q err=%v", reqV3.URL, reqV3.Header.Get("Authorization"), err)
	}
	v4Jwt := "eyJhbGciOiJIUzI1NiJ9.eyJhdWQiOiIxMjM0NTY3ODkwIiwiZXhwIjoxOTk5OTk5OTk5fQ.signaturetoken"
	reqV4, err := BuildTMDBRequest(context.Background(), "https://api.themoviedb.org/3/search/tv?language=zh-CN", v4Jwt)
	if err != nil || strings.Contains(reqV4.URL.RawQuery, "api_key=") || reqV4.Header.Get("Authorization") != "Bearer "+v4Jwt {
		t.Fatalf("unexpected v4 TMDB request: url=%v auth=%q err=%v", reqV4.URL, reqV4.Header.Get("Authorization"), err)
	}

	xml := BuildKodiNFO(*res)
	if !strings.Contains(xml, "2026 北海道家庭游") {
		t.Fatalf("invalid NFO xml: %s", xml)
	}
}

func TestExplicitIDExtractionAndCensoredFuzzyMatching(t *testing.T) {
	// 1. Explicit IDs embedded in nested paths (real bug report: `超人(2025)/tmdb-1061474`)
	ids := ExtractExplicitIDs("/yidong/我的视频/超人(2025)/tmdb-1061474/movie.mkv")
	if ids.TmdbID != 1061474 {
		t.Fatalf("expected tmdb_id=1061474, got %+v", ids)
	}
	ids2 := ExtractExplicitIDs("/Movies/Star.Wars.1977.tt0076759.douban-1292223.bgm-42.mkv")
	if ids2.ImdbID != "tt0076759" || ids2.DoubanID != 1292223 || ids2.BangumiID != 42 {
		t.Fatalf("unexpected multi-id extraction: %+v", ids2)
	}

	// 2. Censored cloud-drive query expansion (`x球大战`, `R 瑞克和莫D`)
	qStar := ExpandCensoredQueries("x球大战")
	if len(qStar) < 2 || qStar[0] != "球大战" {
		t.Fatalf("expected unmasked anchor '球大战' first for 'x球大战', got %v", qStar)
	}
	qRick := ExpandCensoredQueries("R 瑞克和莫D")
	foundRickAnchor := false
	for _, q := range qRick {
		if q == "瑞克和莫" {
			foundRickAnchor = true
		}
	}
	if !foundRickAnchor {
		t.Fatalf("expected unmasked anchor '瑞克和莫' for 'R 瑞克和莫D', got %v", qRick)
	}

	// 3. Wildcard-aware similarity: censored names match cleanly while garbage matches are strictly rejected!
	if sim := TitleSimilarity("x球大战", "星球大战"); sim < 0.90 {
		t.Fatalf("expected x球大战 vs 星球大战 >= 0.90, got %.3f", sim)
	}
	if sim := TitleSimilarity("R 瑞克和莫D", "瑞克和莫蒂"); sim < 0.90 {
		t.Fatalf("expected R 瑞克和莫D vs 瑞克和莫蒂 >= 0.90, got %.3f", sim)
	}
	y2025 := 2025
	garbage := []MatchCandidate{
		{Source: "tmdb", ExternalID: 999, Kind: "movie", Title: "Netflix Tudum 2025", Year: &y2025},
	}
	if picked, sc := PickBestCandidate("超人", "", "movie", &y2025, garbage); picked != nil {
		t.Fatalf("must reject garbage 'Netflix Tudum 2025' for '超人', got picked=%+v score=%.3f", picked, sc)
	}
	if picked, sc := PickBestCandidate("唐顿庄园", "", "tv", nil, []MatchCandidate{
		{Source: "tmdb", ExternalID: 888, Kind: "tv", Title: "唐宫夜宴"},
	}); picked != nil {
		t.Fatalf("must reject unrelated '唐宫夜宴' for '唐顿庄园', got picked=%+v score=%.3f", picked, sc)
	}
	if picked, sc := PickBestCandidate("V世代", "", "tv", nil, []MatchCandidate{
		{Source: "tmdb", ExternalID: 777, Kind: "tv", Title: "V for Victory"},
	}); picked != nil {
		t.Fatalf("must reject unrelated 'V for Victory' for 'V世代', got picked=%+v score=%.3f", picked, sc)
	}
}

func TestDoubanFreeScraperExplicitTMDBAndIMDbBridge(t *testing.T) {
	mock := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		switch {
		case r.URL.Path == "/movie/1061474":
			_ = json.NewEncoder(w).Encode(map[string]any{
				"id": 1061474, "title": "超人", "original_title": "Superman",
				"release_date": "2025-07-09", "vote_average": 7.6, "poster_path": "/sup.jpg",
			})
		case r.URL.Path == "/j/subject_suggest":
			q := r.URL.Query().Get("q")
			if q == "球大战" || q == "星球大战" {
				_ = json.NewEncoder(w).Encode([]map[string]any{
					{"id": "1292223", "title": "星球大战", "sub_title": "Star Wars", "year": "1977", "type": "movie", "img": "https://img1.doubanio.com/starwars.jpg"},
				})
				return
			}
			_ = json.NewEncoder(w).Encode([]any{})
		case r.URL.Path == "/rexxar/api/v2/movie/1292223":
			_ = json.NewEncoder(w).Encode(map[string]any{
				"id": "1292223", "title": "星球大战", "original_title": "Star Wars",
				"year": "1977", "intro": "遥远的银河系", "imdb": "tt0076759",
				"genres": []string{"科幻", "冒险"},
				"rating": map[string]any{"value": 8.6},
				"pic":    map[string]any{"large": "https://img1.doubanio.com/starwars_lg.jpg"},
			})
		case r.URL.Path == "/find/tt0076759":
			_ = json.NewEncoder(w).Encode(map[string]any{
				"movie_results": []map[string]any{
					{"id": 11, "title": "星球大战", "original_title": "Star Wars", "release_date": "1977-05-25", "vote_average": 8.2, "poster_path": "/sw.jpg"},
				},
			})
		default:
			w.WriteHeader(http.StatusNotFound)
		}
	}))
	defer mock.Close()

	// 1. Explicit TMDB ID (`tmdb-1061474`) resolves directly to `超人 (2025)` with ZERO text search!
	scWithKey := New(Config{
		TmdbAPIKey: "test-key", TmdbAPIBase: mock.URL,
		DoubanBase: mock.URL, DoubanMobileBase: mock.URL, ImdbBase: mock.URL,
	})
	bestSup, scoreSup := scWithKey.SmartMatch(context.Background(), "movie", "超人", "", nil, ExplicitIDs{TmdbID: 1061474})
	if bestSup == nil || bestSup.ExternalID != 1061474 || bestSup.Title != "超人" || scoreSup < 1.0 {
		t.Fatalf("expected exact explicit TMDB 1061474 match, got %+v score=%.2f", bestSup, scoreSup)
	}

	// 2. Zero-API-Key Free Douban Mode: censored `x球大战` -> Douban `星球大战 (1977)`!
	scFree := New(Config{DoubanBase: mock.URL, DoubanMobileBase: mock.URL, ImdbBase: mock.URL})
	y1977 := 1977
	bestFree, scoreFree := scFree.SmartMatch(context.Background(), "movie", "x球大战", "", &y1977, ExplicitIDs{})
	if bestFree == nil || bestFree.Source != "douban" || bestFree.ExternalID != 1292223 || bestFree.Title != "星球大战" {
		t.Fatalf("expected free Douban match for censored 'x球大战', got %+v score=%.2f", bestFree, scoreFree)
	}
	richDB, err := scFree.FetchRichDoubanDetails(context.Background(), "movie", 1292223)
	if err != nil || richDB == nil || richDB.ImdbID != "tt0076759" || richDB.Title != "星球大战" {
		t.Fatalf("unexpected rich Douban details: %+v err=%v", richDB, err)
	}

	// 3. Douban -> TMDB Bridge when TMDB key IS configured (`x球大战` -> Douban IMDb tt0076759 -> TMDB #11!)
	bestBridged, _ := scWithKey.SmartMatch(context.Background(), "movie", "x球大战", "", &y1977, ExplicitIDs{})
	if bestBridged == nil || bestBridged.Source != "tmdb" || bestBridged.ExternalID != 11 {
		t.Fatalf("expected Douban->TMDB bridge to TMDB #11, got %+v", bestBridged)
	}
}

func TestEmbeddedPinyinObfuscationAndCase0212Rejection(t *testing.T) {
	// 1. Multi-letter embedded pinyin (`疑犯zhui踪`), single-letter (`士兵t击`), and divider+letter (`怪丨奇w语`)
	qPOI := ExpandCensoredQueries("疑犯zhui踪")
	if len(qPOI) == 0 || qPOI[0] != "疑犯" {
		t.Fatalf("expected unmasked anchor '疑犯' first for '疑犯zhui踪', got %v", qPOI)
	}
	qSoldier := ExpandCensoredQueries("士兵t击")
	if len(qSoldier) == 0 || qSoldier[0] != "士兵" {
		t.Fatalf("expected unmasked anchor '士兵' first for '士兵t击', got %v", qSoldier)
	}
	qStranger := ExpandCensoredQueries("怪丨奇w语")
	if len(qStranger) == 0 || qStranger[0] != "怪奇" {
		t.Fatalf("expected unmasked anchor '怪奇' first for '怪丨奇w语', got %v", qStranger)
	}

	// 2. Wildcard token DP: 1 embedded pinyin token = 1 Han wildcard (similarity ~0.98!), while garbage `Case 0212` is rejected!
	if sim := TitleSimilarity("疑犯zhui踪", "疑犯追踪"); sim < 0.95 {
		t.Fatalf("expected 疑犯zhui踪 vs 疑犯追踪 >= 0.95, got %.3f", sim)
	}
	if sim := TitleSimilarity("疑犯zhui踪", "Case 0212"); sim >= 0.25 {
		t.Fatalf("expected 疑犯zhui踪 vs Case 0212 < 0.25, got %.3f", sim)
	}
	if sim := TitleSimilarity("士兵t击", "士兵突击"); sim < 0.95 {
		t.Fatalf("expected 士兵t击 vs 士兵突击 >= 0.95, got %.3f", sim)
	}
	if sim := TitleSimilarity("怪丨奇w语", "怪奇物语"); sim < 0.95 {
		t.Fatalf("expected 怪丨奇w语 vs 怪奇物语 >= 0.95, got %.3f", sim)
	}
	if sim := TitleSimilarity("X战警", "X战警"); sim != 1.0 {
		t.Fatalf("exact match 'X战警' must remain 1.0, got %.3f", sim)
	}
	if sim := TitleSimilarity("老爸老妈烂漫史", "老爸老妈的浪漫史"); sim < 0.70 {
		t.Fatalf("typo-tolerant '老爸老妈烂漫史' vs '老爸老妈的浪漫史' must be >= 0.70, got %.3f", sim)
	}

	// 3. PickBestCandidate MUST reject `Case 0212` and pick `疑犯追踪`!
	if picked, sc := PickBestCandidate("疑犯zhui踪", "", "tv", nil, []MatchCandidate{
		{Source: "tmdb", ExternalID: 99999, Kind: "tv", Title: "Case 0212"},
	}); picked != nil {
		t.Fatalf("must strictly reject 'Case 0212' for '疑犯zhui踪', got %+v score=%.3f", picked, sc)
	}

	y2011 := 2011
	mock := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		if r.URL.Path == "/j/subject_suggest" && r.URL.Query().Get("q") == "疑犯" {
			_ = json.NewEncoder(w).Encode([]map[string]any{
				{"id": "5980670", "title": "疑犯追踪", "sub_title": "Person of Interest", "year": "2011", "type": "tv", "img": "https://img1.doubanio.com/poi.jpg"},
			})
			return
		}
		_ = json.NewEncoder(w).Encode([]any{})
	}))
	defer mock.Close()

	scFree := New(Config{DoubanBase: mock.URL, DoubanMobileBase: mock.URL, ImdbBase: mock.URL})
	best, score := scFree.SmartMatch(context.Background(), "tv", "疑犯zhui踪", "", &y2011, ExplicitIDs{})
	if best == nil || best.Title != "疑犯追踪" || best.ExternalID != 5980670 || score < 0.95 {
		t.Fatalf("expected '疑犯zhui踪' to match '疑犯追踪' via free Douban, got %+v score=%.3f", best, score)
	}
}

func TestKeylessDetailsAndExactIMDbBinding(t *testing.T) {
	mock := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch {
		case r.URL.Path == "/title/tt1234567/":
			w.Write([]byte(`<script type="application/ld+json">{"@type":"BreadcrumbList","name":"Ignore"}</script>
				<script type="application/ld+json">{"@type":"Movie","url":"/title/tt1234567/","name":"Sample",
				"datePublished":"2012-01-01","genre":"Drama","description":"A &amp; B","aggregateRating":{"ratingValue":8.4},
				"actor":[{"name":"Example"}],"image":"https://m.media-amazon.com/poster.jpg"}</script>`))
		case strings.HasPrefix(r.URL.Path, "/suggestion/"):
			w.Write([]byte(`{"d":[{"id":"tt9999999","l":"Wrong"},{"id":"tt2345678","l":"Exact","s":"Actor"}]}`))
		case r.URL.Path == "/subject/42/":
			w.Write([]byte(`IMDb tt1234567<script type='application/ld+json'>{"@type":"Movie","name":"示例 Sample",
				"genre":["剧情"],"aggregateRating":{"ratingValue":"8.0"}}</script>`))
		default:
			http.NotFound(w, r)
		}
	}))
	defer mock.Close()
	sc := New(Config{ImdbBase: mock.URL, DoubanBase: mock.URL, DoubanMobileBase: mock.URL})
	ctx := context.Background()
	d := sc.FetchIMDbTitle(ctx, "movie", "tt1234567", nil)
	if d == nil || d.Title != "Sample" || d.Year == nil || *d.Year != 2012 || d.Genres != "Drama" ||
		d.Rating == nil || *d.Rating != 8.4 || len(d.Cast) != 1 || d.Overview != "A & B" {
		t.Fatalf("IMDb JSON-LD: %+v", d)
	}
	exact, _ := sc.SmartMatch(ctx, "movie", "", "", nil, ExplicitIDs{ImdbID: "tt2345678"})
	if exact == nil || exact.Title != "Exact" || exact.Overview != "" {
		t.Fatalf("expected exact ID, not cast as synopsis: %+v", exact)
	}
	if got := sc.FetchIMDbTitle(ctx, "movie", "tt3333333", nil); got != nil {
		t.Fatalf("bound unrelated suggestion: %+v", got)
	}
	db := sc.KeylessDetails(ctx, "movie", &MatchCandidate{Source: "douban", ExternalID: 42}, "")
	if db == nil || db.Title != "示例" || db.PosterURL == "" || db.PosterURL != d.PosterURL ||
		db.Rating == nil || *db.Rating != 8.0 || db.Source != "douban" {
		t.Fatalf("Douban title + IMDb artwork: %+v", db)
	}
}
