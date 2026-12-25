package scraper

import (
	"context"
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
