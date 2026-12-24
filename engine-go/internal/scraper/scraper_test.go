package scraper

import (
	"context"
	"strings"
	"testing"
)

func TestPersonalVideoNeverScrapesOnlineAndNFOBuilds(t *testing.T) {
	sc := New(Config{})
	res := sc.ScrapeOne(context.Background(), "site1", "/Home/2026_trip.mp4", "2026_trip.mp4", "video_personal")
	if res.Source != "local_index" || res.Kind != "video_personal" {
		t.Fatalf("personal video must stay local_index, got %+v", res)
	}

	p := ParseVideoTitle("[SubGroup] Frieren S01E05 1080p HEVC.mkv")
	if p.CleanTitle != "Frieren" || p.Season == nil || *p.Season != 1 || p.Episode == nil || *p.Episode != 5 {
		t.Fatalf("unexpected parsed title: %+v", p)
	}

	xml := BuildKodiNFO(*res)
	if !strings.Contains(xml, "<title>") {
		t.Fatalf("invalid NFO xml: %s", xml)
	}
}
