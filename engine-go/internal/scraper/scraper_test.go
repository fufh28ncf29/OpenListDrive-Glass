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

	xml := BuildKodiNFO(*res)
	if !strings.Contains(xml, "2026 北海道家庭游") {
		t.Fatalf("invalid NFO xml: %s", xml)
	}
}
