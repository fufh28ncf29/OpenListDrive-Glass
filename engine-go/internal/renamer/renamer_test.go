package renamer

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"testing"
)

func TestParseMediaItemAndStandardFormat(t *testing.T) {
	// 1. Movie with noisy release tags
	m := ParseMediaItem("/Movies", "Interstellar.2014.2160p.UHD.BluRay.REMUX.HEVC.Atmos.mkv", "movie")
	if m.Skip || m.MediaType != "movie" || m.SeriesName != "Interstellar" || m.Year != "2014" {
		t.Fatalf("unexpected movie parse: %+v", m)
	}
	if got := FormatStandardName(m, "星际穿越", "2014", ".mkv", 0); got != "星际穿越 (2014).mkv" {
		t.Fatalf("unexpected movie format: %s", got)
	}

	// 2. Fansub anime episode
	a := ParseMediaItem("/Anime/葬送的芙莉莲/Season 1", "[Lilith-Raws] Sousou no Frieren - 05 [Baha][WEB-DL][1080p].mp4", "anime")
	if a.Skip || a.Season != 1 || a.Episode != 5 {
		t.Fatalf("unexpected anime parse: %+v", a)
	}
	if got := FormatStandardName(a, "葬送的芙莉莲", "2023", ".mp4", 28); got != "葬送的芙莉莲 - S01E05.mp4" {
		t.Fatalf("unexpected anime format: %s", got)
	}

	// 3. Bare numbered episode inheriting series + season from folder hierarchy
	b := ParseMediaItem("/TV/三体/第2季", "03.mkv", "tv")
	if b.Skip || b.SeriesName != "三体" || b.Season != 2 || b.Episode != 3 {
		t.Fatalf("unexpected dir-hint parse: %+v", b)
	}
	if got := FormatStandardName(b, "", "", ".mkv", 120); got != "三体 - S02E003.mkv" {
		t.Fatalf("expected 3-digit episode padding for >99 eps, got: %s", got)
	}

	// 4. Personal self-shot video MUST always be skipped!
	p := ParseMediaItem("/Camera/2026", "IMG_20261224_1930.MOV", "video_personal")
	if !p.Skip {
		t.Fatalf("personal video must never be renamed: %+v", p)
	}

	// 5. Real Chinese CJK-glued filename without separator before S01E02!
	cnGlued := ParseMediaItem("/夸克/来自：分享/[好想做一次][全1-4季][英语中字][1080P蓝光][47G]/好想做一次S01", "好想做一次S01E02.mp4", "tv")
	if cnGlued.Skip || cnGlued.MediaType != "tv" || cnGlued.SeriesName != "好想做一次" || cnGlued.Season != 1 || cnGlued.Episode != 2 {
		t.Fatalf("unexpected CJK-glued S01E02 parse: %+v", cnGlued)
	}
	if got := FormatStandardName(cnGlued, "", "", ".mp4", 10); got != "好想做一次 - S01E02.mp4" {
		t.Fatalf("unexpected CJK-glued format: %s", got)
	}

	// 6. Chinese numeral season folder (第三季) + bare episode number
	cnSeason := ParseMediaItem("/liantong/爱，死亡和机器人/第三季", "01.mkv", "tv")
	if cnSeason.Skip || cnSeason.SeriesName != "爱，死亡和机器人" || cnSeason.Season != 3 || cnSeason.Episode != 1 {
		t.Fatalf("unexpected Chinese numeral season parse: %+v", cnSeason)
	}
	if got := FormatStandardName(cnSeason, "", "", ".mkv", 9); got != "爱，死亡和机器人 - S03E01.mkv" {
		t.Fatalf("unexpected Chinese numeral season format: %s", got)
	}

	// 7. Bracketed Chinese folder name fallback
	if got := CleanTitleFragment("[好想做一次][全1-4季][英语中字][1080P蓝光][47G]"); got != "好想做一次" {
		t.Fatalf("expected bracket fallback title '好想做一次', got %q", got)
	}
}

func TestPlanAndApplyWithMockOpenList(t *testing.T) {
	var receivedBatches int
	var renamedPairs [][2]string

	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		switch r.URL.Path {
		case "/api/fs/list":
			_ = json.NewEncoder(w).Encode(map[string]any{
				"code": 200,
				"data": map[string]any{
					"content": []OpenListEntry{
						{Name: "The.Matrix.1999.1080p.BluRay.x265.mkv", Size: 5000, IsDir: false},
						{Name: "The.Matrix.1999.1080p.BluRay.x265.srt", Size: 200, IsDir: false},
						{Name: "The.Matrix.1999.1080p.BluRay.x265.nfo", Size: 300, IsDir: false},
					},
				},
			})
		case "/api/fs/batch_rename":
			receivedBatches++
			var body struct {
				SrcDir        string              `json:"src_dir"`
				RenameObjects []map[string]string `json:"rename_objects"`
			}
			_ = json.NewDecoder(r.Body).Decode(&body)
			for _, o := range body.RenameObjects {
				renamedPairs = append(renamedPairs, [2]string{o["src_name"], o["new_name"]})
			}
			_ = json.NewEncoder(w).Encode(map[string]any{"code": 200})
		default:
			w.WriteHeader(404)
		}
	}))
	defer srv.Close()

	client := NewOpenListClient(srv.URL, "tok")
	plan, err := PlanDirectoryRenames(context.Background(), client, nil, "/Movies", "movie", false)
	if err != nil {
		t.Fatal(err)
	}
	if len(plan) != 3 {
		t.Fatalf("expected 1 video + 2 sidecars (srt+nfo), got %d: %+v", len(plan), plan)
	}
	if plan[0].NewName != "The Matrix (1999).mkv" {
		t.Fatalf("unexpected target video name: %s", plan[0].NewName)
	}
	if plan[1].NewName != "The Matrix (1999).srt" && plan[2].NewName != "The Matrix (1999).srt" {
		t.Fatalf("expected co-renamed .srt sidecar: %+v", plan)
	}

	res := ApplyPlan(context.Background(), client, plan)
	if res.Renamed != 3 || res.Failed != 0 || receivedBatches != 1 || len(renamedPairs) != 3 {
		t.Fatalf("unexpected apply result: %+v batches=%d pairs=%+v", res, receivedBatches, renamedPairs)
	}
}
