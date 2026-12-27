package renamer

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"testing"

	"github.com/fufh28ncf29/OpenListDrive-Glass/engine-go/internal/scraper"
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

func TestRealWorldFoldersSourceDirRenameAndExplicitIDs(t *testing.T) {
	// 1. Real bug report: `/yidong/我的视频/超人（2025）/tmdb-1061474/Superman.2025.2160p.mkv`
	sup := ParseMediaItem("/yidong/我的视频/超人（2025）/tmdb-1061474", "Superman.2025.2160p.REMUX.mkv", "movie")
	if sup.Skip || sup.SeriesName != "超人" || sup.Year != "2025" || sup.ExplicitIDs.TmdbID != 1061474 {
		t.Fatalf("unexpected Superman tmdb-1061474 parse: %+v", sup)
	}

	// 2. Real log bug: deeply nested quality-only folder under `R 瑞克和莫D 1-8季+日漫版.../第一季（2013）全11集.../4K 内封简英字幕...`
	rick := ParseMediaItem(
		"/夸克/来自：分享/R 瑞克和莫D 1-8季+日漫版 内封+内嵌字幕 4K+1080P/第一季（2013）全11集 内封+内嵌字幕 4K+1080P/4K 内封简英字幕 杜比环绕声-无损（BluRay.x265.10bit.TrueHD.5.1-LookLook）",
		"S01E10.mkv", "tv",
	)
	if rick.Skip || rick.SeriesName != "瑞克和莫D" || rick.Season != 1 || rick.Episode != 10 || rick.Year != "2013" {
		t.Fatalf("unexpected Rick & Morty nested quality-folder parse: %+v", rick)
	}

	// 3. Real log bug: `/yidong/我的视频/美剧.V世代.1-2季，第2季更新`
	genv := ParseMediaItem("/yidong/我的视频/美剧.V世代.1-2季，第2季更新/第1季", "01.mkv", "tv")
	if genv.Skip || genv.SeriesName != "V世代" || genv.Season != 1 || genv.Episode != 1 {
		t.Fatalf("unexpected Gen V parse: %+v", genv)
	}

	// 4. Real log bug: `/夸克/我的视频/唐顿庄园+六季合集+cXcY@FRDS/唐顿庄园S06.Downton.Abbey.2015...`
	da := ParseMediaItem(
		"/夸克/我的视频/唐顿庄园+六季合集+cXcY@FRDS/唐顿庄园S06.Downton.Abbey.2015.1080p.Blu-ray.x265.10bit.AC3￡cXcY@FRDS",
		"S06E09.mkv", "tv",
	)
	if da.Skip || da.SeriesName != "唐顿庄园" || da.Season != 6 || da.Episode != 9 {
		t.Fatalf("unexpected Downton Abbey parse: %+v", da)
	}

	// 5. Collection wrapper (`x球大战合集`) must NOT overwrite distinct movie filenames!
	sw := ParseMediaItem("/yidong/我的视频/x球大战合集", "Star.Wars.Episode.IV.1977.1080p.mkv", "movie")
	if sw.Skip || sw.SeriesName != "Star Wars Episode IV" || sw.Year != "1977" {
		t.Fatalf("collection wrapper must keep child movie title, got: %+v", sw)
	}

	// 5b. Real 21:08 log folders: `【美剧】疑犯zhui踪1-5季`, `电视剧-旺达幻视-2021`, `美剧.老爸老妈烂漫史 .S01~S09`
	poi := ParseMediaItem("/yidong/我的视频/【美剧】疑犯zhui踪1-5季/Season 01", "01.mkv", "tv")
	if poi.Skip || poi.SeriesName != "疑犯zhui踪" || poi.Season != 1 || poi.Episode != 1 {
		t.Fatalf("unexpected POI parse: %+v", poi)
	}
	wanda := ParseMediaItem("/yidong/我的视频/电视剧-旺达幻视-2021", "01.1080P.X264.AAC.mp4", "tv")
	if wanda.SeriesName != "旺达幻视" || wanda.Year != "2021" {
		t.Fatalf("unexpected WandaVision dash-year parse: %+v", wanda)
	}
	himym := ParseMediaItem("/yidong/我的视频/美剧.老爸老妈烂漫史 .S01~S09/S08", "05.mkv", "tv")
	if himym.Skip || himym.SeriesName != "老爸老妈烂漫史" || himym.Season != 8 || himym.Episode != 5 {
		t.Fatalf("unexpected HIMYM S01~S09 parse: %+v", himym)
	}

	// 6. End-to-end Plan + Apply with source-folder renaming (`超人（2025）` -> `超人 (2025)`) + explicit TMDB ID 1061474!
	var renamedFiles [][2]string
	var renamedDirs [][2]string
	olMock := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		switch r.URL.Path {
		case "/movie/1061474":
			_ = json.NewEncoder(w).Encode(map[string]any{
				"id": 1061474, "title": "超人", "original_title": "Superman", "release_date": "2025-07-09",
			})
		case "/api/fs/list":
			var req struct{ Path string `json:"path"` }
			_ = json.NewDecoder(r.Body).Decode(&req)
			switch req.Path {
			case "/yidong/我的视频/超人（2025）":
				_ = json.NewEncoder(w).Encode(map[string]any{
					"code": 200, "data": map[string]any{"content": []OpenListEntry{{Name: "tmdb-1061474", IsDir: true}}},
				})
			case "/yidong/我的视频/超人（2025）/tmdb-1061474":
				_ = json.NewEncoder(w).Encode(map[string]any{
					"code": 200, "data": map[string]any{"content": []OpenListEntry{{Name: "Superman.2025.2160p.mkv", Size: 9999, IsDir: false}}},
				})
			default:
				_ = json.NewEncoder(w).Encode(map[string]any{"code": 200, "data": map[string]any{"content": []OpenListEntry{}}})
			}
		case "/api/fs/batch_rename":
			var body struct {
				RenameObjects []map[string]string `json:"rename_objects"`
			}
			_ = json.NewDecoder(r.Body).Decode(&body)
			for _, o := range body.RenameObjects {
				renamedFiles = append(renamedFiles, [2]string{o["src_name"], o["new_name"]})
			}
			_ = json.NewEncoder(w).Encode(map[string]any{"code": 200})
		case "/api/fs/rename":
			var body struct {
				Path string `json:"path"`
				Name string `json:"name"`
			}
			_ = json.NewDecoder(r.Body).Decode(&body)
			renamedDirs = append(renamedDirs, [2]string{body.Path, body.Name})
			_ = json.NewEncoder(w).Encode(map[string]any{"code": 200})
		default:
			w.WriteHeader(404)
		}
	}))
	defer olMock.Close()

	sc := scraper.New(scraper.Config{TmdbAPIKey: "test-key", TmdbAPIBase: olMock.URL, DoubanBase: olMock.URL, ImdbBase: olMock.URL})
	client := NewOpenListClient(olMock.URL, "tok")
	plan, err := PlanDirectoryRenames(context.Background(), client, sc, "/yidong/我的视频/超人（2025）", "movie", true)
	if err != nil {
		t.Fatalf("plan failed: %v", err)
	}
	foundFile, foundDir := false, false
	for _, it := range plan {
		if !it.IsDir && it.NewName == "超人 (2025).mkv" {
			foundFile = true
		}
		if it.IsDir && it.OldPath == "/yidong/我的视频/超人（2025）" && it.NewName == "超人 (2025)" {
			foundDir = true
		}
	}
	if !foundFile || !foundDir {
		t.Fatalf("expected both file '超人 (2025).mkv' and source folder '超人 (2025)' in plan, got: %+v", plan)
	}
	res := ApplyPlan(context.Background(), client, plan)
	if res.Failed != 0 || len(renamedFiles) != 1 || len(renamedDirs) != 1 || len(res.RenamedDirs) != 1 {
		t.Fatalf("unexpected apply result: %+v files=%v dirs=%v", res, renamedFiles, renamedDirs)
	}
}

