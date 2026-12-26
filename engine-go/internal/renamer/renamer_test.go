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

	// 8. Real cloud-drive pack + English filename fusion (`无耻之徒11季全/S01/shameless.us.s01e01.2160p.mp4`)
	sh := ParseMediaItem("/夸克/我的视频/无耻之徒11季全/S01", "shameless.us.s01e01.2160p.mp4", "tv")
	if sh.Skip || sh.SeriesName != "无耻之徒" || sh.AltTitle != "shameless" || sh.Season != 1 || sh.Episode != 1 {
		t.Fatalf("unexpected Shameless Chinese-folder + English-file parse: %+v", sh)
	}
	if got := FormatStandardName(sh, "", "", ".mp4", 12); got != "无耻之徒 - S01E01.mp4" {
		t.Fatalf("unexpected Shameless standard name: %s", got)
	}

	// 9. MoviePilot Chinese collection pack & fansub bilingual rules
	if got := CleanTitleFragment("狂飙.全39集.未删减版.4K高码"); got != "狂飙" {
		t.Fatalf("expected '狂飙', got %q", got)
	}
	bi := ParseMediaItem("/Anime/葬送的芙莉莲", "[LoliHouse] 葬送的芙莉莲 / Sousou no Frieren - 01 [WebRip 1080p HEVC-10bit].mkv", "anime")
	if bi.Skip || bi.SeriesName != "葬送的芙莉莲" || bi.Episode != 1 {
		t.Fatalf("unexpected bilingual fansub parse: %+v", bi)
	}
	db := ParseMediaItem("/Anime", "[Nekomoe kissaten][葬送的芙莉莲][05v2][1080p].mkv", "anime")
	if db.Skip || db.SeriesName != "葬送的芙莉莲" || db.Episode != 5 {
		t.Fatalf("unexpected double-bracket fansub parse: %+v", db)
	}

	// 10. Multi-episode, OVA specials & sample/trailer skip
	me := ParseMediaItem("/TV/Breaking Bad/S01", "Breaking.Bad.S01E01-E02.1080p.WEB-DL-NTb.mkv", "tv")
	if me.Skip || me.Season != 1 || me.Episode != 1 || me.EndEpisode != 2 {
		t.Fatalf("unexpected multi-episode parse: %+v", me)
	}
	if got := FormatStandardName(me, "", "", ".mkv", 13); got != "Breaking Bad - S01E01-E02.mkv" {
		t.Fatalf("unexpected multi-episode format: %s", got)
	}
	ova := ParseMediaItem("/Anime/葬送的芙莉莲", "[VCB-Studio] 葬送的芙莉莲 OVA01 [1080p].mkv", "anime")
	if ova.Skip || ova.Season != 0 || ova.Episode != 1 {
		t.Fatalf("unexpected OVA parse: %+v", ova)
	}
	for _, extra := range []string{"sample.mkv", "Trailer.1080p.mp4", "NCOP01.mkv", "预告片.mp4"} {
		if ex := ParseMediaItem("/TV/Demo/S01", extra, "tv"); !ex.Skip {
			t.Fatalf("expected extra %q to be skipped, got %+v", extra, ex)
		}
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
