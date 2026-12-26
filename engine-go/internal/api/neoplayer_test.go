package api

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"path/filepath"
	"testing"

	"github.com/fufh28ncf29/OpenListDrive-Glass/engine-go/internal/db"
)

func TestNeoPlayerAndP1MusicLibraryEndpoints(t *testing.T) {
	st, err := db.Open(filepath.Join(t.TempDir(), "glass-engine.db"))
	if err != nil {
		t.Fatalf("open store: %v", err)
	}
	defer st.Close()

	srv := New(st, "neo-secret")
	port, err := srv.Start(0)
	if err != nil {
		t.Fatalf("start server: %v", err)
	}
	defer srv.Close()
	base := fmt.Sprintf("http://127.0.0.1:%d", port)

	doJSON := func(method, path string, body any) *http.Response {
		var rdr *bytes.Reader
		if body != nil {
			b, _ := json.Marshal(body)
			rdr = bytes.NewReader(b)
		} else {
			rdr = bytes.NewReader(nil)
		}
		req, _ := http.NewRequest(method, base+path, rdr)
		req.Header.Set("Authorization", "Bearer neo-secret")
		resp, err := http.DefaultClient.Do(req)
		if err != nil {
			t.Fatalf("%s %s failed: %v", method, path, err)
		}
		return resp
	}

	// 1. MediaInfo badges
	r1 := doJSON(http.MethodGet, "/v1/cinema/mediainfo?filename=Dune.2021.2160p.REMUX.DV.HEVC.Atmos.mkv", nil)
	var badges struct {
		Resolution string   `json:"resolution"`
		HDR        string   `json:"hdr"`
		Audio      string   `json:"audio"`
		Pills      []string `json:"pills"`
	}
	_ = json.NewDecoder(r1.Body).Decode(&badges)
	r1.Body.Close()
	if badges.Resolution != "4K" || badges.HDR != "Dolby Vision" || badges.Audio != "Atmos" || len(badges.Pills) < 4 {
		t.Fatalf("unexpected mediainfo badges: %+v", badges)
	}

	// 2. Skip Intro/Outro save + read
	r2 := doJSON(http.MethodPost, "/v1/cinema/skip-config", map[string]any{
		"scope_key": "/Anime/Frieren", "intro_sec": 90, "outro_sec": 85,
	})
	if r2.StatusCode != 200 {
		t.Fatalf("save skip-config status %d", r2.StatusCode)
	}
	r2.Body.Close()

	r3 := doJSON(http.MethodGet, "/v1/cinema/skip-config?scope_key=/Anime/Frieren", nil)
	var skipOut struct {
		Config db.SkipConfigRow `json:"config"`
	}
	_ = json.NewDecoder(r3.Body).Decode(&skipOut)
	r3.Body.Close()
	if skipOut.Config.IntroSec != 90 || skipOut.Config.OutroSec != 85 {
		t.Fatalf("unexpected skip config: %+v", skipOut.Config)
	}

	// 3. Favorites toggle & list + delete
	r4 := doJSON(http.MethodPost, "/v1/favorites", map[string]any{
		"site_id": "s1", "remote_path": "/Movies/Dune.mkv", "kind": "video",
	})
	r4.Body.Close()
	r5 := doJSON(http.MethodGet, "/v1/favorites?site_id=s1&kind=video", nil)
	var favOut struct {
		Count int `json:"count"`
	}
	_ = json.NewDecoder(r5.Body).Decode(&favOut)
	r5.Body.Close()
	if favOut.Count != 1 {
		t.Fatalf("expected 1 favorite, got %d", favOut.Count)
	}
	r6 := doJSON(http.MethodDelete, "/v1/favorites?site_id=s1&remote_path=/Movies/Dune.mkv&kind=video", nil)
	r6.Body.Close()

	// 4. Playlists CRUD
	r7 := doJSON(http.MethodPost, "/v1/playlists", map[string]any{
		"playlist_id": "pl-1", "site_id": "s1", "name": "Late Night", "kind": "music", "tracks_json": `["/Music/Jay/A.flac"]`,
	})
	r7.Body.Close()

	// 5. P1 Music Library grouping (Albums & Artists)
	_ = st.UpsertIndexedFiles(context.Background(), []db.IndexedFile{
		{SiteID: "s1", DirPath: "/Music/Jay", RemotePath: "/Music/Jay/Jay Chou - Nocturne.flac", Name: "Jay Chou - Nocturne.flac", Size: 1024},
		{SiteID: "s1", DirPath: "/Music/Jay", RemotePath: "/Music/Jay/Jay Chou - Maple.flac", Name: "Jay Chou - Maple.flac", Size: 1024},
		{SiteID: "s1", DirPath: "/Music/Aimer", RemotePath: "/Music/Aimer/Aimer - Zankyosanka.flac", Name: "Aimer - Zankyosanka.flac", Size: 1024},
	})
	_ = st.UpsertAssetTag(context.Background(), db.AssetTag{
		SiteID: "s1", RemotePath: "/Music/Jay/Jay Chou - Nocturne.flac", Kind: "music",
		Artist: "周杰伦", Album: "十一月的萧邦", Title: "夜曲",
	})
	_ = st.UpsertAssetTag(context.Background(), db.AssetTag{
		SiteID: "s1", RemotePath: "/Music/Jay/Jay Chou - Maple.flac", Kind: "music",
		Artist: "周杰伦", Album: "十一月的萧邦", Title: "枫",
	})

	r8 := doJSON(http.MethodGet, "/v1/music/library?site_id=s1", nil)
	var libOut struct {
		TotalTracks int                `json:"total_tracks"`
		Albums      []musicAlbumGroup  `json:"albums"`
		Artists     []musicArtistGroup `json:"artists"`
		Playlists   []db.PlaylistRow   `json:"playlists"`
	}
	_ = json.NewDecoder(r8.Body).Decode(&libOut)
	r8.Body.Close()
	if libOut.TotalTracks != 3 || len(libOut.Albums) != 2 || len(libOut.Artists) != 2 || len(libOut.Playlists) != 1 {
		t.Fatalf("unexpected music library grouping: %+v", libOut)
	}
	if libOut.Albums[0].Name != "十一月的萧邦" || libOut.Albums[0].TrackCount != 2 {
		t.Fatalf("expected top album 十一月的萧邦 (2 tracks), got %+v", libOut.Albums[0])
	}
}