func TestMixedMovieReleaseNames(t *testing.T) {
	for _, tc := range []struct{ name, cn, en, year string }{
		{"暮光之城4：破晓（下）.The.Twilight.Saga.Breaking.Dawn.Part.2.2012.1080p.mkv", "暮光之城4：破晓下", "The Twilight Saga Breaking Dawn Part 2", "2012"},
		{"星际穿越.Interstellar.2014.BluRay.x264.mkv", "星际穿越", "Interstellar", "2014"},
		{"星际穿越.Interstellar.WEBRip.1080p-GROUP.mkv", "星际穿越", "Interstellar", ""},
	} {
		m := ParseMediaItem("/Movies", tc.name, "movie")
		if m.SeriesName != tc.cn || m.AltTitle != tc.en || m.Year != tc.year {
			t.Errorf("%s: %+v", tc.name, m)
		}
	}
}

func TestOnlySuccessfulFilesMigrateAfterPartialRename(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var body struct{ Path string }
		json.NewDecoder(r.Body).Decode(&body)
		if r.URL.Path == "/api/fs/rename" && body.Path == "/Movies/A.mkv" {
			w.Write([]byte(`{"code":200}`))
			return
		}
		w.Write([]byte(`{"code":500}`))
	}))
	defer srv.Close()
	result := ApplyPlan(context.Background(), NewOpenListClient(srv.URL, ""), []RenamePlanItem{
		{DirPath: "/Movies", SrcName: "A.mkv", NewName: "Alpha.mkv", OldPath: "/Movies/A.mkv"},
		{DirPath: "/Movies", SrcName: "B.mkv", NewName: "Beta.mkv", OldPath: "/Movies/B.mkv"},
		{IsDir: true, SrcName: "Movies", NewName: "New", OldPath: "/Movies"},
	})
	if result.Renamed != 1 || result.Failed != 2 || len(result.AppliedFiles) != 1 ||
		result.AppliedFiles[0].SrcName != "A.mkv" || len(result.RenamedDirs) != 0 {
		t.Fatalf("incorrect migration set: %+v", result)
	}
}

func TestUnverifiedAndPersonalFilesStayUnchanged(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var body struct{ Path string }
		json.NewDecoder(r.Body).Decode(&body)
		if body.Path != "/Movies" {
			t.Errorf("entered protected path %q", body.Path)
		}
		json.NewEncoder(w).Encode(map[string]any{"code": 200, "data": map[string]any{
			"content": []OpenListEntry{{Name: "Camera", IsDir: true}, {Name: "Unverified.2018.BluRay.mkv"}},
		}})
	}))
	defer srv.Close()
	items, err := PlanAutoRenames(context.Background(), NewOpenListClient(srv.URL, ""), nil, "/Movies", "movie", []string{"/Movies/Camera"}, false)
	if err != nil || len(items) != 0 {
		t.Fatalf("unexpected automatic plan: %+v %v", items, err)
	}
}
